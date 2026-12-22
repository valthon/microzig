//! The board's ten NeoPixels on PWM1.
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;

pub const Color = microzig.drivers.led.Color;
pub const count = board.neopixel_count;
pub const off: [count]Color = @splat(.{ .r = 0, .g = 0, .b = 0 });

const Chain = hal.ws2812.Ws2812(.{ .instance = .pwm1, .part = .ws2812b, .max_leds = count });
var clock: hal.drivers.ClockDevice = .{};
/// Holds the DMA buffer.
var chain: Chain = undefined;

/// Switch the pixels' supply on and turn all of them off. HFXO must run.
pub fn open() !void {
    // Take the data pin first, which holds it low: a high level would feed the
    // pixels through their input while their supply is off.
    try chain.init(board.neopixel_data, clock.clock_device());
    board.set_peripheral_power(true);
    // The WS2812B datasheet gives no start-up time. The supply behind Q1 has 22 µF.
    hal.time.sleep_ms(10);
    try chain.write(&off);
    try chain.flush();
}

/// Returns while the colors are still being sent.
pub fn show(colors: *const [count]Color) !void {
    try chain.write(colors);
}

/// Turn the pixels off and release PWM1. The supply stays on, because the
/// microphone and the analog sensors share it.
pub fn close() !void {
    const dark = chain.write(&off);
    const released = chain.deinit();
    try dark; // The first error is the cause.
    try released;
}
