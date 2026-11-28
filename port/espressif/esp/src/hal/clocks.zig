const compatibility = @import("compatibility.zig");

pub const sleep = switch (compatibility.chip) {
    .esp32_c3 => @import("sleep.zig"),
    .esp32_c6 => @import("sleep_c6.zig"),
    .esp32_h2 => unsupported_sleep(),
};

/// Clock config init error.
pub const Error = error{
    InvalidCpuClockFrequency,
};

/// Xtal clock frequency.
pub const xtal_clk_freq = chip_specific.xtal_clk_freq;

/// Cpu clock source descriptor for this specific chip. May vary from chip to chip with platform.
pub const CpuClockSource = chip_specific.CpuClockSource;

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
    .esp32_c3 => @import("clocks/esp32_c3.zig"),
    .esp32_c6 => @import("clocks/esp32_c6.zig"),
    .esp32_h2 => @import("clocks/esp32_h2.zig"),
};

fn unsupported_sleep() type {
    compatibility.require_not_esp32_h2("hal.clocks.sleep");
    return void;
}
