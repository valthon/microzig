//! Compile-error fixture: starts USBD in a root that does not declare `ch32v_usbd`, so
//! the image would run USBD without the dispatcher on vector 36.
const microzig = @import("microzig");

pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .hal = .{ .timebase = .systick } };

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    @import("usbd_gate_device.zig").run();
}
