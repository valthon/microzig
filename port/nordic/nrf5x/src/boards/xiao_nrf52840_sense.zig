//! Seeed Studio XIAO nRF52840 Sense.
//!
//! Pins from Seeed's Arduino variant (Seeed-Studio/Adafruit_nRF52_Arduino,
//! variants/Seeed_XIAO_nRF52840_Sense/variant.cpp) and Zephyr's
//! boards/seeed/xiao_ble/xiao_ble_common.dtsi, which marks the LEDs active low.
//! USB is the chip's native USBD.
const microzig = @import("microzig");
const nrf = microzig.hal;
const gpio = nrf.gpio;
const uf2 = @import("adafruit_uf2.zig");

pub const led_active_state = 0;

pub const led1 = gpio.num(0, 26);
pub const led_r = led1;
pub const led2 = gpio.num(0, 30);
pub const led_g = led2;
pub const led3 = gpio.num(0, 6);
pub const led_b = led3;
pub const leds: []const gpio.Pin = &.{ led1, led2, led3 };

// D6 and D7 on the edge connector (Serial1 in Seeed's variant).
pub const uart_tx = gpio.num(1, 11);
pub const uart_rx = gpio.num(1, 12);

/// Puya P25Q16H, per Zephyr boards/seeed/xiao_ble/xiao_ble_common.dtsi.
/// The flash ID and density are specified in P25Q16H v2.1 §§10.35 and 2.
pub const flash_jedec_id = [3]u8{ 0x85, 0x60, 0x15 };
pub const flash_qspi_config: nrf.qspi.Config = .{
    // Zephyr boards/seeed/xiao_ble/xiao_ble-pinctrl.dtsi, qspi_default.
    .pins = .{
        .sck = gpio.num(0, 21),
        .csn = gpio.num(0, 25),
        .io0 = gpio.num(0, 20),
        .io1 = gpio.num(0, 24),
        .io2 = gpio.num(0, 22),
        .io3 = gpio.num(0, 23),
    },
    .capacity = 2 * 1024 * 1024,
    // P25Q16H v2.1 §10.15 (6Bh), §10.26 (32h) and §5.3 (AC characteristics).
    .sck_divider = 3, // 8 MHz
    .read_opcode = .READ4O,
    .write_opcode = .PP4O,
    // P25Q16H v2.1 §10.31 (ABh) and §5.3 (tRES1 max 8 µs).
    .deep_power_down_release_us = 8,
    // Allow margin above two 3 ms page programs and 20 ms erase (v2.1 §5.4).
    .transaction_timeout_us = 25_000,
    .flash_timeout_us = 50_000,
};

/// Enable quad I/O for this power cycle (P25Q16H v2.1 §§10.4–10.5 and §10.8).
pub const enable_flash_quad = uf2.enable_flash_quad;

// Seeed's Sense variant.cpp D15–D18 and variant.h Wire1 map. Zephyr's
// xiao_ble_nrf52840_sense.dts supplies the address and active-high enable.
pub const imu_power_enable = gpio.num(1, 8);
pub const imu_scl = gpio.num(0, 27);
pub const imu_sda = gpio.num(0, 7);
pub const imu_int1 = gpio.num(0, 11);
pub const imu_address: nrf.i2c.Address = @fromBackingInt(0x6a);
/// Measured with `imu_mount_check` (#211): the LSM6DS3TR-C sits rotated 180° about board z,
/// so board +x and +y are chip -x and -y.
pub const imu_mount = microzig.drivers.imu.Mount.nx_ny_z;

// Seeed's Sense variant.cpp D19–D21. The same Zephyr board DTS marks the
// microphone enable active high and specifies S0H1 for both power pins.
pub const mic_power_enable = gpio.num(1, 10);
pub const mic_clk = gpio.num(1, 0);
pub const mic_data = gpio.num(0, 16);
/// The PDM edge the microphone drives, as the EDGE value that puts it in the
/// left (mono) slot. Its L/R pin is tied to ground (Seeed schematic v1.2,
/// sheet 3, MIC1); in stereo capture its samples land in the rising-edge slot
/// (measured on this board with the sense self-test).
pub const mic_edge: nrf.pdm.Edge = .LeftRising;

pub const reboot_to_bootloader = uf2.reboot_to_bootloader;
pub const reset = uf2.reset;
pub const arm_bootloader_fallback = uf2.arm_bootloader_fallback;
pub const feed_bootloader_fallback = uf2.feed_bootloader_fallback;
pub const breadcrumb = uf2.breadcrumb;
pub const breadcrumb_magic = uf2.breadcrumb_magic;
pub const mark = uf2.mark;

pub fn init() void {
    for (leds) |led| {
        led.set_direction(.out);
        led.put(1);
    }
}
