//! Host tests of the first-fault record (docs/design/esp-ieee802154.md,
//! First-fault record), on the reducer's `TestMac` fixture.
const std = @import("std");
const Radio = @import("drivers").base.IEEE802154_Radio;
const core = @import("portable_core.zig");
const record = core.fault_record;
const Operation = @import("portable_queue.zig").Operation;
const enhanced_mac = @import("portable_enhanced.zig");

const t = std.testing;
const State = core.State;
const TestMac = core.TestMac;
const Evidence = core.Evidence;
const Reply = core.Reply;
const Call = core.Call;
const Record = record.Record;
const FaultSite = record.FaultSite;
const parking = TestMac.coex_recovery;

const channel = 15;
/// Data frame, ACK requested, PAN 0x1234 to short 1, sequence 7.
const acked = [_]u8{ 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q' };
/// The same frame without an ACK request.
const unacked = [_]u8{ 0x41, 0x88, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q' };
/// The ACK-requesting frame to another PAN: the filter does not deliver it.
const foreign = [_]u8{ 0x61, 0x88, 7, 0x99, 0x99, 1, 0, 3, 0, 'Q' };
/// Frame version 2 with an ACK request: an enhanced ACK is owed.
const enhanced_acked = [_]u8{ 0x61, 0xa8, 7, 0x34, 0x12, 1, 0, 3, 0, 'Q' };
/// TX frames, sequence 9: without and with an ACK request.
const tx_plain = [_]u8{ 1, 8, 9, 0x34, 0x12, 1, 0 };
const tx_acked = [_]u8{ 0x21, 8, 9, 0x34, 0x12, 1, 0 };
/// A secured TX frame, sequence 9, whose counter the driver assigns.
const tx_secured = [_]u8{ 0x49, 0xa8, 9, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 0, 0, 0, 0, 1, 7, 0, 0, 0, 0 };
/// `Origin` code of a receive window's data context.
const window_origin: u8 = 3;

fn opt_in() !void {
    if (!record.enabled) return error.SkipZigTest;
}

const Bench = struct {
    state: State = .{ .installed = true, .phase = .I },
    mac: TestMac = .{ .now = 1000 },
    event: ?Radio.Event = null,

    fn call(self: *Bench, input: Call) Reply {
        return self.state.dispatch(&self.mac, &input, &self.event);
    }

    /// One interrupt that services `evidence`.
    fn service(self: *Bench, evidence: Evidence) void {
        self.mac.service = evidence;
        self.state.dispatch_interrupt(&self.mac);
        self.mac.service = .{};
    }

    fn receive(self: *Bench) !void {
        self.state.generations[0] = .{ .idle = false, .filter = .{ .pan = 0x1234, .short = 1 } };
        try t.expectEqual(Reply.ok, self.call(.{ .receive = channel }));
    }

    fn rx_dma(self: *Bench, frame: []const u8) void {
        self.state.rx_dma[0] = @intCast(frame.len + Radio.fcs_len);
        @memcpy(self.state.rx_dma[1..][0..frame.len], frame);
        self.state.rx_dma[frame.len + 1] = 0xbd;
        self.state.rx_dma[frame.len + 2] = 81;
    }

    /// Receive `frame` with an own ACK owed: the radio is in A.
    fn owe_ack(self: *Bench) !void {
        try self.receive();
        self.rx_dma(&acked);
        self.service(.{ .bits = .{ .rx_end = true } });
        try t.expectEqual(core.Phase.A, self.state.phase);
    }

    fn transmit(self: *Bench, bytes: []const u8, cca: bool) !void {
        const len = try self.state.stage_tx(bytes);
        try t.expectEqual(Reply.ok, self.call(.{ .tx = .{ .len = len, .channel = channel, .cca = cca, .max_backoffs = 0, .retries = 0 } }));
    }

    /// An ACK-requesting TX that reached its ACK wait.
    fn wait_for_ack(self: *Bench) !void {
        try self.transmit(&tx_acked, false);
        self.service(.{ .bits = .{ .tx_end = true } });
        try t.expectEqual(core.Phase.W, self.state.phase);
    }

    /// Queue a timed TX far enough ahead that it waits in Q.
    fn queue(self: *Bench, bytes: []const u8, cca: bool) !void {
        try self.transmit_at(bytes, cca, self.mac.now + 50_000);
        try t.expect(self.state.extension().timed.queued != null);
    }

    fn transmit_at(self: *Bench, bytes: []const u8, cca: bool, at: u64) !void {
        const extension = self.state.extension();
        extension.timed.offered = true;
        var request: core.Tx = .{ .len = try self.state.stage_tx(bytes), .channel = channel, .cca = cca, .max_backoffs = 0, .retries = 0, .timed = at };
        if (bytes[0] & 8 != 0) {
            try extension.security.keys.install(&.{ .index = 1, .previous = @splat(1), .current = @splat(2), .next = @splat(3), .frame_counter = 9 });
            var frame = tx_secured;
            request.security = try enhanced_mac.codec.keys.TxPlan.prepare(&frame, .assign_counter);
        }
        try t.expectEqual(Reply.ok, self.call(.{ .tx = request }));
    }

    /// Serve the queued TX's far stage, which runs its launch stage.
    fn launch(self: *Bench) void {
        self.mac.now = self.mac.deadline.?;
        self.service(.{});
    }

    /// Open a receive window that is due at once.
    fn open_window(self: *Bench) Reply {
        self.state.extension().timed.offered = true;
        return self.call(.{ .receive_at = .{ .channel = channel, .start = self.mac.now, .duration = 100_000 } });
    }

    fn poll(self: *Bench) ?Radio.Event {
        _ = self.call(.{ .poll = .drain });
        return self.event;
    }

    fn take(self: *Bench) !Record {
        return self.state.take_fault_record().record orelse error.NoRecord;
    }

    /// Take the record and check its site and reason.
    fn expect(self: *Bench, site: FaultSite, reason: Radio.FaultReason) !Record {
        const taken = try self.take();
        try t.expectEqual(site, taken.site);
        try t.expectEqual(reason, taken.fault_reason().?);
        return taken;
    }
};

fn expect_header(expected: []const u8, header: [3]u8) !void {
    try t.expectEqualSlices(u8, expected[0..3], &header);
}

fn expect_no_stop(taken: Record) !void {
    try t.expectEqual(@as(?core.Stop, null), taken.stop());
    try t.expectEqual(record.StopFlags{}, taken.stop_flags);
    try t.expectEqual(@as(u64, 0), taken.stop_target);
}

fn expect_no_check(taken: Record) !void {
    try t.expectEqual(@as(u64, 0), taken.check_target);
    try t.expectEqual(@as(u8, 0), taken.check_role);
}

test "fault_record/data_unfinished" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&acked);
    bench.service(.{ .bits = .{ .our_ack = true } });
    const taken = try bench.expect(.data_unfinished, .producer_revocation);
    try t.expectEqual(record.Context.live, taken.rx.context);
    try t.expectEqual(@as(u8, channel), taken.rx.channel);
    // The DMA holds no proven frame: its bytes are marked unproven.
    try t.expectEqual(record.HeaderSource.rx_dma_unproven, taken.rx.header_source);
    try t.expectEqual(core.Phase.R, taken.capture_phase().?);
    try t.expectEqual(core.Phase.R, taken.settlement_entry_phase().?);
    try t.expectEqual(record.Origin.interrupt, taken.origin);
    try expect_no_check(taken);
}

test "fault_record/data_undelivered releases the data context first" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&foreign);
    bench.service(.{ .bits = .{ .rx_end = true, .our_ack = true } });
    const taken = try bench.expect(.data_undelivered, .producer_revocation);
    try t.expectEqual(record.Context.ended, taken.rx.context);
    try t.expectEqual(taken.arm, taken.rx.arm);
    try t.expectEqual(@as(u8, channel), taken.rx.channel);
    try t.expectEqual(record.HeaderSource.rx_dma_after_end, taken.rx.header_source);
    try t.expectEqual(@as(u8, foreign.len), taken.rx.length);
    try expect_header(&foreign, taken.rx.header);
    try t.expect(taken.rx.flags.end_seen and taken.rx.flags.end_complete);
    try t.expectEqual(@as(?u8, 7), taken.rx_header().sequence);
}

test "fault_record/data_deliverable_abort" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&acked);
    bench.service(.{ .bits = .{ .rx_end = true, .rx_abort = true }, .rx_reason = 10 });
    const taken = try bench.expect(.data_deliverable_abort, .producer_revocation);
    try t.expectEqual(record.Context.live, taken.rx.context);
    try t.expectEqual(record.HeaderSource.rx_dma_after_end, taken.rx.header_source);
    try expect_header(&acked, taken.rx.header);
    try t.expectEqual(@as(u8, 10), taken.rx_reason);
}

test "fault_record/data_unowed_ack publishes the frame first" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&unacked);
    bench.service(.{ .bits = .{ .rx_end = true, .our_ack = true } });
    const taken = try bench.expect(.data_unowed_ack, .producer_revocation);
    try t.expectEqual(record.Context.ended, taken.rx.context);
    try t.expectEqual(taken.arm, taken.rx.arm);
    try t.expectEqual(@as(u8, channel), taken.rx.channel);
    try t.expectEqual(record.HeaderSource.saved, taken.rx.header_source);
    try t.expect(taken.rx.flags.saved);
    try expect_header(&unacked, taken.rx.header);
}

test "fault_record/ack_stop_unlaunched" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&enhanced_acked);
    bench.mac.final = .{ .bits = .{ .rx_end = true, .rx_abort = true, .our_ack = true }, .rx_reason = 17 };
    _ = bench.call(.sleep);
    const taken = try bench.expect(.ack_stop_unlaunched, .producer_revocation);
    try t.expectEqual(core.Settlement.stopped, taken.settlement_mode().?);
    try t.expectEqual(core.Read.final, taken.read_kind().?);
    try t.expectEqual(record.Origin.call(.sleep), taken.origin);
    try t.expectEqual(core.Stop.rx, taken.stop().?);
    try t.expect(taken.stop_flags.issued and taken.stop_flags.wait_finished and taken.stop_flags.inactive_verified);
}

test "fault_record/enhanced_ack_dma_busy" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.state.own_ack_dma_live = true;
    bench.rx_dma(&enhanced_acked);
    bench.service(.{ .bits = .{ .rx_end = true } });
    _ = try bench.expect(.enhanced_ack_dma_busy, .producer_revocation);
}

test "fault_record/own_ack_abort" {
    try opt_in();
    var bench: Bench = .{};
    try bench.owe_ack();
    bench.service(.{ .bits = .{ .rx_abort = true }, .rx_reason = 20 });
    const taken = try bench.expect(.own_ack_abort, .producer_revocation);
    try t.expectEqual(core.Phase.A, taken.capture_phase().?);
    try t.expect(taken.rx.flags.saved);
}

test "fault_record/peer_slot_unavailable" {
    try opt_in();
    var bench: Bench = .{};
    bench.state.queue.slots[17] = .quarantined;
    bench.state.queue.slots[18] = .quarantined;
    const len = try bench.state.stage_tx(&tx_acked);
    _ = bench.call(.{ .tx = .{ .len = len, .channel = channel, .cca = false, .max_backoffs = 0, .retries = 0 } });
    const taken = try bench.expect(.peer_slot_unavailable, .event_reservation);
    try t.expectEqual(record.Origin.call(.tx), taken.origin);
    try t.expectEqual(record.Context.live, taken.tx.context);
    try t.expectEqual(@as(u8, channel), taken.tx.channel);
    try expect_header(&tx_acked, taken.tx.header);
}

test "fault_record/sender_abort" {
    try opt_in();
    var bench: Bench = .{};
    try bench.transmit(&tx_plain, false);
    bench.service(.{ .bits = .{ .tx_abort = true }, .tx_reason = 20 });
    const taken = try bench.expect(.sender_abort, .producer_revocation);
    try t.expectEqual(record.Context.live, taken.tx.context);
    try t.expectEqual(core.Phase.T, taken.capture_phase().?);
    try t.expectEqual(@as(u8, tx_plain.len), taken.tx.length);
    try expect_header(&tx_plain, taken.tx.header);
    try t.expectEqual(@as(?u8, 9), taken.tx_header().sequence);
    try t.expectEqual(@as(u8, channel), taken.channel);
    try t.expectEqual(@as(u8, 20), taken.tx_reason);
}

test "fault_record/cca_conflict" {
    try opt_in();
    var bench: Bench = .{};
    try bench.transmit(&tx_plain, true);
    try t.expectEqual(core.Phase.C, bench.state.phase);
    bench.service(.{ .bits = .{ .tx_abort = true, .tx_sfd = true }, .tx_reason = 25 });
    const taken = try bench.expect(.cca_conflict, .producer_revocation);
    try t.expectEqual(core.Phase.C, taken.settlement_entry_phase().?);
    try t.expectEqual(@as(u8, 1), taken.tx.attempts);
}

test "fault_record/peer_ack_outside_wait" {
    try opt_in();
    var bench: Bench = .{};
    try bench.transmit(&tx_plain, false);
    bench.service(.{ .bits = .{ .peer_ack = true } });
    _ = try bench.expect(.peer_ack_outside_wait, .producer_revocation);
}

test "fault_record/peer_abort" {
    try opt_in();
    var bench: Bench = .{};
    try bench.wait_for_ack();
    bench.service(.{ .bits = .{ .tx_abort = true }, .tx_reason = 20 });
    const taken = try bench.expect(.peer_abort, .producer_revocation);
    try t.expectEqual(core.Phase.W, taken.capture_phase().?);
    try t.expectEqual(@as(u8, 1), taken.tx.attempts);
    try t.expect(taken.tx.flags.ack_requested and taken.tx.flags.started);
}

test "fault_record/peer_active_unknown_after_ack finishes the TX first" {
    try opt_in();
    var bench: Bench = .{};
    try bench.wait_for_ack();
    const slot = bench.state.tx.?.peer_slot.?;
    @memcpy(bench.state.queue.bytes(slot)[0..6], &[_]u8{ 0x85, 0x02, 0, 9, 0xbd, 81 });
    bench.service(.{ .bits = .{ .peer_ack = true }, .peer_active = null });
    const taken = try bench.expect(.peer_active_unknown_after_ack, .producer_revocation);
    try t.expectEqual(record.Context.ended, taken.tx.context);
    try t.expectEqual(taken.arm, taken.tx.arm);
    try t.expectEqual(Radio.TxStatus.acked, taken.tx_status().?);
    try t.expectEqual(@as(u8, channel), taken.tx.channel);
    try t.expectEqual(@as(u8, 1), taken.tx.attempts);
    try expect_header(&tx_acked, taken.tx.header);
}

test "fault_record/peer_active_unknown" {
    try opt_in();
    var bench: Bench = .{};
    try bench.wait_for_ack();
    bench.service(.{ .bits = .{ .peer_ack = true }, .peer_active = null });
    const taken = try bench.expect(.peer_active_unknown, .producer_revocation);
    try t.expectEqual(record.Context.live, taken.tx.context);
}

test "fault_record/measurement_abort" {
    try opt_in();
    var bench: Bench = .{};
    try t.expectEqual(Reply.ok, bench.call(.{ .scan = .{ .channel = 13, .duration = 200 } }));
    bench.service(.{ .bits = .{ .rx_abort = true }, .rx_reason = 20 });
    const taken = try bench.expect(.measurement_abort, .producer_revocation);
    try t.expectEqual(record.Context.live, taken.measurement.context);
    try t.expectEqual(@as(u8, 13), taken.measurement.channel);
    try t.expectEqual(@as(u8, 13), taken.channel);
    try t.expectEqual(Operation.scan, taken.measurement_operation().?);
}

test "fault_record/snapshot_failure" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .failure = .missing_capture });
    _ = try bench.expect(.snapshot_failure, .missing_capture);
}

test "fault_record/clock sites by where the fault is published" {
    try opt_in();
    // The settled snapshot's own clock read.
    {
        var bench: Bench = .{};
        try bench.receive();
        bench.mac.clock_injection = .snapshot;
        bench.state.dispatch_interrupt(&bench.mac);
        const taken = try bench.expect(.clock_in_settlement, .clock_stalled);
        try t.expect(taken.flags.in_settlement);
    }
    // The TIMER1 STOP arm of a handoff, published by its final settlement.
    {
        var bench: Bench = .{};
        try bench.receive();
        bench.mac.clock_injection = .timer_arm;
        _ = bench.call(.sleep);
        const taken = try bench.expect(.clock_in_settlement, .clock_stalled);
        try t.expectEqual(core.Read.final, taken.read_kind().?);
        try t.expectEqual(core.Stop.rx, taken.stop().?);
        try t.expect(taken.stop_flags.issued);
    }
    // Published in I and in D, outside any settlement.
    for ([_]core.Phase{ .I, .D }) |phase| {
        var bench: Bench = .{ .state = .{ .installed = true, .phase = phase } };
        bench.mac.latch_clock_fault();
        _ = bench.call(.state);
        const taken = try bench.expect(.clock_publication, .clock_stalled);
        try t.expectEqual(phase, taken.capture_phase().?);
        try t.expect(!taken.flags.in_settlement);
        try t.expectEqual(record.Origin.call(.state), taken.origin);
    }
    // An evidence failure with no latched fault.
    {
        var bench: Bench = .{};
        try bench.receive();
        bench.service(.{ .failure = .clock_stalled });
        _ = try bench.expect(.snapshot_failure, .clock_stalled);
    }
}

test "fault_record/retiring_abort" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&unacked);
    bench.mac.final = .{ .bits = .{ .rx_abort = true }, .rx_reason = 10 };
    bench.service(.{ .bits = .{ .rx_end = true }, .quiescent = false });
    const taken = try bench.expect(.retiring_abort, .producer_revocation);
    try t.expectEqual(core.Stop.rx, taken.retiring_stop().?);
    try t.expectEqual(core.Close.retire, taken.settlement_close().?);
    try t.expectEqual(record.Context.ended, taken.rx.context);
    try expect_header(&unacked, taken.rx.header);
}

test "fault_record/wrong_tx_source" {
    try opt_in();
    if (!parking) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .bits = .{ .tx_abort = true }, .tx_reason = 7 });
    _ = try bench.expect(.wrong_tx_source, .producer_revocation);
}

test "fault_record/stop_unverified in M keeps the ended measurement" {
    try opt_in();
    var bench: Bench = .{};
    bench.mac.verified = false;
    try t.expectEqual(Reply.ok, bench.call(.{ .scan = .{ .channel = 13, .duration = 200 } }));
    const now = bench.mac.now;
    try t.expectEqual(Reply{ .failure = error.HardwareFault }, bench.call(.disable));
    const taken = try bench.expect(.stop_unverified, .radio_timeout);
    // The final block finished the measurement before the deferred fault.
    try t.expectEqual(core.Phase.I, taken.capture_phase().?);
    try t.expectEqual(core.Phase.M, taken.settlement_entry_phase().?);
    try t.expectEqual(core.Settlement.uncertain, taken.settlement_mode().?);
    try t.expectEqual(record.Context.ended, taken.measurement.context);
    try t.expectEqual(@as(u8, 13), taken.measurement.channel);
    try t.expectEqual(Operation.scan, taken.measurement_operation().?);
    try t.expectEqual(taken.arm, taken.measurement.arm);
    // STOP part: an unverified, unguarded STOP judged at its TIMER1 compare.
    try t.expectEqual(core.Stop.scan, taken.stop().?);
    try t.expect(taken.stop_flags.issued and !taken.stop_flags.guarded and taken.stop_flags.wait_finished);
    try t.expect(!taken.stop_flags.inactive_verified and !taken.stop_flags.command_late and taken.stop_flags.within_cutoff);
    try t.expect(taken.stop_flags.failed());
    try t.expectEqual(now + 10_000, taken.stop_target);
    try t.expectEqual(taken.stop_target, taken.check_target);
    try t.expectEqual(core.Role.stop, Record.role(taken.check_role).?);
}

test "fault_record/stop_unverified in W keeps the TX the final block finished" {
    try opt_in();
    var bench: Bench = .{};
    try bench.wait_for_ack();
    bench.mac.verified = false;
    _ = bench.call(.sleep);
    const taken = try bench.expect(.stop_unverified, .radio_timeout);
    try t.expectEqual(core.Phase.W, taken.settlement_entry_phase().?);
    try t.expectEqual(record.Context.ended, taken.tx.context);
    try t.expectEqual(Radio.TxStatus.no_ack, taken.tx_status().?);
    try t.expectEqual(taken.arm, taken.tx.arm);
    try t.expectEqual(@as(u8, channel), taken.tx.channel);
    try t.expectEqual(@as(u8, 1), taken.tx.attempts);
    try expect_header(&tx_acked, taken.tx.header);
    try t.expectEqual(core.Stop.peer, taken.stop().?);
}

test "fault_record/successor_during_ack_retirement" {
    try opt_in();
    var bench: Bench = .{};
    try bench.owe_ack();
    bench.mac.final = .{ .bits = .{ .rx_sfd = true } };
    bench.service(.{ .bits = .{ .our_ack = true }, .quiescent = false });
    const taken = try bench.expect(.successor_during_ack_retirement, .radio_timeout);
    try t.expectEqual(core.Settlement.stopped, taken.settlement_mode().?);
    try t.expectEqual(core.Stop.own_ack, taken.retiring_stop().?);
    // A verified STOP: the check is the TIMER1 compare the settlement saw.
    try t.expectEqual(taken.terminal_target, taken.check_target);
    try t.expectEqual(taken.terminal_role, taken.check_role);
    try t.expectEqual(core.Role.stop, Record.role(taken.check_role).?);
    try t.expectEqual(core.Stop.own_ack, taken.stop().?);
    try t.expect(!taken.stop_flags.failed());
    // The received frame was published with its ACK before the STOP.
    try t.expectEqual(record.Context.ended, taken.rx.context);
    try t.expectEqual(record.HeaderSource.saved, taken.rx.header_source);
    try expect_header(&acked, taken.rx.header);
}

test "fault_record/coex_tx_break finishes the TX first" {
    try opt_in();
    if (!parking) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.transmit(&tx_plain, false);
    bench.service(.{ .bits = .{ .tx_abort = true, .rx_abort = true }, .tx_reason = 18 });
    const taken = try bench.expect(.coex_tx_break, .producer_revocation);
    try t.expectEqual(record.Context.ended, taken.tx.context);
    try t.expectEqual(Radio.TxStatus.failed, taken.tx_status().?);
    try t.expectEqual(taken.arm, taken.tx.arm);
    try expect_header(&tx_plain, taken.tx.header);
}

test "fault_record/ambiguous_rx_dma" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
    bench.rx_dma(&acked);
    bench.service(.{ .bits = .{ .rx_sfd = true, .rx_end = true, .our_ack = true } });
    const taken = try bench.expect(.ambiguous_rx_dma, .radio_timeout);
    try t.expectEqual(record.Context.live, taken.rx.context);
    try t.expect(taken.rx.flags.sfd and taken.rx.flags.owned and taken.rx.flags.end_complete);
    // The second SFD makes RX DMA ambiguous: its bytes are unproven.
    try t.expectEqual(record.HeaderSource.rx_dma_unproven, taken.rx.header_source);
    try expect_header(&acked, taken.rx.header);
    try expect_no_check(taken);
}

test "fault_record/successor_during_ack publishes the frame first" {
    try opt_in();
    var bench: Bench = .{};
    try bench.owe_ack();
    bench.service(.{ .bits = .{ .rx_sfd = true } });
    const taken = try bench.expect(.successor_during_ack, .radio_timeout);
    try t.expectEqual(record.Context.ended, taken.rx.context);
    try t.expectEqual(taken.arm, taken.rx.arm);
    try t.expectEqual(@as(u8, channel), taken.rx.channel);
    try t.expectEqual(record.HeaderSource.saved, taken.rx.header_source);
    try expect_header(&acked, taken.rx.header);
}

test "fault_record/terminal_watchdog" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
    const compare = bench.state.timers[@backingInt(core.Timer.terminal)];
    bench.mac.now += 5_000;
    bench.service(.{});
    const taken = try bench.expect(.terminal_watchdog, .radio_timeout);
    try t.expectEqual(compare.target, taken.check_target);
    try t.expectEqual(core.Role.rx, Record.role(taken.check_role).?);
    try t.expectEqual(compare.generation, taken.terminal_generation);
    try expect_no_stop(taken);
}

test "fault_record/security_engine_stuck" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.transmit(&tx_plain, false);
    bench.mac.security_bank.enable_stuck = true;
    bench.service(.{ .bits = .{ .tx_end = true } });
    const taken = try bench.expect(.security_engine_stuck, .producer_revocation);
    try t.expectEqual(Radio.TxStatus.sent, taken.tx_status().?);
}

test "fault_record/a refused launch keeps the header from the staging buffer" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    var bench: Bench = .{};
    // The clear before the launch does not hold: the executor refuses the
    // launch, which leaves tx_dma without the frame.
    bench.mac.stick_security_at_launch = true;
    @memset(&bench.state.tx_dma, 0xaa);
    const len = try bench.state.stage_tx(&tx_plain);
    _ = bench.call(.{ .tx = .{ .len = len, .channel = channel, .cca = false, .max_backoffs = 0, .retries = 0 } });
    const taken = try bench.expect(.security_engine_stuck, .producer_revocation);
    try t.expectEqual(@as(u8, channel), taken.tx.channel);
    try t.expectEqual(@as(u8, tx_plain.len), taken.tx.length);
    try expect_header(&tx_plain, taken.tx.header);
}

/// A TX whose launch the executor drops before its command, after an earlier
/// TX left its frame in `tx_dma`. The record's TX part describes the TX that
/// did not launch, never the earlier frame.
fn dropped_launch(bench: *Bench, site: FaultSite, reason: Radio.FaultReason) !void {
    const earlier = [_]u8{ 0x41, 0x98, 200, 0x34, 0x12, 1, 0, 3, 0, 'P', 'Q' };
    const proof = bench.mac.failed_proof;
    const injection = bench.mac.clock_injection;
    bench.mac.failed_proof = .none;
    bench.mac.clock_injection = .none;
    // No RX between the two TX: the injections must meet the second launch.
    bench.state.generations[0].idle = false;
    try bench.transmit(&earlier, false);
    // The launch left the header as the caller staged it.
    try expect_header(&earlier, bench.state.tx_dma[1..4].*);
    bench.service(.{ .bits = .{ .tx_end = true } });
    while (bench.poll()) |_| {}
    const launched = bench.mac.tx_commands;
    try t.expectEqual(@as(usize, 1), launched);
    bench.mac.failed_proof = proof;
    bench.mac.clock_injection = injection;
    const len = try bench.state.stage_tx(&tx_plain);
    _ = bench.call(.{ .tx = .{ .len = len, .channel = channel, .cca = false, .max_backoffs = 0, .retries = 0 } });
    try t.expectEqual(launched, bench.mac.tx_commands);
    const taken = try bench.expect(site, reason);
    try t.expectEqual(record.Context.live, taken.tx.context);
    try t.expectEqual(@as(u8, tx_plain.len), taken.tx.length);
    try expect_header(&tx_plain, taken.tx.header);
    try t.expect(!taken.tx.flags.started and !taken.tx.flags.seen_on_air);
    try t.expectEqual(@as(u8, 0), taken.tx.attempts);
}

test "fault_record/a launch dropped by a failed coexistence proof keeps its own header" {
    try opt_in();
    if (!parking) return error.SkipZigTest;
    var bench: Bench = .{ .mac = .{ .now = 1000, .failed_proof = .tx_start } };
    try dropped_launch(&bench, .rearm_failed, .producer_revocation);
}

test "fault_record/a launch dropped after its watchdog's failed coexistence proof keeps its own header" {
    try opt_in();
    if (!parking) return error.SkipZigTest;
    var bench: Bench = .{ .mac = .{ .now = 1000, .failed_proof = .timer_arm } };
    try dropped_launch(&bench, .rearm_failed, .producer_revocation);
}

test "fault_record/a launch dropped by a clock fault earlier in its batch keeps its own header" {
    try opt_in();
    var bench: Bench = .{ .mac = .{ .now = 1000, .clock_injection = .timer_arm } };
    try dropped_launch(&bench, .clock_in_settlement, .clock_stalled);
}

test "fault_record/a launch dropped by a clock fault at its TX start keeps its own header" {
    try opt_in();
    var bench: Bench = .{ .mac = .{ .now = 1000, .clock_injection = .tx_start } };
    try dropped_launch(&bench, .clock_in_settlement, .clock_stalled);
}

test "fault_record/rearm_failed" {
    try opt_in();
    if (!parking) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    _ = try bench.state.park(&bench.mac, bench.mac.now + 10_000);
    bench.mac.reject_rearm = true;
    try t.expectError(error.HardwareFault, bench.state.resume_park(&bench.mac));
    const taken = try bench.expect(.rearm_failed, .producer_revocation);
    try t.expectEqual(record.Origin.resume_park, taken.origin);
}

test "fault_record/ack_drain" {
    try opt_in();
    // The wait for the owed ACK ends at its own deadline, which TIMER1's
    // watchdog judges, or at a park cutoff before it.
    for ([_]bool{ false, true }) |early_cutoff| {
        if (early_cutoff and !parking) continue;
        var bench: Bench = .{};
        try bench.owe_ack();
        const deadline = bench.state.timers[@backingInt(core.Timer.terminal)].target;
        const target = if (early_cutoff) deadline - 500 else deadline;
        if (early_cutoff) bench.mac.park_cutoff = target;
        _ = bench.call(.sleep);
        const taken = try bench.expect(if (early_cutoff) .ack_drain else .terminal_watchdog, .radio_timeout);
        try t.expectEqual(target, taken.check_target);
        try t.expectEqual(core.Role.own_ack, Record.role(taken.check_role).?);
        try expect_no_stop(taken);
    }
}

test "fault_record/stop_budget" {
    try opt_in();
    if (!parking) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    // A park cutoff already reached leaves no synchronous STOP budget.
    bench.mac.park_cutoff = bench.mac.now;
    _ = bench.call(.sleep);
    const taken = try bench.expect(.stop_budget, .radio_timeout);
    try t.expectEqual(bench.mac.now, taken.check_target);
    try t.expectEqual(core.Role.stop, Record.role(taken.check_role).?);
    try expect_no_stop(taken);
}

test "fault_record/saved_rx_after_stop" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&acked);
    bench.mac.final = .{ .bits = .{ .rx_end = true } };
    _ = bench.call(.sleep);
    const taken = try bench.expect(.saved_rx_after_stop, .producer_revocation);
    try t.expectEqual(record.Context.live, taken.rx.context);
    try t.expectEqual(record.HeaderSource.saved, taken.rx.header_source);
    try t.expect(taken.stop_flags.wait_finished and taken.stop_flags.inactive_verified);
}

test "fault_record/coex_recovery_failed" {
    try opt_in();
    if (!parking) return error.SkipZigTest;
    var bench: Bench = .{};
    bench.mac.recovery_verified = false;
    try bench.transmit(&tx_plain, false);
    bench.mac.final = .{ .bits = .{ .tx_abort = true, .tx_sfd = true }, .tx_reason = 18 };
    try t.expectEqual(Reply{ .failure = error.HardwareFault }, bench.call(.deinit));
    const taken = try bench.expect(.coex_recovery_failed, .producer_revocation);
    try t.expectEqual(record.Context.ended, taken.tx.context);
    try t.expectEqual(Radio.TxStatus.failed, taken.tx_status().?);
}

test "fault_record/startup_check" {
    try opt_in();
    var bench: Bench = .{ .state = .{ .installed = true } };
    bench.mac.startup_failure = .missing_capture;
    try t.expectEqual(Reply{ .failure = error.HardwareFault }, bench.call(.{ .enable = true }));
    const taken = try bench.expect(.startup_check, .missing_capture);
    try t.expectEqual(record.Origin.call(.enable), taken.origin);
    try t.expectEqual(core.Phase.I, taken.capture_phase().?);
    try t.expectEqual(core.Phase.D, taken.settlement_entry_phase().?);
    // The startup read takes no raw words: no settlement ran since Init.
    try t.expectEqual(record.no_sample, taken.sample_age_us);
}

test "fault_record/isolation_unverified" {
    try opt_in();
    var bench: Bench = .{ .state = .{ .installed = true } };
    bench.mac.isolated = false;
    try t.expectEqual(Reply{ .failure = error.HardwareFault }, bench.call(.deinit));
    _ = try bench.expect(.isolation_unverified, .interrupt_isolation);
}

test "fault_record/security_wipe" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    var bench: Bench = .{ .state = .{ .installed = true } };
    bench.mac.security_bank.enable_stuck = true;
    try t.expectEqual(Reply{ .failure = error.HardwareFault }, bench.call(.deinit));
    _ = try bench.expect(.security_wipe, .producer_revocation);
}

test "fault_record/reset_unverified as a later fault and as the first of a batch" {
    try opt_in();
    var bench: Bench = .{};
    bench.mac.reset_verified = false;
    try bench.transmit(&tx_plain, false);
    bench.service(.{ .bits = .{ .tx_abort = true }, .tx_reason = 20 });
    // The unverified reset is a later fault of the same batch.
    const first = try bench.expect(.sender_abort, .producer_revocation);
    try t.expectEqual(@as(u8, 1), first.later);
    const fault = bench.poll().?.fault;
    try t.expectEqual(@as(u32, 2), fault.count);
    // A reset that runs after poll closed the batch opens its own.
    bench.state.begin_pair_reset();
    bench.state.reset_result(false);
    const taken = try bench.expect(.reset_unverified, .interrupt_isolation);
    try t.expectEqual(first.batch + 1, taken.batch);
    try t.expectEqual(@as(u8, 0), taken.later);
}

test "fault_record/a pair reset outside a dispatch names itself, not the last dispatch" {
    try opt_in();
    var bench: Bench = .{};
    // The last dispatch began in I with Receive; it left the radio in R.
    try bench.receive();
    try t.expectEqual(core.Phase.R, bench.state.phase);
    bench.state.begin_pair_reset();
    bench.state.reset_result(false);
    const taken = try bench.expect(.reset_unverified, .interrupt_isolation);
    try t.expectEqual(record.Origin.pair_reset, taken.origin);
    try t.expectEqual(@as(?std.meta.Tag(Call), null), taken.call());
    try t.expectEqual(core.Phase.R, taken.capture_phase().?);
    try t.expectEqual(core.Phase.R, taken.settlement_entry_phase().?);
    try t.expect(!taken.flags.in_settlement);
    try expect_no_stop(taken);
}

test "fault_record/a parked pair reset names itself, not the park" {
    try opt_in();
    if (!parking) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    // The park dispatch began in R and retired RX to I.
    _ = try bench.state.park(&bench.mac, bench.mac.now + 10_000);
    try t.expectEqual(core.Phase.I, bench.state.phase);
    bench.state.begin_pair_reset();
    bench.state.reset_result(false);
    const taken = try bench.expect(.reset_unverified, .interrupt_isolation);
    try t.expectEqual(record.Origin.pair_reset, taken.origin);
    try t.expectEqual(core.Phase.I, taken.capture_phase().?);
    try t.expectEqual(core.Phase.I, taken.settlement_entry_phase().?);
    try expect_no_stop(taken);
}

test "fault_record/raw words are the faulting settlement's, not the reset's" {
    try opt_in();
    var bench: Bench = .{};
    try bench.transmit(&tx_plain, false);
    const reads = bench.mac.raw_reads;
    bench.service(.{ .bits = .{ .tx_abort = true }, .tx_reason = 20 });
    const taken = try bench.expect(.sender_abort, .producer_revocation);
    try t.expectEqual(reads + 1, taken.mac[0]);
    try t.expectEqual(@as(u32, @as(u16, @bitCast(core.Bits{ .tx_abort = true }))), taken.mac[1]);
    try t.expectEqual(@as(u32, 20), taken.mac[3]);
    try t.expectEqual(@as(u16, @bitCast(core.Bits{ .tx_abort = true })), taken.routed);
    try t.expectEqual(core.Read.service, taken.read_kind().?);
    try t.expectEqual(@as(u32, 0), taken.sample_age_us);
    try t.expectEqual(core.Phase.T, taken.capture_phase().?);
    try t.expectEqual(core.Phase.T, taken.settlement_entry_phase().?);
    try t.expectEqual(core.Settlement.live, taken.settlement_mode().?);
    try t.expect(taken.flags.in_settlement and taken.flags.live_evidence);
    try t.expectEqual(bench.mac.now, taken.now);
}

test "fault_record/the record's raw words are the ones the settled read noted" {
    try opt_in();
    // The hardware executor's read cannot run on the host. It notes its four
    // register words through `State.note_raw_read`, as `TestMac.read` does
    // with scripted words here, and the settlement copies what was noted.
    var bench: Bench = .{};
    try bench.transmit(&tx_plain, false);
    const words: [4]u32 = .{ 0x0001_0203, 0x0000_0040, 0x0506_0708, 0x090a_0b0c };
    bench.mac.raw_words = words;
    bench.service(.{ .bits = .{ .tx_abort = true }, .tx_reason = 20 });
    const taken = try bench.expect(.sender_abort, .producer_revocation);
    try t.expectEqual(words, taken.mac);
    try t.expectEqual(core.Read.service, taken.read_kind().?);
    // A final read's words and kind, through a STOP handoff.
    var stopped: Bench = .{};
    try stopped.owe_ack();
    const final_words: [4]u32 = .{ 0x11, 0x22, 0x33, 0x44 };
    stopped.mac.raw_words = final_words;
    stopped.mac.verified = false;
    stopped.mac.final = .{ .bits = .{ .rx_sfd = true } };
    stopped.service(.{ .bits = .{ .our_ack = true }, .quiescent = false });
    const after_stop = try stopped.expect(.successor_during_ack_retirement, .radio_timeout);
    try t.expectEqual(final_words, after_stop.mac);
    try t.expectEqual(core.Read.final, after_stop.read_kind().?);
}

test "fault_record/STOP part is none after an earlier handoff's failed STOP" {
    try opt_in();
    for ([_]FaultSite{ .ack_drain, .stop_budget, .terminal_watchdog }) |site| {
        if (site != .terminal_watchdog and !parking) continue;
        var bench: Bench = .{};
        // An earlier handoff's STOP fails, and the adapter recovers.
        bench.mac.verified = false;
        try t.expectEqual(Reply.ok, bench.call(.{ .scan = .{ .channel = 13, .duration = 200 } }));
        _ = bench.call(.disable);
        try t.expect(bench.poll().? == .fault);
        try t.expect((try bench.take()).stop_flags.failed());
        bench.mac.verified = true;
        try t.expectEqual(Reply.ok, bench.call(.{ .enable = true }));
        switch (site) {
            .ack_drain => {
                try bench.owe_ack();
                bench.mac.park_cutoff = bench.mac.now;
                _ = bench.call(.sleep);
            },
            .stop_budget => {
                try bench.receive();
                bench.mac.park_cutoff = bench.mac.now;
                _ = bench.call(.sleep);
            },
            else => {
                try bench.receive();
                bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
                bench.mac.now += 5_000;
                bench.service(.{});
            },
        }
        const taken = try bench.expect(site, .radio_timeout);
        try expect_no_stop(taken);
    }
}

// A handoff clears its STOP part when it returns, so a fault raised after
// it, in the same dispatch, carries none.
test "fault_record/STOP part is none at isolation_unverified after Close retired RX" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
    bench.mac.isolated = false;
    try t.expectEqual(Reply{ .failure = error.HardwareFault }, bench.call(.disable));
    try t.expectEqual(@as(u32, 1), bench.mac.stop_count);
    try expect_no_stop(try bench.expect(.isolation_unverified, .interrupt_isolation));
}

test "fault_record/STOP part is none at security_wipe after Deinit retired RX" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.mac.security_bank.mismatch = .SEC_KEY0;
    try t.expectEqual(Reply{ .failure = error.HardwareFault }, bench.call(.deinit));
    try t.expectEqual(@as(u32, 1), bench.mac.stop_count);
    try expect_no_stop(try bench.expect(.security_wipe, .producer_revocation));
}

test "fault_record/STOP part is none at peer_slot_unavailable after admission retired RX" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.state.queue.slots[17] = .quarantined;
    bench.state.queue.slots[18] = .quarantined;
    const len = try bench.state.stage_tx(&tx_acked);
    _ = bench.call(.{ .tx = .{ .len = len, .channel = channel, .cca = false, .max_backoffs = 0, .retries = 0 } });
    try t.expectEqual(@as(u32, 1), bench.mac.stop_count);
    try expect_no_stop(try bench.expect(.peer_slot_unavailable, .event_reservation));
}

test "fault_record/STOP part is none at a decision settlement fault after the service settlement's retirement" {
    try opt_in();
    var bench: Bench = .{};
    try bench.owe_ack();
    // The service settlement retires the own ACK through a STOP, then the
    // decision read of the same dispatch fails.
    bench.mac.service = .{ .bits = .{ .our_ack = true }, .quiescent = false };
    bench.mac.decision = .{ .failure = .missing_capture };
    _ = bench.call(.{ .receive = channel });
    try t.expectEqual(@as(u32, 1), bench.mac.stop_count);
    const taken = try bench.expect(.snapshot_failure, .missing_capture);
    try t.expectEqual(core.Read.decision, taken.read_kind().?);
    try expect_no_stop(taken);
}

test "fault_record/STOP part carries the late-command target" {
    try opt_in();
    var bench: Bench = .{};
    try bench.owe_ack();
    const terminal_sample = bench.mac.now;
    // The STOP command lands past the ACK STOP budget after the terminal.
    bench.mac.before_stop_us = 200;
    bench.service(.{ .bits = .{ .our_ack = true }, .quiescent = false });
    const taken = try bench.expect(.stop_unverified, .radio_timeout);
    try t.expectEqual(core.Stop.own_ack, taken.stop().?);
    try t.expect(taken.stop_flags.command_late and taken.stop_flags.inactive_verified and taken.stop_flags.failed());
    try t.expectEqual(terminal_sample + 128, taken.stop_target);
    try t.expectEqual(taken.stop_target, taken.check_target);
    try t.expectEqual(core.Role.stop, Record.role(taken.check_role).?);
}

test "fault_record/STOP part carries the park wait target" {
    try opt_in();
    if (!parking) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.mac.verified = false;
    const now = bench.mac.now;
    try t.expectError(error.HardwareFault, bench.state.park(&bench.mac, now + 10_000));
    const taken = try bench.expect(.stop_unverified, .radio_timeout);
    try t.expectEqual(record.Origin.park, taken.origin);
    try t.expectEqual(core.Close.park, taken.settlement_close().?);
    try t.expectEqual(core.Stop.rx, taken.stop().?);
    try t.expect(taken.stop_flags.guarded and !taken.stop_flags.inactive_verified);
    // park_rx_stop's own target, which TIMER1 does not hold.
    try t.expectEqual(now + 40, taken.stop_target);
    try t.expectEqual(taken.stop_target, taken.check_target);
}

test "fault_record/keep-oldest: a batch before take counts as lost" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .failure = .missing_capture });
    try t.expect(bench.poll().? == .fault);
    try t.expectEqual(Reply.ok, bench.call(.{ .enable = true }));
    try bench.receive();
    bench.service(.{ .failure = .radio_reset });
    try t.expect(bench.poll().? == .fault);
    try t.expectEqual(Reply.ok, bench.call(.{ .enable = true }));
    try bench.receive();
    bench.service(.{ .failure = .timer_retirement });
    const first = bench.state.take_fault_record();
    try t.expectEqual(@as(u32, 2), first.lost);
    try t.expectEqual(@as(u32, 1), first.record.?.batch);
    try t.expectEqual(Radio.FaultReason.missing_capture, first.record.?.fault_reason().?);
    // Taking empties the record and the lost count; the next batch shows
    // the gap in its number.
    try t.expectEqual(fault_record_empty(), bench.state.take_fault_record());
    try t.expect(bench.poll().? == .fault);
    try t.expectEqual(Reply.ok, bench.call(.{ .enable = true }));
    try bench.receive();
    bench.service(.{ .failure = .missing_capture });
    const next = bench.state.take_fault_record();
    try t.expectEqual(@as(u32, 0), next.lost);
    try t.expectEqual(@as(u32, 4), next.record.?.batch);
}

fn fault_record_empty() record.Taken {
    return .{ .record = null, .lost = 0 };
}

test "fault_record/a later fault of the batch increments later only" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .failure = .missing_capture });
    // A clock publication during the same recovery, before poll.
    bench.mac.latch_clock_fault();
    _ = bench.call(.state);
    const taken = bench.state.take_fault_record();
    try t.expectEqual(@as(u32, 0), taken.lost);
    try t.expectEqual(.snapshot_failure, taken.record.?.site);
    try t.expectEqual(@as(u8, 1), taken.record.?.later);
    try t.expectEqual(@as(u32, 2), bench.poll().?.fault.count);
}

test "fault_record/take before poll closes the batch, so a later fault opens a new one" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .failure = .missing_capture });
    const first = bench.state.take_fault_record();
    try t.expectEqual(.snapshot_failure, first.record.?.site);
    try t.expectEqual(@as(u8, 0), first.record.?.later);
    // A clock publication during the same recovery, after the take.
    bench.mac.latch_clock_fault();
    _ = bench.call(.state);
    const next = bench.state.take_fault_record();
    try t.expectEqual(@as(u32, 0), next.lost);
    try t.expectEqual(.clock_publication, next.record.?.site);
    try t.expectEqual(first.record.?.batch + 1, next.record.?.batch);
    try t.expectEqual(@as(u8, 0), next.record.?.later);
    try t.expectEqual(@as(u32, 2), bench.poll().?.fault.count);
}

test "fault_record/enable before poll opens a new batch that poll reports with the first" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .failure = .missing_capture });
    try t.expectEqual(Reply.ok, bench.call(.{ .enable = true }));
    try bench.receive();
    bench.service(.{ .failure = .radio_reset });
    const fault = bench.poll().?.fault;
    try t.expectEqual(Radio.FaultReason.missing_capture, fault.reason);
    try t.expectEqual(@as(u32, 2), fault.count);
    const taken = bench.state.take_fault_record();
    try t.expectEqual(@as(u32, 1), taken.lost);
    try t.expectEqual(@as(u32, 1), taken.record.?.batch);
    try t.expectEqual(@as(u8, 0), taken.record.?.later);
}

test "fault_record/init empties the record and the counters" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .failure = .missing_capture });
    _ = bench.call(.deinit);
    bench.state.installed = false;
    try t.expectEqual(Reply.ok, bench.call(.{ .init = true }));
    try t.expect(!bench.state.fault_record_full());
    try t.expectEqual(fault_record_empty(), bench.state.take_fault_record());
    bench.state.phase = .I;
    try bench.receive();
    bench.service(.{ .failure = .missing_capture });
    try t.expectEqual(@as(u32, 1), (try bench.take()).batch);
}

test "fault_record/poll and fault_pending results do not depend on the record" {
    // Runs in opt-in and opt-out configurations alike.
    var bench: Bench = .{};
    try bench.transmit(&tx_plain, false);
    bench.service(.{ .bits = .{ .tx_abort = true }, .tx_reason = 20 });
    const pending = bench.call(.fault_pending).fault;
    try t.expectEqual(Radio.FaultReason.producer_revocation, pending.reason.?);
    try t.expectEqual(@as(u32, 1), pending.count);
    try t.expectEqual(Radio.Event{ .fault = .{ .reason = .producer_revocation, .count = 1 } }, bench.poll().?);
    try t.expectEqual(Radio.TxStatus.failed, bench.poll().?.tx_done.status);
    try t.expectEqual(@as(?Radio.Event, null), bench.poll());
    try t.expect(!bench.call(.fault_pending).fault.pending);
    try t.expectEqual(record.enabled, bench.state.fault_record_full());
}

test "fault_record/a retained reject followed by a fault keeps the header from RX DMA" {
    try opt_in();
    var bench: Bench = .{};
    try bench.receive();
    bench.state.queue.observed.retain_rejects = true;
    bench.rx_dma(&acked);
    // The reject and an evidence failure settle together: the reject is
    // retained before the deferred fault.
    bench.service(.{ .bits = .{ .rx_end = true, .rx_abort = true }, .rx_reason = core.crc_error, .crc_good = false, .failure = .missing_capture });
    const taken = try bench.expect(.snapshot_failure, .missing_capture);
    try t.expectEqual(record.Context.ended, taken.rx.context);
    try t.expectEqual(record.HeaderSource.rx_dma_after_end, taken.rx.header_source);
    try t.expectEqual(@as(u8, acked.len), taken.rx.length);
    try expect_header(&acked, taken.rx.header);
}

test "fault_record/sender trace: ACK seen and ACK expiry under verified and unverified STOP" {
    try opt_in();
    for ([_]bool{ false, true }) |ack_seen| for ([_]bool{ true, false }) |verified| {
        var bench: Bench = .{};
        try bench.wait_for_ack();
        bench.mac.verified = verified;
        if (ack_seen) {
            const slot = bench.state.tx.?.peer_slot.?;
            @memcpy(bench.state.queue.bytes(slot)[0..6], &[_]u8{ 0x85, 0x02, 0, 9, 0xbd, 81 });
            bench.service(.{ .bits = .{ .peer_ack = true }, .quiescent = false });
        } else {
            // The ACK wait expires with the peer RX still active.
            bench.mac.now += 10_000;
            bench.service(.{ .software_peer_timeout = true });
        }
        if (verified) {
            try t.expect(!bench.state.fault_record_full());
            continue;
        }
        const taken = try bench.expect(.stop_unverified, .radio_timeout);
        try t.expectEqual(record.Context.ended, taken.tx.context);
        try t.expectEqual(if (ack_seen) Radio.TxStatus.acked else Radio.TxStatus.no_ack, taken.tx_status().?);
        try t.expectEqual(@as(u8, channel), taken.tx.channel);
        try t.expectEqual(@as(u8, 1), taken.tx.attempts);
        try expect_header(&tx_acked, taken.tx.header);
        try t.expectEqual(core.Stop.peer, taken.stop().?);
        try t.expect(taken.stop_flags.issued and !taken.stop_flags.inactive_verified);
        try t.expectEqual(taken.stop_target, taken.check_target);
    };
}

test "fault_record/sender trace: C and T terminal watchdog without TX_END" {
    try opt_in();
    for ([_]bool{ true, false }) |cca| {
        var bench: Bench = .{};
        try bench.transmit(&tx_acked, cca);
        const compare = bench.state.timers[@backingInt(core.Timer.terminal)];
        bench.mac.now += 20_000;
        bench.service(.{});
        const taken = try bench.expect(.terminal_watchdog, .radio_timeout);
        try t.expectEqual(if (cca) core.Phase.C else core.Phase.T, taken.capture_phase().?);
        try t.expectEqual(if (cca) core.Role.cca_tx else core.Role.tx, Record.role(taken.check_role).?);
        try t.expectEqual(compare.target, taken.check_target);
        try t.expectEqual(record.Context.live, taken.tx.context);
        try t.expectEqual(@as(u8, channel), taken.tx.channel);
        try t.expectEqual(@as(u8, 0), taken.tx.attempts);
        try expect_header(&tx_acked, taken.tx.header);
        try expect_no_stop(taken);
    }
}

test "fault_record/receiver trace: SFD without END, END without own ACK, then a successor" {
    try opt_in();
    // RX_SFD without RX_END: the owned arm's watchdog.
    {
        var bench: Bench = .{};
        try bench.receive();
        bench.rx_dma(&acked);
        bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
        bench.mac.now += 5_000;
        bench.service(.{});
        const taken = try bench.expect(.terminal_watchdog, .radio_timeout);
        try t.expectEqual(record.Context.live, taken.rx.context);
        try t.expectEqual(@as(u8, channel), taken.rx.channel);
        try t.expectEqual(record.HeaderSource.rx_dma_unproven, taken.rx.header_source);
        try expect_header(&acked, taken.rx.header);
        try expect_no_stop(taken);
    }
    // RX_END without the own ACK finishing: its deadline in the handoff's drain.
    {
        var bench: Bench = .{};
        try bench.owe_ack();
        _ = bench.call(.sleep);
        const taken = try bench.expect(.terminal_watchdog, .radio_timeout);
        try t.expectEqual(record.Context.live, taken.rx.context);
        try t.expectEqual(record.HeaderSource.saved, taken.rx.header_source);
        try expect_header(&acked, taken.rx.header);
        try expect_no_stop(taken);
    }
    // The own ACK finished, then a successor during its retirement.
    {
        var bench: Bench = .{};
        try bench.owe_ack();
        bench.mac.verified = false;
        bench.mac.final = .{ .bits = .{ .rx_sfd = true } };
        bench.service(.{ .bits = .{ .our_ack = true }, .quiescent = false });
        const taken = try bench.expect(.successor_during_ack_retirement, .radio_timeout);
        try t.expectEqual(record.Context.ended, taken.rx.context);
        try t.expectEqual(@as(u8, channel), taken.rx.channel);
        try t.expectEqual(record.HeaderSource.saved, taken.rx.header_source);
        try expect_header(&acked, taken.rx.header);
        try t.expectEqual(core.Stop.own_ack, taken.stop().?);
        // An unverified STOP: the check is the STOP's own target.
        try t.expect(taken.stop_flags.failed());
        try t.expectEqual(taken.stop_target, taken.check_target);
        try t.expectEqual(core.Role.stop, Record.role(taken.check_role).?);
    }
}

test "fault_record/the bench's timeout and STOP lines come from the record" {
    try opt_in();
    // A deferred settlement fault reports the phase its settlement entered from.
    {
        var bench: Bench = .{};
        try bench.wait_for_ack();
        bench.mac.verified = false;
        _ = bench.call(.sleep);
        const held = bench.state.peek_fault_record().?;
        const timeout = core.Timeout.of_record(&held).?;
        try t.expectEqual(FaultSite.stop_unverified, timeout.site);
        try t.expectEqual(core.Phase.W, timeout.phase);
        try t.expectEqual(@as(?core.Role, .stop), timeout.role);
        try t.expectEqual(held.check_target, timeout.target);
        try t.expectEqual(held.arm, timeout.arm);
        try t.expectEqual(held.now, timeout.now);
        try t.expect(!core.StopTimeout.of_record(&held).?.inactive_verified);
    }
    // Any other site reports the phase at capture.
    {
        var bench: Bench = .{};
        try bench.receive();
        bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
        bench.mac.now += 5_000;
        bench.service(.{});
        const held = bench.state.peek_fault_record().?;
        const timeout = core.Timeout.of_record(&held).?;
        try t.expectEqual(FaultSite.terminal_watchdog, timeout.site);
        try t.expectEqual(held.capture_phase().?, timeout.phase);
        try t.expectEqual(@as(?core.Role, .rx), timeout.role);
        try t.expectEqual(@as(?core.StopTimeout, null), core.StopTimeout.of_record(&held));
    }
    // A first fault of another reason leaves the timeout line empty, and a
    // verified STOP leaves the STOP line empty.
    {
        var bench: Bench = .{};
        try bench.transmit(&tx_plain, false);
        bench.service(.{ .bits = .{ .tx_abort = true }, .tx_reason = 20 });
        const held = bench.state.peek_fault_record().?;
        try t.expectEqual(@as(?core.Timeout, null), core.Timeout.of_record(&held));
        try t.expectEqual(@as(?core.StopTimeout, null), core.StopTimeout.of_record(&held));
    }
}

test "fault_record/the cost counters measure each span of the cost table" {
    try opt_in();
    var bench: Bench = .{};
    const span = struct {
        fn of(b: *const Bench, which: record.CostSpan) record.Span {
            return b.state.fault_record_cost().span(which);
        }
    }.of;
    // A finished TX: its settlement copies, then its teardown snapshot. No
    // idle RX follows it, whose teardown would count as well.
    bench.state.generations[0].idle = false;
    try bench.transmit(&tx_plain, false);
    bench.service(.{ .bits = .{ .tx_end = true } });
    try t.expectEqual(@as(u32, 1), span(&bench, .snapshot_tx).count);
    try t.expect(span(&bench, .settlement_copy).count >= 1);
    // A delivered RX.
    try bench.receive();
    bench.rx_dma(&unacked);
    bench.service(.{ .bits = .{ .rx_end = true } });
    try t.expectEqual(@as(u32, 1), span(&bench, .snapshot_rx).count);
    try t.expectEqual(@as(u32, 0), span(&bench, .capture).count);
    // A faulting scan: the capture, then the measurement's teardown.
    try t.expectEqual(Reply.ok, bench.call(.{ .scan = .{ .channel = 13, .duration = 200 } }));
    bench.service(.{ .bits = .{ .rx_abort = true }, .rx_reason = 20 });
    _ = try bench.expect(.measurement_abort, .producer_revocation);
    try t.expectEqual(@as(u32, 1), span(&bench, .capture).count);
    try t.expectEqual(@as(u32, 1), span(&bench, .snapshot_measurement).count);
    // The host counter advances by one per read, so each span costs one.
    const cost = bench.state.fault_record_cost();
    for (cost.spans) |entry| {
        try t.expectEqual(@as(u32, @intFromBool(entry.count != 0)), entry.max);
        try t.expectEqual(entry.count, entry.total);
    }
    bench.state.reset_fault_record_cost();
    try t.expectEqual(@as(u32, 0), span(&bench, .settlement_copy).count);
    var line: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    try w.print("{f}", .{cost});
    try t.expect(std.mem.startsWith(u8, w.buffered(), "settlement_copy="));
}

/// The ended RX snapshot the last teardown wrote.
fn ended_rx(bench: *const Bench) !record.RxPart {
    const ended = bench.state.lifecycle.record.ended_rx orelse return error.NoEndedRx;
    return ended.part;
}

/// An ended snapshot whose caller did not prove END with finished DMA
/// stores no bytes, whatever RX DMA holds.
fn expect_no_bytes(part: record.RxPart) !void {
    try t.expectEqual(record.Context.ended, part.context);
    try t.expectEqual(record.HeaderSource.none, part.header_source);
    try t.expectEqual(@as(u8, 0), part.length);
    try t.expectEqual([3]u8{ 0, 0, 0 }, part.header);
    try t.expect(!part.flags.end_complete and !part.flags.saved);
}

test "fault_record/ended RX: a reject without END complete stores no bytes" {
    if (comptime !record.enabled) return error.SkipZigTest;
    // Reason 7 rejects the frame: without END, then with END but RX DMA
    // not finished.
    for ([_]bool{ false, true }) |end| {
        var bench: Bench = .{};
        try bench.receive();
        bench.rx_dma(&acked);
        bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
        bench.service(.{ .bits = .{ .rx_end = end, .rx_abort = true }, .rx_reason = 7, .rx_dma_finished = false });
        const part = try ended_rx(&bench);
        try expect_no_bytes(part);
        try t.expectEqual(end, part.flags.end_seen);
    }
    // The same reject after END with finished DMA keeps the frame's bytes.
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&acked);
    bench.service(.{ .bits = .{ .rx_end = true, .rx_abort = true }, .rx_reason = 7 });
    const part = try ended_rx(&bench);
    try t.expectEqual(record.HeaderSource.rx_dma_after_end, part.header_source);
    try t.expectEqual(@as(u8, acked.len), part.length);
    try expect_header(&acked, part.header);
}

/// An RX part whose bytes are RX DMA's, read after END with finished DMA
/// while the next frame could already be filling that buffer.
fn expect_unproven_after_end(part: record.RxPart, frame: []const u8) !void {
    try t.expectEqual(record.HeaderSource.rx_dma_unproven, part.header_source);
    try t.expect(part.flags.end_seen and part.flags.end_complete);
    try t.expectEqual(@as(u8, @intCast(frame.len)), part.length);
    try expect_header(frame, part.header);
}

test "fault_record/RX DMA after END is unproven at a listen reject while the MAC receives again" {
    if (comptime !record.enabled) return error.SkipZigTest;
    // Reason 2 keeps the arm listening; the MAC is already receiving the
    // next frame into the same buffer.
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&acked);
    bench.service(.{ .bits = .{ .rx_end = true, .rx_abort = true }, .rx_reason = 2, .rx_receiving = true });
    try expect_unproven_after_end(try ended_rx(&bench), &acked);
}

test "fault_record/RX DMA after END is unproven at a filter reject while the MAC receives again" {
    if (comptime !record.enabled) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&acked);
    bench.service(.{ .bits = .{ .rx_end = true, .rx_abort = true }, .rx_reason = 7, .rx_receiving = true });
    try expect_unproven_after_end(try ended_rx(&bench), &acked);
}

test "fault_record/RX DMA after END is unproven at an undelivered frame while the MAC receives again" {
    if (comptime !record.enabled) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&foreign);
    bench.service(.{ .bits = .{ .rx_end = true }, .rx_receiving = true });
    try t.expect(!bench.state.fault_record_full());
    try expect_unproven_after_end(try ended_rx(&bench), &foreign);
}

test "fault_record/RX DMA after END is unproven at a retained reject while the MAC receives again" {
    if (comptime !record.enabled) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.state.queue.observed.retain_rejects = true;
    bench.rx_dma(&acked);
    bench.service(.{ .bits = .{ .rx_end = true, .rx_abort = true }, .rx_reason = core.crc_error, .crc_good = false, .rx_receiving = true, .failure = .missing_capture });
    const taken = try bench.expect(.snapshot_failure, .missing_capture);
    try t.expectEqual(record.Context.ended, taken.rx.context);
    try expect_unproven_after_end(taken.rx, &acked);
}

test "fault_record/RX DMA after END is unproven in a live context while the MAC receives again" {
    if (comptime !record.enabled) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&acked);
    bench.service(.{ .bits = .{ .rx_end = true, .rx_abort = true }, .rx_reason = 10, .rx_receiving = true });
    const taken = try bench.expect(.data_deliverable_abort, .producer_revocation);
    try t.expectEqual(record.Context.live, taken.rx.context);
    try expect_unproven_after_end(taken.rx, &acked);
}

test "fault_record/RX DMA after END is unproven at an undelivered frame after a second SFD" {
    if (comptime !record.enabled) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
    bench.rx_dma(&foreign);
    bench.service(.{ .bits = .{ .rx_sfd = true, .rx_end = true } });
    try t.expect(!bench.state.fault_record_full());
    try expect_unproven_after_end(try ended_rx(&bench), &foreign);
}

test "fault_record/RX DMA after END is unproven at a final-snapshot reject after a second SFD" {
    if (comptime !record.enabled) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
    bench.rx_dma(&acked);
    bench.mac.final = .{ .bits = .{ .rx_sfd = true, .rx_end = true, .rx_abort = true }, .rx_reason = 2 };
    _ = bench.call(.sleep);
    try t.expectEqual(@as(u32, 1), bench.mac.stop_count);
    try t.expect(!bench.state.fault_record_full());
    try expect_unproven_after_end(try ended_rx(&bench), &acked);
}

test "fault_record/ended RX: the fault teardown's quarantine stores no bytes" {
    if (comptime !record.enabled) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&acked);
    bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
    bench.mac.now += 5_000;
    bench.service(.{});
    const taken = try bench.expect(.terminal_watchdog, .radio_timeout);
    // The capture copied the live context, marked unproven, before teardown.
    try t.expectEqual(record.HeaderSource.rx_dma_unproven, taken.rx.header_source);
    try t.expect(bench.state.data == null);
    try expect_no_bytes(try ended_rx(&bench));
}

test "fault_record/ended RX: an expired response's release stores no bytes" {
    if (comptime !record.enabled) return error.SkipZigTest;
    if (!parking) return error.SkipZigTest;
    var bench: Bench = .{ .state = .{ .installed = true, .phase = .I, .response = 11 }, .mac = .{ .parked = true, .now = 100, .response_start_delay = 10 } };
    bench.state.timers[@backingInt(core.Timer.continuation)] = .{ .role = .response, .target = 110 };
    bench.rx_dma(&acked);
    try bench.state.resume_park(&bench.mac);
    // RX_START reached the radio after the response window closed, and
    // the flush released the slot without a handoff.
    try t.expectEqual(@as(?u8, null), bench.state.response);
    try t.expectEqual(@as(u32, 1), bench.mac.rx_starts);
    try t.expectEqual(@as(u32, 0), bench.mac.stop_count);
    const part = try ended_rx(&bench);
    // Origin code 1: the response window's arm.
    try t.expectEqual(@as(u8, 1), part.origin);
    try expect_no_bytes(part);
}

test "fault_record/ended RX: a handoff's release of an unproven context stores no bytes" {
    if (comptime !record.enabled) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.receive();
    bench.rx_dma(&acked);
    try t.expectEqual(Reply.ok, bench.call(.sleep));
    // The handoff stopped the listening arm and released its data context.
    try t.expectEqual(@as(u32, 1), bench.mac.stop_count);
    try t.expect(bench.state.data == null);
    try expect_no_bytes(try ended_rx(&bench));
}

/// The far stage of a queued TX over each owner Q waits on.
const Base = enum {
    I,
    R,
    Rw,

    fn enter(base: Base, bench: *Bench) !void {
        switch (base) {
            .I => {},
            .R => try bench.receive(),
            .Rw => try t.expectEqual(Reply.ok, bench.open_window()),
        }
    }
};

test "fault_record/a fault in Q marks the queued TX and claims no TX context for it" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Base{ .I, .R, .Rw }) |base| {
        var bench: Bench = .{};
        // The earlier TX leaves the base I, with no idle RX.
        bench.state.generations[0].idle = false;
        // An earlier TX leaves its ended snapshot.
        try bench.transmit(&tx_plain, false);
        bench.service(.{ .bits = .{ .tx_end = true } });
        while (bench.poll()) |_| {}
        try base.enter(&bench);
        try bench.queue(&tx_acked, false);
        bench.service(.{ .failure = .missing_capture });
        const taken = try bench.expect(.snapshot_failure, .missing_capture);
        try t.expect(taken.flags.tx_queued);
        try t.expectEqual(record.Context.ended, taken.tx.context);
        try t.expectEqual(Radio.TxStatus.sent, taken.tx_status().?);
        try expect_header(&tx_plain, taken.tx.header);
        try t.expectEqual(if (base == .I) core.Phase.I else core.Phase.R, taken.capture_phase().?);
        try t.expect(bench.poll().? == .fault);
        try t.expectEqual(Radio.TxStatus.failed, bench.poll().?.tx_done.status);
        // A fault without a queued TX does not carry the mark.
        try t.expectEqual(Reply.ok, bench.call(.{ .enable = true }));
        try bench.receive();
        bench.service(.{ .failure = .missing_capture });
        try t.expect(!(try bench.take()).flags.tx_queued);
    }
}

test "fault_record/a clock fault in Q is published with the queued TX marked" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.queue(&tx_plain, false);
    // The read that serves the radio deadline.
    bench.mac.clock_reads_left = 0;
    bench.state.dispatch_interrupt(&bench.mac);
    const taken = try bench.expect(.clock_publication, .clock_stalled);
    try t.expect(taken.flags.tx_queued);
    try t.expectEqual(record.Context.none, taken.tx.context);
}

test "fault_record/launch stage: an unverified STOP of the RX owner keeps the TX queued" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]Base{ .R, .Rw }) |base| {
        var bench: Bench = .{};
        try base.enter(&bench);
        try bench.queue(&tx_plain, false);
        bench.mac.verified = false;
        bench.launch();
        try t.expectEqual(@as(u32, 0), bench.mac.timed_launches);
        const taken = try bench.expect(.stop_unverified, .radio_timeout);
        try t.expect(taken.flags.tx_queued);
        try t.expectEqual(core.Stop.rx, taken.stop().?);
        try t.expectEqual(taken.stop_target, taken.check_target);
        try t.expectEqual(record.Context.none, taken.tx.context);
    }
}

test "fault_record/launch stage: peer_slot_unavailable names the TX it launches" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |cca| for ([_]bool{ false, true }) |in_call| {
        var bench: Bench = .{};
        bench.state.queue.slots[17] = .quarantined;
        bench.state.queue.slots[18] = .quarantined;
        if (in_call) {
            // Inside the stage lead: the launch stage runs in the call.
            try bench.transmit_at(&tx_acked, cca, bench.mac.now + 520);
        } else {
            try bench.queue(&tx_acked, cca);
            bench.launch();
        }
        const taken = try bench.expect(.peer_slot_unavailable, .event_reservation);
        try t.expectEqual(@as(u32, 0), bench.mac.timed_launches);
        try t.expect(!taken.flags.tx_queued);
        try t.expectEqual(if (in_call) record.Origin.call(.tx) else record.Origin.interrupt, taken.origin);
        try t.expectEqual(if (cca) core.Phase.C else core.Phase.T, taken.capture_phase().?);
        try t.expectEqual(record.Context.live, taken.tx.context);
        try t.expectEqual(taken.arm, taken.tx.arm);
        try expect_header(&tx_acked, taken.tx.header);
        try expect_no_stop(taken);
    };
}

test "fault_record/launch stage: a clock fault at either read of the timed-launch call finds the TX live" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]@FieldType(TestMac, "launch_fault"){ .now1, .now2 }) |at| for ([_]bool{ false, true }) |cca| {
        var bench: Bench = .{};
        try bench.queue(&tx_plain, cca);
        bench.mac.launch_fault = at;
        bench.launch();
        try t.expectEqual(@as(u32, 1), bench.mac.timed_launches);
        const taken = try bench.expect(.clock_in_settlement, .clock_stalled);
        try t.expect(!taken.flags.tx_queued);
        try t.expectEqual(if (cca) core.Phase.C else core.Phase.T, taken.capture_phase().?);
        try t.expectEqual(record.Context.live, taken.tx.context);
        try t.expect(!taken.tx.flags.started);
        try t.expectEqual(@as(u8, 0), taken.tx.attempts);
        try expect_header(&tx_plain, taken.tx.header);
        // The capture came before the teardown ended the launch route.
        try t.expect(!bench.mac.launch_routed);
    };
}

test "fault_record/terminal_watchdog of a timed C and T compares the deadline counted from the tick" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    for ([_]bool{ false, true }) |cca| {
        var bench: Bench = .{};
        try bench.queue(&tx_acked, cca);
        const tick = bench.state.extension().timed.queued.?.tick;
        bench.launch();
        const compare = bench.state.timers[@backingInt(core.Timer.terminal)];
        try t.expect(compare.target > tick);
        bench.mac.now = compare.target;
        bench.service(.{});
        const taken = try bench.expect(.terminal_watchdog, .radio_timeout);
        try t.expectEqual(if (cca) core.Phase.C else core.Phase.T, taken.capture_phase().?);
        try t.expectEqual(if (cca) core.Role.cca_tx else core.Role.tx, Record.role(taken.check_role).?);
        try t.expectEqual(compare.target, taken.check_target);
        try t.expectEqual(compare.generation, taken.terminal_generation);
        try t.expectEqual(record.Context.live, taken.tx.context);
        try expect_header(&tx_acked, taken.tx.header);
        try expect_no_stop(taken);
    }
}

test "fault_record/a fault in a timed TX's settlement names its site as in an untimed TX" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    const Case = struct { cca: bool, bits: core.Bits, reason: u8, site: FaultSite };
    for ([_]Case{
        .{ .cca = false, .bits = .{ .tx_abort = true }, .reason = 20, .site = .sender_abort },
        .{ .cca = true, .bits = .{ .tx_abort = true, .tx_sfd = true }, .reason = 25, .site = .cca_conflict },
        .{ .cca = false, .bits = .{ .peer_ack = true }, .reason = 0, .site = .peer_ack_outside_wait },
    }) |case| {
        var bench: Bench = .{};
        try bench.queue(&tx_plain, case.cca);
        bench.launch();
        bench.service(.{ .bits = case.bits, .tx_reason = case.reason });
        const taken = try bench.expect(case.site, .producer_revocation);
        try t.expectEqual(record.Context.live, taken.tx.context);
        try expect_header(&tx_plain, taken.tx.header);
    }
}

test "fault_record/an unverified STOP of a skew-stopped launch keeps the TX that ended missed" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.queue(&tx_plain, false);
    bench.mac.launch_skew_ticks = 1_000;
    bench.mac.launch_latch = true;
    bench.mac.verified = false;
    bench.launch();
    const taken = try bench.expect(.stop_unverified, .radio_timeout);
    try t.expectEqual(core.Stop.tx, taken.stop().?);
    try t.expect(taken.stop_flags.failed());
    try expect_header(&tx_plain, taken.tx.header);
    try t.expectEqual(taken.arm, taken.tx.arm);
    try t.expect(!taken.tx.flags.started);
}

test "fault_record/launch stage: a refused launch whose engine stays selected names the TX that failed" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.queue(&tx_secured, false);
    bench.mac.corrupt_header = true;
    bench.mac.security_bank.enable_stuck = true;
    bench.launch();
    try t.expect(!bench.mac.launch_routed);
    const taken = try bench.expect(.security_engine_stuck, .producer_revocation);
    try expect_header(&tx_secured, taken.tx.header);
    try t.expectEqual(taken.arm, taken.tx.arm);
    try t.expectEqual(@as(u8, 0), taken.tx.attempts);
}

test "fault_record/a receive window's arm and its call name themselves" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    // A fault in Rw: the data context's origin is the window.
    {
        var bench: Bench = .{};
        try t.expectEqual(Reply.ok, bench.open_window());
        bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
        bench.mac.now += 5_000;
        bench.service(.{});
        const taken = try bench.expect(.terminal_watchdog, .radio_timeout);
        try t.expectEqual(record.Context.live, taken.rx.context);
        try t.expectEqual(window_origin, taken.rx.origin);
        try t.expectEqual(@as(u8, channel), taken.rx.channel);
    }
    // A window whose RX does not start: the call's own dispatch.
    {
        var bench: Bench = .{};
        bench.mac.startup_failure = .missing_capture;
        try t.expectEqual(Reply{ .failure = error.Aborted }, bench.open_window());
        const taken = try bench.expect(.startup_check, .missing_capture);
        try t.expectEqual(record.Origin.call(.receive_at), taken.origin);
        try t.expectEqual(window_origin, taken.rx.origin);
    }
}

/// How a timed TX or a receive window ends without a fault.
const Quiet = enum { past, skew, skew_stop, skew_stop_after_sfd, refused, busy_cca, sleep_in_q, sleep_in_t, owned_frame, park, window_end, window_cancel };

test "fault_record/a timed operation that ends or is refused without a fault leaves no record" {
    try opt_in();
    if (!core.enhanced) return error.SkipZigTest;
    for (std.enums.values(Quiet)) |end| {
        if (end == .park and !parking) continue;
        errdefer std.debug.print("ended by {s}\n", .{@tagName(end)});
        var bench: Bench = .{};
        const status: ?Radio.TxStatus = switch (end) {
            .past => blk: {
                try bench.transmit_at(&tx_plain, false, bench.mac.now);
                break :blk .missed;
            },
            .skew, .skew_stop, .skew_stop_after_sfd => blk: {
                try bench.queue(&tx_plain, false);
                bench.mac.launch_skew_ticks = 1_000;
                bench.mac.launch_latch = end != .skew;
                if (end == .skew_stop_after_sfd) bench.mac.final = .{ .bits = .{ .tx_sfd = true } };
                bench.launch();
                break :blk if (end == .skew_stop_after_sfd) .failed else .missed;
            },
            .refused => blk: {
                try bench.queue(&tx_secured, false);
                bench.mac.corrupt_header = true;
                bench.launch();
                break :blk .failed;
            },
            .busy_cca => blk: {
                try bench.queue(&tx_plain, true);
                bench.launch();
                bench.service(.{ .bits = .{ .tx_abort = true }, .tx_reason = 25 });
                break :blk .channel_access_failure;
            },
            .sleep_in_q, .sleep_in_t => blk: {
                try bench.queue(&tx_plain, false);
                if (end == .sleep_in_t) bench.launch();
                try t.expectEqual(Reply.ok, bench.call(.sleep));
                break :blk .aborted;
            },
            // The launch stage retires an RX that owns a frame.
            .owned_frame => blk: {
                try bench.receive();
                try bench.queue(&tx_plain, false);
                bench.rx_dma(&acked);
                bench.mac.now = bench.mac.deadline.?;
                bench.service(.{ .bits = .{ .rx_sfd = true }, .rx_owned = true });
                try t.expectEqual(core.Phase.T, bench.state.phase);
                try expect_no_bytes(try ended_rx(&bench));
                bench.service(.{ .bits = .{ .tx_end = true } });
                break :blk .sent;
            },
            .park => blk: {
                try bench.queue(&tx_plain, false);
                bench.launch();
                if (comptime parking) _ = try bench.state.park(&bench.mac, bench.mac.now + 10_000);
                break :blk .missed;
            },
            .window_end => blk: {
                try t.expectEqual(Reply.ok, bench.open_window());
                bench.mac.now += 100_000;
                bench.service(.{});
                break :blk null;
            },
            .window_cancel => blk: {
                try t.expectEqual(Reply.ok, bench.open_window());
                try t.expectEqual(Reply.ok, bench.call(.{ .receive_at = .{ .channel = channel, .start = 0, .duration = 0 } }));
                break :blk null;
            },
        };
        try t.expect(!bench.state.fault_record_full());
        try t.expectEqual(@as(u32, 0), bench.state.lifecycle.record.batch);
        // A TX that reached its launch stage left its snapshot, with the
        // status it reported; a TX that ended in Q had no context.
        const snapshot = bench.state.lifecycle.record.ended_tx;
        const launched = status != null and end != .sleep_in_q;
        try t.expectEqual(launched, snapshot != null);
        if (launched) try t.expectEqual(record.optional_code(status), snapshot.?.part.status);
        if (status) |wanted| while (true) switch (bench.poll() orelse return error.NoTxDone) {
            .tx_done => |done| {
                try t.expectEqual(wanted, done.status);
                break;
            },
            .fault => return error.Fault,
            else => {},
        };
    }
}
