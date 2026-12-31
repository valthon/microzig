//! Adafruit Circuit Playground Express, https://www.adafruit.com/product/3333.
//!
//! Pins from Adafruit's ArduinoCore-samd (variants/circuitplay/variant.cpp) and CircuitPython
//! (ports/atmel-samd/boards/circuitplayground_express/pins.c). "D" and "A" are the Arduino names.
//! The board ships with Adafruit's uf2-samdx1 bootloader, whose memory layout build.zig follows.
//! Data sheet citations are to DS40001882L.
const microzig = @import("microzig");
const hal = microzig.hal;
const Pin = hal.gpio.Pin;

/// There is no crystal: buttons and accelerometer use the oscillator pins (DS Table 7-3).
pub const clock: hal.clocks.Config = .{ .source = .dfll48m_usb };

/// The least supply of the chip while the board has enough at its input, for `hal.brown_out`.
///
/// The regulator is an AP2112K-3.3 (Diodes DS39724 Rev. 2-2, table "AP2112-3.3 Electrical Characteristics"). It holds
/// 3.251 V to 3.350 V, and may lose about 20 mV with its full load, 20 mV over the temperature and 6 mV with its input.
/// Its input has to be 0.4 V above that, which a battery has no longer when it is nearly empty, and its full load is
/// 0.6 A, which all NeoPixels at full white can take.
pub const least_supply_mv = 3200;

fn pa(number: u5) Pin {
    return .{ .port = .a, .number = number };
}

fn pb(number: u5) Pin {
    return .{ .port = .b, .number = number };
}

/// D13, lit when high.
pub const red_led = pa(17);
/// D8, a chain of ten.
pub const neopixels = pb(23);

/// D4. High when pressed. Needs the pull-down.
pub const button_a = pa(28);
/// D5, as `button_a`.
pub const button_b = pa(14);
/// D7. High in the "+" position, low in the "-" position. Needs the pull-up.
pub const slide_switch = pa(15);

// Edge pads.
/// D12 and the DAC output. Also the input of the speaker amplifier.
pub const a0 = pa(2);
/// D6.
pub const a1 = pa(5);
/// D9.
pub const a2 = pa(6);
/// D10. The chip drives it low during its internal start-up on revisions A to D
/// (errata DS80000760M 1.13.2).
pub const a3 = pa(7);
/// D3.
pub const a4 = pb(3);
/// D2.
pub const a5 = pb(2);
/// D0.
pub const a6 = pb(9);
/// D1.
pub const a7 = pb(8);

// The buses Adafruit assigns to the pads.
pub const i2c_scl = a4;
pub const i2c_sda = a5;
pub const uart_rx = a6;
pub const uart_tx = a7;
pub const spi_sck = a1;
pub const spi_miso = a2;
pub const spi_mosi = a3;

pub const speaker = a0;
/// D11, the amplifier's shutdown input: high turns the speaker on, low turns it off.
///
/// PA30 is also SWCLK. Reset connects it to the debug port with a pull-up (DS 13.5.1, 13.6.2), so
/// the amplifier can be on until the image drives the pin low. Taking the pin for GPIO disables
/// hot-plugging of a debug probe until a power-on or external reset (DS 13.5.1).
pub const speaker_enable = pa(30);

/// A8.
pub const light_sensor = pa(11);
/// A9.
pub const thermistor = pa(9);

/// D25.
pub const ir_tx = pa(23);
/// D26.
pub const ir_rx = pa(12);
/// A10.
pub const ir_proximity = pa(4);

/// D34.
pub const microphone_clock = pa(10);
/// D35.
pub const microphone_data = pa(8);

// LIS3DH on its own I2C bus: D27 to D29.
pub const accelerometer_interrupt = pa(13);
pub const accelerometer_sda = pa(0);
pub const accelerometer_scl = pa(1);

// SPI flash: D30 to D33.
pub const flash_miso = pa(16);
pub const flash_sck = pa(21);
pub const flash_mosi = pa(20);
pub const flash_cs = pb(22);

pub const usb_dm = pa(24);
pub const usb_dp = pa(25);

// uf2-samdx1 inc/uf2.h DBL_TAP_PTR and DBL_TAP_MAGIC.
const reset_flag_address = 0x2000_7ffc;
const stay_in_bootloader = 0xf016_69ef;

comptime {
    // An image that derives its own memory map must still leave the bootloader, its flag and the RTC's record alone.
    for (microzig.config.memory_regions) |region| switch (region.tag) {
        .flash => if (region.offset < 0x2000)
            @compileError("flash below 0x2000 belongs to the UF2 bootloader"),
        .ram => if (region.offset + region.length > 0x2000_7fb8)
            @compileError("the last 72 bytes of RAM belong to the RTC's record and the UF2 bootloader"),
        .none => {},
    };
}

/// Resets into the bootloader's USB drive, as a double press of the reset button does.
pub fn reset_to_bootloader() noreturn {
    const reset_flag: *volatile u32 = @ptrFromInt(reset_flag_address);
    reset_flag.* = stay_in_bootloader;
    hal.reset.request();
}
