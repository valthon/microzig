const std = @import("std");
const microzig = @import("microzig");
const root = @import("root");
const hal = microzig.hal;
const lp = hal.low_power;
const wall = hal.rtc;
const timer = hal.system_timer.num(0);
const is_rp2040 = hal.compatibility.chip == .RP2040;
const clock_registers = microzig.chip.peripherals.CLOCKS;

const source: lp.DormantSource = if (is_rp2040) .xosc_for_rtc else .lposc;
const reset_date = if (is_rp2040) wall.DateTime{
    .year = 2026,
    .month = 1,
    .day = 1,
    .day_of_week = .Thursday,
    .hour = 0,
    .minute = 0,
    .second = 0,
} else {};
const clock_pin = hal.gpio.num(if (is_rp2040) 25 else 21);
const asserted_pin = hal.gpio.num(2);
const clock_bit: u48 = @as(u48, 1) << @backingInt(clock_pin);
const asserted_bit: u48 = @as(u48, 1) << @backingInt(asserted_pin);
const clock_wake = [_]lp.GPIO_Wake{.{ .pin = clock_pin, .events = .{ .rise = 1 } }};
const level_wake = [_]lp.GPIO_Wake{.{ .pin = asserted_pin, .events = .{ .high = 1 } }};

const Measurement = struct {
    timer_us: u64 = 0,
    slept_ms: u64 = 0,
    wall_ms: u64 = 0,
    wake_gpio: u48 = 0,
    alarm: bool = false,
    cycles: u8 = 0,
    requested_lead_ms: ?u64 = null,
    lead_checked: ?u64 = null,
    lead_to_write: u64 = 0,
    dormant_writes: u8 = 0,
    max_reset_reads: [2]u32 = @splat(0),
    max_lock_reads: [2]u32 = @splat(0),
    restored_clock: bool = false,
};

var measurement: Measurement = .{};
var skip_recheck = false;
var seconds_only = false;

pub fn skip_raw_recheck() bool {
    return skip_recheck;
}

pub fn rtc_seconds_only() bool {
    return seconds_only;
}

pub fn mark_lead_check() void {
    root.mark_step();
    measurement.lead_checked = if (is_rp2040) timer.read() else wall.get_time();
}

pub fn mark_dormant_write() void {
    measurement.dormant_writes += 1;
    root.mark_step();
    const now = if (is_rp2040) timer.read() else wall.get_time();
    if (measurement.lead_checked) |start| measurement.lead_to_write = @max(measurement.lead_to_write, now -| start);
}

var guarded_start: u64 = 0;
var guarded_restore: u64 = 0;
var guarded_budget: u32 = 0;

pub fn mark_guard_restore(budget: u32) void {
    guarded_budget = budget;
    guarded_start = timer.read();
    guarded_restore = 0;
}

pub fn guard_restore_us() u64 {
    return guarded_restore;
}

pub fn guard_budget_us() u32 {
    return guarded_budget;
}

pub fn finish_guard_restore() void {
    guarded_restore = timer.read() - guarded_start;
}

pub fn clock_restore(reads: anytype) void {
    for (reads, 0..) |pll, index| {
        measurement.max_reset_reads[index] = @max(measurement.max_reset_reads[index], pll.reset);
        measurement.max_lock_reads[index] = @max(measurement.max_lock_reads[index], pll.lock);
    }
    measurement.restored_clock = true;
}

pub fn run() void {
    if (is_rp2040)
        root.log("INFO RP2040 RTC dormant elapsed time has one-second resolution. TIMER cannot resolve the fractional interval while dormant.", .{});
    run_dormant_case("deadlines", deadlines);
    run_dormant_case("dormant_timer", dormant_timer);
    run_dormant_case("dormant_gpio", dormant_gpio);
    run_dormant_case("dormant_asserted", dormant_asserted);
    if (is_rp2040) {
        run_dormant_case("rtc_already_matching", rtc_already_matching);
        root.log("INFO dormant_gpio xosc/rosc without a running on-chip pin driver is a fixture gap", .{});
    }
}

fn enter_dormant(wake: anytype, comptime selected: lp.DormantSource, comptime opts: lp.Options) lp.Error!lp.WakeResult {
    root.mark_step();
    root.suspend_guard();
    defer root.resume_guard();
    return lp.dormant(wake, selected, opts);
}

fn run_dormant_case(name: []const u8, test_case: *const fn () anyerror!void) void {
    measurement = .{};
    defer root.end_case();
    root.begin_case(name, true) catch |err| {
        root.result(name, err);
        return;
    };
    root.usb_down();
    const outcome = test_case();
    if (outcome) |_| {} else |err| {
        if (err == error.Timeout) lp.retry_restore() catch |restore_err| {
            root.usb_up() catch |usb_err| {
                root.result(name, usb_err);
                return;
            };
            root.result(name, restore_err);
            return;
        };
    }
    root.usb_up() catch |err| {
        root.result(name, err);
        return;
    };

    // Ten milliseconds of reads at the boot ROSC ceilings, including A3.
    // RP2040 §2.17.1 and RP2350 §8.3.1.
    const max_pll_reads = if (is_rp2040) 120_000 else 960_000;
    root.log("INFO {s} timer_us={d} slept_ms={d} wall_ms={d} gpio=0x{x} alarm={} cycles={d}", .{
        name,              measurement.timer_us, measurement.slept_ms, measurement.wall_ms, measurement.wake_gpio,
        measurement.alarm, measurement.cycles,
    });
    root.log("INFO {s} lead_read_to_write_{s}={d}", .{
        name, if (is_rp2040) "rosc_scaled_ticks" else "ms", measurement.lead_to_write,
    });
    var pll_evidence_ok = measurement.restored_clock;
    for ([_][]const u8{ "SYS", "USB" }, measurement.max_reset_reads, measurement.max_lock_reads) |pll, reset, lock| {
        root.log("INFO {s} PLL_{s}_RESET_DONE_reads={d} PLL_{s}_LOCK_reads={d} max_reads={d}", .{
            name, pll, reset, pll, lock, max_pll_reads,
        });
        pll_evidence_ok = pll_evidence_ok and reset != 0 and lock != 0 and reset < max_pll_reads and lock < max_pll_reads;
    }
    if (measurement.requested_lead_ms) |lead_ms|
        root.log("INFO {s} rejected_requested_lead_ms={d}", .{ name, lead_ms });
    if (outcome) |_| {
        if (!pll_evidence_ok and !std.mem.eql(u8, name, "deadlines")) {
            root.result(name, error.ClockRestoreEvidence);
            return;
        }
    } else |_| {}
    root.result(name, outcome);
}

fn load_rtc(date: wall.DateTime) !void {
    try wall.set_datetime(date);
    // RP2040 §4.8.4: LOAD becomes visible after two clk_rtc periods.
    hal.time.sleep_us(100);
    if (!std.meta.eql(wall.get_datetime(), date)) return error.RtcLoadMismatch;
}

fn prepare_rtc() !wall.DateTime {
    try load_rtc(reset_date);
    return reset_date;
}

fn rtc_deadline(now: wall.DateTime, plus_seconds: u6) wall.DateTime {
    var target = now;
    // The fixture resets its calendar to midnight before every case.
    target.second += plus_seconds;
    return target;
}

fn collect(wake: lp.WakeResult, before: u64) error{NoWallClock}!void {
    measurement.timer_us += timer.read() - before;
    measurement.slept_ms += wake.slept_ms orelse return error.NoWallClock;
    measurement.wake_gpio |= wake.gpio;
    measurement.alarm = measurement.alarm or wake.rtc_alarm or wake.aon_alarm;
    measurement.cycles += 1;
}

fn expect_refusal(expected: lp.Error, result: lp.Error!lp.WakeResult) !void {
    if (result) |_| return error.UnexpectedWake else |err| {
        if (err != expected) return err;
    }
}

fn deadlines() anyerror!void {
    const now = timer.read();
    if (lp.sleep(.{ .system_timer = now -| 5 }, .{})) |_| {
        return error.PastDeadlineAccepted;
    } else |err| {
        if (err != error.DeadlineTooClose) return err;
    }
    if (lp.sleep(.{ .system_timer = now + (1 << 31) + 100_000 }, .{})) |_| {
        return error.FarDeadlineAccepted;
    } else |err| {
        if (err != error.DeadlineTooFar) return err;
    }
    if (is_rp2040) {
        const initial = try prepare_rtc();
        try expect_refusal(error.WatchdogConflict, lp.dormant(.{
            .rtc_alarm = rtc_deadline(initial, 3),
        }, .xosc_for_rtc, .{}));
        root.log("INFO watchdog refused dormant xosc_for_rtc", .{});

        const before_year_end: wall.DateTime = .{
            .year = 2024,
            .month = 12,
            .day = 31,
            .day_of_week = .Tuesday,
            .hour = 23,
            .minute = 59,
            .second = 59,
        };
        const midnight: wall.DateTime = .{
            .year = 2025,
            .month = 1,
            .day = 1,
            .day_of_week = .Wednesday,
            .hour = 0,
            .minute = 0,
            .second = 0,
        };
        try load_rtc(before_year_end);
        try expect_refusal(error.DeadlineTooClose, enter_dormant(.{ .rtc_alarm = midnight }, source, .{}));
        if (measurement.lead_checked == null or !std.meta.eql(wall.get_datetime(), before_year_end))
            return error.RtcLeadWindowMissed;
        if (measurement.dormant_writes != 0) return error.ShortLeadAccepted;
        measurement.requested_lead_ms = 1_000;

        // Leave a full second of headroom for Prepare while still crossing the year.
        try load_rtc(before_year_end);
        const target = rtc_deadline(midnight, 2);
        const before = timer.read();
        const wake = try enter_dormant(.{ .rtc_alarm = target }, source, .{});
        if (measurement.dormant_writes != 1 or !wake.rtc_alarm or !std.meta.eql(wall.get_datetime(), target))
            return error.RtcWakeMissing;
        try collect(wake, before);

        var invalid = midnight;
        invalid.month = 2;
        invalid.day = 29;
        try expect_refusal(error.InvalidDeadline, enter_dormant(.{ .rtc_alarm = invalid }, source, .{}));
    } else {
        // The watchdog is still on at this point, before the unguarded W2 check.
        try expect_refusal(error.WatchdogConflict, lp.dormant(.{ .aon_alarm = wall.get_time() + 150 }, source, .{}));
        asserted_pin.set_direction(.in);
        asserted_pin.set_function(.sio);
        asserted_pin.set_input_enabled(true);
        asserted_pin.set_pull(.up);
        defer asserted_pin.set_pull(.disabled);
        try wait_asserted_pin();
        try expect_refusal(error.WatchdogConflict, lp.dormant(.{ .gpio = &level_wake }, .rosc, .{}));
        root.log("INFO watchdog refused dormant rosc", .{});
        const before = timer.read();
        const result = enter_dormant(.{ .aon_alarm = wall.get_time() + 9 }, source, .{});
        measurement.timer_us = timer.read() - before;
        try expect_refusal(error.DeadlineTooClose, result);
        measurement.requested_lead_ms = 9;
    }
}

fn dormant_timer() anyerror!void {
    if (is_rp2040) {
        var deadline = try prepare_rtc();
        // Repeated RTC clock switches should preserve the calendar's progression.
        // The fixture observes whole RTC seconds and reports the independent
        // system timer's awake ticks across the same three cycles.
        for (0..3) |_| {
            deadline = rtc_deadline(deadline, 3);
            const before = timer.read();
            const wake = try enter_dormant(.{ .rtc_alarm = deadline }, source, .{});
            if (!wake.rtc_alarm or (wake.slept_ms orelse 0) < 2_000) return error.RtcWakeMissing;
            try collect(wake, before);
        }
        measurement.wall_ms = @as(u64, wall.get_datetime().second) * 1000;
        if (wall.get_datetime().second != deadline.second or measurement.slept_ms > 9_000)
            return error.RtcCalendarDrift;
    } else {
        const before = timer.read();
        const wake = try enter_dormant(.{ .aon_alarm = wall.get_time() + 150 }, source, .{});
        try collect(wake, before);
        if (!wake.aon_alarm or measurement.slept_ms < 100 or measurement.slept_ms > 155)
            return error.AonWakeMissing;
        if (wall.get_clock_source() != .xosc) return error.AonSourceChanged;
    }
    try verify_stopped_timer();
}

fn gpio_clocks() hal.clocks.config.Global {
    var cfg = hal.clock_config;
    if (is_rp2040) {
        // RP2040 §2.15.3: CLK_GPOUT3 AUXSRC 5 is XOSC.
        cfg.gpout3 = .{
            .input = .{ .source = .src_xosc, .freq = microzig.board.xosc_freq },
            .integer_divisor = microzig.board.xosc_freq,
        };
    } else {
        // RP2350 §8.1.3: CLK_GPOUT0 AUXSRC 7 is LPOSC.
        cfg.gpout0 = .{
            .input = .{ .source = .src_lposc, .freq = 32_768 },
            .integer_divisor = 32_768,
        };
    }
    return cfg;
}

fn dormant_gpio() anyerror!void {
    const config = comptime gpio_clocks();
    config.apply();
    defer hal.clock_config.apply();
    clock_pin.set_function(.gpck);
    clock_pin.set_input_enabled(true);
    defer {
        clock_pin.set_direction(.in);
        clock_pin.set_function(.sio);
        if (is_rp2040)
            clock_registers.CLK_GPOUT3_CTRL.modify(.{ .ENABLE = 0 })
        else
            clock_registers.CLK_GPOUT0_CTRL.modify(.{ .ENABLE = 0 });
    }
    const initial_rtc = if (is_rp2040) try prepare_rtc() else {};
    const initial_aon = if (is_rp2040) 0 else wall.get_time();
    const loops: usize = if (is_rp2040) 6 else 4;
    for (0..loops) |i| {
        const before = timer.read();
        const wake = if (is_rp2040)
            try enter_dormant(.{
                .rtc_alarm = rtc_deadline(initial_rtc, @intCast((i + 1) * 4)),
                .gpio = &clock_wake,
            }, source, .{ .clocks = config })
        else
            try enter_dormant(.{
                .aon_alarm = wall.get_time() + 2_000,
                .gpio = &clock_wake,
            }, source, .{ .clocks = config });
        try collect(wake, before);
        if (wake.gpio & clock_bit == 0 or wake.rtc_alarm or wake.aon_alarm) return error.GpoutWakeMissing;
    }
    // The periodic output and oscillator remain live while the system timer freezes.
    measurement.wall_ms = if (is_rp2040)
        @as(u64, wall.get_datetime().second - initial_rtc.second) * 1000
    else
        wall.get_time() - initial_aon;
    if (is_rp2040) {
        // The first captured edge can occur anywhere within one output period.
        // Whole RTC seconds introduce another period of quantization.
        if (measurement.wall_ms < (loops - 2) * 1000 or measurement.wall_ms > (loops + 1) * 1000)
            return error.RtcGpoutDrift;
    } else if (measurement.wall_ms < 2_000) {
        return error.DormantElapsedTooShort;
    }
    try verify_stopped_timer();
}

fn wait_asserted_pin() !void {
    const end = timer.read() + 1_000;
    while (asserted_pin.read() != 1) {
        if (timer.read() >= end) return error.PullUpNotAsserted;
    }
}

fn dormant_asserted() anyerror!void {
    asserted_pin.set_direction(.in);
    asserted_pin.set_function(.sio);
    asserted_pin.set_pull(.up);
    defer asserted_pin.set_pull(.disabled);
    asserted_pin.set_input_enabled(true);
    try wait_asserted_pin();

    const now = if (is_rp2040) try prepare_rtc() else {};
    {
        const qspi = microzig.chip.peripherals.IO_QSPI;
        const saved = qspi.DORMANT_WAKE_INTE.raw;
        qspi.DORMANT_WAKE_INTE.write_raw(saved | 1);
        defer qspi.DORMANT_WAKE_INTE.write_raw(saved);
        if (enter_dormant(.{ .gpio = &level_wake }, source, .{})) |_| {
            return error.InheritedQspiWake;
        } else |err| {
            if (err != error.WakeSourceOwned) return err;
        }
    }
    {
        if (is_rp2040) {
            try wall.alarm.configure(.{ .second = rtc_deadline(now, 3).second });
        } else {
            try wall.alarm.set_time(wall.get_time() + 150, true);
        }
        const checked = enter_dormant(.{ .gpio = &level_wake }, source, .{});
        try wall.alarm.disable();
        if (checked) |_| {
            return error.InheritedAlarm;
        } else |err| {
            if (err != error.WakeSourceOwned) return err;
        }
    }
    const before = timer.read();
    const first = if (is_rp2040)
        try enter_dormant(.{ .gpio = &level_wake, .rtc_alarm = rtc_deadline(now, 3) }, source, .{})
    else
        try enter_dormant(.{ .gpio = &level_wake, .aon_alarm = wall.get_time() + 150 }, source, .{});
    try collect(first, before);
    if (first.gpio & asserted_bit == 0 or first.rtc_alarm or first.aon_alarm or
        measurement.dormant_writes != 0)
        return error.RawWakeRecheckMissed;

    skip_recheck = true;
    defer skip_recheck = false;
    const second_before = timer.read();
    const second = if (is_rp2040)
        try enter_dormant(.{ .gpio = &level_wake, .rtc_alarm = rtc_deadline(now, 3) }, source, .{})
    else
        try enter_dormant(.{ .gpio = &level_wake, .aon_alarm = wall.get_time() + 150 }, source, .{});
    try collect(second, second_before);
    // With the raw check skipped, either the held level or the timer can wake us.
    if (measurement.dormant_writes != 1) return error.DormantWriteNotAttempted;
    if (second.gpio & asserted_bit == 0) return error.AssertedWakeMissing;
}

fn rtc_already_matching() anyerror!void {
    const now = try prepare_rtc();
    skip_recheck = true;
    seconds_only = true;
    defer {
        skip_recheck = false;
        seconds_only = false;
    }
    const before = timer.read();
    // The current second is already matched. The same comparator fires again
    // one minute later, providing a backstop if the dormant wake needs an edge.
    const wake = try enter_dormant(.{ .rtc_alarm = now }, source, .{});
    try collect(wake, before);
    if (measurement.dormant_writes != 1) return error.DormantWriteNotAttempted;
    if (!wake.rtc_alarm or (measurement.slept_ms != 0 and measurement.slept_ms != 60_000))
        return error.UnexpectedRtcMatchTiming;
}

fn verify_stopped_timer() error{TimerDidNotStop}!void {
    const wall_ms = @max(measurement.slept_ms, measurement.wall_ms);
    if (wall_ms == 0 or measurement.timer_us >= wall_ms * 250)
        return error.TimerDidNotStop;
}

fn wait_tick_source(expected: wall.ClockSource) !u64 {
    const start = timer.read();
    while (wall.get_clock_source() != expected) {
        if (timer.read() - start >= 2_000) return error.TickSwitchTimeout;
    }
    return timer.read() - start;
}

pub fn aon_tick_switch() anyerror!void {
    const aon_timer = root.aon_timer();
    errdefer aon_timer.set_clock_source(.xosc) catch |err| root.log("INFO AON cleanup: {s}", .{@errorName(err)});
    const initial = wall.get_time();
    try aon_timer.set_clock_source(.lposc);
    const to_lposc_us = try wait_tick_source(.lposc);
    const on_lposc = wall.get_time();
    hal.time.sleep_us(30_000);
    const before_xosc = wall.get_time();
    try aon_timer.set_clock_source(.xosc);
    const to_xosc_us = try wait_tick_source(.xosc);
    const after_xosc = wall.get_time();
    root.log("INFO aon_tick_switch to_lposc_us={d} to_xosc_us={d} elapsed_ms={d}", .{
        to_lposc_us, to_xosc_us, after_xosc -| initial,
    });
    if (on_lposc < initial or on_lposc - initial > 3 or before_xosc <= on_lposc or
        after_xosc < before_xosc or after_xosc - before_xosc > 3)
        return error.AonTimeDiscontinuity;
}
