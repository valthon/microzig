//! Stops the clocks of the chip until a time, a level or an interrupt, and measures with the RTC what went on.
//! See README.md for the checks and the record, and docs/design/samd21-low-power.md for the driver. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const crash_report = @import("crash_report.zig");
const PlannedResets = @import("planned_resets.zig").PlannedResets;
const rtc_access = @import("rtc_access.zig");
const checks = @import("sleep_checks.zig");
const standby = @import("standby_checks.zig");
const usb_console = @import("usb_console.zig");
const hal = microzig.hal;
const board = microzig.board;
const power = hal.power;
const rtc = hal.rtc;
const Announced = checks.Announced;
const Counters = standby.Counters;
const Nothing = checks.Nothing;
const Ruler = rtc_access.Ruler;
const around_ticks = standby.around_ticks;
const count_through = standby.count_through;
const feed_at = standby.feed_at;
const get_us = checks.get_us;
const is_error = checks.is_error;
const is_feed_on_its_way = standby.is_feed_on_its_way;
const is_late = standby.is_late;
const is_standby = standby.is_standby;
const narrow = self_test.narrow;
const note = checks.note;
const random = checks.random;
const retained_word = rtc_access.retained_word;
const alarm_count = rtc_access.alarm_count;
const ring = checks.ring;
const set_alarm_in = standby.set_alarm_in;
const set_backstop_alarm = standby.set_backstop_alarm;
const sleep = standby.sleep;
const slowness = standby.slowness;
const stamp = checks.stamp;
const start_backstop = standby.start_backstop;
const watchdog_clock = standby.watchdog_clock;
const watchdog_ticks = standby.watchdog_ticks;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .USB = self_test.usb_interrupt,
        .RTC = .{ .c = rtc.interrupt },
        .WDT = .{ .c = hal.watchdog.interrupt },
        .EIC = .{ .c = hal.eic.interrupt },
        .SERCOM1 = .{ .c = checks.Bus.interrupt },
        .TC4 = .{ .c = checks.timer_interrupt },
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u5) {
    refusals,
    first,
    counters,
    control,
    alarm,
    until,
    accelerometer,
    warning,
    levels,
    timer_at_entry,
    timer_anywhere,
    alarm_at_entry,
    shared_compare,
    pin_at_entry,
    wrap,
    lengths,
    foreign_clock,
    feed,
    refresh,
    overflow,
    // The resets, in the order of `resets`.
    software,
    watchdog,
    usb,
    calibrated,
    masks,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    refusals,
    first,
    counters,
    sources,
    levels,
    timer_at_entry,
    timer_anywhere,
    alarm_at_entry,
    shared_compare,
    pin_at_entry,
    wrap,
    lengths,
    foreign_clock,
    feed,
    count,
    // Each of these ends with a reset.
    software,
    watchdog,
    // The console runs in this one.
    usb,
    calibrated,
    record,
    blink,
};

/// The date outlives both. The second one comes in a standby.
const resets = [_]Step{ .software, .watchdog };

const name = "standby";
const magic = 0x31324253; // "SB21"

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// Of the RTC, if the CPU clock had its nominal rate.
    rate_hz: u32 = 0,
    /// `checks.first_error`.
    first_error: u8 = 0,
    /// `RCAUSE` at the start of the test.
    first_cause: u8 = 0,
    /// Calls after which a mask, a sleep mode or the RTC was not as before.
    disturbed: u16 = 0,
    calls: u32 = 0,
    /// Of a standby until an alarm in a second, and of an idle.
    standby: Counters = .{},
    control: Counters = .{},
    // Ticks until the end of a sleep: the first one, an alarm in 100 ms, `until` in 100 ms, 10 samples of the
    // accelerometer, and 128 cycles of the watchdog.
    first_ticks: u16 = 0,
    alarm_ticks: u16 = 0,
    until_ticks: u16 = 0,
    accelerometer_ticks: u16 = 0,
    warning_ticks: u16 = 0,
    /// A bit for each case of `check_levels` that failed.
    wrong_levels: u16 = 0,
    timer_at_entry: Race = .{},
    timer_anywhere: Race = .{},
    alarm_at_entry: Entries = .{},
    pin_at_entry: Entries = .{},
    /// A feed, and the warning in the standby after it.
    feed: Entries = .{},
    wrap: Wrap = .{},
    shared_compare: Times = .{},
    lengths: Times = .{},
    calibrated: Times = .{},
    /// Ticks in which the accelerometer has five samples, awake and in standby.
    foreign_ticks: [2]u16 = @splat(0),
    /// The most rounds of one stamp right after a sleep, and the most CPU cycles that its last round took.
    most_rounds: u16 = 0,
    most_delay: u16 = 0,
    /// Milliseconds from an earlier run of the test to this one, or `unset`, and the date before and after each reset. No
    /// check for the first, since the board may have been without power.
    since_last_run_ms: u32 = 0,
    dates_ms: [resets.len][2]u16 = @splat(@splat(0)),
    /// In thousandths of a hertz, 0 without a host.
    calibrated_rate: u32 = 0,
    /// Milliseconds from the end of the console to the end of the test. The host can compare them with its own.
    without_usb_ms: u32 = 0,
    /// CPU cycles from the prediction by a stamp and the rate to the compare.
    compare_offset: i32 = 0,
    reserved: [2]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

/// In place of milliseconds.
const unset = 0xffff_ffff;
/// 2026-12-28 00:00 UTC in milliseconds.
const start_date: u64 = 1_798_416_000_000;
/// What the test leaves for its next run. No other date of the test is near.
const last_date: u64 = start_date + 2_000 * std.time.ms_per_day;

const cycles_per_us = hal.clocks.main_hz / 1_000_000;

var record: Record = .{};
const planned_resets = PlannedResets(Step, Record);
/// The step whose reset has started this run.
var resumed: ?Step = null;

pub fn init() void {
    if (planned_resets.take()) |last| {
        record = last.record;
        resumed = last.step;
    }
    // `check_usb` starts the console.
    self_test.init(.{ .name = name, .magic = magic, .console = .off });
}

pub fn main() void {
    enter(.refusals);
    start_backstop();
    var next: usize = 0;
    if (resumed) |step| {
        standby.calls = record.calls;
        standby.disturbed = record.disturbed;
        next = std.mem.findScalar(Step, &resets, step).?;
        _ = note(rtc.init());
        judge_reset(next);
        next += 1;
    } else {
        self_test.region.erase_row(self_test.row) catch {};
        record.first_cause = microzig.chip.peripherals.PM.RCAUSE.raw;
        check_without_reset();
    }
    while (next < resets.len) : (next += 1) {
        enter(resets[next]);
        reset_in(next);
    }
    enter(.usb);
    check_usb();
    _ = note(rtc.set_time(last_date));
    planned_resets.forget();
    keep();
    mark(.masks, record.disturbed == 0);
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn keep() void {
    record.first_error = checks.first_error;
    record.calls = standby.calls;
    record.disturbed = standby.disturbed;
}

fn enter(step: Step) void {
    standby.enter(step);
}

fn check_without_reset() void {
    check_refusals();
    enter(.first);
    check_first();
    enter(.counters);
    // With USB off, the CPU clock keeps its rate. The frames of a host would change it in the middle of a measurement.
    const ruler = measure_rate();
    const asleep = of_standby(ruler);
    check_counters(ruler);
    enter(.sources);
    check_sources(asleep);
    enter(.levels);
    check_levels();
    enter(.timer_at_entry);
    check_timer();
    enter(.alarm_at_entry);
    check_alarm_at_entry(ruler);
    enter(.shared_compare);
    check_shared_compare(asleep);
    enter(.pin_at_entry);
    check_pin_at_entry();
    enter(.wrap);
    check_wrap(asleep);
    enter(.lengths);
    check_lengths(.{ .standby = asleep, .idle = ruler }, &record.lengths, .lengths);
    mark(.lengths, record.lengths.passes());
    enter(.foreign_clock);
    check_foreign_clock();
    enter(.feed);
    check_feed();
    enter(.count);
    check_count();
}

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

/// The latest count of the RTC at which `us` microseconds of a sleep are over.
fn guaranteed_ticks(us: u64) u64 {
    return us * rtc.fastest_rate() / 1_000_000_000;
}

var refuses_handler: bool = false;

fn sleep_in_handler() void {
    refuses_handler = is_error(power.sleep(.standby, null, Nothing{}), error.NotForeground);
}

fn check_refusals() void {
    record.since_last_run_ms = unset;
    var works = is_error(power.sleep(.standby, null, Nothing{}), error.RtcNotRunning);
    works = note(rtc.init()) and works;
    if (rtc.get_time()) |now| record.since_last_run_ms = narrow(u32, now -% last_date) else |_| {}
    works = note(rtc.set_time(start_date)) and works;
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        works = is_error(power.sleep(.standby, null, Nothing{}), error.NotForeground) and works;
    }
    works = note(rtc.set_alarm(start_date, sleep_in_handler)) and works;
    hal.time.sleep_ms(2);
    mark(.refusals, works and @as(*volatile bool, &refuses_handler).*);
}

/// Three things end it, one after the other: the alarm, the accelerometer and the watchdog.
fn check_first() void {
    var works = note(checks.connect_accelerometer()) and note(hal.eic.attach_wake(board.accelerometer_interrupt, .high)) and
        note(checks.start_accelerometer(20));
    const first = stamp();
    works = set_alarm_in(100) and works;
    const slept = sleep(.standby, null, Announced{ .flag = &checks.announced });
    record.first_ticks = narrow(u16, stamp().count - first.count);
    hal.eic.detach(board.accelerometer_interrupt);
    rtc.clear_alarm();
    works = note(checks.stop_accelerometer()) and works;
    mark(.first, works and slept.reason == .interrupt and is_standby(slept) and checks.announced.load(.acquire) and !is_late());
}

/// Awake, for the sleeps after it.
fn measure_rate() Ruler {
    const first = stamp();
    hal.time.sleep_ms(1_000);
    const last = stamp();
    const ruler: Ruler = .{ .ticks = @max(1, last.count - first.count), .cycles = @max(1, last.cycles - first.cycles) };
    record.rate_hz = @truncate(ruler.ticks * hal.clocks.main_hz / ruler.cycles);
    return ruler;
}

/// The RTC is no faster than its fastest rate. If it seems to be, the CPU clock is slow, and in a standby the driver goes by
/// the RTC.
fn of_standby(ruler: Ruler) Ruler {
    const fastest: Ruler = .{ .ticks = rtc.fastest_rate(), .cycles = @as(u64, hal.clocks.main_hz) * 1_000 };
    return if (ruler.ticks * fastest.cycles <= fastest.ticks * ruler.cycles) ruler else fastest;
}

/// The proof of a standby: SysTick and the timer stand still while the RTC counts a second. The same sleep in Idle 0 must
/// not pass for one.
fn check_counters(ruler: Ruler) void {
    const expected: u64 = retained_word("rate").* / 1_000;
    var works = count_through(.standby, &record.standby);
    mark(.counters, works and record.standby.are_of_standby() and
        record.standby.ticks + 40 >= expected and record.standby.ticks < expected + 2 * around_ticks);
    works = count_through(.idle, &record.control);
    mark(.control, works and !record.control.are_of_standby() and ruler.is_time(record.control.cycles, record.control.ticks) and
        record.control.timer_cycles + 20 * Counters.divider > record.control.cycles);
}

/// Each source ends one standby alone.
fn check_sources(ruler: Ruler) void {
    const length_ms = 100;
    var first = stamp();
    var works = set_alarm_in(length_ms);
    var slept = sleep(.standby, null, Nothing{});
    record.alarm_ticks = narrow(u16, stamp().count - first.count);
    // The date can be up to a millisecond behind the count.
    const expected: u64 = @as(u64, length_ms) * retained_word("rate").* / 1_000_000;
    mark(.alarm, works and slept.reason == .interrupt and is_standby(slept) and checks.announced.load(.acquire) and
        record.alarm_ticks + 40 >= expected and record.alarm_ticks < expected + around_ticks);

    first = stamp();
    const end = get_us() + length_ms * 1_000;
    slept = sleep(.standby, end, Nothing{});
    works = get_us() >= end;
    const last = stamp();
    record.until_ticks = narrow(u16, last.count - first.count);
    mark(.until, works and slept.reason == .deadline and is_standby(slept) and
        has_passed(ruler, last.count - first.count, length_ms * 1_000) and
        record.until_ticks < guaranteed_ticks(length_ms * 1_000) + around_ticks);

    works = note(hal.eic.attach_wake(board.accelerometer_interrupt, .high)) and set_backstop_alarm();
    first = stamp();
    works = note(checks.start_accelerometer(10)) and works;
    slept = sleep(.standby, null, Nothing{});
    record.accelerometer_ticks = narrow(u16, stamp().count - first.count);
    hal.eic.detach(board.accelerometer_interrupt);
    works = note(checks.stop_accelerometer()) and works;
    mark(.accelerometer, works and is_ended_by(slept, board.accelerometer_interrupt) and is_standby(slept) and
        record.accelerometer_ticks >= 1_500 and record.accelerometer_ticks <= 7_600);

    checks.announced.store(false, .monotonic);
    first = stamp();
    works = note(hal.watchdog.start(.{
        .clock = watchdog_clock,
        .period = .@"16384",
        .early_warning = .{ .after = .@"128", .callback = checks.announce },
    }));
    slept = sleep(.standby, null, Nothing{});
    record.warning_ticks = narrow(u16, stamp().count - first.count);
    // The synchronizations of the start take about a dozen cycles.
    mark(.warning, works and slept.reason == .interrupt and is_standby(slept) and checks.announced.load(.acquire) and
        record.warning_ticks >= 127 * watchdog_ticks and record.warning_ticks < 145 * watchdog_ticks + around_ticks);
    rtc.clear_alarm();
    start_backstop();
}

fn is_ended_by(slept: power.Slept, comptime pin: hal.gpio.Pin) bool {
    return slept.reason == .pin and slept.lines == @as(u16, 1) << hal.eic.line_of(pin);
}

/// Whether so many ticks are at least so many microseconds of the CPU clock.
fn has_passed(ruler: Ruler, ticks: u64, us: u64) bool {
    return (ticks + 2 + ticks / 500) * ruler.cycles >= us * cycles_per_us * ruler.ticks;
}

/// Nothing drives these two. Their own pull resistors make the levels.
const edge_pin = board.a4;
const wake_pin = board.a5;

var edges: std.atomic.Value(u32) = .init(0);

fn count_edge(_: ?*anyopaque) void {
    _ = edges.fetchAdd(1, .monotonic);
}

/// Makes a rising edge once, with interrupts masked.
const Edge = struct {
    is_made: *bool,

    pub fn ready(guard: Edge) bool {
        if (!guard.is_made.*) {
            guard.is_made.* = true;
            edge_pin.set_pull(.up) catch {};
            wait_cycles(20 * cycles_per_us);
        }
        return false;
    }
};

fn wait_cycles(cycles: u32) void {
    const start = self_test.cycle_counter();
    while (self_test.cycles_since(start) < cycles) {}
}

/// A wake line at each level of its pin, also beside a line that calls back.
fn check_levels() void {
    var case: u4 = 0;
    inline for (.{ .low, .high }) |level| {
        inline for (.{ .down, .up }) |pull| {
            const has_level = (level == .high) == (pull == .up);
            wake_pin.set_pull(pull) catch {};
            var works = note(hal.eic.attach_wake(wake_pin, level));
            hal.time.sleep_us(20);
            const first = stamp();
            const end = get_us() + 20_000;
            const slept = sleep(.standby, end, Nothing{});
            const ticks = stamp().count - first.count;
            works = works and is_standby(slept);
            judge_level(&case, if (has_level)
                works and is_ended_by(slept, wake_pin) and ticks < around_ticks
            else
                works and slept.reason == .deadline and slept.lines == 0 and get_us() >= end);
            hal.eic.detach(wake_pin);
        }
    }

    // The edge comes before the clocks stop, so it ends the standby. Its handler runs once, whatever the wake line does.
    wake_pin.set_pull(.up) catch {};
    edge_pin.set_pull(.down) catch {};
    hal.time.sleep_us(20);
    const has_edge_line = note(hal.eic.attach(edge_pin, .rising, .init(&count_edge, null)));
    inline for (.{ .low, .high }) |level| {
        var works = note(hal.eic.attach_wake(wake_pin, level)) and has_edge_line;
        edge_pin.set_pull(.down) catch {};
        hal.time.sleep_us(20);
        const before = edges.load(.monotonic);
        var is_made = false;
        const slept = sleep(.standby, get_us() + 20_000, Edge{ .is_made = &is_made });
        works = works and is_made and edges.load(.monotonic) == before + 1;
        judge_level(&case, works and if (level == .high) is_ended_by(slept, wake_pin) else slept.reason == .interrupt and slept.lines == 0);
        hal.eic.detach(wake_pin);
    }
    hal.eic.detach(edge_pin);
    for ([_]hal.gpio.Pin{ edge_pin, wake_pin }) |pin| pin.set_pull(.none) catch {};

    // The accelerometer drives its pin low instead.
    var works = note(checks.write_accelerometer(checks.ctrl_reg6, 0x02)); // INT_POLARITY
    works = note(checks.start_accelerometer(5)) and works;
    works = note(hal.eic.attach_wake(board.accelerometer_interrupt, .low)) and set_backstop_alarm() and works;
    const slept = sleep(.standby, null, Nothing{});
    rtc.clear_alarm();
    judge_level(&case, works and is_ended_by(slept, board.accelerometer_interrupt) and is_standby(slept));
    hal.eic.detach(board.accelerometer_interrupt);
    _ = note(checks.stop_accelerometer());
    _ = note(checks.write_accelerometer(checks.ctrl_reg6, 0));
    mark(.levels, record.wrong_levels == 0 and !is_late());
}

fn judge_level(case: *u4, passed: bool) void {
    record.wrong_levels |= @as(u16, @intFromBool(!passed)) << case.*;
    case.* += 1;
}

/// A match of TC4 around the entry. Its clock stops with the CPU's, so a match that is not there before stays away until
/// the RTC has ended the standby.
const Race = extern struct {
    rounds: u16 = 0,
    /// Rounds that the match has ended.
    short: u16 = 0,
    /// Rounds that went on until the time.
    long: u16 = 0,
    /// Rounds that went on although the handler of the match had run.
    lost: u16 = 0,
    /// Counts of the timer until the match: the most of a round that the match has ended, and the fewest of one that it has
    /// not. The timer starts in the guard and counts CPU cycles, or it starts before the call and counts in fours.
    most_short: u16 = 0,
    least_long: u16 = std.math.maxInt(u16),

    fn judge(race: *Race, cycles: u16, slept: power.Slept, gained: u64) void {
        race.rounds += 1;
        if (slept.reason == .deadline) {
            race.long += 1;
            race.least_long = @min(race.least_long, cycles);
            if (gained == 0) race.lost += 1;
        } else {
            race.short += 1;
            race.most_short = @max(race.most_short, cycles);
        }
    }

    fn passes(race: Race) bool {
        return race.lost == 0 and race.short != 0 and race.long != 0;
    }

    fn is_hopeless(race: Race) bool {
        return race.lost >= checks.most_bad or is_late();
    }
};

/// Starts the match in the step after which nothing but the driver's last looks come before the WFI.
const Match = struct {
    cycles: u16,
    works: *bool,

    pub fn ready(guard: Match) bool {
        guard.works.* = note(checks.start_match(guard.cycles, false)) and guard.works.*;
        return false;
    }
};

/// How much a round can differ from another one until the WFI, in CPU cycles.
const jitter = 600;

fn check_timer() void {
    microzig.interrupt.enable(.TC4);
    var works = note(checks.start_timer(.DIV1));
    // Finds the border in steps, then goes over it by single cycles.
    var cycles: u16 = 16;
    while (cycles < 12_000 and record.timer_at_entry.long == 0 and !is_late()) : (cycles += 40) race_at_entry(cycles, &works);
    const start = @max(record.timer_at_entry.least_long, 316) - 300;
    if (record.timer_at_entry.long != 0) for (0..600) |round| {
        if (record.timer_at_entry.is_hopeless()) break;
        feed_at(round);
        race_at_entry(@intCast(start + round), &works);
    };
    const race = record.timer_at_entry;
    mark(.timer_at_entry, works and race.passes() and race.most_short < @as(u32, race.least_long) + jitter);

    enter(.timer_anywhere);
    works = note(checks.start_timer(.DIV4)) and works;
    for (0..500) |round| {
        if (record.timer_anywhere.is_hopeless()) break;
        feed_at(round);
        // From the start of the call to the standby and past it.
        cycles = @intCast(16 + random(2_500 * 48 / 4));
        const before = hal.time.get_offset();
        works = note(checks.start_match(cycles, false)) and works;
        const slept = sleep(.standby, get_us() + 5_000 * slowness, Announced{ .flag = &checks.matched });
        wait_for_match();
        record.timer_anywhere.judge(cycles, slept, checks.matched_offset - before);
    }
    mark(.timer_anywhere, works and record.timer_anywhere.passes());
    checks.ignore_matches();
}

/// After a long round the timer goes on, and matches before the end of the call or some time after it.
fn wait_for_match() void {
    while (!checks.matched.load(.acquire) and !is_late()) {}
}

fn race_at_entry(cycles: u16, works: *bool) void {
    const before = hal.time.get_offset();
    const slept = sleep(.standby, get_us() + 3_000 * slowness, Match{ .cycles = cycles, .works = works });
    wait_for_match();
    record.timer_at_entry.judge(cycles, slept, checks.matched_offset - before);
}

/// Something that comes at one moment after another around the WFI, and does not stop with the clocks.
const Entries = extern struct {
    rounds: u16 = 0,
    /// Rounds in which it came after the last look of the guard.
    slept: u16 = 0,
    /// Rounds in which the sleep went on after it.
    lost: u16 = 0,
    /// Ticks from it to the stamp after the call, at most.
    late_ticks: u16 = 0,

    fn judge(entries: *Entries, has_slept: bool, late_ticks: u64, limit: u64) void {
        entries.rounds += 1;
        entries.slept += @intFromBool(has_slept);
        if (late_ticks > limit) entries.lost += 1 else entries.late_ticks = @max(entries.late_ticks, narrow(u16, late_ticks));
    }

    /// One that is lost can last until the backstop.
    fn is_hopeless(entries: Entries) bool {
        return entries.lost >= 2 or is_late();
    }

    fn passes(entries: Entries) bool {
        return entries.lost == 0 and entries.slept != 0 and entries.slept < entries.rounds and !is_late();
    }
};

/// Holds the entry back until a moment, and looks then whether the event has come, or its handler has announced it.
fn Delayed(comptime has_come: fn () bool) type {
    return struct {
        /// Of `hal.time.get_ticks`.
        until: u64,
        came: *bool,

        pub fn ready(guard: @This()) bool {
            const now = hal.time.get_ticks();
            // Less than a period of SysTick.
            if (now < guard.until) wait_cycles(@truncate(guard.until - now));
            const is_announced = checks.announced.load(.acquire);
            guard.came.* = is_announced or has_come();
            return is_announced;
        }
    };
}

fn has_pin_come() bool {
    return board.accelerometer_interrupt.read() != 0;
}

/// The compare is synchronous with the stamps of the driver, so the guard moves the entry.
fn check_alarm_at_entry(ruler: Ruler) void {
    const forecast = rtc_access.Forecast.measure(ruler) catch |err| {
        _ = note(err);
        return mark(.alarm_at_entry, false);
    };
    record.compare_offset = @truncate(forecast.offset);
    var works = true;
    const rounds = 800;
    const tick_cycles = ruler.cycles / ruler.ticks;
    for (0..rounds) |round| {
        if (record.alarm_at_entry.is_hopeless()) break;
        feed_at(round);
        const now = stamp();
        const date = 3 + slowness + (rtc.get_time() catch 0);
        checks.announced.store(false, .monotonic);
        works = note(rtc.set_alarm(date, ring)) and works;
        const count = alarm_count(date);
        // When the compare comes, and two ticks on both sides.
        const at = forecast.of(now, count);
        var came = false;
        const slept = sleep(.standby, null, Delayed(rtc_access.has_compare_come){
            .until = at - 2 * tick_cycles + round * 4 * tick_cycles / rounds,
            .came = &came,
        });
        works = works and (slept.reason == .ready or slept.reason == .interrupt and is_standby(slept)) and
            checks.announced.load(.acquire);
        record.alarm_at_entry.judge(!came, stamp().count -| count, around_ticks);
    }
    mark(.alarm_at_entry, works and record.alarm_at_entry.passes());
}

/// The level stays until the test reads the sample, so none can get lost, wherever it comes.
fn check_pin_at_entry() void {
    // With a period that is longer than a call.
    const period_us = if (slowness == 1) 750 else 5_000;
    var works = note(checks.start_samples(if (slowness == 1) .@"1344" else .@"200")) and note(hal.eic.attach_wake(board.accelerometer_interrupt, .high)) and
        set_backstop_alarm();
    checks.announced.store(false, .monotonic);
    for (0..1_000) |round| {
        if (record.pin_at_entry.is_hopeless()) break;
        feed_at(round);
        works = note(checks.read_sample()) and works;
        const first = stamp();
        var came = false;
        const delay_us = random(period_us);
        const slept = sleep(.standby, null, Delayed(has_pin_come){
            .until = hal.time.get_ticks() + delay_us * cycles_per_us,
            .came = &came,
        });
        // With a wrap of SysTick next to it, the call can see the level before the clocks stop.
        works = works and is_ended_by(slept, board.accelerometer_interrupt) and !slept.held_by.any();
        const ticks = stamp().count - first.count;
        const waited: u64 = (@as(u64, delay_us) + period_us * 4 / 3) * retained_word("rate").* / 1_000_000_000;
        record.pin_at_entry.judge(!came, ticks -| waited, around_ticks);
    }
    rtc.clear_alarm();
    hal.eic.detach(board.accelerometer_interrupt);
    works = note(checks.stop_accelerometer()) and works;
    mark(.pin_at_entry, works and record.pin_at_entry.passes());
}

/// Sleeps until a time, judged by the RTC.
const Times = extern struct {
    waits: u16 = 0,
    /// Waits that ended before the time, by `hal.time` or by the RTC.
    early: u16 = 0,
    /// Waits in which `hal.time` got ahead of the RTC, or fell behind by more than its rate can explain.
    wrong: u16 = 0,
    /// Ticks after the guaranteed end of a standby, or after the end of an idle, at most.
    late_ticks: u16 = 0,

    fn passes(times: Times) bool {
        return times.waits != 0 and times.early == 0 and times.wrong == 0 and !is_late();
    }

    fn is_hopeless(times: Times) bool {
        return times.early + times.wrong >= checks.most_bad or is_late();
    }
};

fn sleep_until(comptime mode: power.Mode, end: u64) void {
    while (sleep(mode, end, Nothing{}).reason != .deadline and !is_late()) {}
}

fn check_time(comptime mode: power.Mode, ruler: Ruler, times: *Times, length: u64) void {
    const first = stamp();
    const end = get_us() + length;
    sleep_until(mode, end);
    const has_ended = get_us() >= end;
    const last = stamp();
    if (mode == .standby) {
        record.most_rounds = @max(record.most_rounds, last.rounds);
        record.most_delay = @max(record.most_delay, narrow(u16, last.delay));
    }
    const ticks = last.count - first.count;
    times.waits += 1;
    if (!has_ended or !has_passed(ruler, ticks, length)) times.early += 1;
    if (!is_time_right(mode, ruler, first, last, 0)) times.wrong += 1;
    const expected = switch (mode) {
        .standby => guaranteed_ticks(length),
        // The CPU clock counts through it. In the last period of SysTick a fast one can reach the end 3 % before the compare.
        .idle => (length * 501 / 500 + @min(length, 262_144) * 3 / 100) * cycles_per_us * ruler.ticks / ruler.cycles,
    };
    if (ticks > expected + around_ticks) times.wrong += 1;
    times.late_ticks = @max(times.late_ticks, narrow(u16, ticks -| expected));
}

/// `hal.time` is never ahead. After a standby it is behind by what the RTC may be slower than its fastest rate. Each stamp
/// of a sleep costs a little too. `awake_us` is how long the call can have been awake, in which the CPU clock counts. It can
/// be 6.25 % slow (DS Table 37-52).
fn is_time_right(mode: power.Mode, ruler: Ruler, first: rtc.Stamp, last: rtc.Stamp, awake_us: u32) bool {
    const ticks = last.count - first.count;
    const gained = last.cycles - first.cycles;
    const lost_us = 300 + awake_us / 15;
    const least = switch (mode) {
        .standby => ticks * 1_000_000_000 / rtc.fastest_rate(),
        .idle => ticks * ruler.cycles / ruler.ticks / cycles_per_us,
    };
    return has_passed(ruler, ticks, gained / cycles_per_us) and
        // The last part is 0.2 % for the rate of the CPU clock.
        gained / cycles_per_us + lost_us + ticks / 16 >= least;
}

fn check_lengths(rulers: struct { standby: Ruler, idle: Ruler }, times: *Times, step: Step) void {
    for (0..200) |i| {
        if (times.is_hopeless()) return;
        check_time(.standby, rulers.standby, times, i * 20);
    }
    for (0..150) |_| {
        if (times.is_hopeless()) return;
        check_time(.standby, rulers.standby, times, random(30_000));
    }
    enter(step);
    // An idle after a standby has to know that SysTick no longer wraps at multiples of its period.
    for (0..16) |i| {
        if (times.is_hopeless()) return;
        if (i % 2 == 0)
            check_time(.standby, rulers.standby, times, random(200_000))
        else
            check_time(.idle, rulers.idle, times, random(500_000));
    }
    enter(step);
    check_time(.standby, rulers.standby, times, 3_000_000);
    enter(step);
}

/// An `until` whose compare comes at one tick after another around that of an alarm.
fn check_shared_compare(ruler: Ruler) void {
    const times = &record.shared_compare;
    var works = true;
    for (0..210) |round| {
        if (times.is_hopeless()) break;
        feed_at(round);
        const now = stamp();
        const date = 5 + round % 3 * 3 + (rtc.get_time() catch 0);
        const before = checks.announcements.load(.monotonic);
        works = note(rtc.set_alarm(date, ring)) and works;
        // `check_time` needs some ticks until its own start.
        const ticks = alarm_count(date) -| now.count + round / 3 -| (35 + 10 * slowness);
        check_time(.standby, ruler, times, ticks * 1_000_000_000 / rtc.fastest_rate());
        // For an alarm that comes after `until`.
        hal.time.sleep_ms(3);
        works = works and checks.announcements.load(.monotonic) == before + 1 and
            checks.rung_date >= date and checks.rung_date <= date + 3;
    }
    mark(.shared_compare, works and times.passes());
}

/// The interrupt of SysTick around the moment at which the driver turns it off.
const Wrap = extern struct {
    rounds: u16 = 0,
    /// Rounds in which the wrap came before, and the driver began again.
    again: u16 = 0,
    /// Rounds in which `hal.time` was wrong afterwards.
    wrong: u16 = 0,
    /// CPU cycles from the guard to the wrap at the border.
    border: u16 = 0,
};

/// Waits once until SysTick is so near its wrap.
const BeforeWrap = struct {
    distance: u32,
    asked: *u32,

    pub fn ready(guard: BeforeWrap) bool {
        guard.asked.* += 1;
        if (guard.asked.* == 1) wait_cycles(self_test.cycle_counter() -| guard.distance);
        return false;
    }
};

fn check_wrap(ruler: Ruler) void {
    // Halves the interval in which the border is.
    var near: u32 = 0;
    var far: u32 = 16_000;
    while (far - near > 1 and !is_late()) {
        const middle = (near + far) / 2;
        if (is_wrap_first(ruler, middle)) near = middle else far = middle;
        enter(.wrap);
    }
    record.wrap.border = narrow(u16, far);
    for (0..70) |round| {
        // By single cycles around the border, and in steps up to the WFI and past it.
        const distance = if (round < 48) far + round -| 24 else far + (round - 48) * 8 + 24;
        _ = is_wrap_first(ruler, @intCast(distance));
        enter(.wrap);
        if (record.wrap.wrong >= checks.most_bad) break;
    }
    mark(.wrap, record.wrap.wrong == 0 and record.wrap.again > 5 and record.wrap.again + 5 < record.wrap.rounds and
        near != 0 and far != 16_000);
}

fn is_wrap_first(ruler: Ruler, distance: u32) bool {
    // Longer than the call takes to its guard.
    const start = 6_000 * cycles_per_us + distance;
    while (self_test.cycle_counter() <= start) {}
    while (self_test.cycle_counter() > start) {}
    const first = stamp();
    var asked: u32 = 0;
    const slept = sleep(.standby, get_us() + 15_000, BeforeWrap{ .distance = distance, .asked = &asked });
    const last = stamp();
    record.wrap.rounds += 1;
    record.wrap.again += @intFromBool(asked > 1);
    if (!is_time_right(.standby, ruler, first, last, 6_500) or slept.reason != .deadline or !is_standby(slept)) record.wrap.wrong += 1;
    return asked > 1;
}

/// Its samples come from an oscillator of its own.
fn check_foreign_clock() void {
    var works = note(checks.start_samples(.@"10")) and note(hal.eic.attach_wake(board.accelerometer_interrupt, .high)) and
        set_backstop_alarm();
    inline for (.{ false, true }, 0..) |sleeps, i| {
        var first: u64 = 0;
        for (0..7) |sample| {
            works = note(checks.read_sample()) and works;
            var timeout: hal.time.Timeout = .init(500_000);
            while (board.accelerometer_interrupt.read() == 0 and !timeout.expired() and !is_late()) {
                if (sleeps) _ = sleep(.standby, null, Nothing{});
            }
            // The first one can be older than the sleep.
            if (sample == 1) first = stamp().count;
        }
        record.foreign_ticks[i] = narrow(u16, stamp().count - first);
    }
    rtc.clear_alarm();
    hal.eic.detach(board.accelerometer_interrupt);
    works = note(checks.stop_accelerometer()) and works;
    const awake, const asleep = record.foreign_ticks;
    mark(.foreign_clock, works and !is_late() and awake > 8_000 and @max(awake, asleep) - @min(awake, asleep) <= awake / 50);
}

/// The feed is on its way when the call begins. In a standby it would not arrive, and the watchdog would not count.
fn check_feed() void {
    var works = note(hal.watchdog.start(.{
        .clock = watchdog_clock,
        .period = .@"16384",
        .early_warning = .{ .after = .@"128", .callback = checks.announce },
    }));
    for (0..32) |round| {
        if (record.feed.lost >= 2) break;
        checks.announced.store(false, .monotonic);
        hal.watchdog.feed();
        const first = stamp();
        // From right after the feed to past its end, after about five cycles of the watchdog.
        wait_cycles(@intCast(round * 250 * cycles_per_us));
        const is_busy = is_feed_on_its_way();
        const slept = sleep(.standby, get_us() + 400_000, Announced{ .flag = &checks.announced });
        const ticks = stamp().count - first.count;
        works = works and slept.reason == .interrupt and is_standby(slept) and ticks >= 127 * watchdog_ticks;
        record.feed.judge(is_busy, ticks -| 128 * watchdog_ticks, 6 * watchdog_ticks + around_ticks);
    }
    start_backstop();
    mark(.feed, works and record.feed.passes());
}

/// Moves the count to shortly before the events that the driver handles without the program: the refresh of its record at
/// each quarter, and the overflow.
fn check_count() void {
    const quarter = 1 << 30;
    const ahead = 300;
    var works = true;
    for (1..4) |number| {
        const event: u32 = @intCast(number * quarter);
        rtc_access.set_count(event - ahead);
        works = note(rtc.set_time(start_date)) and works;
        const end = get_us() + 40_000;
        const slept = sleep(.standby, end, Nothing{});
        // One call goes on after the refresh.
        works = works and slept.reason == .deadline and is_standby(slept) and get_us() >= end and
            retained_word("mark").* >= event;
    }
    mark(.refresh, works);

    rtc_access.set_count(0 -% @as(u32, ahead));
    works = note(rtc.set_time(start_date));
    const first = stamp();
    const end = get_us() + 40_000;
    works = sleep(.standby, end, Nothing{}).reason == .interrupt and get_us() < end and works;
    sleep_until(.standby, end);
    const last = stamp();
    mark(.overflow, works and get_us() >= end and last.count >> 32 == (first.count >> 32) + 1 and
        last.count - first.count < guaranteed_ticks(40_000) + 2 * around_ticks);
}

/// Resets the chip after a standby with an overflow of the count, and in a standby.
fn reset_in(index: usize) void {
    rtc_access.set_count(0 -% @as(u32, 300));
    _ = note(rtc.set_time(start_date));
    // So long that the date would go back if the count started again.
    sleep_until(.standby, get_us() + 400_000);
    record.dates_ms[index][0] = narrow(u16, (rtc.get_time() catch 0) -% start_date);
    keep();
    crash_report.expect_reset();
    planned_resets.save(resets[index], record);
    switch (resets[index]) {
        .software => hal.reset.request(),
        .watchdog => {
            _ = note(hal.watchdog.start(.{ .clock = watchdog_clock, .period = .@"256" }));
            const end = get_us() + 2_000_000;
            while (get_us() < end) _ = sleep(.standby, end, Nothing{});
            // It did not come. The cause of this one says so.
            hal.reset.request();
        },
        else => unreachable,
    }
}

/// After the reset of `resets[index]`.
fn judge_reset(index: usize) void {
    checks.first_error = if (record.first_error != 0) record.first_error else checks.first_error;
    const dates = &record.dates_ms[index];
    dates[1] = narrow(u16, (rtc.get_time() catch start_date -% 1) -% start_date);
    const expected: hal.reset.Cause = if (resets[index] == .watchdog) .watchdog else .system_request;
    mark(
        @fromBackingInt(@backingInt(Check.software) + @as(u5, @intCast(index))),
        hal.reset.cause() == expected and rtc.is_set() and dates[1] >= dates[0] and dates[1] < @as(u32, dates[0]) + 5_000,
    );
}

/// A clock that does not follow the frames is no reference, whatever the host sends.
const can_calibrate = hal.clocks.config.source == .dfll48m_usb;
/// The test lasts for seconds after it.
const max_drift_ppm = 500;

/// The host's frames calibrate the RTC. Without a host the sleeps after that have the rate from before.
fn check_usb() void {
    usb_console.start(name, .live);
    var timeout: hal.time.Timeout = .init(8_000_000);
    var has_calibrated = false;
    while (can_calibrate and !has_calibrated and !timeout.expired()) {
        if (!rtc_access.has_frames()) continue;
        // The CPU clock needs some frames to follow them.
        hal.time.sleep_ms(500);
        enter(.usb);
        if (rtc.calibrate(max_drift_ppm)) |_| has_calibrated = true else |err| if (err != error.NoReference) {
            _ = note(err);
        }
    }
    if (has_calibrated) record.calibrated_rate = retained_word("rate").*;
    var works = can_calibrate or is_error(rtc.calibrate(max_drift_ppm), error.NoReference);
    if (usb_console.is_used) {
        const slept = sleep(.standby, get_us() + 20_000, Nothing{});
        works = works and slept.depth == .idle and slept.held_by == power.Holds{ .usb = true };
    }
    usb_console.stop();
    enter(.calibrated);
    const first = stamp();
    const slept = sleep(.standby, get_us() + 20_000, Nothing{});
    mark(.usb, works and is_standby(slept));

    // The CPU clock no longer follows the frames. What the RTC says about a standby is as exact as the host.
    const awake = measure_rate();
    const asleep: Ruler = if (has_calibrated) .{ .ticks = record.calibrated_rate, .cycles = @as(u64, hal.clocks.main_hz) * 1_000 } else of_standby(awake);
    check_lengths(.{ .standby = asleep, .idle = awake }, &record.calibrated, .calibrated);
    mark(.calibrated, record.calibrated.passes());
    record.without_usb_ms = @truncate((stamp().count - first.count) * 1_000_000 / retained_word("rate").*);
}
