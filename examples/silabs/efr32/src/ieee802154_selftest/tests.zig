//! Host tests of the IEEE 802.15.4 self-test, with the driver on a simulated radio.
const std = @import("std");
const cases = @import("cases.zig");
const judge = @import("judge.zig");
const protocol = @import("protocol.zig");
const simulation = @import("simulation.zig");

const expect = std.testing.expect;

const Right = simulation.Bench(simulation.unchanged);

test {
    _ = @import("plan.zig");
}

/// One wrong observation at place `at` of an outcome, or false if there is none.
const Mutation = enum {
    seen_missing,
    seen_twice,
    seen_other_frame,
    seen_late,
    seen_early,
    seen_bad_fcs,
    seen_not_genuine,
    seen_unsecured,
    seen_other_level,
    seen_plaintext,
    seen_other_payload,
    seen_pending,
    seen_other_kind,
    seen_other_sequence,
    seen_other_counter,
    seen_ack_request,
    seen_no_answer,
    seen_withheld,
    seen_answer_failed,
    seen_wrong_answer,
    seen_other_address,
    seen_other_csl,
    seen_no_csl,
    sent_missing,
    rx_missing,
    rx_twice,
    rx_other_sequence,
    rx_late,
    rx_bad_fcs,
    rx_not_intact,
    rx_ack_flag,
    rx_pending_flag,
    rx_other_counter,
    rx_no_counter,
    rx_invented,
    rx_heard,
    start_missing,
    start_twice,
    start_late,
    start_other_attempt,
    done_missing,
    done_sent,
    done_acked,
    done_no_ack,
    done_failed,
    done_aborted,
    done_missed,
    done_busy,
    done_late,
    done_other_counter,
    done_no_counter,
    done_other_ack,
    done_without_ack,
    terminal_twice,
    terminal_invented,
    fault,
    abort,
    overrun,
    impossible,
    refused,
    overflow,
    no_raw,
    call_failed,
    call_slow,
    not_injected,
    no_fault,
    other_fault,
    no_overrun,
    no_fcs_error,
    other_start,
    counter_repeated,
    late_terminal,
    wrong_aes,
    not_calibrated,
    calibrated_in_transmit,
    not_released,
    no_measurement,
    other_level,
    other_clear,
    other_mask,
    other_start_mask,
    long_callback,
    raw_overflow,
    peer_overflow,
    ack_loud,
    /// What both boards agree on.
    all_early,
    all_late,
    csl_late,
    ack_cut,
    ack_to_launch,
    /// No contradiction, but no evidence either.
    frame_damaged,
    ack_damaged,
    ack_filtered,

    fn apply(self: Mutation, case: *const cases.Case, outcome: *simulation.Outcome, at: usize) bool {
        const local = &outcome.local;
        const report = &outcome.report;
        const name = @tagName(self);
        if (std.mem.startsWith(u8, name, "seen_")) {
            if (at >= report.count) return false;
            const seen = &report.seen[at];
            // Nothing else holds for what is left of a damaged frame.
            if (!seen.fcs_ok) return false;
            switch (self) {
                .seen_missing => {
                    for (at..report.count - 1) |index| report.seen[index] = report.seen[index + 1];
                    report.count -= 1;
                },
                .seen_twice => report.note(seen.*),
                .seen_other_frame => seen.at += 700,
                .seen_late => seen.at += 40,
                .seen_early => seen.at -= 40,
                .seen_bad_fcs => seen.fcs_ok = !seen.fcs_ok,
                .seen_not_genuine => if (seen.secured) {
                    seen.genuine = !seen.genuine;
                } else return false,
                .seen_unsecured => seen.secured = !seen.secured,
                .seen_other_level => seen.level ^= 1,
                .seen_plaintext => seen.plaintext = true,
                .seen_other_payload => if (seen.secured) return false else {
                    seen.fitting = !seen.fitting;
                },
                .seen_pending => if (seen.kind == .ack) {
                    seen.pending = !seen.pending;
                } else return false,
                .seen_other_kind => seen.kind = if (seen.kind == .data) .command else .data,
                .seen_other_sequence => seen.sequence +%= 0x40,
                .seen_other_counter => if (seen.secured) {
                    seen.counter +%= 100;
                } else return false,
                .seen_ack_request => if (seen.kind == .ack) return false else {
                    seen.ack_request = !seen.ack_request;
                },
                .seen_no_answer => if (seen.answer == .none) return false else {
                    seen.answer = .none;
                },
                .seen_withheld => if (seen.answer == .none or seen.answer == .withheld) return false else {
                    seen.answer = .withheld;
                },
                .seen_answer_failed => if (seen.answer == .none) return false else {
                    seen.answer = .failed;
                },
                .seen_wrong_answer => if (seen.answer == .none or seen.answer == .wrong) return false else {
                    seen.answer = .wrong;
                },
                .seen_other_address => if (seen.kind == .ack) return false else {
                    seen.head ^= 1;
                },
                .seen_other_csl => {
                    if (seen.kind != .ack) return false;
                    var csl = protocol.Csl.unpack(seen.detail) orelse return false;
                    csl.period -= 5;
                    seen.detail = csl.pack();
                },
                .seen_no_csl => {
                    if (seen.kind != .ack or protocol.Csl.unpack(seen.detail) == null) return false;
                    seen.detail = 0;
                },
                else => unreachable,
            }
            return true;
        }
        if (std.mem.startsWith(u8, name, "rx_") and self != .rx_invented and self != .rx_heard) {
            if (at >= local.rx_count) return false;
            const rx = &local.rx[at];
            switch (self) {
                .rx_missing => {
                    for (at..local.rx_count - 1) |index| local.rx[index] = local.rx[index + 1];
                    local.rx_count -= 1;
                },
                .rx_twice => local.receive(rx.*),
                .rx_other_sequence => rx.sequence = (rx.sequence orelse 0) +% 0x40,
                .rx_late => rx.at = (rx.at orelse return false) + 40,
                .rx_bad_fcs => rx.fcs_ok = !rx.fcs_ok,
                .rx_not_intact => if (rx.fcs_ok) {
                    rx.intact = false;
                } else return false,
                .rx_ack_flag => rx.ack_sent = !rx.ack_sent,
                .rx_pending_flag => rx.pending = !rx.pending,
                .rx_other_counter => rx.counter = (rx.counter orelse return false) + 100,
                .rx_no_counter => if (rx.counter == null) return false else {
                    rx.counter = null;
                },
                else => unreachable,
            }
            return true;
        }
        if (std.mem.startsWith(u8, name, "start_")) {
            if (at >= local.started_count) return false;
            const started = &local.started[at];
            switch (self) {
                .start_missing => {
                    for (at..local.started_count - 1) |index| local.started[index] = local.started[index + 1];
                    local.started_count -= 1;
                },
                .start_twice => local.start(started.*),
                .start_late => started.at = (started.at orelse return false) + 40,
                .start_other_attempt => started.attempt += 1,
                else => unreachable,
            }
            return true;
        }
        if (std.mem.startsWith(u8, name, "done_")) {
            if (at >= 2) return false;
            const done = &(local.done[at] orelse return false);
            switch (self) {
                .done_missing => local.done[at] = null,
                .done_late => done.at = (done.at orelse return false) + 40,
                .done_other_counter => done.counter = (done.counter orelse return false) + 100,
                .done_no_counter => if (done.counter == null) return false else {
                    done.counter = null;
                },
                .done_other_ack => done.ack = (done.ack orelse return false) ^ 1,
                .done_without_ack => if (done.ack == null) return false else {
                    done.ack = null;
                },
                else => {
                    const status: @TypeOf(done.status) = switch (self) {
                        .done_sent => .sent,
                        .done_acked => .acked,
                        .done_no_ack => .no_ack,
                        .done_failed => .failed,
                        .done_aborted => .aborted,
                        .done_missed => .missed,
                        else => .channel_access_failure,
                    };
                    if (done.status == status) return false;
                    done.status = status;
                    if (status != .acked) done.ack = null;
                },
            }
            return true;
        }
        if (self == .sent_missing) {
            if (at >= report.sent.len or !report.sent[at].sent) return false;
            report.sent[at].sent = false;
            return true;
        }
        if (self == .rx_invented or self == .rx_heard) {
            if (at >= report.sent.len or !report.sent[at].sent) return false;
            for (local.received()) |rx| if (rx.at) |time| if (@abs(time - report.sent[at].at) < 20) return false;
            local.receive(.{ .sequence = protocol.peer_sequence + @as(u8, @intCast(at)), .at = report.sent[at].at });
            // What RAIL has told the driver of nobody can call invented.
            if (self == .rx_heard) local.note(.{ .at = report.sent[at].at + @as(i32, @intCast(case.script.sends[at].frame.air_us())) + 30, .what = .packet });
            return true;
        }
        if (at != 0) return false;
        switch (self) {
            .terminal_twice => local.extra_done = 1,
            .terminal_invented => {
                if (local.done[0] != null) return false;
                local.done[0] = .{ .status = .sent, .at = 9_000, .read_at = 9_100 };
            },
            .fault => local.faults += 1,
            .abort => local.aborts += 1,
            .overrun => local.overruns += 1,
            .impossible => local.impossible_events += 1,
            .refused => local.refused = true,
            .overflow => local.overflow = true,
            .no_raw => local.raw_count = 0,
            .call_failed => (local.calls[0] orelse return false).failure = error.Timeout,
            .call_slow => (local.calls[0] orelse return false).after += 1_000,
            .not_injected => {
                if (local.injected_at == null) return false;
                local.injected_at = null;
            },
            .no_fault => if (local.faults == 0) return false else {
                local.faults = 0;
            },
            .other_fault => local.reason = if (local.reason == null) return false else .radio_reset,
            .no_overrun => if (local.overruns == 0) return false else {
                local.overruns = 0;
            },
            .no_fcs_error => if (local.fcs_errors == 0) return false else {
                local.fcs_errors = 0;
            },
            .other_start => if (local.started_count == 0) return false else {
                local.started[0].request = 2;
            },
            .counter_repeated => {
                const counter = (local.done[0] orelse return false).counter orelse return false;
                if (local.rx_count == 0 or local.rx[0].counter == null) return false;
                local.rx[0].counter = counter;
            },
            .late_terminal => if (local.done[0]) |*done| {
                if (done.status != .no_ack) return false;
                done.read_at += 60_000;
            } else return false,
            .wrong_aes => local.aes = if (local.aes == null) return false else false,
            .not_calibrated => {
                if (case.injection.kind != .calibrate) return false;
                for (local.raw[0..local.raw_count]) |*raw| if (raw.what == .calibrated) {
                    raw.what = .bad_fcs;
                };
            },
            .calibrated_in_transmit => local.note(.{ .at = 9_000, .what = .calibrated_in_transmit }),
            .not_released => {
                if (!case.injection.is_optional() or local.done[0].?.status != .missed) return false;
                local.released_at = null;
            },
            .no_measurement => {
                if (local.level == null and local.clear == null) return false;
                local.level = null;
                local.clear = null;
                local.no_result = true;
            },
            .other_level => if (case.expect.level == null) return false else {
                local.level = if ((local.level orelse return false) > cases.busy_dbm) -95 else -40;
            },
            .other_clear => local.clear = !(local.clear orelse return false),
            .other_mask, .other_start_mask => {
                const section: cases.Section = if (self == .other_mask) .beside else .start;
                const limit = cases.mask_limits_us.get(section);
                const longest = local.longest_mask_us.getPtr(section);
                longest.* = if (longest.* > limit) 1 else limit + 1;
            },
            .long_callback => if (case.injection.kind != .none) return false else {
                local.longest_callback_us = cases.callback_limit_us + 1;
            },
            .raw_overflow => local.raw_overflow = true,
            .peer_overflow => report.overflow = true,
            .ack_loud => if (!case.expect.quiet_ack) return false else for (report.seen[0..report.count]) |*seen| {
                seen.rssi = -40;
            },
            .all_early, .all_late => {
                const by: i32 = if (self == .all_early) -20 else 25;
                if (case.transmit == null or case.transmit.?.lead == null) return false;
                if (local.started_count == 0 or local.done[0] == null or local.done[0].?.status == .failed) return false;
                const began = local.started[0].at orelse return false;
                local.started[0].at = began + by;
                if (local.started_count == 1) if (local.done[0].?.at) |*time| {
                    time.* += by;
                };
                for (report.seen[0..report.count]) |*seen| if (@abs(@as(i32, seen.at) - began) < 10) {
                    seen.at = @intCast(@as(i32, seen.at) + by);
                };
            },
            .csl_late => {
                if (case.setup.csl == null or local.rx_count != 2 or !report.sent[1].sent) return false;
                local.rx[1].at.? += 200;
                report.sent[1].at += 200;
                for (report.seen[0..report.count]) |*seen| if (seen.at > report.sent[1].at) {
                    seen.at += 200;
                };
                for (local.raw[0..local.raw_count]) |*raw| if (raw.at > local.rx[1].at.? - 200) {
                    raw.at += 200;
                };
            },
            .ack_cut => {
                const seen = for (report.seen[0..report.count]) |*seen| {
                    if (seen.kind == .ack and seen.fcs_ok) break seen;
                } else return false;
                seen.fcs_ok = false;
            },
            // An ACK that ends right before a launch, which it leaves no time for.
            .ack_to_launch => {
                if (case.expect.results[0] != .under_traffic or local.done[0].?.status != .sent) return false;
                const seen = for (report.seen[0..report.count]) |*seen| {
                    if (seen.kind == .ack) break seen;
                } else return false;
                const by = judge.commitment(case).? + 375 - judge.ack_air(case.script.sends[0].frame) - @as(i32, seen.at);
                if (by < 0 or by > 1_000) return false;
                seen.at = @intCast(seen.at + by);
                report.sent[0].at = @intCast(report.sent[0].at + by);
                local.rx[0].at.? += by;
                for (local.raw[0..local.raw_count]) |*raw| if (raw.what != .tx_started) {
                    raw.at += by;
                };
            },
            .frame_damaged, .ack_damaged, .ack_filtered => {
                for (local.raw[0..local.raw_count]) |*raw| if (raw.what == .packet) {
                    raw.what = if (self == .ack_filtered) .filtered else .bad_fcs;
                };
                if (self == .frame_damaged) {
                    if (local.rx_count == 0) return false;
                    local.rx_count = 0;
                } else {
                    const done = &(local.done[0] orelse return false);
                    if (done.status != .acked) return false;
                    done.status = .no_ack;
                    done.ack = null;
                    // RAIL goes on waiting.
                    local.note(.{ .at = (done.at orelse return false) + @as(i32, @intCast(case.transmit.?.frame.air_us())) + 700, .what = .ack_timeout });
                }
            },
            else => unreachable,
        }
        return true;
    }
};

/// Every trial is run until it has a result, as on the board.
fn run_part(comptime Tried: type, part: cases.Part, stride: u32, tally: *judge.Tally, first: ?*?judge.Verdict) !u32 {
    var seed: u64 = 0;
    var wanted: u32 = 0;
    var index: u32 = 0;
    while (index < cases.count(part)) : (index += stride) {
        const case = cases.case(part, index);
        wanted += 1;
        while (true) {
            seed += 1;
            var outcome: simulation.Outcome = .{};
            try Tried.run(&case, seed, &outcome);
            const judgement = outcome.judged(&case);
            const next = tally.add(&case, &judgement);
            if (first) |found| if (found.* == null and next == .done and is_wrong(&case, judgement.verdict)) {
                found.* = judgement.verdict;
            };
            if (next == .done) break;
        }
        // Nothing that follows can give the part a pass.
        if (first == null and tally.failures != 0) break;
    }
    return wanted;
}

fn is_wrong(case: *const cases.Case, verdict: judge.Verdict) bool {
    return switch (verdict) {
        .pass => case.expect.provoke != null,
        .lost => true,
        .fail => |reason| reason != case.expect.provoke,
    };
}

/// Prime to the bases of the digits that make a case of an index.
fn stride_of(part: cases.Part) u32 {
    return if (cases.count(part) > 700) 7 else 1;
}

fn is_busy(part: cases.Part) bool {
    return cases.case(part, 0).is_busy();
}

test "a correct driver passes every part" {
    for (std.enums.values(cases.Part)) |part| {
        var tally: judge.Tally = .{};
        var first: ?judge.Verdict = null;
        const wanted = try run_part(Right, part, stride_of(part), &tally, &first);
        errdefer std.debug.print("{t}: {?}, exceeded {?t}, {any}\n", .{ part, first, tally.exceeded(is_busy(part)), tally });
        try expect(tally.passed(wanted, is_busy(part)));
        try expect(Right.violation() == null);
    }
}

/// Two crystals 40 ppm off in opposite directions, and what the peer adds.
const extremes = [_]simulation.Boards{
    .{ .skew_ppm = 80, .stamp_error_us = 4, .ramp_us = 2 },
    .{ .skew_ppm = 80, .stamp_error_us = -4, .ramp_us = -2, .late_us = 100 },
    .{ .skew_ppm = -80, .stamp_error_us = 4, .ramp_us = 2, .late_us = 100 },
    .{ .skew_ppm = -80, .stamp_error_us = -4, .ramp_us = -2 },
};

test "every point of every part passes at the limits of both clocks" {
    defer simulation.boards = .{};
    for (extremes, 0..) |boards, which| {
        simulation.boards = boards;
        for (std.enums.values(cases.Part)) |part| {
            var tally: judge.Tally = .{};
            var first: ?judge.Verdict = null;
            const wanted = try run_part(Right, part, 1, &tally, &first);
            errdefer std.debug.print("{t} at {d}: {?}, exceeded {?t}, {any}\n", .{ part, which, first, tally.exceeded(is_busy(part)), tally });
            try expect(tally.passed(wanted, is_busy(part)));
            try expect(Right.violation() == null);
        }
    }
}

test "trials in a row without a reset" {
    defer simulation.boards = .{};
    var session: judge.Session = .{};
    var tallies: [@typeInfo(cases.Part).@"enum".field_names.len]judge.Tally = @splat(.{});
    var order: std.Random.DefaultPrng = .init(1);
    try Right.start(1);
    for (0..1_500) |number| {
        const part = order.random().enumValue(cases.Part);
        const index = order.random().uintLessThan(u32, cases.count(part));
        const case = cases.case(part, index);
        errdefer std.debug.print("trial {d}, {t} {d}\n", .{ number, part, index });
        while (true) {
            var outcome: simulation.Outcome = .{};
            Right.trial(&case, &outcome) catch |failure| {
                std.debug.print("{t}\n", .{failure});
                return failure;
            };
            const judgement = judge.judge(&case, &outcome.local, &outcome.report, &session);
            errdefer std.debug.print("{any}\n", .{judgement});
            const next = tallies[@backingInt(part)].add(&case, &judgement);
            if (next == .done) {
                try expect(!is_wrong(&case, judgement.verdict));
                break;
            }
        }
        try expect(Right.violation() == null);
    }
}

/// Whether the case, in the phase that this trial has reached, leaves the observation
/// open. `right` is what a correct driver gave, and `at` the place that was changed.
fn says_nothing(case: *const cases.Case, right: *const simulation.Outcome, mutation: Mutation, at: usize) bool {
    const local = &right.local;
    const report = &right.report;
    const done = if (local.done[0]) |*end| end else null;
    const status = if (done) |end| end.status else null;
    // The driver has not been told how anything ended, and says what it knows.
    const loses = case.injection.loses() and local.injected_at != null;
    const undecided = case.expect.sends[0] == .free;
    return switch (mutation) {
        // A frame without a number.
        .seen_other_sequence => case.transmit.?.frame.no_sequence,
        // The driver has said that the frame failed, or was stopped, so there is
        // nothing to answer.
        .seen_bad_fcs => status == .failed,
        .seen_no_answer, .seen_answer_failed, .seen_wrong_answer => status == .failed or (loses and status == .aborted),
        // Nor to miss, if RAIL has refused what came.
        .seen_withheld => status == .failed or (loses and status == .aborted) or report.seen[at].answer == .wrong,
        // What the frame has where a counter should be, or an ACK to a frame that the
        // driver could only call aborted.
        .seen_other_counter => !report.seen[at].genuine or (loses and report.seen[at].kind == .ack and local.rx_count == 0),
        // The fault has taken the time that the peer's is compared with.
        .seen_other_frame, .seen_late, .seen_early => loses and local.started[0].at == null,
        // Nobody heard the frame. The next trial finds a wrong number by its order.
        .done_other_counter => !is_heard(report, protocol.dut_sequence, .frame),
        // The same for an ACK that the stop has cut.
        .rx_other_counter, .rx_no_counter => local.calls[0] != null and case.calls[0].?.what.is_stop() and !is_heard(report, local.rx[at].sequence.?, .ack),
        // RAIL has told the driver of it, whatever became of the event.
        .rx_invented => is_told(case, right, at),
        // Whether the frame came before the end of reception is open to the
        // microsecond, or the case asks nothing of it.
        .rx_heard => case.expect.sends[at] == .free or (at == 0 and case.expect.unchanged != null and meets_call(case, right)) or
            (case.expect.sends[at] == .closing and @abs(local.closed_at.? - @as(i32, report.sent[at].at)) < 40),
        // The event that says so is lost to the driver, which may not claim the ACK.
        .rx_ack_flag => loses and !local.rx[at].ack_sent,
        // A setting that came with the end of the frame, or a fault that took the
        // end away: the driver can give the frame or say that it was aborted.
        .rx_missing => loses or at == 0 and case.expect.unchanged != null and meets_call(case, right),
        // The frame came only to be in the way.
        .frame_damaged => undecided,
        // Damage can hit the number as well.
        .rx_other_sequence => !local.rx[at].fcs_ok,
        // The commitment has met both, so either can be what ended the launch.
        .done_missed, .done_busy => case.expect.results[0] == .under_traffic and local.started_count == 0,
        .done_no_ack, .done_aborted, .done_failed, .done_acked => loses,
        // A frame that the launch or a setting can have ended.
        .abort => case.expect.aborts and (loses or undecided),
        // The event says that the ACK came too late.
        .impossible => loses or (case.injection.kind == .delay_ack_write and local.injected_at != null),
        // The driver has said nothing that these events could show.
        .no_raw => loses or (local.rx_count == 0 and local.started_count == 0),
        // Its terminal waits in the driver.
        .late_terminal => case.setup.deaf_until != 0,
        // The octets of noise in front of the ACK are no frame.
        .no_fcs_error => case.script.acknowledge.disturb or meets_call(case, right),
        // Only a stop and a setting have a limit.
        .call_slow => !case.calls[0].?.what.is_stop() and case.expect.unchanged == null or loses,
        else => false,
    };
}

/// A genuine ACK, or a genuine frame.
fn is_heard(report: *const protocol.Report, sequence: u8, what: enum { frame, ack }) bool {
    for (report.slice()) |*seen| if (seen.genuine and (seen.kind == .ack) == (what == .ack) and seen.sequence == sequence) return true;
    return false;
}

fn is_told(case: *const cases.Case, right: *const simulation.Outcome, index: usize) bool {
    const end = right.report.sent[index].at + @as(i32, @intCast(case.script.sends[index].frame.air_us()));
    for (right.local.raw[0..right.local.raw_count]) |raw| if (raw.what == .packet and @abs(raw.at - end) < 100) return true;
    return false;
}

/// The call came with the end of the first frame.
fn meets_call(case: *const cases.Case, right: *const simulation.Outcome) bool {
    const call = right.local.calls[0] orelse return false;
    const end = right.report.sent[0].at + @as(i32, @intCast(case.script.sends[0].frame.air_us()));
    return call.after > end - 100 and call.before < end + 200;
}

test "one wrong observation takes the pass away" {
    var found: std.EnumSet(judge.Reason) = .empty;
    var missed: std.EnumSet(judge.Loss) = .empty;
    var wrong_ones: u32 = 0;
    var long_masks: u32 = 0;
    var long_callbacks: u32 = 0;
    for (std.enums.values(cases.Part)) |part| {
        var index: u32 = 0;
        while (index < cases.count(part)) : (index += if (stride_of(part) == 1) 1 else 29) {
            const case = cases.case(part, index);
            var outcome: simulation.Outcome = .{};
            try Right.run(&case, index, &outcome);
            if (is_wrong(&case, outcome.judged(&case).verdict)) continue;
            for (std.enums.values(Mutation)) |mutation| for (0..12) |at| {
                var wrong = outcome;
                if (!mutation.apply(&case, &wrong, at)) continue;
                const judgement = wrong.judged(&case);
                long_masks += @intFromBool(judgement.long_mask);
                long_callbacks += @intFromBool(judgement.long_callback);
                switch (judgement.verdict) {
                    .fail => |reason| found.insert(reason),
                    .lost => |loss| missed.insert(loss),
                    // A control that provokes nothing counts against its part.
                    .pass => if (case.expect.provoke == null and !judgement.long_mask and !judgement.long_callback and !says_nothing(&case, &outcome, mutation, at)) {
                        wrong_ones += 1;
                        if (wrong_ones < 60) std.debug.print("{t} {d}: {t} at {d} passes\n", .{ part, index, mutation, at });
                    },
                }
            };
        }
    }
    try expect(wrong_ones == 0);
    try expect(long_masks != 0 and long_callbacks != 0);
    // Each judgement has an observation here that fails it.
    errdefer {
        var no_reason = found.complement().iterator();
        while (no_reason.next()) |reason| std.debug.print("nothing fails by {t}\n", .{reason});
        var no_loss = missed.complement().iterator();
        while (no_loss.next()) |loss| std.debug.print("nothing is lost by {t}\n", .{loss});
    }
    try expect(found.eql(.full));
    // The board alone knows that a task did not go out.
    try expect(missed.eql(comptime std.EnumSet(judge.Loss).full.differenceWith(.initOne(.task))));
}

/// A right driver on wrong calls is a wrong driver that is at one with itself, as
/// a real one would be.
const Sabotage = enum {
    cancel_ignored,
    ack_corrupted,
    ack_stale,
    pending_ignored,
    power_ignored,
    short_address_ignored,
    always_loud,
    always_quiet,
    wrong_cipher,
    frame_lost,
    frame_altered,
    frame_late,
    launch_late,
    launch_early,
    preamble_late,
    wrong_channel,
    aborts_ignored,
    bad_fcs_ignored,
    promiscuous_ignored,
    extended_address_ignored,
    no_destination_ignored,
    rx_options_ignored,
    ack_altered,
    ack_wait_cut,
    frame_twice,
    destination_altered,
    csl_period_altered,
    calibration_ignored,
    calibration_at_once,
    abort_left_out,

    /// Parts that are there to find it.
    fn parts(self: Sabotage) []const cases.Part {
        return switch (self) {
            .cancel_ignored => &.{ .ack_owed, .settings_sweep, .timed_under_traffic },
            .ack_corrupted => &.{ .enhanced_ack, .aes },
            .ack_stale => &.{ .order, .csl },
            .pending_ignored => &.{.ack_owed},
            .power_ignored, .rx_options_ignored => &.{.ack_power},
            .short_address_ignored, .extended_address_ignored => &.{ .filter, .settings_sweep },
            .always_loud, .always_quiet => &.{.scan_cca},
            .wrong_cipher => &.{ .secured_tx, .late_rewrite, .enhanced_ack },
            .frame_lost => &.{ .link, .order, .slow_consumer },
            .frame_altered => &.{ .ack_destination, .receive_after },
            .frame_late => &.{ .window, .csl },
            .launch_late, .launch_early => &.{ .timed_tx, .timed_under_traffic },
            // The error is in the time of the task as well, so it shows only against
            // something else.
            .preamble_late => &.{ .link, .timed_tx },
            .wrong_channel => &.{.close_rx},
            .aborts_ignored => &.{ .close_rx, .stop },
            .bad_fcs_ignored => &.{ .ack_power, .ack_owed },
            .promiscuous_ignored, .no_destination_ignored => &.{.filter},
            .ack_altered, .ack_wait_cut => &.{ .link, .ack_destination },
            .frame_twice => &.{ .link, .order },
            .destination_altered => &.{ .link, .timed_tx, .fault, .mask_time },
            .csl_period_altered => &.{.csl},
            .calibration_ignored, .calibration_at_once => &.{.timed_under_traffic},
            .abort_left_out => &.{.scan_after_ack},
        };
    }

    fn Tried(comptime self: Sabotage) type {
        return simulation.Bench(struct {
            fn change(comptime right: simulation.Calls) simulation.Calls {
                return self.applied(right);
            }
        }.change);
    }

    var count: u32 = 0;
    var stale: [128]u8 = undefined;
    var stale_len: usize = 0;
    var last_packet: ?simulation.Packet = null;
    var is_closed = false;
    var last_bytes: [simulation.max_psdu_len]u8 = undefined;
    var events: *const fn (simulation.Events) void = undefined;

    fn applied(comptime self: Sabotage, comptime right: simulation.Calls) simulation.Calls {
        const Status = simulation.Status;
        const wrong = struct {
            fn nothing() Status {
                return .ok;
            }
            fn on(_: bool) Status {
                return .ok;
            }
            fn power(_: i16) Status {
                return .ok;
            }
            fn address(_: u16, index: u8) Status {
                return right.set_short_address(protocol.Party.dut.short(), index);
            }
            fn extended(_: *const [8]u8, index: u8) Status {
                return right.set_extended_address(&protocol.dut_extended, index);
            }
            fn rx_options(_: simulation.RxOptions) Status {
                return .ok;
            }
            fn loud() ?i8 {
                return if (right.rssi() == null) null else -40;
            }
            fn quiet() ?i8 {
                return if (right.rssi() == null) null else -95;
            }
            fn write(bytes: []const u8) Status {
                var other: [128]u8 = undefined;
                @memcpy(other[0..bytes.len], bytes);
                switch (self) {
                    .ack_corrupted => other[bytes.len - 1] ^= 1,
                    .csl_period_altered => if (std.mem.findLast(u8, bytes, &.{ 100, 0 })) |at| {
                        other[at] -= 5;
                    },
                    // The answer to the frame before.
                    else => if (stale_len == bytes.len) {
                        std.mem.swap([128]u8, &other, &stale);
                    } else {
                        @memcpy(stale[0..bytes.len], bytes);
                        stale_len = bytes.len;
                    },
                }
                return right.write_enhanced_ack(other[0..bytes.len]);
            }
            fn block(key: *const [16]u8, output: *[16]u8, input: *const [16]u8) error{Timeout}!void {
                try right.aes.?.block(key, output, input);
                output[7] ^= 0x10;
            }
            fn take(bytes: *[simulation.max_psdu_len]u8) ?simulation.Packet {
                var packet = right.take_packet(bytes) orelse {
                    const again = if (self == .frame_twice) last_packet orelse return null else return null;
                    last_packet = null;
                    bytes.* = last_bytes;
                    return again;
                };
                count += 1;
                switch (self) {
                    .frame_lost => if (count % 4 == 0) return right.take_packet(bytes),
                    .frame_altered => if (count % 4 == 0) {
                        bytes[packet.len -| 3] ^= 0x01;
                    },
                    .frame_twice => if (!packet.is_ack) {
                        last_packet = packet;
                        last_bytes = bytes.*;
                    },
                    // Frame Pending.
                    .ack_altered => if (packet.is_ack) {
                        bytes[0] ^= 0x10;
                    },
                    else => packet.sync_end +%= 40,
                }
                return packet;
            }
            fn library(handlers: simulation.Handlers) Status {
                events = handlers.events;
                return right.start_library(.{ .events = raise, .assertion = handlers.assertion });
            }
            fn raise(raised: simulation.Events) void {
                var changed = raised;
                switch (self) {
                    .aborts_ignored => changed.rx_packet_aborted = false,
                    .bad_fcs_ignored => changed.rx_frame_error = false,
                    .calibration_ignored => changed.cal_needed = false,
                    .calibration_at_once => if (raised.cal_needed) {
                        changed.cal_needed = false;
                        _ = right.calibrate();
                    },
                    .ack_wait_cut => changed.rx_ack_timeout = raised.tx_packet_sent,
                    else => {},
                }
                events(changed);
            }
            fn give(len: u8) Status {
                // The short address behind the PHR, the header and the PAN.
                right.tx_fifo[6] ^= 0x10;
                return right.set_tx_fifo(len);
            }
            /// The driver closes the receiver, and does not abort what is left.
            fn idle(mode: simulation.IdleMode, wait: bool) Status {
                const was_closed = is_closed;
                is_closed = mode == .idle;
                return if (was_closed and mode == .abort) .ok else right.idle(mode, wait);
            }
            fn scheduled(channel: u8, options: simulation.TxOptions, start: u32, during_rx: simulation.DuringRx) Status {
                return right.start_scheduled_tx(channel, options, if (self == .launch_late) start +% 30 else start -% 30, during_rx);
            }
            fn preamble() simulation.Preamble {
                var answer = right.tx_preamble_start();
                if (answer.status == .ok) answer.time +%= 40;
                return answer;
            }
            fn receive(channel: u8) Status {
                return right.start_rx(if (channel == protocol.other_channel) protocol.channel else channel);
            }
        };
        var table = right;
        switch (self) {
            .cancel_ignored => table.cancel_auto_ack = wrong.nothing,
            .ack_corrupted, .ack_stale, .csl_period_altered => table.write_enhanced_ack = wrong.write,
            .pending_ignored => table.toggle_frame_pending = wrong.nothing,
            .power_ignored => table.set_tx_power = wrong.power,
            .short_address_ignored => table.set_short_address = wrong.address,
            .always_loud => table.rssi = wrong.loud,
            .always_quiet => table.rssi = wrong.quiet,
            .wrong_cipher => table.aes = .{ .random = right.aes.?.random, .seed = right.aes.?.seed, .block = wrong.block },
            .frame_lost, .frame_altered, .frame_late, .frame_twice, .ack_altered => table.take_packet = wrong.take,
            .aborts_ignored, .bad_fcs_ignored, .ack_wait_cut, .calibration_ignored, .calibration_at_once => table.start_library = wrong.library,
            .launch_late, .launch_early => table.start_scheduled_tx = wrong.scheduled,
            .preamble_late => table.tx_preamble_start = wrong.preamble,
            .wrong_channel => table.start_rx = wrong.receive,
            .promiscuous_ignored => table.set_promiscuous = wrong.on,
            .extended_address_ignored => table.set_extended_address = wrong.extended,
            .no_destination_ignored => table.set_accept_no_destination = wrong.on,
            .rx_options_ignored => table.config_rx_options = wrong.rx_options,
            .destination_altered => table.set_tx_fifo = wrong.give,
            .abort_left_out => table.idle = wrong.idle,
        }
        return table;
    }
};

test "a wrong driver does not pass" {
    var tried: std.EnumSet(cases.Part) = .empty;
    inline for (comptime std.enums.values(Sabotage)) |sabotage| for (sabotage.parts()) |part| {
        tried.insert(part);
        var tally: judge.Tally = .{};
        Sabotage.last_packet = null;
        Sabotage.is_closed = false;
        const wanted = try run_part(sabotage.Tried(), part, stride_of(part), &tally, null);
        errdefer std.debug.print("{t} passes {t}\n", .{ sabotage, part });
        try expect(!tally.passed(wanted, is_busy(part)));
    };
    try expect(tried.eql(.full));
}

test "without the peer's report nothing passes, and only a contradiction fails" {
    for (std.enums.values(cases.Part)) |part| {
        var index: u32 = 0;
        while (index < cases.count(part)) : (index += 11) {
            const case = cases.case(part, index);
            var outcome: simulation.Outcome = .{};
            try Right.run(&case, index, &outcome);
            var session: judge.Session = .{};
            errdefer std.debug.print("{t} {d}\n", .{ part, index });
            try expect(judge.judge(&case, &outcome.local, null, &session).verdict.lost == .report);
            session = .{};
            outcome.local.extra_done = 1;
            try expect(judge.judge(&case, &outcome.local, null, &session).verdict.fail == .terminals);
        }
    }
}

test "the time stamps of the peer have to be right" {
    defer simulation.boards = .{};
    for ([_]cases.Part{ .link, .ack_destination, .timed_tx, .receive_after }) |part| {
        for ([_]i32{ -4, 4, -22, 22 }) |off| {
            simulation.boards = .{ .stamp_error_us = off };
            var tally: judge.Tally = .{};
            const wanted = try run_part(Right, part, stride_of(part), &tally, null);
            errdefer std.debug.print("{t} off by {d}\n", .{ part, off });
            try expect(tally.passed(wanted, false) == (@abs(off) < 10));
        }
    }
}

test "a masked section that is too long hides nothing else, and fails its part" {
    const case = cases.case(.link, 0);
    var outcome: simulation.Outcome = .{};
    try Right.run(&case, 1, &outcome);
    try expect(!outcome.judged(&case).long_mask);
    for (std.enums.values(cases.Section)) |section| {
        var long = outcome;
        long.local.longest_mask_us.set(section, cases.mask_limits_us.get(section));
        try expect(!long.judged(&case).long_mask);
        long.local.longest_mask_us.set(section, cases.mask_limits_us.get(section) + 1);
        const alone = long.judged(&case);
        try expect(alone.long_mask and alone.verdict == .pass);
        long.local.faults = 1;
        const both = long.judged(&case);
        try expect(both.long_mask and both.verdict.fail == .fault);
        // Also if the trial has no result.
        var session: judge.Session = .{};
        long.local.faults = 0;
        try expect(judge.judge(&case, &long.local, null, &session).long_mask);

        var tally: judge.Tally = .{};
        try expect(tally.add(&case, &alone) == .done);
        try expect(tally.failures == 0 and tally.long_masks == 1 and !tally.passed(1, false));
    }
}

test "the hold of a control has to be found in its own section" {
    for (0..2) |index| {
        const case = cases.case(.mask_time, @intCast(index));
        var outcome: simulation.Outcome = .{};
        try Right.run(&case, 1, &outcome);
        const right = outcome.judged(&case);
        try expect(right.verdict == .pass and !right.long_mask);
        const times = &outcome.local.longest_mask_us;
        const held = times.get(case.expect.long_mask.?);
        times.* = .initFill(0);
        try expect(outcome.judged(&case).long_mask);
        times.* = .initFill(held);
        try expect(outcome.judged(&case).long_mask == (held > cases.mask_limits_us.get(.start)));
    }
}

test "a counter goes on from one trial to the next" {
    const case = cases.case(.order, 0);
    var outcome: simulation.Outcome = .{};
    try Right.run(&case, 1, &outcome);
    var session: judge.Session = .{};
    try expect(judge.judge(&case, &outcome.local, &outcome.report, &session).verdict == .pass);
    try expect(judge.judge(&case, &outcome.local, &outcome.report, &session).verdict.fail == .counter_order);
}

const lost: judge.Judgement = .{ .verdict = .{ .lost = .unseen } };
const passed: judge.Judgement = .{ .verdict = .pass };

test "a trial is repeated a bounded number of times, and a failure never" {
    const case = cases.case(.link, 0);
    var tally: judge.Tally = .{};
    for (1..judge.max_attempts) |_| try expect(tally.add(&case, &lost) == .repeat);
    try expect(tally.add(&case, &lost) == .done);
    try expect(tally.given_up == 1 and tally.trials == 1 and !tally.passed(1, false));

    tally = .{};
    try expect(tally.add(&case, &.{ .verdict = .{ .fail = .fault } }) == .done);
    try expect(!tally.passed(1, false));

    tally = .{};
    try expect(tally.add(&case, &passed) == .done);
    try expect(tally.passed(1, false) and !tally.passed(2, false));
}

test "each cause of a loss has its own limit" {
    const case = cases.case(.link, 0);
    var tally: judge.Tally = .{};
    // One in five trials takes a second attempt.
    for (0..100) |index| {
        if (index % 5 == 0) try expect(tally.add(&case, &lost) == .repeat);
        try expect(tally.add(&case, &passed) == .done);
    }
    try expect(tally.exceeded(false) == .unseen and !tally.passed(100, false));
    // Where frames collide by design, that is no surprise.
    try expect(tally.passed(100, true));
    tally.lost[@backingInt(judge.Loss.unseen)] = 0;
    for ([_]judge.Loss{ .ack_unseen, .foreign, .not_injected, .no_overlap }) |cause| {
        tally.lost[@backingInt(cause)] = 20;
        try expect(tally.exceeded(true) == cause);
        tally.lost[@backingInt(cause)] = 0;
    }
    try expect(tally.passed(100, false));
}

test "a control that provokes nothing, or something else, fails its part" {
    const case = cases.case(.close_rx, cases.count(.close_rx) - 1);
    const provoked: judge.Judgement = .{ .verdict = .{ .fail = case.expect.provoke.? } };
    for ([_]struct { times: u32, passes: bool }{ .{ .times = 7, .passes = false }, .{ .times = 8, .passes = true } }) |try_| {
        var tally: judge.Tally = .{};
        for (0..10) |index| _ = tally.add(&case, if (index < try_.times) &provoked else &passed);
        try expect(tally.passed(10, false) == try_.passes);
    }
    var tally: judge.Tally = .{};
    for (0..9) |_| _ = tally.add(&case, &provoked);
    _ = tally.add(&case, &.{ .verdict = .{ .fail = .fault } });
    try expect(!tally.passed(10, false));
}

test "a delay that never finds its place fails the part" {
    const case = for (0..cases.count(.timed_under_traffic)) |index| {
        const one = cases.case(.timed_under_traffic, @intCast(index));
        if (one.injection.is_optional()) break one;
    } else unreachable;
    for ([_]u32{ 0, 5 }) |acted| {
        var tally: judge.Tally = .{};
        for (0..100) |index| _ = tally.add(&case, &.{ .verdict = .pass, .acted = index < acted });
        try expect(tally.passed(100, true) == (acted != 0));
    }
}
