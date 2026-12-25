//! Evidence rules shared by the coexistence firmware and its host tests.
const std = @import("std");

pub const Outcome = enum { pass, fail, inconclusive };

pub fn link_covered(start_epoch: ?u32, current_epoch: u32, subscribed: bool, disconnects: u32) bool {
    return start_epoch == current_epoch and subscribed and disconnects == 0;
}

pub const Teardown = struct {
    handle: u16,
    epoch: u32,
    submitted: bool = false,
    accepted: bool = false,

    /// Command Status for the submitted HCI Disconnect (Core v6.2 Vol 4 Part E §§7.1.6 and 7.7.15).
    pub fn observe_command_status(self: *Teardown, packet: []const u8) void {
        if (!self.submitted or packet.len != 6 or packet[0] != 0x0f or packet[1] != 4 or
            std.mem.readInt(u16, packet[4..6], .little) != 0x0406)
            return;
        self.accepted = packet[2] == 0;
    }

    /// 0x16, Connection Terminated by Local Host (Core v6.2 Vol 1 Part F §2.22), only follows
    /// the local Disconnect. 0x22, LL Response Timeout, follows it when the termination ends on
    /// its timer because the peer's acknowledgement never arrived (Vol 4 Part E §7.1.6), but
    /// another procedure's timeout can also end the link with 0x22 before the Disconnect is
    /// refused, so 0x22 counts only after the controller has accepted the Disconnect.
    pub fn matches(self: Teardown, handle: u16, epoch: u32, reason: u8) bool {
        if (!self.submitted or self.handle != handle or self.epoch != epoch) return false;
        return reason == 0x16 or (reason == 0x22 and self.accepted);
    }
};

/// Classify only if the entire observation interval is on one side of the
/// deadline interval. The empty observation precedes the terminal.
pub fn deadline(empty_at_us: u64, observed_at_us: u64, earliest_deadline_us: u64, latest_deadline_us: u64) Outcome {
    if (observed_at_us <= earliest_deadline_us) return .pass;
    if (empty_at_us >= latest_deadline_us) return .fail;
    return .inconclusive;
}

pub fn rssi(expiry_observed: bool, expect_timeout: bool, got_timeout: bool) Outcome {
    if (!expiry_observed or !got_timeout) return .inconclusive;
    // A successful RSSI sample does not reveal whether a prior Busy
    // created an intent. A matching expiry establishes a deferred timeout.
    return if (expect_timeout) .pass else .fail;
}

pub const ReceiptFreshness = struct {
    pub const bound_us = 2_000_000;

    last_us: ?u64 = null,
    max_gap_us: u64 = 0,

    /// Call only when the peer's cumulative receipts advance in the window.
    pub fn observe(self: *ReceiptFreshness, start_us: u64, now_us: u64) void {
        self.max_gap_us = @max(self.max_gap_us, now_us - (self.last_us orelse start_us));
        self.last_us = now_us;
    }

    pub fn age(self: ReceiptFreshness, end_us: u64) ?u64 {
        return end_us -| (self.last_us orelse return null);
    }

    pub fn longest_gap(self: ReceiptFreshness, end_us: u64) ?u64 {
        return @max(self.max_gap_us, self.age(end_us) orelse return null);
    }

    pub fn outcome(self: ReceiptFreshness, end_us: u64) Outcome {
        const gap = self.longest_gap(end_us) orelse return .inconclusive;
        return if (gap <= bound_us) .pass else .inconclusive;
    }
};

pub const PeerSpan = struct {
    start_us: u64,
    stop_us: u64,

    pub fn contains(self: PeerSpan, timestamp_us: u64) bool {
        return timestamp_us >= self.start_us and timestamp_us < self.stop_us;
    }

    pub fn covered(self: PeerSpan, first_us: u64, last_us: u64, max_gap_us: u64) bool {
        if (!self.contains(first_us) or !self.contains(last_us) or first_us >= last_us) return false;
        const gap_limit = (self.stop_us - self.start_us) / 10;
        return first_us - self.start_us <= gap_limit and self.stop_us - last_us <= gap_limit and max_gap_us <= gap_limit;
    }
};

test "a late or replacement BLE link cannot supply window coverage" {
    try std.testing.expect(!link_covered(null, 3, true, 0));
    try std.testing.expect(!link_covered(2, 3, true, 0));
    try std.testing.expect(!link_covered(3, 3, true, 1));
    try std.testing.expect(!link_covered(3, 3, false, 0));
    try std.testing.expect(link_covered(3, 3, true, 0));
}

test "teardown only excludes its submitted local disconnect" {
    var target: Teardown = .{ .handle = 7, .epoch = 3 };
    try std.testing.expect(!target.matches(7, 3, 0x16));
    target.submitted = true;
    try std.testing.expect(!target.matches(7, 3, 0x08));
    try std.testing.expect(!target.matches(7, 3, 0x13));
    try std.testing.expect(!target.matches(7, 4, 0x16));
    try std.testing.expect(!target.matches(8, 3, 0x16));
    try std.testing.expect(target.matches(7, 3, 0x16));
    // Another procedure's timeout drained before the Disconnect's Command Status.
    try std.testing.expect(!target.matches(7, 3, 0x22));
    target.observe_command_status(&.{ 0x0f, 4, 0x02, 1, 0x06, 0x04 });
    try std.testing.expect(!target.matches(7, 3, 0x22));
    target.observe_command_status(&.{ 0x0f, 4, 0, 1, 0x05, 0x04 });
    try std.testing.expect(!target.accepted);
    target.observe_command_status(&.{ 0x0f, 4, 0, 1, 0x06, 0x04 });
    try std.testing.expect(target.matches(7, 3, 0x22));
    try std.testing.expect(!target.matches(7, 4, 0x22));
    try std.testing.expect(!target.matches(7, 3, 0x08));
}

test "overlapping deadline and terminal observations are inconclusive" {
    try std.testing.expectEqual(Outcome.pass, deadline(90, 100, 100, 105));
    try std.testing.expectEqual(Outcome.inconclusive, deadline(90, 106, 100, 105));
    try std.testing.expectEqual(Outcome.fail, deadline(106, 110, 100, 105));
}

test "RSSI requires an expiry witness and a timeout for deferred coverage" {
    try std.testing.expectEqual(Outcome.inconclusive, rssi(false, false, false));
    try std.testing.expectEqual(Outcome.inconclusive, rssi(false, true, true));
    try std.testing.expectEqual(Outcome.inconclusive, rssi(false, false, true));
    try std.testing.expectEqual(Outcome.fail, rssi(true, false, true));
    try std.testing.expectEqual(Outcome.inconclusive, rssi(true, false, false));
    try std.testing.expectEqual(Outcome.inconclusive, rssi(true, true, false));
    try std.testing.expectEqual(Outcome.pass, rssi(true, true, true));
}

test "peer sample coverage requires fresh endpoints and bounds interior silence" {
    const span: PeerSpan = .{ .start_us = 10_000, .stop_us = 20_000 };
    try std.testing.expect(!span.contains(9999));
    try std.testing.expect(!span.contains(20_000));
    try std.testing.expect(!span.covered(10_100, 10_200, 100));
    try std.testing.expect(!span.covered(11_001, 19_500, 700));
    try std.testing.expect(!span.covered(10_100, 19_500, 1001));
    try std.testing.expect(!span.covered(19_500, 19_500, 0));
    try std.testing.expect(span.covered(11_000, 19_000, 1000));
}

test "receipt coverage requires fresh counts through both boundaries and the interior" {
    var freshness: ReceiptFreshness = .{};
    try std.testing.expectEqual(Outcome.inconclusive, freshness.outcome(8_000_000));
    freshness.observe(0, 500_000);
    try std.testing.expectEqual(@as(?u64, 7_500_000), freshness.age(8_000_000));
    try std.testing.expectEqual(Outcome.inconclusive, freshness.outcome(8_000_000));
    freshness.observe(0, 3_000_000);
    freshness.observe(0, 4_000_000);
    try std.testing.expectEqual(@as(?u64, 2_500_000), freshness.longest_gap(4_100_000));
    try std.testing.expectEqual(Outcome.inconclusive, freshness.outcome(4_100_000));

    freshness = .{};
    freshness.observe(0, 2_000_000);
    freshness.observe(0, 4_000_000);
    try std.testing.expectEqual(Outcome.pass, freshness.outcome(6_000_000));
    try std.testing.expectEqual(Outcome.inconclusive, freshness.outcome(6_000_001));
}

pub fn tx_terminals(admitted: u32, acked: u32, no_ack: u32, access_failure: u32, cancelled: u32, unexpected: u32) Outcome {
    return if (unexpected == 0 and admitted == acked + no_ack + access_failure + cancelled) .pass else .fail;
}

test "cancelled TX balances terminal accounting without crediting delivery" {
    try std.testing.expectEqual(Outcome.pass, tx_terminals(4, 1, 1, 1, 1, 0));
    try std.testing.expectEqual(Outcome.pass, tx_terminals(1, 0, 0, 0, 1, 0));
    try std.testing.expectEqual(Outcome.fail, tx_terminals(1, 0, 0, 0, 0, 0));
    try std.testing.expectEqual(Outcome.fail, tx_terminals(1, 0, 0, 0, 1, 1));
}

pub const RunMarker = enum { none, waiting, legacy, stopped, running, reported };

// nRF52840 PS v1.11, POWER RESETREAS.
const reset_dog = 1 << 1;
const reset_lockup = 1 << 3;
const recovery_causes = reset_dog | reset_lockup;

pub fn boot_reset(current: u32, retained: u32, marker: RunMarker) struct { reason: u32, interrupted: bool, unexpected: bool } {
    const reason = current | if (marker == .none) @as(u32, 0) else retained;
    return .{
        .reason = reason,
        .interrupted = switch (marker) {
            .none, .waiting, .reported => false,
            .legacy, .stopped, .running => true,
        },
        .unexpected = marker == .running or reason & recovery_causes != 0,
    };
}

pub fn reported_reset(reason: u32) u32 {
    return reason & ~@as(u32, recovery_causes);
}

pub const BootReport = struct {
    reason: u32,
    boot_reason: u32,
    interrupted: bool,
    unexpected: bool,

    pub fn write(self: BootReport, out: *std.Io.Writer, replay: bool) std.Io.Writer.Error!void {
        try out.print("COEX_{s} reset_reason=0x{x} boot_reset_reason=0x{x} interrupted_run={} unexpected_reset={}\r\n", .{
            if (replay) "REPLAY" else "BOOT",
            self.reason,
            self.boot_reason,
            self.interrupted,
            self.unexpected,
        });
    }
};

test "report replay preserves a software reset snapshot without announcing another boot" {
    // A UF2 launch can leave SREQ set (nRF52840 PS v1.11, POWER RESETREAS).
    const software = 1 << 2;
    const boot: BootReport = .{ .reason = software, .boot_reason = software, .interrupted = false, .unexpected = false };
    const fields = " reset_reason=0x4 boot_reset_reason=0x4 interrupted_run=false unexpected_reset=false\r\n";
    var buffer: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try boot.write(&out, false);
    try std.testing.expectEqualStrings("COEX_BOOT" ++ fields, out.buffered());

    out = .fixed(&buffer);
    try boot.write(&out, true);
    try std.testing.expectEqualStrings("COEX_REPLAY" ++ fields, out.buffered());
}

/// Formats one chunk of a replay record. Bytes before the requested
/// offset are counted, and the record can be formatted again for its tail.
pub const ReportChunk = struct {
    writer: std.Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },
    bytes: []u8,
    skip: usize,
    used: usize = 0,

    fn take(self: *ReportChunk, bytes: []const u8) usize {
        const skipped = @min(self.skip, bytes.len);
        self.skip -= skipped;
        const count = @min(bytes.len - skipped, self.bytes.len - self.used);
        @memcpy(self.bytes[self.used..][0..count], bytes[skipped..][0..count]);
        self.used += count;
        return skipped + count;
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *ReportChunk = @alignCast(@fieldParentPtr("writer", writer));
        var total: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            const count = self.take(bytes);
            total += count;
            if (count != bytes.len) return if (total == 0) error.WriteFailed else total;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            const count = self.take(last);
            total += count;
            if (count != last.len) return if (total == 0) error.WriteFailed else total;
        }
        return total;
    }
};

test "report chunks preserve full field widths through partial replay" {
    const expected = " peer_listened_after_us=18446744073709551615 unexpected_reset=false\r\n";
    var replay: [expected.len]u8 = undefined;
    var offset: usize = 0;
    while (offset < replay.len) {
        var scratch: [7]u8 = undefined;
        var chunk: ReportChunk = .{ .bytes = &scratch, .skip = offset };
        chunk.writer.print(" peer_listened_after_us={d} unexpected_reset={}\r\n", .{ std.math.maxInt(u64), false }) catch {};
        try std.testing.expect(chunk.used != 0);
        @memcpy(replay[offset..][0..chunk.used], scratch[0..chunk.used]);
        offset += chunk.used;
    }
    try std.testing.expectEqualStrings(expected, &replay);
}

test "bootloader recovery retains the original reset flags and interruption" {
    const software = 1 << 2;
    for ([_]u32{ reset_dog, reset_lockup }) |cause| {
        const first = boot_reset(cause, 0, .none);
        try std.testing.expect(!first.interrupted);
        try std.testing.expect(first.unexpected);
        for ([_]RunMarker{ .legacy, .stopped, .running }) |marker| {
            const after_uf2 = boot_reset(software, first.reason, marker);
            try std.testing.expect(after_uf2.interrupted);
            try std.testing.expect(after_uf2.unexpected);
            try std.testing.expectEqual(cause | software, after_uf2.reason);
            const next = boot_reset(software, reported_reset(after_uf2.reason), .stopped);
            try std.testing.expect(next.interrupted);
            try std.testing.expect(!next.unexpected);
            try std.testing.expectEqual(@as(u32, software), next.reason);
        }
        try std.testing.expect(!boot_reset(software, cause, .none).unexpected);
    }
    for ([_]RunMarker{ .legacy, .stopped, .running }) |marker| {
        const prior = boot_reset(software, software, marker);
        try std.testing.expect(prior.interrupted);
        try std.testing.expectEqual(marker == .running, prior.unexpected);
    }
}

pub const PeerCoverage = enum { na, valid, bracketed, insufficient };

pub const ReceiveState = enum { idle, listening, addressed };

pub fn wait_rx_quiet(probe: anytype) bool {
    // IEEE 802.15.4 maximum PPDU 4256 µs, nRF52840 RADIO END lag
    // 23 µs, and immediate ACK turnaround and airtime 544 µs.
    const frame_us = 5_000;
    const began = probe.now_us();
    var quiet_since: ?u64 = null;
    while (true) {
        const state = probe.poll_receive();
        const now = probe.now_us();
        switch (state) {
            .idle => return true,
            .addressed => quiet_since = null,
            .listening => {
                const since = quiet_since orelse now;
                quiet_since = since;
                if (now - since >= frame_us) return true;
            },
        }
        if (now - began >= 3 * frame_us) return false;
    }
}

test "receive teardown polls an END that arrives after the traffic loop's final poll" {
    const Fixture = struct {
        now: u64 = 0,
        end_us: u64,
        idle_after_end: bool = false,
        published: bool = false,

        fn now_us(self: *const @This()) u64 {
            return self.now;
        }

        fn poll_receive(self: *@This()) ReceiveState {
            self.now += 1_000;
            if (self.now < self.end_us) return .addressed;
            self.published = true;
            return if (self.idle_after_end) .idle else .listening;
        }
    };
    var completes: Fixture = .{ .end_us = 3_000 };
    try std.testing.expectEqual(ReceiveState.addressed, completes.poll_receive());
    try std.testing.expect(wait_rx_quiet(&completes));
    try std.testing.expect(completes.published);
    try std.testing.expectEqual(8_000, completes.now);

    var one_shot: Fixture = .{ .end_us = 3_000, .idle_after_end = true };
    try std.testing.expect(wait_rx_quiet(&one_shot));
    try std.testing.expect(one_shot.published);
    try std.testing.expectEqual(3_000, one_shot.now);

    var unfinished: Fixture = .{ .end_us = 20_000 };
    try std.testing.expect(!wait_rx_quiet(&unfinished));
    try std.testing.expect(!unfinished.published);
}

pub const PeerListen = struct {
    pub const required_us = 500_000;
    // The peer offers a frame every 20 ms. Allow another maximum PPDU.
    const min_run_us = 25_000;

    ready_us: ?u64 = null,
    credited_us: u64 = 0,
    total_us: u64 = 0,

    pub fn observe(self: *PeerListen, ready_us: u64, through_us: u64) void {
        if (self.ready_us != ready_us) {
            self.ready_us = ready_us;
            self.credited_us = 0;
        }
        const duration = through_us -| ready_us;
        if (duration < min_run_us or duration <= self.credited_us) return;
        self.total_us += duration - self.credited_us;
        self.credited_us = duration;
    }

    pub fn live(self: PeerListen, samples: u32, boundary_uncertain: bool) ?bool {
        if (samples != 0) return true;
        return if (self.total_us >= required_us and !boundary_uncertain) false else null;
    }
};

test "empty peer probe requires confirmed receive airtime to report silence" {
    var listen: PeerListen = .{};
    try std.testing.expectEqual(null, listen.live(0, false));
    try std.testing.expectEqual(true, listen.live(1, false));
    listen.observe(1_000_000, 1_024_999);
    try std.testing.expectEqual(0, listen.total_us);
    listen.observe(1_100_000, 1_350_000);
    listen.observe(1_100_000, 1_350_000);
    try std.testing.expectEqual(250_000, listen.total_us);
    try std.testing.expectEqual(null, listen.live(0, false));
    listen.observe(1_500_000, 1_749_999);
    try std.testing.expectEqual(null, listen.live(0, false));
    listen.observe(1_500_000, 1_750_000);
    try std.testing.expectEqual(false, listen.live(0, false));
    try std.testing.expectEqual(null, listen.live(0, true));
    try std.testing.expectEqual(true, listen.live(1, true));
}

pub fn peer_outcome(coverage: PeerCoverage, live_after: ?bool) Outcome {
    return switch (coverage) {
        .valid, .bracketed => .pass,
        .na => .inconclusive,
        .insufficient => if (live_after == false) .fail else .inconclusive,
    };
}

test "sparse peer counters are inconclusive unless the idle-radio check finds silence" {
    try std.testing.expectEqual(Outcome.pass, peer_outcome(.valid, null));
    try std.testing.expectEqual(Outcome.pass, peer_outcome(.bracketed, true));
    try std.testing.expectEqual(Outcome.inconclusive, peer_outcome(.insufficient, null));
    try std.testing.expectEqual(Outcome.inconclusive, peer_outcome(.insufficient, true));
    try std.testing.expectEqual(Outcome.fail, peer_outcome(.insufficient, false));
}

/// A configured endpoint lifetime and, when tracked, its open terminal.
pub const ReportSession = struct {
    configuration: u32,
    terminal: ?u32 = null,
};

/// Application bytes at the head of one session's output, followed by its
/// endpoint completion.
pub const ReportDelivery = struct {
    session: ReportSession,
    pending: usize,

    pub fn same_session(self: ReportDelivery, current: ?ReportSession) bool {
        return std.meta.eql(@as(?ReportSession, self.session), current);
    }

    pub fn complete(self: *ReportDelivery, current: ?ReportSession, accepted: usize, idle: bool) bool {
        if (!self.same_session(current)) return false;
        self.pending -= accepted;
        return self.pending == 0 and idle;
    }
};

test "report delivery waits for both accepted bytes and endpoint completion" {
    const session: ReportSession = .{ .configuration = 1, .terminal = 3 };
    var report: ReportDelivery = .{ .session = session, .pending = 128 };
    try std.testing.expect(!report.complete(session, 64, true));
    try std.testing.expect(!report.complete(session, 64, false));
    try std.testing.expect(!report.complete(session, 0, false));
    try std.testing.expect(report.complete(session, 0, true));
}

test "an idle replacement endpoint cannot acknowledge an in-flight report" {
    const session: ReportSession = .{ .configuration = 1, .terminal = 3 };
    var report: ReportDelivery = .{ .session = session, .pending = 64 };
    try std.testing.expect(!report.complete(session, 64, false));

    // All bytes have left the application queue. A bus reset, detach or
    // terminal reopen still invalidates this report before it is credited.
    try std.testing.expect(!report.complete(null, 0, true));
    try std.testing.expect(!report.complete(.{ .configuration = 2, .terminal = 3 }, 0, true));
    try std.testing.expect(!report.complete(.{ .configuration = 1, .terminal = 4 }, 0, true));
}

test "waiting for the terminal retains an older cause without an interrupted run" {
    const software = 1 << 2;
    const waiting = boot_reset(software, 0, .waiting);
    try std.testing.expect(!waiting.interrupted);
    try std.testing.expect(!waiting.unexpected);
    const recovering = boot_reset(software, reset_dog, .waiting);
    try std.testing.expect(!recovering.interrupted);
    try std.testing.expect(recovering.unexpected);
    try std.testing.expectEqual(reset_dog | software, recovering.reason);
    const reported = boot_reset(software, reported_reset(recovering.reason), .reported);
    try std.testing.expect(!reported.interrupted);
    try std.testing.expect(!reported.unexpected);
}
