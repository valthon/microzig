const m = @import("microzig");
pub const panic = m.panic;
comptime {
    _ = m.export_startup();
}
pub fn main() !void {
    const cfg = comptime blk: {
        var value = m.hal.clock_config;
        value.ref.?.integer_divisor = 2;
        break :blk value;
    };
    _ = try m.hal.low_power.sleep(.{ .system_timer = 100 }, .{ .clocks = cfg });
}
