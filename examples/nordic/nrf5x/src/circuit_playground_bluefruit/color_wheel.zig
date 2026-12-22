//! Colors around a wheel at a limited brightness.
const std = @import("std");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

/// The color at `position` of 256 around the wheel, from red over green and blue
/// back to red. The three channels always add up to `brightness`, so the current
/// of a pixel does not depend on its color.
pub fn color(position: u8, brightness: u8) Rgb {
    const third = @as(u16, position) * 3;
    const rising: u8 = @truncate(third);
    const up: u8 = @intCast(@as(u16, rising) * brightness / 256);
    const down = brightness - up;
    return switch (third >> 8) {
        0 => .{ .r = down, .g = up, .b = 0 },
        1 => .{ .r = 0, .g = down, .b = up },
        else => .{ .r = up, .g = 0, .b = down },
    };
}

const testing = std.testing;

test "every color has the same total brightness" {
    for ([_]u8{ 0, 1, 24, 255 }) |brightness| {
        for (0..256) |position| {
            const c = color(@intCast(position), brightness);
            try testing.expectEqual(brightness, @as(u16, c.r) + c.g + c.b);
        }
    }
}

test "the wheel passes the three primary colors" {
    try testing.expectEqual(Rgb{ .r = 24, .g = 0, .b = 0 }, color(0, 24));
    try testing.expectEqual(24, color(86, 24).g);
    try testing.expectEqual(24, color(171, 24).b);
    try testing.expect(color(255, 24).r >= 23);
}
