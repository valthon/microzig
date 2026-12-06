//! Watch UART0 on GP0 at 115200 baud. The LED blinks after enumeration and
//! goes dark while the controller is suspended or waiting for the host to resume.
//! On Pico 2 W, connect an external LED with a series resistor to GP15.
const std = @import("std");
const microzig = @import("microzig");

const rp2xxx = microzig.hal;
const time = rp2xxx.time;
const usb = microzig.core.usb;
const Deadline = microzig.drivers.time.Deadline;

const USB_Device = rp2xxx.usb.Polled(.{});
const led = rp2xxx.gpio.num(if (@hasDecl(microzig.board, "has_cyw43")) 15 else 25);

var usb_device: USB_Device = undefined;
var usb_controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "someserial",
    .device_capabilities = USB_Device.device_capabilities,
    .on_suspend = on_suspend,
    .on_resume = on_resume,
}, &.{usb.Configuration(
    .{
        // USB 2.0 §9.4.9: advertise the feature so the host can enable it with SET_FEATURE.
        .attributes = .{ .self_powered = false, .can_remote_wakeup = true },
        .max_current_ma = 50,
    },
    .{ .reset = rp2xxx.usb.ResetDriver(null, 0){} },
)}) = .init;

pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = rp2xxx.uart.log,
});

pub const panic = microzig.panic;

comptime {
    _ = microzig.export_startup();
}

var wakeup_deadline: ?Deadline = null;

fn on_suspend() void {
    wakeup_deadline = time.deadline_in_ms(5 * std.time.ms_per_s);
    std.log.info("USB suspended", .{});
}

fn on_resume() void {
    wakeup_deadline = null;
    std.log.info("USB resumed", .{});
}

pub fn main() void {
    led.set_function(.sio);
    led.set_direction(.out);
    led.put(0);

    rp2xxx.gpio.num(0).set_function(.uart);
    const uart = rp2xxx.uart.instance.num(0);
    uart.apply(.{ .clock_config = rp2xxx.clock_config });
    rp2xxx.uart.init_logger(uart);

    usb_device = .init();
    var led_deadline = time.deadline_in_ms(500);
    while (true) {
        usb_device.poll(&usb_controller);
        const now = time.get_time_since_boot();

        // First suspend the port and resume it from the host within five seconds.
        // Expect a suspend/resume pair on UART and no device wake request.
        // Then allow USB wakeup on the host and leave the port suspended for five
        // seconds. Expect a wake request followed by a separate resume message.
        // With wake disabled, expect NotEnabledByHost and resume from the host.
        if (wakeup_deadline) |deadline| {
            if (deadline.is_reached_by(now)) {
                wakeup_deadline = null;
                if (usb_controller.remote_wakeup(&usb_device.interface)) {
                    std.log.info("USB wake requested", .{});
                } else |err| {
                    std.log.warn("USB wake refused: {t}", .{err});
                }
            }
        }

        // A successful request leaves suspended() true until bus activity.
        // If the host ignores the request, the LED stays dark and UART shows
        // no resume message until the host sends traffic.
        if (usb_controller.suspended()) {
            led.put(0);
        } else if (usb_controller.drivers() != null and led_deadline.is_reached_by(now)) {
            led_deadline = time.deadline_in_ms(500);
            led.toggle();
        }
    }
}
