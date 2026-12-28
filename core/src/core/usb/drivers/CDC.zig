const std = @import("std");
const microzig = @import("../../../microzig.zig");
const assert = microzig.assert;

const usb = @import("../../usb.zig");
/// The scope this driver logs in and the least verbose level it logs at on the normal
/// path, for a port's log-level rule (`DeviceController.log_paths`).
const driver_log_path: std.log.ScopeLevel = .{ .scope = .usb_cdc, .level = .debug };
const log = std.log.scoped(driver_log_path.scope);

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

/// The `dwDTERate` of the 1200-baud touch: tools that ask a board with a USB bootloader to
/// enter it open the port at this rate and close it. A convention of the Arduino tools'
/// `Touch1200bps` and the bootloaders that answer them, in no USB class specification ("The
/// 1200-baud touch" in docs/design/usb-device.md).
pub const touch_bit_rate: u32 = 1200;

/// How the host closed the port since the image started ("Close record" in
/// docs/design/usb-device.md). Both counts wrap: compare them for equality only.
pub const Closes = struct {
    /// Valid DTR falls: SET_CONTROL_LINE_STATE requests that clear DTR while it is high
    /// (CDC PSTN 1.2, §6.3.12, wValue D0).
    count: u32 = 0,
    /// Those of them made while the line coding's `dwDTERate` (§6.3.11, Table 17) was
    /// `touch_bit_rate`.
    touches: u32 = 0,
};

/// The function's storage in the controller's `driver_alloc`, which outlives every
/// configuration: the close record, then one max-size packet buffer each for OUT and IN.
pub fn Alloc(comptime max_packet_size: usize) type {
    return struct {
        closes: Closes,
        buffers: [2 * max_packet_size]u8,
    };
}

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
    pub const log_path = driver_log_path;

    /// A terminal session's phase (`session`). Retirement happens inside one SETUP
    /// dispatch, so foreground never sees it in progress.
    pub const Phase = enum {
        /// From configuration until the first DTR rise: ordinary stream I/O with DTR low.
        initial,
        /// After a DTR fall: OUT packets are drained and dropped, writes are dropped.
        closed,
        /// After a DTR rise: ordinary stream I/O for the new session.
        open,
        /// The port revoked this configuration (`usb.DeviceInterface.Lifetime`) and the
        /// runtime is waiting to be retired with it. Reads return nothing, writes are
        /// dropped.
        fault,
    };

    /// One observation of the terminal session (`session`).
    pub const Session = struct {
        phase: Phase,
        /// DTR from the host's last valid SET_CONTROL_LINE_STATE (CDC PSTN 1.2,
        /// §6.3.12, wValue D0). Starts low.
        dtr: bool,
        /// Changes at every successful session boundary, and only then. Wraps; compare
        /// for equality only, together with the controller's
        /// `get_configuration_generation()`.
        generation: u32,
        /// No staged byte, IN packet held by the port, or owed or armed terminating
        /// zero-length packet remains in this generation. Not proof of delivery on its
        /// own: a caller that waits for it also checks that the phase still allows I/O and
        /// that the generation did not change.
        tx_idle: bool,

        /// Whether data may flow in this session (Initial or Open).
        pub fn eligible(self: Session) bool {
            return self.phase == .initial or self.phase == .open;
        }
    };

    device: *usb.DeviceInterface,
    descriptor: *const Descriptor,
    line_coding: LineCoding align(4),
    phase: Phase,
    dtr: bool,
    generation: u32,
    /// In the controller's `driver_alloc` (`Alloc`), shared with every runtime before and
    /// after this one. Written only inside SETUP dispatch.
    close_record: *Closes,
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

    /// The current terminal session: phase, DTR, generation and transmit idle.
    pub fn session(self: *const Runtime) Session {
        const phase: Phase = if (self.device.live()) self.phase else .fault;
        return .{
            .phase = phase,
            .dtr = self.dtr,
            .generation = self.generation,
            .tx_idle = self.tx_end == 0 and self.tx_ready.load(.seq_cst) and
                !self.tx_zlp_pending.load(.seq_cst),
        };
    }

    /// A copy of the close record since image start, closes under earlier configurations
    /// and attachments included.
    pub fn closes(self: *const Runtime) Closes {
        return self.close_record.*;
    }

    fn eligible(self: *const Runtime) bool {
        return self.session().eligible();
    }

    pub fn available(self: *@This()) usb.types.PacketLength {
        if (!self.eligible()) return 0;
        return self.rx_end - self.rx_seek;
    }

    pub fn read(self: *@This(), dst: []u8) usize {
        if (!self.eligible()) return 0;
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

    /// Drop unread bytes and the OUT packet already waiting at the endpoint, within the
    /// current session. A session boundary does this itself; this is for a caller that
    /// purges input without one, such as an application-level reset.
    pub fn discard_rx(self: *@This()) void {
        self.rx_seek = self.rx_end;
        _ = self.read(&.{});
        self.rx_seek = self.rx_end;
    }

    /// Counts the bytes taken, not delivered. While the session is Closed or the
    /// configuration is revoked, every byte is taken and dropped.
    pub fn write(self: *@This(), data: []const u8) usize {
        if (!self.eligible()) return data.len;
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
        if (!self.eligible() or self.tx_end == 0)
            return true;

        if (!self.tx_ready.load(.seq_cst))
            return false;
        self.tx_ready.store(false, .seq_cst);
        // Publish before ep_writev: a HAL may report completion before that call returns.
        self.tx_zlp_pending.store(self.tx_end == self.tx_data.len, .seq_cst);

        // The IN endpoint is idle here and `tx_data` is one max-size packet (`init_with_alloc` checked that),
        // so a live endpoint takes all of it. `tx_ready` is true only after `init_with_alloc`, when the
        // controller opens the endpoint and `ep_open` leaves it idle, after a session boundary
        // retired the endpoint, or after the HAL reported the previous packet sent. A port that
        // refuses it has either found a bus reset already latched, which revokes the
        // configuration, or stopped the function for a contract fault. Either way it revoked
        // the lifetime before returning: the submission stays busy and no completion follows.
        const accepted = self.device.ep_writev(
            self.descriptor.ep_in.endpoint.num,
            &.{self.tx_data[0..self.tx_end]},
        );
        assert(accepted == self.tx_end or !self.device.live(), .{});
        self.tx_end = 0;
        return true;
    }

    /// Ends the session at a valid DTR edge and starts the next one in `next` (CDC PSTN
    /// 1.2, §6.3.12). Staged data, unread OUT data and its readiness, and any deferred
    /// flush or terminating ZLP are abandoned; the port retires the bulk pair, OUT first
    /// with a fresh listen and then IN. On success the next generation starts with empty
    /// buffers and an idle IN endpoint.
    fn retire(self: *@This(), next: Phase) usb.DeviceInterface.RetireError!void {
        self.rx_seek = 0;
        self.rx_end = 0;
        self.rx_ready.store(false, .seq_cst);
        self.tx_end = 0;
        self.tx_ready.store(false, .seq_cst);
        self.tx_zlp_pending.store(false, .seq_cst);
        // Until both directions are retired no data is eligible. A failure leaves the
        // runtime to be retired with its configuration.
        self.phase = .fault;
        try self.device.ep_retire(self.descriptor.ep_out.endpoint, @intCast(self.rx_data.len));
        try self.device.ep_retire(self.descriptor.ep_in.endpoint, null);
        self.tx_ready.store(true, .seq_cst);
        self.generation +%= 1;
        self.dtr = next == .open;
        self.phase = next;
    }

    // *** USB driver interface below ***

    /// The controller's storage for this function at image start: no close yet.
    pub fn initial_alloc(comptime A: type) A {
        return .{ .closes = .{}, .buffers = undefined };
    }

    /// Called when the host selects a configuration, with this function's field of the
    /// controller's `driver_alloc`, an `*Alloc(max_packet_size)`. The runtime keeps the
    /// close record there and never resets it.
    pub fn init_with_alloc(
        self: *Runtime,
        _: Driver,
        descriptor: *const Descriptor,
        device: *usb.DeviceInterface,
        alloc: anytype,
    ) void {
        comptime if (@TypeOf(alloc) != *Alloc(@divExact(alloc.buffers.len, 2)))
            @compileError("CDC needs its driver allocation, got " ++ @typeName(@TypeOf(alloc)));
        const data: []u8 = &alloc.buffers;
        const len_half = @divExact(data.len, 2);
        // `driver_info` asks for two max-size packets (`Alloc`). `ep_readv` needs a buffer that
        // fits a whole packet, and `flush` relies on a tx buffer of one packet.
        assert(len_half == descriptor.ep_in.max_packet_size.native(), .{});
        assert(len_half == descriptor.ep_out.max_packet_size.native(), .{});
        // Session boundaries retire the bulk pair through the port.
        assert(device.vtable.ep_retire != null, .{});
        self.* = .{
            .device = device,
            .descriptor = descriptor,
            .line_coding = .init,
            .phase = .initial,
            .dtr = false,
            .generation = 0,
            .close_record = &alloc.closes,
            .notifi_ready = .init(true),

            // The allocation's `buffers` are split in half for rx and tx data.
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

    // These field names are matched (at comptime) to the field names in the descriptor returned from
    // `create` when binding the endpoints.
    pub const handlers: usb.DriverHandlers(Descriptor, @This()) = .{
        .ep_notifi = on_notifi_ready,
        .ep_out = on_rx,
        .ep_in = on_tx_ready,
    };

    /// Handle class-specific SETUP requests where recipient=Interface
    /// Called by DeviceController when the interface number matches this driver.
    /// A DTR edge can end with the configuration revoked (`usb.DeviceInterface.RetireError`).
    pub fn class_request(self: *@This(), setup: *const usb.types.SetupPacket) usb.DeviceInterface.RetireError!?[]const u8 {
        const mgmt_request: ManagementRequestType = @fromBackingInt(setup.request);
        log.debug("cdc setup: {any} {} {}", .{ mgmt_request, setup.length.native(), setup.value.native() });

        return switch (mgmt_request) {
            .SetLineCoding => if (setup.length.native() == class_data_len) usb.ack else usb.nak,
            .GetLineCoding => std.mem.asBytes(&self.line_coding),
            .SetControlLineState => try self.set_control_line_state(setup),
            .SendBreak => usb.ack,
            else => usb.nak,
        };
    }

    /// SET_CONTROL_LINE_STATE: a class OUT request to the communication interface with no
    /// data stage (CDC PSTN 1.2, §6.3.12). Only a change of DTR (wValue D0) is a session
    /// edge. RTS and a repeated DTR level change nothing.
    fn set_control_line_state(self: *@This(), setup: *const usb.types.SetupPacket) usb.DeviceInterface.RetireError!?[]const u8 {
        if (setup.request_type.direction != .out or setup.length.native() != 0 or
            setup.index.native() != self.descriptor.itf_notifi.interface_number)
            return usb.nak;
        const level = setup.value.native() & 1 != 0;
        if (level == self.dtr) return usb.ack;
        if (!level) {
            // Record the close first: the retirement can end the configuration, and the
            // close is still one the device observed.
            self.close_record.count +%= 1;
            if (self.line_coding.bit_rate.native() == touch_bit_rate) self.close_record.touches +%= 1;
            try self.retire(.closed);
        } else if (self.phase == .initial and self.device.retire_by_detach) {
            // Initial began with this configuration: after the previous session's detach,
            // or, on a controller that retired that session in place, after a
            // SET_CONFIGURATION, whose configuration retirement emptied the endpoints. The
            // pre-DTR stream is already this session's own.
            self.dtr = true;
            self.phase = .open;
        } else {
            try self.retire(.open);
        }
        return usb.ack;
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
        switch (self.session().phase) {
            .initial, .open => {},
            // Drain and drop the packet, and listen again at once.
            .closed => {
                _ = self.device.ep_readv(ep_num, &.{self.rx_data});
                self.device.ep_listen(ep_num, @intCast(self.rx_data.len));
                return;
            },
            .fault => return,
        }
        if (self.rx_ready.load(.seq_cst))
            log.warn("{s}({t}) called before buffer was consumed", .{ "on_rx", ep_num });
        self.rx_ready.store(true, .seq_cst);
    }

    pub fn on_tx_ready(self: *@This(), ep_num: usb.types.Endpoint.Num) void {
        // A Closed session owns no data IN packet: its boundary retired the last one.
        if (!self.eligible()) return;
        if (self.tx_ready.load(.seq_cst))
            log.warn("{s}({t}) called before buffer was consumed", .{ "on_tx_ready", ep_num });
        if (self.tx_zlp_pending.swap(false, .seq_cst)) {
            // USB 2.0, 5.8.3: terminate a max-packet-aligned bulk transfer whose length
            // is not known to the host. Keep ownership until the ZLP's own completion;
            // otherwise a foreground flush could overwrite it with the next payload. A
            // zero return cannot tell acceptance from refusal: a port that refused it
            // revoked the lifetime first, and the submission stays busy.
            _ = self.device.ep_writev(ep_num, &.{""});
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
        .Alloc = Alloc(device_capabilities.max_packet_size),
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
        (try cdc.class_request(&setup)).?,
    );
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
    /// Listens armed on the OUT endpoint and not yet completed or retired.
    listens: usize = 0,
    /// `ep_retire` calls, in order, and the call that fails with `retire_error`.
    retired: [8]usb.types.Endpoint = undefined,
    retire_calls: usize = 0,
    retire_fail_call: usize = 0,
    retire_error: ?usb.DeviceInterface.RetireError = null,
    /// The next `ep_writev` finds a bus reset latched: it takes nothing and revokes.
    reset_latched: bool = false,

    const vtable: usb.DeviceInterface.VTable = .{
        .ep_writev = ep_writev,
        .ep_readv = ep_readv,
        .ep_listen = ep_listen,
        .ep_open = ep_open,
        .ep_retire = ep_retire,
        .set_address = set_address,
    };

    fn from(itf: *usb.DeviceInterface) *TestDevice {
        return @fieldParentPtr("interface", itf);
    }

    fn ep_writev(itf: *usb.DeviceInterface, _: usb.types.Endpoint.Num, data: []const []const u8) usb.types.PacketLength {
        const self = from(itf);
        if (self.reset_latched) {
            itf.revoke(.unavailable);
            return 0;
        }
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
        const self = from(itf);
        const len = self.out.len;
        @memcpy(data[0][0..len], self.out);
        self.out = &.{};
        return @intCast(len);
    }
    fn ep_listen(itf: *usb.DeviceInterface, _: usb.types.Endpoint.Num, _: usb.types.PacketLength) void {
        from(itf).listens += 1;
    }
    fn ep_open(_: *usb.DeviceInterface, _: *const usb.descriptor.Endpoint) void {}
    fn set_address(_: *usb.DeviceInterface, _: u7) void {}

    fn ep_retire(itf: *usb.DeviceInterface, ep: usb.types.Endpoint, replacement: ?usb.types.PacketLength) usb.DeviceInterface.RetireError!void {
        const self = from(itf);
        self.retired[self.retire_calls] = ep;
        self.retire_calls += 1;
        if (self.retire_calls == self.retire_fail_call) return self.retire_error.?;
        if (ep.dir == .out) {
            // Every old packet and listen goes; one empty listen of the given length stays.
            std.debug.assert(replacement != null);
            self.out = &.{};
            self.listens = 1;
        } else {
            std.debug.assert(replacement == null);
            self.packet_len = null;
        }
    }

    /// Configures `cdc` with its endpoints open, as the controller does.
    fn start(self: *TestDevice, cdc: *CDC, desc: *const Descriptor, alloc: anytype) void {
        for ([_]usb.types.Endpoint{ desc.ep_notifi.endpoint, desc.ep_out.endpoint, desc.ep_in.endpoint }) |ep|
            self.interface.opened.set(ep, true);
        cdc.init_with_alloc(.{}, desc, &self.interface, alloc);
    }

    /// The host sends `data` into the armed listen.
    fn send_out(self: *TestDevice, cdc: *CDC, data: []const u8) void {
        std.debug.assert(self.listens == 1);
        self.listens = 0;
        self.out = data;
        cdc.on_rx(cdc.descriptor.ep_out.endpoint.num);
    }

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

fn line_state(cdc: *const CDC, value: u16) usb.types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = @backingInt(ManagementRequestType.SetControlLineState),
        .value = .from(value),
        .index = .from(cdc.descriptor.itf_notifi.interface_number),
        .length = .from(0),
    };
}

fn set_line_state(cdc: *CDC, value: u16) !void {
    try std.testing.expectEqual(usb.ack, try cdc.class_request(&line_state(cdc, value)));
}

fn test_alloc(comptime packet_size: usize) Alloc(packet_size) {
    return CDC.initial_alloc(Alloc(packet_size));
}

/// SET_LINE_CODING with `bit_rate`, its data stage handed over as a device with
/// `control_out_data` does.
fn set_bit_rate(cdc: *CDC, bit_rate: u32) !void {
    var coding: LineCoding = .init;
    coding.bit_rate = .from(bit_rate);
    const setup: usb.types.SetupPacket = .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = @backingInt(ManagementRequestType.SetLineCoding),
        .value = .from(0),
        .index = .from(cdc.descriptor.itf_notifi.interface_number),
        .length = .from(CDC.class_data_len),
    };
    try std.testing.expectEqual(usb.ack, try cdc.class_request(&setup));
    try std.testing.expect(cdc.class_data(&setup, std.mem.asBytes(&coding)));
}

test "SET_CONTROL_LINE_STATE records DTR from wValue bit 0, and RTS and repeats are inert" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);
    try std.testing.expectEqual(CDC.Phase.initial, cdc.session().phase);
    try std.testing.expect(!cdc.session().dtr);

    // Initial low DTR with RTS changes and a repeated low level keeps the stream.
    for ([_]u16{ 0b10, 0b00, 0b10 }) |value| try set_line_state(&cdc, value);
    try std.testing.expectEqual(0, dev.retire_calls);
    try std.testing.expectEqual(CDC.Phase.initial, cdc.session().phase);
    const initial = cdc.session().generation;

    try set_line_state(&cdc, 0b11); // DTR and RTS
    try std.testing.expect(cdc.session().dtr);
    try std.testing.expectEqual(CDC.Phase.open, cdc.session().phase);
    const opened = cdc.session().generation;
    try std.testing.expect(opened != initial);
    for ([_]u16{ 0b01, 0b11 }) |value| try set_line_state(&cdc, value);
    try std.testing.expectEqual(opened, cdc.session().generation);

    try set_line_state(&cdc, 0b10); // RTS only: DTR falls
    try std.testing.expect(!cdc.session().dtr);
    try std.testing.expectEqual(CDC.Phase.closed, cdc.session().phase);
    try std.testing.expect(cdc.session().generation != opened);
}

test "SET_CONTROL_LINE_STATE refuses a data stage, IN direction or the data interface without an edge" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);

    var malformed = [_]usb.types.SetupPacket{ line_state(&cdc, 1), line_state(&cdc, 1), line_state(&cdc, 1) };
    malformed[0].length = .from(1);
    malformed[1].request_type.direction = .in;
    malformed[2].index = .from(desc.itf_data.interface_number);
    for (&malformed) |*setup| try std.testing.expectEqual(usb.nak, try cdc.class_request(setup));
    try std.testing.expectEqual(0, dev.retire_calls);
    try std.testing.expect(!cdc.session().dtr);
    try std.testing.expectEqual(CDC.Phase.initial, cdc.session().phase);
}

test "a DTR rise retires pre-DTR data and an in-flight packet in place, OUT first" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);

    var bytes: [16]u8 = undefined;
    // An unread, partly read buffer and a reported packet behind it.
    dev.send_out(&cdc, "pre-DTR input");
    try std.testing.expectEqual(0, cdc.read(&bytes));
    try std.testing.expectEqual(3, cdc.read(bytes[0..3]));
    dev.send_out(&cdc, "queued input");
    // An armed IN packet and staged bytes behind it.
    try std.testing.expectEqual(5, cdc.write("first"));
    try std.testing.expect(cdc.flush());
    try std.testing.expectEqual(6, cdc.write("staged"));

    try set_line_state(&cdc, 1);
    try std.testing.expectEqual(2, dev.retire_calls);
    try std.testing.expectEqual(desc.ep_out.endpoint, dev.retired[0]);
    try std.testing.expectEqual(desc.ep_in.endpoint, dev.retired[1]);
    try std.testing.expectEqual(1, dev.listens);
    try std.testing.expectEqual(@as(?usize, null), dev.packet_len);
    try std.testing.expectEqual(0, cdc.available());
    try std.testing.expectEqual(0, cdc.read(&bytes));
    try std.testing.expect(cdc.session().tx_idle);

    // The new session's data alone flows, and its own IN starts at once.
    dev.send_out(&cdc, "new");
    try std.testing.expectEqual(0, cdc.read(&bytes));
    try std.testing.expectEqualStrings("new", bytes[0..cdc.read(&bytes)]);
    try std.testing.expectEqual(5, cdc.write("fresh"));
    try std.testing.expect(cdc.flush());
    dev.complete(&cdc);
    try std.testing.expectEqualStrings("fresh", dev.received[0..dev.delivered_len]);
}

test "a closed session drains OUT and drops writes until the next rise retires the rest" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);
    try set_line_state(&cdc, 1);
    const open = cdc.session().generation;

    var bytes: [16]u8 = undefined;
    dev.send_out(&cdc, "old unread");
    try set_line_state(&cdc, 0);
    try std.testing.expectEqual(4, dev.retire_calls);
    const closed = cdc.session();
    try std.testing.expectEqual(CDC.Phase.closed, closed.phase);
    try std.testing.expect(closed.generation != open);
    try std.testing.expect(!closed.eligible());
    try std.testing.expectEqual(0, cdc.read(&bytes));

    // A late old OUT is consumed and the endpoint listens again at once, ZLP included.
    for ([_][]const u8{ "late old", "" }) |late| {
        dev.send_out(&cdc, late);
        try std.testing.expectEqual(1, dev.listens);
        try std.testing.expectEqual(0, cdc.available());
    }
    // Writes are taken whole and dropped; nothing reaches the endpoint.
    try std.testing.expectEqual(9, cdc.write("discarded"));
    try std.testing.expect(cdc.flush());
    try std.testing.expectEqual(0, dev.packets);
    try std.testing.expect(cdc.session().tx_idle);

    // An old packet the HAL holds when the rise comes is retired by it.
    dev.listens = 0;
    dev.out = "old held by HAL";
    try set_line_state(&cdc, 1);
    try std.testing.expect(cdc.session().generation != closed.generation);
    try std.testing.expectEqual(0, cdc.read(&bytes));
    dev.send_out(&cdc, "B");
    try std.testing.expectEqual(0, cdc.read(&bytes));
    try std.testing.expectEqualStrings("B", bytes[0..cdc.read(&bytes)]);
}

test "a DTR fall retires a full packet's owed ZLP and the next session terminates its own" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);
    try set_line_state(&cdc, 1);
    const full: [64]u8 = @splat(0xa5);
    try std.testing.expectEqual(64, cdc.write(&full));
    try std.testing.expect(!cdc.session().tx_idle);

    try set_line_state(&cdc, 0);
    try std.testing.expect(cdc.session().tx_idle);
    // The old packet's completion never comes; the next session starts idle.
    try set_line_state(&cdc, 1);
    try std.testing.expectEqual(64, cdc.write(&full));
    dev.complete(&cdc);
    try std.testing.expectEqual(@as(?usize, 0), dev.packet_len);
    try std.testing.expect(!cdc.session().tx_idle);
    dev.complete(&cdc);
    try std.testing.expect(cdc.session().tx_idle);
    try std.testing.expectEqualSlices(usize, &.{ 64, 64, 0 }, dev.packet_lengths[0..dev.packets]);
}

test "a controller that retires by detach keeps the first session's stream and detaches at the fall" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64, .retire_fail_call = 1, .retire_error = error.Detached };
    dev.interface.retire_by_detach = true;
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);

    var bytes: [16]u8 = undefined;
    dev.send_out(&cdc, "pre-DTR");
    const initial = cdc.session().generation;
    try set_line_state(&cdc, 1);
    try std.testing.expectEqual(0, dev.retire_calls);
    try std.testing.expectEqual(CDC.Phase.open, cdc.session().phase);
    try std.testing.expectEqual(initial, cdc.session().generation);
    try std.testing.expectEqual(0, cdc.read(&bytes));
    try std.testing.expectEqualStrings("pre-DTR", bytes[0..cdc.read(&bytes)]);

    try std.testing.expectError(error.Detached, cdc.class_request(&line_state(&cdc, 0)));
    try std.testing.expectEqual(1, dev.retire_calls);
    try std.testing.expectEqual(usb.DeviceInterface.Lifetime.detached, dev.interface.lifetime);
    try std.testing.expectEqual(CDC.Phase.fault, cdc.session().phase);
}

test "a controller that can retire by detach but retires a fall in place retires the rise from Closed" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    dev.interface.retire_by_detach = true;
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);
    try set_bit_rate(&cdc, touch_bit_rate);
    try set_line_state(&cdc, 1);
    try std.testing.expectEqual(0, dev.retire_calls);

    // The fall retires in place and is a close, a touch at this rate.
    try set_line_state(&cdc, 0);
    try std.testing.expectEqual(2, dev.retire_calls);
    try std.testing.expectEqual(CDC.Phase.closed, cdc.session().phase);
    try std.testing.expectEqual(Closes{ .count = 1, .touches = 1 }, cdc.closes());
    const closed = cdc.session().generation;

    // The rise from Closed is a session edge like any other: an old packet the HAL
    // holds is retired by it.
    var bytes: [16]u8 = undefined;
    dev.listens = 0;
    dev.out = "old held by HAL";
    try set_line_state(&cdc, 1);
    try std.testing.expectEqual(4, dev.retire_calls);
    try std.testing.expectEqual(desc.ep_out.endpoint, dev.retired[2]);
    try std.testing.expectEqual(desc.ep_in.endpoint, dev.retired[3]);
    try std.testing.expectEqual(CDC.Phase.open, cdc.session().phase);
    try std.testing.expect(cdc.session().generation != closed);
    dev.send_out(&cdc, "B");
    try std.testing.expectEqual(0, cdc.read(&bytes));
    try std.testing.expectEqualStrings("B", bytes[0..cdc.read(&bytes)]);
}

test "a retirement that loses the configuration leaves no data eligible" {
    const desc = test_descriptor(64);
    inline for (.{ 1, 2 }) |fail_call| {
        var storage = test_alloc(64);
        var dev: TestDevice = .{ .max_packet_size = 64, .retire_fail_call = fail_call, .retire_error = error.Unavailable };
        var cdc: CDC = undefined;
        dev.start(&cdc, &desc, &storage);
        dev.send_out(&cdc, "old");
        try std.testing.expectEqual(3, cdc.write("old"));
        try std.testing.expectError(error.Unavailable, cdc.class_request(&line_state(&cdc, 1)));
        try std.testing.expectEqual(fail_call, dev.retire_calls);
        const after = cdc.session();
        try std.testing.expectEqual(CDC.Phase.fault, after.phase);
        try std.testing.expect(!after.dtr);
        var bytes: [8]u8 = undefined;
        try std.testing.expectEqual(0, cdc.read(&bytes));
        try std.testing.expectEqual(0, cdc.available());
        try std.testing.expectEqual(3, cdc.write("new"));
        try std.testing.expect(cdc.flush());
        try std.testing.expectEqual(0, dev.packets);
    }
}

test "a submission that finds a bus reset leaves the class busy without a completion" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);

    // Foreground flush: the port takes nothing and revokes the configuration.
    dev.reset_latched = true;
    try std.testing.expectEqual(5, cdc.write("lost!"));
    try std.testing.expect(cdc.flush());
    try std.testing.expectEqual(CDC.Phase.fault, cdc.session().phase);
    try std.testing.expect(!cdc.session().tx_idle);
    try std.testing.expectEqual(0, dev.packets);

    // A terminating ZLP from a completion: zero is not taken as acceptance.
    var storage2 = test_alloc(64);
    var dev2: TestDevice = .{ .max_packet_size = 64 };
    var cdc2: CDC = undefined;
    dev2.start(&cdc2, &desc, &storage2);
    const full: [64]u8 = @splat(1);
    try std.testing.expectEqual(64, cdc2.write(&full));
    dev2.reset_latched = true;
    dev2.complete(&cdc2);
    try std.testing.expect(!dev2.interface.live());
    try std.testing.expectEqual(1, dev2.packets);
    try std.testing.expect(!cdc2.session().tx_idle);
}

test "full CDC packets terminate with a ZLP before making the endpoint writable" {
    inline for (.{ 64, 512 }) |packet_size| {
        const desc = test_descriptor(packet_size);
        var storage = test_alloc(packet_size);
        var dev: TestDevice = .{ .max_packet_size = packet_size };
        var cdc: CDC = undefined;
        dev.start(&cdc, &desc, &storage);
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
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);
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
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);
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
        var storage = test_alloc(64);
        var dev: TestDevice = .{ .max_packet_size = 64 };
        var cdc: CDC = undefined;
        dev.start(&cdc, &desc, &storage);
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

test "a DTR fall from Open counts a close, and a touch when the rate is the touch rate" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);
    try std.testing.expectEqual(Closes{}, cdc.closes());

    try set_bit_rate(&cdc, touch_bit_rate);
    try set_line_state(&cdc, 1);
    try std.testing.expectEqual(Closes{}, cdc.closes());
    try set_line_state(&cdc, 0);
    try std.testing.expectEqual(Closes{ .count = 1, .touches = 1 }, cdc.closes());

    try set_bit_rate(&cdc, 115_200);
    try set_line_state(&cdc, 1);
    try set_line_state(&cdc, 0);
    try std.testing.expectEqual(Closes{ .count = 2, .touches = 1 }, cdc.closes());
}

test "RTS changes, a repeated low level and a rejected request record no close" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);
    try set_bit_rate(&cdc, touch_bit_rate);

    // Low from the start: RTS changes and repeats of the low level.
    for ([_]u16{ 0b10, 0b00, 0b10, 0b00 }) |value| try set_line_state(&cdc, value);
    try std.testing.expectEqual(Closes{}, cdc.closes());

    // Open, then RTS changes and repeats of the high level.
    for ([_]u16{ 0b01, 0b11, 0b01, 0b01 }) |value| try set_line_state(&cdc, value);
    try std.testing.expectEqual(Closes{}, cdc.closes());

    // Requests that would clear DTR but are refused.
    var malformed = [_]usb.types.SetupPacket{ line_state(&cdc, 0), line_state(&cdc, 0), line_state(&cdc, 0) };
    malformed[0].length = .from(1);
    malformed[1].request_type.direction = .in;
    malformed[2].index = .from(desc.itf_data.interface_number);
    for (&malformed) |*setup| try std.testing.expectEqual(usb.nak, try cdc.class_request(setup));
    try std.testing.expect(cdc.session().dtr);
    try std.testing.expectEqual(Closes{}, cdc.closes());

    // One fall, made by clearing DTR while RTS changes, then low again and again.
    for ([_]u16{ 0b10, 0b00, 0b10 }) |value| try set_line_state(&cdc, value);
    try std.testing.expectEqual(Closes{ .count = 1, .touches = 1 }, cdc.closes());
}

test "a DTR fall whose retirement loses the configuration is still a close" {
    const desc = test_descriptor(64);
    const Case = struct { detach: bool, fail_call: usize, err: usb.DeviceInterface.RetireError };
    // A detach controller's fall stops at its first `ep_retire`; an in-place one loses
    // the configuration at the fall's second, after the rise's two.
    for ([_]Case{
        .{ .detach = true, .fail_call = 1, .err = error.Detached },
        .{ .detach = false, .fail_call = 4, .err = error.Unavailable },
    }) |case| {
        var storage = test_alloc(64);
        var dev: TestDevice = .{ .max_packet_size = 64, .retire_fail_call = case.fail_call, .retire_error = case.err };
        dev.interface.retire_by_detach = case.detach;
        var cdc: CDC = undefined;
        dev.start(&cdc, &desc, &storage);
        try set_bit_rate(&cdc, touch_bit_rate);
        try set_line_state(&cdc, 1);
        try std.testing.expectError(case.err, cdc.class_request(&line_state(&cdc, 0)));
        try std.testing.expectEqual(case.fail_call, dev.retire_calls);
        try std.testing.expectEqual(CDC.Phase.fault, cdc.session().phase);
        try std.testing.expectEqual(Closes{ .count = 1, .touches = 1 }, cdc.closes());
    }
}

test "a new runtime bound to the same allocation keeps the close record" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);
    try set_bit_rate(&cdc, touch_bit_rate);
    try set_line_state(&cdc, 1);
    try set_line_state(&cdc, 0);

    var next: CDC = undefined;
    dev.start(&next, &desc, &storage);
    try std.testing.expectEqual(LineCoding.init.bit_rate.native(), next.line_coding.bit_rate.native());
    try std.testing.expectEqual(CDC.Phase.initial, next.session().phase);
    try std.testing.expectEqual(Closes{ .count = 1, .touches = 1 }, next.closes());
}

test "both close counts wrap" {
    const desc = test_descriptor(64);
    var storage = test_alloc(64);
    const max = std.math.maxInt(u32);
    storage.closes = .{ .count = max, .touches = max };
    var dev: TestDevice = .{ .max_packet_size = 64 };
    var cdc: CDC = undefined;
    dev.start(&cdc, &desc, &storage);
    try set_bit_rate(&cdc, touch_bit_rate);
    try set_line_state(&cdc, 1);
    try set_line_state(&cdc, 0);
    try std.testing.expectEqual(Closes{ .count = 0, .touches = 0 }, cdc.closes());
}
