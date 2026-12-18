const std = @import("std");
const microzig = @import("../../../microzig.zig");
const assert = microzig.assert;

const usb = @import("../../usb.zig");
const log = std.log.scoped(.usb_cdc);

const Driver = @This();

itf_notifi_str: []const u8 = "",
itf_data_str: []const u8 = "",

/// CDC PSTN Subclass Management Element Requests
pub const ManagementRequestType = enum(u8) {
    SetCommFeature = 0x02,
    GetCommFeature = 0x03,
    ClearCommFeature = 0x04,
    SetAuxLineState = 0x10,
    SetHookState = 0x11,
    PulseSetup = 0x12,
    SendPulse = 0x13,
    SetPulseTime = 0x14,
    RingAuxJack = 0x15,
    SetLineCoding = 0x20,
    GetLineCoding = 0x21,
    SetControlLineState = 0x22,
    SendBreak = 0x23,
    SetRingerParams = 0x30,
    GetRingerParams = 0x31,
    SetOperationParams = 0x32,
    GetOperationParams = 0x33,
    SetLineParams = 0x34,
    GetLineParams = 0x35,
    DialDigits = 0x36,
    _,
};

/// Line coding structure for SetLineCoding/GetLineCoding requests: 7 bytes on the wire
/// (USB CDC PSTN 1.2, section 6.3.11).
pub const LineCoding = extern struct {
    comptime {
        std.debug.assert(@alignOf(@This()) == 1);
        std.debug.assert(@sizeOf(@This()) == 7);
    }

    pub const StopBits = enum(u8) { @"1" = 0, @"1.5" = 1, @"2" = 2, _ };
    pub const Parity = enum(u8) {
        none = 0,
        odd = 1,
        even = 2,
        mark = 3,
        space = 4,
        _,
    };

    bit_rate: usb.types.LeInt(u32) align(1),
    stop_bits: StopBits,
    parity: Parity,
    data_bits: u8,

    pub const init: @This() = .{
        .bit_rate = .from(115200),
        .stop_bits = .@"1",
        .parity = .none,
        .data_bits = 8,
    };
};

// This struct bundles all the descriptors CDC needs into one Configuration.
pub const Descriptor = extern struct {
    const desc = usb.descriptor;

    itf_assoc: desc.InterfaceAssociation,
    itf_notifi: desc.Interface,
    cdc_header: desc.cdc.Header,
    cdc_call_mgmt: desc.cdc.CallManagement,
    cdc_acm: desc.cdc.AbstractControlModel,
    cdc_union: desc.cdc.Union,
    ep_notifi: desc.Endpoint,
    itf_data: desc.Interface,
    ep_out: desc.Endpoint,
    ep_in: desc.Endpoint,
};

pub const Runtime = struct {
    device: *usb.DeviceInterface,
    descriptor: *const Descriptor,
    line_coding: LineCoding align(4),
    /// DTR from the host's last SET_CONTROL_LINE_STATE (CDC PSTN 1.2, §6.3.12, wValue D0).
    /// Serial programs usually set it when they open the port and clear it when they close it.
    /// Starts low when configured.
    dtr: bool,
    dtr_drop_count: u32,
    saved_dtr_drop_count: ?*u32,
    notifi_ready: std.atomic.Value(bool),

    rx_data: []u8,
    rx_seek: usb.types.PacketLength,
    rx_end: usb.types.PacketLength,
    rx_ready: std.atomic.Value(bool),

    tx_data: []u8,
    tx_end: usb.types.PacketLength,
    tx_ready: std.atomic.Value(bool),
    /// A full packet needs a short packet to terminate the host's bulk transfer
    /// (USB 2.0, 5.8.3). Foreground writes can cancel this when more data is queued;
    /// the completion handler claims it before submitting the terminating ZLP.
    tx_zlp_pending: std.atomic.Value(bool),

    /// Wrapping count of high-to-low DTR requests over this controller's lifetime.
    pub fn dtr_drops(self: *const Runtime) u32 {
        return self.dtr_drop_count;
    }

    /// No buffered bytes, USB IN packet or terminating ZLP are outstanding.
    pub fn tx_idle(self: *const Runtime) bool {
        return self.tx_end == 0 and self.tx_ready.load(.seq_cst);
    }

    pub fn available(self: *@This()) usb.types.PacketLength {
        return self.rx_end - self.rx_seek;
    }

    pub fn read(self: *@This(), dst: []u8) usize {
        const len = @min(dst.len, self.rx_end - self.rx_seek);
        @memcpy(dst[0..len], self.rx_data[self.rx_seek..][0..len]);
        self.rx_seek += len;

        if (self.available() > 0) return len;

        // request more data
        if (self.rx_ready.load(.seq_cst)) {
            const ep_out = self.descriptor.ep_out.endpoint.num;
            self.rx_ready.store(false, .seq_cst);
            self.rx_end = self.device.ep_readv(ep_out, &.{self.rx_data});
            self.rx_seek = 0;
            self.device.ep_listen(ep_out, @intCast(self.rx_data.len));
        }

        return len;
    }

    /// Drop unread bytes and the OUT packet already waiting at the endpoint.
    pub fn discard_rx(self: *@This()) void {
        self.rx_seek = self.rx_end;
        _ = self.read(&.{});
        self.rx_seek = self.rx_end;
    }

    pub fn write(self: *@This(), data: []const u8) usize {
        const len = @min(self.tx_data.len - self.tx_end, data.len);

        // Only an accepted byte can continue the preceding full packet. An empty write
        // or one refused because the buffer is full must not suppress its termination.
        if (len != 0) self.tx_zlp_pending.store(false, .seq_cst);
        @memcpy(self.tx_data[self.tx_end..][0..len], data[0..len]);
        self.tx_end += @intCast(len);

        if (self.tx_end == self.tx_data.len)
            _ = self.flush();

        return len;
    }

    /// Flushes tx buffer. Returns true if there is no more buffered data.
    pub fn flush(self: *@This()) bool {
        if (self.tx_end == 0)
            return true;

        if (!self.tx_ready.load(.seq_cst))
            return false;
        self.tx_ready.store(false, .seq_cst);
        // Publish before ep_writev: a HAL may report completion before that call returns.
        self.tx_zlp_pending.store(self.tx_end == self.tx_data.len, .seq_cst);

        // The IN endpoint is idle here and `tx_data` is one max-size packet (`init` checked that),
        // so the endpoint takes all of it. `tx_ready` is true only after `init`, when the
        // controller opens the endpoint and `ep_open` leaves it idle, or after the HAL reported
        // the previous packet sent. A HAL that returns short from `ep_writev` because its endpoint
        // is still busy has broken that; the tail would be dropped, so stop here in the builds
        // that check (`microzig.assert`). The others carry on without the tail.
        assert(self.tx_end == self.device.ep_writev(
            self.descriptor.ep_in.endpoint.num,
            &.{self.tx_data[0..self.tx_end]},
        ), .{});
        self.tx_end = 0;
        return true;
    }

    // *** USB driver interface below ***

    // Called when the host selects a configuration.
    pub fn init(
        self: *Runtime,
        _: Driver,
        descriptor: *const Descriptor,
        device: *usb.DeviceInterface,
        data: []u8,
    ) void {
        const len_half = @divExact(data.len, 2);
        // `driver_info` asks for two max-size packets (`Alloc`). `ep_readv` needs a buffer that
        // fits a whole packet, and `flush` relies on a tx buffer of one packet.
        assert(len_half == descriptor.ep_in.max_packet_size.native(), .{});
        assert(len_half == descriptor.ep_out.max_packet_size.native(), .{});
        self.* = .{
            .device = device,
            .descriptor = descriptor,
            .line_coding = .init,
            .dtr = false,
            .dtr_drop_count = 0,
            .saved_dtr_drop_count = null,
            .notifi_ready = .init(true),

            // `init` provides a data buffer, which we split in half for rx and tx data.
            .rx_data = data[0..len_half],
            .rx_seek = 0,
            .rx_end = 0,
            .rx_ready = .init(false),

            .tx_data = data[len_half..],
            .tx_end = 0,
            .tx_ready = .init(true),
            .tx_zlp_pending = .init(false),
        };
        device.ep_listen(descriptor.ep_out.endpoint.num, @intCast(self.rx_data.len));
    }

    pub fn initial_alloc(comptime Alloc: type) Alloc {
        return .{ .dtr_drops = 0, .buffers = undefined };
    }

    pub fn init_with_alloc(self: *Runtime, driver: Driver, descriptor: *const Descriptor, device: *usb.DeviceInterface, alloc: anytype) void {
        self.init(driver, descriptor, device, &alloc.buffers);
        self.saved_dtr_drop_count = &alloc.dtr_drops;
        self.dtr_drop_count = alloc.dtr_drops;
    }

    // These field names are matched (at comptime) to the field names in the descriptor returned from
    // `create` when binding the endpoints.
    pub const handlers: usb.DriverHandlers(Descriptor, @This()) = .{
        .ep_notifi = on_notifi_ready,
        .ep_out = on_rx,
        .ep_in = on_tx_ready,
    };

    /// Handle class-specific SETUP requests where recipient=Interface
    /// Called by DeviceController when the interface number matches this driver.
    pub fn class_request(self: *@This(), setup: *const usb.types.SetupPacket) ?[]const u8 {
        const mgmt_request: ManagementRequestType = @fromBackingInt(setup.request);
        log.debug("cdc setup: {any} {} {}", .{ mgmt_request, setup.length.native(), setup.value.native() });

        return switch (mgmt_request) {
            .SetLineCoding => if (setup.length.native() == class_data_len) usb.ack else usb.nak,
            .GetLineCoding => std.mem.asBytes(&self.line_coding),
            .SetControlLineState => blk: {
                const level = setup.value.native() & 1 != 0;
                if (self.dtr and !level) {
                    self.dtr_drop_count +%= 1;
                    if (self.saved_dtr_drop_count) |count| count.* = self.dtr_drop_count;
                }
                self.dtr = level;
                break :blk usb.ack;
            },
            .SendBreak => usb.ack,
            else => usb.nak,
        };
    }

    /// The longest data stage of a request this driver takes: SET_LINE_CODING's 7 bytes.
    pub const class_data_len = @sizeOf(LineCoding);

    /// The data stage of a request `class_request` accepted, on a device that hands it over
    /// (`usb.DeviceInterface.VTable.control_out_data`); returns whether the request is still
    /// accepted. On any other device the request has its answer before the data arrives, and
    /// `line_coding` keeps its initial value whatever the host sets.
    pub fn class_data(self: *@This(), setup: *const usb.types.SetupPacket, data: []const u8) bool {
        const mgmt_request: ManagementRequestType = @fromBackingInt(setup.request);
        switch (mgmt_request) {
            .SetLineCoding => {
                if (data.len != @sizeOf(LineCoding)) return false;
                @memcpy(std.mem.asBytes(&self.line_coding), data);
                return true;
            },
            // The other requests that are accepted carry no data this driver has a use for.
            else => return true,
        }
    }

    pub fn on_rx(self: *@This(), ep_num: usb.types.Endpoint.Num) void {
        if (self.rx_ready.load(.seq_cst))
            log.warn("{s}({t}) called before buffer was consumed", .{ "on_rx", ep_num });
        self.rx_ready.store(true, .seq_cst);
    }

    pub fn on_tx_ready(self: *@This(), ep_num: usb.types.Endpoint.Num) void {
        if (self.tx_ready.load(.seq_cst))
            log.warn("{s}({t}) called before buffer was consumed", .{ "on_tx_ready", ep_num });
        if (self.tx_zlp_pending.swap(false, .seq_cst)) {
            // USB 2.0, 5.8.3: terminate a max-packet-aligned bulk transfer whose length
            // is not known to the host. Keep ownership until the ZLP's own completion;
            // otherwise a foreground flush could overwrite it with the next payload.
            assert(0 == self.device.ep_writev(ep_num, &.{""}), .{});
            return;
        }
        self.tx_ready.store(true, .seq_cst);
    }

    pub fn on_notifi_ready(self: *@This(), ep_num: usb.types.Endpoint.Num) void {
        if (self.notifi_ready.load(.seq_cst))
            log.warn("{s}({t}) called before buffer was consumed", .{ "on_notifi_ready", ep_num });
        self.notifi_ready.store(true, .seq_cst);
    }
};

/// This function is used during descriptor creation. Endpoint and interface numbers are
/// allocated through the `alloc` parameter. Third argument can be of any type, it's passed
/// by the user when creating the device controller type. If multiple instances of a driver
/// are used, this function is called for each, with different arguments. Passing arguments
/// through this function is preferred to making the whole driver generic.
pub fn driver_info(
    self: Driver,
    comptime device_capabilities: usb.DeviceCapabilities,
    alloc: *usb.DescriptorAllocator,
) usb.DriverInfo(Descriptor) {
    // Endpoint and interface numbers are allocated through the `alloc` parameter,
    // so that multiple instances of this driver can coexist.
    const itf_notifi = alloc.next_itf();
    const itf_data = alloc.next_itf();
    return .{
        .Runtime = Runtime,
        .Alloc = struct {
            dtr_drops: u32,
            buffers: [2 * device_capabilities.max_packet_size]u8,
        },
        .descriptor = .{
            .itf_assoc = .{
                .first_interface = itf_notifi,
                .interface_count = 2,
                .function_class = 2,
                .function_subclass = 2,
                .function_protocol = 0,
                .function = 0,
            },
            .itf_notifi = .{
                .interface_number = itf_notifi,
                .alternate_setting = 0,
                .num_endpoints = 1,
                .interface_triple = .from(.CDC, .Abstract, .NoneRequired),
                .interface_s = alloc.string(self.itf_notifi_str),
            },
            .cdc_header = .{ .bcd_cdc = .from(1, 20) },
            .cdc_call_mgmt = .{
                .capabilities = .none,
                .data_interface = itf_data,
            },
            .cdc_acm = .{
                .capabilities = .{
                    .comm_feature = false,
                    .send_break = false,
                    // Line coding requests get sent regardless of this bit
                    .line_coding = true,
                    .network_connection = false,
                },
            },
            .cdc_union = .{
                .master_interface = itf_notifi,
                .slave_interface_0 = itf_data,
            },
            // High-speed interrupt intervals are encoded as
            // 2^(bInterval - 1) microframes, while full-speed intervals
            // are expressed directly in milliseconds. Keep the intended
            // polling period at 16 ms for both speeds.
            .ep_notifi = .interrupt(
                alloc.next_ep(.in),
                8,
                if (device_capabilities.max_packet_size > 64) 8 else 16,
            ),
            .itf_data = .{
                .interface_number = itf_data,
                .alternate_setting = 0,
                .num_endpoints = 2,
                .interface_triple = .from(.CDC_Data, .Unused, .NoneRequired),
                .interface_s = alloc.string(self.itf_data_str),
            },
            .ep_out = .bulk(alloc.next_ep(.out), device_capabilities.max_packet_size),
            .ep_in = .bulk(alloc.next_ep(.in), device_capabilities.max_packet_size),
        },
    };
}

test "GET_LINE_CODING replies with the 7-byte line coding structure" {
    var cdc: Runtime = undefined;
    cdc.line_coding = .init;
    // The controller truncates a reply to wLength, so a host asking for more than 7 bytes
    // receives everything `class_request` returns.
    const setup: usb.types.SetupPacket = .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .in },
        .request = @backingInt(ManagementRequestType.GetLineCoding),
        .value = .from(0),
        .index = .from(0),
        .length = .from(0xFFFF),
    };
    // dwDTERate 115200 little-endian, bCharFormat 0 (1 stop bit), bParityType 0 (none),
    // bDataBits 8.
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x00, 0xC2, 0x01, 0x00, 0, 0, 8 },
        cdc.class_request(&setup).?,
    );
}

test "SET_CONTROL_LINE_STATE records DTR from wValue bit 0" {
    var cdc: Runtime = undefined;
    cdc.dtr = false;
    cdc.dtr_drop_count = 0;
    cdc.saved_dtr_drop_count = null;
    var setup: usb.types.SetupPacket = .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = @backingInt(ManagementRequestType.SetControlLineState),
        .value = .from(0b11), // DTR and RTS
        .index = .from(0),
        .length = .from(0),
    };
    try std.testing.expect(cdc.class_request(&setup) != null);
    try std.testing.expect(cdc.dtr);
    setup.value = .from(0b10); // RTS only
    try std.testing.expect(cdc.class_request(&setup) != null);
    try std.testing.expect(!cdc.dtr);
}

/// Models a HAL with one outstanding IN packet and a host bulk read whose length
/// exceeds the CDC payload. The host exposes bytes only after a short packet/ZLP.
const TestDevice = struct {
    interface: usb.DeviceInterface = .{ .vtable = &vtable },
    max_packet_size: usize,
    packet: [512]u8 = undefined,
    packet_len: ?usize = null,
    packet_lengths: [64]usize = undefined,
    packets: usize = 0,
    received: [2048]u8 = undefined,
    received_len: usize = 0,
    delivered_len: usize = 0,
    out: []const u8 = &.{},

    const vtable: usb.DeviceInterface.VTable = .{
        .ep_writev = ep_writev,
        .ep_readv = ep_readv,
        .ep_listen = ep_listen,
        .ep_open = ep_open,
        .set_address = set_address,
    };

    fn ep_writev(itf: *usb.DeviceInterface, _: usb.types.Endpoint.Num, data: []const []const u8) usb.types.PacketLength {
        const self: *TestDevice = @fieldParentPtr("interface", itf);
        std.debug.assert(self.packet_len == null);
        var len: usize = 0;
        for (data) |chunk| {
            std.debug.assert(len + chunk.len <= self.max_packet_size);
            @memcpy(self.packet[len..][0..chunk.len], chunk);
            len += chunk.len;
        }
        self.packet_len = len;
        self.packet_lengths[self.packets] = len;
        self.packets += 1;
        return @intCast(len);
    }

    fn ep_readv(itf: *usb.DeviceInterface, _: usb.types.Endpoint.Num, data: []const []u8) usb.types.PacketLength {
        const self: *TestDevice = @fieldParentPtr("interface", itf);
        const len = self.out.len;
        @memcpy(data[0][0..len], self.out);
        self.out = &.{};
        return @intCast(len);
    }
    fn ep_listen(_: *usb.DeviceInterface, _: usb.types.Endpoint.Num, _: usb.types.PacketLength) void {}
    fn ep_open(_: *usb.DeviceInterface, _: *const usb.descriptor.Endpoint) void {}
    fn set_address(_: *usb.DeviceInterface, _: u7) void {}

    fn complete(self: *TestDevice, cdc: *CDC) void {
        const len = self.packet_len.?;
        @memcpy(self.received[self.received_len..][0..len], self.packet[0..len]);
        self.received_len += len;
        if (len < self.max_packet_size) self.delivered_len = self.received_len;
        // HALs release the packet before notifying the class driver, which may queue ZLP.
        self.packet_len = null;
        cdc.on_tx_ready(cdc.descriptor.ep_in.endpoint.num);
    }
};

const CDC = Runtime;

fn test_descriptor(comptime packet_size: usb.types.PacketLength) Descriptor {
    return comptime blk: {
        var alloc: usb.DescriptorAllocator = .init(false, &.{});
        break :blk (Driver{}).driver_info(.{ .max_packet_size0 = 64, .max_packet_size = packet_size }, &alloc).descriptor;
    };
}

test "CDC reports DTR level and counts drops between reads" {
    const desc = test_descriptor(64);
    var storage: [128]u8 = undefined;
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    cdc.init(.{}, &desc, &dev.interface, &storage);
    try std.testing.expect(!cdc.dtr);
    try std.testing.expectEqual(0, cdc.dtr_drops());

    var setup: usb.types.SetupPacket = .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = @backingInt(ManagementRequestType.SetControlLineState),
        .index = .from(0),
        .length = .from(0),
        .value = .from(1),
    };
    try std.testing.expectEqual(usb.ack, cdc.class_request(&setup));
    try std.testing.expect(cdc.dtr);
    try std.testing.expectEqual(0, cdc.dtr_drops());

    // RTS alone drops DTR. Repeated low requests do not count again.
    for ([_]u16{ 2, 0, 3 }) |value| {
        setup.value = .from(value);
        try std.testing.expectEqual(usb.ack, cdc.class_request(&setup));
    }
    try std.testing.expect(cdc.dtr);
    try std.testing.expectEqual(1, cdc.dtr_drops());
    try std.testing.expectEqual(1, cdc.dtr_drops());

    cdc.dtr_drop_count = std.math.maxInt(u32);
    setup.value = .from(0);
    try std.testing.expectEqual(usb.ack, cdc.class_request(&setup));
    try std.testing.expect(!cdc.dtr);
    try std.testing.expectEqual(0, cdc.dtr_drops());
}

test "CDC discard drops the unread buffer and pending OUT packet" {
    const desc = test_descriptor(64);
    var storage: [128]u8 = undefined;
    var dev: TestDevice = .{ .max_packet_size = 64, .out = "old buffer" };
    var cdc: CDC = undefined;
    cdc.init(.{}, &desc, &dev.interface, &storage);

    const ep = desc.ep_out.endpoint.num;
    var bytes: [16]u8 = undefined;
    cdc.on_rx(ep);
    try std.testing.expectEqual(0, cdc.read(&bytes));
    try std.testing.expectEqual(1, cdc.read(bytes[0..1]));
    dev.out = "pending";
    cdc.on_rx(ep);
    cdc.discard_rx();
    try std.testing.expectEqual(0, cdc.available());
    try std.testing.expectEqual(0, cdc.read(&bytes));

    dev.out = "new session";
    cdc.on_rx(ep);
    try std.testing.expectEqual(0, cdc.read(&bytes));
    const len = cdc.read(&bytes);
    try std.testing.expectEqualStrings("new session", bytes[0..len]);
}

test "full CDC packets terminate with a ZLP before making the endpoint writable" {
    inline for (.{ 64, 512 }) |packet_size| {
        const desc = test_descriptor(packet_size);
        var storage: [2 * packet_size]u8 = undefined;
        var dev: TestDevice = .{ .max_packet_size = packet_size };
        var cdc: CDC = undefined;
        cdc.init(.{}, &desc, &dev.interface, &storage);
        const payload: [packet_size]u8 = @splat(0xa5);
        try std.testing.expectEqual(payload.len, cdc.write(&payload));
        try std.testing.expect(cdc.flush()); // auto-flush already submitted the full packet
        dev.complete(&cdc);
        try std.testing.expectEqual(0, dev.delivered_len);
        try std.testing.expectEqual(@as(?usize, 0), dev.packet_len); // terminating ZLP

        // Queue another payload while the ZLP is outstanding. It must not replace it.
        try std.testing.expectEqual(1, cdc.write(&.{0x5a}));
        try std.testing.expect(!cdc.flush());
        try std.testing.expectEqual(@as(?usize, 0), dev.packet_len);
        dev.complete(&cdc);
        try std.testing.expectEqual(payload.len, dev.delivered_len);
        try std.testing.expect(cdc.flush());
        dev.complete(&cdc);
        try std.testing.expectEqual(payload.len + 1, dev.delivered_len);
        try std.testing.expectEqualSlices(u8, &payload, dev.received[0..payload.len]);
        try std.testing.expectEqual(0x5a, dev.received[payload.len]);
        try std.testing.expectEqualSlices(usize, &.{ packet_size, 0, 1 }, dev.packet_lengths[0..dev.packets]);
        // Empty writes/flushes cannot invent another ZLP after the short final packet.
        try std.testing.expectEqual(0, cdc.write(""));
        try std.testing.expect(cdc.flush());
        try std.testing.expectEqual(@as(?usize, null), dev.packet_len);
    }
}

test "CDC queued data continues a transfer and terminates its final full packet" {
    const desc = test_descriptor(64);
    var storage: [128]u8 = undefined;
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    cdc.init(.{}, &desc, &dev.interface, &storage);
    const payload: [128]u8 = @splat(0x42);
    try std.testing.expectEqual(64, cdc.write(payload[0..64]));
    try std.testing.expectEqual(64, cdc.write(payload[64..]));
    dev.complete(&cdc);
    try std.testing.expectEqual(@as(?usize, null), dev.packet_len); // more data queued: no ZLP yet
    try std.testing.expect(cdc.flush());
    dev.complete(&cdc);
    try std.testing.expectEqual(@as(?usize, 0), dev.packet_len);
    dev.complete(&cdc);
    try std.testing.expectEqual(payload.len, dev.delivered_len);
    try std.testing.expectEqualSlices(u8, &payload, dev.received[0..dev.delivered_len]);
    try std.testing.expectEqualSlices(usize, &.{ 64, 64, 0 }, dev.packet_lengths[0..dev.packets]);
}

test "CDC 1 KiB stream written one packet at a time is delivered without another write" {
    const desc = test_descriptor(64);
    var storage: [128]u8 = undefined;
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    cdc.init(.{}, &desc, &dev.interface, &storage);
    var payload: [1024]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @truncate(i);
    for (0..16) |i| {
        const end = (i + 1) * 64;
        try std.testing.expectEqual(64, cdc.write(payload[i * 64 .. end]));
        // Neither an empty write nor repeated flush can cancel the needed ZLP.
        try std.testing.expectEqual(0, cdc.write(""));
        try std.testing.expect(cdc.flush());
        while (dev.packet_len != null) dev.complete(&cdc);
        try std.testing.expectEqual(end, dev.delivered_len);
    }
    try std.testing.expectEqualSlices(u8, &payload, dev.received[0..dev.delivered_len]);
    try std.testing.expectEqual(32, dev.packets); // sixteen data packets and sixteen ZLPs
}

test "CDC short final packets end transfers without an extra ZLP" {
    const desc = test_descriptor(64);
    for ([_]usize{ 1, 63, 65, 127 }) |len| {
        var storage: [128]u8 = undefined;
        var dev: TestDevice = .{ .max_packet_size = 64 };
        var cdc: CDC = undefined;
        cdc.init(.{}, &desc, &dev.interface, &storage);
        var payload: [127]u8 = undefined;
        for (&payload, 0..) |*byte, i| byte.* = @truncate(i);
        var written: usize = 0;
        while (written < len) {
            const n = cdc.write(payload[written..len]);
            written += n;
            if (n == 0) dev.complete(&cdc);
        }
        while (!cdc.flush()) dev.complete(&cdc);
        while (dev.packet_len != null) dev.complete(&cdc);
        try std.testing.expectEqual(len, dev.delivered_len);
        try std.testing.expectEqualSlices(u8, payload[0..len], dev.received[0..dev.delivered_len]);
        for (dev.packet_lengths[0..dev.packets]) |packet_len|
            try std.testing.expect(packet_len != 0);
        try std.testing.expectEqual(len % 64, dev.packet_lengths[dev.packets - 1]);
    }
}
