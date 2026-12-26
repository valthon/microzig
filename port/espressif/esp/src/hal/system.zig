const microzig = @import("microzig");
const compatibility = @import("compatibility.zig");

/// Peripheral mask for this specific chip. The set of fields varies from chip to chip, the names
/// of the peripherals that exist on more than one chip do not.
pub const PeripheralMask = chip_specific.PeripheralMask;

/// Disables most peripheral clocks and puts peripherals in the reset state to bring them to a
/// known state. C6 and H2 also select RC_FAST for LP_FAST at application startup.
pub fn init() void {
    chip_specific.init();
    switch (compatibility.chip) {
        .esp32_s31 => @compileError("hal.system is not ported to ESP32-S31"),
        .esp32_p4 => @compileError("hal.system is not ported to ESP32-P4"),
        .esp32_c3 => {},
        .esp32_c6 => if (!@import("lp_companion_config.zig").enabled) @import("clocks/esp32_c6.zig").init_lp_fast(),
        .esp32_h2 => @import("clocks/sleep_h2.zig").init_lp_fast(),
    }
}

/// Enables the clocks of the peripherals in the mask.
pub const clocks_enable_set = chip_specific.clocks_enable_set;

/// Disables the clocks of the peripherals in the mask.
pub const clocks_enable_clear = chip_specific.clocks_enable_clear;

/// Puts the peripherals in the mask into reset and releases them again.
pub const peripheral_reset = chip_specific.peripheral_reset;

/// Puts the peripherals in the mask into reset.
pub const peripheral_reset_set = chip_specific.peripheral_reset_set;

/// Releases the peripherals in the mask from reset.
pub const peripheral_reset_clear = chip_specific.peripheral_reset_clear;

/// Enable clocks and release peripherals from reset.
pub const enable_clocks_and_release_reset = chip_specific.enable_clocks_and_release_reset;

/// Restarts an ESP32-C6 or ESP32-H2 through ROM.
///
/// The C6 follows ESP-IDF's esp_restart_noos(). Its RTC watchdog backstop is
/// the flash-boot protection (TRM v1.2 §15.2.2.4), so it covers SPI flash
/// boot; a boot from ROM download mode has none. The H2 uses the ROM system
/// reset, as ESP-IDF's bootloader_reset() does, and has no backstop.
pub fn restart() noreturn {
    if (comptime @import("lp_companion_config.zig").hp_bench)
        @compileError("companion bench must use reset_companion_bench");
    switch (compatibility.chip) {
        .esp32_c6 => @import("system/restart_c6.zig").restart(),
        .esp32_h2 => {
            microzig.interrupt.disable_interrupts();
            @import("rom.zig").functions.esp_rom_software_reset_system();
        },
        else => @compileError("hal.system.restart is supported only on ESP32-C6 and ESP32-H2"),
    }
}

pub const reset_companion_bench = if (@import("lp_companion_config.zig").hp_bench)
    @import("system/restart_c6.zig").reset_companion_bench
else
    @compileError("reset_companion_bench requires a C6 companion bench");
pub const companion_bench_reset_marker = if (@import("lp_companion_config.zig").hp_bench)
    @import("system/restart_c6.zig").companion_bench_reset_marker
else
    @compileError("companion_bench_reset_marker requires a C6 companion bench");

/// Software triggered interrupts routed from the cpu back into the interrupt matrix.
pub const CPU_Interrupt = chip_specific.CPU_Interrupt;

const chip_specific = switch (compatibility.chip) {
    .esp32_s31 => @compileError("hal.system is not ported to ESP32-S31"),
    .esp32_p4 => @compileError("hal.system is not ported to ESP32-P4"),
    .esp32_c3 => @import("system/esp32_c3.zig"),
    .esp32_c6, .esp32_h2 => @import("system/esp32_c6.zig"),
};
