//! App-side wiring for the Code `cde` status reporter.
//!
//! The reporter only reads data the app already holds. It never takes a
//! callback from the agent runtime, so CLI, ACP, and libfx are unaffected.

const std = @import("std");
const code_cde = @import("../code_cde/code_cde.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

/// Code folds a detail onto one notification line; keep it short.
const notification_detail_bytes = 200;

pub fn configure(app: anytype) void {
    if (comptime !@hasField(@TypeOf(app.*), "code_cde")) return;
    app.code_cde.initFromEnv(app.alloc);
    if (!app.code_cde.enabled) return;
    syncIdentity(app);
    app.code_cde.report(.session_started, "");
}

pub fn turnStarted(app: anytype) void {
    if (comptime !@hasField(@TypeOf(app.*), "code_cde")) return;
    if (!app.code_cde.enabled) return;
    syncIdentity(app);
    app.code_cde.report(.turn_started, "");
}

pub fn turnEnded(app: anytype, detail: []const u8) void {
    if (comptime !@hasField(@TypeOf(app.*), "code_cde")) return;
    if (!app.code_cde.enabled) return;
    app.code_cde.report(.turn_ended, detail);
}

pub fn working(app: anytype, detail: []const u8) void {
    if (comptime !@hasField(@TypeOf(app.*), "code_cde")) return;
    if (!app.code_cde.enabled) return;
    app.code_cde.report(.working, detail);
}

pub fn needsInput(app: anytype, detail: []const u8) void {
    if (comptime !@hasField(@TypeOf(app.*), "code_cde")) return;
    if (!app.code_cde.enabled) return;
    app.code_cde.report(.needs_input, detail);
}

pub fn sessionEnded(app: anytype) void {
    if (comptime !@hasField(@TypeOf(app.*), "code_cde")) return;
    if (!app.code_cde.enabled) return;
    app.code_cde.reportNow(.session_ended, "");
}

/// Maps an applied worker event onto Code's status channel. The TUI presents a
/// prompt card before the worker admits it, so an ordinary interactive turn
/// arrives as `begin_presented_prompt`, not `begin_prompt`; skills and recovery
/// have their own begin variants. All of them start a turn, and Code must see
/// the same working indicator for each one (R1.8, R1.7). A question reports
/// through `dispatchAttentionRequired` instead, once, when it becomes active.
pub fn reportWorkerEvent(app: anytype, event: *const worker_runtime.WorkerEvent) void {
    if (comptime !@hasField(@TypeOf(app.*), "code_cde")) return;
    if (!app.code_cde.enabled) return;
    // Borrow the union: copying every event by value would duplicate its
    // largest payload on the main loop even for events Code ignores.
    switch (event.*) {
        .begin_prompt,
        .begin_prompt_with_skill_bindings,
        .begin_presented_prompt,
        .begin_resumed_prompt,
        .begin_continued_prompt,
        => turnStarted(app),
        .finish_prompt => |finished| turnEnded(app, turnEndDetail(finished)),
        .tool_lifecycle => |lifecycle| switch (lifecycle.*) {
            .authoritative_started => |started| working(app, started.tool_name),
            else => {},
        },
        else => {},
    }
}

/// Code shows `turnEnded.detail` in its system notification. Send the first
/// meaningful line of the answer, not a constant, so the notification says
/// what the turn actually did. An empty display projection falls back to the
/// retained answer; an interrupted turn still reports its partial answer. The
/// slice is borrowed from the finished turn.
fn turnEndDetail(finished: *const types.FinishedPrompt) []const u8 {
    const text = switch (finished.turn) {
        .assistant => |turn| blk: {
            if (finished.presentation_text) |shown| {
                if (shown.len > 0) break :blk shown;
            }
            break :blk turn.assistant;
        },
        .interrupted => |turn| turn.assistant orelse "",
        .compacted_summary => |turn| turn.summary,
    };
    const line = firstMeaningfulLine(text);
    if (line.len > 0) return text_utils.utf8PrefixByBytes(line, notification_detail_bytes);
    return switch (finished.turn) {
        .assistant => "Done",
        .interrupted => "Stopped",
        .compacted_summary => "Context compacted",
    };
}

/// The first line that carries words. Blank lines, code fences, and horizontal
/// rules say nothing in a one-line notification.
fn firstMeaningfulLine(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len == 0) continue;
        if (std.mem.startsWith(u8, trimmed, "```")) continue;
        if (std.mem.eql(u8, trimmed, "---") or
            std.mem.eql(u8, trimmed, "***") or
            std.mem.eql(u8, trimmed, "___")) continue;
        const line = stripMarkdownPrefix(trimmed);
        if (line.len > 0) return line;
    }
    return "";
}

/// Notifications show plain text, so a Markdown heading such as "## Review"
/// would arrive as the literal "## Review". Remove the decoration a formatter
/// adds at the start of a line, not the words it wraps.
fn stripMarkdownPrefix(raw: []const u8) []const u8 {
    var text = std.mem.trim(u8, raw, " \t");
    var hashes: usize = 0;
    while (hashes < text.len and text[hashes] == '#') : (hashes += 1) {}
    if (hashes > 0 and hashes < text.len and (text[hashes] == ' ' or text[hashes] == '\t')) {
        text = std.mem.trimStart(u8, text[hashes..], " \t");
    }
    if (text.len > 0 and (text[0] == '>' or text[0] == '-' or text[0] == '*' or text[0] == '+')) {
        text = std.mem.trimStart(u8, text[1..], " \t");
    }
    if (text.len >= 4 and (std.mem.startsWith(u8, text, "**") and std.mem.endsWith(u8, text, "**"))) {
        text = text[2 .. text.len - 2];
    }
    if (text.len >= 2 and text[0] == '`' and text[text.len - 1] == '`') {
        text = text[1 .. text.len - 1];
    }
    return std.mem.trim(u8, text, " \t");
}

fn syncIdentity(app: anytype) void {
    const App = @TypeOf(app.*);
    if (comptime @hasField(App, "workspace_root")) {
        app.code_cde.setCwd(app.workspace_root);
    }
    if (comptime @hasField(App, "main_agent")) {
        if (@import("../app/app_session_runtime.zig").Runtime(App).activeSessionId(&app.main_agent)) |id| {
            app.code_cde.setSession(id);
        }
    }
}

test "every worker begin variant reports turnStarted to Code" {
    const Recorder = struct {
        enabled: bool = true,
        kinds: std.ArrayList(code_cde.Kind) = .empty,
        cwd: []const u8 = "",

        fn report(self: *@This(), kind: code_cde.Kind, detail: []const u8) void {
            _ = detail;
            self.kinds.append(std.testing.allocator, kind) catch @panic("test OOM");
        }
        fn setCwd(self: *@This(), path: []const u8) void {
            self.cwd = path;
        }
        fn setSession(_: *@This(), _: []const u8) void {}
    };
    const FakeApp = struct {
        code_cde: Recorder = .{},
        workspace_root: []const u8 = "/Users/example/project",
    };

    var app = FakeApp{};
    defer app.code_cde.kinds.deinit(std.testing.allocator);

    const begin_events = [_]worker_runtime.WorkerEvent{
        .{ .begin_prompt = &.{ .text = @constCast("hi") } },
        .{ .begin_prompt_with_skill_bindings = &.{ .prompt = .{ .text = @constCast("hi") } } },
        .{ .begin_presented_prompt = 1 },
        .{ .begin_resumed_prompt = .{ .turn_id = 2, .author = .user } },
        .{ .begin_continued_prompt = .{ .turn_id = 3, .author = .user } },
    };
    for (&begin_events) |*event| reportWorkerEvent(&app, event);

    try std.testing.expectEqual(@as(usize, 5), app.code_cde.kinds.items.len);
    for (app.code_cde.kinds.items) |kind| {
        try std.testing.expectEqual(code_cde.Kind.turn_started, kind);
    }
    try std.testing.expectEqualStrings("/Users/example/project", app.code_cde.cwd);
}

test "Code status mapping keeps the tool signal" {
    const Recorder = struct {
        enabled: bool = true,
        kinds: std.ArrayList(code_cde.Kind) = .empty,
        details: std.ArrayList([]const u8) = .empty,

        fn report(self: *@This(), kind: code_cde.Kind, detail: []const u8) void {
            self.kinds.append(std.testing.allocator, kind) catch @panic("test OOM");
            self.details.append(std.testing.allocator, detail) catch @panic("test OOM");
        }
        fn setCwd(_: *@This(), _: []const u8) void {}
        fn setSession(_: *@This(), _: []const u8) void {}
    };
    const FakeApp = struct { code_cde: Recorder = .{} };

    var app = FakeApp{};
    defer app.code_cde.kinds.deinit(std.testing.allocator);
    defer app.code_cde.details.deinit(std.testing.allocator);

    const event: worker_runtime.WorkerEvent = .{ .tool_lifecycle = &.{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "call-1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "shell",
        .activity_kind = .command,
    } } };
    reportWorkerEvent(&app, &event);

    try std.testing.expectEqual(@as(usize, 1), app.code_cde.kinds.items.len);
    try std.testing.expectEqual(code_cde.Kind.working, app.code_cde.kinds.items[0]);
    try std.testing.expectEqualStrings("shell", app.code_cde.details.items[0]);
}

test "a question is reported by attention, not by the worker event" {
    const Recorder = struct {
        enabled: bool = true,
        kinds: std.ArrayList(code_cde.Kind) = .empty,

        fn report(self: *@This(), kind: code_cde.Kind, _: []const u8) void {
            self.kinds.append(std.testing.allocator, kind) catch @panic("test OOM");
        }
        fn setCwd(_: *@This(), _: []const u8) void {}
        fn setSession(_: *@This(), _: []const u8) void {}
    };
    const FakeApp = struct { code_cde: Recorder = .{} };

    var app = FakeApp{};
    defer app.code_cde.kinds.deinit(std.testing.allocator);

    const event: worker_runtime.WorkerEvent = .question_requested;
    reportWorkerEvent(&app, &event);
    try std.testing.expectEqual(@as(usize, 0), app.code_cde.kinds.items.len);
}

test "Code turn-end notification detail uses the first line of the answer" {
    const finished: types.FinishedPrompt = .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("question") },
            .assistant = @constCast("  Answer line one.\nMore detail follows.  "),
        } },
    };
    try std.testing.expectEqualStrings("Answer line one.", turnEndDetail(&finished));

    const heading: types.FinishedPrompt = .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("question") },
            .assistant = @constCast("## Review and fixes\nDetails follow."),
        } },
    };
    try std.testing.expectEqualStrings("Review and fixes", turnEndDetail(&heading));

    const empty: types.FinishedPrompt = .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("question") },
            .assistant = @constCast("   \n  "),
        } },
    };
    try std.testing.expectEqualStrings("Done", turnEndDetail(&empty));

    // An empty display projection must not hide the retained answer.
    const retired_projection: types.FinishedPrompt = .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("question") },
            .assistant = @constCast("Retained answer."),
        } },
        .presentation_text = "",
    };
    try std.testing.expectEqualStrings("Retained answer.", turnEndDetail(&retired_projection));

    // A blank lead and a code fence must not become the notification.
    const fenced: types.FinishedPrompt = .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("question") },
            .assistant = @constCast("\n```sh\nnpm test\n```\n"),
        } },
    };
    try std.testing.expectEqualStrings("npm test", turnEndDetail(&fenced));

    // A stopped turn reports what it said before stopping.
    const stopped: types.FinishedPrompt = .{
        .turn = .{ .interrupted = .{
            .user = .{ .text = @constCast("question") },
            .assistant = @constCast("Partial answer."),
        } },
    };
    try std.testing.expectEqualStrings("Partial answer.", turnEndDetail(&stopped));

    const stopped_empty: types.FinishedPrompt = .{
        .turn = .{ .interrupted = .{
            .user = .{ .text = @constCast("question") },
        } },
    };
    try std.testing.expectEqualStrings("Stopped", turnEndDetail(&stopped_empty));

    const compacted: types.FinishedPrompt = .{
        .turn = .{ .compacted_summary = .{
            .summary = @constCast("Compacted earlier turns."),
            .removed_turn_count = 2,
            .compaction_count = 1,
        } },
    };
    try std.testing.expectEqualStrings("Compacted earlier turns.", turnEndDetail(&compacted));
}
