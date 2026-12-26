//! A rainbow that turns around the ten NeoPixels of the Circuit Playground Express.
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

const Pixels = hal.ws2812.Ws2812(.{ .sercom = 5, .data = board.neopixels, .led_count = 10 });

/// Full brightness is 255.
const brightness = 24;
const hues = 3 * brightness;

fn rainbow(hue: usize) Color {
    const part: u8 = @intCast(hue % brightness);
    return switch (hue / brightness % 3) {
        0 => .{ .r = brightness - part, .g = part, .b = 0 },
        1 => .{ .r = 0, .g = brightness - part, .b = part },
        else => .{ .r = part, .g = 0, .b = brightness - part },
    };
}

pub fn main() !void {
    try Pixels.init();
    var turn: usize = 0;
    while (true) : (turn = (turn + 1) % hues) {
        var colors: [10]Color = undefined;
        for (&colors, 0..) |*color, i| color.* = rainbow(turn + i * hues / colors.len);
        try Pixels.write(&colors);
        hal.time.sleep_ms(30);
    }
}
