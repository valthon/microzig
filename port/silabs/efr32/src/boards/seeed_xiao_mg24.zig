const hal = @import("microzig").hal;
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

/// Put unused board loads and pins in their low-current states.
/// Seeed XIAO MG24 schematic v1.1, sheets 3–6.
pub fn quiet_pins() void {
    inline for (.{ console_tx, console_rx, user_led, Pin{ .port = .c, .index = 8 } }) |pin| {
        if (comptime !hal.ownership.pin_claimed(hal.claims, pin)) pin.disable();
    }
    inline for (.{ antenna_power, battery_enable, Pin{ .port = .d, .index = 5 } }) |pin| {
        if (comptime !hal.ownership.pin_claimed(hal.claims, pin)) pin.output(false);
    }
}
