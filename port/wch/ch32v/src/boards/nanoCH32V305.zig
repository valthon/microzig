// nanoCH32V305
// https://github.com/wuxx/nanoCH32V305
// CH32V305RBT6
pub const chip = @import("chip");
pub const microzig = @import("microzig");
const ch32v = microzig.hal;

/// Clock configuration for this board
pub const clock_preset: ch32v.clocks.Preset = .{
    .source = .hsi,
    .target_frequency = 48_000_000,
};

/// CPU frequency is derived from clock config
pub const cpu_frequency = clock_preset.target_frequency;

pub const pin_config = ch32v.pins.GlobalConfiguration{
    .GPIOA = .{
        .PIN3 = .{
            .name = "led",
            .mode = .{ .output = .general_purpose_push_pull },
        },
    },
};

/// Board-specific init: bring up the resolved clock preset and time base if startup has not.
pub fn init() void {
    ch32v.clocks.ensure_ready() catch |err| @panic(@errorName(err));
}
