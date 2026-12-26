const std = @import("std");

pub const Interval = struct {
    lower: u64 = 0,
    upper: u64 = 0,

    pub fn overlaps(self: Interval, other: Interval) bool {
        return self.lower <= other.upper and other.lower <= self.upper;
    }

    // Attribution only. This does not prove the service latency fits the window.
    pub fn service_possible(self: Interval, service: u64, early: u64, late: u64) bool {
        return self.overlaps(.{ .lower = service -| late, .upper = service +| early });
    }
};

// AS is launched after the local TX stamp. AR reaches the air before the
// local RX service stamp. The observer supplies both intervening air SFDs.
pub const AirReference = struct {
    nrf_rx: u64,
    nrf_tx: u64,
    local_before_tx: u64,
    local_rx_service: u64,
    tx_command_span_us: u64 = 0,

    fn tx_rate(start: AirReference, finish: AirReference) Rate {
        return .{
            .local = finish.local_before_tx - start.local_before_tx,
            .observer = finish.nrf_rx - start.nrf_rx,
        };
    }

    fn well_ordered(self: AirReference) bool {
        return self.nrf_rx < self.nrf_tx and self.local_before_tx < self.local_rx_service and
            self.tx_command_span_us <= self.local_rx_service - self.local_before_tx;
    }

    fn lower(self: AirReference) u64 {
        return self.local_before_tx -| stamp_guard_us;
    }

    fn upper(self: AirReference) u64 {
        return self.local_rx_service +| stamp_guard_us;
    }
};

const stamp_guard_us = 2;
// IEEE Std 802.15.4-2011 §10.3.9. Both timebases use their radio's crystal.
const crystal_tolerance_ppm = 40;
const ppm_scale = 1_000_000;
const crystal_low = ppm_scale - crystal_tolerance_ppm;
const crystal_high = ppm_scale + crystal_tolerance_ppm;

const Rate = struct {
    local: u64,
    observer: u64,

    fn between(before: AirReference, after: AirReference) Rate {
        return .{ .local = after.upper() - before.lower(), .observer = after.nrf_tx - before.nrf_rx };
    }

    fn less_than(self: Rate, other: Rate) bool {
        return self.local * other.observer < other.local * self.observer;
    }

    fn min(self: Rate, other: Rate) Rate {
        return if (self.less_than(other)) self else other;
    }

    fn floor(self: Rate, elapsed: u64) u64 {
        return self.local * elapsed / self.observer;
    }

    fn ceil(self: Rate, elapsed: u64) u64 {
        return (self.local * elapsed + self.observer - 1) / self.observer;
    }
};

pub const AirClock = struct {
    start: AirReference,
    finish: AirReference,
    slowest: Rate,
    fastest: Rate,

    pub fn init(start: AirReference, finish: AirReference) error{AirReferenceRange}!AirClock {
        if (!start.well_ordered() or !finish.well_ordered() or finish.nrf_rx <= start.nrf_tx or
            finish.local_before_tx <= start.local_rx_service or
            finish.local_rx_service - start.local_before_tx > 10_000_000 or
            finish.nrf_tx - start.nrf_rx > 10_000_000)
            return error.AirReferenceRange;

        // At constant relative rate, the time from opening AR to closing AS
        // is at least the gap from opening service to closing launch. The
        // time from any AS to a later AR is at most their local causal span.
        // Variable launch and service delays can only widen these rate bounds.
        const causal_slowest: Rate = .{
            .local = finish.lower() -| start.upper(),
            .observer = finish.nrf_rx - start.nrf_tx,
        };
        // Take the ratio of the extremes rather than rounding the band to
        // ±80 ppm, which would exclude the fastest compliant clock pair.
        const specified_slowest: Rate = .{ .local = crystal_low, .observer = crystal_high };
        const specified_fastest: Rate = .{ .local = crystal_high, .observer = crystal_low };
        // Both probes use direct TX on the same channel and PHY. The fixed
        // ramp and synchronization header cancel in the slope. The command
        // lies between the before/after write trace stamps, so the larger
        // bracket bounds differential command jitter. Allow the stamp guard
        // at both endpoints for timestamp granularity and visibility.
        const tx = AirReference.tx_rate(start, finish);
        const jitter = @max(start.tx_command_span_us, finish.tx_command_span_us) + 2 * stamp_guard_us;
        const tx_low: Rate = .{ .local = tx.local -| jitter, .observer = tx.observer };
        const tx_high: Rate = .{ .local = tx.local + jitter, .observer = tx.observer };
        if (specified_fastest.less_than(tx_low) or tx_high.less_than(specified_slowest))
            return error.AirReferenceRange;

        const slowest = if (causal_slowest.less_than(specified_slowest)) specified_slowest else causal_slowest;
        const fastest = Rate.between(start, finish).min(.between(start, start)).min(.between(finish, finish)).min(specified_fastest);
        if (fastest.less_than(slowest)) return error.AirReferenceRange;
        return .{ .start = start, .finish = finish, .slowest = slowest, .fastest = fastest };
    }

    pub fn map(self: AirClock, stamp: u64) ?Interval {
        if (stamp < self.start.nrf_tx or stamp > self.finish.nrf_rx) return null;
        // Advance from the opening bounds and work backwards from the closing
        // bounds. Round outwards and keep the tighter bound in each direction.
        const lower = @max(
            self.start.lower() +| self.slowest.floor(stamp - self.start.nrf_rx),
            self.finish.lower() -| self.fastest.ceil(self.finish.nrf_rx - stamp),
        );
        const upper = @min(
            self.start.upper() +| self.fastest.ceil(stamp - self.start.nrf_tx),
            self.finish.upper() -| self.slowest.floor(self.finish.nrf_tx - stamp),
        );
        if (upper < lower) return null;
        return .{ .lower = lower, .upper = upper };
    }

    pub fn service_rate_disagreement_ppb(self: AirClock) i64 {
        const tx = AirReference.tx_rate(self.start, self.finish);
        const service: Rate = .{
            .local = self.finish.local_rx_service - self.start.local_rx_service,
            .observer = self.finish.nrf_tx - self.start.nrf_tx,
        };
        return @as(i64, @intCast(service.floor(1_000_000_000))) - @as(i64, @intCast(tx.floor(1_000_000_000)));
    }

    fn elapsed_lower(self: AirClock, from: u64, to: u64) i64 {
        // The signed elapsed air time is smallest at the slowest possible
        // rate for forward comparisons and the fastest one going backwards.
        return if (to >= from)
            @intCast(self.slowest.floor(to - from))
        else
            -@as(i64, @intCast(self.fastest.ceil(from - to)));
    }

    fn elapsed_upper(self: AirClock, from: u64, to: u64) i64 {
        return -self.elapsed_lower(to, from);
    }
};

pub const Verdict = enum { PASS, FAIL, UNQUALIFIED, STRESS };

pub fn sfd(setup: Interval, service: ?Interval, setup_valid: bool, attributed: bool, acked: bool, air_acks: u64) Verdict {
    const irq_budget = 64; // Table 5 includes masking and competing ISR work.
    const latency = service orelse return .UNQUALIFIED;
    if (!setup_valid) return .UNQUALIFIED;
    if (setup.lower > irq_budget) return .STRESS;
    if (setup.upper > irq_budget or !attributed or air_acks == 0) return .UNQUALIFIED;
    if (!acked or air_acks != 1 or latency.lower > irq_budget) return .FAIL;
    return if (latency.upper > irq_budget) .UNQUALIFIED else .PASS;
}

pub fn usj_overlap(tx_overlaps: usize, allowance: u64, entry_bounds: [2]?i64, guard: u64) bool {
    if (tx_overlaps < UsjSchedule.min_overlaps) return false;
    for (entry_bounds) |bound| {
        const entry = bound orelse return false;
        if (entry < 0 or @as(i128, entry) + guard > allowance) return false;
    }
    return true;
}

pub const UsjTrialKind = enum {
    foreground,
    reference,
    overlap,
    unqualified,

    pub fn judges_logging(self: UsjTrialKind, logging: bool) bool {
        return logging and self != .foreground;
    }
};

pub const ServiceStamp = struct {
    air_us: u64,
    local_us: u64,
};

pub const UsjDifference = struct {
    upper_us: i64,
    air_span_us: u64,
    rate_uncertainty_us: u64,
};

pub fn usj_difference(clock: AirClock, logging: ServiceStamp, reference: ServiceStamp) UsjDifference {
    // Equal SFD-to-latch delay within a direction lets us advance the
    // reference's latch lower bound by the smallest signed air interval.
    // Subtract that pending-time lower bound from logging service time.
    const local_elapsed = @as(i64, @intCast(logging.local_us)) - @as(i64, @intCast(reference.local_us));
    const nominal_air_elapsed: i64 = @intCast(@as(i128, logging.air_us) - reference.air_us);
    const air_elapsed_lower = clock.elapsed_lower(reference.air_us, logging.air_us);
    return .{
        .upper_us = local_elapsed - air_elapsed_lower,
        .air_span_us = @abs(nominal_air_elapsed),
        // Extra budget used relative to equal rates, including outward rounding.
        .rate_uncertainty_us = @intCast(@max(0, nominal_air_elapsed - air_elapsed_lower)),
    };
}

pub const UsjReference = struct {
    air_us: u64,
    latch: Interval,

    pub fn qualify(clock: AirClock, latch: ?Interval, observer_us: ?u64, acks: ?u64, guard_us: u64) ?UsjReference {
        const interval = latch orelse return null;
        if (interval.lower > interval.upper or acks != 1) return null;
        const stamp = observer_us orelse return null;
        const air = clock.map(stamp) orelse return null;
        if (!air.overlaps(.{ .lower = interval.lower, .upper = interval.upper +| guard_us })) return null;
        return .{ .air_us = stamp, .latch = interval };
    }

    fn latch_lower(self: UsjReference) ServiceStamp {
        return .{ .air_us = self.air_us, .local_us = self.latch.lower };
    }
};

pub const UsjSample = struct {
    direction: UsjSchedule.Direction,
    stamp: ?ServiceStamp = null,
    reference: ?UsjReference = null,

    fn nearest_reference(samples: []const UsjSample, index: usize, comptime before: bool) ?UsjReference {
        var candidate = if (before) index else index + 1;
        while (if (before) candidate > 0 else candidate < samples.len) {
            if (before) candidate -= 1;
            const sample = samples[candidate];
            if (sample.direction == samples[index].direction) {
                if (sample.reference) |reference| return reference;
            }
            if (!before) candidate += 1;
        }
        return null;
    }
};

pub const UsjComparison = struct {
    upper_us: i64,
    min_entry_bound_us: i64,
    air_span_us: u64,
    rate_uncertainty_us: u64,
};

pub fn usj_compare(clock: AirClock, samples: []const UsjSample, index: usize) error{AirEvidenceMissing}!UsjComparison {
    const logging = samples[index].stamp orelse return error.AirEvidenceMissing;
    const before = UsjSample.nearest_reference(samples, index, true) orelse return error.AirEvidenceMissing;
    const after = UsjSample.nearest_reference(samples, index, false) orelse return error.AirEvidenceMissing;
    const early = usj_difference(clock, logging, before.latch_lower());
    const late = usj_difference(clock, logging, after.latch_lower());
    return .{
        .upper_us = @max(early.upper_us, late.upper_us),
        .min_entry_bound_us = @min(early.upper_us, late.upper_us),
        .air_span_us = @max(early.air_span_us, late.air_span_us),
        .rate_uncertainty_us = @max(early.rate_uncertainty_us, late.rate_uncertainty_us),
    };
}

pub const UsjReferenceCheck = struct {
    max_gap_us: u64 = 0,
    max_tolerance_us: u64 = 0,
};

pub fn usj_check_references(clock: AirClock, samples: []const UsjSample, direction: UsjSchedule.Direction, guard: u64) ?UsjReferenceCheck {
    var previous: ?UsjReference = null;
    var worst: ?UsjReferenceCheck = null;
    for (samples) |sample| {
        if (sample.direction != direction) continue;
        const current = sample.reference orelse continue;
        if (previous) |prior| {
            const latch_lower = @as(i64, @intCast(current.latch.lower)) - @as(i64, @intCast(prior.latch.upper));
            const latch_upper = @as(i64, @intCast(current.latch.upper)) - @as(i64, @intCast(prior.latch.lower));
            const air_lower = clock.elapsed_lower(prior.air_us, current.air_us);
            const air_upper = clock.elapsed_upper(prior.air_us, current.air_us);
            const gap: u64 = @intCast(@max(0, latch_lower - air_upper, air_lower - latch_upper));
            // The latch interval width includes both reference brackets.
            const latch_width: u64 = @intCast(latch_upper - latch_lower);
            const rate_width: u64 = @intCast(air_upper - air_lower);
            const tolerance = latch_width + rate_width + guard;
            const accumulated = worst orelse UsjReferenceCheck{};
            worst = .{
                .max_gap_us = @max(accumulated.max_gap_us, gap),
                .max_tolerance_us = @max(accumulated.max_tolerance_us, tolerance),
            };
        }
        previous = current;
    }
    return worst;
}

pub const UsjDisqualification = enum {
    reference_latch_disagreement,
    missing_reference_neighbour,
    negative_entry_bound,
    no_judged_logging_trial,
};

pub fn usj_disqualification(reference_checks: [2]?UsjReferenceCheck, missing_neighbour: bool, negative_entry_bound: bool, entry_bounds: [2]?i64, guard: u64) ?UsjDisqualification {
    if (negative_entry_bound) return .negative_entry_bound;
    for (reference_checks) |result| {
        if (result) |check| {
            if (check.max_gap_us > guard) return .reference_latch_disagreement;
        }
    }
    if (missing_neighbour) return .missing_reference_neighbour;
    for (entry_bounds) |bound| {
        if (bound == null) return .no_judged_logging_trial;
    }
    return null;
}

pub const UsjSchedule = struct {
    pub const min_overlaps = 3;
    // A scheduled RX trial normally costs a peer frame and ACK. Each TX
    // trial also waits for a peer exchange before its own frame and ACK.
    // Reserve room in the observer's 96 records for both closing reference
    // trials and incidental traffic around the trials and references.
    pub const max_pairs = 6;
    pub const max_trials = 4 * max_pairs + 2;
    pub const first_peer_dsn: u8 = 0x50;
    pub const peer_period_us: u64 = 31_000;
    // Give the peer time to resume listening after its ACK. Reserve the rest
    // of the peer period for our TX completion and RX resumption.
    const tx_settle_us = peer_period_us / 16;
    pub const tx_launch_us = peer_period_us / 4;
    pub const tx_trial_us = peer_period_us / 2;

    pub fn calibrate_replay(io: anytype) !u64 {
        const default_release_to_commit_us = 40;
        var minimum: ?u64 = null;
        for (0..4) |_| {
            flush_receiving(io) catch |err| switch (err) {
                error.Timeout => return default_release_to_commit_us,
                else => return err,
            };
            const us = (try io.sample_replay()) orelse continue;
            minimum = @min(minimum orelse us, us);
        }
        flush_receiving(io) catch |err| switch (err) {
            error.Timeout => return default_release_to_commit_us,
            else => return err,
        };
        return minimum orelse default_release_to_commit_us;
    }

    pub fn tx_release_target(launch_us: u64, latch_interval_us: u64, release_to_commit_us: u64) u64 {
        const entry_lead_us = 24;
        return launch_us + (latch_interval_us -| (release_to_commit_us / 2 + entry_lead_us));
    }

    pub fn prepare_trial(io: anytype, trial: Trial, rx_since_us: u64) !void {
        try flush_receiving(io);
        if (trial.direction == .tx) {
            try await_tx_slot(io, rx_since_us);
        } else {
            try io.drain_rx();
        }
    }

    pub fn await_tx_slot(io: anytype, rx_since_us: u64) !void {
        const earliest = rx_since_us + peer_period_us;
        const deadline = @max(earliest, try io.now_us()) + 2 * peer_period_us;
        while (try io.now_us() < deadline) {
            try io.drain_rx();
            const now = try io.now_us();
            if (now >= earliest and in_tx_slot(now, io.peer_sfd_us)) return;
        }
        return error.PeerSlotMissing;
    }

    pub fn in_tx_slot(now: u64, peer_sfd_us: ?u64) bool {
        const stamp = peer_sfd_us orelse return false;
        const elapsed = now - stamp;
        return elapsed >= tx_settle_us and elapsed < tx_launch_us;
    }

    pub fn flush_receiving(io: anytype) !void {
        const deadline = try io.now_us() + 1_000_000;
        // Drain the receive queue at least once per peer period even if the
        // host stalls. Otherwise a full queue can disarm the receiver.
        while (true) {
            try io.drain_rx();
            const now = try io.now_us();
            if (now >= deadline) return error.Timeout;
            io.flush(@min(deadline - now, peer_period_us / 2)) catch |err| switch (err) {
                error.Timeout => continue,
                else => return err,
            };
            return;
        }
    }

    pub const Direction = enum(u1) { rx, tx };

    pub const Trial = struct {
        direction: Direction,
        logging: bool,
        tx_dsn: ?u8,
    };

    slot: u8 = 0,
    overlaps: [2]u8 = @splat(0),
    closed: [2]bool = @splat(false),

    pub fn next(self: *UsjSchedule) ?Trial {
        while (self.slot < max_trials) {
            const slot = self.slot;
            self.slot += 1;
            const at_cap = slot >= 4 * max_pairs;
            const direction: Direction = if (at_cap)
                if (slot == 4 * max_pairs) .rx else .tx
            else if (slot % 4 < 2) .rx else .tx;
            const index = @backingInt(direction);
            if (self.closed[index]) continue;
            // Finish a successful pair before closing the direction at its
            // next reference slot. At the cap, reserve a reference trial for each.
            const logging = !at_cap and slot % 2 != 0;
            if (!logging and (at_cap or self.overlaps[index] >= min_overlaps))
                self.closed[index] = true;
            return .{
                .direction = direction,
                .logging = logging,
                .tx_dsn = if (direction == .tx) 0x80 + slot / 4 * 2 + @as(u8, @intFromBool(logging)) else null,
            };
        }
        return null;
    }

    pub fn record(self: *UsjSchedule, trial: Trial, result: UsjTrialKind) void {
        if (trial.logging and result == .overlap) self.overlaps[@backingInt(trial.direction)] += 1;
    }

    pub fn next_peer_dsn(dsn: u8) u8 {
        return (dsn + 1) & 0x7f;
    }
};

test "USB co-run TX release target saturates at launch" {
    try std.testing.expectEqual(1170, UsjSchedule.tx_release_target(1000, 240, 92));
    try std.testing.expectEqual(1000, UsjSchedule.tx_release_target(1000, 60, 92));
}

test "USB co-run directions stop independently at the overlap minimum or pair cap" {
    const expect = std.testing.expectEqual;
    var schedule: UsjSchedule = .{};
    var pairs: [2]usize = @splat(0);
    var references: [2]usize = @splat(0);
    while (schedule.next()) |trial| {
        const direction = @backingInt(trial.direction);
        if (!trial.logging) {
            try expect(pairs[direction], references[direction]);
            references[direction] += 1;
            continue;
        }
        try expect(pairs[direction] + 1, references[direction]);
        schedule.record(trial, if (trial.direction == .tx or pairs[direction] == 0) .overlap else .foreground);
        pairs[direction] += 1;
    }
    try expect([2]usize{ UsjSchedule.max_pairs, UsjSchedule.min_overlaps }, pairs);
    try expect([2]usize{ UsjSchedule.max_pairs + 1, UsjSchedule.min_overlaps + 1 }, references);
    try expect([2]u8{ 1, UsjSchedule.min_overlaps }, schedule.overlaps);
}

test "USB co-run test DSNs are unique and outside the peer cycle" {
    var used: [256]bool = @splat(false);
    var peer = UsjSchedule.first_peer_dsn;
    for (0..128) |_| {
        try std.testing.expect(!used[peer]);
        used[peer] = true;
        peer = UsjSchedule.next_peer_dsn(peer);
    }
    try std.testing.expectEqual(UsjSchedule.first_peer_dsn, peer);
    var schedule: UsjSchedule = .{};
    var tx_count: usize = 0;
    while (schedule.next()) |trial| switch (trial.direction) {
        .rx => try std.testing.expectEqual(null, trial.tx_dsn),
        .tx => {
            const dsn = trial.tx_dsn orelse return error.MissingTxDsn;
            try std.testing.expect(dsn >= 0x80 and dsn <= 0x8f);
            try std.testing.expect(!used[dsn]);
            used[dsn] = true;
            tx_count += 1;
        },
    };
    try std.testing.expectEqual(2 * UsjSchedule.max_pairs + 1, tx_count);
}

const UsjTestReceiver = struct {
    now: u64 = 0,
    next_peer: u64 = UsjSchedule.peer_period_us,
    peer_sfd_us: ?u64 = null,
    flush_ready: u64 = 0,
    armed: bool = true,
    drained: usize = 0,
    calibration_samples: [4]?u64 = @splat(null),
    sampled: usize = 0,
    stall_after_calibration: bool = false,
    clock_fault_after_drain: bool = false,

    fn now_us(self: *const UsjTestReceiver) !u64 {
        if (self.clock_fault_after_drain and self.now != 0) return error.ClockStalled;
        return self.now;
    }

    fn drain_rx(self: *UsjTestReceiver) !void {
        try std.testing.expect(self.armed);
        self.now += 1;
        while (self.next_peer <= self.now) : (self.next_peer += UsjSchedule.peer_period_us) {
            self.peer_sfd_us = self.next_peer;
            self.drained += 1;
        }
    }

    fn flush(self: *UsjTestReceiver, timeout_us: u64) !void {
        try std.testing.expect(self.armed);
        try std.testing.expect(timeout_us < UsjSchedule.peer_period_us);
        if ((self.stall_after_calibration and self.sampled == self.calibration_samples.len) or
            self.flush_ready > self.now + timeout_us)
        {
            self.now += timeout_us;
            return error.Timeout;
        }
        self.now = @max(self.now, self.flush_ready);
    }

    fn sample_replay(self: *UsjTestReceiver) !?u64 {
        defer self.sampled += 1;
        return self.calibration_samples[self.sampled];
    }
};

test "USB co-run calibration uses the shortest committed sample" {
    var io: UsjTestReceiver = .{ .calibration_samples = .{ 47, null, 35, 41 } };
    try std.testing.expectEqual(35, try UsjSchedule.calibrate_replay(&io));
    try std.testing.expectEqual(4, io.sampled);
}

test "USB co-run calibration falls back when no samples commit or a flush stalls" {
    var io: UsjTestReceiver = .{};
    try std.testing.expectEqual(40, try UsjSchedule.calibrate_replay(&io));
    try std.testing.expectEqual(4, io.sampled);
    io = .{ .flush_ready = 2_000_000 };
    try std.testing.expectEqual(40, try UsjSchedule.calibrate_replay(&io));
    try std.testing.expectEqual(0, io.sampled);
}

test "USB co-run calibration falls back after a final flush timeout" {
    var io: UsjTestReceiver = .{ .calibration_samples = .{ 47, null, 35, 41 }, .stall_after_calibration = true };
    try std.testing.expectEqual(40, try UsjSchedule.calibrate_replay(&io));
    try std.testing.expectEqual(4, io.sampled);
    try std.testing.expect(io.drained > 0);
}

test "USB co-run slot and flush waits propagate clock faults" {
    var io: UsjTestReceiver = .{ .clock_fault_after_drain = true };
    try std.testing.expectError(error.ClockStalled, UsjSchedule.await_tx_slot(&io, 0));
    io.now = 0;
    try std.testing.expectError(error.ClockStalled, UsjSchedule.calibrate_replay(&io));
    try std.testing.expectEqual(0, io.sampled);
}

test "USB co-run TX follows a full receive period even after RX trials qualify" {
    var schedule: UsjSchedule = .{};
    var io: UsjTestReceiver = .{};
    var rx_since_us: u64 = 0;
    var tx_count: usize = 0;
    while (schedule.next()) |trial| {
        try UsjSchedule.prepare_trial(&io, trial, rx_since_us);
        if (trial.direction == .rx) {
            schedule.record(trial, .overlap);
        } else {
            try std.testing.expect(io.now - rx_since_us >= UsjSchedule.peer_period_us);
            try std.testing.expect(UsjSchedule.in_tx_slot(io.now, io.peer_sfd_us));
            io.armed = false;
            io.now += UsjSchedule.tx_trial_us;
            try std.testing.expect(io.now < io.next_peer);
            io.armed = true;
            rx_since_us = io.now;
            tx_count += 1;
        }
    }
    try std.testing.expectEqual(2 * UsjSchedule.max_pairs + 1, tx_count);
}

test "USB co-run drains peer frames with RX armed during a stalled pretrial flush" {
    var schedule: UsjSchedule = .{};
    var io: UsjTestReceiver = .{ .flush_ready = 25 * UsjSchedule.peer_period_us };
    try UsjSchedule.prepare_trial(&io, schedule.next().?, 0);
    try std.testing.expect(io.armed);
    try std.testing.expectEqual(io.flush_ready + 1, io.now);
    try std.testing.expectEqual(io.flush_ready / UsjSchedule.peer_period_us, io.drained);
    try std.testing.expectEqual(io.flush_ready, io.peer_sfd_us.?);
}

pub fn usj_trial_kind(interrupt_service: bool, logging: bool, overlap: bool, replay_packets: bool, thread_publishes: bool) UsjTrialKind {
    if (!interrupt_service) return .foreground;
    if (logging and overlap and replay_packets) return .overlap;
    if (!logging and !overlap and !replay_packets and !thread_publishes) return .reference;
    return .unqualified;
}

test "USB co-run excludes foreground samples from reference and overlap evidence" {
    const expect = std.testing.expectEqual;
    try expect(.foreground, usj_trial_kind(false, false, false, false, false));
    try expect(.foreground, usj_trial_kind(false, true, true, true, true));
    try expect(.reference, usj_trial_kind(true, false, false, false, false));
    try expect(.unqualified, usj_trial_kind(true, false, true, false, false));
    try expect(.unqualified, usj_trial_kind(true, false, false, false, true));
    try expect(.unqualified, usj_trial_kind(true, true, false, true, true));
    try expect(.overlap, usj_trial_kind(true, true, true, true, false));
}

test "USB co-run requires packet traffic to count an active body as overlap" {
    var schedule: UsjSchedule = .{};
    const trial: UsjSchedule.Trial = .{ .direction = .rx, .logging = true, .tx_dsn = null };
    const no_packets = usj_trial_kind(true, true, true, false, true);
    try std.testing.expectEqual(.unqualified, no_packets);
    schedule.record(trial, no_packets);
    try std.testing.expectEqual(0, schedule.overlaps[0]);
}

test "USB co-run judges a logging IRQ even without a body overlap" {
    try std.testing.expect(UsjTrialKind.overlap.judges_logging(true));
    try std.testing.expect(UsjTrialKind.unqualified.judges_logging(true));
    try std.testing.expect(!UsjTrialKind.foreground.judges_logging(true));
    try std.testing.expect(!UsjTrialKind.unqualified.judges_logging(false));
}

test "USB co-run requires TX overlaps and entry bounds in both directions" {
    const minimum = UsjSchedule.min_overlaps;
    try std.testing.expect(usj_overlap(minimum, 64, .{ 61, 62 }, 2));
    try std.testing.expect(!usj_overlap(minimum, 64, .{ 63, 62 }, 2));
    try std.testing.expect(!usj_overlap(minimum, 64, .{ 62, 63 }, 2));
    try std.testing.expect(!usj_overlap(minimum - 1, 64, .{ 61, 62 }, 2));
    try std.testing.expect(!usj_overlap(minimum, 64, .{ null, 62 }, 2));
    try std.testing.expect(!usj_overlap(minimum, 64, .{ 61, null }, 2));
    try std.testing.expect(!usj_overlap(minimum, 64, .{ -1, 62 }, 2));
}

const air_test_start: AirReference = .{
    .nrf_rx = 1000,
    .nrf_tx = 1100,
    .local_before_tx = 5996,
    .local_rx_service = 6104,
};
const air_test_finish: AirReference = .{
    .nrf_rx = 101000,
    .nrf_tx = 101100,
    .local_before_tx = 105996,
    .local_rx_service = 106104,
};

test "USB co-run clock cannot hide late entry behind delayed closing service" {
    var finish = air_test_finish;
    finish.local_rx_service += 24;
    const clock = try AirClock.init(air_test_start, finish);
    try std.testing.expectEqual(240_000, clock.service_rate_disagreement_ppb());

    const logging: ServiceStamp = .{ .air_us = 100_100, .local_us = 105_163 };
    const reference: ServiceStamp = .{ .air_us = 2_100, .local_us = 7_100 };
    const bound = usj_difference(clock, logging, reference).upper_us;
    try std.testing.expect(bound >= 63);
    try std.testing.expect(!usj_overlap(UsjSchedule.min_overlaps, 64, .{ 40, bound }, 2));
}

const measured_air_start: AirReference = .{
    .local_before_tx = 6_745_189,
    .nrf_rx = 4_855_646,
    .nrf_tx = 4_865_582,
    .local_rx_service = 6_755_422,
};
const measured_air_finish: AirReference = .{
    .local_before_tx = 7_378_885,
    .nrf_rx = 5_489_335,
    .nrf_tx = 5_492_462,
    .local_rx_service = 7_382_301,
};

test "recorded air references allow plausible attribution without containing the local window" {
    const expect = std.testing.expect;
    const clock = try AirClock.init(measured_air_start, measured_air_finish);
    const event = (measured_air_start.nrf_tx + measured_air_finish.nrf_rx) / 2;
    // This offset gives a launch-to-SFD delay near 230 us and reply service
    // near 60 us at both recorded references.
    const true_local = event + 1_889_775;
    const mapped = clock.map(event).?;
    try expect(mapped.upper - mapped.lower >= 290);

    // Peer ACK and ACK setup allow the local stamp to lead by a tick.
    try expect(mapped.service_possible(true_local + 60, 1, 64));
    try expect(!mapped.service_possible(mapped.lower - 2, 1, 64));
    // Initial RX and rearm terminal attribution allow no early service.
    try expect(mapped.service_possible(true_local + 60, 0, 64));
    try expect(!mapped.service_possible(mapped.upper + 65, 0, 64));
    // RX rearm compares a successor's SFD with its mapped preamble.
    const preamble = clock.map(event - 160).?;
    try expect(preamble.service_possible(true_local + 60 - 160, 0, 64));
    try expect(!preamble.service_possible(true_local + 500 - 160, 0, 64));

    // The stock latch and chained CCA transition each have a narrow bracket.
    const bracket: Interval = .{ .lower = true_local - 2, .upper = true_local + 2 };
    for ([_]u64{ 1, 2 }) |visibility| {
        try expect(mapped.overlaps(.{ .lower = bracket.lower, .upper = bracket.upper + visibility }));
        try expect(!mapped.overlaps(.{ .lower = mapped.upper + 1, .upper = mapped.upper + 5 }));
    }
}

test "air clock bounds true maps and signed differentials at both crystal limits" {
    const expect = std.testing.expect;
    for ([_]Rate{
        .{ .local = crystal_low, .observer = crystal_high },
        .{ .local = crystal_high, .observer = crystal_low },
    }) |truth| {
        const offset = 5_000;
        const start: AirReference = .{
            .nrf_rx = 1_000,
            .nrf_tx = 2_000,
            .local_before_tx = offset + truth.floor(1_000) - 230,
            .local_rx_service = offset + truth.floor(2_000) + 60,
        };
        const finish: AirReference = .{
            .nrf_rx = 601_000,
            .nrf_tx = 602_000,
            .local_before_tx = offset + truth.floor(601_000) - 230,
            .local_rx_service = offset + truth.floor(602_000) + 60,
        };
        const clock = try AirClock.init(start, finish);
        const first, const second = .{ 3_000, 599_000 };
        for ([_]u64{ start.nrf_tx, first, second, finish.nrf_rx }) |stamp| {
            const actual = offset + truth.floor(stamp);
            const mapped = clock.map(stamp).?;
            try expect(mapped.lower <= actual and actual <= mapped.upper);
        }
        for ([_][2]u64{ .{ first, second }, .{ second, first } }) |pair| {
            const log_stamp, const reference_stamp = pair;
            const logging: ServiceStamp = .{ .air_us = log_stamp, .local_us = offset + truth.floor(log_stamp) + 45 };
            const reference: ServiceStamp = .{ .air_us = reference_stamp, .local_us = offset + truth.floor(reference_stamp) + 10 };
            try expect(usj_difference(clock, logging, reference).upper_us >= 35);
        }
    }
}

test "TX slope accepts launch jitter and rejects a causal but off-band reference" {
    const start: AirReference = .{
        .nrf_rx = 1_000,
        .nrf_tx = 4_000,
        .local_before_tx = 5_770,
        .local_rx_service = 9_060,
        .tx_command_span_us = 7,
    };
    var finish: AirReference = .{
        .nrf_rx = 63_000,
        .nrf_tx = 66_000,
        .local_before_tx = 67_770 - 7,
        .local_rx_service = 71_060,
        .tx_command_span_us = 7,
    };
    _ = try AirClock.init(start, finish);
    // With the same launch delay, -300 ppm over this window shifts the
    // stamps by 19 us. Causality still admits unit rate.
    finish.local_before_tx = 67_770 - 19;
    finish.local_rx_service -= 19;
    try std.testing.expect(Rate.between(start, finish).local > Rate.between(start, finish).observer);
    try std.testing.expect(finish.lower() - start.upper() < finish.nrf_rx - start.nrf_tx);
    try std.testing.expectError(error.AirReferenceRange, AirClock.init(start, finish));
}

fn test_usj_reference(direction: UsjSchedule.Direction, air: u64, latch: u64) UsjSample {
    return .{
        .direction = direction,
        .reference = .{ .air_us = air, .latch = .{ .lower = latch - 1, .upper = latch + 1 } },
    };
}

test "USB co-run rejects late entry regardless of reference service latency" {
    const clock = try AirClock.init(air_test_start, air_test_finish);
    var trials = [_]UsjSample{
        test_usj_reference(.tx, 5_000, 10_000),
        test_usj_reference(.tx, 20_000, 25_000),
        .{ .direction = .tx, .stamp = .{ .air_us = 51_000, .local_us = 56_070 } },
        test_usj_reference(.tx, 82_000, 87_000),
    };
    // The far reference is serviced quickly. The near references can be
    // serviced much later, since their service stamps do not enter the bound.
    trials[0].stamp = .{ .air_us = 5_000, .local_us = 10_022 };
    trials[1].stamp = .{ .air_us = 20_000, .local_us = 25_050 };
    trials[3].stamp = .{ .air_us = 82_000, .local_us = 87_050 };
    try std.testing.expectEqual(0, usj_check_references(clock, &trials, .tx, 2).?.max_gap_us);
    const bound = try usj_compare(clock, &trials, 2);
    try std.testing.expectEqual(74, bound.upper_us);
    try std.testing.expect(!usj_overlap(UsjSchedule.min_overlaps, 64, .{ 40, bound.upper_us }, 2));
}

test "USB co-run bounds healthy entry between nearby references across the crystal band" {
    const clock = try AirClock.init(air_test_start, air_test_finish);
    for ([_]Rate{ clock.slowest, clock.fastest }) |rate| {
        const trials = [_]UsjSample{
            test_usj_reference(.rx, 20_000, 5_000 + rate.floor(20_000)),
            .{ .direction = .rx, .stamp = .{ .air_us = 51_000, .local_us = 5_040 + rate.floor(51_000) } },
            test_usj_reference(.tx, 60_000, 70_000),
            test_usj_reference(.rx, 82_000, 5_000 + rate.floor(82_000)),
        };
        try std.testing.expectEqual(0, usj_check_references(clock, &trials, .rx, 2).?.max_gap_us);
        const bound = try usj_compare(clock, &trials, 1);
        try std.testing.expect(bound.upper_us >= 40);
        try std.testing.expectEqual(31_000, bound.air_span_us);
        try std.testing.expectEqual(3, bound.rate_uncertainty_us);
        try std.testing.expect(usj_overlap(UsjSchedule.min_overlaps, 64, .{ bound.upper_us, 40 }, 2));
    }
}

test "USB co-run disqualifies a negative entry bound even when the late references agree" {
    const guard = 2;
    var start = air_test_start;
    var finish = air_test_finish;
    // Leave room in the clock map for both late latch brackets to qualify.
    start.local_rx_service += 500;
    finish.local_rx_service += 500;
    const clock = try AirClock.init(start, finish);
    var trials = [_]UsjSample{
        test_usj_reference(.rx, 20_000, 25_500),
        .{ .direction = .rx, .stamp = .{ .air_us = 51_000, .local_us = 56_040 } },
        test_usj_reference(.rx, 82_000, 87_500),
    };
    for ([_]usize{ 0, 2 }) |index| {
        const reference = trials[index].reference.?;
        trials[index].reference = UsjReference.qualify(clock, reference.latch, reference.air_us, 1, guard);
    }
    const check = usj_check_references(clock, &trials, .rx, guard).?;
    try std.testing.expectEqual(0, check.max_gap_us);
    const bound = try usj_compare(clock, &trials, 1);
    try std.testing.expectEqual(-456, bound.upper_us);
    try std.testing.expectEqual(-456, bound.min_entry_bound_us);
    try std.testing.expectEqual(.negative_entry_bound, usj_disqualification(.{ check, null }, false, bound.min_entry_bound_us < 0, .{ bound.upper_us, 40 }, guard).?);

    // A positive maximum must not hide a negative bound from either neighbour.
    trials[2] = test_usj_reference(.rx, 82_000, 87_000);
    const mixed = try usj_compare(clock, &trials, 1);
    try std.testing.expectEqual(44, mixed.upper_us);
    try std.testing.expectEqual(-456, mixed.min_entry_bound_us);
}

test "USB co-run detects latch intervals outside the widened air interval" {
    const clock = try AirClock.init(air_test_start, air_test_finish);
    var trials = [_]UsjSample{
        test_usj_reference(.rx, 20_000, 25_000),
        .{ .direction = .rx },
        test_usj_reference(.rx, 51_000, 56_007),
        test_usj_reference(.rx, 82_000, 87_000),
    };
    const guard = 2;
    const at_guard = usj_check_references(clock, &trials, .rx, guard).?;
    try std.testing.expectEqual(guard, at_guard.max_gap_us);
    try std.testing.expectEqual(12, at_guard.max_tolerance_us);
    try std.testing.expectEqual(null, usj_disqualification(.{ at_guard, null }, false, false, .{ 40, 40 }, guard));
    trials[2] = test_usj_reference(.rx, 51_000, 56_008);
    const beyond_guard = usj_check_references(clock, &trials, .rx, guard).?;
    try std.testing.expectEqual(guard + 1, beyond_guard.max_gap_us);
    try std.testing.expectEqual(.reference_latch_disagreement, usj_disqualification(.{ beyond_guard, null }, false, false, .{ 40, 40 }, guard).?);
}

test "USB co-run disqualifies either direction with no judged logging trial" {
    for ([_][2]?i64{ .{ null, 40 }, .{ 40, null } }) |bounds| {
        try std.testing.expectEqual(.no_judged_logging_trial, usj_disqualification(.{ null, null }, false, false, bounds, 2).?);
    }
}

test "USB co-run requires a valid same-direction reference on each side" {
    const clock = try AirClock.init(air_test_start, air_test_finish);
    const trials = [_]UsjSample{
        test_usj_reference(.rx, 20_000, 25_000),
        .{ .direction = .rx, .stamp = .{ .air_us = 51_000, .local_us = 56_040 } },
        .{ .direction = .rx },
        test_usj_reference(.tx, 82_000, 87_000),
        test_usj_reference(.rx, 90_000, 95_000),
    };
    _ = try usj_compare(clock, &trials, 1);
    try std.testing.expectError(error.AirEvidenceMissing, usj_compare(clock, trials[0..4], 1));
    try std.testing.expectError(error.AirEvidenceMissing, usj_compare(clock, trials[1..], 0));
    try std.testing.expectEqual(.missing_reference_neighbour, usj_disqualification(.{ null, null }, true, false, .{ null, 40 }, 2).?);
}

test "USB co-run discards unusable reference evidence before comparing neighbours" {
    const clock = try AirClock.init(air_test_start, air_test_finish);
    const guard = 2;
    for ([_]UsjSchedule.Direction{ .rx, .tx }) |direction| {
        var trials = [_]UsjSample{
            test_usj_reference(direction, 20_000, 25_000),
            .{ .direction = direction, .stamp = .{ .air_us = 51_000, .local_us = 56_040 } },
            test_usj_reference(direction, 82_000, 87_000),
        };
        const closing = trials[2].reference.?;
        trials[2].reference = UsjReference.qualify(clock, closing.latch, closing.air_us, 1, guard);
        _ = try usj_compare(clock, &trials, 1);
        const unusable = [_]?UsjReference{
            UsjReference.qualify(clock, null, closing.air_us, 1, guard),
            UsjReference.qualify(clock, .{ .lower = closing.latch.upper, .upper = closing.latch.lower }, closing.air_us, 1, guard),
            UsjReference.qualify(clock, trials[0].reference.?.latch, closing.air_us, 1, guard),
            UsjReference.qualify(clock, closing.latch, clock.finish.nrf_rx + 1, 1, guard),
            UsjReference.qualify(clock, closing.latch, null, 1, guard),
            UsjReference.qualify(clock, closing.latch, closing.air_us, null, guard),
            UsjReference.qualify(clock, closing.latch, closing.air_us, 0, guard),
            UsjReference.qualify(clock, closing.latch, closing.air_us, 2, guard),
        };
        for (unusable) |discarded| {
            trials[2].reference = discarded;
            try std.testing.expectEqual(null, usj_check_references(clock, &trials, direction, guard));
            try std.testing.expectError(error.AirEvidenceMissing, usj_compare(clock, &trials, 1));
        }
    }
}

test "air clock rejects causal rates outside either end of the crystal band" {
    for ([_]i64{ -400, 400 }) |shift| {
        var finish = measured_air_finish;
        finish.local_before_tx = @intCast(@as(i64, @intCast(finish.local_before_tx)) + shift);
        finish.local_rx_service = @intCast(@as(i64, @intCast(finish.local_rx_service)) + shift);
        // Widen the command bracket so the TX-side check admits both cases.
        // The causal interval itself must rule out a compliant rate.
        finish.tx_command_span_us = @abs(shift);
        try std.testing.expectError(error.AirReferenceRange, AirClock.init(measured_air_start, finish));
    }
}

test "air clock bounds contain the true SFD despite variable launch and service delays" {
    var finish = air_test_finish;
    finish.local_before_tx -= 19;
    finish.tx_command_span_us = 19;
    finish.local_rx_service += 24;
    const clock = try AirClock.init(air_test_start, finish);
    for ([_]u64{ air_test_start.nrf_tx, 2100, 51050, 100100, finish.nrf_rx }) |stamp| {
        const interval = clock.map(stamp).?;
        try std.testing.expect(interval.lower <= stamp + 5000 and stamp + 5000 <= interval.upper);
    }
    try std.testing.expectEqual(null, clock.map(air_test_start.nrf_tx - 1));
    try std.testing.expectEqual(null, clock.map(finish.nrf_rx + 1));
}

test "air clock rejects unordered, oversized and contradictory references" {
    const expect_error = std.testing.expectError;
    const start = air_test_start;
    var finish = air_test_finish;
    try expect_error(error.AirReferenceRange, AirClock.init(finish, start));
    finish.nrf_rx = start.nrf_tx;
    try expect_error(error.AirReferenceRange, AirClock.init(start, finish));
    finish = air_test_finish;
    finish.nrf_tx = finish.nrf_rx;
    try expect_error(error.AirReferenceRange, AirClock.init(start, finish));
    finish = air_test_finish;
    finish.local_before_tx = start.local_rx_service;
    try expect_error(error.AirReferenceRange, AirClock.init(start, finish));
    finish = air_test_finish;
    finish.local_rx_service += 10_000_000;
    try expect_error(error.AirReferenceRange, AirClock.init(start, finish));
    finish = air_test_finish;
    finish.nrf_tx += 10_000_000;
    try expect_error(error.AirReferenceRange, AirClock.init(start, finish));
    finish = air_test_finish;
    finish.local_rx_service = finish.local_before_tx + 1;
    try expect_error(error.AirReferenceRange, AirClock.init(start, finish));
}

pub const RearmPair = struct {
    successor_dsn: u8,
    spacing: u64,
    preamble_lower: u64,

    pub fn consider(best: *?RearmPair, candidate: RearmPair, attributed: bool) void {
        if (!attributed or candidate.spacing < 192) return;
        if (best.*) |current| if (current.spacing <= candidate.spacing) return;
        best.* = candidate;
    }
};

/// What ended a sender's wait for an ACK that did not come, in microseconds from the service that saw
/// the end of the frame. The MAC can report its timeout later than the programmed time, and then the
/// driver's watchdog ends the wait.
pub const AckWaitEnd = union(enum) {
    mac: u64,
    watchdog: u64,

    const service_guard_us = 320;
    const early_us = 64;

    /// `trace` holds the driver's trace samples.
    pub fn find(trace: anytype, arm: u32) ?AckWaitEnd {
        const tx_end = 1 << 0;
        const tx_abort = 1 << 5;
        const ack_timeout = 16; // ESP-IDF ieee802154_common_ll.h, RX_ACK_TIMEOUT.
        var sent: ?u64 = null;
        for (trace) |entry| {
            if (entry.arm != arm) continue;
            switch (entry.point) {
                .service => {
                    if (entry.raw & tx_end != 0) sent = entry.us;
                    const start = sent orelse continue;
                    if (entry.raw & tx_abort != 0 and entry.tx_reason == ack_timeout) return .{ .mac = entry.us - start };
                },
                .raw_watchdog, .elapsed_watchdog => if (sent) |start| return .{ .watchdog = entry.us - start },
                else => {},
            }
        }
        return null;
    }

    pub fn us(self: AckWaitEnd) u64 {
        return switch (self) {
            inline else => |value| value,
        };
    }

    /// The watchdog counts from the driver's own wait, `wait_symbols`, and bounds the MAC's report too.
    pub fn in_time(self: AckWaitEnd, wait_symbols: u64) bool {
        const wait_us = wait_symbols * 16;
        const earliest = switch (self) {
            .mac => wait_us - early_us,
            .watchdog => wait_us + service_guard_us - early_us,
        };
        return self.us() >= earliest and self.us() <= wait_us + 2 * service_guard_us;
    }
};

const AckWaitSample = struct { arm: u32 = 7, us: u64, point: enum { service, raw_watchdog, elapsed_watchdog, retired }, raw: u13 = 0, tx_reason: u5 = 0 };

test "the MAC's report or the watchdog ends an unanswered ACK wait" {
    const expect = std.testing.expect;
    const sent: AckWaitSample = .{ .us = 1_000, .point = .service, .raw = 1 };
    // The MAC reports in time, before the watchdog.
    const mac = AckWaitEnd.find(&[_]AckWaitSample{ sent, .{ .us = 1_880, .point = .service, .raw = 1 << 5, .tx_reason = 16 } }, 7).?;
    try expect(mac == .mac and mac.us() == 880 and mac.in_time(54));
    // The MAC has reported nothing when the watchdog is due.
    const watchdog = AckWaitEnd.find(&[_]AckWaitSample{ sent, .{ .us = 2_190, .point = .raw_watchdog }, .{ .us = 2_200, .point = .retired } }, 7).?;
    try expect(watchdog == .watchdog and watchdog.us() == 1_190 and watchdog.in_time(54));
    // Both in one sample: the MAC ended the wait itself.
    try expect(AckWaitEnd.find(&[_]AckWaitSample{ sent, .{ .us = 2_190, .point = .service, .raw = 1 << 5, .tx_reason = 16 }, .{ .us = 2_190, .point = .raw_watchdog } }, 7).? == .mac);
    // Another reason, another arm or a watchdog before the end of the frame ends no wait.
    try expect(AckWaitEnd.find(&[_]AckWaitSample{
        .{ .us = 900, .point = .elapsed_watchdog },
        sent,
        .{ .us = 1_880, .point = .service, .raw = 1 << 5, .tx_reason = 3 },
        .{ .us = 2_190, .point = .raw_watchdog, .arm = 8 },
    }, 7) == null);
}

test "an ACK wait that ends early or after the watchdog's bound fails" {
    const expect = std.testing.expect;
    try expect(!(AckWaitEnd{ .mac = 799 }).in_time(54));
    try expect(!(AckWaitEnd{ .watchdog = 1_119 }).in_time(54));
    try expect((AckWaitEnd{ .watchdog = 1_504 }).in_time(54));
    try expect(!(AckWaitEnd{ .watchdog = 1_505 }).in_time(54));
    try expect(!(AckWaitEnd{ .mac = 1_505 }).in_time(54));
    try expect((AckWaitEnd{ .watchdog = 4_832 }).in_time(282));
}

test "req-022 fixture intervals distinguish stress from unresolved timing" {
    const expect = std.testing.expectEqual;
    // Unloaded RX and TX, both with a 32 us hold.
    try expect(.UNQUALIFIED, sfd(.{ .lower = 56, .upper = 71 }, .{ .lower = 77, .upper = 92 }, true, true, true, 1));
    try expect(.UNQUALIFIED, sfd(.{ .lower = 55, .upper = 70 }, .{ .lower = 75, .upper = 90 }, true, true, true, 1));
    // Loaded RX and TX with the same hold.
    try expect(.STRESS, sfd(.{ .lower = 102, .upper = 117 }, .{ .lower = 116, .upper = 131 }, true, true, true, 1));
    try expect(.STRESS, sfd(.{ .lower = 101, .upper = 116 }, .{ .lower = 115, .upper = 130 }, true, true, true, 1));
    try expect(.UNQUALIFIED, sfd(.{ .lower = 101, .upper = 116 }, null, true, true, true, 1));
}

test "budget verdicts require the entire fixture interval to fit" {
    const expect = std.testing.expectEqual;
    try expect(.PASS, sfd(.{ .lower = 40, .upper = 50 }, .{ .lower = 58, .upper = 64 }, true, true, true, 1));
    try expect(.FAIL, sfd(.{ .lower = 40, .upper = 64 }, .{ .lower = 65, .upper = 89 }, true, true, true, 1));
    try expect(.UNQUALIFIED, sfd(.{ .lower = 64, .upper = 65 }, .{ .lower = 65, .upper = 66 }, true, true, true, 1));
}

test "later observer candidates can qualify minimum RX rearm spacing" {
    var best: ?RearmPair = null;
    RearmPair.consider(&best, .{ .successor_dsn = 151, .spacing = 240, .preamble_lower = 1_000 }, true);
    RearmPair.consider(&best, .{ .successor_dsn = 153, .spacing = 192, .preamble_lower = 2_000 }, false);
    RearmPair.consider(&best, .{ .successor_dsn = 155, .spacing = 199, .preamble_lower = 3_000 }, true);
    RearmPair.consider(&best, .{ .successor_dsn = 157, .spacing = 191, .preamble_lower = 4_000 }, true);
    try std.testing.expectEqual(@as(u8, 155), best.?.successor_dsn);
    try std.testing.expectEqual(@as(u64, 199), best.?.spacing);
}
