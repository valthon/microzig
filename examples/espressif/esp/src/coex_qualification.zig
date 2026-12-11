//! Protocol and application timing limits applied to each observed link.
const std = @import("std");

pub const RegisterCoverage = struct {
    pub const Stage = enum { pre_init_rollback, standalone_reset, startup, peer_cycle, portable_disable, retirement, fresh_retirement };

    gate: enum { unobserved, opened, closed, opened_then_closed, invalid } = .unobserved,
    arbiter_clock: bool = false,
    bt: bool = false,
    zb: bool = false,
    reset_asserted: bool = false,
    reset_released: bool = false,
    timer_retirement: u10 = 0,
    retired_before_gate_close: bool = false,

    pub fn arbiter_gate(self: *RegisterCoverage, before: bool, after: bool) void {
        if (after) {
            switch (self.gate) {
                .unobserved, .opened => if (!before) {
                    self.gate = .opened;
                    self.arbiter_clock = false;
                    self.timer_retirement = 0;
                },
                .closed, .opened_then_closed => self.gate = .invalid,
                .invalid => {},
            }
        } else if (before) {
            self.gate = switch (self.gate) {
                .unobserved => .closed,
                .opened => .opened_then_closed,
                .closed, .opened_then_closed, .invalid => .invalid,
            };
            self.retired_before_gate_close = self.arbiter_clock and self.timer_retirement == std.math.maxInt(u10);
        }
    }

    pub fn shared_reset(self: *RegisterCoverage, asserted: bool) void {
        if (asserted) {
            self.reset_asserted = true;
        } else if (self.reset_asserted) {
            self.reset_released = true;
        }
    }

    pub fn timer_write(self: *RegisterCoverage, index: u4) void {
        self.timer_retirement |= @as(u10, 1) << index;
    }

    pub fn covers(self: RegisterCoverage, stage: Stage, writes: usize, ble: bool) bool {
        const closed = self.gate == .closed or self.gate == .opened_then_closed;
        const retired = closed and self.retired_before_gate_close;
        return switch (stage) {
            .pre_init_rollback => self.gate == .opened_then_closed,
            .standalone_reset => self.bt and self.zb and self.reset_released and retired,
            .startup => self.gate == .opened and (!ble or self.zb),
            .peer_cycle => if (ble) self.zb else writes == 0,
            .portable_disable => writes == 0,
            .retirement => retired,
            .fresh_retirement => self.gate == .opened_then_closed and retired,
        };
    }
};

test "register evidence requires both reset edges and all ten timer writes before gate close" {
    var evidence: RegisterCoverage = .{};
    try std.testing.expect(!evidence.covers(.startup, 0, false));
    try std.testing.expect(!evidence.covers(.retirement, 0, false));
    evidence.bt = true;
    evidence.zb = true;
    evidence.shared_reset(true);
    for (0..9) |index| evidence.timer_write(@intCast(index));
    evidence.arbiter_clock = true;
    evidence.arbiter_gate(true, false);
    try std.testing.expect(!evidence.covers(.retirement, 9, false));
    evidence.arbiter_gate(false, true);
    for (0..10) |index| evidence.timer_write(@intCast(index));
    evidence.arbiter_clock = true;
    evidence.arbiter_gate(true, false);
    // A complete fresh release cannot stand in for an earlier release.
    try std.testing.expect(!evidence.covers(.retirement, 19, false));
    try std.testing.expect(!evidence.covers(.pre_init_rollback, 19, false));
    try std.testing.expect(!evidence.covers(.fresh_retirement, 19, false));
    evidence = .{ .bt = true, .zb = true };
    evidence.shared_reset(true);
    evidence.arbiter_gate(false, true);
    for (0..10) |index| evidence.timer_write(@intCast(index));
    evidence.arbiter_clock = true;
    evidence.arbiter_gate(true, false);
    try std.testing.expect(evidence.covers(.retirement, 10, false));
    try std.testing.expect(evidence.covers(.fresh_retirement, 10, false));
    try std.testing.expect(!evidence.covers(.standalone_reset, 10, false));
    evidence.shared_reset(false);
    try std.testing.expect(evidence.covers(.standalone_reset, 11, false));
}

test "register retirement rejects any gate reopen and requires fresh acquire before close" {
    var before_open: RegisterCoverage = .{};
    for (0..10) |index| before_open.timer_write(@intCast(index));
    before_open.arbiter_clock = true;
    before_open.arbiter_gate(false, true);
    before_open.arbiter_gate(true, false);
    try std.testing.expect(!before_open.covers(.fresh_retirement, 10, true));

    for ([_]bool{ false, true }) |opened_first| {
        var evidence: RegisterCoverage = .{ .bt = true, .zb = true };
        evidence.shared_reset(true);
        evidence.shared_reset(false);
        if (opened_first) evidence.arbiter_gate(false, true);
        for (0..10) |index| evidence.timer_write(@intCast(index));
        evidence.arbiter_clock = true;
        evidence.arbiter_gate(true, false);
        try std.testing.expect(evidence.covers(.retirement, 10, true));
        try std.testing.expect(evidence.covers(.standalone_reset, 10, true));
        try std.testing.expectEqual(opened_first, evidence.covers(.fresh_retirement, 10, true));
        try std.testing.expectEqual(opened_first, evidence.covers(.pre_init_rollback, 10, true));

        for ([_]bool{ false, true }) |before| {
            var reopened = evidence;
            reopened.arbiter_gate(before, true);
            for ([_]RegisterCoverage.Stage{ .retirement, .fresh_retirement, .pre_init_rollback, .standalone_reset }) |stage| {
                try std.testing.expect(!reopened.covers(stage, 11, true));
            }
        }
    }
}

pub fn hci_retired_by_reset(reader_closed_at: ?u64, reader_deadline: u64, writer_closed_at: ?u64, reset_end: ?u64) bool {
    const end = reset_end orelse return false;
    const reader = reader_closed_at orelse return false;
    const writer = writer_closed_at orelse return false;
    return reader < reader_deadline and reader < end and writer < end;
}

test "HCI overlap excludes completions after reset or on receiver timeout" {
    const deadline = 250_000;
    try std.testing.expect(!hci_retired_by_reset(null, deadline, 10, 100));
    try std.testing.expect(!hci_retired_by_reset(101, deadline, 10, 100));
    try std.testing.expect(!hci_retired_by_reset(80, deadline, 101, 100));
    try std.testing.expect(!hci_retired_by_reset(deadline, deadline, 10, deadline + 1));
    try std.testing.expect(!hci_retired_by_reset(80, deadline, 10, null));
    try std.testing.expect(hci_retired_by_reset(80, deadline, 10, 100));
}

pub const AdvertisingPause = struct {
    was_enabled: bool,

    pub fn verified(self: AdvertisingPause, enabled: bool, connected: bool) bool {
        return self.was_enabled and !enabled and !connected;
    }
};

test "advertising pause requires a live advertiser that actually goes idle" {
    const active: AdvertisingPause = .{ .was_enabled = true };
    try std.testing.expect(!active.verified(true, false));
    try std.testing.expect(!active.verified(false, true));
    try std.testing.expect(active.verified(false, false));
    const inactive: AdvertisingPause = .{ .was_enabled = false };
    try std.testing.expect(!inactive.verified(false, false));
}

// The DUT runs the workload on one task. Keep the innermost failed step
// until main can report it together with the returned error.
var failed_step: ?[]const u8 = null;

pub noinline fn mark_failure(function: []const u8) void {
    if (failed_step == null) failed_step = function;
}

pub fn clear_failure() void {
    failed_step = null;
}

pub fn report_failure(err: anyerror) void {
    std.log.err("COEX step={s} reason={t}", .{ failed_step orelse "run", err });
}

/// Keep the first receipt for each offered tag through later submissions.
pub const Receipt = struct { at: ?u64 };
pub const ProbeTerminal = union(enum) { receipt: Receipt, failure: NetworkFailure };

pub const NetworkFailure = enum(u8) {
    udp_echo_send = 1,
    ble_echo_write,
    ble_echo_overflow,
    ble_echo_disconnected,
    wifi_probe_expired,
    wifi_probe_arp_timeout,
    wifi_probe_vendor_timeout,
    wifi_probe_send_failed,
    wifi_probe_link_down,
    wifi_probe_admission,

    pub const wire_len = 5;

    pub fn encode(self: NetworkFailure, run: u8, seq: u8) [wire_len]u8 {
        return .{ 'C', '!', run, seq, @backingInt(self) };
    }

    pub fn decode(bytes: []const u8, link: Probe.Link) ?struct { tag: u16, cause: NetworkFailure } {
        if (bytes.len != wire_len or bytes[0] != 'C' or bytes[1] != '!') return null;
        const cause = std.enums.fromInt(NetworkFailure, bytes[4]) orelse return null;
        const source: Probe.Link = switch (cause) {
            .udp_echo_send => .wifi,
            .ble_echo_write, .ble_echo_overflow, .ble_echo_disconnected => .ble,
            else => return null,
        };
        if (link != source) return null;
        return .{ .tag = std.mem.readInt(u16, bytes[2..4], .big), .cause = cause };
    }
};

pub const Echo = struct {
    run: u8 = 0,
    offered: std.StaticBitSet(256) = .empty,
    seen: std.StaticBitSet(256) = .empty,
    timed: std.StaticBitSet(256) = .empty,
    received_us: [256]u64 = undefined,
    failures: [256]?NetworkFailure = @splat(null),

    pub fn start(self: *Echo, run: u8, seq: u8) void {
        if (self.run != run) self.* = .{ .run = run };
        self.offered.set(seq);
        self.seen.unset(seq);
        self.timed.unset(seq);
        self.failures[seq] = null;
    }

    pub fn record(self: *Echo, tag: u16, received_us: ?u64) void {
        const seq: u8 = @truncate(tag);
        if (self.run != tag >> 8 or !self.offered.isSet(seq) or self.seen.isSet(seq)) return;
        if (received_us) |at| {
            self.received_us[seq] = at;
            self.timed.set(seq);
        }
        self.seen.set(seq);
    }

    pub fn record_failure(self: *Echo, bytes: []const u8, link: Probe.Link) void {
        const evidence = NetworkFailure.decode(bytes, link) orelse return;
        self.note_failure(@truncate(evidence.tag >> 8), @truncate(evidence.tag), evidence.cause);
    }

    pub fn note_failure(self: *Echo, run: u8, seq: u8, cause: NetworkFailure) void {
        if (self.run != run or !self.offered.isSet(seq) or self.failures[seq] != null) return;
        self.failures[seq] = cause;
    }

    pub fn failure(self: *const Echo, run: u8, seq: u8) ?NetworkFailure {
        if (self.run != run) return null;
        return self.failures[seq];
    }

    pub fn completion(self: *const Echo, run: u8, seq: u8) ?Receipt {
        if (self.run != run or !self.seen.isSet(seq)) return null;
        return .{ .at = if (self.timed.isSet(seq)) self.received_us[seq] else null };
    }
};

test "queued Wi-Fi submission failures explain only their own offered tag" {
    var echo: Echo = .{};
    echo.start(3, 9);
    echo.note_failure(2, 9, .wifi_probe_expired);
    echo.note_failure(3, 8, .wifi_probe_arp_timeout);
    try std.testing.expect(echo.failure(3, 9) == null and echo.failure(3, 8) == null);
    echo.note_failure(3, 9, .wifi_probe_vendor_timeout);
    echo.note_failure(3, 9, .wifi_probe_link_down);
    try std.testing.expectEqual(.wifi_probe_vendor_timeout, echo.failure(3, 9).?);
    try std.testing.expect(NetworkFailure.decode(&NetworkFailure.wifi_probe_vendor_timeout.encode(3, 9), .wifi) == null);
    echo.start(4, 9);
    try std.testing.expect(echo.failure(4, 9) == null);
}

test "echo history keeps the first receipt across offers and clears reused tags" {
    var echo: Echo = .{};
    echo.start(3, 4);
    echo.start(3, 5);
    echo.record(0x0303, 150);
    echo.record(0x0404, 160);
    echo.record(0x0304, 199);
    echo.record(0x0304, 201);
    echo.record(0x0305, 301);
    try std.testing.expectEqual(@as(?u64, 199), echo.completion(3, 4).?.at);
    try std.testing.expectEqual(@as(?Receipt, null), echo.completion(3, 3));
    try std.testing.expectEqual(@as(?u64, null), echo_latency(200, echo.completion(3, 5).?.at.?, 300));
    echo.start(3, 4);
    try std.testing.expectEqual(@as(?Receipt, null), echo.completion(3, 4));
    echo.start(4, 5);
    try std.testing.expectEqual(@as(?Receipt, null), echo.completion(3, 5));
    try std.testing.expectEqual(@as(?Receipt, null), echo.completion(4, 5));
}

/// First timestamp for each link under one tagged offer.
pub const Probe = struct {
    sent: u64,
    ble_sent: ?u64 = null,
    wifi_sent: ?u64 = null,
    arrivals: [4]?u64 = @splat(null),
    confirmed: std.StaticBitSet(4) = .empty,
    unsent: std.StaticBitSet(4) = .empty,

    pub const Link = enum { tx, rx, ble, wifi };

    pub fn sent_for(self: Probe, link: Link) ?u64 {
        return switch (link) {
            .tx, .rx => self.sent,
            .ble => self.ble_sent,
            .wifi => self.wifi_sent,
        };
    }

    pub fn record(self: *Probe, link: Link, received: ?u64) void {
        const sent = self.sent_for(link) orelse return;
        const index = @backingInt(link);
        if (received) |at| {
            if (at < sent or (at - sent > observation_us and self.confirmed.isSet(index))) return;
            const previous = &self.arrivals[index];
            previous.* = @min(previous.* orelse at, at);
        }
        self.confirmed.set(index);
    }

    pub fn outcome(self: Probe, link: Link, late_after_us: u32) Outcome {
        const sent = self.sent_for(link) orelse return .lost;
        const index = @backingInt(link);
        const at = self.arrivals[index];
        if (at == null and self.confirmed.isSet(index)) return .{ .delivered = null };
        return classify(sent, at, late_after_us);
    }
};

test "probe history preserves first valid receipts by link" {
    var probe: Probe = .{ .sent = 100 };
    probe.record(.ble, 120);
    try std.testing.expectEqual(@as(?u64, null), probe.arrivals[@backingInt(Probe.Link.ble)]);
    probe.ble_sent = 110;
    probe.record(.ble, 109);
    probe.record(.ble, 120);
    probe.record(.rx, 160);
    probe.record(.rx, 119);
    probe.record(.rx, 99);
    try std.testing.expectEqual(@as(?u64, 119), probe.arrivals[@backingInt(Probe.Link.rx)]);
    try std.testing.expectEqual(@as(?u64, 120), probe.arrivals[@backingInt(Probe.Link.ble)]);
}

pub fn echo_latency(sent: u64, received: u64, cutoff: u64) ?u64 {
    if (received < sent or received >= cutoff) return null;
    return received - sent;
}

test "BLE echo credit follows the receive timestamp and excludes the cutoff" {
    try std.testing.expectEqual(@as(?u64, null), echo_latency(100, 99, 200));
    try std.testing.expectEqual(@as(?u64, 0), echo_latency(100, 100, 200));
    try std.testing.expectEqual(@as(?u64, 99), echo_latency(100, 199, 200));
    try std.testing.expectEqual(@as(?u64, null), echo_latency(100, 200, 200));
    try std.testing.expectEqual(@as(?u64, null), echo_latency(100, 201, 200));
}

/// A probe is observable for this long, independently of traffic cadence
/// and latency envelopes. The observation window includes its last tick.
pub const observation_us = 1_000_000;

pub const Outcome = union(enum) {
    delivered: ?u32,
    late: u32,
    lost,
};

pub fn classify(sent: u64, arrival: ?u64, late_after_us: u32) Outcome {
    const received = arrival orelse return .lost;
    if (received < sent or received - sent > observation_us) return .lost;
    const latency: u32 = @intCast(received - sent);
    return if (latency <= late_after_us) .{ .delivered = latency } else .{ .late = latency };
}

pub fn in_service_window(at: u64, start: u64, end: u64) bool {
    return at >= start and at < end;
}

/// Only timestamps inside the scored interval contribute to service.
pub fn service_gap(arrivals: []u64, start: u64, end: u64) u64 {
    std.sort.heap(u64, arrivals, {}, std.sort.asc(u64));
    var last = start;
    var gap: u64 = 0;
    for (arrivals) |at| {
        if (!in_service_window(at, start, end)) continue;
        gap = @max(gap, at - last);
        last = at;
    }
    return @max(gap, end - last);
}

test "confirmed delivery without timing and post-close receipt do not fabricate service" {
    var probe: Probe = .{ .sent = 10 };
    probe.record(.tx, null);
    try std.testing.expectEqual(Outcome{ .delivered = null }, probe.outcome(.tx, 100));
    var echo: Echo = .{};
    echo.start(1, 2);
    echo.record(0x0102, null);
    try std.testing.expectEqual(Receipt{ .at = null }, echo.completion(1, 2).?);
    var arrivals = [_]u64{ 150, 2 };
    try std.testing.expectEqual(@as(u64, 100), service_gap(&arrivals, 10, 110));
    probe.record(.tx, 150);
    try std.testing.expectEqual(Outcome{ .late = 140 }, probe.outcome(.tx, 100));
}

pub const Latency = struct {
    median: ?u32 = null,
    p95: ?u32 = null,
    max: ?u32 = null,

    pub fn measure(samples: []u32) Latency {
        if (samples.len == 0) return .{};
        std.sort.heap(u32, samples, {}, std.sort.asc(u32));
        const middle = samples.len / 2;
        return .{
            .median = (samples[(samples.len - 1) / 2] + samples[middle]) / 2,
            .p95 = samples[(samples.len * 95 + 99) / 100 - 1],
            .max = samples[samples.len - 1],
        };
    }
};

pub const Totals = struct {
    // The workload reserves a unique byte-sized sequence for each offer.
    samples: [256]u32 = undefined,
    received: usize = 0,
    late: usize = 0,
    timing_unknown: usize = 0,
    lost: usize = 0,

    pub fn record(self: *Totals, outcome: Outcome) void {
        const latency: ?u32 = switch (outcome) {
            .lost => {
                self.lost += 1;
                return;
            },
            .delivered => |latency| latency,
            .late => |latency| late: {
                self.late += 1;
                break :late latency;
            },
        };
        if (latency) |us| {
            self.samples[self.received - self.timing_unknown] = us;
        } else self.timing_unknown += 1;
        self.received += 1;
    }

    pub const format = "COEX summary image={s} isolation={s} order={s} first_154={} run={d} link={s} offered={d} received={d} late={d} lost={d} timing_unknown={d} delivery_pct={d}.{d:0>2} late_pct={d}.{d:0>2} lost_pct={d}.{d:0>2} median_us={?d} p95_us={?d} max_us={?d}";

    fn percent(count: usize, offered: usize) usize {
        return if (offered == 0) 0 else (10_000 * count + offered / 2) / offered;
    }

    const Summary = struct { []const u8, []const u8, []const u8, bool, u8, []const u8, usize, usize, usize, usize, usize, usize, usize, usize, usize, usize, usize, ?u32, ?u32, ?u32 };

    pub fn summary_args(self: *Totals, image: []const u8, isolation: []const u8, order: []const u8, first_154: bool, run: u8, link: []const u8) Summary {
        const offered = self.received + self.lost;
        const delivery_pct = percent(self.received, offered);
        const late_pct = percent(self.late, offered);
        const lost_pct = percent(self.lost, offered);
        const latency = Latency.measure(self.samples[0 .. self.received - self.timing_unknown]);
        return .{ image, isolation, order, first_154, run, link, offered, self.received, self.late, self.lost, self.timing_unknown, delivery_pct / 100, delivery_pct % 100, late_pct / 100, late_pct % 100, lost_pct / 100, lost_pct % 100, latency.median, latency.p95, latency.max };
    }
};

test "probe classification uses observation and latency boundaries independently" {
    try std.testing.expectEqual(Outcome{ .delivered = 100 }, classify(20, 120, 100));
    try std.testing.expectEqual(Outcome{ .late = 101 }, classify(20, 121, 100));
    try std.testing.expectEqual(Outcome{ .late = observation_us }, classify(20, 20 + observation_us, 100));
    try std.testing.expectEqual(Outcome.lost, classify(20, 21 + observation_us, 100));
    try std.testing.expectEqual(Outcome.lost, classify(20, 19, 100));
    try std.testing.expectEqual(Outcome.lost, classify(20, null, 100));
}

test "characterization summary includes eventual delivery and all received latencies" {
    var totals: Totals = .{};
    totals.record(.{ .late = 980 });
    totals.record(.lost);
    totals.record(.{ .delivered = 20 });
    totals.record(.{ .delivered = null });
    var buffer: [400]u8 = undefined;
    try std.testing.expectEqualStrings(
        "COEX summary image=triple isolation=contended order=zwb first_154=false run=11 link=ble_echo offered=4 received=3 late=1 lost=1 timing_unknown=1 delivery_pct=75.00 late_pct=25.00 lost_pct=25.00 median_us=500 p95_us=980 max_us=980",
        try std.fmt.bufPrint(&buffer, Totals.format, totals.summary_args("triple", "contended", "zwb", false, 11, "ble_echo")),
    );
    try std.testing.expectEqual(Latency{}, Latency.measure(&.{}));
    var unstarted: Totals = .{};
    const summary = try std.fmt.bufPrint(&buffer, Totals.format, unstarted.summary_args("triple", "contended", "zwb", false, 11, "wifi_udp_echo"));
    try std.testing.expect(std.mem.indexOf(u8, summary, "link=wifi_udp_echo offered=0 received=0 late=0 lost=0") != null);
}

pub const Limits = struct {
    gap_us: u32,
    max_us: u32,

    pub fn score(self: Limits, progress: usize, timing_unknown: usize, gap: u64, latency: Latency) error{ MissingLatencyEvidence, OutsideLinkBounds }!void {
        return score_interval(progress, timing_unknown, gap <= self.gap_us, (latency.max orelse 0) <= self.max_us);
    }
};

pub const ScoreError = error{ MissingLatencyEvidence, OutsideLinkBounds };

pub fn score_interval(progress: usize, timing_unknown: usize, gap_ok: bool, latency_ok: bool) ScoreError!void {
    if (timing_unknown != 0) return error.MissingLatencyEvidence;
    if (progress == 0 or !gap_ok or !latency_ok) return error.OutsideLinkBounds;
}

/// Negotiated limits take effect at the controller's reported HCI receipt
/// time. Keep the history while the connection's offers can still be scored.
pub const BleTiming = struct {
    const Change = struct { at: u64, limits: Limits };
    changes: [32]Change = undefined,
    count: usize = 0,
    complete: bool = true,

    pub fn record(self: *BleTiming, received_at: ?u64, limits: ?Limits) void {
        const timestamp = received_at orelse {
            self.complete = false;
            return;
        };
        const next = limits orelse {
            self.complete = false;
            return;
        };
        const items = self.changes[0..self.count];
        if (items.len != 0) {
            const last = &items[items.len - 1];
            if (timestamp < last.at) {
                self.complete = false;
                return;
            }
            if (std.meta.eql(last.limits, next)) return;
            if (timestamp == last.at) {
                last.limits = next;
                return;
            }
        }
        if (self.count == self.changes.len) {
            self.complete = false;
            return;
        }
        self.changes[self.count] = .{ .at = timestamp, .limits = next };
        self.count += 1;
    }

    pub fn at(self: *const BleTiming, timestamp: u64) ?Limits {
        if (!self.complete) return null;
        const items = self.changes[0..self.count];
        var i = items.len;
        while (i != 0) {
            i -= 1;
            if (items[i].at <= timestamp) return items[i].limits;
        }
        return null;
    }

    /// Arrivals are sorted and inside the scored window. A change does not
    /// reset time since the last receipt, and cannot repair a past violation.
    pub fn gap_passes(self: *const BleTiming, arrivals: []const u64, start: u64, end: u64) bool {
        var limits = self.at(start) orelse return false;
        const changes = self.changes[0..self.count];
        var i: usize = 0;
        while (i < changes.len and changes[i].at <= start) : (i += 1) {}
        var last = start;
        for (0..arrivals.len + 1) |edge| {
            const next = if (edge < arrivals.len) arrivals[edge] else end;
            while (i < changes.len and changes[i].at < next) : (i += 1) {
                const change = changes[i];
                if (change.at - last > limits.gap_us) return false;
                limits = change.limits;
            }
            if (next - last > limits.gap_us) return false;
            last = next;
        }
        return true;
    }
};

pub fn require_loss_cause(cause: ?[]const u8) error{UnexplainedLoss}!void {
    if (cause == null) return error.UnexplainedLoss;
}

// ESP-IDF v6.1.1 RF Coexistence, “Coexistence Period and Time Slice”.
// Priority slices (connected Wi-Fi/BLE example: 50/50, TBTT period >100 ms)
// provide no UDP delivery deadline. Use the application's observation window.
pub const wifi_limits: Limits = .{ .gap_us = observation_us, .max_us = observation_us };

pub const BleConnection = struct {
    interval_us: u32,
    peripheral_latency: u16,
    supervision_us: u32,

    // Bluetooth Core, Vol 6 Part B §§4.5.1–4.5.2 (unsubrated connection).
    // Budget both legs of an echo, with one peripheral attendance period
    // per leg. Allow retries up to that reserve before supervision expiry.
    pub fn limits(self: BleConnection) ?Limits {
        const echo_reserve = 2 * @as(u64, self.interval_us) * (@as(u32, self.peripheral_latency) + 1);
        if (echo_reserve == 0 or echo_reserve >= self.supervision_us) return null;
        const useful_us = self.supervision_us - @as(u32, @intCast(echo_reserve));
        return .{ .gap_us = useful_us, .max_us = @min(observation_us, useful_us) };
    }
};

// Bluetooth Core, Vol 6 Part B §§4.4.2.2.1, 4.4.3 and 4.4.4.
// Budget one advertising opportunity per primary channel, scaled by the
// scan duty cycle. This is a bench deadline under contention.
pub fn ble_discovery_us(advertising_us: u32, scan_interval_us: u32, scan_window_us: u32) u32 {
    const primary_channels = 3;
    const adv_delay_max_us = 10_000;
    const scan_slots = (scan_interval_us + scan_window_us - 1) / scan_window_us;
    return primary_channels * scan_slots * (advertising_us + adv_delay_max_us + scan_interval_us);
}

// IEEE Std 802.15.4-2020, MAC PIB (macAckWaitDuration, macMaxFrameRetries,
// macMaxCSMABackoffs) and unslotted CSMA-CA. The workload observes individual
// grant outcomes, so it uses one attempt, with no MAC retry or CCA retry.
pub const mac_frame_retries = 0;
pub const mac_csma_backoffs = 0;
pub const mac_turnaround_guard_us = 2_000;
const mac_symbol_us = 16; // 2.4 GHz O-QPSK PHY
const mac_ack_wait_symbols = 54;
const mac_backoff_symbols = 20;
// macMinBE=3, macMaxBE=5. The initial CCA also incurs random backoff.
fn mac_attempt_us(comptime backoffs: u8) u32 {
    var csma_symbols: u32 = 0;
    for (0..1 + @as(u32, backoffs)) |nb| {
        const be: u5 = @intCast(@min(3 + nb, 5));
        csma_symbols += ((@as(u32, 1) << be) - 1) * mac_backoff_symbols + 8; // aCCATime
    }
    const max_frame_symbols = (6 + 127) * 2; // SHR + PHR + maximum PSDU
    return (csma_symbols + max_frame_symbols + mac_ack_wait_symbols) * mac_symbol_us;
}

// Coexistence grant is priority-based, so the bench bounds software
// admission separately and records grant denial as a terminal cause.
pub const mac_admission_us = 10_000;
pub const mac_tx_settle_us = mac_admission_us + (1 + mac_frame_retries) * mac_attempt_us(mac_csma_backoffs);
pub const mac_peer_admission_us = 30_000;
pub const mac_tx_limits: Limits = .{ .gap_us = observation_us, .max_us = mac_admission_us + mac_tx_settle_us };
pub const mac_echo_us = mac_turnaround_guard_us + mac_peer_admission_us + mac_tx_settle_us;
pub const mac_rx_limits: Limits = .{
    .gap_us = observation_us,
    .max_us = mac_tx_limits.max_us + mac_echo_us,
};

pub const WifiStartup = struct {
    pub const Stage = enum { scan, association, dhcp };

    // ESP-IDF v6.1.1 OpenThread child_supervision.h. Reserve the parent
    // supervision interval from the child's check timeout. This bounds a
    // startup service gap. Arbiter waits during startup are covered by the
    // offer observation window.
    const mac_service_gap_us = (190 - 129) * 1_000_000;

    pub const mac_limits: Limits = .{ .gap_us = mac_service_gap_us, .max_us = observation_us };

    // ESP-IDF v6.1.1 esp_wifi.h, esp_wifi_set_scan_parameters defaults.
    // Cover all 14 possible 2.4 GHz channels at the larger passive dwell
    // (360 ms rather than 120 ms active), plus 30 ms home-channel dwell.
    const scan_us = 14 * (360 + 30) * 1000;
    // Pinned C6 libnet80211.a, ieee80211_sta_new_state (1 s each for auth
    // and assoc) and cnx_sta_associated (10 s for the WPA-Personal handshake).
    // The connect call starts its own scan.
    const association_us = scan_us + (1 + 1 + 10) * 1_000_000;
    // lwIP 2.2.1 dhcp_discover/dhcp_select and DHCP_FINE_TIMER_MSECS.
    // RFC 2131 §4.1 describes backoff. Allow the first 2 s response slot in
    // each phase plus the 4 s response slot for one retransmission. Include
    // RFC 5227 ACD (lwIP PROBE_WAIT, PROBE_NUM, PROBE_MAX, ANNOUNCE_WAIT,
    // ANNOUNCE_NUM and ANNOUNCE_INTERVAL) through the second announcement.
    const dhcp_exchange_us = (2 + 2 + 4 + 1 + (3 - 1) * 2 + 2 + (2 - 1) * 2) * 1_000_000;

    pub fn limit_us(stage: Stage, dhcp_fine_timer_ms: u32) u32 {
        return switch (stage) {
            .scan => scan_us,
            .association => association_us,
            .dhcp => dhcp_exchange_us + (dhcp_fine_timer_ms + 100) * 1000,
        };
    }

    // Bench allowance for foreground polling lateness between eligible offers.
    const poll_allowance_us = 25_000;
    pub const offer_period_us = mac_rx_limits.gap_us - mac_rx_limits.max_us - poll_allowance_us;

    pub fn offer_capacity(stage_limit_us: u32) u8 {
        // The earliest schedule starts at zero and offers once per period until the cutoff.
        return @intCast(1 + (stage_limit_us - 1) / offer_period_us);
    }
};

test "Wi-Fi startup allows arbiter wait within the offer observation window" {
    const limits = WifiStartup.mac_limits;
    try std.testing.expectEqual(observation_us, limits.max_us);
    const slow_ack: Latency = .{ .max = mac_tx_limits.max_us + 1 };
    try std.testing.expectError(error.OutsideLinkBounds, mac_tx_limits.score(1, 0, 50_000, slow_ack));
    try limits.score(1, 0, 50_000, slow_ack);
    try std.testing.expectError(error.OutsideLinkBounds, limits.score(1, 0, 50_000, .{ .max = observation_us + 1 }));
    const latency: Latency = .{ .max = limits.max_us };
    try limits.score(1, 0, 4_510_000, latency);
    try limits.score(1, 0, 61_000_000, latency);
    try std.testing.expectError(error.OutsideLinkBounds, limits.score(1, 0, 61_000_001, latency));
    try std.testing.expectError(error.OutsideLinkBounds, limits.score(0, 0, 1, .{}));
}

test "Wi-Fi startup probe capacity and cadence cover the receipt gap through each cutoff" {
    for (std.enums.values(WifiStartup.Stage)) |stage| {
        const cutoff = WifiStartup.limit_us(stage, 500); // lwIP DHCP_FINE_TIMER_MSECS
        const capacity = WifiStartup.offer_capacity(cutoff);
        var arrivals: [32]u64 = undefined;
        // Earliest offers and receipts stress the cutoff edge. Alternating
        // instant and maximum-latency receipts stress the interior gap.
        for ([_]u32{ 0, WifiStartup.poll_allowance_us, WifiStartup.poll_allowance_us + 1 }) |poll_late| {
            var sent: u64 = poll_late;
            var count: usize = 0;
            var latency: Latency = .{};
            for (0..capacity) |index| {
                if (sent >= cutoff) break;
                const delay = if (poll_late != 0 and index % 2 == 0) mac_rx_limits.max_us else 0;
                latency.max = @max(latency.max orelse 0, delay);
                const received = sent + delay;
                if (in_service_window(received, 0, cutoff)) {
                    arrivals[count] = received;
                    count += 1;
                }
                sent += WifiStartup.offer_period_us + poll_late;
            }
            const gap = service_gap(arrivals[0..count], 0, cutoff);
            const score = mac_rx_limits.score(count, 0, gap, latency);
            if (poll_late > WifiStartup.poll_allowance_us) {
                try std.testing.expectError(error.OutsideLinkBounds, score);
            } else {
                try score;
            }
        }
    }
}

pub fn timer_stop_observed(armed: bool, clean: bool, after_enable: u32, after_cancel: u32) bool {
    return armed and clean and after_enable & 1 == 0 and after_cancel & 3 == 0;
}

test "timer stop requires an enabled producer and fails for a no-op" {
    try std.testing.expect(!timer_stop_observed(false, true, 0, 0));
    try std.testing.expect(!timer_stop_observed(true, true, 1, 0));
    try std.testing.expect(!timer_stop_observed(true, true, 0, 2));
    try std.testing.expect(!timer_stop_observed(true, false, 0, 0));
    try std.testing.expect(timer_stop_observed(true, true, 0, 0));
}

/// An independent check on the probe identity lets a completed DMA with a
/// rejected MAC FCS identify its sequence without crediting delivery.
pub const ScoredFrame = struct {
    const body_len = 11;
    pub const wire_len = body_len + 4;

    pub fn encode(body: [body_len]u8) [wire_len]u8 {
        var bytes: [wire_len]u8 = undefined;
        bytes[0..body_len].* = body;
        std.mem.writeInt(u32, bytes[body_len..][0..4], std.hash.Crc32.hash(&body), .little);
        return bytes;
    }

    pub fn valid(bytes: []const u8) bool {
        return bytes.len == wire_len and
            std.mem.readInt(u32, bytes[body_len..][0..4], .little) == std.hash.Crc32.hash(bytes[0..body_len]);
    }
};

pub const wifi_startup_offer_count = 2;

pub fn wifi_startup_progress_end(first_offer: u64, interval_end: u64) u64 {
    // The startup service window is independent of the first steady offer.
    return @min(interval_end, first_offer + observation_us);
}

test "startup echo progress can arrive after the steady cohort begins" {
    const first_offer = 17_519_115;
    const first_echo = 17_801_456;
    const steady_start = 17_719_330;
    const end = wifi_startup_progress_end(first_offer, 19_900_000);
    try std.testing.expect(first_echo >= steady_start);
    try std.testing.expect(in_service_window(first_echo, first_offer, end));
    try std.testing.expect(in_service_window(first_offer + observation_us - 1, first_offer, end));
    try std.testing.expect(!in_service_window(end, first_offer, end));
}

pub fn wifi_startup_stage(interval: u8, offer_index: usize) ?u8 {
    if (offer_index >= wifi_startup_offer_count) return null;
    return switch (interval) {
        0 => 0,
        2 => 1,
        else => null,
    };
}

test "the first two Wi-Fi offers are scored as startup at cold start and rejoin" {
    try std.testing.expectEqual(@as(?u8, 0), wifi_startup_stage(0, 0));
    try std.testing.expectEqual(@as(?u8, 0), wifi_startup_stage(0, 1));
    try std.testing.expectEqual(@as(?u8, 1), wifi_startup_stage(2, 0));
    try std.testing.expectEqual(null, wifi_startup_stage(0, 2));
    try std.testing.expectEqual(null, wifi_startup_stage(5, 0));
}

pub fn require_survivor_progress(deliveries: usize) error{NoSurvivorProgress}!void {
    if (deliveries == 0) return error.NoSurvivorProgress;
}

test "characterization survivor requires a delivery independently of the envelope" {
    try std.testing.expectError(error.NoSurvivorProgress, require_survivor_progress(0));
    try require_survivor_progress(1);
}

pub const PeerLedger = struct {
    run: u8 = 0,
    received: std.StaticBitSet(256) = .empty,
    echoed: std.StaticBitSet(256) = .empty,
    losses: PeerLossEvidence = .{},

    /// Only an acknowledged ready frame begins a session. The peer polls
    /// the ready frame before subsequent requests from that sender.
    pub fn begin(self: *PeerLedger, run: u8) void {
        if (run != 0) self.* = .{ .run = run, .losses = .{ .complete = true } };
    }

    pub fn sequence(self: *const PeerLedger, bytes: []const u8, crc_verified: bool) ?u8 {
        if (self.run == 0 or bytes.len < 10 or bytes[7] != 1 or bytes[8] != 0) return null;
        if (crc_verified and bytes.len == 10 and bytes[9] == 4) return bytes[2];
        if (ScoredFrame.valid(bytes) and bytes[9] == 'Q' and bytes[10] == self.run) return bytes[2];
        return null;
    }
};

test "peer ledger requires ready and leaves scored entries intact across mismatched traffic" {
    const probe = ScoredFrame.encode(.{ 0x61, 0x88, 7, 0x34, 0x12, 3, 0, 1, 0, 'Q', 9 });
    var ledger: PeerLedger = .{};
    try std.testing.expectEqual(null, ledger.sequence(&probe, true));
    ledger.begin(9);
    try std.testing.expectEqual(@as(?u8, 7), ledger.sequence(&probe, true));
    ledger.received.set(7);
    ledger.losses.record(.data_crc, 8);
    const wrong_run = ScoredFrame.encode(.{ 0x61, 0x88, 7, 0x34, 0x12, 3, 0, 1, 0, 'Q', 10 });
    try std.testing.expectEqual(null, ledger.sequence(&wrong_run, true));
    try std.testing.expect(ledger.received.isSet(7));
    try std.testing.expectEqual(PeerLossEvidence.Cause.data_crc, ledger.losses.get(8).?);
    try std.testing.expectEqual(@as(?u8, 7), ledger.sequence(&probe, false));
    var bad_probe = probe;
    bad_probe[2] ^= 1;
    try std.testing.expectEqual(null, ledger.sequence(&bad_probe, false));
    try std.testing.expectEqual(null, ledger.sequence(&.{ 0x63, 0x88, 7, 0x34, 0x12, 3, 0, 1, 0, 4 }, false));
    ledger.begin(9);
    try std.testing.expect(!ledger.received.isSet(7));
    try std.testing.expectEqual(null, ledger.losses.get(8));
}

/// Matched peer failures live in the run's byte-sized sequence space.
pub const PeerLossEvidence = struct {
    pub const response_marker: u8 = 'L';
    pub const Cause = enum(u3) {
        own_ack_interrupted = 1,
        echo_no_ack,
        data_coex,
        response_suppressed,
        echo_tx_coex,
        data_crc,
        echo_admission_busy,

        pub fn explains(self: Cause, link: Probe.Link) bool {
            return link == .rx or switch (self) {
                .own_ack_interrupted, .data_coex, .data_crc => link == .tx,
                else => false,
            };
        }

        pub fn is_coex(self: Cause) bool {
            return self == .data_coex or self == .echo_tx_coex;
        }
    };
    // Each page covers 128 sequences. The first three planes encode a
    // failure cause. The last plane records a valid request before local ACK.
    pub const first_request_seq: u8 = 0xfd;
    pub const Page = u1;
    const plane_len = 16;
    pub const WirePage = [4 * plane_len]u8;
    pages: [2]WirePage = @splat(@splat(0)),
    complete: bool = false,

    pub fn confirms_unobserved(self: *const PeerLossEvidence, seq: u8) bool {
        return self.complete and !self.observed(seq);
    }

    pub fn observe(self: *PeerLossEvidence, seq: u8) void {
        self.pages[page(seq)][index(3, seq)] |= mask(seq);
    }

    pub fn observed(self: *const PeerLossEvidence, seq: u8) bool {
        return self.pages[page(seq)][index(3, seq)] & mask(seq) != 0;
    }

    pub fn record(self: *PeerLossEvidence, cause: Cause, seq: u8) void {
        if (self.get(seq) != null) return;
        const bits = @backingInt(cause);
        for (0..3) |plane| {
            if (bits & (@as(u3, 1) << @as(u2, @intCast(plane))) != 0)
                self.pages[page(seq)][index(plane, seq)] |= mask(seq);
        }
    }

    pub fn get(self: *const PeerLossEvidence, seq: u8) ?Cause {
        var bits: u3 = 0;
        for (0..3) |plane| {
            if (self.pages[page(seq)][index(plane, seq)] & mask(seq) != 0)
                bits |= @as(u3, 1) << @as(u2, @intCast(plane));
        }
        return std.enums.fromInt(Cause, bits);
    }

    fn page(seq: u8) Page {
        return @intCast(seq >> 7);
    }

    fn index(plane: usize, seq: u8) usize {
        return plane * plane_len + (seq & 0x7f) / 8;
    }

    fn mask(seq: u8) u8 {
        return @as(u8, 1) << @as(u3, @truncate(seq));
    }
};

test "peer loss evidence preserves concrete reasons and matches the direction" {
    var evidence: PeerLossEvidence = .{};
    for (std.enums.values(PeerLossEvidence.Cause), 0..) |cause, index| {
        const seq: u8 = @intCast(255 - index);
        evidence.record(cause, seq);
        try std.testing.expectEqual(cause, evidence.get(seq).?);
        try std.testing.expect(cause.explains(.rx));
    }
    try std.testing.expect(evidence.get(255).?.explains(.tx));
    try std.testing.expect(!evidence.get(251).?.explains(.tx));
    try std.testing.expectEqual(.echo_no_ack, evidence.get(254).?);
    try std.testing.expect(!evidence.get(254).?.explains(.tx));
    try std.testing.expectEqual(null, evidence.get(0));
}

test "peer request observations stay distinct across summary pages and loss planes" {
    var evidence: PeerLossEvidence = .{};
    evidence.observe(114);
    evidence.record(.own_ack_interrupted, 114);
    evidence.record(.echo_no_ack, 242);
    try std.testing.expect(evidence.observed(114));
    try std.testing.expect(!evidence.observed(242));
    try std.testing.expectEqual(.own_ack_interrupted, evidence.get(114).?);
    try std.testing.expectEqual(.echo_no_ack, evidence.get(242).?);
    evidence.observe(242);
    try std.testing.expect(evidence.observed(242));
    try std.testing.expectEqual(.echo_no_ack, evidence.get(242).?);
}

test "an observation gap prevents a peer summary from confirming absence" {
    var ledger: PeerLedger = .{};
    try std.testing.expect(!ledger.losses.confirms_unobserved(114));
    ledger.begin(12);
    try std.testing.expect(ledger.losses.confirms_unobserved(114));
    ledger.losses.observe(115);
    try std.testing.expect(!ledger.losses.confirms_unobserved(115));
    ledger.losses.complete = false;
    try std.testing.expect(!ledger.losses.confirms_unobserved(114));
    try std.testing.expect(ledger.losses.observed(115));
}

test "remote echo evidence requires a supported cause, protocol, run and offered sequence" {
    var echo: Echo = .{};
    echo.start(3, 4);
    echo.record_failure(&NetworkFailure.udp_echo_send.encode(3, 4), .ble);
    echo.record_failure(&NetworkFailure.ble_echo_write.encode(4, 4), .ble);
    echo.record_failure(&NetworkFailure.ble_echo_overflow.encode(3, 5), .ble);
    try std.testing.expectEqual(null, echo.failure(3, 4));
    echo.record_failure(&NetworkFailure.ble_echo_disconnected.encode(3, 4), .ble);
    try std.testing.expectEqual(NetworkFailure.ble_echo_disconnected, echo.failure(3, 4).?);
    echo.record(0x0304, 100);
    try std.testing.expectEqual(@as(?u64, 100), echo.completion(3, 4).?.at);
    echo.start(4, 4);
    try std.testing.expectEqual(null, echo.failure(4, 4));
}

pub const Endpoint = struct {
    ip: [4]u8,
    port: u16,

    pub fn parse(text: []const u8) error{InvalidEndpoint}!Endpoint {
        var endpoint = std.mem.splitScalar(u8, text, ':');
        var address = std.mem.splitScalar(u8, endpoint.next() orelse return error.InvalidEndpoint, '.');
        var ipv4: [4]u8 = undefined;
        for (&ipv4) |*octet| {
            octet.* = std.fmt.parseUnsigned(u8, address.next() orelse return error.InvalidEndpoint, 10) catch return error.InvalidEndpoint;
        }
        const port = std.fmt.parseUnsigned(u16, endpoint.next() orelse return error.InvalidEndpoint, 10) catch return error.InvalidEndpoint;
        if (address.next() != null or endpoint.next() != null or port == 0) return error.InvalidEndpoint;
        return .{ .ip = ipv4, .port = port };
    }
};

pub fn meets_deadline(start: u64, completion: ?u64, limit_us: u64) bool {
    const end = completion orelse return false;
    return end >= start and end - start <= limit_us;
}

test "protocol limits require progress, timed delivery and a cause for each loss" {
    const testing = std.testing;
    const ble = (BleConnection{ .interval_us = 50_000, .peripheral_latency = 1, .supervision_us = 2_560_000 }).limits().?;
    try testing.expectEqual(2_360_000, ble.gap_us);
    try testing.expectEqual(1_020_000, ble_discovery_us(100_000, 60_000, 30_000));
    try testing.expect((BleConnection{ .interval_us = 50_000, .peripheral_latency = 1, .supervision_us = 200_000 }).limits() == null);
    for ([_]Limits{ wifi_limits, ble, mac_tx_limits, mac_rx_limits }) |limits| {
        const latency: Latency = .{ .max = limits.max_us };
        try limits.score(1, 0, limits.gap_us, latency);
        try require_loss_cause("tx_coex");
        try testing.expectError(error.UnexplainedLoss, require_loss_cause(null));
        try testing.expectError(error.OutsideLinkBounds, limits.score(0, 0, 0, .{}));
        try testing.expectError(error.OutsideLinkBounds, limits.score(1, 0, limits.gap_us + 1, latency));
        try testing.expectError(error.OutsideLinkBounds, limits.score(1, 0, 0, .{ .max = limits.max_us + 1 }));
        try testing.expectError(error.MissingLatencyEvidence, limits.score(1, 1, 0, latency));
    }
}

test "BLE parameter updates apply prospectively to offers and service gaps" {
    const short: Limits = .{ .gap_us = 10, .max_us = 5 };
    const long: Limits = .{ .gap_us = 100, .max_us = 50 };
    var timing: BleTiming = .{};
    timing.record(10, short);
    timing.record(25, long);
    try std.testing.expectEqual(short, timing.at(24).?);
    try std.testing.expectEqual(long, timing.at(25).?);
    try std.testing.expect(!timing.gap_passes(&.{30}, 10, 31));
    try std.testing.expect(timing.gap_passes(&.{ 19, 30 }, 10, 31));

    timing.record(50, short);
    try std.testing.expect(timing.gap_passes(&.{ 45, 54 }, 30, 60));
    try std.testing.expect(!timing.gap_passes(&.{54}, 30, 60));
}

test "post-close receipts retain delivery and latency but cannot earn progress" {
    const arrival = 120;
    const outcome = classify(100, arrival, wifi_limits.max_us);
    try std.testing.expectEqual(Outcome{ .delivered = 20 }, outcome);
    try std.testing.expect(!in_service_window(arrival, 100, 120));
    try std.testing.expectError(error.OutsideLinkBounds, score_interval(0, 0, true, true));
}

test "Wi-Fi deadlines score scan association and DHCP independently" {
    const deadlines = [_]u64{ 100, 150, 200 };
    for (deadlines, 0..) |limit, failing_stage| {
        for (deadlines, 0..) |other, stage|
            try std.testing.expectEqual(stage != failing_stage, meets_deadline(42, 42 + other + @intFromBool(stage == failing_stage), other));
        try std.testing.expect(!meets_deadline(42, null, limit));
    }
}

test {
    _ = @import("coex_control.zig");
}

/// In-call progress requires a vendor submission during the call and an
/// on-time receipt. Restart continuity accounts for the offers pending at
/// entry, and separately requires a new post-rearm echo.
pub const ResetTrafficWindow = struct {
    start: u64,
    mode: Mode = .in_call,
    end: ?u64 = null,
    rx_ready: ?u64 = null,
    matched: u32 = 0,
    submitted: u32 = 0,
    first_submission: ?u64 = null,
    fresh_matched: u32 = 0,
    retained_pending: usize = 0,
    retained_matched: u32 = 0,
    retained_caused: u32 = 0,
    retained_unknown: u32 = 0,
    latest: ?u64 = null,
    entry_recent: bool = true,

    pub const Mode = enum { in_call, continuity };
    pub const Offer = struct { sent: u64, submitted: ?u64 = null, run: u8 = 0 };
    pub const Result = union(enum) { receipt, failure: NetworkFailure, unexplained };

    pub fn begin(start: u64, latest: ?u64, max_age: u64) ResetTrafficWindow {
        return .{
            .start = start,
            .latest = latest,
            .entry_recent = if (latest) |at| meets_deadline(at, start, max_age) else false,
        };
    }

    pub fn passed(self: ResetTrafficWindow) bool {
        return switch (self.mode) {
            .in_call => self.matched != 0 and (self.end == null or self.fresh_matched != 0),
            .continuity => self.retained_pending == 0 and self.retained_unknown == 0 and self.fresh_matched != 0,
        };
    }

    pub fn submitted_in_window(self: ResetTrafficWindow, at: u64) bool {
        return at >= self.start and (self.end == null or at < self.end.?);
    }

    /// A pending offer keeps its original send time and observation deadline.
    pub fn poll(self: *ResetTrafficWindow, offer: Offer, terminal: ?ProbeTerminal, sampled_at: u64, retained: bool) ?Result {
        const result: Result = result: {
            const observed = terminal orelse {
                if (sampled_at -| offer.sent <= observation_us) return null;
                break :result .unexplained;
            };
            const at = switch (observed) {
                .failure => |cause| break :result .{ .failure = cause },
                .receipt => |receipt| receipt.at orelse break :result .unexplained,
            };
            if (at >= sampled_at) return null;
            const submitted = offer.submitted orelse break :result .unexplained;
            if (submitted < offer.sent or at < submitted or at - offer.sent > observation_us) break :result .unexplained;
            self.latest = @max(self.latest orelse at, at);
            if (self.submitted_in_window(submitted)) self.matched += 1;
            if (self.rx_ready) |ready| {
                if (!retained and offer.sent >= ready and at - ready <= observation_us) self.fresh_matched += 1;
            }
            break :result .receipt;
        };
        if (retained) {
            self.retained_pending -= 1;
            switch (result) {
                .receipt => self.retained_matched += 1,
                .failure => self.retained_caused += 1,
                .unexplained => self.retained_unknown += 1,
            }
        }
        return result;
    }
};

test "restart continuity accounts for all pending offers and requires a distinct fresh echo" {
    const testing = std.testing;
    var window: ResetTrafficWindow = .{ .start = 100, .mode = .continuity, .end = 200, .rx_ready = 230, .retained_pending = 2 };
    try testing.expect(window.poll(.{ .sent = 231, .submitted = 235 }, .{ .receipt = .{ .at = 241 } }, 250, false) != null);
    try testing.expect(!window.passed());
    try testing.expect(window.poll(.{ .sent = 80, .submitted = 95 }, .{ .receipt = .{ .at = 220 } }, 250, true) != null);
    try testing.expect(!window.passed());
    const retained: ResetTrafficWindow.Offer = .{ .sent = 90, .submitted = 95 };
    var lost = window;
    try testing.expect(lost.poll(retained, null, 91 + observation_us, true).? == .unexplained);
    try testing.expect(!lost.passed());
    try testing.expect(window.poll(retained, .{ .failure = .udp_echo_send }, 250, true).? == .failure);
    try testing.expect(window.passed());
    var late: ResetTrafficWindow = .{ .start = 100, .mode = .continuity, .retained_pending = 1 };
    try testing.expect(late.poll(retained, .{ .receipt = .{ .at = 91 + observation_us } }, 92 + observation_us, true).? == .unexplained);
    try testing.expectEqual(0, late.retained_matched);
    try testing.expectEqual(1, late.retained_unknown);
}

test "reset checks entry freshness separately from in-call progress" {
    const testing = std.testing;
    const start = 2 * observation_us;
    const healthy = ResetTrafficWindow.begin(start, start - 6_000, observation_us);
    try testing.expect(healthy.entry_recent);
    try testing.expect(!healthy.passed());
    try testing.expect(ResetTrafficWindow.begin(start, start - observation_us, observation_us).entry_recent);
    try testing.expect(!ResetTrafficWindow.begin(start, start - observation_us - 1, observation_us).entry_recent);
}

test "reset progress requires in-call vendor submission and an on-time echo" {
    const testing = std.testing;
    var window: ResetTrafficWindow = .{ .start = 100, .end = 200, .rx_ready = 230 };
    try testing.expect(window.poll(.{ .sent = 150 }, .{ .receipt = .{ .at = 170 } }, 250, false) != null);
    try testing.expect(window.poll(.{ .sent = 90, .submitted = 99 }, .{ .receipt = .{ .at = 130 } }, 250, false) != null);
    try testing.expect(window.poll(.{ .sent = 150, .submitted = 200 }, .{ .receipt = .{ .at = 201 } }, 250, false) != null);
    try testing.expect(window.poll(.{ .sent = 150, .submitted = 201 }, .{ .receipt = .{ .at = 220 } }, 250, false) != null);
    try testing.expect(window.poll(.{ .sent = 231, .submitted = 235 }, .{ .receipt = .{ .at = 241 } }, 250, false) != null);
    try testing.expectEqual(0, window.matched);
    try testing.expectEqual(1, window.fresh_matched);
    try testing.expect(!window.passed());
    // Queue insertion can precede the call. It is the vendor submission that matters.
    try testing.expect(window.poll(.{ .sent = 99, .submitted = 110 }, .{ .receipt = .{ .at = 210 } }, 250, false) != null);
    try testing.expect(window.passed());
}

test "reset traffic retires losses and preserves the original observation cutoff" {
    const testing = std.testing;
    var window: ResetTrafficWindow = .{ .start = 100 };
    const offer: ResetTrafficWindow.Offer = .{ .sent = 110, .submitted = 120 };
    try testing.expectEqual(null, window.poll(offer, null, 110 + observation_us, false));
    try testing.expect(window.poll(offer, null, 111 + observation_us, false).? == .unexplained);
    try testing.expectEqual(ResetTrafficWindow.Result{ .failure = .wifi_probe_vendor_timeout }, window.poll(offer, .{ .failure = .wifi_probe_vendor_timeout }, 130, false).?);
    try testing.expectEqual(null, window.poll(offer, .{ .receipt = .{ .at = 130 } }, 130, false));
    try testing.expect(window.poll(offer, .{ .receipt = .{ .at = 111 + observation_us } }, 112 + observation_us, false).? == .unexplained);
    try testing.expect(!window.passed());
}
