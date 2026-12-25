//! TIMER3 as a stopwatch. It runs from HFXO, which must be on, and resolves more
//! than `hal.time`, which counts a 32.768 kHz clock.
const hal = @import("microzig").hal;

pub const ticks_per_us = 16;
const timer: hal.timer.Timer = .timer3;

pub fn start() !void {
    timer.quiesce();
    try timer.apply(.{ .mode = .timer, .width = .bits32, .prescaler = 0 });
    timer.start();
}

/// The count wraps after 268 s, so only differences are meaningful. For the
/// foreground; an interrupt uses `now_in_interrupt`.
pub fn now() u32 {
    return timer.capture(0);
}

/// Like `now`, with a capture register of its own.
pub fn now_in_interrupt() u32 {
    return timer.capture(1);
}

pub fn stop() void {
    timer.stop();
    timer.shutdown();
}
