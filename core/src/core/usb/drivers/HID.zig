const std = @import("std");
const usb = @import("../../usb.zig");
const assert = std.debug.assert;
const log = std.log.scoped(.usb_hid_int_driver);

const Driver = @This();

const ClassCode = usb.types.ClassSubclassProtocol.ClassCode.HID;

subclass: ClassCode.Subclass(),
protocol: ClassCode.Protocol(),
itf_string: []const u8 = "",
poll_interval: u8,
country_code: usb.descriptor.HID.CountryCode = .NotSupported,
report: usb.HID_report.Finalized,
pub const Descriptor = extern struct {
    const desc = usb.descriptor;

    interface: desc.Interface,
    hid: desc.HID,
    ep_out: desc.Endpoint,
    ep_in: desc.Endpoint,
};

fn has_boot_keyboard_layout(report: usb.HID_report.Finalized) bool {
    const boot_report = usb.HID_report.Finalized.boot_keyboard;
    return @sizeOf(report.in) == @sizeOf(boot_report.in) and @sizeOf(report.out) == @sizeOf(boot_report.out) and
        std.mem.eql(u8, report.descriptor, boot_report.descriptor);
}

/// HID driver with an IN and OUT endpoint.
pub fn Runtime(report: usb.HID_report.Finalized) type {
    const boot_layout = has_boot_keyboard_layout(report);
    const output_reports = comptime report.output_reports();
    return struct {
        pub const ReportIn = report.in;
        pub const ReportOut = report.out;

        pub const RequestType = enum(u8) {
            GetReport = 0x01,
            GetIdle = 0x02,
            GetProtocol = 0x03,
            SetReport = 0x09,
            SetIdle = 0x0a,
            SetProtocol = 0x0b,
            _,
        };

        pub const handlers: usb.DriverHandlers(Descriptor, @This()) = .{
            .ep_in = on_tx_ready,
            .ep_out = on_rx,
        };

        pub const class_data_len = output_reports.max_wire_len;

        device: *usb.DeviceInterface,
        descriptor: *const Descriptor,
        packet_buffer: ?[]u8,
        tx_ready: std.atomic.Value(bool),
        rx_ready: std.atomic.Value(bool),
        output: [class_data_len]u8,
        output_len: u16,
        // Keep assembly separate from the last published report, which either pipe can update.
        out_partial: [class_data_len]u8,
        out_partial_len: u16,

        pub fn init(
            self: *@This(),
            comptime options: Driver,
            descriptor: *const Descriptor,
            device: *usb.DeviceInterface,
        ) void {
            self.init_runtime(options, descriptor, device, null);
        }

        /// Hook for Configuration.init. The controller owns this buffer for the configured
        /// lifetime and sizes it to the device's maximum packet capacity, so a HAL that
        /// returns the copied length cannot hide an overlength packet.
        pub const init_with_alloc = init_runtime;

        fn init_runtime(
            self: *@This(),
            _: Driver,
            descriptor: *const Descriptor,
            device: *usb.DeviceInterface,
            packet_buffer: ?[]u8,
        ) void {
            log.debug("init", .{});
            self.* = .{
                .device = device,
                .descriptor = descriptor,
                .packet_buffer = packet_buffer,
                .tx_ready = .init(true),
                .rx_ready = .init(false),
                .output = if (boot_layout) @splat(0) else undefined,
                .output_len = 0,
                .out_partial = undefined,
                .out_partial_len = 0,
            };
            device.ep_listen(
                descriptor.ep_out.endpoint.num,
                @intCast(descriptor.ep_out.max_packet_size.native()),
            );
        }

        pub fn class_request(self: *@This(), setup: *const usb.types.SetupPacket) ?[]const u8 {
            log.debug("class_request {any}", .{setup});
            switch (setup.request_type.type) {
                .class => {
                    const hid_request_type: RequestType = @fromBackingInt(setup.request);
                    switch (hid_request_type) {
                        .SetIdle => {
                            // TODO: https://github.com/ZigEmbeddedGroup/microzig/issues/454
                            // The host is attempting to limit bandwidth by requesting that
                            // the device only return report data when its values actually change,
                            // or when the specified duration elapses. In practice, the device can
                            // still send reports as often as it wants, but for completeness this
                            // should be implemented eventually.
                            //
                            return usb.ack;
                        },
                        .SetProtocol => {
                            // TODO: https://github.com/ZigEmbeddedGroup/microzig/issues/454
                            // The device should switch the format of its reports from the boot
                            // keyboard/mouse protocol to the format described in its report descriptor,
                            // or vice versa.
                            //
                            // For now, this request is ACKed without doing anything; in practice,
                            // the OS will request the report protocol anyway, so usually only one format is needed.
                            // Unless the report format matches the boot protocol exactly (see ReportDescriptorKeyboard),
                            // our device might not work in a limited BIOS environment.
                            //
                            return usb.ack;
                        },
                        else => {},
                    }
                },
                else => {},
            }
            if (setup.request_type.type == .standard and setup.request == @backingInt(usb.types.SetupRequest.get_descriptor)) {
                const hid_desc_type: usb.descriptor.HID.CsType = @fromBackingInt(@intCast(setup.value.native() >> 8));
                if (hid_desc_type == .HID)
                    return std.mem.asBytes(&self.descriptor.hid)
                else if (hid_desc_type == .Report)
                    return report.descriptor;
            }
            if (setup.request_type.type != .class or setup.request_type.recipient != .interface or
                setup.index.native() != self.descriptor.interface.interface_number) return usb.nak;
            const value = setup.value.native();
            const len = setup.length.native();
            const direction = setup.request_type.direction;
            const request: RequestType = @fromBackingInt(setup.request);
            if (request == .SetReport) {
                // HID 1.11 Appendix G requires SET_REPORT(Output) even with interrupt OUT.
                const id: u8 = @truncate(value);
                const wire_len = output_reports.wire_lengths[id];
                if (direction != .out or value >> 8 != 2 or wire_len == 0 or len != wire_len)
                    return usb.nak;
                return usb.ack;
            }

            return usb.nak;
        }

        pub fn class_data(self: *@This(), setup: *const usb.types.SetupPacket, data: []const u8) bool {
            if (setup.request != @backingInt(RequestType.SetReport) or data.len == 0) return false;
            const id = output_report_id(data[0]);
            if (id != @as(u8, @truncate(setup.value.native())) or data.len != output_reports.wire_lengths[id])
                return false;
            self.publish_output(data);
            return true;
        }

        fn publish_output(self: *@This(), data: []const u8) void {
            @memcpy(self.output[0..data.len], data);
            self.output_len = @intCast(data.len);
            self.rx_ready.store(true, .seq_cst);
        }

        fn output_report_id(first_byte: u8) u8 {
            return if (output_reports.numbered) first_byte else 0;
        }

        pub fn on_tx_ready(self: *@This(), ep: usb.types.Endpoint.Num) void {
            log.debug("tx ready ({t})", .{ep});
            self.tx_ready.store(true, .seq_cst);
        }

        /// Opt in to retiring pending OUT completions on halt clear, then reset report framing.
        pub fn on_out_endpoint_reset(self: *@This(), ep: usb.types.Endpoint.Num) void {
            if (ep == self.descriptor.ep_out.endpoint.num) self.out_partial_len = 0;
        }

        pub fn on_rx(self: *@This(), ep: usb.types.Endpoint.Num) void {
            log.debug("rx ({t})", .{ep});
            if (self.packet_buffer) |packet| {
                self.read_output_packet(ep, packet);
            } else {
                self.read_output_without_alloc(ep);
            }
        }

        noinline fn read_output_without_alloc(self: *@This(), ep: usb.types.Endpoint.Num) void {
            // USB 2.0 §5.7.3 caps interrupt packet payloads at 1024 bytes.
            var packet: [1024]u8 = undefined;
            self.read_output_packet(ep, &packet);
        }

        fn read_output_packet(self: *@This(), ep: usb.types.Endpoint.Num, packet: []u8) void {
            const len = self.device.ep_readv(ep, &.{packet});
            const packet_size = self.descriptor.ep_out.max_packet_size.native();
            self.device.ep_listen(ep, @intCast(packet_size));

            if (comptime class_data_len == 0) return;
            const offset = self.out_partial_len;
            self.out_partial_len = 0;
            if (len == 0 or len > packet_size or len > packet.len) return;

            // HID 1.11 §8.4 allows a report to span packets. Only the first packet has an ID.
            const id = output_report_id(if (offset == 0) packet[0] else self.out_partial[0]);
            const remaining = output_reports.wire_lengths[id] - offset;
            if (len > remaining or (len < packet_size and len != remaining)) {
                log.debug("discarding invalid output packet of {} bytes", .{len});
                return;
            }

            if (offset == 0 and len == remaining) {
                self.publish_output(packet[0..len]);
                return;
            }

            const end = offset + len;
            @memcpy(self.out_partial[offset..end], packet[0..len]);
            if (len == remaining)
                self.publish_output(self.out_partial[0..end])
            else
                self.out_partial_len = end;
        }

        /// Returns true when the whole input report is queued.
        pub fn send_report(self: *@This(), rep: *const ReportIn) bool {
            const bytes = std.mem.asBytes(rep);
            if (bytes.len == 0) return false;
            if (!self.tx_ready.load(.seq_cst)) return false;

            self.tx_ready.store(false, .seq_cst);

            const len = self.device.ep_writev(
                self.descriptor.ep_in.endpoint.num,
                &.{bytes},
            );

            // A rejected nonempty write has no completion to restore readiness.
            // A partial write still owns the endpoint until its IN completion.
            if (len == 0) self.tx_ready.store(true, .seq_cst);
            log.debug("queued {} of {} report bytes", .{ len, bytes.len });
            if (len != bytes.len) return false;
            return true;
        }

        /// Returns the latest unread report when its wire length matches `ReportOut`.
        /// Reports of other lengths remain available through `receive_report_bytes`.
        pub fn receive_report(self: *@This()) ?ReportOut {
            if (self.output_len != @sizeOf(ReportOut)) return null;
            const bytes = self.receive_report_bytes() orelse return null;
            var report_out: ReportOut = undefined;
            @memcpy(std.mem.asBytes(&report_out), bytes);
            return report_out;
        }

        /// Consumes the latest unread valid report from either pipe and returns its wire bytes,
        /// including the leading report ID when present. The slice is valid until the next
        /// valid output report or the end of the configured lifetime.
        /// Reports may span multiple interrupt OUT packets. A report is published once its
        /// descriptor-defined wire length arrives. A short packet ends an incomplete report
        /// without publishing it.
        /// With `control_out_data` clear, the controller requests status at SETUP and the HAL
        /// handles the data stage locally. The control payload is discarded without updating the report.
        pub fn receive_report_bytes(self: *@This()) ?[]const u8 {
            if (!self.rx_ready.load(.seq_cst)) return null;

            self.rx_ready.store(false, .seq_cst);
            return self.output[0..self.output_len];
        }
    };
}

pub fn driver_info(
    comptime self: Driver,
    comptime device_capabilities: usb.DeviceCapabilities,
    alloc: *usb.DescriptorAllocator,
) usb.DriverInfo(Descriptor) {
    const HidRuntime = Runtime(self.report);
    const out_packet_size = @min(
        @max(@sizeOf(self.report.out), HidRuntime.class_data_len),
        device_capabilities.max_packet_size,
    );
    assert(@sizeOf(self.report.in) <= device_capabilities.max_packet_size);
    return .{
        .Alloc = [device_capabilities.max_packet_size]u8,
        .Runtime = HidRuntime,
        .descriptor = .{
            .interface = .{
                .interface_number = alloc.next_itf(),
                .alternate_setting = 0,
                .num_endpoints = 2,
                .interface_triple = .from(.HID, self.subclass, self.protocol),
                .interface_s = alloc.string(self.itf_string),
            },
            .hid = .{
                .country_code = self.country_code,
                .num_descriptors = 1,
                .report_length = .from(self.report.descriptor.len),
            },
            .ep_out = .interrupt(
                alloc.next_ep(.out),
                @intCast(out_packet_size),
                self.poll_interval,
            ),
            .ep_in = .interrupt(
                alloc.next_ep(.in),
                @sizeOf(self.report.in),
                self.poll_interval,
            ),
        },
    };
}
