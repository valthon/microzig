//! Decide whether a light sensor follows a lamp that is switched on and off.
const std = @import("std");

/// Mean counts between switching. Averaging leaves far less converter noise
/// than this, and room light that drifts is bounded by the dark reading on
/// each side.
pub const smallest_step = 3;

/// The smallest amount by which a lit reading exceeds both dark readings next to
/// it. `dark` starts and ends the sequence: dark, lit, dark, lit, dark.
pub fn smallest_contrast(comptime steps: usize, dark: *const [steps + 1]f32, lit: *const [steps]f32) f32 {
    comptime std.debug.assert(steps != 0);
    var smallest = std.math.inf(f32);
    for (lit, dark[0..steps], dark[1..]) |on, before, after|
        smallest = @min(smallest, on - @max(before, after));
    return smallest;
}

pub fn follows(contrast: f32) bool {
    return contrast >= smallest_step;
}

const testing = std.testing;

fn follows_sequence(dark: [4]f32, lit: [3]f32) bool {
    return follows(smallest_contrast(3, &dark, &lit));
}

test "a sensor that sees the lamp follows it" {
    try testing.expect(follows_sequence(.{ 100, 101, 99, 100 }, .{ 140, 139, 141 }));
}

test "drifting room light alone does not look like the lamp" {
    try testing.expect(!follows_sequence(.{ 100, 120, 140, 160 }, .{ 110, 130, 150 }));
    try testing.expect(!follows_sequence(.{ 160, 140, 120, 100 }, .{ 150, 130, 110 }));
}

test "one missed step is enough to fail" {
    try testing.expect(!follows_sequence(.{ 100, 100, 100, 100 }, .{ 140, 100, 140 }));
}

test "a saturated or dead sensor does not follow" {
    try testing.expect(!follows_sequence(@splat(4096), @splat(4096)));
    try testing.expect(!follows_sequence(@splat(0), @splat(0)));
}

test "a sensor that sees the lamp in reverse does not follow" {
    try testing.expect(!follows_sequence(@splat(140), @splat(100)));
}
