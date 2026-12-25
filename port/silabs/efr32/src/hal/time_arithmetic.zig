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

/// Convert at the active CPU rate, retaining fractional MHz and rounding up.
pub fn cycle_budget_hz(us: u32, hz: u32) ?u32 {
    const budget = (@as(u64, us) * hz + 999_999) / 1_000_000;
    return if (hz != 0 and budget <= longest_budget) @intCast(budget) else null;
}

test "microsecond budgets use CPU Hz and round up" {
    try std.testing.expectEqual(@as(?u32, 195_000), cycle_budget_hz(5000, 39_000_000));
    try std.testing.expectEqual(@as(?u32, 390_000), cycle_budget_hz(5000, 78_000_000));
    try std.testing.expectEqual(@as(?u32, 100_000), cycle_budget_hz(5000, 20_000_000));
    try std.testing.expectEqual(@as(?u32, 39), cycle_budget_hz(1, 38_400_000));
    try std.testing.expectEqual(@as(?u32, 391), cycle_budget_hz(10, 39_000_001));
    try std.testing.expectEqual(@as(?u32, longest_budget), cycle_budget_hz(longest_budget, 1_000_000));
    try std.testing.expectEqual(null, cycle_budget_hz(longest_budget, 1_000_001));
}

pub const DelayPart = struct { us: u32, ticks: u32, stall_limit_us: u32 };

/// The next part of a delay, short enough that its stall limit stays inside
/// one wrap of the cycle counter. The limit follows the ticks to wait for:
/// a short part waits for several times its length.
pub fn delay_part(left_us: u32, high_ppm: u32) DelayPart {
    // @min alone returns a type too narrow for the doubled limit.
    const us: u32 = @min(left_us, 500_000);
    const ticks_needed = minimum_ticks(us, 1_000_000, high_ppm).?;
    return .{ .us = us, .ticks = ticks_needed, .stall_limit_us = ticks_needed * 2 };
}

test "a delay part has twice its ticks to finish" {
    try std.testing.expectEqual(DelayPart{ .us = 1, .ticks = 3, .stall_limit_us = 6 }, delay_part(1, 60_000));
    try std.testing.expectEqual(DelayPart{ .us = 262_144, .ticks = 262_145, .stall_limit_us = 524_290 }, delay_part(262_144, 0));
    const longest: DelayPart = .{ .us = 500_000, .ticks = 530_001, .stall_limit_us = 1_060_002 };
    for ([_]u32{ 500_000, 500_001, std.math.maxInt(u32) }) |us| {
        try std.testing.expectEqual(longest, delay_part(us, 60_000));
    }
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

/// Minimum elapsed time at the fastest clock, with an extra tick for the
/// unknown phase of the counter when the starting sample is taken.
pub fn minimum_ticks(us: u32, hz: u32, high_ppm: u32) ?u32 {
    if (us == 0) return 0;
    const scaled_hz = @as(u128, hz) * (1_000_000 + @as(u64, high_ppm));
    const ticks_needed = (us * scaled_hz + 999_999_999_999) / 1_000_000_000_000 + 1;
    return if (ticks_needed <= longest_budget) @intCast(ticks_needed) else null;
}

test "minimum waits cover the fastest clock and counter phase" {
    try std.testing.expectEqual(@as(?u32, 21_201), minimum_ticks(1_000, 20_000_000, 60_000));
    try std.testing.expectEqual(@as(?u32, 23), minimum_ticks(1, 20_000_000, 60_000));
    try std.testing.expectEqual(@as(?u32, 0), minimum_ticks(0, 20_000_000, 60_000));
    try std.testing.expectEqual(null, minimum_ticks(longest_budget, 1_000_000, 0));
}
