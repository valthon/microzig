//! RM §9.3: USB_HP/CAN1_TX and USB_LP/CAN1_RX0 share PFIC vectors.
const microzig = @import("microzig");

pub const Service = *const fn () void;

// Set or clear the service pointer with the shared vectors masked. Polled USBD
// needs no service on these vectors.
pub var can1: ?Service = null;

pub fn dispatch() callconv(microzig.cpu.riscv_calling_convention) void {
    if (can1) |service| service();
}
