//! Host tests of the time after the ACK step (esp-openthread.md proposal 17):
//! the last look, the STOP after an ACK, a frame that meets it, and the FCS
//! after the unmask.
const std = @import("std");
const core = @import("portable_core.zig");
const enhanced_mac = @import("portable_enhanced.zig");
const ack_first = @import("portable_ack_first.zig");
const steps = @import("portable_ack_step_tests.zig");
const function = @import("portable_ack_first_tests.zig").function;
const Radio = @import("drivers").base.IEEE802154_Radio;

const t = std.testing;
const Bench = steps.Bench;
const Evidence = core.Evidence;
const TestMac = core.TestMac;
const Ticks = ack_first.Ticks;
const us = ack_first.ticks_per_us;
const entry: Ticks = enhanced_mac.irq_entry_allowance_us * us;
const allowance: Ticks = ack_first.sample_allowance_us * us;
const budget: Ticks = 128 * us;
/// Proposal 17, "The STOP after an ACK".
const sample_limit: Ticks = 64 * us;
const tail_limit: Ticks = 96 * us;
const base_stop: Ticks = 192 * us;
/// The base check's limit from the sample to STOP.
const stop_after_sample: Ticks = 128 * us;
/// From the END to ACK_TX_DONE of the shortest ACK: turnaround, SHR and PHR, five octets.
const shortest_ack: Ticks = (192 + 192 + 5 * 32) * us;

/// A frame that asks for no ACK.
const plain = [_]u8{ 0x41, 0x88, 9, 0x34, 0x12, 1, 0, 2, 0, 4 };

/// The end of a masked section, as the driver's entries run it.
fn unmask(bench: *Bench) void {
    bench.mac.end_service(&bench.state, .call);
}

fn interrupt(bench: *Bench) void {
    bench.mac.begin_service();
    bench.state.dispatch_interrupt(&bench.mac);
    unmask(bench);
}

fn masked(bench: *Bench, call: *const core.Call, event: *?Radio.Event) core.Reply {
    bench.mac.begin_service();
    defer unmask(bench);
    return bench.state.dispatch(&bench.mac, call, event);
}

const Drained = struct {
    frames: u8 = 0,
    frame: ?Radio.RxFrame = null,
    faults: u8 = 0,
    reason: ?Radio.FaultReason = null,
    tx: ?Radio.TxStatus = null,

    fn add(self: *Drained, event: Radio.Event) void {
        switch (event) {
            .rx => |frame| {
                self.frames += 1;
                self.frame = frame;
            },
            .fault => |fault| {
                self.faults += 1;
                self.reason = fault.reason;
            },
            .tx_done => |done| self.tx = done.status,
            else => {},
        }
    }
};

fn drain(bench: *Bench, drained: *Drained) void {
    while (true) {
        var event: ?Radio.Event = null;
        _ = masked(bench, &.{ .poll = .drain }, &event);
        drained.add(event orelse return);
    }
}

/// A section whose last sample leaves a live receiver.
const Section = enum {
    interrupt,
    /// It finds a frame, and arms the receiver again after the sample.
    interrupt_rearm,
    poll,
    /// It frees the slot that a full queue withheld from the receiver.
    poll_rearm,
    call,
    /// It finds the end of an energy scan's last piece, or of a TX that asks
    /// for the receiver after it.
    scan_end,
    tx_end,

    fn prepare(section: Section, bench: *Bench) !void {
        try bench.start(.receive);
        try bench.call(&.{ .setting = .{ .idle = true } });
        const mac = &bench.mac;
        switch (section) {
            .interrupt, .poll, .call => {},
            .interrupt_rearm => bench.receive(&plain),
            .scan_end => {
                try bench.call(&.{ .scan = .{ .channel = 11, .duration = 200 } });
                mac.now += 146 + 208;
            },
            .tx_end => {
                const len = try bench.state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
                try bench.call(&.{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0, .receive_after = true } });
            },
            .poll_rearm => {
                for (0..40) |_| {
                    if (bench.state.data == null) break;
                    bench.receive(&plain);
                    mac.service = steps.end;
                    interrupt(bench);
                }
                try t.expectEqual(null, bench.state.data);
                // The first poll lends its slot to the caller.
                var event: ?Radio.Event = null;
                while (true) {
                    const queued = bench.state.queue.len;
                    if (queued <= 1) return error.NeverArmed;
                    const started = mac.rx_starts;
                    const saved = bench.*;
                    _ = masked(bench, &.{ .poll = .drain }, &event);
                    if (mac.rx_starts != started) {
                        bench.* = saved;
                        return;
                    }
                }
            },
        }
    }

    fn run(section: Section, bench: *Bench) void {
        var event: ?Radio.Event = null;
        switch (section) {
            .interrupt => interrupt(bench),
            .interrupt_rearm => {
                bench.mac.service = steps.end;
                interrupt(bench);
            },
            .scan_end => {
                bench.mac.service = .{ .bits = .{ .ed_end = true }, .peak = -60 };
                interrupt(bench);
            },
            .tx_end => {
                bench.mac.service = .{ .bits = .{ .tx_end = true } };
                interrupt(bench);
            },
            .poll, .poll_rearm => _ = masked(bench, &.{ .poll = .preserve_fault }, &event),
            .call => _ = masked(bench, &.{ .setting = .{ .match_enabled = true } }, &event),
        }
    }

    fn arms(section: Section) bool {
        return switch (section) {
            .interrupt_rearm, .poll_rearm, .scan_end, .tx_end => true,
            .interrupt, .poll, .call => false,
        };
    }
};

const Tail = struct {
    reads: u32,
    steps: u32,
    first: u32,
    looked: ?u32,
};

/// The steps from the last sample of `section` to its unmask.
fn measure(section: Section, looks: bool) !Tail {
    var bench: Bench = .{};
    try section.prepare(&bench);
    bench.mac.skips_look = !looks;
    section.run(&bench);
    const tail = bench.mac.tail;
    // The last sample of a section that arms RX comes after the arm, or the
    // arm belongs to the tail.
    return .{ .reads = bench.mac.raw_reads, .steps = tail.steps, .first = (tail.armed orelse 0) + 1, .looked = tail.looked };
}

const Late = struct {
    section: Section,
    legacy: bool,
    step: u32,
    tail: Tail,
    /// The check comes one tick past the limit.
    late: bool,
    looks: bool = true,
};

/// An END in the tail, and its ACK. Returns whether the ACK left in time to
/// be notified, or its pending bit to be written, and the END's age then.
fn answer_late_end(case: Late) !struct { bool, Ticks } {
    errdefer std.debug.print("{t} legacy {} step {d} of {d} late {}\n", .{ case.section, case.legacy, case.step, case.tail.steps, case.late });
    var bench: Bench = .{};
    try case.section.prepare(&bench);
    const mac = &bench.mac;
    mac.skips_look = !case.looks;
    mac.tail.ticks = 40;
    mac.tail.latch = .{ .read = case.tail.reads, .step = case.step, .evidence = steps.end };
    case.section.run(&bench);
    try t.expectEqual(null, mac.tail.latch);
    try t.expect(bench.state.data != null and bench.state.phase == .R);
    const latched = mac.tail.latched_at.?;
    const previous = mac.tail.sampled_at;
    const before_look = case.step <= case.tail.looked orelse case.tail.steps;
    try t.expectEqual(before_look and case.looks, mac.samples.state == .carried);

    // The interrupt takes all that its entry is allowed since the look.
    mac.tail.ticks = 0;
    var storage: [125]u8 = undefined;
    bench.receive(if (case.legacy) &steps.legacy_poll else steps.request(&storage, 5, steps.key_index));
    const sample = if (before_look) mac.raw_ticks() + entry - us else latched + entry;
    mac.set_ticks(sample);
    const date = if (before_look and case.looks) previous - allowance else sample - entry;
    mac.ack_delay_ticks = date + budget - sample + @intFromBool(case.late);
    const notifies = mac.ack_notifies;
    const pendings = mac.pending_writes;
    interrupt(&bench);
    try t.expectEqual(null, mac.witness.failure);
    const sent = if (case.legacy) mac.pending_writes != pendings else mac.ack_notifies != notifies;
    try t.expectEqual(!case.late, sent);
    const answered = date + budget + @intFromBool(case.late);
    return .{ sent, answered - latched };
}

test "an END in the driver's tail is dated from the last sample" {
    if (!core.enhanced) return error.SkipZigTest;
    for (std.enums.values(Section)) |section| {
        const tail = try measure(section, true);
        errdefer std.debug.print("{t}: {any}\n", .{ section, tail });
        try t.expect(tail.looked != null);
        // At least one step before the look and one after it.
        try t.expect(tail.first < tail.looked.? and tail.looked.? + 1 == tail.steps);
        if (section.arms() and section != .poll_rearm) try t.expect(tail.first > 1);
        for (tail.first..tail.steps + 1) |step| for ([_]bool{ false, true }) |legacy| for ([_]bool{ false, true }) |late| {
            const sent, const age = try answer_late_end(.{ .section = section, .legacy = legacy, .step = @intCast(step), .tail = tail, .late = late });
            if (sent) try t.expect(age <= budget);
        };
        // Without the look an ACK that is notified on time leaves too late.
        const blind = try measure(section, false);
        for ([_]bool{ false, true }) |legacy| {
            const sent, const age = try answer_late_end(.{ .section = section, .legacy = legacy, .step = blind.first, .tail = blind, .late = false, .looks = false });
            try t.expect(sent and age > budget);
        }
    }
}

test "a carried service waits for its sample" {
    if (!core.enhanced) return error.SkipZigTest;
    const Between = enum { nothing, refused, observing, second_start };
    for (std.enums.values(Between)) |between| {
        errdefer std.debug.print("{t}\n", .{between});
        var bench: Bench = .{};
        try bench.start(.receive);
        try bench.call(&.{ .setting = .{ .idle = true } });
        // A frame that waits for its poll.
        bench.receive(&plain);
        const mac = &bench.mac;
        mac.service = steps.end;
        interrupt(&bench);
        mac.tail.latch = .{ .read = mac.raw_reads + 1, .step = 1, .evidence = steps.end };
        interrupt(&bench);
        try t.expectEqual(.carried, mac.samples.state);
        const previous = mac.tail.sampled_at;
        const reads = mac.raw_reads;
        const looks = mac.looks;
        mac.now += 20;
        var event: ?Radio.Event = null;
        switch (between) {
            .nothing => {},
            .refused => try t.expectEqual(core.Reply{ .failure = error.Busy }, masked(&bench, &.deinit, &event)),
            .observing => for ([_]core.Call{ .now_us, .state, .fault_pending, .get_promiscuous }) |call| {
                _ = masked(&bench, &call, &event);
            },
            .second_start => for (0..3) |_| mac.begin_service(),
        }
        // Neither samples nor looks.
        try t.expectEqual(reads, mac.raw_reads);
        try t.expectEqual(looks, mac.looks);
        try t.expectEqual(.carried, mac.samples.state);
        mac.dates = .{};
        mac.begin_service();
        const evidence = mac.read(&bench.state, .service);
        try t.expectEqual(previous - allowance, evidence.extended.date);
        try t.expectEqual(1, mac.dates.later);
        try t.expectEqual(.later, mac.samples.state);
        mac.begin_service();
        try t.expectEqual(mac.raw_ticks() - entry, mac.read(&bench.state, .service).extended.date);
    }
    // The recorded poll of a park's wait ends it too.
    var state: core.State = .{ .installed = true, .phase = .R };
    var mac: TestMac = .{ .polls = &.{.{ .at = 20_000, .bits = .{ .our_ack = true } }} };
    mac.set_ticks(10_000);
    mac.samples = .{ .last = 9_000, .state = .carried };
    mac.begin_service();
    mac.wait_park_progress(1_000_000);
    try t.expectEqual(.later, mac.samples.state);
    mac.begin_service();
    try t.expectEqual(mac.raw_ticks() - entry, mac.read(&state, .service).extended.date);
}

test "the last look reads nothing without a receiver" {
    if (!core.enhanced) return error.SkipZigTest;
    // The reducer's own phases, whatever else its state still holds.
    for (std.enums.values(core.Phase)) |phase| for ([_]bool{ false, true }) |armed| {
        errdefer std.debug.print("{t} armed {}\n", .{ phase, armed });
        var bench: Bench = .{};
        try bench.start(.receive);
        interrupt(&bench);
        if (!armed) bench.state.data = null;
        bench.state.phase = phase;
        bench.mac.samples.state = .later;
        const looks = bench.mac.looks;
        unmask(&bench);
        const live = armed and (phase == .R or phase == .B);
        try t.expectEqual(@intFromBool(live), bench.mac.looks - looks);
    };
    const Quiet = enum { sleep, disable, pause, park, clock, transmit, scan, scan_piece, scan_hold, ack };
    for (std.enums.values(Quiet)) |quiet| {
        if ((quiet == .park or quiet == .scan_hold) and !core.parking_enabled) continue;
        errdefer std.debug.print("{t}\n", .{quiet});
        var bench: Bench = .{};
        try bench.start(.receive);
        const mac = &bench.mac;
        const reads = mac.raw_reads;
        var event: ?Radio.Event = null;
        const looks = mac.looks;
        switch (quiet) {
            .sleep => _ = masked(&bench, &.sleep, &event),
            .disable => _ = masked(&bench, &.disable, &event),
            // Sleep and the wait that follows are one section of its worker.
            .pause => {
                mac.begin_service();
                try bench.call(&.sleep);
                _ = bench.state.dispatch(mac, &.{ .setting = .{ .match_enabled = true } }, &event);
                unmask(&bench);
            },
            .park => if (core.parking_enabled) {
                mac.begin_service();
                _ = try bench.state.park(mac, mac.now + 20_000);
                unmask(&bench);
            },
            .clock => {
                mac.clock_injection = .snapshot;
                interrupt(&bench);
                try t.expectEqual(core.Phase.D, bench.state.phase);
            },
            .transmit => {
                const len = try bench.state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
                try t.expectEqual(core.Reply.ok, masked(&bench, &.{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } }, &event));
            },
            .scan => try t.expectEqual(core.Reply.ok, masked(&bench, &.{ .scan = .{ .channel = 11, .duration = 200 } }, &event)),
            // A piece that another one follows, now or after a hold.
            .scan_piece, .scan_hold => {
                try bench.call(&.{ .scan = .{ .channel = 11, .duration = 3_500 } });
                mac.now += 146 + 1_008;
                mac.service = if (quiet == .scan_piece)
                    .{ .bits = .{ .ed_end = true }, .peak = -60 }
                else
                    .{ .bits = .{ .rx_abort = true }, .rx_reason = 26 };
                interrupt(&bench);
                try t.expectEqual(core.Phase.M, bench.state.phase);
                try t.expectEqual(@as(u32, if (quiet == .scan_piece) 2 else 1), mac.ed_starts);
            },
            .ack => {
                var storage: [125]u8 = undefined;
                bench.receive(steps.request(&storage, 2, steps.key_index));
                mac.service = steps.end;
                interrupt(&bench);
                try t.expectEqual(core.Phase.A, bench.state.phase);
            },
        }
        try t.expect(mac.raw_reads > reads);
        try t.expectEqual(looks, mac.looks);
    }
}

test "a poll computes the FCS after the unmask" {
    if (!core.enhanced) return error.SkipZigTest;
    var bytes: [125]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 29 + 3);
    bytes[0..plain.len].* = plain;
    for (plain.len..bytes.len + 1) |len| {
        errdefer std.debug.print("length {d}\n", .{len});
        var bench: Bench = .{};
        try bench.start(.receive);
        try bench.call(&.{ .setting = .{ .idle = true } });
        bench.receive(bytes[0..len]);
        bench.mac.service = steps.end;
        interrupt(&bench);
        var event: ?Radio.Event = null;
        _ = masked(&bench, &.{ .poll = .preserve_fault }, &event);
        // Under the mask it stays as the settlement wrote it.
        try t.expectEqual([2]u8{ 0, 0 }, event.?.rx.fcs);
        try fill_every_slot(&bench);
        core.State.fill_fcs(&event);
        try t.expectEqualSlices(u8, bytes[0..len], event.?.rx.bytes);
        try t.expectEqual(core.wire.fcs(bytes[0..len]), event.?.rx.fcs);
    }

    // The ACK of a TX, the shortest and a long one.
    for ([_]usize{ 3, 40 }) |len| {
        errdefer std.debug.print("ACK of {d}\n", .{len});
        var bench: Bench = .{};
        try bench.start(.receive);
        try bench.call(&.{ .setting = .{ .idle = true } });
        const mac = &bench.mac;
        // A version-2 request, whose ACK can be long.
        const request = [_]u8{ 0x61, 0xa8, 7, 0x34, 0x12, 1, 0, 2, 0, 4 };
        const legacy = [_]u8{ 0x61, 0x88, 7, 0x34, 0x12, 1, 0, 2, 0, 4 };
        const staged = try bench.state.stage_tx(if (len == 3) &legacy else &request);
        try bench.call(&.{ .tx = .{ .len = staged, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0 } });
        var ack = bytes;
        ack[0..3].* = .{ 2, 0, 7 };
        if (len != 3) ack[0..7].* = .{ 2, 0x28, 7, 0x34, 0x12, 2, 0 };
        const slot = bench.state.queue.bytes(bench.state.tx.?.peer_slot.?);
        slot[0] = @intCast(len + Radio.fcs_len);
        @memcpy(slot[1..][0..len], ack[0..len]);
        mac.service = .{ .bits = .{ .tx_end = true, .peer_ack = true }, .peer_dma_finished = true };
        interrupt(&bench);
        mac.service = .{};
        var event: ?Radio.Event = null;
        while (event == null or event.? != .tx_done) {
            event = null;
            _ = masked(&bench, &.{ .poll = .preserve_fault }, &event);
            if (event == null) return error.NoTxDone;
        }
        try t.expectEqual(Radio.TxStatus.acked, event.?.tx_done.status);
        try t.expectEqual([2]u8{ 0, 0 }, event.?.tx_done.ack.?.fcs);
        try fill_every_slot(&bench);
        core.State.fill_fcs(&event);
        try t.expectEqualSlices(u8, ack[0..len], event.?.tx_done.ack.?.bytes);
        try t.expectEqual(core.wire.fcs(ack[0..len]), event.?.tx_done.ack.?.fcs);
    }

    // The driver's `poll` holds no mask of its own, and fills the FCS in after
    // the part that does.
    const driver = @embedFile("portable.zig");
    const text = try function(driver, "poll");
    try t.expectEqual(null, std.mem.indexOf(u8, text, "enter_critical_section"));
    try t.expect(std.mem.indexOf(u8, text, "poll_masked, .{ self, mode }").? < std.mem.indexOf(u8, text, "fill_fcs(&event)").?);
    try t.expectEqual(1, std.mem.count(u8, driver, "fill_fcs("));
    try t.expectEqual(1, std.mem.count(u8, driver, "poll_masked, .{ self"));
}

/// The receiver goes on, into every slot that it can have.
fn fill_every_slot(bench: *Bench) !void {
    for (0..40) |_| {
        if (bench.state.data == null) break;
        var next: [125]u8 = @splat(0xee);
        next[0..plain.len].* = plain;
        bench.receive(&next);
        bench.mac.service = steps.end;
        interrupt(bench);
    }
    try t.expectEqual(null, bench.state.data);
}

/// An ACK that software sends or, for a legacy frame, only sees the end of.
const Kind = enum {
    unsecured,
    cpu,
    engine,
    legacy,
    /// Its pending bit comes one tick too late.
    legacy_late,

    fn is_legacy(kind: Kind) bool {
        return kind == .legacy or kind == .legacy_late;
    }
};

/// A masked section, from its entry to the unmask or the end of its ACK.
const Masked = enum {
    interrupt,
    poll,
    call,
    /// These wait for the ACK under the mask.
    sleep,
    disable,
    deinit,
    park,

    fn waits(section: Masked) bool {
        return switch (section) {
            .interrupt, .poll, .call => false,
            .sleep, .disable, .deinit, .park => true,
        };
    }

    fn available(section: Masked) bool {
        return section != .park or core.parking_enabled;
    }

    fn run(section: Masked, exchange: *Exchange) void {
        const bench = &exchange.bench;
        var event: ?Radio.Event = null;
        switch (section) {
            .interrupt => return interrupt(bench),
            .park => if (core.parking_enabled) {
                bench.mac.begin_service();
                defer unmask(bench);
                _ = bench.state.park(&bench.mac, bench.mac.now + 20_000) catch {};
            },
            else => _ = masked(bench, &switch (section) {
                .poll => .{ .poll = .drain },
                .call => .{ .setting = .{ .match_enabled = true } },
                .sleep => .sleep,
                .disable => .disable,
                .deinit => .deinit,
                .interrupt, .park => unreachable,
            }, &event),
        }
        exchange.drained.add(event orelse return);
    }
};

const Latch = TestMac.Timeline.Latch;

fn lost(reason: u8) Evidence {
    return .{ .bits = .{ .rx_abort = true }, .rx_reason = reason };
}

const successor: Evidence = .{ .bits = .{ .rx_sfd = true } };

/// One ACK on a costed executor: every limit of the exchange is used up.
const Plan = struct {
    kind: Kind = .engine,
    where: steps.Where = .receive,
    /// A timed TX that waits for its time.
    queued: bool = false,
    section: Masked = .interrupt,
    /// The END is found by the section's second sample.
    second: bool = false,
    /// A `poll` or a call in A, and the time of its first sample.
    idle: ?struct { section: Masked, at: Ticks } = null,
    /// After the END.
    latches: []const Latch = &.{},
    stop_late: bool = false,
};

/// The sample that finds the END.
const found_at: Ticks = 20_000 * us;
/// The clock read of the ACK step's check.
const checked_at = found_at + sample_limit;
const end_at = found_at - allowance;
const never: Ticks = std.math.maxInt(u40);

const Exchange = struct {
    bench: Bench,
    timeline: TestMac.Timeline,
    samples: [8]Ticks = undefined,
    latches: [6]Latch = undefined,
    drained: Drained = .{},

    fn prepare(self: *Exchange, plan: *const Plan) !void {
        self.* = .{ .bench = .{}, .timeline = .{ .latches = &.{}, .samples = &.{} } };
        try self.bench.start(plan.where);
        if (plan.queued) {
            const len = try self.bench.state.stage_tx(&.{ 1, 8, 7, 0x34, 0x12, 1, 0 });
            try self.bench.call(&.{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0, .timed = found_at / us + 100_000 } });
        }
        var storage: [125]u8 = undefined;
        self.bench.receive(switch (plan.kind) {
            .unsecured => steps.request(&storage, 0, steps.key_index),
            .cpu => steps.request(&storage, 2, steps.key_index),
            .engine => steps.request(&storage, 5, steps.key_index),
            .legacy, .legacy_late => &steps.legacy_poll,
        });
    }

    /// The exchange of a prepared bench, up to the unmask after its STOP or its last latch.
    fn run(self: *Exchange, plan: *const Plan) void {
        const mac = &self.bench.mac;
        mac.ack_delay_ticks = checked_at - found_at + @intFromBool(plan.kind == .legacy_late);
        var mark = checked_at + @intFromBool(plan.kind == .legacy_late);
        self.latches[0] = .{ .at = end_at, .evidence = steps.end };
        @memcpy(self.latches[1..][0..plan.latches.len], plan.latches);
        self.timeline.latches = self.latches[0 .. plan.latches.len + 1];
        self.timeline.stop_late = plan.stop_late;
        mac.timeline = &self.timeline;

        var count: usize = 0;
        // The check of a later sample ends at `B` - `L` after the one before it.
        if (plan.second) self.add(&count, checked_at - (budget - allowance));
        self.add(&count, found_at);
        if (!plan.second and plan.section != .interrupt and plan.section != .park) {
            mark += sample_limit;
            self.add(&count, mark);
        }
        if (plan.section.waits()) {
            // The first poll of the wait, and of each that a break resumes.
            mark += sample_limit;
            self.add(&count, mark);
            for (plan.latches) |latch| {
                if (latch.evidence.rx_reason == 7) self.add(&count, @max(mark, latch.at + allowance) + sample_limit);
            }
        }
        self.timeline.samples = self.samples[0..count];
        plan.section.run(self);

        var idle = plan.idle;
        while (self.bench.state.phase == .A) {
            const pending = if (self.timeline.latches.len != 0) self.timeline.latches[0].at else never;
            const irq = @max(mark + tail_limit, pending) + entry;
            var section: Masked = .interrupt;
            if (idle) |next| if (next.at < irq) {
                self.samples[0..2].* = .{ next.at, next.at + sample_limit };
                self.timeline.samples = self.samples[0..2];
                mark = next.at + sample_limit;
                section = next.section;
                idle = null;
            };
            if (section == .interrupt) {
                if (pending == never) return;
                self.samples[0] = irq;
                self.timeline.samples = self.samples[0..1];
                mark = irq;
            }
            section.run(self);
        }
    }

    fn add(self: *Exchange, count: *usize, at: Ticks) void {
        self.samples[count.*] = at;
        count.* += 1;
    }

    /// The events that no section of the exchange has taken.
    fn finish(self: *Exchange) Drained {
        self.bench.mac.timeline = null;
        self.bench.mac.ack_delay_ticks = 0;
        drain(&self.bench, &self.drained);
        return self.drained;
    }
};

/// The limit of a row, from the ACK's terminal to its STOP.
fn row_limit(terminal: Ticks) Ticks {
    const inside: Ticks = if (terminal < checked_at) entry else 0;
    return tail_limit + base_stop + allowance + inside;
}

/// Runs copies of one prepared bench.
const Sweep = struct {
    plan: Plan,
    prepared: Exchange,
    /// The slowest STOP after a terminal latched before the check, and after it.
    during: Ticks = 0,
    after: Ticks = 0,

    fn init(plan: Plan) !Sweep {
        var self: Sweep = .{ .plan = plan, .prepared = undefined };
        try self.prepared.prepare(&plan);
        return self;
    }

    /// An exchange that ends without a frame of another station.
    fn quiet(self: *Sweep, terminal: Latch) !void {
        self.plan.latches = &.{terminal};
        var exchange = self.prepared;
        errdefer std.debug.print("{any}\nSTOP at {?d}\n", .{ self.plan, exchange.timeline.stop });
        exchange.run(&self.plan);
        const stop = exchange.timeline.stop orelse return error.NoStop;
        const age = stop - terminal.at;
        try t.expect(age < row_limit(terminal.at));
        const slowest = if (terminal.at < checked_at) &self.during else &self.after;
        slowest.* = @max(slowest.*, age);
        const drained = exchange.finish();
        try t.expectEqual(0, drained.faults);
        try t.expectEqual(1, drained.frames);
        try t.expectEqual(terminal.evidence.bits.our_ack, drained.frame.?.ack_sent);
    }
};

const Finding = struct { section: Masked, second: bool };
const sections = [_]Finding{
    .{ .section = .interrupt, .second = false },
    .{ .section = .poll, .second = false },
    .{ .section = .poll, .second = true },
    .{ .section = .call, .second = false },
    .{ .section = .call, .second = true },
    .{ .section = .sleep, .second = false },
    .{ .section = .sleep, .second = true },
    .{ .section = .disable, .second = false },
    .{ .section = .deinit, .second = true },
    .{ .section = .park, .second = false },
    .{ .section = .park, .second = true },
};

test "the STOP after an ACK keeps its limit" {
    if (!core.enhanced) return error.SkipZigTest;
    try t.expectEqual(entry, sample_limit);
    try t.expect(tail_limit + base_stop + allowance < 312 * us);
    try t.expect(shortest_ack > sample_limit);
    const shortest_done = end_at + shortest_ack;

    for (sections) |from| {
        if (!from.section.available()) continue;
        for (std.enums.values(Kind)) |kind| {
            // The step is the same code with either seal.
            if (kind == .cpu and from.section != .interrupt) continue;
            const engine_only = [_]u8{ 16, 18, 19 };
            for (if (kind == .engine) &engine_only else engine_only[0..2]) |reason| {
                var sweep: Sweep = try .init(.{ .kind = kind, .section = from.section, .second = from.second });
                var at: Ticks = if (reason == 19) checked_at else end_at + 1;
                while (at < checked_at + sample_limit + 8) : (at += 1) try sweep.quiet(.{ .at = at, .evidence = lost(reason) });
                errdefer std.debug.print("{t} {} {t} reason {d}: {d} and {d} ticks\n", .{ from.section, from.second, kind, reason, sweep.during, sweep.after });
                if (from.section == .interrupt and reason != 19) try t.expect(row_limit(end_at) - sweep.during <= 2 * us);
                // A second sample leaves an abort that it just missed to the next interrupt.
                if (!from.section.waits() and from.section != .interrupt and !from.second)
                    try t.expect(row_limit(checked_at) - sweep.after <= 2 * us);
            }
            // ACK_TX_DONE, and an abort at any other time of the ACK.
            var sweep: Sweep = try .init(.{ .kind = kind, .section = from.section, .second = from.second });
            try sweep.quiet(.{ .at = shortest_done, .evidence = steps.ack_done });
            try sweep.quiet(.{ .at = shortest_done, .evidence = lost(16) });
        }
    }

    // A section in A finds nothing, or the terminal in either of its samples.
    for ([_]Kind{ .engine, .legacy }) |kind| for ([_]Masked{ .poll, .call }) |idle| for ([_]Evidence{ steps.ack_done, lost(16) }) |terminal| {
        var sweep: Sweep = try .init(.{ .kind = kind });
        var at = shortest_done - sample_limit - tail_limit;
        while (at < shortest_done + allowance + 8) : (at += 1) {
            sweep.plan.idle = .{ .section = idle, .at = at };
            try sweep.quiet(.{ .at = shortest_done, .evidence = terminal });
        }
        try t.expect(row_limit(shortest_done) - sweep.after <= 2 * us);
    };

    // Only the engine can refuse an ACK with reason 19.
    for ([_]Kind{ .unsecured, .cpu, .legacy, .legacy_late }) |kind| {
        const refusal = [_]Latch{.{ .at = checked_at + 1, .evidence = lost(19) }};
        const plan: Plan = .{ .kind = kind, .latches = &refusal };
        var exchange: Exchange = undefined;
        try exchange.prepare(&plan);
        exchange.run(&plan);
        const drained = exchange.finish();
        try t.expectEqual(1, drained.faults);
        try t.expectEqual(.producer_revocation, drained.reason);
        try t.expect(!drained.frame.?.ack_sent);
    }

    // The base check's own limit.
    for (sections) |from| for ([_]bool{ false, true }) |late| {
        if (!from.section.available()) continue;
        const done = [_]Latch{.{ .at = shortest_done, .evidence = steps.ack_done }};
        const plan: Plan = .{ .section = from.section, .second = from.second, .latches = &done, .stop_late = late };
        var exchange: Exchange = undefined;
        try exchange.prepare(&plan);
        exchange.run(&plan);
        const drained = exchange.finish();
        try t.expectEqual(stop_after_sample - @intFromBool(!late), exchange.timeline.stop.? - exchange.timeline.sampled_at);
        try t.expectEqual(@intFromBool(late), drained.faults);
        if (late) try t.expectEqual(.radio_timeout, drained.reason);
        try t.expect(drained.frame.?.ack_sent);
    };
}

test "the STOP after an ACK keeps its limit across reason 7 breaks" {
    if (!core.enhanced or !TestMac.coex_recovery) return error.SkipZigTest;
    const data_break = lost(7);
    const shortest_done = end_at + shortest_ack;
    for (sections) |from| {
        if (!from.section.available()) continue;
        for ([_]usize{ 1, 3 }) |breaks| {
            var latches: [4]Latch = undefined;
            for (latches[0..breaks], 0..) |*latch, i| latch.* = .{ .at = checked_at + (130 * @as(Ticks, @intCast(i)) + 100) * us, .evidence = data_break };
            const last_break = latches[breaks - 1].at;
            const plan: Plan = .{ .section = from.section, .second = from.second, .latches = latches[0 .. breaks + 1] };
            var prepared: Exchange = undefined;
            try prepared.prepare(&plan);
            for ([_]Evidence{ steps.ack_done, lost(16) }) |terminal| {
                // From the tick after the break on, across the resumed wait's first poll.
                var at = @max(last_break + 1, shortest_done);
                const end = at + sample_limit + 2 * allowance;
                while (at < end) : (at += 1) {
                    latches[breaks] = .{ .at = at, .evidence = terminal };
                    var exchange = prepared;
                    errdefer std.debug.print("{any}\nSTOP at {?d}\n", .{ plan, exchange.timeline.stop });
                    exchange.run(&plan);
                    const stop = exchange.timeline.stop orelse return error.NoStop;
                    // The break itself is followed by no STOP.
                    try t.expect(stop > at and stop - at < row_limit(at));
                    const drained = exchange.finish();
                    try t.expectEqual(0, drained.faults);
                    try t.expectEqual(1, drained.frames);
                    try t.expectEqual(terminal.bits.our_ack, drained.frame.?.ack_sent);
                }
            }

            // Without a terminal the ACK keeps the time that it had.
            if (!from.section.waits()) continue;
            var faulted_at: [2]u64 = undefined;
            for (&faulted_at, [_]usize{ 0, breaks }) |*at, count| {
                const silent: Plan = .{ .section = from.section, .second = from.second, .latches = latches[0..count] };
                var exchange = prepared;
                exchange.run(&silent);
                at.* = exchange.bench.mac.now;
                try t.expectEqual(null, exchange.timeline.stop);
                const drained = exchange.finish();
                try t.expectEqual(1, drained.faults);
                try t.expectEqual(.radio_timeout, drained.reason);
            }
            try t.expectEqual(faulted_at[0], faulted_at[1]);
        }
    }
}

/// A frame of another station that `plan` meets, with its SFD at `at`.
fn meet(prepared: *const Exchange, plan: *const Plan, terminal: Latch, at: Ticks, stop: Ticks) !void {
    var latches = [_]Latch{ terminal, .{ .at = at, .evidence = successor } };
    var planned = plan.*;
    planned.latches = &latches;
    var exchange = prepared.*;
    errdefer std.debug.print("{any}\nSTOP at {d}\n", .{ planned, stop });
    exchange.run(&planned);
    // STOP has retired the receiver, and the SFD never came.
    if (at > stop) exchange.timeline.latches = &.{};
    const met = at <= stop;
    const bench = &exchange.bench;
    const drained = exchange.finish();
    try t.expectEqual(@intFromBool(met), drained.faults);
    try t.expectEqual(1, drained.frames);
    const lost_ack = terminal.evidence.bits.rx_abort;
    if (lost_ack) try t.expect(!drained.frame.?.ack_sent) else try t.expect(drained.frame.?.ack_sent);
    if (!met) return;
    try t.expectEqual(.radio_timeout, drained.reason);
    try t.expectEqual(core.Phase.D, bench.state.phase);
    if (plan.where == .backoff or plan.queued) try t.expectEqual(.failed, drained.tx) else try t.expectEqual(null, drained.tx);

    // The client's recovery.
    const mac = &bench.mac;
    mac.service = .{};
    mac.begin_service();
    try bench.call(&.{ .enable = true });
    try bench.call(&.{ .receive = 11 });
    unmask(bench);
    var storage: [125]u8 = undefined;
    bench.receive(steps.request(&storage, 5, steps.key_index));
    const notifies = mac.ack_notifies;
    mac.service = steps.end;
    interrupt(bench);
    try t.expectEqual(notifies + 1, mac.ack_notifies);
    mac.service = steps.ack_done;
    interrupt(bench);
    var next: Drained = .{};
    drain(bench, &next);
    try t.expectEqual(0, next.faults);
    try t.expectEqual(1, next.frames);
    try t.expect(next.frame.?.ack_sent);
}

test "a frame that meets the STOP resets the radio once" {
    if (!core.enhanced) return error.SkipZigTest;
    const shortest_done = end_at + shortest_ack;
    const terminals = [_]Latch{
        // The slowest STOP of each row of the table of terminals.
        .{ .at = end_at + 1, .evidence = lost(18) },
        .{ .at = checked_at + 1, .evidence = lost(16) },
        .{ .at = shortest_done, .evidence = steps.ack_done },
        .{ .at = shortest_done, .evidence = lost(16) },
    };
    const Waiting = enum { nothing, backoff, queued };
    const Finder = enum { interrupt, poll, call, sleep };
    for (terminals) |terminal| for (std.enums.values(Waiting)) |waiting| for (std.enums.values(Finder)) |finder| {
        const in_wait = terminal.at >= shortest_done;
        var plan: Plan = .{
            .where = if (waiting == .backoff) .backoff else .receive,
            .queued = waiting == .queued,
        };
        switch (finder) {
            .interrupt => {},
            // Later than the ACK step, a section of its own finds the terminal.
            .poll, .call => {
                const section: Masked = if (finder == .poll) .poll else .call;
                if (in_wait) plan.idle = .{ .section = section, .at = terminal.at - 4 * us } else plan.section = section;
            },
            // Sleep ends a TX, so it has none to fail.
            .sleep => if (waiting == .nothing) {
                plan.section = .sleep;
            } else continue,
        }
        var prepared: Exchange = undefined;
        try prepared.prepare(&plan);
        const alone = [_]Latch{terminal};
        plan.latches = &alone;
        var reference = prepared;
        reference.run(&plan);
        const stop = reference.timeline.stop.?;
        try t.expect(stop - terminal.at < row_limit(terminal.at));
        var at = terminal.at;
        const step: Ticks = if (waiting == .nothing) 1 else 7;
        while (at < stop) : (at += step) try meet(&prepared, &plan, terminal, at, stop);
        for ([_]Ticks{ stop, stop + 1, terminal.at + 312 * us, terminal.at + 352 * us, end_at + 312 * us }) |edge| {
            if (edge < terminal.at) continue;
            try meet(&prepared, &plan, terminal, edge, stop);
            if (terminal.evidence.bits.our_ack and edge > stop + 1) try t.expect(edge >= terminal.at + 312 * us);
        }
        if (terminal.evidence.bits.our_ack) try t.expect(stop < terminal.at + 312 * us);
    };
}

test "an ended window owes nothing once its last frame is answered" {
    if (!core.enhanced) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.start(.window);
    const mac = &bench.mac;
    var storage: [125]u8 = undefined;
    bench.receive(steps.request(&storage, 3, steps.key_index));
    // The frame's END comes after the sample that finds the window's end.
    mac.now = mac.deadline.?;
    mac.guard = steps.end;
    mac.begin_service();
    var event: ?Radio.Event = null;
    const clears = mac.deadline_clears;
    _ = bench.state.dispatch(mac, &.{ .poll = .drain }, &event);
    try t.expectEqual(1, mac.ack_notifies);
    try t.expectEqual(core.Phase.A, bench.state.phase);
    try t.expectEqual(clears + 1, mac.deadline_clears);
    try t.expectEqual(null, mac.deadline);
    // The sample after the check waits for no comparator.
    try t.expectEqual(0, mac.compares_before_sample);
}
