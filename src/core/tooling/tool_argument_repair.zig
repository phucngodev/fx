//! Repairs tool-call arguments whose argument keys were serialized with
//! `<arg_key:hash>` markup by a model. The markup fuses two adjacent JSON keys
//! into one, such as `{"run<arg_key:x>arguments": "...", "name": "tool"}` where
//! the call intended `{"run": "tool", "arguments": "..."}`.
//!
//! The sentinel is never valid tool input, so repair is gated on its presence:
//! clean arguments pass through untouched, including for every other provider.
//! Only the shapes fx has observed are rebuilt; anything else is left alone so
//! the tool's own decoder still reports the problem instead of guessing.
const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

const marker = "<arg_key:";
const marker_close = "</arg_key:";

const Fused = struct {
    first: []const u8,
    second: []const u8,
    value: std.json.Value,
};

/// Returns the repaired JSON, or null when `raw` needs no repair. The caller
/// owns a non-null result.
pub fn repair(alloc: Allocator, tool_name: []const u8, raw: []const u8) !?[]u8 {
    if (std.mem.find(u8, raw, marker) == null) return null;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{ .allocate = .alloc_always }) catch return null;
    if (parsed != .object) return null;

    var fused: std.ArrayList(Fused) = .empty;
    var iterator = parsed.object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        const start = std.mem.find(u8, key, marker) orelse continue;
        const after = key[start + marker.len ..];
        const end = std.mem.findScalar(u8, after, '>') orelse continue;
        var second = std.mem.trim(u8, after[end + 1 ..], " \t\r\n");
        if (std.mem.find(u8, second, marker_close)) |close| second = std.mem.trim(u8, second[0..close], " \t\r\n");
        if (second.len == 0) continue;
        try fused.append(arena, .{
            .first = std.mem.trim(u8, key[0..start], " \t\r\n"),
            .second = second,
            .value = entry.value_ptr.*,
        });
    }
    if (fused.items.len == 0) return null;

    var out: std.json.ObjectMap = .empty;
    iterator = parsed.object.iterator();
    while (iterator.next()) |entry| {
        if (std.mem.find(u8, entry.key_ptr.*, marker) != null) continue;
        try out.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }

    for (fused.items) |item| {
        if (rebuild(&out, arena, tool_name, item)) continue;
        // Unknown shape: keep the key the value belongs to and drop the markup.
        try out.put(arena, item.second, item.value);
    }

    var writer: std.Io.Writer.Allocating = .init(alloc);
    errdefer writer.deinit();
    text_utils.writeJsonCompact(std.json.Value{ .object = out }, &writer.writer) catch return error.OutOfMemory;
    return try writer.toOwnedSlice();
}

/// Rebuilds the shapes a model with this serialization has actually produced.
/// Returns true when it handled `item`.
fn rebuild(out: *std.json.ObjectMap, arena: Allocator, tool_name: []const u8, item: Fused) bool {
    if (std.mem.eql(u8, tool_name, "toolbox")) {
        if (std.mem.eql(u8, item.first, "run") and std.mem.eql(u8, item.second, "arguments")) {
            const target = takeString(out, "name") orelse return false;
            out.put(arena, "run", .{ .string = target }) catch return false;
            out.put(arena, "arguments", item.value) catch return false;
            return true;
        }
        if (std.mem.eql(u8, item.first, "open") and std.mem.eql(u8, item.second, "kind")) {
            const target = takeString(out, "server") orelse return false;
            out.put(arena, "open", .{ .string = target }) catch return false;
            out.put(arena, "kind", item.value) catch return false;
            return true;
        }
        if (std.mem.eql(u8, item.first, "search") and std.mem.eql(u8, item.second, "server")) {
            if (!out.contains("search")) out.put(arena, "search", .{ .string = "" }) catch return false;
            out.put(arena, "server", item.value) catch return false;
            return true;
        }
        if (std.mem.eql(u8, item.first, "search") and std.mem.eql(u8, item.second, "query")) {
            out.put(arena, "search", item.value) catch return false;
            return true;
        }
    }
    return false;
}

fn takeString(out: *std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = out.get(key) orelse return null;
    const text = switch (value) {
        .string => |text| text,
        else => return null,
    };
    _ = out.orderedRemove(key);
    return text;
}

test "clean arguments pass through untouched" {
    const raw = "{\"action\":\"run\",\"command\":\"printf ok\"}";
    const result = try repair(std.testing.allocator, "shell", raw);
    defer if (result) |text| std.testing.allocator.free(text);
    try std.testing.expect(result == null);
}

test "toolbox run fused with arguments and a name sibling" {
    const raw = "{\"run<arg_key:6124c78e>arguments\": \"{\\\"query\\\":\\\"spotlight\\\"}\", \"name\": \"mcp_codegraph_codegraph_explore\"}";
    const result = (try repair(std.testing.allocator, "toolbox", raw)).?;
    defer std.testing.allocator.free(result);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), result, .{});
    const object = parsed.object;
    try std.testing.expectEqualStrings("mcp_codegraph_codegraph_explore", object.get("run").?.string);
    try std.testing.expectEqualStrings("{\"query\":\"spotlight\"}", object.get("arguments").?.string);
    try std.testing.expect(object.get("name") == null);
}

test "toolbox open fused with kind and a server sibling" {
    const raw = "{\"open<arg_key:6124c78e>kind\": \"mcp_server\", \"server\": \"codegraph\"}";
    const result = (try repair(std.testing.allocator, "toolbox", raw)).?;
    defer std.testing.allocator.free(result);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), result, .{});
    const object = parsed.object;
    try std.testing.expectEqualStrings("codegraph", object.get("open").?.string);
    try std.testing.expectEqualStrings("mcp_server", object.get("kind").?.string);
    try std.testing.expect(object.get("server") == null);
}

test "toolbox search fused with server keeps other fields" {
    const raw = "{\"search<arg_key:6124c78e>server\": \"codegraph\", \"limit\": 10}";
    const result = (try repair(std.testing.allocator, "toolbox", raw)).?;
    defer std.testing.allocator.free(result);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), result, .{});
    const object = parsed.object;
    try std.testing.expectEqualStrings("", object.get("search").?.string);
    try std.testing.expectEqualStrings("codegraph", object.get("server").?.string);
    try std.testing.expectEqual(@as(i64, 10), object.get("limit").?.integer);
}

test "unknown fused shape keeps the value's key" {
    const raw = "{\"unknown<arg_key:6124c78e>other\": 7}";
    const result = (try repair(std.testing.allocator, "shell", raw)).?;
    defer std.testing.allocator.free(result);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), result, .{});
    try std.testing.expectEqual(@as(i64, 7), parsed.object.get("other").?.integer);
}
