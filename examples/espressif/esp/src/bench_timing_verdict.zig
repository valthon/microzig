const std = @import("std");

pub const Interval = struct {
    lower: u64 = 0,
    upper: u64 = 0,
};

pub const Verdict = enum { PASS, FAIL, UNQUALIFIED, STRESS };

pub fn sfd(setup: Interval, service: ?Interval, setup_valid: bool, attributed: bool, acked: bool, air_acks: u64) Verdict {
    const irq_budget = 64; // Table 5 includes masking and competing ISR work.
    const latency = service orelse return .UNQUALIFIED;
    if (!setup_valid) return .UNQUALIFIED;
    if (setup.lower > irq_budget) return .STRESS;
    if (setup.upper > irq_budget or !attributed or air_acks == 0) return .UNQUALIFIED;
    if (!acked or air_acks != 1 or latency.lower > irq_budget) return .FAIL;
    return if (latency.upper > irq_budget) .UNQUALIFIED else .PASS;
}

pub const RearmPair = struct {
    successor_dsn: u8,
    spacing: u64,
    preamble_lower: u64,

    pub fn consider(best: *?RearmPair, candidate: RearmPair, attributed: bool) void {
        if (!attributed or candidate.spacing < 192) return;
        if (best.*) |current| if (current.spacing <= candidate.spacing) return;
        best.* = candidate;
    }
};

test "req-022 fixture intervals distinguish stress from unresolved timing" {
    const expect = std.testing.expectEqual;
    // Unloaded RX and TX, both with a 32 us hold.
    try expect(.UNQUALIFIED, sfd(.{ .lower = 56, .upper = 71 }, .{ .lower = 77, .upper = 92 }, true, true, true, 1));
    try expect(.UNQUALIFIED, sfd(.{ .lower = 55, .upper = 70 }, .{ .lower = 75, .upper = 90 }, true, true, true, 1));
    // Loaded RX and TX with the same hold.
    try expect(.STRESS, sfd(.{ .lower = 102, .upper = 117 }, .{ .lower = 116, .upper = 131 }, true, true, true, 1));
    try expect(.STRESS, sfd(.{ .lower = 101, .upper = 116 }, .{ .lower = 115, .upper = 130 }, true, true, true, 1));
    try expect(.UNQUALIFIED, sfd(.{ .lower = 101, .upper = 116 }, null, true, true, true, 1));
}

test "budget verdicts require the entire fixture interval to fit" {
    const expect = std.testing.expectEqual;
    try expect(.PASS, sfd(.{ .lower = 40, .upper = 50 }, .{ .lower = 58, .upper = 64 }, true, true, true, 1));
    try expect(.FAIL, sfd(.{ .lower = 40, .upper = 64 }, .{ .lower = 65, .upper = 89 }, true, true, true, 1));
    try expect(.UNQUALIFIED, sfd(.{ .lower = 64, .upper = 65 }, .{ .lower = 65, .upper = 66 }, true, true, true, 1));
}

test "later observer candidates can qualify minimum RX rearm spacing" {
    var best: ?RearmPair = null;
    RearmPair.consider(&best, .{ .successor_dsn = 151, .spacing = 240, .preamble_lower = 1_000 }, true);
    RearmPair.consider(&best, .{ .successor_dsn = 153, .spacing = 192, .preamble_lower = 2_000 }, false);
    RearmPair.consider(&best, .{ .successor_dsn = 155, .spacing = 199, .preamble_lower = 3_000 }, true);
    RearmPair.consider(&best, .{ .successor_dsn = 157, .spacing = 191, .preamble_lower = 4_000 }, true);
    try std.testing.expectEqual(@as(u8, 155), best.?.successor_dsn);
    try std.testing.expectEqual(@as(u64, 199), best.?.spacing);
}
