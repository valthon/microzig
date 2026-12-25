//! What a touch pad does when it is let go, in one word.
const std = @import("std");

pub const Reading = enum {
    /// A resistor to ground, as the touch driver needs it.
    discharges,
    /// Something with far less than the pad's 1 MΩ pulls it to ground.
    loaded,
    /// Nothing sets the level: it stays as it was left.
    floats,
    /// Something pulls or drives it high.
    held_high,
    /// The levels fit none of these.
    unclear,
};

/// The pad's level 1 ms and 100 ms after it was driven and let go.
pub const Released = struct { after_1ms: u1, after_100ms: u1 };

pub const Pad = struct {
    low: Released,
    high: Released,
    /// The level with the internal pull-up on.
    pulled_up: u1,
    /// The longest time the charged pad took to fall, or null if it did not every time.
    fall_ns: ?u32,
};

/// At 1 MΩ a pad takes 0.36 to 1.2 R·C (docs/design/nrf52840-pwm-audio-touch.md), so one
/// that falls faster would need less than 3 pF.
const fast_fall_ns = 1_000;

/// The 1 MΩ resistor discharges a pad within microseconds, so 1 ms is long. It also
/// can't hold the pad low against the pull-up of about 13 kΩ (nRF52840 PS v1.11, GPIO
/// electrical specification).
pub fn judge(pad: Pad) Reading {
    const low = pad.low;
    const high = pad.high;
    if (low.after_1ms == 0 and low.after_100ms == 1) return .held_high;
    if (low.after_1ms == 1) return if (low.after_100ms == 1 and high.after_1ms == 1 and high.after_100ms == 1) .held_high else .unclear;
    if (high.after_1ms == 1) return .floats;
    if (high.after_100ms == 1) return .unclear;
    if (pad.pulled_up == 0) return .loaded;
    const fall_ns = pad.fall_ns orelse return .discharges;
    return if (fall_ns < fast_fall_ns) .loaded else .discharges;
}

/// `levels` as `Released` has them, first low and then high.
fn expect(expected: Reading, levels: [4]u1) !void {
    try expect_pad(expected, levels, 1, 9_000);
}

fn expect_pad(expected: Reading, levels: [4]u1, pulled_up: u1, fall_ns: ?u32) !void {
    try std.testing.expectEqual(expected, judge(.{
        .low = .{ .after_1ms = levels[0], .after_100ms = levels[1] },
        .high = .{ .after_1ms = levels[2], .after_100ms = levels[3] },
        .pulled_up = pulled_up,
        .fall_ns = fall_ns,
    }));
}

test "a resistor to ground pulls the pad low from either level" {
    try expect(.discharges, .{ 0, 0, 0, 0 });
}

test "a pad that wins against the pull-up or falls at once is loaded" {
    try expect_pad(.loaded, .{ 0, 0, 0, 0 }, 0, 300);
    try expect_pad(.loaded, .{ 0, 0, 0, 0 }, 0, 9_000); // A large capacitance.
    try expect_pad(.loaded, .{ 0, 0, 0, 0 }, 1, 300);
    try expect_pad(.discharges, .{ 0, 0, 0, 0 }, 1, null); // Low only after 1 ms.
}

test "a pad without a resistor keeps the level it had, or loses it slowly" {
    try expect(.floats, .{ 0, 0, 1, 1 });
    try expect(.floats, .{ 0, 0, 1, 0 });
}

test "a pad that rises after it was driven low is held high" {
    try expect(.held_high, .{ 1, 1, 1, 1 });
    try expect(.held_high, .{ 0, 1, 1, 1 }); // Through a large resistor.
}

test "levels that contradict each other are unclear" {
    try expect(.unclear, .{ 1, 0, 1, 1 });
    try expect(.unclear, .{ 1, 1, 0, 0 });
    try expect(.unclear, .{ 0, 0, 0, 1 });
}
