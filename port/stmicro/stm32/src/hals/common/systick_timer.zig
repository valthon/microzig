const microzig = @import("microzig");
const cpu_systick = @import("systick.zig");
const ClockDevice = microzig.drivers.base.ClockDevice;
const time = microzig.drivers.time;
const vtable: ClockDevice.VTable = .{ .get_time_since_boot = get_time_since_boot, .sleep = sleep };

const Error = error{
    CpuSystickNotInitialized,
};

pub fn get_time_since_boot(_: *anyopaque) time.Absolute {
    const us = cpu_systick.get_time_since_boot();
    return @fromBackingInt(us);
}

fn sleep(_: *anyopaque, time_us: u64) void {
    if (time_us == 0) return;
    // One microsecond more, because the sleep may start at the end of one.
    const end = cpu_systick.get_time_since_boot() +| time_us +| 1;
    while (cpu_systick.get_time_since_boot() < end) {}
}

pub fn clock_device() Error!ClockDevice {
    if (!cpu_systick.is_initialized()) {
        return Error.CpuSystickNotInitialized;
    }
    return .{
        .ptr = undefined,
        .vtable = &vtable,
    };
}
