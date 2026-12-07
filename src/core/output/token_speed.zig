//! Live output token speed for the status line. Callers pass a monotonic
//! millisecond clock in; nothing here reads the clock, allocates, or mutates
//! the window on a read. The window is the last second of output tokens, with
//! the denominator clamped to a short warm-up sample so the first tokens do
//! not report an absurd rate.

const std = @import("std");

/// Sliding window over which `value` counts output tokens.
pub const window_ms: i64 = 1000;
/// Smallest denominator used while the stream is starting.
pub const min_sample_ms: i64 = 50;
/// Timestamp entries kept in the window. Same-millisecond updates merge, so
/// this bounds memory while covering more than one event per millisecond.
const capacity = 512;

const Entry = struct {
    at_ms: i64 = 0,
    tokens: u32 = 0,
};

pub const Engine = struct {
    streaming: bool = false,
    /// True once `start` has run; a value exists from then on, including the
    /// frozen value after `stop`.
    started: bool = false,
    token_count: u64 = 0,
    start_ms: i64 = 0,
    stop_ms: ?i64 = null,
    final_tps: ?f64 = null,
    entries: [capacity]Entry = @splat(.{}),
    /// Index of the oldest live entry.
    head: usize = 0,
    count: usize = 0,

    /// Begins a new stream, clearing the previous window and frozen rate.
    pub fn start(self: *Engine, now_ms: i64) void {
        self.streaming = true;
        self.started = true;
        self.token_count = 0;
        self.start_ms = now_ms;
        self.stop_ms = null;
        self.final_tps = null;
        self.head = 0;
        self.count = 0;
    }

    /// Freezes the current windowed rate at `now_ms`. Repeated calls and calls
    /// before `start` change nothing.
    pub fn stop(self: *Engine, now_ms: i64) void {
        if (!self.streaming) return;
        self.final_tps = self.liveTps(now_ms);
        self.stop_ms = now_ms;
        self.streaming = false;
    }

    /// Records `tokens` output tokens that arrived at `now_ms`.
    pub fn record(self: *Engine, now_ms: i64, tokens: u64) void {
        if (!self.streaming or tokens == 0) return;
        self.token_count +|= tokens;
        self.prune(now_ms -| window_ms);

        const added: u32 = @intCast(@min(tokens, @as(u64, std.math.maxInt(u32))));
        var at_ms = now_ms;
        if (self.count > 0) {
            const newest = (self.head + self.count - 1) % capacity;
            // A backwards clock keeps the array ordered by clamping to the
            // newest timestamp instead of breaking the reverse scan.
            at_ms = @max(at_ms, self.entries[newest].at_ms);
            if (self.entries[newest].at_ms == at_ms) {
                self.entries[newest].tokens +|= added;
                return;
            }
        }
        if (self.count == capacity) {
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
        }
        const tail = (self.head + self.count) % capacity;
        self.entries[tail] = .{ .at_ms = at_ms, .tokens = added };
        self.count += 1;
    }

    /// The live rate while streaming, the rate frozen by `stop` after it.
    /// Null before the first `start`.
    pub fn value(self: *const Engine, now_ms: i64) ?f64 {
        if (!self.started) return null;
        if (self.final_tps) |tps| return tps;
        return self.liveTps(now_ms);
    }

    pub fn isStreaming(self: *const Engine) bool {
        return self.streaming;
    }

    /// Average tokens per second over the whole stream, frozen at stop.
    fn average(self: *const Engine, now_ms: i64) f64 {
        const elapsed = self.elapsedMs(now_ms);
        if (elapsed == 0) return 0;
        return @as(f64, @floatFromInt(self.token_count)) * 1000.0 /
            @as(f64, @floatFromInt(elapsed));
    }

    fn elapsedMs(self: *const Engine, now_ms: i64) u64 {
        if (!self.started) return 0;
        const end_ms = self.stop_ms orelse now_ms;
        if (end_ms <= self.start_ms) return 0;
        return @intCast(end_ms - self.start_ms);
    }

    fn liveTps(self: *const Engine, now_ms: i64) f64 {
        const elapsed = self.elapsedMs(now_ms);
        if (elapsed == 0) return 0;
        const elapsed_in_window: i64 = @intCast(@min(elapsed, @as(u64, @intCast(window_ms))));
        const denominator_ms: u64 = @intCast(@max(min_sample_ms, elapsed_in_window));
        const in_window = self.countSince(now_ms -| window_ms);
        if (in_window == 0) return 0;
        return @as(f64, @floatFromInt(in_window)) * 1000.0 /
            @as(f64, @floatFromInt(denominator_ms));
    }

    fn countSince(self: *const Engine, cutoff_ms: i64) u64 {
        var total: u64 = 0;
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const index = (self.head + self.count - 1 - i) % capacity;
            const entry = self.entries[index];
            if (entry.at_ms <= cutoff_ms) break;
            total +|= entry.tokens;
        }
        return total;
    }

    fn prune(self: *Engine, cutoff_ms: i64) void {
        while (self.count > 0) {
            if (self.entries[self.head].at_ms > cutoff_ms) break;
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
        }
    }
};

/// Formats a status-line label, such as `45.2 tok/s`. Always finite and
/// non-negative so the footer never shows NaN or Infinity.
pub fn formatLabel(buf: []u8, tps: f64) []const u8 {
    const safe = if (std.math.isFinite(tps)) @max(tps, 0) else 0;
    return std.mem.print(buf, "{d:.1} tok/s", .{safe}) catch "0.0 tok/s";
}

const testing = std.testing;

fn near(actual: f64, expected: f64) !void {
    try testing.expect(@abs(actual - expected) < 0.01);
}

test "token speed is idle before start and ignores records outside a stream" {
    var engine = Engine{};
    try testing.expectEqual(@as(?f64, null), engine.value(10_000));
    try testing.expectEqual(@as(f64, 0), engine.average(10_000));
    try testing.expect(!engine.isStreaming());
    engine.record(10_000, 1);
    try testing.expectEqual(@as(u64, 0), engine.token_count);
}

test "token speed reads a steady stream at its true rate" {
    var engine = Engine{};
    engine.start(10_000);
    // One token every 100 ms for two seconds => 10 tokens per second.
    for (0..20) |i| engine.record(10_100 + @as(i64, @intCast(i)) * 100, 1);
    const tps = engine.value(12_000).?;
    try near(tps, 10);
    try near(engine.average(12_000), 10);
}

test "token speed measures a clustered burst over the window, not its own span" {
    var engine = Engine{};
    engine.start(10_000);
    engine.record(11_500, 1);
    engine.record(11_500, 1);
    engine.record(11_500, 1);
    try near(engine.value(11_500).?, 3);
    try near(engine.value(11_520).?, 3);
}

test "token speed counts same-millisecond tokens without reporting zero" {
    var engine = Engine{};
    engine.start(10_000);
    engine.record(12_000, 1);
    engine.record(12_000, 1);
    const tps = engine.value(12_000).?;
    try testing.expect(tps > 0);
    try near(tps, 2);
}

test "token speed reports zero for an empty window and stays finite" {
    var engine = Engine{};
    engine.start(10_000);
    engine.record(10_001, 1);
    const while_active = engine.value(10_001).?;
    try testing.expect(std.math.isFinite(while_active));
    const after = engine.value(10_001 + window_ms + 1).?;
    try testing.expectEqual(@as(f64, 0), after);
    try testing.expect(std.math.isFinite(after));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0.0 tok/s", formatLabel(&buf, after));
}

test "token speed reads are pure and keep the window intact" {
    var engine = Engine{};
    engine.start(10_000);
    for (0..5) |_| engine.record(11_000, 1);
    const first = engine.value(11_000).?;
    for (0..20) |_| try testing.expectEqual(first, engine.value(11_000).?);
    try testing.expectEqual(@as(u64, 5), engine.token_count);
    engine.record(11_010, 1);
    try near(engine.value(11_010).?, 6);
}

test "token speed stop freezes the windowed rate and average, and repeated stops keep the first value" {
    var engine = Engine{};
    engine.start(10_000);
    for (0..10) |i| engine.record(10_100 + @as(i64, @intCast(i)) * 100, 1);
    const live_tps = engine.value(11_000).?;
    const live_avg = engine.average(11_000);
    engine.stop(11_000);
    try testing.expect(!engine.isStreaming());
    try testing.expectEqual(live_tps, engine.value(11_000).?);
    try testing.expectEqual(live_avg, engine.average(11_000));
    // Time passing after stop does not decay the measurement.
    try testing.expectEqual(live_tps, engine.value(71_000).?);
    try testing.expectEqual(live_avg, engine.average(71_000));
    const before_second_stop = engine.value(71_000).?;
    engine.stop(72_000);
    try testing.expectEqual(before_second_stop, engine.value(72_000).?);
}

test "token speed start resets every measurement" {
    var engine = Engine{};
    engine.start(10_000);
    engine.record(10_500, 2);
    engine.stop(10_500);
    engine.start(16_000);
    try testing.expectEqual(@as(u64, 0), engine.token_count);
    try testing.expectEqual(@as(f64, 0), engine.value(16_000).?);
    try testing.expect(engine.isStreaming());
}

test "token speed clamps early tokens to the minimum sample instead of spiking" {
    var engine = Engine{};
    engine.start(10_000);
    engine.record(10_001, 1);
    try near(engine.value(10_001).?, 1000.0 / @as(f64, @floatFromInt(min_sample_ms)));
    try testing.expect(engine.value(10_001).? < 1000);
}

test "token speed never reports a negative rate or duration on a backwards clock" {
    var engine = Engine{};
    engine.start(10_000);
    engine.record(10_500, 1);
    try testing.expect(engine.value(9_500).? >= 0);
    try testing.expect(std.math.isFinite(engine.value(9_500).?));
    try testing.expect(engine.average(9_500) >= 0);
}

test "token speed keeps a bounded window and prunes without reads" {
    var engine = Engine{};
    engine.start(10_000);
    // 5000 tokens, one every 20 ms over 100 seconds.
    for (0..5000) |i| engine.record(10_020 + @as(i64, @intCast(i)) * 20, 1);
    engine.record(110_010, 1);
    try near(engine.value(110_010).?, 51);
    try testing.expectEqual(@as(u64, 5001), engine.token_count);
    try testing.expect(engine.count <= capacity);
}

test "token speed formats labels that are always printable" {
    var engine = Engine{};
    engine.start(10_000);
    for ([_]i64{ 0, 1, min_sample_ms, window_ms, window_ms * 2 }) |advance| {
        const now = 10_000 + advance;
        var buf: [32]u8 = undefined;
        const text = formatLabel(&buf, engine.value(now).?);
        try testing.expect(std.mem.find(u8, text, "NaN") == null);
        try testing.expect(std.mem.find(u8, text, "Infinity") == null);
    }
    var nan_buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0.0 tok/s", formatLabel(&nan_buf, std.math.nan(f64)));
    var inf_buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0.0 tok/s", formatLabel(&inf_buf, std.math.inf(f64)));
}
