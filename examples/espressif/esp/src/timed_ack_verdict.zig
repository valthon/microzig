//! Requests, expected ACKs and verdicts of `selftest_ieee802154_timed_ack`.
//! `codec` is `drivers.ieee802154`. Its CCM* runs on a software AES here, so a
//! wrong octet of either AES engine shows.
const std = @import("std");
const protocol = @import("ieee802154_timed_peer");
const verdict = @import("timed_launch_verdict.zig");
const Verdict = verdict.Verdict;

/// The sender with an entry in each of the driver's tables. The addresses of
/// the entries before it differ from it in the last octet that is compared.
pub const table_peer: [8]u8 = .{ 3, 0, 0, 0, 0, 0, 0, 2 };
/// The other sender, which has none.
pub const plain_peer = 4;
/// Encryption without authentication (4) gets no ACK and is not sent.
pub const levels = [_]u3{ 0, 1, 2, 3, 5, 6, 7 };

/// A version 2 frame to the DUT that asks for an ACK. It has no sequence
/// number, so the ACK carries the request's source. The driver does not verify
/// the MIC, which is a pattern; the last octet identifies the frame.
pub const Request = struct {
    kind: Kind,
    level: u3,

    pub const Kind = enum {
        /// Data from `plain_peer` without a payload.
        short,
        /// A MAC data request from `table_peer`: the ACK that takes the driver
        /// the longest (esp-openthread.md table 5).
        costly,
    };

    pub const max_header = 21;

    pub fn header(self: Request, out: *[max_header]u8) []const u8 {
        const costly = self.kind == .costly;
        const secured: u8 = if (self.level != 0) 1 << 3 else 0;
        out[0..6].* = .{ @as(u8, if (costly) 0x63 else 0x61) | secured, if (costly) 0xe9 else 0xa9, @truncate(protocol.pan), protocol.pan >> 8, protocol.dut, 0 };
        var at: usize = 6;
        if (costly) {
            out[at..][0..8].* = table_peer;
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
        if (costly) {
            out[at] = data_request;
            at += 1;
        }
        return out[0..at];
    }

    const data_request = 4;

    /// The longest frame with this header.
    pub fn longest(self: Request) protocol.Template {
        var buffer: [max_header]u8 = undefined;
        return .init(0, protocol.max_frame_len, self.header(&buffer));
    }

    /// Without the FCS. A frame without a MIC still needs the octet that
    /// identifies it.
    pub fn len(self: Request, comptime codec: type) u8 {
        var buffer: [max_header]u8 = undefined;
        return @intCast(self.header(&buffer).len + @max(1, codec.ccm.mic_len(self.level)));
    }

    pub fn template(self: Request, comptime codec: type, slot: u8) protocol.Template {
        var buffer: [max_header]u8 = undefined;
        return .init(slot, self.len(codec), self.header(&buffer));
    }
};

/// The longest version 0 data frame of `plain_peer` to the DUT that asks for an
/// ACK. Its sequence number identifies it.
pub fn longest_legacy() protocol.Template {
    return .init(0, protocol.max_frame_len, &.{ 0x61, 0x88, 0, @truncate(protocol.pan), protocol.pan >> 8, protocol.dut, 0, plain_peer, 0 });
}

/// Where a template's frames keep the octet that identifies them.
pub fn sequence_at(template: *const protocol.Template) usize {
    return if (is_legacy(template)) 2 else template.len - 1;
}

/// The MAC answers it by itself.
pub fn is_legacy(template: *const protocol.Template) bool {
    return template.prefix[1] & 0x30 == 0;
}

/// When the calls of the places come, in us before the request's preamble or
/// its END. A call that comes too late meets the request before the driver is in
/// the state that its place is about.
pub const lead = struct {
    /// Allowed from a call to the guard ahead of its STOP: the samples of the
    /// service and of the decision, and the work after each.
    pub const call_to_guard = 165;
    /// A listening receiver after a STOP (the driver's `rx_ramp_us`).
    pub const rx_ramp = 146;

    /// Before the END, for a hold that need not span the request.
    pub const hold = 300;
    /// Before the END, for a call whose guard comes in that hold.
    pub const late_call = 200;

    /// Before the END, for a call whose own samples are held, and for that hold:
    /// the hold gives these their times, not the call. The driver works without
    /// the mask first. For a timed TX that the CPU seals that takes `staging`.
    pub const placed_call = 1_800;
    pub const placed_hold = 2_400;
    pub const staging = 1_300;
    /// The same during a short frame, for a call without that work.
    pub const quiet_call = 500;
    pub const quiet_hold = 600;
    /// Before the END, for the first sample of a call whose decision sample waits
    /// for it: the ACK step of an END this much younger than its date still fits,
    /// `B` - `L` - the step with its margin.
    pub const answered_gap = 66;
    pub fn answered_sample(index: usize) u32 {
        return 40 + 5 * @as(u32, @intCast(index % 6));
    }

    /// Before the END, for the first sample of a quiet call whose open tail waits
    /// for it: early enough in the tail for the way to the next sample to end
    /// within `answered_gap`.
    pub fn answered_tail(index: usize) u32 {
        return 60 + 6 * @as(u32, @intCast(index % 5));
    }
    /// The same where the last sample is in time for some ACKs and late for
    /// others.
    pub fn open_tail(index: usize) u32 {
        return 80 + 10 * @as(u32, @intCast(index % 5));
    }
    /// The same where the call's last look has to be over at the END, and where
    /// its last sample has to be too old for an ACK.
    pub const looked = 150;
    pub const late_open_tail = 250;
    /// From a quiet call's first sample to its last one, and to its last look, at
    /// most.
    pub const sampling = 50;
    pub const looking = 110;

    /// Of unslotted CSMA-CA: the first backoff is up to 7 slots.
    pub const backoff_slot = 320;
    pub const first_backoff_slots = 7;
    pub const second_backoff_slots = 15;
    /// Before the preamble that a TX's backoff has to be listening for.
    pub const submit = 600;
    /// Before the preamble, for a TX whose first slot is due ahead of it.
    pub const slot_submit = 2_500;

    /// Before the preamble: a receive window, and the call for it.
    pub const window_call = 5_000;
    pub const window_start = 2_750;
    pub const window_end = 250;
    /// The call for the next window. While the first one is open it queues the
    /// next; ahead of it, it would replace the first.
    pub const successor_call = 1_500;

    /// After the END, for a window that is only recorded: past any TX.
    pub const later_window = 10_000;
    /// The SFD of a timed TX that leaves the request its ACK. From an END, the
    /// driver's stage and the longest ACK take `least`.
    pub fn launch(end: u64, least: u32) u64 {
        return end + least + launch_spare;
    }
    const launch_spare = 200;

    /// Before the request's preamble: the ends of the SFDs of two frames to
    /// another station, one for each slot of a TX that may back off once. A slot
    /// that is held until `foreign_seen` later finds the frame on air. The filter
    /// rejects it after its addresses, and it ends before what follows.
    pub const foreign = [2]u32{ 7_500, 2_000 };
    pub const foreign_seen = 100;
    /// Before the preamble, for the sample of the second one's reject. The frame
    /// is over, so the receiver has nothing left to abort. A second abort that
    /// the guard found with the request's END would make the driver drop both.
    pub const foreign_over = 1_100;
    /// Before the preamble, for that TX.
    pub const exhausted_submit = foreign[0] + slot_submit;
};

/// Of a version 0 data frame to another station of the PAN.
pub fn foreign_frame(slot: u8) protocol.Template {
    return .init(slot, foreign_len, &.{ 0x41, 0x88, 0, @truncate(protocol.pan), protocol.pan >> 8, 0x77, 0x77, plain_peer, 0 });
}
const foreign_len = 20;

pub const Key = struct {
    bytes: [16]u8,
    /// The sender's extended address.
    extended: [8]u8,
};

pub const max_ack_len = 64;

/// Every octet of the ACK that `request` gets. `options`: the frame counter that
/// the driver reported and what its tables have for the source. Null if the
/// request can get no ACK.
pub fn expected_ack(comptime codec: type, out: *[max_ack_len]u8, request: []const u8, options: *const codec.ack.Options, key: *const Key) ?[]const u8 {
    const header = codec.frame.parse(request) catch return null;
    const built = codec.ack.build_with_correlation(.esp, out, &header, options) catch return null;
    if (header.security) |security|
        seal(codec, out[0..built.len], built.header_len, &.{}, options.counter.?, security.level, key) catch return null;
    return out[0..built.len];
}

/// Write the payload and the MIC that `frame` has to carry after its header.
pub fn seal(comptime codec: type, frame: []u8, header_len: usize, plaintext: []const u8, counter: u32, level: u3, key: *const Key) !void {
    const Aes = std.crypto.core.aes.Aes128;
    const Cipher = struct {
        aes: @TypeOf(Aes.initEnc(@as([16]u8, @splat(0)))),

        pub fn encrypt(self: @This(), output: *[16]u8, input: *const [16]u8) error{}!void {
            self.aes.encrypt(output, input);
        }
    };
    const payload = frame[header_len..];
    try codec.ccm.seal(Cipher{ .aes = Aes.initEnc(key.bytes) }, .{
        .extended = key.extended,
        .counter = counter,
        .level = level,
    }, frame[0..header_len], plaintext, payload[0..plaintext.len], payload[plaintext.len..]);
}

/// The slowest of a set of times against a limit that has to hold with the
/// design's margin (esp-openthread.md table 5). Between the two there is no
/// verdict: the time kept its limit in this run, and nothing says for how long.
pub fn within(budget: *const verdict.Budget, planned: u32) Verdict {
    const worst = budget.worst orelse return .no_verdict;
    return .of(worst.measured > budget.limit, worst.judged <= budget.limit and verdict.is_enough(budget.count, planned));
}

/// The slowest of some times against a limit, in ticks. The design's margin goes
/// on the time that the driver took, and `allowance` enters as it is.
pub fn within_limit(slowest: i32, allowance: i32, limit: i32, enough: bool) Verdict {
    const judged = slowest + verdict.margin_of(slowest) + allowance;
    return .of(slowest + allowance > limit, judged <= limit and enough);
}

/// From where the driver gives the mask up in an interrupt to where the main
/// program goes on: the exit of the vector table's code, and at most one pass of
/// the loop that waits for it.
pub const InterruptExits = struct {
    /// In CPU cycles.
    slowest: u32 = 0,
    samples: u32 = 0,
    /// Left out: another interrupt ran before the main program went on, and the
    /// time holds all of it.
    shared: u32 = 0,
    /// How often the driver had given the mask up at the last look.
    count: u32 = 0,

    pub const Look = struct {
        /// CPU cycles where the main program saw that the count had changed.
        now: u32,
        /// CPU cycles where the driver last gave the mask up, and the count, both
        /// read after `now`.
        left: u32,
        count: u32,
        /// The radio's was the last interrupt that the CPU took.
        radio_last: bool,
    };

    pub inline fn add(self: *InterruptExits, look: Look) void {
        const alone = look.count -% self.count == 1 and look.radio_last;
        self.count = look.count;
        if (!alone) {
            self.shared += 1;
            return;
        }
        self.slowest = @max(self.slowest, look.now -% look.left);
        self.samples += 1;
    }
};

/// Requests that an ACK went out for, against what the driver delivered. A
/// request that got neither was lost on air and says nothing.
pub const Deliveries = struct {
    /// The sender heard an ACK, so it does not know of the loss.
    undelivered: u32 = 0,
    repeated: u32 = 0,

    pub fn add(self: *Deliveries, count: usize, acked: bool) void {
        self.undelivered += @intFromBool(count == 0 and acked);
        self.repeated += @intFromBool(count > 1);
    }

    /// `judged`, unless a request was lost after its ACK or delivered twice.
    pub fn limit(self: Deliveries, judged: Verdict) Verdict {
        return if (self.undelivered + self.repeated != 0) .fail else judged;
    }
};

/// ACKs that the peer captured, octet by octet.
pub const Copies = struct {
    planned: u32,
    right: u32 = 0,
    wrong: u32 = 0,
    /// Delivered without an ACK.
    unsent: u32 = 0,

    pub fn verdict_of(self: Copies) Verdict {
        return .of(self.wrong + self.unsent != 0, verdict.is_enough(self.right, self.planned));
    }
};

/// What became of one request.
pub const Seen = struct {
    deliveries: u8,
    ack_sent: bool,
    /// The driver gave the ACK to the MAC.
    notified: bool,
    /// From the end of the request to the end of the ACK's SFD less the SHR, at
    /// the peer. Null if the peer heard none.
    turnaround_us: ?i32,
    /// The peer's driver took an ACK for the request in its own ACK wait, which
    /// says nothing more of its time.
    acked: bool = false,
    /// The END came where the case wanted it.
    reached: bool = true,
};

/// The turnarounds that count as on time.
pub const Band = struct {
    least: i32,
    most: i32,

    /// The standard's 12 symbols, and 1 more.
    pub const standard: Band = .{ .least = 192, .most = 208 };
    /// What the peer's captures round.
    const slack = 2;

    /// The band that `turnarounds` show.
    pub fn around(turnarounds: verdict.Range) Band {
        return .{
            .least = @intCast(@divFloor(turnarounds.min(), verdict.ticks_per_us) - slack),
            .most = @intCast(@divFloor(turnarounds.max(), verdict.ticks_per_us) + slack),
        };
    }

    fn holds(self: Band, us: i32) bool {
        return us >= self.least and us <= self.most;
    }
};

/// Airtime evidence from the peer for ACKs the DUT reported sending.
pub const Airtime = struct {
    band: Band,
    sent: u32 = 0,
    heard: u32 = 0,
    outside: u32 = 0,
    turnaround: verdict.Range = .{},

    pub const least = 8;

    pub fn add(self: *Airtime, seen: Seen) void {
        if (!seen.ack_sent) return;
        self.sent += 1;
        const us = seen.turnaround_us orelse return;
        self.heard += 1;
        self.time(us);
    }

    /// Judge the time of one more ACK that answered the same request.
    pub fn time(self: *Airtime, us: i32) void {
        self.turnaround.add(.at(@as(i64, us) * verdict.ticks_per_us));
        self.outside += @intFromBool(!self.band.holds(us));
    }

    pub fn result(self: Airtime) Verdict {
        return .of(self.outside != 0, self.heard >= least and verdict.is_enough(self.heard, self.sent));
    }
};

test "connected ACK airtime needs eight timed observations and rejects any outside the band" {
    var airtime: Airtime = .{ .band = .standard };
    airtime.add(with(on_time, "ack_sent", false));
    for (0..7) |_| airtime.add(on_time);
    try std.testing.expectEqual(@as(u32, 7), airtime.sent);
    try std.testing.expectEqual(@as(u32, 7), airtime.heard);
    try std.testing.expectEqual(.no_verdict, airtime.result());
    airtime.add(on_time);
    try std.testing.expectEqual(.pass, airtime.result());
    // The peer has to hear nine in ten of the ACKs that the driver reported.
    airtime.add(with(on_time, "turnaround_us", null));
    try std.testing.expectEqual(.no_verdict, airtime.result());
    airtime.add(on_time);
    try std.testing.expectEqual(.pass, airtime.result());
    var late = airtime;
    late.add(with(on_time, "turnaround_us", @as(?i32, Band.standard.most + 1)));
    try std.testing.expectEqual(.fail, late.result());
    // A second ACK to a request does not count as heard, but its time does.
    airtime.time(Band.standard.most + 1);
    try std.testing.expectEqual(@as(u32, 9), airtime.heard);
    try std.testing.expectEqual(.fail, airtime.result());
}

/// The ACKs of one case. Each has to be on time, or withheld with its frame
/// delivered.
pub const Answers = struct {
    expected: Expected,
    band: Band,
    /// Where another protocol shares the radio, it can cut an ACK that the
    /// driver has sent.
    shared: bool = false,
    reached: u32 = 0,
    sent: u32 = 0,
    heard: u32 = 0,
    withheld: u32 = 0,
    /// The END came at the place, and the driver delivered no frame.
    dropped: u32 = 0,
    cut: u32 = 0,
    /// Withheld or sent against `expected`.
    unexpected: u32 = 0,
    /// On air at another time, or without the driver's knowledge.
    stray: u32 = 0,
    /// Delivered twice, or not and yet with an ACK.
    misdelivered: u32 = 0,
    turnaround: verdict.Range = .{},

    pub const Expected = enum { sent, withheld, either };

    pub fn add(self: *Answers, seen: Seen) void {
        if (seen.turnaround_us) |us| {
            self.turnaround.add(.at(@as(i64, us) * verdict.ticks_per_us));
            self.heard += 1;
            self.stray += @intFromBool(!self.band.holds(us) or !seen.notified);
        } else if (seen.acked) {
            self.heard += 1;
            self.stray += @intFromBool(!seen.notified);
        }
        if (seen.deliveries != 1) {
            // A request that got lost on air says nothing.
            self.misdelivered += @intFromBool(seen.deliveries > 1 or seen.turnaround_us != null or seen.acked);
            self.dropped += @intFromBool(seen.deliveries == 0 and seen.reached);
            return;
        }
        self.sent += @intFromBool(seen.ack_sent);
        self.withheld += @intFromBool(!seen.notified);
        if (seen.notified != seen.ack_sent) {
            if (self.shared and seen.notified) self.cut += 1 else self.stray += 1;
        }
        if (!seen.reached) return;
        self.reached += 1;
        self.unexpected += @intFromBool(switch (self.expected) {
            .sent => !seen.notified,
            .withheld => seen.notified,
            .either => false,
        });
    }

    /// `least`: cases reached that a verdict needs. The peer misses some ACKs,
    /// never half of them.
    pub fn verdict_of(self: Answers, least: u32) Verdict {
        const wrong = self.unexpected + self.stray + self.misdelivered;
        return .of(wrong != 0, self.reached >= least and self.heard * 2 >= self.sent);
    }
};

const t = std.testing;
const drivers = @import("drivers");
const host_codec = drivers.ieee802154;

test "requests parse as what they are meant to be" {
    for (levels) |level| for (std.enums.values(Request.Kind)) |kind| {
        const request: Request = .{ .kind = kind, .level = level };
        var buffer: [protocol.max_frame_len]u8 = undefined;
        const bytes = request.template(host_codec, 0).write(&buffer, 0x5a);
        try t.expectEqual(request.len(host_codec), bytes.len);
        try t.expectEqual(0x5a, bytes[bytes.len - 1]);
        const header = try host_codec.frame.parse(bytes);
        try t.expect(header.version == 2 and header.sequence == null and header.ack_requested);
        try t.expectEqual(protocol.dut, header.destination.?.short);
        try t.expectEqual(level, if (header.security) |security| security.level else 0);
        if (kind == .costly) {
            try t.expect(header.frame_type == .command);
            try t.expectEqualSlices(u8, &table_peer, &header.source.?.extended);
        } else {
            try t.expect(header.frame_type == .data);
            try t.expectEqual(plain_peer, header.source.?.short);
        }
    };
}

test "the longest requests are found by their sequence number" {
    for ([_]protocol.Template{ (Request{ .kind = .short, .level = 3 }).longest(), longest_legacy() }, [_]bool{ false, true }) |template, legacy| {
        var buffer: [protocol.max_frame_len]u8 = undefined;
        const bytes = template.write(&buffer, 0x5a);
        try t.expectEqual(protocol.max_frame_len, bytes.len);
        try t.expectEqual(0x5a, bytes[sequence_at(&template)]);
        try t.expectEqual(legacy, is_legacy(&template));
        const header = try host_codec.frame.parse(bytes);
        try t.expectEqual(@as(u2, if (legacy) 0 else 2), header.version);
        try t.expect(header.ack_requested and header.frame_type == .data);
        try t.expectEqual(protocol.dut, header.destination.?.short);
        try t.expectEqual(plain_peer, header.source.?.short);
        try t.expectEqual(@as(?u8, if (legacy) 0x5a else null), header.sequence);
    }
}

test "an expected ACK depends on its request, its counter and its key" {
    const key: Key = .{ .bytes = @splat(0x22), .extended = .{ 1, 0, 0, 0, 0, 0, 0, 2 } };
    for (levels) |level| {
        var buffer: [protocol.max_frame_len]u8 = undefined;
        const request = (Request{ .kind = .short, .level = level }).template(host_codec, 0).write(&buffer, 1);
        var out: [max_ack_len]u8 = undefined;
        const bytes = expected_ack(host_codec, &out, request, &.{ .counter = 7 }, &key).?;
        const header = try host_codec.frame.parse(bytes);
        try t.expect(header.frame_type == .ack and header.version == 2);
        try t.expectEqual(plain_peer, header.destination.?.short);
        if (level == 0) {
            try t.expectEqual(6, bytes.len);
            continue;
        }
        try t.expectEqual(7, header.security.?.counter.?);
        try t.expectEqual(6 + 6 + host_codec.ccm.mic_len(level), bytes.len);
        var other: [max_ack_len]u8 = undefined;
        var changed = key;
        changed.bytes[15] ^= 1;
        const foreign = expected_ack(host_codec, &other, request, &.{ .counter = 7 }, &changed).?;
        try t.expect(!std.mem.eql(u8, bytes, foreign));
        try t.expectEqualSlices(u8, bytes[0..12], foreign[0..12]);
        try t.expectEqual(null, expected_ack(host_codec, &other, request, &.{}, &key));
    }
}

test "a late call reaches its guard with the END still ahead, inside the hold" {
    try t.expect(lead.late_call > lead.call_to_guard);
    try t.expect(lead.late_call < lead.hold);
}

test "a placed call has the mask before its first sample is due" {
    // The longest request, whose SFD can raise an interrupt.
    try t.expect(lead.placed_hold < (1 + protocol.max_frame_len + protocol.fcs_len) * 32 - 200);
    try t.expect(lead.placed_call < lead.placed_hold and lead.quiet_call < lead.quiet_hold);
    for (0..6) |i| {
        // The step has the rest of the budget.
        try t.expect(lead.answered_sample(i) < lead.answered_gap);
        try t.expect(lead.placed_call - lead.staging > lead.answered_sample(i));
        try t.expect(lead.quiet_call > lead.late_open_tail + 200);
    }
}

test "a hold in an open tail puts the END on either side of the limit" {
    for (0..5) |i| {
        // The call's own samples come before the END.
        try t.expect(lead.open_tail(i) > lead.sampling);
        try t.expect(lead.answered_tail(i) > lead.sampling and lead.answered_tail(i) < lead.open_tail(4));
        try t.expect(lead.open_tail(i) < 128);
    }
    try t.expect(lead.looked > lead.looking);
    // The sample before the hold is older than the ACK budget at the END.
    try t.expect(lead.late_open_tail > 128 + lead.sampling);
}

test "a launch behind a request leaves its ACK room" {
    // `own_ack_air_us`, the stage lead and the longer of the launch offsets.
    const least = 4_448 + 316 + 256;
    const end = 1_000_000;
    try t.expect(lead.launch(end, least) >= end + least + 100);
    // The longest TX is over before the window.
    try t.expect(end + lead.later_window > lead.launch(end, least) + (1 + protocol.max_frame_len + protocol.fcs_len) * 32);
}

test "the frames to another station are on air at the slots and over before what follows" {
    var buffer: [protocol.max_frame_len]u8 = undefined;
    const header = try host_codec.frame.parse(foreign_frame(1).write(&buffer, 0x5a));
    try t.expect(header.destination.?.short != protocol.dut and !header.ack_requested);
    // Up to the destination's last octet.
    try t.expect(lead.foreign_seen < (1 + 7) * 32);
    const rest = (1 + foreign_len + protocol.fcs_len) * 32 + 192;
    try t.expect(lead.foreign[0] - lead.foreign[1] > rest and lead.foreign[1] > rest);
    // The reject is served behind the frame, and its guard begins ahead of the
    // preamble.
    try t.expect(lead.foreign_over + 100 <= lead.foreign[1] - (1 + foreign_len + protocol.fcs_len) * 32);
    try t.expect(lead.foreign_over > 2 * lead.call_to_guard);
    // Either slot is due before its frame.
    try t.expect(lead.exhausted_submit - lead.foreign[0] > lead.call_to_guard + lead.first_backoff_slots * lead.backoff_slot);
    try t.expect(lead.foreign[0] - lead.foreign[1] > lead.call_to_guard + lead.second_backoff_slots * lead.backoff_slot + lead.foreign_seen);
}

test "a submitted TX listens in its backoff before the preamble, and mostly still does at it" {
    try t.expect(lead.submit > lead.call_to_guard + lead.rx_ramp);
    var listening: usize = 0;
    for (0..lead.first_backoff_slots + 1) |slots| listening += @intFromBool(slots * lead.backoff_slot > lead.submit);
    try t.expect(listening * 2 > lead.first_backoff_slots + 1);
}

test "every first slot of an early TX is due before the preamble" {
    try t.expect(lead.slot_submit > lead.call_to_guard + lead.first_backoff_slots * lead.backoff_slot);
}

test "the next window is asked for while the first is open" {
    try t.expect(lead.window_call > lead.window_start);
    try t.expect(lead.successor_call < lead.window_start);
    try t.expect(lead.successor_call > lead.window_end + lead.call_to_guard);
}

test "a MIC-32 of CCM* over the ACK of a short request" {
    // CCM* of IEEE 802.15.4 Annex B, with the AES of OpenSSL.
    const key: Key = .{ .bytes = @splat(0x22), .extended = .{ 1, 0, 0, 0, 0, 0, 0, 2 } };
    var buffer: [protocol.max_frame_len]u8 = undefined;
    const request = (Request{ .kind = .short, .level = 1 }).template(host_codec, 0).write(&buffer, 1);
    var out: [max_ack_len]u8 = undefined;
    const bytes = expected_ack(host_codec, &out, request, &.{ .counter = 7 }, &key).?;
    try t.expectEqualSlices(u8, &.{ 0x0a, 0x29, 0x34, 0x12, 4, 0, 0x09, 7, 0, 0, 0, 1 }, bytes[0..12]);
    try t.expectEqualSlices(u8, &.{ 0x2d, 0x14, 0xd4, 0xd0 }, bytes[12..]);
}

test "a time between its limit and the margin has no verdict" {
    for ([_]struct { i32, Verdict }{ .{ 900, .pass }, .{ 960, .no_verdict }, .{ 1024, .no_verdict }, .{ 1025, .fail } }) |case| {
        var budget: verdict.Budget = .{ .limit = 1024 };
        try t.expectEqual(.no_verdict, within(&budget, 1));
        budget.add(case[0]);
        try t.expectEqual(case[1], within(&budget, 1));
        try t.expectEqual(if (case[1] == .fail) Verdict.fail else .no_verdict, within(&budget, 20));
    }
}

test "a slowest time has the margin on what the driver took" {
    for ([_]struct { i32, i32, Verdict }{
        .{ 900, 0, .pass },
        .{ 960, 0, .no_verdict },
        .{ 1025, 0, .fail },
        // The allowance has no margin of its own.
        .{ 810, 128, .pass },
        .{ 820, 128, .no_verdict },
        .{ 897, 128, .fail },
    }) |case| {
        try t.expectEqual(case[2], within_limit(case[0], case[1], 1024, true));
        try t.expectEqual(if (case[2] == .fail) Verdict.fail else .no_verdict, within_limit(case[0], case[1], 1024, false));
    }
}

test "the exit of an interrupt is read without another one in it" {
    const cycles_per_us = 80;
    var exits: InterruptExits = .{ .count = 7 };
    exits.add(.{ .now = 1_000 + 2 * cycles_per_us, .left = 1_000, .count = 8, .radio_last = true });
    try t.expectEqual(InterruptExits{ .slowest = 2 * cycles_per_us, .samples = 1, .count = 8 }, exits);
    // A second one of the radio's, and one of another source.
    exits.add(.{ .now = 90 * cycles_per_us, .left = 80 * cycles_per_us, .count = 10, .radio_last = true });
    exits.add(.{ .now = 190 * cycles_per_us, .left = 100 * cycles_per_us, .count = 11, .radio_last = false });
    try t.expectEqual(InterruptExits{ .slowest = 2 * cycles_per_us, .samples = 1, .shared = 2, .count = 11 }, exits);
    // The slow exit of one alone counts, across the counters' wrap too, and
    // fails its limit.
    exits.count = std.math.maxInt(u32);
    exits.add(.{ .now = 60 * cycles_per_us, .left = 0 -% @as(u32, 30 * cycles_per_us), .count = 0, .radio_last = true });
    try t.expectEqual(90 * cycles_per_us, exits.slowest);
    const ticks = verdict.cycles_to_ticks_up(0, exits.slowest, cycles_per_us);
    try t.expectEqual(Verdict.fail, within_limit(ticks, 0, 32 * verdict.ticks_per_us, true));
}

test "copies need every ACK right and enough of them" {
    try t.expectEqual(.pass, (Copies{ .planned = 10, .right = 9 }).verdict_of());
    try t.expectEqual(.no_verdict, (Copies{ .planned = 10, .right = 8 }).verdict_of());
    try t.expectEqual(.fail, (Copies{ .planned = 10, .right = 9, .wrong = 1 }).verdict_of());
    try t.expectEqual(.fail, (Copies{ .planned = 10, .right = 9, .unsent = 1 }).verdict_of());
}

test "a request with an ACK is delivered exactly once" {
    for ([_]struct { usize, bool, Verdict }{
        .{ 1, true, .pass },
        // Lost on air, and an ACK that the peer missed.
        .{ 0, false, .pass },
        .{ 1, false, .pass },
        .{ 0, true, .fail },
        .{ 2, true, .fail },
        .{ 2, false, .fail },
    }) |case| {
        var deliveries: Deliveries = .{};
        deliveries.add(1, true);
        deliveries.add(case[0], case[1]);
        try t.expectEqual(case[2], deliveries.limit(.pass));
        try t.expectEqual(if (case[2] == .fail) Verdict.fail else .no_verdict, deliveries.limit(.no_verdict));
    }
}

const on_time: Seen = .{ .deliveries = 1, .ack_sent = true, .notified = true, .turnaround_us = 193 };
const withheld: Seen = .{ .deliveries = 1, .ack_sent = false, .notified = false, .turnaround_us = null };

fn judge(expected: Answers.Expected, shared: bool, list: []const Seen, least: u32) Verdict {
    var answers: Answers = .{ .expected = expected, .band = .standard, .shared = shared };
    for (list) |seen| answers.add(seen);
    return answers.verdict_of(least);
}

fn with(base: Seen, comptime field: []const u8, value: anytype) Seen {
    var seen = base;
    @field(seen, field) = value;
    return seen;
}

test "an ACK is on time or withheld, as the case expects it" {
    try t.expectEqual(.pass, judge(.either, false, &.{ on_time, withheld }, 2));
    try t.expectEqual(.no_verdict, judge(.either, false, &.{ on_time, withheld }, 3));
    try t.expectEqual(.fail, judge(.sent, false, &.{ on_time, withheld }, 1));
    try t.expectEqual(.fail, judge(.withheld, false, &.{ on_time, withheld }, 1));
    try t.expectEqual(.pass, judge(.sent, false, &.{on_time}, 1));
    try t.expectEqual(.pass, judge(.withheld, false, &.{withheld}, 1));
    // Where the END was not placed, the expectation does not count.
    try t.expectEqual(.pass, judge(.withheld, false, &.{ withheld, with(on_time, "reached", false) }, 1));
    try t.expectEqual(.no_verdict, judge(.sent, false, &.{with(on_time, "reached", false)}, 1));
}

test "an ACK on air out of its time, twice or unknown to the driver fails" {
    for ([_]i32{ 191, 209 }) |us|
        try t.expectEqual(.fail, judge(.either, false, &.{ on_time, with(on_time, "turnaround_us", @as(?i32, us)) }, 1));
    try t.expectEqual(.fail, judge(.either, false, &.{ on_time, with(withheld, "turnaround_us", @as(?i32, 193)) }, 1));
    try t.expectEqual(.fail, judge(.either, false, &.{ on_time, with(on_time, "deliveries", 2) }, 1));
    try t.expectEqual(.fail, judge(.either, false, &.{ on_time, with(on_time, "deliveries", 0) }, 1));
    // A request that nobody heard and an ACK that the peer missed.
    try t.expectEqual(.pass, judge(.either, false, &.{ on_time, with(withheld, "deliveries", 0) }, 1));
    const missed = with(on_time, "turnaround_us", null);
    try t.expectEqual(.pass, judge(.sent, false, &.{ on_time, missed }, 1));
    try t.expectEqual(.no_verdict, judge(.sent, false, &.{ on_time, missed, missed }, 1));
}

test "an ACK that the peer's driver took counts as heard, at no time of its own" {
    const legacy = with(with(on_time, "turnaround_us", null), "acked", true);
    try t.expectEqual(.pass, judge(.sent, false, &.{ legacy, legacy }, 2));
    try t.expectEqual(.no_verdict, judge(.sent, false, &.{ with(legacy, "acked", false), with(legacy, "acked", false) }, 2));
    try t.expectEqual(.fail, judge(.either, false, &.{ legacy, with(withheld, "acked", true) }, 1));
    try t.expectEqual(.fail, judge(.either, false, &.{ legacy, with(legacy, "deliveries", 0) }, 1));
}

test "only a shared radio may cut an ACK that was sent" {
    const cut = with(with(on_time, "ack_sent", false), "turnaround_us", null);
    try t.expectEqual(.fail, judge(.sent, false, &.{ on_time, cut }, 1));
    try t.expectEqual(.pass, judge(.sent, true, &.{ on_time, cut }, 1));
    try t.expectEqual(.fail, judge(.sent, true, &.{ on_time, with(withheld, "ack_sent", true) }, 1));
}

test "the band of measured turnarounds" {
    var range: verdict.Range = .{};
    range.add(.at(192 * verdict.ticks_per_us));
    range.add(.at(195 * verdict.ticks_per_us));
    try t.expectEqual(Band{ .least = 190, .most = 197 }, Band.around(range));
}
