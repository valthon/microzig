//! Pure ESP portable MAC state machine. Inputs carry timestamped snapshots and
//! verified executor observations. DMA arrays live in the stationary state;
//! results carry descriptors and slices. The foreground fills TX staging before
//! dispatching a submission. This file has no register access.
const std = @import("std");
const Radio = if (@import("builtin").is_test)
    @import("drivers").base.IEEE802154_Radio
else
    @import("microzig").drivers.base.IEEE802154_Radio;
const Cutoff = @import("../coex_cutoff.zig").Cutoff;
const Queue = @import("portable_queue.zig").Queue;
const Observation = @import("portable_queue.zig").Observation;
const Operation = @import("portable_queue.zig").Operation;
const observe_probes = @import("portable_queue.zig").observe_probes;
const bench_diagnostics = @import("builtin").is_test or @hasDecl(@import("root"), "esp_ieee802154_coex_bench");
pub const wire = @import("wire/frame.zig");
const abort = @import("wire/abort.zig");
const timing = @import("portable_timing.zig");
const hw_events = @import("portable_events.zig");
const Csma = @import("wire/csma.zig").Csma;

pub const Phase = enum { D, I, R, B, A, C, T, W, M };
pub const Read = enum { service, decision, guard, ack, final, startup };
pub const Settlement = enum { live, drain, stopped, uncertain };
pub const crc_error = abort.crc_error;
pub const ParkSample = struct { us: u64, unit0: Cutoff };

const Progress = enum { none, response_expired, slot, peer_timeout };
const Handoff = enum { retired, busy, fault };
pub const Timer = enum { continuation, terminal };
const StandaloneClose = enum { quiet, retire, cancel, peer_timeout };
const ParkClose = enum { quiet, retire, cancel, peer_timeout, park };
pub const Close = if (parking_enabled) ParkClose else StandaloneClose;
const own_ack_watchdog_us = 192 + 4256 + 320;
const synchronous_stop_us = 10_000;
pub const park_settlement_us = own_ack_watchdog_us + synchronous_stop_us;
const ack_stop_budget_us = 192;
// The post-ACK timing table reserves four symbols for IRQ entry and sampling.
const ack_stop_irq_entry_budget_us = 64;
pub const Role = enum { response, slot, rx, own_ack, cca_tx, tx, peer, measure, stop, rx_hold };
/// RX break hold: after a live reason 7 break of a listening R or B arm,
/// TIMER1 role `rx_hold` delays the fresh RX_START by this much. Port
/// policy within the bounds of the design's hold timing budget
/// (docs/design/esp-ieee802154-coex.md, RX break hold).
pub const rx_hold_us = 1000;

pub const StopTimeout = struct {
    inactive_verified: bool,
    command_late: bool,
    within_cutoff: bool,
};

pub const Timeout = struct {
    site: enum {
        stop_unverified,
        successor_during_ack_retirement,
        ambiguous_rx_dma,
        successor_during_ack,
        terminal_watchdog,
        ack_drain,
        stop_budget,
        park_cutoff,
    },
    phase: Phase,
    role: ?Role,
    arm: u32,
    now: u64,
    target: u64,
};

/// Extend the 52-bit C6 counter at 16 ticks per microsecond. The backend
/// samples within half a wrap (C6 TRM §13 and systimer.zig:ticks_per_us).
pub const PublicClock = struct {
    last: ?Cutoff = null,
    now_us: u64 = 0,

    pub fn sample(self: *PublicClock, ticks: u52) linksection(".iram1.esp154") error{AmbiguousSample}!u64 {
        const raw: u48 = @intCast(ticks >> 4);
        if (self.last) |last| {
            const delta = raw -% @as(u48, @intCast(@backingInt(last) >> 4));
            if (delta >= @as(u48, 1) << 47) return error.AmbiguousSample;
            self.now_us +%= delta;
        } else {
            self.now_us = raw;
        }
        self.last = @fromBackingInt(ticks);
        return self.now_us;
    }
};

pub const Bits = hw_events.Bits;

pub const ProducerLatches = struct {
    arm: u32,
    bits: Bits = .{},
    rx_reason: u8 = 0,
    tx_reason: u8 = 0,
};

pub const Evidence = struct {
    retired: []const ProducerLatches = &.{},
    bits: Bits = .{},
    arm: u32 = 0,
    now: u64 = 0,
    rx_reason: u8 = 0,
    tx_reason: u8 = 0,
    rx_owned: bool = false,
    rx_receiving: bool = false,
    peer_active: ?bool = true,
    software_peer_timeout: bool = false,
    settled: bool = false,
    rssi: i8 = 0,
    crc_good: bool = true,
    ack_pending: ?bool = null,
    tx_on_air: bool = false,
    quiescent: bool = true,
    rx_dma_finished: bool = true,
    peer_dma_finished: bool = true,
    timer0: u32 = 0,
    timer1: u32 = 0,
    failure: ?Radio.FaultReason = null,
    peak: i8 = 0,
    clear: bool = true,
};

pub const Settings = struct {
    filter: wire.Filter = .{},
    idle: bool = true,
    power: i8 = 0,
    threshold: i8 = -75,
    match_enabled: bool = false,
    short: [16]?u16 = @splat(null),
    extended: [16]?[8]u8 = @splat(null),

    fn pending(self: *const Settings, bytes: []const u8) linksection(".iram1.esp154") bool {
        if (!wire.possible_data_request(bytes)) return false;
        if (!self.match_enabled) return true;
        const src = wire.source(bytes);
        switch (src.len) {
            2 => for (self.short) |entry| {
                if (entry == std.mem.readInt(u16, src[0..2], .little)) return true;
            },
            8 => for (self.extended) |entry| {
                if (entry) |addr| if (std.mem.eql(u8, src, &addr)) return true;
            },
            else => {},
        }
        return false;
    }
};

pub const Setting = union(enum) {
    pan: u16,
    short: u16,
    extended: [8]u8,
    coordinator: bool,
    promiscuous: bool,
    idle: bool,
    power: i8, // effective dBm after backend quantization
    threshold: i8,
    match_enabled: bool,
    match_add: Radio.Address,
    match_remove: Radio.Address,
    match_clear: Radio.AddressKind,

    pub fn is_void(self: Setting) linksection(".iram1.esp154") bool {
        return switch (self) {
            .pan, .short, .extended, .coordinator, .promiscuous, .match_enabled, .match_clear => true,
            else => false,
        };
    }
};

pub const Tx = struct {
    len: u8,
    channel: u8,
    cca: bool,
    max_backoffs: u8,
    retries: u8,
    power: ?i8 = null,
    timed: bool = false,
    entropy: u32 = 1,
};

pub const Call = union(enum) {
    init: bool, // singleton route is available
    deinit,
    enable: bool, // exclusive RF route is available
    disable,
    sleep,
    receive: u8,
    receive_at,
    tx: Tx,
    scan: struct { channel: u8, duration: u32 },
    cca,
    rssi,
    view,
    capabilities,
    now_us,
    state,
    receive_sensitivity,
    get_promiscuous,
    get_tx_power,
    get_cca_threshold,
    fault_pending,
    poll: Radio.PollMode,
    notify: ?Radio.Notify,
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
};

pub const Stop = enum { rx, own_ack, cca_tx, tx, peer, scan, cca };

pub const CcaMode = enum { energy };
pub const TxLaunch = struct {
    chained: bool,
    channel: u8,
    power: i8,
    threshold: i8,
    cca_mode: CcaMode,
    ack_wait_us: u32,
};

pub const Action = union(enum) {
    acquire,
    isolate,
    reset,
    clear: Bits,
    clear_stale,
    event_mask: Bits,
    reserve_rx: u8,
    reserve_operation: struct { kind: Operation, credits: u8 },
    rx_starved,
    release_rx: u8,
    install_rx_dma: u8,
    install_peer_dma: u8,
    install_tx_dma,
    install_own_ack_dma,
    fence,
    configure_rx: struct { channel: u8, auto_ack: bool, filter: wire.Filter, ack_power: i8 },
    rx_start,
    stop: struct { producer: Stop, issued_at: ?*u64 = null },
    publish_result: std.meta.Tag(Radio.Event),
    publish_settings,
    pending_bit: bool,
    notify_enhanced_ack,
    tx_start: TxLaunch,
    ed_start: struct { channel: u8, duration: u16, threshold: i8, cca: bool },
    timer_stop: Timer,
    timer_arm: struct { timer: Timer, generation: u32, delay: u32 },
    pend_wake,
    deliver_wake,
};

pub const Actions = struct {
    items: [48]Action = undefined,
    len: usize = 0,

    fn add(self: *Actions, action: Action) linksection(".iram1.esp154") void {
        self.items[self.len] = action;
        self.len += 1;
    }

    pub fn slice(self: *const Actions) linksection(".iram1.esp154") []const Action {
        return self.items[0..self.len];
    }
};

const Request = struct { channel: u8, sequence: u32 };
const Origin = enum { ordinary, response, backoff };
const Data = struct {
    slot: u8,
    channel: u8,
    origin: Origin,
    sfd: ?u64 = null,
    request: ?u32 = null,
    settings_pin: u2,
    owned: bool = false,
    settled: bool = false,
    pending: bool = false,
    saved: ?Radio.RxFrame = null,
};
const CcaOutcome = enum { busy, failed };
const Transmission = struct {
    cause: if (observe_probes) ?Observation.Cause else void = if (observe_probes) null else {},
    request: Tx,
    peer_slot: ?u8 = null,
    peer_sfd: ?u64 = null,
    last_sfd: ?u64 = 0,
    started: bool = false,
    seen_on_air: bool = false,
    attempts: u8 = 0,
    csma: Csma = .{},
    launch_time: u64 = 0,
    config: TxLaunch,
    cca_outcome: ?CcaOutcome = null,
};
const Measurement = struct {
    channel: u8,
    duration: u16,
    threshold: i8,
    operation: Operation,
    projection: Radio.State,
};
const Compare = struct {
    generation: u32 = 0,
    target: u64 = 0,
    role: ?Role = null,
};

/// The RX break hold record, beside the TIMER1 compare that carries the
/// hold with role `rx_hold`. Resolve alone reads and writes it under the
/// executor mask. The compare's generation discards a stale hold compare.
const Hold = struct {
    /// A live reason 7 break retired the current R or B arm. The next
    /// listening arm starts a hold in its place.
    pending: bool = false,
    /// The hold compare was consumed while a foreground call is in this
    /// dispatch. The restart waits for the call's own resume, or for the
    /// end of the dispatch.
    restart_owed: bool = false,
    /// A foreground call is settling the evidence latched before it.
    defer_restart: bool = false,
};

/// Shared reset bench: how the owed stimulus wait before a park ended
/// (`State.bench_wait_owed_ack`). Times are the executor's public clock.
pub const OwedWait = struct {
    start_us: u64,
    end_us: u64,
    /// A when the stimulus made its ACK owed.
    phase: Phase,
    /// Part of the hold record was live at the end, for the park to retire.
    hold_live: bool,
    /// RX break holds running at the start or begun in the wait.
    holds: u8 = 0,
    /// Hold compares the wait served, each restarting RX.
    holds_served: u8 = 0,
    /// When the first hold began, from the start; negative before it.
    first_hold_us: ?i32 = null,

    /// The wait met an RX break hold and ended with no ACK owed.
    pub fn met_hold(self: OwedWait) bool {
        return self.phase != .A and self.holds != 0;
    }

    /// Every hold the wait met restarted RX at its compare, except one still
    /// live at the end for the park to retire. A hold that ended otherwise
    /// left RX down with nothing to restart it.
    pub fn holds_restarted(self: OwedWait) bool {
        return self.holds_served == self.holds or
            (self.hold_live and self.holds_served +| 1 == self.holds);
    }

    /// An RX break hold may have cost the stimulus. `park_retired_hold`: the
    /// park after the wait retired part of the hold record. `stimulus_sfd`:
    /// the SFD time of the first copy of the stimulus the DUT published, on
    /// this clock, or null.
    ///
    /// The wait met a hold and ended with no ACK owed, or the park retired
    /// a hold, and the DUT had published no copy of the stimulus by the
    /// wait's end (`park_lost_to_hold`). A stimulus missed after a hold the
    /// wait did not restart RX after was lost to that failed restart, not
    /// to the hold.
    pub fn lost_to_hold(self: OwedWait, park_retired_hold: bool, stimulus_sfd: ?u64) bool {
        if (!self.holds_restarted()) return false;
        return park_lost_to_hold(park_retired_hold or self.met_hold(), self.end_us, stimulus_sfd);
    }
};

/// Shared reset bench: an RX break hold may have cost a stimulus. `met_hold`:
/// the reset's park retired a hold, or its owed wait met one. `received_by`:
/// the park's start, or the owed wait's end, on the radio's public clock.
/// `stimulus_sfd`: the SFD time of the first copy of the stimulus the DUT
/// published, on the same clock, or null.
///
/// A break may have cut the frame short, or the frame may have arrived while
/// RX was held, only if the DUT published no copy of it by `received_by`. A
/// stimulus the DUT received by then was not lost to a hold, whatever holds
/// the reset met, so its missing boundary or ACK is not the hold's.
pub fn park_lost_to_hold(met_hold: bool, received_by: u64, stimulus_sfd: ?u64) bool {
    if (!met_hold) return false;
    const sfd = stimulus_sfd orelse return true;
    return State.before_cutoff(received_by, sfd);
}

const ParkLifecycle = struct {
    callback: ?Radio.Notify = null,
    ever_enabled: bool = false,
    defer_notify: bool = false,
    timeout: if (bench_diagnostics) ?Timeout else void = if (bench_diagnostics) null else {},
    first_timeout: if (bench_diagnostics) ?Timeout else void = if (bench_diagnostics) null else {},
    stop_wait_target: if (bench_diagnostics) u64 else void = if (bench_diagnostics) 0 else {},
    stop_timeout: if (bench_diagnostics) ?StopTimeout else void = if (bench_diagnostics) null else {},
};

pub const State = struct {
    installed: bool = false,
    peer_watchdog_due: bool = false,
    phase: Phase = .D,
    quarantined: bool = false,
    recovering: bool = false,
    // A terminal can release logical ownership before process status goes idle.
    // These fields hold the producer and its resources through this dispatch's STOP.
    checking_retirement: bool = false,
    retiring: ?Stop = null,
    retiring_data: ?u8 = null,
    retiring_rx_unowed_ack: bool = false,
    retiring_rx_rejected: bool = false,
    retiring_peer: ?u8 = null,
    tx_dma_live: bool = false,
    own_ack_dma_live: bool = false,
    producer_mask: Bits = .{},
    retry_transmit: bool = false,
    generations: [3]Settings = .{ .{}, undefined, undefined },
    settings_index: u2 = 0,
    channel: u8 = 11,
    next_sequence: u32 = 0,
    explicit: ?Request = null,
    deferred: ?Request = null,
    response: ?u8 = null,
    idle_requested: bool = false,
    arm: u32 = 0,
    data: ?Data = null,
    tx: ?Transmission = null,
    measurement: ?Measurement = null,
    timers: [2]Compare = @splat(.{}),
    hold: Hold = .{},
    queue: Queue = .{},
    rx_dma: [128]u8 align(4) = undefined,
    tx_dma: [128]u8 align(4) = undefined,
    outgoing_ack: [128]u8 align(4) = undefined,
    wake: bool = false,
    source_pending: bool = false,
    wake_serviced: bool = false,
    dispatch_fault: bool = false,
    applying_settings: ?u2 = null,
    poll_credit: bool = false,
    lifecycle: if (parking_enabled) ParkLifecycle else ?Radio.Notify = if (parking_enabled) .{} else null,
    now: u64 = 0,
    rssi_sample: i8 = 0,
    sensitivity_dbm: i8 = -104,
    entropy: u32 = 1,
    backoff_exhausted: bool = false,

    pub const capabilities: Radio.Capabilities = .{
        .energy_scan = true,
        .csma_backoff = true,
        .transmit_retries = true,
        .ack_timeout = true,
        .sleep_to_tx = true,
        .rx_on_when_idle = true,
        .src_match = true,
    };

    pub inline fn notification(self: *const State) ?Radio.Notify {
        return if (parking_enabled) self.lifecycle.callback else self.lifecycle;
    }

    inline fn set_notification(self: *State, callback: ?Radio.Notify) void {
        if (parking_enabled) self.lifecycle.callback = callback else self.lifecycle = callback;
    }

    pub fn settings(self: *const State) linksection(".iram1.esp154") *const Settings {
        return &self.generations[self.settings_index];
    }

    fn arm_settings(self: *const State) linksection(".iram1.esp154") *const Settings {
        return &self.generations[self.data.?.settings_pin];
    }

    pub fn logical_state(self: *const State) Radio.State {
        if (self.phase == .D) return .disabled;
        if (self.tx != null) return .transmit;
        if (self.measurement) |m| return m.projection;
        if (self.data != null or self.explicit != null or self.response != null or self.idle_requested) return .receive;
        return .sleep;
    }

    pub fn stage_tx(self: *State, bytes: []const u8) Radio.Error!u8 {
        try self.check_tx_staging(false);
        return self.copy_tx(bytes);
    }

    /// Whether the task may copy a frame into the staging slot now. A
    /// submission that cannot copy is Busy at once: passing the uncopied
    /// length on would make dispatch report InvalidFrame for a valid frame
    /// once DMA retirement or the end of a park frees the slot.
    pub fn check_tx_staging(self: *const State, pair_parked: bool) error{Busy}!void {
        if (pair_parked or self.tx_dma_live or self.queue.credits[@backingInt(Operation.tx)] != null)
            return error.Busy;
    }

    pub fn copy_tx(self: *State, bytes: []const u8) Radio.Error!u8 {
        if (bytes.len > Radio.max_frame_len) return error.InvalidFrame;
        self.tx_dma[0] = @intCast(bytes.len + 2);
        @memcpy(self.tx_dma[1..][0..bytes.len], bytes);
        self.tx_dma[bytes.len + 1 ..][0..2].* = .{ 0, 0 };
        return @intCast(bytes.len);
    }

    fn tx_bytes(self: *const State, len: u8) linksection(".iram1.esp154") []const u8 {
        return self.tx_dma[1..][0..len];
    }

    fn timer_stop(self: *State, out: *Actions, timer: Timer) linksection(".iram1.esp154") void {
        const compare = &self.timers[@backingInt(timer)];
        if (compare.role != null) out.add(.{ .timer_stop = timer });
        compare.role = null;
    }

    fn timer_arm(self: *State, out: *Actions, timer: Timer, role: Role, delay: u32) linksection(".iram1.esp154") void {
        self.timer_stop(out, timer);
        const compare = &self.timers[@backingInt(timer)];
        compare.generation +%= 1;
        compare.target = self.now +% delay;
        compare.role = role;
        out.add(.{ .timer_arm = .{ .timer = timer, .generation = compare.generation, .delay = delay } });
    }

    fn retire_window(self: *State, out: *Actions, promote: bool) linksection(".iram1.esp154") void {
        if (self.response == null) return;
        self.response = null;
        self.timer_stop(out, .continuation);
        if (promote) if (self.deferred) |renewal| {
            self.explicit = renewal;
            self.channel = renewal.channel;
        };
        self.deferred = null;
    }

    fn discard_requests(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        self.retire_window(out, false);
        self.explicit = null;
        self.idle_requested = false;
    }

    fn arm_rx(self: *State, out: *Actions, origin: Origin, channel: u8) linksection(".iram1.esp154") void {
        self.phase = if (origin == .backoff) .B else .R;
        const used = self.queue.used(false);
        if (used >= Queue.capacity and !(self.poll_credit and used == Queue.capacity)) {
            if (self.queue.mark_starved()) out.add(.rx_starved);
            return;
        }
        const slot = self.queue.acquire_slot(false) orelse {
            if (self.queue.mark_starved()) out.add(.rx_starved);
            return;
        };
        self.arm +%= 1;
        self.data = .{
            .slot = slot,
            .origin = origin,
            .channel = channel,
            .request = if (origin == .ordinary and self.explicit != null) self.explicit.?.sequence else null,
            .settings_pin = self.applying_settings orelse self.settings_index,
        };
        out.add(.{ .reserve_rx = slot });
        out.add(.clear_stale);
        const settings_for_arm = self.arm_settings();
        const filter = settings_for_arm.filter;
        out.add(.{ .configure_rx = .{ .channel = channel, .auto_ack = !filter.promiscuous, .filter = filter, .ack_power = settings_for_arm.power } });
        self.route(out, hw_events.rx);
        out.add(.{ .install_rx_dma = slot });
        out.add(.fence);
        out.add(.rx_start);
    }

    fn resume_rx(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") void {
        if (self.data != null or self.phase == .D or self.retiring != null) return;
        // A pending hold applies to this listening arm only. A producer or
        // its continuation listens again with no hold.
        const hold = self.hold.pending;
        self.hold.pending = false;
        if (self.hold.restart_owed) {
            if (self.hold.defer_restart) return;
            self.hold.restart_owed = false;
        } else if (self.timers[@backingInt(Timer.terminal)].role == .rx_hold) {
            // The compare restarts the intent that survives until then.
            if (!self.rx_intent()) {
                self.retire_hold(out);
                self.phase = .I;
            }
            return;
        }
        if (self.retry_transmit) {
            self.retry_transmit = false;
            self.begin_attempt(out);
        }
        if (self.backoff_exhausted) self.finish_tx(out, .channel_access_failure, null);
        if (self.tx) |tx| {
            if (self.timers[@backingInt(Timer.continuation)].role == .slot)
                self.listen(executor, out, hold, .backoff, tx.config.channel);
            return;
        }
        if (self.measurement != null or self.phase == .D) return;
        if (self.response) |channel| {
            self.listen(executor, out, hold, .response, channel);
        } else if (self.explicit) |request| {
            self.listen(executor, out, hold, .ordinary, request.channel);
        } else if (self.idle_requested and self.idle_enabled()) {
            self.listen(executor, out, hold, .ordinary, self.channel);
        } else {
            self.phase = .I;
        }
    }

    fn idle_enabled(self: *const State) linksection(".iram1.esp154") bool {
        return if (self.applying_settings) |index| self.generations[index].idle else self.settings().idle;
    }

    /// The R or B intent that a restart would serve, as resume_rx selects it.
    fn rx_intent(self: *const State) linksection(".iram1.esp154") bool {
        if (self.tx != null) return self.timers[@backingInt(Timer.continuation)].role == .slot;
        if (self.measurement != null) return false;
        return self.response != null or self.explicit != null or (self.idle_requested and self.idle_enabled());
    }

    fn listen(self: *State, executor: anytype, out: *Actions, hold: bool, origin: Origin, channel: u8) linksection(".iram1.esp154") void {
        if (!hold) return self.arm_rx(out, origin, channel);
        // The MAC stays unarmed at PTI IDLE through the hold. The hold runs
        // from a clock sample taken after the break's retirement and clears.
        self.phase = if (origin == .backoff) .B else .R;
        self.flush(executor, out);
        if (self.phase == .D) return;
        self.now = executor.clock();
        self.timer_arm(out, .terminal, .rx_hold, rx_hold_us);
    }

    /// Any part of the hold record is live: a break that owes a hold, a
    /// running hold compare, or a restart owed by a consumed compare.
    inline fn in_rx_break_hold(self: *const State) bool {
        return self.hold.pending or self.hold.restart_owed or
            self.timers[@backingInt(Timer.terminal)].role == .rx_hold;
    }

    /// Admitted producers, the backoff slot, Close, park and fault retire
    /// the hold. Other TIMER1 roles never do.
    fn retire_hold(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        self.hold.pending = false;
        self.hold.restart_owed = false;
        if (self.timers[@backingInt(Timer.terminal)].role == .rx_hold) self.timer_stop(out, .terminal);
    }

    pub fn probe_settling(self: *const State) bool {
        return self.queue.backlog() or self.tx != null or self.rx_owner() or self.phase == .A;
    }

    fn rx_owner(self: *const State) linksection(".iram1.esp154") bool {
        return if (self.data) |d| d.owned else false;
    }

    fn claim_rx(self: *State, out: *Actions, stamp: ?u64, wait: bool) linksection(".iram1.esp154") void {
        const data = if (self.data) |*d| d else return;
        if (!data.owned) {
            data.owned = true;
            if (wait)
                self.timer_arm(out, .terminal, .rx, 4096 + 320);
        }
        if (data.sfd == null) data.sfd = stamp;
    }

    fn release_data(self: *State, out: *Actions, quarantine: bool) linksection(".iram1.esp154") void {
        const data = self.data orelse return;
        self.data = null;
        if (self.checking_retirement and !quarantine) {
            self.retiring_data = data.slot;
        } else {
            self.queue.slots[data.slot] = if (quarantine) .quarantined else .free;
            if (!quarantine) out.add(.{ .release_rx = data.slot });
        }
    }

    fn publish_rx(self: *State, out: *Actions, flags: bool) linksection(".iram1.esp154") void {
        const data = &self.data.?;
        const frame = &data.saved.?;
        frame.ack_sent = flags;
        frame.acked_with_frame_pending = flags and data.pending;
        out.add(.fence);
        self.queue.push(data.slot, null).* = .{ .rx = frame.* };
        out.add(.{ .publish_result = .rx });
        if (!self.arm_settings().idle and self.explicit != null and self.explicit.?.sequence == data.request)
            self.explicit = null;
        self.data = null;
    }

    fn receive_frame(dma: wire.Rx_DMA, channel: u8, timestamp: ?u64) linksection(".iram1.esp154") Radio.RxFrame {
        return .{
            .bytes = dma.bytes,
            .fcs = .{ 0, 0 }, // reconstructed in poll
            .rssi = dma.rssi,
            .lqi = dma.lqi,
            .channel = channel,
            .timestamp_us = timestamp,
        };
    }

    fn finish_wait(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        // A natural completion can beat STOP readback. It retires its own
        // wait while the issued STOP keeps its independent deadline. A
        // producer's wait never retires an RX break hold.
        const role = self.timers[@backingInt(Timer.terminal)].role;
        if (role != .stop and role != .rx_hold)
            self.timer_stop(out, .terminal);
    }

    fn unclaim_rx(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        self.data.?.owned = false;
        self.data.?.sfd = null;
        self.finish_wait(out);
    }

    fn reject_without_completion(bits: Bits, reason: u8) linksection(".iram1.esp154") bool {
        return bits.rx_abort and !bits.rx_end and !bits.our_ack and abort.classify(.data, reason, false) == .listen;
    }

    fn reject_data(self: *State, out: *Actions, bits: Bits, evidence: *const Evidence, stopped: bool) linksection(".iram1.esp154") void {
        const reason = evidence.rx_reason;
        if (!stopped and self.checking_retirement and !self.arm_settings().filter.promiscuous) {
            self.retiring_rx_rejected = true;
            if ((bits.rx_end and evidence.rx_dma_finished) or bits.our_ack)
                self.retiring_rx_unowed_ack = true;
        }
        // Only a completed DMA can carry tagged reject evidence.
        // A CRC reject needs an independent identity check by the caller.
        if (observe_probes and self.queue.observed.retain_rejects and (reason == 7 or reason == abort.crc_error) and
            bits.rx_end and evidence.rx_dma_finished)
        {
            const data = self.data.?;
            if (wire.decode_rx_dma(&self.rx_dma)) |dma| {
                if (wire.receive(self.arm_settings().filter, dma.bytes, true).deliver) {
                    const bytes = self.queue.bytes(data.slot)[0..dma.bytes.len];
                    @memcpy(bytes, dma.bytes);
                    out.add(.fence);
                    self.queue.push(data.slot, null).* = .{ .rx_error = .aborted };
                    self.queue.last_observation().* = .{
                        .cause = if (reason == abort.crc_error) .data_crc else .data_coex,
                        .at = data.sfd orelse (self.now -| ((bytes.len + Radio.fcs_len) * 32)),
                        .rejected_len = @intCast(bytes.len),
                    };
                    out.add(.{ .publish_result = .rx_error });
                    self.data = null;
                    return self.finish_wait(out);
                }
            }
        }
        self.release_data(out, false);
        return self.finish_wait(out);
    }

    fn finish_data(self: *State, out: *Actions, bits: Bits, evidence: *const Evidence, mode: Settlement) linksection(".iram1.esp154") void {
        if (self.data == null) return;
        const stopped = mode == .stopped or mode == .uncertain;
        const reason = if (bits.rx_abort) evidence.rx_reason else 0;
        const ack_stop = reason == abort.tx_ack_stop;
        const own_reason = reason >= 16 and reason <= 19;
        const disposition = if (bits.rx_abort and !own_reason) abort.classify(.data, reason, stopped) else null;
        const keep_listening = disposition == .listen;
        // A later SFD after an observed one can straddle END. The receive
        // DMA and ACK latch then need not describe the same frame.
        const competing_sfd = self.data.?.sfd != null and bits.rx_sfd;
        const restart_end = keep_listening and reason == abort.rx_restart and bits.rx_end and !bits.our_ack and
            evidence.rx_dma_finished and !evidence.rx_receiving and !competing_sfd;
        if (reject_without_completion(bits, reason) and keep_listening) return self.unclaim_rx(out);
        if ((keep_listening and !restart_end) or disposition == .reject or (!stopped and reason == 1))
            return self.reject_data(out, bits, evidence, stopped);
        if (restart_end) self.unclaim_rx(out);
        if (!restart_end and (bits.rx_sfd or evidence.rx_owned or (bits.rx_end and evidence.rx_dma_finished)))
            self.claim_rx(out, if (bits.rx_sfd) self.now else null, !stopped and !bits.rx_end and !bits.rx_abort and !bits.our_ack and evidence.failure == null);
        if (!bits.rx_end or !evidence.rx_dma_finished) {
            if (disposition == .fault or own_reason or bits.our_ack) self.fault(out, .producer_revocation);
            return;
        }
        const data = &self.data.?;
        var frame = if (wire.decode_rx_dma(&self.rx_dma)) |dma|
            receive_frame(dma, data.channel, data.sfd orelse (self.now -| ((dma.bytes.len + Radio.fcs_len) * 32)))
        else
            null;
        const filter = self.arm_settings().filter;
        const reception = if (frame) |f| wire.receive(filter, f.bytes, evidence.crc_good) else wire.Reception{};
        if (restart_end and !reception.deliver) return self.reject_data(out, bits, evidence, stopped);
        // Only a classified RX_DONE on an auto-ACK arm can leave an
        // autonomous ACK to retire without a software ACK obligation.
        if (!stopped and self.checking_retirement and !filter.promiscuous and reception.ack == .none)
            self.retiring_rx_unowed_ack = true;
        if (!reception.deliver) {
            self.release_data(out, false);
            self.finish_wait(out);
            if (disposition == .fault or bits.our_ack or own_reason) self.fault(out, .producer_revocation);
            return;
        }
        if (disposition == .fault) return self.fault(out, .producer_revocation);
        // The MAC can return to RX on this arm and fill RX DMA before STOP.
        // Preserve the accepted frame in its reserved result slot.
        const bytes = self.queue.bytes(data.slot)[0..frame.?.bytes.len];
        @memcpy(bytes, frame.?.bytes);
        frame.?.bytes = bytes;
        data.saved = frame;
        if (reception.ack == .none) {
            self.publish_rx(out, false);
            self.finish_wait(out);
            if (bits.our_ack or own_reason) self.fault(out, .producer_revocation);
            return;
        }
        self.phase = .A;
        if (ack_stop and stopped) {
            // C6 can report TX_ACK_STOP while waiting for enhanced ACK Notify.
            // With RX_DONE first serviced here, software never launched that ACK.
            const valid = if (reception.ack == .legacy)
                mode == .stopped or bits.our_ack
            else
                mode == .stopped and !bits.our_ack;
            if (!valid) return self.fault(out, .producer_revocation);
        }
        if (stopped or evidence.failure != null or bits.our_ack or own_reason) return;
        const pending = self.arm_settings().pending(frame.?.bytes);
        data.pending = pending;
        self.timer_arm(out, .terminal, .own_ack, own_ack_watchdog_us);
        if (reception.ack == .legacy) {
            out.add(.{ .pending_bit = pending });
        } else {
            if (self.own_ack_dma_live) return self.fault(out, .producer_revocation);
            wire.enhanced_ack(&self.outgoing_ack, frame.?.bytes, pending) catch
                return self.fault(out, .producer_revocation);
            out.add(.install_own_ack_dma);
            out.add(.fence);
            out.add(.notify_enhanced_ack);
        }
    }

    fn finish_own_ack(self: *State, out: *Actions, bits: Bits, evidence: *const Evidence, mode: Settlement) linksection(".iram1.esp154") void {
        if (!bits.rx_abort and !bits.our_ack) return;
        const stopped = mode == .stopped or mode == .uncertain;
        // ACK_TX_DONE returns the MAC to RX. The final snapshot can expose
        // that completion together with the resulting RX_STOP.
        const arm: abort.Arm = if (evidence.rx_reason == 1) .data else .own_ack;
        const disposition = if (bits.rx_abort) abort.classify(arm, evidence.rx_reason, stopped) else null;
        if (disposition == .fault)
            return self.fault(out, .producer_revocation);
        // Retain the ACK path for STOP validation after the result is published.
        if (self.checking_retirement) self.retiring = .own_ack;
        const from_backoff = self.data.?.origin == .backoff;
        if (bits.our_ack) if (evidence.ack_pending) |pending| {
            self.data.?.pending = pending;
        };
        self.publish_rx(out, bits.our_ack and disposition != .lost_ack);
        if (observe_probes and disposition == .lost_ack)
            self.queue.last_observation().cause = if (evidence.rx_reason == 18) .own_ack_coex else .own_ack_abort;
        self.finish_wait(out);
        self.phase = if (from_backoff) .B else .R;
    }

    fn tx_started(self: *State, out: *Actions, captured: ?u64) linksection(".iram1.esp154") void {
        const tx = &self.tx.?;
        if (tx.started) return;
        tx.started = true;
        tx.attempts += 1;
        tx.last_sfd = captured;
        self.queue.start(.{ .timestamp_us = captured, .attempt = tx.attempts });
        out.add(.{ .publish_result = .tx_started });
    }

    fn finish_tx(self: *State, out: *Actions, status: Radio.TxStatus, ack: ?*const Radio.RxFrame) linksection(".iram1.esp154") void {
        // TX_DONE can advance C/T through W in this same snapshot. Save
        // that producer before publishing the terminal and dropping its phase.
        if (self.checking_retirement and self.retiring == null) {
            switch (self.phase) {
                .C, .T, .W => self.retiring = self.active_producer(),
                else => {},
            }
        }
        const tx = &self.tx.?;
        const slot = if (ack != null) tx.peer_slot else null;
        if (ack == null) if (tx.peer_slot) |peer| {
            if (self.recovering) {
                self.queue.slots[peer] = .quarantined;
            } else if (self.checking_retirement) {
                self.retiring_peer = peer;
            } else {
                self.queue.slots[peer] = .free;
            }
        };
        if (ack != null) out.add(.fence);
        self.queue.terminal(.tx, slot).* = .{ .tx_done = .{
            .status = status,
            .timestamp_us = tx.last_sfd,
            .ack = if (ack) |frame| frame.* else null,
        } };
        if (observe_probes) self.queue.last_observation().cause = switch (status) {
            .channel_access_failure => .cca_failed,
            .failed, .no_ack => tx.cause,
            else => null,
        };
        out.add(.{ .publish_result = .tx_done });
        self.tx = null;
        self.retry_transmit = false;
        self.backoff_exhausted = false;
        self.finish_wait(out);
        self.timer_stop(out, .continuation);
        self.phase = .I;
    }

    fn assessment_busy(self: *State, out: *Actions, retry: bool) linksection(".iram1.esp154") void {
        if (self.tx.?.csma.busy(self.tx.?.request.max_backoffs)) {
            if (self.data != null) {
                self.backoff_exhausted = true;
            } else {
                self.finish_tx(out, .channel_access_failure, null);
            }
        } else if (retry) {
            self.backoff(out);
        }
    }

    fn software_busy_slot(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") void {
        if (@hasDecl(@TypeOf(executor.*), "note_software_busy_slot")) executor.note_software_busy_slot();
        self.assessment_busy(out, true);
    }

    fn backoff(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        if (self.phase != .A) self.phase = .B;
        var random = self.entropy;
        random ^= random << 13;
        random ^= random >> 17;
        random ^= random << 5;
        self.entropy = random;
        self.timer_arm(out, .continuation, .slot, self.tx.?.csma.delay(random));
    }

    fn no_ack(self: *State, out: *Actions, allow_retry: bool) linksection(".iram1.esp154") void {
        if (self.tx.?.request.retries == 0 or !allow_retry) {
            self.finish_tx(out, .no_ack, null);
            return;
        }
        const tx = &self.tx.?;
        tx.request.retries -= 1;
        if (observe_probes) tx.cause = null;
        tx.csma = .{};
        tx.started = false;
        tx.peer_sfd = null;
        self.finish_wait(out);
        if (self.checking_retirement) {
            self.retiring = .peer;
            self.retry_transmit = true;
        } else {
            self.begin_attempt(out);
        }
    }

    fn launch_tx(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        const tx = &self.tx.?;
        const config = tx.config;
        const wait_for_ack = config.ack_wait_us != 0;
        tx.launch_time = self.now;
        tx.seen_on_air = false;
        tx.peer_sfd = null;
        self.arm +%= 1;
        self.phase = if (config.chained) .C else .T;
        out.add(.clear_stale);
        self.route(out, hw_events.sender(wait_for_ack));
        out.add(.install_tx_dma);
        if (wait_for_ack) {
            if (tx.peer_slot == null) tx.peer_slot = self.queue.acquire_slot(true);
            const slot = tx.peer_slot orelse return self.fault(out, .event_reservation);
            out.add(.{ .install_peer_dma = slot });
        }
        self.timer_arm(out, .terminal, if (config.chained) .cca_tx else .tx, if (config.chained) 256 + 4256 + 320 else 98 + airtime(tx.request.len) + 320);
        out.add(.fence);
        out.add(.{ .tx_start = config });
    }

    fn airtime(len: u8) linksection(".iram1.esp154") u32 {
        return (@as(u32, len) + 8) * 32;
    }

    fn begin_attempt(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        if (self.tx.?.config.chained and self.tx.?.request.max_backoffs != 0) {
            self.backoff(out);
        } else {
            self.launch_tx(out);
        }
    }

    fn cca_conflicts(self: *const State, bits: Bits, evidence: *const Evidence) linksection(".iram1.esp154") bool {
        const saved = if (self.tx) |tx| tx.started or tx.seen_on_air or tx.peer_sfd != null else false;
        return saved or evidence.tx_on_air or bits.tx_sfd or bits.tx_end or bits.rx_sfd or bits.peer_ack;
    }

    fn sender(self: *State, out: *Actions, bits: Bits, evidence: *const Evidence, mode: Settlement, close: ?Close, deferred_fault: *?Radio.FaultReason, peer_break: bool) linksection(".iram1.esp154") void {
        if (self.tx == null) return;
        const wait = self.tx.?.config.ack_wait_us;
        const old_phase = self.phase;
        const stopped = mode == .stopped or mode == .uncertain;
        const peer_reason = bits.tx_abort and (old_phase == .W or evidence.tx_reason <= 16);
        const disposition = if (bits.tx_abort and !peer_reason) abort.classify(.sender, evidence.tx_reason, stopped) else null;
        self.tx.?.seen_on_air = self.tx.?.seen_on_air or evidence.tx_on_air;
        const observed_cca: ?CcaOutcome = if (disposition == .busy) .busy else if (disposition == .failed) .failed else null;
        const cca_outcome = self.tx.?.cca_outcome orelse observed_cca;
        if (old_phase != .W and (bits.tx_sfd or bits.tx_end or ((stopped or cca_outcome != null or bits.rx_abort) and self.tx.?.seen_on_air))) {
            const phr = @as(u64, self.tx.?.request.len) + Radio.fcs_len;
            self.tx_started(out, if (bits.tx_sfd) self.now else self.now -| ((1 + phr) * 32));
            self.phase = .T;
        }
        if (bits.rx_sfd and self.tx.?.peer_sfd == null and wait != 0) {
            // A masked snapshot can expose the peer's SFD before TX END
            // is replayed. Keep its first service sample with the attempt.
            self.tx.?.peer_sfd = self.now;
        }
        const reached_ack_wait = bits.tx_end and old_phase != .W and wait != 0;
        if (disposition == .fault or bits.rx_abort or (peer_reason and old_phase != .W and !reached_ack_wait)) {
            if (reached_ack_wait) self.phase = .W;
            return self.fault(out, .producer_revocation);
        }
        if (cca_outcome) |outcome| {
            if (old_phase != .C or self.cca_conflicts(bits, evidence) or
                (bits.tx_abort and observed_cca != outcome and disposition != .stopped))
                return self.fault(out, .producer_revocation);
            if (deferred_fault.* != null) return;
            self.finish_wait(out);
            if (!stopped and !evidence.quiescent) {
                self.tx.?.cca_outcome = outcome;
                self.retiring = .cca_tx;
                return;
            }
            self.tx.?.cca_outcome = null;
            if (outcome == .failed) {
                if (observe_probes) self.tx.?.cause = .cca_failed;
                return self.finish_tx(out, .failed, null);
            }
            return self.assessment_busy(out, close != .cancel and (!parking_enabled or close != .park));
        }
        if (old_phase == .C and bits.tx_sfd and !bits.tx_end and !stopped and deferred_fault.* == null) {
            const remaining = self.tx_remaining();
            self.timer_arm(out, .terminal, .tx, remaining);
        }
        if (bits.tx_end and old_phase != .W) {
            if (wait == 0) return self.finish_tx(out, .sent, null);
            self.phase = .W;
            // The MAC starts its ACK wait after TX, independently of launch
            // latency. Use TX_DONE service as the watchdog's upper bound.
            if (!stopped and !bits.peer_ack and !peer_reason and deferred_fault.* == null) {
                self.timer_arm(out, .terminal, .peer, wait + 320);
            }
        }
        if (self.phase != .W) {
            if (!stopped and bits.peer_ack) self.fault(out, .producer_revocation);
            return;
        }
        if (!bits.peer_ack and !peer_reason and disposition != .stopped) return;
        // The MAC can report TX_STOP when the ACK watchdog retires the
        // TX/ACK sequencer after software has already processed TX_DONE.
        const peer_disposition = if (old_phase == .W and
            (close == .peer_timeout or evidence.software_peer_timeout) and mode == .stopped and
            peer_reason and evidence.tx_reason == abort.tx_stop)
            .stopped
        else if (peer_break)
            abort.Disposition.reject
        else if (peer_reason)
            abort.classify(.peer, evidence.tx_reason, stopped)
        else
            disposition;
        if (peer_disposition == .fault)
            return self.fault(out, .producer_revocation);
        if (observe_probes and bits.peer_ack and evidence.peer_dma_finished and
            peer_disposition == .reject and evidence.tx_reason == abort.crc_error)
            self.attribute_peer_crc();
        if (bits.peer_ack and evidence.peer_dma_finished and peer_disposition != .reject) {
            const tx = &self.tx.?;
            if (tx.peer_slot) |slot| {
                if (wire.decode_rx_dma(self.queue.bytes(slot))) |dma| {
                    const frame = receive_frame(dma, tx.config.channel, tx.peer_sfd);
                    const sent = self.tx_bytes(tx.request.len);
                    if (wire.match_ack(sent, frame.bytes, evidence.crc_good)) {
                        const can_resume = mode == .live or (parking_enabled and close == .park) or (mode == .stopped and close == .peer_timeout);
                        const response = can_resume and deferred_fault.* == null and !self.settings().idle and wire.pending_response(sent, frame.bytes);
                        const channel = tx.config.channel;
                        self.finish_tx(out, .acked, &frame);
                        if (!stopped and evidence.peer_active == null)
                            return self.fault(out, .producer_revocation);
                        if (response) {
                            self.response = channel;
                            if (parking_enabled and close == .park) {
                                self.timers[@backingInt(Timer.continuation)] = .{
                                    .role = .response,
                                    .target = self.now +% 100_000,
                                };
                            } else self.timer_arm(out, .continuation, .response, 100_000);
                            if (observe_probes) self.queue.last_observation().at = self.timers[@backingInt(Timer.continuation)].target;
                        }
                        return;
                    }
                }
            }
        }
        if (stopped or deferred_fault.* != null) return;
        const keep_waiting = peer_disposition == .reject and !peer_break;
        if (!keep_waiting and evidence.peer_active == null) return self.fault(out, .producer_revocation);
        if (!keep_waiting and (peer_disposition == .timeout or peer_disposition == .stopped or !evidence.peer_active.?)) {
            self.no_ack(out, mode == .live and peer_disposition != .stopped);
        } else {
            self.tx.?.peer_sfd = null;
            if (old_phase != .W and !stopped) {
                self.timer_arm(out, .terminal, .peer, wait + 320);
            }
        }
    }

    fn attribute_peer_crc(self: *State) linksection(".iram1.esp154") void {
        // Match a completed ACK candidate to the transmitted sequence.
        const tx = &self.tx.?;
        const slot = tx.peer_slot orelse return;
        const dma = wire.decode_rx_dma(self.queue.bytes(slot)) orelse return;
        const sent = self.tx_bytes(tx.request.len);
        if (sent[1] & 1 == 0 and wire.match_ack(sent, dma.bytes, true))
            tx.cause = .peer_ack_crc;
    }

    fn tx_remaining(self: *const State) linksection(".iram1.esp154") u32 {
        const tx = &self.tx.?;
        const lead: u32 = if (tx.config.chained) 256 else 98;
        const elapsed = self.now -% tx.launch_time;
        return @intCast((lead + airtime(tx.request.len) + 320) -| elapsed);
    }

    fn launch_measurement(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        const m = self.measurement.?;
        self.phase = .M;
        self.arm +%= 1;
        out.add(.clear_stale);
        self.route(out, hw_events.measure);
        self.timer_arm(out, .terminal, .measure, 146 + timing.rounded_symbols_us(m.duration) + 320);
        out.add(.{ .ed_start = .{
            .channel = m.channel,
            .duration = m.duration,
            .threshold = m.threshold,
            .cca = m.operation == .cca,
        } });
    }

    fn finish_measurement(self: *State, out: *Actions, evidence: ?*const Evidence) linksection(".iram1.esp154") void {
        const operation = self.measurement.?.operation;
        const result = self.queue.terminal(operation, null);
        if (operation == .scan) {
            if (evidence) |e| {
                result.* = .{ .energy_scan_done = e.peak };
            } else {
                result.* = .{ .energy_scan_failed = error.Aborted };
            }
        } else {
            result.* = .{ .cca_done = if (evidence) |e| e.clear else error.Aborted };
        }
        out.add(.{ .publish_result = result.* });
        self.measurement = null;
        self.finish_wait(out);
        self.phase = .I;
    }

    fn measure(self: *State, out: *Actions, bits: Bits, evidence: *const Evidence, mode: Settlement) linksection(".iram1.esp154") void {
        const stopped = mode == .stopped or mode == .uncertain;
        const disposition = if (bits.rx_abort) abort.classify(.measurement, evidence.rx_reason, stopped) else null;
        if (disposition == .fault) return self.fault(out, .producer_revocation);
        if (bits.ed_end and disposition != .aborted) return self.finish_measurement(out, evidence);
        if (disposition != null) self.finish_measurement(out, null);
    }

    pub fn note_park_cutoff(self: *State, now: u64, deadline: u64) linksection(".iram1.esp154") void {
        if (!parking_enabled or !bench_diagnostics or self.lifecycle.timeout != null) return;
        self.lifecycle.timeout = .{ .site = .park_cutoff, .phase = self.phase, .role = null, .arm = self.arm, .now = now, .target = deadline };
    }

    inline fn note_timeout(self: *State, site: @FieldType(Timeout, "site")) void {
        self.note_timeout_at(site, self.phase, self.timers[@backingInt(Timer.terminal)]);
    }

    inline fn note_timeout_at(self: *State, site: @FieldType(Timeout, "site"), phase: Phase, timer: Compare) void {
        if (!parking_enabled or !bench_diagnostics or self.lifecycle.first_timeout != null) return;
        self.lifecycle.first_timeout = .{
            .site = site,
            .phase = phase,
            .role = timer.role,
            .arm = self.arm,
            .now = self.now,
            .target = timer.target,
        };
    }

    fn fault(self: *State, out: *Actions, reason: Radio.FaultReason) linksection(".iram1.esp154") void {
        self.record_fault(out, reason);
        out.add(.reset);
    }

    inline fn record_fault(self: *State, out: *Actions, reason: Radio.FaultReason) void {
        const waiting_for_ack = self.phase == .W;
        self.dispatch_fault = true;
        self.applying_settings = null;
        self.queue.record_fault(reason);
        self.wake = true;
        self.recovering = true;
        // Reset now owns producer retirement. Publishing fault results
        // must not schedule another STOP, even inside final settlement.
        self.checking_retirement = false;
        self.retiring = null;
        self.retiring_rx_unowed_ack = false;
        self.retiring_rx_rejected = false;
        self.retry_transmit = false;
        if (self.retiring_data) |slot| self.queue.slots[slot] = .quarantined;
        if (self.retiring_peer) |slot| self.queue.slots[slot] = .quarantined;
        self.retiring_data = null;
        self.retiring_peer = null;
        self.source_pending = false;
        self.discard_requests(out);
        self.retire_hold(out);
        self.timer_stop(out, .continuation);
        self.timer_stop(out, .terminal);
        if (self.data) |data| {
            if (data.saved != null) {
                self.publish_rx(out, false);
                // The DMA slot remains pinned until reset retirement is known.
            } else {
                if (data.owned) {
                    self.queue.push(null, null).* = .{ .rx_error = .aborted };
                    out.add(.{ .publish_result = .rx_error });
                }
                self.release_data(out, true);
            }
        }
        if (self.tx != null) self.finish_tx(out, if (waiting_for_ack) .no_ack else .failed, null);
        if (self.measurement != null) self.finish_measurement(out, null);
        self.queue.invalidate_new_timestamps();
        self.phase = .D;
        out.add(.isolate);
    }

    pub fn reset_result(self: *State, verified: bool) linksection(".iram1.esp154") void {
        if (!self.recovering) return;
        self.recovering = false;
        self.quarantined = !verified;
        if (verified) {
            self.tx_dma_live = false;
            self.own_ack_dma_live = false;
            for (&self.queue.slots) |*slot| if (slot.* == .quarantined) {
                slot.* = .free;
            };
        } else {
            self.queue.record_fault(.interrupt_isolation);
        }
    }

    fn expired(self: *const State, timer: Timer, latched: bool, generation: u32) linksection(".iram1.esp154") bool {
        const compare = self.timers[@backingInt(timer)];
        if (compare.role == null) return false;
        return (latched and generation == compare.generation) or @as(i64, @bitCast(self.now -% compare.target)) >= 0;
    }

    const Guard = packed struct {
        admission: bool,
        tx: bool,
        scan: bool,
        cca: bool,
        receive: bool,
        renewal: bool,
        rssi: bool,
    };

    fn can_admit(self: *const State) linksection(".iram1.esp154") bool {
        return switch (self.phase) {
            .I, .R => !self.rx_owner(),
            else => false,
        } and self.tx == null and self.measurement == null;
    }

    fn guard(self: *const State) linksection(".iram1.esp154") Guard {
        const admissible = self.can_admit();
        const free = self.queue.available(self.data != null);
        return .{
            .admission = admissible,
            .tx = admissible and free >= 2 and self.queue.credits[@backingInt(Operation.tx)] == null,
            .scan = admissible and free >= 1 and self.queue.credits[@backingInt(Operation.scan)] == null,
            .cca = admissible and free >= 1 and self.queue.credits[@backingInt(Operation.cca)] == null,
            .receive = self.phase != .D and self.tx == null and self.measurement == null,
            .renewal = self.response == null or !self.rx_owner(),
            .rssi = (self.phase == .R or self.phase == .B) and self.data != null and self.data.?.settled,
        };
    }

    fn reopen(self: *State, before: Guard, backlog: bool) linksection(".iram1.esp154") void {
        const after = self.guard();
        if (self.phase != .D and
            ((!before.admission and after.admission) or (!before.tx and after.tx) or
                (!before.scan and after.scan) or (!before.cca and after.cca) or
                (!before.receive and after.receive) or (!before.renewal and after.renewal) or
                (!before.rssi and after.rssi)))
            self.wake = true;
        if (!backlog and self.queue.backlog()) self.wake = true;
    }

    /// The executor has already fenced completed DMA. Clear sampled bits
    /// before running any actions that could start or configure another producer.
    fn settle(self: *State, executor: anytype, evidence: *const Evidence, out: *Actions, mode: Settlement, close: ?Close) linksection(".iram1.esp154") Progress {
        self.now = evidence.now;
        if (self.phase == .D) return .none;
        const before = self.guard();
        const backlog = self.queue.backlog();
        defer self.reopen(before, backlog);
        const terminal = self.timers[@backingInt(Timer.terminal)];
        const deadline = self.timers[@backingInt(Timer.continuation)];
        // A verified STOP or a park attempt leaves continuation work to service
        // or to the caller that cancels it. Preserve its wake if it is still armed.
        const preserve_continuation = deadline.role != null and
            (mode == .stopped or (parking_enabled and close == .park));
        const watchdog_due = self.expired(.terminal, evidence.bits.watchdog, evidence.timer1);
        const deadline_due = self.expired(.continuation, evidence.bits.deadline, evidence.timer0);
        const live_evidence = evidence.arm == self.arm;
        const bits = if (live_evidence) evidence.bits else Bits{
            .deadline = evidence.bits.deadline,
            .watchdog = evidence.bits.watchdog,
            .wake = evidence.bits.wake,
        };
        const clear_at = out.len;
        out.add(.{ .clear = .{} });
        if (bits.wake) {
            self.wake_serviced = true;
            self.wake = self.wake or self.source_pending;
            self.source_pending = false;
        }
        const old_phase = self.phase;
        const producer = self.active_producer();
        defer if (parking_enabled and @hasDecl(@TypeOf(executor.*), "note_settlement_fault") and self.dispatch_fault)
            executor.note_settlement_fault(old_phase, mode, close, evidence);
        const final = mode == .stopped or mode == .uncertain;
        const coex = @hasDecl(@TypeOf(executor.*), "coex_recovery") and @TypeOf(executor.*).coex_recovery;
        const tx_break = coex and live_evidence and bits.tx_abort and evidence.tx_reason == 18 and
            (old_phase == .C or old_phase == .T);
        const tx_peer_break = coex and bits.tx_abort and evidence.tx_reason == 7;
        const enters_peer = coex and (old_phase == .C or old_phase == .T) and bits.tx_end and self.tx.?.config.ack_wait_us != 0;
        const data_break = coex and bits.rx_abort and evidence.rx_reason == 7;
        defer if (!final and !tx_break and live_evidence and evidence.quiescent and !self.dispatch_fault) {
            if (!coex or self.tx == null) self.tx_dma_live = false;
            self.own_ack_dma_live = false;
        };
        self.checking_retirement = final or tx_break or (live_evidence and !evidence.quiescent);
        defer self.checking_retirement = false;
        var deferred_fault = evidence.failure;
        var timeout_site: if (parking_enabled) @FieldType(Timeout, "site") else void =
            if (parking_enabled) .stop_unverified else {};
        if (mode == .uncertain) deferred_fault = .radio_timeout;
        if (live_evidence and (mode == .stopped or mode == .uncertain)) {
            if (self.retiring) |stop| {
                if (stop == .own_ack and (bits.rx_sfd or bits.rx_end)) {
                    deferred_fault = .radio_timeout;
                    if (parking_enabled) timeout_site = .successor_during_ack_retirement;
                } else if (!(coex and valid_coex_retiring_abort(stop, bits, evidence, enters_peer)) and
                    self.invalid_retiring_abort(stop, evidence, mode == .stopped, close))
                    deferred_fault = .producer_revocation;
            }
        }
        const data_lost = coex and bits.rx_abort and evidence.rx_reason == 7 and (old_phase == .R or old_phase == .B);
        const wrong_tx_source = coex and bits.tx_abort and (evidence.tx_reason == 7 or evidence.tx_reason == 18) and switch (old_phase) {
            .R, .B, .A, .M => true,
            else => false,
        };
        if (wrong_tx_source) deferred_fault = .producer_revocation;
        const listen_reject = !final and reject_without_completion(bits, evidence.rx_reason);
        const data_busy = !data_lost and ((live_evidence and evidence.rx_owned) or old_phase == .A or
            (!listen_reject and (self.rx_owner() or bits.rx_sfd or bits.rx_end)));
        const ack_loss = bits.rx_abort and (evidence.rx_reason == 16 or evidence.rx_reason == 18);
        const ack_stop = bits.rx_abort and evidence.rx_reason == abort.tx_ack_stop;
        if (coex and @hasDecl(@TypeOf(executor.*), "note_coex_loss")) {
            if (data_lost or (data_break and old_phase == .A)) executor.note_coex_loss(.data, evidence.now);
            if (bits.rx_abort and evidence.rx_reason == 18 and (old_phase == .A or
                ((old_phase == .R or old_phase == .B) and bits.rx_end and evidence.rx_dma_finished)))
                executor.note_coex_loss(.own_ack, evidence.now);
            if (tx_break) executor.note_coex_loss(.tx, evidence.now);
            if (tx_peer_break and (old_phase == .W or enters_peer)) executor.note_coex_loss(.peer_ack, evidence.now);
            if (bits.rx_abort and evidence.rx_reason == 26 and old_phase == .M) executor.note_coex_loss(.ed, evidence.now);
        }
        if (observe_probes and @hasDecl(@TypeOf(executor.*), "note_crc_reject") and live_evidence) {
            if ((old_phase == .R or old_phase == .B or old_phase == .A) and
                bits.rx_abort and evidence.rx_reason == abort.crc_error)
                executor.note_crc_reject(.data);
            if ((old_phase == .W or ((old_phase == .C or old_phase == .T) and bits.tx_end and
                self.tx.?.config.ack_wait_us != 0)) and bits.tx_abort and evidence.tx_reason == abort.crc_error)
                executor.note_crc_reject(.peer_ack);
        }
        if (live_evidence) switch (old_phase) {
            .R, .B => data_rx: {
                if (wrong_tx_source) break :data_rx;
                if (self.data) |*data| {
                    // The original SFD was already cleared. A new one with
                    // RX_DONE and an ACK terminal makes this DMA ambiguous.
                    // Before STOP, even a frame without an ACK terminal
                    // could seed the unowed-ACK retirement marker here.
                    const disposition = if (bits.rx_abort) abort.classify(.data, evidence.rx_reason, false) else null;
                    const rx_rejected = disposition == .reject or disposition == .listen;
                    const may_retire_unowed_ack = !final and !rx_rejected and self.checking_retirement and !self.arm_settings().filter.promiscuous;
                    const retiring_reject = !final and bits.rx_abort and (rx_rejected or evidence.rx_reason == 1);
                    const ambiguous = if (retiring_reject)
                        bits.rx_end or bits.our_ack
                    else
                        bits.rx_end and (bits.our_ack or ack_loss or ack_stop or may_retire_unowed_ack);
                    if (!listen_reject and data.sfd != null and bits.rx_sfd and ambiguous) {
                        if (parking_enabled) self.note_timeout(.ambiguous_rx_dma);
                        self.fault(out, .radio_timeout);
                        break :data_rx;
                    }
                    if (evidence.settled) {
                        data.settled = true;
                        self.rssi_sample = evidence.rssi;
                    }
                }
                const current_arm = self.data != null;
                self.finish_data(out, bits, evidence, mode);
                // Only a live break of the current arm outside Close's final
                // snapshot owes a hold. Stale or retired-arm evidence does not.
                if (data_lost and current_arm and !final and self.data == null and self.phase != .D)
                    self.hold.pending = true;
                if (self.phase == .A) {
                    var ack_bits = bits;
                    ack_bits.rx_abort = bits.rx_abort and (evidence.rx_reason == 1 or evidence.rx_reason >= 16);
                    self.finish_own_ack(out, ack_bits, evidence, mode);
                }
            },
            .A => {
                if (bits.rx_sfd or bits.rx_end) {
                    // Once the successor has reached RX_DONE, the ACK latch
                    // could belong to either frame, regardless of abort reason.
                    if (parking_enabled) self.note_timeout(.successor_during_ack);
                    self.publish_rx(out, bits.our_ack and !bits.rx_end and !ack_loss);
                    self.fault(out, .radio_timeout);
                } else if (data_break) {
                    var ack_bits = bits;
                    ack_bits.rx_abort = false;
                    self.finish_own_ack(out, ack_bits, evidence, mode);
                } else self.finish_own_ack(out, bits, evidence, mode);
            },
            .C, .T, .W => {
                if (coex and tx_break) {
                    executor.note_coex_break();
                    if (bits.tx_sfd or evidence.tx_on_air or self.tx.?.seen_on_air)
                        self.tx_started(out, if (bits.tx_sfd) self.now else null);
                    if (observe_probes) self.tx.?.cause = .tx_coex;
                    self.finish_tx(out, .failed, null);
                    if (bits.rx_abort or bits.peer_ack or bits.rx_sfd) deferred_fault = .producer_revocation;
                } else if (tx_peer_break) {
                    // Peer loss suppresses its companion ACK without granting
                    // a new deadline or retry until this producer retires.
                    if (observe_probes) self.tx.?.cause = .peer_ack_coex;
                    self.sender(out, bits, evidence, mode, close, &deferred_fault, true);
                } else {
                    self.sender(out, bits, evidence, mode, close, &deferred_fault, false);
                }
            },
            .M => if (!wrong_tx_source) self.measure(out, bits, evidence, mode),
            .I, .D => {},
        };
        // Settle terminals owed by the handoff while its DMA is still pinned.
        if (final and self.phase != .D) {
            if (self.measurement != null) self.finish_measurement(out, null);
            if (self.tx != null and self.phase == .W and !self.retry_transmit) {
                const watchdog_retired = close == .peer_timeout and mode == .stopped and deferred_fault == null;
                if (parking_enabled and observe_probes) {
                    if ((watchdog_retired or (mode == .stopped and evidence.software_peer_timeout)) and
                        deferred_fault == null and self.tx.?.cause == null)
                        self.tx.?.cause = .peer_ack_watchdog;
                }
                self.no_ack(out, watchdog_retired);
            } else if (self.tx != null and mode == .stopped and deferred_fault == null and
                (self.data == null or self.data.?.saved == null))
            {
                if (self.backoff_exhausted)
                    self.finish_tx(out, .channel_access_failure, null)
                else if (close == .cancel or (parking_enabled and close == .park))
                    self.finish_tx(out, .aborted, null);
            }
        }
        if (self.checking_retirement and self.phase != .D and self.retiring == null) {
            self.retiring = switch (old_phase) {
                .R, .B => if (self.data == null) producer else null,
                .C => if (self.phase == .B) producer else null,
                .M => if (self.measurement == null) producer else null,
                else => null,
            };
        }
        var clear_mask: u16 = @bitCast(evidence.bits);
        for (evidence.retired) |retired| clear_mask |= @bitCast(retired.bits);
        var clear: Bits = @bitCast(clear_mask);
        if (preserve_continuation) clear.deadline = false;
        out.items[clear_at] = .{ .clear = clear };
        if (self.phase == .D) return .none;
        if (deferred_fault) |reason| {
            if (parking_enabled and bench_diagnostics and reason == .radio_timeout and (mode == .uncertain or timeout_site != .stop_unverified))
                self.note_timeout_at(timeout_site, old_phase, if (mode == .uncertain) .{ .role = .stop, .target = self.lifecycle.stop_wait_target } else terminal);
            self.fault(out, reason);
            return .none;
        }
        if (mode == .stopped) return .none;
        // The hold is the one TIMER1 role that is not a terminal wait. Its
        // compare restarts RX and never faults missing progress.
        const hold_due = watchdog_due and terminal.role == .rx_hold;
        if (!hold_due and watchdog_due and self.timers[@backingInt(Timer.terminal)].role != null and
            self.timers[@backingInt(Timer.terminal)].generation == terminal.generation)
        {
            // Peer RX can remain active without latching RX_ACK_TIMEOUT.
            // Retire the producer before resolving no-ACK or retrying.
            if (self.phase == .W and terminal.role == .peer and evidence.software_peer_timeout) {
                self.peer_watchdog_due = true;
                if (parking_enabled and @hasDecl(@TypeOf(executor.*), "note_peer_expiry"))
                    executor.note_peer_expiry(self.arm, self.now, terminal.target);
                return .peer_timeout;
            }
            if (parking_enabled) self.note_timeout(.terminal_watchdog);
            self.fault(out, .radio_timeout);
            return .none;
        }
        if (preserve_continuation) {
            // Park leaves TIMER0 to its caller. Consume the cleared hold
            // compare here so its restart is not lost.
            self.consume_hold(out, hold_due, terminal.generation);
            return .none;
        }
        // Settle TIMER0 before a hold compare in the same snapshot.
        var progress: Progress = .none;
        if (deadline_due and deadline.role == .response and self.response != null) {
            self.retire_window(out, true);
            if (self.data != null and !data_busy) progress = .response_expired;
        } else if (deadline_due and deadline.role == .slot and self.tx != null and
            self.timers[@backingInt(Timer.continuation)].generation == deadline.generation)
        {
            self.timer_stop(out, .continuation);
            // The slot assessment arms its own TIMER1 role.
            self.retire_hold(out);
            if (data_busy) self.software_busy_slot(executor, out) else progress = .slot;
        }
        self.consume_hold(out, hold_due, terminal.generation);
        return progress;
    }

    /// Apply a due hold compare to the settled state. A compare whose hold
    /// was retired, or whose generation was replaced, is stale.
    fn consume_hold(self: *State, out: *Actions, due: bool, generation: u32) linksection(".iram1.esp154") void {
        const compare = self.timers[@backingInt(Timer.terminal)];
        if (!due or compare.role != .rx_hold or compare.generation != generation) return;
        self.timer_stop(out, .terminal);
        self.hold.restart_owed = true;
    }

    fn flush(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") void {
        if (out.len == 0) return;
        for (out.slice()) |*action| switch (action.*) {
            .clear_stale => {
                self.tx_dma_live = false;
                self.own_ack_dma_live = false;
            },
            .install_tx_dma => self.tx_dma_live = true,
            .install_own_ack_dma => self.own_ack_dma_live = true,
            .isolate => self.producer_mask = .{},
            else => {},
        };
        executor.apply(self, out.slice());
        out.len = 0;
        if (parking_enabled and @hasDecl(@TypeOf(executor.*), "take_expired_response_start") and
            executor.take_expired_response_start())
        {
            // RX_START was suppressed, so the DMA slot never became live.
            self.release_data(out, false);
            self.retire_window(out, true);
            self.resume_rx(executor, out);
            self.flush(executor, out);
        }
        if (parking_enabled and @hasDecl(@TypeOf(executor.*), "rearm_failed") and self.phase != .D) {
            if (executor.rearm_failed()) {
                self.fault(out, .producer_revocation);
                self.flush(executor, out);
            }
        }
    }

    fn resume_listening(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") void {
        if (!parking_enabled or !parked(executor)) self.resume_rx(executor, out);
        self.flush(executor, out);
    }

    fn settle_live(self: *State, executor: anytype, out: *Actions, kind: Read, rearm: bool) linksection(".iram1.esp154") void {
        if (self.phase == .D) return;
        const evidence = executor.read(self, kind);
        const progress = self.settle(executor, &evidence, out, if (rearm) .live else .drain, null);
        self.flush(executor, out);
        if (self.retiring != null and self.handoff(executor, out, if (rearm) .retire else .cancel) == .fault) return;
        if (progress == .peer_timeout and self.handoff(executor, out, if (rearm) .peer_timeout else .cancel) == .fault) return;
        if (rearm) switch (progress) {
            .none, .peer_timeout => {},
            .response_expired => _ = self.handoff(executor, out, .quiet),
            .slot => switch (self.handoff(executor, out, .quiet)) {
                .retired => self.launch_tx(out),
                .busy => if (self.tx != null) self.software_busy_slot(executor, out),
                .fault => {},
            },
        };
        if (rearm and progress != .response_expired and (self.phase == .R or self.phase == .B)) {
            if (self.data) |data| {
                // Pending work survives a guard that sampled a frame as busy.
                const expired_response = data.origin == .response and self.response == null;
                if (!data.owned and (data.settings_pin != self.settings_index or expired_response or self.backoff_exhausted)) {
                    if (self.handoff(executor, out, .quiet) == .fault) return;
                }
            }
        }
        if (rearm) self.resume_listening(executor, out) else self.flush(executor, out);
    }

    fn valid_coex_retiring_abort(stop: Stop, bits: Bits, evidence: *const Evidence, enters_peer: bool) linksection(".iram1.esp154") bool {
        if (bits.tx_abort and !bits.rx_abort) {
            const sender_stop = stop == .tx or stop == .cca_tx;
            return (evidence.tx_reason == 18 and sender_stop) or
                (evidence.tx_reason == 7 and (stop == .peer or (sender_stop and enters_peer)));
        }
        if (!bits.rx_abort or bits.tx_abort) return false;
        return (evidence.rx_reason == 7 and stop == .own_ack) or
            (evidence.rx_reason == 18 and stop == .rx and bits.rx_end and evidence.rx_dma_finished);
    }

    fn invalid_retiring_abort(self: *const State, stop: Stop, evidence: *const Evidence, verified: bool, close: ?Close) linksection(".iram1.esp154") bool {
        // The pending assessment still owns phase C. Sender settlement
        // classifies both abort sources and preserves any newly proven start.
        if (stop == .cca_tx and self.tx != null and self.tx.?.cca_outcome != null) return false;
        // The MAC can start a legacy ACK for a frame software did not
        // accept. RX_DONE or ACK_TX_DONE can prove that path even when a
        // data abort suppresses delivery. Keep the departing DMA pinned.
        if (stop == .rx and verified and self.retiring_rx_unowed_ack and evidence.bits.rx_abort and
            !evidence.bits.rx_sfd and !evidence.bits.rx_end and
            (evidence.rx_reason == abort.tx_ack_stop or abort.classify(.own_ack, evidence.rx_reason, true) == .lost_ack))
            return false;
        // The frame after a rejected one can finish before STOP. Software has
        // released the arm, so the stopped ACK leaves its sender to retry.
        if (stop == .rx and verified and self.retiring_rx_rejected and evidence.bits.rx_abort and
            evidence.bits.rx_end and !evidence.bits.rx_sfd and !evidence.bits.our_ack and
            evidence.rx_reason == abort.tx_ack_stop)
            return false;
        const arm: abort.Arm = switch (stop) {
            .rx => .data,
            .own_ack => if (evidence.rx_reason == 1) .data else .own_ack,
            .cca_tx, .tx => .sender,
            .peer => .peer,
            .scan, .cca => .measurement,
        };
        const tx_reason = arm == .sender or arm == .peer;
        if (tx_reason and evidence.bits.rx_abort) return true;
        if (arm == .peer and verified and self.phase == .W and
            (close == .peer_timeout or evidence.software_peer_timeout) and evidence.tx_reason == abort.tx_stop)
            return false;
        const present = if (tx_reason) evidence.bits.tx_abort else evidence.bits.rx_abort;
        const reason = if (tx_reason) evidence.tx_reason else evidence.rx_reason;
        return present and (abort.classify(arm, reason, true) == .fault or
            (arm == .sender and (reason == 24 or reason == 25) and (stop == .tx or self.cca_conflicts(evidence.bits, evidence))));
    }

    fn active_producer(self: *const State) linksection(".iram1.esp154") ?Stop {
        return switch (self.phase) {
            .R, .B => if (self.data != null) .rx else null,
            .A => .own_ack,
            .C => .cca_tx,
            .T => .tx,
            .W => .peer,
            .M => if (self.measurement.?.operation == .scan) .scan else .cca,
            .D, .I => null,
        };
    }

    /// Complete one handoff under the caller's mask. wait_stop reads process
    /// status alone. The sole event read after the command is the final snapshot.
    /// wait_ack services the existing ACK deadline with rearm suppressed.
    fn handoff(self: *State, executor: anytype, out: *Actions, close: Close) linksection(".iram1.esp154") Handoff {
        const quiet = close == .quiet;
        const parking = parking_enabled and @hasDecl(@TypeOf(executor.*), "park_rx_stop") and close == .park;
        const cutoff: ?u64 = if (parking_enabled and @hasDecl(@TypeOf(executor.*), "park_deadline"))
            executor.park_deadline()
        else
            null;
        var producer = self.retiring orelse self.active_producer() orelse return .retired;
        if (@hasDecl(@TypeOf(executor.*), "note_close")) executor.note_close(self.arm, producer, quiet);
        var guard_busy = false;
        var stop_target = executor.clock() +% synchronous_stop_us;
        const departure = self.phase;
        if (parking_enabled) if (cutoff) |end| {
            stop_target = earlier(stop_target, end);
        };
        if (self.retiring == null and self.data != null and self.phase != .A) {
            var guard_evidence = executor.read(self, .guard);
            const bits = guard_evidence.bits;
            const live = guard_evidence.arm == self.arm;
            const rejected = live and reject_without_completion(bits, guard_evidence.rx_reason);
            const exchange = live and (bits.rx_end or bits.our_ack or
                ((quiet or parking) and (guard_evidence.rx_owned or bits.rx_sfd)));
            if (guard_evidence.failure != null or exchange or (live and bits.rx_abort)) {
                // The ownership sample preceded the reject latch.
                if (rejected) guard_evidence.rx_owned = false;
                const progress = self.settle(executor, &guard_evidence, out, .drain, if (parking) .park else null);
                // A caller launching TX has already consumed the slot.
                if (progress == .slot and self.tx != null and close != .cancel)
                    self.timer_arm(out, .continuation, .slot, 1);
                self.flush(executor, out);
                if (self.dispatch_fault) return .fault;
                const busy = exchange and !rejected;
                guard_busy = quiet and busy;
                if (self.retiring) |retiring| {
                    producer = retiring;
                } else {
                    if (guard_busy) return .busy;
                    if (self.data == null) return .retired;
                    if (parking and busy and self.phase != .A) return .busy;
                }
            } else {
                self.now = guard_evidence.now;
                const response_due = !parking and self.response != null and
                    self.expired(.continuation, bits.deadline, guard_evidence.timer0);
                if (response_due) self.retire_window(out, true);
            }
        }
        if (self.phase == .A) {
            if (quiet) return .busy;
            const ack_deadline = self.timers[@backingInt(Timer.terminal)].target;
            const ack_target = if (parking_enabled and cutoff != null) earlier(ack_deadline, cutoff.?) else ack_deadline;
            const evidence = executor.wait_ack(self, ack_target);
            _ = self.settle(executor, &evidence, out, .drain, if (parking) .park else null);
            self.flush(executor, out);
            if (self.phase == .A) {
                if (cutoff) |end| {
                    if (!before_cutoff(self.now, end)) self.note_park_cutoff(self.now, end);
                }
                if (parking_enabled) self.note_timeout_at(.ack_drain, self.phase, .{ .role = .own_ack, .target = ack_target });
                self.fault(out, .radio_timeout);
                self.flush(executor, out);
            }
            if (self.dispatch_fault) return .fault;
            producer = self.retiring orelse return .retired;
            stop_target = executor.clock() +% synchronous_stop_us;
            if (parking_enabled) if (cutoff) |end| {
                stop_target = earlier(stop_target, end);
            };
        }
        const terminal_sample = self.now;
        if (@hasDecl(@TypeOf(executor.*), "bench_note_terminal"))
            executor.bench_note_terminal(self.timers[@backingInt(Timer.terminal)].target);
        self.now = executor.clock();
        const remaining: i64 = @bitCast(stop_target -% self.now);
        if (remaining <= 0) {
            if (parking) return .busy;
            if (parking_enabled) self.note_timeout_at(.stop_budget, self.phase, .{ .role = .stop, .target = stop_target });
            self.fault(out, .radio_timeout);
            self.flush(executor, out);
            return .fault;
        }
        const guarded_stop = parking and (producer == .rx or producer == .own_ack);
        const peer_timer = self.timers[@backingInt(Timer.terminal)];
        const sample_peer_stop = producer == .peer and peer_timer.role == .peer;
        var stop_issued_at: u64 = undefined;
        if (!guarded_stop) {
            self.timer_arm(out, .terminal, .stop, @intCast(remaining));
            out.add(.{ .stop = .{
                .producer = producer,
                .issued_at = if (sample_peer_stop) &stop_issued_at else null,
            } });
            self.flush(executor, out);
        }
        const watchdog_due = producer == .peer and
            (self.peer_watchdog_due or (sample_peer_stop and !before_cutoff(stop_issued_at, peer_timer.target)));
        if (producer == .peer) self.peer_watchdog_due = false;
        const command_late = !guarded_stop and producer == .own_ack and
            executor.clock() -% terminal_sample >= ack_stop_budget_us - ack_stop_irq_entry_budget_us;
        const wait_target = if (parking_enabled and @hasDecl(@TypeOf(executor.*), "park_rx_stop") and guarded_stop)
            executor.park_rx_stop(stop_target) orelse return .busy
        else
            self.timers[@backingInt(Timer.terminal)].target;
        const verified = executor.wait_stop(self, wait_target);
        if (guarded_stop) self.timer_stop(out, .terminal);
        var final = executor.read(self, .final);
        // Preserve watchdog precedence after STOP replaces the compare,
        // independently of whether the caller permits a retry or a new arm.
        final.software_peer_timeout = watchdog_due;
        const finished_at = if (parking_enabled) executor.clock() else 0;
        const timely = !parking or before_cutoff(finished_at, stop_target);
        if (cutoff) |end| {
            if (!before_cutoff(finished_at, end)) self.note_park_cutoff(finished_at, end);
        }
        if (parking_enabled and bench_diagnostics and (!verified or command_late or !timely)) {
            self.lifecycle.stop_wait_target = if (command_late)
                terminal_sample +% (ack_stop_budget_us - ack_stop_irq_entry_budget_us)
            else if (!verified) wait_target else stop_target;
            self.lifecycle.stop_timeout = .{ .inactive_verified = verified, .command_late = command_late, .within_cutoff = timely };
        }
        _ = self.settle(executor, &final, out, if (verified and !command_late and timely) .stopped else .uncertain, close);
        self.flush(executor, out);
        if (self.dispatch_fault) return .fault;
        if (self.data != null and self.data.?.saved != null) {
            self.fault(out, .producer_revocation);
            self.flush(executor, out);
            return .fault;
        }
        self.timer_stop(out, .terminal);
        if (@hasDecl(@TypeOf(executor.*), "coex_recovery") and @TypeOf(executor.*).coex_recovery) {
            self.flush(executor, out);
            if (!executor.recover_coex_break(self, stop_target, close == .cancel or (parking_enabled and close == .park))) {
                self.fault(out, .producer_revocation);
                self.flush(executor, out);
                return .fault;
            }
        }
        out.add(.clear_stale);
        self.flush(executor, out);
        self.retiring = null;
        self.retiring_rx_unowed_ack = false;
        self.retiring_rx_rejected = false;
        if (self.retiring_data) |slot| {
            self.queue.slots[slot] = .free;
            out.add(.{ .release_rx = slot });
            self.retiring_data = null;
        }
        if (self.retiring_peer) |slot| {
            self.queue.slots[slot] = .free;
            self.retiring_peer = null;
        }
        if (self.data != null) {
            self.release_data(out, false);
            self.phase = if (departure == .B) .B else .R;
        }
        return if (guard_busy) .busy else .retired;
    }

    inline fn parked(executor: anytype) bool {
        return parking_enabled and @hasDecl(@TypeOf(executor.*), "is_parked") and executor.is_parked();
    }

    inline fn before_cutoff(now: u64, cutoff: u64) bool {
        return @as(i64, @bitCast(now -% cutoff)) < 0;
    }

    fn earlier(a: u64, b: u64) linksection(".iram1.esp154") u64 {
        return if (before_cutoff(a, b)) a else b;
    }

    pub fn begin_peer_park(self: *State) void {
        self.lifecycle.defer_notify = true;
    }

    /// Publish pending notifications only after the final cutoff check and
    /// after any fault isolation. A queued RX or TX result remains intact.
    pub noinline fn end_peer_park(self: *State) void {
        if (!self.lifecycle.defer_notify) return;
        self.lifecycle.defer_notify = false;
        const notify = self.notification() orelse return;
        if (!self.wake) return;
        self.source_pending = false;
        self.wake = false;
        notify.call(notify.context);
    }

    /// A disabled MAC may still hold its RF lease after an ISR reset.
    /// Only foreground cleanup can make it available for a cold peer reset.
    pub fn needs_peer_park(self: *const State, rf_enabled: bool) error{Busy}!bool {
        self.require_peer_retirement();
        if (self.phase == .D and rf_enabled) return error.Busy;
        return self.phase != .D;
    }

    pub fn require_peer_retirement(self: *const State) void {
        if (self.recovering or self.quarantined) @panic("shared radio 802.15.4 park retirement failed");
    }

    pub fn restore_peer_park(self: *State, executor: anytype) void {
        self.resume_park(executor) catch {
            if (comptime @hasDecl(@typeInfo(@TypeOf(executor)).pointer.child, "restore_backstop_passed")) {
                if (executor.restore_backstop_passed()) @panic("shared radio 802.15.4 rearm backstop passed");
            }
            @panic("shared radio 802.15.4 rearm failed");
        };
    }

    /// Called with the executor masked. A refused park issues no shared reset.
    pub fn park(self: *State, executor: anytype, deadline: u64) linksection(".iram1.esp154") Radio.Error!Cutoff {
        if (self.quarantined or self.recovering) return error.HardwareFault;
        if (self.phase == .D) return (try executor.sample_park()).unit0;
        self.begin_dispatch();
        var out: Actions = .{};
        defer self.complete_dispatch(executor, &out);
        executor.set_park_deadline(deadline);
        defer executor.set_park_deadline(null);
        var settled = false;
        defer if (!settled) {
            const now = executor.clock();
            if (!before_cutoff(now, deadline)) self.note_park_cutoff(now, deadline);
        };
        for (0..5) |_| {
            if (!before_cutoff(executor.clock(), deadline)) break;
            const evidence = executor.read(self, .service);
            _ = self.settle(executor, &evidence, &out, .drain, .park);
            self.flush(executor, &out);
            if (self.dispatch_fault) return error.HardwareFault;
            // A bench refusal stands in for the guard on every path,
            // including a retired producer during an RX break hold.
            const refused = if (comptime @hasDecl(@TypeOf(executor.*), "take_park_refusal"))
                executor.take_park_refusal()
            else
                false;
            switch (if (refused) Handoff.busy else self.handoff(executor, &out, .park)) {
                .fault => return error.HardwareFault,
                .busy => {
                    if (self.phase != .A) executor.wait_park_progress(earlier(deadline, executor.clock() +% 1_000));
                    if (@as(i64, @bitCast(executor.clock() -% deadline)) >= 0) break;
                },
                .retired => {
                    // Bench evidence: this park met an RX break hold, so it
                    // retired with no RX END guard.
                    if (bench_diagnostics and self.in_rx_break_hold())
                        executor.note_park_hold_retired();
                    if (self.tx != null) self.finish_tx(&out, if (self.phase == .W) .no_ack else .aborted, null);
                    if (self.measurement != null) self.finish_measurement(&out, null);
                    const response = self.timers[@backingInt(Timer.continuation)];
                    // Park discards the hold with the arm's timer identity.
                    // Restore arms fresh RX for the retained intent.
                    self.retire_hold(&out);
                    self.timer_stop(&out, .continuation);
                    self.timer_stop(&out, .terminal);
                    if (self.response != null) self.timers[@backingInt(Timer.continuation)] = response;
                    self.phase = .I;
                    executor.set_parked(true);
                    self.source_pending = false;
                    out.add(.isolate);
                    self.flush(executor, &out);
                    const retired = executor.park_retired();
                    const isolated_at = try executor.sample_park();
                    if (!retired or !before_cutoff(isolated_at.us, deadline)) {
                        self.now = isolated_at.us;
                        return error.HardwareFault;
                    }
                    settled = true;
                    return isolated_at.unit0;
                },
            }
        }
        const arm = self.arm;
        self.resume_listening(executor, &out);
        if (self.arm != arm) self.verify_start(executor, &out);
        return if (self.dispatch_fault) error.HardwareFault else error.Busy;
    }

    /// Shared reset bench, under the executor mask before the park: wait
    /// until `deadline` for the owed stimulus to make its ACK owed (phase A),
    /// servicing the MAC as its interrupt would. The MAC wait wakes only on
    /// RX END, own ACK or RX abort, so each wait also ends at a running RX
    /// break hold's compare: the hold then restarts RX `rx_hold_us` after
    /// its break, inside the wait, as it does outside the mask. A frame the
    /// arm owns at the deadline is waited out to its RX END, bounded by its
    /// RX watchdog, so its ACK becomes owed here and not in the park.
    pub fn bench_wait_owed_ack(self: *State, executor: anytype, deadline: u64) OwedWait {
        const start = executor.clock();
        var result: OwedWait = .{ .start_us = start, .end_us = start, .phase = self.phase, .hold_live = false };
        var hold: ?u32 = null;
        while (true) {
            const compare = self.timers[@backingInt(Timer.terminal)];
            if (compare.role == .rx_hold) {
                if (hold != compare.generation) {
                    hold = compare.generation;
                    result.holds +|= 1;
                    if (result.first_hold_us == null) {
                        const began: i64 = @bitCast(compare.target -% rx_hold_us -% start);
                        result.first_hold_us = std.math.lossyCast(i32, began);
                    }
                }
            } else if (hold != null) {
                hold = null;
                if (self.data != null) result.holds_served +|= 1;
            }
            if (self.phase == .A or self.phase == .D or executor.clock_fault) break;
            const now = executor.clock();
            const limit = if (before_cutoff(now, deadline))
                deadline
            else if (self.rx_owner() and compare.role == .rx)
                compare.target
            else
                break;
            if (!before_cutoff(now, limit)) break;
            executor.wait_park_progress(if (compare.role == .rx_hold) earlier(compare.target, limit) else limit);
            self.dispatch_interrupt(executor);
        }
        result.phase = self.phase;
        result.hold_live = self.in_rx_break_hold();
        result.end_us = executor.clock();
        return result;
    }

    pub fn resume_park(self: *State, executor: anytype) linksection(".iram1.esp154") Radio.Error!void {
        if (!executor.is_parked()) return;
        self.begin_dispatch();
        var out: Actions = .{};
        defer self.complete_dispatch(executor, &out);
        out.add(.acquire);
        self.flush(executor, &out);
        self.verify_start(executor, &out);
        if (self.dispatch_fault) return error.HardwareFault;
        self.now = executor.clock();
        if (self.response != null) {
            const compare = &self.timers[@backingInt(Timer.continuation)];
            const remaining: i64 = @bitCast(compare.target -% self.now);
            compare.role = null;
            if (remaining > 0) {
                self.timer_arm(&out, .continuation, .response, @intCast(remaining));
            } else self.retire_window(&out, true);
        }
        executor.set_parked(false);
        self.resume_rx(executor, &out);
        self.flush(executor, &out);
        self.verify_start(executor, &out);
        if (self.dispatch_fault) return error.HardwareFault;
    }

    pub fn response_start_expired(self: *const State, now: u64) bool {
        return self.data != null and self.data.?.origin == .response and
            !before_cutoff(now, self.timers[@backingInt(Timer.continuation)].target);
    }

    fn complete_dispatch(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") void {
        if (parked(executor)) self.wake_serviced = true;
        self.end_dispatch(out);
        self.flush(executor, out);
        if (self.dispatch_fault and self.wake) {
            self.end_dispatch(out);
            self.flush(executor, out);
        }
    }

    fn route(self: *State, out: *Actions, bits: Bits) linksection(".iram1.esp154") void {
        if (@as(u16, @bitCast(bits)) == @as(u16, @bitCast(self.producer_mask))) return;
        self.producer_mask = bits;
        out.add(.{ .event_mask = bits });
    }

    fn end_dispatch(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        // Our ACK keeps the RX routes so late RX evidence can fault the
        // retirement. Sender ACK wait can drop the departing TX routes.
        switch (self.phase) {
            .A => self.route(out, hw_events.rx),
            .W => self.route(out, hw_events.peer),
            .I => self.route(out, .{}),
            .R, .B => if (self.data == null) self.route(out, .{}),
            else => {},
        }
        if (parking_enabled and self.lifecycle.defer_notify) return;
        if (!self.wake or self.notification() == null) return;
        if (self.phase == .D or self.wake_serviced) {
            self.source_pending = false;
            self.wake = false;
            out.add(.deliver_wake);
        } else if (!self.source_pending) {
            self.source_pending = true;
            out.add(.pend_wake);
        }
    }

    fn read_rssi(self: *const State) Reply {
        return switch (self.phase) {
            .R, .B => if (self.data != null and self.data.?.settled)
                .{ .sample = self.rssi_sample }
            else
                .{ .failure = error.InvalidState },
            .A => .{ .failure = error.Busy },
            else => .{ .failure = error.InvalidState },
        };
    }

    fn new_request(self: *State, channel: u8) Request {
        self.next_sequence +%= 1;
        return .{ .channel = channel, .sequence = self.next_sequence };
    }

    fn receive(self: *State, executor: anytype, out: *Actions, channel: u8) Radio.Error!void {
        if (self.tx != null or self.measurement != null) return error.Busy;
        if (!wire.channel_valid(channel)) return error.InvalidArgument;
        if (self.response) |response| {
            if (channel == response or (self.explicit != null and self.explicit.?.channel == channel)) {
                if (channel != response and (self.rx_owner() or self.phase == .A)) return error.Busy;
                self.deferred = self.new_request(channel);
                return;
            }
        }
        const same_arm = if (self.data) |data| data.channel == channel and
            (data.origin == .ordinary or (data.origin == .response and self.response == null)) else false;
        if (self.phase == .A and !(same_arm and self.data.?.origin == .response)) return error.Busy;
        if (!same_arm) {
            switch (self.handoff(executor, out, .quiet)) {
                .retired => {},
                .busy => return self.refuse_busy(executor, out),
                .fault => return error.Aborted,
            }
            self.retire_window(out, false);
        }
        self.explicit = self.new_request(channel);
        self.channel = channel;
        self.idle_requested = self.settings().idle;
        const arm = self.arm;
        self.resume_listening(executor, out);
        if (self.arm != arm) self.verify_start(executor, out);
        if (self.dispatch_fault) return error.Aborted;
    }

    fn admission(self: *State, executor: anytype, out: *Actions, operation: Operation, credits: u8) Radio.Error!void {
        if (!self.can_admit() or self.queue.credits[@backingInt(operation)] != null) return error.Busy;
        if (self.queue.available(false) < credits) return error.Busy;
        switch (self.handoff(executor, out, .quiet)) {
            .retired => {},
            .busy => return self.refuse_busy(executor, out),
            .fault => return error.Aborted,
        }
        if (!self.queue.reserve(operation, credits, false)) return self.refuse_busy(executor, out);
        // The admitted producer replaces an RX break hold. Its continuation
        // listens again with no new hold.
        self.retire_hold(out);
        out.add(.{ .reserve_operation = .{ .kind = operation, .credits = credits } });
        self.flush(executor, out);
    }

    fn update_settings(self: *State, executor: anytype, out: *Actions, setting: Setting) Radio.Error!void {
        if (setting == .idle and setting.idle == self.settings().idle) {
            if (!setting.idle or self.data != null) return;
        }
        const pin = if (self.data) |data| data.settings_pin else self.settings_index;
        var candidate: u2 = 0;
        while (candidate == pin or candidate == self.settings_index) candidate += 1;
        const next = &self.generations[candidate];
        next.* = self.settings().*;
        switch (setting) {
            .pan => |pan| next.filter.pan = pan,
            .short => |short| next.filter.short = short,
            .extended => |extended| next.filter.extended = extended,
            .coordinator => |coordinator| next.filter.coordinator = coordinator,
            .promiscuous => |promiscuous| next.filter.promiscuous = promiscuous,
            .idle => |idle| next.idle = idle,
            .power => |power| next.power = power,
            .threshold => |threshold| next.threshold = threshold,
            .match_enabled => |enabled| next.match_enabled = enabled,
            .match_clear => |kind| switch (kind) {
                .short => next.short = @splat(null),
                .extended => next.extended = @splat(null),
            },
            .match_add, .match_remove => |address| switch (address) {
                .short => |short| try update_match(u16, &next.short, short, setting == .match_add),
                .extended => |extended| try update_match([8]u8, &next.extended, extended, setting == .match_add),
            },
        }
        if (self.data != null and !self.rx_owner() and self.phase != .A) {
            if (self.handoff(executor, out, .quiet) == .fault)
                return if (setting.is_void()) {} else error.Aborted;
        }
        if (setting == .idle and !setting.idle) {
            self.explicit = null;
            self.deferred = null;
            self.idle_requested = false;
        } else if (setting == .idle and self.phase != .D) {
            self.idle_requested = true;
        }
        self.applying_settings = candidate;
        const arm = self.arm;
        self.resume_listening(executor, out);
        if (self.arm != arm) self.verify_start(executor, out);
        if (self.dispatch_fault) return if (setting.is_void()) {} else error.Aborted;
        self.settings_index = candidate;
        self.applying_settings = null;
        out.add(.publish_settings);
    }

    /// Refuse a call as Busy after its handoff STOP retired RX. Listening
    /// resumes first, and a restart that fails its start check makes the
    /// refusal Aborted.
    fn refuse_busy(self: *State, executor: anytype, out: *Actions) Radio.Error {
        const arm = self.arm;
        self.resume_listening(executor, out);
        if (self.arm != arm) self.verify_start(executor, out);
        return if (self.dispatch_fault) error.Aborted else error.Busy;
    }

    fn verify_start(self: *State, executor: anytype, out: *Actions) void {
        if (self.phase == .D) return;
        const evidence = executor.read(self, .startup);
        if (evidence.failure) |reason| self.fault(out, reason);
        self.flush(executor, out);
    }

    fn update_match(comptime T: type, entries: *[16]?T, address: T, add: bool) Radio.Error!void {
        var vacant: ?*?T = null;
        for (entries) |*entry| {
            if (entry.*) |existing| {
                if (std.meta.eql(existing, address)) {
                    if (!add) entry.* = null;
                    return;
                }
            } else if (vacant == null) vacant = entry;
        }
        if (!add) return error.NotFound;
        const entry = vacant orelse return error.NoSpace;
        entry.* = address;
    }

    /// One masked dispatch may replay several snapshots before its call.
    pub fn begin_dispatch(self: *State) linksection(".iram1.esp154") void {
        self.peer_watchdog_due = false;
        self.queue.published = 0;
        self.wake_serviced = false;
        self.dispatch_fault = false;
        self.poll_credit = false;
        if (!self.installed) {
            self.set_notification(null);
            self.wake = false;
            self.source_pending = false;
        }
    }

    /// Keep the FIFO head and token until launch evidence settles.
    pub fn prepare_poll(self: *State, executor: anytype, out: *Actions) void {
        self.queue.release_borrow();
        if (self.data != null or (self.phase != .R and self.phase != .B)) return;
        const can_pop = !self.queue.fault.pending and self.queue.overrun_position != 0 and self.queue.len != 0;
        self.poll_credit = can_pop;
        if (can_pop) self.resume_rx(executor, out);
    }

    pub fn entry_refusal(self: *const State, input: *const Call) ?Radio.Error {
        return switch (input.*) {
            .deinit => if (self.queue.backlog()) error.Busy else null,
            .sleep, .receive, .tx, .scan, .cca, .rssi => if (self.phase == .D) error.InvalidState else null,
            else => null,
        };
    }

    fn observes(input: Call) bool {
        return switch (input) {
            .view,
            .init,
            .capabilities,
            .now_us,
            .state,
            .receive_sensitivity,
            .get_promiscuous,
            .get_tx_power,
            .get_cca_threshold,
            .fault_pending,
            .receive_at,
            .bad_fcs,
            => true,
            else => false,
        };
    }

    /// IRQ entry has no foreground call or FIFO borrow to materialize.
    pub fn dispatch_interrupt(self: *State, executor: anytype) linksection(".iram1.esp154") void {
        self.begin_dispatch();
        var out: Actions = .{};
        self.settle_live(executor, &out, .service, true);
        if (parking_enabled) self.complete_dispatch(executor, &out) else {
            self.end_dispatch(&out);
            self.flush(executor, &out);
        }
    }

    pub fn dispatch_association_locked(self: *State, executor: anytype, call: Call, held: ?*@import("../association_episode.zig").State, had_episode: bool) Reply {
        if (held) |pause| {
            if (self.entry_refusal(&call)) |err| return .{ .failure = err };
            switch (call) {
                .tx => |request| return .{ .failure = if (request.timed) error.Unsupported else error.Busy },
                .receive, .scan, .cca => return .{ .failure = error.Busy },
                .rssi => return .{ .failure = if (pause.status.phase == .paused) error.InvalidState else error.Busy },
                .setting => |setting| if (setting == .idle and setting.idle) return .{ .failure = error.Busy },
                else => {},
            }
        }
        if (call == .notify and call.notify != null and had_episode) self.wake = true;
        var unused: ?Radio.Event = null;
        const reply = self.dispatch(executor, &call, &unused);
        if (held) |pause| {
            if (reply == .ok and (call == .sleep or (call == .setting and call.setting == .idle)))
                pause.withdraw_idle();
        }
        return reply;
    }

    /// One complete masked dispatch. The executor supplies observations and
    /// executes ordered actions. No foreground call can suspend a handoff.
    pub fn dispatch(self: *State, executor: anytype, input: ?*const Call, event: *?Radio.Event) Reply {
        event.* = null;
        self.begin_dispatch();
        if (input) |call| if (self.entry_refusal(call)) |err| return .{ .failure = err };
        var out: Actions = .{};
        if (input) |call| {
            if (call.* == .notify and self.installed) {
                self.set_notification(call.notify);
                self.wake = self.wake or self.queue.backlog();
                if (self.notification() == null) self.source_pending = false;
            }
        }
        const sealing = if (input) |call| switch (call.*) {
            .deinit, .disable, .sleep => true,
            else => false,
        } else false;
        if (parking_enabled and parked(executor)) {
            defer self.complete_dispatch(executor, &out);
            if (input) |call| {
                if (observes(call.*) or call.* == .poll or call.* == .notify or
                    (call.* == .setting and call.setting.is_void()))
                {
                    const result = self.call_inner(executor, call, &out, event) catch |err| return .{ .failure = err };
                    self.flush(executor, &out);
                    return result;
                }
            }
            return .{ .failure = error.Busy };
        }
        // A hold compare latched before a call is consumed here. Its restart
        // waits for the call: admission and Close discard it, and receive or
        // settings publish their intent before it.
        self.hold.defer_restart = input != null;
        if (input == null or !observes(input.?.*)) self.settle_live(executor, &out, .service, !sealing);
        if (input != null and !observes(input.?.*))
            self.settle_live(executor, &out, .decision, !sealing);
        self.hold.defer_restart = false;
        var reply: Reply = .ok;
        if (input) |call| {
            if (call.* == .poll) {
                const arm = self.arm;
                self.prepare_poll(executor, &out);
                self.flush(executor, &out);
                if (arm != self.arm) self.settle_live(executor, &out, .service, true);
            }
            reply = self.call_inner(executor, call, &out, event) catch |err| .{ .failure = err };
            // A call that armed nothing leaves the consumed hold's restart owed.
            if (self.hold.restart_owed) self.resume_listening(executor, &out);
        }
        self.flush(executor, &out);
        if (parking_enabled) self.complete_dispatch(executor, &out) else {
            self.end_dispatch(&out);
            self.flush(executor, &out);
        }
        return reply;
    }

    fn verify_isolation(self: *State, executor: anytype, out: *Actions) Radio.Error!void {
        if (executor.isolation_verified()) return;
        self.fault(out, .interrupt_isolation);
        self.flush(executor, out);
        return error.HardwareFault;
    }

    fn call_inner(self: *State, executor: anytype, input: *const Call, out: *Actions, event: *?Radio.Event) Radio.Error!Reply {
        const before = self.guard();
        const backlog = self.queue.backlog();
        defer self.reopen(before, backlog);
        if (self.dispatch_fault) switch (input.*) {
            .enable, .deinit, .disable => return error.HardwareFault,
            .sleep, .receive, .tx, .scan, .cca, .rssi => return error.Aborted,
            .setting => |setting| return if (setting.is_void()) .ok else error.Aborted,
            else => {},
        };
        switch (input.*) {
            .view => return .ok,
            .capabilities => return .{ .capabilities = capabilities },
            .now_us => return .{ .time = if (self.installed) executor.clock() else 0 },
            .state => return .{ .state = self.logical_state() },
            .receive_sensitivity => return .{ .sample = self.sensitivity_dbm },
            .get_promiscuous => return .{ .value = self.installed and self.settings().filter.promiscuous },
            .get_tx_power => return .{ .sample = if (self.installed) self.settings().power else 0 },
            .get_cca_threshold => return .{ .sample = if (self.installed) self.settings().threshold else -75 },
            .fault_pending => return .{ .fault = if (self.installed) self.queue.fault else .{} },
            .receive_at, .bad_fcs => return error.Unsupported,
            .init => |available| {
                if (self.installed or !available) return error.Busy;
                const sensitivity = self.sensitivity_dbm;
                self.* = .{ .installed = true, .sensitivity_dbm = sensitivity };
                return .ok;
            },
            else => {},
        }
        if (!self.installed) return switch (input.*) {
            .poll, .notify, .disable, .deinit => .ok,
            .setting => |setting| if (setting.is_void()) .ok else error.InvalidState,
            else => error.InvalidState,
        };
        switch (input.*) {
            .notify => {},
            .poll => |mode| {
                self.poll_credit = false;
                self.queue.poll(mode != .drain, self.phase != .D, event);
                if (event.*) |*result| switch (result.*) {
                    .rx => |*frame| frame.fcs = wire.fcs(frame.bytes),
                    .tx_done => |*done| if (done.ack) |*frame| {
                        frame.fcs = wire.fcs(frame.bytes);
                    },
                    else => {},
                };
                self.wake = self.wake or self.queue.backlog();
            },
            .enable => |available| {
                if (self.recovering or self.quarantined) return error.HardwareFault;
                if (self.phase != .D) return .ok;
                if (!available) return error.Busy;
                if (parking_enabled) self.lifecycle.ever_enabled = true;
                self.phase = .I;
                out.add(.acquire);
                self.flush(executor, out);
                self.verify_start(executor, out);
                if (self.dispatch_fault) return error.HardwareFault;
            },
            .deinit, .disable, .sleep => {
                if (self.phase == .D) {
                    if (input.* == .sleep) return error.InvalidState;
                    if (input.* == .deinit) {
                        if (self.quarantined or self.recovering) return error.HardwareFault;
                        // Only a never-enabled handle can retain the boot event mask.
                        if (parking_enabled and @hasDecl(@TypeOf(executor.*), "normalize_cold_events") and !self.lifecycle.ever_enabled) {
                            if (!executor.normalize_cold_events()) return error.HardwareFault;
                        }
                        try self.verify_isolation(executor, out);
                        self.installed = false;
                    }
                    return .ok;
                }
                if (self.handoff(executor, out, .cancel) == .fault)
                    return if (input.* == .sleep) error.Aborted else error.HardwareFault;
                self.retire_hold(out);
                self.discard_requests(out);
                self.timer_stop(out, .continuation);
                if (self.tx != null) self.finish_tx(out, if (self.phase == .W) .no_ack else .aborted, null);
                self.phase = .I;
                if (input.* != .sleep) {
                    out.add(.isolate);
                    self.flush(executor, out);
                    try self.verify_isolation(executor, out);
                    self.phase = .D;
                    self.source_pending = false;
                }
                if (input.* == .deinit) {
                    if (self.queue.backlog()) return error.Busy;
                    self.installed = false;
                }
            },
            .receive => |channel| try self.receive(executor, out, channel),
            .rssi => return self.read_rssi(),
            .tx => |request| {
                if (self.phase == .D) return error.InvalidState;
                if (!self.can_admit() or self.queue.credits[@backingInt(Operation.tx)] != null) return error.Busy;
                if (request.timed) return error.Unsupported;
                if (!wire.channel_valid(request.channel) or request.retries > 7 or
                    (request.cca and request.max_backoffs > 5)) return error.InvalidArgument;
                if (request.len > Radio.max_frame_len) return error.InvalidFrame;
                const bytes = self.tx_bytes(request.len);
                try wire.validate_tx(bytes);
                try self.admission(executor, out, .tx, request.retries + 2);
                self.retire_window(out, false);
                self.tx = .{
                    .request = request,
                    .config = .{
                        .chained = request.cca,
                        .channel = request.channel,
                        .power = request.power orelse self.settings().power,
                        .threshold = self.settings().threshold,
                        .cca_mode = .energy,
                        .ack_wait_us = if (wire.ack_requested(bytes)) wire.ack_wait_us(bytes) else 0,
                    },
                };
                self.entropy = if (request.entropy == 0) 1 else request.entropy;
                self.begin_attempt(out);
                const slot = self.timers[@backingInt(Timer.continuation)];
                if (slot.role == .slot and timing.compare_us(executor.clock(), slot.target) == null) {
                    // Admission already retired the old producer. Record the
                    // slot before consuming it so its absolute target survives.
                    self.flush(executor, out);
                    self.timer_stop(out, .continuation);
                    self.now = executor.clock();
                    self.launch_tx(out);
                }
                self.resume_listening(executor, out);
                self.verify_start(executor, out);
            },
            .scan, .cca => {
                if (self.phase == .D) return error.InvalidState;
                if (!self.can_admit()) return error.Busy;
                const prior = self.logical_state();
                const ed = input.* == .scan;
                const duration = if (ed) input.scan.duration else timing.cca_us;
                if ((ed and !wire.channel_valid(input.scan.channel)) or duration == 0 or duration > 65535)
                    return error.InvalidArgument;
                const operation: Operation = if (ed) .scan else .cca;
                try self.admission(executor, out, operation, 1);
                const channel = if (ed) input.scan.channel else self.response orelse
                    (if (self.explicit) |request| request.channel else self.channel);
                self.retire_window(out, false);
                self.measurement = .{
                    .channel = channel,
                    .duration = @intCast(duration),
                    .threshold = self.settings().threshold,
                    .operation = operation,
                    .projection = if (ed) .energy_scan else prior,
                };
                self.launch_measurement(out);
                self.flush(executor, out);
                self.verify_start(executor, out);
            },
            .setting => |setting| try self.update_settings(executor, out, setting),
            else => unreachable,
        }
        return .ok;
    }
};

pub fn release_pair(context: anytype) !void {
    const permit = try context.admit();
    const closed = context.close() catch |err| {
        context.clean_rf();
        return err;
    };
    if (!closed) return;
    context.clean_rf();
    if (context.quarantined()) return error.HardwareFault;
    context.commit(permit);
}

pub const TestMac = struct {
    pub const coex_recovery = parking_enabled;
    now: u64 = 0,
    service: Evidence = .{},
    final: Evidence = .{},
    verified: bool = true,
    reset_verified: bool = true,
    isolated: bool = true,
    stop_count: u32 = 0,
    before_stop_us: u64 = 0,
    after_stop_us: u64 = 0,
    boot_masks: u32 = 0,
    final_reads: u32 = 0,
    stale_clears: u32 = 0,
    recovery_due: bool = false,
    recovery_verified: bool = true,
    recovery_count: u32 = 0,
    recovery_arm: ?u32 = null,
    pinned_at_recovery: bool = false,

    parked: bool = false,
    park_cutoff: ?u64 = null,
    park_deferrals: u8 = 0,
    /// Bench refusals, taken before any handoff as the shared reset bench does.
    park_refusals: u8 = 0,
    park_end: ?Evidence = null,
    park_ack: ?Evidence = null,
    ack_waits: u32 = 0,
    ack_wait_us: u64 = 0,
    parks: u32 = 0,
    reject_rearm: bool = false,
    response_start_delay: u64 = 0,
    response_start_expired: bool = false,
    last_rx_channel: ?u8 = null,
    rx_starts: u32 = 0,
    rx_start_mask: Bits = .{},
    startup_failure: ?Radio.FaultReason = null,
    guard: ?Evidence = null,
    /// Data RX losses the arbiter counter would latch.
    data_losses: u32 = 0,
    /// Parks that retired an RX break hold.
    hold_retirements: u32 = 0,
    clock_fault: bool = false,
    /// Scripted air for the owed stimulus wait, in time order. Without a
    /// script a park progress wait takes 2 µs.
    air: ?[]const Air = null,
    /// Since when RX has listened: set by RX_START, cleared by a break or STOP.
    rx_live_since: ?u64 = null,

    /// A data RX break of a listening arm, or a frame that requests an ACK.
    /// The arm receives a frame only if it listened from SFD to RX END.
    pub const Air = struct {
        at: u64,
        frame_sfd: ?u64 = null,

        const lost: Evidence = .{ .bits = .{ .rx_abort = true }, .rx_reason = 7 };
        const sfd: Evidence = .{ .bits = .{ .rx_sfd = true }, .rx_owned = true };
        const end: Evidence = .{ .bits = .{ .rx_end = true }, .rx_dma_finished = true, .crc_good = true };
    };

    /// The MAC wait under the mask: it ends on RX END or a break, or at
    /// `deadline`, where the next snapshot also sees an SFD already heard.
    fn wait_air(self: *TestMac, air: []const Air, deadline: u64) void {
        var rest = air;
        defer self.air = rest;
        while (rest.len != 0 and !State.before_cutoff(deadline, rest[0].at)) {
            const next = rest[0];
            rest = rest[1..];
            self.now = @max(self.now, next.at);
            const since = self.rx_live_since orelse continue;
            if (next.frame_sfd) |sfd| {
                if (since > sfd) continue;
                self.service = Air.end;
            } else {
                self.rx_live_since = null;
                self.service = Air.lost;
            }
            return;
        }
        self.now = @max(self.now, deadline);
        if (rest.len != 0) if (rest[0].frame_sfd) |sfd| if (self.rx_live_since) |since| {
            if (since <= sfd and !State.before_cutoff(self.now, sfd)) self.service = Air.sfd;
        };
    }

    pub fn note_coex_loss(self: *TestMac, source: anytype, _: u64) void {
        if (source == .data) self.data_losses += 1;
    }

    pub fn note_park_hold_retired(self: *TestMac) void {
        self.hold_retirements += 1;
    }

    pub fn is_parked(self: *const TestMac) bool {
        return self.parked;
    }

    pub fn set_parked(self: *TestMac, value: bool) void {
        self.parked = value;
    }

    pub fn normalize_cold_events(self: *TestMac) bool {
        self.boot_masks += 1;
        return true;
    }

    pub fn set_park_deadline(self: *TestMac, deadline: ?u64) void {
        self.park_cutoff = deadline;
    }

    pub fn park_deadline(self: *const TestMac) ?u64 {
        return self.park_cutoff;
    }

    pub fn take_park_refusal(self: *TestMac) bool {
        if (self.park_refusals == 0) return false;
        self.park_refusals -= 1;
        return true;
    }

    pub fn park_rx_stop(self: *TestMac, cutoff: u64) ?u64 {
        if (self.park_deferrals != 0) {
            self.park_deferrals -= 1;
            if (self.park_end) |end| {
                self.service = end;
                self.park_end = null;
            }
            return null;
        }
        self.stop_count += 1;
        self.rx_live_since = null;
        return State.earlier(cutoff, self.now +% 40);
    }

    pub fn wait_park_progress(self: *TestMac, deadline: u64) void {
        if (self.air) |air| return self.wait_air(air, deadline);
        self.now += 2;
    }

    pub fn park_retired(self: *TestMac) bool {
        self.parks += 1;
        return self.isolated;
    }

    pub fn rearm_failed(self: *const TestMac) bool {
        return self.reject_rearm and self.startup_failure != null;
    }

    pub fn take_expired_response_start(self: *TestMac) bool {
        const expired = self.response_start_expired;
        self.response_start_expired = false;
        return expired;
    }

    pub fn note_coex_break(self: *TestMac) void {
        self.recovery_due = true;
    }

    pub fn recover_coex_break(self: *TestMac, state: *State, _: u64, _: bool) bool {
        if (!self.recovery_due) return true;
        self.recovery_due = false;
        self.recovery_count += 1;
        self.pinned_at_recovery = state.tx_dma_live;
        state.arm +%= 1;
        self.recovery_arm = state.arm;
        return self.recovery_verified;
    }

    pub fn clock(self: *const TestMac) u64 {
        return self.now;
    }

    pub fn sample_park(self: *const TestMac) error{HardwareFault}!ParkSample {
        return .{ .us = self.now, .unit0 = @fromBackingInt(@as(u52, @truncate(self.now *% 16 +% 7))) };
    }

    pub fn read(self: *TestMac, state: *State, kind: Read) Evidence {
        var evidence = switch (kind) {
            .service, .decision, .ack => self.service,
            .final => blk: {
                self.final_reads += 1;
                break :blk self.final;
            },
            .guard => blk: {
                const sample = self.guard orelse Evidence{};
                self.guard = null;
                break :blk sample;
            },
            .startup => Evidence{ .failure = self.startup_failure },
        };
        evidence.now = self.now;
        evidence.arm = state.arm;
        return evidence;
    }

    pub fn apply(self: *TestMac, state: *State, actions: []const Action) void {
        for (actions) |action| switch (action) {
            .stop => |stop| {
                self.now +%= self.before_stop_us;
                if (stop.issued_at) |issued_at| issued_at.* = self.now;
                self.stop_count += 1;
                self.rx_live_since = null;
                self.now +%= self.after_stop_us;
            },
            .rx_start => {
                self.rx_starts += 1;
                self.rx_live_since = self.now;
                self.rx_start_mask = state.producer_mask;
                self.now +%= self.response_start_delay;
                self.response_start_delay = 0;
                if (self.reject_rearm) {
                    self.startup_failure = .producer_revocation;
                } else if (state.response_start_expired(self.now)) {
                    self.response_start_expired = true;
                } else {
                    self.last_rx_channel = state.data.?.channel;
                }
            },
            .deliver_wake => if (state.notification()) |notify| notify.call(notify.context),
            .clear_stale => self.stale_clears += 1,
            .clear => self.service.bits = .{},
            .reset => {
                self.isolated = self.reset_verified;
                state.reset_result(self.reset_verified);
            },
            else => {},
        };
    }

    pub fn isolation_verified(self: *const TestMac) bool {
        return self.isolated;
    }

    pub fn wait_stop(self: *const TestMac, _: *State, _: u64) bool {
        return self.verified;
    }

    pub fn wait_ack(self: *TestMac, state: *State, _: u64) Evidence {
        self.ack_waits += 1;
        self.now +%= self.ack_wait_us;
        if (self.park_ack) |ack| {
            self.service = ack;
            self.park_ack = null;
        }
        return self.read(state, .ack);
    }
};

test "failed park settlement, STOP readback and rearm report HardwareFault" {
    for ([_]enum { settlement, stop, rearm }{ .settlement, .stop, .rearm }) |failure| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100, .reset_verified = false };
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        switch (failure) {
            .settlement => mac.service.failure = .clock_stalled,
            .stop => mac.verified = false,
            .rearm => {},
        }
        if (failure == .rearm) {
            _ = try state.park(&mac, 10_000);
            mac.reject_rearm = true;
            try std.testing.expectError(error.HardwareFault, state.resume_park(&mac));
        } else try std.testing.expectError(error.HardwareFault, state.park(&mac, 10_000));
    }
}

/// The two masked sections of `portable.zig:submit_tx`, with the staging slot
/// released between them (the ISR retires the old DMA, or the park ends).
fn submit_across_release(state: *State, mac: *TestMac, parked: bool, bytes: []const u8) Reply {
    state.check_tx_staging(parked) catch |err| return .{ .failure = err };
    const len = state.copy_tx(bytes) catch 255;
    state.tx_dma_live = false;
    var event: ?Radio.Event = null;
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
    return state.dispatch(mac, &tx, &event);
}

test "TX submitted while its staging slot is held is Busy, not InvalidFrame" {
    const frame = [_]u8{ 1, 8, 7, 0x34, 0x12, 1, 0 };
    for ([_]bool{ false, true }) |parked| {
        var state: State = .{ .installed = true, .phase = .I, .tx_dma_live = !parked };
        var mac: TestMac = .{};
        try std.testing.expectEqual(Reply{ .failure = error.Busy }, submit_across_release(&state, &mac, parked, &frame));
        try std.testing.expect(state.tx == null);
    }
}

test "coex pre-SFD break defeats co-latched DONE and retires under a fresh recovery arm" {
    for ([_]bool{ false, true }) |in_close| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
        const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
        const arm = state.arm;
        const aborted: Evidence = .{ .bits = .{ .tx_abort = true, .tx_end = true }, .tx_reason = 18 };
        mac.final = aborted;
        if (!in_close) mac.service = aborted;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, if (in_close) &.sleep else null, &event));
        try std.testing.expectEqual(@as(u32, 1), mac.stop_count);
        try std.testing.expectEqual(@as(u32, 1), mac.recovery_count);
        try std.testing.expectEqual(arm +% 1, mac.recovery_arm.?);
        try std.testing.expect(mac.pinned_at_recovery);
        try std.testing.expect(!state.tx_dma_live);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(Radio.TxStatus.failed, event.?.tx_done.status);
        try std.testing.expectEqual(@as(?u64, 0), event.?.tx_done.timestamp_us);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(@as(?Radio.Event, null), event);
    }
}

test "coex unverified recovery preserves the earned failed result and pins DMA" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .recovery_verified = false, .reset_verified = false };
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
    mac.final = .{ .bits = .{ .tx_abort = true, .tx_sfd = true }, .tx_reason = 18 };
    try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.deinit, &event));
    try std.testing.expect(state.installed and state.quarantined and state.tx_dma_live);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.FaultReason.producer_revocation, event.?.fault.reason);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(@as(u8, 1), event.?.tx_started.attempt);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.TxStatus.failed, event.?.tx_done.status);
}

test "coex retired sender break is cleared without launching K" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
    const old = [_]ProducerLatches{.{ .arm = state.arm -% 1, .bits = .{ .tx_abort = true }, .tx_reason = 18 }};
    mac.service = .{ .retired = &old, .bits = .{ .tx_end = true } };
    _ = state.dispatch(&mac, null, &event);
    try std.testing.expectEqual(@as(u32, 0), mac.recovery_count);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expect(event.? == .tx_started);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.TxStatus.sent, event.?.tx_done.status);
}

test "deinit masks boot events only on a never-enabled handle without unread results" {
    var event: ?Radio.Event = null;
    var mac: TestMac = .{};
    var state: State = .{ .installed = true };
    state.queue.record_fault(.radio_timeout);
    try std.testing.expectEqual(Reply{ .failure = error.Busy }, state.dispatch(&mac, &.deinit, &event));
    try std.testing.expectEqual(@as(u32, 0), mac.boot_masks);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.deinit, &event));
    try std.testing.expectEqual(@as(u32, 1), mac.boot_masks);
    state = .{ .installed = true };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .enable = true }, &event));
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.disable, &event));
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.deinit, &event));
    try std.testing.expectEqual(@as(u32, 1), mac.boot_masks);
}

test "coex/peer_loss_and_ack_precedence" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
    @memcpy(state.queue.bytes(state.tx.?.peer_slot.?)[0..6], &[_]u8{ 0x85, 0x12, 0, 7, 0xbd, 81 });
    mac.service = .{ .bits = .{ .tx_end = true, .peer_ack = true, .tx_abort = true }, .tx_reason = 7, .peer_active = false };
    _ = state.dispatch(&mac, null, &event);
    try std.testing.expectEqual(@as(?u8, null), state.response);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expect(event.? == .tx_started);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.TxStatus.no_ack, event.?.tx_done.status);
}

test "coex/data_end_and_own_ack_loss" {
    for ([_]u8{ 7, 18 }) |reason| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0] = .{ .idle = false, .filter = .{ .pan = 0x1234, .short = 1 } };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        const request = state.explicit.?.sequence;
        @memcpy(state.rx_dma[0..14], &[_]u8{ 0x8d, 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q', 1, 0xbd, 81 });
        mac.service = .{
            .bits = .{ .rx_end = true, .rx_abort = true, .our_ack = true },
            .rx_reason = reason,
            .ack_pending = true,
        };
        _ = state.dispatch(&mac, null, &event);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        if (reason == 7) {
            try std.testing.expect(event == null);
            try std.testing.expectEqual(request, state.explicit.?.sequence);
        } else {
            try std.testing.expect(event.? == .rx);
            try std.testing.expect(!event.?.rx.ack_sent and !event.?.rx.acked_with_frame_pending);
            try std.testing.expectEqual(.own_ack_coex, state.queue.observed.result.cause.?);
        }
    }
}

test "bench rejection evidence requires completed data DMA" {
    for ([_]u8{ 7, abort.crc_error }) |reason| {
        for ([_]bool{ false, true }) |complete| {
            var state: State = .{ .installed = true, .phase = .I, .queue = .{ .observed = .{ .retain_rejects = true } } };
            state.generations[0] = .{ .idle = false, .filter = .{ .pan = 0x1234, .short = 1 } };
            var mac: TestMac = .{};
            var event: ?Radio.Event = null;
            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
            @memcpy(state.rx_dma[0..14], &[_]u8{ 0x8d, 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q', 1, 0xbd, 81 });
            mac.service = .{
                .bits = .{ .rx_end = complete, .rx_abort = true },
                .rx_reason = reason,
                .crc_good = reason != abort.crc_error,
            };
            _ = state.dispatch(&mac, null, &event);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            if (complete) {
                try std.testing.expectEqual(Radio.RxError.aborted, event.?.rx_error);
                try std.testing.expectEqual(if (reason == 7) Observation.Cause.data_coex else .data_crc, state.queue.observed.result.cause.?);
                try std.testing.expectEqual(@as(u8, 7), state.queue.observed.result.rejected_frame.?.bytes[2]);
            } else {
                try std.testing.expect(event == null);
                try std.testing.expectEqual(null, state.queue.observed.result.cause);
            }
        }
    }
}

test "probe cutoff sees separately queued events and unresolved RX ownership" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    try std.testing.expect(!state.probe_settling());
    state.queue.record_fault(.radio_timeout);
    try std.testing.expectEqual(@as(u8, 0), state.queue.len);
    try std.testing.expect(state.probe_settling());
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expect(event.? == .fault);
    try std.testing.expect(state.queue.mark_starved());
    try std.testing.expectEqual(@as(u8, 0), state.queue.len);
    try std.testing.expect(state.probe_settling());
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.RxError.overrun, event.?.rx_error);
    try std.testing.expect(!state.probe_settling());
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
    mac.service = .{ .bits = .{ .rx_sfd = true } };
    _ = state.dispatch(&mac, null, &event);
    try std.testing.expect(state.probe_settling());
}

fn hold_compare(state: *const State) Compare {
    return state.timers[@backingInt(Timer.terminal)];
}

/// Deliver a live reason 7 break and return the hold compare it armed.
fn hold_break(state: *State, mac: *TestMac) !Compare {
    const starts = mac.rx_starts;
    mac.service = .{ .bits = .{ .rx_abort = true }, .rx_reason = 7 };
    state.dispatch_interrupt(mac);
    const compare = hold_compare(state);
    try std.testing.expectEqual(Role.rx_hold, compare.role.?);
    // The hold runs from the clock sample at the end of break service.
    try std.testing.expectEqual(mac.now + rx_hold_us, compare.target);
    try std.testing.expectEqual(starts, mac.rx_starts);
    try std.testing.expect(state.data == null);
    return compare;
}

/// Fire TIMER1 with its latch for `generation` at `now`.
fn hold_fire(state: *State, mac: *TestMac, now: u64, generation: u32) void {
    mac.now = now;
    mac.service = .{ .bits = .{ .watchdog = true }, .timer1 = generation };
    state.dispatch_interrupt(mac);
}

fn hold_listener(state: *State, mac: *TestMac, idle: bool) !void {
    state.generations[0] = .{ .idle = idle, .filter = .{ .promiscuous = true } };
    var event: ?Radio.Event = null;
    if (idle) {
        try std.testing.expectEqual(Reply.ok, state.dispatch(mac, &.{ .setting = .{ .idle = true } }, &event));
    } else try std.testing.expectEqual(Reply.ok, state.dispatch(mac, &.{ .receive = 11 }, &event));
    try std.testing.expect(state.data != null);
    mac.now = 500;
}

test "coex/rx_break_hold_restart_and_retire" {
    // Hold start and restart, for listening and frame-owned arms.
    for ([_]bool{ false, true }) |owned| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .after_stop_us = 25 };
        var event: ?Radio.Event = null;
        try hold_listener(&state, &mac, false);
        const request = state.explicit.?.sequence;
        if (owned) {
            mac.service = .{ .bits = .{ .rx_sfd = true }, .rx_owned = true };
            state.dispatch_interrupt(&mac);
            try std.testing.expect(state.rx_owner());
        }
        const arm = state.arm;
        const starts = mac.rx_starts;
        mac.last_rx_channel = null;
        const compare = try hold_break(&state, &mac);
        try std.testing.expect(mac.now >= 500);
        try std.testing.expectEqual(Phase.R, state.phase);
        try std.testing.expect(!state.rx_owner());
        try std.testing.expectEqual(request, state.explicit.?.sequence);

        // No restart before the compare, by time or by poll.
        mac.now = compare.target - 1;
        mac.service = .{};
        state.dispatch_interrupt(&mac);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event == null);
        try std.testing.expectEqual(starts, mac.rx_starts);
        try std.testing.expectEqual(Role.rx_hold, hold_compare(&state).role.?);

        hold_fire(&state, &mac, compare.target, compare.generation);
        try std.testing.expectEqual(starts + 1, mac.rx_starts);
        try std.testing.expect(state.arm != arm);
        try std.testing.expectEqual(@as(?u8, 11), mac.last_rx_channel);
        try std.testing.expectEqual(null, hold_compare(&state).role);
        try std.testing.expectEqual(request, state.explicit.?.sequence);

        @memcpy(state.rx_dma[0..14], &[_]u8{ 0x8d, 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q', 1, 0xbd, 81 });
        mac.service = .{ .bits = .{ .rx_sfd = true, .rx_end = true } };
        state.dispatch_interrupt(&mac);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event.? == .rx);
    }

    // Idle listening holds and restarts on the idle channel.
    {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{};
        try hold_listener(&state, &mac, true);
        const compare = try hold_break(&state, &mac);
        const starts = mac.rx_starts;
        hold_fire(&state, &mac, compare.target, compare.generation);
        try std.testing.expectEqual(starts + 1, mac.rx_starts);
        try std.testing.expectEqual(state.channel, mac.last_rx_channel.?);
    }

    // Every end of a hold other than its compare.
    const End = enum { transmit, sleep, park, fault, idle_off, receive };
    for ([_]End{ .transmit, .sleep, .park, .fault, .idle_off, .receive }) |end| {
        if (end == .park and !parking_enabled) continue;
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        try hold_listener(&state, &mac, end == .idle_off);
        const compare = try hold_break(&state, &mac);
        const starts = mac.rx_starts;
        switch (end) {
            .transmit => {
                const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
                const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
                try std.testing.expect(hold_compare(&state).role != .rx_hold);
                // The producer's continuation listens again with no hold.
                mac.service = .{ .bits = .{ .tx_end = true } };
                state.dispatch_interrupt(&mac);
                try std.testing.expectEqual(starts + 1, mac.rx_starts);
                try std.testing.expect(state.data != null);
                try std.testing.expect(hold_compare(&state).role != .rx_hold);
            },
            .sleep => {
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.sleep, &event));
                try std.testing.expectEqual(Phase.I, state.phase);
            },
            .park => {
                _ = try state.park(&mac, 10_000);
                try std.testing.expect(hold_compare(&state).role != .rx_hold);
                try state.resume_park(&mac);
                // Restore arms fresh RX for the retained intent.
                try std.testing.expectEqual(starts + 1, mac.rx_starts);
                try std.testing.expect(state.data != null);
            },
            .fault => {
                mac.service = .{ .failure = .clock_stalled };
                state.dispatch_interrupt(&mac);
                _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                try std.testing.expect(event.? == .fault);
            },
            .idle_off => {
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .setting = .{ .idle = false } }, &event));
                try std.testing.expectEqual(Phase.I, state.phase);
            },
            .receive => {
                // Receive publishes for the restart and never starts RX early.
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 15 }, &event));
                try std.testing.expectEqual(starts, mac.rx_starts);
                try std.testing.expectEqual(Role.rx_hold, hold_compare(&state).role.?);
            },
        }
        if (end != .receive) {
            try std.testing.expect(hold_compare(&state).role != .rx_hold);
            try std.testing.expect(!state.hold.pending and !state.hold.restart_owed);
        }
        const after = mac.rx_starts;
        // A compare whose hold was retired is stale.
        hold_fire(&state, &mac, compare.target, compare.generation);
        if (end == .receive) {
            try std.testing.expectEqual(after + 1, mac.rx_starts);
            try std.testing.expectEqual(@as(?u8, 15), mac.last_rx_channel);
        } else try std.testing.expectEqual(after, mac.rx_starts);
    }

    // A latched compare with a replaced generation is stale.
    {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{};
        try hold_listener(&state, &mac, false);
        const first = try hold_break(&state, &mac);
        hold_fire(&state, &mac, first.target, first.generation);
        mac.now += 100;
        const second = try hold_break(&state, &mac);
        try std.testing.expect(second.generation != first.generation);
        const starts = mac.rx_starts;
        hold_fire(&state, &mac, second.target - 1, first.generation);
        try std.testing.expectEqual(starts, mac.rx_starts);
        try std.testing.expectEqual(Role.rx_hold, hold_compare(&state).role.?);
        hold_fire(&state, &mac, second.target - 1, second.generation);
        try std.testing.expectEqual(starts + 1, mac.rx_starts);
    }

    // A hold compare latched at a foreground handoff is consumed once:
    // admission and Close discard it, receive and settings publish first.
    const Entry = enum { transmit, sleep, receive, setting };
    for ([_]Entry{ .transmit, .sleep, .receive, .setting }) |call| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        try hold_listener(&state, &mac, false);
        const compare = try hold_break(&state, &mac);
        const starts = mac.rx_starts;
        mac.now = compare.target;
        mac.service = .{ .bits = .{ .watchdog = true }, .timer1 = compare.generation };
        switch (call) {
            .transmit => {
                const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
                const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
                try std.testing.expect(state.tx != null);
            },
            .sleep => try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.sleep, &event)),
            .receive => try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 15 }, &event)),
            .setting => try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .setting = .{ .promiscuous = false } }, &event)),
        }
        const restarted: u8 = switch (call) {
            .transmit, .sleep => 0,
            .receive, .setting => 1,
        };
        try std.testing.expectEqual(starts + restarted, mac.rx_starts);
        try std.testing.expect(hold_compare(&state).role != .rx_hold);
        try std.testing.expect(!state.hold.restart_owed and !state.hold.defer_restart);
        if (call == .receive) try std.testing.expectEqual(@as(?u8, 15), mac.last_rx_channel);
        if (call == .setting) try std.testing.expectEqual(state.settings_index, state.data.?.settings_pin);
    }

    // Retiring another TIMER1 role never touches the hold.
    {
        var state: State = .{ .installed = true, .phase = .R };
        state.timers[@backingInt(Timer.terminal)] = .{ .role = .rx_hold, .target = 100 };
        var out: Actions = .{};
        state.finish_wait(&out);
        try std.testing.expectEqual(Role.rx_hold, hold_compare(&state).role.?);
    }
}

test "coex/rx_break_hold_window_expiry" {
    // A response cutoff during the hold leaves the cutoff unchanged and
    // keeps the hold only for surviving intent.
    for ([_]bool{ false, true }) |renewal| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].idle = false;
        state.response = 11;
        state.timers[@backingInt(Timer.continuation)] = .{ .role = .response, .target = 1200 };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        _ = state.dispatch(&mac, null, &event);
        mac.now = 500;
        const compare = try hold_break(&state, &mac);
        try std.testing.expectEqual(@as(u64, 1200), state.timers[@backingInt(Timer.continuation)].target);
        if (renewal) state.deferred = .{ .channel = 15, .sequence = 4 };
        const starts = mac.rx_starts;
        mac.now = 1200;
        mac.service = .{};
        _ = state.dispatch(&mac, null, &event);
        try std.testing.expect(state.response == null);
        try std.testing.expectEqual(starts, mac.rx_starts);
        if (renewal) {
            try std.testing.expectEqual(Role.rx_hold, hold_compare(&state).role.?);
            hold_fire(&state, &mac, compare.target, compare.generation);
            try std.testing.expectEqual(starts + 1, mac.rx_starts);
            try std.testing.expectEqual(@as(?u8, 15), mac.last_rx_channel);
        } else {
            try std.testing.expectEqual(null, hold_compare(&state).role);
            try std.testing.expectEqual(Phase.I, state.phase);
        }
    }

    // The cutoff and the hold compare in one snapshot: TIMER0 settles first.
    for ([_]bool{ false, true }) |renewal| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].idle = false;
        state.response = 11;
        state.timers[@backingInt(Timer.continuation)] = .{ .role = .response, .target = 100_000 };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        _ = state.dispatch(&mac, null, &event);
        mac.now = 500;
        const compare = try hold_break(&state, &mac);
        state.timers[@backingInt(Timer.continuation)].target = compare.target;
        if (renewal) state.deferred = .{ .channel = 15, .sequence = 4 };
        const starts = mac.rx_starts;
        hold_fire(&state, &mac, compare.target, compare.generation);
        try std.testing.expect(state.response == null);
        try std.testing.expectEqual(null, hold_compare(&state).role);
        if (renewal) {
            try std.testing.expectEqual(starts + 1, mac.rx_starts);
            try std.testing.expectEqual(@as(?u8, 15), mac.last_rx_channel);
        } else {
            try std.testing.expectEqual(starts, mac.rx_starts);
            try std.testing.expectEqual(Phase.I, state.phase);
        }
    }
}

test "coex/rx_break_hold_backoff" {
    const Order = enum { slot_first, hold_first, same_snapshot };
    for ([_]Order{ .slot_first, .hold_first, .same_snapshot }) |order| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].idle = false;
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
        const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = true, .max_backoffs = 4, .retries = 0 } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
        try std.testing.expectEqual(Phase.B, state.phase);
        try std.testing.expect(state.data != null);
        mac.now = 10;
        const compare = try hold_break(&state, &mac);
        try std.testing.expectEqual(Phase.B, state.phase);
        try std.testing.expectEqual(Role.slot, state.timers[@backingInt(Timer.continuation)].role.?);
        const slot = &state.timers[@backingInt(Timer.continuation)];
        slot.target = switch (order) {
            .slot_first => compare.target - 500,
            .hold_first => compare.target + 500,
            .same_snapshot => compare.target,
        };
        const starts = mac.rx_starts;
        if (order == .slot_first) {
            mac.now = slot.target;
            mac.service = .{};
            state.dispatch_interrupt(&mac);
        } else hold_fire(&state, &mac, compare.target, compare.generation);
        if (order == .hold_first) {
            // Restart at LOW under the existing backoff deadline.
            try std.testing.expectEqual(starts + 1, mac.rx_starts);
            try std.testing.expectEqual(Phase.B, state.phase);
            try std.testing.expect(state.data.?.origin == .backoff);
            try std.testing.expectEqual(compare.target + 500, state.timers[@backingInt(Timer.continuation)].target);
        } else {
            // The slot assessment retires the hold and arms its own role.
            try std.testing.expectEqual(starts, mac.rx_starts);
            try std.testing.expectEqual(Phase.C, state.phase);
            try std.testing.expectEqual(Role.cca_tx, hold_compare(&state).role.?);
            try std.testing.expect(!state.hold.pending and !state.hold.restart_owed);
            hold_fire(&state, &mac, compare.target, compare.generation);
            try std.testing.expectEqual(Phase.C, state.phase);
        }
    }
}

test "coex/rx_break_hold_bounds" {
    // IEEE 802.15.4-2020 O-QPSK 2450 MHz: 32 µs per octet, 16 µs per symbol.
    const shortest_ack_request_ppdu_us = (6 + 9) * 32;
    const mac_ack_wait_duration_us = 54 * 16;
    const cca_us = 8 * 16;
    const turnaround_us = 12 * 16;
    const attempt_spacing_us = shortest_ack_request_ppdu_us + mac_ack_wait_duration_us + cca_us + turnaround_us;
    try std.testing.expectEqual(1664, attempt_spacing_us);
    // The hold plus the vendor RX ramp stays below one attempt spacing of a
    // retrying sender. The break and restart service time is not checked.
    const rx_ramp_us = 146;
    try std.testing.expect(rx_hold_us + rx_ramp_us < attempt_spacing_us);
}

test "coex/rx_break_reason7_enabled" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    try hold_listener(&state, &mac, false);
    try std.testing.expect(mac.rx_start_mask.rx_abort);
    const compare = try hold_break(&state, &mac);
    mac.rx_start_mask = .{};
    hold_fire(&state, &mac, compare.target, compare.generation);
    // The arm a hold restarts keeps reason 7 routed.
    try std.testing.expect(mac.rx_start_mask.rx_abort);
    try std.testing.expect(@import("portable_events.zig").rx_abort_reasons(true) & (1 << 6) != 0);
}

test "coex/pending_and_window_loss" {
    var state: State = .{ .installed = true, .phase = .I };
    state.generations[0].idle = false;
    state.response = 11;
    state.timers[@backingInt(Timer.continuation)] = .{ .role = .response, .target = 100 };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    _ = state.dispatch(&mac, null, &event);
    try std.testing.expectEqual(Phase.R, state.phase);
    mac.now = 50;
    mac.service = .{ .bits = .{ .rx_abort = true }, .rx_reason = 7 };
    _ = state.dispatch(&mac, null, &event);
    try std.testing.expectEqual(@as(?u8, 11), state.response);
    try std.testing.expectEqual(@as(u64, 100), state.timers[@backingInt(Timer.continuation)].target);
    mac.now = 100;
    _ = state.dispatch(&mac, null, &event);
    try std.testing.expect(state.response == null);
}

test "coex/measurement_reject_and_rssi" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 200 } }, &event));
    mac.service = .{ .bits = .{ .ed_end = true, .rx_abort = true }, .rx_reason = 26, .peak = -43 };
    _ = state.dispatch(&mac, null, &event);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(error.Aborted, event.?.energy_scan_failed);
    try std.testing.expectEqual(Reply{ .failure = error.InvalidState }, state.dispatch(&mac, &.rssi, &event));
}

test "chained close keeps one reconstructed TX start before abort" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = true, .max_backoffs = 0, .retries = 0 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
    mac.now = 1000;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, null, &event));
    try std.testing.expectEqual(Phase.C, state.phase);
    mac.final.tx_on_air = true;
    mac.stale_clears = 0;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.sleep, &event));
    try std.testing.expectEqual(@as(u32, 1), mac.stop_count);
    try std.testing.expectEqual(@as(u32, 1), mac.final_reads);
    try std.testing.expectEqual(@as(u32, 1), mac.stale_clears);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(@as(?u64, 680), event.?.tx_started.timestamp_us);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.TxStatus.aborted, event.?.tx_done.status);
}

test "STOP timeout keeps earned measurement and quarantines incomplete RX DMA" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .verified = false, .reset_verified = false };
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 200 } }, &event));
    mac.final = .{ .bits = .{ .ed_end = true }, .peak = -47 };
    mac.stale_clears = 0;
    try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.disable, &event));
    try std.testing.expectEqual(@as(u32, 1), mac.final_reads);
    try std.testing.expectEqual(@as(u32, 0), mac.stale_clears);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.FaultReason.radio_timeout, event.?.fault.reason);
    try std.testing.expectEqual(.stop_unverified, state.lifecycle.first_timeout.?.site);
    try std.testing.expectEqual(@as(?Role, .stop), state.lifecycle.first_timeout.?.role);
    try std.testing.expectEqual(mac.now + 10_000, state.lifecycle.first_timeout.?.target);
    try std.testing.expect(!state.lifecycle.stop_timeout.?.inactive_verified);
    try std.testing.expect(!state.lifecycle.stop_timeout.?.command_late);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(@as(i8, -47), event.?.energy_scan_done);

    state = .{ .installed = true, .phase = .I };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
    mac.final = .{ .bits = .{ .rx_end = true }, .rx_dma_finished = false };
    try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.disable, &event));
    try std.testing.expectEqual(.quarantined, state.queue.slots[0]);
}

test "a new offer cannot cancel the previous reply after SFD" {
    var state: State = .{ .installed = true, .phase = .I };
    state.generations[0] = .{ .idle = false, .filter = .{ .pan = 0x1234, .short = 1 } };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
    const rx_arm = state.arm;
    const len = try state.stage_tx(&.{ 0x21, 8, 8, 0x34, 0x12, 3, 0 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };

    mac.now = 1000;
    mac.service.bits.rx_sfd = true;
    try std.testing.expectEqual(Reply{ .failure = error.Busy }, state.dispatch(&mac, &tx, &event));
    try std.testing.expectEqual(rx_arm, state.arm);
    try std.testing.expect(state.rx_owner());
    @memcpy(state.rx_dma[0..10], &[_]u8{ 0x89, 1, 8, 7, 0x34, 0x12, 1, 0, 0xbc, 100 });
    mac.now = 1290;
    mac.service.bits.rx_end = true;
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(@as(u8, 7), event.?.rx.bytes[2]);
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
}

test "one-shot renewal does not change the request bound to the running RX arm" {
    var state: State = .{ .installed = true, .phase = .I };
    state.generations[0] = .{ .idle = false, .filter = .{ .pan = 0x1234, .short = 1 } };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    _ = state.dispatch(&mac, &.{ .receive = 11 }, &event);
    const first = state.explicit.?.sequence;
    _ = state.dispatch(&mac, &.{ .receive = 11 }, &event);
    try std.testing.expectEqual(@as(?u32, first), state.data.?.request);
    try std.testing.expect(first != state.explicit.?.sequence);
    @memcpy(state.rx_dma[0..10], &[_]u8{ 0x89, 1, 8, 7, 0x34, 0x12, 1, 0, 0xbc, 100 });
    mac.now = 1000;
    mac.service.bits.rx_end = true;
    _ = state.dispatch(&mac, null, &event);
    try std.testing.expectEqual(@as(u8, 1), state.queue.len);
    try std.testing.expectEqual(@as(?u32, state.explicit.?.sequence), state.data.?.request);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(@as(?u64, 712), event.?.rx.timestamp_us);
    try std.testing.expectEqual(@as(i8, -68), event.?.rx.rssi);
    try std.testing.expectEqual(@as(u8, 100), event.?.rx.lqi);
}

test "marked peer ACK DMA retains the decoded payload and metadata" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
    mac.now = 2000;
    @memcpy(state.queue.bytes(state.tx.?.peer_slot.?)[0..6], &[_]u8{ 0x85, 2, 0, 7, 0xbd, 81 });
    mac.service.bits = .{ .tx_end = true, .peer_ack = true };
    mac.service.peer_dma_finished = true;
    mac.service.peer_active = false;
    _ = state.dispatch(&mac, null, &event);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expect(event.? == .tx_started);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.TxStatus.acked, event.?.tx_done.status);
    const ack_frame = event.?.tx_done.ack.?;
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 7 }, ack_frame.bytes);
    try std.testing.expectEqual(@as(i8, -67), ack_frame.rssi);
    try std.testing.expectEqual(@as(u8, 81), ack_frame.lqi);
}

test "peer ACK CRC evidence requires a completed candidate with the current DSN" {
    const cases = [_]struct { sequence: u8 = 7, done: bool = true, finished: bool = true }{
        .{},
        .{ .sequence = 8 },
        .{ .done = false },
        .{ .finished = false },
    };
    for (cases) |case| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 });
        const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
        @memcpy(state.queue.bytes(state.tx.?.peer_slot.?)[0..6], &[_]u8{ 0x85, 2, 0, case.sequence, 0xbd, 81 });
        mac.now = 2000;
        mac.service = .{
            .bits = .{ .tx_end = true, .peer_ack = case.done, .tx_abort = true },
            .tx_reason = abort.crc_error,
            .crc_good = false,
            .peer_dma_finished = case.finished,
            .peer_active = false,
        };
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event.? == .tx_started);
        try std.testing.expectEqual(Phase.W, state.phase);
        mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 16 };
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(Radio.TxStatus.no_ack, event.?.tx_done.status);
        const expected: ?Observation.Cause = if (case.sequence == 7 and case.done and case.finished) .peer_ack_crc else null;
        try std.testing.expectEqual(expected, state.queue.observed.result.cause);
    }
}

test "paired restore panics when local recovery cannot rearm RX" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .now = 100 };
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
    _ = try state.park(&mac, 10_000);
    mac.reject_rearm = true;
    state.restore_peer_park(&mac);
}

test "paired park settlement panics after unverified local recovery" {
    if (!@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .now = 100, .reset_verified = false };
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
    mac.service.failure = .interrupt_isolation;
    try std.testing.expectError(error.HardwareFault, state.park(&mac, 10_000));
    try std.testing.expect(state.phase == .D and state.quarantined);
    _ = try state.needs_peer_park(true);
}

test "paired park admission waits for foreground RF release after ISR recovery" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
    try std.testing.expect(try state.needs_peer_park(true));

    mac.service.failure = .interrupt_isolation;
    state.dispatch_interrupt(&mac);
    try std.testing.expectEqual(Phase.D, state.phase);
    try std.testing.expect(mac.isolated and !state.recovering and !state.quarantined);

    // The queued request runs before poll drains the fault and releases RF.
    try std.testing.expectError(error.Busy, state.needs_peer_park(true));
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.FaultReason.interrupt_isolation, event.?.fault.reason);
    try std.testing.expect(!try state.needs_peer_park(false));
}

test "disable and deinit retain ownership on failed isolation verification" {
    for ([_]Call{ .disable, .deinit }) |call| for ([_]bool{ false, true }) |recovered| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .isolated = false, .reset_verified = recovered };
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &call, &event));
        try std.testing.expect(state.installed);
        try std.testing.expectEqual(!recovered, state.quarantined);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(Radio.FaultReason.interrupt_isolation, event.?.fault.reason);
        const deinit = state.dispatch(&mac, &.deinit, &event);
        if (recovered) {
            try std.testing.expectEqual(Reply.ok, deinit);
            try std.testing.expect(!state.installed);
        } else {
            try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, deinit);
            try std.testing.expect(state.installed);
        }
    };
}

test "deinit rereads isolation after disable and retains the handle on failure" {
    for ([_]bool{ false, true }) |recovered| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .reset_verified = recovered };
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.disable, &event));
        mac.isolated = false;
        try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.deinit, &event));
        try std.testing.expect(state.installed);
        try std.testing.expectEqual(!recovered, state.quarantined);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(Radio.FaultReason.interrupt_isolation, event.?.fault.reason);
    }
}

test "coex final sender STOP classifies peer loss after TX_DONE" {
    for ([_]bool{ false, true }) |cca| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 });
        const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = cca, .max_backoffs = 0, .retries = 0 } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
        mac.final = .{ .bits = .{ .tx_end = true, .peer_ack = true, .tx_abort = true }, .tx_reason = 7 };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.sleep, &event));
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event.? == .tx_started);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(Radio.TxStatus.no_ack, event.?.tx_done.status);
        try std.testing.expect(state.response == null);
    }
}

test "coex TX abort belongs to no RX, backoff, own ACK, or ED producer" {
    for ([_]Phase{ .R, .B, .A, .M }) |phase| {
        for ([_]u8{ 7, 18 }) |reason| {
            for ([_]Settlement{ .live, .stopped }) |mode| {
                var state: State = .{ .installed = true, .phase = phase };
                if (phase == .M) state.measurement = .{
                    .channel = 11,
                    .duration = 1,
                    .threshold = -70,
                    .operation = .scan,
                    .projection = .energy_scan,
                };
                if (mode == .stopped) state.retiring = state.active_producer();
                var mac: TestMac = .{};
                var actions: Actions = .{};
                const evidence: Evidence = .{ .bits = .{ .tx_abort = true }, .tx_reason = reason };
                _ = state.settle(&mac, &evidence, &actions, mode, null);
                try std.testing.expect(state.dispatch_fault);
                try std.testing.expectEqual(Phase.D, state.phase);
            }
        }
    }
}

test "coex RX reason seven during own ACK preserves earned ACK and Pending credit" {
    for ([_]Settlement{ .live, .stopped }) |mode| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0] = .{ .idle = false, .filter = .{ .pan = 0x1234, .short = 1 } };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        @memcpy(state.rx_dma[0..14], &[_]u8{ 0x8d, 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q', 1, 0xbd, 81 });
        mac.service = .{ .bits = .{ .rx_end = true }, .quiescent = true };
        _ = state.dispatch(&mac, null, &event);
        try std.testing.expectEqual(Phase.A, state.phase);
        if (mode == .stopped) state.retiring = .own_ack;
        const evidence: Evidence = .{
            .arm = state.arm,
            .bits = .{ .rx_abort = true, .our_ack = true },
            .rx_reason = 7,
            .ack_pending = true,
        };
        var actions: Actions = .{};
        _ = state.settle(&mac, &evidence, &actions, mode, null);
        try std.testing.expect(!state.dispatch_fault);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event.?.rx.ack_sent and event.?.rx.acked_with_frame_pending);
    }
}

test "pair Deinit preflight preserves active DMA, a pending abort and the earned FIFO" {
    const Fixture = struct {
        state: State = .{ .installed = true, .phase = .I },
        mac: TestMac = .{},
        refused: bool = true,
        cleaned: u32 = 0,
        released: bool = false,

        fn admit(self: *@This()) error{WouldBlock}!void {
            if (self.refused) return error.WouldBlock;
        }

        fn close(self: *@This()) Radio.Error!bool {
            var event: ?Radio.Event = null;
            const result = self.state.dispatch(&self.mac, &.deinit, &event);
            if (result == .failure) return result.failure;
            return true;
        }

        fn clean_rf(self: *@This()) void {
            if (self.state.phase == .D and !self.state.quarantined) self.cleaned += 1;
        }

        fn quarantined(self: *@This()) bool {
            return self.state.quarantined;
        }

        fn commit(self: *@This(), _: void) void {
            self.released = true;
        }
    };
    var fixture: Fixture = .{};
    var event: ?Radio.Event = null;
    const len = try fixture.state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
    try std.testing.expectEqual(Reply.ok, fixture.state.dispatch(&fixture.mac, &tx, &event));
    fixture.mac.service = .{ .bits = .{ .tx_sfd = true }, .quiescent = false };
    _ = fixture.state.dispatch(&fixture.mac, null, &event);
    fixture.mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 18, .quiescent = false };
    const arm = fixture.state.arm;
    const queued = fixture.state.queue.len;
    try std.testing.expect(queued != 0 and fixture.state.tx_dma_live);
    try std.testing.expectError(error.WouldBlock, release_pair(&fixture));
    try std.testing.expect(fixture.state.installed and fixture.state.tx_dma_live and fixture.mac.service.bits.tx_abort);
    try std.testing.expectEqual(arm, fixture.state.arm);
    try std.testing.expectEqual(queued, fixture.state.queue.len);
    try std.testing.expectEqual(0, fixture.mac.stop_count);
    try std.testing.expectEqual(0, fixture.cleaned);
    try std.testing.expect(!fixture.released);

    fixture.refused = false;
    try std.testing.expectError(error.Busy, release_pair(&fixture));
    try std.testing.expectEqual(0, fixture.cleaned);
    fixture.mac.final = fixture.mac.service;
    fixture.mac.service = .{};
    _ = fixture.state.dispatch(&fixture.mac, &.{ .poll = .drain }, &event);
    try std.testing.expect(event.? == .tx_started);
    try std.testing.expectError(error.Busy, release_pair(&fixture));
    try std.testing.expectEqual(1, fixture.cleaned);
    try std.testing.expect(fixture.state.installed and !fixture.released);
    while (true) {
        _ = fixture.state.dispatch(&fixture.mac, &.{ .poll = .drain }, &event);
        if (event == null) break;
    }
    try release_pair(&fixture);
    try std.testing.expect(fixture.released and !fixture.state.installed);
}

test "park drains legacy and enhanced ACKs including RX END at the quiet guard" {
    for ([_]u8{ 0x88, 0xa8 }) |format| for ([_]bool{ false, true }) |already_owed| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100, .ack_wait_us = 4_500 };
        var event: ?Radio.Event = null;
        state.generations[0].idle = false;
        state.generations[0].filter.pan = 0x1234;
        state.generations[0].filter.short = 1;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        state.rx_dma[0..12].* = .{ 11, 0x61, format, 4, 0x34, 0x12, 1, 0, 2, 0, 0, 0 };
        const end: Evidence = .{ .bits = .{ .rx_end = true }, .rx_dma_finished = true, .crc_good = true };
        mac.park_ack = .{ .bits = .{ .our_ack = true }, .ack_pending = false, .quiescent = false };
        if (already_owed) {
            mac.service = end;
            state.dispatch_interrupt(&mac);
            try std.testing.expectEqual(.A, state.phase);
        } else {
            mac.park_deferrals = 1;
            mac.park_end = end;
        }
        const reset = @import("../coex_reset_transaction.zig");
        const before_park = mac.now;
        const isolated_at = try state.park(&mac, before_park +% park_settlement_us);
        const cutoff = isolated_at.add(reset.ParkBudget.ordinary.ticks());
        mac.now +%= 6_000;
        try std.testing.expect(mac.now -% before_park >= 10_500);
        try std.testing.expect((try mac.sample_park()).unit0.before(cutoff));
        try std.testing.expectEqual(1, mac.ack_waits);
        try std.testing.expectEqual(1, mac.stop_count);
        try std.testing.expectEqual(1, mac.parks);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event.? == .rx and event.?.rx.ack_sent);
        const arm = state.arm;
        try state.resume_park(&mac);
        try std.testing.expectEqual(arm, state.arm);
    };
}

test "park exhaustion leaves RX armed and issues no STOP or reset" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .park_deferrals = 9 };
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
    const arm = state.arm;
    try std.testing.expectError(error.Busy, state.park(&mac, mac.now +% 10_000));
    try std.testing.expectEqual(0, mac.stop_count);
    try std.testing.expectEqual(0, mac.parks);
    try std.testing.expect(!mac.parked);
    try std.testing.expectEqual(arm, state.arm);
}

test "bench park exhaustion refuses during an RX break hold with no shared write" {
    if (!parking_enabled) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .park_refusals = 5 };
    try hold_listener(&state, &mac, false);
    const compare = try hold_break(&state, &mac);
    const arm = state.arm;
    const starts = mac.rx_starts;
    try std.testing.expectError(error.Busy, state.park(&mac, mac.now +% 10_000));
    try std.testing.expectEqual(0, mac.park_refusals);
    try std.testing.expectEqual(0, mac.stop_count);
    try std.testing.expectEqual(0, mac.parks);
    try std.testing.expect(!mac.parked);
    try std.testing.expectEqual(arm, state.arm);
    try std.testing.expectEqual(starts, mac.rx_starts);
    // The hold survives the refused park and still owns the restart.
    try std.testing.expect(state.data == null and (state.phase == .R or state.phase == .B));
    try std.testing.expectEqual(compare, hold_compare(&state));
    // Without refusals the same hold parks on the retired path.
    _ = try state.park(&mac, mac.now +% 10_000);
    try std.testing.expectEqual(1, mac.parks);
    try std.testing.expect(hold_compare(&state).role != .rx_hold);
}

test "a park that retires an RX break hold is counted and one through the guard is not" {
    // The late-ACK bench voids a stimulus only on this count: a park inside
    // a hold retires it without the RX END guard the stimulus needs.
    if (!parking_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |held| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .park_deferrals = 1 };
        try hold_listener(&state, &mac, false);
        if (held) {
            _ = try hold_break(&state, &mac);
            try std.testing.expectEqual(1, mac.data_losses);
        }
        try std.testing.expectEqual(0, mac.hold_retirements);
        _ = try state.park(&mac, mac.now +% 10_000);
        try std.testing.expectEqual(1, mac.parks);
        // A live arm meets the guard; a hold retires without it.
        try std.testing.expectEqual(@intFromBool(held), mac.park_deferrals);
        try std.testing.expectEqual(@intFromBool(!held), mac.stop_count);
        try std.testing.expectEqual(@intFromBool(held), mac.hold_retirements);
        const starts = mac.rx_starts;
        try state.resume_park(&mac);
        if (held) try std.testing.expectEqual(starts + 1, mac.rx_starts);
        try std.testing.expectEqual(Phase.R, state.phase);
        try std.testing.expect(state.data != null);
        try std.testing.expectEqual(@as(u32, @intFromBool(held)), mac.data_losses);
        try std.testing.expectEqual(@intFromBool(held), mac.hold_retirements);
    }
}

test "a park counts every part of the hold record it retires" {
    // A late ACK stimulus parks with no dispatch after park_for_peer takes
    // the mask, so the park's first settlement can meet a break or a hold
    // compare latched just before the mask, and the stimulus's masked delay
    // can end on a break before STOP. (The owed stimulus serves its own
    // breaks and hold compares before the park: see the owed wait test.)
    if (!parking_enabled) return error.SkipZigTest;
    const Entry = enum { unserviced_break, break_at_stop, due_compare };
    for ([_]Entry{ .unserviced_break, .break_at_stop, .due_compare }) |entry| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{};
        try hold_listener(&state, &mac, false);
        const lost: Evidence = .{ .bits = .{ .rx_abort = true }, .rx_reason = 7 };
        switch (entry) {
            .unserviced_break => mac.service = lost,
            .break_at_stop => {
                mac.park_deferrals = 1;
                mac.park_end = lost;
            },
            .due_compare => {
                const compare = try hold_break(&state, &mac);
                mac.now = compare.target;
                mac.service = .{ .bits = .{ .watchdog = true }, .timer1 = compare.generation };
            },
        }
        const starts = mac.rx_starts;
        _ = try state.park(&mac, mac.now +% 10_000);
        try std.testing.expectEqual(1, mac.parks);
        try std.testing.expectEqual(0, mac.stop_count);
        try std.testing.expectEqual(starts, mac.rx_starts);
        try std.testing.expectEqual(1, mac.hold_retirements);
        try std.testing.expect(!state.in_rx_break_hold());
        mac.service = .{};
        try state.resume_park(&mac);
        try std.testing.expectEqual(starts + 1, mac.rx_starts);
        try std.testing.expect(state.data != null);
    }
}

test "the owed stimulus wait serves an RX break hold and voids only a stimulus a hold could cost" {
    // The owed wait as park_for_peer runs it, wait and dispatch until the
    // deadline, then the park, judged as the shared reset bench judges it.
    // Offsets are from the wait's start; the peer's frame lasts 400 µs.
    if (!parking_enabled) return error.SkipZigTest;
    const Verdict = enum { pass, void, fail };
    const Case = struct { sfd: ?u64, brk: ?u64, ack: bool = true, verdict: Verdict };
    const start = 500;
    const deadline = start + 6_000;
    const cases = [_]Case{
        .{ .sfd = 2_000, .brk = null, .verdict = .pass },
        // RX restarts rx_hold_us after the break, before the frame.
        .{ .sfd = 2_000, .brk = 200, .verdict = .pass },
        .{ .sfd = 2_000, .brk = 800, .verdict = .pass },
        // The frame arrives while RX is held, or the break cuts it short.
        .{ .sfd = 2_000, .brk = 1_500, .verdict = .void },
        .{ .sfd = 2_000, .brk = 2_200, .verdict = .void },
        // No frame. A hold in the last rx_hold_us is live at the park; an
        // earlier one is served, and the DUT cannot tell either from a
        // hold that cost the frame.
        .{ .sfd = null, .brk = 5_500, .verdict = .void },
        .{ .sfd = null, .brk = 3_000, .verdict = .void },
        .{ .sfd = null, .brk = null, .verdict = .fail },
        // A frame in flight at the deadline makes its ACK owed in the wait.
        .{ .sfd = 5_800, .brk = null, .verdict = .pass },
        // A frame received after a served hold that requests no ACK is not
        // lost to the hold: the missing owed ACK fails.
        .{ .sfd = 2_000, .brk = 200, .ack = false, .verdict = .fail },
    };
    var expected: [cases.len]Verdict = undefined;
    var verdicts: [cases.len]Verdict = undefined;
    for (cases, 0..) |case, index| {
        expected[index] = case.verdict;
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].idle = false;
        state.generations[0].filter.pan = 0x1234;
        state.generations[0].filter.short = 1;
        var mac: TestMac = .{ .now = start - 100, .ack_wait_us = 500 };
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        state.rx_dma[0..12].* = .{ 11, if (case.ack) 0x61 else 0x41, 0x88, 4, 0x34, 0x12, 1, 0, 2, 0, 0, 0 };
        mac.now = start;
        var air: [2]TestMac.Air = undefined;
        var len: usize = 0;
        const frame: ?TestMac.Air = if (case.sfd) |sfd| .{ .at = start + sfd + 400, .frame_sfd = start + sfd } else null;
        const brk: ?TestMac.Air = if (case.brk) |at| .{ .at = start + at } else null;
        for ([_]?TestMac.Air{ brk, frame }) |entry| if (entry) |e| {
            air[len] = e;
            len += 1;
        };
        std.mem.sort(TestMac.Air, air[0..len], {}, struct {
            fn less(_: void, a: TestMac.Air, b: TestMac.Air) bool {
                return a.at < b.at;
            }
        }.less);
        mac.air = air[0..len];
        const starts = mac.rx_starts;
        const wait = state.bench_wait_owed_ack(&mac, deadline);
        mac.air = null;
        try std.testing.expectEqual(start, wait.start_us);
        try std.testing.expectEqual(mac.now, wait.end_us);
        if (case.brk) |at| if (wait.phase != .A or at < case.sfd.?) {
            try std.testing.expectEqual(1, wait.holds);
            try std.testing.expectEqual(@as(?i32, @as(i32, @intCast(at))), wait.first_hold_us);
            if (at + rx_hold_us <= 6_000) {
                // The wait served the hold: RX restarted rx_hold_us after
                // the break, inside the wait.
                try std.testing.expectEqual(1, wait.holds_served);
                try std.testing.expectEqual(starts + 1, mac.rx_starts);
                try std.testing.expect(!wait.hold_live);
                if (wait.phase != .A)
                    try std.testing.expectEqual(@as(?u64, start + at + rx_hold_us), mac.rx_live_since);
            } else {
                try std.testing.expectEqual(0, wait.holds_served);
                try std.testing.expect(wait.hold_live);
            }
        };
        if (case.brk == null) try std.testing.expectEqual(0, wait.holds);
        if (wait.phase == .A) try std.testing.expect(state.data.?.saved != null);
        mac.park_ack = .{ .bits = .{ .our_ack = true }, .ack_pending = false, .quiescent = false };
        _ = try state.park(&mac, mac.now +% park_settlement_us);
        try std.testing.expectEqual(1, mac.parks);
        // A park that meets a live arm stops it; one in a hold retires it.
        // The one-frame arm ends idle once it delivers a frame with no ACK.
        try std.testing.expectEqual(@intFromBool(wait.hold_live), mac.hold_retirements);
        try std.testing.expectEqual(@intFromBool(!wait.hold_live and wait.phase != .I), mac.stop_count);
        // The bench's stimulus SFD: the first frame the DUT published.
        const stimulus_sfd: ?u64 = while (true) {
            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .poll = .drain }, &event));
            const published = event orelse break null;
            if (published == .rx) break published.rx.timestamp_us.?;
        };
        if (!case.ack) {
            // The frame was received inside the wait, after the served hold.
            try std.testing.expect(wait.met_hold());
            try std.testing.expect(stimulus_sfd.? > start + case.brk.? + rx_hold_us);
            try std.testing.expect(stimulus_sfd.? <= wait.end_us);
        }
        verdicts[index] = if (wait.phase == .A)
            .pass
        else if (wait.lost_to_hold(mac.hold_retirements != 0, stimulus_sfd))
            .void
        else
            .fail;
    }
    try std.testing.expectEqualSlices(Verdict, &expected, &verdicts);
}

test "an owed wait loses to a hold only a stimulus not received by its end" {
    const met: OwedWait = .{ .start_us = 100, .end_us = 6_100, .phase = .R, .hold_live = false, .holds = 1, .holds_served = 1 };
    var live = met;
    live.hold_live = true;
    live.holds = 2;
    var clear = met;
    clear.holds = 0;
    clear.holds_served = 0;
    for ([_]OwedWait{ met, live, clear }, [_]bool{ false, true, true }) |wait, park_retired_hold| {
        try std.testing.expect(wait.lost_to_hold(park_retired_hold, null));
        // A copy received after the wait, such as a retry after the reset.
        try std.testing.expect(wait.lost_to_hold(park_retired_hold, 6_101));
        try std.testing.expect(!wait.lost_to_hold(park_retired_hold, 6_100));
        try std.testing.expect(!wait.lost_to_hold(park_retired_hold, 50));
    }
    // No hold met.
    try std.testing.expect(!clear.lost_to_hold(false, null));
    // With the ACK owed the stimulus was received in the wait, so a hold
    // the park retired cost it nothing; only an unpublished copy counts.
    var owed = met;
    owed.phase = .A;
    try std.testing.expect(!owed.lost_to_hold(false, null));
    try std.testing.expect(!owed.lost_to_hold(true, 2_000));
    try std.testing.expect(owed.lost_to_hold(true, null));
}

test "an owed wait whose hold did not restart RX is never lost to a hold" {
    // Holds the wait met that neither restarted RX nor are live at its end.
    const unserved = [_]OwedWait{
        .{ .start_us = 100, .end_us = 6_100, .phase = .R, .hold_live = false, .holds = 1, .holds_served = 0 },
        .{ .start_us = 100, .end_us = 6_100, .phase = .R, .hold_live = false, .holds = 6, .holds_served = 5 },
        .{ .start_us = 100, .end_us = 6_100, .phase = .R, .hold_live = true, .holds = 6, .holds_served = 4 },
        .{ .start_us = 100, .end_us = 6_100, .phase = .A, .hold_live = false, .holds = 1, .holds_served = 0 },
    };
    for (unserved) |wait| {
        try std.testing.expect(!wait.holds_restarted());
        for ([_]bool{ false, true }) |park_retired_hold|
            try std.testing.expect(!wait.lost_to_hold(park_retired_hold, null));
    }
    // Every hold served, or all but the one live at the end.
    const restarted = [_]OwedWait{
        .{ .start_us = 100, .end_us = 6_100, .phase = .R, .hold_live = false, .holds = 6, .holds_served = 6 },
        .{ .start_us = 100, .end_us = 6_100, .phase = .R, .hold_live = true, .holds = 6, .holds_served = 5 },
        .{ .start_us = 100, .end_us = 6_100, .phase = .R, .hold_live = true, .holds = 1, .holds_served = 1 },
    };
    for (restarted) |wait| {
        try std.testing.expect(wait.holds_restarted());
        try std.testing.expect(wait.lost_to_hold(wait.hold_live, null));
    }
}

test "a park that retired a hold lost only a stimulus not received before it began" {
    try std.testing.expect(!park_lost_to_hold(false, 1_000, null));
    try std.testing.expect(park_lost_to_hold(true, 1_000, null));
    // A copy whose SFD came after the park began, such as a retry after the reset.
    try std.testing.expect(park_lost_to_hold(true, 1_000, 1_001));
    try std.testing.expect(!park_lost_to_hold(true, 1_000, 1_000));
    try std.testing.expect(!park_lost_to_hold(true, 1_000, 400));
}

test "park retains co-latched Pending ACK and promotes deferred Receive at the old cutoff" {
    // A late restore, past the budget but before the backstop, keeps the rule.
    for ([_]u64{ 99_999, 100_000, 100_001, 1_200_000 }) |elapsed| {
        for ([_]bool{ false, true }) |already_waiting| {
            var state: State = .{ .installed = true, .phase = .I };
            var mac: TestMac = .{ .now = 10 };
            var event: ?Radio.Event = null;
            state.generations[0].idle = false;
            const len = try state.stage_tx(&.{ 0x63, 0x88, 7, 0x34, 0x12, 1, 0, 2, 0, 4 });
            const call: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 1 } };
            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &call, &event));
            if (already_waiting) {
                mac.service = .{ .bits = .{ .tx_end = true }, .quiescent = false };
                state.dispatch_interrupt(&mac);
                try std.testing.expectEqual(.W, state.phase);
            }
            state.queue.bytes(state.tx.?.peer_slot.?)[0..6].* = .{ 5, 0x12, 0, 7, 0, 0 };
            mac.final = .{ .bits = .{ .tx_end = !already_waiting, .peer_ack = true } };
            _ = try state.park(&mac, mac.now +% 10_000);
            try std.testing.expectEqual(@as(?u8, 11), state.response);
            const cutoff = state.timers[0].target;
            try std.testing.expectEqual(100_010, cutoff);
            state.deferred = .{ .channel = 15, .sequence = 4 };
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expect(event.? == .tx_started);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expect(event.? == .tx_done and event.?.tx_done.status == .acked);
            const borrowed = event.?.tx_done.ack.?.bytes.ptr;
            mac.now += elapsed;
            try state.resume_park(&mac);
            try std.testing.expectEqual(@as(u8, 7), borrowed[2]);
            if (mac.now < cutoff) {
                try std.testing.expectEqual(@as(?u8, 11), state.response);
                try std.testing.expectEqual(cutoff, state.timers[0].target);
                try std.testing.expectEqual(11, state.data.?.channel);
            } else {
                try std.testing.expectEqual(@as(?u8, null), state.response);
                try std.testing.expectEqual(15, state.data.?.channel);
                try std.testing.expectEqual(4, state.explicit.?.sequence);
            }
        }
    }
}

test "quiet idle park stays asleep with idle policy enabled" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    _ = try state.park(&mac, mac.now +% 10_000);
    try state.resume_park(&mac);
    try std.testing.expectEqual(.sleep, state.logical_state());
    try std.testing.expectEqual(@as(u32, 0), state.arm);
}

test "association_pause/sleep_settlement_and_restore" {
    const t = std.testing;
    const association = @import("../association_episode.zig");
    for ([_]bool{ false, true }) |client_sleeps| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100 };
        var result: ?Radio.Event = null;
        try t.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 15 }, &result));
        try t.expect(state.idle_requested);

        var pause: association.State = .{};
        pause.install();
        pause.set(101);
        try t.expect(pause.claim(102, true, state.settings().idle and state.idle_requested));
        try t.expectEqual(Reply.ok, state.dispatch(&mac, &.sleep, &result));
        pause.quiet(103);
        try t.expectEqual(.sleep, state.logical_state());
        try t.expect(state.explicit == null and state.deferred == null and !state.idle_requested);
        try t.expect(state.settings().idle);
        if (client_sleeps)
            try t.expectEqual(Reply.ok, state.dispatch_association_locked(&mac, .sleep, &pause, true));
        pause.clear(104);
        const release = pause.release_due(104 + association.clear_settle_us).?;
        try t.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .enable = true }, &result));
        if (pause.restore_idle)
            try t.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .setting = .{ .idle = true } }, &result));
        pause.finish(release, 105 + association.clear_settle_us);
        try t.expect(state.explicit == null and state.deferred == null);
        try t.expectEqual(if (client_sleeps) @as(?u8, null) else 15, if (state.data) |data| data.channel else null);
        try t.expectEqual(!client_sleeps, state.idle_requested);
    }
}

test "a parked association pause preserves idle RX intent when the client is refused" {
    if (!parking_enabled) return error.SkipZigTest;
    const t = std.testing;
    const association = @import("../association_episode.zig");
    for ([_]Call{ .sleep, .{ .setting = .{ .idle = false } } }) |call| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        try t.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 15 }, &event));
        var pause: association.State = .{};
        pause.install();
        pause.set(101);
        try t.expect(pause.claim(102, true, state.settings().idle and state.idle_requested));
        try t.expectEqual(Reply.ok, state.dispatch(&mac, &.sleep, &event));
        pause.quiet(103);
        _ = try state.park(&mac, mac.now +% park_settlement_us);
        try t.expectEqual(Reply{ .failure = error.Busy }, state.dispatch_association_locked(&mac, call, &pause, true));
        try t.expectEqual(true, pause.restore_idle);
        try state.resume_park(&mac);
        pause.stop(104);
        const release = pause.release_due(105).?;
        try t.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .enable = true }, &event));
        if (pause.restore_idle)
            try t.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .setting = .{ .idle = true } }, &event));
        pause.finish(release, 106);
        try t.expectEqual(@as(?u8, 15), if (state.data) |data| data.channel else null);
        try t.expect(state.idle_requested);
    }
}

const is_h2 = if (@import("builtin").is_test)
    @import("portable-host-options").is_h2
else
    @import("microzig").hal.compatibility.chip == .esp32_h2;
const parking_enabled = if (@import("builtin").is_test)
    @import("portable-host-options").coex
else
    @import("microzig").hal.ieee802154_coex_layout;

test "expired park reports its own cutoff without consuming an earlier timeout" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .now = 100 };
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
    state.note_timeout(.terminal_watchdog);
    try std.testing.expectError(error.Busy, state.park(&mac, 100));
    try std.testing.expectEqual(.park_cutoff, state.lifecycle.timeout.?.site);
    try std.testing.expectEqual(.terminal_watchdog, state.lifecycle.first_timeout.?.site);
    try std.testing.expectEqual(0, mac.stop_count);
}

test "H2 peer watchdog settles a verified TX_STOP without an ACK" {
    if (!is_h2) return error.SkipZigTest;
    try test_peer_watchdog_stop(false);
}

test "standalone C6 peer watchdog retires the producer before no-ACK or retry" {
    if (is_h2 or parking_enabled) return error.SkipZigTest;
    try test_peer_watchdog_stop(false);
    try test_peer_watchdog_stop(true);

    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 1 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
    mac.service = .{ .bits = .{ .tx_end = true } };
    state.dispatch_interrupt(&mac);
    try std.testing.expectEqual(.W, state.phase);
    const arm = state.arm;
    const compare = state.timers[@backingInt(Timer.terminal)];
    mac.now = compare.target;
    mac.service = .{ .bits = .{ .watchdog = true }, .timer1 = compare.generation, .software_peer_timeout = true };
    mac.final = .{ .bits = .{ .tx_abort = true }, .tx_reason = abort.tx_stop };
    state.dispatch_interrupt(&mac);
    try std.testing.expectEqual(1, mac.stop_count);
    try std.testing.expect(!state.dispatch_fault);
    try std.testing.expectEqual(.T, state.phase);
    try std.testing.expect(state.arm != arm);
    try std.testing.expectEqual(0, state.tx.?.request.retries);
}

test "C6 peer watchdog settles a verified TX_STOP with a co-latched ACK" {
    if (is_h2) return error.SkipZigTest;
    try test_peer_watchdog_stop(true);
    try test_peer_watchdog_stop(false);
}

test "peer watchdog close preserves a matching ACK and suppresses retry on every chip" {
    for ([_]enum { park, sleep, disable, deinit }{ .park, .sleep, .disable, .deinit }) |caller| {
        if (caller == .park and !parking_enabled) continue;
        for ([_]enum { before_handoff, at_write, after_write }{ .before_handoff, .at_write, .after_write }) |expiry| {
            for ([_]bool{ false, true }) |with_ack| {
                var state: State = .{ .installed = true, .phase = .I };
                var mac: TestMac = .{};
                var event: ?Radio.Event = null;
                const len = try state.stage_tx(&.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 });
                const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 1 } };
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
                mac.service = .{ .bits = .{ .tx_end = true } };
                state.dispatch_interrupt(&mac);
                try std.testing.expectEqual(Phase.W, state.phase);
                // Deinit refuses entry while a result is queued.
                _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                try std.testing.expect(event.? == .tx_started);
                const deadline = state.timers[@backingInt(Timer.terminal)].target;
                mac.now = if (expiry == .before_handoff) deadline else deadline -% 1;
                mac.before_stop_us = @intFromBool(expiry == .at_write);
                // Time spent on tracing after the command and before apply returns.
                mac.after_stop_us = @intFromBool(expiry == .after_write);
                mac.service = .{ .software_peer_timeout = true };
                state.queue.bytes(state.tx.?.peer_slot.?)[0..6].* = .{ 5, 0x02, 0, 7, 0, 0 };
                mac.final = .{ .bits = .{ .tx_abort = true, .peer_ack = with_ack }, .tx_reason = abort.tx_stop };
                const watchdog_at_stop = expiry != .after_write;
                if (parking_enabled and caller == .park) {
                    const result = state.park(&mac, mac.now +% park_settlement_us);
                    if (watchdog_at_stop) {
                        _ = try result;
                    } else try std.testing.expectError(error.HardwareFault, result);
                } else {
                    const call: Call = switch (caller) {
                        .park => unreachable,
                        .sleep => .sleep,
                        .disable => .disable,
                        .deinit => .deinit,
                    };
                    const result = state.dispatch(&mac, &call, &event);
                    const expected: Reply = if (!watchdog_at_stop)
                        .{ .failure = if (caller == .sleep) error.Aborted else error.HardwareFault }
                    else if (caller == .deinit)
                        .{ .failure = error.Busy } // The earned terminal is still queued.
                    else
                        .ok;
                    try std.testing.expectEqual(expected, result);
                }
                try std.testing.expectEqual(!watchdog_at_stop, state.dispatch_fault);
                try std.testing.expectEqual(1, mac.stop_count);
                try std.testing.expect(state.tx == null);
                if (watchdog_at_stop) {
                    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                    try std.testing.expectEqual(if (with_ack) Radio.TxStatus.acked else .no_ack, event.?.tx_done.status);
                }
            }
        }
    }
}

test "response expiring during rearm promotes a deferred receive before RX_START" {
    if (is_h2) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I, .response = 11 };
    state.timers[@backingInt(Timer.continuation)] = .{ .role = .response, .target = 110 };
    state.deferred = .{ .channel = 22, .sequence = 1 };
    var mac: TestMac = .{ .parked = true, .now = 100, .response_start_delay = 10 };
    try state.resume_park(&mac);
    try std.testing.expectEqual(null, state.response);
    try std.testing.expectEqual(null, state.deferred);
    try std.testing.expectEqual(22, mac.last_rx_channel);
    try std.testing.expectEqual(22, state.data.?.channel);
}

fn test_peer_watchdog_stop(with_ack: bool) !void {
    for ([_]bool{ false, true }) |after_stop| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 });
        const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
        mac.service = .{ .bits = .{ .tx_end = true } };
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(Phase.W, state.phase);
        if (after_stop) {
            mac.now = state.timers[@backingInt(Timer.terminal)].target;
            mac.service = .{ .software_peer_timeout = true };
            state.queue.bytes(state.tx.?.peer_slot.?)[0..6].* = .{ 5, 0x02, 0, 7, 0, 0 };
            mac.final = .{ .bits = .{ .tx_abort = true, .peer_ack = with_ack }, .tx_reason = abort.tx_stop };
        } else {
            mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = abort.tx_stop };
        }
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(@as(u32, @intFromBool(after_stop)), mac.stop_count);
        try std.testing.expectEqual(!after_stop, state.dispatch_fault);
        if (!after_stop) {
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expectEqual(Radio.FaultReason.producer_revocation, event.?.fault.reason);
        }
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event.? == .tx_started);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(if (after_stop and with_ack) Radio.TxStatus.acked else .no_ack, event.?.tx_done.status);
        if (parking_enabled and observe_probes) {
            const cause: ?Observation.Cause = if (after_stop and !with_ack) .peer_ack_watchdog else null;
            try std.testing.expectEqual(cause, state.queue.observed.result.cause);
        }
    }
}

test "promiscuous recovery observation delivers a standalone ACK without answering it" {
    for ([_]bool{ false, true }) |promiscuous| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0] = .{ .filter = .{ .promiscuous = promiscuous } };
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        state.rx_dma[0..6].* = .{ 5, 0x02, 0, 0xf0, 0, 0 };
        mac.service = .{ .bits = .{ .rx_end = true }, .rx_dma_finished = true, .crc_good = true };
        state.dispatch_interrupt(&mac);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        if (promiscuous) {
            try std.testing.expectEqualSlices(u8, &.{ 0x02, 0, 0xf0 }, event.?.rx.bytes);
            try std.testing.expect(!event.?.rx.ack_sent);
        } else try std.testing.expect(event == null);
    }
}

test "park holds queued notifications through isolation and the last restore clock check" {
    const Observer = struct {
        calls: usize = 0,
        mac: *TestMac,

        fn notify(context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            self.mac.now += 11_000;
        }
    };
    var mac: TestMac = .{ .now = 100 };
    var observer: Observer = .{ .mac = &mac };
    var state: State = .{ .installed = true, .phase = .I, .lifecycle = .{ .callback = .{ .context = &observer, .call = Observer.notify } } };
    state.begin_peer_park();
    state.wake = true;
    const isolated_at = try state.park(&mac, mac.now +% park_settlement_us);
    try std.testing.expectEqual(mac.now * 16 + 7, @backingInt(isolated_at));
    const cutoff = isolated_at.add(10_000 * 16);
    try std.testing.expectEqual(0, observer.calls);
    mac.now += 9_999;
    try state.resume_park(&mac);
    try std.testing.expectEqual(0, observer.calls);
    try std.testing.expect((try mac.sample_park()).unit0.before(cutoff));
    state.end_peer_park();
    try std.testing.expectEqual(1, observer.calls);
    try std.testing.expect(!(try mac.sample_park()).unit0.before(cutoff));
}

test "Busy after a handoff STOP becomes Aborted when the restored RX fails its start check" {
    const bytes = [_]u8{ 1, 8, 7, 0x34, 0x12, 1, 0 };
    const Refused = enum { receive, scan, cca, tx };
    inline for ([_]Refused{ .receive, .scan, .cca, .tx }) |operation| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        const rx_starts = mac.rx_starts;
        state.rx_dma[0] = bytes.len + Radio.fcs_len;
        @memcpy(state.rx_dma[1..][0..bytes.len], &bytes);
        mac.guard = .{ .bits = .{ .rx_end = true }, .quiescent = false };
        mac.startup_failure = .producer_revocation;
        const call: Call = switch (operation) {
            .receive => .{ .receive = 12 },
            .scan => .{ .scan = .{ .channel = 11, .duration = 100 } },
            .cca => .cca,
            .tx => .{ .tx = .{ .len = try state.stage_tx(&bytes), .channel = 11, .cca = true, .max_backoffs = 1, .retries = 0 } },
        };
        try std.testing.expectEqual(Reply{ .failure = error.Aborted }, state.dispatch(&mac, &call, &event));
        try std.testing.expectEqual(rx_starts + 1, mac.rx_starts);
        try std.testing.expect(state.dispatch_fault);
    }
}
