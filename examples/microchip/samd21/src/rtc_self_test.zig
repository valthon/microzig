//! Checks the RTC's count, date and alarm against the CPU clock and the frames of a USB host, and across resets.
//! See README.md for the checks and the record, and docs/design/samd21-low-power.md for the driver.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const crash_report = @import("crash_report.zig");
const PlannedResets = @import("planned_resets.zig").PlannedResets;
const usb_console = @import("usb_console.zig");
const hal = microzig.hal;
const rtc = hal.rtc;
const regs = &microzig.chip.peripherals.RTC.MODE0;
const gclk = microzig.chip.peripherals.GCLK;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{ .USB = self_test.usb_interrupt, .RTC = .{ .c = rtc.interrupt } },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u5) {
    rate,
    reads,
    no_reference,
    alarm,
    near_alarms,
    moved_alarms,
    wrap,
    refresh,
    calibrate,
    // The resets, in the order of `resets`.
    software,
    watchdog,
    pending,
    damaged,
    restarted,
    stopped,
    overflow_at_start,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    init,
    rate,
    alarms,
    wrap,
    refresh,
    // The console runs in this one.
    calibrate,
    // Each of these ends with a reset.
    software,
    watchdog,
    pending,
    damaged,
    restarted,
    stopped,
    // This one resets the chip many times.
    overflow_at_start,
    record,
    blink,
};

/// The date outlives the first two. It may outlive the third if a reset leaves the flag of an overflow, and must not
/// outlive the others.
const resets = [_]Step{ .software, .watchdog, .pending, .damaged, .restarted, .stopped };

const name = "rtc";
const magic = 0x31325452; // "RT21"

/// In place of milliseconds. A date in 16 bits shows it for everything from 65.5 s too.
const unset = 0xffff_ffff;

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 3,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// 1 + the index in `Error`.
    first_error: u8 = 0,
    /// `RCAUSE` at the start of the test.
    first_cause: u8 = 0,
    /// The most of one of 200 stamps.
    most_rounds: u8 = 0,
    calibrations: u8 = 0,
    /// Milliseconds since the end of an earlier run of the test, or `unset`. No check, since the board may have been
    /// without power.
    since_last_run_ms: u32 = 0,
    /// Of the RTC, if the CPU clock had its nominal rate.
    rate_hz: u16 = 0,
    /// Ticks and CPU cycles from the start of an alarm in half a second to a stamp in its callback.
    alarm_ticks: u16 = 0,
    alarm_cycles: u32 = 0,
    /// CPU cycles of the shortest and the longest of the 200 calls.
    stamp_cycles: [2]u16 = .{ std.math.maxInt(u16), 0 },
    /// Of the alarms up to 3 ms ahead, how many came and the largest delay.
    near_alarms: u8 = 0,
    near_delay_ms: u8 = 0,
    /// What was left of an alarm after `set_time` had moved the date, in milliseconds of the CPU clock.
    moved_ms: u16 = 0,
    /// Ticks between two stamps in a row across an overflow, at most.
    wrap_step: u16 = 0,
    /// As `alarm_ticks`, with the overflow before the alarm.
    wrap_alarm_ticks: u16 = 0,
    /// Milliseconds of the date in 1000 frames, before and after `calibrate`.
    frames_ms: [2]u16 = @splat(0),
    /// In thousandths of a hertz, after `calibrate` and after the watchdog reset.
    calibrated_rates: [2]u32 = @splat(0),
    resets: [resets.len]Reset = @splat(.{}),
    overflow_at_start: OverflowAtStart = .{},
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const Reset = extern struct {
    /// The date before the reset and after it, in milliseconds since `start_date`, or `unset`.
    date_before: u16 = 0,
    date_after: u16 = 0,
    found: Found = .{},
    /// `RCAUSE`.
    cause: u8 = 0,
    /// 1 if `COMP0` had the same value before the reset.
    keeps_compare: u8 = 0,
};

const OverflowAtStart = extern struct {
    /// From the write of the count to the end of `hal.init` after the reset, the last time.
    ticks: u16 = 0,
    /// Bit 0 stands for `first_position`.
    reached: u16 = 0,
    starts: u8 = 0,
    /// How many of the starts did not have the right date.
    lost: u8 = 0,
    /// Where the first of them was, in ticks after the overflow.
    first_lost: i8 = 0,
    padding: u8 = 0,
};

/// The registers as startup finds them. The driver assumes nothing about INTFLAG and INTENSET.
const Found = extern struct {
    compare: u32 align(2) = 0,
    /// `CLKCTRL` of the RTC.
    clock: u16 = 0,
    control: u16 = 0,
    events: u16 = 0,
    interrupts: u8 = 0,
    flags: u8 = 0,
    correction: u8 = 0,
    debug: u8 = 0,
};

/// 2026-12-28 00:00 UTC in milliseconds.
const start_date: u64 = 1_798_416_000_000;
/// What the test leaves for its next run. No other date of the test is near.
const last_date: u64 = start_date + 1_000 * std.time.ms_per_day;

var record: Record = .{};
/// What `reset_before_overflow` wrote into the counter.
var written_count: u32 = 0;
const Saved = extern struct { record: Record, written_count: u32 };
const planned_resets = PlannedResets(Step, Saved);
/// The step whose reset has started this run.
var resumed: ?Step = null;
var found: Found = undefined;

pub fn init() void {
    if (planned_resets.take()) |last| {
        record = last.record.record;
        written_count = last.record.written_count;
        resumed = last.step;
    }
    // `check_calibration` starts the console.
    self_test.init(.{ .name = name, .magic = magic, .console = .off, .before_hal_init = look_at_rtc });
}

/// `hal.init` turns the channel off and on again.
fn look_at_rtc() void {
    const select: *volatile u8 = @ptrCast(&gclk.CLKCTRL);
    select.* = @backingInt(hal.clocks.Channel.RTC);
    found = .{
        .compare = regs.COMP.raw,
        .clock = gclk.CLKCTRL.raw,
        .control = regs.CTRL.raw,
        .events = regs.EVCTRL.raw,
        .interrupts = regs.INTENSET.raw,
        .flags = regs.INTFLAG.raw,
        .correction = regs.FREQCORR.raw,
        .debug = regs.DBGCTRL.raw,
    };
}

pub fn main() void {
    self_test.enter(Step.init);
    // Ends right before the first read of the driver.
    const position = if (resumed == .overflow_at_start) wait_for_position() else 0;
    _ = note(rtc.init());
    var next: usize = 0;
    if (resumed == .overflow_at_start) {
        judge_overflow(position);
        next = resets.len;
    } else if (resumed) |step| {
        next = std.mem.findScalar(Step, &resets, step).?;
        judge(next);
        next += 1;
    } else {
        self_test.region.erase_row(self_test.row) catch {};
        record.first_cause = raw_cause();
        record.since_last_run_ms = milliseconds_since(last_date);
        check_without_reset();
        // The host would see each reset as an unplugged cable.
        usb_console.stop();
    }
    while (next < resets.len) : (next += 1) {
        const step = resets[next];
        self_test.enter(step);
        prepare(step);
        record.resets[next].date_before = narrow(u16, milliseconds_since(start_date));
        wait_until_idle();
        record.resets[next].found.compare = regs.COMP.raw;
        spoil(step);
        save(step);
        if (step == .watchdog) hal.watchdog.reset() else hal.reset.request();
    }
    const result = &record.overflow_at_start;
    if (result.reached != all_positions and result.starts < most_starts) reset_before_overflow();
    mark(.overflow_at_start, result.reached == all_positions and result.lost == 0);
    _ = note(rtc.set_time(last_date));
    planned_resets.forget();
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

/// Before each reset.
fn save(step: Step) void {
    planned_resets.save(step, .{ .record = record, .written_count = written_count });
    crash_report.expect_reset();
}

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

const Error = rtc.InitError || error{ NotRunning, NotSet, NoReference };

/// Keeps the first error, and returns whether there was none.
fn note(result: Error!void) bool {
    result catch |err| {
        if (record.first_error == 0) record.first_error = switch (err) {
            error.Timeout => 1,
            error.ChannelInUse => 2,
            error.ChannelLocked => 3,
            error.NotForeground => 4,
            error.NotRunning => 5,
            error.NotSet => 6,
            error.NoReference => 7,
        };
        return false;
    };
    return true;
}

fn get_time() u64 {
    return rtc.get_time() catch |err| {
        _ = note(err);
        return 0;
    };
}

fn stamp() rtc.Stamp {
    return rtc.stamp() catch |err| {
        _ = note(err);
        return .{ .count = 0, .cycles = 0, .rounds = 0 };
    };
}

/// Of the date, or `unset`.
fn milliseconds_since(date: u64) u32 {
    const now = rtc.get_time() catch return unset;
    return std.math.cast(u32, now -% date) orelse unset;
}

/// The largest value stands for all above it.
fn narrow(comptime T: type, value: u64) T {
    return std.math.cast(T, value) orelse std.math.maxInt(T);
}

fn raw_cause() u8 {
    return microzig.chip.peripherals.PM.RCAUSE.raw;
}

const retained: *volatile rtc.Record.Words = @ptrFromInt(rtc.record_address);

fn retained_word(comptime field: []const u8) *volatile u32 {
    return &retained[@offsetOf(rtc.Record, field) / 4];
}

/// Waits until `COUNT` has the value. The driver takes it for a jump of the clock.
fn set_count(value: u32) void {
    wait_until_idle();
    regs.COUNT.write_raw(value);
    wait_until_idle();
}

/// Past the driver, which is off.
fn read_count() u32 {
    wait_until_idle();
    regs.READREQ.write(.{ .ADDR = 0x10, .RCONT = 0, .RREQ = 1 });
    wait_until_idle();
    return regs.COUNT.raw;
}

fn wait_until_idle() void {
    var timeout: hal.time.Timeout = .init(10_000);
    while (regs.STATUS.read().SYNCBUSY != 0 and !timeout.expired()) {}
}

fn check_without_reset() void {
    // With USB off, the CPU clock keeps its rate. The frames of a host would change it in the middle of a measurement.
    self_test.enter(Step.rate);
    const ruler = check_rate();
    check_reads();
    mark(.no_reference, is_error(rtc.calibrate(0), error.NoReference));
    self_test.enter(Step.alarms);
    _ = note(rtc.set_time(start_date));
    check_alarm(ruler);
    check_near_alarms();
    check_moved_alarms();
    self_test.enter(Step.wrap);
    check_wrap(ruler);
    self_test.enter(Step.refresh);
    check_refresh();

    // The CPU clock is no measure from here on.
    usb_console.start(name, .live);
    self_test.enter(Step.calibrate);
    check_calibration();
}

fn is_error(result: anytype, expected: anyerror) bool {
    _ = result catch |err| return err == expected;
    return false;
}

/// Two stamps one second apart.
const Ruler = struct {
    ticks: u64,
    cycles: u64,

    /// Whether `cycles` CPU cycles are `ticks` ticks, two more or less. Neither clock keeps its rate since the
    /// measurement: allow 0.2 % for them.
    fn is_time(ruler: Ruler, cycles: u64, ticks: u64) bool {
        const measured = cycles * ruler.ticks;
        const tolerance = 2 + ticks / 500;
        return measured >= (ticks -| tolerance) * ruler.cycles and measured <= (ticks + tolerance) * ruler.cycles;
    }
};

fn check_rate() Ruler {
    const first = stamp();
    hal.time.sleep_ms(1_000);
    const last = stamp();
    const ruler: Ruler = .{ .ticks = last.count - first.count, .cycles = last.cycles - first.cycles };
    // Millihertz, with the CPU clock at the ends of its range.
    const slowest = ruler.ticks * 1_000 * hal.clocks.min_hz / @max(1, ruler.cycles);
    const fastest = ruler.ticks * 1_000 * hal.clocks.max_hz / @max(1, ruler.cycles);
    record.rate_hz = narrow(u16, ruler.ticks * hal.clocks.main_hz / @max(1, ruler.cycles));
    mark(.rate, fastest >= rtc.min_rate and slowest <= rtc.max_rate);
    return ruler;
}

/// Every stamp needs one synchronization, five to six ticks of the RTC, and the count goes on in between.
fn check_reads() void {
    var works = true;
    var last = stamp();
    for (0..200) |_| {
        const start = hal.time.get_ticks();
        const next = stamp();
        const cycles = narrow(u16, hal.time.get_ticks() - start);
        record.most_rounds = @max(record.most_rounds, next.rounds);
        record.stamp_cycles[0] = @min(record.stamp_cycles[0], cycles);
        record.stamp_cycles[1] = @max(record.stamp_cycles[1], cycles);
        works = works and next.count > last.count and next.count < last.count + 12 * @as(u64, next.rounds);
        last = next;
    }
    // At 8 MHz a round takes too long for a stamp, and the third one always counts.
    mark(.reads, works and record.most_rounds <= if (is_fast) 1 else 3);
}

/// At 8 MHz the reads of the RTC take longer than its synchronization.
const is_fast = hal.clocks.main_hz == 48_000_000;

var alarms: std.atomic.Value(u32) = .init(0);
/// Of the last alarm.
var rung: struct { date: u64, stamp: rtc.Stamp } = undefined;

fn ring() void {
    rung = .{ .date = get_time(), .stamp = stamp() };
    _ = alarms.fetchAdd(1, .release);
}

/// Whether one alarm comes within `us`, and no other in the 2 ms after it.
fn has_rung(us: u32) bool {
    const before = alarms.load(.acquire);
    return rings_after(before, us);
}

fn rings_after(before: u32, us: u32) bool {
    var timeout: hal.time.Timeout = .init(us);
    while (alarms.load(.acquire) == before) if (timeout.expired()) return false;
    hal.time.sleep_ms(2);
    return alarms.load(.acquire) == before + 1;
}

const alarm_ms = 500;

/// `alarm_ms` at the rate of the date. That is another one than the nominal after a run that ended before its last resets.
fn alarm_ticks() u32 {
    return @intCast(@as(u64, alarm_ms) * retained_word("rate").* / 1_000_000);
}

/// The date and the count of the callback. A read takes up to seven ticks. There is one between `start` and the date
/// that the alarm was set from, and three from the match to the stamp of the callback. A tick is about 0.03 ms. The date
/// can be up to a millisecond behind the count.
fn is_on_time(date: u64, start: rtc.Stamp) bool {
    const ticks = rung.stamp.count - start.count;
    const expected = alarm_ticks();
    return rung.date >= date and rung.date <= date + 1 and ticks + 40 >= expected and ticks <= expected + @as(u32, if (is_fast) 32 else 64);
}

fn check_alarm(ruler: Ruler) void {
    const start = stamp();
    const date = get_time() + alarm_ms;
    const works = note(rtc.set_alarm(date, ring)) and has_rung(700_000);
    if (works) {
        record.alarm_ticks = narrow(u16, rung.stamp.count - start.count);
        record.alarm_cycles = @truncate(rung.stamp.cycles - start.cycles);
    }
    mark(.alarm, works and is_on_time(date, start) and ruler.is_time(record.alarm_cycles, record.alarm_ticks));
}

/// The compare is written right before, at or after the moment of the alarm, at another phase of the RTC's clock each time.
fn check_near_alarms() void {
    var works = true;
    for (0..80) |round| {
        hal.time.sleep_us(@intCast(round * 13));
        const before = alarms.load(.acquire);
        const date = get_time() + round % 4;
        works = note(rtc.set_alarm(date, ring)) and rings_after(before, 10_000) and rung.date >= date and works;
        if (!works) break;
        record.near_alarms += 1;
        record.near_delay_ms = @max(record.near_delay_ms, narrow(u8, rung.date - date));
    }
    mark(.near_alarms, works and record.near_delay_ms <= if (is_fast) 1 else 2);
}

fn check_moved_alarms() void {
    // `set_time` moves the date, so the alarm comes after 100 of its 1000 ms.
    const date = get_time();
    var works = note(rtc.set_alarm(date + 1_000, ring)) and note(rtc.set_time(date + 900));
    const start = hal.time.get_ticks();
    works = has_rung(200_000) and works;
    if (works) record.moved_ms = narrow(u16, (rung.stamp.cycles - start) / (hal.clocks.main_hz / 1_000));
    works = works and record.moved_ms >= 75 and record.moved_ms <= 130;
    // It is past now, and comes at once.
    const before = alarms.load(.acquire);
    works = note(rtc.set_alarm(date + 60_000, ring)) and note(rtc.set_time(date + 60_001)) and rings_after(before, 1_000) and works;
    // One that is cleared, and one that is replaced.
    works = note(rtc.set_alarm(date + 60_100, ring)) and works;
    rtc.clear_alarm();
    works = !has_rung(200_000) and works;
    works = note(rtc.set_alarm(date + 60_400, ring)) and note(rtc.set_alarm(date + 120_000, ring)) and works;
    works = !has_rung(200_000) and works;
    rtc.clear_alarm();
    mark(.moved_alarms, works);
}

/// Moves the count to a quarter of a second before the overflow, and sets an alarm for the time after it.
fn check_wrap(ruler: Ruler) void {
    set_count(0 -% @as(u32, 1 << 13));
    var works = note(rtc.set_time(start_date));
    const start = stamp();
    const date = get_time() + alarm_ms;
    const before = alarms.load(.acquire);
    works = note(rtc.set_alarm(date, ring)) and works;
    var last = start;
    while (last.count - start.count < 1 << 15) {
        const next = stamp();
        // A count that is wrong by an overflow is wrong by 2^32.
        if (next.count < last.count) works = false;
        record.wrap_step = @max(record.wrap_step, narrow(u16, next.count -% last.count));
        if (!works) break;
        last = next;
    }
    works = works and alarms.load(.acquire) == before + 1 and last.count >> 32 == (start.count >> 32) + 1;
    if (works) record.wrap_alarm_ticks = narrow(u16, rung.stamp.count - start.count);
    // The handlers of the overflow and of the alarm can take five reads together.
    mark(.wrap, works and is_on_time(date, start) and record.wrap_step < @as(u32, if (is_fast) 60 else 120) and
        ruler.is_time(last.cycles - start.cycles, last.count - start.count));
}

/// Without an alarm, and with one that is cleared, the compare comes at a quarter of a wrap and moves the mark of the record.
fn check_refresh() void {
    const quarter = 1 << 30;
    var works = true;
    for ([_]bool{ false, true }) |clears_alarm| {
        set_count(quarter - 300);
        works = note(rtc.set_time(start_date)) and works;
        if (clears_alarm) {
            works = note(rtc.set_alarm(start_date + 60_000, ring)) and works;
            rtc.clear_alarm();
        }
        hal.time.sleep_ms(20);
        const mark_ = retained_word("mark").*;
        works = works and mark_ >= quarter and mark_ < quarter + 100 and retained_word("checksum").* != 0;
        wait_until_idle();
        works = works and regs.COMP.raw == 2 * quarter;
    }
    mark(.refresh, works);
}

fn frame() u11 {
    return microzig.chip.peripherals.USB.DEVICE.FNUM.read().FNUM;
}

/// Waits for the next frame. False if the host sends none.
fn has_frames() bool {
    const start = frame();
    var timeout: hal.time.Timeout = .init(10_000);
    while (frame() == start) if (timeout.expired()) return false;
    return true;
}

/// Milliseconds of the date in 1000 frames.
fn measure_frames() u16 {
    if (!has_frames()) return 0;
    const start = frame();
    const before = get_time();
    while (frame() -% start < 1_000) if (!has_frames()) return 0;
    return narrow(u16, get_time() - before);
}

/// A clock that does not follow the frames is no reference, whatever the host sends.
const can_calibrate = hal.clocks.config.source == .dfll48m_usb;

fn check_calibration() void {
    record.calibrated_rates[0] = retained_word("rate").*;
    if (!can_calibrate) return mark(.calibrate, is_error(rtc.calibrate(0), error.NoReference));
    var timeout: hal.time.Timeout = .init(8_000_000);
    var works = false;
    while (!works and !timeout.expired()) {
        if (!has_frames()) continue;
        // The CPU clock needs some frames to follow them.
        hal.time.sleep_ms(500);
        self_test.enter(Step.calibrate);
        record.frames_ms[0] = measure_frames();
        record.calibrations += 1;
        works = !is_error(rtc.calibrate(0), error.NoReference);
        record.frames_ms[1] = measure_frames();
    }
    record.calibrated_rates[0] = retained_word("rate").*;
    // The first one is up to 5.5 % off at 25 °C (DS Table 37-56), and the record shows by how much. 2 ms are for the
    // ends of the measurement, and 2 ms for a rate that has moved since `calibrate`, as in `Ruler`.
    mark(.calibrate, works and record.frames_ms[1] >= 996 and record.frames_ms[1] <= 1_004);
}

/// Sets the date that the next start finds.
fn prepare(step: Step) void {
    switch (step) {
        // A wrap that the handler has counted is behind it, and an eighth of the next one. So a count that starts again at
        // the reset loses hours, not the few milliseconds since the wrap.
        .software, .watchdog => {
            const eighth = 1 << 29;
            set_date_before_wrap(start_date - @as(u64, eighth) * 1_000_000 / retained_word("rate").*);
            const before = retained_word("high").*;
            var timeout: hal.time.Timeout = .init(100_000);
            while (retained_word("high").* == before and !timeout.expired()) {}
            set_count(eighth);
        },
        // The handler has not seen the overflow.
        .pending => {
            set_date_before_wrap(start_date);
            microzig.cpu.interrupt.disable_interrupts();
            var timeout: hal.time.Timeout = .init(100_000);
            while (regs.INTFLAG.read().OVF == 0 and !timeout.expired()) {}
        },
        .restarted => {
            set_count(1 << 31);
            _ = note(rtc.set_time(start_date));
        },
        .damaged, .stopped => _ = note(rtc.set_time(start_date)),
        else => unreachable,
    }
}

fn set_date_before_wrap(date: u64) void {
    set_count(0 -% @as(u32, 300));
    _ = note(rtc.set_time(date));
}

/// What the driver has to notice after the reset.
fn spoil(step: Step) void {
    switch (step) {
        .damaged => retained_word("base_ms").* ^= 1 << 20,
        .restarted => set_count(0),
        .stopped => hal.clocks.disconnect(.RTC) catch {},
        else => {},
    }
}

/// After the reset of `resets[index]`.
fn judge(index: usize) void {
    const step = resets[index];
    const result = &record.resets[index];
    result.keeps_compare = @intFromBool(found.compare == result.found.compare);
    result.found = found;
    result.cause = raw_cause();
    result.date_after = narrow(u16, milliseconds_since(start_date));
    if (step == .watchdog) record.calibrated_rates[1] = retained_word("rate").*;
    const works = switch (step) {
        // The mark is from the overflow.
        .software, .watchdog => keeps_date(result) and retained_word("mark").* == 0 and
            retained_word("rate").* == record.calibrated_rates[0],
        .pending => keeps_date(result) or has_no_date(),
        else => has_no_date(),
    };
    const expected: hal.reset.Cause = if (step == .watchdog) .watchdog else .system_request;
    mark(@fromBackingInt(@backingInt(Check.software) + @as(u5, @intCast(index))), works and hal.reset.cause() == expected);
}

fn keeps_date(result: *const Reset) bool {
    return rtc.is_set() and result.date_after >= result.date_before and result.date_after < @as(u32, result.date_before) + 5_000;
}

/// A new count, and the next start would find no date either.
fn has_no_date() bool {
    return !rtc.is_set() and is_error(rtc.get_time(), error.NotSet) and is_error(rtc.set_alarm(0, ring), error.NotSet) and
        stamp().count < 1 << 20 and retained_word("checksum").* == 0;
}

/// The starts that the test wants, by the count in ticks after an overflow. A count is some ticks old and the flag of the
/// overflow is not, so the driver can find them on different sides of it. That happens at some of the positions. With a
/// slower CPU clock they are further ahead of the overflow.
const first_position = -16;
const all_positions = std.math.maxInt(@FieldType(OverflowAtStart, "reached"));
/// One for each, the first, and more if a bootloader takes longer than the time before.
const most_starts = 40;

fn next_position() i32 {
    return first_position + @as(i32, @ctz(~record.overflow_at_start.reached));
}

/// Resets the chip with a date and shortly before an overflow. The next start comes some milliseconds before its position.
fn reset_before_overflow() noreturn {
    self_test.enter(Step.overflow_at_start);
    const result = &record.overflow_at_start;
    // The first time the bootloader takes is not known.
    const ticks: i32 = if (result.starts == 0) 1 << 16 else @as(i32, result.ticks) + 256;
    written_count = @bitCast(next_position() - ticks);
    set_count(written_count);
    _ = note(rtc.set_time(start_date));
    save(.overflow_at_start);
    boot_flag.* = boots_at_once;
    hal.reset.request();
}

/// After the reset of `reset_before_overflow` and before the start of the driver, which cannot tell this wait from a
/// longer bootloader. Returns the position of the start.
fn wait_for_position() i32 {
    const result = &record.overflow_at_start;
    result.starts += 1;
    // Without its clock (GCLK.CLKCTRL.CLKEN) the RTC would hold the bus, and the driver finds no date.
    if (found.clock & 1 << 14 == 0) return std.math.minInt(i32);
    const wanted = next_position();
    var count = read_count();
    result.ticks = narrow(u16, count -% written_count);
    if (result.starts == 1) return @bitCast(count);
    // Two reads.
    const near = 12;
    var timeout: hal.time.Timeout = .init(100_000);
    while (@as(i32, @bitCast(count)) < wanted - near and !timeout.expired()) count = read_count();
    const left = std.math.cast(u4, wanted -% @as(i32, @bitCast(count))) orelse return @bitCast(count);
    const start = hal.time.get_ticks();
    while (hal.time.get_ticks() - start < @as(u32, left) * (hal.clocks.main_hz / @max(rtc.min_rate / 1_000, record.rate_hz))) {}
    return wanted;
}

/// uf2-samdx1 inc/uf2.h DBL_TAP_PTR and DBL_TAP_MAGIC_QUICK_BOOT. The bootloader starts the image without its wait for
/// a second press of the button. The test also works with one that does not know it.
const boot_flag: *volatile u32 = @ptrFromInt(0x2000_7ffc);
const boots_at_once = 0xf026_69ef;

fn judge_overflow(position: i32) void {
    const result = &record.overflow_at_start;
    if (std.math.cast(u4, position - first_position)) |bit| result.reached |= @as(u16, 1) << bit;
    // The second date is from after the overflow.
    var works = has_start_date();
    hal.time.sleep_ms(2);
    works = has_start_date() and works;
    if (works) return;
    if (result.lost == 0) result.first_lost = std.math.lossyCast(i8, position);
    result.lost += 1;
}

fn has_start_date() bool {
    return milliseconds_since(start_date) < 5_000;
}
