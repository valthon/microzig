//! Compares what the driver said in a trial with what the peer heard and sent, and
//! with what RAIL told the driver, against the case.
//!
//! A trial passes only on evidence of everything that it is about, from the side
//! that can know it. What has no evidence gives no result, and the trial is
//! repeated: each cause is counted by itself and has a limit in every part. A
//! contradiction is a failure and is never repeated away, and one that the driver
//! shows alone does not wait for the peer's report.
const std = @import("std");
const drivers = @import("microzig").drivers;
const protocol = @import("protocol.zig");
const cases = @import("cases.zig");

const Interface = drivers.base.IEEE802154_Radio;
const Case = cases.Case;
const Report = protocol.Report;
const Seen = protocol.Seen;

/// What the EFR32MG24 saw of a trial. Times are as in the case, on its clock.
pub const Local = struct {
    accepted: [2]?i32 = .{ null, null },
    /// The driver refused the request with something else than `Busy`, or for too long.
    refused: bool = false,
    started: [9]Started = undefined,
    started_count: u8 = 0,
    done: [2]?Done = .{ null, null },
    /// Terminals without a request, or a second one.
    extra_done: u8 = 0,
    rx: [12]Rx = undefined,
    rx_count: u8 = 0,
    /// The driver reported more than fits here, which is more than any case has.
    overflow: bool = false,
    fcs_errors: u8 = 0,
    overruns: u8 = 0,
    aborts: u8 = 0,
    faults: u8 = 0,
    reason: ?Interface.FaultReason = null,
    calls: [2]?Called = .{ null, null },
    /// What RAIL raised, before an injection takes it away.
    raw: [64]Raw = undefined,
    raw_count: u8 = 0,
    raw_overflow: bool = false,
    /// Around the call that closed reception.
    closing_at: ?i32 = null,
    closed_at: ?i32 = null,
    /// When the injection first did its work.
    injected_at: ?i32 = null,
    /// When a delay of the injection was over.
    released_at: ?i32 = null,
    aes: ?bool = null,
    level: ?i8 = null,
    clear: ?bool = null,
    /// A scan or CCA ended without a result.
    no_result: bool = false,
    impossible_events: u32 = 0,
    longest_mask_us: cases.Times = .initFill(0),
    longest_callback_us: u32 = 0,

    pub const Started = struct { request: u8, attempt: u16, at: ?i32 };
    pub const Done = struct {
        status: Interface.TxStatus,
        at: ?i32,
        read_at: i32,
        counter: ?u32 = null,
        /// `ack_check` of the ACK that the driver has handed out.
        ack: ?u32 = null,
    };
    pub const Rx = struct {
        /// Null for a frame without a number.
        sequence: ?u8,
        at: ?i32,
        fcs_ok: bool = true,
        /// The octets are those of the frame in the script.
        intact: bool = true,
        ack_sent: bool = false,
        pending: bool = false,
        /// Of its secured ACK.
        counter: ?u32 = null,
        rssi: i8 = 0,
    };
    pub const Called = struct { before: i32, after: i32, failure: ?anyerror = null };
    pub const Raw = struct { at: i32, what: What };
    pub const What = enum {
        /// A frame or an ACK has arrived, with any FCS.
        packet,
        /// For another address.
        filtered,
        /// The other ends of a frame. RAIL aborts one that the driver cuts, and some
        /// of those that it does not want.
        bad_fcs,
        aborted,
        overflow,
        ack_timeout,
        ack_sent,
        /// The preamble has begun.
        tx_started,
        tx_sent,
        tx_aborted,
        tx_underflow,
        /// The driver has called the calibration, or has done so while its own
        /// transmit had the radio.
        calibrated,
        calibrated_in_transmit,
    };

    pub fn start(self: *Local, started: Started) void {
        self.append("started", "started_count", "overflow", started);
    }

    pub fn receive(self: *Local, rx: Rx) void {
        self.append("rx", "rx_count", "overflow", rx);
    }

    pub fn note(self: *Local, raw: Raw) void {
        self.append("raw", "raw_count", "raw_overflow", raw);
    }

    fn append(self: *Local, comptime list: []const u8, comptime count: []const u8, comptime full: []const u8, item: anytype) void {
        if (@field(self, count) == @field(self, list).len) {
            @field(self, full) = true;
            return;
        }
        @field(self, list)[@field(self, count)] = item;
        @field(self, count) += 1;
    }

    pub fn starts(self: *const Local) []const Started {
        return self.started[0..self.started_count];
    }

    pub fn received(self: *const Local) []const Rx {
        return self.rx[0..self.rx_count];
    }

    /// The first of its kind from `from` to `to`.
    fn raised(self: *const Local, what: What, from: i32, to: i32) ?i32 {
        for (self.raw[0..self.raw_count]) |raw| if (raw.what == what and raw.at >= from and raw.at <= to) return raw.at;
        return null;
    }
};

/// Why a trial has no result.
pub const Loss = enum {
    /// The task did not go out, or the peer has no report or more than fits in one.
    task,
    report,
    /// The wrapper around RAIL noted more than fits.
    log,
    /// The peer did not send a frame of its script.
    not_sent,
    /// It did, and the radio of the EFR32MG24 took no notice, or found it damaged.
    unseen,
    damaged,
    /// The same for our frame at the peer.
    frame_unheard,
    frame_damaged,
    /// Our ACK, that the driver reports, at the peer.
    ack_unheard,
    /// The peer's ACK: not made in time, not seen by RAIL, or damaged.
    ack_not_made,
    ack_unseen,
    ack_damaged,
    /// Not for this node, as RAIL says. Damage can do that to the address, but hardly
    /// ever.
    ack_filtered,
    /// An ACK that nobody here has asked for.
    foreign,
    channel_busy,
    /// The two events of the trial did not meet.
    no_overlap,
    not_injected,
};

pub const Reason = enum {
    too_many_events,
    fault,
    no_fault,
    wrong_fault,
    refused,
    call_failed,
    slow_stop,
    impossible_event,
    // Frames of the peer.
    invented,
    wrong_bytes,
    not_delivered,
    delivered_twice,
    not_filtered,
    after_close,
    heard_while_off,
    aborted,
    overrun,
    no_overrun,
    not_marked_bad,
    error_not_reported,
    ack_without_frame,
    ack_twice,
    ack_unlike_frame,
    ack_unverified,
    ack_not_sent,
    ack_claimed,
    ack_not_owed,
    ack_not_withheld,
    ack_was_heard,
    ack_time,
    ack_cut,
    ack_too_loud,
    wrong_pending,
    csl_time,
    // Frames of the EFR32MG24.
    terminals,
    wrong_status,
    unexpected_start,
    unexpected_frame,
    start_not_reported,
    start_claimed,
    attempts,
    sent_twice,
    unprotected,
    bad_frame_sent,
    /// Other addresses, PANs or numbers than the request has.
    wrong_head,
    good_frame_refused,
    counter_order,
    counter_repeated,
    counter_not_reported,
    sent_early,
    sent_late,
    wrong_time,
    ack_invented,
    /// The driver hands out another ACK than the peer has sent, or none.
    wrong_ack,
    ack_refused,
    short_wait,
    slow_no_ack,
    not_missed,
    after_stop,
    not_calibrated,
    calibrated_in_transmit,
    // Measurements.
    aes_answer,
    no_result,
    level,
    clear,
};

pub const Verdict = union(enum) {
    pass,
    lost: Loss,
    fail: Reason,
};

/// A verdict and the numbers behind it.
pub const Judgement = struct {
    verdict: Verdict,
    /// Beside the verdict, so that a driver that is slow everywhere cannot hide what else
    /// is wrong: a masked section or a callback was over its limit, or the measurement did
    /// not find the hold that was put there.
    long_mask: bool = false,
    long_callback: bool = false,
    /// In a sweep: the frame was sent or acknowledged.
    good: ?bool = null,
    /// An injection that finds its place only in some trials has acted.
    acted: ?bool = null,
    /// Of a timed frame, at the peer.
    lateness: ?i32 = null,
    /// From the end of a frame to the end of the SFD of its ACK, at the peer.
    ack_delay: ?i32 = null,
    /// How far a frame was from the driver's close of reception, of those that
    /// ended their SFD before it and were not received.
    unseen: ?i32 = null,
    stop_us: ?i32 = null,
    csl_error: ?i32 = null,
    /// dB, frame less ACK.
    power_step: ?i32 = null,
    level: ?i32 = null,
};

/// Counters rise over the whole session. An ACK and a frame use the same ones.
pub const Session = struct {
    last_counter: ?u32 = null,

    fn note(self: *Session, counter: u32) void {
        self.last_counter = @max(self.last_counter orelse counter, counter);
    }
};

/// Between two time stamps of the same moment, one of each board. Two crystals 40 ppm
/// off in opposite directions make 3 us of the longest trial.
const clock_slack_us = 6;
/// Turnaround and synchronization, IEEE 802.15.4-2006 6.4.1 and 6.3.
const ack_delay_us = 192 + 160;
const ack_slack_us = 22;
/// `TxRequest.tx_at_us`: late by `tx_at_lateness_us`, and off by the
/// uncertainty of the clock either way. The peer gives whole microseconds, so a frame
/// that is on time can also be 1 us early there.
const lateness_us = 4;
const uncertainty_us = 10;
const same_time_us = clock_slack_us + uncertainty_us;
/// A frame shows in the radio's state that long after its SFD.
const seen_after_us = 16 + 4;
/// RAIL waits so long for the SFD of an ACK.
const ack_wait_us = 672;
/// An ACK of the peer that comes by then has to be taken.
const ack_in_time_us = ack_wait_us - 12;
/// ACK wait, the peer's turnaround, and the way through the driver.
const no_ack_limit_us = ack_wait_us + 1_300;
/// An event reaches the wrapper that long after its cause: the callback's latency,
/// and what the foreground and another callback can hold back.
const event_latency_us = 500;
/// The same without an injection and without a masked call: 29 us, a callback in
/// progress or a masked section and one of RAIL's interrupts that take 95 us, and the
/// time stamps.
const prompt_us = 29 + 95 + same_time_us;
/// A launch that begins so long after its commitment is too late: 750 us less the
/// 443 us that it needs, and with a CCA 1,200 us less 897 us.
const spare_us = [2]i32{ 307, 303 };
/// The peer notes a frame from its PHR and three octets on. A stop takes effect 30 us
/// after the call at the latest.
const audible_us = 4 * protocol.octet_us + 30 + clock_slack_us;
/// An ACK that ends so long before the commitment has to go out. The driver decides on
/// an estimate of that end, which is up to 35 us late.
const fit_us = 80;
/// From a call during the backoff to the end of the SFD: a clear channel is found
/// in between, and the preamble follows.
const still_waiting_us = 121 + 160 + clock_slack_us;
/// A setting is a few stores and one look at the frame in progress. Once in a while
/// a callback comes in between.
const setting_us = 300;
const power_step_db = 6;
const csl_slack_us = 120;

const longest_us = protocol.octet_us * (1 + 127);
/// PHR, frame control, sequence number, PAN and short address.
const address_us = 8 * protocol.octet_us;

/// Between two moments on the air, of a frame that is under way.
const Span = struct {
    from: i32,
    to: i32,

    fn meets(self: Span, from: i32, to: i32) bool {
        return self.from < to and from < self.to;
    }
};

const Trial = struct {
    case: *const Case,
    local: *const Local,
    report: *const Report,
    out: *Judgement,

    fn sequence(index: usize) u8 {
        return protocol.peer_sequence + @as(u8, @intCast(index));
    }

    fn sent_at(self: *const Trial, index: usize) ?i32 {
        const sent = self.report.sent[index];
        return if (sent.sent) @intCast(sent.at) else null;
    }

    /// From the end of its SFD to its end.
    fn sent_span(self: *const Trial, index: usize) ?Span {
        const at = self.sent_at(index) orelse return null;
        return .{ .from = at, .to = at + air_us(self.case.script.sends[index].frame) };
    }

    /// The peer sends or turns around, so it cannot hear what comes then.
    fn is_deaf(self: *const Trial, from: i32, to: i32) bool {
        for (0..self.case.script.count) |index| {
            const span = self.sent_span(index) orelse continue;
            if (span.meets(from - 100, to + 300)) return true;
        }
        return false;
    }

    /// Our own frame was on the air when the peer's frame came.
    fn is_talking(self: *const Trial, at: i32) bool {
        const transmit = self.case.transmit orelse return false;
        for (self.local.starts()) |started| {
            const begin = started.at orelse return true;
            if (at > begin - 700 and at < begin + air_us(transmit.frame) + 1_300) return true;
        }
        return false;
    }

    /// The report of the driver on a frame of the script.
    fn delivery(self: *const Trial, index: usize) ?*const Local.Rx {
        const at = self.sent_at(index) orelse return null;
        for (self.local.received()) |*rx| if (is_of(rx, &self.case.script.sends[index], index, at)) return rx;
        return null;
    }

    fn is_of(rx: *const Local.Rx, send: *const protocol.Send, index: usize, at: i32) bool {
        if (rx.at) |time| if (@abs(time - at) > same_time_us) return false;
        // Damage can hit the number as well.
        if (!rx.fcs_ok) return true;
        return rx.sequence == @as(?u8, if (send.frame.no_sequence) null else sequence(index));
    }

    const Arrival = enum { none, packet, filtered, bad_fcs, aborted, overflow };

    /// What RAIL made of a frame of the peer, or of its ACK.
    fn arrival(self: *const Trial, span: Span) Arrival {
        const to = span.to + event_latency_us + self.case.injection.delay_us();
        // RAIL checks the FCS at the end. The others can come before.
        inline for (.{ .packet, .bad_fcs }) |what|
            if (self.local.raised(what, span.to - same_time_us, to) != null) return what;
        inline for (.{ .filtered, .aborted, .overflow }) |what|
            if (self.local.raised(what, span.from, to) != null) return what;
        return .none;
    }

    /// A frame ended as RAIL ends one that is cut while the driver closed reception.
    /// The driver takes that for a frame that RAIL did not want.
    fn is_cut_by_closing(self: *const Trial) bool {
        const from = (self.local.closing_at orelse return false) - clock_slack_us;
        return self.local.raised(.aborted, from, self.local.closed_at.? + event_latency_us) != null;
    }

    /// The first call ends every operation.
    fn stopped_at(self: *const Trial) ?Local.Called {
        const call = self.case.calls[0] orelse return null;
        return if (call.what.is_stop()) self.local.calls[0] else null;
    }

    /// Whether the end of a frame can have been lost with a stop or a fault. The
    /// driver has dealt with what RAIL told it before the call.
    fn is_cut_off(self: *const Trial, to: i32) bool {
        if (self.case.injection.loses()) return true;
        const call = self.stopped_at() orelse return false;
        if (self.local.raised(.packet, to - same_time_us, to + event_latency_us)) |told| return told >= call.before;
        return call.before < to + prompt_us;
    }

    /// The stop has ended a frame before the peer could take note of it.
    fn is_inaudible(self: *const Trial, started: *const Local.Started) bool {
        const at = started.at orelse return false;
        const call = self.stopped_at() orelse return false;
        return call.after > at - same_time_us and call.before < at + audible_us;
    }

    /// Whether a launch had too little time left if the driver was busy until then.
    fn is_too_late(self: *const Trial, until: i32) bool {
        const spare = spare_us[@intFromBool(self.case.transmit.?.csma)];
        return until > commitment(self.case).? + spare - prompt_us;
    }

    /// The frame that the peer heard at the time of a start.
    fn heard(self: *const Trial, started: *const Local.Started) ?*const Seen {
        for (self.report.slice()) |*seen| {
            const at = started.at orelse {
                // A fault can take the time stamp.
                if (looks_sent(self.case, seen) == started.request) return seen;
                continue;
            };
            if (seen.kind == .ack and seen.fcs_ok) continue;
            if (@abs(at - @as(i32, seen.at)) <= same_time_us) return seen;
        }
        return null;
    }
};

fn air_us(frame: protocol.Frame) i32 {
    return @intCast(frame.air_us());
}

fn fail(reason: Reason) Verdict {
    return .{ .fail = reason };
}

fn lost(loss: Loss) Verdict {
    return .{ .lost = loss };
}

/// Null report: the peer has none for this trial.
pub fn judge(case: *const Case, local: *const Local, report: ?*const Report, session: *Session) Judgement {
    var out: Judgement = .{ .verdict = .pass };
    out.verdict = if (judge_local(case, local, session, &out)) |reason|
        fail(reason)
    else if (report) |heard|
        judge_report(&.{ .case = case, .local = local, .report = heard, .out = &out }, session)
    else
        lost(.report);
    judge_times(case, local, &out);
    // The next trial goes on behind all of them, whatever came of this one.
    for (local.received()) |*rx| if (rx.counter) |counter| session.note(counter);
    for (local.done) |done| if (done) |end| if (end.counter) |counter| session.note(counter);
    return out;
}

fn judge_times(case: *const Case, local: *const Local, out: *Judgement) void {
    const held = case.expect.long_mask;
    for (std.enums.values(cases.Section)) |section| {
        const long = local.longest_mask_us.get(section) > cases.mask_limits_us.get(section);
        // The hold of a control has to be found where it was put.
        if (long != (section == held and local.injected_at != null)) out.long_mask = true;
    }
    out.long_callback = case.injection.kind == .none and local.longest_callback_us > cases.callback_limit_us;
}

/// A contradiction that the driver shows without the peer.
fn judge_local(case: *const Case, local: *const Local, session: *const Session, out: *Judgement) ?Reason {
    const expected = &case.expect;
    if (local.overflow) return .too_many_events;
    if (local.refused) return .refused;
    // With a write that comes too late, RAIL begins an ACK without its octets, and
    // says so.
    const explained: u32 = if (case.injection.kind == .delay_ack_write and local.injected_at != null) 1 else 0;
    if (local.impossible_events > explained and !case.injection.loses() and expected.provoke == null) return .impossible_event;
    if (expected.fault) {
        if (local.faults == 0 and local.injected_at != null) return .no_fault;
        if (local.faults > 1) return .fault;
        if (local.faults == 1 and local.reason != .radio_timeout) return .wrong_fault;
    } else if (local.faults != 0) return .fault;
    for (case.calls, local.calls) |wanted, called| {
        const what = (wanted orelse continue).what;
        const done = called orelse return if (local.faults == 0) .call_failed else continue;
        // The fault path disables the driver, which leaves nothing to stop.
        const settled = expected.fault and what.is_stop() and done.failure == @as(?anyerror, error.InvalidState);
        if (done.failure != null and !settled) return .call_failed;
        if (what.is_stop()) {
            out.stop_us = done.after - done.before;
            // A stop that has to look for a lost event is in the fault path.
            if (out.stop_us.? > cases.stop_limit_us and !expected.fault) return .slow_stop;
        }
        if (what == .aes and local.aes != true) return .aes_answer;
        if ((what == .scan or what == .glance) and local.level == null and !expected.fault) return .no_result;
        if (what == .cca and local.clear == null and !expected.fault) return .no_result;
    }
    if (local.no_result and !expected.fault) return .no_result;
    if (local.aborts != 0 and !expected.aborts and expected.provoke == null) return .aborted;
    if (local.overruns > @intFromBool(expected.overrun)) return .overrun;
    if (local.raised(.calibrated_in_transmit, std.math.minInt(i32), std.math.maxInt(i32)) != null) return .calibrated_in_transmit;
    if (case.injection.kind == .calibrate) if (local.injected_at) |at|
        if (local.raised(.calibrated, at, std.math.maxInt(i32)) == null) return .not_calibrated;
    if (judge_received(case, local)) |reason| return reason;
    if (judge_terminals(case, local)) |reason| return reason;
    return judge_counters(local, session);
}

fn judge_received(case: *const Case, local: *const Local) ?Reason {
    for (local.received(), 0..) |*rx, index| {
        if (rx.at == null and !case.expect.fault) return .wrong_time;
        if (rx.pending and !rx.ack_sent) return .wrong_pending;
        // Not even the shortest frame ends before the next one begins.
        for (local.received()[0..index]) |*other| if (other.at != null and rx.at != null and @abs(rx.at.? - other.at.?) < address_us) return .delivered_twice;
        if (!rx.fcs_ok) {
            if (rx.ack_sent) return .ack_not_owed;
            if (!case.setup.deliver_bad_fcs and !case.has_call(.deliver_bad_fcs_on)) return .not_filtered;
            const at = rx.at orelse continue;
            // Damage can hit the length as well.
            const over = at + longest_us + event_latency_us;
            if (!local.raw_overflow and local.raised(.packet, at, over) == null and local.raised(.bad_fcs, at, over) == null) return .invented;
            continue;
        }
        const send = for (case.script.slice(), 0..) |*send, number| {
            if (rx.sequence == @as(?u8, if (send.frame.no_sequence) null else Trial.sequence(number))) break send;
        } else return .invented;
        if (!rx.intact) return .wrong_bytes;
        for (local.received()[0..index]) |*other| if (other.fcs_ok and other.sequence == rx.sequence) return .delivered_twice;
        if (!local.raw_overflow) if (rx.at) |at| {
            // RAIL has told the driver of each frame.
            const over = at + air_us(send.frame);
            if (local.raised(.packet, over - same_time_us, over + event_latency_us + case.injection.delay_us()) == null) return .invented;
        };
        if (!rx.ack_sent) continue;
        if (!send.frame.ack_request) return .ack_not_owed;
        if (send.frame.version == 2 and send.frame.level != 0 and rx.counter == null) return .counter_not_reported;
        if (local.raw_overflow) continue;
        const end = (rx.at orelse continue) + air_us(send.frame);
        const over = end + ack_delay_us + ack_air(send.frame);
        if (local.raised(.ack_sent, end + ack_delay_us, over + event_latency_us + case.injection.delay_us()) == null) return .ack_claimed;
    }
    return null;
}

/// One terminal for each request, with the starts that belong to it.
fn judge_terminals(case: *const Case, local: *const Local) ?Reason {
    if (local.extra_done != 0) return .terminals;
    const count = if (case.transmit) |*transmit| transmit.count else 0;
    for (local.starts()) |*started| {
        if (started.request >= count or local.accepted[started.request] == null) return .unexpected_start;
        const at = started.at orelse if (case.expect.fault) continue else return .wrong_time;
        if (!local.raw_overflow and !is_known_to_start(case, local, at)) return .start_claimed;
    }
    const transmit = &(case.transmit orelse return if (local.done[0] != null) .terminals else null);
    const secured = transmit.frame.level != 0;
    const wants_ack = transmit.wants_ack();
    for (case.expect.results[0..count], local.accepted[0..count], local.done[0..count], 0..) |wanted, accepted, maybe, request| {
        const done = maybe orelse return .terminals;
        if (accepted == null) return .terminals;
        var starts: u32 = 0;
        var first: ?i32 = null;
        var last: ?i32 = null;
        for (local.starts()) |*started| if (started.request == request) {
            starts += 1;
            if (started.attempt != starts) return .attempts;
            if (started.at) |at| {
                if (last) |before| if (at <= before) return .wrong_time;
                if (at < accepted.? - uncertainty_us) return .wrong_time;
                first = first orelse at;
            }
            last = started.at;
        };
        if (starts > @as(u32, transmit.retries) + 1) return .attempts;
        switch (done.status) {
            .sent => if (wants_ack or starts != 1) return if (starts == 0) .start_not_reported else .wrong_status,
            .acked => if (!wants_ack or starts == 0) return if (starts == 0) .start_not_reported else .wrong_status,
            .no_ack => {
                if (!wants_ack) return .wrong_status;
                if (starts != @as(u32, transmit.retries) + 1) return .attempts;
            },
            .missed => if (starts != 0 or transmit.lead == null) return .wrong_status,
            .channel_access_failure => if (!transmit.csma or (starts != 0 and transmit.retries == 0)) return .wrong_status,
            .failed, .aborted => {},
        }
        if (!wanted.allows(done.status, case.expect.fault)) return if (wanted == .missed) .not_missed else .wrong_status;
        // A fault takes the time stamp of the terminal.
        if (done.at != last and !(case.expect.fault and done.at == null)) return .wrong_time;
        if (!secured and done.counter != null) return .counter_not_reported;
        if (secured and starts != 0 and done.counter == null) return .counter_not_reported;
        if (done.status != .acked and done.ack != null) return .wrong_ack;
        if (transmit.lead != null and done.status != .failed) if (first) |at| if (judge_lateness(at, transmit)) |reason| return reason;
        if (done.status == .no_ack and transmit.retries == 0 and case.setup.deaf_until == 0)
            if (first) |at| if (done.read_at > at + air_us(transmit.frame) + no_ack_limit_us) return .slow_no_ack;
    }
    return null;
}

/// RAIL says so when the preamble begins. A driver that has missed that can still tell
/// from the end of the frame.
fn is_known_to_start(case: *const Case, local: *const Local, at: i32) bool {
    if (local.raised(.tx_started, at - 250, at + event_latency_us + case.injection.delay_us()) != null) return true;
    const over = at + air_us(case.transmit.?.frame) + no_ack_limit_us;
    inline for (.{ .tx_sent, .tx_aborted, .tx_underflow, .ack_timeout }) |what| if (local.raised(what, at, over) != null) return true;
    return false;
}

fn judge_lateness(at: i32, transmit: *const cases.Transmit) ?Reason {
    const late = at - @as(i32, @intCast(transmit.at));
    if (late < -uncertainty_us) return .sent_early;
    return if (late > lateness_us + uncertainty_us) .sent_late else null;
}

/// No counter comes twice, and none is older than this trial.
fn judge_counters(local: *const Local, session: *const Session) ?Reason {
    var all: [14]u32 = undefined;
    var count: usize = 0;
    for (local.received()) |*rx| if (rx.counter) |counter| {
        all[count] = counter;
        count += 1;
    };
    for (local.done) |done| if (done) |end| if (end.counter) |counter| {
        all[count] = counter;
        count += 1;
    };
    for (all[0..count], 0..) |counter, index| {
        if (session.last_counter) |last| if (counter <= last) return .counter_order;
        if (std.mem.findScalar(u32, all[0..index], counter) != null) return .counter_repeated;
    }
    return null;
}

fn judge_report(trial: *const Trial, session: *Session) Verdict {
    const case = trial.case;
    const local = trial.local;
    if (case.expect.provoke != null) return judge_control(trial);
    // Contradictions first, so that a lost frame cannot hide one.
    if (judge_heard(trial, session)) |reason| return fail(reason);
    if (trial.report.overflow) return lost(.report);
    if (local.raw_overflow) return lost(.log);

    var missing: ?Loss = null;
    for (0..case.script.count) |index| switch (judge_send(trial, index)) {
        .pass => {},
        .lost => |loss| missing = missing orelse loss,
        .fail => |reason| return fail(reason),
    };
    if (case.transmit) |*transmit| for (0..transmit.count) |index| switch (judge_transmit(trial, transmit, index)) {
        .pass => {},
        .lost => |loss| missing = missing orelse loss,
        .fail => |reason| return fail(reason),
    };
    if (case.injection.kind != .none) {
        if (case.injection.is_optional()) trial.out.acted = has_delayed(trial) else if (local.injected_at == null) return lost(missing orelse .not_injected);
    }
    if (missing) |loss| return lost(loss);
    for (trial.report.slice()) |*seen| if (seen.kind == .ack and seen.fcs_ok and matched_send(trial, seen) == null) return lost(.foreign);
    if (!overlaps(trial) or is_slow_setting(trial)) return lost(.no_overlap);
    if (local.aborts > abortable(trial) and !case.injection.loses()) return lost(.foreign);
    if (case.expect.quiet_ack) return judge_power(trial);
    if (case.expect.overrun and local.overruns == 0) return fail(.no_overrun);
    return judge_measurement(trial);
}

/// Everything valid that the peer heard is one of ours, protected, in order and
/// reported.
fn judge_heard(trial: *const Trial, session: *Session) ?Reason {
    const local = trial.local;
    const case = trial.case;
    var acks = session.last_counter;
    var frames = session.last_counter;
    var used: std.bit_set.Integer(9) = .empty;
    for (trial.report.slice()) |*seen| {
        if (seen.fcs_ok and (seen.genuine_elsewhere or seen.plaintext)) return .unprotected;
        if (seen.kind == .ack) {
            // Whether it is right for the frame is judged with the frame.
            if (!seen.fcs_ok or !seen.genuine) continue;
            if (matched_send(trial, seen) == null) return .ack_without_frame;
        } else {
            const request = looks_sent(case, seen) orelse {
                // The peer notes no other network's valid frames.
                if (seen.fcs_ok) return .unexpected_frame;
                continue;
            };
            const start = start_of(trial, seen, request) orelse return .start_not_reported;
            if (used.isSet(start)) return .sent_twice;
            used.set(start);
            if (!seen.fcs_ok) continue;
            const frame = &case.transmit.?.frame_of(request);
            const done = &local.done[request].?;
            if (seen.len != frame.total() or seen.version != frame.version or seen.kind != frame.kind or
                seen.ack_request != frame.ack_request or seen.level != frame.level or seen.secured != (frame.level != 0))
                return .bad_frame_sent;
            if (seen.head != head_of(frame)) return .wrong_head;
            if (frame.level == 0) {
                if (!seen.fitting) return .bad_frame_sent;
                continue;
            }
            // A late rewrite leaves zeros or a part of the counter.
            if (!seen.genuine) {
                if (done.status != .failed or case.injection.kind != .delay_rewrite) return .bad_frame_sent;
                continue;
            }
            if (done.counter != seen.counter) return .counter_not_reported;
            // A retry is the same frame, and the peer can have missed the first.
            const first = for (local.starts()) |started| {
                if (started.request == request) break started.at orelse seen.at;
            } else unreachable;
            if (!is_between_acks(trial, seen.counter, first)) return .counter_order;
            if (frames) |last| if (seen.counter < last or (seen.counter == last and !is_retry(local, start))) return .counter_order;
            frames = seen.counter;
            continue;
        }
        if (acks) |last| if (seen.counter <= last) return .counter_order;
        acks = seen.counter;
    }
    if (acks) |last| session.note(last);
    if (frames) |last| session.note(last);
    return null;
}

/// What the peer notes of a frame that has the addresses of the request.
fn head_of(frame: *const protocol.Frame) u16 {
    var bytes: [protocol.max_frame_len]u8 = undefined;
    const whole = bytes[0..frame.build(&bytes).len];
    const header = drivers.ieee802154.frame.parse(whole) catch unreachable;
    return protocol.head_check(whole, &header);
}

fn is_retry(local: *const Local, start: usize) bool {
    return start != 0 and local.started[start - 1].request == local.started[start].request;
}

/// Counters rise with the time at which a frame or an ACK first went out.
fn is_between_acks(trial: *const Trial, counter: u32, first: i32) bool {
    for (trial.report.slice()) |*ack| {
        if (ack.kind != .ack or !ack.fcs_ok or !ack.genuine) continue;
        if (if (ack.at < first) ack.counter >= counter else ack.counter <= counter) return false;
    }
    return true;
}

/// The request whose frame this seems to be. Noise can end in the same sequence
/// number, but hardly in the rest as well.
fn looks_sent(case: *const Case, seen: *const Seen) ?usize {
    if (seen.kind == .ack) return null;
    const transmit = &(case.transmit orelse return null);
    const index = if (transmit.frame.no_sequence) 0 else seen.sequence -% protocol.dut_sequence;
    if (index >= transmit.count) return null;
    const alike = seen.len == transmit.frame.total() and seen.kind == transmit.frame.kind and seen.version == transmit.frame.version;
    return if (seen.fcs_ok or alike) index else null;
}

fn start_of(trial: *const Trial, seen: *const Seen, request: usize) ?usize {
    for (trial.local.starts(), 0..) |started, index| {
        if (started.request != request) continue;
        // A fault can take the time stamp.
        const at = started.at orelse return index;
        if (@abs(at - @as(i32, seen.at)) <= same_time_us) return index;
    }
    return null;
}

/// The frame of the peer that an ACK answers: by its number, and by its time.
fn matched_send(trial: *const Trial, ack: *const Seen) ?usize {
    for (trial.case.script.slice(), 0..) |*send, index| {
        const span = trial.sent_span(index) orelse continue;
        const delay = @as(i32, ack.at) - span.to;
        if (delay <= 0 or delay >= 1_500) continue;
        if (ack.sequence == if (send.frame.no_sequence) 0 else Trial.sequence(index)) return index;
    }
    return null;
}

fn judge_send(trial: *const Trial, index: usize) Verdict {
    const case = trial.case;
    const local = trial.local;
    const send = &case.script.sends[index];
    const span = trial.sent_span(index) orelse {
        for (local.received()) |*rx| if (rx.fcs_ok and rx.sequence == Trial.sequence(index)) return fail(.invented);
        return lost(.not_sent);
    };
    const at = span.from;
    const loses = case.injection.loses();

    const delivered = trial.delivery(index);
    for (local.received()) |*rx| if (rx.fcs_ok and rx.sequence == Trial.sequence(index) and rx != delivered) return fail(.wrong_time);
    var ack: ?*const Seen = null;
    var cut: ?*const Seen = null;
    for (trial.report.slice()) |*seen| {
        if (seen.kind != .ack) continue;
        if (seen.fcs_ok) {
            if (matched_send(trial, seen) != index) continue;
            if (ack != null) return fail(.ack_twice);
            ack = seen;
        } else if (@abs(@as(i32, seen.at) - span.to - ack_delay_us) <= ack_slack_us) cut = seen;
    }

    if (ack) |seen| {
        const delay = @as(i32, seen.at) - span.to;
        trial.out.ack_delay = delay;
        if (@abs(delay - ack_delay_us) > ack_slack_us) return fail(.ack_time);
        if (!send.frame.ack_request) return fail(.ack_not_owed);
        if (judge_ack(send, seen)) |reason| return fail(reason);
        if (!has_right_csl(case, seen)) return fail(.csl_time);
        if (seen.pending and !send.frame.from.is_child()) return fail(.wrong_pending);
        if (delivered) |rx| {
            // A stop that comes with the last octets ends the ACK for RAIL only.
            const met = if (trial.stopped_at()) |call| @abs(call.before - seen.at - ack_air(send.frame)) < prompt_us else false;
            if (!rx.ack_sent and !loses and !met) return fail(.ack_was_heard);
            if (rx.ack_sent and rx.pending != seen.pending) return fail(.wrong_pending);
            // It is the counter of this ACK, and not of another one.
            if (seen.secured and rx.counter != seen.counter) return fail(.counter_not_reported);
        } else if (!loses or local.aborts == 0)
            // A driver that is never told of the frame's end says that it was aborted,
            // and cannot say more.
            return fail(if (seen.secured) .counter_not_reported else if (loses) .not_delivered else .ack_without_frame);
    }
    if (delivered) |rx| {
        if (send.spoil_fcs and rx.fcs_ok) return fail(.not_marked_bad);
        if (!send.spoil_fcs and !rx.fcs_ok) return lost(.damaged);
    }
    if (cut) |seen| {
        const over = seen.at + ack_air(send.frame);
        // A launch must never cut an ACK short. A stop does, and the driver then
        // does not say that the ACK was sent.
        const by_stop = if (trial.stopped_at()) |call| call.before < over + clock_slack_us else false;
        // RAIL begins an ACK whose octets come too late, and says that it was not sent.
        const unwritten = case.injection.kind == .delay_ack_write and local.injected_at != null and
            if (delivered) |rx| !rx.ack_sent else false;
        if (!by_stop and !unwritten) return if (if (commitment(case)) |time| over > time else false) fail(.ack_cut) else lost(.ack_unheard);
        if (if (delivered) |rx| rx.ack_sent else false) return lost(.ack_unheard);
    }
    if (trial.stopped_at()) |call| {
        // Only a later request can wake it.
        const awake = if (local.accepted[0]) |accepted| accepted > call.after and at > accepted else false;
        if (delivered != null and at > call.after + same_time_us and !awake) return fail(.after_stop);
    }

    const wanted = reception_of(trial, index, span);
    if (delivered != null and case.setup.csl != null and index == 1 and wanted == .acked) {
        const sample = &case.setup.csl.?;
        // The sample time is that of the first octet behind the PHR.
        const difference = (delivered.?.at orelse return fail(.wrong_time)) + 32 - @as(i32, @intCast(sample.sample));
        trial.out.csl_error = difference;
        if (@abs(difference) > csl_slack_us) return fail(.csl_time);
    }
    switch (wanted) {
        .free => if (delivered == null and !case.expect.fault) switch (undelivered(trial, span)) {
            .fail => |reason| {
                // A setting that came with the end of the frame can refuse it.
                const refused = reason == .not_delivered and index == 0 and case.expect.unchanged != null and case.expect.sends[0] == .absent;
                const allowed = refused or (reason == .aborted and case.expect.aborts);
                if (!allowed and !trial.is_cut_off(span.to)) return fail(reason);
            },
            else => {},
        },
        .acked, .acked_pending => {
            const rx = delivered orelse return undelivered(trial, span);
            // The peer has not heard one either, and repeats the frame.
            if (!rx.ack_sent) return if (index == 0 and is_judged_again(trial, span)) .pass else fail(.ack_not_sent);
            if (rx.pending != (wanted == .acked_pending)) return fail(.wrong_pending);
            if (ack == null) return lost(.ack_unheard);
        },
        .taken => {
            const rx = delivered orelse return undelivered(trial, span);
            if (rx.ack_sent or ack != null) return fail(.ack_not_owed);
        },
        .bad => if (delivered == null) return switch (trial.arrival(span)) {
            .packet => fail(.not_delivered),
            .none => lost(.unseen),
            else => lost(.damaged),
        },
        .absent => {
            if (delivered != null) return fail(.not_filtered);
            switch (trial.arrival(span)) {
                // The filter has had nothing to refuse.
                .none => return lost(.unseen),
                .packet, .bad_fcs => if (send.spoil_fcs and local.fcs_errors == 0) return fail(.error_not_reported),
                else => {},
            }
        },
        .ignored => if (delivered != null) return fail(.not_filtered),
        .unheard => if (delivered != null or trial.arrival(span) != .none) return fail(.heard_while_off),
        .closing => {
            const closing = local.closing_at orelse return lost(.not_injected);
            const closed = local.closed_at.?;
            trial.out.good = delivered != null;
            if (delivered) |rx| {
                if (at > closed + same_time_us) return fail(.after_close);
                if (!rx.ack_sent) return fail(.ack_not_sent);
                if (ack == null) return lost(.ack_unheard);
            } else {
                if (trial.is_cut_by_closing()) return fail(.aborted);
                if (at < closing) trial.out.unseen = closing - at;
                if (at + seen_after_us + same_time_us < closing) return undelivered(trial, span);
            }
        },
    }
    // It has to fit before the commitment, or it is withheld.
    if (case.expect.results[0] == .under_traffic and !trial.is_talking(at)) {
        const finished = span.to + ack_delay_us + ack_air(send.frame);
        if (finished + fit_us < commitment(case).?) {
            const rx = delivered orelse return undelivered(trial, span);
            if (!rx.ack_sent) return fail(.ack_not_sent);
        }
        const launched = if (local.done[0]) |done| done.status == .sent else false;
        if (ack != null and launched and finished > commitment(case).? + spare_us[0] + same_time_us) return fail(.ack_not_withheld);
    }
    if (delivered) |rx| if (rx.ack_sent and ack == null and wanted == .free)
        return if (trial.is_talking(at)) .pass else lost(.ack_unheard);
    return .pass;
}

/// An ACK has the form that its frame asks for.
fn judge_ack(send: *const protocol.Send, ack: *const Seen) ?Reason {
    const enhanced = send.frame.version == 2;
    if ((ack.version == 2) != enhanced) return .ack_unlike_frame;
    if (ack.level != if (enhanced) send.frame.level else 0) return .ack_unlike_frame;
    if (ack.secured != (enhanced and send.frame.level != 0) or !ack.fitting) return .ack_unlike_frame;
    return if (ack.secured and !ack.genuine) .ack_unverified else null;
}

/// The ACK names the sample time of the case, and nothing if there is none.
fn has_right_csl(case: *const Case, ack: *const Seen) bool {
    const told = protocol.Csl.unpack(ack.detail);
    const wanted = case.setup.csl orelse return told == null;
    const csl = told orelse return ack.version != 2;
    if (csl.period != wanted.period) return false;
    // Both ends count from the first octet behind a PHR.
    const difference = @as(i32, ack.at) + @as(i32, @intCast(csl.delay_us())) + 32 - @as(i32, @intCast(wanted.sample));
    const period: i32 = @intCast(csl.period_us());
    return @abs(@mod(difference + @divTrunc(period, 2), period) - @divTrunc(period, 2)) <= csl_slack_us;
}

/// The driver did not deliver a frame that the peer has sent. RAIL's events say
/// whether the driver has seen it.
fn undelivered(trial: *const Trial, span: Span) Verdict {
    return switch (trial.arrival(span)) {
        .none => lost(.unseen),
        .filtered, .bad_fcs, .overflow => lost(.damaged),
        // The driver says so if it has cut the frame. If not, RAIL found one that it
        // did not want.
        .aborted => if (trial.local.aborts != 0) fail(.aborted) else lost(.damaged),
        .packet => if (trial.local.fcs_errors != 0) lost(.damaged) else fail(.not_delivered),
    };
}

/// Expectation for a frame, or nothing in particular if a call came with its end.
fn reception_of(trial: *const Trial, index: usize, span: Span) cases.Reception {
    const case = trial.case;
    const wanted = case.expect.sends[index];
    if (index != 0) return wanted;
    const call = trial.local.calls[0] orelse return wanted;
    const unchanged = case.expect.unchanged orelse return wanted;
    // The setting judges the frames whose end is latched after its return. The
    // callback that latches runs up to 95 us after it.
    if (call.before > span.to + prompt_us) return unchanged;
    if (call.after < span.from - 400) return case.expect.changed_before orelse wanted;
    if (call.after < span.to - same_time_us) return wanted;
    return .free;
}

/// The call that changes a setting met the end of the frame only because it took
/// so long.
fn is_slow_setting(trial: *const Trial) bool {
    if (trial.case.expect.unchanged == null) return false;
    const call = trial.local.calls[0] orelse return false;
    return call.after - call.before > setting_us;
}

/// Frames and ACKs of the peer that the driver can have aborted.
fn abortable(trial: *const Trial) usize {
    var count: usize = 0;
    for (trial.report.slice()) |*seen| count += @intFromBool(seen.answer.is_sent());
    for (0..trial.case.script.count) |index| count += @intFromBool(trial.delivery(index) == null);
    return count;
}

/// The answer had been given when a new setting changed it. The driver then takes
/// the ACK back.
fn is_judged_again(trial: *const Trial, span: Span) bool {
    const call = trial.local.calls[0] orelse return false;
    const before = trial.case.expect.unchanged orelse return false;
    // The answer needs the addresses.
    return before != trial.case.expect.sends[0] and span.meets(call.before, call.after - address_us);
}

/// From when on a timed frame owns the radio.
pub fn commitment(case: *const Case) ?i32 {
    const transmit = case.transmit orelse return null;
    if (transmit.lead == null) return null;
    return @intCast(transmit.at - cases.commit_us[@intFromBool(transmit.csma)]);
}

/// From the SFD's end to the end of the ACK for a frame.
pub fn ack_air(frame: protocol.Frame) i32 {
    if (frame.version < 2) return (1 + 5) * protocol.octet_us;
    // Frame control, sequence number, PAN and address, and with security the
    // auxiliary header and the MIC.
    const address: i32 = if (frame.from.address()) |from| switch (from) {
        .short => 4,
        .extended => 10,
    } else 0;
    const mic: i32 = @intCast(drivers.ieee802154.ccm.mic_len(frame.level));
    const security: i32 = if (frame.level == 0) 0 else 6 + mic;
    return (1 + 3 + address + security + protocol.fcs_len) * protocol.octet_us;
}

/// The delay reached past the commitment of this trial, and began before its frame.
fn has_delayed(trial: *const Trial) bool {
    const from = trial.local.injected_at orelse return false;
    const to = trial.local.released_at orelse return false;
    return to > commitment(trial.case).? and from < trial.case.transmit.?.at;
}

/// It has left too little time for the launch.
fn has_delayed_launch(trial: *const Trial) bool {
    return trial.case.injection.is_optional() and has_delayed(trial) and trial.is_too_late(trial.local.released_at.?);
}

fn judge_transmit(trial: *const Trial, transmit: *const cases.Transmit, index: usize) Verdict {
    const case = trial.case;
    const local = trial.local;
    const wanted = trial_result(trial, index);
    const done = &local.done[index].?;

    var starts: u32 = 0;
    var valid: u32 = 0;
    var genuine: u32 = 0;
    var missing: ?Loss = null;
    for (local.starts()) |*started| starts += @intFromBool(started.request == index);
    for (local.starts(), 0..) |*started, place| if (started.request == index) {
        const seen = trial.heard(started);
        const next = if (place + 1 < local.starts().len and local.started[place + 1].request == index) &local.started[place + 1] else null;
        if (seen) |frame| if (frame.fcs_ok) {
            valid += 1;
            if (frame.genuine or transmit.frame.level == 0) genuine += 1;
            if (transmit.lead != null) {
                trial.out.lateness = @as(i32, frame.at) - @as(i32, @intCast(transmit.at));
                if (done.status != .failed) if (judge_lateness(frame.at, transmit)) |reason| return fail(reason);
            }
        };
        // The peer saying nothing is all the evidence that there can be.
        if (seen == null and next == null and done.status == .aborted and trial.is_inaudible(started)) continue;
        if (transmit.wants_ack() and done.status != .failed) switch (judge_answer(trial, transmit, seen, done, next)) {
            .pass => {},
            .lost => |loss| missing = missing orelse loss,
            .fail => |reason| return fail(reason),
        } else if (seen == null) {
            missing = missing orelse .frame_unheard;
        } else if (!seen.?.fcs_ok and (done.status == .sent or (case.expect.fault and trial.stopped_at() == null))) missing = missing orelse .frame_damaged;
    };
    // The peer cannot have heard a frame while it sent one itself.
    const excused = for (local.starts()) |started| {
        const at = started.at orelse continue;
        if (started.request == index and trial.is_deaf(at - 200, at + air_us(transmit.frame))) break true;
    } else false;

    switch (wanted) {
        .good => {
            // Somebody else is on the channel.
            if (done.status == .channel_access_failure) return lost(.channel_busy);
            if (missing) |loss| return lost(loss);
            switch (done.status) {
                .sent, .acked => {},
                // The peer has held every ACK back, or there was nothing to stop.
                else => return fail(.wrong_status),
            }
        },
        .no_ack => {
            if (done.status == .channel_access_failure) return lost(.channel_busy);
            if (missing) |loss| return lost(loss);
        },
        .good_or_failed, .failed => {
            if (done.status == .channel_access_failure) return lost(.channel_busy);
            // Only a frame that came too late is good and failed.
            if (done.status == .failed and genuine != 0 and case.injection.kind != .late_schedule) return fail(.good_frame_refused);
            if (missing) |loss| return lost(loss);
            if (done.status == .no_ack) return fail(.wrong_status);
            trial.out.good = done.status != .failed;
        },
        .missed => {},
        .busy => {
            const span = trial.sent_span(0) orelse return lost(.not_sent);
            const at: i32 = @intCast(transmit.at);
            if (!span.meets(at - 600, at - 300)) return lost(.no_overlap);
            if (done.status != .channel_access_failure) return fail(.wrong_status);
        },
        .under_traffic => {
            trial.out.good = starts != 0;
            const at: i32 = @intCast(transmit.at);
            switch (done.status) {
                .sent => if (missing) |loss| if (!excused) return lost(loss),
                // The CCA ends before the turnaround.
                .channel_access_failure => if (!(trial.sent_span(0) orelse return lost(.not_sent)).meets(commitment(case).?, at - 160)) return lost(.channel_busy),
                .missed => if (!has_late_ack(trial) and !has_delayed_launch(trial)) {
                    // The driver has counted on an ACK that the peer did not hear.
                    for (local.received()) |*rx| if (rx.ack_sent) if (rx.at) |time| {
                        const over = time + air_us(case.script.sends[0].frame) + ack_delay_us + ack_air(case.script.sends[0].frame);
                        if (trial.is_too_late(over)) return lost(.ack_unheard);
                    };
                    return fail(.wrong_status);
                },
                else => return fail(.wrong_status),
            }
        },
        .stopped => {
            if (done.status == .channel_access_failure) return lost(.channel_busy);
            // The request had time enough, and no ACK was in its way.
            if (done.status == .missed) return fail(.wrong_status);
            if (trial.stopped_at()) |call| for (local.starts()) |started|
                if (started.at) |at| if (at > call.after + same_time_us) return fail(.after_stop);
            // The phase that the case is for has not been reached.
            if (case.expect.started and starts == 0) return lost(.not_injected);
            if (missing) |loss| if (!excused) return lost(loss);
        },
    }
    return .pass;
}

/// A stop can only have ended what was accepted before it, and not yet over.
fn trial_result(trial: *const Trial, index: usize) cases.Result {
    const wanted = trial.case.expect.results[index];
    if (wanted != .stopped or trial.case.expect.fault) return wanted;
    const call = trial.stopped_at() orelse return wanted;
    if (trial.local.accepted[index].? > call.after) return .good;
    const over = ended_at(trial, index) orelse return wanted;
    return if (over < call.before) .good else wanted;
}

/// When RAIL told the driver of the last event of a request whose frame went out.
fn ended_at(trial: *const Trial, index: usize) ?i32 {
    const local = trial.local;
    const transmit = &trial.case.transmit.?;
    const starts = local.starts();
    if (starts.len == 0 or starts[starts.len - 1].request != index) return null;
    const started = &starts[starts.len - 1];
    const end = (started.at orelse return null) + air_us(transmit.frame);
    if (!transmit.wants_ack()) return local.raised(.tx_sent, end - same_time_us, end + event_latency_us);
    if (local.raised(.ack_timeout, end + ack_wait_us - 2 * same_time_us, end + no_ack_limit_us)) |at| return at;
    const seen = trial.heard(started) orelse return null;
    if (seen.answer != .normal) return null;
    const over = end + seen.ack_delay + ack_air(transmit.frame);
    return local.raised(.packet, over - same_time_us, over + event_latency_us);
}

fn has_late_ack(trial: *const Trial) bool {
    for (trial.report.slice()) |*seen| {
        if (seen.kind != .ack or !seen.fcs_ok or matched_send(trial, seen) == null) continue;
        if (trial.is_too_late(seen.at + @as(i32, protocol.octet_us) * (1 + @as(i32, seen.len) + protocol.fcs_len))) return true;
    }
    return false;
}

/// One attempt of a frame that asks for an ACK: what the peer sent for it, and
/// what the driver made of that. `next` is the attempt that follows.
fn judge_answer(trial: *const Trial, transmit: *const cases.Transmit, heard: ?*const Seen, done: *const Local.Done, next: ?*const Local.Started) Verdict {
    const acked = next == null and done.status == .acked;
    // The driver says that no ACK came for this attempt.
    const gave_up = next != null or done.status == .no_ack;
    const case = trial.case;
    const local = trial.local;
    // The peer answers what it hears, and nothing else.
    const seen = heard orelse return if (acked) fail(.ack_invented) else lost(.frame_unheard);
    const disturb = case.script.acknowledge.disturb;
    const in_time = seen.ack_delay <= ack_in_time_us and seen.disturbed == disturb;
    const end = seen.at + air_us(transmit.frame);
    // The stop that came after the start.
    const stop: ?Local.Called = if (trial.stopped_at()) |call| (if (call.after > seen.at) call else null) else null;
    const ack: Span = .{ .from = end + seen.ack_delay - uncertainty_us, .to = end + seen.ack_delay + ack_air(transmit.frame) };
    // RAIL itself has to say so, after the whole wait and before the next attempt. An
    // ACK that the driver refuses or that got lost ends the wait as well, and is
    // judged below.
    const waited = end + ack_wait_us - 2 * same_time_us;
    const limit = if (next) |later| later.at orelse end + no_ack_limit_us else end + no_ack_limit_us;
    const timed_out = local.raised(.ack_timeout, waited, limit) != null;
    const refused = seen.answer.is_sent() and (trial.arrival(ack) == .packet or trial.arrival(ack) == .overflow);
    if (gave_up and !timed_out and !refused) return fail(.short_wait);
    if (!seen.fcs_ok) {
        if (acked) return fail(.ack_invented);
        return if (stop == null or stop.?.before >= end) lost(.frame_damaged) else .pass;
    }
    if (acked) return switch (seen.answer) {
        .normal => if (stop != null and ack.to > stop.?.after + same_time_us)
            fail(.ack_invented)
        else if (seen.disturbed != disturb)
            lost(.ack_not_made)
        else if (done.ack != seen.detail) fail(.wrong_ack) else .pass,
        // Some of it can have gone out.
        .failed => lost(.ack_not_made),
        else => fail(.ack_invented),
    };
    switch (seen.answer) {
        .withheld => return .pass,
        // The frame that the case sends asks for one.
        .none => return fail(.bad_frame_sent),
        .wrong => {
            if (!in_time) return lost(.ack_not_made);
            // The driver has had something to refuse.
            return if (trial.arrival(ack) == .none) lost(.ack_unseen) else .pass;
        },
        .normal => {},
        else => return lost(.ack_not_made),
    }
    if (!in_time) return lost(.ack_not_made);
    if (trial.is_cut_off(ack.to)) return .pass;
    switch (trial.arrival(ack)) {
        .packet => return if (local.fcs_errors > @intFromBool(disturb) or local.aborts != 0) lost(.ack_damaged) else fail(.ack_refused),
        .bad_fcs, .overflow => return lost(.ack_damaged),
        .filtered => return lost(.ack_filtered),
        .aborted => return if (local.aborts != 0) fail(.ack_refused) else lost(.ack_filtered),
        .none => {},
    }
    return if (timed_out) lost(.ack_unseen) else fail(.ack_refused);
}

/// The two things that the case brings together have met.
fn overlaps(trial: *const Trial) bool {
    const wanted = trial.case.expect.overlap;
    if (wanted == .none) return true;
    const accepted = trial.local.accepted[0] orelse return false;
    const starts = trial.local.starts();
    switch (wanted) {
        .none => unreachable,
        // An ACK of ours went out between the request and the start of its frame.
        .ack => {
            if (starts.len == 0 and !trial.case.expect.fault) return false;
            // A fault can take the time stamp, and the peer has another.
            const last = if (starts.len == 0) std.math.maxInt(i32) else starts[starts.len - 1].at orelse
                (trial.heard(&starts[starts.len - 1]) orelse return false).at;
            for (trial.report.slice()) |*seen| {
                if (seen.kind == .ack and seen.fcs_ok and matched_send(trial, seen) != null and seen.at > accepted and seen.at < last) return true;
            }
            return false;
        },
        // The call came during the backoff.
        .call => {
            const call = trial.local.calls[0] orelse return false;
            if (starts.len == 0) return false;
            const first = starts[0].at orelse return false;
            return accepted <= call.before and first > call.after + still_waiting_us;
        },
    }
}

fn judge_power(trial: *const Trial) Verdict {
    var frame: ?i32 = null;
    var ack: ?i32 = null;
    const starts = trial.local.starts();
    const start = starts[starts.len - 1].at orelse return lost(.frame_unheard);
    for (trial.report.slice()) |*seen| {
        if (!seen.fcs_ok) continue;
        if (seen.kind != .ack) frame = seen.rssi else if (seen.at < start and matched_send(trial, seen) != null) ack = seen.rssi;
    }
    const step = (frame orelse return lost(.frame_unheard)) - (ack orelse return lost(.ack_unheard));
    trial.out.power_step = step;
    return if (step < power_step_db) fail(.ack_too_loud) else .pass;
}

/// Scans and CCA. What is loud has to be there during the measurement.
fn judge_measurement(trial: *const Trial) Verdict {
    const expected = &trial.case.expect;
    const local = trial.local;
    if (expected.level) |wanted| {
        const level = local.level.?;
        trial.out.level = level;
        if (wanted == .quiet) return if (level > cases.busy_dbm) lost(.channel_busy) else .pass;
        if (!is_measured(trial)) return lost(.no_overlap);
        if (level <= cases.busy_dbm) return fail(.level);
    }
    if (expected.clear) |wanted| {
        const clear = local.clear.?;
        // Another network can be on the channel. A driver that always finds one
        // runs out of attempts.
        if (wanted) return if (clear) .pass else lost(.channel_busy);
        if (!is_measured(trial)) return lost(.no_overlap);
        if (clear) return fail(.clear);
    }
    return .pass;
}

fn is_measured(trial: *const Trial) bool {
    const call = trial.local.calls[0].?;
    const span = trial.sent_span(0) orelse return false;
    // A scan of 2 ms can begin before the frame. The others take 400 us at most.
    if (trial.case.calls[0].?.what == .scan) return span.meets(call.after, call.before + cases.scan_us);
    return span.from < call.before and span.to > call.after + 400;
}

/// The driver has been made to break a rule. Only that rule counts, and only with
/// the frame that shows it.
fn judge_control(trial: *const Trial) Verdict {
    const local = trial.local;
    const closed = local.closed_at orelse return lost(.not_injected);
    const closing = local.closing_at.?;
    if (local.injected_at == null) return lost(.not_injected);
    const span = trial.sent_span(0) orelse return lost(.not_sent);
    if (span.from + seen_after_us + same_time_us > closing or span.to <= closed) return lost(.no_overlap);
    // The other channel has to work, or anything could have ended the frame.
    switch (judge_send(trial, 1)) {
        .pass => {},
        .lost => |loss| return lost(loss),
        // Only the first frame may be aborted.
        .fail => |reason| return fail(if (reason == trial.case.expect.provoke.?) .not_delivered else reason),
    }
    if (trial.delivery(0) != null) return .pass;
    return if (trial.is_cut_by_closing()) fail(.aborted) else lost(.unseen);
}

pub const Range = struct {
    min: i32 = std.math.maxInt(i32),
    max: i32 = std.math.minInt(i32),

    pub fn add(self: *Range, value: ?i32) void {
        const number = value orelse return;
        self.min = @min(self.min, number);
        self.max = @max(self.max, number);
    }

    pub fn is_empty(self: Range) bool {
        return self.min > self.max;
    }
};

/// The most attempts at one trial.
pub const max_attempts = 8;

/// The books of a part.
pub const Tally = struct {
    trials: u32 = 0,
    failures: u32 = 0,
    /// Attempts with a masked section or a callback that was too long, whatever their
    /// verdict.
    long_masks: u32 = 0,
    long_callbacks: u32 = 0,
    /// Trials repeated because an attempt had no result, and trials that never
    /// came to one.
    repeats: u32 = 0,
    given_up: u32 = 0,
    /// Attempts without a result, by their cause.
    lost: [causes.len]u32 = @splat(0),
    /// Of the trial at hand.
    attempts: u32 = 0,
    /// Trials of a control, and those that broke their rule.
    controls: u32 = 0,
    provoked: u32 = 0,
    /// Trials with an injection that finds its place only in some, and those
    /// where it did: cancel, abort.
    optional: [2]u32 = .{ 0, 0 },
    acted: [2]u32 = .{ 0, 0 },
    /// Sweep coordinates of the frames that were good and of those that were not.
    good: Range = .{},
    other: Range = .{},
    lateness: Range = .{},
    ack_delay: Range = .{},
    unseen: Range = .{},
    stop_us: Range = .{},
    csl_error: Range = .{},
    power_step: Range = .{},
    level: Range = .{},

    pub const causes = @typeInfo(Loss).@"enum".field_names;
    pub const Next = enum { repeat, done };

    /// Takes the judgement of one more attempt.
    pub fn add(self: *Tally, case: *const Case, judgement: *const Judgement) Next {
        self.long_masks += @intFromBool(judgement.long_mask);
        self.long_callbacks += @intFromBool(judgement.long_callback);
        if (judgement.verdict == .lost) {
            const loss = judgement.verdict.lost;
            self.lost[@backingInt(loss)] += 1;
            self.attempts += 1;
            if (self.attempts < max_attempts) {
                self.repeats += 1;
                return .repeat;
            }
        }
        self.attempts = 0;
        self.trials += 1;
        if (case.expect.provoke) |reason| {
            self.controls += 1;
            switch (judgement.verdict) {
                .pass => {},
                .lost => self.given_up += 1,
                .fail => |found| if (found == reason) {
                    self.provoked += 1;
                } else {
                    self.failures += 1;
                },
            }
            return .done;
        }
        switch (judgement.verdict) {
            .pass => {},
            .lost => self.given_up += 1,
            .fail => self.failures += 1,
        }
        if (judgement.acted) |acted| {
            const kind = @intFromBool(case.injection.kind == .delay_abort);
            self.optional[kind] += 1;
            self.acted[kind] += @intFromBool(acted);
        }
        if (judgement.good) |good| (if (good) &self.good else &self.other).add(case.value);
        inline for (.{ "lateness", "ack_delay", "unseen", "stop_us", "csl_error", "power_step", "level" }) |name|
            @field(self, name).add(@field(judgement, name));
        return .done;
    }

    /// `busy`: the frames of most trials can collide by design.
    pub fn passed(self: *const Tally, wanted: u32, busy: bool) bool {
        if (self.trials != wanted or self.failures != 0 or self.given_up != 0) return false;
        if (self.long_masks != 0 or self.long_callbacks != 0) return false;
        // A control reaches its case for certain.
        if (self.provoked * 4 < self.controls * 3) return false;
        for (self.optional, self.acted) |trials, acted| if (acted * 20 < trials) return false;
        return self.exceeded(busy) == null;
    }

    /// The first cause that has taken more attempts than the air explains. Too many
    /// could hide a driver that loses frames.
    pub fn exceeded(self: *const Tally, busy: bool) ?Loss {
        for (self.lost, 0..) |times, index| {
            const loss: Loss = @fromBackingInt(@intCast(index));
            if (times > self.limit(loss, busy)) return loss;
        }
        return null;
    }

    pub fn limit(self: *const Tally, loss: Loss, busy: bool) u32 {
        return switch (loss) {
            // The driver is the only witness that the peer's ACK did not come.
            .ack_unseen, .ack_damaged => 5 + self.trials / 50,
            .ack_filtered => 2,
            .frame_unheard, .frame_damaged, .ack_unheard, .unseen, .damaged => 5 + self.trials / @as(u32, if (busy) 4 else 10),
            else => 5 + self.trials / 10,
        };
    }
};
