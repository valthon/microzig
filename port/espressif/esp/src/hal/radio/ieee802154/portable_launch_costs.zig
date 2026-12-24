//! Host model of a timed launch in which no step is free: time advances by the
//! measured CPU cycles of each step at the chip's qualified clock
//! (docs/design/esp-openthread.md, test plan and table 5).
const std = @import("std");
const Radio = @import("drivers").base.IEEE802154_Radio;
const enhanced_mac = @import("portable_enhanced.zig");

pub const ticks_per_us = 16;

/// CPU cycles of each step, the slowest reading of each on real launches.
pub const Chip = struct {
    is_h2: bool,
    /// Cycles in one SYSTIMER tick, 1/16 us, at the qualified CPU clock.
    cycles_per_tick: u64,
    /// The interrupt's service up to the far stage.
    service: u64,
    /// Retirement of a quiet RX owner.
    retire: u64,
    configure: u64,
    /// Preparation of the longest frame with a CSL IE.
    prepare: std.EnumArray(enhanced_mac.Seal, u64),
    /// The clock sample that arms an untimed TX's watchdog to the one that
    /// plans its first preparation pass, with the end of the retirement
    /// before it, so an upper bound.
    launch: u64,
    route: u64,
    /// The clock read before the timer writes, and the one after them, which
    /// also waits for those writes.
    now1: u64,
    now2: u64,
    timer1: u64,
    timer0: u64,
    /// The interrupt's entry to a window's RX_START.
    window: u64,
    /// The interrupt's entry to the guard sample of a window's close.
    close: u64,
    /// `transmit` of the longest secured frame with a cold cache, its masked
    /// sections in flash too: an upper estimate from the emulation, not a reading.
    admission: u64,

    pub fn us(chip: *const Chip, count: u64) u64 {
        return count * ticks_per_us * chip.cycles_per_tick;
    }

    pub fn ns(chip: *const Chip, cycles: u64) u64 {
        return std.math.divCeil(u64, cycles * std.time.ns_per_us, chip.us(1)) catch unreachable;
    }
};

/// ESP32-C6 at 80 MHz.
pub const c6: Chip = .{ .is_h2 = false, .cycles_per_tick = 5, .service = 3658, .retire = 6391, .configure = 2395, .prepare = .init(.{ .unsecured = 975, .mic = 3532, .engine = 1703 }), .launch = 9715, .route = 222, .now1 = 240, .now2 = 266, .timer1 = 84, .timer0 = 73, .window = 7145, .close = 4605, .admission = 46_800 };
/// ESP32-H2 at 96 MHz.
pub const h2: Chip = .{ .is_h2 = true, .cycles_per_tick = 6, .service = 3796, .retire = 7126, .configure = 2689, .prepare = .init(.{ .unsecured = 1062, .mic = 5067, .engine = 2139 }), .launch = 12426, .route = 377, .now1 = 325, .now2 = 372, .timer1 = 102, .timer0 = 123, .window = 8250, .close = 5154, .admission = 77_600 };
pub const chips = [_]Chip{ c6, h2 };

pub fn of(is_h2: bool) Chip {
    return if (is_h2) h2 else c6;
}

/// An executor for `timed_launch` on that time.
pub const Launch = struct {
    chip: *const Chip,
    /// Time in CPU cycles.
    cycles: u64,
    /// An interruption between `now1` and the TIMER0 start write.
    stall_before_start: u64 = 0,
    /// An interruption between the start write and `now2`.
    stall_after_start: u64 = 0,
    clock_fault: bool = false,
    reads: u8 = 0,
    ticks: u64 = 0,
    started: ?u64 = null,
    delay_us: u32 = 0,
    halted: bool = false,
    marks: [3]?enhanced_mac.LaunchMark = @splat(null),
    /// A measuring image's skew limit.
    limit_us: u32 = enhanced_mac.timed_launch_skew_us,

    pub fn launch_skew_limit_us(self: *const Launch) u32 {
        return self.limit_us;
    }

    pub fn mark_launch(self: *Launch, comptime point: enhanced_mac.LaunchMark) void {
        for (&self.marks) |*mark| if (mark.* == null) {
            mark.* = point;
            return;
        };
    }

    /// The time of a clock read is that of its last latch, and the whole
    /// cost of the read comes before it.
    pub fn clock(self: *Launch) u64 {
        self.cycles += if (self.reads == 0) self.chip.now1 else self.chip.now2;
        self.reads += 1;
        self.ticks = self.cycles / self.chip.cycles_per_tick;
        return self.ticks / ticks_per_us;
    }

    pub fn clock_phase(self: *const Launch) u4 {
        return @intCast(self.ticks % ticks_per_us);
    }

    pub fn launch_route(self: *Launch, _: bool, _: bool) void {
        self.cycles += self.chip.route;
    }

    pub fn launch_timers(self: *Launch, delay0: u32, _: u32, _: u32) void {
        self.cycles += self.chip.timer1 + self.stall_before_start + self.chip.timer0;
        self.started = self.cycles;
        self.delay_us = delay0;
        self.cycles += self.stall_after_start;
    }

    /// The overflow latch, once TIMER0 is stopped.
    pub fn launch_halt(self: *Launch, _: bool) bool {
        self.halted = true;
        return self.cycles >= self.overflow();
    }

    /// The overflow without the prescaler's cut, the latest it can come.
    fn overflow(self: *const Launch) u64 {
        return self.started.? + self.chip.us(self.delay_us);
    }

    /// The `now2` read against the floored `now1`, what the skew check charges.
    fn charge(self: *const Launch) u64 {
        return self.ticks - start_us * ticks_per_us;
    }
};

const start_us: u64 = 10_000;

const Outcome = struct {
    result: enhanced_mac.TimedLaunch,
    launch: Launch,

    /// CPU cycles from the launch tick to the overflow, at the latest.
    fn lateness(self: *const Outcome) u64 {
        return self.launch.overflow() - self.launch.chip.us(start_us + self.launch.delay_us);
    }
};

const Stall = struct {
    ahead_us: u64 = 500,
    before: u64 = 0,
    after: u64 = 0,
    limit_us: u32 = enhanced_mac.timed_launch_skew_us,
};

/// One launch whose `now1` latch falls on `phase` 1/16 us past a microsecond,
/// anywhere inside that tick (`offset`, in cycles).
fn run(chip: *const Chip, phase: u64, offset: u64, stall: Stall) Outcome {
    const now1 = chip.us(start_us) + phase * chip.cycles_per_tick + offset;
    var launch: Launch = .{
        .chip = chip,
        .cycles = now1 - chip.now1 - chip.route,
        .stall_before_start = stall.before,
        .stall_after_start = stall.after,
        .limit_us = stall.limit_us,
    };
    const result = enhanced_mac.timed_launch(&launch, false, start_us + stall.ahead_us, 100, 0);
    return .{ .result = result, .launch = launch };
}

const TimedLaunch = enhanced_mac.TimedLaunch;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "an undisturbed timed launch is armed at every clock phase when its steps cost their measured time" {
    const bound = enhanced_mac.tx_at_lateness_us orelse return error.SkipZigTest;
    for (&chips) |*chip| for (0..ticks_per_us) |phase| for (0..chip.cycles_per_tick) |offset| {
        const outcome = run(chip, phase, offset, .{});
        expectEqual(TimedLaunch.armed, outcome.result) catch |err| {
            std.debug.print("h2={} phase={d}: now2 - floor(now1) = {d}/16 us\n", .{ chip.is_h2, phase, outcome.launch.charge() });
            return err;
        };
        // The prescaler can cut a microsecond from the count: not early even then.
        try expect(outcome.lateness() >= chip.us(1));
        try expect(outcome.lateness() < chip.us(bound));
    };
}

test "a stall before or after the start write stops a timed launch once it passes the skew limit" {
    const bound = enhanced_mac.tx_at_lateness_us orelse return error.SkipZigTest;
    const limit = enhanced_mac.timed_launch_skew_us * ticks_per_us;
    for (&chips) |*chip| for (0..ticks_per_us) |phase| for ([_]bool{ true, false }) |before| {
        errdefer std.debug.print("h2={} phase={d} before={}\n", .{ chip.is_h2, phase, before });
        const room = (limit - run(chip, phase, 0, .{}).launch.charge()) * chip.cycles_per_tick;
        const last = run(chip, phase, 0, if (before) .{ .before = room } else .{ .after = room });
        try expectEqual(limit, last.launch.charge());
        try expectEqual(TimedLaunch.armed, last.result);
        try expect(last.lateness() < chip.us(bound));
        const over = room + chip.cycles_per_tick;
        const late = run(chip, phase, 0, if (before) .{ .before = over } else .{ .after = over });
        try expectEqual(TimedLaunch.skew_clear, late.result);
        try expect(late.launch.halted);
    };
}

test "only a stall after the start write lets TIMER0 overflow before the skew check stops it" {
    if (!enhanced_mac.enabled) return error.SkipZigTest;
    const margin = enhanced_mac.timed_launch_margin_us;
    for (&chips) |*chip| for (0..ticks_per_us) |phase| {
        const before = run(chip, phase, 0, .{ .ahead_us = margin, .before = chip.us(1_000) });
        try expectEqual(TimedLaunch.skew_clear, before.result);
        // Even with a microsecond for the stop write, and one cut from the count.
        try expect(before.launch.cycles + chip.us(2) <= before.launch.overflow());
        const after = run(chip, phase, 0, .{ .ahead_us = margin, .after = chip.us(1_000) });
        try expectEqual(TimedLaunch.skew_stopped, after.result);
        try expectEqual(TimedLaunch.refused, run(chip, phase, 0, .{ .ahead_us = margin - 1 }).result);
    };
}

test "a measuring executor's skew limit replaces the driver's and its marks follow the call" {
    if (!enhanced_mac.enabled) return error.SkipZigTest;
    for (&chips) |*chip| for ([_]u32{ 1, 1_000 }, [_]TimedLaunch{ .skew_clear, .armed }) |limit_us, expected| {
        const outcome = run(chip, 0, 0, .{ .before = chip.us(20), .limit_us = limit_us });
        try expectEqual(expected, outcome.result);
        try std.testing.expectEqualSlices(?enhanced_mac.LaunchMark, &.{ .routed, .now1, .now2 }, &outcome.launch.marks);
    };
}

/// The margin rule of esp-openthread.md table 5 for the driver's own steps.
pub fn with_margin(cost_ns: u64) u64 {
    return cost_ns * 11 / 10;
}

test "every budget keeps the margin over its slowest measured cost" {
    if (!enhanced_mac.enabled) return error.SkipZigTest;
    const us = std.time.ns_per_us;
    // A limit on the image's masks, not a reading: it takes no margin.
    const latency = enhanced_mac.irq_entry_allowance_us * us;
    const preparation = enhanced_mac.tx_preparation_lead_us * us;
    const margin = enhanced_mac.timed_launch_margin_us * us;
    // Either chip's slowest, since the constants serve both.
    var slowest: struct { launch: u64 = 0, service: u64 = 0, retire: u64 = 0, configure: u64 = 0, route: u64 = 0, now1: u64 = 0, window: u64 = 0, close: u64 = 0, admission: u64 = 0 } = .{};
    for (&chips) |*chip| {
        errdefer std.debug.print("h2={}\n", .{chip.is_h2});
        inline for (@typeInfo(@TypeOf(slowest)).@"struct".field_names) |name|
            @field(slowest, name) = @max(@field(slowest, name), chip.ns(@field(chip, name)));
        // The last tick of a microsecond is charged for the whole of it.
        const charge = chip.ns(chip.timer1 + chip.timer0 + chip.now2) + us;
        try expect(with_margin(charge) <= enhanced_mac.timed_launch_skew_us * us);
        // The stop write with its fence, and the count's cut by the prescaler.
        try expect(with_margin(chip.ns(chip.now2) + 2 * us) <= margin);
        // The command's compare is in whole microseconds.
        try expect(with_margin(chip.ns(chip.now1)) + us <= enhanced_mac.tx_command_late_tolerance_us * us);
        for (std.enums.values(enhanced_mac.Seal)) |seal|
            try expect(with_margin(chip.ns(chip.prepare.get(seal))) <= preparation);
    }
    const work = with_margin(slowest.service + slowest.retire + slowest.configure + slowest.route + slowest.now1);
    try expect(work <= enhanced_mac.timed_stage_work_us * us);
    try expect(latency + work + preparation + margin <= enhanced_mac.timed_stage_lead_us * us);
    try expect(with_margin(slowest.admission) <= enhanced_mac.timed_admission_us * us);
    const command = with_margin(slowest.launch) + 2 * (preparation + enhanced_mac.tx_command_late_tolerance_us * us);
    try expect(command <= enhanced_mac.tx_launch_reserve_us * us);
    try expect(with_margin(slowest.launch) <= enhanced_mac.tx_launch_steps_us * us);
    const window = latency + with_margin(slowest.window);
    try expect(window <= enhanced_mac.window_service_guard_us * us);
    try expect(enhanced_mac.rx_ramp_us * us + window <= enhanced_mac.window_open_lead_us * us);
    try expect(latency + with_margin(slowest.close) <= enhanced_mac.window_close_latency_us * us);
    try expect(enhanced_mac.window_open_lead_us <= Radio.receive_at_handover_us);
}

test "an untimed CSL command is issued on its first poll at or past the target, wherever the polls fall" {
    // Each poll takes one clock read and nothing between two reads.
    const Poll = struct {
        chip: *const Chip,
        cycles: u64,

        pub fn read(self: *@This()) ?u64 {
            self.cycles += self.chip.now1;
            return self.cycles / self.chip.us(1);
        }
    };
    const target = start_us;
    // The polls repeat after one read, so this shifts them through every place.
    for (&chips) |*chip| for (0..chip.now1) |phase| {
        var poll: Poll = .{ .chip = chip, .cycles = chip.us(target - 20) + phase };
        errdefer std.debug.print("h2={} phase={d}\n", .{ chip.is_h2, phase });
        try expectEqual(enhanced_mac.TxCommand.issued, enhanced_mac.await_tx_command(&poll, target));
    };
}
