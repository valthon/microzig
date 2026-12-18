const m = @import("microzig");
pub const panic = m.panic;
comptime {
    _ = m.export_startup();
}
pub fn main() !void {
    const cfg = comptime blk: {
        break :blk m.hal.clocks.config.preset.output_to_gpio(.{}, m.hal.clock_config);
    };
    _ = try m.hal.low_power.sleep(.{ .system_timer = 100 }, .{ .clocks = cfg });
}
