//! The routine of examples/shared/servo_pulse.zig drives the PWM of this port and that of the SAMD21.
const std = @import("std");
const mz = @import("microzig");
const servo_pulse = @import("servo_pulse");
const clocks = mz.hal.clocks;
const timer = @import("timer.zig");

const Servo = timer.Timer(.TIMER0, .{ null, .{ .pin = .{ .port = .a, .index = 0 } }, null });

test "a servo pulse becomes the buffered duty" {
    mz.model = .{};
    var servo: Servo = .{ .mode = .pwm, .period_ticks = 400_000 };
    const rate: Servo.PwmRate = .{ .counter = .{ .source_hz = 20_000_000, .divisor = 1 }, .period_ticks = 400_000 };
    try servo_pulse.set(Servo, 1, rate, 1_500, .{&servo}, .{clocks.cpu_deadline(100)});
    const buffer = @intFromPtr(&mz.chip.peripherals.TIMER0.CC[1].OCB);
    const last = mz.model.trace[mz.model.len - 1];
    try std.testing.expectEqual(.write, last.kind);
    try std.testing.expectEqual(buffer, last.address);
    try std.testing.expectEqual(30_000, last.value);
}
