const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("../../../microzig.zig");
const usb = @import("../../usb.zig");
const assert = std.debug.assert;
/// The scope this driver logs in and the least verbose level it logs at on the normal
/// path, for a port's log-level rule (`DeviceController.log_paths`).
const driver_log_path: std.log.ScopeLevel = .{ .scope = .usb_hid_int_driver, .level = .debug };
const log = std.log.scoped(driver_log_path.scope);

const Driver = @This();

const ClassCode = usb.types.ClassSubclassProtocol.ClassCode.HID;

subclass: ClassCode.Subclass(),
protocol: ClassCode.Protocol(),
itf_string: []const u8 = "",
poll_interval: u8,
country_code: usb.descriptor.HID.CountryCode = .NotSupported,
report: usb.HID_Report.Finalized,
/// Monotonic time for the keyboard's idle rate. Defaults to the HAL clock when available.
clock_us: ?Clock = default_clock(),

const Clock = *const fn (*const usb.DeviceInterface) u64;

fn default_clock() ?Clock {
    if (builtin.os.tag != .freestanding) return null;
    const hal = microzig.hal;
    if (hal != void and @hasDecl(hal, "time") and @hasDecl(hal.time, "get_time_since_boot"))
        return hal_time_us;
    return null;
}

fn hal_time_us(_: *const usb.DeviceInterface) u64 {
    return microzig.hal.time.get_time_since_boot().to_us();
}

pub const Descriptor = extern struct {
    const desc = usb.descriptor;

    interface: desc.Interface,
    hid: desc.HID,
    ep_out: desc.Endpoint,
    ep_in: desc.Endpoint,
};

fn has_boot_keyboard_layout(report: usb.HID_Report.Finalized) bool {
    const boot_report = usb.HID_Report.Finalized.boot_keyboard;
    return @sizeOf(report.in) == @sizeOf(boot_report.in) and @sizeOf(report.out) == @sizeOf(boot_report.out) and
        std.mem.eql(u8, report.descriptor, boot_report.descriptor);
}

fn validate_boot_options(comptime self: Driver, comptime runtime_report: usb.HID_Report.Finalized) void {
    if (self.subclass != .Boot) return;
    if (self.protocol != .Boot)
        @compileError("HID Boot subclass requires the keyboard interface protocol");
    if (!has_boot_keyboard_layout(self.report) or !has_boot_keyboard_layout(runtime_report))
        @compileError("HID Boot subclass requires the built-in boot keyboard report layout");
    if (self.clock_us == null)
        @compileError("HID Boot subclass requires a monotonic clock for SET_IDLE");
}

/// HID driver with an IN and OUT endpoint.
pub fn Runtime(report: usb.HID_Report.Finalized) type {
    const boot_layout = has_boot_keyboard_layout(report);
    const output_reports = comptime report.output_reports();
    return struct {
        pub const log_path = driver_log_path;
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

        const BootKeyboard = struct {
            // The built-in keyboard uses the same bytes in both protocols (Appendix B.1).
            protocol: enum(u8) { boot = 0, report = 1 } = .report,
            clock_us: Clock,
            idle_rate: u8,
            next_idle_rate: ?u8 = null,
            last_sent_us: ?u64 = null,
            current_input: [@sizeOf(ReportIn)]u8 = @splat(0),
            last_queued_input: [@sizeOf(ReportIn)]u8 = @splat(0),
            has_input: bool = false,
            input_in_flight: bool = false,

            // HID 1.11 §7.2.4 expresses idle durations and the update window in 4 ms units.
            const idle_unit_us = 4_000;

            fn set_idle(self: *BootKeyboard, device: *const usb.DeviceInterface, rate: u8) void {
                if (self.last_sent_us) |last| {
                    const remaining = @as(u64, self.idle_rate) * idle_unit_us -| (self.clock_us(device) -| last);
                    if (remaining > 0 and remaining < idle_unit_us) {
                        self.next_idle_rate = rate;
                        return;
                    }
                }
                self.idle_rate = rate;
                self.next_idle_rate = null;
            }

            fn input_due(self: *const BootKeyboard, device: *const usb.DeviceInterface) bool {
                if (!self.has_input or !std.mem.eql(u8, &self.last_queued_input, &self.current_input)) return true;
                if (self.idle_rate == 0) return false;
                const last = self.last_sent_us orelse return true;
                return self.clock_us(device) -| last >= @as(u64, self.idle_rate) * idle_unit_us;
            }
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
        boot: if (boot_layout) ?BootKeyboard else void,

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
            comptime options: Driver,
            descriptor: *const Descriptor,
            device: *usb.DeviceInterface,
            packet_buffer: ?[]u8,
        ) void {
            comptime options.validate_boot_options(report);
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
                .boot = if (!boot_layout) {} else if (options.subclass == .Boot) .{
                    .clock_us = options.clock_us.?,
                    // HID 1.11 §7.2.4 recommends 500 ms for keyboards.
                    .idle_rate = 125,
                } else null,
            };
            device.ep_listen(
                descriptor.ep_out.endpoint.num,
                @intCast(descriptor.ep_out.max_packet_size.native()),
            );
        }

        pub fn class_request(self: *@This(), setup: *const usb.types.SetupPacket) ?[]const u8 {
            log.debug("class_request {any}", .{setup});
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

            const boot = self.boot_keyboard() orelse return usb.nak;
            switch (request) {
                .GetProtocol => {
                    if (direction != .in or value != 0 or len != 1) return usb.nak;
                    return if (boot.protocol == .boot) &.{0} else &.{1};
                },
                .SetProtocol => {
                    if (direction != .out or value > 1 or len != 0) return usb.nak;
                    boot.protocol = if (value == 0) .boot else .report;
                    return usb.ack;
                },
                .GetIdle => {
                    if (direction != .in or value != 0 or len != 1) return usb.nak;
                    return std.mem.asBytes(&boot.idle_rate);
                },
                .SetIdle => {
                    if (direction != .out or @as(u8, @truncate(value)) != 0 or len != 0) return usb.nak;
                    const rate: u8 = @intCast(value >> 8);
                    boot.set_idle(self.device, rate);
                    return usb.ack;
                },
                .GetReport => {
                    if (direction != .in or len == 0) return usb.nak;
                    return switch (value) {
                        0x0100 => &boot.current_input,
                        0x0200 => &self.output,
                        else => usb.nak,
                    };
                },
                else => return usb.nak,
            }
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

        fn boot_keyboard(self: *@This()) ?*BootKeyboard {
            if (comptime !boot_layout) return null;
            return if (self.boot) |*boot| boot else null;
        }

        pub fn on_tx_ready(self: *@This(), ep: usb.types.Endpoint.Num) void {
            log.debug("tx ready ({t})", .{ep});
            if (self.boot_keyboard()) |boot| {
                if (boot.input_in_flight) {
                    boot.input_in_flight = false;
                    boot.last_sent_us = boot.clock_us(self.device);
                    if (boot.next_idle_rate) |rate| {
                        boot.idle_rate = rate;
                        boot.next_idle_rate = null;
                    }
                }
            }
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
        /// For the boot keyboard, every call updates the current input for GET_REPORT.
        /// Call each poll to service the idle rate, measured from interrupt IN completion dispatch.
        pub fn send_report(self: *@This(), rep: *const ReportIn) bool {
            const bytes = std.mem.asBytes(rep);
            if (bytes.len == 0) return false;
            const boot = self.boot_keyboard();
            if (boot) |keyboard| @memcpy(&keyboard.current_input, bytes);
            if (!self.tx_ready.load(.seq_cst)) return false;
            if (boot) |keyboard| {
                if (!keyboard.input_due(self.device)) return false;
            }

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
            if (boot) |keyboard| {
                @memcpy(&keyboard.last_queued_input, bytes);
                keyboard.has_input = true;
                keyboard.input_in_flight = true;
            }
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
    comptime self.validate_boot_options(self.report);
    const HID_Runtime = Runtime(self.report);
    const out_packet_size = @min(
        @max(@sizeOf(self.report.out), HID_Runtime.class_data_len),
        device_capabilities.max_packet_size,
    );
    assert(@sizeOf(self.report.in) <= device_capabilities.max_packet_size);
    return .{
        .Alloc = [device_capabilities.max_packet_size]u8,
        .Runtime = HID_Runtime,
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
