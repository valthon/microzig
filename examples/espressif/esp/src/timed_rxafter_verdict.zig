//! Air times and verdicts for `selftest_ieee802154_timed_rxafter`, in
//! microseconds. A frame's place is the end of its SFD.
const std = @import("std");
const launch = @import("timed_launch_verdict.zig");
const Verdict = launch.Verdict;

pub const longest_len = 125;
const header_len = 12;
const preamble_us = 128;
/// Preamble and SFD.
const shr_us = preamble_us + 32;
/// The turnaround before an ACK, its SHR, its length and five bytes.
const ack_us = 192 + shr_us + 6 * 32;
/// The shortest time that the standard leaves between a frame, or its ACK, and
/// the next frame: the turnaround, or a SIFS.
const shortest_gap_us = 192;

/// The DUT's driver, from esp-openthread.md table 5, "TX terminal to idle RX":
/// from a terminal to its interrupt's entry, on to the receiver's start, and
/// through its ramp.
const service_latency_us = 64;
const terminal_us = 93;
/// The wait for an ACK, from the interrupt that sees the frame's end until the
/// driver stops it. The MAC can report the missing ACK sooner, or too late.
const ack_watchdog_us = 54 * 16 + 320;
/// The terminal of a wait that the driver stopped.
const unanswered_us = 159;
const rx_ramp_us = 146;
/// The launch stage of a timed TX.
const stage_lead_us = 316;

/// `late` is submitted this long before its time, less than its launch takes.
pub const late_call_us = 40;
/// How far an untimed SFD can be from its place, and from the driver's time of
/// it: the driver's service latency.
const untimed_error_us: u32 = service_latency_us;
/// The same for the peer's launch, and for a call at its time.
const launch_error_us: u32 = 24;

/// From the end of the SFD to the end of a frame with `len` bytes before its FCS.
pub fn air_us(len: u32) u32 {
    return (1 + len + 2) * 32;
}

/// How a TX ends, and what the peer does around it. Times count from the
/// case's origin, where the DUT's SFD is due. `busy` has the peer's carrier
/// there, and the DUT's SFD would be at the carrier's end.
pub const Exchange = enum {
    sent,
    acked,
    no_ack,
    /// The peer's own frame occupies the channel.
    busy,
    /// `tx_at_us` is too near for the launch.
    late,
    /// The driver stops the launch in its ramp.
    stopped,
    /// `sent`, but `set_rx_on_when_idle(false)` follows during the frame.
    withdrawn,

    /// Only a timed TX can miss its time.
    pub fn timed_only(self: Exchange) bool {
        return self == .late or self == .stopped;
    }

    /// The DUT's frame without its FCS.
    pub fn len(self: Exchange) u8 {
        return if (self == .withdrawn) longest_len else header_len;
    }

    /// Where the DUT's SFD is due.
    pub fn sfd_us(self: Exchange) u32 {
        return if (self == .busy) air_us(longest_len) else 0;
    }

    /// From the DUT's SFD, or from where it was due, to the end of what the
    /// standard makes the peer wait for.
    pub fn end_after_sfd_us(self: Exchange) u32 {
        return switch (self) {
            .sent, .withdrawn, .no_ack => air_us(self.len()),
            .acked => air_us(self.len()) + ack_us,
            .busy, .late, .stopped => 0,
        };
    }

    /// From that end to where the driver has to receive.
    ///
    /// No station knows when the sender's wait for an ACK ends, or that a
    /// launch was refused, so the standard sets no time after either. There the
    /// driver's own bound counts: how long its receiver may take to be up.
    fn first_gap_us(self: Exchange) u32 {
        return switch (self) {
            .sent, .withdrawn, .acked, .busy => shortest_gap_us,
            .no_ack => service_latency_us + ack_watchdog_us + service_latency_us + unanswered_us + rx_ramp_us,
            .late => stage_lead_us + terminal_us + rx_ramp_us - late_call_us,
            .stopped => 40,
        };
    }

    /// From that end to the first symbol of the peer's response. An untimed
    /// SFD is not exactly where it is due, so its response comes later. The
    /// peer gives up its receiver a launch lead before its frame, and its ACK
    /// has to end before that. After its own carrier it has to poll the end,
    /// listen again and submit the response, all before the response's launch
    /// lead. A frame that was never sent leaves nothing to wait for.
    fn gap_us(self: Exchange, timed: bool) u32 {
        return switch (self) {
            .sent, .withdrawn => shortest_gap_us + launch_error_us + if (timed) 0 else untimed_error_us,
            .acked => 560 + if (timed) 0 else untimed_error_us,
            .no_ack => self.first_gap_us() + if (timed) launch_error_us else untimed_error_us,
            .busy => 1_700,
            .late => self.first_gap_us() + launch_error_us,
            .stopped => 90,
        };
    }

    /// The response's SFD.
    pub fn response_us(self: Exchange, timed: bool) u32 {
        return self.sfd_us() + self.end_after_sfd_us() + self.gap_us(timed) + shr_us;
    }

    /// Whether a response at `after_sfd_us` tests what the case is about: legal,
    /// and soon enough.
    pub fn accepts(self: Exchange, after_sfd_us: i64) bool {
        const gap = after_sfd_us - self.end_after_sfd_us() - shr_us;
        const last: i64 = switch (self) {
            .sent, .withdrawn => 390,
            .acked => 700,
            // A receiver that is up a preamble after the bound misses it.
            .no_ack, .late => self.first_gap_us() + preamble_us,
            .busy => 1_800,
            .stopped => 200,
        };
        return self.first_gap_us() <= gap and gap <= last;
    }

    pub fn status(self: Exchange) Status {
        return switch (self) {
            .sent, .withdrawn => .sent,
            .acked => .acked,
            .no_ack => .no_ack,
            .busy => .channel_access_failure,
            .late, .stopped => .missed,
        };
    }
};

pub const Status = enum {
    sent,
    acked,
    no_ack,
    channel_access_failure,
    missed,
    other,

    /// The frame was sent, with an ACK or without.
    pub fn on_air(self: Status) bool {
        return switch (self) {
            .sent, .acked, .no_ack => true,
            .channel_access_failure, .missed, .other => false,
        };
    }
};

/// What both sides report of one attempt.
pub const Seen = struct {
    /// The DUT received the frame that the exchange is timed from.
    anchored: bool = true,
    /// The peer sent its carrier, if the case has one.
    carried: bool = true,
    status: Status,
    /// The peer's response after the DUT's SFD, or after where it was due, on
    /// the DUT's clock. Null: the peer did not send it.
    response_after_us: ?i64,
    deliveries: usize,
    /// The driver says that it acknowledged the response.
    ack_sent: bool,
    /// The peer received that ACK.
    peer_acked: bool,
    /// The driver receives after the exchange, without a call for it.
    receiving: bool,
    /// Ordinary RX receives the peer's frame after the exchange.
    proofs: bool,

    /// The attempt ended before the DUT sent.
    pub const unanchored: Seen = .{
        .anchored = false,
        .status = .other,
        .response_after_us = null,
        .deliveries = 0,
        .ack_sent = false,
        .peer_acked = false,
        .receiving = false,
        .proofs = false,
    };
};

/// Why an attempt did not test its case.
pub const Unusable = enum {
    /// The frame that the exchange is timed from did not arrive.
    anchor,
    /// The TX ended in another way than the case needs.
    status,
    /// The peer did not send its carrier.
    carrier,
    /// The peer did not send its response.
    response,
    /// The response was outside the accepted time.
    gap,
    /// Ordinary RX did not receive the peer after the exchange.
    proof,
};

pub const Outcome = union(enum) {
    right,
    /// The attempt tested the case, and the response did not arrive as it
    /// should. A frame lost on air can explain it.
    missed,
    unusable: Unusable,
    /// Nothing but the driver explains it: final.
    wrong,

    pub fn text(self: Outcome) []const u8 {
        return switch (self) {
            .unusable => |reason| @tagName(reason),
            else => @tagName(self),
        };
    }
};

/// `listening`: the case expects RX after the terminal.
pub fn judge(exchange: Exchange, listening: bool, seen: Seen) Outcome {
    if (!seen.anchored) return .{ .unusable = .anchor };
    if (seen.deliveries > @intFromBool(listening)) return .wrong;
    if (seen.deliveries == 1 and !seen.ack_sent) return .wrong;
    if (seen.peer_acked and seen.deliveries == 0) return .wrong;
    if (seen.status != exchange.status()) return .{ .unusable = .status };
    if (seen.receiving != listening) return .wrong;
    if (!seen.carried) return .{ .unusable = .carrier };
    const response = seen.response_after_us orelse return .{ .unusable = .response };
    if (!exchange.accepts(response)) return .{ .unusable = .gap };
    if (!seen.proofs) return .{ .unusable = .proof };
    if (!listening) return .right;
    return if (seen.deliveries == 1 and seen.peer_acked) .right else .missed;
}

/// The attempts at one case.
pub const Tries = struct {
    wanted: u32,
    limit: u32,
    made: u32 = 0,
    usable: u32 = 0,
    right: u32 = 0,
    wrong: bool = false,
    unusable: std.EnumArray(Unusable, u32) = .initFill(0),

    pub fn more(self: Tries) bool {
        return !self.wrong and self.usable < self.wanted and self.made < self.limit;
    }

    pub fn add(self: *Tries, outcome: Outcome) void {
        self.made += 1;
        switch (outcome) {
            .right => {
                self.usable += 1;
                self.right += 1;
            },
            .missed => self.usable += 1,
            .unusable => |reason| self.unusable.getPtr(reason).* += 1,
            .wrong => self.wrong = true,
        }
    }

    pub fn verdict(self: Tries) Verdict {
        if (self.wrong) return .fail;
        if (self.usable < self.wanted) return .no_verdict;
        return if (launch.is_enough(self.right, self.usable)) .pass else .fail;
    }
};

/// Prints how often each value of `Enum` was counted.
pub fn Counts(comptime Enum: type) type {
    return struct {
        of: *const std.EnumArray(Enum, u32),

        pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            for (std.enums.values(Enum), 0..) |value, i| {
                try writer.print("{s}{s}={d}", .{ if (i == 0) "" else " ", @tagName(value), self.of.get(value) });
            }
        }
    };
}

/// Where an energy scan's only burst is.
pub const Burst = enum {
    /// Near the scan's start.
    early,
    /// Past its middle: past 16 bits of symbols in a scan of two seconds.
    middle,
    /// Near its end.
    late,
    /// After the scan.
    control,

    /// The burst's SFD after the start of a scan of `duration_us`.
    pub fn at_us(self: Burst, duration_us: u32) u32 {
        return switch (self) {
            .early => 20_000,
            .middle => duration_us / 5 * 3,
            .late => duration_us - 100_000,
            .control => duration_us + 50_000,
        };
    }
};

pub const Terminal = enum { done, failed, none };

/// The MAC's level register, read again and again during a scan. ESP-IDF reads
/// it only at the scan's end, so whether it follows a running scan is itself a
/// result.
pub const Levels = struct {
    /// What it read first, which can be the scan before.
    first: ?i8 = null,
    last: i8 = 0,
    changes: u32 = 0,
    /// The highest value before the burst, and the highest from the burst on.
    /// Neither has a value from before the first change.
    before: ?i8 = null,
    from: ?i8 = null,

    pub fn add(self: *Levels, level: i8, burst_begun: bool) void {
        if (self.first == null) {
            self.first = level;
        } else self.changes += @intFromBool(level != self.last);
        self.last = level;
        if (self.changes == 0) return;
        const highest = if (burst_begun) &self.from else &self.before;
        highest.* = @max(highest.* orelse level, level);
    }
};

pub const Scan = struct {
    terminal: Terminal,
    peak_dbm: i8 = 0,
    called_us: u64 = 0,
    /// From just before the call to the terminal's poll.
    since_call_us: u64 = 0,
    /// From the driver's start command to its service of the scan's end. Null:
    /// it has no record.
    served_us: ?u64 = null,
    /// The burst's SFD after the call, by the peer's log. Null: not sent.
    burst_us: ?i64 = null,
    levels: Levels = .{},

    /// The scan ended before `duration_us` was over. The poll can come later
    /// than the end that it reports, so the driver's record counts as well.
    pub fn ended_early(self: Scan, duration_us: u32) bool {
        return @min(self.since_call_us, self.served_us orelse self.since_call_us) < duration_us;
    }

    /// The peer sent the whole burst while the MAC scanned.
    pub fn has_burst(self: Scan, duration_us: u32) bool {
        const at = self.burst_us orelse return false;
        return at >= 1_000 and at + air_us(longest_len) + 500 <= duration_us;
    }
};

pub const ScanOutcome = enum {
    /// The time is right, and the peak shows the burst, or none in a control.
    right,
    /// The terminal is no `energy_scan_done`.
    not_done,
    /// Before the programmed time was over.
    early,
    /// The driver served the scan's end after the time that the design allows.
    late,
    /// The level register follows the scan and did not rise at a burst that was
    /// on air during the scan.
    missed,
    /// It rose at the burst, but the peak is below the burst's level.
    low,
    /// The peak does not show the burst, and the register did not follow the
    /// scan: this does not say when the MAC measured.
    unseen,
    /// The level was as high without the burst: another sender's.
    masked,
    /// The peer did not send the burst, or not in its place.
    no_burst,
    /// The driver has no record of the scan's times.
    no_times,

    /// It decides the case against the driver or the MAC. The outcomes after
    /// `missed` say too little.
    pub fn is_wrong(self: ScanOutcome) bool {
        return switch (self) {
            .not_done, .early, .late, .missed => true,
            else => false,
        };
    }
};

/// How far a peak may be from the burst's own level and still show it, and how
/// far below it a scan without a burst has to stay.
const burst_tolerance_db = 6;
const quiet_db = 10;

/// `reference_dbm`: the peak of short scans with the same burst. `slack_us`: the
/// ramp and the service that the design allows after the duration.
pub fn judge_scan(burst: Burst, scan: Scan, duration_us: u32, reference_dbm: i8, slack_us: u32) ScanOutcome {
    if (scan.terminal != .done) return .not_done;
    if (scan.ended_early(duration_us)) return .early;
    if ((scan.served_us orelse return .no_times) > duration_us + slack_us) return .late;
    const shown = shows_burst(scan, reference_dbm);
    if (burst == .control) {
        const after = scan.burst_us != null and scan.burst_us.? > duration_us + slack_us;
        return if (!after) .no_burst else if (shown == false) .right else .masked;
    }
    if (!scan.has_burst(duration_us)) return .no_burst;
    const levels = scan.levels;
    if (levels.before) |before| if (@as(i16, reference_dbm) - before < quiet_db) return .masked;
    if (shown == true) return .right;
    const before = levels.before orelse return .unseen;
    const from = levels.from orelse return .missed;
    return if (@as(i16, from) - before >= quiet_db) .low else .missed;
}

/// Whether the peak is at the burst's level or clear below it. Null: between
/// the two.
pub fn shows_burst(scan: Scan, reference_dbm: i8) ?bool {
    const below = @as(i16, reference_dbm) - scan.peak_dbm;
    if (below <= burst_tolerance_db) return true;
    return if (below >= quiet_db) false else null;
}

/// A reference that stands clear of the idle channel.
pub fn reference_usable(reference_dbm: i8, idle_dbm: i8) bool {
    return @as(i16, reference_dbm) - idle_dbm >= quiet_db + burst_tolerance_db;
}

/// The scans of one case.
pub const Scans = struct {
    wanted: u32,
    limit: u32,
    outcomes: std.EnumArray(ScanOutcome, u32) = .initFill(0),

    pub fn add(self: *Scans, outcome: ScanOutcome) void {
        self.outcomes.getPtr(outcome).* += 1;
    }

    fn wrong(self: Scans) u32 {
        var count: u32 = 0;
        for (std.enums.values(ScanOutcome)) |outcome| if (outcome.is_wrong()) {
            count += self.outcomes.get(outcome);
        };
        return count;
    }

    pub fn made(self: Scans) u32 {
        var count: u32 = 0;
        for (self.outcomes.values) |value| count += value;
        return count;
    }

    /// A wrong scan does not end the case: how often it happens is part of the
    /// answer.
    pub fn more(self: Scans) bool {
        return self.outcomes.get(.right) + self.wrong() < self.wanted and self.made() < self.limit;
    }

    pub fn verdict(self: Scans) Verdict {
        return .of(self.wrong() != 0, self.outcomes.get(.right) >= self.wanted);
    }
};

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "a response is due after the shortest legal gap and accepted there" {
    for (std.enums.values(Exchange)) |exchange| for ([_]bool{ true, false }) |timed| {
        if (!timed and exchange.timed_only()) continue;
        const response = exchange.response_us(timed) - exchange.sfd_us();
        try expect(exchange.accepts(response));
        const spare: i64 = if (timed) launch_error_us else untimed_error_us;
        try expect(exchange.accepts(response - spare) and exchange.accepts(response + spare));
        if (exchange != .stopped) try expect(!exchange.accepts(exchange.end_after_sfd_us() + shortest_gap_us + shr_us - 1));
        // Sooner than the driver has to be ready it would accuse the driver.
        try expect(!exchange.accepts(exchange.end_after_sfd_us() + exchange.first_gap_us() + shr_us - 1));
        try expect(!exchange.accepts(response + 500));
    };
}

test "air times follow the 2450 MHz PHY" {
    try expectEqual(4_096, air_us(longest_len));
    // A header alone and its ACK.
    try expectEqual(480 + 544, Exchange.acked.end_after_sfd_us());
}

const heard: Seen = .{
    .status = .sent,
    .response_after_us = 480 + 216 + 160,
    .deliveries = 1,
    .ack_sent = true,
    .peer_acked = true,
    .receiving = true,
    .proofs = true,
};
const silent: Seen = .{
    .status = .sent,
    .response_after_us = 480 + 216 + 160,
    .deliveries = 0,
    .ack_sent = false,
    .peer_acked = false,
    .receiving = false,
    .proofs = true,
};

fn changed(base: Seen, comptime field: []const u8, value: @FieldType(Seen, field)) Seen {
    var seen = base;
    @field(seen, field) = value;
    return seen;
}

/// The changes to a good attempt that leave it without a test of its case.
fn spoiled(base: Seen) [7]struct { Unusable, Seen } {
    return .{
        .{ .anchor, .unanchored },
        .{ .status, changed(base, "status", .acked) },
        .{ .carrier, changed(base, "carried", false) },
        .{ .response, changed(base, "response_after_us", null) },
        .{ .gap, changed(base, "response_after_us", 480 + 100 + 160) },
        .{ .gap, changed(base, "response_after_us", 480 + 1_000 + 160) },
        .{ .proof, changed(base, "proofs", false) },
    };
}

test "a response counts only if it was received once, acknowledged, and could have been missed" {
    try expectEqual(.right, judge(.sent, true, heard));
    try expectEqual(.wrong, judge(.sent, true, changed(heard, "deliveries", 2)));
    try expectEqual(.wrong, judge(.sent, true, changed(heard, "ack_sent", false)));
    try expectEqual(.wrong, judge(.sent, true, changed(heard, "receiving", false)));
    // The ACK can be lost, and so can the response.
    try expectEqual(.missed, judge(.sent, true, changed(heard, "peer_acked", false)));
    try expectEqual(.missed, judge(.sent, true, changed(silent, "receiving", true)));
    // An ACK without a delivery is the driver's.
    try expectEqual(.wrong, judge(.sent, true, changed(heard, "deliveries", 0)));
    for (spoiled(heard)) |case| try expectEqual(Outcome{ .unusable = case[0] }, judge(.sent, true, case[1]));
}

test "a control hears nothing and leaves the receiver off" {
    try expectEqual(.right, judge(.sent, false, silent));
    try expectEqual(.wrong, judge(.sent, false, heard));
    try expectEqual(.wrong, judge(.sent, false, changed(silent, "receiving", true)));
    try expectEqual(.wrong, judge(.sent, false, changed(silent, "peer_acked", true)));
    // Silence proves nothing if the peer was silent or could not be heard.
    for (spoiled(silent)) |case| try expectEqual(Outcome{ .unusable = case[0] }, judge(.sent, false, case[1]));
}

test "one lost response in ten passes, more fail, and unusable attempts decide nothing" {
    var tries: Tries = .{ .wanted = 10, .limit = 20 };
    for (0..9) |_| tries.add(.right);
    tries.add(.missed);
    try expect(!tries.more());
    try expectEqual(.pass, tries.verdict());

    tries = .{ .wanted = 10, .limit = 20 };
    for (0..8) |_| tries.add(.right);
    for (0..2) |_| tries.add(.missed);
    try expectEqual(.fail, tries.verdict());

    tries = .{ .wanted = 10, .limit = 20 };
    for (0..9) |_| tries.add(.right);
    tries.add(.{ .unusable = .gap });
    while (tries.more()) tries.add(.{ .unusable = .anchor });
    try expectEqual(20, tries.made);
    try expectEqual(.no_verdict, tries.verdict());
    // The log says why.
    try std.testing.expectFmt("anchor=10 status=0 carrier=0 response=0 gap=1 proof=0", "{f}", .{Counts(Unusable){ .of = &tries.unusable }});

    tries.add(.wrong);
    try expect(!tries.more());
    try expectEqual(.fail, tries.verdict());
}

const scan_duration = 2_000_000;

/// A scan with its burst in place, on a register that follows it.
fn good_scan(burst: Burst) Scan {
    return .{
        .terminal = .done,
        .peak_dbm = if (burst == .control) -88 else -42,
        .since_call_us = scan_duration + 380,
        .served_us = scan_duration + 180,
        .burst_us = burst.at_us(scan_duration),
        .levels = .{ .first = -42, .last = -90, .changes = 9, .before = -88, .from = -42 },
    };
}

fn judge_good(burst: Burst, scan: Scan) ScanOutcome {
    return judge_scan(burst, scan, scan_duration, -40, 226);
}

test "a scan is judged by its terminal, its times and its burst" {
    for (std.enums.values(Burst)) |burst| {
        try expectEqual(.right, judge_good(burst, good_scan(burst)));

        // A wrong time needs no burst.
        var scan = good_scan(burst);
        scan.burst_us = null;
        try expectEqual(.no_burst, judge_good(burst, scan));
        scan.served_us = null;
        try expectEqual(.no_times, judge_good(burst, scan));
        scan.served_us = scan_duration + 227;
        try expectEqual(.late, judge_good(burst, scan));
        // The poll alone came late enough.
        scan.served_us = scan_duration - 1;
        try expectEqual(.early, judge_good(burst, scan));
        scan.served_us = scan_duration;
        try expectEqual(.no_burst, judge_good(burst, scan));
        scan.since_call_us = 1_048_560;
        try expectEqual(.early, judge_good(burst, scan));
        scan.terminal = .failed;
        try expectEqual(.not_done, judge_good(burst, scan));
    }
}

test "a scan with a burst counts only if the burst was in it, and a control's was not" {
    for ([_]?i64{ null, 900, scan_duration - 4_000, scan_duration + 10 }) |at| {
        var scan = good_scan(.late);
        scan.burst_us = at;
        try expectEqual(.no_burst, judge_good(.late, scan));
    }
    var scan = good_scan(.control);
    scan.burst_us = scan_duration + 100;
    try expectEqual(.no_burst, judge_good(.control, scan));
}

test "a peak without the burst is the MAC's only if its register followed the scan" {
    for ([_]Burst{ .early, .middle, .late }) |burst| {
        // The register never moved, so the peak alone speaks.
        var scan = good_scan(burst);
        scan.levels = .{ .first = -42, .last = -42 };
        try expectEqual(.right, judge_good(burst, scan));
        scan.peak_dbm = -80;
        try expectEqual(.unseen, judge_good(burst, scan));
        // It moved, and not at the burst.
        scan.levels = .{ .changes = 3, .before = -82, .from = -80 };
        try expectEqual(.missed, judge_good(burst, scan));
        scan.levels.from = null;
        try expectEqual(.missed, judge_good(burst, scan));
        // It moved at the burst, to less than the burst's level.
        scan.levels = .{ .changes = 3, .before = -90, .from = -60 };
        scan.peak_dbm = -60;
        try expectEqual(.low, judge_good(burst, scan));
        // It was high already.
        scan = good_scan(burst);
        scan.levels.before = -45;
        try expectEqual(.masked, judge_good(burst, scan));
    }
    var control = good_scan(.control);
    control.peak_dbm = -48;
    try expectEqual(.masked, judge_good(.control, control));
}

test "the level register counts from its first change" {
    var levels: Levels = .{};
    // Left from the scan before.
    for (0..3) |_| levels.add(-40, false);
    try expectEqual(null, levels.before);
    for ([_]i8{ -95, -91, -94 }) |level| levels.add(level, false);
    for ([_]i8{ -94, -50, -92 }) |level| levels.add(level, true);
    try expectEqual(Levels{ .first = -40, .last = -92, .changes = 5, .before = -91, .from = -50 }, levels);
}

test "scans that say too little decide nothing, and a wrong one fails its case" {
    var scans: Scans = .{ .wanted = 2, .limit = 4 };
    scans.add(.right);
    while (scans.more()) scans.add(.low);
    try expectEqual(4, scans.made());
    try expectEqual(.no_verdict, scans.verdict());

    for (std.enums.values(ScanOutcome)) |outcome| {
        scans = .{ .wanted = 2, .limit = 4 };
        scans.add(outcome);
        // The case goes on after a wrong scan.
        try expect(scans.more());
        while (scans.more()) scans.add(.right);
        try expectEqual(@as(Verdict, if (outcome.is_wrong()) .fail else .pass), scans.verdict());
    }
}

test "a burst past the middle of two seconds is past 65,535 symbols" {
    try expect(Burst.middle.at_us(2_000_000) > 1_048_560);
    for ([_]u32{ 1_048_560, 2_000_000, 65_535_000 }) |duration| {
        try expect(Burst.early.at_us(duration) < Burst.middle.at_us(duration));
        try expect(Burst.middle.at_us(duration) < Burst.late.at_us(duration));
    }
}

test "a reference has to stand clear of the idle channel" {
    try expect(reference_usable(-40, -95));
    try expect(!reference_usable(-80, -95));
}
