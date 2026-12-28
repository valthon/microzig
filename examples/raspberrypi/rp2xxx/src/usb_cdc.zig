const std = @import("std");
const microzig = @import("microzig");
const cdc_write = @import("pio_selftest/cdc_write.zig");

const rp2xxx = microzig.hal;
const time = rp2xxx.time;
const usb = microzig.core.usb;
// Port-specific type which implements the DeviceInterface interface, used by the USB core to
// read from/write to the peripheral.
const USB_Device = rp2xxx.usb.Polled(.{});
// USB class driver

var usb_device: USB_Device = undefined;

// Generate a device controller with descriptor and handlers setup for CDC (usb.drivers.CDC) and
// picotool-controlled reset (ResetDriver).
var usb_controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "someserial",
    .device_capabilities = USB_Device.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
    .{
        .serial = usb.drivers.CDC{ .itf_notifi_str = "Board CDC", .itf_data_str = "Board CDC Data" },
        .reset = rp2xxx.usb.ResetDriver(null, 0){},
    },
)}) = .init;

pub const std_options = microzig.std_options(.{
    .log_level = .debug,
    .log_scope_levels = &.{
        .{ .scope = .usb_dev, .level = .warn },
        .{ .scope = .usb_ctrl, .level = .warn },
        .{ .scope = .usb_cdc, .level = .warn },
    },
    .logFn = rp2xxx.uart.log,
});

comptime {
    _ = microzig.export_startup();
}

pub fn panic(message: []const u8, _: ?*std.lang.StackTrace, _: ?usize) noreturn {
    std.log.err("panic: {s}", .{message});
    @breakpoint();
    while (true) {}
}

const pin_config: rp2xxx.pins.GlobalConfiguration = .{
    .GPIO0 = .{ .function = .UART0_TX },
    .GPIO25 = .{ .name = "led", .direction = .out },
};

pub fn main() !void {
    const pins = pin_config.apply();

    const uart = rp2xxx.uart.instance.num(0);
    uart.apply(.{
        .clock_config = rp2xxx.clock_config,
    });
    rp2xxx.uart.init_logger(uart);

    pins.led.put(1);

    // Then initialize the USB device using the configuration defined above
    usb_device = .init();

    var old: u64 = time.get_time_since_boot().to_us();
    var new: u64 = 0;

    var i: u32 = 0;
    while (true) {
        // You can now poll for USB events
        usb_device.poll(&usb_controller);

        // Send only after the host configures the device.
        const owner = cdc_write.identity(&usb_controller) orelse continue;
        new = time.get_time_since_boot().to_us();
        if (new - old > 500_000) {
            old = new;
            pins.led.toggle();
            i += 1;
            std.log.info("cdc test: {}", .{i});
            _ = usb_cdc_write(owner, "This is very very long text sent from RP Pico by USB CDC to your device: {}\r\n", .{i});
        }

        // The write can poll, so borrow again before reading, and only for the same terminal.
        if (cdc_write.serial_for(&usb_controller, owner)) |serial| {
            const message = usb_cdc_read(serial);
            if (message.len > 0)
                _ = usb_cdc_write(owner, "Your message to me was: {s}\r\n", .{message});
        }
    }
}

var usb_tx_buff: [1024]u8 = undefined;

/// Transfer data to the host while the terminal `owner` stays current. Returns false once it
/// has not.
pub fn usb_cdc_write(owner: cdc_write.Identity, comptime fmt: []const u8, args: anytype) bool {
    const tx = std.mem.print(&usb_tx_buff, fmt, args) catch return true;
    return cdc_write.write(&usb_device, &usb_controller, owner, tx, null, 0);
}

var usb_rx_buff: [1024]u8 = undefined;

/// Receive data from host
/// NOTE: Read code was not tested extensively. In case of issues, try to call USB task before every
/// read operation
pub fn usb_cdc_read(serial: *usb.drivers.CDC.Runtime) []const u8 {
    var rx_len: usize = 0;

    while (true) {
        const len = serial.read(usb_rx_buff[rx_len..]);
        rx_len += len;
        if (len == 0) break;
    }

    return usb_rx_buff[0..rx_len];
}
