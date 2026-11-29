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
        };

        endpoints: [config.max_endpoints_count][2]HardwareEndpointData,
        out_listen_lengths: [config.max_endpoints_count]u10 = @splat(0),
        control: usb.ControlRequest = .{},
        flash_reset_status: FlashResetStatus = .idle,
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

            // Check which interrupt flags are set.
            const ints = peripherals.USB.INTS.read();
            const observed = self.bus.sample(ints);
            var packet = false;

            // Co-latched SETUP or reset makes EP0 completion ownership ambiguous.
            if (self.finish_latched_flash_reset()) return;

            // Setup request received?
            if (ints.SETUP_REQ != 0) {
                log.debug("-- setup request --", .{});
                self.flash_reset_status = .idle;

                // Withdraw data, stale completions and STALL from the old transfer.
                // USB 2.0, 5.5.5; RP2040 datasheet 4.1.4, EP_STALL_ARM;
                // RP2350 datasheet 12.7.5, EP_STALL_ARM. Next packet is DATA1.
                withdraw_buffer(.in(.ep0), 0);

                // A new SETUP cancels the preceding OUT data/status buffer too
                // (USB 2.0, 5.5.5). The next OUT data packet starts at DATA1.
                withdraw_buffer(.out(.ep0), 0);
                // Clear this status flag only (RP2040 datasheet 4.1.4, SIE_STATUS).
                peripherals.USB.SIE_STATUS.write(.{ .SETUP_REC = 1 });

                // The SVD exposes this buffer as two 32-bit registers.
                const setup: usb.types.SetupPacket = @bitCast([2]u32{
                    peripherals.USB_DPRAM.SETUP_PACKET_LOW.raw,
                    peripherals.USB_DPRAM.SETUP_PACKET_HIGH.raw,
                });

                log.debug("setup {any}", .{setup});
                self.control.setup(&setup);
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
                controller.on_setup_req(&self.interface, &setup);
                if (self.flash_reset_status == .requested) self.flash_reset_status = .idle;
                if (self.control.needs_stall() and !ep0_superseded()) self.stall_control();
            }

            // Events on one or more buffers?
            if (ints.BUFF_STATUS != 0) {
                log.debug("-- buffer status --", .{});

                const buff_status = peripherals.USB.BUFF_STATUS.raw;

                inline for (0..2 * config.max_endpoints_count) |shift| {
                    const bit = @as(u32, 1) << shift;
                    if (buff_status & bit != 0) {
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
                            // callback can arm another packet on a halted endpoint.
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
                            const control_out = ep == usb.types.Endpoint.out(.ep0);
                            if (!control_out or self.control.out_packet()) {
                                self.bus.before_packet(controller, &self.interface, &packet);
                                controller.on_buffer(&self.interface, ep);
                                if (control_out and self.control.needs_stall()) self.stall_control();
                            }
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
            if (ints.BUS_RESET != 0) {
                log.debug("-- bus reset --", .{});

                peripherals.USB.SIE_STATUS.write(.{ .BUS_RESET = 1 });
                self.interface.set_address(0);
                self.control = .{};
                self.flash_reset_status = .idle;
                self.bus.before_packet(controller, &self.interface, &packet);
                controller.on_bus_reset(&self.interface);
            }
            self.bus.finish_poll(controller, &self.interface, observed, packet, time.get_time_since_boot().to_us());
        }

        fn from_interface(itf: *usb.DeviceInterface) *@This() {
            return @alignCast(@fieldParentPtr("interface", itf));
        }

        fn signal_resume(itf: *usb.DeviceInterface) usb.RemoteWakeupError!void {
            const self = from_interface(itf);
            // A retired handle's bus state is not the bus that the next owner drives.
            if (!self.owns_usbctrl()) return error.NotSuspended;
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
                .interface = .{ .vtable = &vtable },
            };

            @memset(std.mem.asBytes(&self.endpoints), 0);

            // Set up endpoints.
            self.interface.ep_open(&.control(.in(.ep0), device_capabilities.max_packet_size));
            self.interface.ep_open(&.control(.out(.ep0), device_capabilities.max_packet_size));

            // Present full-speed device by enabling pullup on DP. This is the point
            // where the host will notice our presence.
            peripherals.USB.SIE_CTRL.modify(.{ .PULLUP_EN = 1 });

            // Listen for ACKs
            self.interface.ep_listen(.ep0, device_capabilities.max_packet_size);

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
            _ = self.finish_latched_flash_reset();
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

            bufctrl.AVAILABLE_0 = 1;
            bufctrl_ptr.write(bufctrl);
            if (flash_status) {
                if (ep0_superseded()) {
                    self.cancel_flash_status();
                    return 0;
                }
                self.flash_reset_status = .armed;
            }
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
            if (ep_num == .ep0) self.control.listen();
            const bufctrl_ptr = &buffer_control[@backingInt(ep_num)].out;

            var bufctrl = bufctrl_ptr.read();
            const ep = self.hardware_endpoint_get_by_address(.out(ep_num));
            assert(bufctrl.AVAILABLE_0 == 0);
            // Configure the OUT:
            bufctrl.PID_0 ^= 1; // Flip DATA0/1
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
            // Set available bit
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

        fn stall_control(self: *@This()) void {
            // USB 2.0, 9.2.7 / 8.5.3.4; RP2040 datasheet 4.1.4 and RP2350
            // datasheet 12.7.5, EP_STALL_ARM / buffer control STALL.
            self.control = .{};
            self.flash_reset_status = .idle;
            peripherals.USB.EP_STALL_ARM.write_raw(3);
            buffer_control[0].in.modify(.{ .STALL = 1 });
            buffer_control[0].out.modify(.{ .STALL = 1 });
        }

        fn ep_set_stall(itf: *usb.DeviceInterface, ep: usb.types.Endpoint, action: usb.DeviceInterface.StallAction) usb.DeviceInterface.StallError!void {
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
                    @panic("USB endpoint abort timed out: reset required");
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

            const ep_hard = self.hardware_endpoint_get_by_address(ep);

            assert(desc.max_packet_size.native() <= device_capabilities.max_packet_size);

            // The host can configure again without a bus reset (SET_CONFIGURATION), and `poll`
            // does not write the buffer control register on a bus reset either, so the endpoint
            // may be opened while a buffer from its previous configuration is still AVAILABLE,
            // or has completed without `poll` having seen it. Take it back, and set the PID so
            // that the first packet is DATA0.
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
                @panic("USB endpoint abort timed out: reset required");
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

    pub fn on_setup_req(self: *CountingController, _: *usb.DeviceInterface, _: *const usb.types.SetupPacket) void {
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
