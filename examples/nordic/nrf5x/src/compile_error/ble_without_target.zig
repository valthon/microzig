const microzig = @import("microzig");

pub const microzig_options: microzig.Options = .{ .hal = .{ .ble = true } };
pub const panic = microzig.panic;

comptime {
    microzig.export_startup();
}

pub fn main() void {}
