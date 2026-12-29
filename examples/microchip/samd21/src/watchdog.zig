//! Blinks and feeds the watchdog. Hold button A to stop the feeding: the watchdog resets the chip after three to
//! five seconds, and the LED blinks fast from then on, until another kind of reset.
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{};
comptime {
    _ = microzig.export_startup();
}

const clock: hal.watchdog.Clock = .{ .generator = .GCLK5, .divider = 32 };

pub fn main() !void {
    board.red_led.set_direction(.out);
    board.button_a.set_direction(.in);
    try board.button_a.set_pull(.down);

    const half_period_ms: u32 = if (hal.reset.cause() == .watchdog) 50 else 500;
    try hal.watchdog.start(.{ .clock = clock, .period = .at_least(2_000_000, clock) });
    while (true) {
        board.red_led.toggle();
        hal.time.sleep_ms(half_period_ms);
        if (board.button_a.read() == 0) hal.watchdog.feed();
    }
}
