//! Links the H2's portable driver adapters and restart without running them.

const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const drivers = hal.drivers;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log });
comptime {
    microzig.export_startup();
}

pub fn main() void {
    std.mem.doNotOptimizeAway(drivers.clock_device().get_time_since_boot());
    std.mem.doNotOptimizeAway(&link_devices);
    std.mem.doNotOptimizeAway(&link_flash);
    hal.system.restart();
}

fn link_devices(
    datagram: *drivers.I2C_DatagramDevice,
    i2c: *drivers.I2C_Device,
    spi: *drivers.SPI_Device,
    gpio: *drivers.GPIO_Device,
) void {
    std.mem.doNotOptimizeAway(datagram.datagram_device());
    std.mem.doNotOptimizeAway(i2c.i2c_device());
    std.mem.doNotOptimizeAway(spi.datagram_device());
    std.mem.doNotOptimizeAway(gpio.digital_io());
}

fn link_flash(region: hal.flash.DataRegion, bytes: []u8) drivers.Flash.Error!void {
    const flash: drivers.Flash = .init(region);
    try flash.read(0, bytes);
    try flash.write(0, bytes);
    try flash.erase(0);
}
