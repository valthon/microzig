//! One aligned LP SRAM word per image. Only HP writes it and the cold loader
//! leaves it untouched. ESP32-C6 TRM v1.2 §8.1.1 preserves internal SRAM
//! across system resets, including RWDT system reset (Table 8.1-1).
const std = @import("std");

pub const address = 0x5000_3ffc;
pub const boot_limit = 4;
pub const reset_attempt_limit = 1;

pub const Transition = enum(u3) { running, sleep, software_reset, canary, terminal, recovery };
pub const Decision = enum {
    fresh,
    continuation,
    unexpected,
    limit,
    finished,

    pub fn runs_test(self: Decision) bool {
        return self == .fresh or self == .continuation;
    }
};

pub const Journal = struct {
    boots: u4,
    transition: Transition,
    // Set only after the writer has initialized this run's retained evidence.
    evidence_ready: bool = false,

    pub fn read(raw: u32, tag: u32) ?Journal {
        if (raw & 0xffff_ff00 != tag) return null;
        return .{
            .boots = @truncate(raw >> 4),
            .transition = std.enums.fromInt(Transition, raw & 7) orelse .recovery,
            .evidence_ready = raw & 8 != 0,
        };
    }

    pub inline fn word(self: Journal, tag: u32) u32 {
        return tag | (@as(u32, self.boots) << 4) | (@as(u32, @intFromBool(self.evidence_ready)) << 3) | @backingInt(self.transition);
    }

    pub fn retained_reset_attempt(self: Journal, raw: u32, reset_tag: u32) bool {
        return self.evidence_ready and raw == reset_tag | reset_attempt_limit;
    }

    pub fn check_reset_budget(self: Journal, attempts: u32) error{ BenchBootLimit, ResetAttemptLimit }!void {
        if (self.boots >= boot_limit) return error.BenchBootLimit;
        if (attempts >= reset_attempt_limit) return error.ResetAttemptLimit;
    }

    pub fn enter(previous: ?Journal, cold_start: bool, observed: Transition) struct { journal: Journal, decision: Decision } {
        const decision: Decision = if (previous) |prior|
            if (prior.boots >= boot_limit) .limit else switch (prior.transition) {
                .terminal => .finished,
                .running, .recovery => .unexpected,
                .sleep, .software_reset, .canary => if (prior.evidence_ready and prior.transition == observed) .continuation else .unexpected,
            }
        else if (cold_start) .fresh else .unexpected;
        return .{
            .journal = .{
                .boots = if (previous) |prior| prior.boots +| 1 else 1,
                .evidence_ready = if (previous) |prior| prior.evidence_ready else false,
                .transition = switch (decision) {
                    .fresh, .continuation => .running,
                    else => .recovery,
                },
            },
            .decision = decision,
        };
    }
};

test "bench journal admits only a fresh run or a matching continuation within the boot limit" {
    const expect = std.testing.expectEqual;
    const tag = 0x6c71_1200;
    const empty = Journal.read(0, tag);
    try expect(Decision.unexpected, Journal.enter(empty, false, .running).decision);

    const first = Journal.enter(empty, true, .running);
    try expect(Decision.fresh, first.decision);
    try expect(first.journal, Journal.read(first.journal.word(tag), tag).?);
    try expect(@as(u4, 1), first.journal.boots);

    // RWDT may report a cold reset. The in-progress journal takes precedence.
    const recovered = Journal.enter(first.journal, true, .running);
    try expect(Decision.unexpected, recovered.decision);
    try expect(Decision.unexpected, Journal.enter(recovered.journal, true, .sleep).decision);

    var prior = first.journal;
    prior.evidence_ready = true;
    for ([_]Transition{ .sleep, .software_reset, .sleep }) |transition| {
        prior.transition = transition;
        try expect(Decision.unexpected, Journal.enter(prior, true, .running).decision);
        const next = Journal.enter(prior, false, transition);
        try expect(Decision.continuation, next.decision);
        if (next.journal.boots < boot_limit)
            try expect(Decision.unexpected, Journal.enter(next.journal, false, transition).decision);
        prior = next.journal;
    }
    prior.transition = .sleep;
    try expect(Decision.limit, Journal.enter(prior, false, .sleep).decision);

    var canary = first.journal;
    canary.transition = .canary;
    canary.evidence_ready = true;
    try expect(Decision.continuation, Journal.enter(canary, true, .canary).decision);
    try expect(Decision.unexpected, Journal.enter(canary, true, .running).decision);

    var terminal = first.journal;
    terminal.transition = .terminal;
    try expect(Decision.finished, Journal.enter(terminal, true, .running).decision);
}

test "only fresh runs and verified continuations dispatch tests" {
    const expect = std.testing.expectEqual;
    const tag = 0x6c71_1200;
    // Another image's journal leaves this image's old evidence unowned.
    const previous = Journal.read((Journal{ .boots = 2, .transition = .terminal, .evidence_ready = true }).word(0x6c71_1300), tag);
    const fresh = Journal.enter(previous, true, .running);
    try expect(true, fresh.decision.runs_test());
    try expect(false, fresh.journal.evidence_ready);

    // A watchdog can fire before the cold loader clears the evidence bank.
    const early_recovery = Journal.enter(fresh.journal, true, .canary);
    try expect(false, early_recovery.decision.runs_test());
    try expect(false, early_recovery.journal.evidence_ready);

    var armed = fresh.journal;
    armed.transition = .canary;
    try expect(false, Journal.enter(armed, true, .canary).decision.runs_test());
    armed.evidence_ready = true;
    const retained = Journal.read(armed.word(tag), tag).?;
    try expect(armed, retained);
    try expect(true, Journal.enter(retained, true, .canary).decision.runs_test());
    const failure = Journal.enter(retained, true, .running);
    try expect(false, failure.decision.runs_test());
    try expect(true, failure.journal.evidence_ready);
    try expect(false, Journal.enter(failure.journal, true, .canary).decision.runs_test());

    armed.boots = boot_limit;
    try expect(false, Journal.enter(armed, true, .canary).decision.runs_test());
    armed.boots = 1;
    armed.transition = .terminal;
    try expect(false, Journal.enter(armed, true, .running).decision.runs_test());
}

test "watchdog recovery cannot re-enter a software-reset trial" {
    const expect = std.testing.expect;
    const expect_error = std.testing.expectError;
    const tag = 0x6c71_1200;
    const reset_tag = 0x6c70_1200;
    const attempt = reset_tag | reset_attempt_limit;

    var running = Journal.enter(Journal.read(0, tag), true, .running);
    try expect(running.decision.runs_test());
    try expect(!running.journal.retained_reset_attempt(attempt, reset_tag));
    try running.journal.check_reset_budget(0);
    running.journal.evidence_ready = true;
    running.journal.transition = .software_reset;

    const prior = Journal.read(running.journal.word(tag), tag).?;
    try expect(prior.retained_reset_attempt(attempt, reset_tag));
    try expect(!prior.retained_reset_attempt(reset_tag, reset_tag));
    try expect(!prior.retained_reset_attempt(attempt, reset_tag + 0x100));
    const continuation = Journal.enter(prior, false, .software_reset);
    try expect(continuation.decision.runs_test());
    const attempts: u32 = if (prior.retained_reset_attempt(attempt, reset_tag)) reset_attempt_limit else 0;
    try expect_error(error.ResetAttemptLimit, continuation.journal.check_reset_budget(attempts));

    // The watchdog won before HP captured the software reset. A subsequent
    // boot with a matching reset cause still cannot resume the consumed trial.
    const recovery = Journal.enter(prior, true, .running);
    try expect(!recovery.decision.runs_test());
    const retry = Journal.enter(Journal.read(recovery.journal.word(tag), tag), false, .software_reset);
    try expect(!retry.decision.runs_test());
    try expect(!Journal.enter(retry.journal, true, .running).decision.runs_test());
    const limited = Journal.enter(.{
        .boots = boot_limit,
        .transition = .software_reset,
        .evidence_ready = true,
    }, false, .software_reset);
    try std.testing.expectEqual(Decision.limit, limited.decision);
    try expect(!limited.decision.runs_test());
    try expect_error(error.BenchBootLimit, limited.journal.check_reset_budget(0));
}
