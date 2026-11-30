//! Adapted from
//! examples/raspberrypi/rp2xxx/src/usb_cdc.zig

const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const nrf = microzig.hal;
const board = microzig.board;
const usb = microzig.core.usb;
const time = nrf.time;
const USBD = nrf.usbd.USBD;
const clocks = nrf.clocks;
const uart = nrf.uart.num(0);

pub const panic = if (builtin.is_test) std.debug.FullPanic(std.debug.defaultPanic) else microzig.panic;

pub const std_options: std.Options = if (builtin.is_test) .{} else microzig.std_options(.{
    .log_level = .debug,
    .log_scope_levels = &.{
        .{ .scope = .usb_dev, .level = .warn },
        .{ .scope = .usb_ctrl, .level = .warn },
        .{ .scope = .usb_hid_int_driver, .level = .warn },
    },
    .logFn = nrf.uart.log,
});

comptime {
    if (!builtin.is_test) _ = microzig.export_startup();
}

const hid_driver_options: usb.drivers.HID_Interrupt = .{
    .subclass = .Boot,
    .protocol = .Boot,
    .itf_string = "Boot Keyboard",
    .poll_interval = 1,
    .report = .boot_keyboard,
};

var usb_device: USBD = undefined;

var usb_controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "someserial",
    .device_capabilities = USBD.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
    .{ .keyboard = hid_driver_options },
)}) = .init;

pub fn main() !void {
    board.init();

    uart.apply(.{
        .tx_pin = board.uart_tx,
        .rx_pin = board.uart_rx,
    });

    nrf.uart.init_logger(uart);

    clocks.hfxo.start();
    usb_device = .init();

    var old: u64 = time.get_time_since_boot().to_us();
    var new: u64 = 0;
    const message: []const usb.HID_report.Keycode = &.{ .h, .e, .l, .l, .o, .space, .w, .o, .r, .l, .d, .caps_lock, .enter };
    var idx: usize = 0;

    while (true) {
        // You can now poll for USB events
        if (poll_for_drivers(&usb_device, &usb_controller)) |drivers| {
            new = time.get_time_since_boot().to_us();
            if (new - old > 2_000_000) {
                old = new;
                idx = 0;
            } else {
                std.log.info("report {}", .{idx});
                var report = std.mem.zeroes(@TypeOf(drivers.keyboard).ReportIn);
                if (idx & 1 == 0 and idx < 2 * message.len)
                    report.keys[0] = message[@intCast(idx / 2)];
                idx += @intFromBool(drivers.keyboard.send_report(&report));
            }

            if (drivers.keyboard.receive_report()) |report|
                board.led1.put(@intFromBool(report.led.caps_lock));
        }
    }
}

fn poll_for_drivers(device: anytype, controller: anytype) @TypeOf(controller.drivers()) {
    device.poll(controller);
    if (!device.is_connected()) {
        // The HAL tears down the endpoints on detach. Clear the software
        // configuration so enabling the pull-up cannot expose the old runtime.
        controller.* = .init;
        return null;
    }
    return controller.drivers();
}

test "HID stays unavailable from detach until a new configuration" {
    const Controller = struct {
        configuration: ?u8 = null,
        const init: @This() = .{};

        fn drivers(self: *@This()) ?*u8 {
            return if (self.configuration) |*value| value else null;
        }
    };
    const Device = struct {
        event: enum { detach, attach, configure },
        connected: bool = true,

        fn is_connected(self: *const @This()) bool {
            return self.connected;
        }

        fn poll(self: *@This(), controller: *Controller) void {
            switch (self.event) {
                .detach => self.connected = false,
                .attach => self.connected = true,
                .configure => controller.configuration = 2,
            }
        }
    };
    var device: Device = .{ .event = .detach };
    var controller: Controller = .{ .configuration = 1 };
    try std.testing.expect(poll_for_drivers(&device, &controller) == null);
    device.event = .attach;
    try std.testing.expect(poll_for_drivers(&device, &controller) == null);
    device.event = .configure;
    try std.testing.expectEqual(2, poll_for_drivers(&device, &controller).?.*);
}
