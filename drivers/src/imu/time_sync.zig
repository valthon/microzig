//! Timestamp correlation without I/O. The caller brackets every counter read.
const std = @import("std");

pub const TimeSync = struct {
    pub const tick_us = 25;
    pub const anchor_limit_us = 100_000_000;
    // Keep a 100 us reserve below the 256-tick low-byte carry interval
    // (AN5130 §6.5). The +2 tick tolerance must also fit below 256.
    pub const max_pair_us = (256 - 4) * tick_us;
    const wrap = 1 << 24;
    const window_us = 1_000_000;

    pub const Pair = struct {
        chip: u24,
        midpoint: u64,
        width: u16,
    };

    const Anchor = struct { pair: Pair, ticks: i64 };
    latest: ?Anchor = null,
    reference: ?Anchor = null,
    candidate: ?Anchor = null,
    rejected_pairs: u32 = 0,
    // Microseconds per chip tick in Q16.
    rate: i64 = tick_us << 16,

    pub fn validate(a: u24, b: u24, t0: u64, t1: u64, t2: u64, pair_limit_us: u16) ?Pair {
        if (t1 < t0 or t2 < t1 or t2 - t0 > @min(pair_limit_us, max_pair_us)) return null;
        if (b -% a > (t2 - t0) / tick_us + 2) return null;
        return .{ .chip = b, .midpoint = t1 + (t2 - t1) / 2, .width = @intCast(t2 - t1) };
    }

    pub fn usable(self: TimeSync, now: u64) bool {
        const latest = self.latest orelse return false;
        return now -| latest.pair.midpoint < anchor_limit_us;
    }

    /// Choose the wrap closest to a nonnegative host interval.
    pub fn unwrap(from: u24, to: u24, elapsed_us: u64) ?i64 {
        if (elapsed_us >= anchor_limit_us) return null;
        const expected: i64 = @intCast(elapsed_us / tick_us);
        const delta: i64 = to -% from;
        return delta + @divFloor(expected - delta + wrap / 2, wrap) * wrap;
    }

    /// Returns true when a previously established epoch expired.
    pub fn observe(self: *TimeSync, pair: Pair) bool {
        const old = self.latest;
        const expired = old != null and !self.usable(pair.midpoint);
        if (expired) {
            self.reference = null;
            self.candidate = null;
            self.rate = tick_us << 16;
        }
        const ticks = if (old != null and !expired)
            old.?.ticks + unwrap(old.?.pair.chip, pair.chip, pair.midpoint -| old.?.pair.midpoint).?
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
        if (pair.midpoint -| reference.pair.midpoint >= window_us) {
            const next = self.candidate.?;
            if (next.pair.midpoint -| reference.pair.midpoint >= window_us / 2 and next.ticks > reference.ticks) {
                const estimate = @divTrunc(@as(i64, @intCast(next.pair.midpoint - reference.pair.midpoint)) << 16, next.ticks - reference.ticks);
                // This range also bounds extrapolation and rejects implausible anchors.
                self.rate += @divTrunc(std.math.clamp(estimate, tick_us << 15, tick_us << 17) - self.rate, 4);
                self.reference = next;
                self.candidate = null;
            } else {
                self.candidate = anchor;
            }
        }
        return expired;
    }

    pub fn host_time(self: TimeSync, chip: u24) ?u64 {
        const latest = self.latest orelse return null;
        const reference = self.reference orelse return null;
        const delta: i24 = @bitCast(chip -% latest.pair.chip);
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
