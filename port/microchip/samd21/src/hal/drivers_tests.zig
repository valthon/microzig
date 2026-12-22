//! Runs the adapters of drivers.zig on buses that record their calls.
const std = @import("std");
const microzig = @import("microzig");
const adapters = @import("drivers.zig");
const i2c_steps = @import("i2c_steps.zig");
const testing = std.testing;
const Address = microzig.drivers.base.I2C_Device.Address;

const I2C_Bus = struct {
    var calls: usize = undefined;
    var failure: ?i2c_steps.Error = undefined;
    var address: Address = undefined;
    var written: usize = undefined;
    var timeout_us: ?u32 = undefined;

    fn reset(err: ?i2c_steps.Error) void {
        calls = 0;
        failure = err;
    }

    pub fn writev(to: Address, chunks: []const []const u8, timeout: ?u32) i2c_steps.Error!void {
        calls += 1;
        address = to;
        written = i2c_steps.size(chunks);
        timeout_us = timeout;
        if (failure) |err| return err;
    }

    pub fn writev_then_readv(to: Address, write: []const []const u8, read: []const []u8, timeout: ?u32) i2c_steps.Error!void {
        if (i2c_steps.size(read) == 0) return error.NoData;
        try writev(to, write, timeout);
        for (read) |chunk| @memset(chunk, 0x5a);
    }
};

fn at(address: u7) Address {
    return @fromBackingInt(address);
}

test "I2C_Device" {
    var adapter: adapters.I2C_Device(I2C_Bus) = .init(null);
    const device = adapter.i2c_device();
    var a: [2]u8 = undefined;
    var b: [3]u8 = undefined;
    I2C_Bus.reset(null);
    try device.write(at(0x19), "");
    try testing.expectEqual(0, I2C_Bus.written);
    try testing.expectEqual(null, I2C_Bus.timeout_us);
    try device.writev(at(0x19), &.{ "ab", "c" });
    try testing.expectEqual(3, I2C_Bus.written);
    try testing.expectEqual(at(0x19), I2C_Bus.address);
    try testing.expectEqual(5, try device.readv(at(0x19), &.{ &a, &b }));
    try testing.expectEqual(0, I2C_Bus.written);
    try device.write_then_read(at(0x19), "a", &b);
    try testing.expectEqualStrings("ZZZ", &b);
    try testing.expectError(error.NoData, device.read(at(0x19), &.{}));
    try testing.expectError(error.NoData, device.write_then_read(at(0x19), "a", &.{}));

    const Case = struct { i2c_steps.Error, anyerror };
    for ([_]Case{
        .{ error.DeviceNotPresent, error.DeviceNotPresent },
        .{ error.NoAcknowledge, error.NoAcknowledge },
        .{ error.Timeout, error.Timeout },
        .{ error.BusStuck, error.Timeout },
        .{ error.ArbitrationLost, error.UnknownAbort },
        .{ error.BusError, error.UnknownAbort },
        .{ error.Busy, error.UnknownAbort },
        .{ error.NoData, error.NoData },
    }) |case| {
        I2C_Bus.reset(case[0]);
        try testing.expectError(case[1], device.write(at(0x19), "a"));
        try testing.expectError(case[1], device.read(at(0x19), &a));
        try testing.expectError(case[1], device.write_then_read(at(0x19), "a", &a));
    }
}

test "I2C_DatagramDevice" {
    var adapter: adapters.I2C_DatagramDevice(I2C_Bus) = .init(at(0x19), .from_us(1_234));
    const device = adapter.datagram_device();
    var a: [2]u8 = undefined;
    I2C_Bus.reset(null);
    try device.connect();
    try device.write("abc");
    try testing.expectEqual(3, I2C_Bus.written);
    try testing.expectEqual(at(0x19), I2C_Bus.address);
    try testing.expectEqual(1_234, I2C_Bus.timeout_us);
    try testing.expectEqual(2, try device.read(&a));
    try device.write_then_read("a", &a);
    try testing.expectEqualStrings("ZZ", &a);
    I2C_Bus.reset(null);
    try testing.expectEqual(0, try device.read(&.{}));
    try testing.expectEqual(0, I2C_Bus.calls);
    // The write still happens.
    try device.write_then_read("ab", &.{});
    try testing.expectEqual(2, I2C_Bus.written);
    try testing.expectEqual(1, I2C_Bus.calls);
    device.disconnect();

    const Case = struct { i2c_steps.Error, anyerror };
    for ([_]Case{
        .{ error.DeviceNotPresent, error.IoError },
        .{ error.NoAcknowledge, error.IoError },
        .{ error.Timeout, error.Timeout },
        .{ error.BusStuck, error.Timeout },
        .{ error.ArbitrationLost, error.IoError },
        .{ error.BusError, error.IoError },
        .{ error.Busy, error.IoError },
    }) |case| {
        I2C_Bus.reset(case[0]);
        try testing.expectError(case[1], device.write("a"));
        try testing.expectError(case[1], device.read(&a));
        try testing.expectError(case[1], device.write_then_read("a", &a));
    }
}

test "the I2C adapters refuse reserved addresses" {
    var bus: adapters.I2C_Device(I2C_Bus) = .init(.from_us(std.math.maxInt(u64)));
    try testing.expectEqual(std.math.maxInt(u32), bus.timeout_us);
    const device = bus.i2c_device();
    var buffer: [1]u8 = undefined;
    I2C_Bus.reset(null);
    for (0..128) |value| {
        const address = at(@intCast(value));
        var one: adapters.I2C_DatagramDevice(I2C_Bus) = .init(address, null);
        const datagram = one.datagram_device();
        // UM10204 Table 4.
        if (value >= 0x08 and value < 0x78) {
            try device.write(address, "");
            try datagram.write("");
            continue;
        }
        const calls = I2C_Bus.calls;
        try testing.expectError(error.TargetAddressReserved, device.write(address, "a"));
        try testing.expectError(error.TargetAddressReserved, device.read(address, &buffer));
        try testing.expectError(error.TargetAddressReserved, device.write_then_read(address, "a", &buffer));
        try testing.expectError(error.Unsupported, datagram.write("a"));
        try testing.expectError(error.Unsupported, datagram.read(&buffer));
        try testing.expectError(error.Unsupported, datagram.read(&.{}));
        try testing.expectError(error.Unsupported, datagram.write_then_read("a", &buffer));
        try testing.expectEqual(calls, I2C_Bus.calls);
    }
}
