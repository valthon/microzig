// Suzuduino Uno V1b
// https://github.com/verylowfreq/suzuduino-uno-v1
// CH32V203
pub const microzig = @import("microzig");
pub const chip = @import("chip");
const ch32v = microzig.hal;

pub const product_string = "Suzuduino Uno";

/// Default USB pins (USBFS — pins fixed by peripheral, setup kept for API uniformity)
pub const usb_setup: ch32v.usb.Setup = .{};

/// Clock configuration for this board
pub const clock_preset: ch32v.clocks.Preset = .{
    .source = .hsi,
    .target_frequency = 48_000_000,
};

/// CPU frequency is derived from clock config
pub const cpu_frequency = clock_preset.target_frequency;

/// Default UART: USART1 on PA9/PA10
pub const uart_setup: ch32v.usart.Setup = .{
    .instance = .USART1,
    .tx_pin = ch32v.gpio.Pin.init(0, 9), // PA9
    .rx_pin = ch32v.gpio.Pin.init(0, 10), // PA10
};

pub const pin_config = ch32v.pins.GlobalConfiguration{
    .GPIOA = .{
        .PIN5 = .{
            .name = "led",
            .mode = .{ .output = .general_purpose_push_pull },
        },
    },
};

/// Board-specific init: bring up the resolved clock preset and time base if startup has not,
/// then enable the USBFS clock.
pub fn init() void {
    ch32v.clocks.ensure_ready() catch |err| @panic(@errorName(err));
    ch32v.clocks.enable_usbfs_clock() catch |err| @panic(@errorName(err));
}
