//! Best-effort reporter for Code's `cde` status channel.
//!
//! Code exposes a private Unix socket to agents running in one of its
//! terminals. fx writes newline-delimited JSON events to it so Code can show
//! the agent's state in its sidebar. The socket is local, same-user, and
//! carries lifecycle status plus the first line of a finished answer, which
//! Code shows as its notification. It carries no prompts, code, file contents,
//! tool output, or credentials. Every failure is ignored so reporting can
//! never block or terminate a session.
//!
//! See `code-cde-fx-integration.md` at the repository root.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host_target = @import("../hosts/target.zig");
const net_connect = @import("../shared/net_connect.zig");
const text_utils = @import("../shared/text_utils.zig");
const jsonrpc = @import("../../acp/jsonrpc.zig");

pub const agent_name = "fx";

/// The exact kinds Code folds into its session indicators. The wire names are
/// Code's camelCase tags; the fields here use fx's snake_case style.
pub const Kind = enum {
    session_started,
    turn_started,
    working,
    needs_input,
    turn_ended,
    session_ended,
};

fn wireName(kind: Kind) []const u8 {
    return switch (kind) {
        .session_started => "sessionStarted",
        .turn_started => "turnStarted",
        .working => "working",
        .needs_input => "needsInput",
        .turn_ended => "turnEnded",
        .session_ended => "sessionEnded",
    };
}

const max_detail_bytes = 512;
const max_line_bytes = 64 * 1024;
const max_cwd_bytes = 4096;
const max_queue_events = 128;
/// A queued event's write, so a reporter that meets a stalled Code socket
/// returns to the queue instead of blocking forever (R2.3).
const send_timeout_ns: u64 = 250 * std.time.ns_per_ms;
/// Shutdown's own write. Exit stays instant even when Code has stopped
/// reading (R2.5).
const shutdown_send_timeout_ns: u64 = 100 * std.time.ns_per_ms;

const Queued = struct {
    kind: Kind,
    line: []u8,
};

pub const Client = struct {
    enabled: bool = false,
    mutex: std.Io.Mutex = .init,
    alloc: ?std.mem.Allocator = null,
    socket_path: []u8 = &.{},
    surface_id: []u8 = &.{},
    workspace_id: []u8 = &.{},
    session_id: []u8 = &.{},
    cwd: []u8 = &.{},
    /// Code drops out-of-order events, so timestamps never go backwards.
    last_ms: i64 = 0,
    wake: std.Io.Condition = .init,
    queue: std.ArrayList(Queued) = .empty,
    reporter: ?std.Thread = null,
    stop_requested: bool = false,

    /// Reporting is opt-in through the environment Code sets in an agent pane.
    /// Both the socket and the surface id are required; without a live surface
    /// Code drops the event anyway.
    pub fn initFromEnv(self: *Client, alloc: std.mem.Allocator) void {
        if (comptime host_target.is_wasm) return;
        // A second call would overwrite the first call's buffers and leave
        // that reporter thread reading the new fields.
        if (self.enabled or self.reporter != null) return;
        const socket = io_mod.getenv("CODE_SOCKET") orelse return;
        const surface = io_mod.getenv("CODE_SURFACE_ID") orelse return;
        if (socket.len == 0 or surface.len == 0) return;

        const owned_socket = alloc.dupe(u8, socket) catch return;
        const owned_surface = alloc.dupe(u8, surface) catch {
            alloc.free(owned_socket);
            return;
        };
        var owned_workspace: []u8 = &.{};
        if (io_mod.getenv("CODE_WORKSPACE_ID")) |workspace| {
            if (workspace.len > 0) owned_workspace = alloc.dupe(u8, workspace) catch &.{};
        }
        self.alloc = alloc;
        self.socket_path = owned_socket;
        self.surface_id = owned_surface;
        self.workspace_id = owned_workspace;
        self.enabled = true;
        debug_trace.logf("code_cde", "enabled socket={s} surface={s}", .{ owned_socket, owned_surface });
        self.startReporter();
    }

    pub fn deinit(self: *Client) void {
        const alloc = self.alloc orelse return;
        self.stopReporter();
        self.queue.deinit(alloc);
        alloc.free(self.socket_path);
        alloc.free(self.surface_id);
        if (self.workspace_id.len > 0) alloc.free(self.workspace_id);
        if (self.session_id.len > 0) alloc.free(self.session_id);
        if (self.cwd.len > 0) alloc.free(self.cwd);
        self.* = .{};
    }

    /// Stops the reporter without freeing the identity it reads. The caller
    /// sends its final event synchronously afterwards, so it arrives last.
    pub fn stop(self: *Client) void {
        self.stopReporter();
    }

    /// Replaces the session id reported with later events. The caller owns
    /// `id`; this copies it.
    pub fn setSession(self: *Client, id: []const u8) void {
        if (!self.enabled or id.len == 0) return;
        const alloc = self.alloc.?;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (std.mem.eql(u8, self.session_id, id)) return;
        if (self.session_id.len > 0) alloc.free(self.session_id);
        self.session_id = alloc.dupe(u8, id) catch &.{};
    }

    /// Replaces the directory reported with later events. The caller owns
    /// `path`; this copies it.
    pub fn setCwd(self: *Client, path: []const u8) void {
        if (!self.enabled or path.len == 0) return;
        const alloc = self.alloc.?;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (std.mem.eql(u8, self.cwd, path)) return;
        if (self.cwd.len > 0) alloc.free(self.cwd);
        self.cwd = alloc.dupe(u8, path) catch &.{};
    }

    /// Fire-and-forget. Formats the event and hands the owned line to the
    /// reporter thread, so no caller ever waits on Code's socket. A missing
    /// listener is the ordinary case outside Code and is only traced.
    pub fn report(self: *Client, kind: Kind, detail: []const u8) void {
        if (comptime host_target.is_wasm) return;
        if (!self.enabled) return;
        const alloc = self.alloc.?;
        const io = io_mod.getIo();

        // Reserve the timestamp under the mutex, then format outside it. The
        // app calls setSession, setCwd, and report from its loop thread, so
        // the borrowed identity stays valid while this formats; the mutex
        // only orders the timestamp and queue against the reporter thread.
        self.mutex.lockUncancelable(io);
        const now = @max(io_mod.milliTimestamp(), self.last_ms + 1);
        self.last_ms = now;
        self.mutex.unlock(io);

        const owned = buildLine(self, alloc, kind, detail, now) catch |err| {
            debug_trace.logf("code_cde", "format failed kind={s} err={s}", .{ @tagName(kind), @errorName(err) });
            return;
        };

        // Without a thread, reporting is dropped. The loop must never wait on
        // Code's socket (R2.1); spawn failure is the only way here.
        if (self.reporter == null) {
            debug_trace.logf("code_cde", "reporter unavailable, dropped kind={s}", .{@tagName(kind)});
            alloc.free(owned);
            return;
        }

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stop_requested) {
            alloc.free(owned);
            return;
        }
        self.enqueueLocked(io, .{ .kind = kind, .line = owned });
    }

    /// Sends one event on the caller's thread with a bounded write. Shutdown
    /// uses this for its last event, which must arrive even though the reporter
    /// thread is about to stop (R2.3, R2.5).
    pub fn reportNow(self: *Client, kind: Kind, detail: []const u8) void {
        if (comptime host_target.is_wasm) return;
        if (!self.enabled) return;
        const alloc = self.alloc.?;
        const io = io_mod.getIo();

        self.mutex.lockUncancelable(io);
        const now = @max(io_mod.milliTimestamp(), self.last_ms + 1);
        self.last_ms = now;
        self.mutex.unlock(io);

        const owned = buildLine(self, alloc, kind, detail, now) catch |err| {
            debug_trace.logf("code_cde", "format failed kind={s} err={s}", .{ @tagName(kind), @errorName(err) });
            return;
        };
        defer alloc.free(owned);
        self.sendLine(owned, shutdown_send_timeout_ns) catch |err| {
            debug_trace.logf("code_cde", "send failed kind={s} err={s}", .{ @tagName(kind), @errorName(err) });
        };
    }

    fn buildLine(
        self: *const Client,
        alloc: std.mem.Allocator,
        kind: Kind,
        detail: []const u8,
        at_ms: i64,
    ) ![]u8 {
        var line: std.Io.Writer.Allocating = .init(alloc);
        errdefer line.deinit();
        try writeEvent(&line.writer, .{
            .kind = kind,
            .session_id = self.session_id,
            .surface_id = self.surface_id,
            .workspace_id = self.workspace_id,
            .cwd = self.cwd,
            .at_ms = at_ms,
            .detail = text_utils.utf8PrefixByBytes(detail, max_detail_bytes),
        });
        if (line.written().len > max_line_bytes) return error.EventTooLarge;
        return try line.toOwnedSlice();
    }

    /// Caller holds the mutex and owns `item.line` until this returns. A
    /// working update is the first to go, so a stalled Code cannot push
    /// lifecycle events out of the queue. Otherwise the oldest goes, which
    /// keeps the newest state, and the producer never blocks on a full queue.
    fn enqueueLocked(self: *Client, io: std.Io, item: Queued) void {
        const alloc = self.alloc.?;
        if (self.queue.items.len >= max_queue_events) {
            var drop_index: usize = 0;
            for (self.queue.items, 0..) |queued, index| {
                if (queued.kind == .working) {
                    drop_index = index;
                    break;
                }
            }
            const dropped = self.queue.orderedRemove(drop_index);
            alloc.free(dropped.line);
            debug_trace.logf("code_cde", "queue full, dropped kind={s}", .{@tagName(dropped.kind)});
        }
        self.queue.append(alloc, item) catch {
            alloc.free(item.line);
            return;
        };
        self.wake.signal(io);
    }

    /// Writes one line to Code's socket. The write has a deadline, so a
    /// process that accepts but stops reading cannot hold the reporter
    /// thread, and a stop can join it (R2.3).
    fn sendLine(self: *Client, line: []const u8, timeout_ns: u64) !void {
        const io = io_mod.getIo();
        // A local Unix connect has no std.Io deadline, so open it through the
        // shared non-blocking connect and poll (R2.3). Other platforms keep
        // std's connect; the write below still has a deadline.
        var stream = if (comptime net_connect.unix_supported)
            std.Io.net.Stream{ .socket = try net_connect.connectUnix(io, self.socket_path, timeout_ns) }
        else blk: {
            const address = try std.Io.net.UnixAddress.init(self.socket_path);
            break :blk try address.connect(io);
        };
        defer stream.close(io);

        const timeout: std.Io.Timeout = .{ .duration = .{
            .raw = .fromNanoseconds(timeout_ns),
            .clock = .awake,
        } };
        const deadline = timeout.toDeadline(io);
        var remaining = line;
        while (remaining.len > 0) {
            const completion = try io.operateTimeout(.{ .net_write = .{
                .socket_handle = stream.socket.handle,
                .data = &.{remaining},
            } }, deadline);
            const written = switch (completion) {
                .net_write => |result| try result,
                // The operation submitted above decides the tag.
                else => return error.UnexpectedOperationResult,
            };
            if (written == 0) return error.ConnectionResetByPeer;
            remaining = remaining[written..];
        }
    }

    fn startReporter(self: *Client) void {
        if (comptime host_target.is_wasm or builtin.single_threaded) return;
        if (self.reporter != null) return;
        self.stop_requested = false;
        self.reporter = std.Thread.spawn(.{}, reporterMain, .{self}) catch |err| {
            debug_trace.logf("code_cde", "reporter thread unavailable err={s}", .{@errorName(err)});
            return;
        };
    }

    /// Stops the reporter. Queued events are dropped because exit is instant
    /// (R2.5); the caller sends its final event synchronously afterwards.
    fn stopReporter(self: *Client) void {
        const thread = self.reporter orelse return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.stop_requested = true;
        self.wake.signal(io);
        self.mutex.unlock(io);
        thread.join();
        self.reporter = null;

        const alloc = self.alloc orelse return;
        for (self.queue.items) |item| alloc.free(item.line);
        self.queue.clearRetainingCapacity();
    }

    fn reporterMain(self: *Client) void {
        const io = io_mod.getIo();
        while (true) {
            self.mutex.lockUncancelable(io);
            // The stop signal wakes this, so an idle reporter costs no timer
            // (R3.9).
            while (self.queue.items.len == 0 and !self.stop_requested) {
                self.wake.wait(io, &self.mutex) catch |err| switch (err) {
                    error.Canceled => {
                        self.mutex.unlock(io);
                        return;
                    },
                };
            }
            if (self.stop_requested) {
                self.mutex.unlock(io);
                return;
            }
            const item = self.queue.orderedRemove(0);
            self.mutex.unlock(io);
            self.sendLine(item.line, send_timeout_ns) catch |err| {
                debug_trace.logf("code_cde", "send failed kind={s} err={s}", .{ @tagName(item.kind), @errorName(err) });
            };
            self.alloc.?.free(item.line);
        }
    }
};

const Event = struct {
    kind: Kind,
    session_id: []const u8,
    surface_id: []const u8,
    workspace_id: []const u8,
    cwd: []const u8,
    at_ms: i64,
    detail: []const u8,
};

fn writeEvent(w: *std.Io.Writer, event: Event) !void {
    try w.writeAll("{\"v\":1,\"agent\":");
    try jsonrpc.writeJsonStr(agent_name, w);
    try w.writeAll(",\"kind\":");
    try jsonrpc.writeJsonStr(wireName(event.kind), w);
    if (event.session_id.len > 0) {
        try w.writeAll(",\"sessionID\":");
        try jsonrpc.writeJsonStr(event.session_id, w);
    }
    try w.writeAll(",\"surfaceID\":");
    try jsonrpc.writeJsonStr(event.surface_id, w);
    if (event.workspace_id.len > 0) {
        try w.writeAll(",\"workspaceID\":");
        try jsonrpc.writeJsonStr(event.workspace_id, w);
    }
    if (event.cwd.len > 0) {
        try w.writeAll(",\"cwd\":");
        try jsonrpc.writeJsonStr(text_utils.utf8PrefixByBytes(event.cwd, max_cwd_bytes), w);
    }
    try w.writeAll(",\"at\":\"");
    try writeRfc3339(w, event.at_ms);
    try w.writeAll("\"");
    if (event.detail.len > 0) {
        try w.writeAll(",\"detail\":");
        try jsonrpc.writeJsonStr(event.detail, w);
    }
    try w.writeAll("}\n");
}

/// RFC3339 UTC with millisecond precision, which Code parses as an event time.
fn writeRfc3339(w: *std.Io.Writer, ms: i64) !void {
    const seconds: u64 = @intCast(@divFloor(ms, 1000));
    const millis: u16 = @intCast(@mod(ms, 1000));
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u8, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        millis,
    });
}

test "every kind keeps Code's wire name" {
    const cases = [_]struct { Kind, []const u8 }{
        .{ .session_started, "sessionStarted" },
        .{ .turn_started, "turnStarted" },
        .{ .working, "working" },
        .{ .needs_input, "needsInput" },
        .{ .turn_ended, "turnEnded" },
        .{ .session_ended, "sessionEnded" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], wireName(case[0]));
}

test "cde event uses Code's wire format" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeEvent(&out.writer, .{
        .kind = .working,
        .session_id = "s-1",
        .surface_id = "term-uuid",
        .workspace_id = "ws-uuid",
        .cwd = "/Users/example/project",
        .at_ms = 1_763_786_400_123,
        .detail = "Reading src/main.go",
    });
    try std.testing.expectEqualStrings(
        "{\"v\":1,\"agent\":\"fx\",\"kind\":\"working\",\"sessionID\":\"s-1\",\"surfaceID\":\"term-uuid\",\"workspaceID\":\"ws-uuid\",\"cwd\":\"/Users/example/project\",\"at\":\"2025-11-22T04:40:00.123Z\",\"detail\":\"Reading src/main.go\"}\n",
        out.written(),
    );
}

test "cde event escapes detail and omits fields Code does not need" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeEvent(&out.writer, .{
        .kind = .session_ended,
        .session_id = "",
        .surface_id = "term-uuid",
        .workspace_id = "",
        .cwd = "",
        .at_ms = 0,
        .detail = "done\n\"quoted\"",
    });
    try std.testing.expect(std.mem.find(u8, out.written(), "\"kind\":\"sessionEnded\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\\n\\\"quoted\\\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "sessionID") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "workspaceID") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "cwd") == null);
}

test "detail truncation keeps whole UTF-8 sequences" {
    const alloc = std.testing.allocator;
    var detail: std.ArrayList(u8) = .empty;
    defer detail.deinit(alloc);
    try detail.append(alloc, 'a');
    var index: usize = 0;
    while (index < 300) : (index += 1) try detail.appendSlice(alloc, "\xc3\xa9");

    const client: Client = .{};
    const line = try client.buildLine(alloc, .turn_ended, detail.items, 0);
    defer alloc.free(line);
    // 512 bytes cuts the 2-byte sequence in half without the boundary fix.
    try std.testing.expect(std.unicode.utf8ValidateSlice(line));
}

test "reporter queue drops a working event before a lifecycle event" {
    var client: Client = .{ .enabled = true, .alloc = std.testing.allocator };
    defer {
        for (client.queue.items) |item| std.testing.allocator.free(item.line);
        client.queue.deinit(std.testing.allocator);
    }

    const io = std.testing.io;
    client.mutex.lockUncancelable(io);
    defer client.mutex.unlock(io);
    var index: usize = 0;
    while (index < max_queue_events) : (index += 1) {
        const line = std.testing.allocator.dupe(u8, "event\n") catch @panic("test OOM");
        client.enqueueLocked(io, .{ .kind = .turn_ended, .line = line });
    }
    const working_index = 3;
    client.queue.items[working_index].kind = .working;

    const replacement = std.testing.allocator.dupe(u8, "new\n") catch @panic("test OOM");
    client.enqueueLocked(io, .{ .kind = .session_ended, .line = replacement });

    try std.testing.expectEqual(@as(usize, max_queue_events), client.queue.items.len);
    for (client.queue.items) |item| try std.testing.expect(item.kind != .working);
    try std.testing.expectEqual(Kind.session_ended, client.queue.items[client.queue.items.len - 1].kind);
}
