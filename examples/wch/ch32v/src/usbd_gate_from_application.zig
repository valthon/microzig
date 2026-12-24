//! Build fixture: an image that runs USBD defines its own USB_LP_CAN1_RX0 handler, sets
//! `usbd_vector_from_application` and calls `irq_share.dispatch()` from that handler, so the
//! EP0 gate service still runs on vector 36. The poll loop reads the late-gate count, as a
//! probe build records it. The handler is on the USBD path, so it is placed in the group
//! through `.ch32v_usbd_path`.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const device = @import("usbd_gate_device.zig");

pub const ch32v_usbd = true;
pub const std_options = microzig.std_options(.{});

pub const microzig_options: microzig.Options = .{
    .hal = .{ .timebase = .systick, .usbd_vector_from_application = true },
    .overwrite_hal_interrupts = true,
    .interrupts = .{ .USB_LP_CAN1_RX0 = usb_lp_handler },
};

comptime {
    _ = microzig.export_startup();
}

/// The requests the handler took.
var requests: u32 = 0;

fn usb_lp_handler() linksection(".ch32v_usbd_path") callconv(microzig.cpu.riscv_calling_convention) void {
    requests +%= 1;
    hal.irq_share.dispatch();
}

pub fn main() void {
    device.start();
    while (true) {
        device.poll();
        std.mem.doNotOptimizeAway(hal.usb.late_gate_count());
    }
}
