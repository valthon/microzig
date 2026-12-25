const std = @import("std");

pub const Baud = struct { divider: u20, actual: u32 };

pub fn select(source: u32, low_ppm: u32, high_ppm: u32, requested: u32, tolerance_ppm: u32) ?Baud {
    const million = 1_000_000;
    if (source == 0 or requested == 0 or low_ppm > million or high_ppm > million or tolerance_ppm > million) return null;
    // RM §§20.3.2.3, 21.3.2.3: 16x oversampling and 1/32 divider units.
    const numerator = @as(u64, source) * 2;
    const slow = numerator * (million - low_ppm);
    const fast = numerator * (million + @as(u64, high_ppm));
    const scale = @as(u64, requested) * million;
    const min_divisor = 32;
    const max_divisor = min_divisor + std.math.maxInt(u20);

    // Fast-side error decreases with the divisor and slow-side error increases.
    // Only the two integers on either side of their crossover can minimize it.
    const below = (slow + fast) / (2 * scale);
    const lower = std.math.clamp(below, min_divisor, max_divisor);
    const upper = std.math.clamp(below + 1, min_divisor, max_divisor);
    const lower_error = @max(fast -| (scale * lower), scale * lower -| slow);
    const upper_error = @max(fast -| (scale * upper), scale * upper -| slow);
    const use_upper = @as(u128, upper_error) * lower < @as(u128, lower_error) * upper;
    const divisor = if (use_upper) upper else lower;
    const worst = if (use_upper) upper_error else lower_error;
    if (worst > @as(u64, tolerance_ppm) * requested * divisor) return null;
    return .{ .divider = @intCast(divisor - min_divisor), .actual = @intCast((numerator + divisor / 2) / divisor) };
}

test "select the minimum worst-case UART baud error" {
    try std.testing.expectEqual(Baud{ .divider = 645, .actual = 115214 }, select(39_000_000, 40, 40, 115_200, 20_000).?);
    try std.testing.expectEqual(Baud{ .divider = 2, .actual = 2_294_118 }, select(39_000_000, 40, 40, 2_328_500, 15_000).?);
    try std.testing.expectEqual(Baud{ .divider = 301, .actual = 120_120 }, select(20_000_000, 140_000, 60_000, 115_200, 120_000).?);
    try std.testing.expectEqual(Baud{ .divider = 0, .actual = 2_437_500 }, select(39_000_000, 40, 40, 2_480_000, 20_000).?);
    try std.testing.expectEqual(Baud{ .divider = 0xfffff, .actual = 74 }, select(39_000_000, 40, 40, 74, 20_000).?);
    try std.testing.expectEqual(null, select(20_000_000, 140_000, 60_000, 115_200, 105_000));
    try std.testing.expectEqual(null, select(39_000_000, 0, 0, 0, 20_000));
    try std.testing.expectEqual(null, select(39_000_000, 0, 0, 1, 20_000));
}
