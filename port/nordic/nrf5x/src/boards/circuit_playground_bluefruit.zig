//! Adafruit Circuit Playground Bluefruit.
//!
//! Pins and wiring from adafruit/Adafruit_nRF52_Arduino
//! variants/circuitplayground_nrf52840/variant.cpp and
//! adafruit/Adafruit-Circuit-Playground-Bluefruit-PCB, rev D Eagle schematic.
//! Native USBD, 32 MHz crystal, and no 32.768 kHz crystal.
const std = @import("std");
const microzig = @import("microzig");
const nrf = microzig.hal;
const gpio = nrf.gpio;
const uf2 = @import("adafruit_uf2.zig");

pub const reboot_to_bootloader = uf2.reboot_to_bootloader;
pub const reset = uf2.reset;
pub const arm_bootloader_fallback = uf2.arm_bootloader_fallback;
pub const feed_bootloader_fallback = uf2.feed_bootloader_fallback;
pub const breadcrumb = uf2.breadcrumb;
pub const breadcrumb_magic = uf2.breadcrumb_magic;
pub const mark = uf2.mark;

// Each signal pad has 1 MΩ to ground. A1–A6 and TX support capacitive touch.
// A0 drives the speaker amplifier. A0 and TX have no SAADC input.
pub const a0 = gpio.num(0, 26);
pub const a1 = gpio.num(0, 2);
pub const a2 = gpio.num(0, 29);
pub const a3 = gpio.num(0, 3);
pub const a4 = gpio.num(0, 4);
pub const a5 = gpio.num(0, 5);
pub const a6 = gpio.num(0, 30);
pub const uart_tx = gpio.num(0, 14);
pub const uart_rx = a6;
pub const scl = a4;
pub const sda = a5;

pub const led1 = gpio.num(1, 14);
pub const led_r = led1;
pub const led_active_state: u1 = 1;
pub const leds: []const gpio.Pin = &.{led1};

/// The buttons connect to 3.3 V when pressed. Use pull-downs.
pub const button_a = gpio.num(1, 2);
pub const button_b = gpio.num(1, 15);
/// The switch connects to ground at one end. Use a pull-up.
pub const slide_switch = gpio.num(1, 6);

/// Ten WS2812B pixels on the switched supply.
pub const neopixel_data = gpio.num(0, 13);
pub const neopixel_count = 10;

/// ALS-PT19 phototransistor sourced by the switched supply, with 10 kΩ to ground.
pub const light_pin = gpio.num(0, 28);
pub const light_input: nrf.saadc.Input = .AnalogInput4;
/// 10 kΩ 1% NTC on the supply side and 10 kΩ on the ground side.
pub const thermistor_pin = gpio.num(0, 31);
pub const thermistor_input: nrf.saadc.Input = .AnalogInput7;
/// Nominal values from adafruit/Adafruit_CircuitPlayground, Adafruit_Circuit_Playground.h.
pub const thermistor: microzig.drivers.sensor.BetaThermistor = .{
    .nominal_ohms = 10_000,
    .nominal_celsius = 25,
    .beta_kelvin = 3380,
    .series_ohms = 10_000,
    .side = .supply,
};

pub const mic_clk = gpio.num(0, 17);
pub const mic_data = gpio.num(0, 16);
/// SPK0415HM4H SELECT is grounded (schematic IC1). Its data is valid at
/// the rising edge (Knowles SPK0415HM4H-B rev E §5).
pub const mic_edge: nrf.pdm.Edge = .LeftRising;

/// PAM8301 audio input and active-high enable (/SD). The 100 kΩ pull-up
/// keeps the amplifier on unless firmware drives enable low.
pub const speaker_audio = a0;
pub const speaker_enable = gpio.num(1, 4);

// LIS3DH uses the always-on 3.3 V rail and a dedicated bus (schematic IC4).
pub const accel_scl = gpio.num(1, 12);
pub const accel_sda = gpio.num(1, 10);
pub const accel_int1 = gpio.num(1, 13);
pub const accel_address: nrf.i2c.Address = @fromBackingInt(0x19);

/// Gate of Q1. A pull-down defaults the NeoPixel, microphone, light sensor,
/// and thermistor supply to on.
pub const peripheral_power_gate = gpio.num(0, 6);

pub fn set_peripheral_power(enabled: bool) void {
    peripheral_power_gate.put(@intFromBool(!enabled));
    peripheral_power_gate.set_direction(.out);
}

pub const FlashPart = enum { gd25q16c, w25q16jv };
/// CircuitPython ports/nordic/boards/circuitplayground_bluefruit/mpconfigboard.mk
/// lists both parts. See GD25Q16C §7.22 and W25Q16JV §9.1 for their IDs.
pub const flash_jedec_ids = [2][3]u8{
    .{ 0xc8, 0x40, 0x15 },
    .{ 0xef, 0x40, 0x15 },
};

pub fn flash_part(id: [3]u8) ?FlashPart {
    for (flash_jedec_ids, 0..) |candidate, i| {
        if (std.mem.eql(u8, &id, &candidate)) return @fromBackingInt(@intCast(i));
    }
    return null;
}

pub const flash_qspi_config: nrf.qspi.Config = .{
    .pins = .{
        .sck = gpio.num(0, 19),
        .csn = gpio.num(0, 15),
        .io0 = gpio.num(0, 21),
        .io1 = gpio.num(0, 23),
        .io2 = gpio.num(1, 0),
        .io3 = gpio.num(0, 22),
    },
    .capacity = 2 * 1024 * 1024,
    .sck_divider = 3, // 8 MHz
    // GD25Q16C §§7.9, 7.14 and W25Q16JV rev H §9.2, 6Bh and 32h.
    .read_opcode = .READ4O,
    .write_opcode = .PP4O,
    // GD25Q16C §§7.20, 8.7 and W25Q16JV §§9.3, 10.6. Worst case:
    // 20 µs tRES1, 3 ms per page, 400 ms per sector, 25 s for chip erase.
    .deep_power_down_release_us = 20,
    .transaction_timeout_us = 10_000,
    .flash_timeout_us = 26_000_000,
};

/// Both parts support 50h then 01h with two status bytes (GD25Q16C
/// §§7.3–7.5 and W25Q16JV rev H §9.2, figures 6 and 9c).
/// Verify the JEDEC ID before calling.
pub const enable_flash_quad = uf2.enable_flash_quad;

pub fn init() void {
    led1.put(0);
    led1.set_direction(.out);
}
