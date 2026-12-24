//! Interrupt-driven nRF52840 IEEE 802.15.4 PHY and legacy MAC filtering.
//! Peripheral ownership and interrupt latency requirements are in the port README.
const std = @import("std");
const is_test = @import("builtin").is_test;
const microzig = @import("microzig");
const ble_enabled = microzig.options.hal.ble;
const hal = microzig.hal;
const coex_enabled = ble_enabled and microzig.options.hal.ieee802154;
const enhanced = microzig.options.hal.ieee802154_enhanced;
const mac = @import("ieee802154_enhanced.zig");
const codec = if (enhanced) microzig.drivers.ieee802154 else void;
const coex = @import("ieee802154_coex.zig");
const sdc = if (coex_enabled) @import("nrf_sdc") else struct {};
const ppi = hal.ppi;
const DriverChannel = if (coex_enabled) SlotChannel else ppi.Channel;
const phy = @import("ieee802154_phy.zig");
const header = @import("ieee802154_header.zig");
const SourceMatch = @import("ieee802154_src_match.zig").Table;
const Interface = microzig.drivers.base.IEEE802154_Radio;

const peripherals = microzig.chip.peripherals;
const radio = peripherals.RADIO;
const clock = peripherals.CLOCK;
const temp = peripherals.TEMP;
const timer = peripherals.TIMER3;
const rtc = peripherals.RTC0;
const rng = peripherals.RNG;
// PS v1.11 §6.20 and Nordic wait_until_radio_is_disabled. Keep waits
// finite independently of both peripheral clocks.
const transition_checks = 16_384;
// Provisional CPU spin for the design's 4 µs observation window.
// PS v1.11 §6.16 bounds PPI synchronization, not CC visibility.
const capture_checks = 32;
const producer_checks = 128;
const startup_checks = 1 << 21;
const timer3: hal.timer.Timer = .timer3;
const tx_sfd_capture: DriverChannel = @fromBackingInt(if (coex_enabled) 14 else 17);
const end_capture: DriverChannel = @fromBackingInt(if (coex_enabled) 15 else 18);
const ack_launch: DriverChannel = @fromBackingInt(if (coex_enabled) 16 else 19);
// Stopping a frame on air leases the ACK route, which is free by then.
const stop_task = &peripherals.EGU3.TASKS_TRIGGER[15];
const stop_event = &peripherals.EGU3.EVENTS_TRIGGERED[15];
const ack_launch_cc = 0;
// An owned RX close leases CC0 after ADDRESS, when RXREADY has already
// been captured and diagnostic RSSI is excluded. PS v1.11 §6.20 RADIO:
// allow a maximum frame, the END pipeline, and rounded-up ramp-down.
const retained_close_us = phy.sfd_to_frame_end_us(Interface.max_psdu_len) + phy.rx_end_delay_us + 1;
// IEEE 802.15.4 PPDU adds a four-octet preamble and one SFD octet
// before PHR/PSDU. Include the RX END pipeline and bounded ramp-down.
const settings_history_us = 5 * 2 * phy.symbol_us + retained_close_us;
// Setup headroom from the CC1 interrupt to the CC0 launch. The longest setup
// waits for a masked foreground call, then closes a reception whose frame ended
// meanwhile and delivers it. An instruction-level model of a ReleaseSmall image
// estimates 405 µs. The self-test reports the setup time of a launch without a
// reception.
const timed_launch_lead_us = 450;
// Ask for a normal coexistence slot close enough to cover commitment,
// without holding the radio for the entire time a TX can be pending.
const timed_grant_lead_us = 2_000;
const deadline_cc = 1;
const now_cc = 2;
const tx_sfd_cc = 3;
const end_cc = 4;
const temperature_cc = 5;

const io_timeout_us = 1_000;
const temperature_sample_us = 1_000_000;
// PS v1.11 §6.21, RNG Electrical Specification: typical t_RNG,START is
// 128 µs and t_RNG,BC is 120 µs. Allow 16 times their sum for each HAL restart.
const seed_byte_timeout_us = 16 * (128 + 120);
// IEEE 802.15.4-2006 symbol timing and MAC PIB defaults for the 2.4 GHz PHY.
const backoff_us = 20 * phy.symbol_us;
const ack_wait_us = 54 * phy.symbol_us;
// OpenThread radio.h refers to OPENTHREAD_CONFIG_MAC_DATA_POLL_TIMEOUT
// for RX after a pending Data Request ACK. The default is 100 ms.
const data_poll_wait_us = 100_000;
const ed_sample_us = 8 * phy.symbol_us;
// PS v1.11 §6.20 EDCNT holds the number of samples minus one.
const max_ed_samples = 1 << 21;
comptime {
    std.debug.assert(max_ed_samples == 1 << @bitSizeOf(@FieldType(@TypeOf(radio.EDCNT).underlying_type, "EDCNT")));
}
const event_capacity: usize = 16;
const max_frame_retries = 7;

pub const CcaMode = enum { energy, carrier, carrier_and_energy, carrier_or_energy, energy_test };

pub const CoexPriority = coex.Priority;
pub const CoexHfclk = coex.Hfclk;
pub const CoexStats = coex.Stats;
pub const coex_mask_max_us = coex.mask_max_us;

pub const Config = if (coex_enabled) CoexConfig else struct {
    channel: u8 = 11,
    rx_on_when_idle: bool = true,
    /// Exact dBm setting from the nRF52840 TXPOWER register.
    tx_power: i8 = 0,
    pan_id: u16 = 0xffff,
    short_address: u16 = 0xffff,
    /// Least significant octet first, as on the wire.
    extended_address: [8]u8 = @splat(0),
    promiscuous: bool = false,
    auto_ack: bool = true,
    cca_mode: CcaMode = .energy,
    cca_threshold: i8 = -75,
    min_be: u4 = 3,
    max_be: u4 = 5,
    clock_accuracy_ppm: if (enhanced) u8 else void = if (enhanced) 40 else {},
    /// Default until measured.
    clock_uncertainty_10us: if (enhanced) u8 else void = if (enhanced) 2 else {},
};

const CoexConfig = struct {
    channel: u8 = 11,
    rx_on_when_idle: bool = true,
    /// Exact dBm setting from the nRF52840 TXPOWER register.
    tx_power: i8 = 0,
    pan_id: u16 = 0xffff,
    short_address: u16 = 0xffff,
    /// Least significant octet first, as on the wire.
    extended_address: [8]u8 = @splat(0),
    promiscuous: bool = false,
    auto_ack: bool = true,
    cca_mode: CcaMode = .energy,
    cca_threshold: i8 = -75,
    min_be: u4 = 3,
    max_be: u4 = 5,
    coex_priority: CoexPriority = .ble_first,
    coex_hfclk: CoexHfclk = .xtal_guaranteed,
    csma_wait_for_slot: bool = true,
    t_defer_us: u32 = 100_000,
    clock_accuracy_ppm: if (enhanced) u8 else void = if (enhanced) 40 else {},
    /// Default until measured.
    clock_uncertainty_10us: if (enhanced) u8 else void = if (enhanced) 2 else {},
};

/// IEEE 802.15.4-2006 §6.9.7 energy level corresponding to a scan result in dBm.
pub const ed_level = phy.ed_level;

pub const Error = Interface.Error;

/// The device's EUI-64, first octet first: Nordic's company ID, then the low 40 bits of the factory
/// device ID. The same chip has this EUI-64 under nRF Connect (Zephyr's nrf5_get_eui64).
pub fn eui64() [8]u8 {
    const id = peripherals.FICR.DEVICEID;
    return encode_eui64(id[0].raw, id[1].raw);
}

fn encode_eui64(id0: u32, id1: u32) [8]u8 {
    var address: [8]u8 = .{ 0xf4, 0xce, 0x36 } ++ @as([5]u8, undefined);
    std.mem.writeInt(u32, address[3..7], id1, .little);
    address[7] = @truncate(id0);
    return address;
}

test "EUI-64 matches nRF Connect's byte order" {
    try std.testing.expectEqual([8]u8{ 0xf4, 0xce, 0x36, 0x88, 0x77, 0x66, 0x55, 0x44 }, encode_eui64(0x11223344, 0x55667788));
}

const Phase = enum {
    off,
    stopping,
    rx,
    auto_ack,
    backoff,
    tx_cca,
    tx,
    ack_rx,
    ack_drain,
    ed,
    cca,

    fn receiving(phase: Phase) bool {
        return phase == .rx;
    }

    fn first_tx_phase(csma_ca: bool, max_backoffs: u8) Phase {
        if (!csma_ca) return .tx;
        return if (max_backoffs == 0) .tx_cca else .backoff;
    }
};

const Operation = enum { idle, tx, ed, cca };

const EventReservation = struct {
    // null means no request. Zero means the terminal event is queued but unread.
    remaining: ?usize = null,

    fn reserve(self: *EventReservation, comptime operation: Operation, queued: usize, retries: u8) error{Busy}!void {
        const needed: usize = switch (operation) {
            .tx => 2 + @as(usize, retries),
            .ed, .cca => 1,
            else => @compileError("operation has no queued completion"),
        };
        if (self.remaining != null or queued + needed > event_capacity) return error.Busy;
        self.remaining = needed;
    }

    fn has_rx_space(self: EventReservation, queued: usize) bool {
        return queued < event_capacity - (self.remaining orelse 0);
    }

    fn queue_start(self: *EventReservation) void {
        const remaining = self.remaining orelse 0;
        std.debug.assert(remaining >= 2);
        self.remaining = remaining - 1;
    }

    fn queue_terminal(self: *EventReservation) void {
        std.debug.assert((self.remaining orelse 0) > 0);
        self.remaining = 0;
    }

    fn poll_terminal(self: *EventReservation) void {
        std.debug.assert(self.remaining == 0);
        self.remaining = null;
    }
};

const Frame = struct {
    data: [Interface.max_frame_len]u8 = undefined,
    len: u8,
    metadata: Interface.RxFrame,

    /// Copy a received frame into `slot` field by field. ReleaseSmall copies
    /// memory byte by byte, so assigning a built Frame would copy all of
    /// `data` again; this copies only the received bytes.
    fn store(slot: *?Frame, rx: *const Interface.RxFrame) void {
        slot.* = .{ .len = @intCast(rx.bytes.len), .metadata = rx.* };
        slot.*.?.metadata.bytes = &.{};
        @memcpy(slot.*.?.data[0..rx.bytes.len], rx.bytes);
    }

    /// Like `store`, from a Frame.
    fn copy_to(self: *const Frame, slot: *Frame) void {
        slot.len = self.len;
        slot.metadata = self.metadata;
        @memcpy(slot.data[0..self.len], self.data[0..self.len]);
    }

    fn settle_ack(self: *Frame, sent: bool) void {
        self.metadata.ack_sent = sent;
        if (!sent) self.metadata.acked_with_frame_pending = false;
    }

    fn view(self: *const Frame) Interface.RxFrame {
        var result = self.metadata;
        result.bytes = self.data[0..self.len];
        return result;
    }
};

/// Holds no frame: a result is queued before the next RX arm, and copying a
/// frame's storage takes long enough to miss the start of an answer.
const Queued = union(enum) {
    /// The frame is in `Radio.rx_frames`, at the event's index.
    rx,
    rx_error: Interface.RxError,
    tx_started: Interface.TxStarted,
    /// `acked`: the ACK is in `Tx.earned_ack`. The reservation keeps a new
    /// request from replacing it before this event is polled.
    tx_done: struct { status: Interface.TxStatus, timestamp: ?u64, acked: bool },
    ed_done: Error!i8,
    cca_done: Error!bool,
};

const Tx = struct {
    bytes: [Interface.max_frame_len]u8 = undefined,
    len: u8,
    sequence: ?u8,
    possible_data_request: bool,
    allow_poll_response: bool = true,
    channel: u8,
    power: ?i8,
    csma_ca: bool,
    max_backoffs: u8,
    retries_left: u8,
    backoffs: u8 = 0,
    be: u4 = 0,
    on_air_end: u32 = 0,
    timestamp: ?u64 = 0,
    attempts: u16 = 0,
    earned_terminal: ?Interface.TxStatus = null,
    // The verified sender ACK that goes with an earned acked terminal.
    earned_ack: ?Frame = null,
    receive_after: if (enhanced) bool else void = if (enhanced) false else {},
    preserve_pre_air_rx: if (enhanced) bool else void = if (enhanced) false else {},
    plan: if (enhanced) mac.TxPlan else void = if (enhanced) .{} else {},

    fn charge_busy(self: *Tx, max_be: u4) bool {
        self.backoffs += 1;
        self.be = @min(self.be + 1, max_be);
        return self.backoffs <= self.max_backoffs;
    }

    fn retry(self: *Tx) bool {
        if (self.sequence == null or self.retries_left == 0) return false;
        self.retries_left -= 1;
        return true;
    }
};

const TxAttempt = struct {
    launched: bool = false,
    reported: bool = false,
    // Whether the SFD is proven to have ended before the radio stopped.
    stop: enum { none, unproven, proven } = .none,
    // A capture that could have proven it failed.
    capture_missing: bool = false,
    crypto_ok: if (enhanced) bool else void = if (enhanced) true else {},

    const Latches = struct { address: bool = false, phy_end: bool = false };
    const Marker = enum { address, phy_end };

    fn marker(self: TxAttempt, latches: Latches) ?Marker {
        if (!self.launched or self.reported) return null;
        if (latches.address and self.stop != .unproven) return .address;
        if (latches.phy_end) return .phy_end;
        return null;
    }
};

const PollResponse = struct {
    channel: u8,
    // Anchor the deadline at the captured ACK END. A response's captured
    // ADDRESS must precede this tick, even if its END arrives later.
    end_deadline: u32,

    fn after_ack(channel: u8, ack_end: u32, rx_on_when_idle: bool, possible_data_request: bool, ack_fcf: u8) ?PollResponse {
        if (rx_on_when_idle or !possible_data_request or ack_fcf & 0x10 == 0) return null;
        return .{ .channel = channel, .end_deadline = ack_end +% data_poll_wait_us };
    }

    fn due(self: PollResponse, tick: u32) bool {
        return phy.tick_reached(tick, self.end_deadline);
    }

    fn includes_address(self: PollResponse, address: u32) bool {
        return !self.due(address);
    }
};

const RxSettings = struct {
    config: Config,
    pan_coordinator: bool = false,
    deliver_bad_fcs: bool = false,
    sources: SourceMatch = .{},
    addresses: if (enhanced) struct {
        alternate: ?u16 = null,
        accept_unaddressed: bool = false,
    } else void = if (enhanced) .{} else {},

    const Ack = struct {
        sequence: u8,
        pending: bool,
        power: i8,
        enhanced_ack: if (enhanced) bool else void = if (enhanced) false else {},
    };
    const Disposition = union(enum) {
        reject,
        accept,
        ack: Ack,
    };

    fn classify(self: *const RxSettings, bytes: []const u8, fcs_ok: bool, ack_allowed: bool) Disposition {
        if (!fcs_ok) return if (self.deliver_bad_fcs) .accept else .reject;
        if (self.config.promiscuous) return .accept;
        if (enhanced and self.uses_enhanced_filter(bytes)) {
            var parsed: codec.frame.Header = undefined;
            return self.classify_enhanced(bytes, ack_allowed, &parsed);
        }
        const h = header.parse(bytes) catch return .reject;
        return switch (h.filter(
            self.config.pan_id,
            if (enhanced and h.destination.len == 2 and
                self.addresses.alternate == std.mem.readInt(u16, h.destination[0..2], .little))
                self.addresses.alternate.?
            else
                self.config.short_address,
            &self.config.extended_address,
            ack_allowed and self.config.auto_ack,
            self.pan_coordinator,
        )) {
            .reject => .reject,
            .accept => .accept,
            .ack => .{ .ack = .{
                .sequence = h.sequence,
                .pending = self.sources.frame_pending(h, bytes),
                .power = self.config.tx_power,
            } },
        };
    }

    fn uses_enhanced_filter(self: *const RxSettings, bytes: []const u8) bool {
        return self.addresses.accept_unaddressed or (bytes.len >= 2 and bytes[1] & 0x30 == 0x20);
    }

    fn classify_enhanced(self: *const RxSettings, bytes: []const u8, ack_allowed: bool, parsed: *codec.frame.Header) Disposition {
        codec.frame.parse_into(bytes, parsed) catch return .reject;
        return switch (codec.frame.filter_header(parsed, &.{
            .pan = self.config.pan_id,
            .short = self.config.short_address,
            .extended = self.config.extended_address,
            .alternate_short = self.addresses.alternate,
            .accept_unaddressed = self.addresses.accept_unaddressed,
            .pan_coordinator = self.pan_coordinator,
            .auto_ack = ack_allowed and self.config.auto_ack,
        })) {
            .reject => .reject,
            .accept => .accept,
            .ack => .{ .ack = .{
                .sequence = parsed.sequence.?,
                .pending = codec.frame.frame_pending(parsed, bytes, self.sources.enabled, self.sources.contains(parsed.source)),
                .power = self.config.tx_power,
                .enhanced_ack = parsed.version == 2,
            } },
        };
    }
};

// One snapshot per distinct cutover tick. Extra back-to-back writes
// use bounded backpressure rather than evicting a live generation.
const RxSettingsVersions = struct {
    const capacity = 8;
    const Entry = struct { tick: u32, settings: RxSettings };

    entries: [capacity]Entry = undefined,
    oldest: usize = 0,
    count: usize = 1,
    staged: if (coex_enabled) void else RxSettings = undefined,

    fn init(settings: RxSettings) RxSettingsVersions {
        var self: RxSettingsVersions = .{};
        self.entries[0] = .{ .tick = 0, .settings = settings };
        return self;
    }

    fn index(self: *const RxSettingsVersions, offset: usize) usize {
        return (self.oldest + offset) % capacity;
    }

    fn current(self: *const RxSettingsVersions) *const RxSettings {
        return &self.entries[self.index(self.count - 1)].settings;
    }

    fn at_end(self: *const RxSettingsVersions, end: u32, prime: u32) *const RxSettings {
        var offset = self.count - 1;
        while (offset != 0 and self.entries[self.index(offset)].tick -% prime > end -% prime)
            offset -= 1;
        return &self.entries[self.index(offset)].settings;
    }

    fn edit(self: *RxSettingsVersions) *RxSettings {
        self.staged = self.current().*;
        return &self.staged;
    }

    fn reset_arm(self: *RxSettingsVersions, tick: u32) void {
        self.oldest = self.index(self.count - 1);
        self.count = 1;
        self.entries[self.oldest].tick = tick;
    }

    fn has_room(self: *const RxSettingsVersions, tick: u32) bool {
        return self.count < capacity or self.entries[self.index(self.count - 1)].tick == tick;
    }

    fn publish(self: *RxSettingsVersions, tick: u32) void {
        std.debug.assert(self.has_room(tick));
        if (self.entries[self.index(self.count - 1)].tick != tick) self.count += 1;
        self.entries[self.index(self.count - 1)] = .{ .tick = tick, .settings = self.staged };
    }
};

const timer0 = if (coex_enabled) peripherals.TIMER0 else void;
const slot_margin_cc = 0;
const slot_extend_cc = 1;
const slot_kick_cc = 2;
const slot_now_cc = 3;
const slot_ppi_mask = 0x0001_c000;

const SlotChannel = enum(u5) {
    _,

    fn bit(ch: SlotChannel) u32 {
        return @as(u32, 1) << @backingInt(ch);
    }

    fn enabled(ch: SlotChannel) bool {
        if (is_test) return @as(ppi.Channel, @fromBackingInt(@backingInt(ch))).enabled();
        return peripherals.PPI.CHEN.raw & ch.bit() != 0;
    }

    fn enable(ch: SlotChannel) void {
        if (is_test) return @as(ppi.Channel, @fromBackingInt(@backingInt(ch))).enable();
        peripherals.PPI.CHENSET.write_raw(ch.bit());
    }

    fn disable(ch: SlotChannel) void {
        if (is_test) return @as(ppi.Channel, @fromBackingInt(@backingInt(ch))).disable();
        peripherals.PPI.CHENCLR.write_raw(ch.bit());
    }

    fn connect(ch: SlotChannel, event: *volatile anyopaque, task: *volatile anyopaque, fork: ?*volatile anyopaque) error{FixedChannel}!void {
        if (is_test) return @as(ppi.Channel, @fromBackingInt(@backingInt(ch))).connect(event, task, fork);
        const index = @backingInt(ch);
        peripherals.PPI.CH[index].EEP.write(.{ .EEP = @intFromPtr(event) });
        peripherals.PPI.CH[index].TEP.write(.{ .TEP = @intFromPtr(task) });
        peripherals.PPI.FORK[index].TEP.write(.{ .TEP = if (fork) |endpoint| @intFromPtr(endpoint) else 0 });
    }
};

const Slot = struct {
    session: coex.Session = .{},
    id: sdc.mpsl_timeslot_session_id_t = undefined,
    request: sdc.mpsl_timeslot_request_t = undefined,
    response: sdc.mpsl_timeslot_signal_return_param_t = std.mem.zeroes(sdc.mpsl_timeslot_signal_return_param_t),
    none_response: sdc.mpsl_timeslot_signal_return_param_t = std.mem.zeroes(sdc.mpsl_timeslot_signal_return_param_t),
    timing: coex.Timing = .{},
    generation: u32 = 0,
    requested_at: u64 = 0,
    blocked_received_at: u64 = 0,
    cancelled_received_at: u64 = 0,
    requested_csma_generation: ?u32 = null,
    requested_high_generation: ?u32 = null,
    flags: u32 = 0,
    idle_before_denial: bool = false,
    lp_wake: bool = false,
    wake_req: bool = false,

    count: u32 = 0,
    mask_started_at: ?u32 = null,
    outer_basepri: u32 = 0,
    outer_mask_site: coex.MaskSite = .timer_interrupt,
    start_pending: bool = false,
    end_pending: bool = false,
    exit_work: enum { none, start, teardown, torn_down } = .none,
    timer_deferred: bool = false,
    action: coex.Action = .none,
    compare_armed_at: [3]?u32 = @splat(null),
    extension: ?coex.Extension = null,
    extension_refused: bool = false,
    idle_extension_us: u32 = coex.idle_us,
    withhold_ack: bool = false,
    radio_dispatch: bool = false,
    h10_fault: bool = false,
    extension_granted: bool = false,
    procedure_denied: bool = false,
    // A denied attempt can draw a zero backoff. Its next attempt waits until this
    // mask hold or callback ends, so that a run of denials cannot extend one hold.
    denied_in_hold: bool = false,
    extension_finished_at: u32 = 0,
    armed: bool = false,
    withdrawing: bool = false,
    wanted: bool = false,
    listening: bool = false,
    need: u32 = 0,
    servicing: bool = false,
    continuation: Phase = .off,
    waiting_for_procedure: bool = false,
    request_after: ?u32 = null,
    defer_at: ?u32 = null,
    defer_interval: u32 = 0,
    operation_generation: u32 = 0,
    high_requested: bool = false,
    clock_held: bool = false,
    temp_due: u64 = 0,
    age_limit_us: u32 = coex.rc_age_limit_us,
    rssi_intent: ?struct { channel: u8, expiry: u32, interval: u32 } = null,
    rssi_cache: ?struct { channel: u8, value: i8 } = null,
    rssi_timed_out: bool = false,
    rssi_sample_at: ?u32 = null,
    ed_peak: i8 = -128,
    stats: coex.Stats = .{},

    fn read_timing(self: *const Slot) coex.Timing {
        while (true) {
            const gen = @atomicLoad(u32, &self.generation, .acquire);
            const timing = @as(*const volatile coex.Timing, &self.timing).*;
            if (gen == @atomicLoad(u32, &self.generation, .acquire)) return timing;
        }
    }

    fn wake(self: *Slot) void {
        @atomicStore(bool, &self.wake_req, true, .release);
        microzig.cpu.interrupt.set_pending(.TIMER3);
    }

    fn kick(self: *Slot, action: coex.Action) bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!self.session.get().inside() or !action.supersedes(self.action)) return false;
        self.action = action;
        const now = slot_now();
        slot_arm_compare(self, slot_kick_cc, now +% coex.kick_us);
        self.stats.longest_kick_us = @max(self.stats.longest_kick_us, self.compare_armed_at[slot_kick_cc].? -% now);
        return true;
    }

    fn record_timer_entry(self: *Slot, sample: coex.TimerEntry) void {
        if (sample.source == .armed) {
            const elapsed = sample.entry_delay_us();
            if (self.stats.longest_timer_entry == null or elapsed > self.stats.longest_timer_entry_us) {
                self.stats.longest_timer_entry_us = elapsed;
                self.stats.longest_timer_entry = sample;
            }
        } else {
            const peak = if (sample.source == .ambiguous_after_entry)
                &self.stats.longest_ambiguous_timer_entry
            else
                &self.stats.longest_stale_timer_entry;
            if (peak.* == null or sample.entry_at_us > peak.*.?.entry_at_us) peak.* = sample;
        }
    }

    fn resume_timer(self: *Slot, quarantined: bool) void {
        if (!self.timer_deferred) return;
        self.timer_deferred = false;
        if (quarantined) return;
        microzig.cpu.interrupt.enable(.TIMER3);
        microzig.cpu.interrupt.set_pending(.TIMER3);
    }
};

fn slot_now() u32 {
    timer0.TASKS_CAPTURE[slot_now_cc].write_raw(1);
    return timer0.CC[slot_now_cc].raw;
}

fn thread_mode() bool {
    if (is_test) return !sdc.fake.handler;
    const ipsr = asm volatile ("mrs %[value], ipsr"
        : [value] "=r" (-> u32),
    );
    return ipsr == 0;
}

fn context_can_progress() bool {
    return microzig.cpu.interrupt.globally_enabled();
}

fn coex_check_context() void {
    if (!context_can_progress()) hal.ble.coex_reset_chip();
}

fn coex_pump() void {
    coex_check_context();
    if (thread_mode()) {
        hal.ble.service();
        if (is_test) coex_service();
    }
}

inline fn barrier() void {
    if (!is_test) asm volatile ("dsb\nisb" ::: .{ .memory = true });
}

inline fn raise_driver_priority() u32 {
    if (is_test) {
        const prior = sdc.fake.basepri;
        sdc.fake.basepri = 32;
        return prior;
    }
    return asm volatile (
        \\ mrs %[old], basepri
        \\ msr basepri_max, %[mask]
        \\ dsb
        \\ isb
        : [old] "=&r" (-> u32),
        : [mask] "r" (@as(u32, 1 << (8 - microzig.chip.properties.interrupt_priority_bits.?))),
        : .{ .memory = true });
}

inline fn restore_driver_priority(basepri: u32) void {
    if (is_test) {
        sdc.fake.basepri = basepri;
        return;
    }
    asm volatile ("msr basepri, %[old]\nisb"
        :
        : [old] "r" (basepri),
        : .{ .memory = true });
}

const DriverMask = if (coex_enabled) CoexMask else @TypeOf(microzig.interrupt.enter_critical_section());

const CoexMask = struct {
    basepri: u32,
    radio_owner: ?*Radio,
    site: coex.MaskSite,
    service_on_leave: bool = false,

    fn take(site: coex.MaskSite) ?CoexMask {
        const irq = microzig.cpu.interrupt;
        for (0..coex.spin_checks(coex.xtal_age_limit_us + coex.margin_us)) |_| {
            const cs = microzig.interrupt.enter_critical_section();
            const self = owner;
            if (self) |r| {
                const slot = r.coexistence();
                if (slot.count == 0 and slot.session.get() == .granted and
                    coex.remaining(Radio.counter_now(), slot.read_timing().margin) < coex.mask_max_us)
                {
                    if (site == .timer_interrupt) {
                        irq.disable(.TIMER3);
                        barrier();
                        slot.timer_deferred = true;
                        slot.stats.timer_deferred +|= 1;
                        cs.leave();
                        return null;
                    }
                    slot.stats.entry_waits +|= 1;
                    cs.leave();
                    continue;
                }
                if (slot.count == 0) {
                    slot.mask_started_at = if (r.enabled) Radio.counter_now() else null;
                    if (slot.armed and slot.session.get().inside()) {
                        irq.disable(.RADIO);
                        barrier();
                    }
                }
                slot.count += 1;
            }
            const basepri = raise_driver_priority();
            if (self) |r| if (r.coexistence().count == 1) {
                r.coexistence().outer_basepri = basepri;
                r.coexistence().outer_mask_site = site;
            };
            cs.leave();
            return .{
                .basepri = basepri,
                .radio_owner = self,
                .site = site,
            };
        }
        hal.ble.coex_reset_chip();
    }

    fn record_hold(mask: CoexMask, slot: *Slot) void {
        if (slot.exit_work != .none or !slot.session.get().inside()) return;
        const start = slot.mask_started_at orelse return;
        const elapsed = Radio.counter_now() -% start;
        if (slot.stats.longest_mask_site == null or elapsed > slot.stats.longest_mask_us) {
            slot.stats.longest_mask_us = elapsed;
            slot.stats.longest_mask_site = mask.site;
        }
    }

    fn leave(mask: CoexMask) void {
        const irq = microzig.cpu.interrupt;
        while (true) {
            const cs = microzig.interrupt.enter_critical_section();
            if (mask.radio_owner) |self| {
                const slot = self.coexistence();
                if (slot.count == 1) {
                    const end = slot.end_pending and slot.session.get().inside() and slot.exit_work != .torn_down;
                    const start = slot.start_pending and slot.session.get() == .granted;
                    slot.end_pending = false;
                    slot.start_pending = false;
                    if (end or start) {
                        mask.record_hold(slot);
                        slot.exit_work = if (end) .teardown else .start;
                        if (end) slot.session.set(.ending);
                        cs.leave();
                        if (end) {
                            self.coex_teardown();
                            slot.exit_work = .torn_down;
                            _ = slot.kick(.end);
                        } else {
                            self.coex_start_work();
                        }
                        continue;
                    }
                    mask.record_hold(slot);
                    slot.denied_in_hold = false;
                    if (slot.session.get() == .granted and slot.armed) irq.enable(.RADIO);
                    if (slot.exit_work != .torn_down or !slot.session.get().inside())
                        slot.exit_work = .none;
                }
                slot.count -= 1;
            }
            restore_driver_priority(mask.basepri);
            cs.leave();
            if (mask.service_on_leave) {
                if (mask.radio_owner) |self| {
                    if (self.coexistence().wanted and self.coexistence().session.get().waiting()) coex_service();
                }
            }
            return;
        }
    }
};

inline fn driver_mask(comptime site: coex.MaskSite, comptime pump: bool) DriverMask {
    if (!coex_enabled) return microzig.interrupt.enter_critical_section();
    if (pump) coex_pump() else coex_check_context();
    var mask = CoexMask.take(site).?;
    mask.service_on_leave = pump and thread_mode();
    return mask;
}

inline fn pend_dispatch() void {
    microzig.cpu.interrupt.set_pending(if (coex_enabled) .TIMER3 else .RADIO);
}

pub fn coex_low_priority_wake() void {
    if (owner) |self| if (@atomicLoad(bool, &self.coexistence().lp_wake, .acquire)) self.coexistence().wake();
}

fn slot_signal(id: sdc.mpsl_timeslot_session_id_t, signal: u32) callconv(.c) [*c]sdc.mpsl_timeslot_signal_return_param_t {
    // Session close is observed before the stationary owner is unpublished.
    const self = owner orelse hal.ble.coex_reset_chip();
    const slot = self.coexistence();
    if (id != slot.id) {
        if (signal == sdc.MPSL_TIMESLOT_SIGNAL_START) hal.ble.coex_reset_chip();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        slot.stats.stale_signals +|= 1;
        return &slot.none_response;
    }
    switch (signal) {
        sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED,
        sdc.MPSL_TIMESLOT_SIGNAL_CANCELLED,
        sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE,
        sdc.MPSL_TIMESLOT_SIGNAL_SESSION_CLOSED,
        => {
            const flags = @atomicLoad(u32, &slot.flags, .acquire);
            const bit = @as(u32, 1) << @as(u5, @intCast(signal));
            // These callbacks and their consumer run in the foreground.
            // Preserve the first receipt while duplicate signals coalesce.
            if (flags & bit == 0) switch (signal) {
                sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED => slot.blocked_received_at = hal.time.get_time_since_boot().to_us(),
                sdc.MPSL_TIMESLOT_SIGNAL_CANCELLED => slot.cancelled_received_at = hal.time.get_time_since_boot().to_us(),
                sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE => if (flags & ((1 << sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED) |
                    (1 << sdc.MPSL_TIMESLOT_SIGNAL_CANCELLED)) == 0)
                {
                    slot.idle_before_denial = true;
                },
                else => {},
            };
            _ = @atomicRmw(u32, &slot.flags, .Or, bit, .release);
            // A priority-0 callback can preempt this one. Return permanent
            // NONE storage so its EXTEND or END cannot escape here.
            return &slot.none_response;
        },
        else => {},
    }
    slot.response.callback_action = sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE;
    defer if (slot.count == 0) {
        slot.denied_in_hold = false;
    };
    switch (signal) {
        sdc.MPSL_TIMESLOT_SIGNAL_START => self.coex_start_signal(),
        sdc.MPSL_TIMESLOT_SIGNAL_TIMER0 => if (slot.session.get().inside()) self.coex_timer0_signal(),
        sdc.MPSL_TIMESLOT_SIGNAL_RADIO => if (slot.session.get() == .granted and slot.armed) self.coex_radio_signal(),
        sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_SUCCEEDED => self.coex_extension_signal(true),
        sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED => self.coex_extension_signal(false),
        sdc.MPSL_TIMESLOT_SIGNAL_INVALID_RETURN => hal.ble.coex_reset_chip(),
        sdc.MPSL_TIMESLOT_SIGNAL_OVERSTAYED => {}, // MPSL asserts on return.
        else => slot.stats.stale_signals +|= 1,
    }
    return &slot.response;
}

fn slot_arm_compare(slot: *Slot, comptime cc: u2, tick: u32) void {
    const bit = @as(u32, 1) << (16 + @as(u5, cc));
    timer0.INTENCLR.write_raw(bit);
    timer0.CC[cc].write_raw(tick);
    timer0.EVENTS_COMPARE[cc].write_raw(0);
    _ = timer0.EVENTS_COMPARE[cc].raw;
    const now = slot_now();
    // The bounded rewrite runs at priority 0 or under the kick's PRIMASK.
    if (phy.tick_reached(now, tick) and timer0.EVENTS_COMPARE[cc].raw == 0)
        timer0.CC[cc].write_raw(now +% coex.kick_us);
    slot.compare_armed_at[cc] = now;
    timer0.INTENSET.write_raw(bit);
}

fn slot_disarm_compares() void {
    timer0.INTENCLR.write_raw(0x000f_0000);
    inline for (0..4) |cc| timer0.EVENTS_COMPARE[cc].write_raw(0);
    if (timer0.INTENSET.raw & 0x000f_0000 != 0) hal.ble.coex_reset_chip();
}

pub fn coex_service() void {
    if (!thread_mode()) return;
    const self = owner orelse return;
    const slot = self.coexistence();
    if (slot.servicing) return;
    slot.servicing = true;
    defer slot.servicing = false;

    const flags = @atomicRmw(u32, &slot.flags, .Xchg, 0, .acquire);
    if (flags == 0 and slot.session.get() == .closed and !slot.clock_held) return;
    var request_phase: ?coex.Phase = null;
    const sample_temperature = self.enabled and hal.time.get_time_since_boot().to_us() >= slot.temp_due;
    if (flags == 0 and !sample_temperature and slot.session.get() == .granted and
        !@atomicLoad(bool, &slot.procedure_denied, .acquire)) return;
    const temperature = if (sample_temperature) hal.ble.temperature() catch hal.ble.coex_reset_chip() else null;
    {
        const mask = CoexMask.take(.scheduler_service).?;
        defer mask.leave();
        if (temperature) |q| {
            self.adjustment = temperature_adjustment(q);
            slot.temp_due = hal.time.get_time_since_boot().to_us() +| temperature_sample_us;
        }
        if (flags & (1 << sdc.MPSL_TIMESLOT_SIGNAL_SESSION_CLOSED) != 0) self.coex_closed();
        const now = if (self.enabled) Radio.counter_now() else self.public_tick;
        self.coex_request_signal(flags, now);
        if (self.enabled) {
            self.coex_apply_denial();
            if (!self.coex_defer_radio_decision()) self.coex_agenda(now);
            request_phase = self.coex_prepare_request(now);
        }
    }
    self.coex_release_clock();
    const waiting = request_phase orelse return;
    const high_generation = slot.requested_high_generation;
    const high = slot.request.params.earliest.priority == sdc.MPSL_TIMESLOT_PRIORITY_HIGH;
    slot.requested_at = hal.time.get_time_since_boot().to_us();
    const rc = sdc.mpsl_timeslot_request(slot.id, &slot.request);
    if (is_test) sdc.after_request();
    switch (coex.request_result(rc, -sdc.NRF_EAGAIN, -sdc.NRF_ENOENT)) {
        .accepted => if (high) {
            const mask = CoexMask.take(.scheduler_high_accepted).?;
            defer mask.leave();
            slot.stats.escalations +|= 1;
            if (self.operation != .idle and slot.operation_generation == high_generation)
                slot.high_requested = true;
        },
        .retry => {
            const mask = CoexMask.take(.scheduler_retry).?;
            defer mask.leave();
            if (slot.session.replace(.requested, waiting)) {
                slot.stats.request_eagain +|= 1;
                slot.request_after = Radio.counter_now() +% coex.reblock_us;
                @atomicStore(bool, &slot.lp_wake, false, .release);
                self.coex_arm_agenda();
            }
        },
        .closed => {
            const mask = CoexMask.take(.scheduler_closed).?;
            defer mask.leave();
            self.coex_closed();
        },
        .reset => hal.ble.coex_reset_chip(),
    }
    self.coex_release_clock();
}

const RxHandoff = struct {
    channel: u8,
    request: ?u64,
};

const Measurement = union(enum) { energy: i8, cca: bool };

var owner: ?*Radio = null;

const FaultReceive = struct { channel: u8, from_poll: bool };

// Ordinary listening intent. An armed frame retains its own channel and
// request identity in RxHandoff; a poll or timed window owns its own RX arm.
const ReceiveIntent = struct {
    channel: u8,
    target: union(enum) {
        none: enum { quiet, closing },
        one_shot: u64,
        // An explicit Receive can still have an identity when idle RX is on.
        continuous: ?u64,
    } = .{ .none = .quiet },
    /// An explicit Receive accepted while a poll response owns the receiver.
    after_poll: ?u8 = null,
    from_poll: bool = false,

    fn init(channel: u8, idle_rx: bool) ReceiveIntent {
        return .{ .channel = channel, .target = if (idle_rx) .{ .continuous = null } else .{ .none = .quiet } };
    }

    fn listens(self: *const ReceiveIntent) bool {
        return self.target != .none;
    }

    fn request(self: *const ReceiveIntent) ?u64 {
        return switch (self.target) {
            .none => null,
            .one_shot => |id| id,
            .continuous => |id| id,
        };
    }

    fn set_request(self: *ReceiveIntent, id: ?u64) void {
        self.from_poll = false;
        self.target = if (self.target == .continuous)
            .{ .continuous = id }
        else if (id) |token|
            .{ .one_shot = token }
        else
            .{ .none = .quiet };
    }

    fn clear_request(self: *ReceiveIntent) void {
        self.set_request(null);
    }

    fn continuous(self: *ReceiveIntent) void {
        const id = self.request();
        self.target = .{ .continuous = id };
    }

    fn retire(self: *ReceiveIntent) void {
        self.target = .{ .none = .quiet };
        self.after_poll = null;
        self.from_poll = false;
    }

    fn close(self: *ReceiveIntent) void {
        self.retire();
        self.target = .{ .none = .closing };
    }

    fn cancel_close(self: *ReceiveIntent) void {
        if (self.target == .none) self.target.none = .quiet;
    }

    fn take_close(self: *ReceiveIntent) bool {
        if (self.target != .none or self.target.none != .closing) return false;
        self.target.none = .quiet;
        return true;
    }

    fn for_recovery(self: *const ReceiveIntent) ?FaultReceive {
        if (self.after_poll) |channel| return .{ .channel = channel, .from_poll = true };
        return if (self.listens()) .{ .channel = self.channel, .from_poll = self.from_poll } else null;
    }
};

/// Stationary caller-owned storage. Serialize foreground calls and keep RADIO,
/// TIMER3 and PPI 17–19 (14–16 when hal.ble is also enabled) available until deinit.
/// Without hal.ble, the TIMER3 IRQ samples TEMP for anomaly 153 and RNG seeds the handle
/// during init. With hal.ble, init seeds from the BLE entropy pool and the foreground slot
/// pump samples temperature through hal.ble.temperature().
pub const Radio = struct {
    rx_settings: RxSettingsVersions,
    enabled: bool = false,
    next_request: u64 = 0,
    arm_request: ?u64 = null,
    poll_response: ?PollResponse = null,

    phase: Phase = .off,
    after_stop: Phase = .off,
    after_auto_ack: ?Phase = null,
    stopped_phase: Phase = .off,
    stopping_rx: ?RxHandoff = null,
    close: ?Close = null,
    close_wait_failed: bool = false,
    ramped: bool = false,
    backoff_listening: bool = false,
    backoff_tick: ?u32 = null,
    operation: Operation = .idle,
    deadline: ?u32 = null,
    fault: ?Interface.Fault = null,
    quarantined: bool = false,
    public_time: u64 = 0,
    public_tick: u32 = 0,
    progress_rtc: u24 = 0,
    // CC5 serves the coexistence agenda or standalone TEMP sampling.
    // Keep the standalone field layout to preserve its firmware bytes.
    temp_deadline: if (coex_enabled) Slot else ?u32 = if (coex_enabled) .{} else null,
    temp_started: bool = false,
    rx_reserved: bool = false,
    rx_settled: bool = false,
    capture_prime: u32 = 0,
    captures: [3]Capture = @splat(.unread),
    address_established: bool = false,
    rx_ready_tick: ?u32 = null,
    measurement_origin: ?u32 = null,
    measurement_result: ?Measurement = null,
    housekeeping: bool = false,
    overrun_before: usize = 0,
    receive_intent: ReceiveIntent,
    adjustment: i8,
    random: std.Random.DefaultPrng,

    packet: [1 + Interface.max_psdu_len]u8 align(4) = undefined,
    tx: Tx = undefined,
    tx_attempt: TxAttempt = .{},
    pending_rx: ?Frame = null,
    pending_rx_request: ?u64 = null,
    fault_receive: ?FaultReceive = null,
    rx_replacement: ?Phase = null,
    resolve_first_result: ?usize = null,
    staged_tx_start: ?u64 = null,
    measurement_channel: u8 = 11,
    cca_state: Interface.State = .sleep,
    ed_samples: u32 = 0,

    queue: [event_capacity]Queued = undefined,
    rx_frames: [event_capacity]Frame = undefined,
    read_index: usize = 0,
    queued: usize = 0,
    reservation: EventReservation = .{},
    overrun: u32 = 0,
    // Nordic m_no_rx_buffer_notified: set when a buffer-missing arm reports
    // overrun, cleared when poll frees a FIFO slot.
    starved_reported: bool = false,
    // Keep the exact legacy field list. Auto layout can reorder equal-alignment
    // fields even when an added field occupies zero bytes.
    delivered: if (enhanced) EnhancedStorage else Frame = if (enhanced) .{} else undefined,
    notify: ?Interface.Notify = null,
    notify_pending: bool = false,

    const Window = struct { channel: u8, start: u64, end: u64 };
    const TimedTx = struct {
        sfd: u64,
        /// Null while the existing RX or ACK owns the radio.
        launch: ?u32 = null,
        /// True only while CC0 can deliver the hardware launch task.
        route: bool = false,
        coex_requested: bool = false,
        keep_window: bool = false,
    };

    const EnhancedStorage = struct {
        timed_tx: ?TimedTx = null,
        window: ?Window = null,
        next_window: ?Window = null,
        window_arm: ?Window = null,
        window_cutoff: ?u32 = null,
        housekeeping_at: ?u32 = null,

        frame: Frame = undefined,
        header: [Interface.max_frame_len]u8 = undefined,
        mac_state: mac.State = .{},
        crypto_test_fail: if (is_test) bool else void = if (is_test) false else {},
        crypto_test_hook: if (is_test) ?*const fn (*Radio, bool) void else void = if (is_test) null else {},
        ack_build_test_hook: if (is_test) ?*const fn (*Radio) void else void = if (is_test) null else {},
    };

    /// Initialize disabled. Call enable on the returned interface before use.
    /// `self` must be stationary: init installs it as the RADIO owner before
    /// verifying the hardware. If init returns `HardwareFault`, retirement could
    /// not be confirmed and ownership is retained, so keep the handle and its
    /// DMA storage stationary until chip reset; never let it go out of scope.
    pub fn init(self: *Radio, config: Config) Error!void {
        if (coex_enabled) return self.coex_init(config);
        if (!microzig.options.hal.ieee802154)
            @compileError("Set microzig_options.hal.ieee802154 to install the RADIO and TIMER3 vectors");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (owner != null) return error.Busy;
        try validate(config);
        self.* = .{
            .rx_settings = .init(.{ .config = config }),
            .receive_intent = .init(config.channel, false),
            .adjustment = 0,
            .random = .init(0),
        };
        owner = self;
        self.isolate_interrupts();
        if (self.quarantined) return error.HardwareFault;

        // PS v1.11 CLOCK, HFCLK controller. Leave the shared crystal request active.
        clock.TASKS_HFCLKSTART.write_raw(1);
        const started = rtc.COUNTER.read().COUNTER;
        for (0..startup_checks) |_| {
            const status = clock.HFCLKSTAT.read();
            if (status.SRC == .Xtal and status.STATE == .Running) break;
            if (rtc_elapsed(started, 20_000)) {
                owner = null;
                return error.Timeout;
            }
        } else {
            owner = null;
            return error.Timeout;
        }

        hal.temp.init();
        start_temperature_sample();
        self.temp_started = true;
        const sample_start = rtc.COUNTER.read().COUNTER;
        for (0..startup_checks) |_| {
            if (temp.EVENTS_DATARDY.raw != 0 or rtc_elapsed(sample_start, io_timeout_us)) break;
        }
        const sampled = temp.EVENTS_DATARDY.raw != 0;
        if (sampled) self.adjustment = temperature_adjustment(@bitCast(temp.TEMP.read().TEMP));
        if (!self.retire_temperature()) {
            self.record_fault(.temp_retirement);
            if (!self.retire_temperature()) self.quarantined = true;
            if (self.quarantined) return error.HardwareFault;
            owner = null;
            return error.Timeout;
        }
        if (!sampled) {
            owner = null;
            return error.Timeout;
        }
        self.random = .init(csma_seed());
        if (!retire_rng()) {
            self.record_fault(.rng_retirement);
            if (!retire_rng()) {
                self.quarantined = true;
                return error.HardwareFault;
            }
            owner = null;
            return error.Timeout;
        }
        const retired = self.retire_lifecycle(false);
        if (self.quarantined) return error.HardwareFault;
        if (!retired) {
            owner = null;
            return error.Timeout;
        }
    }

    /// Release the handle after all queued outcomes have been drained.
    pub fn deinit(self: *Radio) Error!void {
        if (coex_enabled) return self.coex_deinit();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (owner != self) return;
        if (self.backlog()) return error.Busy;
        if (self.enabled) try self.execute_stop(true, null);
        if (self.backlog()) return error.Busy;
        if (self.quarantined) return error.HardwareFault;
        if (enhanced) self.wipe_enhanced();
        owner = null;
    }

    inline fn coexistence(self: anytype) if (@TypeOf(self) == *const Radio) *const Slot else *Slot {
        return &self.temp_deadline;
    }

    fn coex_init(self: *Radio, config: Config) Error!void {
        coex_check_context();
        if (!thread_mode()) return error.InvalidState;
        if (owner != null) return error.Busy;
        try validate(config);
        var seed: [8]u8 = undefined;
        var fallback = false;
        hal.ble.coex_random_bytes(&seed) catch |err| switch (err) {
            error.NotInitialized => return error.InvalidState,
            error.Timeout => {
                const id = &peripherals.FICR.DEVICEID;
                const device_id = (@as(u64, id[1].read().DEVICEID) << 32) | id[0].read().DEVICEID;
                std.mem.writeInt(u64, &seed, device_id ^ hal.time.get_rtc_ticks(), .little);
                fallback = true;
            },
        };
        self.* = .{
            .rx_settings = .init(.{ .config = config }),
            .receive_intent = .init(config.channel, false),
            .adjustment = 0,
            .random = .init(std.mem.readInt(u64, &seed, .little)),
        };
        self.coexistence().stats.entropy_fallbacks = @intFromBool(fallback);
        self.coexistence().age_limit_us = if (hal.ble.coex_lfclk_is_rc()) coex.rc_age_limit_us else coex.xtal_age_limit_us;
        switch (sdc.mpsl_timeslot_session_open(slot_signal, &self.coexistence().id)) {
            0 => {},
            -sdc.NRF_ENOMEM => return error.Busy,
            else => hal.ble.coex_reset_chip(),
        }
        self.coexistence().session.set(.idle);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        microzig.cpu.interrupt.disable(.TIMER3);
        microzig.cpu.interrupt.clear_pending(.TIMER3);
        owner = self;
    }

    fn coex_deinit(self: *Radio) Error!void {
        coex_check_context();
        if (!thread_mode()) return error.InvalidState;
        if (owner != self) return;
        if (self.backlog()) return error.Busy;
        if (self.enabled or self.coexistence().clock_held) self.coex_disable() catch |err| switch (err) {
            error.HardwareFault => {}, // The fault stays quarantined until retirement is verified below.
            else => return err,
        };
        if (self.backlog()) return error.Busy;
        // Slot teardown verified the RADIO reset and disconnected PPI before
        // returning END. TIMER3 is ours even outside a grant.
        if (self.quarantined) {
            const mask = CoexMask.take(.deinit_retire_timer).?;
            defer mask.leave();
            if (!retire_timer() or timer.INTENSET.raw != 0) return error.HardwareFault;
        }

        const started = hal.time.get_time_since_boot().to_us();
        while (true) {
            const slot = self.coexistence();
            const old = slot.session.get();
            if (old == .closed) break;
            if (old.inside()) {
                self.coex_stop_slot();
                continue;
            }
            {
                const mask = CoexMask.take(.deinit_close_session).?;
                defer mask.leave();
                if (!slot.session.replace(old, .closing)) continue;
                @atomicStore(bool, &slot.lp_wake, true, .release);
            }
            switch (sdc.mpsl_timeslot_session_close(slot.id)) {
                0 => {},
                -sdc.NRF_EAGAIN => slot.session.set(.closed),
                else => hal.ble.coex_reset_chip(),
            }
            for (0..coex.spin_checks(100_000)) |_| {
                if (slot.session.get() == .closed) break;
                hal.ble.service();
                if (is_test) coex_service();
                if (hal.time.get_time_since_boot().to_us() -| started >= 100_000)
                    hal.ble.coex_reset_chip();
            } else hal.ble.coex_reset_chip();
            break;
        }
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        microzig.cpu.interrupt.disable(.TIMER3);
        microzig.cpu.interrupt.clear_pending(.TIMER3);
        if (enhanced) self.wipe_enhanced();
        owner = null;
    }

    fn wipe_enhanced(self: *Radio) void {
        self.delivered.mac_state.shared.keys.wipe();
        self.delivered.mac_state = .{};
    }

    /// Observed launch setup time and estimated crypto margins for the self-test.
    pub fn enhanced_timing(self: *Radio) mac.Timing {
        if (!enhanced) @compileError("enable ieee802154_enhanced to sample crypto timing");
        const mask = driver_mask(.configure, false);
        defer mask.leave();
        return self.delivered.mac_state.timing;
    }

    fn coex_enable(self: *Radio) Error!void {
        coex_check_context();
        if (!thread_mode()) return error.InvalidState;
        coex_pump();
        if (owner != self or self.coexistence().session.get() == .closed or self.coexistence().session.get() == .closing)
            return error.InvalidState;
        if (self.quarantined) return error.HardwareFault;
        if (self.enabled) {
            const mask = CoexMask.take(.enable_resolve).?;
            defer mask.leave();
            if (!self.resolve()) return error.HardwareFault;
            return;
        }
        hal.ble.coex_hfclk_request() catch |err| return switch (err) {
            error.NotInitialized => error.InvalidState,
            error.HfclkUnavailable => error.Timeout,
        };
        errdefer hal.ble.hfclk_release() catch hal.ble.coex_reset_chip();
        const mask = CoexMask.take(.enable_start_timer).?;
        defer mask.leave();
        if (self.coexistence().session.get() == .closed or self.coexistence().session.get() == .closing) return error.InvalidState;
        if (!retire_timer()) return self.coex_enable_fault(.timer_retirement);
        timer.SHORTS.write_raw(0);
        timer3.apply(.{ .width = .bits32, .prescaler = 4 }) catch unreachable;
        if (timer.MODE.read().MODE != .Timer or timer.BITMODE.read().BITMODE != .@"32Bit" or
            timer.PRESCALER.read().PRESCALER != 4)
            return self.coex_enable_fault(.timer_retirement);
        timer3.clear();
        timer3.start();
        const initial = counter_now();
        const begin = hal.time.get_time_since_boot().to_us();
        for (0..coex.spin_checks(io_timeout_us)) |_| {
            if (counter_now() != initial) break;
            if (hal.time.get_time_since_boot().to_us() -| begin >= io_timeout_us)
                return self.coex_enable_fault(.clock_stalled);
        } else return self.coex_enable_fault(.clock_stalled);
        self.public_tick = counter_now();
        self.progress_rtc = hal.time.get_rtc_ticks();
        self.coexistence().request_after = null;
        self.coexistence().clock_held = true;
        self.enabled = true;
        self.coexistence().withdrawing = false;
        microzig.cpu.interrupt.clear_pending(.TIMER3);
        microzig.cpu.interrupt.enable(.TIMER3);
        if (self.notify_pending or self.backlog()) pend_dispatch();
    }

    fn coex_enable_fault(self: *Radio, reason: Interface.FaultReason) Error {
        self.record_fault(reason);
        if (!retire_timer()) self.quarantined = true;
        self.coex_pend_notification();
        return error.HardwareFault;
    }

    fn coex_disable(self: *Radio) Error!void {
        coex_check_context();
        if (!thread_mode()) return error.InvalidState;
        if (owner != self) return;
        if (self.coexistence().session.get() == .closing) return error.InvalidState;
        if (!self.enabled and !self.coexistence().clock_held) return;
        self.coex_stop_slot();
        {
            const mask = CoexMask.take(.disable_abort).?;
            defer mask.leave();
            if (self.enabled) self.coex_abort(true);
        }
        self.coex_release_clock();
        if (self.quarantined) return error.HardwareFault;
    }

    fn coex_stop_slot(self: *Radio) void {
        const started = hal.time.get_time_since_boot().to_us();
        {
            const mask = CoexMask.take(.stop_slot_kick).?;
            defer mask.leave();
            self.coexistence().withdrawing = true;
            self.coexistence().wanted = false;
            if (self.coexistence().session.get().inside()) _ = self.coexistence().kick(.stop);
        }
        for (0..coex.spin_checks(self.coexistence().age_limit_us)) |_| {
            if (!self.coexistence().session.get().inside()) return;
            if (hal.time.get_time_since_boot().to_us() -| started >= self.coexistence().age_limit_us)
                hal.ble.coex_reset_chip();
        }
        hal.ble.coex_reset_chip();
    }

    fn coex_release_clock(self: *Radio) void {
        if (self.coexistence().clock_held and !self.enabled and !self.coexistence().session.get().inside()) {
            self.coexistence().clock_held = false;
            hal.ble.hfclk_release() catch hal.ble.coex_reset_chip();
        }
    }

    fn coex_abort(self: *Radio, lifecycle: bool) void {
        if (enhanced and self.operation == .tx) self.tx.receive_after = false;
        if (enhanced and (lifecycle or self.quarantined)) self.stop_windows(true);
        switch (self.operation) {
            .idle => {},
            .tx => self.finish_tx(self.tx.earned_terminal orelse .aborted),
            .ed => self.enqueue(.{ .ed_done = error.Aborted }),
            .cca => self.enqueue(.{ .cca_done = error.Aborted }),
        }
        self.operation = .idle;
        self.receive_intent.retire();
        self.poll_response = null;
        self.backoff_tick = null;
        self.disarm_deadline();
        if (self.coexistence().session.get() == .closed) self.coexistence().request_after = null;
        self.phase = .off;
        self.coexistence().continuation = .off;
        self.coexistence().waiting_for_procedure = false;
        self.rx_replacement = null;
        self.coex_finished();
        self.coex_cancel_rssi();
        _ = @atomicRmw(bool, &self.coexistence().procedure_denied, .Xchg, false, .acquire);
        self.coexistence().wanted = false;
        self.coexistence().listening = false;
        self.coexistence().need = 0;
        if (lifecycle) {
            self.enabled = false;
            if (!retire_timer()) {
                self.record_fault(.timer_retirement);
                if (!retire_timer()) self.quarantined = true;
            }
        } else {
            if (enhanced and self.timing_active()) self.refresh_timing_compare();
            self.coex_arm_agenda();
        }
        self.request_event_notification();
    }

    fn coex_start_work(self: *Radio) void {
        const started = slot_now();
        if (self.enabled) self.coex_agenda(counter_now());
        defer self.coexistence().stats.longest_start_work_us = @max(self.coexistence().stats.longest_start_work_us, slot_now() -% started);
        if (!self.enabled or self.quarantined or !self.coexistence().wanted) {
            _ = self.coexistence().kick(.stop);
            return;
        }
        reset_radio();
        set_radio_power(self.rx_settings.current().config.tx_power);
        if (!radio_configuration_valid()) {
            self.enter_fault(.radio_reset);
            return;
        }
        self.coex_apply_denial();
        if (enhanced and self.waiting_tx() != null) _ = self.service_timed_tx(self.timing_now(), false);
        self.coexistence().armed = true;
        self.coexistence().extension_refused = false;
        self.coex_admit();
    }

    fn coex_teardown(self: *Radio) void {
        const started = slot_now();
        self.coexistence().extension_refused = true;
        const irq = microzig.cpu.interrupt;
        irq.disable(.RADIO);
        barrier();
        if (self.coexistence().armed and self.coexistence().withdrawing and !self.quarantined) {
            self.execute_stop(false, null) catch {
                self.quarantined = true;
            };
        } else if (self.coexistence().armed) {
            self.coex_stop_at_margin();
        }
        self.coexistence().armed = false;
        peripherals.PPI.CHENCLR.write_raw(slot_ppi_mask);
        radio.INTENCLR.write_raw(0xffff_ffff);
        power_off();
        if (radio.POWER.raw != 0 or peripherals.PPI.CHEN.raw & slot_ppi_mask != 0)
            hal.ble.coex_reset_chip();
        radio.POWER.write_raw(1);
        if (radio.POWER.raw != 1 or radio.STATE.read().STATE != .Disabled or
            radio.SHORTS.raw != 0 or radio.INTENSET.raw != 0 or radio.PACKETPTR.raw != 0)
            hal.ble.coex_reset_chip();
        irq.clear_pending(.RADIO);
        const slot = self.coexistence();
        if (self.rx_replacement) |next| {
            self.rx_replacement = null;
            // Ordinary RX is also the listening arm for a deferred procedure.
            if (next != .rx or !slot.waiting_for_procedure or self.operation == .idle) {
                slot.continuation = if (next == .rx and slot.rssi_intent == null) self.idle_phase() else next;
                slot.waiting_for_procedure = false;
            }
        }
        self.phase = if (slot.continuation == .backoff) .backoff else .off;
        if (self.quarantined) {
            self.publish_pending_rx();
            self.coex_abort(true);
        } else {
            if (self.backoff_tick) |tick| self.arm_at(tick) else if (self.poll_response) |response|
                self.arm_at(response.end_deadline);
            self.coex_refresh_intent();
        }
        self.coexistence().stats.longest_teardown_us = @max(self.coexistence().stats.longest_teardown_us, slot_now() -% started);
    }

    fn coex_stop_at_margin(self: *Radio) void {
        const timed_not_started = enhanced and self.timed_route() and
            radio.STATE.read().STATE == .Disabled and radio.EVENTS_RXREADY.raw == 0 and radio.EVENTS_TXREADY.raw == 0;
        const close = self.commit_rx_completion();
        // A failed enhanced ACK cancellation already recorded the timeout. Teardown still
        // revokes the producers before cycling RADIO power.
        const stop_already_failed = enhanced and self.close_wait_failed;
        if (enhanced) self.close_wait_failed = false;
        const fault: ?Interface.FaultReason = if (!self.revoke_producers(.stop))
            .producer_revocation
        else if (stop_already_failed)
            null
        else if (!self.stop_committed_radio())
            .radio_timeout
        else if (self.tx_attempt.capture_missing and !self.quarantined)
            .missing_capture
        else
            close.fault_reason();
        if (fault) |reason| {
            self.record_fault(reason);
            self.quarantined = true;
        }
        if (self.quarantined) {
            self.coex_report_untimed_tx_start();
            if (!self.retire_arm()) self.record_fault(.producer_revocation);
            return;
        }

        if (self.operation == .tx) self.publish_staged_tx_start();
        switch (self.phase) {
            .ack_rx, .ack_drain => {
                // The slot is ending even if TIMER3 has not serviced the
                // cutoff. A received candidate still uses the original
                // on-air deadline. An unfinished one earns no ACK.
                self.finish_sender_ack(if (close.owned) self.reconcile_rx_end(false) else .incomplete, false);
            },
            .tx, .tx_cca => {
                if (enhanced) {
                    self.reconcile_timed_start();
                    if (timed_not_started) self.tx.earned_terminal = .missed;
                }
                self.coex_settle_stopped_tx();
            },
            .cca, .ed => {
                const sample = self.coex_stopped_measurement(self.phase == .ed);
                if (sample) |result| {
                    const origin = self.measurement_origin orelse self.find_capture(ack_launch_cc, false);
                    self.coex_progress(if (origin) |tick| tick +% ed_sample_us else counter_now());
                    self.finish_measurement(result, true);
                } else {
                    const ed = self.phase == .ed;
                    if (!self.retire_for_transition()) return;
                    if (ed) self.enqueue(.{ .ed_done = error.Aborted }) else self.enqueue(.{ .cca_done = error.Aborted });
                    self.operation = .idle;
                    self.coex_finished();
                    self.defer_rx_replacement(.rx);
                }
            },
            .auto_ack => {
                const ended = wait_coex_event(&radio.EVENTS_PHYEND, coex.result_visibility_us);
                self.pending_rx.?.metadata.ack_sent = ended and (!enhanced or self.delivered.mac_state.ack_crypto_ok);
                const next = self.next_after_auto_ack();
                if (!self.retire_for_transition()) return;
                self.finish_rx_departure(next, !ended, true, next == .backoff);
            },
            .rx, .backoff, .stopping => self.coex_settle_stopped_rx(close),
            .off => _ = self.retire_for_transition(),
        }
    }

    fn coex_settle_stopped_rx(self: *Radio, close: Close) void {
        const slot = self.coexistence();
        const next = if (self.phase == .stopping)
            self.after_stop
        else if (slot.waiting_for_procedure)
            slot.continuation
        else
            self.phase;
        const backoff = self.phase == .backoff or (self.phase == .stopping and self.stopped_phase == .backoff);
        if (close.owned) {
            if (self.reconcile_rx_end(false) != .incomplete) {
                const handoff = self.stopping_rx orelse RxHandoff{ .channel = self.listen_channel(), .request = self.arm_request };
                self.deliver_completed_rx(handoff.channel, handoff.request, .margin);
                if (!self.enabled) return;
            } else {
                self.enqueue(.{ .rx_error = .aborted });
                slot.stats.rx_aborted +|= 1;
            }
        }
        if (self.retire_for_transition()) self.finish_rx_departure(next, close.owned, true, backoff);
    }

    // Teardown ends a faulted TX with tx_done, and its start must come first.
    fn coex_report_untimed_tx_start(self: *Radio) void {
        if (self.operation != .tx) return;
        self.judge_unstopped_tx();
        const on_air = (self.phase == .tx or self.phase == .tx_cca) and self.tx_marker() != null;
        if (self.staged_tx_start == null and !on_air) return;
        self.staged_tx_start = null;
        self.report_tx_start(null);
    }

    fn coex_settle_stopped_tx(self: *Radio) void {
        defer if (self.quarantined) self.coex_report_untimed_tx_start();
        if (self.tx_attempt.launched) {
            const end = if (radio.EVENTS_PHYEND.raw != 0)
                self.read_capture(end_cc) orelse {
                    self.enter_fault(.missing_capture);
                    return;
                }
            else
                self.find_capture(end_cc, false);
            if (end) |tick| {
                self.finish_transmitted(tick, true);
                return;
            }
        }
        if (self.tx_marker()) |marker| {
            const tick = self.tx_capture(marker) orelse {
                self.enter_fault(.missing_capture);
                return;
            };
            self.report_tx_start(tick);
        }
        const assessment = if (self.phase == .tx_cca and !self.tx_attempt.launched)
            self.coex_stopped_measurement(false)
        else
            null;
        if (!self.retire_for_transition()) return;
        if (assessment != null and !assessment.?.cca) {
            self.finish_backoff_rx(self.busy_assessment(), false, true);
        } else {
            self.finish_tx(self.earned_tx_terminal() orelse .aborted);
            self.defer_rx_replacement(.rx);
        }
    }

    fn coex_stopped_measurement(self: *const Radio, ed: bool) ?Measurement {
        if (self.measurement_result) |result| return result;
        // PS v1.11 §6.20. Keep the old arm through quiescence and give
        // a completion that raced the stop a bounded visibility check.
        const started = slot_now();
        for (0..coex.spin_checks(coex.result_visibility_us)) |_| {
            if (self.read_measurement_latch(ed)) |result| return result;
            if (slot_now() -% started >= coex.result_visibility_us) break;
        }
        return null;
    }

    fn coex_timed_intent(self: *Radio) void {
        self.coexistence().defer_interval = self.rx_settings.current().config.t_defer_us;
        self.coexistence().defer_at = coex.refresh_deadline(counter_now(), self.coexistence().defer_interval);
        self.coexistence().operation_generation +%= 1;
        self.coexistence().high_requested = false;
        self.coex_arm_agenda();
    }

    fn coex_progress(self: *Radio, tick: u32) void {
        const slot = self.coexistence();
        const deadline = coex.refresh_deadline(tick, slot.defer_interval);
        if (slot.defer_at) |current| {
            if (!phy.tick_reached(deadline, current)) return;
            slot.defer_at = deadline;
        }
        self.coex_arm_agenda();
    }

    fn coex_finished(self: *Radio) void {
        self.coexistence().defer_at = null;
        self.coexistence().high_requested = false;
        self.coex_arm_agenda();
    }

    fn coex_refresh_intent(self: *Radio) void {
        const slot = self.coexistence();
        const listening = self.idle_phase() == .rx;
        const waiting = if (enhanced) self.waiting_tx() else null;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        // Between grants there is no arm to preserve. Derive the idle
        // continuation from live receive intent before publishing slot demand.
        if (!slot.armed and slot.rssi_intent == null and
            (self.operation == .idle or waiting != null) and
            (slot.continuation == .rx or slot.continuation == .off))
        {
            slot.continuation = if (listening) .rx else .off;
        }
        const wanted = self.enabled and !slot.withdrawing and
            ((if (enhanced and waiting != null) waiting.?.coex_requested else self.operation != .idle) or
                slot.continuation != .off or slot.rssi_intent != null);
        const need = if (enhanced and waiting != null and waiting.?.coex_requested)
            timed_grant_lead_us + timed_launch_lead_us + self.coex_need(if (self.tx.csma_ca) .tx_cca else .tx)
        else if (!slot.armed or slot.waiting_for_procedure or slot.rssi_intent != null)
            self.coex_need(slot.continuation)
        else
            0;
        const was_wanted = slot.wanted;
        slot.wanted = wanted;
        slot.listening = listening;
        slot.need = need;
        if (wanted and !was_wanted and !slot.session.get().inside()) slot.wake();
    }

    fn coex_need(self: *const Radio, next: Phase) u32 {
        return switch (next) {
            .tx, .tx_cca => blk: {
                const assessment: u32 = if (next == .tx_cca) coex.measurement_air_us else 0;
                const ack: u32 = if (self.tx.sequence != null)
                    // Enhanced ACKs can finish after the sender cutoff if
                    // their SFD arrived before it.
                    self.sender_ack_budget()
                else
                    0;
                break :blk coex.tx_overhead_us + assessment + 40 + (@as(u32, self.tx.len) + 8) * 32 + ack;
            },
            .cca, .ed => coex.measurement_us,
            .rx, .off => if (self.coexistence().rssi_intent != null) coex.rssi_us else 0,
            else => 0,
        };
    }

    fn coex_admit(self: *Radio) void {
        if (!self.coexistence().armed or self.coexistence().session.get() != .granted) return;
        const slot = self.coexistence();
        const next = slot.continuation;
        if (self.phase != .off and self.phase != .backoff and
            !(self.phase == .rx and slot.waiting_for_procedure)) return;
        // The resolver owns this replacement, including its saved phase.
        if (slot.extension_refused or self.rx_replacement != null) return;
        if (self.phase == .backoff and next == .backoff) {
            if (self.slot_due()) {
                self.take_slot();
                self.transition(.tx_cca);
            } else if (!self.ramped) {
                self.start_replacement_arm(.backoff, .{});
            }
            return;
        }
        if (self.ramped) {
            self.transition(next);
        } else {
            self.start_replacement_arm(if (next == .off) .rx else next, .{});
        }
    }

    fn coex_wait_for(self: *Radio, next: Phase, need: u32, left: u32) void {
        const slot = self.coexistence();
        self.phase = .off;
        slot.continuation = next;
        slot.waiting_for_procedure = switch (next) {
            .tx, .tx_cca, .ed, .cca => true,
            else => false,
        };
        if (next == .tx or next == .tx_cca) slot.stats.tx_deferred +|= 1;
        self.coex_refresh_intent();
        if (next == .tx_cca and !self.rx_settings.current().config.csma_wait_for_slot) {
            self.coex_denied();
            return;
        }
        if (!slot.armed or slot.session.get() != .granted) return;
        if (slot.extension_refused) {
            self.coex_denied();
        } else if (!slot.kick(.{ .extend = .{
            .length = coex.extension(need -| left),
            .purpose = .procedure,
        } })) {
            self.coex_refuse_extension(.procedure);
            self.coex_apply_denial();
        }
        if (slot.waiting_for_procedure) self.coex_listen_while_waiting(left, .{});
    }

    fn coex_listen_while_waiting(self: *Radio, left: u32, setup: ArmSetup) void {
        if (left < 40 or !self.rx_settings.current().config.rx_on_when_idle) return;
        self.phase = .rx;
        radio.FREQUENCY.write(.{ .FREQUENCY = channel_frequency(self.listen_channel()) });
        self.start_rx(setup);
    }

    fn coex_apply_denial(self: *Radio) void {
        if (@atomicRmw(bool, &self.coexistence().procedure_denied, .Xchg, false, .acquire))
            self.coex_denied();
    }

    fn coex_cancel_rssi(self: *Radio) void {
        const slot = self.coexistence();
        slot.rssi_cache = null;
        slot.rssi_timed_out = false;
        self.coex_finish_rssi_intent();
    }

    fn coex_finish_rssi_intent(self: *Radio) void {
        const slot = self.coexistence();
        if (slot.rssi_intent != null and slot.armed and self.phase == .rx)
            mask_radio(.{ .RXREADY = .Enabled });
        slot.rssi_intent = null;
        slot.rssi_sample_at = null;
        if (self.operation == .idle and self.idle_phase() == .off) slot.continuation = .off;
        self.coex_refresh_intent();
        self.coex_arm_agenda();
    }

    fn coex_denied(self: *Radio) void {
        const slot = self.coexistence();
        const config = self.rx_settings.current().config;
        if (self.operation != .tx or slot.continuation != .tx_cca or
            !coex.csma_denial_is_busy(config.coex_priority, config.csma_wait_for_slot, slot.high_requested)) return;
        const phase = self.busy_assessment();
        if (enhanced and phase == .rx and self.retarget_after_listening_tx()) return;
        if (is_test) std.debug.assert(!slot.denied_in_hold);
        slot.denied_in_hold = true;
        if (phase == .rx) self.finish_tx(.channel_access_failure);
        slot.continuation = if (phase == .rx) self.idle_phase() else phase;
        slot.waiting_for_procedure = false;
        if (phase == .backoff) {
            if (self.phase == .off) self.phase = .backoff else if (self.phase == .rx)
                slot.waiting_for_procedure = true;
        }
        if (self.backoff_tick) |tick| self.arm_at(tick);
        self.coex_refresh_intent();
    }

    fn coex_read_rssi(self: *Radio) Error!i8 {
        if (self.phase == .auto_ack or self.close != null) return error.Busy;
        if (!self.packet_rx() or !self.rx_reserved or self.phase == .ack_rx or self.phase == .ack_drain)
            return error.InvalidState;
        if (radio.EVENTS_ADDRESS.raw != 0) return self.rssi_contention();
        if (radio.EVENTS_RXREADY.raw == 0) return error.InvalidState;
        if (self.rx_ready_tick == null) self.rx_ready_tick = self.read_capture(ack_launch_cc);
        const ready = self.rx_ready_tick orelse return error.Busy;
        if (counter_now() -% ready < 16) {
            self.coexistence().rssi_sample_at = ready +% 16;
            self.coex_arm_agenda();
            return error.Busy;
        }
        radio.EVENTS_RSSIEND.write_raw(0);
        _ = radio.EVENTS_RSSIEND.raw;
        if (radio.EVENTS_ADDRESS.raw != 0) return self.rssi_contention();
        const started = counter_now();
        radio.TASKS_RSSISTART.write_raw(1);
        for (0..coex.spin_checks(4)) |_| {
            if (counter_now() -% started >= 4) return error.Busy;
            if (radio.EVENTS_ADDRESS.raw != 0) return self.rssi_contention();
            if (radio.EVENTS_RSSIEND.raw != 0) {
                const value = read_rssi_dbm(self.adjustment);
                if (radio.EVENTS_ADDRESS.raw != 0) return self.rssi_contention();
                return value;
            }
        }
        self.enter_fault(.clock_stalled);
        return error.Aborted;
    }

    fn coex_sample_rssi(self: *Radio) void {
        const intent = self.coexistence().rssi_intent orelse return;
        if (self.phase != .rx or self.listen_channel() != intent.channel) return;
        if (radio.EVENTS_RXREADY.raw == 0) {
            radio.INTENSET.write(.{ .RXREADY = .Enabled });
            return;
        }
        mask_radio(.{ .RXREADY = .Enabled });
        if (coex.remaining(counter_now(), self.coexistence().read_timing().margin) < coex.rssi_ready_us) return;
        const value = self.coex_read_rssi() catch return;
        self.coexistence().rssi_cache = .{ .channel = intent.channel, .value = value };
        self.coex_finish_rssi_intent();
        self.coexistence().wake();
    }

    fn coex_procedure_committed(self: *const Radio) bool {
        return self.coexistence().armed and switch (self.phase) {
            .tx, .tx_cca, .ack_rx, .ack_drain, .cca, .ed => true,
            else => false,
        };
    }

    fn coex_defer_due(self: *const Radio, now: u32) bool {
        return if (self.coexistence().defer_at) |tick| phy.tick_reached(now, tick) else false;
    }

    fn coex_expire_operation(self: *Radio) void {
        const slot = self.coexistence();
        slot.stats.deferral_expiries +|= 1;
        if (enhanced and self.operation == .tx and self.retarget_after_listening_tx()) return;
        switch (self.operation) {
            .tx => self.finish_tx(.channel_access_failure),
            .ed => self.enqueue(.{ .ed_done = error.Aborted }),
            .cca => self.enqueue(.{ .cca_done = error.Aborted }),
            .idle => unreachable,
        }
        self.operation = .idle;
        slot.continuation = self.idle_phase();
        slot.waiting_for_procedure = false;
        if (slot.defer_at != null) self.coex_finished();
        self.coex_refresh_intent();
    }

    fn retarget_after_listening_tx(self: *Radio) bool {
        if (!self.tx.receive_after or !self.ramped or !self.packet_rx()) return false;
        // Keep a live listening arm on its captured channel until RX
        // departure has delivered any frame already owned by that arm.
        self.tx.earned_terminal = .channel_access_failure;
        self.backoff_tick = null;
        self.transition(.rx);
        return true;
    }

    fn coex_arm_agenda(self: *Radio) void {
        if (!self.enabled) return;
        const slot = self.coexistence();
        const now = counter_now();
        var next: ?u32 = null;
        for ([_]?u32{
            if (self.coex_procedure_committed()) null else slot.defer_at,
            slot.request_after,
            slot.rssi_sample_at,
            if (slot.rssi_intent) |rssi| rssi.expiry else null,
        }) |maybe_tick| {
            if (maybe_tick) |tick| {
                if (next == null or coex.remaining(now, tick) < coex.remaining(now, next.?)) next = tick;
            }
        }
        if (next) |tick| {
            self.program_compare(temperature_cc, tick);
        } else {
            timer3.set_compare_interrupt(temperature_cc, false);
            timer3.clear_compare(temperature_cc);
        }
    }

    fn coex_agenda(self: *Radio, now: u32) void {
        const slot = self.coexistence();
        if (slot.request_after) |tick| {
            if (phy.tick_reached(now, tick)) {
                slot.request_after = null;
                if (slot.wanted) slot.wake();
            }
        }
        if (slot.rssi_sample_at) |tick| {
            if (phy.tick_reached(now, tick)) slot.rssi_sample_at = null;
        }
        if (slot.rssi_intent) |rssi| {
            if (phy.tick_reached(now, rssi.expiry)) {
                slot.stats.deferral_expiries +|= 1;
                self.coex_cancel_rssi();
                slot.rssi_timed_out = true;
                slot.wake();
            }
        }
        if (self.coex_defer_due(now) and !self.coex_procedure_committed()) {
            self.coex_expire_operation();
            // The pending TX can expire during an unrelated immediate ACK.
            // Finish the ACK and retain its continuation before rearming RX.
            if (slot.armed and self.phase != .auto_ack) self.transition(.rx);
        }
        self.coex_arm_agenda();
    }

    pub fn coex_stats(self: *Radio) CoexStats {
        if (!coex_enabled) @compileError("coex_stats requires both radios");
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.coexistence().stats;
    }

    pub const RxListenObservation = struct { ready_us: u64, through_us: u64 };

    /// Reports confirmed receive airtime for the current packet RX arm.
    /// A queued receive intent or a ramping RADIO supplies no observation.
    pub fn rx_listen_observation(self: *Radio) ?RxListenObservation {
        const mask = driver_mask(.rx_listen_observation, false);
        defer mask.leave();
        if (owner != self or !self.enabled or self.phase != .rx or
            !self.rx_reserved or self.close != null) return null;
        if (coex_enabled and (!self.coexistence().armed or self.coexistence().session.get() != .granted)) return null;
        if (radio.EVENTS_RXREADY.raw == 0) return null;
        const ready = self.find_capture(ack_launch_cc, false) orelse return null;
        const now = counter_now();
        if (radio.STATE.read().STATE != .Rx or radio.EVENTS_END.raw != 0) return null;
        if (coex_enabled and phy.tick_reached(now, self.coexistence().read_timing().margin)) return null;
        const through = self.public_time +| (now -% self.public_tick);
        return .{ .ready_us = through -| (now -% ready), .through_us = through };
    }

    fn coex_closed(self: *Radio) void {
        const slot = self.coexistence();
        while (true) {
            const old = slot.session.get();
            if (old == .closed) return;
            if (old.inside()) hal.ble.coex_reset_chip();
            if (!slot.session.replace(old, .closed)) continue;
            @atomicStore(bool, &slot.lp_wake, false, .release);
            if (old != .closing) {
                slot.stats.unexpected_closed +|= 1;
                self.coex_abort(true);
            }
            return;
        }
    }

    fn coex_request_signal(self: *Radio, flags: u32, now: u32) void {
        const slot = self.coexistence();
        const blocked = flags & (1 << sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED) != 0;
        const cancelled = flags & (1 << sdc.MPSL_TIMESLOT_SIGNAL_CANCELLED) != 0;
        if (blocked or cancelled) {
            if (slot.session.replace(.requested, if (blocked) .blocked else .cancelled)) {
                @atomicStore(bool, &slot.lp_wake, false, .release);
                slot.request_after = now +% coex.reblock_us;
                if (blocked) {
                    slot.stats.blocked +|= 1;
                    if (slot.request.params.earliest.priority == sdc.MPSL_TIMESLOT_PRIORITY_NORMAL) {
                        if (slot.blocked_received_at -| slot.requested_at < slot.request.params.earliest.timeout_us)
                            slot.stats.normal_timeout_blocked_early +|= 1
                        else
                            slot.stats.normal_timeout_blocked_late +|= 1;
                    }
                } else {
                    slot.stats.cancelled +|= 1;
                    slot.stats.last_cancelled_request_age_us = @intCast(@min(std.math.maxInt(u32), slot.cancelled_received_at -| slot.requested_at));
                }
                if (slot.requested_csma_generation == slot.operation_generation) self.coex_denied();
            } else if (slot.session.get() != .closing) slot.stats.stale_signals +|= 1;
        }
        if (flags & (1 << sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE) != 0) {
            const stale = slot.idle_before_denial and (blocked or cancelled);
            slot.idle_before_denial = false;
            if (stale) {
                slot.stats.stale_signals +|= 1;
                return;
            }
            const phase = slot.session.get();
            switch (phase) {
                .blocked, .cancelled, .ending_wait_idle => {
                    if (slot.session.replace(phase, .idle))
                        @atomicStore(bool, &slot.lp_wake, false, .release);
                },
                .closing => {},
                else => slot.stats.stale_signals +|= 1,
            }
        }
    }

    fn coex_prepare_request(self: *Radio, now: u32) ?coex.Phase {
        const slot = self.coexistence();
        const waiting = slot.session.get();
        // After END, wait for the session to become idle. Trying early
        // returns EAGAIN and needlessly adds the request retry delay.
        if (!waiting.waiting() or waiting == .ending_wait_idle or !slot.wanted or slot.request_after != null) return null;
        const config = self.rx_settings.current().config;
        const pending: ?struct { expiry: u32, interval: u32 } = if (self.operation != .idle)
            if (slot.defer_at) |at| .{ .expiry = at, .interval = slot.defer_interval } else null
        else if (slot.rssi_intent) |intent|
            .{ .expiry = intent.expiry, .interval = intent.interval }
        else
            null;
        var deadline: ?u32 = if (pending) |intent| intent.expiry else null;
        var high = false;
        if (config.coex_priority == .escalate_starved) {
            if (pending) |intent| {
                const escalate_at = intent.expiry -% intent.interval / 2;
                high = phy.tick_reached(now, escalate_at);
                if (!high) deadline = escalate_at;
            }
        }
        const timeout = coex.request_timeout(now, deadline);
        if (timeout == 0) return null;
        const need = if (slot.need == 0) coex.idle_us else slot.need;
        slot.request = .{
            .request_type = sdc.MPSL_TIMESLOT_REQ_TYPE_EARLIEST,
            .params = .{ .earliest = .{
                .hfclk = switch (config.coex_hfclk) {
                    .xtal_guaranteed => sdc.MPSL_TIMESLOT_HFCLK_CFG_XTAL_GUARANTEED,
                    .no_guarantee => sdc.MPSL_TIMESLOT_HFCLK_CFG_NO_GUARANTEE,
                },
                .priority = if (high)
                    sdc.MPSL_TIMESLOT_PRIORITY_HIGH
                else
                    sdc.MPSL_TIMESLOT_PRIORITY_NORMAL,
                .length_us = coex.request_length(need),
                .timeout_us = timeout,
            } },
        };
        slot.requested_high_generation = if (high and self.operation != .idle) slot.operation_generation else null;
        slot.requested_csma_generation = if (self.operation == .tx and slot.continuation == .tx_cca)
            slot.operation_generation
        else
            null;
        if (!slot.session.replace(waiting, .requested)) return null;
        @atomicStore(bool, &slot.lp_wake, true, .release);
        return waiting;
    }

    fn coex_start_signal(self: *Radio) void {
        const slot = self.coexistence();
        const irq = microzig.cpu.interrupt;
        switch (slot.session.get()) {
            .requested => {},
            .closing => {
                slot.response.callback_action = sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END;
                return;
            },
            else => hal.ble.coex_reset_chip(),
        }
        // The earlier TIMER3 sample makes its derived margin conservative
        // if the two captures straddle a timer tick.
        const tick3 = counter_now();
        const tick0 = slot_now();
        slot.stats.start_timer_min_us = @min(slot.stats.start_timer_min_us orelse tick0, tick0);
        slot.stats.start_timer_max_us = @max(slot.stats.start_timer_max_us, tick0);
        slot.stats.slots_granted +|= 1;
        irq.disable(.RADIO);
        irq.clear_pending(.RADIO);
        if (peripherals.PPI.CHEN.raw & slot_ppi_mask != 0) hal.ble.coex_reset_chip();
        const h10_failed = peripherals.PPI.CHEN.raw & 0x0ff0_0000 != 0 or timer0.SHORTS.raw != 0 or
            timer0.BITMODE.read().BITMODE != .@"32Bit";
        if (h10_failed) {
            slot.stats.h10_failures +|= 1;
            slot.h10_fault = true;
            slot.session.set(.ending_wait_idle);
            slot.wake();
            slot.response.callback_action = sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END;
            return;
        }
        timer0.INTENCLR.write_raw(0x000f_0000);
        inline for (0..4) |cc| timer0.EVENTS_COMPARE[cc].write_raw(0);
        const start = tick3 -% tick0;
        const length = slot.request.params.earliest.length_us;
        slot.timing = .{ .start = start, .end = start +% length, .margin = start +% length -% coex.margin_us, .age_limit = start +% slot.age_limit_us };
        _ = @atomicRmw(u32, &slot.generation, .Add, 1, .release);
        slot.session.set(.granted);
        if (slot.count == 0) slot.exit_work = .none;
        slot.action = .none;
        slot.compare_armed_at = @splat(null);
        slot.extension = null;
        slot.extension_refused = false;
        slot.idle_extension_us = coex.idle_us;
        self.coex_program_slot_timers();
        if (slot.count != 0) {
            slot.start_pending = true;
        } else if (!self.enabled or !slot.wanted) {
            self.coex_end_signal();
        } else {
            self.coex_start_work();
            if (slot.armed) irq.enable(.RADIO);
        }
    }

    fn coex_program_slot_timers(self: *Radio) void {
        const slot = self.coexistence();
        const due = slot.timing.margin -% slot.timing.start;
        slot_arm_compare(slot, slot_margin_cc, due);
        if (slot.wanted and !slot.extension_refused) {
            const next = due -| coex.extension_lead_us;
            const now = slot_now();
            if (!phy.tick_reached(now, next)) {
                slot_arm_compare(slot, slot_extend_cc, next);
                return;
            }
            // A small grant or a late extension result can put the ideal
            // CC1 tick behind us. Give a legal offer another interrupt
            // before CC0; the callback rechecks slack and the age cap.
            const catch_up = now +% coex.kick_us;
            if ((slot.listening or slot.need != 0) and !phy.tick_reached(catch_up, due)) {
                const offer = self.coex_timed_extension(due -% catch_up);
                if (coex.can_extend(catch_up +% slot.timing.start, slot.timing.end, slot.timing.age_limit, offer.length)) {
                    slot_arm_compare(slot, slot_extend_cc, catch_up);
                    return;
                }
            }
        }
        timer0.INTENCLR.write_raw(1 << (16 + slot_extend_cc));
        timer0.EVENTS_COMPARE[slot_extend_cc].write_raw(0);
    }

    fn coex_timed_extension(self: *Radio, left: u32) coex.Extension {
        const slot = self.coexistence();
        return if (slot.need > left) .{
            .length = coex.extension(slot.need - left),
            .purpose = .procedure,
        } else .{
            .length = @min(slot.idle_extension_us, coex.remaining(slot.timing.end, slot.timing.age_limit)),
            .purpose = .idle,
        };
    }

    fn coex_end_signal(self: *Radio) void {
        const slot = self.coexistence();
        if (slot.exit_work != .torn_down) {
            if (slot.count != 0) {
                if (slot.exit_work != .teardown) slot.end_pending = true;
                return;
            }
            slot.session.set(.ending);
            self.coex_teardown();
        }
        slot_disarm_compares();
        @atomicStore(bool, &slot.extension_granted, false, .release);
        if (slot.extension) |in_flight| self.coex_refuse_extension(in_flight.purpose);
        slot.extension = null;
        if (slot.action == .extend) {
            self.coex_refuse_extension(slot.action.extend.purpose);
            slot.action = .none;
        }
        const slack = coex.remaining(slot_now(), slot.timing.end -% slot.timing.start);
        slot.stats.smallest_margin_slack_us = @min(slot.stats.smallest_margin_slack_us orelse slack, slack);
        @atomicStore(bool, &slot.lp_wake, true, .release);
        slot.session.set(.ending_wait_idle);
        slot.resume_timer(self.quarantined);
        if (!self.enabled and self.notify_pending) self.coex_pend_notification();
        if (slot.wanted or self.notify_pending) slot.wake();
        slot.response.callback_action = sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END;
    }

    fn coex_timer0_signal(self: *Radio) void {
        const slot = self.coexistence();
        const enabled = timer0.INTENSET.raw;
        // A stale latch can already be high while its replacement
        // deadline crosses this observation. Such an IRQ has no attribution.
        const entry = slot_now();
        const latched = [3]bool{
            timer0.EVENTS_COMPARE[0].raw != 0,
            timer0.EVENTS_COMPARE[1].raw != 0,
            timer0.EVENTS_COMPARE[2].raw != 0,
        };
        const now = slot_now();
        var due: [3]bool = @splat(false);
        inline for (0..3) |cc| {
            const bit = @as(u32, 1) << (16 + @as(u5, cc));
            const event = &timer0.EVENTS_COMPARE[cc];
            const tick = timer0.CC[cc].raw;
            if (latched[cc] or event.raw != 0) {
                const armed = enabled & bit != 0;
                const due_at_entry = armed and latched[cc] and phy.tick_reached(entry, tick);
                const ambiguous = !latched[cc] or (!due_at_entry and phy.tick_reached(now, tick));
                event.write_raw(0);
                _ = event.raw;
                // A real compare can become due while the stale latch is
                // acknowledged. Service it without attributing the old IRQ
                // to the replacement deadline.
                due[cc] = armed and phy.tick_reached(slot_now(), tick);
                if (due[cc]) timer0.INTENCLR.write_raw(bit);
                slot.record_timer_entry(.{
                    .compare = cc,
                    .source = if (!armed) .stale_disabled else if (ambiguous) .ambiguous_after_entry else if (due_at_entry) .armed else .stale_before_deadline,
                    .armed_at_us = if (due_at_entry) slot.compare_armed_at[cc] else null,
                    .compare_at_us = if (due_at_entry) tick else null,
                    .entry_at_us = entry,
                });
            }
        }
        const capture_bit = 1 << (16 + slot_now_cc);
        if (enabled & capture_bit != 0) slot.stats.unexpected_timer_signals +|= 1;
        timer0.INTENCLR.write_raw(capture_bit);
        timer0.EVENTS_COMPARE[slot_now_cc].write_raw(0);
        _ = timer0.EVENTS_COMPARE[slot_now_cc].raw;
        if (!due[0] and !due[1] and !due[2]) {
            // The NVIC can retain the interrupt after the compare that
            // pended it is acknowledged or replaced by EXTEND_SUCCEEDED.
            slot.stats.timer_signals_without_due_compare +|= 1;
            return;
        }
        const margin = due[slot_margin_cc];
        const extend = due[slot_extend_cc];
        const action = slot.action;
        slot.action = .none;
        if (margin or action == .stop or action == .end) {
            if (action == .extend) self.coex_refuse_extension(action.extend.purpose);
            self.coex_end_signal();
            return;
        }
        if (action == .extend) {
            _ = self.coex_offer_extension(action.extend, now);
            return;
        }
        if (extend and slot.wanted and !slot.extension_refused and (slot.listening or slot.need != 0)) {
            const left = coex.remaining(now, slot.timing.margin -% slot.timing.start);
            _ = self.coex_offer_extension(self.coex_timed_extension(left), now);
        }
    }

    fn coex_refuse_extension(self: *Radio, purpose: coex.ExtensionPurpose) void {
        const slot = self.coexistence();
        slot.stats.extensions_refused +|= 1;
        if (purpose == .procedure or purpose == .idle) {
            slot.extension_refused = true;
            if (purpose == .procedure) @atomicStore(bool, &slot.procedure_denied, true, .release);
            slot.wake();
        }
    }

    fn coex_offer_extension(self: *Radio, offer: coex.Extension, now: u32) bool {
        const slot = self.coexistence();
        if ((slot.extension_refused and (offer.purpose == .procedure or offer.purpose == .idle)) or
            slot.extension != null or slot.session.get() != .granted or
            !coex.can_extend(@max(now, slot_now()) +% slot.timing.start, slot.timing.end, slot.timing.age_limit, offer.length))
        {
            self.coex_refuse_extension(offer.purpose);
            return false;
        }
        slot.extension = offer;
        slot.response.callback_action = sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND;
        slot.response.params.extend = .{ .length_us = offer.length };
        return true;
    }

    fn coex_extension_signal(self: *Radio, granted: bool) void {
        const slot = self.coexistence();
        const phase = slot.session.get();
        if (!phase.inside()) {
            // MPSL owns TIMER0 outside a grant.
            slot.stats.stale_signals +|= 1;
            return;
        }
        const start = slot_now();
        defer slot.stats.longest_extension_handler_us = @max(slot.stats.longest_extension_handler_us, slot_now() -% start);
        if (phase != .granted) {
            slot.stats.stale_signals +|= 1;
            return;
        }
        const extension = slot.extension orelse {
            slot.stats.stale_signals +|= 1;
            return;
        };
        slot.extension = null;
        if (granted) {
            slot.stats.extensions_granted +|= 1;
            slot.timing.end +%= extension.length;
            slot.timing.margin +%= extension.length;
            _ = @atomicRmw(u32, &slot.generation, .Add, 1, .release);
            if (phy.tick_reached(start, slot.timing.margin -% slot.timing.start)) {
                self.coex_end_signal();
                return;
            }
            self.coex_program_slot_timers();
            slot.resume_timer(self.quarantined);
        } else if (extension.purpose == .idle and extension.length > coex.min_extension_us and
            coex.remaining(start, slot.timing.margin -% slot.timing.start) >= coex.extension_processing_us + coex.timer_entry_us and
            coex.can_extend(start +% slot.timing.start, slot.timing.end, slot.timing.age_limit, coex.min_extension_us))
        {
            // Retry a rejected listening step once at the Nordic minimum.
            slot.stats.extensions_refused +|= 1;
            slot.idle_extension_us = coex.min_extension_us;
            _ = self.coex_offer_extension(.{ .length = coex.min_extension_us, .purpose = .idle }, start);
            return;
        } else {
            self.coex_refuse_extension(extension.purpose);
        }
        switch (extension.purpose) {
            .header => if (!granted and extension.frame_left != 0 and radio.EVENTS_END.raw == 0) {
                self.coex_abort_rx();
            },
            .ack => {
                slot.withhold_ack = !granted;
                slot.radio_dispatch = true;
                _ = self.resolve();
                slot.radio_dispatch = false;
                slot.withhold_ack = false;
            },
            .procedure, .idle => {
                if (granted and extension.purpose == .idle)
                    slot.idle_extension_us = @min(16 * coex.idle_us, 2 * slot.idle_extension_us);
                if (granted and (extension.purpose == .procedure or slot.need != 0)) {
                    @atomicStore(u32, &slot.extension_finished_at, counter_now(), .monotonic);
                    @atomicStore(bool, &slot.extension_granted, true, .release);
                    slot.wake();
                }
            },
        }
    }

    fn coex_data_rx_arm(self: *const Radio) bool {
        return self.rx_reserved and switch (self.phase) {
            .rx => true,
            .backoff => self.backoff_listening,
            .stopping => self.stopping_rx != null,
            else => false,
        };
    }

    // DISABLED can become visible before END. Keep both latches for the
    // same priority-0 decision, including during a retained close.
    fn coex_defer_radio_decision(self: *Radio) bool {
        const slot = self.coexistence();
        if (!slot.armed or slot.session.get() != .granted or slot.radio_dispatch or !self.coex_data_rx_arm())
            return false;
        if (radio.EVENTS_BCMATCH.raw == 0 and radio.EVENTS_END.raw == 0 and radio.EVENTS_DISABLED.raw == 0)
            return false;
        microzig.cpu.interrupt.set_pending(.RADIO);
        return true;
    }

    fn coex_radio_signal(self: *Radio) void {
        const slot = self.coexistence();
        if (slot.count != 0) hal.ble.coex_reset_chip();
        slot.radio_dispatch = true;
        defer slot.radio_dispatch = false;
        if (enhanced) if (self.waiting_tx()) |waiting| {
            if (self.timing_now() >= self.timed_commit_time(waiting)) {
                _ = self.resolve();
                return;
            }
        };
        var end_seen = radio.EVENTS_END.raw != 0;
        if (self.coex_data_rx_arm() and radio.EVENTS_DISABLED.raw != 0 and
            !end_seen and (radio.EVENTS_ADDRESS.raw != 0 or
            (self.close != null and self.close.?.owned)))
        {
            end_seen = self.reconcile_rx_end(true) != .incomplete;
            if (!end_seen) {
                self.enter_fault(.unexpected_disabled);
                return;
            }
        }
        const now = slot_now();
        const left = coex.remaining(now, slot.timing.margin -% slot.timing.start);
        if (radio.EVENTS_BCMATCH.raw != 0) {
            radio.EVENTS_BCMATCH.write_raw(0);
            mask_radio(.{ .BCMATCH = .Enabled });
            if (self.coex_data_rx_arm() and !end_seen and radio.EVENTS_END.raw == 0) {
                const phr = @as(*const volatile u8, &self.packet[0]).*;
                const ar = @as(*const volatile u8, &self.packet[1]).* & 0x20 != 0;
                if (coex.frame_remaining(phr, ar)) |need| if (need > left) {
                    const deficit = (need - @as(u32, if (ar) coex.ack_us else 0)) -| left;
                    if (self.coex_offer_extension(.{
                        .length = coex.extension(need - left),
                        .purpose = .header,
                        .frame_left = deficit,
                    }, now)) return;
                    if (deficit != 0) self.coex_abort_rx();
                };
            }
        }
        if (self.coex_data_rx_arm() and (end_seen or radio.EVENTS_END.raw != 0) and
            @as(*const volatile u8, &self.packet[1]).* & 0x20 != 0)
        {
            const end_tick = self.read_capture(tx_sfd_cc);
            if (end_tick) |end| {
                const elapsed = counter_now() -% end;
                const deficit = coex.remaining(slot.timing.margin, end +% coex.ack_us);
                slot.stats.longest_radio_end_service_us = @max(slot.stats.longest_radio_end_service_us, elapsed);
                if (deficit != 0 and coex.ack_extension_fits(elapsed)) {
                    const settings = self.rx_settings.at_end(end, self.capture_prime);
                    const channel = if (self.stopping_rx) |rx| rx.channel else self.listen_channel();
                    if (self.received_frame(channel, settings.deliver_bad_fcs, end)) |frame| {
                        if ((!enhanced or self.ack_fits_waiting_tx(end, coex.enhanced_ack_psdu)) and
                            settings.classify(frame.bytes, frame.fcs_ok, true) == .ack and self.coex_offer_extension(.{
                            .length = coex.extension(deficit),
                            .purpose = .ack,
                        }, slot_now())) return;
                    }
                }
            }
        }
        _ = self.resolve();
    }

    fn coex_abort_rx(self: *Radio) void {
        const next = self.rx_departure_phase(switch (self.phase) {
            .stopping => self.after_stop,
            .backoff => .backoff,
            else => .rx,
        });
        const backoff = self.phase == .backoff or (self.phase == .stopping and self.stopped_phase == .backoff);
        const close = self.commit_rx_completion();
        if (close.fault_reason()) |reason| {
            self.enter_fault(reason);
            return;
        }
        if (!self.revoke_producers(.stop) or !self.stop_committed_radio()) {
            self.enter_fault(.radio_timeout);
            return;
        }
        const completed = close.owned and self.reconcile_rx_end(false) != .incomplete;
        if (completed) {
            const handoff = self.stopping_rx orelse RxHandoff{ .channel = self.listen_channel(), .request = self.arm_request };
            self.deliver_completed_rx(handoff.channel, handoff.request, .allow);
            if (!self.enabled) return;
            if (self.phase == .auto_ack) {
                self.after_auto_ack = self.settle_departing_slot(next, close.owned);
                self.arm_retained_deadline();
                return;
            }
        } else if (close.owned) {
            self.coexistence().stats.rx_aborted +|= 1;
            self.enqueue(.{ .rx_error = .aborted });
        }
        if (self.retire_for_transition()) self.finish_rx_departure(next, close.owned, completed, backoff);
    }

    fn record_fault(self: *Radio, reason: Interface.FaultReason) void {
        if (self.fault) |*fault| {
            fault.count +|= 1;
        } else {
            self.fault = .{ .reason = reason };
        }
        self.notify_pending = true;
    }

    fn backlog(self: *const Radio) bool {
        return self.fault != null or self.queued != 0 or self.overrun != 0;
    }

    fn deliver_wake(self: *Radio) void {
        if (!self.notify_pending and !self.backlog()) return;
        if (self.notify) |notify| {
            self.notify_pending = false;
            notify.call(notify.context);
        }
    }

    fn isolate_interrupts(self: *Radio) void {
        radio.INTENCLR.write_raw(0xffff_ffff);
        timer.INTENCLR.write_raw(0xffff_ffff);
        temp.INTENCLR.write_raw(0xffff_ffff);
        if (radio.INTENSET.raw != 0 or timer.INTENSET.raw != 0 or temp.INTENSET.raw != 0) {
            self.record_fault(.interrupt_isolation);
            self.quarantined = true;
        }
        const irq = microzig.cpu.interrupt;
        irq.disable(.RADIO);
        irq.disable(.TIMER3);
        irq.clear_pending(.RADIO);
        irq.clear_pending(.TIMER3);
    }

    fn retire_temperature(self: *Radio) bool {
        if (!self.temp_started) return true;
        temp.TASKS_STOP.write_raw(1);
        if (!clear_stopped_event(&temp.EVENTS_DATARDY)) return false;
        self.temp_started = false;
        return true;
    }

    fn retire_lifecycle(self: *Radio, radio_power_handled: bool) bool {
        var clean = true;
        self.temp_deadline = null;
        if (!self.retire_temperature()) {
            clean = false;
            self.record_fault(.temp_retirement);
            if (!self.retire_temperature()) self.quarantined = true;
        }
        if (!retire_timer()) {
            clean = false;
            self.record_fault(.timer_retirement);
            if (!retire_timer()) self.quarantined = true;
        }
        if (!radio_power_handled) clean = self.retire_radio_power() and clean;
        self.isolate_interrupts();
        return clean and !self.quarantined;
    }

    fn retire_radio_power(self: *Radio) bool {
        // PS v1.11 §6.20 and Nordic nrf_radio_reset: revoke RADIO activity
        // with POWER down. Restore and verify configuration on next Enable.
        power_off();
        if (radio.POWER.raw == 0) return true;
        self.record_fault(.radio_reset);
        power_off();
        if (radio.POWER.raw != 0) self.quarantined = true;
        return false;
    }

    fn start_lifecycle(self: *Radio) Error!void {
        if (self.quarantined) return error.HardwareFault;
        if (radio.POWER.raw != 0) return self.fail_startup(.radio_reset);
        if (!timer_is_stopped()) return self.fail_startup(.timer_retirement);
        reset_radio();
        set_radio_power(self.rx_settings.current().config.tx_power);
        radio.FREQUENCY.write(.{ .FREQUENCY = channel_frequency(self.receive_intent.channel) });
        timer.SHORTS.write_raw(0);
        timer3.apply(.{ .width = .bits32, .prescaler = 4 }) catch unreachable;
        if (!radio_configuration_valid() or
            radio.FREQUENCY.read().FREQUENCY != channel_frequency(self.receive_intent.channel) or
            radio.TXPOWER.raw != @as(u8, @bitCast(self.rx_settings.current().config.tx_power)))
            return self.fail_startup(.radio_reset);
        if (timer.MODE.read().MODE != .Timer or timer.BITMODE.read().BITMODE != .@"32Bit" or
            timer.PRESCALER.read().PRESCALER != 4)
            return self.fail_startup(.timer_retirement);
        timer3.clear();
        timer3.start();
        const initial = counter_now();
        var advanced = false;
        for (0..transition_checks) |_| {
            if (counter_now() != initial) {
                advanced = true;
                break;
            }
        }
        if (!advanced) return self.fail_startup(.clock_stalled);
        const irq = microzig.cpu.interrupt;
        irq.set_priority(.RADIO, .highest);
        irq.set_priority(.TIMER3, .highest);
        irq.clear_pending(.RADIO);
        irq.clear_pending(.TIMER3);
        self.public_tick = counter_now();
        self.progress_rtc = rtc.COUNTER.read().COUNTER;
        self.temp_deadline = self.public_tick +% temperature_sample_us;
        self.program_compare(temperature_cc, self.temp_deadline.?);
        start_temperature_sample();
        self.temp_started = true;
        self.enabled = true;
        irq.enable(.RADIO);
        irq.enable(.TIMER3);
        if (self.notify_pending or self.backlog()) self.request_event_notification();
    }

    fn fail_startup(self: *Radio, reason: Interface.FaultReason) Error {
        // A failed Enable may record a sticky diagnostic before logical
        // enablement, while ordinary dispatch and FIFO publication are
        // still sealed.
        self.record_fault(reason);
        _ = self.retire_lifecycle(false);
        self.deliver_wake();
        return error.HardwareFault;
    }

    fn enter_fault(self: *Radio, reason: Interface.FaultReason) void {
        if (coex_enabled) {
            self.record_fault(reason);
            self.quarantined = true;
            self.coexistence().wanted = false;
            if (self.coexistence().session.get().inside()) {
                self.enabled = false;
                _ = self.coexistence().kick(.stop);
            } else {
                self.coex_abort(true);
            }
            return;
        }
        self.execute_stop(true, reason) catch |err| {
            std.debug.assert(err == error.HardwareFault);
        };
    }

    // The explicit stop executor owns the old evidence through quiescence.
    // Keep captures installed while revoking new launches, as in Nordic's
    // operation_terminated_notify.
    fn execute_stop(self: *Radio, lifecycle: bool, initial_fault: ?Interface.FaultReason) Error!void {
        if (enhanced and self.operation == .tx) self.tx.receive_after = false;
        if (coex_enabled) {
            if (!self.coexistence().armed) {
                self.coex_abort(lifecycle);
                return;
            }
        }
        const first_result = self.resolve_first_result orelse self.queued;
        const old_phase = if (self.phase == .stopping) self.stopped_phase else self.phase;
        const sender_ack = old_phase == .ack_drain or
            (old_phase == .ack_rx and self.ramped);
        const close = self.commit_close();
        var failed = initial_fault != null or close.fault_reason() != null;
        if (initial_fault) |reason| self.record_fault(reason) else if (close.unexpected_disabled)
            self.record_fault(.unexpected_disabled);
        if (close.missing_capture and initial_fault != .missing_capture) self.record_fault(.missing_capture);
        self.disarm_deadline();
        const revoked = self.revoke_producers(.stop);
        var revocation_fault = initial_fault == .producer_revocation;
        if (!revoked or close.revocation_failed) {
            if (!revocation_fault) self.record_fault(.producer_revocation);
            revocation_fault = true;
            failed = true;
        }
        // A stuck CC0 launch route can issue TXEN even while RADIO is
        // quiescent. Stop its timer now and verify shutdown in teardown.
        if (!revoked) timer.TASKS_STOP.write_raw(1);
        const stopped = revoked and !self.close_wait_failed and self.stop_committed_radio();
        self.close_wait_failed = false;
        if (!stopped) self.judge_unstopped_tx();
        if (self.tx_attempt.capture_missing) {
            if (initial_fault != .missing_capture) self.record_fault(.missing_capture);
            failed = true;
        }
        if (!stopped) {
            if (revoked and initial_fault != .radio_timeout) self.record_fault(.radio_timeout);
            failed = true;
        }
        if (enhanced) self.reconcile_timed_start();
        var start: ?struct { tick: ?u64 } = if (self.staged_tx_start != null) .{ .tick = self.staged_tx_start } else null;
        self.staged_tx_start = null;
        if (self.operation == .tx and (old_phase == .tx or old_phase == .tx_cca)) {
            const marker = self.tx_marker();
            if (marker) |evidence| {
                const tick = self.tx_capture(evidence);
                if (tick == null) {
                    if (initial_fault != .missing_capture) self.record_fault(.missing_capture);
                    failed = true;
                }
                start = .{ .tick = tick };
            }
        }
        const completed_rx = if (coex_enabled and stopped and close.owned and close.fault_reason() == null and
            (sender_ack or self.coex_data_rx_arm()))
        blk: {
            switch (self.reconcile_rx_end(false)) {
                .incomplete => {},
                .missing_capture => {
                    if (initial_fault != .missing_capture) self.record_fault(.missing_capture);
                    failed = true;
                },
                .complete => |end| if (sender_ack) {
                    _ = self.save_sender_ack(end);
                } else {
                    const handoff = self.stopping_rx orelse RxHandoff{ .channel = self.listen_channel(), .request = self.arm_request };
                    self.deliver_completed_rx(handoff.channel, handoff.request, .suppress);
                    break :blk true;
                },
            }
            break :blk false;
        } else false;
        if (!stopped) {
            if (!coex_enabled) _ = self.retire_radio_power();
        }
        var retired = self.retire_arm();
        if (!retired) {
            if (!revocation_fault) self.record_fault(.producer_revocation);
            failed = true;
            timer.TASKS_STOP.write_raw(1);
            retired = self.retire_arm();
            if (!retired) self.quarantined = true;
        }
        if (stopped and retired) radio.PACKETPTR.write_raw(0);
        const seal = lifecycle or failed;
        if (coex_enabled) {
            if (seal) {
                if (failed) self.quarantined = true;
                self.coexistence().wanted = false;
                _ = self.coexistence().kick(.stop);
            }
        } else if (seal and !self.retire_lifecycle(!stopped)) failed = true;
        if (start) |evidence| self.queue_tx_start(if (failed) null else evidence.tick);
        if (self.pending_rx != null) {
            self.publish_pending_rx();
        } else if (close.owned and old_phase != .ack_rx and old_phase != .ack_drain) {
            if (!completed_rx) self.enqueue(.{ .rx_error = .aborted });
        }
        // A published frame above may have finished the one-shot. Snapshot
        // before a TX terminal can change the receiver's return policy.
        self.fault_receive = if (failed) self.receive_intent.for_recovery() else null;
        switch (self.operation) {
            .idle => {},
            .tx => self.finish_tx(self.tx.earned_terminal orelse if (sender_ack) .no_ack else .aborted),
            .ed => self.enqueue(.{ .ed_done = error.Aborted }),
            .cca => self.enqueue(.{ .cca_done = error.Aborted }),
        }
        self.operation = .idle;
        self.receive_intent.retire();
        self.poll_response = null;
        self.stopping_rx = null;
        self.after_auto_ack = null;
        self.rx_replacement = null;
        self.backoff_tick = null;
        self.tx_attempt = .{};
        self.phase = .off;
        if (enhanced and seal) self.stop_windows(true);
        const irq = microzig.cpu.interrupt;
        if (seal) {
            self.enabled = false;
            if (failed) self.clear_result_times(first_result);
            irq.clear_pending(.RADIO);
            irq.clear_pending(.TIMER3);
            if (coex_enabled) self.request_event_notification() else self.deliver_wake();
        } else {
            irq.clear_pending(.RADIO);
            irq.clear_pending(.TIMER3);
            if (enhanced and self.timing_active()) self.refresh_timing_compare();
            self.request_event_notification();
        }
        if (coex_enabled) {
            self.coexistence().continuation = .off;
            self.coex_cancel_rssi();
            self.coexistence().rssi_sample_at = null;
            self.coex_refresh_intent();
            self.coex_finished();
            if (self.coexistence().session.get() == .granted and !self.coexistence().wanted) _ = self.coexistence().kick(.stop);
        }
        if (failed) return if (lifecycle) error.HardwareFault else error.Aborted;
    }

    fn clear_result_times(self: *Radio, first: usize) void {
        for (first..self.queued) |position| {
            const index = (self.read_index + position) % event_capacity;
            switch (self.queue[index]) {
                .rx => self.rx_frames[index].metadata.timestamp_us = null,
                .tx_started => |*start| start.timestamp_us = null,
                .tx_done => |*done| {
                    done.timestamp = null;
                    if (done.acked) self.tx.earned_ack.?.metadata.timestamp_us = null;
                },
                else => {},
            }
        }
    }

    /// Update settings as one generation. Use receive() to select a channel.
    pub fn configure(self: *Radio, config: Config) Error!void {
        const cs = driver_mask(.configure, true);
        defer cs.leave();
        if (owner != self) return error.InvalidState;
        if (enhanced and self.operation == .tx and self.rx_settings.current().config.rx_on_when_idle != config.rx_on_when_idle) {
            var validated = config;
            validated.channel = self.rx_settings.current().config.channel;
            try validate(validated);
            self.tx.receive_after = false;
        }
        try self.normal();
        if (coex_enabled) {
            var validated = config;
            validated.channel = self.rx_settings.current().config.channel;
            try validate(validated);
            return self.coex_publish_settings(.{ .configure = validated });
        }
        const old_config = self.rx_settings.current().config;
        var settings = self.rx_settings.current().*;
        settings.config = config;
        settings.config.channel = old_config.channel;
        try validate(settings.config);
        try self.apply_settings_change(settings, old_config.rx_on_when_idle != config.rx_on_when_idle);
    }

    /// Close ordinary listening at an exchange boundary. The receive window
    /// registers belong to the timed receiver and remain armed.
    pub fn sleep_after_receive(ptr: *anyopaque, close_poll: bool) Error!void {
        comptime std.debug.assert(enhanced);
        const cs = driver_mask(.set_rx_on_when_idle, true);
        defer cs.leave();
        const self: *Radio = @ptrCast(@alignCast(ptr));
        try self.require_enabled();
        if (self.operation == .tx) {
            self.tx.receive_after = false;
            if (close_poll) self.tx.allow_poll_response = false;
        }
        try self.normal();
        self.receive_intent.retire();
        if (coex_enabled) {
            // Publish the policy and continuation together. An unarmed poll
            // has no frame to hand off before retiring its window.
            if (close_poll and !self.coexistence().armed) self.coex_retire_response();
            try self.coex_publish_settings(.{ .rx_on_when_idle = false });
        } else {
            self.rx_settings.edit().config.rx_on_when_idle = false;
            try self.publish_rx_settings();
        }
        if (close_poll and self.poll_response != null) {
            if (self.phase.receiving()) {
                self.expire_response();
                if (!self.enabled) return error.Aborted;
            } else if (coex_enabled) {
                // Settings publication may have yielded the grant.
                self.coex_retire_response();
                self.coex_refresh_intent();
            } else self.retire_response();
            return;
        }
        self.apply_idle_policy(false, self.delivered.window_arm == null, false);
    }

    pub fn transmit_with_poll_response(ptr: *anyopaque, request: *const Interface.TxRequest, allow_poll_response: bool) Error!void {
        return Dispatch.transmit_with_poll_response(ptr, request, allow_poll_response);
    }

    /// Preserve the old channel until the frame and its ACK have completed.
    pub fn receive_after_exchange(ptr: *anyopaque, channel: u8) Error!void {
        return request_receive_after_exchange(ptr, channel, false);
    }

    fn request_receive_after_exchange(ptr: *anyopaque, channel: u8, from_poll: bool) Error!void {
        comptime std.debug.assert(enhanced and !coex_enabled);
        const cs = driver_mask(.receive, true);
        defer cs.leave();
        const self: *Radio = @ptrCast(@alignCast(ptr));
        try self.require_enabled();
        if (self.operation != .idle) return error.Busy;
        if (!valid_channel(channel)) return error.InvalidArgument;
        if (self.keep_active_receive(channel)) return self.normal();
        try self.normal();
        _ = try self.admission_tick();
        if (self.keep_active_receive(channel)) return;

        if (self.poll_response) |response| {
            if (channel == response.channel) {
                self.receive_intent.after_poll = channel;
                return;
            }
        }

        const needs_handoff = self.phase != .off and self.phase != .auto_ack;
        if (needs_handoff) {
            const close = self.commit_close();
            if (close.fault_reason()) |reason| {
                self.enter_fault(reason);
                return error.Aborted;
            }
            if (close.owned and self.stopping_rx == null)
                self.stopping_rx = .{ .channel = self.listen_channel(), .request = self.arm_request };
        }

        self.retire_response();
        const previous_channel = self.receive_intent.channel;
        self.select_receive(channel, null);
        self.receive_intent.from_poll = from_poll;
        if (self.phase == .off) {
            if (self.rx_replacement == null) self.begin_disabled(.rx);
        } else if (needs_handoff) {
            self.transition(.rx);
        }
        if (!self.enabled) {
            self.receive_intent.channel = previous_channel;
            return error.Aborted;
        }
    }

    pub fn receive_intent_channel(ptr: *anyopaque) ?u8 {
        const cs = driver_mask(.fault_pending, false);
        defer cs.leave();
        const self: *Radio = @ptrCast(@alignCast(ptr));
        const intent = if (self.enabled) self.receive_intent.for_recovery() else null;
        return if (intent) |rx| rx.channel else null;
    }

    pub fn is_quarantined(ptr: *anyopaque) bool {
        const cs = driver_mask(.fault_pending, false);
        defer cs.leave();
        const self: *Radio = @ptrCast(@alignCast(ptr));
        return owner == self and self.quarantined;
    }

    fn take_fault_receive(ptr: *anyopaque) ?FaultReceive {
        const cs = driver_mask(.fault_pending, false);
        defer cs.leave();
        const self: *Radio = @ptrCast(@alignCast(ptr));
        defer self.fault_receive = null;
        return self.fault_receive;
    }

    /// Restore the selected ordinary receive with its poll priority, or discard
    /// the snapshot when a newer request or a reset superseded it.
    pub fn recover_fault_receive(ptr: *anyopaque, restore: bool) Error!?u8 {
        const saved = take_fault_receive(ptr) orelse return null;
        if (!restore) return null;
        try request_receive_after_exchange(ptr, saved.channel, saved.from_poll);
        return saved.channel;
    }

    pub fn ieee802154_radio(self: *Radio) Interface {
        const cs = driver_mask(.ieee802154_radio, true);
        defer cs.leave();
        if (owner == self and self.enabled) _ = self.resolve();
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// Number of FIFO events published when this call takes the snapshot.
    /// A separately reported RX overrun is not a FIFO event.
    pub fn queued_event_count(self: *Radio) usize {
        const cs = driver_mask(.queued_event_count, false);
        defer cs.leave();
        if (owner != self) return 0;
        return self.queued;
    }

    fn record_receive(self: *Radio) void {
        self.next_request +%= 1;
        self.receive_intent.set_request(self.next_request);
    }

    fn restore_continuous_receive(self: *Radio) void {
        if (self.rx_settings.current().config.rx_on_when_idle) self.receive_intent.continuous();
    }

    fn select_receive(self: *Radio, channel: u8, retained: ?u64) void {
        self.receive_intent = .init(channel, self.rx_settings.current().config.rx_on_when_idle);
        if (retained) |id| self.receive_intent.set_request(id) else self.record_receive();
    }

    fn keep_active_receive(self: *Radio, channel: u8) bool {
        // A poll response and a scheduled window have independent ownership.
        if (self.poll_response != null or (enhanced and self.delivered.window_arm != null)) return false;
        // Resolve a completed exchange before deciding whether there is an
        // existing request to keep. A Receive after completion may start anew.
        if (self.phase == .auto_ack) {
            if (radio.EVENTS_PHYEND.raw != 0) return false;
        } else if (radio.EVENTS_END.raw != 0) return false;
        const active: RxHandoff = if (self.stopping_rx) |handoff|
            handoff
        else if (self.phase == .auto_ack and self.pending_rx != null)
            .{ .channel = self.pending_rx.?.metadata.channel, .request = self.pending_rx_request }
        else if (self.phase.receiving())
            .{ .channel = self.listen_channel(), .request = self.arm_request }
        else
            return false;
        if (active.channel != channel) return false;
        // An expired poll can retain a frame on the poll channel without
        // assigning it to ordinary RX. An explicit Receive may start there.
        if (self.receive_intent.channel != channel and active.request == null) return false;

        // Sleep or an idle-policy change can clear the intent while the old
        // arm still owns the frame. Return to that arm's request, including
        // when the channel has not changed. Rejection then leaves RX armed.
        if (!self.receive_intent.listens() or self.receive_intent.channel != channel) {
            self.select_receive(channel, active.request);
            if (active.request == null) {
                const request = self.receive_intent.request();
                if (self.stopping_rx) |*handoff| {
                    handoff.request = request;
                } else if (self.phase == .auto_ack) {
                    self.pending_rx_request = request;
                } else {
                    self.arm_request = request;
                }
            }
        }
        self.receive_intent.after_poll = null;
        self.receive_intent.cancel_close();
        return true;
    }

    fn consume_receive(self: *Radio, accepted: bool, request: ?u64, keep_listening: bool) void {
        if (!accepted or request == null or request != self.receive_intent.request()) return;
        if (!keep_listening or self.receive_intent.from_poll) self.receive_intent.clear_request();
    }

    fn idle_state(self: *const Radio) Interface.State {
        if (coex_enabled and !self.coexistence().armed)
            return if (self.idle_phase() == .rx) .receive else .sleep;
        const rx_live = self.packet_rx() or self.phase == .auto_ack or self.stopping_rx != null or
            self.receive_intent.request() != null or self.poll_response != null or self.replacement_rx() or (coex_enabled and self.coexistence().continuation == .rx);
        return if (rx_live) .receive else .sleep;
    }

    /// A departure earlier in this call left the radio off with its RX
    /// continuation saved. Report the RX that the pended dispatch will arm.
    fn replacement_rx(self: *const Radio) bool {
        return self.rx_replacement == .rx and self.idle_phase() == .rx;
    }

    fn ordinary_rx_intent(self: *const Radio) bool {
        return self.receive_intent.listens() or self.poll_response != null;
    }

    fn windows_can_listen(self: *const Radio) bool {
        return (self.operation == .idle or self.keeps_open_window()) and !self.ordinary_rx_intent() and
            (!coex_enabled or self.coexistence().rssi_intent == null);
    }

    fn keeps_open_window(self: *const Radio) bool {
        const waiting = self.waiting_tx() orelse return false;
        return waiting.keep_window and self.delivered.window != null;
    }

    fn desired_window(self: *const Radio) ?Window {
        return if (self.windows_can_listen()) self.delivered.window else null;
    }

    fn idle_phase(self: *const Radio) Phase {
        if (enhanced) return if (self.enabled and (self.ordinary_rx_intent() or self.desired_window() != null)) .rx else .off;
        return if (self.enabled and self.ordinary_rx_intent()) .rx else .off;
    }

    fn listen_channel(self: *const Radio) u8 {
        if (enhanced) if (self.delivered.window_arm) |window| return window.channel;
        return if (self.poll_response) |response| response.channel else if (self.backoff_listening) self.tx.channel else self.receive_intent.channel;
    }

    fn require_enabled(self: *const Radio) Error!void {
        if (owner != self or !self.enabled or (coex_enabled and self.coexistence().session.get() == .closing)) return error.InvalidState;
    }

    fn apply_settings_change(self: *Radio, settings: RxSettings, start_rx_if_idle: bool) Error!void {
        const enabled = settings.config.rx_on_when_idle;
        const closing = self.rx_settings.current().config.rx_on_when_idle and !enabled;
        self.rx_settings.edit().* = settings;
        try self.publish_rx_settings();
        self.apply_idle_policy(enabled, closing, start_rx_if_idle);
    }

    inline fn apply_idle_policy(self: *Radio, enabled: bool, closing: bool, start_rx_if_idle: bool) void {
        if (self.enabled and enabled and start_rx_if_idle) self.receive_intent.continuous();
        if (coex_enabled and !self.coexistence().armed) {
            if (closing) self.receive_intent.retire();
            self.coex_refresh_intent();
            return;
        }
        if (closing) {
            self.receive_intent.retire();
            if (self.enabled and self.poll_response == null and
                (self.phase.receiving() or (self.phase == .backoff and self.backoff_listening)))
            {
                self.receive_intent.close();
                pend_dispatch();
            }
        } else if (self.enabled and enabled and start_rx_if_idle) {
            if ((self.operation == .idle or (enhanced and self.waiting_tx() != null)) and self.phase == .off and self.rx_replacement == null)
                self.begin_disabled(.rx);
            // Dispatch rebinds a window's arm to idle RX.
            if (enhanced and self.delivered.window_arm != null) pend_dispatch();
            if (self.phase == .backoff and !self.backoff_listening) {
                self.backoff_listening = true;
                self.start_rx(.{});
            }
        }
    }

    fn rssi_contention(self: *Radio) Error {
        const address = self.read_capture(end_cc) orelse {
            self.enter_fault(.missing_capture);
            return error.Aborted;
        };
        if (self.poll_response) |response|
            if (!response.includes_address(address)) return error.InvalidState;
        return error.Busy;
    }

    const SettingsEdit = union(enum) {
        configure: Config,
        rx_on_when_idle: bool,
        pan_id: u16,
        short_address: if (enhanced) union(enum) { primary: u16, alternate: ?u16, accept_unaddressed: bool } else u16,
        extended_address: [8]u8,
        pan_coordinator: bool,
        promiscuous: bool,
        deliver_bad_fcs: bool,
        tx_power: i8,
        cca_threshold: i8,
        src_match_enabled: bool,
        add_src_match: Interface.Address,
        remove_src_match: Interface.Address,
        clear_src_match: Interface.AddressKind,
    };

    fn coex_publish_settings(self: *Radio, change: SettingsEdit) Error!void {
        if (@import("builtin").is_test) microzig.Fixture.before_settings_publish();
        const cutover = if (self.rx_armed()) blk: {
            const tick = counter_now();
            if (@import("builtin").is_test) microzig.Fixture.after_settings_tick();
            break :blk if (self.rx_settings.has_room(tick)) tick else try self.wait_settings_cutover(tick);
        } else null;
        // Waiting can run another entry. Apply only this entry's edit to
        // the generation that is current with the reacquired mask held.
        const versions = &self.rx_settings;
        var settings = versions.current().*;
        const was_listening = settings.config.rx_on_when_idle;
        switch (change) {
            .configure => |config| {
                const channel = settings.config.channel;
                settings.config = config;
                settings.config.channel = channel;
            },
            .rx_on_when_idle => |value| settings.config.rx_on_when_idle = value,
            .pan_id => |value| settings.config.pan_id = value,
            .short_address => |value| if (enhanced) {
                switch (value) {
                    .primary => |address| settings.config.short_address = address,
                    .alternate => |address| settings.addresses.alternate = address,
                    .accept_unaddressed => |accept| settings.addresses.accept_unaddressed = accept,
                }
            } else {
                settings.config.short_address = value;
            },
            .extended_address => |value| settings.config.extended_address = value,
            .pan_coordinator => |value| settings.pan_coordinator = value,
            .promiscuous => |value| settings.config.promiscuous = value,
            .deliver_bad_fcs => |value| settings.deliver_bad_fcs = value,
            .tx_power => |value| settings.config.tx_power = value,
            .cca_threshold => |value| settings.config.cca_threshold = value,
            .src_match_enabled => |value| settings.sources.enabled = value,
            .add_src_match => |address| try switch (address) {
                .short => |value| SourceMatch.add(&settings.sources.short, value),
                .extended => |value| SourceMatch.add(&settings.sources.extended, value),
            },
            .remove_src_match => |address| try switch (address) {
                .short => |value| SourceMatch.remove(&settings.sources.short, value),
                .extended => |value| SourceMatch.remove(&settings.sources.extended, value),
            },
            .clear_src_match => |kind| switch (kind) {
                .short => settings.sources.short = @splat(null),
                .extended => settings.sources.extended = @splat(null),
            },
        }
        if (cutover == null) versions.reset_arm(0);
        const tick = cutover orelse 0;
        if (versions.entries[versions.index(versions.count - 1)].tick != tick) versions.count += 1;
        versions.entries[versions.index(versions.count - 1)] = .{ .tick = tick, .settings = settings };
        if (change == .configure or change == .rx_on_when_idle) {
            const listening = settings.config.rx_on_when_idle;
            self.apply_idle_policy(listening, was_listening and !listening, change == .rx_on_when_idle or !was_listening);
        }
    }

    fn publish_rx_settings(self: *Radio) Error!void {
        if (@import("builtin").is_test) microzig.Fixture.before_settings_publish();
        const cutover = if (self.rx_armed()) blk: {
            const tick = counter_now();
            if (@import("builtin").is_test) microzig.Fixture.after_settings_tick();
            break :blk if (self.rx_settings.has_room(tick)) tick else try self.wait_settings_cutover(tick);
        } else null;
        if (cutover == null) self.rx_settings.reset_arm(0);
        self.rx_settings.publish(cutover orelse 0);
    }

    fn wait_settings_cutover(self: *Radio, start: u32) Error!?u32 {
        const limit = start +% settings_history_us;
        // Releasing the mask lets the callback close the current arm.
        // The iteration limit still applies if TIMER3 stalls.
        for (0..transition_checks * 8) |_| {
            if (coex_enabled) {
                const mask: CoexMask = .{
                    .basepri = self.coexistence().outer_basepri,
                    .radio_owner = self,
                    .site = self.coexistence().outer_mask_site,
                };
                mask.leave();
                _ = CoexMask.take(mask.site).?;
            }
            try self.normal();
            const armed = self.rx_armed();
            const versions = &self.rx_settings;
            const can_retire = armed and versions.count == RxSettingsVersions.capacity and self.can_retire_settings_entry();
            const tick = counter_now();
            if (phy.tick_reached(tick, limit)) break;
            if (!armed) return null;
            if (versions.has_room(tick)) return tick;
            if (can_retire) {
                versions.oldest = versions.index(1);
                versions.count -= 1;
                return tick;
            }
        }
        self.enter_fault(.radio_timeout);
        return error.Aborted;
    }

    fn can_retire_settings_entry(self: *const Radio) bool {
        const versions = &self.rx_settings;
        const newest = versions.entries[versions.index(versions.count - 1)].tick;
        if (newest -% versions.entries[versions.oldest].tick <= settings_history_us) return false;
        const end = timer.CC[tx_sfd_cc].read().CC;
        if (end == self.capture_prime -% 1) {
            if (self.address_established or (self.close != null and self.close.?.owned) or
                radio.EVENTS_ADDRESS.raw != 0 or radio.EVENTS_END.raw != 0 or radio.EVENTS_DISABLED.raw != 0) return false;
            switch (radio.STATE.read().STATE) {
                .RxDisable, .Disabled => return false,
                else => {},
            }
            return true;
        }
        return end -% self.capture_prime >= versions.entries[versions.index(1)].tick -% self.capture_prime;
    }

    fn normal(self: *Radio) Error!void {
        if (coex_enabled and self.coexistence().session.get() == .closing) return error.InvalidState;
        if (self.enabled and !self.resolve()) return error.Aborted;
        if (@import("builtin").is_test) microzig.Fixture.after_normal();
    }

    // The final TIMER3 sample is the admission decision. The subsequent
    // DISABLED and ADDRESS reads determine only hardware ownership. A due
    // cutoff settles through NORMAL, or through Window expiry alone when a
    // departure earlier in this call left a saved replacement.
    fn admission_tick(self: *Radio) Error!bool {
        const tick = counter_now();
        const response = self.poll_response orelse return false;
        if (!response.due(tick)) return false;
        if (self.phase == .off and self.rx_replacement != null) {
            // A departure earlier in this call saved the replacement, and
            // the pended dispatch owns its setup. Only the cutoff is due,
            // and with the radio off its expiry commits no close.
            self.expire_response();
            return true;
        }
        try self.normal();
        return true;
    }

    fn reserve_completion(self: *Radio, comptime operation: Operation, retries: u8) Error!if (enhanced and operation == .tx) bool else void {
        var reservation: EventReservation = undefined;
        while (true) {
            if (coex_enabled and self.coex_defer_radio_decision()) return error.Busy;
            if (self.operation != .idle or self.phase == .auto_ack) return error.Busy;
            if (enhanced and self.delivered.window_arm != null) {
                // A window cannot refuse admission. Commit the existing RX
                // owner below and pass the operation through its handoff.
            } else if (self.close) |close| {
                if (close.owned) return error.Busy;
            } else if (self.rx_reserved and radio.EVENTS_ADDRESS.raw != 0) {
                const tick = self.address_capture() orelse {
                    self.enter_fault(.missing_capture);
                    return error.Aborted;
                };
                if (self.poll_response == null or self.poll_response.?.includes_address(tick))
                    return error.Busy;
            }
            reservation = self.reservation;
            try reservation.reserve(operation, self.queued + @intFromBool(self.rx_reserved), retries);
            if (!try self.admission_tick()) break;
        }
        const close = self.commit_close();
        if (close.fault_reason()) |reason| {
            self.enter_fault(reason);
            return error.Aborted;
        }
        if (close.owned and self.stopping_rx == null)
            self.stopping_rx = .{ .channel = self.listen_channel(), .request = self.arm_request };
        self.reservation = reservation;
        if (operation == .cca) self.cca_state = self.idle_state();
        self.operation = operation;
        // Restoring the idle policy can make a dormant channel continuous.
        const live_receive = if (enhanced and operation == .tx) self.receive_intent.listens() else {};
        self.restore_continuous_receive();
        if (coex_enabled) self.coex_timed_intent();
        return live_receive;
    }

    fn retire_response(self: *Radio) void {
        self.poll_response = null;
        self.receive_intent.after_poll = null;
    }

    fn coex_retire_response(self: *Radio) void {
        if (self.poll_response) |response| {
            if (self.deadline == response.end_deadline) {
                if (self.backoff_tick) |tick| self.arm_at(tick) else self.disarm_deadline();
            }
        }
        self.retire_response();
    }

    fn promote_response(self: *Radio) void {
        if (self.receive_intent.after_poll) |channel| {
            if (coex_enabled and channel != self.receive_intent.channel) self.coex_cancel_rssi();
            self.receive_intent.channel = channel;
            self.record_receive();
            self.receive_intent.from_poll = true;
        }
        if (coex_enabled) self.coex_retire_response() else self.retire_response();
    }

    fn expire_response(self: *Radio) void {
        if (self.poll_response == null) return;
        if (self.packet_rx() and self.phase != .ack_rx and self.phase != .ack_drain) {
            const close = self.commit_close();
            if (close.fault_reason()) |reason| {
                self.enter_fault(reason);
                return;
            }
            if (close.owned and self.stopping_rx == null)
                self.stopping_rx = .{ .channel = self.listen_channel(), .request = null };
        }
        self.promote_response();
        if (self.backoff_tick == null) self.disarm_deadline();
        self.request_event_notification();
        if (self.phase.receiving()) self.transition(.rx);
    }

    fn coex_pend_notification(self: *Radio) void {
        self.notify_pending = true;
        if (self.coexistence().timer_deferred) return;
        // With the protocol timer retired, TIMER3 is a software-only IRQ.
        // Verify the peripheral sources before exposing a quarantined line.
        if (!self.enabled) {
            if (self.coexistence().armed) return;
            if (timer.INTENSET.raw != 0) hal.ble.coex_reset_chip();
            microzig.cpu.interrupt.enable(.TIMER3);
        }
        if (self.notify != null) pend_dispatch();
    }

    fn request_event_notification(self: *Radio) void {
        if (coex_enabled) {
            self.coex_pend_notification();
            return;
        }
        self.notify_pending = true;
        if (self.enabled and self.notify != null) pend_dispatch();
    }

    fn report_overrun(self: *Radio) void {
        if (self.overrun == 0) {
            self.overrun_before = self.queued;
            self.request_event_notification();
        }
        self.overrun +|= 1;
    }

    fn enqueue(self: *Radio, event: Queued) void {
        std.debug.assert(self.enabled or (coex_enabled and self.quarantined));
        switch (event) {
            // The owner's frame or abort uses its arm's slot. Without one
            // the accounting is broken: the result is lost and counted.
            .rx, .rx_error => if (!self.reservation.has_rx_space(self.queued)) {
                self.record_fault(.event_reservation);
                self.report_overrun();
                return;
            },
            .tx_started => self.reservation.queue_start(),
            .tx_done, .ed_done, .cca_done => self.reservation.queue_terminal(),
        }
        const index = (self.read_index + self.queued) % event_capacity;
        self.queue[index] = event;
        self.queued += 1;
        self.request_event_notification();
    }

    fn take_event(self: *Radio) ?Interface.Event {
        if (self.fault) |fault| {
            self.fault = null;
            return .{ .fault = fault };
        }
        if (self.overrun != 0 and self.overrun_before == 0) {
            self.overrun = 0;
            return .{ .rx_error = .overrun };
        }
        if (self.queued == 0) return null;
        self.overrun_before -|= 1;
        self.starved_reported = false;
        const index = self.read_index;
        const event = &self.queue[index];
        self.read_index = (self.read_index + 1) % event_capacity;
        self.queued -= 1;
        switch (event.*) {
            .rx => return .{ .rx = self.deliver_frame(&self.rx_frames[index]) },
            .rx_error => |err| return .{ .rx_error = err },
            .tx_started => |start| return .{ .tx_started = start },
            .tx_done => |*done| {
                self.reservation.poll_terminal();
                const ack = if (done.acked) self.deliver_frame(&self.tx.earned_ack.?) else null;
                // The reservation preserves the TX header until this poll.
                if (enhanced and self.tx.plan.sent_header_len != 0) {
                    const len = self.tx.plan.sent_header_len;
                    @memcpy(self.delivered.header[0..len], self.tx.plan.sealed[0..len]);
                    return .{ .tx_done = .{
                        .status = done.status,
                        .timestamp_us = done.timestamp,
                        .ack = ack,
                        .sent_header = self.delivered.header[0..len],
                    } };
                }
                return .{ .tx_done = .{
                    .status = done.status,
                    .timestamp_us = done.timestamp,
                    .ack = ack,
                } };
            },
            .ed_done => |result| {
                self.reservation.poll_terminal();
                return if (result) |dbm| .{ .energy_scan_done = dbm } else |err| .{ .energy_scan_failed = err };
            },
            .cca_done => |result| {
                self.reservation.poll_terminal();
                return .{ .cca_done = result };
            },
        }
    }

    fn deliver_frame(self: *Radio, frame: *const Frame) Interface.RxFrame {
        const delivered = if (enhanced) &self.delivered.frame else &self.delivered;
        frame.copy_to(delivered);
        return delivered.view();
    }

    fn counter_now() u32 {
        return timer3.capture(now_cc);
    }

    fn sample_clock(self: *Radio, tick: u32) bool {
        const rtc_tick = if (coex_enabled) hal.time.get_rtc_ticks() else rtc.COUNTER.read().COUNTER;
        const elapsed = tick -% self.public_tick;
        if (elapsed == 0) {
            if (rtc_tick -% self.progress_rtc >= 64) {
                // PS v1.11 §§6.20, 6.30. Confirm with an independent RTC
                // sample across the wait, including the RTC's 24-bit wrap.
                for (0..transition_checks) |_| {
                    if (counter_now() != tick) return true;
                    if ((if (coex_enabled) hal.time.get_rtc_ticks() else rtc.COUNTER.read().COUNTER) -% rtc_tick >= 2) {
                        self.enter_fault(.clock_stalled);
                        return false;
                    }
                }
            }
        } else {
            self.public_time +|= elapsed;
            self.public_tick = tick;
            self.progress_rtc = rtc_tick;
        }
        return true;
    }

    fn timestamp(self: *Radio, capture: u32, lag: u32) u64 {
        const now = counter_now();
        return (self.public_time +| (now -% self.public_tick)) -| (now -% capture) -| lag;
    }

    fn timing_active(self: *const Radio) bool {
        const state = &self.delivered;
        return state.timed_tx != null or state.window != null or state.next_window != null or state.window_arm != null;
    }

    fn timing_now(self: *const Radio) u64 {
        return self.public_time +| (counter_now() -% self.public_tick);
    }

    fn waiting_tx(self: *const Radio) ?TimedTx {
        const timed = self.delivered.timed_tx orelse return null;
        return if (timed.launch == null and self.tx.earned_terminal == null) timed else null;
    }

    fn timed_route(self: *const Radio) bool {
        return if (self.delivered.timed_tx) |timed| timed.route else false;
    }

    fn timed_launch_time(self: *const Radio, timed: TimedTx) u64 {
        return timed.sfd -| (if (self.tx.csma_ca) phy.timed_rxen_to_sfd_us else phy.timed_txen_to_sfd_us);
    }

    fn timed_commit_time(self: *const Radio, timed: TimedTx) u64 {
        return self.timed_launch_time(timed) -| timed_launch_lead_us;
    }

    // CC1 wakes the earliest owner. Keep protocol and housekeeping deadlines
    // in software so a pending timed TX can coexist with a response cutoff.
    fn refresh_timing_compare(self: *Radio) void {
        const state = &self.delivered;
        const tick = counter_now();
        const now = self.public_time +| (tick -% self.public_tick);
        const half_range: u32 = (1 << 31) - 1;
        var distance: ?u32 = null;
        if (self.deadline) |other| {
            distance = if (phy.tick_reached(tick, other)) 0 else other -% tick;
        } else if (state.housekeeping_at) |housekeeping| {
            const remaining = housekeeping -% tick;
            distance = if (remaining <= 1 << 31) remaining else 0;
        }
        const window_end = if (state.window) |open| open.end else null;
        const next_start = if (state.next_window) |next| if (self.keeps_open_window()) null else next.start else null;
        const tx_boundary = if (self.waiting_tx()) |waiting|
            self.timed_commit_time(waiting) -| @as(u32, if (coex_enabled and !waiting.coex_requested) timed_grant_lead_us else 0)
        else
            null;
        for ([_]?u64{ window_end, next_start, tx_boundary }) |boundary| {
            if (boundary) |at| {
                const delay: u32 = @intCast(@min(at -| now, half_range));
                distance = @min(distance orelse delay, delay);
            }
        }
        if (distance) |delay| {
            const compare = tick +% delay;
            if (timer.CC[deadline_cc].raw != compare or timer.INTENSET.read().COMPARE1 != .Enabled)
                self.program_compare(deadline_cc, compare);
            if (delay == 0) pend_dispatch();
        } else {
            timer3.set_compare_interrupt(deadline_cc, false);
            timer3.clear_compare(deadline_cc);
        }
    }

    fn stop_windows(self: *Radio, lifecycle: bool) void {
        const state = &self.delivered;
        state.window = null;
        state.window_arm = null;
        state.window_cutoff = null;
        if (lifecycle or (state.next_window != null and state.next_window.?.start <= self.timing_now()))
            state.next_window = null;
    }

    fn bind_window_arm(self: *Radio) void {
        self.delivered.window_arm = self.desired_window();
        self.refresh_window_cutoff();
    }

    fn refresh_window_cutoff(self: *Radio) void {
        const state = &self.delivered;
        const arm = state.window_arm orelse return;
        const remaining = arm.end -| self.timing_now();
        state.window_cutoff = if (remaining < 1 << 31)
            self.public_tick +% @as(u32, @truncate(arm.end -% self.public_time))
        else
            null;
    }

    // Uses only the clock, so a deferred radio decision cannot hold it up.
    fn advance_windows(self: *Radio, now: u64) void {
        const state = &self.delivered;
        if (state.window) |open| if (open.end <= now) {
            if (self.keeps_open_window()) state.timed_tx.?.keep_window = false;
            state.window = null;
        };
        if (!self.keeps_open_window()) if (state.next_window) |next| if (next.start <= now) {
            state.next_window = null;
            if (next.end > now) state.window = next;
        };
    }

    fn service_windows(self: *Radio, now: u64, radio_available: bool) void {
        const state = &self.delivered;
        self.refresh_window_cutoff();
        self.advance_windows(now);
        const desired = self.desired_window();
        if (!radio_available) {
            if (coex_enabled and (self.operation == .idle or self.waiting_tx() != null) and self.coexistence().rssi_intent == null)
                self.coexistence().continuation = if (desired != null or self.ordinary_rx_intent()) .rx else .off;
            return;
        }
        if (self.rx_replacement != null) return;
        if (self.phase == .off and desired != null) {
            self.start_disabled_arm(.rx);
        } else if (self.phase == .rx and !std.meta.eql(state.window_arm, desired)) {
            // A frame that began in a gap between windows belongs to neither,
            // so the arm survives only a handover without one.
            const keep_arm = if (state.window_arm) |arm| if (desired) |next|
                arm.channel == next.channel and next.start <= arm.end
            else
                false else false;
            if (keep_arm) {
                state.window_arm = desired;
                self.refresh_window_cutoff();
            } else {
                self.transition(.rx);
            }
        }
    }

    fn ack_fits_waiting_tx(self: *Radio, end: u32, psdu_len: u8) bool {
        const timed = self.waiting_tx() orelse return true;
        const ack_end = self.timestamp(end, 0) +| (phy.ack_txen_us + phy.timed_txen_to_sfd_us +
            phy.sfd_to_frame_end_us(psdu_len));
        return ack_end < self.timed_commit_time(timed);
    }

    // Returns true when a due timed launch made the dispatch decision.
    fn service_timed_tx(self: *Radio, now: u64, radio_available: bool) bool {
        const timed = self.waiting_tx() orelse return false;
        const commit_at = self.timed_commit_time(timed);
        if (now < commit_at) {
            if (coex_enabled and !timed.coex_requested and now >= commit_at -| timed_grant_lead_us) {
                self.delivered.timed_tx.?.coex_requested = true;
                self.coex_refresh_intent();
            }
            return false;
        }
        const launch_at = self.timed_launch_time(timed);
        if (!radio_available or now >= launch_at or
            (self.phase == .auto_ack and radio.EVENTS_PHYEND.raw == 0))
        {
            self.finish_waiting_tx(.missed, radio_available);
            return true;
        }
        if (self.tx.plan.security != .none) {
            const key = self.tx.plan.live_key(&self.delivered.mac_state.shared.keys);
            if (key == null or self.tx.plan.counter_at_launch(key.?) == null) {
                self.finish_waiting_tx(.failed, radio_available);
                return true;
            }
        }
        if (self.phase == .auto_ack) self.service_auto_ack();
        if (!self.enabled) return true;

        if (self.phase == .rx or self.phase == .stopping) {
            const close = self.commit_close();
            if (close.fault_reason()) |reason| {
                self.enter_fault(reason);
                return true;
            }
            if (!self.quiesce_close()) return true;
            // The old capture route remains live through DISABLED. A
            // retained frame may have ended while its close was settling.
            if (close.owned and self.reconcile_rx_end(false) != .incomplete) {
                const rx = self.stopping_rx orelse RxHandoff{ .channel = self.listen_channel(), .request = self.arm_request };
                self.deliver_completed_rx(rx.channel, rx.request, .suppress);
                if (!self.enabled) return true;
                self.publish_pending_rx();
            } else if (close.owned) {
                self.enqueue(.{ .rx_error = .aborted });
            }
        }
        if (!self.retire_for_transition()) return true;
        self.rx_replacement = null;
        self.phase = .off;
        self.promote_response();
        const phase: Phase = if (self.tx.csma_ca) .tx_cca else .tx;
        self.tx.max_backoffs = 0;
        self.tx.be = self.rx_settings.current().config.min_be;
        if (self.timing_now() >= launch_at or (coex_enabled and
            coex.remaining(counter_now(), self.coexistence().read_timing().margin) <
                (launch_at -| self.timing_now()) + self.coex_need(phase)))
        {
            self.finish_tx(.missed);
            self.start_disabled_arm(.rx);
            return true;
        }
        self.delivered.timed_tx.?.launch = self.public_tick +% @as(u32, @truncate(launch_at -% self.public_time));
        if (coex_enabled) self.coex_timed_intent();
        self.start_disabled_arm(phase);
        return true;
    }

    fn finish_waiting_tx(self: *Radio, status: Interface.TxStatus, radio_available: bool) void {
        if (radio_available and self.phase == .auto_ack) {
            // The ACK still owns its frame and the radio. Publish that
            // disposition first, then apply the timed TX terminal.
            self.tx.earned_terminal = status;
            self.service_auto_ack();
            return;
        }
        const return_channel = self.receive_intent.after_poll orelse
            if (self.keeps_receive_after_tx()) self.receive_intent.channel else self.tx.channel;
        // A poll arm has no ordinary request token. Rebind it even on the
        // same channel or the first frame could not fulfill a promoted Receive.
        const rearm = radio_available and self.tx.receive_after and self.phase == .rx and
            (self.listen_channel() != return_channel or self.poll_response != null);
        if (rearm) {
            const close = self.commit_close();
            if (close.fault_reason()) |reason| {
                self.enter_fault(reason);
                return;
            }
            if (close.owned) self.stopping_rx = .{ .channel = self.listen_channel(), .request = self.arm_request };
        }
        self.finish_tx(status);
        if (rearm) {
            self.transition(.rx);
        } else if (self.ordinary_rx_intent() and self.phase == .off and self.rx_replacement == null) {
            if (radio_available) self.start_disabled_arm(.rx) else if (coex_enabled) {
                self.coexistence().continuation = .rx;
                self.coex_refresh_intent();
            }
        }
    }

    fn arm_timed_launch(self: *Radio, tick: u32, use_cca: bool) void {
        // The old owner was retired before packet setup. Clear the CC0
        // latch with read-back before enabling the new PPI route (§6.1).
        timer3.set_compare_interrupt(ack_launch_cc, false);
        timer3.set_compare(ack_launch_cc, tick);
        timer3.clear_compare(ack_launch_cc);
        if (use_cca) {
            ack_launch.connect(&timer.EVENTS_COMPARE[ack_launch_cc], &radio.TASKS_RXEN, null) catch unreachable;
        } else {
            ack_launch.connect(&timer.EVENTS_COMPARE[ack_launch_cc], &radio.TASKS_TXEN, null) catch unreachable;
        }
        // Reject a crossed tick before enabling the route, and check again
        // afterwards. A CC0 event only counts if the RADIO task took effect.
        if (!phy.tick_reached(counter_now(), tick -% coex.ack_arm_guard_us)) {
            self.delivered.timed_tx.?.route = true;
            self.ramped = true;
            ack_launch.enable();
            const armed_at = counter_now();
            const commit_tick = tick -% timed_launch_lead_us;
            self.delivered.mac_state.timing.launch_setup_us = armed_at -% commit_tick;
            if (!phy.tick_reached(armed_at, tick) or radio.STATE.read().STATE != .Disabled) return;
            // PPI delivery can trail the timer event. Give a routed task
            // the same bounded visibility check as a capture.
            for (0..capture_checks) |_| {
                if (radio.STATE.read().STATE != .Disabled) return;
            }
        }
        if (!self.retire_for_transition()) return;
        self.finish_tx(.missed);
        self.start_disabled_arm(.rx);
    }

    fn reconcile_timed_start(self: *Radio) void {
        if (self.delivered.timed_tx == null or self.phase != .tx and self.phase != .tx_cca or self.tx_attempt.launched) return;
        if (radio.EVENTS_ADDRESS.raw == 0 and radio.EVENTS_PHYEND.raw == 0) return;
        self.tx_attempt.launched = true;
        // The shortcut already started the frame. If the resolver did not
        // service TXREADY, the protected bytes were never sealed.
        self.tx_attempt.crypto_ok = self.tx.plan.security == .none and self.tx.plan.csl_offset == null;
    }

    fn release_timed_launch(self: *Radio) bool {
        if (!self.timed_route()) return true;
        if (!self.revoke_producers(.reuse_cc0)) {
            self.enter_fault(.producer_revocation);
            return false;
        }
        timer3.clear_compare(ack_launch_cc);
        self.delivered.timed_tx.?.route = false;
        return true;
    }

    fn disarm_deadline(self: *Radio) void {
        self.deadline = null;
        self.housekeeping = false;
        if (enhanced) self.delivered.housekeeping_at = null;
        if (enhanced and self.timing_active()) {
            self.refresh_timing_compare();
            return;
        }
        timer3.set_compare_interrupt(deadline_cc, false);
        timer3.clear_compare(deadline_cc);
    }

    fn program_compare(_: *Radio, comptime channel: u3, tick: u32) void {
        timer3.set_compare_interrupt(channel, false);
        if (!coex_enabled) timer3.clear_compare(channel);
        timer3.set_compare(channel, tick);
        if (coex_enabled) timer3.clear_compare(channel);
        timer3.set_compare_interrupt(channel, true);
        if (phy.tick_reached(counter_now(), tick)) microzig.cpu.interrupt.set_pending(.TIMER3);
    }

    fn arm_at(self: *Radio, tick: u32) void {
        self.deadline = tick;
        self.housekeeping = false;
        if (enhanced) self.delivered.housekeeping_at = null;
        if (enhanced and self.timing_active()) {
            self.refresh_timing_compare();
        } else self.program_compare(deadline_cc, tick);
    }

    fn arm_after(self: *Radio, delay_us: u32) void {
        self.arm_at(counter_now() +% delay_us);
    }

    const Close = struct {
        disabled: bool = false,
        unexpected_disabled: bool = false,
        owned: bool = false,
        address_tick: ?u32 = null,
        missing_capture: bool = false,
        revocation_failed: bool = false,
        watchdog: ?u32 = null,

        fn fault_reason(self: Close) ?Interface.FaultReason {
            if (self.revocation_failed) return .producer_revocation;
            if (self.unexpected_disabled) return .unexpected_disabled;
            if (self.missing_capture) return .missing_capture;
            return null;
        }
    };

    fn commit_close(self: *Radio) Close {
        return self.commit_close_kind(false);
    }

    fn commit_rx_completion(self: *Radio) Close {
        if (self.close) |close| return close;
        // Sample again at commitment. The earlier resolver slot check
        // may have found the slot still live.
        const slot_proceed = ((self.phase == .backoff and self.backoff_listening) or
            (coex_enabled and self.phase == .rx and self.rx_departure_phase(.rx) == .backoff)) and self.slot_due();
        return self.commit_close_kind(slot_proceed);
    }

    fn commit_close_kind(self: *Radio, slot_proceed: bool) Close {
        if (self.close) |close| return close;
        if (coex_enabled and !self.coexistence().armed and self.coexistence().session.get() != .ending)
            return .{};
        const sender = self.phase == .ack_rx or self.phase == .ack_drain;
        const cutoff = if (self.poll_response) |response| response.end_deadline else if (sender) self.sender_ack_cutoff() else if (enhanced) self.delivered.window_cutoff else null;
        var close = commit_boundary(&self.close, self, .{
            .buffer_missing = self.packet_rx() and !self.rx_reserved,
            .reserved = self.rx_reserved,
            .established = self.address_established,
            .cutoff = cutoff,
            .slot_proceed = slot_proceed,
        });
        // A committed RX close cannot acquire a later ADDRESS. Keep the
        // latch and route until its old arm is reconciled.
        if (self.rx_reserved) mask_radio(.{ .ADDRESS = .Enabled });
        if (self.ramped and close.owned and !close.disabled and !close.missing_capture) {
            if (!self.revoke_producers(.reuse_cc0)) {
                close.revocation_failed = true;
                self.close = close;
                return close;
            }
            close.watchdog = counter_now() +% retained_close_us;
            self.close = close;
            self.program_compare(ack_launch_cc, close.watchdog.?);
        }
        return close;
    }

    fn disabled_latch(_: *Radio) bool {
        if (@import("builtin").is_test) microzig.Fixture.before_disabled_read();
        return radio.EVENTS_DISABLED.raw != 0;
    }

    fn address_latch(_: *Radio) bool {
        if (@import("builtin").is_test) microzig.Fixture.before_address_read();
        const address = radio.EVENTS_ADDRESS.raw != 0;
        if (@import("builtin").is_test) microzig.Fixture.after_address_read();
        return address;
    }

    fn rx_armed(self: *const Radio) bool {
        return self.enabled and self.rx_reserved and (self.packet_rx() or self.stopping_rx != null);
    }

    fn packet_rx(self: *const Radio) bool {
        return self.phase.receiving() or self.phase == .ack_rx or self.phase == .ack_drain or
            (self.phase == .backoff and self.backoff_listening);
    }

    fn transition(self: *Radio, next: Phase) void {
        if (coex_enabled and !self.coexistence().armed) {
            self.coex_wait_for(next, self.coex_need(next), 0);
            if (next == .backoff) {
                const tick = self.backoff_tick orelse self.draw_slot();
                self.backoff_tick = tick;
                self.arm_at(tick);
            }
            return;
        }
        if (self.phase == .stopping) {
            self.after_stop = next;
            if (self.retained_close_ready()) {
                self.consume_disabled();
            } else if (self.enabled) {
                self.arm_retained_deadline();
            }
            return;
        }
        if (self.phase == .off and self.rx_replacement != null) {
            // The departure that saved this replacement ran in the same call.
            // Admission's ownership read left a quiet close record, so retire
            // it and make the admitted phase the sole saved continuation.
            if (!self.retire_for_transition()) return;
            self.rx_replacement = next;
            return;
        }
        const close = self.commit_close();
        if (close.fault_reason()) |reason| {
            self.enter_fault(reason);
            return;
        }
        const retain_rx = self.packet_rx() and close.owned;
        if (retain_rx) {
            if (!self.revoke_producers(.retain_rx)) {
                self.enter_fault(.producer_revocation);
                return;
            }
        } else if (!self.quiesce_close()) {
            return;
        }
        self.stopped_phase = self.phase;
        if (retain_rx and self.stopping_rx == null and self.phase != .ack_rx and self.phase != .ack_drain)
            self.stopping_rx = .{ .channel = self.listen_channel(), .request = self.arm_request };
        self.disarm_deadline();
        self.phase = .stopping;
        self.after_stop = next;
        if (retain_rx and !self.retained_close_ready()) {
            if (self.enabled) self.arm_retained_deadline();
            return;
        }
        self.consume_disabled();
    }

    const Revocation = enum { stop, close, retain_rx, reuse_cc0, retire };

    fn revoke_producers(self: *const Radio, mode: Revocation) bool {
        // PS v1.11 §§6.16 and 6.20. In a live close keep ADDRESS and
        // END captures until the saved evidence has been reconciled.
        var captures_revoked = true;
        if (mode == .retire) {
            tx_sfd_capture.disable();
            end_capture.disable();
            const tx_sfd_enabled = tx_sfd_capture.enabled();
            const end_enabled = end_capture.enabled();
            captures_revoked = !tx_sfd_enabled and !end_enabled;
        }
        const cancel_ack = (self.phase == .auto_ack or (enhanced and self.timed_route())) and
            (mode == .stop or mode == .close);
        var cc0_revoked = true;
        if (cancel_ack or mode == .reuse_cc0 or mode == .retire) {
            ack_launch.disable();
            cc0_revoked = !ack_launch.enabled();
        }
        if (mode == .reuse_cc0) return cc0_revoked;
        var shorts: @TypeOf(radio.SHORTS).underlying_type = switch (mode) {
            .stop, .retire => .{},
            .close => .{ .DISABLED_RSSISTOP = .Enabled },
            .retain_rx => rx_close_shorts,
            .reuse_cc0 => unreachable,
        };
        if (coex_enabled and mode == .retain_rx and self.coex_data_rx_arm()) shorts.ADDRESS_BCSTART = .Enabled;
        radio.SHORTS.write(shorts);
        const shorts_revoked = radio.SHORTS.raw == @as(u32, @bitCast(shorts));
        if (!captures_revoked or !cc0_revoked or !shorts_revoked) return false;
        if (cancel_ack or mode == .retire) {
            timer3.set_compare_interrupt(ack_launch_cc, false);
            timer3.clear_compare(ack_launch_cc);
        }
        return true;
    }

    fn stop_committed_radio(self: *Radio) bool {
        // A revoked trigger can latch without firing its task. Only
        // current-arm RADIO evidence decides whether to wait.
        const transmitting = self.phase == .tx or self.phase == .tx_cca;
        var stop: Stop = .{};
        switch (radio.STATE.read().STATE) {
            .Disabled => {
                if ((!self.ramped or (enhanced and self.timed_route())) and radio.EVENTS_READY.raw == 0 and
                    radio.EVENTS_TXREADY.raw == 0 and radio.EVENTS_RXREADY.raw == 0) return true;
            },
            .RxDisable, .TxDisable => {},
            else => if (transmitting) {
                stop = self.stop_and_capture();
            } else radio.TASKS_DISABLE.write_raw(1),
        }
        const disabled = wait_disabled();
        // Nothing can latch any more.
        if (transmitting) self.judge_tx_stop(stop);
        return disabled;
    }

    const Stop = struct {
        // A tick at which the radio had not stopped yet, as late as is known.
        not_before: ?u32 = null,
        capture_missing: bool = false,
    };

    /// Stop a transmission. One event both stops the radio and captures the tick
    /// (PS v1.11 §6.16 PPI, FORK), so the clock cannot advance between them.
    fn stop_and_capture(self: *const Radio) Stop {
        // Nothing may come between the ADDRESS check and the stop.
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (radio.EVENTS_ADDRESS.raw == 0) {
            // The end of the SFD is too far off to reach here, and the ACK
            // route may still be timing the CCA.
            radio.TASKS_DISABLE.write_raw(1);
            return .{};
        }
        const before = counter_now();
        ack_launch.disable();
        if (!ack_launch.enabled()) {
            timer3.set_compare(ack_launch_cc, self.capture_prime -% 1);
            ack_launch.connect(stop_event, &radio.TASKS_DISABLE, &timer.TASKS_CAPTURE[ack_launch_cc]) catch unreachable;
            ack_launch.enable();
            defer ack_launch.disable();
            stop_task.write_raw(1);
            // RADIO's state does not show that the capture is visible.
            for (0..capture_checks) |_| {
                const tick = timer.CC[ack_launch_cc].read().CC;
                if (capture_in_arm(self.capture_prime, tick, counter_now())) return .{ .not_before = tick };
            }
        }
        // The route may be what failed.
        radio.TASKS_DISABLE.write_raw(1);
        return .{ .not_before = before, .capture_missing = true };
    }

    /// ADDRESS precedes the end of the SFD, so it counts as a start only with
    /// proof that the radio got to that end. Proof, once found, stands.
    fn judge_tx_stop(self: *Radio, stop: Stop) void {
        if (enhanced) self.reconcile_timed_start();
        const attempt = &self.tx_attempt;
        if (attempt.stop == .proven or attempt.reported) return;
        attempt.stop = .unproven;
        if (radio.EVENTS_PHYEND.raw != 0) {
            attempt.stop = .proven;
        } else if (radio.EVENTS_ADDRESS.raw != 0) {
            const end = self.tx_sfd_end();
            if (stop.capture_missing or end == null) attempt.capture_missing = true;
            if (stop.not_before) |tick| {
                if (end != null and phy.tick_reached(tick, end.?)) attempt.stop = .proven;
            }
        }
    }

    // For a fault that keeps the radio from being stopped.
    fn judge_unstopped_tx(self: *Radio) void {
        if (self.phase != .tx and self.phase != .tx_cca) return;
        const now = counter_now();
        self.judge_tx_stop(.{ .not_before = if (radio.STATE.read().STATE == .Tx) now else null });
    }

    // A retained owner is allowed to finish on air. Once the arm departs
    // or its commit-time watchdog fires, require the original DISABLED.
    fn retained_close_ready(self: *Radio) bool {
        if (coex_enabled and self.coex_defer_radio_decision()) return false;
        if (radio.EVENTS_DISABLED.raw != 0) return true;
        if (radio.EVENTS_END.raw != 0) return self.finish_shortcut_close();
        if (!self.ramped) return false;
        const expired = if (self.close.?.watchdog) |deadline|
            timer3.compare_pending(ack_launch_cc) or phy.tick_reached(counter_now(), deadline)
        else
            false;
        if (enhanced and self.phase == .ack_drain and self.enhanced_ack_expected() and expired) {
            if (!self.quiesce_close()) return false;
            if (radio.EVENTS_END.raw == 0) self.close.?.owned = false;
            return true;
        }
        const departing = switch (radio.STATE.read().STATE) {
            .RxDisable, .Disabled => true,
            else => false,
        };
        if (!expired and !departing) return false;
        if (wait_disabled()) return true;
        self.fail_close_wait();
        return false;
    }

    fn finish_shortcut_close(self: *Radio) bool {
        if (coex_enabled and self.coex_defer_radio_decision()) return false;
        if (self.rx_armed()) mask_radio(.{ .END = .Enabled });
        const close = self.commit_rx_completion();
        if (close.fault_reason()) |reason| {
            self.enter_fault(reason);
            return false;
        }
        return self.quiesce_close();
    }

    // The fault executor takes over this same close on a failed wait.
    fn quiesce_close(self: *Radio) bool {
        if (!self.revoke_producers(.close)) {
            self.enter_fault(.producer_revocation);
            return false;
        }
        if (self.stop_committed_radio()) return true;
        self.fail_close_wait();
        return false;
    }

    fn fail_close_wait(self: *Radio) void {
        self.close_wait_failed = true;
        self.enter_fault(.radio_timeout);
    }

    fn arm_retained_deadline(self: *Radio) void {
        if (self.backoff_tick) |slot| {
            self.arm_at(slot);
        } else if (self.poll_response) |response| {
            self.arm_at(response.end_deadline);
        }
    }

    fn retire_arm(self: *Radio) bool {
        if (!self.revoke_producers(.retire)) return false;
        radio.INTENCLR.write(.{ .DISABLED = .Enabled });
        _ = radio.INTENCLR.raw;
        clear_disabled();
        self.disarm_deadline();
        if (coex_enabled and self.coexistence().rssi_sample_at != null) {
            self.coexistence().rssi_sample_at = null;
            self.coex_arm_agenda();
        }
        clear_phase_interrupts();
        self.rx_settings.reset_arm(0);
        self.close = null;
        self.receive_intent.cancel_close();
        self.ramped = false;
        self.rx_reserved = false;
        self.stopping_rx = null;
        self.rx_settled = false;
        self.address_established = false;
        self.rx_ready_tick = null;
        if (enhanced) {
            self.delivered.window_arm = null;
            self.delivered.window_cutoff = null;
            if (self.delivered.timed_tx) |*timed| timed.route = false;
        }
        self.backoff_listening = false;
        self.measurement_origin = null;
        self.measurement_result = null;
        radio.EVENTS_ADDRESS.write_raw(0);
        radio.EVENTS_END.write_raw(0);
        radio.EVENTS_PHYEND.write_raw(0);
        radio.EVENTS_EDEND.write_raw(0);
        radio.EVENTS_CCAIDLE.write_raw(0);
        radio.EVENTS_CCABUSY.write_raw(0);
        radio.EVENTS_READY.write_raw(0);
        radio.EVENTS_TXREADY.write_raw(0);
        radio.EVENTS_RXREADY.write_raw(0);
        _ = radio.EVENTS_RXREADY.raw;
        return true;
    }

    fn begin_disabled(self: *Radio, continuation: Phase) void {
        const requested = self.rx_departure_phase(continuation);
        if (coex_enabled and !self.coexistence().armed) {
            self.transition(requested);
            return;
        }
        if (requested == .ack_drain) {
            self.handle_ack_rx();
            return;
        }
        const handoff = self.stopping_rx;
        const backoff_departure = self.phase == .stopping and self.stopped_phase == .backoff;
        if (handoff) |rx| {
            if (!self.finish_retained_rx(rx)) return;
            if (self.phase == .auto_ack) {
                self.after_auto_ack = self.settle_departing_slot(requested, true);
                self.arm_retained_deadline();
                return;
            }
        }
        if (!self.retire_for_transition()) return;
        if (coex_enabled) {
            self.finish_rx_departure(requested, handoff != null, handoff != null, backoff_departure);
        } else if (backoff_departure or requested == .backoff or self.earned_tx_terminal() != null) {
            self.finish_backoff_rx(requested, handoff != null, handoff != null);
        } else {
            self.finish_rx_transition(requested, handoff != null);
        }
    }

    fn rx_departure_phase(self: *const Radio, next: Phase) Phase {
        if (coex_enabled and next == .rx and self.coexistence().waiting_for_procedure and
            self.coexistence().continuation == .backoff and self.earned_tx_terminal() == null)
            return .backoff;
        return next;
    }

    fn finish_rx_departure(self: *Radio, next: Phase, owned: bool, departs_rx: bool, backoff: bool) void {
        if (backoff or next == .backoff or self.earned_tx_terminal() != null) {
            self.finish_backoff_rx(next, owned, departs_rx);
        } else {
            self.finish_rx_transition(next, departs_rx);
        }
    }

    fn retire_for_transition(self: *Radio) bool {
        if (self.retire_arm()) return true;
        self.enter_fault(.producer_revocation);
        return false;
    }

    // Preview the post-commit capacity while preparing a replacement.
    // The caller still owns any staged results.
    const ArmSetup = struct {
        dequeue_fifo: bool = false,
    };

    fn finish_backoff_rx(self: *Radio, continuation: Phase, owned: bool, departs_rx: bool) void {
        // The old arm has retired. Keep its saved owner through the
        // slot decision after publication.
        const defer_setup = departs_rx or self.pending_rx != null;
        self.publish_pending_rx();
        if (@import("builtin").is_test) microzig.Fixture.backoff_departure(.published);
        const next = self.settle_departing_slot(continuation, owned);
        if (@import("builtin").is_test) microzig.Fixture.backoff_departure(.settled);
        self.resume_backoff_rx(next, defer_setup);
    }

    fn resume_backoff_rx(self: *Radio, continuation: Phase, departs_rx: bool) void {
        // Only the continuation crosses this boundary. Replacement setup
        // cannot charge another slot to the departing owner.
        if (@import("builtin").is_test) microzig.Fixture.backoff_departure(.released);
        const terminal = self.earned_tx_terminal();
        if (terminal) |status| self.finish_tx(status);
        if ((!departs_rx and terminal == null) or
            (enhanced and terminal != null and self.tx.receive_after and
                !(coex_enabled and self.coexistence().session.get() != .granted)))
        {
            self.start_disabled_arm(continuation);
            return;
        }
        self.defer_rx_replacement(continuation);
    }

    fn defer_rx_replacement(self: *Radio, continuation: Phase) void {
        self.phase = .off;
        radio.PACKETPTR.write_raw(0);
        self.rx_replacement = continuation;
        // The next dispatch must run even when no hook is installed.
        pend_dispatch();
    }

    fn finish_rx_transition(self: *Radio, continuation: Phase, departs_rx: bool) void {
        const defer_setup = departs_rx or self.pending_rx != null;
        self.publish_pending_rx();
        if (defer_setup) {
            self.defer_rx_replacement(continuation);
        } else {
            self.start_disabled_arm(continuation);
        }
    }

    fn start_disabled_arm(self: *Radio, continuation: Phase) void {
        self.start_replacement_arm(continuation, .{});
    }

    fn start_replacement_arm(self: *Radio, continuation: Phase, setup: ArmSetup) void {
        var requested = continuation;
        if (coex_enabled) {
            const slot = self.coexistence();
            const now = counter_now();
            const left = coex.remaining(now, slot.read_timing().margin);
            const starts_procedure = switch (continuation) {
                .tx, .tx_cca, .backoff, .ed, .cca => true,
                .rx => slot.waiting_for_procedure,
                else => false,
            };
            if (starts_procedure and self.coex_defer_due(now)) {
                self.coex_expire_operation();
                requested = .rx;
            }
            if (requested == .rx and slot.waiting_for_procedure and self.operation != .idle) {
                if (slot.extension_refused or self.coex_need(slot.continuation) > left) {
                    self.phase = .off;
                    if (slot.armed) self.coex_listen_while_waiting(left, setup);
                    return;
                }
                requested = slot.continuation;
            }
            const next = if (requested == .rx and slot.rssi_intent == null) self.idle_phase() else requested;
            const need = self.coex_need(next);
            if (enhanced and (next == .tx or next == .tx_cca) and self.delivered.timed_tx != null and
                (!slot.armed or slot.session.get() != .granted or need > left))
            {
                self.finish_tx(.missed);
                self.start_replacement_arm(.rx, setup);
                return;
            }
            if (!slot.armed or slot.session.get() != .granted or
                ((left == 0 or need > left) and next != .ack_rx and next != .ack_drain and next != .off))
            {
                self.coex_wait_for(next, need, left);
                return;
            }
            slot.continuation = next;
            slot.waiting_for_procedure = false;
            self.coex_refresh_intent();
        }
        self.tx_attempt = .{};
        const selected = if (coex_enabled) requested else continuation;
        const next = if (selected == .rx and !(coex_enabled and self.coexistence().rssi_intent != null)) self.idle_phase() else selected;
        self.phase = next;
        if (enhanced and next == .rx) self.bind_window_arm();
        if (coex_enabled) self.coex_arm_agenda();
        const channel = switch (next) {
            .ed, .cca => self.measurement_channel,
            .backoff, .tx, .tx_cca, .ack_rx => self.tx.channel,
            .rx => self.listen_channel(),
            else => self.receive_intent.channel,
        };
        radio.FREQUENCY.write(.{ .FREQUENCY = channel_frequency(channel) });

        switch (next) {
            .ed, .cca, .tx, .tx_cca => radio.INTENSET.write(.{ .DISABLED = .Enabled }),
            else => {},
        }
        switch (next) {
            .off => radio.PACKETPTR.write_raw(0),
            .rx, .ack_rx => self.start_rx(setup),
            .backoff => self.begin_backoff(setup),
            .tx, .tx_cca => self.start_tx(next == .tx_cca),
            .ed => {
                radio.EDCNT.write(.{ .EDCNT = @intCast(if (coex_enabled) 0 else self.ed_samples - 1) });
                radio.EVENTS_EDEND.write_raw(0);
                radio.INTENSET.write(.{ .READY = .Enabled, .EDEND = .Enabled });
                self.prime_captures();
                connect_capture(ack_launch, &radio.EVENTS_READY, ack_launch_cc);
                radio.SHORTS.write(.{ .READY_EDSTART = .Enabled, .EDEND_DISABLE = .Enabled });
                self.enable_rx();
            },
            .cca => {
                self.prepare_cca();
                self.prime_captures();
                connect_capture(ack_launch, &radio.EVENTS_RXREADY, ack_launch_cc);
                radio.INTENSET.write(.{ .RXREADY = .Enabled, .CCAIDLE = .Enabled, .CCABUSY = .Enabled });
                radio.SHORTS.write(.{
                    .RXREADY_CCASTART = .Enabled,
                    .CCAIDLE_STOP = .Enabled,
                    .CCABUSY_DISABLE = .Enabled,
                });
                self.enable_rx();
            },
            else => unreachable,
        }
        self.request_event_notification();
    }

    fn finish_retained_rx(self: *Radio, handoff: RxHandoff) bool {
        if (coex_enabled and self.coex_defer_radio_decision()) return false;
        const end_missing = if (coex_enabled)
            self.reconcile_rx_end(true) == .incomplete
        else
            radio.EVENTS_END.raw == 0 and !wait_event(&radio.EVENTS_END);
        if (end_missing) {
            self.enter_fault(.unexpected_disabled);
            return false;
        }
        self.deliver_completed_rx(handoff.channel, handoff.request, .allow);
        return self.enabled;
    }

    fn slot_due(self: *Radio) bool {
        const slot = self.backoff_tick orelse return false;
        if (coex_enabled and self.coexistence().denied_in_hold) return false;
        return phy.tick_reached(counter_now(), slot);
    }

    fn take_slot(self: *Radio) void {
        self.backoff_tick = null;
        self.disarm_deadline();
    }

    // This is the last point that can charge a slot to the departing owner.
    // A retry gets a new absolute deadline; the old slot cannot run again.
    fn settle_departing_slot(self: *Radio, requested: Phase, owned: bool) Phase {
        if (requested != .backoff or !self.slot_due()) return requested;
        self.take_slot();
        return if (owned) self.busy_assessment() else .tx_cca;
    }

    fn draw_slot(self: *Radio) u32 {
        // IEEE 802.15.4-2006 §7.5.1.4, as in Nordic random_backoff_start.
        const mask: u8 = @intCast((@as(u16, 1) << self.tx.be) - 1);
        const slots = self.random.random().int(u8) & mask;
        return counter_now() +% @as(u32, slots) * backoff_us;
    }

    fn begin_backoff(self: *Radio, setup: ArmSetup) void {
        const tick = self.backoff_tick orelse self.draw_slot();
        self.backoff_tick = tick;
        if (self.slot_due()) {
            self.take_slot();
            self.start_replacement_arm(.tx_cca, setup);
            return;
        }
        self.arm_at(tick);
        self.backoff_listening = self.rx_settings.current().config.rx_on_when_idle;
        if (self.backoff_listening) self.start_rx(setup);
    }

    fn set_packet(self: *Radio) void {
        if (!@import("builtin").is_test) asm volatile ("dmb" ::: .{ .memory = true });
        const address = @intFromPtr(&self.packet);
        radio.PACKETPTR.write(.{ .PACKETPTR = if (@import("builtin").is_test) @truncate(address) else address });
    }

    fn load_packet(self: *Radio, bytes: []const u8) void {
        self.packet[0] = @intCast(bytes.len + Interface.fcs_len);
        @memcpy(self.packet[1..][0..bytes.len], bytes);
        self.set_packet();
    }

    const Capture = union(enum) { unread, invalid, tick: u32 };

    fn prime_captures(self: *Radio) void {
        radio.EVENTS_ADDRESS.write_raw(0);
        radio.EVENTS_END.write_raw(0);
        radio.EVENTS_READY.write_raw(0);
        radio.EVENTS_RXREADY.write_raw(0);
        _ = radio.EVENTS_RXREADY.raw;
        self.capture_prime = counter_now();
        self.captures = @splat(.unread);
        inline for ([_]u3{ ack_launch_cc, tx_sfd_cc, end_cc }) |cc| {
            timer3.set_compare(cc, self.capture_prime -% 1);
            if (coex_enabled) timer3.clear_compare(cc);
        }
    }

    fn read_capture(self: *Radio, comptime cc: u3) ?u32 {
        if (coex_enabled) return self.find_capture(cc, true);
        const cached = &self.captures[
            switch (cc) {
                ack_launch_cc => 0,
                tx_sfd_cc => 1,
                end_cc => 2,
                else => @compileError("not a RADIO capture channel"),
            }
        ];
        switch (cached.*) {
            .tick => |tick| return tick,
            .invalid => return null,
            .unread => {},
        }
        for (0..capture_checks) |_| {
            const value = timer.CC[cc].read().CC;
            if (capture_in_arm(self.capture_prime, value, counter_now())) {
                cached.* = .{ .tick = value };
                return value;
            }
        }
        cached.* = .invalid;
        return null;
    }

    const RxEnd = union(enum) { incomplete, missing_capture, complete: u32 };

    // Keep the old arm and its PPI route until this check. A current-arm
    // capture can precede CPU visibility of END (PS v1.11 §§6.16, 6.20).
    fn reconcile_rx_end(self: *Radio, comptime expect_end: bool) RxEnd {
        if (self.rx_reserved) {
            if (self.find_capture(tx_sfd_cc, false)) |end| return .{ .complete = end };
        }
        if (radio.EVENTS_END.raw == 0 and !(expect_end and wait_event(&radio.EVENTS_END)))
            return .incomplete;
        return if (self.read_capture(tx_sfd_cc)) |end| .{ .complete = end } else .missing_capture;
    }

    fn find_capture(self: *Radio, comptime cc: u3, comptime required: bool) ?u32 {
        const cached = &self.captures[
            switch (cc) {
                ack_launch_cc => 0,
                tx_sfd_cc => 1,
                end_cc => 2,
                else => @compileError("not a RADIO capture channel"),
            }
        ];
        switch (cached.*) {
            .tick => |tick| return tick,
            .invalid => return null,
            .unread => {},
        }
        for (0..capture_checks) |_| {
            const value = timer.CC[cc].read().CC;
            if (!required and value == self.capture_prime -% 1) continue;
            if (capture_in_arm(self.capture_prime, value, counter_now())) {
                cached.* = .{ .tick = value };
                return value;
            }
        }
        if (required) cached.* = .invalid;
        return null;
    }

    fn address_capture(self: *Radio) ?u32 {
        return self.read_capture(end_cc);
    }

    fn start_rx(self: *Radio, setup: ArmSetup) void {
        radio.INTENSET.write(.{ .DISABLED = .Enabled });
        self.arm_request = if (self.phase == .rx and self.poll_response == null) self.receive_intent.request() else null;
        const queued = self.queued - @intFromBool(setup.dequeue_fifo);
        self.rx_reserved = self.phase == .ack_rx or self.reservation.has_rx_space(queued);
        radio.SHORTS.write(.{ .DISABLED_RSSISTOP = .Enabled });
        if (self.rx_reserved) {
            self.prime_captures();
            self.rx_settings.reset_arm(self.capture_prime);
            connect_capture(tx_sfd_capture, &radio.EVENTS_END, tx_sfd_cc);
            connect_capture(end_capture, &radio.EVENTS_ADDRESS, end_cc);
            if (self.phase != .ack_rx) connect_capture(ack_launch, &radio.EVENTS_RXREADY, ack_launch_cc);
            // RADIO anomaly 110 (Engineering A): disable after each RX frame.
            radio.SHORTS.write(.{
                .RXREADY_START = .Enabled,
                .ADDRESS_RSSISTART = .Enabled,
                .END_DISABLE = .Enabled,
                .DISABLED_RSSISTOP = .Enabled,
            });
            radio.INTENSET.write(.{ .END = .Enabled, .ADDRESS = .Enabled });
            if (coex_enabled and self.phase != .ack_rx) {
                // PS v1.11 §6.20, IEEE 802.15.4 packet format and bit counter.
                // ADDRESS is the end of SFD, then PHR and two FCF octets.
                radio.EVENTS_BCMATCH.write_raw(0);
                radio.BCC.write_raw(24);
                radio.SHORTS.modify_one("ADDRESS_BCSTART", .Enabled);
                radio.INTENSET.write(.{ .BCMATCH = .Enabled });
            }
            self.set_packet();
        } else {
            radio.PACKETPTR.write_raw(0);
        }
        const cutoff: ?u32 = switch (self.phase) {
            .ack_rx => self.sender_ack_cutoff(),
            .rx => if (self.poll_response) |response| response.end_deadline else null,
            .backoff => self.backoff_tick,
            else => unreachable,
        };
        if (self.phase != .backoff) {
            if (cutoff) |tick| {
                self.arm_at(tick);
            } else if (self.rx_reserved) {
                if (coex_enabled) {
                    self.housekeeping = true;
                    self.program_compare(deadline_cc, counter_now() +% (1 << 31));
                } else {
                    timer3.set_compare(deadline_cc, counter_now() +% (1 << 31));
                    timer3.clear_compare(deadline_cc);
                    self.housekeeping = true;
                    timer3.set_compare_interrupt(deadline_cc, true);
                }
                if (enhanced) {
                    self.delivered.housekeeping_at = timer.CC[deadline_cc].raw;
                    if (self.timing_active()) self.refresh_timing_compare();
                }
            }
        }
        // The setup above can cross the cutoff with IRQs masked. There is
        // no departing RX owner if this arm never issued RXEN.
        if (cutoff) |tick| {
            if (if (self.phase == .backoff) self.slot_due() else phy.tick_reached(counter_now(), tick)) {
                switch (self.phase) {
                    .ack_rx => {
                        if (!self.retire_for_transition()) return;
                        self.start_retry_or_finish();
                    },
                    .rx => {
                        if (!self.retire_for_transition()) return;
                        self.promote_response();
                        self.start_replacement_arm(.rx, setup);
                    },
                    .backoff => {
                        if (!self.retire_for_transition()) return;
                        self.take_slot();
                        self.start_replacement_arm(.tx_cca, setup);
                    },
                    else => unreachable,
                }
                return;
            }
        }
        if (enhanced) if (self.delivered.window_cutoff) |tick| {
            if (phy.tick_reached(counter_now(), tick)) {
                // No RXEN has run on this arm. The due window is retired
                // by the resolver before it selects another arm.
                if (!self.retire_for_transition()) return;
                self.phase = .off;
                pend_dispatch();
                return;
            }
        };
        // Nordic notify_no_rx_buffer: frames may be lost while RX listens
        // without a slot. Report once until poll frees one.
        if (!self.rx_reserved and !self.starved_reported) {
            self.starved_reported = true;
            self.report_overrun();
        }
        self.enable_rx();
    }

    fn enable_rx(self: *Radio) void {
        self.ramped = true;
        radio.TASKS_RXEN.write_raw(1);
    }

    fn psdu_payload_len(phr: u8) ?u8 {
        if (phr < Interface.fcs_len or phr > Interface.max_psdu_len) return null;
        return phr - Interface.fcs_len;
    }

    /// RXCRC holds the first bit on air in its most significant bit, while
    /// IEEE 802.15.4-2006 §7.2.1.9 sends each FCS octet least significant bit first.
    fn fcs_octets(rx_crc: u16) [Interface.fcs_len]u8 {
        return @bitCast(std.mem.nativeToLittle(u16, @bitReverse(rx_crc)));
    }

    /// The finished RX, read in place: `bytes` aliases the DMA buffer and is
    /// valid until the buffer is reused for the next RX or an ACK.
    fn received_frame(self: *Radio, channel: u8, deliver_bad_fcs: bool, end: u32) ?Interface.RxFrame {
        // PS v1.11 RADIO, Receive sequence and RXCRC. EasyDMA omits FCS,
        // appends LQI, and holds these samples until the next reception.
        const fcs_ok = radio.CRCSTATUS.read().CRCSTATUS == .CRCOk;
        if (!fcs_ok and !deliver_bad_fcs) return null;
        if (!@import("builtin").is_test) asm volatile ("dmb" ::: .{ .memory = true });
        const length = self.packet[0];
        const length_without_fcs = psdu_payload_len(length) orelse return null;
        return .{
            .bytes = self.packet[1..][0..length_without_fcs],
            .fcs = fcs_octets(@truncate(radio.RXCRC.read().RXCRC)),
            .fcs_ok = fcs_ok,
            .channel = channel,
            .rssi = if (radio.EVENTS_ADDRESS.raw != 0)
                read_rssi_dbm(self.adjustment)
            else
                -128,
            .lqi = correct_level(self.packet[1 + @as(usize, length_without_fcs)], self.adjustment) *| 4,
            .timestamp_us = self.timestamp(end, phy.rx_end_delay_us + phy.sfd_to_frame_end_us(length)),
        };
    }

    const AckPolicy = enum { allow, suppress, margin };

    fn deliver_completed_rx(self: *Radio, channel: u8, request: ?u64, comptime ack_policy: AckPolicy) void {
        if (!self.close.?.owned) return;
        const end = self.read_capture(tx_sfd_cc) orelse {
            self.enter_fault(.missing_capture);
            return;
        };
        const settings = self.rx_settings.at_end(end, self.capture_prime);
        const accepted = if (enhanced)
            self.deliver_enhanced_rx(channel, settings, end, ack_policy)
        else if (self.received_frame(channel, settings.deliver_bad_fcs, end)) |rx|
            self.accept_received_frame(&rx, settings.classify(rx.bytes, rx.fcs_ok, ack_policy != .suppress), ack_policy, {})
        else
            false;
        if (!self.enabled) return;
        if (accepted and settings.config.rx_on_when_idle) {
            self.consume_receive(true, request, true);
        } else if (accepted) {
            if (self.phase == .auto_ack) {
                self.consume_receive(true, request, false);
            } else {
                self.pending_rx_request = request;
            }
        }
    }

    fn handle_rx(self: *Radio) void {
        const next = self.rx_departure_phase(.rx);
        const owned = coex_enabled and self.close.?.owned;
        self.deliver_completed_rx(self.listen_channel(), self.arm_request, .allow);
        if (!self.enabled) return;
        if (self.phase == .auto_ack) {
            if (coex_enabled) self.after_auto_ack = self.settle_departing_slot(next, owned);
            self.arm_retained_deadline();
        } else if (self.retire_for_transition()) {
            if (coex_enabled) {
                self.finish_rx_departure(next, owned, true, false);
            } else {
                self.finish_rx_transition(.rx, true);
            }
        }
    }

    /// Return true once the frame is queued or has a queue slot waiting for its ACK.
    fn accept_received_frame(self: *Radio, rx: *const Interface.RxFrame, disposition: RxSettings.Disposition, comptime ack_policy: AckPolicy, _: void) bool {
        if (disposition == .reject) return false;

        // Only a reserved arm owns a frame, and its FIFO slot stays free
        // until the frame is published or the arm retires: only the
        // owner's frame or its abort uses that slot, and Transmit, ED and
        // CCA count it or refuse the owner (reserve_completion). A full
        // FIFO here is broken accounting, reported as a fault.
        if (!self.reservation.has_rx_space(self.queued)) {
            self.enter_fault(.event_reservation);
            return false;
        }
        Frame.store(&self.pending_rx, rx);
        if (disposition == .ack) {
            if (ack_policy == .margin) {
                self.coexistence().stats.acks_withheld +|= 1;
                return true;
            }
            const ack = disposition.ack;
            self.pending_rx.?.metadata.acked_with_frame_pending = ack.pending;
            const armed = self.arm_auto_ack(ack.sequence, ack.pending, ack.power);
            if (armed) return true;
            if (!self.enabled) return false;
        }
        return true;
    }

    inline fn deliver_enhanced_rx(self: *Radio, channel: u8, settings: *const RxSettings, end: u32, comptime ack_policy: AckPolicy) bool {
        const received = @call(.always_inline, received_frame, .{ self, channel, settings.deliver_bad_fcs, end }) orelse return false;
        var rx = received;
        var parsed: codec.frame.Header = undefined;
        const disposition = if (rx.fcs_ok and !settings.config.promiscuous and settings.uses_enhanced_filter(rx.bytes))
            settings.classify_enhanced(rx.bytes, ack_policy != .suppress, &parsed)
        else
            settings.classify(rx.bytes, rx.fcs_ok, ack_policy != .suppress);
        return self.accept_enhanced_rx(&rx, &disposition, ack_policy, &parsed, settings);
    }

    fn accept_enhanced_rx(self: *Radio, rx: *Interface.RxFrame, disposition: *const RxSettings.Disposition, comptime ack_policy: AckPolicy, parsed: *const codec.frame.Header, settings: *const RxSettings) bool {
        if (disposition.* != .ack or !disposition.ack.enhanced_ack or ack_policy != .allow)
            return self.accept_received_frame(rx, disposition.*, ack_policy, {});
        // Only a reserved arm owns a frame, and its FIFO slot stays free
        // until the frame is published or the arm retires: only the
        // owner's frame or its abort uses that slot, and Transmit, ED and
        // CCA count it or refuse the owner (reserve_completion). A full
        // FIFO here is broken accounting, reported as a fault.
        if (!self.reservation.has_rx_space(self.queued)) {
            self.enter_fault(.event_reservation);
            return false;
        }
        // The enhanced ACK has its own DMA buffer. Copy the received
        // bytes once the launch no longer depends on this CPU.
        rx.acked_with_frame_pending = disposition.ack.pending;
        self.arm_enhanced_ack(&disposition.ack, parsed, rx, &settings.config.extended_address) catch |err| {
            Frame.store(&self.pending_rx, rx);
            self.enter_fault(switch (err) {
                error.RetireFailed => .producer_revocation,
                error.DisableFailed => .radio_timeout,
            });
            return false;
        };
        Frame.store(&self.pending_rx, rx);
        return true;
    }

    fn arm_auto_ack(self: *Radio, sequence: u8, pending: bool, power: i8) bool {
        // Retire END before reusing the packet buffer for the ACK.
        mask_radio(.{ .END = .Enabled });

        // PS v1.11 RADIO and PPI. Schedule from captured END, allowing for
        // the END pipeline and fast ramp-up. Never arm an already late ACK.
        const end = self.read_capture(tx_sfd_cc) orelse return false;
        if (enhanced and !self.ack_fits_waiting_tx(end, 3 + Interface.fcs_len)) return false;
        if (coex_enabled and (self.coexistence().withhold_ack or self.coexistence().session.get() != .granted or
            coex.remaining(end, self.coexistence().read_timing().margin) < coex.ack_us))
        {
            self.coexistence().stats.acks_withheld +|= 1;
            return false;
        }
        const tick = end +% phy.ack_txen_us;
        if (phy.tick_reached(counter_now(), tick -% coex.ack_arm_guard_us)) return false;
        if (!self.retire_for_transition()) return false;
        ack_launch.connect(&timer.EVENTS_COMPARE[ack_launch_cc], &radio.TASKS_TXEN, null) catch unreachable;
        self.load_packet(&.{ if (pending) 0x12 else 0x02, 0x00, sequence });
        if (enhanced) self.delivered.mac_state.ack_crypto_ok = true;
        return self.launch_auto_ack(tick, power, false);
    }

    inline fn launch_auto_ack(self: *Radio, tick: u32, power: i8, comptime deferred_start: bool) bool {
        set_radio_power(power);
        radio.EVENTS_PHYEND.write_raw(0);
        radio.SHORTS.write(if (deferred_start) .{ .PHYEND_DISABLE = .Enabled } else tx_shorts);
        timer3.set_compare(ack_launch_cc, tick);
        timer3.clear_compare(ack_launch_cc);
        radio.INTENSET.write(.{ .DISABLED = .Enabled, .PHYEND = .Enabled });
        if (deferred_start) {
            if (coex_enabled and self.coexistence().withdrawing) {
                self.coexistence().stats.acks_withheld +|= 1;
                return false;
            }
            const left: i32 = @bitCast((tick -% (coex.ack_arm_guard_us + 1)) -% counter_now());
            if (left >= 0) {
                self.phase = .auto_ack;
                ack_launch.enable();
            }
            const timing = &self.delivered.mac_state.timing;
            timing.min_ack_arm_margin_us = @min(timing.min_ack_arm_margin_us orelse left, left);
            if (left < 0) timing.late_ack_arms +|= 1;
            return left >= 0;
        }
        if (phy.tick_reached(counter_now(), tick -% coex.ack_arm_guard_us)) return false;
        self.phase = .auto_ack;
        ack_launch.enable();
        return true;
    }

    fn arm_enhanced_ack(self: *Radio, ack: *const RxSettings.Ack, parsed: *const codec.frame.Header, rx: *Interface.RxFrame, extended: *const [8]u8) error{ RetireFailed, DisableFailed }!void {
        mask_radio(.{ .END = .Enabled });
        const end = self.read_capture(tx_sfd_cc) orelse return;
        if (!self.ack_fits_waiting_tx(end, coex.enhanced_ack_psdu)) return;
        if (coex_enabled and (self.coexistence().withhold_ack or self.coexistence().session.get() != .granted or
            coex.remaining(end, self.coexistence().read_timing().margin) < coex.ack_us))
        {
            self.coexistence().stats.acks_withheld +|= 1;
            return;
        }
        const tick = end +% phy.ack_txen_us;
        const state = &self.delivered.mac_state;
        const key = if (parsed.security) |aux|
            state.shared.keys.lookup(aux.key_index orelse return) orelse return
        else
            null;
        const counter = if (key) |secure| secure.available() orelse return else null;
        if (!self.retire_arm()) return error.RetireFailed;
        ack_launch.connect(&timer.EVENTS_COMPARE[ack_launch_cc], &radio.TASKS_TXEN, null) catch unreachable;
        radio.PACKETPTR.write(.{ .PACKETPTR = @truncate(@intFromPtr(&state.ack_packet)) });
        if (!self.launch_auto_ack(tick, ack.power, true)) return;

        // PS v1.11 §6.20 fast TX ramp, plus the IEEE 802.15.4 SHR and PHR.
        const ready = tick +% 40;
        if (is_test) if (self.delivered.ack_build_test_hook) |hook| hook(self);
        var csl: codec.ack.Csl = undefined;
        const csl_options = if (state.shared.csl) |*config| blk: {
            csl.config = config;
            csl.sample_us = state.shared.sample_us;
            csl.reference_us = self.timestamp(end, 0) +| (phy.ack_txen_us + 203 + 32);
            break :blk &csl;
        } else null;
        var probe: codec.ack.Probing = undefined;
        const built = codec.ack.build(state.ack_packet[1..], parsed, &.{
            .frame_pending = ack.pending,
            .counter = counter,
            .csl = csl_options,
            .probing = state.shared.probe_for(&parsed.source, rx, -100, &probe),
        }) catch return self.cancel_ack_ramp();
        state.ack_packet[0] = @intCast(built.len + Interface.fcs_len);
        if (key) |secure| {
            secure.next += 1;
            rx.ack_security = .{ .frame_counter = counter.?, .key_index = parsed.security.?.key_index.? };
        }
        if (!is_test) asm volatile ("dmb" ::: .{ .memory = true });
        if (!self.arm_ack_start(ready)) return self.cancel_ack_ramp();
        state.ack_crypto_ok = true;

        if (key) |secure| {
            const aux = parsed.security.?;
            const bytes = state.ack_packet[1..][0..built.len];
            state.ack_crypto_ok = self.seal_packet(secure, .{
                .extended = extended.*,
                .counter = counter.?,
                .level = aux.level,
            }, bytes[0..built.header_len], &.{}, bytes[built.header_len..], ready, true) == .sealed;
        }
    }

    fn arm_ack_start(self: *Radio, ready: u32) bool {
        const armed = blk: {
            if (radio.EVENTS_TXREADY.raw != 0) break :blk false;
            radio.SHORTS.write(tx_shorts);
            if (radio.EVENTS_TXREADY.raw == 0) break :blk true;
            // PS v1.11 §6.20, SHORTS and Radio states. A racing edge
            // either took the shortcut into TX or left the radio in
            // TXIDLE. Allow bounded visibility of the state transition.
            // The shortcut is the sole producer of START.
            for (0..capture_checks) |_| {
                if (radio.STATE.read().STATE == .Tx) break :blk true;
            }
            break :blk false;
        };
        const margin: i32 = @bitCast(ready -% counter_now());
        const timing = &self.delivered.mac_state.timing;
        timing.min_ack_start_margin_us = @min(timing.min_ack_start_margin_us orelse margin, margin);
        if (!armed) timing.late_ack_arms +|= 1;
        return armed;
    }

    fn cancel_ack_ramp(self: *Radio) error{ RetireFailed, DisableFailed }!void {
        // Stop produces DISABLED without PHYEND. The caller still owns
        // the RX disposition and takes its ordinary departure path.
        if (!self.revoke_producers(.stop)) return error.RetireFailed;
        if (!self.stop_committed_radio()) {
            self.close_wait_failed = true;
            return error.DisableFailed;
        }
        // The RX arm was retired before launch. The caller owns its continuation.
        self.phase = .off;
    }

    fn publish_pending_rx(self: *Radio) void {
        if (self.pending_rx) |*frame| {
            self.consume_receive(true, self.pending_rx_request, false);
            frame.settle_ack(frame.metadata.ack_sent);
            // Without RX space, enqueue drops the event, and the slot of a full
            // queue still belongs to an unread frame.
            if (self.reservation.has_rx_space(self.queued))
                frame.copy_to(&self.rx_frames[(self.read_index + self.queued) % event_capacity]);
            self.enqueue(.rx);
        }
        self.pending_rx = null;
        self.pending_rx_request = null;
    }

    fn prepare_cca(self: *const Radio) void {
        radio.EVENTS_CCAIDLE.write_raw(0);
        radio.EVENTS_CCABUSY.write_raw(0);
        radio.CCACTRL.write(.{
            .CCAMODE = switch (self.rx_settings.current().config.cca_mode) {
                .energy => .EdMode,
                .carrier => .CarrierMode,
                .carrier_and_energy => .CarrierAndEdMode,
                .carrier_or_energy => .CarrierOrEdMode,
                .energy_test => .EdModeTest1,
            },
            // Anomaly 153, Nordic nrf_802154_rssi_cca_ed_threshold_corrected_get.
            .CCAEDTHRES = correct_level(@intCast(@max(0, @as(i16, self.rx_settings.current().config.cca_threshold) - phy.ed_offset_dbm)), self.adjustment),
        });
    }

    fn start_tx(self: *Radio, use_cca: bool) void {
        if (enhanced and self.tx.plan.security != .none) {
            self.packet[0] = self.tx.len + Interface.fcs_len;
            @memcpy(self.packet[1..][0..self.tx.plan.payload], self.tx.bytes[0..self.tx.plan.payload]);
            @memset(self.packet[1..][self.tx.plan.payload..self.tx.len], 0);
            self.set_packet();
        } else self.load_packet(self.tx.bytes[0..self.tx.len]);
        set_radio_power(self.tx.power orelse self.rx_settings.current().config.tx_power);
        radio.EVENTS_TXREADY.write_raw(0);
        radio.EVENTS_ADDRESS.write_raw(0);
        radio.EVENTS_END.write_raw(0);
        radio.EVENTS_PHYEND.write_raw(0);
        self.prime_captures();
        if (enhanced and self.delivered.timed_tx == null and (self.tx.plan.security != .none or self.tx.plan.csl_offset != null)) {
            connect_capture(tx_sfd_capture, &radio.EVENTS_TXREADY, tx_sfd_cc);
        } else connect_capture(tx_sfd_capture, &radio.EVENTS_ADDRESS, tx_sfd_cc);
        connect_capture(end_capture, &radio.EVENTS_PHYEND, end_cc);
        radio.INTENSET.write(.{ .TXREADY = .Enabled, .PHYEND = .Enabled });
        const launch = if (enhanced and self.delivered.timed_tx != null) self.delivered.timed_tx.?.launch else null;
        if (use_cca) {
            self.prepare_cca();
            if (launch == null) connect_capture(ack_launch, &radio.EVENTS_RXREADY, ack_launch_cc);
            radio.INTENSET.write(.{ .RXREADY = .Enabled, .CCAIDLE = .Enabled, .CCABUSY = .Enabled });
            radio.SHORTS.write(.{
                .RXREADY_CCASTART = .Enabled,
                .CCAIDLE_STOP = .Enabled,
                .CCAIDLE_TXEN = .Enabled,
                .TXREADY_START = if (enhanced and launch != null) .Enabled else .Disabled,
                .CCABUSY_DISABLE = .Enabled,
                .PHYEND_DISABLE = .Enabled,
            });
            if (launch == null) self.enable_rx();
        } else {
            radio.SHORTS.write(if (enhanced and launch != null) tx_shorts else .{ .PHYEND_DISABLE = .Enabled });
            if (launch == null) {
                self.ramped = true;
                radio.TASKS_TXEN.write_raw(1);
            }
        }
        if (enhanced) if (launch) |tick| self.arm_timed_launch(tick, use_cca);
    }

    const SealResult = enum { sealed, late, cipher_failed };

    fn seal_packet(self: *Radio, key: *const mac.Key, nonce: codec.ccm.Nonce, header_bytes: []const u8, plain: []const u8, protected: []u8, start: u32, comptime ack: bool) SealResult {
        if (is_test) if (self.delivered.crypto_test_hook) |hook| hook(self, ack);
        const output = protected[0..plain.len];
        const tag = protected[plain.len..];
        mac.seal(key, nonce, header_bytes, plain, output, tag, if (is_test) self.delivered.crypto_test_fail else {}) catch return .cipher_failed;
        if (!is_test) asm volatile ("dmb" ::: .{ .memory = true });
        const done = counter_now();
        const timing = &self.delivered.mac_state.timing;
        const margin = mac.margin(start, header_bytes.len, done);
        if (ack) {
            timing.min_ack_margin_us = @min(timing.min_ack_margin_us orelse margin, margin);
        } else if (self.tx.len == Interface.max_frame_len) {
            timing.min_max_tx_margin_us = @min(timing.min_max_tx_margin_us orelse margin, margin);
        }
        return if (margin > 0 and radio.EVENTS_PHYEND.raw == 0) .sealed else .late;
    }

    /// True if the octets from `offset` on reached memory before DMA could read them.
    fn written_in_time(start: u32, offset: usize) bool {
        if (!is_test) asm volatile ("dmb" ::: .{ .memory = true });
        return mac.margin(start, offset, counter_now()) > 0 and radio.EVENTS_PHYEND.raw == 0;
    }

    fn launch_enhanced_tx(self: *Radio) void {
        const plan = &self.tx.plan;
        const ready = if (self.delivered.timed_tx) |timed|
            timed.launch.? +% ((if (self.tx.csma_ca) phy.timed_rxen_to_sfd_us else phy.timed_txen_to_sfd_us) - phy.timed_start_to_sfd_us)
        else blk: {
            const captured = self.read_capture(tx_sfd_cc) orelse {
                self.enter_fault(.missing_capture);
                return;
            };
            tx_sfd_capture.disable();
            self.captures[1] = .unread;
            timer3.set_compare(tx_sfd_cc, self.capture_prime -% 1);
            connect_capture(tx_sfd_capture, &radio.EVENTS_ADDRESS, tx_sfd_cc);
            break :blk captured;
        };
        const key = if (plan.security != .none) plan.live_key(&self.delivered.mac_state.shared.keys) else null;
        const counter = if (key) |secure| plan.counter_at_launch(secure) else null;
        if (plan.security != .none and (key == null or (!plan.sealed_ok and counter == null))) {
            self.reject_tx_launch();
            return;
        }

        // PS v1.11 §6.20: TXREADY marks the ramp; TASKS_START starts
        // transmission. Sample the clock next to the software START task.
        self.tx_attempt.launched = true;
        const start = if (self.delivered.timed_tx != null) ready else counter_now();
        if (self.delivered.timed_tx == null) radio.TASKS_START.write_raw(1);
        const period = if (self.delivered.mac_state.shared.csl) |config| config.period else 0;
        const phase = if (plan.csl_offset != null)
            codec.ack.csl_phase(period, (if (self.delivered.timed_tx) |timed| timed.sfd else self.timestamp(start, 0) +| phy.timed_start_to_sfd_us) +| (2 * phy.symbol_us), self.delivered.mac_state.shared.sample_us)
        else
            null;
        const reuse = plan.sealed_ok and if (plan.csl_offset) |offset|
            if (phase) |value|
                std.mem.readInt(u16, plan.sealed[offset..][0..2], .little) == value and
                    std.mem.readInt(u16, plan.sealed[offset + 2 ..][0..2], .little) == period
            else
                std.mem.eql(u8, plan.sealed[offset..][0..4], self.tx.bytes[offset..][0..4])
        else
            true;
        const bytes = self.packet[1..][0..self.tx.len];
        // The frame is already on air. DMA must find each octet written
        // below in memory, starting with the frame counter or the CSL IE.
        const first_written = if (plan.security != .none) plan.aux + 1 else plan.csl_offset.?;
        if (reuse) {
            @memcpy(bytes, plan.sealed[0..bytes.len]);
            self.tx_attempt.crypto_ok = written_in_time(start, first_written);
            return;
        }
        if (phase) |value| {
            const offset = plan.csl_offset.?;
            std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
            std.mem.writeInt(u16, bytes[offset + 2 ..][0..2], period, .little);
        }
        if (plan.security != .none) {
            const nonce_counter = counter orelse {
                // A retry whose CSL header changed needs a fresh counter.
                // Leave the protected bytes zero if the key is unavailable.
                self.tx_attempt.crypto_ok = false;
                return;
            };
            const secure = key.?;
            const payload = plan.payload;
            const counter_offset = plan.aux + 1;
            const fresh = plan.resend_counter == null;
            if (fresh) {
                secure.next += 1;
                plan.sent_header_len = payload;
                std.mem.writeInt(u32, bytes[counter_offset..][0..4], nonce_counter, .little);
            }
            const header_ok = written_in_time(start, first_written);
            const plain = self.tx.bytes[payload..plan.mic];
            const sealed = self.seal_packet(secure, .{
                .extended = self.rx_settings.current().config.extended_address,
                .counter = nonce_counter,
                .level = plan.level,
            }, bytes[0..payload], plain, bytes[payload..], start, false);
            self.tx_attempt.crypto_ok = header_ok and sealed == .sealed;
            if (fresh and sealed != .cipher_failed)
                self.delivered.mac_state.shared.record_tx_seal(secure, nonce_counter, bytes[0..payload], counter_offset, &plan.payload_digest);
            // A spent counter must be reported even if CCM* failed.
            @memcpy(plan.sealed[0..bytes.len], bytes);
            plan.sealed_ok = self.tx_attempt.crypto_ok;
        } else self.tx_attempt.crypto_ok = written_in_time(start, first_written);
    }

    fn reject_tx_launch(self: *Radio) void {
        const close = self.commit_close();
        if (close.fault_reason()) |reason| {
            self.enter_fault(reason);
            return;
        }
        if (!self.quiesce_close()) return;
        // A timed launch may already be on air.
        const start = if (self.tx_marker()) |marker| self.tx_capture(marker) else null;
        if (self.tx_attempt.capture_missing or (start == null and self.tx_marker() != null)) {
            self.enter_fault(.missing_capture);
            return;
        }
        if (start) |tick| self.report_tx_start(tick);
        if (!self.retire_for_transition()) return;
        self.finish_tx(.failed);
        self.start_disabled_arm(.rx);
    }

    fn start_attempt(self: *Radio) Phase {
        self.tx.backoffs = 0;
        self.tx.be = self.rx_settings.current().config.min_be;
        return Phase.first_tx_phase(self.tx.csma_ca, self.tx.max_backoffs);
    }

    fn tx_marker(self: *const Radio) ?TxAttempt.Marker {
        return self.tx_attempt.marker(.{
            .address = radio.EVENTS_ADDRESS.raw != 0,
            .phy_end = radio.EVENTS_PHYEND.raw != 0,
        });
    }

    fn tx_sfd_end(self: *Radio) ?u32 {
        return (self.read_capture(tx_sfd_cc) orelse return null) +% phy.tx_address_lead_us;
    }

    fn tx_capture(self: *Radio, marker: TxAttempt.Marker) ?u64 {
        const tick = (if (marker == .address) self.read_capture(tx_sfd_cc) else self.read_capture(end_cc)) orelse return null;
        return switch (marker) {
            .address => self.timestamp(tick, 0) +| phy.tx_address_lead_us,
            .phy_end => self.timestamp(tick, phy.sfd_to_frame_end_us(self.tx.len + Interface.fcs_len)),
        };
    }

    fn report_tx_start(self: *Radio, timestamp_us: ?u64) void {
        mask_radio(.{ .ADDRESS = .Enabled });
        self.tx_attempt.reported = true;
        self.queue_tx_start(timestamp_us);
    }

    fn queue_tx_start(self: *Radio, timestamp_us: ?u64) void {
        if (coex_enabled) {
            const now = counter_now();
            const tick = if (timestamp_us) |sent_at| now -% @as(u32, @truncate(self.public_time +| (now -% self.public_tick) -| sent_at)) else now;
            self.coex_progress(tick);
        }
        self.tx.attempts += 1;
        self.tx.timestamp = timestamp_us;
        self.enqueue(.{ .tx_started = .{ .timestamp_us = timestamp_us, .attempt = self.tx.attempts } });
    }

    fn earned_tx_terminal(self: *const Radio) ?Interface.TxStatus {
        return if (self.operation == .tx) self.tx.earned_terminal else null;
    }

    fn keeps_receive_after_tx(self: *const Radio) bool {
        return self.receive_intent.from_poll or
            (self.tx.preserve_pre_air_rx and self.tx.attempts == 0 and self.receive_intent.listens());
    }

    fn finish_tx(self: *Radio, status: Interface.TxStatus) void {
        if (enhanced) {
            if (self.delivered.timed_tx != null) self.restore_continuous_receive();
            self.delivered.timed_tx = null;
        }
        if (enhanced and self.tx.receive_after) {
            const versions = &self.rx_settings;
            versions.entries[versions.index(versions.count - 1)].settings.config.rx_on_when_idle = true;
            self.promote_response();
            if (self.keeps_receive_after_tx()) {
                self.receive_intent.continuous();
            } else self.select_receive(self.tx.channel, null);
            if (coex_enabled) self.coex_cancel_rssi();
        }
        self.tx.earned_terminal = null;
        self.operation = .idle;
        if (coex_enabled) {
            self.coexistence().waiting_for_procedure = false;
            self.coex_finished();
        }
        if (coex_enabled and self.backoff_tick != null and self.deadline == self.backoff_tick) {
            if (self.poll_response) |response| self.arm_at(response.end_deadline) else self.disarm_deadline();
        }
        self.backoff_tick = null;
        if (self.after_stop == .backoff or self.after_stop == .tx_cca) self.after_stop = .rx;
        if (self.after_auto_ack == .backoff or self.after_auto_ack == .tx_cca) self.after_auto_ack = .rx;
        self.enqueue(.{ .tx_done = .{ .status = status, .timestamp = self.tx.timestamp, .acked = self.tx.earned_ack != null } });
        if (enhanced and self.tx.plan.security != .none)
            std.crypto.secureZero(u8, self.tx.bytes[0..self.tx.len]);
    }

    fn enhanced_ack_expected(self: *const Radio) bool {
        return enhanced and self.tx.plan.version_2;
    }

    inline fn sender_ack_budget(self: *const Radio) u32 {
        return ack_wait_us + phy.rx_end_delay_us +
            if (self.enhanced_ack_expected()) phy.sfd_to_frame_end_us(coex.enhanced_ack_psdu) else 0;
    }

    fn sender_ack_cutoff(self: *const Radio) u32 {
        return self.tx.on_air_end +% (ack_wait_us + if (self.enhanced_ack_expected()) @as(u32, 0) else phy.rx_end_delay_us);
    }

    fn handle_tx(self: *Radio) void {
        if (coex_enabled) return self.coex_handle_tx();

        if (self.tx_attempt.launched and
            (radio.EVENTS_PHYEND.raw != 0 or wait_event(&radio.EVENTS_PHYEND)))
        {
            const start = if (self.tx_marker()) |marker| self.tx_capture(marker) orelse {
                self.enter_fault(.missing_capture);
                return;
            } else null;
            mask_radio(.{ .PHYEND = .Enabled });
            const end = self.read_capture(end_cc) orelse {
                self.enter_fault(.missing_capture);
                return;
            };
            if (!self.retire_for_transition()) return;
            self.tx.on_air_end = end;
            if (enhanced and !self.tx_attempt.crypto_ok) {
                if (start) |tick| self.queue_tx_start(tick);
                self.finish_tx(.failed);
                self.start_disabled_arm(.rx);
            } else if (self.tx.sequence != null) {
                // Anomaly 204: only switch to RX after DISABLED.
                // Delayed service can leave no live sender ACK window.
                self.staged_tx_start = start;
                if (phy.tick_reached(counter_now(), self.sender_ack_cutoff())) {
                    self.start_retry_or_finish();
                } else {
                    self.start_disabled_arm(.ack_rx);
                    self.publish_staged_tx_start();
                }
            } else {
                if (start) |tick| self.queue_tx_start(tick);
                self.finish_tx(.sent);
                self.start_disabled_arm(.rx);
            }
        } else {
            self.enter_fault(.unexpected_disabled);
        }
    }

    fn coex_handle_tx(self: *Radio) void {
        if (!self.tx_attempt.launched or
            (radio.EVENTS_PHYEND.raw == 0 and !wait_event(&radio.EVENTS_PHYEND)))
        {
            self.enter_fault(.unexpected_disabled);
            return;
        }
        mask_radio(.{ .PHYEND = .Enabled });
        const end = self.read_capture(end_cc) orelse {
            self.enter_fault(.missing_capture);
            return;
        };
        self.finish_transmitted(end, false);
    }

    fn finish_transmitted(self: *Radio, end: u32, comptime slot_ended: bool) void {
        const start = if (self.tx_attempt.marker(.{ .address = radio.EVENTS_ADDRESS.raw != 0, .phy_end = true })) |marker|
            self.tx_capture(marker) orelse {
                self.enter_fault(.missing_capture);
                return;
            }
        else
            null;
        if (!self.retire_for_transition()) return;
        self.tx.on_air_end = end;
        if (enhanced and !self.tx_attempt.crypto_ok) {
            if (start) |tick| self.queue_tx_start(tick);
            self.finish_tx(.failed);
            if (slot_ended) self.defer_rx_replacement(.rx) else self.start_disabled_arm(.rx);
        } else if (self.tx.sequence != null) {
            self.staged_tx_start = start;
            if (slot_ended) {
                self.publish_staged_tx_start();
                self.finish_missing_ack();
            } else if (phy.tick_reached(counter_now(), self.sender_ack_cutoff())) {
                self.start_retry_or_finish();
            } else {
                // Anomaly 204: only switch to RX after DISABLED.
                self.start_disabled_arm(.ack_rx);
                self.publish_staged_tx_start();
            }
        } else {
            if (start) |tick| self.queue_tx_start(tick);
            self.finish_tx(.sent);
            if (slot_ended) self.defer_rx_replacement(.rx) else self.start_disabled_arm(.rx);
        }
    }

    fn busy_assessment(self: *Radio) Phase {
        if (!self.tx.charge_busy(self.rx_settings.current().config.max_be)) {
            self.tx.earned_terminal = .channel_access_failure;
            self.backoff_tick = null;
            return .rx;
        }
        self.backoff_tick = self.draw_slot();
        return .backoff;
    }

    fn publish_staged_tx_start(self: *Radio) void {
        if (self.staged_tx_start) |tick| {
            self.staged_tx_start = null;
            self.queue_tx_start(tick);
        }
    }

    fn coex_expire_retry(self: *Radio) bool {
        if (self.tx.retries_left == 0 or !self.coex_defer_due(counter_now())) return false;
        self.coex_expire_operation();
        return true;
    }

    fn start_retry_or_finish(self: *Radio) void {
        if (coex_enabled) {
            self.publish_staged_tx_start();
            if (self.coex_expire_retry()) {
                self.start_disabled_arm(.rx);
                return;
            }
        }
        if (self.tx.retry()) {
            self.start_disabled_arm(self.start_attempt());
            self.publish_staged_tx_start();
        } else {
            self.publish_staged_tx_start();
            self.finish_tx(.no_ack);
            // No matching ACK means no response window or timed RX setup.
            self.start_disabled_arm(.rx);
        }
    }

    fn save_sender_ack(self: *Radio, end: u32) bool {
        if (!self.sender_ack_in_time(end)) return false;
        const rx = self.received_frame(self.tx.channel, false, end) orelse return false;
        if (!self.sender_ack_matches(rx.bytes)) return false;
        Frame.store(&self.tx.earned_ack, &rx);
        self.tx.earned_terminal = .acked;
        return true;
    }

    inline fn sender_ack_matches(self: *Radio, bytes: []const u8) bool {
        if (enhanced and self.enhanced_ack_expected()) {
            const sent = codec.frame.parse(self.tx.bytes[0..self.tx.len]) catch unreachable;
            return codec.frame.ack_matches(sent, bytes);
        }
        return header.ack_matches(bytes, self.tx.sequence.?) == true;
    }

    inline fn sender_ack_in_time(self: *Radio, end: u32) bool {
        if (enhanced and self.enhanced_ack_expected()) {
            const address = self.address_capture() orelse return false;
            return !phy.tick_reached(address, self.sender_ack_cutoff()) and
                end -% address <= phy.sfd_to_frame_end_us(coex.enhanced_ack_psdu) + phy.rx_end_delay_us;
        }
        return phy.completed_before(end -% self.tx.on_air_end, ack_wait_us);
    }

    fn poll_window_after_ack(self: *Radio, end: u32, ack_fcf: u8) ?PollResponse {
        if (!self.tx.allow_poll_response) return null;
        const settings = self.rx_settings.at_end(end, self.capture_prime);
        return PollResponse.after_ack(self.tx.channel, end, settings.config.rx_on_when_idle, self.tx.possible_data_request, ack_fcf);
    }

    fn handle_ack_rx(self: *Radio) void {
        const close = self.commit_close();
        if (close.fault_reason()) |reason| {
            self.enter_fault(reason);
            return;
        }
        if (coex_enabled) {
            return self.finish_sender_ack(if (close.owned) self.reconcile_rx_end(true) else .incomplete, close.owned);
        }
        if (close.owned) {
            if (radio.EVENTS_END.raw == 0 and !wait_event(&radio.EVENTS_END)) {
                self.enter_fault(.unexpected_disabled);
                return;
            }
            const end = self.read_capture(tx_sfd_cc) orelse {
                self.enter_fault(.missing_capture);
                return;
            };
            if (self.sender_ack_in_time(end)) {
                if (self.received_frame(self.tx.channel, false, end)) |rx| {
                    if (self.sender_ack_matches(rx.bytes)) {
                        Frame.store(&self.tx.earned_ack, &rx);
                        const window = self.poll_window_after_ack(end, rx.bytes[0]);
                        // Save the verified ACK before retiring its arm, as
                        // settle_auto_ack does, so a retirement fault
                        // still reports acked.
                        self.tx.earned_terminal = .acked;
                        if (!self.retire_for_transition()) return;
                        if (window) |response| {
                            if (!response.due(counter_now())) self.poll_response = response;
                        }
                        self.finish_tx(.acked);
                        self.resume_after_sender_ack();
                        return;
                    }
                }
                if (!self.enabled) return;
            }
        }
        if (!self.retire_for_transition()) return;
        if (self.tx.retry()) {
            self.defer_rx_replacement(self.start_attempt());
        } else {
            self.finish_tx(.no_ack);
            self.resume_after_sender_ack();
        }
    }

    fn coex_expire_sender_ack(self: *Radio) void {
        const close = self.commit_close();
        if (close.fault_reason()) |reason| {
            self.enter_fault(reason);
            return;
        }
        if (enhanced and self.enhanced_ack_expected() and close.owned) {
            self.retain_enhanced_ack(close);
            return;
        }
        if (!self.quiesce_close()) return;
        self.finish_sender_ack(if (close.owned) self.reconcile_rx_end(false) else .incomplete, false);
    }

    fn retain_enhanced_ack(self: *Radio, close: Close) void {
        if (!self.revoke_producers(.retain_rx)) {
            self.enter_fault(.producer_revocation);
            return;
        }
        self.phase = .ack_drain;
        if (self.retained_close_ready()) {
            self.consume_disabled();
            return;
        }
        if (!self.enabled) return;
        const end = close.address_tick.? +% (phy.sfd_to_frame_end_us(coex.enhanced_ack_psdu) + phy.rx_end_delay_us + 1);
        self.close.?.watchdog = end;
        self.program_compare(ack_launch_cc, end);
    }

    fn finish_sender_ack(self: *Radio, evidence: RxEnd, expect_end: bool) void {
        switch (evidence) {
            .incomplete => if (expect_end) {
                self.enter_fault(.unexpected_disabled);
                return;
            },
            .missing_capture => {
                self.enter_fault(.missing_capture);
                return;
            },
            .complete => |end| if (self.save_sender_ack(end)) {
                const window = self.poll_window_after_ack(end, self.tx.earned_ack.?.data[0]);
                if (!self.retire_for_transition()) return;
                if (window) |response| {
                    if (!response.due(counter_now())) self.poll_response = response;
                }
                self.finish_tx(.acked);
                self.resume_after_sender_ack();
                return;
            },
        }
        self.finish_ack_rx();
    }

    fn finish_ack_rx(self: *Radio) void {
        if (!self.retire_for_transition()) return;
        self.finish_missing_ack();
    }

    fn finish_missing_ack(self: *Radio) void {
        if (coex_enabled and self.coex_expire_retry()) {
            self.defer_rx_replacement(.rx);
            return;
        }
        if (self.tx.retry()) {
            self.defer_rx_replacement(self.start_attempt());
        } else {
            self.finish_tx(.no_ack);
            self.resume_after_sender_ack();
        }
    }

    inline fn resume_after_sender_ack(self: *Radio) void {
        if (enhanced and self.tx.receive_after and
            !(coex_enabled and self.coexistence().session.get() != .granted))
        {
            self.start_disabled_arm(.rx);
        } else self.defer_rx_replacement(.rx);
    }

    fn next_after_auto_ack(self: *Radio) Phase {
        defer self.after_auto_ack = null;
        return self.after_auto_ack orelse .rx;
    }

    fn resolve(self: *Radio) bool {
        if (!self.enabled) return true;
        // Fault takeover may also need to clear results produced earlier
        // in this dispatch. The pended replacement opens a new scope.
        std.debug.assert(self.resolve_first_result == null);
        self.resolve_first_result = self.queued;
        defer self.resolve_first_result = null;
        return self.resolve_enabled();
    }

    fn resolve_enabled(self: *Radio) bool {
        const now = counter_now();
        if (!self.sample_clock(now)) return false;
        const has_timing = enhanced and self.timing_active();
        defer if (has_timing and self.enabled) self.refresh_timing_compare();
        if (coex_enabled) {
            const slot = self.coexistence();
            if (slot.h10_fault) {
                slot.h10_fault = false;
                self.enter_fault(.radio_reset);
                return false;
            }
            if (!slot.armed) {
                const deadline_owner = self.backoff_tick orelse if (self.poll_response) |response| response.end_deadline else null;
                if (deadline_owner) |tick| {
                    if (self.deadline != tick) self.arm_at(tick);
                } else self.disarm_deadline();
            } else if (self.deadline == null and !self.housekeeping) {
                self.disarm_deadline();
            }
            if (self.phase != .auto_ack and (!enhanced or !self.timed_route()) and (self.close == null or self.close.?.watchdog == null)) {
                timer3.set_compare_interrupt(ack_launch_cc, false);
                timer3.clear_compare(ack_launch_cc);
            }
            if (self.coex_defer_radio_decision()) return true;
            self.coex_agenda(now);
            const granted = @atomicRmw(bool, &slot.extension_granted, .Xchg, false, .acquire);
            self.coex_apply_denial();
            if (!slot.armed) {
                if (self.poll_response) |response| {
                    if (response.due(now)) {
                        self.promote_response();
                    }
                }
                if (slot.continuation == .backoff and self.slot_due()) {
                    self.take_slot();
                    slot.continuation = .tx_cca;
                    if (!self.rx_settings.current().config.csma_wait_for_slot) self.coex_denied();
                }
                if (has_timing) {
                    _ = self.service_timed_tx(self.timing_now(), false);
                    self.service_windows(self.timing_now(), false);
                }
                self.coex_refresh_intent();
                return self.enabled;
            }
            if (self.coex_defer_radio_decision()) return true;
            if (granted) {
                const finished = @atomicLoad(u32, &slot.extension_finished_at, .monotonic);
                slot.stats.longest_readmit_us = @max(slot.stats.longest_readmit_us, counter_now() -% finished);
                self.coex_admit();
            }
            self.coex_sample_rssi();
        }

        if (self.packet_rx() and !self.rx_reserved and self.close == null and radio.EVENTS_DISABLED.raw != 0) {
            _ = self.commit_close();
            self.enter_fault(.unexpected_disabled);
            return false;
        }
        if (!coex_enabled) if (self.temp_deadline) |tick| {
            if (phy.tick_reached(now, tick)) {
                if (self.temp_started and temp.EVENTS_DATARDY.raw != 0) {
                    self.adjustment = temperature_adjustment(@bitCast(temp.TEMP.read().TEMP));
                    if (!self.retire_temperature()) {
                        self.enter_fault(.temp_retirement);
                        return false;
                    }
                    start_temperature_sample();
                    self.temp_started = true;
                }
                self.temp_deadline = now +% temperature_sample_us;
                self.program_compare(temperature_cc, self.temp_deadline.?);
            }
        };
        if (has_timing) {
            _ = self.service_timed_tx(self.timing_now(), true);
            if (!self.enabled) return false;
            self.service_windows(self.timing_now(), true);
            if (!self.enabled) return false;
        }
        if (self.rx_replacement) |next| {
            self.rx_replacement = null;
            if (next == .rx) {
                if (self.poll_response) |response| {
                    if (response.due(counter_now())) self.promote_response();
                }
            }
            self.start_disabled_arm(next);
            if (!self.enabled) return false;
        }
        for (0..2 + max_frame_retries + 5) |_| {
            if (self.poll_response) |response| {
                if (response.due(counter_now())) self.expire_response();
                if (!self.enabled) return false;
                if (self.rx_replacement != null) return true;
            }
            const old_phase = self.phase;
            const old_deadline = self.deadline;
            if (coex_enabled and self.phase == .rx and self.coexistence().continuation == .backoff and
                !self.coex_defer_radio_decision() and self.slot_due())
            {
                self.service_slot();
                if (!self.enabled) return false;
                if (self.rx_replacement != null) return true;
            }
            self.service_phase();
            if (!self.enabled) return false;
            if (self.rx_replacement != null) return true;
            if (self.phase == old_phase and self.deadline == old_deadline) break;
        }
        if (has_timing) {
            self.service_windows(self.timing_now(), true);
            if (!self.enabled) return false;
        }
        if (coex_enabled and !self.coexistence().wanted and self.coexistence().session.get() == .granted)
            _ = self.coexistence().kick(.stop);
        if (self.phase == .tx or self.phase == .tx_cca) {
            if (self.tx_marker()) |marker| {
                // A close that arrived after phase service belongs to the
                // next dispatch. Leave its start evidence for that close.
                if (marker == .address and radio.EVENTS_PHYEND.raw == 0 and radio.EVENTS_DISABLED.raw == 0) {
                    if (self.tx_sfd_end()) |end| {
                        if (!phy.tick_reached(counter_now(), end)) {
                            // ADDRESS stays latched. CC1 returns here.
                            mask_radio(.{ .ADDRESS = .Enabled });
                            if (self.deadline != end) self.arm_at(end);
                            return true;
                        }
                    }
                    const timestamp_us = self.tx_capture(marker) orelse {
                        self.enter_fault(.missing_capture);
                        return false;
                    };
                    // A radio that is stopping may not have got there.
                    if (radio.EVENTS_PHYEND.raw == 0 and radio.STATE.read().STATE == .Tx)
                        self.report_tx_start(timestamp_us);
                }
            }
        }
        return true;
    }

    fn service_phase(self: *Radio) void {
        if (coex_enabled and self.coex_defer_radio_decision()) return;
        const on_air = (self.phase == .tx or self.phase == .tx_cca) and self.tx_attempt.launched and radio.EVENTS_PHYEND.raw != 0;
        if (!on_air and (self.phase == .ed or self.phase == .cca or self.phase == .tx_cca)) {
            if (!self.service_measurement(false)) return;
        }
        if (self.phase == .tx or self.phase == .tx_cca) {
            if (!self.tx_attempt.launched and radio.EVENTS_TXREADY.raw != 0 and
                (radio.EVENTS_DISABLED.raw == 0 or (enhanced and self.delivered.timed_tx != null)))
            {
                mask_radio(.{ .TXREADY = .Enabled });
                if (!enhanced or self.delivered.timed_tx == null) radio.EVENTS_ADDRESS.write_raw(0);
                if (enhanced and !self.release_timed_launch()) return;
                radio.INTENSET.write(.{ .ADDRESS = .Enabled });
                if (enhanced and (self.tx.plan.security != .none or self.tx.plan.csl_offset != null)) {
                    self.launch_enhanced_tx();
                    if (!self.tx_attempt.launched or self.quarantined) return;
                } else {
                    self.tx_attempt.launched = true;
                    if (!enhanced or self.delivered.timed_tx == null) radio.TASKS_START.write_raw(1);
                }
            }
        }
        if (on_air) {
            mask_radio(.{ .PHYEND = .Enabled });
            _ = self.read_capture(end_cc) orelse {
                self.enter_fault(.missing_capture);
                return;
            };
            self.disarm_deadline();
        }
        if (self.phase == .auto_ack) {
            self.service_auto_ack();
            return;
        }
        if (on_air and !self.finish_shortcut_close()) return;
        if (self.phase == .backoff or self.phase == .stopping) {
            if (self.slot_due()) {
                self.service_slot();
                if (!self.enabled or self.rx_replacement != null) return;
            }
        }
        if (self.receive_intent.take_close()) {
            const close = self.commit_rx_completion();
            if (close.fault_reason()) |reason| {
                self.enter_fault(reason);
                return;
            }
            if (!close.owned) {
                if (self.quiesce_close()) self.begin_disabled(if (self.phase == .backoff) .backoff else .rx);
                return;
            }
        }
        if (self.close != null and self.close.?.owned and self.rx_armed()) {
            if (self.retained_close_ready()) self.consume_disabled();
        } else if (radio.EVENTS_DISABLED.raw != 0) {
            self.consume_disabled();
        } else if (self.rx_armed() and radio.EVENTS_END.raw != 0) {
            if (self.finish_shortcut_close()) self.consume_disabled();
        }
        if (!self.enabled or self.rx_replacement != null) return;
        if (self.rx_armed() and radio.EVENTS_ADDRESS.raw != 0) {
            mask_radio(.{ .ADDRESS = .Enabled });
            if (self.close == null and !self.address_established) {
                const tick = self.address_capture() orelse {
                    self.enter_fault(.missing_capture);
                    return;
                };
                self.address_established = if (self.poll_response) |response| response.includes_address(tick) else if (self.phase == .ack_rx or self.phase == .ack_drain)
                    !phy.tick_reached(tick, self.sender_ack_cutoff())
                else if (enhanced and self.delivered.window_cutoff != null)
                    !phy.tick_reached(tick, self.delivered.window_cutoff.?)
                else
                    true;
            }
        }
        if (self.housekeeping and (if (enhanced)
            phy.tick_reached(counter_now(), self.delivered.housekeeping_at.?)
        else
            timer3.compare_pending(deadline_cc) or
                (coex_enabled and phy.tick_reached(counter_now(), timer.CC[deadline_cc].raw))))
        {
            self.disarm_deadline();
            if (radio.EVENTS_ADDRESS.raw == 0) self.transition(.rx);
        }
        const deadline = self.deadline orelse return;
        if (!phy.tick_reached(counter_now(), deadline)) return;
        self.disarm_deadline();
        switch (self.phase) {
            .backoff, .stopping => self.service_slot(),
            .ack_rx, .ack_drain => {
                if (coex_enabled) {
                    self.coex_expire_sender_ack();
                    return;
                }
                const close = self.commit_close();
                if (close.fault_reason()) |reason| {
                    self.enter_fault(reason);
                } else if (close.owned) {
                    if (enhanced and self.enhanced_ack_expected()) {
                        self.retain_enhanced_ack(close);
                        return;
                    }
                    if (!self.revoke_producers(.retain_rx)) {
                        self.enter_fault(.producer_revocation);
                        return;
                    }
                    self.phase = .ack_drain;
                    if (self.retained_close_ready()) self.consume_disabled();
                } else {
                    // transition and the candidate resolver reuse this record.
                    self.transition(.ack_drain);
                }
            },
            else => {},
        }
    }

    fn service_slot(self: *Radio) void {
        while (self.slot_due()) {
            self.take_slot();
            const close = self.commit_close_kind(true);
            if (close.fault_reason()) |reason| {
                self.enter_fault(reason);
                return;
            }
            const target = if (close.owned) self.busy_assessment() else .tx_cca;
            self.transition(target);
            if (!self.enabled or self.phase != .stopping) return;
        }
        if (self.backoff_tick) |tick| self.arm_at(tick);
    }

    fn service_auto_ack(self: *Radio) void {
        if (self.settle_auto_ack()) |next| {
            if (next == .backoff or self.earned_tx_terminal() != null) {
                // PHYEND released ACK ownership before this slot decision.
                self.finish_backoff_rx(next, false, true);
            } else {
                self.finish_rx_transition(next, true);
            }
        }
    }

    fn settle_auto_ack(self: *Radio) ?Phase {
        while (true) {
            const due = self.slot_due();
            const phyend = @as(u32, @bitCast(radio.EVENTS_PHYEND.read())) != 0;
            const disabled = radio.EVENTS_DISABLED.raw != 0;
            if (disabled or phyend) {
                mask_radio(.{ .PHYEND = .Enabled });
                if (!disabled and !self.finish_shortcut_close()) return null;
                if (!phyend and !wait_event(&radio.EVENTS_PHYEND)) {
                    self.enter_fault(.unexpected_disabled);
                    return null;
                }
                self.pending_rx.?.metadata.ack_sent = !enhanced or self.delivered.mac_state.ack_crypto_ok;
                if (!self.retire_for_transition()) return null;
                return self.next_after_auto_ack();
            }
            if (!due) {
                if (self.backoff_tick) |tick| {
                    if (self.deadline != tick) self.arm_at(tick);
                }
                return null;
            }
            self.take_slot();
            self.after_auto_ack = self.busy_assessment();
        }
    }

    fn read_measurement_latch(self: *const Radio, ed: bool) ?Measurement {
        if (ed) {
            if (@as(u32, @bitCast(radio.EVENTS_EDEND.read())) == 0) return null;
            return .{ .energy = level_dbm(correct_level(radio.EDSAMPLE.read().EDLVL, self.adjustment)) };
        }
        const clear = @as(u32, @bitCast(radio.EVENTS_CCAIDLE.read())) != 0;
        if (!clear and @as(u32, @bitCast(radio.EVENTS_CCABUSY.read())) == 0) return null;
        return .{ .cca = clear };
    }

    fn finish_measurement(self: *Radio, result: Measurement, comptime slot_ended: bool) void {
        if (!self.retire_for_transition()) return;
        if (coex_enabled) {
            if (result == .energy) {
                self.coexistence().ed_peak = @max(self.coexistence().ed_peak, result.energy);
                self.ed_samples -= 1;
                if (self.ed_samples != 0) {
                    if (slot_ended) self.defer_rx_replacement(.ed) else self.start_disabled_arm(.ed);
                    return;
                }
            }
            self.coex_finished();
        }
        self.operation = .idle;
        switch (result) {
            .energy => |energy| self.enqueue(.{ .ed_done = if (coex_enabled) self.coexistence().ed_peak else energy }),
            .cca => |clear| self.enqueue(.{ .cca_done = clear }),
        }
        if (slot_ended) self.defer_rx_replacement(.rx) else self.start_disabled_arm(.rx);
    }

    // Return true while the sampled arm remains live.
    fn service_measurement(self: *Radio, disabled: bool) bool {
        if (self.measurement_result != null) return true;
        const ed = self.phase == .ed;
        const started = if (ed) radio.EVENTS_READY.raw != 0 else radio.EVENTS_RXREADY.raw != 0;
        if (self.measurement_origin == null and started) {
            if (enhanced and !self.release_timed_launch()) return false;
            self.measurement_origin = (if (enhanced and self.delivered.timed_tx != null)
                self.delivered.timed_tx.?.launch.? +% phy.fast_rx_ramp_us
            else
                self.read_capture(ack_launch_cc)) orelse {
                self.enter_fault(.missing_capture);
                return false;
            };
            self.arm_at(self.measurement_origin.? +% (if (ed and !coex_enabled) self.ed_samples * ed_sample_us else ed_sample_us));
            mask_radio(if (ed) .{ .READY = .Enabled } else .{ .RXREADY = .Enabled });
        }
        const due = if (self.deadline) |tick| phy.tick_reached(counter_now(), tick) else false;
        const wait = disabled or due or radio.EVENTS_DISABLED.raw != 0;
        const wait_started = if (coex_enabled) counter_now() else 0;
        for (0..if (wait) transition_checks else 1) |check| {
            if (coex_enabled and check != 0 and
                (counter_now() -% wait_started >= coex.result_visibility_us or check >= coex.spin_checks(coex.result_visibility_us))) break;
            if (self.phase == .tx_cca and self.tx_attempt.launched and radio.EVENTS_PHYEND.raw != 0) return true;
            if (coex_enabled) {
                self.measurement_result = self.read_measurement_latch(ed) orelse continue;
                mask_radio(if (ed) .{ .EDEND = .Enabled } else .{ .CCAIDLE = .Enabled, .CCABUSY = .Enabled });
            } else if (ed) {
                if (@as(u32, @bitCast(radio.EVENTS_EDEND.read())) == 0) continue;
                self.measurement_result = .{ .energy = level_dbm(correct_level(radio.EDSAMPLE.read().EDLVL, self.adjustment)) };
                mask_radio(.{ .EDEND = .Enabled });
            } else {
                const clear = radio.EVENTS_CCAIDLE.raw != 0;
                if (!clear and @as(u32, @bitCast(radio.EVENTS_CCABUSY.read())) == 0) continue;
                self.measurement_result = .{ .cca = clear };
                mask_radio(.{ .CCAIDLE = .Enabled, .CCABUSY = .Enabled });
            }
            if (coex_enabled) self.coex_progress(if (self.measurement_origin) |origin|
                origin +% ed_sample_us
            else
                counter_now());
            self.disarm_deadline();
            if (ed) {
                if (!self.finish_shortcut_close()) return false;
                self.finish_measurement(self.measurement_result.?, false);
                return false;
            } else if (self.phase == .cca) {
                _ = self.commit_close();
                if (!self.quiesce_close()) return false;
                self.finish_measurement(self.measurement_result.?, false);
                return false;
            } else if (self.phase == .tx_cca and !self.measurement_result.?.cca) {
                self.transition(self.busy_assessment());
                return false;
            }
            return true;
        }
        if (wait) {
            self.enter_fault(.radio_timeout);
            return false;
        }
        return true;
    }

    fn consume_disabled(self: *Radio) void {
        if (coex_enabled and self.coex_defer_radio_decision()) return;
        mask_radio(if (self.rx_armed())
            .{ .DISABLED = .Enabled, .END = .Enabled, .ADDRESS = .Enabled }
        else
            .{ .DISABLED = .Enabled });
        switch (self.phase) {
            .stopping => self.begin_disabled(self.after_stop),
            .rx, .backoff => {
                const backoff = self.phase == .backoff;
                if (backoff and !self.backoff_listening) {
                    self.enter_fault(.unexpected_disabled);
                    return;
                }
                const close = self.commit_rx_completion();
                if (close.fault_reason()) |reason| {
                    self.enter_fault(reason);
                    return;
                }
                // A rejected frame needs no further packet evidence once
                // the saved DISABLED and current-arm END capture agree.
                const captured_departure = !close.owned and close.disabled and
                    radio.EVENTS_END.raw == 0 and self.read_capture(tx_sfd_cc) != null;
                const end_missing = !captured_departure and if (coex_enabled)
                    self.reconcile_rx_end(true) == .incomplete
                else
                    radio.EVENTS_END.raw == 0 and !wait_event(&radio.EVENTS_END);
                if (end_missing) {
                    self.enter_fault(.unexpected_disabled);
                    return;
                }
                if (!backoff) {
                    self.handle_rx();
                    return;
                }
                self.deliver_completed_rx(self.tx.channel, null, .allow);
                if (!self.enabled) return;
                // ACK setup may have retired the hardware arm or declined
                // launch after crossing the slot. The copied close still owns
                // the frame through the decision.
                if (self.phase == .auto_ack) {
                    self.after_auto_ack = self.settle_departing_slot(.backoff, close.owned);
                    self.arm_retained_deadline();
                } else {
                    if (!self.retire_for_transition()) return;
                    self.finish_backoff_rx(.backoff, close.owned, true);
                }
            },
            .auto_ack => self.service_auto_ack(),
            .tx_cca => {
                // CCABUSY can disable RADIO after the first measurement
                // read. Settle that result before treating DISABLED as TX end.
                if (!self.service_measurement(true)) return;
                self.handle_tx();
            },
            .tx => self.handle_tx(),
            .ack_rx, .ack_drain => self.handle_ack_rx(),
            .ed, .cca => _ = self.service_measurement(true),
            .off => clear_disabled(),
        }
    }
};

const rx_close_shorts: @TypeOf(radio.SHORTS).underlying_type = .{
    .ADDRESS_RSSISTART = .Enabled,
    .END_DISABLE = .Enabled,
    .DISABLED_RSSISTOP = .Enabled,
};
const tx_shorts: @TypeOf(radio.SHORTS).underlying_type = .{ .TXREADY_START = .Enabled, .PHYEND_DISABLE = .Enabled };

pub fn radio_interrupt() callconv(.c) void {
    if (ble_enabled) @compileError("hal.ieee802154.radio_interrupt is unavailable with hal.ble");
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const self = owner orelse return;
    if (self.enabled and self.resolve() and self.notify_pending) self.deliver_wake();
}

pub fn timer_interrupt() callconv(.c) void {
    if (coex_enabled) {
        const notify: ?Interface.Notify = blk: {
            const mask = CoexMask.take(.timer_interrupt) orelse return;
            defer mask.leave();
            const self = owner;
            if (self == null or !self.?.enabled) {
                timer.INTENCLR.write_raw(0xffff_ffff);
                inline for (0..6) |cc| timer3.clear_compare(cc);
            } else {
                // These capture registers never own a TIMER3 interrupt.
                inline for (.{ now_cc, end_cc, tx_sfd_cc }) |cc| {
                    if (timer3.compare_pending(cc)) {
                        timer3.set_compare_interrupt(cc, false);
                        timer3.clear_compare(cc);
                    }
                }
            }
            const radio_owner = self orelse return;
            if (@atomicRmw(bool, &radio_owner.coexistence().wake_req, .Xchg, false, .acquire))
                radio_owner.notify_pending = true;
            _ = radio_owner.resolve();
            if (radio_owner.notify_pending) {
                if (radio_owner.notify) |hook| {
                    radio_owner.notify_pending = false;
                    break :blk hook;
                }
            }
            break :blk null;
        };
        // TIMER3 still owns delivery. Let the priority-0 RADIO callback
        // run while the application schedules its drain.
        if (notify) |hook| hook.call(hook.context);
        return;
    }
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (owner) |self| _ = self.resolve();
}

const Dispatch = struct {
    fn get(ptr: *anyopaque) *Radio {
        return @ptrCast(@alignCast(ptr));
    }

    fn capabilities(ptr: *anyopaque) Interface.Capabilities {
        const cs = driver_mask(.capabilities, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner == self) _ = self.resolve();
        return .{
            .energy_scan = true,
            .csma_backoff = true,
            .transmit_retries = true,
            .ack_timeout = true,
            .sleep_to_tx = true,
            .rx_on_when_idle = true,
            .src_match = true,
            .bad_fcs_delivery = true,
            .receive_after_transmit = enhanced,
            .transmit_timing = enhanced,
            .receive_timing = enhanced,
            .enhanced_ack = enhanced,
            .transmit_security = enhanced,
            .alternate_short_address = enhanced,
        };
    }

    fn now_us(ptr: *anyopaque) u64 {
        const cs = driver_mask(.now_us, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return 0;
        if (self.enabled) _ = self.resolve();
        return self.public_time;
    }

    fn state(ptr: *anyopaque) Interface.State {
        const cs = driver_mask(.state, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self or !self.enabled or !self.resolve()) return .disabled;
        return switch (self.operation) {
            .tx => .transmit,
            .ed => .energy_scan,
            .cca => self.cca_state,
            .idle => self.idle_state(),
        };
    }

    fn receive_sensitivity(ptr: *anyopaque) i8 {
        const cs = driver_mask(.receive_sensitivity, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner == self and self.enabled) _ = self.resolve();
        // PS v1.11 RADIO, IEEE 802.15.4 RX sensitivity (typical).
        return -100;
    }

    fn enable(ptr: *anyopaque) Error!void {
        if (coex_enabled) return get(ptr).coex_enable();
        const cs = driver_mask(.enable, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return error.InvalidState;
        if (self.enabled) {
            if (!self.resolve()) return error.HardwareFault;
            return;
        }
        return self.start_lifecycle();
    }

    fn disable(ptr: *anyopaque) Error!void {
        if (coex_enabled) return get(ptr).coex_disable();
        const cs = driver_mask(.disable, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self or !self.enabled) return;
        return self.execute_stop(true, null);
    }

    fn sleep(ptr: *anyopaque) Error!void {
        const cs = driver_mask(.sleep, false);
        defer cs.leave();
        const self = get(ptr);
        try self.require_enabled();
        if (coex_enabled and self.coex_defer_radio_decision()) return error.Busy;
        if (enhanced) {
            try self.execute_stop(false, null);
            self.stop_windows(false);
            self.refresh_timing_compare();
            return;
        }
        return self.execute_stop(false, null);
    }

    fn receive(ptr: *anyopaque, channel: u8) Error!void {
        const cs = driver_mask(.receive, true);
        defer cs.leave();
        const self = get(ptr);
        try self.require_enabled();
        if (self.operation != .idle) return error.Busy;
        if (!valid_channel(channel)) return error.InvalidArgument;
        if (coex_enabled and self.coex_defer_radio_decision()) return error.Busy;
        if (coex_enabled and !self.coexistence().armed) {
            try self.normal();
            if (self.poll_response) |response| {
                if (channel == response.channel) {
                    self.receive_intent.after_poll = channel;
                    return;
                }
                self.coex_retire_response();
            }
            if (self.receive_intent.channel != channel) self.coex_cancel_rssi();
            self.select_receive(channel, null);
            self.coexistence().continuation = .rx;
            self.coex_refresh_intent();
            return;
        }
        if (self.phase != .auto_ack and self.keep_active_receive(channel)) return self.normal();
        const committed_channel = if (self.poll_response != null)
            self.listen_channel()
        else if (self.stopping_rx) |handoff|
            handoff.channel
        else
            self.receive_intent.channel;
        if ((!enhanced or self.delivered.window_arm == null) and channel != committed_channel and (self.receive_intent.request() == null or channel != self.receive_intent.channel)) {
            try self.execute_stop(false, null);
        } else {
            try self.normal();
            _ = try self.admission_tick();
        }
        if (self.poll_response) |response| {
            if (channel == response.channel) {
                self.receive_intent.after_poll = channel;
                return;
            }
        }
        if (self.phase == .auto_ack) return error.Busy;
        if (self.keep_active_receive(channel)) return;
        if (self.stopping_rx) |handoff| {
            if ((!enhanced or self.delivered.window_arm == null) and handoff.channel != channel) return error.Busy;
        } else if ((!enhanced or self.delivered.window_arm == null) and self.rx_armed() and channel != self.listen_channel() and radio.EVENTS_ADDRESS.raw != 0) {
            const capture = self.address_capture() orelse {
                self.enter_fault(.missing_capture);
                return error.Aborted;
            };
            if (self.poll_response == null or self.poll_response.?.includes_address(capture)) return error.Busy;
        }
        const same_arm = self.phase.receiving() and channel == self.listen_channel() and
            (!enhanced or self.delivered.window_arm == null);
        const bind_new = same_arm and !self.address_latch();
        // A same-channel poll renewal returned above. A Receive on a different
        // channel replaces the poll even if ordinary listening last used it.
        const needs_handoff = self.phase != .off and !same_arm;
        if (needs_handoff) {
            const close = self.commit_close();
            if (close.fault_reason()) |reason| {
                self.enter_fault(reason);
                return error.Aborted;
            }
            if (close.owned and self.stopping_rx == null)
                self.stopping_rx = .{ .channel = self.listen_channel(), .request = self.arm_request };
        }
        if (coex_enabled) self.coex_retire_response() else self.retire_response();
        const previous_channel = self.receive_intent.channel;
        self.select_receive(channel, null);
        if (coex_enabled and previous_channel != channel) {
            self.coex_cancel_rssi();
        }
        if (self.phase == .off) {
            if (self.rx_replacement == null) self.begin_disabled(.rx);
        } else if (needs_handoff) {
            self.transition(.rx);
        }
        if (!self.enabled) {
            // A fault in this Receive's own handoff records no request; Fault
            // transition already retired the request it staged.
            self.receive_intent.channel = previous_channel;
            return error.Aborted;
        }
        if (bind_new) self.arm_request = self.receive_intent.request();
    }

    fn transmit(ptr: *anyopaque, request: *const Interface.TxRequest) Error!void {
        return submit_transmit(ptr, request, true, false);
    }

    fn transmit_with_poll_response(ptr: *anyopaque, request: *const Interface.TxRequest, allow_poll_response: bool) Error!void {
        return submit_transmit(ptr, request, allow_poll_response, true);
    }

    fn submit_transmit(ptr: *anyopaque, request: *const Interface.TxRequest, allow_poll_response: bool, comptime rcp: bool) Error!void {
        // Request bytes belong to the caller for the duration of this call.
        // Do the payload digest before masking RADIO and TIMER3.
        const prepared = if (enhanced) mac.TxPlan.prepare(request.bytes, request.security) else {};
        const cs = driver_mask(.transmit, true);
        defer cs.leave();
        const self = get(ptr);
        try self.require_enabled();
        try self.normal();
        if (!enhanced and request.tx_at_us != null) return error.Unsupported;
        if (enhanced) if (request.tx_at_us) |sfd| {
            if (request.max_frame_retries != 0 or sfd -| self.timing_now() > 1 << 31)
                return error.InvalidArgument;
        };
        if (!valid_channel(request.channel) or
            (request.tx_at_us == null and !phy.valid_csma_backoffs(request.csma_ca, request.max_csma_backoffs)) or
            request.max_frame_retries > max_frame_retries)
            return error.InvalidArgument;
        if (request.tx_power) |power| if (!valid_power(power)) return error.InvalidArgument;
        const bytes = request.bytes;
        if (enhanced) {
            var plan = try prepared;
            try plan.admit(&self.delivered.mac_state.shared, bytes);
            const retries = if (plan.sequence != null) request.max_frame_retries else 0;
            const live_receive = if (request.tx_at_us) |sfd| blk: {
                if (self.operation != .idle or (self.phase == .stopping and self.after_stop != .rx and self.after_stop != .off))
                    return error.Busy;
                try self.reservation.reserve(.tx, self.queued + @intFromBool(self.rx_reserved or self.pending_rx != null), 0);
                self.delivered.mac_state.timing.launch_setup_us = null;
                self.advance_windows(self.timing_now());
                self.delivered.timed_tx = .{ .sfd = sfd, .keep_window = self.desired_window() != null };
                self.operation = .tx;
                break :blk self.receive_intent.listens();
            } else try self.reserve_completion(.tx, retries);
            self.tx = .{
                .len = @intCast(bytes.len),
                .sequence = plan.sequence,
                .possible_data_request = plan.possible_data_request,
                .allow_poll_response = allow_poll_response,
                .channel = request.channel,
                .power = request.tx_power,
                .csma_ca = request.csma_ca,
                .max_backoffs = request.max_csma_backoffs,
                .retries_left = retries,
                .receive_after = request.receive_after,
                .preserve_pre_air_rx = rcp and live_receive,
                .plan = plan,
            };
        } else {
            const ack_header = try header.tx_ack_header(bytes);
            const retries = if (ack_header != null) request.max_frame_retries else 0;
            try self.reserve_completion(.tx, retries);
            self.tx = .{
                .len = @intCast(bytes.len),
                .sequence = if (ack_header) |h| h.sequence else null,
                .possible_data_request = if (ack_header) |h| h.possible_data_request(bytes) else false,
                .allow_poll_response = allow_poll_response,
                .channel = request.channel,
                .power = request.tx_power,
                .csma_ca = request.csma_ca,
                .max_backoffs = request.max_csma_backoffs,
                .retries_left = retries,
            };
        }
        @memcpy(self.tx.bytes[0..bytes.len], bytes);
        if (enhanced and request.tx_at_us != null) {
            if (self.timing_now() > self.timed_commit_time(self.delivered.timed_tx.?)) {
                self.finish_waiting_tx(.missed, !coex_enabled or self.coexistence().armed);
                if (coex_enabled) self.coex_refresh_intent();
                return;
            }
            self.refresh_timing_compare();
            if (coex_enabled) self.coex_refresh_intent();
            _ = self.resolve();
            return;
        }
        const phase = self.start_attempt();
        self.promote_response();
        self.transition(phase);
    }

    fn energy_scan(ptr: *anyopaque, channel: u8, duration: u32) Error!void {
        const cs = driver_mask(.energy_scan, true);
        defer cs.leave();
        const self = get(ptr);
        try self.require_enabled();
        try self.normal();
        if (!valid_channel(channel)) return error.InvalidArgument;
        const samples = ed_sample_count(duration) orelse return error.InvalidArgument;
        try self.reserve_completion(.ed, 0);
        self.measurement_channel = channel;
        self.ed_samples = samples;
        if (coex_enabled) self.coexistence().ed_peak = -128;
        self.promote_response();
        self.transition(.ed);
    }

    fn cca(ptr: *anyopaque) Error!void {
        const cs = driver_mask(.cca, true);
        defer cs.leave();
        const self = get(ptr);
        try self.require_enabled();
        try self.normal();
        try self.reserve_completion(.cca, 0);
        self.measurement_channel = if (self.poll_response) |response| response.channel else self.receive_intent.channel;
        self.promote_response();
        self.transition(.cca);
    }

    fn rssi(ptr: *anyopaque) Error!i8 {
        const cs = driver_mask(.rssi, true);
        defer cs.leave();
        const self = get(ptr);
        try self.require_enabled();
        try self.normal();
        if (coex_enabled) {
            const slot = self.coexistence();
            if (slot.rssi_cache) |sample| {
                slot.rssi_cache = null;
                if (sample.channel == self.receive_intent.channel) return sample.value;
            }
            if (slot.rssi_timed_out) {
                slot.rssi_timed_out = false;
                return error.Timeout;
            }
            if (!slot.armed or coex.remaining(Radio.counter_now(), slot.read_timing().margin) < coex.rssi_ready_us) {
                if (slot.rssi_intent == null) slot.rssi_intent = .{
                    .channel = self.receive_intent.channel,
                    .expiry = Radio.counter_now() +% self.rx_settings.current().config.t_defer_us,
                    .interval = self.rx_settings.current().config.t_defer_us,
                };
                self.coex_refresh_intent();
                self.coex_arm_agenda();
                return error.Busy;
            }
            const value = try self.coex_read_rssi();
            if (slot.rssi_intent != null) self.coex_finish_rssi_intent();
            return value;
        }
        if (self.phase == .auto_ack or (self.close != null and self.close.?.owned)) return error.Busy;
        if (!self.packet_rx() or !self.rx_reserved or self.phase == .ack_rx or self.phase == .ack_drain)
            return error.InvalidState;
        if (radio.EVENTS_ADDRESS.raw != 0) return self.rssi_contention();
        const state_value = radio.STATE.read().STATE;
        if (state_value != .Rx and state_value != .RxIdle) return error.InvalidState;
        if (!self.rx_settled) {
            if (radio.EVENTS_RXREADY.raw == 0) return error.InvalidState;
            if (self.rx_ready_tick == null) {
                self.rx_ready_tick = self.read_capture(ack_launch_cc) orelse {
                    self.enter_fault(.missing_capture);
                    return error.Aborted;
                };
            }
            if (Radio.counter_now() -% self.rx_ready_tick.? < 16) return error.InvalidState;
            self.rx_settled = true;
        }
        radio.EVENTS_RSSIEND.write_raw(0);
        _ = radio.EVENTS_RSSIEND.raw;
        if (radio.EVENTS_ADDRESS.raw != 0) return self.rssi_contention();
        if (self.poll_response) |response| if (response.due(Radio.counter_now())) return error.InvalidState;
        radio.TASKS_RSSISTART.write_raw(1);
        for (0..transition_checks) |_| {
            if (radio.EVENTS_ADDRESS.raw != 0) return self.rssi_contention();
            if (radio.EVENTS_RSSIEND.raw == 0) continue;
            const value = read_rssi_dbm(self.adjustment);
            if (radio.EVENTS_ADDRESS.raw != 0) return self.rssi_contention();
            return value;
        }
        if (radio.EVENTS_ADDRESS.raw != 0) return self.rssi_contention();
        self.enter_fault(.radio_timeout);
        return error.Aborted;
    }

    fn poll(ptr: *anyopaque, mode: Interface.PollMode) ?Interface.Event {
        const cs = driver_mask(.poll, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return null;
        const faulted = self.enabled and !self.resolve();
        if (mode == .preserve_fault and (!self.enabled or self.fault != null)) return null;
        var restore_rx: ?Phase = null;
        var rearm_faulted = false;
        if (self.enabled and self.fault == null and self.packet_rx() and !self.rx_reserved and self.queued != 0 and
            (self.overrun == 0 or self.overrun_before != 0) and self.reservation.has_rx_space(self.queued - 1))
        {
            const close = self.commit_close();
            if (close.fault_reason()) |reason| {
                self.enter_fault(reason);
            } else if (self.quiesce_close() and self.retire_for_transition()) {
                restore_rx = if (self.phase == .backoff) .backoff else .rx;
            }
            rearm_faulted = restore_rx == null;
            if (rearm_faulted and mode == .preserve_fault) return null;
        }
        if (restore_rx) |next| {
            self.start_replacement_arm(next, .{ .dequeue_fifo = true });
            rearm_faulted = !self.enabled;
            if (rearm_faulted and mode == .preserve_fault) return null;
        }
        const event = self.take_event();
        if (!faulted and !rearm_faulted) {
            if (!self.enabled) {
                if (self.backlog()) {
                    if (coex_enabled) self.request_event_notification() else self.deliver_wake();
                }
            } else if (self.backlog() or (event != null and self.reservation.remaining == null)) {
                self.request_event_notification();
            }
        }
        return event;
    }

    fn fault_pending(ptr: *anyopaque) Interface.FaultPending {
        const cs = driver_mask(.fault_pending, false);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return .{};
        const fault = self.fault orelse return .{};
        return .{ .pending = true, .reason = fault.reason, .count = fault.count };
    }

    fn set_notify(ptr: *anyopaque, notify: ?Interface.Notify) void {
        const cs = driver_mask(.set_notify, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return;
        self.notify = notify;
        if (self.enabled) {
            if (!self.resolve()) return;
            if (self.notify_pending or self.backlog()) self.request_event_notification();
        } else if (coex_enabled) {
            if (self.notify_pending or self.backlog()) self.request_event_notification();
        } else self.deliver_wake();
    }

    fn set_pan_id(ptr: *anyopaque, pan: u16) void {
        const cs = driver_mask(.set_pan_id, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self or (coex_enabled and self.coexistence().session.get() == .closing)) return;
        if (self.enabled and !self.resolve()) return;
        if (coex_enabled) return self.coex_publish_settings(.{ .pan_id = pan }) catch return;
        self.rx_settings.edit().config.pan_id = pan;
        self.publish_rx_settings() catch return;
    }

    fn set_short_address(ptr: *anyopaque, address: u16) void {
        const cs = driver_mask(.set_short_address, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self or (coex_enabled and self.coexistence().session.get() == .closing)) return;
        if (self.enabled and !self.resolve()) return;
        if (coex_enabled) return self.coex_publish_settings(.{ .short_address = if (enhanced) .{ .primary = address } else address }) catch return;
        self.rx_settings.edit().config.short_address = address;
        self.publish_rx_settings() catch return;
    }

    fn set_alternate_short_address(ptr: *anyopaque, address: ?u16) void {
        const mask = driver_mask(.set_short_address, true);
        defer mask.leave();
        const self = get(ptr);
        if (owner != self or (coex_enabled and self.coexistence().session.get() == .closing)) return;
        if (self.enabled and !self.resolve()) return;
        if (coex_enabled) return self.coex_publish_settings(.{ .short_address = .{ .alternate = address } }) catch return;
        self.rx_settings.edit().addresses.alternate = address;
        self.publish_rx_settings() catch return;
    }

    fn set_accept_unaddressed(ptr: *anyopaque, accept: bool) void {
        const mask = driver_mask(.set_short_address, true);
        defer mask.leave();
        const self = get(ptr);
        if (owner != self or (coex_enabled and self.coexistence().session.get() == .closing)) return;
        if (self.enabled and !self.resolve()) return;
        if (coex_enabled) return self.coex_publish_settings(.{ .short_address = .{ .accept_unaddressed = accept } }) catch return;
        self.rx_settings.edit().addresses.accept_unaddressed = accept;
        self.publish_rx_settings() catch return;
    }

    fn receive_at(ptr: *anyopaque, channel: u8, start_us: u64, duration_us: u32) Error!void {
        const mask = driver_mask(.receive, true);
        defer mask.leave();
        const self = get(ptr);
        try self.require_enabled();
        if (duration_us != 0 and !valid_channel(channel)) return error.InvalidArgument;
        try self.normal();
        const timing = &self.delivered;
        if (duration_us == 0) {
            timing.window = null;
            timing.next_window = null;
            if (self.waiting_tx() != null) timing.timed_tx.?.keep_window = false;
        } else {
            self.advance_windows(self.timing_now());
            timing.next_window = .{ .channel = channel, .start = start_us, .end = start_us +| duration_us };
        }
        self.refresh_timing_compare();
        if (!self.resolve()) return error.Aborted;
    }

    fn set_mac_keys(ptr: *anyopaque, keys: *const Interface.MacKeys) Error!void {
        const mask = driver_mask(.configure, false);
        defer mask.leave();
        const self = get(ptr);
        if (owner != self) return error.InvalidState;
        try self.delivered.mac_state.shared.keys.install(keys);
    }

    fn raise_frame_counter(ptr: *anyopaque, counter: u32) void {
        const mask = driver_mask(.configure, false);
        defer mask.leave();
        const self = get(ptr);
        if (owner == self) self.delivered.mac_state.shared.keys.raise(counter);
    }

    fn set_csl(ptr: *anyopaque, csl: ?Interface.Csl) Error!void {
        const mask = driver_mask(.configure, false);
        defer mask.leave();
        const self = get(ptr);
        if (owner != self) return error.InvalidState;
        self.delivered.mac_state.shared.csl = if (csl != null and csl.?.period != 0) csl else null;
    }

    fn set_csl_sample_time(ptr: *anyopaque, sample_us: u64) void {
        const mask = driver_mask(.configure, false);
        defer mask.leave();
        const self = get(ptr);
        if (owner == self) self.delivered.mac_state.shared.sample_us = sample_us;
    }

    fn clock_accuracy(ptr: *anyopaque) Interface.ClockAccuracy {
        const mask = driver_mask(.configure, false);
        defer mask.leave();
        const self = get(ptr);
        if (owner != self) return .{ .ppm = 40, .uncertainty_10us = 2 };
        const config = self.rx_settings.current().config;
        return .{ .ppm = config.clock_accuracy_ppm, .uncertainty_10us = config.clock_uncertainty_10us };
    }

    /// TIMER3 CC0 starts TXEN through PPI with no CPU step. The PPI delay, at
    /// most one 16 MHz period (nRF52840 PS v1.11 §6.16), lies inside the
    /// measured TXEN-to-SFD time and its error, so the launch is on the tick
    /// (ieee802154-enhanced.md decision 6 and table 5).
    fn tx_at_lateness_us(_: *anyopaque) u16 {
        return 0;
    }

    fn set_ack_probing(ptr: *anyopaque, peer: Interface.Peer, metrics: Interface.LinkMetrics) Error!void {
        const mask = driver_mask(.configure, false);
        defer mask.leave();
        const self = get(ptr);
        if (owner != self) return error.InvalidState;
        try self.delivered.mac_state.shared.set_probe(peer, metrics);
    }

    fn set_extended_address(ptr: *anyopaque, address: [8]u8) void {
        const cs = driver_mask(.set_extended_address, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self or (coex_enabled and self.coexistence().session.get() == .closing)) return;
        if (self.enabled and !self.resolve()) return;
        if (coex_enabled) return self.coex_publish_settings(.{ .extended_address = address }) catch return;
        self.rx_settings.edit().config.extended_address = address;
        self.publish_rx_settings() catch return;
    }

    fn set_pan_coordinator(ptr: *anyopaque, enabled: bool) void {
        const cs = driver_mask(.set_pan_coordinator, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self or (coex_enabled and self.coexistence().session.get() == .closing)) return;
        if (self.enabled and !self.resolve()) return;
        if (coex_enabled) return self.coex_publish_settings(.{ .pan_coordinator = enabled }) catch return;
        self.rx_settings.edit().pan_coordinator = enabled;
        self.publish_rx_settings() catch return;
    }

    fn set_promiscuous(ptr: *anyopaque, enabled: bool) void {
        const cs = driver_mask(.set_promiscuous, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self or (coex_enabled and self.coexistence().session.get() == .closing)) return;
        if (self.enabled and !self.resolve()) return;
        if (coex_enabled) return self.coex_publish_settings(.{ .promiscuous = enabled }) catch return;
        self.rx_settings.edit().config.promiscuous = enabled;
        self.publish_rx_settings() catch return;
    }

    fn get_promiscuous(ptr: *anyopaque) bool {
        const cs = driver_mask(.get_promiscuous, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return false;
        if (self.enabled) _ = self.resolve();
        return self.rx_settings.current().config.promiscuous;
    }

    fn set_deliver_bad_fcs(ptr: *anyopaque, enabled: bool) Error!void {
        const cs = driver_mask(.set_deliver_bad_fcs, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return error.InvalidState;
        try self.normal();
        if (coex_enabled) return self.coex_publish_settings(.{ .deliver_bad_fcs = enabled });
        self.rx_settings.edit().deliver_bad_fcs = enabled;
        try self.publish_rx_settings();
    }

    fn set_rx_on_when_idle(ptr: *anyopaque, enabled: bool) Error!void {
        const cs = driver_mask(.set_rx_on_when_idle, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return;
        if (enhanced and self.operation == .tx) self.tx.receive_after = false;
        try self.normal();
        if (coex_enabled) return self.coex_publish_settings(.{ .rx_on_when_idle = enabled });
        var settings = self.rx_settings.current().*;
        settings.config.rx_on_when_idle = enabled;
        try self.apply_settings_change(settings, enabled);
    }

    fn set_tx_power(ptr: *anyopaque, dbm: i8) Error!void {
        const cs = driver_mask(.set_tx_power, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return error.InvalidState;
        try self.normal();
        if (!valid_power(dbm)) return error.InvalidArgument;
        if (coex_enabled) return self.coex_publish_settings(.{ .tx_power = dbm });
        self.rx_settings.edit().config.tx_power = dbm;
        try self.publish_rx_settings();
    }

    fn get_tx_power(ptr: *anyopaque) i8 {
        const cs = driver_mask(.get_tx_power, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return 0;
        if (self.enabled) _ = self.resolve();
        return self.rx_settings.current().config.tx_power;
    }

    fn get_cca_threshold(ptr: *anyopaque) Error!i8 {
        const cs = driver_mask(.get_cca_threshold, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return error.InvalidState;
        try self.normal();
        return self.rx_settings.current().config.cca_threshold;
    }

    fn set_cca_threshold(ptr: *anyopaque, dbm: i8) Error!void {
        const cs = driver_mask(.set_cca_threshold, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return error.InvalidState;
        try self.normal();
        if (!valid_threshold(dbm)) return error.InvalidArgument;
        if (coex_enabled) return self.coex_publish_settings(.{ .cca_threshold = dbm });
        self.rx_settings.edit().config.cca_threshold = dbm;
        try self.publish_rx_settings();
    }

    fn set_src_match_enabled(ptr: *anyopaque, enabled: bool) void {
        const cs = driver_mask(.set_src_match_enabled, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self or (coex_enabled and self.coexistence().session.get() == .closing)) return;
        if (self.enabled and !self.resolve()) return;
        if (coex_enabled) return self.coex_publish_settings(.{ .src_match_enabled = enabled }) catch return;
        self.rx_settings.edit().sources.enabled = enabled;
        self.publish_rx_settings() catch return;
    }

    fn add_src_match(ptr: *anyopaque, address: Interface.Address) Error!void {
        const cs = driver_mask(.add_src_match, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return error.InvalidState;
        try self.normal();
        if (coex_enabled) return self.coex_publish_settings(.{ .add_src_match = address });
        const sources = &self.rx_settings.edit().sources;
        try switch (address) {
            .short => |value| SourceMatch.add(&sources.short, value),
            .extended => |value| SourceMatch.add(&sources.extended, value),
        };
        try self.publish_rx_settings();
    }

    fn remove_src_match(ptr: *anyopaque, address: Interface.Address) Error!void {
        const cs = driver_mask(.remove_src_match, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self) return error.InvalidState;
        try self.normal();
        if (coex_enabled) return self.coex_publish_settings(.{ .remove_src_match = address });
        const sources = &self.rx_settings.edit().sources;
        try switch (address) {
            .short => |value| SourceMatch.remove(&sources.short, value),
            .extended => |value| SourceMatch.remove(&sources.extended, value),
        };
        try self.publish_rx_settings();
    }

    fn clear_src_match(ptr: *anyopaque, kind: Interface.AddressKind) void {
        const cs = driver_mask(.clear_src_match, true);
        defer cs.leave();
        const self = get(ptr);
        if (owner != self or (coex_enabled and self.coexistence().session.get() == .closing)) return;
        if (self.enabled and !self.resolve()) return;
        if (coex_enabled) return self.coex_publish_settings(.{ .clear_src_match = kind }) catch return;
        const sources = &self.rx_settings.edit().sources;
        switch (kind) {
            .short => sources.short = @splat(null),
            .extended => sources.extended = @splat(null),
        }
        self.publish_rx_settings() catch return;
    }
};

const vtable: Interface.VTable = .{
    .capabilities = Dispatch.capabilities,
    .now_us = Dispatch.now_us,
    .state = Dispatch.state,
    .receive_sensitivity = Dispatch.receive_sensitivity,
    .enable = Dispatch.enable,
    .disable = Dispatch.disable,
    .sleep = Dispatch.sleep,
    .receive = Dispatch.receive,
    .transmit = Dispatch.transmit,
    .energy_scan = Dispatch.energy_scan,
    .cca = Dispatch.cca,
    .rssi = Dispatch.rssi,
    .poll = Dispatch.poll,
    .fault_pending = Dispatch.fault_pending,
    .set_notify = Dispatch.set_notify,
    .set_pan_id = Dispatch.set_pan_id,
    .set_short_address = Dispatch.set_short_address,
    .set_extended_address = Dispatch.set_extended_address,
    .set_pan_coordinator = Dispatch.set_pan_coordinator,
    .set_promiscuous = Dispatch.set_promiscuous,
    .get_promiscuous = Dispatch.get_promiscuous,
    .set_deliver_bad_fcs = Dispatch.set_deliver_bad_fcs,
    .set_rx_on_when_idle = Dispatch.set_rx_on_when_idle,
    .set_tx_power = Dispatch.set_tx_power,
    .get_tx_power = Dispatch.get_tx_power,
    .set_cca_threshold = Dispatch.set_cca_threshold,
    .get_cca_threshold = Dispatch.get_cca_threshold,
    .set_src_match_enabled = Dispatch.set_src_match_enabled,
    .add_src_match = Dispatch.add_src_match,
    .remove_src_match = Dispatch.remove_src_match,
    .clear_src_match = Dispatch.clear_src_match,
    .receive_at = if (enhanced) Dispatch.receive_at else null,
    .set_accept_unaddressed = if (enhanced) Dispatch.set_accept_unaddressed else null,
    .set_mac_keys = if (enhanced) Dispatch.set_mac_keys else null,
    .raise_frame_counter = if (enhanced) Dispatch.raise_frame_counter else null,
    .set_csl = if (enhanced) Dispatch.set_csl else null,
    .set_csl_sample_time = if (enhanced) Dispatch.set_csl_sample_time else null,
    .clock_accuracy = if (enhanced) Dispatch.clock_accuracy else null,
    .tx_at_lateness_us = if (enhanced) Dispatch.tx_at_lateness_us else null,
    .set_ack_probing = if (enhanced) Dispatch.set_ack_probing else null,
    .set_alternate_short_address = if (enhanced) Dispatch.set_alternate_short_address else null,
};

const CloseContext = struct {
    buffer_missing: bool = false,
    reserved: bool = false,
    established: bool = false,
    cutoff: ?u32 = null,
    slot_proceed: bool = false,
};

// Keep both reads here so a takeover uses the same record and never
// reclassifies a latch that arrived on the far side of this boundary.
fn commit_boundary(saved: *?Radio.Close, io: anytype, context: CloseContext) Radio.Close {
    if (saved.*) |record| return record;
    const disabled = io.disabled_latch();
    const address = context.reserved and (io.address_latch() or context.established);
    const excluded = context.slot_proceed and disabled and !context.established;
    const tick = if (address and !excluded) io.address_capture() else null;
    const record: Radio.Close = .{
        .disabled = disabled,
        .unexpected_disabled = disabled and context.buffer_missing,
        .owned = address and !excluded and (context.cutoff == null or
            (tick != null and !phy.tick_reached(tick.?, context.cutoff.?))),
        .address_tick = tick,
        .missing_capture = address and !excluded and tick == null,
    };
    saved.* = record;
    return record;
}

fn valid_channel(channel: u8) bool {
    return channel >= 11 and channel <= 26;
}

fn valid_power(dbm: i8) bool {
    return switch (dbm) {
        -40, -20, -16, -12, -8, -4, 0, 2...8 => true,
        else => false,
    };
}

fn valid_threshold(dbm: i8) bool {
    return dbm >= phy.ed_offset_dbm and dbm <= 0;
}

fn validate(config: Config) Error!void {
    if (coex_enabled and (config.t_defer_us < 2 or config.t_defer_us >= 1 << 31)) return error.InvalidArgument;
    if (!valid_channel(config.channel) or !valid_power(config.tx_power) or !valid_threshold(config.cca_threshold))
        return error.InvalidArgument;
    if (config.min_be > config.max_be or config.max_be < 3 or config.max_be > 8)
        return error.InvalidArgument;
}

fn set_radio_power(dbm: i8) void {
    radio.TXPOWER.write(.{ .TXPOWER = @fromBackingInt(@intCast(@as(u8, @bitCast(dbm)))) });
}

fn mask_radio(sources: @TypeOf(radio.INTENCLR).underlying_type) void {
    radio.INTENCLR.write(sources);
    _ = radio.INTENCLR.raw;
}

fn clear_phase_interrupts() void {
    radio.INTENCLR.write(.{
        .RXREADY = .Enabled,
        .READY = .Enabled,
        .PHYEND = .Enabled,
        .EDEND = .Enabled,
        .CCABUSY = .Enabled,
        .RSSIEND = .Enabled,
        .TXREADY = .Enabled,
        .ADDRESS = .Enabled,
        .CCAIDLE = .Enabled,
        .END = .Enabled,
    });
    if (coex_enabled) mask_radio(.{ .BCMATCH = .Enabled });
    _ = radio.INTENCLR.raw;
}

fn clear_disabled() void {
    radio.EVENTS_DISABLED.write_raw(0);
    _ = radio.EVENTS_DISABLED.raw;
}

fn power_off() void {
    radio.POWER.write_raw(0);
    _ = radio.POWER.raw;
}

fn reset_radio() void {
    power_off();
    radio.POWER.write_raw(1);
    radio.MODE.write(.{ .MODE = .Ieee802154_250Kbit });
    // PS v1.11 RADIO, IEEE 802.15.4. PHR includes FCS, EasyDMA omits it.
    radio.PCNF0.write(.{ .LFLEN = 8, .PLEN = .@"32bitZero", .CRCINC = .Include });
    radio.PCNF1.write(.{ .MAXLEN = 127, .ENDIAN = .Little, .WHITEEN = .Disabled });
    radio.SFD.write(.{ .SFD = 0xa7 });
    radio.CRCCNF.write(.{ .LEN = .Two, .SKIPADDR = .Ieee802154 });
    radio.CRCPOLY.write(.{ .CRCPOLY = 0x11021 });
    radio.CRCINIT.write(.{ .CRCINIT = 0 });
    radio.MODECNF0.write(.{ .RU = .Fast, .DTX = .Center });
}

fn ed_sample_count(duration: u32) ?u32 {
    if (duration > max_ed_samples * ed_sample_us) return null;
    return @max(1, (duration + ed_sample_us - 1) / ed_sample_us);
}

fn channel_frequency(channel: u8) u7 {
    return @intCast(5 + (channel - 11) * 5);
}

fn capture_in_arm(prime: u32, capture: u32, now: u32) bool {
    return capture != prime -% 1 and capture -% prime <= now -% prime;
}

fn connect_capture(channel: DriverChannel, event: *volatile anyopaque, cc: u3) void {
    channel.connect(event, &timer.TASKS_CAPTURE[cc], null) catch unreachable;
    channel.enable();
}

fn wait_coex_event(event: anytype, comptime budget_us: u32) bool {
    const started = slot_now();
    for (0..coex.spin_checks(budget_us)) |_| {
        if (@as(u32, @bitCast(event.read())) != 0) return true;
        if (slot_now() -% started >= budget_us) break;
    }
    return false;
}

fn wait_event(event: anytype) bool {
    if (coex_enabled) return wait_coex_event(event, coex.disable_cap_us);
    for (0..transition_checks) |_| {
        if (@as(u32, @bitCast(event.read())) != 0) return true;
    }
    return false;
}

fn wait_disabled() bool {
    if (coex_enabled) {
        const started = slot_now();
        for (0..coex.spin_checks(coex.disable_cap_us)) |_| {
            if (radio.STATE.read().STATE == .Disabled and radio.EVENTS_DISABLED.raw != 0) return true;
            if (slot_now() -% started >= coex.disable_cap_us) return false;
        }
        return false;
    }
    for (0..transition_checks) |_| {
        if (radio.STATE.read().STATE == .Disabled and radio.EVENTS_DISABLED.raw != 0) return true;
    }
    return false;
}

fn rtc_elapsed(start: u24, budget_us: u32) bool {
    const elapsed = rtc.COUNTER.read().COUNTER -% start;
    return @as(u64, elapsed) * 1_000_000 >= @as(u64, budget_us) * 32_768;
}

// TEMP and RNG have no STOP-complete event (PS v1.11 §§6.21, 6.28).
// Allow in-flight register visibility, then look for a reassertion.
fn clear_stopped_event(event: anytype) bool {
    for (0..producer_checks) |_| asm volatile ("nop");
    event.write_raw(0);
    _ = event.raw;
    for (0..producer_checks) |_| {
        if (event.raw != 0) return false;
    }
    return true;
}

fn retire_timer() bool {
    // PS v1.11 §6.30 and nRF52840 TIMER anomaly 78.
    timer.INTENCLR.write_raw(0xffff_ffff);
    timer.TASKS_STOP.write_raw(1);
    timer.TASKS_SHUTDOWN.write_raw(1);
    timer3.clear();
    inline for (0..6) |i| timer3.clear_compare(@intCast(i));
    return timer_is_stopped();
}

fn timer_is_stopped() bool {
    for (0..producer_checks) |_| {
        if (Radio.counter_now() != 0) return false;
    }
    return true;
}

fn retire_rng() bool {
    // PS v1.11 §6.21, STOP and VALRDY.
    rng.INTENCLR.write_raw(0xffff_ffff);
    rng.SHORTS.write_raw(0);
    rng.TASKS_STOP.write_raw(1);
    return clear_stopped_event(&rng.EVENTS_VALRDY) and rng.INTENSET.raw == 0;
}

fn radio_configuration_valid() bool {
    return radio.POWER.raw != 0 and radio.STATE.read().STATE == .Disabled and
        radio.MODE.read().MODE == .Ieee802154_250Kbit and radio.SFD.read().SFD == 0xa7 and
        radio.PCNF0.read().LFLEN == 8 and radio.PCNF0.read().PLEN == .@"32bitZero" and
        radio.PCNF0.read().CRCINC == .Include and radio.PCNF1.read().MAXLEN == 127 and
        radio.PCNF1.read().ENDIAN == .Little and radio.PCNF1.read().WHITEEN == .Disabled and
        radio.CRCCNF.read().LEN == .Two and radio.CRCCNF.read().SKIPADDR == .Ieee802154 and
        radio.CRCPOLY.read().CRCPOLY == 0x11021 and radio.CRCINIT.read().CRCINIT == 0 and
        radio.MODECNF0.read().RU == .Fast and radio.MODECNF0.read().DTX == .Center;
}

fn csma_seed() u64 {
    rng.CONFIG.write(.{ .DERCEN = .Enabled });
    rng.EVENTS_VALRDY.write_raw(0);
    rng.TASKS_START.write_raw(1);
    var seed: [8]u8 = undefined;
    for (&seed) |*byte| {
        const started = rtc.COUNTER.read().COUNTER;
        for (0..startup_checks) |_| {
            if (rng.EVENTS_VALRDY.raw != 0 or rtc_elapsed(started, seed_byte_timeout_us)) break;
        }
        if (rng.EVENTS_VALRDY.raw == 0) {
            // PS v1.11 FICR, DEVICEID.
            const id = &peripherals.FICR.DEVICEID;
            const device_id = (@as(u64, id[1].read().DEVICEID) << 32) | id[0].read().DEVICEID;
            return device_id ^ rtc.COUNTER.read().COUNTER;
        }
        byte.* = rng.VALUE.read().VALUE;
        rng.EVENTS_VALRDY.write_raw(0);
        _ = rng.EVENTS_VALRDY.raw;
    }
    return std.mem.readInt(u64, &seed, .little);
}

fn start_temperature_sample() void {
    temp.EVENTS_DATARDY.write_raw(0);
    temp.TASKS_START.write_raw(1);
}

fn temperature_adjustment(q: i32) i8 {
    // RADIO anomaly 153, nrfx/mdk. Correct positive RSSISAMPLE magnitude
    // before negating, as in Nordic's nrf_802154_trx.c.
    if (q <= -120) return 3;
    if (q <= -40) return 2;
    if (q <= 40) return 1;
    if (q <= 120) return 0;
    if (q <= 200) return -1;
    if (q <= 280) return -2;
    return -3;
}

fn read_rssi_dbm(adjustment: i8) i8 {
    const magnitude = @as(i16, radio.RSSISAMPLE.read().RSSISAMPLE) + adjustment;
    return @intCast(-std.math.clamp(magnitude, 0, 128));
}

fn correct_level(raw: u8, adjustment: i8) u8 {
    return @intCast(std.math.clamp(@as(i16, raw) - adjustment, 0, 255));
}

fn level_dbm(raw: u8) i8 {
    // RADIO anomaly 236: scale by 4 for ED/LQI units only, never for dBm.
    return @intCast(@min(@as(i16, raw) + phy.ed_offset_dbm, 127));
}

test "TX reserves start and completion slots until they are queued" {
    var reservation: EventReservation = .{};
    try std.testing.expectError(error.Busy, reservation.reserve(.tx, 15, 0));
    try reservation.reserve(.tx, 14, 0);
    try std.testing.expect(!reservation.has_rx_space(14));
    reservation.queue_start(); // 15 events are now queued.
    try std.testing.expect(!reservation.has_rx_space(15));
    reservation.queue_terminal(); // Terminal events keep blocking submission until polled.
    try std.testing.expectError(error.Busy, reservation.reserve(.tx, 0, 0));
    reservation.poll_terminal();
    try reservation.reserve(.tx, 14, 0);
}

test "completion without TX start releases the spare slot and single-event operations need one slot" {
    var reservation: EventReservation = .{};
    try reservation.reserve(.tx, 14, 0);
    reservation.queue_terminal();
    try std.testing.expect(reservation.has_rx_space(15));
    reservation.poll_terminal();
    try std.testing.expectError(error.Busy, reservation.reserve(.ed, 16, 0));
    try reservation.reserve(.ed, 15, 0);
    try std.testing.expect(!reservation.has_rx_space(15));
    reservation.queue_terminal();
    reservation.poll_terminal();
    try reservation.reserve(.cca, 15, 0);
}

test "TX reserves every offloaded retry plus its terminal event" {
    var reservation: EventReservation = .{};
    const attempts = max_frame_retries + 1;
    const queued = event_capacity - attempts - 1;
    try std.testing.expectError(error.Busy, reservation.reserve(.tx, queued + 1, max_frame_retries));
    try reservation.reserve(.tx, queued, max_frame_retries);
    for (0..attempts) |i| {
        try std.testing.expect(!reservation.has_rx_space(queued + i));
        reservation.queue_start();
    }
    reservation.queue_terminal();
    try std.testing.expectError(error.Busy, reservation.reserve(.tx, 0, 0));
    reservation.poll_terminal();
    try reservation.reserve(.tx, queued, max_frame_retries);
}

test "TX start reconciliation distinguishes ramp-up, on-air evidence and prior reporting" {
    var attempt: TxAttempt = .{};
    try std.testing.expectEqual(null, attempt.marker(.{}));
    attempt.launched = true;
    try std.testing.expectEqual(null, attempt.marker(.{}));
    try std.testing.expectEqual(.address, attempt.marker(.{ .address = true }).?);
    try std.testing.expectEqual(.phy_end, attempt.marker(.{ .phy_end = true }).?);
    attempt.reported = true;
    try std.testing.expectEqual(null, attempt.marker(.{ .address = true, .phy_end = true }));
}

test "sleepy Data Request waits on the TX channel only for a matching pending ACK" {
    const ack_end = std.math.maxInt(u32) - 23;
    const response = PollResponse.after_ack(25, ack_end, false, true, 0x12).?;
    try std.testing.expectEqual(@as(u8, 25), response.channel);
    try std.testing.expectEqual(@as(u32, ack_end) +% 100_000, response.end_deadline);
    try std.testing.expect(response.includes_address(response.end_deadline -% 1));
    try std.testing.expect(!response.includes_address(response.end_deadline));
    try std.testing.expectEqual(null, PollResponse.after_ack(25, ack_end, true, true, 0x12));
    try std.testing.expectEqual(null, PollResponse.after_ack(25, ack_end, false, false, 0x12));
    try std.testing.expectEqual(null, PollResponse.after_ack(25, ack_end, false, true, 0x02));
}

test "first CCA skips random backoff for zero on every attempt" {
    try std.testing.expectEqual(Phase.tx, Phase.first_tx_phase(false, 4));
    try std.testing.expectEqual(Phase.tx_cca, Phase.first_tx_phase(true, 0));
    try std.testing.expectEqual(Phase.backoff, Phase.first_tx_phase(true, 1));
}

test "one-shot receive consumes only the delivered request identity" {
    var self: Radio = .{ .rx_settings = undefined, .receive_intent = .{ .channel = 11 }, .adjustment = 0, .random = .init(0) };
    self.record_receive();
    const old = self.receive_intent.request();
    self.record_receive();
    self.consume_receive(true, old, false);
    const renewed = self.receive_intent.request();
    try std.testing.expect(renewed != old and renewed != null);
    self.consume_receive(false, renewed, false);
    try std.testing.expectEqual(renewed, self.receive_intent.request());
    self.consume_receive(true, renewed, true);
    try std.testing.expectEqual(renewed, self.receive_intent.request());
    self.consume_receive(true, renewed, false);
    try std.testing.expectEqual(@as(?u64, null), self.receive_intent.request());
}

test "sticky fault preserves the first reason and saturates outside the FIFO" {
    var self: Radio = .{ .rx_settings = undefined, .receive_intent = .{ .channel = 11 }, .adjustment = 0, .random = .init(0) };
    self.record_fault(.missing_capture);
    self.fault.?.count = std.math.maxInt(u32) - 1;
    self.record_fault(.radio_timeout);
    self.record_fault(.clock_stalled);
    try std.testing.expect(self.backlog());
    try std.testing.expectEqual(@as(usize, 0), self.queued);
    try std.testing.expectEqual(Interface.Fault{
        .reason = .missing_capture,
        .count = std.math.maxInt(u32),
    }, self.take_event().?.fault);
    try std.testing.expect(!self.backlog());
}

test "capture freshness rejects a sentinel across TIMER3 rollover" {
    const prime = 0xffff_fffa;
    try std.testing.expect(!capture_in_arm(prime, prime - 1, 10));
    try std.testing.expect(capture_in_arm(prime, 3, 10));
    try std.testing.expect(!capture_in_arm(prime, 11, 10));
}

test "channel admission enforces 11 through 26 and maps the RF frequency" {
    try std.testing.expect(!valid_channel(10));
    try std.testing.expect(!valid_channel(27));
    for (11..27) |channel| {
        try std.testing.expect(valid_channel(@intCast(channel)));
        try std.testing.expectEqual(5 + (channel - 11) * 5, channel_frequency(@intCast(channel)));
    }
}

test "captured END selects one complete settings generation across cutovers and wrap" {
    var versions: RxSettingsVersions = .init(.{
        .config = .{ .pan_id = 0x1234, .short_address = 3 },
        .sources = .{ .enabled = true },
    });
    const prime = 0xffff_fff0;
    versions.reset_arm(prime);
    try SourceMatch.add(&versions.entries[0].settings.sources.short, @as(u16, 1));
    const bytes = [_]u8{ 0x63, 0x88, 9, 0x34, 0x12, 3, 0, 1, 0, 0x04 };
    const next = versions.edit();
    try SourceMatch.remove(&next.sources.short, @as(u16, 1));
    next.config.tx_power = -4;
    versions.publish(0);
    const older = versions.at_end(0xffff_ffff, prime).classify(&bytes, true, true).ack;
    try std.testing.expect(older.pending);
    try std.testing.expectEqual(@as(i8, 0), older.power);
    const updated = versions.at_end(0, prime).classify(&bytes, true, true).ack;
    try std.testing.expect(!updated.pending);
    try std.testing.expectEqual(@as(i8, -4), updated.power);

    versions.edit().config.tx_power = -8;
    versions.publish(0);
    try std.testing.expectEqual(@as(i8, 0), versions.at_end(0xffff_ffff, prime).config.tx_power);
    try std.testing.expectEqual(@as(i8, -8), versions.at_end(0, prime).config.tx_power);
    versions.edit().config.short_address = 4;
    versions.publish(1);
    versions.edit().config.promiscuous = true;
    versions.publish(2);
    const pinned = versions.at_end(0, prime).classify(&bytes, true, true).ack;
    try std.testing.expectEqual(@as(u8, 9), pinned.sequence);
    try std.testing.expect(!pinned.pending);
    try std.testing.expectEqual(@as(i8, -8), pinned.power);
    try std.testing.expect(versions.current().classify(&bytes, true, true) == .accept);
}

const CloseFixture = struct {
    disabled: bool = false,
    disabled_after_read: bool = false,
    address: ?u32 = null,
    disabled_reads: usize = 0,
    address_reads: usize = 0,

    fn disabled_latch(self: *CloseFixture) bool {
        self.disabled_reads += 1;
        defer if (self.disabled_after_read) {
            self.disabled = true;
        };
        return self.disabled;
    }

    fn address_latch(self: *CloseFixture) bool {
        self.address_reads += 1;
        return self.address != null;
    }

    fn address_capture(self: *CloseFixture) ?u32 {
        return self.address;
    }
};

test "Deinit or sender ACK expiry consumes one committed close boundary" {
    var io: CloseFixture = .{ .disabled_after_read = true, .address = 100 };
    var saved: ?Radio.Close = null;
    const first = commit_boundary(&saved, &io, .{ .reserved = true, .cutoff = 100 });
    try std.testing.expect(!first.disabled and !first.owned);
    io.address = 99;
    const takeover = commit_boundary(&saved, &io, .{ .reserved = true, .cutoff = 100 });
    try std.testing.expectEqual(first, takeover);
    try std.testing.expectEqual(@as(usize, 1), io.disabled_reads);
    try std.testing.expectEqual(@as(usize, 1), io.address_reads);
}

test "buffer-missing DISABLED before commitment faults, later DISABLED belongs to the close" {
    var io: CloseFixture = .{ .disabled = true };
    var saved: ?Radio.Close = null;
    try std.testing.expect(commit_boundary(&saved, &io, .{ .buffer_missing = true }).unexpected_disabled);
    saved = null;
    io = .{ .disabled_after_read = true };
    const close = commit_boundary(&saved, &io, .{ .buffer_missing = true });
    try std.testing.expect(io.disabled and !close.disabled and !close.unexpected_disabled and !close.owned);
}

test "late backoff END does not take ownership from a slot close" {
    var io: CloseFixture = .{ .disabled = true, .address = 99 };
    var saved: ?Radio.Close = null;
    try std.testing.expect(!commit_boundary(&saved, &io, .{ .reserved = true, .slot_proceed = true }).owned);
    saved = null;
    const established = commit_boundary(&saved, &io, .{ .reserved = true, .established = true, .slot_proceed = true });
    try std.testing.expect(established.owned);
}

test "admission uses the timer sample before the hardware reads that straddle expiry" {
    const response: PollResponse = .{ .channel = 25, .end_deadline = 0 };
    const tick_before_reads: u32 = std.math.maxInt(u32);
    try std.testing.expect(!response.due(tick_before_reads));
    var io: CloseFixture = .{ .disabled_after_read = true, .address = 0 };
    var saved: ?Radio.Close = null;
    const close = commit_boundary(&saved, &io, .{ .reserved = true, .cutoff = response.end_deadline });
    try std.testing.expect(io.disabled and !close.owned);
    try std.testing.expect(response.due(0));
    try std.testing.expect(response.due(1));
}

test "post-expiry CCA uses the resolved channel at the final admission sample" {
    const response: PollResponse = .{ .channel = 25, .end_deadline = 200 };
    for ([_]?u8{ null, 25 }) |renewal| {
        var self: Radio = .{ .rx_settings = undefined, .receive_intent = .{ .channel = 11 }, .adjustment = 0, .random = .init(0) };
        self.poll_response = response;
        self.receive_intent.after_poll = renewal;
        try std.testing.expect(!response.due(199));
        try std.testing.expectEqual(@as(u8, 25), self.listen_channel());
        try std.testing.expect(response.due(200));
        self.promote_response();
        try std.testing.expectEqual(renewal orelse 11, self.listen_channel());
        self.consume_receive(true, self.receive_intent.request(), false);
        try std.testing.expectEqual(renewal orelse 11, self.listen_channel());
    }
}

test "failed Enable startup diagnostic can publish while disabled" {
    var self: Radio = .{ .rx_settings = undefined, .receive_intent = .{ .channel = 11 }, .adjustment = 0, .random = .init(0) };
    self.record_fault(.radio_reset);
    self.record_fault(.timer_retirement);
    try std.testing.expect(!self.enabled and self.backlog());
    try std.testing.expectEqual(@as(usize, 0), self.queued);
    try std.testing.expectEqual(Interface.Fault{ .reason = .radio_reset, .count = 2 }, self.take_event().?.fault);
    try std.testing.expect(self.take_event() == null);
}

test "PHR and DMA lengths respect FCS storage and TX limits" {
    try std.testing.expectEqual(@as(?u8, null), Radio.psdu_payload_len(1));
    try std.testing.expectEqual(@as(?u8, 0), Radio.psdu_payload_len(2));
    try std.testing.expectEqual(@as(?u8, 125), Radio.psdu_payload_len(127));
    try std.testing.expectEqual(@as(?u8, null), Radio.psdu_payload_len(128));
    try std.testing.expectEqual(null, try header.tx_ack_header(&@as([125]u8, @splat(0))));
    try std.testing.expectError(error.InvalidFrame, header.tx_ack_header(&@as([126]u8, @splat(0))));
}

test "ED maximum compare fits and the next duration is rejected" {
    const largest = max_ed_samples * ed_sample_us;
    try std.testing.expectEqual(@as(?u32, 1), ed_sample_count(0));
    try std.testing.expectEqual(@as(?u32, 2), ed_sample_count(129));
    try std.testing.expectEqual(@as(?u32, max_ed_samples), ed_sample_count(largest));
    try std.testing.expectEqual(@as(?u32, null), ed_sample_count(largest + 1));
}

test "RXCRC converts to the FCS octets on air" {
    // Register value the nRF52840 reported for the PSDU 41 88 00 34 12 ff ff 01 00 00 01 2d 2f.
    try std.testing.expectEqual([2]u8{ 0x2d, 0x2f }, Radio.fcs_octets(0xb4f4));
}

test "FCS and promiscuous policy determine RX delivery and ACK suppression" {
    const bytes = [_]u8{ 0x61, 0x88, 9, 0x34, 0x12, 3, 0, 1, 0 };
    var settings: RxSettings = .{ .config = .{ .pan_id = 0x1234, .short_address = 3 } };
    try std.testing.expect(settings.classify(&bytes, true, true) == .ack);
    try std.testing.expect(settings.classify(&bytes, false, true) == .reject);
    settings.deliver_bad_fcs = true;
    try std.testing.expect(settings.classify(&bytes, false, true) == .accept);
    settings.config.promiscuous = true;
    try std.testing.expect(settings.classify(&bytes, true, true) == .accept);
}

test "unsolicited ACK is filtered outside TX ACK wait except in promiscuous mode" {
    const ack = [_]u8{ 0x12, 0, 9 };
    const newer_frame = [_]u8{ 0x05, 0x20, 9 };
    var settings: RxSettings = .{ .config = .{} };
    try std.testing.expect(settings.classify(&ack, true, true) == .reject);
    try std.testing.expect(settings.classify(&newer_frame, true, true) == .reject);
    settings.config.promiscuous = true;
    try std.testing.expect(settings.classify(&ack, true, true) == .accept);
    try std.testing.expect(settings.classify(&newer_frame, true, true) == .accept);
}

test "busy hardware and software slots share the post-increment exhaustion and BE cap" {
    var tx: Tx = undefined;
    tx.max_backoffs = 5;
    tx.backoffs = 0;
    tx.be = 3;
    for (1..6) |charged| {
        try std.testing.expect(tx.charge_busy(5));
        try std.testing.expectEqual(charged, tx.backoffs);
        try std.testing.expectEqual(@as(u4, if (charged == 1) 4 else 5), tx.be);
    }
    try std.testing.expect(!tx.charge_busy(5));
    try std.testing.expectEqual(@as(u8, 6), tx.backoffs);
    try std.testing.expectEqual(@as(u4, 5), tx.be);
    tx.max_backoffs = 0;
    tx.backoffs = 0;
    try std.testing.expect(!tx.charge_busy(5));
}

test "max ACK retries terminate and no-AR TX bypasses ACK retry" {
    var tx: Tx = undefined;
    tx.sequence = 9;
    tx.retries_left = max_frame_retries;
    for (0..max_frame_retries) |_| try std.testing.expect(tx.retry());
    try std.testing.expect(!tx.retry());
    tx.sequence = null;
    tx.retries_left = max_frame_retries;
    try std.testing.expect(!tx.retry());
}

test "abandoning immediate ACK clears both metadata bits while preserving the frame" {
    var frame: Frame = .{
        .data = undefined,
        .len = 0,
        .metadata = .{
            .bytes = &.{},
            .fcs = .{ 0, 0 },
            .channel = 25,
            .rssi = -50,
            .lqi = 100,
            .timestamp_us = 42,
            .acked_with_frame_pending = true,
        },
    };
    frame.settle_ack(true);
    try std.testing.expect(frame.metadata.ack_sent and frame.metadata.acked_with_frame_pending);
    frame.settle_ack(false);
    try std.testing.expect(!frame.metadata.ack_sent and !frame.metadata.acked_with_frame_pending);
    try std.testing.expectEqual(@as(?u64, 42), frame.metadata.timestamp_us);
}

test "a queued result has no room for a frame, so the next RX arm does not wait for a frame copy" {
    try std.testing.expect(@sizeOf(Queued) <= 32);
}

test "sticky fault precedes saved teardown results and preserves old visible timestamps" {
    var self: Radio = .{ .rx_settings = undefined, .receive_intent = .{ .channel = 11 }, .adjustment = 0, .random = .init(0) };
    if (enhanced) self.tx.plan = .{};
    self.queue[0] = .{ .tx_started = .{ .timestamp_us = 123, .attempt = 1 } };
    self.queue[1] = .{ .tx_done = .{ .timestamp = 123, .status = .aborted, .acked = false } };
    self.queued = 2;
    self.reservation.remaining = 0;
    self.clear_result_times(1);
    self.record_fault(.timer_retirement);
    try std.testing.expectEqual(.timer_retirement, self.take_event().?.fault.reason);
    try std.testing.expectEqual(@as(?u64, 123), self.take_event().?.tx_started.timestamp_us);
    try std.testing.expectEqual(@as(?u64, null), self.take_event().?.tx_done.timestamp_us);
    try std.testing.expect(self.reservation.remaining == null and !self.backlog());
}

test {
    _ = @import("ieee802154_header.zig");
    _ = @import("ieee802154_phy.zig");
    _ = @import("ieee802154_src_match.zig");
}

fn expect_overrun(iface: Interface) !void {
    try std.testing.expectEqual(Interface.RxError.overrun, iface.poll().?.rx_error);
}

fn init_test_radio(self: *Radio) !Interface {
    microzig.Fixture.reset();
    try self.init(.{ .channel = 25, .rx_on_when_idle = false, .pan_id = 0x1234, .short_address = 3 });
    const iface = self.ieee802154_radio();
    try iface.enable();
    return iface;
}

fn start_test_tx(iface: Interface) !void {
    try iface.transmit(&.{
        .bytes = &.{ 0x41, 0x88, 1, 0x34, 0x12, 0xff, 0xff, 3, 0 },
        .channel = 25,
        .csma_ca = false,
    });
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(@as(usize, 1), microzig.fx.start);
}

test "enhanced driver: receive-after hears a beacon before any foreground service" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    const broadcast = [_]u8{ 0x41, 0x88, 1, 0x34, 0x12, 0xff, 0xff, 3, 0 };
    const beacon = [_]u8{ 0, 0x80, 2, 0x34, 0x12, 1, 0 };
    try iface.transmit(&.{ .bytes = &broadcast, .channel = 18, .csma_ca = false, .receive_after = true });
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(service_test_radio());
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(Phase.rx, self.phase);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &beacon);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(service_test_radio());
    _ = iface.poll().?.tx_started;
    try std.testing.expectEqual(.sent, iface.poll().?.tx_done.status);
    const received = iface.poll().?.rx;
    try std.testing.expectEqual(@as(u8, 18), received.channel);
    try std.testing.expectEqualSlices(u8, &beacon, received.bytes);
    try std.testing.expect(self.rx_settings.current().config.rx_on_when_idle);
}

test "enhanced driver: receive-after applies to sender ACK and busy CCA terminals" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |busy| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.transmit(&.{
            .bytes = &test_ack_request,
            .channel = 18,
            .csma_ca = busy,
            .max_csma_backoffs = 0,
            .receive_after = true,
        });
        if (busy) {
            microzig.Fixture.dispatch_ready_rx();
            try std.testing.expect(service_test_radio());
            microzig.Fixture.advance(self.measurement_origin.? +% ed_sample_us);
            microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
            try std.testing.expect(service_test_radio());
        } else {
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            try std.testing.expect(service_test_radio());
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(Phase.ack_rx, self.phase);
            microzig.Fixture.dispatch_ready_rx();
            test_frame(&self, &.{ 2, 0, 1 });
            microzig.Fixture.advance(self.tx.on_air_end +% 192);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(self.tx.on_air_end +% 407);
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(service_test_radio());
        }
        try std.testing.expectEqual(Phase.rx, self.phase);
        try std.testing.expectEqual(@as(u8, 18), self.listen_channel());
        if (!busy) _ = iface.poll().?.tx_started;
        try std.testing.expectEqual(if (busy) Interface.TxStatus.channel_access_failure else .acked, iface.poll().?.tx_done.status);
    }
}

test "enhanced driver: sleep disable and either idle setting override receive-after" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]enum { sleep, disable, idle_off, idle_on }{ .sleep, .disable, .idle_off, .idle_on }) |change| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.transmit(&.{ .bytes = &test_unicast, .channel = 18, .csma_ca = false, .receive_after = true });
        switch (change) {
            .sleep => try iface.sleep(),
            .disable => try iface.disable(),
            .idle_off, .idle_on => {
                try iface.set_rx_on_when_idle(change == .idle_on);
                microzig.Fixture.raise(&radio.EVENTS_TXREADY);
                try std.testing.expect(service_test_radio());
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                try std.testing.expect(service_test_radio());
                _ = iface.poll().?.tx_started;
            },
        }
        try std.testing.expectEqual(@as(u8, 25), self.receive_intent.channel);
        try std.testing.expectEqual(change == .idle_on, self.rx_settings.current().config.rx_on_when_idle);
        try std.testing.expectEqual(switch (change) {
            .sleep, .disable => Interface.TxStatus.aborted,
            .idle_off, .idle_on => .sent,
        }, iface.poll().?.tx_done.status);
    }
}

test "explicit stop aborts unprocessed RX END once" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_END);

    try iface.disable();
    try std.testing.expectEqual(Interface.State.disabled, iface.state());
    try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    _ = service_test_radio();
    _ = service_test_timer();
    try std.testing.expect(iface.poll() == null);
    try self.deinit();
}

test "an explicit stop publishes a latched TX start before the abort even with PHYEND and DISABLED present" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try start_test_tx(iface);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);

    try iface.sleep();
    try std.testing.expectEqual(Interface.State.sleep, iface.state());
    try std.testing.expect(iface.poll().?.tx_started.timestamp_us != null);
    try std.testing.expectEqual(Interface.TxStatus.aborted, iface.poll().?.tx_done.status);
    try std.testing.expect(iface.poll() == null);
}

test "ADDRESS and PHYEND give the same TX timestamp, the end of the SFD on air" {
    for ([_]bool{ true, false }) |from_address| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try start_test_tx(iface);
        const address = iface.now_us();
        const frame_us = phy.sfd_to_frame_end_us(self.tx.len + Interface.fcs_len);
        if (from_address) {
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(microzig.fx.tick + phy.tx_address_lead_us);
        } else {
            microzig.Fixture.advance(microzig.fx.tick + phy.tx_address_lead_us + frame_us);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        }
        try iface.sleep();
        try std.testing.expectEqual(address + 22, iface.poll().?.tx_started.timestamp_us.?);
    }
}

test "a TX start waits for the end of the SFD, and a stop before it publishes none" {
    for ([_]bool{ false, true }) |stop| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try start_test_tx(iface);
        microzig.fx.timer_step = 0;
        const address = iface.now_us();
        const address_tick = microzig.fx.tick;
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(address_tick + phy.tx_address_lead_us / 2);
        try std.testing.expect(service_test_radio());
        try std.testing.expect(iface.poll() == null);
        if (stop) {
            try iface.sleep();
            const done = iface.poll().?.tx_done;
            try std.testing.expectEqual(Interface.TxStatus.aborted, done.status);
            try std.testing.expectEqual(0, done.timestamp_us);
        } else {
            // ADDRESS is masked, and the timer returns at the end of the SFD.
            try std.testing.expect(!service_test_radio());
            try std.testing.expect(!service_test_timer());
            microzig.Fixture.advance(address_tick + phy.tx_address_lead_us);
            try std.testing.expect(!service_test_radio());
            try std.testing.expect(service_test_timer());
            try std.testing.expectEqual(address + phy.tx_address_lead_us, iface.poll().?.tx_started.timestamp_us);
            try std.testing.expect(self.deadline == null);
        }
        try std.testing.expect(iface.poll() == null);
    }
}

fn finish_sfd_before_disable() void {
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.advance(microzig.fx.tick + phy.tx_address_lead_us);
}

test "a stop keeps the start of an SFD that ends before DISABLE" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try start_test_tx(iface);
    microzig.fx.on_radio_state_read = finish_sfd_before_disable;
    try iface.sleep();
    try std.testing.expect(iface.poll().? == .tx_started);
    try std.testing.expectEqual(Interface.TxStatus.aborted, iface.poll().?.tx_done.status);
    try std.testing.expect(iface.poll() == null);
}

fn reach_sfd_end_after_disable() void {
    microzig.fx.on_capture = .{ .number = microzig.fx.capture_count + 1, .call = advance_past_sfd_end };
}

fn advance_past_sfd_end() void {
    microzig.Fixture.advance(microzig.fx.tick + 2);
}

test "a TX stopped one tick before the end of the SFD publishes no start, however late the stop is judged" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try start_test_tx(iface);
    microzig.fx.timer_step = 0;
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    const address = microzig.fx.tick;
    microzig.Fixture.advance(address + phy.tx_address_lead_us - 1);
    microzig.fx.on_disable = reach_sfd_end_after_disable;
    try iface.sleep();
    try std.testing.expectEqual(@as(?u32, address + phy.tx_address_lead_us - 1), microzig.fx.disable_completed_at);
    try std.testing.expect(microzig.fx.on_capture == null);
    const done = iface.poll().?.tx_done;
    try std.testing.expectEqual(Interface.TxStatus.aborted, done.status);
    try std.testing.expectEqual(0, done.timestamp_us);
    try std.testing.expect(iface.poll() == null);
}

test "a stopped TX has a start exactly if the radio stopped at or after the end of the SFD" {
    var outcomes: std.EnumSet(enum { started, cut }) = .empty;
    // The clock reaches the deadline before the stop, or after a capture it makes.
    for (0..20) |row| {
        const captures = row / 2;
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try start_test_tx(iface);
        microzig.fx.timer_step = 0;
        microzig.fx.stop_capture = if (row % 2 == 0) .prompt else .delayed;
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        const end = microzig.fx.tick + phy.tx_address_lead_us;
        microzig.Fixture.advance(if (captures == 0) end else end - 1);
        microzig.fx.jump_tick = end;
        microzig.fx.jump_after_capture = microzig.fx.capture_count + captures;
        try iface.sleep();
        const started = microzig.fx.disable_completed_at.? >= end;
        outcomes.insert(if (started) .started else .cut);
        if (started) try std.testing.expect((iface.poll() orelse return error.MissingEvent) == .tx_started);
        const event = iface.poll() orelse return error.MissingEvent;
        try std.testing.expectEqual(Interface.TxStatus.aborted, event.tx_done.status);
        try std.testing.expectEqual(started, event.tx_done.timestamp_us != 0);
        try std.testing.expect(!ack_launch.enabled() and microzig.fx.delayed_capture == null);
    }
    try std.testing.expect(outcomes.contains(.started) and outcomes.contains(.cut));
}

test "a stopped TX whose stop was not captured faults and has an untimed start" {
    // CC0 still holds the RXREADY tick of a CCA.
    for ([_]bool{ false, true }) |use_cca| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        if (use_cca) {
            try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .max_csma_backoffs = 0 });
            microzig.Fixture.dispatch_ready_rx();
            microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            try std.testing.expect(service_test_radio());
        } else try start_test_tx(iface);
        microzig.fx.timer_step = 0;
        microzig.fx.stop_capture = .missing;
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(microzig.fx.tick + phy.tx_address_lead_us);

        try std.testing.expectError(error.HardwareFault, iface.disable());
        try std.testing.expectEqual(.missing_capture, iface.poll().?.fault.reason);
        try std.testing.expectEqual(null, iface.poll().?.tx_started.timestamp_us);
        const terminal = iface.poll().?.tx_done;
        try std.testing.expectEqual(.aborted, terminal.status);
        try std.testing.expectEqual(null, terminal.timestamp_us);
        try std.testing.expect(iface.poll() == null);
    }
}

test "a stopped TX whose stop was not captured has a start only if it stopped after the end of the SFD" {
    var outcomes: std.EnumSet(enum { started, crossed, unproven }) = .empty;
    // The clock reaches the deadline before the stop, or after a capture it makes.
    for (0..12) |captures| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try start_test_tx(iface);
        microzig.fx.timer_step = 0;
        microzig.fx.stop_capture = .missing;
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        const end = microzig.fx.tick + phy.tx_address_lead_us;
        microzig.Fixture.advance(if (captures == 0) end else end - 1);
        microzig.fx.jump_tick = end;
        microzig.fx.jump_after_capture = microzig.fx.capture_count + captures;

        try std.testing.expectError(error.HardwareFault, iface.disable());
        try std.testing.expectEqual(.missing_capture, iface.poll().?.fault.reason);
        var event = iface.poll().?;
        const stopped_at = microzig.fx.ppi_stopped_at.?;
        if (event == .tx_started) {
            try std.testing.expect(stopped_at >= end);
            try std.testing.expectEqual(null, event.tx_started.timestamp_us);
            outcomes.insert(.started);
            event = iface.poll().?;
        } else outcomes.insert(if (stopped_at < end and microzig.fx.capture_count >= microzig.fx.jump_after_capture) .crossed else .unproven);
        try std.testing.expectEqual(.aborted, event.tx_done.status);
        try std.testing.expectEqual(null, event.tx_done.timestamp_us);
        try std.testing.expect(iface.poll() == null);
    }
    try std.testing.expect(outcomes.contains(.started) and outcomes.contains(.crossed));
}

test "a stopped TX has no start without proof that the SFD ended" {
    for ([_]enum { address_capture, already_stopped }{ .address_capture, .already_stopped }) |missing| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try start_test_tx(iface);
        microzig.fx.timer_step = 0;
        microzig.fx.ack_capture_stalls = missing == .address_capture;
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        if (missing == .already_stopped) {
            microzig.Fixture.advance(microzig.fx.tick + phy.tx_address_lead_us - 1);
            radio.TASKS_DISABLE.write_raw(1);
        }
        microzig.Fixture.advance(microzig.fx.tick + phy.tx_address_lead_us);

        if (missing == .address_capture) {
            try std.testing.expectError(error.HardwareFault, iface.disable());
            try std.testing.expectEqual(.missing_capture, iface.poll().?.fault.reason);
        } else try iface.disable();
        try std.testing.expectEqual(.aborted, iface.poll().?.tx_done.status);
        try std.testing.expect(iface.poll() == null);
    }
}

test "a TX start whose capture was missed once stays untimed" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try start_test_tx(iface);
    microzig.fx.ack_capture_stalls = true;
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expectEqual(null, self.tx_sfd_end());
    timer.CC[tx_sfd_cc].raw = microzig.fx.tick;
    try std.testing.expectEqual(null, self.tx_capture(.address));
}

test "a capture failure in Disable emits one untimed proven start and terminal" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try start_test_tx(iface);
    microzig.fx.ack_capture_stalls = true;
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.fx.ack_capture_stalls = false;
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);

    try std.testing.expectError(error.HardwareFault, iface.disable());
    try std.testing.expectEqual(Interface.State.disabled, iface.state());
    try std.testing.expectEqual(Interface.Fault{ .reason = .missing_capture }, iface.poll().?.fault);
    try std.testing.expectEqual(@as(?u64, null), iface.poll().?.tx_started.timestamp_us);
    const terminal = iface.poll().?.tx_done;
    try std.testing.expectEqual(Interface.TxStatus.aborted, terminal.status);
    try std.testing.expectEqual(@as(?u64, null), terminal.timestamp_us);
    try std.testing.expect(iface.poll() == null);
}

test "unverified TIMER3 retirement isolates producers, leaves terminals and quarantines routing" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.energy_scan(25, 128);
    microzig.fx.timer_retirement_stalls = true;
    try std.testing.expectError(error.HardwareFault, iface.disable());
    try std.testing.expectEqual(Interface.State.disabled, iface.state());
    try std.testing.expect(!microzig.fx.enabled[@backingInt(microzig.cpu.Interrupt.RADIO)]);
    try std.testing.expect(!microzig.fx.enabled[@backingInt(microzig.cpu.Interrupt.TIMER3)]);
    const stops = microzig.fx.timer_stops;
    try iface.disable();
    try std.testing.expectEqual(stops, microzig.fx.timer_stops);
    try std.testing.expectError(error.HardwareFault, iface.enable());
    try std.testing.expectError(error.Busy, self.deinit());
    try std.testing.expectEqual(Interface.Fault{ .reason = .timer_retirement }, iface.poll().?.fault);
    try std.testing.expectEqual(error.Aborted, iface.poll().?.energy_scan_failed);
    try std.testing.expect(iface.poll() == null);
    try std.testing.expectError(error.HardwareFault, self.deinit());
    var other: Radio = undefined;
    try std.testing.expectError(error.Busy, other.init(.{}));
    try std.testing.expectEqual(stops, microzig.fx.timer_stops);
}

test "failed TIMER3 startup publishes a diagnostic while leaving FIFO publication sealed" {
    microzig.Fixture.reset();
    var self: Radio = undefined;
    defer owner = null;
    try self.init(.{});
    const iface = self.ieee802154_radio();
    microzig.fx.timer_step = 0;
    try std.testing.expectError(error.HardwareFault, iface.enable());
    try std.testing.expectEqual(Interface.State.disabled, iface.state());
    try std.testing.expectEqual(@as(usize, 0), self.queued_event_count());
    try std.testing.expectEqual(Interface.FaultPending{
        .pending = true,
        .reason = .clock_stalled,
        .count = 1,
    }, iface.fault_pending());
    microzig.fx.timer_step = 1;
    try iface.enable();
    try iface.sleep();
    try std.testing.expectEqual(Interface.Fault{ .reason = .clock_stalled }, iface.poll().?.fault);
    try std.testing.expect(iface.poll() == null);
}

test "CCA samples its channel after the final cutoff decision under the mask" {
    for ([_]?u8{ null, 25 }) |renewal| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        self.receive_intent.channel = 11;
        self.record_receive();
        self.poll_response = .{ .channel = 25, .end_deadline = 1000 };
        self.receive_intent.after_poll = renewal;
        self.begin_disabled(.rx);
        microzig.Fixture.dispatch_ready_rx();
        microzig.fx.timer_step = 0;
        microzig.Fixture.advance(999);
        microzig.fx.jump_on_capture = microzig.fx.capture_count + 4;
        microzig.fx.jump_tick = 1000;
        try iface.cca();
        try std.testing.expect(self.poll_response == null and self.receive_intent.after_poll == null);
        try std.testing.expectEqual(renewal orelse 11, self.measurement_channel);
        try std.testing.expectEqual(channel_frequency(renewal orelse 11), radio.FREQUENCY.read().FREQUENCY);
        try std.testing.expectEqual(Interface.State.receive, iface.state());
    }
}

const delayed_ed_sample = 151;
const replacement_ed_sample = 19;

test "ED preserves a captured start origin and result across IRQ service order" {
    for ([_]bool{ false, true }) |timer_first| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.energy_scan(25, 128);
        microzig.fx.timer_step = 0;
        microzig.Fixture.advance(100);
        microzig.Fixture.dispatch_ready_rx();
        microzig.Fixture.advance(200);
        if (timer_first) microzig.cpu.interrupt.set_pending(.TIMER3);
        try std.testing.expect(if (timer_first) service_test_timer() else service_test_radio());
        try std.testing.expectEqual(@as(?u32, 228), self.deadline);
        try expect_radio_drained();
        microzig.fx.defer_shortcut_disabled = true;
        radio.EDSAMPLE.write(.{ .EDLVL = delayed_ed_sample });
        const expected = level_dbm(correct_level(delayed_ed_sample, self.adjustment));
        microzig.Fixture.raise(&radio.EVENTS_EDEND);
        microzig.fx.on_radio_state_read = complete_masked_ed;
        try std.testing.expect(service_test_radio());
        try std.testing.expect(microzig.fx.on_radio_state_read == null);
        try std.testing.expectEqual(@as(u8, replacement_ed_sample), radio.EDSAMPLE.read().EDLVL);
        try std.testing.expectEqual(expected, iface.poll().?.energy_scan_done);
        try expect_radio_drained();
        try std.testing.expect(iface.poll() == null);
    }
}

fn complete_masked_ed() void {
    std.debug.assert(radio.INTENSET.read().EDEND != .Enabled);
    std.debug.assert(radio.EVENTS_EDEND.raw != 0 and ack_launch.enabled());
    radio.EDSAMPLE.write(.{ .EDLVL = replacement_ed_sample });
    microzig.Fixture.complete_shortcut();
}

fn inject_sampled_frame() void {
    std.debug.assert(microzig.fx.mask_depth != 0);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_END);
}

test "FIFO depth ignores a frame latched after taking its interrupt mask" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    const bytes = [_]u8{ 0x41, 0x88, 1, 0x34, 0x12, 3, 0, 1, 0 };
    self.packet[0] = bytes.len + Interface.fcs_len;
    self.packet[1..][0..bytes.len].* = bytes;
    self.packet[1 + bytes.len] = 80;
    radio.CRCSTATUS.write(.{ .CRCSTATUS = .CRCOk });
    microzig.fx.on_mask = inject_sampled_frame;
    try std.testing.expectEqual(@as(usize, 0), self.queued_event_count());
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(@as(usize, 1), self.queued_event_count());
    try std.testing.expectEqualSlices(u8, &bytes, iface.poll().?.rx.bytes);
    try std.testing.expect(iface.poll() == null);
}

fn test_frame(self: *Radio, bytes: []const u8) void {
    self.packet[0] = @intCast(bytes.len + Interface.fcs_len);
    @memcpy(self.packet[1..][0..bytes.len], bytes);
    self.packet[1 + bytes.len] = 80;
    radio.CRCSTATUS.write(.{ .CRCSTATUS = .CRCOk });
    radio.RSSISAMPLE.write(.{ .RSSISAMPLE = 50 });
}

const test_unicast = [_]u8{ 0x41, 0x88, 1, 0x34, 0x12, 3, 0, 1, 0 };
const test_ack_request = [_]u8{ 0x61, 0x88, 1, 0x34, 0x12, 3, 0, 1, 0 };

test "ordinary ADDRESS owns an RX abort even when its capture is missing" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    microzig.fx.ack_capture_stalls = true;
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(Interface.State.disabled, iface.state());
    try std.testing.expectEqual(Interface.Fault{ .reason = .missing_capture }, iface.poll().?.fault);
    try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try std.testing.expect(iface.poll() == null);
    try self.deinit();
}

test "response ownership is strictly before cutoff under either IRQ ordering" {
    for ([_]bool{ false, true }) |timer_first| {
        for ([_]bool{ false, true }) |early| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            self.receive_intent.channel = 11;
            self.poll_response = .{ .channel = 25, .end_deadline = 1000 };
            self.begin_disabled(.rx);
            try iface.receive(25);
            microzig.Fixture.dispatch_ready_rx();
            test_frame(&self, &test_unicast);
            microzig.fx.timer_step = 0;
            microzig.Fixture.advance(if (early) 999 else 1000);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(1400);
            microzig.Fixture.raise(&radio.EVENTS_END);

            try std.testing.expect(if (timer_first) service_test_timer() else service_test_radio());
            if (early) {
                const frame = iface.poll().?.rx;
                try std.testing.expectEqual(@as(u8, 25), frame.channel);
                try std.testing.expectEqualSlices(u8, &test_unicast, frame.bytes);
            }
            try std.testing.expect(iface.poll() == null);
            try std.testing.expectEqual(@as(u8, 25), self.receive_intent.channel);
            try std.testing.expect(self.receive_intent.request() != null);
            try std.testing.expect(self.poll_response == null);
        }
    }
}

test "sender ACK cutoff takes one quiet or owned close through either IRQ" {
    for ([_]bool{ false, true }) |timer_first| {
        for ([_]bool{ false, true }) |owned| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            try iface.transmit(&.{
                .bytes = &test_ack_request,
                .channel = 25,
                .csma_ca = false,
                .max_frame_retries = 0,
            });
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            try std.testing.expect(service_test_radio());
            microzig.fx.timer_step = 0;
            microzig.Fixture.advance(500);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(1000);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);

            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(Phase.ack_rx, self.phase);
            try std.testing.expect(iface.poll().? == .tx_started);
            microzig.Fixture.dispatch_ready_rx();
            const cutoff = self.deadline.?;
            if (owned) {
                microzig.Fixture.advance(cutoff - 1);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            }
            microzig.Fixture.advance(cutoff);
            if (!timer_first and !owned) pend_dispatch();
            try std.testing.expect(if (timer_first) service_test_timer() else service_test_radio());
            if (owned) {
                try std.testing.expect(iface.poll() == null);
                try std.testing.expect(self.close.?.owned);
                test_frame(&self, &.{ 0x02, 0, 1 });
                microzig.Fixture.advance(cutoff + 32);
                microzig.Fixture.raise(&radio.EVENTS_END);

                try std.testing.expect(service_test_radio());
            }
            try std.testing.expectEqual(Interface.TxStatus.no_ack, iface.poll().?.tx_done.status);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "quiet full FIFO withholds START and restoration retains a live response cutoff" {
    for ([_]bool{ false, true }) |response| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        for (0..event_capacity) |_| self.enqueue(.{ .rx_error = .aborted });
        if (response) self.poll_response = .{ .channel = 25, .end_deadline = 1000 };
        try iface.receive(25);
        if (response) self.begin_disabled(.rx);
        try std.testing.expect(!self.rx_reserved);
        try std.testing.expectEqual(@as(u32, 1), self.overrun);
        try std.testing.expectEqual(@as(u32, 0), radio.PACKETPTR.raw);
        try std.testing.expect(radio.SHORTS.read().RXREADY_START != .Enabled);
        microzig.Fixture.dispatch_ready_rx();
        try std.testing.expectEqual(.RxIdle, radio.STATE.read().STATE);
        try std.testing.expectEqual(@as(usize, 0), microzig.fx.start);
        try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
        microzig.Fixture.dispatch_ready_rx();
        try std.testing.expectEqual(@as(usize, 1), microzig.fx.start);
        try expect_radio_drained();
        try std.testing.expect(self.rx_reserved);
        try std.testing.expectEqual(@as(usize, event_capacity - 1), self.queued_event_count());
        if (response) {
            try std.testing.expectEqual(@as(?u32, 1000), self.deadline);
            try std.testing.expectEqual(channel_frequency(25), radio.FREQUENCY.read().FREQUENCY);
        }
    }
}

fn receive_test_frame(self: *Radio) !void {
    test_frame(self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    microzig.Fixture.advance(microzig.fx.tick + 400);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(service_test_radio());
    // The pended dispatch sets up the next arm.
    if (self.rx_replacement != null) try std.testing.expect(service_test_radio());
}

test "an ordered overrun marker precedes later FIFO results" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    for (0..event_capacity) |_| self.enqueue(.{ .rx_error = .aborted });
    try iface.receive(25);
    try std.testing.expect(!self.rx_reserved);
    try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(self.rx_reserved);
    try receive_test_frame(&self);
    for (1..event_capacity) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try expect_overrun(iface);
    try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
    try std.testing.expect(iface.poll() == null);
}

test "a buffer-missing arm reports overrun once per episode" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    for (0..event_capacity) |_| self.enqueue(.{ .rx_error = .aborted });
    try iface.set_rx_on_when_idle(true);
    try std.testing.expect(!self.rx_reserved);
    try std.testing.expectEqual(@as(u32, 1), self.overrun);
    // A retune re-arms without storage in the same episode: no new report.
    try iface.receive(26);
    try std.testing.expect(!self.rx_reserved);
    try std.testing.expectEqual(@as(u32, 1), self.overrun);
    for (0..event_capacity) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try expect_overrun(iface);
    try std.testing.expect(iface.poll() == null);

    // Poll freed a slot, so filling the FIFO again starts a new episode.
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(self.rx_reserved);
    for (0..event_capacity - 1) |_| self.enqueue(.{ .rx_error = .aborted });
    try receive_test_frame(&self);
    try std.testing.expect(!self.rx_reserved);
    try std.testing.expectEqual(@as(u32, 1), self.overrun);
    for (0..event_capacity - 1) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
    try expect_overrun(iface);
    try std.testing.expect(iface.poll() == null);
}

test "a later starvation folds into the unread marker's position" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    for (0..event_capacity) |_| self.enqueue(.{ .rx_error = .aborted });
    try iface.set_rx_on_when_idle(true);
    try std.testing.expectEqual(@as(usize, event_capacity), self.overrun_before);
    try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(self.rx_reserved);
    // Frame F fills the FIFO, so the next arm starts a new episode.
    try receive_test_frame(&self);
    try std.testing.expect(!self.rx_reserved);
    try std.testing.expectEqual(@as(u32, 2), self.overrun);
    // The new episode keeps the unread marker's position, before F.
    for (1..event_capacity) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try expect_overrun(iface);
    try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
    try std.testing.expect(iface.poll() == null);
}

test "poll returns a leading marker without arming RX against a full FIFO" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    for (0..event_capacity) |_| self.enqueue(.{ .rx_error = .aborted });
    try iface.set_rx_on_when_idle(true);
    try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    microzig.Fixture.dispatch_ready_rx();
    try receive_test_frame(&self);
    try std.testing.expect(!self.rx_reserved);
    // Draining the aborts re-arms reserved and brings the marker to the head.
    for (1..event_capacity) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try std.testing.expect(self.rx_reserved);
    try std.testing.expectEqual(@as(usize, 0), self.overrun_before);
    try std.testing.expectEqual(@as(usize, 1), self.queued);
    // Fill the FIFO up to the arm's slot and receive into it.
    for (0..event_capacity - 2) |_| self.enqueue(.{ .rx_error = .aborted });
    microzig.Fixture.dispatch_ready_rx();
    try receive_test_frame(&self);
    try std.testing.expect(!self.rx_reserved);
    try std.testing.expectEqual(@as(usize, event_capacity), self.queued);
    // Reading the marker frees no slot, so poll must not re-arm.
    try expect_overrun(iface);
    try std.testing.expect(!self.rx_reserved);
    try std.testing.expectEqual(@as(usize, event_capacity), self.queued);
    try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
    try std.testing.expect(self.rx_reserved);
}

fn reach_backoff_slot() void {
    microzig.Fixture.advance(owner.?.backoff_tick.?);
}

test "a buffer-missing backoff arm whose slot is due reports no overrun" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_rx_on_when_idle(true);
    try iface.sleep();
    // With the TX reservation, these leave no RX slot.
    for (0..event_capacity - 2) |_| self.enqueue(.{ .rx_error = .aborted });
    _ = seed_test_backoff(&self);
    microzig.fx.on_packetptr_clear = reach_backoff_slot;
    try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25 });
    try std.testing.expect(microzig.fx.on_packetptr_clear == null);
    // The arm took the slot without issuing RXEN.
    try std.testing.expect(self.backoff_tick == null and self.phase != .backoff);
    try std.testing.expectEqual(@as(u32, 0), self.overrun);
    try std.testing.expect(!self.starved_reported);
}

test "an owner's abort without its slot at a Mode stop faults and counts" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    for (0..event_capacity - 1) |_| self.enqueue(.{ .rx_error = .aborted });
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    // Break the invariant: an event takes the owner's slot.
    self.enqueue(.{ .rx_error = .fcs });
    try iface.sleep();
    try std.testing.expectEqual(Interface.Fault{ .reason = .event_reservation }, iface.poll().?.fault);
    for (0..event_capacity - 1) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try std.testing.expectEqual(Interface.RxError.fcs, iface.poll().?.rx_error);
    try expect_overrun(iface);
    try std.testing.expect(iface.poll() == null);
}

test "poll retirement fault keeps the FIFO head in both poll modes" {
    for ([_]enum { ordinary, response, backoff }{ .ordinary, .response, .backoff }) |origin| {
        for ([_]Interface.PollMode{ .drain, .preserve_fault }) |mode| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            if (origin == .backoff) {
                try iface.set_rx_on_when_idle(true);
                try iface.sleep();
                _ = seed_test_backoff(&self);
            }
            const fifo_count: usize = if (origin == .backoff) event_capacity - 2 else event_capacity;
            self.enqueue(.{ .rx_error = .fcs });
            for (1..fifo_count) |_| self.enqueue(.{ .rx_error = .aborted });
            switch (origin) {
                .ordinary => try iface.receive(25),
                .response => {
                    self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
                    self.begin_disabled(.rx);
                },
                .backoff => try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25 }),
            }
            microzig.Fixture.dispatch_ready_rx();
            try std.testing.expect(!self.rx_reserved);
            try std.testing.expectEqual(@as(u32, @bitCast(@as(@TypeOf(radio.SHORTS).underlying_type, .{
                .DISABLED_RSSISTOP = .Enabled,
            }))), radio.SHORTS.raw);
            const writes = EnableWrites.snapshot();
            const read_index = self.read_index;
            microzig.fx.shorts_stuck = true;
            const event = Dispatch.poll(&self, mode);
            if (mode == .preserve_fault) {
                try std.testing.expect(event == null);
                try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
            } else {
                try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, event.?.fault);
            }
            try writes.expect_delta(0, 0);
            try std.testing.expectEqual(read_index, self.read_index);
            try std.testing.expectEqual(fifo_count + @intFromBool(origin == .backoff), self.queued);
            try std.testing.expectEqual(Interface.RxError.fcs, iface.poll().?.rx_error);
            for (1..fifo_count) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
            try expect_overrun(iface);
            if (origin == .backoff) try expect_aborted_operation(iface, .tx);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

fn fail_replacement_at_cutoff() void {
    microzig.fx.ppi_disable_stuck = @backingInt(tx_sfd_capture);
    microzig.Fixture.advance(microzig.fx.jump_tick);
}

test "poll retains FIFO head when replacement setup crosses a deadline and retirement fails" {
    for ([_]bool{ false, true }) |backoff| {
        for ([_]Interface.PollMode{ .drain, .preserve_fault }) |mode| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            const count: usize = if (backoff) event_capacity - 2 else event_capacity;
            self.enqueue(.{ .rx_error = .fcs });
            for (1..count) |_| self.enqueue(.{ .rx_error = .aborted });
            if (backoff) {
                try iface.set_rx_on_when_idle(true);
                try iface.sleep();
                _ = seed_test_backoff(&self);
                try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25 });
            } else {
                self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
                self.begin_disabled(.rx);
            }
            microzig.Fixture.dispatch_ready_rx();
            try std.testing.expect(!self.rx_reserved);
            const writes = EnableWrites.snapshot();
            const head = self.read_index;
            microzig.fx.jump_tick = self.deadline.?;
            microzig.fx.on_packetptr_install = fail_replacement_at_cutoff;
            const event = Dispatch.poll(&self, mode);
            try std.testing.expect(microzig.fx.on_packetptr_install == null);
            try writes.expect_delta(0, 0);
            try std.testing.expectEqual(head, self.read_index);
            if (mode == .preserve_fault) try std.testing.expect(event == null);
            const fault = if (mode == .preserve_fault) iface.poll().? else event.?;
            try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, fault.fault);
            try std.testing.expectEqual(Interface.RxError.fcs, iface.poll().?.rx_error);
            for (1..count) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
            try expect_overrun(iface);
            if (backoff) try expect_aborted_operation(iface, .tx);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

fn seed_test_backoff(self: *Radio) u32 {
    for (0..64) |seed| {
        self.random = .init(seed);
        var preview = self.random;
        const be = self.rx_settings.current().config.min_be;
        const slots = preview.random().int(u8) & (@as(u8, 0xff) >> @intCast(8 - be));
        if (slots != 0) return @as(u32, slots) * backoff_us;
    }
    unreachable;
}

fn start_test_backoff(self: *Radio, iface: Interface, cutoff: u32) !void {
    try iface.set_rx_on_when_idle(true);
    try iface.sleep();
    _ = seed_test_backoff(self);
    microzig.fx.timer_step = 0;
    try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .max_csma_backoffs = 4 });
    try std.testing.expectEqual(Phase.backoff, self.phase);
    self.backoff_tick = cutoff;
    self.arm_at(cutoff);
    microzig.Fixture.dispatch_ready_rx();
}

fn service_test_radio() bool {
    return microzig.Fixture.dispatch(.RADIO, radio_interrupt);
}

fn expect_radio_drained() !void {
    // An old source can already be pending in the NVIC. Consuming one
    // stale delivery must leave no level asserted and no second pending IRQ.
    _ = service_test_radio();
    try std.testing.expect(!service_test_radio());
}

fn service_test_timer() bool {
    return microzig.Fixture.dispatch(.TIMER3, timer_interrupt);
}

fn reveal_end_after_disabled() void {
    std.debug.assert(microzig.Fixture.reveal_latch(&radio.EVENTS_END));
}

test "due backoff slot drops late END and charges an established owner before delivery" {
    for ([_]bool{ false, true }) |established| {
        for ([_]bool{ false, true }) |timer_first| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            try start_test_backoff(&self, iface, 1000);
            test_frame(&self, &test_unicast);
            microzig.Fixture.advance(950);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            if (established) {
                try std.testing.expect(service_test_radio());
                try std.testing.expect(self.address_established);
            }
            microzig.Fixture.advance(1000);
            if (established) {
                microzig.Fixture.raise(&radio.EVENTS_END);
            } else {
                // END took its real shortcut while its own CPU latch was hidden.
                const completions = microzig.fx.disable_completions;
                microzig.Fixture.hold_latch(&radio.EVENTS_END);
                microzig.Fixture.raise(&radio.EVENTS_END);
                try std.testing.expectEqual(completions + 1, microzig.fx.disable_completions);
                try std.testing.expectEqual(@as(?u32, 1000), microzig.fx.disable_completed_at);
                try std.testing.expectEqual(@as(u32, 1000), timer.CC[tx_sfd_cc].raw);
                try std.testing.expect(radio.EVENTS_END.raw == 0 and radio.EVENTS_DISABLED.raw != 0);
                microzig.fx.on_radio_state_read = reveal_end_after_disabled;
            }
            const disables = microzig.fx.disables;
            try std.testing.expect(if (timer_first) service_test_timer() else service_test_radio());
            try std.testing.expectEqual(disables, microzig.fx.disables);
            if (established) {
                try std.testing.expectEqual(@as(u8, 1), self.tx.backoffs);
                const frame = iface.poll().?.rx;
                try std.testing.expect(!frame.ack_sent);
                try std.testing.expectEqualSlices(u8, &test_unicast, frame.bytes);
            } else {
                try std.testing.expect(microzig.fx.on_radio_state_read == null);
                try std.testing.expectEqual(Phase.tx_cca, self.phase);
                try std.testing.expectEqual(@as(u8, 0), self.tx.backoffs);
                microzig.Fixture.dispatch_ready_rx();
                try std.testing.expectEqual(@as(usize, 1), microzig.fx.cca_starts);
            }
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "CCA applies mode and threshold with clear true and busy false" {
    for ([_]bool{ false, true }) |clear| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try self.configure(.{ .cca_mode = .carrier_and_energy, .cca_threshold = -75, .rx_on_when_idle = false });
        try iface.cca();
        try std.testing.expectEqual(.CarrierAndEdMode, radio.CCACTRL.read().CCAMODE);
        try std.testing.expectEqual(@as(u8, @intCast(-75 - phy.ed_offset_dbm - self.adjustment)), radio.CCACTRL.read().CCAEDTHRES);
        microzig.Fixture.dispatch_ready_rx();
        if (clear) {
            microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
            try std.testing.expectEqual(.RxIdle, radio.STATE.read().STATE);
        } else {
            microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
        }
        try std.testing.expect(service_test_radio());
        try std.testing.expectEqual(clear, try iface.poll().?.cca_done);
        try std.testing.expect(iface.poll() == null);
    }
}

fn inject_rssi_packet_address() void {
    std.debug.assert(microzig.fx.mask_depth != 0);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    radio.RSSISAMPLE.write(.{ .RSSISAMPLE = 67 });
}

test "diagnostic RSSI leaves packet sample ownership with ADDRESS" {
    for ([_]bool{ false, true }) |after_start| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try std.testing.expectError(error.InvalidState, iface.rssi());
        try iface.receive(25);
        microzig.fx.timer_step = 0;
        microzig.Fixture.advance(40);
        microzig.Fixture.dispatch_ready_rx();
        try std.testing.expectError(error.InvalidState, iface.rssi());
        microzig.Fixture.advance(65);
        test_frame(&self, &test_unicast);
        try std.testing.expectEqual(@as(i8, -50 - self.adjustment), try iface.rssi());
        if (after_start) microzig.fx.on_rssi_start = inject_rssi_packet_address else microzig.fx.on_rssi_clear = inject_rssi_packet_address;
        try std.testing.expectError(error.Busy, iface.rssi());
        microzig.Fixture.advance(480);
        microzig.Fixture.raise(&radio.EVENTS_END);

        try std.testing.expect(service_test_radio());
        try std.testing.expectEqual(@as(i8, -67 - self.adjustment), iface.poll().?.rx.rssi);
        try std.testing.expect(iface.poll() == null);
    }
}

test "confirmed enabled-idle clock stall crosses RTC wrap and seals stale vectors" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    const saved = iface.now_us();
    self.progress_rtc = 0xfffffe - 80;
    microzig.Fixture.set_rtc(0xfffffe);
    microzig.fx.timer_step = 0;
    microzig.fx.rtc_step = 1;
    microzig.Fixture.raise(&timer.EVENTS_COMPARE[temperature_cc]);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(Interface.State.disabled, iface.state());
    try std.testing.expectEqual(saved, iface.now_us());
    try std.testing.expectEqual(Interface.Fault{ .reason = .clock_stalled }, iface.poll().?.fault);
    const captures = microzig.fx.capture_count;
    // Deliberately call stale vectors after their NVIC lines are sealed.
    radio_interrupt();
    timer_interrupt();
    try iface.disable();
    try std.testing.expectEqual(captures, microzig.fx.capture_count);
    try std.testing.expect(iface.poll() == null);
    try self.deinit();
}

test "TEMP verification failure is reported even with saturated sticky count" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    self.fault = .{ .reason = .clock_stalled, .count = std.math.maxInt(u32) };
    microzig.fx.temp_retirement_stalls = true;
    try std.testing.expectError(error.HardwareFault, iface.disable());
    try std.testing.expectEqual(Interface.Fault{ .reason = .clock_stalled, .count = std.math.maxInt(u32) }, iface.poll().?.fault);
    try std.testing.expectEqual(Interface.State.disabled, iface.state());
    try std.testing.expectError(error.HardwareFault, self.deinit());
}

test "temperature boundaries correct RSSI, ED and LQI in the right direction" {
    const samples = [_]struct { q: i32, adjustment: i8 }{
        .{ .q = -120, .adjustment = 3 }, .{ .q = -119, .adjustment = 2 },
        .{ .q = -40, .adjustment = 2 },  .{ .q = -39, .adjustment = 1 },
        .{ .q = 40, .adjustment = 1 },   .{ .q = 41, .adjustment = 0 },
        .{ .q = 120, .adjustment = 0 },  .{ .q = 121, .adjustment = -1 },
        .{ .q = 200, .adjustment = -1 }, .{ .q = 201, .adjustment = -2 },
        .{ .q = 280, .adjustment = -2 }, .{ .q = 281, .adjustment = -3 },
    };
    for (samples) |sample| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        microzig.fx.timer_step = 0;
        temp.TEMP.write(.{ .TEMP = @bitCast(sample.q) });
        microzig.Fixture.advance(self.temp_deadline.?);
        try std.testing.expect(service_test_timer());
        try std.testing.expectEqual(sample.adjustment, self.adjustment);

        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, &test_unicast);
        self.packet[1 + test_unicast.len] = 45;
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_radio());
        microzig.Fixture.advance(microzig.fx.tick + 400);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(service_test_radio());
        const frame = iface.poll().?.rx;
        try std.testing.expectEqual(@as(i8, -50) - sample.adjustment, frame.rssi);
        try std.testing.expectEqual(@as(u8, @intCast(180 - @as(i16, sample.adjustment) * 4)), frame.lqi);

        try iface.energy_scan(25, 128);
        microzig.Fixture.dispatch_ready_rx();
        radio.EDSAMPLE.write(.{ .EDLVL = 30 });
        microzig.Fixture.advance(microzig.fx.tick + 128);
        microzig.Fixture.raise(&radio.EVENTS_EDEND);
        try std.testing.expect(service_test_radio());
        try std.testing.expectEqual(@as(i8, -62) - sample.adjustment, iface.poll().?.energy_scan_done);
        try std.testing.expect(iface.poll() == null);
    }
}

test "RX policy settlement retires the old request before a later renewal" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_rx_on_when_idle(true);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.fx.on_settings_publish = raise_test_end;
    try iface.set_rx_on_when_idle(false);
    try std.testing.expect(self.receive_intent.request() == null);
    try std.testing.expect(iface.poll().? == .rx);
    try std.testing.expectEqual(Phase.off, self.phase);
    try iface.receive(25);
    const renewed = self.receive_intent.request().?;
    try std.testing.expectEqual(renewed, self.receive_intent.request().?);
    try std.testing.expectEqual(renewed, self.arm_request.?);
}

test "response cutoff after the admission sample leaves that decision committed" {
    for ([_]enum { receive, tx, ed, cca }{ .receive, .tx, .ed, .cca }) |entry| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        self.receive_intent.channel = 11;
        self.poll_response = .{ .channel = 25, .end_deadline = 1000 };
        self.begin_disabled(.rx);
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        microzig.fx.timer_step = 0;
        microzig.Fixture.advance(999);
        microzig.fx.jump_after_capture = microzig.fx.capture_count + 4;
        microzig.fx.jump_tick = 1000;
        switch (entry) {
            .receive => {
                try iface.receive(25);
                try std.testing.expect(self.poll_response != null);
                try std.testing.expect(self.receive_intent.request() == null);
                _ = service_test_timer();
                try std.testing.expectEqual(@as(u8, 25), self.receive_intent.channel);
                try std.testing.expect(self.receive_intent.request() != null);
            },
            .tx => try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .csma_ca = false }),
            .ed => try iface.energy_scan(25, 128),
            .cca => try iface.cca(),
        }
        try std.testing.expect(self.poll_response == null and self.receive_intent.after_poll == null);
        try std.testing.expectEqual(@as(u8, 25), self.receive_intent.channel);
        try std.testing.expect(self.receive_intent.request() != null);
        if (entry == .cca) try std.testing.expectEqual(@as(u8, 25), self.measurement_channel);
    }
}

test "unexpected buffer-missing DISABLED outranks a due response or slot" {
    for ([_]enum { ordinary, response, backoff }{ .ordinary, .response, .backoff }) |context| {
        for ([_]bool{ false, true }) |timer_first| {
            if (timer_first and context == .ordinary) continue; // No CC1 deadline is armed.
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            const fill = event_capacity - @as(usize, if (context == .backoff) 2 else 0);
            for (0..fill) |_| self.enqueue(.{ .rx_error = .aborted });
            switch (context) {
                .ordinary => try iface.receive(25),
                .response => {
                    self.poll_response = .{ .channel = 25, .end_deadline = 1000 };
                    self.begin_disabled(.rx);
                    try iface.receive(25);
                },
                .backoff => try start_test_backoff(&self, iface, 1000),
            }
            try std.testing.expect(!self.rx_reserved);
            microzig.Fixture.advance(1000);
            microzig.Fixture.inject_unexpected_disabled();
            try std.testing.expect(if (timer_first) service_test_timer() else service_test_radio());
            try std.testing.expectEqual(Interface.State.disabled, iface.state());
            try std.testing.expectEqual(Interface.Fault{ .reason = .unexpected_disabled }, iface.poll().?.fault);
            for (0..fill) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
            try expect_overrun(iface);
            if (context == .backoff) try std.testing.expectEqual(Interface.TxStatus.aborted, iface.poll().?.tx_done.status);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

fn wake_after_isolation(ptr: ?*anyopaque) void {
    std.debug.assert(microzig.fx.mask_depth != 0);
    std.debug.assert(!microzig.fx.enabled[@backingInt(microzig.cpu.Interrupt.RADIO)]);
    std.debug.assert(!microzig.fx.enabled[@backingInt(microzig.cpu.Interrupt.TIMER3)]);
    std.debug.assert(!microzig.fx.pending[@backingInt(microzig.cpu.Interrupt.RADIO)]);
    std.debug.assert(!microzig.fx.pending[@backingInt(microzig.cpu.Interrupt.TIMER3)]);
    const count: *usize = @ptrCast(@alignCast(ptr.?));
    count.* += 1;
}

test "hook swap on a prologue fault wakes only the new hook after final isolation" {
    for ([_]bool{ false, true }) |install| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        var old_wakes: usize = 0;
        var new_wakes: usize = 0;
        iface.set_notify(.{ .context = &old_wakes, .call = wake_after_isolation });
        try iface.energy_scan(25, 128);
        microzig.Fixture.dispatch_ready_rx();
        const origin = microzig.fx.tick;
        microzig.Fixture.advance(origin + 128);
        iface.set_notify(if (install) .{ .context = &new_wakes, .call = wake_after_isolation } else null);
        try std.testing.expectEqual(@as(usize, 0), old_wakes);
        try std.testing.expectEqual(@as(usize, @intFromBool(install)), new_wakes);
        try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
        try std.testing.expectEqual(error.Aborted, iface.poll().?.energy_scan_failed);
        try std.testing.expect(iface.poll() == null);
    }
}

test "Deinit with pending results precedes a due measurement and retains ownership" {
    for ([_]enum { fifo, overrun, fault }{ .fifo, .overrun, .fault }) |backlog_kind| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        if (backlog_kind == .overrun) {
            // A buffer-missing arm reports overrun. Draining the FIFO
            // leaves only its marker.
            for (0..event_capacity) |_| self.enqueue(.{ .rx_error = .aborted });
            try iface.receive(25);
            for (0..event_capacity) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
            try std.testing.expect(self.queued == 0 and self.overrun != 0);
        }
        try iface.energy_scan(25, 128);
        microzig.Fixture.dispatch_ready_rx();
        microzig.Fixture.advance(microzig.fx.tick + 128);
        switch (backlog_kind) {
            .fifo => self.enqueue(.{ .rx_error = .aborted }),
            .overrun => {},
            .fault => self.record_fault(.missing_capture),
        }
        const captures = microzig.fx.capture_count;
        try std.testing.expectError(error.Busy, self.deinit());
        try std.testing.expectEqual(captures, microzig.fx.capture_count);
        try std.testing.expect(owner == &self and self.enabled and self.operation == .ed);
        const fault = iface.poll().?.fault;
        try std.testing.expectEqual(if (backlog_kind == .fault) Interface.FaultReason.missing_capture else .radio_timeout, fault.reason);
        if (backlog_kind == .fifo) try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
        if (backlog_kind == .overrun) try std.testing.expectEqual(Interface.RxError.overrun, iface.poll().?.rx_error);
        try std.testing.expectEqual(error.Aborted, iface.poll().?.energy_scan_failed);
        try self.deinit();
        try std.testing.expect(owner == null);
    }
}

test "settings typed and void changes publish nothing when prologue faults" {
    for ([_]bool{ false, true }) |typed| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.energy_scan(25, 128);
        microzig.Fixture.dispatch_ready_rx();
        microzig.Fixture.advance(microzig.fx.tick + 128);
        if (typed) {
            try std.testing.expectError(error.Aborted, iface.set_rx_on_when_idle(true));
        } else {
            iface.set_pan_id(0x5678);
        }
        try std.testing.expectEqual(@as(u16, 0x1234), self.rx_settings.current().config.pan_id);
        try std.testing.expect(!self.rx_settings.current().config.rx_on_when_idle);
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
        try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
        try std.testing.expectEqual(error.Aborted, iface.poll().?.energy_scan_failed);
    }
}

test "auto ACK keeps a live window cutoff and abandons the saved frame on Sleep" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    self.receive_intent.channel = 11;
    self.poll_response = .{ .channel = 25, .end_deadline = 1000 };
    self.begin_disabled(.rx);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &test_ack_request);
    microzig.fx.timer_step = 0;
    microzig.Fixture.advance(600);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.advance(950);
    microzig.Fixture.raise(&radio.EVENTS_END);

    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(Phase.auto_ack, self.phase);
    try std.testing.expectEqual(@as(?u32, 1000), self.deadline);
    try iface.receive(25);
    microzig.Fixture.advance(1000);
    try std.testing.expect(service_test_timer());
    try std.testing.expect(self.poll_response == null and self.receive_intent.request() != null);
    try std.testing.expectEqual(Phase.auto_ack, self.phase);
    try iface.sleep();
    const abandoned = iface.poll().?.rx;
    try std.testing.expect(!abandoned.ack_sent and !abandoned.acked_with_frame_pending);
    try std.testing.expect(abandoned.timestamp_us != null);
    try std.testing.expect(iface.poll() == null);
    try std.testing.expectEqual(Interface.State.sleep, iface.state());
}

test "failed Enable cleanup quarantines a live RADIO and preserves the first reason" {
    microzig.Fixture.reset();
    var self: Radio = undefined;
    defer owner = null;
    try self.init(.{});
    const iface = self.ieee802154_radio();
    microzig.fx.timer_step = 0;
    microzig.fx.power_down_stalls = true;
    try std.testing.expectError(error.HardwareFault, iface.enable());
    try std.testing.expectEqual(Interface.FaultPending{
        .pending = true,
        .reason = .clock_stalled,
        .count = 2,
    }, iface.fault_pending());
    try std.testing.expectEqual(@as(usize, 0), self.queued_event_count());
    try std.testing.expectEqual(Interface.State.disabled, iface.state());
    try std.testing.expectError(error.Busy, self.deinit());
    try std.testing.expectEqual(@as(u32, 2), iface.poll().?.fault.count);
    try std.testing.expectError(error.HardwareFault, self.deinit());
    try std.testing.expectError(error.HardwareFault, iface.enable());
    try std.testing.expect(owner == &self);
}

fn match_old_deadline_before_replacement() void {
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    std.debug.assert(timer3.compare_pending(deadline_cc));
}

test "housekeeping discards the old match during CC1 replacement" {
    if (coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    microzig.fx.timer_step = 0;
    timer.CC[deadline_cc].write_raw(microzig.fx.tick +% 1);
    microzig.fx.before_deadline_compare_write = match_old_deadline_before_replacement;

    try iface.receive(25);
    try std.testing.expect(microzig.fx.before_deadline_compare_write == null);
    try std.testing.expect(self.housekeeping);
    try std.testing.expect(!timer3.compare_pending(deadline_cc));
    const arms = microzig.fx.rxen_writes;
    try std.testing.expect(iface.poll() == null);
    try std.testing.expect(self.housekeeping);
    try std.testing.expectEqual(arms, microzig.fx.rxen_writes);
}

test "housekeeping re-primes quiet RX across rollover and skips an owned frame" {
    for ([_]bool{ false, true }) |owned| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        microzig.fx.timer_step = 0;
        // Set the local epoch and prime near hardware wrap to exercise the
        // half-range CC1 latch without requiring billions of fake ticks.
        self.public_tick = 0xc000_0000;
        microzig.Fixture.advance(self.public_tick);
        try iface.receive(25);
        const request = self.receive_intent.request();
        const compare = timer.CC[deadline_cc].read().CC;
        try std.testing.expectEqual(@as(u32, 0x4000_0000), compare);
        microzig.Fixture.dispatch_ready_rx();
        if (owned) {
            microzig.Fixture.advance(compare -% 10);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
        }
        microzig.Fixture.advance(compare);
        try std.testing.expect(service_test_timer());
        try std.testing.expectEqual(request, self.receive_intent.request());
        if (owned) {
            try std.testing.expect(!self.housekeeping and self.address_established);
            try std.testing.expectEqual(@as(u32, 0xc000_0000), self.capture_prime);
        } else {
            try std.testing.expect(self.housekeeping);
            try std.testing.expectEqual(compare, self.capture_prime);
            try std.testing.expect(!self.rx_settled);
        }
        try std.testing.expect(iface.poll() == null);
    }
}

test "valid TX PHYEND completes without a saved CCA clear result" {
    for ([_]bool{ false, true }) |cca_enabled| {
        for ([_]bool{ false, true }) |request_ack| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            try iface.transmit(&.{
                .bytes = if (request_ack) &test_ack_request else &test_unicast,
                .channel = 25,
                .csma_ca = cca_enabled,
                .max_csma_backoffs = 0,
            });
            if (cca_enabled) {
                microzig.Fixture.dispatch_ready_rx();
                microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
                radio.EVENTS_CCAIDLE.write_raw(0);
            }
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            try std.testing.expect(service_test_radio());
            try std.testing.expect(self.tx_attempt.launched);
            microzig.fx.timer_step = 0;
            microzig.Fixture.advance(1000);
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expectEqual(@as(u32, 0), microzig.fx.disable_completions);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);

            try std.testing.expect(service_test_radio());
            try std.testing.expect(iface.poll().?.tx_started.timestamp_us != null);
            if (request_ack) {
                try std.testing.expectEqual(Phase.ack_rx, self.phase);
                try std.testing.expectEqual(@as(?u32, 1000 + ack_wait_us + phy.rx_end_delay_us), self.deadline);
            } else {
                try std.testing.expectEqual(Interface.TxStatus.sent, iface.poll().?.tx_done.status);
            }
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "progress-only wake survives mode stop and the final lifecycle clear" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    var wakes: usize = 0;
    iface.set_notify(.{ .context = &wakes, .call = wake_after_isolation });
    self.request_event_notification();
    try iface.sleep();
    try std.testing.expect(microzig.fx.pending[@backingInt(microzig.cpu.Interrupt.RADIO)]);
    try std.testing.expectEqual(@as(usize, 0), wakes);
    try iface.disable();
    try std.testing.expectEqual(@as(usize, 1), wakes);
    try std.testing.expect(iface.poll() == null);
    try self.deinit();
}

test "occupied Init leaves a due ED untouched and verified Init retires both producers" {
    microzig.Fixture.reset();
    var self: Radio = undefined;
    defer owner = null;
    try self.init(.{});
    try std.testing.expectEqual(@as(usize, 1), microzig.fx.rng_stops);
    try std.testing.expectEqual(@as(usize, 1), microzig.fx.temp_stops);
    const initial_captures = microzig.fx.capture_count;
    try self.deinit();
    try std.testing.expectEqual(initial_captures, microzig.fx.capture_count);

    const iface = try init_test_radio(&self);
    try iface.energy_scan(25, 128);
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.advance(microzig.fx.tick + 128);
    const captures = microzig.fx.capture_count;
    var other: Radio = undefined;
    try std.testing.expectError(error.Busy, other.init(.{ .channel = 0 }));
    try std.testing.expectEqual(captures, microzig.fx.capture_count);
    try std.testing.expect(owner == &self and self.enabled and self.operation == .ed);
    try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
    try std.testing.expectEqual(error.Aborted, iface.poll().?.energy_scan_failed);
}

test "unverified RNG or TEMP Init cleanup leaves routing installed and isolated" {
    for ([_]bool{ false, true }) |rng_fault| {
        microzig.Fixture.reset();
        var self: Radio = undefined;
        defer owner = null;
        microzig.fx.rng_retirement_stalls = rng_fault;
        microzig.fx.temp_retirement_stalls = !rng_fault;
        try std.testing.expectError(error.HardwareFault, self.init(.{}));
        const iface = self.ieee802154_radio();
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
        try std.testing.expectEqual(@as(usize, 0), self.queued_event_count());
        try std.testing.expect(owner == &self and self.quarantined);
        try std.testing.expectEqual(if (rng_fault) Interface.FaultReason.rng_retirement else .temp_retirement, iface.poll().?.fault.reason);
        try std.testing.expectError(error.HardwareFault, self.deinit());
    }
}

test "direct Deinit waits for delayed ADDRESS capture on the departing RX arm" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    microzig.fx.ack_capture_stalls = true;
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.fx.delayed_capture = .{
        .cc = end_cc,
        .route = @backingInt(end_capture),
        .tick = microzig.fx.tick,
    };
    try std.testing.expectError(error.Busy, self.deinit());
    try std.testing.expect(microzig.fx.delayed_capture == null);
    try std.testing.expect(!end_capture.enabled());
    try std.testing.expect(!iface.fault_pending().pending);
    try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try self.deinit();
}

test "mode and lifecycle stops abort every admitted measurement with one terminal" {
    for ([_]bool{ false, true }) |disable| {
        for ([_]enum { ed, cca, tx_cca }{ .ed, .cca, .tx_cca }) |measurement| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            switch (measurement) {
                .ed => try iface.energy_scan(25, 128),
                .cca => try iface.cca(),
                .tx_cca => try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .max_csma_backoffs = 0 }),
            }
            microzig.Fixture.dispatch_ready_rx();
            try std.testing.expect(service_test_radio());
            // Pending hardware would complete normally if a prologue ran.
            if (measurement == .ed) {
                microzig.Fixture.raise(&radio.EVENTS_EDEND);
            } else {
                microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
            }
            if (disable) try iface.disable() else try iface.sleep();
            const terminal = iface.poll().?;
            switch (measurement) {
                .ed => try std.testing.expectEqual(error.Aborted, terminal.energy_scan_failed),
                .cca => try std.testing.expectError(error.Aborted, terminal.cca_done),
                .tx_cca => try std.testing.expectEqual(Interface.TxStatus.aborted, terminal.tx_done.status),
            }
            _ = service_test_radio();
            _ = service_test_timer();
            try std.testing.expect(iface.poll() == null);
            try std.testing.expectEqual(if (disable) Interface.State.disabled else .sleep, iface.state());
        }
    }
}

test "repeated Enable reports its own prologue fault without restarting" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    const temp_starts = microzig.fx.temp_starts;
    const cc5 = timer.CC[temperature_cc].raw;
    const before = iface.now_us();
    try iface.enable();
    try std.testing.expectEqual(temp_starts, microzig.fx.temp_starts);
    try std.testing.expectEqual(cc5, timer.CC[temperature_cc].raw);
    try iface.cca();
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.advance(microzig.fx.tick + ed_sample_us);
    try std.testing.expectError(error.HardwareFault, iface.enable());
    try std.testing.expectEqual(temp_starts, microzig.fx.temp_starts);
    try std.testing.expectEqual(Interface.State.disabled, iface.state());
    try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
    try std.testing.expectError(error.Aborted, iface.poll().?.cca_done);
    try iface.enable();
    try std.testing.expectEqual(temp_starts + 1, microzig.fx.temp_starts);
    try std.testing.expect(iface.now_us() >= before);
    try std.testing.expect(iface.poll() == null);
}

fn start_test_sender_ack(iface: Interface, frame: []const u8, cutoff_during_setup: bool) !void {
    try iface.transmit(&.{
        .bytes = frame,
        .channel = 25,
        .csma_ca = false,
        .max_frame_retries = 0,
    });
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(service_test_radio());
    try std.testing.expect(!service_test_radio());
    microzig.fx.timer_step = 0;
    microzig.Fixture.advance(1000);
    if (cutoff_during_setup) microzig.fx.expire_on_compare_arm = 1000 + ack_wait_us + phy.rx_end_delay_us;
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
    try std.testing.expect(iface.poll().? == .tx_started);
}

const test_data_request = [_]u8{ 0x63, 0x88, 1, 0x34, 0x12, 3, 0, 1, 0, 0x04 };

test "sender ACK and new response launch recheck deadline after setup begins" {
    for ([_]bool{ false, true }) |sender| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        const writes = EnableWrites.snapshot();
        try start_test_sender_ack(iface, &test_data_request, sender);
        if (sender) {
            try std.testing.expectEqual(@as(usize, 0), microzig.fx.rx_enables);
            try std.testing.expectEqual(Interface.TxStatus.no_ack, iface.poll().?.tx_done.status);
        } else {
            try std.testing.expectEqual(Phase.ack_rx, self.phase);
            try std.testing.expect(self.tx.possible_data_request);
            microzig.Fixture.dispatch_ready_rx();
            test_frame(&self, &.{ 0x12, 0, 1 });
            microzig.Fixture.advance(1400);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
            microzig.Fixture.advance(1600);
            microzig.fx.expire_on_compare_arm = 1600 + data_poll_wait_us;
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(Phase.rx, self.rx_replacement.?);
            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(Interface.TxStatus.acked, iface.poll().?.tx_done.status);
            try std.testing.expectEqual(@as(usize, 1), microzig.fx.rx_enables);
        }
        try writes.expect_delta(@intFromBool(!sender), 1);
        try std.testing.expect(microzig.fx.expire_on_compare_arm == null);
        try std.testing.expect(self.poll_response == null);
        try std.testing.expectEqual(Interface.State.sleep, iface.state());
        try std.testing.expect(!service_test_radio());
        try std.testing.expect(iface.poll() == null);
    }
}

test "verified sender ACK survives failure retiring its arm" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try start_test_sender_ack(iface, &test_data_request, false);
    try std.testing.expectEqual(Phase.ack_rx, self.phase);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &.{ 0x12, 0, 1 });
    microzig.Fixture.advance(1400);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    microzig.Fixture.advance(1600);
    const writes = EnableWrites.snapshot();
    microzig.fx.ppi_disable_stuck = @backingInt(tx_sfd_capture);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(service_test_radio());
    try writes.expect_delta(0, 0);
    try std.testing.expect(self.poll_response == null);
    try std.testing.expect(self.rx_replacement == null);
    try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
    const terminal = iface.poll().?.tx_done;
    try std.testing.expectEqual(Interface.TxStatus.acked, terminal.status);
    try std.testing.expect(terminal.timestamp_us == null);
    const ack = terminal.ack.?;
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0, 1 }, ack.bytes);
    try std.testing.expect(ack.timestamp_us == null);
    try std.testing.expect(iface.poll() == null);
}

test "TX start remains staged when expired sender ACK setup fails retirement" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .csma_ca = false, .max_frame_retries = 0 });
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(service_test_radio());
    microzig.fx.timer_step = 0;
    microzig.Fixture.advance(1000);
    microzig.fx.jump_tick = 1000 + ack_wait_us + phy.rx_end_delay_us;
    microzig.fx.on_packetptr_install = fail_replacement_at_cutoff;
    const writes = EnableWrites.snapshot();
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
    try std.testing.expect(microzig.fx.on_packetptr_install == null);
    try writes.expect_delta(0, 0);
    try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
    try std.testing.expect(iface.poll().?.tx_started.timestamp_us == null);
    const terminal = iface.poll().?.tx_done;
    try std.testing.expect(terminal.status == .aborted and terminal.timestamp_us == null);
    try std.testing.expect(iface.poll() == null);
}

test "response continuation omits stale RXEN after a frame or immediate ACK" {
    for ([_]bool{ false, true }) |with_ack| {
        for ([_]bool{ false, true }) |renew| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
            self.begin_disabled(.rx);
            if (renew) try iface.receive(25);
            microzig.Fixture.dispatch_ready_rx();
            microzig.fx.timer_step = 0;
            test_frame(&self, if (with_ack) &test_ack_request else &test_unicast);
            microzig.Fixture.advance(500);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
            const writes = EnableWrites.snapshot();
            microzig.Fixture.advance(1000);
            if (!with_ack) microzig.fx.expire_on_compare_arm = 2000;
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(service_test_radio());
            if (with_ack) {
                try std.testing.expectEqual(Phase.auto_ack, self.phase);
                try start_test_ack_on_air(1000);
                microzig.fx.expire_on_compare_arm = 2000;
                microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                try std.testing.expect(service_test_radio());
            }
            try std.testing.expectEqual(Phase.rx, self.rx_replacement.?);
            try writes.expect_delta(0, @intFromBool(with_ack));
            try std.testing.expect(service_test_radio());
            try writes.expect_delta(@intFromBool(renew), @intFromBool(with_ack));
            try std.testing.expectEqual(@as(usize, if (renew) 2 else 1), microzig.fx.rx_enables);
            try std.testing.expectEqual(renew, self.arm_request != null);
            try std.testing.expect(microzig.fx.expire_on_compare_arm == null);
            try std.testing.expect(self.poll_response == null);
            try std.testing.expectEqual(with_ack, iface.poll().?.rx.ack_sent);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "verified response ACK survives failure retiring the old or replacement arm" {
    for ([_]bool{ false, true }) |fail_replacement| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.add_src_match(.{ .short = 1 });
        try iface.set_src_match_enabled(true);
        self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
        self.begin_disabled(.rx);
        microzig.Fixture.dispatch_ready_rx();
        microzig.fx.timer_step = 0;
        test_frame(&self, &test_data_request);
        microzig.Fixture.advance(500);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_radio());
        microzig.Fixture.advance(1000);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(service_test_radio());
        try std.testing.expectEqual(Phase.auto_ack, self.phase);
        try std.testing.expectEqual(@as(u8, 0x12), self.packet[1]);
        try start_test_ack_on_air(1000);

        const writes = EnableWrites.snapshot();
        if (!fail_replacement) microzig.fx.ppi_disable_stuck = @backingInt(ack_launch);
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        try std.testing.expect(service_test_radio());
        var expected_timestamp: ?u64 = null;
        if (fail_replacement) {
            try writes.expect_delta(0, 0);
            try std.testing.expectEqual(Phase.rx, self.rx_replacement.?);
            try std.testing.expectEqual(@as(usize, 1), self.queued);
            const saved = self.rx_frames[self.read_index].metadata;
            try std.testing.expect(saved.ack_sent and saved.acked_with_frame_pending);
            try std.testing.expect(saved.timestamp_us != null);
            expected_timestamp = saved.timestamp_us;
            microzig.fx.jump_tick = 2000;
            microzig.fx.on_packetptr_install = fail_replacement_at_cutoff;
            try std.testing.expect(service_test_radio());
            try std.testing.expect(microzig.fx.on_packetptr_install == null);
        }
        try writes.expect_delta(0, 0);
        try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
        const frame = iface.poll().?.rx;
        try std.testing.expectEqualSlices(u8, &test_data_request, frame.bytes);
        try std.testing.expect(frame.ack_sent and frame.acked_with_frame_pending);
        try std.testing.expectEqual(expected_timestamp, frame.timestamp_us);
        try std.testing.expect(iface.poll() == null);
    }
}

fn inject_close_address() void {
    std.debug.assert(microzig.fx.mask_depth != 0);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
}

const EnableWrites = struct {
    rx: usize,
    tx: usize,

    fn snapshot() EnableWrites {
        return .{ .rx = microzig.fx.rxen_writes, .tx = microzig.fx.txen_writes };
    }

    fn expect_delta(self: EnableWrites, rx: usize, tx: usize) !void {
        try std.testing.expectEqual(EnableWrites{ .rx = self.rx + rx, .tx = self.tx + tx }, snapshot());
    }
};

fn submit_test_operation(iface: Interface, operation: Operation) !void {
    switch (operation) {
        .tx => try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .csma_ca = false }),
        .ed => try iface.energy_scan(25, 128),
        .cca => try iface.cca(),
        .idle => unreachable,
    }
}

test "operation preflight refuses an existing RX owner and retains one found at commitment" {
    for ([_]Operation{ .tx, .ed, .cca }) |operation| {
        for ([_]bool{ false, true }) |before_preflight| {
            var request = test_ack_request;
            request[2] = if (before_preflight) 0xd3 else 0x7a;
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            try iface.receive(25);
            microzig.Fixture.dispatch_ready_rx();
            test_frame(&self, &request);
            if (before_preflight) {
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                try std.testing.expectError(error.Busy, submit_test_operation(iface, operation));
                try std.testing.expect(self.reservation.remaining == null);
            } else {
                microzig.fx.on_address_read = inject_close_address;
                try submit_test_operation(iface, operation);
                try std.testing.expect(self.close.?.owned and self.stopping_rx != null);
                try std.testing.expectEqual(operation, self.operation);
                const state: Interface.State = switch (operation) {
                    .tx => .transmit,
                    .ed => .energy_scan,
                    .cca => .receive,
                    .idle => unreachable,
                };
                try std.testing.expectEqual(state, iface.state());
                try std.testing.expectError(error.Busy, iface.receive(25));
                try std.testing.expectError(error.Busy, iface.receive(11));
            }
            microzig.fx.timer_step = 0;
            const end = microzig.fx.tick;
            microzig.fx.defer_shortcut_disabled = !before_preflight;
            microzig.Fixture.raise(&radio.EVENTS_END);
            if (!before_preflight) microzig.fx.on_radio_state_read = complete_masked_rx;
            try std.testing.expect(service_test_radio());
            try std.testing.expect(microzig.fx.on_radio_state_read == null);
            microzig.fx.defer_shortcut_disabled = false;
            try std.testing.expectEqual(Phase.auto_ack, self.phase);
            try std.testing.expectEqual(request[2], self.packet[3]);
            try start_test_ack_on_air(end);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
            try std.testing.expect(service_test_radio());
            const rx = iface.poll().?.rx;
            try std.testing.expect(rx.ack_sent);
            try std.testing.expectEqualSlices(u8, &request, rx.bytes);
            if (!before_preflight) {
                try std.testing.expectEqual(operation, self.operation);
                try iface.disable();
                const terminal = iface.poll().?;
                switch (operation) {
                    .tx => try std.testing.expectEqual(Interface.TxStatus.aborted, terminal.tx_done.status),
                    .ed => try std.testing.expectEqual(error.Aborted, terminal.energy_scan_failed),
                    .cca => try std.testing.expectError(error.Aborted, terminal.cca_done),
                    .idle => unreachable,
                }
            }
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "policy-close failure follows publication and excludes a late ADDRESS" {
    for ([_]bool{ false, true }) |configure| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.set_rx_on_when_idle(true);
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        const writes = EnableWrites.snapshot();
        microzig.fx.disable_stalls = true;
        microzig.fx.on_disable = inject_close_address;
        if (configure) {
            try self.configure(.{ .rx_on_when_idle = false, .pan_id = 0x5678 });
        } else {
            try iface.set_rx_on_when_idle(false);
        }
        try std.testing.expect(!self.rx_settings.current().config.rx_on_when_idle);
        try std.testing.expectEqual(@as(u16, if (configure) 0x5678 else 0x1234), self.rx_settings.current().config.pan_id);
        try std.testing.expect(!iface.fault_pending().pending);
        try std.testing.expect(service_test_radio());
        try writes.expect_delta(0, 0);
        try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
        try std.testing.expect(iface.poll() == null);
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
    }
}

fn raise_test_end() void {
    microzig.Fixture.raise(&radio.EVENTS_END);
}

fn hide_end_at_cutover() void {
    microzig.Fixture.hold_latch(&radio.EVENTS_END);
    microzig.Fixture.hold_latch(&radio.EVENTS_DISABLED);
    raise_test_end();
    std.debug.assert(radio.EVENTS_END.raw == 0 and radio.EVENTS_DISABLED.raw == 0);
}

fn end_before_settings_tick() void {
    hide_end_at_cutover();
    microzig.Fixture.advance(microzig.fx.tick +% 1);
}

fn end_after_settings_tick() void {
    microzig.Fixture.advance(microzig.fx.tick +% 1);
    hide_end_at_cutover();
}

fn arm_hidden_settings_end(before: bool, lost: bool) void {
    microzig.fx.lose_disabled_event = lost;
    if (before) {
        microzig.fx.on_settings_publish = end_before_settings_tick;
    } else {
        microzig.fx.on_settings_tick = end_after_settings_tick;
    }
}

fn check_hidden_settings_end(before: bool, cutover: u32) !u32 {
    try std.testing.expect(microzig.fx.on_settings_publish == null and microzig.fx.on_settings_tick == null);
    try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_END.raw);
    try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_DISABLED.raw);
    const end = if (before) cutover -% 1 else cutover +% 1;
    try std.testing.expectEqual(end, timer.CC[tx_sfd_cc].raw);
    try std.testing.expectEqual(@as(?u32, end), microzig.fx.disable_completed_at);
    return end;
}

fn dispatch_hidden_settings_end(lost: bool) !void {
    try std.testing.expect(microzig.Fixture.reveal_latch(&radio.EVENTS_END));
    try std.testing.expectEqual(!lost, microzig.Fixture.reveal_latch(&radio.EVENTS_DISABLED));
    try std.testing.expect(service_test_radio());
}

test "successive setters preserve generation A while END and CC3 are hidden" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &test_ack_request);
    microzig.fx.timer_step = 0;
    microzig.Fixture.advance(500);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    const end = microzig.fx.tick;
    microzig.fx.hold_end_capture = true;
    hide_end_at_cutover();
    try std.testing.expectEqual(@as(?u32, end), microzig.fx.disable_completed_at);
    const sentinel = self.capture_prime -% 1;
    var config = self.rx_settings.current().config;
    config.tx_power = -4;
    microzig.Fixture.advance(end + 1);
    try self.configure(config);
    try std.testing.expectEqual(sentinel, timer.CC[tx_sfd_cc].raw);
    microzig.Fixture.advance(end + 2);
    try iface.set_rx_on_when_idle(true);
    try std.testing.expectEqual(sentinel, timer.CC[tx_sfd_cc].raw);
    try std.testing.expectEqual(@as(usize, 3), self.rx_settings.count);
    try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_END.raw);
    try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_DISABLED.raw);

    microzig.Fixture.reveal_end_capture();
    try dispatch_hidden_settings_end(false);
    try std.testing.expectEqual(Phase.auto_ack, self.phase);
    try std.testing.expectEqual(@as(u32, 0), radio.TXPOWER.raw);
    try std.testing.expect(self.receive_intent.request() == null);
    try start_test_ack_on_air(end);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
    try std.testing.expect(iface.poll().?.rx.ack_sent);
    try std.testing.expect(iface.poll() == null);
}

fn fill_settings_ring(self: *Radio, first_offset: u32) !Config {
    microzig.fx.timer_step = 0;
    const offset = if (coex_enabled) @max(first_offset, microzig.fx.tick -% self.capture_prime) else first_offset;
    var config = self.rx_settings.current().config;
    for (1..RxSettingsVersions.capacity) |i| {
        microzig.Fixture.advance(self.capture_prime +% offset +% @as(u32, @intCast(i - 1)));
        config.pan_id += 1;
        try self.configure(config);
    }
    try std.testing.expectEqual(RxSettingsVersions.capacity, self.rx_settings.count);
    return config;
}

test "full settings burst ignores wall age and services CC5 while waiting" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    var config = try fill_settings_ring(&self, 1);
    const oldest = self.rx_settings.oldest;
    const prior = config.pan_id;
    microzig.Fixture.advance(self.capture_prime +% settings_history_us +% 20);
    try std.testing.expect(!self.can_retire_settings_entry());
    try std.testing.expectEqual(oldest, self.rx_settings.oldest);

    self.temp_deadline = microzig.fx.tick + 20;
    self.program_compare(temperature_cc, self.temp_deadline.?);
    temp.TEMP.write(.{ .TEMP = 201 });
    const starts = microzig.fx.temp_starts;
    const wait_start = microzig.fx.tick;
    microzig.fx.timer_step = 1;
    config.pan_id += 1;
    try std.testing.expectError(error.Aborted, self.configure(config));
    try std.testing.expect(microzig.fx.tick -% wait_start >= settings_history_us);
    try std.testing.expectEqual(starts + 1, microzig.fx.temp_starts);
    try std.testing.expectEqual(@as(i8, -2), self.adjustment);
    try std.testing.expectEqual(prior, self.rx_settings.current().config.pan_id);
    try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
    try std.testing.expect(iface.poll() == null);
}

test "an aged committed settings span still protects a departing sentinel" {
    for ([_]bool{ false, true }) |departing| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        var config = try fill_settings_ring(&self, settings_history_us);
        if (departing) {
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.fx.hold_end_capture = true;
            microzig.fx.lose_disabled_event = true;
            hide_end_at_cutover();
        }
        try std.testing.expectEqual(!departing, self.can_retire_settings_entry());
        microzig.fx.timer_step = 1;
        const prior = config.pan_id;
        config.pan_id += 1;
        const result = self.configure(config);
        if (departing) {
            try std.testing.expectError(error.Aborted, result);
            try std.testing.expectEqual(prior, self.rx_settings.current().config.pan_id);
            try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
            try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
        } else {
            try result;
            try std.testing.expectEqual(config.pan_id, self.rx_settings.current().config.pan_id);
            try std.testing.expectEqual(RxSettingsVersions.capacity, self.rx_settings.count);
            try std.testing.expectEqual(self.capture_prime +% settings_history_us, self.rx_settings.entries[self.rx_settings.oldest].tick);
        }
        try std.testing.expect(iface.poll() == null);
    }
}

fn cross_settings_budget_during_rx() void {
    microzig.Fixture.advance(microzig.fx.tick +% settings_history_us +% 1);
}

test "full ring rechecks its budget when NORMAL retires the RX arm" {
    for ([_]bool{ false, true }) |idle| {
        for ([_]bool{ false, true }) |expired| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            if (idle) try iface.set_rx_on_when_idle(true) else try iface.receive(25);
            microzig.Fixture.dispatch_ready_rx();
            var config = try fill_settings_ring(&self, 1);
            const prior = config.pan_id;
            var frame = test_unicast;
            frame[3] = @truncate(prior);
            frame[4] = @truncate(prior >> 8);
            test_frame(&self, &frame);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(microzig.fx.tick + 1);
            microzig.fx.on_settings_tick = raise_test_end;
            if (expired) microzig.fx.on_rx_crc_read = cross_settings_budget_during_rx;
            config.pan_id += 1;
            const result = self.configure(config);
            try std.testing.expect(microzig.fx.on_settings_tick == null and microzig.fx.on_rx_crc_read == null);
            if (expired) {
                try std.testing.expectError(error.Aborted, result);
                try std.testing.expectEqual(prior, self.rx_settings.current().config.pan_id);
                try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
            } else {
                try result;
                try std.testing.expectEqual(config.pan_id, self.rx_settings.current().config.pan_id);
                try std.testing.expectEqual(Phase.rx, self.rx_replacement.?);
                try std.testing.expect(service_test_radio());
                try std.testing.expectEqual(if (idle) Phase.rx else .off, self.phase);
            }
            try std.testing.expectEqualSlices(u8, &frame, iface.poll().?.rx.bytes);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "sender ACK uses captured settings and enters drain at the natural cutoff" {
    for ([_]enum { receive, timely_drain, late_drain }{ .receive, .timely_drain, .late_drain }) |mode| {
        for ([_]bool{ false, true }) |configure| {
            for ([_]bool{ false, true }) |before| {
                for ([_]bool{ false, true }) |lost| {
                    var self: Radio = undefined;
                    defer owner = null;
                    const iface = try init_test_radio(&self);
                    const old_idle = mode == .timely_drain and !before;
                    if (old_idle) try iface.set_rx_on_when_idle(true);
                    try start_test_sender_ack(iface, &.{ 0x63, 0x88, 1, 0x34, 0x12, 3, 0, 1, 0, 0x04 }, false);
                    microzig.Fixture.dispatch_ready_rx();
                    const bytes = [_]u8{ 0x12, 0, 1 };
                    test_frame(&self, &bytes);
                    const cutoff = self.sender_ack_cutoff();
                    microzig.Fixture.advance(cutoff -% 200);
                    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                    try std.testing.expect(service_test_radio());
                    const writes = EnableWrites.snapshot();
                    if (mode != .receive) {
                        if (mode == .timely_drain) {
                            microzig.Fixture.advance(cutoff -% 1);
                            microzig.fx.lose_disabled_event = lost;
                            hide_end_at_cutover();
                            // Delay only CPU observations of departure through
                            // cutoff and the setter. The hardware has already
                            // captured END and run its shortcut.
                            microzig.fx.hide_rx_departure_state = true;
                        }
                        microzig.Fixture.advance(cutoff);
                        try std.testing.expect(service_test_timer());
                        try std.testing.expectEqual(Phase.ack_drain, self.phase);
                    }
                    microzig.fx.timer_step = 0;
                    const cutover = microzig.fx.tick + @as(u32, @intFromBool(before));
                    if (mode != .timely_drain) arm_hidden_settings_end(before, lost);
                    if (configure) {
                        var config = self.rx_settings.current().config;
                        config.rx_on_when_idle = !old_idle;
                        try self.configure(config);
                    } else {
                        try iface.set_rx_on_when_idle(!old_idle);
                    }
                    const end = if (mode == .timely_drain) cutoff -% 1 else try check_hidden_settings_end(before, cutover);
                    if (mode == .timely_drain) {
                        try std.testing.expectEqual(Phase.ack_drain, self.phase);
                        try std.testing.expectEqual(cutoff, self.rx_settings.entries[self.rx_settings.index(self.rx_settings.count - 1)].tick);
                        try std.testing.expectEqual(end, timer.CC[tx_sfd_cc].raw);
                        try std.testing.expectEqual(@as(?u32, end), microzig.fx.disable_completed_at);
                        try std.testing.expect(radio.EVENTS_END.raw == 0 and radio.EVENTS_DISABLED.raw == 0);
                        microzig.fx.hide_rx_departure_state = false;
                    }
                    try std.testing.expect(!iface.fault_pending().pending);
                    const end_idle = if (mode == .timely_drain or before) old_idle else !old_idle;
                    try dispatch_hidden_settings_end(lost);
                    if (lost) try writes.expect_delta(0, 0);
                    if (lost) try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
                    const done = iface.poll().?.tx_done;
                    const acked = !lost and mode != .late_drain;
                    try std.testing.expectEqual(if (acked) Interface.TxStatus.acked else .no_ack, done.status);
                    try std.testing.expectEqual(acked, done.ack != null);
                    if (acked) try std.testing.expectEqualSlices(u8, &bytes, done.ack.?.bytes);
                    try std.testing.expectEqual(acked and !end_idle, self.poll_response != null);
                    if (self.poll_response) |response| try std.testing.expectEqual(end +% data_poll_wait_us, response.end_deadline);
                    try std.testing.expect(iface.poll() == null);
                }
            }
        }
    }
}

test "data RX uses captured END for whole-generation filter ACK and idle policy" {
    for ([_]enum { ordinary, backoff, response }{ .ordinary, .backoff, .response }) |origin| {
        for ([_]enum { power, filter, idle }{ .power, .filter, .idle }) |edit| {
            for ([_]bool{ false, true }) |before| {
                for ([_]bool{ false, true }) |lost| {
                    var self: Radio = undefined;
                    defer owner = null;
                    const iface = try init_test_radio(&self);
                    switch (origin) {
                        .ordinary => {
                            try iface.receive(25);
                            microzig.Fixture.dispatch_ready_rx();
                        },
                        .backoff => try start_test_backoff(&self, iface, 2000),
                        .response => {
                            self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
                            self.begin_disabled(.rx);
                            microzig.Fixture.dispatch_ready_rx();
                        },
                    }
                    test_frame(&self, &test_ack_request);
                    microzig.fx.timer_step = 0;
                    microzig.Fixture.advance(500);
                    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                    const cutover = microzig.fx.tick + @as(u32, @intFromBool(before));
                    const old_idle = self.rx_settings.current().config.rx_on_when_idle;
                    const writes = EnableWrites.snapshot();
                    arm_hidden_settings_end(before, lost);
                    var config = self.rx_settings.current().config;
                    switch (edit) {
                        .power => {
                            config.tx_power = -4;
                            try self.configure(config);
                        },
                        .filter => {
                            config.pan_id = 0x5678;
                            try self.configure(config);
                        },
                        .idle => try iface.set_rx_on_when_idle(!old_idle),
                    }
                    const end = try check_hidden_settings_end(before, cutover);
                    const settings = self.rx_settings.at_end(end, self.capture_prime).config;
                    try std.testing.expectEqual(@as(u16, if (edit == .filter and !before) 0x5678 else 0x1234), settings.pan_id);
                    try std.testing.expectEqual(@as(i8, if (edit == .power and !before) -4 else 0), settings.tx_power);
                    try std.testing.expectEqual(if (edit != .idle or before) old_idle else !old_idle, settings.rx_on_when_idle);
                    try std.testing.expect(!iface.fault_pending().pending);
                    try dispatch_hidden_settings_end(lost);
                    if (lost) {
                        try writes.expect_delta(0, 0);
                        try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
                        try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
                        if (origin == .backoff) try expect_aborted_operation(iface, .tx);
                    } else if (before or edit != .filter) {
                        try std.testing.expectEqual(Phase.auto_ack, self.phase);
                        try std.testing.expectEqual(test_ack_request[2], self.packet[3]);
                        try std.testing.expectEqual(@as(u32, if (edit == .power and !before) 0xfc else 0), radio.TXPOWER.raw);
                        try start_test_ack_on_air(end);
                        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                        try std.testing.expect(service_test_radio());
                        const frame = iface.poll().?.rx;
                        try std.testing.expect(frame.ack_sent);
                        try std.testing.expectEqualSlices(u8, &test_ack_request, frame.bytes);
                        if (edit == .idle and origin == .ordinary) try std.testing.expectEqual(!before, self.receive_intent.request() != null);
                    } else {
                        try std.testing.expect(self.phase != .auto_ack);
                    }
                    try std.testing.expect(iface.poll() == null);
                }
            }
        }
    }
}

fn inject_pre_cutoff_address() void {
    inject_close_address();
    timer.CC[end_cc].raw -%= 1;
}

test "committed close masks ADDRESS and retained END without losing either capture" {
    for ([_]enum { operation, slot, response, housekeeping, policy, sender_ack }{
        .operation, .slot, .response, .housekeeping, .policy, .sender_ack,
    }) |kind| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        switch (kind) {
            .slot => try start_test_backoff(&self, iface, 2000),
            .response => {
                self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
                self.begin_disabled(.rx);
                microzig.Fixture.dispatch_ready_rx();
            },
            .sender_ack => {
                try start_test_sender_ack(iface, &test_ack_request, false);
                microzig.Fixture.dispatch_ready_rx();
            },
            else => {
                if (kind == .policy) try iface.set_rx_on_when_idle(true);
                try iface.receive(25);
                microzig.Fixture.dispatch_ready_rx();
            },
        }
        microzig.fx.timer_step = 0;
        microzig.fx.on_address_read = inject_pre_cutoff_address;
        switch (kind) {
            .operation => try iface.energy_scan(25, 128),
            .policy => {
                try iface.set_rx_on_when_idle(false);
                try std.testing.expect(service_test_radio());
            },
            else => {
                const cutoff = if (kind == .housekeeping) timer.CC[deadline_cc].raw else self.deadline.?;
                microzig.Fixture.advance(cutoff);
                try std.testing.expect(service_test_timer());
            },
        }
        try std.testing.expect(microzig.fx.on_address_read == null);
        try std.testing.expect(self.close.?.owned);
        try std.testing.expect(radio.EVENTS_ADDRESS.raw != 0);
        try std.testing.expect(end_capture.enabled());
        try expect_radio_drained();

        if (kind == .sender_ack) test_frame(&self, &.{ 0x02, 0, 1 }) else test_frame(&self, &test_unicast);
        microzig.fx.defer_shortcut_disabled = true;
        microzig.Fixture.raise(&radio.EVENTS_END);
        microzig.fx.on_radio_state_read = complete_masked_rx;
        try std.testing.expect(service_test_radio());
        try std.testing.expect(microzig.fx.on_radio_state_read == null);
        try expect_radio_drained();
        if (kind == .sender_ack) {
            try std.testing.expectEqual(Interface.TxStatus.no_ack, iface.poll().?.tx_done.status);
        } else {
            try std.testing.expect(iface.poll().? == .rx);
        }
    }
}

test "missing DISABLED in a close faults once and keeps each reserved terminal" {
    for ([_]enum { tx, ed, cca, response, housekeeping, buffer, slot, busy_cca, busy_ramp_down, clear_cca }{
        .tx, .ed, .cca, .response, .housekeeping, .buffer, .slot, .busy_cca, .busy_ramp_down, .clear_cca,
    }) |kind| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        switch (kind) {
            .tx, .ed, .cca, .housekeeping => {
                try iface.receive(25);
                microzig.Fixture.dispatch_ready_rx();
            },
            .response => {
                self.poll_response = .{ .channel = 25, .end_deadline = 1000 };
                self.begin_disabled(.rx);
                microzig.Fixture.dispatch_ready_rx();
            },
            .buffer => {
                for (0..event_capacity) |_| self.enqueue(.{ .rx_error = .aborted });
                try iface.receive(25);
                microzig.Fixture.dispatch_ready_rx();
                try std.testing.expect(!self.rx_reserved);
            },
            .slot => try start_test_backoff(&self, iface, 1000),
            .busy_cca, .busy_ramp_down => {
                // A real backoff expires into hardware CCA with no RX owner.
                _ = seed_test_backoff(&self);
                try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .max_csma_backoffs = 4 });
                microzig.Fixture.advance(self.backoff_tick.?);
                try std.testing.expect(service_test_timer());
                try std.testing.expectEqual(Phase.tx_cca, self.phase);
                microzig.Fixture.dispatch_ready_rx();
                microzig.fx.defer_shortcut_disabled = kind == .busy_ramp_down;
            },
            .clear_cca => {
                try iface.cca();
                microzig.Fixture.dispatch_ready_rx();
            },
        }

        microzig.fx.disable_stalls = kind != .tx;
        microzig.fx.lose_disabled_event = kind == .tx or kind == .busy_cca;
        const rxen_writes = microzig.fx.rxen_writes;
        const txen_writes = microzig.fx.txen_writes;
        const disables = microzig.fx.disables;
        switch (kind) {
            .tx => try submit_test_operation(iface, .tx),
            .ed => try submit_test_operation(iface, .ed),
            .cca => try submit_test_operation(iface, .cca),
            .response, .housekeeping, .slot => {
                microzig.Fixture.advance(timer.CC[deadline_cc].raw);
                try std.testing.expect(service_test_timer());
            },
            .buffer => {
                try std.testing.expect(Dispatch.poll(&self, .preserve_fault) == null);
                try std.testing.expectEqual(@as(usize, event_capacity), self.queued_event_count());
            },
            .busy_cca, .busy_ramp_down, .clear_cca => {
                if (kind != .clear_cca) {
                    microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
                } else {
                    microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
                }
                try std.testing.expect(service_test_radio());
            },
        }
        try std.testing.expectEqual(disables + 1, microzig.fx.disables);
        try std.testing.expectEqual(rxen_writes, microzig.fx.rxen_writes);
        try std.testing.expectEqual(txen_writes, microzig.fx.txen_writes);
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
        try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
        switch (kind) {
            .tx, .slot, .busy_cca, .busy_ramp_down => try std.testing.expectEqual(Interface.TxStatus.aborted, iface.poll().?.tx_done.status),
            .ed => try std.testing.expectEqual(error.Aborted, iface.poll().?.energy_scan_failed),
            .cca, .clear_cca => try std.testing.expectError(error.Aborted, iface.poll().?.cca_done),
            .buffer => {
                for (0..event_capacity) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
                try expect_overrun(iface);
            },
            else => {},
        }
        try std.testing.expect(iface.poll() == null);
        try std.testing.expect(!service_test_radio());
        try std.testing.expect(!service_test_timer());
    }
}

test "backoff slot crossed during arm setup launches CCA without listening RXEN" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_rx_on_when_idle(true);
    try iface.sleep();
    microzig.fx.timer_step = 0;
    microzig.fx.expire_on_compare_arm = microzig.fx.tick +% seed_test_backoff(&self);
    const writes = EnableWrites.snapshot();
    try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .max_csma_backoffs = 4 });
    try std.testing.expect(microzig.fx.expire_on_compare_arm == null);
    try std.testing.expectEqual(Phase.tx_cca, self.phase);
    try writes.expect_delta(1, 0);
    try std.testing.expectEqual(@as(u8, 0), self.tx.backoffs);
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expectEqual(@as(usize, 1), microzig.fx.cca_starts);
}

fn complete_masked_rx() void {
    std.debug.assert(radio.INTENSET.read().END != .Enabled);
    std.debug.assert(radio.INTENSET.read().ADDRESS != .Enabled);
    std.debug.assert(radio.EVENTS_END.raw != 0 and tx_sfd_capture.enabled());
    microzig.Fixture.complete_shortcut();
}

fn cross_slot_during_end_read() void {
    microzig.Fixture.advance(owner.?.backoff_tick.?);
    // The device already captured END and its shortcut already produced
    // DISABLED. Reveal only the delayed CPU-visible END latch.
    std.debug.assert(microzig.Fixture.reveal_latch(&radio.EVENTS_END));
}

fn cross_slot_during_frame_read() void {
    microzig.Fixture.advance(owner.?.backoff_tick.?);
}

fn reveal_address_and_end_in_wait() void {
    const close = owner.?.close.?;
    std.debug.assert(close.disabled and !close.owned and close.address_tick == null);
    std.debug.assert(radio.INTENSET.read().ADDRESS != .Enabled);
    microzig.Fixture.reveal_end_capture();
    std.debug.assert(microzig.Fixture.reveal_latch(&radio.EVENTS_ADDRESS));
    std.debug.assert(microzig.Fixture.reveal_latch(&radio.EVENTS_END));
}

test "DISABLED-first RX keeps a late-visible ADDRESS outside the saved boundary" {
    for ([_]bool{ false, true }) |response| {
        for ([_]bool{ false, true }) |capture_visible| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            if (response) {
                self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
                self.begin_disabled(.rx);
            } else {
                try iface.receive(25);
            }
            microzig.Fixture.dispatch_ready_rx();
            const window = self.poll_response;
            const request = self.receive_intent.request();
            const rx_enables = microzig.fx.rx_enables;
            const address_reads = microzig.fx.address_samples;
            const disabled_reads = microzig.fx.disabled_samples;
            test_frame(&self, &test_ack_request);
            microzig.fx.timer_step = 0;
            microzig.Fixture.advance(500);
            microzig.Fixture.hold_latch(&radio.EVENTS_ADDRESS);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.hold_latch(&radio.EVENTS_END);
            microzig.fx.hold_end_capture = !capture_visible;
            microzig.Fixture.raise(&radio.EVENTS_END);
            if (!capture_visible) microzig.fx.on_end_read = reveal_address_and_end_in_wait;
            try std.testing.expect(service_test_radio());
            try std.testing.expect(microzig.fx.on_end_read == null);
            if (capture_visible) {
                try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_END.raw);
                try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_ADDRESS.raw);
            }
            try std.testing.expectEqual(address_reads + 1, microzig.fx.address_samples);
            try std.testing.expectEqual(disabled_reads + 1, microzig.fx.disabled_samples);
            try std.testing.expectEqual(Phase.rx, self.rx_replacement.?);
            try std.testing.expectEqual(rx_enables, microzig.fx.rx_enables);
            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(Phase.rx, self.phase);
            try std.testing.expectEqual(rx_enables + 1, microzig.fx.rx_enables);
            try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_enables);
            try std.testing.expect(!iface.fault_pending().pending);
            try std.testing.expectEqual(window, self.poll_response);
            try std.testing.expectEqual(request, self.receive_intent.request());
            try expect_radio_drained();
            try std.testing.expect(iface.poll() == null);
        }
    }
}

fn reveal_end_at_slot_commitment() void {
    const self = owner.?;
    const close = self.close.?;
    std.debug.assert(microzig.fx.tick == self.backoff_tick.?);
    std.debug.assert(close.disabled and close.owned == self.address_established);
    std.debug.assert(microzig.Fixture.reveal_latch(&radio.EVENTS_END));
}

test "slot crossed at DISABLED commitment excludes only an unestablished owner" {
    for ([_]bool{ false, true }) |established| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try start_test_backoff(&self, iface, 1000);
        test_frame(&self, &test_unicast);
        microzig.Fixture.advance(900);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        if (established) try std.testing.expect(service_test_radio());
        try std.testing.expectEqual(established, self.address_established);
        microzig.Fixture.advance(999);
        microzig.Fixture.hold_latch(&radio.EVENTS_END);
        microzig.Fixture.raise(&radio.EVENTS_END);
        const busy = self.tx.backoffs;
        const be = self.tx.be;
        const disabled_reads = microzig.fx.disabled_samples;
        const address_reads = microzig.fx.address_samples;
        // Resolve reads now, checks the still-live slot, then takes the
        // commitment decision tick as DISABLED wins dispatch.
        microzig.fx.on_capture = .{ .number = microzig.fx.capture_count + 3, .call = cross_slot_during_frame_read };
        if (established) microzig.fx.on_end_read = reveal_end_at_slot_commitment;
        try std.testing.expect(service_test_radio());
        try std.testing.expect(microzig.fx.on_capture == null and microzig.fx.on_end_read == null);
        try std.testing.expectEqual(disabled_reads + 1, microzig.fx.disabled_samples);
        try std.testing.expectEqual(address_reads + 1, microzig.fx.address_samples);
        if (established) {
            try std.testing.expectEqual(busy + 1, self.tx.backoffs);
            try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
        } else {
            try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_END.raw);
            try std.testing.expectEqual(busy, self.tx.backoffs);
            try std.testing.expectEqual(be, self.tx.be);
            try std.testing.expect(!iface.fault_pending().pending);
            try std.testing.expectEqual(Phase.tx_cca, self.rx_replacement.?);
            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(Phase.tx_cca, self.phase);
            try std.testing.expectEqual(@as(usize, 0), microzig.fx.cca_starts);
            microzig.Fixture.dispatch_ready_rx();
            try std.testing.expectEqual(@as(usize, 1), microzig.fx.cca_starts);
        }
        try std.testing.expect(iface.poll() == null);
    }
}

fn cross_slot_after_backoff_disposition() void {
    const self = owner.?;
    std.debug.assert(self.pending_rx == null and self.queued == 1);
    std.debug.assert(!self.ramped and !self.backoff_listening);
    microzig.Fixture.advance(microzig.fx.jump_tick);
}

test "backoff slot decision is after published RX and before replacement setup" {
    for ([_]bool{ false, true }) |retained| {
        for ([_]bool{ false, true }) |listening| {
            for ([_]microzig.Fixture.BackoffBoundary{ .published, .settled, .released }) |boundary| {
                var self: Radio = undefined;
                defer owner = null;
                const iface = try init_test_radio(&self);
                try start_test_backoff(&self, iface, 1000);
                microzig.Fixture.advance(900);
                test_frame(&self, &test_unicast);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                try std.testing.expect(service_test_radio());
                if (retained) {
                    microzig.Fixture.advance(1000);
                    try std.testing.expect(service_test_timer());
                    try std.testing.expectEqual(Phase.stopping, self.phase);
                    self.backoff_tick = 1200;
                    self.arm_at(1200);
                }
                if (!listening) try iface.set_rx_on_when_idle(false);
                const busy = self.tx.backoffs;
                const old_slot = self.backoff_tick.?;
                const writes = EnableWrites.snapshot();
                // Select a nonzero retry so any CCA at this tick is from
                // the old slot, never from a coincident zero-delay retry.
                _ = seed_test_backoff(&self);
                microzig.fx.jump_tick = old_slot;
                microzig.fx.on_backoff_departure = .{ .boundary = boundary, .call = cross_slot_after_backoff_disposition };
                microzig.Fixture.raise(&radio.EVENTS_END);
                try std.testing.expect(service_test_radio());
                try std.testing.expect(microzig.fx.on_backoff_departure == null);
                try std.testing.expect(self.rx_replacement != null);
                try writes.expect_delta(0, 0);
                try std.testing.expect(service_test_radio());
                const charge = boundary == .published;
                try std.testing.expectEqual(busy + @intFromBool(charge), self.tx.backoffs);
                if (charge) {
                    try std.testing.expectEqual(Phase.backoff, self.phase);
                    try std.testing.expect(self.backoff_tick.? > old_slot);
                    try writes.expect_delta(@intFromBool(listening), 0);
                } else {
                    try std.testing.expectEqual(Phase.tx_cca, self.phase);
                    try std.testing.expect(self.backoff_tick == null);
                    try writes.expect_delta(1, 0);
                    microzig.Fixture.dispatch_ready_rx();
                }
                try std.testing.expectEqual(@as(usize, @intFromBool(!charge)), microzig.fx.cca_starts);
                try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
                try std.testing.expect(iface.poll() == null);
            }
        }
    }
}

test "separate backoff replacement faults preserve the published timestamp" {
    for ([_]enum { listening, retained, immediate_ack }{ .listening, .retained, .immediate_ack }) |origin| {
        for ([_]bool{ false, true }) |fail_setup| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            const slot = 2000;
            try start_test_backoff(&self, iface, if (origin == .retained) 1000 else slot);
            const bytes: []const u8 = if (origin == .immediate_ack) &test_ack_request else &test_unicast;
            test_frame(&self, bytes);
            microzig.Fixture.advance(900);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
            if (origin == .retained) {
                microzig.Fixture.advance(1000);
                try std.testing.expect(service_test_timer());
                try std.testing.expectEqual(Phase.stopping, self.phase);
                self.backoff_tick = slot;
                self.arm_at(slot);
            }

            microzig.Fixture.advance(1100);
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(service_test_radio());
            if (origin == .immediate_ack) {
                try std.testing.expectEqual(Phase.auto_ack, self.phase);
                try start_test_ack_on_air(1100);
                microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                try std.testing.expect(service_test_radio());
            }
            try std.testing.expectEqual(Phase.backoff, self.rx_replacement.?);
            try std.testing.expectEqual(Phase.off, self.phase);
            try std.testing.expect(!self.ramped and !self.backoff_listening);
            try std.testing.expect(!tx_sfd_capture.enabled() and !end_capture.enabled() and !ack_launch.enabled());
            try std.testing.expect(self.notify == null);
            try std.testing.expect(microzig.fx.pending[@backingInt(microzig.cpu.Interrupt.RADIO)]);
            try std.testing.expectEqual(@as(usize, 1), self.queued);
            const timestamp = self.rx_frames[self.read_index].metadata.timestamp_us;
            try std.testing.expect(timestamp != null);
            const writes = EnableWrites.snapshot();
            const busy = self.tx.backoffs;

            if (fail_setup) {
                // Reach the slot with the replacement's routes installed.
                microzig.fx.jump_tick = slot;
                microzig.fx.on_packetptr_install = fail_replacement_at_cutoff;
                try std.testing.expect(service_test_radio());
                try std.testing.expect(microzig.fx.on_packetptr_install == null);
                try writes.expect_delta(0, 0);
                try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
            } else {
                // Reach the slot while the replacement is still deferred.
                microzig.Fixture.advance(slot);
                try std.testing.expect(service_test_radio());
                try writes.expect_delta(1, 0);
                try std.testing.expectEqual(Phase.tx_cca, self.phase);
                microzig.Fixture.dispatch_ready_rx();
                try std.testing.expectEqual(@as(usize, 1), microzig.fx.cca_starts);
            }
            try std.testing.expectEqual(busy, self.tx.backoffs);
            const frame = iface.poll().?.rx;
            try std.testing.expectEqual(timestamp, frame.timestamp_us);
            try std.testing.expectEqual(origin == .immediate_ack, frame.ack_sent);
            try std.testing.expectEqualSlices(u8, bytes, frame.bytes);
            if (fail_setup) try expect_aborted_operation(iface, .tx);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "CSMA exhaustion commits RX then its earned terminal before deferred setup" {
    for ([_]enum { listening, retained, immediate_ack }{ .listening, .retained, .immediate_ack }) |origin| {
        for ([_]enum { sleep, disable, fault }{ .sleep, .disable, .fault }) |takeover| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            const slot = 2000;
            try start_test_backoff(&self, iface, if (origin == .retained) 1000 else slot);
            const bytes: []const u8 = if (origin == .immediate_ack) &test_ack_request else &test_unicast;
            test_frame(&self, bytes);
            microzig.Fixture.advance(900);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
            if (origin == .retained) {
                microzig.Fixture.advance(1000);
                try std.testing.expect(service_test_timer());
                try std.testing.expectEqual(Phase.stopping, self.phase);
                self.backoff_tick = slot;
                self.arm_at(slot);
            }
            self.tx.max_backoffs = self.tx.backoffs;
            const busy = self.tx.backoffs;

            microzig.Fixture.advance(1100);
            if (origin != .immediate_ack) {
                microzig.fx.jump_tick = slot;
                microzig.fx.on_backoff_departure = .{ .boundary = .published, .call = cross_slot_after_backoff_disposition };
            }
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(service_test_radio());
            if (origin == .immediate_ack) {
                try std.testing.expectEqual(Phase.auto_ack, self.phase);
                try start_test_ack_on_air(1100);
                microzig.Fixture.advance(slot);
                try std.testing.expect(service_test_timer());
                try std.testing.expect(self.earned_tx_terminal() == .channel_access_failure and self.queued == 0);
                microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                try std.testing.expect(service_test_radio());
            }

            try std.testing.expectEqual(busy + 1, self.tx.backoffs);
            try std.testing.expectEqual(Phase.off, self.phase);
            try std.testing.expectEqual(Phase.rx, self.rx_replacement.?);
            try std.testing.expectEqual(Operation.idle, self.operation);
            try std.testing.expect(self.earned_tx_terminal() == null);
            try std.testing.expectEqual(@as(usize, 2), self.queued);
            try std.testing.expect(microzig.fx.pending[@backingInt(microzig.cpu.Interrupt.RADIO)]);
            const writes = EnableWrites.snapshot();
            switch (takeover) {
                .sleep => try iface.sleep(),
                .disable => try iface.disable(),
                .fault => {
                    microzig.fx.temp_retirement_stalls = true;
                    microzig.Fixture.advance(self.temp_deadline.?);
                    try std.testing.expect(service_test_timer());
                    try std.testing.expectEqual(Interface.FaultReason.temp_retirement, iface.poll().?.fault.reason);
                },
            }
            try writes.expect_delta(0, 0);
            try std.testing.expect(self.rx_replacement == null);
            const frame = iface.poll().?.rx;
            try std.testing.expectEqualSlices(u8, bytes, frame.bytes);
            try std.testing.expect(frame.timestamp_us != null);
            try std.testing.expectEqual(origin == .immediate_ack, frame.ack_sent);
            try std.testing.expectEqual(Interface.TxStatus.channel_access_failure, iface.poll().?.tx_done.status);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "earned busy terminal survives retained RX or ACK teardown before publication" {
    for ([_]bool{ false, true }) |immediate_ack| {
        for ([_]enum { sleep, disable, lost_disabled }{ .sleep, .disable, .lost_disabled }) |takeover| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            const slot = 2000;
            try start_test_backoff(&self, iface, slot);
            self.tx.max_backoffs = 0;
            test_frame(&self, if (immediate_ack) &test_ack_request else &test_unicast);
            microzig.Fixture.advance(900);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
            if (immediate_ack) {
                microzig.Fixture.advance(1100);
                microzig.Fixture.raise(&radio.EVENTS_END);
                try std.testing.expect(service_test_radio());
                try start_test_ack_on_air(1100);
            }

            microzig.Fixture.advance(slot);
            try std.testing.expect(service_test_timer());
            try std.testing.expectEqual(if (immediate_ack) Phase.auto_ack else .stopping, self.phase);
            try std.testing.expectEqual(Interface.TxStatus.channel_access_failure, self.earned_tx_terminal().?);
            try std.testing.expectEqual(@as(usize, 0), self.queued);
            try std.testing.expect(self.rx_replacement == null);
            const writes = EnableWrites.snapshot();
            switch (takeover) {
                .sleep => try iface.sleep(),
                .disable => try iface.disable(),
                .lost_disabled => {
                    microzig.fx.lose_disabled_event = true;
                    if (immediate_ack) {
                        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                    } else {
                        microzig.Fixture.raise(&radio.EVENTS_END);
                    }
                    try std.testing.expect(service_test_radio());
                    try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
                },
            }
            try writes.expect_delta(0, 0);
            const disposition = iface.poll().?;
            if (immediate_ack) {
                const frame = disposition.rx;
                try std.testing.expectEqualSlices(u8, &test_ack_request, frame.bytes);
                try std.testing.expect(!frame.ack_sent and !frame.acked_with_frame_pending);
                if (takeover == .lost_disabled) try std.testing.expect(frame.timestamp_us == null);
            } else {
                try std.testing.expectEqual(Interface.RxError.aborted, disposition.rx_error);
            }
            try std.testing.expectEqual(Interface.TxStatus.channel_access_failure, iface.poll().?.tx_done.status);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "only NORMAL CCABUSY service earns a terminal before a TX close" {
    for ([_]bool{ false, true }) |serviced| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .max_csma_backoffs = 0 });
        microzig.Fixture.dispatch_ready_rx();
        try std.testing.expect(service_test_radio());
        microzig.fx.lose_disabled_event = serviced;
        const writes = EnableWrites.snapshot();
        microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
        try std.testing.expectEqual(@as(usize, 0), self.queued);
        try std.testing.expect(self.earned_tx_terminal() == null);
        if (serviced) {
            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
        } else {
            try iface.sleep();
        }
        try writes.expect_delta(0, 0);
        const terminal = iface.poll().?.tx_done;
        try std.testing.expectEqual(if (serviced) Interface.TxStatus.channel_access_failure else .aborted, terminal.status);
        try std.testing.expectEqual(@as(u8, @intFromBool(serviced)), self.tx.backoffs);
        try std.testing.expect(iface.poll() == null);
    }
}

test "slot crossed during END wait or classification charges the departing frame" {
    for ([_]bool{ false, true }) |retained| {
        for ([_]bool{ false, true }) |late_end| {
            for ([_]bool{ false, true }) |established| {
                // The retained retry can only exist after an owned slot.
                if (retained and !established) continue;
                var self: Radio = undefined;
                defer owner = null;
                const iface = try init_test_radio(&self);
                try start_test_backoff(&self, iface, 1000);
                microzig.Fixture.advance(900);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                if (established) {
                    try std.testing.expect(service_test_radio());
                } else {
                    try std.testing.expect(microzig.fx.pending[@backingInt(microzig.cpu.Interrupt.RADIO)]);
                    try std.testing.expect(!self.address_established);
                }
                if (retained) {
                    microzig.Fixture.advance(1000);
                    try std.testing.expect(service_test_timer());
                    try std.testing.expectEqual(Phase.stopping, self.phase);
                    self.backoff_tick = 1200;
                    self.arm_at(1200);
                }
                const previous_busy = self.tx.backoffs;
                test_frame(&self, &test_unicast);
                microzig.Fixture.advance(self.backoff_tick.? - 1);
                if (late_end) microzig.Fixture.hold_latch(&radio.EVENTS_END);
                microzig.Fixture.raise(&radio.EVENTS_END);
                if (late_end) {
                    microzig.fx.on_end_read = cross_slot_during_end_read;
                } else {
                    microzig.fx.on_rx_crc_read = cross_slot_during_frame_read;
                }
                try std.testing.expect(service_test_radio());
                try std.testing.expect(microzig.fx.on_end_read == null);
                try std.testing.expect(microzig.fx.on_rx_crc_read == null);
                try std.testing.expectEqual(previous_busy + 1, self.tx.backoffs);
                try std.testing.expect(iface.poll().? == .rx);
                try std.testing.expect(iface.poll() == null);
            }
        }
    }
}

fn finish_ack_at_slot_snapshot() void {
    microzig.fx.defer_shortcut_disabled = true;
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    microzig.fx.on_radio_state_read = microzig.Fixture.complete_shortcut;
}

test "PHYEND between resolver entry and slot snapshot releases immediate ACK ownership" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try start_test_backoff(&self, iface, 2000);
    test_frame(&self, &test_ack_request);
    microzig.Fixture.advance(500);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    microzig.Fixture.advance(1000);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(Phase.auto_ack, self.phase);
    try start_test_ack_on_air(1000);
    microzig.Fixture.advance(2000);
    microzig.fx.on_capture = .{
        .number = microzig.fx.capture_count + 2,
        .call = finish_ack_at_slot_snapshot,
    };
    try std.testing.expect(service_test_timer());
    try std.testing.expect(microzig.fx.on_capture == null);
    try std.testing.expect(microzig.fx.on_radio_state_read == null);
    try std.testing.expectEqual(@as(u8, 0), self.tx.backoffs);
    try std.testing.expectEqual(Phase.tx_cca, self.rx_replacement.?);
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(Phase.tx_cca, self.phase);
    try std.testing.expect(iface.poll().?.rx.ack_sent);
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expectEqual(@as(usize, 1), microzig.fx.cca_starts);
    try std.testing.expect(iface.poll() == null);
}

test "missing shortcut DISABLED faults RX and ED even after STATE becomes Disabled" {
    for ([_]enum { ordinary, response, backoff, sender, retained_tx, retained_ed, retained_cca, ed }{
        .ordinary, .response, .backoff, .sender, .retained_tx, .retained_ed, .retained_cca, .ed,
    }) |kind| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        switch (kind) {
            .backoff => try start_test_backoff(&self, iface, 2000),
            .sender => {
                try start_test_sender_ack(iface, &test_ack_request, false);
                microzig.Fixture.dispatch_ready_rx();
            },
            .ed => {
                try iface.energy_scan(25, 128);
                microzig.Fixture.dispatch_ready_rx();
            },
            .response => {
                self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
                self.begin_disabled(.rx);
                microzig.Fixture.dispatch_ready_rx();
            },
            else => {
                try iface.receive(25);
                microzig.Fixture.dispatch_ready_rx();
            },
        }
        switch (kind) {
            .retained_tx, .retained_ed, .retained_cca => {
                microzig.fx.on_address_read = inject_close_address;
                try submit_test_operation(iface, switch (kind) {
                    .retained_tx => .tx,
                    .retained_ed => .ed,
                    .retained_cca => .cca,
                    else => unreachable,
                });
                try std.testing.expectEqual(Phase.stopping, self.phase);
            },
            .ed => {},
            else => {
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                try std.testing.expect(service_test_radio());
            },
        }
        microzig.fx.lose_disabled_event = true;
        const rx_launches = microzig.fx.rxen_writes;
        const tx_launches = microzig.fx.txen_writes;
        const disables = microzig.fx.disables;
        if (kind == .ed) {
            microzig.Fixture.raise(&radio.EVENTS_EDEND);
        } else {
            microzig.Fixture.raise(&radio.EVENTS_END);
        }
        try std.testing.expectEqual(.Disabled, radio.STATE.read().STATE);
        try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_DISABLED.raw);
        try std.testing.expect(service_test_radio());
        try std.testing.expectEqual(disables + 1, microzig.fx.disables);
        try std.testing.expectEqual(rx_launches, microzig.fx.rxen_writes);
        try std.testing.expectEqual(tx_launches, microzig.fx.txen_writes);
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
        try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
        if (kind != .ed and kind != .sender) {
            try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
        }
        switch (kind) {
            .backoff, .retained_tx => try std.testing.expectEqual(Interface.TxStatus.aborted, iface.poll().?.tx_done.status),
            .sender => try std.testing.expectEqual(Interface.TxStatus.no_ack, iface.poll().?.tx_done.status),
            .ed, .retained_ed => try std.testing.expectEqual(error.Aborted, iface.poll().?.energy_scan_failed),
            .retained_cca => try std.testing.expectError(error.Aborted, iface.poll().?.cca_done),
            else => {},
        }
        try std.testing.expect(iface.poll() == null);
        try std.testing.expect(!service_test_radio());
        try std.testing.expect(!service_test_timer());
    }
}

fn inject_address_and_end() void {
    inject_close_address();
    raise_test_end();
}

fn complete_test_operation(iface: Interface, operation: Operation) !void {
    switch (operation) {
        .tx => {
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            try std.testing.expect(service_test_radio());
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
            try std.testing.expect(service_test_radio());
            try std.testing.expect(iface.poll().? == .tx_started);
            try std.testing.expectEqual(Interface.TxStatus.sent, iface.poll().?.tx_done.status);
        },
        .ed => {
            microzig.Fixture.dispatch_ready_rx();
            microzig.Fixture.raise(&radio.EVENTS_EDEND);
            try std.testing.expect(service_test_radio());
            try std.testing.expect(iface.poll().? == .energy_scan_done);
        },
        .cca => {
            microzig.Fixture.dispatch_ready_rx();
            microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
            try std.testing.expect(service_test_radio());
            try std.testing.expect(try iface.poll().?.cca_done);
        },
        .idle => unreachable,
    }
}

fn expect_aborted_operation(iface: Interface, operation: Operation) !void {
    const terminal = iface.poll().?;
    switch (operation) {
        .tx => try std.testing.expectEqual(Interface.TxStatus.aborted, terminal.tx_done.status),
        .ed => try std.testing.expectEqual(error.Aborted, terminal.energy_scan_failed),
        .cca => try std.testing.expectError(error.Aborted, terminal.cca_done),
        .idle => unreachable,
    }
}

fn start_test_ack_on_air(end: u32) !void {
    const enables = microzig.fx.tx_enables;
    const starts = microzig.fx.tx_starts;
    microzig.Fixture.advance(end +% phy.ack_txen_us);
    try std.testing.expectEqual(enables + 1, microzig.fx.tx_enables);
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expectEqual(starts + 1, microzig.fx.tx_starts);
}

fn arm_test_immediate_ack(iface: Interface, self: *Radio, ahead_of: Operation) !u32 {
    test_frame(self, &test_ack_request);
    if (ahead_of != .idle) {
        microzig.fx.on_address_read = inject_close_address;
        try submit_test_operation(iface, ahead_of);
        try std.testing.expectEqual(Phase.stopping, self.phase);
    } else {
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_radio());
    }
    microzig.fx.timer_step = 0;
    const end = microzig.fx.tick;
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(Phase.auto_ack, self.phase);
    return end;
}

fn start_test_immediate_ack(iface: Interface, self: *Radio, ahead_of: Operation) !void {
    try start_test_ack_on_air(try arm_test_immediate_ack(iface, self, ahead_of));
}

test "ACK PHYEND wakes the bounded verifier when DISABLED is lost" {
    for ([_]enum { ordinary, response, backoff, tx, ed, cca }{
        .ordinary, .response, .backoff, .tx, .ed, .cca,
    }) |context| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        switch (context) {
            .response => {
                self.poll_response = .{ .channel = 25, .end_deadline = 4000 };
                self.begin_disabled(.rx);
                microzig.Fixture.dispatch_ready_rx();
            },
            .backoff => try start_test_backoff(&self, iface, 4000),
            else => {
                try iface.receive(25);
                microzig.Fixture.dispatch_ready_rx();
            },
        }
        const operation: Operation = switch (context) {
            .backoff, .tx => .tx,
            .ed => .ed,
            .cca => .cca,
            else => .idle,
        };
        const writes = EnableWrites.snapshot();
        try start_test_immediate_ack(iface, &self, if (context == .backoff) .idle else operation);
        try std.testing.expect(!service_test_radio());
        microzig.fx.lose_disabled_event = true;
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_DISABLED.raw);
        microzig.fx.on_radio_state_read = expect_phyend_masked;
        try std.testing.expect(service_test_radio());
        try std.testing.expect(microzig.fx.on_radio_state_read == null);
        try std.testing.expect(!service_test_radio());
        try writes.expect_delta(0, 1);
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
        try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
        const frame = iface.poll().?.rx;
        try std.testing.expectEqualSlices(u8, &test_ack_request, frame.bytes);
        try std.testing.expect(!frame.ack_sent);
        if (operation != .idle) try expect_aborted_operation(iface, operation);
        try std.testing.expect(iface.poll() == null);
    }
}

fn expect_phyend_masked() void {
    std.debug.assert(radio.INTENSET.read().PHYEND != .Enabled);
    std.debug.assert(radio.EVENTS_PHYEND.raw != 0);
}

const RevocationSource = enum { rx_end, unowned_rx_end, ed_end, tx_phyend, ack_phyend, cca_busy };

fn revocation_injector(comptime source: RevocationSource) *const fn () void {
    return struct {
        fn inject() void {
            std.debug.assert(microzig.fx.mask_depth != 0);
            switch (source) {
                .rx_end => microzig.Fixture.raise(&radio.EVENTS_END),
                .unowned_rx_end => microzig.Fixture.inject_unexpected_end(),
                .ed_end => microzig.Fixture.raise(&radio.EVENTS_EDEND),
                .tx_phyend, .ack_phyend => microzig.Fixture.raise(&radio.EVENTS_PHYEND),
                .cca_busy => microzig.Fixture.raise(&radio.EVENTS_CCABUSY),
            }
            if (microzig.fx.shortcut_disable_pending)
                microzig.fx.on_radio_state_read = microzig.Fixture.complete_shortcut;
        }
    }.inject;
}

test "revocation uses radio state for every disabling shortcut" {
    inline for (std.enums.values(RevocationSource)) |source| {
        for ([_]enum { before_sample, during_write, after_write }{
            .before_sample, .during_write, .after_write,
        }) |position| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            switch (source) {
                .rx_end, .unowned_rx_end, .ack_phyend => {
                    try iface.receive(25);
                    microzig.Fixture.dispatch_ready_rx();
                    if (source == .ack_phyend) {
                        try start_test_immediate_ack(iface, &self, .idle);
                    } else if (source == .rx_end) {
                        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                        try std.testing.expect(service_test_radio());
                    }
                },
                .ed_end => {
                    try iface.energy_scan(25, 128);
                    microzig.Fixture.dispatch_ready_rx();
                },
                .tx_phyend => try start_test_tx(iface),
                .cca_busy => {
                    try iface.cca();
                    microzig.Fixture.dispatch_ready_rx();
                },
            }

            const disables = microzig.fx.disables;
            const completions = microzig.fx.disable_completions;
            microzig.fx.defer_shortcut_disabled = position != .after_write;
            const inject = revocation_injector(source);
            switch (position) {
                .before_sample => microzig.fx.on_disabled_read = inject,
                .during_write => microzig.fx.before_shorts_write = inject,
                .after_write => microzig.fx.after_shorts_write = inject,
            }
            if (source == .unowned_rx_end) {
                try iface.energy_scan(25, 128);
            } else {
                try iface.sleep();
            }
            try std.testing.expect(microzig.fx.on_disabled_read == null);
            try std.testing.expect(microzig.fx.before_shorts_write == null);
            try std.testing.expect(microzig.fx.after_shorts_write == null);
            try std.testing.expect(microzig.fx.on_radio_state_read == null);
            try expect_radio_drained();
            try std.testing.expectEqual(completions + 1, microzig.fx.disable_completions);
            // During the SHORTS write, the driver's samples cannot prove
            // whether the shortcut fired. A redundant task is harmless.
            if (position != .during_write)
                try std.testing.expectEqual(disables + 1, microzig.fx.disables);
            microzig.fx.defer_shortcut_disabled = false;
            switch (source) {
                .rx_end => try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error),
                .unowned_rx_end => try complete_test_operation(iface, .ed),
                .ed_end => try expect_aborted_operation(iface, .ed),
                .tx_phyend => {
                    try std.testing.expect(iface.poll().? == .tx_started);
                    try expect_aborted_operation(iface, .tx);
                },
                .ack_phyend => try std.testing.expect(!iface.poll().?.rx.ack_sent),
                .cca_busy => try expect_aborted_operation(iface, .cca),
            }
            try expect_radio_drained();
            try std.testing.expectEqual(completions + 1 + @as(usize, if (source == .unowned_rx_end) 1 else 0), microzig.fx.disable_completions);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "declined ACK at launch still charges a slot crossed during ACK setup" {
    for ([_]bool{ false, true }) |retained| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        const end = 900;
        const cutoff = end + phy.ack_txen_us - 4;
        try start_test_backoff(&self, iface, if (retained) 800 else cutoff);
        microzig.Fixture.advance(700);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_radio());
        if (retained) {
            microzig.Fixture.advance(800);
            try std.testing.expect(service_test_timer());
            try std.testing.expectEqual(Phase.stopping, self.phase);
            self.backoff_tick = cutoff;
            self.arm_at(cutoff);
        }
        const busy = self.tx.backoffs;
        const writes = EnableWrites.snapshot();
        test_frame(&self, &test_ack_request);
        microzig.Fixture.advance(end);
        microzig.fx.tick_on_ack_compare_arm = cutoff;
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(service_test_radio());
        try std.testing.expect(microzig.fx.tick_on_ack_compare_arm == null);
        try std.testing.expectEqual(busy + 1, self.tx.backoffs);
        try std.testing.expect(self.phase != .auto_ack);
        try std.testing.expect(self.rx_replacement != null);
        try writes.expect_delta(0, 0);
        try std.testing.expect(service_test_radio());
        try writes.expect_delta(1, 0);
        try std.testing.expect(!iface.poll().?.rx.ack_sent);
        try std.testing.expect(iface.poll() == null);
    }
}

test "a hardware IRQ pended before foreground masks its source still dispatches once" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expectEqual(Interface.State.receive, iface.state());
    try std.testing.expect(radio.INTENSET.read().ADDRESS != .Enabled);
    microzig.cpu.interrupt.disable(.RADIO);
    try std.testing.expect(!service_test_radio());
    microzig.cpu.interrupt.enable(.RADIO);
    try std.testing.expect(service_test_radio());
    try std.testing.expect(!service_test_radio());
    try std.testing.expect(iface.poll() == null);
}

test "DISABLE while already Disabled produces no completion edge" {
    var self: Radio = undefined;
    defer owner = null;
    _ = try init_test_radio(&self);
    std.debug.assert(radio.STATE.read().STATE == .Disabled);
    radio.TASKS_DISABLE.write_raw(1);
    try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_DISABLED.raw);
    try std.testing.expect(!service_test_radio());
}

const MatrixClose = enum {
    configure_rx,
    policy_rx,
    configure_backoff,
    policy_backoff,
    slot,
    housekeeping,
    response,
    sender_ack,
    buffer_restore,
    tx,
    ed,
    cca,
    sleep,
    retune,
    disable,
    deinit,
    fault,

    fn backoff(row: MatrixClose) bool {
        return row == .configure_backoff or row == .policy_backoff or row == .slot;
    }

    fn p3(row: MatrixClose) bool {
        return switch (row) {
            .sleep, .retune, .disable, .deinit, .fault => true,
            else => false,
        };
    }

    fn operation(row: MatrixClose) Operation {
        return switch (row) {
            .tx, .slot, .configure_backoff, .policy_backoff, .sender_ack => .tx,
            .ed => .ed,
            .cca => .cca,
            else => .idle,
        };
    }
};

const MatrixAddress = enum { before, after, absent };
const MatrixEnd = enum { before_disabled, between_reads, after_address, absent };
const MatrixTiming = enum { normal, at_cutoff, timely_hidden };
const MatrixExclusion = enum { no_packet_arm, absent_address_control, distinct_stop_control };

fn matrix_exclusion(row: MatrixClose, address: MatrixAddress, end: MatrixEnd) ?MatrixExclusion {
    if (row == .buffer_restore) {
        return if (address == .absent and end == .absent) null else .no_packet_arm;
    }
    if (address == .absent) return .absent_address_control;
    if (address == .before and end == .absent) return .distinct_stop_control;
    return null;
}

fn reveal_matrix_address() void {
    std.debug.assert(microzig.Fixture.reveal_latch(&radio.EVENTS_ADDRESS));
}

fn reveal_matrix_end() void {
    std.debug.assert(microzig.Fixture.reveal_latch(&radio.EVENTS_END));
    const disabled = microzig.Fixture.reveal_latch(&radio.EVENTS_DISABLED);
    std.debug.assert(disabled == !microzig.fx.lose_disabled_event);
}

fn reveal_matrix_frame() void {
    reveal_matrix_address();
    reveal_matrix_end();
}

fn matrix_end_with_hidden_address() void {
    microzig.Fixture.hold_latch(&radio.EVENTS_ADDRESS);
    const completions = microzig.fx.disable_completions;
    inject_address_and_end();
    std.debug.assert(microzig.fx.disable_completions == completions + 1);
    std.debug.assert(radio.EVENTS_ADDRESS.raw == 0 and radio.EVENTS_END.raw != 0);
    std.debug.assert((radio.EVENTS_DISABLED.raw == 0) == microzig.fx.lose_disabled_event);
}

fn arm_matrix_injection(row: MatrixClose, address: MatrixAddress, end: MatrixEnd, timing: MatrixTiming) void {
    if (address == .absent) return;
    if (address == .after) {
        const show_end: *const fn () void = if (timing == .timely_hidden) reveal_matrix_end else matrix_end_with_hidden_address;
        switch (end) {
            .before_disabled => microzig.fx.on_disabled_read = show_end,
            .between_reads => microzig.fx.on_address_read = show_end,
            .after_address => microzig.fx.after_address_sample = inject_address_and_end,
            .absent => microzig.fx.after_address_sample = inject_close_address,
        }
        if (end == .before_disabled or end == .between_reads)
            microzig.fx.after_address_sample = reveal_matrix_address;
        return;
    }
    const address_only: *const fn () void = switch (row) {
        .sender_ack, .response => reveal_matrix_address,
        else => inject_close_address,
    };
    const address_and_end: *const fn () void = switch (row) {
        .sender_ack, .response => reveal_matrix_frame,
        .slot => if (end == .before_disabled) raise_test_end else inject_address_and_end,
        else => inject_address_and_end,
    };
    switch (end) {
        .before_disabled => microzig.fx.on_disabled_read = address_and_end,
        .between_reads => microzig.fx.on_address_read = address_and_end,
        .after_address => {
            microzig.fx.on_address_read = address_only;
            microzig.fx.after_address_sample = if (row == .sender_ack or row == .response) reveal_matrix_end else raise_test_end;
        },
        .absent => unreachable,
    }
}

fn invoke_matrix_close(row: MatrixClose, self: *Radio, iface: Interface, early: bool, lost: bool) !void {
    switch (row) {
        .configure_rx, .configure_backoff => {
            var config = self.rx_settings.current().config;
            config.rx_on_when_idle = false;
            try self.configure(config);
            try std.testing.expect(service_test_radio());
        },
        .policy_rx, .policy_backoff => {
            try iface.set_rx_on_when_idle(false);
            try std.testing.expect(service_test_radio());
        },
        .slot, .housekeeping, .response, .sender_ack, .fault => try std.testing.expect(service_test_timer()),
        .buffer_restore => {
            if (lost) {
                try std.testing.expect(Dispatch.poll(self, .preserve_fault) == null);
            } else {
                try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
            }
        },
        .tx, .ed, .cca => try submit_test_operation(iface, row.operation()),
        .sleep => {
            const result = iface.sleep();
            if (lost) try std.testing.expectError(error.Aborted, result) else try result;
        },
        .retune => {
            const result = iface.receive(11);
            if (lost) try std.testing.expectError(error.Aborted, result) else try result;
        },
        .disable => {
            const result = iface.disable();
            if (lost) try std.testing.expectError(error.HardwareFault, result) else try result;
        },
        .deinit => {
            const result = self.deinit();
            if (lost) {
                try std.testing.expectError(error.HardwareFault, result);
            } else if (early) {
                try std.testing.expectError(error.Busy, result);
            } else {
                try result;
            }
        },
    }
}

fn expect_matrix_continuation(row: MatrixClose, self: *Radio, early: bool, lost: bool) !void {
    const enabled = !lost and row != .disable and row != .deinit and row != .fault;
    try std.testing.expectEqual(enabled, self.enabled);
    try std.testing.expectEqual(if (row == .deinit and !lost and !early) null else self, owner);
    if (!enabled) {
        try std.testing.expectEqual(Phase.off, self.phase);
        try std.testing.expectEqual(Operation.idle, self.operation);
        try std.testing.expect(self.deadline == null and !self.housekeeping);
        try std.testing.expect(self.temp_deadline == null);
        try std.testing.expectEqual(@as(u8, if (row == .response) 11 else 25), self.receive_intent.channel);
        return;
    }
    const phase: Phase = switch (row) {
        .configure_rx, .policy_rx, .sender_ack, .sleep => .off,
        .configure_backoff, .policy_backoff => .backoff,
        .slot => if (early) .backoff else .tx_cca,
        .housekeeping, .response, .buffer_restore, .retune => .rx,
        .tx => .tx,
        .ed => .ed,
        .cca => .cca,
        else => unreachable,
    };
    const channel: u8 = if (row == .response or row == .retune) 11 else 25;
    const operation = if (row == .sender_ack) Operation.idle else row.operation();
    try std.testing.expectEqual(operation, self.operation);
    try std.testing.expectEqual(phase, self.phase);
    try std.testing.expectEqual(channel_frequency(channel), radio.FREQUENCY.read().FREQUENCY);
    try std.testing.expectEqual(@as(?PollResponse, null), self.poll_response);
    const state: @TypeOf(radio.STATE.read().STATE) = switch (phase) {
        .off => .Disabled,
        .tx => .TxRu,
        .rx, .cca, .ed, .tx_cca => .RxRu,
        .backoff => if (row == .slot) .RxRu else .Disabled,
        else => unreachable,
    };
    try std.testing.expectEqual(state, radio.STATE.read().STATE);
    if (phase == .backoff) {
        if (row == .slot) {
            try std.testing.expectEqual(@as(u8, 1), self.tx.backoffs);
            try std.testing.expect(self.backoff_tick.? != 2000);
        } else {
            try std.testing.expectEqual(@as(?u32, 2000), self.backoff_tick);
            try std.testing.expect(!self.backoff_listening);
        }
        try std.testing.expectEqual(self.backoff_tick, self.deadline);
        try std.testing.expectEqual(self.deadline.?, timer.CC[deadline_cc].raw);
    } else {
        try std.testing.expect(self.backoff_tick == null and self.deadline == null);
    }
    try std.testing.expectEqual(phase == .rx, self.housekeeping);
    if (phase == .rx) {
        try std.testing.expect(self.rx_reserved);
        try std.testing.expectEqual(microzig.fx.tick +% (1 << 31), timer.CC[deadline_cc].raw);
        try std.testing.expect(timer.INTENSET.read().COMPARE1 == .Enabled);
    }
}

fn replay_matrix_close(row: MatrixClose, address: MatrixAddress, end: MatrixEnd, lost: bool, timing: MatrixTiming, ack_requested: bool) !void {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    if (row.backoff()) {
        try start_test_backoff(&self, iface, 2000);
    } else switch (row) {
        .response => {
            self.receive_intent.channel = 11;
            self.record_receive();
            self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
            self.begin_disabled(.rx);
            microzig.Fixture.dispatch_ready_rx();
        },
        .sender_ack => {
            try start_test_sender_ack(iface, &test_ack_request, false);
            microzig.Fixture.dispatch_ready_rx();
        },
        else => {
            if (row == .buffer_restore) {
                for (0..event_capacity) |_| self.enqueue(.{ .rx_error = .aborted });
            }
            if (row == .configure_rx or row == .policy_rx or row == .housekeeping) try iface.set_rx_on_when_idle(true);
            try iface.receive(25);
            microzig.Fixture.dispatch_ready_rx();
        },
    }
    var request = test_ack_request;
    request[2] = 0x85;
    const packet: []const u8 = if (row == .sender_ack) &.{ 0x02, 0, 1 } else if (ack_requested) &request else &test_unicast;
    test_frame(&self, packet);
    if (row.backoff()) _ = seed_test_backoff(&self);
    microzig.fx.timer_step = 0;
    const timed = row == .response or row == .sender_ack;
    const captured_early = timed and ((address == .before and timing == .normal) or timing == .timely_hidden);
    switch (row) {
        .slot, .housekeeping, .response, .sender_ack => {
            const cutoff = timer.CC[deadline_cc].raw;
            if (row == .slot and address == .before and end == .before_disabled) {
                microzig.Fixture.advance(cutoff -% 1);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                try std.testing.expect(service_test_radio());
                try std.testing.expect(self.address_established);
            }
            if (captured_early) {
                const saved_end = cutoff -% 1;
                const from_address = phy.sfd_to_frame_end_us(@intCast(packet.len + Interface.fcs_len)) + phy.rx_end_delay_us;
                const completions = microzig.fx.disable_completions;
                microzig.fx.lose_disabled_event = lost;
                microzig.Fixture.hold_latch(&radio.EVENTS_ADDRESS);
                microzig.Fixture.hold_latch(&radio.EVENTS_END);
                microzig.Fixture.hold_latch(&radio.EVENTS_DISABLED);
                microzig.Fixture.advance(saved_end -% from_address);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                microzig.Fixture.advance(saved_end);
                microzig.Fixture.raise(&radio.EVENTS_END);
                try std.testing.expectEqual(completions + 1, microzig.fx.disable_completions);
                try std.testing.expectEqual(@as(?u32, saved_end), microzig.fx.disable_completed_at);
                try std.testing.expectEqual(saved_end, timer.CC[tx_sfd_cc].raw);
                try std.testing.expectEqual(saved_end -% from_address, timer.CC[end_cc].raw);
                try std.testing.expect(radio.EVENTS_ADDRESS.raw == 0 and radio.EVENTS_END.raw == 0 and
                    radio.EVENTS_DISABLED.raw == 0);
            }
            microzig.Fixture.advance(cutoff);
        },
        .fault => {
            _ = iface.now_us();
            microzig.Fixture.set_rtc(self.progress_rtc +% 80);
            microzig.fx.rtc_step = 1;
            microzig.Fixture.raise(&timer.EVENTS_COMPARE[temperature_cc]);
        },
        else => {},
    }
    const early = address == .before and timing != .at_cutoff;
    const disabled_samples = microzig.fx.disabled_samples;
    const address_samples = microzig.fx.address_samples;
    const writes = EnableWrites.snapshot();
    microzig.fx.lose_disabled_event = lost;
    arm_matrix_injection(row, address, end, timing);
    // A timestamp at the timed cutoff is ineligible even at read (1).
    if (timing == .at_cutoff) microzig.fx.on_disabled_read = inject_address_and_end;

    const ack_sent = ack_requested and !lost;
    const completions_at_commit = microzig.fx.disable_completions;
    try invoke_matrix_close(row, &self, iface, early, lost);
    try expect_radio_drained();
    if (lost or row == .fault) try writes.expect_delta(0, 0);
    if (captured_early) {
        try std.testing.expectEqual(completions_at_commit, microzig.fx.disable_completions);
    }
    try std.testing.expectEqual(disabled_samples + 1, microzig.fx.disabled_samples);
    try std.testing.expectEqual(address_samples + @as(usize, if (row == .buffer_restore) 0 else 1), microzig.fx.address_samples);
    try std.testing.expect(microzig.fx.on_disabled_read == null);
    try std.testing.expect(microzig.fx.on_address_read == null);
    try std.testing.expect(microzig.fx.after_address_sample == null);

    if (ack_sent) {
        try std.testing.expectEqual(Phase.auto_ack, self.phase);
        try std.testing.expectEqual(packet[2], self.packet[3]);
        try start_test_ack_on_air(timer.CC[ack_launch_cc].raw -% phy.ack_txen_us);
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        try std.testing.expect(service_test_radio());
    }

    if (self.rx_replacement != null) try std.testing.expect(service_test_radio());
    try expect_matrix_continuation(row, &self, early, lost);
    if (lost or row == .fault) {
        const expected: Interface.Fault = if (row == .fault)
            .{ .reason = .clock_stalled, .count = if (lost) 2 else 1 }
        else
            .{ .reason = .radio_timeout };
        try std.testing.expectEqual(expected, iface.poll().?.fault);
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
    }
    if (early and row != .sender_ack) {
        const event = iface.poll().?;
        if (lost or row.p3()) {
            try std.testing.expectEqual(Interface.RxError.aborted, event.rx_error);
        } else {
            try std.testing.expectEqualSlices(u8, packet, event.rx.bytes);
            try std.testing.expectEqual(ack_sent, event.rx.ack_sent);
        }
    }

    const operation = row.operation();
    const clear_slot = row == .slot and !early and !lost;
    if (row == .sender_ack) {
        const done = iface.poll().?.tx_done;
        if (early and !lost) {
            try std.testing.expectEqual(Interface.TxStatus.acked, done.status);
            const ack = done.ack.?;
            try std.testing.expectEqualSlices(u8, packet, ack.bytes);
            try std.testing.expectEqual(@as(u8, 25), ack.channel);
            try std.testing.expect(ack.fcs_ok and ack.timestamp_us != null);
        } else {
            try std.testing.expectEqual(Interface.TxStatus.no_ack, done.status);
            try std.testing.expect(done.ack == null);
        }
    } else if (operation != .idle) {
        if (clear_slot) {
            try std.testing.expectEqual(@as(u8, 0), self.tx.backoffs);
            try std.testing.expectEqual(@as(usize, 0), microzig.fx.cca_starts);
            microzig.Fixture.dispatch_ready_rx();
            try std.testing.expectEqual(@as(usize, 1), microzig.fx.cca_starts);
            microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
            try complete_test_operation(iface, operation);
            try std.testing.expectEqual(@as(usize, 1), microzig.fx.cca_starts);
        } else if (lost or row.backoff()) {
            if (!lost) try iface.disable();
            try expect_aborted_operation(iface, operation);
        } else {
            try complete_test_operation(iface, operation);
        }
    } else if (row == .buffer_restore) {
        const queued = if (lost) event_capacity else event_capacity - 1;
        for (0..queued) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
        try expect_overrun(iface);
        try std.testing.expectEqual(!lost, self.rx_reserved);
    }
    const foreground_starts: usize = @intFromBool(row == .sender_ack or (row == .tx and !lost) or clear_slot);
    try std.testing.expectEqual(foreground_starts + @intFromBool(ack_sent), microzig.fx.tx_starts);
    try expect_radio_drained();
    try std.testing.expect(iface.poll() == null);
}

fn replay_matrix_fault_takeover(lost: bool) !void {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_rx_on_when_idle(true);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    microzig.fx.on_address_read = inject_close_address;
    try iface.energy_scan(25, 128);
    try std.testing.expect(self.close.?.owned);
    const disables = microzig.fx.disabled_samples;
    const addresses = microzig.fx.address_samples;
    microzig.fx.timer_step = 0;
    _ = iface.now_us();
    microzig.Fixture.set_rtc(self.progress_rtc +% 80);
    microzig.fx.rtc_step = 1;
    const writes = EnableWrites.snapshot();
    microzig.fx.lose_disabled_event = lost;
    microzig.Fixture.raise(&radio.EVENTS_END);
    microzig.Fixture.raise(&timer.EVENTS_COMPARE[temperature_cc]);
    try std.testing.expect(service_test_timer());
    try writes.expect_delta(0, 0);
    try std.testing.expectEqual(disables, microzig.fx.disabled_samples);
    try std.testing.expectEqual(addresses, microzig.fx.address_samples);
    try std.testing.expectEqual(Interface.Fault{
        .reason = .clock_stalled,
        .count = if (lost) 2 else 1,
    }, iface.poll().?.fault);
    try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try expect_aborted_operation(iface, .ed);
    try std.testing.expect(iface.poll() == null);
    try std.testing.expect(!service_test_radio());
}

test "shared close boundary matrix keeps exactly one disposition across every close kind" {
    var excluded = std.EnumArray(MatrixExclusion, usize).initFill(0);
    for (std.enums.values(MatrixClose)) |row| {
        for (std.enums.values(MatrixAddress)) |address| {
            for (std.enums.values(MatrixEnd)) |end| {
                if (matrix_exclusion(row, address, end)) |reason| {
                    excluded.getPtr(reason).* += 1;
                    continue;
                }
                for ([_]bool{ false, true }) |lost| {
                    errdefer std.debug.print("close matrix {s} ADDRESS={s} END={s} loss={}\n", .{ @tagName(row), @tagName(address), @tagName(end), lost });
                    try replay_matrix_close(row, address, end, lost, .normal, false);
                    if (address == .before and !row.p3() and row != .sender_ack) {
                        try replay_matrix_close(row, address, end, lost, .normal, true);
                    }
                }
            }
        }
    }
    // Mark all inapplicable combinations explicitly, including buffer-missing
    // RX, which has neither an ADDRESS owner nor an END shortcut.
    try std.testing.expectEqual(@as(usize, 11), excluded.get(.no_packet_arm));
    try std.testing.expectEqual(@as(usize, 64), excluded.get(.absent_address_control));
    try std.testing.expectEqual(@as(usize, 16), excluded.get(.distinct_stop_control));
    for ([_]MatrixClose{ .response, .sender_ack }) |row| {
        for ([_]bool{ false, true }) |lost| {
            try replay_matrix_close(row, .before, .before_disabled, lost, .at_cutoff, false);
            for ([_]MatrixEnd{ .before_disabled, .between_reads }) |end| {
                try replay_matrix_close(row, .after, end, lost, .timely_hidden, false);
            }
        }
    }
    for ([_]bool{ false, true }) |lost| try replay_matrix_fault_takeover(lost);
}

fn lose_phyend_shortcut_on_revocation() void {
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
}

fn hide_end_shortcut_on_revocation() void {
    microzig.Fixture.hold_latch(&radio.EVENTS_END);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_END);
    std.debug.assert(radio.STATE.read().STATE == .Disabled);
    std.debug.assert(radio.EVENTS_END.raw == 0 and radio.EVENTS_DISABLED.raw == 0);
}

test "hidden END and lost DISABLED fault even after RX state reaches Disabled" {
    for ([_]Operation{ .tx, .ed, .cca, .idle }) |operation| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, &test_unicast);
        const rx_enables = microzig.fx.rxen_writes;
        const tx_enables = microzig.fx.txen_writes;
        const completions = microzig.fx.disable_completions;
        microzig.fx.lose_disabled_event = true;
        microzig.fx.before_shorts_write = hide_end_shortcut_on_revocation;
        if (operation == .idle) {
            try std.testing.expectError(error.Aborted, iface.sleep());
        } else {
            try submit_test_operation(iface, operation);
        }
        try std.testing.expect(microzig.fx.before_shorts_write == null);
        try std.testing.expectEqual(completions + 1, microzig.fx.disable_completions);
        try std.testing.expectEqual(rx_enables, microzig.fx.rxen_writes);
        try std.testing.expectEqual(tx_enables, microzig.fx.txen_writes);
        try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
        if (operation != .idle) try expect_aborted_operation(iface, operation);
        try std.testing.expect(iface.poll() == null);
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
    }
}

fn hide_owned_end() void {
    microzig.Fixture.hold_latch(&radio.EVENTS_END);
    microzig.Fixture.raise(&radio.EVENTS_END);
    std.debug.assert(radio.EVENTS_END.raw == 0 and radio.EVENTS_DISABLED.raw == 0);
}

test "owned handoffs verify lost DISABLED at commitment or at the retained close deadline" {
    for ([_]Operation{ .tx, .ed, .cca }) |operation| {
        for ([_]bool{ true, false }) |at_commit| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            try iface.receive(25);
            microzig.Fixture.dispatch_ready_rx();
            test_frame(&self, &test_unicast);
            microzig.fx.timer_step = 0;
            const completions = microzig.fx.disable_completions;
            const rx_enables = microzig.fx.rxen_writes;
            const tx_enables = microzig.fx.txen_writes;
            const disabled_samples = microzig.fx.disabled_samples;
            const address_samples = microzig.fx.address_samples;
            microzig.fx.lose_disabled_event = true;
            microzig.fx.on_address_read = inject_close_address;
            if (at_commit) microzig.fx.after_address_sample = hide_owned_end;
            try submit_test_operation(iface, operation);

            if (!at_commit) {
                try std.testing.expect(self.close.?.owned);
                const watchdog = self.close.?.watchdog.?;
                try std.testing.expectEqual(microzig.fx.tick +% retained_close_us, watchdog);
                try std.testing.expect(timer.INTENSET.read().COMPARE0 == .Enabled);
                try expect_radio_drained();
                hide_owned_end();
                // Neither source can wake RADIO. The close timer was armed
                // while the frame was still on air.
                try std.testing.expect(!service_test_radio());
                microzig.Fixture.advance(watchdog -% 1);
                try std.testing.expect(!service_test_timer());
                microzig.Fixture.advance(watchdog);
                try std.testing.expect(service_test_timer());
            }
            try std.testing.expectEqual(completions + 1, microzig.fx.disable_completions);
            try std.testing.expectEqual(rx_enables, microzig.fx.rxen_writes);
            try std.testing.expectEqual(tx_enables, microzig.fx.txen_writes);
            try std.testing.expectEqual(disabled_samples + 1, microzig.fx.disabled_samples);
            try std.testing.expectEqual(address_samples + 1, microzig.fx.address_samples);
            try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
            try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
            try expect_aborted_operation(iface, operation);
            try std.testing.expect(iface.poll() == null);
            try std.testing.expectEqual(Interface.State.disabled, iface.state());
        }
    }
}

test "radio fixture ignores enable and START tasks during active RX" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &test_unicast);
    const rx_enables = microzig.fx.rx_enables;
    const tx_enables = microzig.fx.tx_enables;
    const starts = microzig.fx.start;
    microzig.Fixture.inject_invalid_packet_tasks();
    try std.testing.expectEqual(rx_enables, microzig.fx.rx_enables);
    try std.testing.expectEqual(tx_enables, microzig.fx.tx_enables);
    try std.testing.expectEqual(starts, microzig.fx.start);
    try std.testing.expectEqual(.Rx, radio.STATE.read().STATE);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
    try std.testing.expect(iface.poll() == null);
}

test "hidden ACK PHYEND and lost DISABLED fault after a PPI-launched ramp" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    const writes = EnableWrites.snapshot();
    try start_test_immediate_ack(iface, &self, .tx);
    microzig.fx.lose_disabled_event = true;
    microzig.Fixture.hold_latch(&radio.EVENTS_PHYEND);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    timer3.clear_compare(ack_launch_cc);
    try std.testing.expectEqual(.Disabled, radio.STATE.read().STATE);
    try std.testing.expect(radio.EVENTS_PHYEND.raw == 0 and radio.EVENTS_DISABLED.raw == 0);

    try std.testing.expectError(error.Aborted, iface.sleep());
    try writes.expect_delta(0, 1);
    try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
    try std.testing.expect(!iface.poll().?.rx.ack_sent);
    try expect_aborted_operation(iface, .tx);
    try std.testing.expect(iface.poll() == null);
}

fn match_revoked_ack_compare() void {
    const enabled = ack_launch.enabled();
    const enables = microzig.fx.tx_enables;
    microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
    std.debug.assert(timer3.compare_pending(ack_launch_cc));
    std.debug.assert(microzig.fx.tx_enables == enables + @intFromBool(enabled));
}

fn complete_revoked_ack_without_disabled() void {
    match_revoked_ack_compare();
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    microzig.Fixture.hold_latch(&radio.EVENTS_PHYEND);
    microzig.fx.lose_disabled_event = true;
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    timer3.clear_compare(ack_launch_cc);
    std.debug.assert(radio.EVENTS_TXREADY.raw != 0 and radio.EVENTS_PHYEND.raw == 0);
    std.debug.assert(radio.EVENTS_DISABLED.raw == 0);
}

test "Sleep quarantines a stuck ACK launch route without releasing its storage" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    _ = try arm_test_immediate_ack(iface, &self, .tx);
    try std.testing.expectEqual(.Disabled, radio.STATE.read().STATE);
    try std.testing.expect(ack_launch.enabled());
    const launch = timer.CC[ack_launch_cc].raw;
    const packet = self.packet[0..4].*;
    const writes = EnableWrites.snapshot();
    const packetptr = microzig.fx.packetptr_writes;
    microzig.fx.ppi_disable_stuck = @backingInt(ack_launch);

    try std.testing.expectError(error.Aborted, iface.sleep());
    try std.testing.expect(self.quarantined and ack_launch.enabled());
    try std.testing.expect(!microzig.fx.timer_running);
    try std.testing.expectEqual(@as(u32, 0), radio.POWER.raw);
    try std.testing.expectEqual(launch, timer.CC[ack_launch_cc].raw);
    try std.testing.expectEqual(packetptr, microzig.fx.packetptr_writes);
    try std.testing.expectEqual(packet, self.packet[0..4].*);
    microzig.Fixture.advance(launch +% 1);
    try writes.expect_delta(0, 0);
    try std.testing.expect(!service_test_radio() and !service_test_timer());
    try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
    try std.testing.expect(!iface.poll().?.rx.ack_sent);
    try expect_aborted_operation(iface, .tx);
    try std.testing.expect(iface.poll() == null);
    try std.testing.expectError(error.HardwareFault, iface.enable());
    try std.testing.expectError(error.HardwareFault, self.deinit());
}

test "stuck capture routes preserve accepted RX through ACK setup failure" {
    for ([_]ppi.Channel{ tx_sfd_capture, end_capture }) |route| {
        for ([_]enum { ordinary, response, backoff, retained }{ .ordinary, .response, .backoff, .retained }) |origin| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            switch (origin) {
                .ordinary, .retained => {
                    try iface.set_rx_on_when_idle(true);
                    microzig.Fixture.dispatch_ready_rx();
                },
                .response => {
                    self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
                    self.begin_disabled(.rx);
                    microzig.Fixture.dispatch_ready_rx();
                },
                .backoff => try start_test_backoff(&self, iface, 2000),
            }
            test_frame(&self, &test_ack_request);
            if (origin == .retained) {
                microzig.fx.on_address_read = inject_close_address;
                try iface.energy_scan(25, 128);
                try std.testing.expectEqual(Phase.stopping, self.phase);
            } else {
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            }
            microzig.Fixture.raise(&radio.EVENTS_END);
            const cc3 = timer.CC[tx_sfd_cc].raw;
            const cc4 = timer.CC[end_cc].raw;
            const writes = EnableWrites.snapshot();
            const packetptr = microzig.fx.packetptr_writes;
            microzig.fx.ppi_disable_stuck = @backingInt(route);

            try std.testing.expect(service_test_radio());
            try std.testing.expect(self.quarantined and route.enabled());
            try writes.expect_delta(0, 0);
            try std.testing.expectEqual(packetptr, microzig.fx.packetptr_writes);
            try std.testing.expectEqual(cc3, timer.CC[tx_sfd_cc].raw);
            try std.testing.expectEqual(cc4, timer.CC[end_cc].raw);
            try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
            const frame = iface.poll().?.rx;
            try std.testing.expectEqualSlices(u8, &test_ack_request, frame.bytes);
            try std.testing.expect(frame.timestamp_us == null and !frame.ack_sent and !frame.acked_with_frame_pending);
            if (origin == .backoff) try expect_aborted_operation(iface, .tx);
            if (origin == .retained) try expect_aborted_operation(iface, .ed);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "retained close does not reuse CC0 when capture revocation fails" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    const capture = timer.CC[ack_launch_cc].raw;
    const writes = EnableWrites.snapshot();
    microzig.fx.ppi_disable_stuck = @backingInt(ack_launch);
    microzig.fx.on_address_read = inject_close_address;
    try std.testing.expectError(error.Aborted, iface.energy_scan(25, 128));
    try std.testing.expect(self.quarantined);
    try std.testing.expectEqual(capture, timer.CC[ack_launch_cc].raw);
    try writes.expect_delta(0, 0);
    try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
    try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try std.testing.expect(iface.poll() == null);
}

test "TX start first observed in a failed completion dispatch is untimed" {
    for ([_]bool{ false, true }) |via_cca| {
        for ([_]bool{ false, true }) |address| {
            for ([_]bool{ false, true }) |lost_disabled| {
                var self: Radio = undefined;
                defer owner = null;
                const iface = try init_test_radio(&self);
                try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .csma_ca = via_cca, .max_csma_backoffs = 0 });
                if (via_cca) {
                    microzig.Fixture.dispatch_ready_rx();
                    microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
                    try std.testing.expect(service_test_radio());
                }
                microzig.Fixture.raise(&radio.EVENTS_TXREADY);
                try std.testing.expect(service_test_radio());
                try std.testing.expectEqual(@as(usize, 1), microzig.fx.start);
                microzig.Fixture.advance(1000);
                if (address) microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                microzig.Fixture.advance(1500);
                microzig.fx.lose_disabled_event = lost_disabled;
                if (!lost_disabled) microzig.fx.ppi_disable_stuck = @backingInt(tx_sfd_capture);
                const writes = EnableWrites.snapshot();
                microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                try std.testing.expect(service_test_radio());
                try writes.expect_delta(0, 0);
                const reason: Interface.FaultReason = if (lost_disabled) .radio_timeout else .producer_revocation;
                try std.testing.expectEqual(Interface.Fault{ .reason = reason }, iface.poll().?.fault);
                try std.testing.expect(iface.poll().?.tx_started.timestamp_us == null);
                const terminal = iface.poll().?.tx_done;
                try std.testing.expect(terminal.status == .aborted and terminal.timestamp_us == null);
                try std.testing.expect(iface.poll() == null);
            }
        }
    }
}

fn complete_measurement_during_wait() void {
    const self = owner.?;
    std.debug.assert(self.measurement_result != null and self.queued == 0);
    const interrupts = radio.INTENSET.read();
    std.debug.assert(interrupts.EDEND != .Enabled and interrupts.CCAIDLE != .Enabled and interrupts.CCABUSY != .Enabled);
    std.debug.assert(radio.EVENTS_DISABLED.raw == 0);
    if (self.phase == .ed) radio.EDSAMPLE.write(.{ .EDLVL = replacement_ed_sample });
    microzig.Fixture.complete_shortcut();
}

fn defer_measurement_until_wait() void {
    microzig.fx.on_radio_state_read = complete_measurement_during_wait;
}

fn complete_tx_busy_during_wait() void {
    const self = owner.?;
    std.debug.assert(self.tx.backoffs == 1 and !self.measurement_result.?.cca);
    std.debug.assert(radio.INTENSET.read().CCABUSY != .Enabled);
    std.debug.assert(radio.EVENTS_DISABLED.raw == 0 and self.queued == 0);
    microzig.Fixture.advance(microzig.fx.jump_tick);
    microzig.Fixture.complete_shortcut();
}

fn defer_tx_busy_until_wait() void {
    microzig.fx.on_radio_state_read = complete_tx_busy_during_wait;
}

test "TX CCABUSY keeps its busy decision through delayed DISABLED" {
    for ([_]bool{ false, true }) |exhausted| {
        for ([_]bool{ false, true }) |timer_first| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            microzig.fx.timer_step = 0;
            _ = seed_test_backoff(&self);
            try iface.transmit(&.{
                .bytes = &test_unicast,
                .channel = 25,
                .max_csma_backoffs = if (exhausted) 0 else 1,
            });
            if (!exhausted) {
                try std.testing.expectEqual(Phase.backoff, self.phase);
                microzig.Fixture.advance(self.backoff_tick.?);
                try std.testing.expect(service_test_timer());
            }
            try std.testing.expectEqual(Phase.tx_cca, self.phase);
            microzig.Fixture.dispatch_ready_rx();
            try std.testing.expect(service_test_radio());
            try expect_radio_drained();

            // Predict a nonzero retry from the busy decision tick. The
            // wait advances time, so redrawing after DISABLED would differ.
            _ = seed_test_backoff(&self);
            var preview = self.random;
            const be = @min(self.tx.be + 1, self.rx_settings.current().config.max_be);
            const mask: u8 = @intCast((@as(u16, 1) << be) - 1);
            const delay = @as(u32, preview.random().int(u8) & mask) * backoff_us;
            try std.testing.expect(delay > 17);
            const decision_tick = microzig.fx.tick + 20;
            microzig.Fixture.advance(decision_tick);
            const retry_tick = decision_tick + delay;
            const completions = microzig.fx.disable_completions;
            const writes = EnableWrites.snapshot();
            microzig.fx.jump_tick = decision_tick + 17;
            microzig.fx.defer_shortcut_disabled = true;
            microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
            microzig.fx.on_radio_state_read = defer_tx_busy_until_wait;

            const irq = @backingInt(microzig.cpu.Interrupt.RADIO);
            try std.testing.expect(microzig.fx.pending[irq]);
            if (timer_first) {
                microzig.cpu.interrupt.set_pending(.TIMER3);
                try std.testing.expect(service_test_timer());
            } else {
                _ = iface.now_us();
            }
            try std.testing.expect(microzig.fx.on_radio_state_read == null);
            try std.testing.expectEqual(decision_tick + 17, microzig.fx.disable_completed_at);
            try std.testing.expectEqual(completions + 1, microzig.fx.disable_completions);
            try std.testing.expectEqual(@as(u8, 1), self.tx.backoffs);
            try std.testing.expectEqual(@as(usize, @intFromBool(exhausted)), self.queued);

            try std.testing.expect(microzig.fx.pending[irq]);
            try std.testing.expect(service_test_radio());
            try std.testing.expect(!service_test_radio());
            try std.testing.expectEqual(completions + 1, microzig.fx.disable_completions);
            try std.testing.expectEqual(@as(u8, 1), self.tx.backoffs);
            try writes.expect_delta(0, 0);
            if (exhausted) {
                try std.testing.expect(self.backoff_tick == null and self.deadline == null);
                try std.testing.expectEqual(Interface.TxStatus.channel_access_failure, iface.poll().?.tx_done.status);
            } else {
                try std.testing.expectEqual(Phase.backoff, self.phase);
                try std.testing.expectEqual(@as(?u32, retry_tick), self.backoff_tick);
                try std.testing.expectEqual(@as(?u32, retry_tick), self.deadline);
                try std.testing.expectEqual(retry_tick, timer.CC[deadline_cc].raw);
            }
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "ED and standalone CCA resolve DISABLED within one bounded dispatch" {
    for ([_]enum { ed, clear, busy }{ .ed, .clear, .busy }) |source| {
        for ([_]bool{ false, true }) |timer_first| {
            for ([_]bool{ false, true }) |lost| {
                var self: Radio = undefined;
                defer owner = null;
                const iface = try init_test_radio(&self);
                if (source == .ed) try iface.energy_scan(25, 128) else try iface.cca();
                microzig.Fixture.dispatch_ready_rx();
                try std.testing.expect(service_test_radio());
                try expect_radio_drained();

                const writes = EnableWrites.snapshot();
                const completions = microzig.fx.disable_completions;
                microzig.fx.lose_disabled_event = lost;
                if (!lost) {
                    microzig.fx.defer_shortcut_disabled = true;
                    if (source == .clear) {
                        // The first STATE read precedes software DISABLE.
                        microzig.fx.on_disable = defer_measurement_until_wait;
                    } else {
                        // Skip the preliminary STATE read in quiescence.
                        microzig.fx.on_radio_state_read = defer_measurement_until_wait;
                    }
                }
                const expected_ed = level_dbm(correct_level(delayed_ed_sample, self.adjustment));
                switch (source) {
                    .ed => {
                        radio.EDSAMPLE.write(.{ .EDLVL = delayed_ed_sample });
                        microzig.Fixture.raise(&radio.EVENTS_EDEND);
                    },
                    .clear => microzig.Fixture.raise(&radio.EVENTS_CCAIDLE),
                    .busy => microzig.Fixture.raise(&radio.EVENTS_CCABUSY),
                }
                const radio_irq = @backingInt(microzig.cpu.Interrupt.RADIO);
                try std.testing.expect(microzig.fx.pending[radio_irq]);
                if (timer_first) {
                    microzig.cpu.interrupt.set_pending(.TIMER3);
                    try std.testing.expect(service_test_timer());
                } else {
                    _ = iface.now_us();
                }
                try writes.expect_delta(0, 0);
                try std.testing.expectEqual(completions + 1, microzig.fx.disable_completions);
                try std.testing.expect(microzig.fx.on_radio_state_read == null and microzig.fx.on_disable == null);
                try std.testing.expectEqual(@as(usize, 1), self.queued);
                // The originating RADIO vector was pending before settlement.
                // Successful settlement drains it harmlessly. Fault teardown
                // clears and isolates it before publication.
                try std.testing.expectEqual(!lost, microzig.fx.pending[radio_irq]);
                try std.testing.expectEqual(!lost, service_test_radio());
                try std.testing.expectEqual(@as(usize, 1), self.queued);
                if (lost) {
                    try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
                    try expect_aborted_operation(iface, if (source == .ed) .ed else .cca);
                } else if (source == .ed) {
                    try std.testing.expectEqual(@as(u8, replacement_ed_sample), radio.EDSAMPLE.read().EDLVL);
                    try std.testing.expectEqual(expected_ed, iface.poll().?.energy_scan_done);
                } else {
                    try std.testing.expectEqual(source == .clear, try iface.poll().?.cca_done);
                }
                try std.testing.expect(iface.poll() == null);
            }
        }
    }
}

test "normal TX and measurement terminals wait for verified retirement" {
    for ([_]enum { tx, busy_tx, sender_ack, ed, cca }{ .tx, .busy_tx, .sender_ack, .ed, .cca }) |kind| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        const route = switch (kind) {
            .tx, .busy_tx, .sender_ack => tx_sfd_capture,
            .ed, .cca => ack_launch,
        };
        switch (kind) {
            .tx => {
                try start_test_tx(iface);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                microzig.Fixture.advance(microzig.fx.tick +% phy.tx_address_lead_us);
                try std.testing.expect(service_test_radio());
                try std.testing.expect(iface.poll().? == .tx_started);
            },
            .busy_tx => {
                try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .max_csma_backoffs = 0 });
                microzig.Fixture.dispatch_ready_rx();
            },
            .sender_ack => {
                try start_test_sender_ack(iface, &test_ack_request, false);
                microzig.Fixture.dispatch_ready_rx();
                test_frame(&self, &.{ 0x02, 0, test_ack_request[2] });
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            },
            .ed => {
                try iface.energy_scan(25, 128);
                microzig.Fixture.dispatch_ready_rx();
            },
            .cca => {
                try iface.cca();
                microzig.Fixture.dispatch_ready_rx();
            },
        }
        microzig.fx.ppi_disable_stuck = @backingInt(route);
        const writes = EnableWrites.snapshot();
        switch (kind) {
            .tx => microzig.Fixture.raise(&radio.EVENTS_PHYEND),
            .busy_tx => microzig.Fixture.raise(&radio.EVENTS_CCABUSY),
            .sender_ack => microzig.Fixture.raise(&radio.EVENTS_END),
            .ed => microzig.Fixture.raise(&radio.EVENTS_EDEND),
            .cca => microzig.Fixture.raise(&radio.EVENTS_CCAIDLE),
        }
        try std.testing.expect(service_test_radio());
        try writes.expect_delta(0, 0);
        try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
        switch (kind) {
            .tx => try expect_aborted_operation(iface, .tx),
            .busy_tx => {
                const terminal = iface.poll().?.tx_done;
                try std.testing.expectEqual(Interface.TxStatus.channel_access_failure, terminal.status);
                try std.testing.expect(terminal.timestamp_us == null and terminal.ack == null);
            },
            .sender_ack => {
                const terminal = iface.poll().?.tx_done;
                try std.testing.expectEqual(Interface.TxStatus.no_ack, terminal.status);
                try std.testing.expect(terminal.ack == null);
            },
            .ed => try expect_aborted_operation(iface, .ed),
            .cca => try expect_aborted_operation(iface, .cca),
        }
        try std.testing.expect(iface.poll() == null);
    }
}

test "failed SHORTS readback prevents a stop from reporting success" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    const writes = EnableWrites.snapshot();
    microzig.fx.shorts_stuck = true;
    try std.testing.expectError(error.Aborted, iface.sleep());
    try writes.expect_delta(0, 0);
    try std.testing.expectEqual(@as(u32, 0), radio.POWER.raw);
    try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
    try std.testing.expect(iface.poll() == null);
}

test "ACK PPI revocation distinguishes a canceled compare from a launched arm" {
    for ([_]enum { sleep, retune, disable, deinit, fault }{ .sleep, .retune, .disable, .deinit, .fault }) |stop| {
        for ([_]enum { before, after, lost }{ .before, .after, .lost }) |position| {
            errdefer std.debug.print("ACK revocation {s} {s}\n", .{ @tagName(stop), @tagName(position) });
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            try iface.receive(25);
            microzig.Fixture.dispatch_ready_rx();
            _ = try arm_test_immediate_ack(iface, &self, .idle);
            try std.testing.expectEqual(.Disabled, radio.STATE.read().STATE);
            try std.testing.expect(radio.EVENTS_RXREADY.raw == 0 and radio.EVENTS_READY.raw == 0);
            const writes = EnableWrites.snapshot();
            const disables = microzig.fx.disables;
            const completions = microzig.fx.disable_completions;
            switch (position) {
                .before => microzig.fx.before_ack_route_disable = match_revoked_ack_compare,
                .after => microzig.fx.after_ack_route_disable = match_revoked_ack_compare,
                .lost => microzig.fx.before_ack_route_disable = complete_revoked_ack_without_disabled,
            }
            const lost = position == .lost;
            switch (stop) {
                .sleep, .retune => {
                    const result = if (stop == .sleep) iface.sleep() else iface.receive(11);
                    if (lost) try std.testing.expectError(error.Aborted, result) else try result;
                },
                .disable => {
                    const result = iface.disable();
                    if (lost) try std.testing.expectError(error.HardwareFault, result) else try result;
                },
                .deinit => try std.testing.expectError(if (lost) error.HardwareFault else error.Busy, self.deinit()),
                .fault => {
                    microzig.Fixture.set_rtc(self.progress_rtc +% 80);
                    microzig.fx.rtc_step = 1;
                    microzig.Fixture.raise(&timer.EVENTS_COMPARE[temperature_cc]);
                    try std.testing.expect(service_test_timer());
                },
            }
            try std.testing.expect(microzig.fx.before_ack_route_disable == null and microzig.fx.after_ack_route_disable == null);
            try std.testing.expect(!timer3.compare_pending(ack_launch_cc));
            if (stop == .retune and !lost) {
                try std.testing.expectEqual(Phase.rx, self.phase);
                try std.testing.expectEqual(@intFromPtr(&radio.EVENTS_RXREADY), microzig.fx.routes[@backingInt(ack_launch)].event);
            } else {
                try std.testing.expect(!ack_launch.enabled());
            }
            try writes.expect_delta(@intFromBool(stop == .retune and !lost), @intFromBool(position != .after));
            try std.testing.expectEqual(disables + @intFromBool(position != .after), microzig.fx.disables);
            try std.testing.expectEqual(completions + @intFromBool(position != .after), microzig.fx.disable_completions);
            if (stop == .fault) {
                try std.testing.expectEqual(Interface.Fault{ .reason = .clock_stalled, .count = if (lost) 2 else 1 }, iface.poll().?.fault);
            } else if (lost) {
                try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
            }
            const frame = iface.poll().?.rx;
            try std.testing.expectEqualSlices(u8, &test_ack_request, frame.bytes);
            try std.testing.expect(!frame.ack_sent);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "shortcut completion lost during revocation does not issue another DISABLE" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try start_test_tx(iface);
    const writes = EnableWrites.snapshot();
    microzig.fx.lose_disabled_event = true;
    microzig.fx.before_shorts_write = lose_phyend_shortcut_on_revocation;
    const disables = microzig.fx.disables;
    try std.testing.expectError(error.Aborted, iface.sleep());
    try writes.expect_delta(0, 0);
    try std.testing.expectEqual(disables + 1, microzig.fx.disables);
    try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
    try std.testing.expect(iface.poll().? == .tx_started);
    try expect_aborted_operation(iface, .tx);
    try std.testing.expect(iface.poll() == null);
}

test "capture reads advance hardware compares and launch a pending ACK" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    const end = 600;
    const launch = end + phy.ack_txen_us;
    self.poll_response = .{ .channel = 25, .end_deadline = launch };
    self.begin_disabled(.rx);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &test_ack_request);
    microzig.fx.timer_step = 0;
    microzig.Fixture.advance(200);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    microzig.Fixture.advance(end);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(Phase.auto_ack, self.phase);
    self.temp_deadline = launch;
    self.program_compare(temperature_cc, launch);

    microzig.Fixture.advance(launch - 1);
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_enables);
    microzig.fx.timer_step = 1;
    try std.testing.expectEqual(@as(u32, launch), Radio.counter_now());
    try std.testing.expectEqual(@as(usize, 1), microzig.fx.tx_enables);
    try std.testing.expect(timer3.compare_pending(ack_launch_cc));
    try std.testing.expect(timer3.compare_pending(deadline_cc));
    try std.testing.expect(timer3.compare_pending(temperature_cc));
    try std.testing.expect(microzig.fx.pending[@backingInt(microzig.cpu.Interrupt.TIMER3)]);
    microzig.fx.timer_step = 0;
    try std.testing.expect(service_test_timer());
    try std.testing.expect(self.poll_response == null);
    try std.testing.expectEqual(@as(?u32, launch + temperature_sample_us), self.temp_deadline);
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expectEqual(@as(usize, 1), microzig.fx.tx_starts);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
    try std.testing.expect(iface.poll().?.rx.ack_sent);
    try std.testing.expect(iface.poll() == null);
}

test "END capture stays available through synchronous DISABLED wait or faults once" {
    for ([_]bool{ false, true }) |publish_capture| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, &test_unicast);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_radio());
        microzig.fx.end_capture_stalls = true;
        microzig.fx.defer_shortcut_disabled = true;
        microzig.Fixture.raise(&radio.EVENTS_END);
        if (publish_capture) {
            microzig.fx.delayed_capture = .{
                .cc = tx_sfd_cc,
                .route = @backingInt(tx_sfd_capture),
                .tick = microzig.fx.tick,
            };
        }
        const completions = microzig.fx.disable_completions;
        microzig.fx.on_radio_state_read = complete_masked_rx;
        try std.testing.expect(service_test_radio());
        try std.testing.expectEqual(completions + 1, microzig.fx.disable_completions);
        try std.testing.expect(microzig.fx.on_radio_state_read == null and microzig.fx.delayed_capture == null);
        if (publish_capture) {
            try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
        } else {
            try std.testing.expectEqual(Interface.Fault{ .reason = .missing_capture }, iface.poll().?.fault);
            try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
        }
        try expect_radio_drained();
        try std.testing.expect(iface.poll() == null);
    }
}

test "missing CC4 during synchronous packet close preserves one RX abort" {
    for ([_]bool{ false, true }) |backoff| {
        for ([_]bool{ false, true }) |disabled_first| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            if (backoff) {
                try start_test_backoff(&self, iface, 2000);
            } else {
                try iface.receive(25);
                microzig.Fixture.dispatch_ready_rx();
            }
            test_frame(&self, &test_ack_request);
            microzig.fx.ack_capture_stalls = true;
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expectEqual(self.capture_prime -% 1, timer.CC[end_cc].raw);
            if (disabled_first) {
                microzig.Fixture.hold_latch(&radio.EVENTS_END);
            } else {
                microzig.fx.defer_shortcut_disabled = true;
                microzig.fx.on_radio_state_read = complete_masked_rx;
            }
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(service_test_radio());
            try std.testing.expect(microzig.fx.on_radio_state_read == null);
            try std.testing.expectEqual(Interface.Fault{ .reason = .missing_capture }, iface.poll().?.fault);
            try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
            if (backoff) try expect_aborted_operation(iface, .tx);
            try std.testing.expect(iface.poll() == null);
            try std.testing.expect(!service_test_radio());
        }
    }
}

test "missing CC4 at retained-stop commitment preserves the owner from either RX origin" {
    for ([_]bool{ false, true }) |backoff| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        if (backoff) {
            try start_test_backoff(&self, iface, 2000);
        } else {
            try iface.set_rx_on_when_idle(true);
            microzig.Fixture.dispatch_ready_rx();
            try iface.set_rx_on_when_idle(false);
        }
        const rxen = microzig.fx.rxen_writes;
        const txen = microzig.fx.txen_writes;
        microzig.fx.ack_capture_stalls = true;
        microzig.fx.on_address_read = inject_close_address;
        if (backoff) {
            microzig.Fixture.advance(self.backoff_tick.?);
            try std.testing.expect(service_test_timer());
        } else {
            try std.testing.expect(service_test_radio());
        }
        try std.testing.expect(microzig.fx.on_address_read == null);
        try std.testing.expectEqual(rxen, microzig.fx.rxen_writes);
        try std.testing.expectEqual(txen, microzig.fx.txen_writes);
        try std.testing.expectEqual(Interface.Fault{ .reason = .missing_capture }, iface.poll().?.fault);
        try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
        if (backoff) try expect_aborted_operation(iface, .tx);
        try std.testing.expect(iface.poll() == null);
    }
}

test "timed RX cannot establish ownership from ADDRESS with missing CC4" {
    for ([_]bool{ false, true }) |sender_ack| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        if (sender_ack) {
            try start_test_sender_ack(iface, &test_ack_request, false);
            test_frame(&self, &.{ 0x02, 0, test_ack_request[2] });
        } else {
            self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
            self.begin_disabled(.rx);
            test_frame(&self, &test_ack_request);
        }
        microzig.Fixture.dispatch_ready_rx();
        const rxen = microzig.fx.rxen_writes;
        const txen = microzig.fx.txen_writes;
        microzig.fx.ack_capture_stalls = true;
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(service_test_radio());
        try std.testing.expectEqual(rxen, microzig.fx.rxen_writes);
        try std.testing.expectEqual(txen, microzig.fx.txen_writes);
        try std.testing.expectEqual(Interface.Fault{ .reason = .missing_capture }, iface.poll().?.fault);
        if (sender_ack) {
            const terminal = iface.poll().?.tx_done;
            try std.testing.expectEqual(Interface.TxStatus.no_ack, terminal.status);
            try std.testing.expect(terminal.ack == null);
        }
        try std.testing.expect(iface.poll() == null);
    }
}

test "post-prologue CC4 failure aborts admission and RSSI without a diagnostic sample" {
    for ([_]Operation{ .tx, .ed, .cca, .idle }) |operation| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        const rxen = microzig.fx.rxen_writes;
        const txen = microzig.fx.txen_writes;
        const rssistart = microzig.fx.rssistart_writes;
        microzig.fx.ack_capture_stalls = true;
        microzig.fx.on_after_normal = inject_close_address;
        if (operation == .idle) {
            try std.testing.expectError(error.Aborted, iface.rssi());
        } else {
            try std.testing.expectError(error.Aborted, submit_test_operation(iface, operation));
        }
        try std.testing.expect(microzig.fx.on_after_normal == null);
        try std.testing.expectEqual(rxen, microzig.fx.rxen_writes);
        try std.testing.expectEqual(txen, microzig.fx.txen_writes);
        // Only the ADDRESS shortcut wrote RSSISTART.
        try std.testing.expectEqual(rssistart + 1, microzig.fx.rssistart_writes);
        try std.testing.expectEqual(Interface.Fault{ .reason = .missing_capture }, iface.poll().?.fault);
        try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
        try std.testing.expect(iface.poll() == null);
    }
}

test "missing RXREADY capture faults before diagnostic RSSISTART" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.fx.rxready_capture_stalls = true;
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(radio.EVENTS_RXREADY.raw != 0);
    try std.testing.expectEqual(self.capture_prime -% 1, timer.CC[ack_launch_cc].raw);
    try std.testing.expectError(error.Aborted, iface.rssi());
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.rssistart_writes);
    try std.testing.expectEqual(Interface.Fault{ .reason = .missing_capture }, iface.poll().?.fault);
    try std.testing.expect(iface.poll() == null);
}

fn complete_old_policy_frame() void {
    std.debug.assert(owner.?.rx_settings.current().config.rx_on_when_idle);
    complete_masked_rx();
    microzig.fx.defer_shortcut_disabled = false;
}

test "fixture enable tasks cannot consume a pending CPU STATE hook" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.fx.defer_shortcut_disabled = true;
    microzig.Fixture.raise(&radio.EVENTS_END);
    microzig.fx.on_radio_state_read = microzig.Fixture.complete_shortcut;
    const rx_enables = microzig.fx.rx_enables;
    const tx_enables = microzig.fx.tx_enables;
    const rxen_writes = microzig.fx.rxen_writes;
    const txen_writes = microzig.fx.txen_writes;
    microzig.Fixture.inject_replacement_enables();
    try std.testing.expect(microzig.fx.on_radio_state_read != null);
    try std.testing.expect(microzig.fx.shortcut_disable_pending);
    try std.testing.expectEqual(rx_enables, microzig.fx.rx_enables);
    try std.testing.expectEqual(tx_enables, microzig.fx.tx_enables);
    try std.testing.expectEqual(rxen_writes + 1, microzig.fx.rxen_writes);
    try std.testing.expectEqual(txen_writes + 1, microzig.fx.txen_writes);
    try std.testing.expect(service_test_radio());
    try std.testing.expect(microzig.fx.on_radio_state_read == null);
    try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
    try std.testing.expect(iface.poll() == null);
}

test "policy setters finish a pending END under the old settings before publishing" {
    for ([_]bool{ false, true }) |backoff| {
        for ([_]bool{ false, true }) |configure| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            if (backoff) {
                try start_test_backoff(&self, iface, 2000);
            } else {
                try iface.set_rx_on_when_idle(true);
                try iface.receive(25);
                microzig.Fixture.dispatch_ready_rx();
            }
            test_frame(&self, &test_unicast);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
            microzig.fx.defer_shortcut_disabled = true;
            microzig.Fixture.raise(&radio.EVENTS_END);
            microzig.fx.on_radio_state_read = complete_old_policy_frame;
            if (configure) {
                var config = self.rx_settings.current().config;
                config.rx_on_when_idle = false;
                config.pan_id = 0x5678;
                try self.configure(config);
                try std.testing.expectEqual(@as(u16, 0x5678), self.rx_settings.current().config.pan_id);
            } else {
                try iface.set_rx_on_when_idle(false);
            }
            try std.testing.expect(microzig.fx.on_radio_state_read == null);
            try std.testing.expect(!self.rx_settings.current().config.rx_on_when_idle);
            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(if (backoff) Phase.backoff else .off, self.phase);
            try std.testing.expectEqual(@as(?u32, if (backoff) 2000 else null), self.deadline);
            try std.testing.expect(!self.backoff_listening);
            const frame = iface.poll().?.rx;
            try std.testing.expectEqualSlices(u8, &test_unicast, frame.bytes);
            try std.testing.expect(!frame.ack_sent);
            try expect_radio_drained();
            try std.testing.expect(iface.poll() == null);
        }
    }
}

const SameCallDeparture = enum { rx_end, ack_phyend };

// Leave a completed RX frame or immediate ACK latched and unserviced, so the
// next foreground call's NORMAL prologue performs the departure.
fn latch_test_departure(iface: Interface, self: *Radio, departure: SameCallDeparture) !void {
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    switch (departure) {
        .rx_end => {
            test_frame(self, &test_unicast);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.raise(&radio.EVENTS_END);
        },
        .ack_phyend => {
            try start_test_immediate_ack(iface, self, .idle);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        },
    }
}

fn expect_test_departure_frame(iface: Interface, departure: SameCallDeparture) !void {
    const frame = iface.poll().?.rx;
    try std.testing.expectEqualSlices(u8, if (departure == .rx_end) &test_unicast else &test_ack_request, frame.bytes);
    try std.testing.expect(frame.timestamp_us != null);
    try std.testing.expectEqual(departure == .ack_phyend, frame.ack_sent);
}

test "TX, ED or CCA admitted in the departing call becomes the sole continuation" {
    for ([_]SameCallDeparture{ .rx_end, .ack_phyend }) |departure| {
        for ([_]Operation{ .tx, .ed, .cca }) |operation| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            try latch_test_departure(iface, &self, departure);
            const writes = EnableWrites.snapshot();
            try submit_test_operation(iface, operation);
            const next: Phase = switch (operation) {
                .tx => .tx,
                .ed => .ed,
                .cca => .cca,
                .idle => unreachable,
            };
            try std.testing.expectEqual(Phase.off, self.phase);
            try std.testing.expectEqual(next, self.rx_replacement.?);
            try std.testing.expect(self.close == null);
            try writes.expect_delta(0, 0);
            try expect_test_departure_frame(iface, departure);

            try std.testing.expect(service_test_radio());
            try std.testing.expect(self.rx_replacement == null);
            try std.testing.expectEqual(next, self.phase);
            try std.testing.expectEqual(operation, self.operation);
            try writes.expect_delta(@intFromBool(operation != .tx), @intFromBool(operation == .tx));
            switch (operation) {
                .tx => {
                    try std.testing.expectEqual(channel_frequency(25), radio.FREQUENCY.read().FREQUENCY);
                    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
                    try std.testing.expect(service_test_radio());
                    try std.testing.expectEqual(Phase.tx, self.phase);
                    try std.testing.expectEqual(@as(usize, 1), microzig.fx.tx_starts - @intFromBool(departure == .ack_phyend));
                },
                .ed => try std.testing.expectEqual(@as(u32, self.ed_samples - 1), radio.EDCNT.read().EDCNT),
                .cca => try std.testing.expectEqual(channel_frequency(25), radio.FREQUENCY.read().FREQUENCY),
                .idle => unreachable,
            }
            try std.testing.expect(!iface.fault_pending().pending);
        }
    }
}

test "CSMA exhaustion in the admitting call keeps its replacement behind the unread terminal" {
    // An earned terminal holds its reservation until poll, so TERM_NONE
    // admission in the departing call is refused and cannot replace RX.
    for ([_]Operation{ .tx, .ed, .cca }) |operation| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        const slot = 2000;
        try start_test_backoff(&self, iface, slot);
        test_frame(&self, &test_unicast);
        microzig.Fixture.advance(900);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_radio());
        self.tx.max_backoffs = self.tx.backoffs;
        microzig.Fixture.advance(1100);
        microzig.fx.jump_tick = slot;
        microzig.fx.on_backoff_departure = .{ .boundary = .published, .call = cross_slot_after_backoff_disposition };
        microzig.Fixture.raise(&radio.EVENTS_END);

        const writes = EnableWrites.snapshot();
        try std.testing.expectError(error.Busy, submit_test_operation(iface, operation));
        try std.testing.expect(microzig.fx.on_backoff_departure == null);
        try std.testing.expectEqual(Phase.off, self.phase);
        try std.testing.expectEqual(Phase.rx, self.rx_replacement.?);
        try std.testing.expectEqual(Operation.idle, self.operation);
        try std.testing.expect(self.close == null);
        try writes.expect_delta(0, 0);

        try std.testing.expect(service_test_radio());
        try std.testing.expectEqual(Phase.rx, self.phase);
        try writes.expect_delta(1, 0);
        try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
        try std.testing.expectEqual(Interface.TxStatus.channel_access_failure, iface.poll().?.tx_done.status);
        try std.testing.expect(iface.poll() == null);
        try submit_test_operation(iface, operation);
        try std.testing.expectEqual(operation, self.operation);
        try std.testing.expect(self.rx_replacement == null);
        try std.testing.expect(!iface.fault_pending().pending);
    }
}

test "receive or idle policy in the departing call steers the deferred replacement" {
    for ([_]SameCallDeparture{ .rx_end, .ack_phyend }) |departure| {
        for ([_]enum { renew, idle_on, idle_off }{ .renew, .idle_on, .idle_off }) |call| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            if (call == .idle_off) try iface.set_rx_on_when_idle(true);
            try latch_test_departure(iface, &self, departure);
            const writes = EnableWrites.snapshot();
            switch (call) {
                .renew => try iface.receive(25),
                .idle_on => try iface.set_rx_on_when_idle(true),
                .idle_off => try iface.set_rx_on_when_idle(false),
            }
            try std.testing.expectEqual(Phase.off, self.phase);
            try std.testing.expectEqual(Phase.rx, self.rx_replacement.?);
            try writes.expect_delta(0, 0);
            try expect_test_departure_frame(iface, departure);

            try std.testing.expect(service_test_radio());
            try std.testing.expect(self.rx_replacement == null);
            const listening = call != .idle_off;
            try std.testing.expectEqual(if (listening) Phase.rx else .off, self.phase);
            try std.testing.expectEqual(call == .renew, self.receive_intent.request() != null);
            try writes.expect_delta(@intFromBool(listening), 0);
            try std.testing.expect(!iface.fault_pending().pending);
        }
    }
}

test "operation behind a retained filtered frame launches in the pended dispatch" {
    for ([_]Operation{ .tx, .ed, .cca }) |operation| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        // Addressed to 0x0004, so the owned frame is filtered.
        test_frame(&self, &.{ 0x41, 0x88, 1, 0x34, 0x12, 4, 0, 1, 0 });
        microzig.fx.on_address_read = inject_close_address;
        try submit_test_operation(iface, operation);
        try std.testing.expect(self.close.?.owned and self.stopping_rx != null);
        const next: Phase = switch (operation) {
            .tx => .tx,
            .ed => .ed,
            .cca => .cca,
            .idle => unreachable,
        };
        microzig.fx.timer_step = 0;
        microzig.fx.defer_shortcut_disabled = true;
        microzig.Fixture.raise(&radio.EVENTS_END);
        microzig.fx.on_radio_state_read = complete_masked_rx;
        const writes = EnableWrites.snapshot();
        try std.testing.expect(service_test_radio());
        try std.testing.expect(microzig.fx.on_radio_state_read == null);
        microzig.fx.defer_shortcut_disabled = false;
        try writes.expect_delta(0, 0);
        try std.testing.expectEqual(Phase.off, self.phase);
        try std.testing.expectEqual(next, self.rx_replacement.?);
        try std.testing.expect(iface.poll() == null);
        try std.testing.expect(service_test_radio());
        try std.testing.expect(self.rx_replacement == null);
        try std.testing.expectEqual(next, self.phase);
        try std.testing.expectEqual(operation, self.operation);
        try writes.expect_delta(@intFromBool(operation != .tx), @intFromBool(operation == .tx));
        try std.testing.expect(!iface.fault_pending().pending);
        try std.testing.expect(iface.poll() == null);
    }
}

const RxIntent = enum { idle_policy, one_shot };
// The sender departures complete a TX under idle policy: a matching or
// mismatched ACK ends ACK RX, or CSMA exhausts on a backoff RX END.
const IntentDeparture = enum { accepted, filtered, ack, sender_acked, sender_no_ack, backoff_exhausted };

const rx_departures = [_]IntentDeparture{ .accepted, .filtered, .ack };

fn intent_departures(intent: RxIntent) []const IntentDeparture {
    return switch (intent) {
        .idle_policy => &(rx_departures ++ [_]IntentDeparture{ .sender_acked, .sender_no_ack, .backoff_exhausted }),
        .one_shot => &rx_departures,
    };
}

// Addressed to 0x0004, so the frame is filtered.
const test_filtered = [_]u8{ 0x41, 0x88, 1, 0x34, 0x12, 4, 0, 1, 0 };

// Leave a completed frame, immediate ACK or sender ACK latched and
// unserviced on RX armed by idle policy or by a one-shot receive with idle
// policy off.
fn latch_intent_departure(iface: Interface, self: *Radio, intent: RxIntent, departure: IntentDeparture) !void {
    switch (departure) {
        .sender_acked, .sender_no_ack => {
            std.debug.assert(intent == .idle_policy);
            try iface.set_rx_on_when_idle(true);
            try iface.sleep();
            try start_test_sender_ack(iface, &test_ack_request, false);
            try std.testing.expectEqual(Phase.ack_rx, self.phase);
            microzig.Fixture.dispatch_ready_rx();
            // Sequence 1 matches the request; sequence 2 does not.
            test_frame(self, &.{ 0x02, 0, if (departure == .sender_acked) 1 else 2 });
            microzig.Fixture.advance(1400);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
            microzig.Fixture.advance(1600);
            microzig.Fixture.raise(&radio.EVENTS_END);
            return;
        },
        .backoff_exhausted => {
            std.debug.assert(intent == .idle_policy);
            const slot = 2000;
            try start_test_backoff(self, iface, slot);
            test_frame(self, &test_unicast);
            microzig.Fixture.advance(900);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
            self.tx.max_backoffs = self.tx.backoffs;
            microzig.Fixture.advance(1100);
            microzig.fx.jump_tick = slot;
            microzig.fx.on_backoff_departure = .{ .boundary = .published, .call = cross_slot_after_backoff_disposition };
            microzig.Fixture.raise(&radio.EVENTS_END);
            return;
        },
        .accepted, .filtered, .ack => {},
    }
    switch (intent) {
        .idle_policy => try iface.set_rx_on_when_idle(true),
        .one_shot => try iface.receive(25),
    }
    microzig.Fixture.dispatch_ready_rx();
    switch (departure) {
        .accepted, .filtered => {
            test_frame(self, if (departure == .filtered) &test_filtered else &test_unicast);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.raise(&radio.EVENTS_END);
        },
        .ack => {
            try start_test_immediate_ack(iface, self, .idle);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        },
        .sender_acked, .sender_no_ack, .backoff_exhausted => unreachable,
    }
}

// Idle policy keeps RX after any frame. An accepted one-shot frame
// consumes its request, so nothing will listen after the departure.
fn intent_listens(intent: RxIntent, departure: IntentDeparture) bool {
    return intent == .idle_policy or departure == .filtered;
}

fn expect_intent_departure_frame(iface: Interface, departure: IntentDeparture) !void {
    switch (departure) {
        .filtered => {},
        .accepted, .ack => {
            const frame = iface.poll().?.rx;
            try std.testing.expectEqualSlices(u8, if (departure == .accepted) &test_unicast else &test_ack_request, frame.bytes);
            try std.testing.expectEqual(departure == .ack, frame.ack_sent);
        },
        .sender_acked, .sender_no_ack => {
            const done = iface.poll().?.tx_done;
            try std.testing.expectEqual(if (departure == .sender_acked) Interface.TxStatus.acked else .no_ack, done.status);
        },
        .backoff_exhausted => {
            try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
            try std.testing.expectEqual(Interface.TxStatus.channel_access_failure, iface.poll().?.tx_done.status);
        },
    }
}

test "logical state in the departing call reports the saved RX replacement" {
    for ([_]RxIntent{ .idle_policy, .one_shot }) |intent| {
        for (intent_departures(intent)) |departure| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            try latch_intent_departure(iface, &self, intent, departure);
            const listens = intent_listens(intent, departure);
            const expected: Interface.State = if (listens) .receive else .sleep;
            const writes = EnableWrites.snapshot();
            try std.testing.expectEqual(expected, iface.state());
            try std.testing.expectEqual(Phase.off, self.phase);
            try std.testing.expectEqual(Phase.rx, self.rx_replacement.?);
            try writes.expect_delta(0, 0);

            try std.testing.expect(service_test_radio());
            try std.testing.expect(self.rx_replacement == null);
            try std.testing.expectEqual(if (listens) Phase.rx else .off, self.phase);
            try writes.expect_delta(@intFromBool(listens), 0);
            try std.testing.expectEqual(expected, iface.state());
            try expect_intent_departure_frame(iface, departure);
            try std.testing.expect(iface.poll() == null);
            try std.testing.expect(!iface.fault_pending().pending);
        }
    }
}

test "standalone CCA admitted in the departing call projects the saved RX replacement" {
    // A sender departure leaves its TX terminal unread, so its EventReservation
    // refuses CCA admission in that call with Busy.
    for ([_]RxIntent{ .idle_policy, .one_shot }) |intent| {
        for (rx_departures) |departure| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            try latch_intent_departure(iface, &self, intent, departure);
            const listens = intent_listens(intent, departure);
            const expected: Interface.State = if (listens) .receive else .sleep;
            const writes = EnableWrites.snapshot();
            try iface.cca();
            try std.testing.expectEqual(Phase.off, self.phase);
            try std.testing.expectEqual(Phase.cca, self.rx_replacement.?);
            try writes.expect_delta(0, 0);
            try std.testing.expectEqual(expected, self.cca_state);

            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(Phase.cca, self.phase);
            try writes.expect_delta(1, 0);
            try std.testing.expectEqual(expected, iface.state());
            try expect_intent_departure_frame(iface, departure);
            try complete_test_operation(iface, .cca);
            try std.testing.expectEqual(expected, iface.state());
            try std.testing.expectEqual(if (listens) Phase.rx else .off, self.phase);
            try std.testing.expect(!iface.fault_pending().pending);
        }
    }
}

fn reach_response_cutoff() void {
    microzig.Fixture.advance(2000);
}

test "admission at a due cutoff after a same-call departure leaves replacement setup pended" {
    for ([_]enum { receive, tx, ed, cca }{ .receive, .tx, .ed, .cca }) |entry| {
        for ([_]bool{ false, true }) |renew| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            self.receive_intent.channel = 11;
            self.poll_response = .{ .channel = 25, .end_deadline = 2000 };
            self.begin_disabled(.rx);
            if (renew) try iface.receive(25);
            microzig.Fixture.dispatch_ready_rx();
            microzig.fx.timer_step = 0;
            test_frame(&self, &test_unicast);
            microzig.Fixture.advance(500);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
            microzig.Fixture.advance(1500);
            microzig.Fixture.raise(&radio.EVENTS_END);
            // The entry's NORMAL prologue departs before the cutoff, and the
            // admission sample after it finds the cutoff due.
            microzig.fx.on_after_normal = reach_response_cutoff;
            const writes = EnableWrites.snapshot();
            switch (entry) {
                .receive => try iface.receive(25),
                .tx => try submit_test_operation(iface, .tx),
                .ed => try submit_test_operation(iface, .ed),
                .cca => try submit_test_operation(iface, .cca),
            }
            try std.testing.expect(microzig.fx.on_after_normal == null);
            const next: Phase = switch (entry) {
                .receive => .rx,
                .tx => .tx,
                .ed => .ed,
                .cca => .cca,
            };
            try std.testing.expectEqual(Phase.off, self.phase);
            try std.testing.expectEqual(next, self.rx_replacement.?);
            try writes.expect_delta(0, 0);
            try std.testing.expect(self.poll_response == null and self.receive_intent.after_poll == null);
            const promoted = renew or entry == .receive;
            try std.testing.expectEqual(@as(u8, if (promoted) 25 else 11), self.receive_intent.channel);
            try std.testing.expectEqual(promoted, self.receive_intent.request() != null);
            if (entry == .cca) {
                try std.testing.expectEqual(@as(u8, if (renew) 25 else 11), self.measurement_channel);
                try std.testing.expectEqual(@as(Interface.State, if (renew) .receive else .sleep), self.cca_state);
            }

            try std.testing.expect(service_test_radio());
            try std.testing.expect(self.rx_replacement == null);
            try std.testing.expectEqual(next, self.phase);
            try writes.expect_delta(@intFromBool(entry != .tx), @intFromBool(entry == .tx));
            try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
            try std.testing.expect(!iface.fault_pending().pending);
        }
    }
}

const RenewalClose = enum { completes, radio_timeout, missing_capture };

fn finish_renewal_close() void {
    microzig.Fixture.raise(&radio.EVENTS_END);
}

fn stall_renewal_close() void {
    microzig.fx.disable_stalls = true;
    microzig.Fixture.raise(&radio.EVENTS_END);
}

fn lose_renewal_end_capture() void {
    microzig.fx.end_capture_stalls = true;
    microzig.Fixture.raise(&radio.EVENTS_END);
}

test "receive renewal records its request only when its own natural close succeeds" {
    for ([_]RenewalClose{ .completes, .radio_timeout, .missing_capture }) |outcome| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        self.receive_intent.channel = 11;
        self.record_receive();
        const old_request = self.receive_intent.request().?;
        self.poll_response = .{ .channel = 25, .end_deadline = 1000 };
        self.begin_disabled(.rx);
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, &test_unicast);
        microzig.fx.timer_step = 0;
        microzig.Fixture.advance(999);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(1000);
        // Window expiry retains the pre-cutoff owner in natural stopping.
        try std.testing.expect(service_test_timer());
        try std.testing.expectEqual(Phase.stopping, self.phase);
        try std.testing.expectEqual(@as(u8, 25), self.stopping_rx.?.channel);
        try std.testing.expectEqual(old_request, self.receive_intent.request().?);

        // A Receive on the retained channel renews through NORMAL, then the
        // retained frame finishes in the renewal's own handoff.
        microzig.fx.on_after_normal = switch (outcome) {
            .completes => finish_renewal_close,
            .radio_timeout => stall_renewal_close,
            .missing_capture => lose_renewal_end_capture,
        };
        if (outcome == .completes) {
            try iface.receive(25);
            try std.testing.expect(microzig.fx.on_after_normal == null);
            try std.testing.expectEqual(@as(u8, 25), self.receive_intent.channel);
            const renewed = self.receive_intent.request().?;
            try std.testing.expect(renewed != old_request);
            try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(Phase.rx, self.phase);
            try std.testing.expectEqual(renewed, self.arm_request.?);
            try std.testing.expectEqual(channel_frequency(25), radio.FREQUENCY.read().FREQUENCY);
            try std.testing.expect(iface.poll() == null);
            continue;
        }
        try std.testing.expectError(error.Aborted, iface.receive(25));
        try std.testing.expect(microzig.fx.on_after_normal == null);
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
        // Close fault return: the failed renewal records no request and no
        // channel, and Fault transition retired the old request.
        try std.testing.expect(self.receive_intent.request() == null);
        try std.testing.expectEqual(@as(u8, 11), self.receive_intent.channel);
        const reason: Interface.FaultReason = if (outcome == .radio_timeout) .radio_timeout else .missing_capture;
        try std.testing.expectEqual(Interface.Fault{ .reason = reason }, iface.poll().?.fault);
        try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
        try std.testing.expect(iface.poll() == null);
        microzig.fx.disable_stalls = false;
        microzig.fx.end_capture_stalls = false;
        microzig.fx.timer_step = 1;
        try iface.enable();
        try std.testing.expectEqual(channel_frequency(11), radio.FREQUENCY.read().FREQUENCY);
        try std.testing.expectEqual(Interface.State.sleep, iface.state());
    }
}

fn cross_response_cutoff() void {
    microzig.Fixture.advance(1000);
}

test "diagnostic RSSI after a response cutoff never samples the retired arm" {
    for ([_]bool{ false, true }) |after_prologue| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        self.receive_intent.channel = 11;
        self.poll_response = .{ .channel = 25, .end_deadline = 1000 };
        self.begin_disabled(.rx);
        // A deferred renewal on the window channel: the replacement arm
        // listens on the same channel as the retired one.
        try iface.receive(25);
        microzig.fx.timer_step = 0;
        microzig.Fixture.advance(40);
        microzig.Fixture.dispatch_ready_rx();
        microzig.Fixture.advance(100);
        test_frame(&self, &test_unicast);
        try std.testing.expectEqual(@as(i8, -50 - self.adjustment), try iface.rssi());
        try std.testing.expect(self.rx_settled);

        const rssistart = microzig.fx.rssistart_writes;
        if (after_prologue) {
            // The cutoff passes after the NORMAL prologue and before sampling.
            microzig.fx.on_after_normal = cross_response_cutoff;
            try std.testing.expectError(error.InvalidState, iface.rssi());
            try std.testing.expect(microzig.fx.on_after_normal == null);
            try std.testing.expectEqual(rssistart, microzig.fx.rssistart_writes);
            try std.testing.expect(service_test_timer());
        } else {
            microzig.Fixture.advance(1000);
            try std.testing.expectError(error.InvalidState, iface.rssi());
        }
        try std.testing.expectEqual(rssistart, microzig.fx.rssistart_writes);
        try std.testing.expect(self.poll_response == null);
        try std.testing.expectEqual(@as(u8, 25), self.receive_intent.channel);
        try std.testing.expect(self.receive_intent.request() != null);
        try std.testing.expectEqual(.RxRu, radio.STATE.read().STATE);

        // The replacement on the same channel proves its own RX settle.
        microzig.Fixture.dispatch_ready_rx();
        try std.testing.expectError(error.InvalidState, iface.rssi());
        try std.testing.expectEqual(rssistart, microzig.fx.rssistart_writes);
        microzig.Fixture.advance(1016);
        try std.testing.expectEqual(@as(i8, -50 - self.adjustment), try iface.rssi());
        try std.testing.expectEqual(rssistart + 1, microzig.fx.rssistart_writes);
        try std.testing.expect(iface.poll() == null);
    }
}

fn expect_disabled_after_empty_measurement(comptime phase: Phase) !void {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    switch (phase) {
        .tx_cca => try iface.transmit(&.{
            .bytes = &test_unicast,
            .channel = 25,
            .max_csma_backoffs = 0,
        }),
        .cca => try iface.cca(),
        .ed => try iface.energy_scan(25, ed_sample_us),
        else => unreachable,
    }
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(phase, self.phase);
    const result = if (phase == .ed) &radio.EVENTS_EDEND else &radio.EVENTS_CCABUSY;
    microzig.Fixture.after_empty_read(result, &struct {
        fn complete() void {
            std.debug.assert(radio.EVENTS_DISABLED.raw == 0);
            microzig.Fixture.raise(result);
        }
    }.complete);
    // The dispatch begins before the result is available. Its final
    // result read returns zero, then the shortcut latches DISABLED.
    microzig.cpu.interrupt.set_pending(.RADIO);
    try std.testing.expect(service_test_radio());
    try std.testing.expect(microzig.fx.after_empty_event_read == null);
    try std.testing.expectEqual(null, iface.fault_pending().reason);
    const event = iface.poll().?;
    switch (phase) {
        .tx_cca => try std.testing.expectEqual(.channel_access_failure, event.tx_done.status),
        .cca => try std.testing.expectEqual(false, try event.cca_done),
        .ed => try std.testing.expect(event == .energy_scan_done),
        else => unreachable,
    }
    try std.testing.expect(iface.poll() == null);
}

test "DISABLED after an empty result read settles TX CCA" {
    try expect_disabled_after_empty_measurement(.tx_cca);
}

test "DISABLED after an empty result read settles standalone CCA" {
    try expect_disabled_after_empty_measurement(.cca);
}

test "DISABLED after an empty result read settles ED" {
    try expect_disabled_after_empty_measurement(.ed);
}

const UnexpectedTxDisabled = enum { tx_ramp, tx_launched, tx_cca_assessing, tx_cca_ramp, tx_cca_launched, late_phyend };

fn deliver_late_phyend() void {
    timer.CC[end_cc].raw = microzig.fx.tick;
    microzig.Fixture.inject_latch_only(&radio.EVENTS_PHYEND);
}

test "unexpected DISABLED in either TX phase takes TX attempt completion" {
    for ([_]UnexpectedTxDisabled{ .tx_ramp, .tx_launched, .tx_cca_assessing, .tx_cca_ramp, .tx_cca_launched, .late_phyend }) |case| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        const cca = switch (case) {
            .tx_cca_assessing, .tx_cca_ramp, .tx_cca_launched => true,
            else => false,
        };
        // Zero backoffs enter tx_cca directly.
        try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .csma_ca = cca, .max_csma_backoffs = 0 });
        try std.testing.expectEqual(if (cca) Phase.tx_cca else Phase.tx, self.phase);
        if (cca and case != .tx_cca_assessing) {
            microzig.Fixture.dispatch_ready_rx();
            microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
            try std.testing.expect(service_test_radio());
            try std.testing.expectEqual(Measurement{ .cca = true }, self.measurement_result.?);
            try std.testing.expectEqual(.TxRu, radio.STATE.read().STATE);
        }
        const launch = switch (case) {
            .tx_launched, .tx_cca_launched, .late_phyend => true,
            else => false,
        };
        if (launch) {
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            try std.testing.expect(service_test_radio());
            try std.testing.expect(self.tx_attempt.launched);
        }
        microzig.Fixture.inject_unexpected_disabled();
        if (case == .late_phyend) microzig.fx.on_phyend_read = deliver_late_phyend;
        try std.testing.expect(service_test_radio());
        if (case == .late_phyend) {
            // Completion evidence found by the bounded check takes the
            // normal completion branch.
            try std.testing.expect(microzig.fx.on_phyend_read == null);
            try std.testing.expect(iface.poll().?.tx_started.timestamp_us != null);
            try std.testing.expectEqual(Interface.TxStatus.sent, iface.poll().?.tx_done.status);
            try std.testing.expectEqual(Interface.State.sleep, iface.state());
            try std.testing.expect(!iface.fault_pending().pending);
        } else {
            // Without PHYEND, TX attempt completion (or, before the assessment
            // result, the measurement bounded check) enters Fault transition.
            const reason: Interface.FaultReason = if (case == .tx_cca_assessing) .radio_timeout else .unexpected_disabled;
            try std.testing.expectEqual(Interface.State.disabled, iface.state());
            try std.testing.expectEqual(Interface.Fault{ .reason = reason }, iface.poll().?.fault);
            try std.testing.expectEqual(Interface.TxStatus.aborted, iface.poll().?.tx_done.status);
        }
        try std.testing.expect(iface.poll() == null);
    }
}

test "diagnostic RSSI refuses a frame retained in natural stopping as Busy" {
    for ([_]bool{ false, true }) |backoff| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        if (backoff) {
            try start_test_backoff(&self, iface, 1000);
        } else {
            self.receive_intent.channel = 11;
            self.poll_response = .{ .channel = 25, .end_deadline = 1000 };
            self.begin_disabled(.rx);
            microzig.Fixture.dispatch_ready_rx();
            microzig.fx.timer_step = 0;
        }
        test_frame(&self, &test_unicast);
        microzig.Fixture.advance(950);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_radio());
        try std.testing.expect(self.address_established);
        // Response expiry or slot service retains the owner in natural stopping.
        microzig.Fixture.advance(1000);
        try std.testing.expect(service_test_timer());
        try std.testing.expectEqual(Phase.stopping, self.phase);
        try std.testing.expect(self.close.?.owned);
        try std.testing.expect(!self.packet_rx());

        const rssistart = microzig.fx.rssistart_writes;
        try std.testing.expectError(error.Busy, iface.rssi());
        try std.testing.expectEqual(rssistart, microzig.fx.rssistart_writes);
        try std.testing.expectEqual(Phase.stopping, self.phase);

        microzig.Fixture.advance(1400);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(service_test_radio());
        try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
        try std.testing.expect(!iface.fault_pending().pending);
    }
}

test "an owned frame keeps the last FIFO slot its arm reserved" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    for (0..event_capacity - 1) |_| self.enqueue(.{ .rx_error = .aborted });
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(self.rx_reserved);
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    // The ADDRESS preflight refuses every operation while the owner is live.
    for ([_]Operation{ .tx, .ed, .cca }) |operation|
        try std.testing.expectError(error.Busy, submit_test_operation(iface, operation));
    microzig.Fixture.advance(microzig.fx.tick + 400);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(event_capacity, self.queued);
    try std.testing.expectEqual(@as(u32, 0), self.overrun);
    for (0..event_capacity - 1) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try std.testing.expectEqualSlices(u8, &test_unicast, iface.poll().?.rx.bytes);
    try std.testing.expect(iface.poll() == null);
}

test "an owned frame without its reserved slot faults and counts the lost abort" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    for (0..event_capacity - 1) |_| self.enqueue(.{ .rx_error = .aborted });
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    // Break the invariant: an event takes the owner's slot.
    self.enqueue(.{ .rx_error = .fcs });
    try std.testing.expectEqual(event_capacity, self.queued);
    microzig.Fixture.advance(microzig.fx.tick + 400);
    microzig.Fixture.raise(&radio.EVENTS_END);
    _ = service_test_radio();
    try std.testing.expect(!self.enabled and self.pending_rx == null);
    // Both detections fault: the frame at accept and its abort at enqueue.
    try std.testing.expectEqual(Interface.Fault{ .reason = .event_reservation, .count = 2 }, iface.poll().?.fault);
    for (0..event_capacity - 1) |_| try std.testing.expectEqual(Interface.RxError.aborted, iface.poll().?.rx_error);
    try std.testing.expectEqual(Interface.RxError.fcs, iface.poll().?.rx_error);
    try std.testing.expectEqual(Interface.RxError.overrun, iface.poll().?.rx_error);
    try std.testing.expect(iface.poll() == null);
}

test "admission counts a reserved arm's slot when its owner appears at the commitment read" {
    for ([_]Operation{ .ed, .cca }) |operation| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        // One free slot: enough for the operation only if the arm's slot is not counted.
        for (0..event_capacity - 1) |_| self.enqueue(.{ .rx_error = .aborted });
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        try std.testing.expect(self.rx_reserved);
        test_frame(&self, &test_unicast);
        // The preflight sees no ADDRESS; it latches at the commitment read.
        microzig.fx.on_address_read = inject_close_address;
        defer microzig.fx.on_address_read = null;
        try std.testing.expectError(error.Busy, submit_test_operation(iface, operation));
        try std.testing.expectEqual(Operation.idle, self.operation);
    }
}

var retune_stop_retired: ?bool = null;

fn unstick_capture_route() void {
    microzig.fx.ppi_disable_stuck = null;
}

// Runs at the Mode stop's PACKETPTR clear, which follows a verified stop
// and arm retirement. Leave a capture route live and stuck for the
// re-arm's retirement only.
fn fail_retune_rearm() void {
    retune_stop_retired = !owner.?.rx_reserved and radio.STATE.read().STATE == .Disabled;
    microzig.fx.routes[@backingInt(tx_sfd_capture)].enabled = true;
    microzig.fx.ppi_disable_stuck = @backingInt(tx_sfd_capture);
    microzig.fx.before_shorts_write = unstick_capture_route;
}

test "receive retune keeps rx_channel when its Mode stop succeeds and the re-arm faults" {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    const old_request = self.receive_intent.request().?;
    retune_stop_retired = null;
    microzig.fx.on_packetptr_clear = fail_retune_rearm;
    try std.testing.expectError(error.Aborted, iface.receive(26));
    try std.testing.expect(microzig.fx.on_packetptr_clear == null);
    try std.testing.expectEqual(@as(?bool, true), retune_stop_retired);
    try std.testing.expect(!self.quarantined);
    try std.testing.expectEqual(Interface.State.disabled, iface.state());
    // Close fault return: the failed retune records no request and no
    // channel, and Fault transition retired the old request.
    try std.testing.expect(self.receive_intent.request() == null);
    try std.testing.expect(self.next_request != old_request);
    try std.testing.expectEqual(@as(u8, 25), self.receive_intent.channel);
    try std.testing.expectEqual(Interface.Fault{ .reason = .producer_revocation }, iface.poll().?.fault);
    try std.testing.expect(iface.poll() == null);
    try iface.enable();
    try std.testing.expectEqual(channel_frequency(25), radio.FREQUENCY.read().FREQUENCY);
    try std.testing.expectEqual(Interface.State.sleep, iface.state());
}

test "diagnostic RSSI ignores a latched sender ACK ADDRESS and refuses a retained candidate as Busy" {
    for ([_]Phase{ .ack_rx, .ack_drain }) |phase| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try start_test_sender_ack(iface, &test_ack_request, false);
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, &.{ 0x02, 0, 1 });
        const cutoff = self.sender_ack_cutoff();
        // A pre-cutoff ADDRESS qualified by Sender ACK timing.
        microzig.Fixture.advance(cutoff -% 200);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        if (phase == .ack_drain) {
            try std.testing.expect(service_test_radio());
            microzig.Fixture.advance(cutoff);
            try std.testing.expect(service_test_timer());
        }
        try std.testing.expectEqual(phase, self.phase);
        try std.testing.expect(radio.EVENTS_ADDRESS.raw != 0);
        const close = self.close;
        const rssistart = microzig.fx.rssistart_writes;
        // ack_rx is ineligible before its latched ADDRESS is tested; the
        // candidate that cutoff retained in ack_drain is a committed owner.
        const expected = if (phase == .ack_rx) error.InvalidState else error.Busy;
        try std.testing.expectEqual(phase == .ack_drain, close != null and close.?.owned);
        try std.testing.expectError(expected, iface.rssi());
        try std.testing.expectEqual(phase, self.phase);
        try std.testing.expectEqual(close, self.close);
        try std.testing.expectEqual(rssistart, microzig.fx.rssistart_writes);
        try std.testing.expect(!iface.fault_pending().pending);
    }
}

const UnenabledHandle = enum { never_enabled, disabled, faulted, copy_of_owner, busy_init };

test "entries on a disabled owner or an unowned handle return InvalidState before channel or resolver work" {
    const config: Config = .{ .channel = 25, .rx_on_when_idle = false, .pan_id = 0x1234, .short_address = 3 };
    for ([_]UnenabledHandle{ .never_enabled, .disabled, .faulted, .copy_of_owner, .busy_init }) |how| {
        microzig.Fixture.reset();
        var self: Radio = undefined;
        defer owner = null;
        try self.init(config);
        var other: Radio = undefined;
        const handle: *Radio = switch (how) {
            .never_enabled, .disabled, .faulted => &self,
            .copy_of_owner, .busy_init => &other,
        };
        switch (how) {
            .never_enabled => {},
            .disabled => {
                const iface = self.ieee802154_radio();
                try iface.enable();
                try iface.receive(25);
                try iface.disable();
            },
            .faulted => {
                const iface = self.ieee802154_radio();
                try iface.enable();
                try iface.receive(25);
                microzig.Fixture.dispatch_ready_rx();
                microzig.fx.ack_capture_stalls = true;
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                try std.testing.expect(service_test_radio());
                microzig.fx.ack_capture_stalls = false;
            },
            .copy_of_owner, .busy_init => {
                const iface = self.ieee802154_radio();
                try iface.enable();
                try iface.receive(25);
                microzig.Fixture.dispatch_ready_rx();
                // A by-value copy carries the owner's enabled flag and live
                // arm. Init returns Busy before writing its handle, so that
                // storage keeps whatever it held, here the same image.
                other = self;
                if (how == .busy_init) try std.testing.expectError(error.Busy, other.init(config));
                try std.testing.expect(other.enabled);
            },
        }
        const owner_phase = self.phase;
        const iface = handle.ieee802154_radio();
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
        const captures = microzig.fx.capture_count;
        const rxen = microzig.fx.rxen_writes;
        const txen = microzig.fx.txen_writes;
        const disables = microzig.fx.disables;
        const frequency = microzig.fx.frequency_writes;
        const rssistart = microzig.fx.rssistart_writes;
        const sequence = handle.next_request;
        const request = handle.receive_intent.request();
        // Invalid, matching and retune channels all stop at the guard.
        for ([_]u8{ 10, 25, 26 }) |channel|
            try std.testing.expectError(error.InvalidState, iface.receive(channel));
        try std.testing.expectError(error.InvalidState, iface.sleep());
        try std.testing.expectError(error.InvalidState, iface.transmit(&.{ .bytes = &test_unicast, .channel = 26, .csma_ca = false }));
        try std.testing.expectError(error.InvalidState, iface.energy_scan(11, 128));
        try std.testing.expectError(error.InvalidState, iface.cca());
        try std.testing.expectError(error.InvalidState, iface.rssi());
        try std.testing.expectEqual(captures, microzig.fx.capture_count);
        try std.testing.expectEqual(rxen, microzig.fx.rxen_writes);
        try std.testing.expectEqual(txen, microzig.fx.txen_writes);
        try std.testing.expectEqual(disables, microzig.fx.disables);
        try std.testing.expectEqual(frequency, microzig.fx.frequency_writes);
        try std.testing.expectEqual(rssistart, microzig.fx.rssistart_writes);
        try std.testing.expectEqual(sequence, handle.next_request);
        try std.testing.expectEqual(request, handle.receive_intent.request());
        try std.testing.expectEqual(@as(u8, 25), handle.receive_intent.channel);
        try std.testing.expectEqual(Interface.State.disabled, iface.state());
        // The installed owner keeps routing and its own phase.
        try std.testing.expectEqual(@as(?*Radio, &self), owner);
        try std.testing.expectEqual(owner_phase, self.phase);
    }
}

test "promiscuous RX delivers newer-version and reserved-type frames without ACKs" {
    // Both are addressed to this node with AR set: a version 2 data frame
    // and a version 0 frame of reserved type 5.
    for ([_][]const u8{
        &.{ 0x61, 0xa8, 7, 0x34, 0x12, 3, 0, 1, 0 },
        &.{ 0x65, 0x88, 7, 0x34, 0x12, 3, 0, 1, 0 },
    }, 0..) |bytes, index| {
        for ([_]bool{ false, true }) |promiscuous| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            iface.set_promiscuous(promiscuous);
            try iface.receive(25);
            microzig.Fixture.dispatch_ready_rx();
            test_frame(&self, bytes);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(service_test_radio());
            microzig.Fixture.advance(microzig.fx.tick + 400);
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(service_test_radio());
            if (enhanced and index == 0 and !promiscuous) {
                try std.testing.expectEqual(Phase.auto_ack, self.phase);
                try start_test_ack_on_air(timer.CC[ack_launch_cc].raw -% phy.ack_txen_us);
                microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                try std.testing.expect(service_test_radio());
                const frame = iface.poll().?.rx;
                try std.testing.expectEqualSlices(u8, bytes, frame.bytes);
                try std.testing.expect(frame.ack_sent);
            } else if (promiscuous) {
                try std.testing.expect(self.phase != .auto_ack and !ack_launch.enabled());
                const frame = iface.poll().?.rx;
                try std.testing.expectEqualSlices(u8, bytes, frame.bytes);
                try std.testing.expect(!frame.ack_sent);
            } else {
                try std.testing.expect(self.phase != .auto_ack and !ack_launch.enabled());
                // The rejected frame leaves the one-shot request pending.
                try std.testing.expect(self.receive_intent.request() != null);
            }
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "immediate ACK carries the received frame's sequence number" {
    for ([_]struct { frame: []const u8, fcf: u8 }{
        .{ .frame = &.{ 0x61, 0x88, 0xa5, 0x34, 0x12, 3, 0, 1, 0 }, .fcf = 0x02 },
        // A Data Request with source matching disabled gets Frame Pending.
        .{ .frame = &.{ 0x63, 0x88, 0x5a, 0x34, 0x12, 3, 0, 1, 0, 0x04 }, .fcf = 0x12 },
    }) |case| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, case.frame);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_radio());
        microzig.fx.timer_step = 0;
        const end = microzig.fx.tick;
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(service_test_radio());
        try std.testing.expectEqual(Phase.auto_ack, self.phase);
        // IEEE 802.15.4-2006 §7.5.6.4.2: PHR, Frame Control, then the DSN
        // copied from the frame being acknowledged.
        try std.testing.expectEqualSlices(u8, &.{ 3 + Interface.fcs_len, case.fcf, 0x00, case.frame[2] }, self.packet[0..4]);
        try std.testing.expectEqual(@as(u32, @truncate(@intFromPtr(&self.packet))), radio.PACKETPTR.raw);
        try start_test_ack_on_air(end);
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        try std.testing.expect(service_test_radio());
        const frame = iface.poll().?.rx;
        try std.testing.expectEqualSlices(u8, case.frame, frame.bytes);
        try std.testing.expect(frame.ack_sent);
        try std.testing.expectEqual(case.fcf == 0x12, frame.acked_with_frame_pending);
        try std.testing.expect(iface.poll() == null);
    }
}

test {
    _ = coex;
}

fn coex_test_begin(r: *Radio, config: Config) !Interface {
    microzig.Fixture.reset();
    sdc.fake = .{};
    owner = null;
    try r.init(config);
    const iface = r.ieee802154_radio();
    try iface.enable();
    return iface;
}

fn fake_start_slot() void {
    microzig.Fixture.prepare_fake_slot();
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_START);
}

fn fake_end_slot() u8 {
    microzig.Fixture.advance_to_slot_compare(slot_margin_cc);
    return sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action;
}

test "coex driver: START inside a request wins from every waiting phase" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]coex.Phase{ .idle, .blocked, .cancelled }) |waiting| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{});
        r.coexistence().session.set(waiting);
        sdc.fake.request_hook = fake_start_slot;
        try iface.receive(25);
        try std.testing.expectEqual(.granted, r.coexistence().session.get());
        try std.testing.expect(r.coexistence().armed);
        try std.testing.expectEqual(1, sdc.fake.request_calls);
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    }
    owner = null;
}

test "coex driver: EAGAIN preserves waiting state and ENOENT closes the owned handle" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    r.coexistence().session.set(.ending_wait_idle);
    sdc.fake.request_rc = -sdc.NRF_EAGAIN;
    try iface.receive(25);
    try std.testing.expectEqual(.ending_wait_idle, r.coexistence().session.get());
    try std.testing.expectEqual(0, sdc.fake.request_calls);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
    coex_service();
    try std.testing.expectEqual(.idle, r.coexistence().session.get());
    try std.testing.expectEqual(1, r.coex_stats().request_eagain);
    microzig.Fixture.advance(r.coexistence().request_after.?);
    sdc.fake.request_rc = -sdc.NRF_ENOENT;
    coex_service();
    try std.testing.expectEqual(.closed, r.coexistence().session.get());
    try std.testing.expectEqual(.disabled, iface.state());
    try r.deinit();
    try std.testing.expectEqual(0, sdc.fake.close_calls);
    try std.testing.expectEqual(null, owner);
}

test "coex driver: low-priority denial and idle orderings, cancellation and stale signals" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]u32{ sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED, sdc.MPSL_TIMESLOT_SIGNAL_CANCELLED }) |denial| {
        for ([_]bool{ false, true }) |idle_first| {
            var r: Radio = undefined;
            const iface = try coex_test_begin(&r, .{});
            try iface.receive(25);
            const idle = sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE;
            _ = sdc.signal(if (idle_first) idle else denial);
            _ = sdc.signal(if (idle_first) denial else idle);
            coex_service();
            const denied_phase: coex.Phase = if (denial == sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED) .blocked else .cancelled;
            try std.testing.expectEqual(if (idle_first) denied_phase else .idle, r.coexistence().session.get());
            try std.testing.expectEqual(@intFromBool(idle_first), r.coex_stats().stale_signals);
            try std.testing.expectEqual(1, sdc.fake.request_calls);
        }
    }
    owner = null;
}

test "coex driver: handler lifecycle checks and HFCLK failure mapping" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    microzig.Fixture.reset();
    sdc.fake = .{ .handler = true };
    owner = null;
    try std.testing.expectError(error.InvalidState, r.init(.{}));
    try std.testing.expectError(error.InvalidState, r.deinit());
    const iface = r.ieee802154_radio();
    try std.testing.expectError(error.InvalidState, iface.enable());
    try std.testing.expectError(error.InvalidState, iface.disable());
    try std.testing.expectEqual(0, sdc.fake.hfclk_users);
    try std.testing.expectEqual(0, sdc.fake.close_calls);
    sdc.fake.handler = false;
    try r.init(.{});
    sdc.fake.hfclk_error = error.NotInitialized;
    try std.testing.expectError(error.InvalidState, iface.enable());
    sdc.fake.hfclk_error = error.HfclkUnavailable;
    try std.testing.expectError(error.Timeout, iface.enable());
    try std.testing.expectEqual(.disabled, iface.state());
    try r.deinit();
    try std.testing.expectEqual(1, sdc.fake.close_calls);
}

test "coex driver: RX sample remains available without an age limit, then RSSI expires" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .t_defer_us = 1000 });
    r.coexistence().rssi_cache = .{ .value = -90, .channel = 11 };
    microzig.Fixture.advance(100_000);
    try std.testing.expectEqual(-90, try iface.rssi());
    try std.testing.expectError(error.Busy, iface.rssi());
    microzig.Fixture.advance(r.coexistence().rssi_intent.?.expiry);
    try std.testing.expectError(error.Timeout, iface.rssi());
    owner = null;
}

test "coex driver: CC0 wins over a queued extension and defers teardown at mask exit" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    try iface.receive(25);
    fake_start_slot();
    const mask = CoexMask.take(.test_fixture).?;
    try std.testing.expect(r.coexistence().kick(.{ .extend = .{ .purpose = .idle, .length = 200 } }));
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, fake_end_slot());
    try std.testing.expect(r.coexistence().end_pending);
    mask.leave();
    microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
    const returned = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, returned.callback_action);
    try std.testing.expect(!r.coexistence().armed);
    try std.testing.expectEqual(0, r.coexistence().count);
    try std.testing.expect(!r.coexistence().kick(.stop));
    owner = null;
}

test "coex driver: refused TIMER3 entry is atomic and END wakes the deferred timer" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    try iface.receive(25);
    fake_start_slot();
    const timing = r.coexistence().read_timing();
    microzig.Fixture.advance(timing.margin -% 30);
    timer_interrupt();
    try std.testing.expect(r.coexistence().timer_deferred);
    try std.testing.expect(!microzig.fx.enabled[@backingInt(microzig.cpu.Interrupt.TIMER3)]);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    try std.testing.expect(!r.coexistence().timer_deferred);
    try std.testing.expect(microzig.fx.enabled[@backingInt(microzig.cpu.Interrupt.TIMER3)]);
    owner = null;
}

test "coex driver: START racing the closing write leaves the phase closing" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    try iface.receive(25);
    try std.testing.expect(r.coexistence().session.replace(.requested, .closing));
    microzig.Fixture.prepare_fake_slot();
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_START).callback_action);
    try std.testing.expectEqual(.closing, r.coexistence().session.get());
    try std.testing.expect(!r.coexistence().armed);
    owner = null;
}

fn fake_margin_with_mask_held() void {
    std.debug.assert(owner.?.coexistence().count == 1);
    std.debug.assert(fake_end_slot() == sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE);
}

test "coex driver: margin during deferred START and teardown does not repeat teardown" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    const mask = CoexMask.take(.test_fixture).?;
    fake_start_slot();
    try std.testing.expect(r.coexistence().start_pending);
    microzig.fx.on_radio_state_read = fake_margin_with_mask_held;
    microzig.fx.on_disable = fake_margin_with_mask_held;
    mask.leave();
    try std.testing.expectEqual(.torn_down, r.coexistence().exit_work);
    const disables = microzig.fx.disables;
    microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
    try std.testing.expectEqual(disables, microzig.fx.disables);
    try std.testing.expectEqual(.ending_wait_idle, r.coexistence().session.get());
}

test "coex driver: when both flags are set END wins before any START work" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    const mask = CoexMask.take(.test_fixture).?;
    fake_start_slot();
    fake_margin_with_mask_held();
    try std.testing.expect(r.coexistence().start_pending and r.coexistence().end_pending);
    mask.leave();
    try std.testing.expectEqual(0, microzig.fx.rx_enables);
    microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
}

test "coex driver: missed CC2 compare rewrites once, and an ended slot ignores kicks" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    microzig.fx.miss_kick_compare = true;
    try std.testing.expect(r.coexistence().kick(.stop));
    try std.testing.expectEqual(2, microzig.fx.kick_writes);
    microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
    try std.testing.expect(!r.coexistence().kick(.stop));
    try std.testing.expectEqual(2, microzig.fx.kick_writes);
}

fn fake_end_after_timer_deferral() void {
    std.debug.assert(owner.?.coexistence().timer_deferred);
    std.debug.assert(fake_end_slot() == sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END);
}

fn fake_end_during_timer_disable() void {
    std.debug.assert(microzig.fx.mask_depth != 0);
    microzig.fx.on_unmask = fake_end_after_timer_deferral;
}

test "coex driver: END posted between TIMER3 disable and flag set runs after both" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    microzig.Fixture.advance(r.coexistence().read_timing().margin -% 30);
    microzig.fx.on_timer_irq_disable = fake_end_during_timer_disable;
    timer_interrupt();
    try std.testing.expect(!r.coexistence().timer_deferred);
    try std.testing.expect(microzig.fx.enabled[@backingInt(microzig.cpu.Interrupt.TIMER3)]);
    try std.testing.expectEqual(.ending_wait_idle, r.coexistence().session.get());
}

test "coex driver: extension moves the margin and re-enables an IRQ deferred near the old margin" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    const first_margin = r.coexistence().read_timing().margin;
    microzig.Fixture.advance(first_margin -% coex.extension_lead_us);
    microzig.Fixture.advance_to_slot_compare(slot_extend_cc);
    const extension = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, extension.callback_action);
    microzig.Fixture.advance(first_margin -% 30);
    timer_interrupt();
    try std.testing.expect(r.coexistence().timer_deferred);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_SUCCEEDED);
    try std.testing.expectEqual(first_margin +% extension.params.extend.length_us, r.coexistence().read_timing().margin);
    try std.testing.expect(!r.coexistence().timer_deferred);
    try std.testing.expect(microzig.fx.enabled[@backingInt(microzig.cpu.Interrupt.TIMER3)]);
    const mask = CoexMask.take(.test_fixture).?;
    try std.testing.expectEqual(1, r.coexistence().count);
    mask.leave();
}

test "coex driver: closed owned handle stages settings and preserves its inert facade" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_CLOSED);
    coex_service();
    var other: Radio = undefined;
    try std.testing.expectError(error.Busy, other.init(.{}));
    try std.testing.expectEqual(.disabled, iface.state());
    try std.testing.expectEqual(-100, iface.receive_sensitivity());
    try std.testing.expect(iface.capabilities().csma_backoff);
    try std.testing.expectEqual(null, iface.poll());
    try std.testing.expect(!iface.fault_pending().pending);
    try std.testing.expectEqual(0, r.queued_event_count());
    try std.testing.expectEqual(1, r.coex_stats().unexpected_closed);
    try std.testing.expectError(error.InvalidState, iface.enable());
    try iface.disable();
    try std.testing.expectError(error.InvalidState, iface.sleep());
    try std.testing.expectError(error.InvalidState, iface.receive(25));
    try std.testing.expectError(if (enhanced) error.InvalidState else error.Unsupported, iface.receive_at(25, 0, 10));
    try std.testing.expectError(error.InvalidState, iface.transmit(&.{ .bytes = &.{}, .channel = 25 }));
    try std.testing.expectError(error.InvalidState, iface.energy_scan(25, 1));
    try std.testing.expectError(error.InvalidState, iface.cca());
    try std.testing.expectError(error.InvalidState, iface.rssi());
    try std.testing.expectError(error.InvalidState, iface.receive_blocking(10, null));
    try std.testing.expectError(error.InvalidState, iface.transmit_blocking(&.{ .bytes = &.{}, .channel = 25 }, 10, null));
    try std.testing.expectError(error.InvalidState, iface.energy_scan_blocking(25, 1, 10, null));
    try std.testing.expectError(error.InvalidState, iface.cca_blocking(10, null));

    try r.configure(.{ .rx_on_when_idle = false });
    iface.set_pan_id(0x1234);
    iface.set_short_address(0x42);
    iface.set_extended_address(@splat(3));
    iface.set_pan_coordinator(true);
    iface.set_promiscuous(true);
    try iface.set_deliver_bad_fcs(true);
    try iface.set_rx_on_when_idle(true);
    try iface.set_tx_power(-4);
    try iface.set_cca_threshold(-80);
    try iface.set_src_match_enabled(true);
    try iface.add_src_match(.{ .short = 1 });
    try iface.remove_src_match(.{ .short = 1 });
    try iface.clear_src_match(.extended);
    iface.set_notify(null);
    try std.testing.expect(iface.get_promiscuous());
    try std.testing.expectEqual(-4, iface.get_tx_power());
    try std.testing.expectEqual(-80, try iface.get_cca_threshold());
    try std.testing.expectEqual(0, iface.now_us());
    try std.testing.expectEqual(0, microzig.fx.frequency_writes);
    try r.deinit();
    try std.testing.expectEqual(0, sdc.fake.close_calls);
    try std.testing.expectEqual(null, owner);
}

test "coex driver: PRIMASK blocks public entry before pumping" {
    if (!coex_enabled or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    const linux = std.os.linux;
    const child = linux.fork();
    try std.testing.expectEqual(.SUCCESS, linux.errno(child));
    if (child == 0) {
        sdc.fake.reset_exit_code = 73;
        const section = microzig.interrupt.enter_critical_section();
        _ = iface.state();
        section.leave();
        linux.exit(74);
    }
    var status: i32 = 0;
    try std.testing.expectEqual(child, linux.waitpid(@intCast(child), &status, 0));
    try std.testing.expectEqual(73 << 8, status);
}

test "coex driver: denial bursts preserve CSMA until HIGH, then charge after progress" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .coex_priority = .escalate_starved, .t_defer_us = 20_000 });
    defer owner = null;
    try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .max_csma_backoffs = 0, .max_frame_retries = 1 });
    const slot = r.coexistence();
    const admitted_deadline = slot.defer_at.?;
    for (0..10) |_| {
        const request = slot.request.params.earliest;
        if (request.priority == sdc.MPSL_TIMESLOT_PRIORITY_HIGH) break;
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED);
        coex_service();
        try std.testing.expectEqual(0, r.tx.backoffs);
        try std.testing.expectEqual(3, r.tx.be);
        try std.testing.expectEqual(admitted_deadline, slot.defer_at);
        microzig.Fixture.advance(slot.request_after.?);
        coex_service();
    }
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_PRIORITY_HIGH, slot.request.params.earliest.priority);
    try std.testing.expect(slot.high_requested);
    fake_start_slot();
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    microzig.Fixture.advance(microzig.fx.tick +% 128);
    microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    const address = microzig.fx.tick;
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    // Progress counts from the end of the SFD.
    microzig.Fixture.advance(microzig.fx.tick +% phy.tx_address_lead_us);
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(address +% phy.tx_address_lead_us +% 20_000, slot.defer_at);
    try std.testing.expect(slot.high_requested);
    microzig.Fixture.advance(microzig.fx.tick +% 400);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    test_frame(&r, &test_unicast);
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.advance(microzig.fx.tick +% 400);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    try std.testing.expectEqual(.tx_cca, r.rx_replacement);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
    coex_service();
    try std.testing.expectEqual(.requested, slot.session.get());
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_PRIORITY_NORMAL, slot.request.params.earliest.priority);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED);
    coex_service();
    try std.testing.expectEqual(1, r.tx.backoffs);
    try std.testing.expectEqual(4, r.tx.be);
    try std.testing.expectEqual(.tx_started, std.meta.activeTag(iface.poll().?));
    try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status);
}

test "coex driver: no-wait CSMA charges a zero-backoff CCA without granting airtime" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .csma_wait_for_slot = false, .rx_on_when_idle = false });
    defer owner = null;
    try iface.transmit(&.{ .bytes = &.{ 1, 0, 3 }, .channel = 25, .max_csma_backoffs = 0 });
    try std.testing.expectEqual(1, r.tx.backoffs);
    try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status);
    try std.testing.expectEqual(0, sdc.fake.request_calls);
}

test "coex driver: late START after request return wins from each waiting phase" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]coex.Phase{ .idle, .blocked, .cancelled }) |waiting| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{});
        r.coexistence().session.set(waiting);
        sdc.fake.after_request_hook = fake_start_slot;
        try iface.receive(25);
        try std.testing.expectEqual(.granted, r.coexistence().session.get());
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    }
    owner = null;
}

test "coex driver: low-priority return storage survives a priority-0 extension" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    const low = slot_signal(r.coexistence().id, sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
    microzig.Fixture.advance_to_slot_compare(slot_extend_cc);
    const result = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, result.callback_action);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, low[0].callback_action);
}

test "coex driver: H10 failure returns the untouched grant and quarantines the driver" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    microzig.Fixture.prepare_fake_slot();
    timer0.SHORTS.write_raw(1);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_START).callback_action);
    try std.testing.expectEqual(0, microzig.fx.rx_enables);
    try std.testing.expectEqual(1, r.coex_stats().h10_failures);
    timer_interrupt();
    try std.testing.expect(r.quarantined);
    try std.testing.expectEqual(.radio_reset, iface.poll().?.fault.reason);
}

const coex_entry_slots = [_]coex.Phase{ .idle, .requested, .blocked, .cancelled, .ending_wait_idle, .granted, .ending, .closing };

fn fake_entry_phase(r: *Radio, iface: Interface, phase: coex.Phase) !void {
    switch (phase) {
        .granted, .ending => {
            try iface.receive(25);
            fake_start_slot();
            if (phase == .ending) {
                try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
                r.coexistence().exit_work = .torn_down;
                r.coexistence().session.set(.ending);
            }
        },
        else => r.coexistence().session.set(phase),
    }
}

test "coex driver: settings and observation entry points across live session phases" {
    if (!coex_enabled) return error.SkipZigTest;
    for (coex_entry_slots) |phase| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{});
        defer owner = null;
        if (phase == .closing) {
            try iface.add_src_match(.{ .short = 0x11 });
            try iface.add_src_match(.{ .extended = @splat(0x22) });
        }
        try fake_entry_phase(&r, iface, phase);
        sdc.fake.handler = true;
        const freq_writes = microzig.fx.frequency_writes;
        // Publish a batch at one hardware tick to exercise each setter
        // without waiting for a background departure in this fixture.
        microzig.fx.timer_step = 0;
        try std.testing.expect(iface.capabilities().ack_timeout);
        try std.testing.expectEqual(-100, iface.receive_sensitivity());
        try std.testing.expect(!iface.fault_pending().pending);
        try std.testing.expectEqual(0, r.queued_event_count());
        try std.testing.expectEqual(null, iface.poll());
        iface.set_notify(null);
        if (phase == .closing) {
            try std.testing.expectError(error.InvalidState, r.configure(.{}));
            try std.testing.expectError(error.InvalidState, iface.set_deliver_bad_fcs(true));
            try std.testing.expectError(error.InvalidState, iface.set_rx_on_when_idle(false));
            try std.testing.expectError(error.InvalidState, iface.set_tx_power(-4));
            try std.testing.expectError(error.InvalidState, iface.set_cca_threshold(-80));
            try std.testing.expectError(error.InvalidState, iface.add_src_match(.{ .short = 1 }));
            try std.testing.expectError(error.InvalidState, iface.remove_src_match(.{ .short = 1 }));
            const settings = r.rx_settings.current().*;
            iface.set_pan_id(0x1234);
            iface.set_short_address(0x42);
            iface.set_extended_address(@splat(3));
            iface.set_pan_coordinator(true);
            iface.set_promiscuous(true);
            try iface.set_src_match_enabled(true);
            try iface.clear_src_match(.short);
            try iface.clear_src_match(.extended);
            try std.testing.expectEqualDeep(settings, r.rx_settings.current().*);
            continue;
        }
        try r.configure(.{});
        iface.set_pan_id(0x1234);
        iface.set_short_address(0x42);
        iface.set_extended_address(@splat(3));
        iface.set_pan_coordinator(true);
        iface.set_promiscuous(true);
        try iface.set_deliver_bad_fcs(true);
        try iface.set_rx_on_when_idle(true);
        try iface.set_tx_power(-4);
        try iface.set_cca_threshold(-80);
        try iface.set_src_match_enabled(true);
        try iface.add_src_match(.{ .short = 1 });
        try iface.remove_src_match(.{ .short = 1 });
        try iface.clear_src_match(.short);
        try std.testing.expect(iface.get_promiscuous());
        try std.testing.expectEqual(-4, iface.get_tx_power());
        try std.testing.expectEqual(-80, try iface.get_cca_threshold());
        try std.testing.expectEqual(freq_writes, microzig.fx.frequency_writes);
    }
}

test "coex driver: operation entry points admit, wait and close across session phases" {
    if (!coex_enabled) return error.SkipZigTest;
    for (coex_entry_slots) |phase| {
        for ([_]Operation{ .idle, .tx, .ed, .cca }) |operation| {
            var r: Radio = undefined;
            const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
            defer owner = null;
            try fake_entry_phase(&r, iface, phase);
            sdc.fake.handler = true;
            const request: Interface.TxRequest = .{ .bytes = &.{ 1, 0, 3 }, .channel = 25, .csma_ca = false };
            const outcome = switch (operation) {
                .idle => iface.receive(25),
                .tx => iface.transmit(&request),
                .ed => iface.energy_scan(25, 128),
                .cca => iface.cca(),
            };
            if (phase == .closing) {
                try std.testing.expectError(error.InvalidState, outcome);
                try std.testing.expectError(error.InvalidState, iface.sleep());
                try std.testing.expectError(error.InvalidState, iface.rssi());
            } else {
                try outcome;
                try std.testing.expectEqual(operation, r.operation);
                if (operation != .idle) {
                    try std.testing.expect(r.coexistence().defer_at != null);
                    if (phase != .granted) try std.testing.expect(r.coexistence().waiting_for_procedure);
                }
                if (phase != .granted) try std.testing.expectEqual(0, microzig.fx.tx_enables);
            }
        }
    }
}

test "coex driver: low-priority events across every session phase" {
    if (!coex_enabled) return error.SkipZigTest;
    const EventCase = struct {
        signal: u32,
        requested: coex.Phase,
        wakes_idle: bool = false,
    };
    const cases = [_]EventCase{
        .{ .signal = sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED, .requested = .blocked },
        .{ .signal = sdc.MPSL_TIMESLOT_SIGNAL_CANCELLED, .requested = .cancelled },
        .{ .signal = sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE, .requested = .requested, .wakes_idle = true },
        .{ .signal = sdc.MPSL_TIMESLOT_SIGNAL_SESSION_CLOSED, .requested = .closed },
    };
    for (std.meta.tags(coex.Phase)) |phase| {
        for (cases) |case| {
            var r: Radio = undefined;
            const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
            defer owner = null;
            try fake_entry_phase(&r, iface, phase);
            // Test the phase transition before a new request can race it.
            r.coexistence().wanted = false;
            const reply = sdc.signal(case.signal);
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, reply.callback_action);
            const closed = case.signal == sdc.MPSL_TIMESLOT_SIGNAL_SESSION_CLOSED;
            if (closed and phase.inside()) {
                if (@import("builtin").os.tag != .linux) continue;
                const linux = std.os.linux;
                const child = linux.fork();
                try std.testing.expectEqual(.SUCCESS, linux.errno(child));
                if (child == 0) {
                    sdc.fake.reset_exit_code = 73;
                    coex_service();
                    linux.exit(74);
                }
                var status: i32 = 0;
                try std.testing.expectEqual(child, linux.waitpid(@intCast(child), &status, 0));
                try std.testing.expectEqual(73 << 8, status);
                continue;
            }
            coex_service();
            const expected = if (closed)
                .closed
            else if (phase == .requested)
                case.requested
            else if (case.wakes_idle and (phase == .blocked or phase == .cancelled or phase == .ending_wait_idle))
                .idle
            else
                phase;
            try std.testing.expectEqual(expected, r.coexistence().session.get());
        }
    }
}

fn grant_pending_extension() void {
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_SUCCEEDED);
}

test "coex driver: foreground wait retries after extension moves the margin" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    const margin = r.coexistence().read_timing().margin;
    microzig.Fixture.advance(margin -% coex.extension_lead_us);
    microzig.Fixture.advance_to_slot_compare(slot_extend_cc);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
    microzig.Fixture.advance(margin -% 20);
    microzig.fx.on_unmask = grant_pending_extension;
    const mask = CoexMask.take(.test_fixture).?;
    defer mask.leave();
    try std.testing.expectEqual(1, r.coexistence().stats.entry_waits);
    try std.testing.expect(r.coexistence().read_timing().margin != margin);
}

fn fake_close_during_clock_request() void {
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_CLOSED);
    coex_service();
}

test "coex driver: Enable rechecks the phase after the HFCLK wait pumps a close" {
    if (!coex_enabled) return error.SkipZigTest;
    microzig.Fixture.reset();
    sdc.fake = .{ .hfclk_hook = fake_close_during_clock_request };
    owner = null;
    var r: Radio = undefined;
    try r.init(.{});
    const iface = r.ieee802154_radio();
    try std.testing.expectError(error.InvalidState, iface.enable());
    try std.testing.expectEqual(.closed, r.coexistence().session.get());
    try std.testing.expectEqual(0, sdc.fake.hfclk_users);
    try r.deinit();
}

test "coex driver: BCMATCH asks for the PHR-sized extension and aborts if the frame cannot fit" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .pan_id = 0x1234, .short_address = 3 });
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&r, &test_ack_request);
    r.packet[0] = 127;
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_RADIO);
    microzig.Fixture.raise(&radio.EVENTS_BCMATCH);
    const timing = r.coexistence().read_timing();
    const left = coex.remaining(slot_now(), timing.margin -% timing.start);
    const result = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_RADIO);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, result.callback_action);
    try std.testing.expectEqual(coex.extension(125 * 32 + phy.rx_end_delay_us + coex.ack_us - left), result.params.extend.length_us);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
    try std.testing.expectEqual(.aborted, iface.poll().?.rx_error);
    try std.testing.expectEqual(1, r.coex_stats().rx_aborted);
    try std.testing.expect(!iface.fault_pending().pending);
}

test "coex driver: RX END can extend for ACK and publishes the frame after refusal" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .pan_id = 0x1234, .short_address = 3 });
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&r, &test_ack_request);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_RADIO);
    microzig.Fixture.advance(r.coexistence().read_timing().margin -% 300);
    microzig.Fixture.raise(&radio.EVENTS_END);
    const extension = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_RADIO);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, extension.callback_action);
    try std.testing.expect(r.coexistence().extension.?.purpose == .ack);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
    if (enhanced) _ = fake_end_slot();
    const rx = iface.poll().?.rx;
    try std.testing.expectEqualSlices(u8, &test_ack_request, rx.bytes);
    try std.testing.expect(!rx.ack_sent and !rx.acked_with_frame_pending);
    try std.testing.expectEqual(1, r.coex_stats().acks_withheld);
}

test "coex driver: admission budgets include CCA, sender ACK and one ED or RSSI sample" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.transmit(&.{
        .bytes = &test_ack_request,
        .channel = 25,
        .max_csma_backoffs = 0,
    });
    const ppdu = (test_ack_request.len + 8) * 32;
    const ack_wait = ack_wait_us + phy.rx_end_delay_us;
    try std.testing.expectEqual(coex.tx_overhead_us + 40 + ppdu + ack_wait, r.coex_need(.tx));
    try std.testing.expectEqual(coex.tx_overhead_us + coex.measurement_air_us + 40 + ppdu + ack_wait, r.coex_need(.tx_cca));
    try std.testing.expectEqual(coex.measurement_us, r.coex_need(.ed));
    try std.testing.expectEqual(coex.measurement_us, r.coex_need(.cca));
    try std.testing.expectEqual(0, r.coex_need(.ack_rx));
    try std.testing.expectEqual(0, r.coex_need(.ack_drain));
    try std.testing.expectEqual(0, r.coex_need(.backoff));
    try std.testing.expectEqual(0, r.coex_need(.auto_ack));
    try std.testing.expectEqual(0, r.coex_need(.stopping));
    try std.testing.expectEqual(0, r.coex_need(.rx));
    try std.testing.expectError(error.Busy, iface.rssi());
    try std.testing.expectEqual(coex.rssi_us, r.coex_need(.rx));
}

fn fake_dispatch_kick() void {
    microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
    switch (sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action) {
        sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE => {
            std.debug.assert(owner.?.coexistence().end_pending);
            microzig.fx.on_kick_write = fake_schedule_kick;
        },
        sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END => {},
        else => unreachable,
    }
}

fn fake_schedule_kick() void {
    microzig.fx.on_unmask = fake_dispatch_kick;
}

test "coex driver: Disable and Deinit retire a grant before releasing the clock or closing" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |deinit| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{});
        defer owner = null;
        try iface.receive(25);
        fake_start_slot();
        microzig.fx.on_kick_write = fake_schedule_kick;
        if (deinit) {
            try r.deinit();
            try std.testing.expectEqual(1, sdc.fake.close_calls);
            try std.testing.expectEqual(null, owner);
        } else {
            try iface.disable();
            try std.testing.expectEqual(0, sdc.fake.close_calls);
            try std.testing.expectEqual(.disabled, iface.state());
        }
        try std.testing.expectEqual(0, sdc.fake.hfclk_users);
        try std.testing.expectEqual(0, radio.SHORTS.raw);
        try std.testing.expectEqual(0, radio.INTENSET.raw);
    }
}

test "coex driver: stale high-priority signals cannot touch TIMER0 outside a grant" {
    if (!coex_enabled) return error.SkipZigTest;
    for (std.meta.tags(coex.Phase)) |phase| {
        if (phase.inside()) continue;
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{});
        defer owner = null;
        try fake_entry_phase(&r, iface, phase);
        const slot = r.coexistence();
        slot.extension = .{ .length = coex.min_extension_us, .purpose = .idle };
        timer0.CC[slot_now_cc].write_raw(0xdead);
        microzig.Fixture.inject_latch_only(&timer0.EVENTS_COMPARE[slot_margin_cc]);
        for ([_]u32{
            sdc.MPSL_TIMESLOT_SIGNAL_TIMER0,
            sdc.MPSL_TIMESLOT_SIGNAL_RADIO,
            sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_SUCCEEDED,
            sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED,
        }) |signal| {
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, sdc.signal(signal).callback_action);
            try std.testing.expectEqual(0xdead, timer0.CC[slot_now_cc].raw);
            try std.testing.expectEqual(1, timer0.EVENTS_COMPARE[slot_margin_cc].raw);
            try std.testing.expectEqual(phase, slot.session.get());
        }
        try std.testing.expectEqual(2, slot.stats.stale_signals);
    }
}

fn fake_radio_irq() callconv(.c) void {
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_RADIO);
}

fn coex_test_tx_to_ack(iface: Interface, r: *Radio, retries: u8) !void {
    try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .csma_ca = false, .max_frame_retries = retries });
    fake_start_slot();
    try std.testing.expectEqual(.tx, r.phase);
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    microzig.Fixture.advance(microzig.fx.tick +% 500);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    try std.testing.expectEqual(.ack_rx, r.phase);
    microzig.Fixture.dispatch_ready_rx();
}

test "coex driver: END transfers ACK terminal and retry replacements across slots once" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |ack| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{});
        defer owner = null;
        try coex_test_tx_to_ack(iface, &r, 1);
        const start = r.coexistence().defer_at;
        test_frame(&r, if (ack) &.{ 2, 0, 1 } else &test_unicast);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(microzig.fx.tick +% 200);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        const next: Phase = if (ack) .rx else .tx;
        try std.testing.expectEqual(next, r.rx_replacement);
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
        try std.testing.expectEqual(null, r.rx_replacement);
        try std.testing.expectEqual(next, r.coexistence().continuation);
        if (!ack) try std.testing.expectEqual(start, r.coexistence().defer_at);
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
        coex_service();
        fake_start_slot();
        try std.testing.expectEqual(next, r.phase);
        const enables = microzig.fx.rx_enables + microzig.fx.tx_enables;
        _ = microzig.Fixture.dispatch(.TIMER3, timer_interrupt);
        try std.testing.expectEqual(enables, microzig.fx.rx_enables + microzig.fx.tx_enables);
    }
}

test "coex driver: a maximum non-ACK still on air at the cutoff stops inside its TX grant" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
    defer owner = null;
    try coex_test_tx_to_ack(iface, &r, 0);
    microzig.fx.timer_step = 0;
    const cutoff = r.sender_ack_cutoff();
    const address = cutoff -% 1;
    microzig.Fixture.advance(address);
    test_frame(&r, &@as([Interface.max_frame_len]u8, @splat(0)));
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.advance(cutoff);
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(.off, r.phase);
    try std.testing.expectEqual(.Disabled, radio.STATE.read().STATE);
    try std.testing.expect(coex.remaining(cutoff, r.coexistence().read_timing().margin) != 0);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    try std.testing.expect(iface.poll().? == .tx_started);
    try std.testing.expectEqual(.no_ack, iface.poll().?.tx_done.status);
    try std.testing.expect(!r.quarantined);
}

test "coex driver: a grant admits TX at its budget and extends one tick below it" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |short_by| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
        defer owner = null;
        try iface.receive(25);
        fake_start_slot();
        microzig.fx.timer_step = 0;
        const left: u32 = coex.tx_overhead_us + 40 + (@as(u32, test_ack_request.len) + 8) * 32 + ack_wait_us + phy.rx_end_delay_us;
        r.coexistence().timing.margin = microzig.fx.tick +% (left - short_by);
        try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .csma_ca = false });
        try std.testing.expectEqual(@as(usize, if (short_by == 0) 1 else 0), microzig.fx.tx_enables);
        try std.testing.expectEqual(short_by != 0, r.coexistence().action == .extend);
    }
}

fn reveal_coex_end() void {
    std.debug.assert(microzig.Fixture.reveal_latch(&radio.EVENTS_END));
}

test "coex driver: masked BCMATCH and END are decided by RADIO in RX and stopping" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |stopping| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .pan_id = 0x1234, .short_address = 3 });
        defer owner = null;
        try iface.receive(25);
        fake_start_slot();
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&r, &test_ack_request);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        if (stopping) {
            const mask = CoexMask.take(.test_fixture).?;
            defer mask.leave();
            r.transition(.rx);
            try std.testing.expectEqual(.stopping, r.phase);
        }
        microzig.Fixture.advance(r.coexistence().read_timing().margin -% (coex.mask_max_us + 125));
        const mask = CoexMask.take(.test_fixture).?;
        microzig.Fixture.raise(&radio.EVENTS_BCMATCH);
        try std.testing.expect(!microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        try std.testing.expect(r.resolve());
        try std.testing.expectEqual(1, radio.EVENTS_BCMATCH.raw);
        mask.leave();
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        try std.testing.expectEqual(.header, r.coexistence().extension.?.purpose);
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
        // The frame itself fits, but its ACK still needs a separate decision.
        const end_mask = CoexMask.take(.test_fixture).?;
        if (stopping) microzig.Fixture.hold_latch(&radio.EVENTS_END);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(r.resolve());
        try std.testing.expectEqual(1, radio.EVENTS_DISABLED.raw);
        try std.testing.expectEqual(0, r.queued);
        end_mask.leave();
        microzig.cpu.interrupt.set_pending(.TIMER3);
        try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
        try std.testing.expectEqual(@intFromBool(!stopping), radio.EVENTS_END.raw);
        if (stopping) microzig.fx.on_end_read = reveal_coex_end;
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        try std.testing.expectEqual(.ack, r.coexistence().extension.?.purpose);
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
        try std.testing.expect(!iface.poll().?.rx.ack_sent);
    }
}

test "coex driver: CC0 and occupied CC1 or CC2 deliver procedure denial to CSMA" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]u2{ slot_margin_cc, slot_extend_cc, slot_kick_cc }) |cc| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
        defer owner = null;
        try iface.receive(25);
        fake_start_slot();
        microzig.fx.timer_step = 0;
        _ = coex_test_margin(&r, coex.extension_lead_us + 1);
        try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .max_csma_backoffs = 0 });
        try std.testing.expect(r.coexistence().action == .extend);
        if (cc != slot_margin_cc) r.coexistence().extension = .{ .length = coex.idle_us, .purpose = .idle };
        microzig.Fixture.advance_to_slot_compare(cc);
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
        try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
        try std.testing.expectEqual(1, r.tx.backoffs);
        try std.testing.expectEqual(4, r.tx.be);
        try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status);
    }
}

fn coex_test_notify(context: ?*anyopaque) void {
    std.debug.assert(sdc.fake.handler);
    const calls: *u32 = @ptrCast(@alignCast(context.?));
    calls.* += 1;
}

test "coex driver: retired TIMER3 delivers notify for close, disabled polling and hook swaps" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    var calls: u32 = 0;
    const notify: Interface.Notify = .{ .context = &calls, .call = coex_test_notify };
    iface.set_notify(notify);
    try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .csma_ca = false });
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_CLOSED);
    coex_service();
    try std.testing.expect(!microzig.fx.timer_running);
    try std.testing.expectEqual(0, calls);
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(1, calls);
    r.record_fault(.clock_stalled);
    try std.testing.expect(iface.poll().? == .fault);
    try std.testing.expectEqual(1, calls);
    iface.set_notify(null);
    iface.set_notify(notify);
    try std.testing.expectEqual(1, calls);
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(2, calls);
}

test "coex driver: RSSI timeout and retune leave later listening requests NORMAL" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |retune| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .coex_priority = .escalate_starved, .t_defer_us = 20_000 });
        defer owner = null;
        try std.testing.expectError(error.Busy, iface.rssi());
        const expiry = r.coexistence().rssi_intent.?.expiry;
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED);
        coex_service();
        microzig.Fixture.advance(expiry -% 9_000);
        coex_service();
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_PRIORITY_HIGH, r.coexistence().request.params.earliest.priority);
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED);
        coex_service();
        if (!retune) microzig.Fixture.advance(expiry +% 1);
        try iface.receive(25);
        if (retune) microzig.Fixture.advance(r.coexistence().request_after.?);
        coex_service();
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_PRIORITY_NORMAL, r.coexistence().request.params.earliest.priority);
        try std.testing.expectEqual(null, r.coexistence().rssi_intent);
    }
}

const coex_test_granted_phases = std.meta.tags(Phase);

fn coex_test_live_phase(r: *Radio, phase: Phase) !Interface {
    const iface = try coex_test_begin(r, .{ .pan_id = 0x1234, .short_address = 3, .rx_on_when_idle = phase != .off });
    switch (phase) {
        .off => {
            try iface.receive(25);
            fake_start_slot();
            try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .csma_ca = false });
            try std.testing.expect(r.coexistence().waiting_for_procedure);
        },
        .tx => try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .csma_ca = false }),
        .tx_cca => try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .max_csma_backoffs = 0 }),
        .backoff => {
            _ = seed_test_backoff(r);
            try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25 });
        },
        .ack_rx => try coex_test_tx_to_ack(iface, r, 0),
        .ack_drain => unreachable, // Only the standalone driver retains a sender ACK past the cutoff.
        .rx, .auto_ack, .stopping => {
            try iface.receive(25);
            fake_start_slot();
            microzig.Fixture.dispatch_ready_rx();
            test_frame(r, &test_ack_request);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
            if (phase == .auto_ack) {
                if (enhanced) _ = coex_test_margin(r, coex.ack_us + coex.mask_max_us + 250);
                microzig.Fixture.advance(microzig.fx.tick +% 200);
                microzig.Fixture.raise(&radio.EVENTS_END);
                try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
            } else if (phase == .stopping) {
                const mask = CoexMask.take(.test_fixture).?;
                defer mask.leave();
                r.transition(.rx);
            }
        },
        .ed => try iface.energy_scan(25, 256),
        .cca => try iface.cca(),
    }
    if (r.coexistence().session.get() == .requested) fake_start_slot();
    try std.testing.expectEqual(.granted, r.coexistence().session.get());
    try std.testing.expectEqual(phase, r.phase);
    return iface;
}

test "coex driver: live radio phases keep entry ownership under a grant" {
    if (!coex_enabled) return error.SkipZigTest;
    for (coex_test_granted_phases) |phase| {
        if (phase == .ack_drain) continue; // Standalone sender ACK phase.
        var r: Radio = undefined;
        const iface = try coex_test_live_phase(&r, phase);
        defer owner = null;
        try std.testing.expectError(error.Busy, r.init(.{}));
        try iface.enable();
        const receive_result = iface.receive(25);
        if (phase == .stopping or phase == .rx) {
            try receive_result;
        } else {
            try std.testing.expectError(error.Busy, receive_result);
        }
        const rssi_error = if (phase == .rx or phase == .stopping or phase == .auto_ack) error.Busy else error.InvalidState;
        try std.testing.expectError(rssi_error, iface.rssi());
        try std.testing.expectError(error.Busy, iface.transmit(&.{ .bytes = &test_unicast, .channel = 25 }));
        try std.testing.expectError(error.Busy, iface.cca());
        try std.testing.expectError(error.Busy, iface.energy_scan(25, 128));
        // Settings at the same tick share one generation. No RF event is
        // injected while checking entries against the current owner.
        microzig.fx.timer_step = 0;
        try r.configure(.{ .pan_id = 0x1234, .short_address = 3 });
        try iface.set_rx_on_when_idle(true);
        try iface.set_tx_power(-4);
        try iface.set_cca_threshold(-80);
        iface.set_pan_id(0x1234);
        iface.set_short_address(3);
        iface.set_extended_address(.{ 1, 2, 3, 4, 5, 6, 7, 8 });
        iface.set_pan_coordinator(true);
        iface.set_promiscuous(false);
        try iface.set_deliver_bad_fcs(true);
        try iface.set_src_match_enabled(true);
        try iface.add_src_match(.{ .short = 0xaa });
        try iface.remove_src_match(.{ .short = 0xaa });
        try iface.clear_src_match(.short);
        try std.testing.expect(!iface.get_promiscuous());
        try std.testing.expectEqual(-80, try iface.get_cca_threshold());
        try std.testing.expectEqual(enhanced, iface.vtable.receive_at != null);
        _ = r.ieee802154_radio();
        _ = iface.state();
        _ = iface.capabilities();
        _ = iface.receive_sensitivity();
        _ = iface.now_us();
        _ = iface.fault_pending();
        _ = r.coex_stats();
        _ = r.queued_event_count();
        iface.set_notify(null);
        try std.testing.expectEqual(-4, iface.get_tx_power());
        try std.testing.expectError(error.Timeout, iface.receive_blocking(0, null));
        try std.testing.expectError(error.Timeout, iface.transmit_blocking(&.{ .bytes = &test_unicast, .channel = 25 }, 0, null));
        try std.testing.expectError(error.Timeout, iface.energy_scan_blocking(25, 128, 0, null));
        try std.testing.expectError(error.Timeout, iface.cca_blocking(0, null));
        _ = iface.poll();
        try std.testing.expectEqual(phase, r.phase);
    }
}

test "coex driver: active radio phases retire on sleep disable and deinit" {
    if (!coex_enabled) return error.SkipZigTest;
    for (coex_test_granted_phases) |phase| {
        if (phase == .ack_drain) continue; // Standalone sender ACK phase.
        for ([_]enum { sleep, disable, deinit }{ .sleep, .disable, .deinit }) |entry| {
            var r: Radio = undefined;
            defer owner = null;
            const iface = try coex_test_live_phase(&r, phase);
            microzig.fx.on_kick_write = fake_schedule_kick;
            switch (entry) {
                .sleep => try iface.sleep(),
                .disable => try iface.disable(),
                .deinit => {
                    // One Busy can preserve earlier results, and another
                    // can preserve the terminals produced by stopping.
                    for (0..3) |_| {
                        r.deinit() catch |err| {
                            try std.testing.expectEqual(error.Busy, err);
                            while (iface.poll() != null) {}
                            continue;
                        };
                        break;
                    }
                    try std.testing.expectEqual(null, owner);
                },
            }
            try std.testing.expectEqual(.off, r.phase);
            try std.testing.expectEqual(if (entry == .deinit) coex.Phase.closed else .ending_wait_idle, r.coexistence().session.get());
            try std.testing.expectEqual(0, peripherals.PPI.CHEN.raw & slot_ppi_mask);
            try std.testing.expectEqual(0, timer0.INTENSET.raw & 0x000f_0000);
        }
    }
}

test "coex driver: startup failure pends notify through TIMER3 with peripheral sources disabled" {
    if (!coex_enabled) return error.SkipZigTest;
    microzig.Fixture.reset();
    sdc.fake = .{};
    owner = null;
    defer owner = null;
    var r: Radio = undefined;
    try r.init(.{});
    const iface = r.ieee802154_radio();
    var calls: u32 = 0;
    iface.set_notify(.{ .context = &calls, .call = coex_test_notify });
    timer3.start();
    microzig.fx.timer_retirement_stalls = true;
    try std.testing.expectError(error.HardwareFault, iface.enable());
    try std.testing.expectEqual(0, calls);
    try std.testing.expectEqual(0, timer.INTENSET.raw);
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(1, calls);
}

test "coex driver: completing a high-priority RSSI sample cannot escalate idle RX" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .coex_priority = .escalate_starved, .t_defer_us = 20_000 });
    defer owner = null;
    // The idle continuation belongs to an admitted Receive.
    try iface.receive((Config{}).channel);
    try std.testing.expectError(error.Busy, iface.rssi());
    const expiry = r.coexistence().rssi_intent.?.expiry;
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED);
    coex_service();
    microzig.Fixture.advance(expiry -% 9_000);
    coex_service();
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_PRIORITY_HIGH, r.coexistence().request.params.earliest.priority);
    fake_start_slot();
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.advance(microzig.fx.tick +% 20);
    _ = try iface.rssi();
    try std.testing.expectEqual(null, r.coexistence().rssi_intent);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
    coex_service();
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_PRIORITY_NORMAL, r.coexistence().request.params.earliest.priority);
}

test "coex driver: cancelled CC1 owners leave no repeat TIMER3 interrupt" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { backoff, retune, tx, ed, cca }{ .backoff, .retune, .tx, .ed, .cca }) |kind| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false, .t_defer_us = 50 });
        defer owner = null;
        const cancelled = if (kind == .backoff) blk: {
            _ = seed_test_backoff(&r);
            try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25 });
            const backoff = r.backoff_tick.?;
            microzig.Fixture.advance(r.coexistence().defer_at.?);
            try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
            try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status);
            break :blk backoff;
        } else blk: {
            const cutoff = microzig.fx.tick +% 100;
            r.poll_response = .{ .channel = 25, .end_deadline = cutoff };
            r.arm_at(cutoff);
            switch (kind) {
                .retune => try iface.receive(26),
                .tx => try iface.transmit(&.{ .bytes = &test_unicast, .channel = 25, .csma_ca = false }),
                .ed => try iface.energy_scan(25, 128),
                .cca => try iface.cca(),
                .backoff => unreachable,
            }
            try std.testing.expectEqual(null, r.poll_response);
            break :blk cutoff;
        };
        try std.testing.expectEqual(null, r.deadline);
        microzig.Fixture.advance(cancelled +% 1);
        _ = microzig.Fixture.dispatch(.TIMER3, timer_interrupt);
        try std.testing.expect(!microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    }
}

test "coex driver: ownerless compare sources cannot repend their interrupt" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
    defer owner = null;
    inline for (0..6) |cc| {
        timer3.set_compare_interrupt(cc, true);
        microzig.Fixture.raise(&timer.EVENTS_COMPARE[cc]);
    }
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expect(!microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(0, timer.INTENSET.raw);

    try iface.receive(25);
    fake_start_slot();
    timer0.INTENSET.write_raw(1 << (16 + slot_now_cc));
    microzig.Fixture.inject_latch_only(&timer0.EVENTS_COMPARE[slot_now_cc]);
    const reply = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, reply.callback_action);
    try std.testing.expectEqual(0, timer0.INTENSET.raw & (1 << (16 + slot_now_cc)));
    try std.testing.expectEqual(0, timer0.EVENTS_COMPARE[slot_now_cc].raw);
}

fn coex_preempt_setting() void {
    std.debug.assert(fake_end_slot() == sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END);
    sdc.fake.handler = true;
    defer sdc.fake.handler = false;
    const iface = owner.?.ieee802154_radio();
    iface.set_short_address(0x3456);
    iface.add_src_match(.{ .short = 0x77 }) catch unreachable;
}

fn coex_schedule_preempt_setting() void {
    microzig.fx.on_unmask = coex_preempt_setting;
}

test "coex driver: settings cutover applies the private edit to the intervening ISR generation" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    for (1..RxSettingsVersions.capacity) |n| iface.set_pan_id(@intCast(n));
    try std.testing.expectEqual(RxSettingsVersions.capacity, r.rx_settings.count);
    microzig.fx.on_settings_publish = coex_schedule_preempt_setting;
    iface.set_pan_id(0x1234);
    const settings = r.rx_settings.current();
    try std.testing.expectEqual(0x1234, settings.config.pan_id);
    try std.testing.expectEqual(0x3456, settings.config.short_address);
    try std.testing.expectEqual(@as(?u16, 0x77), settings.sources.short[0]);
}

test "coex driver: prior slot refusal charges each later CSMA attempt once" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]coex.ExtensionPurpose{ .idle, .procedure }) |prior| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
        defer owner = null;
        try iface.receive(25);
        fake_start_slot();
        r.coexistence().extension = .{ .purpose = prior, .length = coex.min_extension_us };
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
        r.coexistence().timing.margin = microzig.fx.tick +% (coex.mask_max_us + 25);
        try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .max_csma_backoffs = 0 });
        try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status);
        try std.testing.expectEqual(1, r.tx.backoffs);
        try std.testing.expectEqual(4, r.tx.be);
        _ = microzig.Fixture.dispatch(.TIMER3, timer_interrupt);
        try std.testing.expectEqual(1, r.tx.backoffs);
    }
}

test "coex driver: idle refusal reaches a procedure queued before its result" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    microzig.fx.timer_step = 0;
    microzig.Fixture.advance_to_slot_compare(slot_extend_cc);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
    try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .max_csma_backoffs = 0 });
    try std.testing.expectEqual(.extend, std.meta.activeTag(r.coexistence().action));
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED).callback_action);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
    microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    const event = iface.poll() orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(.channel_access_failure, event.tx_done.status);
    try std.testing.expectEqual(1, r.tx.backoffs);
}

test "coex driver: a refused procedure charges its next backoff in the same grant" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |listen| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = listen, .min_be = 0, .max_be = 3 });
        defer owner = null;
        try iface.receive(25);
        fake_start_slot();
        try std.testing.expectEqual(.granted, r.coexistence().session.get());
        // Leave room for one backoff but not a TX with a sender ACK window.
        r.coexistence().timing.margin = microzig.fx.tick +% (coex.mask_max_us + 625);
        try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .max_csma_backoffs = 1 });
        try std.testing.expectEqual(.extend, std.meta.activeTag(r.coexistence().action));
        microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
        // Pick a one-unit second backoff so the denial and its next
        // attempt use distinct dispatches.
        for (0..64) |seed| {
            r.random = .init(seed);
            var preview = r.random;
            if (preview.random().int(u8) & 1 != 0) break;
        }
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
        try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
        try std.testing.expectEqual(1, r.tx.backoffs);
        microzig.Fixture.advance(r.backoff_tick.?);
        try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
        try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status);
        try std.testing.expectEqual(2, r.tx.backoffs);
        _ = microzig.Fixture.dispatch(.TIMER3, timer_interrupt);
        try std.testing.expectEqual(2, r.tx.backoffs);
    }
}

/// A seed whose first backoffs are zero for these random masks.
fn csma_zero_seed(masks: []const u8) u64 {
    return for (0..1_000_000) |seed| {
        var preview: std.Random.DefaultPrng = .init(seed);
        for (masks) |mask| {
            if (preview.random().int(u8) & mask != 0) break;
        } else break seed;
    } else unreachable;
}

test "coex driver: a run of zero backoffs after a refusal takes one mask hold per attempt" {
    if (!coex_enabled) return error.SkipZigTest;
    const Case = enum { interrupt, callback, two_resolves, listening_off, listening_on };
    for (std.enums.values(Case)) |case| for ([_]bool{ false, true }) |listen| {
        if (case == .listening_off and !listen or case == .listening_on and listen) continue;
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = listen, .min_be = 0, .max_be = 3 });
        defer owner = null;
        try iface.receive(25);
        fake_start_slot();
        r.coexistence().timing.margin = microzig.fx.tick +% (coex.mask_max_us + 625);
        try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .max_csma_backoffs = 4 });
        microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
        // The four backoffs after the refusal have exponents 1, 2, 3 and 3.
        r.random = .init(csma_zero_seed(&.{ 1, 3, 7, 7 }));
        if (case == .listening_off) try iface.set_rx_on_when_idle(false);
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
        // coex_denied asserts that no hold takes a second denial.
        if (case == .listening_on) try iface.set_rx_on_when_idle(true);
        while (r.operation == .tx) {
            const attempts = r.tx.backoffs;
            if (case == .two_resolves) {
                // A driver call may resolve more than once in its hold.
                const mask = CoexMask.take(.poll).?;
                defer mask.leave();
                for (0..2) |_| _ = r.resolve();
            } else if (case == .callback) {
                _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_RADIO);
            } else try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
            try std.testing.expectEqual(attempts + 1, r.tx.backoffs);
            try std.testing.expect(!r.coexistence().denied_in_hold);
        }
        try std.testing.expectEqual(5, r.tx.backoffs);
        try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status);
    };
}

test "coex driver: a START or END deferred past a refusal leaves the next zero backoff to a later hold" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |ending| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .csma_wait_for_slot = false, .min_be = 0, .max_be = 3 });
        defer owner = null;
        try iface.receive(25);
        if (ending) {
            fake_start_slot();
            r.coexistence().timing.margin = microzig.fx.tick +% (coex.mask_max_us + 625);
        }
        r.random = .init(csma_zero_seed(&.{ 0, 1, 3, 7, 7 }));
        try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .max_csma_backoffs = 4 });
        const attempts = r.tx.backoffs;
        try std.testing.expect(attempts < 4);
        {
            const mask = CoexMask.take(.timer_interrupt).?;
            defer mask.leave();
            try std.testing.expect(r.resolve());
            try std.testing.expectEqual(attempts + 1, r.tx.backoffs);
            if (ending) {
                microzig.Fixture.advance_to_slot_compare(slot_margin_cc);
                _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
                try std.testing.expect(r.coexistence().end_pending);
            } else {
                fake_start_slot();
                try std.testing.expect(r.coexistence().start_pending);
                r.coexistence().timing.margin = microzig.fx.tick +% (coex.mask_max_us + 625);
            }
        }
        try std.testing.expectEqual(!ending, r.coexistence().armed);
        try std.testing.expectEqual(attempts + 1, r.tx.backoffs);
        while (r.operation == .tx) {
            const before = r.tx.backoffs;
            try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
            try std.testing.expectEqual(before + 1, r.tx.backoffs);
        }
        try std.testing.expectEqual(5, r.tx.backoffs);
        try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status);
    }
}

test "coex driver: stalled TIMER3 with absent RSSIEND faults without spinning" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.advance(microzig.fx.tick +% 20);
    microzig.fx.timer_step = 0;
    microzig.fx.rssi_samples = false;
    try std.testing.expectError(error.Aborted, iface.rssi());
    try std.testing.expectEqual(.clock_stalled, iface.fault_pending().reason);
    try std.testing.expectEqual(.stop, std.meta.activeTag(r.coexistence().action));
}

test "coex driver: stalled TIMER0 bounds both END and DISABLED waits" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |missing_end| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{});
        defer owner = null;
        try iface.receive(25);
        fake_start_slot();
        microzig.Fixture.dispatch_ready_rx();
        microzig.fx.timer_step = 0;
        if (missing_end) {
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.inject_latch_only(&radio.EVENTS_DISABLED);
            try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
            try std.testing.expectEqual(.unexpected_disabled, iface.fault_pending().reason);
        } else {
            microzig.fx.disable_stalls = true;
            try std.testing.expectError(error.Aborted, iface.sleep());
            try std.testing.expectEqual(.radio_timeout, iface.fault_pending().reason);
        }
    }
}

test "coex driver: EINVAL resets through the public request path" {
    if (!coex_enabled or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    const linux = std.os.linux;
    const child = linux.fork();
    try std.testing.expectEqual(.SUCCESS, linux.errno(child));
    if (child == 0) {
        sdc.fake.reset_exit_code = 73;
        sdc.fake.request_rc = -sdc.NRF_EINVAL;
        iface.receive(25) catch linux.exit(75);
        linux.exit(74);
    }
    var status: i32 = 0;
    try std.testing.expectEqual(child, linux.waitpid(@intCast(child), &status, 0));
    try std.testing.expectEqual(73 << 8, status);
}

test "coex driver: TIMER0 callback enforces extension length and return slack boundaries" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]u32{ 199, 200 }) |length| {
        for ([_]u32{ 86, 87 }) |slack| {
            var r: Radio = undefined;
            const iface = try coex_test_begin(&r, .{});
            defer owner = null;
            try iface.receive(25);
            fake_start_slot();
            const timing = r.coexistence().read_timing();
            // Isolate the return validator. In a normal grant these
            // earlier compares would take priority over a late kick.
            timer0.INTENCLR.write_raw((1 << (16 + slot_margin_cc)) | (1 << (16 + slot_extend_cc)));
            microzig.Fixture.advance(microzig.fx.slot_origin +% (timing.end -% timing.start) -% slack -% coex.kick_us);
            try std.testing.expect(r.coexistence().kick(.{ .extend = .{ .length = length, .purpose = .idle } }));
            microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
            const reply = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
            const accepted = length == 200 and slack == 87;
            const expected: @TypeOf(reply.callback_action) = if (accepted) sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND else sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE;
            try std.testing.expectEqual(expected, reply.callback_action);
            if (accepted) try std.testing.expectEqual(length, reply.params.extend.length_us);
            try std.testing.expectEqual(0, timer0.INTENSET.raw & (1 << (16 + slot_kick_cc)));
        }
    }
}

test "coex driver: RADIO callback honors the exact ACK-arm extension boundary" {
    if (!coex_enabled) return error.SkipZigTest;
    const limit = coex.ack_extension_elapsed_limit_us;
    for ([_]u32{ limit - 1, limit }) |elapsed| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .short_address = 3, .pan_id = 0x1234 });
        defer owner = null;
        try iface.receive(25);
        fake_start_slot();
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&r, &test_ack_request);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        const end = r.coexistence().read_timing().margin -% (coex.mask_max_us + 125);
        microzig.Fixture.advance(end);
        microzig.Fixture.raise(&radio.EVENTS_END);
        microzig.fx.timer_step = 0;
        microzig.Fixture.advance(end +% elapsed);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        const accepted = elapsed < limit;
        const expected: @TypeOf(r.coexistence().response.callback_action) = if (accepted) sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND else sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE;
        try std.testing.expectEqual(expected, r.coexistence().response.callback_action);
        if (!accepted) try std.testing.expect(!iface.poll().?.rx.ack_sent);
    }
}

test "coex driver: public CCA ED and RSSI enforce the airtime boundary" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { cca, ed, rssi }{ .cca, .ed, .rssi }) |kind| {
        for ([_]u32{ 0, 1 }) |short_by| {
            var r: Radio = undefined;
            const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
            defer owner = null;
            try iface.receive(25);
            fake_start_slot();
            if (kind == .rssi) {
                microzig.Fixture.dispatch_ready_rx();
                microzig.Fixture.advance(microzig.fx.tick +% 20);
            }
            microzig.fx.timer_step = 0;
            const need: u32 = if (kind == .rssi) coex.rssi_ready_us else coex.measurement_us;
            const margin = coex_test_margin(&r, need);
            // Cross the admission boundary after the mask has accepted entry.
            sdc.fake.handler = true;
            if (short_by != 0) {
                microzig.fx.jump_after_capture = microzig.fx.capture_count + 1;
                microzig.fx.jump_tick = microzig.fx.tick +% 1;
            }
            switch (kind) {
                .cca => try iface.cca(),
                .ed => try iface.energy_scan(25, 128),
                .rssi => {
                    const result = iface.rssi();
                    if (short_by != 0) {
                        try std.testing.expectError(error.Busy, result);
                    } else {
                        _ = try result;
                        microzig.Fixture.advance(margin);
                        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
                        try std.testing.expect(!iface.fault_pending().pending);
                    }
                    continue;
                },
            }
            try std.testing.expectEqual(short_by != 0, r.coexistence().action == .extend);
            if (short_by == 0) try std.testing.expectEqual(if (kind == .cca) Phase.cca else .ed, r.phase);
        }
    }
}

test "coex driver: on-air deferral survives ACK wait and forbids another attempt" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { empty, wrong, late_phyend }{ .empty, .wrong, .late_phyend }) |path| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .coex_priority = .escalate_starved, .t_defer_us = 700 });
        defer owner = null;
        try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .csma_ca = false, .max_frame_retries = 1 });
        fake_start_slot();
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        const admission_deadline = r.coexistence().defer_at.?;
        microzig.Fixture.advance(microzig.fx.tick +% 40);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(microzig.fx.tick +% phy.tx_address_lead_us);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        const sfd_deadline = r.coexistence().defer_at.?;
        try std.testing.expect(phy.tick_reached(sfd_deadline, admission_deadline));
        try std.testing.expect(sfd_deadline != admission_deadline);
        microzig.Fixture.advance(microzig.fx.tick +% 500);
        const phyend = microzig.fx.tick;
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        if (path == .late_phyend) {
            microzig.Fixture.advance(phyend +% (ack_wait_us + phy.rx_end_delay_us + 1));
            try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        } else {
            try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
            microzig.Fixture.dispatch_ready_rx();
            microzig.Fixture.advance(sfd_deadline +% 1);
            _ = iface.now_us();
            try std.testing.expectEqual(sfd_deadline, r.coexistence().defer_at);
            if (path == .wrong) {
                test_frame(&r, &test_unicast);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                microzig.Fixture.advance(microzig.fx.tick +% 100);
                microzig.Fixture.raise(&radio.EVENTS_END);
                try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
            } else {
                microzig.Fixture.advance(r.sender_ack_cutoff());
                try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
            }
        }
        try std.testing.expectEqual(@as(usize, 1), microzig.fx.tx_starts);
        try std.testing.expectEqual(@as(u8, 1), r.tx.retries_left);
        try std.testing.expectEqual(null, r.coexistence().defer_at);
        try std.testing.expectEqual(1, r.coex_stats().deferral_expiries);
        try std.testing.expectEqual(.tx_started, std.meta.activeTag(iface.poll().?));
        try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status);
    }
}

test "coex driver: request pacing clears at TIMER3 restart and request age survives" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { eagain, blocked, cancelled, pending, pending_late }{ .eagain, .blocked, .cancelled, .pending, .pending_late }) |path| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false, .t_defer_us = 100 });
        defer owner = null;
        microzig.Fixture.advance(40_000);
        if (path == .eagain) sdc.fake.request_rc = -sdc.NRF_EAGAIN;
        try iface.receive(25);
        const requested_at = r.coexistence().requested_at;
        if (path == .blocked or path == .cancelled) {
            _ = sdc.signal(if (path == .blocked) sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED else sdc.MPSL_TIMESLOT_SIGNAL_CANCELLED);
            coex_service();
        }
        const survives_disable = path == .pending or path == .pending_late;
        if (!survives_disable) try std.testing.expect(r.coexistence().request_after.? > 40_000);
        try iface.disable();
        if (path == .pending_late) microzig.fx.boot_us_base += r.coexistence().request.params.earliest.timeout_us;
        try iface.enable();
        try std.testing.expectEqual(null, r.coexistence().request_after);
        if (survives_disable) {
            try std.testing.expectEqual(requested_at, r.coexistence().requested_at);
            _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED);
            coex_service();
            try std.testing.expectEqual(@as(u32, @intFromBool(path == .pending)), r.coex_stats().normal_timeout_blocked_early);
            try std.testing.expectEqual(@as(u32, @intFromBool(path == .pending_late)), r.coex_stats().normal_timeout_blocked_late);
        } else {
            sdc.fake.request_rc = 0;
            try iface.energy_scan(25, 128);
            try std.testing.expectEqual(2, sdc.fake.request_calls);
            try std.testing.expectEqual(.requested, r.coexistence().session.get());
        }
    }
}

test "coex driver: invalid callback return resets and overstayed returns for the MPSL assert" {
    if (!coex_enabled or @import("builtin").os.tag != .linux) return error.SkipZigTest;
    for (std.meta.tags(coex.Phase)) |phase| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{});
        defer owner = null;
        try fake_entry_phase(&r, iface, phase);
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_OVERSTAYED).callback_action);
        try std.testing.expectEqual(phase, r.coexistence().session.get());
        const linux = std.os.linux;
        const child = linux.fork();
        try std.testing.expectEqual(.SUCCESS, linux.errno(child));
        if (child == 0) {
            sdc.fake.reset_exit_code = 73;
            _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_INVALID_RETURN);
            linux.exit(74);
        }
        var status: i32 = 0;
        try std.testing.expectEqual(child, linux.waitpid(@intCast(child), &status, 0));
        try std.testing.expectEqual(73 << 8, status);
    }
}

test "coex driver: public Init falls back when the bounded entropy draw times out" {
    if (!coex_enabled) return error.SkipZigTest;
    microzig.Fixture.reset();
    sdc.fake = .{};
    owner = null;
    defer owner = null;
    microzig.fx.entropy_unavailable = true;
    var r: Radio = undefined;
    try r.init(.{});
    try std.testing.expectEqual(1, r.coex_stats().entropy_fallbacks);
    try std.testing.expectEqual(.idle, r.coexistence().session.get());
    try std.testing.expectEqual(0, microzig.fx.tick);
}

fn coex_test_margin(r: *Radio, remaining: u32) u32 {
    const margin = microzig.fx.tick +% remaining;
    const timing = &r.coexistence().timing;
    timing.margin = margin;
    timing.end = margin +% coex.margin_us;
    r.coex_program_slot_timers();
    return margin;
}

test "coex driver: exact TX CCA ED and ACK budgets cover terminal service at CC0" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { tx, tx_cca, cca, ed, auto_ack }{ .tx, .tx_cca, .cca, .ed, .auto_ack }) |procedure| {
        for ([_]u32{ 0, 1 }) |short_by| {
            var r: Radio = undefined;
            const iface = try coex_test_begin(&r, .{ .pan_id = 0x1234, .short_address = 3 });
            defer owner = null;
            try iface.receive(25);
            fake_start_slot();
            microzig.Fixture.dispatch_ready_rx();
            if (procedure == .auto_ack) {
                test_frame(&r, &test_ack_request);
                microzig.Fixture.advance(microzig.fx.tick +% 50);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                microzig.Fixture.advance(microzig.fx.tick +% 400);
            }
            microzig.fx.timer_step = 0;
            const admission = microzig.fx.tick;
            const tx_air_us = 40 + (@as(u32, test_unicast.len) + 8) * 32;
            const need = switch (procedure) {
                .tx => coex.tx_overhead_us + tx_air_us,
                .tx_cca => coex.tx_overhead_us + tx_air_us + coex.measurement_air_us,
                .cca, .ed => coex.measurement_us,
                .auto_ack => coex.ack_us,
            };
            const margin = coex_test_margin(&r, need - short_by);
            switch (procedure) {
                .tx, .tx_cca => try iface.transmit(&.{
                    .bytes = &test_unicast,
                    .channel = 25,
                    .csma_ca = procedure == .tx_cca,
                    .max_csma_backoffs = 0,
                }),
                .cca => try iface.cca(),
                .ed => try iface.energy_scan(25, 128),
                .auto_ack => {
                    microzig.Fixture.raise(&radio.EVENTS_END);
                    // Reading the captures and slot clock may consume ticks
                    // without changing the one-tick admission deficit.
                    if (short_by != 0) microzig.fx.timer_step = 1;
                    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
                },
            }
            if (short_by != 0) {
                if (procedure == .auto_ack) {
                    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, r.coexistence().response.callback_action);
                } else {
                    microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
                    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
                }
                continue;
            }
            switch (procedure) {
                .tx, .tx_cca => {
                    var ready = admission +% (coex.setup_us + 40);
                    if (procedure == .tx_cca) {
                        microzig.Fixture.advance(ready);
                        microzig.Fixture.dispatch_ready_rx();
                        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
                        microzig.Fixture.advance(ready +% 128);
                        microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
                        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
                        ready +%= coex.measurement_air_us;
                    }
                    microzig.Fixture.advance(ready);
                    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
                    microzig.Fixture.advance(ready +% coex.service_us);
                    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
                    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                    microzig.Fixture.advance(margin -% coex.service_us);
                    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                },
                .cca, .ed => {
                    microzig.Fixture.advance(admission +% (coex.setup_us + 40));
                    microzig.Fixture.dispatch_ready_rx();
                    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
                    microzig.Fixture.advance(margin -% coex.service_us);
                    if (procedure == .ed) microzig.Fixture.raise(&radio.EVENTS_EDEND) else microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
                },
                .auto_ack => {
                    try std.testing.expectEqual(.auto_ack, r.phase);
                    microzig.Fixture.advance(admission +% phy.ack_txen_us);
                    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
                    microzig.Fixture.advance(margin -% coex.service_us);
                    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                },
            }
            microzig.Fixture.advance(margin);
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
            try std.testing.expect(!iface.fault_pending().pending);
            const first = iface.poll() orelse return error.TestExpectedEqual;
            switch (procedure) {
                .tx, .tx_cca => {
                    try std.testing.expectEqual(.tx_started, std.meta.activeTag(first));
                    try std.testing.expectEqual(.sent, iface.poll().?.tx_done.status);
                },
                .cca => try std.testing.expect(try first.cca_done),
                .ed => try std.testing.expectEqual(.energy_scan_done, std.meta.activeTag(first)),
                .auto_ack => try std.testing.expect(first.rx.ack_sent),
            }
        }
    }
}

fn coex_complete_blocking_operation() void {
    switch (owner.?.phase) {
        .rx => {
            microzig.Fixture.dispatch_ready_rx();
            test_frame(owner.?, &test_unicast);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(microzig.fx.tick +% 300);
            microzig.Fixture.raise(&radio.EVENTS_END);
        },
        .tx => {
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            std.debug.assert(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(microzig.fx.tick +% 300);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        },
        .cca, .ed => {
            microzig.Fixture.dispatch_ready_rx();
            std.debug.assert(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
            microzig.Fixture.advance(microzig.fx.tick +% 128);
            if (owner.?.phase == .ed) microzig.Fixture.raise(&radio.EVENTS_EDEND) else microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
        },
        else => unreachable,
    }
    std.debug.assert(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
}

fn coex_start_blocking_operation() void {
    sdc.fake.after_request_hook = null;
    fake_start_slot();
    microzig.fx.on_ble_service = coex_complete_blocking_operation;
}

test "coex driver: blocking wrappers pump real grant submissions and completions" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { rx, tx, cca, ed }{ .rx, .tx, .cca, .ed }) |procedure| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false, .pan_id = 0x1234, .short_address = 3 });
        defer owner = null;
        const request: Interface.TxRequest = .{ .bytes = &test_unicast, .channel = 25, .csma_ca = false };
        switch (procedure) {
            .rx => try std.testing.expectError(error.Timeout, iface.receive_blocking(0, null)),
            .tx => try std.testing.expectError(error.Timeout, iface.transmit_blocking(&request, 0, null)),
            .cca => try std.testing.expectError(error.Timeout, iface.cca_blocking(0, null)),
            .ed => try std.testing.expectError(error.Timeout, iface.energy_scan_blocking(25, 128, 0, null)),
        }
        try std.testing.expectEqual(0, sdc.fake.request_calls);
        sdc.fake.after_request_hook = coex_start_blocking_operation;
        switch (procedure) {
            .rx => {
                try iface.receive(25);
                const frame = try iface.receive_blocking(10_000, null);
                try std.testing.expectEqualSlices(u8, &test_unicast, frame.bytes);
            },
            .tx => try std.testing.expectEqual(.sent, (try iface.transmit_blocking(&request, 10_000, null)).status),
            .cca => try std.testing.expect(try iface.cca_blocking(10_000, null)),
            .ed => _ = try iface.energy_scan_blocking(25, 128, 10_000, null),
        }
        try std.testing.expectEqual(1, sdc.fake.request_calls);
        try std.testing.expect(!iface.fault_pending().pending);
    }
}

test "coex driver: expired RSSI intent retires its RXREADY wake" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .t_defer_us = 100, .rx_on_when_idle = false });
    defer owner = null;
    try std.testing.expectError(error.Busy, iface.rssi());
    fake_start_slot();
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(.Enabled, radio.INTENSET.read().RXREADY);
    microzig.Fixture.advance(r.coexistence().rssi_intent.?.expiry);
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(.Disabled, radio.INTENSET.read().RXREADY);
    try std.testing.expectError(error.Timeout, iface.rssi());
}

test "coex driver: START gives TIMER3 no more time than TIMER0" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    const timing = r.coexistence().read_timing();
    try std.testing.expect(phy.tick_reached(microzig.fx.slot_origin, timing.start));
    try std.testing.expectEqual(timing.margin -% timing.start, timer0.CC[slot_margin_cc].raw);
}

test "coex driver: stopped time bounds timer startup slot stop and session closure" {
    if (!coex_enabled) return error.SkipZigTest;
    microzig.Fixture.reset();
    sdc.fake = .{};
    owner = null;
    defer owner = null;
    var r: Radio = undefined;
    try r.init(.{});
    const iface = r.ieee802154_radio();
    microzig.fx.timer_step = 0;
    try std.testing.expectError(error.HardwareFault, iface.enable());
    try std.testing.expectEqual(.clock_stalled, iface.fault_pending().reason);
    try std.testing.expectEqual(0, sdc.fake.hfclk_users);
    try std.testing.expectEqual(.fault, std.meta.activeTag(iface.poll().?));

    if (@import("builtin").os.tag != .linux) return;
    const linux = std.os.linux;
    for ([_]enum { stop, close }{ .stop, .close }) |wait_kind| {
        const child = linux.fork();
        try std.testing.expectEqual(.SUCCESS, linux.errno(child));
        if (child == 0) {
            switch (wait_kind) {
                .stop => {
                    var active: Radio = undefined;
                    const active_iface = coex_test_begin(&active, .{}) catch linux.exit(75);
                    active_iface.receive(25) catch linux.exit(76);
                    fake_start_slot();
                    microzig.fx.timer_step = 0;
                    sdc.fake.reset_exit_code = 73;
                    active_iface.disable() catch linux.exit(77);
                },
                .close => {
                    sdc.fake.reset_exit_code = 73;
                    sdc.fake.close_stalls = true;
                    r.deinit() catch linux.exit(75);
                },
            }
            linux.exit(74);
        }
        var status: i32 = 0;
        try std.testing.expectEqual(child, linux.waitpid(@intCast(child), &status, 0));
        try std.testing.expectEqual(73 << 8, status);
    }
}

test "coex driver: ED sample progress and peak carry to the next grant" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
    defer owner = null;
    try iface.energy_scan(25, 256);
    const admitted = r.coexistence().defer_at.?;
    fake_start_slot();
    microzig.Fixture.advance(microzig.fx.tick +% 40);
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    // The current sample can finish, but another sample cannot be admitted.
    _ = coex_test_margin(&r, coex.measurement_us - 1);
    microzig.Fixture.advance(microzig.fx.tick +% 128);
    radio.EDSAMPLE.write(.{ .EDLVL = 65 });
    microzig.Fixture.raise(&radio.EVENTS_EDEND);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    try std.testing.expectEqual(@as(u32, 1), r.ed_samples);
    const progress = r.coexistence().defer_at.?;
    const peak = r.coexistence().ed_peak;
    try std.testing.expect(progress != admitted and phy.tick_reached(progress, admitted));
    try std.testing.expect(r.coexistence().waiting_for_procedure);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
    coex_service();
    fake_start_slot();
    try std.testing.expectEqual(progress, r.coexistence().defer_at);
    try std.testing.expectEqual(peak, r.coexistence().ed_peak);
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    microzig.Fixture.advance(microzig.fx.tick +% 128);
    radio.EDSAMPLE.write(.{ .EDLVL = 10 });
    microzig.Fixture.raise(&radio.EVENTS_EDEND);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    try std.testing.expectEqual(peak, iface.poll().?.energy_scan_done);
    try std.testing.expectEqual(null, r.coexistence().defer_at);
}

test "coex driver: extension readmission leaves the pending RX replacement as sole arm owner" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .promiscuous = true });
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&r, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_END);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_RADIO);
    try std.testing.expectEqual(Phase.rx, r.rx_replacement.?);
    r.coexistence().extension = .{ .purpose = .procedure, .length = coex.idle_us };
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_SUCCEEDED);
    const arms = microzig.fx.rxen_writes;
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(arms + 1, microzig.fx.rxen_writes);
    try std.testing.expect(!iface.fault_pending().pending);
}

test "coex driver: Deinit releases a faulted session after RADIO and TIMER retirement" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.inject_unexpected_disabled();
    microzig.fx.on_kick_write = fake_schedule_kick;
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_RADIO);
    try std.testing.expectEqual(.unexpected_disabled, iface.poll().?.fault.reason);
    try r.deinit();
    try std.testing.expectEqual(1, sdc.fake.close_calls);
    try std.testing.expectEqual(0, sdc.fake.hfclk_users);

    try r.init(.{});
    try iface.enable();
    try iface.receive(25);
    fake_start_slot();
    try std.testing.expectEqual(.granted, r.coexistence().session.get());
    try std.testing.expect(r.coexistence().armed);
    try std.testing.expect(!iface.fault_pending().pending);
}

fn grant_during_readmit() void {
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_SUCCEEDED);
}

test "coex driver: readmission time samples after acquiring a preempting grant" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    const slot = r.coexistence();
    slot.extension = .{ .purpose = .procedure, .length = coex.idle_us };
    microzig.fx.on_capture = .{ .number = microzig.fx.capture_count + 4, .call = grant_during_readmit };
    microzig.cpu.interrupt.set_pending(.TIMER3);
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(null, slot.extension);
    try std.testing.expect(r.coex_stats().longest_readmit_us < coex.mask_max_us);
}

test "coex driver: a replaced timer compare cannot consume its new deadline" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    // An old match can latch while EXTEND_SUCCEEDED reprograms a CC.
    // The new compare is armed but has not fired.
    microzig.Fixture.inject_latch_only(&timer0.EVENTS_COMPARE[slot_margin_cc]);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
    try std.testing.expectEqual(.granted, r.coexistence().session.get());
    try std.testing.expectEqual(0, r.coex_stats().longest_timer_entry_us);
    try std.testing.expectEqual(0, r.coex_stats().unexpected_timer_signals);
    try std.testing.expect(timer0.INTENSET.raw & (1 << (16 + slot_margin_cc)) != 0);

    // A disabled compare can latch without interrupting. When CC2 finally
    // interrupts, the disabled source must not add a millisecond of latency.
    timer0.INTENCLR.write_raw(1 << (16 + slot_extend_cc));
    const disabled_deadline = slot_now() +% 1;
    timer0.CC[slot_extend_cc].write_raw(disabled_deadline);
    microzig.Fixture.advance(microzig.fx.slot_origin +% disabled_deadline +% 1029);
    try std.testing.expect(timer0.EVENTS_COMPARE[slot_extend_cc].raw != 0);
    try std.testing.expect(r.coexistence().kick(.{ .extend = .{ .purpose = .idle, .length = coex.min_extension_us } }));
    microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
    const stats = r.coex_stats();
    try std.testing.expectEqual(0, stats.longest_timer_entry_us);
    try std.testing.expectEqual(slot_extend_cc, stats.longest_stale_timer_entry.?.compare);
    try std.testing.expectEqual(.stale_disabled, stats.longest_stale_timer_entry.?.source);
    try std.testing.expectEqual(null, stats.longest_stale_timer_entry.?.armed_at_us);
    try std.testing.expectEqual(null, stats.longest_stale_timer_entry.?.compare_at_us);
    try std.testing.expectEqual(slot_kick_cc, stats.longest_timer_entry.?.compare);
    try std.testing.expectEqual(.armed, stats.longest_timer_entry.?.source);
    try std.testing.expect(stats.longest_timer_entry.?.armed_at_us != null);
}

fn slow_coex_test_notify(_: ?*anyopaque) void {
    microzig.Fixture.advance(microzig.fx.tick +% coex.mask_max_us);
}

test "coex driver: notification work cannot extend the RADIO mask hold" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    iface.set_notify(.{ .context = null, .call = slow_coex_test_notify });
    const before = microzig.fx.tick;
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expect(microzig.fx.tick -% before >= coex.mask_max_us);
    try std.testing.expect(r.coex_stats().longest_mask_us < coex.mask_max_us);
}

test "coex driver: idle extensions grow after grants and fall back once on refusal" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();

    for ([_]u32{ coex.idle_us, 2 * coex.idle_us }) |length| {
        microzig.Fixture.advance_to_slot_compare(slot_extend_cc);
        const result = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, result.callback_action);
        try std.testing.expectEqual(length, result.params.extend.length_us);
        if (length == coex.idle_us) _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_SUCCEEDED);
    }
    const fallback = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, fallback.callback_action);
    try std.testing.expectEqual(coex.min_extension_us, fallback.params.extend.length_us);
    const refused = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, refused.callback_action);
    try std.testing.expect(r.coexistence().extension_refused);
}

test "coex driver: delayed idle refusal and minimum grant catch up a missed CC1" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |can_continue| {
        var r: Radio = undefined;
        const iface = try coex_test_begin(&r, .{});
        defer owner = null;
        try iface.receive(25);
        fake_start_slot();
        const slot = r.coexistence();
        if (!can_continue) slot.timing.age_limit = slot.timing.end +% (2 * coex.min_extension_us - 1);

        microzig.Fixture.advance_to_slot_compare(slot_extend_cc);
        microzig.Fixture.advance(microzig.fx.tick +% 208);
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
        microzig.Fixture.advance(microzig.fx.tick +% coex.extension_processing_us);
        const retry = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, retry.callback_action);
        try std.testing.expectEqual(coex.min_extension_us, retry.params.extend.length_us);

        microzig.Fixture.advance(microzig.fx.tick +% coex.extension_processing_us);
        const now = slot_now();
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_SUCCEEDED).callback_action);
        try std.testing.expect(slot.listening);
        const ideal = slot.timing.margin -% slot.timing.start -% coex.extension_lead_us;
        try std.testing.expect(phy.tick_reached(now, ideal));
        try std.testing.expectEqual(can_continue, timer0.INTENSET.raw & (1 << (16 + slot_extend_cc)) != 0);
        if (can_continue) {
            const catch_up = timer0.CC[slot_extend_cc].raw;
            try std.testing.expect(!phy.tick_reached(now, catch_up));
            try std.testing.expect(!phy.tick_reached(catch_up, timer0.CC[slot_margin_cc].raw));
            microzig.Fixture.advance_to_slot_compare(slot_extend_cc);
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
        }
    }
}

test "coex driver: listening observation requires a granted RX-ready arm" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    defer owner = null;
    const iface = try coex_test_begin(&r, .{});
    try iface.receive(25);
    try std.testing.expectEqual(null, r.rx_listen_observation());
    fake_start_slot();
    try std.testing.expectEqual(null, r.rx_listen_observation());
    microzig.Fixture.dispatch_ready_rx();
    const first = r.rx_listen_observation().?;
    microzig.Fixture.advance(microzig.fx.tick +% 40);
    const later = r.rx_listen_observation().?;
    try std.testing.expectEqual(first.ready_us, later.ready_us);
    try std.testing.expect(later.through_us >= first.through_us + 40);
    _ = fake_end_slot();
    try std.testing.expectEqual(null, r.rx_listen_observation());
}

fn reveal_ack_disabled_after_stop() void {
    std.debug.assert(microzig.Fixture.reveal_latch(&radio.EVENTS_DISABLED));
}

test "coex driver: ACK cutoff preserves a timely END capture hidden across DISABLED" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |slot_end| {
        for ([_]bool{ true, false }) |timely| {
            var r: Radio = undefined;
            const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
            defer owner = null;
            try coex_test_tx_to_ack(iface, &r, 0);
            microzig.fx.timer_step = 0;
            const cutoff = r.sender_ack_cutoff();
            microzig.Fixture.advance(cutoff -% 200);
            test_frame(&r, &.{ 0x02, 0, r.tx.sequence.? });
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(if (timely) cutoff -% 1 else cutoff +% 1);
            microzig.Fixture.hold_latch(&radio.EVENTS_END);
            microzig.Fixture.hold_latch(&radio.EVENTS_DISABLED);
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expectEqual(microzig.fx.tick, timer.CC[tx_sfd_cc].raw);
            microzig.Fixture.advance(cutoff +% 2);
            microzig.fx.on_radio_state_read = reveal_ack_disabled_after_stop;
            if (slot_end) {
                try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
            } else {
                try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
            }
            try std.testing.expect(microzig.fx.on_radio_state_read == null);
            try std.testing.expect(radio.EVENTS_END.raw == 0);
            try std.testing.expect(iface.poll().? == .tx_started);
            const done = iface.poll().?.tx_done;
            try std.testing.expectEqual(if (timely) Interface.TxStatus.acked else .no_ack, done.status);
            try std.testing.expect(!iface.fault_pending().pending);
        }
    }
}

test "coex driver: slot teardown preserves an owned RX END capture hidden across DISABLED" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{ .promiscuous = true });
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&r, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    microzig.Fixture.hold_latch(&radio.EVENTS_END);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(radio.EVENTS_END.raw == 0 and radio.EVENTS_DISABLED.raw != 0);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    const result = iface.poll().?;
    try std.testing.expect(result == .rx);
    try std.testing.expectEqualSlices(u8, &test_unicast, result.rx.bytes);
}

test "coex driver: BLOCKED classification uses receipt time across delayed foreground service" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    const slot = r.coexistence();
    const timeout = slot.request.params.earliest.timeout_us;
    microzig.fx.boot_us_base += timeout - 100;
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_BLOCKED);
    microzig.fx.boot_us_base += 200;
    coex_service();
    try std.testing.expectEqual(1, slot.stats.normal_timeout_blocked_early);
    try std.testing.expectEqual(0, slot.stats.normal_timeout_blocked_late);

    microzig.Fixture.advance(slot.request_after.?);
    coex_service();
    const age = hal.time.get_time_since_boot().to_us() - slot.requested_at;
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_CANCELLED);
    microzig.fx.boot_us_base += 200;
    coex_service();
    try std.testing.expectEqual(@as(u32, @intCast(age)), slot.stats.last_cancelled_request_age_us.?);
}

test "coex driver: ordinary mask peak names the public entry that held it" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    // Advance during resolve, after poll has acquired the mask.
    microzig.fx.jump_on_capture = microzig.fx.capture_count + 3;
    microzig.fx.jump_tick = microzig.fx.tick +% 200;
    try std.testing.expectEqual(null, iface.poll());
    const stats = r.coex_stats();
    try std.testing.expectEqual(.poll, stats.longest_mask_site.?);
    try std.testing.expect(stats.longest_mask_us >= 190);
}

test "coex driver: TIMER0 diagnostics preserve a late armed compare and its slot ages" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    const iface = try coex_test_begin(&r, .{});
    defer owner = null;
    try iface.receive(25);
    fake_start_slot();
    try std.testing.expect(r.coexistence().kick(.{ .extend = .{ .purpose = .idle, .length = coex.min_extension_us } }));
    const deadline = timer0.CC[slot_kick_cc].raw;
    microzig.Fixture.advance(microzig.fx.slot_origin +% deadline +% 1029);
    try std.testing.expect(timer0.EVENTS_COMPARE[slot_kick_cc].raw != 0);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
    const stats = r.coex_stats();
    const entry = stats.longest_timer_entry.?;
    try std.testing.expectEqual(1029, stats.longest_timer_entry_us);
    try std.testing.expectEqual(slot_kick_cc, entry.compare);
    try std.testing.expectEqual(.armed, entry.source);
    try std.testing.expect(entry.armed_at_us.? < deadline);
    try std.testing.expectEqual(deadline, entry.compare_at_us);
    try std.testing.expectEqual(deadline +% 1029, entry.entry_at_us);
    try std.testing.expectEqual(null, stats.longest_stale_timer_entry);
}

test "coex driver: public RX stops reconcile a timely END hidden across DISABLED" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { disable, deinit, sleep, retune }{ .disable, .deinit, .sleep, .retune }) |stop| {
        var r: Radio = undefined;
        defer owner = null;
        const iface = try coex_test_begin(&r, .{ .pan_id = 0x1234, .short_address = 3 });
        try iface.receive(25);
        fake_start_slot();
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&r, &test_ack_request);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        try std.testing.expect(r.address_established);
        microzig.Fixture.advance(microzig.fx.tick +% 200);
        microzig.Fixture.hold_latch(&radio.EVENTS_END);
        microzig.Fixture.hold_latch(&radio.EVENTS_DISABLED);
        microzig.Fixture.raise(&radio.EVENTS_END);
        microzig.fx.on_radio_state_read = reveal_ack_disabled_after_stop;
        microzig.fx.on_kick_write = fake_schedule_kick;
        switch (stop) {
            .disable => try iface.disable(),
            .deinit => try std.testing.expectError(error.Busy, r.deinit()),
            .sleep => try iface.sleep(),
            .retune => try iface.receive(26),
        }
        try std.testing.expect(microzig.fx.on_radio_state_read == null);
        const event = iface.poll().?;
        try std.testing.expect(event == .rx);
        try std.testing.expectEqualSlices(u8, &test_ack_request, event.rx.bytes);
        try std.testing.expect(!event.rx.ack_sent);
        try std.testing.expect(iface.poll() == null);
        if (stop == .deinit) try r.deinit();
    }
}

test "coex driver: public sender ACK stops keep a timely matching capture" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { disable, deinit, sleep }{ .disable, .deinit, .sleep }) |stop| {
        var r: Radio = undefined;
        defer owner = null;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
        try coex_test_tx_to_ack(iface, &r, 1);
        try std.testing.expect(iface.poll().? == .tx_started);
        test_frame(&r, &.{ 2, 0, r.tx.sequence.? });
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(r.sender_ack_cutoff() -% 20);
        microzig.Fixture.hold_latch(&radio.EVENTS_END);
        microzig.Fixture.hold_latch(&radio.EVENTS_DISABLED);
        microzig.Fixture.raise(&radio.EVENTS_END);
        microzig.fx.on_radio_state_read = reveal_ack_disabled_after_stop;
        microzig.fx.on_kick_write = fake_schedule_kick;
        switch (stop) {
            .disable => try iface.disable(),
            .deinit => try std.testing.expectError(error.Busy, r.deinit()),
            .sleep => try iface.sleep(),
        }
        try std.testing.expect(microzig.fx.on_radio_state_read == null);
        try std.testing.expectEqual(.acked, iface.poll().?.tx_done.status);
        try std.testing.expect(iface.poll() == null);
        if (stop == .deinit) try r.deinit();
    }
}

test "coex driver: refused extension settles the departing RX owner before CSMA rearm" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |already_stopping| {
        var r: Radio = undefined;
        defer owner = null;
        const iface = try coex_test_live_phase(&r, .backoff);
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&r, &test_unicast);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        r.tx.max_backoffs = 0;
        r.backoff_tick = microzig.fx.tick +% 20;
        r.arm_at(r.backoff_tick.?);
        r.coexistence().extension = .{ .purpose = .header, .length = coex.idle_us, .frame_left = 1 };
        if (already_stopping) {
            const mask = CoexMask.take(.test_fixture).?;
            defer mask.leave();
            r.take_slot();
            r.transition(r.busy_assessment());
            try std.testing.expectEqual(.stopping, r.phase);
            try std.testing.expectEqual(.channel_access_failure, r.earned_tx_terminal().?);
        }
        microzig.Fixture.hold_latch(&radio.EVENTS_END);
        microzig.Fixture.raise(&radio.EVENTS_END);
        if (!already_stopping) microzig.Fixture.advance(r.backoff_tick.?);
        _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
        try std.testing.expectEqual(1, r.tx.backoffs);
        const rx = iface.poll() orelse return error.TestExpectedEqual;
        try std.testing.expect(rx == .rx);
        const terminal = iface.poll() orelse return error.TestExpectedEqual;
        try std.testing.expect(terminal == .tx_done);
        try std.testing.expectEqual(.channel_access_failure, terminal.tx_done.status);
        try std.testing.expectEqual(0, microzig.fx.cca_starts);
    }
}

test "coex driver: TIMER0 entry attributes no stale latch to a deadline crossing the observation" {
    if (!coex_enabled) return error.SkipZigTest;
    inline for ([_]u2{ slot_margin_cc, slot_extend_cc, slot_kick_cc }) |cc| {
        var r: Radio = undefined;
        defer owner = null;
        const iface = try coex_test_begin(&r, .{});
        try iface.receive(25);
        fake_start_slot();
        if (cc == slot_margin_cc) {
            // CC1 would normally have its own earlier delivery.
            timer0.INTENCLR.write_raw(1 << (16 + slot_extend_cc));
        }
        if (cc == slot_kick_cc) try std.testing.expect(r.coexistence().kick(.stop));
        const deadline = timer0.CC[cc].raw;
        microzig.Fixture.advance(microzig.fx.slot_origin +% deadline -% 1);
        // NVIC delivery of an old latch overlaps the replacement deadline.
        microzig.Fixture.inject_latch_only(&timer0.EVENTS_COMPARE[cc]);
        microzig.fx.slot_capture_step = 1;
        const reply = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
        try std.testing.expectEqual(if (cc == slot_extend_cc)
            sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND
        else
            sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, reply.callback_action);
        const stats = r.coex_stats();
        try std.testing.expectEqual(null, stats.longest_timer_entry);
        const entry = stats.longest_ambiguous_timer_entry.?;
        try std.testing.expectEqual(cc, entry.compare);
        try std.testing.expectEqual(deadline -% 1, entry.entry_at_us);
        try std.testing.expectEqual(null, entry.armed_at_us);
        try std.testing.expectEqual(null, entry.compare_at_us);
    }
}

test "coex driver: idle fallback contributes to the extension handler peak" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    defer owner = null;
    const iface = try coex_test_begin(&r, .{});
    try iface.receive(25);
    fake_start_slot();
    r.coexistence().extension = .{ .purpose = .idle, .length = coex.idle_us };
    microzig.fx.slot_capture_step = 2;
    const reply = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, reply.callback_action);
    try std.testing.expect(r.coex_stats().longest_extension_handler_us >= 2);
}

test "coex driver: CC0 settles a sender ACK arm before TIMER3" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { expired, pending, unrelated }{ .expired, .pending, .unrelated }) |situation| {
        for ([_]u8{ 0, 1 }) |retries| {
            var r: Radio = undefined;
            defer owner = null;
            const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
            try coex_test_tx_to_ack(iface, &r, retries);
            const cutoff = r.sender_ack_cutoff();
            if (situation == .unrelated) {
                test_frame(&r, &test_unicast);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            }
            microzig.Fixture.advance(if (situation == .pending) cutoff -% 40 else cutoff +% 1);
            microzig.cpu.interrupt.set_pending(.TIMER3);
            try std.testing.expectEqual(0, radio.EVENTS_END.raw);
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
            try std.testing.expect(!iface.fault_pending().pending);
            try std.testing.expect(iface.poll().? == .tx_started);
            if (retries != 0) {
                try std.testing.expectEqual(.tx, r.coexistence().continuation);
                try std.testing.expectEqual(0, r.tx.retries_left);
            } else {
                try std.testing.expectEqual(.no_ack, iface.poll().?.tx_done.status);
            }
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "coex driver: CC0 stops unfinished procedures without quarantining the radio" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]Phase{ .tx, .tx_cca, .backoff, .ed, .cca, .rx, .auto_ack, .stopping, .off }) |phase| {
        var r: Radio = undefined;
        defer owner = null;
        const iface = try coex_test_live_phase(&r, phase);
        if (phase == .backoff) microzig.Fixture.advance(r.backoff_tick.?);
        microzig.cpu.interrupt.set_pending(.TIMER3);
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
        try std.testing.expect(!iface.fault_pending().pending);
        switch (phase) {
            .tx, .tx_cca => try std.testing.expectEqual(.aborted, iface.poll().?.tx_done.status),
            .ed => try std.testing.expectEqual(error.Aborted, iface.poll().?.energy_scan_failed),
            .cca => try std.testing.expectError(error.Aborted, iface.poll().?.cca_done),
            .auto_ack => try std.testing.expect(!iface.poll().?.rx.ack_sent),
            .rx, .stopping => try std.testing.expectEqual(.aborted, iface.poll().?.rx_error),
            .backoff => try std.testing.expectEqual(.tx_cca, r.coexistence().continuation),
            .off => try std.testing.expect(r.coexistence().waiting_for_procedure),
            else => unreachable,
        }
        try std.testing.expect(iface.poll() == null);
    }
}

fn complete_hidden_rx_for_close() void {
    microzig.Fixture.hold_latch(&radio.EVENTS_END);
    microzig.Fixture.raise(&radio.EVENTS_END);
}

test "coex driver: forced RX closes keep CCA when DISABLED won before ownership" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { margin, refused, unofferable }{ .margin, .refused, .unofferable }) |stop| {
        var r: Radio = undefined;
        defer owner = null;
        const iface = try coex_test_live_phase(&r, .backoff);
        // Leave room for the pending CCA/TX, but not a maximum RX frame.
        _ = coex_test_margin(&r, r.coex_need(.tx_cca) + 100);
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&r, &test_unicast);
        const due = microzig.fx.tick +% 30;
        r.backoff_tick = due;
        r.arm_at(due);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(due);
        try std.testing.expect(!r.address_established);
        if (stop != .unofferable) {
            complete_hidden_rx_for_close();
            try std.testing.expect(radio.EVENTS_DISABLED.raw != 0);
        }
        switch (stop) {
            .margin => try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot()),
            .refused => {
                r.coexistence().extension = .{ .purpose = .header, .length = coex.idle_us, .frame_left = 1 };
                _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED);
            },
            .unofferable => {
                r.packet[0] = 127;
                r.coexistence().extension = .{ .purpose = .idle, .length = coex.idle_us };
                microzig.Fixture.raise(&radio.EVENTS_BCMATCH);
                microzig.fx.on_disabled_read = complete_hidden_rx_for_close;
                _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_RADIO);
                try std.testing.expect(microzig.fx.on_disabled_read == null);
                try std.testing.expectEqual(1, r.coex_stats().extensions_refused);
            },
        }
        try std.testing.expectEqual(0, r.tx.backoffs);
        try std.testing.expectEqual(.tx_cca, if (r.rx_replacement) |next| next else if (stop == .margin) r.coexistence().continuation else r.phase);
        try std.testing.expect(iface.poll() == null);
    }
}

fn cross_timer_compare_during_entry() void {
    microzig.Fixture.advance(microzig.fx.tick +% 1);
}

test "coex driver: a new TIMER0 latch arriving during entry is ambiguous" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    defer owner = null;
    const iface = try coex_test_begin(&r, .{});
    try iface.receive(25);
    fake_start_slot();
    const deadline = timer0.CC[slot_extend_cc].raw;
    microzig.Fixture.advance(microzig.fx.slot_origin +% deadline -% 1);
    microzig.fx.on_slot_capture = cross_timer_compare_during_entry;
    const reply = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, reply.callback_action);
    const stats = r.coex_stats();
    try std.testing.expect(stats.longest_stale_timer_entry == null);
    const entry = stats.longest_ambiguous_timer_entry.?;
    try std.testing.expectEqual(slot_extend_cc, entry.compare);
    try std.testing.expectEqual(.ambiguous_after_entry, entry.source);
    try std.testing.expectEqual(null, entry.armed_at_us);
    try std.testing.expectEqual(null, entry.compare_at_us);
}

fn expect_margin_rechecks_result(comptime phase: Phase, comptime event: anytype) !void {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    defer owner = null;
    const iface = try coex_test_live_phase(&r, phase);
    const margin = microzig.fx.slot_origin +% timer0.CC[slot_margin_cc].raw;
    if (phase == .auto_ack) {
        microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    } else {
        microzig.Fixture.dispatch_ready_rx();
    }
    microzig.Fixture.advance(margin -% 1);
    microzig.Fixture.hold_latch(event);
    microzig.Fixture.raise(event);
    try std.testing.expectEqual(0, event.raw);
    // The first full sample must be empty, including when the result
    // being revealed is CCAIDLE and the last read checks CCABUSY.
    const last_read = if (phase == .cca or phase == .tx_cca) &radio.EVENTS_CCABUSY else event;
    microzig.Fixture.after_empty_read(last_read, &struct {
        fn reveal() void {
            std.debug.assert(radio.EVENTS_DISABLED.raw != 0);
            std.debug.assert(microzig.Fixture.reveal_latch(event));
        }
    }.reveal);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    try std.testing.expect(microzig.fx.after_empty_event_read == null);
    try std.testing.expect(!iface.fault_pending().pending);
    switch (phase) {
        .auto_ack => try std.testing.expect(iface.poll().?.rx.ack_sent),
        .ed => {
            try std.testing.expectEqual(1, r.ed_samples);
            try std.testing.expectEqual(.ed, r.coexistence().continuation);
        },
        .cca => {
            const result = iface.poll().?;
            try std.testing.expectEqual(.cca_done, std.meta.activeTag(result));
            try std.testing.expectEqual(@intFromPtr(event) == @intFromPtr(&radio.EVENTS_CCAIDLE), try result.cca_done);
        },
        .tx_cca => try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status),
        else => unreachable,
    }
    try std.testing.expect(iface.poll() == null);
}

test "coex driver: CC0 rechecks an empty result for immediate ACK" {
    try expect_margin_rechecks_result(.auto_ack, &radio.EVENTS_PHYEND);
}

test "coex driver: CC0 rechecks an empty result for ED" {
    try expect_margin_rechecks_result(.ed, &radio.EVENTS_EDEND);
}

test "coex driver: CC0 rechecks an empty result for clear CCA" {
    try expect_margin_rechecks_result(.cca, &radio.EVENTS_CCAIDLE);
}

test "coex driver: CC0 rechecks an empty result for busy CCA" {
    try expect_margin_rechecks_result(.cca, &radio.EVENTS_CCABUSY);
}

test "coex driver: CC0 rechecks an empty result for busy TX CCA" {
    try expect_margin_rechecks_result(.tx_cca, &radio.EVENTS_CCABUSY);
}

test "coex driver: CC0 counts eligible ACKs withheld for all RX owners" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]Phase{ .rx, .backoff, .stopping }) |phase| {
        for ([_]bool{ false, true }) |eligible| {
            var r: Radio = undefined;
            defer owner = null;
            const iface = try coex_test_live_phase(&r, phase);
            if (phase == .backoff) {
                microzig.Fixture.dispatch_ready_rx();
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
            }
            test_frame(&r, if (eligible) &test_ack_request else &test_unicast);
            const margin = coex_test_margin(&r, 100);
            microzig.Fixture.advance(margin -% 1);
            microzig.Fixture.raise(&radio.EVENTS_END);
            const tx_enables = microzig.fx.tx_enables;
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
            const rx = iface.poll().?.rx;
            try std.testing.expect(!rx.ack_sent and !rx.acked_with_frame_pending);
            try std.testing.expectEqual(tx_enables, microzig.fx.tx_enables);
            try std.testing.expectEqual(@intFromBool(eligible), r.coex_stats().acks_withheld);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "coex driver: an unreadable ADDRESS capture faults a TX once" {
    if (!coex_enabled) return error.SkipZigTest;
    var r: Radio = undefined;
    defer owner = null;
    const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
    try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .csma_ca = false });
    fake_start_slot();
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    microzig.fx.ack_capture_stalls = true;
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.advance(microzig.fx.tick +% 300);
    _ = r.tx_sfd_end();
    r.enter_fault(.missing_capture);
    _ = fake_end_slot();
    try std.testing.expectEqual(Interface.Fault{ .reason = .missing_capture }, iface.poll().?.fault);
    try std.testing.expectEqual(.aborted, iface.poll().?.tx_done.status);
    try std.testing.expect(iface.poll() == null);
}

test "coex driver: a TX that faults on air at CC0 has an untimed start" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]enum { stop_capture, address_capture, other }{ .stop_capture, .address_capture, .other }) |fault| {
        var r: Radio = undefined;
        defer owner = null;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
        try iface.transmit(&.{ .bytes = &test_ack_request, .channel = 25, .csma_ca = false });
        fake_start_slot();
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        microzig.fx.ack_capture_stalls = fault == .address_capture;
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(microzig.fx.tick +% 300);
        switch (fault) {
            .stop_capture => microzig.fx.stop_capture = .missing,
            .address_capture => microzig.Fixture.raise(&radio.EVENTS_PHYEND),
            .other => r.enter_fault(.radio_reset),
        }
        _ = fake_end_slot();
        try std.testing.expectEqual(if (fault == .other) Interface.FaultReason.radio_reset else .missing_capture, iface.poll().?.fault.reason);
        try std.testing.expectEqual(null, iface.poll().?.tx_started.timestamp_us);
        try std.testing.expectEqual(.aborted, iface.poll().?.tx_done.status);
        try std.testing.expect(iface.poll() == null);
    }
}

test "coex driver: CC0 settles completed ACK-requesting TX and busy assessment" {
    if (!coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |csma| {
        var r: Radio = undefined;
        defer owner = null;
        const iface = try coex_test_begin(&r, .{ .rx_on_when_idle = false });
        try iface.transmit(&.{
            .bytes = &test_ack_request,
            .channel = 25,
            .csma_ca = csma,
            .max_csma_backoffs = 0,
            .max_frame_retries = 0,
        });
        fake_start_slot();
        if (csma) {
            microzig.Fixture.dispatch_ready_rx();
            microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
        } else {
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(microzig.fx.tick +% 300);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        }
        microzig.cpu.interrupt.set_pending(.TIMER3);
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
        try std.testing.expect(!iface.fault_pending().pending);
        if (!csma) try std.testing.expect(iface.poll().? == .tx_started);
        try std.testing.expectEqual(if (csma) Interface.TxStatus.channel_access_failure else .no_ack, iface.poll().?.tx_done.status);
        try std.testing.expect(iface.poll() == null);
    }
}

fn fixture_keys(index: u8, counter: u32) Interface.MacKeys {
    return .{
        .index = index,
        .previous = @splat(if (index == 1) 128 else index - 1),
        .current = @splat(index),
        .next = @splat(if (index == 128) 1 else index + 1),
        .frame_counter = counter,
    };
}

fn secured_frame(index: u8, sequence: u8, request_ack: bool) [21]u8 {
    return .{ if (request_ack) 0x69 else 0x49, 0xa8, sequence, 0x34, 0x12, 3, 0, 1, 0, 0x0d, 0, 0, 0, 0, index, 0x86, 0x43, 0, 0, 0, 0 };
}

fn fixture_launch_tx() !void {
    microzig.Fixture.advance(microzig.fx.tick +% 50);
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(service_test_radio());
}

fn fixture_finish_tx() !void {
    microzig.Fixture.advance(microzig.fx.tick +% 200);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    microzig.Fixture.advance(microzig.fx.tick +% 1000);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
}

fn fixture_receive_secured(self: *Radio, iface: Interface, bytes: []const u8) !u32 {
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(self, bytes);
    microzig.Fixture.advance(microzig.fx.tick +% 200);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    const end = microzig.fx.tick +% 800;
    microzig.Fixture.advance(end);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(service_test_radio());
    return end;
}

fn fixture_check_crypto_arm(self: *Radio, ack: bool) void {
    if (ack) {
        std.debug.assert(self.phase == .auto_ack and ack_launch.enabled());
        std.debug.assert(radio.SHORTS.read().TXREADY_START == .Enabled);
        const len = self.delivered.mac_state.ack_packet[0] - Interface.fcs_len;
        const bytes = self.delivered.mac_state.ack_packet[1..][0..len];
        const parsed = codec.frame.parse(bytes) catch unreachable;
        std.debug.assert(std.mem.allEqual(u8, bytes[parsed.payload_end..], 0));
    } else {
        std.debug.assert(self.tx_attempt.launched);
        std.debug.assert(std.mem.allEqual(u8, self.packet[1 + self.tx.plan.payload ..][0 .. self.tx.len - self.tx.plan.payload], 0));
    }
}

test "enhanced driver: TX zeroes DMA, seals after START and reports the header" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 47));
    const plain = secured_frame(1, 1, false);
    iface.set_extended_address(.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    self.delivered.crypto_test_hook = fixture_check_crypto_arm;
    try iface.transmit(&.{ .bytes = &plain, .channel = 25, .security = .assign_counter, .csma_ca = false });
    try std.testing.expect(std.mem.allEqual(u8, self.packet[16..22], 0));
    try fixture_launch_tx();
    // Known answer from OpenSSL AES-128-CCM, with the wire-order
    // EUI-64 reversed in the nonce.
    const expected = [_]u8{ 0x49, 0xa8, 1, 0x34, 0x12, 3, 0, 1, 0, 0x0d, 47, 0, 0, 0, 1, 0x2b, 0x20, 0xe5, 0xbe, 0x9a, 0x9e };
    try std.testing.expectEqualSlices(u8, &expected, self.packet[1..22]);
    try fixture_finish_tx();
    _ = iface.poll().?.tx_started;
    const terminal = iface.poll().?.tx_done;
    try std.testing.expectEqual(.sent, terminal.status);
    try std.testing.expectEqualSlices(u8, expected[0..15], terminal.sent_header.?);
    try std.testing.expectEqual(@as(u32, 48), self.delivered.mac_state.shared.keys.lookup(1).?.next);
}

test "enhanced driver: ACK armed before CCM carries CSL link metrics and a reported counter" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    const extended = [8]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    iface.set_extended_address(extended);
    try iface.set_mac_keys(&fixture_keys(1, 19));
    const peer: Interface.Peer = .{ .short = 1, .extended = @splat(1) };
    try iface.set_csl(.{ .period = 20, .peer = peer });
    try iface.set_csl_sample_time(4_800);
    try iface.set_ack_probing(peer, .{ .lqi = true, .rssi = true, .link_margin = false });
    try iface.set_src_match_enabled(true);
    try iface.add_src_match(.{ .short = 1 });
    self.delivered.crypto_test_hook = fixture_check_crypto_arm;
    const end = try fixture_receive_secured(&self, iface, &secured_frame(1, 7, true));
    try std.testing.expect(self.enhanced_timing().min_ack_arm_margin_us.? >= 35);
    const start_margin = self.enhanced_timing().min_ack_start_margin_us.?;
    try std.testing.expect(start_margin >= 35 and start_margin <= phy.ack_txen_us + 40);
    try std.testing.expectEqual(@as(u32, 0), self.enhanced_timing().late_ack_arms);
    const bytes = self.delivered.mac_state.ack_packet[1..][0 .. self.delivered.mac_state.ack_packet[0] - Interface.fcs_len];
    const parsed = try codec.frame.parse(bytes);
    try std.testing.expectEqual(@as(?u8, 7), parsed.sequence);
    try std.testing.expectEqual(@as(?u32, 19), parsed.security.?.counter);
    try std.testing.expect(parsed.frame_pending);
    var ies = parsed.header_ies;
    const csl = (try codec.frame.next_header_ie(&ies)).?;
    try std.testing.expectEqual(codec.frame.csl_ie_id, csl.id);
    const reference = self.timestamp(end, 0) + phy.ack_txen_us + 203 + 32;
    try std.testing.expectEqual(codec.ack.csl_phase(20, reference, 4_800).?, std.mem.readInt(u16, csl.bytes[0..2], .little));
    try std.testing.expectEqual(@as(u16, 20), std.mem.readInt(u16, csl.bytes[2..4], .little));
    const probe = (try codec.frame.next_header_ie(&ies)).?;
    try std.testing.expectEqualSlices(u8, &.{ 0x9b, 0xb8, 0xea, 0 }, probe.bytes[0..4]);
    var mic: [4]u8 = undefined;
    try mac.seal(self.delivered.mac_state.shared.keys.lookup(1).?, .{ .extended = extended, .counter = 19, .level = 5 }, bytes[0..parsed.payload_offset], &.{}, &.{}, &mic, false);
    try std.testing.expectEqualSlices(u8, &mic, bytes[parsed.payload_end..]);
    try start_test_ack_on_air(end);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
    const rx = iface.poll().?.rx;
    try std.testing.expect(rx.ack_sent and rx.acked_with_frame_pending);
    try std.testing.expectEqual(@as(u32, 19), rx.ack_security.?.frame_counter);
    try std.testing.expectEqual(@as(u8, 1), rx.ack_security.?.key_index);
}

test "enhanced driver: a late ACK launch is counted and the PPI route stays off" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    _ = try init_test_radio(&self);
    const tick = Radio.counter_now() +% coex.ack_arm_guard_us;
    try std.testing.expect(!self.launch_auto_ack(tick, 0, true));
    const timing = self.enhanced_timing();
    try std.testing.expect(timing.min_ack_arm_margin_us.? < 0);
    try std.testing.expectEqual(@as(u32, 1), timing.late_ack_arms);
    try std.testing.expect(!ack_launch.enabled());
}

fn fixture_ack_txready() void {
    const launch = timer.CC[ack_launch_cc].raw;
    microzig.Fixture.advance(launch +% 40);
    if (radio.SHORTS.read().TXREADY_START == .Enabled) {
        const state = &owner.?.delivered.mac_state;
        const bytes = state.ack_packet[1..][0 .. state.ack_packet[0] - Interface.fcs_len];
        const parsed = codec.frame.parse(bytes) catch unreachable;
        const aux = parsed.security.?;
        std.debug.assert(state.shared.keys.lookup(aux.key_index.?).?.next == aux.counter.? + 1);
    }
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
}

fn fixture_ack_revoked_before_disable() void {
    std.debug.assert(!ack_launch.enabled());
    std.debug.assert(radio.SHORTS.read().TXREADY_START == .Disabled);
}

test "enhanced driver: TXREADY can precede or race START arming with only one START producer" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]enum { during_build, before_write, after_write, during_ramp }{
        .during_build, .before_write, .after_write, .during_ramp,
    }) |when| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.set_mac_keys(&fixture_keys(1, 19));
        try iface.set_rx_on_when_idle(true);
        self.delivered.mac_state.ack_packet[0] = 0;
        self.delivered.ack_build_test_hook = switch (when) {
            inline else => |edge| &struct {
                fn build(r: *Radio) void {
                    std.debug.assert(ack_launch.enabled());
                    std.debug.assert(radio.SHORTS.read().TXREADY_START == .Disabled);
                    std.debug.assert(radio.INTENSET.read().TXREADY == .Disabled);
                    std.debug.assert(radio.EVENTS_TXREADY.raw == 0);
                    std.debug.assert(r.delivered.mac_state.ack_packet[0] == 0);
                    switch (edge) {
                        .during_build => fixture_ack_txready(),
                        .during_ramp => microzig.Fixture.advance(timer.CC[ack_launch_cc].raw +% 15),
                        .before_write => microzig.fx.before_shorts_write = fixture_ack_txready,
                        .after_write => microzig.fx.after_shorts_write = fixture_ack_txready,
                    }
                    if (edge == .during_build or edge == .before_write)
                        microzig.fx.on_disable = fixture_ack_revoked_before_disable;
                }
            }.build,
        };
        self.delivered.crypto_test_hook = fixture_check_crypto_arm;
        // Leave a preceding TX's latch and interrupt enabled as RX ends.
        microzig.fx.on_rx_crc_read = &struct {
            fn stale() void {
                microzig.Fixture.inject_latch_only(&radio.EVENTS_TXREADY);
                radio.INTENSET.write(.{ .TXREADY = .Enabled });
            }
        }.stale;
        const bytes = secured_frame(1, 7, true);
        const starts = microzig.fx.start_writes;
        _ = try fixture_receive_secured(&self, iface, &bytes);
        const sent = when == .after_write or when == .during_ramp;
        try std.testing.expectEqual(@as(u32, 20), self.delivered.mac_state.shared.keys.lookup(1).?.next);
        const timing = self.enhanced_timing();
        try std.testing.expect(timing.min_ack_arm_margin_us.? >= 35);
        try std.testing.expectEqual(@as(u32, if (sent) 0 else 1), timing.late_ack_arms);
        if (sent) {
            if (when == .during_ramp) {
                try std.testing.expect(timing.min_ack_start_margin_us.? > 0 and timing.min_ack_start_margin_us.? < 40);
                fixture_ack_txready();
            }
            try std.testing.expectEqual(@as(usize, 1), microzig.fx.tx_starts);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
            try std.testing.expect(service_test_radio());
        } else {
            try std.testing.expect(timing.min_ack_start_margin_us.? <= 0);
            try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_starts);
            try std.testing.expect(microzig.fx.on_disable == null);
        }
        try std.testing.expectEqual(starts + 1 + @intFromBool(sent), microzig.fx.start_writes);
        try std.testing.expectEqual(@as(usize, 1), microzig.fx.tx_enables);
        try std.testing.expect(!ack_launch.enabled());
        const rx = iface.poll().?.rx;
        try std.testing.expectEqualSlices(u8, &bytes, rx.bytes);
        try std.testing.expectEqual(sent, rx.ack_sent);
        try std.testing.expectEqualDeep(@as(@TypeOf(rx.ack_security), .{ .frame_counter = 19, .key_index = 1 }), rx.ack_security);
        if (!sent) try std.testing.expect(!rx.acked_with_frame_pending);
        try std.testing.expectEqual(Phase.rx, self.phase);
        try std.testing.expect(iface.poll() == null);
    }
}

test "enhanced driver: a build failure revokes either a pending or a fired TXEN" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |ramped| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.set_mac_keys(&fixture_keys(1, 19));
        try iface.set_rx_on_when_idle(true);
        // Inject a codec rejection after ACK classification has accepted the frame.
        self.delivered.mac_state.shared.probes[0] = .{
            .peer = .{ .short = 1, .extended = @splat(1) },
            .metrics = .{ .lqi = true, .link_margin = true, .rssi = true },
        };
        if (ramped) self.delivered.ack_build_test_hook = &struct {
            fn ramp(_: *Radio) void {
                microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
                microzig.fx.on_disable = fixture_ack_revoked_before_disable;
            }
        }.ramp;
        const end = try fixture_receive_secured(&self, iface, &secured_frame(1, 7, true));
        try std.testing.expect(!ack_launch.enabled());
        microzig.Fixture.advance(end +% phy.ack_txen_us +% 40);
        try std.testing.expectEqual(@as(usize, @intFromBool(ramped)), microzig.fx.tx_enables);
        try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_starts);
        try std.testing.expect(microzig.fx.on_disable == null);
        try std.testing.expectEqual(@as(u32, 19), self.delivered.mac_state.shared.keys.lookup(1).?.next);
        try std.testing.expect(self.enhanced_timing().min_ack_arm_margin_us != null);
        try std.testing.expect(self.enhanced_timing().min_ack_start_margin_us == null);
        const rx = iface.poll().?.rx;
        try std.testing.expect(!rx.ack_sent and rx.ack_security == null);
        try std.testing.expectEqual(Phase.rx, self.phase);
    }
}

test "enhanced coex: withdrawal prevents arming TXEN even with time left" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.set_mac_keys(&fixture_keys(1, 19));
    try iface.receive(25);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &secured_frame(1, 7, true));
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(timed_fixture_radio());
    self.coexistence().withdrawing = true;
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expect(!ack_launch.enabled());
    try std.testing.expectEqual(@as(u32, 19), self.delivered.mac_state.shared.keys.lookup(1).?.next);
    const rx = iface.poll().?.rx;
    try std.testing.expect(!rx.ack_sent and rx.ack_security == null);
    try std.testing.expect(iface.poll() == null);
}

test "enhanced coex: a missed TXREADY with stuck DISABLE publishes one fault and the spent counter" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.set_mac_keys(&fixture_keys(1, 19));
    try iface.receive(25);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    const bytes = secured_frame(1, 7, true);
    test_frame(&self, &bytes);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(timed_fixture_radio());
    self.delivered.ack_build_test_hook = &struct {
        fn miss(_: *Radio) void {
            fixture_ack_txready();
            microzig.fx.disable_stalls = true;
            microzig.fx.on_disable = fixture_ack_revoked_before_disable;
        }
    }.miss;
    const disables = microzig.fx.disables;
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(timed_fixture_radio());
    if (coex_enabled) {
        try std.testing.expectEqual(.TxIdle, radio.STATE.read().STATE);
        microzig.Fixture.advance_to_slot_compare(slot_kick_cc);
        try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_TIMER0).callback_action);
    }
    try std.testing.expectEqual(disables + 2, microzig.fx.disables); // RX shortcut and ACK cancellation.
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_starts);
    try std.testing.expect(!ack_launch.enabled());
    try std.testing.expect(microzig.fx.on_disable == null);
    try std.testing.expectEqual(Interface.Fault{ .reason = .radio_timeout }, iface.poll().?.fault);
    const rx = iface.poll().?.rx;
    try std.testing.expectEqualSlices(u8, &bytes, rx.bytes);
    try std.testing.expect(!rx.ack_sent and !rx.acked_with_frame_pending);
    try std.testing.expectEqualDeep(@as(@TypeOf(rx.ack_security), .{ .frame_counter = 19, .key_index = 1 }), rx.ack_security);
    try std.testing.expect(iface.poll() == null);
}

test "enhanced coex: stop or slot end cancels a prepared ACK before TXREADY" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]enum { sleep, disable, slot_end }{ .sleep, .disable, .slot_end }) |stop| {
        if (!coex_enabled and stop == .slot_end) continue;
        for ([_]bool{ false, true }) |ramped| {
            // Reaching the slot margin always crosses the pre-admitted TXEN tick.
            if (!ramped and stop == .slot_end) continue;
            var self: Radio = undefined;
            defer owner = null;
            const iface = try timed_fixture_begin(&self);
            try iface.set_mac_keys(&fixture_keys(1, 19));
            try iface.receive(25);
            timed_fixture_grant(&self);
            microzig.Fixture.dispatch_ready_rx();
            test_frame(&self, &secured_frame(1, 7, true));
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try std.testing.expect(timed_fixture_radio());
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(timed_fixture_radio());
            try std.testing.expectEqual(Phase.auto_ack, self.phase);
            const launch = timer.CC[ack_launch_cc].raw;
            if (ramped) {
                microzig.Fixture.advance(launch);
                microzig.fx.on_disable = fixture_ack_revoked_before_disable;
            }
            switch (stop) {
                .sleep => try iface.sleep(),
                .disable => {
                    if (coex_enabled) microzig.fx.on_kick_write = fake_schedule_kick;
                    try iface.disable();
                },
                .slot_end => if (coex_enabled)
                    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot())
                else
                    unreachable,
            }
            if (!ramped) microzig.Fixture.advance(launch +% 40);
            try std.testing.expectEqual(@as(usize, @intFromBool(ramped)), microzig.fx.tx_enables);
            try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_starts);
            try std.testing.expect(!ack_launch.enabled());
            try std.testing.expect(microzig.fx.on_disable == null);
            const rx = iface.poll().?.rx;
            try std.testing.expect(!rx.ack_sent and !rx.acked_with_frame_pending);
            try std.testing.expectEqual(@as(u32, 19), rx.ack_security.?.frame_counter);
            try std.testing.expectEqual(@as(u8, 1), rx.ack_security.?.key_index);
            try std.testing.expect(iface.poll() == null);
        }
    }
}

test "enhanced driver: unknown mute exhausted and unsupported security deliver without ACK" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 5));
    for ([_]enum { unknown, mute, exhausted, encrypt_only, key_mode }{ .unknown, .mute, .exhausted, .encrypt_only, .key_mode }) |case| {
        var bytes = secured_frame(switch (case) {
            .unknown => 99,
            .mute => 2,
            else => 1,
        }, 1, true);
        switch (case) {
            .exhausted => try iface.raise_frame_counter(std.math.maxInt(u32)),
            .encrypt_only => bytes[9] = 0x0c,
            .key_mode => bytes[9] = 0b00001,
            else => {},
        }
        _ = try fixture_receive_secured(&self, iface, &bytes);
        const rx = iface.poll().?.rx;
        try std.testing.expect(!rx.ack_sent and rx.ack_security == null);
        try std.testing.expectError(error.InvalidFrame, iface.transmit(&.{
            .bytes = &bytes,
            .channel = 25,
            .security = .assign_counter,
            .csma_ca = false,
        }));
    }
}

test "enhanced driver: accepts enhanced ACK whose SFD is in time and END is after cutoff" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]enum { matching, wrong_source, immediate, late }{ .matching, .wrong_source, .immediate, .late }) |case| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        var request = test_ack_request;
        request[1] = 0xa8;
        try iface.transmit(&.{ .bytes = &request, .channel = 25, .csma_ca = false, .max_frame_retries = 0 });
        try fixture_launch_tx();
        try fixture_finish_tx();
        try std.testing.expectEqual(.ack_rx, self.phase);
        microzig.Fixture.dispatch_ready_rx();
        microzig.fx.timer_step = 0;
        const ack = [_]u8{ 0x42, 0x28, 1, if (case == .wrong_source) 7 else 1, 0 };
        test_frame(&self, if (case == .immediate) &.{ 2, 0, 1 } else &ack);
        const cutoff = self.sender_ack_cutoff();
        microzig.Fixture.advance(if (case == .late) cutoff +% 1 else cutoff -% 20);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_radio());
        microzig.Fixture.advance(cutoff +% 1);
        _ = service_test_timer();
        if (case != .late) {
            try std.testing.expectEqual(.ack_drain, self.phase);
            microzig.Fixture.advance(cutoff +% 240);
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(service_test_radio());
        }
        _ = iface.poll().?.tx_started;
        try std.testing.expectEqual(if (case == .matching) Interface.TxStatus.acked else .no_ack, iface.poll().?.tx_done.status);
    }
}

test "enhanced driver: disabled setters and alternate short address generation" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.disable();
    try iface.set_mac_keys(&fixture_keys(1, 15));
    try iface.raise_frame_counter(17);
    try iface.set_alternate_short_address(7);
    try iface.set_csl(null);
    try iface.set_csl_sample_time(200);
    try std.testing.expectEqualDeep(Interface.ClockAccuracy{ .ppm = 40, .uncertainty_10us = 2 }, try iface.clock_accuracy());
    // TIMER3 starts the launch through PPI: on the tick (ieee802154-enhanced.md decision 6).
    try std.testing.expectEqual(@as(u16, 0), try iface.tx_at_lateness_us());
    try iface.enable();
    var bytes = secured_frame(1, 1, false);
    bytes[5] = 7;
    _ = try fixture_receive_secured(&self, iface, &bytes);
    try std.testing.expectEqualSlices(u8, &bytes, iface.poll().?.rx.bytes);
    try std.testing.expectEqual(@as(u32, 17), self.delivered.mac_state.shared.keys.lookup(1).?.next);
    try iface.disable();
    try self.deinit();
    try std.testing.expectEqual(@as(u8, 0), self.delivered.mac_state.shared.keys.index);
    for (self.delivered.mac_state.shared.keys.slots) |key| try std.testing.expect(std.mem.allEqual(u8, &key.bytes, 0));
}

test "enhanced coex: slot budget includes 64 octets for generated and expected ACKs" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try coex_test_begin(&self, .{ .rx_on_when_idle = false });
    try iface.set_mac_keys(&fixture_keys(1, 4));
    const request = secured_frame(1, 1, true);
    try iface.transmit(&.{ .bytes = &request, .channel = 25, .csma_ca = false, .security = .assign_counter });
    const data_us: u32 = 40 + (request.len + 8) * 32;
    try std.testing.expectEqual(@as(u32, coex.tx_overhead_us + data_us + ack_wait_us + phy.rx_end_delay_us +
        phy.sfd_to_frame_end_us(64)), self.coex_need(.tx));
    try std.testing.expectEqual(@as(u32, 544 + (64 - 5) * 32 + coex.service_us), coex.ack_us);
    try std.testing.expectEqual(@as(u32, (request.len + Interface.fcs_len - 2) * 32 +
        phy.rx_end_delay_us + coex.ack_us), coex.frame_remaining(request.len + Interface.fcs_len, true).?);
    fake_start_slot();
    try std.testing.expectEqual(.tx, self.phase);
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    try std.testing.expect(self.tx.plan.sealed_ok);
    microzig.Fixture.advance(microzig.fx.tick +% 500);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    try std.testing.expectEqual(.ack_rx, self.phase);
    microzig.Fixture.dispatch_ready_rx();
    microzig.fx.timer_step = 0;
    const cutoff = self.sender_ack_cutoff();
    test_frame(&self, &.{ 0x42, 0x28, 1, 1, 0 });
    microzig.Fixture.advance(cutoff -% 20);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    microzig.Fixture.advance(cutoff);
    try std.testing.expect(microzig.Fixture.dispatch(.TIMER3, timer_interrupt));
    try std.testing.expectEqual(.ack_drain, self.phase);
    microzig.Fixture.advance(cutoff +% 240);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    _ = iface.poll().?.tx_started;
    try std.testing.expectEqual(.acked, iface.poll().?.tx_done.status);
}

const CounterTrace = struct {
    const Entry = struct { key: [16]u8, counter: u32, bytes: [30]u8, len: usize };
    entries: [256]Entry = undefined,
    count: usize = 0,

    fn record(self: *CounterTrace, bytes: []const u8, key: [16]u8, duplicate: bool) !u32 {
        const parsed = try codec.frame.parse(bytes);
        const security = parsed.security.?;
        const counter = security.counter.?;
        for (self.entries[0..self.count]) |entry| {
            if (!std.mem.eql(u8, &entry.key, &key)) continue;
            if (entry.counter == counter) {
                try std.testing.expect(duplicate);
                try std.testing.expectEqualSlices(u8, entry.bytes[0..entry.len], bytes);
                return counter;
            }
            if (!duplicate) try std.testing.expect(counter > entry.counter);
        }
        try std.testing.expect(!duplicate);
        const entry = &self.entries[self.count];
        entry.* = .{ .key = key, .counter = counter, .bytes = undefined, .len = bytes.len };
        @memcpy(entry.bytes[0..bytes.len], bytes);
        self.count += 1;
        return counter;
    }
};

test "enhanced driver: random TX retries ACKs counter floors and rotations preserve nonce ownership" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    var prng = std.Random.DefaultPrng.init(0x1542015);
    const random = prng.random();
    iface.set_extended_address(.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    var trace: CounterTrace = .{};
    var keys = fixture_keys(1, 5);
    try iface.set_mac_keys(&keys);
    var saved: ?[21]u8 = null;
    var hits: usize = 0;
    for (0..180) |i| {
        switch (random.uintLessThan(u8, 5)) {
            0 => {
                // Return a key to the current index while retaining both identities.
                std.mem.swap([16]u8, &keys.current, &keys.previous);
                try iface.set_mac_keys(&keys);
            },
            1 => try iface.raise_frame_counter(@as(u32, @intCast(i)) + 10),
            2 => {
                const ack_index: u8 = if (self.delivered.mac_state.shared.keys.lookup(128) != null and random.boolean()) 128 else 1;
                const end = try fixture_receive_secured(&self, iface, &secured_frame(ack_index, @intCast(i), true));
                const bytes = self.delivered.mac_state.ack_packet[1..][0 .. self.delivered.mac_state.ack_packet[0] - Interface.fcs_len];
                const counter = try trace.record(bytes, self.delivered.mac_state.shared.keys.lookup(ack_index).?.bytes, false);
                try start_test_ack_on_air(end);
                microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                try std.testing.expect(service_test_radio());
                const rx = iface.poll().?.rx;
                try std.testing.expect(rx.ack_sent);
                try std.testing.expectEqual(counter, rx.ack_security.?.frame_counter);
                try std.testing.expectEqual(ack_index, rx.ack_security.?.key_index);
            },
            else => |selection| {
                const keep = random.boolean();
                var bytes = secured_frame(1, @intCast(i), selection == 3);
                if (keep) {
                    if (saved != null and random.boolean()) {
                        bytes = saved.?;
                        if (random.boolean()) bytes[15] ^= 1;
                    } else std.mem.writeInt(u32, bytes[10..14], random.uintLessThan(u32, 200), .little);
                }
                const retry = bytes[0] & 0x20 != 0;
                const request: Interface.TxRequest = .{
                    .bytes = &bytes,
                    .channel = 25,
                    .security = if (keep) .keep_counter else .assign_counter,
                    .csma_ca = false,
                    .max_frame_retries = @intFromBool(retry),
                };
                try iface.transmit(&request);
                const replace_before_launch = random.uintLessThan(u8, 5) == 0;
                if (replace_before_launch) {
                    keys.previous = keys.current;
                    keys.current[0] = @intCast(i);
                    keys.current[15] = 0xc1;
                    keys.frame_counter = @intCast(i + 5);
                    try iface.set_mac_keys(&keys);
                    try fixture_launch_tx();
                    const done = iface.poll().?.tx_done;
                    try std.testing.expectEqual(.failed, done.status);
                    try std.testing.expect(done.sent_header == null);
                    try iface.transmit(&request);
                }
                const live_key = self.delivered.mac_state.shared.keys.lookup(1).?;
                const key = live_key.bytes;
                const floor = live_key.next;
                try fixture_launch_tx();
                try std.testing.expect(self.tx_attempt.crypto_ok);
                const packet = self.packet[1..][0..bytes.len];
                const reused = std.mem.readInt(u32, packet[10..14], .little) < floor;
                const counter = try trace.record(packet, key, reused);
                if (!reused) try std.testing.expectEqual(floor, counter);
                try fixture_finish_tx();
                const replace_before_retry = retry and random.boolean();
                if (retry) {
                    if (replace_before_retry) {
                        keys.previous = keys.current;
                        keys.current[0] = @intCast(i);
                        keys.current[15] = 0xc2;
                        keys.frame_counter = @intCast(i + 5);
                        try iface.set_mac_keys(&keys);
                    }
                    microzig.Fixture.dispatch_ready_rx();
                    microzig.Fixture.advance(self.sender_ack_cutoff());
                    try std.testing.expect(service_test_timer());
                    if (self.phase == .off) try std.testing.expect(service_test_radio());
                    try fixture_launch_tx();
                    if (!replace_before_retry) {
                        try std.testing.expectEqual(counter, try trace.record(self.packet[1..][0..bytes.len], key, true));
                        try fixture_finish_tx();
                        microzig.Fixture.dispatch_ready_rx();
                        microzig.Fixture.advance(self.sender_ack_cutoff());
                        try std.testing.expect(service_test_timer());
                    }
                }
                _ = iface.poll().?.tx_started;
                if (retry and !replace_before_retry) _ = iface.poll().?.tx_started;
                const done = iface.poll().?.tx_done;
                try std.testing.expectEqual(if (replace_before_retry) Interface.TxStatus.failed else if (retry) Interface.TxStatus.no_ack else Interface.TxStatus.sent, done.status);
                if (reused) {
                    hits += 1;
                    try std.testing.expect(done.sent_header == null);
                } else {
                    try std.testing.expectEqual(counter, std.mem.readInt(u32, done.sent_header.?[10..14], .little));
                }
                std.mem.writeInt(u32, bytes[10..14], counter, .little);
                saved = bytes;
            },
        }
    }
    try std.testing.expect(trace.count > 50);
    try std.testing.expect(hits > 0);
}

fn force_crypto_past_phyend(self: *Radio, ack: bool) void {
    fixture_check_crypto_arm(self, ack);
    if (ack) {
        microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    }
    microzig.Fixture.advance(microzig.fx.tick +% 1_000);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
}

test "enhanced driver: PHYEND during crypto fails TX and ACK while reporting both counters" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 2));
    self.delivered.crypto_test_hook = force_crypto_past_phyend;
    const frame = secured_frame(1, 1, true);
    try iface.transmit(&.{ .bytes = &frame, .channel = 25, .csma_ca = false, .security = .assign_counter, .receive_after = true });
    try fixture_launch_tx();
    try std.testing.expect(service_test_radio());
    _ = iface.poll().?.tx_started;
    const failed = iface.poll().?.tx_done;
    try std.testing.expectEqual(.failed, failed.status);
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, failed.sent_header.?[10..14], .little));
    try std.testing.expect(self.rx_settings.current().config.rx_on_when_idle);
    _ = try fixture_receive_secured(&self, iface, &frame);
    try std.testing.expect(service_test_radio());
    const rx = iface.poll().?.rx;
    try std.testing.expect(!rx.ack_sent);
    try std.testing.expectEqual(@as(u32, 3), rx.ack_security.?.frame_counter);
}

var fixture_crypto_done: i32 = 0;

fn crypto_at_dma_deadline(self: *Radio, ack: bool) void {
    microzig.fx.timer_step = 0;
    const start = if (ack) timer.CC[ack_launch_cc].raw +% 40 else microzig.fx.tick;
    const header_len = if (ack) blk: {
        const state = &self.delivered.mac_state;
        const parsed = codec.frame.parse(state.ack_packet[1..][0 .. state.ack_packet[0] - Interface.fcs_len]) catch unreachable;
        microzig.Fixture.advance(start);
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
        break :blk parsed.payload_end;
    } else self.tx.plan.payload;
    // The first protected octet follows SHR, PHR and the header, less one octet for prefetch.
    const deadline = start +% @as(u32, @intCast(162 + 32 * header_len));
    microzig.Fixture.advance(deadline +% @as(u32, @bitCast(fixture_crypto_done)));
}

test "enhanced driver: sealing past the first protected octet fails TX and ACK" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]struct { done: i32, sent: bool }{ .{ .done = -1, .sent = true }, .{ .done = 0, .sent = false }, .{ .done = 10, .sent = false } }) |case| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.set_mac_keys(&fixture_keys(1, 2));
        fixture_crypto_done = case.done;
        self.delivered.crypto_test_hook = crypto_at_dma_deadline;
        // START is sampled on the read before the crypto.
        const frame = secured_frame(1, 1, false);
        microzig.fx.timer_step = 0;
        try iface.transmit(&.{ .bytes = &frame, .channel = 25, .csma_ca = false, .security = .assign_counter });
        try fixture_launch_tx();
        try std.testing.expectEqual(@as(u32, 0), radio.EVENTS_PHYEND.raw);
        try fixture_finish_tx();
        _ = iface.poll().?.tx_started;
        const done = iface.poll().?.tx_done;
        try std.testing.expectEqual(if (case.sent) Interface.TxStatus.sent else .failed, done.status);
        try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, done.sent_header.?[10..14], .little));

        microzig.fx.timer_step = 1;
        _ = try fixture_receive_secured(&self, iface, &secured_frame(1, 7, true));
        try std.testing.expectEqual(Phase.auto_ack, self.phase);
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        try std.testing.expect(service_test_radio());
        const rx = iface.poll().?.rx;
        try std.testing.expectEqual(case.sent, rx.ack_sent);
        try std.testing.expectEqual(@as(u32, 3), rx.ack_security.?.frame_counter);
    }
}

fn stop_fixture_clock(_: *Radio, _: bool) void {
    microzig.fx.timer_step = 0;
}

test "enhanced driver: a header written past its first octet's DMA read fails TX" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    const csl = [_]u8{ 0x41, 0xaa, 1, 0x34, 0x12, 3, 0, 1, 0, 4, 0x0d, 0, 0, 0, 0, 0x80, 0x3f, 0x86, 0x43 };
    const secured = secured_frame(1, 1, true);
    for ([_]enum { counter, csl, retry }{ .counter, .csl, .retry }) |kind| {
        for ([_]bool{ false, true }) |late| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try init_test_radio(&self);
            try iface.set_mac_keys(&fixture_keys(1, 2));
            try iface.set_csl(.{ .period = 20, .peer = .{ .short = 3, .extended = @splat(3) } });
            self.delivered.crypto_test_hook = stop_fixture_clock;
            try iface.transmit(&.{
                .bytes = if (kind == .csl) &csl else &secured,
                .channel = 25,
                .csma_ca = false,
                .max_frame_retries = 1,
                .security = if (kind == .csl) .none else .assign_counter,
            });
            if (kind == .retry) {
                try fixture_launch_tx();
                microzig.fx.timer_step = 1;
                try fixture_finish_tx();
                microzig.Fixture.dispatch_ready_rx();
                microzig.Fixture.advance(self.sender_ack_cutoff());
                try std.testing.expect(service_test_timer());
                if (self.phase == .off) try std.testing.expect(service_test_radio());
                self.delivered.crypto_test_hook = null;
            }
            // The counter's and the CSL IE's first octets are read about 0.5 ms after
            // START, and the first protected octet after 0.6 ms.
            if (late) microzig.fx.timer_step = 520;
            try fixture_launch_tx();
            microzig.fx.timer_step = 1;
            try std.testing.expect(self.tx_attempt.launched);
            try std.testing.expectEqual(!late, self.tx_attempt.crypto_ok);
        }
    }
}

test "enhanced driver: an unsecured ACK succeeds after a failed ACK seal" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 19));
    self.delivered.crypto_test_fail = true;
    const secured_end = try fixture_receive_secured(&self, iface, &secured_frame(1, 7, true));
    try start_test_ack_on_air(secured_end);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
    const failed = iface.poll().?.rx;
    try std.testing.expect(!failed.ack_sent);
    try std.testing.expectEqual(@as(u32, 19), failed.ack_security.?.frame_counter);

    const unsecured_end = try fixture_receive_secured(&self, iface, &.{ 0x61, 0xa8, 8, 0x34, 0x12, 3, 0, 1, 0 });
    try start_test_ack_on_air(unsecured_end);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
    const rx = iface.poll().?.rx;
    try std.testing.expect(rx.ack_sent and rx.ack_security == null);
    try std.testing.expect(iface.poll() == null);
}

test "enhanced driver: CCA failure spends no counter and listening backoff ACK spends first" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 60));
    const bytes = secured_frame(1, 1, false);
    try iface.transmit(&.{
        .bytes = &bytes,
        .channel = 25,
        .security = .assign_counter,
        .max_csma_backoffs = 0,
    });
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(service_test_radio());
    microzig.Fixture.advance(self.measurement_origin.? +% ed_sample_us);
    microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
    try std.testing.expect(service_test_radio());
    const busy = iface.poll().?.tx_done;
    try std.testing.expectEqual(.channel_access_failure, busy.status);
    try std.testing.expect(busy.sent_header == null);

    try iface.set_rx_on_when_idle(true);
    try iface.sleep();
    _ = seed_test_backoff(&self);
    try iface.transmit(&.{
        .bytes = &bytes,
        .channel = 25,
        .security = .assign_counter,
        .max_csma_backoffs = 3,
    });
    try std.testing.expectEqual(.backoff, self.phase);
    const slot = microzig.fx.tick +% 5_000;
    self.backoff_tick = slot;
    self.arm_at(slot);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &secured_frame(1, 3, true));
    microzig.Fixture.advance(microzig.fx.tick +% 100);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(service_test_radio());
    const end = microzig.fx.tick +% 700;
    microzig.Fixture.advance(end);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(service_test_radio());
    try start_test_ack_on_air(end);
    microzig.Fixture.advance(microzig.fx.tick +% 900);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
    try std.testing.expect(service_test_radio());
    microzig.Fixture.advance(slot);
    try std.testing.expect(service_test_timer());
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(service_test_radio());
    microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
    try std.testing.expect(service_test_radio());
    try fixture_launch_tx();
    try fixture_finish_tx();
    const received = iface.poll().?.rx;
    try std.testing.expectEqual(@as(u32, 60), received.ack_security.?.frame_counter);
    _ = iface.poll().?.tx_started;
    const done = iface.poll().?.tx_done;
    try std.testing.expectEqual(@as(u32, 61), std.mem.readInt(u32, done.sent_header.?[10..14], .little));
}

test "enhanced driver: keyed settings remain callable in each enabled phase" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    const peer: Interface.Peer = .{ .short = 1, .extended = @splat(1) };
    const phases = [_]Phase{ .off, .rx, .auto_ack, .backoff, .tx, .tx_cca, .ack_rx, .ack_drain, .ed, .cca, .stopping };
    for (phases, 0..) |phase, n| {
        self.phase = phase;
        const before = EnableWrites.snapshot();
        try iface.set_mac_keys(&fixture_keys(1, 0));
        try iface.raise_frame_counter(@intCast(n));
        try iface.set_csl(.{ .period = 15, .peer = peer });
        try iface.set_csl_sample_time(n * 10);
        try iface.set_ack_probing(peer, .{ .rssi = true, .lqi = false, .link_margin = false });
        try std.testing.expectEqual(@as(u8, 40), (try iface.clock_accuracy()).ppm);
        try std.testing.expectEqual(phase, self.phase);
        try std.testing.expectEqual(@as(u32, @intCast(n)), self.delivered.mac_state.shared.keys.lookup(1).?.next);
        try before.expect_delta(0, 0);
    }
}

test "opted-out radio leaves enhanced capabilities and callbacks absent" {
    if (enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    const flags = iface.capabilities();
    try std.testing.expect(!flags.enhanced_ack and !flags.transmit_security and !flags.alternate_short_address and !flags.receive_after_transmit);
    try std.testing.expect(iface.vtable.set_mac_keys == null and iface.vtable.raise_frame_counter == null);
    try std.testing.expect(iface.vtable.set_csl == null and iface.vtable.set_csl_sample_time == null and iface.vtable.clock_accuracy == null);
    try std.testing.expect(iface.vtable.set_alternate_short_address == null and iface.vtable.set_ack_probing == null);
    try std.testing.expect(!flags.transmit_timing and iface.vtable.tx_at_lateness_us == null);
}

test "enhanced driver: CSL retry takes a new counter and keep_counter preserves bytes" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 8));
    try iface.set_csl(.{ .period = 20, .peer = .{ .short = 3, .extended = @splat(3) } });
    try iface.set_csl_sample_time(4_000);
    const plain = secured_frame(1, 1, true);
    var bytes: [plain.len + 8]u8 = undefined;
    bytes[0..15].* = plain[0..15].*;
    bytes[1] |= 2;
    bytes[15..23].* = .{ 4, 0x0d, 0, 0, 0, 0, 0x80, 0x3f };
    bytes[23..].* = plain[15..].*;
    try iface.transmit(&.{
        .bytes = &bytes,
        .channel = 25,
        .csma_ca = false,
        .max_frame_retries = 1,
        .security = .assign_counter,
    });
    try fixture_launch_tx();
    const first = self.packet[1..][0..bytes.len].*;
    try std.testing.expectEqual(@as(u32, 8), std.mem.readInt(u32, first[10..14], .little));
    try fixture_finish_tx();
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.advance(self.sender_ack_cutoff());
    try std.testing.expect(service_test_timer());
    if (self.phase == .off) try std.testing.expect(service_test_radio());
    try fixture_launch_tx();
    const second = self.packet[1..][0..bytes.len].*;
    try std.testing.expectEqual(@as(u32, 9), std.mem.readInt(u32, second[10..14], .little));
    try std.testing.expect(!std.mem.eql(u8, first[17..19], second[17..19]));
    try fixture_finish_tx();
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.advance(self.sender_ack_cutoff());
    try std.testing.expect(service_test_timer());
    _ = iface.poll().?.tx_started;
    _ = iface.poll().?.tx_started;
    const done = iface.poll().?.tx_done;
    try std.testing.expectEqualSlices(u8, second[0..23], done.sent_header.?);
    bytes[0..23].* = second[0..23].*;
    try iface.transmit(&.{
        .bytes = &bytes,
        .channel = 25,
        .csma_ca = false,
        .max_frame_retries = 0,
        .security = .keep_counter,
    });
    try fixture_launch_tx();
    try std.testing.expectEqualSlices(u8, &second, self.packet[1..][0..bytes.len]);
    try iface.sleep();
    _ = iface.poll().?.tx_done;
    try std.testing.expectEqual(@as(u32, 10), self.delivered.mac_state.shared.keys.lookup(1).?.next);
}

test "enhanced driver: removal wraps key indexes and aliased bytes share one counter" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    var keys = fixture_keys(128, 10);
    keys.next = keys.current;
    try iface.set_mac_keys(&keys);
    try iface.raise_frame_counter(14);
    const end = try fixture_receive_secured(&self, iface, &secured_frame(1, 3, true));
    try std.testing.expectEqual(@as(u32, 15), self.delivered.mac_state.shared.keys.lookup(128).?.next);
    try std.testing.expectEqual(@as(usize, 0), self.queued);
    try iface.sleep();
    const rx = iface.poll().?.rx;
    try std.testing.expect(!rx.ack_sent);
    try std.testing.expectEqual(@as(u32, 14), rx.ack_security.?.frame_counter);
    try std.testing.expectEqual(@as(u8, 1), rx.ack_security.?.key_index);
    try std.testing.expect(!phy.tick_reached(Radio.counter_now(), end +% phy.ack_txen_us));
    keys.index = 0;
    try iface.set_mac_keys(&keys);
    try std.testing.expect(self.delivered.mac_state.shared.keys.lookup(1) == null);
    try std.testing.expect(self.delivered.mac_state.shared.keys.lookup(128) == null);
}

test "enhanced driver: probing rejects too many metrics and preserves a full table until removal" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    var peer: Interface.Peer = .{ .short = 32, .extended = @splat(32) };
    const one: Interface.LinkMetrics = .{ .lqi = true, .link_margin = false, .rssi = false };
    const none: Interface.LinkMetrics = .{ .lqi = false, .link_margin = false, .rssi = false };
    try std.testing.expectError(error.InvalidArgument, iface.set_ack_probing(peer, .{ .lqi = true, .link_margin = true, .rssi = true }));
    try std.testing.expectError(error.NotFound, iface.set_ack_probing(peer, none));
    for (0..self.delivered.mac_state.shared.probes.len) |i| {
        const address: u8 = @intCast(i);
        try iface.set_ack_probing(.{ .short = address, .extended = @splat(address) }, one);
    }
    try std.testing.expectError(error.NoSpace, iface.set_ack_probing(peer, one));
    try iface.set_ack_probing(.{ .short = 1, .extended = @splat(1) }, none);
    try iface.set_ack_probing(peer, one);
    peer.short = 33;
    try iface.set_ack_probing(peer, one);
}

test "enhanced driver: promiscuous capture and unusual version-2 addressing" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    const variants = [_]struct {
        bytes: []const u8,
        promiscuous: bool = false,
        delivered: bool = true,
    }{
        // Suppressed sequence number, two short addresses and a shared PAN.
        .{ .bytes = &.{ 0x61, 0xa9, 0x34, 0x12, 3, 0, 1, 0 } },
        // Ack requested, short destination, no source and no PAN.
        .{ .bytes = &.{ 0x61, 0x28, 2, 3, 0 } },
        .{ .bytes = &.{ 0x65, 0xa8, 2, 0x34, 0x12, 3, 0, 1, 0 }, .delivered = false },
        .{ .bytes = &.{ 0x65, 0xa8, 2, 0x34, 0x12, 3, 0, 1, 0 }, .promiscuous = true },
        .{ .bytes = &.{ 0x61, 0xb8, 2, 0x34, 0x12, 3, 0, 1, 0 }, .delivered = false },
        .{ .bytes = &.{ 0x61, 0xb8, 2, 0x34, 0x12, 3, 0, 1, 0 }, .promiscuous = true },
        // A truncated header IE cannot provide an eligible ACK.
        .{ .bytes = &.{ 0x61, 0xaa, 2, 0x34, 0x12, 3, 0, 1, 0, 4, 0x0d }, .delivered = false },
    };
    for (variants) |case| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        iface.set_promiscuous(case.promiscuous);
        _ = try fixture_receive_secured(&self, iface, case.bytes);
        const event = iface.poll();
        if (case.delivered) {
            const rx = event.?.rx;
            try std.testing.expectEqualSlices(u8, case.bytes, rx.bytes);
            try std.testing.expect(!rx.ack_sent and rx.ack_security == null);
        } else try std.testing.expect(event == null);
    }
}

test "enhanced driver: replacement rejects an admitted TX and resubmission spends under the new key" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]Interface.TxSecurity{ .assign_counter, .keep_counter }) |security| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        var keys = fixture_keys(1, 5);
        try iface.set_mac_keys(&keys);
        var frame = secured_frame(1, 1, false);
        try fixture_spend_tx(&self, iface, &frame, .assign_counter, 5);
        const request: Interface.TxRequest = .{
            .bytes = &frame,
            .channel = 18,
            .csma_ca = false,
            .security = security,
            .receive_after = true,
        };
        try iface.transmit(&request);
        keys.current[0] = 9;
        try iface.set_mac_keys(&keys);
        try fixture_launch_tx();
        try std.testing.expectEqual(Phase.rx, self.phase);
        try std.testing.expectEqual(@as(u8, 18), self.listen_channel());
        const done = iface.poll().?.tx_done;
        try std.testing.expectEqual(.failed, done.status);
        try std.testing.expect(done.sent_header == null);
        try std.testing.expectEqual(@as(u32, 5), self.delivered.mac_state.shared.keys.lookup(1).?.next);
        var other = secured_frame(1, 2, false);
        try fixture_spend_tx(&self, iface, &other, .assign_counter, 5);
        try fixture_spend_tx(&self, iface, &frame, security, 6);
    }
}

// Run through the terminal and give the caller the header it would save for a resend.
fn fixture_spend_tx(self: *Radio, iface: Interface, frame: []u8, security: Interface.TxSecurity, expected: u32) !void {
    try iface.transmit(&.{
        .bytes = frame,
        .channel = 18,
        .csma_ca = false,
        .max_frame_retries = 0,
        .security = security,
    });
    try fixture_launch_tx();
    try std.testing.expect(self.tx_attempt.crypto_ok);
    try std.testing.expectEqual(expected, std.mem.readInt(u32, self.packet[11..15], .little));
    try fixture_finish_tx();
    if (frame[0] & 0x20 != 0) {
        microzig.Fixture.dispatch_ready_rx();
        microzig.Fixture.advance(self.sender_ack_cutoff());
        try std.testing.expect(service_test_timer());
    }
    _ = iface.poll().?.tx_started;
    const done = iface.poll().?.tx_done;
    try std.testing.expectEqual(if (frame[0] & 0x20 != 0) Interface.TxStatus.no_ack else .sent, done.status);
    const header_bytes = done.sent_header orelse return error.MissingSentHeader;
    try std.testing.expectEqual(expected, std.mem.readInt(u32, header_bytes[10..14], .little));
    @memcpy(frame[0..header_bytes.len], header_bytes);
}

test "enhanced driver: sleepy child resend after key rotation spends a fresh counter" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    var keys = fixture_keys(1, 5);
    try iface.set_mac_keys(&keys);
    var sleepy = secured_frame(1, 1, true);
    try fixture_spend_tx(&self, iface, &sleepy, .assign_counter, 5);
    keys.current[0] = 9;
    try iface.set_mac_keys(&keys);
    var other = secured_frame(1, 2, false);
    try fixture_spend_tx(&self, iface, &other, .assign_counter, 5);
    try fixture_spend_tx(&self, iface, &sleepy, .keep_counter, 6);
}

test "enhanced driver: an evicted resend spends a fresh counter" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 5));
    var frame = secured_frame(1, 1, false);
    try fixture_spend_tx(&self, iface, &frame, .assign_counter, 5);
    for (6..14) |counter| {
        var other = secured_frame(1, @intCast(counter), false);
        try fixture_spend_tx(&self, iface, &other, .assign_counter, @intCast(counter));
    }
    try fixture_spend_tx(&self, iface, &frame, .keep_counter, 14);
}

test "enhanced driver: changed payload cannot reuse a TX seal counter" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 5));
    var frame = secured_frame(1, 1, false);
    try fixture_spend_tx(&self, iface, &frame, .assign_counter, 5);
    frame[15] ^= 1;
    try fixture_spend_tx(&self, iface, &frame, .keep_counter, 6);
}

test "enhanced driver: even identical ACK plaintext cannot reuse an auto ACK counter" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 5));
    const end = try fixture_receive_secured(&self, iface, &secured_frame(1, 1, true));
    const ack_packet = self.delivered.mac_state.ack_packet;
    const frame = ack_packet[1..][0 .. ack_packet[0] - Interface.fcs_len];
    const offset = (try codec.frame.parse(frame)).auxiliary_offset + 1;
    try start_test_ack_on_air(end);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(service_test_radio());
    try std.testing.expectEqual(@as(u32, 5), iface.poll().?.rx.ack_security.?.frame_counter);
    try iface.transmit(&.{ .bytes = frame, .channel = 18, .csma_ca = false, .security = .keep_counter });
    try fixture_launch_tx();
    try std.testing.expect(self.tx_attempt.crypto_ok);
    try std.testing.expectEqual(@as(u32, 6), std.mem.readInt(u32, self.packet[1 + offset ..][0..4], .little));
    try fixture_finish_tx();
    _ = iface.poll().?.tx_started;
    const done = iface.poll().?.tx_done;
    try std.testing.expectEqual(.sent, done.status);
    try std.testing.expectEqual(@as(u32, 6), std.mem.readInt(u32, done.sent_header.?[offset..][0..4], .little));
}

test "enhanced driver: keep without a TX seal spends the live floor" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 7));
    var frame = secured_frame(1, 1, true);

    // A supplied counter ahead of the floor never chooses the nonce.
    std.mem.writeInt(u32, frame[10..14], 100, .little);
    try fixture_spend_tx(&self, iface, &frame, .keep_counter, 7);

    // For a miss, the fresh counter is read at launch, after any floor raise.
    std.mem.writeInt(u32, frame[10..14], 20, .little);
    try iface.transmit(&.{ .bytes = &frame, .channel = 18, .csma_ca = false, .security = .keep_counter });
    try iface.raise_frame_counter(21);
    try fixture_launch_tx();
    try std.testing.expect(self.tx_attempt.crypto_ok);
    try std.testing.expectEqual(@as(u32, 21), std.mem.readInt(u32, self.packet[11..15], .little));
    try iface.sleep();
    try std.testing.expectEqual(@as(u32, 21), std.mem.readInt(u32, iface.poll().?.tx_done.sent_header.?[10..14], .little));
}

test "enhanced driver: configure overrides receive-after even with a terminal latched" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.transmit(&.{ .bytes = &test_unicast, .channel = 18, .csma_ca = false, .receive_after = true });
    try fixture_launch_tx();
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    var config = self.rx_settings.current().config;
    config.rx_on_when_idle = true;
    try self.configure(config);
    try std.testing.expectEqual(@as(u8, 25), self.listen_channel());
    _ = iface.poll().?.tx_started;
    try std.testing.expectEqual(.sent, iface.poll().?.tx_done.status);
}

test "enhanced coex: configure rejecting invalid settings preserves receive-after" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.transmit(&.{ .bytes = &test_unicast, .channel = 18, .csma_ca = false, .receive_after = true });
    var config = self.rx_settings.current().config;
    config.rx_on_when_idle = !config.rx_on_when_idle;
    config.max_be = 0;
    try std.testing.expectError(error.InvalidArgument, self.configure(config));
    timed_fixture_grant(&self);
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(timed_fixture_radio());
    microzig.Fixture.advance(microzig.fx.tick +% 200);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(timed_fixture_radio());
    microzig.Fixture.advance(microzig.fx.tick +% 1_000);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(timed_fixture_radio());
    _ = iface.poll().?.tx_started;
    try std.testing.expectEqual(.sent, iface.poll().?.tx_done.status);
    try std.testing.expect(self.rx_settings.current().config.rx_on_when_idle);
    try std.testing.expectEqual(@as(u8, 18), self.listen_channel());
}

test "enhanced driver: cipher errors and cancellations report a spent counter" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]struct { fail: bool, security: Interface.TxSecurity }{
        .{ .fail = false, .security = .assign_counter },
        .{ .fail = false, .security = .keep_counter },
        .{ .fail = true, .security = .assign_counter },
    }) |case| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.set_mac_keys(&fixture_keys(1, 7));
        self.delivered.crypto_test_fail = case.fail;
        var frame = secured_frame(1, 1, false);
        frame[10] = 7;
        try iface.transmit(&.{
            .bytes = &frame,
            .channel = 18,
            .csma_ca = false,
            .security = case.security,
            .receive_after = true,
        });
        try fixture_launch_tx();
        if (case.fail) {
            try std.testing.expect(std.mem.allEqual(u8, self.packet[16..22], 0));
            try fixture_finish_tx();
            _ = iface.poll().?.tx_started;
        } else {
            // The SFD has yet to end and no tx_started is owed.
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            try iface.sleep();
        }
        const done = iface.poll().?.tx_done;
        try std.testing.expectEqual(if (case.fail) Interface.TxStatus.failed else .aborted, done.status);
        try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, done.sent_header.?[10..14], .little));
        try std.testing.expectEqual(case.fail, self.rx_settings.current().config.rx_on_when_idle);
    }
}

test "enhanced coex: a slot margin stop reports the spent counter and resumes RX on the TX channel" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try coex_test_begin(&self, .{ .rx_on_when_idle = false });
    try iface.set_mac_keys(&fixture_keys(1, 7));
    const frame = secured_frame(1, 1, false);
    try iface.transmit(&.{
        .bytes = &frame,
        .channel = 18,
        .csma_ca = false,
        .receive_after = true,
        .security = .assign_counter,
    });
    fake_start_slot();
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    try std.testing.expect(self.tx.plan.sealed_ok);
    _ = fake_end_slot();
    const done = iface.poll().?.tx_done;
    try std.testing.expectEqual(.aborted, done.status);
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, done.sent_header.?[10..14], .little));
    try std.testing.expect(self.rx_settings.current().config.rx_on_when_idle);
    try std.testing.expectEqual(@as(u8, 18), self.receive_intent.channel);
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
    coex_service();
    fake_start_slot();
    try std.testing.expectEqual(Phase.rx, self.phase);
    try std.testing.expectEqual(@as(u8, 18), self.listen_channel());
}

test "enhanced coex: a slot margin stop that cannot disable RADIO quarantines without receive-after" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try coex_test_begin(&self, .{ .channel = 25, .rx_on_when_idle = false });
    try iface.set_mac_keys(&fixture_keys(1, 7));
    const frame = secured_frame(1, 1, false);
    try iface.transmit(&.{
        .bytes = &frame,
        .channel = 18,
        .csma_ca = false,
        .receive_after = true,
        .security = .assign_counter,
    });
    fake_start_slot();
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
    try std.testing.expect(self.tx.plan.sealed_ok);
    microzig.fx.disable_stalls = true;
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    try std.testing.expect(self.quarantined);
    try std.testing.expectEqual(.radio_timeout, iface.poll().?.fault.reason);
    const done = iface.poll().?.tx_done;
    try std.testing.expectEqual(.aborted, done.status);
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, done.sent_header.?[10..14], .little));
    try std.testing.expect(!self.rx_settings.current().config.rx_on_when_idle);
    try std.testing.expectEqual(@as(u8, 25), self.receive_intent.channel);
    try std.testing.expect(iface.poll() == null);
}

test "enhanced coex: a fault preserves an earned completion without enabling receive-after" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try coex_test_begin(&self, .{ .channel = 25, .rx_on_when_idle = false });
    try iface.transmit(&.{ .bytes = &test_unicast, .channel = 18, .csma_ca = false, .receive_after = true });
    self.tx.earned_terminal = .sent;
    self.enter_fault(.radio_timeout);
    try std.testing.expectEqual(.radio_timeout, iface.poll().?.fault.reason);
    try std.testing.expectEqual(.sent, iface.poll().?.tx_done.status);
    try std.testing.expect(!self.rx_settings.current().config.rx_on_when_idle);
    try std.testing.expectEqual(@as(u8, 25), self.receive_intent.channel);
}

test "enhanced coex: secured auto ACK seals within a grant and reports cipher failures" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |fail| {
        var self: Radio = undefined;
        defer owner = null;
        const extended = [8]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
        const iface = try coex_test_begin(&self, .{
            .pan_id = 0x1234,
            .short_address = 3,
            .extended_address = extended,
            .rx_on_when_idle = false,
        });
        try iface.set_mac_keys(&fixture_keys(1, 25));
        self.delivered.crypto_test_hook = fixture_check_crypto_arm;
        self.delivered.crypto_test_fail = fail;
        try iface.receive(25);
        fake_start_slot();
        _ = coex_test_margin(&self, coex.ack_us + coex.mask_max_us + 1_000);
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, &secured_frame(1, 1, true));
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        microzig.Fixture.advance(microzig.fx.tick +% 750);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        try std.testing.expectEqual(Phase.auto_ack, self.phase);
        const launch = timer.CC[ack_launch_cc].raw;
        const bytes = self.delivered.mac_state.ack_packet[1..][0 .. self.delivered.mac_state.ack_packet[0] - Interface.fcs_len];
        const parsed = try codec.frame.parse(bytes);
        var mic: [4]u8 = @splat(0);
        if (!fail) try mac.seal(self.delivered.mac_state.shared.keys.lookup(1).?, .{ .extended = extended, .counter = 25, .level = 5 }, bytes[0..parsed.payload_offset], &.{}, &.{}, &mic, false);
        try std.testing.expectEqualSlices(u8, &mic, bytes[parsed.payload_end..]);
        microzig.Fixture.advance(launch);
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
        microzig.Fixture.advance(launch +% 1_000);
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        try std.testing.expect(microzig.Fixture.dispatch(.RADIO, fake_radio_irq));
        const rx = iface.poll().?.rx;
        try std.testing.expectEqual(!fail, rx.ack_sent);
        try std.testing.expectEqual(@as(u32, 25), rx.ack_security.?.frame_counter);
    }
}

fn timed_fixture_begin(self: *Radio) !Interface {
    return if (coex_enabled)
        coex_test_begin(self, .{ .channel = 25, .pan_id = 0x1234, .short_address = 3, .rx_on_when_idle = false })
    else
        init_test_radio(self);
}

fn timed_fixture_grant(self: *Radio) void {
    if (coex_enabled) {
        if (self.waiting_tx()) |waiting| {
            if (!waiting.coex_requested and self.coexistence().session.get() != .requested) {
                microzig.Fixture.advance(timer.CC[deadline_cc].raw);
                std.debug.assert(service_test_timer());
            }
        }
        coex_service();
        fake_start_slot();
        _ = coex_test_margin(self, 20_000);
    }
}

fn timed_fixture_radio() bool {
    return if (coex_enabled) microzig.Fixture.dispatch(.RADIO, fake_radio_irq) else service_test_radio();
}

fn timed_fixture_request(iface: Interface, sfd: u64, cca: bool) !void {
    try iface.transmit(&.{
        .bytes = &test_unicast,
        .channel = 18,
        .tx_at_us = sfd,
        .csma_ca = cca,
        .max_csma_backoffs = 255,
        .max_frame_retries = 0,
    });
}

test "enhanced coex: timed TX takes the launch channel only after retiring RX" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]enum { quiet, incomplete, complete }{ .quiet, .incomplete, .complete }) |rx| {
        for ([_]bool{ false, true }) |cca| {
            var self: Radio = undefined;
            defer owner = null;
            const iface = try timed_fixture_begin(&self);
            try iface.receive(25);
            timed_fixture_grant(&self);
            microzig.Fixture.dispatch_ready_rx();
            const sfd = iface.now_us() + 3_000;
            try timed_fixture_request(iface, sfd, cca);
            if (coex_enabled) {
                microzig.Fixture.advance(timer.CC[deadline_cc].raw);
                try std.testing.expect(service_test_timer());
            }
            const commit = timer.CC[deadline_cc].raw;
            const launch = commit +% timed_launch_lead_us;
            try std.testing.expectEqual(Phase.rx, self.phase);
            if (rx != .quiet) {
                test_frame(&self, &test_ack_request);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                try std.testing.expect(timed_fixture_radio());
            }
            microzig.Fixture.advance(commit);
            if (rx == .complete) microzig.Fixture.raise(&radio.EVENTS_END);
            if (rx == .complete and coex_enabled) {
                try std.testing.expect(timed_fixture_radio());
            } else try std.testing.expect(service_test_timer());
            try std.testing.expectEqual(if (cca) Phase.tx_cca else Phase.tx, self.phase);
            try std.testing.expectEqual(launch, timer.CC[ack_launch_cc].raw);
            try std.testing.expectEqual(.Disabled, radio.STATE.read().STATE);
            if (rx != .quiet) {
                const event = iface.poll().?;
                if (rx == .complete) {
                    try std.testing.expect(!event.rx.ack_sent);
                } else try std.testing.expectEqual(.aborted, event.rx_error);
            }
            microzig.Fixture.advance(launch);
            if (cca) {
                microzig.Fixture.advance(launch +% phy.fast_rx_ramp_us);
                microzig.Fixture.dispatch_ready_rx();
                try std.testing.expect(timed_fixture_radio());
                try std.testing.expectEqual(launch +% phy.fast_rx_ramp_us, self.measurement_origin.?);
                microzig.Fixture.advance(launch +% coex.measurement_air_us);
                microzig.Fixture.raise(&radio.EVENTS_CCAIDLE);
                try std.testing.expect(timed_fixture_radio());
            }
            microzig.Fixture.advance(launch +% if (cca) @as(u32, 190) else 41);
            const starts = microzig.fx.start_writes;
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            try std.testing.expect(timed_fixture_radio());
            try std.testing.expectEqual(starts + 1, microzig.fx.start_writes);
            try std.testing.expect(!ack_launch.enabled());
            const sfd_tick = launch +% if (cca) phy.timed_rxen_to_sfd_us else phy.timed_txen_to_sfd_us;
            microzig.Fixture.advance(sfd_tick -% phy.tx_address_lead_us);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(sfd_tick +% phy.sfd_to_frame_end_us(test_unicast.len + Interface.fcs_len));
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
            try std.testing.expect(timed_fixture_radio());
            try std.testing.expectEqual(sfd, iface.poll().?.tx_started.timestamp_us.?);
            try std.testing.expectEqual(.sent, iface.poll().?.tx_done.status);
        }
    }
}

test "enhanced coex: timed requests miss past or crossed ticks and retire their route" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]enum { past, near, crossed, no_grant }{ .past, .near, .crossed, .no_grant }) |condition| {
        if (condition == .no_grant and !coex_enabled) continue;
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        const now = iface.now_us();
        const sfd = switch (condition) {
            .past => now -| 1,
            .near => now + 100,
            .crossed, .no_grant => now + 3_000,
        };
        try timed_fixture_request(iface, sfd, false);
        if (condition == .crossed or condition == .no_grant) {
            if (condition == .crossed) {
                timed_fixture_grant(&self);
                microzig.fx.expire_on_launch_arm = timer.CC[deadline_cc].raw +% timed_launch_lead_us;
            } else if (coex_enabled) {
                microzig.Fixture.advance(timer.CC[deadline_cc].raw);
                try std.testing.expect(service_test_timer());
            }
            microzig.Fixture.advance(timer.CC[deadline_cc].raw);
            try std.testing.expect(service_test_timer());
        }
        try std.testing.expectEqual(.missed, iface.poll().?.tx_done.status);
        try std.testing.expect(!ack_launch.enabled());
        try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_enables);
    }
}

test "enhanced coex: timed launch suppresses an owed ACK and leaves one already on air alone" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]enum { fits, conflicts, on_air }{ .fits, .conflicts, .on_air }) |ack| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        try iface.receive(25);
        timed_fixture_grant(&self);
        microzig.Fixture.dispatch_ready_rx();
        if (ack != .on_air)
            try timed_fixture_request(iface, iface.now_us() + if (ack == .fits) @as(u64, 3_000) else 700, false);
        test_frame(&self, &test_ack_request);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(timed_fixture_radio());
        microzig.Fixture.advance(microzig.fx.tick +% 30);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(timed_fixture_radio());
        if (ack == .conflicts) {
            try std.testing.expect(!iface.poll().?.rx.ack_sent);
            continue;
        }
        try std.testing.expectEqual(Phase.auto_ack, self.phase);
        const launch = timer.CC[ack_launch_cc].raw;
        microzig.Fixture.advance(launch);
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
        if (ack == .on_air) {
            try timed_fixture_request(iface, iface.now_us() + timed_launch_lead_us + 300, false);
            try std.testing.expect(self.waiting_tx() != null);
            microzig.Fixture.advance(timer.CC[deadline_cc].raw);
            try std.testing.expect(service_test_timer());
            try std.testing.expect(iface.poll() == null);
            try std.testing.expectEqual(Phase.auto_ack, self.phase);
        }
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        if (ack == .fits) {
            // Let the timed commitment dispatch see the completed ACK first.
            const commit = self.timed_commit_time(self.waiting_tx().?);
            microzig.Fixture.advance(self.public_tick +% @as(u32, @truncate(commit -% self.public_time)));
        }
        try std.testing.expect(timed_fixture_radio());
        if (ack == .fits) try std.testing.expectEqual(Phase.tx, self.phase);
        const received = iface.poll() orelse return error.MissingEvent;
        try std.testing.expect(received == .rx and received.rx.ack_sent);
        if (ack == .on_air) try std.testing.expectEqual(.missed, iface.poll().?.tx_done.status);
    }
}

test "enhanced coex: window cutoff uses captured SFD and keeps a qualifying frame and ACK" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |before| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        const start = iface.now_us() + 1_000;
        try iface.receive_at(20, start, 2_000);
        const start_tick = timer.CC[deadline_cc].raw;
        microzig.Fixture.advance(start_tick);
        try std.testing.expect(service_test_timer());
        if (coex_enabled) try std.testing.expectEqual(Phase.off, self.phase);
        timed_fixture_grant(&self);
        try std.testing.expectEqual(Phase.rx, self.phase);
        try std.testing.expectEqual(@as(u8, 20), self.listen_channel());
        microzig.Fixture.dispatch_ready_rx();
        const cutoff = start_tick +% 2_000;
        microzig.Fixture.advance(if (before) cutoff -% 1 else cutoff +% 1);
        test_frame(&self, &test_ack_request);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_timer());
        if (before) {
            try std.testing.expectEqual(Phase.stopping, self.phase);
            microzig.Fixture.advance(cutoff +% 300);
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(timed_fixture_radio());
            try std.testing.expectEqual(Phase.auto_ack, self.phase);
            microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
            try std.testing.expect(timed_fixture_radio());
            try std.testing.expect(iface.poll().?.rx.ack_sent);
        }
        try std.testing.expect(iface.poll() == null);
        try std.testing.expectEqual(Phase.off, self.phase);
    }
}

test "enhanced coex: window handover, cancellation, sleep and disable retain only eligible windows" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive_at(20, iface.now_us(), 3_000);
    timed_fixture_grant(&self);
    const next = iface.now_us() + 2_000;
    try iface.receive_at(21, next, 2_000);
    const next_tick = timer.CC[deadline_cc].raw;
    try std.testing.expectEqual(@as(u8, 20), self.listen_channel());
    microzig.Fixture.advance(next_tick);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(@as(u8, 21), self.listen_channel());
    try iface.receive_at(0, 0, 0);
    try std.testing.expectEqual(Phase.off, self.phase);

    try iface.receive_at(22, iface.now_us() + 2_000, 1_000);
    try iface.sleep();
    try std.testing.expect(self.delivered.next_window != null);
    if (coex_enabled) _ = fake_end_slot();
    try iface.disable();
    try std.testing.expect(self.delivered.next_window == null and self.delivered.window == null);
}

fn latch_frame_past_window_cutoff() void {
    microzig.Fixture.advance(owner.?.delivered.window_cutoff.? +% 1);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.advance(microzig.fx.tick +% 400);
    microzig.Fixture.raise(&radio.EVENTS_END);
}

test "enhanced coex: a margin close keeps the open window's cutoff with a successor queued" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive_at(20, iface.now_us(), 1_000);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    _ = coex_test_margin(&self, 3_000);
    test_frame(&self, &test_unicast);
    microzig.fx.on_after_normal = latch_frame_past_window_cutoff;
    try iface.receive_at(21, iface.now_us() + 5_000, 1_000);
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    try std.testing.expect(iface.poll() == null);
}

test "enhanced coex: a queued window leaves the open one its own end" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]u8{ 20, 21 }) |next_channel| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        const start = iface.now_us();
        try iface.receive_at(20, start, 2_000);
        timed_fixture_grant(&self);
        microzig.Fixture.dispatch_ready_rx();
        try iface.receive_at(next_channel, start + 6_000, 2_000);
        const end = timer.CC[deadline_cc].raw;
        try std.testing.expectEqual(self.public_tick +% @as(u32, @truncate(start + 2_000 -% self.public_time)), end);

        // A frame that starts in the gap is neither delivered nor ACKed,
        // even if it arrives before the window's end is serviced.
        microzig.Fixture.advance(end +% 1);
        test_frame(&self, &test_ack_request);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(service_test_timer());
        try std.testing.expectEqual(Phase.off, self.phase);
        try std.testing.expect(iface.poll() == null);
        try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_enables);
        try std.testing.expect(self.delivered.window == null);

        const enables = microzig.fx.rx_enables;
        const next_start = timer.CC[deadline_cc].raw;
        try std.testing.expectEqual(end +% 4_000, next_start);
        microzig.Fixture.advance(next_start);
        try std.testing.expect(service_test_timer());
        if (coex_enabled and self.phase == .off) timed_fixture_grant(&self);
        try std.testing.expectEqual(Phase.rx, self.phase);
        try std.testing.expectEqual(enables + 1, microzig.fx.rx_enables);
        try std.testing.expectEqual(next_channel, self.listen_channel());
        microzig.Fixture.advance(next_start +% 2_000);
        try std.testing.expect(service_test_timer());
        try std.testing.expectEqual(Phase.off, self.phase);
    }
}

test "enhanced coex: late service rejects a frame from the gap before a same-channel successor" {
    if (!enhanced) return error.SkipZigTest;
    // The frame's SFD, from the open window's start, and whether either window covers it.
    for ([_]struct { sfd: u32, next_start: u64, delivered: bool }{
        .{ .sfd = 1_999, .next_start = 4_000, .delivered = true },
        .{ .sfd = 2_000, .next_start = 4_000, .delivered = false },
        .{ .sfd = 3_000, .next_start = 4_000, .delivered = false },
        .{ .sfd = 2_000, .next_start = 2_001, .delivered = false },
        .{ .sfd = 2_000, .next_start = 2_000, .delivered = true },
        .{ .sfd = 3_000, .next_start = 1_500, .delivered = true },
    }) |case| {
        for ([_]bool{ false, true }) |timer_first| {
            for ([_]bool{ false, true }) |complete| {
                var self: Radio = undefined;
                defer owner = null;
                const iface = try timed_fixture_begin(&self);
                const start = iface.now_us();
                try iface.receive_at(20, start, 2_000);
                timed_fixture_grant(&self);
                microzig.Fixture.dispatch_ready_rx();
                try iface.receive_at(20, start + case.next_start, 4_000);
                const start_tick = self.public_tick +% @as(u32, @truncate(start -% self.public_time));
                microzig.Fixture.advance(start_tick +% case.sfd);
                test_frame(&self, &test_unicast);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                microzig.Fixture.advance(start_tick +% case.sfd +% 400);
                if (complete) microzig.Fixture.raise(&radio.EVENTS_END);
                // Service waits until the successor is due.
                microzig.Fixture.advance(start_tick +% 4_200);
                _ = if (timer_first) service_test_timer() else timed_fixture_radio();
                _ = if (timer_first) timed_fixture_radio() else service_test_timer();
                if (!complete and case.delivered) {
                    microzig.Fixture.raise(&radio.EVENTS_END);
                    try std.testing.expect(timed_fixture_radio());
                }
                const event = iface.poll();
                if (case.delivered) {
                    try std.testing.expectEqual(@as(u8, 20), (event orelse return error.MissingEvent).rx.channel);
                } else try std.testing.expect(event == null);
                try std.testing.expectEqual(Phase.rx, self.phase);
                try std.testing.expectEqual(start + case.next_start + 4_000, self.delivered.window_arm.?.end);
            }
        }
    }
}

test "enhanced coex: idle RX turned on during a window takes over its arm" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |use_configure| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        try iface.receive_at(20, iface.now_us(), 50_000);
        timed_fixture_grant(&self);
        microzig.Fixture.dispatch_ready_rx();
        try std.testing.expectEqual(@as(u8, 20), self.listen_channel());
        // Drain what the setup pended, so only the setting can pend the dispatch below.
        while (timed_fixture_radio() or service_test_timer()) {}
        if (use_configure) {
            var settings = self.rx_settings.current().config;
            settings.rx_on_when_idle = true;
            try self.configure(settings);
        } else try iface.set_rx_on_when_idle(true);
        try std.testing.expect(if (coex_enabled) service_test_timer() else service_test_radio());
        try std.testing.expectEqual(Phase.rx, self.phase);
        try std.testing.expectEqual(@as(u8, 25), self.listen_channel());
        try std.testing.expect(self.delivered.window_cutoff == null);
    }
}

test "enhanced coex: a due successor survives a deferred radio decision" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |timed| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        const start = iface.now_us();
        try iface.receive_at(20, start, 2_000);
        timed_fixture_grant(&self);
        microzig.Fixture.dispatch_ready_rx();
        const start_tick = self.public_tick +% @as(u32, @truncate(start -% self.public_time));
        if (timed) {
            try iface.receive_at(21, start + 3_000, 5_000);
            microzig.Fixture.advance(start_tick +% 1_910);
        } else {
            try iface.receive_at(21, start + 2_000, 3_000);
            microzig.Fixture.advance(start_tick +% 1_910);
        }
        test_frame(&self, &test_unicast);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(timed_fixture_radio());
        microzig.Fixture.advance(start_tick +% 2_006);
        microzig.Fixture.inject_latch_only(&radio.EVENTS_BCMATCH);
        if (timed) {
            try timed_fixture_request(iface, start + 6_000, false);
            // The ended window must not hold the successor back for the TX.
            try std.testing.expect(!self.delivered.timed_tx.?.keep_window);
        } else {
            try iface.receive_at(22, start + 8_000, 3_000);
            try std.testing.expectEqual(@as(u8, 21), (self.delivered.window orelse return error.MissingWindow).channel);
            try std.testing.expectEqual(@as(u8, 22), self.delivered.next_window.?.channel);
        }
    }
}

test "enhanced coex: a successor that has already ended leaves the open window" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive_at(20, iface.now_us(), 10_000);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    microzig.Fixture.advance(microzig.fx.tick +% 3_000);
    try iface.receive_at(21, iface.now_us() - 2_000, 1_000);
    try std.testing.expectEqual(Phase.rx, self.phase);
    try std.testing.expectEqual(@as(u8, 20), self.listen_channel());
    try std.testing.expect(self.delivered.next_window == null);
}

test "enhanced coex: a same-channel successor without a gap keeps RX and a frame across the boundary" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]u64{ 1_000, 2_000 }) |next_start| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        const start = iface.now_us();
        try iface.receive_at(20, start, 2_000);
        timed_fixture_grant(&self);
        microzig.Fixture.dispatch_ready_rx();
        try iface.receive_at(20, start + next_start, 4_000);
        const handover = timer.CC[deadline_cc].raw;
        microzig.Fixture.advance(handover +% 1);
        test_frame(&self, &test_unicast);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        // RADIO can be serviced before the boundary's compare.
        try std.testing.expect(timed_fixture_radio());
        _ = service_test_timer();
        try std.testing.expectEqual(Phase.rx, self.phase);
        microzig.Fixture.advance(handover +% 400);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(timed_fixture_radio());
        try std.testing.expectEqual(@as(u8, 20), (iface.poll() orelse return error.MissingEvent).rx.channel);
        try std.testing.expectEqual(Phase.rx, self.phase);
    }
}

test "enhanced coex: pending timed TX keeps a receive window closed" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    const now = iface.now_us();
    try timed_fixture_request(iface, now + 4_000, false);
    timed_fixture_grant(&self);
    const window_start = iface.now_us() + 500;
    try iface.receive_at(20, window_start, 5_000);
    const window_start_tick = self.public_tick +% @as(u32, @truncate(window_start -% self.public_time));
    microzig.Fixture.advance(window_start_tick);
    _ = service_test_timer();
    try std.testing.expectEqual(Phase.off, self.phase);
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.rx_enables);
    try iface.sleep();
    try std.testing.expectEqual(.aborted, iface.poll().?.tx_done.status);
    try std.testing.expect(self.delivered.window == null);
}

test "enhanced coex: cancelling a window while TX waits defers the next window" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive_at(20, iface.now_us(), 10_000);
    timed_fixture_grant(&self);
    try std.testing.expectEqual(Phase.rx, self.phase);
    try timed_fixture_request(iface, iface.now_us() + 4_000, false);
    try iface.receive_at(0, 0, 0);
    try iface.receive_at(21, iface.now_us(), 10_000);
    try std.testing.expectEqual(Phase.off, self.phase);
    try std.testing.expectEqual(@as(u8, 21), self.delivered.window.?.channel);
}

test "enhanced coex: an owned window frame hands off to untimed TX, ED or CCA" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]Phase{ .tx, .ed, .cca }) |next| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        try iface.receive_at(20, iface.now_us(), 10_000);
        timed_fixture_grant(&self);
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, &test_unicast);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(timed_fixture_radio());
        switch (next) {
            .tx => try iface.transmit(&.{ .bytes = &test_unicast, .channel = 18, .csma_ca = false }),
            .ed => try iface.energy_scan(18, 128),
            .cca => try iface.cca(),
            else => unreachable,
        }
        try std.testing.expectEqual(Phase.stopping, self.phase);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(timed_fixture_radio());
        try std.testing.expectEqual(@as(u8, 20), (iface.poll() orelse return error.MissingEvent).rx.channel);
        try std.testing.expectEqual(next, self.phase);
    }
}

test "enhanced coex: Thread address filtering is available before enable and does not ACK unaddressed frames" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.disable();
    try iface.set_accept_unaddressed(true);
    try iface.enable();
    try iface.receive(25);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    const unaddressed = [_]u8{ 0x21, 0x80, 7, 0xaa, 0xbb, 1, 0 };
    test_frame(&self, &unaddressed);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(timed_fixture_radio());
    const frame = iface.poll().?.rx;
    try std.testing.expectEqualSlices(u8, &unaddressed, frame.bytes);
    try std.testing.expect(!frame.ack_sent);
}

test "enhanced coex: timed CCA is attempted once and keeps its terminal after a busy assessment" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    const sfd = iface.now_us() + 3_000;
    try std.testing.expectError(error.InvalidArgument, iface.transmit(&.{
        .bytes = &test_unicast,
        .channel = 18,
        .tx_at_us = sfd,
    }));
    try std.testing.expectError(error.InvalidArgument, timed_fixture_request(iface, sfd + (1 << 31), true));
    try timed_fixture_request(iface, sfd, true);
    try std.testing.expectError(error.Busy, iface.receive(25));
    try std.testing.expectError(error.Busy, iface.energy_scan(25, 128));
    try std.testing.expectError(error.Busy, iface.cca());
    timed_fixture_grant(&self);
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    const launch = timer.CC[ack_launch_cc].raw;
    microzig.Fixture.advance(launch +% phy.fast_rx_ramp_us);
    microzig.Fixture.dispatch_ready_rx();
    try std.testing.expect(timed_fixture_radio());
    microzig.Fixture.advance(launch +% coex.measurement_air_us);
    microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expectEqual(.channel_access_failure, iface.poll().?.tx_done.status);
    try std.testing.expectEqual(@as(usize, 1), microzig.fx.cca_starts);
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_enables);
}

test "enhanced coex: an in-progress window owner survives its successor taking over" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive_at(20, iface.now_us(), 3_000);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    try iface.receive_at(21, iface.now_us() + 2_000, 3_000);
    const handover = timer.CC[deadline_cc].raw;
    microzig.Fixture.advance(handover -% 100);
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(timed_fixture_radio());
    microzig.Fixture.advance(handover);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(Phase.stopping, self.phase);
    microzig.Fixture.advance(handover +% 400);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expectEqual(@as(u8, 20), iface.poll().?.rx.channel);
    try std.testing.expectEqual(@as(u8, 21), self.listen_channel());
    try std.testing.expectEqual(Phase.rx, self.phase);
}

test "enhanced coex: a replaced key prevents a timed hardware launch" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    var keys = fixture_keys(1, 7);
    try iface.set_mac_keys(&keys);
    try iface.transmit(&.{
        .bytes = &secured_frame(1, 1, false),
        .channel = 18,
        .tx_at_us = iface.now_us() + 3_000,
        .csma_ca = false,
        .max_frame_retries = 0,
        .security = .assign_counter,
    });
    keys.current[0] ^= 0xff;
    try iface.set_mac_keys(&keys);
    timed_fixture_grant(&self);
    const commit = timer.CC[deadline_cc].raw;
    microzig.Fixture.advance(commit);
    try std.testing.expect(service_test_timer());
    microzig.Fixture.advance(commit +% timed_launch_lead_us);
    const done = iface.poll().?.tx_done;
    try std.testing.expectEqual(.failed, done.status);
    try std.testing.expect(done.sent_header == null);
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_enables);
}

test "enhanced coex: a key replaced after a timed launch reports the start" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |on_air| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        var keys = fixture_keys(1, 7);
        try iface.set_mac_keys(&keys);
        const sfd = iface.now_us() + 3_000;
        try iface.transmit(&.{
            .bytes = &secured_frame(1, 1, false),
            .channel = 18,
            .tx_at_us = sfd,
            .csma_ca = false,
            .max_frame_retries = 0,
            .security = .assign_counter,
        });
        timed_fixture_grant(&self);
        microzig.Fixture.advance(timer.CC[deadline_cc].raw);
        try std.testing.expect(service_test_timer());
        keys.current[0] ^= 0xff;
        try iface.set_mac_keys(&keys);
        const launch = timer.CC[ack_launch_cc].raw;
        microzig.fx.timer_step = 0;
        microzig.Fixture.advance(launch +% 41);
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
        microzig.Fixture.advance(launch +% (phy.timed_txen_to_sfd_us - phy.tx_address_lead_us));
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        if (on_air) microzig.Fixture.advance(launch +% phy.timed_txen_to_sfd_us);
        try std.testing.expect(timed_fixture_radio());
        if (on_air) try std.testing.expectEqual(sfd, (iface.poll() orelse return error.MissingEvent).tx_started.timestamp_us.?);
        const done = (iface.poll() orelse return error.MissingEvent).tx_done;
        try std.testing.expectEqual(.failed, done.status);
        try std.testing.expect(done.sent_header == null);
        try std.testing.expect(iface.poll() == null);
    }
}

test "enhanced coex: a due window waits for explicit RX and resumes after its frame" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive(25);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    const start = iface.now_us() + 2_000;
    try iface.receive_at(24, start, 2_000);
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(@as(u8, 25), self.listen_channel());
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.advance(microzig.fx.tick +% 300);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expectEqual(@as(u8, 25), iface.poll().?.rx.channel);
    try std.testing.expectEqual(@as(u8, 24), self.listen_channel());
    try std.testing.expectEqual(Phase.rx, self.phase);
}

test "enhanced coex: window registration catches a start crossed during compare setup" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    const start = iface.now_us() + 1_000;
    microzig.fx.expire_on_compare_arm = self.public_tick +% @as(u32, @truncate(start -% self.public_time));
    try iface.receive_at(22, start, 2_000);
    try std.testing.expect(microzig.fx.expire_on_compare_arm == null);
    timed_fixture_grant(&self);
    try std.testing.expectEqual(Phase.rx, self.phase);
    try std.testing.expectEqual(@as(u8, 22), self.listen_channel());
}

test "enhanced driver: registering a window during END settlement preserves idle RX" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.set_rx_on_when_idle(true);
    try std.testing.expect(self.receive_intent.request() == null);
    microzig.Fixture.dispatch_ready_rx();
    const start = iface.now_us() + 1_000;
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try iface.receive_at(20, start, 3_000);
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(@as(u8, 25), (iface.poll() orelse return error.MissingEvent).rx.channel);
    try std.testing.expectEqual(@as(u8, 25), self.listen_channel());
    try std.testing.expectEqual(Phase.rx, self.phase);
}

test "enhanced coex: timed commitment aborts an incomplete owner retained at a cutoff" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]enum { window_submission, window_cutoff, response_cutoff }{ .window_submission, .window_cutoff, .response_cutoff }) |origin| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        const window = origin != .response_cutoff;
        if (window) {
            try iface.receive_at(20, iface.now_us(), if (origin == .window_submission) 6_000 else 2_000);
        } else {
            try iface.receive(25);
        }
        timed_fixture_grant(&self);
        microzig.Fixture.dispatch_ready_rx();
        const now = iface.now_us();
        const cutoff = if (window) timer.CC[deadline_cc].raw else microzig.fx.tick +% 1_000;
        if (!window) {
            self.poll_response = .{ .channel = 25, .end_deadline = cutoff };
            self.arm_at(cutoff);
        }
        test_frame(&self, &test_unicast);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try std.testing.expect(timed_fixture_radio());
        const arms = microzig.fx.rxen_writes;
        try timed_fixture_request(iface, now + 3_000, false);
        try std.testing.expectEqual(Phase.rx, self.phase);
        try std.testing.expectEqual(arms, microzig.fx.rxen_writes);
        if (origin != .window_submission) {
            microzig.Fixture.advance(cutoff);
            try std.testing.expect(service_test_timer());
            try std.testing.expectEqual(Phase.stopping, self.phase);
        }
        const timed = self.waiting_tx() orelse return error.MissingTimedTx;
        const commit = self.public_tick +% @as(u32, @truncate(self.timed_commit_time(timed) -% self.public_time));
        microzig.Fixture.advance(commit);
        try std.testing.expect(service_test_timer());
        try std.testing.expectEqual(.aborted, (iface.poll() orelse return error.MissingEvent).rx_error);
        try std.testing.expectEqual(Phase.tx, self.phase);
        try std.testing.expect(ack_launch.enabled());
    }
}

test "enhanced coex: receive retunes after the last frame from an ended window" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive_at(20, iface.now_us(), 2_000);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    const cutoff = timer.CC[deadline_cc].raw;
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(timed_fixture_radio());
    microzig.Fixture.advance(cutoff);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(Phase.stopping, self.phase);
    try iface.receive(21);
    try std.testing.expectEqual(@as(u8, 20), self.listen_channel());
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expectEqual(@as(u8, 20), (iface.poll() orelse return error.MissingEvent).rx.channel);
    try std.testing.expectEqual(@as(u8, 21), self.listen_channel());
    try std.testing.expectEqual(Phase.rx, self.phase);
}

test "enhanced coex: the last window compare cannot trigger RX housekeeping" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive(25);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    try iface.receive_at(20, iface.now_us() + 1_000, 1_000);
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    const before = microzig.fx.rxen_writes;
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    try std.testing.expect(!self.timing_active());
    try std.testing.expectEqual(before, microzig.fx.rxen_writes);
    try std.testing.expectEqual(@as(u8, 25), self.listen_channel());
}

test "enhanced coex: a due blocked window becomes the predecessor of a same-channel successor" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive(25);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    const start = iface.now_us() + 1_000;
    try iface.receive_at(20, start, 2_000);
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    try iface.receive_at(20, start + 2_000, 2_000);
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expectEqual(@as(u8, 25), (iface.poll() orelse return error.MissingEvent).rx.channel);
    try std.testing.expectEqual(@as(u8, 20), self.listen_channel());
    microzig.Fixture.dispatch_ready_rx();
    const arms = microzig.fx.rxen_writes;
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(arms, microzig.fx.rxen_writes);
    try std.testing.expectEqual(start + 4_000, self.delivered.window_arm.?.end);
}

test "enhanced coex: a receive window with a full FIFO reports overrun" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    for (0..event_capacity) |_| self.enqueue(.{ .rx_error = .aborted });
    try iface.receive_at(20, iface.now_us(), 2_000);
    timed_fixture_grant(&self);
    try std.testing.expectEqual(Phase.rx, self.phase);
    try std.testing.expect(!self.rx_reserved);
    try std.testing.expectEqual(@as(u32, 1), self.overrun);
}

fn cross_scheduled_window_cutoff() void {
    microzig.Fixture.advance(owner.?.delivered.window_cutoff.?);
}

fn fault_scheduled_window_cutoff() void {
    cross_scheduled_window_cutoff();
    microzig.fx.shorts_stuck = true;
}

test "enhanced driver: window expiry during RX setup skips RXEN" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    microzig.fx.on_packetptr_install = cross_scheduled_window_cutoff;
    try iface.receive_at(20, iface.now_us(), 2_000);
    try std.testing.expect(microzig.fx.on_packetptr_install == null);
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.rxen_writes);
    try std.testing.expectEqual(Phase.off, self.phase);
}

test "enhanced driver: resolve reports a fault retiring a window after phase service" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive_at(20, iface.now_us(), 2_000);
    microzig.Fixture.dispatch_ready_rx();
    // Advance at the housekeeping sample, after the first window service.
    microzig.fx.on_capture = .{ .number = microzig.fx.capture_count + 5, .call = fault_scheduled_window_cutoff };
    try std.testing.expect(!self.resolve());
    try std.testing.expect(microzig.fx.on_capture == null);
    try std.testing.expect(iface.fault_pending().pending);
}

test "enhanced coex: a far receive window re-arms CC1 beyond half range" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    microzig.fx.timer_step = 0;
    const now = iface.now_us();
    const tick = microzig.fx.tick;
    const distance = (1 << 31) + 1_000;
    try iface.receive_at(20, now + distance, 2_000);
    try std.testing.expectEqual(tick +% ((1 << 31) - 1), timer.CC[deadline_cc].raw);
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(Phase.off, self.phase);
    try std.testing.expectEqual(tick +% distance, timer.CC[deadline_cc].raw);
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    timed_fixture_grant(&self);
    try std.testing.expectEqual(Phase.rx, self.phase);
    try std.testing.expectEqual(@as(u8, 20), self.listen_channel());
}

test "enhanced coex: a grant must cover the wait to launch as well as the timed attempt" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try timed_fixture_request(iface, iface.now_us() + 3_000, false);
    timed_fixture_grant(&self);
    microzig.fx.timer_step = 0;
    const commit = timer.CC[deadline_cc].raw;
    microzig.Fixture.advance(commit);
    _ = coex_test_margin(&self, self.coex_need(.tx) + timed_launch_lead_us - 1);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(.missed, (iface.poll() orelse return error.MissingEvent).tx_done.status);
    try std.testing.expect(!ack_launch.enabled());
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.txen_writes);
}

test "enhanced coex: timed TX seals the payload and authenticates CSL from the requested SFD" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    const extended = [8]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const keys = fixture_keys(1, 47);
    try iface.set_mac_keys(&keys);
    iface.set_extended_address(extended);
    try iface.set_csl(.{ .period = 20, .peer = .{ .short = 3, .extended = @splat(3) } });
    const sfd = iface.now_us() + 4_000;
    try iface.set_csl_sample_time(sfd + 2 * phy.symbol_us + 320);
    const plain = secured_frame(1, 1, false);
    var frame: [plain.len + 8]u8 = undefined;
    frame[0..15].* = plain[0..15].*;
    frame[1] |= 2;
    frame[15..23].* = .{ 4, 0x0d, 0, 0, 0, 0, 0x80, 0x3f };
    frame[23..].* = plain[15..].*;
    try iface.transmit(&.{
        .bytes = &frame,
        .channel = 18,
        .tx_at_us = sfd,
        .csma_ca = false,
        .max_frame_retries = 0,
        .security = .assign_counter,
    });
    timed_fixture_grant(&self);
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    try std.testing.expect(std.mem.allEqual(u8, self.packet[24..30], 0));
    const launch = timer.CC[ack_launch_cc].raw;
    microzig.Fixture.advance(launch +% 150);
    const starts = microzig.fx.start_writes;
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expectEqual(starts + 1, microzig.fx.start_writes);
    try std.testing.expect(self.tx_attempt.crypto_ok);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, self.packet[18..20], .little));
    try std.testing.expectEqual(@as(u16, 20), std.mem.readInt(u16, self.packet[20..22], .little));
    var expected = frame;
    std.mem.writeInt(u32, expected[10..14], 47, .little);
    expected[17..21].* = .{ 2, 0, 20, 0 };
    const key = self.delivered.mac_state.shared.keys.lookup(1).?;
    try mac.seal(key, .{ .extended = extended, .counter = 47, .level = 5 }, expected[0..23], frame[23..25], expected[23..25], expected[25..29], false);
    try std.testing.expectEqualSlices(u8, &expected, self.packet[1..30]);
    microzig.Fixture.advance(launch +% (phy.timed_txen_to_sfd_us - phy.tx_address_lead_us));
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.advance(launch +% 1_500);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expectEqual(sfd, (iface.poll() orelse return error.MissingEvent).tx_started.timestamp_us.?);
    const done = (iface.poll() orelse return error.MissingEvent).tx_done;
    try std.testing.expectEqual(.sent, done.status);
    try std.testing.expectEqualSlices(u8, expected[0..23], done.sent_header.?);
}

test "enhanced driver: a timed launch withholds a secured ACK that cannot fit" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |fits| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        try iface.set_mac_keys(&fixture_keys(1, 19));
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        const end_us = iface.now_us() + 100;
        try timed_fixture_request(iface, end_us + timed_launch_lead_us + if (fits) @as(u64, 2_800) else 1_300, false);
        test_frame(&self, &secured_frame(1, 7, true));
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        const end = self.public_tick +% @as(u32, @truncate(end_us -% self.public_time));
        microzig.Fixture.advance(end);
        // The actual short secured ACK would fit either reservation.
        try std.testing.expect(self.ack_fits_waiting_tx(end, 19));
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(timed_fixture_radio());
        const key = self.delivered.mac_state.shared.keys.lookup(1).?;
        if (fits) {
            try std.testing.expectEqual(Phase.auto_ack, self.phase);
            try std.testing.expectEqual(@as(u32, 20), key.next);
        } else {
            try std.testing.expectEqual(@as(u32, 19), key.next);
            try std.testing.expect(!ack_launch.enabled());
            try std.testing.expect(self.enhanced_timing().min_ack_arm_margin_us == null);
            try std.testing.expect(!(iface.poll() orelse return error.MissingEvent).rx.ack_sent);
        }
    }
}

test "enhanced coex: a timed launch suppresses an extension for an ACK that cannot fit" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |fits| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        try iface.set_mac_keys(&fixture_keys(1, 19));
        try iface.receive(25);
        timed_fixture_grant(&self);
        microzig.Fixture.dispatch_ready_rx();
        const end_us = iface.now_us() + 1_000;
        const end = self.public_tick +% @as(u32, @truncate(end_us -% self.public_time));
        try timed_fixture_request(iface, end_us + if (fits) @as(u64, 4_000) else 800, false);
        _ = coex_test_margin(&self, (end -% microzig.fx.tick) + coex.mask_max_us + 125);
        test_frame(&self, &secured_frame(1, 7, true));
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(end);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(timed_fixture_radio());
        const response = self.coexistence().response.callback_action;
        if (fits) {
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND, response);
        } else {
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_NONE, response);
            _ = coex_test_margin(&self, 20_000);
            try std.testing.expect(!(iface.poll() orelse return error.MissingEvent).rx.ack_sent);
        }
    }
}

test "enhanced coex: timed and untimed TX restore the idle policy suspended by sleep" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |timed| {
        if (coex_enabled and !timed) continue;
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        try iface.set_rx_on_when_idle(true);
        if (coex_enabled) timed_fixture_grant(&self);
        try std.testing.expectEqual(Phase.rx, self.phase);
        try iface.sleep();
        try std.testing.expectEqual(Phase.off, self.phase);
        if (coex_enabled) {
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
            _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
            coex_service();
        }
        try iface.transmit(&.{
            .bytes = &test_unicast,
            .channel = 18,
            .tx_at_us = if (timed) iface.now_us() + 4_000 else null,
            .csma_ca = false,
            .max_frame_retries = 0,
        });
        if (timed) {
            try std.testing.expectEqual(Phase.off, self.phase);
            timed_fixture_grant(&self);
            microzig.Fixture.advance(timer.CC[deadline_cc].raw);
            try std.testing.expect(service_test_timer());
            microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
        }
        if (coex_enabled) {
            try std.testing.expectEqual(Phase.tx, self.phase);
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
            try std.testing.expectEqual(.aborted, (iface.poll() orelse return error.MissingEvent).tx_done.status);
            try std.testing.expectEqual(.receive, iface.state());
            continue;
        }
        try fixture_launch_tx();
        try fixture_finish_tx();
        try std.testing.expectEqual(Phase.rx, self.phase);
        try std.testing.expectEqual(@as(u8, 25), self.listen_channel());
    }
}

test "enhanced coex: the idle policy can start and stop RX while timed TX waits" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try timed_fixture_request(iface, iface.now_us() + 10_000, false);
    try iface.set_rx_on_when_idle(true);
    if (coex_enabled) {
        coex_service();
        fake_start_slot();
        _ = coex_test_margin(&self, 20_000);
    }
    try std.testing.expectEqual(Phase.rx, self.phase);
    try std.testing.expect(self.waiting_tx() != null);
    try iface.set_rx_on_when_idle(false);
    _ = iface.now_us();
    try std.testing.expectEqual(Phase.off, self.phase);
    try std.testing.expect(self.waiting_tx() != null);
}

fn cross_revoked_timed_launch() void {
    microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
}

test "enhanced driver: sleep suspends idle RX even before registering a future window" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.set_rx_on_when_idle(true);
    try iface.sleep();
    try iface.receive_at(20, iface.now_us() + 1_000, 2_000);
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(Phase.rx, self.phase);
    try std.testing.expectEqual(@as(u8, 20), self.listen_channel());
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    try std.testing.expectEqual(Phase.off, self.phase);
    try iface.set_rx_on_when_idle(true);
    try std.testing.expectEqual(Phase.rx, self.phase);
    try std.testing.expectEqual(@as(u8, 25), self.listen_channel());
}

test "enhanced driver: graceful sleep keeps a received frame, its ACK, and a timed window" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |timed| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        if (timed) {
            try iface.receive_at(25, iface.now_us() + 1_000, 4_000);
            try Radio.sleep_after_receive(iface.ptr, true);
            try std.testing.expect(self.delivered.next_window != null);
            microzig.Fixture.advance(timer.CC[deadline_cc].raw);
            try std.testing.expect(service_test_timer());
        } else {
            try iface.receive(25);
            try std.testing.expect(self.receive_intent.request() != null);
        }
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, &test_ack_request);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try Radio.sleep_after_receive(iface.ptr, true);
        try std.testing.expect(self.receive_intent.request() == null);
        microzig.Fixture.advance(Radio.counter_now() +% 400);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(timed_fixture_radio());
        try std.testing.expectEqual(Phase.auto_ack, self.phase);
        try Radio.sleep_after_receive(iface.ptr, true);
        microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        try std.testing.expect(timed_fixture_radio());
        try std.testing.expect((iface.poll() orelse return error.MissingEvent).rx.ack_sent);
        if (timed) {
            try std.testing.expect(self.delivered.window != null);
            try std.testing.expectEqual(Phase.rx, self.phase);
            microzig.Fixture.advance(timer.CC[deadline_cc].raw);
            try std.testing.expect(service_test_timer());
        }
        try std.testing.expectEqual(Phase.off, self.phase);
    }
}

test "enhanced driver: a cancelled timed route cannot issue TXEN" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try timed_fixture_request(iface, iface.now_us() + 3_000, false);
    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
    try std.testing.expect(service_test_timer());
    try std.testing.expect(ack_launch.enabled());
    microzig.fx.after_shorts_write = cross_revoked_timed_launch;
    try iface.sleep();
    try std.testing.expect(microzig.fx.after_shorts_write == null);
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.txen_writes);
    try std.testing.expect(!ack_launch.enabled());
    try std.testing.expectEqual(.aborted, (iface.poll() orelse return error.MissingEvent).tx_done.status);
}

test "enhanced coex: timed TX start survives a stop or an IRQ with TXREADY and DISABLED latched" {
    if (!enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |stop| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        const sfd = iface.now_us() + 3_000;
        try timed_fixture_request(iface, sfd, false);
        timed_fixture_grant(&self);
        microzig.Fixture.advance(timer.CC[deadline_cc].raw);
        try std.testing.expect(service_test_timer());
        const launch = timer.CC[ack_launch_cc].raw;
        microzig.Fixture.advance(launch +% 41);
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
        microzig.Fixture.advance(launch +% (phy.timed_txen_to_sfd_us - phy.tx_address_lead_us));
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(launch +% 1_000);
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        if (stop) try iface.sleep() else try std.testing.expect(timed_fixture_radio());
        try std.testing.expectEqual(sfd, (iface.poll() orelse return error.MissingEvent).tx_started.timestamp_us.?);
        try std.testing.expectEqual(if (stop) Interface.TxStatus.aborted else .sent, (iface.poll() orelse return error.MissingEvent).tx_done.status);
        try std.testing.expectEqual(@as(usize, 1), microzig.fx.start_writes);
    }
}

/// The longest launch setup in an instruction-level model of a ReleaseSmall
/// image: a masked foreground call holds off CC1, and the longest frame ends
/// before the driver has closed its reception, so it is delivered as well.
const timed_setup_hold_us = 60;
const timed_setup_delivery_us = 345;

fn spend_timed_delivery() void {
    microzig.Fixture.advance(microzig.fx.tick +% timed_setup_delivery_us);
}

test "enhanced driver: a timed launch keeps its time while it delivers a frame that ends in its setup" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    const sfd = iface.now_us() + 3_000;
    try timed_fixture_request(iface, sfd, false);
    const launch = self.public_tick +% @as(u32, @truncate(sfd - phy.timed_txen_to_sfd_us -% self.public_time));

    test_frame(&self, &test_ack_request);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    try std.testing.expect(timed_fixture_radio());
    microzig.Fixture.advance(timer.CC[deadline_cc].raw +% timed_setup_hold_us);
    microzig.Fixture.raise(&radio.EVENTS_END);
    microzig.fx.on_disabled_read = spend_timed_delivery;
    try std.testing.expect(service_test_timer());
    try std.testing.expect(microzig.fx.on_disabled_read == null);

    try std.testing.expect(!(iface.poll() orelse return error.MissingEvent).rx.ack_sent);
    try std.testing.expectEqual(null, iface.poll());
    try std.testing.expectEqual(Phase.tx, self.phase);
    try std.testing.expect(ack_launch.enabled());
    try std.testing.expectEqual(launch, timer.CC[ack_launch_cc].raw);
}

test "enhanced driver: a timed miss keeps the accepted receive channel" {
    if (!enhanced) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive(25);
    timed_fixture_grant(&self);
    microzig.Fixture.dispatch_ready_rx();
    const request = self.arm_request orelse return error.MissingReceiveRequest;
    const rx_arms = microzig.fx.rx_enables;
    try Radio.transmit_with_poll_response(iface.ptr, &.{
        .bytes = &test_unicast,
        .channel = 18,
        .tx_at_us = iface.now_us(),
        .csma_ca = false,
        .max_frame_retries = 0,
        .receive_after = true,
    }, true);
    try std.testing.expectEqual(.missed, (iface.poll() orelse return error.MissingEvent).tx_done.status);
    try std.testing.expectEqual(@as(u8, 25), self.listen_channel());
    try std.testing.expectEqual(channel_frequency(25), radio.FREQUENCY.read().FREQUENCY);
    try std.testing.expectEqual(@as(?u64, request), self.arm_request);
    try std.testing.expectEqual(rx_arms, microzig.fx.rx_enables);
}

const PreAirTerminal = enum { missed, cca_fail, rejected_launch, grant_loss };

fn check_pre_air_receive(terminal: PreAirTerminal, rcp: bool, dormant: bool) !void {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive(25);
    try iface.set_rx_on_when_idle(true);
    if (dormant) {
        try iface.sleep();
        try std.testing.expectEqual(null, Radio.receive_intent_channel(iface.ptr));
        try std.testing.expect(self.rx_settings.current().config.rx_on_when_idle);
    }

    if (coex_enabled) {
        // A pending slot may have been sized for RX before the submission.
        // Supply a grant with room for either the old arm or the procedure.
        coex_service();
        if (!dormant and self.coexistence().session.get() == .requested) fake_start_slot();
        if (self.coexistence().armed) _ = coex_test_margin(&self, 20_000);
    }
    var keys = fixture_keys(1, 7);
    if (terminal == .rejected_launch) try iface.set_mac_keys(&keys);
    // Beacon Request MAC command used by OpenThread's active scan.
    const beacon_request = [_]u8{ 0x03, 0x08, 1, 0xff, 0xff, 0xff, 0xff, 0x07 };
    const bytes: []const u8 = if (terminal == .rejected_launch) &secured_frame(1, 1, false) else &beacon_request;
    const request: Interface.TxRequest = .{
        .bytes = bytes,
        .channel = 18,
        .tx_at_us = if (terminal == .missed) iface.now_us() else null,
        .csma_ca = terminal == .cca_fail,
        .max_csma_backoffs = 0,
        .max_frame_retries = 0,
        .receive_after = true,
        .security = if (terminal == .rejected_launch) .assign_counter else .none,
    };
    if (rcp) try Radio.transmit_with_poll_response(iface.ptr, &request, true) else try iface.transmit(&request);
    if (coex_enabled and !self.coexistence().armed and terminal != .missed) {
        coex_service();
        try std.testing.expectEqual(.requested, self.coexistence().session.get());
        fake_start_slot();
        if (self.coexistence().waiting_for_procedure) {
            // Retire the slot requested before Sleep, whose budget was for RX.
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
            _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
            timed_fixture_grant(&self);
        }
    }
    _ = timed_fixture_radio();
    const expected: Interface.TxStatus = switch (terminal) {
        .missed => .missed,
        .cca_fail => blk: {
            // Coexistence may have already charged the exhausted CCA at grant denial.
            if (self.operation == .tx) {
                try std.testing.expectEqual(Phase.tx_cca, self.phase);
                microzig.Fixture.dispatch_ready_rx();
                _ = timed_fixture_radio();
                microzig.Fixture.advance((self.measurement_origin orelse return error.MissingCcaStart) +% ed_sample_us);
                microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
                try std.testing.expect(timed_fixture_radio());
            }
            break :blk .channel_access_failure;
        },
        .rejected_launch => blk: {
            try std.testing.expectEqual(Phase.tx, self.phase);
            keys.current[0] ^= 0xff;
            try iface.set_mac_keys(&keys);
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            try std.testing.expect(timed_fixture_radio());
            break :blk .failed;
        },
        .grant_loss => if (coex_enabled) blk: {
            try std.testing.expectEqual(Phase.tx, self.phase);
            try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
            _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
            timed_fixture_grant(&self);
            break :blk .aborted;
        } else unreachable,
    };
    const event = iface.poll() orelse return error.MissingEvent;
    try std.testing.expect(event == .tx_done);
    try std.testing.expectEqual(expected, event.tx_done.status);
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.tx_starts);
    try std.testing.expectEqual(@as(usize, 0), microzig.fx.start_writes);
    _ = timed_fixture_radio();
    const channel: u8 = if (rcp and !dormant) 25 else 18;
    try std.testing.expectEqual(@as(?u8, channel), Radio.receive_intent_channel(iface.ptr));
    if (!coex_enabled or self.coexistence().armed)
        try std.testing.expectEqual(channel_frequency(channel), radio.FREQUENCY.read().FREQUENCY);
}

test "enhanced coex: node active scan listens on the beacon request channel after busy CCA" {
    if (!enhanced) return error.SkipZigTest;
    try check_pre_air_receive(.cca_fail, false, false);
}

test "enhanced coex: a dormant RCP receive falls back to the TX channel" {
    if (!enhanced) return error.SkipZigTest;
    var failures: usize = 0;
    for (std.enums.values(PreAirTerminal)) |terminal| {
        if (terminal == .grant_loss and !coex_enabled) continue;
        check_pre_air_receive(terminal, true, true) catch |err| {
            std.debug.print("Dormant receive after {t}: {t}\n", .{ terminal, err });
            failures += 1;
        };
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "enhanced coex: an RCP launch rejected before START preserves live receive" {
    if (!enhanced) return error.SkipZigTest;
    try check_pre_air_receive(.rejected_launch, true, false);
}

test "enhanced driver: removing and reinstalling identical key bytes invalidates old seals" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    var keys = fixture_keys(1, 5);
    try iface.set_mac_keys(&keys);
    var frame = secured_frame(1, 1, false);
    try fixture_spend_tx(&self, iface, &frame, .assign_counter, 5);
    var removed = keys;
    removed.index = 0;
    try iface.set_mac_keys(&removed);
    keys.frame_counter = 19;
    try iface.set_mac_keys(&keys);
    try fixture_spend_tx(&self, iface, &frame, .keep_counter, 19);
}

test "enhanced driver: changing CSL or a later header IE takes a fresh TX counter" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]usize{ 17, 23 }) |changed| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try init_test_radio(&self);
        try iface.set_mac_keys(&fixture_keys(1, 5));
        try iface.set_csl(.{ .period = 20, .peer = .{ .short = 3, .extended = @splat(3) } });
        const plain = secured_frame(1, 1, false);
        var frame: [plain.len + 11]u8 = undefined;
        frame[0..15].* = plain[0..15].*;
        frame[1] |= 2;
        frame[15..26].* = .{ 4, 0x0d, 0, 0, 0, 0, 0x81, 0x0d, 0xa5, 0x80, 0x3f };
        frame[26..].* = plain[15..].*;
        try fixture_spend_tx(&self, iface, &frame, .keep_counter, 5);
        // The initial miss must populate the CSL IE in the reported header.
        try std.testing.expectEqual(@as(u16, 20), std.mem.readInt(u16, frame[19..21], .little));
        frame[changed] ^= 1;
        try fixture_spend_tx(&self, iface, &frame, .keep_counter, 6);
    }
}

test "enhanced driver: a resend still matches the seal at the oldest ring entry" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var self: Radio = undefined;
    defer owner = null;
    const iface = try init_test_radio(&self);
    try iface.set_mac_keys(&fixture_keys(1, 5));
    var frame = secured_frame(1, 1, false);
    try fixture_spend_tx(&self, iface, &frame, .assign_counter, 5);
    const sealed = self.packet[1..22].*;
    for (6..13) |counter| {
        var other = secured_frame(1, @intCast(counter), false);
        try fixture_spend_tx(&self, iface, &other, .assign_counter, @intCast(counter));
    }
    try iface.transmit(&.{
        .bytes = &frame,
        .channel = 18,
        .csma_ca = false,
        .max_frame_retries = 0,
        .security = .keep_counter,
    });
    try fixture_launch_tx();
    try std.testing.expectEqualSlices(u8, &sealed, self.packet[1..22]);
    try fixture_finish_tx();
    _ = (iface.poll() orelse return error.MissingEvent).tx_started;
    const done = (iface.poll() orelse return error.MissingEvent).tx_done;
    try std.testing.expectEqual(.sent, done.status);
    try std.testing.expect(done.sent_header == null);
    try std.testing.expectEqual(@as(u32, 13), self.delivered.mac_state.shared.keys.lookup(1).?.next);
}

fn expect_owned_retune(during_ack: bool) !void {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    try iface.receive(25);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &test_ack_request);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    if (!during_ack) try Radio.receive_after_exchange(iface.ptr, 26);
    microzig.Fixture.advance(Radio.counter_now() +% 400);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expectEqual(Phase.auto_ack, self.phase);
    if (during_ack) try Radio.receive_after_exchange(iface.ptr, 26);
    try std.testing.expectEqual(Phase.auto_ack, self.phase);
    microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(timed_fixture_radio());
    const received = iface.poll() orelse return error.MissingEvent;
    try std.testing.expect(received.rx.ack_sent);
    try std.testing.expectEqual(@as(u8, 25), received.rx.channel);
    try std.testing.expectEqual(@as(u8, 26), self.listen_channel());
}

test "enhanced driver: retune preserves an owned frame" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    try expect_owned_retune(false);
}

test "enhanced driver: retune preserves an automatic ACK" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    try expect_owned_retune(true);
}

test "enhanced driver: explicit sleep closes the poll window and keeps an owned response" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |owned| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        self.poll_response = .{ .channel = 25, .end_deadline = Radio.counter_now() +% 10_000 };
        self.begin_disabled(.rx);
        microzig.Fixture.dispatch_ready_rx();
        if (owned) {
            test_frame(&self, &test_ack_request);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        }
        try Radio.sleep_after_receive(iface.ptr, true);
        try std.testing.expectEqual(null, self.poll_response);
        if (owned) {
            microzig.Fixture.advance(Radio.counter_now() +% 400);
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(timed_fixture_radio());
            try std.testing.expectEqual(Phase.auto_ack, self.phase);
            microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
            microzig.Fixture.raise(&radio.EVENTS_TXREADY);
            microzig.Fixture.raise(&radio.EVENTS_PHYEND);
            try std.testing.expect(timed_fixture_radio());
            try std.testing.expect((iface.poll() orelse return error.MissingEvent).rx.ack_sent);
        }
        try std.testing.expectEqual(Phase.off, self.phase);
    }
}

test "driver: same-channel Receive does not renew an owned one-shot" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |rcp| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        try iface.receive(25);
        const request = self.receive_intent.request() orelse return error.MissingReceive;
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, &test_ack_request);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        if (rcp) try Radio.receive_after_exchange(iface.ptr, 25) else try iface.receive(25);
        try std.testing.expectEqual(@as(?u64, request), self.receive_intent.request());
        microzig.Fixture.advance(Radio.counter_now() +% 400);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(timed_fixture_radio());
        try std.testing.expectEqual(Phase.auto_ack, self.phase);
        microzig.Fixture.advance(timer.CC[ack_launch_cc].raw);
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        try std.testing.expect(timed_fixture_radio());
        try std.testing.expect((iface.poll() orelse return error.MissingEvent).rx.ack_sent);
        try std.testing.expectEqual(Phase.off, self.phase);
    }
}

test "enhanced driver: fault snapshot retains only an unconsumed ordinary receive" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |received| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        try iface.receive(25);
        microzig.Fixture.dispatch_ready_rx();
        if (received) {
            test_frame(&self, &test_unicast);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            microzig.Fixture.advance(Radio.counter_now() +% 400);
            microzig.Fixture.raise(&radio.EVENTS_END);
            try std.testing.expect(timed_fixture_radio());
            try std.testing.expectEqual(Phase.off, self.phase);
        }
        self.enter_fault(.unexpected_disabled);
        try std.testing.expectEqual(@as(?u8, if (received) null else 25), if (Radio.take_fault_receive(iface.ptr)) |saved| saved.channel else null);
        try std.testing.expectEqual(null, Radio.take_fault_receive(iface.ptr));
    }
}

const IntentFixture = enum { sleep_owned, poll_window, fault_teardown, idle_policy_off, idle_policy_on, retune_pending };
const IntentCall = enum { same_channel, other_channel, sleep };
const OwnedFrameOutcome = enum { bad_crc, filtered };

fn check_receive_intent(start: IntentFixture, last: IntentCall, outcome: OwnedFrameOutcome) !void {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    const owned = switch (start) {
        .sleep_owned, .idle_policy_off, .idle_policy_on, .retune_pending => true,
        .poll_window, .fault_teardown => false,
    };
    if (owned) {
        try iface.receive(25);
        if (start == .idle_policy_off) try iface.set_rx_on_when_idle(true);
        microzig.Fixture.dispatch_ready_rx();
        var bytes = test_unicast;
        if (outcome == .filtered) bytes[5] = 4;
        test_frame(&self, &bytes);
        if (outcome == .bad_crc) radio.CRCSTATUS.write(.{ .CRCSTATUS = .CRCError });
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    }
    switch (start) {
        .sleep_owned => try Radio.sleep_after_receive(iface.ptr, true),
        .poll_window, .fault_teardown => {
            self.poll_response = .{ .channel = 25, .end_deadline = Radio.counter_now() +% 3000 };
            self.begin_disabled(.rx);
            microzig.Fixture.dispatch_ready_rx();
            if (start == .fault_teardown) {
                try Radio.receive_after_exchange(iface.ptr, 25);
                self.enter_fault(.unexpected_disabled);
                try iface.enable();
                try std.testing.expectEqual(@as(?u8, 25), try Radio.recover_fault_receive(iface.ptr, true));
            }
        },
        .idle_policy_off => try iface.set_rx_on_when_idle(false),
        .idle_policy_on => try iface.set_rx_on_when_idle(true),
        .retune_pending => try Radio.receive_after_exchange(iface.ptr, 26),
    }
    const target: u8 = if (last == .other_channel) 24 else 25;
    if (last == .sleep) {
        try Radio.sleep_after_receive(iface.ptr, true);
    } else if ((start == .idle_policy_off or start == .idle_policy_on) and last == .same_channel) {
        try iface.receive(target);
    } else {
        try Radio.receive_after_exchange(iface.ptr, target);
    }

    if (owned) {
        microzig.Fixture.advance(Radio.counter_now() +% 400);
        microzig.Fixture.raise(&radio.EVENTS_END);
    } else if (self.poll_response) |window| {
        microzig.Fixture.advance(window.end_deadline);
        _ = service_test_timer();
    }
    _ = timed_fixture_radio();
    _ = timed_fixture_radio();
    if (last == .sleep) {
        try std.testing.expectEqual(Interface.State.sleep, iface.state());
        return;
    }
    try std.testing.expectEqual(Interface.State.receive, iface.state());
    try std.testing.expectEqual(target, self.listen_channel());

    // Rejected frames leave the request available for one valid frame.
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&self, &test_unicast);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    microzig.Fixture.advance(Radio.counter_now() +% 400);
    microzig.Fixture.raise(&radio.EVENTS_END);
    _ = timed_fixture_radio();
    _ = timed_fixture_radio();
    var delivered_channel: ?u8 = null;
    while (iface.poll()) |event| {
        if (event == .rx) delivered_channel = event.rx.channel;
    }
    try std.testing.expectEqual(@as(?u8, target), delivered_channel);
    try std.testing.expectEqual(if (start == .idle_policy_on) Interface.State.receive else .sleep, iface.state());
}

test "enhanced driver: last receive or sleep determines intent across radio transitions" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var failed = false;
    for (std.enums.values(IntentFixture)) |start| {
        for (std.enums.values(IntentCall)) |last| {
            for (std.enums.values(OwnedFrameOutcome)) |outcome| {
                if (outcome == .filtered and (start == .poll_window or start == .fault_teardown)) continue;
                check_receive_intent(start, last, outcome) catch |err| {
                    std.debug.print("receive intent {s}/{s}/{s}: {s}\n", .{
                        @tagName(start), @tagName(last), @tagName(outcome), @errorName(err),
                    });
                    failed = true;
                };
            }
        }
    }
    try std.testing.expect(!failed);
}

test "enhanced driver: a valid frame consumes the one-shot restored after sleep" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    for ([_]bool{ false, true }) |rcp| {
        var self: Radio = undefined;
        defer owner = null;
        const iface = try timed_fixture_begin(&self);
        try iface.receive(25);
        const request = self.receive_intent.request() orelse return error.MissingReceive;
        microzig.Fixture.dispatch_ready_rx();
        test_frame(&self, &test_unicast);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        try Radio.sleep_after_receive(iface.ptr, true);
        if (rcp) try Radio.receive_after_exchange(iface.ptr, 25) else try iface.receive(25);
        try std.testing.expectEqual(@as(?u64, request), self.receive_intent.request());
        microzig.Fixture.advance(Radio.counter_now() +% 400);
        microzig.Fixture.raise(&radio.EVENTS_END);
        try std.testing.expect(timed_fixture_radio());
        const frame = iface.poll() orelse return error.MissingEvent;
        try std.testing.expectEqualSlices(u8, &test_unicast, frame.rx.bytes);
        try std.testing.expectEqual(Interface.State.sleep, iface.state());
        try std.testing.expectEqual(null, self.receive_intent.request());
    }
}

const PollRetiringOperation = enum { untimed_tx, timed_tx, energy_scan, cca };

fn check_poll_receive_after_operation(operation: PollRetiringOperation, idle: bool) !void {
    var self: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&self);
    self.receive_intent.channel = 25;
    self.poll_response = .{ .channel = 24, .end_deadline = Radio.counter_now() +% 20_000 };
    self.begin_disabled(.rx);
    microzig.Fixture.dispatch_ready_rx();
    if (idle) try iface.set_rx_on_when_idle(true);
    try iface.receive(24);

    switch (operation) {
        .untimed_tx, .timed_tx => {
            try iface.transmit(&.{
                .bytes = &test_unicast,
                .channel = 18,
                .csma_ca = false,
                .receive_after = idle,
                .max_frame_retries = 0,
                .tx_at_us = if (operation == .timed_tx) iface.now_us() + 3000 else null,
            });
            if (operation == .timed_tx) {
                microzig.Fixture.advance(timer.CC[deadline_cc].raw);
                try std.testing.expect(service_test_timer());
                const launch = timer.CC[ack_launch_cc].raw;
                microzig.Fixture.advance(launch +% 41);
                microzig.Fixture.raise(&radio.EVENTS_TXREADY);
                try std.testing.expect(timed_fixture_radio());
                const sfd = launch +% phy.timed_txen_to_sfd_us;
                microzig.Fixture.advance(sfd -% phy.tx_address_lead_us);
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                microzig.Fixture.advance(sfd +% phy.sfd_to_frame_end_us(test_unicast.len + Interface.fcs_len));
                microzig.Fixture.raise(&radio.EVENTS_PHYEND);
                try std.testing.expect(timed_fixture_radio());
                try std.testing.expect(iface.poll().? == .tx_started);
                try std.testing.expectEqual(.sent, iface.poll().?.tx_done.status);
            } else try complete_test_operation(iface, .tx);
        },
        .energy_scan => {
            try iface.energy_scan(18, 128);
            try complete_test_operation(iface, .ed);
        },
        .cca => {
            try iface.cca();
            try complete_test_operation(iface, .cca);
        },
    }
    _ = timed_fixture_radio();
    try std.testing.expectEqual(Interface.State.receive, iface.state());
    try std.testing.expectEqual(@as(u8, 24), self.listen_channel());
    try std.testing.expect(self.receive_intent.request() != null);
}

test "enhanced driver: operations preserve a Receive accepted behind a poll" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    var failed = false;
    for (std.enums.values(PollRetiringOperation)) |operation| {
        for ([_]bool{ false, true }) |idle| {
            check_poll_receive_after_operation(operation, idle) catch |err| {
                std.debug.print("poll Receive after {s}, idle RX {}: {s}\n", .{
                    @tagName(operation), idle, @errorName(err),
                });
                failed = true;
            };
        }
    }
    try std.testing.expect(!failed);
}

const receive_contract = @import("receive_contract");

const ReceiveContractFixture = struct {
    controller: Radio,
    iface: Interface,
    idle_enabled: bool = false,
    staged: ?Interface.TxRequest = null,
    staged_sleep: bool = false,
    const a = 25;
    const b = 18;
    const c = 24;

    pub fn init(self: *ReceiveContractFixture) !void {
        self.idle_enabled = false;
        self.staged = null;
        self.staged_sleep = false;
        self.iface = try timed_fixture_begin(&self.controller);
    }

    pub fn deinit(_: *ReceiveContractFixture) void {
        owner = null;
    }

    pub fn step(self: *ReceiveContractFixture, action: receive_contract.Step) !receive_contract.Observation {
        const controller = &self.controller;
        const iface = self.iface;
        var event: receive_contract.Event = .none;
        switch (action) {
            .receive_a, .receive_b, .receive_c => {
                try Radio.receive_after_exchange(iface.ptr, switch (action) {
                    .receive_a => a,
                    .receive_b => b,
                    .receive_c => c,
                    else => unreachable,
                });
                try iface.set_rx_on_when_idle(self.idle_enabled);
                event = .ok;
            },
            .policy_on, .policy_off => {
                if (self.idle_enabled != (action == .policy_on)) {
                    self.idle_enabled = action == .policy_on;
                    try iface.set_rx_on_when_idle(self.idle_enabled);
                }
                event = .ok;
            },
            .sleep => {
                self.staged_sleep = self.staged != null;
                try Radio.sleep_after_receive(iface.ptr, true);
                event = .ok;
            },
            .enable => {
                try iface.enable();
                // SubMac::Enable follows enable with a platform Sleep.
                try Radio.sleep_after_receive(iface.ptr, true);
                event = .ok;
            },
            .disable => {
                const starts = microzig.fx.tx_starts;
                try iface.disable();
                self.staged = null;
                self.staged_sleep = false;
                _ = timed_fixture_radio();
                try std.testing.expectEqual(starts, microzig.fx.tx_starts);
                event = .ok;
            },
            .receive_at => {
                try iface.receive_at(a, iface.now_us() + 20_000, 15_000);
                event = .ok;
            },
            .window_start, .window_end => {
                microzig.Fixture.advance(timer.CC[deadline_cc].raw);
                _ = service_test_timer();
            },
            .scan => {
                try iface.energy_scan(b, 128);
                try complete_test_operation(iface, .ed);
                event = .scan_done;
            },
            .open_poll => {
                controller.poll_response = .{ .channel = a, .end_deadline = Radio.counter_now() +% 20_000 };
                if (controller.phase == .off) controller.begin_disabled(.rx) else controller.transition(.rx);
            },
            .retire_poll => {
                microzig.Fixture.advance(controller.poll_response.?.end_deadline);
                _ = service_test_timer();
            },
            .frame, .bad_crc, .filtered => {
                if (iface.state() != .receive) return error.NotListening;
                microzig.Fixture.dispatch_ready_rx();
                var bytes = test_unicast;
                if (action == .filtered) bytes[5] = 4;
                test_frame(controller, &bytes);
                if (action == .bad_crc) radio.CRCSTATUS.write(.{ .CRCSTATUS = .CRCError });
                microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
                microzig.Fixture.advance(Radio.counter_now() +% 400);
                microzig.Fixture.raise(&radio.EVENTS_END);
                _ = timed_fixture_radio();
            },
            .fault => try self.fault(false, false),
            .sleep_poll_tx => try check_sleep_during_poll(iface, controller),
            .fault_retune_enable => {
                // This fixture tests the HAL after the caller has chosen the
                // newer intent. See "USB fault recovery keeps a streaming
                // retune followed by an idle RX enable" in rcp_tests.zig for
                // two actual Spinel writes before the adapter drains a fault.
                try self.fault(false, true);
                try Radio.receive_after_exchange(iface.ptr, b);
                self.idle_enabled = true;
                try iface.set_rx_on_when_idle(true);
                event = .ok;
            },
            .stage_tx => try self.stage(&test_unicast),
            .reject_tx => {
                var request = self.staged orelse return error.MissingStagedTx;
                self.staged = null;
                self.staged_sleep = false;
                request.channel = 5;
                try std.testing.expectError(error.InvalidArgument, iface.transmit(&request));
                event = .rejected;
            },
            .retry_no_ack, .retry_ack_fault => {
                try self.transmit(action);
                // The portable HAL reports one attempt. This Receive and the
                // next submission are the OpenThread calls after a NO_ACK.
                while (iface.poll()) |result| {
                    if (result == .tx_done) event = tx_event(result.tx_done.status);
                }
                try std.testing.expectEqual(receive_contract.Event.no_ack, event);
                event = .none;
                try Radio.receive_after_exchange(iface.ptr, b);
                try iface.set_rx_on_when_idle(true);
                try self.stage(&test_ack_request);
            },
            .admit_tx, .resume_retry, .tx_sent, .tx_acked, .tx_no_ack, .tx_cca_fail, .tx_miss, .tx_fault, .tx_ack_fault, .tx_alt_sent, .tx_alt_miss, .tx_alt_fault => try self.transmit(action),
        }
        _ = timed_fixture_radio();
        _ = timed_fixture_radio();
        if (self.staged == null) while (iface.poll()) |result| switch (result) {
            .rx => event = .frame,
            .tx_done => |done| event = tx_event(done.status),
            else => {},
        };
        if (self.idle_enabled and (action == .tx_alt_sent or action == .tx_alt_miss or action == .tx_alt_fault)) {
            // SubMac issues this explicit Receive after the final TxDone.
            try Radio.receive_after_exchange(iface.ptr, c);
            try iface.set_rx_on_when_idle(true);
            _ = timed_fixture_radio();
        }
        return .{
            .event = event,
            .listening = if (iface.state() == .receive) switch (radio.FREQUENCY.read().FREQUENCY) {
                channel_frequency(a) => .a,
                channel_frequency(b) => .b,
                channel_frequency(c) => .c,
                else => return error.UnexpectedChannel,
            } else null,
        };
    }

    fn tx_event(status: Interface.TxStatus) receive_contract.Event {
        return switch (status) {
            .sent => .sent,
            .acked => .acked,
            .no_ack => .no_ack,
            .channel_access_failure => .cca_fail,
            .missed => .missed,
            .failed, .aborted => .aborted,
        };
    }

    fn stage(self: *ReceiveContractFixture, bytes: []const u8) !void {
        // Use real queue backpressure to refuse admission. The caller retains
        // the request while its transmit completion slots are unavailable.
        const request: Interface.TxRequest = .{
            .bytes = bytes,
            .channel = b,
            .csma_ca = false,
            .max_frame_retries = 0,
        };
        for (0..event_capacity - 1) |_| self.controller.enqueue(.{ .rx_error = .aborted });
        const starts = microzig.fx.tx_starts;
        try std.testing.expectError(error.Busy, self.iface.transmit(&request));
        try std.testing.expectEqual(starts, microzig.fx.tx_starts);
        self.staged = request;
    }

    fn fault(self: *ReceiveContractFixture, during_tx: bool, newer_receive: bool) !void {
        self.controller.enter_fault(.unexpected_disabled);
        try self.iface.enable();
        if (try Radio.recover_fault_receive(self.iface.ptr, !newer_receive) != null) {
            try self.iface.set_rx_on_when_idle(self.idle_enabled);
        } else if (self.idle_enabled and during_tx and !newer_receive) {
            try Radio.receive_after_exchange(self.iface.ptr, b);
            try self.iface.set_rx_on_when_idle(true);
        }
    }

    fn transmit(self: *ReceiveContractFixture, action: receive_contract.Step) !void {
        const iface = self.iface;
        const controller = &self.controller;
        const ack_requested = switch (action) {
            .tx_acked, .tx_no_ack, .tx_ack_fault, .tx_alt_fault, .retry_no_ack, .retry_ack_fault, .resume_retry => true,
            else => false,
        };
        const starts = microzig.fx.tx_starts;
        var request: Interface.TxRequest = .{
            .bytes = if (ack_requested) &test_ack_request else &test_unicast,
            .channel = b,
            .csma_ca = action == .tx_cca_fail,
            .max_csma_backoffs = 0,
            .max_frame_retries = 0,
            .tx_at_us = if (action == .tx_miss or action == .tx_alt_miss) iface.now_us() else null,
        };
        if (action == .admit_tx or action == .resume_retry) {
            request = self.staged orelse return error.MissingStagedTx;
            self.staged = null;
            while (iface.poll()) |result| try std.testing.expect(result == .rx_error);
        }
        request.receive_after = self.idle_enabled and !self.staged_sleep;
        self.staged_sleep = false;
        try Radio.transmit_with_poll_response(iface.ptr, &request, true);
        switch (action) {
            .tx_fault => return self.fault(true, false),
            .tx_miss, .tx_alt_miss => return,
            .tx_cca_fail => {
                if (controller.backoff_tick) |tick| {
                    microzig.Fixture.advance(tick);
                    _ = service_test_timer();
                }
                microzig.Fixture.dispatch_ready_rx();
                microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
                _ = timed_fixture_radio();
                return;
            },
            else => {},
        }
        microzig.Fixture.raise(&radio.EVENTS_TXREADY);
        if (!timed_fixture_radio()) return error.TxDidNotStart;
        try std.testing.expectEqual(starts + 1, microzig.fx.tx_starts);
        microzig.Fixture.advance(Radio.counter_now() +% 1000);
        microzig.Fixture.raise(&radio.EVENTS_PHYEND);
        if (!timed_fixture_radio()) return error.TxDidNotEnd;
        if (action == .tx_acked) {
            microzig.Fixture.dispatch_ready_rx();
            test_frame(controller, &.{ 2, 0, test_ack_request[2] });
            microzig.Fixture.advance(Radio.counter_now() +% 100);
            microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
            _ = timed_fixture_radio();
            microzig.Fixture.advance(Radio.counter_now() +% 100);
            microzig.Fixture.raise(&radio.EVENTS_END);
            _ = timed_fixture_radio();
        } else if (ack_requested) {
            try std.testing.expectEqual(Phase.ack_rx, controller.phase);
            switch (action) {
                .tx_ack_fault, .tx_alt_fault, .retry_ack_fault => try self.fault(true, action != .tx_ack_fault and self.idle_enabled),
                else => {
                    microzig.Fixture.advance(timer.CC[deadline_cc].raw);
                    _ = service_test_timer();
                },
            }
        }
    }
};

test "enhanced driver: Nordic fixture follows bounded receive contract traces" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    try receive_contract.check(ReceiveContractFixture);
}

test "enhanced driver: native Receive replaces a poll renewal with the latest channel" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    try check_native_poll_receive();
}

test "enhanced coex: native Receive replaces a poll renewal while waiting for a slot" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    try check_native_poll_receive();
}

fn check_native_poll_receive() !void {
    var fixture: ReceiveContractFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const iface = fixture.iface;
    const controller = &fixture.controller;
    try iface.receive(ReceiveContractFixture.b);
    if (coex_enabled) {
        // The poll outlives a slot and resumes when the next slot is granted.
        try std.testing.expect(!controller.coexistence().armed);
        controller.poll_response = .{ .channel = ReceiveContractFixture.a, .end_deadline = Radio.counter_now() +% 20_000 };
    } else _ = try fixture.step(.open_poll);
    try iface.receive(ReceiveContractFixture.a);
    try std.testing.expectEqual(@as(?u8, ReceiveContractFixture.a), controller.receive_intent.after_poll);
    try iface.receive(ReceiveContractFixture.b);
    try std.testing.expectEqual(null, controller.poll_response);
    try std.testing.expectEqual(null, controller.receive_intent.after_poll);
    try std.testing.expectEqual(@as(u8, ReceiveContractFixture.b), controller.receive_intent.channel);
    if (!coex_enabled) {
        _ = timed_fixture_radio();
        try std.testing.expectEqual(channel_frequency(ReceiveContractFixture.b), radio.FREQUENCY.read().FREQUENCY);
        try fixture.fault(false, false);
        try std.testing.expectEqual(channel_frequency(ReceiveContractFixture.b), radio.FREQUENCY.read().FREQUENCY);
    }
}

fn check_sleep_during_poll(iface: Interface, controller: *Radio) !void {
    try iface.transmit(&.{ .bytes = &test_data_request, .channel = 25, .csma_ca = false, .max_frame_retries = 0 });
    if (coex_enabled and !controller.coexistence().armed) fake_start_slot();
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expectEqual(Phase.tx, controller.phase);
    try Radio.sleep_after_receive(iface.ptr, true);
    microzig.Fixture.advance(Radio.counter_now() +% 600);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(timed_fixture_radio());
    try std.testing.expectEqual(Phase.ack_rx, controller.phase);
    microzig.Fixture.dispatch_ready_rx();
    test_frame(controller, &.{ 0x12, 0, 1 });
    microzig.Fixture.advance(Radio.counter_now() +% 100);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    _ = timed_fixture_radio();
    microzig.Fixture.advance(Radio.counter_now() +% 120);
    const rx_arms = microzig.fx.rx_enables;
    const tx_starts = microzig.fx.tx_starts;
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(timed_fixture_radio());
    _ = timed_fixture_radio();
    if (controller.phase == .rx) {
        // Offer a response before any foreground completion handling.
        microzig.Fixture.dispatch_ready_rx();
        test_frame(controller, &test_ack_request);
        microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
        microzig.Fixture.advance(Radio.counter_now() +% 400);
        microzig.Fixture.raise(&radio.EVENTS_END);
        _ = timed_fixture_radio();
    }
    try std.testing.expectEqual(rx_arms, microzig.fx.rx_enables);
    try std.testing.expectEqual(tx_starts, microzig.fx.tx_starts);
    try std.testing.expectEqual(null, controller.poll_response);
}

fn check_sleep_during_poll_terminal() !void {
    var controller: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&controller);
    try check_sleep_during_poll(iface, &controller);
    try std.testing.expect(iface.poll().? == .tx_started);
    try std.testing.expectEqual(Interface.TxStatus.acked, iface.poll().?.tx_done.status);
    try std.testing.expectEqual(null, iface.poll());
}

test "enhanced driver: sleep during poll prevents response RX after sender ACK" {
    if (!enhanced or coex_enabled) return error.SkipZigTest;
    try check_sleep_during_poll_terminal();
}

test "enhanced coex: sleep during poll prevents response RX after sender ACK" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    try check_sleep_during_poll_terminal();
}

test "enhanced coex: a retired poll between grants releases the RX continuation" {
    if (!enhanced or !coex_enabled) return error.SkipZigTest;
    var failures: usize = 0;
    for ([_]enum { sleep, policy }{ .sleep, .policy }) |action| {
        check_retired_poll_between_grants(action == .sleep) catch |err| {
            std.debug.print("retiring poll after {s}: {s}\n", .{ @tagName(action), @errorName(err) });
            failures += 1;
        };
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

fn check_retired_poll_between_grants(sleep: bool) !void {
    var controller: Radio = undefined;
    defer owner = null;
    const iface = try timed_fixture_begin(&controller);
    try iface.transmit(&.{ .bytes = &test_data_request, .channel = 25, .csma_ca = false, .max_frame_retries = 0 });
    fake_start_slot();
    microzig.Fixture.raise(&radio.EVENTS_TXREADY);
    try std.testing.expect(timed_fixture_radio());
    microzig.Fixture.advance(Radio.counter_now() +% 600);
    microzig.Fixture.raise(&radio.EVENTS_PHYEND);
    try std.testing.expect(timed_fixture_radio());
    microzig.Fixture.dispatch_ready_rx();
    test_frame(&controller, &.{ 0x12, 0, 1 });
    microzig.Fixture.advance(Radio.counter_now() +% 100);
    microzig.Fixture.raise(&radio.EVENTS_ADDRESS);
    _ = timed_fixture_radio();
    microzig.Fixture.advance(Radio.counter_now() +% 120);
    microzig.Fixture.raise(&radio.EVENTS_END);
    try std.testing.expect(timed_fixture_radio());
    _ = timed_fixture_radio();
    const response = controller.poll_response orelse return error.MissingPollWindow;
    try std.testing.expectEqual(sdc.MPSL_TIMESLOT_SIGNAL_ACTION_END, fake_end_slot());
    try std.testing.expect(!controller.coexistence().armed);
    try std.testing.expectEqual(Interface.State.receive, iface.state());
    if (sleep) {
        try Radio.sleep_after_receive(iface.ptr, true);
        try std.testing.expect(!controller.coexistence().wanted);
    } else {
        try iface.set_rx_on_when_idle(true);
        try iface.set_rx_on_when_idle(false);
        try std.testing.expectEqual(Interface.State.receive, iface.state());
        microzig.Fixture.advance(response.end_deadline);
    }
    try std.testing.expectEqual(Interface.State.sleep, iface.state());
    try std.testing.expectEqual(null, controller.poll_response);
    try std.testing.expectEqual(Phase.off, controller.coexistence().continuation);
    try std.testing.expect(!controller.coexistence().wanted);
    const requests = sdc.fake.request_calls;
    _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
    coex_service();
    try std.testing.expectEqual(requests, sdc.fake.request_calls);
}

pub const available = @import("builtin").is_test;

pub const SpinelFixture = struct {
    radio: Radio,
    var fault_on_admit: bool = false;
    var probes_until_fault: u8 = 0;
    pub const coexistence = coex_enabled;

    pub fn init(self: *SpinelFixture) !void {
        microzig.Fixture.reset();
        if (coex_enabled) sdc.fake = .{};
        fault_on_admit = false;
        probes_until_fault = 0;
        try self.radio.init(.{ .channel = 15, .rx_on_when_idle = true });
    }

    pub fn release(_: *SpinelFixture) void {
        owner = null;
    }

    pub fn fault_on_next_admission(_: *SpinelFixture) void {
        fault_on_admit = true;
    }

    pub fn fault_on_third_probe(_: *SpinelFixture) void {
        probes_until_fault = 3;
    }

    pub fn is_quarantined(ptr: *anyopaque) bool {
        if (probes_until_fault > 0) {
            probes_until_fault -= 1;
            if (probes_until_fault == 0) {
                const self: *Radio = @ptrCast(@alignCast(ptr));
                quarantine(self);
            }
        }
        return Radio.is_quarantined(ptr);
    }

    fn admission_fault(ptr: *anyopaque) Error!void {
        if (!fault_on_admit) return;
        fault_on_admit = false;
        const self: *Radio = @ptrCast(@alignCast(ptr));
        quarantine(self);
        return error.Aborted;
    }

    pub fn scan(ptr: *anyopaque, channel: u8, duration: u32) Error!void {
        try admission_fault(ptr);
        return Dispatch.energy_scan(ptr, channel, duration);
    }

    pub fn transmit(ptr: *anyopaque, tx: *const Interface.TxRequest, poll: bool) Error!void {
        try admission_fault(ptr);
        return Radio.transmit_with_poll_response(ptr, tx, poll);
    }

    pub fn physical_channel(self: *const SpinelFixture) ?u8 {
        if (!self.radio.enabled or self.radio.operation != .idle or self.radio.phase != .rx) return null;
        if (coex_enabled and !self.radio.coexistence().armed) return null;
        const frequency = radio.FREQUENCY.read().FREQUENCY;
        for (11..27) |channel| {
            const ch: u8 = @intCast(channel);
            if (channel_frequency(ch) == frequency) return ch;
        }
        return null;
    }

    pub fn receive(ptr: *anyopaque, channel: u8) Error!void {
        if (coex_enabled) return Dispatch.receive(ptr, channel);
        return Radio.receive_after_exchange(ptr, channel);
    }

    pub fn recover(ptr: *anyopaque, restore: bool) Error!?u8 {
        if (coex_enabled) {
            _ = Radio.take_fault_receive(ptr);
            return null;
        }
        return Radio.recover_fault_receive(ptr, restore);
    }

    pub fn requests(_: *const SpinelFixture) usize {
        return if (coex_enabled) @intCast(sdc.fake.request_calls) else microzig.fx.rx_enables;
    }

    pub fn grant(self: *SpinelFixture) void {
        if (coex_enabled and self.radio.coexistence().wanted and self.radio.coexistence().session.get() != .granted) {
            coex_service();
            fake_start_slot();
        }
    }

    pub fn lose_grant(self: *SpinelFixture) void {
        if (coex_enabled and self.radio.coexistence().session.get() == .granted) {
            _ = fake_end_slot();
            _ = sdc.signal(sdc.MPSL_TIMESLOT_SIGNAL_SESSION_IDLE);
        }
    }

    pub fn configure_idle(self: *SpinelFixture, enabled: bool) Error!void {
        var config = self.radio.rx_settings.current().config;
        config.rx_on_when_idle = enabled;
        try self.radio.configure(config);
    }

    pub fn fault(self: *SpinelFixture) void {
        quarantine(&self.radio);
    }

    fn quarantine(self: *Radio) void {
        self.enter_fault(.unexpected_disabled);
        // An unexpected DISABLED can be recovered without MPSL. Model the
        // permanent outcome after retiring the operation and its events.
        self.quarantined = true;
    }

    pub fn tx_starts(_: *const SpinelFixture) usize {
        return microzig.fx.tx_starts;
    }

    pub fn grant_for_tx(self: *SpinelFixture) void {
        self.grant();
        if (coex_enabled) _ = coex_test_margin(&self.radio, 20_000);
    }

    pub fn abort_tx_at_margin(self: *SpinelFixture) !void {
        if (!coex_enabled) return error.SkipZigTest;
        _ = timed_fixture_radio();
        try std.testing.expectEqual(Phase.tx, self.radio.phase);
        self.lose_grant();
    }

    pub fn busy_cca(self: *SpinelFixture) !void {
        _ = timed_fixture_radio();
        try std.testing.expectEqual(Phase.tx_cca, self.radio.phase);
        microzig.Fixture.dispatch_ready_rx();
        _ = timed_fixture_radio();
        microzig.Fixture.advance((self.radio.measurement_origin orelse return error.MissingCcaStart) +% ed_sample_us);
        microzig.Fixture.raise(&radio.EVENTS_CCABUSY);
        try std.testing.expect(timed_fixture_radio());
        _ = timed_fixture_radio();
    }

    pub fn finish_scan(self: *SpinelFixture) !void {
        // 128 us energy-detection samples. Resolve IRQs without foreground callbacks.
        for (0..8) |_| {
            if (self.radio.operation != .ed) break;
            if (coex_enabled and self.radio.coexistence().waiting_for_procedure) {
                self.lose_grant();
                self.grant();
            }
            microzig.Fixture.dispatch_ready_rx();
            if (coex_enabled) _ = microzig.Fixture.dispatch(.RADIO, fake_radio_irq);
            if (coex_enabled and microzig.fx.producer != .ed) continue;
            microzig.Fixture.advance(microzig.fx.tick +% 128);
            microzig.Fixture.raise(&radio.EVENTS_EDEND);
            if (coex_enabled) _ = microzig.Fixture.dispatch(.RADIO, fake_radio_irq) else _ = timed_fixture_radio();
        }
        try std.testing.expectEqual(Operation.idle, self.radio.operation);
    }
};
