//! Link-only check of the portable SPI adapter's consumer entry points.
const mz = @import("microzig");
const spi = mz.hal.spi;
const drivers = mz.drivers;
const Bus = spi.Host(.eusart1, .{ .port = .a, .index = 0 }, .{ .port = .b, .index = 0 }, .{ .port = .b, .index = 1 });
const Device = Bus.Device(.{ .port = .a, .index = 6 });
const Screen = drivers.display.ST7735(.lcd160x80bgr);
const Sensor = drivers.sensor.MPU_6050;

pub const panic = mz.panic;
pub const std_options = mz.std_options(.{});

comptime {
    mz.export_startup();
}

pub fn main() void {}

export fn consume_spi_adapter(
    device: *Device,
    pin: *const drivers.base.Digital_IO,
    clock: *const drivers.base.ClockDevice,
) bool {
    var binding = Device.Adapter.init(device, 1000) catch return false;
    defer binding.retire() catch @panic("SPI consumer left a live selection");
    const datagram = binding.datagram_device();
    var display = Screen.init(datagram, pin.*, pin.*, delay_ms) catch return false;
    display.set_address_window(0, 0, 1, 1) catch return false;
    const sensor = Sensor.init(datagram, clock.*) catch return false;
    _ = sensor.read_accel_raw() catch return false;
    return true;
}

fn delay_ms(ms: u32) void {
    mz.hal.time.sleep_us(ms * 1000);
}
