//!
//! This file implements driver abstractions based on HAL devices.
//!

const microzig = @import("microzig");
const gpio = @import("./gpio.zig");
const i2c = @import("./i2c.zig");
const spi = @import("./spi.zig");
const mdf = microzig.drivers;

const time = microzig.hal.time;

const drivers = microzig.drivers.base;

const DatagramDevice = drivers.DatagramDevice;
const Digital_IO = drivers.Digital_IO;
const I2C_Error = drivers.I2C_Device.Error;
const I2C_Address = drivers.I2C_Device.Address;

/// Adapts the configured I²C controller to `I2C_Device`.
///
/// If recovery expires while this controller still owns the bus, the failed
/// transfer returns its original error and leaves the controller disabled.
/// Subsequent transfers map `RecoveryRequired` to `UnknownAbort`. In that case,
/// wait for an idle bus and reapply the original configuration and pin remap
/// with `i2c.Setup.apply` before retrying. Recovery that cancels a queued START
/// or otherwise leaves the controller enabled permits an ordinary retry.
pub fn I2C_Device(comptime config: i2c.Config) type {
    return struct {
        const Self = @This();

        /// Selects which I²C bus should be used.
        bus: i2c.I2C,

        /// Default timeout duration
        timeout: ?mdf.time.Duration = null,

        pub fn init(bus: i2c.I2C, timeout: ?mdf.time.Duration) Self {
            return .{
                .bus = bus,
                .timeout = timeout,
            };
        }

        pub fn i2c_device(dev: *Self) drivers.I2C_Device {
            return .{
                .ptr = dev,
                .vtable = &i2c_vtable,
            };
        }

        pub fn write(dev: Self, address: I2C_Address, buf: []const u8) I2C_Error!void {
            return dev.bus.write_auto(config, address, buf, dev.timeout) catch |err| map_i2c_error(err);
        }

        pub fn writev(dev: Self, address: I2C_Address, chunks: []const []const u8) I2C_Error!void {
            return dev.bus.writev_auto(config, address, chunks, dev.timeout) catch |err| map_i2c_error(err);
        }

        pub fn read(dev: Self, address: I2C_Address, buf: []u8) I2C_Error!usize {
            dev.bus.read_auto(config, address, buf, dev.timeout) catch |err| return map_i2c_error(err);
            return buf.len;
        }

        pub fn readv(dev: Self, address: I2C_Address, chunks: []const []u8) I2C_Error!usize {
            dev.bus.readv_auto(config, address, chunks, dev.timeout) catch |err| return map_i2c_error(err);
            return microzig.utilities.SliceVector([]u8).init(chunks).size();
        }

        pub fn write_then_read(dev: Self, address: I2C_Address, src: []const u8, dst: []u8) I2C_Error!void {
            return dev.writev_then_readv(address, &.{src}, &.{dst});
        }

        pub fn writev_then_readv(
            dev: Self,
            address: I2C_Address,
            write_chunks: []const []const u8,
            read_chunks: []const []u8,
        ) I2C_Error!void {
            return dev.bus.writev_then_readv_auto(config, address, write_chunks, read_chunks, dev.timeout) catch |err|
                map_i2c_error(err);
        }

        const i2c_vtable = drivers.I2C_Device.VTable{
            .writev_fn = writev_fn,
            .readv_fn = readv_fn,
            .writev_then_readv_fn = writev_then_readv_fn,
        };

        fn writev_fn(dd: *anyopaque, address: I2C_Address, chunks: []const []const u8) I2C_Error!void {
            const dev: *Self = @ptrCast(@alignCast(dd));
            return dev.writev(address, chunks);
        }

        fn readv_fn(dd: *anyopaque, address: I2C_Address, chunks: []const []u8) I2C_Error!usize {
            const dev: *Self = @ptrCast(@alignCast(dd));
            return dev.readv(address, chunks);
        }

        fn writev_then_readv_fn(
            dd: *anyopaque,
            address: I2C_Address,
            write_chunks: []const []const u8,
            read_chunks: []const []u8,
        ) I2C_Error!void {
            const dev: *Self = @ptrCast(@alignCast(dd));
            return dev.writev_then_readv(address, write_chunks, read_chunks);
        }
    };
}

fn map_i2c_error(err: i2c.Error) I2C_Error {
    return switch (err) {
        error.ArbitrationLost, error.BusError, error.Overrun, error.TransferTooLong, error.DmaTransferFailed, error.DmaBusy, error.ClockUnavailable, error.RecoveryRequired => error.UnknownAbort,
        else => |protocol_error| protocol_error,
    };
}

test "I2C adapter maps required recovery and preserves the original timeout" {
    const testing = @import("std").testing;
    try testing.expectEqual(error.UnknownAbort, map_i2c_error(error.RecoveryRequired));
    try testing.expectEqual(error.Timeout, map_i2c_error(error.Timeout));
}

///
/// Implementation of a digital i/o device.
///
pub const GPIO_Device = struct {
    pub const SetDirError = Digital_IO.SetDirError;
    pub const SetBiasError = Digital_IO.SetBiasError;
    pub const WriteError = Digital_IO.WriteError;
    pub const ReadError = Digital_IO.ReadError;

    pub const State = Digital_IO.State;
    pub const Direction = Digital_IO.Direction;

    pin: gpio.Pin,
    bias: ?gpio.Pull = null,

    pub fn init(pin: gpio.Pin) GPIO_Device {
        return .{ .pin = pin };
    }

    pub fn digital_io(dio: *GPIO_Device) Digital_IO {
        return Digital_IO{
            .ptr = dio,
            .vtable = &vtable,
        };
    }

    pub fn set_direction(dio: GPIO_Device, dir: Direction) SetDirError!void {
        switch (dir) {
            .output => dio.pin.set_mode(.{ .output = .general_purpose_push_pull }),
            .input => if (dio.bias) |pull|
                dio.pin.set_input_pull(pull)
            else
                dio.pin.set_input_mode(.pull),
        }
    }

    pub fn set_bias(dio: *GPIO_Device, maybe_bias: ?State) SetBiasError!void {
        const pull: gpio.Pull = if (maybe_bias) |bias| switch (bias) {
            .low => .down,
            .high => .up,
        } else .disabled;
        dio.bias = pull;
        // Digital inputs can apply this immediately. Other modes keep their
        // configuration until set_direction selects input.
        dio.pin.set_pull(pull);
    }

    pub fn write(dio: GPIO_Device, state: State) WriteError!void {
        dio.pin.put(state.value());
    }

    pub fn read(dio: GPIO_Device) ReadError!State {
        return @fromBackingInt(dio.pin.read());
    }

    const vtable = Digital_IO.VTable{
        .set_direction_fn = set_direction_fn,
        .set_bias_fn = set_bias_fn,
        .write_fn = write_fn,
        .read_fn = read_fn,
    };

    fn set_direction_fn(io: *anyopaque, dir: Direction) SetDirError!void {
        const gd: *GPIO_Device = @ptrCast(@alignCast(io));
        try gd.set_direction(dir);
    }

    fn set_bias_fn(io: *anyopaque, bias: ?State) SetBiasError!void {
        const gd: *GPIO_Device = @ptrCast(@alignCast(io));

        try gd.set_bias(bias);
    }

    fn write_fn(io: *anyopaque, state: State) WriteError!void {
        const gd: *GPIO_Device = @ptrCast(@alignCast(io));

        try gd.write(state);
    }

    fn read_fn(io: *anyopaque) ReadError!State {
        const gd: *GPIO_Device = @ptrCast(@alignCast(io));
        return try gd.read();
    }
};

test "GPIO adapter applies a button's bias requested before input direction" {
    const testing = @import("std").testing;
    const Button = mdf.input.DebouncedButton(.{ .active_state = .low });
    const pin: gpio.Pin = .init(0, 0);
    const port = pin.get_port();
    var device: GPIO_Device = .init(pin);
    const io = device.digital_io();

    try io.set_direction(.output);
    _ = try Button.init(io);
    try testing.expectEqual(0b1000, port.CFGLR.raw);
    try testing.expectEqual(1, port.BSHR.raw);
    port.OUTDR.raw = 1; // Latch state after the BSHR write.

    try io.set_direction(.output);
    const output_config = port.CFGLR.raw;
    try io.set_bias(.low);
    try testing.expectEqual(output_config, port.CFGLR.raw);
    try testing.expectEqual(0, port.BCR.raw);
    try io.set_direction(.input);
    try testing.expectEqual(0b1000, port.CFGLR.raw);
    try testing.expectEqual(1, port.BCR.raw);
    port.OUTDR.raw = 0; // Latch state after the BCR write.

    pin.set_input_mode(.analog);
    port.BSHR.raw = 0;
    try io.set_bias(.high);
    try testing.expectEqual(0, port.CFGLR.raw);
    try testing.expectEqual(0, port.BSHR.raw);
    try io.set_direction(.input);
    try testing.expectEqual(0b1000, port.CFGLR.raw);
    try testing.expectEqual(1, port.BSHR.raw);

    try io.set_direction(.output);
    try io.set_bias(null);
    try testing.expectEqual(output_config, port.CFGLR.raw);
    try io.set_direction(.input);
    try testing.expectEqual(0b0100, port.CFGLR.raw);
}

test "GPIO adapter leaves an existing button pull undisturbed" {
    const testing = @import("std").testing;
    const Button = mdf.input.DebouncedButton(.{ .active_state = .low });
    const pin: gpio.Pin = .init(1, 0);
    const port = pin.get_port();
    pin.set_input_mode(.pull);
    port.OUTDR.raw = 1;
    const writes_before = port.CFGLR.writes;
    var device: GPIO_Device = .init(pin);

    _ = try Button.init(device.digital_io());

    try testing.expectEqual(writes_before, port.CFGLR.writes);
    try testing.expectEqual(0, port.BSHR.raw);
    try testing.expectEqual(0, port.BCR.raw);
}

/// A SPI Datagram Device implementation
/// Generic over SPI configuration to enable compile-time DMA optimization
/// Manages chip select pin via connect/disconnect
///
pub fn SPI_DatagramDevice(comptime config: spi.Config) type {
    return struct {
        const Self = @This();

        /// Selects which SPI bus should be used
        bus: spi.SPI,

        /// Chip select pin (managed by this device)
        cs_pin: gpio.Pin,

        /// CS polarity (false = active low, true = active high)
        cs_active_high: bool,

        /// Default timeout duration
        timeout: ?mdf.time.Duration = null,

        pub fn init(
            bus: spi.SPI,
            cs_pin: gpio.Pin,
            cs_active_high: bool,
            timeout: ?mdf.time.Duration,
        ) Self {
            return .{
                .bus = bus,
                .cs_pin = cs_pin,
                .cs_active_high = cs_active_high,
                .timeout = timeout,
            };
        }

        pub fn datagram_device(dev: *Self) DatagramDevice {
            return .{
                .ptr = dev,
                .vtable = &datagram_vtable,
            };
        }

        /// Connect to the device (assert chip select)
        pub fn connect(dev: Self) DatagramDevice.ConnectError!void {
            dev.cs_pin.put(if (dev.cs_active_high) 1 else 0);
        }

        /// Disconnect from the device (deassert chip select)
        pub fn disconnect(dev: Self) void {
            dev.cs_pin.put(if (dev.cs_active_high) 0 else 1);
        }

        pub fn writev(dev: Self, chunks: []const []const u8) DatagramDevice.WriteError!void {
            return dev.bus.writev_auto(config, chunks, dev.timeout) catch |err| switch (err) {
                error.Timeout => DatagramDevice.WriteError.Timeout,
                else => DatagramDevice.WriteError.IoError,
            };
        }

        pub fn readv(dev: Self, chunks: []const []u8) DatagramDevice.ReadError!usize {
            dev.bus.readv_auto(config, chunks, dev.timeout) catch |err|
                return switch (err) {
                    error.Timeout => DatagramDevice.ReadError.Timeout,
                    else => DatagramDevice.ReadError.IoError,
                };
            // Calculate total bytes read
            var total: usize = 0;
            for (chunks) |chunk| {
                total += chunk.len;
            }
            return total;
        }

        pub fn writev_then_readv(
            dev: Self,
            write_chunks: []const []const u8,
            read_chunks: []const []u8,
        ) DatagramDevice.ReadError!void {
            // Send write chunks
            dev.bus.writev_auto(config, write_chunks, dev.timeout) catch |err|
                return switch (err) {
                    error.Timeout => DatagramDevice.ReadError.Timeout,
                    else => DatagramDevice.ReadError.IoError,
                };

            // Receive read chunks
            dev.bus.readv_auto(config, read_chunks, dev.timeout) catch |err|
                return switch (err) {
                    error.Timeout => DatagramDevice.ReadError.Timeout,
                    else => DatagramDevice.ReadError.IoError,
                };
        }

        const datagram_vtable = DatagramDevice.VTable{
            .connect_fn = connect_fn,
            .disconnect_fn = disconnect_fn,
            .writev_fn = writev_fn,
            .readv_fn = readv_fn,
            .writev_then_readv_fn = writev_then_readv_fn,
        };

        fn connect_fn(dd: *anyopaque) DatagramDevice.ConnectError!void {
            const dev: *Self = @ptrCast(@alignCast(dd));
            try dev.connect();
        }

        fn disconnect_fn(dd: *anyopaque) void {
            const dev: *Self = @ptrCast(@alignCast(dd));
            dev.disconnect();
        }

        fn writev_fn(dd: *anyopaque, chunks: []const []const u8) DatagramDevice.WriteError!void {
            const dev: *Self = @ptrCast(@alignCast(dd));
            return dev.writev(chunks);
        }

        fn readv_fn(dd: *anyopaque, chunks: []const []u8) DatagramDevice.ReadError!usize {
            const dev: *Self = @ptrCast(@alignCast(dd));
            return dev.readv(chunks);
        }

        fn writev_then_readv_fn(
            dd: *anyopaque,
            write_chunks: []const []const u8,
            read_chunks: []const []u8,
        ) DatagramDevice.ReadError!void {
            const dev: *Self = @ptrCast(@alignCast(dd));
            return dev.writev_then_readv(write_chunks, read_chunks);
        }
    };
}

///
/// Implementation of a time device
///
pub const ClockDevice = struct {
    pub fn clock_device(td: *ClockDevice) drivers.ClockDevice {
        _ = td;
        comptime require_time_base();
        return drivers.ClockDevice{
            .ptr = undefined,
            .vtable = &.{
                .get_time_since_boot = get_time_since_boot_fn,
                .sleep = sleep_fn,
            },
        };
    }

    fn get_time_since_boot_fn(td: *anyopaque) mdf.time.Absolute {
        _ = td;
        return time.get_time_since_boot();
    }

    fn sleep_fn(_: *anyopaque, time_us: u64) void {
        time.sleep_us(time_us);
    }
};

/// A clock device has no error channel, so it needs a time base at compile time.
fn require_time_base() void {
    if (time.selection() == .none)
        @compileError("A CH32V clock device needs a time base; select .tim2 or .systick, not .none");
}

///
/// Implementation of a `ClockDevice` that uses the HAL's `time` module.
///
pub fn clock_device() drivers.ClockDevice {
    comptime require_time_base();
    const S = struct {
        const vtable: drivers.ClockDevice.VTable = .{
            .get_time_since_boot = get_time_since_boot_fn,
            .sleep = sleep_fn,
        };

        fn get_time_since_boot_fn(_: *anyopaque) mdf.time.Absolute {
            return time.get_time_since_boot();
        }

        fn sleep_fn(_: *anyopaque, time_us: u64) void {
            time.sleep_us(time_us);
        }
    };

    return .{
        .ptr = undefined,
        .vtable = &S.vtable,
    };
}
