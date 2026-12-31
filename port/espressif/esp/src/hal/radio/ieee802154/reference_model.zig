//! Host oracle. Its inputs are calls, physical occurrences and independent latch
//! deliveries. Storage and operation identities belong to this ledger alone.
const std = @import("std");
const Radio = @import("drivers").base.IEEE802154_Radio;
const mac = @import("reference_frame.zig");
pub const max_ack_frame_len = mac.max_ack_frame_len;
const enhanced = @import("portable_enhanced.zig").enabled;

pub const Phase = enum { D, I, R, B, A, C, T, W, M };
pub const Point = enum { mask, read, before_events, after_read, decision, guard, reserve, stop, status, snapshot, after_snapshot, clear, after_clear, stale_clear, after_stale_clear, commit, dma, peer_dma, ack_dma, arm, unmask };
pub const Latch = enum { rx_sfd, rx_end, tx_sfd, tx_end, our_ack, peer_sfd, peer_ack, rx_abort, tx_abort, ed_end, deadline, watchdog, wake };
pub const Bits = std.EnumSet(Latch);
pub const Operation = enum { tx, scan, cca };
pub const Lease = enum { free, armed, ack, queued, borrowed, quarantined };
pub const Origin = enum { ordinary, response, backoff, window };
/// esp-openthread.md design tables: the base phases plus Rw (R with an open
/// window) and Q (a timed TX queued over I, R, Rw or A).
pub const Column = enum { D, I, R, Rw, Q, B, A, C, T, W, M };
/// `receive_at`: a zero duration cancels both windows.
pub const ReceiveAt = struct { channel: u8 = 11, start: u64 = 0, duration: u32 = 0 };

pub const Frame = struct {
    bytes: []const u8,
    // Override what the host reads from RX DMA independently of the air frame.
    rx_dma_bytes: ?[]const u8 = null,
    channel: u8 = 11,
    crc: bool = true,
    rssi: i8 = -42,
    lqi: u8 = 100,

    fn view(self: Frame, timestamp: ?u64) Radio.RxFrame {
        const fcs = std.hash.crc.@"CRC-16/KERMIT".hash(self.bytes);
        return .{
            .bytes = self.bytes,
            .fcs = .{ @truncate(fcs), @truncate(fcs >> 8) },
            .timestamp_us = timestamp,
            .channel = self.channel,
            .rssi = self.rssi,
            .lqi = self.lqi,
        };
    }
};

pub const Stimulus = union(enum) {
    time: u64,
    rx_sfd,
    rx_end: Frame,
    tx_sfd,
    tx_off_air,
    tx_end,
    own_ack,
    stop_abort,
    peer_end: Frame,
    measurement: struct { peak: i8, clear: bool },
    visible: struct { latch: Latch, arm: ?u32 = null, reason: u8 = 0, compare: ?u32 = null, respect_mask: bool = false },
    rssi: i8,
    peer_active: bool,
    stop_verified: bool,
    quiescent: bool,
    reset_verified: bool,
    fault: Radio.FaultReason,
    entropy: u32,
    /// Time from the timed-launch call's `now1` to its `now2`, in 1/16 us.
    launch_skew_ticks: u64,
    /// The TIMER0 overflow latch the skew check reads.
    launch_latch: bool,
};

pub const Injection = struct { at: Point, stimulus: Stimulus };
pub const Settings = mac.Settings;
/// One OpenThread energy scan asks for at most 65,535 ms.
const max_scan_us = if (enhanced) 65_535_000 else 65_535;
pub const Setting = union(enum) {
    pan: u16,
    short: u16,
    extended: [8]u8,
    coordinator: bool,
    accept_unaddressed: bool,
    promiscuous: bool,
    idle: bool,
    power: i8,
    threshold: i8,
    match_enabled: bool,
    add: Radio.Address,
    remove: Radio.Address,
    clear: Radio.AddressKind,

    fn typed(self: Setting) bool {
        return switch (self) {
            .idle, .power, .threshold, .add, .remove => true,
            else => false,
        };
    }
};

pub const Call = union(enum) {
    init: bool,
    deinit,
    view,
    enable: bool,
    disable,
    sleep,
    receive: u8,
    receive_at: ReceiveAt,
    tx: Radio.TxRequest,
    scan: struct { channel: u8, duration: u32 },
    cca,
    rssi,
    capabilities,
    now_us,
    state,
    sensitivity,
    get_promiscuous,
    get_power,
    get_threshold,
    fault_pending,
    poll: Radio.PollMode,
    notify: ?u8,
    setting: Setting,
    bad_fcs,
};

pub const Reply = union(enum) {
    ok,
    failure: Radio.Error,
    sample: i8,
    time: u64,
    state: Radio.State,
    value: bool,
    fault: Radio.FaultPending,
    capabilities: Radio.Capabilities,
    event: ?Radio.Event,
};

const Close = enum { quiet, retire, cancel, peer_timeout };

pub const Stop = enum { rx, own_ack, cca_tx, tx, peer, scan, cca };

pub const Obligation = union(enum) {
    acquire,
    clear: Bits,
    stale_clear,
    stop_deadline: u64,
    stop: Stop,
    waited: bool,
    snapshot,
    publish_result: std.meta.Tag(Radio.Event),
    reset,
    isolate,
    reserve_rx: u8,
    reserve_operation: struct { kind: Operation, credits: u8 },
    event_mask: Bits,
    dma_tx,
    dma_own_ack,
    dma_rx: u8,
    dma_peer: u8,
    fence,
    arm_rx: u8,
    arm_tx: TxLaunch,
    arm_measurement: struct { channel: u8, duration: u32, threshold: i8, cca: bool },
    watchdog: u64,
    slot: u64,
    window: u64,
    pending: bool,
    enhanced_ack: mac.Ack,
    publish_settings,
    pend_wake,
    wake: u8,
    /// The timed-launch call (esp-openthread.md proposal 6): route, TIMER1
    /// at `terminal`, TIMER0 toward `tick`.
    timed_launch: TimedLaunch,
    /// TIMER0 stopped and the launch route disabled.
    launch_disarm,
};
pub const TimedLaunch = struct { chained: bool, channel: u8, tick: u64, terminal: u64 };
pub const TxLaunch = struct {
    chained: bool,
    channel: u8,
    power: i8,
    threshold: i8,
    cca_mode: enum { energy },
    ack_wait_us: u32,
};

pub const DMA_Bindings = struct {
    rx: ?u8 = null,
    peer: ?u8 = null,
    tx: bool = false,
    own_ack: bool = false,
};

pub const Checkpoint = struct {
    point: Point,
    prefix: usize,
    dma: DMA_Bindings,
};

pub fn register_obligation(expected: Obligation) ?Obligation {
    return switch (expected) {
        .stop_deadline => |target| .{ .watchdog = target },
        .window => |target| .{ .slot = target },
        .clear, .event_mask => |sample| blk: {
            if (expected == .clear and sample.count() == 0) return null;
            var bits = sample;
            if (bits.contains(.peer_sfd)) {
                bits.remove(.peer_sfd);
                bits.insert(.rx_sfd);
            }
            break :blk if (expected == .clear) .{ .clear = bits } else .{ .event_mask = bits };
        },
        else => expected,
    };
}

/// What the ACK step made of a sample (esp-openthread.md proposal 17).
const AckStep = struct {
    outcome: enum { none, unanswered, withheld, notified } = .none,
    /// Software has written the pending bit of a legacy ACK.
    pending_written: bool = false,
    /// The step has handed the ACK over and cleared the MAC's latches.
    handed_over: bool = false,
    /// The obligations up to the hand-over.
    dma_prefix: usize = 0,
};

pub const AirAck = struct {
    const Disposition = enum { outstanding, verified, lost, ambiguous };

    arm: u32,
    lease: u8,
    frame: mac.Ack,
    power: i8,
    disposition: Disposition = .outstanding,
    air_done: bool = false,
};

const available_capabilities: Radio.Capabilities = .{
    .enhanced_ack = enhanced,
    .transmit_security = enhanced,
    .transmit_timing = enhanced,
    .receive_timing = enhanced,
    .receive_after_transmit = enhanced,
    .energy_scan = true,
    .csma_backoff = true,
    .transmit_retries = true,
    .ack_timeout = true,
    .sleep_to_tx = true,
    .rx_on_when_idle = true,
    .src_match = true,
};
const Request = struct { channel: u8, id: u32 };
pub const Win = struct { channel: u8, start: u64, end: u64 };
const Queued = struct { sender: Sender, tick: u64, keep: bool };

// esp-openthread.md table 5.
pub const stage_lead_us = 316;
pub const launch_skew_ticks = 9 * 16;
pub const launch_margin_us = 8;
pub const window_lead_us = 310;
/// What the watchdog of an untimed TX allows before its command (table 7).
const launch_reserve_us: u64 = if (enhanced) 286 else 0;
const horizon_us: u64 = 1 << 31;

pub fn launch_offset(chained: bool) u64 {
    if (@import("portable-host-options").is_h2) return if (chained) 482 else 256;
    return if (chained) 478 else 253;
}

/// The terminal deadline's start lead: ESP-IDF's, to the start of the PPDU.
pub fn terminal_lead(chained: bool) u64 {
    return if (chained) 256 else 98;
}

fn far_stage(tick: u64) u64 {
    return tick -% stage_lead_us;
}

fn window_due(window: Win) u64 {
    return window.start -% window_lead_us;
}

fn before(now: u64, cutoff: u64) bool {
    return @as(i64, @bitCast(now -% cutoff)) < 0;
}

fn earliest(a: ?u64, b: u64) u64 {
    const value = a orelse return b;
    return if (before(value, b)) value else b;
}
const Window = struct { channel: u8, until: u64, deferred: ?Request = null };
const Reception = struct {
    lease: u8,
    origin: Origin,
    channel: u8,
    request: ?u32,
    settings: Settings,
    generation: u32,
    saved: ?Radio.RxFrame = null,
    stamp: ?u64 = null,
    air_ack: ?usize = null,
};
const CcaOutcome = enum { busy, failed };
const Sender = struct {
    request: Radio.TxRequest,
    header: mac.Header,
    config: TxLaunch,
    cca_outcome: ?CcaOutcome = null,
    attempt: u16 = 0,
    last: ?u64 = 0,
    started: bool = false,
    seen_on_air: bool = false,
    launch: u64 = 0,
    peer: ?u8 = null,
    stamp: ?u64 = null,
    busy: u8 = 0,
    slot: ?u64 = null,
};
const Measure = struct {
    kind: Operation,
    previous: Radio.State,
    channel: u8,
    threshold: i8,
    /// Whole symbols after the ramp of the first start, for a scan.
    end: u64,
    peak: ?i8 = null,
    detection: enum { follows, last, none } = .last,
};
const Result = struct {
    event: Radio.Event,
    lease: ?u8 = null,
    token: ?Operation = null,
};

const RxBinding = struct {
    lease: u8,
    channel: u8,
    settings: Settings,

    fn legacy_ack(self: *const RxBinding, frame: Frame) ?mac.Ack {
        const ack = mac.receive(&self.settings, frame.bytes, frame.crc and frame.channel == self.channel).ack orelse return null;
        return if (ack.autonomous) ack else null;
    }
};

const Air = struct {
    receiving: bool = false,
    rx: ?Frame = null,
    rx_binding: ?RxBinding = null,
    ack_index: ?usize = null,
    transmitting: bool = false,
    tx_done: bool = false,
    tx_end_us: ?u64 = null,
    peer: ?Frame = null,
    peak: ?i8 = null,
    clear: bool = false,
};
const Evidence = struct {
    bits: Bits = .{},
    stale: Bits = .{},
    rx_reason: u8 = 0,
    tx_reason: u8 = 0,
    compare: [2]?u32 = @splat(null),
};

/// The wait for our owed ACK polls the MAC's latches. Without one, and with
/// none that `script` lands in the snapshot it returns, it lasts to its
/// deadline.
pub fn ack_wait_expires(script: []const Injection, latched: bool) bool {
    if (latched) return false;
    return script.len == 0 or (script[0].at != .snapshot and script[0].at != .before_events);
}

pub const Model = struct {
    installed: bool = false,
    enabled: bool = false,
    armed: Phase = .D,
    settings: Settings = .{},
    generation: u32 = 0,
    channel: u8 = 11,
    request_serial: u32 = 0,
    request: ?Request = null,
    window: ?Window = null,
    idle_started: bool = false,
    arm: u32 = 0,
    reception: ?Reception = null,
    sender: ?Sender = null,
    measure: ?Measure = null,
    now: u64 = 0,
    deadline: ?u64 = null,
    compare_generation: [2]u32 = @splat(0),
    entropy: u32 = 1,
    random: u32 = 1,
    rssi: ?i8 = null,
    peer_active: bool = true,
    air: Air = .{},
    evidence: Evidence = .{},
    stop_verified: bool = true,
    quiescent: bool = true,
    retirement: ?Stop = null,
    ack_service_at: ?u64 = null,
    retry_after_retirement: bool = false,
    software_peer_timeout: bool = false,
    terminal_busy: bool = false,
    closing_snapshot: bool = false,
    retiring_rx_unowed_ack: bool = false,
    retiring_rx_rejected: bool = false,
    reset_verified: bool = true,
    failure: ?Radio.FaultReason = null,
    sticky: Radio.FaultPending = .{},
    dispatch_fault: bool = false,
    isolated: bool = true,
    quarantined: bool = false,
    routes: Bits = .{},
    tx_dma_live: bool = false,
    own_ack_dma_live: bool = false,
    data_after_clear: ?u8 = null,
    peer_after_clear: ?u8 = null,
    leases: [19]Lease = @splat(.free),
    borrowed: ?u8 = null,
    results: [17]Result = undefined,
    len: usize = 0,
    added: usize = 0,
    tokens: std.EnumArray(Operation, ?u8) = .initFill(null),
    overrun: ?usize = null,
    overruns: u32 = 0,
    starved: bool = false,
    exhausted: bool = false,
    held_credit: bool = false,
    wake: bool = false,
    pending: bool = false,
    wake_serviced: bool = false,
    hook: ?u8 = null,
    obligations: [128]Obligation = undefined,
    obligation_count: usize = 0,
    checkpoints: [64]Checkpoint = undefined,
    checkpoint_count: usize = 0,
    dma_at_entry: DMA_Bindings = .{},
    acks: [64]AirAck = undefined,
    ack_count: usize = 0,
    script: []const Injection = &.{},
    cursor: usize = 0,
    // esp-openthread.md proposals 6-8 (enhanced images only).
    queued: ?Queued = null,
    current: ?Win = null,
    next: ?Win = null,
    launch_route: bool = false,
    far_blocked: bool = false,
    /// The radio deadline as the driver has armed it.
    armed_deadline: ?u64 = null,
    skew_end: bool = false,
    launching: bool = false,
    launch_skew_ticks: u64 = 0,
    /// The time of the last sample, unless none since the mask.
    sampled_at: ?u64 = null,
    /// No END of the last sample is older.
    end_date: u64 = 0,
    ack_step: AckStep = .{},
    launch_latch: bool = false,
    // esp-openthread.md proposal 15 (enhanced images only).
    /// Test only the arms of receive windows for a stale intent.
    window_arms_only: bool = false,
    /// A stale arm that served no window was retired in this dispatch.
    retired_other_arm: bool = false,
    receive_after_applied: bool = false,

    pub fn phase(self: *const Model) Phase {
        return if (self.enabled) self.armed else .D;
    }

    /// The design tables' column: Q over I, R, Rw and A; Rw for R serving
    /// an open window.
    pub fn column(self: *const Model) Column {
        if (!self.enabled) return .D;
        if (self.queued != null) return .Q;
        if (self.armed == .R and self.reception != null and self.reception.?.origin == .window) return .Rw;
        return switch (self.armed) {
            inline else => |tag| @field(Column, @tagName(tag)),
        };
    }

    /// The driver arms the radio deadline in every phase but A.
    fn arm_radio_deadline(self: *Model) void {
        if (self.armed != .A) self.armed_deadline = self.radio_deadline();
    }

    /// The radio deadline (table 7): the earliest of the far stage and the
    /// window boundaries; null when nothing is live.
    fn radio_deadline(self: *const Model) ?u64 {
        if (!enhanced or !self.enabled) return null;
        var target: ?u64 = null;
        if (self.queued) |queued| if (!self.far_blocked) {
            target = far_stage(queued.tick);
        };
        if (self.current) |window| target = earliest(target, window.end);
        if (self.next) |window| if (!self.keeps_window()) {
            target = earliest(target, window_due(window));
        };
        return target;
    }

    pub fn windows(self: *const Model) [2]?Win {
        return .{ self.current, self.next };
    }

    pub fn ledger(self: *const Model) []const Result {
        return self.results[0..self.len];
    }

    pub fn actions(self: *const Model) []const Obligation {
        return self.obligations[0..self.obligation_count];
    }

    pub fn credits(self: *const Model) usize {
        var count = self.len + @intFromBool(self.reception != null);
        for (self.tokens.values) |token| count += token orelse 0;
        return count - @intFromBool(self.held_credit);
    }

    pub fn dispatch(self: *Model, call: ?Call, script: []const Injection) !Reply {
        self.obligation_count = 0;
        self.checkpoint_count = 0;
        self.added = 0;
        self.wake_serviced = false;
        self.dispatch_fault = false;
        self.retired_other_arm = false;
        self.script = script;
        self.cursor = 0;
        self.sampled_at = null;
        self.reach(.mask);
        if (call) |c| if (self.submission_refusal(c)) |err| {
            self.reach(.commit);
            self.reach(.unmask);
            if (self.cursor != script.len) return error.UnreachedBoundary;
            return .{ .failure = err };
        };
        const old_guards = self.guards();
        const had_backlog = self.backlog();
        var reply: Reply = .ok;
        const sealing = if (call) |c| c == .sleep or c == .disable or c == .deinit else false;
        if (call) |c| {
            if (c == .notify and self.installed) {
                self.hook = c.notify;
                if (c.notify == null) self.pending = false;
            }
            if (!self.preflight(c, &reply)) {
                self.supersede_receive_after(c);
                if (!observes(c) and self.enabled) {
                    self.reach(.read);
                    var before_service = self.armed;
                    self.service(self.sample_process(), false, false, sealing, null);
                    if (self.retirement != null) _ = self.close(if (sealing) .cancel else .retire);
                    self.service_timed(before_service, !sealing);
                    if (!sealing) self.continue_rx();
                    if (self.enabled) {
                        self.reach(.decision);
                        before_service = self.armed;
                        self.service(self.sample_process(), false, false, sealing, null);
                        if (self.retirement != null) _ = self.close(if (sealing) .cancel else .retire);
                        self.service_timed(before_service, !sealing);
                        if (!sealing) self.continue_rx();
                    }
                }
                reply = self.invoke(c);
            }
        } else if (self.enabled) {
            self.reach(.read);
            const before_service = self.armed;
            self.service(self.sample_process(), false, false, false, null);
            if (self.retirement != null) _ = self.close(.retire);
            self.service_timed(before_service, true);
            self.continue_rx();
        }
        switch (self.armed) {
            .A => self.route(bits_of(&.{ .rx_sfd, .rx_end, .tx_sfd, .our_ack, .rx_abort })),
            .W => self.route(bits_of(&.{ .peer_sfd, .peer_ack, .rx_abort, .tx_abort })),
            .I => self.route(.{}),
            .R, .B => if (self.reception == null) self.route(.{}),
            else => {},
        }
        self.wake = self.wake or (self.enabled and (self.guards() & ~old_guards) != 0) or (!had_backlog and self.backlog());
        if (self.wake and self.hook != null) {
            if (self.isolated or self.wake_serviced) {
                self.emit(.{ .wake = self.hook.? });
                self.wake = false;
                self.pending = false;
            } else if (!self.pending) {
                self.emit(.pend_wake);
                self.pending = true;
            }
        } else if (self.hook == null) self.pending = false;
        self.arm_radio_deadline();
        self.reach(.commit);
        self.reach(.unmask);
        self.dma_at_entry = self.dma_at(self.obligation_count);
        if (self.cursor != script.len) return error.UnreachedBoundary;
        return reply;
    }

    fn dma_at(self: *const Model, prefix: usize) DMA_Bindings {
        var dma = self.dma_at_entry;
        for (self.obligations[0..prefix]) |entry| switch (entry) {
            .stale_clear => dma = .{},
            .dma_rx => |slot| dma.rx = slot,
            .dma_peer => |slot| dma.peer = slot,
            .dma_tx => dma.tx = true,
            .dma_own_ack => dma.own_ack = true,
            .reset => if (self.reset_verified) {
                dma = .{};
            },
            else => {},
        };
        return dma;
    }

    fn reach(self: *Model, point: Point) void {
        self.reach_prefix(point, self.obligation_count);
    }

    fn reach_prefix(self: *Model, point: Point, prefix: usize) void {
        if (self.cursor < self.script.len and self.script[self.cursor].at == point) {
            self.checkpoints[self.checkpoint_count] = .{ .point = point, .prefix = prefix, .dma = self.dma_at(prefix) };
            self.checkpoint_count += 1;
        }
        while (self.cursor < self.script.len and self.script[self.cursor].at == point) {
            const stimulus = self.script[self.cursor].stimulus;
            self.cursor += 1;
            switch (stimulus) {
                .time => |value| self.now = value,
                .rx_sfd => self.air.receiving = true,
                .rx_end => |frame| {
                    self.air.receiving = false;
                    if (self.air.rx_binding) |binding| {
                        self.air.rx = frame;
                        if (self.air.ack_index == null) {
                            if (binding.legacy_ack(frame)) |ack| {
                                const index = self.launch_ack(binding.lease, binding.settings.power_for(binding.channel), ack);
                                if (self.reception) |*rx| if (rx.air_ack == null) {
                                    rx.air_ack = index;
                                };
                            }
                        }
                    }
                },
                .tx_sfd => self.air.transmitting = true,
                .tx_off_air => self.air.transmitting = false,
                .tx_end => {
                    self.air.transmitting = true;
                    self.air.tx_done = true;
                    self.air.tx_end_us = self.air.tx_end_us orelse self.now;
                },
                .own_ack => {
                    if (self.air.ack_index) |index| self.acks[index].air_done = true;
                    self.air.ack_index = null;
                },
                .stop_abort => {
                    std.debug.assert(point == .stop);
                    self.latch_stop_abort();
                },
                .peer_end => |frame| {
                    self.air.peer = null;
                    if (self.air.tx_end_us) |end| if (self.sender) |sender| {
                        const wait = sender.config.ack_wait_us;
                        if (wait != 0 and self.now -% end <= wait) self.air.peer = frame;
                    };
                },
                .measurement => |value| {
                    self.air.peak = value.peak;
                    self.air.clear = value.clear;
                },
                .visible => |latch| {
                    if (latch.respect_mask and !self.routes.contains(latch.latch)) continue;
                    if (latch.arm == null or latch.arm == self.arm) {
                        self.evidence.bits.insert(latch.latch);
                        switch (latch.latch) {
                            .rx_abort => {
                                self.evidence.rx_reason = latch.reason;
                                switch (latch.reason) {
                                    2...6, 8, 9 => self.air.receiving = false,
                                    else => {},
                                }
                                if (latch.reason == 16 or latch.reason == 18 or (enhanced and latch.reason == 19)) self.stop_air_ack();
                            },
                            .tx_abort => self.evidence.tx_reason = latch.reason,
                            .deadline => self.evidence.compare[0] = latch.compare orelse self.compare_generation[0],
                            .watchdog => self.evidence.compare[1] = latch.compare orelse self.compare_generation[1],
                            else => {},
                        }
                    } else self.evidence.stale.insert(latch.latch);
                },
                .rssi => |value| self.rssi = value,
                .peer_active => |value| self.peer_active = value,
                .stop_verified => |value| self.stop_verified = value,
                .quiescent => |value| self.quiescent = value,
                .reset_verified => |value| self.reset_verified = value,
                .fault => |value| self.failure = value,
                .entropy => |value| self.entropy = value,
                .launch_skew_ticks => |value| self.launch_skew_ticks = value,
                .launch_latch => |value| self.launch_latch = value,
            }
        }
    }

    fn route(self: *Model, bits: Bits) void {
        if (self.routes.eql(bits)) return;
        self.routes = bits;
        self.emit(.{ .event_mask = bits });
    }

    fn latch_stop_abort(self: *Model) void {
        const producer = self.retirement orelse self.stop_producer() orelse unreachable;
        switch (producer) {
            .cca_tx, .tx, .peer => {
                const waiting = producer == .peer or (self.air.tx_done and
                    self.sender != null and self.sender.?.config.ack_wait_us != 0);
                self.evidence.bits.insert(.tx_abort);
                self.evidence.tx_reason = if (waiting) 1 else 17;
            },
            .rx, .own_ack, .scan, .cca => {
                const ack_in_progress = self.air.ack_index != null;
                self.evidence.bits.insert(.rx_abort);
                self.evidence.rx_reason = if (producer == .scan or producer == .cca) 25 else if (ack_in_progress) 17 else 1;
            },
        }
    }

    fn emit(self: *Model, obligation: Obligation) void {
        switch (obligation) {
            .isolate => {
                self.routes = .{};
                self.air.rx_binding = null;
            },
            .dma_tx => self.tx_dma_live = true,
            .dma_own_ack => if (!enhanced) {
                self.own_ack_dma_live = true;
            },
            .enhanced_ack => self.own_ack_dma_live = true,
            .stale_clear => {
                self.tx_dma_live = false;
                self.own_ack_dma_live = false;
            },
            .reset => {
                self.air.rx_binding = null;
                if (self.reset_verified) {
                    self.tx_dma_live = false;
                    self.own_ack_dma_live = false;
                }
            },
            else => {},
        }
        self.obligations[self.obligation_count] = obligation;
        self.obligation_count += 1;
    }

    fn backbone(self: *const Model) Radio.State {
        if (!self.enabled) return .disabled;
        if (self.sender != null) return .transmit;
        if (self.measure) |op| return if (op.kind == .scan) .energy_scan else op.previous;
        return if (self.armed == .R or self.armed == .A) .receive else .sleep;
    }

    fn backlog(self: *const Model) bool {
        return self.len != 0 or self.overrun != null or self.sticky.pending;
    }

    fn busy(self: *const Model) bool {
        return self.sender != null or self.measure != null or self.air.receiving or self.armed == .A;
    }

    fn guards(self: *const Model) u7 {
        const available = self.enabled and !self.busy();
        const free = 16 -| self.credits();
        const flags = [7]bool{
            available,
            available and free >= 2 and self.tokens.get(.tx) == null,
            available and free >= 1 and self.tokens.get(.scan) == null,
            available and free >= 1 and self.tokens.get(.cca) == null,
            self.enabled and self.sender == null and self.measure == null,
            self.window == null or !self.air.receiving,
            self.reception != null and self.armed != .A and self.rssi != null,
        };
        var mask: u7 = 0;
        for (flags, 0..) |flag, i| mask |= @as(u7, @intFromBool(flag)) << @as(u3, @intCast(i));
        return mask;
    }

    fn retire_window(self: *Model, promote: bool) void {
        if (self.window) |window| {
            if (promote) if (window.deferred) |request| {
                self.channel = request.channel;
                self.request = request;
            };
            self.window = null;
            self.evidence.bits.remove(.deadline);
        }
    }

    fn due(self: *const Model, target: u64, seen: Evidence, role: enum { continuation, terminal }) bool {
        const bit: Latch = if (role == .continuation) .deadline else .watchdog;
        const index = @backingInt(role);
        return self.now -% target < (@as(u64, 1) << 63) or
            (seen.bits.contains(bit) and seen.compare[index] == self.compare_generation[index]);
    }

    fn bound(self: *Model, until: u64) void {
        self.deadline = until;
        self.compare_generation[1] +%= 1;
        self.evidence.bits.remove(.watchdog);
        self.emit(.{ .watchdog = until });
    }

    fn append(self: *Model, item: Result) void {
        self.results[self.len] = item;
        self.len += 1;
        self.added += 1;
        self.emit(.{ .publish_result = item.event });
        if (item.lease) |slot| self.leases[slot] = .queued;
        if (item.token) |token| self.tokens.set(token, 0);
    }

    fn lease(self: *Model, peer: bool) ?u8 {
        const first: usize = if (peer) 17 else 0;
        const end: usize = if (peer) 19 else 17;
        for (first..end) |i| {
            if (self.leases[i] != .free) continue;
            self.leases[i] = .armed;
            return @intCast(i);
        }
        return null;
    }

    fn clear_retired(self: *Model) void {
        self.reach(.stale_clear);
        self.emit(.stale_clear);
        var retained: Bits = .{};
        for ([_]Latch{ .wake, .deadline, .watchdog }) |bit| {
            if (self.evidence.bits.contains(bit)) retained.insert(bit);
        }
        self.evidence = .{ .bits = retained, .compare = self.evidence.compare };
        self.air = .{};
        self.reach(.after_stale_clear);
        if (self.data_after_clear) |slot| self.leases[slot] = .free;
        if (self.peer_after_clear) |slot| self.leases[slot] = .free;
        self.data_after_clear = null;
        self.peer_after_clear = null;
    }

    fn continue_rx(self: *Model) void {
        if (!self.enabled or self.reception != null or self.retirement != null) return;
        if (self.measure != null) self.continue_scan();
        if (!self.enabled or self.measure != null) return;
        if (self.retry_after_retirement) {
            self.retry_after_retirement = false;
            const sender = &self.sender.?;
            if (sender.config.chained and sender.request.max_csma_backoffs > 0) self.choose_slot() else self.start_tx();
        }
        if (self.exhausted) self.tx_result(.channel_access_failure, null);
        if (self.sender) |sender| {
            const slot = sender.slot orelse return;
            if (@as(i64, @bitCast(self.now -% slot)) >= 0) {
                // Stopping the compare takes its latch with it.
                self.evidence.bits.remove(.deadline);
                self.start_tx();
            } else self.start_rx(.backoff, sender.config.channel);
        } else if (self.window) |window| {
            self.start_rx(.response, window.channel);
        } else if (self.request != null or (self.settings.idle and self.idle_started)) {
            self.start_rx(.ordinary, self.channel);
        } else if (self.desired_window()) |window| {
            // esp-openthread.md proposal 7, "Yield": only where the
            // continuation would otherwise choose I.
            self.start_rx(.window, window.channel);
        }
    }

    // ---- esp-openthread.md proposals 6 and 7, tables 3, 4 and 7 ----

    /// The due window that may listen: while Q is set, only the one Q keeps.
    fn desired_window(self: *const Model) ?Win {
        if (!enhanced) return null;
        const window = self.current orelse return null;
        if (self.queued) |queued| if (!queued.keep) return null;
        return window;
    }

    /// Q keeps the window open at its admission until the launch stage or
    /// the window's own end; a successor stays closed meanwhile.
    fn keeps_window(self: *const Model) bool {
        const queued = self.queued orelse return false;
        return queued.keep and self.current != null;
    }

    /// Window boundaries: the due window ends at its end; the next falls
    /// due at its start less the open lead and takes over, unless Q keeps
    /// the open one, which keeps its own end (table 3, window start in Q).
    fn advance_windows(self: *Model) void {
        if (self.current) |window| if (!before(self.now, window.end)) {
            self.current = null;
            if (self.queued) |*queued| queued.keep = false;
        };
        const window = self.next orelse return;
        if (self.keeps_window() or before(self.now, window_due(window))) return;
        self.next = null;
        self.current = if (before(self.now, window.end)) window else null;
    }

    fn owned(self: *const Model) bool {
        const rx = self.reception orelse return false;
        return self.air.receiving or rx.stamp != null or rx.saved != null;
    }

    /// A quiet arm that is not the one the continuation would start now.
    fn arm_stale(self: *const Model) bool {
        const rx = self.reception orelse return false;
        if (self.owned() or self.sender != null or self.measure != null) return false;
        if (self.window_arms_only and rx.origin != .window) return false;
        if (self.window) |window| return rx.origin != .response or rx.channel != window.channel;
        if (self.request != null or (self.settings.idle and self.idle_started))
            return rx.origin != .ordinary or rx.channel != self.channel;
        const window = self.desired_window() orelse return true;
        return rx.origin != .window or rx.channel != window.channel;
    }

    fn retire_stale_arm(self: *Model) void {
        if (self.reception.?.origin != .window) self.retired_other_arm = true;
        _ = self.close(.quiet);
    }

    // ---- esp-openthread.md proposal 15 ----

    /// The RX request of the TX that is queued or on the radio.
    fn receive_after(self: *Model) ?*bool {
        if (self.queued) |*queued| return &queued.sender.request.receive_after;
        if (self.sender) |*sender| return &sender.request.receive_after;
        return null;
    }

    fn supersede_receive_after(self: *Model, call: Call) void {
        switch (call) {
            .sleep, .disable, .deinit => {},
            .setting => |setting| if (setting != .idle) return,
            else => return,
        }
        if (self.receive_after()) |flag| flag.* = false;
    }

    fn channel_in_use(self: *const Model) u8 {
        if (self.sender) |sender| return sender.config.channel;
        if (self.measure) |measure| return measure.channel;
        return if (self.reception) |rx| rx.channel else self.channel;
    }

    /// The terminal turns idle RX on, on the channel of its TX.
    fn apply_receive_after(self: *Model, sender: *const Sender, status: Radio.TxStatus) void {
        if (!enhanced or !sender.request.receive_after or status == .aborted) return;
        self.retire_window(false);
        self.request = null;
        self.channel = sender.config.channel;
        self.idle_started = true;
        self.settings.idle = true;
        self.receive_after_applied = true;
    }

    fn cancel_windows(self: *Model) void {
        self.current = null;
        self.next = null;
        if (self.queued) |*queued| queued.keep = false;
    }

    /// Sleep ends every window whose start is reached and keeps the others,
    /// due or not (table 4).
    fn sleep_windows(self: *Model) void {
        for ([_]*?Win{ &self.current, &self.next }) |slot| {
            if (slot.*) |window| if (!before(self.now, window.start)) {
                slot.* = null;
            };
        }
    }

    /// Q ends without a launch: nothing taken, nothing on air.
    fn finish_queued(self: *Model, status: Radio.TxStatus) void {
        const queued = self.queued orelse return;
        self.queued = null;
        self.far_blocked = false;
        self.apply_receive_after(&queued.sender, status);
        self.append(.{ .event = .{ .tx_done = .{ .status = status, .timestamp_us = 0 } }, .token = .tx });
    }

    fn disarm_launch(self: *Model) void {
        if (!self.launch_route) return;
        self.launch_route = false;
        self.emit(.launch_disarm);
    }

    /// The radio deadline service (table 3): window boundaries, then the
    /// far stage. `before_service` is the phase before this settlement.
    fn service_timed(self: *Model, before_service: Phase, launch: bool) void {
        if (!enhanced or !self.enabled) return;
        defer self.arm_radio_deadline();
        if (self.armed == .A) {
            // Our ACK defers all of it to the service that finds its terminal.
            if (before_service != .A) return;
            if (self.armed_deadline) |target| if (!before(self.now, target)) {
                self.armed_deadline = null;
            };
            if (self.queued) |queued| if (!before(self.now, far_stage(queued.tick))) {
                self.far_blocked = true;
            };
            return;
        }
        self.advance_windows();
        if (self.queued) |queued| if (launch and !before(self.now, far_stage(queued.tick))) {
            if (self.armed == .M) {
                // The owner finishes first; the TX is then late.
                self.far_blocked = true;
            } else if (self.far_blocked or before_service == .A or before_service == .M) {
                self.finish_queued(.missed);
                self.idle_started = self.settings.idle;
            } else return self.launch_stage();
        };
        // Also with no window recorded: a frame can hold the arm past its
        // window's end (table 3, window end in Rw).
        if (self.arm_stale()) self.retire_stale_arm();
    }

    /// The launch stage (proposal 6): retire the I, R or Rw owner, then the
    /// timed-launch call.
    fn launch_stage(self: *Model) void {
        self.launching = true;
        _ = self.close(.cancel);
        self.launching = false;
        if (self.dispatch_fault or !self.enabled) return;
        const queued = self.queued orelse return;
        self.queued = null;
        self.far_blocked = false;
        self.idle_started = self.settings.idle;
        // An open window stays due; the response window is dropped (table 7).
        self.retire_window(false);
        self.sender = queued.sender;
        const tx = &self.sender.?;
        tx.launch = queued.tick;
        tx.started = false;
        tx.seen_on_air = false;
        tx.slot = null;
        tx.stamp = null;
        self.peer_active = true;
        self.arm +%= 1;
        self.armed = if (tx.config.chained) .C else .T;
        self.clear_retired();
        var mask = bits_of(&.{ .tx_sfd, .tx_end, .rx_abort, .tx_abort });
        if (tx.config.ack_wait_us != 0) {
            mask.insert(.peer_sfd);
            mask.insert(.peer_ack);
        }
        self.route(mask);
        self.emit(.dma_tx);
        self.reach(.dma);
        if (tx.config.ack_wait_us != 0) {
            if (tx.peer == null) tx.peer = self.lease(true);
            if (tx.peer == null) {
                self.record_fault(.event_reservation);
                return;
            }
            self.emit(.{ .dma_peer = tx.peer.? });
            self.reach(.peer_dma);
        }
        // TIMER1 from the call's own clock read (table 7): the base budget
        // shifted by the wait to the tick.
        const lead = terminal_lead(tx.config.chained);
        const airtime: u64 = if (tx.config.chained) 4256 else ppdu(tx.request.bytes);
        self.deadline = queued.tick +% (lead + airtime + 320);
        self.compare_generation[1] +%= 1;
        self.evidence.bits.remove(.watchdog);
        self.launch_route = true;
        self.emit(.fence);
        self.emit(.{ .timed_launch = .{ .chained = tx.config.chained, .channel = tx.config.channel, .tick = queued.tick, .terminal = self.deadline.? } });
        // Steps 2 and 5 of the call.
        const ahead: i64 = @bitCast(queued.tick -% self.now);
        if (ahead < launch_margin_us) {
            // Refused: TIMER0 never started, nothing sent.
            self.launch_route = false;
            self.tx_dma_live = false;
            self.tx_result(.missed, null);
            self.continue_rx();
            return;
        }
        self.now +%= self.launch_skew_ticks / 16;
        if (self.launch_skew_ticks <= launch_skew_ticks) return;
        self.launch_route = false;
        if (!self.launch_latch) {
            // Stopped before the ramp: nothing sent.
            self.tx_dma_live = false;
            self.tx_result(.missed, null);
            self.continue_rx();
            return;
        }
        // STOP in the ramp, then settle the producer as a skew-stopped launch.
        self.skew_end = true;
        _ = self.close(.cancel);
        if (self.sender != null) self.tx_result(.aborted, null);
        self.skew_end = false;
        if (self.enabled) self.continue_rx();
    }

    /// `transmit` with `tx_at_us` (table 4).
    fn admit_timed(self: *Model, request: Radio.TxRequest, at: u64) Radio.Error!Reply {
        if (!self.enabled) return error.InvalidState;
        if (self.sender != null or self.measure != null or self.queued != null or self.tokens.get(.tx) != null)
            return error.Busy;
        switch (self.armed) {
            .I, .R, .A => {},
            else => return error.Busy,
        }
        if (request.max_frame_retries != 0 or !valid_channel(request.channel) or
            (request.csma_ca and request.max_csma_backoffs > 5)) return error.InvalidArgument;
        const header = mac.decode(request.bytes) orelse return error.InvalidFrame;
        if (header.ack and !header.can_ack()) return error.InvalidFrame;
        if (header.kind == 2 and header.version < 2 and
            (request.bytes.len != 3 or request.bytes[0] & 0xef != 2 or request.bytes[1] != 0)) return error.InvalidFrame;
        const ahead: i64 = @bitCast(at -% self.now);
        if (ahead > horizon_us) return error.InvalidArgument;
        if (self.credits() - @intFromBool(self.reception != null) + 2 > 16) return error.Busy;
        self.tokens.set(.tx, 2);
        self.emit(.{ .reserve_operation = .{ .kind = .tx, .credits = 2 } });
        self.reach(.reserve);
        var queued_request = request;
        // One CCA at the launch, no backoff (table 3, busy CCA).
        queued_request.max_csma_backoffs = 0;
        self.queued = .{
            .sender = .{
                .request = queued_request,
                .header = header,
                .config = .{
                    .chained = request.csma_ca,
                    .channel = request.channel,
                    .power = request.tx_power orelse self.settings.power_for(request.channel),
                    .threshold = self.settings.threshold,
                    .cca_mode = .energy,
                    .ack_wait_us = if (!header.ack) 0 else if (header.version == 2) 4512 else 864,
                },
            },
            .tick = at -% launch_offset(request.csma_ca),
            // The window open now, not one that waits for a frame of the
            // ended window (proposal 7, "Timed TX").
            .keep = if (self.reception) |rx| rx.origin == .window and
                self.current != null and self.current.?.channel == rx.channel else false,
        };
        // Within the stage lead already: the launch stage runs now.
        self.service_timed(self.armed, true);
        return .ok;
    }

    /// `receive_at` (proposal 7; table 4).
    fn receive_window(self: *Model, request: ReceiveAt) Radio.Error!void {
        if (request.duration == 0) {
            self.cancel_windows();
        } else {
            if (!valid_channel(request.channel)) return error.InvalidArgument;
            self.advance_windows();
            // With a due window this queues its successor; otherwise it
            // replaces any pending window.
            self.next = .{ .channel = request.channel, .start = request.start, .end = request.start +% request.duration };
            self.advance_windows();
        }
        const stale = self.arm_stale();
        if (stale) {
            self.retire_stale_arm();
            if (self.dispatch_fault) return error.Aborted;
        }
        if (stale or (self.armed == .I and self.reception == null and self.desired_window() != null)) {
            self.continue_rx();
            if (self.dispatch_fault) return error.Aborted;
        }
    }

    fn start_rx(self: *Model, origin: Origin, channel: u8) void {
        self.armed = if (origin == .backoff) .B else .R;
        if (self.credits() >= 16) {
            if (!self.starved) {
                self.starved = true;
                if (self.overrun == null) self.overrun = self.len;
                self.overruns +|= 1;
            }
            return;
        }
        const slot = self.lease(false) orelse {
            self.record_fault(.event_reservation);
            return;
        };
        self.emit(.{ .reserve_rx = slot });
        self.reach(.reserve);
        self.clear_retired();
        self.route(bits_of(&.{ .rx_sfd, .rx_end, .tx_sfd, .our_ack, .rx_abort }));
        self.starved = false;
        self.rssi = null;
        self.arm +%= 1;
        self.reception = .{
            .lease = slot,
            .origin = origin,
            .channel = channel,
            .request = if (origin == .ordinary and self.request != null) self.request.?.id else null,
            .settings = self.settings,
            .generation = self.generation,
        };
        self.emit(.{ .dma_rx = slot });
        self.reach(.dma);
        self.emit(.fence);
        self.emit(.{ .arm_rx = channel });
        self.air.rx_binding = .{ .lease = slot, .channel = channel, .settings = self.settings };
        self.reach(.arm);
        if (self.failure) |reason| self.record_fault(reason);
    }

    fn release_rx(self: *Model, during_stop: bool) void {
        const rx = self.reception orelse return;
        if (during_stop or self.terminal_busy) self.data_after_clear = rx.lease else self.leases[rx.lease] = .free;
        self.reception = null;
        self.armed = if (self.sender != null) .B else .I;
        self.deadline = null;
    }

    fn launch_ack(self: *Model, lease_id: u8, power: i8, ack: mac.Ack) usize {
        const index = self.ack_count;
        self.acks[index] = .{ .arm = self.arm, .lease = lease_id, .frame = ack, .power = power };
        // The legacy MAC starts with the register's clear override. A Pending
        // write is observable only while this ACK is still outstanding.
        if (ack.autonomous) {
            self.acks[index].frame.pending = false;
            self.acks[index].frame.bytes[0] &= 0xef;
        }
        self.ack_count += 1;
        self.air.ack_index = index;
        return index;
    }

    fn stop_air_ack(self: *Model) void {
        if (self.air.ack_index) |index| self.acks[index].disposition = .lost;
        self.air.ack_index = null;
    }

    fn publish_rx(self: *Model, disposition: AirAck.Disposition) void {
        const rx = self.reception.?;
        var frame = rx.saved.?;
        const verified = disposition == .verified;
        if (self.armed == .A) {
            if (self.terminal_busy) {
                self.retirement = .own_ack;
                self.ack_service_at = self.now;
            }
            if (rx.air_ack) |index| {
                const ack = &self.acks[index];
                ack.disposition = disposition;
                frame.ack_sent = verified;
                frame.acked_with_frame_pending = verified and ack.frame.pending;
            }
        }
        self.emit(.fence);
        self.append(.{ .event = .{ .rx = frame }, .lease = rx.lease });
        if (!rx.settings.idle and self.request != null and rx.request == self.request.?.id) self.request = null;
        self.reception = null;
        self.armed = if (self.sender != null) .B else .I;
        self.deadline = null;
    }

    fn ordinary_reject(reason: u8) bool {
        return switch (reason) {
            2...6, 8, 9 => true,
            else => false,
        };
    }

    fn frame_reject_only(evidence: Evidence) bool {
        const bits = evidence.bits;
        return bits.contains(.rx_abort) and ordinary_reject(evidence.rx_reason) and
            !bits.contains(.rx_end) and !bits.contains(.our_ack);
    }

    fn drop_rejected_rx(self: *Model, bits: Bits, closing: bool) void {
        if (!closing and self.terminal_busy and !self.reception.?.settings.promiscuous) {
            self.retiring_rx_rejected = true;
            if ((bits.contains(.rx_end) and self.air.rx != null) or bits.contains(.our_ack))
                self.retiring_rx_unowed_ack = true;
        }
        self.release_rx(closing);
    }

    fn receive_evidence(self: *Model, evidence: Evidence, closing: bool, faulting: bool) ?Radio.FaultReason {
        const rx = &self.reception.?;
        const bits = evidence.bits;
        var reason = if (bits.contains(.rx_abort)) evidence.rx_reason else null;
        const ack_phase = self.armed == .A;
        if (!ack_phase) {
            if (!closing and frame_reject_only(evidence)) {
                rx.stamp = null;
                self.deadline = null;
                return null;
            }
            const restart_end = !closing and reason == 9 and bits.contains(.rx_end) and
                self.air.rx != null and !self.air.receiving and !bits.contains(.our_ack) and
                (rx.stamp == null or !bits.contains(.rx_sfd));
            if (restart_end) {
                rx.stamp = null;
                self.deadline = null;
                reason = null;
            } else if ((!closing and reason == 1) or (reason != null and reason.? >= 2 and reason.? <= 9)) {
                self.drop_rejected_rx(bits, closing);
                return null;
            }
            const invalid_abort = if (reason) |value|
                !(closing and value == 1) and value != 16 and value != 18 and value != 17
            else
                false;
            if (!restart_end and bits.contains(.rx_sfd)) rx.stamp = rx.stamp orelse self.now;
            if (self.air.receiving and self.deadline == null and !closing and !faulting and !bits.contains(.rx_end))
                self.bound(self.now +% (4096 + 320));
            if (bits.contains(.rx_end)) if (self.air.rx) |air_frame| {
                var frame = air_frame;
                frame.bytes = air_frame.rx_dma_bytes orelse air_frame.bytes;
                const reception = mac.receive(&rx.settings, frame.bytes, frame.crc and frame.channel == rx.channel);
                if (restart_end and !reception.accepted) {
                    self.drop_rejected_rx(bits, closing);
                    return null;
                }
                if (self.terminal_busy and !rx.settings.promiscuous and reception.ack == null and !reception.withhold)
                    self.retiring_rx_unowed_ack = true;
                if (!reception.accepted) {
                    self.release_rx(closing);
                    return if (invalid_abort or bits.contains(.our_ack) or (reason != null and reason.? >= 16)) .producer_revocation else null;
                }
                const security_abort = enhanced and reason == 19 and
                    if (mac.decode(frame.bytes)) |header| header.version == 2 and header.can_ack() else false;
                if (invalid_abort and !security_abort) return .producer_revocation;
                rx.saved = frame.view(rx.stamp orelse self.now -| ((frame.bytes.len + 2) * 32));
                if (security_abort) {
                    if (self.terminal_busy and !closing) {
                        self.retirement = .own_ack;
                        self.ack_service_at = null;
                    }
                    self.publish_rx(.lost);
                    return null;
                }
                // The step refused a frame whose ACK shows as done, and nothing
                // else sends a version-2 ACK. A lost ACK claims none.
                if (enhanced and self.ack_step.outcome == .none and bits.contains(.our_ack) and
                    reason != 16 and reason != 18 and
                    (reception.withhold or (reception.ack != null and !reception.ack.?.autonomous)))
                    return .producer_revocation;
                if (enhanced and self.ack_step.outcome == .none and self.cuts_ack()) if (reception.ack) |ack| if (!ack.autonomous) {
                    if (self.terminal_busy and !closing) {
                        self.retirement = .own_ack;
                        self.ack_service_at = null;
                    }
                    self.publish_rx(.lost);
                    return null;
                };
                switch (self.ack_step.outcome) {
                    .none => {},
                    .unanswered, .withheld => {
                        // Delivered unACKed. Only a STOP ends the MAC's wait
                        // for the ACK.
                        if (self.ack_step.outcome == .withheld) {
                            self.wake = true;
                            self.spend_counter(rx, reception.ack.?);
                        }
                        self.retirement = .own_ack;
                        self.ack_service_at = null;
                        self.publish_rx(.lost);
                        return null;
                    },
                    .notified => {
                        self.leases[rx.lease] = .ack;
                        self.armed = .A;
                        self.bound(self.now +% (192 + 4256 + 320));
                        self.spend_counter(rx, reception.ack.?);
                        rx.air_ack = self.launch_ack(rx.lease, rx.settings.power_for(rx.channel), reception.ack.?);
                        return null;
                    },
                }
                if (reception.ack) |ack| {
                    self.leases[rx.lease] = .ack;
                    self.armed = .A;
                    self.deadline = null;
                    // The close's STOP explains reason 17, verified or not.
                    // Only a completion of an ACK software never launched revokes.
                    if (!enhanced and reason == 17 and closing and !ack.autonomous and bits.contains(.our_ack))
                        return .producer_revocation;
                    if (!closing and !faulting and !bits.contains(.our_ack) and reason != 16 and reason != 17 and reason != 18) {
                        if (enhanced and !ack.autonomous) {
                            // The step did not answer it, and nothing else does.
                            if (self.own_ack_dma_live) return .producer_revocation;
                            self.retirement = .own_ack;
                            self.ack_service_at = null;
                            self.publish_rx(.lost);
                            return null;
                        }
                        self.bound(self.now +% (192 + 4256 + 320));
                        if (ack.autonomous) {
                            // The step has emitted the write, if it was in time.
                            if (!enhanced or self.ack_step.pending_written) {
                                if (rx.air_ack) |index| self.acks[index].frame = ack;
                            }
                            if (!enhanced) self.emit(.{ .pending = ack.pending });
                        } else {
                            rx.air_ack = self.launch_ack(rx.lease, rx.settings.power_for(rx.channel), ack);
                            self.emit(.dma_own_ack);
                            self.reach(.ack_dma);
                            self.emit(.fence);
                            self.emit(.{ .enhanced_ack = ack });
                        }
                    }
                } else if (reception.withhold and !closing and !faulting and reason == null and !bits.contains(.our_ack)) {
                    self.retirement = .own_ack;
                    self.ack_service_at = null;
                    self.publish_rx(.lost);
                    return null;
                } else {
                    self.publish_rx(.lost);
                    return if (reason == 17) .producer_revocation else null;
                }
            };
            if (invalid_abort) return .producer_revocation;
        }
        if (self.armed != .A and (bits.contains(.our_ack) or
            (reason != null and reason.? >= 16 and reason.? <= 19)))
            return .producer_revocation;
        if (self.armed == .A) {
            const ack_done = if (rx.air_ack) |index| self.acks[index].air_done else false;
            const security_abort = enhanced and reason == 19 and rx.saved.?.ack_security != null and
                mac.decode(rx.saved.?.bytes).?.security_level >= 5;
            if (reason == 16 or reason == 18 or security_abort) {
                self.publish_rx(.lost);
            } else if (reason != null and !(closing and (reason == 1 or reason == 17))) {
                return .producer_revocation;
            } else if (bits.contains(.our_ack) and ack_done) {
                self.publish_rx(.verified);
            } else if (reason != null) {
                self.publish_rx(.lost);
            }
        }
        return null;
    }

    fn spend_counter(self: *Model, rx: anytype, ack: mac.Ack) void {
        if (ack.bytes[0] & 8 == 0) return;
        const seal = rx.settings.ack_security.?;
        rx.saved.?.ack_security = .{ .key_index = seal.key_index, .frame_counter = seal.counter };
        self.settings.ack_security.?.counter += 1;
    }

    fn start_tx(self: *Model) void {
        self.clear_retired();
        const tx = &self.sender.?;
        tx.launch = self.now;
        tx.started = false;
        tx.seen_on_air = false;
        tx.slot = null;
        tx.stamp = null;
        self.peer_active = true;
        self.arm +%= 1;
        self.armed = if (tx.config.chained) .C else .T;
        var mask = bits_of(&.{ .tx_sfd, .tx_end, .rx_abort, .tx_abort });
        if (tx.config.ack_wait_us != 0) {
            mask.insert(.peer_sfd);
            mask.insert(.peer_ack);
        }
        self.route(mask);
        self.emit(.dma_tx);
        self.reach(.dma);
        if (tx.config.ack_wait_us != 0) {
            if (tx.peer == null) tx.peer = self.lease(true);
            if (tx.peer == null) {
                self.record_fault(.event_reservation);
                return;
            }
            self.emit(.{ .dma_peer = tx.peer.? });
            self.reach(.peer_dma);
        }
        const lead = terminal_lead(tx.config.chained);
        const airtime: u64 = if (tx.config.chained) 4256 else ppdu(tx.request.bytes);
        self.bound(self.now +% (lead + airtime + 320 + launch_reserve_us));
        self.emit(.fence);
        self.emit(.{ .arm_tx = tx.config });
        self.reach(.arm);
        if (self.failure) |reason| self.record_fault(reason);
    }

    fn ppdu(bytes: []const u8) u64 {
        return (6 + bytes.len + 2) * 32;
    }

    fn start_result(self: *Model, sampled: bool) void {
        if (enhanced) self.disarm_launch();
        const tx = &self.sender.?;
        if (tx.started) return;
        tx.started = true;
        tx.attempt += 1;
        tx.last = if (sampled) self.now else self.now -| ((tx.request.bytes.len + 3) * 32);
        const credit = self.tokens.get(.tx).?;
        self.tokens.set(.tx, credit - 1);
        self.append(.{ .event = .{ .tx_started = .{ .attempt = tx.attempt, .timestamp_us = tx.last } } });
    }

    fn tx_result(self: *Model, settled: Radio.TxStatus, peer: ?Radio.RxFrame) void {
        var status = settled;
        if (enhanced) {
            self.disarm_launch();
            if (self.skew_end) {
                self.skew_end = false;
                // Never sent or acked: `failed` once SFD or TX_DONE evidence
                // came after the STOP, else `missed` (proposal 6).
                status = if (self.sender.?.started) .failed else if (settled == .channel_access_failure) settled else .missed;
            }
        }
        if (self.terminal_busy and self.retirement == null) {
            self.retirement = switch (self.armed) {
                .C => .cca_tx,
                .T => .tx,
                .W => .peer,
                else => null,
            };
        }
        const tx = self.sender.?;
        if (tx.peer) |slot| if (peer == null) {
            if (self.terminal_busy or self.closing_snapshot) self.peer_after_clear = slot else self.leases[slot] = .free;
        };
        self.append(.{
            .event = .{ .tx_done = .{ .status = status, .timestamp_us = tx.last, .ack = peer } },
            .lease = if (peer != null) tx.peer else null,
            .token = .tx,
        });
        self.sender = null;
        self.apply_receive_after(&tx, status);
        self.retry_after_retirement = false;
        self.exhausted = false;
        self.deadline = null;
        self.armed = .I;
    }

    fn choose_slot(self: *Model) void {
        const tx = &self.sender.?;
        const exponent = @as(u32, tx.busy) + 3;
        var seed = self.random;
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        self.random = seed;
        const slots = seed % (@as(u32, 1) << @as(u5, @intCast(@min(exponent, 5))));
        tx.slot = self.now +% (@as(u64, slots) * 320);
        self.compare_generation[0] +%= 1;
        self.evidence.bits.remove(.deadline);
        self.emit(.{ .slot = tx.slot.? });
        if (self.armed != .A) self.armed = .B;
    }

    fn charge_busy(self: *Model, retry: bool) void {
        const tx = &self.sender.?;
        tx.busy += 1;
        if (tx.busy > tx.request.max_csma_backoffs) {
            if (self.reception != null) {
                tx.slot = null;
                self.exhausted = true;
            } else self.tx_result(.channel_access_failure, null);
        } else if (retry) self.choose_slot();
    }

    fn no_ack(self: *Model, retry: bool) void {
        const tx = &self.sender.?;
        if (!retry or tx.attempt > tx.request.max_frame_retries) {
            self.tx_result(.no_ack, null);
            return;
        }
        tx.busy = 0;
        if (self.terminal_busy) {
            self.retirement = .peer;
            self.retry_after_retirement = true;
        } else if (tx.config.chained and tx.request.max_csma_backoffs > 0) {
            self.choose_slot();
        } else self.start_tx();
    }

    fn cca_conflicts(self: *const Model, bits: Bits) bool {
        const saved = if (self.sender) |tx| tx.started or tx.seen_on_air or tx.stamp != null else false;
        return saved or self.air.transmitting or bits.contains(.tx_sfd) or bits.contains(.tx_end) or
            bits.contains(.peer_sfd) or bits.contains(.peer_ack);
    }

    fn sender_evidence(self: *Model, evidence: Evidence, peer_active: bool, closing: bool, faulting: bool, sealing: bool, purpose: ?Close) ?Radio.FaultReason {
        const tx = &self.sender.?;
        const bits = evidence.bits;
        const reason = if (bits.contains(.tx_abort)) evidence.tx_reason else null;
        tx.seen_on_air = tx.seen_on_air or self.air.transmitting;
        const observed_cca: ?CcaOutcome = if (reason == 24) .failed else if (reason == 25) .busy else null;
        const cca_outcome = tx.cca_outcome orelse observed_cca;
        const started_on_air = bits.contains(.tx_sfd) or (bits.contains(.tx_end) and self.air.tx_done) or
            ((closing or cca_outcome != null or bits.contains(.rx_abort)) and tx.seen_on_air);
        const peer_phase = self.armed == .W;
        if (bits.contains(.rx_abort)) {
            if (!peer_phase and started_on_air) self.start_result(bits.contains(.tx_sfd));
            if (!peer_phase and bits.contains(.tx_end) and self.air.tx_done and tx.config.ack_wait_us != 0)
                self.armed = .W;
            return .producer_revocation;
        }
        if (enhanced and !peer_phase and reason == 19) {
            if (bits.contains(.tx_sfd) or bits.contains(.tx_end) or self.air.transmitting)
                self.start_result(bits.contains(.tx_sfd));
            self.tx_result(.failed, null);
            return null;
        }
        if (!peer_phase) {
            if (cca_outcome) |outcome| {
                if (started_on_air) self.start_result(bits.contains(.tx_sfd));
                if (self.armed != .C or self.cca_conflicts(bits) or
                    (reason != null and observed_cca != outcome and !(closing and reason == 17)))
                    return .producer_revocation;
                if (faulting) return null;
                self.deadline = null;
                if (self.terminal_busy) {
                    tx.cca_outcome = outcome;
                    self.retirement = .cca_tx;
                    return null;
                }
                tx.cca_outcome = null;
                if (outcome == .failed) self.tx_result(.failed, null) else self.charge_busy(purpose != .cancel);
                return null;
            }
            if (started_on_air) {
                self.start_result(bits.contains(.tx_sfd));
                if (self.armed == .C) {
                    self.armed = .T;
                    if (!bits.contains(.tx_end) and !closing and !faulting and reason == null)
                        self.bound(tx.launch +% (terminal_lead(true) + ppdu(tx.request.bytes) + 320 + if (tx.request.tx_at_us == null) launch_reserve_us else 0));
                }
            }
            if (bits.contains(.tx_end) and self.air.tx_done) {
                if (tx.config.ack_wait_us == 0) {
                    if (reason == null or (closing and reason == 17)) {
                        self.tx_result(.sent, null);
                        return null;
                    }
                    return .producer_revocation;
                }
                self.armed = .W;
                self.deadline = null;
            } else if (reason != null) {
                return if (closing and reason == 17) null else .producer_revocation;
            }
        }
        if (bits.contains(.peer_sfd)) tx.stamp = tx.stamp orelse self.now;
        if (self.armed != .W) {
            if (!closing and bits.contains(.peer_ack)) return .producer_revocation;
            return null;
        }
        const reject_reason = if (reason) |code| (code >= 2 and code <= 6) or code == 8 or code == 9 else false;
        const commanded_tx_stop = closing and reason == 17 and
            (!peer_phase or purpose == .peer_timeout);
        const expected_reason = reason == null or commanded_tx_stop or (closing and reason == 1) or reason == 16 or reject_reason;
        if (!expected_reason) return .producer_revocation;
        if (bits.contains(.peer_ack) and !reject_reason) if (self.air.peer) |candidate| {
            if (mac.peer_match(tx.header, candidate.bytes, candidate.crc and candidate.channel == tx.config.channel)) |ack| {
                const can_resume = (!closing and !sealing) or purpose == .peer_timeout;
                const opens_window = can_resume and !faulting and !self.settings.idle and !(enhanced and tx.request.receive_after) and ack.pending and !ack.security and tx.header.request == .known;
                const channel = tx.config.channel;
                self.emit(.fence);
                self.tx_result(.acked, candidate.view(tx.stamp));
                if (opens_window) {
                    self.window = .{ .channel = channel, .until = self.now +% 100_000 };
                    self.compare_generation[0] +%= 1;
                    self.evidence.bits.remove(.deadline);
                    self.emit(.{ .window = self.window.?.until });
                }
                return null;
            }
        };
        if (!closing) {
            if (reason == 16 or (!peer_active and !reject_reason and bits.contains(.peer_ack))) {
                if (!faulting) self.no_ack(!sealing);
            } else {
                if (reject_reason or bits.contains(.peer_ack)) tx.stamp = null;
                if (self.deadline == null and !faulting) {
                    const wait = tx.config.ack_wait_us;
                    self.bound(self.now +% (wait + 320));
                }
            }
        }
        return null;
    }

    /// esp-ieee802154.md, "Energy scans in pieces": what a scan has left for a
    /// detection that starts now, after its ramp.
    fn scan_rest(self: *const Model) i64 {
        return @as(i64, @bitCast(self.measure.?.end -% self.now)) - 146;
    }

    /// A piece of a scan ended with ED_DONE. Without a good clock sample only
    /// a piece that started as the last one ends the scan.
    fn end_piece(self: *Model, clock_good: bool) void {
        const measure = &self.measure.?;
        const level = self.air.peak.?;
        if (measure.kind == .scan) {
            measure.peak = if (measure.peak) |peak| @max(peak, level) else level;
            if (measure.detection == .follows and !(clock_good and self.scan_rest() < 128)) {
                measure.detection = .none;
                self.deadline = null;
                return;
            }
            return self.measure_result(measure.peak);
        }
        self.measure_result(level);
    }

    /// The next piece of a live scan, or its terminal when none fits.
    fn continue_scan(self: *Model) void {
        if (self.measure.?.detection != .none or self.failure == .clock_stalled) return;
        const rest = self.scan_rest();
        if (rest < 128) {
            self.measure_result(self.measure.?.peak);
            self.wake = true;
        } else self.start_piece(rest);
    }

    fn start_piece(self: *Model, rest: i64) void {
        const last = rest <= 95 * 16;
        self.measure.?.detection = if (last) .last else .follows;
        self.start_detection(if (last) @intCast(@divFloor(rest, 16) * 16) else 63 * 16);
    }

    fn start_detection(self: *Model, duration: u32) void {
        self.clear_retired();
        self.armed = .M;
        self.arm +%= 1;
        self.route(bits_of(&.{ .ed_end, .rx_abort }));
        self.bound(self.now +% (146 + duration + 320));
        self.emit(.{ .arm_measurement = .{
            .channel = self.measure.?.channel,
            .duration = duration,
            .threshold = self.measure.?.threshold,
            .cca = self.measure.?.kind == .cca,
        } });
        self.reach(.arm);
        if (self.failure) |reason| self.record_fault(reason);
    }

    fn measure_result(self: *Model, peak: ?i8) void {
        const measure = self.measure.?;
        const event: Radio.Event = switch (measure.kind) {
            .scan => if (peak) |sample| .{ .energy_scan_done = sample } else .{ .energy_scan_failed = error.Aborted },
            .cca => .{ .cca_done = if (peak != null) self.air.clear else error.Aborted },
            .tx => unreachable,
        };
        self.append(.{ .event = event, .token = measure.kind });
        self.measure = null;
        self.armed = .I;
        self.deadline = null;
    }

    fn completions(self: *Model, evidence: Evidence, peer_active: bool, closing: bool, faulting: bool, sealing: bool, purpose: ?Close) ?Radio.FaultReason {
        if ((self.armed == .R or self.armed == .B or self.armed == .A) and self.reception != null)
            return self.receive_evidence(evidence, closing, faulting);
        if (self.armed == .C or self.armed == .T or self.armed == .W)
            return self.sender_evidence(evidence, peer_active, closing, faulting, sealing, purpose);
        if (self.armed == .M) {
            const between = self.measure.?.detection == .none;
            if (evidence.bits.contains(.rx_abort)) switch (evidence.rx_reason) {
                24, 26 => {
                    if (!between) self.measure_result(null);
                    return null;
                },
                25 => if (!closing and !between) return .producer_revocation,
                else => return .producer_revocation,
            };
            if (between) return null;
            if (evidence.bits.contains(.ed_end) and self.air.peak != null) {
                self.end_piece(self.failure != .clock_stalled);
            } else if (closing or evidence.bits.contains(.rx_abort)) self.measure_result(null);
        }
        return null;
    }

    fn acknowledge(self: *Model, consumed: Bits) void {
        // W1C for the shared RX SFD register applies to both semantic roles.
        var acknowledged = consumed;
        if (consumed.contains(.rx_sfd) or consumed.contains(.peer_sfd)) {
            acknowledged.insert(.rx_sfd);
            acknowledged.insert(.peer_sfd);
        }
        self.evidence.bits = self.evidence.bits.differenceWith(acknowledged);
        self.evidence.stale = self.evidence.stale.differenceWith(acknowledged);
        if (acknowledged.contains(.rx_end)) self.air.rx = null;
    }

    const Process = struct {
        quiescent: bool,
        peer_active: bool,
        receiving: bool,
    };

    fn sample_process(self: *Model) Process {
        const process: Process = .{
            .quiescent = self.quiescent,
            .peer_active = self.peer_active,
            .receiving = self.air.receiving,
        };
        self.reach(.before_events);
        self.end_date = if (self.sampled_at) |last| last -% 8 else self.now -% 64;
        self.sampled_at = self.now;
        return process;
    }

    /// The time once the script has reached `last`, which can still be ahead.
    fn time_at(self: *const Model, last: Point) u64 {
        var now = self.now;
        for (self.script[self.cursor..]) |input| {
            if (input.at != .after_read and input.at != last) break;
            if (input.stimulus == .time) now = input.stimulus.time;
        }
        return now;
    }

    /// Proposal 17, "Admission" and "Outcomes". The step answers before the
    /// settlement clears or decides anything.
    fn answer(self: *Model, sampled: Evidence, process: Process, faulting: bool) AckStep {
        if (!enhanced or faulting or self.failure != null or (self.armed != .R and self.armed != .B)) return .{};
        const rx = if (self.reception) |*rx| rx else return .{};
        const bits = sampled.bits;
        const frame = self.air.rx orelse return .{};
        if (!bits.contains(.rx_end) or bits.contains(.our_ack) or (rx.stamp != null and bits.contains(.rx_sfd))) return .{};
        if (bits.contains(.rx_abort) and (sampled.rx_reason != 9 or process.receiving)) return .{};
        if (rx.settings.promiscuous) return .{};
        const reception = mac.receive(&rx.settings, frame.rx_dma_bytes orelse frame.bytes, frame.crc and frame.channel == rx.channel);
        if (reception.ack == null and !reception.withhold) return .{};
        if (reception.ack) |ack| if (ack.autonomous) {
            if (self.time_at(.after_read) -% self.end_date > 128) return .{};
            self.emit(.{ .pending = ack.pending });
            return .{ .pending_written = true };
        };
        if (self.own_ack_dma_live) return .{};
        if (reception.withhold or self.cuts_ack()) return .{ .outcome = .unanswered };
        self.emit(.dma_own_ack);
        const dma_prefix = self.obligation_count;
        var cleared = sampled.bits.unionWith(sampled.stale);
        for ([_]Latch{ .deadline, .watchdog, .wake }) |timer| cleared.remove(timer);
        self.emit(.{ .clear = cleared });
        self.emit(.fence);
        const late = self.time_at(.ack_dma) -% self.end_date > 128;
        if (!late) self.emit(.{ .enhanced_ack = reception.ack.? });
        return .{ .outcome = if (late) .withheld else .notified, .handed_over = true, .dma_prefix = dma_prefix };
    }

    /// Table 3, RX_DONE v2 in Q: the longest ACK would reach the far stage.
    fn cuts_ack(self: *const Model) bool {
        return self.launching or
            if (self.queued) |queued| !before(self.now +% (192 + 4256), far_stage(queued.tick)) else false;
    }

    fn service(self: *Model, process: Process, closing: bool, faulting: bool, sealing: bool, purpose: ?Close) void {
        var sampled = self.evidence;
        const preserve_deadline = closing and !faulting and
            (self.window != null or (self.sender != null and self.sender.?.slot != null));
        if (preserve_deadline) sampled.bits.remove(.deadline);
        const guard = !closing and purpose == .quiet;
        const slot_generation = self.compare_generation[0];
        const obligation_before = self.obligation_count;
        defer if (!closing and process.quiescent and !self.dispatch_fault) {
            self.tx_dma_live = false;
            self.own_ack_dma_live = false;
            for (self.obligations[obligation_before..self.obligation_count]) |action| switch (action) {
                .dma_tx => self.tx_dma_live = true,
                .dma_own_ack => if (!enhanced) {
                    self.own_ack_dma_live = true;
                },
                .enhanced_ack => self.own_ack_dma_live = true,
                else => {},
            };
        };
        const phase_before = self.armed;
        const producer = self.stop_producer();
        self.terminal_busy = !closing and !process.quiescent;
        self.closing_snapshot = closing;
        const keep_deadline = preserve_deadline and self.evidence.bits.contains(.deadline);
        self.evidence = if (keep_deadline) .{ .bits = bits_of(&.{.deadline}), .compare = sampled.compare } else .{};
        if (sampled.bits.contains(.wake)) {
            self.wake = self.wake or self.pending;
            self.wake_serviced = true;
            self.pending = false;
        }
        const when = self.deadline;
        const generation = self.compare_generation[1];
        const watchdog_due = if (when) |deadline| self.due(deadline, sampled, .terminal) else false;
        // TIMER0 is judged with the sample too, before the clear takes time.
        const listening_over = if (self.window) |window| self.due(window.until, sampled, .continuation) else false;
        const slot_due = if (self.sender) |tx| if (tx.slot) |slot| self.due(slot, sampled, .continuation) else false else false;
        const keep_arm = !closing and frame_reject_only(sampled);
        const receiving = if (guard) process.receiving and !keep_arm else self.air.receiving;
        const had_rx = receiving or self.armed == .A or
            (!keep_arm and (sampled.bits.contains(.rx_sfd) or sampled.bits.contains(.rx_end)));
        const sample_prefix = self.obligation_count;
        self.ack_step = if (closing) .{} else self.answer(sampled, process, faulting);
        const clearing = self.obligation_count;
        self.emit(.{ .clear = .{} });
        const successor = sampled.bits.contains(.rx_sfd) or sampled.bits.contains(.rx_end);
        const loss = sampled.bits.contains(.rx_abort) and (sampled.rx_reason == 16 or sampled.rx_reason == 18);
        const completion = sampled.bits.contains(.our_ack);
        const ack_stop = sampled.bits.contains(.rx_abort) and sampled.rx_reason == 17;
        const rx_rejected = sampled.bits.contains(.rx_abort) and sampled.rx_reason >= 2 and sampled.rx_reason <= 9;
        const live_reject = !closing and sampled.bits.contains(.rx_abort) and sampled.rx_reason >= 1 and sampled.rx_reason <= 9;
        const unsaved_successor = if (self.reception) |rx|
            !keep_arm and (phase_before == .R or phase_before == .B) and rx.stamp != null and sampled.bits.contains(.rx_sfd) and
                (if (live_reject) sampled.bits.contains(.rx_end) or completion else sampled.bits.contains(.rx_end) and
                    (completion or loss or ack_stop or (enhanced and sampled.bits.contains(.rx_abort) and sampled.rx_reason == 19) or (self.terminal_busy and !rx_rejected and !rx.settings.promiscuous)))
        else
            false;
        const reason: ?Radio.FaultReason = if (closing and self.retirement == .own_ack and successor)
            .radio_timeout
        else if (unsaved_successor)
            .radio_timeout
        else if (phase_before == .A and successor) blk: {
            const ack = self.reception.?.air_ack;
            const disposition: AirAck.Disposition = if (completion and !loss and
                !sampled.bits.contains(.rx_end) and ack != null and self.acks[ack.?].air_done)
                .verified
            else
                .ambiguous;
            self.publish_rx(disposition);
            break :blk .radio_timeout;
        } else if (closing and self.retirement != null and self.invalid_retired_reason(self.retirement.?, sampled))
            .producer_revocation
        else
            self.completions(sampled, process.peer_active, closing, faulting or self.failure != null, sealing, purpose);
        if (closing and reason == null and self.sender != null) {
            if (self.armed == .W and !self.retry_after_retirement) {
                const retry = purpose == .peer_timeout and !faulting and self.failure == null;
                self.terminal_busy = retry;
                self.no_ack(retry);
            } else if (!faulting and self.failure == null and
                (self.reception == null or self.reception.?.saved == null))
            {
                if (self.exhausted)
                    self.tx_result(.channel_access_failure, null)
                else if (purpose == .cancel)
                    self.tx_result(.aborted, null);
            }
        }
        self.closing_snapshot = false;
        if (self.terminal_busy and self.retirement == null) {
            self.retirement = switch (phase_before) {
                .R, .B => if (self.reception == null) producer else null,
                .C => if (self.armed == .B) producer else null,
                .M => if (self.measure == null or self.measure.?.detection == .none) producer else null,
                else => null,
            };
        }
        self.terminal_busy = false;
        var consumed = sampled.bits.unionWith(sampled.stale);
        const sampled_at = self.now;
        self.reach_prefix(if (closing) .after_snapshot else .after_read, sample_prefix);
        if (self.ack_step.handed_over) {
            // A latch that lands after this is not one of the sample's.
            self.reach_prefix(.ack_dma, self.ack_step.dma_prefix);
            const handed = self.obligations[self.ack_step.dma_prefix].clear;
            self.acknowledge(handed);
            consumed = consumed.differenceWith(handed);
        }
        self.reach_prefix(.clear, clearing);
        self.acknowledge(consumed);
        self.obligations[clearing] = .{ .clear = consumed };
        self.reach_prefix(.after_clear, clearing + 1);
        if (reason orelse (if (faulting) @as(?Radio.FaultReason, .radio_timeout) else self.failure)) |failure| {
            self.record_fault(failure);
            return;
        }
        if (closing) return;
        if (watchdog_due and self.deadline != null and generation == self.compare_generation[1]) {
            if (self.software_peer_timeout and self.armed == .W) {
                _ = self.close(if (sealing) .cancel else .peer_timeout);
                return;
            }
            self.record_fault(.radio_timeout);
            return;
        }
        var response_close = false;
        if (self.window != null) {
            if (listening_over) {
                self.retire_window(true);
                if (self.reception != null and !had_rx and self.armed == .R and
                    self.reception.?.origin == .response and !sealing)
                {
                    response_close = true;
                    _ = self.close(.quiet);
                }
            }
        }
        // A guard settles the slot against its own sample, before the clear.
        const settled_at = self.now;
        if (guard) self.now = sampled_at;
        if (self.sender) |tx| if (tx.slot != null) {
            if ((!sealing or guard) and self.compare_generation[0] == slot_generation and slot_due) {
                self.sender.?.slot = null;
                if (guard) {
                    if (had_rx) {
                        self.charge_busy(true);
                    } else {
                        self.sender.?.slot = self.now +% 1;
                        self.compare_generation[0] +%= 1;
                        self.evidence.bits.remove(.deadline);
                        self.emit(.{ .slot = self.sender.?.slot.? });
                    }
                } else if (had_rx or self.armed == .A or self.air.receiving or
                    (self.reception != null and !self.close(.quiet)))
                {
                    if (self.sender != null) self.charge_busy(true);
                } else self.start_tx();
            }
        };
        if (guard) self.now = settled_at;
        if (sealing) return;
        if (!response_close and (self.armed == .R or self.armed == .B)) {
            if (self.reception) |rx| {
                const expired_response = rx.origin == .response and self.window == null;
                if (rx.stamp == null and (keep_arm or !self.air.receiving) and
                    (rx.generation != self.generation or expired_response or self.exhausted))
                    _ = self.close(.quiet);
            }
        }
    }

    fn record_fault(self: *Model, reason: Radio.FaultReason) void {
        if (enhanced) {
            self.skew_end = false;
            self.disarm_launch();
        }
        self.dispatch_fault = true;
        self.terminal_busy = false;
        self.closing_snapshot = false;
        self.retirement = null;
        self.retiring_rx_unowed_ack = false;
        self.retiring_rx_rejected = false;
        self.retry_after_retirement = false;
        if (!self.sticky.pending) self.sticky = .{ .pending = true, .reason = reason };
        self.sticky.count +|= 1;
        if (enhanced) {
            if (self.receive_after()) |flag| flag.* = false;
            // Q ends `failed`, no counter taken; both windows end (table 3).
            self.finish_queued(.failed);
            self.cancel_windows();
        }
        if (self.reception) |rx| {
            const held = rx.saved != null;
            if (held) self.publish_rx(.lost) else if (self.air.receiving or rx.stamp != null) {
                self.append(.{ .event = .{ .rx_error = .aborted } });
            }
            if (!held) self.leases[rx.lease] = if (self.reset_verified) .free else .quarantined;
            self.reception = null;
        }
        if (self.sender) |tx| {
            const uncertain = if (self.reset_verified) null else tx.peer;
            self.tx_result(if (self.armed == .W) .no_ack else .failed, null);
            if (uncertain) |slot| self.leases[slot] = .quarantined;
        }
        const retired_lease: Lease = if (self.reset_verified) .free else .quarantined;
        if (self.data_after_clear) |slot| self.leases[slot] = retired_lease;
        if (self.peer_after_clear) |slot| self.leases[slot] = retired_lease;
        self.data_after_clear = null;
        self.peer_after_clear = null;
        if (self.measure != null) self.measure_result(null);
        self.emit(.isolate);
        self.emit(.reset);
        self.stop_air_ack();
        self.enabled = false;
        self.isolated = true;
        self.pending = false;
        self.quarantined = !self.reset_verified;
        if (!self.reset_verified) self.sticky.count +|= 1;
        self.window = null;
        self.request = null;
        self.idle_started = false;
        self.deadline = null;
        self.failure = null;
        self.wake = true;
        for (self.results[self.len - self.added .. self.len]) |*result| switch (result.event) {
            .rx => |*rx| rx.timestamp_us = null,
            .tx_started => |*start| start.timestamp_us = null,
            .tx_done => |*done| {
                done.timestamp_us = null;
                if (done.ack) |*ack| ack.timestamp_us = null;
            },
            else => {},
        };
    }

    /// Only a close's snapshot after its STOP asks; that STOP explains its
    /// own abort whether or not its wait saw the MAC retire.
    fn invalid_retired_reason(self: *const Model, stop: Stop, evidence: Evidence) bool {
        if (stop == .cca_tx and self.sender != null and self.sender.?.cca_outcome != null) return false;
        return switch (stop) {
            .rx => evidence.bits.contains(.rx_abort) and !(evidence.rx_reason >= 1 and evidence.rx_reason <= 9) and
                !(!evidence.bits.contains(.rx_sfd) and
                    if (evidence.bits.contains(.rx_end))
                        evidence.rx_reason == 17 and self.retiring_rx_rejected and !evidence.bits.contains(.our_ack)
                    else
                        self.retiring_rx_unowed_ack and evidence.rx_reason >= 16 and evidence.rx_reason <= 18),
            .own_ack => evidence.bits.contains(.rx_abort) and !(evidence.rx_reason == 1 or
                (evidence.rx_reason >= 16 and evidence.rx_reason <= 18)),
            .cca_tx, .tx => evidence.bits.contains(.rx_abort) or (evidence.bits.contains(.tx_abort) and
                (evidence.tx_reason != 17 and !(enhanced and evidence.tx_reason == 19) and ((evidence.tx_reason != 24 and evidence.tx_reason != 25) or
                    stop == .tx or self.cca_conflicts(evidence.bits)))),
            .peer => evidence.bits.contains(.rx_abort) or (evidence.bits.contains(.tx_abort) and
                !((evidence.tx_reason >= 1 and evidence.tx_reason <= 6) or evidence.tx_reason == 8 or
                    evidence.tx_reason == 9 or evidence.tx_reason == 16)),
            .scan, .cca => evidence.bits.contains(.rx_abort) and !(evidence.rx_reason >= 24 and evidence.rx_reason <= 26),
        };
    }

    fn stop_producer(self: *const Model) ?Stop {
        return switch (self.armed) {
            .R, .B => if (self.reception != null) .rx else null,
            .A => .own_ack,
            .C => .cca_tx,
            .T => .tx,
            .W => .peer,
            .M => if (self.measure.?.detection == .none) null else if (self.measure.?.kind == .scan) .scan else .cca,
            .D, .I => null,
        };
    }

    fn close(self: *Model, purpose: Close) bool {
        const quiet = purpose == .quiet;
        if (enhanced) self.disarm_launch();
        var producer = self.retirement orelse self.stop_producer() orelse return true;
        var guard_busy = false;
        var stop_at = self.now +% 10_000;
        if (self.retirement == null and self.reception != null and self.armed != .A) {
            self.reach(.guard);
            const process = self.sample_process();
            const exchange = self.evidence.bits.contains(.rx_end) or self.evidence.bits.contains(.our_ack) or
                (quiet and (process.receiving or self.evidence.bits.contains(.rx_sfd)));
            if (exchange or self.failure != null or self.evidence.bits.contains(.rx_abort)) {
                const keep_arm = frame_reject_only(self.evidence);
                self.service(process, false, false, true, purpose);
                if (self.dispatch_fault) return false;
                guard_busy = quiet and exchange and !keep_arm;
                if (self.retirement) |retiring| {
                    producer = retiring;
                } else {
                    if (guard_busy) return false;
                    if (self.reception == null) return true;
                }
            } else if (self.window) |window| {
                if (self.due(window.until, self.evidence, .continuation)) self.retire_window(true);
            }
        }
        if (quiet and self.armed == .A) return false;
        if (self.armed == .A) {
            self.reach(.status);
            const bits = self.evidence.bits;
            if (ack_wait_expires(self.script[self.cursor..], bits.contains(.our_ack) or bits.contains(.rx_abort) or bits.contains(.watchdog)) and
                self.now -% self.deadline.? >= 1 << 63) self.now = self.deadline.?;
            self.reach(.snapshot);
            self.service(self.sample_process(), false, false, true, null);
            if (self.dispatch_fault) return false;
            if (self.armed == .A) {
                self.record_fault(.radio_timeout);
                return false;
            }
            producer = self.retirement orelse return true;
            stop_at = self.now +% 10_000;
        }
        if (self.due(stop_at, .{}, .terminal)) {
            self.record_fault(.radio_timeout);
            return false;
        }
        self.compare_generation[1] +%= 1;
        self.evidence.bits.remove(.watchdog);
        self.emit(.{ .stop_deadline = stop_at });
        self.emit(.{ .stop = producer });
        self.reach(.stop);
        // Table 5 reserves 64 µs of the 192 µs total before the service sample.
        const command_late = producer == .own_ack and if (self.ack_service_at) |sample| self.now -% sample >= 192 - 64 else false;
        self.reach(.status);
        const verified = self.stop_verified;
        self.emit(.{ .waited = verified });
        if (verified) {
            self.stop_air_ack();
            self.air.rx_binding = null;
        }
        self.reach(.snapshot);
        const process = self.sample_process();
        self.emit(.snapshot);
        self.service(process, true, !verified or command_late, true, purpose);
        if (self.dispatch_fault) return false;
        self.retirement = null;
        self.retiring_rx_unowed_ack = false;
        self.retiring_rx_rejected = false;
        var cut = false;
        if (self.reception != null) {
            if (self.reception.?.saved != null) {
                self.record_fault(.producer_revocation);
                return false;
            }
            cut = self.launching and self.owned();
            self.release_rx(true);
        }
        self.clear_retired();
        // The launch stage reports the frame it cuts (table 3, far stage).
        if (cut) self.append(.{ .event = .{ .rx_error = .aborted } });
        self.deadline = null;
        return !guard_busy;
    }

    fn observes(call: Call) bool {
        return switch (call) {
            .init, .view, .capabilities, .now_us, .state, .sensitivity, .get_promiscuous, .get_power, .get_threshold, .fault_pending, .bad_fcs => true,
            // Enhanced images serve `receive_at` as a dispatch.
            .receive_at => !enhanced,
            else => false,
        };
    }

    /// portable.zig:submit_tx refuses a TX in its first masked section,
    /// before staging the frame or dispatching, so nothing is serviced.
    fn submission_refusal(self: *const Model, call: Call) ?Radio.Error {
        if (call != .tx) return null;
        if (self.phase() == .D) return error.InvalidState;
        if (self.tx_dma_live or self.tokens.get(.tx) != null) return error.Busy;
        return null;
    }

    fn preflight(self: *const Model, call: Call, reply: *Reply) bool {
        if (call == .deinit and self.backlog()) {
            reply.* = .{ .failure = error.Busy };
            return true;
        }
        return false;
    }

    fn invoke(self: *Model, call: Call) Reply {
        if (self.dispatch_fault) switch (call) {
            .enable, .disable, .deinit => return .{ .failure = error.HardwareFault },
            .sleep, .receive, .tx, .scan, .cca, .rssi => return .{ .failure = error.Aborted },
            .receive_at => if (enhanced) return .{ .failure = error.Aborted },
            .setting => |setting| return if (setting.typed()) .{ .failure = error.Aborted } else .ok,
            else => {},
        };
        return self.evaluate(call) catch |err| .{ .failure = err };
    }

    fn evaluate(self: *Model, call: Call) Radio.Error!Reply {
        switch (call) {
            .init => |available| {
                if (self.installed or !available) return error.Busy;
                // Keep the script cursor, clock and air observations outside
                // the handle being replaced.
                const fresh = Model{
                    .installed = true,
                    .script = self.script,
                    .cursor = self.cursor,
                    .checkpoints = self.checkpoints,
                    .checkpoint_count = self.checkpoint_count,
                    .now = self.now,
                    .acks = self.acks,
                    .ack_count = self.ack_count,
                    .stop_verified = self.stop_verified,
                    .reset_verified = self.reset_verified,
                    .quiescent = self.quiescent,
                    .entropy = self.entropy,
                };
                self.* = fresh;
            },
            .deinit, .disable, .sleep => {
                if (!self.installed or !self.enabled) {
                    if (call == .sleep) return error.InvalidState;
                    if (call == .deinit and self.quarantined) return error.HardwareFault;
                    if (call == .deinit) self.installed = false;
                    return .ok;
                }
                if (!self.close(.cancel))
                    return if (call == .sleep) error.Aborted else error.HardwareFault;
                if (self.sender != null) self.tx_result(if (self.armed == .W) .no_ack else .aborted, null);
                if (self.measure != null) self.measure_result(null);
                if (enhanced) {
                    // Close ends Q `aborted`; Sleep keeps a window whose start
                    // is not reached, Disable and Deinit cancel both (table 4).
                    self.finish_queued(.aborted);
                    if (call == .sleep) self.sleep_windows() else self.cancel_windows();
                }
                self.window = null;
                self.request = null;
                self.idle_started = false;
                self.armed = .I;
                if (call != .sleep) {
                    self.emit(.isolate);
                    self.enabled = false;
                    self.isolated = true;
                    self.pending = false;
                } else if (self.desired_window() != null) {
                    // The continuation opens a due window that Sleep keeps.
                    self.continue_rx();
                    if (self.dispatch_fault) return error.Aborted;
                }
                if (call == .deinit) {
                    if (self.backlog()) return error.Busy;
                    self.installed = false;
                }
            },
            .view => return .{ .value = self.installed },
            .enable => |available| {
                if (!self.installed) return error.InvalidState;
                if (self.enabled) return .ok;
                if (self.quarantined) return error.HardwareFault;
                if (!available) return error.Busy;
                self.emit(.acquire);
                self.armed = .I;
                self.isolated = false;
                self.enabled = true;
            },
            .receive => |channel| try self.receive_request(channel),
            .receive_at => |request| {
                if (!enhanced) return error.Unsupported;
                if (!self.installed or !self.enabled) return error.InvalidState;
                try self.receive_window(request);
            },
            .bad_fcs => return error.Unsupported,
            .tx => |request| {
                if (enhanced) if (request.tx_at_us) |at| return self.admit_timed(request, at);
                try self.check_admission(.tx);
                if (request.tx_at_us != null) return error.Unsupported;
                if (!valid_channel(request.channel) or request.max_frame_retries > 7 or
                    (request.csma_ca and request.max_csma_backoffs > 5)) return error.InvalidArgument;
                const header = mac.decode(request.bytes) orelse return error.InvalidFrame;
                if (header.ack and !header.can_ack()) return error.InvalidFrame;
                if (header.kind == 2 and header.version < 2 and
                    (request.bytes.len != 3 or request.bytes[0] & 0xef != 2 or request.bytes[1] != 0)) return error.InvalidFrame;
                try self.admit(.tx, 2 + request.max_frame_retries);
                self.idle_started = self.settings.idle;
                self.retire_window(false);
                self.sender = .{
                    .request = request,
                    .header = header,
                    .config = .{
                        .chained = request.csma_ca,
                        .channel = request.channel,
                        .power = request.tx_power orelse self.settings.power_for(request.channel),
                        .threshold = self.settings.threshold,
                        .cca_mode = .energy,
                        .ack_wait_us = if (!header.ack) 0 else if (header.version == 2) 4512 else 864,
                    },
                };
                self.random = if (self.entropy == 0) 1 else self.entropy;
                if (request.csma_ca and request.max_csma_backoffs != 0) {
                    self.choose_slot();
                    self.continue_rx();
                } else self.start_tx();
            },
            .scan => |scan| {
                try self.check_admission(.scan);
                if (!valid_channel(scan.channel) or scan.duration == 0 or scan.duration > max_scan_us) return error.InvalidArgument;
                try self.start_measure(.scan, scan.channel, scan.duration);
            },
            .cca => {
                try self.check_admission(.cca);
                try self.start_measure(.cca, null, 128);
            },
            .rssi => {
                if (self.armed == .A and self.enabled) return error.Busy;
                if (!self.enabled or self.reception == null) return error.InvalidState;
                return .{ .sample = self.rssi orelse return error.InvalidState };
            },
            .capabilities => return .{ .capabilities = available_capabilities },
            .now_us => return .{ .time = if (self.installed) self.now else 0 },
            .state => return .{ .state = self.backbone() },
            .sensitivity => return .{ .sample = if (enhanced and @import("portable-host-options").is_h2) -102 else -104 },
            .get_promiscuous => return .{ .value = self.installed and self.settings.promiscuous },
            .get_power => return .{ .sample = if (self.installed) self.settings.power_for(self.channel_in_use()) else 0 },
            .get_threshold => return .{ .sample = if (self.installed) self.settings.threshold else -75 },
            .fault_pending => return .{ .fault = self.sticky },
            .poll => |mode| return .{ .event = self.poll(mode) },
            .notify => if (self.installed and self.backlog()) {
                self.wake = true;
            },
            .setting => |setting| try self.update(setting),
        }
        return .ok;
    }

    fn valid_channel(channel: u8) bool {
        return channel >= 11 and channel <= 26;
    }

    fn receive_request(self: *Model, channel: u8) Radio.Error!void {
        if (!self.enabled) return error.InvalidState;
        if (self.sender != null or self.measure != null or self.queued != null) return error.Busy;
        if (!valid_channel(channel)) return error.InvalidArgument;
        const request = Request{ .channel = channel, .id = self.request_serial +% 1 };
        if (self.window) |*window| {
            if (window.channel == channel or (self.request != null and self.request.?.channel == channel and !self.busy())) {
                window.deferred = request;
                self.request_serial = request.id;
                return;
            }
        }
        const same_arm = if (self.reception) |rx| rx.channel == channel and
            (rx.origin == .ordinary or (rx.origin == .response and self.window == null)) else false;
        if (self.armed == .A and !(same_arm and self.reception.?.origin == .response)) return error.Busy;
        if (!same_arm and self.reception != null and !self.close(.quiet)) {
            if (self.dispatch_fault) return error.Aborted;
            self.continue_rx();
            return error.Busy;
        }
        if (!same_arm) self.retire_window(false);
        self.request = request;
        self.request_serial = request.id;
        self.channel = channel;
        self.idle_started = true;
        self.continue_rx();
        if (self.dispatch_fault) return error.Aborted;
    }

    fn check_admission(self: *const Model, operation: Operation) Radio.Error!void {
        if (!self.enabled) return error.InvalidState;
        if (self.busy() or self.tokens.get(operation) != null or self.queued != null) return error.Busy;
    }

    fn admit(self: *Model, operation: Operation, credits_needed: u8) Radio.Error!void {
        if (self.credits() - @intFromBool(self.reception != null) + credits_needed > 16) return error.Busy;
        if (self.reception != null and !self.close(.quiet)) {
            if (self.dispatch_fault) return error.Aborted;
            self.continue_rx();
            return error.Busy;
        }
        if (self.credits() + credits_needed > 16) {
            self.continue_rx();
            return error.Busy;
        }
        self.tokens.set(operation, credits_needed);
        self.emit(.{ .reserve_operation = .{ .kind = operation, .credits = credits_needed } });
        self.reach(.reserve);
    }

    fn start_measure(self: *Model, kind: Operation, explicit_channel: ?u8, duration: u32) Radio.Error!void {
        const previous = self.backbone();
        try self.admit(kind, 1);
        const channel = explicit_channel orelse if (self.window) |window| window.channel else self.channel;
        self.retire_window(false);
        const whole = ((duration + 15) / 16) * 16;
        self.measure = .{
            .kind = kind,
            .previous = previous,
            .channel = channel,
            .threshold = self.settings.threshold,
            .end = self.now +% 146 +% whole,
        };
        self.start_piece(whole);
    }

    fn update(self: *Model, setting: Setting) Radio.Error!void {
        if (!self.installed) {
            if (setting.typed()) return error.InvalidState;
            return;
        }
        var staged = self.settings;
        switch (setting) {
            .pan => |value| staged.pan = value,
            .short => |value| staged.short = value,
            .extended => |value| staged.extended = value,
            .coordinator => |value| staged.coordinator = value,
            .accept_unaddressed => |value| staged.accept_unaddressed = value,
            .promiscuous => |value| staged.promiscuous = value,
            .idle => |value| {
                if (!value and !staged.idle) return;
                if (value and staged.idle and self.idle_started) return;
                staged.idle = value;
            },
            .power => |value| staged.power = value,
            .threshold => |value| staged.threshold = value,
            .match_enabled => |value| staged.match_enabled = value,
            .add, .remove => |address| {
                const kind: Radio.AddressKind = address;
                const group = if (kind == .short) staged.entries[0..16] else staged.entries[16..32];
                var free: ?*?Radio.Address = null;
                for (group) |*entry| {
                    if (entry.*) |existing| {
                        if (std.meta.eql(address, existing)) {
                            if (setting == .remove) entry.* = null;
                            break;
                        }
                    } else if (free == null) free = entry;
                } else {
                    if (setting == .remove) return error.NotFound;
                    (free orelse return error.NoSpace).* = address;
                }
            },
            .clear => |kind| @memset(if (kind == .short) staged.entries[0..16] else staged.entries[16..32], null),
        }
        if (self.reception != null and !self.air.receiving and self.armed != .A) _ = self.close(.quiet);
        if (self.dispatch_fault) {
            if (setting.typed()) return error.Aborted;
            return;
        }
        const previous = self.settings;
        // A TX that the handoff ended may have turned the policy on.
        if (setting != .idle) staged.idle = previous.idle;
        self.settings = staged;
        if (setting == .idle) {
            if (!setting.idle) {
                self.request = null;
                if (self.window) |*window| window.deferred = null;
            } else self.idle_started = self.enabled;
        }
        self.generation +%= 1;
        self.continue_rx();
        if (self.dispatch_fault) {
            const idle = self.settings.idle;
            self.settings = previous;
            if (setting != .idle) self.settings.idle = idle;
            self.generation -%= 1;
            if (setting.typed()) return error.Aborted;
        } else self.emit(.publish_settings);
    }

    fn poll(self: *Model, mode: Radio.PollMode) ?Radio.Event {
        if (self.borrowed) |slot| self.leases[slot] = .free;
        self.borrowed = null;
        defer if (self.backlog()) {
            self.wake = true;
        };
        if (mode != .drain and (!self.enabled or self.sticky.pending)) return null;
        if (self.sticky.pending) {
            const result = Radio.Event{ .fault = .{ .reason = self.sticky.reason.?, .count = self.sticky.count } };
            self.sticky = .{};
            return result;
        }
        if (self.overrun == 0) {
            self.overrun = null;
            self.overruns = 0;
            return .{ .rx_error = .overrun };
        }
        if (self.len == 0) return null;
        if (self.enabled and self.reception == null and self.starved) {
            self.held_credit = true;
            self.continue_rx();
            self.held_credit = false;
            if (self.dispatch_fault) {
                if (mode != .drain) return null;
                const fault = self.sticky;
                self.sticky = .{};
                return .{ .fault = .{ .reason = fault.reason.?, .count = fault.count } };
            }
        }
        const result = self.results[0];
        self.len -= 1;
        std.mem.copyForwards(Result, self.results[0..self.len], self.results[1 .. self.len + 1]);
        if (result.token) |token| self.tokens.set(token, null);
        if (result.lease) |slot| {
            self.leases[slot] = .borrowed;
            self.borrowed = slot;
        }
        if (self.overrun) |*distance| distance.* -= 1;
        return result.event;
    }
};

fn bits_of(latches: []const Latch) Bits {
    var bits: Bits = .{};
    for (latches) |bit| bits.insert(bit);
    return bits;
}

fn visible(at: Point, latch: Latch) Injection {
    return .{ .at = at, .stimulus = .{ .visible = .{ .latch = latch } } };
}

fn enable(model: *Model) !void {
    try std.testing.expectEqual(Reply.ok, try model.dispatch(.{ .init = true }, &.{}));
    try std.testing.expectEqual(Reply.ok, try model.dispatch(.{ .enable = true }, &.{}));
}

test "reference RX binds request at arm and accounts for ACK and borrowed DMA" {
    const bytes = &.{ 0x63, 0x88, 7, 0x34, 0x12, 1, 0, 2, 0, 4 };
    var model: Model = .{};
    try enable(&model);
    _ = try model.dispatch(.{ .setting = .{ .idle = false } }, &.{});
    _ = try model.dispatch(.{ .setting = .{ .pan = 0x1234 } }, &.{});
    _ = try model.dispatch(.{ .setting = .{ .short = 1 } }, &.{});
    _ = try model.dispatch(.{ .receive = 11 }, &.{});
    const arm = model.arm;
    const old_request = model.request.?.id;
    _ = try model.dispatch(.{ .receive = 11 }, &.{});
    try std.testing.expectEqual(arm, model.arm);
    try std.testing.expectEqual(old_request, model.reception.?.request);
    _ = try model.dispatch(null, &.{
        .{ .at = .read, .stimulus = .{ .time = 500 } },
        .{ .at = .read, .stimulus = .{ .rx_end = .{ .bytes = bytes } } },
        visible(.read, .rx_end),
    });
    try std.testing.expectEqual(Lease.ack, model.leases[0]);
    try std.testing.expectEqual(@as(usize, 1), model.credits());
    try std.testing.expectEqual(@as(usize, 1), model.ack_count);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0, 7 }, model.acks[0].frame.bytes[0..3]);
    _ = try model.dispatch(null, &.{ .{ .at = .read, .stimulus = .own_ack }, visible(.read, .our_ack) });
    try std.testing.expectEqual(Lease.queued, model.leases[0]);
    try std.testing.expectEqual(@as(usize, 2), model.credits());
    const result = (try model.dispatch(.{ .poll = .drain }, &.{})).event.?.rx;
    try std.testing.expect(result.ack_sent and result.acked_with_frame_pending);
    try std.testing.expectEqual(@as(?u64, 116), result.timestamp_us);
    try std.testing.expectEqual(Lease.borrowed, model.leases[0]);
    try std.testing.expectEqual(model.request.?.id, model.reception.?.request);
    _ = try model.dispatch(.{ .poll = .drain }, &.{});
    try std.testing.expectEqual(Lease.free, model.leases[0]);
}

test "reference chained TX tolerates an absent SFD and reconstructs a started STOP abort" {
    var model: Model = .{};
    try enable(&model);
    const tx: Call = .{ .tx = .{ .bytes = &.{ 1, 8, 1, 0xff, 0xff, 1, 0 }, .channel = 11, .max_csma_backoffs = 0 } };
    try std.testing.expectEqual(Reply.ok, try model.dispatch(tx, &.{}));
    try std.testing.expectEqual(Phase.C, model.phase());
    _ = try model.dispatch(null, &.{.{ .at = .read, .stimulus = .{ .time = 1000 } }});
    try std.testing.expect(!model.sticky.pending);
    try std.testing.expectEqual(Reply.ok, try model.dispatch(.sleep, &.{
        .{ .at = .status, .stimulus = .tx_sfd },
    }));
    try std.testing.expectEqual(@as(usize, 2), model.ledger().len);
    try std.testing.expectEqual(@as(?u64, 680), model.ledger()[0].event.tx_started.timestamp_us);
    try std.testing.expectEqual(Radio.TxStatus.aborted, model.ledger()[1].event.tx_done.status);
    try std.testing.expectEqual(@as(?u8, 0), model.tokens.get(.tx));
}

test "reference failed STOP settles earned matching ACK ahead of isolation" {
    var model: Model = .{};
    try enable(&model);
    const tx: Call = .{ .tx = .{ .bytes = &.{ 0x21, 8, 7, 0xff, 0xff, 1, 0 }, .channel = 11, .csma_ca = false } };
    _ = try model.dispatch(tx, &.{});
    const reply = try model.dispatch(.disable, &.{
        .{ .at = .status, .stimulus = .{ .stop_verified = false } },
        .{ .at = .status, .stimulus = .{ .reset_verified = false } },
        .{ .at = .status, .stimulus = .tx_end },
        .{ .at = .status, .stimulus = .{ .peer_end = .{ .bytes = &.{ 2, 0, 7 } } } },
        .{ .at = .snapshot, .stimulus = .{ .stop_verified = true } },
        visible(.snapshot, .tx_end),
        visible(.snapshot, .peer_ack),
    });
    try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, reply);
    try std.testing.expect(model.quarantined);
    try std.testing.expectEqual(Radio.TxStatus.acked, model.ledger()[1].event.tx_done.status);
    try std.testing.expectEqual(@as(?u64, null), model.ledger()[0].event.tx_started.timestamp_us);
    try std.testing.expectEqual(Lease.queued, model.leases[17]);
    try std.testing.expectEqual(Radio.FaultReason.radio_timeout, (try model.dispatch(.{ .poll = .drain }, &.{})).event.?.fault.reason);
    _ = try model.dispatch(.{ .poll = .drain }, &.{});
    try std.testing.expectEqual(Lease.queued, model.leases[17]);
}

test "reference STOP ignores a completion that becomes visible after its snapshot" {
    var model: Model = .{};
    try enable(&model);
    _ = try model.dispatch(.{ .scan = .{ .channel = 11, .duration = 200 } }, &.{});
    _ = try model.dispatch(.sleep, &.{
        .{ .at = .status, .stimulus = .{ .measurement = .{ .peak = -20, .clear = false } } },
        visible(.after_snapshot, .ed_end),
    });
    try std.testing.expectEqual(error.Aborted, model.ledger()[0].event.energy_scan_failed);
    try std.testing.expect(!model.evidence.bits.contains(.ed_end));
}
