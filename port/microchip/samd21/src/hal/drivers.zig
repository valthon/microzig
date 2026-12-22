const microzig = @import("microzig");
const gpio = @import("gpio.zig");
const pad = @import("gpio_pad.zig");
const time = @import("time.zig");
const spi = @import("spi.zig");
const base = microzig.drivers.base;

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
