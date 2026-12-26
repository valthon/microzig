//! The request that Arduino and other tools send to a board with a USB
//! bootloader: open the serial port at 1200 baud and close it again.
const std = @import("std");

pub const Watch = struct {
    seen: ?Seen = null,

    const Seen = struct { configuration: u32, session: u32 };

    /// `configuration` is the device's configuration generation and `session`
    /// the CDC session generation in it, which changes at every DTR edge; `dtr`
    /// is the level after the last one. The host closes the port by clearing
    /// DTR. True once for each close at 1200 baud.
    pub fn update(self: *Watch, bit_rate: u32, dtr: bool, configuration: u32, session: u32) bool {
        const seen = self.seen;
        self.seen = .{ .configuration = configuration, .session = session };
        const last = seen orelse return false;
        // A new configuration starts its sessions afresh: no edge of it has been seen.
        if (last.configuration != configuration) return false;
        return session != last.session and !dtr and bit_rate == 1200;
    }
};

test "closing the port at 1200 baud is a request" {
    var watch: Watch = .{};
    try std.testing.expect(!watch.update(1200, false, 1, 0)); // The host sets the rate first.
    try std.testing.expect(!watch.update(1200, true, 1, 1)); // Open.
    try std.testing.expect(watch.update(1200, false, 1, 2));
    try std.testing.expect(!watch.update(1200, false, 1, 2));
}

test "closing the port at another rate, or closing it earlier, is no request" {
    var watch: Watch = .{};
    try std.testing.expect(!watch.update(115_200, false, 1, 2)); // Closes from before this watch.
    try std.testing.expect(!watch.update(115_200, true, 1, 3));
    try std.testing.expect(!watch.update(115_200, false, 1, 4));
    try std.testing.expect(!watch.update(1200, true, 1, 5)); // Reopened at 1200, not closed yet.
    try std.testing.expect(watch.update(1200, false, 1, 6));
}

test "a new configuration is no request" {
    var watch: Watch = .{};
    try std.testing.expect(!watch.update(1200, false, 1, 2));
    try std.testing.expect(!watch.update(1200, false, 2, 0));
    try std.testing.expect(!watch.update(1200, true, 2, 1));
    try std.testing.expect(watch.update(1200, false, 2, 2));
}

test "the session generation can wrap" {
    var watch: Watch = .{};
    try std.testing.expect(!watch.update(1200, true, 1, std.math.maxInt(u32)));
    try std.testing.expect(watch.update(1200, false, 1, 0));
}
