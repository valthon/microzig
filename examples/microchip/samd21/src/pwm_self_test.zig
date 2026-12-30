//! Reads the pads of a PWM with the CPU while the driver starts, changes and stops it.
//! See README.md for the checks and the record, and docs/design/samd21-pwm.md for the driver.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const checks = @import("sleep_checks.zig");
const crash_report = @import("crash_report.zig");
const standby = @import("standby_checks.zig");
const stopping_panic = @import("stopping_panic.zig");
const trigger_timer = @import("trigger_timer.zig");
const usb_console = @import("usb_console.zig");
const PlannedResets = @import("planned_resets.zig").PlannedResets;
const hal = microzig.hal;
const board = microzig.board;
const nec = microzig.drivers.ir.nec;
const p = microzig.chip.peripherals;

pub const panic = stopping_panic.Panic(Bridge.stop, end_panic);
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .DMAC = .{ .c = hal.dmac.interrupt },
        .RTC = .{ .c = hal.rtc.interrupt },
        .TC3 = .{ .c = Receiver.interrupt },
        .TC4 = .{ .c = timer_interrupt },
        .USB = self_test.usb_interrupt,
        .WDT = .{ .c = hal.watchdog.interrupt },
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u5) {
    ends,
    rates,
    steady,
    set_duty,
    set_duties,
    overwritten,
    interrupted,
    call_time,
    synchronization,
    handover,
    stop,
    stop_in_handler,
    claims,
    standby,
    // After the reset that ends the panic.
    panic,
    prescalers,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    prescalers,
    ends,
    rates,
    steady,
    set_duty,
    set_duties,
    overwritten,
    interrupted,
    synchronization,
    handover,
    stop_in_handler,
    claims,
    // USB is off from here on.
    standby,
    panic,
    record,
    blink,
};

const One = hal.pwm.Pwm(.tcc0, .{ null, .{ .pin = board.a1 }, null, null });
const Bridge = hal.pwm.Pwm(.tcc1, .{ .{ .pin = board.a2 }, .{ .pin = board.a3 } });
const Led = LedPwm(false, false);

fn LedPwm(comptime inverted: bool, comptime idle_high: bool) type {
    return hal.pwm.Pwm(.tcc2, .{ null, .{ .pin = board.red_led, .inverted = inverted, .idle_high = idle_high } });
}

const Transmitter = hal.infrared.Transmitter(.{ .pin = board.ir_tx });
const Receiver = hal.infrared.Receiver(.{ .pin = board.ir_rx });

const magic = 0x31325750; // "PW21"
const cycles_per_us = hal.clocks.main_hz / 1_000_000;

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 2,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// `DSU.DID`, with the revision of the silicon.
    device: u32 = 0,
    /// `Code` of the first error, and the step that it came in.
    first_error: u8 = 0,
    first_error_step: u8 = 0,
    /// CPU cycles between two reads of the pads, at most.
    longest_step: u16 = 0,
    /// Of A1, A2 and the red LED, for each of `end_duties`.
    ends: [3][end_duties.len]End = @splat(@splat(.{})),
    /// CPU cycles, for each of `rates_hz`.
    rates: [3][rates_hz.len]Deviation = @splat(@splat(.{})),
    wrong_rates: u16 = 0,
    steady_edges: u16 = 0,
    set_duty: Changes = .{},
    set_duties: Changes = .{},
    overwritten: Changes = .{},
    /// Pulses during changes by a handler, those with its duties, and others that nobody has asked for.
    interrupted_pulses: u16 = 0,
    handler_pulses: u16 = 0,
    interrupted_wrong: u16 = 0,
    /// CPU cycles at most: `set_duty`, `set_duties`, and SYNCBUSY after a write at the prescalers 1 and 1024.
    set_duty_cycles: u16 = 0,
    set_duties_cycles: u16 = 0,
    busy_cycles: [2]u16 = @splat(0),
    /// Edges up to the first pulse, for each `Handover`.
    start_edges: [handovers.len]u8 = @splat(0xff),
    /// A bit for each `Handover` whose first pulses were wrong.
    wrong_handovers: u8 = 0,
    /// The same for its `stop`.
    wrong_stops: u8 = 0,
    /// Rounds in which `start` returned `Stopped`, and rounds in which the pads were not at rest or a call was wrong.
    stopped_starts: u16 = 0,
    wrong_handler_stops: u16 = 0,
    /// Of `STATUS` of TCC1 after all calls of `set_duties`.
    update_faults: u8 = 0,
    received: u8 = 0,
    /// `power.Holds` of the sleeps during a PWM.
    held_by: u16 = 0,
    /// The levels at the first read after the panic handler's `stop`, and the edges after it.
    panic_levels: u8 = 0xff,
    panic_edges: u8 = 0xff,
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

var record: Record = .{};

const Code = enum(u8) {
    ok,
    other,
    Busy,
    InvalidDuty,
    InvalidRate,
    Stopped,
    Timeout,
    WrongMode,
    ChannelInUse,
    ChannelLocked,
};

fn code_of(result: anytype) Code {
    return if (result) |_| .ok else |err| switch (err) {
        inline else => |e| if (@hasField(Code, @errorName(e))) @field(Code, @errorName(e)) else .other,
    };
}

/// Keeps the first error, and returns whether there was none.
fn ok(result: anytype) bool {
    const code = code_of(result);
    if (code != .ok and record.first_error == 0) {
        record.first_error = @backingInt(code);
        record.first_error_step = @intCast(@backingInt(current_step));
    }
    return code == .ok;
}

var current_step: Step = .startup;

fn enter(step: Step) void {
    current_step = step;
    standby.enter(step);
}

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

const planned_resets = PlannedResets(Step, Record);

/// What the panic handler has seen. In RAM that the linker leaves out.
const Panicked = extern struct {
    levels: u32 = 0xff,
    edges: u32 = 0xff,

    comptime {
        std.debug.assert(@sizeOf(Panicked) <= planned_resets.rest_size);
    }
};
const panicked: *volatile Panicked = @ptrFromInt(planned_resets.rest_address);

var has_panicked = false;

pub fn init() void {
    if (planned_resets.take()) |last| {
        record = last.record;
        has_panicked = true;
    }
    self_test.init(.{ .name = "pwm", .magic = magic, .console = .windows });
}

pub fn main() void {
    if (has_panicked) {
        record.panic_levels = self_test.narrow(u8, panicked.levels);
        record.panic_edges = self_test.narrow(u8, panicked.edges);
        mark(.panic, hal.reset.cause() == .watchdog and record.panic_levels == 0 and record.panic_edges == 0);
        self_test.finish(Step, &record, self_test.all_checks(Check), true);
    }
    self_test.region.erase_row(self_test.row) catch {};
    record.device = p.DSU.DID.raw;
    // For `stop_timer`, which comes after every check.
    _ = ok(checks.start_timer(.DIV1));
    inline for (.{
        .{ Step.prescalers, Check.prescalers, stops_with_each_prescaler },
        .{ Step.ends, Check.ends, has_exact_ends },
        .{ Step.rates, Check.rates, makes_the_rates },
        .{ Step.steady, Check.steady, is_steady_at_the_ends },
        .{ Step.set_duty, Check.set_duty, changes_one },
        .{ Step.set_duties, Check.set_duties, changes_all_together },
        .{ Step.overwritten, Check.overwritten, takes_the_last_of_two },
        .{ Step.interrupted, Check.interrupted, takes_duties_from_a_handler },
        .{ Step.synchronization, Check.synchronization, waits_alike_with_any_prescaler },
        .{ Step.handover, Check.handover, starts_and_stops_without_a_glitch },
        .{ Step.stop_in_handler, Check.stop_in_handler, stops_in_a_handler },
        .{ Step.claims, Check.claims, shares_with_infrared },
        .{ Step.standby, Check.standby, holds_off_a_standby },
    }) |test_case| {
        const step, const check, const run = test_case;
        enter(step);
        mark(check, run());
        stop_timer();
        stop_all();
    }
    mark(.call_time, are_short_calls());
    enter(.panic);
    panic_in_a_pulse();
}

fn stop_all() void {
    _ = ok(One.stop());
    _ = ok(Bridge.stop());
    inline for (handovers) |handover| _ = ok(handover.Pwm().stop());
}

fn bit(pin: hal.gpio.Pin) u32 {
    return @as(u32, 1) << pin.number;
}
const a2 = bit(board.a2);
const a3 = bit(board.a3);
const led = bit(board.red_led);

/// The earliest and the latest time, in CPU cycles since the start of the capture.
const Edge = struct { earliest: u32, latest: u32, levels: u32 };

/// Whether so many cycles fit between the two.
fn is_time(from: Edge, to: Edge, cycles: u32) bool {
    return to.latest -| from.earliest >= cycles and to.earliest -| from.latest <= cycles;
}

/// What the pads do in less than a SysTick period. A loop reads all of them at once, against SysTick. An interrupt in it
/// only makes an edge less exact.
const Capture = struct {
    pads: u32 = 0,
    started: u32 = 0,
    period: u32 = 0,
    /// At the first read.
    first: u32 = 0,
    levels: u32 = 0,
    last: u32 = 0,
    longest_step: u32 = 0,
    count: usize = 0,

    var edges: [512]Edge = undefined;

    fn begin(self: *Capture, pads: u32) void {
        // All are pads of port A.
        const levels = read_pads() & pads;
        self.* = .{
            .pads = pads,
            .started = self_test.cycle_counter(),
            .period = self_test.cycle_period(),
            .first = levels,
            .levels = levels,
        };
    }

    inline fn elapsed(self: *const Capture) u32 {
        const now = self_test.cycle_counter();
        return if (self.started >= now) self.started - now else self.started + self.period - now;
    }

    /// Up to `end`, or until an edge of `pads` brings them to `levels`. Returns whether that came.
    noinline fn run(self: *Capture, end: u32, pads: u32, levels: u32) bool {
        var last = self.last;
        var seen = self.levels;
        const watched = self.pads;
        var is_first = true;
        defer {
            self.last = last;
            self.levels = seen;
        }
        while (true) {
            const now = self.elapsed();
            const read = read_pads() & watched;
            if (read != seen) {
                const changed = read ^ seen;
                seen = read;
                if (self.count < edges.len) edges[self.count] = .{ .earliest = last, .latest = self.elapsed(), .levels = read };
                self.count += 1;
                if (changed & pads != 0 and read & pads == levels) {
                    last = now;
                    return true;
                }
            }
            if (!is_first) self.longest_step = @max(self.longest_step, now - last);
            is_first = false;
            last = now;
            if (now >= end) return false;
        }
    }

    fn watch(self: *Capture, cycles: u32) void {
        _ = self.run(self.elapsed() + cycles, 0, 0);
    }

    fn is_whole(self: *const Capture) bool {
        return self.count <= edges.len;
    }

    fn last_edge(self: *const Capture) Edge {
        return edges[@min(self.count, edges.len) - 1];
    }
};

inline fn read_pads() u32 {
    return p.PORT.GROUP[0].IN.raw;
}

/// Of one user at a time. A handler has it while the foreground waits for the handler.
var capture: Capture = .{};

/// Captures some time from now on, with interrupts masked.
fn watch_alone(pads: u32, cycles: u32) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    capture.begin(pads);
    capture.watch(cycles);
}

const Pulse = struct { start: Edge, end: Edge };

/// The whole ones that one pad has in the capture.
const Pulses = struct {
    pad: u32,
    /// The level of the pad in a pulse.
    active: u32,
    index: usize = 0,

    fn next(pulses: *Pulses) ?Pulse {
        const start = pulses.find(true) orelse return null;
        return .{ .start = start, .end = pulses.find(false) orelse return null };
    }

    fn find(pulses: *Pulses, starts: bool) ?Edge {
        while (pulses.index < @min(capture.count, Capture.edges.len)) {
            const before = if (pulses.index == 0) capture.first else Capture.edges[pulses.index - 1].levels;
            const edge = Capture.edges[pulses.index];
            pulses.index += 1;
            if ((edge.levels ^ before) & pulses.pad != 0 and (edge.levels & pulses.pad == pulses.active) == starts) return edge;
        }
        return null;
    }
};

/// A pad of a timer, which has the others of its channels at duty 0.
const Watched = struct {
    timer: hal.pwm.Timer,
    Pwm: type,
    channel: u2,
    pin: hal.gpio.Pin,

    fn duties(comptime watched: Watched, ticks: u32) [hal.pwm.channel_count(watched.timer)]u32 {
        var all: [hal.pwm.channel_count(watched.timer)]u32 = @splat(0);
        all[watched.channel] = ticks;
        return all;
    }
};
const watched_pads = [_]Watched{
    .{ .timer = .tcc0, .Pwm = One, .channel = 1, .pin = board.a1 },
    .{ .timer = .tcc1, .Pwm = Bridge, .channel = 0, .pin = board.a2 },
    .{ .timer = .tcc2, .Pwm = Led, .channel = 1, .pin = board.red_led },
};

/// The prescaler is protected until the timer is off (DS 31.6.2.1). A stop that writes it too early gets a hard fault, which
/// ends the test here.
fn stops_with_each_prescaler() bool {
    var works = true;
    inline for (watched_pads) |watched| {
        for (std.enums.values(hal.pwm.Prescaler)) |prescaler| {
            const rate: watched.Pwm.PwmRate = .{ .prescaler = prescaler, .period_ticks = 100 };
            works = ok(watched.Pwm.start(rate, watched.duties(rate.period_ticks))) and works;
            // Two of the longest periods.
            hal.time.sleep_us(2 * 100 * 1_024 / cycles_per_us + 100);
            works = works and read_pads() & bit(watched.pin) != 0;
            works = ok(watched.Pwm.stop()) and works;
            works = works and read_pads() & bit(watched.pin) == 0;
        }
    }
    return works;
}

/// A tick takes many times as long as a step of the loop, so a gap or a spike of one tick shows. 10 Hz.
const end_divider = 256;
const end_period_ticks = 18_750;
const end_period_cycles = end_divider * end_period_ticks;
/// The full one first: the data sheet does not say what a compare value above the period does.
const end_duties = [_]u32{ end_period_ticks, end_period_ticks - 1, 1, 0 };

/// What a pad did for two periods.
const End = extern struct {
    edges: u8 = 0xff,
    level: u8 = 0,
    /// Ticks from one edge to the next, 0 if there was no such part. The shortest one.
    high_ticks: u16 = 0,
    low_ticks: u16 = 0,

    fn is_right(end: End, ticks: u32) bool {
        const is_high = ticks == end_period_ticks;
        if (ticks == 0 or is_high) return end.edges == 0 and end.level == @intFromBool(is_high);
        // The short part is there twice, and the long one between the two.
        return end.edges >= 3 and end.high_ticks == ticks and end.low_ticks == end_period_ticks - ticks;
    }
};

fn has_exact_ends() bool {
    var passes = true;
    inline for (watched_pads, &record.ends) |watched, *ends| {
        const rate: watched.Pwm.PwmRate = .{ .prescaler = .div256, .period_ticks = end_period_ticks };
        passes = ok(watched.Pwm.start(rate, watched.duties(end_duties[0]))) and passes;
        for (end_duties, ends) |ticks, *end| {
            passes = ok(watched.Pwm.set_duty(watched.channel, ticks)) and passes;
            // The duty counts from the next period, and the first one of all is one without pulses.
            hal.time.sleep_ms(210);
            watch_alone(bit(watched.pin), 2 * end_period_cycles + end_period_cycles / 20);
            end.* = read_end();
            passes = passes and end.is_right(ticks);
        }
        _ = ok(watched.Pwm.stop());
        hal.watchdog.feed();
    }
    return passes;
}

fn read_end() End {
    var end: End = .{ .edges = self_test.narrow(u8, capture.count), .level = @intFromBool(capture.first != 0) };
    if (capture.count < 2) return end;
    const edges = Capture.edges[0..@min(capture.count, Capture.edges.len)];
    for (edges[0 .. edges.len - 1], edges[1..]) |from, to| {
        const cycles = (to.earliest + to.latest - from.earliest - from.latest) / 2;
        const ticks = self_test.narrow(u16, (cycles + end_divider / 2) / end_divider);
        const shortest = if (from.levels != 0) &end.high_ticks else &end.low_ticks;
        if (shortest.* == 0 or ticks < shortest.*) shortest.* = ticks;
    }
    return end;
}

const rates_hz = [_]u32{ 50, 1_000, 20_000 };

/// From what was asked for, at most, taking the middle of the time in which an edge can have come.
const Deviation = extern struct {
    period: u16 = 0,
    width: u16 = 0,

    fn add(most: *u16, from: Edge, to: Edge, cycles: u32) bool {
        const measured = (to.earliest + to.latest - from.earliest - from.latest) / 2;
        most.* = @max(most.*, self_test.narrow(u16, @max(measured, cycles) - @min(measured, cycles)));
        return is_time(from, to, cycles);
    }
};

/// Whether the capture has at least two pulses, and each has this width and this distance to the next.
fn has_pulses(pin: hal.gpio.Pin, deviation: *Deviation, period: u32, width: u32) bool {
    var pulses: Pulses = .{ .pad = bit(pin), .active = bit(pin) };
    var previous: ?Edge = null;
    var count: u32 = 0;
    var works = capture.is_whole();
    while (pulses.next()) |pulse| : (count += 1) {
        works = Deviation.add(&deviation.width, pulse.start, pulse.end, width) and works;
        if (previous) |start| works = Deviation.add(&deviation.period, start, pulse.start, period) and works;
        previous = pulse.start;
    }
    return works and count >= 2;
}

fn makes_the_rates() bool {
    var works = true;
    inline for (watched_pads, &record.rates) |watched, *deviations| {
        inline for (rates_hz, deviations) |hz, *deviation| {
            const rate = comptime watched.Pwm.rate(hz) catch unreachable;
            const divider = comptime rate.prescaler.divisor();
            const period = rate.period_ticks * divider;
            works = ok(watched.Pwm.start(rate, watched.duties(0))) and works;
            for ([_]u32{ rate.period_ticks / 10, rate.period_ticks / 3, rate.period_ticks * 9 / 10 }) |ticks| {
                works = ok(watched.Pwm.set_duty(watched.channel, ticks)) and works;
                hal.time.sleep_us(2 * period / cycles_per_us);
                watch_alone(bit(watched.pin), 4 * period);
                record.longest_step = @max(record.longest_step, self_test.narrow(u16, capture.longest_step));
                if (!has_pulses(watched.pin, deviation, period, ticks * divider)) record.wrong_rates += 1;
            }
            _ = ok(watched.Pwm.stop());
        }
    }
    return works and record.wrong_rates == 0;
}

fn is_steady_at_the_ends() bool {
    var works = true;
    inline for (watched_pads) |watched| {
        inline for (rates_hz) |hz| {
            const rate = comptime watched.Pwm.rate(hz) catch unreachable;
            works = ok(watched.Pwm.start(rate, watched.duties(rate.period_ticks))) and works;
            for ([_]u32{ rate.period_ticks, 0 }) |ticks| {
                works = ok(watched.Pwm.set_duty(watched.channel, ticks)) and works;
                hal.time.sleep_us(2_100_000 / hz);
                watch_alone(bit(watched.pin), 100_000 * cycles_per_us);
                record.steady_edges +|= self_test.narrow(u16, capture.count);
                works = works and (capture.first != 0) == (ticks != 0);
            }
            _ = ok(watched.Pwm.stop());
        }
    }
    return works and record.steady_edges == 0;
}

/// The rates of the changes of a duty have no prescaler, so a tick is a CPU cycle.
const change_rate = Bridge.rate(1_000) catch unreachable;
const period_cycles = change_rate.period_ticks;
/// The duties of A2 and A3. A pulse with half of one of them and half of another cannot be mistaken for a third.
const duty_sets = [_][2]u32{ .{ 12_000, 36_000 }, .{ 30_000, 6_000 } };
const other_duties: [2]u32 = .{ 21_000, 18_000 };

const fast_rate = Bridge.rate(20_000) catch unreachable;

/// Calls at one moment after another.
const Changes = extern struct {
    rounds: u16 = 0,
    /// Rounds with a pulse that nobody has asked for, or in the wrong order.
    wrong: u16 = 0,
    /// Rounds in which one more old pulse began after the call. It was too late for that period.
    late: u16 = 0,
};

/// What the calls do, and when.
const Series = struct {
    change: enum { one, all, two_in_a_row },
    rate: Bridge.PwmRate = change_rate,
    /// Of A2 and A3, for one round after the other.
    duties: [2][2]u32 = duty_sets,
    /// Of the first call of two.
    between: [2]u32 = other_duties,
    rounds: u16 = spread + close,

    const spread = 96;
    const close = 300;

    /// In a period. Moments over all of it, and closer ones around its end.
    fn position(comptime series: Series, round: u32) u32 {
        const period = series.rate.period_ticks;
        // The second of two writes meets the end of the period at some of them. An odd number of them, so that a duty goes
        // both up and down at each.
        if (series.change == .two_in_a_row) return period - 650 + round % 641;
        if (round < spread) return round * period / spread;
        return period - 550 + 2 * (round - spread);
    }
};

const Order = enum { wrong, in_time, late };

/// Whether the pulses of the pads have the duties of `sets` in this order, up to the last of them. The second pulse that
/// begins after `returned` has it at the latest.
fn find_order(pads: []const u32, sets: []const [2]u32, returned: u32) Order {
    if (!capture.is_whole()) return .wrong;
    var iterators: [2]Pulses = undefined;
    for (pads, iterators[0..pads.len]) |pad, *pulses| pulses.* = .{ .pad = pad, .active = pad };
    var index: usize = 0;
    var is_late = false;
    while (next_pulses(iterators[0..pads.len])) |pulses| {
        while (!are_duties(pulses[0..pads.len], sets[index])) {
            index += 1;
            if (index == sets.len) return .wrong;
        }
        if (pulses[0].start.earliest < returned or index == sets.len - 1) continue;
        if (is_late) return .wrong;
        is_late = true;
    }
    if (index != sets.len - 1) return .wrong;
    return if (is_late) .late else .in_time;
}

/// One of each pad.
fn next_pulses(iterators: []Pulses) ?[2]Pulse {
    var pulses: [2]Pulse = undefined;
    for (iterators, pulses[0..iterators.len]) |*iterator, *pulse| pulse.* = iterator.next() orelse return null;
    return pulses;
}

fn are_duties(pulses: []const Pulse, duties: [2]u32) bool {
    for (pulses, duties[0..pulses.len]) |pulse, ticks| {
        if (!is_time(pulse.start, pulse.end, ticks) or !is_time(pulses[0].start, pulse.start, 0)) return false;
    }
    return true;
}

fn change_at_each_moment(comptime series: Series, changes: *Changes) bool {
    const change = series.change;
    const period = series.rate.period_ticks;
    const pads: []const u32 = if (change == .all) &.{ a2, a3 } else &.{a2};
    var works = ok(Bridge.start(series.rate, series.duties[0]));
    hal.time.sleep_ms(2);
    while (works and changes.rounds < series.rounds and changes.wrong < checks.most_bad) : (changes.rounds += 1) {
        if (changes.rounds % 256 == 0) hal.watchdog.feed();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const old = series.duties[changes.rounds % 2];
        const new = series.duties[(changes.rounds + 1) % 2];
        capture.begin(a2 | a3);
        if (!capture.run(2 * period, a2, a2)) return false;
        _ = capture.run(capture.last_edge().latest + series.position(changes.rounds), 0, 0);
        const called = capture.elapsed();
        works = switch (change) {
            .one => ok(Bridge.set_duty(0, new[0])),
            .all => ok(Bridge.set_duties(new)),
            .two_in_a_row => ok(Bridge.set_duty(0, series.between[0])) and ok(Bridge.set_duty(0, new[0])),
        };
        const returned = capture.elapsed();
        const longest = if (change == .all) &record.set_duties_cycles else &record.set_duty_cycles;
        if (change != .two_in_a_row) longest.* = @max(longest.*, self_test.narrow(u16, returned - called));
        capture.watch(3 * period);
        switch (find_order(pads, if (change == .two_in_a_row) &.{ old, series.between, new } else &.{ old, new }, returned)) {
            .wrong => changes.wrong += 1,
            .late => changes.late += 1,
            .in_time => {},
        }
    }
    return works and changes.rounds == series.rounds and changes.wrong == 0;
}

fn changes_one() bool {
    return change_at_each_moment(.{ .change = .one }, &record.set_duty);
}

fn changes_all_together() bool {
    const works = change_at_each_moment(.{ .change = .all }, &record.set_duties);
    record.update_faults = @intFromBool(p.TCC1.STATUS.raw & update_fault != 0);
    if (!time_all_together()) return false;
    return works and record.update_faults == 0;
}

/// `STATUS.UFS` (DS 31.8.13). The register definition does not have it.
const update_fault = 1 << 2;

/// Each call has to wait for what the one before it has left.
fn time_all_together() bool {
    var works = true;
    for (0..100) |round| {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        works = ok(Bridge.set_duty(0, other_duties[0])) and works;
        const start = self_test.cycle_counter();
        works = ok(Bridge.set_duties(duty_sets[round % 2])) and works;
        const middle = self_test.cycle_counter();
        works = ok(Bridge.set_duties(other_duties)) and works;
        const end = self_test.cycle_counter();
        record.set_duties_cycles = @max(record.set_duties_cycles, self_test.narrow(u16, @max(
            self_test.cycles_between(start, middle),
            self_test.cycles_between(middle, end),
        )));
        works = ok(Bridge.set_duty(0, duty_sets[0][0])) and works;
        const called = self_test.cycle_counter();
        works = ok(Bridge.set_duty(0, duty_sets[1][0])) and works;
        record.set_duty_cycles = @max(record.set_duty_cycles, self_test.narrow(u16, self_test.cycles_since(called)));
    }
    return works;
}

/// Every cycle around the end of a period has its turn many times, as a write that meets the end can go wrong only now and
/// then.
fn takes_the_last_of_two() bool {
    const period = fast_rate.period_ticks;
    return change_at_each_moment(.{
        .change = .two_in_a_row,
        .rate = fast_rate,
        .duties = .{ .{ period / 4, period * 3 / 4 }, .{ period * 3 / 4, period / 4 } },
        .between = .{ period / 2, period / 2 },
        .rounds = 20_000,
    }, &record.overwritten);
}

/// 50 µs, a period at 20 kHz. Far from the bound of a wait, which only a timer without a clock gets to.
const longest_call = 50 * cycles_per_us;

fn are_short_calls() bool {
    return record.set_duty_cycles != 0 and record.set_duty_cycles < longest_call and
        record.set_duties_cycles != 0 and record.set_duties_cycles < longest_call;
}

/// What the interrupt of TC4 does.
var on_timer: *const fn () void = &do_nothing;
fn do_nothing() void {}

fn timer_interrupt() callconv(.c) void {
    checks.timer.INTFLAG.write_raw(checks.first_match | checks.second_match);
    on_timer();
}

/// Calls `handler` again and again.
fn start_timer(cycles: u16, handler: *const fn () void) bool {
    on_timer = handler;
    if (!ok(restart_timer(cycles))) return false;
    microzig.interrupt.enable(.TC4);
    return true;
}

fn restart_timer(cycles: u16) checks.Error!void {
    try checks.start_timer(.DIV1);
    const timer = checks.timer;
    timer.CTRLA.modify(.{ .ENABLE = 0 });
    try trigger_timer.wait(timer);
    // From 0 to the first compare value (DS Table 30-3).
    timer.CTRLA.modify(.{ .WAVEGEN = .MFRQ });
    try trigger_timer.wait(timer);
    timer.CC[0].write_raw(cycles - 1);
    try trigger_timer.wait(timer);
    timer.CTRLA.modify(.{ .ENABLE = 1 });
    timer.INTENSET.write_raw(checks.first_match);
}

fn stop_timer() void {
    checks.ignore_matches();
    on_timer = &do_nothing;
}

/// No multiple of the time that the foreground takes for a round.
const handler_cycles = 1_777;

fn change_one_in_handler() void {
    if (!ok(Bridge.set_duty(0, other_duties[0]))) record.interrupted_wrong +|= 1;
}

fn change_all_in_handler() void {
    if (!ok(Bridge.set_duties(other_duties))) record.interrupted_wrong +|= 1;
}

fn takes_duties_from_a_handler() bool {
    const window = self_test.quiet();
    defer window.end();
    var works = ok(Bridge.start(change_rate, duty_sets[0]));
    inline for (.{ false, true }) |has_all| {
        const pads: []const u32 = if (has_all) &.{ a2, a3 } else &.{a2};
        // Before the handler, whose locks could keep it from the next period.
        works = ok(Bridge.set_duties(duty_sets[0])) and works;
        hal.time.sleep_ms(2);
        works = start_timer(handler_cycles, if (has_all) &change_all_in_handler else &change_one_in_handler) and works;
        for (0..5) |_| {
            capture.begin(if (has_all) a2 | a3 else a2);
            var round: usize = 0;
            while (capture.elapsed() < 50 * period_cycles) : (round += 1) {
                const duties = duty_sets[round % 2];
                works = ok(if (has_all) Bridge.set_duties(duties) else Bridge.set_duty(0, duties[0])) and works;
                capture.watch(300);
            }
            count_interrupted(pads);
        }
        stop_timer();
        // The last one stays.
        const last: [2]u32 = .{ 9_000, 40_000 };
        works = ok(if (has_all) Bridge.set_duties(last) else Bridge.set_duty(0, last[0])) and works;
        hal.time.sleep_ms(3);
        watch_alone(if (has_all) a2 | a3 else a2, 3 * period_cycles);
        works = works and find_order(pads, &.{last}, 0) != .wrong;
    }
    // Both have been the last one before the end of some period.
    return works and record.interrupted_wrong == 0 and record.handler_pulses != 0 and
        record.handler_pulses < record.interrupted_pulses;
}

fn count_interrupted(pads: []const u32) void {
    if (!capture.is_whole()) record.interrupted_wrong +|= 1;
    var iterators: [2]Pulses = undefined;
    for (pads, iterators[0..pads.len]) |pad, *pulses| pulses.* = .{ .pad = pad, .active = pad };
    while (next_pulses(iterators[0..pads.len])) |pulses| {
        const ours = pulses[0..pads.len];
        record.interrupted_pulses += 1;
        if (are_duties(ours, other_duties)) {
            record.handler_pulses += 1;
        } else if (!are_duties(ours, duty_sets[0]) and !are_duties(ours, duty_sets[1])) record.interrupted_wrong +|= 1;
    }
}

/// `CTRLB.LUPD`.
const lock_update = 1 << 1;

/// A write waits for the timer's clock, before the prescaler.
fn waits_alike_with_any_prescaler() bool {
    const regs = p.TCC2;
    var works = true;
    inline for (.{ 1_000, 2 }, .{ 1, 1_024 }, &record.busy_cycles) |hz, divider, *longest| {
        const rate = comptime Led.rate(hz) catch unreachable;
        comptime std.debug.assert(rate.prescaler.divisor() == divider);
        works = ok(Led.start(rate, .{ 0, 0 })) and works;
        for (0..300) |_| {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const begin = self_test.cycle_counter();
            const delay = checks.random(1_100);
            while (self_test.cycles_since(begin) < delay) {}
            const start = self_test.cycle_counter();
            regs.CCB[1].write_raw(0);
            const written = wait_until_synchronized();
            regs.CTRLBSET.write_raw(lock_update);
            const locked = wait_until_synchronized();
            regs.CTRLBCLR.write_raw(lock_update);
            const unlocked = wait_until_synchronized();
            longest.* = @max(longest.*, self_test.narrow(u16, @max(
                self_test.cycles_between(start, written),
                self_test.cycles_between(written, locked),
                self_test.cycles_between(locked, unlocked),
            )));
        }
        _ = ok(Led.stop());
    }
    // One tick of the slow prescaler takes 1,024 cycles.
    return works and record.busy_cycles[0] < 300 and record.busy_cycles[1] < 300;
}

fn wait_until_synchronized() u32 {
    const start = self_test.cycle_counter();
    while (p.TCC2.SYNCBUSY.raw != 0 and self_test.cycles_since(start) < 60_000) {}
    return self_test.cycle_counter();
}

const Handover = struct {
    inverted: bool,
    idle_high: bool,

    fn Pwm(comptime handover: Handover) type {
        return LedPwm(handover.inverted, handover.idle_high);
    }
};
const handovers = [_]Handover{
    .{ .inverted = false, .idle_high = false },
    .{ .inverted = true, .idle_high = true },
    .{ .inverted = false, .idle_high = true },
    .{ .inverted = true, .idle_high = false },
};

/// The red LED as a handler has read it.
var looked_level: u32 = 0;
var looked_edges: u32 = 0;

fn look() void {
    const level = read_pads() & led;
    if (level != looked_level) looked_edges += 1;
    looked_level = level;
}

fn starts_and_stops_without_a_glitch() bool {
    const window = self_test.quiet();
    defer window.end();
    var works = true;
    inline for (handovers, &record.start_edges, 0..) |handover, *start_edges, index| {
        const Pwm = handover.Pwm();
        const rate = comptime Pwm.rate(100) catch unreachable;
        const width = rate.period_ticks / 2 * rate.prescaler.divisor();
        const period = rate.period_ticks * rate.prescaler.divisor();
        const idle: u32 = if (handover.idle_high) led else 0;
        const inactive: u32 = if (handover.inverted) led else 0;
        // As a `stop` of this PWM leaves it.
        board.red_led.put(@intFromBool(handover.idle_high));
        board.red_led.set_direction(.out);
        board.red_led.set_function(null);
        board.red_led.set_input_enable(true);

        inline for (.{ period / 4, period * 3 / 4 }) |moment| {
            looked_level = idle;
            looked_edges = 0;
            // The start takes a few of these. What is shorter can hide in the critical section at its end.
            works = start_timer(240, &look) and works;
            works = ok(Pwm.start(rate, .{ 0, rate.period_ticks / 2 })) and works;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            stop_timer();
            capture.begin(led);
            look();
            start_edges.* = self_test.narrow(u8, looked_edges);
            // The end of the first pulse and the second one.
            const has_begun = capture.run(2 * period, led, inactive ^ led);
            capture.watch(period * 7 / 4);
            var pulses: Pulses = .{ .pad = led, .active = inactive ^ led };
            var is_right = has_begun and capture.first == inactive and looked_edges == @intFromBool(idle != inactive) and
                capture.count == 4;
            while (pulses.next()) |pulse| is_right = is_right and is_time(pulse.start, pulse.end, width);
            if (!is_right) record.wrong_handovers |= 1 << index;

            // In a pulse, and between two.
            capture.begin(led);
            const is_ready = capture.run(2 * period, led, inactive ^ led);
            capture.watch(moment);
            const is_active = capture.levels != inactive;
            works = ok(Pwm.stop()) and works;
            capture.begin(led);
            capture.watch(2 * period);
            const is_at_rest = capture.first == idle and capture.count == 0;
            if (!is_ready or is_active != (moment < period / 2) or !is_at_rest) record.wrong_stops |= 1 << index;
        }
    }
    mark(.stop, works and record.wrong_stops == 0);
    return works and record.wrong_handovers == 0;
}

const handler_duties: [2]u32 = .{ fast_rate.period_ticks / 4, fast_rate.period_ticks * 3 / 4 };

var has_stopped: checks.Flag = .init(false);

fn stop_and_watch() void {
    stop_timer();
    if (!ok(Bridge.stop()) or !are_at_rest()) record.wrong_handler_stops +|= 1;
    has_stopped.store(true, .release);
}

/// From now on, for two periods.
fn are_at_rest() bool {
    watch_alone(a2 | a3, 2 * fast_rate.period_ticks);
    return capture.first == 0 and capture.count == 0;
}

fn wait_for_handler() bool {
    var timeout: hal.time.Timeout = .init(5_000);
    while (!has_stopped.load(.acquire)) if (timeout.expired()) return false;
    return true;
}

fn stop_after(cycles: u16) bool {
    has_stopped.store(false, .monotonic);
    on_timer = &stop_and_watch;
    return ok(checks.start_match(cycles, false));
}

fn stops_in_a_handler() bool {
    const window = self_test.quiet();
    defer window.end();
    var works = ok(checks.start_timer(.DIV1));
    microzig.interrupt.enable(.TC4);
    for (0..300) |_| {
        // The start works after each stop of the round before.
        works = works and ok(Bridge.start(fast_rate, handler_duties)) and stop_after(@intCast(200 + checks.random(6_000)));
        if (!works) return false;
        var timeout: hal.time.Timeout = .init(5_000);
        const code = while (true) {
            const code = code_of(Bridge.set_duties(handler_duties));
            if (code != .ok or timeout.expired()) break code;
        };
        if (code != .WrongMode or !wait_for_handler() or !are_at_rest()) record.wrong_handler_stops +|= 1;
    }

    const begin = self_test.cycle_counter();
    works = ok(Bridge.start(fast_rate, handler_duties)) and works;
    const start_cycles = self_test.cycles_since(begin);
    works = ok(Bridge.stop()) and works;
    // How often it came too early, in the start, and after it.
    var before: u32 = 0;
    var after: u32 = 0;
    const rounds = 400;
    for (0..rounds) |round| {
        works = works and stop_after(@intCast(1 + round * (start_cycles + 600) / rounds));
        if (!works) return false;
        const code = code_of(Bridge.start(fast_rate, handler_duties));
        if (!wait_for_handler()) return false;
        switch (code) {
            .Stopped => record.stopped_starts += 1,
            // It runs if the handler came before it.
            .ok => if (code_of(Bridge.set_duties(handler_duties)) == .ok) {
                before += 1;
                works = ok(Bridge.stop());
            } else {
                after += 1;
            },
            else => record.wrong_handler_stops +|= 1,
        }
        if (!are_at_rest()) record.wrong_handler_stops +|= 1;
    }
    return works and record.wrong_handler_stops == 0 and record.stopped_starts != 0 and after != 0;
}

const claim_width = 30_000;

fn shares_with_infrared() bool {
    const led_rate = comptime Led.rate(1_000) catch unreachable;
    var deviation: Deviation = .{};
    var works = true;
    inline for (watched_pads[0..2]) |watched| {
        const rate = comptime watched.Pwm.rate(1_000) catch unreachable;
        works = ok(watched.Pwm.start(rate, watched.duties(claim_width))) and works;
        hal.time.sleep_ms(3);
        works = code_of(Transmitter.init()) == .Busy and works;
        watch_alone(bit(watched.pin), 5 * period_cycles);
        works = has_pulses(watched.pin, &deviation, period_cycles, claim_width) and works;
        _ = ok(watched.Pwm.stop());
    }

    // The other way around, with the red LED at half.
    const frame: nec.Frame = .{ .address = 0x04, .command = 0x1a };
    var units: [nec.max_units]bool = undefined;
    const used = nec.encode(frame, &units);
    works = ok(Transmitter.init()) and ok(Receiver.init()) and works;
    works = ok(Led.start(led_rate, .{ 0, led_rate.period_ticks / 2 })) and works;
    hal.time.sleep_ms(3);
    for (0..4) |_| {
        works = ok(Transmitter.send(units[0..used])) and works;
        works = code_of(One.start(comptime One.rate(1_000) catch unreachable, .{ 0, 0, 0, 0 })) == .Busy and
            code_of(Bridge.start(change_rate, duty_sets[0])) == .Busy and works;
        // Not masked, or the receiver would lose the frame.
        capture.begin(led);
        capture.watch(50 * period_cycles);
        works = has_pulses(board.red_led, &deviation, period_cycles, period_cycles / 2) and works;
        works = ok(Transmitter.wait(150_000)) and works;
        // The receiver stretches marks.
        hal.time.sleep_ms(60);
        const received = Receiver.poll() orelse continue;
        if (std.meta.eql(received, frame)) record.received += 1 else works = false;
    }
    Receiver.deinit();
    works = ok(Transmitter.deinit()) and works;
    // Its light comes back from inside the board.
    return works and record.received != 0;
}

const slow_rate = Led.rate(10) catch unreachable;
const slow_period_us = 100_000;
const pwm_only: hal.power.Holds = .{ .pwm = true };

fn holds_off_a_standby() bool {
    // USB holds it off too.
    usb_console.stop();
    var works = ok(hal.rtc.init()) and (hal.rtc.is_set() or ok(hal.rtc.set_time(0)));
    works = ok(Led.start(slow_rate, .{ 0, slow_rate.period_ticks / 2 })) and works;
    _ = wait_for_period();
    works = wait_for_period() and works;
    const start = checks.get_us();
    const periods = 5;
    for (0..periods) |index| {
        works = is_kept_at_idle(start + index * slow_period_us + 60_000) and works;
        // Neither too fast nor too slow.
        works = works and p.TCC2.INTFLAG.read().OVF == 0 and wait_for_period();
    }
    const us = checks.get_us() - start;
    works = works and record.held_by & @backingInt(pwm_only) != 0 and us + 1_000 > periods * slow_period_us and us < periods * slow_period_us + 1_000;
    works = ok(Led.stop()) and works;

    standby.wait_for_feed();
    const slept = standby.sleep(.standby, checks.get_us() + 50_000, checks.Nothing{});
    works = works and standby.is_standby(slept) and slept.reason == .deadline;
    var deviation: Deviation = .{};
    inline for (watched_pads) |watched| {
        const rate = comptime watched.Pwm.rate(1_000) catch unreachable;
        works = ok(watched.Pwm.start(rate, watched.duties(claim_width))) and works;
        hal.time.sleep_ms(3);
        watch_alone(bit(watched.pin), 5 * period_cycles);
        works = has_pulses(watched.pin, &deviation, period_cycles, claim_width) and works;
        _ = ok(watched.Pwm.stop());
    }
    if (checks.first_error != 0 and record.first_error == 0) record.first_error = @backingInt(Code.other);
    return works;
}

/// A wrap of SysTick ends an idle before its time.
fn is_kept_at_idle(until: u64) bool {
    var works = true;
    while (true) {
        const slept = standby.sleep(.standby, until, checks.Nothing{});
        record.held_by |= @backingInt(slept.held_by);
        if (slept.depth) |depth| {
            // The rest after it can be too short for a standby.
            var held_by = slept.held_by;
            held_by.too_short = false;
            works = works and depth == .idle and held_by == pwm_only;
        }
        switch (slept.reason) {
            .deadline => return works,
            .interrupt => if (checks.first_error != 0) return false,
            .ready, .pin => return false,
        }
    }
}

/// Until the timer's next one starts.
fn wait_for_period() bool {
    var timeout: hal.time.Timeout = .init(2 * slow_period_us);
    while (p.TCC2.INTFLAG.read().OVF == 0) if (timeout.expired()) return false;
    p.TCC2.INTFLAG.write_raw(1);
    return true;
}

var is_planned = false;

/// Both pads are high at the panic.
fn panic_in_a_pulse() noreturn {
    planned_resets.save(.panic, record);
    panicked.* = .{};
    _ = ok(Bridge.start(change_rate, .{ period_cycles / 2, period_cycles / 2 }));
    hal.time.sleep_ms(3);
    _ = microzig.interrupt.enter_critical_section();
    capture.begin(a2 | a3);
    if (capture.run(3 * period_cycles, a2, a2)) {
        capture.watch(period_cycles / 4);
        is_planned = capture.levels == a2 | a3;
    }
    // Without pulses the next start stores this one.
    @panic("the PWM runs");
}

/// After the `stop` of the root's panic handler.
fn end_panic(message: []const u8, return_address: ?usize) noreturn {
    if (!is_planned) crash_report.panic(message, return_address);
    microzig.cpu.interrupt.disable_interrupts();
    capture.begin(a2 | a3);
    capture.watch(2 * period_cycles);
    panicked.* = .{ .levels = @as(u32, @intFromBool(capture.first & a2 != 0)) | @as(u32, @intFromBool(capture.first & a3 != 0)) << 1, .edges = capture.count };
    crash_report.expect_reset();
    hal.watchdog.reset();
}
