//! ESP32-C6 and ESP32-H2 coexistence debug counters. The executor owns the raw baselines.
const std = @import("std");

pub inline fn fold(raw: *[5]u16, totals: *[5]u32, sample: [5]u16) u32 {
    // C6 IDF ieee802154_reg.h ERROR_CNT_CLEAR. The SVD uses a different
    // field layout. Clear only saturated counters, after harvesting them.
    const clear_bits = [_]u5{ 10, 6, 9, 5, 0 };
    var clear: u32 = 0;
    inline for (clear_bits, 0..) |bit, index| {
        const count = sample[index];
        totals[index] +|= count -| raw[index];
        if (count == std.math.maxInt(u16)) {
            clear |= @as(u32, 1) << bit;
            raw[index] = 0;
        } else {
            raw[index] = count;
        }
    }
    return clear;
}

test "counter saturation is harvested once and MAC reset rebases without inventing loss" {
    var raw: [5]u16 = .{ 65500, 7, 0, 0, 0 };
    var totals: [5]u32 = .{ 65500, 7, 0, 0, 0 };
    try std.testing.expectEqual(@as(u32, 1 << 10), fold(&raw, &totals, .{ 65535, 8, 0, 0, 0 }));
    try std.testing.expectEqual(@as(u32, 0), fold(&raw, &totals, .{ 4, 8, 0, 0, 0 }));
    try std.testing.expectEqual([5]u32{ 65539, 8, 0, 0, 0 }, totals);
    // The executor samples before pulsing reset and rebases at the new value.
    raw = @splat(0);
    try std.testing.expectEqual(@as(u32, 0), fold(&raw, &totals, @splat(0)));
    try std.testing.expectEqual([5]u32{ 65539, 8, 0, 0, 0 }, totals);
    try std.testing.expectEqual(@as(u32, 0), fold(&raw, &totals, .{ 1, 0, 0, 0, 0 }));
    try std.testing.expectEqual([5]u32{ 65540, 8, 0, 0, 0 }, totals);
}
