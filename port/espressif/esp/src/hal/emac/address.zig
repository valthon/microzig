//! Address publication for each reset-complete, clocked MAC activation.
const std = @import("std");
pub fn activate(io: anytype, address: [6]u8) error{ NotReady, AddressReadback }!void {
    if (!io.ready()) return error.NotReady;
    io.enable_rx();
    const high = std.mem.readInt(u16, address[4..6], .little);
    const low = std.mem.readInt(u32, address[0..4], .little);
    io.high(high);
    io.low(low);
    if (io.read_high() != high or io.read_low() != low) return error.AddressReadback;
}

const Fake = struct {
    ready_: bool = false,
    rx: bool = false,
    high_: u16 = 0,
    low_: u32 = 0,
    latched_high: u16 = 0,
    fail: bool = false,
    fn ready(self: *Fake) bool {
        return self.ready_;
    }
    fn enable_rx(self: *Fake) void {
        self.rx = true;
    }
    fn high(self: *Fake, value: u16) void {
        std.debug.assert(self.rx);
        self.high_ = value;
    }
    fn low(self: *Fake, value: u32) void {
        std.debug.assert(self.rx);
        self.latched_high = self.high_;
        if (!self.fail) self.low_ = value;
    }
    fn read_high(self: *Fake) u16 {
        return self.high_;
    }
    fn read_low(self: *Fake) u32 {
        return self.low_;
    }
};
test "address activation requires reset completion, enables RX and publishes high before low on every activation" {
    var io: Fake = .{};
    const address = [6]u8{ 0x60, 0x55, 0xf9, 0xf9, 0x89, 0xc4 };
    try std.testing.expectError(error.NotReady, activate(&io, address));
    try std.testing.expect(!io.rx);
    io.ready_ = true;
    for (0..2) |_| {
        io.rx = false;
        io.high_ = 0;
        try activate(&io, address);
        try std.testing.expectEqual(@as(u16, 0xc489), io.latched_high);
        try std.testing.expectEqual(@as(u32, 0xf9f95560), io.low_);
    }
    io.fail = true;
    io.low_ = 0;
    try std.testing.expectError(error.AddressReadback, activate(&io, address));
}
