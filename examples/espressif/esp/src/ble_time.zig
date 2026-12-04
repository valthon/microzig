//! Coherent timestamps for the ESP BLE bench and self-tests.
const std = @import("std");
const microzig = @import("microzig");

pub fn now_us() u64 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return microzig.hal.time.get_time_since_boot().to_us();
}

/// One extra microsecond covers the phase of the first truncated snapshot.
pub fn deadline_after_ms(ms: u64) u64 {
    const deadline = @as(u128, now_us()) + @as(u128, ms) * 1000 + 1;
    return @intCast(@min(deadline, std.math.maxInt(u64)));
}
