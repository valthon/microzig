//! Host tests of an energy scan made of short detections
//! (docs/design/esp-ieee802154.md, "Energy scans in pieces").
const std = @import("std");
const core = @import("portable_core.zig");
const abort = @import("wire/abort.zig");
const assessment = @import("portable_assessment.zig");
const timing = @import("portable_timing.zig");
const Radio = @import("drivers").base.IEEE802154_Radio;

const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const Outcome = error{Aborted}!i8;

const ramp_us = 146;
/// 63 symbols, and the longest last piece: 95 symbols.
const piece_us = 1008;
const longest_last_us = 1520;
const start_us = 10_000;
/// From one piece's end to the next start.
const gap_us = 130;
/// The least time a refused scan needs for a second try: the hold, the ramp
/// and the shortest piece.
const retry_us = 1000 + ramp_us + 128;
const refusal: core.Evidence = .{ .bits = .{ .rx_abort = true }, .rx_reason = abort.ed_coex_reject, .peak = 10 };

const Close = enum { sleep, disable, deinit, park };

const Fixture = struct {
    state: core.State = .{ .installed = true, .phase = .I },
    mac: core.TestMac = .{ .now = start_us },
    /// The scan's end time, from its first start.
    end: u64 = 0,

    fn begin(self: *Fixture, duration: u32) !void {
        self.end = self.mac.now + ramp_us + timing.rounded_symbols_us(duration);
        try equal(core.Reply.ok, try self.dispatch(&.{ .scan = .{ .channel = 11, .duration = duration } }));
        try equal(@as(u32, 1), self.mac.ed_starts);
    }

    fn park(self: *Fixture, cutoff_us: u32) !void {
        if (comptime !core.TestMac.coex_recovery) return error.SkipZigTest;
        _ = try self.state.park(&self.mac, self.mac.now + cutoff_us);
    }

    fn dispatch(self: *Fixture, call: ?*const core.Call) !core.Reply {
        var event: ?Radio.Event = null;
        const reply = self.state.dispatch(&self.mac, call, &event);
        try expect(event == null);
        try self.check();
        return reply;
    }

    /// A masked section that leaves the driver in M leaves a piece running
    /// at PTI LOW, or a hold armed at PTI IDLE.
    fn check(self: *Fixture) !void {
        if (self.state.phase != .M) return;
        const running = self.state.active_producer() != null;
        if (!core.TestMac.coex_recovery) try expect(running);
        try equal(if (running) core.Role.measure else core.Role.scan_hold, self.terminal_role().?);
        try equal(if (running) core.TestMac.Pti.low else .idle, self.mac.pti);
    }

    fn terminal_target(self: *const Fixture) u64 {
        return self.state.timers[@backingInt(core.Timer.terminal)].target;
    }

    /// The arbiter refuses the running piece, `after` its start or before
    /// its end.
    fn latch_refusal(self: *Fixture, after: u64) void {
        self.mac.now = @min(self.mac.ed_started_at + after, self.piece_end());
        self.mac.service = refusal;
    }

    fn refuse(self: *Fixture, after: u64) !void {
        self.latch_refusal(after);
        try self.interrupt();
    }

    fn latch_hold_end(self: *Fixture, late: u64) void {
        self.mac.now = self.terminal_target() + late;
        self.mac.service = .{ .bits = .{ .watchdog = true }, .timer1 = self.mac.armed[@backingInt(core.Timer.terminal)] };
    }

    fn end_hold(self: *Fixture, late: u64) !void {
        self.latch_hold_end(late);
        try self.interrupt();
    }

    fn expect_holding(self: *const Fixture, starts: u32) !void {
        try equal(core.Role.scan_hold, self.terminal_role().?);
        try self.expect_running(starts);
    }

    /// Begin a scan, complete one piece at -90 dBm if asked, and have the
    /// next one refused at its start.
    fn begin_hold(self: *Fixture, duration: u32, completed: bool) !void {
        try self.begin(duration);
        if (completed) try self.finish_piece(-90, gap_us);
        try self.refuse(0);
        try self.expect_holding(@as(u32, 1) + @intFromBool(completed));
    }

    fn close(self: *Fixture, call: Close) !void {
        switch (call) {
            .park => try self.park(5_000),
            .sleep => try equal(core.Reply.ok, try self.dispatch(&.sleep)),
            .disable => try equal(core.Reply.ok, try self.dispatch(&.disable)),
            // The terminal that waits in the queue refuses the rest of it.
            .deinit => try equal(core.Reply{ .failure = error.Busy }, try self.dispatch(&.deinit)),
        }
        // Nothing starts again.
        const starts = self.mac.ed_starts;
        if (call == .park) try self.state.resume_park(&self.mac);
        try equal(starts, self.mac.ed_starts);
    }

    fn terminal_role(self: *const Fixture) ?core.Role {
        return self.state.timers[@backingInt(core.Timer.terminal)].role;
    }

    fn piece_end(self: *const Fixture) u64 {
        return self.mac.ed_started_at + ramp_us + timing.rounded_symbols_us(self.mac.ed_last.?.duration);
    }

    /// Latch the running piece's ED_DONE, serviced `late` after its end.
    fn latch(self: *Fixture, peak: i8, late: u64) void {
        self.mac.now = self.piece_end() + late;
        self.mac.service = .{ .bits = .{ .ed_end = true }, .peak = peak };
    }

    fn interrupt(self: *Fixture) !void {
        self.state.dispatch_interrupt(&self.mac);
        try self.check();
    }

    fn finish_piece(self: *Fixture, peak: i8, late: u64) !void {
        self.latch(peak, late);
        try self.interrupt();
    }

    /// The scan's one terminal, with its credit returned.
    fn expect_terminal(self: *Fixture, expected: Outcome) !void {
        var terminals: u32 = 0;
        var last: Outcome = error.Aborted;
        while (true) {
            var event: ?Radio.Event = null;
            _ = self.state.dispatch(&self.mac, &.{ .poll = .drain }, &event);
            switch (event orelse break) {
                .energy_scan_done => |peak| last = peak,
                .energy_scan_failed => last = error.Aborted,
                .fault => continue,
                else => return error.TestUnexpectedResult,
            }
            terminals += 1;
        }
        try equal(@as(u32, 1), terminals);
        try equal(expected, last);
        try expect(self.state.measurement == null);
        for (self.state.queue.credits) |credit| try equal(@as(?u8, null), credit);
    }

    fn expect_running(self: *const Fixture, starts: u32) !void {
        try equal(core.Phase.M, self.state.phase);
        try equal(starts, self.mac.ed_starts);
        try equal(Radio.State.energy_scan, self.state.logical_state());
        try expect(!self.state.wake);
        try expect(!self.state.queue.backlog());
    }
};

test "scan/pieces_keep_highest_peak" {
    // 3500 us: two full pieces and a last one.
    for (0..3) |strongest| {
        var fixture: Fixture = .{};
        const free = fixture.state.queue.available(false);
        try fixture.begin(3500);
        for (0..3) |piece| {
            try fixture.expect_running(@intCast(piece + 1));
            try equal(@as(?u8, 1), fixture.state.queue.credits[@backingInt(@import("portable_queue.zig").Operation.scan)]);
            // Every piece keeps the scan's channel and threshold.
            try equal(@as(u8, 11), fixture.mac.ed_last.?.channel);
            try equal(fixture.state.settings().threshold, fixture.mac.ed_last.?.threshold);
            try expect(!fixture.mac.ed_last.?.cca);
            try fixture.finish_piece(if (piece == strongest) -40 else -90, gap_us);
        }
        try equal(core.Phase.I, fixture.state.phase);
        try expect(fixture.state.wake);
        try equal(@as(u32, 3), fixture.mac.ed_starts);
        try equal(@as(u32, 0), fixture.mac.stop_count);
        try fixture.expect_terminal(-40);
        try equal(free, fixture.state.queue.available(false));
    }
}

test "scan/pieces_end_on_time" {
    const longest = [_]u32{core.max_scan_us};
    for ([_]u32{ 1521, 3500, 65_535 } ++ (if (core.enhanced) longest else [_]u32{})) |duration| {
        // The service after a piece, from none to past a whole piece.
        for ([_]u64{ 0, gap_us, 274, 400, 1200 }) |late| {
            errdefer std.debug.print("duration {d} late {d}\n", .{ duration, late });
            var fixture: Fixture = .{};
            try fixture.begin(duration);
            var now: u64 = start_us;
            while (fixture.state.phase == .M) {
                const rest = fixture.end - now - ramp_us;
                try expect(rest >= timing.cca_us);
                try equal(now, fixture.mac.ed_started_at);
                const last = rest <= longest_last_us;
                const length = if (last) rest / 16 * 16 else piece_us;
                try equal(length, fixture.mac.ed_last.?.duration);
                // Each piece has its own watchdog.
                try equal(now + ramp_us + length + 320, fixture.state.timers[@backingInt(core.Timer.terminal)].target);
                now += ramp_us + length + late;
                try fixture.finish_piece(-70, late);
                try equal(now, fixture.mac.now);
                if (last) try equal(core.Phase.I, fixture.state.phase);
            }
            try expect(now + ramp_us + timing.cca_us > fixture.end);
            try expect(now <= fixture.end + late);
            try fixture.expect_terminal(-70);
        }
    }
}

test "scan/short_scan_is_one_ed" {
    for ([_]u32{ 1, 112, 128, 1024, 1520 }) |duration| {
        errdefer std.debug.print("duration {d}\n", .{duration});
        var fixture: Fixture = .{};
        try fixture.begin(duration);
        try equal(timing.symbols(duration), timing.symbols(fixture.mac.ed_last.?.duration));
        try fixture.finish_piece(-55, 0);
        try equal(@as(u32, 1), fixture.mac.ed_starts);
        try fixture.expect_terminal(-55);
    }
}

test "scan/restart_from_every_read" {
    const Site = enum { interrupt, service, decision, poll_service, poll_decision };
    for (std.enums.values(Site)) |site| {
        errdefer std.debug.print("site {t}\n", .{site});
        var fixture: Fixture = .{};
        try fixture.begin(4000);
        const arm = fixture.state.arm;
        const generation = fixture.state.timers[@backingInt(core.Timer.terminal)].generation;
        fixture.latch(-60, gap_us);
        if (site == .decision or site == .poll_decision) {
            fixture.mac.decision = fixture.mac.service;
            fixture.mac.service = .{};
        }
        switch (site) {
            .interrupt => try fixture.interrupt(),
            .service, .decision => try equal(core.Reply{ .failure = error.InvalidState }, try fixture.dispatch(&.rssi)),
            .poll_service, .poll_decision => _ = try fixture.dispatch(&.{ .poll = .preserve_fault }),
        }
        // One start for the whole dispatch, with its own identity.
        try fixture.expect_running(2);
        try equal(arm +% 1, fixture.state.arm);
        try expect(fixture.state.timers[@backingInt(core.Timer.terminal)].generation != generation);
        // An ED_DONE of an earlier arm starts none and leaves no level.
        fixture.mac.service = .{ .bits = .{ .ed_end = true }, .peak = 10 };
        fixture.mac.read_arm = arm;
        try fixture.interrupt();
        try fixture.expect_running(2);
        while (fixture.state.phase == .M) try fixture.finish_piece(-80, gap_us);
        try fixture.expect_terminal(-60);
    }
    // No call but Close changes a running scan.
    var fixture: Fixture = .{};
    try fixture.begin(4000);
    const busy: core.Reply = .{ .failure = error.Busy };
    try equal(busy, try fixture.dispatch(&.{ .receive = 11 }));
    try equal(busy, try fixture.dispatch(&.{ .scan = .{ .channel = 11, .duration = 100 } }));
    try equal(busy, try fixture.dispatch(&.cca));
    try equal(core.Reply.ok, try fixture.dispatch(&.{ .setting = .{ .threshold = -50 } }));
    try fixture.finish_piece(-80, gap_us);
    try fixture.expect_running(2);
    try equal(@as(i8, -75), fixture.mac.ed_last.?.threshold);
}

test "scan/late_service_with_watchdog" {
    // The watchdog's compare passes 320 us after the piece.
    for ([_]u32{ 200, 4000 }) |duration| for ([_]u64{ 320, 20_000 }) |late| {
        errdefer std.debug.print("duration {d} late {d}\n", .{ duration, late });
        var fixture: Fixture = .{};
        try fixture.begin(duration);
        fixture.latch(-61, late);
        fixture.mac.service.bits.watchdog = true;
        fixture.mac.service.timer1 = fixture.mac.armed[@backingInt(core.Timer.terminal)];
        try fixture.interrupt();
        const ended = fixture.mac.now + ramp_us + timing.cca_us > fixture.end;
        if (!ended) {
            try fixture.expect_running(2);
            while (fixture.state.phase == .M) try fixture.finish_piece(-90, gap_us);
        } else try equal(@as(u32, 1), fixture.mac.ed_starts);
        try expect(!fixture.state.queue.fault.pending);
        try fixture.expect_terminal(-61);
    };
    // Without a terminal the compare faults, in a later piece too.
    var fixture: Fixture = .{};
    try fixture.begin(4000);
    try fixture.finish_piece(-61, gap_us);
    fixture.mac.now = fixture.piece_end() + 320;
    fixture.mac.service = .{ .bits = .{ .watchdog = true }, .timer1 = fixture.mac.armed[@backingInt(core.Timer.terminal)] };
    try fixture.interrupt();
    try equal(Radio.FaultReason.radio_timeout, fixture.state.queue.fault.reason);
    try fixture.expect_terminal(error.Aborted);
}

test "scan/retiring_stop_goes_on" {
    for ([_]bool{ true, false }) |verified| {
        var fixture: Fixture = .{};
        fixture.mac.verified = verified;
        try fixture.begin(3500);
        const arm = fixture.state.arm;
        fixture.latch(-62, gap_us);
        fixture.mac.service.quiescent = false;
        // The final snapshot of the STOP: its own abort and a stale ED_DONE.
        fixture.mac.final = .{ .bits = .{ .ed_end = true, .rx_abort = true }, .rx_reason = 25, .peak = 10 };
        try fixture.interrupt();
        try equal(@as(u32, 1), fixture.mac.stop_count);
        if (verified) {
            try fixture.expect_running(2);
            try equal(arm +% 1, fixture.state.arm);
            while (fixture.state.phase == .M) try fixture.finish_piece(-90, gap_us);
            try equal(@as(u32, 1), fixture.mac.stop_count);
            try fixture.expect_terminal(-62);
        } else {
            try equal(@as(u32, 1), fixture.mac.ed_starts);
            try equal(core.Phase.D, fixture.state.phase);
            try equal(Radio.FaultReason.radio_timeout, fixture.state.queue.fault.reason);
            try fixture.expect_terminal(error.Aborted);
        }
    }
}

test "scan/late_latch_between_pieces" {
    if (!core.TestMac.coex_recovery) return error.SkipZigTest;
    const late = [_]core.Evidence{
        .{ .bits = .{ .ed_end = true }, .peak = 10 },
        .{ .bits = .{ .rx_abort = true }, .rx_reason = abort.ed_abort },
        .{ .bits = .{ .rx_abort = true }, .rx_reason = abort.ed_stop },
        .{ .bits = .{ .rx_abort = true }, .rx_reason = abort.ed_coex_reject },
    };
    for (late) |evidence| {
        errdefer std.debug.print("reason {d}\n", .{evidence.rx_reason});
        // A refused park leaves the scan Owed between its reads.
        var fixture: Fixture = .{};
        try fixture.begin(3500);
        fixture.latch(-63, gap_us);
        fixture.mac.park_refusals = 5;
        fixture.mac.progress = evidence;
        try std.testing.expectError(error.Busy, fixture.park(500));
        try expect(fixture.mac.progress == null);
        try fixture.check();
        try fixture.expect_running(2);
        while (fixture.state.phase == .M) try fixture.finish_piece(-90, gap_us);
        try fixture.expect_terminal(-63);
    }
    // Any other abort reason still faults.
    var fixture: Fixture = .{};
    try fixture.begin(3500);
    fixture.latch(-63, gap_us);
    fixture.mac.park_refusals = 5;
    fixture.mac.progress = .{ .bits = .{ .rx_abort = true }, .rx_reason = 7 };
    try std.testing.expectError(error.HardwareFault, fixture.park(500));
    try fixture.expect_terminal(error.Aborted);
}

test "scan/close_and_park_between_pieces" {
    // `latched`: ED_DONE is in the snapshot before the STOP. `final`: only
    // the STOP's own final snapshot has it.
    const Seen = enum { running, latched, final };
    const Case = struct { seen: Seen, last: bool = false, duration: u32 = 3500, late: u64 = 0, outcome: Outcome };
    const cases = [_]Case{
        .{ .seen = .running, .outcome = error.Aborted },
        .{ .seen = .latched, .outcome = error.Aborted },
        .{ .seen = .final, .outcome = error.Aborted },
        // `rest` below 128 us makes a full piece the last.
        .{ .seen = .latched, .duration = 2816, .late = 300, .outcome = -64 },
        .{ .seen = .final, .duration = 2816, .late = 300, .outcome = -64 },
        .{ .seen = .running, .last = true, .outcome = error.Aborted },
        .{ .seen = .latched, .last = true, .outcome = -64 },
        .{ .seen = .final, .last = true, .outcome = -64 },
    };
    for (std.enums.values(Close)) |close| {
        if (close == .park and !core.TestMac.coex_recovery) continue;
        for (cases) |case| {
            errdefer std.debug.print("{t} {}\n", .{ close, case });
            var fixture: Fixture = .{};
            try fixture.begin(case.duration);
            try fixture.finish_piece(-90, gap_us);
            if (case.last) try fixture.finish_piece(-91, gap_us);
            const starts = fixture.mac.ed_starts;
            fixture.latch(-64, case.late);
            switch (case.seen) {
                .running => fixture.mac.service = .{},
                .latched => {},
                .final => {
                    fixture.mac.final = fixture.mac.service;
                    fixture.mac.service = .{};
                },
            }
            try fixture.close(close);
            try equal(starts, fixture.mac.ed_starts);
            try equal(@as(u32, @intFromBool(case.seen != .latched)), fixture.mac.stop_count);
            try fixture.expect_terminal(case.outcome);
        }
    }
    if (!core.TestMac.coex_recovery) return;
    // A refused park goes on, with its piece running or just ended.
    for ([_]bool{ false, true }) |latched| {
        var fixture: Fixture = .{};
        try fixture.begin(3500);
        if (latched) fixture.latch(-64, gap_us) else fixture.mac.now += 100;
        fixture.mac.park_refusals = 5;
        try std.testing.expectError(error.Busy, fixture.park(500));
        try fixture.check();
        try fixture.expect_running(if (latched) 2 else 1);
        try equal(@as(u32, 0), fixture.mac.stop_count);
        while (fixture.state.phase == .M) try fixture.finish_piece(-70, gap_us);
        try fixture.expect_terminal(if (latched) -64 else -70);
    }
}

test "coex/scan_refused_piece_retries" {
    if (!core.TestMac.coex_recovery) return error.SkipZigTest;
    // 4000 us: two full pieces and a last one of 1424 us.
    for (0..3) |refused| for ([_]u64{ 0, gap_us, 1100 }) |after| {
        errdefer std.debug.print("piece {d} after {d}\n", .{ refused, after });
        var fixture: Fixture = .{};
        try fixture.begin(4000);
        const levels = [_]i8{ -80, -50, -70, -60 };
        var highest: ?i8 = null;
        var completed: usize = 0;
        var retried = false;
        while (fixture.state.phase == .M) {
            try equal(fixture.end, fixture.state.measurement.?.end);
            const starts = fixture.mac.ed_starts;
            if (completed == refused and !retried) {
                retried = true;
                try fixture.refuse(after);
                const now = fixture.mac.now;
                try equal(@as(u32, 1), fixture.mac.ed_losses);
                if (fixture.end - now < retry_us) {
                    try equal(core.Phase.I, fixture.state.phase);
                    break;
                }
                try fixture.expect_holding(starts);
                try equal(now + 1000, fixture.terminal_target());
                try fixture.end_hold(20);
                // The hold's end starts a piece, or ends the scan when none fits.
                if (fixture.end - fixture.mac.now < ramp_us + timing.cca_us)
                    try equal(core.Phase.I, fixture.state.phase)
                else
                    try fixture.expect_running(starts + 1);
                continue;
            }
            try fixture.finish_piece(levels[completed], gap_us);
            highest = @max(highest orelse levels[completed], levels[completed]);
            completed += 1;
        }
        try expect(retried);
        try expect(fixture.mac.now + retry_us > fixture.end);
        try expect(fixture.mac.now <= fixture.end + gap_us);
        try equal(@as(u32, 0), fixture.mac.stop_count);
        try fixture.expect_terminal(highest.?);
    };
}

test "coex/scan_refused_piece_retries: too little left behind the hold" {
    if (!core.TestMac.coex_recovery) return error.SkipZigTest;
    // The refusal leaves just enough time for another piece, and the compare's
    // service comes too late for it.
    for ([_]u64{ 0, 20, 100 }) |spare| for ([_]u64{ 1, 40, 64 }) |more| {
        var fixture: Fixture = .{};
        try fixture.begin(4000);
        try fixture.finish_piece(-80, gap_us);
        try fixture.finish_piece(-50, gap_us);
        fixture.mac.now = fixture.end - retry_us - spare;
        fixture.mac.service = refusal;
        try fixture.interrupt();
        const refused_at = fixture.mac.now;
        try fixture.expect_holding(3);
        try fixture.end_hold(spare + more);
        try equal(core.Phase.I, fixture.state.phase);
        // The scan keeps the bound without a refusal. Its last terminal does not
        // keep the one with a refusal.
        try expect(fixture.mac.now + ramp_us + 128 > fixture.end);
        try expect(refused_at + retry_us <= fixture.end);
        try fixture.expect_terminal(-50);
    };
}

test "coex/scan_refused_piece_retries: ED_PROC still active" {
    if (!core.TestMac.coex_recovery) return error.SkipZigTest;
    for ([_]bool{ true, false }) |verified| {
        var fixture: Fixture = .{};
        fixture.mac.verified = verified;
        try fixture.begin(6000);
        try fixture.finish_piece(-62, gap_us);
        fixture.latch_refusal(gap_us);
        fixture.mac.service.quiescent = false;
        fixture.mac.final = .{ .bits = .{ .ed_end = true, .rx_abort = true }, .rx_reason = abort.ed_stop, .peak = 10 };
        fixture.mac.after_stop_us = 40;
        fixture.mac.after_final_us = 7;
        try fixture.interrupt();
        try equal(@as(u32, 1), fixture.mac.stop_count);
        try equal(@as(u32, 1), fixture.mac.ed_losses);
        if (verified) {
            // The hold starts after the verified STOP.
            try fixture.expect_holding(2);
            try equal(fixture.mac.ed_started_at + gap_us + 47 + 1000, fixture.terminal_target());
            try fixture.end_hold(0);
            try fixture.expect_running(3);
            while (fixture.state.phase == .M) try fixture.finish_piece(-90, gap_us);
            try equal(@as(u32, 1), fixture.mac.stop_count);
            try fixture.expect_terminal(-62);
        } else {
            try equal(core.Phase.D, fixture.state.phase);
            try equal(Radio.FaultReason.radio_timeout, fixture.state.queue.fault.reason);
            try fixture.expect_terminal(error.Aborted);
        }
    }
}

test "coex/scan_refused_piece_retries: events during the hold" {
    if (!core.TestMac.coex_recovery) return error.SkipZigTest;
    // Late latches of the refused piece, and a stale compare.
    for ([_]core.Evidence{
        .{ .bits = .{ .ed_end = true }, .peak = 10 },
        .{ .bits = .{ .rx_abort = true }, .rx_reason = abort.ed_abort },
        .{ .bits = .{ .rx_abort = true }, .rx_reason = abort.ed_stop },
        refusal,
        .{ .bits = .{ .watchdog = true } },
    }) |late| {
        errdefer std.debug.print("late {}\n", .{late});
        var fixture: Fixture = .{};
        try fixture.begin_hold(6000, true);
        const target = fixture.terminal_target();
        const generation = fixture.mac.armed[@backingInt(core.Timer.terminal)];
        fixture.mac.now += 500;
        fixture.mac.service = late;
        fixture.mac.service.timer1 = generation -% 1;
        try fixture.interrupt();
        try fixture.expect_holding(2);
        try equal(target, fixture.terminal_target());
        try equal(generation, fixture.mac.armed[@backingInt(core.Timer.terminal)]);
        try equal(@as(u32, 1), fixture.mac.ed_losses);
        // No call but Close changes the hold.
        try equal(core.Reply{ .failure = error.Busy }, try fixture.dispatch(&.{ .receive = 11 }));
        try equal(core.Reply{ .failure = error.InvalidState }, try fixture.dispatch(&.rssi));
        try equal(target, fixture.terminal_target());
        try fixture.end_hold(0);
        try fixture.expect_running(3);
        while (fixture.state.phase == .M) try fixture.finish_piece(-91, gap_us);
        try fixture.expect_terminal(-90);
    }
    // A compare served late starts the next piece and never faults, also
    // when only the clock shows it and a call serves it.
    for ([_]u64{ 0, 400, 5000 }) |late| for ([_]bool{ false, true }) |by_call| {
        errdefer std.debug.print("late {d} by call {}\n", .{ late, by_call });
        var fixture: Fixture = .{};
        try fixture.begin_hold(6000, true);
        fixture.latch_hold_end(late);
        if (by_call) {
            fixture.mac.service = .{};
            try equal(core.Reply{ .failure = error.InvalidState }, try fixture.dispatch(&.rssi));
        } else try fixture.interrupt();
        try expect(!fixture.state.queue.fault.pending);
        if (fixture.end > fixture.mac.now + ramp_us + timing.cca_us) try fixture.expect_running(3);
        while (fixture.state.phase == .M) try fixture.finish_piece(-91, gap_us);
        try fixture.expect_terminal(-90);
    };
    // A fault retires the hold and ends the scan once.
    for ([_]bool{ false, true }) |clock| {
        var fixture: Fixture = .{};
        try fixture.begin_hold(6000, true);
        if (clock) fixture.mac.clock_injection = .snapshot else fixture.mac.service.failure = .producer_revocation;
        try fixture.interrupt();
        try equal(core.Phase.D, fixture.state.phase);
        try equal(@as(?core.Role, null), fixture.terminal_role());
        try equal(@as(u32, 2), fixture.mac.ed_starts);
        try fixture.expect_terminal(error.Aborted);
    }
    // The clock fails at the hold's own sample.
    var fixture: Fixture = .{};
    try fixture.begin(6000);
    fixture.latch_refusal(gap_us);
    fixture.mac.clock_reads_left = 0;
    try fixture.interrupt();
    try equal(core.Phase.D, fixture.state.phase);
    try equal(Radio.FaultReason.clock_stalled, fixture.state.queue.fault.reason);
    try fixture.expect_terminal(error.Aborted);
}

test "coex/scan_refused_piece_retries: Close and park" {
    if (!core.TestMac.coex_recovery) return error.SkipZigTest;
    for (std.enums.values(Close)) |call| {
        errdefer std.debug.print("{t}\n", .{call});
        // During the hold, with its compare latched or not: no STOP.
        for ([_]bool{ false, true }) |due| {
            var fixture: Fixture = .{};
            try fixture.begin_hold(6000, true);
            if (due) fixture.latch_hold_end(3) else fixture.mac.now += 300;
            try fixture.close(call);
            try equal(@as(u32, 0), fixture.mac.stop_count);
            try equal(@as(u32, 0), fixture.mac.final_reads);
            try equal(@as(u32, 2), fixture.mac.ed_starts);
            try equal(core.TestMac.Pti.idle, fixture.mac.pti);
            try expect(fixture.terminal_role() != .scan_hold);
            try fixture.expect_terminal(error.Aborted);
        }
        // With the refusal latched before the call, or found by its STOP.
        const Case = struct { duration: u32, completed: bool, outcome: Outcome };
        for ([_]Case{
            .{ .duration = 6000, .completed = true, .outcome = error.Aborted },
            .{ .duration = 6000, .completed = false, .outcome = error.Aborted },
            // The second piece starts with 1062 us left.
            .{ .duration = 2200, .completed = true, .outcome = -90 },
            .{ .duration = 1024, .completed = false, .outcome = error.Aborted },
        }) |case| for ([_]bool{ false, true }) |final| {
            errdefer std.debug.print("{} final {}\n", .{ case, final });
            var fixture: Fixture = .{};
            try fixture.begin(case.duration);
            if (case.completed) try fixture.finish_piece(-90, gap_us);
            const starts = fixture.mac.ed_starts;
            fixture.latch_refusal(gap_us);
            if (final) {
                fixture.mac.final = fixture.mac.service;
                fixture.mac.service = .{};
            }
            try fixture.close(call);
            try equal(@as(u32, @intFromBool(final)), fixture.mac.stop_count);
            try equal(starts, fixture.mac.ed_starts);
            try equal(@as(u32, 1), fixture.mac.ed_losses);
            try fixture.expect_terminal(case.outcome);
        };
    }
}

test "coex/scan_refused_piece_retries: refused park" {
    if (!core.TestMac.coex_recovery) return error.SkipZigTest;
    const Case = enum { holding, due, own_refusal, own_refusal_stop };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("{t}\n", .{case});
        var fixture: Fixture = .{};
        fixture.mac.park_refusals = 5;
        switch (case) {
            .holding, .due => {
                try fixture.begin_hold(8000, true);
                if (case == .due) fixture.latch_hold_end(0) else fixture.mac.now += 100;
            },
            .own_refusal, .own_refusal_stop => {
                try fixture.begin(8000);
                try fixture.finish_piece(-90, gap_us);
                fixture.latch_refusal(gap_us);
                fixture.mac.service.quiescent = case == .own_refusal;
            },
        }
        const target = fixture.terminal_target();
        try std.testing.expectError(error.Busy, fixture.park(500));
        try fixture.check();
        if (case == .holding) {
            // The hold goes on to its own compare.
            try fixture.expect_holding(2);
            try equal(target, fixture.terminal_target());
            try fixture.end_hold(0);
        }
        // A refusal that the park settled leaves no hold.
        try fixture.expect_running(3);
        try equal(@as(u32, @intFromBool(case == .own_refusal_stop)), fixture.mac.stop_count);
        try equal(@as(u32, 1), fixture.mac.ed_losses);
        while (fixture.state.phase == .M) try fixture.finish_piece(-91, gap_us);
        try fixture.expect_terminal(-90);
    }
}

test "coex/scan_all_refused_aborts" {
    if (!core.TestMac.coex_recovery) return error.SkipZigTest;
    // The arbiter refuses every piece: at most one start for each hold.
    for ([_]u64{ 0, gap_us, 1100 }) |after| {
        var fixture: Fixture = .{};
        try fixture.begin(20_000);
        while (fixture.state.phase == .M) {
            if (fixture.terminal_role() == .scan_hold) try fixture.end_hold(20) else try fixture.refuse(after);
        }
        try equal(fixture.mac.ed_starts, fixture.mac.ed_losses);
        try expect(fixture.mac.ed_starts <= 20_000 / 1000 + 1);
        try expect(fixture.mac.now + retry_us > fixture.end);
        try expect(fixture.mac.now <= fixture.end);
        try fixture.expect_terminal(error.Aborted);
    }
    // The shortest scans that try again, by when the refusal comes.
    const Case = struct { duration: u32, after: u64, again: bool };
    for ([_]Case{
        .{ .duration = 1120, .after = 0, .again = false },
        .{ .duration = 1136, .after = 0, .again = true },
        .{ .duration = 1136, .after = 9, .again = false },
        .{ .duration = 1504, .after = 0, .again = true },
        .{ .duration = 1504, .after = gap_us, .again = true },
        .{ .duration = 1504, .after = 400, .again = false },
    }) |case| {
        errdefer std.debug.print("{}\n", .{case});
        var fixture: Fixture = .{};
        try fixture.begin(case.duration);
        try fixture.refuse(case.after);
        if (case.again) {
            try fixture.expect_holding(1);
            try fixture.end_hold(0);
            try fixture.expect_running(2);
            try fixture.finish_piece(-77, gap_us);
        }
        try fixture.expect_terminal(if (case.again) -77 else error.Aborted);
    }
    // Standalone CCA does not try again.
    var fixture: Fixture = .{};
    try equal(core.Reply.ok, try fixture.dispatch(&.cca));
    try fixture.refuse(0);
    try equal(core.Phase.I, fixture.state.phase);
    try equal(@as(u32, 1), fixture.mac.ed_losses);
    var event: ?Radio.Event = null;
    _ = fixture.state.dispatch(&fixture.mac, &.{ .poll = .drain }, &event);
    try std.testing.expectError(error.Aborted, event.?.cca_done);
}

test "scan/clock_fault_between_pieces" {
    // The clock fails at the restart, before or inside its actions, or with
    // the snapshot that holds ED_DONE.
    const Site = enum { restart, start_batch, snapshot };
    for (std.enums.values(Site)) |site| for ([_]bool{ false, true }) |last| {
        errdefer std.debug.print("{t} last {}\n", .{ site, last });
        var fixture: Fixture = .{};
        try fixture.begin(if (last) 1000 else 3500);
        fixture.latch(-65, gap_us);
        switch (site) {
            .restart => fixture.mac.clock_reads_left = 0,
            .start_batch => fixture.mac.clock_injection = .timer_arm,
            .snapshot => fixture.mac.clock_injection = .snapshot,
        }
        try fixture.interrupt();
        try equal(@as(u32, 1), fixture.mac.ed_starts);
        try fixture.expect_terminal(if (last) -65 else error.Aborted);
        if (last and site != .snapshot) continue;
        try equal(core.Phase.D, fixture.state.phase);
    };
}

test "scan/window_waits_for_scan" {
    if (!core.enhanced) return error.SkipZigTest;
    var fixture: Fixture = .{};
    fixture.state.extension().timed.offered = true;
    fixture.state.generations[0].idle = false;
    try fixture.begin(3500);
    const window: core.Call = .{ .receive_at = .{ .channel = 15, .start = start_us + 2000, .duration = 50_000 } };
    try equal(core.Reply.ok, try fixture.dispatch(&window));
    // The window falls due in the second piece, and between it and the third.
    fixture.mac.now = start_us + 1900;
    try fixture.finish_piece(-90, gap_us);
    while (fixture.state.phase == .M) {
        try equal(@as(u32, 0), fixture.mac.rx_starts);
        try fixture.finish_piece(-66, gap_us);
    }
    try equal(@as(u32, 3), fixture.mac.ed_starts);
    try expect(fixture.state.window_arm());
    try equal(@as(?u8, 15), fixture.mac.last_rx_channel);
    try fixture.expect_terminal(-66);
}

test "scan/sample_mode_written" {
    const Register = struct {
        const Fields = struct { CCA_ED_THRESHOLD: u8, CCA_MODE: u2, ED_SAMPLE_MODE: u2, DIS_ED_POWER_SEL: u1 };
        fields: *Fields,

        pub fn modify(self: @This(), changes: anytype) void {
            inline for (@typeInfo(@TypeOf(changes)).@"struct".field_names) |name|
                @field(self.fields, name) = @field(changes, name);
        }
    };
    // Energy detection, CCA and CCA before a TX share this write.
    for (0..4) |before| {
        var fields: Register.Fields = .{
            .CCA_ED_THRESHOLD = 0xff,
            .CCA_MODE = 3,
            .ED_SAMPLE_MODE = @intCast(before),
            .DIS_ED_POWER_SEL = 1,
        };
        assessment.configure(Register{ .fields = &fields }, -75, .energy);
        try equal(Register.Fields{
            .CCA_ED_THRESHOLD = 0xb5,
            .CCA_MODE = 1,
            .ED_SAMPLE_MODE = 0,
            .DIS_ED_POWER_SEL = 0,
        }, fields);
    }
}

test "scan/entropy_arm_is_one_ed" {
    if (!core.entropy_enabled) return error.SkipZigTest;
    const duration = @import("portable_entropy.zig").duration_us;
    comptime std.debug.assert(duration > longest_last_us);
    var fixture: Fixture = .{};
    try equal(core.Reply.ok, try fixture.dispatch(&.{ .scan = .{ .channel = 11, .duration = duration, .entropy = true } }));
    try equal(duration, fixture.mac.ed_last.?.duration);
    try fixture.finish_piece(-60, 0);
    try equal(@as(u32, 1), fixture.mac.ed_starts);
    try equal(core.Phase.I, fixture.state.phase);
    try equal(.complete, fixture.state.take_entropy_end().?);
}
