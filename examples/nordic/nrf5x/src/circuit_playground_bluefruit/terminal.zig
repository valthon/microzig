//! Tells when a terminal is ready to show what is printed once.
const std = @import("std");

/// A terminal shows nothing that was sent before it opened the port, and many
/// throw away what arrives right after that too.
const settle_us = 250_000;

pub const Terminal = struct {
    open_since: ?u64 = null,
    session: u32 = 0,
    reported: bool = false,

    /// True once for each time a terminal opens the port and keeps it open for
    /// `settle_us`. Call regularly. `dtr` is the level of DTR, which a terminal
    /// sets while it has the port open, and `session` is the CDC session
    /// generation, which changes at every DTR edge. Some programs never set DTR,
    /// so answer to input as well.
    pub fn has_opened(self: *Terminal, dtr: bool, session: u32, now_us: u64) bool {
        if (!dtr or self.open_since == null or session != self.session) {
            self.* = .{ .open_since = if (dtr) now_us else null, .session = session };
            return false;
        }
        if (self.reported or now_us - self.open_since.? < settle_us) return false;
        self.reported = true;
        return true;
    }
};

const testing = std.testing;

test "a terminal has opened once it has kept the port open, and only once" {
    var terminal: Terminal = .{};
    try testing.expect(!terminal.has_opened(false, 0, 0));
    try testing.expect(!terminal.has_opened(true, 1, 1_000_000));
    try testing.expect(!terminal.has_opened(true, 1, 1_249_999));
    try testing.expect(terminal.has_opened(true, 1, 1_250_000));
    try testing.expect(!terminal.has_opened(true, 1, 1_250_001));
    try testing.expect(!terminal.has_opened(true, 1, 9_000_000));
}

test "a port that is closed and opened again starts the time again" {
    var terminal: Terminal = .{};
    try testing.expect(!terminal.has_opened(true, 1, 0));
    try testing.expect(!terminal.has_opened(false, 2, 100_000));
    try testing.expect(!terminal.has_opened(true, 3, 200_000));
    try testing.expect(!terminal.has_opened(true, 3, 300_000));
    try testing.expect(terminal.has_opened(true, 3, 450_000));
    try testing.expect(!terminal.has_opened(false, 4, 500_000));
    try testing.expect(!terminal.has_opened(true, 5, 600_000));
    try testing.expect(terminal.has_opened(true, 5, 850_000));
}

test "a port that was closed and opened between two calls starts the time again" {
    var terminal: Terminal = .{};
    try testing.expect(!terminal.has_opened(true, 1, 0));
    try testing.expect(!terminal.has_opened(true, 3, 300_000));
    try testing.expect(terminal.has_opened(true, 3, 550_000));
    try testing.expect(!terminal.has_opened(true, 5, 600_000));
    try testing.expect(terminal.has_opened(true, 5, 850_000));
}

test "a port that was open for long before the next call has opened" {
    var terminal: Terminal = .{};
    try testing.expect(!terminal.has_opened(true, 1, 0));
    try testing.expect(terminal.has_opened(true, 1, 60_000_000));
}
