const mz = @import("microzig");
const hal = mz.hal;
const Pin = hal.gpio.Pin;

// Seeed XIAO MG24 schematic v1.1, sheets 4–6.
pub const options: hal.BoardOptions = .{
    .low_frequency = .lfxo,
    .supply = .external_dvdd,
    .hfxo_hz = 39_000_000,
    .hfxo_tuning = 95,
    // 12.4 pF for the 12.5 pF crystal, which has no external capacitors
    // (DS Table 4.26: 5.2 pF to 26.2 pF per pin, in series across the crystal).
    .lfxo_tuning = 74,
    .lfxo_gain = 2,
};

pub const pins = [_]Pin{
    .{ .port = .c, .index = 0 }, .{ .port = .c, .index = 1 }, .{ .port = .c, .index = 2 },
    .{ .port = .c, .index = 3 }, .{ .port = .c, .index = 4 }, .{ .port = .c, .index = 5 },
    .{ .port = .c, .index = 6 }, .{ .port = .c, .index = 7 }, .{ .port = .a, .index = 3 },
    .{ .port = .a, .index = 4 }, .{ .port = .a, .index = 5 }, .{ .port = .a, .index = 9 },
    .{ .port = .a, .index = 8 }, .{ .port = .b, .index = 2 }, .{ .port = .b, .index = 3 },
    .{ .port = .b, .index = 0 }, .{ .port = .b, .index = 1 }, .{ .port = .a, .index = 0 },
    .{ .port = .d, .index = 2 },
};
pub const i2c_instance: hal.i2c.Instance = .i2c0;
pub const i2c_sda = pins[4];
pub const i2c_scl = pins[5];
pub const user_led: Pin = .{ .port = .a, .index = 7 };
const console_tx = pins[12];
const console_rx = pins[11];
pub const usb_serial = hal.uart.Uart(console_tx, console_rx, 115_200);
pub const console_claim: hal.ownership.Claim = .{
    .owner = "board USB serial console",
    .resources = hal.uart.resources(.usart0, console_tx, console_rx),
};
pub const antenna_power: Pin = .{ .port = .b, .index = 5 };
pub const antenna_select: Pin = .{ .port = .b, .index = 4 };
pub const radio_claim: hal.ownership.Claim = .{
    .owner = "board radio antenna switch",
    .resources = &.{ .{ .pin = antenna_power }, .{ .pin = antenna_select } },
};
pub const battery_enable: Pin = .{ .port = .d, .index = 3 };
pub const battery_read: Pin = .{ .port = .d, .index = 4 };
pub const flash_cs: Pin = .{ .port = .a, .index = 6 };

pub const battery_claim: hal.ownership.Claim = .{
    .owner = "battery divider",
    .resources = hal.adc.resources(.IADC0, battery_read) ++ &[_]hal.ownership.Resource{.{ .pin = battery_enable }},
};
pub const Battery_ADC = hal.adc.AdcWithGain(battery_read, .half);

/// Pass an initialized converter. The divider is off between readings.
pub fn battery_mv(adc: *Battery_ADC) hal.adc.Error!u16 {
    if (hal.options.time_base != .timer1) @compileError("battery_mv requires the TIMER1 time base");
    battery_enable.output(true);
    defer battery_enable.put(false);
    // TPS22916C switching characteristics: 3 ms typical at 1.8 V.
    hal.time.sleep_us(10_000);
    return @import("battery.zig").millivolts(try adc.sample_pin(hal.clocks.cpu_deadline(200)));
}

// SCH sheet 7, U8. DS Table 6.7 routes EUSART0 on ports A and B.
pub const flash_sck = pins[17];
pub const flash_mosi = pins[15];
pub const flash_miso = pins[16];
pub const flash_claim: hal.ownership.Claim = .{
    .owner = "on-board SPI NOR",
    .resources = hal.spi.resources(.eusart0, flash_sck, flash_mosi, flash_miso) ++ hal.spi.selection_resources(flash_cs),
};
pub const FlashBus = hal.spi.Host(.eusart0, flash_sck, flash_mosi, flash_miso);
pub const FlashDevice = FlashBus.Device(flash_cs);
/// Set normal slew to 6 on ports A and B before use (a port-wide choice).
/// See the peripheral design for the mode 0 timing budget at 19.5 MHz.
pub const flash_config: hal.spi.Config = .{ .max_hz = 20_000_000 };

/// Keep the adapter, device and bus stationary while using the returned flash.
pub fn open_flash(adapter: *FlashDevice.Adapter) mz.drivers.storage.SPI_NOR.InitError!mz.drivers.storage.SPI_NOR {
    return .init(adapter.datagram_device(), hal.drivers.clock_device());
}

/// Put unused board loads and pins in their low-current states.
/// Seeed XIAO MG24 schematic v1.1, sheets 3–7.
pub fn quiet_pins() void {
    if (comptime !hal.ownership.pin_claimed(hal.claims, flash_cs)) flash_cs.output(true);
    inline for (.{ flash_miso, console_tx, console_rx, user_led, Pin{ .port = .c, .index = 8 } }) |pin| {
        if (comptime !hal.ownership.pin_claimed(hal.claims, pin)) pin.disable();
    }
    inline for (.{ flash_sck, flash_mosi, antenna_power, battery_enable, Pin{ .port = .d, .index = 5 } }) |pin| {
        if (comptime !hal.ownership.pin_claimed(hal.claims, pin)) pin.output(false);
    }
}
