//! Spinel over HDLC, with all OpenThread calls serialized in the foreground.
const std = @import("std");
const c = @import("c");
const routing = @import("owner.zig");
const alarm = @import("alarm.zig");
const radio = @import("radio.zig");
const drivers = @import("microzig").drivers;

comptime {
    @export(&radio.rcp_set_mac_key, .{ .name = "microzig_ot_rcp_set_mac_key" });
    @export(&radio.rcp_adapter_can_transmit, .{ .name = "microzig_ot_rcp_adapter_can_transmit" });
    @export(&radio.rcp_raw_sleep, .{ .name = "microzig_ot_rcp_raw_sleep" });
    @export(&radio.rcp_radio_available, .{ .name = "microzig_ot_rcp_radio_available" });
}

const ByteTransport = struct {
    context: *anyopaque,
    vtable: *const VTable,
    /// UART is open on boot and has no DTR settle time.
    always_open: bool = false,

    pub const VTable = struct {
        poll: *const fn (*anyopaque) void,
        send: *const fn (*anyopaque, []const u8) void,
        sent: *const fn (*anyopaque) bool,
        /// Release outstanding output and discard unread input at the reset boundary.
        abort: *const fn (*anyopaque) void,
        receive: *const fn (*anyopaque, []u8) usize,
        dtr: *const fn (*anyopaque) bool,
        /// Identity of the terminal session, such as CDC ACM's session generation, which
        /// changes at every DTR edge. On UART it never changes.
        terminal: *const fn (*anyopaque) u32,
        /// Identity of the link's configuration lifetime, such as the USB configuration
        /// generation.
        session: *const fn (*anyopaque) u32,
    };
};

pub const Rcp = struct {
    pub const Transport = ByteTransport;
    instance: *c.otInstance,
    owner: routing.Owner,
    adapter: radio.Adapter,
    radio_state: radio.RcpState,
    transport: Transport,
    phase: Phase = .closed,
    session: u32,
    terminal: u32,
    settle_start: u64 = 0,
    chunk: ?[]const u8 = null,
    // OpenThread v2026.12.0 ncp_config.h, OPENTHREAD_CONFIG_NCP_HDLC_TX_CHUNK_SIZE.
    reset_chunk: [2049]u8 = undefined,
    prepend_flag: bool = true,
    reset_requested: ?c.otPlatResetReason = null,
    boot_pending: bool = true,
    bootloader: ?*const fn () void,
    bootloader_state: enum { idle, draining, entered } = .idle,
    reset_reason: c.otPlatResetReason,
    /// A host has had the chance to read why the chip started.
    opened: bool = false,
    processing: bool = false,
    logs: [8]Log = undefined,
    log_head: usize = 0,
    log_count: usize = 0,

    pub const Phase = enum { closed, settling, open };
    /// `otPlatResetReason`, which Spinel reports to the host.
    pub const ResetReason = enum(c.otPlatResetReason) {
        power_on = c.OT_PLAT_RESET_REASON_POWER_ON,
        external = c.OT_PLAT_RESET_REASON_EXTERNAL,
        software = c.OT_PLAT_RESET_REASON_SOFTWARE,
        fault = c.OT_PLAT_RESET_REASON_FAULT,
        crash = c.OT_PLAT_RESET_REASON_CRASH,
        assert = c.OT_PLAT_RESET_REASON_ASSERT,
        other = c.OT_PLAT_RESET_REASON_OTHER,
        unknown = c.OT_PLAT_RESET_REASON_UNKNOWN,
        watchdog = c.OT_PLAT_RESET_REASON_WATCHDOG,
    };
    const Log = struct { level: c.otLogLevel, line: [192:0]u8 };

    pub const Init = struct {
        radio: drivers.base.IEEE802154_Radio,
        /// Retire ordinary listening without aborting a frame, ACK or timed window.
        sleep_after_receive: radio.RcpState.SleepAfterReceive,
        /// Submit TX with its permission to open a data-poll response window.
        transmit_with_poll_response: radio.RcpState.TransmitWithPollResponse,
        /// Admit a channel change without preempting an owned exchange.
        receive_after_exchange: radio.RcpState.ReceiveAfterExchange,
        /// Read the ordinary receive target, including a request behind a poll.
        receive_intent_channel: radio.RcpState.ReceiveIntentChannel,
        /// Restore or discard the receive intent saved at radio fault teardown.
        recover_fault_receive: radio.RcpState.RecoverFaultReceive,
        is_quarantined: ?*const fn (*anyopaque) bool = null,
        clock: drivers.base.ClockDevice,
        entropy: routing.Entropy,
        eui64: [8]u8,
        aes: routing.Aes,
        transport: Transport,
        /// Why the chip started, for the status sent at boot.
        reset_reason: ResetReason,
        fatal: *const fn (radio.FatalCause) noreturn,
        /// Called from process after the bootloader command reply has drained.
        /// The RCP remains quiescent if this hook returns.
        bootloader: ?*const fn () void = null,
    };

    pub fn init(self: *Rcp, args: Init) !void {
        _ = try routing.claim(&self.owner);
        const transport = args.transport;
        self.* = .{
            .instance = undefined,
            .owner = .{
                .radio = &self.adapter,
                .clock = args.clock,
                .entropy = args.entropy,
                .aes = args.aes,
                .settings = {},
            },
            .adapter = undefined,
            .radio_state = .{
                .sleep_after_receive = args.sleep_after_receive,
                .transmit_with_poll_response = args.transmit_with_poll_response,
                .receive_after_exchange = args.receive_after_exchange,
                .receive_intent_channel = args.receive_intent_channel,
                .recover_fault_receive = args.recover_fault_receive,
                .is_quarantined = args.is_quarantined,
            },
            .transport = transport,
            .bootloader = args.bootloader,
            .reset_reason = @backingInt(args.reset_reason),
            .phase = if (transport.always_open) .open else .closed,
            .opened = transport.always_open,
            .session = transport.vtable.session(transport.context),
            .terminal = transport.vtable.terminal(transport.context),
        };
        try self.adapter.init(args.radio, args.fatal);
        self.adapter.eui64 = args.eui64;
        routing.attach(&self.owner);
        const scope = routing.enter(&self.owner);
        defer scope.leave();
        self.init_instance();
    }

    /// The RCP and its transport must remain stationary until teardown.
    pub fn deinit(self: *Rcp) void {
        const scope = routing.enter(&self.owner);
        defer scope.leave();
        self.transport.vtable.abort(self.transport.context);
        c.otInstanceFinalize(self.instance);
        self.adapter.reset();
        self.adapter.deinit() catch unreachable; // reset leaves the adapter disabled and idle
        routing.detach(&self.owner);
    }

    fn init_instance(self: *Rcp) void {
        self.owner.instance = null;
        self.owner.alarms = .{ null, null };
        self.owner.pending.store(false, .release);
        self.instance = c.otInstanceInitSingle() orelse self.adapter.fail(.assertion);
        self.owner.instance = self.instance;
        c.otInstanceResetRadioStack(self.instance);
        c.otNcpHdlcInit(self.instance, send_hdlc);
    }

    fn send_reset_status(self: *Rcp) void {
        self.boot_pending = false;
        // UpdateChangedProps queues the reset status. Its HDLC tasklet runs
        // in the next batch and must take the chunk before a query can precede it.
        c.otTaskletsProcess(self.instance);
        c.otTaskletsProcess(self.instance);
    }

    fn pseudo_reset(self: *Rcp, reason: c.otPlatResetReason) void {
        self.reset_requested = null;
        self.bootloader_state = .idle;
        self.transport.vtable.abort(self.transport.context);
        self.chunk = null;
        self.prepend_flag = true;
        self.log_count = 0;
        c.otInstanceFinalize(self.instance);
        self.adapter.reset();
        self.reset_reason = reason;
        self.init_instance();
        self.send_reset_status();
    }

    pub fn process(self: *Rcp) void {
        if (self.processing) @panic("recursive Rcp.process");
        if (self.bootloader_state == .entered) return;
        self.processing = true;
        defer self.processing = false;
        const scope = routing.enter(&self.owner);
        defer scope.leave();

        const bus = self.transport.vtable;
        const context = self.transport.context;
        bus.poll(context);
        _ = self.adapter.latch_quarantine();
        const session = bus.session(context);
        const terminal = bus.terminal(context);
        const dtr = bus.dtr(context);
        // A closed RCP has already reset for the terminal that ended, or has not yet
        // spoken since boot: it dropped all input and holds its output until open. A new
        // terminal session on top of that, such as the rise that opens it, needs no reset.
        if (self.session != session or (self.terminal != terminal and self.phase != .closed)) {
            self.phase = .closed;
            // USB configures after boot. That must not hide the chip's reason from the first host.
            self.pseudo_reset(if (self.opened) c.OT_PLAT_RESET_REASON_SOFTWARE else self.reset_reason);
        }
        self.session = session;
        self.terminal = terminal;
        if (dtr and self.phase == .closed) {
            self.phase = .settling;
            self.settle_start = self.owner.now_us();
        }
        if (self.phase == .settling and self.owner.now_us() -% self.settle_start >= 10_000) {
            self.phase = .open;
            self.opened = true;
            if (self.chunk) |chunk| bus.send(context, chunk);
        }

        if (self.boot_pending) self.send_reset_status();

        var input: [256]u8 = undefined;
        const received = if (self.bootloader_state == .idle) bus.receive(context, &input) else 0;
        if (self.phase != .closed) for (input[0..received]) |*byte| {
            c.otNcpHdlcReceive(byte, 1);
            if (self.reset_requested) |reason| {
                // On CDC a starting host sends RESET before the held boot status can leave.
                self.pseudo_reset(if (self.opened) reason else self.reset_reason);
                return;
            }
            if (self.bootloader_state == .draining) break;
        };

        self.owner.pending.store(false, .release);
        if (self.bootloader_state == .idle) {
            self.adapter.process(self.instance);
            alarm.process(&self.owner, self.instance);
        }
        if (self.phase == .open and self.chunk != null and bus.sent(context)) {
            self.chunk = null;
            c.otNcpHdlcSendDone();
        }
        c.otTaskletsProcess(self.instance);
        if (self.bootloader_state == .draining) {
            if (self.phase == .open and self.chunk == null and !c.otTaskletsArePending(self.instance)) {
                self.bootloader_state = .entered;
                self.log_count = 0;
                self.adapter.reset();
                self.bootloader.?();
            }
            return;
        }
        // Spinel prioritizes responses only at frame boundaries. Encode a log on
        // an idle wire so it cannot be split behind a backlog into a second chunk.
        if (self.phase == .open and self.chunk == null and self.log_count != 0 and
            !c.otTaskletsArePending(self.instance) and microzig_ot_rcp_can_log())
        {
            const entry = &self.logs[self.log_head];
            microzig_ot_rcp_spinel_log(self.instance, entry.level, &entry.line);
            self.log_head = (self.log_head + 1) % self.logs.len;
            self.log_count -= 1;
            c.otTaskletsProcess(self.instance);
        }
    }

    /// Call from the foreground, including from platform callbacks.
    pub fn log(self: *Rcp, level: c.otLogLevel, line: []const u8) void {
        if (self.log_count == self.logs.len) return;
        const entry = &self.logs[(self.log_head + self.log_count) % self.logs.len];
        entry.level = level;
        const len = @min(line.len, entry.line.len);
        @memcpy(entry.line[0..len], line[0..len]);
        entry.line[len] = 0;
        self.log_count += 1;
    }

    fn send_hdlc(bytes: [*c]const u8, count: u16) callconv(.c) c_int {
        const self: *Rcp = @alignCast(@fieldParentPtr("owner", routing.current()));
        const chunk = if (self.prepend_flag) chunk: {
            self.prepend_flag = false;
            // A peer may still be waiting for the byte following an escape.
            self.reset_chunk[0] = 0x7e;
            @memcpy(self.reset_chunk[1..][0..count], bytes[0..count]);
            break :chunk self.reset_chunk[0 .. @as(usize, count) + 1];
        } else bytes[0..count];
        self.chunk = chunk;
        if (self.phase == .open) self.transport.vtable.send(self.transport.context, chunk);
        return count;
    }
};

extern fn microzig_ot_rcp_clear_link_raw(instance: *c.otInstance) void;

export fn microzig_ot_rcp_before_phy_disable(instance: *c.otInstance) void {
    const self: *Rcp = @alignCast(@fieldParentPtr("owner", routing.current()));
    if (self.adapter.latch_quarantine()) self.adapter.process(instance);
}

export fn microzig_ot_rcp_radio_fault(instance: *c.otInstance) void {
    microzig_ot_rcp_clear_link_raw(instance);
    const self: *Rcp = @alignCast(@fieldParentPtr("owner", routing.current()));
    self.log(c.OT_LOG_LEVEL_CRIT, "Radio unavailable after hardware fault");
}

export fn otPlatEntropyGet(buffer: [*]u8, length: u16) c.otError {
    const owner = routing.current();
    owner.entropy(buffer[0..length]) catch owner.radio.fail(.entropy);
    return c.OT_ERROR_NONE;
}

export fn otPlatAssertFail(file: [*:0]const u8, line: c_int) noreturn {
    const adapter = routing.current().radio;
    adapter.disable_for_fatal();
    std.log.err("OpenThread assertion at {s}:{d}", .{ std.mem.span(file), line });
    adapter.fatal(.assertion);
}

export fn otTaskletsSignalPending(instance: *c.otInstance) void {
    routing.from(instance).pending.store(true, .release);
}

export fn otPlatReset(instance: *c.otInstance) void {
    const self: *Rcp = @alignCast(@fieldParentPtr("owner", routing.from(instance)));
    self.reset_requested = c.OT_PLAT_RESET_REASON_SOFTWARE;
}

export fn microzig_ot_rcp_has_bootloader(instance: *c.otInstance) bool {
    const self: *Rcp = @alignCast(@fieldParentPtr("owner", routing.from(instance)));
    return self.bootloader != null;
}

export fn otPlatResetToBootloader(instance: *c.otInstance) c.otError {
    const self: *Rcp = @alignCast(@fieldParentPtr("owner", routing.from(instance)));
    if (self.bootloader == null) return c.OT_ERROR_NOT_IMPLEMENTED;
    self.bootloader_state = .draining;
    return c.OT_ERROR_NONE;
}

export fn otPlatGetResetReason(instance: *c.otInstance) c.otPlatResetReason {
    const self: *Rcp = @alignCast(@fieldParentPtr("owner", routing.from(instance)));
    return self.reset_reason;
}

export fn otPlatTimeGet() u64 {
    return routing.current().radio.radio.now_us();
}

/// Called by the stack RESET handler while the old HDLC decoder is on the stack.
export fn microzig_ot_reset_radio_stack(instance: *c.otInstance) void {
    const self: *Rcp = @alignCast(@fieldParentPtr("owner", routing.from(instance)));
    self.reset_requested = c.OT_PLAT_RESET_REASON_POWER_ON;
}

extern fn microzig_ot_rcp_can_log() bool;
extern fn microzig_ot_rcp_spinel_log(instance: *c.otInstance, level: c.otLogLevel, line: [*:0]const u8) void;

export fn otPlatLogOutput(_: ?*c.otInstance, level: c.otLogLevel, line: [*:0]const u8) void {
    const self: *Rcp = @alignCast(@fieldParentPtr("owner", routing.current()));
    self.log(level, std.mem.span(line));
}

// Both transports are host-polled byte streams with no out-of-band wake line.
export fn otPlatWakeHost() void {}
