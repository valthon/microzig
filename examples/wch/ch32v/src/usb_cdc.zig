const std = @import("std");
const root = @import("root");
const builtin = @import("builtin");
const microzig = @import("microzig");

const hal = microzig.hal;
const board = microzig.board;
const time = hal.time;
const usb = microzig.core.usb;
const USB_Serial = usb.drivers.CDC;

const uart = board.uart_setup;

pub const std_options: std.Options = if (builtin.is_test) .{} else microzig.std_options(.{
    .logFn = hal.usart.log,
    .log_level = .debug,
    .log_scope_levels = &.{
        .{ .scope = .usb_dev, .level = .info },
        .{ .scope = .usb_ctrl, .level = .info },
        .{ .scope = .usb_cdc, .level = .info },
    },
});

comptime {
    if (!builtin.is_test) _ = microzig.export_startup();
}

const configured_usbd = @hasDecl(hal.usb, "PolledConfigured");
/// The image runs USBD, and with it the EP0 gate service on vector 36 ("WCH PMA SETUP slot
/// against a merged data stage" in docs/design/usb-device.md).
/// Only `usbd.zig` has `PolledConfigured`: the board's `usb_driver` is `.usbd`.
pub const ch32v_usbd = configured_usbd;
const USB_Device = if (configured_usbd)
    hal.usb.PolledConfigured(board.usb_setup, .{}, usb_options(hal.usb.device_capabilities), USB_Configuration)
else
    hal.usb.Polled(board.usb_setup, .{});

const USB_Controller = if (configured_usbd)
    USB_Device.Controller
else
    usb.DeviceController(usb_options(USB_Device.device_capabilities), &.{USB_Configuration});

fn usb_options(capabilities: usb.DeviceCapabilities) usb.Options {
    return .{
        .bcd_usb = .v2_00,
        .device_triple = .unspecified,
        .vendor = .{ .id = 0x1209, .str = "MicroZig" },
        .product = .{ .id = 0x0001, .str = board.product_string },
        .bcd_device = .v1_00,
        .serial = if (@hasDecl(root, "ch32v_usb_serial"))
            root.ch32v_usb_serial
        else if (@hasDecl(board, "usb_serial"))
            board.usb_serial
        else
            "someserial",
        .device_capabilities = capabilities,
    };
}

const USB_Configuration = usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Board CDC", .itf_data_str = "Board CDC Data" } },
);

pub var usb_dev: USB_Device = undefined;

var usb_controller: USB_Controller = .init;

/// Poll until the host submits a byte. Bench applications can then send a
/// complete report to a terminal that is already open.
pub fn command_received() bool {
    usb_dev.poll(false, &usb_controller);
    const drivers = usb_controller.drivers() orelse return false;
    var command: [64]u8 = undefined;
    return drivers.serial.read(&command) != 0;
}

pub fn main() !void {
    // Board brings up clocks and time
    microzig.board.init();
    microzig.hal.init();

    // Initialize UART for logging (instance + pins from board config)
    uart.apply(.{ .baud_rate = 115200 });

    hal.usart.init_logger(uart.instance);
    std.log.info("UART logging initialized.", .{});

    std.log.info("Initializing USB device.", .{});

    usb_dev.init();

    var i: u32 = 0;
    var old: u64 = time.get_time_since_boot().to_us();
    var new: u64 = 0;

    while (true) {
        new = time.get_time_since_boot().to_us();

        if (new - old > 500_000 and usb_controller.drivers() != null) {
            old = new;
            i += 1;
            std.log.info("cdc test: {}", .{i});

            // This string is longer than the 64 byte usb-fs packet.
            usb_cdc_write("This is very very very long text sent from ch32 by USB CDC to your device: {}\r\n", .{i});
        }

        // The write can poll, so borrow again before reading.
        if (usb_controller.drivers()) |drivers| {
            const message = usb_cdc_read(&drivers.serial);
            if (message.len > 0)
                usb_cdc_write("Your message to me was: {s}\r\n", .{message});
        }
        usb_dev.poll(false, &usb_controller);
    }
}

var usb_tx_buff: [1024]u8 = undefined;

fn RetirementWatch(comptime Interface: type) type {
    return struct {
        original: *const Interface.VTable,
        vtable: Interface.VTable,
        retired: bool = false,

        fn init(original: *const Interface.VTable) @This() {
            var watch: @This() = .{ .original = original, .vtable = original.* };
            watch.vtable.ep_close_all = close_all;
            return watch;
        }

        fn close_all(itf: *Interface) void {
            const watch: *@This() = @constCast(@fieldParentPtr("vtable", itf.vtable));
            if (watch.original.ep_close_all) |close| close(itf);
            watch.retired = true;
        }
    };
}

pub fn usb_cdc_write(comptime fmt: []const u8, args: anytype) void {
    const tx = std.mem.print(&usb_tx_buff, fmt, args) catch return;
    write_cdc_bytes(&usb_dev, &usb_controller, tx);
}

fn write_cdc_bytes(dev: anytype, controller: anytype, bytes: []const u8) void {
    // Observe core closing the configuration, including same-address reselection.
    // Keep the interface itself at its original address for the HAL and classes.
    var watch = RetirementWatch(@TypeOf(dev.interface)).init(dev.interface.vtable);
    dev.interface.vtable = &watch.vtable;
    defer dev.interface.vtable = watch.original;

    var tx = bytes;
    while (tx.len != 0) {
        const drivers = controller.drivers() orelse return;
        tx = tx[drivers.serial.write(tx)..];
        while (true) {
            const current = controller.drivers() orelse return;
            if (current.serial.flush()) break;
            dev.poll(false, controller);
            if (watch.retired) return;
        }
    }
}

var usb_rx_buff: [1024]u8 = undefined;

// Receive data from host
// NOTE: Read code was not tested extensively. In case of issues, try to call USB task before every read operation
pub fn usb_cdc_read(
    serial: *USB_Serial.Runtime,
) []const u8 {
    var total_read: usize = 0;
    var read_buff: []u8 = usb_rx_buff[0..];

    while (true) {
        const len = serial.read(read_buff);
        read_buff = read_buff[len..];
        total_read += len;
        if (len == 0) break;
    }

    return usb_rx_buff[0..total_read];
}

const test_usb = @import("usb-test-core").core.usb;

fn test_set_configuration(value: u16) test_usb.types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .out },
        .request = @backingInt(test_usb.types.SetupRequest.set_configuration),
        .value = .from(value),
        .index = .from(0),
        .length = .from(0),
    };
}

test "WCH CDC keeps writing after rejected SET_CONFIGURATION and stops on retirement" {
    const types = test_usb.types;
    const Interface = struct {
        const Self = @This();

        const VTable = struct {
            ep_close_all: ?*const fn (*Self) void,
        };

        vtable: *const VTable,
    };
    // This test-local controller models rejection of unadvertised configurations.
    const Controller = struct {
        const Serial = struct {
            bytes: [2]u8 = undefined,
            writes: usize = 0,
            flushes: usize = 0,

            fn write(self: *@This(), data: []const u8) usize {
                self.bytes[self.writes] = data[0];
                self.writes += 1;
                return 1;
            }

            fn flush(self: *@This()) bool {
                self.flushes += 1;
                return self.flushes > 1;
            }
        };
        const Drivers = struct { serial: Serial = .{} };

        configured: bool = true,
        rejected: usize = 0,
        runtime: Drivers = .{},

        fn drivers(self: *@This()) ?*Drivers {
            return if (self.configured) &self.runtime else null;
        }

        fn on_bus_reset(self: *@This(), itf: *Interface) void {
            itf.vtable.ep_close_all.?(itf);
            self.configured = false;
        }

        pub fn on_setup_req(self: *@This(), itf: *Interface, setup: *const types.SetupPacket) void {
            if (setup.request_type.recipient != .device or setup.request_type.type != .standard or
                setup.request != @backingInt(types.SetupRequest.set_configuration)) return;
            switch (setup.value.native()) {
                0 => self.on_bus_reset(itf),
                1 => {
                    itf.vtable.ep_close_all.?(itf);
                    self.runtime = .{};
                },
                else => self.rejected += 1,
            }
        }
    };
    const Device = struct {
        const Event = enum { complete, reselect, deselect, rejected, reset };
        const vtable: Interface.VTable = .{ .ep_close_all = close_all };

        interface: Interface = .{ .vtable = &vtable },
        event: Event,
        polls: usize = 0,
        closes: usize = 0,

        fn close_all(itf: *Interface) void {
            const self: *@This() = @fieldParentPtr("interface", itf);
            self.closes += 1;
        }

        fn poll(self: *@This(), _: bool, controller: anytype) void {
            self.polls += 1;
            if (self.polls != 1) return;
            switch (self.event) {
                .complete => {},
                .reselect => controller.on_setup_req(&self.interface, &test_set_configuration(1)),
                .deselect => controller.on_setup_req(&self.interface, &test_set_configuration(0)),
                .rejected => controller.on_setup_req(&self.interface, &test_set_configuration(2)),
                .reset => controller.on_bus_reset(&self.interface),
            }
        }
    };

    for ([_]Device.Event{ .reselect, .deselect, .reset, .complete, .rejected }) |event| {
        var dev: Device = .{ .event = event };
        var controller: Controller = .{};
        write_cdc_bytes(&dev, &controller, "ab");
        try std.testing.expectEqual(1, dev.polls);
        try std.testing.expectEqual(&Device.vtable, dev.interface.vtable);
        try std.testing.expectEqual(@intFromBool(event == .rejected), controller.rejected);
        switch (event) {
            .reselect => {
                try std.testing.expectEqual(1, dev.closes);
                try std.testing.expectEqual(0, controller.runtime.serial.writes);
                try std.testing.expectEqual(0, controller.runtime.serial.flushes);
            },
            .deselect, .reset => {
                try std.testing.expectEqual(1, dev.closes);
                try std.testing.expectEqual(1, controller.runtime.serial.writes);
                try std.testing.expectEqual(1, controller.runtime.serial.flushes);
            },
            .complete, .rejected => {
                try std.testing.expectEqual(0, dev.closes);
                const serial = &controller.runtime.serial;
                try std.testing.expectEqualStrings("ab", serial.bytes[0..serial.writes]);
            },
        }
    }
}

test "WCH CDC follows endpoint retirement through the real DeviceController" {
    const types = test_usb.types;
    const Interface = test_usb.DeviceInterface;
    const packet_size = 8;
    const Controller = test_usb.DeviceController(.{
        .device_triple = .unspecified,
        .vendor = .{ .id = 0x1209, .str = "test" },
        .product = .{ .id = 1, .str = "test" },
        .bcd_device = .v1_00,
        .serial = "0",
        .device_capabilities = .{ .max_packet_size0 = 64, .max_packet_size = packet_size },
    }, &.{test_usb.Configuration(
        .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
        .{ .serial = test_usb.drivers.CDC{} },
    )});
    const filler: [packet_size - 1]u8 = @splat('p');
    const Device = struct {
        const vtable: Interface.VTable = .{
            .ep_writev = writev,
            .ep_readv = readv,
            .ep_listen = listen,
            .ep_open = open,
            .ep_close_all = close_all,
            .ep_retire = retire,
            .set_address = set_address,
        };

        interface: Interface = .{ .vtable = &vtable },
        setup: types.SetupPacket,
        polls: usize = 0,
        closes: usize = 0,
        replies: usize = 0,
        sent: [packet_size + 2]u8 = undefined,
        sent_len: usize = 0,

        fn writev(itf: *Interface, ep: types.Endpoint.Num, data: []const []const u8) types.PacketLength {
            const self: *@This() = @fieldParentPtr("interface", itf);
            const bytes = data[0];
            if (ep == .ep0) {
                self.replies += 1;
            } else {
                @memcpy(self.sent[self.sent_len..][0..bytes.len], bytes);
                self.sent_len += bytes.len;
            }
            return @intCast(bytes.len);
        }

        fn readv(_: *Interface, _: types.Endpoint.Num, _: []const []u8) types.PacketLength {
            unreachable;
        }
        fn listen(_: *Interface, _: types.Endpoint.Num, _: types.PacketLength) void {}
        fn open(_: *Interface, _: *const test_usb.descriptor.Endpoint) void {}
        fn retire(_: *Interface, _: types.Endpoint, _: ?types.PacketLength) Interface.RetireError!void {}
        fn set_address(_: *Interface, _: u7) void {
            unreachable;
        }

        fn close_all(itf: *Interface) void {
            const self: *@This() = @fieldParentPtr("interface", itf);
            self.closes += 1;
        }

        fn poll(self: *@This(), _: bool, controller: *Controller) void {
            std.debug.assert(self.polls < 2);
            self.polls += 1;
            if (self.polls == 1) controller.on_setup_req(&self.interface, &self.setup);
            if (self.closes == 0) {
                const serial = &controller.drivers().?.serial;
                serial.on_tx_ready(serial.descriptor.ep_in.endpoint.num);
            }
        }
    };
    const get_configuration: types.SetupPacket = .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .in },
        .request = @backingInt(types.SetupRequest.get_configuration),
        .value = .from(0),
        .index = .from(0),
        .length = .from(1),
    };

    const Case = struct {
        setup: types.SetupPacket,
        replies: usize,
        retired: bool,
    };
    for ([_]Case{
        .{ .setup = test_set_configuration(1), .replies = 1, .retired = true },
        .{ .setup = test_set_configuration(2), .replies = 0, .retired = false },
        .{ .setup = get_configuration, .replies = 1, .retired = false },
    }) |case| {
        var dev: Device = .{ .setup = case.setup };
        var controller: Controller = .init;
        controller.on_setup_req(&dev.interface, &test_set_configuration(1));
        try std.testing.expectEqual(1, dev.replies);
        dev.replies = 0;

        // Keep IN busy and leave just one byte free. The writer must poll
        // between buffering 'a' and submitting 'b'.
        const serial = &controller.drivers().?.serial;
        try std.testing.expectEqual(1, serial.write("x"));
        try std.testing.expect(serial.flush());
        try std.testing.expectEqual(filler.len, serial.write(&filler));
        write_cdc_bytes(&dev, &controller, "ab");

        try std.testing.expectEqual(case.replies, dev.replies);
        try std.testing.expectEqual(@intFromBool(case.retired), dev.closes);
        try std.testing.expectEqual(@as(usize, if (case.retired) 1 else 2), dev.polls);
        try std.testing.expectEqualStrings(if (case.retired) "x" else "x" ++ filler ++ "ab", dev.sent[0..dev.sent_len]);
    }
}
