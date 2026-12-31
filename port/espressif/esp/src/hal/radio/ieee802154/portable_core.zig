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
const enhanced_mac = @import("portable_enhanced.zig");
const ack_first = @import("portable_ack_first.zig");
const words = @import("words.zig");
const Witness = @import("portable_ack_witness.zig").Witness;
const security_registers = @import("portable_security_registers.zig");
const rx_metrics = @import("portable_rx_metrics.zig");
const portable_entropy = @import("portable_entropy.zig");
const ack_costs = if (@import("builtin").is_test) @import("portable_ack_costs.zig") else struct {};
const launch_costs = if (@import("builtin").is_test) @import("portable_launch_costs.zig") else struct {};
pub const entropy_enabled = portable_entropy.enabled;
pub const fault_record = @import("portable_fault_record.zig");
pub const recording = fault_record.enabled;
const measuring = fault_record.measuring;
const CostMark = if (measuring) u32 else void;
pub const FaultSite = fault_record.FaultSite;
/// The site argument of a fault: `void` in an image without the record.
pub const SiteArg = if (recording) FaultSite else void;

/// What began a dispatch: `void` without the record.
pub const OriginArg = if (recording) fault_record.Origin else void;
/// How far a dropped data context's caller proved its frame: `void`
/// without the record.
const RxEndArg = if (recording) RxEnd else void;
const RxEnd = struct {
    /// RX END latched.
    seen: bool = false,
    /// RX END with finished RX DMA.
    complete: bool = false,
    /// END complete, the MAC not receiving and no second SFD since the
    /// arm's first: RX DMA still holds the frame that ended, the proof
    /// `finish_data` asks before it trusts RX DMA on a listening arm.
    proven: bool = false,
};

pub inline fn fault_site(site: FaultSite) SiteArg {
    return if (recording) site else {};
}

pub inline fn dispatch_origin(origin: fault_record.Origin) OriginArg {
    return if (recording) origin else {};
}

/// `exclusive`: the MAC is not receiving and saw no second SFD, so no later
/// frame can have reached RX DMA, which every RX arm reuses.
inline fn rx_end(seen: bool, complete: bool, exclusive: bool) RxEndArg {
    return if (recording) .{
        .seen = seen,
        .complete = seen and complete,
        .proven = seen and complete and exclusive,
    } else {};
}

const no_rx_end: RxEndArg = if (recording) .{} else {};
pub const enhanced = enhanced_mac.enabled;

/// The section of a function that runs under the driver's mask only in task
/// context. With the opt-in it is RAM, so that no flash cache miss delays the
/// service of an RX END or the interrupts after an ACK (esp-openthread.md
/// "What `E` rests on"). Other images leave `name` where the compiler puts it.
pub fn masked_text(comptime name: []const u8) []const u8 {
    return if (enhanced) ".iram1.esp154" else ".text.hal.radio.ieee802154." ++ name;
}

/// How a call from flash enters a masked section. The opt-in keeps the section
/// out of the caller, whose code is in flash.
pub const masked_call: std.lang.CallModifier = if (enhanced) .never_inline else .always_inline;
/// The same where other images leave the inlining to the compiler.
pub const shared_masked_call: std.lang.CallModifier = if (enhanced) .never_inline else .auto;
const keys = enhanced_mac.codec.keys;

/// The longest energy scan. With the enhanced MAC, the longest that OpenThread's
/// `otPlatRadioEnergyScan` can ask for (esp-openthread.md proposal 16).
pub const max_scan_us = if (enhanced) std.math.maxInt(u16) * std.time.us_per_ms else Radio.max_portable_scan_us;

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
/// Turnaround and the longest ACK PPDU after a frame's service sample.
pub const own_ack_air_us = 192 + 4256;
const own_ack_watchdog_us = own_ack_air_us + 320;
/// ESP-IDF's leads from a TX command to the start of the PPDU, for the
/// terminal deadline alone. The SFD of a launch follows its command by
/// `enhanced_mac.timed_launch_offset_us` and `tx_csl_reference`.
const terminal_direct_us = 98;
const terminal_chained_us = 256;

/// The far stage of a timed TX launching at `tick` (esp-openthread.md proposal 6).
inline fn far_stage(timed: *const Timed, tick: u64) u64 {
    const extra = if (enhanced_mac.launch_probe) timed.bench_extra_lead_us else 0;
    return tick -% (enhanced_mac.timed_stage_lead_us + extra);
}

/// A window falls due its RX ramp and service guard before its start
/// (esp-openthread.md table 5, "Window service guard").
fn window_due(window: Window) linksection(masked_text("portable_core.window_due")) u64 {
    return window.start -% enhanced_mac.window_open_lead_us;
}
const synchronous_stop_us = 10_000;
pub const park_settlement_us = own_ack_watchdog_us + synchronous_stop_us;
const ack_stop_budget_us = 192;
// The post-ACK timing table reserves four symbols for IRQ entry and sampling.
const ack_stop_irq_entry_budget_us = 64;
pub const ack_stop_limit_us = ack_stop_budget_us - ack_stop_irq_entry_budget_us;
pub const Role = enum { response, slot, rx, own_ack, cca_tx, tx, peer, measure, stop, rx_hold, scan_hold };
/// RX break hold: after a live reason 7 break of a listening R or B arm,
/// TIMER1 role `rx_hold` delays the fresh RX_START by this much. Port
/// policy within the bounds of the design's hold timing budget
/// (docs/design/esp-ieee802154-coex.md, RX break hold).
pub const rx_hold_us = 1000;
/// Refused scan piece: TIMER1 role `scan_hold` delays the next piece by this
/// much (docs/design/esp-ieee802154-coex.md, "Refused scan pieces").
pub const scan_hold_us = 1000;

pub const StopTimeout = struct {
    inactive_verified: bool,
    command_late: bool,
    within_cutoff: bool,

    /// The record's STOP part, when that STOP failed.
    pub fn of_record(record: *const fault_record.Record) ?StopTimeout {
        if (record.stop() == null or !record.stop_flags.failed()) return null;
        return .{
            .inactive_verified = record.stop_flags.inactive_verified,
            .command_late = record.stop_flags.command_late,
            .within_cutoff = record.stop_flags.within_cutoff,
        };
    }
};

pub const Timeout = struct {
    site: FaultSite,
    phase: Phase,
    role: ?Role,
    arm: u32,
    now: u64,
    target: u64,

    /// The record's fault as the bench's timeout line, when its reason is
    /// `radio_timeout`. A deferred settlement fault reports the phase its
    /// settlement entered from, any other the phase at capture.
    pub fn of_record(record: *const fault_record.Record) ?Timeout {
        if (record.fault_reason() != .radio_timeout) return null;
        const deferred = record.flags.in_settlement and switch (record.site) {
            .stop_unverified, .successor_during_ack_retirement => true,
            else => false,
        };
        return .{
            .site = record.site,
            .phase = (if (deferred) record.settlement_entry_phase() else record.capture_phase()) orelse return null,
            .role = fault_record.Record.role(record.check_role),
            .arm = record.arm,
            .now = record.now,
            .target = record.check_target,
        };
    }
};

/// Extend the 52-bit C6 counter at 16 ticks per microsecond. The backend
/// samples within half a wrap (C6 TRM §13 and systimer.zig:ticks_per_us).
pub const PublicClock = struct {
    last: ?Cutoff = null,
    now_us: u64 = 0,
    unchanged: u16 = 0,
    rebases: u32 = 0,

    // Counter reads take several CPU cycles. Even a microsecond must
    // pass well before this many consecutive reads (see the CSL wait).
    pub const stall_reads = enhanced_mac.tx_command_stall_reads;

    pub fn sample(self: *PublicClock, ticks: u52) linksection(".iram1.esp154") error{ AmbiguousSample, Stalled }!u64 {
        const raw: u48 = @intCast(ticks >> 4);
        if (self.last) |last| {
            self.unchanged = if (@backingInt(last) == ticks) self.unchanged +| 1 else 0;
            if (self.unchanged >= stall_reads) return error.Stalled;
            const delta = raw -% @as(u48, @intCast(@backingInt(last) >> 4));
            if (delta >= @as(u48, 1) << 47) return error.AmbiguousSample;
            self.now_us +%= delta;
        } else {
            self.now_us = raw;
        }
        self.last = @fromBackingInt(ticks);
        return self.now_us;
    }

    inline fn rebase(self: *PublicClock, ticks: u52) void {
        // Preserve the last public microsecond count, or use the usual
        // raw clock origin if no public sample has been accepted yet.
        // Future samples add their delta from this raw baseline.
        if (self.last == null) self.now_us = ticks >> 4;
        self.last = @fromBackingInt(ticks);
        self.unchanged = 0;
        self.rebases +|= 1;
    }
};

inline fn clock_fault_pending(executor: anytype) bool {
    return @hasField(@TypeOf(executor.*), "clock_unpublished") and executor.clock_unpublished;
}

pub inline fn extend_public_clock(executor: anytype, ticks: u52) u64 {
    if (comptime std.meta.hasMethod(@TypeOf(executor), "check_public_clock")) {
        if (executor.clock_fault) return executor.public_clock.now_us;
        if (executor.public_clock.last == null) {
            if (!recover_public_clock(executor)) executor.latch_clock_fault();
            return executor.public_clock.now_us;
        }
    }
    return executor.public_clock.sample(ticks) catch {
        executor.latch_clock_fault();
        return executor.public_clock.now_us;
    };
}

pub noinline fn recover_public_clock(executor: anytype) linksection(".iram1.esp154") bool {
    const qualified = comptime std.meta.hasMethod(@TypeOf(executor), "check_public_clock");
    const before: u52 = if (qualified) qualified_clock: {
        const checked = executor.check_public_clock();
        if (checked > std.math.maxInt(u52)) return false;
        break :qualified_clock @truncate(checked);
    } else executor.read_clock_ticks() catch return false;
    for (0..PublicClock.stall_reads) |_| {
        const ticks = executor.read_clock_ticks() catch return false;
        const delta = ticks -% before;
        if (delta == 0) continue;
        if (delta >= @as(u52, 1) << 51) return false;
        executor.public_clock.rebase(if (qualified) before else ticks);
        executor.clock_fault = false;
        return true;
    }
    return false;
}

/// Whether `acquire` may run. Only Enable may clear a clock fault, and only
/// once the clock advances. A failed recovery is published again.
pub inline fn acquire_allowed(executor: anytype, enable: bool) bool {
    if (!executor.clock_fault) {
        if (comptime std.meta.hasMethod(@TypeOf(executor), "check_public_clock")) {
            if (enable and executor.public_clock.last == null and !recover_public_clock(executor)) {
                executor.latch_clock_fault();
                return false;
            }
        }
        return true;
    }
    if (!enable) return false;
    if (recover_public_clock(executor)) return true;
    executor.clock_unpublished = true;
    return false;
}

/// Whether `.clear` may drop the pending wake. A latched clock fault keeps
/// the wake until it is published.
pub inline fn clear_drops_wake(executor: anytype, bits: Bits) bool {
    return bits.wake and !clock_fault_pending(executor);
}

/// The outcome of a reset that the pair lifecycle runs directly.
pub const PairReset = enum { verified, unverified, clock_stalled };

pub inline fn write_owned_wake(wake: anytype, owns_route: bool, pending: bool) void {
    if (owns_route) wake.set_pending(pending);
}

/// Whether a comparator arm turns its interrupt enable on (esp-openthread.md
/// proposal 8). The enable belongs to the route: a park's isolation turns it
/// off and the restore's acquisition turns it back on, so an arm made while
/// parked writes only the target and the work enable.
pub inline fn deadline_arm_enables_interrupt(executor: anytype) bool {
    return !State.parked(executor);
}

/// The refusal a diagnostic echo TX returns, with the opt-in, ahead of the
/// phase and pause checks `transmit` makes: a timed one is Unsupported in
/// every image (esp-ieee802154-coex.md, association pause entry). Without
/// the opt-in the reducer refuses every timed TX.
pub fn echo_refusal(timed: bool) ?Radio.Error {
    return if (timed) error.Unsupported else null;
}

pub const Bits = hw_events.Bits;

pub const ProducerLatches = struct {
    arm: u32,
    bits: Bits = .{},
    rx_reason: u8 = 0,
    tx_reason: u8 = 0,
};

/// One field of `Evidence`, so that the opt-in does not change the layout of the
/// others in an image without it.
pub const ExtendedEvidence = if (enhanced) struct {
    tx_security_reason: u5 = 0,
    /// No RX END in `bits` was latched before this time.
    date: ack_first.Ticks = 0,
} else struct {};

pub const Evidence = struct {
    retired: []const ProducerLatches = &.{},
    bits: Bits = .{},
    arm: u32 = 0,
    now: u64 = 0,
    rx_reason: u8 = 0,
    tx_reason: u8 = 0,
    extended: ExtendedEvidence = .{},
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

/// The chip's maximum, as in ESP-IDF v6.1.1 esp_ieee802154_pib.c:ieee802154_pib_init. The C6 can
/// lose most frames that it sends on channel 26 above 15 dBm, with ESP-IDF's driver too.
inline fn default_power(channel: u8) i8 {
    return if (!is_h2 and channel == 26) 15 else 20;
}

pub const Settings = struct {
    filter: wire.Filter = .{},
    idle: bool = true,
    /// The application's own value for every channel, null for `default_power`.
    power: ?i8 = null,
    threshold: i8 = -75,
    match_enabled: bool = false,
    short: [16]?u16 = @splat(null),
    /// With the opt-in, in the words that the ACK step compares.
    extended: if (enhanced) ack_first.Extended else [16]?[8]u8 = if (enhanced) .{} else @splat(null),

    inline fn power_on(self: *const Settings, channel: u8) i8 {
        return self.power orelse default_power(channel);
    }

    /// The occupied and the empty entries of `extended`.
    pub fn extended_addresses(self: *const Settings) [16]?[8]u8 {
        return if (enhanced) self.extended.addresses() else self.extended;
    }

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
    coordinator: if (enhanced) struct { enabled: bool, accept_unaddressed: bool = false } else bool,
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
    /// `tx_at_us`. Opt-out images only record that it was given: the base
    /// driver refuses it as Unsupported.
    timed: if (enhanced) ?u64 else bool = if (enhanced) null else false,
    entropy: u32 = 1,
    security: if (enhanced) keys.TxPlan else void = if (enhanced) .{} else {},
    /// Taken before the mask, whose section can be in A (proposal 17).
    resend: if (enhanced) ?keys.TxPlan.Fingerprint else void = if (enhanced) null else {},
    /// The terminal turns idle RX on, on `channel` (esp-openthread.md
    /// proposal 15). Superseding calls clear it before the terminal.
    receive_after: if (enhanced) bool else void = if (enhanced) false else {},
};

pub const Call = union(enum) {
    init: bool, // singleton route is available
    deinit,
    enable: bool, // exclusive RF route is available
    disable,
    sleep,
    receive: u8,
    receive_at: if (enhanced) ReceiveAt else void,
    tx: Tx,
    scan: struct {
        channel: u8,
        duration: u32,
        entropy: if (entropy_enabled) bool else void = if (entropy_enabled) false else {},
    },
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

/// `receive_at` (esp-openthread.md proposal 7). Zero duration cancels both windows.
pub const ReceiveAt = struct { channel: u8, start: u64, duration: u32 };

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
    acquire: enum { enable, restore },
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
    ed_start: struct { channel: u8, duration: u32, threshold: i8, cca: bool },
    timer_stop: Timer,
    timer_arm: struct { timer: Timer, generation: u32, delay: u32 },
    pend_wake,
    deliver_wake,
    /// Timed TX and the radio deadline (esp-openthread.md proposals 6-8).
    /// The last tag, void without the opt-in: images without it keep this
    /// union's tags, size and alignment, and never emit it.
    timed: if (enhanced) TimedAction else void,
};

pub const TimedAction = union(enum) {
    /// The timed-launch call (esp-openthread.md proposal 6): prepare as for
    /// a launch command, then steps 1-5 under the mask. Its outcome is in
    /// `lifecycle.timed.outcome` when `apply` returns.
    launch: TimedLaunchCall,
    /// Stop TIMER0 and disable the launch route, with no latch read.
    launch_disarm,
    /// Arm the radio deadline comparator at this public-clock microsecond.
    deadline_arm: u64,
    /// Clear the comparator's interrupt at its service.
    deadline_clear,
    /// The comparator's work and interrupt enables off, its interrupt cleared.
    deadline_disarm,

    /// The launch-route and comparator actions that only retire a source
    /// (esp-openthread.md proposal 8). The timed launch and a comparator
    /// arm are starts.
    inline fn retires(self: TimedAction) bool {
        return switch (self) {
            .launch_disarm, .deadline_clear, .deadline_disarm => true,
            .launch, .deadline_arm => false,
        };
    }
};

pub const ActionBatch = struct {
    remaining: []const Action,
    pub inline fn next(self: *ActionBatch, clock_fault: bool, clock_unpublished: bool) ?*const Action {
        // Drop starts when the clock fails, but keep retirement and wake
        // actions. Explicit Enable verifies progress before reacquiring.
        // Isolate and reset would drop the pending wake before publication,
        // which adds them again.
        while (self.remaining.len != 0) {
            const action = &self.remaining[0];
            self.remaining = self.remaining[1..];
            if (!clock_fault or switch (action.*) {
                .acquire => |mode| mode == .enable,
                .isolate, .reset => !clock_unpublished,
                .stop, .clear, .timer_stop, .publish_result, .deliver_wake, .pend_wake => true,
                .timed => |timed| if (comptime enhanced) timed.retires() else false,
                else => false,
            }) return action;
        }
        return null;
    }
};

pub const Actions = struct {
    items: [48]Action = undefined,
    len: usize = 0,
    clear_security: if (enhanced) bool else void = if (enhanced) false else {},

    /// With the opt-in every masked dispatch starts here. The defaults of the
    /// whole struct are a memset of all items, and an END waits for it.
    inline fn clear(self: *Actions) void {
        if (comptime !enhanced) return;
        self.len = 0;
        self.clear_security = false;
    }

    fn add(self: *Actions, action: Action) linksection(".iram1.esp154") void {
        self.items[self.len] = action;
        self.len += 1;
    }

    pub fn slice(self: *const Actions) linksection(".iram1.esp154") []const Action {
        return self.items[0..self.len];
    }
};

pub const TimedLaunchCall = struct { config: TxLaunch, tick: u64, terminal_us: u32, generation: u32 };

const Request = struct { channel: u8, sequence: u32 };
/// `window` exists only with the opt-in: a value images without it never
/// hold would still change their code.
const Origin = if (enhanced) enum { ordinary, response, backoff, window } else enum { ordinary, response, backoff };
/// What the ACK step of a sample hands to the frame's settlement.
const Answered = struct {
    answer: *ack_first.Answer,
    rssi_offset: i8,
    /// The engine of a withheld ACK would not turn off.
    engine_stuck: bool,
};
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
    engine_ack: if (enhanced) bool else void = if (enhanced) false else {},
};
const CcaOutcome = enum { busy, failed };
const Transmission = struct {
    cause: if (observe_probes) ?Observation.Cause else void = if (observe_probes) null else {},
    request: Tx,
    peer_slot: ?u8 = null,
    peer_sfd: ?u64 = null,
    /// Zero until an attempt reaches SFD; the fault path nulls the published copy.
    last_sfd: u64 = 0,
    started: bool = false,
    seen_on_air: bool = false,
    attempts: u8 = 0,
    csma: Csma = .{},
    launch_time: u64 = 0,
    config: TxLaunch,
    cca_outcome: ?CcaOutcome = null,
    sealing: if (enhanced) enhanced_mac.Tx else void = if (enhanced) .{} else {},
};
const Measurement = struct {
    channel: u8,
    threshold: i8,
    operation: Operation,
    projection: Radio.State,
    /// A scan's fixed end time.
    end: u64 = 0,
    /// The highest level of a scan's pieces, null until one has completed.
    peak: ?i8 = null,
    detection: Detection = .last,
    entropy: if (entropy_enabled) ?portable_entropy.Arm else void = if (entropy_enabled) null else {},
};
/// The energy detection of a live measurement
/// (docs/design/esp-ieee802154.md, "Pieces: states and ownership").
const Detection = enum {
    /// A piece that more pieces follow while the scan has time left.
    full,
    /// The last piece of a scan, or the one detection of CCA and entropy.
    last,
    /// None runs. The settlement that ended it or a refused park starts the next.
    owed,
    /// Coexistence: the arbiter refused the piece. The settlement that found
    /// it starts the hold (docs/design/esp-ieee802154-coex.md, "Refused scan
    /// pieces").
    refused,
    /// Coexistence: TIMER1 role `scan_hold` delays the next piece.
    holding,
};
/// How a measurement ends. A scan or an entropy arm that is done has its
/// level or samples already.
const Finish = union(enum) { aborted, done, clear: bool };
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
};

/// The first-fault record and every input its capture reads. It exists only
/// in an opt-in image, and the reducer writes all of it under the executor
/// mask (docs/design/esp-ieee802154.md, First-fault record).
const FaultStorage = struct {
    record: fault_record.Record = undefined,
    full: bool = false,
    /// The record holds the batch that is open.
    holds_open: bool = false,
    open: bool = false,
    batch: u32 = 0,
    lost: u32 = 0,
    ended_tx: ?Ended(fault_record.TxPart) = null,
    ended_rx: ?Ended(fault_record.RxPart) = null,
    ended_measurement: ?fault_record.MeasurementPart = null,
    origin: fault_record.Origin = .service,
    dispatch_phase: Phase = .D,
    settlement: SettlementContext = .{},
    /// The raw words of the executor's last read, noted by its `read`.
    /// Every settlement follows its own read, so these are the settled
    /// evidence's words when the settlement copies them.
    last_read: RawRead = .{},
    sample: ?SettledSample = null,
    stop: StopPart = .{},
    /// The deadline the next capture's check compared against, set just
    /// before a fault that has one and consumed by that capture.
    check: Compare = .{},
    /// The per-frame cost counters, in an image that measures them.
    cost: if (measuring) fault_record.Cost else void = if (measuring) .{} else {},

    fn Ended(comptime Part: type) type {
        return struct { part: Part, at: u64 };
    }

    const SettlementContext = struct {
        active: bool = false,
        live: bool = false,
        end_seen: bool = false,
        end_complete: bool = false,
        end_proven: bool = false,
        phase: Phase = .D,
        mode: Settlement = .live,
        close: ?Close = null,
        terminal: Compare = .{},
        continuation: ?Role = null,
    };

    const RawRead = struct {
        /// Process status, raw event latches, RX status and TX status, in
        /// the order of the executor's `Diagnostics.mac_sample`.
        mac: [4]u32 = @splat(0),
        read: Read = .service,
    };

    const SettledSample = struct {
        mac: [4]u32,
        at: u64,
        read: Read,
        routed: Bits,
        rx_reason: u8,
        tx_reason: u8,
        tx_security_reason: u8,
    };

    const StopPart = struct {
        producer: ?Stop = null,
        flags: fault_record.StopFlags = .{},
        target: u64 = 0,
    };
};

const Lifecycle = if (parking_enabled) ParkLifecycle else ?Radio.Notify;
const lifecycle_default: Lifecycle = if (parking_enabled) .{} else null;
/// A receive window, in absolute public-clock microseconds.
pub const Window = struct { channel: u8, start: u64, end: u64 };

/// A timed TX in Q: admitted, its far stage not yet run.
const Queued = struct {
    request: Tx,
    config: TxLaunch,
    /// `tx_at_us` minus the launch offset.
    tick: u64,
    /// The window open at admission keeps listening until the launch stage
    /// or its own end (esp-openthread.md proposal 7, "Timed TX").
    keep_window: bool,
};

/// Timed TX and receive windows (esp-openthread.md proposals 6-8).
pub const Timed = struct {
    queued: ?Queued = null,
    /// The due window: from its start, less the window open lead, to its end.
    current: ?Window = null,
    /// A window not yet due: the successor of `current`, or the pending one.
    next: ?Window = null,
    /// The comparator target the executor holds; null when disarmed.
    armed: ?u64 = null,
    /// The TIMER0 launch route may be enabled: from the timed-launch call
    /// to its refusal, its skew stop, or `launch_disarm`.
    route: bool = false,
    /// The launch stage is retiring the I, R or Rw owner.
    launching: bool = false,
    /// The timed-launch call's outcome, consumed by the flush after it.
    outcome: ?enhanced_mac.TimedLaunch = null,
    /// A timed C or T ends through a skew stop or a park.
    end: ?enum { skew, park } = null,
    /// The far stage fell due while A or M owned the radio. The TX ends
    /// `missed` once that owner finishes.
    far_blocked: bool = false,
    /// The association pause holds: windows open no RX until its release.
    hold_windows: bool = false,
    /// A TX that the pause's own Sleep ended asked for idle RX after it. The
    /// pause restores that at its release (esp-openthread.md proposal 15).
    idle_owed: bool = false,
    /// The CPU clock and the build keep the timed operations' budgets. Only
    /// `Radio.init` decides that (portable_qualification.zig).
    offered: bool = false,
    // The bench's fields come last, so that other images keep this layout.
    /// Added to the stage lead.
    bench_extra_lead_us: if (enhanced_mac.launch_probe) u32 else void = if (enhanced_mac.launch_probe) 0 else {},
    /// Admit each scan as one detection of its whole time.
    bench_scan_whole: if (enhanced_mac.launch_bench) bool else void = if (enhanced_mac.launch_bench) false else {},
};

// Select the entire extension together. Appending void fields to State would
// still perturb Zig's auto layout for the existing fields in opt-out builds.
const ExtendedLifecycle = struct {
    base: Lifecycle = lifecycle_default,
    security: if (enhanced) keys.State else void = if (enhanced) .{} else {},
    security_results: if (enhanced) enhanced_mac.Results else void = if (enhanced) .{} else {},
    entropy_drawing: if (entropy_enabled) bool else void = if (entropy_enabled) false else {},
    entropy_end: if (entropy_enabled) ?portable_entropy.End else void = if (entropy_enabled) null else {},
    // The rest comes last, so that entropy images without the opt-in keep this layout.
    timed: if (enhanced) Timed else void = if (enhanced) .{} else {},
    /// The peers of `security` as the ACK step compares them.
    peers: if (enhanced) ack_first.Peers else void = if (enhanced) .{} else {},
    /// `wire.validate_tx` of the staged frame, taken before the mask.
    staged_valid: if (enhanced) bool else void = if (enhanced) false else {},

    /// The task that calls the setters is the only writer of what they change,
    /// so each prepares its change outside the mask and publishes it here.
    /// `next` was made from a copy of the installed keys. The interrupt may
    /// have taken or returned a counter since.
    pub fn publish_keys(self: *ExtendedLifecycle, next: *keys.Keys) linksection(masked_text("portable_core.ExtendedLifecycle.publish_keys")) void {
        const installed = &self.security.keys;
        for (&next.slots) |*slot| for (&installed.slots) |*old| {
            if (slot.identity != 0 and slot.identity == old.identity) slot.next = old.next;
        };
        words.copy(std.mem.asBytes(installed), std.mem.asBytes(next));
    }

    /// `next` holds the CSL peer and the probes, and `peers` what the ACK
    /// step compares, made from them.
    pub fn publish_peers(self: *ExtendedLifecycle, next: *const keys.State, peers: *const ack_first.Peers) linksection(masked_text("portable_core.ExtendedLifecycle.publish_peers")) void {
        self.security.csl = next.csl;
        words.copy(std.mem.asBytes(&self.security.probes), std.mem.asBytes(&next.probes));
        words.copy(std.mem.asBytes(&self.peers), std.mem.asBytes(peers));
    }

    /// Every other change of the CSL or probing peers in `security` ends with this.
    pub fn rebuild_peers(self: *ExtendedLifecycle) void {
        self.peers.rebuild(&self.security);
    }
};

const PlainLifecycle = if (enhanced or entropy_enabled) ExtendedLifecycle else Lifecycle;
const plain_lifecycle_default: PlainLifecycle = if (enhanced or entropy_enabled) .{} else lifecycle_default;
/// An opt-in image keeps the record's storage beside the lifecycle an
/// opt-out image selects, which keeps the opt-out layout.
const RecordedLifecycle = struct {
    plain: PlainLifecycle = plain_lifecycle_default,
    record: FaultStorage = .{},
};

const EarlyStop = enum { none, timely, late };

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
    /// The STOP that `stop_ended_ack` issued and the handoff has yet to wait for.
    early_stop: if (parking_enabled) EarlyStop else void = if (parking_enabled) .none else {},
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
    // Aligned as `tx_dma` is, so that staging copies and compares whole words.
    staged_tx: if (enhanced) [128]u8 else void align(4) = undefined,
    outgoing_ack: [128]u8 align(4) = undefined,
    wake: bool = false,
    source_pending: bool = false,
    wake_serviced: bool = false,
    dispatch_fault: bool = false,
    applying_settings: ?u2 = null,
    poll_credit: bool = false,
    lifecycle: if (recording) RecordedLifecycle else PlainLifecycle = if (recording) .{} else plain_lifecycle_default,
    now: u64 = 0,
    rssi_sample: i8 = 0,
    sensitivity_dbm: i8 = if (enhanced) rx_metrics.sensitivity(is_h2) else -104,
    entropy: u32 = 1,
    backoff_exhausted: bool = false,

    /// What the image can offer at the qualified CPU clock and build.
    pub const capabilities: Radio.Capabilities = .{
        .energy_scan = true,
        .enhanced_ack = enhanced,
        .transmit_security = enhanced,
        .csma_backoff = true,
        .transmit_retries = true,
        .ack_timeout = true,
        .sleep_to_tx = true,
        .rx_on_when_idle = true,
        .src_match = true,
        .transmit_timing = enhanced,
        .receive_timing = enhanced,
        .receive_after_transmit = enhanced,
    };

    /// The lifecycle an opt-out image selects: `Lifecycle` or `ExtendedLifecycle`.
    pub inline fn extension(self: anytype) @TypeOf(if (recording) &self.lifecycle.plain else &self.lifecycle) {
        return if (recording) &self.lifecycle.plain else &self.lifecycle;
    }

    /// The record's storage. Only an opt-in image reaches it.
    inline fn faults(self: *State) *FaultStorage {
        return &self.lifecycle.record;
    }

    /// Whether the record holds a batch's first fault.
    pub fn fault_record_full(self: *const State) linksection(".iram1.esp154") bool {
        return recording and self.lifecycle.record.full;
    }

    /// Every executor's `read` but the startup read notes the raw words it
    /// sampled and its kind here, under the executor mask. Only an opt-in
    /// image calls it.
    pub inline fn note_raw_read(self: *State, kind: Read, mac: [4]u32) void {
        if (recording) self.faults().last_read = .{ .mac = mac, .read = kind };
    }

    /// The record, left in place. The caller holds the executor mask.
    pub fn peek_fault_record(self: *const State) ?fault_record.Record {
        return if (recording and self.lifecycle.record.full) self.lifecycle.record.record else null;
    }

    /// The batches lost since the last take, left in place.
    pub fn fault_record_lost(self: *const State) u32 {
        return if (recording) self.lifecycle.record.lost else 0;
    }

    /// Return the record and the batches lost since the last take, empty
    /// both, and close an open batch. The caller holds the executor mask.
    pub fn take_fault_record(self: *State) fault_record.Taken {
        if (recording) return self.take_recorded() else return .{ .record = null, .lost = 0 };
    }

    fn take_recorded(self: *State) fault_record.Taken {
        const storage = self.faults();
        const taken: fault_record.Taken = .{ .record = if (storage.full) storage.record else null, .lost = storage.lost };
        storage.full = false;
        // Take closes an open batch, as poll does: a later fault of the
        // recovery opens a new batch instead of going uncounted.
        storage.open = false;
        storage.holds_open = false;
        storage.lost = 0;
        return taken;
    }

    /// Poll of `.fault` and Enable close the open batch. The record stays.
    inline fn close_fault_batch(self: *State) void {
        if (recording) {
            self.faults().open = false;
            self.faults().holds_open = false;
        }
    }

    /// Name what a capture from here on runs in: a dispatch, or the pair
    /// reset outside one. Neither inherits the STOP part of an earlier one.
    inline fn begin_capture_context(self: *State, origin: fault_record.Origin) void {
        if (recording) {
            const storage = self.faults();
            storage.origin = origin;
            storage.dispatch_phase = self.phase;
            storage.stop = .{};
        }
    }

    /// Name the deadline the next fault's check compared against.
    inline fn note_check(self: *State, role: ?Role, target: u64) void {
        if (recording) self.faults().check = .{ .role = role, .target = target };
    }

    inline fn capture_fault(self: *State, reason: Radio.FaultReason, site: SiteArg) void {
        if (recording) {
            const start = cost_begin();
            self.capture(reason, site);
            self.cost_end(.capture, start);
        }
    }

    /// The cycle counter at the start of a measured span.
    inline fn cost_begin() CostMark {
        return if (measuring) fault_record.cycles() else {};
    }

    inline fn cost_end(self: *State, span: fault_record.CostSpan, start: CostMark) void {
        if (measuring) self.faults().cost.spans[@backingInt(span)].add(fault_record.cycles() -% start);
    }

    /// The per-frame cost counters. The caller holds the executor mask.
    pub fn fault_record_cost(self: *const State) fault_record.Cost {
        return if (measuring) self.lifecycle.record.cost else .{};
    }

    /// Zero the per-frame cost counters. The caller holds the executor mask.
    pub fn reset_fault_record_cost(self: *State) void {
        if (measuring) self.faults().cost = .{};
    }

    /// The record's single writer, by the batch rule. It runs under the
    /// executor mask before any teardown of the fault it records.
    fn capture(self: *State, reason: Radio.FaultReason, site: FaultSite) linksection(".iram1.esp154") void {
        const storage = self.faults();
        const check = storage.check;
        storage.check = .{};
        if (storage.open) {
            if (storage.holds_open) storage.record.later +|= 1;
            return;
        }
        storage.open = true;
        storage.batch +%= 1;
        if (storage.full) {
            storage.lost +|= 1;
            return;
        }
        storage.full = true;
        storage.holds_open = true;
        const settlement = &storage.settlement;
        const in_settlement = settlement.active;
        const terminal = if (in_settlement) settlement.terminal else self.timers[@backingInt(Timer.terminal)];
        const continuation = if (in_settlement) settlement.continuation else self.timers[@backingInt(Timer.continuation)].role;
        const code = fault_record.code;
        const optional_code = fault_record.optional_code;
        const sample = storage.sample;
        storage.record = .{
            .now = self.now,
            .check_target = check.target,
            .terminal_target = terminal.target,
            .stop_target = storage.stop.target,
            .arm = self.arm,
            .terminal_generation = terminal.generation,
            .batch = storage.batch,
            .sample_age_us = if (sample) |s| saturating_age(self.now, s.at) else fault_record.no_sample,
            .mac = if (sample) |s| s.mac else @splat(0),
            .tx = self.tx_part(),
            .rx = self.rx_part(),
            .measurement = self.measurement_part(),
            .routed = if (sample) |s| @bitCast(s.routed) else 0,
            .flags = .{
                .in_settlement = in_settlement,
                .live_evidence = in_settlement and settlement.live,
                .checking_retirement = self.checking_retirement,
                .retiring_data_held = self.retiring_data != null,
                .retiring_peer_held = self.retiring_peer != null,
                .recovering = self.recovering,
                .quarantined = self.quarantined,
                .tx_queued = self.in_q(),
            },
            .site = site,
            .reason = code(reason),
            .phase = code(self.phase),
            .entry_phase = code(if (in_settlement) settlement.phase else storage.dispatch_phase),
            .mode = if (in_settlement) optional_code(@as(?Settlement, settlement.mode)) else 0,
            .close = if (in_settlement) optional_code(settlement.close) else 0,
            .retiring = optional_code(self.retiring),
            .origin = storage.origin,
            .terminal_role = optional_code(terminal.role),
            .continuation_role = optional_code(continuation),
            .check_role = optional_code(check.role),
            .rx_reason = if (sample) |s| s.rx_reason else 0,
            .tx_reason = if (sample) |s| s.tx_reason else 0,
            .tx_security_reason = if (sample) |s| s.tx_security_reason else 0,
            .sample_kind = if (sample) |s| optional_code(@as(?Read, s.read)) else 0,
            .stop_producer = optional_code(storage.stop.producer),
            .stop_flags = storage.stop.flags,
            .channel = self.active_channel(),
            .later = 0,
            .reserved = 0,
        };
    }

    fn saturating_age(now: u64, at: u64) linksection(".iram1.esp154") u32 {
        const age = now -% at;
        if (@as(i64, @bitCast(age)) < 0) return 0;
        return std.math.cast(u32, age) orelse std.math.maxInt(u32);
    }

    fn active_channel(self: *const State) linksection(".iram1.esp154") u8 {
        if (self.tx) |tx| return tx.config.channel;
        if (self.measurement) |m| return m.channel;
        if (self.data) |d| return d.channel;
        return self.channel;
    }

    fn header_of(bytes: []const u8) linksection(".iram1.esp154") [3]u8 {
        var header: [3]u8 = @splat(0);
        const n = @min(bytes.len, header.len);
        @memcpy(header[0..n], bytes[0..n]);
        return header;
    }

    /// The live TX as a record part. Its bytes come from the buffer the
    /// caller staged, which holds this TX's frame until its terminal is
    /// polled. A launch the executor drops leaves an earlier frame in
    /// `tx_dma` in an image with the enhanced MAC. A launch that runs seals
    /// the staged frame past its first three bytes, so the header is also
    /// the one on air.
    fn live_tx_part(self: *const State, status: ?Radio.TxStatus) linksection(".iram1.esp154") fault_record.TxPart {
        const tx = &self.tx.?;
        return .{
            .arm = self.arm,
            .context = if (status == null) .live else .ended,
            .channel = tx.config.channel,
            .phase = fault_record.code(self.phase),
            .status = fault_record.optional_code(status),
            .attempts = tx.attempts,
            .flags = .{ .started = tx.started, .seen_on_air = tx.seen_on_air, .ack_requested = tx.config.ack_wait_us != 0 },
            .length = tx.request.len,
            .header = header_of(self.tx_bytes(tx.request.len)),
        };
    }

    fn tx_part(self: *const State) linksection(".iram1.esp154") fault_record.TxPart {
        if (self.tx != null) return self.live_tx_part(null);
        const ended = self.lifecycle.record.ended_tx orelse return .{};
        var part = ended.part;
        part.age_us = saturating_age(self.now, ended.at);
        return part;
    }

    /// The data context as a record part. `end` says how far the caller
    /// proved the frame in RX DMA. RX DMA is marked after END only when the
    /// caller proved it; a live context, or an ended one with END complete,
    /// takes it marked unproven otherwise. Any other ended one takes no bytes.
    fn live_rx_part(self: *const State, end: RxEnd, ended: bool) linksection(".iram1.esp154") fault_record.RxPart {
        const data = &self.data.?;
        var part: fault_record.RxPart = .{
            .arm = self.arm,
            .context = if (ended) .ended else .live,
            .channel = data.channel,
            .phase = fault_record.code(self.phase),
            .origin = fault_record.code(data.origin),
            .flags = .{
                .sfd = data.sfd != null,
                .owned = data.owned,
                .saved = data.saved != null,
                .end_seen = end.seen or data.saved != null,
                .end_complete = end.complete or data.saved != null,
                .ack_pending = data.pending,
            },
        };
        if (data.saved) |frame| {
            part.header_source = .saved;
            part.length = @intCast(@min(frame.bytes.len, 255));
            part.header = header_of(frame.bytes);
        } else if (end.complete or !ended) {
            part.header_source = if (end.proven) .rx_dma_after_end else .rx_dma_unproven;
            if (wire.decode_rx_dma(&self.rx_dma)) |dma| {
                part.length = @intCast(@min(dma.bytes.len, 255));
                part.header = header_of(dma.bytes);
            }
        }
        return part;
    }

    fn rx_part(self: *const State) linksection(".iram1.esp154") fault_record.RxPart {
        if (self.data != null) {
            const settlement = &self.lifecycle.record.settlement;
            const live = settlement.active and settlement.live;
            return self.live_rx_part(.{
                .seen = live and settlement.end_seen,
                .complete = live and settlement.end_complete,
                .proven = live and settlement.end_proven,
            }, false);
        }
        const ended = self.lifecycle.record.ended_rx orelse return .{};
        var part = ended.part;
        part.age_us = saturating_age(self.now, ended.at);
        return part;
    }

    fn measurement_part(self: *const State) linksection(".iram1.esp154") fault_record.MeasurementPart {
        if (self.measurement) |m| return .{
            .arm = self.arm,
            .context = .live,
            .channel = m.channel,
            .operation = fault_record.code(m.operation),
        };
        return self.lifecycle.record.ended_measurement orelse .{};
    }

    /// Teardown snapshots: the last point each context's fields exist.
    inline fn snapshot_tx(self: *State, status: Radio.TxStatus) void {
        if (recording) {
            const start = cost_begin();
            self.faults().ended_tx = .{ .part = self.live_tx_part(status), .at = self.now };
            self.cost_end(.snapshot_tx, start);
        }
    }

    inline fn snapshot_rx(self: *State, end: RxEndArg) void {
        if (recording) {
            const start = cost_begin();
            self.faults().ended_rx = .{ .part = self.live_rx_part(end, true), .at = self.now };
            self.cost_end(.snapshot_rx, start);
        }
    }

    inline fn snapshot_measurement(self: *State) void {
        if (recording) {
            const start = cost_begin();
            var part = self.measurement_part();
            part.context = .ended;
            self.faults().ended_measurement = part;
            self.cost_end(.snapshot_measurement, start);
        }
    }

    /// Whether this radio serves timed TX and receive windows.
    pub fn offers_timing(self: *const State) linksection(masked_text("portable_core.State.offers_timing")) bool {
        return if (enhanced) self.extension().timed.offered else false;
    }

    /// `capabilities`, without the timed ones where they are not offered.
    pub fn reported_capabilities(self: *const State) Radio.Capabilities {
        var reported = capabilities;
        reported.transmit_timing = self.offers_timing();
        reported.receive_timing = self.offers_timing();
        return reported;
    }

    pub inline fn lifecycle_state(self: anytype) @TypeOf(if (enhanced or entropy_enabled) &self.extension().base else self.extension()) {
        return if (enhanced or entropy_enabled) &self.extension().base else self.extension();
    }

    pub inline fn notification(self: *const State) ?Radio.Notify {
        return if (parking_enabled) self.lifecycle_state().callback else self.lifecycle_state().*;
    }

    inline fn set_notification(self: *State, callback: ?Radio.Notify) void {
        if (parking_enabled) self.lifecycle_state().callback = callback else self.lifecycle_state().* = callback;
    }

    pub fn settings(self: *const State) linksection(".iram1.esp154") *const Settings {
        return &self.generations[self.settings_index];
    }

    pub fn arm_settings(self: *const State) linksection(".iram1.esp154") *const Settings {
        return &self.generations[self.data.?.settings_pin];
    }

    pub fn logical_state(self: *const State) linksection(masked_text("portable_core.State.logical_state")) Radio.State {
        if (self.phase == .D) return .disabled;
        if (self.tx != null) return .transmit;
        if (self.measurement) |m| return m.projection;
        if (self.data != null or self.explicit != null or self.response != null or self.idle_requested) return .receive;
        return .sleep;
    }

    /// Whether the MAC works or wants to. Unlike `logical_state`, a CCA or an entropy
    /// measurement from Sleep counts. Inlined into the end of every service.
    pub inline fn activity(self: *const State) @import("../coex_sleep_status.zig").Activity {
        if (self.phase == .D) return .off;
        const quiet = self.phase == .I and self.tx == null and self.measurement == null and self.data == null and
            self.explicit == null and self.response == null and !self.idle_requested and
            !self.in_q();
        return if (quiet) .asleep else .awake;
    }

    pub fn stage_tx(self: *State, bytes: []const u8) Radio.Error!u8 {
        try self.check_tx_staging(false);
        return self.copy_tx(bytes);
    }

    /// Whether the task may copy a frame into the staging slot now. A
    /// submission that cannot copy is Busy at once: passing the uncopied
    /// length on would make dispatch report InvalidFrame for a valid frame
    /// once DMA retirement or the end of a park frees the slot.
    pub fn check_tx_staging(self: *const State, pair_parked: bool) linksection(masked_text("portable_core.State.check_tx_staging")) error{Busy}!void {
        if (pair_parked or self.tx_dma_live or self.queue.credits[@backingInt(Operation.tx)] != null)
            return error.Busy;
    }

    pub fn copy_tx(self: *State, bytes: []const u8) Radio.Error!u8 {
        if (bytes.len > Radio.max_frame_len) return error.InvalidFrame;
        const staging = self.tx_staging();
        staging[0] = @intCast(bytes.len + Radio.fcs_len);
        @memcpy(staging[1..][0..bytes.len], bytes);
        @memset(staging[bytes.len + 1 ..][0..Radio.fcs_len], 0);
        if (comptime enhanced) self.extension().staged_valid = if (wire.validate_tx(bytes)) true else |_| false;
        return @intCast(bytes.len);
    }

    pub inline fn tx_staging(self: *State) *[128]u8 {
        return if (enhanced) &self.staged_tx else &self.tx_dma;
    }

    fn tx_bytes(self: *const State, len: u8) linksection(".iram1.esp154") []const u8 {
        return if (enhanced) self.staged_tx[1..][0..len] else self.tx_dma[1..][0..len];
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
        var filter = settings_for_arm.filter;
        if (comptime enhanced) filter.coordinator = filter.coordinator or filter.accept_unaddressed;
        out.add(.{ .configure_rx = .{ .channel = channel, .auto_ack = !filter.promiscuous, .filter = filter, .ack_power = settings_for_arm.power_on(channel) } });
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
        if (self.measurement != null and !self.resume_scan(executor, out)) return;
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
            self.sample_launch(executor);
            self.begin_attempt(out);
        }
        if (self.backoff_exhausted) self.finish_tx(out, .channel_access_failure, null);
        if (self.tx) |tx| {
            if (self.timers[@backingInt(Timer.continuation)].role == .slot and !self.launch_due_slot(executor, out))
                self.listen(executor, out, hold, .backoff, tx.config.channel);
            return;
        }
        if (self.response) |channel| {
            self.listen(executor, out, hold, .response, channel);
        } else if (self.explicit) |request| {
            self.listen(executor, out, hold, .ordinary, request.channel);
        } else if (self.idle_requested and self.idle_enabled()) {
            self.listen(executor, out, hold, .ordinary, self.channel);
        } else if (if (comptime enhanced) self.desired_window() else null) |window| {
            // A due window listens only where the continuation would
            // otherwise choose I (esp-openthread.md proposal 7, "Yield").
            self.listen(executor, out, hold, .window, window.channel);
        } else {
            self.phase = .I;
        }
    }

    /// Launch the CCA of a backoff slot that is already due. RX would only be
    /// stopped again, which can take longer than the slot. False: listen.
    fn launch_due_slot(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") bool {
        // Record the slot before consuming it so its absolute target survives.
        self.flush(executor, out);
        // A clock fault published by the flush has already ended the TX.
        if (self.phase == .D) return true;
        const slot = self.timers[@backingInt(Timer.continuation)];
        if (timing.compare_us(executor.clock(), slot.target) != null) return false;
        self.timer_stop(out, .continuation);
        self.now = executor.clock();
        self.launch_tx(out);
        return true;
    }

    /// The due window that may listen now: none while the association
    /// pause holds, and while Q is set only the window it keeps. Callers on
    /// paths images without the opt-in compile test `enhanced` first, so a
    /// runtime null does not change those images' code.
    fn desired_window(self: *const State) linksection(".iram1.esp154") ?Window {
        if (comptime !enhanced) return null;
        const timed = &self.extension().timed;
        if (timed.hold_windows) return null;
        const window = timed.current orelse return null;
        if (timed.queued) |queued| if (!queued.keep_window) return null;
        return window;
    }

    fn idle_enabled(self: *const State) linksection(".iram1.esp154") bool {
        return if (self.applying_settings) |index| self.generations[index].idle else self.settings().idle;
    }

    /// The R or B intent that a restart would serve, as resume_rx selects it.
    fn rx_intent(self: *const State) linksection(".iram1.esp154") bool {
        if (self.tx != null) return self.timers[@backingInt(Timer.continuation)].role == .slot;
        if (self.measurement != null) return false;
        return self.response != null or self.explicit != null or (self.idle_requested and self.idle_enabled()) or
            (enhanced and self.desired_window() != null);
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

    /// The generation of a running RX break hold's compare.
    pub inline fn rx_hold_generation(self: *const State) ?u32 {
        const compare = &self.timers[@backingInt(Timer.terminal)];
        return if (compare.role == .rx_hold) compare.generation else null;
    }

    /// The two TIMER1 roles that are not terminal waits.
    inline fn is_hold(role: ?Role) bool {
        return role == .rx_hold or role == .scan_hold;
    }

    /// Admitted producers, the backoff slot, Close, park and fault retire
    /// a hold. Other TIMER1 roles never do.
    fn retire_hold(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        self.hold.pending = false;
        self.hold.restart_owed = false;
        if (is_hold(self.timers[@backingInt(Timer.terminal)].role)) self.timer_stop(out, .terminal);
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

    fn release_data(self: *State, out: *Actions, quarantine: bool, end: RxEndArg) linksection(".iram1.esp154") void {
        if (self.data == null) return;
        self.snapshot_rx(end);
        const data = self.data.?;
        self.data = null;
        if (self.checking_retirement and !quarantine) {
            self.retiring_data = data.slot;
        } else {
            self.queue.slots[data.slot] = if (quarantine) .quarantined else .free;
            if (!quarantine) out.add(.{ .release_rx = data.slot });
        }
    }

    fn publish_rx(self: *State, out: *Actions, flags: bool) linksection(".iram1.esp154") void {
        self.snapshot_rx(no_rx_end);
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
        // producer's wait never retires a hold.
        const role = self.timers[@backingInt(Timer.terminal)].role;
        if (role != .stop and !is_hold(role))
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

    fn reject_data(self: *State, out: *Actions, bits: Bits, evidence: *const Evidence, stopped: bool, end: RxEndArg) linksection(".iram1.esp154") void {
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
                    self.snapshot_rx(end);
                    self.data = null;
                    return self.finish_wait(out);
                }
            }
        }
        self.release_data(out, false, end);
        return self.finish_wait(out);
    }

    fn finish_data(self: *State, out: *Actions, bits: Bits, evidence: *const Evidence, mode: Settlement, failed: bool, answered: if (enhanced) Answered else void) linksection(".iram1.esp154") void {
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
        // The record trusts RX DMA after END by the same proof.
        const end: RxEndArg = if (recording)
            rx_end(bits.rx_end, evidence.rx_dma_finished, !evidence.rx_receiving and !competing_sfd)
        else {};
        if (reject_without_completion(bits, reason) and keep_listening) return self.unclaim_rx(out);
        if ((keep_listening and !restart_end) or disposition == .reject or (!stopped and reason == 1))
            return self.reject_data(out, bits, evidence, stopped, end);
        if (restart_end) self.unclaim_rx(out);
        if (!restart_end and (bits.rx_sfd or evidence.rx_owned or (bits.rx_end and evidence.rx_dma_finished)))
            self.claim_rx(out, if (bits.rx_sfd) self.now else null, !stopped and !bits.rx_end and !bits.rx_abort and !bits.our_ack and !failed);
        if (!bits.rx_end or !evidence.rx_dma_finished) {
            if (disposition == .fault or own_reason or bits.our_ack) self.fault(out, .producer_revocation, fault_site(.data_unfinished));
            return;
        }
        const data = &self.data.?;
        // A sample that the ACK step refused is parsed here.
        if (comptime enhanced) if (answered.answer.parse == .unseen) answered.answer.read(&self.rx_dma);
        var frame = if (if (comptime enhanced) answered.answer.frame else wire.decode_rx_dma(&self.rx_dma)) |dma|
            receive_frame(dma, data.channel, data.sfd orelse (self.now -| ((dma.bytes.len + Radio.fcs_len) * 32)))
        else
            null;
        const filter = self.arm_settings().filter;
        const reception = if (comptime enhanced)
            answered.answer.receive(&self.arm_settings().filter, evidence.crc_good)
        else if (frame) |f| wire.receive(filter, f.bytes, evidence.crc_good) else wire.Reception{};
        if (restart_end and !reception.deliver) return self.reject_data(out, bits, evidence, stopped, end);
        // Only a classified RX_DONE on an auto-ACK arm can leave an
        // autonomous ACK to retire without a software ACK obligation.
        if (!stopped and self.checking_retirement and !filter.promiscuous and reception.ack == .none)
            self.retiring_rx_unowed_ack = true;
        if (!reception.deliver) {
            self.release_data(out, false, end);
            self.finish_wait(out);
            if (disposition == .fault or bits.our_ack or own_reason) self.fault(out, .producer_revocation, fault_site(.data_undelivered));
            return;
        }
        if (disposition == .fault) return self.fault(out, .producer_revocation, fault_site(.data_deliverable_abort));
        // The MAC can return to RX on this arm and fill RX DMA before STOP.
        // Preserve the accepted frame in its reserved result slot.
        if (comptime enhanced) frame.?.rssi = rx_metrics.rssi(is_h2, frame.?.rssi, answered.rssi_offset);
        const bytes = self.queue.bytes(data.slot)[0..frame.?.bytes.len];
        if (comptime enhanced) words.copy(bytes, frame.?.bytes) else @memcpy(bytes, frame.?.bytes);
        frame.?.bytes = bytes;
        data.saved = frame;
        if (reception.ack == .none) {
            self.publish_rx(out, false);
            self.finish_wait(out);
            if (bits.our_ack or own_reason) self.fault(out, .producer_revocation, fault_site(.data_unowed_ack));
            return;
        }
        if (comptime enhanced) {
            const answer = answered.answer;
            data.pending = answer.pending;
            data.saved.?.ack_security = answer.security();
            // Without the step's notify a completion claims an ACK that nobody
            // sent. A reason that reports the ACK as lost earns none from it.
            if (reception.ack == .enhanced and answer.outcome != .notified and bits.our_ack and
                reason != 16 and reason != 18 and reason != 19)
            {
                self.phase = .A;
                return self.fault(out, .producer_revocation, fault_site(.ack_stop_unlaunched));
            }
            switch (answer.outcome) {
                .none => if (reception.ack == .enhanced and (reason == 19 or self.ack_cut(self.now))) {
                    self.finish_unlaunched_ack(out, self.checking_retirement and !stopped);
                    if (mode == .stopped or evidence.quiescent) out.clear_security = true;
                    if (observe_probes) self.queue.last_observation().cause = .own_ack_abort;
                    return;
                },
                // C3 and C4 end a frame whose clock read failed.
                .unanswered, .withheld => if (!failed) {
                    if (answered.engine_stuck) {
                        self.phase = .A;
                        return self.fault(out, .producer_revocation, fault_site(.security_engine_stuck));
                    }
                    if (answer.outcome == .withheld) self.wake = true;
                    return self.finish_unlaunched_ack(out, true);
                },
                .notified => data.engine_ack = answer.seal == .engine,
            }
        }
        self.phase = .A;
        // C6 can report TX_ACK_STOP while waiting for enhanced ACK Notify.
        // With RX_DONE first serviced here, software never launched that
        // ACK, so a completion claims one nobody sent. The abort itself is
        // the issued STOP's, verified or not: an unverified STOP faults
        // with the deferred radio_timeout after this settles.
        if (!enhanced and ack_stop and stopped and reception.ack != .legacy and bits.our_ack)
            return self.fault(out, .producer_revocation, fault_site(.ack_stop_unlaunched));
        if (stopped or failed or bits.our_ack or own_reason) return;
        if (comptime enhanced) {
            // The ACK step has sent this ACK, or written the pending bit of one
            // that the MAC sends by itself.
            if (reception.ack == .enhanced and answered.answer.outcome != .notified) {
                if (self.own_ack_dma_live) return self.fault(out, .producer_revocation, fault_site(.enhanced_ack_dma_busy));
                return self.finish_unlaunched_ack(out, true);
            }
            return self.timer_arm(out, .terminal, .own_ack, own_ack_watchdog_us);
        }
        const pending = self.arm_settings().pending(frame.?.bytes);
        data.pending = pending;
        self.timer_arm(out, .terminal, .own_ack, own_ack_watchdog_us);
        if (reception.ack == .legacy) {
            out.add(.{ .pending_bit = pending });
        } else {
            if (self.own_ack_dma_live) return self.fault(out, .producer_revocation, fault_site(.enhanced_ack_dma_busy));
            wire.enhanced_ack(&self.outgoing_ack, frame.?.bytes, pending) catch
                return self.fault(out, .producer_revocation, fault_site(.enhanced_ack_build));
            out.add(.install_own_ack_dma);
            out.add(.fence);
            out.add(.notify_enhanced_ack);
        }
    }

    /// A version-2 ACK is not built at the launch stage, nor while Q is set
    /// if the longest ACK would not end before the far stage: the frame is
    /// delivered unACKed (esp-openthread.md table 3, RX_DONE in Q).
    pub fn ack_cut(self: *const State, now: u64) linksection(".iram1.esp154") bool {
        const timed = &self.extension().timed;
        if (timed.launching) return true;
        const queued = timed.queued orelse return false;
        return !before_cutoff(now +% own_ack_air_us, far_stage(timed, queued.tick));
    }

    /// The enhanced ACK in the DMA buffer, without its FCS.
    pub fn own_ack_octets(self: *const State) []const u8 {
        const dma = self.outgoing_ack[if (enhanced) ack_first.phr_at else 0..];
        return dma[1..][0 .. dma[0] - Radio.fcs_len];
    }

    fn finish_unlaunched_ack(self: *State, out: *Actions, retire: bool) linksection(".iram1.esp154") void {
        if (retire) {
            // The MAC can still be waiting for Notify. Verify STOP with its
            // own deadline, since there was no on-air terminal to time from.
            self.retiring = .own_ack;
            self.extension().security_results.ack_never_launched = true;
        }
        const origin = self.data.?.origin;
        self.publish_rx(out, false);
        self.finish_wait(out);
        self.phase = if (origin == .backoff) .B else .R;
    }

    /// Reason 19 is the security engine's refusal, so it loses only an ACK that the engine seals.
    fn own_ack_abort(self: *const State, arm: abort.Arm, reason: u8, stopped: bool) linksection(".iram1.esp154") abort.Disposition {
        if (enhanced and reason == 19 and self.data.?.engine_ack) return .lost_ack;
        return abort.classify(arm, reason, stopped);
    }

    fn finish_own_ack(self: *State, out: *Actions, bits: Bits, evidence: *const Evidence, mode: Settlement) linksection(".iram1.esp154") void {
        if (!bits.rx_abort and !bits.our_ack) return;
        const stopped = mode == .stopped or mode == .uncertain;
        // ACK_TX_DONE returns the MAC to RX. The final snapshot can expose
        // that completion together with the resulting RX_STOP.
        const arm: abort.Arm = if (evidence.rx_reason == 1) .data else .own_ack;
        const disposition = if (bits.rx_abort)
            self.own_ack_abort(arm, evidence.rx_reason, stopped)
        else
            null;
        if (disposition == .fault)
            return self.fault(out, .producer_revocation, fault_site(.own_ack_abort));
        if (comptime enhanced) {
            if (mode == .stopped or evidence.quiescent) out.clear_security = true;
        }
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

    pub fn launch_prepared_tx(self: *State, executor: anytype) linksection(".iram1.esp154") bool {
        const tx = &self.tx.?;
        const staged = self.staged_tx[0 .. @as(usize, tx.request.len) + 1 + Radio.fcs_len];
        return enhanced_mac.launch_tx(&self.extension().security, executor, &tx.sealing, &tx.request.security, &self.tx_dma, staged, self.settings().filter.extended, tx.config.chained);
    }

    fn spend_tx_counter(self: *State) linksection(".iram1.esp154") void {
        const tx = &self.tx.?;
        if (tx.sealing.taken == null) return;
        const plan = &tx.request.security;
        const header = self.tx_dma[1..][0..plan.payload];
        self.extension().security_results.record(header);
        if (tx.sealing.sealed) {
            const key = plan.live_key(&self.extension().security.keys);
            if (key) |live| self.extension().security.record_tx_seal(live, tx.sealing.taken.?.counter, header, plan.aux + 1, &plan.payload_digest);
        }
        tx.sealing.taken = null;
    }

    fn return_tx_counter(self: *State) linksection(".iram1.esp154") void {
        const tx = &self.tx.?;
        const taken = tx.sealing.taken orelse return;
        if (self.extension().security.keys.return_counter(tx.request.security.index, taken)) {
            tx.sealing.taken = null;
        } else {
            self.spend_tx_counter();
        }
        tx.sealing.counter = null;
    }

    /// End of SFD of the current attempt: the serviced SFD sample, or else
    /// the end-based estimate of table 5, so that a result outside the
    /// fault path never reports an attempt without its time.
    fn sfd_time(self: *const State, sampled: bool) linksection(".iram1.esp154") u64 {
        if (sampled) return self.now;
        const phr = @as(u64, self.tx.?.request.len) + Radio.fcs_len;
        return self.now -| ((1 + phr) * 32);
    }

    fn tx_started(self: *State, out: *Actions, captured: u64) linksection(".iram1.esp154") void {
        if (comptime enhanced) {
            // TX SFD evidence: a timed launch's route has done its work.
            self.disarm_launch(out);
            self.spend_tx_counter();
        }
        const tx = &self.tx.?;
        if (tx.started) return;
        tx.started = true;
        tx.attempts += 1;
        tx.last_sfd = captured;
        self.queue.start(.{ .timestamp_us = captured, .attempt = tx.attempts });
        out.add(.{ .publish_result = .tx_started });
    }

    fn finish_tx(self: *State, out: *Actions, settled: Radio.TxStatus, ack: ?*const Radio.RxFrame) linksection(".iram1.esp154") void {
        const status = if (comptime enhanced) blk: {
            self.disarm_launch(out);
            break :blk self.timed_status(settled);
        } else settled;
        // TX_DONE can advance C/T through W in this same snapshot. Save
        // that producer before publishing the terminal and dropping its phase.
        if (self.checking_retirement and self.retiring == null) {
            switch (self.phase) {
                .C, .T, .W => self.retiring = self.active_producer(),
                else => {},
            }
        }
        self.snapshot_tx(status);
        if (comptime enhanced) self.spend_tx_counter();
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
        const result = self.queue.terminal(.tx, slot);
        result.* = .{ .tx_done = .{
            .status = status,
            .timestamp_us = tx.last_sfd,
            .ack = if (ack) |frame| frame.* else null,
        } };
        if (comptime enhanced) result.tx_done.sent_header = self.extension().security_results.header();
        if (observe_probes) self.queue.last_observation().cause = switch (status) {
            .channel_access_failure => .cca_failed,
            .failed, .no_ack => tx.cause,
            else => null,
        };
        out.add(.{ .publish_result = .tx_done });
        const receive_after = if (comptime enhanced) receive_after_channel(&tx.request, status) else {};
        self.tx = null;
        self.retry_transmit = false;
        self.backoff_exhausted = false;
        self.finish_wait(out);
        self.timer_stop(out, .continuation);
        self.phase = .I;
        if (comptime enhanced) if (receive_after) |channel| self.apply_receive_after(out, channel);
    }

    /// The channel of idle RX after a TX that ends with `status`, or null.
    /// The caller of an aborted TX decides what its radio does next.
    inline fn receive_after_channel(request: *const Tx, status: Radio.TxStatus) ?u8 {
        return if (request.receive_after and status != .aborted) request.channel else null;
    }

    /// `receive(channel)` and `set_rx_on_when_idle(true)` at a TX terminal
    /// (esp-openthread.md proposal 15). The settlement's continuation
    /// starts the RX. While the association pause retires the TX nothing may
    /// listen, so idle RX is owed to its release instead.
    fn apply_receive_after(self: *State, out: *Actions, channel: u8) linksection(".iram1.esp154") void {
        const timed = &self.extension().timed;
        self.retire_window(out, false);
        self.explicit = null;
        self.channel = channel;
        if (timed.hold_windows) timed.idle_owed = true else self.idle_requested = true;
        // A setter in progress already copied the policy into its candidate.
        for (&self.generations) |*generation| generation.idle = true;
    }

    /// The RX request of the TX that is queued or on the radio.
    fn clear_receive_after(self: *State) linksection(".iram1.esp154") void {
        if (self.tx) |*tx| tx.request.receive_after = false;
        if (self.extension().timed.queued) |*queued| queued.request.receive_after = false;
    }

    /// Whether `call` answers for the RX after the TX itself. The association
    /// pause's own Sleep does not: its release restores that RX.
    fn supersedes_receive_after(self: *const State, call: *const Call) linksection(masked_text("portable_core.State.supersedes_receive_after")) bool {
        return switch (call.*) {
            .sleep => !self.extension().timed.hold_windows,
            .disable, .deinit => true,
            .setting => |setting| setting == .idle,
            else => false,
        };
    }

    /// The result of a timed C or T that a skew stop or a park ended
    /// (esp-openthread.md proposal 6, "Ending a timed launch").
    fn timed_status(self: *State, settled: Radio.TxStatus) linksection(".iram1.esp154") Radio.TxStatus {
        const timed = &self.extension().timed;
        const end = timed.end orelse return settled;
        timed.end = null;
        const tx = &self.tx.?;
        if (tx.request.timed == null) return settled;
        return switch (end) {
            // A skew-stopped launch is `missed`, or `failed` once settlement
            // after its STOP found SFD or TX_DONE evidence; never sent or acked.
            .skew => if (tx.started) .failed else if (settled == .channel_access_failure) settled else .missed,
            // A park without SFD or TX_DONE evidence; otherwise as untimed.
            .park => if (!tx.started and settled == .aborted) .missed else settled,
        };
    }

    /// Every end of a timed C or T before its TX SFD evidence stops TIMER0
    /// and disables the launch route before any other retirement.
    fn disarm_launch(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        if (comptime !enhanced) return;
        if (!self.extension().timed.route) return;
        self.extension().timed.route = false;
        out.add(.{ .timed = .launch_disarm });
    }

    /// End Q without a launch: no counter was taken, nothing went on air.
    fn finish_queued(self: *State, out: *Actions, status: Radio.TxStatus) linksection(".iram1.esp154") void {
        if (comptime !enhanced) return;
        const timed = &self.extension().timed;
        const queued = if (timed.queued) |*queued| queued else return;
        const receive_after = receive_after_channel(&queued.request, status);
        timed.queued = null;
        timed.far_blocked = false;
        const result = self.queue.terminal(.tx, null);
        // Zero: no attempt reached SFD. On the fault path `record_fault`
        // nulls it with every other timestamp of the dispatch.
        result.* = .{ .tx_done = .{ .status = status, .timestamp_us = 0 } };
        result.tx_done.sent_header = self.extension().security_results.header();
        out.add(.{ .publish_result = .tx_done });
        self.wake = true;
        if (receive_after) |channel| self.apply_receive_after(out, channel);
    }

    fn cancel_windows(self: *State) linksection(".iram1.esp154") void {
        if (comptime !enhanced) return;
        const timed = &self.extension().timed;
        timed.current = null;
        timed.next = null;
        if (timed.queued) |*queued| queued.keep_window = false;
    }

    /// Sleep ends a window whose start is reached and keeps the others, one
    /// already due included. Close has ended Q.
    fn sleep_windows(self: *State) linksection(".iram1.esp154") void {
        if (comptime !enhanced) return;
        const timed = &self.extension().timed;
        for ([_]*?Window{ &timed.current, &timed.next }) |slot| {
            if (slot.*) |window| if (!before_cutoff(self.now, window.start)) {
                slot.* = null;
            };
        }
    }

    fn disarm_deadline(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        if (comptime !enhanced) return;
        const timed = &self.extension().timed;
        if (timed.armed == null) return;
        timed.armed = null;
        out.add(.{ .timed = .deadline_disarm });
    }

    /// Q keeps the window open at its admission, and holds that window's
    /// successor back until the window's own end.
    fn keeps_window(self: *const State) linksection(".iram1.esp154") bool {
        const timed = &self.extension().timed;
        const queued = timed.queued orelse return false;
        return queued.keep_window and timed.current != null;
    }

    /// Window boundaries at `now` (esp-openthread.md proposal 7): the due
    /// window ends at its end; the next one falls due at its start less the
    /// window open lead and takes over, unless Q keeps the open one.
    fn advance_windows(self: *State, now: u64) linksection(".iram1.esp154") void {
        if (comptime !enhanced) return;
        const timed = &self.extension().timed;
        if (timed.current) |current| if (!before_cutoff(now, current.end)) {
            timed.current = null;
            if (timed.queued) |*queued| queued.keep_window = false;
        };
        const next = timed.next orelse return;
        if (self.keeps_window() or before_cutoff(now, window_due(next))) return;
        timed.next = null;
        timed.current = if (before_cutoff(now, next.end)) next else null;
    }

    /// Arm the radio deadline at the earliest live deadline, or disarm it
    /// (table 7, "Radio deadline").
    fn sync_deadline(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        if (comptime !enhanced) return;
        // The service that finds the ACK's terminal arms it (proposal 17).
        if (self.phase == .A) return;
        const timed = &self.extension().timed;
        var target: ?u64 = null;
        if (timed.queued) |queued| if (!timed.far_blocked) {
            target = far_stage(timed, queued.tick);
        };
        if (timed.current) |current| target = earliest(target, current.end);
        if (timed.next) |next| if (!self.keeps_window()) {
            target = earliest(target, window_due(next));
        };
        const at = target orelse return self.disarm_deadline(out);
        if (timed.armed) |armed| if (armed == at) return;
        timed.armed = at;
        out.add(.{ .timed = .{ .deadline_arm = at } });
    }

    fn earliest(a: ?u64, b: u64) linksection(".iram1.esp154") u64 {
        return if (a) |value| earlier(value, b) else b;
    }

    /// Q: a timed TX is queued (table 1).
    inline fn in_q(self: *const State) bool {
        return enhanced and self.extension().timed.queued != null;
    }

    /// A quiet arm that is not the one `resume_rx` would start now.
    pub fn arm_stale(self: *const State) linksection(".iram1.esp154") bool {
        if (comptime !enhanced) return false;
        const data = if (self.data) |*data| data else return false;
        if (data.owned or self.tx != null or self.measurement != null) return false;
        if (self.response) |channel| return data.origin != .response or data.channel != channel;
        if (self.explicit) |request| return data.origin != .ordinary or data.channel != request.channel;
        if (self.idle_requested and self.idle_enabled()) return data.origin != .ordinary or data.channel != self.channel;
        const window = self.desired_window() orelse return true;
        return data.origin != .window or data.channel != window.channel;
    }

    /// The current window listens now. It does not while a frame of an ended
    /// window, or of one on another channel, still owns the arm.
    fn serves_window(self: *const State) linksection(".iram1.esp154") bool {
        const window = self.extension().timed.current orelse return false;
        return self.window_arm() and self.data.?.channel == window.channel;
    }

    /// The RX arm in flight serves a receive window (PTI RX-AT, table 3).
    pub fn window_arm(self: *const State) bool {
        return enhanced and self.data != null and self.data.?.origin == .window;
    }

    /// Service the radio deadline (table 3): the window boundaries, then
    /// the far stage. `before` is the phase before this settlement, so an A
    /// or M owner that finished in it still makes the TX late. `launch` is
    /// false where a Close follows, which ends Q itself. Our ACK defers all
    /// of it to the service that finds the ACK's terminal.
    fn service_timed(self: *State, executor: anytype, out: *Actions, before: Phase, launch: bool) linksection(".iram1.esp154") void {
        if (comptime !enhanced) return;
        const timed = &self.extension().timed;
        if (self.phase == .D or parked(executor)) return;
        // A frame can hold a window arm past that window's end and record.
        if (timed.queued == null and timed.current == null and timed.next == null and timed.armed == null and
            !self.arm_stale()) return;
        if (self.phase == .A) {
            // The section that enters A has no time left: a deadline that is
            // due stays latched, and its interrupt follows the unmask.
            if (before == .A) self.defer_timed(out);
            return;
        }
        const now = executor.clock();
        // A clock fault is published by the flush; it ends Q and both windows.
        if (clock_fault_pending(executor)) return self.flush(executor, out);
        self.now = now;
        if (timed.armed) |target| if (!before_cutoff(now, target)) {
            timed.armed = null;
            out.add(.{ .timed = .deadline_clear });
        };
        self.advance_windows(now);
        if (timed.queued) |queued| if (launch and !before_cutoff(now, far_stage(timed, queued.tick))) {
            if (self.phase == .M) {
                // The owner finishes first; the TX is then late (table 3).
                timed.far_blocked = true;
            } else if (timed.far_blocked or before == .A or before == .M) {
                self.finish_late(out);
            } else {
                enhanced_mac.mark_launch(executor, .service);
                return self.launch_stage(executor, out);
            }
        };
        if (self.arm_stale()) {
            // The handoff can answer a frame, and the ACK's first latch is due
            // soon after: what is owed here runs before it, not behind it.
            self.flush(executor, out);
            if (self.handoff(executor, out, .quiet) == .fault) return;
        }
        self.sync_deadline(out);
        self.flush(executor, out);
    }

    /// In A: end the level of a deadline that is due, or its interrupt would
    /// repeat until the ACK ends, and note a TX that is late by then.
    fn defer_timed(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        const timed = &self.extension().timed;
        if (timed.armed) |target| if (!before_cutoff(self.now, target)) {
            timed.armed = null;
            out.add(.{ .timed = .deadline_clear });
        };
        if (timed.queued) |queued| {
            if (!before_cutoff(self.now, far_stage(timed, queued.tick))) timed.far_blocked = true;
        }
    }

    /// End the queued TX whose far stage found an A or M owner. It leaves
    /// Q here, so it ends a Sleep's suspension of the idle policy.
    fn finish_late(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        self.finish_queued(out, .missed);
        self.idle_requested = self.settings().idle;
    }

    /// A park can settle the owner that a late timed TX waited for. End that
    /// TX before listening resumes, so that idle RX goes before a window.
    fn finish_late_after_park(self: *State, out: *Actions) linksection(".iram1.esp154") void {
        if (self.extension().timed.far_blocked and self.phase != .A and self.phase != .M) self.finish_late(out);
    }

    /// From a TX command, or a launch tick, to its terminal deadline.
    inline fn terminal_budget(chained: bool, len: u8) u32 {
        return if (chained) terminal_chained_us + 4256 + 320 else terminal_direct_us + airtime(len) + 320;
    }

    /// The launch stage (esp-openthread.md proposal 6): retire the I, R or
    /// Rw owner, then make the timed-launch call for the queued TX.
    fn launch_stage(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") void {
        if (comptime !enhanced) return;
        const timed = &self.extension().timed;
        timed.launching = true;
        const retired = self.handoff(executor, out, .cancel);
        timed.launching = false;
        enhanced_mac.mark_launch(executor, .retired);
        if (retired == .fault or self.phase == .D) return;
        const queued = timed.queued orelse return;
        timed.queued = null;
        timed.far_blocked = false;
        // The TX leaves Q: it ends a Sleep's suspension of the idle policy.
        self.idle_requested = self.settings().idle;
        // An open window stays due and resumes after the TX; the response
        // window is dropped (table 7).
        self.retire_hold(out);
        self.retire_window(out, false);
        self.timer_stop(out, .continuation);
        self.timer_stop(out, .terminal);
        const config = queued.config;
        const wait_for_ack = config.ack_wait_us != 0;
        self.tx = .{ .request = queued.request, .config = config, .launch_time = queued.tick };
        self.entropy = if (queued.request.entropy == 0) 1 else queued.request.entropy;
        self.arm +%= 1;
        self.phase = if (config.chained) .C else .T;
        out.add(.clear_stale);
        self.route(out, hw_events.sender(wait_for_ack));
        out.add(.install_tx_dma);
        if (wait_for_ack) {
            self.tx.?.peer_slot = self.queue.acquire_slot(true);
            const slot = self.tx.?.peer_slot orelse {
                self.fault(out, .event_reservation, fault_site(.peer_slot_unavailable));
                return self.flush(executor, out);
            };
            out.add(.{ .install_peer_dma = slot });
        }
        // The call arms TIMER1 from its own clock read (table 7), never
        // through `.timer_arm`; the compare record follows it.
        const budget = terminal_budget(config.chained, queued.request.len);
        const compare = &self.timers[@backingInt(Timer.terminal)];
        compare.generation +%= 1;
        compare.target = queued.tick +% budget;
        compare.role = if (config.chained) .cca_tx else .tx;
        timed.route = true;
        out.add(.fence);
        out.add(.{ .timed = .{ .launch = .{ .config = config, .tick = queued.tick, .terminal_us = budget, .generation = compare.generation } } });
        self.sync_deadline(out);
        self.flush(executor, out);
        if (timed.end == .skew and self.tx != null and self.phase != .D) {
            // The call stopped TIMER0 after it overflowed: STOP the producer
            // and settle it as a skew-stopped launch.
            _ = self.handoff(executor, out, .cancel);
            self.wake = true;
            if (self.phase != .D) self.resume_listening(executor, out);
        }
        timed.end = null;
    }

    /// The executor's `.timed.launch` work after it has configured the MAC
    /// as for a launch command: prepare the frame, then the call's steps.
    pub fn run_timed_launch(self: *State, executor: anytype, call: TimedLaunchCall) linksection(".iram1.esp154") void {
        if (comptime !enhanced) return;
        enhanced_mac.mark_launch(executor, .configured);
        const tx = &self.tx.?;
        const staged = self.staged_tx[0 .. @as(usize, tx.request.len) + 1 + Radio.fcs_len];
        if (!enhanced_mac.prepare_timed_tx(&self.extension().security, executor, &tx.sealing, &tx.request.security, &self.tx_dma, staged, self.settings().filter.extended, call.config.chained, call.tick)) {
            // Refused before any command: neither timer nor the route started.
            self.extension().timed.route = false;
            self.extension().security_results.tx_refused = true;
            return;
        }
        enhanced_mac.mark_launch(executor, .prepared);
        self.extension().timed.outcome = enhanced_mac.timed_launch(executor, call.config.chained, call.tick, call.terminal_us, call.generation);
    }

    /// `transmit` with `tx_at_us` (table 4).
    fn admit_timed(self: *State, executor: anytype, out: *Actions, request: *const Tx, at: u64) linksection(masked_text("portable_core.State.admit_timed")) Radio.Error!void {
        const timed = &self.extension().timed;
        if (self.tx != null or self.measurement != null or timed.queued != null or
            self.queue.credits[@backingInt(Operation.tx)] != null) return error.Busy;
        switch (self.phase) {
            .I, .R, .A => {},
            else => return error.Busy,
        }
        if (request.retries != 0 or !wire.channel_valid(request.channel) or
            (request.cca and request.max_backoffs > 5)) return error.InvalidArgument;
        if (request.len > Radio.max_frame_len) return error.InvalidFrame;
        if (!self.extension().staged_valid) return error.InvalidFrame;
        const bytes = self.tx_bytes(request.len);
        const chained = request.cca;
        // This can run in A, so it copies the request once and by words: an
        // assignment can become a move by octets.
        timed.queued = .{
            .request = undefined,
            .config = .{
                .chained = chained,
                .channel = request.channel,
                .power = request.power orelse self.settings().power_on(request.channel),
                .threshold = self.settings().threshold,
                .cca_mode = .energy,
                .ack_wait_us = if (wire.ack_requested(bytes)) wire.ack_wait_us(bytes) else 0,
            },
            .tick = at -% enhanced_mac.timed_launch_offset_us(is_h2, chained),
            .keep_window = self.serves_window(),
        };
        errdefer timed.queued = null;
        const queued = &timed.queued.?;
        @memcpy(std.mem.asBytes(&queued.request), std.mem.asBytes(request));
        // One CCA at the launch: no backoff (table 3, busy CCA).
        queued.request.max_backoffs = 0;
        try queued.request.security.admit_hashed(&self.extension().security, bytes, if (request.resend) |*hashed| hashed else null);
        // In A the tail has no room for another read: the call's own sample
        // has just taken one.
        if (self.phase != .A) {
            self.now = executor.clock();
            if (clock_fault_pending(executor)) return error.Aborted;
        }
        const ahead: i64 = @bitCast(at -% self.now);
        if (ahead > enhanced_mac.timed_tx_horizon_us) return error.InvalidArgument;
        if (!self.queue.reserve(.tx, 2, self.data != null)) return error.Busy;
        out.add(.{ .reserve_operation = .{ .kind = .tx, .credits = 2 } });
        self.extension().security_results.begin();
        // Within the stage lead already: the launch stage runs now.
        self.service_timed(executor, out, self.phase, true);
        if (self.dispatch_fault) return;
        self.sync_deadline(out);
        self.flush(executor, out);
    }

    /// `receive_at` (esp-openthread.md proposal 7; table 4).
    fn receive_window(self: *State, executor: anytype, out: *Actions, request: ReceiveAt) linksection(masked_text("portable_core.State.receive_window")) Radio.Error!void {
        const timed = &self.extension().timed;
        if (request.duration == 0) {
            self.cancel_windows();
        } else {
            if (!wire.channel_valid(request.channel)) return error.InvalidArgument;
            const now = executor.clock();
            if (clock_fault_pending(executor)) return error.Aborted;
            self.now = now;
            self.advance_windows(now);
            // With an open window this queues its successor; without one
            // it replaces any pending window.
            timed.next = .{ .channel = request.channel, .start = request.start, .end = request.start +% request.duration };
            self.advance_windows(now);
        }
        // A park records the window only; restore opens it if still due.
        if (!parked(executor)) {
            const stale = self.arm_stale();
            if (stale and self.handoff(executor, out, .quiet) == .fault) return error.Aborted;
            // Only where the continuation would otherwise choose I (proposal 7).
            if (stale or (self.phase == .I and self.data == null and self.desired_window() != null)) {
                const arm = self.arm;
                self.resume_listening(executor, out);
                if (self.arm != arm) self.verify_start(executor, out);
                if (self.dispatch_fault) return error.Aborted;
            }
        }
        self.sync_deadline(out);
        self.flush(executor, out);
    }

    /// An entropy arm admitted in Q ends before the far stage (table 4).
    fn entropy_fits(self: *const State, executor: anytype) linksection(masked_text("portable_core.State.entropy_fits")) bool {
        if (comptime !enhanced) return true;
        const queued = self.extension().timed.queued orelse return true;
        const terminal = enhanced_mac.rx_ramp_us + portable_entropy.duration_us + 320;
        return before_cutoff(executor.clock() +% terminal, far_stage(&self.extension().timed, queued.tick));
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

    /// The launch reserve counts from here (esp-openthread.md table 5,
    /// "Untimed command delay"): the retirement before it has no part in it.
    inline fn sample_launch(self: *State, executor: anytype) void {
        if (comptime enhanced) self.now = executor.clock();
    }

    /// The first attempt of an admitted untimed TX. The call that submits it
    /// runs from flash, where other flash users decide how many lines miss the
    /// cache. Everything from the reserve's sample to the command is in RAM.
    fn start_tx(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") void {
        self.sample_launch(executor);
        self.begin_attempt(out);
        self.resume_listening(executor, out);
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
            const slot = tx.peer_slot orelse return self.fault(out, .event_reservation, fault_site(.peer_slot_unavailable));
            out.add(.{ .install_peer_dma = slot });
        }
        self.timer_arm(out, .terminal, if (config.chained) .cca_tx else .tx, terminal_budget(config.chained, tx.request.len) + enhanced_mac.tx_launch_reserve_us);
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
        if (comptime enhanced) if (bits.tx_abort and evidence.tx_reason == 19 and old_phase != .W) {
            if (mode == .stopped or evidence.quiescent) out.clear_security = true;
            if (bits.tx_sfd or bits.tx_end or evidence.tx_on_air)
                self.tx_started(out, self.sfd_time(bits.tx_sfd));
            return self.finish_tx(out, .failed, null);
        };
        const disposition = if (bits.tx_abort and !peer_reason) abort.classify(.sender, evidence.tx_reason, stopped) else null;
        self.tx.?.seen_on_air = self.tx.?.seen_on_air or evidence.tx_on_air;
        const observed_cca: ?CcaOutcome = if (disposition == .busy) .busy else if (disposition == .failed) .failed else null;
        const cca_outcome = self.tx.?.cca_outcome orelse observed_cca;
        if (old_phase != .W and (bits.tx_sfd or bits.tx_end or ((stopped or cca_outcome != null or bits.rx_abort) and self.tx.?.seen_on_air))) {
            self.tx_started(out, self.sfd_time(bits.tx_sfd));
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
            return self.fault(out, .producer_revocation, fault_site(.sender_abort));
        }
        if (cca_outcome) |outcome| {
            if (old_phase != .C or self.cca_conflicts(bits, evidence) or
                (bits.tx_abort and observed_cca != outcome and disposition != .stopped))
                return self.fault(out, .producer_revocation, fault_site(.cca_conflict));
            if (deferred_fault.* != null) return;
            self.finish_wait(out);
            if (!stopped and !evidence.quiescent) {
                self.tx.?.cca_outcome = outcome;
                self.retiring = .cca_tx;
                return;
            }
            self.tx.?.cca_outcome = null;
            if (comptime enhanced) {
                out.clear_security = true;
                self.return_tx_counter();
            }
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
            if (comptime enhanced) out.clear_security = true;
            if (wait == 0) return self.finish_tx(out, .sent, null);
            self.phase = .W;
            // The frame has ended, so the ACK has its whole wait from here. The
            // MAC's own timeout can come later than this deadline.
            if (!stopped and !bits.peer_ack and !peer_reason and deferred_fault.* == null) {
                self.timer_arm(out, .terminal, .peer, wait + 320);
            }
        }
        if (self.phase != .W) {
            if (!stopped and bits.peer_ack) self.fault(out, .producer_revocation, fault_site(.peer_ack_outside_wait));
            return;
        }
        if (!bits.peer_ack and !peer_reason and disposition != .stopped) return;
        // The MAC can report TX_STOP when the ACK watchdog retires the
        // TX/ACK sequencer after software has already processed TX_DONE.
        // That STOP explains it even unverified, which faults later with
        // the deferred radio_timeout.
        const peer_disposition = if (old_phase == .W and
            (close == .peer_timeout or evidence.software_peer_timeout) and stopped and
            peer_reason and evidence.tx_reason == abort.tx_stop)
            .stopped
        else if (peer_break)
            abort.Disposition.reject
        else if (peer_reason)
            abort.classify(.peer, evidence.tx_reason, stopped)
        else
            disposition;
        if (peer_disposition == .fault)
            return self.fault(out, .producer_revocation, fault_site(.peer_abort));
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
                        const response = can_resume and deferred_fault.* == null and !self.settings().idle and
                            !(enhanced and tx.request.receive_after) and wire.pending_response(sent, frame.bytes);
                        const channel = tx.config.channel;
                        self.finish_tx(out, .acked, &frame);
                        if (!stopped and evidence.peer_active == null)
                            return self.fault(out, .producer_revocation, fault_site(.peer_active_unknown_after_ack));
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
        if (!keep_waiting and evidence.peer_active == null) return self.fault(out, .producer_revocation, fault_site(.peer_active_unknown));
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
        const lead: u32 = if (tx.config.chained) terminal_chained_us else terminal_direct_us;
        // A timed launch counts from its tick, an untimed one from its service.
        const reserve = if (enhanced and tx.request.timed != null) 0 else enhanced_mac.tx_launch_reserve_us;
        const elapsed = self.now -% tx.launch_time;
        return @intCast((lead + airtime(tx.request.len) + 320 + reserve) -| elapsed);
    }

    fn start_detection(self: *State, out: *Actions, duration: u32) linksection(".iram1.esp154") void {
        const m = &self.measurement.?;
        self.phase = .M;
        self.arm +%= 1;
        out.add(.clear_stale);
        self.route(out, hw_events.measure);
        self.timer_arm(out, .terminal, .measure, timing.ed_ramp_us + timing.rounded_symbols_us(duration) + 320);
        out.add(.{ .ed_start = .{
            .channel = m.channel,
            .duration = duration,
            .threshold = m.threshold,
            .cca = m.operation == .cca,
        } });
    }

    fn start_piece(self: *State, out: *Actions, piece: timing.ScanPiece) linksection(".iram1.esp154") void {
        self.measurement.?.detection = if (piece.last) .last else .full;
        self.start_detection(out, piece.duration);
    }

    /// The time a scan has left for a piece that starts now.
    inline fn scan_rest(self: *const State) i64 {
        return @bitCast(self.measurement.?.end -% self.now -% timing.ed_ramp_us);
    }

    /// No detection runs between two pieces of a scan: every latch of one is
    /// stale there, whatever its arm.
    inline fn between_pieces(self: *const State) bool {
        return if (self.measurement) |*m| m.detection != .full and m.detection != .last else false;
    }

    /// Start the piece that a live scan owes, or the hold that delays it.
    /// Returns whether the measurement has ended, so that RX may resume.
    fn resume_scan(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") bool {
        switch (self.measurement.?.detection) {
            .full, .last, .holding => return false,
            .refused => {
                // The MAC stays stopped at PTI IDLE through the hold, which
                // runs from a clock sample at the end of this service.
                self.measurement.?.detection = .holding;
                self.flush(executor, out);
                if (self.phase == .D) return false;
                self.now = executor.clock();
                self.timer_arm(out, .terminal, .scan_hold, scan_hold_us);
                return false;
            },
            .owed => {},
        }
        self.now = executor.clock();
        // The published fault ends the scan. Until then all its latches are stale.
        if (clock_fault_pending(executor)) return false;
        if (timing.scan_piece(self.scan_rest())) |piece| {
            self.start_piece(out, piece);
            return false;
        }
        self.finish_measurement(out, .done);
        self.wake = true;
        return true;
    }

    fn finish_measurement(self: *State, out: *Actions, finish: Finish) linksection(".iram1.esp154") void {
        self.snapshot_measurement();
        if (comptime entropy_enabled) if (self.measurement.?.entropy != null) {
            self.extension().entropy_end = if (finish == .done) .complete else .stopped;
            self.measurement = null;
            self.finish_wait(out);
            self.phase = .I;
            return;
        };
        const operation = self.measurement.?.operation;
        const result = self.queue.terminal(operation, null);
        const peak = if (finish == .done) self.measurement.?.peak else null;
        if (operation == .cca) {
            result.* = .{ .cca_done = if (finish == .clear) finish.clear else error.Aborted };
        } else if (peak) |level| {
            result.* = .{ .energy_scan_done = level };
        } else {
            result.* = .{ .energy_scan_failed = error.Aborted };
        }
        out.add(.{ .publish_result = result.* });
        self.measurement = null;
        self.finish_wait(out);
        self.phase = .I;
    }

    /// `timed`: `now` is a good clock sample. Without one a full piece is
    /// never the last.
    fn measure(self: *State, out: *Actions, bits: Bits, evidence: *const Evidence, mode: Settlement, timed: bool) linksection(".iram1.esp154") void {
        const between = self.between_pieces();
        const stopped = mode == .stopped or mode == .uncertain;
        const disposition = if (bits.rx_abort) abort.classify(.measurement, evidence.rx_reason, stopped or between) else null;
        if (disposition == .fault) return self.fault(out, .producer_revocation, fault_site(.measurement_abort));
        if (between) return;
        if (bits.ed_end and disposition != .aborted) return self.finish_detection(out, evidence, timed);
        if (disposition != null) {
            const entropy = if (comptime entropy_enabled) self.measurement.?.entropy != null else false;
            self.finish_measurement(out, .aborted);
            if (comptime entropy_enabled) {
                if (entropy and disposition == .aborted)
                    self.extension().entropy_end = if (evidence.rx_reason == abort.ed_coex_reject) .coex_refused else .aborted;
            }
        }
    }

    /// ED_DONE of the running detection: the end of a measurement, or of a
    /// piece that another one follows.
    fn finish_detection(self: *State, out: *Actions, evidence: *const Evidence, timed: bool) linksection(".iram1.esp154") void {
        const m = &self.measurement.?;
        if (m.operation == .cca) return self.finish_measurement(out, .{ .clear = evidence.clear });
        m.peak = @max(m.peak orelse evidence.peak, evidence.peak);
        if (m.detection == .last or (timed and self.scan_rest() < timing.cca_us))
            return self.finish_measurement(out, .done);
        m.detection = .owed;
        self.finish_wait(out);
    }

    /// The arbiter refused the running piece: its level is discarded. The
    /// next piece follows a hold, or the resume after a refused park, if
    /// the scan has time for both.
    fn refuse_piece(self: *State, out: *Actions, timed: bool, parking: bool) linksection(".iram1.esp154") void {
        if (timed and self.scan_rest() < scan_hold_us + timing.cca_us)
            return self.finish_measurement(out, .done);
        self.measurement.?.detection = if (parking) .owed else .refused;
        self.finish_wait(out);
    }

    fn is_scan(self: *const State) linksection(".iram1.esp154") bool {
        const m = &self.measurement.?;
        return m.operation == .scan and (!entropy_enabled or m.entropy == null);
    }

    pub fn note_park_cutoff(self: *State, now: u64, deadline: u64) linksection(".iram1.esp154") void {
        if (!parking_enabled or !bench_diagnostics or self.lifecycle_state().timeout != null) return;
        self.lifecycle_state().timeout = .{ .site = .park_cutoff, .phase = self.phase, .role = null, .arm = self.arm, .now = now, .target = deadline };
    }

    fn fault(self: *State, out: *Actions, reason: Radio.FaultReason, site: SiteArg) linksection(".iram1.esp154") void {
        self.record_fault(out, reason, site);
        out.add(.reset);
    }

    inline fn record_fault(self: *State, out: *Actions, reason: Radio.FaultReason, site: SiteArg) void {
        self.capture_fault(reason, site);
        if (comptime enhanced) {
            // C3 keeps these retire-only actions after a clock fault.
            const timed = &self.extension().timed;
            timed.end = null;
            self.disarm_launch(out);
        }
        const waiting_for_ack = self.phase == .W;
        const entropy_fault = entropy_enabled and (self.extension().entropy_drawing or
            (self.measurement != null and self.measurement.?.entropy != null));
        self.dispatch_fault = true;
        self.applying_settings = null;
        self.queue.record_fault(reason);
        self.wake = true;
        self.recovering = true;
        // Reset now owns producer retirement. Publishing fault results
        // must not schedule another STOP, even inside final settlement.
        self.checking_retirement = false;
        self.retiring = null;
        if (parking_enabled) self.early_stop = .none;
        if (comptime enhanced) self.extension().security_results.ack_never_launched = false;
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
        if (comptime enhanced) {
            self.clear_receive_after();
            // Q ends `failed` with no counter taken; both windows end.
            self.finish_queued(out, .failed);
            self.cancel_windows();
            self.disarm_deadline(out);
        }
        if (self.data) |data| {
            if (data.saved != null) {
                self.publish_rx(out, false);
                // The DMA slot remains pinned until reset retirement is known.
            } else {
                if (data.owned) {
                    self.queue.push(null, null).* = .{ .rx_error = .aborted };
                    out.add(.{ .publish_result = .rx_error });
                }
                self.release_data(out, true, no_rx_end);
            }
        }
        if (self.tx != null) self.finish_tx(out, if (waiting_for_ack and reason != .clock_stalled) .no_ack else .failed, null);
        if (self.measurement != null) self.finish_measurement(out, .aborted);
        if (entropy_fault) self.extension().entropy_end = .fault;
        self.queue.invalidate_new_timestamps();
        self.phase = .D;
        out.add(.isolate);
    }

    /// The executor's pair reset, under its mask and outside any dispatch.
    /// A capture in it names the reset, not the last dispatch.
    pub inline fn begin_pair_reset(self: *State) void {
        self.begin_capture_context(.pair_reset);
        self.recovering = true;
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
            self.capture_fault(.interrupt_isolation, fault_site(.reset_unverified));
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

    /// Copy the settlement context and the settled sample for the record.
    inline fn enter_settlement(self: *State, evidence: *const Evidence, mode: Settlement, close: ?Close, live: bool) void {
        if (recording) {
            const start = cost_begin();
            defer self.cost_end(.settlement_copy, start);
            const storage = self.faults();
            const end_complete = live and evidence.bits.rx_end and evidence.rx_dma_finished;
            // `finish_data`'s proof: no later frame can share RX DMA.
            const competing_sfd = if (self.data) |data| data.sfd != null and evidence.bits.rx_sfd else false;
            storage.settlement = .{
                .active = true,
                .live = live,
                .end_seen = live and evidence.bits.rx_end,
                .end_complete = end_complete,
                .end_proven = end_complete and !evidence.rx_receiving and !competing_sfd,
                .phase = self.phase,
                .mode = mode,
                .close = close,
                .terminal = self.timers[@backingInt(Timer.terminal)],
                .continuation = self.timers[@backingInt(Timer.continuation)].role,
            };
            storage.sample = .{
                .mac = storage.last_read.mac,
                .at = evidence.now,
                .read = storage.last_read.read,
                .routed = evidence.bits,
                .rx_reason = evidence.rx_reason,
                .tx_reason = evidence.tx_reason,
                .tx_security_reason = if (enhanced) evidence.extended.tx_security_reason else 0,
            };
        }
    }

    inline fn exit_settlement(self: *State) void {
        if (recording) self.faults().settlement.active = false;
    }

    /// STOP has `ack_stop_limit_us` from the sample that finds our ACK's end. The settlement of
    /// that sample takes most of it at the lowest CPU clock, so STOP goes first. The settlement
    /// then leaves a retiring producer to the handoff, which waits for this STOP, or it faults.
    fn stop_ended_ack(self: *State, executor: anytype, evidence: *const Evidence) linksection(".iram1.esp154") void {
        if (evidence.quiescent or evidence.failure != null or evidence.arm != self.arm or self.data == null or
            clock_fault_pending(executor)) return;
        const bits = evidence.bits;
        const lost = bits.rx_abort and self.own_ack_abort(.own_ack, evidence.rx_reason, false) == .lost_ack;
        if (!bits.our_ack and !lost) return;
        switch (self.phase) {
            .A, .R, .B => {},
            else => return,
        }
        executor.stop_early();
        const late = executor.clock() -% evidence.now >= ack_stop_limit_us;
        self.early_stop = if (late) .late else .timely;
        if (@hasDecl(@TypeOf(executor.*), "bench_note_ack_stop")) executor.bench_note_ack_stop(evidence.now);
    }

    /// The executor has already fenced completed DMA. Clear sampled bits
    /// before running any actions that could start or configure another producer.
    pub fn settle(self: *State, executor: anytype, evidence: *const Evidence, out: *Actions, mode: Settlement, close: ?Close) linksection(".iram1.esp154") Progress {
        if (comptime enhanced and @hasField(@TypeOf(executor.*), "witness")) executor.witness.watch(out);
        // The ACK of the frame that this sample ends precedes everything else.
        var answer: if (enhanced) ack_first.Answer else void = undefined;
        if (comptime enhanced) answer.reset();
        if (comptime enhanced) if (mode == .live or mode == .drain) ack_first.answer(self, executor, evidence, &answer);
        self.now = evidence.now;
        if (self.phase == .D) return .none;
        if (parking_enabled and @hasDecl(@TypeOf(executor.*), "stop_early") and (mode == .live or mode == .drain))
            self.stop_ended_ack(executor, evidence);
        if (comptime enhanced) if (answer.outcome == .notified) {
            std.debug.assert(self.phase == .R or self.phase == .B);
            self.own_ack_dma_live = true;
        };
        // A clock read that fails after the latches were sampled leaves them
        // valid. Settle what they prove, start nothing, and end the rest with
        // the published fault, which drops this dispatch's timestamps.
        const clock_failed = clock_fault_pending(executor);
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
        self.enter_settlement(evidence, mode, close, live_evidence);
        defer self.exit_settlement();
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
            executor.note_settlement_fault(old_phase, evidence);
        const final = mode == .stopped or mode == .uncertain;
        const coex = @hasDecl(@TypeOf(executor.*), "coex_recovery") and @TypeOf(executor.*).coex_recovery;
        const tx_break = coex and live_evidence and bits.tx_abort and evidence.tx_reason == 18 and
            (old_phase == .C or old_phase == .T);
        const tx_peer_break = coex and bits.tx_abort and evidence.tx_reason == 7;
        const enters_peer = coex and (old_phase == .C or old_phase == .T) and bits.tx_end and self.tx.?.config.ack_wait_us != 0;
        const data_break = coex and bits.rx_abort and evidence.rx_reason == 7;
        defer if (!final and !tx_break and live_evidence and evidence.quiescent and !self.dispatch_fault) {
            if (!coex or self.tx == null) self.tx_dma_live = false;
            // This sample is older than its own notify.
            if (!enhanced or answer.outcome != .notified) self.own_ack_dma_live = false;
        };
        self.checking_retirement = final or tx_break or (live_evidence and !evidence.quiescent);
        defer self.checking_retirement = false;
        var deferred_fault: ?Radio.FaultReason = if (clock_failed) .clock_stalled else evidence.failure;
        const failed = deferred_fault != null;
        // The deferred fault's site, assigned beside its reason.
        var deferred_site: SiteArg = fault_site(if (clock_failed) .clock_in_settlement else .snapshot_failure);
        // Only the handoff settles as stopped or uncertain, after it issued
        // STOP. An abort only that STOP explains settles as its abort
        // either way. What an unverified STOP failed to show is that the
        // MAC retired, and that is reported as radio_timeout, or as the
        // clock's fault when one is pending (C4).
        if (mode == .uncertain) {
            deferred_fault = .radio_timeout;
            deferred_site = fault_site(.stop_unverified);
        }
        if (live_evidence and final) {
            if (self.retiring) |stop| {
                if (stop == .own_ack and (bits.rx_sfd or bits.rx_end)) {
                    deferred_fault = .radio_timeout;
                    deferred_site = fault_site(.successor_during_ack_retirement);
                } else if (!(coex and valid_coex_retiring_abort(stop, bits, evidence, enters_peer)) and
                    self.invalid_retiring_abort(stop, evidence))
                {
                    deferred_fault = .producer_revocation;
                    deferred_site = fault_site(.retiring_abort);
                }
            }
        }
        const data_lost = coex and bits.rx_abort and evidence.rx_reason == 7 and (old_phase == .R or old_phase == .B);
        const wrong_tx_source = coex and bits.tx_abort and (evidence.tx_reason == 7 or evidence.tx_reason == 18) and switch (old_phase) {
            .R, .B, .A, .M => true,
            else => false,
        };
        if (wrong_tx_source) {
            deferred_fault = .producer_revocation;
            deferred_site = fault_site(.wrong_tx_source);
        }
        const listen_reject = !final and reject_without_completion(bits, evidence.rx_reason);
        const data_busy = !data_lost and ((live_evidence and evidence.rx_owned) or old_phase == .A or
            (!listen_reject and (self.rx_owner() or bits.rx_sfd or bits.rx_end)));
        const ed_refused = coex and bits.rx_abort and evidence.rx_reason == abort.ed_coex_reject and
            old_phase == .M and producer != null;
        const ack_loss = bits.rx_abort and (evidence.rx_reason == 16 or evidence.rx_reason == 18);
        const ack_stop = bits.rx_abort and evidence.rx_reason == abort.tx_ack_stop;
        if (coex and @hasDecl(@TypeOf(executor.*), "note_coex_loss")) {
            if (data_lost or (data_break and old_phase == .A)) executor.note_coex_loss(.data, evidence.now);
            if (bits.rx_abort and evidence.rx_reason == 18 and (old_phase == .A or
                ((old_phase == .R or old_phase == .B) and bits.rx_end and evidence.rx_dma_finished)))
                executor.note_coex_loss(.own_ack, evidence.now);
            if (tx_break) executor.note_coex_loss(.tx, evidence.now);
            if (tx_peer_break and (old_phase == .W or enters_peer)) executor.note_coex_loss(.peer_ack, evidence.now);
            if (ed_refused) executor.note_coex_loss(.ed, evidence.now);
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
                        bits.rx_end and (bits.our_ack or ack_loss or ack_stop or may_retire_unowed_ack or
                            (enhanced and bits.rx_abort and evidence.rx_reason == 19));
                    if (!listen_reject and data.sfd != null and bits.rx_sfd and ambiguous) {
                        self.fault(out, .radio_timeout, fault_site(.ambiguous_rx_dma));
                        break :data_rx;
                    }
                    if (evidence.settled) {
                        data.settled = true;
                        self.rssi_sample = evidence.rssi;
                    }
                }
                const current_arm = self.data != null;
                self.finish_data(out, bits, evidence, mode, failed, if (comptime enhanced) .{
                    .answer = &answer,
                    .rssi_offset = executor.rssi_offset,
                    .engine_stuck = answer.outcome == .withheld and !engine_off(executor),
                } else {});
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
                    self.publish_rx(out, bits.our_ack and !bits.rx_end and !ack_loss);
                    self.fault(out, .radio_timeout, fault_site(.successor_during_ack));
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
                        self.tx_started(out, self.sfd_time(bits.tx_sfd));
                    if (observe_probes) self.tx.?.cause = .tx_coex;
                    self.finish_tx(out, .failed, null);
                    if (bits.rx_abort or bits.peer_ack or bits.rx_sfd) {
                        deferred_fault = .producer_revocation;
                        deferred_site = fault_site(.coex_tx_break);
                    }
                } else if (tx_peer_break) {
                    // Peer loss suppresses its companion ACK without granting
                    // a new deadline or retry until this producer retires.
                    if (observe_probes) self.tx.?.cause = .peer_ack_coex;
                    self.sender(out, bits, evidence, mode, close, &deferred_fault, true);
                } else {
                    self.sender(out, bits, evidence, mode, close, &deferred_fault, false);
                }
            },
            .M => if (!wrong_tx_source) {
                const timed = !clock_failed and evidence.failure != .clock_stalled;
                if (ed_refused and self.is_scan())
                    self.refuse_piece(out, timed, close == .park)
                else
                    self.measure(out, bits, evidence, mode, timed);
            },
            .I, .D => {},
        };
        // Settle terminals owed by the handoff while its DMA is still pinned.
        if (final and self.phase != .D) {
            // A STOP that only retires a finished piece ends no scan.
            if (self.measurement != null and producer != null) self.finish_measurement(out, .aborted);
            // A clock fault ends an ACK wait as failed, without a no-ACK verdict.
            if (self.tx != null and self.phase == .W and !self.retry_transmit and !clock_failed) {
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
                .M => if (self.measurement == null or self.between_pieces()) producer else null,
                else => null,
            };
        }
        var clear_mask: u16 = @bitCast(evidence.bits);
        for (evidence.retired) |retired| clear_mask |= @bitCast(retired.bits);
        var clear: Bits = @bitCast(clear_mask);
        if (preserve_continuation) clear.deadline = false;
        // The ACK step has cleared the MAC's own latches. One that the ACK
        // raised since is left for the next sample.
        if (comptime enhanced) if (answer.cleared) {
            clear = .{ .deadline = clear.deadline, .watchdog = clear.watchdog, .wake = clear.wake };
        };
        out.items[clear_at] = .{ .clear = clear };
        if (self.phase == .D) return .none;
        if (clock_failed or evidence.failure == .clock_stalled) {
            deferred_fault = .clock_stalled;
            deferred_site = fault_site(if (clock_failed) .clock_in_settlement else .snapshot_failure);
        }
        if (deferred_fault) |reason| {
            // C2: publishing clears `clock_unpublished`, so the fault is counted once.
            if (clock_failed) {
                _ = self.publish_settled_clock_fault(executor, out, fault_site(.clock_in_settlement));
            } else {
                if (recording) switch (deferred_site) {
                    // The STOP's own target when it settled as uncertain,
                    // otherwise the TIMER1 compare this settlement saw.
                    .stop_unverified, .successor_during_ack_retirement => if (mode == .uncertain)
                        self.note_check(.stop, self.faults().stop.target)
                    else
                        self.note_check(terminal.role, terminal.target),
                    else => {},
                };
                self.fault(out, reason, deferred_site);
            }
            return .none;
        }
        if (mode == .stopped) return .none;
        // A hold is not a terminal wait. Its compare restarts RX or starts
        // the next scan piece and never faults missing progress.
        const hold_due = watchdog_due and is_hold(terminal.role);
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
            self.note_check(terminal.role, terminal.target);
            self.fault(out, .radio_timeout, fault_site(.terminal_watchdog));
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
        if (!due or !is_hold(compare.role) or compare.generation != generation) return;
        self.timer_stop(out, .terminal);
        if (compare.role == .scan_hold) self.measurement.?.detection = .owed else self.hold.restart_owed = true;
    }

    /// C2: every publication except settlement's own comes here. Outside D
    /// and I a producer may have latched evidence that ends its work, so
    /// settle one snapshot untimed first (C3); settlement then publishes
    /// the fault. If settlement faults for a reason of its own first, the
    /// caller's next flush publishes the clock fault in D. Returns whether
    /// `out` holds actions to flush. A STOP batch's flush does not come
    /// here: its handoff settles the final snapshot instead (C4).
    noinline fn publish_clock_fault(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") bool {
        return self.settle_then_publish_clock_fault(executor, out, null);
    }

    fn settle_then_publish_clock_fault(self: *State, executor: anytype, out: *Actions, close: ?Close) linksection(".iram1.esp154") bool {
        if (comptime !@hasField(@TypeOf(executor.*), "clock_unpublished")) return false;
        if (!executor.clock_unpublished) return false;
        if (self.phase != .D and self.phase != .I) {
            const evidence = executor.read(self, .service);
            _ = self.settle(executor, &evidence, out, .drain, close);
            return true;
        }
        return self.publish_settled_clock_fault(executor, out, fault_site(.clock_publication));
    }

    /// Publish a clock fault whose latched evidence has been settled.
    fn publish_settled_clock_fault(self: *State, executor: anytype, out: *Actions, site: SiteArg) linksection(".iram1.esp154") bool {
        if (comptime !@hasField(@TypeOf(executor.*), "clock_unpublished")) return false;
        if (!executor.clock_unpublished) return false;
        executor.clock_unpublished = false;
        if (self.phase != .D) {
            self.fault(out, .clock_stalled, site);
        } else {
            self.capture_fault(.clock_stalled, site);
            self.queue.record_fault(.clock_stalled);
            self.dispatch_fault = true;
            self.wake = true;
            if (self.recovering) {
                // A fault during an existing cleanup deferred its reset
                // until the wake could be retired after publication.
                out.add(.isolate);
                out.add(.reset);
            }
        }
        return true;
    }

    pub inline fn finish_clock_observation(self: *State, executor: anytype) void {
        if (clock_fault_pending(executor)) self.service_observed_clock_fault(executor);
    }

    /// Publish a clock fault that a pair reset latched, then classify the
    /// reset. A clock fault published before the reset is not its failure.
    pub fn finish_pair_reset(self: *State, executor: anytype) linksection(masked_text("portable_core.State.finish_pair_reset")) PairReset {
        const failed_clock = clock_fault_pending(executor);
        self.finish_clock_observation(executor);
        if (failed_clock) return .clock_stalled;
        return if (self.quarantined) .unverified else .verified;
    }

    inline fn engine_off(executor: anytype) bool {
        executor.clear_security();
        return executor.security_disabled();
    }

    noinline fn service_observed_clock_fault(self: *State, executor: anytype) linksection(".iram1.esp154") void {
        self.begin_dispatch(dispatch_origin(.clock_observation));
        var out: Actions = .{};
        self.complete_dispatch(executor, &out);
    }

    /// Every SEC_EN clear is read back. An engine that stays selected can
    /// seal or decrypt the next frame, so it faults like a revoked producer.
    fn disable_security_engine(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") bool {
        if (engine_off(executor)) return true;
        if (self.phase != .D) {
            self.fault(out, .producer_revocation, fault_site(.security_engine_stuck));
        } else if (!self.dispatch_fault) {
            self.capture_fault(.producer_revocation, fault_site(.security_engine_stuck));
            self.queue.record_fault(.producer_revocation);
            self.dispatch_fault = true;
            self.wake = true;
        }
        return false;
    }

    /// An END in the tail of an empty `poll` waits for most of these calls,
    /// so with the opt-in one that has nothing to do returns at once
    /// (esp-openthread.md proposal 17, "What it costs").
    const flush = if (enhanced) flush_any else flush_all;

    fn flush_any(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") void {
        if (out.len == 0 and !out.clear_security and !clock_fault_pending(executor)) return;
        @call(.never_inline, flush_all, .{ self, executor, out });
    }

    fn flush_all(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") void {
        if (comptime enhanced) {
            if (out.clear_security) {
                out.clear_security = false;
                _ = self.disable_security_engine(executor, out);
            }
        }
        if (out.len == 0) {
            if (self.publish_clock_fault(executor, out)) self.flush(executor, out);
            return;
        }
        var stop_issued = parking_enabled and self.early_stop != .none;
        for (out.slice()) |*action| switch (action.*) {
            .clear_stale => {
                self.tx_dma_live = false;
                self.own_ack_dma_live = false;
            },
            .install_tx_dma => self.tx_dma_live = true,
            .install_own_ack_dma => self.own_ack_dma_live = true,
            .isolate => self.producer_mask = .{},
            .stop => stop_issued = true,
            else => {},
        };
        executor.apply(self, out.slice());
        out.len = 0;
        // C4: only the handoff and `stop_ended_ack` issue STOP, and the executor issues it even
        // after a clock fault (C3). A snapshot read now can hold the abort
        // that STOP latched, so the handoff's final snapshot, which knows
        // STOP was issued, settles it and publishes the fault.
        if (stop_issued and clock_fault_pending(executor)) return;
        const refused = enhanced and self.extension().security_results.tx_refused;
        // A timed launch that sent nothing ends `missed`. A refusal before
        // the TIMER0 start write returns its counter; after it the counter
        // is spent (esp-openthread.md proposal 6, "Ending a timed launch").
        // Without the opt-in `missed` is comptime false, so the engine check
        // below folds away as it did before timed TX.
        const missed = if (comptime enhanced) missed: {
            self.extension().security_results.tx_refused = false;
            if (refused) {
                self.return_tx_counter();
                self.tx_dma_live = false;
            }
            const timed = &self.extension().timed;
            const outcome = timed.outcome orelse break :missed false;
            timed.outcome = null;
            // Every outcome but `armed` has left TIMER0 stopped and the
            // route disabled.
            if (outcome != .armed) timed.route = false;
            switch (outcome) {
                .armed, .skew_fault => break :missed false,
                .refused, .refused_fault => {
                    self.return_tx_counter();
                    self.tx_dma_live = false;
                    break :missed outcome == .refused;
                },
                .skew_clear => {
                    self.tx_dma_live = false;
                    break :missed true;
                },
                .skew_stopped => {
                    timed.end = .skew;
                    break :missed false;
                },
            }
        } else false;
        // A refusal may leave the engine selected. Nothing rearms RX with
        // automatic ACKs until it reads back off.
        const engine_stuck = (refused or missed) and !self.disable_security_engine(executor, out);
        if (self.publish_clock_fault(executor, out)) return self.flush(executor, out);
        if (comptime enhanced) {
            if (engine_stuck) return self.flush(executor, out);
            if (refused) {
                self.wake = true;
                self.finish_tx(out, .failed, null);
                self.resume_listening(executor, out);
            } else if (missed and self.tx != null) {
                self.wake = true;
                self.timer_stop(out, .terminal);
                self.finish_tx(out, .missed, null);
                self.resume_listening(executor, out);
            }
        }
        if (parking_enabled and @hasDecl(@TypeOf(executor.*), "take_expired_response_start") and
            executor.take_expired_response_start())
        {
            // RX_START was suppressed, so the DMA slot never became live.
            self.release_data(out, false, no_rx_end);
            self.retire_window(out, true);
            self.resume_rx(executor, out);
            self.flush(executor, out);
        }
        if (parking_enabled and @hasDecl(@TypeOf(executor.*), "rearm_failed") and self.phase != .D) {
            if (executor.rearm_failed()) {
                self.fault(out, .producer_revocation, fault_site(.rearm_failed));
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
        const before = self.phase;
        const evidence = executor.read(self, kind);
        const progress = self.settle(executor, &evidence, out, if (rearm) .live else .drain, null);
        self.flush(executor, out);
        // A fault published by the flush has ended the work that progress names.
        if (self.phase == .D) return;
        if (self.retiring != null and self.handoff(executor, out, if (rearm) .retire else .cancel) == .fault) return;
        if (progress == .peer_timeout and self.handoff(executor, out, if (rearm) .peer_timeout else .cancel) == .fault) return;
        if (rearm) switch (progress) {
            .none, .peer_timeout => {},
            .response_expired => _ = self.handoff(executor, out, .quiet),
            .slot => switch (self.handoff(executor, out, .quiet)) {
                .retired => {
                    self.sample_launch(executor);
                    self.launch_tx(out);
                },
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
        if (comptime enhanced) {
            self.service_timed(executor, out, before, rearm);
            if (self.phase == .D) return;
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

    /// Called only on the handoff's final snapshot, after its STOP.
    fn invalid_retiring_abort(self: *const State, stop: Stop, evidence: *const Evidence) linksection(".iram1.esp154") bool {
        // The pending assessment still owns phase C. Sender settlement
        // classifies both abort sources and preserves any newly proven start.
        if (stop == .cca_tx and self.tx != null and self.tx.?.cca_outcome != null) return false;
        // The MAC can start a legacy ACK for a frame software did not
        // accept. RX_DONE or ACK_TX_DONE can prove that path even when a
        // data abort suppresses delivery. Keep the departing DMA pinned.
        if (stop == .rx and self.retiring_rx_unowed_ack and evidence.bits.rx_abort and
            !evidence.bits.rx_sfd and !evidence.bits.rx_end and
            (evidence.rx_reason == abort.tx_ack_stop or abort.classify(.own_ack, evidence.rx_reason, true) == .lost_ack))
            return false;
        // The frame after a rejected one can finish before STOP. Software has
        // released the arm, so the stopped ACK leaves its sender to retry.
        if (stop == .rx and self.retiring_rx_rejected and evidence.bits.rx_abort and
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
        const present = if (tx_reason) evidence.bits.tx_abort else evidence.bits.rx_abort;
        const reason = if (tx_reason) evidence.tx_reason else evidence.rx_reason;
        return present and (abort.classify(arm, reason, true) == .fault or
            (arm == .sender and (reason == 24 or reason == 25) and (stop == .tx or self.cca_conflicts(evidence.bits, evidence))));
    }

    /// Whether nothing is armed that asks the arbiter for the RF: a stopped
    /// MAC then runs at PTI IDLE.
    pub inline fn requests_no_rf(self: *const State) bool {
        return switch (self.phase) {
            .I, .R, .B => self.data == null,
            .M => self.measurement.?.detection == .holding,
            else => false,
        };
    }

    pub fn active_producer(self: *const State) linksection(".iram1.esp154") ?Stop {
        return switch (self.phase) {
            .R, .B => if (self.data != null) .rx else null,
            .A => .own_ack,
            .C => .cca_tx,
            .T => .tx,
            .W => .peer,
            .M => if (self.between_pieces()) null else if (self.measurement.?.operation == .scan) .scan else .cca,
            .D, .I => null,
        };
    }

    /// C4 before STOP: the clock fault ends the handoff. Its publication
    /// settles what the radio latched first, as a park when this is one.
    noinline fn handoff_clock_fault(self: *State, executor: anytype, out: *Actions, parking: bool) linksection(".iram1.esp154") Handoff {
        _ = self.settle_then_publish_clock_fault(executor, out, if (parking_enabled and parking) .park else null);
        self.flush(executor, out);
        return .fault;
    }

    inline fn note_stop_issued(self: *State, producer: Stop, guarded: bool) void {
        if (recording) self.faults().stop = .{ .producer = producer, .flags = .{ .issued = true, .guarded = guarded } };
    }

    /// Complete one handoff under the caller's mask. wait_stop reads process
    /// status alone. The sole event read after the command is the final snapshot.
    /// wait_ack returns at the first latch that can end A, or at the existing
    /// ACK deadline. Each return is serviced with rearm suppressed.
    fn handoff(self: *State, executor: anytype, out: *Actions, close: Close) linksection(".iram1.esp154") Handoff {
        // The STOP part lives from entry to return: a fault this handoff
        // raises has already copied it, and one raised later reads none.
        if (recording) self.faults().stop = .{};
        defer if (recording) {
            self.faults().stop = .{};
        };
        const parking = parking_enabled and @hasDecl(@TypeOf(executor.*), "park_rx_stop") and close == .park;
        // A timed C or T ending before TX SFD evidence stops TIMER0 and
        // disables the route before any other retirement (proposal 6).
        if (comptime enhanced) self.disarm_launch(out);
        if (clock_fault_pending(executor)) return self.handoff_clock_fault(executor, out, parking);
        const quiet = close == .quiet;
        const cutoff: ?u64 = if (parking_enabled and @hasDecl(@TypeOf(executor.*), "park_deadline"))
            executor.park_deadline()
        else
            null;
        var producer = self.retiring orelse self.active_producer() orelse return .retired;
        if (@hasDecl(@TypeOf(executor.*), "note_close")) executor.note_close(self.arm, producer, quiet);
        var guard_busy = false;
        // An ACK's STOP is timed from its terminal, below. Until the wait polls,
        // that terminal ages by all that runs here.
        var stop_target = if (enhanced and self.phase == .A) 0 else executor.clock() +% synchronous_stop_us;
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
            // Settlement alone knows which latches end A: a coexistence break
            // of the finished data RX does not. It clears that latch, and the
            // ACK keeps the rest of its time.
            while (true) {
                const evidence = executor.wait_ack(self, ack_target);
                _ = self.settle(executor, &evidence, out, .drain, if (parking) .park else null);
                self.flush(executor, out);
                if (self.phase != .A or !before_cutoff(self.now, ack_target)) break;
            }
            if (self.phase == .A) {
                if (cutoff) |end| {
                    if (!before_cutoff(self.now, end)) self.note_park_cutoff(self.now, end);
                }
                self.note_check(.own_ack, ack_target);
                self.fault(out, .radio_timeout, fault_site(.ack_drain));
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
        if (clock_fault_pending(executor)) return self.handoff_clock_fault(executor, out, parking);
        if (remaining <= 0) {
            if (parking) return .busy;
            self.note_check(.stop, stop_target);
            self.fault(out, .radio_timeout, fault_site(.stop_budget));
            self.flush(executor, out);
            return .fault;
        }
        // A park waits for quiet only on a live arm. A producer that has
        // finished its work stops at once, before its MAC receives a
        // successor that no arm would deliver.
        const guarded_stop = parking and producer == .rx and self.retiring == null;
        const peer_timer = self.timers[@backingInt(Timer.terminal)];
        const sample_peer_stop = producer == .peer and peer_timer.role == .peer;
        // A clock fault this batch latches (the TIMER1 arm, or peer STOP's
        // clock sample) still issues STOP, and the flush leaves its
        // publication to the final snapshot below. The faulted clock ends
        // the STOP wait at once. The snapshot settles as stopped only where
        // that wait saw the MAC retired, an ACK STOP was not issued late and
        // a park finished before its cutoff, otherwise as uncertain, and
        // settlement starts nothing (C3).
        var stop_issued_at = self.now;
        const early = if (parking_enabled) self.early_stop else EarlyStop.none;
        if (!guarded_stop) {
            self.note_stop_issued(producer, false);
            self.timer_arm(out, .terminal, .stop, @intCast(remaining));
            if (early == .none) out.add(.{ .stop = .{
                .producer = producer,
                .issued_at = if (sample_peer_stop) &stop_issued_at else null,
            } });
            self.flush(executor, out);
            if (parking_enabled) self.early_stop = .none;
            if (self.dispatch_fault) return .fault;
        }
        const watchdog_due = producer == .peer and
            (self.peer_watchdog_due or (sample_peer_stop and !before_cutoff(stop_issued_at, peer_timer.target)));
        if (producer == .peer) self.peer_watchdog_due = false;
        const command_late = !guarded_stop and producer == .own_ack and
            !(enhanced and self.extension().security_results.ack_never_launched) and
            (early == .late or (early == .none and executor.clock() -% terminal_sample >= ack_stop_limit_us));
        if (@hasDecl(@TypeOf(executor.*), "bench_note_ack_stop") and producer == .own_ack and !guarded_stop and early == .none)
            executor.bench_note_ack_stop(terminal_sample);
        const wait_target = if (parking_enabled and @hasDecl(@TypeOf(executor.*), "park_rx_stop") and guarded_stop)
            executor.park_rx_stop(stop_target) orelse {
                self.flush(executor, out);
                return if (self.dispatch_fault) .fault else .busy;
            }
        else
            self.timers[@backingInt(Timer.terminal)].target;
        if (guarded_stop) self.note_stop_issued(producer, true);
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
        if (recording) {
            const stop = &self.faults().stop;
            stop.target = if (command_late)
                terminal_sample +% (ack_stop_budget_us - ack_stop_irq_entry_budget_us)
            else if (!verified) wait_target else stop_target;
            stop.flags.wait_finished = true;
            stop.flags.inactive_verified = verified;
            stop.flags.command_late = command_late;
            stop.flags.within_cutoff = timely;
        }
        _ = self.settle(executor, &final, out, if (verified and !command_late and timely) .stopped else .uncertain, close);
        self.flush(executor, out);
        if (self.dispatch_fault) return .fault;
        if (self.data != null and self.data.?.saved != null) {
            self.fault(out, .producer_revocation, fault_site(.saved_rx_after_stop));
            self.flush(executor, out);
            return .fault;
        }
        self.timer_stop(out, .terminal);
        if (@hasDecl(@TypeOf(executor.*), "coex_recovery") and @TypeOf(executor.*).coex_recovery) {
            self.flush(executor, out);
            if (self.dispatch_fault) return .fault;
            const recovered = executor.recover_coex_break(self, stop_target, close == .cancel or (parking_enabled and close == .park));
            self.flush(executor, out);
            if (self.dispatch_fault) return .fault;
            if (!recovered) {
                self.fault(out, .producer_revocation, fault_site(.coex_recovery_failed));
                self.flush(executor, out);
                return .fault;
            }
        }
        // The old producer has retired. Keep encryption selected until a
        // live or uncertain producer has reached this verified state.
        if (comptime enhanced) out.clear_security = true;
        out.add(.clear_stale);
        self.flush(executor, out);
        if (self.dispatch_fault) return .fault;
        self.retiring = null;
        if (comptime enhanced) self.extension().security_results.ack_never_launched = false;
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
            // The launch stage ends an incomplete owned frame as aborted.
            if (enhanced and self.extension().timed.launching and self.data.?.owned and self.data.?.saved == null) {
                self.queue.push(null, null).* = .{ .rx_error = .aborted };
                out.add(.{ .publish_result = .rx_error });
                self.wake = true;
            }
            self.release_data(out, false, no_rx_end);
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

    pub fn begin_peer_park(self: *State) linksection(masked_text("portable_core.State.begin_peer_park")) void {
        self.lifecycle_state().defer_notify = true;
    }

    /// Publish pending notifications only after the final cutoff check and
    /// after any fault isolation. A queued RX or TX result remains intact.
    pub noinline fn end_peer_park(self: *State) void {
        if (!self.lifecycle_state().defer_notify) return;
        self.lifecycle_state().defer_notify = false;
        const notify = self.notification() orelse return;
        if (!self.wake) return;
        self.source_pending = false;
        self.wake = false;
        notify.call(notify.context);
    }

    /// A disabled MAC may still hold its RF lease after an ISR reset.
    /// Only foreground cleanup can make it available for a cold peer reset.
    pub fn needs_peer_park(self: *const State, rf_enabled: bool) linksection(masked_text("portable_core.State.needs_peer_park")) error{Busy}!bool {
        self.require_peer_retirement();
        if (self.phase == .D and rf_enabled) return error.Busy;
        return self.phase != .D;
    }

    pub fn require_peer_retirement(self: *const State) linksection(masked_text("portable_core.State.require_peer_retirement")) void {
        if (self.recovering or self.quarantined) @panic("shared radio 802.15.4 park retirement failed");
    }

    pub fn restore_peer_park(self: *State, executor: anytype) linksection(masked_text("portable_core.State.restore_peer_park")) void {
        const restored = self.resume_park(executor);
        if (@hasField(@TypeOf(executor.*), "clock_fault") and executor.clock_fault) @panic("shared radio 802.15.4 rearm clock failed");
        restored catch {
            if (comptime @hasDecl(@typeInfo(@TypeOf(executor)).pointer.child, "restore_backstop_passed")) {
                if (executor.restore_backstop_passed()) @panic("shared radio 802.15.4 rearm backstop passed");
            }
            @panic("shared radio 802.15.4 rearm failed");
        };
    }

    /// Called with the executor masked. A refused park issues no shared reset.
    pub fn park(self: *State, executor: anytype, deadline: u64) linksection(".iram1.esp154") Radio.Error!Cutoff {
        if (self.quarantined or self.recovering) return error.HardwareFault;
        if (self.phase == .D) {
            const sample = executor.sample_park();
            self.finish_clock_observation(executor);
            return (try sample).unit0;
        }
        self.begin_dispatch(dispatch_origin(.park));
        var out: Actions = .{};
        defer self.complete_dispatch(executor, &out);
        // A timed C or T the park retires without SFD or TX_DONE evidence
        // ends `missed` (proposal 12). Q and the windows stay recorded.
        if (comptime enhanced) self.extension().timed.end = .park;
        defer if (comptime enhanced) {
            self.extension().timed.end = null;
        };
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
                    if (self.retiring != null or self.peer_watchdog_due) break;
                    if (self.phase != .A) executor.wait_park_progress(earlier(deadline, executor.clock() +% 1_000));
                    if (@as(i64, @bitCast(executor.clock() -% deadline)) >= 0) break;
                },
                .retired => {
                    // Bench evidence: this park met an RX break hold, so it
                    // retired with no RX END guard.
                    if (bench_diagnostics and self.in_rx_break_hold())
                        executor.note_park_hold_retired();
                    if (self.tx != null) self.finish_tx(&out, if (self.phase == .W) .no_ack else .aborted, null);
                    if (self.measurement != null) self.finish_measurement(&out, .aborted);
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
                    if (self.dispatch_fault) return error.HardwareFault;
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
        // The refused park may have settled the last event of a producer or
        // opened a response window without its compare. Nothing later would
        // retire that producer or end that window.
        executor.set_park_deadline(null);
        if (self.response != null) {
            self.now = executor.clock();
            const target = self.timers[@backingInt(Timer.continuation)].target;
            const remaining: i64 = @bitCast(target -% self.now);
            self.timer_arm(&out, .continuation, .response, @intCast(@max(remaining, 1)));
        }
        if (self.retiring != null) {
            _ = self.handoff(executor, &out, .retire);
        } else if (self.peer_watchdog_due) _ = self.handoff(executor, &out, .peer_timeout);
        // The park can settle the frame that held an ended window's arm. Its
        // cutoff leaves no time to close here: the radio deadline does it.
        if (comptime enhanced) {
            self.finish_late_after_park(&out);
            if (self.arm_stale()) {
                self.extension().timed.armed = self.now;
                out.add(.{ .timed = .{ .deadline_arm = self.now } });
            } else self.sync_deadline(&out);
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
        self.finish_clock_observation(executor);
        return result;
    }

    pub fn resume_park(self: *State, executor: anytype) linksection(".iram1.esp154") Radio.Error!void {
        if (!executor.is_parked()) return;
        if (@hasField(@TypeOf(executor.*), "clock_fault") and executor.clock_fault) {
            self.finish_clock_observation(executor);
            return error.HardwareFault;
        }
        self.begin_dispatch(dispatch_origin(.resume_park));
        var out: Actions = .{};
        defer self.complete_dispatch(executor, &out);
        out.add(.{ .acquire = .restore });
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
        // Restore selects RX before Resolve services the deadlines latched
        // in the park, so it decides "due" from the clock (proposal 12).
        if (comptime enhanced) {
            self.advance_windows(self.now);
            self.finish_late_after_park(&out);
        }
        executor.set_parked(false);
        self.resume_rx(executor, &out);
        if (comptime enhanced) self.sync_deadline(&out);
        self.flush(executor, &out);
        self.verify_start(executor, &out);
        if (self.dispatch_fault) return error.HardwareFault;
    }

    pub fn response_start_expired(self: *const State, now: u64) bool {
        return self.data != null and self.data.?.origin == .response and
            !before_cutoff(now, self.timers[@backingInt(Timer.continuation)].target);
    }

    noinline fn complete_dispatch(self: *State, executor: anytype, out: *Actions) linksection(".iram1.esp154") void {
        if (!enhanced or clock_fault_pending(executor)) _ = self.publish_clock_fault(executor, out);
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
        if (parking_enabled and self.lifecycle_state().defer_notify) return;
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

    fn read_rssi(self: *const State) linksection(masked_text("portable_core.State.read_rssi")) Reply {
        return switch (self.phase) {
            .R, .B => if (self.data != null and self.data.?.settled)
                .{ .sample = self.rssi_sample }
            else
                .{ .failure = error.InvalidState },
            .A => .{ .failure = error.Busy },
            else => .{ .failure = error.InvalidState },
        };
    }

    fn new_request(self: *State, channel: u8) linksection(masked_text("portable_core.State.new_request")) Request {
        self.next_sequence +%= 1;
        return .{ .channel = channel, .sequence = self.next_sequence };
    }

    fn receive(self: *State, executor: anytype, out: *Actions, channel: u8) linksection(masked_text("portable_core.State.receive")) Radio.Error!void {
        if (self.tx != null or self.measurement != null or self.in_q()) return error.Busy;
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

    fn admission(self: *State, executor: anytype, out: *Actions, operation: Operation, credits: u8) linksection(masked_text("portable_core.State.admission")) Radio.Error!void {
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
        if (self.dispatch_fault) {
            // A fault published by the flush ended admission before any producer.
            self.queue.credits[@backingInt(operation)] = null;
            return error.Aborted;
        }
    }

    fn update_settings(self: *State, executor: anytype, out: *Actions, setting: Setting) linksection(masked_text("portable_core.State.update_settings")) Radio.Error!void {
        if (setting == .idle and setting.idle == self.settings().idle) {
            if (!setting.idle or self.idle_requested) return;
        }
        const pin = if (self.data) |data| data.settings_pin else self.settings_index;
        var candidate: u2 = 0;
        while (candidate == pin or candidate == self.settings_index) candidate += 1;
        const next = &self.generations[candidate];
        // The ROM copies octet by octet, which the tail after an ACK has no
        // time for.
        if (comptime enhanced)
            words.copy(std.mem.asBytes(next), std.mem.asBytes(self.settings()))
        else
            next.* = self.settings().*;
        switch (setting) {
            .pan => |pan| next.filter.pan = pan,
            .short => |short| next.filter.short = short,
            .extended => |extended| next.filter.extended = extended,
            .coordinator => |coordinator| if (comptime enhanced) {
                if (coordinator.accept_unaddressed) {
                    next.filter.accept_unaddressed = coordinator.enabled;
                } else {
                    next.filter.coordinator = coordinator.enabled;
                }
            } else {
                next.filter.coordinator = coordinator;
            },
            .promiscuous => |promiscuous| next.filter.promiscuous = promiscuous,
            .idle => |idle| next.idle = idle,
            .power => |power| next.power = power,
            .threshold => |threshold| next.threshold = threshold,
            .match_enabled => |enabled| next.match_enabled = enabled,
            .match_clear => |kind| switch (kind) {
                .short => next.short = @splat(null),
                .extended => next.extended = if (enhanced) .{} else @splat(null),
            },
            .match_add, .match_remove => |address| switch (address) {
                .short => |short| try update_match(u16, &next.short, short, setting == .match_add),
                .extended => |extended| if (comptime enhanced)
                    try next.extended.update(&extended, setting == .match_add)
                else
                    try update_match([8]u8, &next.extended, extended, setting == .match_add),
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
    fn refuse_busy(self: *State, executor: anytype, out: *Actions) linksection(masked_text("portable_core.State.refuse_busy")) Radio.Error {
        const arm = self.arm;
        self.resume_listening(executor, out);
        if (self.arm != arm) self.verify_start(executor, out);
        return if (self.dispatch_fault) error.Aborted else error.Busy;
    }

    fn verify_start(self: *State, executor: anytype, out: *Actions) linksection(masked_text("portable_core.State.verify_start")) void {
        if (self.phase == .D) return;
        const evidence = executor.read(self, .startup);
        if (!clock_fault_pending(executor)) if (evidence.failure) |reason| self.fault(out, reason, fault_site(.startup_check));
        self.flush(executor, out);
    }

    fn update_match(comptime T: type, entries: *[16]?T, address: T, add: bool) linksection(masked_text("portable_core.State.update_match")) Radio.Error!void {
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
    pub fn begin_dispatch(self: *State, origin: OriginArg) linksection(".iram1.esp154") void {
        if (recording) self.begin_capture_context(origin);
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
    pub fn prepare_poll(self: *State, executor: anytype, out: *Actions) linksection(masked_text("portable_core.State.prepare_poll")) void {
        self.queue.release_borrow();
        if (self.data != null or (self.phase != .R and self.phase != .B)) return;
        const can_pop = !self.queue.fault.pending and self.queue.overrun_position != 0 and self.queue.len != 0;
        self.poll_credit = can_pop;
        if (can_pop) self.resume_rx(executor, out);
    }

    pub fn entry_refusal(self: *const State, input: *const Call) linksection(masked_text("portable_core.State.entry_refusal")) ?Radio.Error {
        if (enhanced and !self.offers_timing()) switch (input.*) {
            .receive_at => return error.Unsupported,
            .tx => |request| if (request.timed != null) return error.Unsupported,
            else => {},
        };
        return switch (input.*) {
            .deinit => if (self.queue.backlog()) error.Busy else null,
            .sleep, .receive, .tx, .scan, .cca, .rssi => if (self.phase == .D) error.InvalidState else null,
            .receive_at => if (enhanced and self.phase == .D) error.InvalidState else null,
            else => null,
        };
    }

    fn observes(input: Call) linksection(masked_text("portable_core.State.observes")) bool {
        // Enhanced images serve `receive_at` (table 4); others refuse it unobserved.
        if (enhanced and input == .receive_at) return false;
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
        self.begin_dispatch(dispatch_origin(.interrupt));
        var out: Actions = if (enhanced) undefined else .{};
        out.clear();
        self.settle_live(executor, &out, .service, true);
        self.complete_dispatch(executor, &out);
    }

    pub fn dispatch_association_locked(self: *State, executor: anytype, call: Call, held: ?*@import("../association_episode.zig").State, had_episode: bool) linksection(masked_text("portable_core.State.dispatch_association_locked")) Reply {
        if (held) |pause| {
            if (self.entry_refusal(&call)) |err| return .{ .failure = err };
            switch (call) {
                // No Q exists while the pause holds (proposal 12).
                .tx => |request| return .{ .failure = if (!enhanced and request.timed) error.Unsupported else error.Busy },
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

    /// Answer a call that only reads. A dispatch would take longer than the
    /// longest mask that takes no sample (esp-openthread.md "What `E` rests
    /// on"), and has nothing to add: whatever set the wake has delivered it.
    pub fn observe(self: *State, executor: anytype, call: std.meta.Tag(Call)) linksection(masked_text("portable_core.State.observe")) Reply {
        switch (call) {
            .state => return .{ .state = self.logical_state() },
            .now_us => {
                if (!self.installed) return .{ .time = 0 };
                const now = executor.clock();
                self.finish_clock_observation(executor);
                return .{ .time = now };
            },
            .fault_pending => return .{ .fault = if (self.installed) self.queue.fault else .{} },
            .get_promiscuous => return .{ .value = self.installed and self.settings().filter.promiscuous },
            .get_tx_power => return .{ .sample = if (self.installed) self.settings().power_on(self.active_channel()) else 0 },
            .get_cca_threshold => return .{ .sample = if (self.installed) self.settings().threshold else -75 },
            else => unreachable,
        }
    }

    /// One complete masked dispatch. The executor supplies observations and
    /// executes ordered actions. No foreground call can suspend a handoff.
    pub fn dispatch(self: *State, executor: anytype, input: ?*const Call, event: *?Radio.Event) linksection(masked_text("portable_core.State.dispatch")) Reply {
        event.* = null;
        self.begin_dispatch(if (recording) if (input) |call| fault_record.Origin.call(call.*) else .service else {});
        if (input) |call| if (self.entry_refusal(call)) |err| return .{ .failure = err };
        var out: Actions = if (enhanced) undefined else .{};
        out.clear();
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
                    (enhanced and call.* == .receive_at) or
                    (call.* == .setting and call.setting.is_void()))
                {
                    const result = self.call_inner(executor, call, &out, event) catch |err| return .{ .failure = err };
                    self.flush(executor, &out);
                    return result;
                }
            }
            return .{ .failure = error.Busy };
        }
        if (comptime enhanced) if (input) |call| if (self.supersedes_receive_after(call)) self.clear_receive_after();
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
        self.complete_dispatch(executor, &out);
        if (input) |call| if (reply == .ok) switch (call.*) {
            .deinit, .disable, .enable => {
                if (self.dispatch_fault) return .{ .failure = error.HardwareFault };
                if (call.* == .deinit) self.installed = false;
            },
            .sleep => if (self.dispatch_fault) return .{ .failure = error.Aborted },
            else => {},
        };
        return reply;
    }

    fn verify_isolation(self: *State, executor: anytype, out: *Actions) linksection(masked_text("portable_core.State.verify_isolation")) Radio.Error!void {
        if (executor.isolation_verified()) return;
        self.fault(out, .interrupt_isolation, fault_site(.isolation_unverified));
        self.flush(executor, out);
        return error.HardwareFault;
    }

    /// The RAM copy is wiped even when the register wipe does not read back.
    fn wipe_security(self: *State, executor: anytype, out: *Actions) linksection(masked_text("portable_core.State.wipe_security")) Radio.Error!void {
        self.extension().security.wipe();
        self.extension().rebuild_peers();
        if (!executor.wipe_security()) {
            self.fault(out, .producer_revocation, fault_site(.security_wipe));
            self.flush(executor, out);
            return error.HardwareFault;
        }
    }

    pub fn take_entropy_end(self: *State) linksection(masked_text("portable_core.State.take_entropy_end")) ?portable_entropy.End {
        const terminal = self.extension().entropy_end;
        self.extension().entropy_end = null;
        return terminal;
    }

    pub fn entropy_outcome(self: *State, reply: Reply) linksection(masked_text("portable_core.State.entropy_outcome")) Radio.Error!?portable_entropy.End {
        if (self.take_entropy_end()) |terminal| return terminal;
        return switch (reply) {
            .ok => null,
            .failure => |err| err,
            else => unreachable,
        };
    }

    fn start_entropy_arm(self: *State, executor: anytype, out: *Actions) linksection(masked_text("portable_core.State.start_entropy_arm")) Radio.Error!void {
        if (self.phase == .D) return error.InvalidState;
        if (!self.can_admit() or self.response != null) return error.Busy;
        if (comptime enhanced) {
            // In Q only an arm whose terminal comes before the far stage (table 4).
            const fits = self.entropy_fits(executor);
            if (clock_fault_pending(executor)) return error.Aborted;
            if (!fits) return error.Busy;
        }
        const prior = self.logical_state();
        const channel = if (self.explicit) |request| request.channel else self.channel;
        switch (self.handoff(executor, out, .quiet)) {
            .retired => {},
            .busy => return self.refuse_busy(executor, out),
            .fault => return error.Aborted,
        }
        self.retire_hold(out);
        self.extension().entropy_end = null;
        self.measurement = .{
            .channel = channel,
            .threshold = self.settings().threshold,
            .operation = .scan,
            .projection = prior,
            .entropy = .{ .generation = self.arm +% 1 },
        };
        self.start_detection(out, portable_entropy.duration_us);
        self.flush(executor, out);
        self.verify_start(executor, out);
    }

    /// The FCS of the frame that a poll returns. Its octets are the caller's
    /// until the next poll, so no mask is needed.
    pub inline fn fill_fcs(event: *?Radio.Event) void {
        if (event.*) |*result| switch (result.*) {
            .rx => |*frame| frame.fcs = wire.fcs(frame.bytes),
            .tx_done => |*done| if (done.ack) |*frame| {
                frame.fcs = wire.fcs(frame.bytes);
            },
            else => {},
        };
    }

    fn call_inner(self: *State, executor: anytype, input: *const Call, out: *Actions, event: *?Radio.Event) linksection(masked_text("portable_core.State.call_inner")) Radio.Error!Reply {
        const waiting = if (enhanced) self.queue.backlog() else {};
        // Such a poll changes nothing that the guard reads.
        const empty = enhanced and !waiting and input.* == .poll;
        const before: Guard = if (empty) undefined else self.guard();
        const backlog = if (enhanced) waiting else self.queue.backlog();
        defer if (!empty) self.reopen(before, backlog);
        if (self.dispatch_fault) switch (input.*) {
            .enable, .deinit, .disable => return error.HardwareFault,
            .sleep, .receive, .tx, .scan, .cca, .rssi => return error.Aborted,
            .receive_at => if (enhanced) return error.Aborted,
            .setting => |setting| return if (setting.is_void()) .ok else error.Aborted,
            else => {},
        };
        switch (input.*) {
            .view => return .ok,
            .capabilities => return .{ .capabilities = if (enhanced) self.reported_capabilities() else capabilities },
            .now_us => return .{ .time = if (self.installed) executor.clock() else 0 },
            .state => return .{ .state = self.logical_state() },
            .receive_sensitivity => return .{ .sample = self.sensitivity_dbm },
            .get_promiscuous => return .{ .value = self.installed and self.settings().filter.promiscuous },
            .get_tx_power => return .{ .sample = if (self.installed) self.settings().power_on(self.active_channel()) else 0 },
            .get_cca_threshold => return .{ .sample = if (self.installed) self.settings().threshold else -75 },
            .fault_pending => return .{ .fault = if (self.installed) self.queue.fault else .{} },
            // With the opt-in `receive_at` is served below.
            .receive_at, .bad_fcs => if (!enhanced or input.* == .bad_fcs) return error.Unsupported,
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
        // Ahead of the switch, whose capture copies the request.
        if (comptime enhanced) if (input.* == .tx and self.phase != .D) if (input.tx.timed) |at| {
            try self.admit_timed(executor, out, &input.tx, at);
            return .ok;
        };
        switch (input.*) {
            .notify => {},
            .poll => |mode| {
                self.poll_credit = false;
                self.queue.poll(mode != .drain, self.phase != .D, event);
                if (event.*) |result| if (result == .fault) self.close_fault_batch();
                // With the opt-in the poll fills it in after the unmask.
                if (comptime !enhanced) fill_fcs(event);
                self.wake = self.wake or self.queue.backlog();
            },
            .enable => |available| {
                if (self.recovering or self.quarantined) return error.HardwareFault;
                if (self.phase != .D) return .ok;
                if (!available) return error.Busy;
                if (parking_enabled) self.lifecycle_state().ever_enabled = true;
                // The batch closes before the start check, so a fault from
                // here on opens a new one.
                self.close_fault_batch();
                if (comptime enhanced) self.extension().timed.hold_windows = false;
                self.phase = .I;
                out.add(.{ .acquire = .enable });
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
                        if (parking_enabled and @hasDecl(@TypeOf(executor.*), "normalize_cold_events") and !self.lifecycle_state().ever_enabled) {
                            if (!executor.normalize_cold_events()) return error.HardwareFault;
                        }
                        try self.verify_isolation(executor, out);
                        if (comptime enhanced) try self.wipe_security(executor, out);
                    }
                    return .ok;
                }
                if (self.handoff(executor, out, .cancel) == .fault)
                    return if (input.* == .sleep) error.Aborted else error.HardwareFault;
                self.retire_hold(out);
                self.discard_requests(out);
                self.timer_stop(out, .continuation);
                if (self.tx != null) self.finish_tx(out, if (self.phase == .W) .no_ack else .aborted, null);
                // Between pieces no STOP has ended the scan.
                if (self.measurement != null) self.finish_measurement(out, .aborted);
                if (comptime enhanced) {
                    // Close ends Q `aborted`; Sleep keeps a window not yet
                    // open, Disable and Deinit cancel both (table 4).
                    self.finish_queued(out, .aborted);
                    if (input.* == .sleep) self.sleep_windows() else self.cancel_windows();
                    self.sync_deadline(out);
                }
                self.phase = .I;
                if (input.* != .sleep) {
                    out.add(.isolate);
                    self.flush(executor, out);
                    if (self.dispatch_fault) return error.HardwareFault;
                    try self.verify_isolation(executor, out);
                    self.phase = .D;
                    self.source_pending = false;
                } else if (comptime enhanced) if (self.desired_window() != null) {
                    // The continuation opens a due window that Sleep keeps.
                    const arm = self.arm;
                    self.resume_listening(executor, out);
                    if (self.arm != arm) self.verify_start(executor, out);
                    if (self.dispatch_fault) return error.Aborted;
                };
                if (input.* == .deinit) {
                    if (self.queue.backlog()) return error.Busy;
                    if (comptime enhanced) try self.wipe_security(executor, out);
                }
            },
            .receive => |channel| try self.receive(executor, out, channel),
            .receive_at => |request| if (comptime enhanced) try self.receive_window(executor, out, request) else unreachable,
            .rssi => return self.read_rssi(),
            .tx => |request| {
                if (self.phase == .D) return error.InvalidState;
                if (self.in_q()) return error.Busy;
                if (!self.can_admit() or self.queue.credits[@backingInt(Operation.tx)] != null) return error.Busy;
                if (comptime !enhanced) if (request.timed) return error.Unsupported;
                if (!wire.channel_valid(request.channel) or request.retries > 7 or
                    (request.cca and request.max_backoffs > 5)) return error.InvalidArgument;
                if (request.len > Radio.max_frame_len) return error.InvalidFrame;
                const bytes = self.tx_bytes(request.len);
                if (comptime enhanced) {
                    if (!self.extension().staged_valid) return error.InvalidFrame;
                } else try wire.validate_tx(bytes);
                var plan = request.security;
                if (comptime enhanced) try plan.admit_hashed(&self.extension().security, bytes, if (request.resend) |*hashed| hashed else null);
                try self.admission(executor, out, .tx, request.retries + 2);
                // An admitted TX ends a Sleep's suspension of the idle policy.
                self.idle_requested = self.settings().idle;
                self.retire_window(out, false);
                self.tx = .{
                    .request = request,
                    .config = .{
                        .chained = request.cca,
                        .channel = request.channel,
                        .power = request.power orelse self.settings().power_on(request.channel),
                        .threshold = self.settings().threshold,
                        .cca_mode = .energy,
                        .ack_wait_us = if (wire.ack_requested(bytes)) wire.ack_wait_us(bytes) else 0,
                    },
                };
                if (comptime enhanced) {
                    self.tx.?.request.security = plan;
                    self.extension().security_results.begin();
                }
                self.entropy = if (request.entropy == 0) 1 else request.entropy;
                // Out of line where it must stay in RAM.
                @call(if (enhanced) .never_inline else .always_inline, start_tx, .{ self, executor, out });
                self.verify_start(executor, out);
            },
            .scan, .cca => {
                if (comptime entropy_enabled) {
                    if (input.* == .scan and input.scan.entropy) {
                        try self.start_entropy_arm(executor, out);
                        return .ok;
                    }
                }
                if (self.phase == .D) return error.InvalidState;
                if (!self.can_admit() or self.in_q()) return error.Busy;
                const prior = self.logical_state();
                const ed = input.* == .scan;
                const duration = if (ed) input.scan.duration else timing.cca_us;
                if ((ed and !wire.channel_valid(input.scan.channel)) or duration == 0 or duration > max_scan_us)
                    return error.InvalidArgument;
                const operation: Operation = if (ed) .scan else .cca;
                try self.admission(executor, out, operation, 1);
                const channel = if (ed) input.scan.channel else self.response orelse
                    (if (self.explicit) |request| request.channel else self.channel);
                self.retire_window(out, false);
                self.measurement = .{
                    .channel = channel,
                    .threshold = self.settings().threshold,
                    .operation = operation,
                    .projection = if (ed) .energy_scan else prior,
                };
                const rounded = timing.rounded_symbols_us(duration);
                self.measurement.?.end = self.now +% timing.ed_ramp_us +% rounded;
                // A scan shorter than CCA is one detection too.
                const whole: timing.ScanPiece = .{ .duration = rounded, .last = true };
                const one = if (comptime enhanced_mac.launch_bench) ed and self.extension().timed.bench_scan_whole else false;
                self.start_piece(out, if (one) whole else timing.scan_piece(rounded) orelse whole);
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
    pub const Pti = enum { idle, low, middle };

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
    /// Generation of the last compare armed on each timer.
    armed: [2]u32 = @splat(0),
    /// Time from the final read to the end of the retirement.
    after_final_us: u64 = 0,
    boot_masks: u32 = 0,
    final_reads: u32 = 0,
    raw_reads: u32 = 0,
    /// Raw words every read notes in place of the synthetic ones.
    raw_words: ?[4]u32 = null,
    stale_clears: u32 = 0,
    recovery_due: bool = false,
    recovery_verified: bool = true,
    recovery_count: u32 = 0,
    recovery_count_at_ed: ?u32 = null,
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
    /// Time that passes once, while the next settlement's actions apply.
    settlement_us: u64 = 0,
    /// Latches of an owed ACK's wait, in time order.
    ack_air: []const AckLatch = &.{},
    parks: u32 = 0,
    reject_rearm: bool = false,
    response_start_delay: u64 = 0,
    response_start_expired: bool = false,
    last_rx_channel: ?u8 = null,
    rx_starts: u32 = 0,
    rx_start_mask: Bits = .{},
    startup_failure: ?Radio.FaultReason = null,
    rssi_offset: i8 = 0,
    security_bank: security_registers.Fixture = .{},
    seal_delay: u64 = 0,
    first_seal_delay: u64 = 0,
    seals: usize = 0,
    seal_failure: bool = false,
    /// The AES block holds the key of an ACK.
    aes_loaded: bool = false,
    aes_loads: usize = 0,
    /// Taken by the ACK step from its start to its clock read.
    ack_delay_ticks: u64 = 0,
    /// The stages of the ACK step take their time.
    ack_costs: ?ack_costs.Clock = null,
    /// Latches that land once the ACK step has cleared the sample's.
    latched_after_ack: ?Evidence = null,
    pending_writes: usize = 0,
    pending_bit: bool = false,
    mic_timeout: bool = false,
    corrupt_header: bool = false,
    corrupt_csl: ?usize = null,
    corrupt_mic: bool = false,
    guard: ?Evidence = null,
    /// What the next decision read returns in place of `service`.
    decision: ?Evidence = null,
    ack_notifies: usize = 0,
    tx_commands: usize = 0,
    stop_count_at_security_clear: ?u32 = null,
    /// Data RX losses the arbiter counter would latch.
    data_losses: u32 = 0,
    /// Parks that retired an RX break hold.
    hold_retirements: u32 = 0,
    clock_fault: bool = false,
    clock_unpublished: bool = false,
    clock_injection: enum { none, snapshot, after_final, clear_stale, isolate, timer_arm, timer_stop, reserve_operation, stop_sample, tx_start, ack_check } = .none,
    /// The coexistence proof that fails in a TX launch's batch.
    failed_proof: enum { none, timer_arm, tx_start } = .none,
    /// Public clock reads that succeed before one fails.
    clock_reads_left: ?u32 = null,
    /// Radio latches that land together with the clock fault.
    latched_with_fault: ?Evidence = null,
    /// SEC_EN stops clearing when the next TX launches.
    stick_security_at_launch: bool = false,
    public_clock: PublicClock = .{},
    stalled_snapshot: bool = false,
    clock_wake: bool = false,
    launch_clock: enum { running, stalled, skewed } = .running,
    /// The TIMER0 launch route (proposal 6), as the timed-launch call and
    /// `launch_disarm` leave it.
    launch_routed: bool = false,
    launch_chained: bool = false,
    /// TIMER0 and TIMER1 delays the last timed-launch call started, until a halt.
    launch_delays: ?[2]u32 = null,
    launch_generation: u32 = 0,
    /// Time the timed-launch call spends from `now1` to `now2`, in 1/16 us.
    launch_skew_ticks: u64 = 0,
    /// The steps before a TX command or launch take their time and a clock
    /// read advances the clock: the launch stage's own work its whole budget,
    /// every other step its measured cost.
    step_costs: ?launch_costs.Chip = null,
    /// Frames copied to DMA and read back.
    preparations: u32 = 0,
    /// The preparation under way, which `step_costs` charges for its seal.
    seal: enhanced_mac.Seal = .unsecured,
    launching: bool = false,
    /// CPU cycles past `now`.
    step_cycles: u64 = 0,
    /// The last clock read, in 1/16 us past its microsecond.
    clock_ticks: u4 = 0,
    /// The overflow latch the skew path reads.
    launch_latch: bool = false,
    launch_halts: u32 = 0,
    launch_disarms: u32 = 0,
    /// A clock fault on the timed-launch call's `now1` or `now2` read.
    launch_fault: ?enum { now1, now2 } = null,
    timed_launches: u32 = 0,
    /// The radio deadline comparator target, null when disarmed.
    deadline: ?u64 = null,
    /// The comparator's interrupt enable (SYSTIMER INT_ENA), which the
    /// isolation proof counts as a live route.
    deadline_interrupt: bool = false,
    deadline_arms: u32 = 0,
    deadline_clears: u32 = 0,
    /// Scripted air for the owed stimulus wait, in time order. Without a
    /// script a park progress wait takes 2 µs.
    air: ?[]const Air = null,
    /// The energy detections started, with the last one's configuration and time.
    ed_starts: u32 = 0,
    ed_last: ?@FieldType(Action, "ed_start") = null,
    ed_started_at: u64 = 0,
    /// The arm the next read reports in place of the live one.
    read_arm: ?u32 = null,
    /// Latches that land in the next park progress wait.
    progress: ?Evidence = null,
    /// The scene of the TX/RX PTI, written where the hardware executor does.
    pti: Pti = .idle,
    /// Scan pieces and CCAs that the arbiter refused.
    ed_losses: u32 = 0,
    /// Since when RX has listened: set by RX_START, cleared by a break or STOP.
    rx_live_since: ?u64 = null,
    samples: ack_first.Samples = .{},
    /// Without a call to `begin_service`, every `.service` read starts one.
    marks_services: bool = false,
    witness: if (enhanced) Witness else void = if (enhanced) .{} else {},
    /// Samples dated by the service's entry and by an earlier sample.
    dates: struct { first: usize = 0, later: usize = 0 } = .{},
    /// Scripted polls of a park's wait, in time order; the wait ends with them.
    polls: []const Poll = &.{},
    looking: bool = false,
    /// Last looks that read the latches.
    looks: u32 = 0,
    /// A driver without the last look.
    skips_look: bool = false,
    tail: Tail = .{},
    timeline: ?*Timeline = null,
    /// Clock reads of the reducer after its last sample, those between that one
    /// and the sample before it, and those before the last ACK wait.
    clocks: u32 = 0,
    clocks_before_sample: u32 = 0,
    clocks_before_wait: u32 = 0,
    /// Writes of the deadline comparator, counted likewise.
    compares: u32 = 0,
    compares_before_sample: u32 = 0,

    /// What the driver does after a sample, in steps between which a latch can
    /// land: its clock reads, its actions and the last look.
    pub const Tail = struct {
        /// `evidence` is latched at step `step` after sample `read`.
        latch: ?struct { read: u32, step: u32, evidence: Evidence } = null,
        /// The time of one step.
        ticks: ack_first.Ticks = 0,
        steps: u32 = 0,
        /// The step that armed the receiver, and the one that looked.
        armed: ?u32 = null,
        looked: ?u32 = null,
        latched_at: ?ack_first.Ticks = null,
        sampled_at: ack_first.Ticks = 0,
    };

    /// Latches at their own times. Every read and poll finds those that came
    /// at least `skew` before its clock read, since it reads the latches first.
    pub const Timeline = struct {
        pub const Latch = struct { at: ack_first.Ticks, evidence: Evidence };

        latches: []const Latch,
        /// The times of the samples and of the first poll of each ACK wait.
        samples: []const ack_first.Ticks,
        skew: ack_first.Ticks = ack_first.sample_allowance_us * ack_first.ticks_per_us,
        /// The first STOP. It comes in the last tick that its check accepts, or
        /// in the one after it.
        stop: ?ack_first.Ticks = null,
        stop_late: bool = false,
        /// The last sample.
        sampled_at: ack_first.Ticks = 0,

        fn stop_time(self: *const Timeline) ack_first.Ticks {
            const last_us = self.sampled_at / ack_first.ticks_per_us + ack_stop_budget_us - ack_stop_irq_entry_budget_us;
            return last_us * ack_first.ticks_per_us - @intFromBool(!self.stop_late);
        }

        fn arrive(self: *Timeline, service: *Evidence, until: ack_first.Ticks) void {
            while (self.latches.len != 0 and self.latches[0].at <= until) {
                merge(service, self.latches[0].evidence);
                self.latches = self.latches[1..];
            }
        }
    };

    fn merge(service: *Evidence, latched: Evidence) void {
        service.bits = @bitCast(@as(u16, @bitCast(service.bits)) | @as(u16, @bitCast(latched.bits)));
        if (latched.bits.rx_abort) service.rx_reason = latched.rx_reason;
    }

    fn step(self: *TestMac) void {
        const tail = &self.tail;
        tail.steps += 1;
        if (tail.ticks != 0) self.set_ticks(self.raw_ticks() +% tail.ticks);
        const latch = tail.latch orelse return;
        if (latch.read != self.raw_reads or latch.step != tail.steps) return;
        merge(&self.service, latch.evidence);
        tail.latched_at = self.raw_ticks();
        tail.latch = null;
    }

    /// The next time of the timeline, and the latches that this sample shows.
    fn sample_timeline(self: *TestMac, timeline: *Timeline, scheduled: bool) void {
        if (scheduled and timeline.samples.len != 0) {
            // A STOP in between can pass the next one.
            self.set_ticks(@max(self.raw_ticks(), timeline.samples[0]));
            timeline.samples = timeline.samples[1..];
        }
        timeline.arrive(&self.service, self.raw_ticks() - timeline.skew);
        timeline.sampled_at = self.raw_ticks();
    }

    pub fn end_service(self: *TestMac, state: *const State, comptime _: anytype) void {
        self.step();
        if (!self.skips_look) {
            self.looking = true;
            defer self.looking = false;
            const before = self.looks;
            self.samples.look(self, state);
            if (self.looks != before) self.tail.looked = self.tail.steps;
        }
        self.step();
    }

    pub const Poll = struct {
        /// Raw ticks of the clock read before the poll.
        at: ack_first.Ticks,
        bits: Bits = .{},
    };

    pub fn begin_service(self: *TestMac) void {
        self.marks_services = true;
        self.samples.begin_service();
    }

    pub fn raw_ticks(self: *const TestMac) ack_first.Ticks {
        return @truncate(self.now *% ack_first.ticks_per_us +% self.clock_ticks);
    }

    pub fn set_ticks(self: *TestMac, ticks: ack_first.Ticks) void {
        self.now = ticks / ack_first.ticks_per_us;
        self.clock_ticks = @intCast(ticks % ack_first.ticks_per_us);
    }

    pub fn reached(self: *TestMac, deadline: u64) bool {
        if (self.polls.len == 0) return true;
        self.set_ticks(self.polls[0].at);
        return !State.before_cutoff(self.now, deadline);
    }

    pub fn record_poll(self: *TestMac) void {
        self.samples.record(self.raw_ticks());
    }

    pub fn poll_latches(self: *TestMac) hw_events.Events {
        if (self.looking) {
            self.looks += 1;
            return .encode(self.service.bits);
        }
        const poll = self.polls[0];
        self.polls = self.polls[1..];
        self.service.bits = poll.bits;
        return .encode(poll.bits);
    }

    pub const AckLatch = struct { at: u64, evidence: Evidence };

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
        if (source == .ed) self.ed_losses += 1;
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
        if (enhanced) self.witness.disturb();
        if (self.air) |air| return self.wait_air(air, deadline);
        if (self.polls.len != 0) return ack_first.wait_park_progress(self, deadline);
        self.now += 2;
        if (self.progress) |evidence| {
            self.service = evidence;
            self.progress = null;
        }
    }

    pub fn park_retired(self: *TestMac) bool {
        self.parks += 1;
        return self.isolated and !self.deadline_interrupt;
    }

    pub fn rearm_failed(self: *const TestMac) bool {
        return (self.reject_rearm or self.failed_proof != .none) and self.startup_failure != null;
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

    pub fn clock(self: *TestMac) u64 {
        self.clocks += 1;
        if (enhanced) self.witness.disturb();
        self.step();
        return self.advance_clock();
    }

    fn advance_clock(self: *TestMac) u64 {
        if (self.stalled_snapshot) return extend_public_clock(self, 48);
        if (self.clock_injection == .after_final and self.final_reads != 0) self.latch_clock_fault();
        if (self.clock_reads_left) |*left| {
            if (left.* == 0) self.latch_clock_fault() else left.* -= 1;
        }
        if (self.step_costs) |*costs| {
            if (self.launching) self.spend(costs.now1);
            if (self.launch_routed) self.spend(if (self.launch_delays == null) costs.now1 else costs.now2);
            self.clock_ticks = @intCast(self.step_cycles / costs.cycles_per_tick);
        }
        return self.now;
    }

    pub fn clock_phase(self: *const TestMac) u4 {
        return self.clock_ticks;
    }

    fn spend(self: *TestMac, cycles: u64) void {
        const us = self.step_costs.?.us(1);
        const total = self.step_cycles + cycles;
        self.now +%= total / us;
        self.step_cycles = total % us;
    }

    pub fn mark_launch(self: *TestMac, comptime point: enhanced_mac.LaunchMark) void {
        const costs = if (self.step_costs) |*costs| costs else return;
        switch (point) {
            .service => self.spend(costs.service),
            .retired => self.spend(costs.retire),
            // The rest of the budget, less the two steps that follow.
            .configured => self.spend(costs.us(enhanced_mac.timed_stage_work_us) - costs.service - costs.retire - costs.route - costs.now1),
            else => {},
        }
    }

    pub fn launch_route(self: *TestMac, enable: bool, chained: bool) void {
        if (enable) if (self.step_costs) |*costs| self.spend(costs.route);
        self.launch_routed = enable;
        self.launch_chained = chained;
        if (enable and self.launch_fault == .now1) self.clock_reads_left = 0;
    }

    pub fn launch_timers(self: *TestMac, delay0: u32, delay1: u32, generation: u32) void {
        self.launch_delays = .{ delay0, delay1 };
        self.launch_generation = generation;
        self.now +%= self.launch_skew_ticks / launch_costs.ticks_per_us;
        self.clock_ticks = @intCast(self.launch_skew_ticks % launch_costs.ticks_per_us);
        if (self.step_costs) |*costs| self.spend(costs.timer1 + costs.timer0);
        if (self.launch_fault == .now2) self.clock_reads_left = 0;
    }

    /// The skew path: TIMER0 stopped, the route off, the latch read and
    /// acknowledged when asked, STOP issued if it was set.
    pub fn launch_halt(self: *TestMac, read_latch: bool) bool {
        self.launch_routed = false;
        self.launch_delays = null;
        self.launch_halts += 1;
        const set = read_latch and self.launch_latch;
        if (set) self.stop_count += 1;
        return set;
    }

    pub fn latch_clock_fault(self: *TestMac) void {
        if (self.clock_fault) return;
        if (self.latched_with_fault) |evidence| self.service = evidence;
        self.clock_fault = true;
        self.clock_unpublished = true;
        self.clock_wake = true;
    }

    pub fn sample_park(self: *const TestMac) error{HardwareFault}!ParkSample {
        return .{ .us = self.now, .unit0 = @fromBackingInt(@as(u52, @truncate(self.now *% 16 +% 7))) };
    }

    pub fn read(self: *TestMac, state: *State, kind: Read) Evidence {
        defer if (kind == .final) {
            self.now +%= self.after_final_us;
        };
        if (self.timeline) |timeline| switch (kind) {
            .service, .decision, .guard => self.sample_timeline(timeline, true),
            .ack => self.sample_timeline(timeline, false),
            .final => self.final = self.service,
            .startup => {},
        };
        var evidence = switch (kind) {
            .service, .ack => self.service,
            .decision => blk: {
                const sample = self.decision orelse self.service;
                self.decision = null;
                break :blk sample;
            },
            .final => blk: {
                self.final_reads += 1;
                break :blk self.final;
            },
            .guard => blk: {
                const sample = self.guard orelse if (self.timeline != null) self.service else Evidence{};
                self.guard = null;
                break :blk sample;
            },
            .startup => Evidence{ .failure = self.startup_failure },
        };
        // The snapshot's own clock read fails after the latches were sampled.
        if (self.clock_injection == .snapshot and kind != .startup) self.latch_clock_fault();
        if ((self.stalled_snapshot or self.clock_injection == .snapshot) and self.clock_fault) evidence.failure = .clock_stalled;
        evidence.bits.wake = evidence.bits.wake or self.clock_wake;
        evidence.now = self.now;
        evidence.arm = self.read_arm orelse state.arm;
        self.read_arm = null;
        // The MAC goes back to RX after an ACK, until STOP.
        if (self.timeline != null) evidence.quiescent = kind == .final;
        if (enhanced and kind != .startup) {
            if (kind == .service and !self.marks_services) self.samples.begin_service();
            if (self.samples.state == .first) self.dates.first += 1 else self.dates.later += 1;
            evidence.extended.date = self.samples.take(self.raw_ticks());
        }
        // Raw words, as the hardware executor notes them: the read's sequence
        // number, then the routed bits and abort reasons, so a test can name
        // the read it settled, unless the test scripted the words.
        if (kind != .startup) {
            self.raw_reads += 1;
            self.clocks_before_sample = self.clocks;
            self.clocks = 0;
            self.compares_before_sample = self.compares;
            self.compares = 0;
            self.tail.steps = 0;
            self.tail.armed = null;
            self.tail.looked = null;
            self.tail.sampled_at = self.raw_ticks();
            state.note_raw_read(kind, self.raw_words orelse
                .{ self.raw_reads, @as(u16, @bitCast(evidence.bits)), evidence.rx_reason, evidence.tx_reason });
        }
        if (enhanced) self.witness.sample(state);
        return evidence;
    }

    pub fn clear_security(self: *TestMac) void {
        if (enhanced) self.witness.disturb();
        self.seal = .unsecured;
        self.security_bank.control.enabled = false;
        if (self.tx_commands != 0) self.stop_count_at_security_clear = self.stop_count;
    }

    pub fn security_disabled(self: *TestMac) bool {
        return !self.security_bank.read_security_control().enabled;
    }

    pub fn wipe_security(self: *TestMac) bool {
        return security_registers.wipe(&self.security_bank);
    }

    pub fn seal_frame(self: *TestMac, key: *const [16]u8, extended: [8]u8, level: u3, counter: u32, bytes: []u8, payload: usize, mic: usize) bool {
        self.begin_seal(if (level < 4) .mic else .engine);
        if (self.seal_failure) return false;
        const security = @import("security.zig");
        if (level < 4) {
            const nonce = security.nonce(extended, counter, level);
            if (self.mic_timeout) {
                const StalledAes = struct {
                    pub fn encrypt(_: @This(), _: *[4]u32) security.Error!void {
                        return error.CryptoTimeout;
                    }
                };
                security.seal_with_cipher(StalledAes{}, nonce, level, bytes[0..mic], payload, bytes[mic..]) catch return false;
            }
            security.seal(key.*, nonce, level, bytes[0..mic], payload, bytes[mic..]) catch return false;
        }
        if (level >= 5) return security_registers.program(&self.security_bank, key, extended, @intCast(payload));
        return true;
    }

    pub fn program_security(self: *TestMac, key: *const [16]u8, extended: [8]u8, payload: u7) bool {
        self.witness.check();
        self.begin_seal(.engine);
        return !self.seal_failure and security_registers.program(&self.security_bank, key, extended, payload);
    }

    pub fn load_ack_cipher(self: *TestMac, key: *const [16]u8) AckCipher {
        self.witness.check();
        self.begin_seal(.mic);
        self.aes_loaded = true;
        self.aes_loads += 1;
        return .{ .mac = self, .key = key.* };
    }

    const AckCipher = struct {
        mac: *TestMac,
        key: [16]u8,

        pub fn encrypt(self: AckCipher, block: *[4]u32) error{CryptoTimeout}!void {
            if (self.mac.mic_timeout or self.mac.seal_failure) return error.CryptoTimeout;
            const bytes: *[16]u8 = @ptrCast(block);
            std.crypto.core.aes.Aes128.initEnc(self.key).encrypt(bytes, bytes);
        }

        pub fn deinit_resident(self: AckCipher) void {
            self.mac.aes_loaded = false;
        }
    };

    fn begin_seal(self: *TestMac, seal: enhanced_mac.Seal) void {
        self.now +%= self.seal_delay;
        if (self.seals == 0) self.now +%= self.first_seal_delay;
        self.seals += 1;
        self.seal = seal;
    }

    pub fn hand_over_ack(self: *TestMac, _: *const u8, sampled: Bits) void {
        self.witness.check();
        self.clear_latches(.{
            .deadline = false,
            .watchdog = false,
            .wake = false,
            .tx_end = sampled.tx_end,
            .rx_end = sampled.rx_end,
            .our_ack = sampled.our_ack,
            .peer_ack = sampled.peer_ack,
            .rx_abort = sampled.rx_abort,
            .tx_abort = sampled.tx_abort,
            .ed_end = sampled.ed_end,
            .tx_sfd = sampled.tx_sfd,
            .rx_sfd = sampled.rx_sfd,
        });
        if (self.latched_after_ack) |evidence| self.service = evidence;
        self.latched_after_ack = null;
    }

    fn clear_latches(self: *TestMac, bits: Bits) void {
        self.service.bits = @bitCast(@as(u16, @bitCast(self.service.bits)) & ~@as(u16, @bitCast(bits)));
    }

    pub fn ack_clock(self: *TestMac) ?ack_first.Ticks {
        self.witness.check();
        var ticks = self.ack_delay_ticks;
        if (self.ack_costs) |*costs| ticks += costs.spend(costs.stages.check);
        self.set_ticks(self.raw_ticks() +% @as(ack_first.Ticks, @intCast(ticks)));
        if (self.ack_costs) |*costs| costs.checked = self.raw_ticks();
        if (self.clock_injection == .ack_check) self.latch_clock_fault();
        _ = self.advance_clock();
        return if (self.clock_fault) null else self.raw_ticks();
    }

    pub fn mark_ack(self: *TestMac, _: *const State, comptime point: ack_first.Mark) void {
        const costs = if (self.ack_costs) |*costs| costs else return;
        self.set_ticks(self.raw_ticks() +% costs.spend(@field(costs.stages, @tagName(point))));
    }

    pub fn notify_ack(self: *TestMac, _: u32) void {
        self.witness.check();
        self.ack_notifies += 1;
    }

    pub fn write_ack_pending(self: *TestMac, pending: bool, _: u32) void {
        self.witness.check();
        self.pending_writes += 1;
        self.pending_bit = pending;
    }

    pub fn frame_readback_fence(self: *TestMac, frame: []u8) void {
        self.preparations += 1;
        const bytes = frame[1 .. frame.len - Radio.fcs_len];
        if (self.corrupt_header) {
            const parsed = enhanced_mac.codec.frame.parse(bytes) catch unreachable;
            bytes[parsed.auxiliary_offset + 1] +%= 1;
        }
        if (self.corrupt_csl) |offset| bytes[offset] +%= 1;
        if (self.corrupt_mic) bytes[bytes.len - 1] ^= 0x80;
        if (self.step_costs) |*costs| self.spend(costs.prepare.get(self.seal));
    }

    pub fn launch_tx_command(self: *TestMac, _: bool, target: ?u64) enhanced_mac.TxCommand {
        if (target) |command_us| {
            if (self.step_costs != null) {
                const result = enhanced_mac.await_launch_clock(self, command_us);
                if (result == .issued) self.tx_commands += 1;
                return result;
            }
            if (self.launch_clock != .running) {
                const Launch = struct {
                    now: u64,
                    clock_fault: bool,

                    pub fn clock(sampler: *const @This()) u64 {
                        return sampler.now;
                    }

                    pub fn latch_clock_fault(sampler: *@This()) void {
                        sampler.clock_fault = true;
                    }
                };
                var sampler: Launch = .{
                    .now = self.now -% @intFromBool(self.launch_clock == .skewed),
                    .clock_fault = self.clock_fault,
                };
                const result = enhanced_mac.await_launch_clock(&sampler, command_us);
                if (sampler.clock_fault) self.latch_clock_fault();
                return result;
            }
            if (enhanced_mac.command_late(self.now, command_us)) return .late;
            self.now = @max(self.now, command_us);
        }
        self.tx_commands += 1;
        return .issued;
    }

    fn issue_stop(self: *TestMac, issued_at: ?*u64) void {
        self.now +%= self.before_stop_us;
        if (issued_at) |at| at.* = self.now;
        self.stop_count += 1;
        if (self.timeline) |timeline| if (timeline.stop == null) {
            self.set_ticks(timeline.stop_time());
            timeline.stop = self.raw_ticks();
            timeline.arrive(&self.service, self.raw_ticks());
        };
        // The issue-time sample's clock read; the command is still written.
        if (self.clock_injection == .stop_sample and issued_at != null) self.latch_clock_fault();
        self.rx_live_since = null;
        self.now +%= self.after_stop_us;
    }

    pub fn stop_early(self: *TestMac) void {
        self.issue_stop(null);
    }

    pub fn apply(self: *TestMac, state: *State, actions: []const Action) void {
        if (enhanced) self.witness.disturb();
        var batch: ActionBatch = .{ .remaining = actions };
        while (batch.next(self.clock_fault, self.clock_unpublished)) |action| : (self.step()) switch (action.*) {
            .notify_enhanced_ack => self.ack_notifies += 1,
            .tx_start => {
                self.pti = .middle;
                if (self.failed_proof == .tx_start) self.startup_failure = .producer_revocation;
                if (self.clock_injection == .tx_start) self.latch_clock_fault();
                if (self.startup_failure != null or self.clock_fault) continue;
                if (comptime enhanced) {
                    if (self.stick_security_at_launch) self.security_bank.enable_stuck = true;
                    self.launching = true;
                    defer self.launching = false;
                    // Up to the first pass's sample, whose read `clock` charges.
                    if (self.step_costs) |*costs| self.spend(costs.launch - costs.now1);
                    if (!state.launch_prepared_tx(self)) {
                        state.extension().security_results.tx_refused = true;
                    }
                } else self.tx_commands += 1;
            },
            .timed => |timed| if (comptime enhanced) switch (timed) {
                .launch => |call| {
                    self.pti = .middle;
                    self.timed_launches += 1;
                    state.run_timed_launch(self, call);
                },
                .launch_disarm => {
                    self.launch_routed = false;
                    self.launch_delays = null;
                    self.launch_disarms += 1;
                },
                .deadline_arm => |at| {
                    self.compares += 1;
                    self.deadline = at;
                    self.deadline_interrupt = deadline_arm_enables_interrupt(self);
                    self.deadline_arms += 1;
                },
                .deadline_clear => {
                    self.compares += 1;
                    self.deadline = null;
                    self.deadline_interrupt = false;
                    self.deadline_clears += 1;
                },
                .deadline_disarm => {
                    self.compares += 1;
                    self.deadline = null;
                    self.deadline_interrupt = false;
                },
            },
            .acquire => if (self.deadline != null) {
                self.deadline_interrupt = true;
            },
            .ed_start => |config| {
                self.pti = .low;
                self.ed_starts += 1;
                self.ed_last = config;
                self.ed_started_at = self.now;
                if (comptime entropy_enabled) if (state.measurement.?.entropy) |*arm| {
                    arm.started = self.now;
                    self.recovery_count_at_ed = self.recovery_count;
                };
            },
            .stop => |stop| self.issue_stop(stop.issued_at),
            .rx_start => {
                self.pti = .low;
                self.rx_starts += 1;
                self.tail.armed = self.tail.steps;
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
            .clear_stale => {
                self.stale_clears += 1;
                if (self.clock_injection == .clear_stale) self.latch_clock_fault();
            },
            .isolate => {
                self.deadline_interrupt = false;
                if (self.clock_injection == .isolate) self.latch_clock_fault();
            },
            .timer_arm => |compare| {
                self.armed[@backingInt(compare.timer)] = compare.generation;
                if (self.failed_proof == .timer_arm) self.startup_failure = .producer_revocation;
                if (self.clock_injection == .timer_arm) self.latch_clock_fault();
            },
            .timer_stop => if (self.clock_injection == .timer_stop) self.latch_clock_fault(),
            .reserve_operation => if (self.clock_injection == .reserve_operation) self.latch_clock_fault(),
            .clear => |bits| {
                if (enhanced) self.clear_latches(bits) else self.service.bits = .{};
                self.now +%= self.settlement_us;
                self.settlement_us = 0;
            },
            .reset => {
                self.isolated = self.reset_verified;
                state.reset_result(self.reset_verified);
            },
            else => {},
        };
        if (state.requests_no_rf()) self.pti = .idle;
    }

    pub fn isolation_verified(self: *const TestMac) bool {
        return self.isolated and !self.deadline_interrupt;
    }

    pub fn wait_stop(self: *const TestMac, _: *State, _: u64) bool {
        return self.verified;
    }

    /// Ends as the hardware executor's wait does: on any ACK, RX abort or
    /// watchdog latch, or at `deadline`.
    pub fn wait_ack(self: *TestMac, state: *State, deadline: u64) Evidence {
        self.ack_waits += 1;
        self.clocks_before_wait = self.clocks;
        self.now +%= self.ack_wait_us;
        if (self.timeline) |timeline| {
            self.sample_timeline(timeline, true);
            while (!ends_ack_wait(self.service.bits) and timeline.latches.len != 0) {
                const shown = timeline.latches[0].at + timeline.skew;
                if (!State.before_cutoff(shown / ack_first.ticks_per_us, deadline)) break;
                self.set_ticks(@max(self.raw_ticks(), shown));
                timeline.arrive(&self.service, self.raw_ticks() - timeline.skew);
            }
        } else if (self.park_ack) |ack| {
            self.service = ack;
            self.park_ack = null;
        } else if (self.ack_air.len != 0 and !State.before_cutoff(deadline, self.ack_air[0].at)) {
            self.now = @max(self.now, self.ack_air[0].at);
            self.service = self.ack_air[0].evidence;
            self.ack_air = self.ack_air[1..];
        }
        if (!ends_ack_wait(self.service.bits)) self.now = @max(self.now, deadline);
        return self.read(state, .ack);
    }

    fn ends_ack_wait(latched: Bits) bool {
        return latched.our_ack or latched.rx_abort or latched.watchdog;
    }
};

test "failed park settlement, STOP readback and rearm report HardwareFault" {
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    try std.testing.expectEqual(compare.generation, state.rx_hold_generation().?);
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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

test "coex/rx_break_hold_due_slot" {
    if (!parking_enabled) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    // The slot falls due while a break retires the arm, or between the hold
    // compare and the restart that a foreground service left owed.
    for ([_]bool{ false, true }) |owed| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].idle = false;
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
        try equal(Reply.ok, state.dispatch(&mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = true, .max_backoffs = 4, .retries = 0 } }, &event));
        try equal(Phase.B, state.phase);
        mac.now = 10;
        const slot = &state.timers[@backingInt(Timer.continuation)];
        const starts = mac.rx_starts;
        var stale: ?Compare = null;
        if (owed) {
            stale = try hold_break(&state, &mac);
            var out: Actions = .{};
            state.timer_stop(&out, .terminal);
            state.flush(&mac, &out);
            state.hold.restart_owed = true;
            slot.target = mac.now;
            state.resume_listening(&mac, &out);
        } else {
            slot.target = mac.now + 25;
            mac.settlement_us = 25;
            mac.service = .{ .bits = .{ .rx_abort = true }, .rx_reason = 7 };
            state.dispatch_interrupt(&mac);
        }
        try equal(Phase.C, state.phase);
        try equal(1, mac.tx_commands);
        try equal(starts, mac.rx_starts);
        try std.testing.expect(!state.hold.pending and !state.hold.restart_owed);
        try equal(Role.cca_tx, hold_compare(&state).role.?);
        if (stale) |compare| {
            hold_fire(&state, &mac, mac.now, compare.generation);
            try equal(Phase.C, state.phase);
            try equal(1, mac.tx_commands);
        }
    }
}

test "coex/rx_break_hold_receive_after" {
    if (!enhanced or !parking_enabled) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    // The backoff ends behind a frame that owns its arm, and a break ends
    // that frame: the TX ends with it, and the hold delays the RX after it.
    for ([_]bool{ false, true }) |superseded| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].idle = false;
        var mac: TestMac = .{};
        try exhaust_backoff(&state, &mac);
        if (superseded) {
            var event: ?Radio.Event = null;
            try equal(Reply.ok, state.dispatch(&mac, &.{ .setting = .{ .idle = false } }, &event));
            mac.service = .{ .bits = .{ .rx_abort = true }, .rx_reason = 7 };
            const starts = mac.rx_starts;
            state.dispatch_interrupt(&mac);
            try equal(@as(?Radio.TxStatus, .channel_access_failure), timed_result(&state, &mac));
            try equal(Phase.I, state.phase);
            try equal(@as(?Role, null), hold_compare(&state).role);
            try std.testing.expect(!state.settings().idle);
            try equal(starts, mac.rx_starts);
            continue;
        }
        const compare = try hold_break(&state, &mac);
        try equal(@as(?Radio.TxStatus, .channel_access_failure), timed_result(&state, &mac));
        try expect_held_idle(&state, &mac, compare);
    }
    // A break while the frame's ACK is on the air owes no hold: RX starts
    // once the ACK ends.
    {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0] = .{ .idle = false, .filter = .{ .pan = 0x1234, .short = 1 } };
        var mac: TestMac = .{};
        try exhaust_backoff(&state, &mac);
        timed_rx_frame(&state, &mac, &.{ 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q' });
        try equal(Phase.A, state.phase);
        const starts = mac.rx_starts;
        mac.service = .{ .bits = .{ .rx_abort = true }, .rx_reason = 7, .quiescent = false };
        state.dispatch_interrupt(&mac);
        try equal(Phase.A, state.phase);
        try std.testing.expect(state.tx != null);
        mac.service = .{ .bits = .{ .our_ack = true }, .quiescent = true };
        state.dispatch_interrupt(&mac);
        try equal(@as(?Radio.TxStatus, .channel_access_failure), timed_result(&state, &mac));
        try equal(Phase.R, state.phase);
        try std.testing.expect(hold_compare(&state).role != .rx_hold);
        try equal(starts + 1, mac.rx_starts);
        try equal(@as(?u8, 12), mac.last_rx_channel);
    }
    // A queued TX whose far stage an owner held past it is missed with no
    // launch stage: while a hold runs, or in the service that finds the break.
    // A launch stage retires the hold with the arm, and RX starts at once.
    const Missed = enum { hold_runs, break_in_service, launch_stage };
    for (std.enums.values(Missed)) |missed| {
        errdefer std.debug.print("{s}\n", .{@tagName(missed)});
        var state = qualified_state();
        var mac: TestMac = .{};
        try hold_listener(&state, &mac, false);
        const at = mac.now + timed_direct_offset + timed_lead + 200;
        try equal(Reply.ok, try receive_after_tx(&state, &mac, .{ .cca = false, .timed = at }));
        state.extension().timed.far_blocked = missed != .launch_stage;
        var compare: Compare = undefined;
        if (missed != .break_in_service) compare = try hold_break(&state, &mac);
        try std.testing.expect(state.extension().timed.queued != null);
        const starts = mac.rx_starts;
        mac.now = at - timed_direct_offset;
        if (missed == .break_in_service) {
            compare = try hold_break(&state, &mac);
        } else {
            mac.service = .{};
            state.dispatch_interrupt(&mac);
        }
        try equal(@as(?Radio.TxStatus, .missed), timed_result(&state, &mac));
        if (missed != .launch_stage) {
            try equal(starts, mac.rx_starts);
            try expect_held_idle(&state, &mac, compare);
        } else {
            try equal(starts + 1, mac.rx_starts);
            try equal(@as(?u8, 12), mac.last_rx_channel);
            try std.testing.expect(hold_compare(&state).role != .rx_hold);
        }
    }
}

/// The hold still runs to `compare`, and idle RX then starts on channel 12.
fn expect_held_idle(state: *State, mac: *TestMac, compare: Compare) !void {
    const equal = std.testing.expectEqual;
    try equal(Phase.R, state.phase);
    try equal(compare, hold_compare(state));
    try std.testing.expect(state.settings().idle and state.explicit == null);
    const starts = mac.rx_starts;
    mac.now = compare.target - 1;
    mac.service = .{};
    state.dispatch_interrupt(mac);
    try equal(starts, mac.rx_starts);
    hold_fire(state, mac, compare.target, compare.generation);
    try equal(starts + 1, mac.rx_starts);
    try equal(@as(?u8, 12), mac.last_rx_channel);
    try std.testing.expect(state.data.?.origin == .ordinary);
}

const ReceiveAfterTx = struct { ack: bool = false, cca: bool, backoffs: u8 = 0, timed: ?u64 = null };

/// Submit a TX on channel 12 with `receive_after`.
fn receive_after_tx(state: *State, mac: *TestMac, options: ReceiveAfterTx) !Reply {
    var event: ?Radio.Event = null;
    var frame = timed_frame;
    if (options.ack) frame[0] |= 0x20;
    const len = try state.stage_tx(&frame);
    return state.dispatch(mac, &.{ .tx = .{
        .len = len,
        .channel = 12,
        .cca = options.cca,
        .max_backoffs = options.backoffs,
        .retries = 0,
        .timed = options.timed,
        .receive_after = true,
    } }, &event);
}

/// A backoff that found the channel busy at every slot with its own frame,
/// which still owns the arm.
fn exhaust_backoff(state: *State, mac: *TestMac) !void {
    try std.testing.expectEqual(Reply.ok, try receive_after_tx(state, mac, .{ .cca = true, .backoffs = 1 }));
    try std.testing.expectEqual(Phase.B, state.phase);
    mac.now = 10;
    mac.service = .{ .bits = .{ .rx_sfd = true }, .rx_owned = true };
    state.dispatch_interrupt(mac);
    try std.testing.expect(state.rx_owner());
    while (!state.backoff_exhausted) {
        const slot = state.timers[@backingInt(Timer.continuation)];
        try std.testing.expectEqual(Role.slot, slot.role.?);
        mac.now = slot.target;
        mac.service = .{ .rx_owned = true };
        state.dispatch_interrupt(mac);
    }
    try std.testing.expect(state.tx != null and state.rx_owner());
}

test "coex/rx_break_hold_bounds" {
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 200 } }, &event));
    mac.service = .{ .bits = .{ .ed_end = true, .rx_abort = true }, .rx_reason = 26, .peak = -43 };
    _ = state.dispatch(&mac, null, &event);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(error.Aborted, event.?.energy_scan_failed);
    try std.testing.expectEqual(Reply{ .failure = error.InvalidState }, state.dispatch(&mac, &.rssi, &event));

    // An energy scan reports only the pieces that completed.
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 3500 } }, &event));
    mac.service = .{ .bits = .{ .ed_end = true, .rx_abort = true }, .rx_reason = 26, .peak = -43 };
    _ = state.dispatch(&mac, null, &event);
    try std.testing.expectEqual(Phase.M, state.phase);
    mac.now += scan_hold_us;
    _ = state.dispatch(&mac, null, &event);
    while (state.phase == .M) {
        mac.now += 1154;
        mac.service = .{ .bits = .{ .ed_end = true }, .peak = -70 };
        _ = state.dispatch(&mac, null, &event);
    }
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(@as(i8, -70), event.?.energy_scan_done);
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (recording) {
        const record = state.peek_fault_record().?;
        const timeout = Timeout.of_record(&record).?;
        try std.testing.expectEqual(.stop_unverified, timeout.site);
        try std.testing.expectEqual(Phase.M, timeout.phase);
        try std.testing.expectEqual(@as(?Role, .stop), timeout.role);
        try std.testing.expectEqual(mac.now + 10_000, timeout.target);
        const stop = StopTimeout.of_record(&record).?;
        try std.testing.expect(!stop.inactive_verified);
        try std.testing.expect(!stop.command_late);
    }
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
    for ([_]Phase{ .R, .B, .A, .M }) |phase| {
        for ([_]u8{ 7, 18 }) |reason| {
            for ([_]Settlement{ .live, .stopped }) |mode| {
                var state: State = .{ .installed = true, .phase = phase };
                if (phase == .M) state.measurement = .{
                    .channel = 11,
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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

const AckHandoff = enum {
    sleep,
    disable,
    deinit,
    park,

    const start = 1_000;
    const done: Evidence = .{ .bits = .{ .our_ack = true }, .ack_pending = false, .quiescent = false };
    const data_break: Evidence = .{ .bits = .{ .rx_abort = true }, .rx_reason = 7, .quiescent = false };
    const ack_break: Evidence = .{ .bits = .{ .rx_abort = true }, .rx_reason = 18, .quiescent = false };

    fn owe(state: *State, mac: *TestMac) !u64 {
        var event: ?Radio.Event = null;
        state.generations[0].idle = false;
        state.generations[0].filter.pan = 0x1234;
        state.generations[0].filter.short = 1;
        try std.testing.expectEqual(Reply.ok, state.dispatch(mac, &.{ .receive = 11 }, &event));
        state.rx_dma[0..12].* = .{ 11, 0x61, 0x88, 4, 0x34, 0x12, 1, 0, 2, 0, 0, 0 };
        mac.service = .{ .bits = .{ .rx_end = true }, .rx_dma_finished = true, .crc_good = true, .quiescent = false };
        state.dispatch_interrupt(mac);
        try std.testing.expectEqual(.A, state.phase);
        const compare = state.timers[@backingInt(Timer.terminal)];
        try std.testing.expectEqual(.own_ack, compare.role.?);
        return compare.target;
    }

    fn run(self: AckHandoff, state: *State, mac: *TestMac, cutoff: u64) !void {
        var event: ?Radio.Event = null;
        const reply = switch (self) {
            .sleep => state.dispatch(mac, &.sleep, &event),
            .disable => state.dispatch(mac, &.disable, &event),
            .deinit => state.dispatch(mac, &.deinit, &event),
            .park => {
                _ = try state.park(mac, cutoff);
                return;
            },
        };
        if (reply == .failure) return reply.failure;
    }

    /// The handoff ends in a radio_timeout fault.
    fn fail(self: AckHandoff, state: *State, mac: *TestMac, cutoff: u64) !void {
        const expected: Radio.Error = if (self == .sleep) error.Aborted else error.HardwareFault;
        try std.testing.expectError(expected, self.run(state, mac, cutoff));
        try std.testing.expectEqual(.D, state.phase);
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(.radio_timeout, state.dispatch(mac, &.fault_pending, &event).fault.reason.?);
    }

    fn finish(self: AckHandoff, state: *State, mac: *TestMac, cutoff: u64, ack_sent: bool) !void {
        // Deinit is Busy until the received frame has been taken.
        if (self == .deinit) try std.testing.expectError(error.Busy, self.run(state, mac, cutoff)) else try self.run(state, mac, cutoff);
        try std.testing.expectEqual(1, mac.stop_count);
        var event: ?Radio.Event = null;
        _ = state.dispatch(mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(ack_sent, event.?.rx.ack_sent);
        try std.testing.expectEqual(null, state.dispatch(mac, &.fault_pending, &event).fault.reason);
    }
};

test "a data break while our ACK is owed leaves the handoff waiting for the ACK" {
    if (!parking_enabled) return error.SkipZigTest;
    const End = enum { completed, completed_with_break, broken };
    for (std.enums.values(AckHandoff)) |handoff| for (std.enums.values(End)) |end| for ([_]usize{ 0, 1, 3 }) |breaks| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = AckHandoff.start };
        const deadline = try AckHandoff.owe(&state, &mac);
        var air: [4]TestMac.AckLatch = undefined;
        for (air[0..breaks], 0..) |*latch, index| latch.* = .{ .at = mac.now + 100 * (index + 1), .evidence = AckHandoff.data_break };
        // The terminal comes in the last microsecond of the ACK's time.
        air[breaks] = .{ .at = deadline - 1, .evidence = switch (end) {
            .completed => AckHandoff.done,
            .completed_with_break => .{ .bits = .{ .our_ack = true, .rx_abort = true }, .rx_reason = 7, .ack_pending = false, .quiescent = false },
            .broken => AckHandoff.ack_break,
        } };
        mac.ack_air = air[0 .. breaks + 1];
        try handoff.finish(&state, &mac, mac.now + park_settlement_us, end != .broken);
        try std.testing.expectEqual(deadline - 1, mac.now);
        try std.testing.expectEqual(breaks + 1, mac.ack_waits);
        try std.testing.expectEqual(breaks + @intFromBool(end == .completed_with_break), mac.data_losses);
    };
}

test "a data break does not extend the wait for our owed ACK" {
    if (!parking_enabled) return error.SkipZigTest;
    for (std.enums.values(AckHandoff)) |handoff| for ([_]bool{ false, true }) |early_cutoff| {
        if (early_cutoff and handoff != .park) continue;
        for ([_]bool{ false, true }) |at_the_end| {
            var state: State = .{ .installed = true, .phase = .I };
            var mac: TestMac = .{ .now = AckHandoff.start };
            const deadline = try AckHandoff.owe(&state, &mac);
            const target = if (early_cutoff) deadline - 500 else deadline;
            // The ACK's terminal comes too late for the wait.
            const air = [_]TestMac.AckLatch{
                .{ .at = if (at_the_end) target else mac.now + 100, .evidence = AckHandoff.data_break },
                .{ .at = target + 1, .evidence = AckHandoff.done },
            };
            mac.ack_air = &air;
            const cutoff = if (early_cutoff) target else mac.now + park_settlement_us;
            try handoff.fail(&state, &mac, cutoff);
            try std.testing.expectEqual(target, mac.now);
            try std.testing.expectEqual(1, mac.ack_air.len);
            try std.testing.expectEqual(0, mac.stop_count);
        }
    };
}

test "the STOP after an ACK that outlived a data break keeps its limit" {
    if (!parking_enabled) return error.SkipZigTest;
    const limit = ack_stop_budget_us - ack_stop_irq_entry_budget_us;
    for (std.enums.values(AckHandoff)) |handoff| for ([_]u64{ limit - 1, limit }) |delay| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = AckHandoff.start };
        _ = try AckHandoff.owe(&state, &mac);
        const air = [_]TestMac.AckLatch{
            .{ .at = mac.now + 100, .evidence = AckHandoff.data_break },
            .{ .at = mac.now + 1_000, .evidence = AckHandoff.done },
        };
        mac.ack_air = &air;
        // From the sample that finds the ACK's terminal to STOP.
        mac.before_stop_us = delay;
        const cutoff = mac.now + park_settlement_us;
        if (delay < limit)
            try handoff.finish(&state, &mac, cutoff, true)
        else {
            try handoff.fail(&state, &mac, cutoff);
            try std.testing.expectEqual(1, mac.stop_count);
        }
    };
}

test "the STOP after our ACK does not wait for the settlement" {
    if (!parking_enabled) return error.SkipZigTest;
    const done: Evidence = .{ .bits = .{ .our_ack = true }, .ack_pending = false, .quiescent = false };
    const lost: Evidence = .{ .bits = .{ .rx_abort = true }, .rx_reason = 18, .quiescent = false };
    const refused: Evidence = .{ .bits = .{ .rx_abort = true }, .rx_reason = 19, .quiescent = false };
    // The frame and the end of its ACK, found by the same sample.
    var both = live_end;
    both.bits.our_ack = true;
    var retired = done;
    retired.quiescent = true;
    for ([_]struct { end: Evidence, stops: u32 = 1, before_stop_us: u64 = 0, fault: bool = false, engine_ack: bool = false }{
        .{ .end = done },
        .{ .end = lost },
        .{ .end = refused, .engine_ack = true },
        .{ .end = both },
        .{ .end = retired, .stops = 0 },
        .{ .end = done, .before_stop_us = ack_stop_limit_us - 1 },
        .{ .end = done, .before_stop_us = ack_stop_limit_us, .fault = true },
    }) |case| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        state.generations[0].filter.pan = 0x1234;
        state.generations[0].filter.short = 1;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        state.rx_dma[0..12].* = unacked_frame;
        state.rx_dma[1] |= 0x20;
        if (!case.end.bits.rx_end) {
            mac.service = live_end;
            state.dispatch_interrupt(&mac);
            try std.testing.expectEqual(.A, state.phase);
        }
        if (case.engine_ack) {
            if (!enhanced) continue;
            state.data.?.engine_ack = true;
        }
        try std.testing.expectEqual(0, mac.stop_count);
        mac.service = case.end;
        mac.before_stop_us = case.before_stop_us;
        // Longer than STOP may take.
        mac.settlement_us = 2 * ack_stop_limit_us;
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(case.stops, mac.stop_count);
        try std.testing.expectEqual(case.fault, state.phase == .D);
        try std.testing.expectEqual(.none, state.early_stop);
    }
}

test "park exhaustion leaves RX armed and issues no STOP or reset" {
    if (!parking_enabled) return error.SkipZigTest;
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

/// RX END of a frame that requests no ACK, with the MAC still running.
const unacked_frame = [_]u8{ 11, 0x41, 0x88, 4, 0x34, 0x12, 1, 0, 2, 0, 0, 0 };
const live_end: Evidence = .{ .bits = .{ .rx_end = true }, .rx_dma_finished = true, .crc_good = true, .quiescent = false };

fn drain_received(state: *State, mac: *TestMac) !u32 {
    var frames: u32 = 0;
    var event: ?Radio.Event = null;
    while (true) {
        try std.testing.expectEqual(Reply.ok, state.dispatch(mac, &.{ .poll = .drain }, &event));
        const published = event orelse return frames;
        if (published == .rx) frames += 1;
    }
}

test "a park stops a finished RX arm before it can receive a successor" {
    if (!parking_enabled) return error.SkipZigTest;
    for ([_]enum { settlement, guard, own_ack }{ .settlement, .guard, .own_ack }) |entry| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        state.generations[0].filter.pan = 0x1234;
        state.generations[0].filter.short = 1;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        state.rx_dma[0..12].* = unacked_frame;
        switch (entry) {
            .settlement => mac.service = live_end,
            .guard => mac.guard = live_end,
            .own_ack => {
                state.rx_dma[1] |= 0x20;
                mac.service = live_end;
                state.dispatch_interrupt(&mac);
                try std.testing.expectEqual(.A, state.phase);
                mac.park_ack = .{ .bits = .{ .our_ack = true }, .ack_pending = false, .quiescent = false };
            },
        }
        // A successor that ends while the park still waits for a quiet MAC.
        mac.park_deferrals = 1;
        mac.park_end = live_end;
        _ = try state.park(&mac, mac.now +% park_settlement_us);
        try std.testing.expectEqual(1, mac.parks);
        try std.testing.expectEqual(1, mac.stop_count);
        const received: u32 = if (mac.park_end == null) 2 else 1;
        try std.testing.expectEqual(received, try drain_received(&state, &mac));
    }
}

test "a Busy park leaves RX listening and the TX running" {
    if (!parking_enabled) return error.SkipZigTest;
    const Work = enum { frame, guard_frame, own_ack, sent, acked, peer_watchdog, peer_retry, cca_busy };
    for (std.enums.values(Work)) |work| for ([_]bool{ false, true }) |refused| {
        // The bench refuses before the handoff, so its guard never runs.
        if (refused and (work == .guard_frame or work == .own_ack)) continue;
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        state.generations[0].filter.pan = 0x1234;
        state.generations[0].filter.short = 1;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        state.rx_dma[0..12].* = unacked_frame;
        const deadline = mac.now +% park_settlement_us;
        switch (work) {
            .frame => mac.service = live_end,
            .guard_frame => mac.guard = live_end,
            .own_ack => {
                state.rx_dma[1] |= 0x20;
                mac.service = live_end;
                state.dispatch_interrupt(&mac);
                try std.testing.expectEqual(.A, state.phase);
                mac.park_ack = .{ .bits = .{ .our_ack = true }, .ack_pending = false, .quiescent = false };
                mac.ack_wait_us = park_settlement_us;
            },
            .sent, .acked, .peer_watchdog, .peer_retry, .cca_busy => {
                const requests_ack = work != .sent;
                const len = try state.stage_tx(&.{ if (requests_ack) 0x21 else 1, 8, 7, 0x34, 0x12, 1, 0 });
                const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = work == .cca_busy, .max_backoffs = 0, .retries = @intFromBool(work == .peer_retry) } };
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
                switch (work) {
                    .sent => mac.service = .{ .bits = .{ .tx_end = true }, .quiescent = false },
                    .cca_busy => {
                        state.tx.?.request.max_backoffs = 5;
                        mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 25, .quiescent = false };
                    },
                    else => {
                        mac.service = .{ .bits = .{ .tx_end = true }, .quiescent = false };
                        state.dispatch_interrupt(&mac);
                        try std.testing.expectEqual(.W, state.phase);
                        state.queue.bytes(state.tx.?.peer_slot.?)[0..6].* = .{ 5, 0x02, 0, 7, 0, 0 };
                        if (work == .acked) {
                            mac.service = .{ .bits = .{ .peer_ack = true }, .peer_active = false, .quiescent = false };
                        } else {
                            mac.now = state.timers[@backingInt(Timer.terminal)].target;
                            mac.service = .{ .bits = .{ .watchdog = true }, .timer1 = state.timers[@backingInt(Timer.terminal)].generation, .software_peer_timeout = true };
                            mac.final = .{ .bits = .{ .tx_abort = true }, .tx_reason = abort.tx_stop };
                        }
                    },
                }
            },
        }
        const stops = mac.stop_count;
        if (refused) {
            mac.park_refusals = 5;
        } else if (work != .own_ack) {
            // The cutoff passes after the settlement, before its STOP.
            mac.settlement_us = park_settlement_us;
        }
        const cutoff = if (refused) mac.now +% park_settlement_us else @max(deadline, mac.now +% 1);
        try std.testing.expectError(error.Busy, state.park(&mac, cutoff));
        try std.testing.expectEqual(0, mac.parks);
        try std.testing.expect(!mac.parked and mac.park_cutoff == null);
        // The producer the settlement finished retires before the refusal.
        try std.testing.expect(state.retiring == null and !state.peer_watchdog_due);
        try std.testing.expectEqual(stops + 1, mac.stop_count);
        switch (work) {
            .peer_retry => {
                try std.testing.expectEqual(.T, state.phase);
                try std.testing.expectEqual(0, state.tx.?.request.retries);
            },
            .cca_busy => {
                try std.testing.expectEqual(.B, state.phase);
                try std.testing.expectEqual(.slot, state.timers[@backingInt(Timer.continuation)].role.?);
            },
            else => try std.testing.expect(state.phase == .R and state.tx == null),
        }
        if (state.phase == .T) continue;
        try std.testing.expect(state.data != null);
        try std.testing.expectEqual(hw_events.rx, state.producer_mask);
        // The restarted arm delivers the next frame.
        const before = try drain_received(&state, &mac);
        try std.testing.expectEqual(@intFromBool(work == .frame or work == .guard_frame or work == .own_ack), before);
        state.rx_dma[0..12].* = unacked_frame;
        mac.service = live_end;
        mac.service.quiescent = true;
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(1, try drain_received(&state, &mac));
    };
}

test "a response window earned in a Busy park ends at its deadline" {
    if (!parking_enabled) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .now = 100 };
    var event: ?Radio.Event = null;
    state.generations[0].idle = false;
    const len = try state.stage_tx(&.{ 0x63, 0x88, 7, 0x34, 0x12, 1, 0, 2, 0, 4 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
    mac.service = .{ .bits = .{ .tx_end = true }, .quiescent = false };
    state.dispatch_interrupt(&mac);
    try std.testing.expectEqual(.W, state.phase);
    state.queue.bytes(state.tx.?.peer_slot.?)[0..6].* = .{ 5, 0x12, 0, 7, 0, 0 };
    mac.service = .{ .bits = .{ .peer_ack = true }, .peer_active = false, .quiescent = false };
    mac.settlement_us = 100;
    try std.testing.expectError(error.Busy, state.park(&mac, mac.now +% 50));
    try std.testing.expectEqual(@as(?u8, 11), state.response);
    try std.testing.expectEqual(11, state.data.?.channel);
    // No later dispatch ends the window unless its compare runs.
    const compare = state.timers[@backingInt(Timer.continuation)];
    try std.testing.expectEqual(.response, compare.role.?);
    try std.testing.expect(compare.generation != 0);
    try std.testing.expectEqual(compare.generation, mac.armed[@backingInt(Timer.continuation)]);
    mac.now = compare.target;
    mac.service = .{ .bits = .{ .deadline = true }, .timer0 = compare.generation };
    state.dispatch_interrupt(&mac);
    try std.testing.expectEqual(@as(?u8, null), state.response);
    try std.testing.expectEqual(.I, state.phase);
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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

/// Transmit on channel 15 to an end that the outcome names.
const TxEnd = enum { sent, acked, pending, no_ack, access_failure, coex_break };

fn transmit_to(state: *State, mac: *TestMac, outcome: TxEnd) !void {
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ if (outcome == .sent) 0x43 else 0x63, 0x88, 7, 0x34, 0x12, 1, 0, 2, 0, 4 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 15, .cca = outcome == .access_failure, .max_backoffs = 0, .retries = 0 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(mac, &tx, &event));
    switch (outcome) {
        .access_failure => mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 25 },
        .coex_break => {
            mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 18 };
            mac.final = mac.service;
        },
        else => mac.service = .{ .bits = .{ .tx_end = true }, .quiescent = outcome == .sent },
    }
    state.dispatch_interrupt(mac);
    switch (outcome) {
        .acked, .pending => {
            state.queue.bytes(state.tx.?.peer_slot.?)[0..6].* = .{ 5, if (outcome == .pending) 0x12 else 0x02, 0, 7, 0, 0 };
            mac.service = .{ .bits = .{ .peer_ack = true }, .peer_active = false };
            state.dispatch_interrupt(mac);
        },
        .no_ack => {
            mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 16 };
            state.dispatch_interrupt(mac);
        },
        else => {},
    }
    mac.service = .{};
    mac.final = .{};
    const expected: Radio.TxStatus = switch (outcome) {
        .sent => .sent,
        .acked, .pending => .acked,
        .no_ack => .no_ack,
        .access_failure => .channel_access_failure,
        .coex_break => .failed,
    };
    while (true) {
        _ = state.dispatch(mac, &.{ .poll = .drain }, &event);
        const result = event orelse return error.TestUnexpectedResult;
        if (result == .tx_started) continue;
        try std.testing.expectEqual(expected, result.tx_done.status);
        return;
    }
}

test "every TX completion after Sleep restores the idle RX policy" {
    for (std.enums.values(TxEnd)) |outcome| for ([_]bool{ false, true }) |idle| {
        if (outcome == .coex_break and !parking_enabled) continue;
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 20 }, &event));
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .setting = .{ .idle = idle } }, &event));
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.sleep, &event));
        try std.testing.expectEqual(.sleep, state.logical_state());
        try transmit_to(&state, &mac, outcome);
        if (idle) {
            // Idle RX covers a pending response, on the requested channel.
            try std.testing.expectEqual(@as(?u8, null), state.response);
            try std.testing.expectEqual(.R, state.phase);
            try std.testing.expectEqual(20, state.data.?.channel);
            try std.testing.expectEqual(.receive, state.logical_state());
        } else if (outcome == .pending) {
            try std.testing.expectEqual(@as(?u8, 15), state.response);
        } else {
            try std.testing.expectEqual(.sleep, state.logical_state());
        }
        // A Sleep after the TX suspends the policy again.
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.sleep, &event));
        try std.testing.expect(state.phase == .I and state.data == null);
    };
}

test "a TX admitted after Enable leaves idle RX on" {
    var state: State = .{ .installed = true };
    var mac: TestMac = .{ .now = 100 };
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .enable = true }, &event));
    try std.testing.expectEqual(.sleep, state.logical_state());
    try transmit_to(&state, &mac, .sent);
    try std.testing.expectEqual(.receive, state.logical_state());
}

test "a TX canceled by Sleep or whose policy goes off ends asleep" {
    for ([_]Call{ .sleep, .{ .setting = .{ .idle = false } } }) |call| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 0x41, 0x88, 7, 0x34, 0x12, 1, 0, 2, 0, 4 });
        const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &call, &event));
        if (call != .sleep) {
            mac.service = .{ .bits = .{ .tx_end = true } };
            state.dispatch_interrupt(&mac);
        }
        try std.testing.expect(state.tx == null and state.data == null);
        try std.testing.expectEqual(.sleep, state.logical_state());
    }
}

test "a refused TX and a measurement leave the idle RX policy suspended" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .now = 100 };
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ 0x41, 0x88, 7, 0x34, 0x12, 1, 0, 2, 0, 4 });
    const refused: Call = .{ .tx = .{ .len = len, .channel = 27, .cca = false, .max_backoffs = 0, .retries = 0 } };
    try std.testing.expectEqual(Reply{ .failure = error.InvalidArgument }, state.dispatch(&mac, &refused, &event));
    try std.testing.expectEqual(.sleep, state.logical_state());
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.cca, &event));
    mac.service = .{ .bits = .{ .ed_end = true } };
    state.dispatch_interrupt(&mac);
    try std.testing.expect(state.measurement == null and state.data == null);
    try std.testing.expectEqual(.sleep, state.logical_state());
}

test "a TX that a park ends restores the idle RX policy with the radio" {
    if (!parking_enabled) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .now = 100 };
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ 0x41, 0x88, 7, 0x34, 0x12, 1, 0, 2, 0, 4 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
    mac.final = .{ .bits = .{ .tx_end = true } };
    _ = try state.park(&mac, mac.now +% park_settlement_us);
    try std.testing.expect(state.tx == null and state.data == null);
    try state.resume_park(&mac);
    try std.testing.expectEqual(.R, state.phase);
    try std.testing.expect(state.data != null);
}

test "quiet idle park stays asleep with idle policy enabled" {
    if (!parking_enabled) return error.SkipZigTest;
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
pub const parking_enabled = if (@import("builtin").is_test)
    @import("portable-host-options").coex
else
    @import("microzig").hal.ieee802154_coex_layout;

test "expired park reports its own cutoff without consuming an earlier timeout" {
    if (!parking_enabled) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .now = 100 };
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
    if (recording) state.capture_fault(.radio_timeout, fault_site(.terminal_watchdog));
    try std.testing.expectError(error.Busy, state.park(&mac, 100));
    try std.testing.expectEqual(.park_cutoff, state.lifecycle_state().timeout.?.site);
    if (recording) try std.testing.expectEqual(.terminal_watchdog, state.peek_fault_record().?.site);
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
    if (!parking_enabled) return error.SkipZigTest;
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
    if (!parking_enabled) return error.SkipZigTest;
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
    var state: State = .{ .installed = true, .phase = .I };
    state.lifecycle_state().callback = .{ .context = &observer, .call = Observer.notify };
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

// Step 2 host matrix (tables 3 and 4).
// RX_DONE enhanced ACK R/B/A, on-time, withheld, readback and MIC failure:
//   "enhanced ACK spends and reports counters", "security register readback
//   mismatch refuses Notify and TX", and portable_matrix's "ESP enhanced ACK
//   IEs survive peer matching" (also W peer RX and CSL/probing).
// RX_ABORT 19 R/B/A, with and without a taken counter: portable_matrix's
//   "RX_ABORT 19 settles in R and B and preserves counters after Notify".
// TX_ABORT 19 C/T/W and C6 break K: "security terminals in C, T and W",
//   "secure TX abort keeps the engine selected until verified STOP".
// CCA busy, failed preparation and counter return C/T: "TX takes at command",
//   "chained IRQ launch refuses register mismatch and MIC timeout", and
//   drivers' "counter return requires the same live key".
// Launch/CSL and retries: "CSL is sampled per retry and a matched resend
//   preserves the sealed header". Filter setting: portable_matrix's
//   "reference matrix agrees on accept-unaddressed".
// Entropy D/I/quiet R: "disabled entropy falls back", "entropy arm works
//   independently", and "foreground entropy waits through a full response
//   window and owned frame". B/A/C/T/W/M/K: "entropy waits for each live
//   owner and C6 recovery". ED_DONE/ED_ABORT/ED_COEX_REJECT and per-read checks:
//   "entropy arm rejects ramp" and "entropy deadline counts aborted arms".
// Deinit D/I/R: "successful deinit wipes MAC state" (includes diagnostic
//   read-back failure).
// Timed Q and receive windows: the "step 3" tests at the end of this file.

const step2_keys: Radio.MacKeys = .{
    .index = 1,
    .previous = @splat(1),
    .current = @splat(2),
    .next = @splat(3),
    .frame_counter = 9,
};

test "step 2 enhanced ACK spends and reports counters on notify, withholding and security abort" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const frame = [_]u8{ 0x69, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 7, 0, 0, 0, 0 };
    const limit = enhanced_mac.ack_timing(is_h2).budget() - enhanced_mac.irq_entry_allowance_us;
    for (0..8) |case| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
        try state.extension().security.keys.install(&step2_keys);
        var mac: TestMac = .{
            .now = 100,
            .seal_delay = switch (case) {
                1 => limit + 1,
                6, 7 => 130,
                else => limit,
            },
            .seal_failure = case == 2 or case == 5 or case == 7,
        };
        if (case == 4) mac.security_bank.mismatch = .SEC_EXTEND_ADDRESS1;
        var event: ?Radio.Event = null;
        try equal(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        state.rx_dma[0] = frame.len + Radio.fcs_len;
        @memcpy(state.rx_dma[1..][0..frame.len], &frame);
        if (case == 5) state.rx_dma[10] = 0x09; // MIC-only, same MIC length.
        mac.service.bits.rx_end = true;
        state.dispatch_interrupt(&mac);
        const notified = case == 0 or case == 3;
        try equal(@as(usize, @intFromBool(notified)), mac.ack_notifies);
        if (notified) {
            mac.service.bits.our_ack = case == 0;
            mac.service.bits.rx_abort = case == 3;
            mac.service.rx_reason = if (case == 3) 19 else 0;
            state.dispatch_interrupt(&mac);
        }
        const polled = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        errdefer std.debug.print("case {d}, poll {any}, phase {s}, queue {d}, event {any}\n", .{
            case, polled, @tagName(state.phase), state.queue.len, event,
        });
        try std.testing.expect(event != null);
        try equal(std.meta.Tag(Radio.Event).rx, std.meta.activeTag(event.?));
        try equal(case == 0, event.?.rx.ack_sent);
        try equal(@as(u32, 9), event.?.rx.ack_security.?.frame_counter);
        try equal(@as(u32, 10), state.extension().security.keys.lookup(1).?.next);
        try equal(Phase.R, state.phase);
        try std.testing.expect(!state.queue.backlog());
    }
}

test "step 2 TX takes at command, returns on refusal and busy CCA, spends on security abort" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const frame = [_]u8{ 0x49, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 7, 0, 0, 0, 0 };
    for (0..6) |case| {
        var state: State = .{ .installed = true, .phase = .I };
        try state.extension().security.keys.install(&step2_keys);
        var mac: TestMac = .{
            .now = 10,
            .seal_failure = case == 0 or case == 5,
            .corrupt_header = case == 4,
        };
        var event: ?Radio.Event = null;
        var request = frame;
        if (case == 5) request[9] = 0x09;
        const len = try state.stage_tx(&request);
        const plan = try keys.TxPlan.prepare(&request, .assign_counter);
        const chained = case == 1 or case == 2;
        const launched = chained or case == 3;
        try equal(Reply.ok, state.dispatch(&mac, &.{ .tx = .{
            .len = len,
            .channel = 11,
            .cca = chained,
            .max_backoffs = 0,
            .retries = 0,
            .security = plan,
        } }, &event));
        try equal(@as(usize, @intFromBool(launched)), mac.tx_commands);
        if (launched) {
            try equal(@as(u32, 10), state.extension().security.keys.lookup(1).?.next);
            if (case == 2) state.extension().security.keys.raise(20);
            mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = if (chained) 25 else 19, .extended = .{ .tx_security_reason = 4 } };
            state.dispatch_interrupt(&mac);
        }
        const polled = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        errdefer std.debug.print("case {d}, poll {any}, phase {s}, queue {d}, event {any}\n", .{
            case, polled, @tagName(state.phase), state.queue.len, event,
        });
        try std.testing.expect(event != null);
        try equal(std.meta.Tag(Radio.Event).tx_done, std.meta.activeTag(event.?));
        try equal(if (chained) Radio.TxStatus.channel_access_failure else .failed, event.?.tx_done.status);
        try equal(case == 2 or case == 3, event.?.tx_done.sent_header != null);
        try equal(@as(u32, switch (case) {
            0, 1, 4, 5 => 9,
            2 => 20,
            else => 10,
        }), state.extension().security.keys.lookup(1).?.next);
    }
}

test "step 2 entropy arm works independently of enhanced MAC and discards ED results" {
    if (!entropy_enabled) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    for ([_]?u8{ null, 24, 26 }) |reason| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 11 };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = portable_entropy.duration_us, .entropy = true } }, &event));
        try equal(Phase.M, state.phase);
        try equal(@as(?u64, 11), state.measurement.?.entropy.?.started);
        try equal(Reply{ .failure = error.Busy }, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = portable_entropy.duration_us, .entropy = true } }, &event));
        mac.service = .{ .bits = .{ .ed_end = reason == null, .rx_abort = reason != null }, .rx_reason = reason orelse 0 };
        state.dispatch_interrupt(&mac);
        try equal(Phase.I, state.phase);
        try equal(@as(?portable_entropy.End, if (reason) |code| if (code == 26) .coex_refused else .aborted else .complete), state.extension().entropy_end);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try equal(@as(?Radio.Event, null), event);
    }
}

test "step 2 secure TX abort keeps the engine selected until verified STOP" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const frame = [_]u8{ 0x49, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 7, 0, 0, 0, 0 };
    for ([_]bool{ false, true }) |chained| {
        var state: State = .{ .installed = true, .phase = .I };
        try state.extension().security.keys.install(&step2_keys);
        var mac: TestMac = .{ .now = 10 };
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&frame);
        const plan = try keys.TxPlan.prepare(&frame, .assign_counter);
        try equal(Reply.ok, state.dispatch(&mac, &.{ .tx = .{
            .len = len,
            .channel = 11,
            .cca = chained,
            .max_backoffs = 0,
            .retries = 0,
            .security = plan,
        } }, &event));
        const reasons: []const u8 = if (parking_enabled) &.{ 18, 19 } else &.{19};
        const launched = state;
        for (reasons) |reason| {
            state = launched;
            mac.stop_count = 0;
            mac.stop_count_at_security_clear = null;
            mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = reason, .quiescent = false };
            state.dispatch_interrupt(&mac);
            try equal(@as(u32, 1), mac.stop_count);
            try equal(@as(?u32, 1), mac.stop_count_at_security_clear);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try equal(Radio.TxStatus.failed, event.?.tx_done.status);
            const sent = event.?.tx_done.sent_header.?;
            try equal(@as(u32, 9), std.mem.readInt(u32, sent[10..14], .little));
            try equal(@as(u32, 10), state.extension().security.keys.lookup(1).?.next);
        }
    }
}

test "step 2 successful deinit wipes MAC state from disabled idle and quiet receive" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]Phase{ .D, .I, .R }) |phase| {
        var state: State = .{ .installed = true, .phase = if (phase == .D) .D else .I };
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        const security = &state.extension().security;
        try security.keys.install(&step2_keys);
        const peer = Radio.Peer{ .short = 2, .extended = @splat(0x22) };
        security.csl = .{ .period = 8, .peer = peer };
        security.sample_us = 1000;
        try security.set_probe(peer, .{ .lqi = true, .link_margin = false, .rssi = false });
        security.record_tx_seal(security.keys.lookup(1).?, 8, &.{ 0, 0, 0, 0 }, 0, &@splat(1));
        state.extension().rebuild_peers();
        if (phase == .R)
            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        try std.testing.expect(security_registers.program(&mac.security_bank, &step2_keys.current, peer.extended, 17));
        mac.security_bank.key_reads = 0;
        mac.security_bank.mismatch = .SEC_KEY3;
        try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.deinit, &event));
        try std.testing.expect(state.installed);
        try std.testing.expectEqualDeep(keys.State{}, state.extension().security);
        try std.testing.expectEqualDeep(ack_first.Peers{}, state.extension().peers);
        try std.testing.expectEqual(4, mac.security_bank.key_reads);
        const fault = state.dispatch(&mac, &.fault_pending, &event).fault;
        try std.testing.expect(fault.pending);
        try std.testing.expectEqual(.producer_revocation, fault.reason.?);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(.producer_revocation, event.?.fault.reason);
        mac.security_bank.mismatch = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.deinit, &event));
        try std.testing.expectEqualSlices(u32, &@as([4]u32, @splat(0)), mac.security_bank.words[0..4]);
        try std.testing.expectEqual(8, mac.security_bank.key_reads);
        try std.testing.expect(!mac.security_bank.control.enabled);
        try std.testing.expect(!state.installed);
        try std.testing.expectEqualDeep(keys.State{}, state.extension().security);
    }
}

test "a deinit whose security engine stays enabled still zeroes the key registers and the RAM keys" {
    if (!enhanced) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .D };
    var mac: TestMac = .{ .now = 100 };
    var event: ?Radio.Event = null;
    try state.extension().security.keys.install(&step2_keys);
    try std.testing.expect(security_registers.program(&mac.security_bank, &step2_keys.current, @splat(0x22), 17));
    mac.security_bank.enable_stuck = true;
    try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.deinit, &event));
    try std.testing.expectEqualSlices(u32, &@as([4]u32, @splat(0)), mac.security_bank.words[0..4]);
    try std.testing.expectEqualDeep(keys.State{}, state.extension().security);
    try std.testing.expectEqual(.producer_revocation, state.dispatch(&mac, &.fault_pending, &event).fault.reason.?);
}

test "step 2 foreground entropy waits through a full response window and owned frame and replaces interrupted arms" {
    if (!entropy_enabled) return error.SkipZigTest;
    const Source = struct {
        state: State = .{ .installed = true, .phase = .I },
        mac: TestMac = .{ .now = 10 },
        waits: usize = 0,
        arms: usize = 0,
        reads: usize = 0,
        terminals: usize = 0,

        pub fn entropy_time(self: *const @This()) ?u64 {
            return self.mac.now;
        }

        pub fn fill_from_sar(_: *const @This(), bytes: []u8) []u8 {
            return bytes;
        }
        pub fn enable_entropy_rf(_: *@This()) portable_entropy.EnableError!void {
            return error.HardwareFault;
        }
        pub fn disable_entropy_rf(_: *@This()) bool {
            return true;
        }

        pub fn wait_busy(_: *@This()) bool {
            return true;
        }
        pub fn read_arm_word(self: *@This()) ?u32 {
            const arm = self.state.measurement.?.entropy.?;
            const bits = self.mac.service.bits;
            self.reads += 1;
            if (!arm.ready(self.state.arm, self.mac.now, bits.ed_end, bits.rx_abort)) return null;
            return if (self.arms == 1) 0x04030201 else 0x08070605;
        }

        pub fn arm_status(self: *@This(), start: bool) Radio.Error!?portable_entropy.End {
            var event: ?Radio.Event = null;
            if (start) {
                const call: Call = .{ .scan = .{ .channel = 0, .duration = portable_entropy.duration_us, .entropy = true } };
                switch (self.state.dispatch(&self.mac, &call, &event)) {
                    .ok => self.arms += 1,
                    .failure => |err| {
                        self.waits += 1;
                        const timer = self.state.timers[@backingInt(Timer.continuation)];
                        if (self.waits == 1) {
                            self.mac.now = timer.target - 10;
                            self.mac.service = .{ .bits = .{ .rx_sfd = true }, .rx_owned = true };
                        } else {
                            self.mac.now = timer.target + 200;
                            const frame = [_]u8{ 1, 8, 7, 0x34, 0x12, 1, 0 };
                            self.state.rx_dma[0] = frame.len + Radio.fcs_len;
                            @memcpy(self.state.rx_dma[1..][0..frame.len], &frame);
                            self.mac.service = .{ .bits = .{ .rx_end = true } };
                        }
                        self.state.dispatch_interrupt(&self.mac);
                        self.mac.service = .{};
                        return err;
                    },
                    else => unreachable,
                }
            } else {
                const arm = self.state.measurement.?.entropy.?;
                const elapsed = self.mac.now - arm.started.?;
                if (elapsed == 0) {
                    self.mac.now += portable_entropy.ramp_us;
                    // An RF refusal is already latched at the first eligible word read.
                    if (self.arms == 2)
                        self.mac.service = .{ .bits = .{ .rx_abort = true }, .rx_reason = 26 };
                    return null;
                }
                if (self.arms == 1) self.mac.service = .{ .bits = .{ .rx_abort = true }, .rx_reason = 24 };
                if (self.arms == 3) self.mac.service = .{ .bits = .{ .ed_end = true } };
                switch (self.state.dispatch(&self.mac, null, &event)) {
                    .ok => {},
                    .failure => |err| return err,
                    else => unreachable,
                }
            }
            const end = self.state.extension().entropy_end;
            if (end != null) self.terminals += 1;
            self.state.extension().entropy_end = null;
            return end;
        }
    };
    var source: Source = .{};
    var event: ?Radio.Event = null;
    source.state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
    try std.testing.expectEqual(Reply.ok, source.state.dispatch(&source.mac, &.{ .receive = 11 }, &event));
    source.state.response = 11;
    var actions: Actions = .{};
    source.state.timer_arm(&actions, .continuation, .response, 100_000);
    source.state.flush(&source.mac, &actions);

    var output: [7]u8 = @splat(0);
    try std.testing.expect(portable_entropy.fill(&source, &output, false));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7 }, &output);
    try std.testing.expectEqual(2, source.waits);
    try std.testing.expectEqual(3, source.arms);
    try std.testing.expectEqual(3, source.terminals);
    try std.testing.expectEqual(6, source.reads);
    try std.testing.expect(source.state.response == null and source.state.phase == .R);
    _ = source.state.dispatch(&source.mac, &.{ .poll = .drain }, &event);
    try std.testing.expect(event.? == .rx);
    try std.testing.expect(!source.state.queue.backlog());
}

test "step 2 probing uses the receive RSSI and the advertised chip sensitivity" {
    if (!enhanced) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I };
    state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
    try state.extension().security.set_probe(.{ .short = 2, .extended = @splat(0x22) }, .{
        .lqi = false,
        .link_margin = true,
        .rssi = true,
    });
    state.extension().rebuild_peers();
    for ([_]i8{ 0, 5 }) |offset| {
        var mac: TestMac = .{ .now = 100, .rssi_offset = offset };
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        const frame = [_]u8{ 0x61, 0xa9, 0x34, 0x12, 1, 0, 2, 0 };
        state.rx_dma[0] = frame.len + Radio.fcs_len;
        @memcpy(state.rx_dma[1..][0..frame.len], &frame);
        state.rx_dma[1 + frame.len] = @bitCast(@as(i8, -80));
        mac.service = .{ .bits = .{ .rx_end = true } };
        state.dispatch_interrupt(&mac);
        const bytes = state.own_ack_octets();
        const parsed = try enhanced_mac.codec.frame.parse(bytes);
        const expected: [2]u8 = if (!is_h2) .{ 47, 98 } else if (offset == 0) .{ 43, 98 } else .{ 53, 108 };
        try std.testing.expectEqualSlices(u8, &expected, parsed.header_ies[6..8]);
        mac.service = .{ .bits = .{ .our_ack = true } };
        state.dispatch_interrupt(&mac);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(@as(i8, -80) + (if (is_h2) offset else 0), event.?.rx.rssi);
        try std.testing.expectEqual(if (is_h2) @as(i8, -102) else -104, state.dispatch(&mac, &.receive_sensitivity, &event).sample);
    }
}

test "step 2 security register readback mismatch refuses Notify and TX" {
    if (!enhanced) return error.SkipZigTest;
    const frame = [_]u8{ 0x69, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 7, 0, 0, 0, 0 };
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .now = 10 };
    var event: ?Radio.Event = null;
    state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
    try state.extension().security.keys.install(&step2_keys);
    mac.security_bank.mismatch = .SEC_KEY2;
    const len = try state.stage_tx(&frame);
    const plan = try keys.TxPlan.prepare(&frame, .assign_counter);
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .tx = .{
        .len = len,
        .channel = 11,
        .cca = false,
        .max_backoffs = 0,
        .retries = 0,
        .security = plan,
    } }, &event));
    try std.testing.expectEqual(0, mac.tx_commands);
    try std.testing.expectEqual(4, mac.security_bank.key_reads);
    try std.testing.expectEqual(9, state.extension().security.keys.lookup(1).?.next);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(.failed, event.?.tx_done.status);
    try std.testing.expectEqual(null, event.?.tx_done.sent_header);

    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
    state.rx_dma[0] = frame.len + Radio.fcs_len;
    @memcpy(state.rx_dma[1..][0..frame.len], &frame);
    mac.service = .{ .bits = .{ .rx_end = true } };
    state.dispatch_interrupt(&mac);
    try std.testing.expectEqual(0, mac.ack_notifies);
    try std.testing.expectEqual(8, mac.security_bank.key_reads);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expect(!event.?.rx.ack_sent);
    try std.testing.expectEqual(9, event.?.rx.ack_security.?.frame_counter);
    try std.testing.expectEqual(10, state.extension().security.keys.lookup(1).?.next);

    // Without security the engine is only read, and has to be off.
    const unsecured = [_]u8{ 0x61, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0 };
    mac.security_bank.mismatch = null;
    mac.security_bank.enable_stuck = true;
    state.rx_dma[0] = unsecured.len + Radio.fcs_len;
    @memcpy(state.rx_dma[1..][0..unsecured.len], &unsecured);
    mac.service = .{ .bits = .{ .rx_end = true } };
    state.dispatch_interrupt(&mac);
    // An engine that will not clear also faults the radio.
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(.producer_revocation, event.?.fault.reason);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expect(!event.?.rx.ack_sent);
    try std.testing.expectEqual(null, event.?.rx.ack_security);
    try std.testing.expectEqual(10, state.extension().security.keys.lookup(1).?.next);
    try std.testing.expectEqual(8, mac.security_bank.key_reads);
}

test "step 2 a security engine clear that reads back enabled faults before RX rearms" {
    if (!enhanced) return error.SkipZigTest;
    const secured = [_]u8{ 0x69, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 7, 0, 0, 0, 0 };
    for ([_]enum { ack_withheld, rx_retired, tx_refused, tx_retired }{ .ack_withheld, .rx_retired, .tx_refused, .tx_retired }) |case| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 10 };
        var event: ?Radio.Event = null;
        state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
        try state.extension().security.keys.install(&step2_keys);
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        const starts = mac.rx_starts;
        switch (case) {
            .ack_withheld => {
                // The engine is on before an ACK that software seals.
                mac.security_bank.enable_stuck = true;
                state.rx_dma[0] = secured.len + Radio.fcs_len;
                @memcpy(state.rx_dma[1..][0..secured.len], &secured);
                state.rx_dma[10] = 9;
                mac.service = .{ .bits = .{ .rx_end = true } };
            },
            .rx_retired, .tx_refused, .tx_retired => {
                // rx_retired: the clear after admission retires RX does not
                // hold. tx_refused: the clear before the launch does not.
                if (case == .rx_retired) mac.security_bank.enable_stuck = true;
                mac.stick_security_at_launch = case == .tx_refused;
                const len = try state.stage_tx(&secured);
                const plan = try keys.TxPlan.prepare(&secured, .assign_counter);
                const admitted: Reply = if (case == .rx_retired) .{ .failure = error.Aborted } else .ok;
                try std.testing.expectEqual(admitted, state.dispatch(&mac, &.{ .tx = .{
                    .len = len,
                    .channel = 11,
                    .cca = false,
                    .max_backoffs = 0,
                    .retries = 0,
                    .security = plan,
                } }, &event));
                // A retirement clear after a launched TX does not hold.
                mac.security_bank.enable_stuck = true;
                mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 19 };
            },
        }
        if (case == .ack_withheld or case == .tx_retired) state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(Phase.D, state.phase);
        try std.testing.expectEqual(starts, mac.rx_starts);
        try std.testing.expectEqual(0, mac.ack_notifies);
        try std.testing.expectEqual(.producer_revocation, state.dispatch(&mac, &.fault_pending, &event).fault.reason.?);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(.producer_revocation, event.?.fault.reason);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        switch (case) {
            .ack_withheld => try std.testing.expect(!event.?.rx.ack_sent),
            // The refused call owns no result.
            .rx_retired => try std.testing.expect(event == null),
            .tx_refused, .tx_retired => try std.testing.expectEqual(.failed, event.?.tx_done.status),
        }
    }
}

test "step 2 CSL is sampled per retry and a matched resend preserves the sealed header" {
    if (!enhanced) return error.SkipZigTest;
    const frame = [_]u8{
        0x69, 0xaa, 9, 0x34, 0x12, 1, 0,    2,    0, 0x0d, 0, 0, 0, 0, 1,
        4,    0x0d, 0, 0,    0,    0, 0x80, 0x3f, 7, 0,    0, 0, 0,
    };
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .now = 30 };
    var event: ?Radio.Event = null;
    try state.extension().security.keys.install(&step2_keys);
    state.extension().security.csl = .{ .period = 8, .peer = .{ .short = 1, .extended = @splat(0x11) } };
    state.extension().rebuild_peers();
    state.extension().security.sample_us = enhanced_mac.tx_csl_reference(is_h2, mac.now + enhanced_mac.tx_preparation_lead_us, false) + 736;
    for ([_]Radio.TxSecurity{ .assign_counter, .keep_counter }) |mode| {
        var request = frame;
        if (mode == .keep_counter)
            @memcpy(request[0..23], state.extension().security_results.header().?);
        const len = try state.stage_tx(&request);
        const plan = try keys.TxPlan.prepare(&request, mode);
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .tx = .{
            .len = len,
            .channel = 11,
            .cca = false,
            .max_backoffs = 0,
            .retries = if (mode == .assign_counter) 1 else 0,
            .security = plan,
        } }, &event));
        const staged = state.tx_dma[1..][0..frame.len];
        if (mode == .assign_counter) {
            try std.testing.expectEqualSlices(u8, &.{ 5, 0, 8, 0 }, staged[17..21]);
            try std.testing.expectEqual(9, staged[10]);
            mac.service = .{ .bits = .{ .tx_end = true } };
            state.dispatch_interrupt(&mac);
            mac.now = 350;
            mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 16 };
            state.dispatch_interrupt(&mac);
            try std.testing.expectEqual(2, mac.tx_commands);
            try std.testing.expectEqualSlices(u8, &.{ 3, 0, 8, 0 }, staged[17..21]);
            try std.testing.expectEqual(10, staged[10]);
        } else {
            try std.testing.expectEqual(3, mac.tx_commands);
            try std.testing.expectEqualSlices(u8, request[0..23], staged[0..23]);
        }
        mac.service = .{ .bits = .{ .tx_end = true } };
        state.dispatch_interrupt(&mac);
        mac.now += 1000;
        mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 16 };
        state.dispatch_interrupt(&mac);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(.tx_started, std.meta.activeTag(event.?));
        if (mode == .assign_counter) _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(.no_ack, event.?.tx_done.status);
        if (mode == .assign_counter) {
            try std.testing.expectEqualSlices(u8, staged[0..23], event.?.tx_done.sent_header.?);
        } else {
            try std.testing.expectEqual(null, event.?.tx_done.sent_header);
        }
        try std.testing.expectEqual(11, state.extension().security.keys.lookup(1).?.next);
        if (mode == .keep_counter) {
            state.extension().security.csl = null;
            state.extension().rebuild_peers();
            const replay_len = try state.stage_tx(&request);
            const replay = try keys.TxPlan.prepare(&request, .keep_counter);
            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .tx = .{
                .len = replay_len,
                .channel = 11,
                .cca = false,
                .max_backoffs = 0,
                .retries = 0,
                .security = replay,
            } }, &event));
            try std.testing.expectEqual(3, mac.tx_commands);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expectEqual(.failed, event.?.tx_done.status);
            try std.testing.expectEqual(11, state.extension().security.keys.lookup(1).?.next);
        }
    }
}

test "step 2 security terminals in C, T and W" {
    if (!enhanced) return error.SkipZigTest;
    const bytes = [_]u8{ 0x69, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 7, 0, 0, 0, 0 };
    for ([_]Phase{ .C, .T, .W }) |phase| {
        var state: State = .{ .installed = true, .phase = .I };
        try state.extension().security.keys.install(&step2_keys);
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&bytes);
        const call: Call = .{ .tx = .{
            .len = len,
            .channel = 11,
            .cca = phase != .T,
            .max_backoffs = 0,
            .retries = 1,
            .security = try keys.TxPlan.prepare(&bytes, .assign_counter),
        } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &call, &event));
        if (phase == .W) {
            mac.service = .{ .bits = .{ .tx_end = true } };
            state.dispatch_interrupt(&mac);
        }
        try std.testing.expectEqual(phase, state.phase);
        mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 19, .extended = .{ .tx_security_reason = 4 } };
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(1, mac.tx_commands);
        try std.testing.expectEqual(10, state.extension().security.keys.lookup(1).?.next);
        try std.testing.expect(!mac.security_bank.control.enabled);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        if (phase == .W) {
            try std.testing.expectEqual(.producer_revocation, event.?.fault.reason);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expect(event.? == .tx_started);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expectEqual(.no_ack, event.?.tx_done.status);
        } else {
            try std.testing.expectEqual(.failed, event.?.tx_done.status);
        }
        try std.testing.expectEqual(9, event.?.tx_done.sent_header.?[10]);
    }
}

test "step 2 chained IRQ launch refuses register mismatch and MIC timeout" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |mic_timeout| {
        var bytes = [_]u8{ 0x49, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 7, 0, 0, 0, 0 };
        if (mic_timeout) bytes[9] = 0x09;
        var state: State = .{ .installed = true, .phase = .I };
        try state.extension().security.keys.install(&step2_keys);
        var mac: TestMac = .{ .now = 5, .mic_timeout = mic_timeout };
        if (!mic_timeout) mac.security_bank.mismatch = .SEC_KEY2;
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&bytes);
        const call: Call = .{ .tx = .{
            .len = len,
            .channel = 11,
            .cca = true,
            .max_backoffs = 2,
            .retries = 1,
            .security = try keys.TxPlan.prepare(&bytes, .assign_counter),
        } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &call, &event));
        try std.testing.expectEqual(Phase.B, state.phase);
        try std.testing.expectEqual(9, state.extension().security.keys.lookup(1).?.next);
        mac.now = state.timers[@backingInt(Timer.continuation)].target;
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(0, mac.tx_commands);
        try std.testing.expectEqual(if (mic_timeout) @as(usize, 0) else 4, mac.security_bank.key_reads);
        try std.testing.expectEqual(9, state.extension().security.keys.lookup(1).?.next);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(.failed, event.?.tx_done.status);
        try std.testing.expectEqual(null, event.?.tx_done.sent_header);
    }
}

test "step 2 entropy waits for each live owner and C6 recovery" {
    if (!entropy_enabled) return error.SkipZigTest;
    const Owner = enum { B, A, C, T, W, M, K };
    const Source = struct {
        state: State = .{ .installed = true, .phase = .I },
        mac: TestMac = .{ .now = 10 },
        waits: usize = 0,
        break_tx: bool,

        pub fn fill_from_sar(_: *const @This(), bytes: []u8) []u8 {
            return bytes;
        }
        pub fn enable_entropy_rf(_: *@This()) portable_entropy.EnableError!void {
            return error.HardwareFault;
        }
        pub fn disable_entropy_rf(_: *@This()) bool {
            return true;
        }

        pub fn wait_busy(_: *@This()) bool {
            return true;
        }
        pub fn read_arm_word(self: *const @This()) ?u32 {
            const arm = self.state.measurement.?.entropy.?;
            if (!arm.ready(self.state.arm, self.mac.now, false, false)) return null;
            return 0x04030201;
        }

        pub fn arm_status(self: *@This(), start: bool) Radio.Error!?portable_entropy.End {
            var event: ?Radio.Event = null;
            if (start) {
                const call: Call = .{ .scan = .{ .channel = 0, .duration = portable_entropy.duration_us, .entropy = true } };
                const reply = self.state.dispatch(&self.mac, &call, &event);
                if (reply == .ok) return null;
                if (reply.failure != error.Busy) return reply.failure;
                self.waits += 1;
                self.mac.service = switch (self.state.phase) {
                    .B => blk: {
                        self.mac.now = self.state.timers[@backingInt(Timer.continuation)].target;
                        break :blk .{};
                    },
                    .A => .{ .bits = .{ .our_ack = true } },
                    .C, .T => if (self.break_tx)
                        .{ .bits = .{ .tx_abort = true }, .tx_reason = 18 }
                    else
                        .{ .bits = .{ .tx_end = true } },
                    .W => .{ .bits = .{ .tx_abort = true }, .tx_reason = 16 },
                    .M => .{ .bits = .{ .ed_end = true } },
                    else => return error.HardwareFault,
                };
                if (self.break_tx) self.mac.final = self.mac.service;
                self.state.dispatch_interrupt(&self.mac);
                self.mac.final = .{};
                return error.Busy;
            }

            const arm = self.state.measurement.?.entropy.?;
            if (self.mac.now == arm.started.?) {
                self.mac.now += portable_entropy.ramp_us;
                return null;
            }
            self.mac.service = .{ .bits = .{ .ed_end = true } };
            self.state.dispatch_interrupt(&self.mac);
            const end = self.state.extension().entropy_end;
            self.state.extension().entropy_end = null;
            return end;
        }
    };
    const requesting = [_]u8{ 0x21, 8, 7, 0x34, 0x12, 1, 0 };
    for ([_]Owner{ .B, .A, .C, .T, .W, .M, .K }) |owner| {
        if (owner == .K and !parking_enabled) continue;
        var source: Source = .{ .break_tx = owner == .K };
        var event: ?Radio.Event = null;
        const state = &source.state;
        const mac = &source.mac;
        errdefer std.debug.print("entropy owner {t}; phase {t}\n", .{ owner, state.phase });
        switch (owner) {
            .A => {
                state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
                try std.testing.expectEqual(Reply.ok, state.dispatch(mac, &.{ .receive = 11 }, &event));
                state.rx_dma[0] = requesting.len + Radio.fcs_len;
                @memcpy(state.rx_dma[1..][0..requesting.len], &requesting);
                mac.service = .{ .bits = .{ .rx_end = true } };
                state.dispatch_interrupt(mac);
            },
            .M => try std.testing.expectEqual(Reply.ok, state.dispatch(mac, &.{ .scan = .{ .channel = 11, .duration = 100 } }, &event)),
            else => {
                const call: Call = .{ .tx = .{
                    .len = try state.stage_tx(&requesting),
                    .channel = 11,
                    .cca = owner == .B or owner == .C,
                    .max_backoffs = if (owner == .B) 2 else 0,
                    .retries = 0,
                } };
                try std.testing.expectEqual(Reply.ok, state.dispatch(mac, &call, &event));
                if (owner == .W) {
                    mac.service = .{ .bits = .{ .tx_end = true } };
                    state.dispatch_interrupt(mac);
                }
            },
        }
        try std.testing.expectEqualStrings(if (owner == .K) "T" else @tagName(owner), @tagName(state.phase));
        var output: [4]u8 = @splat(0);
        try std.testing.expect(portable_entropy.fill(&source, &output, false));
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &output);
        try std.testing.expectEqual(@as(usize, switch (owner) {
            .B => 3,
            .C, .T => 2,
            else => 1,
        }), source.waits);
        // K is synchronous inside the mask; the next foreground admission
        // reaches its ED command only after verified recovery.
        try std.testing.expectEqual(@as(?u32, if (owner == .K) 1 else 0), mac.recovery_count_at_ed);
    }
}

test "round 5 disabling CSL between launches cannot resend the old schedule" {
    if (!enhanced) return error.SkipZigTest;
    const bytes = [_]u8{ 0x69, 0xaa, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 4, 0x0d, 0, 0, 0, 0, 0x80, 0x3f, 7, 0, 0, 0, 0 };
    for ([_]bool{ false, true }) |cca| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 30 };
        var event: ?Radio.Event = null;
        try state.extension().security.keys.install(&step2_keys);
        state.extension().security.csl = .{ .period = 8, .peer = .{ .short = 1, .extended = @splat(0x11) } };
        state.extension().rebuild_peers();
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .tx = .{
            .len = try state.stage_tx(&bytes),
            .channel = 11,
            .cca = cca,
            .max_backoffs = 0,
            .retries = 1,
            .security = try keys.TxPlan.prepare(&bytes, .assign_counter),
        } }, &event));
        try std.testing.expectEqual(1, mac.tx_commands);
        mac.service = .{ .bits = .{ .tx_end = true } };
        state.dispatch_interrupt(&mac);
        state.extension().security.csl = null;
        state.extension().rebuild_peers();
        mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 16 };
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(1, mac.tx_commands);
        try std.testing.expectEqual(10, state.extension().security.keys.lookup(1).?.next);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event.? == .tx_started);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(.failed, event.?.tx_done.status);
        try std.testing.expectEqual(9, event.?.tx_done.sent_header.?[10]);
    }
}

test "round 5 entropy reports handoff startup IRQ foreground and owner-wait faults" {
    if (!entropy_enabled) return error.SkipZigTest;
    const scan: Call = .{ .scan = .{ .channel = 0, .duration = portable_entropy.duration_us, .entropy = true } };
    for ([_]enum { handoff, startup, irq, foreground, owner }{ .handoff, .startup, .irq, .foreground, .owner }) |site| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 10 };
        var event: ?Radio.Event = null;
        state.extension().entropy_drawing = true;
        const terminal = switch (site) {
            .handoff => terminal: {
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
                mac.verified = false;
                break :terminal try state.entropy_outcome(state.dispatch(&mac, &scan, &event));
            },
            .startup => terminal: {
                mac.startup_failure = .producer_revocation;
                break :terminal try state.entropy_outcome(state.dispatch(&mac, &scan, &event));
            },
            .irq, .foreground => terminal: {
                try std.testing.expectEqual(null, try state.entropy_outcome(state.dispatch(&mac, &scan, &event)));
                mac.service = .{ .bits = .{ .rx_abort = true }, .rx_reason = 31 };
                if (site == .irq) {
                    state.dispatch_interrupt(&mac);
                    break :terminal state.take_entropy_end();
                }
                break :terminal try state.entropy_outcome(state.dispatch(&mac, null, &event));
            },
            .owner => terminal: {
                const tx: Call = .{ .tx = .{
                    .len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 }),
                    .channel = 11,
                    .cca = false,
                    .max_backoffs = 0,
                    .retries = 0,
                } };
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
                try std.testing.expectError(error.Busy, state.entropy_outcome(state.dispatch(&mac, &scan, &event)));
                mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 31 };
                break :terminal try state.entropy_outcome(state.dispatch(&mac, &scan, &event));
            },
        };
        try std.testing.expectEqual(@as(?portable_entropy.End, .fault), terminal);
        try std.testing.expectEqual(Phase.D, state.phase);
        mac.verified = true;
        mac.startup_failure = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .enable = true }, &event));
        try std.testing.expect(state.dispatch(&mac, &.fault_pending, &event).fault.pending);
        try std.testing.expectEqual(null, state.take_entropy_end());
    }
}

test "round 5 entropy sees a driver STOP from association Sleep or shared park" {
    if (!entropy_enabled) return error.SkipZigTest;
    const scan: Call = .{ .scan = .{ .channel = 0, .duration = portable_entropy.duration_us, .entropy = true } };
    for ([_]bool{ false, true }) |parked_arm| {
        if (parked_arm and !parking_enabled) continue;
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 10 };
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &scan, &event));
        mac.final = .{ .bits = .{ .rx_abort = true }, .rx_reason = 25 };
        if (parking_enabled and parked_arm) {
            _ = try state.park(&mac, 10_000);
            try std.testing.expectEqual(@as(?portable_entropy.End, .stopped), state.take_entropy_end());
            try state.resume_park(&mac);
        } else {
            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.sleep, &event));
            try std.testing.expectEqual(@as(?portable_entropy.End, .stopped), state.take_entropy_end());
        }
        try std.testing.expect(!state.queue.backlog());
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &scan, &event));
    }
}

test "round 6 Busy after an admission STOP restores RX before returning" {
    if (!entropy_enabled) return error.SkipZigTest;
    const bytes = [_]u8{ 1, 8, 7, 0x34, 0x12, 1, 0 };
    for ([_]enum { entropy, scan, cca, tx }{ .entropy, .scan, .cca, .tx }) |operation| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        const rx_starts = mac.rx_starts;
        state.rx_dma[0] = bytes.len + Radio.fcs_len;
        @memcpy(state.rx_dma[1..][0..bytes.len], &bytes);
        mac.guard = .{ .bits = .{ .rx_end = true }, .quiescent = false };
        const call: Call = switch (operation) {
            .entropy => .{ .scan = .{ .channel = 0, .duration = portable_entropy.duration_us, .entropy = true } },
            .scan => .{ .scan = .{ .channel = 11, .duration = 100 } },
            .cca => .cca,
            .tx => .{ .tx = .{ .len = try state.stage_tx(&bytes), .channel = 11, .cca = true, .max_backoffs = 1, .retries = 0 } },
        };
        try std.testing.expectEqual(Reply{ .failure = error.Busy }, state.dispatch(&mac, &call, &event));
        try std.testing.expectEqual(1, mac.stop_count);
        try std.testing.expectEqual(rx_starts + 1, mac.rx_starts);
        try std.testing.expectEqual(Phase.R, state.phase);
        try std.testing.expect(mac.rx_live_since != null and state.data != null);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event.? == .rx);
    }
}

test "Busy after a handoff STOP becomes Aborted when the restored RX fails its start check" {
    const bytes = [_]u8{ 1, 8, 7, 0x34, 0x12, 1, 0 };
    const Refused = enum { receive, entropy, scan, cca, tx };
    inline for ([_]Refused{ .receive, .entropy, .scan, .cca, .tx }) |operation| {
        if (comptime operation == .entropy and !entropy_enabled) continue;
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
            .entropy => .{ .scan = .{ .channel = 0, .duration = portable_entropy.duration_us, .entropy = true } },
            .scan => .{ .scan = .{ .channel = 11, .duration = 100 } },
            .cca => .cca,
            .tx => .{ .tx = .{ .len = try state.stage_tx(&bytes), .channel = 11, .cca = true, .max_backoffs = 1, .retries = 0 } },
        };
        try std.testing.expectEqual(Reply{ .failure = error.Aborted }, state.dispatch(&mac, &call, &event));
        try std.testing.expectEqual(rx_starts + 1, mac.rx_starts);
        try std.testing.expect(state.dispatch_fault);
    }
}

test "round 6 CSL reflects command rather than pre-seal time" {
    if (!enhanced) return error.SkipZigTest;
    try check_csl_command(false, null, false);
    try check_csl_command(true, null, false);
}

test "round 6 CSL readback refuses a corrupted phase" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |secured| {
        try check_csl_command(secured, 0, false);
        try check_csl_command(secured, 2, false);
    }
    try check_csl_command(true, null, true);
}

fn check_csl_command(secured: bool, corrupt_field: ?usize, corrupt_mic: bool) !void {
    for ([_]bool{ false, true }) |chained| {
        const addressing = [_]u8{ if (secured) 0x69 else 0x61, 0xaa, 9, 0x34, 0x12, 1, 0, 2, 0 };
        const aux = [_]u8{ 0x09, 0, 0, 0, 0, 1 };
        const ies = [_]u8{ 4, 0x0d, 0, 0, 0, 0, 0x80, 0x3f, 7 };
        const clear = addressing ++ ies;
        const secure = addressing ++ aux ++ ies ++ [_]u8{ 0, 0, 0, 0 };
        const bytes: []const u8 = if (secured) &secure else &clear;
        const offset = addressing.len + (if (secured) @as(usize, aux.len) else 0) + 2;
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{
            .now = 100,
            .seal_delay = 1,
            .corrupt_csl = if (corrupt_field) |field| offset + field else null,
            .corrupt_mic = corrupt_mic,
        };
        var event: ?Radio.Event = null;
        try state.extension().security.keys.install(&step2_keys);
        state.extension().security.csl = .{ .period = 8, .peer = .{ .short = 1, .extended = @splat(0x11) } };
        state.extension().rebuild_peers();
        state.extension().security.sample_us = enhanced_mac.tx_csl_reference(is_h2, mac.now, chained) + 880;
        const len = try state.stage_tx(bytes);
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .tx = .{
            .len = len,
            .channel = 11,
            .cca = chained,
            .max_backoffs = 0,
            .retries = 0,
            .security = try keys.TxPlan.prepare(bytes, if (secured) .assign_counter else .none),
        } }, &event));
        const corrupt = corrupt_field != null or corrupt_mic;
        try std.testing.expectEqual(@as(usize, @intFromBool(!corrupt)), mac.tx_commands);
        if (!corrupt) {
            try std.testing.expectEqual(100 + enhanced_mac.tx_preparation_lead_us, mac.now);
            const phase = enhanced_mac.codec.ack.csl_phase(8, enhanced_mac.tx_csl_reference(is_h2, mac.now, chained), state.extension().security.sample_us).?;
            try std.testing.expectEqual(phase, std.mem.readInt(u16, state.tx_dma[offset + 1 ..][0..2], .little));
        } else {
            try std.testing.expectEqual(9, state.extension().security.keys.lookup(1).?.next);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expectEqual(.failed, event.?.tx_done.status);
        }
    }
}

test "timed CSL launch reports a radio fault when the clock stalls or moves back" {
    if (!enhanced) return error.SkipZigTest;
    const bytes = [_]u8{ 0x69, 0xaa, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 4, 0x0d, 0, 0, 0, 0, 0x80, 0x3f, 7, 0, 0, 0, 0 };
    for ([_]bool{ false, true }) |chained| {
        for ([_]@FieldType(TestMac, "launch_clock"){ .stalled, .skewed }) |clock_mode| {
            var state: State = .{ .installed = true, .phase = .I };
            var mac: TestMac = .{ .now = 100, .launch_clock = clock_mode };
            var event: ?Radio.Event = null;
            try state.extension().security.keys.install(&step2_keys);
            state.extension().security.csl = .{ .period = 8, .peer = .{ .short = 1, .extended = @splat(0x11) } };
            state.extension().rebuild_peers();
            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
            const rx_starts = mac.rx_starts;
            const len = try state.stage_tx(&bytes);
            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .tx = .{
                .len = len,
                .channel = 11,
                .cca = chained,
                .max_backoffs = 0,
                .retries = 0,
                .entropy = 8,
                .security = try keys.TxPlan.prepare(&bytes, .assign_counter),
            } }, &event));
            try std.testing.expectEqual(0, mac.tx_commands);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expectEqual(std.meta.Tag(Radio.Event).fault, std.meta.activeTag(event.?));
            try std.testing.expectEqual(.clock_stalled, event.?.fault.reason);
            try std.testing.expect(mac.clock_fault);
            try std.testing.expectEqual(.D, state.phase);
            try std.testing.expectEqual(rx_starts, mac.rx_starts);
            try std.testing.expect(!state.tx_dma_live and !state.quarantined);
            try std.testing.expectEqual(9, state.extension().security.keys.lookup(1).?.next);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expectEqual(.failed, event.?.tx_done.status);
        }
    }
}

test "round 6 a CSL overrun reseals once with the same reserved counter" {
    if (!enhanced) return error.SkipZigTest;
    const bytes = [_]u8{ 0x69, 0xaa, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 4, 0x0d, 0, 0, 0, 0, 0x80, 0x3f, 7, 0, 0, 0, 0 };
    const lead = enhanced_mac.tx_preparation_lead_us;
    const tolerance = enhanced_mac.tx_command_late_tolerance_us;
    for ([_]bool{ false, true }) |chained| {
        for ([_]bool{ false, true }) |overrun_twice| {
            var state: State = .{ .installed = true, .phase = .I };
            var mac: TestMac = .{
                .now = 100,
                .first_seal_delay = if (overrun_twice) 0 else lead + tolerance,
                .seal_delay = if (overrun_twice) lead + tolerance + 1 else 1,
            };
            var event: ?Radio.Event = null;
            try state.extension().security.keys.install(&step2_keys);
            state.extension().security.csl = .{ .period = 8, .peer = .{ .short = 1, .extended = @splat(0x11) } };
            state.extension().rebuild_peers();
            state.extension().security.sample_us = enhanced_mac.tx_csl_reference(is_h2, 100 + lead, chained) + 880;
            const len = try state.stage_tx(&bytes);
            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .tx = .{
                .len = len,
                .channel = 11,
                .cca = chained,
                .max_backoffs = 0,
                .retries = 0,
                .security = try keys.TxPlan.prepare(&bytes, .assign_counter),
            } }, &event));
            try std.testing.expectEqual(2, mac.seals);
            try std.testing.expectEqual(@as(usize, @intFromBool(!overrun_twice)), mac.tx_commands);
            if (overrun_twice) {
                try std.testing.expectEqual(9, state.extension().security.keys.lookup(1).?.next);
                _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                try std.testing.expectEqual(.failed, event.?.tx_done.status);
                try std.testing.expectEqual(null, event.?.tx_done.sent_header);
            } else {
                try std.testing.expectEqual(100 + 2 * lead + tolerance + 1, mac.now);
                try std.testing.expectEqual(10, state.extension().security.keys.lookup(1).?.next);
                try std.testing.expectEqual(9, state.tx_dma[11]);
                try std.testing.expectEqual(5, std.mem.readInt(u16, state.tx_dma[18..20], .little));
            }
        }
    }
}

test "a watchdog clock fault stops TX, CCA TX and ACK Notify in the same batch" {
    const direct: TxLaunch = .{ .chained = false, .channel = 11, .power = 0, .threshold = -75, .cca_mode = .energy, .ack_wait_us = 0 };
    var chained = direct;
    chained.chained = true;
    for ([_]Action{ .{ .tx_start = direct }, .{ .tx_start = chained }, .notify_enhanced_ack }) |launch| {
        var batch: ActionBatch = .{ .remaining = &.{
            .{ .timer_arm = .{ .timer = .terminal, .generation = 0, .delay = 100 } },
            launch,
        } };
        var clock_fault = false;
        var launches: usize = 0;
        while (batch.next(clock_fault, clock_fault)) |action| switch (action.*) {
            .timer_arm => clock_fault = true,
            .tx_start, .notify_enhanced_ack => launches += 1,
            else => unreachable,
        };
        try std.testing.expect(clock_fault);
        try std.testing.expectEqual(0, launches);
    }
}

test "a subsequent batch can retire and report an existing clock fault" {
    var batch: ActionBatch = .{ .remaining = &.{
        .{ .timer_stop = .continuation },
        .notify_enhanced_ack,
        .{ .timer_stop = .terminal },
        .{ .acquire = .restore },
        .isolate,
        .reset,
        .deliver_wake,
    } };
    // A clock failure during retirement still lets the executor isolate.
    try std.testing.expectEqual(.timer_stop, std.meta.activeTag(batch.next(false, false).?.*));
    try std.testing.expectEqual(.timer_stop, std.meta.activeTag(batch.next(true, false).?.*));
    try std.testing.expectEqual(.isolate, std.meta.activeTag(batch.next(true, false).?.*));
    try std.testing.expectEqual(.reset, std.meta.activeTag(batch.next(true, false).?.*));
    try std.testing.expectEqual(.deliver_wake, std.meta.activeTag(batch.next(true, false).?.*));
    try std.testing.expect(batch.next(true, false) == null);
}

test "a stalled public clock observed through now_us wakes idle fault service" {
    var mac: TestMac = .{ .stalled_snapshot = true };
    for (0..PublicClock.stall_reads) |_| _ = mac.clock();
    var state: State = .{ .installed = true, .phase = .I };
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply{ .time = 3 }, state.dispatch(&mac, &.now_us, &event));
    try std.testing.expect(mac.clock_wake);
    const fault = state.dispatch(&mac, &.fault_pending, &event).fault;
    try std.testing.expect(fault.pending);
    try std.testing.expectEqual(.clock_stalled, fault.reason.?);
    try std.testing.expectEqual(.D, state.phase);
}

test "updating the wake after a clock fault cannot touch a foreign pending bit" {
    const Wake = struct {
        pending: bool = true,
        writes: usize = 0,

        pub fn set_pending(self: *@This(), pending: bool) void {
            self.writes += 1;
            self.pending = pending;
        }
    };

    var wake: Wake = .{};
    write_owned_wake(&wake, false, true);
    write_owned_wake(&wake, false, false);
    try std.testing.expectEqual(0, wake.writes);
    try std.testing.expect(wake.pending);

    write_owned_wake(&wake, true, false);
    try std.testing.expect(!wake.pending);
    write_owned_wake(&wake, true, true);
    try std.testing.expect(wake.pending);
    try std.testing.expectEqual(2, wake.writes);
}

test "clock fault recovery accepts an advancing raw counter after restart" {
    const Clock = struct {
        public_clock: PublicClock = .{},
        clock_fault: bool = true,
        ticks: u52 = 16,
        stride: u52 = 16,

        pub fn read_clock_ticks(self: *@This()) error{Timeout}!u52 {
            defer self.ticks +%= self.stride;
            return self.ticks;
        }

        pub fn clock(self: *@This()) u64 {
            const ticks = self.read_clock_ticks() catch unreachable;
            return extend_public_clock(self, ticks);
        }

        pub fn latch_clock_fault(self: *@This()) void {
            self.clock_fault = true;
        }
    };

    var clock: Clock = .{};
    const old: u64 = 60_000_000;
    try std.testing.expectEqual(old, try clock.public_clock.sample(old * 16));
    clock.stride = 0;
    try std.testing.expect(!recover_public_clock(&clock));
    try std.testing.expect(clock.clock_fault);
    try std.testing.expectEqual(0, clock.public_clock.rebases);
    try std.testing.expectEqual(old, clock.public_clock.now_us);

    clock.stride = 16;
    try std.testing.expect(recover_public_clock(&clock));
    try std.testing.expect(!clock.clock_fault);
    try std.testing.expectEqual(old, clock.public_clock.now_us);
    try std.testing.expectEqual(old + 1, clock.clock());
    try std.testing.expectEqual(old + 2, clock.clock());
    try std.testing.expectEqual(1, clock.public_clock.rebases);

    // A wrap in the native counter is forward progress as well.
    clock.ticks = std.math.maxInt(u52) - 7;
    clock.clock_fault = true;
    try std.testing.expect(recover_public_clock(&clock));
    try std.testing.expectEqual(old + 2, clock.public_clock.now_us);
    try std.testing.expectEqual(old + 3, clock.clock());
    try std.testing.expectEqual(2, clock.public_clock.rebases);

    var first_clock: Clock = .{ .ticks = 1_000 * 16 };
    try std.testing.expect(recover_public_clock(&first_clock));
    try std.testing.expectEqual(1_001, first_clock.public_clock.now_us);
    try std.testing.expectEqual(1_002, first_clock.clock());
}

const GuardedClockTest = struct {
    // The guard hook returns the qualified baseline when one is available.
    const Check = union(enum) { inconclusive, settling, conclusive: u52 };

    public_clock: PublicClock = .{},
    clock_fault: bool = false,
    clock_unpublished: bool = false,
    ticks: u52,
    check: Check,
    advancing: bool = true,

    pub fn check_public_clock(self: *@This()) u64 {
        if (self.check != .conclusive) return 1 << 52;
        self.ticks = self.check.conclusive + @as(u52, if (self.advancing) 16 else 0);
        return self.check.conclusive;
    }

    pub fn read_clock_ticks(self: *@This()) error{Timeout}!u52 {
        defer if (self.advancing) {
            self.ticks +%= 16;
        };
        return self.ticks;
    }

    pub fn latch_clock_fault(self: *@This()) void {
        self.clock_fault = true;
        self.clock_unpublished = true;
    }

    fn clock(self: *@This()) !u64 {
        return extend_public_clock(self, try self.read_clock_ticks());
    }
};

fn expect_guarded_clock_baseline(comptime first: bool, check: std.meta.Tag(GuardedClockTest.Check)) !void {
    if (is_h2 or enhanced or !parking_enabled) return error.SkipZigTest;
    const old_us = 7_200_000_000;
    const lost_us = 3_600_000_000;
    const repaired_us = old_us + 100;
    var clock: GuardedClockTest = .{
        .ticks = (old_us - lost_us) * 16,
        .check = switch (check) {
            .inconclusive => .inconclusive,
            .settling => .settling,
            .conclusive => .{ .conclusive = repaired_us * 16 },
        },
    };
    if (!first) {
        try std.testing.expectEqual(@as(u64, old_us), try clock.public_clock.sample(old_us * 16));
        try std.testing.expectEqual(@as(u64, old_us), try clock.clock());
        try std.testing.expect(clock.clock_fault);
    }

    const accepted = if (first) blk: {
        _ = try clock.clock();
        break :blk !clock.clock_fault;
    } else acquire_allowed(&clock, true);
    const fault_after_attempt = clock.clock_fault;
    const baseline_after_attempt = clock.public_clock.last;
    const time_after_attempt = clock.public_clock.now_us;

    // Model the eventual successful hardware repair even when the driver
    // has already accepted a baseline from an unqualified raw read.
    if (check != .conclusive) {
        clock.ticks = repaired_us * 16;
        clock.check = .{ .conclusive = repaired_us * 16 };
        try std.testing.expect(acquire_allowed(&clock, true));
    }
    clock.ticks = (repaired_us + 1) * 16;
    const next_us = try clock.clock();

    if (check == .conclusive) {
        try std.testing.expect(accepted);
        try std.testing.expectEqual(@as(?Cutoff, @fromBackingInt(@as(u52, repaired_us * 16))), baseline_after_attempt);
        try std.testing.expectEqual(@as(u64, if (first) repaired_us else old_us), time_after_attempt);
    } else {
        try std.testing.expectEqual(false, accepted);
        try std.testing.expect(fault_after_attempt);
        const previous: ?Cutoff = if (first) null else @fromBackingInt(@as(u52, old_us * 16));
        try std.testing.expectEqual(previous, baseline_after_attempt);
        try std.testing.expectEqual(@as(u64, if (first) 0 else old_us), time_after_attempt);
    }
    try std.testing.expectEqual(@as(u64, if (first) repaired_us + 1 else old_us + 1), next_us);
    try std.testing.expect(!clock.clock_fault);
}

test "recovery_defers_rebase_after_inconclusive_check (recovery, inconclusive)" {
    try expect_guarded_clock_baseline(false, .inconclusive);
}

test "recovery_defers_rebase_after_inconclusive_check (recovery, settling)" {
    try expect_guarded_clock_baseline(false, .settling);
}

test "recovery_defers_rebase_after_inconclusive_check (recovery, conclusive)" {
    try expect_guarded_clock_baseline(false, .conclusive);
}

test "recovery_defers_rebase_after_inconclusive_check (first baseline, inconclusive)" {
    try expect_guarded_clock_baseline(true, .inconclusive);
}

test "recovery_defers_rebase_after_inconclusive_check (first baseline, settling)" {
    try expect_guarded_clock_baseline(true, .settling);
}

test "recovery_defers_rebase_after_inconclusive_check (first baseline, conclusive)" {
    try expect_guarded_clock_baseline(true, .conclusive);
}

test "a conclusive baseline still needs an advancing unit 0" {
    if (is_h2 or enhanced or !parking_enabled) return error.SkipZigTest;
    var clock: GuardedClockTest = .{ .ticks = 0, .check = .{ .conclusive = 1600 }, .advancing = false };
    try std.testing.expect(!acquire_allowed(&clock, true));
    try std.testing.expect(clock.clock_fault);
    try std.testing.expectEqual(null, clock.public_clock.last);

    clock.advancing = true;
    try std.testing.expect(acquire_allowed(&clock, true));
    try std.testing.expectEqual(100, clock.public_clock.now_us);
}

test "teardown publishes clock faults from after the final snapshot through isolation" {
    for ([_]@FieldType(TestMac, "clock_injection"){ .after_final, .clear_stale, .isolate }) |site| {
        if (!parking_enabled and site == .after_final) continue;
        for ([_]Call{ .disable, .deinit, .sleep }) |call| {
            if (call == .sleep and site == .isolate) continue;
            var state: State = .{ .installed = true, .phase = .I };
            var mac: TestMac = .{};
            var event: ?Radio.Event = null;
            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
            mac.clock_injection = site;
            try std.testing.expectEqual(
                Reply{ .failure = if (call == .sleep) error.Aborted else error.HardwareFault },
                state.dispatch(&mac, &call, &event),
            );
            try std.testing.expect(mac.final_reads != 0);
            try std.testing.expectEqual(.D, state.phase);
            try std.testing.expect(state.installed);
            try std.testing.expectEqual(.clock_stalled, state.dispatch(&mac, &.fault_pending, &event).fault.reason.?);
            try std.testing.expect(!mac.clock_unpublished);
        }
    }
}

test "foreground now_us publishes stalled snapshots before returning in D or I" {
    for ([_]Phase{ .D, .I }) |phase| {
        var state: State = .{ .installed = true, .phase = phase };
        var mac: TestMac = .{ .stalled_snapshot = true };
        var event: ?Radio.Event = null;
        for (0..PublicClock.stall_reads) |_| _ = mac.clock();
        try std.testing.expectEqual(Reply{ .time = 3 }, state.dispatch(&mac, &.now_us, &event));
        const fault = state.dispatch(&mac, &.fault_pending, &event).fault;
        try std.testing.expectEqual(@as(?Radio.FaultReason, .clock_stalled), fault.reason);
        try std.testing.expectEqual(1, fault.count);
        try std.testing.expectEqual(.D, state.phase);
        try std.testing.expect(!mac.clock_unpublished);
    }
}

test "an action batch publishes newly latched clock faults without a second clock read" {
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .clock_injection = .timer_arm };
    var out: Actions = .{};
    state.timer_arm(&out, .terminal, .stop, 100);
    state.flush(&mac, &out);
    try std.testing.expectEqual(@as(?Radio.FaultReason, .clock_stalled), state.queue.fault.reason);
    try std.testing.expectEqual(.D, state.phase);
}

test "a clock fault published while a due CSMA slot is consumed ends the TX unlaunched" {
    var state: State = .{ .installed = true, .phase = .I };
    state.generations[0].idle = false;
    var mac: TestMac = .{ .clock_injection = .timer_arm };
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = true, .max_backoffs = 4, .retries = 0, .entropy = 34 } };
    // The backoff's TIMER0 arm latches the fault, and the slot is already due.
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
    try std.testing.expectEqual(Phase.D, state.phase);
    try std.testing.expect(state.tx == null);
    try std.testing.expectEqual(0, mac.tx_commands);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.FaultReason.clock_stalled, event.?.fault.reason);
    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
    try std.testing.expectEqual(Radio.TxStatus.failed, event.?.tx_done.status);
}

test "a clock fault published while servicing a due CSMA slot ends the TX unlaunched" {
    var state: State = .{ .installed = true, .phase = .I };
    state.generations[0].idle = false;
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = true, .max_backoffs = 4, .retries = 0 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
    try std.testing.expectEqual(Phase.B, state.phase);
    const slot = state.timers[@backingInt(Timer.continuation)];
    try std.testing.expectEqual(Role.slot, slot.role.?);
    // Settlement's TIMER0 stop latches the fault before the slot launches.
    mac.clock_injection = .timer_stop;
    mac.now = slot.target;
    mac.service = .{};
    state.dispatch_interrupt(&mac);
    try std.testing.expectEqual(Phase.D, state.phase);
    try std.testing.expect(state.tx == null);
    try std.testing.expectEqual(0, mac.tx_commands);
    try std.testing.expectEqual(.clock_stalled, state.dispatch(&mac, &.fault_pending, &event).fault.reason.?);
}

test "a clock fault at the slot check before listening ends the TX unlaunched" {
    // The arm is retired and listening would restart. The clock fails in the
    // flush, at the check, at the launch's own read or at its TIMER0 stop.
    // Only a due slot gets past the check.
    const Site = enum { none, flush, check, launch, timer_stop };
    const Case = struct { site: Site, delay: u32 = 0 };
    for ([_]Case{
        .{ .site = .none },
        .{ .site = .flush },
        .{ .site = .check },
        .{ .site = .launch },
        .{ .site = .timer_stop },
        .{ .site = .none, .delay = 5_000 },
        .{ .site = .flush, .delay = 5_000 },
        .{ .site = .check, .delay = 5_000 },
    }) |case| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].idle = false;
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
        const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = true, .max_backoffs = 4, .retries = 0 } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
        try std.testing.expectEqual(Role.slot, state.timers[@backingInt(Timer.continuation)].role.?);
        var out: Actions = .{};
        try std.testing.expectEqual(.retired, state.handoff(&mac, &out, .quiet));
        try std.testing.expect(!mac.clock_fault);
        // The flush fault meets a slot whose compare is still to be armed.
        state.timer_arm(&out, .continuation, .slot, case.delay);
        if (case.site != .flush) state.flush(&mac, &out);
        switch (case.site) {
            .none => mac.clock_reads_left = 100,
            .flush => mac.clock_injection = .timer_arm,
            .check => mac.clock_reads_left = 0,
            .launch => mac.clock_reads_left = 1,
            .timer_stop => mac.clock_injection = .timer_stop,
        }
        const starts = mac.rx_starts;
        state.resume_listening(&mac, &out);
        const reads_left = mac.clock_reads_left;
        state.flush(&mac, &out);
        if (case.site == .none) {
            const due = case.delay == 0;
            // The check's read and the launch's, so each fault above meets its own.
            if (due) try std.testing.expectEqual(98, reads_left.?);
            try std.testing.expectEqual(if (due) Phase.C else .B, state.phase);
            try std.testing.expectEqual(@intFromBool(due), mac.tx_commands);
            try std.testing.expectEqual(starts + @intFromBool(!due), mac.rx_starts);
            continue;
        }
        try std.testing.expectEqual(Phase.D, state.phase);
        try std.testing.expect(state.tx == null);
        try std.testing.expectEqual(0, mac.tx_commands);
        try std.testing.expectEqual(starts, mac.rx_starts);
        try std.testing.expectEqual(.clock_stalled, state.dispatch(&mac, &.fault_pending, &event).fault.reason.?);
    }
}

test "a clock fault published at admission aborts the call and returns its credits" {
    for (0..3) |kind| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].idle = false;
        var mac: TestMac = .{ .clock_injection = .reserve_operation };
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
        const call: Call = switch (kind) {
            0 => .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } },
            1 => .{ .scan = .{ .channel = 11, .duration = 128 } },
            else => .cca,
        };
        try std.testing.expectEqual(Reply{ .failure = error.Aborted }, state.dispatch(&mac, &call, &event));
        try std.testing.expectEqual(Phase.D, state.phase);
        try std.testing.expect(state.tx == null and state.measurement == null);
        try std.testing.expectEqual(0, mac.tx_commands);
        for (state.queue.credits) |credit| try std.testing.expect(credit == null);
        try std.testing.expectEqual(.clock_stalled, state.dispatch(&mac, &.fault_pending, &event).fault.reason.?);
    }
}

test "a final snapshot read before a clock fault still settles its earned TX" {
    if (!parking_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |done| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].idle = false;
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
        const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
        // The final snapshot shows the frame's SFD, and its TX_DONE when
        // `done`, but the clock read after it fails.
        mac.final = .{ .bits = .{ .tx_sfd = true, .tx_end = done } };
        mac.clock_injection = .after_final;
        try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.disable, &event));
        try std.testing.expectEqual(1, mac.final_reads);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(Radio.FaultReason.clock_stalled, event.?.fault.reason);
        try std.testing.expectEqual(1, event.?.fault.count);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(@as(?u64, null), event.?.tx_started.timestamp_us);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(if (done) Radio.TxStatus.sent else .failed, event.?.tx_done.status);
        try std.testing.expectEqual(@as(?u64, null), event.?.tx_done.timestamp_us);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event == null);
    }
}

test "a handoff clock fault before STOP still settles the TX the radio latched" {
    // Fail each clock read Disable takes before its STOP.
    for (0..2) |reads| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].idle = false;
        var mac: TestMac = .{};
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
        const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
        const stops = mac.stop_count;
        mac.latched_with_fault = .{ .bits = .{ .tx_sfd = true, .tx_end = true } };
        mac.clock_reads_left = @intCast(reads);
        try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.disable, &event));
        try std.testing.expect(mac.clock_fault and !mac.clock_unpublished);
        try std.testing.expectEqual(0, mac.final_reads);
        try std.testing.expectEqual(stops, mac.stop_count);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(Radio.FaultReason.clock_stalled, event.?.fault.reason);
        try std.testing.expectEqual(1, event.?.fault.count);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(@as(?u64, null), event.?.tx_started.timestamp_us);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(Radio.TxStatus.sent, event.?.tx_done.status);
        try std.testing.expectEqual(@as(?u64, null), event.?.tx_done.timestamp_us);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event == null);
    }
}

test "a clock fault published while a producer is live first settles what the radio latched" {
    // Where the fault is published: the handoff's final snapshot after a
    // STOP batch whose TIMER1 arm latched it, an action flush after a
    // foreground clock read, and the foreground observation path.
    const Site = enum { stop_batch, now_us, observation };
    const Case = enum { tx_sent, peer_ack, rx_frame, energy };
    for ([_]Site{ .stop_batch, .now_us, .observation }) |site| {
        for ([_]Case{ .tx_sent, .peer_ack, .rx_frame, .energy }) |case| {
            var state: State = .{ .installed = true, .phase = .I };
            state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
            var mac: TestMac = .{ .now = 100 };
            var event: ?Radio.Event = null;
            errdefer std.debug.print("site {t}, case {t}\n", .{ site, case });
            switch (case) {
                .tx_sent, .peer_ack => {
                    state.generations[0].idle = false;
                    const frame: []const u8 = if (case == .peer_ack) &.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 } else &.{ 1, 8, 7, 0x34, 0x12, 1, 0 };
                    const len = try state.stage_tx(frame);
                    const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
                    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
                    if (case == .peer_ack) {
                        mac.service = .{ .bits = .{ .tx_sfd = true, .tx_end = true } };
                        state.dispatch_interrupt(&mac);
                        try std.testing.expectEqual(Phase.W, state.phase);
                        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                        try std.testing.expect(event != null and event.? == .tx_started);
                        state.queue.bytes(state.tx.?.peer_slot.?)[0..6].* = .{ 5, 0x02, 0, 7, 0, 0 };
                        mac.latched_with_fault = .{ .bits = .{ .peer_ack = true }, .peer_active = false };
                    } else {
                        mac.latched_with_fault = .{ .bits = .{ .tx_sfd = true, .tx_end = true } };
                    }
                },
                .rx_frame => {
                    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
                    state.rx_dma[0..12].* = .{ 11, 0x41, 0x88, 4, 0x34, 0x12, 1, 0, 2, 0, 0, 0 };
                    mac.latched_with_fault = .{ .bits = .{ .rx_sfd = true, .rx_end = true } };
                },
                .energy => {
                    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 200 } }, &event));
                    mac.latched_with_fault = .{ .bits = .{ .ed_end = true }, .peak = -47 };
                },
            }
            const commands = mac.tx_commands;
            const starts = mac.rx_starts;
            mac.now += 50;
            switch (site) {
                .stop_batch => {
                    // The STOP it still issues leaves the latches to its final snapshot.
                    mac.final = mac.latched_with_fault.?;
                    mac.clock_injection = .timer_arm;
                    try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.disable, &event));
                    try std.testing.expectEqual(1, mac.final_reads);
                },
                .now_us => {
                    mac.clock_reads_left = 0;
                    try std.testing.expectEqual(Reply{ .time = mac.now }, state.dispatch(&mac, &.now_us, &event));
                },
                .observation => {
                    mac.latch_clock_fault();
                    state.finish_clock_observation(&mac);
                },
            }
            try std.testing.expectEqual(Phase.D, state.phase);
            try std.testing.expect(mac.clock_fault and !mac.clock_unpublished);
            try std.testing.expectEqual(commands, mac.tx_commands);
            try std.testing.expectEqual(starts, mac.rx_starts);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expect(event != null and event.? == .fault);
            try std.testing.expectEqual(Radio.FaultReason.clock_stalled, event.?.fault.reason);
            try std.testing.expectEqual(1, event.?.fault.count);
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            switch (case) {
                .tx_sent => {
                    try std.testing.expect(event != null and event.? == .tx_started);
                    try std.testing.expectEqual(@as(?u64, null), event.?.tx_started.timestamp_us);
                    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                    try std.testing.expect(event != null and event.? == .tx_done);
                    try std.testing.expectEqual(Radio.TxStatus.sent, event.?.tx_done.status);
                    try std.testing.expectEqual(@as(?u64, null), event.?.tx_done.timestamp_us);
                },
                .peer_ack => {
                    try std.testing.expect(event != null and event.? == .tx_done);
                    try std.testing.expectEqual(Radio.TxStatus.acked, event.?.tx_done.status);
                    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0, 7 }, event.?.tx_done.ack.?.bytes);
                    try std.testing.expectEqual(@as(?u64, null), event.?.tx_done.ack.?.timestamp_us);
                },
                .rx_frame => {
                    try std.testing.expect(event != null and event.? == .rx);
                    try std.testing.expectEqual(@as(usize, 9), event.?.rx.bytes.len);
                    try std.testing.expectEqual(@as(?u64, null), event.?.rx.timestamp_us);
                    try std.testing.expect(!event.?.rx.ack_sent);
                },
                .energy => {
                    try std.testing.expect(event != null and event.? == .energy_scan_done);
                    try std.testing.expectEqual(@as(i8, -47), event.?.energy_scan_done);
                },
            }
            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
            try std.testing.expect(event == null);
        }
    }
}

test "an abort the handoff's STOP latched is no revocation when that STOP is unverified or its batch faults the clock" {
    // The batch still issues STOP after its TIMER1 arm or the peer STOP's
    // clock sample latches the fault, so the latches can hold the abort
    // that STOP caused. A STOP wait that misses its deadline (trigger
    // none, unverified) leaves the same evidence. That abort is not a
    // revocation: the fault is the clock's, or the unverified STOP's
    // radio_timeout, counted once, and it ends the work the evidence did not.
    const Case = enum { tx, peer, measurement, peer_watchdog, peer_watchdog_ack, rx_ack_stop, rx_enhanced_ack_stop };
    const Trigger = @FieldType(TestMac, "clock_injection");
    for ([_]bool{ true, false }) |verified| {
        for ([_]Call{ .disable, .sleep }) |call| {
            for (std.enums.values(Case)) |case| {
                for ([_]Trigger{ .none, .timer_arm, .stop_sample }) |trigger| {
                    const watchdog = case == .peer_watchdog or case == .peer_watchdog_ack;
                    const clock = trigger != .none;
                    // Only the peer STOP samples its issue time.
                    if (trigger == .stop_sample and case != .peer and !watchdog) continue;
                    // A verified STOP with a working clock faults nothing.
                    if (!clock and verified) continue;
                    // The watchdog closes from its own interrupt, not a call.
                    if (watchdog and call != .disable) continue;
                    var state: State = .{ .installed = true, .phase = .I };
                    state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
                    var mac: TestMac = .{ .now = 100, .verified = verified };
                    var event: ?Radio.Event = null;
                    errdefer std.debug.print("verified {}, call {t}, case {t}, trigger {t}\n", .{ verified, call, case, trigger });
                    const latched: Evidence = switch (case) {
                        .tx => blk: {
                            state.generations[0].idle = false;
                            const len = try state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
                            const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
                            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
                            try std.testing.expectEqual(Phase.T, state.phase);
                            break :blk .{ .bits = .{ .tx_sfd = true, .tx_abort = true }, .tx_reason = abort.tx_stop };
                        },
                        .peer, .peer_watchdog, .peer_watchdog_ack => blk: {
                            state.generations[0].idle = false;
                            const len = try state.stage_tx(&.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 });
                            const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
                            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
                            mac.service = .{ .bits = .{ .tx_sfd = true, .tx_end = true } };
                            state.dispatch_interrupt(&mac);
                            try std.testing.expectEqual(Phase.W, state.phase);
                            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                            try std.testing.expect(event != null and event.? == .tx_started);
                            // RX_ACK_STOP, which only a STOP explains.
                            if (case == .peer) break :blk .{ .bits = .{ .tx_abort = true }, .tx_reason = 1 };
                            // The watchdog's STOP retires the sequencer with TX_STOP.
                            state.queue.bytes(state.tx.?.peer_slot.?)[0..6].* = .{ 5, 0x02, 0, 7, 0, 0 };
                            break :blk .{ .bits = .{ .tx_abort = true, .peer_ack = case == .peer_watchdog_ack }, .tx_reason = abort.tx_stop };
                        },
                        .measurement => blk: {
                            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 200 } }, &event));
                            try std.testing.expectEqual(Phase.M, state.phase);
                            break :blk .{ .bits = .{ .rx_abort = true }, .rx_reason = 25 };
                        },
                        .rx_ack_stop, .rx_enhanced_ack_stop => blk: {
                            try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
                            // A frame that asks for an ACK ends before STOP,
                            // and STOP aborts the MAC's ACK, or for a
                            // version 2 frame its wait for Notify.
                            const version: u8 = if (case == .rx_enhanced_ack_stop) 0xa8 else 0x88;
                            state.rx_dma[0..12].* = .{ 11, 0x61, version, 4, 0x34, 0x12, 1, 0, 2, 0, 0, 0 };
                            break :blk .{ .bits = .{ .rx_end = true, .rx_abort = true }, .rx_reason = abort.tx_ack_stop };
                        },
                    };
                    mac.latched_with_fault = latched;
                    mac.final = latched;
                    const commands = mac.tx_commands;
                    const starts = mac.rx_starts;
                    mac.clock_injection = trigger;
                    if (watchdog) {
                        mac.now = state.timers[@backingInt(Timer.terminal)].target;
                        mac.service = .{ .software_peer_timeout = true };
                        state.dispatch_interrupt(&mac);
                    } else {
                        mac.now += 50;
                        const expected: Reply = .{ .failure = if (call == .sleep) error.Aborted else error.HardwareFault };
                        try std.testing.expectEqual(expected, state.dispatch(&mac, &call, &event));
                    }
                    try std.testing.expectEqual(1, mac.stop_count);
                    try std.testing.expectEqual(1, mac.final_reads);
                    try std.testing.expectEqual(Phase.D, state.phase);
                    try std.testing.expectEqual(clock, mac.clock_fault);
                    try std.testing.expect(!mac.clock_unpublished);
                    try std.testing.expectEqual(commands, mac.tx_commands);
                    try std.testing.expectEqual(starts, mac.rx_starts);
                    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                    try std.testing.expect(event != null and event.? == .fault);
                    try std.testing.expectEqual(if (clock) Radio.FaultReason.clock_stalled else .radio_timeout, event.?.fault.reason);
                    try std.testing.expectEqual(1, event.?.fault.count);
                    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                    switch (case) {
                        .tx => {
                            try std.testing.expect(event != null and event.? == .tx_started);
                            try std.testing.expectEqual(@as(?u64, null), event.?.tx_started.timestamp_us);
                            _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                            try std.testing.expect(event != null and event.? == .tx_done);
                            try std.testing.expectEqual(Radio.TxStatus.failed, event.?.tx_done.status);
                        },
                        .peer, .peer_watchdog => {
                            // With a working clock the ACK wait ends as no-ACK, as after a verified STOP.
                            try std.testing.expect(event != null and event.? == .tx_done);
                            try std.testing.expectEqual(if (clock) Radio.TxStatus.failed else .no_ack, event.?.tx_done.status);
                        },
                        .peer_watchdog_ack => {
                            try std.testing.expect(event != null and event.? == .tx_done);
                            try std.testing.expectEqual(Radio.TxStatus.acked, event.?.tx_done.status);
                            try std.testing.expectEqualSlices(u8, &.{ 0x02, 0, 7 }, event.?.tx_done.ack.?.bytes);
                        },
                        .measurement => {
                            try std.testing.expect(event != null and event.? == .energy_scan_failed);
                            try std.testing.expectEqual(error.Aborted, event.?.energy_scan_failed);
                        },
                        .rx_ack_stop, .rx_enhanced_ack_stop => {
                            try std.testing.expect(event != null and event.? == .rx);
                            try std.testing.expectEqual(@as(usize, 9), event.?.rx.bytes.len);
                            try std.testing.expectEqual(@as(?u64, null), event.?.rx.timestamp_us);
                            try std.testing.expect(!event.?.rx.ack_sent);
                            try std.testing.expect(!event.?.rx.acked_with_frame_pending);
                        },
                    }
                    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                    try std.testing.expect(event == null);
                }
            }
        }
    }
}

test "a snapshot whose clock read fails still settles the evidence it latched" {
    const Case = enum { tx_sent, tx_started, peer_ack, rx_frame, energy };
    for ([_]Case{ .tx_sent, .tx_started, .peer_ack, .rx_frame, .energy }) |case| {
        var state: State = .{ .installed = true, .phase = .I };
        state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        switch (case) {
            .tx_sent, .tx_started, .peer_ack => {
                const frame: []const u8 = if (case == .peer_ack) &.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 } else &.{ 1, 8, 7, 0x34, 0x12, 1, 0 };
                const len = try state.stage_tx(frame);
                const tx: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } };
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
                if (case == .peer_ack) {
                    mac.service = .{ .bits = .{ .tx_sfd = true, .tx_end = true } };
                    state.dispatch_interrupt(&mac);
                    try std.testing.expectEqual(Phase.W, state.phase);
                    _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                    try std.testing.expect(event.? == .tx_started);
                    state.queue.bytes(state.tx.?.peer_slot.?)[0..6].* = .{ 5, 0x02, 0, 7, 0, 0 };
                    mac.service = .{ .bits = .{ .peer_ack = true }, .peer_active = false };
                } else {
                    mac.service = .{ .bits = .{ .tx_sfd = true, .tx_end = case == .tx_sent } };
                }
            },
            .rx_frame => {
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
                state.rx_dma[0..12].* = .{ 11, 0x41, 0x88, 4, 0x34, 0x12, 1, 0, 2, 0, 0, 0 };
                mac.service = .{ .bits = .{ .rx_sfd = true, .rx_end = true } };
            },
            .energy => {
                try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 200 } }, &event));
                mac.service = .{ .bits = .{ .ed_end = true }, .peak = -47 };
            },
        }
        const commands = mac.tx_commands;
        const starts = mac.rx_starts;
        mac.now += 50;
        mac.clock_injection = .snapshot;
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(Phase.D, state.phase);
        try std.testing.expect(!mac.clock_unpublished);
        try std.testing.expectEqual(commands, mac.tx_commands);
        try std.testing.expectEqual(starts, mac.rx_starts);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expectEqual(Radio.FaultReason.clock_stalled, event.?.fault.reason);
        try std.testing.expectEqual(1, event.?.fault.count);
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        switch (case) {
            .tx_sent, .tx_started => {
                try std.testing.expectEqual(@as(?u64, null), event.?.tx_started.timestamp_us);
                _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
                try std.testing.expectEqual(if (case == .tx_sent) Radio.TxStatus.sent else .failed, event.?.tx_done.status);
                try std.testing.expectEqual(@as(?u64, null), event.?.tx_done.timestamp_us);
            },
            .peer_ack => {
                try std.testing.expectEqual(Radio.TxStatus.acked, event.?.tx_done.status);
                try std.testing.expectEqualSlices(u8, &.{ 0x02, 0, 7 }, event.?.tx_done.ack.?.bytes);
                try std.testing.expectEqual(@as(?u64, null), event.?.tx_done.ack.?.timestamp_us);
            },
            .rx_frame => {
                try std.testing.expectEqual(@as(usize, 9), event.?.rx.bytes.len);
                try std.testing.expectEqual(@as(?u64, null), event.?.rx.timestamp_us);
                try std.testing.expect(!event.?.rx.ack_sent);
            },
            .energy => try std.testing.expectEqual(@as(i8, -47), event.?.energy_scan_done),
        }
        _ = state.dispatch(&mac, &.{ .poll = .drain }, &event);
        try std.testing.expect(event == null);
    }
}

test "Enable reports HardwareFault for a clock fault published after its call" {
    if (!parking_enabled) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{};
    var event: ?Radio.Event = null;
    try hold_listener(&state, &mac, false);
    const compare = try hold_break(&state, &mac);
    // The hold compare latched before Enable, so its RX restart runs after
    // the call, and the restart's stale clear latches the fault.
    mac.now = compare.target;
    mac.service = .{ .bits = .{ .watchdog = true }, .timer1 = compare.generation };
    mac.clock_injection = .clear_stale;
    try std.testing.expectEqual(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.{ .enable = true }, &event));
    try std.testing.expectEqual(Phase.D, state.phase);
    try std.testing.expectEqual(.clock_stalled, state.dispatch(&mac, &.fault_pending, &event).fault.reason.?);
}

test "an unpublished clock fault holds isolate and reset until publication adds them" {
    const actions = [_]Action{ .isolate, .reset, .{ .clear = .{ .wake = true } }, .deliver_wake };
    var unpublished: ActionBatch = .{ .remaining = &actions };
    try std.testing.expectEqual(.clear, std.meta.activeTag(unpublished.next(true, true).?.*));
    try std.testing.expectEqual(.deliver_wake, std.meta.activeTag(unpublished.next(true, true).?.*));
    try std.testing.expect(unpublished.next(true, true) == null);
    var published: ActionBatch = .{ .remaining = &actions };
    for (actions) |action| {
        try std.testing.expectEqual(std.meta.activeTag(action), std.meta.activeTag(published.next(true, false).?.*));
    }
    try std.testing.expect(published.next(true, false) == null);
}

test "clearing the wake latch keeps the wake of an unpublished clock fault" {
    var mac: TestMac = .{};
    try std.testing.expect(clear_drops_wake(&mac, .{ .wake = true }));
    try std.testing.expect(!clear_drops_wake(&mac, .{ .deadline = true }));
    mac.latch_clock_fault();
    try std.testing.expect(!clear_drops_wake(&mac, .{ .wake = true }));
    mac.clock_unpublished = false;
    try std.testing.expect(clear_drops_wake(&mac, .{ .wake = true }));
}

test "only an Enable whose clock advances acquires after a clock fault" {
    const Clock = struct {
        public_clock: PublicClock = .{},
        clock_fault: bool = false,
        clock_unpublished: bool = false,
        ticks: u52 = 16,
        stride: u52 = 16,

        pub fn read_clock_ticks(self: *@This()) error{Timeout}!u52 {
            defer self.ticks +%= self.stride;
            return self.ticks;
        }
    };
    var healthy: Clock = .{};
    try std.testing.expect(acquire_allowed(&healthy, false));
    try std.testing.expect(acquire_allowed(&healthy, true));
    // A restore never recovers the clock, and leaves the fault published.
    var restore: Clock = .{ .clock_fault = true };
    try std.testing.expect(!acquire_allowed(&restore, false));
    try std.testing.expect(restore.clock_fault and !restore.clock_unpublished);
    // A failed recovery is published again.
    var stalled: Clock = .{ .clock_fault = true, .stride = 0 };
    try std.testing.expect(!acquire_allowed(&stalled, true));
    try std.testing.expect(stalled.clock_fault and stalled.clock_unpublished);
    var advancing: Clock = .{ .clock_fault = true };
    try std.testing.expect(acquire_allowed(&advancing, true));
    try std.testing.expect(!advancing.clock_fault and !advancing.clock_unpublished);
}

test "a pair reset reports its own clock failure apart from an earlier clock fault" {
    {
        var state: State = .{ .installed = true, .phase = .D };
        var mac: TestMac = .{};
        mac.latch_clock_fault();
        try std.testing.expectEqual(PairReset.clock_stalled, state.finish_pair_reset(&mac));
        try std.testing.expect(!mac.clock_unpublished);
        try std.testing.expectEqual(Radio.FaultReason.clock_stalled, state.queue.fault.reason.?);
    }
    // An earlier, published clock fault leaves a failed readback a readback failure.
    for ([_]bool{ false, true }) |quarantined| {
        var state: State = .{ .installed = true, .phase = .D, .quarantined = quarantined };
        var mac: TestMac = .{ .clock_fault = true };
        try std.testing.expectEqual(if (quarantined) PairReset.unverified else .verified, state.finish_pair_reset(&mac));
        try std.testing.expect(!state.queue.fault.pending);
    }
}

test "K latches a failed hook clock and probes an exhausted poll budget" {
    const Source = struct {
        public_clock: PublicClock = .{},
        clock_fault: bool = false,
        ticks: u52 = 16,
        stride: u52,

        pub fn clock(self: *@This()) u64 {
            defer self.ticks += self.stride;
            return extend_public_clock(self, self.ticks);
        }

        pub fn latch_clock_fault(self: *@This()) void {
            self.clock_fault = true;
        }
    };
    const Status = enum { ready, clock_fault, poll_budget };
    const recovery = @import("portable_coex_recovery.zig");
    for ([_]Status{ .ready, .clock_fault, .poll_budget }) |status| {
        var stopped: Source = .{ .stride = 0 };
        recovery.settle_hook_clock(&stopped, status);
        try std.testing.expectEqual(status != .ready, stopped.clock_fault);
    }
    var advancing: Source = .{ .stride = 1 };
    recovery.settle_hook_clock(&advancing, Status.poll_budget);
    try std.testing.expect(!advancing.clock_fault);
}

test "K overrun probe distinguishes advancing raw ticks from a stopped public clock" {
    const Source = struct {
        public_clock: PublicClock = .{},
        clock_fault: bool = false,
        ticks: u52 = 16,
        stride: u52,

        pub fn clock(self: *@This()) u64 {
            defer self.ticks += self.stride;
            return extend_public_clock(self, self.ticks);
        }

        pub fn latch_clock_fault(self: *@This()) void {
            self.clock_fault = true;
        }
    };
    for ([_]u52{ 1, 0 }) |stride| {
        var source: Source = .{ .stride = stride };
        @import("portable_coex_recovery.zig").probe_overrun_clock(&source);
        try std.testing.expectEqual(stride == 0, source.clock_fault);
        if (stride != 0) try std.testing.expectEqual(18, source.ticks);
    }
}

// Step 3: timed TX and receive windows (esp-openthread.md proposals 6-8,
// tables 3, 4 and 7).

const timed_frame = [_]u8{ 1, 8, 7, 0x34, 0x12, 1, 0 };
const timed_secured_frame = [_]u8{ 0x49, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 7, 0, 0, 0, 0 };
const timed_direct_offset = enhanced_mac.timed_launch_offset_us(is_h2, false);
const timed_lead = enhanced_mac.timed_stage_lead_us;
const timed_margin = enhanced_mac.timed_launch_margin_us;
const timed_skew_ticks = enhanced_mac.timed_launch_skew_us * launch_costs.ticks_per_us;

/// An enabled radio of an image that `Radio.init` found qualified.
fn qualified_state() State {
    var state: State = .{ .installed = true, .phase = .I };
    if (enhanced) state.extension().timed.offered = true;
    return state;
}

fn timed_tx(state: *State, mac: *TestMac, at: u64, cca: bool) !Reply {
    var event: ?Radio.Event = null;
    // Staging is the caller's step of `transmit`: it refuses while Q holds the frame.
    const len = state.stage_tx(&timed_frame) catch |err| return .{ .failure = err };
    return state.dispatch(mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = cca, .max_backoffs = 0, .retries = 0, .timed = at } }, &event);
}

fn timed_secured_tx(state: *State, mac: *TestMac, at: u64) !Reply {
    var event: ?Radio.Event = null;
    var request = timed_secured_frame;
    const len = try state.stage_tx(&request);
    const plan = try keys.TxPlan.prepare(&request, .assign_counter);
    return state.dispatch(mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0, .timed = at, .security = plan } }, &event);
}

/// The TX result the next poll delivers, or null.
fn timed_result(state: *State, mac: *TestMac) ?Radio.TxStatus {
    var event: ?Radio.Event = null;
    while (true) {
        _ = state.dispatch(mac, &.{ .poll = .drain }, &event);
        const delivered = event orelse return null;
        event = null;
        if (delivered == .tx_done) return delivered.tx_done.status;
    }
}

fn timed_far_stage(mac: *TestMac, state: *State, at: u64) void {
    mac.now = at - timed_direct_offset - timed_lead;
    state.dispatch_interrupt(mac);
}

test "step 3 timed TX timing edges: past, under M, horizon, inside the lead, on time, wrap" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    // Past: the launch stage runs at admission and refuses at now1.
    {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        try equal(Reply.ok, try timed_tx(&state, &mac, 5_000, false));
        try equal(@as(u32, 1), mac.timed_launches);
        try equal(@as(?[2]u32, null), mac.launch_delays);
        try std.testing.expect(!mac.launch_routed);
        try equal(@as(?Radio.TxStatus, .missed), timed_result(&state, &mac));
        try equal(@as(?u64, null), mac.deadline);
    }
    // Under M.
    {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        try equal(Reply.ok, try timed_tx(&state, &mac, 10_000 + timed_direct_offset + timed_margin - 1, false));
        try equal(@as(?Radio.TxStatus, .missed), timed_result(&state, &mac));
        try std.testing.expect(!mac.launch_routed);
    }
    // At M: armed.
    {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        try equal(Reply.ok, try timed_tx(&state, &mac, 10_000 + timed_direct_offset + timed_margin, false));
        try equal(@as(?[2]u32, .{ timed_margin, timed_margin + State.terminal_budget(false, timed_frame.len) }), mac.launch_delays);
        try equal(Phase.T, state.phase);
    }
    // Horizon: 2^31 ahead is accepted, one more microsecond is not.
    {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        try equal(Reply{ .failure = error.InvalidArgument }, try timed_tx(&state, &mac, 10_000 + (1 << 31) + 1, false));
        try equal(Reply.ok, try timed_tx(&state, &mac, 10_000 + (1 << 31), false));
        try equal(@as(u32, 0), mac.timed_launches);
    }
    // Retries must be zero.
    {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&timed_frame);
        try equal(Reply{ .failure = error.InvalidArgument }, state.dispatch(&mac, &.{ .tx = .{
            .len = len,
            .channel = 11,
            .cca = false,
            .max_backoffs = 0,
            .retries = 1,
            .timed = 20_000,
        } }, &event));
    }
    // Just inside the stage lead: the launch stage runs at admission.
    {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        try equal(Reply.ok, try timed_tx(&state, &mac, 10_000 + timed_direct_offset + timed_lead - 1, false));
        try equal(@as(u32, timed_lead - 1), mac.launch_delays.?[0]);
        try std.testing.expect(state.extension().timed.queued == null);
    }
    // On time, and across the 64-bit wrap: queued until the far stage.
    for ([_]u64{ 10_000, std.math.maxInt(u64) - 100 }) |start| {
        var state = qualified_state();
        var mac: TestMac = .{ .now = start };
        const at = start +% 1_000;
        try equal(Reply.ok, try timed_tx(&state, &mac, at, false));
        try equal(@as(u32, 0), mac.timed_launches);
        try equal(@as(?u64, at -% timed_direct_offset -% timed_lead), mac.deadline);
        mac.now = at -% timed_direct_offset -% timed_lead -% 1;
        state.dispatch_interrupt(&mac);
        try equal(@as(u32, 0), mac.timed_launches);
        mac.now +%= 1;
        state.dispatch_interrupt(&mac);
        try equal(@as(u32, 1), mac.timed_launches);
        try equal(@as(u32, timed_lead), mac.launch_delays.?[0]);
        try std.testing.expect(mac.launch_routed);
        try equal(Phase.T, state.phase);
        try equal(@as(?u64, null), mac.deadline);
        // TX_DONE ends it as untimed.
        mac.service = .{ .bits = .{ .tx_end = true } };
        state.dispatch_interrupt(&mac);
        try equal(@as(?Radio.TxStatus, .sent), timed_result(&state, &mac));
        try std.testing.expect(!mac.launch_routed);
    }
}

test "the launch lateness bound is declared exactly when transmit_timing is reported" {
    try std.testing.expectEqual(State.capabilities.transmit_timing, enhanced_mac.tx_at_lateness_us != null);
}

/// Take an idle radio into `phase` with untimed calls and MAC events.
fn enter_phase(state: *State, mac: *TestMac, phase: Phase) !void {
    const equal = std.testing.expectEqual;
    var event: ?Radio.Event = null;
    state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
    switch (phase) {
        .D => state.phase = .D,
        .I => {},
        .R => try equal(Reply.ok, state.dispatch(mac, &.{ .receive = 11 }, &event)),
        .B, .C, .T, .W => {
            // A frame that asks for an ACK, for W.
            const len = try state.stage_tx(&.{ 0x21, 8, 7, 0x34, 0x12, 1, 0 });
            const backoffs: u8 = if (phase == .B) 4 else 0;
            const cca = phase == .B or phase == .C;
            try equal(Reply.ok, state.dispatch(mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = cca, .max_backoffs = backoffs, .retries = 0 } }, &event));
            if (phase == .W) {
                mac.service = .{ .bits = .{ .tx_sfd = true, .tx_end = true } };
                state.dispatch_interrupt(mac);
            }
        },
        .A => {
            try equal(Reply.ok, state.dispatch(mac, &.{ .receive = 11 }, &event));
            state.rx_dma[0..14].* = .{ 0x8d, 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q', 1, 0xbd, 81 };
            mac.service = .{ .bits = .{ .rx_end = true }, .quiescent = true };
            state.dispatch_interrupt(mac);
        },
        .M => try equal(Reply.ok, state.dispatch(mac, &.{ .scan = .{ .channel = 11, .duration = 200 } }, &event)),
    }
    try equal(phase, state.phase);
}

test "without the qualified CPU clock or build timed operations are Unsupported in every phase and the rest runs" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const unsupported: Reply = .{ .failure = error.Unsupported };
    for (std.enums.values(Phase)) |phase| {
        errdefer std.debug.print("phase {t}\n", .{phase});
        var state: State = .{ .installed = true, .phase = .I };
        state.extension().timed.offered = false;
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        try enter_phase(&state, &mac, phase);
        const deadline = mac.deadline;
        try equal(unsupported, state.dispatch(&mac, &.{ .receive_at = .{ .channel = 11, .start = 20_000, .duration = 1_000 } }, &event));
        // Without the staging step, which is Busy while a TX is live.
        try equal(unsupported, state.dispatch(&mac, &.{ .tx = .{ .len = timed_frame.len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0, .timed = 20_000 } }, &event));
        try equal(phase, state.phase);
        try equal(deadline, mac.deadline);
        try equal(@as(u32, 0), mac.timed_launches);
        const reported = state.dispatch(&mac, &.capabilities, &event).capabilities;
        try std.testing.expect(!reported.transmit_timing and !reported.receive_timing);
        try std.testing.expect(reported.enhanced_ack and reported.transmit_security and reported.receive_after_transmit);
        if (phase != .I and phase != .R) continue;
        try equal(Reply.ok, try receive_after_tx(&state, &mac, .{ .cca = false }));
        try equal(Phase.T, state.phase);
        mac.service = .{ .bits = .{ .tx_end = true } };
        state.dispatch_interrupt(&mac);
        try equal(@as(?u8, 12), armed_channel(&state));
    }
    // At the qualified clock and build both are reported.
    try equal(State.capabilities, qualified_state().reported_capabilities());
}

test "timed operations are not offered before Radio.init qualifies the image" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const unsupported: Reply = .{ .failure = error.Unsupported };
    var state: State = .{};
    var mac: TestMac = .{ .now = 10_000 };
    var event: ?Radio.Event = null;
    // The reducer's `init` leaves the decision to `Radio.init`.
    for ([_]bool{ false, true }) |installed| {
        if (installed) try equal(Reply.ok, state.dispatch(&mac, &.{ .init = true }, &event));
        try std.testing.expect(!state.offers_timing());
        const reported = state.dispatch(&mac, &.capabilities, &event).capabilities;
        try std.testing.expect(!reported.transmit_timing and !reported.receive_timing);
        try equal(unsupported, state.dispatch(&mac, &.{ .receive_at = .{ .channel = 11, .start = 20_000, .duration = 1_000 } }, &event));
        try equal(unsupported, try timed_tx(&state, &mac, 20_000, false));
    }
}

test "step 3 timed launch skew and clock faults" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const Case = struct { skew: u64 = 0, latch: bool = false, fault: @FieldType(TestMac, "launch_fault") = null, status: ?Radio.TxStatus, next: u32 };
    for ([_]Case{
        // Within S.
        .{ .skew = timed_skew_ticks, .status = null, .next = 10 },
        // Past S with the overflow latch clear: stopped before the ramp.
        .{ .skew = timed_skew_ticks + 1, .status = .missed, .next = 10 },
        // Past S with the latch set: STOP in the ramp, nothing on air.
        .{ .skew = timed_skew_ticks + 1, .latch = true, .status = .missed, .next = 10 },
        // A clock fault on now1: nothing started, the counter returned.
        .{ .fault = .now1, .status = .failed, .next = 9 },
        // A clock fault on now2: TIMER0 had started, the counter is spent.
        .{ .fault = .now2, .status = .failed, .next = 10 },
    }) |case| {
        var state = qualified_state();
        try state.extension().security.keys.install(&step2_keys);
        var mac: TestMac = .{ .now = 10_000, .launch_skew_ticks = case.skew, .launch_latch = case.latch, .launch_fault = case.fault };
        const at = 20_000;
        try equal(Reply.ok, try timed_secured_tx(&state, &mac, at));
        timed_far_stage(&mac, &state, at);
        errdefer std.debug.print("case {any}, phase {s}\n", .{ case, @tagName(state.phase) });
        try equal(@as(u32, 1), mac.timed_launches);
        if (case.status == null) {
            try std.testing.expect(mac.launch_routed);
            try equal(Phase.T, state.phase);
        } else {
            try std.testing.expect(!mac.launch_routed);
            try equal(case.status, timed_result(&state, &mac));
        }
        try equal(case.next, state.extension().security.keys.lookup(1).?.next);
        if (case.latch) try std.testing.expect(mac.stop_count != 0);
    }
}

test "step 3 a far stage served after the whole latency allowance still finds the tick at least M ahead" {
    if (!enhanced) return error.SkipZigTest;
    const costs = launch_costs.of(is_h2);
    for (preparations) |level| for ([_]bool{ false, true }) |cca| for (0..launch_costs.ticks_per_us) |phase| {
        errdefer std.debug.print("level {d} cca {} phase {d}\n", .{ level, cca, phase });
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        // A quiet RX owner for the launch stage to retire.
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        try csl_tx(&state, &mac, level, Radio.max_frame_len, cca, 20_000);
        mac.step_costs = costs;
        mac.now = mac.deadline.? + enhanced_mac.irq_entry_allowance_us;
        mac.step_cycles = phase * costs.cycles_per_tick;
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(if (cca) Phase.C else Phase.T, state.phase);
        try std.testing.expect(mac.launch_delays.?[0] >= enhanced_mac.timed_launch_margin_us);
    };
}

test "the far stage of a queued TX lies one stage lead before its tick at every security level" {
    if (!enhanced) return error.SkipZigTest;
    for (preparations) |level| for ([_]u8{ min_csl_frame_len(level), Radio.max_frame_len }) |len| for ([_]bool{ false, true }) |cca| {
        errdefer std.debug.print("level {d} len {d} cca {}\n", .{ level, len, cca });
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        try csl_tx(&state, &mac, level, len, cca, 20_000);
        const tick = 20_000 - enhanced_mac.timed_launch_offset_us(is_h2, cca);
        try std.testing.expectEqual(@as(?u64, tick - (64 + 180 + 64 + 8)), mac.deadline);
    };
}

test "the preparation lead covers a maximum-length frame at every security level" {
    if (!enhanced) return error.SkipZigTest;
    var costs = launch_costs.of(is_h2);
    // The margin that esp-openthread.md table 5 gives a measured cost.
    for (&costs.prepare.values) |*cost| cost.* = cost.* * 11 / 10;
    for (preparations) |level| for ([_]bool{ false, true }) |cca| {
        errdefer std.debug.print("level {d} cca {}\n", .{ level, cca });
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000, .step_costs = costs };
        try csl_tx(&state, &mac, level, Radio.max_frame_len, cca, null);
        try expect_first_pass(&state, &mac, level);
    };
}

test "an untimed CSL frame of every accepted level and length is issued on its first pass" {
    if (!enhanced) return error.SkipZigTest;
    const costs = launch_costs.of(is_h2);
    for (preparations) |level| for ([_]u8{ min_csl_frame_len(level), Radio.max_frame_len }) |len| {
        // The polls repeat after one read, so these phases reach every place.
        for ([_]bool{ false, true }) |cca| for (0..costs.now1) |phase| {
            errdefer std.debug.print("level {d} len {d} cca {} phase {d}\n", .{ level, len, cca, phase });
            var state = qualified_state();
            var mac: TestMac = .{ .now = 10_000, .step_costs = costs };
            mac.spend(phase);
            try csl_tx(&state, &mac, level, len, cca, null);
            try expect_first_pass(&state, &mac, level);
        };
    };
}

/// The security levels that `TxPlan` accepts, with 0 for an unsecured frame.
const preparations = [_]u3{ 0, 1, 2, 3, 5, 6, 7 };

fn min_csl_frame_len(level: u3) u8 {
    const bytes = 9 + 9;
    return if (level == 0) bytes else bytes + 6 + (@as(u8, 2) << (level & 3));
}

/// Submit a frame of `len` octets with a CSL IE, timed or as soon as possible.
fn csl_tx(state: *State, mac: *TestMac, level: u3, len: u8, cca: bool, at: ?u64) !void {
    var frame: [Radio.max_frame_len]u8 = @splat(0x5a);
    const addressing = [_]u8{ if (level == 0) 0x61 else 0x69, 0xaa, 9, 0x34, 0x12, 1, 0, 2, 0 };
    const aux = [_]u8{ 0x08 | @as(u8, level), 0, 0, 0, 0, 1 };
    const ies = [_]u8{ 4, 0x0d, 0, 0, 0, 0, 0x80, 0x3f, 7 };
    @memcpy(frame[0..addressing.len], &addressing);
    @memcpy(frame[addressing.len..][0..aux.len], &aux);
    @memcpy(frame[addressing.len + (if (level == 0) 0 else aux.len) ..][0..ies.len], &ies);
    const bytes = frame[0..len];
    if (state.extension().security.keys.lookup(1) == null) try state.extension().security.keys.install(&step2_keys);
    state.extension().security.csl = .{ .period = 3125, .peer = .{ .short = 1, .extended = @splat(0x11) } };
    state.extension().rebuild_peers();
    const plan = try keys.TxPlan.prepare(bytes, if (level == 0) .none else .assign_counter);
    try std.testing.expect(plan.csl_offset != null);
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, state.dispatch(mac, &.{ .tx = .{ .len = try state.stage_tx(bytes), .channel = 11, .cca = cca, .max_backoffs = 0, .retries = 0, .timed = at, .security = plan } }, &event));
}

fn expect_first_pass(state: *State, mac: *TestMac, level: u3) !void {
    try std.testing.expect(!state.extension().security_results.tx_refused);
    try std.testing.expectEqual(1, mac.tx_commands);
    // A second pass would prepare the frame, and its seal, again.
    try std.testing.expectEqual(@as(@TypeOf(mac.seals), @intFromBool(level != 0)), mac.seals);
    try std.testing.expectEqual(1, mac.preparations);
}

test "step 3 the launch tick and the CSL reference count from their own times" {
    if (!enhanced) return error.SkipZigTest;
    const Times = struct { offset: u64, sfd: u64 };
    const times: [2]Times = if (is_h2)
        .{ .{ .offset = 256, .sfd = 242 }, .{ .offset = 482, .sfd = 467 } }
    else
        .{ .{ .offset = 253, .sfd = 237 }, .{ .offset = 478, .sfd = 463 } };
    const frame = [_]u8{ 0x61, 0xaa, 9, 0x34, 0x12, 1, 0, 2, 0, 4, 0x0d, 0, 0, 0, 0, 0x80, 0x3f, 7 };
    for ([_]bool{ false, true }, times) |chained, expected| for ([_]?u64{ 20_000, null }) |at| {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        state.extension().security.csl = .{ .period = 3125, .peer = .{ .short = 1, .extended = @splat(0x11) } };
        state.extension().rebuild_peers();
        // A phase unit starts just after the PHR's end, so a reference that
        // counts from another time gives the next phase.
        const command = if (at) |sfd_at| sfd_at - expected.offset else mac.now + enhanced_mac.tx_preparation_lead_us;
        state.extension().security.sample_us = command + expected.sfd + 32 + 160;
        const len = try state.stage_tx(&frame);
        const plan = try keys.TxPlan.prepare(&frame, .none);
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = chained, .max_backoffs = 0, .retries = 0, .timed = at, .security = plan } }, &event));
        if (at) |sfd_at| {
            try std.testing.expectEqual(@as(?u64, sfd_at - expected.offset - timed_lead), mac.deadline);
            mac.now = mac.deadline.?;
            state.dispatch_interrupt(&mac);
            try std.testing.expectEqual(@as(u32, timed_lead), mac.launch_delays.?[0]);
        }
        try std.testing.expectEqual(if (chained) Phase.C else Phase.T, state.phase);
        const field = std.mem.indexOf(u8, state.tx_dma[0..len], &.{ 4, 0x0d }).? + 2;
        try std.testing.expectEqual(1, std.mem.readInt(u16, state.tx_dma[field..][0..2], .little));
    };
}

test "an untimed CSL command issued on its second pass ends the longest frame before the watchdog" {
    if (!enhanced) return error.SkipZigTest;
    // Stalls of the first preparation: one that misses the command, and the
    // longest that table 7 allows for.
    for ([_]u3{ 1, 5 }) |level| for ([_]bool{ false, true }) |chained| for ([_]u64{ 70, 250 }) |stall| {
        errdefer std.debug.print("level {d} chained {} stall {d}\n", .{ level, chained, stall });
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000, .step_costs = launch_costs.of(is_h2), .first_seal_delay = stall };
        try csl_tx(&state, &mac, level, Radio.max_frame_len, chained, null);
        try std.testing.expectEqual(2, mac.seals);
        try std.testing.expectEqual(1, mac.tx_commands);
        const watchdog = &state.timers[@backingInt(Timer.terminal)];
        // The latest SFD measured, at a receiver's latch.
        mac.now += enhanced_mac.timed_launch_offset_us(is_h2, chained) + 4;
        try std.testing.expect(mac.now < watchdog.target);
        mac.service = .{ .bits = .{ .tx_sfd = true } };
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(Phase.T, state.phase);
        mac.now += 32 + Radio.max_psdu_len * 32;
        try std.testing.expectEqual(@as(?Role, .tx), watchdog.role);
        try std.testing.expect(mac.now < watchdog.target);
    };
}

test "the deadline that an untimed TX SFD arms keeps the launch reserve" {
    const len = Radio.max_frame_len;
    const reserve = if (enhanced) 148 + 2 * (64 + 5) else 0;
    // CCA→TX allows the longest frame until its SFD, then this one.
    const leads = [_]u64{ 98, 256 };
    for ([_]bool{ false, true }, leads) |chained, lead| {
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        const frame = [_]u8{ 1, 8, 7, 0x34, 0x12, 1, 0 } ++ @as([len - 7]u8, @splat(0));
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .tx = .{ .len = try state.stage_tx(&frame), .channel = 11, .cca = chained, .max_backoffs = 0, .retries = 0 } }, &event));
        const watchdog = &state.timers[@backingInt(Timer.terminal)];
        try std.testing.expectEqual(10_000 + lead + 4256 + 320 + reserve, watchdog.target);
        mac.now += 700;
        mac.service = .{ .bits = .{ .tx_sfd = true } };
        state.dispatch_interrupt(&mac);
        try std.testing.expectEqual(Phase.T, state.phase);
        try std.testing.expectEqual(10_000 + lead + 4256 + 320 + reserve, watchdog.target);
    }
}

test "an untimed TX counts its launch reserve from the end of the retirement before it" {
    if (!enhanced) return error.SkipZigTest;
    // Longer than the reserve: a deadline from the final read has passed.
    const retirement = enhanced_mac.tx_launch_reserve_us + 5_000;
    const frame = [_]u8{ 0x21, 8, 7, 0x34, 0x12, 1, 0 };
    for ([_]enum { submitted, backoff_drawn, slot, retry }{ .submitted, .backoff_drawn, .slot, .retry }) |launch| {
        errdefer std.debug.print("{s}\n", .{@tagName(launch)});
        const chained = launch != .retry;
        const backoffs: u8 = if (launch == .slot or launch == .backoff_drawn) 4 else 0;
        var state: State = .{ .installed = true, .phase = .I };
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        const tx: Call = .{ .tx = .{ .len = try state.stage_tx(&frame), .channel = 11, .cca = chained, .max_backoffs = backoffs, .retries = 1 } };
        if (launch == .submitted or launch == .backoff_drawn) mac.after_final_us = retirement;
        try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &tx, &event));
        const watchdog = &state.timers[@backingInt(Timer.terminal)];
        const slot = &state.timers[@backingInt(Timer.continuation)];
        switch (launch) {
            .submitted => {},
            .backoff_drawn => {
                // The slot is a whole number of backoff periods from there.
                try std.testing.expectEqual(Phase.B, state.phase);
                try std.testing.expectEqual(10_000 + retirement, mac.now);
                try std.testing.expectEqual(0, (slot.target - mac.now) % 320);
                continue;
            },
            .slot => {
                try std.testing.expectEqual(Phase.B, state.phase);
                mac.now = slot.target;
                mac.after_final_us = retirement;
                state.dispatch_interrupt(&mac);
            },
            .retry => {
                mac.service = .{ .bits = .{ .tx_end = true } };
                state.dispatch_interrupt(&mac);
                try std.testing.expectEqual(Phase.W, state.phase);
                mac.now = watchdog.target;
                mac.service = .{ .bits = .{ .watchdog = true }, .timer1 = watchdog.generation, .software_peer_timeout = true };
                mac.final = .{ .bits = .{ .tx_abort = true }, .tx_reason = abort.tx_stop };
                mac.after_final_us = retirement;
                state.dispatch_interrupt(&mac);
                try std.testing.expectEqual(0, state.tx.?.request.retries);
            },
        }
        try std.testing.expectEqual(if (chained) Phase.C else Phase.T, state.phase);
        try std.testing.expectEqual(mac.now + State.terminal_budget(chained, frame.len) + enhanced_mac.tx_launch_reserve_us, watchdog.target);
        try std.testing.expectEqual(mac.now, state.tx.?.launch_time);
    }
}

test "a timed TX counts its deadline from its tick without the launch reserve" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |chained| {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        const at = 20_000;
        try std.testing.expectEqual(Reply.ok, try timed_tx(&state, &mac, at, chained));
        mac.now = mac.deadline.?;
        state.dispatch_interrupt(&mac);
        const tick = at - enhanced_mac.timed_launch_offset_us(is_h2, chained);
        const watchdog = &state.timers[@backingInt(Timer.terminal)];
        try std.testing.expectEqual(tick + State.terminal_budget(chained, timed_frame.len), watchdog.target);
        try std.testing.expectEqual(@as(u64, mac.launch_delays.?[1]), watchdog.target - mac.now);
        mac.now = at;
        mac.service = .{ .bits = .{ .tx_sfd = true } };
        state.dispatch_interrupt(&mac);
        const lead: u64 = if (chained) 256 else 98;
        try std.testing.expectEqual(tick + lead + State.airtime(timed_frame.len) + 320, watchdog.target);
    }
}

test "step 3 a skew STOP after the SFD ends the timed TX failed" {
    if (!enhanced) return error.SkipZigTest;
    var state = qualified_state();
    var mac: TestMac = .{ .now = 10_000, .launch_skew_ticks = timed_skew_ticks + 1, .launch_latch = true };
    mac.final = .{ .bits = .{ .tx_sfd = true } };
    mac.service = .{ .bits = .{ .tx_sfd = true } };
    const at = 20_000;
    try std.testing.expectEqual(Reply.ok, try timed_tx(&state, &mac, at, false));
    mac.now = at - timed_direct_offset - timed_lead;
    mac.service = .{};
    mac.guard = .{ .bits = .{ .tx_sfd = true } };
    state.dispatch_interrupt(&mac);
    try std.testing.expectEqual(@as(?Radio.TxStatus, .failed), timed_result(&state, &mac));
}

test "step 3 Close and faults end Q; a busy CCA returns the counter" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const End = enum { sleep, disable, fault };
    for ([_]End{ .sleep, .disable, .fault }) |end| {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, try timed_tx(&state, &mac, 50_000, false));
        try std.testing.expect(mac.deadline != null);
        switch (end) {
            .sleep => try equal(Reply.ok, state.dispatch(&mac, &.sleep, &event)),
            .disable => try equal(Reply.ok, state.dispatch(&mac, &.disable, &event)),
            .fault => {
                mac.clock_reads_left = 0;
                state.dispatch_interrupt(&mac);
            },
        }
        errdefer std.debug.print("end {s}\n", .{@tagName(end)});
        try std.testing.expect(state.extension().timed.queued == null);
        try equal(@as(?u64, null), mac.deadline);
        try equal(@as(u32, 0), mac.timed_launches);
        try equal(@as(?Radio.TxStatus, if (end == .fault) .failed else .aborted), timed_result(&state, &mac));
    }
    // A busy CCA at the chained launch returns the counter.
    var state = qualified_state();
    try state.extension().security.keys.install(&step2_keys);
    var mac: TestMac = .{ .now = 10_000 };
    var event: ?Radio.Event = null;
    var request = timed_secured_frame;
    const len = try state.stage_tx(&request);
    const plan = try keys.TxPlan.prepare(&request, .assign_counter);
    try equal(Reply.ok, state.dispatch(&mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = true, .max_backoffs = 4, .retries = 0, .timed = 20_000, .security = plan } }, &event));
    mac.now = 20_000 - enhanced_mac.timed_launch_offset_us(is_h2, true) - timed_lead;
    state.dispatch_interrupt(&mac);
    try equal(Phase.C, state.phase);
    try std.testing.expect(mac.launch_chained);
    try equal(@as(u32, 10), state.extension().security.keys.lookup(1).?.next);
    mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 25 };
    state.dispatch_interrupt(&mac);
    try equal(@as(?Radio.TxStatus, .channel_access_failure), timed_result(&state, &mac));
    try equal(@as(u32, 9), state.extension().security.keys.lookup(1).?.next);
    try std.testing.expect(!mac.launch_routed);
}

test "step 3 admission: Busy in Q and in TX, InvalidState in D" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const busy: Reply = .{ .failure = error.Busy };
    {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, try timed_tx(&state, &mac, 50_000, false));
        try equal(busy, state.dispatch(&mac, &.{ .receive = 11 }, &event));
        try equal(busy, state.dispatch(&mac, &.cca, &event));
        try equal(busy, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 1_000 } }, &event));
        try equal(busy, try timed_tx(&state, &mac, 60_000, false));
        // An untimed TX: its call reaches the reducer only after staging.
        try equal(busy, state.dispatch(&mac, &.{ .tx = .{ .len = 7, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } }, &event));
        // Q is unchanged.
        try equal(@as(?u64, 50_000 - timed_direct_offset - timed_lead), mac.deadline);
        // In T after the launch stage.
        timed_far_stage(&mac, &state, 50_000);
        try equal(Phase.T, state.phase);
        try equal(busy, try timed_tx(&state, &mac, 90_000, false));
    }
    {
        // In B: an untimed CSMA TX in backoff.
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        const len = try state.stage_tx(&timed_frame);
        try equal(Reply.ok, state.dispatch(&mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = true, .max_backoffs = 4, .retries = 0 } }, &event));
        try std.testing.expect(state.phase == .B or state.phase == .C);
        try equal(busy, try timed_tx(&state, &mac, 90_000, false));
    }
    {
        var state = qualified_state();
        state.phase = .D;
        var mac: TestMac = .{ .now = 10_000 };
        try equal(Reply{ .failure = error.InvalidState }, try timed_tx(&state, &mac, 90_000, false));
    }
}

test "step 3 the association pause refuses a timed transmit Busy and records receive_at" {
    // esp-openthread.md proposal 12, parks and the association pause:
    // a timed transmit is Busy in Entering, Paused and Resuming, as an
    // untimed one; receive_at is recorded and opens no RX until the release.
    const association = @import("../association_episode.zig");
    const equal = std.testing.expectEqual;
    for ([_]association.Phase{ .entering, .paused, .resuming }) |phase| {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, state.dispatch(&mac, &.{ .receive = 15 }, &event));
        var pause: association.State = .{};
        pause.install();
        pause.set(101);
        try std.testing.expect(pause.claim(102, true, state.settings().idle and state.idle_requested));
        try equal(Reply.ok, state.dispatch(&mac, &.sleep, &event));
        // The adapter holds windows from the pause's Sleep to its release.
        if (comptime enhanced) state.extension().timed.hold_windows = true;
        pause.status.phase = phase;
        const rx_starts = mac.rx_starts;
        const len = try state.stage_tx(&timed_frame);
        const timed: Call = .{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0, .timed = if (enhanced) 50_000 else true } };
        const refused: Reply = .{ .failure = if (enhanced) error.Busy else error.Unsupported };
        try equal(refused, state.dispatch_association_locked(&mac, timed, &pause, true));
        try equal(@as(u32, 0), mac.timed_launches);
        try equal(@as(?u64, null), mac.deadline);
        if (comptime enhanced) {
            try equal(@as(?Queued, null), state.extension().timed.queued);
            const window: Call = .{ .receive_at = .{ .channel = 15, .start = 200, .duration = 1_000 } };
            try equal(Reply.ok, state.dispatch_association_locked(&mac, window, &pause, true));
            try std.testing.expect(state.extension().timed.current != null or state.extension().timed.next != null);
            mac.now = 200;
            state.dispatch_interrupt(&mac);
            try std.testing.expect(!state.window_arm());
        }
        try equal(rx_starts, mac.rx_starts);
    }
}

fn timed_ack_listener(state: *State, mac: *TestMac) !void {
    var event: ?Radio.Event = null;
    state.generations[0] = .{ .idle = false, .filter = .{ .pan = 0x1234, .short = 1 } };
    try std.testing.expectEqual(Reply.ok, state.dispatch(mac, &.{ .receive = 11 }, &event));
}

fn timed_rx_frame(state: *State, mac: *TestMac, frame: []const u8) void {
    state.rx_dma[0] = @intCast(frame.len + Radio.fcs_len);
    @memcpy(state.rx_dma[1..][0..frame.len], frame);
    mac.service = .{ .bits = .{ .rx_end = true }, .quiescent = true, .crc_good = true, .rx_dma_finished = true };
    state.dispatch_interrupt(mac);
}

test "step 3 an ACK past the far stage ends the timed TX missed; a v2 ACK that cannot end before it is cut" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const legacy = [_]u8{ 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q' };
    // The ACK owner A holds the far stage; it then ends after it: missed.
    for ([_]bool{ true, false }) |late| {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        try timed_ack_listener(&state, &mac);
        timed_rx_frame(&state, &mac, &legacy);
        try equal(Phase.A, state.phase);
        const at: u64 = if (late) 10_000 + timed_direct_offset + timed_lead + 10 else 50_000;
        try equal(Reply.ok, try timed_tx(&state, &mac, at, false));
        try equal(@as(u32, 0), mac.timed_launches);
        mac.service = .{ .bits = .{ .our_ack = true }, .quiescent = true };
        mac.now += 20;
        state.dispatch_interrupt(&mac);
        errdefer std.debug.print("late {}\n", .{late});
        if (late) {
            try equal(@as(?Radio.TxStatus, .missed), timed_result(&state, &mac));
            try equal(@as(u32, 0), mac.timed_launches);
        } else {
            try std.testing.expect(state.extension().timed.queued != null);
            timed_far_stage(&mac, &state, at);
            try equal(@as(u32, 1), mac.timed_launches);
        }
    }
    // A v2 RX_DONE in Q: ACKed only if the longest ACK ends before the far stage.
    const v2 = [_]u8{ 0x61, 0xa9, 0x34, 0x12, 1, 0, 2, 0 };
    for ([_]bool{ true, false }) |cut| {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        try timed_ack_listener(&state, &mac);
        const lead: u64 = if (cut) 1_000 else 10_000;
        try equal(Reply.ok, try timed_tx(&state, &mac, 10_000 + timed_direct_offset + timed_lead + lead, false));
        timed_rx_frame(&state, &mac, &v2);
        errdefer std.debug.print("cut {}\n", .{cut});
        try equal(@as(usize, @intFromBool(!cut)), mac.ack_notifies);
        try std.testing.expect(state.extension().timed.queued != null);
    }
}

const window_lead = enhanced_mac.window_open_lead_us;

fn window_call(state: *State, mac: *TestMac, channel: u8, start: u64, duration: u32) Reply {
    var event: ?Radio.Event = null;
    return state.dispatch(mac, &.{ .receive_at = .{ .channel = channel, .start = start, .duration = duration } }, &event);
}

fn window_state() State {
    var state = qualified_state();
    state.generations[0].idle = false;
    return state;
}

test "step 3 a window opens at its lead, closes at its end, and hands over to its successor" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    var state = window_state();
    var mac: TestMac = .{ .now = 10_000 };
    try equal(Reply.ok, window_call(&state, &mac, 15, 20_000, 1_000));
    try equal(@as(u32, 0), mac.rx_starts);
    try equal(@as(?u64, 20_000 - window_lead), mac.deadline);
    mac.now = 20_000 - window_lead;
    state.dispatch_interrupt(&mac);
    try equal(@as(u32, 1), mac.rx_starts);
    try equal(@as(?u8, 15), mac.last_rx_channel);
    try std.testing.expect(state.window_arm());
    try equal(@as(?u64, 21_000), mac.deadline);
    // A successor on another channel takes over when it falls due, its
    // start less the lead, before this window's end.
    try equal(Reply.ok, window_call(&state, &mac, 20, 21_100, 500));
    try equal(@as(?u64, 21_100 - window_lead), mac.deadline);
    mac.now = 21_100 - window_lead;
    state.dispatch_interrupt(&mac);
    try equal(@as(?u8, 20), mac.last_rx_channel);
    try std.testing.expect(state.window_arm());
    try equal(@as(?u64, 21_600), mac.deadline);
    mac.now = 21_600;
    const stops = mac.stop_count;
    state.dispatch_interrupt(&mac);
    try std.testing.expect(!state.window_arm());
    try std.testing.expect(mac.stop_count > stops);
    try equal(Phase.I, state.phase);
    try equal(@as(?u64, null), mac.deadline);
    // A zero duration cancels.
    try equal(Reply.ok, window_call(&state, &mac, 15, 30_000, 1_000));
    try equal(Reply.ok, window_call(&state, &mac, 15, 0, 0));
    try equal(@as(?u64, null), mac.deadline);
    try equal(Reply{ .failure = error.InvalidArgument }, window_call(&state, &mac, 27, 30_000, 1_000));
    var disabled = qualified_state();
    disabled.phase = .D;
    try equal(Reply{ .failure = error.InvalidState }, window_call(&disabled, &mac, 15, 30_000, 1_000));
}

test "step 3 a successor on another channel ends the open window only if it starts within the open lead after it" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const end = 21_000;
    for ([_]u64{ window_lead - 1, window_lead + 1 }) |gap| {
        var state = window_state();
        var mac: TestMac = .{ .now = 10_000 };
        try equal(Reply.ok, window_call(&state, &mac, 15, 20_000, 1_000));
        mac.now = 20_000 - window_lead;
        state.dispatch_interrupt(&mac);
        try equal(Reply.ok, window_call(&state, &mac, 20, end + gap, 500));
        const due = end + gap - window_lead;
        try equal(@as(?u64, @min(end, due)), mac.deadline);
        if (gap > window_lead) {
            mac.now = end;
            state.dispatch_interrupt(&mac);
            try std.testing.expect(!state.window_arm());
            try equal(Phase.I, state.phase);
            try equal(@as(?u64, due), mac.deadline);
        }
        try equal(@as(?u8, 15), mac.last_rx_channel);
        mac.now = due;
        state.dispatch_interrupt(&mac);
        try equal(@as(?u8, 20), mac.last_rx_channel);
        try std.testing.expect(state.window_arm());
        try equal(@as(?u64, end + gap + 500), mac.deadline);
    }
}

test "step 3 a window yields to TX and a receive request and resumes after them" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    var state = window_state();
    var mac: TestMac = .{ .now = 10_000 };
    var event: ?Radio.Event = null;
    try equal(Reply.ok, window_call(&state, &mac, 15, 10_000 + window_lead, 5_000));
    try std.testing.expect(state.window_arm());
    // An untimed TX takes the radio.
    const len = try state.stage_tx(&timed_frame);
    try equal(Reply.ok, state.dispatch(&mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } }, &event));
    try std.testing.expect(!state.window_arm());
    mac.service = .{ .bits = .{ .tx_end = true } };
    state.dispatch_interrupt(&mac);
    try equal(@as(?Radio.TxStatus, .sent), timed_result(&state, &mac));
    try std.testing.expect(state.window_arm());
    try equal(@as(?u8, 15), mac.last_rx_channel);
    // A receive request wins; the window resumes when it ends.
    try equal(Reply.ok, state.dispatch(&mac, &.{ .receive = 12 }, &event));
    try std.testing.expect(!state.window_arm());
    try equal(@as(?u8, 12), mac.last_rx_channel);
    mac.now = 10_000 + window_lead + 100;
    try equal(Reply.ok, state.dispatch(&mac, &.sleep, &event));
    // Sleep ended the open window.
    try std.testing.expect(!state.window_arm());
    try equal(@as(?u64, null), mac.deadline);
}

test "step 3 an explicit idle RX request over a window arm keeps the radio listening after the window" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const Held = enum { nothing, frame, ack, queued };
    for ([_]bool{ false, true }) |slept| for (std.enums.values(Held)) |held| {
        errdefer std.debug.print("{s}, slept {}\n", .{ @tagName(held), slept });
        var state = qualified_state();
        state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        if (slept) {
            try equal(Reply.ok, state.dispatch(&mac, &.{ .receive = 11 }, &event));
            try equal(Reply.ok, state.dispatch(&mac, &.sleep, &event));
        }
        try equal(Reply.ok, window_call(&state, &mac, 15, 10_000 + window_lead, 5_000));
        switch (held) {
            .nothing => {},
            .frame => {
                mac.service = .{ .bits = .{ .rx_sfd = true }, .rx_owned = true };
                state.dispatch_interrupt(&mac);
            },
            .ack => {
                timed_rx_frame(&state, &mac, &.{ 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q' });
                try equal(Phase.A, state.phase);
            },
            .queued => try equal(Reply.ok, try timed_tx(&state, &mac, 50_000, false)),
        }
        try std.testing.expect(state.data != null and state.data.?.origin == .window);
        try std.testing.expect(state.settings().idle and !state.idle_requested);
        try equal(Reply.ok, state.dispatch(&mac, &.{ .setting = .{ .idle = true } }, &event));
        try std.testing.expect(state.idle_requested);
        // A repeated request finds idle RX requested: no new arm or generation.
        const arm = state.arm;
        const generation = state.settings_index;
        try equal(Reply.ok, state.dispatch(&mac, &.{ .setting = .{ .idle = true } }, &event));
        try equal(arm, state.arm);
        try equal(generation, state.settings_index);
        switch (held) {
            .nothing, .queued => {},
            .frame => timed_rx_frame(&state, &mac, &.{ 1, 8, 7, 0x34, 0x12, 1, 0 }),
            .ack => {
                mac.service = .{ .bits = .{ .our_ack = true }, .quiescent = true };
                state.dispatch_interrupt(&mac);
            },
        }
        mac.service = .{};
        mac.now = 10_000 + window_lead + 5_000;
        state.dispatch_interrupt(&mac);
        try equal(Phase.R, state.phase);
        try std.testing.expect(!state.window_arm());
        try equal(@as(?u8, 11), mac.last_rx_channel);
        try equal(held == .queued, state.extension().timed.queued != null);
    };
}

test "step 3 Sleep keeps a window not yet open; Disable cancels both" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    for ([_]bool{ true, false }) |sleep| {
        var state = window_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, window_call(&state, &mac, 15, 10_000 + window_lead, 1_000));
        try equal(Reply.ok, window_call(&state, &mac, 16, 20_000, 1_000));
        try equal(Reply.ok, state.dispatch(&mac, if (sleep) &.sleep else &.disable, &event));
        errdefer std.debug.print("sleep {}\n", .{sleep});
        if (sleep) {
            // The first window is due and not started: it opens again.
            try std.testing.expect(state.window_arm());
            try equal(@as(?u8, 15), mac.last_rx_channel);
            const end = 10_000 + window_lead + 1_000;
            try equal(@as(?u64, end), mac.deadline);
            mac.now = end;
            state.dispatch_interrupt(&mac);
            try std.testing.expect(!state.window_arm());
            try equal(@as(?u64, 20_000 - window_lead), mac.deadline);
            mac.now = 20_000 - window_lead;
            state.dispatch_interrupt(&mac);
            try equal(@as(?u8, 16), mac.last_rx_channel);
            try std.testing.expect(state.window_arm());
        } else {
            try equal(@as(?u64, null), mac.deadline);
            try equal(Reply.ok, state.dispatch(&mac, &.{ .enable = true }, &event));
            try equal(@as(u32, 0), mac.rx_starts - 1);
            try std.testing.expect(!state.window_arm());
        }
    }
}

test "step 3 in Q only the window open at admission listens, until the launch stage" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    var state = window_state();
    var mac: TestMac = .{ .now = 10_000 };
    try equal(Reply.ok, window_call(&state, &mac, 15, 10_000 + window_lead, 1_000));
    try std.testing.expect(state.window_arm());
    const at = 30_000;
    try equal(Reply.ok, try timed_tx(&state, &mac, at, false));
    try std.testing.expect(state.window_arm());
    // A successor due while Q is set stays closed, also after the kept window's end.
    try equal(Reply.ok, window_call(&state, &mac, 16, 10_900, 30_000));
    try equal(@as(?u64, 10_000 + window_lead + 1_000), mac.deadline);
    mac.now = 10_000 + window_lead + 1_000;
    state.dispatch_interrupt(&mac);
    try std.testing.expect(!state.window_arm());
    try equal(Phase.I, state.phase);
    try equal(@as(?u64, at - timed_direct_offset - timed_lead), mac.deadline);
    // The launch stage, then the TX's terminal: the due successor opens.
    timed_far_stage(&mac, &state, at);
    try equal(Phase.T, state.phase);
    mac.service = .{ .bits = .{ .tx_end = true } };
    state.dispatch_interrupt(&mac);
    try equal(@as(?Radio.TxStatus, .sent), timed_result(&state, &mac));
    try std.testing.expect(state.window_arm());
    try equal(@as(?u8, 16), mac.last_rx_channel);
    // A window open at the launch stage is retired by it and stays due after.
    var state2 = window_state();
    var mac2: TestMac = .{ .now = 10_000 };
    try equal(Reply.ok, window_call(&state2, &mac2, 15, 10_000 + window_lead, 50_000));
    try equal(Reply.ok, try timed_tx(&state2, &mac2, at, false));
    timed_far_stage(&mac2, &state2, at);
    try equal(Phase.T, state2.phase);
    try std.testing.expect(!state2.window_arm());
    mac2.service = .{ .bits = .{ .tx_end = true } };
    state2.dispatch_interrupt(&mac2);
    try std.testing.expect(state2.window_arm());
    try equal(@as(?u8, 15), mac2.last_rx_channel);
}

test "step 3 ActionBatch passes the route disable and comparator retirements after a clock fault" {
    if (!enhanced) return error.SkipZigTest;
    const config: TxLaunch = .{ .chained = false, .channel = 11, .power = 0, .threshold = -75, .cca_mode = .energy, .ack_wait_us = 0 };
    const actions = [_]Action{
        .{ .timed = .{ .launch = .{ .config = config, .tick = 1, .terminal_us = 1, .generation = 1 } } },
        .{ .timed = .launch_disarm },
        .{ .timed = .{ .deadline_arm = 5 } },
        .{ .timed = .deadline_clear },
        .{ .timed = .deadline_disarm },
    };
    var batch: ActionBatch = .{ .remaining = &actions };
    var kept: [actions.len]std.meta.Tag(TimedAction) = undefined;
    var count: usize = 0;
    while (batch.next(true, true)) |action| : (count += 1) kept[count] = std.meta.activeTag(action.timed);
    try std.testing.expectEqualSlices(std.meta.Tag(TimedAction), &.{ .launch_disarm, .deadline_clear, .deadline_disarm }, kept[0..count]);
}

test "step 3 Close in T ends the timed TX aborted with the counter spent" {
    if (!enhanced) return error.SkipZigTest;
    var state = qualified_state();
    try state.extension().security.keys.install(&step2_keys);
    var mac: TestMac = .{ .now = 10_000 };
    var event: ?Radio.Event = null;
    try std.testing.expectEqual(Reply.ok, try timed_secured_tx(&state, &mac, 20_000));
    timed_far_stage(&mac, &state, 20_000);
    try std.testing.expectEqual(Phase.T, state.phase);
    const disarms = mac.launch_disarms;
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.sleep, &event));
    try std.testing.expect(mac.launch_disarms > disarms);
    try std.testing.expect(!mac.launch_routed);
    try std.testing.expectEqual(@as(?Radio.TxStatus, .aborted), timed_result(&state, &mac));
    try std.testing.expectEqual(@as(u32, 10), state.extension().security.keys.lookup(1).?.next);
}

test "step 3 a refused seal and a coex break of a timed TX after Sleep restore the idle RX policy" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    for ([_]enum { refused_seal, coex_break }{ .refused_seal, .coex_break }) |end| {
        if (end == .coex_break and !parking_enabled) continue;
        errdefer std.debug.print("{s}\n", .{@tagName(end)});
        var state = qualified_state();
        try state.extension().security.keys.install(&step2_keys);
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, state.dispatch(&mac, &.{ .receive = 20 }, &event));
        try equal(Reply.ok, state.dispatch(&mac, &.sleep, &event));
        const at = 20_000;
        try equal(Reply.ok, try timed_secured_tx(&state, &mac, at));
        try equal(Phase.I, state.phase);
        // The keys go while the TX is queued, so its launch refuses the seal.
        if (end == .refused_seal) state.extension().security.keys = .{};
        timed_far_stage(&mac, &state, at);
        if (end == .coex_break) {
            try equal(Phase.T, state.phase);
            mac.service = .{ .bits = .{ .tx_abort = true }, .tx_reason = 18 };
            mac.final = mac.service;
            state.dispatch_interrupt(&mac);
        }
        try equal(@as(?Radio.TxStatus, .failed), timed_result(&state, &mac));
        try equal(Phase.R, state.phase);
        try equal(20, state.data.?.channel);
    }
}

test "step 3 a park that ends the ACK in front of a late timed TX ends that TX missed" {
    if (!enhanced or !parking_enabled) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const window = window_lead + 200_000;
    for ([_]bool{ false, true }) |refused| {
        errdefer std.debug.print("refused {}\n", .{refused});
        var state = qualified_state();
        state.generations[0].filter = .{ .pan = 0x1234, .short = 1 };
        var mac: TestMac = .{ .now = 10_000 };
        // A window holds the radio in A while idle RX is not requested.
        try equal(Reply.ok, window_call(&state, &mac, 15, 10_000 + window_lead, window));
        timed_rx_frame(&state, &mac, &.{ 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q' });
        try equal(Phase.A, state.phase);
        mac.service = .{};
        // The queued TX holds this successor back, although it falls due first.
        const successor = 60_000;
        try equal(Reply.ok, window_call(&state, &mac, 20, successor, window));
        try equal(Reply.ok, try timed_tx(&state, &mac, 10_000 + timed_direct_offset + timed_lead - 1, false));
        try std.testing.expect(state.extension().timed.far_blocked);
        mac.service = .{ .bits = .{ .our_ack = true }, .quiescent = true };
        if (refused) {
            mac.park_refusals = 5;
            try std.testing.expectError(error.Busy, state.park(&mac, mac.now + 10_000));
        } else {
            _ = try state.park(&mac, mac.now + 10_000);
            mac.service = .{};
            try state.resume_park(&mac);
        }
        mac.service = .{};
        // The TX has ended, so the successor is no longer held back.
        try equal(@as(?u64, successor - window_lead), mac.deadline);
        try equal(@as(?Radio.TxStatus, .missed), timed_result(&state, &mac));
        try equal(@as(u32, 0), mac.timed_launches);
        try equal(Phase.R, state.phase);
        try std.testing.expect(!state.window_arm());
    }
}

test "step 3 a park keeps Q and ends a timed T missed" {
    if (!enhanced or !parking_enabled) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    // Q at entry: kept; a far stage that fell due in the park runs after restore.
    for ([_]bool{ false, true }) |late| {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        const at = 20_000;
        try equal(Reply.ok, try timed_tx(&state, &mac, at, false));
        _ = try state.park(&mac, mac.now + 10_000);
        try std.testing.expect(state.extension().timed.queued != null);
        // No far stage runs in the park.
        mac.now = at - timed_direct_offset - @as(u64, if (late) timed_margin - 1 else timed_lead);
        state.dispatch_interrupt(&mac);
        try equal(@as(u32, 0), mac.timed_launches);
        try state.resume_park(&mac);
        state.dispatch_interrupt(&mac);
        errdefer std.debug.print("late {}\n", .{late});
        try equal(@as(u32, 1), mac.timed_launches);
        if (late) {
            try equal(@as(?Radio.TxStatus, .missed), timed_result(&state, &mac));
        } else try equal(Phase.T, state.phase);
    }
    // A timed T at the park, before any SFD: missed.
    var state = qualified_state();
    var mac: TestMac = .{ .now = 10_000 };
    try equal(Reply.ok, try timed_tx(&state, &mac, 20_000, false));
    timed_far_stage(&mac, &state, 20_000);
    try equal(Phase.T, state.phase);
    _ = try state.park(&mac, mac.now + 10_000);
    try std.testing.expect(!mac.launch_routed);
    try equal(@as(?Radio.TxStatus, .missed), timed_result(&state, &mac));
}

/// How a settlement ends a TX with `receive_after` that is already on the
/// radio, queued, or done but not yet serviced.
const SettledTx = enum {
    sent,
    acked,
    no_ack,
    aborted,

    fn start(self: SettledTx, state: *State, mac: *TestMac) !void {
        const wants_ack = self == .acked or self == .no_ack;
        try std.testing.expectEqual(Reply.ok, try receive_after_tx(state, mac, .{ .ack = wants_ack, .cca = false }));
        if (wants_ack) {
            mac.service = .{ .bits = .{ .tx_end = true }, .quiescent = false };
            state.dispatch_interrupt(mac);
            try std.testing.expectEqual(Phase.W, state.phase);
        } else try std.testing.expectEqual(Phase.T, state.phase);
        switch (self) {
            .sent => mac.final = .{ .bits = .{ .tx_end = true } },
            .acked => {
                state.queue.bytes(state.tx.?.peer_slot.?)[0..6].* = .{ 5, 2, 0, 7, 0, 0 };
                mac.final = .{ .bits = .{ .peer_ack = true } };
            },
            .no_ack, .aborted => {},
        }
    }

    fn status(self: SettledTx) Radio.TxStatus {
        return switch (self) {
            .sent => .sent,
            .acked => .acked,
            .no_ack => .no_ack,
            .aborted => .aborted,
        };
    }
};

fn armed_channel(state: *const State) ?u8 {
    return if (state.data) |data| data.channel else null;
}

test "a park keeps receive after a TX, and its restore starts the RX of one that it ended" {
    if (!enhanced or !parking_enabled) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    var event: ?Radio.Event = null;
    for (std.enums.values(SettledTx)) |end| for ([_]bool{ false, true }) |idle| {
        errdefer std.debug.print("{s}, idle {}\n", .{ @tagName(end), idle });
        var state = qualified_state();
        state.generations[0].idle = idle;
        var mac: TestMac = .{ .now = 100 };
        if (idle) try equal(Reply.ok, state.dispatch(&mac, &.{ .receive = 15 }, &event));
        try end.start(&state, &mac);
        _ = try state.park(&mac, mac.now + 10_000);
        try equal(@as(?Radio.TxStatus, end.status()), timed_result(&state, &mac));
        try equal(@as(?u8, null), armed_channel(&state));
        try equal(idle or end != .aborted, state.settings().idle);
        try state.resume_park(&mac);
        const wanted: ?u8 = if (end != .aborted) 12 else if (idle) 15 else null;
        try equal(wanted, armed_channel(&state));
    };
    // Q keeps its request through the park, and calls refused there leave it.
    for ([_]bool{ false, true }) |late| {
        errdefer std.debug.print("late {}\n", .{late});
        var state = window_state();
        var mac: TestMac = .{ .now = 10_000 };
        const at = 20_000;
        try equal(Reply.ok, try receive_after_tx(&state, &mac, .{ .cca = false, .timed = at }));
        _ = try state.park(&mac, mac.now + 10_000);
        for ([_]Call{ .sleep, .{ .setting = .{ .idle = false } } }) |call|
            try equal(Reply{ .failure = error.Busy }, state.dispatch(&mac, &call, &event));
        mac.now = at - timed_direct_offset - @as(u64, if (late) timed_margin - 1 else timed_lead);
        try state.resume_park(&mac);
        state.dispatch_interrupt(&mac);
        if (!late) {
            try equal(Phase.T, state.phase);
            mac.service = .{ .bits = .{ .tx_end = true } };
            state.dispatch_interrupt(&mac);
        }
        try equal(@as(?u8, 12), armed_channel(&state));
        try equal(@as(?Radio.TxStatus, if (late) .missed else .sent), timed_result(&state, &mac));
    }
}

test "association_pause/receive after a TX that the pause's Sleep ended starts at the release" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const association = @import("../association_episode.zig");
    const Client = enum { none, sleep, idle_off };
    for (std.enums.values(SettledTx)) |end| for ([_]bool{ false, true }) |idle| for (std.enums.values(Client)) |client| {
        errdefer std.debug.print("{s}, idle {}, client {s}\n", .{ @tagName(end), idle, @tagName(client) });
        var state = qualified_state();
        state.generations[0].idle = idle;
        var mac: TestMac = .{ .now = 100 };
        var event: ?Radio.Event = null;
        if (idle) try equal(Reply.ok, state.dispatch(&mac, &.{ .receive = 15 }, &event));
        try end.start(&state, &mac);
        const starts = mac.rx_starts;

        var pause: association.State = .{};
        pause.install();
        pause.set(101);
        try std.testing.expect(pause.claim(102, true, state.settings().idle and state.idle_requested));
        const timed = &state.extension().timed;
        timed.hold_windows = true;
        try equal(Reply.ok, state.dispatch(&mac, &.sleep, &event));
        try equal(end != .aborted, timed.idle_owed);
        if (timed.idle_owed) pause.owe_idle();
        pause.quiet(103);
        // Nothing listens while the pause holds, whatever it owes.
        try equal(Phase.I, state.phase);
        try std.testing.expect(!state.idle_requested);
        try equal(@as(?Radio.TxStatus, end.status()), timed_result(&state, &mac));
        state.dispatch_interrupt(&mac);
        try equal(starts, mac.rx_starts);
        switch (client) {
            .none => {},
            .sleep => try equal(Reply.ok, state.dispatch_association_locked(&mac, .sleep, &pause, true)),
            .idle_off => try equal(Reply.ok, state.dispatch_association_locked(&mac, .{ .setting = .{ .idle = false } }, &pause, true)),
        }

        pause.stop(104);
        const release = pause.release_due(105).?;
        try equal(Reply.ok, state.dispatch(&mac, &.{ .enable = true }, &event));
        if (pause.restore_idle) try equal(Reply.ok, state.dispatch(&mac, &.{ .setting = .{ .idle = true } }, &event));
        pause.finish(release, 106);
        const wanted: ?u8 = if (client != .none) null else if (end != .aborted) 12 else if (idle) 15 else null;
        try equal(wanted, armed_channel(&state));
    };
    // A queued TX ends aborted and owes nothing.
    var state = window_state();
    var mac: TestMac = .{ .now = 10_000 };
    var event: ?Radio.Event = null;
    try equal(Reply.ok, try receive_after_tx(&state, &mac, .{ .cca = false, .timed = 50_000 }));
    state.extension().timed.hold_windows = true;
    try equal(Reply.ok, state.dispatch(&mac, &.sleep, &event));
    try equal(@as(?Radio.TxStatus, .aborted), timed_result(&state, &mac));
    try std.testing.expect(!state.extension().timed.idle_owed and !state.settings().idle);
}

test "receive after a TX that fails without a fault" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const Failure = enum { seal_refused, security_abort, coex_break };
    for (std.enums.values(Failure)) |failure| {
        if (failure == .coex_break and !parking_enabled) continue;
        errdefer std.debug.print("{s}\n", .{@tagName(failure)});
        var state = window_state();
        try state.extension().security.keys.install(&step2_keys);
        var mac: TestMac = .{ .now = 10, .seal_failure = failure == .seal_refused };
        var event: ?Radio.Event = null;
        var frame = timed_secured_frame;
        const len = try state.stage_tx(&frame);
        try equal(Reply.ok, state.dispatch(&mac, &.{ .tx = .{
            .len = len,
            .channel = 12,
            .cca = false,
            .max_backoffs = 0,
            .retries = 1,
            .security = try keys.TxPlan.prepare(&frame, .assign_counter),
            .receive_after = true,
        } }, &event));
        if (failure != .seal_refused) {
            const aborted: Evidence = .{ .bits = .{ .tx_abort = true }, .tx_reason = if (failure == .coex_break) 18 else 19, .extended = .{ .tx_security_reason = 4 } };
            mac.service = aborted;
            if (failure == .coex_break) mac.final = aborted;
            state.dispatch_interrupt(&mac);
        }
        // The recovery of a break has ended before RX starts.
        try equal(@as(u32, @intFromBool(failure == .coex_break)), mac.recovery_count);
        try equal(@as(?u8, 12), armed_channel(&state));
        try equal(@as(u32, 1), mac.rx_starts);
        try equal(@as(?Radio.TxStatus, .failed), timed_result(&state, &mac));
    }
}

test "a setter in progress keeps the idle policy that receive after a TX turned on" {
    if (!enhanced) return error.SkipZigTest;
    var state = window_state();
    var mac: TestMac = .{};
    try exhaust_backoff(&state, &mac);
    // The setter's own handoff finds the frame gone.
    state.data.?.owned = false;
    var out: Actions = .{};
    try state.update_settings(&mac, &out, .{ .promiscuous = true });
    try std.testing.expectEqual(@as(?Radio.TxStatus, .channel_access_failure), timed_result(&state, &mac));
    try std.testing.expect(state.settings().idle and state.settings().filter.promiscuous);
    try std.testing.expectEqual(@as(?u8, 12), armed_channel(&state));
    try std.testing.expectEqual(state.settings_index, state.data.?.settings_pin);
}

test "step 3 receive_at in a park arms the comparator with its interrupt off until restore" {
    if (!enhanced or !parking_enabled) return error.SkipZigTest;
    const expect = std.testing.expect;
    // The park isolates an armed comparator, or finds none armed.
    for ([_]bool{ true, false }) |armed_before| {
        var state = window_state();
        var mac: TestMac = .{ .now = 10_000 };
        errdefer std.debug.print("armed before {}\n", .{armed_before});
        if (armed_before) {
            try std.testing.expectEqual(Reply.ok, window_call(&state, &mac, 15, 20_000, 1_000));
            try expect(mac.deadline != null and mac.deadline_interrupt);
        }
        _ = try state.park(&mac, mac.now + 10_000);
        try expect(!mac.deadline_interrupt);
        const arms = mac.deadline_arms;
        try std.testing.expectEqual(Reply.ok, window_call(&state, &mac, 15, 30_000, 1_000));
        try expect(mac.deadline_arms == arms + 1 and mac.deadline != null);
        // The isolation proof the shared reset and the restore read still holds.
        try expect(!mac.deadline_interrupt and mac.isolation_verified() and mac.park_retired());
        try state.resume_park(&mac);
        try expect(mac.deadline != null and mac.deadline_interrupt);
    }
}

test "step 3 a refused park leaves the arm of an ended window to the radio deadline" {
    if (!enhanced or !parking_enabled) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    var state = window_state();
    var mac: TestMac = .{ .now = 10_000 };
    const end = 10_000 + window_lead + 1_000;
    try equal(Reply.ok, window_call(&state, &mac, 15, 10_000 + window_lead, 1_000));
    mac.now = end - 50;
    mac.service = .{ .bits = .{ .rx_sfd = true } };
    state.dispatch_interrupt(&mac);
    mac.now = end;
    state.dispatch_interrupt(&mac);
    try std.testing.expect(state.window_arm() and mac.deadline == null);
    // The park settles the rejected frame, and is then refused.
    mac.service = .{ .bits = .{ .rx_abort = true }, .rx_reason = 6 };
    mac.park_refusals = 5;
    try std.testing.expectError(error.Busy, state.park(&mac, end + 10_000));
    try std.testing.expect(state.window_arm() and mac.deadline != null and mac.deadline_interrupt);
    state.dispatch_interrupt(&mac);
    try std.testing.expect(!state.window_arm());
    try equal(Phase.I, state.phase);
    try equal(@as(?u64, null), mac.deadline);
}

test "step 3 a timed diagnostic echo TX is Unsupported in every image" {
    try std.testing.expectEqual(@as(?Radio.Error, error.Unsupported), echo_refusal(true));
    // An untimed echo TX goes on to the checks `transmit` makes.
    try std.testing.expectEqual(@as(?Radio.Error, null), echo_refusal(false));
}

test "step 3 entropy in Q is admitted only if it ends before the far stage" {
    if (!enhanced or !entropy_enabled) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    for ([_]bool{ true, false }) |fits| {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, try timed_tx(&state, &mac, if (fits) 50_000 else 12_000, false));
        const reply = state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 1, .entropy = true } }, &event);
        errdefer std.debug.print("fits {}\n", .{fits});
        try equal(if (fits) Reply.ok else Reply{ .failure = error.Busy }, reply);
    }
}

test "step 3 a clock fault at admission refuses timed TX, receive_at and entropy in Q" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    const aborted: Reply = .{ .failure = error.Aborted };
    {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000, .clock_reads_left = 0 };
        try equal(aborted, try timed_tx(&state, &mac, 50_000, false));
        try std.testing.expect(state.extension().timed.queued == null);
        try equal(@as(?u64, null), mac.deadline);
    }
    {
        var state = window_state();
        var mac: TestMac = .{ .now = 10_000, .clock_reads_left = 0 };
        try equal(aborted, window_call(&state, &mac, 11, 20_000, 1_000));
        try equal(@as(?u64, null), mac.deadline);
    }
    if (entropy_enabled) {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, try timed_tx(&state, &mac, 50_000, false));
        mac.clock_reads_left = 0;
        try equal(aborted, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 1, .entropy = true } }, &event));
    }
}

/// The TX start and result the next polls deliver, and whether a fault came first.
const TxOutcome = struct { fault: bool = false, started: ?Radio.TxStarted = null, done: ?Radio.TxDone = null };

fn tx_outcome(state: *State, mac: *TestMac) TxOutcome {
    var outcome: TxOutcome = .{};
    var event: ?Radio.Event = null;
    while (outcome.done == null) {
        _ = state.dispatch(mac, &.{ .poll = .drain }, &event);
        switch (event orelse return outcome) {
            .fault => outcome.fault = true,
            .tx_started => |started| outcome.started = started,
            .tx_done => |done| outcome.done = done,
            else => {},
        }
        event = null;
    }
    return outcome;
}

test "a Q result's timestamp is null on the fault path and zero otherwise" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    // Q ended without a fault: no attempt, zero.
    for ([_]Call{ .sleep, .disable }) |call| {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, try timed_tx(&state, &mac, 50_000, false));
        try equal(Reply.ok, state.dispatch(&mac, &call, &event));
        const outcome = tx_outcome(&state, &mac);
        try equal(Radio.TxStatus.aborted, outcome.done.?.status);
        try equal(@as(?u64, 0), outcome.done.?.timestamp_us);
    }
    // Q ended by a fault that is not a clock fault: null.
    {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000, .isolated = false };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, try timed_tx(&state, &mac, 50_000, false));
        try equal(Reply{ .failure = error.HardwareFault }, state.dispatch(&mac, &.disable, &event));
        const outcome = tx_outcome(&state, &mac);
        try std.testing.expect(outcome.fault);
        try equal(@as(?u64, null), outcome.done.?.timestamp_us);
    }
    if (entropy_enabled) {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        var event: ?Radio.Event = null;
        try equal(Reply.ok, try timed_tx(&state, &mac, 50_000, false));
        try equal(Reply.ok, state.dispatch(&mac, &.{ .scan = .{ .channel = 11, .duration = 1, .entropy = true } }, &event));
        mac.service = .{ .bits = .{ .rx_abort = true }, .rx_reason = 1 };
        state.dispatch_interrupt(&mac);
        const outcome = tx_outcome(&state, &mac);
        try std.testing.expect(outcome.fault);
        try equal(Radio.TxStatus.failed, outcome.done.?.status);
        try equal(@as(?u64, null), outcome.done.?.timestamp_us);
    }
    // A timed T that missed before any SFD: zero.
    {
        var state = qualified_state();
        var mac: TestMac = .{ .now = 10_000 };
        try equal(Reply.ok, try timed_tx(&state, &mac, 5_000, false));
        const outcome = tx_outcome(&state, &mac);
        try equal(Radio.TxStatus.missed, outcome.done.?.status);
        try equal(@as(?u64, 0), outcome.done.?.timestamp_us);
    }
}

test "a security abort after an on-air attempt without a serviced SFD reports the end-based estimate" {
    if (!enhanced) return error.SkipZigTest;
    const equal = std.testing.expectEqual;
    for ([_]Evidence{
        .{ .bits = .{ .tx_abort = true, .tx_end = true }, .tx_reason = 19, .extended = .{ .tx_security_reason = 4 } },
        .{ .bits = .{ .tx_abort = true }, .tx_reason = 19, .extended = .{ .tx_security_reason = 4 }, .tx_on_air = true },
    }) |abort_evidence| {
        var state = qualified_state();
        try state.extension().security.keys.install(&step2_keys);
        var mac: TestMac = .{ .now = 10_000 };
        try equal(Reply.ok, try timed_secured_tx(&state, &mac, 20_000));
        timed_far_stage(&mac, &state, 20_000);
        try equal(Phase.T, state.phase);
        mac.now = 21_000;
        mac.service = abort_evidence;
        state.dispatch_interrupt(&mac);
        const outcome = tx_outcome(&state, &mac);
        const estimate: u64 = 21_000 - (1 + timed_secured_frame.len + Radio.fcs_len) * 32;
        try std.testing.expect(!outcome.fault);
        try equal(Radio.TxStatus.failed, outcome.done.?.status);
        try equal(@as(?u64, estimate), outcome.started.?.timestamp_us);
        try equal(@as(?u64, estimate), outcome.done.?.timestamp_us);
    }
}

/// A coex break of the TX on air, whose SFD was not serviced.
fn expect_break_estimate(state: *State, mac: *TestMac) !void {
    const equal = std.testing.expectEqual;
    var event: ?Radio.Event = null;
    try equal(Phase.T, state.phase);
    mac.now = 11_000;
    const broken: Evidence = .{ .bits = .{ .tx_abort = true }, .tx_reason = 18, .tx_on_air = true };
    mac.final = broken;
    mac.service = broken;
    try equal(Reply.ok, state.dispatch(mac, null, &event));
    const outcome = tx_outcome(state, mac);
    const estimate: u64 = 11_000 - (1 + timed_frame.len + Radio.fcs_len) * 32;
    try std.testing.expect(!outcome.fault);
    try equal(Radio.TxStatus.failed, outcome.done.?.status);
    try equal(@as(?u64, estimate), outcome.started.?.timestamp_us);
    try equal(@as(?u64, estimate), outcome.done.?.timestamp_us);
}

test "a coex break after an on-air attempt without a serviced SFD reports the end-based estimate" {
    if (!parking_enabled) return error.SkipZigTest;
    var state: State = .{ .installed = true, .phase = .I };
    var mac: TestMac = .{ .now = 10_000 };
    var event: ?Radio.Event = null;
    const len = try state.stage_tx(&timed_frame);
    try std.testing.expectEqual(Reply.ok, state.dispatch(&mac, &.{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } }, &event));
    try expect_break_estimate(&state, &mac);
}

test "a coex break of a timed TX on air without a serviced SFD reports the end-based estimate" {
    if (!parking_enabled or !enhanced) return error.SkipZigTest;
    var state = qualified_state();
    var mac: TestMac = .{ .now = 10_000 };
    try std.testing.expectEqual(Reply.ok, try timed_tx(&state, &mac, 10_000 + timed_direct_offset + timed_margin, false));
    try expect_break_estimate(&state, &mac);
}

test "a timed transmission queued from Sleep counts as awake" {
    if (!enhanced) return error.SkipZigTest;
    const t = std.testing;
    var state = qualified_state();
    var mac: TestMac = .{ .now = 10_000 };
    var event: ?Radio.Event = null;
    _ = state.dispatch(&mac, &.sleep, &event);
    try t.expectEqual(.asleep, state.activity());
    try t.expectEqual(Reply.ok, try timed_tx(&state, &mac, 1_010_000, false));
    try t.expect(state.extension().timed.queued != null);
    try t.expectEqual(.awake, state.activity());
}

test "activity counts work that the public state calls sleep" {
    const t = std.testing;
    var mac: TestMac = .{};
    var state: State = .{ .installed = true };
    try t.expectEqual(.off, state.activity());
    state.phase = .I;
    try t.expectEqual(.asleep, state.activity());
    var event: ?Radio.Event = null;
    try t.expectEqual(Reply.ok, state.dispatch(&mac, &.cca, &event));
    try t.expectEqual(.sleep, state.logical_state());
    try t.expectEqual(.awake, state.activity());
}
