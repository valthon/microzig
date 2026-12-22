//! Find the order in which a FIFO that has overflowed returns its frames.
const std = @import("std");

pub const Order = enum {
    /// The read position moved on with each overwritten frame.
    oldest_first,
    /// The read position stayed, so the frames that overwrote come out first.
    newest_first,
    unclear,
};

/// `values` is one axis of a full FIFO in the order read. The input stepped once
/// between two levels, after more frames than were lost, and stayed there. The
/// levels must differ by at least `smallest_step`.
pub fn find(values: []const i16, smallest_step: u16) Order {
    const lowest: i32 = std.mem.min(i16, values);
    const highest: i32 = std.mem.max(i16, values);
    if (highest - lowest < smallest_step) return .unclear;
    const middle = @divFloor(lowest + highest, 2);
    var changes: usize = 0;
    for (values[1..], values[0 .. values.len - 1]) |value, previous|
        changes += @intFromBool((value > middle) != (previous > middle));
    return switch (changes) {
        1 => .oldest_first,
        2 => .newest_first,
        else => .unclear,
    };
}

const testing = std.testing;
const depth = 32;

/// Run frames 0 to `written` through a FIFO that keeps the last ones.
fn overflow(written: usize, step_at: usize, moves: bool) [depth]i16 {
    const lost = written - depth;
    var out: [depth]i16 = undefined;
    for (&out, 0..) |*value, i| {
        const frame = if (moves)
            lost + i
        else if (i < lost) depth + i else i;
        // Alternating noise around both levels.
        value.* = @as(i16, if (frame < step_at) -300 else 5000) + @as(i16, if (frame % 2 == 0) 90 else -90);
    }
    return out;
}

test "both orders are told apart for different losses and either direction of the step" {
    for ([_]usize{ 1, 4, 12 }) |lost| {
        var values = overflow(depth + lost, 26, true);
        try testing.expectEqual(.oldest_first, find(&values, 1088));
        for (&values) |*value| value.* = -value.*;
        try testing.expectEqual(.oldest_first, find(&values, 1088));
        values = overflow(depth + lost, 26, false);
        try testing.expectEqual(.newest_first, find(&values, 1088));
    }
}

test "no step, or an input that keeps moving, is unclear" {
    var values = overflow(36, 40, true);
    try testing.expectEqual(.unclear, find(&values, 1088));
    for (&values, 0..) |*value, i| value.* = if (i % 8 < 4) 0 else 5000;
    try testing.expectEqual(.unclear, find(&values, 1088));
}
