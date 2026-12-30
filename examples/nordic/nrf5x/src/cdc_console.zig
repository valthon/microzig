//! Line framing and bounded USB writes for the CDC examples.
//! Keep the port open while a command is unanswered or a report is mid-transfer.
//! After opening, wait for the console prompt or start of its report before
//! sending a plain command line.
const std = @import("std");
const microzig = @import("microzig");
const nrf = microzig.hal;
const time = nrf.time;
const CDC = microzig.core.usb.drivers.CDC;

pub const Lines = @import("lines").Lines;

/// One configuration of the device and one CDC terminal session within it. Text that belongs to
/// an identity is never sent under another: callers capture it when an operation starts and
/// carry it through every write of that operation.
pub const Identity = packed struct(u64) {
    configuration: u32,
    session: u32,

    pub fn eql(a: ?Identity, b: ?Identity) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return x.configuration == y.configuration and x.session == y.session;
    }

    /// The identity as the connection number `Lines.sync` takes: equal only for equal identities.
    pub fn key(of: ?Identity) ?u64 {
        return if (of) |x| @bitCast(x) else null;
    }

    /// The identity that `key` made `connection`, such as the one a `Lines` last saw.
    pub fn from_key(connection: ?u64) ?Identity {
        return if (connection) |x| @bitCast(x) else null;
    }
};

/// `device` is the `nrf.usbd.USBD` that serves `controller`, or a host test's model of it.
pub fn poll(device: anytype, controller: anytype) void {
    device.poll(controller);
    // When USBD stops the function on its own (a fault stop), core still holds the old
    // configuration; VBUS loss reaches core as a bus reset (`on_bus_reset`) instead. Drop
    // that configuration: a new connection must enumerate before the watchdog is fed
    // again. Carry the configuration identity across, so that the old one never comes
    // back, and the driver allocation, which holds the CDC close record.
    if (!device.is_connected() and controller.drivers() != null) {
        const generation = controller.get_configuration_generation();
        const driver_alloc = controller.driver_alloc;
        controller.* = .init;
        controller.configuration_generation = generation +% 1;
        controller.driver_alloc = driver_alloc;
    }
}

/// Borrow this runtime only until the next poll.
pub fn serial(device: *const nrf.usbd.USBD, controller: anytype) ?*CDC.Runtime {
    if (!device.is_connected()) return null;
    const drivers = controller.drivers() orelse return null;
    return &drivers.serial;
}

/// The current identity, or null without a configured CDC runtime. It changes only in `poll`.
pub fn identity(device: *const nrf.usbd.USBD, controller: anytype) ?Identity {
    const cdc = serial(device, controller) orelse return null;
    return .{ .configuration = controller.get_configuration_generation(), .session = cdc.session().generation };
}

/// The runtime, while `owner` is still the current identity.
pub fn serial_for(device: *const nrf.usbd.USBD, controller: anytype, owner: Identity) ?*CDC.Runtime {
    if (!Identity.eql(identity(device, controller), owner)) return null;
    return serial(device, controller);
}

/// Stop after 100 ms without accepting any new bytes. `owner` is the identity of the operation
/// the bytes belong to. Returns false, with the rest dropped, once it is no longer current:
/// the USB connection, the configuration or the terminal session changed.
pub fn write_all(device: *nrf.usbd.USBD, controller: anytype, owner: Identity, bytes: []const u8) bool {
    var last_progress = time.get_time_since_boot().to_us();
    var rest = bytes;
    while (serial_for(device, controller, owner)) |cdc| {
        const accepted = cdc.write(rest);
        rest = rest[accepted..];
        if (rest.len == 0 and cdc.flush()) return true;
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

pub const TerminalReplay = struct {
    generation: ?u32 = null,

    /// Return the text to queue after resetting the parser and output on a DTR rise.
    pub fn on_open(self: *TerminalReplay, generation: u32, report: []const u8, erase_prompt: ?[]const u8) ?[]const u8 {
        if (self.generation == generation) return null;
        self.generation = generation;
        return erase_prompt orelse report;
    }
};

/// `write_all` under the current identity, and confirm that the IN endpoint completed the
/// transfer on this terminal. Returns false once the terminal closes or opens again, and after
/// 100 ms without accepting any new bytes.
pub fn deliver_all(device: *nrf.usbd.USBD, controller: anytype, bytes: []const u8) bool {
    const owner = identity(device, controller) orelse return false;
    const terminal = device.get_terminal_generation();
    var last_progress = time.get_time_since_boot().to_us();
    var rest = bytes;
    while (serial_for(device, controller, owner)) |cdc| {
        if (!device.terminal_open() or device.get_terminal_generation() != terminal) return false;
        const accepted = cdc.write(rest);
        rest = rest[accepted..];
        if (rest.len == 0 and cdc.flush() and cdc.session().tx_idle) return true;
        const now = time.get_time_since_boot().to_us();
        if (accepted != 0) {
            last_progress = now;
        } else if (now - last_progress >= 100_000) {
            return false;
        }
        poll(device, controller);
    }
    return false;
}

const test_usb = @import("usb-test-core").core.usb;
const console_poll = poll;

/// A USBD model for `poll`: each poll applies one event, as the HAL's poll would.
const TestDevice = struct {
    const Interface = test_usb.DeviceInterface;
    const types = test_usb.types;
    const Event = enum {
        none,
        /// The host configures the device.
        configure,
        /// The HAL stops the function on its own and keeps it from core until its next
        /// poll, so `drivers()` still returns the old runtime.
        fault_stop,
        /// VBUS goes: the HAL's poll tells core through `on_bus_reset`.
        vbus_loss,
        /// The pull-up comes back after either.
        reattach,
    };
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
    connected: bool = true,
    event: Event = .none,

    fn writev(_: *Interface, _: types.Endpoint.Num, data: []const []const u8) types.PacketLength {
        return @intCast(data[0].len);
    }
    fn readv(_: *Interface, _: types.Endpoint.Num, _: []const []u8) types.PacketLength {
        return 0;
    }
    fn listen(_: *Interface, _: types.Endpoint.Num, _: types.PacketLength) void {}
    fn open(_: *Interface, _: *const test_usb.descriptor.Endpoint) void {}
    fn close_all(_: *Interface) void {}
    fn retire(_: *Interface, _: types.Endpoint, _: ?types.PacketLength) Interface.RetireError!void {}
    fn set_address(_: *Interface, _: u7) void {}

    fn is_connected(self: *const TestDevice) bool {
        return self.connected;
    }

    fn poll(self: *TestDevice, controller: anytype) void {
        switch (self.event) {
            .none => {},
            .configure => controller.on_setup_req(&self.interface, &.{
                .request_type = .{ .recipient = .device, .type = .standard, .direction = .out },
                .request = @backingInt(types.SetupRequest.set_configuration),
                .value = .from(1),
                .index = .from(0),
                .length = .from(0),
            }),
            .fault_stop => self.connected = false,
            .vbus_loss => {
                self.connected = false;
                controller.on_bus_reset(&self.interface);
            },
            .reattach => {
                self.connected = true;
                controller.on_bus_reset(&self.interface);
            },
        }
        self.event = .none;
    }

    /// `cdc_console.poll` with `event` happening in the HAL's poll.
    fn step(self: *TestDevice, controller: anytype, event: Event) void {
        self.event = event;
        console_poll(self, controller);
    }

    /// The host opens the port at `bit_rate` and closes it.
    fn touch(self: *TestDevice, controller: anytype, bit_rate: u32) void {
        const runtime = &controller.drivers().?.serial;
        runtime.line_coding.bit_rate = .from(bit_rate);
        for ([_]u16{ 1, 0 }) |dtr| controller.on_setup_req(&self.interface, &.{
            .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
            .request = @backingInt(test_usb.drivers.CDC.ManagementRequestType.SetControlLineState),
            .value = .from(dtr),
            .index = .from(runtime.descriptor.itf_notifi.interface_number),
            .length = .from(0),
        });
    }
};

const TestController = test_usb.DeviceController(.{
    .device_triple = .unspecified,
    .vendor = .{ .id = 0x1209, .str = "test" },
    .product = .{ .id = 1, .str = "test" },
    .bcd_device = .v1_00,
    .serial = "0",
    .device_capabilities = .{ .max_packet_size0 = 64, .max_packet_size = 64 },
}, &.{test_usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
    .{ .serial = test_usb.drivers.CDC{} },
)});

test "a controller rebuilt after a fault stop keeps the close record and moves the configuration on" {
    var device: TestDevice = .{};
    var controller: TestController = .init;
    device.step(&controller, .configure);
    device.touch(&controller, test_usb.drivers.CDC.touch_bit_rate);
    const generation = controller.get_configuration_generation();

    device.step(&controller, .fault_stop);
    try std.testing.expect(controller.drivers() == null);
    try std.testing.expect(controller.get_configuration_generation() != generation);

    device.step(&controller, .reattach);
    device.step(&controller, .configure);
    const closes = controller.drivers().?.serial.closes();
    try std.testing.expectEqual(test_usb.drivers.CDC.Closes{ .count = 1, .touches = 1 }, closes);
}

test "VBUS loss reaches core as a bus reset and leaves the close record" {
    var device: TestDevice = .{};
    var controller: TestController = .init;
    device.step(&controller, .configure);
    device.touch(&controller, test_usb.drivers.CDC.touch_bit_rate);
    device.touch(&controller, 115_200);

    device.step(&controller, .vbus_loss);
    try std.testing.expect(controller.drivers() == null);
    device.step(&controller, .reattach);
    device.step(&controller, .configure);
    const closes = controller.drivers().?.serial.closes();
    try std.testing.expectEqual(test_usb.drivers.CDC.Closes{ .count = 2, .touches = 1 }, closes);
}

test "KAT replays the erase prompt until settings are ready, then replays the report" {
    var replay: TerminalReplay = .{};
    const prompt = "Type erase to continue";
    try std.testing.expectEqualStrings(prompt, replay.on_open(1, "", prompt).?);
    try std.testing.expectEqual(null, replay.on_open(1, "", prompt));
    try std.testing.expectEqualStrings(prompt, replay.on_open(2, "", prompt).?);
    try std.testing.expectEqualStrings("KAT report", replay.on_open(3, "KAT report", null).?);
    try std.testing.expectEqual(null, replay.on_open(3, "KAT report", null));
    // Cleared once the report exists, the same terminal is shown it.
    replay.generation = null;
    try std.testing.expectEqualStrings("KAT report", replay.on_open(3, "KAT report", null).?);
}
