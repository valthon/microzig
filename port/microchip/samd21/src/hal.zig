const microzig = @import("microzig");
const startup = @import("hal/startup.zig");

pub const clocks = @import("hal/clocks.zig");
pub const time = @import("hal/time.zig");
pub const gpio = @import("hal/gpio.zig");
pub const calibration = @import("hal/calibration.zig");
pub const flash = @import("hal/flash.zig");
pub const dmac = @import("hal/dmac.zig");
pub const adc = @import("hal/adc.zig");
pub const eic = @import("hal/eic.zig");
pub const infrared = @import("hal/infrared.zig");
pub const sercom = @import("hal/sercom.zig");
pub const i2c = @import("hal/i2c.zig");
pub const spi = @import("hal/spi.zig");
pub const uart = @import("hal/uart.zig");
pub const ws2812 = @import("hal/ws2812.zig");
pub const ptc = @import("hal/ptc.zig");
pub const pdm_decimator = @import("hal/pdm_decimator.zig");
pub const pdm_microphone = @import("hal/pdm_microphone.zig");
pub const dac_audio = @import("hal/dac_audio.zig");
pub const usb = @import("hal/usb.zig");
pub const watchdog = @import("hal/watchdog.zig");
pub const reset = @import("hal/reset.zig");
pub const brown_out = @import("hal/brown_out.zig");
pub const rtc = @import("hal/rtc.zig");
pub const power = @import("hal/power.zig");
pub const drivers = @import("hal/drivers.zig");

pub const HAL_Options = struct {
    clock: ?clocks.Config = null,
    time_base: enum { systick, none } = .systick,
};

const uses_systick = microzig.options.hal.time_base == .systick;

pub const default_interrupts: microzig.InterruptOptions = .{
    .SysTick = if (uses_systick) .{ .c = time.interrupt } else null,
};

comptime {
    _ = @import("hal/atomic.zig");
    if (uses_systick and microzig.options.interrupts.SysTick != null)
        @compileError("select microzig_options.hal.time_base = .none to install a SysTick handler");
}

pub fn init() void {
    startup.run(clocks.StartupRegisters{}, clocks.config, uses_systick) catch |err| @panic(@errorName(err));
}
