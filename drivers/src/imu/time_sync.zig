//! Timestamp correlation without I/O. The caller brackets every counter read.
const std = @import("std");

pub const TimeSync = Clock(u24, true);

pub fn ChipClock(comptime Count: type) type {
    return Clock(Count, false);
}

fn Clock(comptime Count: type, comptime legacy: bool) type {
    return struct {
        const Self = @This();
        pub const tick_us = 25;
        pub const anchor_limit_us = 100_000_000;
        // Keep a 100 us reserve below the 256-tick low-byte carry interval
        // (AN5130 §6.5). The +2 tick tolerance must also fit below 256.
        pub const max_pair_us = (256 - 4) * tick_us;
        const wrap: i64 = @as(i64, 1) << @bitSizeOf(Count);

        pub const Pair = struct {
            chip: Count,
            midpoint: u64,
            width: u32,
        };

        const Anchor = struct { pair: Pair, ticks: i64 };
        nominal_q16: i64 = tick_us << 16,
        window_us: u64 = 1_000_000,
        latest: ?Anchor = null,
        reference: ?Anchor = null,
        candidate: ?Anchor = null,
        rejected_pairs: u32 = 0,
        // Microseconds per chip tick in Q16.
        rate: i64 = tick_us << 16,

        pub fn validate(a: Count, b: Count, t0: u64, t1: u64, t2: u64, pair_limit_us: u16) ?Pair {
            if (t1 < t0 or t2 < t1 or t2 - t0 > @min(pair_limit_us, max_pair_us)) return null;
            if (b -% a > (t2 - t0) / tick_us + 2) return null;
            return .{ .chip = b, .midpoint = t1 + (t2 - t1) / 2, .width = @intCast(t2 - t1) };
        }

        pub fn usable(self: Self, now: u64) bool {
            const latest = self.latest orelse return false;
            return now -| latest.pair.midpoint < anchor_limit_us;
        }

        /// Choose the wrap closest to a nonnegative host interval.
        pub const unwrap = if (legacy) legacy_unwrap else unwrap_ticks;

        fn legacy_unwrap(from: Count, to: Count, elapsed_us: u64) ?i64 {
            return (Self{}).unwrap_ticks(from, to, elapsed_us);
        }

        pub fn init(nominal_q16: i64, window_us: u64) Self {
            std.debug.assert(nominal_q16 > 0 and window_us > 0);
            return .{ .nominal_q16 = nominal_q16, .rate = nominal_q16, .window_us = window_us };
        }

        pub fn rebase(self: *Self) void {
            self.latest = null;
            self.reference = null;
            self.candidate = null;
        }

        pub fn frame_pair(index: Count, t_a: u64, t_b: u64, slow_period_us: u32, limit_us: u32) ?Pair {
            if (t_b < t_a or t_b - t_a > limit_us or t_a < slow_period_us) return null;
            const width = t_b - t_a + slow_period_us;
            if (width > std.math.maxInt(u32)) return null;
            return .{ .chip = index, .midpoint = t_a - slow_period_us + width / 2, .width = @intCast(width) };
        }

        fn unwrap_ticks(self: Self, from: Count, to: Count, elapsed_us: u64) ?i64 {
            if (elapsed_us >= anchor_limit_us) return null;
            const expected: i64 = @intCast((@as(u128, elapsed_us) << 16) / @as(u64, @intCast(self.nominal_q16)));
            const delta: i64 = to -% from;
            return delta + @divFloor(expected - delta + wrap / 2, wrap) * wrap;
        }

        /// Returns true when a previously established epoch expired.
        pub fn observe(self: *Self, pair: Pair) bool {
            const old = self.latest;
            const expired = old != null and !self.usable(pair.midpoint);
            if (expired) {
                self.reference = null;
                self.candidate = null;
                self.rate = self.nominal_q16;
            }
            const ticks = if (old != null and !expired)
                old.?.ticks + self.unwrap_ticks(old.?.pair.chip, pair.chip, pair.midpoint -| old.?.pair.midpoint).?
            else
                @as(i64, pair.chip);
            const anchor: Anchor = .{ .pair = pair, .ticks = ticks };
            self.latest = anchor;
            const reference = self.reference orelse {
                self.reference = anchor;
                return expired;
            };
            const candidate = self.candidate orelse anchor;
            if (pair.width <= candidate.pair.width) self.candidate = anchor;
            if (pair.midpoint -| reference.pair.midpoint >= self.window_us) {
                const next = self.candidate.?;
                if (next.pair.midpoint -| reference.pair.midpoint >= self.window_us / 2 and next.ticks > reference.ticks) {
                    const estimate = @divTrunc(@as(i64, @intCast(next.pair.midpoint - reference.pair.midpoint)) << 16, next.ticks - reference.ticks);
                    // This range also bounds extrapolation and rejects implausible anchors.
                    self.rate += @divTrunc(std.math.clamp(estimate, @divTrunc(self.nominal_q16, 2), self.nominal_q16 * 2) - self.rate, 4);
                    self.reference = next;
                    self.candidate = null;
                } else {
                    self.candidate = anchor;
                }
            }
            return expired;
        }

        pub fn host_time(self: Self, chip: Count) ?u64 {
            const latest = self.latest orelse return null;
            const reference = self.reference orelse return null;
            const delta: @Int(.signed, @bitSizeOf(Count)) = @bitCast(chip -% latest.pair.chip);
            // Use the current bracket to bound phase error even before rate has
            // converged. Prefer the older prediction to the extent its narrow
            // bracket outweighs the current one.
            const reference_span = @divTrunc((latest.ticks - reference.ticks) * self.rate, 1 << 16);
            const span: i64 = @intCast(latest.pair.midpoint -| reference.pair.midpoint);
            const width: i64 = latest.pair.width;
            const correction = std.math.clamp(reference_span - span, -@divTrunc(width, 2), @divTrunc(width, 2));
            const weight = @max(1, width + reference.pair.width);
            const offset = @divTrunc(@as(i64, delta) * self.rate, 1 << 16) + @divTrunc(correction * width, weight);
            return if (offset < 0)
                latest.pair.midpoint -| @as(u64, @intCast(-offset))
            else
                latest.pair.midpoint +| @as(u64, @intCast(offset));
        }
    };
}

test "timestamp pair rejects torn counter and preemption, including wrap" {
    try std.testing.expectEqual(@as(u24, 1), TimeSync.validate(0xfffffe, 1, 0, 80, 200, 2000).?.chip);
    try std.testing.expect(TimeSync.validate(100, 356, 0, 50, 100, 2000) == null);
    try std.testing.expect(TimeSync.validate(356, 100, 0, 50, 100, 2000) == null);
    try std.testing.expect(TimeSync.validate(100, 100, 0, 50, 2001, 2000) == null);
    try std.testing.expect(TimeSync.validate(100, 190, 0, 2285, TimeSync.max_pair_us, TimeSync.max_pair_us) != null);
    try std.testing.expect(TimeSync.validate(100, 356, 0, 2285, TimeSync.max_pair_us, TimeSync.max_pair_us) == null);
    try std.testing.expect(TimeSync.validate(356, 100, 0, 2285, TimeSync.max_pair_us, TimeSync.max_pair_us) == null);
    try std.testing.expect(TimeSync.validate(100, 190, 0, 2285, TimeSync.max_pair_us + 1, 65535) == null);
    try std.testing.expectEqual(@as(?i64, 3), TimeSync.unwrap(0xfffffe, 1, 75));
    try std.testing.expect(TimeSync.unwrap(0, 1, TimeSync.anchor_limit_us) == null);
}

test "TimeSync tracks drift and expires an old anchor" {
    var sync: TimeSync = .{};
    for (0..25) |i| {
        const n: u32 = @intCast(i);
        try std.testing.expect(!sync.observe(.{ .chip = @intCast(n * 40_000), .midpoint = n * 1_020_000 + 100, .width = 12 }));
    }
    try std.testing.expectApproxEqAbs(@as(f64, 25.5), @as(f64, @floatFromInt(sync.rate)) / 65536, 0.01);
    const last: u64 = 24 * 1_020_000 + 100;
    try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(last - 1020)), @as(f64, @floatFromInt(sync.host_time(959_960).?)), 2);
    try std.testing.expect(sync.usable(last + TimeSync.anchor_limit_us - 1));
    try std.testing.expect(!sync.usable(last + TimeSync.anchor_limit_us));
    try std.testing.expect(sync.observe(.{ .chip = 7, .midpoint = last + TimeSync.anchor_limit_us, .width = 10 }));
}

test "frame-count pairs include quantization and reject oversized or reversed brackets" {
    const C = ChipClock(u32);
    const pair = C.frame_pair(19, 200_000, 200_100, 100_000, 100).?;
    try std.testing.expectEqual(@as(u64, 150_050), pair.midpoint);
    try std.testing.expectEqual(@as(u32, 100_100), pair.width);
    try std.testing.expect(C.frame_pair(19, 200_000, 200_101, 100_000, 100) == null);
    try std.testing.expect(C.frame_pair(19, 200_100, 200_000, 100_000, 100) == null);
    try std.testing.expect(C.frame_pair(0, 10, 20, 100_000, 100) == null);
}

test "ChipClock converges at 10 and 1125 Hz and rebase preserves rate" {
    const C = ChipClock(u32);
    for ([_]u32{ 10, 1125 }) |hz| {
        const nominal = @divTrunc(@as(i64, 1_000_000) * 65536, hz);
        const period = 1_000_000.0 / @as(f64, @floatFromInt(hz));
        const window: u64 = @max(1_000_000, @as(u64, @intCast(nominal)) * 256 / 65536);
        var sync = C.init(nominal, window);
        var previous: u64 = 0;
        for (0..16_000) |i| {
            const index: u32 = @intCast(i);
            const actual = period * 1.01;
            const at: u64 = @intFromFloat(@as(f64, @floatFromInt(i + 2)) * actual);
            const phase: u64 = @intFromFloat(actual * @as(f64, @floatFromInt(i % 7)) / 7);
            const pair = C.frame_pair(index, at + phase, at + phase + 100, @intFromFloat(period / 0.9), 100).?;
            _ = sync.observe(pair);
            const host = sync.host_time(index).?;
            try std.testing.expect(host >= previous);
            previous = host;
        }
        const bound = (period / 0.9 + 100) / (@as(f64, @floatFromInt(window)) / 2);
        try std.testing.expectApproxEqRel(period * 1.01, @as(f64, @floatFromInt(sync.rate)) / 65536, bound);
        const rate = sync.rate;
        sync.rebase();
        try std.testing.expectEqual(rate, sync.rate);
        try std.testing.expect(sync.latest == null and !sync.usable(previous));
        try std.testing.expectEqual(@as(?i64, 3), sync.unwrap(0xffff_fffe, 1, @intFromFloat(period * 3)));
    }
}
