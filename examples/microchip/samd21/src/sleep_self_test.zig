//! Lets the CPU stop until a time or an interrupt, and measures with the RTC, SysTick and TC4 when it goes on.
//! See README.md for the checks and the record, and docs/design/samd21-low-power.md for the driver. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const crash_report = @import("crash_report.zig");
const rtc_access = @import("rtc_access.zig");
const checks = @import("sleep_checks.zig");
const usb_console = @import("usb_console.zig");
const hal = microzig.hal;
const board = microzig.board;
const power = hal.power;
const rtc = hal.rtc;
const narrow = self_test.narrow;
const retained_word = rtc_access.retained_word;
const alarm_count = rtc_access.alarm_count;
const Ruler = rtc_access.Ruler;
const Forecast = rtc_access.Forecast;
const Announced = checks.Announced;
const Nothing = checks.Nothing;
const Sweep = checks.Sweep;
const get_us = checks.get_us;
const handlers_us = checks.handlers_us;
const is_error = checks.is_error;
const most_bad = checks.most_bad;
const note = checks.note;
const random = checks.random;
const ring = checks.ring;
const stamp = checks.stamp;
const start_match = checks.start_match;
const start_timer = checks.start_timer;
const timer_count = checks.timer_count;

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
    counters,
    pending,
    alarm,
    until,
    accelerometer,
    warning,
    lengths,
    timer,
    timer_and_until,
    alarm_at_entry,
    shared_compare,
    refresh,
    overflow,
    wrap,
    control_late,
    control_early,
    usb,
    masks,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    refusals,
    counters,
    sources,
    lengths,
    timer,
    alarm_at_entry,
    shared_compare,
    count,
    wrap,
    control,
    // The console runs in this one.
    usb,
    record,
    blink,
};

const name = "sleep";
const magic = 0x3132504c; // "LP21", for low power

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
    /// Calls after which a mask or the RTC was not as before.
    disturbed: u16 = 0,
    calls: u32 = 0,
    /// Of one sleep from a wrap of SysTick to the next one: CPU cycles by SysTick, ticks of the RTC, and cycles by TC4.
    idle_cycles: u32 = 0,
    idle_ticks: u32 = 0,
    idle_timer_cycles: u32 = 0,
    /// CPU cycles of a call whose guard makes an interrupt pending.
    pending_cycles: u32 = 0,
    /// Ticks until an alarm in 100 ms.
    alarm_ticks: u16 = 0,
    /// Microseconds after an `until` in 100 ms, or `never`.
    until_late_us: u16 = never,
    /// Milliseconds from the start of the accelerometer, and of the watchdog, to the end of the sleep.
    accelerometer_ms: u16 = 0,
    warning_ms: u16 = 0,
    lengths: Lengths = .{},
    timer: Sweep = .{},
    timer_and_until: Sweep = .{},
    alarm_at_entry: Sweep = .{},
    control: Sweep = .{},
    shared_compare: Lengths = .{},
    wrap: Sweep = .{},
    /// Frames of the host in a second that the CPU slept through, and the calls that this took.
    frames: u16 = 0,
    frames_calls: u16 = 0,
    /// CPU cycles from the moment that a count and the rate give for a compare to the compare.
    compare_offset: i32 = 0,
    reserved: [12]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const never = 0xffff;

/// Calls with an `until`, by `hal.time`.
const Lengths = extern struct {
    waits: u16 = 0,
    early: u16 = 0,
    /// The most, in microseconds.
    late_us: u16 = 0,
    /// Waits in which the RTC and `hal.time` do not agree.
    wrong: u16 = 0,

    /// `length` is what the wait had to take.
    fn judge(result: *Lengths, end: u64, length: u64) void {
        const now = get_us();
        result.waits += 1;
        if (now < end) result.early += 1 else result.late_us = @max(result.late_us, narrow(u16, now - end));
        // The compare may come up to 2 % of a period of SysTick after the time, with the fastest CPU clock and the
        // slowest RTC.
        if (now -| end > handlers_us + @min(length, period_us) / 50) result.wrong += 1;
    }

    fn is_hopeless(result: Lengths) bool {
        return result.early + result.wrong >= most_bad;
    }
};

const cycles_per_us = hal.clocks.main_hz / 1_000_000;
/// Of SysTick, with every clock.
const period_us = 1 << 18;
/// 2026-12-28 00:00 UTC in milliseconds.
const start_date: u64 = 1_798_416_000_000;

var record: Record = .{};

pub fn init() void {
    // `check_usb` starts the console.
    self_test.init(.{ .name = name, .magic = magic, .console = .off });
}

pub fn main() void {
    self_test.enter(Step.refusals);
    self_test.region.erase_row(self_test.row) catch {};
    record.first_cause = microzig.chip.peripherals.PM.RCAUSE.raw;
    check_refusals();
    // With USB off, the CPU clock keeps its rate. The frames of a host would change it in the middle of a measurement.
    self_test.enter(Step.counters);
    const ruler = measure_rate();
    check_counters(ruler);
    self_test.enter(Step.sources);
    check_sources();
    crash_report.restart();
    self_test.enter(Step.lengths);
    check_lengths(ruler);
    self_test.enter(Step.timer);
    check_timer();
    self_test.enter(Step.alarm_at_entry);
    check_alarm_at_entry(ruler);
    self_test.enter(Step.shared_compare);
    check_shared_compare();
    self_test.enter(Step.count);
    check_count(ruler);
    self_test.enter(Step.wrap);
    check_wrap(ruler);
    self_test.enter(Step.control);
    check_control();
    // The CPU clock is no measure from here on.
    usb_console.start(name, .live);
    self_test.enter(Step.usb);
    check_usb();
    mark(.masks, record.disturbed == 0);
    record.first_error = checks.first_error;
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

/// Every sleep of the test. It has to leave the masks and the RTC as they were.
fn sleep(until: ?u64, guard: anytype) power.Slept {
    const nvic = microzig.cpu.peripherals.nvic;
    const enabled = nvic.ISER;
    const slept = power.sleep(.idle, if (until) |us| .from_us(us) else null, guard) catch |err| failed: {
        _ = note(err);
        break :failed power.Slept{ .reason = .interrupt, .depth = null };
    };
    record.calls += 1;
    if (!microzig.interrupt.globally_enabled() or nvic.ISER != enabled or rtc.has_sleep_end()) record.disturbed +|= 1;
    return slept;
}

/// Sleeps until `end`, however often something else ends a call.
fn sleep_until(end: u64) void {
    while (sleep(end, Nothing{}).reason != .deadline and get_us() < end) {}
}

/// `hal.time` at the next wrap of SysTick.
fn next_wrap() u64 {
    const offset = hal.time.get_offset();
    return offset + ((get_us() - offset) / period_us + 1) * period_us;
}

/// Returns shortly after a wrap of SysTick, so that the next sleep has a period without one before it.
fn sleep_until_wrap() bool {
    const end = next_wrap();
    var timeout: hal.time.Timeout = .init(2 * period_us);
    while (get_us() < end) {
        _ = sleep(null, Nothing{});
        if (timeout.expired()) return false;
    }
    return true;
}

var refuses_handler: bool = false;

fn sleep_in_handler() void {
    refuses_handler = is_error(power.sleep(.idle, null, Nothing{}), error.NotForeground);
}

fn check_refusals() void {
    var works = is_error(power.sleep(.idle, .from_us(get_us() + 5_000), Nothing{}), error.RtcNotRunning);
    // This one does not need the RTC.
    const slept = sleep(null, Nothing{});
    works = slept.reason == .interrupt and slept.depth == .idle and works;
    works = note(rtc.init()) and note(rtc.set_time(start_date)) and works;
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        works = is_error(power.sleep(.idle, null, Nothing{}), error.NotForeground) and works;
    }
    works = note(rtc.set_alarm(start_date, sleep_in_handler)) and works;
    hal.time.sleep_ms(2);
    mark(.refusals, works and @as(*volatile bool, &refuses_handler).*);
}

/// Awake, for the sleeps after it.
fn measure_rate() Ruler {
    const first = stamp();
    hal.time.sleep_ms(1_000);
    const last = stamp();
    const ruler: Ruler = .{ .ticks = last.count - first.count, .cycles = @max(1, last.cycles - first.cycles) };
    record.rate_hz = @truncate(ruler.ticks * hal.clocks.main_hz / ruler.cycles);
    return ruler;
}

/// Lets the interrupt be there before the WFI, which ends at once then.
const Pending = struct {
    pub fn ready(_: Pending) bool {
        microzig.cpu.interrupt.set_pending(.TC4);
        return false;
    }
};

/// The proof of an idle: the CPU does not go on for a whole period of SysTick, and three clocks count through it.
fn check_counters(ruler: Ruler) void {
    // One count is 21 µs at 48 MHz, and the timer wraps after more than a second.
    const divider = 1_024;
    var works = note(start_timer(.DIV1024)) and sleep_until_wrap();
    const first = .{ .stamp = stamp(), .count = timer_count() };
    const slept = sleep(null, Nothing{});
    const last = .{ .stamp = stamp(), .count = timer_count() };
    works = slept.reason == .interrupt and slept.depth == .idle and works;
    record.idle_cycles = @truncate(last.stamp.cycles - first.stamp.cycles);
    record.idle_ticks = @truncate(last.stamp.count - first.stamp.count);
    record.idle_timer_cycles = @as(u32, last.count -% first.count) * divider;
    const period = period_us * cycles_per_us;
    mark(.counters, works and record.idle_cycles > period - period / 50 and record.idle_cycles < period + period / 50 and
        ruler.is_time(record.idle_cycles, record.idle_ticks) and
        // A step of the prescaler at both ends, and a bit for the reads in between.
        record.idle_timer_cycles + 3 * divider > record.idle_cycles and
        record.idle_timer_cycles < record.idle_cycles + 3 * divider);

    microzig.interrupt.enable(.TC4);
    const start = self_test.cycle_counter();
    const at_once = sleep(null, Pending{});
    record.pending_cycles = self_test.cycles_since(start);
    mark(.pending, at_once.reason == .interrupt and at_once.depth == .idle and record.pending_cycles < 2_000);
}

fn announce_edge(_: ?*anyopaque) void {
    checks.announce();
}

/// One sleep, and whether the source under test has ended it, not SysTick.
fn is_ended_by_source() bool {
    checks.announced.store(false, .monotonic);
    return sleep(null, Nothing{}).reason == .interrupt and checks.announced.load(.acquire);
}

/// Each source ends one sleep alone, in a period of SysTick that has just begun.
fn check_sources() void {
    const length_ms = 100;
    var works = sleep_until_wrap();
    const start = stamp();
    works = note(rtc.set_alarm((rtc.get_time() catch 0) + length_ms, ring)) and is_ended_by_source() and works;
    if (works) record.alarm_ticks = narrow(u16, stamp().count - start.count);
    // The date can be up to a millisecond behind the count.
    const expected: u64 = @as(u64, length_ms) * retained_word("rate").* / 1_000_000;
    mark(.alarm, works and record.alarm_ticks + 40 >= expected and
        record.alarm_ticks < expected + handlers_us * @as(u64, retained_word("rate").*) / 1_000_000_000);

    works = sleep_until_wrap();
    const end = get_us() + length_ms * 1_000;
    const slept = sleep(end, Nothing{});
    if (get_us() >= end) record.until_late_us = narrow(u16, get_us() - end);
    mark(.until, works and slept.reason == .deadline and slept.depth == .idle and record.until_late_us < 4_000);

    works = note(checks.connect_accelerometer()) and
        note(hal.eic.attach(board.accelerometer_interrupt, .rising, .init(&announce_edge, null))) and sleep_until_wrap();
    var begin = get_us();
    works = note(checks.start_accelerometer(10)) and is_ended_by_source() and works;
    if (works) record.accelerometer_ms = narrow(u16, (get_us() - begin) / 1_000);
    hal.eic.detach(board.accelerometer_interrupt);
    works = note(checks.stop_accelerometer()) and works;
    mark(.accelerometer, works and record.accelerometer_ms >= 60 and record.accelerometer_ms <= 200);

    works = sleep_until_wrap();
    begin = get_us();
    works = note(hal.watchdog.start(.{
        // The clock that crash_report.zig has locked.
        .clock = .{ .generator = .GCLK5, .divider = 32, .lock = true },
        .period = .@"16384",
        .early_warning = .{ .after = .@"128", .callback = checks.announce },
    })) and is_ended_by_source() and works;
    if (works) record.warning_ms = narrow(u16, (get_us() - begin) / 1_000);
    // 128 cycles take 108 to 160 ms (DS Table 37-56), and the synchronizations of the start about a dozen more, so 175 ms
    // with the slowest clock.
    mark(.warning, works and record.warning_ms >= 98 and record.warning_ms <= 200);
}

fn check_lengths(ruler: Ruler) void {
    for (0..300) |step| check_length(ruler, step * 10);
    for (0..200) |_| check_length(ruler, random(30_000));
    self_test.enter(Step.lengths);
    for (0..8) |_| check_length(ruler, 300_000 + random(400_000));
    // Times that are past.
    for ([_]u64{ 0, get_us() }) |end| {
        if (sleep(end, Nothing{}).reason != .deadline) record.lengths.wrong += 1;
    }
    mark(.lengths, record.lengths.early == 0 and record.lengths.wrong == 0);
}

fn check_length(ruler: Ruler, length: u64) void {
    if (record.lengths.is_hopeless()) return;
    const first = stamp();
    const end = get_us() + length;
    sleep_until(end);
    record.lengths.judge(end, length);
    const last = stamp();
    if (!ruler.is_time(last.cycles - first.cycles, last.count - first.count)) record.lengths.wrong += 1;
}

/// Each call ends shortly after the match, wherever it comes between the call and the WFI. Otherwise it would sleep until
/// the second match.
fn check_timer() void {
    var works = note(start_timer(.DIV1));
    for (16..1_500) |cycles| {
        works = note(start_match(@intCast(cycles), true)) and works;
        const start = self_test.cycle_counter();
        var has_slept = false;
        // SysTick may end a call before.
        while (!checks.matched.load(.acquire)) {
            has_slept = sleep(null, Announced{ .flag = &checks.matched }).depth != null or has_slept;
            if (self_test.cycles_since(start) > cycles + checks.backstop_cycles / 2) break;
        }
        record.timer.judge(has_slept, self_test.cycles_since(start) -| @as(u32, @intCast(cycles)), checks.backstop_cycles / 4);
    }
    mark(.timer, works and record.timer.passes());

    // With `until` the call first arms the compare. That takes up to three synchronizations of the RTC, and the handler can
    // need as many. `until` ends a sleep that has missed the match.
    for (0..1_500) |_| {
        if (record.timer_and_until.is_hopeless()) break;
        const cycles = 16 + random(@min(1_000 * cycles_per_us, 0xffff - checks.backstop_cycles - 16));
        const end = get_us() + 20_000;
        works = note(start_match(@intCast(cycles), false)) and works;
        const start = self_test.cycle_counter();
        var has_slept = false;
        while (!checks.matched.load(.acquire) and get_us() < end) {
            has_slept = sleep(end, Announced{ .flag = &checks.matched }).depth != null or has_slept;
        }
        record.timer_and_until.judge(has_slept, self_test.cycles_since(start) -| cycles, handlers_us * cycles_per_us);
    }
    mark(.timer_and_until, works and record.timer_and_until.passes());
    checks.ignore_matches();
}

/// The compare comes at one moment after another around the entry. SysTick would end a sleep that misses it.
fn check_alarm_at_entry(ruler: Ruler) void {
    const forecast = Forecast.measure(ruler) catch |err| {
        _ = note(err);
        return mark(.alarm_at_entry, false);
    };
    record.compare_offset = @truncate(forecast.offset);
    var works = true;
    for (0..1_200) |round| {
        if (record.alarm_at_entry.is_hopeless()) break;
        const now = stamp();
        const date = 2 + (rtc.get_time() catch 0);
        checks.announced.store(false, .monotonic);
        works = note(rtc.set_alarm(date, ring)) and works;
        // When the compare comes.
        const at = forecast.of(now, alarm_count(date));
        const entry = at + 3_000 - round * 5;
        while (hal.time.get_ticks() < entry) {}
        var has_slept = false;
        while (!checks.announced.load(.acquire)) {
            has_slept = sleep(null, Announced{ .flag = &checks.announced }).depth != null or has_slept;
            if (hal.time.get_ticks() > at + 10_000 * cycles_per_us) break;
        }
        record.alarm_at_entry.judge(has_slept, narrow(u32, hal.time.get_ticks() -| at), handlers_us * cycles_per_us);
    }
    mark(.alarm_at_entry, works and record.alarm_at_entry.passes());
}

/// An `until` whose compare comes from 25 ticks before that of an alarm to 25 after it.
fn check_shared_compare() void {
    const tick_us = 40;
    var works = true;
    for (0..153) |round| {
        if (record.shared_compare.is_hopeless()) break;
        const now = stamp();
        const date = 4 + round % 3 * 3 + (rtc.get_time() catch 0);
        const before = checks.announcements.load(.monotonic);
        works = note(rtc.set_alarm(date, ring)) and works;
        // The driver counts back at the slowest rate.
        const left_us = (alarm_count(date) -| now.count) * 1_000_000_000 / rtc.slowest_rate();
        const start = now.cycles / cycles_per_us;
        const end = start + left_us + round / 3 * tick_us -| 25 * tick_us;
        sleep_until(end);
        record.shared_compare.judge(end, end - start);
        // With the RTC at its slowest rate the alarm comes at the same time as `until`.
        hal.time.sleep_ms(3);
        works = works and checks.announcements.load(.monotonic) == before + 1 and checks.rung_date >= date and checks.rung_date <= date + 2;
    }
    mark(.shared_compare, works and record.shared_compare.early == 0 and record.shared_compare.wrong == 0);
}

/// Moves the count to shortly before the events that the driver handles without the program: the refresh of its record at
/// each quarter, and the overflow.
fn check_count(ruler: Ruler) void {
    const quarter = 1 << 30;
    const ahead = 300;
    var works = true;
    for (1..4) |number| {
        const event: u32 = @intCast(number * quarter);
        works = sleep_until_wrap() and works;
        rtc_access.set_count(event - ahead);
        works = note(rtc.set_time(start_date)) and works;
        const end = get_us() + 40_000;
        const slept = sleep(end, Nothing{});
        // One call goes on after the refresh.
        works = works and slept.reason == .deadline and slept.depth == .idle and get_us() >= end and
            retained_word("mark").* >= event;
    }
    mark(.refresh, works);

    works = sleep_until_wrap();
    rtc_access.set_count(0 -% @as(u32, ahead));
    works = note(rtc.set_time(start_date)) and works;
    const first = stamp();
    const end = get_us() + 40_000;
    works = sleep(end, Nothing{}).reason == .interrupt and get_us() < end and works;
    sleep_until(end);
    const last = stamp();
    mark(.overflow, works and get_us() >= end and last.count >> 32 == (first.count >> 32) + 1 and
        ruler.is_time(last.cycles - first.cycles, last.count -% first.count));
}

/// Of `hal.time`. Its handler announces nothing, so the guard looks at the time.
const Reached = struct {
    us: u64,

    pub fn ready(guard: Reached) bool {
        return get_us() >= guard.us;
    }
};

/// Sleeps that begin right before a wrap of SysTick, at another distance each time.
fn check_wrap(ruler: Ruler) void {
    const first = stamp();
    for (0..32) |round| {
        const boundary = next_wrap();
        // The call takes some hundred cycles until it stops the CPU.
        const distance = round * 64;
        while (hal.time.get_ticks() + distance < boundary * cycles_per_us) {}
        // Every fourth time with an end after the wrap.
        const end = if (round % 4 == 3) boundary + 2_000 else null;
        var has_slept = false;
        while (get_us() < boundary) {
            has_slept = sleep(end, Reached{ .us = boundary }).depth != null or has_slept;
        }
        const delay = hal.time.get_ticks() - boundary * cycles_per_us;
        record.wrap.judge(has_slept, narrow(u32, delay), handlers_us * cycles_per_us);
        self_test.enter(Step.wrap);
    }
    const last = stamp();
    mark(.wrap, record.wrap.passes() and ruler.is_time(last.cycles - first.cycles, last.count - first.count));
}

/// What the checks above are for: a sleep that asks with interrupts on, and an end that comes too early. They have to see
/// both.
fn check_control() void {
    var works = note(start_timer(.DIV1));
    for (16..400) |cycles| {
        works = note(start_match(@intCast(cycles), true)) and works;
        const start = self_test.cycle_counter();
        const has_slept = !checks.matched.load(.acquire);
        // The match can come in here.
        if (has_slept) asm volatile (
            \\ nop
            \\ nop
            \\ nop
            \\ nop
            \\ nop
            \\ nop
            \\ nop
            \\ nop
            \\ wfi
            ::: .{ .memory = true });
        record.control.judge(has_slept, self_test.cycles_since(start) -| @as(u32, @intCast(cycles)), checks.backstop_cycles / 4);
    }
    checks.ignore_matches();
    mark(.control_late, works and record.control.lost != 0);

    const end = get_us() + 50_000;
    works = note(rtc.set_alarm((rtc.get_time() catch 0) + 10, ring)) and sleep(end, Nothing{}).reason == .interrupt;
    var judged: Lengths = .{};
    judged.judge(end, 50_000);
    mark(.control_early, works and judged.early == 1);
}

/// The host finds the board and counts its frames while the CPU sleeps.
fn check_usb() void {
    var timeout: hal.time.Timeout = .init(5_000_000);
    while (!rtc_access.has_frames() and !timeout.expired()) {}
    // The CPU clock needs some frames to follow them.
    sleep_until(get_us() + 1_000_000);
    self_test.enter(Step.usb);
    const has_host = rtc_access.has_frames();
    const start = rtc_access.frame();
    const calls = record.calls;
    const end = get_us() + 1_000_000;
    sleep_until(end);
    const is_early = get_us() < end;
    record.frames_calls = narrow(u16, record.calls - calls);
    if (has_host and rtc_access.has_frames()) record.frames = rtc_access.frame() -% start;
    // Without a host there is nothing to count. A new connection starts the numbers again.
    mark(.usb, !is_early and (!has_host or (record.frames >= 995 and record.frames <= 1_006)));
}
