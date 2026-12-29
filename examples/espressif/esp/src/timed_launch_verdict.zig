//! Verdict arithmetic for `selftest_ieee802154_timed`. Times are DUT radio
//! clock ticks, 1/16 microsecond, unless the name says otherwise.
const std = @import("std");

pub const ticks_per_us = 16;

/// A plan's first frame after its command, and the next one after it.
pub const first_us = 30_000;
pub const step_us = 10_000;
/// DUT launches in the peer's log are numbered from here, clear of the
/// peer's own frames.
pub const launch_base = 100;

/// A check passes only on a measurement that resolves its limit.
pub const Verdict = enum {
    pass,
    fail,
    no_verdict,

    /// `broken`: a measurement lies wholly past the limit. `decided`: enough
    /// measurements were made and none contains the limit.
    pub fn of(broken: bool, decided: bool) Verdict {
        if (broken) return .fail;
        return if (decided) .pass else .no_verdict;
    }

    pub fn text(self: Verdict) []const u8 {
        return switch (self) {
            .pass => "PASS",
            .fail => "FAIL",
            .no_verdict => "NO VERDICT",
        };
    }

    /// The verdict of a measuring image, whose driver may run under an
    /// override: it never passes a check.
    pub fn demoted(self: Verdict) Verdict {
        return if (self == .pass) .no_verdict else self;
    }
};

/// Collect the planned readings despite arbitration. Plans may finish a
/// batch already on air, so every reading from the last batch counts too.
pub const Replacement = struct {
    wanted: u32,
    attempts: u32 = 0,
    readings: u32 = 0,
    taken: u32 = 0,
    unexplained: u32 = 0,
    contradictions: u32 = 0,

    /// Twice the number of attempts needed at a 75% loss rate.
    pub const attempt_factor = 8;
    pub const Sample = enum {
        read,
        /// Arbitration took a frame of it.
        taken,
        /// A frame was lost on air without a recorded break.
        unexplained,
        /// The driver's report and the evidence exclude each other.
        contradiction,
        unmeasured,
        peer_lost,
    };

    pub fn more(self: Replacement) bool {
        return self.readings < self.wanted and self.attempts < self.wanted * attempt_factor;
    }

    pub fn record(self: *Replacement, sample: Sample) void {
        self.attempts += 1;
        switch (sample) {
            .read => self.readings += 1,
            .taken => self.taken += 1,
            .unexplained => self.unexplained += 1,
            .contradiction => self.contradictions += 1,
            .unmeasured, .peer_lost => {},
        }
    }

    /// Collection aims at the whole plan. The readings in hand when the
    /// attempts are spent count from the share every other criterion needs.
    pub fn result(self: Replacement, criterion: Verdict) Verdict {
        return .of(self.is_refuted() or criterion == .fail, self.is_covered() and criterion == .pass);
    }

    /// Air loses a frame now and then without any partner. Only what was heard
    /// says how good the air is: attempts that arbitration took add nothing.
    pub fn allowed_losses(self: Replacement) u32 {
        return 1 + self.readings / 20;
    }

    fn is_refuted(self: Replacement) bool {
        return self.contradictions != 0 or self.unexplained > self.allowed_losses();
    }

    pub fn is_covered(self: Replacement) bool {
        return is_enough(self.readings, self.wanted);
    }
};

/// Allow for the peer's scheduled SFD position and the two clocks.
pub const frame_slack_us = 150;

/// How long before the end of a frame's SFD the break that lost it can have
/// come. After a break the driver keeps RX closed for `rx_hold_us`, then starts
/// it again (esp-ieee802154-coex.md, "RX break hold"). A frame that begins
/// meanwhile is lost to that break and draws none of its own.
pub fn break_lead_us(rx_hold_us: u32) u32 {
    // The vendor's RX ramp of 146 us, and the service of the break and restart.
    const restart_us = 250;
    return rx_hold_us + restart_us + shr_us + frame_slack_us;
}

/// Evidence for each required frame is independent. A recorded break can
/// explain only the frame it belongs to.
pub const FrameEvidence = struct {
    pub const State = enum { present, missing, unknown, unmeasured };

    state: State,
    arbiter_loss: bool = false,

    pub fn reference(sent: bool, delivered: bool, latched: bool, arbiter_loss: bool) FrameEvidence {
        return .{
            .state = if (delivered and !latched) .unmeasured else if (!sent) .unknown else if (!latched) .missing else .present,
            .arbiter_loss = arbiter_loss,
        };
    }
};

pub fn sample_verdict(contradiction: bool, complete: bool, frames: []const FrameEvidence) Replacement.Sample {
    if (contradiction) return .contradiction;
    if (complete) for (frames) |frame| if (frame.state == .unknown) return .contradiction;
    var taken = false;
    var unmeasured = false;
    for (frames) |frame| switch (frame.state) {
        .present => {},
        .missing => {
            if (!frame.arbiter_loss) return .unexplained;
            taken = true;
        },
        .unknown => {},
        .unmeasured => unmeasured = true,
    };
    if (taken) return .taken;
    if (!complete) return .peer_lost;
    return if (unmeasured) .unmeasured else .read;
}

pub const AckSample = struct {
    deliveries: u8,
    peer_sent: bool,
    peer_failed: bool,
    peer_heard_ack: bool,
    dut_sent_ack: bool,
    notified: ?bool,
    data_break: bool,
    ack_break: bool,

    pub fn classify(self: AckSample, complete: bool) Replacement.Sample {
        if (self.deliveries == 0) return sample_verdict(
            self.peer_heard_ack or self.dut_sent_ack or self.peer_failed,
            complete,
            &.{.{ .state = if (self.peer_sent) .missing else .unknown, .arbiter_loss = self.data_break }},
        );
        const missing = !self.dut_sent_ack or self.notified == null;
        // The request arrived, so air does not explain an ACK that was not sent.
        const contradiction = self.deliveries != 1 or !(self.notified orelse true) or
            (missing and (self.peer_heard_ack or self.dut_sent_ack or !self.ack_break));
        return sample_verdict(contradiction, complete, &.{.{
            .state = if (missing) .missing else .present,
            .arbiter_loss = self.ack_break,
        }});
    }
};

pub fn ack_sample_result(kinds: []const Replacement, criterion: Verdict) Verdict {
    var enough = criterion == .pass;
    for (kinds) |kind| {
        if (kind.is_refuted()) return .fail;
        enough = enough and kind.is_covered();
    }
    return .of(criterion == .fail, enough);
}

test "ACK evidence defeats a break excuse even with partial logs" {
    const base: AckSample = .{
        .deliveries = 1,
        .peer_sent = true,
        .peer_failed = false,
        .peer_heard_ack = false,
        .dut_sent_ack = false,
        .notified = null,
        .data_break = true,
        .ack_break = true,
    };
    for ([_]bool{ false, true }) |complete| {
        try std.testing.expectEqual(.taken, base.classify(complete));
        var sample = base;
        sample.peer_heard_ack = true;
        try std.testing.expectEqual(.contradiction, sample.classify(complete));
        sample.deliveries = 0;
        try std.testing.expectEqual(.contradiction, sample.classify(complete));
        sample = base;
        sample.dut_sent_ack = true;
        try std.testing.expectEqual(.contradiction, sample.classify(complete));
        sample = base;
        sample.ack_break = false;
        try std.testing.expectEqual(.contradiction, sample.classify(complete));
    }
}

test "ACK coverage needs nine in ten of each template" {
    var kinds = [_]Replacement{ .{ .wanted = 24, .readings = 48 }, .{ .wanted = 24 } };
    try std.testing.expectEqual(.no_verdict, ack_sample_result(&kinds, .pass));
    kinds[1].readings = 21;
    try std.testing.expectEqual(.no_verdict, ack_sample_result(&kinds, .pass));
    kinds[1].readings = 22;
    try std.testing.expectEqual(.pass, ack_sample_result(&kinds, .pass));
    kinds[1].contradictions = 1;
    try std.testing.expectEqual(.fail, ack_sample_result(&kinds, .pass));
}

test "partial log preserves proven ACK and anchor losses and invalid launch mapping" {
    const missing: FrameEvidence = .{ .state = .missing };
    const unknown: FrameEvidence = .{ .state = .unknown };
    const taken: FrameEvidence = .{ .state = .missing, .arbiter_loss = true };
    try std.testing.expectEqual(.unexplained, sample_verdict(false, false, &.{missing}));
    try std.testing.expectEqual(.unexplained, sample_verdict(false, false, &.{ missing, unknown }));
    try std.testing.expectEqual(.contradiction, sample_verdict(true, false, &.{ taken, unknown }));
    try std.testing.expectEqual(.peer_lost, sample_verdict(false, false, &.{unknown}));
    var samples: Replacement = .{ .wanted = 1 };
    samples.record(sample_verdict(false, false, &.{.{ .state = .present }}));
    try std.testing.expect(samples.more());
    var tally: Tally = .{ .lost = error.NoPeerLog };
    tally.replace_incomplete_log();
    try std.testing.expect(tally.lost == null);
    tally.lost = error.NoPeer;
    tally.replace_incomplete_log();
    try std.testing.expectEqual(error.NoPeer, tally.lost.?);
    samples.record(sample_verdict(false, true, &.{.{ .state = .present }}));
    try std.testing.expectEqual(.pass, samples.result(.pass));
}

test "a trailing reference break does not excuse an unheard launch" {
    const trailing: FrameEvidence = .{ .state = .missing, .arbiter_loss = true };
    try std.testing.expectEqual(.unexplained, sample_verdict(false, true, &.{ trailing, .{ .state = .missing } }));
    try std.testing.expectEqual(.taken, sample_verdict(false, true, &.{ trailing, .{ .state = .present } }));
}

test "replacement keeps readings at zero, half and three quarters arbitration loss" {
    for ([_]u32{ 1, 2, 4 }) |stride| {
        var samples: Replacement = .{ .wanted = 16 };
        while (samples.more()) samples.record(if (samples.attempts % stride == stride - 1) .read else .taken);
        try std.testing.expectEqual(16 * stride, samples.attempts);
        try std.testing.expectEqual(16 * (stride - 1), samples.taken);
        try std.testing.expectEqual(.pass, samples.result(.pass));
    }
}

test "launch rows at the attempt bound need nine in ten readings" {
    for ([_]struct { u32, Verdict }{ .{ 71, .no_verdict }, .{ 72, .pass }, .{ 79, .pass } }) |case| {
        var samples: Replacement = .{ .wanted = 80 };
        while (samples.more()) samples.record(if (samples.readings < case[0]) .read else .taken);
        try std.testing.expectEqual(640, samples.attempts);
        try std.testing.expectEqual(case[1], samples.result(.pass));
        samples.record(.contradiction);
        try std.testing.expectEqual(.fail, samples.result(.pass));
    }
}

test "a missing last page takes nothing from a mode that has its readings" {
    var direct: Replacement = .{ .wanted = 80, .attempts = 632, .readings = 80 };
    var chained: Replacement = .{ .wanted = 80, .attempts = 632, .readings = 60 };
    var tally: Tally = .{ .measuring = true, .lost = error.NoPeerLog };
    for (0..8) |_| {
        for ([_]*Replacement{ &direct, &chained }) |samples|
            samples.record(sample_verdict(false, tally.lost == null, &.{.{ .state = .unknown }}));
    }
    try std.testing.expect(!direct.more() and !chained.more());
    tally.replace_incomplete_log();
    _ = tally.count(direct.result(.pass));
    try std.testing.expectEqual(0, tally.unmet);
    _ = tally.count(chained.result(.pass));
    try std.testing.expectEqual(1, tally.unmet);
    try tally.end_case();
}

test "replacement stops at its bound and retains definite failures" {
    var samples: Replacement = .{ .wanted = 16 };
    while (samples.more()) samples.record(if (samples.attempts == 1) .read else .taken);
    try std.testing.expectEqual(16 * Replacement.attempt_factor, samples.attempts);
    try std.testing.expectEqual(.no_verdict, samples.result(.pass));
    try std.testing.expectEqual(.fail, samples.result(.fail));
    var all_taken: Replacement = .{ .wanted = 16 };
    while (all_taken.more()) all_taken.record(.taken);
    try std.testing.expectEqual(all_taken.attempts, all_taken.taken);
    try std.testing.expectEqual(.no_verdict, all_taken.result(.pass));
    var refuted: Replacement = .{ .wanted = 1 };
    refuted.record(.contradiction);
    refuted.record(.read);
    try std.testing.expectEqual(.fail, refuted.result(.pass));
}

test "a frame that was broken at its end and heard is unexplained, and few may be" {
    const Status = Armed.Status;
    try std.testing.expect(Status.of(.failed, Status.break_reason, true).can_be_heard());
    try std.testing.expect(!Status.of(.failed, Status.break_reason, false).can_be_heard());
    try std.testing.expect(!Status.of(.failed, 17, true).can_be_heard());
    try std.testing.expect(!Status.of(.channel_access_failure, null, true).can_be_heard());
    const present: FrameEvidence = .{ .state = .present };
    var samples: Replacement = .{ .wanted = 80 };
    for (0..80) |_| samples.record(.read);
    for (0..samples.allowed_losses()) |_|
        samples.record(sample_verdict(false, true, &.{ present, present, .{ .state = .missing } }));
    try std.testing.expectEqual(.pass, samples.result(.pass));
    samples.record(sample_verdict(false, true, &.{ present, present, .{ .state = .missing } }));
    try std.testing.expectEqual(.fail, samples.result(.pass));
}

test "a frame that a complete log does not know is a contradiction in any order" {
    const missing: FrameEvidence = .{ .state = .missing };
    const unknown: FrameEvidence = .{ .state = .unknown };
    try std.testing.expectEqual(.contradiction, sample_verdict(false, true, &.{ missing, unknown }));
    try std.testing.expectEqual(.contradiction, sample_verdict(false, true, &.{ unknown, missing }));
}

test "arbitration does not raise the number of losses that a row allows" {
    var samples: Replacement = .{ .wanted = 80 };
    for (0..535) |_| samples.record(.taken);
    for (0..33) |_| samples.record(.unexplained);
    while (samples.more()) samples.record(.read);
    try std.testing.expectEqual(72, samples.readings);
    try std.testing.expectEqual(.fail, samples.result(.pass));
}

test "losses without a recorded break fail a row above the loss of ordinary air" {
    for ([_][2]u32{ .{ 16, 1 }, .{ 80, 5 } }) |case| {
        const wanted, const allowed = case;
        var samples: Replacement = .{ .wanted = wanted };
        for (0..allowed) |_| samples.record(.unexplained);
        while (samples.more()) samples.record(.read);
        try std.testing.expectEqual(.pass, samples.result(.pass));
        try std.testing.expectEqual(.pass, ack_sample_result(&.{samples}, .pass));
        samples = .{ .wanted = wanted };
        for (0..allowed + 1) |_| samples.record(.unexplained);
        while (samples.more()) samples.record(.read);
        try std.testing.expectEqual(.fail, samples.result(.pass));
        try std.testing.expectEqual(.fail, ack_sample_result(&.{samples}, .pass));
    }
}

test "a break explains the frames that begin while RX stays closed after it, and no later one" {
    const hold = 1_000;
    const ramp = 146;
    const lead = break_lead_us(hold);
    // The frame begins this long after the break, whose SFD then ends `shr_us` later.
    for (0..hold + ramp) |begin| try std.testing.expect(begin + shr_us <= lead);
    // An interval that opens with the preamble misses most of them.
    try std.testing.expect(hold + ramp > 2 * frame_slack_us);
    const reopened = lead - shr_us + 1;
    try std.testing.expect(reopened < hold + ramp + 2 * frame_slack_us);
}

/// The checks of a run. A lost peer says nothing about the driver.
pub const Tally = struct {
    /// Launches may run under an override: no check passes.
    measuring: bool = false,
    passed: u16 = 0,
    failed: u16 = 0,
    undecided: u16 = 0,
    unmet: u16 = 0,
    /// A part of the run ended with an error.
    incomplete: bool = false,
    /// The peer was lost during the case in hand.
    lost: ?anyerror = null,
    /// A stack was used past its margin, so no number of the run is safe.
    overrun: bool = false,

    /// Count a check. Returns the verdict to print.
    pub fn count(self: *Tally, measured: Verdict) Verdict {
        const criterion = if (self.lost != null) measured.demoted() else measured;
        self.note_criterion(criterion);
        const counted = if (self.measuring) criterion.demoted() else criterion;
        switch (counted) {
            .pass => self.passed += 1,
            .fail => self.failed += 1,
            .no_verdict => self.undecided += 1,
        }
        return counted;
    }

    /// A diagnostic row with its own criterion and output format.
    pub fn note_criterion(self: *Tally, criterion: Verdict) void {
        if (self.measuring and criterion != .pass) self.unmet += 1;
    }

    /// Keep a lost peer, so that the case can still judge what it measured.
    /// Every other error is the driver's and ends the case at once.
    pub fn lose(self: *Tally, err: anyerror) anyerror!void {
        if (!is_lost_peer(err)) return err;
        self.lost = err;
    }

    pub fn replace_incomplete_log(self: *Tally) void {
        const lost = self.lost orelse return;
        if (lost == error.NoPeerLog) self.lost = null;
    }

    /// The last log page can be missing after the attempts are spent.
    /// A completed ACK timing criterion no longer depends on that page.
    pub fn finish_ack_samples(self: *Tally, kinds: []const Replacement, criterion: Verdict) Verdict {
        const judged = ack_sample_result(kinds, criterion);
        if (judged == .pass) self.replace_incomplete_log();
        return judged;
    }

    /// After a case's checks: the error of a peer that was lost in it.
    pub fn end_case(self: *Tally) anyerror!void {
        defer self.lost = null;
        if (self.lost) |err| return err;
    }

    /// Count a part of the run that ended with `err`.
    pub fn abandon(self: *Tally, err: anyerror) Verdict {
        self.incomplete = true;
        return self.count(if (is_lost_peer(err)) .no_verdict else .fail);
    }

    /// Count the check of a stack. Returns the verdict to print.
    pub fn count_stack(self: *Tally, stack: Stack) Verdict {
        const judged = stack.verdict();
        self.overrun = self.overrun or judged == .fail;
        return self.count(judged);
    }

    pub fn result(self: Tally) []const u8 {
        if (self.overrun) return Verdict.fail.text();
        if (self.measuring) return if (self.incomplete) "INCOMPLETE" else "MEASURED";
        return Verdict.of(self.failed != 0, self.undecided == 0 and self.passed != 0).text();
    }
};

/// A painted stack at the end of a run.
pub const Stack = struct {
    size: usize,
    /// Bytes at its far end that still have the paint.
    free: usize,

    /// Larger than any frame that returns; a panic's can be larger, but a panic
    /// never reaches the check. A function that calls another saves its return
    /// address at the top of its frame, so a stack that went past its end has
    /// also written within the margin.
    pub const margin = 4096;

    pub fn verdict(self: Stack) Verdict {
        return .of(self.free < margin, true);
    }
};

fn is_lost_peer(err: anyerror) bool {
    return err == error.NoPeer or err == error.NoPeerLog;
}

/// Why commands to the peer went without an ACK.
pub const Unanswered = struct {
    on_air: u32 = 0,
    /// The driver did not send them.
    unsent: u32 = 0,

    pub fn add(self: *Unanswered, sent: bool) void {
        if (sent) self.on_air += 1 else self.unsent += 1;
    }

    pub fn reason(self: Unanswered) error{ NoPeer, NotSent } {
        return if (self.on_air == 0 and self.unsent != 0) error.NotSent else error.NoPeer;
    }
};

/// The energy of the idle channel, read before the run. On some boots it is
/// wrong until the next reset: far too high, so that CCA finds every channel
/// busy, or stuck at one value. Such a run says nothing about the driver.
pub const Idle = struct {
    min: i8,
    median: i8,
    max: i8,
    /// Different values in the series. Noise gives a working receiver several.
    distinct: usize,

    pub const scans = 64;
    pub const limit_dbm = -80;

    /// From the peaks of short scans. Traffic is in few of them.
    pub fn of(peaks: *[scans]i8) Idle {
        const middle = median(peaks);
        var distinct: usize = 1;
        for (peaks[0 .. scans - 1], peaks[1..]) |below, above| distinct += @intFromBool(below != above);
        return .{ .min = peaks[0], .median = middle, .max = peaks[scans - 1], .distinct = distinct };
    }

    pub fn usable(self: Idle) bool {
        return self.median <= limit_dbm and self.distinct > 1;
    }

    /// The run's result in the END line. A run that ended before the scans has
    /// no `idle`. A stack that was too small fails the run on any channel.
    pub fn result(idle: ?Idle, tally: Tally) []const u8 {
        const usable_run = if (idle) |measured| measured.usable() else true;
        return if (usable_run or tally.overrun) tally.result() else Verdict.no_verdict.text();
    }
};

/// What a measuring image changes in the driver's launches.
pub const Override = enum {
    none,
    /// No launch is stopped for its start skew.
    skew,
    /// The launch stage also starts earlier, so no launch is refused.
    skew_lead,

    pub fn skew_limit_us(self: Override) ?u32 {
        return if (self == .none) null else 1_000;
    }

    pub fn extra_lead_us(self: Override) u32 {
        return if (self == .skew_lead) 200 else 0;
    }

    pub fn text(self: Override) []const u8 {
        return switch (self) {
            .none => "none",
            .skew => "skew",
            .skew_lead => "skew,lead",
        };
    }
};

/// The tick whose low half is `low`, relative to microsecond `reference_us`.
/// The two are less than two minutes apart.
pub fn ticks_after(low: u32, reference_us: u64) i32 {
    return @bitCast(low -% @as(u32, @truncate(reference_us *% ticks_per_us)));
}

/// Ticks between two CPU cycle counts, `to` after or before `from`.
pub fn cycles_to_ticks(from: u32, to: u32, cycles_per_us: u32) i32 {
    return @divFloor(@as(i32, @bitCast(to -% from)) * ticks_per_us, @as(i32, @intCast(cycles_per_us)));
}

/// As `cycles_to_ticks`, rounded up.
pub fn cycles_to_ticks_up(from: u32, to: u32, cycles_per_us: u32) i32 {
    return -cycles_to_ticks(to, from, cycles_per_us);
}

/// A clock latch: the CPU cycles just before it was asked for and just after
/// it was seen, and the low half of its ticks.
pub const Latch = struct { cycles: [2]u32, ticks: u32 };

/// The latest time after `reference_us` that the moment at CPU cycle `moment`
/// can have. The latch came no earlier than its request, and its tick lasts
/// one more.
pub fn latest_after(moment: u32, latch: Latch, reference_us: u64, cycles_per_us: u32) i32 {
    return ticks_after(latch.ticks, reference_us) + 1 + cycles_to_ticks_up(latch.cycles[0], moment, cycles_per_us);
}

/// The shortest time from a latch to CPU cycle `moment`, less the `probe`
/// cycles that only a measuring image spends between them.
pub fn shortest_since(moment: u32, latch: Latch, probe: u32, cycles_per_us: u32) i32 {
    return cycles_to_ticks(latch.cycles[1] +% probe, moment, cycles_per_us);
}

/// Whole microseconds of `ticks`, in ticks, as the driver compares them.
pub fn whole_us(ticks: i32) i32 {
    return @divFloor(ticks, ticks_per_us) * ticks_per_us;
}

/// How much of the stage work's allowance one launch used, in ticks: its steps,
/// from the deadline or from the interrupt's entry, whichever is later. An entry
/// before the deadline (`latency` below zero) did that much of them ahead.
pub fn stage_work(cycles: []const u32, latency: i32, cycles_per_us: u32) i32 {
    var sum: u32 = 0;
    for (cycles) |step| sum += step;
    return cycles_to_ticks_up(0, sum, cycles_per_us) + @min(latency, 0);
}

/// What the watchdog of an untimed TX has left, after a charge for the longest
/// frame that is no measurement. The margin counts on `steps`, the driver's own
/// before the first preparation pass.
pub fn watchdog_left(left: i32, steps: i32) Budget.Reading {
    return .{ .measured = left, .judged = left - margin_of(steps) };
}

/// What the margin rule (esp-openthread.md table 5) adds to a time that the
/// driver's own steps took: a tenth of it.
pub fn margin_of(steps: i32) i32 {
    return @divFloor(@max(steps, 0) + 9, 10);
}

/// A time the design allows for a piece of work, against the slowest measured
/// by the margin rule. The caller rounds each value against the driver.
pub const Budget = struct {
    limit: i32,
    /// The measured time has to reach the limit instead of staying within it.
    least: bool = false,
    worst: ?Reading = null,
    count: u32 = 0,

    /// `judged`: what the limit has to allow, the margin included.
    pub const Reading = struct { measured: i32, judged: i32 };

    /// A time that is all the driver's own steps.
    pub fn add(self: *Budget, value: i32) void {
        self.add_reading(.{
            .measured = value,
            .judged = if (self.least) @divFloor(value * 10, 11) else value + margin_of(value),
        });
    }

    /// A time with a part that enters as it is, as the interrupt's entry does.
    pub fn add_reading(self: *Budget, reading: Reading) void {
        self.count += 1;
        if (self.worst) |worst|
            if (if (self.least) reading.judged >= worst.judged else reading.judged <= worst.judged) return;
        self.worst = reading;
    }

    pub fn left(self: Budget) ?i32 {
        const worst = self.worst orelse return null;
        return if (self.least) worst.judged - self.limit else self.limit - worst.judged;
    }

    pub fn within(self: Budget) []const u8 {
        return if ((self.left() orelse return "unmeasured") >= 0) "yes" else "no";
    }
};

/// Minimum, median and maximum of up to `capacity` values.
pub fn Samples(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        values: [capacity]i32 = undefined,
        len: usize = 0,
        /// Values that came after the last place was taken.
        dropped: u32 = 0,

        pub const Summary = struct { min: i32, median: i32, max: i32 };

        pub fn add(self: *Self, value: i32) void {
            if (self.len == capacity) {
                self.dropped += 1;
                return;
            }
            self.values[self.len] = value;
            self.len += 1;
        }

        pub fn summary(self: *Self) ?Summary {
            if (self.len == 0) return null;
            const values = self.values[0..self.len];
            std.mem.sort(i32, values, {}, std.sort.asc(i32));
            return .{ .min = values[0], .median = values[values.len / 2], .max = values[values.len - 1] };
        }
    };
}

/// Exact extrema and a median of the first readings that fit in the buffer.
pub fn StepSamples(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        median_sample: Samples(capacity) = .{},
        min: i32 = std.math.maxInt(i32),
        max: i32 = std.math.minInt(i32),

        pub fn add(self: *Self, value: i32) void {
            self.min = @min(self.min, value);
            self.max = @max(self.max, value);
            self.median_sample.add(value);
        }

        pub fn summary(self: *Self) ?Samples(capacity).Summary {
            const sample = self.median_sample.summary() orelse return null;
            return .{ .min = self.min, .median = sample.median, .max = self.max };
        }
    };
}

pub fn step_median_capacity(comptime planned: usize, comptime pair: bool) usize {
    // In pair images the extrema occupy two slots of the old buffer.
    return if (pair) planned - 2 else planned;
}

test "standalone step median includes all 80 planned readings" {
    var steps: StepSamples(step_median_capacity(80, false)) = .{};
    for (0..80) |i| steps.add(@intCast(i));
    try std.testing.expectEqual(80, steps.median_sample.len);
    try std.testing.expectEqual(0, steps.median_sample.dropped);
    try std.testing.expectEqual(40, steps.summary().?.median);
}

test "step extrema include readings after the median sample fills" {
    var steps: StepSamples(3) = .{};
    for ([_]i32{ 4, 5, 6, 2, 9 }) |value| steps.add(value);
    try std.testing.expectEqual(@as(Samples(3).Summary, .{ .min = 2, .median = 5, .max = 9 }), steps.summary().?);
    try std.testing.expectEqual(2, steps.median_sample.dropped);
}

pub fn staging_criterion(wrong_mics: u32, with_margin: ?i32, limit: i32) Verdict {
    return .of(wrong_mics != 0 or (with_margin orelse limit) > limit, with_margin != null);
}

test "staging MIC failures count toward measuring END in every load" {
    var tally: Tally = .{ .measuring = true };
    for (0..4) |_| {
        tally.note_criterion(staging_criterion(1, 10, 20));
        tally.note_criterion(staging_criterion(0, 10, 20));
    }
    tally.note_criterion(staging_criterion(1, null, 20));
    try std.testing.expectEqual(5, tally.unmet);
}

pub const Span = struct {
    lower: i64,
    upper: i64,

    pub fn at(value: i64) Span {
        return .{ .lower = value, .upper = value };
    }

    pub fn plus(self: Span, other: Span) Span {
        return .{ .lower = self.lower + other.lower, .upper = self.upper + other.upper };
    }

    pub fn minus(self: Span, other: Span) Span {
        return .{ .lower = self.lower - other.upper, .upper = self.upper - other.lower };
    }

    pub fn hull(self: Span, other: Span) Span {
        return .{ .lower = @min(self.lower, other.lower), .upper = @max(self.upper, other.upper) };
    }

    pub fn width(self: Span) i64 {
        return self.upper - self.lower;
    }
};

/// Prints ticks as microseconds with two decimals.
pub const Us = struct {
    ticks: i64,

    pub fn format(self: Us, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const size = @abs(self.ticks);
        const sign = if (self.ticks < 0) "-" else "";
        try writer.print("{s}{d}.{d:0>2}", .{ sign, size / ticks_per_us, size % ticks_per_us * 100 / ticks_per_us });
    }
};

/// A reference frame: the peer's captured TX SFD and the DUT's RX SFD latch.
pub const Anchor = struct {
    peer_us: i64,
    local: Span,
};

/// Two anchors of the same frames span the same time on both clocks. More
/// than 100 ppm apart, past the 80 ppm two IEEE 802.15.4 crystals allow, one
/// latch belongs to a different frame.
pub fn same_rate(before: Anchor, after: Anchor) bool {
    const expected = (after.peer_us - before.peer_us) * ticks_per_us;
    const allowed = @divFloor(expected, 10_000) + ticks_per_us;
    const local = after.local.minus(before.local);
    return expected > 0 and local.lower <= expected + allowed and local.upper >= expected - allowed;
}

/// Map a peer capture between two anchors to the DUT clock. Offset and drift
/// cancel. The peer floors every capture to a microsecond; the anchor weights
/// sum to one, so the three floors move the result by less than one microsecond.
pub fn map_peer(before: Anchor, after: Anchor, peer_us: i64) ?Span {
    const base = after.peer_us - before.peer_us;
    const elapsed = peer_us - before.peer_us;
    if (base <= 0 or elapsed < 0 or elapsed > base) return null;
    return .{
        .lower = before.local.lower + @divFloor((after.local.lower - before.local.lower) * elapsed, base) - ticks_per_us,
        .upper = before.local.upper + @divFloor((after.local.upper - before.local.upper) * elapsed + base - 1, base) + ticks_per_us,
    };
}

/// Smallest lower and largest upper of a set of spans.
pub const Range = struct {
    span: ?Span = null,

    pub fn add(self: *Range, value: Span) void {
        self.span = if (self.span) |span| span.hull(value) else value;
    }

    pub fn min(self: Range) i64 {
        return if (self.span) |span| span.lower else 0;
    }

    pub fn max(self: Range) i64 {
        return if (self.span) |span| span.upper else 0;
    }
};

/// Receive windows with nothing on air, by what the driver recorded of them.
pub const Windows = struct {
    opened: u32 = 0,
    closed: u32 = 0,
    /// The start or the close has no reading, and no coexistence loss.
    unexplained: u32 = 0,

    pub fn add(self: *Windows, opened: bool, closed: bool, losses: Losses) void {
        self.opened += @intFromBool(opened);
        self.closed += @intFromBool(closed);
        self.unexplained += @intFromBool(!(opened and closed) and !losses.any());
    }
};

/// Preamble and SFD of the 2.4 GHz O-QPSK PHY: 10 symbols of 16 us.
pub const shr_us = 160;
/// The CCA the driver programs: 8 symbols.
const cca_us = 128;

pub const Limits = struct {
    /// `tx_at_lateness_us`.
    lateness_us: u32,
    /// Declared clock uncertainty.
    uncertainty_us: u32,

    fn late(self: Limits) i64 {
        return @as(i64, self.lateness_us) * ticks_per_us;
    }

    fn uncertainty(self: Limits) i64 {
        return @as(i64, self.uncertainty_us) * ticks_per_us;
    }
};

/// An interval wider than one symbol says nothing about a launch.
pub const max_width = 16 * ticks_per_us;

/// Largest error of a launch offset, 3.9 us in whole ticks: the middle of the
/// command-to-SFD time less the offset (esp-openthread.md table 5). It moves
/// the SFD only to the late side.
const offset_error = 62;

/// What one interval says about a range that must hold the true value.
const Placement = enum {
    overlaps,
    outside,
    unmeasured,

    fn of(interval: Span, lowest: i64, highest: i64) Placement {
        // Any interval holds the true value, so this is definite at any width.
        if (interval.upper < lowest or interval.lower > highest) return .outside;
        return if (interval.width() > max_width) .unmeasured else .overlaps;
    }
};

/// Nine in ten of the planned measurements were made.
pub fn is_enough(measured: u32, planned: u32) bool {
    return measured != 0 and measured * 10 >= planned * 9;
}

/// The radio time that the coexistence arbiter took from the driver, by what
/// the driver was doing: the breaks it saw, and the MAC's own counters.
pub const Losses = struct {
    latches: [kinds]u32 = @splat(0),
    hardware: [kinds]u32 = @splat(0),

    pub const kinds = 5;

    pub fn since(self: Losses, before: Losses) Losses {
        var taken: Losses = undefined;
        for (&taken.latches, self.latches, before.latches) |*count, now, then| count.* = now -| then;
        for (&taken.hardware, self.hardware, before.hardware) |*count, now, then| count.* = now -| then;
        return taken;
    }

    pub fn any(self: Losses) bool {
        for (0..kinds) |kind| if (self.has(kind)) return true;
        return false;
    }

    pub fn has(self: Losses, kind: usize) bool {
        return self.latches[kind] != 0 or self.hardware[kind] != 0;
    }

    /// The MAC counter and the driver's latch can describe the same break.
    /// Consume one from both views so it cannot excuse a second lost frame.
    pub fn claim(self: *Losses, kind: usize) bool {
        if (!self.has(kind)) return false;
        self.latches[kind] -|= 1;
        self.hardware[kind] -|= 1;
        return true;
    }

    pub fn format(self: Losses, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for ([_]*const [kinds]u32{ &self.latches, &self.hardware }, [_][]const u8{ "", "+" }) |counts, before| {
            try writer.writeAll(before);
            for (counts, 0..) |count, i| try writer.print("{s}{d}", .{ if (i == 0) "" else "/", count });
        }
    }
};

test "one break in two counter views explains one lost frame" {
    var interval: Losses = .{ .latches = .{ 1, 0, 0, 0, 0 }, .hardware = .{ 1, 0, 0, 0, 0 } };
    var frames: [2]FrameEvidence = @splat(.{ .state = .missing });
    for (&frames) |*frame| frame.arbiter_loss = interval.claim(0);
    try std.testing.expectEqual(.taken, sample_verdict(false, true, frames[0..1]));
    try std.testing.expectEqual(.unexplained, sample_verdict(false, true, &frames));
    try std.testing.expectEqual(.unexplained, sample_verdict(false, true, frames[1..]));
}

/// Launches without a hold: the driver must arm them.
pub const Armed = struct {
    /// Every launch has to be explained (esp-openthread.md, GAP-launch).
    /// Otherwise one in twenty may be lost.
    strict: bool = false,
    coexistence: bool = false,
    submitted: u32 = 0,
    /// Refused, stopped for their skew, or missed before the launch stage.
    lost: u32 = 0,
    sent: u32 = 0,
    /// Arbitration losses: a busy channel or the coexistence arbiter ended them.
    busy: u32 = 0,
    coex_break: u32 = 0,
    /// Armed, and then none of these.
    wrong: u32 = 0,
    /// Launches of the run that a lost peer prevented.
    unmade: u32 = 0,

    pub const Status = enum {
        sent,
        busy,
        coex_break,
        other,

        /// TX_ABORT_STATUS of a frame that the coexistence arbiter broke.
        pub const break_reason = 18;

        /// `status`: the radio interface's. `abort`: the MAC's reason, which
        /// only an image that shares the radio (`shared`) can blame a partner for.
        pub fn of(status: anytype, abort: ?u8, shared: bool) Status {
            return switch (status) {
                .sent => .sent,
                .channel_access_failure => .busy,
                .failed => if (shared and abort == break_reason) .coex_break else .other,
                else => .other,
            };
        }

        /// The launch was made, and arbitration took it.
        pub fn is_arbitrated(self: Status) bool {
            return self == .busy or self == .coex_break;
        }

        /// A break can come between the last symbol and TX_DONE. The MAC then latches the abort,
        /// the driver reports a failure, and the peer has the whole frame. No break explains
        /// that peer's frame, so it counts against the few samples that may go unexplained.
        pub fn can_be_heard(self: Status) bool {
            return self == .sent or self == .coex_break;
        }
    };

    pub fn add(self: *Armed, armed: bool, status: Status) void {
        self.submitted += 1;
        if (!armed) {
            self.lost += 1;
            return;
        }
        switch (status) {
            inline .sent, .busy, .coex_break => |end| @field(self, @tagName(end)) += 1,
            .other => self.wrong += 1,
        }
    }

    pub fn verdict(self: Armed) Verdict {
        const none_sent = self.sent == 0 and self.unmade == 0;
        const too_many = if (self.strict) self.lost != 0 else self.lost * 20 > self.submitted + self.unmade;
        // A partner that takes them all leaves nothing measured.
        const no_terminal = none_sent and self.coex_break == 0 and !self.coexistence;
        return .of(self.wrong != 0 or too_many or no_terminal, self.unmade == 0 and !none_sent);
    }
};

/// The launches that the bench held past their skew limit.
pub const Holds = struct {
    /// Judged, and among them those that the driver did not stop as it must.
    held: u32 = 0,
    wrong: u32 = 0,
    /// The clock failed in the hold, so it may have been too short.
    cut_short: u32 = 0,

    /// A launch right after a hold that was cut short says nothing.
    pub fn add(self: *Holds, cut_short: bool, right: bool) void {
        if (cut_short) {
            self.cut_short += 1;
        } else {
            self.held += 1;
            self.wrong += @intFromBool(!right);
        }
    }

    pub fn verdict(self: Holds, broken: bool, complete: bool) Verdict {
        return .of(broken, complete and self.cut_short == 0);
    }
};

/// A radio clock value that was latched between two CPU cycle counts.
pub const ClockSample = struct { cycles: [2]u32, ticks: u64 };

/// The time on the radio clock of a moment bracketed in CPU cycles.
pub fn cycles_on_clock(moment: [2]u32, sample: ClockSample, cycles_per_us: u32) Span {
    const longest = @as(i64, sample.cycles[1] -% moment[0]) * ticks_per_us;
    const shortest = @as(i64, sample.cycles[0] -% moment[1]) * ticks_per_us;
    const ticks = std.math.lossyCast(i64, sample.ticks);
    return .{
        .lower = ticks - @divFloor(longest + cycles_per_us - 1, cycles_per_us),
        .upper = ticks + 1 - @divFloor(shortest, cycles_per_us),
    };
}

/// The launch command: TIMER0's overflow against the launch tick. The
/// interval holds the true overflow, so a launch near the bound may cross it.
pub const Overflows = struct {
    lateness_us: u32,
    measured: u32 = 0,
    outside: u32 = 0,
    /// Too wide.
    unmeasured: u32 = 0,
    range: Range = .{},

    pub fn add(self: *Overflows, tick_us: u64, overflow: Span) void {
        const late = overflow.minus(.at(@intCast(tick_us * ticks_per_us)));
        switch (Placement.of(late, 0, @as(i64, self.lateness_us) * ticks_per_us)) {
            .overlaps => {},
            .outside => self.outside += 1,
            .unmeasured => {
                self.unmeasured += 1;
                return;
            },
        }
        self.measured += 1;
        self.range.add(late);
    }

    /// `planned`: launches whose overflow the bench had to place.
    pub fn verdict(self: Overflows, planned: u32) Verdict {
        return .of(self.outside != 0, is_enough(self.measured, planned));
    }
};

/// The SFD of one launch mode against `tx_at_us`.
pub const Launches = struct {
    limits: Limits,
    chained: bool,
    measured: u32 = 0,
    /// Launches whose interval lies wholly outside the bound.
    outside: u32 = 0,
    causes: std.EnumArray(Cause, u32) = .initFill(0),
    /// Lower plus upper end of each interval: twice its middle.
    middles: Samples(if (@hasDecl(@import("root"), "partner")) capacity * Replacement.attempt_factor else capacity) = .{},
    contract: Contract = .{},
    /// The antenna's ceiling is before its floor: one of the facts behind
    /// them does not hold.
    contradictions: u32 = 0,
    /// The antenna's floor and ceiling of every launch.
    antenna: Range = .{},
    own: Range = .{},
    air: Range = .{},
    link: Range = .{},
    /// Launches of the run that a lost peer prevented.
    unmade: u32 = 0,

    pub const capacity = 80;

    /// Why a planned launch has no measurement.
    pub const Cause = enum {
        /// The frame before or after it was not latched.
        no_anchor,
        /// It was not armed, or its channel was busy.
        not_sent,
        /// The peer did not log it.
        not_heard,
        /// The peer did not log one of its own frames.
        no_reference,
        /// A latch belonged to another frame.
        drift,
        /// The interval is wider than a symbol.
        wide,
    };

    /// Launches wholly past the declared uncertainty, and launches that may be.
    const Contract = struct {
        measured: u32 = 0,
        broken: u32 = 0,
        undecided: u32 = 0,
    };

    pub const Launch = struct {
        tx_at_us: u64,
        /// The peer's capture on this clock, by way of the DUT's RX latch.
        air: Span,
        /// TIMER0's.
        overflow: ?Span = null,
        /// The DUT's TX SFD latch.
        own: ?Span = null,
    };

    /// A launch of a repeated batch leaves no measurement, but its failure
    /// stands: the interval holds the true SFD at any width.
    pub fn add(self: *Launches, launch: Launch, repeated: bool) void {
        const target: Span = .at(@intCast(launch.tx_at_us * ticks_per_us));
        const air = launch.air.minus(target);
        const placement: Placement = .of(air, 0, self.limits.late() + offset_error);
        self.outside += @intFromBool(placement == .outside);
        if (placement == .unmeasured) {
            if (!repeated) self.skip(.wide);
            return;
        }
        self.add_contract(air, if (launch.overflow) |overflow| overflow.minus(target).lower else null, repeated);
        if (repeated) return;
        self.measured += 1;
        self.middles.add(std.math.lossyCast(i32, air.lower + air.upper));
        self.air.add(air);
        if (launch.own) |own| {
            self.own.add(own.minus(target));
            self.link.add(launch.air.minus(own));
        }
    }

    /// Record an interval for the pair's replacement rule. A wide interval
    /// that proves a violation still contributes to the receiver verdict.
    pub fn add_pair_reading(self: *Launches, launch: Launch) FrameEvidence.State {
        const before = self.measured;
        self.add(launch, false);
        return if (self.measured == before) .unmeasured else .present;
    }

    /// Two facts bound the SFD at the antenna, whose distance from neither
    /// latch is known: the preamble cannot start before the launch command,
    /// so the SFD ends at least the SHR (and the CCA before it) after the
    /// overflow; and the DUT cannot latch a received SFD before it arrives,
    /// so the SFD is not after `air`.
    fn add_contract(self: *Launches, air: Span, overflow: ?i64, repeated: bool) void {
        const earliest = -self.limits.uncertainty();
        const latest = self.limits.late() + self.limits.uncertainty();
        const floor = (overflow orelse {
            self.contract.broken += @intFromBool(air.upper < earliest or air.lower > latest);
            return;
        }) + @as(i64, if (self.chained) shr_us + cca_us else shr_us) * ticks_per_us;
        if (air.upper < floor) {
            if (!repeated) self.contradictions += 1;
            return;
        }
        if (air.upper < earliest or air.lower > latest or floor > latest) {
            self.contract.broken += 1;
        } else if (!repeated) {
            self.contract.undecided += @intFromBool(floor < earliest or air.upper > latest);
        }
        if (repeated) return;
        self.contract.measured += 1;
        self.antenna.add(.{ .lower = floor, .upper = air.upper });
    }

    pub fn skip(self: *Launches, cause: Cause) void {
        self.causes.getPtr(cause).* += 1;
    }

    fn planned(self: Launches) u32 {
        var total = self.measured + self.unmade;
        for (self.causes.values) |count| total += count;
        return total;
    }

    pub fn required(self: Launches) u32 {
        return @max(1, (self.planned() * 9 + 9) / 10);
    }

    /// Each launch where a receiver must find it.
    pub fn verdict(self: Launches) Verdict {
        return .of(self.outside != 0, is_enough(self.measured, self.planned()));
    }

    /// Twice the median of the middles.
    pub fn median_doubled(self: *Launches) i64 {
        return if (self.middles.summary()) |summary| summary.median else 0;
    }

    /// A wrong offset moves every middle the same way, by less than one
    /// interval may hide.
    pub fn median_verdict(self: *Launches) Verdict {
        return self.judge_median(is_enough(self.measured, self.planned()));
    }

    pub fn judge_median(self: *Launches, enough: bool) Verdict {
        if (!enough) return .no_verdict;
        const middle = self.median_doubled();
        return .of(middle < 0 or middle > 2 * self.limits.late(), true);
    }

    pub fn contract_verdict(self: Launches) Verdict {
        return .of(self.contract.broken != 0, self.contract.undecided == 0 and is_enough(self.contract.measured, self.planned()));
    }
};

/// Standalone launch batches that run again because of a wide anchor.
pub const Retakes = struct {
    /// Of the batch in hand.
    taken: u32 = 0,
    total: u32 = 0,

    /// The loop that brackets an anchor's latch turns twice within this.
    pub const max_anchor = 8 * ticks_per_us;
    pub const limit = 3;

    /// Whether the batch whose widest anchor this is must run again.
    /// Out of retakes, the anchors are used as they are.
    pub fn again(self: *Retakes, widest_anchor: i64) bool {
        if (widest_anchor <= max_anchor or self.taken == limit) {
            self.taken = 0;
            return false;
        }
        self.taken += 1;
        self.total += 1;
        return true;
    }
};

/// TIMER0 start from counts of whole microseconds since it. `clocks[i]` and
/// `clocks[i + 1]` are read around `counts[i]`. The counts step while they are
/// read, so together they place the start more closely than one count does.
/// Null without counts, or if they do not follow the clock.
pub fn start_from_counts(clocks: []const u64, counts: []const u32) ?Span {
    var start: ?Span = null;
    for (counts, 0..) |count, i| {
        const elapsed = @as(i64, count) * ticks_per_us;
        const lower = std.math.lossyCast(i64, clocks[i]) - elapsed - ticks_per_us;
        const upper = std.math.lossyCast(i64, clocks[i + 1]) - elapsed;
        start = if (start) |span|
            .{ .lower = @max(span.lower, lower), .upper = @min(span.upper, upper) }
        else
            .{ .lower = lower, .upper = upper };
    }
    const span = start orelse return null;
    return if (span.lower <= span.upper) span else null;
}

/// TIMER0's run from its start write to its overflow, less the programmed
/// delay, from CPU cycle counts around both. It is only printed: a prescaler
/// that runs on cuts the first count by up to one microsecond, and these
/// brackets are too wide to bound that.
pub fn run_error(start: [2]u32, overflow: [2]u32, delay_us: u32, cycles_per_us: u32) Span {
    const delay = @as(i64, delay_us) * ticks_per_us;
    const shortest = @as(i64, overflow[0] -% start[1]) * ticks_per_us;
    const longest = @as(i64, overflow[1] -% start[0]) * ticks_per_us;
    return .{
        .lower = @divFloor(shortest, cycles_per_us) - delay,
        .upper = @divFloor(longest + cycles_per_us - 1, cycles_per_us) - delay,
    };
}

/// What one attempt at a case shows.
pub const Trial = enum {
    good,
    /// A frame lost on air explains it.
    lost,
    /// Nothing but the driver explains it: final.
    wrong,
};

/// The attempts at a case.
pub const Attempts = struct {
    wanted: u32,
    limit: u32,
    made: u32 = 0,
    good: u32 = 0,
    wrong: bool = false,

    pub fn more(self: Attempts) bool {
        return !self.wrong and self.good < self.wanted and self.made < self.limit;
    }

    pub fn add(self: *Attempts, trial: Trial) void {
        self.made += 1;
        self.good += @intFromBool(trial == .good);
        self.wrong = self.wrong or trial == .wrong;
    }

    pub fn verdict(self: Attempts) Verdict {
        return .of(self.wrong, self.good == self.wanted);
    }
};

/// A peer's frame in a window case.
pub const Frame = struct {
    role: enum {
        /// In an open window.
        heard,
        /// Outside every window, or in a closed one.
        silent,
        /// Received in ordinary RX, to show that the DUT hears the peer on
        /// this channel before or after the windows.
        proof,
    },
    sent: bool,
    deliveries: usize,
};

pub fn window_trial(frames: []const Frame) Trial {
    var lost = false;
    for (frames) |frame| {
        if (frame.deliveries > @intFromBool(frame.role != .silent)) return .wrong;
        lost = lost or !frame.sent or (frame.role != .silent and frame.deliveries == 0);
    }
    return if (lost) .lost else .good;
}

/// A window that ends while a frame for another address is on air.
pub const WindowEnd = struct {
    /// The frame held the receiver after the window's end was serviced.
    held: bool,
    /// The receiver is off once the longest frame could have ended.
    closed: bool,
};

pub fn window_end_trial(seen: WindowEnd, frames: []const Frame) Trial {
    const trial = window_trial(frames);
    if (trial == .wrong or !seen.closed) return .wrong;
    return if (seen.held) trial else .lost;
}

/// A timed TX that follows Sleep, with the idle RX policy on.
pub const TxAfterSleep = struct {
    status: TxResult,
    /// The receiver is off while the TX is queued.
    off_before: bool,
    /// The receiver is on after the TX, with no call that asks for it.
    on_after: bool,
};

pub fn tx_after_sleep_trial(seen: TxAfterSleep, frames: []const Frame) Trial {
    const right = seen.status == .sent and seen.off_before and seen.on_after;
    return if (right) window_trial(frames) else .wrong;
}

/// Where the launch stage of a timed TX falls in the exchange of a frame that
/// asks for an ACK.
pub const AckCase = enum {
    ack_before,
    ack_across,
    frame_across,

    /// The far stage after the frame's SFD. The 15-byte frame ends 512 us
    /// after it, and its ACK runs from 704 to 1056 us.
    pub fn stage_us(self: AckCase) u32 {
        return switch (self) {
            .ack_before => 1_340,
            .ack_across => 880,
            .frame_across => 300,
        };
    }
};

pub const TxResult = enum { sent, missed, other };

pub const AckExchange = struct {
    status: TxResult,
    deliveries: usize,
    /// The driver reports that it acknowledged the frame.
    ack_sent: bool,
    /// Null: the peer's log does not say that it sent its frame.
    peer_acked: ?bool,
    peer_heard_tx: bool,
    aborted: bool,
};

pub fn ack_trial(case: AckCase, seen: AckExchange) Trial {
    const peer_acked = seen.peer_acked orelse false;
    if (seen.deliveries > 1) return .wrong;
    // An ACK for a frame that the driver did not deliver.
    if (peer_acked and seen.deliveries == 0) return .wrong;
    if (seen.status != .sent and seen.peer_heard_tx) return .wrong;
    if (case == .frame_across) {
        if (seen.status != .sent or seen.deliveries != 0) return .wrong;
        // The peer may still wait for its ACK when this TX ends, so it need
        // not hear it.
        return if (seen.aborted and seen.peer_acked != null) .good else .lost;
    }
    // Without the frame there was no ACK for the stage to meet.
    if (seen.deliveries == 0) return if (seen.status == .sent) .lost else .wrong;
    if (!seen.ack_sent) return .wrong;
    if (seen.status != @as(TxResult, if (case == .ack_across) .missed else .sent)) return .wrong;
    if (!peer_acked) return .lost;
    return if (case == .ack_across or seen.peer_heard_tx) .good else .lost;
}

pub const QueuedReceive = struct {
    status: TxResult,
    /// The TX ended before its time.
    ended_early: bool,
    deliveries: usize,
    peer_heard_tx: bool,
};

pub fn queue_trial(seen: QueuedReceive) Trial {
    if (seen.status != .sent or seen.ended_early or seen.deliveries > 1) return .wrong;
    return if (seen.deliveries == 1 and seen.peer_heard_tx) .good else .lost;
}

/// Energy of one hold value's scans, in dBm, against an idle channel and an
/// ordinary launch.
pub const Energy = struct {
    idle: i8,
    control: i8,

    pub const contrast_db = 10;

    pub fn usable(self: Energy) bool {
        return @as(i16, self.control) - self.idle >= contrast_db;
    }

    /// Scans above it are nearer to a launch than to the idle channel.
    pub fn threshold(self: Energy) i8 {
        return @intCast(@divFloor(@as(i16, self.idle) + self.control, 2));
    }

    /// An emission repeats in most scans of its hold. Fewer can be other
    /// traffic, or an emission that does not always happen.
    pub fn judge(self: Energy, scans: []const i8) Verdict {
        if (!self.usable()) return .no_verdict;
        var above: usize = 0;
        for (scans) |peak| above += @intFromBool(peak > self.threshold());
        return .of(above * 2 > scans.len, above == 0);
    }
};

/// One place of a frame's SFD in a receive window.
pub const Point = struct {
    /// Null for a point that is only printed.
    name: ?[]const u8 = null,
    /// SFD minus window start.
    x: i32,
    heard: bool = false,

    pub const Place = struct {
        /// The DUT heard the peer just before the window, which places it.
        before: bool,
        /// And just after it.
        after: bool,
        /// The peer sent the frame, and in its place.
        sent: bool,
        heard: bool,
    };

    /// Null: this trial says nothing about the point.
    pub fn trial(self: Point, place: Place) ?bool {
        if (!place.before or !place.sent) return null;
        // A frame that arrives needs no proof. One that does not counts only
        // while the DUT hears the peer, or the silence may be the channel's.
        if (place.heard) return true;
        return if (self.heard or place.after) false else null;
    }

    /// Other traffic can destroy a frame; nothing can make a late one arrive.
    pub fn judge(self: Point, trials: u32, hits: u32, wanted: u32) Verdict {
        if (!self.heard) return .of(hits != 0, trials >= wanted);
        return .of(trials >= wanted and hits + 2 < trials, trials >= wanted);
    }
};

pub const window_us = 2_000;
/// More than the placement error of an SFD.
const placement_us = 12;

/// `open_lead_us`: a window's RX command is at most this far ahead of its
/// start. `close_latency_us`: an SFD latched up to this long after its end is
/// still received.
pub fn window_points(comptime open_lead_us: i32, comptime close_latency_us: i32) [19]Point {
    var points: [19]Point = undefined;
    points[0..5].* = .{
        .{ .name = "ramp_start", .x = shr_us, .heard = true },
        .{ .name = "ramp_middle", .x = window_us / 2, .heard = true },
        .{ .name = "ramp_end", .x = window_us - 20, .heard = true },
        .{ .name = "ramp_before", .x = -open_lead_us - placement_us },
        .{ .name = "ramp_after", .x = window_us + close_latency_us + placement_us },
    };
    for (points[5..13], 0..) |*point, i| point.* = .{ .x = -44 * @as(i32, @intCast(i)) };
    for (points[13..], 0..) |*point, i| point.* = .{ .x = window_us + 20 * @as(i32, @intCast(i)) };
    return points;
}

pub fn median(values: []i8) i8 {
    std.mem.sort(i8, values, {}, std.sort.asc(i8));
    return values[values.len / 2];
}

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "a measuring image never passes a check and keeps every failure" {
    try expectEqual(.no_verdict, Verdict.pass.demoted());
    try expectEqual(.no_verdict, Verdict.no_verdict.demoted());
    try expectEqual(.fail, Verdict.fail.demoted());
    var tally: Tally = .{ .measuring = true };
    try expectEqual(.no_verdict, tally.count(.pass));
    try expectEqual(.no_verdict, tally.count(.no_verdict));
    try expectEqual(.fail, tally.count(.fail));
    try expectEqual(2, tally.unmet);
}

const peer_errors = [_]anyerror{ error.NoPeer, error.NoPeerLog };
const driver_errors = [_]anyerror{ error.NotSent, error.HardwareFault, error.NoTxDone, error.TooManyFrames, error.Busy };

test "a run that loses its peer has no verdict, and one that loses its driver fails" {
    for (peer_errors ++ driver_errors, 0..) |err, i| {
        const expected: Verdict = if (i < peer_errors.len) .no_verdict else .fail;
        var tally: Tally = .{};
        for (0..5) |_| try expectEqual(.pass, tally.count(.pass));
        try std.testing.expectEqualStrings("PASS", tally.result());
        try expectEqual(expected, tally.abandon(err));
        try std.testing.expectEqualStrings(expected.text(), tally.result());
        try expectEqual(5, tally.passed);
        // A measured failure stands beside a lost peer.
        _ = tally.count(.fail);
        try std.testing.expectEqualStrings("FAIL", tally.result());
    }
}

test "a case that lost its peer fails on what it measured and passes nothing" {
    for (driver_errors) |err| {
        var tally: Tally = .{};
        try std.testing.expectError(err, tally.lose(err));
        try tally.end_case();
    }
    for (peer_errors) |err| {
        var tally: Tally = .{};
        try tally.lose(err);
        try expectEqual(.no_verdict, tally.count(.pass));
        try expectEqual(.no_verdict, tally.count(.no_verdict));
        try expectEqual(.fail, tally.count(.fail));
        try std.testing.expectError(err, tally.end_case());
        // The next case has its own peer.
        try expectEqual(.pass, tally.count(.pass));
        try tally.end_case();
        try std.testing.expectEqualStrings("FAIL", tally.result());
    }
}

test "a measuring image names a lost peer in its result" {
    var tally: Tally = .{ .measuring = true };
    try expectEqual(.no_verdict, tally.count(.pass));
    try std.testing.expectEqualStrings("MEASURED", tally.result());
    try expectEqual(.no_verdict, tally.abandon(error.NoPeer));
    try std.testing.expectEqualStrings("INCOMPLETE", tally.result());
}

test "a stack that was used into its margin fails every run" {
    for ([_]bool{ false, true }) |measuring| for ([_]usize{ 0, Stack.margin - 1, Stack.margin }) |free| {
        const roomy = free == Stack.margin;
        var tally: Tally = .{ .measuring = measuring };
        _ = tally.count(.pass);
        const passed: Verdict = if (measuring) .no_verdict else .pass;
        try expectEqual(if (roomy) passed else .fail, tally.count_stack(.{ .size = 24 * 1024, .free = free }));
        const kept: []const u8 = if (measuring) "MEASURED" else "PASS";
        try std.testing.expectEqualStrings(if (roomy) kept else "FAIL", tally.result());
        // Another stack with room does not hide it.
        _ = tally.count_stack(.{ .size = 24 * 1024, .free = 24 * 1024 });
        try std.testing.expectEqualStrings(if (roomy) kept else "FAIL", tally.result());
    };
}

test "commands that never went on air are the driver's failure" {
    var commands: Unanswered = .{};
    commands.add(false);
    try expectEqual(error.NotSent, commands.reason());
    commands.add(true);
    try expectEqual(error.NoPeer, commands.reason());
}

test "a run on an idle channel that reads too strong or stuck has no verdict" {
    // A working receiver, with traffic in fewer than half of the scans.
    var peaks: [Idle.scans]i8 = undefined;
    for (&peaks, 0..) |*peak, i| peak.* = if (i % 3 == 0) -30 else if (i % 2 == 0) -80 else -97;
    const good: Idle = .of(&peaks);
    try expectEqual(Idle{ .min = -97, .median = -80, .max = -30, .distinct = 3 }, good);

    for (&peaks, 0..) |*peak, i| peak.* = if (i % 3 == 0) -95 else -79;
    const strong: Idle = .of(&peaks);
    var wrong = [_]Idle{ strong, undefined, undefined, undefined };
    for (wrong[1..], [_]i8{ -118, -105, -90 }) |*idle, value| {
        peaks = @splat(value);
        idle.* = .of(&peaks);
        try expectEqual(1, idle.distinct);
    }
    // One other reading shows that the receiver still follows the channel.
    peaks[40] = -89;
    try expect(Idle.of(&peaks).usable());

    const runs = [_]struct { Tally, []const u8 }{
        .{ .{ .passed = 1 }, "PASS" },
        .{ .{ .failed = 1 }, "FAIL" },
        .{ .{ .undecided = 1 }, "NO VERDICT" },
        .{ .{ .measuring = true }, "MEASURED" },
        .{ .{ .measuring = true, .incomplete = true }, "INCOMPLETE" },
    };
    for (runs) |run| {
        const tally, const judged = run;
        for ([_]?Idle{ null, good }) |idle| try std.testing.expectEqualStrings(judged, Idle.result(idle, tally));
        for (wrong) |idle| try std.testing.expectEqualStrings("NO VERDICT", Idle.result(idle, tally));
        // A stack that ran over fails the run on any channel.
        var overrun = tally;
        try expectEqual(.fail, overrun.count_stack(.{ .size = 24 * 1024, .free = 0 }));
        for ([_]?Idle{ null, good }) |idle| try std.testing.expectEqualStrings("FAIL", Idle.result(idle, overrun));
        for (wrong) |idle| try std.testing.expectEqualStrings("FAIL", Idle.result(idle, overrun));
    }
}

test "every override names the limits it moves" {
    try expectEqual(null, Override.none.skew_limit_us());
    try expectEqual(0, Override.none.extra_lead_us());
    try expectEqual(0, Override.skew.extra_lead_us());
    for (std.enums.values(Override)) |override| {
        const tag = override.text();
        try expectEqual(override == .none, std.mem.eql(u8, tag, "none"));
        try expectEqual(override.skew_limit_us() != null, std.mem.indexOf(u8, tag, "skew") != null);
        try expectEqual(override.extra_lead_us() != 0, std.mem.indexOf(u8, tag, "lead") != null);
    }
}

test "tick and cycle differences cross the wrap of their counters" {
    const reference_us = (1 << 28) + 3;
    try expectEqual(-8, ticks_after(3 * ticks_per_us - 8, reference_us));
    try expectEqual(40, ticks_after(3 * ticks_per_us + 40, reference_us));
    try expectEqual(-8, ticks_after(0xffff_fff8, 1 << 28));
    try expectEqual(24, cycles_to_ticks(0xffff_ffc4, 60, 80));
    try expectEqual(-24, cycles_to_ticks(60, 0xffff_ffc4, 80));
    try expectEqual(-1, cycles_to_ticks(1, 0, 96));
}

test "samples summarize in any order and count what did not fit" {
    var samples: Samples(4) = .{};
    try expectEqual(null, samples.summary());
    for ([_]i32{ 9, -2, 5, 7, 100 }) |value| samples.add(value);
    try expectEqual(1, samples.dropped);
    const summary = samples.summary().?;
    try expectEqual(-2, summary.min);
    try expectEqual(7, summary.median);
    try expectEqual(9, summary.max);
}

/// A DUT clock with an offset and a rate error against the peer's.
const TestClock = struct {
    offset: i64,
    ppm: i64,

    fn local(self: TestClock, peer_ns: i64) i64 {
        const ns = peer_ns + @divTrunc(peer_ns * self.ppm, 1_000_000);
        return self.offset + @divFloor(ns * ticks_per_us, 1000);
    }

    fn anchor(self: TestClock, peer_ns: i64) Anchor {
        const at = self.local(peer_ns);
        return .{ .peer_us = @divFloor(peer_ns, 1000), .local = .{ .lower = at - 8, .upper = at + 8 } };
    }
};

test "the map removes offset and drift, and its interval holds the true time" {
    for ([_]i64{ -80, 0, 80 }) |ppm| {
        const clock: TestClock = .{ .offset = 987_654_321, .ppm = ppm };
        // Sub-microsecond phases exercise every combination of floors.
        for ([_]i64{ 0, 1, 499, 999 }) |first| for ([_]i64{ 0, 500, 999 }) |second| for ([_]i64{ 0, 333, 999 }) |middle| {
            const before = clock.anchor(1_000_000_000 + first);
            const after = clock.anchor(1_010_000_000 + second);
            const truth = 1_005_130_000 + middle;
            const mapped = map_peer(before, after, @divFloor(truth, 1000)).?;
            try expect(mapped.lower <= clock.local(truth) and clock.local(truth) <= mapped.upper);
            // One bracket plus the two microseconds of the floors.
            try expect(mapped.width() <= 16 + 2 * ticks_per_us + 1);
        };
    }
}

test "the map refuses a capture outside its anchors" {
    const clock: TestClock = .{ .offset = 0, .ppm = 0 };
    const before = clock.anchor(10_000_000);
    const after = clock.anchor(20_000_000);
    try expectEqual(null, map_peer(before, after, 9_999));
    try expectEqual(null, map_peer(before, after, 20_001));
    try expectEqual(null, map_peer(after, before, 15_000));
    try expectEqual(null, map_peer(before, before, 10_000));
}

test "anchors that latched different frames do not share a rate" {
    for ([_]i64{ -80, 80 }) |ppm| {
        const clock: TestClock = .{ .offset = 5, .ppm = ppm };
        try expect(same_rate(clock.anchor(1_000_999), clock.anchor(11_000_000)));
        try expect(same_rate(clock.anchor(1_000_000), clock.anchor(11_000_999)));
    }
    const clock: TestClock = .{ .offset = 0, .ppm = 0 };
    const before = clock.anchor(1_000_000);
    var after = clock.anchor(11_000_000);
    after.local = after.local.plus(.at(5 * ticks_per_us));
    try expect(!same_rate(before, after));
    after.local = after.local.plus(.at(-10 * ticks_per_us));
    try expect(!same_rate(before, after));
    try expect(!same_rate(before, before));
}

test "ticks print as signed microseconds" {
    try std.testing.expectFmt("-0.50 3.06 0.00", "{f} {f} {f}", .{ Us{ .ticks = -8 }, Us{ .ticks = 49 }, Us{ .ticks = 0 } });
}

const limits: Limits = .{ .lateness_us = 10, .uncertainty_us = 500 };

fn us(value: i64) i64 {
    return value * ticks_per_us;
}

/// A launch whose receiver-side interval is `air` after its target.
fn launch_at(air: Span) Launches.Launch {
    return .{ .tx_at_us = 1000, .air = air.plus(.at(us(1000))) };
}

test "a correct launch passes at every interval width up to a symbol and every place in it" {
    var lateness: i64 = 0;
    while (lateness <= us(10)) : (lateness += 8) for ([_]i64{ 0, 31, offset_error }) |shift| {
        const sfd = lateness + shift;
        var width: i64 = 0;
        while (width <= max_width) : (width += 16) {
            for (0..9) |place| {
                const lower = sfd - @divFloor(width * @as(i64, @intCast(place)), 8);
                var launches: Launches = .{ .limits = limits, .chained = false };
                launches.add(launch_at(.{ .lower = lower, .upper = lower + width }), false);
                try expectEqual(.pass, launches.verdict());
            }
        }
    };
}

test "an interval wholly outside the bound fails, also in a repeated batch" {
    for ([_]Span{
        .{ .lower = -max_width - 1, .upper = -1 },
        .at(-1),
        .at(us(10) + offset_error + 1),
        .{ .lower = us(10) + offset_error + 1, .upper = us(26) },
        .{ .lower = us(14), .upper = us(40) },
    }) |outside| for ([_]bool{ false, true }) |repeated| {
        var launches: Launches = .{ .limits = limits, .chained = false };
        for (0..20) |_| launches.add(launch_at(.at(us(2))), false);
        launches.add(launch_at(outside), repeated);
        try expectEqual(.fail, launches.verdict());
        try expectEqual(@as(u32, if (repeated) 20 else 21), launches.measured);
    };
}

test "an interval wider than a symbol that meets the bound is unmeasured" {
    var launches: Launches = .{ .limits = limits, .chained = false };
    for (0..20) |_| launches.add(launch_at(.{ .lower = us(-6), .upper = us(10) + 1 }), false);
    try expectEqual(0, launches.measured);
    try expectEqual(20, launches.causes.get(.wide));
    try expectEqual(.no_verdict, launches.verdict());
    try expectEqual(.no_verdict, launches.median_verdict());
}

test "delivered pair frames with unusable timing are replaced without masking failures" {
    const reference = FrameEvidence.reference(true, true, false, false);
    var launches: Launches = .{ .limits = limits, .chained = false };
    const wide = launch_at(.{ .lower = us(-6), .upper = us(11) });
    const outside = launch_at(.{ .lower = us(20), .upper = us(40) });
    var samples: Replacement = .{ .wanted = 1 };
    samples.record(sample_verdict(false, true, &.{reference}));
    samples.record(sample_verdict(false, true, &.{.{ .state = launches.add_pair_reading(wide) }}));
    try expect(samples.more());
    try expectEqual(0, samples.readings);
    try expectEqual(0, samples.unexplained);
    try expectEqual(.unexplained, sample_verdict(false, true, &.{ reference, .{ .state = .missing } }));
    samples.record(sample_verdict(false, true, &.{.{ .state = launches.add_pair_reading(outside) }}));
    try expectEqual(.fail, samples.result(launches.verdict()));
}

test "a missing final ACK page preserves a verdict with enough readings of each kind" {
    var kinds = [_]Replacement{
        .{ .wanted = 24, .attempts = 192, .readings = 22 },
        .{ .wanted = 24, .attempts = 192, .readings = 24 },
    };
    var tally: Tally = .{ .lost = error.NoPeerLog };
    try expectEqual(.pass, tally.count(tally.finish_ack_samples(&kinds, .pass)));
    // The connected airtime check can report its own verdict after a successful case.
    try tally.end_case();

    kinds[0].readings -= 1;
    tally.lost = error.NoPeerLog;
    try expectEqual(.no_verdict, tally.count(tally.finish_ack_samples(&kinds, .pass)));
    try std.testing.expectError(error.NoPeerLog, tally.end_case());
}

test "a shifted offset fails the median although every launch passes" {
    for ([_]i64{ -3, 13 }) |middle| {
        var launches: Launches = .{ .limits = limits, .chained = false };
        for (0..20) |_| launches.add(launch_at(.{ .lower = us(middle - 5), .upper = us(middle + 5) }), false);
        try expectEqual(.pass, launches.verdict());
        try expectEqual(.fail, launches.median_verdict());
    }
    // Exactly at both ends.
    for ([_]i64{ 0, 10 }) |middle| {
        var launches: Launches = .{ .limits = limits, .chained = false };
        for (0..20) |_| launches.add(launch_at(.{ .lower = us(middle - 5), .upper = us(middle + 5) }), false);
        try expectEqual(.pass, launches.median_verdict());
    }
}

test "one planned launch in ten may go unmeasured, by name" {
    var launches: Launches = .{ .limits = limits, .chained = false };
    try expectEqual(.no_verdict, launches.verdict());
    for (0..18) |_| launches.add(launch_at(.at(us(2))), false);
    launches.skip(.not_heard);
    launches.skip(.no_anchor);
    try expectEqual(.pass, launches.verdict());
    try expectEqual(.pass, launches.median_verdict());
    launches.skip(.drift);
    try expectEqual(.no_verdict, launches.verdict());
    try expectEqual(.no_verdict, launches.median_verdict());
    try expectEqual(1, launches.causes.get(.not_heard));
}

test "a repeated batch leaves no measurement" {
    var launches: Launches = .{ .limits = limits, .chained = false };
    launches.add(launch_at(.at(us(2))), true);
    launches.add(launch_at(.{ .lower = 0, .upper = us(20) }), true);
    try expectEqual(0, launches.measured);
    try expectEqual(0, launches.causes.get(.wide));
    try expectEqual(.no_verdict, launches.verdict());
}

test "the declared uncertainty bounds the receiver side and both antenna limits" {
    // The floor is the overflow plus the SHR, and for CCA->TX the CCA.
    for ([_]bool{ false, true }, [_]i64{ -253, -478 }, [_]i64{ -93, -190 }) |chained, overflow, floor| {
        var launches: Launches = .{ .limits = limits, .chained = chained };
        var launch = launch_at(.{ .lower = us(-2), .upper = us(6) });
        launch.overflow = .{ .lower = us(1000 + overflow), .upper = us(1003 + overflow) };
        launches.add(launch, false);
        try expectEqual(.pass, launches.contract_verdict());
        try expectEqual(us(floor), launches.antenna.min());
        try expectEqual(us(6), launches.antenna.max());

        // Outside on either side, wholly or in part.
        for ([_]struct { i64, i64, Verdict }{
            .{ us(-900), us(-501), .fail },
            .{ us(-900), us(511), .fail },
            .{ us(-900), us(2), .no_verdict },
        }) |case| {
            const early, const air, const expected = case;
            var other: Launches = .{ .limits = limits, .chained = chained };
            var broken = launch_at(.at(air));
            broken.overflow = .at(us(1000) + early);
            other.add(broken, false);
            try expectEqual(expected, other.contract_verdict());
        }
    }
    // An unplaced overflow leaves no antenna limit.
    var launches: Launches = .{ .limits = limits, .chained = false };
    launches.add(launch_at(.at(us(2))), false);
    try expectEqual(.no_verdict, launches.contract_verdict());
}

test "an arrival before the preamble could end decides nothing about the contract" {
    var launches: Launches = .{ .limits = limits, .chained = false };
    var launch = launch_at(.at(us(2)));
    launch.overflow = .at(us(1000 - 98));
    launches.add(launch, false);
    try expectEqual(1, launches.contradictions);
    try expectEqual(.no_verdict, launches.contract_verdict());
}

test "a driver that loses launches fails, and one that sends none does not pass unseen" {
    var armed: Armed = .{};
    try expectEqual(.fail, armed.verdict());
    for (0..19) |_| armed.add(true, .sent);
    armed.add(false, .other);
    try expectEqual(.pass, armed.verdict());
    armed.add(false, .other);
    try expectEqual(.fail, armed.verdict());

    var stopped: Armed = .{};
    for (0..80) |_| stopped.add(false, .other);
    try expectEqual(.fail, stopped.verdict());
    var busy: Armed = .{};
    for (0..80) |_| busy.add(true, .busy);
    try expectEqual(.fail, busy.verdict());
    // Armed, but the frame ended in some other way.
    var wrong: Armed = .{};
    for (0..79) |_| wrong.add(true, .sent);
    wrong.add(true, .other);
    try expectEqual(.fail, wrong.verdict());
}

test "launches that a lost peer prevented are not the driver's" {
    // One refusal in a batch is over one in twenty of what was submitted.
    var armed: Armed = .{ .unmade = 72 };
    for (0..7) |_| armed.add(true, .sent);
    armed.add(false, .other);
    try expectEqual(.no_verdict, armed.verdict());
    try expectEqual(.no_verdict, (Armed{ .unmade = 80 }).verdict());
    // Over one in twenty of the whole run already.
    for (0..4) |_| armed.add(false, .other);
    armed.unmade = 68;
    try expectEqual(.fail, armed.verdict());
    var wrong: Armed = .{ .unmade = 79 };
    wrong.add(true, .other);
    try expectEqual(.fail, wrong.verdict());

    // The median of a few launches says nothing. One outside stands.
    var launches: Launches = .{ .limits = limits, .chained = false, .unmade = 72 };
    for (0..8) |_| launches.add(launch_at(.at(us(13))), false);
    try expectEqual(.no_verdict, launches.verdict());
    try expectEqual(.no_verdict, launches.median_verdict());
    launches.add(launch_at(.at(us(20))), true);
    try expectEqual(.fail, launches.verdict());
}

test "a launch that arbitration took is counted apart, and any other loss fails a strict run" {
    const Result = enum { sent, missed, channel_access_failure, failed };
    const status = Armed.Status.of;
    try expectEqual(.sent, status(Result.sent, null, true));
    try expectEqual(.busy, status(Result.channel_access_failure, 25, true));
    try expectEqual(.coex_break, status(Result.failed, 18, true));
    // Another reason, none, no partner to blame, or a launch never made.
    try expectEqual(.other, status(Result.failed, 17, true));
    try expectEqual(.other, status(Result.failed, null, true));
    try expectEqual(.other, status(Result.failed, 18, false));
    try expectEqual(.other, status(Result.missed, 18, true));

    var armed: Armed = .{ .strict = true };
    for (0..10) |_| armed.add(true, .coex_break);
    try expectEqual(.no_verdict, armed.verdict());
    armed.add(true, .busy);
    armed.add(true, .sent);
    try expectEqual(.pass, armed.verdict());
    try expectEqual(10, armed.coex_break);
    try expectEqual(1, armed.busy);
    var lost = armed;
    for (0..80) |_| lost.add(true, .sent);
    lost.add(false, .other);
    try expectEqual(.fail, lost.verdict());
    lost.strict = false;
    try expectEqual(.pass, lost.verdict());
    armed.add(true, .other);
    try expectEqual(.fail, armed.verdict());
}

test "coexistence losses are counted between two readings" {
    const before: Losses = .{ .latches = .{ 4, 0, 0, 1, 0 }, .hardware = .{ 9, 0, 0, 0, 2 } };
    var after = before;
    try expect(!after.since(before).any());
    after.latches[3] += 1;
    after.hardware[0] += 2;
    const taken = after.since(before);
    try expect(taken.any());
    try expect(taken.has(0) and taken.has(3) and !taken.has(4));
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0/0/0/1/0+2/0/0/0/0", try std.fmt.bufPrint(&buffer, "{f}", .{taken}));
}

test "a wide anchor repeats its batch up to the limit" {
    var retakes: Retakes = .{};
    try expect(!retakes.again(Retakes.max_anchor));
    for (0..Retakes.limit) |_| try expect(retakes.again(Retakes.max_anchor + 1));
    try expect(!retakes.again(Retakes.max_anchor + 1));
    try expectEqual(3, retakes.total);
    // The next batch has its own retakes.
    try expect(retakes.again(Retakes.max_anchor + 1));
    try expect(!retakes.again(0));
    try expectEqual(4, retakes.total);
}

test "a window without a reading needs a coexistence loss" {
    const loss: Losses = .{ .hardware = .{ 1, 0, 0, 0, 0 } };
    var windows: Windows = .{};
    windows.add(true, true, .{});
    windows.add(true, false, loss);
    windows.add(false, true, loss);
    try expectEqual(0, windows.unexplained);
    windows.add(true, false, .{});
    windows.add(false, true, .{});
    try expectEqual(2, windows.unexplained);
    try expectEqual(3, windows.opened);
    try expectEqual(3, windows.closed);
}

test "TIMER0 counts place the start within one read, and refuse to disagree" {
    // Started at 100 us + 5 ticks; one read every 11 ticks from 40 us on.
    const start = us(100) + 5;
    var clocks: [17]u64 = undefined;
    var counts: [16]u32 = undefined;
    for (&clocks, 0..) |*clock, i| clock.* = @intCast(start + us(40) + 3 + 11 * @as(i64, @intCast(i)));
    for (&counts, clocks[0..16]) |*count, clock| count.* = @intCast(@divFloor(@as(i64, @intCast(clock)) + 6 - start, ticks_per_us));
    const placed = start_from_counts(&clocks, &counts).?;
    try expect(placed.lower <= start and start <= placed.upper);
    try expect(placed.width() <= 11 + 1);
    try expectEqual(null, start_from_counts(&clocks, &.{}));
    counts[9] += 2;
    try expectEqual(null, start_from_counts(&clocks, &counts));
}

test "a launch command inside the bound passes at every width up to a symbol, and may cross it" {
    var late: i64 = 0;
    while (late <= us(10)) : (late += 8) {
        var width: i64 = 0;
        while (width <= max_width) : (width += 16) for (0..9) |place| {
            const lower = us(1000) + late - @divFloor(width * @as(i64, @intCast(place)), 8);
            var overflows: Overflows = .{ .lateness_us = 10 };
            overflows.add(1000, .{ .lower = lower, .upper = lower + width });
            try expectEqual(.pass, overflows.verdict(1));
        };
    }
}

test "a launch command wholly outside the bound fails, and a wide one is unmeasured" {
    for ([_]Span{ .at(us(1000) - 1), .{ .lower = us(1010) + 1, .upper = us(1040) } }) |span| {
        var overflows: Overflows = .{ .lateness_us = 10 };
        for (0..20) |_| overflows.add(1000, .at(us(1003)));
        overflows.add(1000, span);
        try expectEqual(.fail, overflows.verdict(21));
    }
    var overflows: Overflows = .{ .lateness_us = 10 };
    for (0..18) |_| overflows.add(1000, .at(us(1003)));
    for (0..2) |_| overflows.add(1000, .{ .lower = us(1000), .upper = us(1016) + 1 });
    try expectEqual(2, overflows.unmeasured);
    try expectEqual(.pass, overflows.verdict(20));
    try expectEqual(.no_verdict, overflows.verdict(21));
    try expectEqual(.no_verdict, (Overflows{ .lateness_us = 10 }).verdict(0));
}

test "a moment counted in cycles lands on the clock" {
    const cycles_per_us = 80;
    // The counter wraps between the moment and the sample.
    const moment: u32 = 0xffff_ff00;
    for ([_]u32{ 300, 337, 4_000 }) |later| {
        const latch = moment +% later;
        const latched_at = @as(i64, 1 << 20) * 5; // 1/5 tick per cycle
        const truth = @divFloor(latched_at - @as(i64, later), 5);
        const span = cycles_on_clock(.{ moment -% 20, moment +% 20 }, .{
            .cycles = .{ latch -% 100, latch +% 50 },
            .ticks = 1 << 20,
        }, cycles_per_us);
        try expect(span.lower <= truth and truth <= span.upper);
        try expect(span.width() <= 40);
    }
}

test "TIMER0's run error spans its two brackets" {
    const start: u32 = 0xffff_f000;
    const span = run_error(.{ start, start +% 20 }, .{ start +% 60 * 80, start +% 60 * 80 + 40 }, 60, 80);
    try expectEqual(-4, span.lower);
    try expectEqual(8, span.upper);
}

test "a definite wrong result ends a case, and lost frames leave no verdict" {
    var lossy: Attempts = .{ .wanted = 2, .limit = 4 };
    for ([_]Trial{ .lost, .good, .lost, .good }) |trial| {
        try expect(lossy.more());
        lossy.add(trial);
    }
    try expect(!lossy.more());
    try expectEqual(.pass, lossy.verdict());

    var out: Attempts = .{ .wanted = 2, .limit = 3 };
    for ([_]Trial{ .good, .lost, .lost }) |trial| out.add(trial);
    try expect(!out.more());
    try expectEqual(.no_verdict, out.verdict());

    var wrong: Attempts = .{ .wanted = 2, .limit = 4 };
    for ([_]Trial{ .good, .wrong }) |trial| wrong.add(trial);
    try expect(!wrong.more());
    try expectEqual(.fail, wrong.verdict());
    wrong.add(.good);
    try expectEqual(.fail, wrong.verdict());
}

test "a closed window needs proof on both sides, and a frame in it is final" {
    const good = [_]Frame{
        .{ .role = .proof, .sent = true, .deliveries = 1 },
        .{ .role = .heard, .sent = true, .deliveries = 1 },
        .{ .role = .silent, .sent = true, .deliveries = 0 },
        .{ .role = .proof, .sent = true, .deliveries = 1 },
    };
    try expectEqual(.good, window_trial(&good));
    for (0..good.len) |i| {
        var unsent = good;
        unsent[i].sent = false;
        unsent[i].deliveries = 0;
        try expectEqual(.lost, window_trial(&unsent));
        var missing = good;
        missing[i].deliveries = 0;
        try expectEqual(@as(Trial, if (good[i].role == .silent) .good else .lost), window_trial(&missing));
        var again = good;
        again[i].deliveries += 1;
        try expectEqual(.wrong, window_trial(&again));
    }
    // A lost frame elsewhere does not excuse it.
    var both = good;
    both[0].deliveries = 0;
    both[2].deliveries = 1;
    try expectEqual(.wrong, window_trial(&both));
}

test "a receiver that stays on after a window's last frame is final" {
    const good = [_]Frame{
        .{ .role = .proof, .sent = true, .deliveries = 1 },
        .{ .role = .silent, .sent = true, .deliveries = 0 },
        .{ .role = .proof, .sent = true, .deliveries = 1 },
    };
    try expectEqual(.good, window_end_trial(.{ .held = true, .closed = true }, &good));
    // The window's end met no frame.
    try expectEqual(.lost, window_end_trial(.{ .held = false, .closed = true }, &good));
    for ([_]bool{ true, false }) |held| {
        try expectEqual(.wrong, window_end_trial(.{ .held = held, .closed = false }, &good));
        var heard = good;
        heard[1].deliveries = 1;
        try expectEqual(.wrong, window_end_trial(.{ .held = held, .closed = true }, &heard));
    }
    var unproven = good;
    unproven[2].deliveries = 0;
    try expectEqual(.lost, window_end_trial(.{ .held = true, .closed = true }, &unproven));
}

test "a receiver that a timed TX after Sleep leaves off is final" {
    const good = [_]Frame{
        .{ .role = .proof, .sent = true, .deliveries = 1 },
        .{ .role = .silent, .sent = true, .deliveries = 0 },
        .{ .role = .heard, .sent = true, .deliveries = 1 },
    };
    const right: TxAfterSleep = .{ .status = .sent, .off_before = true, .on_after = true };
    try expectEqual(.good, tx_after_sleep_trial(right, &good));
    var early = good;
    early[1].deliveries = 1;
    try expectEqual(.wrong, tx_after_sleep_trial(right, &early));
    var missing = good;
    missing[2].deliveries = 0;
    try expectEqual(.lost, tx_after_sleep_trial(right, &missing));
    // A lost frame does not excuse a receiver that is off, or on too early.
    for ([_]*const [3]Frame{ &good, &missing }) |frames| {
        for ([_]TxResult{ .missed, .other }) |status| {
            var seen = right;
            seen.status = status;
            try expectEqual(.wrong, tx_after_sleep_trial(seen, frames));
        }
        inline for (.{ "off_before", "on_after" }) |field| {
            var seen = right;
            @field(seen, field) = false;
            try expectEqual(.wrong, tx_after_sleep_trial(seen, frames));
        }
    }
}

test "an ACK case separates a lost frame from a wrong driver" {
    const before: AckExchange = .{ .status = .sent, .deliveries = 1, .ack_sent = true, .peer_acked = true, .peer_heard_tx = true, .aborted = false };
    const across: AckExchange = .{ .status = .missed, .deliveries = 1, .ack_sent = true, .peer_acked = true, .peer_heard_tx = false, .aborted = false };
    const cut: AckExchange = .{ .status = .sent, .deliveries = 0, .ack_sent = false, .peer_acked = false, .peer_heard_tx = false, .aborted = true };
    const cases = [_]struct { AckCase, AckExchange }{ .{ .ack_before, before }, .{ .ack_across, across }, .{ .frame_across, cut } };
    for (cases) |entry| {
        const case, const good = entry;
        try expectEqual(.good, ack_trial(case, good));
        var seen = good;
        seen.peer_acked = null;
        try expectEqual(.lost, ack_trial(case, seen));
        // Wrong status, two deliveries, and an ACK for an undelivered frame.
        for ([_]TxResult{ .sent, .missed, .other }) |status| if (status != good.status) {
            seen = good;
            seen.status = status;
            try expectEqual(.wrong, ack_trial(case, seen));
        };
        seen = good;
        seen.deliveries = 2;
        try expectEqual(.wrong, ack_trial(case, seen));
        seen = good;
        seen.deliveries = 0;
        seen.peer_acked = true;
        try expectEqual(.wrong, ack_trial(case, seen));
    }
    // A frame or an ACK that got lost.
    for ([_]struct { AckCase, AckExchange }{ .{ .ack_before, before }, .{ .ack_across, across } }) |entry| {
        const case, const good = entry;
        var seen = good;
        seen.peer_acked = false;
        try expectEqual(.lost, ack_trial(case, seen));
        seen = .{ .status = .sent, .deliveries = 0, .ack_sent = false, .peer_acked = false, .peer_heard_tx = true, .aborted = false };
        try expectEqual(.lost, ack_trial(case, seen));
        seen.status = .missed;
        try expectEqual(.wrong, ack_trial(case, seen));
        seen = good;
        seen.ack_sent = false;
        try expectEqual(.wrong, ack_trial(case, seen));
    }
    var seen = before;
    seen.peer_heard_tx = false;
    try expectEqual(.lost, ack_trial(.ack_before, seen));
    // `missed`, yet on air.
    seen = across;
    seen.peer_heard_tx = true;
    try expectEqual(.wrong, ack_trial(.ack_across, seen));
    // Never noticed by the DUT, or received whole.
    seen = cut;
    seen.aborted = false;
    try expectEqual(.lost, ack_trial(.frame_across, seen));
    seen = cut;
    seen.deliveries = 1;
    try expectEqual(.wrong, ack_trial(.frame_across, seen));
}

test "an ACK case without the peer's log still fails on what the driver reported" {
    // No case is good without the log.
    const quiet: AckExchange = .{ .status = .sent, .deliveries = 0, .ack_sent = false, .peer_acked = null, .peer_heard_tx = false, .aborted = false };
    for (std.enums.values(AckCase)) |case| {
        try expectEqual(.lost, ack_trial(case, quiet));
        var seen = quiet;
        seen.aborted = true;
        try expectEqual(.lost, ack_trial(case, seen));
        seen.status = .other;
        try expectEqual(.wrong, ack_trial(case, seen));
        seen = quiet;
        seen.ack_sent = true;
        seen.deliveries = 2;
        try expectEqual(.wrong, ack_trial(case, seen));
        // Delivered without an ACK, though it asked for one.
        seen = quiet;
        seen.deliveries = 1;
        try expectEqual(.wrong, ack_trial(case, seen));
    }
}

test "the ACK cases put the launch stage where their names say" {
    const frame_end = 512;
    const ack = .{ .start = 704, .end = 1_056 };
    try expect(AckCase.frame_across.stage_us() < frame_end);
    try expect(AckCase.ack_across.stage_us() > ack.start and AckCase.ack_across.stage_us() < ack.end);
    try expect(AckCase.ack_before.stage_us() > ack.end + 64);
}

test "a queued TX that ends early or not at all is final" {
    const good: QueuedReceive = .{ .status = .sent, .ended_early = false, .deliveries = 1, .peer_heard_tx = true };
    try expectEqual(.good, queue_trial(good));
    var seen = good;
    seen.status = .missed;
    try expectEqual(.wrong, queue_trial(seen));
    seen = good;
    seen.ended_early = true;
    try expectEqual(.wrong, queue_trial(seen));
    seen = good;
    seen.deliveries = 2;
    try expectEqual(.wrong, queue_trial(seen));
    seen = good;
    seen.deliveries = 0;
    try expectEqual(.lost, queue_trial(seen));
    seen = good;
    seen.peer_heard_tx = false;
    try expectEqual(.lost, queue_trial(seen));
}

test "a hold is silent only if none of its scans shows energy" {
    const energy: Energy = .{ .idle = -90, .control = -50 };
    try expectEqual(-70, energy.threshold());
    try expectEqual(.pass, energy.judge(&.{ -70, -70, -90 }));
    try expectEqual(.no_verdict, energy.judge(&.{ -90, -40, -91, -45, -88 }));
    try expectEqual(.fail, energy.judge(&.{ -52, -40, -91, -45, -88 }));
    try expectEqual(.no_verdict, (Energy{ .idle = -60, .control = -51 }).judge(&.{ -90, -90 }));
    var values = [_]i8{ -50, -90, -88 };
    try expectEqual(-88, median(&values));
}

test "a window point needs all its trials, and a silent one no frame" {
    const heard: Point = .{ .x = 0, .heard = true };
    try expectEqual(.pass, heard.judge(10, 8, 10));
    try expectEqual(.fail, heard.judge(10, 7, 10));
    try expectEqual(.no_verdict, heard.judge(9, 9, 10));
    const silent: Point = .{ .x = 0 };
    try expectEqual(.pass, silent.judge(10, 0, 10));
    try expectEqual(.fail, silent.judge(3, 1, 10));
    try expectEqual(.no_verdict, silent.judge(9, 0, 10));
}

test "a silent trial counts only with proof of hearing around it" {
    const heard: Point = .{ .x = 0, .heard = true };
    const silent: Point = .{ .x = 0 };
    const quiet: Point.Place = .{ .before = true, .after = true, .sent = true, .heard = false };
    try expectEqual(false, silent.trial(quiet));
    try expectEqual(false, heard.trial(quiet));
    var place = quiet;
    place.after = false;
    try expectEqual(null, silent.trial(place));
    try expectEqual(false, heard.trial(place));
    place.heard = true;
    try expectEqual(true, silent.trial(place));
    place = quiet;
    place.before = false;
    try expectEqual(null, silent.trial(place));
    place = quiet;
    place.sent = false;
    try expectEqual(null, silent.trial(place));
}

test "the silent points clear the open lead and the close latency" {
    const points = comptime window_points(310, 128);
    for (points) |point| if (point.name != null and !point.heard)
        try expect(point.x < -310 or point.x > window_us + 128);
    // The sweeps reach both.
    try expectEqual(-308, points[12].x);
    try expectEqual(window_us + 100, points[18].x);
}

test "a moment is never placed earlier than it can have been" {
    // The latch came between cycles 1000 and 1160 and read tick 16 * 500 + 3.
    const latch: Latch = .{ .cycles = .{ 1_000, 1_160 }, .ticks = 16 * 500 + 3 };
    for ([_]u32{ 80, 96, 160 }) |cpu| {
        // Every place of the latch in its bracket and of the clock in its tick.
        for ([_]u32{ 1_000, 1_077, 1_160 }) |latched| for ([_]f64{ 0, 0.5, 0.999 }) |part| {
            for ([_]u32{ 900, 1_000, 1_161, 5_003 }) |moment| {
                const cycles: f64 = @floatFromInt(@as(i64, moment) - latched);
                const time = 3 + part + cycles * 16 / @as(f64, @floatFromInt(cpu));
                const latest = latest_after(moment, latch, 500, cpu);
                try expect(@as(f64, @floatFromInt(latest)) >= time);
                // At most the bracket and the two roundings above it.
                try expect(@as(f64, @floatFromInt(latest)) < time + 160 * 16 / @as(f64, @floatFromInt(cpu)) + 2.01);
            }
        };
    }
    // Cycle counts wrap.
    const wrapped: Latch = .{ .cycles = .{ 0xffff_fff0, 0xffff_fff8 }, .ticks = 16 };
    try expectEqual(1 + 32, latest_after(144, wrapped, 1, 80));
}

test "the time since a latch leaves out the probe and rounds down" {
    const latch: Latch = .{ .cycles = .{ 100, 200 }, .ticks = 0 };
    // At 160 MHz, 160 cycles from the end of the bracket are 1 us.
    try expectEqual(16, shortest_since(360, latch, 0, 160));
    try expectEqual(15, shortest_since(359, latch, 0, 160));
    try expectEqual(16, shortest_since(400, latch, 40, 160));
    try expectEqual(15, shortest_since(399, latch, 40, 160));
    // The probe can take longer than all that was measured.
    try expect(shortest_since(210, latch, 40, 160) < 0);
}

test "cycles round against an upper limit" {
    try expectEqual(16, cycles_to_ticks_up(0, 80, 80));
    try expectEqual(17, cycles_to_ticks_up(0, 81, 80));
    try expectEqual(16, cycles_to_ticks(0, 81, 80));
    try expectEqual(80, whole_us(5 * 16 + 15));
    try expectEqual(-16, whole_us(-1));
}

test "a hold that was cut short takes the case's pass and never fails it" {
    var holds: Holds = .{};
    holds.add(false, true);
    try expectEqual(.pass, holds.verdict(holds.wrong != 0, true));
    try expectEqual(.no_verdict, holds.verdict(holds.wrong != 0, false));
    // Whatever the driver did after it.
    for ([_]bool{ true, false }) |right| {
        holds.add(true, right);
        try expectEqual(1, holds.held);
        try expectEqual(.no_verdict, holds.verdict(holds.wrong != 0, true));
    }
    holds.add(false, false);
    try expectEqual(.fail, holds.verdict(holds.wrong != 0, true));
}

test "a budget is judged by its slowest reading and the margin" {
    var most: Budget = .{ .limit = 176 };
    try std.testing.expectEqualStrings("unmeasured", most.within());
    try expectEqual(null, most.left());
    // 160 and a tenth of it are the limit.
    for ([_]i32{ 100, 160, 20 }) |value| most.add(value);
    try std.testing.expectEqualStrings("yes", most.within());
    try expectEqual(0, most.left());
    most.add(161);
    most.add(5);
    try std.testing.expectEqualStrings("no", most.within());
    try expectEqual(-2, most.left());
    try expectEqual(161, most.worst.?.measured);
    try expectEqual(5, most.count);

    var least: Budget = .{ .limit = 20, .least = true };
    for ([_]i32{ 40, 22, 90 }) |value| least.add(value);
    try std.testing.expectEqualStrings("yes", least.within());
    try expectEqual(0, least.left());
    least.add(21);
    least.add(300);
    try std.testing.expectEqualStrings("no", least.within());
    try expectEqual(-1, least.left());
    try expectEqual(21, least.worst.?.measured);
}

test "the stage work is the sum of one launch from its deadline" {
    // 160 cycles at 16 cycles per us are 160 ticks.
    try expectEqual(160, stage_work(&.{ 100, 20, 40 }, 0, 16));
    try expectEqual(160, stage_work(&.{ 100, 20, 40 }, 700, 16));
    try expectEqual(130, stage_work(&.{ 100, 20, 40 }, -30, 16));
    // Rounded up, once.
    try expectEqual(2, stage_work(&.{ 5, 1 }, 0, 80));
}

test "the watchdog's rest has room for the margin of the steps before the first pass" {
    var rest: Budget = .{ .limit = 0, .least = true };
    rest.add_reading(watchdog_left(14, 131));
    try std.testing.expectEqualStrings("yes", rest.within());
    rest.add_reading(watchdog_left(13, 131));
    try std.testing.expectEqualStrings("no", rest.within());
    try expectEqual(13, rest.worst.?.measured);
}

test "a part that is not the driver's own steps enters a budget without a margin" {
    // The entry takes its whole allowance, and so do the steps after it.
    var most: Budget = .{ .limit = 64 + 110 };
    most.add_reading(.{ .measured = 164, .judged = 64 + 100 + margin_of(100) });
    try expectEqual(0, most.left());
    // Slower as measured, but with less of it to allow for.
    most.add_reading(.{ .measured = 170, .judged = 170 });
    try expectEqual(164, most.worst.?.measured);
    most.add_reading(.{ .measured = 165, .judged = 165 + margin_of(101) });
    try expectEqual(165, most.worst.?.measured);
    try expectEqual(-2, most.left());
    // Nothing is taken off a time that is less than none.
    try expectEqual(0, margin_of(-50));
    try expectEqual(1, margin_of(1));
}

test "strict standalone all-busy launches fail while coexistence has no verdict" {
    var armed: Armed = .{ .strict = true };
    for (0..16) |_| armed.add(true, .busy);
    try std.testing.expectEqual(.fail, armed.verdict());
    armed.coexistence = true;
    try std.testing.expectEqual(.no_verdict, armed.verdict());
}
