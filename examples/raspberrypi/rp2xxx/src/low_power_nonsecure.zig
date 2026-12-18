const microzig = @import("microzig");

pub const microzig_options: microzig.Options = .{
    .hal = .{ .bootmeta = .{ .image_def_exe_security = .non_secure } },
};

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    _ = microzig.hal.low_power;
}
