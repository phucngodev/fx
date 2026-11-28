//! Best-effort reporter for Code's `cde` status channel.
//!
//! Code exposes a private Unix socket to agents running in one of its
//! terminals. fx writes newline-delimited JSON events to it so Code can show
//! the agent's state in its sidebar. The socket is local, same-user, and
//! carries only lifecycle status: no prompts, code, file contents, tool
//! output, or credentials. Every failure is ignored so reporting can never
//! block or terminate a session.
//!
//! See `code-cde-fx-integration.md` at the repository root.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host_target = @import("../hosts/target.zig");
const jsonrpc = @import("../../acp/jsonrpc.zig");

pub const agent_name = "fx";

/// The exact kinds Code folds into its session indicators.
pub const Kind = enum {
    sessionStarted,
    turnStarted,
    working,
    needsInput,
    turnEnded,
    sessionEnded,
};

const max_detail_bytes = 512;
const max_line_bytes = 64 * 1024;
const max_cwd_bytes = 4096;
const max_queue_events = 128;
const reporter_idle_ns = 1_000_000_000;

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
    queue: std.ArrayList([]u8) = .empty,
    reporter: ?std.Thread = null,
    stop_requested: bool = false,

    /// Reporting is opt-in through the environment Code sets in an agent pane.
    /// Both the socket and the surface id are required; without a live surface
    /// Code drops the event anyway.
    pub fn initFromEnv(self: *Client, alloc: std.mem.Allocator) void {
        if (comptime host_target.is_wasm) return;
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
        alloc.free(self.socket_path);
        alloc.free(self.surface_id);
        if (self.workspace_id.len > 0) alloc.free(self.workspace_id);
        if (self.session_id.len > 0) alloc.free(self.session_id);
        if (self.cwd.len > 0) alloc.free(self.cwd);
        self.* = .{};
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

        var line: std.Io.Writer.Allocating = .init(alloc);
        defer line.deinit();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const now = @max(io_mod.milliTimestamp(), self.last_ms + 1);
        self.last_ms = now;
        writeEvent(&line.writer, .{
            .kind = kind,
            .session_id = self.session_id,
            .surface_id = self.surface_id,
            .workspace_id = self.workspace_id,
            .cwd = self.cwd,
            .at_ms = now,
            .detail = detail[0..@min(detail.len, max_detail_bytes)],
        }) catch |err| {
            debug_trace.logf("code_cde", "format failed kind={s} err={s}", .{ @tagName(kind), @errorName(err) });
            return;
        };
        if (line.written().len > max_line_bytes) {
            debug_trace.logf("code_cde", "event too large kind={s}", .{@tagName(kind)});
            return;
        }
        const owned = line.toOwnedSlice() catch return;

        // Without a thread, keep the old synchronous best-effort behavior.
        if (self.reporter == null) {
            self.sendLine(owned) catch |err| {
                debug_trace.logf("code_cde", "send failed kind={s} err={s}", .{ @tagName(kind), @errorName(err) });
            };
            alloc.free(owned);
            return;
        }

        self.enqueueLocked(io, owned);
    }

    /// Caller holds the mutex and owns `line` until this returns. Dropping the
    /// oldest keeps the newest state, which is all Code folds into its
    /// indicator, and never blocks the producer on a full queue.
    fn enqueueLocked(self: *Client, io: std.Io, line: []u8) void {
        const alloc = self.alloc.?;
        if (self.queue.items.len >= max_queue_events) {
            const dropped = self.queue.orderedRemove(0);
            alloc.free(dropped);
            debug_trace.logf("code_cde", "queue full, dropped oldest event", .{});
        }
        self.queue.append(alloc, line) catch {
            alloc.free(line);
            return;
        };
        self.wake.signal(io);
    }

    fn sendLine(self: *Client, line: []const u8) !void {
        const address = try std.Io.net.UnixAddress.init(self.socket_path);
        var stream = try address.connect(io_mod.getIo());
        defer stream.close(io_mod.getIo());
        var buffer: [1024]u8 = undefined;
        var stream_writer = stream.writer(io_mod.getIo(), &buffer);
        try stream_writer.interface.writeAll(line);
        try stream_writer.interface.flush();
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

    fn stopReporter(self: *Client) void {
        const thread = self.reporter orelse return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.stop_requested = true;
        self.wake.signal(io);
        self.mutex.unlock(io);
        thread.join();
        self.reporter = null;
        // Shutdown only has to stop; events still queued can be lost.
        const alloc = self.alloc.?;
        for (self.queue.items) |line| alloc.free(line);
        self.queue.deinit(alloc);
    }

    fn reporterMain(self: *Client) void {
        const io = io_mod.getIo();
        while (true) {
            self.mutex.lockUncancelable(io);
            while (self.queue.items.len == 0 and !self.stop_requested) {
                self.wake.waitTimeout(io, &self.mutex, .{ .duration = .{
                    .raw = .fromNanoseconds(reporter_idle_ns),
                    .clock = .awake,
                } }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => {
                        self.mutex.unlock(io);
                        return;
                    },
                };
            }
            if (self.queue.items.len == 0) {
                self.mutex.unlock(io);
                if (self.stop_requested) return;
                continue;
            }
            const line = self.queue.orderedRemove(0);
            self.mutex.unlock(io);
            defer self.alloc.?.free(line);
            self.sendLine(line) catch |err| {
                debug_trace.logf("code_cde", "send failed err={s}", .{@errorName(err)});
            };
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
    try jsonrpc.writeJsonStr(@tagName(event.kind), w);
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
        try jsonrpc.writeJsonStr(event.cwd[0..@min(event.cwd.len, max_cwd_bytes)], w);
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
        .kind = .sessionEnded,
        .session_id = "",
        .surface_id = "term-uuid",
        .workspace_id = "",
        .cwd = "",
        .at_ms = 0,
        .detail = "done\n\"quoted\"",
    });
    try std.testing.expect(std.mem.find(u8, out.written(), "\\n\\\"quoted\\\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "sessionID") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "workspaceID") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "cwd") == null);
}

test "reporter queue drops the oldest event when full" {
    var client: Client = .{ .enabled = true, .alloc = std.testing.allocator };
    defer {
        for (client.queue.items) |line| std.testing.allocator.free(line);
        client.queue.deinit(std.testing.allocator);
    }

    const io = std.testing.io;
    client.mutex.lockUncancelable(io);
    defer client.mutex.unlock(io);
    var index: usize = 0;
    while (index < max_queue_events + 4) : (index += 1) {
        const line = std.testing.allocator.dupe(u8, "event\n") catch @panic("test OOM");
        client.enqueueLocked(io, line);
    }
    try std.testing.expectEqual(@as(usize, max_queue_events), client.queue.items.len);
}
