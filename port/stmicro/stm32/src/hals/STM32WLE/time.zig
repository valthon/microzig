//! Microseconds since `hal.init`, from SysTick.

const microzig = @import("microzig");
const systick = @import("../common/systick.zig");
const systick_timer = @import("../common/systick_timer.zig");
const time = microzig.drivers.time;

pub fn get_time_since_boot() time.Absolute {
    return .from_us(systick.get_time_since_boot());
}

/// Panics before `hal.init`, when time stands still.
pub fn clock_device() microzig.drivers.base.ClockDevice {
    return systick_timer.clock_device() catch @panic("the time base is not running");
}

pub fn sleep_ms(ms: u32) void {
    clock_device().sleep_ms(ms);
}

pub fn sleep_us(us: u64) void {
    clock_device().sleep_us(us);
}
