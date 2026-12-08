//! Timing and state shared by the timeslot callback and foreground pump.
const std = @import("std");
const phy = @import("ieee802154_phy.zig");
const enhanced = @import("microzig").options.hal.ieee802154_enhanced;

pub const Priority = enum { ble_first, escalate_starved };
pub const Hfclk = enum { xtal_guaranteed, no_guarantee };
pub const Phase = enum(u32) {
    closed,
    idle,
    requested,
    blocked,
    cancelled,
    granted,
    ending,
    ending_wait_idle,
    closing,

    pub fn inside(self: Phase) bool {
        return self == .granted or self == .ending;
    }

    pub fn waiting(self: Phase) bool {
        return switch (self) {
            .idle, .blocked, .cancelled, .ending_wait_idle => true,
            else => false,
        };
    }
};

// Bench peaks and allowances are in the coexistence design's timing budget.
// The enhanced resolver can run CCM* under the mask. Table 5 allows
// twenty ECB blocks at 18 µs each. The remaining allowance covers packet
// handling, header fingerprinting and digest comparison. Payload hashing
// runs before taking the mask.
const crypto_mask_us = 450;
pub const mask_max_us = 275 + if (enhanced) crypto_mask_us else 0;
pub const timer_entry_us = 225;
const start_entry_us = 10;
const start_work_us = 140;
const extension_handler_us = 150;
const teardown_us = 160;
const readmit_dispatch_us = 20;
pub const disable_cap_us = 50;
// Allow completion latches to become visible after quiescence, within the
// margin's terminal service allowance (PS v1.11 §6.20).
pub const result_visibility_us = 4;
pub const kick_us = 3;
pub const extension_processing_us = 25; // mpsl_timeslot.h: extension processing limit.
pub const margin_us = extension_processing_us + extension_handler_us + 2 * timer_entry_us + mask_max_us + teardown_us + kick_us + 100;
pub const start_us = start_entry_us + mask_max_us + start_work_us;
pub const extension_lead_us = mask_max_us + timer_entry_us;
pub const extension_latency_us = extension_processing_us + kick_us + timer_entry_us + mask_max_us + readmit_dispatch_us;
pub const idle_us = 1000;
pub const request_max_us = 10_000;
pub const reblock_us = 2000;
// The design permits 100 µs of drift, with ±50 ppm HF and 500/250 ppm LF.
pub const rc_age_limit_us = @divFloor(100_000_000, 550);
pub const xtal_age_limit_us = @divFloor(100_000_000, 300);
pub const min_extension_us = 200;
pub const min_extension_slack_us = 87;
// T7 measures the setup and callback bounds used for admission.
pub const setup_us = mask_max_us;
pub const service_us = mask_max_us + timer_entry_us + extension_processing_us;
pub const tx_overhead_us = setup_us + 2 * service_us;
pub const enhanced_ack_psdu = 64;
const legacy_ack_psdu = 5;
pub const ack_us = 544 + service_us +
    if (enhanced) (enhanced_ack_psdu - legacy_ack_psdu) * 32 else 0;
pub const measurement_air_us = 168;
pub const measurement_us = setup_us + measurement_air_us + service_us;
pub const rssi_ready_us = setup_us + 4;
pub const rssi_us = rssi_ready_us + 40 + 16 + service_us;

// END-to-now already includes any mask and RADIO dispatch delay. The
// allowance covers local work around the extension, with a final deadline
// check in arm_auto_ack.
const ack_extension_work_us = 20;
pub const ack_arm_guard_us = 4;
pub const ack_extension_elapsed_limit_us = phy.ack_txen_us - ack_arm_guard_us - extension_processing_us - ack_extension_work_us;

comptime {
    std.debug.assert(idle_us >= min_extension_us);
}

// PS v1.11 §4.1, CPU: at 64 MHz even a one-cycle loop
// executes at most 64 iterations per microsecond.
pub fn spin_checks(us: u32) u32 {
    return us * 64;
}

pub fn remaining(now: u32, deadline: u32) u32 {
    return if (phy.tick_reached(now, deadline)) 0 else deadline -% now;
}

pub fn request_length(need: u32) u32 {
    return @max(100, start_us + need + margin_us);
}

pub fn request_timeout(now: u32, deadline: ?u32) u32 {
    return @min(request_max_us, if (deadline) |tick| remaining(now, tick) else request_max_us);
}

pub fn extension(deficit: u32) u32 {
    return @max(min_extension_us, deficit + extension_latency_us);
}

pub fn can_extend(now: u32, end: u32, age_limit: u32, length: u32) bool {
    return length >= min_extension_us and remaining(now, end) >= min_extension_slack_us and
        length <= remaining(end, age_limit);
}

pub fn ack_extension_fits(elapsed: u32) bool {
    return elapsed < ack_extension_elapsed_limit_us;
}

pub fn csma_denial_is_busy(priority: Priority, wait_for_slot: bool, high_requested: bool) bool {
    return !wait_for_slot or priority == .ble_first or high_requested;
}

pub fn refresh_deadline(progress: u32, interval: u32) u32 {
    return progress +% interval;
}

pub const RequestResult = enum { accepted, retry, closed, reset };

pub fn request_result(value: i32, eagain: i32, enoent: i32) RequestResult {
    return if (value == 0) .accepted else if (value == eagain) .retry else if (value == enoent) .closed else .reset;
}

pub fn frame_remaining(phr: u8, ar: bool) ?u32 {
    if (phr < 4 or phr > 127) return null;
    return (@as(u32, phr) - 2) * 32 + phy.rx_end_delay_us + @as(u32, if (ar) ack_us else 0);
}

pub const MaskSite = enum(u8) {
    configure,
    ieee802154_radio,
    queued_event_count,
    capabilities,
    now_us,
    state,
    receive_sensitivity,
    enable,
    disable,
    sleep,
    receive,
    rx_listen_observation,
    transmit,
    energy_scan,
    cca,
    rssi,
    poll,
    fault_pending,
    set_notify,
    set_pan_id,
    set_short_address,
    set_extended_address,
    set_pan_coordinator,
    set_promiscuous,
    get_promiscuous,
    set_deliver_bad_fcs,
    set_rx_on_when_idle,
    set_tx_power,
    get_tx_power,
    get_cca_threshold,
    set_cca_threshold,
    set_src_match_enabled,
    add_src_match,
    remove_src_match,
    clear_src_match,
    scheduler_service,
    scheduler_high_accepted,
    scheduler_retry,
    scheduler_closed,
    deinit_retire_timer,
    deinit_close_session,
    enable_resolve,
    enable_start_timer,
    disable_abort,
    stop_slot_kick,
    timer_interrupt,
    test_fixture,
};

pub const TimerEntry = struct {
    compare: u2,
    source: enum { armed, stale_disabled, stale_before_deadline, ambiguous_after_entry },
    armed_at_us: ?u32,
    compare_at_us: ?u32,
    entry_at_us: u32,

    pub fn entry_delay_us(self: TimerEntry) u32 {
        return self.entry_at_us -% self.compare_at_us.?;
    }
};

pub const Stats = struct {
    slots_granted: u32 = 0,
    blocked: u32 = 0,
    cancelled: u32 = 0,
    last_cancelled_request_age_us: ?u32 = null,
    stale_signals: u32 = 0,
    request_eagain: u32 = 0,
    extensions_granted: u32 = 0,
    extensions_refused: u32 = 0,
    rx_aborted: u32 = 0,
    acks_withheld: u32 = 0,
    tx_deferred: u32 = 0,
    deferral_expiries: u32 = 0,
    escalations: u32 = 0,
    entropy_fallbacks: u32 = 0,
    h10_failures: u32 = 0,
    unexpected_closed: u32 = 0,
    entry_waits: u32 = 0,
    timer_deferred: u32 = 0,
    longest_mask_us: u32 = 0,
    longest_mask_site: ?MaskSite = null,
    smallest_margin_slack_us: ?u32 = null,
    start_timer_min_us: ?u32 = null,
    start_timer_max_us: u32 = 0,
    unexpected_timer_signals: u32 = 0,
    timer_signals_without_due_compare: u32 = 0,
    normal_timeout_blocked_early: u32 = 0,
    normal_timeout_blocked_late: u32 = 0,
    longest_kick_us: u32 = 0,
    longest_start_work_us: u32 = 0,
    longest_teardown_us: u32 = 0,
    longest_extension_handler_us: u32 = 0,
    longest_readmit_us: u32 = 0,
    longest_timer_entry_us: u32 = 0,
    longest_timer_entry: ?TimerEntry = null,
    longest_stale_timer_entry: ?TimerEntry = null,
    longest_ambiguous_timer_entry: ?TimerEntry = null,
    longest_radio_end_service_us: u32 = 0,
};

pub const ExtensionPurpose = enum { idle, procedure, header, ack };

pub const Extension = struct {
    length: u32,
    purpose: ExtensionPurpose,
    frame_left: u32 = 0,
};

pub const Action = union(enum) {
    none,
    extend: Extension,
    stop,
    end,

    pub fn supersedes(new: Action, old: Action) bool {
        return @backingInt(new) > @backingInt(old);
    }
};

pub const Timing = struct {
    start: u32 = 0,
    end: u32 = 0,
    margin: u32 = 0,
    age_limit: u32 = 0,
};

pub const Session = struct {
    phase: Phase = .closed,

    pub fn get(self: *const Session) Phase {
        return @atomicLoad(Phase, &self.phase, .acquire);
    }

    pub fn set(self: *Session, phase: Phase) void {
        @atomicStore(Phase, &self.phase, phase, .release);
    }

    pub fn replace(self: *Session, old: Phase, new: Phase) bool {
        return @cmpxchgStrong(Phase, &self.phase, old, new, .acq_rel, .acquire) == null;
    }
};

test "coex: earliest request size, capped timeout and due deadline" {
    try std.testing.expectEqual(start_us + margin_us + idle_us, request_length(idle_us));
    try std.testing.expectEqual(request_max_us, request_timeout(100, null));
    try std.testing.expectEqual(request_max_us, request_timeout(100, 30_000));
    try std.testing.expectEqual(17, request_timeout(100, 117));
    try std.testing.expectEqual(0, request_timeout(100, 100));
    try std.testing.expectEqual(0, request_timeout(100, 99));
    try std.testing.expectEqual(11, request_timeout(std.math.maxInt(u32) - 5, 5));
}

test "coex: extension arithmetic, minimum slack and slot age cap" {
    try std.testing.expectEqual(extension_latency_us, extension(0));
    try std.testing.expectEqual(extension_latency_us + 1, extension(1));
    try std.testing.expect(!can_extend(14, 100, 300, 200));
    try std.testing.expect(can_extend(13, 100, 300, 200));
    try std.testing.expect(!can_extend(13, 100, 299, 200));
}

test "coex: BCMATCH remaining PSDU and optional immediate ACK" {
    try std.testing.expectEqual(null, frame_remaining(3, false));
    try std.testing.expectEqual(null, frame_remaining(128, true));
    try std.testing.expectEqual(4023, frame_remaining(127, false));
    try std.testing.expectEqual(125 * 32 + phy.rx_end_delay_us + ack_us, frame_remaining(127, true));
}

test "coex: request publishes before synchronous or immediate START" {
    for ([_]Phase{ .idle, .blocked, .cancelled, .ending_wait_idle }) |waiting| {
        var session: Session = .{ .phase = waiting };
        try std.testing.expect(session.replace(waiting, .requested));
        try std.testing.expect(session.replace(.requested, .granted));
        try std.testing.expect(!session.replace(.requested, waiting));
        try std.testing.expect(!session.replace(.requested, .closing));
        try std.testing.expectEqual(.granted, session.get());
    }
}

test "coex: ACK extension has both independent deadlines" {
    const last = ack_extension_elapsed_limit_us;
    try std.testing.expect(ack_extension_fits(last - 1));
    try std.testing.expect(!ack_extension_fits(last));
    try std.testing.expect(!can_extend(13, 100, 300, 199));
}

test "coex: every MPSL request return selects the documented action" {
    try std.testing.expectEqual(.accepted, request_result(0, -35, -2));
    try std.testing.expectEqual(.retry, request_result(-35, -35, -2));
    try std.testing.expectEqual(.closed, request_result(-2, -35, -2));
    try std.testing.expectEqual(.reset, request_result(-22, -35, -2));
}

test "coex: CSMA denial preserves NB and BE until HIGH, including progress after HIGH" {
    try std.testing.expect(csma_denial_is_busy(.ble_first, true, false));
    try std.testing.expect(csma_denial_is_busy(.escalate_starved, false, false));
    try std.testing.expect(!csma_denial_is_busy(.escalate_starved, true, false));
    try std.testing.expect(csma_denial_is_busy(.escalate_starved, true, true));
    try std.testing.expectEqual(24, refresh_deadline(20, 4));
    try std.testing.expectEqual(2, refresh_deadline(std.math.maxInt(u32) - 1, 4));
}
