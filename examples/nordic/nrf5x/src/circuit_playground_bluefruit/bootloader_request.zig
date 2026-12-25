//! The request that Arduino and other tools send to a board with a USB
//! bootloader: open the serial port at 1200 baud and close it again.
const std = @import("std");

pub const Watch = struct {
    seen_drops: ?u32 = null,

    /// `dtr_drops` counts how often the host has closed the port, which it does
    /// by clearing DTR. True once for each close at 1200 baud.
    pub fn update(self: *Watch, bit_rate: u32, dtr_drops: u32) bool {
        const seen = self.seen_drops orelse dtr_drops;
        self.seen_drops = dtr_drops;
        return dtr_drops != seen and bit_rate == 1200;
    }
};

test "closing the port at 1200 baud is a request" {
    var watch: Watch = .{};
    try std.testing.expect(!watch.update(1200, 0)); // The host sets the rate first.
    try std.testing.expect(!watch.update(1200, 0)); // Open.
    try std.testing.expect(watch.update(1200, 1));
    try std.testing.expect(!watch.update(1200, 1));
}

test "closing the port at another rate, or closing it earlier, is no request" {
    var watch: Watch = .{};
    try std.testing.expect(!watch.update(115_200, 3)); // Closes from before this watch.
    try std.testing.expect(!watch.update(115_200, 4));
    try std.testing.expect(!watch.update(1200, 4)); // Reopened at 1200, not closed yet.
    try std.testing.expect(watch.update(1200, 5));
}

test "the count of closes can wrap" {
    var watch: Watch = .{};
    try std.testing.expect(!watch.update(1200, std.math.maxInt(u32)));
    try std.testing.expect(watch.update(1200, 0));
}
