const compatibility = @import("compatibility.zig");

pub const sleep = switch (compatibility.chip) {
    .esp32_s31 => @compileError("hal.clocks is not ported to ESP32-S31"),
    .esp32_p4 => @compileError("hal.clocks is not ported to ESP32-P4"),
    .esp32_c3 => @import("sleep.zig"),
    .esp32_c6 => @import("sleep_c6.zig"),
    .esp32_h2 => @import("sleep_h2.zig"),
};

/// Clock config init error.
pub const Error = error{
    InvalidCpuClockFrequency,
};

/// Xtal clock frequency.
pub const xtal_clk_freq = chip_specific.xtal_clk_freq;

/// Cpu clock source descriptor for this specific chip. May vary from chip to chip with platform.
pub const CPU_ClockSource = chip_specific.CPU_ClockSource;

/// Clock config for this specific chip.
/// Required decls:
/// - `default`: default clock configuration
/// Required fields:
/// - `cpu_clk_freq`
/// - `xtal_clk_freq`
/// - `apb_clk_freq`
/// - `cpu_clk_source`
/// Required methods:
/// - `init`
/// - `init_comptime`
/// - `init_from_cpu_clock_source`
/// - `apply`
pub const Config = chip_specific.Config;

const chip_specific = switch (compatibility.chip) {
    .esp32_s31 => @compileError("hal.clocks is not ported to ESP32-S31"),
    .esp32_p4 => @compileError("hal.clocks is not ported to ESP32-P4"),
    .esp32_c3 => @import("clocks/esp32_c3.zig"),
    .esp32_c6 => @import("clocks/esp32_c6.zig"),
    .esp32_h2 => @import("clocks/esp32_h2.zig"),
};
