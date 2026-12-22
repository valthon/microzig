//! What a key means in the menu of the hardware probe.
const std = @import("std");

pub const Choice = union(enum) {
    ignore,
    show_menu,
    /// Every step that needs nobody.
    all,
    /// What the steps have printed so far.
    show_log,
    /// The step with this key.
    step: u8,
};

pub fn choose(key: u8) Choice {
    return switch (key) {
        '\r', '\n', ' ' => .show_menu,
        'a' => .all,
        'p' => .show_log,
        '1'...'9', 't' => .{ .step = key },
        else => .ignore,
    };
}

/// The last key of one read. A terminal can send a line ending after a key, which
/// must not hide it.
pub fn last_key(input: []const u8) ?u8 {
    if (input.len == 0) return null;
    const keys = std.mem.trimEnd(u8, input, "\r\n");
    return if (keys.len == 0) input[input.len - 1] else keys[keys.len - 1];
}

const testing = std.testing;

test "Enter and space show the menu again" {
    for ("\r\n ") |key| try testing.expectEqual(.show_menu, std.meta.activeTag(choose(key)));
}

test "digits and t name a step, a names all of them, p the log, and other keys do nothing" {
    for ("123456789t") |key| try testing.expectEqual(key, choose(key).step);
    try testing.expectEqual(.all, std.meta.activeTag(choose('a')));
    try testing.expectEqual(.show_log, std.meta.activeTag(choose('p')));
    for ("0bAPT\x1b\x00") |key| try testing.expectEqual(.ignore, std.meta.activeTag(choose(key)));
}

test "a line ending does not hide the key before it" {
    try testing.expectEqual(null, last_key(""));
    try testing.expectEqual('1', last_key("1").?);
    try testing.expectEqual('2', last_key("12").?);
    try testing.expectEqual('1', last_key("1\r\n").?);
    try testing.expectEqual('\n', last_key("\r\n").?);
}
