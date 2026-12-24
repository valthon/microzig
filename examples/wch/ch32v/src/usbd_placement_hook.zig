//! Build fixture for the USBD placement check ("Merged-stage code placement" in
//! docs/design/usb-device.md): the gate fixtures' CDC device with a `usbd_interrupt_hook`
//! that is an ordinary function in no named section. The check must fail the image and
//! name the hook.
const microzig = @import("microzig");
const device = @import("usbd_gate_device.zig");

pub const ch32v_usbd = true;
pub const std_options = microzig.std_options(.{});

pub const microzig_options: microzig.Options = .{
    .hal = .{ .usbd_interrupt_hook = usbd_placement_fixture_hook },
};

comptime {
    _ = microzig.export_startup();
}

var hook_runs: u32 = 0;

/// Outside the placed group: the dispatcher calls it on the USBD path.
noinline fn usbd_placement_fixture_hook() void {
    @as(*volatile u32, &hook_runs).* +%= 1;
}

pub fn main() void {
    device.run();
}
