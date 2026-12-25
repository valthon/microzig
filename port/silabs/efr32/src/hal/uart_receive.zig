const std = @import("std");

pub const Error = error{ Overrun, Timeout, Parity, Framing };

pub const Action = enum { wait, read_byte, report_overrun };

pub fn status(overrun: bool, ready: bool, drain_after_overrun: bool) Action {
    if (overrun and !drain_after_overrun) return .report_overrun;
    return if (ready) .read_byte else .wait;
}

pub fn byte(data: u8, parity: bool, framing: bool) error{ Parity, Framing }!u8 {
    if (parity) return error.Parity;
    if (framing) return error.Framing;
    return data;
}

test "receive status prioritizes a new overrun unless a byte is owed" {
    try std.testing.expectEqual(Action.report_overrun, status(true, true, false));
    try std.testing.expectEqual(Action.report_overrun, status(true, false, false));
    try std.testing.expectEqual(Action.wait, status(true, false, true));
    try std.testing.expectEqual(Action.wait, status(false, false, true));
    try std.testing.expectEqual(Action.read_byte, status(false, true, true));
    try std.testing.expectEqual(Action.read_byte, status(false, true, false));
    try std.testing.expectEqual(Action.wait, status(false, false, false));
}

test "a permanently full and overrunning receiver alternates overrun and data" {
    var drain_after_overrun = false;
    for ([_]Action{ .report_overrun, .read_byte, .report_overrun, .read_byte }) |expected| {
        const action = status(true, true, drain_after_overrun);
        try std.testing.expectEqual(expected, action);
        drain_after_overrun = action == .report_overrun;
    }
}

test "receive data carries the errors for the byte removed from the FIFO" {
    try std.testing.expectError(error.Parity, byte(0xa5, true, false));
    try std.testing.expectError(error.Framing, byte(0xa5, false, true));
    try std.testing.expectError(error.Parity, byte(0xa5, true, true));
    try std.testing.expectEqual(@as(u8, 0xa5), try byte(0xa5, false, false));
}
