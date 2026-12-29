//! Compile-time ownership of SYSTIMER units and LP timer target 0.
const microzig = @import("microzig");

pub const Mode = enum { auto, on, off };

pub const enabled = if (@import("builtin").is_test or @hasDecl(microzig, "rtos_host_probe")) false else select();

fn select() bool {
    const options = microzig.options.hal;
    if (options.systimer_guard == .off) return false;

    const chip = @import("compatibility.zig").chip;
    const companion = @import("lp_companion_config.zig").enabled;
    if (options.systimer_guard == .on) {
        if (chip != .esp32_c6) @compileError("hal.systimer_guard .on requires ESP32-C6");
        if (!options.rtos.enable) @compileError("hal.systimer_guard .on requires the RTOS");
        if (companion) @compileError("hal.systimer_guard .on conflicts with the LP core companion");
        return true;
    }

    const radios = options.radio.radios;
    return chip == .esp32_c6 and options.rtos.enable and !companion and
        (radios.wifi or radios.ble or radios.ieee802154);
}
