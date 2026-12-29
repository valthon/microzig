//! Host model of the ACK step in which no stage is free: time advances by the
//! CPU cycles of each stage at the chip's qualified clock
//! (docs/design/esp-openthread.md proposal 17 and table 5, "The ACK step").
const std = @import("std");
const core = @import("portable_core.zig");
const ack_first = @import("portable_ack_first.zig");
const enhanced_mac = @import("portable_enhanced.zig");
const launch_costs = @import("portable_launch_costs.zig");
const steps = @import("portable_ack_step_tests.zig");
const Chip = launch_costs.Chip;
const Ticks = ack_first.Ticks;

/// CPU cycles from one mark of the step to the next. `check` is the part of
/// `notified` up to the latch of the clock read.
pub const Stages = struct {
    admitted: u64,
    parsed: u64,
    built: u64,
    sealed: u64,
    check: u64,
    notified: u64,

    fn expected(self: *const Stages) Stages {
        var out: Stages = undefined;
        inline for (@typeInfo(Stages).@"struct".field_names) |name|
            @field(out, name) = on_board(@field(self, name));
        return out;
    }

    fn sum(self: *const Stages) u64 {
        return self.admitted + self.parsed + self.built + self.sealed + self.check + self.notified;
    }
};

/// What the emulation leaves out: bus contention and the run time of the AES
/// block. The board's readings decide it.
const board_percent = 115;

fn on_board(cycles: u64) u64 {
    return std.math.divCeil(u64, cycles * board_percent, 100) catch unreachable;
}

const Cost = struct { chip: Chip, level: u3, stages: Stages };

/// Emulated cycles of the driver's code for the longest ACK to a protected
/// command, whose sender stands last in full tables.
const costs = [_]Cost{
    c6(0, 151, 635, 102),
    c6(1, 195, 704, 1543),
    c6(2, 195, 704, 1553),
    c6(3, 195, 704, 1568),
    c6(5, 195, 724, 590),
    c6(6, 195, 728, 590),
    c6(7, 195, 726, 590),
    h2(0, 151, 646, 145),
    h2(1, 195, 715, 2267),
    h2(2, 195, 715, 2277),
    h2(3, 195, 715, 2292),
    h2(5, 195, 735, 814),
    h2(6, 195, 739, 814),
    h2(7, 195, 737, 814),
};

fn c6(level: u3, parsed: u64, built: u64, sealed: u64) Cost {
    return .{ .chip = launch_costs.c6, .level = level, .stages = .{ .admitted = 591, .parsed = parsed, .built = built, .sealed = sealed, .check = 195, .notified = 201 } };
}

fn h2(level: u3, parsed: u64, built: u64, sealed: u64) Cost {
    return .{ .chip = launch_costs.h2, .level = level, .stages = .{ .admitted = 709, .parsed = parsed, .built = built, .sealed = sealed, .check = 295, .notified = 301 } };
}

/// Emulated cycles of one chip from the mark of a section in A: its last
/// sample, or the check's clock read if that is later.
const After = struct {
    /// The section's last sample finds the END, so the settlement of the
    /// longest frame follows the check.
    check: u64,
    /// The last sample finds nothing, or follows the check.
    sample: u64,
};

/// A section that leaves the ACK on air. Its tail ends at the unmask.
const Tail = struct {
    /// The interrupt without one.
    call: ?core.Call,
    /// Reads of the clock after the last sample. Each costs a few microseconds.
    clock_reads: u32 = 0,
    c6: After,
    h2: After,
};

/// The slowest with any window or TX recorded, with or without its deadline due.
const tails = [_]Tail{
    .{ .call = null, .c6 = .{ .check = 3418, .sample = 2563 }, .h2 = .{ .check = 3792, .sample = 2852 } },
    .{ .call = .{ .poll = .drain }, .c6 = .{ .check = 3812, .sample = 2959 }, .h2 = .{ .check = 4214, .sample = 3276 } },
    .{ .call = .{ .enable = true }, .c6 = .{ .check = 4072, .sample = 3219 }, .h2 = .{ .check = 4470, .sample = 3532 } },
    .{ .call = .{ .receive = 12 }, .c6 = .{ .check = 4085, .sample = 3235 }, .h2 = .{ .check = 4483, .sample = 3548 } },
    .{ .call = .{ .receive_at = .{ .channel = 12, .start = 900_000, .duration = 5_000 } }, .clock_reads = 1, .c6 = .{ .check = 4687, .sample = 4016 }, .h2 = .{ .check = 5261, .sample = 4505 } },
    .{ .call = .{ .tx = .{ .len = 0, .channel = 11, .cca = true, .max_backoffs = 4, .retries = 0 } }, .c6 = .{ .check = 4345, .sample = 3492 }, .h2 = .{ .check = 4743, .sample = 3805 } },
    // A resend, the slowest of them.
    .{ .call = .{ .tx = .{ .len = 0, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0, .timed = 900_000 } }, .c6 = .{ .check = 5136, .sample = 4292 }, .h2 = .{ .check = 5540, .sample = 4611 } },
    .{ .call = .{ .scan = .{ .channel = 11, .duration = 200 } }, .c6 = .{ .check = 4066, .sample = 3213 }, .h2 = .{ .check = 4464, .sample = 3526 } },
    .{ .call = .cca, .c6 = .{ .check = 4066, .sample = 3213 }, .h2 = .{ .check = 4464, .sample = 3526 } },
    .{ .call = .rssi, .c6 = .{ .check = 4073, .sample = 3225 }, .h2 = .{ .check = 4471, .sample = 3538 } },
    .{ .call = .{ .notify = null }, .c6 = .{ .check = 4062, .sample = 3209 }, .h2 = .{ .check = 4460, .sample = 3522 } },
    // The filter setters, the slowest of them.
    .{ .call = .{ .setting = .{ .promiscuous = true } }, .c6 = .{ .check = 4815, .sample = 3962 }, .h2 = .{ .check = 5219, .sample = 4281 } },
    .{ .call = .{ .setting = .{ .power = 3 } }, .c6 = .{ .check = 4811, .sample = 3958 }, .h2 = .{ .check = 5215, .sample = 4277 } },
    .{ .call = .{ .setting = .{ .threshold = -70 } }, .c6 = .{ .check = 4811, .sample = 3958 }, .h2 = .{ .check = 5215, .sample = 4277 } },
    .{ .call = .{ .setting = .{ .idle = true } }, .c6 = .{ .check = 4801, .sample = 3974 }, .h2 = .{ .check = 5205, .sample = 4293 } },
    .{ .call = .{ .setting = .{ .idle = false } }, .c6 = .{ .check = 4880, .sample = 4027 }, .h2 = .{ .check = 5284, .sample = 4346 } },
    .{ .call = .{ .setting = .{ .match_enabled = true } }, .c6 = .{ .check = 4811, .sample = 3958 }, .h2 = .{ .check = 5215, .sample = 4277 } },
    .{ .call = .{ .setting = .{ .match_add = .{ .extended = source } } }, .c6 = .{ .check = 4991, .sample = 4138 }, .h2 = .{ .check = 5395, .sample = 4457 } },
    .{ .call = .{ .setting = .{ .match_remove = .{ .extended = source } } }, .c6 = .{ .check = 4916, .sample = 4063 }, .h2 = .{ .check = 5320, .sample = 4382 } },
    .{ .call = .{ .setting = .{ .match_clear = .extended } }, .c6 = .{ .check = 4860, .sample = 4007 }, .h2 = .{ .check = 5264, .sample = 4326 } },
};

/// From the ACK step's check to the next sample of its section.
const next_sample = .{ .c6 = 3458, .h2 = 3894 };
/// From the mark to the first poll of the wait in which Sleep, Disable and
/// Deinit leave an ACK its time.
const first_poll = .{ .c6 = After{ .check = 3654, .sample = 2801 }, .h2 = After{ .check = 4071, .sample = 3133 } };

/// Emulated cycles of an empty `poll` whose last look finds the END: from its
/// last sample to the unmask, and from there through the vector table to the
/// sample of the interrupt that answers it. The slowest with a window recorded.
const Carried = struct { tail: u64, entry: u64 };
const carried = .{
    .c6 = Carried{ .tail = 3434, .entry = 316 },
    .h2 = Carried{ .tail = 3885, .entry = 393 },
};

/// Emulated cycles of a section that launches the longest frame, sealed by the
/// CPU, without a new sample in between: from its first sample to the one that
/// arms the watchdog, from the command to the unmask, and in all. The frame has
/// a CSL IE and goes out on pass `passes`, whose wait is in `whole`. In each an
/// open window ends and the next one, on another channel, is due.
const Launching = struct { start: u64, end: u64, whole: u64, passes: u8 };
const Launcher = enum {
    /// It retires a receiver twice: the ended window's, and the next one's.
    transmit,
    /// An interrupt, a `poll` or another call that finds the backoff slot due.
    slot,
    /// The same, but a retry without CSMA/CA is due: after the watchdog's end of
    /// the ACK wait, and after the MAC's own.
    retry,
    retry_timeout,
};
const launching = .{
    .c6 = std.EnumArray(Launcher, Launching).init(.{
        .transmit = .{ .start = 24967, .end = 1535, .whole = 34725, .passes = 1 },
        .slot = .{ .start = 14164, .end = 1939, .whole = 24367, .passes = 1 },
        .retry = .{ .start = 10145, .end = 4709, .whole = 23358, .passes = 1 },
        .retry_timeout = .{ .start = 84, .end = 7409, .whole = 17642, .passes = 1 },
    }),
    .h2 = std.EnumArray(Launcher, Launching).init(.{
        .transmit = .{ .start = 30005, .end = 1818, .whole = 49562, .passes = 2 },
        .slot = .{ .start = 11301, .end = 9961, .whole = 39527, .passes = 2 },
        .retry = .{ .start = 12630, .end = 5240, .whole = 36139, .passes = 2 },
        .retry_timeout = .{ .start = 122, .end = 8752, .whole = 28904, .passes = 2 },
    }),
};

/// Allowance for the slot check before listening: two clock reads of at most
/// 3.4 µs, as measured on the H2, one flush and the TIMER0 stop with its clear.
const slot_check_us = 32;

/// Emulated cycles of the slowest section that launches nothing, a source match
/// change, from its first sample to the unmask.
const Quiet = struct {
    /// No window is recorded and no frame found.
    alone: u64,
    /// An open window ends in it, and the next one, on another channel, is due.
    due: u64,
};
const quiet = .{
    .c6 = Quiet{ .alone = 15225, .due = 27070 },
    .h2 = Quiet{ .alone = 17961, .due = 32813 },
};

/// Proposal 17, "The STOP after an ACK".
const sample_us = 64;
const tail_us = 96;
/// From the ACK's terminal to the first SFD of a station that then begins its
/// CCA, as measured on an nRF52840, and the base driver's own share of it.
const earliest_sfd_us = 312;
const base_stop_us = 192;

/// The time that `core.TestMac` lets the step take.
pub const Clock = struct {
    cycles_per_tick: u64,
    stages: Stages,
    /// Cycles past the last whole tick.
    cycles: u64 = 0,
    /// The clock read of the check.
    checked: Ticks = 0,

    pub fn spend(self: *Clock, cycles: u64) Ticks {
        const total = self.cycles + cycles;
        self.cycles = total % self.cycles_per_tick;
        return @intCast(total / self.cycles_per_tick);
    }
};

const t = std.testing;
const ticks_per_us = ack_first.ticks_per_us;
const source = [8]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };

/// A protected command from an extended address, with a PAN of its own.
fn request(out: *[64]u8, level: u3) []const u8 {
    var len: usize = 0;
    const fields = [_][]const u8{
        &.{ if (level != 0) 0x2b else 0x23, 0xe8, 9, 0x34, 0x12, 1, 0, 0x35, 0x12 },
        &source,
        if (level != 0) &.{ 8 | @as(u8, level), 0, 0, 0, 0, steps.key_index } else &.{},
        &.{7},
    };
    for (fields) |field| {
        @memcpy(out[len..][0..field.len], field);
        len += field.len;
    }
    const mic = if (level == 0) 0 else @as(usize, 2) << @as(u2, @truncate(level));
    @memset(out[len..][0..mic], 0x5a);
    return out[0 .. len + mic];
}

const Case = struct {
    cost: *const Cost,
    place: steps.Place,
    /// Where in a microsecond the sample's clock read falls.
    phase: u4 = 0,
    /// Cycles past that tick.
    offset: u64 = 0,
    /// An interruption of the step.
    stall: Ticks = 0,
};

/// One ACK. Returns the ticks from the sample that dates its END to the check.
fn answer(case: Case, notified: bool) !Ticks {
    errdefer std.debug.print("h2={} level {d} {t} phase {d} offset {d} stall {d}\n", .{ case.cost.chip.is_h2, case.cost.level, case.place, case.phase, case.offset, case.stall });
    var bench: steps.Bench = .{};
    const level = case.cost.level;
    const extension = bench.state.extension();
    extension.security.csl = .{ .period = 625, .peer = .{ .short = 0xfffe, .extended = source } };
    extension.security.probes[15] = .{ .peer = .{ .short = 0xfffe, .extended = source }, .metrics = .{ .lqi = true, .link_margin = true, .rssi = false } };
    extension.peers.rebuild(&extension.security);
    try bench.start(.receive);
    const mac = &bench.mac;
    var storage: [64]u8 = undefined;
    bench.receive(request(&storage, level));
    mac.clock_ticks = case.phase;
    mac.ack_costs = .{ .cycles_per_tick = case.cost.chip.cycles_per_tick, .stages = case.cost.stages.expected(), .cycles = case.offset };
    mac.ack_delay_ticks = case.stall;
    const start = mac.raw_ticks();
    if (case.place == .second) {
        // The END is latched just after the first dispatch has read the
        // latches, and the way to a guard is the work in between.
        mac.begin_service();
        bench.state.dispatch_interrupt(mac);
        mac.set_ticks(start + @as(Ticks, @intCast(case.cost.chip.close / case.cost.chip.cycles_per_tick)));
        mac.service = steps.end;
        bench.state.dispatch_interrupt(mac);
    } else try bench.sample(case.place, steps.end);
    try t.expectEqual(null, mac.witness.failure);
    try t.expectEqual(@intFromBool(notified), mac.ack_notifies);
    if (notified) try t.expectEqual(ack_first.max_header_len + @as(u32, if (level == 0) 0 else @as(u32, 2) << @as(u2, @truncate(level))) + 2 - @as(u32, if (level == 0) 6 else 0), bench.state.outgoing_ack[ack_first.phr_at]);
    const age = mac.ack_costs.?.checked - start;
    bench.finish_ack();
    const frame = (try bench.drain()).frame orelse return error.FrameLost;
    try t.expectEqual(notified, frame.ack_sent);
    if (level == 0) {
        try t.expectEqual(null, frame.ack_security);
    } else try t.expectEqual(steps.first_counter, frame.ack_security.?.frame_counter);
    return age;
}

test "every enhanced ACK fits its budget" {
    if (!core.enhanced) return error.SkipZigTest;
    for (&costs) |*cost| for ([_]steps.Place{ .interrupt, .second, .guard }) |place| for (0..ticks_per_us) |phase| {
        const last_offset = cost.chip.cycles_per_tick - 1;
        for ([_]u64{ 0, last_offset }) |offset| {
            var case: Case = .{ .cost = cost, .place = place, .phase = @intCast(phase), .offset = offset };
            const age = try answer(case, true);
            // The check answers up to its limit, and not one tick later.
            case.stall = place.limit() - age;
            try t.expectEqual(place.limit(), try answer(case, true));
            case.stall += 1;
            _ = try answer(case, false);
        }
    };
}

test "the ACK step keeps the margin over its cost at every level" {
    if (!enhanced_mac.enabled) return error.SkipZigTest;
    const us = std.time.ns_per_us;
    const with_margin = launch_costs.with_margin;
    for (&costs) |*cost| {
        const step = with_margin(cost.chip.ns(cost.stages.expected().sum()));
        errdefer std.debug.print("h2={} level {d}: {d} ns\n", .{ cost.chip.is_h2, cost.level, step });
        try t.expect(step <= steps.Place.interrupt.limit() / ticks_per_us * us);
        // An END just after the sample of a service that goes on to the guard
        // of its window's close.
        const close = with_margin(cost.chip.ns(cost.chip.close));
        try t.expect(close + step <= steps.Place.guard.limit() / ticks_per_us * us);
    }
}

test "an END in the tail of an empty poll is answered at every level" {
    if (!enhanced_mac.enabled) return error.SkipZigTest;
    const us = std.time.ns_per_us;
    for (&costs) |*cost| {
        const way = if (cost.chip.is_h2) carried.h2 else carried.c6;
        const waited = margin_ns(&cost.chip, way.tail + way.entry);
        const step = launch_costs.with_margin(cost.chip.ns(cost.stages.expected().sum()));
        errdefer std.debug.print("h2={} level {d}: {d} and {d} ns\n", .{ cost.chip.is_h2, cost.level, waited, step });
        // The END is dated one allowance ahead of the poll's last sample.
        try t.expect(waited + step <= steps.Place.guard.limit() / ticks_per_us * us);
    }
}

/// What the radio deadline waits for while a section runs in A. A section has
/// no time for any of it.
const Recorded = enum {
    nothing,
    pending_window,
    open_window,
    queued_tx,
    /// Its deadline falls due at the start of the section.
    due_window,

    const due_in_us = 2_000;

    fn prepare(recorded: Recorded, bench: *steps.Bench) !void {
        try bench.start(if (recorded == .open_window) .window else .receive);
        const now = bench.mac.now;
        switch (recorded) {
            .nothing, .open_window => {},
            .pending_window => try bench.call(&.{ .receive_at = .{ .channel = 12, .start = now + 800_000, .duration = 5_000 } }),
            .due_window => try bench.call(&.{ .receive_at = .{ .channel = 12, .start = now + due_in_us, .duration = 5_000 } }),
            .queued_tx => {
                const len = try bench.state.stage_tx(&short_frame);
                try bench.call(&.{ .tx = .{ .len = len, .channel = 11, .cca = false, .max_backoffs = 0, .retries = 0, .timed = now + 800_000 } });
            },
        }
        try t.expectEqual(recorded == .nothing, bench.mac.deadline == null);
    }

    fn begin_section(recorded: Recorded, mac: *core.TestMac) void {
        if (recorded == .due_window) mac.now += due_in_us;
        mac.begin_service();
    }
};

const short_frame = [_]u8{ 1, 8, 7, 0x34, 0x12, 1, 0 };

/// Where the END of the frame that a section in A belongs to is found.
const Found = enum { before, by_service, by_decision };

/// Run one section of `tail` and return whether a sample followed the check in it.
fn leaves_on_air(tail: *const Tail, found: Found, recorded: Recorded) !bool {
    errdefer std.debug.print("{t} with {t}\n", .{ found, recorded });
    var bench: steps.Bench = .{};
    try recorded.prepare(&bench);
    const mac = &bench.mac;
    var storage: [125]u8 = undefined;
    bench.receive(steps.request(&storage, 3, steps.key_index));
    mac.ack_costs = .{ .cycles_per_tick = launch_costs.c6.cycles_per_tick, .stages = costs[3].stages };
    if (found == .before) try bench.sample(.interrupt, steps.end);
    const arms = mac.deadline_arms;
    recorded.begin_section(mac);
    switch (found) {
        .before => {},
        .by_service => mac.service = steps.end,
        .by_decision => mac.decision = steps.end,
    }
    if (tail.call) |listed| {
        var call = listed;
        // The queued frame holds the staging, so that `transmit` ends there.
        if (call == .tx and recorded != .queued_tx) call.tx.len = try bench.state.stage_tx(&short_frame);
        var event: ?@import("drivers").base.IEEE802154_Radio.Event = null;
        const reply = bench.state.dispatch(mac, &call, &event);
        const timed = call == .tx and call.tx.timed != null;
        if (recorded != .queued_tx and (timed or call == .receive_at)) try t.expectEqual(core.Reply.ok, reply);
    } else bench.state.dispatch_interrupt(mac);
    mac.end_service(&bench.state, .call);
    try t.expectEqual(core.Phase.A, bench.state.phase);
    try t.expectEqual(1, mac.ack_notifies);
    try t.expectEqual(tail.clock_reads, mac.clocks);
    // Nor has the way from the step to the next sample room for a clock read.
    if (found == .by_service and tail.call != null) {
        try t.expectEqual(0, mac.clocks_before_sample);
        try t.expectEqual(0, mac.compares_before_sample);
    }
    // The service before the END was in R, and may arm the deadline.
    if (found != .by_decision) try t.expectEqual(arms, mac.deadline_arms);
    return mac.tail.sampled_at >= mac.ack_costs.?.checked;
}

fn margin_ns(chip: *const Chip, cycles: u64) u64 {
    return launch_costs.with_margin(chip.ns(on_board(cycles)));
}

test "every tail in A fits its limit" {
    if (!core.enhanced) return error.SkipZigTest;
    const us = std.time.ns_per_us;
    for (&tails) |*tail| {
        errdefer std.debug.print("{any}\n", .{tail.call});
        // What the driver does after the check decides which cost applies.
        for (std.enums.values(Recorded)) |recorded| {
            try t.expect(try leaves_on_air(tail, .before, recorded));
            if (tail.call == null) {
                try t.expect(!try leaves_on_air(tail, .by_service, recorded));
            } else {
                try t.expect(try leaves_on_air(tail, .by_service, recorded));
                try t.expect(!try leaves_on_air(tail, .by_decision, recorded));
            }
        }
        for ([_]*const Chip{ &launch_costs.c6, &launch_costs.h2 }, [_]After{ tail.c6, tail.h2 }) |chip, after| {
            const check = margin_ns(chip, after.check);
            const sample = margin_ns(chip, after.sample);
            errdefer std.debug.print("h2={}: {d} and {d} ns\n", .{ chip.is_h2, check, sample });
            try t.expect(check <= tail_us * us);
            try t.expect(sample <= tail_us * us);
        }
    }
    try t.expect(tail_us + base_stop_us + ack_first.sample_allowance_us < earliest_sfd_us);
}

test "every later sample in A keeps the sample limit" {
    if (!core.enhanced) return error.SkipZigTest;
    const us = std.time.ns_per_us;
    const allowance = ack_first.sample_allowance_us * us;
    inline for (.{ &launch_costs.c6, &launch_costs.h2 }, .{ "c6", "h2" }) |chip, name| {
        const polled: After = @field(first_poll, name);
        try t.expect(margin_ns(chip, @field(next_sample, name)) <= sample_us * us);
        try t.expect(margin_ns(chip, polled.check) <= sample_us * us);
        // A sample's clock read follows its look at the latches.
        try t.expect(margin_ns(chip, polled.sample) + allowance <= sample_us * us);
    }
    // The way to the wait has no room for a clock read of its own.
    for ([_]steps.Place{ .decision, .guard }) |place| for (std.enums.values(Recorded)) |recorded| {
        errdefer std.debug.print("{t} with {t}\n", .{ place, recorded });
        var bench: steps.Bench = .{};
        try recorded.prepare(&bench);
        var storage: [125]u8 = undefined;
        bench.receive(steps.request(&storage, 3, steps.key_index));
        recorded.begin_section(&bench.mac);
        try bench.sample(place, steps.end);
        try t.expectEqual(1, bench.mac.ack_notifies);
        try t.expectEqual(1, bench.mac.ack_waits);
        try t.expectEqual(0, bench.mac.clocks_before_wait);
    };
}

test "a section that launches an untimed TX fits its limit" {
    if (!enhanced_mac.enabled) return error.SkipZigTest;
    const us = std.time.ns_per_us;
    const pass_us = enhanced_mac.tx_preparation_lead_us + enhanced_mac.tx_command_late_tolerance_us;
    const around_us = enhanced_mac.tx_section_start_us + enhanced_mac.tx_section_end_us;
    inline for (.{ &launch_costs.c6, &launch_costs.h2 }, .{ launching.c6, launching.h2 }) |chip, costs_of| {
        for (std.enums.values(Launcher)) |launcher| {
            const cost = costs_of.get(launcher);
            errdefer std.debug.print("h2={} {t}\n", .{ chip.is_h2, launcher });
            const start = margin_ns(chip, cost.start);
            const end = margin_ns(chip, cost.end);
            if (launcher == .transmit) {
                try t.expect(start <= enhanced_mac.tx_section_start_us * us);
                try t.expect(end <= enhanced_mac.tx_section_end_us * us);
            } else try t.expect(start + end <= around_us * us);
            // A second pass follows the whole wait of the first.
            const limit: u64 = if (cost.passes == 1) enhanced_mac.tx_section_us else around_us + enhanced_mac.tx_launch_steps_us + 2 * pass_us;
            try t.expect(margin_ns(chip, cost.whole) <= limit * us);
            // A slot that falls due before the section listens again: the
            // launch then has no arm to retire. The flush, the check's clock
            // read, the TIMER0 stop and the watchdog's sample come between.
            if (launcher == .slot) {
                const before = if (chip.is_h2) quiet.h2.alone else quiet.c6.alone;
                try t.expect(margin_ns(chip, before + cost.whole - cost.start) + slot_check_us * us <= limit * us);
            }
        }
    }
}

test "a section that launches no TX fits its limit" {
    if (!enhanced_mac.enabled) return error.SkipZigTest;
    const us = std.time.ns_per_us;
    inline for (.{ &launch_costs.c6, &launch_costs.h2 }, .{ quiet.c6, quiet.h2 }) |chip, cost| {
        try t.expect(margin_ns(chip, cost.alone) <= enhanced_mac.call_section_us * us);
        try t.expect(margin_ns(chip, cost.due - cost.alone) <= enhanced_mac.due_work_us * us);
        try t.expect(margin_ns(chip, cost.due) <= enhanced_mac.section_us * us);
    }
}
