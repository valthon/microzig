//! ESP32-C6 TRM v1.2 §§7.7, 7.13, 7.16.4. GPIO0–7 only.
//! Usable from HP or LP; one core must own pad/mux configuration at a time.
//! Pad holds must be released by the application before changing a held pad.
const std = @import("std");
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const companion = @import("lp_companion_config.zig");

pub const Config = struct {
    input: bool = true,
    output: bool = false,
    initial_level: u1 = 0,
    open_drain: bool = false,
    pull: enum { none, up, down } = .none,
    function: enum(u3) { gpio = 0, peripheral = 1 } = .gpio,
};

pub fn apply(comptime pin: u3, config: Config) void {
    if (comptime companion.enabled) {
        if (comptime companion.is_lp or companion.descriptor.lp_pads() & (@as(u8, 1) << pin) != 0)
            @compileError("ESP32-C6 LP companion owns pad configuration");
    }
    apply_impl(pin, config, false);
}

pub fn apply_cold(comptime pin: u3, config: Config) void {
    if (comptime !companion.enabled or companion.is_lp) @compileError("LP cold pad setup is HP-only");
    @import("lp_companion_hp.zig").require_cold_setup();
    apply_impl(pin, config, true);
}

inline fn apply_impl(comptime pin: u3, config: Config, comptime startup: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (comptime companion.enabled and !startup) @import("lp_companion_hp.zig").require_pad_access(pin);
    // Preload before enabling the output to avoid a spurious transition.
    if (comptime companion.enabled) put_impl(pin, config.initial_level) else put(pin, config.initial_level);
    @field(p.LP_IO, std.fmt.comptimePrint("PIN{d}", .{pin})).modify(.{ .PAD_DRIVER = @intFromBool(config.open_drain) });
    @field(p.LP_IO, std.fmt.comptimePrint("GPIO{d}", .{pin})).modify(.{
        .MCU_SEL = @backingInt(config.function),
        .SLP_SEL = 0,
        .FUN_IE = @intFromBool(config.input),
        .FUN_WPU = @intFromBool(config.pull == .up),
        .FUN_WPD = @intFromBool(config.pull == .down),
    });
    if (config.output) {
        p.LP_IO.OUT_ENABLE_W1TS.write(.{ .ENABLE_W1TS = @as(u8, 1) << pin });
    } else {
        p.LP_IO.OUT_ENABLE_W1TC.write(.{ .ENABLE_W1TC = @as(u8, 1) << pin });
    }
    const mux = p.LP_AON.GPIO_MUX.read().SEL;
    p.LP_AON.GPIO_MUX.modify(.{ .SEL = mux | (@as(u8, 1) << pin) });
}

pub fn put(pin: u3, level: u1) void {
    const cs = if (companion.enabled) microzig.interrupt.enter_critical_section() else {};
    defer if (companion.enabled) cs.leave();
    if (comptime companion.enabled) {
        if (!companion.is_lp) @compileError("ESP32-C6 LP companion pad output is LP-only");
        @import("lp_companion_lp.zig").require_running();
        if (companion.descriptor.outputs & (@as(u8, 1) << pin) == 0)
            @panic("ESP32-C6 LP output pad is undeclared");
    }
    put_impl(pin, level);
}

inline fn put_impl(pin: u3, level: u1) void {
    if (level != 0) {
        p.LP_IO.OUT_DATA_W1TS.write(.{ .OUT_DATA_W1TS = @as(u8, 1) << pin });
    } else {
        p.LP_IO.OUT_DATA_W1TC.write(.{ .OUT_DATA_W1TC = @as(u8, 1) << pin });
    }
}

pub fn read(pin: u3) u1 {
    if (comptime companion.enabled) {
        if (!companion.is_lp) @compileError("ESP32-C6 LP companion pad input is LP-only");
        @import("lp_companion_lp.zig").require_running();
        if (companion.descriptor.inputs & (@as(u8, 1) << pin) == 0)
            @panic("ESP32-C6 LP input pad is undeclared");
    }
    return @truncate(p.LP_IO.IN.read().DATA_NEXT >> pin);
}

/// Return a pad to the HP IO MUX; configure its HP function separately.
pub fn release(pin: u3) void {
    if (comptime companion.enabled) {
        if (companion.is_lp) @compileError("ESP32-C6 LP companion owns pad configuration");
    }
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (comptime companion.enabled) @import("lp_companion_hp.zig").require_pad_access(pin);
    p.LP_IO.OUT_ENABLE_W1TC.write(.{ .ENABLE_W1TC = @as(u8, 1) << pin });
    const mux = p.LP_AON.GPIO_MUX.read().SEL;
    p.LP_AON.GPIO_MUX.modify(.{ .SEL = mux & ~(@as(u8, 1) << pin) });
}

const impl = @This();

pub const CompanionApi = struct {
    pub const Config = impl.Config;
    pub const apply = impl.apply;
    pub const put = impl.put;
    pub const read = impl.read;
    pub const release = impl.release;
};
