//! A USB serial port that sends back what it receives. Closing it at 1200 baud starts the bootloader.
const microzig = @import("microzig");
const bootloader_request = @import("bootloader_request");
const hal = microzig.hal;
const usb = microzig.core.usb;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
comptime {
    _ = microzig.export_startup();
}

const Device = hal.usb.Polled(.{ .max_endpoint = 2 });
const Controller = usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "usb-cdc-example",
    .device_capabilities = Device.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50, .unique_endpoints = false },
    .{ .serial = usb.drivers.CDC{} },
)});

var device: Device = .{};
var controller: Controller = .init;

pub fn main() void {
    device.init() catch |err| @panic(@errorName(err));

    var watch: bootloader_request.Watch = .{};
    var echo: Echo = .{};
    while (true) {
        device.poll(&controller);
        const drivers = controller.drivers() orelse continue;
        if (watch.update(drivers.serial.closes().touches)) {
            device.leave(&controller);
            microzig.board.reset_to_bootloader();
        }
        echo.run(&drivers.serial, controller.get_configuration_generation());
    }
}

const Echo = struct {
    buffer: [64]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    configuration: u32 = 0,
    session: u32 = 0,

    fn run(echo: *Echo, serial: *usb.drivers.CDC.Runtime, configuration: u32) void {
        // Bytes of one terminal do not go to the next.
        const session = serial.session().generation;
        if (configuration != echo.configuration or session != echo.session)
            echo.* = .{ .configuration = configuration, .session = session };

        if (echo.start == echo.end) {
            echo.start = 0;
            echo.end = serial.read(&echo.buffer);
        }
        echo.start += serial.write(echo.buffer[echo.start..echo.end]);
        if (echo.start == echo.end) _ = serial.flush();
    }
};
