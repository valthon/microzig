//! Uses the pads A1 to A7 of the Circuit Playground Express as touch keys. The first seven NeoPixels show which
//! are touched, A1 first.
//!
//! While button A is held, they show instead how far the highest pad reads above its lowest reading so far,
//! one LED for each power of two. That helps to choose the thresholds for a finger, a glove or a banana on a wire.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const TouchPad = microzig.drivers.input.TouchPad;
const Color = hal.ws2812.Color;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .DMAC = .{ .c = hal.dmac.interrupt } },
};
comptime {
    _ = microzig.export_startup();
}

const led_count = 10;
const Pixels = hal.ws2812.Ws2812(.{ .sercom = 5, .data = board.neopixels, .led_count = led_count });

const pads = [_]hal.ptc.Pad{
    .from_pin(board.a1),
    .from_pin(board.a2),
    .from_pin(board.a3),
    .from_pin(board.a4),
    .from_pin(board.a5),
    .from_pin(board.a6),
    .from_pin(board.a7),
};
const Touch = hal.ptc.Touch(.{ .pads = &pads, .generator = .GCLK3 });

/// CircuitPython takes a touch from 100 above the first reading on, which is 400 for the 16 samples of a reading
/// here. This asks for twice as much.
const thresholds: microzig.drivers.input.touch_pad.Config = .{ .press_threshold = 800, .release_threshold = 400 };

const off: Color = .{ .r = 0, .g = 0, .b = 0 };
const touched: Color = .{ .r = 0, .g = 10, .b = 4 };
const scale: Color = .{ .r = 8, .g = 5, .b = 0 };

/// The first LED comes on at 32, and the ninth at 8,192. The full scale is 16,368.
fn level_of(rise: u16) usize {
    return @min(led_count, std.math.log2_int(u16, rise | 1) -| 4);
}

pub fn main() !void {
    const button = board.button_a;
    button.set_direction(.in);
    button.set_input_enable(true);
    try button.set_pull(.down);

    try Pixels.init();
    try Touch.init();

    var keys: [pads.len]TouchPad = @splat(try .init(thresholds));
    var lowest: [pads.len]u16 = @splat(std.math.maxInt(u16));
    // `TouchPad` wants a steady rate.
    while (true) : (hal.time.sleep_ms(10)) {
        var colors: [led_count]Color = @splat(off);
        var rise: u16 = 0;
        inline for (pads, &keys, &lowest, colors[0..pads.len]) |pad, *key, *low, *color| {
            const reading = try Touch.measure(pad, .{});
            _ = key.update(reading);
            if (key.is_pressed()) color.* = touched;
            low.* = @min(low.*, reading);
            rise = @max(rise, reading - low.*);
        }
        if (button.read() == 1) {
            colors = @splat(off);
            @memset(colors[0..level_of(rise)], scale);
        }
        try Pixels.write(&colors);
    }
}
