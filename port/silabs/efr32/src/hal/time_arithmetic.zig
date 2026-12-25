const std = @import("std");

pub const half_period: u32 = 1 << 31;

/// Sample the epoch before CNT. An unmatched counter top bit adds a pending
/// half period until the handler advances the epoch.
pub fn ticks(half_periods: u32, counter: u32) u64 {
    return @as(u64, half_periods) * half_period + (counter ^ ((half_periods & 1) * half_period));
}

/// Half the range of the cycle counter. The other half is how late a poll can
/// come and still see that the deadline has passed.
pub const longest_budget: u32 = 1 << 31;

/// Null if the time is longer than `longest_budget`.
pub fn cycle_budget(us: u32, mhz: u32) ?u32 {
    const budget = std.math.mul(u32, us, mhz) catch return null;
    return if (budget <= longest_budget) budget else null;
}

test "a cycle budget stays inside half the counter's range" {
    const longest = longest_budget / 78;
    try std.testing.expectEqual(longest * 78, cycle_budget(longest, 78));
    try std.testing.expectEqual(null, cycle_budget(longest + 1, 78));
    try std.testing.expectEqual(null, cycle_budget(60_000_000, 78));
}

pub const DelayPart = struct { us: u32, stall_limit_us: u32 };

/// The next part of a delay, short enough that its stall limit stays inside
/// one wrap of the cycle counter.
pub fn delay_part(left_us: u32) DelayPart {
    // @min alone returns a type too narrow for the doubled limit.
    const us: u32 = @min(left_us, 500_000);
    return .{ .us = us, .stall_limit_us = us * 2 };
}

test "a delay part has twice its length to finish" {
    for ([_]u32{ 1, 262_143, 262_144, 499_999, 500_000 }) |us| {
        try std.testing.expectEqual(DelayPart{ .us = us, .stall_limit_us = 2 * us }, delay_part(us));
    }
    const longest: DelayPart = .{ .us = 500_000, .stall_limit_us = 1_000_000 };
    try std.testing.expectEqual(longest, delay_part(500_001));
    try std.testing.expectEqual(longest, delay_part(std.math.maxInt(u32)));
}

test "compare and overflow are visible before the interrupt runs" {
    try std.testing.expectEqual(@as(u64, half_period - 1), ticks(0, half_period - 1));
    try std.testing.expectEqual(@as(u64, half_period), ticks(0, half_period));
    try std.testing.expectEqual(ticks(0, half_period + 1), ticks(1, half_period + 1));
    try std.testing.expectEqual(@as(u64, 0xffff_ffff), ticks(1, 0xffff_ffff));
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), ticks(1, 0));
    try std.testing.expectEqual(ticks(1, 1), ticks(2, 1));
    try std.testing.expectEqual(@as(u64, 0x2_8000_0000), ticks(4, half_period));
}
