//! TRM §57 GMII address register; IEEE 802.3 clause 22.
const std = @import("std");
pub fn divider(hz: u32) error{UnsupportedClock}!u4 {
    const result: u4 = if (hz >= 20_000_000 and hz < 35_000_000) 2 else if (hz < 60_000_000 and hz >= 35_000_000) 3 else if (hz < 100_000_000 and hz >= 60_000_000) 0 else if (hz < 150_000_000 and hz >= 100_000_000) 1 else if (hz < 250_000_000 and hz >= 150_000_000) 4 else if (hz >= 250_000_000 and hz <= 310_000_000) 5 else return error.UnsupportedClock;
    return result;
}
pub fn command(addr: u5, reg: u5, csr: u4, write: bool) u32 {
    return (@as(u32, addr) << 11) | (@as(u32, reg) << 6) | (@as(u32, csr) << 2) | (@as(u32, @intFromBool(write)) << 1) | 1;
}

/// Io has GMII address/data accessors and a monotonic microsecond clock.
pub fn Bus(comptime Io: type) type {
    return struct {
        io: Io,
        csr: u4,
        const Self = @This();
        fn wait(self: *Self, deadline: u64) error{MdioTimeout}!void {
            while (self.io.address() & 1 != 0) {
                if (self.io.now_us() >= deadline) return error.MdioTimeout;
            }
        }
        pub fn read(self: *Self, addr: u5, reg: u5) error{MdioTimeout}!u16 {
            const deadline = self.io.now_us() + 1000;
            try self.wait(deadline);
            self.io.set_address(command(addr, reg, self.csr, false));
            try self.wait(deadline);
            return self.io.data();
        }
        pub fn write(self: *Self, addr: u5, reg: u5, value: u16) error{MdioTimeout}!void {
            const deadline = self.io.now_us() + 1000;
            try self.wait(deadline);
            self.io.set_data(value);
            self.io.set_address(command(addr, reg, self.csr, true));
            try self.wait(deadline);
        }
    };
}

const Sim = struct {
    addr: u32 = 0,
    value: u16 = 0,
    time: u64 = 0,
    stuck: bool = false,
    pub fn address(self: *Sim) u32 {
        const value = self.addr;
        if (!self.stuck) self.addr &= ~@as(u32, 1);
        return value;
    }
    pub fn set_address(self: *Sim, value: u32) void {
        self.addr = value;
    }
    pub fn data(self: *Sim) u16 {
        return self.value;
    }
    pub fn set_data(self: *Sim, value: u16) void {
        self.value = value;
    }
    pub fn now_us(self: *Sim) u64 {
        self.time += 100;
        return self.time;
    }
};
test "MDIO frame fields and bounded waits before and after a transaction" {
    try std.testing.expectEqual(0xffcf, command(31, 31, 3, true));
    var sim: Sim = .{ .value = 0x1234 };
    var bus: Bus(*Sim) = .{ .io = &sim, .csr = try divider(100_000_000) };
    try std.testing.expectEqual(0x1234, try bus.read(1, 2));
    try bus.write(1, 4, 0x4567);
    try std.testing.expectEqual(0x4567, sim.value);
    sim.stuck = true;
    sim.addr = 1;
    try std.testing.expectError(error.MdioTimeout, bus.read(1, 2));
    sim.addr = 0;
    try std.testing.expectError(error.MdioTimeout, bus.write(1, 2, 0));
    try std.testing.expectError(error.UnsupportedClock, divider(0));
    for ([_]u32{ 20_000_000, 35_000_000, 60_000_000, 90_000_000, 100_000_000, 180_000_000, 200_000_000, 250_000_000 }) |hz| {
        const divs = [_]u8{ 42, 62, 16, 26, 102, 124 };
        try std.testing.expect(hz <= @as(u32, divs[try divider(hz)]) * 2_500_000);
    }
}
