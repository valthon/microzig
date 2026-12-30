//! Runs the steps of power_steps.zig and the driver of the RTC on a model of the RTC, SysTick and the CPU's sleep.
//! "DS" is DS40001882L.
const std = @import("std");
const rtc = @import("rtc.zig");
const rtc_tests = @import("rtc_tests.zig");
const steps = @import("power_steps.zig");
const systick = @import("ticks.zig");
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
    /// How long SysTick has stood still.
    stopped: u64 = 0,
    /// Those of SysTick that its counter has made.
    wraps: u64 = 0,
    systick_pending: bool = false,
    has_wrap_interrupt: bool = true,
    /// COUNTFLAG.
    has_wrapped: bool = false,
    /// When another interrupt comes, in CPU cycles.
    interrupt_at: ?u64 = null,
    /// The next WFI ends without an interrupt.
    is_spurious: bool = false,
    waits: usize = 0,
    offset_us: u64 = 0,
    /// By the driver, for the handler.
    counted_wraps: usize = 0,
    /// By the test itself.
    moved_us: i64 = 0,
    holds_: steps.Holds = .{},
    /// Until then a write to the watchdog is on its way.
    watchdog_busy_until: u64 = 0,
    /// NVMCTRL.CTRLB.SLEEPPRM, as startup leaves it.
    flash_setting: u2 = 3,
    /// The line of a pin that wakes, and from when to when it has its level.
    level: ?struct { from: u64, to: u64 = std.math.maxInt(u64) } = null,
    has_armed_lines: bool = false,
    has_pin_flag: bool = false,
    /// How often it was given to the driver.
    pins_taken: usize = 0,
    /// The mode of each WFI.
    standbys: usize = 0,
    /// At the last one.
    holds_at_wait: steps.Holds = .{},
    /// How old the counts are from the first WFI on, if not as before.
    age_after_wait: ?u8 = null,
    /// The test compares the time with a CPU clock that is off.
    has_own_clock: bool = false,
    /// A debugger keeps the clocks on in Standby.
    has_debugger: bool = false,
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
        return model.rtc.time() / cpu_mhz;
    }

    /// Moves `hal.time`.
    pub fn advance(model: *Model, us: u64) void {
        model.offset_us += us;
        model.rtc.ahead += @intCast(us * cpu_mhz);
    }

    fn sleep(model: *Model, until: ?u64) steps.Error!steps.Slept {
        return model.sleep_in(.idle, until);
    }

    fn sleep_in(model: *Model, comptime mode: steps.Mode, until: ?u64) steps.Error!steps.Slept {
        const taken = model.pins_taken;
        const result = steps.sleep(model, mode, until, Guard{ .model = model });
        // Whatever happened.
        try_expect(!model.rtc.masked);
        try_expect(model.state.sleep_end == null);
        try_expect(model.has_wrap_interrupt and !model.systick_pending);
        try_expect(!model.has_armed_lines and !model.has_pin_flag);
        // The time that has passed is `now`, as far as the CPU clock is right.
        if (!model.has_own_clock) try_expect(model.rtc.ahead <= model.moved_us * cpu_mhz);
        // Each wrap of SysTick has been counted once. A debugger can make it lose some.
        const counted: i64 = @intCast(model.offset_us * cpu_mhz);
        if (!model.has_debugger) try_expect(model.rtc.ahead == counted - @as(i64, @intCast(model.stopped)));
        const slept = result catch return result;
        try_expect((slept.reason == .pin) == (slept.lines != 0));
        try_expect((slept.reason == .pin) == (model.pins_taken != taken));
        try_expect(!slept.held_by.any() or (mode == .standby and slept.depth == .idle));
        return result;
    }

    /// The handlers of what does not belong to the RTC, unless interrupts are masked.
    fn catch_up(model: *Model) void {
        model.catch_interrupt();
        model.settle(model.rtc.masked);
    }

    fn catch_interrupt(model: *Model) void {
        if (model.interrupt_at) |at| if (model.rtc.now >= at) {
            model.interrupt_at = null;
            model.rtc.act_at = model.rtc.accesses;
            model.rtc.run_handlers();
        };
    }

    /// Looks at what SysTick and the pin have done since the last call.
    fn settle(model: *Model, is_masked: bool) void {
        const wraps = (model.rtc.now - model.stopped) / wrap_cycles;
        while (model.wraps < wraps) : (model.wraps += 1) {
            model.has_wrapped = true;
            if (model.has_wrap_interrupt and !model.systick_pending) {
                model.systick_pending = is_masked;
            } else {
                // Until somebody counts it `hal.time` is behind.
                model.rtc.ahead -= wrap_cycles;
            }
        }
        if (!is_masked) model.systick_pending = false;
        model.find_pin();
    }

    fn find_pin(model: *Model) void {
        const level = model.level orelse return;
        if (model.has_armed_lines and model.rtc.now >= level.from and model.rtc.now < level.to) model.has_pin_flag = true;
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
        model.settle(inner.was_masked);
        return .{ .model = model, .inner = inner };
    }

    pub fn is_foreground(model: *Model) bool {
        return model.rtc.is_foreground();
    }

    pub fn now(model: *Model) u64 {
        const cycles = model.rtc.cycles();
        model.catch_up();
        return cycles / cpu_mhz;
    }

    pub fn time_offset(model: *Model) u64 {
        model.rtc.access();
        return model.offset_us;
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

    pub fn fastest_rate(model: *Model) u32 {
        return model.state.clock.fastest;
    }

    pub fn holds(model: *Model) steps.Holds {
        model.rtc.access();
        model.catch_up();
        return model.holds_;
    }

    pub fn watchdog_is_busy(model: *Model) bool {
        model.rtc.access();
        model.catch_up();
        return model.rtc.now < model.watchdog_busy_until;
    }

    pub fn arm_wake_lines(model: *Model) void {
        std.debug.assert(model.rtc.masked);
        // Each time turns them off again.
        try_expect(!model.has_armed_lines);
        model.has_armed_lines = true;
        model.rtc.access();
        model.settle(true);
    }

    pub fn take_wake_lines(model: *Model) u16 {
        std.debug.assert(model.rtc.masked);
        model.rtc.access();
        model.settle(true);
        defer model.has_pin_flag = false;
        model.has_armed_lines = false;
        if (!model.has_pin_flag) return 0;
        model.pins_taken += 1;
        return pin_line;
    }

    pub fn take_wrap(model: *Model) bool {
        model.rtc.access();
        model.settle(true);
        defer model.has_wrapped = false;
        return model.has_wrapped;
    }

    pub fn set_wrap_interrupt(model: *Model, enabled: bool) void {
        std.debug.assert(model.rtc.masked);
        model.rtc.access();
        model.settle(true);
        model.has_wrap_interrupt = enabled;
    }

    pub fn is_wrap_pending(model: *Model) bool {
        model.rtc.access();
        model.settle(true);
        return model.systick_pending;
    }

    pub fn count_wrap(model: *Model) void {
        std.debug.assert(model.rtc.masked);
        model.rtc.ahead += wrap_cycles;
        model.counted_wraps += 1;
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
    pub fn wait_for_interrupt(model: *Model, mode: steps.Mode) void {
        std.debug.assert(model.rtc.masked);
        model.waits += 1;
        model.holds_at_wait = model.holds_;
        model.rtc.access();
        model.catch_up();
        if (mode == .standby) {
            // ER 1.5.7, and ER 1.5.8 with 1.14.2.
            std.debug.assert(!model.has_wrap_interrupt and !model.systick_pending);
            std.debug.assert(model.flash_setting == 3);
            std.debug.assert(!model.holds_.any());
            std.debug.assert(model.rtc.now >= model.watchdog_busy_until);
            model.standbys += 1;
        }
        defer if (model.age_after_wait) |age| {
            model.rtc.age = age;
        };
        if (model.is_spurious) {
            model.is_spurious = false;
            return;
        }
        const began = model.rtc.now;
        const is_stopped = mode == .standby and !model.has_debugger;
        defer if (is_stopped) {
            model.stopped += model.rtc.now - began;
            model.rtc.ahead -= @intCast(model.rtc.now - began);
        };
        while (!model.systick_pending and !model.action_pending() and !model.rtc_pending() and !model.has_pin_flag) {
            // The sleep would go on although there is work.
            std.debug.assert(!model.work);
            var step: u64 = std.math.maxInt(u64);
            if (!is_stopped) step = (model.wraps + 1) * wrap_cycles - (model.rtc.now - model.stopped);
            if (model.interrupt_at) |at| step = @min(step, at - model.rtc.now);
            if (model.level) |level| if (model.rtc.now < level.from) {
                step = @min(step, level.from - model.rtc.now);
            };
            const quiet: u64 = model.rtc.quiet_ticks();
            step = @min(step, if (quiet < 2) 48 else @as(u64, @intCast((quiet - 1) * @as(u128, 48_000_000_000) / model.rtc.rate)));
            model.rtc.pass(step);
            model.catch_interrupt();
            if (is_stopped) model.find_pin() else model.settle(true);
            model.rtc.run_handlers();
        }
    }

    pub fn is_only_early_compare(model: *Model) bool {
        model.rtc.access();
        if (model.systick_pending or model.action_pending() or model.has_pin_flag or !model.rtc_pending()) return false;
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

const Reason = @FieldType(steps.Slept, "reason");

/// Of the pin that wakes.
const pin_line = 1 << 3;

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
    try testing.expectError(error.NotForeground, steps.sleep(&model, .idle, 1_000, Model.Guard{ .model = &model }));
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
            .ready, .pin => return error.TestUnexpectedResult,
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

test "an offset of the time moves the wraps of SysTick, and a sleep still ends with its time" {
    for ([_]u64{ 1, 100_000, 162_144, 262_143, 262_144, 10_000_000 }) |offset| for (0..40) |step| {
        var model: Model = .{};
        try model.start();
        model.moved_us = @intCast(offset);
        model.advance(offset);
        model.rtc.pass(wrap_cycles / 2 + step * 480);
        model.catch_up();
        for ([_]u64{ 50_000, 131_072, 200_000 }) |duration| {
            const until = model.now_us() + duration;
            const wraps = (until - offset) / wrap_us - (model.now_us() - offset) / wrap_us;
            // Only SysTick ends it before.
            try testing.expect(try sleep_until(&model, until) <= wraps);
            try testing.expect(model.now_us() - until <= 1_000);
        }
    };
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
                .pin => return error.TestUnexpectedResult,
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

/// Between which the driver takes the RTC to be.
const allowed_rates = [_]u64{ rtc.min_rate, 29_000_000, rtc.nominal_rate, rtc.max_rate };

/// What a standby that ends by its time may cost at most: two ticks, the handler of the RTC and the way back.
const standby_overhead_us = 1_500;

test "a standby needs the RTC, the foreground and interrupts" {
    var model: Model = .{};
    rtc_tests.attach(&model.state, &model.rtc);
    running = &model;
    try testing.expectError(error.RtcNotRunning, model.sleep_in(.standby, null));
    try testing.expectError(error.RtcNotRunning, model.sleep_in(.standby, 10_000));
    // Also if something else would keep it at idle.
    model.holds_.usb = true;
    try testing.expectError(error.RtcNotRunning, model.sleep_in(.standby, null));
    model.holds_ = .{};
    try model.start();
    model.rtc.in_handler = true;
    try testing.expectError(error.NotForeground, model.sleep_in(.standby, null));
    model.rtc.in_handler = false;
    model.rtc.masked = true;
    try testing.expectError(error.NotForeground, steps.sleep(&model, .standby, null, Model.Guard{ .model = &model }));
    try testing.expectEqual(0, model.waits);
}

test "a standby until a time ends once, with the time reached by the bound of the clock" {
    for (allowed_rates) |rate| for ([_]bool{ false, true }) |is_calibrated| for (0..12) |phase| for ([_]u64{ 2_300, 5_000, 60_000, 262_144, 1_000_000, 3_600_000_000 }) |duration| {
        var model: Model = .{ .rtc = .{ .rate = rate, .fraction = phase * 48_000_000_000 / 12, .age = if (phase % 2 == 1) 6 else 4 } };
        try model.start();
        if (is_calibrated) {
            model.state.clock.fastest = @intCast(@min(rate * 1_004 / 1_000 + 1, rtc.max_rate));
            model.state.clock.slowest = @intCast(rate * 996 / 1_000);
        }
        model.rtc.pass(phase * wrap_cycles / 12 + phase * 7);
        model.catch_up();
        const until = model.now_us() + duration;
        const began = model.rtc.now;
        const slept = try model.sleep_in(.standby, until);
        try testing.expectEqual(.deadline, slept.reason);
        try testing.expect(!slept.held_by.any());
        try testing.expectEqual(.standby, slept.depth.?);
        try testing.expect(model.now_us() - until <= standby_overhead_us);
        const passed_us = (model.rtc.now - began) / cpu_mhz;
        try testing.expect(passed_us >= duration);
        try testing.expect(passed_us <= duration * model.state.clock.fastest / rate + standby_overhead_us);
        // The compare does not come before the time has gained enough.
        try testing.expectEqual(1, model.waits);
    };
}

test "a standby on a slow CPU, whose stamps take a third round, does not run ahead either" {
    for (allowed_rates) |rate| for ([_]u32{ 48, 240, 400, 700 }) |access_cycles| for (0..40) |phase| {
        var model: Model = .{ .rtc = .{ .rate = rate, .access_cycles = access_cycles, .fraction = phase * 48_000_000_000 / 40 } };
        try model.start();
        const stamp = try model.stamp();
        if (access_cycles == 700) try testing.expect(stamp.rounds > 2);
        for (0..3) |_| {
            const slept = try model.sleep_in(.standby, model.now_us() + 20_000);
            try testing.expectEqual(.standby, slept.depth.?);
        }
    };
}

/// Whether `hal.time` is ahead after a standby around which two counts have these ages. The RTC has the fastest rate that
/// the driver allows for, so that nothing but the tick of the bound is left.
fn runs_ahead(ages: [2]u8, rate: u64, phase: u64) !bool {
    var model: Model = .{
        .rtc = .{ .rate = rate, .fraction = phase * 48_000_000_000 / 60, .age = ages[0] },
        .age_after_wait = ages[1],
        // The caller looks at the time.
        .has_own_clock = true,
    };
    try model.start();
    model.state.clock.fastest = @intCast(rate);
    const slept = try model.sleep_in(.standby, model.now_us() + 5_000);
    try testing.expectEqual(.standby, slept.depth.?);
    return model.rtc.ahead > model.moved_us * cpu_mhz;
}

test "hal.time does not run ahead for any age of the counts, or for two that differ by a tick" {
    for (allowed_rates) |rate| for (0..60) |phase| {
        for (0..7) |age| try testing.expect(!try runs_ahead(@splat(@intCast(age)), rate, phase));
        try testing.expect(!try runs_ahead(.{ 4, 5 }, rate, phase));
        try testing.expect(!try runs_ahead(.{ 5, 4 }, rate, phase));
        // The bound has no more room than that.
        try testing.expect(try runs_ahead(.{ 6, 4 }, rate, phase));
    };
}

test "without a time a standby ends by an interrupt, a pin or an alarm, long after the period of SysTick" {
    for ([_]enum { interrupt, pin, alarm }{ .interrupt, .pin, .alarm }) |source| {
        var model: Model = .{};
        try model.start();
        try model.state.set_time(1_000_000);
        const began = model.rtc.now;
        const at = began + 3_600 * 48_000_000;
        switch (source) {
            .interrupt => model.interrupt_at = at,
            .pin => model.level = .{ .from = at, .to = at + 48 },
            .alarm => try model.state.set_alarm(1_000_000 + 3_600_000, ring),
        }
        const slept = try model.sleep_in(.standby, null);
        try testing.expectEqual(steps.Slept{
            .reason = if (source == .pin) .pin else .interrupt,
            .depth = .standby,
            .lines = if (source == .pin) pin_line else 0,
        }, slept);
        try testing.expect(model.rtc.now >= at - 48_000 and model.rtc.now - at < 48 * 1_500);
        try testing.expectEqual(1, model.waits);
        // 16 % without a calibration.
        const behind_us = model.rtc.now / cpu_mhz - model.now_us();
        try testing.expect(behind_us < 3_600_000_000 * 14 / 100);
    }
}

test "a level that is there already, or in an idle, ends the sleep by its pin" {
    inline for (.{ .idle, .standby }) |mode| for ([_]?u64{ null, 1_500, 50_000 }) |duration| for ([_]u64{ 0, 60_000 }) |from| {
        if (from != 0 and duration != null) continue;
        var model: Model = .{};
        try model.start();
        model.level = .{ .from = from * cpu_mhz };
        for (0..2) |_| {
            const slept = try model.sleep_in(mode, if (duration) |us| model.now_us() + us else null);
            try testing.expectEqual(.pin, slept.reason);
            try testing.expectEqual(pin_line, slept.lines);
        }
        try testing.expect(model.now_us() < from + 5_000);
    };
}

test "a pin comes before the time, and the guard before the pin" {
    var model: Model = .{};
    try model.start();
    model.level = .{ .from = 0 };
    const until = model.now_us() + 5_000;
    model.work = true;
    try testing.expectEqual(.ready, (try model.sleep_in(.standby, until)).reason);
    // Both together.
    for (0..400) |step| {
        var other: Model = .{};
        try other.start();
        const end = other.now_us() + 5_000;
        other.level = .{ .from = (end + step * 5) * cpu_mhz };
        const slept = try other.sleep_in(.standby, end);
        try testing.expectEqual(if (slept.lines != 0) Reason.pin else .deadline, slept.reason);
    }
}

test "a level at any moment around the entry and the end of a standby is found or gone" {
    // The interrupt that ends the sleep comes after 3 ms.
    for ([_]?u64{ null, 5_000 }) |duration| for ([_][2]usize{ .{ 0, 1_600 }, .{ 2_700, 3_100 } }) |range| {
        var found: usize = 0;
        for (range[0]..range[1]) |step| {
            var model: Model = .{};
            try model.start();
            // One that lasts for less than an access.
            const from = model.rtc.now + step * 48;
            model.level = .{ .from = from, .to = from + 60 };
            // Without it something else ends the sleep.
            model.interrupt_at = model.rtc.now + 48 * 3_000;
            const slept = try model.sleep_in(.standby, if (duration) |us| model.now_us() + us else null);
            found += @intFromBool(slept.reason == .pin);
            if (slept.reason == .pin) try testing.expect(model.rtc.now - from < 48 * 700);
        }
        try testing.expect(found > 200 and found < range[1] - range[0]);
    };
}

test "work that a handler announces at any access is not slept over in a standby" {
    for ([_]?u64{ null, 2_500, 100_000, 1 << 50 }) |duration| for ([_]u32{ 48, 240 }) |access_cycles| {
        var at: u64 = 1;
        var before_wait: usize = 0;
        while (true) : (at += 1) {
            var model: Model = .{ .rtc = .{ .access_cycles = access_cycles } };
            try model.start();
            const until = if (duration) |us| model.now_us() + us else null;
            model.rtc.act_at = model.rtc.accesses + at;
            // For the runs in which the call has fewer accesses.
            if (duration == null) model.interrupt_at = 48_000_000;
            const slept = try model.sleep_in(.standby, until);
            if (!model.rtc.acted or model.work_since >= 48_000_000) break;
            try testing.expect(model.rtc.now - model.work_since < 2_500 * 48);
            switch (slept.reason) {
                .ready => {},
                .interrupt => {
                    try testing.expectEqual(.standby, slept.depth.?);
                    before_wait += 1;
                },
                .deadline => try testing.expect(model.now_us() >= until.?),
                .pin => return error.TestUnexpectedResult,
            }
            try testing.expectEqual(.ready, (try model.sleep_in(.standby, null)).reason);
            if (duration != null and duration.? > 200_000 and at > 2_000) break;
        }
        try testing.expect(at > 20 and before_wait > 5);
    };
}

test "a wrap of SysTick at any moment of a standby is counted once" {
    var periods: usize = 0;
    for ([_]?u64{ null, 5_000 }) |duration| for (0..1_600) |step| {
        var model: Model = .{ .rtc = .{ .fraction = step * 13 % 64 * 48_000_000_000 / 64 } };
        try model.start();
        // In steps of half an access.
        model.rtc.pass(wrap_cycles - model.rtc.now - step * 24);
        model.catch_up();
        const wraps = model.wraps;
        model.interrupt_at = model.rtc.now + 48 * 6_000;
        const slept = try model.sleep_in(.standby, if (duration) |us| model.now_us() + us else null);
        // `sleep_in` looks at the count.
        try testing.expectEqual(.standby, slept.depth.?);
        try testing.expectEqual(1, model.standbys);
        periods += model.wraps - wraps;
    };
    try testing.expect(periods > 1_000);
}

test "SysTick wraps at any access of a standby that ends at once" {
    var in_standby: usize = 0;
    // A stamp ends with a tick, so the phase of the RTC moves the entry. A tick has 1465 cycles.
    for (0..20) |step| for (0..64) |phase| {
        var model: Model = .{ .is_spurious = true, .rtc = .{ .fraction = phase * 48_000_000_000 / 64 } };
        try model.start();
        model.rtc.pass(wrap_cycles - model.rtc.now - step * 960);
        model.catch_up();
        const slept = try model.sleep_in(.standby, null);
        try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .standby }, slept);
        in_standby += model.counted_wraps;
    };
    // Some came while the interrupt was off.
    try testing.expect(in_standby > 0);
}

test "a level that is there only while SysTick puts a standby off ends the call" {
    var without_wait: usize = 0;
    for (0..20) |step| for (0..64) |phase| {
        var model: Model = .{ .is_spurious = true, .rtc = .{ .fraction = phase * 48_000_000_000 / 64 } };
        try model.start();
        model.rtc.pass(wrap_cycles - model.rtc.now - step * 960);
        model.catch_up();
        const wrap = wrap_cycles;
        model.level = .{ .from = wrap - 100, .to = wrap + 100 };
        // `sleep_in` looks for a level that got lost.
        const slept = try model.sleep_in(.standby, null);
        if (slept.reason == .pin and slept.depth == null) without_wait += 1;
    };
    try testing.expect(without_wait > 0);
}

/// What the next handler does with the holds.
var next_holds: steps.Holds = .{};

fn change_holds(model: *rtc_tests.Model) void {
    _ = model;
    running.holds_ = next_holds;
}

test "a hold or a DMA channel that comes at any access keeps the sleep at idle, and one that goes lets it be a standby" {
    const channel: steps.Holds = .{ .dma = true };
    const usb: steps.Holds = .{ .usb = true, .application = true };
    for ([_][2]steps.Holds{ .{ .{}, usb }, .{ .{}, channel }, .{ usb, .{} }, .{ channel, .{} }, .{ usb, channel } }) |change| for ([_]?u64{ null, 30_000 }) |duration| {
        var depths: std.enums.EnumArray(steps.Mode, usize) = .initFill(0);
        for (1..80) |at| {
            var model: Model = .{ .rtc = .{ .access_cycles = 240 } };
            try model.start();
            model.holds_ = change[0];
            next_holds = change[1];
            model.rtc.action = change_holds;
            model.rtc.act_at = model.rtc.accesses + at;
            model.interrupt_at = null;
            if (duration == null) model.level = .{ .from = model.rtc.now + 48 * 20_000 };
            const until = if (duration) |us| model.now_us() + us else null;
            const slept = try model.sleep_in(.standby, until);
            // An interrupt that comes after the decision ends the sleep.
            if (slept.reason == .interrupt) {
                try testing.expect(model.rtc.acted);
                continue;
            }
            try testing.expectEqual(if (duration == null) Reason.pin else .deadline, slept.reason);
            // One that changes after the last WFI changes nothing any more.
            const last = model.holds_at_wait;
            // In an idle until a time, the last part can be too short.
            if (slept.depth.? == .idle) {
                try testing.expect(slept.held_by.any());
                var held_by = slept.held_by;
                held_by.too_short = false;
                try testing.expectEqual(last, held_by);
            } else try testing.expect(!last.any());
            depths.getPtr(slept.depth.?).* += 1;
        }
        // Without a time there are few accesses before the WFI.
        const min: usize = if (duration == null) 1 else 10;
        try testing.expect(depths.get(if (change[1].any()) .idle else .standby) >= min);
    };
}

test "each hold keeps a sleep at idle and is named" {
    for (0..7) |bit| {
        const holds: steps.Holds = @fromBackingInt(@as(u16, 1) << @intCast(bit));
        var model: Model = .{ .holds_ = holds };
        try model.start();
        try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .idle, .held_by = holds }, try model.sleep_in(.standby, null));
        try testing.expectEqual(1, model.rtc.now / wrap_cycles);
        // A requested idle does not ask.
        try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .idle }, try model.sleep(null));
    }
}

test "a standby of less than two milliseconds is an idle" {
    for (0..30) |step| {
        var model: Model = .{};
        try model.start();
        const duration = 1_010 + step * 100;
        const slept = try model.sleep_in(.standby, model.now_us() + duration);
        try testing.expectEqual(.deadline, slept.reason);
        try testing.expectEqual(duration < steps.min_standby_us, slept.held_by.too_short);
        try testing.expect((model.standbys == 0) == (duration < steps.min_standby_us));
    }
    var model: Model = .{};
    try model.start();
    try testing.expectEqual(steps.Slept{ .reason = .deadline, .depth = null }, try model.sleep_in(.standby, model.now_us() + 900));
}

fn feed(model: *rtc_tests.Model) void {
    running.watchdog_busy_until = model.now + 7_500 * cpu_mhz;
}

test "a standby waits for a write to the watchdog, also for a feed by a handler at any access" {
    // Fed right before.
    for ([_]?u64{ null, 5_000, 9_000, 100_000 }) |duration| {
        var model: Model = .{};
        try model.start();
        feed(&model.rtc);
        model.level = .{ .from = model.rtc.now + 48 * 50_000 };
        const until = if (duration) |us| model.now_us() + us else null;
        const slept = try model.sleep_in(.standby, until);
        if (duration == 5_000) {
            // The time comes in the wait.
            try testing.expectEqual(steps.Slept{ .reason = .deadline, .depth = null }, slept);
            try testing.expect(model.rtc.now < model.watchdog_busy_until);
        } else if (duration == 9_000) {
            try testing.expectEqual(steps.Slept{ .reason = .deadline, .depth = .idle, .held_by = .{ .too_short = true } }, slept);
        } else {
            try testing.expectEqual(steps.Slept{ .reason = .pin, .depth = .standby, .lines = pin_line }, slept);
        }
    }
    for ([_]?u64{ null, 30_000 }) |duration| {
        var waited: usize = 0;
        for (1..80) |at| {
            var model: Model = .{ .rtc = .{ .access_cycles = 240 } };
            try model.start();
            model.rtc.action = feed;
            model.rtc.act_at = model.rtc.accesses + at;
            model.level = .{ .from = model.rtc.now + 48 * 50_000 };
            const slept = try model.sleep_in(.standby, if (duration) |us| model.now_us() + us else null);
            // The model rejects a standby with the write on its way.
            try testing.expect(!slept.held_by.any());
            if (slept.reason == .interrupt) continue;
            try testing.expectEqual(.standby, slept.depth.?);
            waited += @intFromBool(model.rtc.acted);
        }
        try testing.expect(waited > 20);
    }
}

test "the guard is asked while a standby waits for the watchdog" {
    var model: Model = .{};
    try model.start();
    feed(&model.rtc);
    model.interrupt_at = model.rtc.now + 48 * 3_000;
    const slept = try model.sleep_in(.standby, null);
    try testing.expectEqual(steps.Slept{ .reason = .ready, .depth = null }, slept);
    try testing.expect(model.rtc.now < model.watchdog_busy_until);
}

test "a write to the watchdog that never arrives keeps each sleep at idle after ten milliseconds" {
    for ([_]?u64{ null, 5_000, 60_000 }) |duration| {
        var model: Model = .{ .watchdog_busy_until = std.math.maxInt(u64) };
        try model.start();
        for (0..2) |_| {
            const began = model.now_us();
            const slept = try model.sleep_in(.standby, if (duration) |us| began + us else null);
            if (duration == 5_000) {
                try testing.expectEqual(steps.Slept{ .reason = .deadline, .depth = null }, slept);
                continue;
            }
            try testing.expectEqual(.idle, slept.depth.?);
            try testing.expect(slept.held_by.watchdog);
        }
        try testing.expectEqual(0, model.standbys);
    }
}

/// So often that there is always a write on its way.
fn feed_again(model: *rtc_tests.Model) void {
    running.watchdog_busy_until = model.now + 6 * 48;
    model.act_at = model.accesses + 9;
}

test "handlers that feed all the time do not keep a call from sleeping" {
    var model: Model = .{};
    try model.start();
    model.rtc.action = feed_again;
    model.rtc.act_at = model.rtc.accesses + 1;
    const slept = try model.sleep_in(.standby, null);
    try testing.expectEqual(.idle, slept.depth.?);
    try testing.expect(slept.held_by.watchdog);
    try testing.expect(model.now_us() < 25_000);
}

test "the refresh and an overflow do not break a standby, and an alarm ends it" {
    for ([_]u32{ 1 << 30, 2 << 30, 3 << 30, 0 }) |event| for ([_]?u64{ null, 60_000 }) |duration| for (1..60) |ticks| {
        var model: Model = .{};
        try model.start();
        const distance = if (ticks < 40) ticks else ticks * 25;
        model.move_count(event -% @as(u32, @intCast(distance)));
        try model.state.set_time(1_000_000);
        const until = if (duration) |us| model.now_us() + us else null;
        if (until == null) model.level = .{ .from = model.rtc.now + 48 * 100_000 };
        const slept = try model.sleep_in(.standby, until);
        try testing.expectEqual(.standby, slept.depth.?);
        // The overflow ends it, unless it came in one of the awake parts.
        if (event == 0 and slept.reason == .interrupt) {
            try testing.expect(model.now_us() < 60_000);
        } else try testing.expectEqual(if (until == null) Reason.pin else .deadline, slept.reason);
        if (event != 0) try testing.expect(model.state.refresh > event);
    };
}

test "a standby goes on after each refresh, and the overflow ends it" {
    var model: Model = .{};
    try model.start();
    try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .standby }, try model.sleep_in(.standby, null));
    // After the refresh at each quarter.
    try testing.expectEqual(4, model.standbys);
    try testing.expectEqual(1, model.state.high);
    // Also with a time that is further away than the products would last.
    for ([_]u64{ 1 << 50, std.math.maxInt(u64) }) |until| {
        try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .standby }, try model.sleep_in(.standby, until));
    }
    try testing.expectEqual(3, model.state.high);
}

test "an alarm and a time of a standby share the compare" {
    for (allowed_rates) |rate| for (0..80) |step| {
        var model: Model = .{ .rtc = .{ .rate = rate } };
        try model.start();
        try model.state.set_time(1_000_000);
        const until = model.now_us() + 10_000;
        // One millisecond is a tick.
        model.state.clock.rate = 1_000_000;
        const distance = 10_000 * rtc.max_rate / 1_000_000_000 + step -| 40;
        try model.state.set_alarm(try model.state.get_time() + distance, ring);
        var others: usize = 0;
        while ((try model.sleep_in(.standby, until)).reason != .deadline) others += 1;
        try testing.expect(model.now_us() >= until and others <= 1);
        model.rtc.wait_ms(5);
        try testing.expectEqual(1, alarms);
        try testing.expectEqual(model.state.refresh, model.state.armed);
    };
}

test "a WFI that ends at once in a standby moves no time, however often" {
    var model: Model = .{};
    try model.start();
    for (0..500) |_| {
        model.is_spurious = true;
        try testing.expectEqual(steps.Slept{ .reason = .interrupt, .depth = .standby }, try model.sleep_in(.standby, null));
    }
    try testing.expect(model.offset_us <= 0);
}

test "with a debugger the clocks go on in a standby, and the time stays right" {
    for (allowed_rates) |rate| for ([_]u64{ 5_000, 200_000, 400_000, 3_000_000 }) |duration| {
        var model: Model = .{ .has_debugger = true, .rtc = .{ .rate = rate } };
        try model.start();
        const until = model.now_us() + duration;
        while ((try model.sleep_in(.standby, until)).reason != .deadline) {}
        try testing.expect(model.now_us() >= until);
        try testing.expect(model.rtc.now / cpu_mhz <= duration * rtc.max_rate / rate + 3 * standby_overhead_us);
    };
}

test "a clock that stops at any access of a standby gives an error or a sleep that still ends" {
    for ([_]?u64{ null, 5_000, 100_000 }) |duration| {
        var errors: usize = 0;
        var errors_after: usize = 0;
        var at: u64 = 1;
        while (true) : (at += 1) {
            var model: Model = .{ .rtc = .{ .access_cycles = 240 } };
            try model.start();
            model.rtc.action = stop_the_clock;
            model.rtc.act_at = model.rtc.accesses + at;
            // Another source.
            model.level = .{ .from = model.rtc.now + 48 * 200_000 };
            _ = model.sleep_in(.standby, if (duration) |us| model.now_us() + us else null) catch |err| {
                try testing.expectEqual(error.RtcNotRunning, err);
                errors += 1;
                errors_after += @intFromBool(model.waits == 1);
            };
            if (!model.rtc.acted) break;
        }
        try testing.expect(errors > 10);
        try testing.expect(errors_after > 0);
    }
}

/// A CPU clock of 48 MHz is off by up to 6.25 % downwards and 2.1 % upwards (DS Table 37-52). `rate` is that of the RTC.
/// The model counts cycles, so it sees the RTC faster on a slow CPU.
fn off_by(rate: u64, cpu_hz: u64) u64 {
    return rate * 48_000_000 / cpu_hz;
}

test "a time-out, a delay and a deadline across standbys are never early in real time" {
    for (allowed_rates) |rate| for ([_]u64{ 45_000_000, 48_000_000, 49_000_000 }) |cpu_hz| {
        var model: Model = .{ .rtc = .{ .rate = off_by(rate, cpu_hz) }, .has_own_clock = true };
        try model.start();
        const limit_us = 400_000;
        var timeout: systick.Elapsed = .{ .last = model.rtc.cycles() };
        const began = model.rtc.now;
        const began_us = model.now_us();
        var has_ended = false;
        while (!has_ended) {
            _ = try model.sleep_in(.standby, model.now_us() + 7_000);
            const passed_us = (model.rtc.now - began) * 1_000_000 / cpu_hz;
            if (timeout.update(model.rtc.cycles(), wrap_cycles) >= systick.delay_cycles(limit_us, 49_000_000)) {
                try testing.expect(passed_us >= limit_us);
                has_ended = true;
            }
            // `hal.time` counts with the nominal rate, so its awake part can be early by 2.1 %.
            const awake_us = passed_us - (model.stopped * 1_000_000 / cpu_hz);
            try testing.expect(model.now_us() - began_us <= passed_us + awake_us * 21 / 1_000 + 2);
        }
    };
}
