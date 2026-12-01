const microzig = @import("microzig");

pub const ble = if (microzig.options.hal.ble) @import("hal/radio/ble.zig") else struct {};

pub const clocks = @import("hal/clocks.zig");
pub const compatibility = @import("hal/compatibility.zig");
pub const gpio = @import("hal/gpio.zig");
pub const gpiote = @import("hal/gpiote.zig");
pub const i2c = @import("hal/i2c.zig");
const ieee802154_impl = @import("hal/radio/ieee802154.zig");
pub const ieee802154 = if (microzig.options.hal.ble) struct {
    pub const CcaMode = @compileError("hal.ieee802154.CcaMode is unavailable with hal.ble");
    pub const Config = @compileError("hal.ieee802154.Config is unavailable with hal.ble");
    pub const Error = @compileError("hal.ieee802154.Error is unavailable with hal.ble");
    pub const ed_level = @compileError("hal.ieee802154.ed_level is unavailable with hal.ble");
    pub const Radio = ieee802154_impl.Radio;
    pub const radio_interrupt = ieee802154_impl.radio_interrupt;
    pub const timer_interrupt = ieee802154_impl.timer_interrupt;
} else if (microzig.options.hal.ieee802154 and compatibility.chip == .nrf52840)
    ieee802154_impl
else
    struct {};
pub const i2cdma = @import("hal/i2cdma.zig");
pub const nvmc = @import("hal/nvmc.zig");
pub const pdm = @import("hal/pdm.zig");
pub const power = @import("hal/power.zig");
pub const ppi = @import("hal/ppi.zig");
pub const pwm = @import("hal/pwm.zig");
pub const qspi = @import("hal/qspi.zig");
pub const rng = @import("hal/rng.zig");
pub const rtc = @import("hal/rtc.zig");
pub const saadc = @import("hal/saadc.zig");
pub const spim = @import("hal/spim.zig");
pub const temp = @import("hal/temp.zig");
const time_impl = @import("hal/time.zig");
pub const time = if (microzig.options.hal.ble) struct {
    pub const get_time_since_boot = time_impl.get_time_since_boot;
    pub const sleep_ms = time_impl.sleep_ms;
    pub const sleep_us = time_impl.sleep_us;
} else time_impl;
pub const timer = @import("hal/timer.zig");
pub const uart = @import("hal/uart.zig");
pub const usbd = @import("hal/usbd.zig");
pub const wdt = @import("hal/wdt.zig");
pub const drivers = @import("hal/drivers.zig");
// TODO: interrupts, wifi, nfc, bt, zigbee

const nrf_sdc = if (microzig.options.hal.ble) @import("nrf_sdc") else struct {};

pub const HAL_Options = struct {
    /// Reserve the nRF52840 RADIO and TIMER3 interrupt vectors for the radio driver.
    ieee802154: bool = false,
    /// Enable BLE on a target derived with `with_ble`.
    /// The application must never set an interrupt line to priority 0.
    ble: bool = false,
};

pub const default_interrupts: microzig.cpu.InterruptOptions = interrupts: {
    var handlers: microzig.cpu.InterruptOptions = .{};
    @field(handlers, @tagName(time_impl.rtc_interrupt_line)) = .{ .c = time_impl.rtc_interrupt };
    if (microzig.options.hal.ble) {
        if (microzig.options.hal.ieee802154) @compileError("hal.ieee802154 is unavailable with hal.ble");
        handlers.RADIO = .{ .c = nrf_sdc.MPSL_IRQ_RADIO_Handler };
        handlers.RTC0 = .{ .c = nrf_sdc.MPSL_IRQ_RTC0_Handler };
        handlers.TIMER0 = .{ .c = nrf_sdc.MPSL_IRQ_TIMER0_Handler };
        handlers.CLOCK_POWER = .{ .c = nrf_sdc.MPSL_IRQ_CLOCK_Handler };
        handlers.EGU5_SWI5 = .{ .c = ble.swi5_interrupt };
        handlers.RNG = .{ .c = ble.rng_interrupt };
        handlers.ECB = .{ .c = ble.ecb_interrupt };
    } else if (microzig.options.hal.ieee802154) {
        if (compatibility.chip != .nrf52840) compatibility.unsupported_chip("IEEE 802.15.4");
        handlers.RADIO = .{ .c = ieee802154.radio_interrupt };
        handlers.TIMER3 = .{ .c = ieee802154.timer_interrupt };
    }
    break :interrupts handlers;
};

pub fn init() void {
    if (!microzig.options.hal.ble) time_impl.init();
}

test "hal tests" {
    _ = @import("usb_tests.zig");
    _ = clocks;
    _ = gpio;
    _ = i2c;
    _ = i2cdma;
    _ = ppi;
    _ = spim;
    _ = time;
    _ = uart;
    _ = usbd;

    _ = drivers;
}

comptime {
    if (microzig.options.hal.ble) {
        if (@import("builtin").is_test) {
            _ = ble;
            _ = ppi;
        } else {
            microzig.cpu.memory.export_symbols();
        }
    }
}
