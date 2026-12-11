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
