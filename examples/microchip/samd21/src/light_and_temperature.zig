//! Shows on the ten NeoPixels of the Circuit Playground Express how light it is, on the first five. One
//! of the other five shows the temperature: the middle one is that of the start, and the next one is half a
//! degree warmer. Breath warms the thermometer. A finger can cool it, since the board is warmer than the room.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const adc = hal.adc;
const Color = hal.ws2812.Color;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .DMAC = .{ .c = hal.dmac.interrupt } },
};
comptime {
    _ = microzig.export_startup();
}

const Pixels = hal.ws2812.Ws2812(.{ .sercom = 5, .data = board.neopixels, .led_count = 10 });

/// The board's thermistor, between the supply and the pin, with a resistor to ground. The values are
/// THERMISTORNOMINAL, BCOEFFICIENT and SERIESRESISTOR in Adafruit_Circuit_Playground.h of Adafruit's
/// library Adafruit_CircuitPlayground.
const thermistor: microzig.drivers.sensor.BetaThermistor = .{
    .nominal_ohms = 10_000,
    .nominal_celsius = 25,
    .beta_kelvin = 3380,
    .series_ohms = 10_000,
    .side = .supply,
};

// Dim, so that the light sensor sees little of them.
const light_color: Color = .{ .r = 5, .g = 5, .b = 2 };
const cool: Color = .{ .r = 0, .g = 0, .b = 8 };
const warm: Color = .{ .r = 6, .g = 4, .b = 0 };
const hot: Color = .{ .r = 10, .g = 0, .b = 0 };
const off: Color = .{ .r = 0, .g = 0, .b = 0 };

const temperature_colors = [5]Color{ cool, cool, warm, hot, hot };

/// The LED for a temperature, 0 to 4, for a change from the start in thousandths of a degree.
fn temperature_place(change: i32) usize {
    return @intCast(std.math.clamp(@divFloor(change + 250, 500) + 2, 0, 4));
}

/// One LED for each factor of 4 in the light. The first one comes on at 1/512 of full scale and the last one
/// at half: the sensor's output stays below the supply also in the brightest light.
fn light_level(count: u16) usize {
    return (std.math.log2_int(u16, count | 1) -| 1) / 2;
}

/// Null for a sensor that is broken or not connected.
fn read_temperature() adc.Error!?i32 {
    const reading = try adc.read(.from_pin(board.thermistor));
    const milli_celsius = thermistor.milli_celsius(reading.count, adc.full_scale) catch return null;
    // An input at the supply can read a little less, which gives a very high temperature.
    return if (milli_celsius >= -40_000 and milli_celsius <= 125_000) milli_celsius else null;
}

pub fn main() !void {
    try Pixels.init();
    try adc.init();

    var start: ?i32 = null;
    while (true) : (hal.time.sleep_ms(100)) {
        const light = try adc.read(.from_pin(board.light_sensor));
        const temperature = try read_temperature();
        if (start == null) start = temperature;

        var colors: [10]Color = @splat(off);
        @memset(colors[0..light_level(light.count)], light_color);
        if (temperature) |value| {
            const place = temperature_place(value - start.?);
            colors[5 + place] = temperature_colors[place];
        } else {
            // Without a temperature all five are red.
            @memset(colors[5..], hot);
        }
        try Pixels.write(&colors);
    }
}
