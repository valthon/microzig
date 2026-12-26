const microzig = @import("microzig");
const gpio = @import("gpio.zig");
const pad = @import("gpio_pad.zig");
const time = @import("time.zig");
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
