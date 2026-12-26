//! What a key means in the menu of the hardware probe, and how one is read.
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

/// The last key that has arrived in the terminal session that was current when the call
/// began, if any. `probe` has `poll()` and a `console` with `identity()` and `serial_for()`.
/// It serves USB on every path: a loop that calls only this, without a host, must still let
/// one enumerate the board.
pub fn read_key(probe: anytype) error{Disconnected}!?u8 {
    const before = probe.console.identity();
    probe.poll();
    const owner = before orelse return error.Disconnected;
    const serial = probe.console.serial_for(owner) orelse return error.Disconnected;
    var input: [16]u8 = undefined;
    return last_key(input[0..serial.read(&input)]);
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

const FakeProbe = struct {
    const Serial = struct {
        input: []const u8 = "",

        fn read(self: *Serial, buffer: []u8) usize {
            const n = @min(buffer.len, self.input.len);
            @memcpy(buffer[0..n], self.input[0..n]);
            self.input = self.input[n..];
            return n;
        }
    };
    const Console = struct {
        current: ?u32 = null,
        /// The identity that the next poll makes current.
        after_poll: ?u32 = null,
        serial: Serial = .{},

        fn identity(self: *Console) ?u32 {
            return self.current;
        }

        fn serial_for(self: *Console, owner: u32) ?*Serial {
            return if (self.current == owner) &self.serial else null;
        }
    };

    console: Console = .{},
    polls: u32 = 0,

    fn poll(self: *FakeProbe) void {
        self.polls += 1;
        self.console.current = self.console.after_poll;
    }
};

test "a key prompt without a host still serves USB, so that the board can enumerate" {
    var probe: FakeProbe = .{};
    try testing.expectError(error.Disconnected, read_key(&probe));
    try testing.expectEqual(1, probe.polls);
    // The poll configured the device: the next call reads its keys.
    probe.console.after_poll = 3;
    probe.console.serial.input = "7";
    try testing.expectError(error.Disconnected, read_key(&probe));
    try testing.expectEqual('7', (try read_key(&probe)).?);
    try testing.expectEqual(3, probe.polls);
}

test "a key read across a change of terminal session is stale" {
    var probe: FakeProbe = .{ .console = .{ .current = 1, .after_poll = 2, .serial = .{ .input = "1" } } };
    try testing.expectError(error.Disconnected, read_key(&probe));
    try testing.expectEqual('1', (try read_key(&probe)).?);
    try testing.expectEqual(null, try read_key(&probe));
}
