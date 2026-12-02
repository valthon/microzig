//! Minimal MicroZig options for testing the public RTOS duration conversions.
pub const rtos_test_tick_hz = @import("test-clock-options").tick_hz;

const TickFrequency = enum(u32) { _ };
pub const options = .{ .hal = .{ .rtos = .{
    .tick_freq = @as(TickFrequency, @fromBackingInt(@intCast(rtos_test_tick_hz))),
} } };
