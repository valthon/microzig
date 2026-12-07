//! ESP32-C6 LP domain HAL. HP clocks, ROM calls and watchdog init do not run here.
pub const lp_core = @import("hal/lp_core.zig");

pub const lp_io = if (lp_companion_enabled) @import("hal/lp_io.zig").CompanionApi else @import("hal/lp_io.zig");

pub const lp_timer = @import("hal/lp_timer.zig");

pub const lp_uart = if (lp_companion_enabled) @import("hal/lp_uart.zig").CompanionApi else @import("hal/lp_uart.zig");

pub const lp_i2c = if (lp_companion_enabled) @import("hal/lp_i2c.zig").CompanionApi else @import("hal/lp_i2c.zig");

pub const HAL_Options = struct {
    lp_companion_descriptor: ?@import("hal/lp_companion_abi.zig").Descriptor = null,
};

pub const lp_companion_enabled = @import("hal/lp_companion_config.zig").enabled;
pub const lp_companion = if (lp_companion_enabled) @import("hal/lp_companion_lp.zig").Api else void;

comptime {
    if (lp_companion_enabled) @import("hal/lp_companion_lp.zig").export_cpu_hooks();
}
