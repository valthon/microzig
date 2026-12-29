//! Runs the steps of power_steps.zig and the driver of the RTC on a model of the RTC, SysTick and the CPU's sleep.
//! "DS" is DS40001882L.
const std = @import("std");
const rtc = @import("rtc.zig");
const rtc_tests = @import("rtc_tests.zig");
const steps = @import("power_steps.zig");
const testing = std.testing;

const cpu_mhz = 48;
const wrap_us = 1 << 18;
const wrap_cycles = cpu_mhz * wrap_us;

/// The CPU clock is right here. A real one that is up to 6.25 % slow or 2.1 % fast (DS Table 37-52) sees the RTC so much
/// faster or slower.
const rates = [_]u64{ rtc.min_rate * 1_000 / 1_021, rtc.min_rate, rtc.nominal_rate, rtc.max_rate, rtc.max_rate * 10_000 / 9_375 };

const Model = struct {
    rtc: rtc_tests.Model = .{},
    state: rtc_tests.State = undefined,
    /// Those of SysTick that its handler has counted.
    wraps: u64 = 0,
    /// When another interrupt comes, in CPU cycles.
    interrupt_at: ?u64 = null,
    /// The next WFI ends without an interrupt.
    is_spurious: bool = false,
    waits: usize = 0,
    /// What handlers have to say to the guard.
    work: bool = false,
    /// When the handler has run.
    work_since: u64 = 0,
    asked_masked: usize = 0,
    asked_unmasked: usize = 0,

    /// `ready` asks about `work`.
    const Guard = struct {
        model: *Model,

        pub fn ready(guard: Guard) bool {
            const model = guard.model;
            model.rtc.access();
            if (model.rtc.masked) model.asked_masked += 1 else model.asked_unmasked += 1;
            return model.work;
        }
    };

    fn start(model: *Model) !void {
        rtc_tests.attach(&model.state, &model.rtc);
        model.rtc.action = make_work;
        try model.state.init();
        running = model;
        alarms = 0;
        model.catch_up();
    }

    /// Moves the counter, as if that much of its range had passed.
    fn move_count(model: *Model, count: u32) void {
        model.rtc.kept.count = count;
    }

    fn now_us(model: *const Model) u64 {
        return model.rtc.now / cpu_mhz;
    }

    fn sleep(model: *Model, until: ?u64) steps.Error!steps.Slept {
        const result = steps.sleep(model, until, Guard{ .model = model });
        // Whatever happened.
        try_expect(!model.rtc.masked);
        try_expect(model.state.sleep_end == null);
        return result;
    }

    /// The handlers of what does not belong to the RTC, unless interrupts are masked.
    fn catch_up(model: *Model) void {
        if (model.interrupt_at) |at| if (model.rtc.now >= at) {
            model.interrupt_at = null;
            model.rtc.act_at = model.rtc.accesses;
            model.rtc.run_handlers();
        };
        if (!model.rtc.masked) model.wraps = model.rtc.now / wrap_cycles;
    }

    fn systick_pending(model: *const Model) bool {
        const waiting = model.rtc.now / wrap_cycles - model.wraps;
        // Another one would be lost.
        std.debug.assert(waiting <= 1);
        return waiting != 0;
    }

    fn action_pending(model: *const Model) bool {
        return if (model.rtc.act_at) |at| model.rtc.accesses >= at else false;
    }

    fn rtc_pending(model: *const Model) bool {
        return model.rtc.line_pending and model.rtc.line_enabled;
    }

    const CriticalSection = struct {
        model: *Model,
        inner: @typeInfo(@TypeOf(rtc_tests.Model.enter_critical_section)).@"fn".return_type.?,

        pub fn leave(cs: CriticalSection) void {
            cs.inner.leave();
            cs.model.catch_up();
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        const inner = model.rtc.enter_critical_section();
        if (!inner.was_masked) model.wraps = model.rtc.now / wrap_cycles;
        return .{ .model = model, .inner = inner };
    }

    pub fn is_foreground(model: *Model) bool {
        return model.rtc.is_foreground();
    }

    pub fn now(model: *Model) u64 {
        const cycles = model.rtc.cycles();
        model.catch_up();
        // It panics if the time would be wrong.
        _ = model.systick_pending();
        return cycles / cpu_mhz;
    }

    pub fn cycles_per_us(_: *Model) u32 {
        return cpu_mhz;
    }

    pub fn rtc_is_running(model: *Model) bool {
        return model.state.phase != .off;
    }

    pub fn stamp(model: *Model) !rtc.Stamp {
        defer model.catch_up();
        return model.state.stamp();
    }

    pub fn slowest_rate(model: *Model) u32 {
        return model.state.clock.slowest;
    }

    pub fn set_sleep_end(model: *Model, count: u64) !void {
        defer model.catch_up();
        return model.state.set_sleep_end(count);
    }

    pub fn clear_sleep_end(model: *Model) void {
        model.state.clear_sleep_end();
    }

    pub fn has_sleep_end(model: *Model) bool {
        model.rtc.access();
        return model.state.sleep_end != null;
    }

    /// A pending interrupt ends it whether or not interrupts are masked, as in `Registers.wait_for_interrupt`.
    pub fn wait_for_interrupt(model: *Model) void {
        std.debug.assert(model.rtc.masked);
        model.waits += 1;
        model.rtc.access();
        model.catch_up();
        if (model.is_spurious) {
            model.is_spurious = false;
            return;
        }
        while (!model.systick_pending() and !model.action_pending() and !model.rtc_pending()) {
            // The sleep would go on although there is work.
            std.debug.assert(!model.work);
            var step = (model.wraps + 1) * wrap_cycles - model.rtc.now;
            if (model.interrupt_at) |at| step = @min(step, at - model.rtc.now);
            const quiet: u64 = model.rtc.quiet_ticks();
            step = @min(step, if (quiet < 2) 48 else @as(u64, @intCast((quiet - 1) * @as(u128, 48_000_000_000) / model.rtc.rate)));
            model.rtc.pass(step);
            model.catch_up();
            model.rtc.run_handlers();
        }
    }

    pub fn is_only_early_compare(model: *Model) bool {
        model.rtc.access();
        if (model.systick_pending() or model.action_pending() or !model.rtc_pending()) return false;
        return model.state.is_early_compare();
    }
};

fn try_expect(ok: bool) void {
    if (!ok) @panic("the sleep left something behind");
}

fn make_work(model: *rtc_tests.Model) void {
    running.work = true;
    running.work_since = model.now;
}

var running: *Model = undefined;
var alarms: usize = 0;

fn ring() void {
    alarms += 1;
}

test "sleep refuses a handler and masked interrupts, and a time without the RTC" {
    var model: Model = .{};
    rtc_tests.attach(&model.state, &model.rtc);
    running = &model;
    try testing.expectError(error.RtcNotRunning, model.sleep(1_000));
    // Without a time the RTC is not needed.
    try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .idle }, try model.sleep(null));
    try testing.expect(!model.rtc.bus_open);
    try model.start();
    model.rtc.in_handler = true;
    try testing.expectError(error.NotForeground, model.sleep(null));
    model.rtc.in_handler = false;
    model.rtc.masked = true;
    try testing.expectError(error.NotForeground, steps.sleep(&model, 1_000, Model.Guard{ .model = &model }));
    try testing.expect(model.rtc.masked);
}

test "without a time the next interrupt ends the sleep, and SysTick at the latest" {
    var model: Model = .{};
    try model.start();
    for (1..4) |wrap| {
        try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .idle }, try model.sleep(null));
        try testing.expectEqual(wrap, model.rtc.now / wrap_cycles);
        try testing.expect(model.rtc.now % wrap_cycles < 48 * 48);
    }
    const at = model.rtc.now + 5_000_000;
    model.interrupt_at = at;
    try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .idle }, try model.sleep(null));
    try testing.expect(model.rtc.now >= at and model.rtc.now < at + 48 * 48);
    try testing.expectEqual(4, model.waits);
    // Its handler ran before `sleep` returned.
    try testing.expectEqual(steps.Slept{ .reason = .ready, .depth = null }, try model.sleep(null));
    try testing.expectEqual(4, model.waits);
}

/// Sleeps until the time has come. Counts how often another interrupt ended the sleep.
fn sleep_until(model: *Model, until: u64) !usize {
    var others: usize = 0;
    while (true) {
        const slept = try model.sleep(until);
        switch (slept.reason) {
            .deadline => {
                try testing.expect(model.now_us() >= until);
                return others;
            },
            .interrupt => others += 1,
            .ready => return error.TestUnexpectedResult,
        }
        try testing.expect(others < 20);
    }
}

test "a sleep until a time is never early, and late by no more than the clocks differ" {
    for (rates) |rate| for (0..12) |phase| for ([_]u64{ 0, 1, 999, 1_000, 1_001, 1_300, 1_650, 2_000, 5_000, 60_000, 200_000, 262_143, 262_144, 300_000, 1_000_000 }) |duration| {
        var model: Model = .{ .rtc = .{ .rate = rate, .fraction = phase * 48_000_000_000 / 12 } };
        try model.start();
        model.rtc.pass(phase * wrap_cycles / 12 + phase * 7);
        model.catch_up();
        const waits = model.waits;
        const until = model.now_us() + duration;
        const wraps = until / wrap_us - model.now_us() / wrap_us;
        const others = try sleep_until(&model, until);
        // Two CPU clock's tolerance of a period, and the handler of the RTC.
        try testing.expect(model.now_us() - until <= 5_500 + 1_000);
        if (rate >= rtc.min_rate) try testing.expect(model.now_us() - until <= 1_000);
        // Only SysTick has ended it in between.
        try testing.expect(others <= wraps);
        // At most 37 % is left each time.
        try testing.expect(model.waits - waits <= wraps + 6);
        try testing.expectEqual(0, model.rtc.handled -| (wraps + 8));
        if (duration < steps.min_idle_us) try testing.expectEqual(waits, model.waits);
        if (duration >= 60_000) try testing.expect(model.waits > waits);
    };
}

test "a time near the end of a SysTick period ends the sleep with the period or the compare" {
    for (rates) |rate| for (0..60) |step| {
        var model: Model = .{ .rtc = .{ .rate = rate } };
        try model.start();
        model.rtc.pass(20 * wrap_cycles / 100);
        model.catch_up();
        // 300 µs around the end of this period.
        const until = wrap_us - 150 + step * 5;
        _ = try sleep_until(&model, until);
        try testing.expect(model.now_us() - until <= 5_500 + 1_000);
    };
}

test "a SysTick period that ends right before the sleep brings the time into the next one" {
    for (0..200) |step| {
        var model: Model = .{};
        try model.start();
        model.rtc.pass(wrap_cycles - model.rtc.now - step * 24);
        model.catch_up();
        const until = wrap_us + 100_000;
        try testing.expect(try sleep_until(&model, until) <= 1);
        try testing.expect(model.now_us() - until <= 1_000);
    }
}

test "a time that has passed ends the call at once, also one that is reached at that moment" {
    var model: Model = .{};
    try model.start();
    model.rtc.pass(wrap_cycles);
    model.catch_up();
    for ([_]u64{ 0, 1, model.now_us() - 1, model.now_us() }) |until| {
        const began = model.rtc.now;
        try testing.expectEqual(steps.Slept{ .reason = .deadline, .depth = null }, try model.sleep(until));
        try testing.expect(model.rtc.now - began < 48 * 20);
        // The guard comes first.
        model.work = true;
        try testing.expectEqual(steps.Slept{ .reason = .ready, .depth = null }, try model.sleep(until));
        model.work = false;
    }
    try testing.expectEqual(0, model.waits);
}

test "a time far away, also beyond the range of the count, moves no compare" {
    for ([_]u64{ 300_000, 1 << 32, 200 * 3_600 * 1_000_000, 1 << 50, std.math.maxInt(u64) - 1, std.math.maxInt(u64) }) |later| {
        var model: Model = .{};
        try model.start();
        const compare = model.rtc.kept.compare;
        try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .idle }, try model.sleep(model.now_us() +| later));
        try testing.expectEqual(1, model.rtc.now / wrap_cycles);
        try testing.expectEqual(compare, model.rtc.kept.compare);
        try testing.expectEqual(0, model.rtc.handled);
    }
}

/// `null` for none.
const untils = [_]?u64{ null, 500, 1_100, 3_000, 100_000, 10_000_000 };

test "work that a handler announces at any access ends the sleep, and is not slept over" {
    for (untils) |duration| for ([_]u32{ 48, 240 }) |access_cycles| {
        var at: u64 = 1;
        var before_wait: usize = 0;
        while (true) : (at += 1) {
            var model: Model = .{ .rtc = .{ .access_cycles = access_cycles } };
            try model.start();
            const until = if (duration) |us| model.now_us() + us else null;
            model.rtc.act_at = model.rtc.accesses + at;
            const slept = try model.sleep(until);
            if (!model.rtc.acted) break;
            // The longest way is the arming, with three synchronizations, and the handler of the RTC.
            try testing.expect(model.rtc.now - model.work_since < 2_500 * 48);
            switch (slept.reason) {
                .ready => {},
                .interrupt => {
                    try testing.expectEqual(.idle, slept.depth.?);
                    before_wait += 1;
                },
                .deadline => try testing.expect(model.now_us() >= until.?),
            }
            // It is there for the next call.
            try testing.expectEqual(.ready, (try model.sleep(null)).reason);
        }
        try testing.expect(at > 4);
        // Between the guard and the WFI are at least two accesses.
        if (duration == null or duration.? >= 3_000) try testing.expect(before_wait >= 2);
    };
}

test "an interrupt at any time of the sleep ends it" {
    for (untils) |duration| for (0..400) |step| {
        var model: Model = .{};
        try model.start();
        const until = if (duration) |us| model.now_us() + us else null;
        const at = model.rtc.now + step * step * 60;
        model.interrupt_at = at;
        const slept = try model.sleep(until);
        if (slept.reason == .deadline) {
            try testing.expect(model.now_us() >= until.?);
        } else if (model.rtc.acted) {
            try testing.expect(model.rtc.now - at < 2_500 * 48);
        } else {
            // SysTick was first.
            try testing.expectEqual(1, model.rtc.now / wrap_cycles);
        }
    };
}

test "the guard is asked with interrupts masked before the chip sleeps, and with interrupts on instead of a sleep" {
    var model: Model = .{};
    try model.start();
    _ = try model.sleep(null);
    try testing.expectEqual(1, model.asked_masked);
    try testing.expectEqual(0, model.asked_unmasked);
    const slept = try model.sleep(model.now_us() + 900);
    try testing.expectEqual(steps.Slept{ .reason = .deadline, .depth = null }, slept);
    try testing.expectEqual(1, model.asked_masked);
    try testing.expect(model.asked_unmasked > 100);
}

test "a WFI that ends without an interrupt ends the call, and the time is still not early" {
    for ([_]?u64{ null, 2_000, 100_000 }) |duration| {
        var model: Model = .{ .is_spurious = true };
        try model.start();
        const until = if (duration) |us| model.now_us() + us else null;
        try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .idle }, try model.sleep(until));
        if (until) |us| try testing.expectEqual(0, try sleep_until(&model, us));
    }
}

test "an alarm and a time of a sleep share the compare" {
    for (rates) |rate| for (0..80) |step| for ([_]u64{ 1_500, 40_000 }) |duration| {
        var model: Model = .{ .rtc = .{ .rate = rate } };
        try model.start();
        try model.state.set_time(1_000_000);
        const until = model.now_us() + duration;
        // One millisecond is a tick.
        model.state.clock.rate = 1_000_000;
        // Around the compare for the time, which is early by the ratio of the rates.
        const distance = (until - model.now_us()) * rtc.min_rate / 1_000_000_000 + step -| 40;
        try model.state.set_alarm(try model.state.get_time() + distance, ring);
        const others = try sleep_until(&model, until);
        // The alarm may have come between two parts of the call.
        try testing.expect(others <= 1);
        model.rtc.wait_ms(30);
        try testing.expectEqual(1, alarms);
        try testing.expectEqual(model.state.refresh, model.state.armed);
    };
}

test "an alarm ends a sleep" {
    for ([_]?u64{ null, 100_000 }) |duration| {
        var model: Model = .{};
        try model.start();
        try model.state.set_time(1_000_000);
        try model.state.set_alarm(1_000_020, ring);
        const until = if (duration) |us| model.now_us() + us else null;
        try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .idle }, try model.sleep(until));
        try testing.expectEqual(1, alarms);
        try testing.expect(model.now_us() < 25_000);
    }
}

test "the refresh of the record does not end a sleep, and an overflow of the count does" {
    for ([_]u32{ 1 << 30, 2 << 30, 3 << 30, 0 }) |event| for ([_]?u64{ null, 60_000 }) |duration| for (1..60) |ticks| {
        var model: Model = .{};
        try model.start();
        // Between the start and 60 ms.
        const distance = if (ticks < 40) ticks else ticks * 30;
        model.move_count(event -% @as(u32, @intCast(distance)));
        // As if the refreshes before had come.
        try model.state.set_time(1_000_000);
        const until = if (duration) |us| model.now_us() + us else null;
        const slept = try model.sleep(until);
        if (event == 0) {
            // One that comes between two parts of the call is no reason either.
            if (distance > 100 and until == null) try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .idle }, slept);
            model.rtc.wait_ms(1);
            try testing.expectEqual(1, model.state.high);
        } else {
            if (until == null) {
                try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .idle }, slept);
                try testing.expectEqual(1, model.rtc.now / wrap_cycles);
            } else try testing.expectEqual(steps.Slept{ .reason = .deadline, .depth = .idle }, slept);
            try testing.expect(model.state.refresh > event);
        }
        if (until) |us| if (slept.reason == .interrupt) {
            try testing.expectEqual(0, try sleep_until(&model, us));
        };
    };
}

fn stop_the_clock(model: *rtc_tests.Model) void {
    model.never_synchronizes = true;
}

test "a clock that stops at any access gives an error or a sleep that still ends" {
    for ([_]u64{ 1_100, 3_000, 100_000 }) |duration| {
        var errors: usize = 0;
        var at: u64 = 1;
        while (true) : (at += 1) {
            // Slow, so that few of the accesses only wait.
            var model: Model = .{ .rtc = .{ .access_cycles = 240 } };
            try model.start();
            model.rtc.action = stop_the_clock;
            const until = model.now_us() + duration;
            model.rtc.act_at = model.rtc.accesses + at;
            for (0..3) |_| {
                const slept = model.sleep(until) catch |err| {
                    try testing.expectEqual(error.RtcNotRunning, err);
                    errors += 1;
                    break;
                };
                if (slept.reason != .deadline) continue;
                try testing.expect(model.now_us() >= until);
                break;
            } else return error.TestUnexpectedResult;
            if (!model.rtc.acted) break;
        }
        try testing.expect(errors > 10);
    }
}

test "the compare for a time is set again if it has come before the chip sleeps" {
    // The first one takes until after the compare, and not until the time. The second one takes longer than a period of
    // SysTick.
    try expect_rearm(delay_by(16_500), 10);
    try expect_rearm(delay_by(300_000), 0);
}

fn delay_by(comptime duration_us: u64) *const fn (*rtc_tests.Model) void {
    return struct {
        fn run(model: *rtc_tests.Model) void {
            model.pass(duration_us * cpu_mhz);
            running.work_since = model.now;
        }
    }.run;
}

/// `min` is in how many of the runs the chip has to sleep after the delay.
fn expect_rearm(delay: *const fn (*rtc_tests.Model) void, min: usize) !void {
    var went_on: usize = 0;
    var at: u64 = 1;
    while (true) : (at += 1) {
        var model: Model = .{ .rtc = .{ .access_cycles = 240 } };
        try model.start();
        model.rtc.action = delay;
        model.rtc.act_at = model.rtc.accesses + at;
        const until = model.now_us() + 20_000;
        try testing.expect(try sleep_until(&model, until) <= 1);
        // Without the compare the sleep would go on until SysTick ends it.
        // An arming that goes on, and the handler of the RTC, come after the delay.
        try testing.expect(model.now_us() - @max(until, model.work_since / cpu_mhz) <= 1_500);
        if (!model.rtc.acted) break;
        went_on += @intFromBool(model.waits != 0 and model.rtc.handled > 1);
    }
    try testing.expect(went_on >= min);
}
