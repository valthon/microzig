const std = @import("std");
const microzig = @import("microzig");
const gpio = @import("gpio.zig");
const pad = @import("gpio_pad.zig");
const time = @import("time.zig");
const i2c_steps = @import("i2c_steps.zig");
const spi = @import("spi.zig");
const uart = @import("uart.zig");
const base = microzig.drivers.base;
const Duration = microzig.drivers.time.Duration;

pub const Digital_IO = struct {
    pin: gpio.Pin,

    /// Keep the adapter stationary while the interface is borrowed.
    pub fn digital_io(dev: *Digital_IO) base.Digital_IO {
        return .{ .ptr = dev, .vtable = &vtable };
    }

    const vtable: base.Digital_IO.VTable = .{
        .set_direction_fn = set_direction,
        .set_bias_fn = set_bias,
        .write_fn = write,
        .read_fn = read,
    };

    fn set_direction(ctx: *anyopaque, direction: base.Digital_IO.Direction) base.Digital_IO.SetDirError!void {
        const dev: *Digital_IO = @ptrCast(@alignCast(ctx));
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        pad.configure_digital(dev.pin, direction == .output);
    }

    fn set_bias(ctx: *anyopaque, bias: ?base.Digital_IO.State) base.Digital_IO.SetBiasError!void {
        const dev: *Digital_IO = @ptrCast(@alignCast(ctx));
        dev.pin.set_pull(if (bias) |state| switch (state) {
            .low => .down,
            .high => .up,
        } else .none) catch return error.Unsupported;
    }

    fn write(ctx: *anyopaque, state: base.Digital_IO.State) base.Digital_IO.WriteError!void {
        const dev: *Digital_IO = @ptrCast(@alignCast(ctx));
        dev.pin.put(state.value());
    }

    fn read(ctx: *anyopaque) base.Digital_IO.ReadError!base.Digital_IO.State {
        const dev: *Digital_IO = @ptrCast(@alignCast(ctx));
        return @fromBackingInt(dev.pin.read());
    }
};

/// A device on an `spi.Bus`, with its select on any pin. `connect` takes the bus and selects the
/// device, so other devices and callers get `DeviceBusy` or `Busy` until `disconnect`.
pub fn SPI_Device(comptime Bus: type) type {
    return struct {
        const Self = @This();
        const DatagramDevice = base.DatagramDevice;

        chip_select: gpio.Pin,

        /// Deselects the device. Do this for all devices of the bus before the first `connect`.
        pub fn init(chip_select: gpio.Pin) Self {
            chip_select.put(1);
            // `connect` reads the pad.
            chip_select.set_input_enable(true);
            chip_select.set_direction(.out);
            chip_select.set_function(null);
            return .{ .chip_select = chip_select };
        }

        /// Keep the adapter stationary while the interface is borrowed, and between `connect` and
        /// `disconnect`.
        pub fn datagram_device(dev: *Self) DatagramDevice {
            return .{ .ptr = dev, .vtable = &vtable };
        }

        pub fn connect(dev: *Self) DatagramDevice.ConnectError!void {
            Bus.select(dev) catch |err| return switch (err) {
                error.Busy => error.DeviceBusy,
                error.Timeout => error.Timeout,
            };
            if (dev.chip_select.read() == 0) {
                // Something else holds the select low.
                Bus.deselect(dev);
                return error.DeviceBusy;
            }
            dev.chip_select.put(0);
        }

        /// Does nothing unless this device is connected.
        pub fn disconnect(dev: *Self) void {
            if (!Bus.is_selected(dev)) return;
            dev.chip_select.put(1);
            Bus.deselect(dev);
        }

        pub fn writev(dev: *Self, chunks: []const []const u8) DatagramDevice.WriteError!void {
            if (!Bus.is_selected(dev)) return error.NotConnected;
            for (chunks) |chunk| Bus.write_selected(dev, chunk) catch |err| return map_error(err);
        }

        pub fn readv(dev: *Self, chunks: []const []u8) DatagramDevice.ReadError!usize {
            if (!Bus.is_selected(dev)) return error.NotConnected;
            var total: usize = 0;
            for (chunks) |chunk| {
                Bus.read_selected(dev, chunk) catch |err| return map_error(err);
                total += chunk.len;
            }
            return total;
        }

        pub fn transceivev(dev: *Self, write_chunks: []const []const u8, read_chunks: []const []u8) DatagramDevice.WriteError!void {
            if (!Bus.is_selected(dev)) return error.NotConnected;
            var pairs: spi.ChunkPairs = .{ .out = write_chunks, .in = read_chunks };
            while (pairs.next()) |pair| {
                Bus.transceive_selected(dev, pair.out, pair.in) catch |err| return map_error(err);
            }
        }

        fn map_error(err: spi.Error) error{ IoError, Timeout } {
            return switch (err) {
                error.Timeout => error.Timeout,
                error.Busy, error.Overrun, error.DmaFailed => error.IoError,
            };
        }

        const vtable: DatagramDevice.VTable = .{
            .connect_fn = connect_fn,
            .disconnect_fn = disconnect_fn,
            .writev_fn = writev_fn,
            .readv_fn = readv_fn,
            .writev_then_readv_fn = writev_then_readv_fn,
            .transceivev_fn = transceivev_fn,
        };

        fn connect_fn(ctx: *anyopaque) DatagramDevice.ConnectError!void {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.connect();
        }

        fn disconnect_fn(ctx: *anyopaque) void {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            dev.disconnect();
        }

        fn writev_fn(ctx: *anyopaque, chunks: []const []const u8) DatagramDevice.WriteError!void {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.writev(chunks);
        }

        fn readv_fn(ctx: *anyopaque, chunks: []const []u8) DatagramDevice.ReadError!usize {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.readv(chunks);
        }

        fn writev_then_readv_fn(
            ctx: *anyopaque,
            write_chunks: []const []const u8,
            read_chunks: []const []u8,
        ) (DatagramDevice.WriteError || DatagramDevice.ReadError)!void {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            try dev.writev(write_chunks);
            _ = try dev.readv(read_chunks);
        }

        fn transceivev_fn(
            ctx: *anyopaque,
            write_chunks: []const []const u8,
            read_chunks: []const []u8,
        ) (DatagramDevice.WriteError || DatagramDevice.ReadError)!void {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.transceivev(write_chunks, read_chunks);
        }
    };
}

/// All devices on an `i2c.Bus`.
pub fn I2C_Device(comptime Bus: type) type {
    return struct {
        const Self = @This();
        const Address = base.I2C_Device.Address;
        const Error = base.I2C_Device.Error;

        timeout_us: ?u32,

        /// Without a time-out the bus uses its own, which grows with the length.
        pub fn init(timeout: ?Duration) Self {
            return .{ .timeout_us = to_timeout_us(timeout) };
        }

        /// Keep the adapter stationary while the interface is borrowed.
        pub fn i2c_device(dev: *Self) base.I2C_Device {
            return .{ .ptr = dev, .vtable = &vtable };
        }

        /// Without bytes this only sends the address, which tells whether the device is there.
        pub fn write(dev: Self, address: Address, bytes: []const u8) Error!void {
            return dev.writev(address, &.{bytes});
        }

        pub fn writev(dev: Self, address: Address, chunks: []const []const u8) Error!void {
            try check(address);
            Bus.writev(address, chunks, dev.timeout_us) catch |err| return map_error(err);
        }

        pub fn read(dev: Self, address: Address, buffer: []u8) Error!usize {
            return dev.readv(address, &.{buffer});
        }

        pub fn readv(dev: Self, address: Address, chunks: []const []u8) Error!usize {
            try dev.writev_then_readv(address, &.{}, chunks);
            return i2c_steps.size(chunks);
        }

        pub fn write_then_read(dev: Self, address: Address, bytes: []const u8, buffer: []u8) Error!void {
            return dev.writev_then_readv(address, &.{bytes}, &.{buffer});
        }

        pub fn writev_then_readv(
            dev: Self,
            address: Address,
            write_chunks: []const []const u8,
            read_chunks: []const []u8,
        ) Error!void {
            try check(address);
            Bus.writev_then_readv(address, write_chunks, read_chunks, dev.timeout_us) catch |err| return map_error(err);
        }

        fn check(address: Address) Error!void {
            address.check_reserved() catch return error.TargetAddressReserved;
        }

        fn map_error(err: i2c_steps.Error) Error {
            return switch (err) {
                error.DeviceNotPresent, error.NoAcknowledge, error.NoData => |e| e,
                error.Timeout, error.BusStuck => error.Timeout,
                // The interface has no error for a bus that is taken.
                error.ArbitrationLost, error.BusError, error.Busy => error.UnknownAbort,
            };
        }

        const InterfaceError = base.I2C_Device.InterfaceError;
        const vtable: base.I2C_Device.VTable = .{
            .writev_fn = writev_fn,
            .readv_fn = readv_fn,
            .writev_then_readv_fn = writev_then_readv_fn,
        };

        fn writev_fn(ctx: *anyopaque, address: Address, chunks: []const []const u8) InterfaceError!void {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.writev(address, chunks);
        }

        fn readv_fn(ctx: *anyopaque, address: Address, chunks: []const []u8) InterfaceError!usize {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.readv(address, chunks);
        }

        fn writev_then_readv_fn(
            ctx: *anyopaque,
            address: Address,
            write_chunks: []const []const u8,
            read_chunks: []const []u8,
        ) InterfaceError!void {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.writev_then_readv(address, write_chunks, read_chunks);
        }
    };
}

/// One device on an `i2c.Bus`.
pub fn I2C_DatagramDevice(comptime Bus: type) type {
    return struct {
        const Self = @This();
        const DatagramDevice = base.DatagramDevice;
        const Address = base.I2C_Device.Address;
        const Error = error{ IoError, Timeout, Unsupported };

        address: Address,
        timeout_us: ?u32,

        /// Without a time-out the bus uses its own, which grows with the length.
        pub fn init(address: Address, timeout: ?Duration) Self {
            return .{ .address = address, .timeout_us = to_timeout_us(timeout) };
        }

        /// Keep the adapter stationary while the interface is borrowed.
        pub fn datagram_device(dev: *Self) DatagramDevice {
            return .{ .ptr = dev, .vtable = &vtable };
        }

        pub fn write(dev: Self, datagram: []const u8) Error!void {
            return dev.writev(&.{datagram});
        }

        pub fn writev(dev: Self, chunks: []const []const u8) Error!void {
            try dev.check();
            Bus.writev(dev.address, chunks, dev.timeout_us) catch |err| return map_error(err);
        }

        pub fn read(dev: Self, datagram: []u8) Error!usize {
            return dev.readv(&.{datagram});
        }

        pub fn readv(dev: Self, chunks: []const []u8) Error!usize {
            const total = i2c_steps.size(chunks);
            if (total > 0) try dev.writev_then_readv(&.{}, chunks) else try dev.check();
            return total;
        }

        pub fn write_then_read(dev: Self, bytes: []const u8, buffer: []u8) Error!void {
            return dev.writev_then_readv(&.{bytes}, &.{buffer});
        }

        pub fn writev_then_readv(dev: Self, write_chunks: []const []const u8, read_chunks: []const []u8) Error!void {
            // The bus refuses a read of no bytes, and would not write either.
            if (i2c_steps.size(read_chunks) == 0) return dev.writev(write_chunks);
            try dev.check();
            Bus.writev_then_readv(dev.address, write_chunks, read_chunks, dev.timeout_us) catch |err| return map_error(err);
        }

        fn check(dev: Self) Error!void {
            dev.address.check_reserved() catch return error.Unsupported;
        }

        fn map_error(err: i2c_steps.Error) Error {
            return switch (err) {
                error.Timeout, error.BusStuck => error.Timeout,
                error.DeviceNotPresent, error.NoAcknowledge, error.ArbitrationLost, error.BusError, error.Busy => error.IoError,
                error.NoData => unreachable,
            };
        }

        const vtable: DatagramDevice.VTable = .{
            .connect_fn = null,
            .disconnect_fn = null,
            .writev_fn = writev_fn,
            .readv_fn = readv_fn,
            .writev_then_readv_fn = writev_then_readv_fn,
        };

        fn writev_fn(ctx: *anyopaque, chunks: []const []const u8) DatagramDevice.WriteError!void {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.writev(chunks);
        }

        fn readv_fn(ctx: *anyopaque, chunks: []const []u8) DatagramDevice.ReadError!usize {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.readv(chunks);
        }

        fn writev_then_readv_fn(
            ctx: *anyopaque,
            write_chunks: []const []const u8,
            read_chunks: []const []u8,
        ) (DatagramDevice.WriteError || DatagramDevice.ReadError)!void {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.writev_then_readv(write_chunks, read_chunks);
        }
    };
}

/// The byte stream of a `uart.Port` that the image has initialized. `Port.take_errors` tells whether
/// received bytes are missing.
pub fn UART_StreamDevice(comptime Port: type) type {
    return struct {
        const Self = @This();
        const StreamDevice = base.StreamDevice;

        read_timeout_us: ?u32,
        write_timeout_us: ?u32,

        /// Without a time-out the port uses its own.
        pub fn init(timeouts: struct { read: ?Duration = null, write: ?Duration = null }) Self {
            return .{
                .read_timeout_us = to_timeout_us(timeouts.read),
                .write_timeout_us = to_timeout_us(timeouts.write),
            };
        }

        /// Keep the adapter stationary while the interface is borrowed.
        pub fn stream_device(dev: *Self) StreamDevice {
            return .{ .ptr = dev, .vtable = &vtable };
        }

        /// Waits only if nothing fits, and returns the number of bytes taken.
        pub fn write(dev: Self, bytes: []const u8) StreamDevice.WriteError!usize {
            return dev.writev(&.{bytes});
        }

        pub fn writev(dev: Self, chunks: []const []const u8) StreamDevice.WriteError!usize {
            return move(Port.write, chunks, dev.write_timeout_us);
        }

        /// Waits only for the first byte. None in time is `Timeout`, since 0 would be the end of the
        /// stream.
        pub fn read(dev: Self, buffer: []u8) StreamDevice.ReadError!usize {
            return dev.readv(&.{buffer});
        }

        pub fn readv(dev: Self, chunks: []const []u8) StreamDevice.ReadError!usize {
            return move(Port.read, chunks, dev.read_timeout_us);
        }

        fn move(comptime function: anytype, chunks: anytype, timeout_us: ?u32) error{ IoError, Timeout, NotConnected }!usize {
            var total: usize = 0;
            for (chunks) |chunk| {
                if (chunk.len == 0) continue;
                const count = function(chunk, if (total == 0) timeout_us else 0) catch |err| {
                    // The bytes before it have moved. A lasting error comes back with the next call.
                    if (total > 0) break;
                    return switch (@as(uart.Error, err)) {
                        error.NotConnected, error.Timeout => |e| e,
                        error.DmaFailed => error.IoError,
                    };
                };
                total += count;
                if (count < chunk.len) break;
            }
            return total;
        }

        const vtable: StreamDevice.VTable = .{
            .connect_fn = null,
            .disconnect_fn = null,
            .writev_fn = writev_fn,
            .readv_fn = readv_fn,
        };

        fn writev_fn(ctx: *anyopaque, chunks: []const []const u8) StreamDevice.WriteError!usize {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.writev(chunks);
        }

        fn readv_fn(ctx: *anyopaque, chunks: [][]u8) StreamDevice.ReadError!usize {
            const dev: *Self = @ptrCast(@alignCast(ctx));
            return dev.readv(chunks);
        }
    };
}

fn to_timeout_us(timeout: ?Duration) ?u32 {
    return std.math.lossyCast(u32, (timeout orelse return null).to_us());
}

pub const ClockDevice = struct {
    pub fn clock_device(dev: *ClockDevice) base.ClockDevice {
        return .{ .ptr = dev, .vtable = &vtable };
    }

    const vtable: base.ClockDevice.VTable = .{ .get_time_since_boot = get_time_since_boot, .sleep = sleep };

    fn sleep(_: *anyopaque, us: u64) void {
        time.sleep_us(us);
    }

    fn get_time_since_boot(_: *anyopaque) microzig.drivers.time.Absolute {
        return time.get_time_since_boot();
    }
};
