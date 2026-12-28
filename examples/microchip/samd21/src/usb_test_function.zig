//! What `usb_self_test` is to the host: a vendor interface that needs no driver, or a serial port. `controller` passes
//! the events of the driver to the one that is attached.
const microzig = @import("microzig");
const usb = microzig.core.usb;
const types = usb.types;

const packet_size = 64;

/// The most data of a request to the vendor interface.
pub const max_control_data = 128;

/// Windows looks these up in the registry of the device to find it. `scripts/usb_self_test.py` has the same one.
const interface_guid = "{7F1E2B7C-52D4-4E0B-9C3B-6A1D0C5E21D1}";

/// `Handler` has the functions that `Interface.Runtime` and `Function` call. All of them run in the driver's `poll`.
pub fn Function(comptime capabilities: usb.DeviceCapabilities, comptime Handler: type) type {
    return struct {
        const Self = @This();

        const Vendor = usb.DeviceController(.{
            // Without this version the host does not ask for the BOS descriptor.
            .bcd_usb = .v2_10,
            .device_triple = .unspecified,
            .product = .{ .id = 0x0002, .str = "SAMD21 USB self-test" },
            .bcd_device = .v1_00,
            .serial = "usb-self-test",
            .device_capabilities = capabilities,
        }, &.{usb.Configuration(
            .{
                .attributes = .{ .self_powered = false, .can_remote_wakeup = true },
                .max_current_ma = 100,
                .unique_endpoints = false,
            },
            .{ .numbers = Interface(Handler){} },
        )});

        const Serial = usb.DeviceController(.{
            .device_triple = .unspecified,
            .product = .{ .id = 0x0003, .str = "SAMD21 USB self-test serial" },
            .bcd_device = .v1_00,
            .serial = "usb-self-test-serial",
            .device_capabilities = capabilities,
        }, &.{usb.Configuration(
            .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100, .unique_endpoints = false },
            .{ .port = usb.drivers.CDC{} },
        )});

        vendor: Vendor = .init,
        serial: Serial = .init,
        /// Changes only while the device is stopped.
        attached: enum { vendor, serial } = .vendor,

        pub fn serial_port(self: *Self) ?*usb.drivers.CDC.Runtime {
            if (self.attached != .serial) return null;
            const drivers = self.serial.drivers() orelse return null;
            return &drivers.port;
        }

        pub fn on_setup_req(self: *Self, itf: *usb.DeviceInterface, setup: *const types.SetupPacket) void {
            Handler.before_setup(setup);
            switch (self.attached) {
                .vendor => if (windows_descriptor(setup)) |descriptor|
                    self.reply(itf, descriptor[0..@min(descriptor.len, setup.length.native())], setup)
                else
                    self.vendor.on_setup_req(itf, setup),
                .serial => self.serial.on_setup_req(itf, setup),
            }
        }

        /// Core has no place for these descriptors. It sends what follows the first packet, as for its own ones.
        fn reply(self: *Self, itf: *usb.DeviceInterface, data: []const u8, setup: *const types.SetupPacket) void {
            const core = &self.vendor;
            core.on_resume(itf);
            core.new_address = null;
            core.rx_setup = null;
            core.tx_slice = null;
            const len = itf.ep_writev(.ep0, &.{data});
            if (!itf.ep0_current()) return;
            core.tx_slice = data[len..];
            core.tx_zlp = data.len < setup.length.native() and data.len % packet_size == 0;
        }

        pub fn on_buffer(self: *Self, itf: *usb.DeviceInterface, comptime ep: types.Endpoint) void {
            switch (self.attached) {
                inline else => |name| @field(self, @tagName(name)).on_buffer(itf, ep),
            }
        }

        pub fn on_ep0_status_in(self: *Self, itf: *usb.DeviceInterface) void {
            switch (self.attached) {
                inline else => |name| @field(self, @tagName(name)).on_ep0_status_in(itf),
            }
        }

        pub fn on_bus_reset(self: *Self, itf: *usb.DeviceInterface) void {
            switch (self.attached) {
                inline else => |name| @field(self, @tagName(name)).on_bus_reset(itf),
            }
            Handler.on_bus_reset();
        }

        pub fn on_suspend(self: *Self, itf: *usb.DeviceInterface) void {
            switch (self.attached) {
                inline else => |name| @field(self, @tagName(name)).on_suspend(itf),
            }
        }

        pub fn on_resume(self: *Self, itf: *usb.DeviceInterface) void {
            switch (self.attached) {
                inline else => |name| @field(self, @tagName(name)).on_resume(itf),
            }
        }
    };
}

/// One bulk endpoint in each direction, both with number 1, and requests for the commands.
fn Interface(comptime Handler: type) type {
    return struct {
        const Driver = @This();

        pub const Descriptor = extern struct {
            itf: usb.descriptor.Interface,
            ep_out: usb.descriptor.Endpoint,
            ep_in: usb.descriptor.Endpoint,
        };

        pub const Runtime = struct {
            pub const handlers: usb.DriverHandlers(Descriptor, @This()) = .{ .ep_out = on_rx, .ep_in = on_tx };
            pub const class_data_len = max_control_data;

            pub fn init(_: *@This(), _: Driver, _: *const Descriptor, itf: *usb.DeviceInterface, _: []u8) void {
                Handler.on_configured(itf);
            }

            pub fn class_request(_: *@This(), setup: *const types.SetupPacket) ?[]const u8 {
                if (setup.request_type.type != .vendor) return usb.nak;
                return Handler.on_request(setup);
            }

            pub fn class_data(_: *@This(), setup: *const types.SetupPacket, data: []const u8) bool {
                return Handler.on_data(setup, data);
            }

            pub fn on_rx(_: *@This(), _: types.Endpoint.Num) void {
                Handler.on_packet();
            }

            pub fn on_tx(_: *@This(), _: types.Endpoint.Num) void {
                Handler.on_sent();
            }
        };

        pub fn driver_info(
            _: Driver,
            comptime _: usb.DeviceCapabilities,
            alloc: *usb.DescriptorAllocator,
        ) usb.DriverInfo(Descriptor) {
            return .{
                .Alloc = [0]u8,
                .Runtime = Runtime,
                .descriptor = .{
                    .itf = .{
                        .interface_number = alloc.next_itf(),
                        .alternate_setting = 0,
                        .num_endpoints = 2,
                        .interface_triple = .vendor_specific,
                        .interface_s = alloc.string(""),
                    },
                    .ep_out = .bulk(alloc.next_ep(.out), packet_size),
                    .ep_in = .bulk(alloc.next_ep(.in), packet_size),
                },
            };
        }
    };
}

/// The value of `bRequest` with which Windows asks for the set. Not one of the test's commands.
const windows_request = 0x4d;

fn windows_descriptor(setup: *const types.SetupPacket) ?[]const u8 {
    if (setup.request_type.recipient != .device or setup.request_type.direction != .in) return null;
    return switch (setup.request_type.type) {
        .standard => if (setup.request == @backingInt(types.SetupRequest.get_descriptor) and
            setup.value.native() >> 8 == bos_descriptor) &bos else null,
        // "MS OS 2.0 descriptor index", from the "Microsoft OS 2.0 Descriptors Specification".
        .vendor => if (setup.request == windows_request and setup.index.native() == 7) &windows_set else null,
        else => null,
    };
}

const bos_descriptor = 15;
/// Windows 8.1, the first one that knows these descriptors.
const windows_version = [_]u8{ 0, 0, 3, 6 };

/// USB 3.2, 9.6.2, with the one capability that makes Windows ask for `windows_set`.
const bos = [_]u8{ 5, bos_descriptor, 33, 0, 1 } ++ [_]u8{
    28,   16,   5,    0,
    // D8DD60DF-4589-4CC7-9CD2-659D9E648A9F
    0xdf, 0x60, 0xdd, 0xd8,
    0x89, 0x45, 0xc7, 0x4c,
    0x9c, 0xd2, 0x65, 0x9d,
    0x9e, 0x64, 0x8a, 0x9f,
} ++ windows_version ++ bytes16(windows_set.len) ++ [_]u8{ windows_request, 0 };

/// Binds WinUSB with no driver to install, gives the interface a name to find it by, and lets Windows suspend an
/// idle device when a program asks for that.
const windows_set = bytes16(10) ++ bytes16(0) ++ windows_version ++ bytes16(10 + windows_features.len) ++ windows_features;

const windows_features = blk: {
    @setEvalBranchQuota(10_000);
    break :blk bytes16(20) ++ bytes16(3) ++ "WINUSB".* ++ @as([10]u8, @splat(0)) ++
        // REG_MULTI_SZ ends with an empty string.
        property("DeviceInterfaceGUIDs", 7, &wide(interface_guid ++ "\x00\x00")) ++
        property("DeviceIdleEnabled", 4, &.{ 1, 0, 0, 0 }) ++
        property("DefaultIdleState", 4, &.{ 0, 0, 0, 0 });
};

fn property(comptime name: []const u8, comptime kind: u16, comptime data: []const u8) [10 + 2 * (name.len + 1) + data.len]u8 {
    const wide_name = wide(name ++ "\x00");
    return bytes16(10 + wide_name.len + data.len) ++ bytes16(4) ++ bytes16(kind) ++
        bytes16(wide_name.len) ++ wide_name ++ bytes16(data.len) ++ data[0..data.len].*;
}

fn wide(comptime text: []const u8) [2 * text.len]u8 {
    var result: [2 * text.len]u8 = @splat(0);
    for (text, 0..) |char, i| result[2 * i] = char;
    return result;
}

fn bytes16(comptime value: u16) [2]u8 {
    return .{ value & 0xff, value >> 8 };
}
