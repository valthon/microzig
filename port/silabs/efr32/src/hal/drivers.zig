const mz = @import("microzig");
const hal = @import("../hal.zig");

/// TIMER1 clock for shared drivers. Use the HAL's tolerance-aware delays.
pub fn clock_device() mz.drivers.base.ClockDevice {
    if (hal.options.time_base != .timer1) @compileError("clock_device requires the TIMER1 time base");
    return .{
        .ptr = undefined,
        .vtable = &.{ .get_time_since_boot = now, .sleep = sleep },
    };
}

fn now(_: *anyopaque) mz.drivers.time.Absolute {
    return .from_us(hal.time.get_time_since_boot());
}

fn sleep(_: *anyopaque, us: u64) void {
    var left = us;
    while (left > 0) {
        const part = @min(left, 1_000_000);
        hal.time.sleep_us(part);
        left -= part;
    }
}
