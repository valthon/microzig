// CH32Vx03C_MINI
// CH32V203
pub const microzig = @import("microzig");
pub const chip = @import("chip");
const ch32v = microzig.hal;

/// Clock configuration for this board
pub const clock_preset: ch32v.clocks.Preset = .{
    .source = .hsi,
    .target_frequency = 48_000_000,
};

/// CPU frequency is derived from clock config
pub const cpu_frequency = clock_preset.target_frequency;

/// Board-specific init: bring up the resolved clock preset and time base if startup has not.
pub fn init() void {
    ch32v.clocks.ensure_ready() catch |err| @panic(@errorName(err));
}
