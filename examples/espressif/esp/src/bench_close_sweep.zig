const std = @import("std");

pub const Coverage = enum { before_final, before_stop, at_final, absent, after_final };

pub const Evidence = struct {
    serviced: bool = false,
    pre_stop: ?bool = null,
    final: bool = false,
    stale: bool = false,
    cleared: bool = false,
    cancellation_blocked: bool = false,

    pub fn note_aborts(self: *Evidence, rx_reason: ?u5, tx_reason: ?u5, verified_final: bool) void {
        self.cancellation_blocked = self.cancellation_blocked or
            blocks_cancellation(.rx, rx_reason, verified_final) or
            blocks_cancellation(.tx, tx_reason, verified_final);
    }

    /// An RX_ABORT or TX_ABORT already latched in the pre-command STOP sample
    /// predates the command, so the STOP cannot be credited with it.
    pub fn note_pre_command(self: *Evidence, raw: u13) void {
        const abort_mask: u13 = (1 << 4) | (1 << 5);
        self.cancellation_blocked = self.cancellation_blocked or raw & abort_mask != 0;
    }

    pub fn coverage(self: Evidence) ?Coverage {
        if (self.serviced) return .before_final;
        if (self.pre_stop == true) return .before_stop;
        if (self.final) return if (self.pre_stop == false) .at_final else null;
        if (self.stale) return .after_final;
        if (self.cleared and !self.cancellation_blocked) return .absent;
        return null;
    }
};

// ESP-IDF v6.1.1 components/esp_hal_ieee802154/include/hal/ieee802154_common_ll.h
// ieee802154_ll_rx_abort_reason_t and ieee802154_ll_tx_abort_reason_t.
// Names omit the IEEE802154_RX_ABORT_BY_ and IEEE802154_TX_ABORT_BY_ prefixes.
// Code  RX reason              TX reason              Attribution
//  1    RX_STOP                RX_ACK_STOP            STOP
//  2    SFD_TIMEOUT            RX_ACK_SFD_TIMEOUT     Natural
//  3    CRC_ERROR              RX_ACK_CRC_ERROR       Natural
//  4    INVALID_LEN            RX_ACK_INVALID_LEN     Natural
//  5    FILTER_FAIL            RX_ACK_FILTER_FAIL     Natural
//  6    NO_RSS                 RX_ACK_NO_RSS          Natural
//  7    COEX_BREAK             RX_ACK_COEX_BREAK      Natural
//  8    UNEXPECTED_ACK         RX_ACK_TYPE_NOT_ACK    Natural
//  9    RX_RESTART             RX_ACK_RESTART         Natural
// 16    TX_ACK_TIMEOUT         RX_ACK_TIMEOUT         Natural
// 17    TX_ACK_STOP            TX_STOP                STOP
// 18    TX_ACK_COEX_BREAK      TX_COEX_BREAK          Natural
// 19    ENHACK_SECURITY_ERROR  TX_SECURITY_ERROR      Natural
// 24    ED_ABORT               CCA_FAILED             Natural
// 25    ED_STOP                CCA_BUSY               RX STOP / TX natural
// 26    ED_COEX_REJECT         Reserved                RX natural
const AbortSource = enum { rx, tx };

fn blocks_cancellation(source: AbortSource, reason: ?u5, verified_final: bool) bool {
    const code = reason orelse return false;
    return switch (code) {
        1, 17 => !verified_final,
        25 => source == .tx or !verified_final,
        // A natural or unknown reason supplies no evidence of cancellation.
        else => true,
    };
}

pub fn peer_ack_earned(ack_done: bool, tx_reason: ?u5) bool {
    return ack_done and switch (tx_reason orelse 0) {
        2...6, 8, 9 => false, // The driver rejects these ACK candidates.
        else => true,
    };
}

pub const CcaTerminal = enum {
    failed,
    busy,

    // ESP-IDF ieee802154_common_ll.h, IEEE802154_TX_ABORT_BY_CCA_*.
    pub fn from_reason(reason: u5) ?CcaTerminal {
        return switch (reason) {
            24 => .failed,
            25 => .busy,
            else => null,
        };
    }
};

pub const OwnAck = enum { canceled, stopped_before_ack, acked, lost };

pub const AckTerminal = enum {
    done,
    lost,

    // ESP-IDF ieee802154_common_ll.h, TX_ACK_TIMEOUT and TX_ACK_COEX_BREAK.
    pub fn from_snapshot(done: bool, abort_reason: u5) ?AckTerminal {
        if (abort_reason == 16 or abort_reason == 18) return .lost;
        return if (done) .done else null;
    }
};

pub const OwnAckEvidence = struct {
    rx_done: bool,
    rx_rejected: bool = false,
    verified_stop: bool,
    // First RX_DONE in the verified final snapshot with a commanded RX or ACK abort.
    stopped_rx_done: bool,
    enhanced: bool = false,
    ack_written: bool,
    terminal: ?AckTerminal,

    pub fn outcome(self: OwnAckEvidence) ?OwnAck {
        if (self.terminal) |terminal| {
            if (!self.rx_done) return null;
            return switch (terminal) {
                .lost => .lost,
                .done => if (!self.enhanced or self.ack_written) .acked else null,
            };
        }
        if (self.ack_written) return null;
        if (!self.rx_done) return if (self.verified_stop or self.rx_rejected) .canceled else null;
        return if (self.verified_stop and self.stopped_rx_done) .stopped_before_ack else null;
    }
};

const grid_trials = 7;

pub fn original_grid(center: u32) [grid_trials]u32 {
    return .{ 0, center - 110, center - 70, center - 40, center - 20, center, center + 80 };
}

pub const Search = struct {
    const trial_limit = grid_trials + 25;
    const attempts_per_delay = 3;
    const expansion_trials = 6;

    seed_delays: []const u32,
    tried: [trial_limit]u32 = undefined,
    len: usize = 0,
    canceled: ?u32 = null,
    before_stop: ?u32 = null,
    cancel_control: ?u32 = null,
    service_control: ?u32 = null,
    retry_delay: ?u32 = null,
    final: bool = false,

    pub fn next(self: *Search) ?u32 {
        if (self.len == self.tried.len) return null;
        const delay = if (self.len < self.seed_delays.len) self.seed_delays[self.len] else blk: {
            if (self.cancel_control != null and self.service_control != null and self.final) return null;
            break :blk self.retry_delay orelse self.refine();
        };
        self.retry_delay = null;
        self.tried[self.len] = delay;
        self.len += 1;
        return delay;
    }

    pub fn stop_padding(self: *const Search, delay: u32) u32 {
        const index = self.len - 1;
        if (index < self.seed_delays.len) return @as(u32, @intCast(index % 3)) * 4;
        // A repeated requested delay can land on the same timer polling phase.
        return @intCast(self.attempts(delay) - 1);
    }

    fn refine(self: *const Search) u32 {
        if (!self.final) if (self.canceled) |canceled| if (self.before_stop) |before_stop| {
            // Timing variation can put both outcomes at one delay or
            // reverse the endpoints. Spend the remaining probes near them.
            const lower = @min(canceled, before_stop);
            const upper = @max(canceled, before_stop);
            // Save room for fresh delays beyond the region if repeats miss.
            if (upper - lower <= 4 and self.tried.len - self.len > expansion_trials) {
                const first = lower -| 2;
                var best: ?u32 = null;
                var fewest: usize = attempts_per_delay;
                for (first..upper + 3) |point| {
                    const delay: u32 = @intCast(point);
                    const count = self.attempts(delay);
                    if (count < fewest) {
                        best = delay;
                        fewest = count;
                    }
                }
                if (best) |delay| return delay;
            }
        };
        return self.nearest_untried(self.target_delay());
    }

    fn target_delay(self: *const Search) u32 {
        // Alternate when both controls are missing. Cancel near the earliest
        // possible close, and extend the late trial until service is observed.
        if (self.canceled == null and (self.service_control != null or self.len % 2 == 0)) {
            return if (self.before_stop) |upper| upper -| 64 else 0;
        }
        if (self.service_control == null or self.before_stop == null)
            return @max(std.mem.max(u32, self.seed_delays), self.canceled orelse 0) + @min(@as(u32, @intCast(self.len - 1)) * 64, 512);
        const canceled = self.canceled orelse 0;
        const before_stop = self.before_stop.?;
        const earlier = @min(canceled, before_stop);
        return earlier + (@max(canceled, before_stop) - earlier) / 2;
    }

    fn nearest_untried(self: *const Search, target: u32) u32 {
        // Try adjacent timings when the target has used up its attempts, even
        // when the measured interval has narrowed to one microsecond.
        for (0..self.len + 1) |step| {
            const offset: u32 = @intCast(step);
            const earlier = target -| offset;
            if (!self.was_tried(earlier)) return earlier;
            const later = target + offset;
            if (!self.was_tried(later)) return later;
        }
        unreachable; // len + 1 distinct delays above target, at most len tried.
    }

    fn was_tried(self: *const Search, delay: u32) bool {
        return std.mem.findScalar(u32, self.tried[0..self.len], delay) != null;
    }

    fn attempts(self: *const Search, delay: u32) usize {
        return std.mem.countScalar(u32, self.tried[0..self.len], delay);
    }

    pub fn observe(self: *Search, delay: u32, outcome: ?Coverage) void {
        switch (outcome orelse {
            if (self.canceled) |lower| if (self.before_stop) |upper| {
                if (self.len > self.seed_delays.len and self.tried.len - self.len > expansion_trials and
                    lower < delay and delay < upper and
                    self.attempts(delay) < attempts_per_delay)
                    self.retry_delay = delay;
            };
            return;
        }) {
            .absent => {
                self.cancel_control = @min(self.cancel_control orelse delay, delay);
                if (self.before_stop) |upper| if (delay > upper + 4) {
                    // Discard the old transition. Keep a wider service control
                    // if it still brackets this newer observation.
                    const control = self.service_control orelse 0;
                    self.before_stop = if (control >= delay) control else null;
                };
                self.canceled = @max(self.canceled orelse delay, delay);
            },
            .before_final, .before_stop => {
                if (outcome == .before_final)
                    self.service_control = @max(self.service_control orelse delay, delay);
                if (self.canceled) |lower| if (lower > delay + 4) {
                    const control = self.cancel_control orelse lower;
                    self.canceled = if (control <= delay) control else null;
                };
                self.before_stop = @min(self.before_stop orelse delay, delay);
            },
            .at_final => self.final = true,
            .after_final => {},
        }
    }
};

test "a terminal already latched at the pre-command sample never earns final coverage" {
    const cases = [_]struct { evidence: Evidence, expected: ?Coverage }{
        .{ .evidence = .{ .serviced = true, .pre_stop = true, .final = true }, .expected = .before_final },
        .{ .evidence = .{ .pre_stop = true, .final = true }, .expected = .before_stop },
        .{ .evidence = .{ .pre_stop = false, .final = true }, .expected = .at_final },
        .{ .evidence = .{ .final = true, .cleared = true }, .expected = null },
        .{ .evidence = .{ .pre_stop = false, .stale = true, .cleared = true }, .expected = .after_final },
        .{ .evidence = .{ .pre_stop = false, .cleared = true }, .expected = .absent },
        .{ .evidence = .{ .pre_stop = false }, .expected = null },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, case.evidence.coverage());
}

test "an abort latched before the STOP command never earns a canceled bound" {
    inline for (.{ 1 << 4, 1 << 5 }) |bit| {
        var evidence: Evidence = .{ .pre_stop = false, .cleared = true };
        evidence.note_pre_command(bit);
        try std.testing.expectEqual(null, evidence.coverage());
    }
    var serviced: Evidence = .{ .serviced = true, .pre_stop = false, .cleared = true };
    serviced.note_pre_command(1 << 5);
    try std.testing.expectEqual(.before_final, serviced.coverage());
    var quiet: Evidence = .{ .pre_stop = false, .cleared = true };
    quiet.note_pre_command(0);
    try std.testing.expectEqual(.absent, quiet.coverage());
}

test "each vendor natural abort reason excludes a canceled bound in service or at STOP" {
    const rx = [_]u5{ 2, 3, 4, 5, 6, 7, 8, 9, 16, 18, 19, 24, 26 };
    const tx = [_]u5{ 2, 3, 4, 5, 6, 7, 8, 9, 16, 18, 19, 24, 25 };
    for ([_]bool{ false, true }) |verified_final| {
        for (rx) |reason| {
            var evidence: Evidence = .{ .pre_stop = false, .cleared = true };
            evidence.note_aborts(reason, null, verified_final);
            try std.testing.expectEqual(@as(?Coverage, null), evidence.coverage());
        }
        for (tx) |reason| {
            var evidence: Evidence = .{ .pre_stop = false, .cleared = true };
            evidence.note_aborts(null, reason, verified_final);
            try std.testing.expectEqual(@as(?Coverage, null), evidence.coverage());
        }
    }
}

test "commanded STOP reasons qualify only in the verified final snapshot" {
    for ([_]bool{ false, true }) |verified_final| {
        const expected: ?Coverage = if (verified_final) .absent else null;
        for ([_]u5{ 1, 17, 25 }) |reason| {
            var evidence: Evidence = .{ .pre_stop = false, .cleared = true };
            evidence.note_aborts(reason, null, verified_final);
            try std.testing.expectEqual(expected, evidence.coverage());
        }
        for ([_]u5{ 1, 17 }) |reason| {
            var evidence: Evidence = .{ .pre_stop = false, .cleared = true };
            evidence.note_aborts(null, reason, verified_final);
            try std.testing.expectEqual(expected, evidence.coverage());
        }
    }
}

test "peer ACK takes precedence over a co-latched natural timeout" {
    var evidence: Evidence = .{ .pre_stop = false, .cleared = true };
    evidence.note_aborts(null, 16, true);
    evidence.final = peer_ack_earned(false, 16);
    try std.testing.expectEqual(@as(?Coverage, null), evidence.coverage());
    evidence.final = peer_ack_earned(true, 16);
    try std.testing.expectEqual(Coverage.at_final, evidence.coverage());
    try std.testing.expect(!peer_ack_earned(true, 3));
}

test "chained CCA busy and failure are natural terminals, unlike commanded STOP" {
    try std.testing.expectEqual(CcaTerminal.busy, CcaTerminal.from_reason(25));
    try std.testing.expectEqual(CcaTerminal.failed, CcaTerminal.from_reason(24));
    try std.testing.expectEqual(@as(?CcaTerminal, null), CcaTerminal.from_reason(17));
}

test "search earns the controls even when both seed trials miss" {
    var search: Search = .{ .seed_delays = &.{ 0, 100 } };
    for ([_]u32{ 0, 100, 1, 228 }, [_]?Coverage{ null, .at_final, .absent, .before_final }) |delay, outcome| {
        try std.testing.expectEqual(@as(?u32, delay), search.next());
        search.observe(delay, outcome);
    }
    try std.testing.expectEqual(@as(?u32, null), search.next());
}

test "search narrows observed bounds and moves off an inconclusive midpoint" {
    var search: Search = .{ .seed_delays = &.{ 0, 100 } };
    // Pre-command latching tightens the search without counting as service.
    for ([_]u32{ 0, 100, 50, 75, 62, 62, 62, 61, 55 }, [_]?Coverage{ .absent, .before_final, .absent, .before_stop, null, null, null, .before_stop, .at_final }) |delay, outcome| {
        try std.testing.expectEqual(@as(?u32, delay), search.next());
        search.observe(delay, outcome);
    }
    try std.testing.expectEqual(@as(?u32, null), search.next());
}

test "search retries an inconclusive trial at the only delay that earns final coverage" {
    var search: Search = .{ .seed_delays = &.{ 0, 100 } };
    for ([_]u32{ 0, 100, 50, 50 }, [_]?Coverage{ .absent, .before_final, null, .at_final }) |delay, outcome| {
        try std.testing.expectEqual(@as(?u32, delay), search.next());
        search.observe(delay, outcome);
    }
    try std.testing.expectEqual(@as(?u32, null), search.next());
}

test "own ACK outcome requires RX evidence independently of ACK completion" {
    var evidence: OwnAckEvidence = .{
        .rx_done = true,
        .verified_stop = true,
        .stopped_rx_done = true,
        .ack_written = false,
        .terminal = null,
    };
    try std.testing.expectEqual(OwnAck.stopped_before_ack, evidence.outcome());
    evidence.verified_stop = false;
    try std.testing.expectEqual(@as(?OwnAck, null), evidence.outcome());
    evidence.verified_stop = true;
    evidence.stopped_rx_done = false;
    try std.testing.expectEqual(@as(?OwnAck, null), evidence.outcome());
    evidence.ack_written = true;
    try std.testing.expectEqual(@as(?OwnAck, null), evidence.outcome());
    evidence.terminal = .done;
    try std.testing.expectEqual(OwnAck.acked, evidence.outcome());
    evidence.rx_done = false;
    try std.testing.expectEqual(@as(?OwnAck, null), evidence.outcome());
    evidence.ack_written = false;
    try std.testing.expectEqual(@as(?OwnAck, null), evidence.outcome());
    evidence.terminal = null;
    try std.testing.expectEqual(OwnAck.canceled, evidence.outcome());
    evidence.verified_stop = false;
    try std.testing.expectEqual(@as(?OwnAck, null), evidence.outcome());
}

test "autonomous legacy completion needs no Pending write but enhanced needs Notify" {
    var evidence: OwnAckEvidence = .{
        .rx_done = true,
        .verified_stop = true,
        .stopped_rx_done = true,
        .ack_written = false,
        .terminal = .done,
    };
    try std.testing.expectEqual(OwnAck.acked, evidence.outcome());
    evidence.enhanced = true;
    try std.testing.expectEqual(@as(?OwnAck, null), evidence.outcome());
    evidence.ack_written = true;
    try std.testing.expectEqual(OwnAck.acked, evidence.outcome());
    evidence.terminal = AckTerminal.from_snapshot(true, 18);
    try std.testing.expectEqual(OwnAck.lost, evidence.outcome());
}

test "discard a contradicted early ED terminal and search the later transition" {
    const grid = original_grid(224);
    var search: Search = .{ .seed_delays = &grid };
    while (search.next()) |delay| {
        const outcome: Coverage = switch (delay) {
            114, 211...223 => .before_stop,
            210 => .at_final,
            224...std.math.maxInt(u32) => .before_final,
            else => .absent,
        };
        search.observe(delay, outcome);
    }
    try std.testing.expect(search.final);
}

test "discard a contradicted late cancellation and search the earlier transition" {
    var search: Search = .{ .seed_delays = &.{ 0, 304, 204, 154 } };
    while (search.next()) |delay| {
        const outcome: Coverage = switch (delay) {
            204 => .absent,
            100 => .at_final,
            101...154 => .before_stop,
            155...203, 205...std.math.maxInt(u32) => .before_final,
            else => .absent,
        };
        search.observe(delay, outcome);
    }
    try std.testing.expect(search.final);
}

test "ED keeps every original delay and padding pair after earning final coverage" {
    const grid = original_grid(224);
    var search: Search = .{ .seed_delays = &grid };
    for ([_]u32{ 0, 114, 154, 184, 204, 224, 304 }, [_]u32{ 0, 4, 8, 0, 4, 8, 0 }) |delay, padding| {
        try std.testing.expectEqual(@as(?u32, delay), search.next());
        try std.testing.expectEqual(padding, search.stop_padding(delay));
        search.observe(delay, if (delay == 204 and search.stop_padding(delay) == 4)
            .at_final
        else if (delay >= 184) .before_final else .absent);
    }
    try std.testing.expect(search.final);
    try std.testing.expectEqual(@as(?u32, null), search.next());
}

test "ED expands beyond an inconclusive band around a pre-STOP observation" {
    const grid = original_grid(224);
    var search: Search = .{ .seed_delays = &grid };
    while (search.next()) |delay| {
        const outcome: ?Coverage = switch (delay) {
            0...150 => .absent,
            154 => .before_stop,
            157 => .at_final,
            184, 204, 224, 304 => .before_final,
            else => null,
        };
        search.observe(delay, outcome);
    }
    try std.testing.expect(search.final);
}

test "seed the old grid and retry a canceled boundary with a different STOP phase" {
    var search: Search = .{ .seed_delays = &.{ 0, 100, 30, 70 } };
    for ([_]u32{ 0, 100, 30, 70, 50, 60, 55, 52 }, [_]Coverage{ .absent, .before_final, .absent, .before_stop, .absent, .before_stop, .before_stop, .before_stop }, 0..) |delay, outcome, index| {
        try std.testing.expectEqual(@as(?u32, delay), search.next());
        try std.testing.expectEqual(@as(u32, if (index < 4) @intCast((index % 3) * 4) else 0), search.stop_padding(delay));
        search.observe(delay, outcome);
    }
    while (search.next()) |delay| {
        const retry = delay == 50 and search.stop_padding(delay) != 0;
        search.observe(delay, if (retry) .at_final else if (delay <= 50) .absent else .before_stop);
    }
    try std.testing.expect(search.final);
}

test "search can reach a one-microsecond final window anywhere in the bracket" {
    for (1..200) |terminal| {
        var search: Search = .{ .seed_delays = &.{ 0, 100 } };
        while (search.next()) |delay| {
            const outcome: Coverage = if (delay < terminal)
                .absent
            else if (delay == terminal)
                .at_final
            else if (delay < terminal + 32)
                .before_stop
            else
                .before_final;
            search.observe(delay, outcome);
        }
        try std.testing.expect(search.cancel_control != null and search.service_control != null and search.final);
    }
}

test "search spends a bounded number of distinct trials on missing evidence" {
    var search: Search = .{ .seed_delays = &.{ 0, 100 } };
    var tried: [Search.trial_limit]u32 = undefined;
    for (&tried, 0..) |*trial, i| {
        trial.* = search.next() orelse return error.SearchEndedEarly;
        try std.testing.expectEqual(@as(?usize, null), std.mem.findScalar(u32, tried[0..i], trial.*));
        search.observe(trial.*, null);
    }
    try std.testing.expectEqual(@as(?u32, null), search.next());
}
