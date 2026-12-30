//! Turns a servo on pad A2 to one side and back. The servo needs a supply of its own, with the ground connected to the
//! board's. A new position counts from the next pulse, so no pulse is ever cut or doubled.
//!
//! Without pulses a servo goes limp. A panic ends them at once, a hang after three to five seconds, when the watchdog
//! resets the board.
const microzig = @import("microzig");
const stopping_panic = @import("stopping_panic.zig");
const hal = microzig.hal;
const board = microzig.board;

pub const panic = stopping_panic.Panic(Servo.stop, microzig.panic.call);
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{};
comptime {
    _ = microzig.export_startup();
}

const Servo = hal.pwm.Pwm(.tcc1, .{ .{ .pin = board.a2 }, null });
const rate = Servo.rate(50) catch @compileError("TCC1 cannot count 20 ms");

/// Many servos turn further, but some of them hit a stop then.
const left_us = 1_000;
const right_us = 2_000;
const step_us = 10;

const clock: hal.watchdog.Clock = .{ .generator = .GCLK5, .divider = 32 };

pub fn main() !void {
    try hal.watchdog.start(.{ .clock = clock, .period = .at_least(2_000_000, clock) });
    try Servo.start(rate, .{ rate.ticks_for_us(left_us), 0 });
    while (true) {
        var pulse_us: u32 = left_us;
        while (pulse_us < right_us) : (pulse_us += step_us) try turn(pulse_us);
        while (pulse_us > left_us) : (pulse_us -= step_us) try turn(pulse_us);
    }
}

/// For one period.
fn turn(pulse_us: u32) !void {
    try Servo.set_duty(0, rate.ticks_for_us(pulse_us));
    hal.time.sleep_ms(20);
    hal.watchdog.feed();
}
