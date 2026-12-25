const mz = @import("microzig");

pub const microzig_options: mz.Options = .{ .hal = .{ .clock = .fsrco_20mhz } };
pub const main = @import("blinky.zig").main;

pub const panic = mz.panic;
pub const std_options = mz.std_options(.{});

comptime {
    mz.export_startup();
}
