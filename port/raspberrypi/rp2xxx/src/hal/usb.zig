//! USB device implementation
//!
//! Initial inspiration: cbiffle's Rust [implementation](https://github.com/cbiffle/rp2040-usb-device-in-one-file/blob/main/src/main.rs)
//! Currently progressing towards adopting the TinyUSB like API

const std = @import("std");
const assert = std.debug.assert;
const log = std.log.scoped(.usb_dev);

const microzig = @import("microzig");
const peripherals = microzig.chip.peripherals;
const chip = microzig.hal.compatibility.chip;
const usb = microzig.core.usb;
const resets = microzig.hal.resets;
const time = microzig.hal.time;

const FlashResetStatus = enum { idle, requested, armed };

// USBCTRL has one foreground owner. A generation identifies each acquisition
// because init returns by value. Only SETUP dispatch lends the class a target.
var usbctrl_generation: u32 = 0;
var flash_reset: ?struct {
    owner_generation: u32,
    reboot: *const fn () void,
    target: ?struct {
        interface: *usb.DeviceInterface,
        status: *FlashResetStatus,
    } = null,
} = null;

// The generation follows the foreground-owned USBCTRL across device lifetimes.
var configuration_generation: u32 = 0;

pub const RP2XXX_MAX_ENDPOINTS_COUNT = 16;

// Keep the pull-up off beyond a full-speed packet so the host sees the
// undriven SE0 needed for detach (USB 2.0 §7.1.7.3).
const detach_interval_ms = 2;

pub const Config = struct {
    // Comptime defined supported max endpoints number, can be reduced to save RAM space
    max_endpoints_count: comptime_int = RP2XXX_MAX_ENDPOINTS_COUNT,
    max_interfaces_count: comptime_int = 16,
    sync_noops: comptime_int = 3,
};

const HardwareEndpointData = struct {
    data_buffer: []align(64) u8,
};

const rp2xxx_buffers = struct {
    // Address 0x100-0xfff (3840 bytes) can be used for data buffers.
    // The first 0x100 bytes are registers (last one at offset 0xfc), the rest is available for
    // endpoint data buffers.
    const data_start = 0x100;
    const CTRL_EP_BUFFER_SIZE = 64;
    const data_endpoint_start = data_start + 2 * CTRL_EP_BUFFER_SIZE;
    const USB_DATA_BUFFER_SIZE = 0x1000 - data_endpoint_start;

    inline fn ep0_buffer0() *align(64) [CTRL_EP_BUFFER_SIZE]u8 {
        return @ptrFromInt(@intFromPtr(peripherals.USB_DPRAM) + data_start);
    }

    inline fn data_buffer() *align(64) [USB_DATA_BUFFER_SIZE]u8 {
        return @ptrFromInt(@intFromPtr(peripherals.USB_DPRAM) + data_endpoint_start);
    }

    fn data_offset(ep_data_buffer: []u8) u16 {
        const buf_base = @intFromPtr(&ep_data_buffer[0]);
        const dpram_base = @intFromPtr(peripherals.USB_DPRAM);
        return @intCast(buf_base - dpram_base);
    }
};

fn PerEndpoint(T: type) type {
    return extern struct {
        in: T,
        out: T,

        fn get(self: *volatile @This(), dir: usb.types.Dir) *volatile T {
            return switch (dir) {
                .in => &self.in,
                .out => &self.out,
            };
        }
    };
}

// It would be nice to instead generate those arrays automatically with a regz patch.
const BufferControlMmio = microzig.mmio.Mmio(@TypeOf(peripherals.USB_DPRAM.EP0_IN_BUFFER_CONTROL).underlying_type);
const buffer_control: *volatile [16]PerEndpoint(BufferControlMmio) = @ptrCast(&peripherals.USB_DPRAM.EP0_IN_BUFFER_CONTROL);

const EndpointControlMmio = microzig.mmio.Mmio(@TypeOf(peripherals.USB_DPRAM.EP1_IN_CONTROL).underlying_type);
const endpoint_control: *volatile [15]PerEndpoint(EndpointControlMmio) = @ptrCast(&peripherals.USB_DPRAM.EP1_IN_CONTROL);

fn buffer_status_bit(endpoint_number: u4, out: bool) u32 {
    return @as(u32, 1) << (2 * @as(u5, endpoint_number) + @as(u5, @intFromBool(out)));
}

/// Call with the buffer under CPU control. Supply a capacity to retire a pending OUT
/// completion and restore the listen. Otherwise leave any completion for the next poll.
fn clear_buffer_stall(io: anytype, initial: anytype, retire_out_capacity: ?u10) void {
    var state = initial;
    const rearm = retire_out_capacity != null and io.completion_pending();
    if (rearm) {
        // RP2040 datasheet §4.1.4 / RP2350 §12.7.5, BUFF_STATUS: acknowledge
        // this OUT completion before returning the buffer to hardware. STATUS
        // replaced LENGTH, so restore the capacity of the outstanding listen.
        io.clear_completion();
        state.AVAILABLE_0 = 0;
        state.FULL_0 = 0;
        state.LENGTH_0 = retire_out_capacity.?;
    }
    // An idle buffer's PID flips when software next arms it.
    state.PID_0 = @intFromBool(state.AVAILABLE_0 == 0 and !rearm);
    io.write_control(state);
    // RP2040 §4.1.2.7.4 / RP2350 §12.7.3.7.4: settle the other fields before
    // exposing the new buffer through AVAILABLE and STALL.
    io.settle_control();
    state.STALL = 0;
    if (rearm) state.AVAILABLE_0 = 1;
    io.write_control(state);
}

test "RP2xxx OUT halt clear preserves a completion or retires it and rearms DATA0" {
    const addressed = 1 << 5; // EP2 OUT.
    const other = (1 << 4) | (1 << 7); // EP2 IN and EP3 OUT.
    const Control = struct {
        AVAILABLE_0: u1 = 0,
        FULL_0: u1 = 1,
        LENGTH_0: u10,
        PID_0: u1 = 1,
        STALL: u1 = 1,
    };
    const Registers = struct {
        status: u32 = addressed | other,
        control: Control,
        settled: ?Control = null,
        status_at_settle: u32 = 0,
        data: [64]u8 = [_]u8{2} ++ @as([63]u8, @splat(0x5a)),

        fn completion_pending(self: *const @This()) bool {
            return self.status & buffer_status_bit(2, true) != 0;
        }
        fn clear_completion(self: *@This()) void {
            self.status &= ~buffer_status_bit(2, true); // W1C.
        }
        fn write_control(self: *@This(), control: Control) void {
            self.control = control;
        }
        fn settle_control(self: *@This()) void {
            self.settled = self.control;
            self.status_at_settle = self.status;
        }
        fn arm(self: *@This(), len: u10) void {
            self.control.PID_0 ^= 1;
            self.control.FULL_0 = 0;
            self.control.LENGTH_0 = len;
            self.control.AVAILABLE_0 = 1;
        }
        fn receive_data0(self: *@This(), packet: []const u8) bool {
            if (self.control.AVAILABLE_0 == 0 or self.control.STALL != 0 or
                self.control.FULL_0 != 0 or self.control.PID_0 != 0 or packet.len > self.control.LENGTH_0)
                return false;
            @memcpy(self.data[0..packet.len], packet);
            self.control.AVAILABLE_0 = 0;
            self.control.FULL_0 = 1;
            self.control.LENGTH_0 = @intCast(packet.len);
            self.status |= addressed;
            return true;
        }
        fn take_packet(self: *@This()) ?[]const u8 {
            if (self.status & addressed == 0 or self.control.AVAILABLE_0 != 0) return null;
            self.clear_completion();
            return self.data[0..self.control.LENGTH_0];
        }
    };

    // Include a short stale packet so leaving LENGTH untouched cannot pass.
    for ([_]u10{ 64, 7 }) |stale_length| {
        var regs: Registers = .{ .control = .{ .LENGTH_0 = stale_length } };
        clear_buffer_stall(&regs, regs.control, 64);
        try std.testing.expectEqual(other, regs.status_at_settle);
        try std.testing.expectEqual(Control{ .FULL_0 = 0, .LENGTH_0 = 64, .PID_0 = 0 }, regs.settled orelse return error.MissingControlWrite);
        try std.testing.expectEqual(Control{ .AVAILABLE_0 = 1, .FULL_0 = 0, .LENGTH_0 = 64, .PID_0 = 0, .STALL = 0 }, regs.control);
        try std.testing.expect(regs.take_packet() == null);

        const fresh = [_]u8{ 1, 0x12 };
        try std.testing.expect(regs.receive_data0(&fresh));
        try std.testing.expectEqualSlices(u8, &fresh, regs.take_packet() orelse return error.MissingPacket);
        try std.testing.expectEqual(other, regs.status);
    }

    // Ordinary clear on an active OUT endpoint leaves the ACKed packet for dispatch.
    var regs: Registers = .{ .control = .{ .LENGTH_0 = 3, .PID_0 = 0, .STALL = 0 } };
    @memcpy(regs.data[0..3], "abc");
    clear_buffer_stall(&regs, regs.control, null);
    try std.testing.expectEqual(addressed | other, regs.status_at_settle);
    try std.testing.expectEqual(Control{ .LENGTH_0 = 3, .STALL = 0 }, regs.control);
    try std.testing.expectEqualStrings("abc", regs.take_packet() orelse return error.MissingPacket);
    try std.testing.expect(regs.take_packet() == null);

    regs.arm(64);
    try std.testing.expect(regs.receive_data0("def"));
    try std.testing.expectEqualStrings("def", regs.take_packet() orelse return error.MissingPacket);
    try std.testing.expectEqual(other, regs.status);

    if (test_usb_core_available) {
        try test_hid_out_retirement();
        try test_cdc_out_preservation();
    }
}

// +++++++++++++++++++++++++++++++++++++++++++++++++
// Code
// +++++++++++++++++++++++++++++++++++++++++++++++++

const Bus = struct {
    const State = enum { awake, suspended, waking };

    bus_state: State = .awake,
    last_frame: u11 = 0,
    suspended_at: ?u64 = null,
    wake_started: u64 = 0,
    wake_frame: u11 = 0,
    wake_idle_seen_at: ?u64 = null,

    const Sample = struct {
        suspended: bool,
        cause: bool,
        frame: u11,
        frame_changed: bool,
    };

    fn sample(self: *Bus, ints: @TypeOf(peripherals.USB.INTS.read())) Sample {
        const regs = peripherals.USB;
        // Sample the live level before acknowledging only the saved causes.
        // RP2040 datasheet §4.1.4 and RP2350 datasheet §12.7.5, INTR and SIE_STATUS.
        const suspended = regs.SIE_STATUS.read().SUSPENDED != 0;
        regs.SIE_STATUS.write(.{ .SUSPENDED = ints.DEV_SUSPEND, .RESUME = ints.DEV_RESUME_FROM_HOST });
        const frame = regs.SOF_RD.read().COUNT;
        const frame_changed = frame != self.last_frame;
        self.last_frame = frame;
        return .{
            .suspended = suspended,
            .cause = ints.DEV_SUSPEND != 0 or ints.DEV_RESUME_FROM_HOST != 0,
            .frame = frame,
            .frame_changed = frame_changed,
        };
    }

    fn reconcile(self: *Bus, controller: anytype, interface: anytype, target: State, suspend_evidence_at: ?u64) void {
        const previous = self.bus_state;
        self.bus_state = target;
        if (target == .suspended) {
            if (suspend_evidence_at) |at| self.suspended_at = at;
            if (previous == .awake and @hasDecl(@TypeOf(controller.*), "on_suspend"))
                controller.on_suspend(interface);
        } else {
            self.suspended_at = null;
            if (target == .awake and previous != .awake and @hasDecl(@TypeOf(controller.*), "on_resume"))
                controller.on_resume(interface);
        }
    }

    fn before_packet(self: *Bus, controller: anytype, interface: anytype, packet: *bool) void {
        if (packet.*) return;
        packet.* = true;
        if (self.bus_state != .awake) self.reconcile(controller, interface, .awake, null);
    }

    fn finish_poll(self: *Bus, controller: anytype, interface: anytype, observed: Sample, packet: bool, now: u64) void {
        const target: State = switch (self.bus_state) {
            .awake => if (observed.suspended) .suspended else .awake,
            .suspended => if (!observed.suspended or observed.frame_changed) .awake else .suspended,
            .waking => self.waking_target(observed, now),
        };
        if (self.bus_state == .waking and target == .suspended) {
            // An ignored drive preserves the published suspend.
            self.bus_state = .suspended;
            self.suspended_at = now;
        }
        const fresh_suspend = target == .suspended and (self.bus_state != target or observed.cause or packet);
        self.reconcile(controller, interface, target, if (fresh_suspend) now else null);
    }

    fn waking_target(self: *Bus, observed: Sample, now: u64) State {
        if (observed.frame != self.wake_frame) {
            self.wake_idle_seen_at = null;
            return .awake;
        }
        // USB 2.0 §7.1.7.6 and Table 7-14: allow up to 15 ms for our drive plus
        // 3 ms for idle detection, then require idle across two samples 3 ms apart.
        if (!observed.suspended or now -% self.wake_started < 18_000) {
            self.wake_idle_seen_at = null;
            return .waking;
        }
        if (self.wake_idle_seen_at) |since| {
            if (now -% since >= 3_000) return .suspended;
        } else self.wake_idle_seen_at = now;
        return .waking;
    }

    fn signal_resume(self: *Bus) error{NotSuspended}!void {
        const regs = peripherals.USB;
        if (self.bus_state != .suspended) return error.NotSuspended;
        // DEV_SUSPEND can latch after the level the poll published suspend from,
        // before or during the wait below. With no other cause, the frame unchanged
        // and the level still 1, it is the same suspend: acknowledge it as the poll
        // would, count the guard again from it, and check once more. Another
        // DEV_SUSPEND means the state changed inside the restarted guard: refuse and
        // leave it for the poll, so one call waits out at most two guards.
        var acknowledged = false;
        const frame = while (true) {
            const suspended_at = self.suspended_at.?;
            // Count all of T_WTRSM from the latest suspend evidence (USB 2.0 Table 7-14).
            while (time.get_time_since_boot().to_us() -% suspended_at < 5_000) {}

            const ints = regs.INTS.read();
            if (ints.DEV_RESUME_FROM_HOST != 0 or ints.SETUP_REQ != 0 or ints.BUS_RESET != 0)
                return error.NotSuspended;
            const frame = regs.SOF_RD.read().COUNT;
            if (frame != self.last_frame or regs.SIE_STATUS.read().SUSPENDED == 0) return error.NotSuspended;
            if (ints.DEV_SUSPEND == 0) break frame;
            if (acknowledged) return error.NotSuspended;
            // Acknowledge this cause alone (RP2040 datasheet §4.1.4, RP2350 §12.7.5, SIE_STATUS).
            regs.SIE_STATUS.write(.{ .SUSPENDED = 1 });
            self.suspended_at = time.get_time_since_boot().to_us();
            acknowledged = true;
        };

        self.wake_frame = frame;
        self.wake_started = time.get_time_since_boot().to_us();
        self.wake_idle_seen_at = null;
        self.bus_state = .waking;
        self.suspended_at = null;
        // SIE_CTRL.RESUME starts the timed device drive (RP2040 datasheet §4.1.4,
        // SIE_CTRL, and RP2350 datasheet §12.7.3.8.4).
        regs.SIE_CTRL.modify(.{ .RESUME = 1 });
    }
};

/// A set of functions required by the abstract USB impl to
/// create a concrete one.
pub fn Polled(config: Config) type {
    return polled_for_chip(config, chip);
}

fn polled_for_chip(config: Config, comptime controller_chip: @TypeOf(chip)) type {
    comptime {
        if (config.max_endpoints_count > RP2XXX_MAX_ENDPOINTS_COUNT)
            @compileError("RP2XXX USB endpoints number can't be grater than RP2XXX_MAX_ENDPOINTS_COUNT");
    }

    return struct {
        pub const device_capabilities: usb.DeviceCapabilities = .{
            .max_supported_bcd_usb = .v1_10,
            .max_packet_size0 = 64,
            .max_packet_size = 64,
            .supports_remote_wakeup = true,
            .default_vendor = .{ .id = 0x2E8A, .str = "Raspberry Pi" },
            .default_product = switch (controller_chip) {
                .RP2040 => .{ .id = 0x000A, .str = "Pico test device" },
                .RP2350 => .{ .id = 0x000F, .str = "Pico 2 test device" },
            },
        };

        comptime {
            usb.validate_device(@This());
        }

        const vtable: usb.DeviceInterface.VTable = .{
            .ep_writev = writev_or_panic,
            .ep_readv = ep_readv,
            .ep_listen = ep_listen,
            .ep_open = ep_open,
            .ep_close_all = ep_close_all,
            .ep_set_stall = ep_set_stall,
            .control_out_data = true,
            .set_address = set_address,
            .signal_resume = signal_resume,
            .ep0_current = ep0_current,
            .ep_retire = ep_retire,
        };

        endpoints: [config.max_endpoints_count][2]HardwareEndpointData,
        out_listen_lengths: [config.max_endpoints_count]u10 = @splat(0),
        control: usb.ControlRequest = .{},
        /// EP0 transfer generation: advances with every SETUP and bus reset. An EP0 arm
        /// records the generation it was published for, and a completion of an older one
        /// is retired. See "EP0 stale arms" in docs/design/usb-device.md.
        ep0_generation: u32 = 0,
        ep0_in_generation: u32 = 0,
        ep0_out_generation: u32 = 0,
        /// Poll dispatched the current SETUP and has not retired it.
        ep0_owned: bool = false,
        /// The current request is a control write: host-to-device with wLength > 0.
        ep0_write_data: bool = false,
        /// The last EP0 OUT arm published was a control read's status arm.
        ep0_out_status_arm: bool = false,
        /// The armed EP0 IN packet is the status stage, not data.
        ep0_status_in: bool = false,
        /// The current transfer failed while an older EP0 OUT arm held the buffer; EP0 OUT
        /// is stalled once that arm's completion is retired (`ep0_out_done`).
        ep0_out_stall_pending: bool = false,
        /// The EP0 OUT packet captured from DPRAM for one `ep_readv`.
        ep0_rx: [64]u8 = undefined,
        ep0_rx_len: ?u10 = null,
        flash_reset_status: FlashResetStatus = .idle,
        /// When `ep_retire` stopped USBCTRL for a controlled detach (`retire_by_detach`).
        detached_at: u64 = 0,
        /// BUFF_STATUS bits of the OUT listens that `ep_retire` kept in this SETUP dispatch.
        retire_kept_out: u32 = 0,
        owner_generation: u32,
        bus: Bus = .{},
        data_buffer: []align(64) u8,
        interface: usb.DeviceInterface,

        /// Poll to see if the host has sent anything. Delegate to the appropriate handler in the
        /// controller based on the interrupt field set.
        ///
        /// For polled use only, not for the USB interrupt handler: a completion whose buffer
        /// still reads AVAILABLE is left in BUFF_STATUS for a later call, INTS.BUFF_STATUS
        /// stays set for as long as it is, and an interrupt handler that returned with it set
        /// would be entered again at once.
        pub fn poll(self: *@This(), controller: anytype) void {
            comptime usb.validate_controller(@TypeOf(controller));
            if (!self.owns_usbctrl()) return;
            // `ep_retire` stopped the function: USBCTRL is held in reset, and nothing
            // touches it or its DPRAM until the restart.
            if (self.interface.lifetime == .detached) return self.restart_after_detach();

            // Check which interrupt flags are set.
            const ints = peripherals.USB.INTS.read();
            const observed = self.bus.sample(ints);
            var packet = false;

            // Co-latched SETUP or reset makes EP0 completion ownership ambiguous.
            if (self.finish_latched_flash_reset()) return;

            if (self.interface.lifetime == .unavailable) {
                // A submission or retirement found a bus reset latched and revoked the
                // configuration, and the poll stopped dispatching there. Take the reset
                // first now, and retire with it every SETUP and completion that latched
                // with it: by the reasoning at the reset branch below they came before
                // the reset, and dispatching them now would hand the revoked
                // configuration's events to the next one. Normal polls keep the reset last.
                peripherals.USB.SIE_STATUS.write(.{ .SETUP_REC = 1 });
                peripherals.USB.BUFF_STATUS.write_raw(~@as(u32, 0)); // W1C
                self.bus_reset(controller, &packet);
                self.bus.finish_poll(controller, &self.interface, observed, packet, time.get_time_since_boot().to_us());
                return;
            }

            // Setup request received?
            if (ints.SETUP_REQ != 0) setup_req: {
                log.debug("-- setup request --", .{});
                self.flash_reset_status = .idle;
                self.retire_ep0();

                // Withdraw data, stale completions and STALL from the old transfer.
                // USB 2.0, 5.5.5; RP2040 datasheet 4.1.4, EP_STALL_ARM;
                // RP2350 datasheet 12.7.5, EP_STALL_ARM. Next packet is DATA1.
                withdraw_buffer(.in(.ep0), 0);

                // A new SETUP cancels the preceding OUT data/status buffer too
                // (USB 2.0, 5.5.5). A completion it took is decided once the
                // request is known.
                const stale_out = retire_ep0_out();
                // Clear this status flag only (RP2040 datasheet 4.1.4, SIE_STATUS).
                peripherals.USB.SIE_STATUS.write(.{ .SETUP_REC = 1 });

                // The SVD exposes this buffer as two 32-bit registers.
                const setup: usb.types.SetupPacket = @bitCast([2]u32{
                    peripherals.USB_DPRAM.SETUP_PACKET_LOW.raw,
                    peripherals.USB_DPRAM.SETUP_PACKET_HIGH.raw,
                });
                // A SETUP or reset that latched during the copy leaves the snapshot's
                // provenance unproved: leave the latch for the next poll. A completion
                // `retire_ep0_out` found was seen before that SETUP was acknowledged, so
                // it cannot hold the later request's data.
                if (ep0_superseded()) break :setup_req;
                self.ep0_owned = true;
                self.ep0_write_data = setup.request_type.direction == .out and setup.length.native() != 0;

                log.debug("setup {any}", .{setup});
                self.control.setup(&setup);
                if (stale_out) |length| if (!self.stale_ep0_out_harmless(length)) {
                    // The packet may be this write's data, already ACKed and dropped.
                    self.bus.before_packet(controller, &self.interface, &packet);
                    if (!self.interface.live()) return;
                    self.fail_ep0();
                    break :setup_req;
                };
                if (flash_reset) |*reset| {
                    // RP2040-E2 prevents safe flash-status ownership on B0/B1.
                    if (ep_abort_usable()) reset.target = .{
                        .interface = &self.interface,
                        .status = &self.flash_reset_status,
                    };
                }
                defer if (flash_reset) |*reset| {
                    reset.target = null;
                };
                self.bus.before_packet(controller, &self.interface, &packet);
                // A revoked lifetime ends the poll at once: the next one starts with the reset,
                // and a detached controller is not touched again.
                if (!self.interface.live()) return;
                controller.on_setup_req(&self.interface, &setup);
                if (!self.interface.live()) return;
                self.retire_late_out();
                if (!self.interface.live()) return;
                if (self.flash_reset_status == .requested) self.flash_reset_status = .idle;
                if (self.control.needs_stall() and ep0_current(&self.interface)) self.fail_ep0();
            }

            // Events on one or more buffers?
            if (ints.BUFF_STATUS != 0) {
                log.debug("-- buffer status --", .{});

                // Read after SETUP dispatch: a completion that `ep_retire` took back has been
                // acknowledged and is no longer in it.
                const buff_status = peripherals.USB.BUFF_STATUS.raw;

                inline for (0..2 * config.max_endpoints_count) |shift| {
                    const bit = @as(u32, 1) << shift;
                    // A bit cleared since the snapshot was consumed by a handler in this
                    // poll (`ep_listen` retiring a stale EP0 OUT completion).
                    if (buff_status & bit != 0 and peripherals.USB.BUFF_STATUS.raw & bit != 0) {
                        // Here we exploit knowledge of the ordering of buffer control
                        // registers in the peripheral. Each endpoint has a pair of
                        // registers, IN being first
                        const ep_num = shift / 2;
                        const ep: usb.types.Endpoint = comptime .{
                            .num = @fromBackingInt(ep_num),
                            .dir = if (shift % 2 == 0) .in else .out,
                        };

                        // The buffer is ours again once the hardware has cleared AVAILABLE.
                        // It sets the BUFF_STATUS bit first and updates the buffer control
                        // register after that (RP2040 datasheet 4.1.2.8.2, STATUS phase; the
                        // RP2350's 12.7.3.8.2 says the same), so AVAILABLE may still read 1
                        // here. Then leave the bit set and take the buffer on a later poll
                        // rather than wait for it: the bit can also belong to an earlier
                        // buffer, when the handler of a setup request seen by this same poll
                        // has just armed the endpoint again (EP0 IN, typically), and that
                        // buffer stays AVAILABLE until the host takes it, if it ever does.
                        const ctrl = buffer_control[ep_num].get(ep.dir);
                        var state = ctrl.read();
                        if (state.AVAILABLE_0 == 0) {
                            // STATUS clears STALL (RP2040 datasheet 4.1.2.8.2–3,
                            // RP2350 datasheet 12.7.3.8.2–3). Restore STALL before the
                            // callback can arm another packet on a halted endpoint. EP0 is
                            // never halted (core refuses it), so this never meets EP0 OUT.
                            if (self.interface.halted.contains(ep)) {
                                state.STALL = 1;
                                ctrl.write(state);
                            }
                            // Status may have completed during SETUP dispatch. Recheck
                            // its ownership before acknowledging the latch.
                            if (ep.num == .ep0 and ep.dir == .in and self.finish_latched_flash_reset())
                                return;

                            // Acknowledge this one completion (write-one-to-clear) before
                            // its handler runs. The handler may arm the endpoint again, and
                            // the bit set when that buffer completes must survive this poll.
                            peripherals.USB.BUFF_STATUS.write_raw(bit);

                            log.debug("buffer ep{} {t}", .{ ep_num, ep.dir });
                            if (comptime ep == usb.types.Endpoint.in(.ep0)) {
                                self.ep0_in_done(controller, &packet);
                            } else if (comptime ep == usb.types.Endpoint.out(.ep0)) {
                                self.ep0_out_done(state, controller, &packet);
                            } else {
                                self.bus.before_packet(controller, &self.interface, &packet);
                                if (!self.interface.live()) return;
                                controller.on_buffer(&self.interface, ep);
                            }
                            if (!self.interface.live()) return;
                        }
                    }
                }
            }

            // Has the host signaled a bus reset?
            // Checked last on purpose. A reset holds the bus for at least 10 ms (TinyUSB's
            // dcd_rp2040.c notes the same where it handles BUS_RESET), and nothing reaches
            // the device meanwhile, so a setup request or a completion that the same poll
            // finds came before the reset as long as `poll` runs more often than that.
            // Handling those first and the reset last is their order on the bus, and it
            // leaves the device unconfigured at address 0. With the reset first the
            // controller would act on a request the reset had cancelled: a
            // SET_CONFIGURATION seen together with the reset would leave the device
            // configured. The datasheet's example (pico-examples, dev_lowlevel.c) and
            // TinyUSB check the reset last as well.
            if (ints.BUS_RESET != 0) self.bus_reset(controller, &packet);
            self.bus.finish_poll(controller, &self.interface, observed, packet, time.get_time_since_boot().to_us());
        }

        fn bus_reset(self: *@This(), controller: anytype, packet: *bool) void {
            log.debug("-- bus reset --", .{});

            peripherals.USB.SIE_STATUS.write(.{ .BUS_RESET = 1 });
            self.interface.set_address(0);
            self.control = .{};
            self.retire_ep0();
            withdraw_buffer(.in(.ep0), 0);
            // Reset ends every request, so a completion found here has no transfer
            // to fail; one that lands later finds no owned request.
            _ = retire_ep0_out();
            self.flash_reset_status = .idle;
            self.retire_kept_out = 0;
            // The reset ends a revoked lifetime and starts a fresh one.
            self.interface.lifetime = .live;
            self.bus.before_packet(controller, &self.interface, packet);
            controller.on_bus_reset(&self.interface);
        }

        /// A completion of the EP0 IN buffer: data, a terminating ZLP or status.
        fn ep0_in_done(self: *@This(), controller: anytype, packet: *bool) void {
            // An arm older than the current SETUP, or one with a replacement or reset
            // visible, is retired: co-latched flags give no ordering proof.
            if (self.ep0_in_generation != self.ep0_generation or !ep0_current(&self.interface)) return;
            self.bus.before_packet(controller, &self.interface, packet);
            if (!self.interface.live()) return;
            if (self.ep0_status_in) {
                // Status IN of a no-data request or control write: commit its effects
                // and end the transfer. Idle leaves EP0 OUT unarmed.
                self.ep0_status_in = false;
                if (comptime @hasDecl(@TypeOf(controller.*), "on_ep0_status_in"))
                    controller.on_ep0_status_in(&self.interface);
                self.ep0_owned = false;
                return;
            }
            controller.on_buffer(&self.interface, .in(.ep0));
        }

        /// A completion of the EP0 OUT buffer: control-write data or control-read status.
        fn ep0_out_done(self: *@This(), state: anytype, controller: anytype, packet: *bool) void {
            if (self.ep0_out_stall_pending) {
                // The transfer already failed behind this arm, which has now given the
                // buffer back: stall OUT unless a SETUP or reset has ended the transfer.
                // The packet is never delivered.
                self.ep0_out_stall_pending = false;
                if (!ep0_superseded()) stall_ep0_out();
                return;
            }
            if (self.ep0_out_generation != self.ep0_generation) {
                // ACKed into an arm published before the current SETUP. The ACK cannot be
                // revoked on this peripheral: the packet is never delivered.
                if (!self.stale_ep0_out_harmless(state.LENGTH_0)) self.fail_ep0();
                return;
            }
            if (!ep0_current(&self.interface)) return;
            if (state.FULL_0 == 0 or state.LENGTH_0 > self.out_listen_lengths[0] or
                state.LENGTH_0 > self.ep0_rx.len)
            {
                self.fail_ep0();
                return;
            }
            const ep = self.hardware_endpoint_get_by_address(.out(.ep0));
            dpram_memcpy(self.ep0_rx[0..state.LENGTH_0], ep.data_buffer[0..state.LENGTH_0]);
            // A replacement during the copy invalidates delivery.
            if (!ep0_current(&self.interface)) return;
            if (!self.control.out_packet()) {
                // Control-read status OUT ends the read.
                self.ep0_owned = false;
                return;
            }
            self.ep0_rx_len = state.LENGTH_0;
            defer self.ep0_rx_len = null;
            self.bus.before_packet(controller, &self.interface, packet);
            if (!self.interface.live()) return;
            controller.on_buffer(&self.interface, .out(.ep0));
            if (self.control.needs_stall() and ep0_current(&self.interface)) self.fail_ep0();
        }

        /// Rule 1 of "EP0 stale arms" in docs/design/usb-device.md, for a completion taken
        /// by an EP0 OUT arm published for an older transfer than the current SETUP. That
        /// completion is never delivered. It is harmless only when it cannot be the current
        /// transfer's data: no current request is a control write, or it is a zero-length
        /// packet on a control read's status arm. Otherwise the current write fails.
        fn stale_ep0_out_harmless(self: *@This(), length: u10) bool {
            if (!ep0_current(&self.interface) or !self.ep0_write_data) return true;
            return self.ep0_out_status_arm and length == 0;
        }

        /// Ends the current EP0 transfer: arms published for it can no longer complete it.
        fn retire_ep0(self: *@This()) void {
            self.ep0_generation +%= 1;
            self.ep0_owned = false;
            self.ep0_write_data = false;
            self.ep0_status_in = false;
            self.ep0_out_stall_pending = false;
            self.ep0_rx_len = null;
        }

        /// Fails the current EP0 transfer with STALL (USB 2.0, 8.5.3.4, 9.2.7): the one
        /// path for every EP0 STALL, refusal included. IN stalls at once. An OUT buffer
        /// still AVAILABLE is never written or aborted (see `retire_ep0_out`); OUT stalls
        /// once `ep0_out_done` retires that arm's completion, unless a SETUP or reset has
        /// ended the transfer by then. Only the hardware clears AVAILABLE, so a clear read
        /// is final and the STALL write cannot race a completion.
        fn fail_ep0(self: *@This()) void {
            self.control = .{};
            self.ep0_owned = false;
            self.flash_reset_status = .idle;
            const out_held = buffer_control[0].out.read().AVAILABLE_0 != 0;
            self.ep0_out_stall_pending = out_held;
            // EP0 stalls only with its EP_STALL_ARM bit set, and SETUP clears both bits
            // (RP2040 Datasheet 4.1.2.8.1 and Table 431; RP2350 Datasheet 12.7.3.8.1
            // and Table 1319).
            peripherals.USB.EP_STALL_ARM.write_raw(if (out_held) 1 else 3);
            buffer_control[0].in.modify(.{ .STALL = 1 });
            if (!out_held) buffer_control[0].out.modify(.{ .STALL = 1 });
        }

        /// Stalls an EP0 OUT buffer the hardware has given back, keeping the IN stall.
        fn stall_ep0_out() void {
            peripherals.USB.EP_STALL_ARM.write_raw(3);
            buffer_control[0].out.modify(.{ .STALL = 1 });
        }

        /// Takes back an idle EP0 OUT buffer and drops its completion. An armed one is
        /// left to the hardware: EP_ABORT on an armed OUT buffer ACKs and discards the
        /// host's packet with DATA_SEQ_ERROR (observed on RP2040 B2; not described in
        /// RP2040 Datasheet Table 429), and B0/B1 have no usable abort (RP2040-E2). Its
        /// completion is retired by generation in `ep0_out_done` or `ep_listen`.
        /// Returns the length of a completion the idle buffer still held, for the caller
        /// to decide by `stale_ep0_out_harmless`.
        fn retire_ep0_out() ?u10 {
            const ctrl = &buffer_control[0].out;
            const state = ctrl.read();
            if (state.AVAILABLE_0 != 0) return null;
            // BUFF_STATUS is set before AVAILABLE clears (RP2040 Datasheet §4.1.2.8.2,
            // RP2350 Datasheet §12.7.3.8.2), so read after a clear AVAILABLE it shows
            // every completion of this buffer.
            const bit = buffer_status_bit(0, true);
            const completed = peripherals.USB.BUFF_STATUS.raw & bit != 0;
            ctrl.write(.{ .PID_0 = 0 });
            peripherals.USB.BUFF_STATUS.write_raw(bit);
            return if (completed) state.LENGTH_0 else null;
        }

        fn from_interface(itf: *usb.DeviceInterface) *@This() {
            return @alignCast(@fieldParentPtr("interface", itf));
        }

        fn signal_resume(itf: *usb.DeviceInterface) usb.RemoteWakeupError!void {
            const self = from_interface(itf);
            // A retired handle's bus state is not the bus that the next owner drives, and a
            // revoked configuration has no wakeup to drive.
            if (!self.owns_usbctrl() or !itf.live()) return error.NotSuspended;
            return self.bus.signal_resume();
        }

        /// Acquire USBCTRL from foreground. Call deinit before initializing it again.
        pub fn init() @This() {
            if (flash_reset != null) @panic("USBCTRL already initialized");
            usbctrl_generation = std.math.add(u32, usbctrl_generation, 1) catch
                @panic("USBCTRL acquisition generation exhausted");

            // A warm restart (SWD flash, debugger reset) keeps the previous
            // image's pull-up: sample it before the block reset below
            const was_attached =
                resets.reset_done(.only(.usbctrl)) and
                peripherals.USB.SIE_CTRL.read().PULLUP_EN != 0;

            // Reset hardware to a clean state. Not done by init_sequence()
            // because that would disturb a USB-to-SWD bridge
            resets.reset_block(.only(.usbctrl));
            resets.unreset_block_wait(.only(.usbctrl));

            if (was_attached) {
                time.sleep_ms(detach_interval_ms);
            }

            // Clear the control portion of DPRAM. This may not be necessary -- the
            // datasheet is ambiguous -- but the C examples do it, and so do we.
            peripherals.USB_DPRAM.SETUP_PACKET_LOW.write_raw(0);
            peripherals.USB_DPRAM.SETUP_PACKET_HIGH.write_raw(0);

            for (1..config.max_endpoints_count) |i| {
                endpoint_control[i - 1].in.write_raw(0);
                endpoint_control[i - 1].out.write_raw(0);
            }

            for (0..config.max_endpoints_count) |i| {
                buffer_control[i].in.write_raw(0);
                buffer_control[i].out.write_raw(0);
            }

            // Mux the controller to the onboard USB PHY. I was surprised that there are
            // alternatives to this, but, there are.
            peripherals.USB.USB_MUXING.modify(.{
                .TO_PHY = 1,
                // This bit is also set in the SDK example, without any discussion. It's
                // undocumented (being named does not count as being documented).
                .SOFTCON = 1,
            });

            // Force VBUS detect. Not all RP2040 boards wire up VBUS detect, which would
            // let us detect being plugged into a host (the Pi Pico, to its credit,
            // does). For maximum compatibility, we'll set the hardware to always
            // pretend VBUS has been detected.
            peripherals.USB.USB_PWR.modify(.{
                .VBUS_DETECT = 1,
                .VBUS_DETECT_OVERRIDE_EN = 1,
            });

            // Enable the controller in device mode.
            switch (controller_chip) {
                .RP2040 => peripherals.USB.MAIN_CTRL.write(.{
                    .CONTROLLER_EN = 1,
                    .HOST_NDEVICE = 0,
                }),
                .RP2350 => peripherals.USB.MAIN_CTRL.write(.{
                    .CONTROLLER_EN = 1,
                    .HOST_NDEVICE = 0,
                    .PHY_ISO = 0,
                }),
            }

            // Request to have an interrupt (which really just means setting a bit in
            // the `buff_status` register) every time a buffer moves through EP0.
            peripherals.USB.SIE_CTRL.write(.{
                .EP0_INT_1BUF = 1,
                .PULLDOWN_EN = 0,
            });

            // Enable interrupts (bits set in the `ints` register) for other conditions
            // we use.
            peripherals.USB.INTE.write(.{
                // A buffer is done
                .BUFF_STATUS = 1,
                // The host has reset us
                .BUS_RESET = 1,
                // We've gotten a setup request on EP0
                .SETUP_REQ = 1,
                .DEV_SUSPEND = 1,
                .DEV_RESUME_FROM_HOST = 1,
            });

            var self: @This() = .{
                .owner_generation = usbctrl_generation,
                .endpoints = undefined,
                .data_buffer = rp2xxx_buffers.data_buffer(),
                // Chosen before attachment: without a usable EP_ABORT no armed IN buffer can
                // be retired in place, and the function is stopped instead (`ep_retire`).
                .interface = .{ .vtable = &vtable, .retire_by_detach = !ep_abort_usable() },
            };

            @memset(std.mem.asBytes(&self.endpoints), 0);

            // Set up endpoints.
            self.interface.ep_open(&.control(.in(.ep0), device_capabilities.max_packet_size));
            self.interface.ep_open(&.control(.out(.ep0), device_capabilities.max_packet_size));

            // Present full-speed device by enabling pullup on DP. This is the point
            // where the host will notice our presence.
            peripherals.USB.SIE_CTRL.modify(.{ .PULLUP_EN = 1 });

            flash_reset = .{ .owner_generation = self.owner_generation, .reboot = reboot_to_flash };
            return self;
        }

        fn owns_usbctrl(self: *const @This()) bool {
            const reset = flash_reset orelse return false;
            return reset.owner_generation == self.owner_generation;
        }

        /// Release USBCTRL from foreground after polling has stopped.
        /// Pass the same controller used for poll so its configuration is retired.
        /// If attached, wait for the host-visible detach before returning.
        pub fn deinit(self: *@This(), controller: anytype) void {
            comptime usb.validate_controller(@TypeOf(controller));
            if (!self.owns_usbctrl()) return;
            if (self.interface.lifetime == .detached) {
                // Core retired the configuration at the stop, and USBCTRL is still held in
                // reset: release the owner in RAM and finish the detach hold.
                self.release_detached_owner();
                while (!self.detach_held()) {}
                return;
            }
            _ = self.finish_latched_flash_reset();
            self.retire_ep0();
            const was_attached = peripherals.USB.SIE_CTRL.read().PULLUP_EN != 0;
            self.flash_reset_status = .idle;
            flash_reset = null;
            controller.on_bus_reset(&self.interface);
            resets.reset_block(.only(.usbctrl));
            if (was_attached) time.sleep_ms(detach_interval_ms);
        }

        fn writev_or_panic(
            itf: *usb.DeviceInterface,
            ep_num: usb.types.Endpoint.Num,
            data: []const []const u8,
        ) usb.types.PacketLength {
            return ep_writev(itf, ep_num, data) catch @panic("USB IN buffer is still available to the controller");
        }

        /// Configures a given IN endpoint to send data when the host next asks for it.
        ///
        /// The contents of `buffer` will be _copied_ into USB SRAM, so you can
        /// reuse `buffer` immediately after this returns. No need to wait for the
        /// packet to be sent.
        fn ep_writev(
            itf: *usb.DeviceInterface,
            ep_num: usb.types.Endpoint.Num,
            data: []const []const u8,
        ) error{BufferBusy}!usb.types.PacketLength {
            log.debug("writev {t} {}: {any}", .{ ep_num, data[0].len, data[0] });

            const self = from_interface(itf);
            if (ep_num == .ep0) {
                if (!ep0_current(itf)) return 0;
            } else {
                // Nothing is armed for a revoked configuration. A bus reset already latched
                // revokes it here: the poll takes the reset first and retires this
                // configuration with it (`usb.DeviceInterface.Lifetime`).
                if (!itf.live()) return 0;
                if (bus_reset_latched()) {
                    itf.revoke(.unavailable);
                    return 0;
                }
            }
            const bufctrl_ptr = &buffer_control[@backingInt(ep_num)].in;
            var bufctrl = bufctrl_ptr.read();
            // RP2040 datasheet §4.1.4 and RP2350 datasheet §12.7.5: AVAILABLE hands
            // the buffer to the controller until it clears the bit.
            if (bufctrl.AVAILABLE_0 != 0) return error.BufferBusy;

            const ep = self.hardware_endpoint_get_by_address(.in(ep_num));
            var remaining: []u8 = ep.data_buffer;
            for (data) |src| {
                const len = @min(src.len, remaining.len);
                dpram_memcpy(remaining[0..len], src[0..len]);
                remaining = remaining[len..];
            }
            const len: usb.types.PacketLength = @intCast(ep.data_buffer.len - remaining.len);

            if (ep_num == .ep0) {
                // A control read's status OUT can arrive after its final IN packet.
                // USB 2.0, 8.5.3.3 (Control Read).
                if (self.control.direction == .in and buffer_control[0].out.read().AVAILABLE_0 == 0)
                    ep_listen(itf, .ep0, device_capabilities.max_packet_size0);
            }

            // Write the buffer information to the buffer control register
            bufctrl.PID_0 ^= 1; // flip DATA0/1
            bufctrl.FULL_0 = 1; // We have put data in
            bufctrl.LENGTH_0 = @intCast(len); // There are this many bytes

            if (config.sync_noops != 0) {
                bufctrl_ptr.write(bufctrl);
                // The AVAILABLE bit in the buffer control register should be set
                // separately to the rest of the data in the buffer control register,
                // so that the rest of the data in the buffer control register is
                // accurate when the AVAILABLE bit is set.
                inline for (0..config.sync_noops) |_|
                    asm volatile ("nop");
            }
            const flash_status = ep_num == .ep0 and self.flash_reset_status == .requested;
            // A completion already latched before AVAILABLE cannot belong to
            // this status packet. Sample SETUP and reset around the handoff.
            if (flash_status) {
                const stale_completion = peripherals.USB.BUFF_STATUS.raw & 1 != 0;
                if (ep0_superseded() or stale_completion) {
                    self.flash_reset_status = .idle;
                    if (stale_completion) peripherals.USB.BUFF_STATUS.write_raw(1);
                    // Leave EP0 unanswered so SETUP dispatch stalls a still-current request.
                    return 0;
                }
            }

            if (ep_num == .ep0) {
                self.ep0_in_generation = self.ep0_generation;
                // A control read's IN packets, a terminating ZLP included, are data.
                self.ep0_status_in = self.control.direction == .out;
            }
            // On RP2040 B2 and RP2350, publish EP0 IN under EP_ABORT, which holds the
            // endpoint at NAK, and recheck SETUP and reset before and after release.
            // B0/B1 have no usable abort (RP2040-E2) and publish with the rechecks only.
            // A SETUP after the last recheck still finds the arm: the hardware gives no
            // ordering proof (RP2040 datasheet 4.1.2.8, 4.1.4; RP2350 12.7.3.8, 12.7.5).
            var hold: BufferWithdrawal = .{ .ep = .in(.ep0) };
            const held = ep_num == .ep0 and ep_abort_usable();
            if (held) {
                peripherals.USB.EP_ABORT.write_raw(hold.bit());
                if (!hold.wait_abort()) controller_fault("USB endpoint abort timed out: reset required");
            }
            bufctrl.AVAILABLE_0 = 1;
            bufctrl_ptr.write(bufctrl);
            if (ep_num == .ep0) {
                var vetoed = ep0_superseded();
                if (held) {
                    hold.end_abort();
                    vetoed = vetoed or ep0_superseded();
                }
                if (vetoed) {
                    withdraw_buffer(.in(.ep0), 0);
                    if (flash_status) self.flash_reset_status = .idle;
                    return 0;
                }
            }
            if (flash_status) self.flash_reset_status = .armed;
            if (ep_num == .ep0) self.control.reply();

            return len;
        }

        /// Copies the last sent packet from USB SRAM into the provided buffer.
        /// Slices in `data` must collectively be long enough to store the full packet.
        fn ep_readv(
            itf: *usb.DeviceInterface,
            ep_num: usb.types.Endpoint.Num,
            data: []const []u8,
        ) usb.types.PacketLength {
            var total_len: usize = data[0].len;
            for (data[1..]) |d| total_len += d.len;
            log.debug("readv {t} {}", .{ ep_num, total_len });

            const self = from_interface(itf);
            assert(data.len > 0);

            if (ep_num == .ep0) {
                // EP0 OUT was copied from DPRAM on completion; it is read once.
                if (!ep0_current(itf)) return 0;
                const captured = self.ep0_rx_len orelse return 0;
                self.ep0_rx_len = null;
                var rest: []const u8 = self.ep0_rx[0..captured];
                for (data) |dst| {
                    const n = @min(dst.len, rest.len);
                    @memcpy(dst[0..n], rest[0..n]);
                    rest = rest[n..];
                }
                if (rest.len != 0) log.warn("discarding rx data on ep0, {} bytes received", .{captured});
                return @intCast(captured - rest.len);
            }

            if (!itf.live()) return 0;
            const bufctrl = buffer_control[@backingInt(ep_num)].out.read();
            const ep = self.hardware_endpoint_get_by_address(.out(ep_num));
            var hw_buf: []align(1) u8 = ep.data_buffer[0..bufctrl.LENGTH_0];
            for (data) |dst| {
                const len = @min(dst.len, hw_buf.len);
                dpram_memcpy(dst[0..len], hw_buf[0..len]);

                hw_buf = hw_buf[len..];
                if (hw_buf.len == 0)
                    return @intCast(hw_buf.ptr - ep.data_buffer.ptr);
            }
            log.warn("discarding rx data on ep {t}, {} bytes received", .{ ep_num, bufctrl.LENGTH_0 });
            return @intCast(total_len);
        }

        fn ep_listen(
            itf: *usb.DeviceInterface,
            ep_num: usb.types.Endpoint.Num,
            len: usb.types.PacketLength,
        ) void {
            log.debug("listen {t} {}", .{ ep_num, len });

            const self = from_interface(itf);
            const bufctrl_ptr = &buffer_control[@backingInt(ep_num)].out;

            // The first EP0 OUT packet of a transfer, data or status, is DATA1 (USB 2.0,
            // 8.5.3), whatever an older arm left in the register.
            var first_ep0_arm = false;
            if (ep_num == .ep0) {
                if (!ep0_current(itf)) return;
            } else if (!itf.live()) return;
            var bufctrl = bufctrl_ptr.read();
            if (ep_num == .ep0) {
                if (bufctrl.AVAILABLE_0 != 0) {
                    // An arm published before this SETUP still holds the buffer and can
                    // be withdrawn only by the hardware; it will take the next OUT
                    // packet. Only a control write listens here (`ep_writev` arms a
                    // read's status only on a free buffer), so this write fails.
                    self.fail_ep0();
                    return;
                }
                // Read after AVAILABLE cleared, BUFF_STATUS shows any completion that
                // has not been retired (RP2040 Datasheet §4.1.2.8.2, RP2350 Datasheet
                // §12.7.3.8.2).
                const bit = buffer_status_bit(0, true);
                first_ep0_arm = self.ep0_out_generation != self.ep0_generation;
                if (peripherals.USB.BUFF_STATUS.raw & bit != 0) {
                    // This transfer's own completion: poll delivers it first.
                    if (!first_ep0_arm) return;
                    // An older arm completed after the SETUP retired it.
                    peripherals.USB.BUFF_STATUS.write_raw(bit);
                    if (!self.stale_ep0_out_harmless(bufctrl.LENGTH_0)) {
                        self.fail_ep0();
                        return;
                    }
                }
                self.control.listen();
                self.ep0_out_status_arm = self.control.direction == .in;
            }
            const ep = self.hardware_endpoint_get_by_address(.out(ep_num));
            assert(bufctrl.AVAILABLE_0 == 0);
            // Configure the OUT:
            bufctrl.PID_0 = if (first_ep0_arm) 1 else bufctrl.PID_0 ^ 1; // Flip DATA0/1
            bufctrl.FULL_0 = 0; // Buffer is NOT full, we want the computer to fill it
            bufctrl.LENGTH_0 = @intCast(@min(len, ep.data_buffer.len)); // Up tho this many bytes
            self.out_listen_lengths[@backingInt(ep_num)] = bufctrl.LENGTH_0;

            if (config.sync_noops != 0) {
                bufctrl_ptr.write(bufctrl);
                // The AVAILABLE bit in the buffer control register should be set
                // separately to the rest of the data in the buffer control register,
                // so that the rest of the data in the buffer control register is
                // accurate when the AVAILABLE bit is set.
                inline for (0..config.sync_noops) |_|
                    asm volatile ("nop");
            }
            // Set available bit. A completion of this arm is retired unless it belongs
            // to the current transfer; an EP0 OUT arm is never withdrawn by abort.
            if (ep_num == .ep0) self.ep0_out_generation = self.ep0_generation;
            bufctrl.AVAILABLE_0 = 1;
            bufctrl_ptr.write(bufctrl);
        }

        fn set_address(_: *usb.DeviceInterface, addr: u7) void {
            log.debug("set addr {}", .{addr});
            peripherals.USB.ADDR_ENDP.write(.{ .ADDRESS = addr });
        }

        /// On the RP2350 @memcpy uses unaligned accesses,
        /// which only work on SRAM and fault on peripheral memory.
        fn dpram_memcpy(dst: []u8, src: []const u8) void {
            switch (controller_chip) {
                .RP2040 => @memcpy(dst, src),
                .RP2350 => {
                    assert(dst.len == src.len);
                    // Could be optimized for aligned data, for now just copy
                    // byte by byte. Atomic operations are used so that
                    // the compiler does not try to optimize this.
                    for (dst, src) |*d, *s| {
                        const tmp = @atomicLoad(u8, s, .unordered);
                        @atomicStore(u8, d, tmp, .unordered);
                    }
                },
            }
        }

        fn hardware_endpoint_get_by_address(self: *@This(), ep: usb.types.Endpoint) *HardwareEndpointData {
            return &self.endpoints[@backingInt(ep.num)][@backingInt(ep.dir)];
        }

        fn ep0_superseded() bool {
            // Raw W1C latches remain set until poll handles them.
            // RP2040 datasheet §4.1.4 and RP2350 datasheet §12.7.5, SIE_STATUS.
            const status = peripherals.USB.SIE_STATUS.read();
            return status.SETUP_REC != 0 or status.BUS_RESET != 0;
        }

        fn ep0_current(itf: *usb.DeviceInterface) bool {
            const self = from_interface(itf);
            return self.owns_usbctrl() and self.ep0_owned and self.interface.live() and !ep0_superseded();
        }

        fn finish_latched_flash_reset(self: *@This()) bool {
            if (self.flash_reset_status != .armed) return false;

            // BUFF_STATUS bit 0 is EP0 IN. The latch can precede the hardware
            // clearing AVAILABLE. Check both, then look for competing events.
            const complete = peripherals.USB.BUFF_STATUS.raw & 1 != 0 and
                buffer_control[0].in.read().AVAILABLE_0 == 0;
            if (ep0_superseded()) {
                self.cancel_flash_status();
                return false;
            }
            if (!complete) return false;

            peripherals.USB.BUFF_STATUS.write_raw(1);
            self.flash_reset_status = .idle;
            const reset = flash_reset orelse return false;
            log.debug("Resetting to flash after EP0 status IN", .{});
            reset.reboot();
            return true;
        }

        fn cancel_flash_status(self: *@This()) void {
            withdraw_buffer(.in(.ep0), 0);
            self.flash_reset_status = .idle;
        }

        fn reboot_to_flash() void {
            microzig.hal.rom.reset_to_flash();
        }

        fn ep_set_stall(itf: *usb.DeviceInterface, ep: usb.types.Endpoint, action: usb.DeviceInterface.StallAction) usb.DeviceInterface.StallError!void {
            if (!itf.live()) return error.Unavailable;
            // RP2040-E2 rules out EP_ABORT on B0/B1. A STATUS rewrite can race the
            // buffer-control read-modify-write without the abort handshake.
            if (!ep_abort_usable()) return error.NotSupported;

            const ctrl = buffer_control[@backingInt(ep.num)].get(ep.dir);
            var state = ctrl.read();
            var io: BufferWithdrawal = .{ .ep = ep };
            var aborting = false;
            if (action == .set or state.STALL == 0) {
                // RP2040 datasheet 4.1.2.8.2–3 / RP2350 datasheet 12.7.3.8.2–3:
                // STATUS may rewrite an armed buffer. Read again after taking ownership.
                aborting = io.begin_abort();
                if (aborting and !io.wait_abort())
                    controller_fault("USB endpoint abort timed out: reset required");
                state = ctrl.read();
            }
            defer if (aborting) io.end_abort();

            if (action == .set) {
                state.STALL = 1;
                ctrl.write(state);
            } else {
                const self = from_interface(itf);
                assert(action != .clear_and_retire_out or ep.dir == .out);
                const retire_out_capacity = if (action == .clear_and_retire_out)
                    self.out_listen_lengths[@backingInt(ep.num)]
                else
                    null;
                clear_buffer_stall(&io, state, retire_out_capacity);
            }
        }

        /// Retires a bulk endpoint at a CDC session boundary, from SETUP dispatch. See
        /// "CDC ACM terminal sessions" in docs/design/usb-device.md.
        fn ep_retire(
            itf: *usb.DeviceInterface,
            ep: usb.types.Endpoint,
            replacement_out_len: ?usb.types.PacketLength,
        ) usb.DeviceInterface.RetireError!void {
            const self = from_interface(itf);
            assert(ep.num != .ep0 and @backingInt(ep.num) < config.max_endpoints_count);
            if (itf.retire_by_detach) return self.stop_for_detach();
            // The poll takes a latched reset first, and nothing of this configuration is
            // published after it: check when acquiring each direction.
            if (bus_reset_latched()) return error.Unavailable;
            switch (ep.dir) {
                .in => return self.retire_in(ep),
                .out => {
                    const capacity = self.hardware_endpoint_get_by_address(ep).data_buffer.len;
                    return self.retire_out(ep, @intCast(@min(replacement_out_len.?, capacity)));
                },
            }
        }

        /// An IN buffer is taken back under EP_ABORT. RP2040 datasheet §4.1.4 and RP2350
        /// datasheet §12.7.5, EP_ABORT and EP_ABORT_DONE: the endpoint NAKs while the bit
        /// is set, and DONE reports that a transaction in progress, with its STATUS
        /// writeback (RP2040 §4.1.2.8.2, RP2350 §12.7.3.8.2), has ended. DONE is the grant.
        fn retire_in(self: *@This(), ep: usb.types.Endpoint) usb.DeviceInterface.RetireError!void {
            assert(ep_abort_usable());
            var io: BufferWithdrawal = .{ .ep = ep };
            const held = io.begin_abort();
            if (held and !io.wait_abort()) controller_fault("USB endpoint abort timed out: reset required");
            if (bus_reset_latched()) {
                if (held) io.end_abort();
                return error.Unavailable;
            }
            // Resample after the grant. The host took the packet if the controller wrote it
            // back or latched its completion, whose bit can precede the writeback: its PID
            // stays, and the next write flips it once. A packet it never took returns its
            // PID, so the next write publishes that PID again. Idle keeps the last one.
            const state = buffer_control[@backingInt(ep.num)].in.read();
            const taken = state.AVAILABLE_0 == 0 or io.completion_pending();
            io.clear_completion();
            io.write_control(.{
                .PID_0 = if (taken) state.PID_0 else ~state.PID_0,
                .STALL = @intFromBool(self.interface.halted.contains(ep)),
            });
            if (held) io.end_abort();
            if (bus_reset_latched()) return error.Unavailable;
        }

        /// An OUT buffer is never aborted: EP_ABORT on an armed bulk OUT listen ACKs the
        /// host's packet and discards it with DATA_SEQ_ERROR (observed on RP2040 B2; not
        /// described in RP2040 Datasheet Table 429). An empty listen holds no packet of
        /// the old session and is kept as the replacement; a completed buffer is taken
        /// back and armed again. A kept listen that the controller completes before this
        /// SETUP dispatch ends is retired by `retire_late_out`.
        fn retire_out(self: *@This(), ep: usb.types.Endpoint, len: u10) usb.DeviceInterface.RetireError!void {
            var io: BufferWithdrawal = .{ .ep = ep };
            const state = buffer_control[@backingInt(ep.num)].out.read();
            if (state.AVAILABLE_0 != 0 and !io.completion_pending()) {
                assert(state.LENGTH_0 == len);
                self.retire_kept_out |= io.bit();
                return;
            }
            return self.rearm_completed_out(ep, len);
        }

        /// Drops a completed OUT buffer without reporting it and arms an empty listen of
        /// `len` with the next PID, its fields settled before AVAILABLE as in `ep_listen`.
        fn rearm_completed_out(self: *@This(), ep: usb.types.Endpoint, len: u10) usb.DeviceInterface.RetireError!void {
            var io: BufferWithdrawal = .{ .ep = ep };
            const ctrl = &buffer_control[@backingInt(ep.num)].out;
            var state = ctrl.read();
            if (state.AVAILABLE_0 != 0) {
                // The completion latched before the STATUS writeback (RP2040 datasheet
                // §4.1.2.8.2, RP2350 §12.7.3.8.2): the transaction has ended and the
                // writeback follows. Bound the wait like an abort.
                const deadline = time.deadline_in_us(ep_abort_timeout_us);
                while (true) {
                    state = ctrl.read();
                    if (state.AVAILABLE_0 == 0) break;
                    if (deadline.is_reached_by(time.get_time_since_boot()))
                        controller_fault("USB OUT writeback timed out: reset required");
                }
            }
            if (bus_reset_latched()) return error.Unavailable;
            // Acknowledge this completion alone before the buffer goes back to hardware.
            io.clear_completion();
            // STATUS cleared STALL: a halted endpoint gets it back with the listen.
            var listen: BufferControlMmio.underlying_type = .{
                .PID_0 = ~state.PID_0,
                .LENGTH_0 = len,
                .STALL = @intFromBool(self.interface.halted.contains(ep)),
            };
            io.write_control(listen);
            io.settle_control();
            if (bus_reset_latched()) return error.Unavailable;
            self.out_listen_lengths[@backingInt(ep.num)] = len;
            listen.AVAILABLE_0 = 1;
            io.write_control(listen);
            if (bus_reset_latched()) return error.Unavailable;
        }

        /// Retires the completion of a listen that `ep_retire` kept, written back before
        /// this SETUP dispatch ended. It is the old session's: the host sends the new
        /// session's OUT only after it has seen the request's status, and the status
        /// was published inside this dispatch. A completion after it is the new session's.
        fn retire_late_out(self: *@This()) void {
            var kept = self.retire_kept_out;
            self.retire_kept_out = 0;
            while (kept != 0) : (kept &= kept - 1) {
                const num: u4 = @intCast(@ctz(kept) / 2);
                const ep: usb.types.Endpoint = .out(@fromBackingInt(num));
                var io: BufferWithdrawal = .{ .ep = ep };
                if (buffer_control[num].out.read().AVAILABLE_0 != 0 and !io.completion_pending()) continue;
                self.rearm_completed_out(ep, self.out_listen_lengths[num]) catch |err| {
                    self.interface.revoke(switch (err) {
                        error.Unavailable => .unavailable,
                        error.Detached => .detached,
                    });
                    return;
                };
            }
        }

        /// RP2040 B0/B1 (RP2040-E2) cannot retire an armed IN buffer in place: stop the whole
        /// function. Asserting RESETS.RESET.USBCTRL stops the SIE and clears
        /// SIE_CTRL.PULLUP_EN, so the host sees the device leave (RP2040 datasheet §§2.14,
        /// 4.1.4). It stays held until `restart_after_detach` runs `init` from poll.
        fn stop_for_detach(self: *@This()) usb.DeviceInterface.RetireError {
            resets.reset_block(.only(.usbctrl));
            self.detached_at = time.get_time_since_boot().to_us();
            self.retire_ep0();
            self.retire_kept_out = 0;
            configuration_generation +%= 1;
            return error.Detached;
        }

        /// Whether the pull-up has been off for the host-visible disconnect interval
        /// since the stop (USB 2.0 §7.1.7.3). Both readings count whole microseconds, so
        /// the hold ends only once they differ by more than the interval: the time elapsed
        /// is then more than the interval, never less.
        fn detach_held(self: *const @This()) bool {
            return time.get_time_since_boot().to_us() -% self.detached_at > detach_interval_ms * 1_000;
        }

        /// Releases the stopped owner in RAM alone, with USBCTRL still held in reset: the
        /// old request's flash-reset status and target are dropped without their callback,
        /// and no hardware teardown or `on_bus_reset` runs on it.
        fn release_detached_owner(self: *@This()) void {
            self.flash_reset_status = .idle;
            flash_reset = null;
        }

        /// After the detach hold, acquires USBCTRL again through `init`, which takes a new
        /// owner generation and rebuilds DPRAM for a fresh attachment.
        fn restart_after_detach(self: *@This()) void {
            if (!self.detach_held()) return;
            self.release_detached_owner();
            self.* = init();
        }

        fn bus_reset_latched() bool {
            // RP2040 datasheet §4.1.4 and RP2350 datasheet §12.7.5, SIE_STATUS.BUS_RESET:
            // the latch stays set until the poll acknowledges it.
            return peripherals.USB.SIE_STATUS.read().BUS_RESET != 0;
        }

        /// A fence that does not complete leaves buffer ownership unproved, and EP_ABORT
        /// holds only the addressed direction. Assert and hold RESETS.RESET.USBCTRL first,
        /// as `deinit` does: it stops the SIE and clears SIE_CTRL.PULLUP_EN (RP2040
        /// datasheet §§2.14, 4.1.4; RP2350 datasheet §§7.5.3, 12.7.5), so a panic handler
        /// that stops here leaves the host a detached device. Nothing touches DPRAM after
        /// the failed fence.
        fn controller_fault(comptime message: []const u8) noreturn {
            resets.reset_block(.only(.usbctrl));
            @panic(message);
        }

        /// Identifies the active configuration across polls and USBCTRL lifetimes.
        /// Advances when an active configuration is retired, including by deinit.
        pub fn get_configuration_generation(_: *const @This()) u32 {
            return configuration_generation;
        }

        fn ep_close_all(_: *usb.DeviceInterface) void {
            configuration_generation +%= 1;
            for (1..config.max_endpoints_count) |i| {
                const num: usb.types.Endpoint.Num = @fromBackingInt(@as(u4, @intCast(i)));
                withdraw_buffer(.in(num), 1);
                withdraw_buffer(.out(num), 1);
                endpoint_control[i - 1].in.write_raw(0);
                endpoint_control[i - 1].out.write_raw(0);
            }
        }

        fn ep_open(itf: *usb.DeviceInterface, desc: *const usb.descriptor.Endpoint) void {
            const ep = desc.endpoint;
            const attr = desc.attributes;
            log.debug(
                "ep open {t} {t} {{ type: {t}, sync: {t}, usage: {t}, size: {} }}",
                .{ ep.num, ep.dir, attr.transfer_type, attr.synchronisation, attr.usage, desc.max_packet_size.native() },
            );

            const self = from_interface(itf);

            assert(@backingInt(desc.endpoint.num) < config.max_endpoints_count);
            // EP0 is configured only while no request owns it.
            if (ep.num == .ep0 and self.ep0_owned) return;

            const ep_hard = self.hardware_endpoint_get_by_address(ep);

            assert(desc.max_packet_size.native() <= device_capabilities.max_packet_size);

            // The host can configure again without a bus reset (SET_CONFIGURATION), and `poll`
            // does not write the buffer control register on a bus reset either, so the endpoint
            // may be opened while a buffer from its previous configuration is still AVAILABLE,
            // or has completed without `poll` having seen it. Take it back, and set the PID so
            // that the first packet is DATA0. EP0 OUT is never aborted (`retire_ep0_out`);
            // with no request owning EP0, a completion found there has no transfer to fail.
            if (ep == comptime usb.types.Endpoint.out(.ep0))
                _ = retire_ep0_out()
            else
                withdraw_buffer(ep, 1);

            if (ep.num == .ep0) {
                // ep0 has fixed data buffer
                ep_hard.data_buffer = rp2xxx_buffers.ep0_buffer0();
            } else {
                // An endpoint keeps its buffer for as long as the device runs. It is opened
                // again every time the host selects the configuration, and nothing ever
                // returns DPRAM, so allocating on every open would use it up.
                const size = endpoint_buffer_size(desc);
                if (ep_hard.data_buffer.len == 0)
                    ep_hard.data_buffer = self.endpoint_alloc(size)
                else if (ep_hard.data_buffer.len < size)
                    @panic("USB endpoint reopened with a larger buffer");
                endpoint_control[@backingInt(ep.num) - 1].get(ep.dir).write(.{
                    .ENABLE = 1,
                    .INTERRUPT_PER_BUFF = 1,
                    .ENDPOINT_TYPE = @fromBackingInt(@backingInt(attr.transfer_type)),
                    .BUFFER_ADDRESS = rp2xxx_buffers.data_offset(ep_hard.data_buffer),
                });
            }
            @memset(ep_hard.data_buffer, 0);
        }

        /// Takes an endpoint's buffer back from the controller, armed or not: afterwards the
        /// buffer control register holds `pid` and nothing else, as `ep_listen` and
        /// `ep_writev` require, and `poll` reports no completion from before.
        fn withdraw_buffer(ep: usb.types.Endpoint, pid: u1) void {
            var io: BufferWithdrawal = .{ .ep = ep };
            usb.endpoint_buffer.withdraw(&io, pid) catch {
                // Retain EP_ABORT and DPRAM ownership until a reset. RP2040 datasheet
                // 4.1.4 and RP2350 datasheet 12.7.5, EP_ABORT_DONE: only DONE establishes
                // that software can modify the buffer control register.
                controller_fault("USB endpoint abort timed out: reset required");
            };
        }

        const BufferWithdrawal = struct {
            ep: usb.types.Endpoint,

            fn bit(self: *const @This()) u32 {
                return buffer_status_bit(@backingInt(self.ep.num), self.ep.dir == .out);
            }

            fn completion_pending(self: *const @This()) bool {
                return peripherals.USB.BUFF_STATUS.raw & self.bit() != 0;
            }

            fn write_control(self: *const @This(), state: BufferControlMmio.underlying_type) void {
                buffer_control[@backingInt(self.ep.num)].get(self.ep.dir).write(state);
            }

            fn settle_control(_: *const @This()) void {
                inline for (0..config.sync_noops) |_|
                    asm volatile ("nop");
            }

            pub fn begin_abort(self: *@This()) bool {
                const ctrl = buffer_control[@backingInt(self.ep.num)].get(self.ep.dir);
                if (ctrl.read().AVAILABLE_0 == 0 or !ep_abort_usable()) return false;
                // RP2040 datasheet 4.1.4 / RP2350 datasheet 12.7.5, EP_ABORT:
                // hold the endpoint at NAK until DONE grants access to its buffer.
                peripherals.USB.EP_ABORT.write_raw(self.bit());
                return true;
            }

            pub fn wait_abort(self: *@This()) bool {
                const deadline = time.deadline_in_us(ep_abort_timeout_us);
                while (peripherals.USB.EP_ABORT_DONE.raw & self.bit() == 0) {
                    if (deadline.is_reached_by(time.get_time_since_boot())) return false;
                }
                return true;
            }

            pub fn withdraw(self: *@This(), pid: u1) void {
                buffer_control[@backingInt(self.ep.num)].get(self.ep.dir).write(.{ .PID_0 = pid });
            }

            pub fn clear_completion(self: *@This()) void {
                peripherals.USB.BUFF_STATUS.write_raw(self.bit()); // W1C
            }

            pub fn end_abort(self: *@This()) void {
                peripherals.USB.EP_ABORT_DONE.write_raw(self.bit()); // W1C
                peripherals.USB.EP_ABORT.write_raw(0);
            }
        };

        /// How long `withdraw_buffer` waits for EP_ABORT_DONE: one full-speed frame. The controller
        /// reports the endpoint idle once a transaction in progress on it has ended, and
        /// a transaction ends within the frame it started in.
        const ep_abort_timeout_us = 1000;

        /// Erratum RP2040-E2: on RP2040 B0 and B1 the controller NAKs every endpoint forever
        /// once a transaction starts on an endpoint whose EP_ABORT bit is set, and the
        /// workaround is not to use EP_ABORT. Fixed in B2, and in the RP2350 (its datasheet,
        /// 12.7.2.1: "RP2350 fixes all RP2040 USB errata"). CHIP_ID.REVISION is 1 for B0
        /// and B1 and 2 for B2 (pico-sdk, `rp2040_chip_version`).
        fn ep_abort_usable() bool {
            return switch (controller_chip) {
                .RP2040 => peripherals.SYSINFO.CHIP_ID.read().REVISION >= 2,
                .RP2350 => true,
            };
        }

        fn endpoint_buffer_size(desc: *const usb.descriptor.Endpoint) u16 {
            // round up size to multiple of 64
            const size = std.mem.alignForward(u16, desc.max_packet_size.native(), 64);
            // double buffered Bulk endpoint
            return if (desc.attributes.transfer_type == .Bulk) 2 * size else size;
        }

        fn endpoint_alloc(self: *@This(), size: u16) []align(64) u8 {
            // Checked in every build mode: past this point the endpoint's buffer would lie
            // outside the DPRAM.
            if (self.data_buffer.len < size)
                @panic("USB DPRAM exhausted");

            defer self.data_buffer = @alignCast(self.data_buffer[size..]);
            return self.data_buffer[0..size];
        }
    };
}

/// Vendor reset interface for any RP2xxx Polled configuration.
pub fn ResetDriver(bootsel_activity_led: ?u6, interface_disable_mask: u32) type {
    const Descriptor = extern struct {
        reset_interface: usb.descriptor.Interface,
    };

    const Runtime = struct {
        interface: *usb.DeviceInterface,

        pub fn init(self: *@This(), _: anytype, _: *const Descriptor, interface: *usb.DeviceInterface) void {
            self.interface = interface;
        }

        pub fn class_request(self: *@This(), setup: *const usb.types.SetupPacket) ?[]const u8 {
            switch (setup.request) {
                0x01 => return if (handle_bootsel_request(
                    setup.value.native(),
                    bootsel_activity_led,
                    interface_disable_mask,
                )) usb.ack else usb.nak,
                0x02 => {
                    // Picotool uses a class/interface control request. The
                    // interface also historically accepted vendor requests.
                    const kind = setup.request_type.type;
                    if ((kind != .class and kind != .vendor) or setup.request_type.direction != .out or setup.length.native() != 0)
                        return usb.nak;
                    const reset = flash_reset orelse return usb.nak;
                    const target = reset.target orelse return usb.nak;
                    if (target.interface != self.interface) return usb.nak;
                    target.status.* = .requested;
                    return usb.ack;
                },
                else => return usb.nak,
            }
        }
    };

    return struct {
        itf_string: []const u8 = "",

        pub fn driver_info(
            self: @This(),
            comptime _: usb.DeviceCapabilities,
            alloc: *usb.DescriptorAllocator,
        ) usb.DriverInfo(Descriptor) {
            return .{
                .Runtime = Runtime,
                .descriptor = .{ .reset_interface = .{
                    .interface_number = alloc.next_itf(),
                    .alternate_setting = 0,
                    .num_endpoints = 0,
                    .interface_triple = .from(
                        .VendorSpecific,
                        @fromBackingInt(0x00),
                        @fromBackingInt(0x01),
                    ),
                    .interface_s = alloc.string(self.itf_string),
                } },
            };
        }
    };
}

fn handle_bootsel_request(value: u16, default_led: ?u6, interface_disable_mask: u32) bool {
    const led = if (value & 0x100 != 0)
        std.math.cast(u6, value >> 9) orelse return false
    else
        default_led;
    if (led) |pin| {
        if (pin >= @import("rom.zig").bootsel_gpio_count()) return false;
    }
    const itf_disable = (value & 0x7F) | interface_disable_mask;
    log.debug("Resetting to BOOTSEL. GPIO: {?d}, interface disable mask: {}", .{ led, itf_disable });
    // Pico SDK 2.3.0, pico_usb_reset/usb_reset.c: bit 7 is the
    // polarity of the GPIO override selected by bit 8.
    const active_low = value & 0x180 == 0x180;
    microzig.hal.rom.reset_to_usb_boot_with_gpio(led, itf_disable, active_low);
    return true;
}

const test_usb_core_available = @import("usb-test-options").has_usb_core;

const TestDevice = Polled(.{ .max_endpoints_count = 2, .sync_noops = 0 });

fn test_device(buffer: []align(64) u8) TestDevice {
    var dev = TestDevice.init();
    dev.endpoints[0][@backingInt(usb.types.Dir.in)].data_buffer = buffer;
    return dev;
}

test "USBCTRL teardown retires a configured runtime and holds the pull-up off before immediate reinit" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Device = Polled(.{});
    const Controller = test_controller(.{ .echo = usb.drivers.EchoExample{} });
    const Wrapper = struct {
        var closed_while_enabled: bool = false;

        fn close_all(itf: *usb.DeviceInterface) void {
            closed_while_enabled = resets.reset_done(.only(.usbctrl)) and
                peripherals.USB.MAIN_CTRL.read().CONTROLLER_EN != 0;
            Device.vtable.ep_close_all.?(itf);
        }
    };
    var controller: Controller = .init;
    var dev = Device.init();
    var vtable = dev.interface.vtable.*;
    vtable.ep_close_all = Wrapper.close_all;
    dev.interface.vtable = &vtable;
    test_setup(&dev, &controller, test_configuration_setup(1));
    const was_configured = controller.drivers() != null;
    const generation = dev.get_configuration_generation();
    const initial_pullup = peripherals.USB.SIE_CTRL.read().PULLUP_EN;
    time.detached_ms = 0;
    dev.deinit(&controller);

    var reopened = Device.init();
    defer reopened.deinit(&controller);
    try std.testing.expect(Wrapper.closed_while_enabled);
    try std.testing.expect(was_configured);
    try std.testing.expect(controller.drivers() == null);
    try std.testing.expectEqual(generation +% 1, reopened.get_configuration_generation());
    try std.testing.expectEqual(1, initial_pullup);
    try std.testing.expectEqual(2, time.detached_ms);
    try std.testing.expectEqual(1, peripherals.USB.SIE_CTRL.read().PULLUP_EN);
    test_setup(&reopened, &controller, test_configuration_setup(1));
    try std.testing.expect(controller.drivers() != null);
}

fn test_controller(comptime classes: anytype) type {
    return usb.DeviceController(.{
        .bcd_usb = .v2_00,
        .device_triple = .unspecified,
        .vendor = .{ .id = 0x1209, .str = "MicroZig" },
        .product = .{ .id = 1, .str = "test" },
        .bcd_device = .v1_00,
        .serial = "0",
        .device_capabilities = TestDevice.device_capabilities,
    }, &.{usb.Configuration(.{
        .attributes = .{ .self_powered = false },
        .max_current_ma = 50,
    }, classes)});
}

const TestController = test_controller(.{ .reset = ResetDriver(null, 0){} });

test "a retired handle cannot poll or deinitialize the next USBCTRL owner" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var retired = TestDevice.init();
    var old_controller: TestController = .init;
    retired.deinit(&old_controller);

    var active = TestDevice.init();
    var controller: TestController = .init;
    defer active.deinit(&controller);

    latch_setup(test_configuration_setup(1));
    retired.poll(&old_controller);
    try std.testing.expect(old_controller.drivers() == null);
    retired.deinit(&old_controller);
    try std.testing.expectEqual(1, peripherals.USB.SIE_STATUS.read().SETUP_REC);
    try std.testing.expectEqual(1, peripherals.USB.SIE_CTRL.read().PULLUP_EN);

    active.poll(&controller);
    try std.testing.expect(controller.drivers() != null);
    test_setup(&active, &controller, test_flash_setup(.class));
    try std.testing.expectEqual(.armed, active.flash_reset_status);
}

test "the RP2xxx reset class refuses flash reset without a registered Polled device" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Foreign = struct {
        writes: usize = 0,
        interface: usb.DeviceInterface = .{ .vtable = &vtable },

        const vtable: usb.DeviceInterface.VTable = .{
            .ep_writev = writev,
            .ep_readv = readv,
            .ep_listen = listen,
            .ep_open = open,
            .set_address = set_address,
        };

        fn writev(itf: *usb.DeviceInterface, _: usb.types.Endpoint.Num, _: []const []const u8) usb.types.PacketLength {
            const self: *@This() = @fieldParentPtr("interface", itf);
            self.writes += 1;
            return 0;
        }

        fn readv(_: *usb.DeviceInterface, _: usb.types.Endpoint.Num, _: []const []u8) usb.types.PacketLength {
            unreachable;
        }

        fn listen(_: *usb.DeviceInterface, _: usb.types.Endpoint.Num, _: usb.types.PacketLength) void {
            unreachable;
        }

        fn open(_: *usb.DeviceInterface, _: *const usb.descriptor.Endpoint) void {
            unreachable;
        }

        fn set_address(_: *usb.DeviceInterface, _: u7) void {
            unreachable;
        }
    };

    var controller: TestController = .init;
    var dev = TestDevice.init();
    dev.deinit(&controller);
    var foreign: Foreign = .{};
    controller.on_setup_req(&foreign.interface, &test_configuration_setup(1));
    try std.testing.expect(controller.drivers() != null);
    try std.testing.expectEqual(1, foreign.writes);

    for ([_]usb.types.RequestType.Type{ .class, .vendor }) |kind| {
        controller.on_setup_req(&foreign.interface, &test_flash_setup(kind));
        try std.testing.expectEqual(1, foreign.writes);
    }
}

fn test_configuration_setup(value: u16) usb.types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .out },
        .request = @backingInt(usb.types.SetupRequest.set_configuration),
        .value = .from(value),
        .index = .from(0),
        .length = .from(0),
    };
}

fn test_flash_setup(kind: usb.types.RequestType.Type) usb.types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .interface, .type = kind, .direction = .out },
        .request = 0x02,
        .value = .from(0),
        .index = .from(0),
        .length = .from(0),
    };
}

fn test_setup(dev: anytype, controller: anytype, setup: usb.types.SetupPacket) void {
    latch_setup(setup);
    dev.poll(controller);
}

fn latch_setup(setup: usb.types.SetupPacket) void {
    const words: [2]u32 = @bitCast(setup);
    peripherals.USB_DPRAM.SETUP_PACKET_LOW.write_raw(words[0]);
    peripherals.USB_DPRAM.SETUP_PACKET_HIGH.write_raw(words[1]);
    peripherals.USB.INTS.write(.{});
    peripherals.USB.SIE_STATUS.latch(.{ .SETUP_REC = 1 });
}

fn complete_status_in() void {
    buffer_control[0].in.modify(.{ .AVAILABLE_0 = 0 });
    peripherals.USB.BUFF_STATUS.raw |= 1;
    peripherals.USB.INTS.modify(.{ .BUFF_STATUS = 1 });
}

fn test_clear_halt_with_pending(dev: anytype, controller: anytype, ep: usb.types.Endpoint) !void {
    try dev.interface.ep_halt(ep);
    latch_setup(.{
        .request_type = .{ .recipient = .endpoint, .type = .standard, .direction = .out },
        .request = @backingInt(usb.types.SetupRequest.clear_feature),
        .value = .from(@backingInt(usb.types.FeatureSelector.EndpointHalt)),
        .index = .from(@as(u8, @bitCast(ep))),
        .length = .from(0),
    });
    peripherals.USB.INTS.modify(.{ .BUFF_STATUS = 1 });
    dev.poll(controller);
}

fn test_hid_out_retirement() !void {
    const Controller = test_controller(.{ .hid = usb.drivers.HID_Interrupt{
        .subclass = .Unspecified,
        .protocol = .NoneRequired,
        .poll_interval = 1,
        .report = comptime blk: {
            var builder: usb.HID_Report = .generic_desktop;
            builder.add_raw(.local_usage_enum(.{ .generic_desktop = .keyboard }));
            builder.add_raw(.{ .main_collection = .Application });
            builder.add_raw(.{ .global_report_id = 1 });
            builder.add_data_dynamic("modifiers", u8, .keyboard, .lctrl, 8, .in);
            builder.add_data_static(8, .out);
            builder.add_raw(.{ .global_report_id = 2 });
            builder.add_data_static(32, .out);
            break :blk builder.finalize();
        },
    } });
    var dev = Polled(.{ .sync_noops = 0 }).init();
    var controller: Controller = .init;
    defer dev.deinit(&controller);
    test_setup(&dev, &controller, test_configuration_setup(1));
    const hid = &controller.drivers().?.hid;
    const ep = hid.descriptor.ep_out.endpoint;
    const ep_num = @backingInt(ep.num);
    const ctrl = &buffer_control[ep_num].out;
    const pending = buffer_status_bit(ep_num, true);
    const buffer = dev.hardware_endpoint_get_by_address(ep).data_buffer;
    const stale = [_]u8{ 1, 0x34 };
    const fresh = [_]u8{ 2, 0x12, 0x56, 0x78, 0x9a };
    try std.testing.expectEqual(fresh.len, ctrl.read().LENGTH_0);
    try std.testing.expectEqual(1, ctrl.read().AVAILABLE_0);

    // A valid short report replaces the armed length before software sees OUT.
    @memcpy(buffer[0..stale.len], &stale);
    ctrl.modify(.{ .AVAILABLE_0 = 0, .FULL_0 = 1, .LENGTH_0 = stale.len });
    peripherals.USB.BUFF_STATUS.raw |= pending;
    try test_clear_halt_with_pending(&dev, &controller, ep);

    const rearmed = ctrl.read();
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & pending);
    try std.testing.expectEqual(0, rearmed.STALL);
    try std.testing.expectEqual(0, rearmed.PID_0);
    try std.testing.expectEqual(0, rearmed.FULL_0);
    try std.testing.expectEqual(fresh.len, rearmed.LENGTH_0);
    try std.testing.expectEqual(1, rearmed.AVAILABLE_0);
    try std.testing.expect(hid.receive_report_bytes() == null);

    @memcpy(buffer[0..fresh.len], &fresh);
    ctrl.modify(.{ .AVAILABLE_0 = 0, .FULL_0 = 1, .LENGTH_0 = fresh.len });
    peripherals.USB.BUFF_STATUS.raw |= pending;
    dev.poll(&controller);
    try std.testing.expectEqualSlices(u8, &fresh, hid.receive_report_bytes() orelse return error.MissingReport);
}

fn test_cdc_out_preservation() !void {
    const Controller = test_controller(.{ .serial = usb.drivers.CDC{} });
    var dev = Polled(.{ .sync_noops = 0 }).init();
    var controller: Controller = .init;
    defer dev.deinit(&controller);
    test_setup(&dev, &controller, test_configuration_setup(1));
    const serial = &controller.drivers().?.serial;
    const ep = serial.descriptor.ep_out.endpoint;
    const ep_num = @backingInt(ep.num);
    const ctrl = &buffer_control[ep_num].out;
    const buffer = dev.hardware_endpoint_get_by_address(ep).data_buffer;
    const packet = "pending";
    try std.testing.expectEqual(1, ctrl.read().AVAILABLE_0);
    @memcpy(buffer[0..packet.len], packet);
    ctrl.modify(.{ .AVAILABLE_0 = 0, .FULL_0 = 1, .LENGTH_0 = packet.len });
    peripherals.USB.BUFF_STATUS.raw |= buffer_status_bit(ep_num, true);

    try test_clear_halt_with_pending(&dev, &controller, ep);
    var received: [packet.len]u8 = undefined;
    _ = serial.read(&received); // Pull the completed packet into CDC's read buffer.
    const len = serial.read(&received);
    try std.testing.expectEqualStrings(packet, received[0..len]);
    try std.testing.expectEqual(0, ctrl.read().STALL);
    try std.testing.expectEqual(1, ctrl.read().AVAILABLE_0);
}

test "USBCTRL teardown reconciles flash status before cancelling a pending reboot" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Status = enum { armed, stale_latch, complete };
    for ([_]Status{ .armed, .stale_latch, .complete }) |status| {
        var controller: TestController = .init;
        var dev = TestDevice.init();
        const rom = microzig.hal.rom;
        rom.flash_resets = 0;
        test_setup(&dev, &controller, test_configuration_setup(1));
        test_setup(&dev, &controller, test_flash_setup(.class));
        const was_pending = dev.flash_reset_status == .armed;

        switch (status) {
            .armed => {},
            .stale_latch => peripherals.USB.BUFF_STATUS.raw |= 1,
            .complete => complete_status_in(),
        }
        dev.deinit(&controller);

        try std.testing.expect(was_pending);
        try std.testing.expect(dev.flash_reset_status == .idle);
        try std.testing.expectEqual(@intFromBool(status == .complete), rom.flash_resets);
        try std.testing.expect(controller.drivers() == null);
    }
}

test "the public reset class accepts BOOTSEL on a non-default RP2xxx configuration" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var buffer: [64]u8 align(64) = undefined;
    var dev = test_device(&buffer);
    var controller: TestController = .init;
    defer dev.deinit(&controller);
    test_setup(&dev, &controller, test_configuration_setup(1));

    const rom = microzig.hal.rom;
    rom.bootsel = .{ .gpio = null, .interfaces = 0 };
    peripherals.SYSINFO.PACKAGE_SEL.write(.{ .PACKAGE_SEL = 1 });
    var setup = test_flash_setup(.vendor);
    setup.request = 0x01;
    setup.value = .from((4 << 9) | 0x180 | 2);
    test_setup(&dev, &controller, setup);
    try std.testing.expectEqual(@as(?u6, 4), rom.bootsel.gpio);
    try std.testing.expect(rom.bootsel.active_low);
    try std.testing.expectEqual(2, rom.bootsel.interfaces);
}

test "the default RP2xxx device accepts reset requests through copied and wrapped vtables" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Device = Polled(.{});
    const Wrapper = struct {
        fn set_address(itf: *usb.DeviceInterface, address: u7) void {
            Device.vtable.set_address(itf, address);
        }
    };
    const Variant = enum { original, copied, wrapped };
    for ([_]Variant{ .original, .copied, .wrapped }) |variant| {
        var dev = Device.init();
        var vtable = dev.interface.vtable.*;
        if (variant == .wrapped) vtable.set_address = Wrapper.set_address;
        if (variant != .original) dev.interface.vtable = &vtable;

        var controller: TestController = .init;
        defer dev.deinit(&controller);
        const rom = microzig.hal.rom;
        rom.bootsel = .{ .gpio = null, .interfaces = 0 };
        rom.flash_resets = 0;
        test_setup(&dev, &controller, test_configuration_setup(1));
        var bootsel = test_flash_setup(.vendor);
        bootsel.request = 0x01;
        bootsel.value = .from(2);
        test_setup(&dev, &controller, bootsel);
        try std.testing.expectEqual(2, rom.bootsel.interfaces);
        try std.testing.expectEqual(null, rom.bootsel.gpio);

        test_setup(&dev, &controller, test_flash_setup(.class));
        try std.testing.expectEqual(1, buffer_control[0].in.read().AVAILABLE_0);
        try std.testing.expectEqual(0, rom.flash_resets);
        peripherals.USB.INTS.write(.{});
        complete_status_in();
        dev.poll(&controller);
        try std.testing.expectEqual(1, rom.flash_resets);
    }
}

test "reselection withdraws old RP2xxx buffers and advances the configuration generation" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var dev = Polled(.{ .sync_noops = 0 }).init();
    const Controller = test_controller(.{ .echo = usb.drivers.EchoExample{} });
    var controller: Controller = .init;
    defer dev.deinit(&controller);

    test_setup(&dev, &controller, test_configuration_setup(1));
    try std.testing.expect(controller.drivers() != null);
    const generation = dev.get_configuration_generation();

    // Put traffic on endpoints that the new configuration will not open.
    // This way ep_open cannot withdraw these buffers on behalf of ep_close_all.
    const echo = &controller.drivers().?.echo;
    var in_desc = echo.descriptor.ep_in;
    var out_desc = echo.descriptor.ep_out;
    const retired_ep: usb.types.Endpoint.Num = .ep15;
    const retired_num = @backingInt(retired_ep);
    in_desc.endpoint = .in(retired_ep);
    out_desc.endpoint = .out(retired_ep);
    dev.interface.ep_open(&in_desc);
    dev.interface.ep_open(&out_desc);
    try std.testing.expectEqual(3, dev.interface.ep_writev(retired_ep, &.{"old"}));
    dev.interface.ep_listen(retired_ep, 8);
    const in_control = &buffer_control[retired_num].in;
    const out_control = &buffer_control[retired_num].out;
    out_control.modify(.{ .AVAILABLE_0 = 0, .FULL_0 = 1, .LENGTH_0 = 3 });
    const pending = buffer_status_bit(retired_num, true);
    peripherals.USB.BUFF_STATUS.raw |= pending;
    try dev.interface.ep_halt(out_desc.endpoint);

    test_setup(&dev, &controller, test_configuration_setup(2));
    try std.testing.expect(controller.drivers() != null);
    try std.testing.expectEqual(generation, dev.get_configuration_generation());
    try std.testing.expectEqual(1, in_control.read().AVAILABLE_0);
    try std.testing.expectEqual(1, out_control.read().FULL_0);
    try std.testing.expectEqual(pending, peripherals.USB.BUFF_STATUS.raw & pending);
    try std.testing.expect(dev.interface.halted.contains(out_desc.endpoint));
    try std.testing.expectEqual(1, out_control.read().STALL);

    test_setup(&dev, &controller, test_configuration_setup(1));
    try std.testing.expect(controller.drivers() != null);
    try std.testing.expectEqual(generation +% 1, dev.get_configuration_generation());
    try std.testing.expectEqual(0, in_control.read().AVAILABLE_0);
    try std.testing.expectEqual(0, out_control.read().FULL_0);
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & pending);
    try std.testing.expect(!dev.interface.halted.contains(out_desc.endpoint));
    try std.testing.expectEqual(0, out_control.read().STALL);
    try std.testing.expectEqual(0, endpoint_control[retired_num - 1].in.read().ENABLE);
    try std.testing.expectEqual(0, endpoint_control[retired_num - 1].out.read().ENABLE);
}

test "flash reboot waits for EP0 status IN completion" {
    if (!test_usb_core_available) return error.SkipZigTest;

    for ([_]usb.types.RequestType.Type{ .class, .vendor }) |kind| {
        var buffer: [64]u8 align(64) = undefined;
        var dev = test_device(&buffer);
        var controller: TestController = .init;
        defer dev.deinit(&controller);
        const rom = microzig.hal.rom;
        rom.flash_resets = 0;
        test_setup(&dev, &controller, test_configuration_setup(1));
        test_setup(&dev, &controller, test_flash_setup(kind));

        const status = buffer_control[0].in.read();
        try std.testing.expectEqual(1, status.AVAILABLE_0);
        try std.testing.expectEqual(1, status.FULL_0);
        try std.testing.expectEqual(0, status.LENGTH_0);
        try std.testing.expectEqual(0, rom.flash_resets);

        // An unconfirmed EP0 status latch leaves the application running
        // while the data endpoint completion restores STALL.
        dev.interface.halted.set(.in(.ep1), true);
        peripherals.USB.BUFF_STATUS.raw = 0b0101;
        peripherals.USB.INTS.write(.{ .BUFF_STATUS = 1 });
        dev.poll(&controller);
        try std.testing.expectEqual(0, rom.flash_resets);
        try std.testing.expectEqual(1, peripherals.USB.BUFF_STATUS.raw);
        try std.testing.expectEqual(1, buffer_control[1].in.read().STALL);

        // Hardware releases the status buffer after the host takes it.
        complete_status_in();
        dev.poll(&controller);
        try std.testing.expectEqual(1, rom.flash_resets);
        try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw);
        try std.testing.expect(controller.drivers() != null);
        peripherals.USB.INTS.write(.{});
        dev.poll(&controller);
        try std.testing.expectEqual(1, rom.flash_resets);
    }
}

const FlashStatusRace = enum {
    setup,
    bus_reset,

    fn latch(event: FlashStatusRace) void {
        switch (event) {
            .setup => latch_setup(test_configuration_setup(1)),
            .bus_reset => peripherals.USB.SIE_STATUS.latch(.{ .BUS_RESET = 1 }),
        }
    }
};

test "a replacement SETUP or bus reset at the flash status arm cancels reboot" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Interrupt = struct {
        var after_arm: bool = undefined;
        var event: FlashStatusRace = undefined;

        fn latch_at_arm() void {
            // Poll samples SIE_STATUS for suspend before it acknowledges the SETUP;
            // the arm comes after that acknowledgment.
            if (peripherals.USB.SIE_STATUS.bits.SETUP_REC != 0) return;
            const available = buffer_control[0].in.read().AVAILABLE_0 != 0;
            if (available != after_arm) return;
            peripherals.USB.SIE_STATUS.on_read = null;
            event.latch();
        }
    };

    for ([_]FlashStatusRace{ .setup, .bus_reset }) |event| {
        for ([_]bool{ false, true }) |after_arm| {
            var dev = TestDevice.init();
            var controller: TestController = .init;
            defer dev.deinit(&controller);
            microzig.hal.rom.flash_resets = 0;
            test_setup(&dev, &controller, test_configuration_setup(1));

            Interrupt.event = event;
            Interrupt.after_arm = after_arm;
            peripherals.USB.SIE_STATUS.on_read = Interrupt.latch_at_arm;
            test_setup(&dev, &controller, test_flash_setup(.class));
            try std.testing.expect(peripherals.USB.SIE_STATUS.on_read == null);
            try std.testing.expectEqual(.idle, dev.flash_reset_status);
            try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
            try std.testing.expectEqual(0, buffer_control[0].in.read().STALL);
            try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & 1);
            dev.poll(&controller);
            try std.testing.expectEqual(0, microzig.hal.rom.flash_resets);
        }
    }
}

test "RP2040 B0/B1 stalls class and vendor flash requests without arming status" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Device = polled_for_chip(.{ .max_endpoints_count = 2, .sync_noops = 0 }, .RP2040);
    peripherals.SYSINFO.CHIP_ID.write(.{ .REVISION = 1 });
    defer peripherals.SYSINFO.CHIP_ID.write(.{ .REVISION = 2 });
    var dev = Device.init();
    var controller: TestController = .init;
    defer dev.deinit(&controller);
    microzig.hal.rom.flash_resets = 0;
    test_setup(&dev, &controller, test_configuration_setup(1));
    try std.testing.expect(controller.drivers() != null);

    for ([_]usb.types.RequestType.Type{ .class, .vendor }) |kind| {
        test_setup(&dev, &controller, test_flash_setup(kind));
        try std.testing.expectEqual(.idle, dev.flash_reset_status);
        try std.testing.expectEqual(1, buffer_control[0].in.read().STALL);
        try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
        try std.testing.expectEqual(0, microzig.hal.rom.flash_resets);
    }
}

test "a stale EP0 IN latch at flash status arm stalls the current request" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const InjectStaleCompletion = struct {
        fn write(itf: *usb.DeviceInterface, ep: usb.types.Endpoint.Num, data: []const []const u8) usb.types.PacketLength {
            peripherals.USB.BUFF_STATUS.raw |= 1;
            peripherals.USB.INTS.modify(.{ .BUFF_STATUS = 1 });
            return TestDevice.vtable.ep_writev(itf, ep, data);
        }
    };
    var vtable = TestDevice.vtable;
    vtable.ep_writev = InjectStaleCompletion.write;
    var dev = TestDevice.init();
    var controller: TestController = .init;
    defer dev.deinit(&controller);
    microzig.hal.rom.flash_resets = 0;
    test_setup(&dev, &controller, test_configuration_setup(1));

    dev.interface.vtable = &vtable;
    test_setup(&dev, &controller, test_flash_setup(.class));
    dev.interface.vtable = &TestDevice.vtable;

    try std.testing.expectEqual(.idle, dev.flash_reset_status);
    try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
    try std.testing.expectEqual(1, buffer_control[0].in.read().STALL);
    try std.testing.expectEqual(1, buffer_control[0].out.read().STALL);
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & 1);
    try std.testing.expectEqual(0, microzig.hal.rom.flash_resets);

    // The next SETUP can clear STALL and finish normally.
    test_setup(&dev, &controller, test_flash_setup(.class));
    try std.testing.expectEqual(0, buffer_control[0].in.read().STALL);
    complete_status_in();
    dev.poll(&controller);
    try std.testing.expectEqual(1, microzig.hal.rom.flash_resets);
}

test "co-latched EP0 IN completion and SETUP or reset cannot commit flash reboot" {
    if (!test_usb_core_available) return error.SkipZigTest;

    for ([_]FlashStatusRace{ .setup, .bus_reset }) |event| {
        var dev = TestDevice.init();
        var controller: TestController = .init;
        defer dev.deinit(&controller);
        microzig.hal.rom.flash_resets = 0;
        test_setup(&dev, &controller, test_configuration_setup(1));
        test_setup(&dev, &controller, test_flash_setup(.class));
        try std.testing.expectEqual(.armed, dev.flash_reset_status);

        event.latch();
        complete_status_in();
        dev.poll(&controller);
        try std.testing.expectEqual(.idle, dev.flash_reset_status);
        try std.testing.expectEqual(0, microzig.hal.rom.flash_resets);
        try std.testing.expectEqual(event == .setup, controller.drivers() != null);
    }
}

test "replacement SETUP cancels a flash reset with a stale status latch" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var buffer: [64]u8 align(64) = undefined;
    var dev = test_device(&buffer);
    var controller: TestController = .init;
    defer dev.deinit(&controller);
    const rom = microzig.hal.rom;
    rom.flash_resets = 0;

    test_setup(&dev, &controller, test_configuration_setup(1));
    test_setup(&dev, &controller, test_flash_setup(.class));
    try std.testing.expectEqual(1, buffer_control[0].in.read().AVAILABLE_0);
    peripherals.USB.BUFF_STATUS.raw = 1;
    latch_setup(test_configuration_setup(1));
    peripherals.USB.INTS.modify(.{ .BUFF_STATUS = 1 });
    dev.poll(&controller);

    try std.testing.expect(dev.flash_reset_status == .idle);
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw);
    try std.testing.expect(controller.drivers() != null);
    peripherals.USB.INTS.write(.{});
    complete_status_in();
    dev.poll(&controller);
    try std.testing.expectEqual(0, rom.flash_resets);
}

test "bus reset cancels a flash reset with a stale status latch" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var buffer: [64]u8 align(64) = undefined;
    var dev = test_device(&buffer);
    var controller: TestController = .init;
    defer dev.deinit(&controller);
    const rom = microzig.hal.rom;
    rom.flash_resets = 0;

    test_setup(&dev, &controller, test_configuration_setup(1));
    test_setup(&dev, &controller, test_flash_setup(.class));
    try std.testing.expectEqual(1, buffer_control[0].in.read().AVAILABLE_0);
    peripherals.USB.BUFF_STATUS.raw = 1;
    peripherals.USB.INTS.write(.{ .BUFF_STATUS = 1 });
    peripherals.USB.SIE_STATUS.latch(.{ .BUS_RESET = 1 });
    dev.poll(&controller);

    try std.testing.expect(dev.flash_reset_status == .idle);
    try std.testing.expect(controller.drivers() == null);
    try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
    test_setup(&dev, &controller, test_configuration_setup(1));
    peripherals.USB.INTS.write(.{});
    complete_status_in();
    dev.poll(&controller);
    try std.testing.expectEqual(0, rom.flash_resets);
}

test "the BOOTSEL reset request accepts GPIOs 32 through 47 only on the larger package" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Controller = test_controller(.{ .reset = ResetDriver(0, 2){} });
    var dev = TestDevice.init();
    var controller: Controller = .init;
    defer dev.deinit(&controller);
    test_setup(&dev, &controller, test_configuration_setup(1));

    const rom = microzig.hal.rom;
    const ep0_in = &buffer_control[0].in;
    var setup = test_flash_setup(.vendor);
    setup.request = 0x01;
    peripherals.SYSINFO.PACKAGE_SEL.write(.{ .PACKAGE_SEL = 0 });
    for (32..48) |pin| {
        setup.value = .from((@as(u16, @intCast(pin)) << 9) | 0x101);
        test_setup(&dev, &controller, setup);
        try std.testing.expectEqual(1, ep0_in.read().AVAILABLE_0);
        try std.testing.expectEqual(pin, rom.bootsel.gpio.?);
        try std.testing.expect(!rom.bootsel.active_low);
        try std.testing.expectEqual(3, rom.bootsel.interfaces);
    }
    setup.value = .from((48 << 9) | 0x100);
    test_setup(&dev, &controller, setup);
    try std.testing.expectEqual(1, ep0_in.read().STALL);
    try std.testing.expectEqual(@as(?u6, 47), rom.bootsel.gpio);

    peripherals.SYSINFO.PACKAGE_SEL.write(.{ .PACKAGE_SEL = 1 });
    setup.value = .from((32 << 9) | 0x100);
    test_setup(&dev, &controller, setup);
    try std.testing.expectEqual(1, ep0_in.read().STALL);
    try std.testing.expectEqual(@as(?u6, 47), rom.bootsel.gpio);

    setup.value = .from(0x80);
    test_setup(&dev, &controller, setup);
    try std.testing.expectEqual(1, ep0_in.read().AVAILABLE_0);
    try std.testing.expect(!rom.bootsel.active_low);
    try std.testing.expectEqual(@as(?u6, 0), rom.bootsel.gpio);
}

const test_regs = peripherals.USB;
const TestInterrupts = @TypeOf(test_regs.INTS.read());

const CountingController = struct {
    events: [16]u8 = undefined,
    len: usize = 0,
    /// wValue of the last dispatched SETUP.
    setup_value: ?u16 = null,

    fn record(self: *CountingController, event: u8) void {
        self.events[self.len] = event;
        self.len += 1;
    }

    fn expect(self: *const CountingController, expected: []const u8) !void {
        try std.testing.expectEqualStrings(expected, self.events[0..self.len]);
    }

    pub fn on_suspend(self: *CountingController, _: *usb.DeviceInterface) void {
        self.record('s');
    }

    pub fn on_resume(self: *CountingController, _: *usb.DeviceInterface) void {
        self.record('r');
    }

    pub fn on_setup_req(self: *CountingController, _: *usb.DeviceInterface, setup: *const usb.types.SetupPacket) void {
        self.setup_value = setup.value.native();
        self.record('p');
    }

    pub fn on_buffer(self: *CountingController, _: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {
        self.record('c');
    }

    pub fn on_bus_reset(self: *CountingController, _: *usb.DeviceInterface) void {
        self.record('b');
    }
};

fn init_suspend_test_device() TestDevice {
    time.now_us = 0;
    time.on_clock = null;
    return TestDevice.init();
}

fn suspend_test_device(dev: *TestDevice, ctl: *CountingController) !void {
    test_regs.SIE_STATUS.level = 1;
    time.now_us = 3_000;
    dev.poll(ctl);
    try std.testing.expectEqual(.suspended, dev.bus.bus_state);
    try std.testing.expectEqual(3_000, dev.bus.suspended_at.?);
}

/// Latch host events the way the controller does: SETUP and reset in SIE_STATUS as well.
fn latch_interrupts(flags: TestInterrupts) void {
    test_regs.INTS.write(flags);
    test_regs.SIE_STATUS.latch(.{ .SETUP_REC = flags.SETUP_REQ, .BUS_RESET = flags.BUS_RESET });
}

test "rp2xxx init enables the suspend and resume causes" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var dev = init_suspend_test_device();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    const enabled = test_regs.INTE.read();
    try std.testing.expectEqual(1, enabled.DEV_SUSPEND);
    try std.testing.expectEqual(1, enabled.DEV_RESUME_FROM_HOST);
}

test "rp2xxx takes a SETUP after its interrupt snapshot on the next poll" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Late = struct {
        fn latch() void {
            test_regs.SIE_STATUS.on_read = null;
            test_regs.SIE_STATUS.latch(.{ .SETUP_REC = 1 });
            test_regs.INTS.modify(.{ .DEV_SUSPEND = 1 });
            test_regs.SIE_STATUS.level = 1;
        }
    };
    var dev = init_suspend_test_device();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    time.now_us = 3_000;
    test_regs.SIE_STATUS.on_read = Late.latch;
    dev.poll(&ctl);
    try ctl.expect("s");
    try std.testing.expectEqual(1, test_regs.INTS.read().SETUP_REQ);

    dev.poll(&ctl);
    try ctl.expect("srps");
    try std.testing.expectEqual(.suspended, dev.bus.bus_state);
    try std.testing.expectEqual(0, test_regs.INTS.read().SETUP_REQ);
}

test "rp2xxx reconciles a dispatched completion before the sampled suspend" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Late = struct {
        fn complete() void {
            test_regs.SIE_STATUS.after_read = null;
            test_regs.BUFF_STATUS.raw |= 1 << 2;
            test_regs.SIE_STATUS.level = 0;
        }
    };
    var dev = init_suspend_test_device();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    try suspend_test_device(&dev, &ctl);

    // An older deferred OUT bit makes INTS.BUFF_STATUS visible. A distinct IN
    // completion arrives after SIE_STATUS has been sampled, before dispatch.
    const deferred = 1 << 3;
    buffer_control[1].out.write(.{ .AVAILABLE_0 = 1 });
    test_regs.BUFF_STATUS.raw = deferred;
    test_regs.INTS.modify(.{ .BUFF_STATUS = 1 });
    test_regs.SIE_STATUS.after_read = Late.complete;
    dev.poll(&ctl);
    try ctl.expect("srcs");
    try std.testing.expectEqual(.suspended, dev.bus.bus_state);
    try std.testing.expectEqual(deferred, test_regs.BUFF_STATUS.raw);
    dev.poll(&ctl);
    try ctl.expect("srcsr");
}

test "rp2xxx reconciles level changes during acknowledgment in both directions" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var dev = init_suspend_test_device();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    test_regs.INTS.modify(.{ .DEV_SUSPEND = 1 });
    test_regs.SIE_STATUS.level_at_ack = 1;
    dev.poll(&ctl);
    try ctl.expect("");
    try std.testing.expectEqual(1, test_regs.SIE_STATUS.ack.SUSPENDED);
    try std.testing.expectEqual(0, test_regs.SIE_STATUS.ack.RESUME);
    try std.testing.expectEqual(0, test_regs.INTS.read().DEV_SUSPEND);

    test_regs.INTS.modify(.{ .DEV_RESUME_FROM_HOST = 1 });
    test_regs.SIE_STATUS.level_at_ack = 0;
    dev.poll(&ctl);
    try ctl.expect("s");
    try std.testing.expectEqual(0, test_regs.SIE_STATUS.ack.SUSPENDED);
    try std.testing.expectEqual(1, test_regs.SIE_STATUS.ack.RESUME);
    try std.testing.expectEqual(0, test_regs.INTS.read().DEV_RESUME_FROM_HOST);

    dev.poll(&ctl);
    try ctl.expect("sr");
}

test "rp2xxx SOF-only resume and re-suspend refreshes the wakeup guard" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var dev = init_suspend_test_device();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    try suspend_test_device(&dev, &ctl);
    test_regs.SOF_RD.write(.{ .COUNT = 1 });
    time.now_us = 9_000;
    dev.poll(&ctl);
    try ctl.expect("sr");
    dev.poll(&ctl);
    try ctl.expect("srs");
    try std.testing.expectEqual(9_001, dev.bus.suspended_at.?);

    // INTS sees a completion, but it is still owned by the controller.
    test_regs.BUFF_STATUS.raw = 1 << 3;
    test_regs.INTS.modify(.{ .BUFF_STATUS = 1 });
    buffer_control[1].out.write(.{ .AVAILABLE_0 = 1 });
    dev.poll(&ctl);
    try ctl.expect("srs");
    try std.testing.expectEqual(1 << 3, test_regs.BUFF_STATUS.raw);
    try dev.interface.signal_resume();
    try std.testing.expect(dev.bus.wake_started >= 14_001);
    try std.testing.expectEqual(1, test_regs.SIE_CTRL.read().RESUME);
}

test "rp2xxx wakeup pre-checks preserve pending host activity" {
    if (!test_usb_core_available) return error.SkipZigTest;

    // A DEV_SUSPEND beside host activity is not acknowledged: the poll takes both.
    for ([_]TestInterrupts{
        .{ .DEV_RESUME_FROM_HOST = 1 },
        .{ .SETUP_REQ = 1 },
        .{ .BUS_RESET = 1 },
    }) |activity| for ([_]u1{ 0, 1 }) |dev_suspend| {
        var flags = activity;
        flags.DEV_SUSPEND = dev_suspend;
        var dev = init_suspend_test_device();
        var ctl: CountingController = .{};
        defer dev.deinit(&ctl);
        try suspend_test_device(&dev, &ctl);
        latch_interrupts(flags);
        try std.testing.expectError(error.NotSuspended, dev.interface.signal_resume());
        try std.testing.expectEqual(flags, test_regs.INTS.read());
        try std.testing.expectEqual(0, test_regs.SIE_CTRL.read().RESUME);
        dev.poll(&ctl);
        try std.testing.expectEqual(TestInterrupts{}, test_regs.INTS.read());
    };
    for ([_]u1{ 0, 1 }) |level| for ([_]u1{ 0, 1 }) |dev_suspend| {
        var dev = init_suspend_test_device();
        var ctl: CountingController = .{};
        defer dev.deinit(&ctl);
        try suspend_test_device(&dev, &ctl);
        test_regs.SIE_STATUS.level = level;
        test_regs.SOF_RD.write(.{ .COUNT = level });
        test_regs.INTS.modify(.{ .DEV_SUSPEND = dev_suspend });
        try std.testing.expectError(error.NotSuspended, dev.interface.signal_resume());
        try std.testing.expectEqual(0, test_regs.SIE_CTRL.read().RESUME);
        try std.testing.expectEqual(dev_suspend, test_regs.INTS.read().DEV_SUSPEND);
        dev.poll(&ctl);
        try ctl.expect("sr");
    };
}

test "rp2xxx wakeup acknowledges a DEV_SUSPEND that latched after the published suspend" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Late = struct {
        var at: u64 = 0;
        fn latch(now: u64) void {
            if (now < at) return;
            time.on_clock = null;
            test_regs.INTS.modify(.{ .DEV_SUSPEND = 1 });
        }
    };
    // Latched before the call (the bench case), and inside the guard wait.
    for ([_]?u64{ null, 6_000 }) |during_wait| {
        var dev = init_suspend_test_device();
        var ctl: CountingController = .{};
        defer dev.deinit(&ctl);
        defer time.on_clock = null;
        try suspend_test_device(&dev, &ctl);
        if (during_wait) |at| {
            Late.at = at;
            time.on_clock = Late.latch;
        } else test_regs.INTS.modify(.{ .DEV_SUSPEND = 1 });

        try dev.interface.signal_resume();
        // Only the suspend cause was acknowledged, after the first guard ended at
        // 8 ms, and the drive waited a full guard from that acknowledgment.
        try std.testing.expectEqual(@TypeOf(test_regs.SIE_STATUS.ack){ .SUSPENDED = 1 }, test_regs.SIE_STATUS.ack);
        try std.testing.expectEqual(TestInterrupts{}, test_regs.INTS.read());
        try std.testing.expect(dev.bus.wake_started >= 13_000);
        try std.testing.expectEqual(1, test_regs.SIE_CTRL.read().RESUME);
        try std.testing.expectEqual(.waking, dev.bus.bus_state);

        dev.poll(&ctl);
        try ctl.expect("s");
        test_regs.SOF_RD.write(.{ .COUNT = 1 });
        dev.poll(&ctl);
        try ctl.expect("sr");
    }
}

test "rp2xxx wakeup refuses a second DEV_SUSPEND inside the restarted guard" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Again = struct {
        fn latch(now: u64) void {
            if (now < 10_000) return;
            time.on_clock = null;
            test_regs.INTS.modify(.{ .DEV_SUSPEND = 1 });
        }
    };
    var dev = init_suspend_test_device();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    defer time.on_clock = null;
    try suspend_test_device(&dev, &ctl);
    test_regs.INTS.modify(.{ .DEV_SUSPEND = 1 });
    time.on_clock = Again.latch;

    try std.testing.expectError(error.NotSuspended, dev.interface.signal_resume());
    try std.testing.expectEqual(1, test_regs.INTS.read().DEV_SUSPEND);
    try std.testing.expectEqual(0, test_regs.SIE_CTRL.read().RESUME);
    try std.testing.expectEqual(.suspended, dev.bus.bus_state);
    const acknowledged_at = dev.bus.suspended_at.?;
    try std.testing.expect(acknowledged_at >= 8_000 and acknowledged_at < 10_000);

    // The poll takes the second cause as fresh evidence, with no second on_suspend.
    time.now_us = 20_000;
    dev.poll(&ctl);
    try ctl.expect("s");
    try std.testing.expectEqual(TestInterrupts{}, test_regs.INTS.read());
    try std.testing.expectEqual(20_000, dev.bus.suspended_at.?);
    try dev.interface.signal_resume();
    try std.testing.expect(dev.bus.wake_started >= 25_000);
    try std.testing.expectEqual(1, test_regs.SIE_CTRL.read().RESUME);
}

test "rp2xxx remote wakeup waits T_WTRSM and reports resume only on host activity" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var dev = init_suspend_test_device();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    try suspend_test_device(&dev, &ctl);
    try dev.interface.signal_resume();
    try std.testing.expect(dev.bus.wake_started >= 8_000);
    try std.testing.expectEqual(1, test_regs.SIE_CTRL.read().RESUME);

    test_regs.INTS.modify(.{ .DEV_RESUME_FROM_HOST = 1 });
    test_regs.SIE_STATUS.level = 0;
    time.now_us = 9_000;
    dev.poll(&ctl);
    time.now_us = 108_000;
    dev.poll(&ctl);
    try ctl.expect("s");
    try std.testing.expectEqual(.waking, dev.bus.bus_state);

    test_regs.SOF_RD.write(.{ .COUNT = 1 });
    dev.poll(&ctl);
    try ctl.expect("sr");
    try std.testing.expectEqual(.awake, dev.bus.bus_state);
}

test "rp2xxx two idle samples end an ignored wakeup silently" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var dev = init_suspend_test_device();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    try suspend_test_device(&dev, &ctl);
    try dev.interface.signal_resume();
    const started = dev.bus.wake_started;

    time.now_us = started + 17_999;
    dev.poll(&ctl);
    try std.testing.expectEqual(null, dev.bus.wake_idle_seen_at);
    time.now_us = started + 18_000;
    dev.poll(&ctl);
    try std.testing.expectEqual(started + 18_000, dev.bus.wake_idle_seen_at.?);
    time.now_us = started + 20_999;
    dev.poll(&ctl);
    try std.testing.expectEqual(.waking, dev.bus.bus_state);
    time.now_us = started + 21_000;
    dev.poll(&ctl);
    try std.testing.expectEqual(.suspended, dev.bus.bus_state);
    try ctl.expect("s");

    test_regs.SIE_CTRL.modify(.{ .RESUME = 0 });
    try dev.interface.signal_resume();
    try std.testing.expectEqual(1, test_regs.SIE_CTRL.read().RESUME);
    try ctl.expect("s");
}

test "rp2xxx bus reset reports resume from suspend and from a wakeup in progress" {
    if (!test_usb_core_available) return error.SkipZigTest;

    for ([_]bool{ false, true }) |waking| {
        var dev = init_suspend_test_device();
        var ctl: CountingController = .{};
        defer dev.deinit(&ctl);
        try suspend_test_device(&dev, &ctl);
        if (waking) try dev.interface.signal_resume();
        test_regs.SIE_STATUS.level = 0;
        latch_interrupts(.{ .BUS_RESET = 1 });
        dev.poll(&ctl);
        try ctl.expect("srb");
        try std.testing.expectEqual(.awake, dev.bus.bus_state);
        try std.testing.expectEqual(0, test_regs.INTS.read().BUS_RESET);
    }
}

test "rp2xxx bus reset from awake with level zero reports only reset" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var dev = init_suspend_test_device();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    latch_interrupts(.{ .BUS_RESET = 1 });
    dev.poll(&ctl);
    try ctl.expect("b");
    try std.testing.expectEqual(.awake, dev.bus.bus_state);
}

test "rp2xxx a counting controller sees suspend and resume alternate" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var dev = init_suspend_test_device();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    try suspend_test_device(&dev, &ctl);
    try dev.interface.signal_resume();
    test_regs.SIE_STATUS.level = 0;
    latch_interrupts(.{ .SETUP_REQ = 1 });
    dev.poll(&ctl);
    try ctl.expect("srp");

    test_regs.SIE_STATUS.level = 1;
    dev.poll(&ctl);
    dev.poll(&ctl);
    test_regs.SIE_STATUS.level = 0;
    latch_interrupts(.{ .BUS_RESET = 1 });
    dev.poll(&ctl);
    dev.poll(&ctl);
    try ctl.expect("srpsrb");
}

test "rp2xxx suspend and resume work without optional controller callbacks" {
    if (!test_usb_core_available) return error.SkipZigTest;

    const Controller = struct {
        pub fn on_setup_req(_: *@This(), _: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {}
        pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {}
        pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
    };
    var dev = init_suspend_test_device();
    var ctl: Controller = .{};
    defer dev.deinit(&ctl);
    test_regs.SIE_STATUS.level = 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(.suspended, dev.bus.bus_state);
    test_regs.SIE_STATUS.level = 0;
    dev.poll(&ctl);
    try std.testing.expectEqual(.awake, dev.bus.bus_state);
}

test "rp2xxx a retired handle cannot drive resume on the next USBCTRL owner" {
    if (!test_usb_core_available) return error.SkipZigTest;

    var retired = init_suspend_test_device();
    var old_ctl: CountingController = .{};
    try suspend_test_device(&retired, &old_ctl);
    retired.deinit(&old_ctl);

    var active = TestDevice.init();
    var ctl: CountingController = .{};
    defer active.deinit(&ctl);
    test_regs.SIE_STATUS.level = 1;
    try std.testing.expectError(error.NotSuspended, retired.interface.signal_resume());
    try std.testing.expectEqual(0, test_regs.SIE_CTRL.read().RESUME);
}

fn test_get_descriptor_setup(length: u16) usb.types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .in },
        .request = @backingInt(usb.types.SetupRequest.get_descriptor),
        .value = .from(0x0100),
        .index = .from(0),
        .length = .from(length),
    };
}

fn test_write_setup(length: u16) usb.types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .device, .type = .vendor, .direction = .out },
        .request = 0x42,
        .value = .from(0),
        .index = .from(0),
        .length = .from(length),
    };
}

fn complete_ep0_out(length: u10, full: u1) void {
    buffer_control[0].out.modify(.{ .AVAILABLE_0 = 0, .FULL_0 = full, .LENGTH_0 = length });
    peripherals.USB.BUFF_STATUS.raw |= 2;
    peripherals.USB.INTS.modify(.{ .BUFF_STATUS = 1 });
}

/// Listens for a control write's data and acknowledges each packet it is given.
const ListeningController = struct {
    packets: usize = 0,
    setups: usize = 0,

    pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, setup: *const usb.types.SetupPacket) void {
        self.setups += 1;
        if (setup.request_type.direction == .out and setup.length.native() != 0)
            itf.ep_listen(.ep0, 64)
        else
            _ = itf.ep_writev(.ep0, &.{"marker-A"});
    }

    pub fn on_buffer(self: *@This(), itf: *usb.DeviceInterface, comptime ep: usb.types.Endpoint) void {
        if (ep != comptime usb.types.Endpoint.out(.ep0)) return;
        var packet: [64]u8 = undefined;
        _ = itf.ep_readv(.ep0, &.{&packet});
        self.packets += 1;
        itf.ep_ack(.ep0);
    }

    pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
};

test "RP EP0 idle, open and reset leave ordinary OUT unarmed" {
    if (!test_usb_core_available) return error.SkipZigTest;
    var dev = TestDevice.init();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    try std.testing.expectEqual(0, buffer_control[0].out.read().AVAILABLE_0);
    latch_interrupts(.{ .BUS_RESET = 1 });
    dev.poll(&ctl);
    try std.testing.expectEqual(0, buffer_control[0].out.read().AVAILABLE_0);
    try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
}

test "RP never aborts an armed EP0 OUT but still aborts EP0 IN" {
    if (!test_usb_core_available) return error.SkipZigTest;
    var dev = TestDevice.init();
    var ctl: ListeningController = .{};
    defer dev.deinit(&ctl);
    // A control read arms its data IN and its status OUT.
    test_setup(&dev, &ctl, test_get_descriptor_setup(64));
    try std.testing.expectEqual(1, buffer_control[0].in.read().AVAILABLE_0);
    try std.testing.expectEqual(1, buffer_control[0].out.read().AVAILABLE_0);
    peripherals.USB.EP_ABORT.history = 0;
    test_setup(&dev, &ctl, test_get_descriptor_setup(64));
    // EP_ABORT on an armed OUT ACKs and discards the host's packet (observed on
    // RP2040 B2; not described in RP2040 Datasheet Table 429).
    try std.testing.expectEqual(0, peripherals.USB.EP_ABORT.history & buffer_status_bit(0, true));
    try std.testing.expect(peripherals.USB.EP_ABORT.history & buffer_status_bit(0, false) != 0);
    try std.testing.expectEqual(1, buffer_control[0].out.read().AVAILABLE_0);
}

/// A's EP0 OUT arm is still AVAILABLE when control write B listens: B fails with STALL.
fn expect_stale_ep0_out_retired(comptime Device: type, a: usb.types.SetupPacket) !void {
    var dev = Device.init();
    var ctl: ListeningController = .{};
    defer dev.deinit(&ctl);
    peripherals.USB.EP_STALL_ARM.raw = 0;
    peripherals.USB.EP_ABORT.history = 0;
    // A's OUT arm is published; B replaces A before the host's OUT packet completes.
    test_setup(&dev, &ctl, a);
    try std.testing.expectEqual(1, buffer_control[0].out.read().AVAILABLE_0);
    test_setup(&dev, &ctl, test_write_setup(8));
    try std.testing.expectEqual(2, ctl.setups);
    // B's status IN is refused at once; the armed OUT buffer is not touched.
    try std.testing.expectEqual(1, peripherals.USB.EP_STALL_ARM.raw);
    try std.testing.expectEqual(1, buffer_control[0].in.read().STALL);
    try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
    try std.testing.expectEqual(1, buffer_control[0].out.read().AVAILABLE_0);
    try std.testing.expectEqual(0, buffer_control[0].out.read().STALL);
    try std.testing.expectEqual(0, peripherals.USB.EP_ABORT.history & buffer_status_bit(0, true));
    complete_ep0_out(8, 1);
    dev.poll(&ctl);
    // The packet in A's buffer is neither delivered to B nor answered for it, and
    // B's further data OUT is refused too.
    try std.testing.expectEqual(0, ctl.packets);
    try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
    try std.testing.expectEqual(0, buffer_control[0].out.read().AVAILABLE_0);
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & 2);
    try std.testing.expectEqual(3, peripherals.USB.EP_STALL_ARM.raw);
    try std.testing.expectEqual(1, buffer_control[0].in.read().STALL);
    try std.testing.expectEqual(1, buffer_control[0].out.read().STALL);
    // The next SETUP recovers the pipe (the hardware clears EP_STALL_ARM on SETUP:
    // RP2040 Datasheet §4.1.2.8.1, RP2350 Datasheet §12.7.3.8.1).
    peripherals.USB.EP_STALL_ARM.raw = 0;
    test_setup(&dev, &ctl, test_write_setup(8));
    try std.testing.expectEqual(0, buffer_control[0].in.read().STALL);
    try std.testing.expectEqual(0, buffer_control[0].out.read().STALL);
    complete_ep0_out(8, 1);
    dev.poll(&ctl);
    try std.testing.expectEqual(1, ctl.packets);
    try std.testing.expectEqual(1, buffer_control[0].in.read().AVAILABLE_0);
}

test "RP control write after an unfinished control read's status arm fails with STALL" {
    if (!test_usb_core_available) return error.SkipZigTest;
    try expect_stale_ep0_out_retired(TestDevice, test_get_descriptor_setup(64));
}

test "RP stale EP0 OUT completion stalls nothing once a reset ends the newer transfer" {
    if (!test_usb_core_available) return error.SkipZigTest;
    var dev = TestDevice.init();
    var ctl: ListeningController = .{};
    defer dev.deinit(&ctl);
    peripherals.USB.EP_STALL_ARM.raw = 0;
    test_setup(&dev, &ctl, test_write_setup(8));
    test_setup(&dev, &ctl, test_write_setup(8));
    try std.testing.expectEqual(1, peripherals.USB.EP_STALL_ARM.raw);
    // A reset is latched with A's completion: B is no longer current, and the
    // completion, handled before the reset, stalls nothing.
    peripherals.USB.EP_STALL_ARM.raw = 0;
    complete_ep0_out(8, 1);
    latch_interrupts(.{ .BUS_RESET = 1, .BUFF_STATUS = 1 });
    dev.poll(&ctl);
    try std.testing.expectEqual(2, ctl.setups);
    try std.testing.expectEqual(0, ctl.packets);
    try std.testing.expectEqual(0, peripherals.USB.EP_STALL_ARM.raw);
}

test "RP stale EP0 OUT completion cannot advance a newer SETUP" {
    if (!test_usb_core_available) return error.SkipZigTest;
    try expect_stale_ep0_out_retired(TestDevice, test_write_setup(8));
}

test "RP2040 B0/B1 retires a stale EP0 OUT by generation without abort" {
    if (!test_usb_core_available) return error.SkipZigTest;
    peripherals.SYSINFO.CHIP_ID.write(.{ .REVISION = 1 });
    defer peripherals.SYSINFO.CHIP_ID.write(.{ .REVISION = 2 });
    peripherals.USB.EP_ABORT.history = 0;
    try expect_stale_ep0_out_retired(polled_for_chip(.{ .max_endpoints_count = 2, .sync_noops = 0 }, .RP2040), test_write_setup(8));
    try std.testing.expectEqual(0, peripherals.USB.EP_ABORT.history);
}

test "RP rejects an EP0 OUT completion without FULL or beyond its listen" {
    if (!test_usb_core_available) return error.SkipZigTest;
    for ([_][2]u10{ .{ 8, 0 }, .{ 65, 1 } }) |completion| {
        var dev = TestDevice.init();
        var ctl: ListeningController = .{};
        defer dev.deinit(&ctl);
        peripherals.USB.EP_STALL_ARM.raw = 0;
        test_setup(&dev, &ctl, test_write_setup(8));
        complete_ep0_out(completion[0], @intCast(completion[1]));
        dev.poll(&ctl);
        try std.testing.expectEqual(0, ctl.packets);
        try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
        // The rejected transfer fails with STALL in both directions.
        try std.testing.expectEqual(3, peripherals.USB.EP_STALL_ARM.raw);
        try std.testing.expectEqual(1, buffer_control[0].in.read().STALL);
        try std.testing.expectEqual(1, buffer_control[0].out.read().STALL);
    }
}

test "RP replacement during the SETUP snapshot prevents obsolete dispatch" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const Replacement = struct {
        fn latch() void {
            if (peripherals.USB.SIE_STATUS.ack.SETUP_REC == 0) return;
            peripherals.USB.SIE_STATUS.after_write = null;
            latch_setup(test_configuration_setup(0));
        }
    };
    var dev = TestDevice.init();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    peripherals.USB.SIE_STATUS.after_write = Replacement.latch;
    defer peripherals.USB.SIE_STATUS.after_write = null;
    test_setup(&dev, &ctl, test_configuration_setup(1));
    try ctl.expect("");
    try std.testing.expectEqual(1, peripherals.USB.SIE_STATUS.read().SETUP_REC);
    dev.poll(&ctl);
    try ctl.expect("p");
}

test "RP EP0 IN publication is withdrawn when a SETUP latches across AVAILABLE" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const Interrupt = struct {
        fn latch_at_arm() void {
            if (peripherals.USB.SIE_STATUS.bits.SETUP_REC != 0) return;
            if (buffer_control[0].in.read().AVAILABLE_0 == 0) return;
            peripherals.USB.SIE_STATUS.on_read = null;
            latch_setup(test_get_descriptor_setup(64));
        }
    };
    var dev = TestDevice.init();
    var ctl: ListeningController = .{};
    defer dev.deinit(&ctl);
    peripherals.USB.EP_ABORT.history = 0;
    peripherals.USB.SIE_STATUS.on_read = Interrupt.latch_at_arm;
    defer peripherals.USB.SIE_STATUS.on_read = null;
    test_setup(&dev, &ctl, test_get_descriptor_setup(64));
    try std.testing.expect(peripherals.USB.SIE_STATUS.on_read == null);
    // A's data is taken back under EP_ABORT before B is dispatched.
    try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
    try std.testing.expect(peripherals.USB.EP_ABORT.history & buffer_status_bit(0, false) != 0);
    try std.testing.expectEqual(1, ctl.setups);
    dev.poll(&ctl);
    try std.testing.expectEqual(2, ctl.setups);
    try std.testing.expectEqual(1, buffer_control[0].in.read().AVAILABLE_0);
}

test "RP status IN commits SET_ADDRESS only while its request is current" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const set_address: usb.types.SetupPacket = .{
        .request_type = .{ .recipient = .device, .type = .standard, .direction = .out },
        .request = @backingInt(usb.types.SetupRequest.set_address),
        .value = .from(5),
        .index = .from(0),
        .length = .from(0),
    };
    for ([_]bool{ false, true }) |replaced| {
        var dev = TestDevice.init();
        var controller: TestController = .init;
        defer dev.deinit(&controller);
        peripherals.USB.ADDR_ENDP.write(.{ .ADDRESS = 0 });
        test_setup(&dev, &controller, set_address);
        try std.testing.expectEqual(1, buffer_control[0].in.read().AVAILABLE_0);
        // A replacement co-latched with the status completion gives no ordering proof.
        if (replaced) latch_setup(test_get_descriptor_setup(18));
        complete_status_in();
        dev.poll(&controller);
        try std.testing.expectEqual(@as(u7, if (replaced) 0 else 5), peripherals.USB.ADDR_ENDP.read().ADDRESS);
        // A later completion of the next request never commits the dropped address.
        complete_status_in();
        dev.poll(&controller);
        try std.testing.expectEqual(@as(u7, if (replaced) 0 else 5), peripherals.USB.ADDR_ENDP.read().ADDRESS);
    }
}

test "RP a stale arm's data completion co-latched with a control write SETUP fails the write" {
    if (!test_usb_core_available) return error.SkipZigTest;
    var dev = TestDevice.init();
    var ctl: ListeningController = .{};
    defer dev.deinit(&ctl);
    peripherals.USB.EP_STALL_ARM.raw = 0;
    // Control read A leaves its status OUT armed. The host abandons A, sends SETUP B
    // (a control write) and B's first data packet, which A's arm ACKs, before a poll.
    test_setup(&dev, &ctl, test_get_descriptor_setup(64));
    latch_setup(test_write_setup(8));
    complete_ep0_out(8, 1);
    dev.poll(&ctl);
    // B's data cannot be told from data for A: B fails rather than waiting for it.
    try std.testing.expectEqual(0, ctl.packets);
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & 2);
    try std.testing.expectEqual(0, buffer_control[0].out.read().AVAILABLE_0);
    try std.testing.expectEqual(3, peripherals.USB.EP_STALL_ARM.raw);
    try std.testing.expectEqual(1, buffer_control[0].in.read().STALL);
    try std.testing.expectEqual(1, buffer_control[0].out.read().STALL);
}

test "RP a stale status ZLP co-latched with the next SETUP does not fail it" {
    if (!test_usb_core_available) return error.SkipZigTest;
    for ([_]u16{ 0, 8 }) |length| {
        var dev = TestDevice.init();
        var ctl: ListeningController = .{};
        defer dev.deinit(&ctl);
        peripherals.USB.EP_STALL_ARM.raw = 0;
        // A's status OUT completes and SETUP B follows before a poll: the normal case.
        test_setup(&dev, &ctl, test_get_descriptor_setup(64));
        latch_setup(test_write_setup(length));
        complete_ep0_out(0, 1);
        dev.poll(&ctl);
        try std.testing.expectEqual(2, ctl.setups);
        try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & 2);
        try std.testing.expectEqual(0, peripherals.USB.EP_STALL_ARM.raw);
        try std.testing.expectEqual(0, buffer_control[0].in.read().STALL);
        try std.testing.expectEqual(0, buffer_control[0].out.read().STALL);
        if (length == 0) {
            // No-data B answers with status IN at once.
            try std.testing.expectEqual(1, buffer_control[0].in.read().AVAILABLE_0);
            continue;
        }
        // Control write B listens for its first data packet, which is DATA1.
        try std.testing.expectEqual(1, buffer_control[0].out.read().AVAILABLE_0);
        try std.testing.expectEqual(1, buffer_control[0].out.read().PID_0);
        complete_ep0_out(8, 1);
        dev.poll(&ctl);
        try std.testing.expectEqual(1, ctl.packets);
        try std.testing.expectEqual(1, buffer_control[0].in.read().AVAILABLE_0);
    }
}

test "RP a stale arm's completion between SETUP retirement and the next listen is decided" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const Completion = struct {
        var length: u10 = 0;
        fn land() void {
            if (peripherals.USB.SIE_STATUS.ack.SETUP_REC == 0) return;
            peripherals.USB.SIE_STATUS.after_write = null;
            complete_ep0_out(length, 1);
        }
    };
    for ([_]u10{ 8, 0 }) |length| {
        var dev = TestDevice.init();
        var ctl: ListeningController = .{};
        defer dev.deinit(&ctl);
        peripherals.USB.EP_STALL_ARM.raw = 0;
        test_setup(&dev, &ctl, test_get_descriptor_setup(64));
        // A's status arm is still AVAILABLE when the SETUP branch retires it, and
        // completes before control write B's dispatch listens.
        Completion.length = length;
        peripherals.USB.SIE_STATUS.after_write = Completion.land;
        defer peripherals.USB.SIE_STATUS.after_write = null;
        test_setup(&dev, &ctl, test_write_setup(8));
        try std.testing.expect(peripherals.USB.SIE_STATUS.after_write == null);
        try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & 2);
        if (length != 0) {
            // Possibly B's data: B fails with STALL and is not armed over it.
            try std.testing.expectEqual(0, buffer_control[0].out.read().AVAILABLE_0);
            try std.testing.expectEqual(3, peripherals.USB.EP_STALL_ARM.raw);
            try std.testing.expectEqual(1, buffer_control[0].in.read().STALL);
            try std.testing.expectEqual(1, buffer_control[0].out.read().STALL);
            dev.poll(&ctl);
            try std.testing.expectEqual(0, ctl.packets);
            continue;
        }
        // A's status ZLP: B listens normally, with DATA1.
        try std.testing.expectEqual(0, peripherals.USB.EP_STALL_ARM.raw);
        try std.testing.expectEqual(1, buffer_control[0].out.read().AVAILABLE_0);
        try std.testing.expectEqual(1, buffer_control[0].out.read().PID_0);
        try std.testing.expectEqual(0, buffer_control[0].out.read().STALL);
        complete_ep0_out(8, 1);
        dev.poll(&ctl);
        try std.testing.expectEqual(1, ctl.packets);
    }
}

test "RP a refused SETUP never writes STALL over a stale AVAILABLE OUT arm" {
    if (!test_usb_core_available) return error.SkipZigTest;
    // Answers control reads and leaves every other request unanswered: a refusal.
    const Refusing = struct {
        pub fn on_setup_req(_: *@This(), itf: *usb.DeviceInterface, setup: *const usb.types.SetupPacket) void {
            if (setup.request_type.direction == .in) _ = itf.ep_writev(.ep0, &.{"marker-A"});
        }
        pub fn on_buffer(_: *@This(), _: *usb.DeviceInterface, comptime _: usb.types.Endpoint) void {}
        pub fn on_bus_reset(_: *@This(), _: *usb.DeviceInterface) void {}
    };
    var dev = TestDevice.init();
    var controller: Refusing = .{};
    defer dev.deinit(&controller);
    peripherals.USB.EP_STALL_ARM.raw = 0;
    // Control read A leaves its status OUT armed; B is refused.
    test_setup(&dev, &controller, test_get_descriptor_setup(18));
    try std.testing.expectEqual(1, buffer_control[0].out.read().AVAILABLE_0);
    test_setup(&dev, &controller, test_write_setup(0));
    // IN stalls at once; the OUT arm is left to the hardware.
    try std.testing.expectEqual(1, peripherals.USB.EP_STALL_ARM.raw);
    try std.testing.expectEqual(1, buffer_control[0].in.read().STALL);
    try std.testing.expectEqual(1, buffer_control[0].out.read().AVAILABLE_0);
    try std.testing.expectEqual(0, buffer_control[0].out.read().STALL);
    // Once the arm completes and is retired, OUT stalls too.
    complete_ep0_out(0, 1);
    dev.poll(&controller);
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & 2);
    try std.testing.expectEqual(3, peripherals.USB.EP_STALL_ARM.raw);
    try std.testing.expectEqual(1, buffer_control[0].out.read().STALL);
}

// CDC terminal sessions: retirement of the bulk pair at a DTR edge. See "CDC ACM
// terminal sessions" in docs/design/usb-device.md.

const CDC_Controller = test_controller(.{ .serial = usb.drivers.CDC{} });
const CDC_Device = Polled(.{ .sync_noops = 0 });

/// Forwards to a device controller and records what the poll dispatched to it.
fn Recording(comptime Inner: type) type {
    return struct {
        inner: Inner = .init,
        setups: usize = 0,
        resets: usize = 0,
        statuses: usize = 0,
        /// BUFF_STATUS bits of the completions handed to the controller.
        dispatched: u32 = 0,

        pub fn on_setup_req(self: *@This(), itf: *usb.DeviceInterface, setup: *const usb.types.SetupPacket) void {
            self.setups += 1;
            self.inner.on_setup_req(itf, setup);
        }

        pub fn on_buffer(self: *@This(), itf: *usb.DeviceInterface, comptime ep: usb.types.Endpoint) void {
            self.dispatched |= buffer_status_bit(@backingInt(ep.num), ep.dir == .out);
            self.inner.on_buffer(itf, ep);
        }

        pub fn on_ep0_status_in(self: *@This(), itf: *usb.DeviceInterface) void {
            self.statuses += 1;
            self.inner.on_ep0_status_in(itf);
        }

        pub fn on_bus_reset(self: *@This(), itf: *usb.DeviceInterface) void {
            self.resets += 1;
            self.inner.on_bus_reset(itf);
        }
    };
}

fn test_dtr_setup(dtr: bool) usb.types.SetupPacket {
    return .{
        .request_type = .{ .recipient = .interface, .type = .class, .direction = .out },
        .request = @backingInt(usb.drivers.CDC.ManagementRequestType.SetControlLineState),
        .value = .from(@intFromBool(dtr)),
        .index = .from(0),
        .length = .from(0),
    };
}

/// Counts `ep_retire` calls through a copied vtable and runs a hook after each one.
const RetireProbe = struct {
    var calls: usize = 0;
    var last: ?usb.DeviceInterface.RetireError = null;
    var before: ?*const fn () void = null;
    var after: ?*const fn () void = null;
    var vtable: usb.DeviceInterface.VTable = undefined;
    var inner: *const fn (*usb.DeviceInterface, usb.types.Endpoint, ?usb.types.PacketLength) usb.DeviceInterface.RetireError!void = undefined;

    fn install(itf: *usb.DeviceInterface) void {
        calls = 0;
        last = null;
        before = null;
        after = null;
        vtable = itf.vtable.*;
        inner = vtable.ep_retire orelse return;
        vtable.ep_retire = retire;
        itf.vtable = &vtable;
    }

    fn retire(itf: *usb.DeviceInterface, ep: usb.types.Endpoint, len: ?usb.types.PacketLength) usb.DeviceInterface.RetireError!void {
        calls += 1;
        if (before) |hook| hook();
        inner(itf, ep, len) catch |err| {
            last = err;
            if (after) |hook| hook();
            return err;
        };
        if (after) |hook| hook();
    }
};

const CDC_Fixture = struct {
    dev: CDC_Device,
    ctl: Recording(CDC_Controller),
    /// The bulk pair and notification endpoints, kept for after the drivers are retired.
    in: usb.types.Endpoint,
    out: usb.types.Endpoint,
    notifi: usb.types.Endpoint,

    fn init(self: *CDC_Fixture) void {
        time.on_clock = null;
        self.dev = CDC_Device.init();
        self.ctl = .{};
        RetireProbe.install(&self.dev.interface);
        test_setup(&self.dev, &self.ctl, test_configuration_setup(1));
        const descriptor = self.serial().descriptor;
        self.in = descriptor.ep_in.endpoint;
        self.out = descriptor.ep_out.endpoint;
        self.notifi = descriptor.ep_notifi.endpoint;
    }

    fn deinit(self: *CDC_Fixture) void {
        time.on_clock = null;
        self.dev.deinit(&self.ctl);
    }

    fn serial(self: *CDC_Fixture) *usb.drivers.CDC.Runtime {
        return &self.ctl.inner.drivers().?.serial;
    }

    fn endpoint(self: *const CDC_Fixture, dir: usb.types.Dir) usb.types.Endpoint {
        return switch (dir) {
            .in => self.in,
            .out => self.out,
        };
    }

    fn control(self: *CDC_Fixture, dir: usb.types.Dir) *volatile BufferControlMmio {
        return buffer_control[@backingInt(self.endpoint(dir).num)].get(dir);
    }

    fn bit(self: *CDC_Fixture, dir: usb.types.Dir) u32 {
        return buffer_status_bit(@backingInt(self.endpoint(dir).num), dir == .out);
    }

    fn notifi_bit(self: *CDC_Fixture) u32 {
        return buffer_status_bit(@backingInt(self.notifi.num), false);
    }

    fn dtr(self: *CDC_Fixture, level: bool) void {
        test_setup(&self.dev, &self.ctl, test_dtr_setup(level));
    }

    /// The host sends `data` into the armed OUT listen: the controller writes back
    /// FULL, LENGTH and AVAILABLE and latches the completion.
    fn host_out(self: *CDC_Fixture, data: []const u8) void {
        const buffer = self.dev.hardware_endpoint_get_by_address(self.endpoint(.out)).data_buffer;
        @memcpy(buffer[0..data.len], data);
        self.control(.out).modify(.{ .AVAILABLE_0 = 0, .FULL_0 = 1, .LENGTH_0 = @as(u10, @intCast(data.len)), .STALL = 0 });
        self.complete(.out);
    }

    /// The host takes the armed IN packet.
    fn host_in(self: *CDC_Fixture) void {
        self.control(.in).modify(.{ .AVAILABLE_0 = 0, .FULL_0 = 0, .STALL = 0 });
        self.complete(.in);
    }

    fn complete(self: *CDC_Fixture, dir: usb.types.Dir) void {
        peripherals.USB.BUFF_STATUS.raw |= self.bit(dir);
        peripherals.USB.INTS.modify(.{ .BUFF_STATUS = 1 });
    }

    /// Latches the DTR edge's SETUP and keeps the completions already latched visible.
    fn latch_dtr(self: *CDC_Fixture, level: bool) void {
        _ = self;
        const pending = peripherals.USB.INTS.read().BUFF_STATUS;
        latch_setup(test_dtr_setup(level));
        peripherals.USB.INTS.modify(.{ .BUFF_STATUS = pending });
    }

    fn write(self: *CDC_Fixture, data: []const u8) !void {
        try std.testing.expectEqual(data.len, self.serial().write(data));
        _ = self.serial().flush();
    }

    fn expect_idle_in(self: *CDC_Fixture, pid: u1, stall: u1) !void {
        const state = self.control(.in).read();
        try std.testing.expectEqual(0, state.AVAILABLE_0);
        try std.testing.expectEqual(0, state.FULL_0);
        try std.testing.expectEqual(0, state.LENGTH_0);
        try std.testing.expectEqual(pid, state.PID_0);
        try std.testing.expectEqual(stall, state.STALL);
    }

    fn expect_listen(self: *CDC_Fixture, pid: u1, stall: u1) !void {
        const state = self.control(.out).read();
        try std.testing.expectEqual(1, state.AVAILABLE_0);
        try std.testing.expectEqual(0, state.FULL_0);
        try std.testing.expectEqual(64, state.LENGTH_0);
        try std.testing.expectEqual(pid, state.PID_0);
        try std.testing.expectEqual(stall, state.STALL);
    }

    /// The new session's first packet is delivered once.
    fn expect_fresh_out_delivered(self: *CDC_Fixture) !void {
        self.ctl.dispatched = 0;
        self.host_out("new");
        self.dev.poll(&self.ctl);
        try std.testing.expectEqual(self.bit(.out), self.ctl.dispatched);
        var received: [64]u8 = undefined;
        // The first read pulls the completed packet into CDC's read buffer.
        try std.testing.expectEqual(0, self.serial().read(&received));
        const len = self.serial().read(&received);
        try std.testing.expectEqualStrings("new", received[0..len]);
        self.dev.poll(&self.ctl);
        try std.testing.expectEqual(0, self.serial().read(&received));
    }
};

test "RP CDC boundary retires an armed IN by abort and accounts a host ACK once" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const Ack = enum { none, before_boundary, at_fence, latched_only };
    const Fence = struct {
        var bit: u32 = 0;
        var control: *volatile BufferControlMmio = undefined;

        // The host's ACK lands while EP_ABORT waits for the transaction to end:
        // the STATUS writeback precedes DONE.
        fn writeback(mask: u32) void {
            if (mask & bit == 0) return;
            peripherals.USB.EP_ABORT.on_write = null;
            control.modify(.{ .AVAILABLE_0 = 0, .FULL_0 = 0 });
        }
    };
    for (std.enums.values(Ack)) |ack| {
        var f: CDC_Fixture = undefined;
        f.init();
        defer f.deinit();
        f.dtr(true);
        try f.write("abc");
        try std.testing.expectEqual(1, f.control(.in).read().AVAILABLE_0);
        try std.testing.expectEqual(0, f.control(.in).read().PID_0);
        switch (ack) {
            .none => {},
            .before_boundary => f.host_in(),
            .at_fence => {
                // BUFF_STATUS precedes the AVAILABLE writeback.
                f.complete(.in);
                Fence.bit = f.bit(.in);
                Fence.control = f.control(.in);
                peripherals.USB.EP_ABORT.on_write = Fence.writeback;
            },
            .latched_only => f.complete(.in),
        }
        f.ctl.dispatched = 0;
        f.latch_dtr(false);
        f.dev.poll(&f.ctl);
        peripherals.USB.EP_ABORT.on_write = null;

        const taken = ack != .none;
        try std.testing.expectEqual(.closed, f.serial().session().phase);
        try std.testing.expectEqual(0, f.ctl.dispatched & f.bit(.in));
        try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & f.bit(.in));
        // Only a buffer still AVAILABLE is fenced by EP_ABORT.
        if (ack != .before_boundary)
            try std.testing.expect(peripherals.USB.EP_ABORT.history & f.bit(.in) != 0);
        // A packet the host took keeps its PID; one it never took gives it back.
        try f.expect_idle_in(@intFromBool(!taken), 0);

        f.dtr(true);
        try f.write("d");
        try std.testing.expectEqual(@as(u1, @intFromBool(taken)), f.control(.in).read().PID_0);
    }
}

test "RP CDC boundary retires an owed or armed terminating ZLP" {
    if (!test_usb_core_available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |armed| {
        var f: CDC_Fixture = undefined;
        f.init();
        defer f.deinit();
        f.dtr(true);
        const full: [64]u8 = @splat('x');
        try f.write(&full);
        try std.testing.expectEqual(0, f.control(.in).read().PID_0);
        f.host_in();
        if (armed) {
            // The completion handler arms the ZLP that terminates the transfer.
            f.dev.poll(&f.ctl);
            const zlp = f.control(.in).read();
            try std.testing.expectEqual(1, zlp.AVAILABLE_0);
            try std.testing.expectEqual(0, zlp.LENGTH_0);
            try std.testing.expectEqual(1, zlp.PID_0);
        }
        f.ctl.dispatched = 0;
        f.latch_dtr(false);
        f.dev.poll(&f.ctl);
        // An owed ZLP is never armed and an armed one is taken back unsent: either way
        // the last PID the host took is the full packet's.
        try std.testing.expectEqual(0, f.ctl.dispatched & f.bit(.in));
        try f.expect_idle_in(0, 0);
        try std.testing.expect(f.serial().session().tx_idle);
        f.dtr(true);
        try f.write("d");
        try std.testing.expectEqual(1, f.control(.in).read().PID_0);
    }
}

test "RP CDC boundary keeps an empty OUT listen and scrubs a completed one" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const Out = enum { kept, completed, dispatched, status_before_writeback };
    const Writeback = struct {
        var control: *volatile BufferControlMmio = undefined;

        // The controller writes the buffer back while the retirement waits for it,
        // after SETUP dispatch has started.
        fn at_clock(_: u64) void {
            if (peripherals.USB.SIE_STATUS.bits.SETUP_REC != 0) return;
            time.on_clock = null;
            control.modify(.{ .AVAILABLE_0 = 0, .FULL_0 = 1, .LENGTH_0 = 3 });
        }
    };
    for (std.enums.values(Out)) |out| {
        var f: CDC_Fixture = undefined;
        f.init();
        defer f.deinit();
        f.dtr(true);
        try f.expect_listen(0, 0);
        switch (out) {
            .kept => {},
            .completed => f.host_out("old"),
            .dispatched => {
                // Delivered to the session but not read before the boundary.
                f.host_out("old");
                f.dev.poll(&f.ctl);
                try std.testing.expectEqual(f.bit(.out), f.ctl.dispatched);
            },
            .status_before_writeback => {
                f.complete(.out);
                Writeback.control = f.control(.out);
                time.on_clock = Writeback.at_clock;
            },
        }
        f.ctl.dispatched = 0;
        f.latch_dtr(false);
        f.dev.poll(&f.ctl);
        try std.testing.expect(time.on_clock == null);
        try std.testing.expectEqual(0, f.ctl.dispatched & f.bit(.out));
        try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & f.bit(.out));
        // A kept listen still expects DATA0; a consumed DATA0 is followed by DATA1.
        try f.expect_listen(@intFromBool(out != .kept), 0);
        try std.testing.expectEqual(0, f.serial().available());
        f.dtr(true);
        try f.expect_fresh_out_delivered();
    }
}

test "RP CDC boundary revalidates co-latched completions and preserves unrelated ones" {
    if (!test_usb_core_available) return error.SkipZigTest;
    var f: CDC_Fixture = undefined;
    f.init();
    defer f.deinit();
    f.dtr(true);
    try f.write("abc");
    f.host_in();
    f.host_out("old");
    peripherals.USB.BUFF_STATUS.raw |= f.notifi_bit();
    f.ctl.dispatched = 0;
    f.latch_dtr(false);
    f.dev.poll(&f.ctl);
    // The bulk completions belong to the retired session: the poll's snapshot is taken
    // after SETUP dispatch, and only the notification completion remains for it.
    try std.testing.expectEqual(f.notifi_bit(), f.ctl.dispatched);
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw);
    try f.expect_idle_in(0, 0);
    try f.expect_listen(1, 0);
}

test "RP CDC boundary keeps STALL on halted endpoints" {
    if (!test_usb_core_available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |busy| {
        var f: CDC_Fixture = undefined;
        f.init();
        defer f.deinit();
        f.dtr(true);
        if (busy) try f.write("abc");
        try f.dev.interface.ep_halt(f.endpoint(.in));
        try f.dev.interface.ep_halt(f.endpoint(.out));
        // A completed OUT buffer's STATUS writeback cleared STALL.
        if (busy) f.host_out("old");
        f.latch_dtr(false);
        f.dev.poll(&f.ctl);
        try std.testing.expect(f.dev.interface.halted.contains(f.endpoint(.in)));
        try std.testing.expect(f.dev.interface.halted.contains(f.endpoint(.out)));
        // An armed IN the host never took gives back its PID, as the idle one keeps it.
        try f.expect_idle_in(1, 1);
        try f.expect_listen(@intFromBool(busy), 1);
    }
}

test "RP CDC attributes a kept listen's completion during SETUP dispatch to the old session" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const Late = struct {
        var fixture: *CDC_Fixture = undefined;

        // The kept listen completes while the rise's status is being published.
        fn at_status(mask: u32) void {
            if (mask & 1 == 0 or peripherals.USB.SIE_STATUS.bits.SETUP_REC != 0) return;
            peripherals.USB.EP_ABORT.on_write = null;
            fixture.host_out("old");
        }
    };
    var f: CDC_Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.expect_listen(0, 0);
    // The first rise from Initial retires the pair in place on this controller.
    Late.fixture = &f;
    peripherals.USB.EP_ABORT.on_write = Late.at_status;
    f.ctl.dispatched = 0;
    f.dtr(true);
    try std.testing.expect(peripherals.USB.EP_ABORT.on_write == null);
    try std.testing.expectEqual(2, RetireProbe.calls);
    try std.testing.expectEqual(.open, f.serial().session().phase);
    try std.testing.expectEqual(0, f.ctl.dispatched & f.bit(.out));
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & f.bit(.out));
    try f.expect_listen(1, 0);
    try f.expect_fresh_out_delivered();
}

test "RP data IN submission with a latched bus reset revokes instead of arming" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const Controller = Recording(test_controller(.{ .echo = usb.drivers.EchoExample{} }));
    var dev = CDC_Device.init();
    var ctl: Controller = .{};
    defer dev.deinit(&ctl);
    test_setup(&dev, &ctl, test_configuration_setup(1));
    const ep = ctl.inner.drivers().?.echo.descriptor.ep_in.endpoint;
    peripherals.USB.SIE_STATUS.latch(.{ .BUS_RESET = 1 });
    try std.testing.expectEqual(0, dev.interface.ep_writev(ep.num, &.{"old"}));
    try std.testing.expectEqual(.unavailable, dev.interface.lifetime);
    try std.testing.expectEqual(0, buffer_control[@backingInt(ep.num)].in.read().AVAILABLE_0);
    // The next poll consumes the reset first and with it the SETUP and the completions
    // that latched before it.
    latch_setup(test_configuration_setup(1));
    const out_bit = buffer_status_bit(@backingInt(ctl.inner.drivers().?.echo.descriptor.ep_out.endpoint.num), true);
    peripherals.USB.BUFF_STATUS.raw |= out_bit;
    latch_interrupts(.{ .SETUP_REQ = 1, .BUFF_STATUS = 1, .BUS_RESET = 1 });
    const setups = ctl.setups;
    ctl.dispatched = 0;
    dev.poll(&ctl);
    try std.testing.expectEqual(1, ctl.resets);
    try std.testing.expectEqual(setups, ctl.setups);
    try std.testing.expectEqual(0, ctl.dispatched);
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw);
    try std.testing.expectEqual(0, peripherals.USB.SIE_STATUS.read().SETUP_REC);
    try std.testing.expectEqual(.live, dev.interface.lifetime);
}

test "RP poll that begins Unavailable consumes the reset before a co-latched SETUP" {
    if (!test_usb_core_available) return error.SkipZigTest;
    var dev = TestDevice.init();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    dev.interface.revoke(.unavailable);
    latch_setup(test_configuration_setup(1));
    peripherals.USB.BUFF_STATUS.raw |= 1 << 2;
    latch_interrupts(.{ .SETUP_REQ = 1, .BUFF_STATUS = 1, .BUS_RESET = 1 });
    dev.poll(&ctl);
    // Only the reset is reported; the SETUP and the completion are retired with it.
    try ctl.expect("b");
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw);
    try std.testing.expectEqual(0, peripherals.USB.SIE_STATUS.read().SETUP_REC);
    try std.testing.expectEqual(.live, dev.interface.lifetime);
    dev.poll(&ctl);
    try ctl.expect("b");
}

test "RP retires a SETUP and completions co-latched with the reset after an Unavailable exit" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const Reset = struct {
        fn latch() void {
            RetireProbe.before = null;
            peripherals.USB.SIE_STATUS.latch(.{ .BUS_RESET = 1 });
        }
    };
    var f: CDC_Fixture = undefined;
    f.init();
    defer f.deinit();
    f.dtr(true);
    try f.write("abc");
    const generation = f.ctl.inner.get_configuration_generation();

    RetireProbe.calls = 0;
    RetireProbe.before = Reset.latch;
    f.latch_dtr(false);
    f.dev.poll(&f.ctl);
    try std.testing.expectEqual(1, RetireProbe.calls);
    try std.testing.expectEqual(error.Unavailable, RetireProbe.last.?);
    try std.testing.expectEqual(.unavailable, f.dev.interface.lifetime);
    try std.testing.expect(f.ctl.inner.drivers() == null);
    // No reply and no STALL for the revoked request.
    try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
    try std.testing.expectEqual(0, buffer_control[0].in.read().STALL);

    // Before the next poll: a SETUP, the old request's status IN, the bulk pair and an
    // unrelated completion, all co-latched with the reset.
    latch_setup(test_get_descriptor_setup(18));
    buffer_control[0].in.modify(.{ .AVAILABLE_0 = 0 });
    peripherals.USB.BUFF_STATUS.raw |= 1 | f.bit(.in) | f.bit(.out) | f.notifi_bit();
    f.control(.in).modify(.{ .AVAILABLE_0 = 0 });
    f.control(.out).modify(.{ .AVAILABLE_0 = 0, .FULL_0 = 1, .LENGTH_0 = 3 });
    latch_interrupts(.{ .SETUP_REQ = 1, .BUFF_STATUS = 1, .BUS_RESET = 1 });
    const setups = f.ctl.setups;
    f.ctl.dispatched = 0;
    f.dev.poll(&f.ctl);
    try std.testing.expectEqual(setups, f.ctl.setups);
    try std.testing.expectEqual(0, f.ctl.dispatched);
    try std.testing.expectEqual(0, f.ctl.statuses);
    try std.testing.expectEqual(1, f.ctl.resets);
    try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw);
    const status = peripherals.USB.SIE_STATUS.read();
    try std.testing.expectEqual(0, status.SETUP_REC);
    try std.testing.expectEqual(0, status.BUS_RESET);
    try std.testing.expectEqual(.live, f.dev.interface.lifetime);
    try std.testing.expect(generation != f.ctl.inner.get_configuration_generation());
    try std.testing.expectEqual(0, f.control(.in).read().AVAILABLE_0);
    try std.testing.expectEqual(0, f.control(.out).read().AVAILABLE_0);

    // Nothing is left for a later poll, and the fresh lifetime enumerates.
    f.dev.poll(&f.ctl);
    try std.testing.expectEqual(setups, f.ctl.setups);
    test_setup(&f.dev, &f.ctl, test_configuration_setup(1));
    try std.testing.expectEqual(.initial, f.serial().session().phase);
}

test "RP discards a SETUP latched together with a bus reset" {
    if (!test_usb_core_available) return error.SkipZigTest;
    // Latches a second SETUP once poll has acknowledged the co-latched one's SETUP_REC.
    const Late = struct {
        fn latch() void {
            if (peripherals.USB.SIE_STATUS.ack.SETUP_REC == 0) return;
            peripherals.USB.SIE_STATUS.after_write = null;
            latch_setup(test_configuration_setup(2));
        }
    };
    var dev = TestDevice.init();
    var ctl: CountingController = .{};
    defer dev.deinit(&ctl);
    peripherals.USB.SIE_STATUS.after_write = Late.latch;
    defer peripherals.USB.SIE_STATUS.after_write = null;
    latch_setup(test_configuration_setup(1));
    latch_interrupts(.{ .SETUP_REQ = 1, .BUS_RESET = 1 });
    dev.poll(&ctl);
    try ctl.expect("b");
    try std.testing.expectEqual(null, ctl.setup_value);
    try std.testing.expectEqual(0, peripherals.USB.SIE_STATUS.read().BUS_RESET);
    try std.testing.expectEqual(1, peripherals.USB.SIE_STATUS.read().SETUP_REC);
    dev.poll(&ctl);
    try ctl.expect("bp");
    try std.testing.expectEqual(2, ctl.setup_value.?);
}

test "RP CDC boundary returns Unavailable for a bus reset at each step" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const Sweep = struct {
        var at: usize = 0;
        var reads: usize = 0;
        var fired = false;
        var in_at_latch: u32 = 0;
        var out_at_latch: u32 = 0;
        var fixture: *CDC_Fixture = undefined;

        fn count() void {
            reads += 1;
            if (reads != at) return;
            fired = true;
            in_at_latch = fixture.control(.in).raw;
            out_at_latch = fixture.control(.out).raw;
            peripherals.USB.SIE_STATUS.latch(.{ .BUS_RESET = 1 });
        }
    };
    var hits: usize = 0;
    var unavailable: usize = 0;
    var step: usize = 1;
    while (step < 100) : (step += 1) {
        var f: CDC_Fixture = undefined;
        f.init();
        defer f.deinit();
        f.dtr(true);
        try f.write("abc");
        f.host_out("old");
        f.latch_dtr(false);
        f.ctl.dispatched = 0;
        RetireProbe.calls = 0;
        Sweep.at = step;
        Sweep.reads = 0;
        Sweep.fired = false;
        Sweep.fixture = &f;
        peripherals.USB.SIE_STATUS.on_read = Sweep.count;
        f.dev.poll(&f.ctl);
        peripherals.USB.SIE_STATUS.on_read = null;
        if (!Sweep.fired) break;
        hits += 1;

        if (f.dev.interface.lifetime == .unavailable) {
            unavailable += 1;
            try std.testing.expectEqual(error.Unavailable, RetireProbe.last.?);
            // Nothing is published once the reset has latched: no bulk arm, no reply.
            if (f.control(.out).read().AVAILABLE_0 != 0)
                try std.testing.expectEqual(Sweep.out_at_latch, f.control(.out).raw);
            if (f.control(.in).read().AVAILABLE_0 != 0)
                try std.testing.expectEqual(Sweep.in_at_latch, f.control(.in).raw);
            try std.testing.expectEqual(0, buffer_control[0].in.read().AVAILABLE_0);
            try std.testing.expectEqual(0, buffer_control[0].in.read().STALL);
        }
        // A retirement that started dispatches no completion of the old session.
        if (RetireProbe.calls != 0)
            try std.testing.expectEqual(0, f.ctl.dispatched & (f.bit(.in) | f.bit(.out)));

        f.dev.poll(&f.ctl);
        try std.testing.expectEqual(1, f.ctl.resets);
        try std.testing.expectEqual(0, f.ctl.statuses);
        try std.testing.expectEqual(.live, f.dev.interface.lifetime);
        try std.testing.expect(f.ctl.inner.drivers() == null);
        try std.testing.expectEqual(0, peripherals.USB.BUFF_STATUS.raw & (f.bit(.in) | f.bit(.out)));
        try std.testing.expectEqual(0, f.control(.in).read().AVAILABLE_0);
        try std.testing.expectEqual(0, f.control(.out).read().AVAILABLE_0);
    }
    try std.testing.expect(step < 100);
    try std.testing.expect(unavailable >= 4);
    try std.testing.expect(hits > unavailable);
}

test "RP2040 B0/B1 CDC fall stops USBCTRL, holds the detach and reacquires from poll" {
    if (!test_usb_core_available) return error.SkipZigTest;
    const Device = polled_for_chip(.{ .sync_noops = 0 }, .RP2040);
    const Sentinel = struct {
        var touched = false;
        var registers: @TypeOf(peripherals.USB.*) = undefined;
        var dpram: @TypeOf(peripherals.USB_DPRAM.*) = undefined;
        var stopped_at: u64 = 0;

        fn touch() void {
            touched = true;
        }

        // After Detached nothing may touch the controller or its DPRAM.
        fn arm() void {
            stopped_at = time.now_us;
            peripherals.USB.SIE_STATUS.on_read = touch;
            registers = peripherals.USB.*;
            dpram = peripherals.USB_DPRAM.*;
        }

        fn expect_untouched() !void {
            try std.testing.expect(!touched);
            try std.testing.expect(std.mem.eql(u8, std.mem.asBytes(&registers), std.mem.asBytes(peripherals.USB)));
            try std.testing.expect(std.mem.eql(u8, std.mem.asBytes(&dpram), std.mem.asBytes(peripherals.USB_DPRAM)));
        }
    };
    peripherals.SYSINFO.CHIP_ID.write(.{ .REVISION = 1 });
    defer peripherals.SYSINFO.CHIP_ID.write(.{ .REVISION = 2 });
    time.on_clock = null;
    microzig.hal.rom.flash_resets = 0;
    var dev = Device.init();
    var ctl: Recording(CDC_Controller) = .{};
    defer dev.deinit(&ctl);
    try std.testing.expect(dev.interface.retire_by_detach);
    RetireProbe.install(&dev.interface);
    test_setup(&dev, &ctl, test_configuration_setup(1));
    const serial = &ctl.inner.drivers().?.serial;
    const ep_in = serial.descriptor.ep_in.endpoint;
    const ep_out = serial.descriptor.ep_out.endpoint;
    const notifi = serial.descriptor.ep_notifi.endpoint;

    // The first rise of an attachment does not detach.
    test_setup(&dev, &ctl, test_dtr_setup(true));
    try std.testing.expectEqual(0, RetireProbe.calls);
    try std.testing.expectEqual(.open, serial.session().phase);
    try std.testing.expectEqual(1, buffer_control[0].in.read().AVAILABLE_0);
    try std.testing.expectEqual(3, serial.write("abc"));
    _ = serial.flush();
    const generation = ctl.inner.get_configuration_generation();
    const owner = dev.owner_generation;

    // The fall's SETUP with the rise's status, the bulk pair and the notification
    // all completed and pending.
    latch_setup(test_dtr_setup(false));
    buffer_control[0].in.modify(.{ .AVAILABLE_0 = 0 });
    buffer_control[@backingInt(ep_in.num)].in.modify(.{ .AVAILABLE_0 = 0 });
    buffer_control[@backingInt(ep_out.num)].out.modify(.{ .AVAILABLE_0 = 0, .FULL_0 = 1, .LENGTH_0 = 3 });
    peripherals.USB.BUFF_STATUS.raw |= 1 | buffer_status_bit(@backingInt(ep_in.num), false) |
        buffer_status_bit(@backingInt(ep_out.num), true) | buffer_status_bit(@backingInt(notifi.num), false);
    peripherals.USB.INTS.modify(.{ .BUFF_STATUS = 1 });
    ctl.dispatched = 0;
    RetireProbe.after = Sentinel.arm;
    Sentinel.touched = false;
    dev.poll(&ctl);
    try std.testing.expectEqual(1, RetireProbe.calls);
    try std.testing.expectEqual(error.Detached, RetireProbe.last.?);
    try std.testing.expectEqual(.detached, dev.interface.lifetime);
    try std.testing.expectEqual(0, ctl.dispatched);
    try std.testing.expectEqual(0, ctl.statuses);
    try std.testing.expectEqual(0, ctl.resets);
    try std.testing.expect(ctl.inner.drivers() == null);
    try std.testing.expect(generation != ctl.inner.get_configuration_generation());
    try std.testing.expect(!resets.reset_done(.only(.usbctrl)));
    try std.testing.expectEqual(0, peripherals.USB.SIE_CTRL.read().PULLUP_EN);
    try Sentinel.expect_untouched();

    // An old flash-reset target and armed status are released without their callback.
    var old_handle = dev;
    flash_reset.?.target = .{ .interface = &dev.interface, .status = &dev.flash_reset_status };
    dev.flash_reset_status = .armed;

    // The hold lasts at least the detach interval from the stop.
    time.now_us = Sentinel.stopped_at + detach_interval_ms * 1_000 - 1;
    dev.poll(&ctl);
    try std.testing.expectEqual(.detached, dev.interface.lifetime);
    try Sentinel.expect_untouched();
    time.now_us = Sentinel.stopped_at + detach_interval_ms * 1_000;
    dev.poll(&ctl);
    try std.testing.expectEqual(.live, dev.interface.lifetime);
    try std.testing.expect(owner != dev.owner_generation);
    try std.testing.expect(!old_handle.owns_usbctrl());
    try std.testing.expect(flash_reset.?.target == null);
    try std.testing.expectEqual(.idle, dev.flash_reset_status);
    try std.testing.expectEqual(0, microzig.hal.rom.flash_resets);
    try std.testing.expectEqual(0, ctl.resets);
    try std.testing.expect(dev.interface.retire_by_detach);
    try std.testing.expect(resets.reset_done(.only(.usbctrl)));
    try std.testing.expectEqual(1, peripherals.USB.SIE_CTRL.read().PULLUP_EN);

    // The fresh attachment enumerates, and its first rise does not detach.
    RetireProbe.install(&dev.interface);
    latch_interrupts(.{ .BUS_RESET = 1 });
    dev.poll(&ctl);
    test_setup(&dev, &ctl, test_configuration_setup(1));
    const fresh = &ctl.inner.drivers().?.serial;
    try std.testing.expectEqual(.initial, fresh.session().phase);
    test_setup(&dev, &ctl, test_dtr_setup(true));
    try std.testing.expectEqual(0, RetireProbe.calls);
    try std.testing.expectEqual(.open, fresh.session().phase);
    try std.testing.expectEqual(3, fresh.write("new"));
    _ = fresh.flush();
    try std.testing.expectEqual(1, buffer_control[@backingInt(ep_in.num)].in.read().AVAILABLE_0);
    try std.testing.expectEqual(0, buffer_control[@backingInt(ep_in.num)].in.read().PID_0);
    try std.testing.expectEqual(1, buffer_control[@backingInt(ep_out.num)].out.read().AVAILABLE_0);
}
