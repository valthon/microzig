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
    /// Openings that have to end before the one that stays. An ESP32-H2 borrows
    /// the shared clocks once in a boot, to select the BLE timer's source.
    borrows: u8 = 0,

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
            if (self.gate == .opened and self.borrows != 0) {
                self.borrows -= 1;
                self.gate = .unobserved;
                return;
            }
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
            .startup => self.gate == .opened and self.borrows == 0 and (!ble or self.zb),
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

test "a startup that borrows the clocks opens the gate exactly twice" {
    for (0..4) |openings| {
        for ([_]u8{ 0, 1 }) |borrows| {
            var evidence: RegisterCoverage = .{ .zb = true, .borrows = borrows };
            for (0..openings) |index| {
                if (index != 0) evidence.arbiter_gate(true, false);
                evidence.arbiter_gate(false, true);
            }
            try std.testing.expectEqual(openings == @as(usize, borrows) + 1, evidence.covers(.startup, openings, true));
            evidence.arbiter_gate(true, false);
            try std.testing.expect(!evidence.covers(.startup, openings, true));
        }
    }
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

/// The UDP payload of the interrupt load bench, which the soft-AP peer echoes.
/// No probe has this length.
pub const load_datagram_len = 1000;

/// The load datagrams on their way, each with its own number and timeout.
pub const LoadWindow = struct {
    pub const timeout_us = 100_000;
    const Slot = struct { number: u32, sent_at: u64 };

    slots: [32]?Slot = @splat(null),
    /// It never starts again, so an echo from an earlier phase matches nothing.
    next: u32 = 0,

    /// Reserve a place and return the datagram's number, or null when none is free.
    pub fn open(self: *LoadWindow, now: u64) ?u32 {
        for (&self.slots) |*slot| if (slot.* == null) {
            const number = self.next;
            slot.* = .{ .number = number, .sent_at = now };
            self.next +%= 1;
            return number;
        };
        return null;
    }

    /// Free the datagram's place. False for a second echo or one after the timeout.
    pub fn close(self: *LoadWindow, number: u32) bool {
        for (&self.slots) |*slot| if (slot.*) |held| if (held.number == number) {
            slot.* = null;
            return true;
        };
        return false;
    }

    /// Give up the datagrams that timed out and return how many are still on their way.
    pub fn outstanding(self: *LoadWindow, now: u64) usize {
        var count: usize = 0;
        for (&self.slots) |*slot| if (slot.*) |held| {
            if (now -% held.sent_at >= timeout_us) slot.* = null else count += 1;
        };
        return count;
    }

    pub fn clear(self: *LoadWindow) void {
        self.slots = @splat(null);
    }
};

test "a lost load datagram gives its place back while others are echoed" {
    var load: LoadWindow = .{};
    for (0..6) |i| try std.testing.expectEqual(@as(?u32, @intCast(i)), load.open(1_000));
    // Five of the six are lost. The rest of the traffic goes on.
    try std.testing.expect(load.close(0));
    var now: u64 = 1_000;
    while (now < 1_000 + LoadWindow.timeout_us - 5_000) : (now += 5_000) {
        const number = load.open(now).?;
        try std.testing.expectEqual(@as(usize, 6), load.outstanding(now));
        try std.testing.expect(load.close(number));
    }
    try std.testing.expectEqual(@as(usize, 0), load.outstanding(1_000 + LoadWindow.timeout_us));
}

test "one echo counts for each load datagram" {
    var load: LoadWindow = .{};
    const first = load.open(0).?;
    _ = load.open(0).?;
    try std.testing.expect(load.close(first));
    try std.testing.expect(!load.close(first));
    try std.testing.expectEqual(@as(usize, 1), load.outstanding(0));
    // The next phase does not know the datagrams of this one.
    load.clear();
    try std.testing.expectEqual(@as(?u32, 2), load.open(0));
    try std.testing.expect(!load.close(1));
}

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

    pub fn observation_end(self: Probe) u64 {
        return @max(self.sent, self.ble_sent orelse 0, self.wifi_sent orelse 0) + observation_us;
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

pub const ServiceEnd = struct {
    at_us: u64,
    inclusive: bool = false,

    pub fn contains(self: ServiceEnd, at: u64, start: u64) bool {
        return at >= start and (at < self.at_us or (self.inclusive and at == self.at_us));
    }
};

/// Only timestamps inside the scored interval contribute to service.
pub fn service_gap(arrivals: []u64, start: u64, end: ServiceEnd) u64 {
    std.sort.heap(u64, arrivals, {}, std.sort.asc(u64));
    var last = start;
    var gap: u64 = 0;
    for (arrivals) |at| {
        if (!end.contains(at, start)) continue;
        gap = @max(gap, at - last);
        last = at;
    }
    return @max(gap, end.at_us - last);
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
    try std.testing.expectEqual(@as(u64, 100), service_gap(&arrivals, 10, .{ .at_us = 110 }));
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

/// A Wi-Fi echo probe or its reply can be lost on the air or inside the
/// vendor library, where the DUT has no per-frame evidence. Such a loss goes
/// to the attempt's tally, which the session compares with a Wi-Fi-only
/// control (esp-ieee802154-coex.md, "Wi-Fi echo loss against a Wi-Fi-only
/// control"). Any other network loss needs a cause.
pub fn account_network_loss(tally: *WifiEchoTally, is_wifi: bool, seq: u8, cause: ?[]const u8) error{UnexplainedLoss}!void {
    if (is_wifi) return tally.record(seq, if (cause == null) .unexplained else .classified);
    return require_loss_cause(cause);
}

/// The scored Wi-Fi echo offers of one attempt, by sequence. Every Wi-Fi
/// offer has its own sequence and offers stop between intervals, so
/// sequence order is offer order across intervals and the Wi-Fi pause.
pub const WifiEchoTally = struct {
    delivered: std.StaticBitSet(256) = .empty,
    unexplained: std.StaticBitSet(256) = .empty,
    classified: std.StaticBitSet(256) = .empty,

    pub const Result = enum { delivered, unexplained, classified };

    /// Consecutive unexplained losses that fail a qualification attempt.
    /// Ten offers at the 100 ms steady cadence span the steady service gap.
    pub const outage_run = 10;

    pub const Counts = struct {
        offered: u16 = 0,
        delivered: u16 = 0,
        unexplained: u16 = 0,
        classified: u16 = 0,
        longest_unexplained_run: u16 = 0,
    };

    pub const format = "COEX wifi_echo_tally run={d} isolation={s} start_order={s} ieee802154_first={} scheduled={d} offered={d} delivered={d} unexplained={d} classified={d} longest_unexplained_run={d}";

    pub fn record(self: *WifiEchoTally, seq: u8, result: Result) void {
        self.delivered.setValue(seq, result == .delivered);
        self.unexplained.setValue(seq, result == .unexplained);
        self.classified.setValue(seq, result == .classified);
    }

    /// A delivered echo ends a run of unexplained losses. A classified loss
    /// neither extends nor ends it.
    pub fn counts(self: *const WifiEchoTally) Counts {
        var result: Counts = .{};
        var run: u16 = 0;
        for (0..256) |seq| {
            if (self.delivered.isSet(seq)) {
                result.delivered += 1;
                run = 0;
            } else if (self.unexplained.isSet(seq)) {
                result.unexplained += 1;
                run += 1;
                result.longest_unexplained_run = @max(result.longest_unexplained_run, run);
            } else if (self.classified.isSet(seq)) {
                result.classified += 1;
            } else continue;
            result.offered += 1;
        }
        return result;
    }

    pub fn require_run(result: Counts) error{UnexplainedWifiOutage}!void {
        if (result.longest_unexplained_run >= outage_run) return error.UnexplainedWifiOutage;
    }

    const Line = struct { u8, []const u8, []const u8, bool, u16, u16, u16, u16, u16, u16 };

    pub fn line_args(result: Counts, run_tag: u8, isolation: []const u8, start_order: []const u8, ieee802154_first: bool, scheduled: u16) Line {
        return .{ run_tag, isolation, start_order, ieee802154_first, scheduled, result.offered, result.delivered, result.unexplained, result.classified, result.longest_unexplained_run };
    }
};

/// One scored interval of a qualification image and the transition before
/// it. The executor in coex_ieee802154.zig runs a table of these.
pub const IntervalStep = struct {
    transition: Transition = .none,
    /// Request 802.15.4 receive before the transition.
    receive_first: bool = false,
    interval: u8,
    ieee802154: bool,
    wifi: bool,
    ble: bool,
    survivor: bool = false,
    /// A steady interval with the Wi-Fi station connected and 802.15.4
    /// enabled: its shared offers take WifiTimeshare's jitter and 154_rx its
    /// limits. The Wi-Fi control keeps the flag and runs the same jitter.
    timeshare: bool = false,
    /// A register-bench trace point after the interval.
    mark: Mark = .none,

    pub const Transition = enum { none, wifi_pause, wifi_resume, ble_stop, ble_start, ble_activity_pause, ble_activity_resume, ieee802154_disable, ieee802154_enable };
    pub const Mark = enum { none, peer_cycle, portable_disable };
};

/// The pair image's contended schedule. The BLE pair alone adds the
/// advertising activity pause, outside the register and admission benches.
pub fn pair_schedule(comptime wifi: bool, comptime activity_pause: bool) []const IntervalStep {
    const ble = !wifi;
    const cycle = [_]IntervalStep{
        .{ .interval = 0, .ieee802154 = true, .wifi = wifi, .ble = ble, .timeshare = wifi },
        .{ .transition = if (wifi) .wifi_pause else .ble_stop, .receive_first = true, .interval = 1, .ieee802154 = true, .wifi = false, .ble = false, .survivor = true },
        .{ .transition = if (wifi) .wifi_resume else .ble_start, .interval = 2, .ieee802154 = true, .wifi = wifi, .ble = ble, .timeshare = wifi, .mark = .peer_cycle },
        .{ .transition = .ieee802154_disable, .interval = 3, .ieee802154 = false, .wifi = wifi, .ble = ble, .survivor = true, .mark = .portable_disable },
        .{ .transition = .ieee802154_enable, .interval = 4, .ieee802154 = true, .wifi = wifi, .ble = ble, .timeshare = wifi },
    };
    const activity = [_]IntervalStep{
        .{ .transition = .ble_activity_pause, .interval = 5, .ieee802154 = true, .wifi = false, .ble = false, .survivor = true },
        .{ .transition = .ble_activity_resume, .interval = 6, .ieee802154 = true, .wifi = false, .ble = true },
    };
    const table = if (activity_pause) cycle ++ activity else cycle;
    return &table;
}

pub const triple_schedule = [_]IntervalStep{
    .{ .interval = 0, .ieee802154 = true, .wifi = true, .ble = true, .timeshare = true },
    .{ .transition = .wifi_pause, .interval = 1, .ieee802154 = true, .wifi = false, .ble = true, .survivor = true },
    .{ .transition = .wifi_resume, .interval = 2, .ieee802154 = true, .wifi = true, .ble = true, .timeshare = true },
    .{ .transition = .ble_stop, .interval = 3, .ieee802154 = true, .wifi = true, .ble = false, .survivor = true, .timeshare = true },
    .{ .transition = .ble_start, .interval = 4, .ieee802154 = true, .wifi = true, .ble = true, .timeshare = true },
    .{ .transition = .ieee802154_disable, .interval = 5, .ieee802154 = false, .wifi = true, .ble = true, .survivor = true },
    .{ .transition = .ieee802154_enable, .interval = 6, .ieee802154 = true, .wifi = true, .ble = true, .timeshare = true },
};

/// The Wi-Fi-only control of a contended schedule: the absent radios'
/// transitions and scored flags are dropped. An interval without Wi-Fi still
/// runs its offer period with nothing scored, so the pause lasts as long.
/// The time-share flag stays, so the control's offers take the same jitter.
pub fn wifi_control(comptime table: []const IntervalStep) [table.len]IntervalStep {
    var control: [table.len]IntervalStep = undefined;
    for (table, &control) |step, *out| out.* = .{
        .transition = switch (step.transition) {
            .wifi_pause, .wifi_resume => step.transition,
            else => .none,
        },
        .interval = step.interval,
        .ieee802154 = false,
        .wifi = step.wifi,
        .ble = false,
        .survivor = step.survivor,
        .timeshare = step.timeshare,
    };
    return control;
}

pub const WifiOffers = struct {
    offers: u16 = 0,
    startup_cohorts: u8 = 0,
    /// Bit n is set when interval n scores Wi-Fi.
    intervals: u8 = 0,
};

pub fn wifi_offers(table: []const IntervalStep, per_interval: u8) WifiOffers {
    var result: WifiOffers = .{};
    for (table) |step| {
        if (!step.wifi) continue;
        result.offers += per_interval;
        result.intervals |= @as(u8, 1) << @intCast(step.interval);
        if (wifi_startup_stage(step.interval, 0) != null) result.startup_cohorts += 1;
    }
    return result;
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

// esp-ieee802154.md §5, "Terminal deadline arming" (base table 5).
const mac_service_guard_us = 320; // G, once for data TX in T and once for the ACK wait in W
const mac_chained_launch_us = 256; // T's chained lead after CCA; direct TX uses 98 us
const mac_synchronous_stop_us = 10_000; // Synchronous STOP after an ACK wait expires
// esp-ieee802154-coex.md §5, "PTI and K cost including cache-off":
// portable_coex_recovery.zig k_budget_us, run before the STOP cutoff.
const mac_recovery_k_us = 40;
// The bench polls the driver once per millisecond (bench.pause_ms(1)).
const mac_poll_us = 1_000;

// From admission to the terminal's publication and one poll that collects
// it: per attempt, CSMA backoff and CCA, chained lead, maximum PPDU and ACK
// wait, each of T and W with G; then STOP and K after the last ACK wait.
pub const mac_tx_settle_us = (1 + mac_frame_retries) * (mac_attempt_us(mac_csma_backoffs) + mac_chained_launch_us + 2 * mac_service_guard_us) +
    mac_synchronous_stop_us + mac_recovery_k_us + mac_poll_us;

// Coexistence grant is priority-based, so the bench bounds software
// admission separately and records grant denial as a terminal cause. The
// admission budget is a bench choice, set equal to the Synchronous STOP budget.
pub const mac_admission_us = mac_synchronous_stop_us;
pub const mac_peer_admission_us = 30_000;
pub const mac_tx_limits: Limits = .{ .gap_us = observation_us, .max_us = mac_admission_us + mac_tx_settle_us };
pub const mac_echo_us = mac_turnaround_guard_us + mac_peer_admission_us + mac_tx_settle_us;
pub const mac_rx_limits: Limits = .{
    .gap_us = observation_us,
    .max_us = mac_tx_limits.max_us + mac_echo_us,
};

test "802.15.4 terminal settlement covers a maximum-length CSMA frame's table-5 bound" {
    // esp-ieee802154.md §5 base table 5, one CSMA attempt with no retry:
    // initial backoff (2^3 - 1) x 20 symbols plus an 8-symbol CCA at 16 us,
    // T = 256 us chained lead + (6 + 127) x 2 symbols of PPDU + G,
    // W = 54-symbol ACK wait + G, then Synchronous STOP, K and one poll.
    const csma = ((8 - 1) * 20 + 8) * 16;
    const t = 256 + (6 + 127) * 2 * 16 + 320;
    const w = 54 * 16 + 320;
    const bound = csma + t + w + 10_000 + 40 + 1_000;
    try std.testing.expectEqual(@as(u32, 19_424), bound);
    try std.testing.expect(mac_tx_settle_us >= bound);
}

/// Judges one admitted frame's terminal wait. Each step takes the clock read
/// before a drain and whether that drain collected the terminal. Only a drain
/// that started at or after a deadline and found nothing shows the deadline
/// passed without the terminal.
pub const TerminalWait = struct {
    cutoff: u64,
    /// The offer's observation window. A terminal collected after the cutoff
    /// but before this edge is late and is still scored.
    window_end: u64,
    /// The start of the last drain that found nothing.
    last_empty: ?u64 = null,
    overdue: bool = false,

    pub const Step = enum { on_time, late, wait, missing };

    pub fn step(self: *TerminalWait, drain_start: u64, collected: bool) Step {
        if (collected) return if (self.overdue) .late else .on_time;
        self.last_empty = drain_start;
        if (drain_start >= self.cutoff) self.overdue = true;
        return if (drain_start >= self.window_end) .missing else .wait;
    }
};

test "terminal wait judges the cutoff from the clock read before each drain" {
    const t = std.testing;
    // A drain that started before the cutoff and collected the terminal is on
    // time, however late the drain returns.
    var preempted: TerminalWait = .{ .cutoff = 1_000, .window_end = 5_000 };
    try t.expectEqual(.wait, preempted.step(0, false));
    try t.expectEqual(.on_time, preempted.step(999, true));

    // An empty drain at the cutoff makes a later terminal late, and the
    // wait goes on until the observation edge.
    var late: TerminalWait = .{ .cutoff = 1_000, .window_end = 5_000 };
    try t.expectEqual(.wait, late.step(1_000, false));
    try t.expectEqual(.wait, late.step(4_999, false));
    try t.expectEqual(@as(?u64, 4_999), late.last_empty);
    try t.expectEqual(.late, late.step(5_000, true));

    // Missing only after an empty drain that started at the observation edge.
    var missing: TerminalWait = .{ .cutoff = 1_000, .window_end = 5_000 };
    try t.expectEqual(.wait, missing.step(2_000, false));
    try t.expectEqual(.missing, missing.step(5_000, false));

    // Startup offers use the observation edge as the cutoff.
    var startup: TerminalWait = .{ .cutoff = 5_000, .window_end = 5_000 };
    try t.expectEqual(.missing, startup.step(5_000, false));

    // The stage's polls collect a startup terminal. However they are spaced,
    // a drain that started before the edge and collected it is on time, and
    // the startup terminal is never late, only on time or missing.
    var polled: TerminalWait = .{ .cutoff = 5_000, .window_end = 5_000 };
    try t.expectEqual(.wait, polled.step(1_000, false));
    try t.expectEqual(.wait, polled.step(4_999, false));
    try t.expect(!polled.overdue);
    try t.expectEqual(.on_time, polled.step(4_999, true));
}

/// An offer's UDP and BLE submissions, held while an 802.15.4 terminal is
/// outstanding. The DUT collects the terminal and requests ordinary RX before
/// it submits them. Each service pass reads the clock before its drain. A pass
/// that started before the edge and left no terminal outstanding submits them.
/// A pass that started at or after the edge abandons them, so they never reach
/// a later offer, stage or interval.
pub const NetworkHold = struct {
    /// The held probe's index in its batch.
    index: usize,
    edge: u64,

    pub const Step = enum { submit, hold, abandon };

    pub fn step(self: NetworkHold, pass_start: u64, terminal_outstanding: bool) Step {
        if (pass_start >= self.edge) return .abandon;
        return if (terminal_outstanding) .hold else .submit;
    }
};

test "held submissions follow the terminal and end at their edge" {
    const t = std.testing;
    const hold: NetworkHold = .{ .index = 3, .edge = 100_000 };
    // Held while the terminal is outstanding, however close to the edge.
    try t.expectEqual(.hold, hold.step(0, true));
    try t.expectEqual(.hold, hold.step(99_999, true));
    // The pass that collected the terminal submits when it started before
    // the edge, however late it returns.
    try t.expectEqual(.submit, hold.step(99_999, false));
    // A pass that started at the edge abandons them, collected or not.
    try t.expectEqual(.abandon, hold.step(100_000, true));
    try t.expectEqual(.abandon, hold.step(100_000, false));
}

/// True for an interval scored after BLE has been stopped (controller
/// deinitialized) in an image that runs BLE, while Wi-Fi stays connected.
pub fn ble_stopped_beside_wifi(use_ble: bool, ble_running: bool, use_wifi: bool, wifi_running: bool) bool {
    return use_ble and !ble_running and use_wifi and wifi_running;
}

// After BLE stops beside a connected Wi-Fi station, the pinned C6
// libcoexist.a runs a scheme with a 102.4 ms period whose first 51.2 ms is a
// Wi-Fi slot with no 802.15.4 phase. Bench phase readbacks put the long
// 802.15.4 refusal runs in that slot. Refusal there is not deterministic, and
// the scheme gives no bound on a run shorter than the scored interval. Keep
// the MAC latency bound and the progress rule. The interval bounds the gap.
// 154_tx uses this. 154_rx takes wifi_timeshare_rx_limits in every steady
// interval with the station connected, this one included.
pub fn ble_stopped_wifi_limits(steady: Limits) Limits {
    return .{ .gap_us = std.math.maxInt(u32), .max_us = steady.max_us };
}

/// esp-ieee802154-coex.md, "Fair time-sharing with a connected station",
/// Rule 3. With a Wi-Fi station connected, the arbiter refuses 802.15.4 RX
/// at LOW through the Wi-Fi slot of each scheme period. In the steady
/// intervals that run with the station connected and 802.15.4 enabled, the
/// shared offers take a jitter over a whole period, so each offer is lost
/// independently with at most the loss bound's probability, and 154_rx is
/// scored against that bound.
pub const WifiTimeshare = struct {
    /// Pinned C6 libcoexist.a connected scheme with BLE stopped: 100 TU.
    /// The bounds assume this period with BLE running too (measured).
    pub const period_us = 102_400;
    /// Its Wi-Fi slot, the first 51.2 ms of the period.
    pub const wifi_slot_us = 51_200;

    // IEEE Std 802.15.4-2020, O-QPSK 2450 MHz PHY: 32 us per octet, a
    // 6-octet SHR and PHR, aTurnaroundTime of 12 symbols and a 5-octet ACK.
    const octet_us = 2 * mac_symbol_us;
    const shr_phr_octets = 6;
    const turnaround_us = 12 * mac_symbol_us;
    const ack_ppdu_us = (shr_phr_octets + 5) * octet_us;
    fn overlap_us(mpdu_octets: u32) u32 {
        return (shr_phr_octets + mpdu_octets) * octet_us + turnaround_us + ack_ppdu_us;
    }
    /// A frame whose PPDU or own ACK reaches into the slot is lost. For any
    /// frame length: a maximum PPDU, the turnaround and the ACK PPDU.
    pub const max_frame_overlap_us = overlap_us(127);
    /// The same for the bench echo: a ScoredFrame and its 2-octet FCS.
    pub const echo_overlap_us = overlap_us(ScoredFrame.wire_len + 2);
    /// portable_core.zig rx_hold_us: RX is ready again this long, plus
    /// t_svc and RX ramp, after the slot ends.
    pub const rx_hold_us = 1_000;
    /// The modelled loss windows, before t_svc and RX ramp.
    pub const max_frame_window_us = wifi_slot_us + max_frame_overlap_us + rx_hold_us;
    pub const echo_window_us = wifi_slot_us + echo_overlap_us + rx_hold_us;
    /// The measured echo window exceeds its model by about this much.
    pub const unexplained_width_us = 2_500;
    /// Loss bound p = 0.6 of the period: the measured per-phase loss rate
    /// (about 0.56) with margin.
    pub const loss_bound_us = period_us * 6 / 10;
    /// The shared-reset bench's longest wait for a live RX arm. Through the
    /// Wi-Fi slot the arbiter breaks each arm soon after it starts, and an
    /// RX break hold follows each break, so RX is rarely armed there. A wait
    /// that starts as the slot opens ends past the loss window for a
    /// maximum-length frame, widened by the measured excess, plus the MAC
    /// admission settle and the bench's polling lateness.
    pub const rx_live_wait_us = max_frame_window_us + unexplained_width_us + mac_admission_us + WifiStartup.poll_allowance_us;

    /// The steady offer spacing, and the span of the jitter U added to it.
    /// A span of a whole period makes each offer's phase uniform and
    /// independent of earlier offers.
    pub const spacing_us = 100_000;
    pub const jitter_span_us = period_us;
    /// No spacing reaches this.
    pub const longest_spacing_us = spacing_us + jitter_span_us;

    /// Offers per interval, the one-byte sequence layout's 23.
    pub const offers = 23;
    /// Fail at 22 or more of 23 lost: P(Bin(23, 0.6) >= 22) = 1.3e-4.
    pub const max_lost = 21;
    /// Fail at a loss run of 21 or more: 3.9e-5 at p = 0.6.
    pub const max_loss_run = 20;
    /// (longest passing run + 1) x (longest spacing + poll allowance), plus
    /// the echo latency bound.
    pub const gap_us = (max_loss_run + 1) * (longest_spacing_us + WifiStartup.poll_allowance_us) + mac_rx_limits.max_us;

    /// The count and run limits, checked beside wifi_timeshare_rx_limits.
    pub fn score_losses(lost: usize, longest_run: usize) error{OutsideLinkBounds}!void {
        if (lost > max_lost or longest_run > max_loss_run) return error.OutsideLinkBounds;
    }

    /// The DUT's offer jitter: U uniform over whole microseconds in
    /// [0, jitter_span_us), from a PRNG seeded at image start. Xorshift32
    /// with the multiply range reduction, not std.Random's 64-bit
    /// generators: those cost hundreds of bytes on RV32 and the triple image
    /// has little slot to spare. The reduction's bias is below
    /// jitter_span_us / 2^32 of a draw's probability.
    pub const Jitter = struct {
        state: u32,

        /// Xorshift32 never leaves 0, so a zero seed takes a fixed one.
        pub fn init(seed: u32) Jitter {
            return .{ .state = if (seed == 0) 0x9e37_79b9 else seed };
        }

        pub fn next_us(self: *Jitter) u32 {
            var x = self.state;
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            self.state = x;
            return std.Random.limitRangeBiased(u32, x, jitter_span_us);
        }
    };
};

/// The 154_rx gap and latency limits of a steady interval with the Wi-Fi
/// station connected and 802.15.4 enabled, BLE running or stopped. The
/// count and run limits are WifiTimeshare.score_losses. mac_rx_limits stays
/// the bound everywhere else, and WifiStartup.offer_period_us derives from it.
pub fn wifi_timeshare_rx_limits() Limits {
    return .{ .gap_us = WifiTimeshare.gap_us, .max_us = mac_rx_limits.max_us };
}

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
    const channel_scan_us = 14 * (360 + 30) * 1000;
    // The pinned libcoexist.a picks its scheme by the 802.15.4 status bit,
    // which stays set through the association pause. Scans then get Wi-Fi's
    // share s of the scan scheme's period. The port reads
    // coex_schm_ble_default_bt_idle_wifi_scan as equal shares: s = 1/2.
    const scan_share_divisor = 2;
    const scan_us = channel_scan_us * scan_share_divisor;
    // Pinned C6 libnet80211.a, ieee80211_sta_new_state (1 s each for auth
    // and assoc) and cnx_sta_associated (10 s for the WPA-Personal handshake).
    const handshake_us = (1 + 1 + 10) * 1_000_000;
    // The connect call starts its own scan.
    pub const association_us = scan_us + handshake_us;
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

    /// The span a stage's offer bank covers. The scan term keeps the slot
    /// counts of a scan without the coexistence share, so the one-byte tag
    /// layout still holds seven steady banks and two startup cycles. A stage
    /// that outlasts its bank ends scoring at the bank's last window.
    pub fn bank_us(stage: Stage, dhcp_fine_timer_ms: u32) u32 {
        return switch (stage) {
            .scan => channel_scan_us,
            .association => channel_scan_us + handshake_us,
            .dhcp => limit_us(.dhcp, dhcp_fine_timer_ms),
        };
    }

    // Bench allowance for foreground polling lateness between eligible offers.
    const poll_allowance_us = 25_000;
    pub const offer_period_us = mac_rx_limits.gap_us - mac_rx_limits.max_us - poll_allowance_us;

    pub fn offer_capacity(stage_limit_us: u32) u8 {
        // The earliest schedule starts at zero and offers once per period until the cutoff.
        return @intCast(1 + (stage_limit_us - 1) / offer_period_us);
    }

    /// Only a spent bank can end scoring before the stage completes.
    pub fn scoring_end(samples: []const Probe, capacity: u8, stage_end: u64) ServiceEnd {
        if (samples.len != 0 and samples.len == capacity) {
            const end = samples[samples.len - 1].observation_end();
            if (end < stage_end) return .{ .at_us = end, .inclusive = true };
        }
        return .{ .at_us = stage_end };
    }

    /// Deliveries that count as a stage's progress. The network ends a stage,
    /// so it can close before the latency bound of any offer, and then no
    /// delivery is due inside it. If none is `in_interval`, the stage counts its
    /// deliveries after the close, but only if every offer arrived on time.
    /// Otherwise the deliveries `in_interval` count, whatever became of the
    /// other offers: the caller fails a late one, and the loss evidence judges a
    /// lost one.
    pub fn stage_progress(in_interval: usize, totals: *const Totals) usize {
        if (in_interval != 0 or totals.lost != 0 or totals.late != 0) return in_interval;
        return totals.received;
    }
};

test "a startup stage shorter than its offers' latency bound counts their on-time deliveries" {
    const sent = 1_000;
    const limit = observation_us / 2;
    const Case = struct { arrivals: []const ?u64, end: u64, passes: bool };
    for ([_]Case{
        // The stage closes 30 ms after its offers, whose echoes take 115 ms.
        .{ .arrivals = &.{sent + 115_000}, .end = sent + 30_000, .passes = true },
        .{ .arrivals = &.{ sent + 115_000, sent + 120_000 }, .end = sent + 30_000, .passes = true },
        .{ .arrivals = &.{sent + 10_000}, .end = sent + 30_000, .passes = true },
        // Lost, late, or one of two lost, with no delivery inside.
        .{ .arrivals = &.{null}, .end = sent + 30_000, .passes = false },
        .{ .arrivals = &.{sent + limit + 1}, .end = sent + 30_000, .passes = false },
        .{ .arrivals = &.{ sent + 115_000, null }, .end = sent + 30_000, .passes = false },
        // One delivery inside is progress. The other offer fails the stage if it is late; the
        // loss evidence judges it if it is lost.
        .{ .arrivals = &.{ sent + 10_000, sent + 115_000 }, .end = sent + 30_000, .passes = true },
        .{ .arrivals = &.{ sent + 10_000, sent + limit + 1 }, .end = sent + 30_000, .passes = false },
        .{ .arrivals = &.{ sent + 10_000, null }, .end = sent + 30_000, .passes = true },
        // The stage closes at the offer's bound, or after it.
        .{ .arrivals = &.{sent + limit}, .end = sent + limit, .passes = true },
        .{ .arrivals = &.{ null, sent + limit + 10 }, .end = sent + limit + 1, .passes = false },
    }) |case| {
        var totals: Totals = .{};
        var in_interval: usize = 0;
        const end: ServiceEnd = .{ .at_us = case.end };
        for (case.arrivals) |arrival| {
            totals.record(classify(sent, arrival, limit));
            if (arrival) |at| in_interval += @intFromBool(end.contains(at, sent));
        }
        const progress = WifiStartup.stage_progress(in_interval, &totals);
        try std.testing.expectEqual(case.passes, if (score_interval(progress, totals.timing_unknown, true, totals.late == 0)) |_| true else |_| false);
    }
}

/// Bench rule: after each StaDisconnected during the association stage, call
/// `Wifi.connect` again until the stage deadline, as the ESP-IDF station
/// example does on WIFI_EVENT_STA_DISCONNECTED. Each call is a fresh pause
/// request and a new association epoch. The event arrives on the Wi-Fi task,
/// which `connect` hands its request to, so the event only records the
/// disconnect and the association stage's poll loop connects.
pub const Reconnect = struct {
    /// After a connect that failed to submit, wait this long before the next.
    pub const backoff_us = 100_000;

    /// Set by a disconnect. Read and cleared by the poll loop.
    requested: std.atomic.Value(bool) = .init(false),
    retries: u32 = 0,
    not_before: u64 = 0,
    /// The stage deadline while armed, zero otherwise.
    cutoff: u64 = 0,

    pub fn arm(self: *Reconnect, cutoff: u64) void {
        self.retries = 0;
        self.not_before = 0;
        self.cutoff = cutoff;
        self.requested.store(false, .release);
    }

    pub fn disarm(self: *Reconnect) void {
        self.cutoff = 0;
    }

    /// From the Wi-Fi event callback.
    pub fn disconnected(self: *Reconnect) void {
        self.requested.store(true, .release);
    }

    /// From the association stage's poll loop: whether to connect now.
    pub fn due(self: *Reconnect, now: u64) bool {
        if (now < self.not_before or now >= self.cutoff) return false;
        if (!self.requested.swap(false, .acq_rel)) return false;
        self.retries += 1;
        return true;
    }

    /// The connect that `due` asked for failed to submit.
    pub fn failed(self: *Reconnect, now: u64) void {
        self.not_before = now + backoff_us;
        self.requested.store(true, .release);
    }
};

test "association reconnects after each disconnect until the stage deadline" {
    const t = std.testing;
    var reconnect: Reconnect = .{};
    reconnect.disconnected();
    try t.expect(!reconnect.due(0));
    reconnect.arm(WifiStartup.association_us);
    // A disconnect from before the stage does not count.
    try t.expect(!reconnect.due(1_000));
    reconnect.disconnected();
    try t.expect(reconnect.due(2_000));
    try t.expect(!reconnect.due(2_001));
    // A connect that fails to submit retries after the backoff.
    reconnect.failed(2_001);
    try t.expect(!reconnect.due(2_001 + Reconnect.backoff_us - 1));
    try t.expect(reconnect.due(2_001 + Reconnect.backoff_us));
    reconnect.disconnected();
    try t.expect(reconnect.due(10_000_000));
    try t.expectEqual(@as(u32, 3), reconnect.retries);
    // No reconnect at or past the stage deadline, nor after the stage.
    reconnect.disconnected();
    try t.expect(!reconnect.due(WifiStartup.association_us));
    reconnect.disarm();
    try t.expect(!reconnect.due(1));
}

test "association at 22 seconds spends its bank and passes with every offer echoed" {
    const t = std.testing;
    const capacity = comptime WifiStartup.offer_capacity(WifiStartup.bank_us(.association, 500));
    const start = 1_000_000;
    const connected = start + 22_000_000;
    const echo_latency_us = 50_000;
    try t.expectEqual(@as(u8, 20), capacity);
    try t.expect(meets_deadline(start, connected, WifiStartup.association_us));

    const ble_limits = (BleConnection{ .interval_us = 50_000, .peripheral_latency = 1, .supervision_us = 2_560_000 }).limits().?;
    var timing: BleTiming = .{};
    timing.record(start, ble_limits);
    for ([_]bool{ false, true }) |contended| {
        var probes: [capacity]Probe = undefined;
        for (&probes, 0..) |*probe, i| {
            const reserved = start + i * WifiStartup.offer_period_us;
            const ble_sent = reserved + @as(u64, if (contended) 20_000 else 0);
            probe.* = .{ .sent = reserved, .ble_sent = ble_sent };
            probe.record(.ble, ble_sent + echo_latency_us);
            if (contended) {
                probe.record(.tx, reserved + 1_000);
                probe.record(.rx, reserved + echo_latency_us);
            }
        }

        const window_end = probes[capacity - 1].ble_sent.? + observation_us;
        const end = WifiStartup.scoring_end(&probes, capacity, connected);
        try t.expectEqual(ServiceEnd{ .at_us = window_end, .inclusive = true }, end);
        try t.expect(end.at_us < connected);
        try t.expectEqual(ServiceEnd{ .at_us = connected }, WifiStartup.scoring_end(probes[0 .. capacity - 1], capacity, connected));
        try t.expectEqual(ServiceEnd{ .at_us = connected }, WifiStartup.scoring_end(&.{}, capacity, connected));
        try t.expectEqual(ServiceEnd{ .at_us = window_end - 1 }, WifiStartup.scoring_end(&probes, capacity, window_end - 1));

        for ([_]Probe.Link{ .ble, .tx, .rx }) |link| {
            if (link != .ble and !contended) continue;
            var arrivals: [capacity]u64 = undefined;
            const limits = if (link == .ble) ble_limits else WifiStartup.mac_limits;
            for (probes, &arrivals) |probe, *arrival| {
                try t.expect(probe.outcome(link, limits.max_us) == .delivered);
                arrival.* = probe.arrivals[@backingInt(link)].?;
                try t.expect(end.contains(arrival.*, start));
            }
            if (link == .ble) {
                try t.expect(!timing.gap_passes(&arrivals, start, connected));
                try score_interval(arrivals.len, 0, timing.gap_passes(&arrivals, start, end.at_us), true);
            } else {
                try limits.score(arrivals.len, 0, service_gap(&arrivals, start, end), .{ .max = echo_latency_us });
            }
        }
    }
}

test "one receipt on the final inclusive observation tick earns progress for each link" {
    const t = std.testing;
    const sent = 1_000;
    const probe: Probe = .{ .sent = sent, .ble_sent = sent };
    const deadline = probe.observation_end();
    const end = WifiStartup.scoring_end(&.{probe}, 1, deadline + 100);
    try t.expectEqual(ServiceEnd{ .at_us = deadline, .inclusive = true }, end);
    try t.expect(!end.contains(deadline + 1, sent));
    for ([_]Probe.Link{ .tx, .rx, .ble }) |link| {
        var received = probe;
        received.record(link, deadline);
        try t.expect(received.outcome(link, observation_us) == .delivered);
        try t.expect(end.contains(received.arrivals[@backingInt(link)].?, sent));
        var arrivals = [_]u64{deadline};
        try t.expectEqual(@as(u64, observation_us), service_gap(&arrivals, sent, end));
        try WifiStartup.mac_limits.score(arrivals.len, 0, service_gap(&arrivals, sent, end), .{ .max = observation_us });
    }
}

test "Wi-Fi scan and association budgets carry the scan coexistence term" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 10_920_000), WifiStartup.limit_us(.scan, 500));
    try t.expectEqual(@as(u32, 22_920_000), WifiStartup.limit_us(.association, 500));
    try t.expect(meets_deadline(0, 22_920_000, WifiStartup.association_us));
    try t.expect(!meets_deadline(0, 22_920_001, WifiStartup.association_us));
    // The banks keep their slot counts, and two startup cycles still fit
    // the one-byte tags after seven steady banks of 23.
    var cycle: usize = 0;
    for (std.enums.values(WifiStartup.Stage), [_]u8{ 7, 20, 20 }) |stage, slots| {
        const capacity = WifiStartup.offer_capacity(WifiStartup.bank_us(stage, 500));
        try t.expectEqual(slots, capacity);
        try t.expect(WifiStartup.bank_us(stage, 500) <= WifiStartup.limit_us(stage, 500));
        cycle += capacity;
    }
    try t.expect(7 * 23 + 2 * cycle <= 256);
}

test "only a stopped BLE beside running Wi-Fi selects the relaxed 802.15.4 gap" {
    try std.testing.expect(ble_stopped_beside_wifi(true, false, true, true));
    try std.testing.expect(!ble_stopped_beside_wifi(true, true, true, true));
    try std.testing.expect(!ble_stopped_beside_wifi(false, false, true, true));
    try std.testing.expect(!ble_stopped_beside_wifi(true, false, false, false));
    try std.testing.expect(!ble_stopped_beside_wifi(true, false, true, false));
}

test "802.15.4 after BLE stops beside Wi-Fi keeps progress and latency but not the steady gap" {
    for ([_]Limits{ mac_tx_limits, mac_rx_limits }) |steady| {
        const limits = ble_stopped_wifi_limits(steady);
        const latency: Latency = .{ .max = steady.max_us };
        try std.testing.expectError(error.OutsideLinkBounds, steady.score(1, 0, 2_000_000, latency));
        try limits.score(1, 0, 2_000_000, latency);
        try std.testing.expectError(error.OutsideLinkBounds, limits.score(0, 0, 0, .{}));
        try std.testing.expectError(error.OutsideLinkBounds, limits.score(1, 0, 0, .{ .max = steady.max_us + 1 }));
    }
}

test "the fair time-sharing loss window and bound follow from their sources" {
    const t = std.testing;
    const W = WifiTimeshare;
    // 4256 us maximum PPDU + 192 us aTurnaroundTime + 352 us ACK PPDU.
    try t.expectEqual(4_800, W.max_frame_overlap_us);
    // A 17-octet echo MPDU in a 736 us PPDU.
    try t.expectEqual(17, ScoredFrame.wire_len + 2);
    try t.expectEqual(1_280, W.echo_overlap_us);
    try t.expectEqual(57_000, W.max_frame_window_us);
    try t.expectEqual(53_480, W.echo_window_us);
    // p = 0.6 of the 102.4 ms period.
    try t.expectEqual(61_440, W.loss_bound_us);
    // Even with the measured echo excess added to a maximum-length frame's
    // window, at least 1.9 ms of the bound remains for t_svc, RX ramp and
    // loss outside the window.
    try t.expect(W.loss_bound_us >= W.max_frame_window_us + W.unexplained_width_us + 1_900);
    // The jitter spans a whole period.
    try t.expectEqual(W.period_us, W.jitter_span_us);
}

test "fair time-sharing 154_rx limits hold their false-fail probabilities" {
    const t = std.testing;
    const W = WifiTimeshare;
    const p: f64 = @as(f64, W.loss_bound_us) / W.period_us;
    // Exact distribution of (lost count, longest loss run) over 23
    // independent offers, each lost with probability p.
    const n = W.offers;
    var states: [n + 1][n + 1][n + 1]f64 = @splat(@splat(@splat(0)));
    states[0][0][0] = 1; // [current run][longest run][lost]
    for (0..n) |_| {
        var next: [n + 1][n + 1][n + 1]f64 = @splat(@splat(@splat(0)));
        for (0..n) |run| for (0..n) |longest| for (0..n) |lost| {
            const mass = states[run][longest][lost];
            if (mass == 0) continue;
            next[run + 1][@max(longest, run + 1)][lost + 1] += mass * p;
            next[0][longest][lost] += mass * (1 - p);
        };
        states = next;
    }
    var count_fail: f64 = 0;
    var run_fail: f64 = 0;
    var either_fail: f64 = 0;
    for (states) |by_longest| for (by_longest, 0..) |by_lost, longest| for (by_lost, 0..) |mass, lost| {
        const verdict = W.score_losses(lost, longest);
        if (lost > W.max_lost) count_fail += mass;
        if (longest > W.max_loss_run) run_fail += mass;
        if (verdict) |_| {} else |_| either_fail += mass;
    };
    try t.expectApproxEqRel(1.29e-4, count_fail, 0.01);
    try t.expectApproxEqRel(3.95e-5, run_fail, 0.01);
    try t.expectApproxEqRel(1.40e-4, either_fail, 0.01);
    // A triple session at the stop rule's 15 pairs scores 75 such intervals.
    const session = 1 - std.math.pow(f64, 1 - either_fail, 75);
    try t.expectApproxEqAbs(0.010, session, 0.0005);
    // With at most 21 lost, two echoes arrive: the progress rule holds.
    try t.expect(W.offers - W.max_lost >= 2);

    try W.score_losses(W.max_lost, W.max_loss_run);
    try t.expectError(error.OutsideLinkBounds, W.score_losses(W.max_lost + 1, 0));
    try t.expectError(error.OutsideLinkBounds, W.score_losses(W.max_loss_run + 1, W.max_loss_run + 1));
}

test "fair time-sharing 154_rx limits sit beside an unchanged mac_rx_limits" {
    const t = std.testing;
    // Unchanged: the steady bound and the startup cadence derived from it.
    try t.expectEqual(Limits{ .gap_us = observation_us, .max_us = 80_848 }, mac_rx_limits);
    try t.expectEqual(894_152, WifiStartup.offer_period_us);
    // 21 x (202.4 ms + 25 ms) + 80.848 ms.
    const limits = wifi_timeshare_rx_limits();
    try t.expectEqual(Limits{ .gap_us = 4_856_248, .max_us = mac_rx_limits.max_us }, limits);
    try t.expectEqual(25_000, WifiStartup.poll_allowance_us);

    // A passing interval's longest run at the longest spacing, each offer
    // polled as late as the allowance and the last echo at the latency
    // bound, meets the gap; one more loss does not.
    for ([_]u32{ WifiTimeshare.max_loss_run, WifiTimeshare.max_loss_run + 1 }) |run| {
        const step = WifiTimeshare.longest_spacing_us + WifiStartup.poll_allowance_us;
        var arrivals = [_]u64{ 0, (run + 1) * step + mac_rx_limits.max_us };
        const gap = service_gap(&arrivals, 0, .{ .at_us = arrivals[1] });
        const score = limits.score(arrivals.len, 0, gap, .{ .max = mac_rx_limits.max_us });
        if (run > WifiTimeshare.max_loss_run) {
            try t.expectError(error.OutsideLinkBounds, score);
        } else try score;
    }
    // Latency stays the steady bound.
    try t.expectError(error.OutsideLinkBounds, limits.score(1, 0, 0, .{ .max = mac_rx_limits.max_us + 1 }));
    try t.expectError(error.OutsideLinkBounds, limits.score(0, 0, 0, .{}));
}

test "the offer jitter spans a whole period and never shortens the steady spacing" {
    const t = std.testing;
    var jitter: WifiTimeshare.Jitter = .init(0x5eed_0042);
    var low: u32 = std.math.maxInt(u32);
    var high: u32 = 0;
    var bins: [10]u32 = @splat(0);
    const draws = 20_000;
    for (0..draws) |_| {
        const u = jitter.next_us();
        try t.expect(u < WifiTimeshare.jitter_span_us);
        const spacing = WifiTimeshare.spacing_us + u;
        try t.expect(spacing >= WifiTimeshare.spacing_us and spacing < WifiTimeshare.longest_spacing_us);
        low = @min(low, u);
        high = @max(high, u);
        bins[u * bins.len / WifiTimeshare.jitter_span_us] += 1;
    }
    try t.expect(low < WifiTimeshare.jitter_span_us / 100);
    try t.expect(high >= WifiTimeshare.jitter_span_us - WifiTimeshare.jitter_span_us / 100);
    // Each tenth of the period holds its share within 10 %.
    for (bins) |count| try t.expect(count > draws / 10 * 9 / 10 and count < draws / 10 * 11 / 10);
    // The same seed repeats the same spacings, so a logged seed replays them.
    var a: WifiTimeshare.Jitter = .init(7);
    var b: WifiTimeshare.Jitter = .init(7);
    for (0..16) |_| try t.expectEqual(a.next_us(), b.next_us());
    // A zero hardware seed still jitters.
    var zero: WifiTimeshare.Jitter = .init(0);
    const first = zero.next_us();
    var moved = false;
    for (0..16) |_| moved = moved or zero.next_us() != first;
    try t.expect(moved);
}

test "the time-share flag marks every steady interval with Wi-Fi and 802.15.4 and nothing else" {
    inline for (.{ comptime pair_schedule(true, false), comptime pair_schedule(false, false), comptime pair_schedule(false, true), @as([]const IntervalStep, &triple_schedule) }) |table| {
        for (table) |step| try std.testing.expectEqual(step.wifi and step.ieee802154, step.timeshare);
    }
}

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
            const gap = service_gap(arrivals[0..count], 0, .{ .at_us = cutoff });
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

/// Sequence tags of the register bench's recovery arm and close controls.
/// The peer accepts a control only with a tag in this range, which stays
/// clear of the ready tag (0xfc) and the summary tags (0xfd, 0xfe). The peer
/// tells a retried control from the next window's by run and tag, so
/// consecutive windows take different tags. A repeat uses the opposite half
/// of the tag range, distinct from both its initial tag and the next case.
pub const RecoveryControl = struct {
    pub const first_seq: u8 = 0xf0;
    pub const seq_count = 8;
    /// The verdict marks CRC-only evidence in the high bit of the echoed
    /// ASCII command, preserving the wire length of the control exchange.
    pub const crc_only_flag: u8 = 0x80;
    pub const Attempt = enum { initial, repeat };
    pub const Command = enum(u8) { arm = 'W', close = 'Y' };
    pub const Decision = enum { pass, repeat, fail };

    pub fn seq(window: usize, attempt: Attempt) u8 {
        const index = window % seq_count;
        const offset = @as(usize, @backingInt(attempt)) * (seq_count / 2);
        return first_seq + @as(u8, @intCast((index + offset) % seq_count));
    }

    pub fn accepts(tag: u8) bool {
        return tag -% first_seq < seq_count;
    }

    pub const Evidence = struct {
        frames_or_crc: u8 = 0,
        crc_only: bool = false,

        pub fn from_counts(frames: u8, crc_rejects: u32) Evidence {
            return .{
                .frames_or_crc = frames +| @as(u8, @intCast(@min(crc_rejects, 255))),
                .crc_only = frames == 0 and crc_rejects != 0,
            };
        }

        pub fn decision(self: Evidence, attempt: Attempt) Decision {
            if (self.frames_or_crc == 0 and !self.crc_only) return .pass;
            if (self.frames_or_crc != 0 and self.crc_only and attempt == .initial) return .repeat;
            return .fail;
        }
    };

    pub const PeerObservation = struct {
        crc_start: u32,
        frames: u8 = 0,
        overrun: bool = false,
        rejected: ?u32 = null,

        pub fn observe(self: *PeerObservation, event: enum { frame, overrun }) void {
            if (self.rejected != null) return;
            switch (event) {
                .frame => self.frames +|= 1,
                .overrun => self.overrun = true,
            }
        }

        pub fn close(self: *PeerObservation, crc_total: u32) void {
            if (self.rejected == null) self.rejected = crc_total -| self.crc_start;
        }

        pub fn evidence(self: PeerObservation) Evidence {
            return Evidence.from_counts(self.frames, self.rejected orelse 0);
        }
    };

    /// Retain receipts for both commands until the window is scored. An arm
    /// retry and the close may describe the same receptions, so keep the
    /// stronger evidence without adding their counts.
    pub const Receipts = struct {
        arm: ?Evidence = null,
        close: ?Evidence = null,

        pub fn record(self: *Receipts, command: Command, evidence: Evidence) void {
            const slot = switch (command) {
                .arm => &self.arm,
                .close => &self.close,
            };
            slot.* = if (slot.*) |prior| stronger(prior, evidence) else evidence;
        }

        pub fn failure(self: Receipts) ?Evidence {
            if (self.arm) |arm| if (arm.decision(.initial) == .fail) return arm;
            if (self.close) |close| if (close.decision(.initial) == .fail) return close;
            return null;
        }

        pub fn result(self: Receipts, command: Command) ?Evidence {
            if (self.failure()) |evidence| return evidence;
            if (command == .arm) return self.arm;
            const close = self.close orelse return null;
            return if (self.arm) |arm| stronger(arm, close) else close;
        }

        fn stronger(prior: Evidence, next: Evidence) Evidence {
            if (prior.decision(.initial) == .fail) return prior;
            if (next.decision(.initial) == .fail or next.frames_or_crc > prior.frames_or_crc) return next;
            return prior;
        }
    };
};

/// The PAN ID an IEEE 802.15.4-2006 frame carries: the destination PAN when
/// a destination address is present, else the source PAN (IEEE 802.15.4-2006
/// 7.2.1, 7.2.2). Null when the frame carries none (an ACK), when it is too
/// short, and for frame versions and types whose PAN fields follow other rules.
pub fn frame_pan(bytes: []const u8) ?u16 {
    if (bytes.len < 5) return null;
    const control = std.mem.readInt(u16, bytes[0..2], .little);
    const frame_type: u3 = @truncate(control);
    const destination_mode: u2 = @truncate(control >> 10);
    const version: u2 = @truncate(control >> 12);
    const source_mode: u2 = @truncate(control >> 14);
    // Beacon, data and MAC command frames of the 2003 and 2006 formats.
    if (version > 1 or !(frame_type == 0 or frame_type == 1 or frame_type == 3)) return null;
    if (destination_mode == 0 and source_mode == 0) return null;
    return std.mem.readInt(u16, bytes[3..5], .little);
}

/// The PAN ID of a frame from another network than `pan`, or null when the
/// frame carries `pan` or no PAN ID a check could attribute.
pub fn foreign_pan(bytes: []const u8, pan: u16) ?u16 {
    const frame = frame_pan(bytes) orelse return null;
    return if (frame == pan) null else frame;
}

test "a frame from another PAN is foreign and frames without a PAN are not" {
    const bench_pan = 0x1234;
    // A Zigbee NWK broadcast from another network: data, PAN ID compression,
    // short destination and source, PAN 0x3158.
    const zigbee = [_]u8{ 0x41, 0x88, 0x8d, 0x58, 0x31, 0xff, 0xff, 0x00, 0x00, 0x09, 0x12 };
    try std.testing.expectEqual(0x3158, frame_pan(&zigbee));
    try std.testing.expectEqual(0x3158, foreign_pan(&zigbee, bench_pan));
    // The bench's own data frame (same layout, PAN 0x1234).
    const own = [_]u8{ 0x61, 0x88, 0x01, 0x34, 0x12, 0x01, 0x00, 0x02, 0x00, 'E', 1 };
    try std.testing.expectEqual(null, foreign_pan(&own, bench_pan));
    // An immediate ACK carries no PAN ID.
    try std.testing.expectEqual(null, frame_pan(&[_]u8{ 0x02, 0x00, 0x07, 0xaa, 0xbb }));
    // Source address only: the source PAN follows the sequence number.
    const source_only = [_]u8{ 0x03, 0x80, 0x05, 0xcd, 0xab, 0x01, 0x00 };
    try std.testing.expectEqual(0xabcd, foreign_pan(&source_only, bench_pan));
    // A 2015-format frame and a truncated frame are not attributed.
    try std.testing.expectEqual(null, frame_pan(&[_]u8{ 0x41, 0xa8, 0x01, 0x58, 0x31 }));
    try std.testing.expectEqual(null, frame_pan(&[_]u8{ 0x41, 0x88, 0x01, 0x58 }));
}

test "recovery control tags stay in the peer's range and differ between consecutive windows" {
    // More windows than the register bench's 48 K cases, past a u8 wrap.
    for (0..300) |window| {
        const initial = RecoveryControl.seq(window, .initial);
        const repeat = RecoveryControl.seq(window, .repeat);
        for ([_]u8{ initial, repeat }) |tag| {
            try std.testing.expect(RecoveryControl.accepts(tag));
            try std.testing.expect(tag != 0xfc and tag != PeerLossEvidence.first_request_seq and tag != PeerLossEvidence.first_request_seq + 1);
            try std.testing.expect(tag != RecoveryControl.seq(window + 1, .initial));
        }
        try std.testing.expect(initial != repeat);
    }
    try std.testing.expect(!RecoveryControl.accepts(0xef));
    try std.testing.expect(!RecoveryControl.accepts(0xf8));
    try std.testing.expect(!RecoveryControl.accepts(0x00));
}

test "off-air recovery repeats only an initial CRC-only receipt" {
    const Evidence = RecoveryControl.Evidence;
    const quiet = Evidence.from_counts(0, 0);
    const frame = Evidence.from_counts(1, 0);
    const mixed = Evidence.from_counts(1, 256);
    const crc_only = Evidence.from_counts(0, 1);
    const multiple_crc = Evidence.from_counts(0, 256);
    const inconsistent: Evidence = .{ .crc_only = true };

    try std.testing.expectEqual(255, mixed.frames_or_crc);
    try std.testing.expectEqual(255, multiple_crc.frames_or_crc);
    try std.testing.expectEqual(.pass, quiet.decision(.initial));
    try std.testing.expectEqual(.pass, quiet.decision(.repeat));
    try std.testing.expectEqual(.repeat, crc_only.decision(.initial));
    try std.testing.expectEqual(.repeat, multiple_crc.decision(.initial));
    for ([_]Evidence{ frame, mixed, inconsistent }) |receipt|
        try std.testing.expectEqual(.fail, receipt.decision(.initial));
    for ([_]Evidence{ frame, mixed, crc_only, multiple_crc, inconsistent }) |receipt|
        try std.testing.expectEqual(.fail, receipt.decision(.repeat));
}

test "recovery retains verdicts across arm retries and close sends" {
    const Control = RecoveryControl;
    const quiet: Control.Evidence = .{};
    const crc_only = Control.Evidence.from_counts(0, 1);
    const frame = Control.Evidence.from_counts(1, 0);

    var receipts: Control.Receipts = .{};
    receipts.record(.arm, quiet);
    try std.testing.expectEqual(quiet, receipts.result(.arm).?);
    try std.testing.expectEqual(null, receipts.result(.close));
    receipts.record(.close, crc_only);
    receipts.record(.arm, quiet);
    try std.testing.expectEqual(.repeat, receipts.result(.close).?.decision(.initial));
    try std.testing.expectEqual(.fail, receipts.result(.close).?.decision(.repeat));
    receipts.record(.arm, frame);
    receipts.record(.close, quiet);
    try std.testing.expectEqual(frame, receipts.result(.close).?);

    receipts = .{};
    receipts.record(.close, crc_only);
    try std.testing.expectEqual(null, receipts.result(.arm));
    receipts.record(.arm, crc_only);
    try std.testing.expectEqual(crc_only, receipts.result(.close).?);
    receipts.record(.close, frame);
    try std.testing.expectEqual(frame, receipts.result(.arm).?);
}

test "frames dequeued during a recovery arm reply prevent a CRC-only repeat" {
    const Control = RecoveryControl;
    const Fake = struct {
        queued: [2]Event,

        pub const Event = enum { frame, crc_reject, overrun };
        pub const TxDone = void;
        const Request = struct {
            bytes: []const u8,
            channel: u8,
            csma_ca: bool,
            max_csma_backoffs: u8,
            max_frame_retries: u8,
        };
        const OtherEvent = struct { context: ?*anyopaque, call: *const fn (?*anyopaque, Event) void };

        pub fn transmit_blocking(self: @This(), request: *const Request, _: u32, other: ?OtherEvent) !TxDone {
            try std.testing.expectEqualSlices(u8, "W", request.bytes);
            const handler = other orelse return error.MissingWindowObserver;
            handler.call(handler.context, self.queued[0]); // Busy admission
            handler.call(handler.context, self.queued[1]); // Completion wait
        }
    };
    const Observer = struct {
        window: Control.PeerObservation = .{ .crc_start = 7 },
        crc_total: u32 = 7,

        pub fn observe(self: *@This(), event: Fake.Event) void {
            switch (event) {
                .frame => self.window.observe(.frame),
                .crc_reject => self.crc_total += 1,
                .overrun => self.window.observe(.overrun),
            }
        }
    };
    const send = @import("coex_control.zig").send_blocking_observed;
    for ([_][2]Fake.Event{ .{ .frame, .crc_reject }, .{ .crc_reject, .frame } }) |queued| {
        var observer: Observer = .{};
        try send(Fake, .{ .queued = queued }, "W", 25, &observer);
        observer.window.close(observer.crc_total);
        const verdict = observer.window.evidence();
        try std.testing.expectEqual(2, verdict.frames_or_crc);
        try std.testing.expectEqual(.fail, verdict.decision(.initial));
        try std.testing.expectEqual(.fail, verdict.decision(.repeat));
    }
    var observer: Observer = .{};
    try send(Fake, .{ .queued = .{ .crc_reject, .overrun } }, "W", 25, &observer);
    try std.testing.expect(observer.window.overrun);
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

test "an unexplained Wi-Fi loss is counted and never fails alone, any other loss fails on the first" {
    const testing = std.testing;
    var tally: WifiEchoTally = .{};
    for (0..40) |seq| try account_network_loss(&tally, true, @intCast(seq * 2), null);
    try account_network_loss(&tally, true, 1, "wifi_probe_arp_timeout");
    try account_network_loss(&tally, false, 3, "notice");
    const counts = tally.counts();
    try testing.expectEqual(@as(u16, 40), counts.unexplained);
    try testing.expectEqual(@as(u16, 1), counts.classified);
    try testing.expectEqual(@as(u16, 41), counts.offered);
    var other: WifiEchoTally = .{};
    try testing.expectError(error.UnexplainedLoss, account_network_loss(&other, false, 0, null));
    try testing.expectEqual(WifiEchoTally.Counts{}, other.counts());
}

test "the Wi-Fi tally keeps offered equal to delivered, unexplained and classified" {
    const testing = std.testing;
    var tally: WifiEchoTally = .{};
    const outcomes = std.enums.values(WifiEchoTally.Result);
    for (0..30) |seq| tally.record(@intCast(seq + 100), outcomes[seq % outcomes.len]);
    // A sequence is recorded once; a later record replaces the earlier one.
    tally.record(100, .unexplained);
    const counts = tally.counts();
    try testing.expectEqual(@as(u16, 30), counts.offered);
    try testing.expectEqual(counts.offered, counts.delivered + counts.unexplained + counts.classified);
    try testing.expectEqual(@as(u16, 9), counts.delivered);
    try testing.expectEqual(@as(u16, 11), counts.unexplained);
    try testing.expectEqual(@as(u16, 10), counts.classified);
}

test "ten unexplained Wi-Fi losses in a row fail, counted by sequence across intervals" {
    const testing = std.testing;
    // Pair image: interval 0 ends at seq 22, interval 1 offers no Wi-Fi
    // (the pause) and interval 2 starts at seq 46.
    var nine: WifiEchoTally = .{};
    for ([_]u8{ 18, 19, 20, 21, 22, 46, 47, 48, 49 }) |seq| nine.record(seq, .unexplained);
    nine.record(50, .delivered);
    try testing.expectEqual(@as(u16, 9), nine.counts().longest_unexplained_run);
    try WifiEchoTally.require_run(nine.counts());

    var ten = nine;
    ten.record(50, .unexplained);
    try testing.expectEqual(@as(u16, 10), ten.counts().longest_unexplained_run);
    try testing.expectError(error.UnexplainedWifiOutage, WifiEchoTally.require_run(ten.counts()));

    // A classified loss neither extends nor ends the run.
    var classified = ten;
    classified.record(46, .classified);
    try testing.expectEqual(@as(u16, 9), classified.counts().longest_unexplained_run);
    classified.record(51, .unexplained);
    try testing.expectEqual(@as(u16, 10), classified.counts().longest_unexplained_run);

    // A delivered echo ends it.
    var delivered = ten;
    delivered.record(22, .delivered);
    try testing.expectEqual(@as(u16, 5), delivered.counts().longest_unexplained_run);
    try WifiEchoTally.require_run(delivered.counts());
}

test "the Wi-Fi tally line carries the configuration and every count" {
    var tally: WifiEchoTally = .{};
    tally.record(0, .delivered);
    tally.record(1, .unexplained);
    tally.record(2, .classified);
    tally.record(3, .unexplained);
    var buffer: [320]u8 = undefined;
    try std.testing.expectEqualStrings(
        "COEX wifi_echo_tally run=19 isolation=wifi_only start_order=zbw ieee802154_first=false scheduled=138 offered=4 delivered=1 unexplained=2 classified=1 longest_unexplained_run=2",
        try std.fmt.bufPrint(&buffer, WifiEchoTally.format, WifiEchoTally.line_args(tally.counts(), 19, "wifi_only", "zbw", false, 138)),
    );
}

test "the Wi-Fi control runs the contended Wi-Fi offer schedule" {
    const testing = std.testing;
    const probes_per_interval = 23;
    inline for (.{
        .{ comptime pair_schedule(true, false), 92, 0b11101 },
        .{ &triple_schedule, 138, 0b1111101 },
    }) |case| {
        const contended: []const IntervalStep = case[0];
        const control = comptime wifi_control(case[0]);
        const offers = wifi_offers(contended, probes_per_interval);
        try testing.expectEqual(WifiOffers{ .offers = case[1], .startup_cohorts = 2, .intervals = case[2] }, offers);
        try testing.expectEqual(offers, wifi_offers(&control, probes_per_interval));
        try testing.expectEqual(4, offers.startup_cohorts * wifi_startup_offer_count);
        try testing.expectEqual(contended.len, control.len);
        for (contended, control) |scored, step| {
            try testing.expectEqual(scored.interval, step.interval);
            // The control's offers take the same jitter in the same intervals.
            try testing.expectEqual(scored.timeshare, step.timeshare);
            try testing.expect(!step.ieee802154 and !step.ble and !step.receive_first and step.mark == .none);
            try testing.expect(switch (step.transition) {
                .none => scored.transition != .wifi_pause and scored.transition != .wifi_resume,
                .wifi_pause, .wifi_resume => step.transition == scored.transition,
                else => false,
            });
        }
        // The pause interval runs with nothing scored.
        try testing.expectEqual(IntervalStep.Transition.wifi_pause, control[1].transition);
        try testing.expect(!control[1].wifi);
    }
    // The BLE pair offers no Wi-Fi echo.
    try testing.expectEqual(WifiOffers{}, wifi_offers(comptime pair_schedule(false, true), probes_per_interval));
}

test "the contended schedules keep the imperative runs' transitions, survivors and marks" {
    const testing = std.testing;
    const S = IntervalStep;
    // From the imperative `run` and `run_triple` the tables replace: the
    // pair receives on 802.15.4 before the Wi-Fi pause or BLE stop, its
    // survivors are intervals 1 and 3, and the register bench traces after
    // intervals 2 and 3.
    const wifi_pair = [_]S{
        .{ .transition = .none, .receive_first = false, .interval = 0, .ieee802154 = true, .wifi = true, .ble = false, .survivor = false, .timeshare = true, .mark = .none },
        .{ .transition = .wifi_pause, .receive_first = true, .interval = 1, .ieee802154 = true, .wifi = false, .ble = false, .survivor = true, .timeshare = false, .mark = .none },
        .{ .transition = .wifi_resume, .receive_first = false, .interval = 2, .ieee802154 = true, .wifi = true, .ble = false, .survivor = false, .timeshare = true, .mark = .peer_cycle },
        .{ .transition = .ieee802154_disable, .receive_first = false, .interval = 3, .ieee802154 = false, .wifi = true, .ble = false, .survivor = true, .timeshare = false, .mark = .portable_disable },
        .{ .transition = .ieee802154_enable, .receive_first = false, .interval = 4, .ieee802154 = true, .wifi = true, .ble = false, .survivor = false, .timeshare = true, .mark = .none },
    };
    const ble_pair = [_]S{
        .{ .transition = .none, .receive_first = false, .interval = 0, .ieee802154 = true, .wifi = false, .ble = true, .survivor = false, .timeshare = false, .mark = .none },
        .{ .transition = .ble_stop, .receive_first = true, .interval = 1, .ieee802154 = true, .wifi = false, .ble = false, .survivor = true, .timeshare = false, .mark = .none },
        .{ .transition = .ble_start, .receive_first = false, .interval = 2, .ieee802154 = true, .wifi = false, .ble = true, .survivor = false, .timeshare = false, .mark = .peer_cycle },
        .{ .transition = .ieee802154_disable, .receive_first = false, .interval = 3, .ieee802154 = false, .wifi = false, .ble = true, .survivor = true, .timeshare = false, .mark = .portable_disable },
        .{ .transition = .ieee802154_enable, .receive_first = false, .interval = 4, .ieee802154 = true, .wifi = false, .ble = true, .survivor = false, .timeshare = false, .mark = .none },
    };
    // The BLE pair's advertising activity pause scores 802.15.4 alone, then
    // BLE again.
    const activity = [_]S{
        .{ .transition = .ble_activity_pause, .receive_first = false, .interval = 5, .ieee802154 = true, .wifi = false, .ble = false, .survivor = true, .timeshare = false, .mark = .none },
        .{ .transition = .ble_activity_resume, .receive_first = false, .interval = 6, .ieee802154 = true, .wifi = false, .ble = true, .survivor = false, .timeshare = false, .mark = .none },
    };
    const triple = [_]S{
        .{ .transition = .none, .receive_first = false, .interval = 0, .ieee802154 = true, .wifi = true, .ble = true, .survivor = false, .timeshare = true, .mark = .none },
        .{ .transition = .wifi_pause, .receive_first = false, .interval = 1, .ieee802154 = true, .wifi = false, .ble = true, .survivor = true, .timeshare = false, .mark = .none },
        .{ .transition = .wifi_resume, .receive_first = false, .interval = 2, .ieee802154 = true, .wifi = true, .ble = true, .survivor = false, .timeshare = true, .mark = .none },
        .{ .transition = .ble_stop, .receive_first = false, .interval = 3, .ieee802154 = true, .wifi = true, .ble = false, .survivor = true, .timeshare = true, .mark = .none },
        .{ .transition = .ble_start, .receive_first = false, .interval = 4, .ieee802154 = true, .wifi = true, .ble = true, .survivor = false, .timeshare = true, .mark = .none },
        .{ .transition = .ieee802154_disable, .receive_first = false, .interval = 5, .ieee802154 = false, .wifi = true, .ble = true, .survivor = true, .timeshare = false, .mark = .none },
        .{ .transition = .ieee802154_enable, .receive_first = false, .interval = 6, .ieee802154 = true, .wifi = true, .ble = true, .survivor = false, .timeshare = true, .mark = .none },
    };
    inline for (.{
        .{ comptime pair_schedule(true, false), &wifi_pair },
        .{ comptime pair_schedule(false, false), &ble_pair },
        .{ comptime pair_schedule(false, true), &(ble_pair ++ activity) },
        .{ &triple_schedule, &triple },
    }) |case| {
        const actual: []const S = case[0];
        const expected: []const S = case[1];
        try testing.expectEqual(expected.len, actual.len);
        for (expected, actual) |want, got| try testing.expectEqual(want, got);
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

/// The shared-reset bench's late and owed ACK stimuli
/// (esp-ieee802154-coex.md, "Implementation and bench notes"). Each needs
/// a live RX arm from the trigger to the park, so the park meets the
/// stimulus in its guard. A reason 7 break in that span retires the arm,
/// and the RX break hold keeps RX unarmed after it. A park during the hold
/// retires it with no RX END guard, as the bench diagnostic
/// `park_hold_retirements` counts it. The owed stimulus's wait for its ACK
/// serves a hold itself, restarting RX after it, and records in
/// `park_owed_wait` whether it met one. An attempt that fails after its
/// park retired a hold, or after its owed wait met a hold and ended with no
/// ACK owed, is void and is repeated with a fresh trigger: the break or the
/// hold may have cost the frame. It is not void if the DUT received the
/// stimulus before the park began, or by the owed wait's end: no hold cost
/// that frame, so its miss fails. Nor is it void if a hold in the owed wait
/// ended without restarting RX. The arbiter can also refuse the DUT's own
/// ACK of a stimulus the park met, in a Wi-Fi slot or a BLE event
/// (TX_ACK_COEX_BREAK). An attempt whose park met the stimulus and whose
/// local ACK is missing and whose peer reported no ACK is void when the
/// DUT published the stimulus with its ACK lost to that break, published no
/// copy without an ACK for another reason, and latched an own ACK
/// coexistence break from the confirmed trigger's send to the end of the
/// verdict query (`OwnAck`). Any other failure fails the check.
pub const ParkStimulus = struct {
    /// The stimuli in order: legacy and enhanced late ACK, then both owed.
    pub const triggers = [_]u8{ 'G', 'H', 'G', 'H' };
    /// Trigger sends per attempt. An unconfirmed trigger is resent with a fresh sequence.
    pub const sends = 4;
    /// Attempts per stimulus, void ones included. A stimulus whose attempts
    /// all end void fails, so the budget sets how often a bench that works
    /// fails on holds alone. With Wi-Fi connected the arbiter refuses
    /// 802.15.4 RX through the Wi-Fi slot of each period, and an attempt is
    /// taken to be void with the loss bound's probability,
    /// p = `WifiTimeshare.loss_bound_us` / `WifiTimeshare.period_us` = 0.6
    /// (the measured loss rate, about 0.56, with margin). Taking attempts as
    /// independent, a stimulus ends all void with probability
    /// p^attempts = 0.6^16 = 2.8e-4, and 1.1e-3 for any of the four in a
    /// run. On the shared reset bench void attempts were measured at most
    /// 0.65 s apart. The waits the code allows one attempt are far longer
    /// (`attempt_waits_us`, about 6 s before the reset itself), so in the
    /// worst case the 60 attempts beyond one per stimulus can add more than
    /// 6 minutes to a run.
    pub const attempts = 16;

    /// How long the DUT drains after its `send`th unconfirmed trigger of an
    /// attempt, counted from 0, for a stimulus the trigger may have started.
    pub fn trigger_drain_us(send: usize) u64 {
        return 100_000 + 7_000 * @as(u64, send);
    }

    /// How long the DUT queries the peer for an attempt's verdict.
    pub const verdict_query_us = 500_000;

    /// The longest an attempt that ends void can wait, apart from the reset
    /// and the BLE restart checks. Its trigger is confirmed on the last
    /// send. Before each send it waits for recent Wi-Fi traffic
    /// (`observation_us`) and for a live RX arm
    /// (`WifiTimeshare.rx_live_wait_us`), then for the send to retire
    /// (`send_retirement_us`), and it drains after each unconfirmed send.
    /// After the reset it waits for a live arm, queries the verdict and
    /// checks the Wi-Fi boundary, which ends `observation_us` after that
    /// arm and so outlasts the query.
    pub fn attempt_waits_us(send_retirement_us: u64) u64 {
        var total: u64 = 0;
        for (0..sends) |send| {
            total += observation_us + WifiTimeshare.rx_live_wait_us + send_retirement_us;
            if (send + 1 < sends) total += trigger_drain_us(send);
        }
        return total + WifiTimeshare.rx_live_wait_us + @max(verdict_query_us, observation_us);
    }

    pub const Verdict = enum { pass, void, fail };

    /// The DUT's own ACK of an attempt's stimulus, from the copies of the
    /// stimulus it published.
    pub const OwnAck = struct {
        /// Copies published with the ACK lost to the arbiter
        /// (TX_ACK_COEX_BREAK, observation cause `own_ack_coex`).
        coex_lost: u8 = 0,
        /// Copies published with no ACK sent for any other reason.
        other_lost: u8 = 0,

        /// One copy of the stimulus the DUT published. `coex_break`: its
        /// observation cause is `own_ack_coex`.
        pub fn observe(self: *OwnAck, ack_sent: bool, coex_break: bool) void {
            if (ack_sent) return;
            if (coex_break) self.coex_lost +|= 1 else self.other_lost +|= 1;
        }

        /// The arbiter refused the attempt's own ACK: a copy lost its ACK
        /// to a coexistence break, no copy lost it any other way, and
        /// `own_ack_latches`, the own ACK coexistence breaks the DUT latched
        /// from the confirmed trigger's send to the end of the verdict
        /// query, moved.
        pub fn refused(self: OwnAck, own_ack_latches: u32) bool {
            return self.coex_lost != 0 and self.other_lost == 0 and own_ack_latches != 0;
        }
    };

    /// `hold_cost`: an RX break hold may have cost the stimulus. The
    /// attempt's reset parked by retiring a hold, so the park ran no RX END
    /// guard, or its owed wait met a hold and ended with no ACK owed; and
    /// the stimulus was not received before the park began, or by the owed
    /// wait's end (`park_lost_to_hold`, `OwedWait.lost_to_hold`).
    /// `ack_refused`: the arbiter refused the DUT's own ACK of the stimulus
    /// (`OwnAck.refused`). It voids only an attempt whose park met the
    /// stimulus, whose local ACK is missing and whose peer reported no ACK,
    /// the miss the refusal explains.
    pub fn verdict(boundary: bool, local_ack: bool, peer_ack: ?bool, hold_cost: bool, ack_refused: bool) Verdict {
        if (boundary and local_ack and peer_ack == true) return .pass;
        if (hold_cost) return .void;
        if (ack_refused and boundary and !local_ack and peer_ack == false) return .void;
        return .fail;
    }

    /// BLE controller disables the shared reset bench measures: one per
    /// explicit stop, and in the triple one for each reset that restarts
    /// the running controller, the HCI overlap trial and every stimulus
    /// attempt, void ones included.
    pub fn ble_disables(triple: bool, stimulus_resets: u32) u32 {
        return 2 + if (triple) 1 + stimulus_resets else 0;
    }

    /// The trigger sequence sent after `previous`, starting from 0: 1 to
    /// 0x7f in turn. Sequences stay below 0x80: the peer's verdict carries
    /// the stimulus sequence with bit 7 set. Every send takes the next one,
    /// so a sequence recurs only after 126 other sends, while a run makes
    /// up to `triggers.len * attempts * sends`. That reuse is safe. The
    /// peer handles one frame at a time and sends a sequence's stimulus and
    /// verdict only in answer to its trigger and the DUT's queries, so its
    /// last frame with a sequence is sent before it handles the next
    /// trigger. The DUT drains every frame it received by its later polls:
    /// the unconfirmed trigger's drain, the peer verdict query, and the
    /// polls of the waits and sends that follow. The verdict query stops at
    /// the first verdict, so a second verdict, which the peer sends for a
    /// repeated query, can arrive after it; those later polls drain it.
    /// None is left 126 sends later.
    pub fn next_sequence(previous: u8) u8 {
        return previous % 0x7f + 1;
    }
};

test "a park stimulus is void only after a hold may have cost it and fails otherwise" {
    const t = std.testing;
    const P = ParkStimulus;
    for ([_]bool{ false, true }) |hold_cost| {
        try t.expectEqual(P.Verdict.pass, P.verdict(true, true, true, hold_cost, false));
        const missed: P.Verdict = if (hold_cost) .void else .fail;
        // The park met no stimulus, the local ACK or the peer's ACK
        // receipt is missing, or the peer's verdict never arrived.
        try t.expectEqual(missed, P.verdict(false, false, false, hold_cost, false));
        try t.expectEqual(missed, P.verdict(true, false, true, hold_cost, false));
        try t.expectEqual(missed, P.verdict(true, true, false, hold_cost, false));
        try t.expectEqual(missed, P.verdict(true, true, null, hold_cost, false));
        try t.expectEqual(missed, P.verdict(true, false, false, hold_cost, false));
    }
}

test "a park stimulus whose own ACK the arbiter refused is void only for the miss the refusal explains" {
    const t = std.testing;
    const P = ParkStimulus;
    // The park met the stimulus and neither side has the ACK.
    try t.expectEqual(P.Verdict.void, P.verdict(true, false, false, false, true));
    try t.expectEqual(P.Verdict.pass, P.verdict(true, true, true, false, true));
    // A refused ACK explains no missing boundary, no ACK the peer got
    // without the DUT sending it, no lost ACK the DUT did send, and no
    // missing peer verdict.
    try t.expectEqual(P.Verdict.fail, P.verdict(false, false, false, false, true));
    try t.expectEqual(P.Verdict.fail, P.verdict(true, false, true, false, true));
    try t.expectEqual(P.Verdict.fail, P.verdict(true, true, false, false, true));
    try t.expectEqual(P.Verdict.fail, P.verdict(true, false, null, false, true));
}

test "the own ACK is refused only with a coexistence copy, no other loss and a latch over the attempt" {
    const t = std.testing;
    const OwnAck = ParkStimulus.OwnAck;
    // The owed or late stimulus published with its ACK lost to TX_ACK_COEX_BREAK.
    var coex: OwnAck = .{};
    coex.observe(false, true);
    try t.expect(coex.refused(1));
    // The same copy with no own ACK latch over the attempt.
    try t.expect(!coex.refused(0));
    // A copy whose ACK was sent changes nothing.
    coex.observe(true, false);
    try t.expect(coex.refused(1));
    // Another copy lost its ACK some other way (TX_ACK_TIMEOUT, or no ACK at all).
    var mixed = coex;
    mixed.observe(false, false);
    try t.expect(!mixed.refused(1));
    // No copy carries the coexistence cause: a latch alone is not evidence.
    var plain: OwnAck = .{};
    plain.observe(false, false);
    try t.expect(!plain.refused(1));
    const none: OwnAck = .{};
    try t.expect(!none.refused(3));

    // The verdicts the shared reset bench gives these attempts.
    const P = ParkStimulus;
    try t.expectEqual(P.Verdict.void, P.verdict(true, false, false, false, coex.refused(1)));
    try t.expectEqual(P.Verdict.fail, P.verdict(true, false, false, false, coex.refused(0)));
    try t.expectEqual(P.Verdict.fail, P.verdict(true, false, false, false, mixed.refused(1)));
    try t.expectEqual(P.Verdict.fail, P.verdict(true, false, false, false, plain.refused(1)));
}

test "the waits the code allows a void attempt outlast the measured attempt spacing" {
    // 4 sends of 1 s + 94.5 ms + 60 ms, drains of 100, 107 and 114 ms,
    // then 94.5 ms and 1 s after the reset.
    const waits = ParkStimulus.attempt_waits_us(@import("coex_control.zig").retirement_us);
    try std.testing.expectEqual(6_033_500, waits);
    // The 60 attempts beyond one per stimulus, in the worst case.
    try std.testing.expect((ParkStimulus.attempts - 1) * ParkStimulus.triggers.len * waits > 6 * 60 * 1_000_000);
}

test "BLE disable samples follow the stimulus resets that ran, void attempts included" {
    const P = ParkStimulus;
    try std.testing.expectEqual(2, P.ble_disables(false, P.triggers.len));
    // One attempt per stimulus.
    try std.testing.expectEqual(7, P.ble_disables(true, P.triggers.len));
    // One void attempt repeated with a fresh trigger.
    try std.testing.expectEqual(8, P.ble_disables(true, P.triggers.len + 1));
    try std.testing.expectEqual(3 + P.triggers.len * P.attempts, P.ble_disables(true, P.triggers.len * P.attempts));
}

test "park stimulus sequences stay below the verdict bit and recur only after 126 other sends" {
    const t = std.testing;
    const P = ParkStimulus;
    var seen: std.StaticBitSet(0x80) = .empty;
    var seq: u8 = 0;
    for (0..0x7f) |_| {
        seq = P.next_sequence(seq);
        try t.expect(seq != 0 and seq < 0x80);
        try t.expect(!seen.isSet(seq));
        seen.set(seq);
    }
    try t.expectEqual(1, P.next_sequence(seq));
    // A run's worst case wraps the cycle.
    seq = 0;
    for (0..P.triggers.len * P.attempts * P.sends) |_| {
        seq = P.next_sequence(seq);
        try t.expect(seq != 0 and seq < 0x80);
    }
}

test "the park stimulus budget ends all void at most 3e-4 of the time at the Wi-Fi loss bound" {
    const W = WifiTimeshare;
    const p = @as(f64, W.loss_bound_us) / @as(f64, W.period_us);
    try std.testing.expect(std.math.pow(f64, p, ParkStimulus.attempts) <= 3e-4);
}

test "the live RX wait's polling cannot step over the live span after the slot" {
    // rx_live_wait_us waits out the widened loss window once. The rest of
    // the period is live, and it outlasts the bench's polling lateness, so
    // a wait that starts in the live span or at the window's end finds it.
    const W = WifiTimeshare;
    try std.testing.expect(W.period_us - (W.max_frame_window_us + W.unexplained_width_us) > WifiStartup.poll_allowance_us);
}
