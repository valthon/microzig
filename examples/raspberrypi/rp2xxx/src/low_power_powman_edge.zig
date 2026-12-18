const microzig = @import("microzig");
const low_power = microzig.hal.low_power;

comptime {
    _ = microzig.export_startup();
}

pub fn main() !void {
    try low_power.power_down(.{}, .{ .gpio = &[_]low_power.PowerWakePin{.{
        .pin = microzig.hal.gpio.num(0),
        .events = .{ .rise = 1 },
    }} }, .{});
}
