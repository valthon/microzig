//! The request that Arduino and other tools send to a board with a USB
//! bootloader: open the serial port at 1200 baud and close it again.
const std = @import("std");

pub const Watch = struct {
    /// The close record's `touches` this watch last acted on. The record starts at zero
    /// with the image, so this does too.
    touches: u32 = 0,

    /// `touches` is that of the CDC runtime's `closes()`: the closes at 1200 baud since the
    /// image started ("Close record" in docs/design/usb-device.md). True once for each
    /// change, whatever closes, reopens or re-enumerations followed the touch, and for a
    /// touch from before the first call too.
    pub fn update(self: *Watch, touches: u32) bool {
        if (touches == self.touches) return false;
        self.touches = touches;
        return true;
    }
};

test "a close at 1200 baud that detaches asks once, under the next configuration" {
    var watch: Watch = .{};
    // Open at 1200. The close detaches, so there is no runtime to read until the next
    // configuration, at the default rate, whose record holds the touch.
    try std.testing.expect(!watch.update(0));
    try std.testing.expect(watch.update(1));
    try std.testing.expect(!watch.update(1));
}

test "a close at 1200 baud asks whatever followed it before the next read" {
    // Between the reads the touch, then a reopen at another rate or a reopen and a close at
    // another rate: the record's count moves on, and `touches` keeps the touch.
    var watch: Watch = .{};
    try std.testing.expect(!watch.update(0));
    try std.testing.expect(watch.update(1));
}

test "a close at another rate is no request" {
    var watch: Watch = .{};
    try std.testing.expect(!watch.update(0));
    try std.testing.expect(!watch.update(0));
}

test "a touch from before the first read asks, and the count can wrap" {
    var watch: Watch = .{};
    try std.testing.expect(watch.update(std.math.maxInt(u32)));
    try std.testing.expect(!watch.update(std.math.maxInt(u32)));
    try std.testing.expect(watch.update(0));
}
