//! The USB device that the USBD gate's build fixtures start.
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const usb = microzig.core.usb;

const Configuration = usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
    .{ .serial = usb.drivers.CDC{} },
);
const Device = hal.usb.PolledConfigured(board.usb_setup, .{}, .{
    .device_triple = .unspecified,
    .vendor = .{ .id = 0x1209, .str = "MicroZig" },
    .product = .{ .id = 0x0001, .str = board.product_string },
    .bcd_device = .v1_00,
    .device_capabilities = hal.usb.device_capabilities,
}, Configuration);

var device: Device = undefined;
var controller: Device.Controller = .init;

pub fn start() void {
    board.init();
    device.init();
}

pub fn poll() void {
    device.poll(false, &controller);
}

pub fn run() noreturn {
    start();
    while (true) poll();
}
