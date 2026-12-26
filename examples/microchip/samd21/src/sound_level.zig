//! Shows how loud it is at the microphone of the Circuit Playground Express, on its ten NeoPixels.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const Color = hal.ws2812.Color;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .DMAC = .{ .c = hal.dmac.interrupt } },
};
comptime {
    _ = microzig.export_startup();
}

const Microphone = hal.pdm_microphone.Microphone(.{ .generator = .GCLK3 });
const Pixels = hal.ws2812.Ws2812(.{ .sercom = 5, .data = board.neopixels, .led_count = led_count });
const led_count = 10;

const quiet: Color = .{ .r = 0, .g = 12, .b = 0 };
const medium: Color = .{ .r = 10, .g = 6, .b = 0 };
const loud: Color = .{ .r = 16, .g = 0, .b = 0 };
const off: Color = .{ .r = 0, .g = 0, .b = 0 };

/// One LED for each 6 dB, a factor of 4 in the average of the squares. The first one comes on at 60 dB below
/// full scale.
fn level_of(samples: []const i16) usize {
    var energy: u64 = 0;
    for (samples) |sample| energy += @intCast(@as(i32, sample) * sample);
    const mean_square: u32 = @intCast(energy / samples.len);
    return @min(led_count, (std.math.log2_int(u32, mean_square | 1) -| 8) / 2);
}

pub fn main() !void {
    try Pixels.init();
    try Microphone.init();
    try Microphone.start();

    var samples: [Microphone.frames]i16 = undefined;
    // Until the constant offset of the microphone has faded.
    for (0..5) |_| _ = try Microphone.read(&samples, 500_000);

    var level: usize = 0;
    var reads: usize = 0;
    while (true) : (reads += 1) {
        _ = try Microphone.read(&samples, 500_000);
        // Up at once, and down one LED every 60 ms.
        const now = level_of(&samples);
        if (now > level) level = now else if (now < level and reads % 4 == 0) level -= 1;

        var colors: [led_count]Color = @splat(off);
        for (colors[0..level], 0..) |*color, i| {
            color.* = if (i < 5) quiet else if (i < 8) medium else loud;
        }
        try Pixels.write(&colors);
    }
}
