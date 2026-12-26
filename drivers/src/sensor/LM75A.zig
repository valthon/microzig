//! Driver for the NXP LM75A and LM75B temperature sensors and other parts with the LM75's
//! registers.
//!
//! "Datasheet" in comments is the LM75B's, Rev. 6.1.

const std = @import("std");
const mdf = @import("../root.zig");
const I2C_Device = mdf.base.I2C_Device;

pub const LM75A = struct {
    device: I2C_Device,
    address: I2C_Device.Address,

    /// Datasheet Table 8. The default is the state after power-up.
    pub const Config = packed struct(u8) {
        shutdown: bool = false,
        /// The OS output latches until the next register read, instead of following the
        /// temperature.
        interrupt_mode: bool = false,
        os_active_high: bool = false,
        /// Consecutive conversions beyond a limit before the OS output reacts.
        fault_queue: enum(u2) { one, two, four, six } = .one,
        reserved: u3 = 0,
    };

    /// `address_pins` are the address bits A2 to A0 as wired on the board. Reads the temperature
    /// once and drops it, because the first read after power-up is wrong (datasheet 7.4.1). Call
    /// this again after the sensor lost power.
    pub fn init(device: I2C_Device, address_pins: u3) I2C_Device.InterfaceError!LM75A {
        const self: LM75A = .{ .device = device, .address = @fromBackingInt(@as(u7, 0b1001000) | address_pins) };
        _ = try self.read_register(.temperature);
        return self;
    }

    /// The latest conversion. The first is done 100 ms after power-up or the end of a shutdown
    /// (datasheet 7.1). Resets a latched OS output, like every read.
    pub fn read_millidegrees(self: LM75A) I2C_Device.InterfaceError!i32 {
        return to_millidegrees(try self.read_register(.temperature));
    }

    pub fn configure(self: LM75A, config: Config) I2C_Device.InterfaceError!void {
        return self.device.write(self.address, &.{ @backingInt(Register.config), @bitCast(config) });
    }

    /// The OS output becomes active above `limit` and inactive below `release`. Both are rounded
    /// to half a degree, after which `limit` has to be the higher one (datasheet 7.6).
    ///
    /// After an error of the bus the release point can be at -55 degrees, so that an active output
    /// stays active. Call this again to set both.
    pub fn set_limits(self: LM75A, limit_millidegrees: i32, release_millidegrees: i32) (error{OutOfRange} || I2C_Device.InterfaceError)!void {
        const limit = try to_limit(limit_millidegrees);
        const release = try to_limit(release_millidegrees);
        if (@as(i16, @bitCast(limit)) <= @as(i16, @bitCast(release))) return error.OutOfRange;
        // The lowest release first keeps the limit the higher one after each write. Reading the old
        // limits to find an order would reset a latched OS output (datasheet 7.1).
        try self.write_register(.release, comptime to_limit(-55_000) catch unreachable);
        try self.write_register(.limit, limit);
        try self.write_register(.release, release);
    }

    /// Resets a latched OS output, like every read.
    pub fn read_limits(self: LM75A) I2C_Device.InterfaceError!struct { limit_millidegrees: i32, release_millidegrees: i32 } {
        return .{
            .limit_millidegrees = to_millidegrees(try self.read_register(.limit)),
            .release_millidegrees = to_millidegrees(try self.read_register(.release)),
        };
    }

    const Register = enum(u8) { temperature = 0, config = 1, release = 2, limit = 3 };

    fn read_register(self: LM75A, register: Register) I2C_Device.InterfaceError!u16 {
        var bytes: [2]u8 = undefined;
        try self.device.write_then_read(self.address, &.{@backingInt(register)}, &bytes);
        return std.mem.readInt(u16, &bytes, .big);
    }

    fn write_register(self: LM75A, register: Register, value: u16) I2C_Device.InterfaceError!void {
        return self.device.write(self.address, &.{ @backingInt(register), @intCast(value >> 8), @truncate(value) });
    }
};

/// Every temperature register is a signed count of 1/256 degree with unused low bits.
fn to_millidegrees(register: u16) i32 {
    return @divExact(@as(i32, @as(i16, @bitCast(register & 0xFFE0))) * 125, 32);
}

fn to_limit(millidegrees: i32) error{OutOfRange}!u16 {
    // The range the sensor measures in (datasheet section 2).
    if (millidegrees < -55_000 or millidegrees > 125_000) return error.OutOfRange;
    const half_degrees: i16 = @intCast(@divFloor(millidegrees + 250, 500));
    return @bitCast(half_degrees * 128);
}

test "LM75A converts the datasheet's example temperatures" {
    // Datasheet Table 10, shifted into the register's upper 11 bits.
    const examples = [_]struct { u16, i32 }{
        .{ 0x3F8, 127_000 }, .{ 0x3F7, 126_875 }, .{ 0x0C8, 25_000 },  .{ 0x001, 125 },
        .{ 0x000, 0 },       .{ 0x7FF, -125 },    .{ 0x738, -25_000 }, .{ 0x649, -54_875 },
    };
    for (examples) |example| {
        try std.testing.expectEqual(example[1], to_millidegrees(example[0] << 5));
        // The unused bits do not count.
        try std.testing.expectEqual(example[1], to_millidegrees(example[0] << 5 | 0x1F));
    }
}

test "LM75A rounds its limits to half a degree" {
    // Datasheet Table 5: the power-up limits.
    try std.testing.expectEqual(0x5000, to_limit(80_000));
    try std.testing.expectEqual(0x4B00, to_limit(75_000));
    try std.testing.expectEqual(0x4B80, to_limit(75_250));
    try std.testing.expectEqual(0xC900, to_limit(-55_000));
    try std.testing.expectError(error.OutOfRange, to_limit(125_001));
    try std.testing.expectError(error.OutOfRange, to_limit(-55_001));
}

test "LM75A register commands" {
    var bus = I2C_Device.TestDevice.init(&.{ &.{ 0x7F, 0xE0 }, &.{ 0x19, 0x20 } }, true);
    defer bus.deinit();
    const sensor = try LM75A.init(bus.i2c_device(), 1);
    try std.testing.expectEqual(0x49, @backingInt(sensor.address));
    try std.testing.expectEqual(25_125, try sensor.read_millidegrees());
    try sensor.configure(.{ .shutdown = true, .fault_queue = .six });
    try sensor.set_limits(30_000, -1_000);
    try std.testing.expectError(error.OutOfRange, sensor.set_limits(60_100, 60_000));
    try std.testing.expectError(error.OutOfRange, sensor.set_limits(-1_000, 0));
    try bus.expect_sent(&.{ &.{0}, &.{0}, &.{ 1, 0b11001 }, &.{ 2, 0xC9, 0 }, &.{ 3, 30, 0 }, &.{ 2, 0xFF, 0 } });
}
