const m = @import("microzig");
pub const panic = m.panic;
comptime {
    _ = m.export_startup();
}
pub fn main() !void {
    _ = try m.hal.low_power.dormant(.{ .rtc_alarm = null }, .xosc, .{});
}
