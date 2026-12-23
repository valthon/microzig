//! Line framing and bounded USB writes for the CDC examples.
const microzig = @import("microzig");
const nrf = microzig.hal;
const time = nrf.time;
const CDC = microzig.core.usb.drivers.CDC;

pub const Lines = @import("lines").Lines;

pub fn poll(device: *nrf.usbd.USBD, controller: anytype) void {
    device.poll(controller);
    // USBD can tear down on VBUS loss without notifying the controller. The
    // CDC-only controller owns fixed storage, so drop its old configuration.
    // A new connection must enumerate before the watchdog is fed again.
    if (!device.is_connected() and controller.drivers() != null)
        controller.* = .init;
}

/// Borrow this runtime only until the next poll.
pub fn serial(device: *const nrf.usbd.USBD, controller: anytype) ?*CDC.Runtime {
    if (!device.is_connected()) return null;
    const drivers = controller.drivers() orelse return null;
    return &drivers.serial;
}

/// Stop after 100 ms without accepting any new bytes.
/// Returns false if the USB connection or configuration changed.
pub fn write_all(device: *nrf.usbd.USBD, controller: anytype, bytes: []const u8) bool {
    const generation = device.get_configuration_generation();
    var last_progress = time.get_time_since_boot().to_us();
    var rest = bytes;
    while (device.get_configuration_generation() == generation) {
        const cdc = serial(device, controller) orelse return false;
        const accepted = cdc.write(rest);
        rest = rest[accepted..];
        if (!device.is_connected()) return false;
        if (rest.len == 0 and cdc.flush()) return device.is_connected();
        const now = time.get_time_since_boot().to_us();
        if (accepted != 0) {
            last_progress = now;
        } else if (now - last_progress >= 100_000) {
            return true;
        }
        poll(device, controller);
    }
    return false;
}
