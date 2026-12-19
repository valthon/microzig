//! Pure decisions shared by launch and its host tests.
const std = @import("std");
pub const Phase = enum(u32) { held, starting, ready, failed };
pub fn arbitrate(phase: Phase, acknowledged: bool, fault: bool, expired: bool) Phase {
    if (phase == .failed) return .failed;
    if (fault) return .failed;
    if (phase != .starting) return phase;
    if (acknowledged) return .ready;
    return if (expired) .failed else .starting;
}
pub fn admitted(phase: Phase, fault: bool) bool {
    return phase == .ready and !fault;
}
test "terminal failure never accepts late acknowledgement" {
    for ([_]bool{ false, true }) |fault| {
        for ([_]bool{ false, true }) |expired| {
            try std.testing.expectEqual(Phase.failed, arbitrate(.failed, true, fault, expired));
        }
    }
}
test "fault wins acceptance and final acknowledgement wins deadline" {
    try std.testing.expectEqual(Phase.failed, arbitrate(.starting, true, true, true));
    try std.testing.expectEqual(Phase.ready, arbitrate(.starting, true, false, true));
    try std.testing.expectEqual(Phase.failed, arbitrate(.starting, false, false, true));
    try std.testing.expectEqual(Phase.starting, arbitrate(.starting, false, false, false));
    for ([_]Phase{ .held, .starting, .ready, .failed }) |phase| {
        try std.testing.expect(!admitted(phase, true));
        try std.testing.expectEqual(phase == .ready, admitted(phase, false));
    }
}
test "mailbox clear before snapshot preserves every send interleaving" {
    // Exhaust sender OR and latch set positions around receiver clear/exchange.
    // Each sender publishes RAM before asserting the MMIO source.
    for (0..3) |or_position| {
        for (or_position..3) |set_position| {
            var word: u32 = 0;
            var latch = false;
            var snapshot: u32 = 0;
            for (0..3) |step| {
                if (step == or_position) word |= 1;
                if (step == set_position) latch = true;
                if (step == 0) latch = false;
                if (step == 1) {
                    snapshot = word;
                    word = 0;
                }
            }
            try std.testing.expect(snapshot == 1 or (word == 1 and latch));
        }
    }
}

pub fn overlap(a: usize, a_len: usize, b: usize, b_len: usize) bool {
    // Subtraction avoids overflow even for rejected descriptors near usize max.
    return if (a <= b) b - a < a_len else a - b < b_len;
}
pub fn valid_stack(start: usize, length: usize, low: usize, high: usize) bool {
    return length >= 1024 and start % 16 == 0 and length % 16 == 0 and start >= low and start < high and length <= high - start;
}
test "stack bounds reject overflow code heap misalignment and short frames" {
    try std.testing.expect(valid_stack(0x2000, 1024, 0x2000, 0x3000));
    try std.testing.expect(valid_stack(0x2c00, 1024, 0x2000, 0x3000));
    try std.testing.expect(!valid_stack(0x1ff0, 1024, 0x2000, 0x3000));
    try std.testing.expect(!valid_stack(0x2c10, 1024, 0x2000, 0x3000));
    try std.testing.expect(!valid_stack(0x2001, 1024, 0x2000, 0x3000));
    try std.testing.expect(!valid_stack(0x2000, 1008, 0x2000, 0x3000));
    try std.testing.expect(!valid_stack(0x2000, std.math.maxInt(usize), 0x2000, 0x3000));
    try std.testing.expect(!overlap(0x2000, 1024, 0x2400, 1024));
    try std.testing.expect(overlap(0x2000, 1024, 0x23f0, 1024));
    try std.testing.expect(overlap(0x23f0, 1024, 0x2000, 1024));
}

pub fn launch_gate(phase: Phase) error{ Busy, AlreadyLaunched, Failed }!void {
    return switch (phase) {
        .held => {},
        .starting => error.Busy,
        .ready => error.AlreadyLaunched,
        .failed => error.Failed,
    };
}
test "launch entry rejects every non-held phase" {
    try launch_gate(.held);
    try std.testing.expectError(error.Busy, launch_gate(.starting));
    try std.testing.expectError(error.AlreadyLaunched, launch_gate(.ready));
    try std.testing.expectError(error.Failed, launch_gate(.failed));
}
test "acknowledgement alone never admits either endpoint and fault closes both" {
    for ([_]bool{ false, true }) |expired| {
        for ([_]bool{ false, true }) |ack| {
            for ([_]bool{ false, true }) |fault| {
                const result = arbitrate(.starting, ack, fault, expired);
                const expected: Phase = if (fault) .failed else if (ack) .ready else if (expired) .failed else .starting;
                try std.testing.expectEqual(expected, result);
                // Core 1 observes the old phase until core 0 publishes result.
                try std.testing.expect(!admitted(.starting, fault));
                try std.testing.expectEqual(result == .ready, admitted(result, fault));
            }
        }
    }
    try std.testing.expectEqual(Phase.ready, arbitrate(.ready, false, false, true));
    try std.testing.expectEqual(Phase.failed, arbitrate(.ready, true, true, false));
    // Publication of a fault closes admission before core 0 records failed.
    try std.testing.expect(!admitted(.ready, true));
}
test "repeated reason bits coalesce and distinct reasons survive exchange" {
    var pending: u32 = 0;
    _ = @atomicRmw(u32, &pending, .Or, 4, .release);
    _ = @atomicRmw(u32, &pending, .Or, 4, .release);
    _ = @atomicRmw(u32, &pending, .Or, 8, .release);
    try std.testing.expectEqual(@as(u32, 12), @atomicRmw(u32, &pending, .Xchg, 0, .acquire));
    // A late MMIO assertion can deliver an empty snapshot without stale work.
    try std.testing.expectEqual(@as(u32, 0), @atomicRmw(u32, &pending, .Xchg, 0, .acquire));
}

pub fn preflight(core: u1, masked: bool) error{ WrongCore, Masked }!void {
    if (core != 0) return error.WrongCore;
    if (masked) return error.Masked;
}
test "launch rejects wrong core before masking and masked core zero" {
    try preflight(0, false);
    try std.testing.expectError(error.Masked, preflight(0, true));
    try std.testing.expectError(error.WrongCore, preflight(1, false));
    try std.testing.expectError(error.WrongCore, preflight(1, true));
}

test "preempted launch rechecks reservation before replacing metadata" {
    var phase: Phase = .held;
    var metadata: u32 = 0;
    // Caller A passes the early validation sample, then is preempted.
    try launch_gate(phase);
    // Caller B validates and publishes its reservation under the local mask.
    try launch_gate(phase);
    metadata = 2;
    phase = .starting;
    // A resumes with validated but stale locals. Its final reservation check
    // must reject before it can overwrite B's immutable launch descriptor.
    try std.testing.expectError(error.Busy, launch_gate(phase));
    try std.testing.expectEqual(@as(u32, 2), metadata);
    phase = .ready;
    try std.testing.expectError(error.AlreadyLaunched, launch_gate(phase));
    phase = .failed;
    try std.testing.expectError(error.Failed, launch_gate(phase));
}
