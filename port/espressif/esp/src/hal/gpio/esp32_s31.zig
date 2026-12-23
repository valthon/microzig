//! ESP-IDF v6.1.1 soc/esp32s31/register/soc/{gpio_reg,io_mux_reg}.h,
//! soc/esp32s31/include/soc/{gpio_pins,gpio_sig_map,soc_caps}.h.
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const peripherals = microzig.chip.peripherals;
const GPIO = peripherals.GPIO;
const is_p4 = @import("../compatibility.zig").chip == .esp32_p4;
const IO_MUX = if (is_p4) peripherals.P4_IO_MUX else peripherals.IO_MUX;
const matrix = if (is_p4) peripherals.P4_GPIO_MATRIX else GPIO;

pub const pin_count = if (is_p4) 55 else 62;
pub const PinMask = if (is_p4) u55 else u62;

pub const InputSignal = enum(u8) {
    u0rxd = 10,
    u1rxd = 13,
    _,

    pub fn set_input_invert(self: InputSignal, invert: bool) void {
        @import("../primary_guard.zig").require_primary();
        shared.guarded_modify(microzig.interrupt, input_register(@backingInt(self)), .{ .FUNC_IN_INV_SEL = @intFromBool(invert) });
    }
};

pub const OutputSignal = enum(u9) {
    u0txd = 10,
    u1txd = 13,
    gpio = 256,
    _,
};

const first_input = if (is_p4) &matrix.INPUT1 else &GPIO.FUNC0_IN_SEL_CFG;
const first_output = if (is_p4) &matrix.OUTPUT0 else &GPIO.FUNC0_OUT_SEL_CFG;
const inputs: *volatile [if (is_p4) 255 else 256]@TypeOf(first_input.*) = @ptrCast(first_input);
const outputs: *volatile [pin_count]@TypeOf(first_output.*) = @ptrCast(first_output);
const pads: *volatile [pin_count]@TypeOf(IO_MUX.GPIO0) = @ptrCast(&IO_MUX.GPIO0);
const pins: *volatile [pin_count]@TypeOf(matrix.PIN0) = @ptrCast(&matrix.PIN0);

comptime {
    const Layout = @TypeOf(GPIO.*);
    if (is_p4) {
        std.debug.assert(@offsetOf(Layout, "FUNC255_IN_SEL_CFG") - @offsetOf(Layout, "FUNC1_IN_SEL_CFG") == 254 * 4);
        std.debug.assert(@offsetOf(@TypeOf(peripherals.IO_MUX.*), "gpio54") - @offsetOf(@TypeOf(peripherals.IO_MUX.*), "gpio0") == 54 * 4);
    } else {
        std.debug.assert(@offsetOf(Layout, "FUNC255_IN_SEL_CFG") - @offsetOf(Layout, "FUNC0_IN_SEL_CFG") == 255 * 4);
        std.debug.assert(@offsetOf(Layout, "FUNC61_OUT_SEL_CFG") - @offsetOf(Layout, "FUNC0_OUT_SEL_CFG") == 61 * 4);
        std.debug.assert(@offsetOf(Layout, "PIN61") - @offsetOf(Layout, "PIN0") == 61 * 4);
        std.debug.assert(@offsetOf(@TypeOf(IO_MUX.*), "GPIO61") - @offsetOf(@TypeOf(IO_MUX.*), "GPIO0") == 61 * 4);
    }
}

fn input_register(signal: u8) *volatile @TypeOf(first_input.*) {
    if (is_p4 and signal == 0) @panic("P4 GPIO matrix input 0 is reserved");
    return &inputs[signal - @as(u8, if (is_p4) 1 else 0)];
}

pub fn require_pin(pin: u8) void {
    if (is_p4) {
        if (pin >= pin_count) {
            const message = "GPIO number is not bonded to an ESP32-P4 pad";
            if (@inComptime()) @compileError(message);
            @panic(message);
        }
        return;
    }
    if (!is_bonded(pin)) {
        const message = "GPIO number is not bonded to an ESP32-S31 pad";
        if (@inComptime()) @compileError(message);
        @panic(message);
    }
}

/// ESP32-S31 only.
pub fn is_bonded(pin: u8) bool {
    return pin < pin_count and pin != 29 and pin != 41;
}

pub fn assert_usb_disabled(pin: u6) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    if (is_p4) {
        // IDF esp32p4 io_mux_reg.h assigns the on-chip USB PHYs to GPIO24–27.
        // Leave the pads reserved while the USB Serial/JTAG console owns PHY0.
        if (pin >= 24 and pin <= 27) @panic("GPIO pad is reserved for an internal USB PHY");
        return;
    }
    if (usb_conflict(pin)) |message| @panic(message);
}

/// ESP32-S31 only. Says how USB Serial/JTAG still uses the pad, or null.
pub fn usb_conflict(pin: u6) ?[]const u8 {
    // ESP32-S31 Datasheet v0.6 §2.3.4: GPIO33 is USB D-, GPIO34 is USB D+
    // (IDF v6.1.1 soc/esp32s31/register/soc/io_mux_reg.h). Each pad checks
    // only its own pulls. D+ is pulled up unless software overrides the
    // pulls and clears DP_PULLUP, which is how IDF's gpio_ll_pullup_dis
    // releases it (esp_hal_gpio/esp32s31/include/hal/gpio_ll.h). A D+/D-
    // exchange moves D+, and its pulls, to GPIO33 (the same gpio_ll.h
    // comment). The exchange is CONF0.EXCHG_PINS when EXCHG_PINS_OVERRIDE
    // is set, else the USB_DEVICE_EXCHG_PINS eFuse (ESP32-S31 SVD).
    if (pin != 33 and pin != 34) return null;
    const usb = peripherals.USB_DEVICE.CONF0.read();
    if (usb.USB_PAD_ENABLE != 0) return "GPIO pad is in use by USB Serial/JTAG";
    const swapped = if (usb.EXCHG_PINS_OVERRIDE != 0)
        usb.EXCHG_PINS != 0
    else
        peripherals.EFUSE.RD_SYS_PART2_DATA6.read().USB_DEVICE_EXCHG_PINS != 0;
    const d_minus: u6 = if (swapped) 34 else 33;
    const pulled = if (pin == d_minus)
        usb.DM_PULLUP != 0 or usb.DM_PULLDOWN != 0
    else
        usb.PAD_PULL_OVERRIDE == 0 or usb.DP_PULLUP != 0 or usb.DP_PULLDOWN != 0;
    return if (pulled) "USB Serial/JTAG still pulls this GPIO pad" else null;
}

pub fn drive_strength_value(_: u6, strength: @import("../gpio_encoding.zig").DriveStrength) u2 {
    return switch (strength) {
        .@"5mA" => 0,
        .@"10mA" => 1,
        .@"20mA" => 2,
        .@"40mA" => 3,
    };
}

pub fn set_mux(pin: u6, options: struct {
    pull_down: bool,
    pull_up: bool,
    drive_strength: u2,
    input_enable: bool,
    function: u3,
    input_filter_enable: bool,
}) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    shared.guarded_modify(microzig.interrupt, &pads[pin], .{
        .SLP_SEL = 0,
        .FUN_WPD = @intFromBool(options.pull_down),
        .FUN_WPU = @intFromBool(options.pull_up),
        .FUN_DRV = options.drive_strength,
        .FUN_IE = @intFromBool(options.input_enable),
        .MCU_SEL = options.function,
        .FILTER_EN = @intFromBool(options.input_filter_enable),
    });
    if (is_p4) {
        if (pin < 16) {
            // rtcio_ll_function_select(RTCIO_LL_FUNC_DIGITAL).
            const lp = peripherals.LP_IO_MUX;
            const lp_pads: *volatile [16]@TypeOf(lp.PAD0) = @ptrCast(&lp.PAD0);
            shared.guarded_modify(microzig.interrupt, &lp_pads[pin], .{ .REG_PAD0_MUX_SEL = 0 });
        }
    } else if (pin < 8) select_hp_mux(@intCast(pin));
}

/// Pads 0-7 follow the LP IO MUX while their LP_SYS.PADCTRL.PAD_MUX_SEL
/// bit is set (IDF v6.1.1 soc/esp32s31/register/soc/lp_system_reg.h).
/// Hand the pad back to the HP IO MUX, as IDF's gpio_config does through
/// rtcio_ll_function_select(.., RTCIO_LL_FUNC_DIGITAL).
fn select_hp_mux(pin: u3) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const padctrl = &peripherals.LP_SYS.PADCTRL;
    const selected = padctrl.read().PAD_MUX_SEL;
    const bit = @as(u8, 1) << pin;
    if (selected & bit != 0) padctrl.modify(.{ .PAD_MUX_SEL = selected & ~bit });
}

pub fn set_function(pin: u6, function: u3) void {
    require_pin(pin);
    shared.guarded_modify(microzig.interrupt, &pads[pin], .{ .MCU_SEL = function });
    if (!is_p4 and pin < 8) select_hp_mux(@intCast(pin));
}

pub fn set_pull(pin: u6, down: bool, up: bool) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    shared.guarded_modify(microzig.interrupt, &pads[pin], .{ .FUN_WPD = @intFromBool(down), .FUN_WPU = @intFromBool(up) });
}

pub fn set_drive_strength(pin: u6, value: u2) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    shared.guarded_modify(microzig.interrupt, &pads[pin], .{ .FUN_DRV = value });
}

pub fn set_input_enabled(pin: u6, enable: bool) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    shared.guarded_modify(microzig.interrupt, &pads[pin], .{ .FUN_IE = @intFromBool(enable) });
}

pub fn get_input_enabled(pin: u6) bool {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    return pads[pin].read().FUN_IE != 0;
}

pub fn set_input_filter_enabled(pin: u6, enable: bool) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    shared.guarded_modify(microzig.interrupt, &pads[pin], .{ .FILTER_EN = @intFromBool(enable) });
}

pub fn set_open_drain(pin: u6, enable: bool) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    shared.guarded_modify(microzig.interrupt, &pins[pin], .{ .PAD_DRIVER = @intFromBool(enable) });
}

pub fn select_gpio_output(pin: u6) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    shared.guarded_modify(microzig.interrupt, &outputs[pin], .{ .FUNC_OUT_SEL = 256, .FUNC_OE_SEL = 1 });
}

pub fn set_output_signal(pin: u6, options: struct {
    signal: u9,
    invert: bool,
    output_enable_signal_controlled_by_peripheral: bool,
    invert_output_enable_signal: bool,
}) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    outputs[pin].write(.{
        .FUNC_OUT_SEL = options.signal,
        .FUNC_OUT_INV_SEL = @intFromBool(options.invert),
        .FUNC_OE_SEL = @intFromBool(!options.output_enable_signal_controlled_by_peripheral),
        .FUNC_OE_INV_SEL = @intFromBool(options.invert_output_enable_signal),
    });
}

pub fn get_output_routing(pin: u6) u32 {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    return outputs[pin].raw;
}

pub fn set_output_routing(pin: u6, raw: u32) void {
    @import("../primary_guard.zig").require_primary();
    assert_usb_disabled(pin);
    outputs[pin].write_raw(raw);
}

pub fn set_output_invert(pin: u6, invert: bool) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    shared.guarded_modify(microzig.interrupt, &outputs[pin], .{ .FUNC_OUT_INV_SEL = @intFromBool(invert) });
}

pub fn set_input_signal(signal: u8, pin: u6, invert: bool) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    write_input(signal, pin, invert);
}

pub fn set_input_constant(signal: u8, level: u1) void {
    @import("../primary_guard.zig").require_primary();
    write_input(signal, if (is_p4) 0x3e + @as(u8, level) else if (level == 0) 0xc0 else 0x80, false);
}

/// Whether `signal` still has its reset routing, which no connect function
/// writes: FUNC_IN_SEL 0xc0 with SIG_IN_SEL 0, so the signal bypasses the
/// GPIO matrix and takes its IO MUX pad, if it has one (IDF v6.1.1
/// soc/esp32s31/register/soc/gpio_reg.h, GPIO_FUNCn_IN_SEL default 192 for
/// the UART RXD inputs).
pub fn input_has_reset_routing(signal: u8) bool {
    @import("../primary_guard.zig").require_primary();
    // P4 gpio_reg.h FUNC10/13_IN_SEL defaults to 62, SIG_IN_SEL to 0.
    return input_register(signal).raw == (if (is_p4) @as(u32, 0x3e) else @as(u32, 0xc0));
}

/// Whether GPIO59 feeds UART0 RXD through the IO MUX: function 0, its reset
/// function, with the input enabled (IDF v6.1.1
/// soc/esp32s31/include/soc/uart_pins.h U0RXD_GPIO_NUM, U0RXD_MUX_FUNC).
pub fn uart0_rxd_on_iomux() bool {
    @import("../primary_guard.zig").require_primary();
    const pad = pads[if (is_p4) 38 else 59].read();
    return pad.MCU_SEL == 0 and pad.FUN_IE != 0;
}

fn write_input(signal: u8, selector: u8, invert: bool) void {
    input_register(signal).write(.{
        .FUNC_IN_SEL = @intCast(selector),
        .FUNC_IN_INV_SEL = @intFromBool(invert),
        .SIG_IN_SEL = 1,
    });
}

fn pin_bit(pin: u6) u32 {
    return @as(u32, 1) << @as(u5, @truncate(pin));
}

pub fn set_output_enabled(pin: u6, enable: bool) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    if (pin < 32) {
        if (enable) GPIO.ENABLE_W1TS.write_raw(pin_bit(pin)) else GPIO.ENABLE_W1TC.write_raw(pin_bit(pin));
    } else {
        if (enable) GPIO.ENABLE1_W1TS.write_raw(pin_bit(pin)) else GPIO.ENABLE1_W1TC.write_raw(pin_bit(pin));
    }
}

pub fn put(pin: u6, level: u1) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    if (pin < 32) {
        if (level != 0) GPIO.OUT_W1TS.write_raw(pin_bit(pin)) else GPIO.OUT_W1TC.write_raw(pin_bit(pin));
    } else {
        if (level != 0) GPIO.OUT1_W1TS.write_raw(pin_bit(pin)) else GPIO.OUT1_W1TC.write_raw(pin_bit(pin));
    }
}

pub fn read(pin: u6) u1 {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    const bank = if (pin < 32) GPIO.IN.raw else GPIO.IN1.raw;
    return @intFromBool(bank & pin_bit(pin) != 0);
}

pub fn set_interrupt_type(pin: u6, event: u3) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    shared.guarded_modify(microzig.interrupt, &pins[pin], .{ .INT_TYPE = event });
}

pub fn set_interrupt_enabled(pin: u6, enable: bool) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    // IDF esp_hal_gpio/esp32s31/include/hal/gpio_ll.h uses GPIO_INTR0.
    shared.guarded_modify(microzig.interrupt, &pins[pin], .{ .INT_ENA = @as(u5, @intFromBool(enable)) });
}

pub fn interrupt_status(pin: u6) bool {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    const status = if (pin < 32) GPIO.STATUS.raw else GPIO.STATUS1.raw;
    return status & pin_bit(pin) != 0;
}

pub fn clear_interrupt(pin: u6) void {
    @import("../primary_guard.zig").require_primary();
    require_pin(pin);
    if (pin < 32) GPIO.STATUS_W1TC.write_raw(pin_bit(pin)) else GPIO.STATUS1_W1TC.write_raw(pin_bit(pin));
}
