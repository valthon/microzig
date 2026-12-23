//! Frames and verdicts of `selftest_ieee802154_timed_gaps`. `codec` is
//! `drivers.ieee802154`. Its CCM* has the vectors of IEEE 802.15.4 Annex C as
//! host tests; here it runs on a software AES, so a wrong AES engine shows.
const std = @import("std");
const protocol = @import("ieee802154_timed_peer");
const ack = @import("timed_ack_verdict.zig");
const verdict = @import("timed_launch_verdict.zig");
const Deliveries = ack.Deliveries;
const Span = verdict.Span;
const Verdict = verdict.Verdict;
const ticks_per_us = verdict.ticks_per_us;

pub const pan = 0x1234;
pub const dut = 1;
/// The source of requests whose ACKs carry CSL and probing data.
pub const csl_peer = ack.table_peer;
/// The source of the others.
pub const plain_peer = ack.plain_peer;
pub const levels = ack.levels;
pub const Key = ack.Key;
pub const max_frame_len = 125;

/// A version 2 data frame to the DUT that asks for an ACK. It has no sequence
/// number, so the ACK carries the request's source address. The driver does not
/// verify the MIC, which is a pattern; the last octet identifies the frame.
pub const Request = struct {
    level: u3,
    /// From `csl_peer`, whose ACK is the longest. Otherwise from `plain_peer`.
    with_ies: bool,
    longest: bool,

    pub const max_header = 20;

    pub fn header(self: Request, out: *[max_header]u8) []const u8 {
        const secured: u8 = if (self.level != 0) 1 << 3 else 0;
        out[0..6].* = .{ 0x61 | secured, if (self.with_ies) 0xe9 else 0xa9, pan & 0xff, pan >> 8, dut, 0 };
        var at: usize = 6;
        if (self.with_ies) {
            out[at..][0..8].* = csl_peer;
            at += 8;
        } else {
            out[at..][0..2].* = .{ plain_peer, 0 };
            at += 2;
        }
        if (self.level != 0) {
            // Key ID mode 1, a counter, key index 1.
            out[at..][0..6].* = .{ @as(u8, self.level) | 1 << 3, 1, 0, 0, 0, 1 };
            at += 6;
        }
        return out[0..at];
    }

    pub fn len(self: Request, comptime codec: type) u8 {
        if (self.longest) return max_frame_len;
        var buffer: [max_header]u8 = undefined;
        return @intCast(self.header(&buffer).len + @max(1, codec.ccm.mic_len(self.level)));
    }
};

pub const Phase = struct { phase: u16, period: u16 };
const phase_us = 160;

/// The CSL IE of a frame.
pub fn csl_ie(comptime codec: type, bytes: []const u8) ?Phase {
    const header = codec.frame.parse(bytes) catch return null;
    var rest = header.header_ies;
    while (codec.frame.next_header_ie(&rest) catch return null) |ie| {
        if (ie.id != codec.frame.csl_ie_id or ie.bytes.len != 4) continue;
        return .{ .phase = std.mem.readInt(u16, ie.bytes[0..2], .little), .period = std.mem.readInt(u16, ie.bytes[2..4], .little) };
    }
    return null;
}

/// What the driver was set to and what it reported with a request.
pub fn Answer(comptime codec: type) type {
    return struct {
        /// The frame counter of the ACK, null if it was not secured.
        counter: ?u32,
        csl: @FieldType(codec.ack.Csl, "config"),
        /// With the LQI and the RSSI of the delivered request.
        probing: codec.ack.Probing,
    };
}

/// Whether the peer captured exactly the ACK that the driver had to send. Only
/// the CSL phase is taken from the capture; `Phases` judges it.
pub fn is_right_ack(comptime codec: type, heard: []const u8, request: []const u8, answer: *const Answer(codec), key: *const Key) bool {
    const header = codec.frame.parse(request) catch return false;
    if ((header.security == null) != (answer.counter == null)) return false;
    const phase = if (csl_ie(codec, heard)) |ie| ie.phase else 0;
    var buffer: [ack.max_ack_len]u8 = undefined;
    const expected = ack.expected_ack(codec, &buffer, request, &.{
        .counter = answer.counter,
        // An invalid phase is not reproduced, so it differs.
        .csl = &.{ .config = answer.csl, .sample_us = @as(u64, phase) * phase_us, .reference_us = 0 },
        .probing = &answer.probing,
    }, key) orelse return false;
    return std.mem.eql(u8, heard, expected);
}

/// Whether the peer captured `intended` with only the driver's own fields
/// filled in: the counter that it reported, the CSL period that was set, the
/// phase, which `Phases` judges, and the MIC.
pub fn is_right_frame(comptime codec: type, heard: []const u8, intended: []const u8, counter: ?u32, period: u16, key: *const Key) bool {
    const plan = codec.keys.TxPlan.prepare(intended, if (counter == null) .none else .assign_counter) catch return false;
    var buffer: [max_frame_len]u8 = undefined;
    const expected = buffer[0..intended.len];
    @memcpy(expected, intended);
    if (plan.csl_offset) |at| {
        const ie = csl_ie(codec, heard) orelse return false;
        std.mem.writeInt(u16, expected[at..][0..2], ie.phase, .little);
        std.mem.writeInt(u16, expected[at + 2 ..][0..2], period, .little);
    }
    if (counter) |value| {
        std.mem.writeInt(u32, expected[plan.aux + 1 ..][0..4], value, .little);
        ack.seal(codec, expected, plan.payload, intended[plan.payload..plan.mic], value, plan.level, key) catch return false;
    }
    return std.mem.eql(u8, heard, expected);
}

/// The CSL phases of captured frames against the sample time that was set.
pub const Phases = struct {
    /// Half a phase unit and the declared uncertainty.
    limit: i64,
    /// The caller adds every frame that it plans, so one that got lost counts.
    planned: u32 = 0,
    measured: u32 = 0,
    outside: u32 = 0,
    /// The span contains the limit.
    crossing: u32 = 0,
    /// Zero or more than the period, which is no time at all.
    invalid: u32 = 0,
    range: verdict.Range = .{},

    pub const unit = phase_us * ticks_per_us;

    pub fn init(uncertainty_us: u32) Phases {
        return .{ .limit = unit / 2 + @as(i64, uncertainty_us) * ticks_per_us };
    }

    /// `sfd`: the end of the frame's SFD on the DUT's clock, null if it is not
    /// known. A phase counts from the first symbol of the MAC header, 32 us
    /// later (`ack.zig`, `Csl.reference_us`).
    pub fn add(self: *Phases, sfd: ?Span, sent: Phase, sample_us: u64) void {
        if (sent.phase == 0 or sent.phase > sent.period) {
            self.invalid += 1;
            return;
        }
        const span = error_of(sfd orelse return, sent, sample_us);
        self.measured += 1;
        self.range.add(span);
        if (span.lower > self.limit or span.upper < -self.limit) {
            self.outside += 1;
        } else if (span.lower < -self.limit or span.upper > self.limit) {
            self.crossing += 1;
        }
    }

    /// The announced sample less the nearest real one.
    fn error_of(sfd: Span, sent: Phase, sample_us: u64) Span {
        const period = @as(i64, sent.period) * unit;
        const announced = sfd.lower + 32 * ticks_per_us + @as(i64, sent.phase) * unit;
        const lower = @mod(announced - @as(i64, @intCast(sample_us)) * ticks_per_us + @divFloor(period, 2), period) - @divFloor(period, 2);
        return .{ .lower = lower, .upper = lower + sfd.width() };
    }

    pub fn verdict_of(self: *const Phases) Verdict {
        return .of(self.outside + self.invalid != 0, self.crossing == 0 and verdict.is_enough(self.measured, self.planned));
    }
};

/// Whether the peer put frame `sequence` of its log on air. Which kind of entry
/// says so depends on the peer's driver: it sends a version 2 frame that asks
/// for an ACK without waiting for one if the frame has no destination.
pub fn is_sent(entries: []const protocol.Entry, sequence: u8) bool {
    for (entries) |entry| if (entry.sequence == sequence) switch (entry.kind) {
        .sent, .acked, .no_ack => return true,
        else => {},
    };
    return false;
}

/// What became of requests that the peer's driver waits for an ACK to.
pub const Matches = struct {
    /// The peer took the ACK for its own.
    matched: u32 = 0,
    /// The DUT sent an ACK that the peer did not take.
    unmatched: u32 = 0,
    /// Delivered without an ACK.
    unacked: u32 = 0,
    deliveries: Deliveries = .{},
    driver_faults: u32 = 0,

    /// `seen`: what the peer's driver made of the ACK, null if its log has
    /// nothing.
    pub fn add(self: *Matches, deliveries: usize, ack_sent: bool, seen: ?enum { taken, none }) void {
        self.deliveries.add(deliveries, seen == .taken);
        self.matched += @intFromBool(seen == .taken);
        if (deliveries == 0) return;
        self.unacked += @intFromBool(!ack_sent);
        self.unmatched += @intFromBool(ack_sent and seen == .none);
    }

    /// An ACK can get lost on air. All of them do not.
    pub fn verdict_of(self: Matches, planned: u32) Verdict {
        const refused = self.matched == 0 and verdict.is_enough(self.unmatched, planned);
        return self.deliveries.limit(.of(self.unacked != 0 or self.driver_faults != 0 or refused, verdict.is_enough(self.matched, planned)));
    }
};

/// The frames that the MAC's own filter dropped, by its counter and the reason
/// that it shows for the last one. Frames of other networks count too.
pub const Drops = struct {
    counter: u16,
    count: u32 = 0,
    /// A bit for each reason. ESP-IDF names no reason code.
    reasons: u16 = 0,

    pub fn sample(self: *Drops, counter: u16, reason: u4) void {
        if (counter == self.counter) return;
        self.count += counter -% self.counter;
        self.counter = counter;
        self.reasons |= @as(u16, 1) << reason;
    }
};

/// One form of a data or command frame that has a source PAN and no
/// destination address.
pub const Unaddressed = struct {
    version: u2,
    /// The source PAN is not the receiver's.
    foreign: bool,

    /// Whether the chips' own filter drops it even while the driver accepts such
    /// frames. Software cannot get it back (esp-openthread.md proposal 13).
    pub fn is_dropped(self: Unaddressed) bool {
        return self.foreign and self.version == 0;
    }
};

/// What became of such frames of one form.
pub const Row = struct {
    sent: u32 = 0,
    /// Frames, however often each arrived.
    delivered: u32 = 0,
    /// Frames that arrived more than once.
    repeated: u32 = 0,
    acked: u32 = 0,
    /// Frames of the peer arrived before them and after them.
    receiving: bool = false,
    drops: Drops = .{ .counter = 0 },

    pub fn add(self: *Row, sent: bool, deliveries: usize, acked: bool) void {
        self.sent += @intFromBool(sent);
        self.delivered += @intFromBool(deliveries != 0);
        self.repeated += @intFromBool(deliveries > 1);
        self.acked += @intFromBool(acked);
    }

    fn is_proven(self: *const Row, planned: u32) bool {
        return self.receiving and verdict.is_enough(self.sent, planned);
    }

    /// While the driver accepts them. `dropped`: the chip's filter drops the
    /// form, and its counter has to show that. If they arrive all the same, the
    /// stated limit is wrong and not the driver, so nothing is decided.
    pub fn accepting(self: *const Row, planned: u32, dropped: bool) Verdict {
        const wrong = self.acked + self.repeated != 0;
        if (dropped) return .of(wrong, self.is_proven(planned) and self.delivered == 0 and verdict.is_enough(self.drops.count, planned));
        const lost = self.is_proven(planned) and self.delivered == 0;
        return .of(wrong or lost, self.receiving and verdict.is_enough(self.delivered, planned));
    }

    /// While it does not. Silence is the driver's doing only if the same frames
    /// arrive when it accepts them (`accepted`). A form that the chip drops
    /// either way only shows that none arrives.
    pub fn refusing(self: *const Row, planned: u32, dropped: bool, accepted: *const Row) Verdict {
        const comparable = dropped or (accepted.receiving and verdict.is_enough(accepted.delivered, planned));
        return .of(self.delivered != 0 or self.acked != 0, self.is_proven(planned) and comparable);
    }
};

/// One frame of the stream that a sector erase interrupts.
pub const Streamed = struct {
    /// The peer sent it, at this time of its log.
    sent_us: ?u32 = null,
    acked: bool = false,
    deliveries: usize = 0,

    fn is_good(self: Streamed) bool {
        return self.acked and self.deliveries != 0;
    }
};

/// What an erase cost of a stream of frames that all ask for an ACK.
pub const Outage = struct {
    sent: u32 = 0,
    /// Without an ACK. The sender knows.
    unacked: u32 = 0,
    /// ACKed by the MAC and never delivered. The sender does not know.
    acked_undelivered: u32 = 0,
    /// Frames before the first loss and after the last one.
    before: u32 = 0,
    after: u32 = 0,
    /// Between the last good frame before the losses and the first after them.
    span_us: u32 = 0,

    pub fn of(stream: []const Streamed) Outage {
        var result: Outage = .{};
        var good_at: ?u32 = null;
        var lost_since: ?u32 = null;
        for (stream) |frame| {
            const at = frame.sent_us orelse continue;
            result.sent += 1;
            if (frame.is_good()) {
                if (lost_since) |since| {
                    if (result.after == 0) result.span_us = at - since;
                    result.after += 1;
                } else result.before += 1;
                good_at = at;
                continue;
            }
            if (frame.acked) result.acked_undelivered += 1 else result.unacked += 1;
            if (lost_since == null) lost_since = good_at orelse at;
            result.after = 0;
        }
        return result;
    }
};

/// Whether the driver serves the frames that the peer sent before `lost_from_us`
/// and from `lost_until_us` on. Between the two an erase may cost frames, but
/// none may ever arrive twice. With fewer than `least` frames after it nothing
/// is known.
pub fn resumed(stream: []const Streamed, lost_from_us: u32, lost_until_us: u32, least: u32) Verdict {
    var sent: u32 = 0;
    var good: u32 = 0;
    var deliveries: Deliveries = .{};
    for (stream) |frame| {
        const at = frame.sent_us orelse continue;
        const excused = at >= lost_from_us and at < lost_until_us;
        deliveries.add(frame.deliveries, frame.acked and !excused);
        if (at < lost_until_us) continue;
        sent += 1;
        good += @intFromBool(frame.is_good());
    }
    return deliveries.limit(.of(sent >= least and good == 0, sent >= least and verdict.is_enough(good, sent)));
}

/// The runs of an erase, of which later ones may be missing. A run that failed
/// counts all the same.
pub const Erases = struct {
    resumed: [planned]Verdict = @splat(.no_verdict),
    driver_faults: u32 = 0,

    pub const planned = 4;

    pub fn verdict_of(self: *const Erases) Verdict {
        const broken = std.mem.indexOfScalar(Verdict, &self.resumed, .fail) != null;
        return .of(broken or self.driver_faults != 0, std.mem.allEqual(Verdict, &self.resumed, .pass));
    }
};

/// Requests after the ACKs that were forced out late.
pub const Recovery = struct {
    sent: u32 = 0,
    delivered: u32 = 0,
    ack_sent: u32 = 0,
    on_air: u32 = 0,
    deliveries: Deliveries = .{},
    driver_faults: u32 = 0,

    pub fn add(self: *Recovery, deliveries: usize, ack_sent: bool, on_air: bool) void {
        self.sent += 1;
        self.delivered += @intFromBool(deliveries != 0);
        self.ack_sent += @intFromBool(ack_sent);
        self.on_air += @intFromBool(on_air);
        self.deliveries.add(deliveries, on_air);
    }

    pub fn verdict_of(self: Recovery, planned: u32) Verdict {
        const good = @min(self.ack_sent, self.on_air);
        const dead = good == 0 and verdict.is_enough(self.sent, planned);
        return self.deliveries.limit(.of(self.driver_faults != 0 or dead, verdict.is_enough(good, planned)));
    }
};

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const drivers = @import("drivers");
const test_codec = drivers.ieee802154;
const test_key: Key = .{ .bytes = @splat(0x22), .extended = .{ 1, 0, 0, 0, 0, 0, 0, 2 } };

test "every request parses, asks for an ACK and has the length it claims" {
    for (levels) |level| for ([_]bool{ false, true }) |with_ies| for ([_]bool{ false, true }) |longest| {
        const request: Request = .{ .level = level, .with_ies = with_ies, .longest = longest };
        var buffer: [Request.max_header]u8 = undefined;
        const head = request.header(&buffer);
        var bytes: [max_frame_len]u8 = @splat(0x55);
        @memcpy(bytes[0..head.len], head);
        const header = try test_codec.frame.parse(bytes[0..request.len(test_codec)]);
        try expect(header.ack_requested and header.sequence == null and header.destination_pan == pan);
        try expectEqual(level, if (header.security) |security| security.level else 0);
        try expectEqual(head.len, header.payload_offset);
        const len = request.len(test_codec);
        try expectEqual(len - test_codec.ccm.mic_len(level), header.payload_end);
        if (longest) try expectEqual(max_frame_len, len) else try expect(header.payload_end - header.payload_offset <= 1);
    };
}

const test_peer: drivers.base.IEEE802154_Radio.Peer = .{ .short = 3, .extended = csl_peer };
const test_csl: drivers.base.IEEE802154_Radio.Csl = .{ .period = 3_000, .peer = test_peer };

fn test_request(request: Request, out: *[max_frame_len]u8) []const u8 {
    var buffer: [Request.max_header]u8 = undefined;
    const head = request.header(&buffer);
    out.* = @splat(0x55);
    @memcpy(out[0..head.len], head);
    return out[0..request.len(test_codec)];
}

fn test_answer(level: u3) Answer(test_codec) {
    return .{
        .counter = if (level != 0) 0x01020304 else null,
        .csl = &test_csl,
        .probing = .{ .peer = &test_peer, .metrics = .{ .lqi = true, .link_margin = true, .rssi = false }, .lqi = 200, .rssi_dbm = -50, .sensitivity_dbm = -100 },
    };
}

test "an unsecured ACK with IEs, octet by octet" {
    var buffer: [max_frame_len]u8 = undefined;
    const request = test_request(.{ .level = 0, .with_ies = true, .longest = false }, &buffer);
    // The link margin of 50 dB is 50 * 255 / 130, rounded.
    const heard = [_]u8{ 0x02, 0x2f, 0x34, 0x12 } ++ csl_peer ++
        [_]u8{ 0x04, 0x0d, 10, 0, 0xb8, 0x0b, 0x06, 0x00, 0x9b, 0xb8, 0xea, 0, 200, 98, 0x80, 0x3f };
    try expect(is_right_ack(test_codec, &heard, request, &test_answer(0), &test_key));
}

test "any other octet makes an ACK wrong, but for its phase" {
    for (levels) |level| for ([_]bool{ false, true }) |with_ies| {
        var buffer: [max_frame_len]u8 = undefined;
        const request = test_request(.{ .level = level, .with_ies = with_ies, .longest = false }, &buffer);
        const answer = test_answer(level);
        var out: [ack.max_ack_len]u8 = @splat(0);
        const len = ack.expected_ack(test_codec, &out, request, &.{
            .counter = answer.counter,
            .csl = &.{ .config = answer.csl, .sample_us = 1_600, .reference_us = 0 },
            .probing = &answer.probing,
        }, &test_key).?.len;
        const heard = out[0..len];
        try expect(is_right_ack(test_codec, heard, request, &answer, &test_key));
        try expect(!is_right_ack(test_codec, out[0 .. len + 1], request, &answer, &test_key));
        try expect(!is_right_ack(test_codec, out[0 .. len - 1], request, &answer, &test_key));
        const phase_at = if (with_ies) std.mem.indexOf(u8, heard, &.{ 0x04, 0x0d }).? + 2 else len;
        for (heard, 0..) |*octet, at| {
            octet.* ^= 0x10;
            defer octet.* ^= 0x10;
            // Without a MIC another valid phase is right here.
            const right = level == 0 and at == phase_at;
            try expectEqual(right, is_right_ack(test_codec, heard, request, &answer, &test_key));
        }
        if (with_ies) for ([_]u16{ 0, 3_001 }) |phase| {
            std.mem.writeInt(u16, heard[phase_at..][0..2], phase, .little);
            defer std.mem.writeInt(u16, heard[phase_at..][0..2], 10, .little);
            try expect(!is_right_ack(test_codec, heard, request, &answer, &test_key));
        };
        var other = answer;
        other.counter = if (level != 0) null else 1;
        try expect(!is_right_ack(test_codec, heard, request, &other, &test_key));
        if (level == 0) continue;
        other.counter = 1;
        try expect(!is_right_ack(test_codec, heard, request, &other, &test_key));
        var key = test_key;
        key.bytes[3] ^= 1;
        try expect(!is_right_ack(test_codec, heard, request, &answer, &key));
    };
}

test "a frame is right only with its own payload, period, counter and MIC" {
    const longest = @import("ieee802154_longest_frame.zig");
    for (levels) |level| {
        const intended = longest.build(pan, level, true, 7);
        const counter: ?u32 = if (level != 0) 0x01020304 else null;
        const csl_at: usize = if (level != 0) 17 else 11;
        var heard = intended;
        heard[csl_at..][0..4].* = .{ 10, 0, 0xb8, 0x0b };
        if (counter) |value| {
            std.mem.writeInt(u32, heard[10..14], value, .little);
            const header = csl_at + 6;
            const mic = max_frame_len - test_codec.ccm.mic_len(level);
            try ack.seal(test_codec, &heard, header, intended[header..mic], value, level, &test_key);
            // Levels 1 to 3 leave the payload in clear.
            try expectEqual(level < 4, std.mem.eql(u8, intended[header..mic], heard[header..mic]));
        }
        try expect(is_right_frame(test_codec, &heard, &intended, counter, 3_000, &test_key));
        try expect(!is_right_frame(test_codec, heard[0 .. heard.len - 1], &intended, counter, 3_000, &test_key));
        try expect(!is_right_frame(test_codec, &heard, &intended, counter, 3_001, &test_key));
        for (&heard, 0..) |*octet, at| {
            octet.* ^= 0x10;
            defer octet.* ^= 0x10;
            const phase = level == 0 and (at == csl_at or at == csl_at + 1);
            try expectEqual(phase, is_right_frame(test_codec, &heard, &intended, counter, 3_000, &test_key));
        }
        if (counter == null) continue;
        try expect(!is_right_frame(test_codec, &heard, &intended, 1, 3_000, &test_key));
        try expect(!is_right_frame(test_codec, &heard, &intended, null, 3_000, &test_key));
    }
}

test "a phase is judged by its whole span, across the period's end" {
    const sample_us = 1_000_000;
    const period = 3_000;
    const period_us = period * 160;
    // The reference is 32 us after the SFD.
    for ([_]struct { early_us: i64, phase: u16, verdict: Verdict }{
        .{ .early_us = 1_600, .phase = 10, .verdict = .pass },
        .{ .early_us = 1_600 + 579, .phase = 10, .verdict = .pass },
        .{ .early_us = 1_600 - 579, .phase = 10, .verdict = .pass },
        .{ .early_us = 1_600 + 583, .phase = 10, .verdict = .fail },
        .{ .early_us = 1_600 - 583, .phase = 10, .verdict = .fail },
        .{ .early_us = 1_600 + 581, .phase = 10, .verdict = .no_verdict },
        // A whole period for zero, and a sample that is periods away.
        .{ .early_us = 0, .phase = period, .verdict = .pass },
        .{ .early_us = -40, .phase = period, .verdict = .pass },
        .{ .early_us = 1_600 - 7 * period_us, .phase = 10, .verdict = .pass },
        .{ .early_us = 1_600 + 5 * period_us, .phase = 11, .verdict = .pass },
        .{ .early_us = 1_600, .phase = 15, .verdict = .fail },
    }) |case| {
        var phases: Phases = .init(500);
        const sfd = (sample_us - case.early_us - 32) * ticks_per_us;
        phases.planned = 1;
        phases.add(.{ .lower = sfd - 16, .upper = sfd + 16 }, .{ .phase = case.phase, .period = period }, sample_us);
        try expectEqual(case.verdict, phases.verdict_of());
        // Frames that never arrived leave no pass.
        phases.planned = 2;
        try expectEqual(if (case.verdict == .fail) Verdict.fail else .no_verdict, phases.verdict_of());
    }
    var phases: Phases = .init(500);
    try expectEqual(.no_verdict, phases.verdict_of());
    phases.add(null, .{ .phase = 4, .period = period }, 0);
    try expectEqual(0, phases.measured);
    try expectEqual(.no_verdict, phases.verdict_of());
}

test "a phase that is no time fails, whether its frame was timed or not" {
    for ([_]Phase{ .{ .phase = 0, .period = 3_000 }, .{ .phase = 4, .period = 0 }, .{ .phase = 3_001, .period = 3_000 } }) |sent| {
        for ([_]?Span{ null, .at(0) }) |sfd| {
            var phases: Phases = .init(500);
            phases.planned = 10;
            for (0..9) |_| phases.add(.at(0), .{ .phase = 10, .period = 3_000 }, 1_632);
            try expectEqual(.pass, phases.verdict_of());
            phases.add(sfd, sent, 1_632);
            try expectEqual(1, phases.invalid);
            try expectEqual(.fail, phases.verdict_of());
        }
    }
}

test "a frame is on air whether its sender waited for an ACK or not" {
    const kinds = [_]protocol.Kind{ .sent, .acked, .no_ack, .send_failed, .overheard, .heard, .send_failed };
    var entries: [kinds.len + 1]protocol.Entry = undefined;
    for (entries[0..kinds.len], kinds, 1..) |*entry, kind, sequence| entry.* = .{ .kind = kind, .sequence = @intCast(sequence), .at_us = 0 };
    entries[kinds.len] = .{ .kind = .sent, .sequence = kinds.len, .at_us = 0 };
    for ([_]bool{ false, true, true, true, false, false, false, true }, 0..) |sent, sequence|
        try expectEqual(sent, is_sent(&entries, @intCast(sequence)));
}

test "an ACK is matched unless none is, one is missing or the driver faults" {
    try expectEqual(.pass, (Matches{ .matched = 10 }).verdict_of(10));
    try expectEqual(.pass, (Matches{ .matched = 9, .unmatched = 1 }).verdict_of(10));
    try expectEqual(.no_verdict, (Matches{ .matched = 5, .unmatched = 5 }).verdict_of(10));
    try expectEqual(.no_verdict, (Matches{}).verdict_of(10));
    try expectEqual(.fail, (Matches{ .unmatched = 10 }).verdict_of(10));
    try expectEqual(.fail, (Matches{ .matched = 9, .unacked = 1 }).verdict_of(10));
    try expectEqual(.fail, (Matches{ .matched = 10, .driver_faults = 1 }).verdict_of(10));
}

test "a matched ACK needs its request delivered once" {
    const Seen = @typeInfo(@TypeOf(Matches.add)).@"fn".param_types[3].?;
    const Case = struct { usize, bool, Seen, Verdict, Matches };
    for ([_]Case{
        .{ 1, true, .taken, .pass, .{ .matched = 10 } },
        // Nobody heard the request.
        .{ 0, false, .none, .pass, .{ .matched = 9 } },
        .{ 1, true, .none, .pass, .{ .matched = 9, .unmatched = 1 } },
        .{ 1, false, .none, .fail, .{ .matched = 9, .unacked = 1 } },
        .{ 0, false, .taken, .fail, .{ .matched = 10, .deliveries = .{ .undelivered = 1 } } },
        .{ 2, true, .taken, .fail, .{ .matched = 10, .deliveries = .{ .repeated = 1 } } },
        .{ 2, true, null, .fail, .{ .matched = 9, .deliveries = .{ .repeated = 1 } } },
    }) |case| {
        var matches: Matches = .{};
        for (0..9) |_| matches.add(1, true, .taken);
        matches.add(case[0], case[1], case[2]);
        try expectEqual(case[4], matches);
        try expectEqual(case[3], matches.verdict_of(10));
    }
}

test "the driver recovers from late ACKs only if it loses and repeats nothing" {
    const Case = struct { usize, bool, bool, Verdict };
    for ([_]Case{
        .{ 1, true, true, .pass },
        .{ 1, true, false, .pass },
        .{ 0, false, false, .pass },
        .{ 0, false, true, .fail },
        .{ 2, true, true, .fail },
    }) |case| {
        var recovery: Recovery = .{};
        for (0..9) |_| recovery.add(1, true, true);
        recovery.add(case[0], case[1], case[2]);
        try expectEqual(case[3], recovery.verdict_of(10));
        recovery.driver_faults = 1;
        try expectEqual(.fail, recovery.verdict_of(10));
    }
    try expectEqual(.no_verdict, (Recovery{}).verdict_of(10));
    try expectEqual(.fail, (Recovery{ .sent = 10, .delivered = 10, .ack_sent = 10 }).verdict_of(10));
}

test "the reason counts only when the drop counter moves" {
    var drops: Drops = .{ .counter = 0xfffe };
    drops.sample(0xfffe, 3);
    try expectEqual(Drops{ .counter = 0xfffe }, drops);
    drops.sample(0xffff, 5);
    drops.sample(1, 5);
    drops.sample(1, 9);
    drops.sample(2, 0);
    try expectEqual(Drops{ .counter = 2, .count = 4, .reasons = 1 << 5 | 1 << 0 }, drops);
}

test "a frame that the chips drop is a stated limit, and only that one" {
    for ([_]Unaddressed{
        .{ .version = 0, .foreign = false },
        .{ .version = 2, .foreign = false },
        .{ .version = 2, .foreign = true },
    }) |form| try expect(!form.is_dropped());
    try expect((Unaddressed{ .version = 0, .foreign = true }).is_dropped());
}

test "frames without a destination arrive only while they are accepted" {
    const arrived: Row = .{ .sent = 10, .delivered = 10, .receiving = true };
    const silent: Row = .{ .sent = 10, .receiving = true };
    const dropped: Row = .{ .sent = 10, .receiving = true, .drops = .{ .counter = 0, .count = 10 } };
    const deaf: Row = .{ .sent = 10, .drops = .{ .counter = 0, .count = 10 } };
    const acked: Row = .{ .sent = 10, .acked = 1, .receiving = true, .drops = .{ .counter = 0, .count = 10 } };
    // One frame got lost and another arrived twice.
    var repeated: Row = .{ .receiving = true };
    for ([_]usize{ 0, 2, 1, 1, 1, 1, 1, 1, 1, 1 }) |deliveries| repeated.add(true, deliveries, false);
    try expectEqual(9, repeated.delivered);
    for ([_]struct { Row, Verdict, Verdict }{
        // The row, and its verdict without and with a stated limit.
        .{ arrived, .pass, .no_verdict },
        .{ silent, .fail, .no_verdict },
        .{ dropped, .fail, .pass },
        .{ deaf, .no_verdict, .no_verdict },
        .{ acked, .fail, .fail },
        .{ repeated, .fail, .fail },
    }) |case| {
        try expectEqual(case[1], case[0].accepting(10, false));
        try expectEqual(case[2], case[0].accepting(10, true));
    }
    try expectEqual(.pass, silent.refusing(10, false, &arrived));
    try expectEqual(.no_verdict, silent.refusing(10, false, &silent));
    try expectEqual(.pass, dropped.refusing(10, true, &dropped));
    try expectEqual(.no_verdict, deaf.refusing(10, true, &dropped));
    for ([_]bool{ false, true }) |limit| {
        try expectEqual(.fail, arrived.refusing(10, limit, &arrived));
        try expectEqual(.fail, acked.refusing(10, limit, &arrived));
    }
}

test "a sender waits for no ACK to a version 2 frame without a destination" {
    // The frame asks for one.
    const plan = try drivers.ieee802154.keys.TxPlan.prepare(&.{ 0x21, 0xa0, 0, 0x34, 0x12, 2, 0, 0xda }, .none);
    try expectEqual(null, plan.sequence);
}

test "an outage is counted from good frame to good frame" {
    const good = struct {
        fn at(us: u32) Streamed {
            return .{ .sent_us = us, .acked = true, .deliveries = 1 };
        }
    }.at;
    const stream = [_]Streamed{
        good(0),                           good(10),
        .{ .sent_us = 20, .acked = true }, .{ .sent_us = 30 },
        .{},                               .{ .sent_us = 50 },
        good(60),                          good(70),
    };
    const outage: Outage = .of(&stream);
    try expectEqual(Outage{ .sent = 7, .unacked = 2, .acked_undelivered = 1, .before = 2, .after = 2, .span_us = 50 }, outage);
    try expectEqual(.pass, resumed(&stream, 15, 55, 2));
    try expectEqual(.no_verdict, resumed(&stream, 15, 55, 3));
    try expectEqual(.no_verdict, resumed(&stream, 15, 45, 3));
    const dead = [_]Streamed{ good(0), .{ .sent_us = 10 }, .{ .sent_us = 20 } };
    try expectEqual(.fail, resumed(&dead, 5, 6, 2));
    try expectEqual(0, Outage.of(&dead).after);
    try expectEqual(0, Outage.of(&.{ good(0), good(10) }).span_us);
}

test "an erase excuses lost frames only while it lasts, and never a repeated one" {
    const good: Streamed = .{ .sent_us = 60, .acked = true, .deliveries = 1 };
    // Of 20 frames after it one may get lost on air.
    for ([_]struct { u32, bool, usize, Verdict }{
        .{ 60, false, 0, .pass },
        .{ 60, true, 0, .fail },
        .{ 60, true, 2, .fail },
        .{ 20, true, 0, .pass },
        .{ 20, false, 0, .pass },
        .{ 20, true, 2, .fail },
        .{ 5, true, 0, .fail },
        .{ 5, false, 0, .pass },
    }) |case| {
        var stream: [20]Streamed = @splat(good);
        stream[7] = .{ .sent_us = case[0], .acked = case[1], .deliveries = case[2] };
        try expectEqual(case[3], resumed(&stream, 15, 55, 5));
    }
}

test "an erase run that failed counts, whatever ends the next one" {
    var erases: Erases = .{};
    try expectEqual(.no_verdict, erases.verdict_of());
    erases.resumed = @splat(.pass);
    try expectEqual(.pass, erases.verdict_of());
    erases.resumed[3] = .no_verdict;
    try expectEqual(.no_verdict, erases.verdict_of());
    erases.driver_faults = 1;
    try expectEqual(.fail, erases.verdict_of());
    erases = .{};
    erases.resumed[0] = .fail;
    try expectEqual(.fail, erases.verdict_of());
}
