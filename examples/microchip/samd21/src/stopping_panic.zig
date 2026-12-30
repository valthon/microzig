//! A panic does not stop a PWM: the hardware goes on with the last duty until a reset. This handler ends the pulses
//! first, for an image that moves something.
const std = @import("std");

/// The `panic` of the image's root file. `stop` is that of its `hal.pwm.Pwm`, and `next` ends the panic.
pub fn Panic(comptime stop: anytype, comptime next: fn ([]const u8, ?usize) noreturn) type {
    return std.debug.FullPanic(struct {
        fn call(message: []const u8, first_trace_address: ?usize) noreturn {
            // The pads are at their idle level also after a time-out.
            stop() catch {};
            next(message, first_trace_address);
        }
    }.call);
}
