//! Turn a color wheel around the ring of NeoPixels.
const microzig = @import("microzig");
const hal = microzig.hal;
const common = @import("circuit_playground");
const pixels = common.pixels;
const color_wheel = @import("color_wheel.zig");
const Console = @import("console.zig").Console;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

/// The three channels of a pixel add up to this, of 765 at full white.
const brightness = 24;
const frame_period_us = 20_000;
const report_period_us = 1_000_000;

pub fn main() void {
    var console = Console.init();
    run(&console) catch |err| console.fail("NeoPixels: {s}", .{@errorName(err)});
}

fn run(console: *Console) !noreturn {
    try pixels.open();
    var frame: u32 = 0;
    var next_frame: u64 = 0;
    var next_report: u64 = 0;
    while (true) {
        console.poll();
        const now = hal.time.get_time_since_boot().to_us();
        if (now >= next_frame) {
            next_frame = now + frame_period_us;
            try pixels.show(&wheel(@truncate(frame)));
            frame += 1;
        }
        // Never wait for the host here: the wheel would stop.
        if (now >= next_report and console.offer("pixels={d} brightness={d}/765 frames={d}", .{ pixels.count, brightness, frame }))
            next_report = now + report_period_us;
    }
}

fn wheel(turn: u8) [pixels.count]pixels.Color {
    var colors: [pixels.count]pixels.Color = undefined;
    for (&colors, 0..) |*pixel, i| {
        const c = color_wheel.color(turn +% @as(u8, @intCast(i * 256 / pixels.count)), brightness);
        pixel.* = .{ .r = c.r, .g = c.g, .b = c.b };
    }
    return colors;
}
