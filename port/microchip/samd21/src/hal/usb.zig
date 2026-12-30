//! USB device driver. See docs/design/samd21-usb.md. "DS" is DS40001882L, "ER" is DS80000760M, and "USB" is
//! the USB 2.0 specification.
const std = @import("std");
const microzig = @import("microzig");
const calibration = @import("calibration.zig");
const clocks = @import("clocks.zig");
const power_holds = @import("power_holds.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;
const usb = microzig.core.usb;
const types = usb.types;
const assert = std.debug.assert;

pub const Error = clocks.Error || error{
    /// The controller did not finish its reset, or did not start.
    Timeout,
};

pub const Config = struct {
    /// Highest endpoint number in use. Each number takes 160 bytes of RAM.
    max_endpoint: u3,
    /// Who calls `poll`. Everything in core and in the classes runs in this context.
    dispatch: enum {
        /// The main loop.
        foreground,
        /// The handler of the USB interrupt, see `interrupt`. Other code calls a class, or
        /// `remote_wakeup`, only with the USB interrupt disabled, followed by DSB and ISB.
        interrupt,
    } = .foreground,
    /// Keeps the longest time of an EP0 arm in `longest_arm`, for a self-test.
    times_arms: bool = false,
};

/// The driver for this chip. The controller keeps pointers into it from `init` on, so it must not move.
pub fn Polled(comptime config: Config) type {
    return Device(Registers(config), config);
}

/// `INTFLAG`, `INTENSET` and `INTENCLR`, DS 32.10.5 to 32.10.7.
pub const Events = packed struct(u16) {
    suspended: bool = false,
    _micro_frame: bool = false,
    start_of_frame: bool = false,
    /// At the end of a bus reset.
    reset: bool = false,
    wakeup: bool = false,
    _end_of_resume: bool = false,
    _upstream_resume: bool = false,
    /// A memory access came too late for an IN packet.
    ram_access: bool = false,
    _: u8 = 0,
};

/// `EPINTFLAG`, `EPINTENSET` and `EPINTENCLR`, DS 32.12.5 to 32.12.7.
pub const EndpointEvents = packed struct(u8) {
    /// `TRCPT0`, a packet has arrived.
    complete_out: bool = false,
    /// `TRCPT1`, the host took a packet.
    complete_in: bool = false,
    failed_out: bool = false,
    failed_in: bool = false,
    /// `RXSTP`.
    setup: bool = false,
    stalled_out: bool = false,
    stalled_in: bool = false,
    _: u1 = 0,

    const all: EndpointEvents = @bitCast(@as(u8, 0x7f));
};

/// `EPSTATUS`, `EPSTATUSSET` and `EPSTATUSCLR`, DS 32.12.2 to 32.12.4.
pub const EndpointStatus = packed struct(u8) {
    toggle_out: bool = false,
    toggle_in: bool = false,
    _: u2 = 0,
    stall_out: bool = false,
    stall_in: bool = false,
    /// `BK0RDY`. While it is clear, the controller owns the OUT bank and can receive.
    out_full: bool = false,
    /// `BK1RDY`. While it is set, the controller owns the IN bank and sends it.
    in_ready: bool = false,
};

/// `EPCFG`, DS 32.12.1.
pub const EndpointConfig = packed struct(u8) {
    pub const Type = enum(u3) { disabled = 0, control = 1, isochronous = 2, bulk = 3, interrupt = 4, _ };

    out: Type = .disabled,
    _reserved3: u1 = 0,
    in: Type = .disabled,
    _reserved7: u1 = 0,
};

/// `CTRLB`, DS 32.10.1.
pub const Control = packed struct(u16) {
    detach: bool = false,
    upstream_resume: bool = false,
    _: u7 = 0,
    /// `GNAK`. The driver never sets it, since the host loses a request whose SETUP meets it.
    global_nak: bool = false,
    _reserved10: u6 = 0,
};

/// `PCKSIZE` of a bank descriptor, DS 32.15.2.
pub const PacketSize = packed struct(u32) {
    byte_count: u14 = 0,
    multi_packet_size: u14 = 0,
    /// 8 bytes shifted left by this.
    size: u3 = 0,
    auto_zero_length_packet: bool = false,
};

/// Bank 0 serves OUT and SETUP, bank 1 serves IN (DS 32.8.5).
pub const Bank = enum(u1) { out = 0, in = 1 };

const max_packet = 64;

/// The change of EP0's status that takes back whatever it was armed with.
pub const withdrawal: struct { clear: EndpointStatus, set: EndpointStatus } = .{
    .clear = .{ .in_ready = true, .stall_out = true, .stall_in = true },
    .set = .{ .out_full = true },
};

/// The pull-up stays off for longer than 2 ms, so that the host sees the detach.
const detach_us = 2_500;
/// All changes that one SETUP makes in the registers are visible within this time. A board takes less than 0.7 us.
pub const settle_ns = 1_000;
/// The controller looks at a bank no sooner than this after `RXSTP`, at the end of the host's next token. The token
/// ends 36 bits, 3 us, after the handshake of the SETUP: 2 bits between the packets (USB 7.1.18.1), and 34 bits up to
/// the token's end (USB 7.1.13.2, 8.4.1). A board shows `RXSTP` within 0.6 us after the handshake.
pub const next_token_ns = 2_400;
/// From the first byte of a SETUP in RAM to its flag it takes less than 10 us.
const setup_us = 15;
/// The longest transaction takes 59.2 us (USB 5.11.3).
const transaction_us = 100;
/// The data sheet has no figure (DS 32.8.1, 32.8.2).
const synchronization_timeout_us = 10_000;
/// Frames in which the host can finish the last request before the device leaves.
const last_frames = 10;
const last_frames_timeout_us = 20_000;

/// The state machine. `IO` makes the accesses to the registers and descriptors, one for each call, so that host
/// tests can run it on a model of the controller.
pub fn Device(comptime IO: type, comptime config: Config) type {
    return struct {
        const Self = @This();
        const endpoint_count = @as(usize, config.max_endpoint) + 1;

        pub const device_capabilities: usb.DeviceCapabilities = .{
            .max_supported_bcd_usb = .v2_00,
            .max_packet_size0 = max_packet,
            .max_packet_size = max_packet,
            .supports_remote_wakeup = true,
            .default_vendor = .{ .id = 0x1209, .str = "pid.codes" },
            .default_product = .{ .id = 0x0001, .str = "SAMD21 test device" },
        };

        comptime {
            usb.validate_device(Self);
        }

        const vtable: usb.DeviceInterface.VTable = .{
            .ep_writev = ep_writev,
            .ep_readv = ep_readv,
            .ep_listen = ep_listen,
            .ep_open = ep_open,
            .ep_close_all = ep_close_all,
            .ep_set_stall = ep_set_stall,
            .set_address = set_address,
            .ep0_current = ep0_current,
            .ep_retire = ep_retire,
            .signal_resume = signal_resume,
            .control_out_data = true,
        };

        /// `live` with a revoked lifetime is the phase `revoked` of the design.
        const Phase = enum {
            off,
            live,
            /// Off the bus after a fault. The pass that is running, or else the next one, starts again.
            detached,
            stopped,
        };

        const BusState = enum {
            awake,
            suspended,
            /// The host has not answered the remote wakeup yet.
            waking,
        };

        const Endpoint = struct {
            state: enum {
                closed,
                idle,
                armed,
                /// OUT only. The packet waits for the next listen.
                held,
            } = .closed,
            max_packet: types.PacketLength = 0,
            /// `PCKSIZE.SIZE`.
            size: u3 = 0,
            /// OUT only. The length that the class listens for, then the length of the held packet.
            length: types.PacketLength = 0,
            /// OUT only. An armed listen whose bank is not open yet.
            withheld: bool = false,
            /// OUT only. The bank stays closed until the clear.
            halted: bool = false,
        };

        io: IO = .{},
        interface: usb.DeviceInterface = .{ .vtable = &vtable },
        phase: Phase = .off,
        in_poll: bool = false,
        /// Core serves a SETUP. Banks of data endpoints open after that.
        in_setup: bool = false,
        bus_state: BusState = .awake,
        /// `CTRLB` is always written whole. Its `UPRSM` stays 0 here, which has no effect (DS 32.10.1).
        control: Control = .{ .detach = true },
        /// The endpoints are closed already, by a bus reset or a detach.
        closed_by_hardware: bool = false,

        /// The driver has not answered or finished the last SETUP yet.
        owns_request: bool = false,
        request: usb.ControlRequest = .{},
        control_in_armed: bool = false,
        control_listen: ?types.PacketLength = null,
        /// The checked copy of a packet, for one `ep_readv`.
        control_data: [max_packet]u8 = undefined,
        control_data_len: ?types.PacketLength = null,

        out: [endpoint_count]Endpoint = @splat(.{}),
        in: [endpoint_count]Endpoint = @splat(.{}),

        /// Bus resets seen, for `leave`.
        resets: u8 = 0,
        /// How often a memory access came too late for an IN packet. The host asks for it again.
        late_accesses: u32 = 0,
        /// The longest time that interrupts were masked for an EP0 arm, in CPU cycles.
        longest_arm: if (config.times_arms) u32 else void = if (config.times_arms) 0 else {},

        /// Attaches to the bus. Blocks for about 2.5 ms. After an error the device is `stopped`.
        pub fn init(self: *Self) Error!void {
            assert(self.phase == .off or self.phase == .stopped);
            self.phase = .stopped;
            // The clock stops there, and with it the bus.
            self.io.prevent_standby();
            errdefer self.io.allow_standby();
            // ER 1.5.1: a register access without the bus clock can stop the bus.
            try self.io.open_clocks();
            try self.set_up();
            self.phase = .live;
            self.attach();
            if (config.dispatch == .interrupt) self.io.enable_line();
        }

        /// One pass over the events. Only the restart after a fault blocks, for about 2.5 ms.
        pub fn poll(self: *Self, controller: anytype) void {
            assert(self.phase != .off and !self.in_poll);
            if (self.phase == .stopped) return;
            self.in_poll = true;
            if (self.phase == .live) self.serve(controller);
            if (self.phase == .detached) self.restart(controller);
            self.in_poll = false;
        }

        /// For `microzig_options.interrupts.USB`. Both arguments are pointers to globals.
        pub fn interrupt(comptime self: *Self, comptime controller: anytype) *const fn () callconv(.c) void {
            if (config.dispatch != .interrupt) @compileError("this USB device is polled in the foreground");
            return &struct {
                fn handler() callconv(.c) void {
                    self.poll(controller);
                }
            }.handler;
        }

        /// Asks for a pass at the next start of a frame, for a class that has to wait. Call it in the dispatch
        /// context after `poll` has returned. It does nothing if the bus is not in use. Then the event that
        /// brings it back brings a pass too.
        pub fn wake_at_next_frame(self: *Self) void {
            if (config.dispatch != .interrupt) @compileError("this USB device is polled in the foreground");
            assert(!self.in_poll);
            if (self.phase != .live or !self.interface.live() or self.bus_state != .awake) return;
            // The flag is set at every frame, also while nobody asks.
            self.io.clear_events(.{ .start_of_frame = true });
            self.io.enable_events(.{ .start_of_frame = true });
        }

        /// Leaves the bus. Blocks for about 2.5 ms, so that the host sees it before a reset.
        pub fn stop(self: *Self) void {
            assert(!self.in_poll);
            if (self.phase == .off or self.phase == .stopped) return;
            if (config.dispatch == .interrupt) self.io.disable_line();
            self.phase = .stopped;
            self.interface.revoke(.detached);
            self.control = .{ .detach = true };
            self.io.write_control(self.control);
            self.io.delay_us(detach_us);
            self.io.allow_standby();
        }

        /// Gives the host some frames to finish its last request, then calls `stop`. Call it in the dispatch
        /// context after `poll` has returned: the status of the last request goes out only after that.
        pub fn leave(self: *Self, controller: anytype) void {
            const resets = self.resets;
            const first = self.io.read_frame();
            var timeout = self.io.timeout(last_frames_timeout_us);
            while (self.phase == .live and self.bus_state == .awake and self.resets == resets) {
                self.poll(controller);
                if (self.io.read_frame() -% first >= last_frames or timeout.expired()) break;
            }
            self.stop();
        }

        // Start and restart

        /// Everything up to the pull-up.
        fn set_up(self: *Self) error{Timeout}!void {
            self.io.start_reset();
            try self.synchronize();
            self.control = .{ .detach = true };
            // DS 32.10.1 does not agree with itself on the reset value of DETACH.
            self.io.write_control(self.control);
            self.io.set_up_pads();
            self.io.calibrate_pads();
            self.io.set_service_levels();
            self.io.set_descriptors();
            self.io.start();
            try self.synchronize();

            self.out = @splat(.{});
            self.in = @splat(.{});
            self.set_buffer(0, .out, max_packet);
            self.set_buffer(0, .in, max_packet);
            self.io.write_endpoint_config(0, .{ .out = .control, .in = .control });
            self.close_control();
            // The reset has cleared the flags and the enables, also those of a suspend before a restart.
            self.enter(.awake, .{ .suspended = true });
            self.io.enable_events(.{ .reset = true });
        }

        fn synchronize(self: *Self) error{Timeout}!void {
            var timeout = self.io.timeout(synchronization_timeout_us);
            var expired = false;
            while (!self.io.is_synchronized()) {
                if (expired) return error.Timeout;
                expired = timeout.expired();
            }
        }

        fn attach(self: *Self) void {
            self.io.delay_us(detach_us);
            self.control.detach = false;
            self.io.write_control(self.control);
        }

        /// Takes the device off the bus. The pass that is running, or else the next one, starts it again.
        fn detach(self: *Self) void {
            self.control.detach = true;
            self.io.write_control(self.control);
            self.phase = .detached;
            self.interface.revoke(.detached);
            // A detached controller gives no event.
            if (config.dispatch == .interrupt and !self.in_poll) self.io.pend_line();
        }

        fn restart(self: *Self, controller: anytype) void {
            self.set_up() catch {
                self.phase = .stopped;
                if (config.dispatch == .interrupt) self.io.disable_line();
                self.io.allow_standby();
                return;
            };
            self.reset_core(controller);
            self.phase = .live;
            self.attach();
        }

        /// Starts a new lifetime.
        fn reset_core(self: *Self, controller: anytype) void {
            self.closed_by_hardware = true;
            defer self.closed_by_hardware = false;
            controller.on_bus_reset(&self.interface);
        }

        // The pass

        fn serve(self: *Self, controller: anytype) void {
            // Core still has the configuration from before `stop`.
            if (self.interface.lifetime == .detached) self.reset_core(controller);
            const events = self.io.read_events();
            if (events.ram_access) {
                self.io.clear_events(.{ .ram_access = true });
                self.late_accesses +%= 1;
            }
            if (events.reset)
                self.serve_reset(controller)
            else if (self.interface.live())
                self.serve_packets(controller);
            // After a reset or a fault inside the pass, the next pass or the restart begins afresh.
            if (self.interface.live()) self.serve_bus(controller);
        }

        /// A SETUP that is latched beside the reset is from before it.
        fn serve_reset(self: *Self, controller: anytype) void {
            // First, so that a later reset stays latched.
            self.io.clear_events(.{ .reset = true });
            for (0..endpoint_count) |n| self.io.clear_endpoint_events(@intCast(n), .all);
            self.io.write_address(0);
            self.close_control();
            self.wake(controller);
            self.reset_core(controller);
            self.resets +%= 1;
        }

        fn serve_packets(self: *Self, controller: anytype) void {
            self.serve_control(controller);
            inline for (1..endpoint_count) |n| {
                if (!self.interface.live()) return;
                if (self.io.read_endpoint_events(n).complete_out) {
                    self.wake(controller);
                    self.io.clear_endpoint_events(n, .{ .complete_out = true });
                    if (self.take_packet(n)) controller.on_buffer(&self.interface, .out(@fromBackingInt(n)));
                    if (!self.interface.live()) return;
                }
                // Read again, since that callback may have withdrawn the packet and its completion.
                if (self.io.read_endpoint_events(n).complete_in) {
                    self.wake(controller);
                    self.io.clear_endpoint_events(n, .{ .complete_in = true });
                    self.in[n].state = .idle;
                    controller.on_buffer(&self.interface, .in(@fromBackingInt(n)));
                }
            }
        }

        /// Returns whether there is a packet for the class.
        fn take_packet(self: *Self, n: u3) bool {
            const endpoint = &self.out[n];
            const len = self.io.read_byte_count(n);
            if (len > endpoint.length) {
                // The host has seen the ACK already. It broke the endpoint's descriptor.
                self.arm_out(n, endpoint.length);
                return false;
            }
            endpoint.state = .held;
            endpoint.withheld = false;
            endpoint.length = @intCast(len);
            return true;
        }

        // EP0

        fn serve_control(self: *Self, controller: anytype) void {
            const events = self.io.read_endpoint_events(0);
            if (!events.setup and !events.complete_out and !events.complete_in) return;
            self.wake(controller);
            // Every status is armed with TRCPT1 clear, and a SETUP does not set it. So this one was taken, also
            // when the next SETUP has arrived since.
            if (events.complete_in and self.owns_request and self.request.direction == .out) {
                self.io.clear_endpoint_events(0, .{ .complete_in = true });
                self.owns_request = false;
                controller.on_ep0_status_in(&self.interface);
            }
            if (events.setup) return self.serve_setup(controller);
            if (events.complete_out) {
                self.io.clear_endpoint_events(0, .{ .complete_out = true, .complete_in = true });
                if (self.owns_request) self.serve_control_out(controller);
            } else {
                self.io.clear_endpoint_events(0, .{ .complete_in = true });
                self.control_in_armed = false;
                if (self.owns_request) controller.on_buffer(&self.interface, .in(.ep0));
            }
        }

        fn serve_setup(self: *Self, controller: anytype) void {
            // The controller takes no other SETUP until RXSTP is clear, so the bytes do not change
            // (DS 32.6.2.6). It has withdrawn the arms of the old request, and set BYTE_COUNT, which is not
            // looked at: an arm of the driver may have overwritten it.
            var setup: types.SetupPacket = undefined;
            self.io.load(0, 0, std.mem.asBytes(&setup));
            self.control_in_armed = false;
            self.control_listen = null;
            self.control_data_len = null;
            self.request.setup(&setup);
            self.owns_request = true;
            self.io.clear_endpoint_events(0, .{ .complete_out = true, .complete_in = true, .setup = true });
            self.in_setup = true;
            controller.on_setup_req(&self.interface, &setup);
            self.in_setup = false;
            for (1..endpoint_count) |n| self.open_withheld(@intCast(n));
            self.refuse_unanswered();
        }

        fn serve_control_out(self: *Self, controller: anytype) void {
            const limit = self.control_listen orelse {
                // The status of a control read, whatever its length. The host wants no more data.
                self.owns_request = false;
                self.withdraw_control();
                return;
            };
            self.control_listen = null;
            const len = self.io.read_byte_count(0);
            self.io.load(0, 0, self.control_data[0..@min(len, max_packet)]);
            // SETUP uses the same buffer and byte count. One that changed either has set its flag by the end
            // of this wait.
            self.io.delay_us(setup_us);
            if (self.is_superseded()) return;
            if (len > limit) return self.stall_control();
            self.control_data_len = @intCast(len);
            _ = self.request.out_packet();
            controller.on_buffer(&self.interface, .out(.ep0));
            self.control_data_len = null;
            self.refuse_unanswered();
        }

        fn refuse_unanswered(self: *Self) void {
            if (self.request.needs_stall() and self.interface.ep0_current()) self.stall_control();
        }

        /// A newer SETUP or a bus reset waits for the next pass.
        fn is_superseded(self: *Self) bool {
            return self.io.read_endpoint_events(0).setup or self.io.read_events().reset;
        }

        /// Gives EP0's banks to the controller. No interrupt may come between the looks for a SETUP, and nothing slow
        /// belongs there.
        fn arm_control(self: *Self, opens_out: bool, status: EndpointStatus) void {
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                const start = if (config.times_arms) self.io.read_counter();
                self.io.arm_unless_superseded(.{ .out_full = opens_out }, status);
                if (config.times_arms) {
                    // The counter runs down. A time in which it starts again is left out.
                    const end = self.io.read_counter();
                    if (start >= end) self.longest_arm = @max(self.longest_arm, start - end);
                }
            }
            // There is time for a reset, since the host is silent for 10 ms after it (USB 7.1.7.5).
            if (self.is_superseded()) self.withdraw_control();
        }

        fn write_control_packet(self: *Self, data: []const []const u8) types.PacketLength {
            if (!self.interface.ep0_current()) return 0;
            if (self.control_in_armed) {
                self.detach();
                return 0;
            }
            const len = self.fill(0, max_packet, data);
            self.prepare_in(0, len);
            // The host can end the data stage early, so its status is received from the first packet on.
            const opens_out = self.request.direction == .in and !self.request.answered;
            if (opens_out) self.prepare_out(0);
            self.request.reply();
            self.control_in_armed = true;
            self.arm_control(opens_out, .{ .in_ready = true });
            return len;
        }

        fn listen_control(self: *Self, len: types.PacketLength) void {
            if (!self.request.out_data or !self.interface.ep0_current()) return;
            self.request.listen();
            self.control_listen = len;
            self.prepare_out(0);
            self.arm_control(true, .{});
        }

        fn stall_control(self: *Self) void {
            self.owns_request = false;
            self.arm_control(false, .{ .stall_out = true, .stall_in = true });
        }

        fn withdraw_control(self: *Self) void {
            self.io.clear_status(0, withdrawal.clear);
            self.io.set_status(0, withdrawal.set);
            self.control_in_armed = false;
            self.control_listen = null;
        }

        fn close_control(self: *Self) void {
            self.owns_request = false;
            self.withdraw_control();
            self.io.enable_endpoint_events(0, .{ .setup = true, .complete_out = true, .complete_in = true });
        }

        // Banks

        fn set_buffer(self: *Self, n: u3, bank: Bank, max: types.PacketLength) void {
            const size: u3 = @intCast(std.math.log2_int_ceil(types.PacketLength, @max(max, 8)) - 3);
            const endpoint = &switch (bank) {
                .out => self.out,
                .in => self.in,
            }[n];
            endpoint.* = .{ .state = .idle, .max_packet = max, .size = size };
            self.io.set_buffer(n, bank);
            self.io.write_size(n, bank, .{ .size = size });
        }

        /// A single packet: the transfer ends when both counts are equal, or at a short packet (DS 32.6.2.8).
        fn receive_size(size: u3) PacketSize {
            return .{ .multi_packet_size = @as(u14, 8) << size, .size = size };
        }

        /// The CPU owns the bank.
        fn prepare_out(self: *Self, n: u3) void {
            self.io.write_size(n, .out, receive_size(self.out[n].size));
        }

        /// The CPU owns the bank. It opens now, or when `open_withheld` finds no reason against it.
        fn arm_out(self: *Self, n: u3, len: types.PacketLength) void {
            const endpoint = &self.out[n];
            endpoint.state = .armed;
            endpoint.length = @min(len, endpoint.max_packet);
            endpoint.withheld = true;
            self.open_withheld(n);
        }

        /// The host sends for a new terminal only after it has seen the status of the request that opened it. What
        /// comes before that is for the old one, and gets NAK. And a packet that gets a STALL leaves its bytes and its
        /// count in an open bank, although DS 32.6.2.7 says that it is discarded.
        fn open_withheld(self: *Self, n: u3) void {
            const endpoint = &self.out[n];
            if (!endpoint.withheld or endpoint.halted or self.in_setup) return;
            endpoint.withheld = false;
            // A packet that came before the withdrawal still waits for its callback.
            if (self.io.read_endpoint_events(n).complete_out) return;
            self.prepare_out(n);
            self.io.clear_status(n, .{ .out_full = true });
        }

        /// Takes a bank back from the controller. It belongs to the CPU after `transaction_us`. By then a
        /// transaction that had begun has completed as usual. Returns whether there was anything to take.
        fn withdraw(self: *Self, n: u3, bank: Bank) bool {
            switch (bank) {
                .out => {
                    if (self.out[n].state != .armed or self.out[n].withheld) return false;
                    self.io.set_status(n, .{ .out_full = true });
                },
                .in => {
                    if (self.in[n].state != .armed) return false;
                    self.io.clear_status(n, .{ .in_ready = true });
                },
            }
            return true;
        }

        /// The CPU owns the bank.
        fn fill(self: *Self, n: u3, max: types.PacketLength, data: []const []const u8) types.PacketLength {
            var len: types.PacketLength = 0;
            for (data) |part| {
                const chunk = part[0..@min(part.len, max - len)];
                self.io.store(n, len, chunk);
                len += @intCast(chunk.len);
            }
            return len;
        }

        /// The CPU owns the bank.
        fn prepare_in(self: *Self, n: u3, len: types.PacketLength) void {
            self.io.write_size(n, .in, .{ .byte_count = len, .size = self.in[n].size });
            // So that a completion can only be one of this packet.
            self.io.clear_endpoint_events(n, .{ .complete_in = true });
        }

        // Suspend and remote wakeup

        /// `events` are the ones that can end the state.
        fn enter(self: *Self, state: BusState, events: Events) void {
            const all: Events = .{ .suspended = true, .start_of_frame = true, .wakeup = true };
            self.bus_state = state;
            self.io.disable_events(@bitCast(@as(u16, @bitCast(all)) & ~@as(u16, @bitCast(events))));
            self.io.enable_events(events);
        }

        /// A packet or a reset proves that the bus is awake. SUSPEND may be set, and counts then.
        fn wake(self: *Self, controller: anytype) void {
            if (self.bus_state == .awake) return;
            self.enter(.awake, .{ .suspended = true });
            controller.on_resume(&self.interface);
        }

        fn serve_bus(self: *Self, controller: anytype) void {
            const events = self.io.read_events();
            switch (self.bus_state) {
                .awake => if (events.suspended) {
                    // To clear SUSPEND also wakes the pad from its idle state (DS Figure 32-7).
                    self.io.clear_events(.{ .suspended = true, .start_of_frame = true });
                    self.enter(.suspended, .{ .start_of_frame = true });
                    controller.on_suspend(&self.interface);
                } else if (config.dispatch == .interrupt and events.start_of_frame and self.io.read_enables().start_of_frame) {
                    // The pass of `wake_at_next_frame`.
                    self.enter(.awake, .{ .suspended = true });
                },
                .suspended, .waking => {
                    if (events.start_of_frame) {
                        self.io.clear_events(.{ .suspended = events.suspended, .start_of_frame = true });
                        // Which of the two came last is unknown. A bus that is awake gives another SOF.
                        if (events.suspended) return self.enter(.suspended, .{ .start_of_frame = true });
                        return self.wake(controller);
                    }
                    if (self.bus_state == .waking) self.serve_wakeup(events);
                },
            }
        }

        fn serve_wakeup(self: *Self, events: Events) void {
            var enables = self.io.read_enables();
            if (events.wakeup and enables.wakeup) {
                // The signal has begun.
                self.io.clear_events(.{ .wakeup = true });
                enables = .{ .start_of_frame = true, .suspended = true };
                self.enter(.waking, enables);
            }
            if (events.suspended and enables.suspended) {
                // Silence after the signal: the host has ignored it.
                self.io.clear_events(.{ .suspended = true });
                self.enter(.suspended, .{ .start_of_frame = true });
            }
        }

        // `DeviceInterface`

        fn from(itf: *usb.DeviceInterface) *Self {
            return @alignCast(@fieldParentPtr("interface", itf));
        }

        /// Whether a call from a class can use the endpoints. A latched reset has closed them.
        fn is_usable(self: *Self) bool {
            if (!self.interface.live()) return false;
            if (!self.io.read_events().reset) return true;
            self.interface.revoke(.unavailable);
            return false;
        }

        fn ep_writev(itf: *usb.DeviceInterface, num: types.Endpoint.Num, data: []const []const u8) types.PacketLength {
            const self = from(itf);
            if (num == .ep0) return self.write_control_packet(data);
            if (!self.is_usable()) return 0;
            const n: u3 = @intCast(@backingInt(num));
            const endpoint = &self.in[n];
            if (endpoint.state != .idle) {
                self.detach();
                return 0;
            }
            const len = self.fill(n, endpoint.max_packet, data);
            endpoint.state = .armed;
            self.prepare_in(n, len);
            self.io.set_status(n, .{ .in_ready = true });
            return len;
        }

        fn ep_readv(itf: *usb.DeviceInterface, num: types.Endpoint.Num, data: []const []u8) types.PacketLength {
            const self = from(itf);
            if (num == .ep0) {
                const len = self.control_data_len orelse return 0;
                self.control_data_len = null;
                var offset: usize = 0;
                for (data) |part| {
                    const chunk = part[0..@min(part.len, len - offset)];
                    @memcpy(chunk, self.control_data[offset..][0..chunk.len]);
                    offset += chunk.len;
                }
                assert(offset == len);
                return len;
            }
            if (!self.is_usable()) return 0;
            const n: u3 = @intCast(@backingInt(num));
            const endpoint = &self.out[n];
            if (endpoint.state != .held) return 0;
            var offset: types.PacketLength = 0;
            for (data) |part| {
                const chunk = part[0..@min(part.len, endpoint.length - offset)];
                self.io.load(n, offset, chunk);
                offset += @intCast(chunk.len);
            }
            assert(offset == endpoint.length);
            endpoint.length = 0;
            return offset;
        }

        fn ep_listen(itf: *usb.DeviceInterface, num: types.Endpoint.Num, len: types.PacketLength) void {
            const self = from(itf);
            if (num == .ep0) return self.listen_control(len);
            if (!self.is_usable()) return;
            const n: u3 = @intCast(@backingInt(num));
            const endpoint = &self.out[n];
            if (endpoint.state != .idle and endpoint.state != .held) return self.detach();
            self.arm_out(n, len);
        }

        fn ep_open(itf: *usb.DeviceInterface, descriptor: *const usb.descriptor.Endpoint) void {
            const self = from(itf);
            if (!itf.live()) return;
            const num = descriptor.endpoint.num;
            assert(num != .ep0);
            if (@backingInt(num) >= endpoint_count) @panic("a USB endpoint number is above max_endpoint");
            const n: u3 = @intCast(@backingInt(num));
            const max = descriptor.max_packet_size.native();
            assert(max != 0 and max <= max_packet);
            const endpoint_type: EndpointConfig.Type = switch (descriptor.attributes.transfer_type) {
                .Bulk => .bulk,
                .Interrupt => .interrupt,
                .Control, .Isochronous => @panic("unsupported USB endpoint type"),
            };
            var value = self.io.read_endpoint_config(n);
            // EPCFG comes first, since the data sheet does not say that a disabled endpoint keeps a write to
            // EPSTATUS. The host sends nothing here before the status of its SET_CONFIGURATION.
            switch (descriptor.endpoint.dir) {
                .out => {
                    self.set_buffer(n, .out, @intCast(max));
                    value.out = endpoint_type;
                    self.io.write_endpoint_config(n, value);
                    // The reset value of BK0RDY would receive a packet.
                    self.io.set_status(n, .{ .out_full = true });
                    self.io.clear_status(n, .{ .toggle_out = true, .stall_out = true });
                    self.io.clear_endpoint_events(n, .{ .complete_out = true });
                    self.io.enable_endpoint_events(n, .{ .complete_out = true });
                },
                .in => {
                    self.set_buffer(n, .in, @intCast(max));
                    value.in = endpoint_type;
                    self.io.write_endpoint_config(n, value);
                    self.io.clear_status(n, .{ .toggle_in = true, .stall_in = true, .in_ready = true });
                    self.io.clear_endpoint_events(n, .{ .complete_in = true });
                    self.io.enable_endpoint_events(n, .{ .complete_in = true });
                },
            }
        }

        fn ep_close_all(itf: *usb.DeviceInterface) void {
            const self = from(itf);
            if (!self.closed_by_hardware) {
                if (!itf.live()) return;
                var withdrawn = false;
                for (1..endpoint_count) |n| for ([_]Bank{ .out, .in }) |bank| {
                    withdrawn = self.withdraw(@intCast(n), bank) or withdrawn;
                };
                if (withdrawn) self.io.delay_us(transaction_us);
            }
            for (1..endpoint_count) |i| {
                const n: u3 = @intCast(i);
                // This also disables the interrupts (DS 32.6.2.2).
                self.io.write_endpoint_config(n, .{});
                self.io.set_status(n, .{ .out_full = true });
                self.io.clear_status(n, .{ .in_ready = true, .stall_out = true, .stall_in = true });
                self.io.clear_endpoint_events(n, .all);
                self.out[n] = .{};
                self.in[n] = .{};
            }
        }

        fn ep_retire(itf: *usb.DeviceInterface, ep: types.Endpoint, listen_len: ?types.PacketLength) usb.DeviceInterface.RetireError!void {
            const self = from(itf);
            if (itf.lifetime == .detached) return error.Detached;
            if (!itf.live()) return error.Unavailable;
            try self.require_no_reset();
            const n: u3 = @intCast(@backingInt(ep.num));
            const bank: Bank = switch (ep.dir) {
                .in => .in,
                .out => .out,
            };
            if (self.withdraw(n, bank)) self.io.delay_us(transaction_us);
            try self.require_no_reset();
            // Whether or not the host took or sent a packet, the hardware has left the toggle as it should be.
            switch (ep.dir) {
                .in => {
                    self.io.clear_endpoint_events(n, .{ .complete_in = true });
                    self.in[n].state = .idle;
                },
                .out => {
                    self.io.clear_endpoint_events(n, .{ .complete_out = true });
                    self.arm_out(n, listen_len.?);
                },
            }
            try self.require_no_reset();
        }

        fn require_no_reset(self: *Self) error{Unavailable}!void {
            if (self.io.read_events().reset) return error.Unavailable;
        }

        fn ep_set_stall(itf: *usb.DeviceInterface, ep: types.Endpoint, action: usb.DeviceInterface.StallAction) usb.DeviceInterface.StallError!void {
            const self = from(itf);
            if (!self.is_usable()) return error.Unavailable;
            const n: u3 = @intCast(@backingInt(ep.num));
            switch (ep.dir) {
                .out => self.set_stall_out(n, action),
                .in => self.set_stall_in(n, action),
            }
        }

        fn set_stall_out(self: *Self, n: u3, action: usb.DeviceInterface.StallAction) void {
            const endpoint = &self.out[n];
            if (self.withdraw(n, .out)) {
                self.io.delay_us(transaction_us);
                endpoint.withheld = true;
            }
            endpoint.halted = action == .set;
            if (action == .set) return self.io.set_status(n, .{ .stall_out = true });
            self.io.clear_status(n, .{ .stall_out = true, .toggle_out = true });
            // A packet that has been reported stays for the class.
            if (action == .clear_and_retire_out and endpoint.state == .armed)
                self.io.clear_endpoint_events(n, .{ .complete_out = true });
            self.open_withheld(n);
        }

        /// The controller looks at STALLRQ1 before the bank (DS 32.6.2.9), so an armed packet waits.
        fn set_stall_in(self: *Self, n: u3, action: usb.DeviceInterface.StallAction) void {
            if (action == .set) return self.io.set_status(n, .{ .stall_in = true });
            const withdrawn = self.withdraw(n, .in);
            if (withdrawn) self.io.delay_us(transaction_us);
            self.io.clear_status(n, .{ .stall_in = true, .toggle_in = true });
            if (withdrawn and !self.io.read_endpoint_events(n).complete_in) self.io.set_status(n, .{ .in_ready = true });
        }

        fn set_address(itf: *usb.DeviceInterface, address: u7) void {
            const self = from(itf);
            if (itf.live()) self.io.write_address(address);
        }

        fn ep0_current(itf: *usb.DeviceInterface) bool {
            const self = from(itf);
            return self.owns_request and itf.live() and !self.is_superseded();
        }

        fn signal_resume(itf: *usb.DeviceInterface) usb.RemoteWakeupError!void {
            const self = from(itf);
            if (self.phase != .live or !itf.live() or self.bus_state != .suspended) return error.NotSuspended;
            const events = self.io.read_events();
            if (events.start_of_frame or events.reset or self.io.read_endpoint_events(0).setup) return error.NotSuspended;
            // The signal does not clear an older SUSPEND, although DS 32.6.2.14 says so.
            self.io.clear_events(.{ .suspended = true, .wakeup = true });
            self.enter(.waking, .{ .start_of_frame = true, .wakeup = true });
            // The hardware waits for 5 ms of silence and times the signal (DS 32.6.2.14).
            var control = self.control;
            control.upstream_resume = true;
            self.io.write_control(control);
        }
    };
}

/// The controller's registers, and its descriptors and buffers in RAM.
fn Registers(comptime config: Config) type {
    return struct {
        const IO = @This();
        const count = @as(usize, config.max_endpoint) + 1;
        const Generated = microzig.chip.types.peripherals.USB;
        const regs = &microzig.chip.peripherals.USB.DEVICE;
        /// The generated definition of the peripheral leaves its endpoint registers out (DS 32.8).
        const endpoints: *volatile [8]Generated.DEVICE_ENDPOINT = @ptrFromInt(@intFromPtr(regs) + 0x100);

        /// DS 32.8.5 and 32.14.
        descriptors: [count][2]Generated.DEVICE_DESC_BANK align(4) = undefined,
        buffers: [count][2][max_packet]u8 align(4) = undefined,

        fn prevent_standby(_: *IO) void {
            power_holds.hold(.usb);
        }

        fn allow_standby(_: *IO) void {
            power_holds.release(.usb);
        }

        fn open_clocks(_: *IO) clocks.Error!void {
            if (comptime clocks.config.source != .dfll48m_usb)
                @compileError("USB needs the clock source .dfll48m_usb, which follows the host's frames (DS 37.15, Table 37-64)");
            // Startup has opened the AHB clock.
            clocks.enable_bus(.usb);
            try clocks.connect(.USB, .GCLK0);
        }

        /// For USB the hardware is said to switch the pulls off by itself (ER 1.13.3). Do not rely on it.
        fn set_up_pads(_: *IO) void {
            for ([_]Pin{ .{ .port = .a, .number = 24 }, .{ .port = .a, .number = 25 } }) |pin| {
                pin.set_pull(.none) catch unreachable;
                pin.set_function(.g);
            }
        }

        fn start_reset(_: *IO) void {
            regs.CTRLA.write(.{ .SWRST = 1, .ENABLE = 0, .RUNSTDBY = 0, .MODE = .DEVICE });
        }

        fn start(_: *IO) void {
            regs.CTRLA.write(.{ .SWRST = 0, .ENABLE = 1, .RUNSTDBY = 0, .MODE = .DEVICE });
        }

        fn is_synchronized(_: *IO) bool {
            return regs.SYNCBUSY.raw == 0;
        }

        fn calibrate_pads(_: *IO) void {
            const pads = calibration.usb_pads();
            regs.PADCAL.write(.{ .TRANSP = pads.transp, .TRANSN = pads.transn, .TRIM = pads.trim });
        }

        /// A late memory access spoils an IN packet (DS 32.6.2.2). DS 32.8.3 gives two reset values, and the
        /// board's bootloader writes the register too.
        fn set_service_levels(_: *IO) void {
            regs.QOSCTRL.write(.{ .CQOS = .HIGH, .DQOS = .HIGH });
        }

        fn set_descriptors(io: *IO) void {
            regs.DESCADD.write(.{ .DESCADD = @intFromPtr(&io.descriptors) });
        }

        fn write_control(_: *IO, control: Control) void {
            regs.CTRLB.write_raw(@bitCast(control));
        }

        fn write_address(_: *IO, address: u7) void {
            regs.DADD.write(.{ .DADD = address, .ADDEN = 1 });
        }

        fn read_frame(_: *IO) u11 {
            return regs.FNUM.read().FNUM;
        }

        fn read_events(_: *IO) Events {
            return @bitCast(regs.INTFLAG.raw);
        }

        fn clear_events(_: *IO, events: Events) void {
            regs.INTFLAG.write_raw(@bitCast(events));
        }

        fn read_enables(_: *IO) Events {
            return @bitCast(regs.INTENSET.raw);
        }

        fn enable_events(_: *IO, events: Events) void {
            regs.INTENSET.write_raw(@bitCast(events));
        }

        fn disable_events(_: *IO, events: Events) void {
            regs.INTENCLR.write_raw(@bitCast(events));
        }

        fn read_endpoint_events(_: *IO, n: u3) EndpointEvents {
            return @bitCast(endpoints[n].DEVICE.EPINTFLAG.raw);
        }

        fn clear_endpoint_events(_: *IO, n: u3, events: EndpointEvents) void {
            endpoints[n].DEVICE.EPINTFLAG.write_raw(@bitCast(events));
        }

        fn enable_endpoint_events(_: *IO, n: u3, events: EndpointEvents) void {
            endpoints[n].DEVICE.EPINTENSET.write_raw(@bitCast(events));
        }

        fn read_endpoint_config(_: *IO, n: u3) EndpointConfig {
            return @bitCast(endpoints[n].DEVICE.EPCFG.raw);
        }

        fn write_endpoint_config(_: *IO, n: u3, value: EndpointConfig) void {
            endpoints[n].DEVICE.EPCFG.write_raw(@bitCast(value));
        }

        fn read_status(_: *IO, n: u3) EndpointStatus {
            return @bitCast(endpoints[n].DEVICE.EPSTATUS.raw);
        }

        /// The controller reads the buffer after this, so what the CPU wrote must be in it.
        fn set_status(_: *IO, n: u3, status: EndpointStatus) void {
            synchronize_memory();
            endpoints[n].DEVICE.EPSTATUSSET.write_raw(@bitCast(status));
        }

        fn clear_status(_: *IO, n: u3, status: EndpointStatus) void {
            synchronize_memory();
            endpoints[n].DEVICE.EPSTATUSCLR.write_raw(@bitCast(status));
        }

        fn bank_of(io: *IO, n: u3, bank: Bank) *volatile @FieldType(Generated.DEVICE_DESC_BANK, "DEVICE") {
            return &io.descriptors[n][@backingInt(bank)].DEVICE;
        }

        fn set_buffer(io: *IO, n: u3, bank: Bank) void {
            io.bank_of(n, bank).ADDR.write(.{ .ADDR = @intFromPtr(&io.buffers[n][@backingInt(bank)]) });
        }

        fn write_size(io: *IO, n: u3, bank: Bank, size: PacketSize) void {
            io.bank_of(n, bank).PCKSIZE.write_raw(@bitCast(size));
        }

        fn read_byte_count(io: *IO, n: u3) u14 {
            return io.bank_of(n, .out).PCKSIZE.read().BYTE_COUNT;
        }

        fn store(io: *IO, n: u3, offset: usize, bytes: []const u8) void {
            @memcpy(io.buffers[n][1][offset..][0..bytes.len], bytes);
        }

        fn load(io: *IO, n: u3, offset: usize, bytes: []u8) void {
            synchronize_memory();
            @memcpy(bytes, io.buffers[n][0][offset..][0..bytes.len]);
            synchronize_memory();
        }

        /// The CPU keeps the order of its accesses. This keeps the compiler from moving those to the buffers.
        fn synchronize_memory() void {
            asm volatile ("" ::: .{ .memory = true });
        }

        fn delay_us(_: *IO, us: u32) void {
            time.sleep_us(us);
        }

        /// Changes EP0's status unless `RXSTP` is set. The controller withdraws an arm that a SETUP follows
        /// (DS 32.6.2.6), and this withdraws an arm that follows a SETUP, within `next_token_ns` after the first
        /// look. Assembly, since the same in Zig takes longer than that in a debug build. Inline, so that a self-test can
        /// time it without a call.
        pub inline fn arm_unless_superseded(_: *IO, clear: EndpointStatus, set: EndpointStatus) void {
            const Endpoint = @TypeOf(endpoints[0].DEVICE);
            // Each round takes 3 cycles or more.
            const rounds = comptime (clocks.max_hz / 1_000_000 * settle_ns / 1000 + 2) / 3;
            var scratch: u32 = undefined;
            asm volatile (
                \\   ldrb %[scratch], [%[endpoint], %[flags]]
                \\   tst %[scratch], %[setup]
                \\   bne 2f
                \\   strb %[clear], [%[endpoint], %[status_clear]]
                \\   strb %[set], [%[endpoint], %[status_set]]
                \\   movs %[scratch], %[rounds]
                \\1: subs %[scratch], #1
                \\   bne 1b
                \\   ldrb %[scratch], [%[endpoint], %[flags]]
                \\   tst %[scratch], %[setup]
                \\   beq 3f
                \\2: movs %[scratch], %[withdrawal_clear]
                \\   strb %[scratch], [%[endpoint], %[status_clear]]
                \\   movs %[scratch], %[withdrawal_set]
                \\   strb %[scratch], [%[endpoint], %[status_set]]
                \\3:
                : [scratch] "=&l" (scratch),
                : [endpoint] "l" (&endpoints[0].DEVICE),
                  [setup] "l" (@as(u32, @as(u8, @bitCast(EndpointEvents{ .setup = true })))),
                  [clear] "l" (@as(u32, @as(u8, @bitCast(clear)))),
                  [set] "l" (@as(u32, @as(u8, @bitCast(set)))),
                  [flags] "i" (@offsetOf(Endpoint, "EPINTFLAG")),
                  [status_clear] "i" (@offsetOf(Endpoint, "EPSTATUSCLR")),
                  [status_set] "i" (@offsetOf(Endpoint, "EPSTATUSSET")),
                  [rounds] "i" (rounds),
                  [withdrawal_clear] "i" (@as(u32, @as(u8, @bitCast(withdrawal.clear)))),
                  [withdrawal_set] "i" (@as(u32, @as(u8, @bitCast(withdrawal.set)))),
                : .{ .cpsr = true, .memory = true });
        }

        fn timeout(_: *IO, us: u32) time.Timeout {
            return .init(us);
        }

        fn enter_critical_section(_: *IO) microzig.interrupt.CriticalSection {
            return microzig.interrupt.enter_critical_section();
        }

        fn read_counter(_: *IO) u32 {
            return microzig.cpu.peripherals.systick.VAL.read().CURRENT;
        }

        fn enable_line(_: *IO) void {
            if (comptime microzig.options.interrupts.USB == null)
                @compileError("this USB device needs its `interrupt` in microzig_options.interrupts.USB");
            // The handlers of all other drivers go first.
            microzig.cpu.interrupt.set_priority(.USB, .lowest);
            microzig.interrupt.enable(.USB);
        }

        fn disable_line(_: *IO) void {
            microzig.interrupt.disable(.USB);
            microzig.cpu.dsb();
            microzig.cpu.isb();
        }

        fn pend_line(_: *IO) void {
            microzig.cpu.interrupt.set_pending(.USB);
        }
    };
}
