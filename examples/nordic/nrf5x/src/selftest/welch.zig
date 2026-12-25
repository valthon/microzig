//! Welch's t-test accumulator of the CC310 timing self-tests (docs/design/nrf-cc310.md,
//! Constant time): `cc310_timing`'s opcode t-tests and the KAT's whole-call t-tests.
const std = @import("std");

/// |t| at or over this is a timing difference between the two classes.
pub const threshold = 4.5;

pub const Stats = struct {
    count: u32 = 0,
    mean: f64 = 0,
    squared: f64 = 0,
    max: u32 = 0,

    pub fn add(self: *Stats, cycles: u32) void {
        self.count += 1;
        const value: f64 = @floatFromInt(cycles);
        const delta = value - self.mean;
        self.mean += delta / @as(f64, @floatFromInt(self.count));
        self.squared += delta * (value - self.mean);
        self.max = @max(self.max, cycles);
    }

    fn variance_over_n(self: Stats) f64 {
        const n: f64 = @floatFromInt(self.count);
        return self.squared / ((n - 1) * n);
    }

    /// A zero error makes any nonzero difference infinite in its own direction, and no
    /// difference zero. A side with fewer than two samples has no variance: t is NaN, which no
    /// threshold comparison passes.
    pub fn welch(a: Stats, b: Stats) f64 {
        const difference = a.mean - b.mean;
        const denominator = @sqrt(a.variance_over_n() + b.variance_over_n());
        if (denominator == 0) return if (difference == 0) 0 else std.math.copysign(std.math.inf(f64), difference);
        return difference / denominator;
    }
};

test "equal classes give t near zero and a shifted class a large t" {
    var a: Stats = .{};
    var b: Stats = .{};
    var shifted: Stats = .{};
    for (0..64) |i| {
        const jitter: u32 = @intCast(i % 7);
        a.add(1000 + jitter);
        b.add(1000 + (jitter + 3) % 7);
        shifted.add(1100 + jitter);
    }
    try std.testing.expect(@abs(Stats.welch(a, b)) < threshold);
    try std.testing.expect(@abs(Stats.welch(a, shifted)) >= threshold);
    try std.testing.expectEqual(1106, shifted.max);
    var flat: Stats = .{};
    flat.add(5);
    flat.add(5);
    try std.testing.expectEqual(0, Stats.welch(flat, flat));
    var raised: Stats = .{};
    raised.add(6);
    raised.add(6);
    try std.testing.expectEqual(std.math.inf(f64), Stats.welch(raised, flat));
    try std.testing.expectEqual(-std.math.inf(f64), Stats.welch(flat, raised));
    var single: Stats = .{};
    single.add(5);
    try std.testing.expect(!(@abs(Stats.welch(single, flat)) < threshold));
}
