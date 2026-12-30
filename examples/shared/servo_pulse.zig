//! The pulse of a servo, for any PWM driver with a `PwmRate` and a `set_duty(channel, ticks)` that counts from the next
//! period. The tests of the SAMD21 port and of the EFR32 port run it, so the two drivers stay alike.
const std = @import("std");

/// What servos expect.
pub const rate_hz = 50;

/// From 1,000 to 2,000 µs for most servos. `before` and `after` are the arguments that a driver takes around the two of
/// its `set_duty`: its instance and a deadline, or none.
pub fn set(
    comptime Pwm: type,
    comptime channel: u2,
    rate: Pwm.PwmRate,
    pulse_us: u16,
    before: anytype,
    after: anytype,
) !void {
    const ticks = @as(u64, rate.period_ticks) * pulse_us * rate_hz / std.time.us_per_s;
    try @call(.auto, Pwm.set_duty, before ++ .{ channel, @as(u32, @intCast(ticks)) } ++ after);
}
