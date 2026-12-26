//! Compile-error fixture: an image that runs USBD defines its own USB_LP_CAN1_RX0 handler
//! with `overwrite_hal_interrupts` and without `usbd_vector_from_application`, which would
//! replace the dispatcher that runs the EP0 gate service.
const microzig = @import("microzig");

pub const ch32v_usbd = true;
pub const std_options = microzig.std_options(.{});

pub const microzig_options: microzig.Options = .{
    .hal = .{ .timebase = .systick },
    .overwrite_hal_interrupts = true,
    .interrupts = .{ .USB_LP_CAN1_RX0 = usb_lp_handler },
};

comptime {
    _ = microzig.export_startup();
}

fn usb_lp_handler() callconv(microzig.cpu.riscv_calling_convention) void {}

pub fn main() void {
    @import("usbd_gate_device.zig").run();
}
