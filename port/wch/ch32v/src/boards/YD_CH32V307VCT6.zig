const microzig = @import("microzig");
const hal = microzig.hal;

/// The board's foreground startup uses SysTick and leaves TIM2 available.
pub const clock_preset: hal.clocks.Preset = .{
    .source = .hse,
    .hse_mode = .crystal,
    .hse_frequency = 8_000_000,
    .target_frequency = 96_000_000,
};
pub const cpu_frequency = clock_preset.target_frequency;

pub const uart_setup: hal.usart.Setup = .{
    .instance = .USART1,
    .tx_pin = hal.gpio.Pin.init(0, 9),
    .rx_pin = hal.gpio.Pin.init(0, 10),
};

pub const link_led = hal.gpio.Pin.init(2, 0);
pub const activity_led = hal.gpio.Pin.init(2, 1);

pub fn init() hal.time.PolledClock {
    hal.clocks.ensure_ready() catch |err| @panic(@errorName(err));
    link_led.enable_clock();
    // Initialize the output latches high before configuring the active-low LEDs.
    link_led.put(1);
    activity_led.put(1);
    link_led.set_output_mode(.general_purpose_push_pull, .max_2MHz);
    activity_led.set_output_mode(.general_purpose_push_pull, .max_2MHz);
    return hal.time.PolledClock.init() catch |err| @panic(@errorName(err));
}
