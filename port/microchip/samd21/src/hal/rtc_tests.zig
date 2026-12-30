//! Runs the state machine of rtc.zig on a model of the RTC. "DS" is DS40001882L.
const std = @import("std");
const clocks = @import("clocks.zig");
const reset_controller = @import("reset.zig");
const rtc = @import("rtc.zig");
const testing = std.testing;

pub const State = rtc.State(*Model);

/// Of a count, in ticks. It is never from before its request, so 6 is the oldest.
const ages = [_]u8{ 0, 4, 5, 6 };

const cpu_hz = 48_000_000;
const tick_cycles = cpu_hz / 32_768 + 1;

/// The RTC, whose counter and settings no reset but a power-on changes, and the RAM. `drop_flags` does the rest.
const Kept = struct {
    has_clock: bool = false,
    control: u16 = 0,
    events: u16 = 0,
    correction: u8 = 0,
    debug: u8 = 0,
    count: u32 = 0,
    compare: u32 = 0,
    match: bool = false,
    overflow: bool = false,
    match_interrupt: bool = false,
    overflow_interrupt: bool = false,
    /// SYNCRDY, whose flag nobody clears.
    ready_interrupt: bool = false,
    /// DS 19.6.3.1. The flags come one tick after the event.
    match_next: bool = false,
    overflow_next: bool = false,
    pending: Pending = .none,
    pending_ticks: u8 = 0,
    record: [16]u32 align(8) = @splat(0xa5a5_5a5a),

    const Pending = union(enum) { none, enable: bool, reset, compare: u32, read };

    /// Leaves out what changes with every tick.
    fn without_count(kept: Kept) Kept {
        var rest = kept;
        rest.count = 0;
        rest.pending = .none;
        rest.pending_ticks = 0;
        return rest;
    }

    /// The driver assumes nothing about INTFLAG and INTENSET after a reset.
    fn drop_flags(kept: *Kept) void {
        kept.match = false;
        kept.overflow = false;
        kept.match_interrupt = false;
        kept.overflow_interrupt = false;
        kept.ready_interrupt = false;
    }
};

/// Every access takes some CPU cycles, in which the RTC ticks and handlers run.
pub const Model = struct {
    state: *State = undefined,
    kept: Kept = .{},

    /// CPU cycles.
    now: u64 = 0,
    /// How far `hal.time` is ahead of that, in CPU cycles.
    ahead: i64 = 0,
    access_cycles: u32 = 48,
    /// Thousandths of a hertz.
    rate: u64 = rtc.nominal_rate,
    /// Of a tick, in units of 1 / (cpu_hz * 1000).
    fraction: u64 = 0,
    /// When the last tick came.
    ticked_at: u64 = 0,
    /// The two as the driver has last read the time.
    seen: struct { count: u32 = 0, ticked_at: u64 = 0 } = .{},

    bus_open: bool = false,
    /// The value that a read of COUNT finds without holding the bus.
    available: ?u32 = null,
    /// How many ticks old a count is when its synchronization ends. The data sheet does not say it, nor whether a compare
    /// value matches a count that is there already.
    age: u8 = 4,
    matches_at_once: bool = false,
    never_synchronizes: bool = false,

    masked: bool = false,
    line_enabled: bool = false,
    line_pending: bool = false,
    line_level: bool = false,
    in_handler: bool = false,
    /// How often the RTC's handler has run.
    handled: usize = 0,
    /// A handler above the RTC's runs `action` in the access with this number, or in the next one with interrupts on.
    accesses: u64 = 0,
    /// The last access that read the time, and how many before it did nothing else.
    read_at: u64 = 0,
    reads_in_row: usize = 0,
    act_at: ?u64 = null,
    action: *const fn (*Model) void = undefined,
    acting: bool = false,
    acted: bool = false,
    /// What a reset at any access would leave.
    resets: ?*Resets = null,
    /// Whether INTFLAG and INTENSET outlive a reset.
    keeps_flags: bool = false,

    cause: ?reset_controller.Cause = .power_on,
    startup_kept_clock: bool = false,
    fault: ?clocks.Error = null,
    follows_frames_: bool = true,
    sends_frames: bool = true,
    /// How much faster the CPU clock is than it should be.
    cpu_ppm: i64 = 0,

    pub fn access(model: *Model) void {
        model.accesses += 1;
        model.pass(model.access_cycles);
        model.note_reset();
        model.run_handlers();
    }

    fn note_reset(model: *Model) void {
        const resets = model.resets orelse return;
        const kept = model.kept.without_count();
        if (resets.len != 0 and std.meta.eql(kept, resets.items[resets.len - 1].kept.without_count())) return;
        resets.items[resets.len] = .{ .kept = model.kept, .at = model.now };
        resets.len += 1;
    }

    /// Without those that differ from the one before only in the count.
    const Resets = struct {
        items: [300]struct { kept: Kept, at: u64 } = undefined,
        len: usize = 0,
    };

    pub fn pass(model: *Model, duration: u64) void {
        model.now += duration;
        if (!model.kept.has_clock) return;
        const whole = cpu_hz * 1_000;
        const passed = model.fraction + @as(u128, duration) * model.rate;
        model.fraction = @intCast(passed % whole);
        var ticks: u64 = @intCast(passed / whole);
        if (ticks != 0) model.ticked_at = model.now - model.fraction / model.rate;
        while (ticks != 0) {
            // Up to the next event in one step.
            const quiet = @min(ticks, model.quiet_ticks());
            model.kept.count +%= @intCast(quiet);
            ticks -= quiet;
            if (ticks == 0) return;
            model.tick();
            ticks -= 1;
        }
    }

    /// How many ticks do nothing but count.
    pub fn quiet_ticks(model: *const Model) u32 {
        const kept = model.kept;
        if (kept.control & 2 == 0 or kept.pending != .none or kept.overflow_next or kept.match_next) return 0;
        return @min(0 -% kept.count -% 1, kept.compare -% kept.count -% 1);
    }

    fn tick(model: *Model) void {
        const kept = &model.kept;
        if (kept.control & 2 != 0) {
            if (kept.overflow_next) kept.overflow = true;
            if (kept.match_next) kept.match = true;
            kept.count +%= 1;
            kept.overflow_next = kept.count == 0;
            kept.match_next = kept.count == kept.compare;
        }
        if (kept.pending == .none or model.never_synchronizes) return;
        // Five to six ticks (DS 14.3.1.8), since the first one comes at any time.
        kept.pending_ticks -= 1;
        if (kept.pending_ticks != 0) return;
        switch (kept.pending) {
            .none => unreachable,
            .enable => |on| kept.control = if (on) kept.control | 2 else kept.control & ~@as(u16, 2),
            // DS 19.6.2.2.
            .reset => kept.* = .{ .has_clock = true, .debug = kept.debug, .record = kept.record },
            .compare => |value| {
                kept.compare = value;
                kept.match_next = model.matches_at_once and kept.count == value;
            },
            .read => model.available = kept.count -% model.age,
        }
        kept.pending = .none;
    }

    pub fn run_handlers(model: *Model) void {
        if (model.act_at) |at| if (model.accesses >= at and !model.masked and !model.acting) {
            model.act_at = null;
            model.acted = true;
            model.acting = true;
            model.action(model);
            model.acting = false;
        };
        var runs: usize = 0;
        while (true) : (runs += 1) {
            const kept = model.kept;
            const level = (kept.match and kept.match_interrupt) or (kept.overflow and kept.overflow_interrupt);
            // While its handler runs, only a new edge counts.
            if (level and !(model.in_handler and model.line_level)) model.line_pending = true;
            model.line_level = level;
            if (!model.line_pending or !model.line_enabled or model.masked or model.in_handler or model.acting) return;
            // A handler that leaves its flag would run for good.
            std.debug.assert(runs < 5);
            model.line_pending = false;
            model.in_handler = true;
            model.handled += 1;
            model.state.interrupt();
            model.in_handler = false;
        }
    }

    pub fn wait_ms(model: *Model, duration: u64) void {
        const end = model.now + duration * (cpu_hz / 1_000);
        while (model.now < end) {
            // The handlers have to run right after an event.
            const quiet: u64 = if (model.act_at == null) model.quiet_ticks() else 0;
            const step = if (quiet < 2) model.access_cycles else (quiet - 1) * @as(u128, cpu_hz * 1_000) / model.rate;
            model.accesses += 1;
            model.pass(@intCast(@min(end - model.now, step)));
            model.note_reset();
            model.run_handlers();
        }
    }

    fn register(model: *Model) void {
        std.debug.assert(model.bus_open);
        model.access();
    }

    /// DS 14.3.1.2 and 19.6.8. The access would hold the bus.
    fn expect_idle(model: *Model) void {
        std.debug.assert(model.kept.pending == .none);
    }

    /// DS 14.3.1.6 and 14.3.1.7. While ENABLE or SWRST synchronizes, also this one would.
    fn write_bus_register(model: *Model) void {
        model.register();
        std.debug.assert(model.kept.pending != .enable and model.kept.pending != .reset);
    }

    fn synchronize(model: *Model, what: Kept.Pending) void {
        model.expect_idle();
        model.kept.pending = what;
        model.kept.pending_ticks = 6;
        model.available = null;
    }

    const CriticalSection = struct {
        model: *Model,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
            cs.model.run_handlers();
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        model.access();
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    pub fn is_foreground(model: *Model) bool {
        return !model.masked and !model.in_handler and !model.acting;
    }

    pub fn open_bus(model: *Model) void {
        model.access();
        model.bus_open = true;
    }

    pub fn connect_clock(model: *Model) clocks.Error!void {
        model.access();
        if (model.fault) |fault| return fault;
        model.kept.has_clock = true;
    }

    pub fn kept_its_clock(model: *Model) bool {
        return model.startup_kept_clock;
    }

    pub fn reset_cause(model: *Model) ?reset_controller.Cause {
        return model.cause;
    }

    pub fn is_busy(model: *Model) bool {
        model.register();
        return model.kept.pending != .none;
    }

    pub fn settings(model: *Model) rtc.Settings {
        model.register();
        // DS 14.3.1.2. The read of a register on its way holds the bus.
        std.debug.assert(model.kept.pending != .enable and model.kept.pending != .reset);
        const kept = model.kept;
        return .{ .control = kept.control, .events = kept.events, .correction = kept.correction, .debug = kept.debug };
    }

    pub fn set_enabled(model: *Model, enabled: bool) void {
        model.register();
        // DS 19.6.2.1. A change of the mode while enabled or being enabled is discarded.
        if (enabled) std.debug.assert(model.kept.control == 0);
        model.synchronize(.{ .enable = enabled });
    }

    pub fn reset(model: *Model) void {
        model.register();
        // DS 19.6.2.2.
        std.debug.assert(model.kept.control & 2 == 0);
        model.synchronize(.reset);
    }

    pub fn clear_debug_control(model: *Model) void {
        model.write_bus_register();
        model.kept.debug = 0;
    }

    pub fn stop_continuous_reads(model: *Model) void {
        model.write_bus_register();
    }

    pub fn request_count(model: *Model) void {
        model.register();
        model.synchronize(.read);
    }

    pub fn count(model: *Model) u32 {
        model.register();
        model.expect_idle();
        // Another one without a request would hold the bus (DS 14.3.1.3).
        defer model.available = null;
        return model.available.?;
    }

    pub fn set_compare(model: *Model, value: u32) void {
        model.register();
        model.synchronize(.{ .compare = value });
    }

    pub fn clear_match(model: *Model) void {
        model.write_bus_register();
        model.kept.match = false;
    }

    pub fn has_matched(model: *Model) bool {
        model.register();
        return model.kept.match;
    }

    pub fn has_overflowed(model: *Model) bool {
        model.register();
        return model.kept.overflow;
    }

    pub fn clear_overflow(model: *Model) void {
        model.write_bus_register();
        model.kept.overflow = false;
    }

    pub fn enable_interrupts(model: *Model) void {
        model.write_bus_register();
        model.kept.match_interrupt = true;
        model.kept.overflow_interrupt = true;
    }

    pub fn disable_interrupts(model: *Model) void {
        model.write_bus_register();
        model.kept.match_interrupt = false;
        model.kept.overflow_interrupt = false;
        model.kept.ready_interrupt = false;
    }

    pub fn enable_line(model: *Model) void {
        std.debug.assert(!model.kept.ready_interrupt);
        model.access();
        model.line_enabled = true;
    }

    pub fn set_pending(model: *Model) void {
        model.line_pending = true;
        model.access();
    }

    pub fn read_record(model: *Model, index: usize) u32 {
        model.access();
        return model.kept.record[index];
    }

    pub fn write_record(model: *Model, index: usize, word: u32) void {
        model.access();
        std.debug.assert(!model.bus_open or model.masked or !model.line_enabled);
        model.kept.record[index] = word;
    }

    pub fn cycles(model: *Model) u64 {
        // A loop that waits for a time does not need every one of its reads.
        model.reads_in_row = if (model.accesses == model.read_at) model.reads_in_row + 1 else 0;
        if (model.reads_in_row > 100) model.pass(cpu_hz / 1_000);
        model.access();
        model.read_at = model.accesses;
        model.seen = .{ .count = model.kept.count, .ticked_at = model.ticked_at };
        return model.time();
    }

    pub fn time(model: *const Model) u64 {
        return @intCast(@as(i64, @intCast(model.now)) + model.ahead);
    }

    pub fn main_hz(_: *Model) u32 {
        return cpu_hz;
    }

    pub fn follows_frames(model: *Model) bool {
        return model.follows_frames_;
    }

    pub fn frame_number(model: *Model) u11 {
        model.access();
        if (!model.sends_frames) return 1234;
        const cycles_in_second: u64 = @intCast(48_000_000 + 48 * model.cpu_ppm);
        return @truncate(2_000 + model.now * 1_000 / cycles_in_second);
    }
};

pub fn attach(state: *State, model: *Model) void {
    state.* = .{ .io = model };
    model.state = state;
}

/// The reset itself. No image has started the driver yet.
fn reset_chip(model: *Model) void {
    if (!model.keeps_flags) model.kept.drop_flags();
    // Startup finds the channel on, and connects it again after a while.
    model.* = .{
        .kept = model.kept,
        .cause = .watchdog,
        .startup_kept_clock = model.kept.has_clock,
        .rate = model.rate,
        .now = model.now + 9 * tick_cycles,
        .keeps_flags = model.keeps_flags,
        .age = model.age,
    };
}

fn start_driver(state: *State, model: *Model) !void {
    attach(state, model);
    try state.init();
}

/// Starts the next image after a reset that left `left`.
fn restart(state: *State, model: *Model, left: Kept) !void {
    model.kept = left;
    reset_chip(model);
    try start_driver(state, model);
}

fn expect_near(expected: u64, actual: u64, tolerance: u64) !void {
    if (actual + tolerance >= expected and actual <= expected + tolerance) return;
    std.debug.print("expected {d} +- {d}, found {d}\n", .{ expected, tolerance, actual });
    return error.TestExpectedNear;
}

/// 2026-12-28, in milliseconds.
const today: u64 = 1_798_416_000_000;

var alarms: usize = 0;
var alarm_ms: u64 = 0;
var ringing: *Model = undefined;

/// The date in the callback is the one of the alarm or later.
fn ring() void {
    alarms += 1;
    alarm_ms = ringing.state.get_time() catch 0;
}

fn start(state: *State, model: *Model) !void {
    attach(state, model);
    try state.init();
    ringing = model;
    alarms = 0;
    alarm_ms = 0;
}

test "after power-up the RTC counts from zero, and has no date" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    try testing.expectError(error.NotRunning, state.get_time());
    try testing.expectError(error.NotRunning, state.set_time(today));
    try testing.expectError(error.NotRunning, state.set_alarm(today, ring));
    try testing.expectError(error.NotRunning, state.calibrate(0));
    try testing.expectError(error.NotRunning, state.stamp());
    try testing.expectError(error.NotRunning, state.set_sleep_end(0));
    state.clear_alarm();
    state.clear_sleep_end();
    try testing.expect(!state.is_set());

    try state.init();
    try testing.expectEqual(rtc.Settings.running, model.settings());
    try testing.expect(!state.is_set());
    try testing.expectError(error.NotSet, state.get_time());
    try testing.expectError(error.NotSet, state.set_alarm(today, ring));
    state.clear_alarm();
    try testing.expect((try state.stamp()).count < 40);
    // Another one changes nothing.
    model.wait_ms(100);
    try state.init();
    try testing.expect((try state.stamp()).count >= 3_276);

    try state.set_time(today);
    try testing.expect(state.is_set());
}

test "init and calibrate refuse a handler and masked interrupts" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    for (0..2) |phase| {
        model.masked = true;
        if (phase == 0) try testing.expectError(error.NotForeground, state.init());
        try testing.expectError(error.NotForeground, state.calibrate(0));
        model.masked = false;
        model.in_handler = true;
        if (phase == 0) try testing.expectError(error.NotForeground, state.init());
        try testing.expectError(error.NotForeground, state.calibrate(0));
        model.in_handler = false;
        try state.init();
    }
}

test "init takes the RTC over whatever an earlier image has left" {
    for ([_]u16{ 0x0002, 0x0a02, 0x0082, 0x000a, 0x0008 }) |control| for ([_]Kept.Pending{ .none, .read }) |pending| {
        var model: Model = .{ .kept = .{
            .has_clock = true,
            .control = control,
            .events = 0x8001,
            .debug = 1,
            .count = 12345,
            .match_interrupt = true,
            .overflow = true,
            .pending = pending,
            .pending_ticks = 3,
        } };
        var state: State = undefined;
        try start(&state, &model);
        try testing.expectEqual(rtc.Settings.running, model.settings());
        try testing.expect(model.kept.match_interrupt and model.kept.overflow_interrupt);
        try testing.expect((try state.stamp()).count < 40);
    };
}

test "the date advances with the clock" {
    var model: Model = .{};
    var state: State = undefined;
    try start(&state, &model);
    for ([_]u64{ today, 0, std.math.maxInt(u64) - 1_000_000 }) |date| {
        try state.set_time(date);
        try expect_near(date, try state.get_time(), 1);
        for (1..5) |minutes| {
            model.wait_ms(60_000);
            try expect_near(date + minutes * 60_000, try state.get_time(), 2);
        }
    }
}

test "the date goes on across overflows, whether or not the handler can run" {
    var model: Model = .{};
    var state: State = undefined;
    try start(&state, &model);
    try state.set_time(today);
    const began = model.now;
    // The handler has half a wrap for its work, 18 h at this rate.
    const hours = 17;
    for (1..20) |round| {
        model.masked = round % 2 == 0;
        model.wait_ms(hours * 3_600_000);
        try expect_near(today + (model.now - began) / 48_000, try state.get_time(), 1);
        model.masked = false;
        model.run_handlers();
    }
    try testing.expectEqual(19 * hours * 3_600 / 131_072, state.high);
}

test "the count never goes back or ahead around an overflow" {
    for (ages) |age| for ([_]bool{ false, true }) |masked| {
        for (1..20) |ticks| for (0..4) |quarter| {
            var model: Model = .{ .age = age };
            var state: State = undefined;
            try start(&state, &model);
            model.kept.count = 0 -% @as(u32, @intCast(ticks));
            model.fraction = cpu_hz * 1_000 / 4 * quarter;
            model.masked = masked;
            var last: u64 = 0;
            for (0..6) |_| {
                const before = joined(&model, ticks);
                const now = (try state.stamp()).count;
                try testing.expect(now >= last and now >= before and now <= joined(&model, ticks));
                last = now;
            }
            try testing.expect(last > 1 << 32);
        };
    };
}

/// The real count of a model that began `ticks` before the first overflow.
fn joined(model: *const Model, ticks: usize) u64 {
    const low: u64 = model.kept.count;
    return if (model.kept.count >= 0 -% @as(u32, @intCast(ticks))) low else low + (1 << 32);
}

fn delay(model: *Model) void {
    model.pass(3 * tick_cycles);
}

test "a stamp has its count at the same age, whenever a handler delays it" {
    for (ages) |age| {
        var at: u64 = 1;
        while (true) : (at += 1) {
            var model: Model = .{ .action = delay, .age = age };
            var state: State = undefined;
            try start(&state, &model);
            model.act_at = model.accesses + at;
            const stamp = try state.stamp();
            try testing.expectEqual(model.seen.count - age, stamp.count);
            try testing.expect(stamp.cycles >= model.seen.ticked_at and stamp.cycles - model.seen.ticked_at <= 20 * cpu_hz / 1_000_000);
            try testing.expect(stamp.cycles - stamp.delay <= model.seen.ticked_at);
            try testing.expect(stamp.rounds <= 2);
            if (model.acted) continue;
            try testing.expectEqual(1, stamp.rounds);
            break;
        }
        try testing.expect(at > 5);
    }
}

test "a stamp on a slow CPU ends after three rounds" {
    var model: Model = .{ .access_cycles = 600 };
    var state: State = undefined;
    try start(&state, &model);
    const stamp = try state.stamp();
    try testing.expectEqual(3, stamp.rounds);
    try testing.expect(stamp.cycles - stamp.delay <= model.seen.ticked_at);
    try testing.expect(!model.masked);
}

fn read_twice(model: *Model) void {
    _ = model.state.stamp() catch unreachable;
    if (model.accesses < 1_000) model.act_at = model.accesses + 100;
}

test "a read that handlers disturb takes one more round between an overflow and its flag" {
    // An older count has its flag.
    for ([_]u8{ 0, 1, 4 }, [_]u8{ 4, 3, 3 }) |age, rounds| {
        var most: u8 = 0;
        for (1..60) |ticks| for (0..4) |quarter| {
            var model: Model = .{ .action = read_twice, .age = age };
            var state: State = undefined;
            try start(&state, &model);
            model.kept.count = 0 -% @as(u32, @intCast(ticks));
            model.fraction = cpu_hz * 1_000 / 4 * quarter;
            model.accesses = 600;
            model.act_at = 700;
            const before = joined(&model, ticks);
            const stamp = try state.stamp();
            most = @max(most, stamp.rounds);
            try testing.expect(stamp.count > before and stamp.count <= joined(&model, ticks));
        };
        try testing.expectEqual(rounds, most);
    }
}

test "an alarm comes once, when the date has reached it" {
    for ([_]u64{ rtc.min_rate, rtc.nominal_rate, rtc.max_rate }) |rate| for ([_]u64{ 0, 1, 2, 3, 100, 40_000, 200_000_000 }) |delay_ms| {
        for ([_]bool{ false, true }) |matches_at_once| for (ages) |age| {
            var model: Model = .{ .rate = rate, .matches_at_once = matches_at_once, .age = age };
            var state: State = undefined;
            try start(&state, &model);
            try state.set_time(today);
            try state.set_alarm(today + delay_ms, ring);
            const nominal = delay_ms * rtc.nominal_rate / rate;
            if (delay_ms > 5) {
                model.wait_ms(nominal - 3);
                try testing.expectEqual(0, alarms);
            }
            model.wait_ms(10);
            try testing.expectEqual(1, alarms);
            try testing.expect(alarm_ms >= today + delay_ms and alarm_ms <= today + delay_ms + 3);
            model.wait_ms(100_000_000);
            model.wait_ms(100_000_000);
            try testing.expectEqual(1, alarms);
        };
    };
}

test "an alarm comes at every distance from the count and the overflow" {
    for ([_]bool{ false, true }) |matches_at_once| for (ages) |age| for (1..40) |ticks_left| for (0..25) |target| {
        var model: Model = .{ .matches_at_once = matches_at_once, .age = age };
        var state: State = undefined;
        try start(&state, &model);
        try state.set_time(today);
        model.kept.count = 0 -% @as(u32, @intCast(ticks_left));
        // One millisecond is about 33 ticks. This one takes a tick for each.
        state.clock.rate = 1_000_000;
        state.clock.base_count = (1 << 32) - 40;
        const date = today + 40 - ticks_left + target;
        try state.set_alarm(date, ring);
        model.wait_ms(4);
        try testing.expectEqual(1, alarms);
        try testing.expect(alarm_ms >= date);
        try testing.expect(state.armed == state.refresh);
    };
}

test "an alarm in the past comes at once, and one that is moved comes at its new date" {
    var model: Model = .{};
    var state: State = undefined;
    try start(&state, &model);
    try state.set_time(today);
    try state.set_alarm(today - 5_000, ring);
    try testing.expectEqual(1, alarms);

    // `set_time` moves the date, so the time until the alarm changes.
    try state.set_alarm(today + 10_000, ring);
    try state.set_time(today + 9_000);
    model.wait_ms(990);
    try testing.expectEqual(1, alarms);
    model.wait_ms(20);
    try testing.expectEqual(2, alarms);

    try state.set_alarm(today + 20_000, ring);
    try state.set_time(today);
    model.wait_ms(19_990);
    try testing.expectEqual(2, alarms);
    model.wait_ms(20);
    try testing.expectEqual(3, alarms);

    try state.set_alarm(today + 30_000, ring);
    try state.set_time(today + 40_000);
    try testing.expectEqual(4, alarms);
}

test "an alarm that is replaced or cleared does not come" {
    var model: Model = .{};
    var state: State = undefined;
    try start(&state, &model);
    try state.set_time(today);
    try state.set_alarm(today + 1_000, ring);
    try state.set_alarm(today + 3_000, ring);
    model.wait_ms(2_900);
    try testing.expectEqual(0, alarms);
    model.wait_ms(200);
    try testing.expectEqual(1, alarms);
    // A second one before the first.
    try state.set_alarm(today + 9_000, ring);
    try state.set_alarm(today + 5_000, ring);
    model.wait_ms(2_000);
    try testing.expectEqual(2, alarms);

    try state.set_alarm(today + 9_000, ring);
    state.clear_alarm();
    model.wait_ms(200_000_000);
    try testing.expectEqual(2, alarms);
}

test "the handler runs four times in a wrap, and once more for an alarm" {
    var model: Model = .{};
    var state: State = undefined;
    try start(&state, &model);
    try state.set_time(today);
    const handled = model.handled;
    // Three wraps and three eighths.
    const later = 3 * wrap_ms + wrap_ms * 3 / 8;
    try state.set_alarm(today + later, ring);
    model.wait_ms(later - 10);
    try testing.expectEqual(3 * 4 + 1, model.handled - handled);
    model.wait_ms(20);
    try testing.expectEqual(1, alarms);
    try testing.expectEqual(3 * 4 + 2, model.handled - handled);
}

fn ring_again() void {
    ring();
    if (alarms < 5) ringing.state.set_alarm(today + 1_000 * alarms, ring_again) catch unreachable;
}

test "a callback can set the next alarm" {
    var model: Model = .{};
    var state: State = undefined;
    try start(&state, &model);
    try state.set_time(today);
    // The first two are due at once.
    try state.set_alarm(today, ring_again);
    model.wait_ms(10_000);
    try testing.expectEqual(5, alarms);
    try expect_near(today + 4_000, alarm_ms, 2);
}

const Call = enum { get_time, set_time, set_alarm, clear_alarm, stamp, set_sleep_end, clear_sleep_end };

fn act(model: *Model, call: Call, alarm: u64) !void {
    switch (call) {
        .get_time => _ = try model.state.get_time(),
        .set_time => try model.state.set_time(model.now / 48_000 + today),
        .set_alarm => try model.state.set_alarm(alarm, ring),
        .clear_alarm => model.state.clear_alarm(),
        .stamp => _ = try model.state.stamp(),
        .set_sleep_end => try model.state.set_sleep_end((try model.state.stamp()).count + (alarm - today)),
        .clear_sleep_end => model.state.clear_sleep_end(),
    }
}

fn acting(comptime call: Call) *const fn (*Model) void {
    return struct {
        fn run(model: *Model) void {
            act(model, call, today + 40) catch unreachable;
        }
    }.run;
}

test "every call can come from a handler between any two accesses of another one, or of the RTC's handler" {
    inline for (comptime std.enums.values(Call)) |inner| for (std.enums.values(Call)) |outer| for ([_]bool{ false, true }) |armed| {
        var at: u64 = 1;
        while (true) : (at += 1) {
            // Slow, so that few of the accesses only wait.
            var model: Model = .{ .action = comptime acting(inner), .access_cycles = 240 };
            var state: State = undefined;
            try start(&state, &model);
            try state.set_time(model.now / 48_000 + today);
            // It is due while the outer call runs, for some of the accesses.
            if (armed) try state.set_alarm(try state.get_time() + 1, ring);
            model.act_at = model.accesses + at;
            const began = model.now;
            try act(&model, outer, today + 60);
            const took_ms = (model.now - began) / 48_000 + 1;
            const acted = model.acted;
            model.act_at = null;
            // The date is right but for the time of the call, and the alarm of the last call comes at its time.
            try expect_near(today + model.now / 48_000, try state.get_time(), 1 + took_ms);
            model.wait_ms(200);
            const wanted = outer == .set_alarm or (acted and inner == .set_alarm);
            if (wanted and outer != .clear_alarm and inner != .clear_alarm) {
                try testing.expect(alarms >= 1);
                try testing.expect(alarm_ms >= today + 40 and alarm_ms <= today + 63);
            }
            if (!wanted and !armed) try testing.expectEqual(0, alarms);
            try testing.expect(state.alarm == null and state.sleep_end == null and state.armed == state.refresh);
            if (!acted) break;
        }
        try testing.expect(at > 1);
    };
}

test "the end of a sleep comes at its count, at every distance and across the overflow" {
    for ([_]bool{ false, true }) |matches_at_once| for (ages) |age| for (1..40) |ticks_left| for (0..50) |later| {
        var model: Model = .{ .matches_at_once = matches_at_once, .age = age };
        var state: State = undefined;
        try start(&state, &model);
        model.kept.count = 0 -% @as(u32, @intCast(ticks_left));
        const end = (1 << 32) - ticks_left + later;
        try state.set_sleep_end(end);
        while (state.sleep_end != null) {
            try testing.expect(joined(&model, ticks_left) <= end + 20);
            model.access();
        }
        try testing.expect(joined(&model, ticks_left) >= end);
        model.wait_ms(2);
        try testing.expectEqual(state.refresh, state.armed);
    };
}

test "the compare goes back and forth between the alarm and the end of a sleep" {
    for ([_]u64{ 20, 50, 80 }) |end_ms| for ([_]bool{ false, true }) |clears| {
        var model: Model = .{};
        var state: State = undefined;
        try start(&state, &model);
        try state.set_time(today);
        try state.set_alarm(today + 50, ring);
        const target = state.alarm.?.target;
        try testing.expectEqual(target, state.armed);
        const end = (try state.stamp()).count + end_ms * 33;
        try state.set_sleep_end(end);
        try testing.expectEqual(@min(end, target), state.armed);
        // The date does not concern the sleep.
        try state.set_time(try state.get_time());
        if (clears) state.clear_sleep_end();
        try testing.expectEqual(if (clears) null else end, state.sleep_end);
        model.wait_ms(30);
        try testing.expectEqual(0, alarms);
        // One that was cleared leaves the compare as it was, until it comes.
        if (end_ms == 20) try testing.expectEqual(state.alarm.?.target, state.armed);
        model.wait_ms(30);
        try testing.expectEqual(1, alarms);
        try testing.expect(alarm_ms >= today + 50 and alarm_ms <= today + 53);
        try testing.expectEqual(if (end_ms == 80 and !clears) end else state.refresh, state.armed);
        model.wait_ms(30);
        try testing.expect(state.sleep_end == null and state.armed == state.refresh and alarms == 1);
    };
}

test "only the end of a sleep and the refresh are an early compare" {
    const Event = enum { nothing, sleep_end, refresh, alarm, alarm_with_the_end, alarm_a_tick_later, cleared_alarm, overflow, overflow_with_the_end };
    for (std.enums.values(Event)) |event| for ([_]bool{ false, true }) |has_alarm| {
        var model: Model = .{};
        var state: State = undefined;
        try start(&state, &model);
        const near: u32 = switch (event) {
            .overflow, .overflow_with_the_end => 0 -% @as(u32, 90),
            .refresh => (1 << 30) - 90,
            else => 1_000,
        };
        model.kept.count = near;
        try state.set_time(today);
        // One millisecond is a tick.
        state.clock.rate = 1_000_000;
        state.clock.base_count = near;
        if (has_alarm) try state.set_alarm(today + 100_000, ring);
        switch (event) {
            .nothing, .refresh, .overflow => {},
            .sleep_end => try state.set_sleep_end(near + 90),
            .alarm => try state.set_alarm(today + 90, ring),
            .alarm_with_the_end, .alarm_a_tick_later => {
                try state.set_alarm(today + 90 + @as(u64, @intFromBool(event == .alarm_a_tick_later)), ring);
                try state.set_sleep_end(near + 90);
            },
            .cleared_alarm => {
                try state.set_alarm(today + 90, ring);
                state.clear_alarm();
                if (has_alarm) state.alarm = .{ .unix_ms = today + 100_000, .callback = ring, .target = near + 100_000 };
            },
            .overflow_with_the_end => try state.set_sleep_end(@as(u64, near) + 88),
        }
        model.masked = true;
        try testing.expect(!state.is_early_compare());
        model.wait_ms(5);
        try testing.expectEqual(event != .nothing, model.line_pending);
        try testing.expectEqual(event == .sleep_end or event == .refresh or event == .alarm_a_tick_later, state.is_early_compare());
    };
}

test "a compare is not an early one if the application runs the RTC itself" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    model.bus_open = true;
    model.kept.match = true;
    model.masked = true;
    try testing.expect(!state.is_early_compare());
}

test "calibrate finds the rate, the date does not jump, and the alarm moves" {
    for ([_]u64{ rtc.min_rate, 31_000_000, rtc.nominal_rate, 33_500_123, rtc.max_rate }) |rate| for ([_]i64{ -900, 0, 900 }) |cpu_ppm| {
        var model: Model = .{ .rate = rate, .cpu_ppm = cpu_ppm };
        var state: State = undefined;
        try start(&state, &model);
        try state.set_time(today);
        try state.set_alarm(today + 100_000, ring);
        const before = try state.get_time();
        const began = model.now;
        try state.calibrate(1_000);
        const uncalibrated = (model.now - began) / 48_000 * rate / rtc.nominal_rate;
        const after = try state.get_time();
        try expect_near(before + uncalibrated, after, 2);

        // Two ticks in a second.
        try expect_near(rate, state.clock.rate, rate / 10_000);
        try testing.expect(state.clock.fastest > rate or state.clock.fastest == rtc.max_rate);
        try testing.expect(state.clock.slowest < rate or state.clock.slowest == rtc.min_rate);
        try testing.expect(state.clock.fastest <= rate + rate / 190 and state.clock.slowest >= rate - rate / 190);

        const start_ = model.now;
        model.wait_ms(50_000);
        try expect_near(after + (model.now - start_) / 48_000, try state.get_time(), 7);
        model.wait_ms(100_000 - (after - today) - 50_000 - 20);
        try testing.expectEqual(0, alarms);
        model.wait_ms(40);
        try testing.expectEqual(1, alarms);
    };
}

test "calibrate changes nothing without a reference" {
    const Fault = enum { open_loop, no_frames, cpu_too_fast, cpu_too_slow, long_handler };
    for (std.enums.values(Fault)) |fault| {
        var model: Model = .{
            .rate = rtc.max_rate,
            .action = struct {
                fn run(other: *Model) void {
                    // Until the frame number of a host that sends none looks right.
                    other.pass(2_048 * 48_000 - other.now);
                }
            }.run,
        };
        var state: State = undefined;
        try start(&state, &model);
        try state.set_time(today);
        const clock = state.clock;
        const record = model.kept.record;
        switch (fault) {
            .open_loop => model.follows_frames_ = false,
            .no_frames => model.sends_frames = false,
            .cpu_too_fast => model.cpu_ppm = 5_000,
            .cpu_too_slow => model.cpu_ppm = -5_000,
            .long_handler => {
                model.sends_frames = false;
                model.act_at = model.accesses + 300;
                model.now = 0;
            },
        }
        try testing.expectError(error.NoReference, state.calibrate(0));
        try testing.expectEqual(clock, state.clock);
        try testing.expectEqual(record, model.kept.record);
    }
}

test "calibrate keeps a date that a handler sets meanwhile" {
    var model: Model = .{ .action = struct {
        fn run(other: *Model) void {
            other.state.set_time(today + 1_000_000) catch unreachable;
        }
    }.run };
    var state: State = undefined;
    var at: u64 = 1;
    while (true) : (at += 1) {
        model = .{ .action = model.action };
        try start(&state, &model);
        try state.set_time(today);
        model.act_at = model.accesses + at;
        try state.calibrate(0);
        const acted = model.acted;
        model.act_at = null;
        if (!acted) break;
        try testing.expect(try state.get_time() >= today + 1_000_000 and try state.get_time() < today + 1_000_000 + 1_100);
    }
    try testing.expect(at > 20);
}

test "calibrate works without a date" {
    var model: Model = .{ .rate = rtc.max_rate };
    var state: State = undefined;
    try start(&state, &model);
    const record = model.kept.record;
    try state.calibrate(std.math.maxInt(u32));
    try testing.expect(!state.is_set());
    try testing.expectEqual(record, model.kept.record);
    try testing.expectEqual(rtc.max_rate, state.clock.fastest);
    try testing.expectEqual(rtc.min_rate, state.clock.slowest);
    try state.set_time(today);
    model.wait_ms(100_000);
    try expect_near(today + 100_000, try state.get_time(), 12);
}

test "the date, the rate and the count outlive a reset" {
    var model: Model = .{ .rate = rtc.max_rate };
    var state: State = undefined;
    try start(&state, &model);
    try state.set_time(today);
    try state.calibrate(0);
    const rate = state.clock.rate;
    try state.set_alarm(today + 100_000, ring);
    // The next image does not get it, nor an interrupt that the driver does not use.
    model.keeps_flags = true;
    model.kept.ready_interrupt = true;
    try restart(&state, &model, model.kept);
    model.keeps_flags = false;
    ringing = &model;
    try state.set_alarm(today + 100_000, ring);
    // Three days, so that the count has more than 32 bits.
    for (0..72) |_| model.wait_ms(3_600_000);
    try testing.expectEqual(1, alarms);
    for (1..4) |round| {
        const before = try state.get_time();
        const count = (try state.stamp()).count;
        try restart(&state, &model, model.kept);
        try testing.expect(state.is_set());
        try testing.expectEqual(rate, state.clock.rate);
        // The counter stands still in startup.
        try expect_near(before, try state.get_time(), 1);
        try testing.expect((try state.stamp()).count >= count);
        if (round == 2) try state.set_time(before);
    }
    // The alarm belonged to the image.
    model.wait_ms(200_000_000);
    try testing.expectEqual(1, alarms);
}

test "an overflow is counted once, or takes the date, whether it comes before, in or after a reset" {
    var kept: usize = 0;
    var lost: usize = 0;
    for ([_]bool{ false, true }) |keeps_flags| for (0..30) |ticks| for (0..4) |quarter| for (ages) |age| {
        var model: Model = .{ .age = age, .keeps_flags = keeps_flags };
        var state: State = undefined;
        try start(&state, &model);
        // The handler does not get to it any more.
        model.masked = true;
        model.kept.count = 0 -% @as(u32, 25);
        model.fraction = 0;
        try state.set_time(today);
        const truth: Truth = .{ .date = today, .at = model.now };
        for (0..ticks) |_| model.pass(tick_cycles);
        model.pass(tick_cycles / 4 * quarter);
        const hidden = model.kept.overflow and !keeps_flags;
        try restart(&state, &model, model.kept);
        try testing.expectEqual(!hidden, state.is_set());
        if (hidden) {
            lost += 1;
            continue;
        }
        kept += 1;
        try truth.expect(&state, &model);
        model.wait_ms(1_000);
        try testing.expectEqual(1, state.high);
        try testing.expect(!model.kept.overflow);
        // The mark was before the overflow. Another start does not count it again.
        try restart(&state, &model, model.kept);
        try truth.expect(&state, &model);
    };
    try testing.expect(kept > 60 and lost > 10);
}

fn stop_the_clock(model: *Model) void {
    model.never_synchronizes = true;
    model.state.set_alarm(today + 1, ring) catch {};
}

test "no call touches the count after a handler has met the end of the clock" {
    for (std.enums.values(Call)) |call| {
        var at: u64 = 1;
        while (true) : (at += 1) {
            var model: Model = .{ .action = stop_the_clock };
            var state: State = undefined;
            try start(&state, &model);
            try state.set_time(today);
            model.act_at = model.accesses + at;
            act(&model, call, today + 5) catch |err| try testing.expectEqual(error.Timeout, err);
            if (!model.acted) break;
        }
    }
}

test "a date that is set around an overflow is right, and outlives a reset" {
    for (6..15) |ticks| {
        var at: u64 = 1;
        while (true) : (at += 1) {
            var model: Model = .{ .action = delay };
            var state: State = undefined;
            try start(&state, &model);
            model.kept.count = 0 -% @as(u32, @intCast(ticks));
            model.act_at = model.accesses + at;
            try state.set_time(today);
            const acted = model.acted;
            model.act_at = null;
            try expect_near(today, try state.get_time(), 1);
            try restart(&state, &model, model.kept);
            try expect_near(today, try state.get_time(), 1);
            if (!acted) break;
        }
    }
}

fn stop_the_clock_at_overflow(model: *Model) void {
    delay(model);
    model.never_synchronizes = true;
}

test "a count from before an overflow is not joined with the upper half from after it" {
    for (1..15) |ticks| {
        var at: u64 = 1;
        while (true) : (at += 1) {
            var model: Model = .{ .action = stop_the_clock_at_overflow };
            var state: State = undefined;
            try start(&state, &model);
            model.kept.count = 0 -% @as(u32, @intCast(ticks));
            model.act_at = model.accesses + at;
            const stamp = state.stamp() catch continue;
            try testing.expect(stamp.count <= joined(&model, ticks));
            if (!model.acted) break;
        }
    }
}

fn good_record(state: *State, model: *Model) !Kept {
    try start(state, model);
    model.wait_ms(1_000);
    try state.set_time(today);
    model.wait_ms(1_000);
    return model.kept;
}

test "a record that is not whole gives no date" {
    for (0..rtc.Record.words) |word| for (0..33) |bit| {
        var model: Model = .{};
        var state: State = undefined;
        var left = try good_record(&state, &model);
        left.record[word] = if (bit == 32) 0 else left.record[word] ^ @as(u32, 1) << @intCast(bit);
        if (std.meta.eql(left.record, model.kept.record)) continue;
        try restart(&state, &model, left);
        try expect_unset(&state, &model);
    };
}

fn expect_unset(state: *State, model: *Model) !void {
    try testing.expect(!state.is_set());
    try testing.expectEqual(0, model.kept.record[0]);
    try testing.expectEqual(rtc.nominal_rate, state.clock.rate);
    try testing.expect(state.high == 0 and model.kept.count < 1_000);
    // What was wrong is right now, and the record still does not count.
    try restart(state, model, model.kept);
    try testing.expect(!state.is_set());
}

test "a counter that may have stopped or started again gives no date" {
    const Break = enum { power_on, brown_out, core_brown_out, unknown_cause, no_clock, disabled, prescaler, mode, clears_on_match, events, correction, debug, started_again, none };
    for (std.enums.values(Break)) |what| {
        var model: Model = .{};
        var state: State = undefined;
        const left = try good_record(&state, &model);
        var next: Model = .{ .kept = left, .cause = .external, .startup_kept_clock = true };
        switch (what) {
            .power_on => next.cause = .power_on,
            .brown_out => next.cause = .brown_out_supply,
            .core_brown_out => next.cause = .brown_out_core,
            .unknown_cause => next.cause = null,
            .no_clock => next.startup_kept_clock = false,
            .disabled => next.kept.control = 0,
            .prescaler => next.kept.control |= 5 << 8,
            .mode => next.kept.control |= 1 << 2,
            .clears_on_match => next.kept.control |= 1 << 7,
            .events => next.kept.events = 1,
            .correction => next.kept.correction = 1,
            .debug => next.kept.debug = 1,
            .started_again => next.kept.count = 1,
            .none => {},
        }
        model = next;
        attach(&state, &model);
        try state.init();
        if (what == .none) {
            try expect_near(today + 1_000, try state.get_time(), 1);
        } else {
            try expect_unset(&state, &model);
        }
    }
}

test "without a clock each call gives up, there is no alarm, and the date stays" {
    const calls = [_]Call{ .get_time, .set_time, .set_alarm, .stamp, .set_sleep_end };
    for (calls) |call| {
        var model: Model = .{};
        var state: State = undefined;
        try start(&state, &model);
        try state.set_time(today);
        try state.set_alarm(today + 10, ring);
        const clock = state.clock;
        model.never_synchronizes = true;
        try testing.expectError(error.Timeout, act(&model, call, today + 5));
        try testing.expect(!model.masked);
        try testing.expectEqual(clock, state.clock);
        if (call == .set_time or call == .set_alarm) try testing.expect(state.alarm == null);
        try testing.expect(state.sleep_end == null);
        try testing.expectError(error.Timeout, state.calibrate(0));
        state.clear_alarm();
        try testing.expect(state.alarm == null);
    }
}

test "an init that fails leaves the driver off and no record" {
    for ([_]?clocks.Error{ error.ChannelInUse, error.ChannelLocked, error.Timeout, null }) |fault| {
        var model: Model = .{};
        var state: State = undefined;
        const left = try good_record(&state, &model);
        model = .{ .kept = left, .cause = .watchdog, .startup_kept_clock = true, .fault = fault, .never_synchronizes = fault == null };
        attach(&state, &model);
        try testing.expectError(fault orelse error.Timeout, state.init());
        try testing.expectError(error.NotRunning, state.get_time());
        model.fault = null;
        model.never_synchronizes = false;
        try state.init();
        try testing.expect(!state.is_set());
    }
}

test "a count and its date belong together" {
    const day = 24 * 3_600_000;
    for ([_]u32{ rtc.min_rate, rtc.nominal_rate, 33_333_333, rtc.max_rate }) |rate| {
        const clock: rtc.Clock = .{ .base_ms = today, .base_count = 7_000_000_000, .rate = rate };
        for ([_]u64{ 1, 2, 3, 999, 1_000, 86_399_999, 400 * day, 15 * 365 * day }) |later| {
            const count = clock.count_at(today + later);
            try testing.expectEqual(today + later, clock.date_at(count));
            try testing.expectEqual(today + later - 1, clock.date_at(count - 1));
        }
        try testing.expectEqual(clock.base_count, clock.count_at(today));
        try testing.expectEqual(clock.base_count, clock.count_at(0));
        // It never comes, instead of too early.
        try testing.expectEqual(std.math.maxInt(u64), clock.count_at(std.math.maxInt(u64)));
    }
}

const wrap_ms = (1 << 32) * 1_000 / 32_768;

/// What a run knows of the date, whatever the driver does.
const Truth = struct {
    date: u64,
    at: u64,

    fn now(truth: Truth, model: *const Model) u64 {
        return truth.date + (model.now - truth.at) / 48_000;
    }

    // Each reset stops the counter for 9 ticks.
    const tolerance = 3;

    fn expect(truth: Truth, state: *State, model: *Model) !void {
        try expect_near(truth.now(model), try state.get_time(), tolerance);
    }
};

test "a reset that hides a wrap after a counted one takes the date" {
    for ([_]bool{ false, true }) |keeps_flags| {
        var model: Model = .{ .keeps_flags = keeps_flags };
        var state: State = undefined;
        try start(&state, &model);
        model.kept.count = 0 -% @as(u32, 20);
        try state.set_time(today);
        const truth: Truth = .{ .date = today, .at = model.now };
        // Until shortly before the next one.
        model.wait_ms(wrap_ms - 1_000);
        try testing.expectEqual(1, state.high);
        model.masked = true;
        model.wait_ms(2_000);
        try restart(&state, &model, model.kept);
        try testing.expectEqual(keeps_flags, state.is_set());
        if (keeps_flags) try truth.expect(&state, &model);
    }
}

test "a flag with a count behind the mark is more than one wrap for the record" {
    var model: Model = .{ .keeps_flags = true };
    var state: State = undefined;
    try start(&state, &model);
    try state.set_time(today);
    model.masked = true;
    model.wait_ms(wrap_ms + 1_000);
    try testing.expect(model.kept.overflow);
    try restart(&state, &model, model.kept);
    try testing.expect(!state.is_set());
}

test "a date that is set while an overflow waits outlives a reset" {
    for ([_]bool{ false, true }) |keeps_flags| for ([_]bool{ false, true }) |calibrates| {
        var model: Model = .{ .keeps_flags = keeps_flags };
        var state: State = undefined;
        try start(&state, &model);
        if (calibrates) {
            try state.set_time(today);
            // Shortly before the change.
            model.kept.count = 0 -% @as(u32, 32_770);
            try state.calibrate(0);
        } else {
            model.kept.count = 0 -% @as(u32, 20);
            model.masked = true;
            model.wait_ms(2);
            try testing.expect(model.kept.overflow);
            try state.set_time(today);
        }
        const truth: Truth = .{ .date = try state.get_time(), .at = model.now };
        try restart(&state, &model, model.kept);
        try testing.expect(state.is_set());
        try truth.expect(&state, &model);
        model.wait_ms(wrap_ms);
        // The measured rate is off by a fraction of a tick in a second.
        try expect_near(truth.now(&model), try state.get_time(), wrap_ms / 100_000);
    };
}

test "a date is right or gone after an absence of less than three quarters of a wrap" {
    const step = wrap_ms / 16;
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |keeps_flags| for (0..21) |phase| for (0..33) |away| for ([_]i64{ -200, 0, 200 }) |jitter| {
        // Of the first reset. The last value stands for none.
        for ([_]usize{ 0, 1, away / 2, away, 99 }) |reset_after| {
            if (away == 0 and jitter < 0) continue;
            var model: Model = .{ .keeps_flags = keeps_flags };
            var state: State = undefined;
            try start(&state, &model);
            try state.set_time(today);
            const truth: Truth = .{ .date = today, .at = model.now };
            model.wait_ms(phase * step + 100);

            // No handler of the driver runs until it starts again.
            const absence: u64 = @intCast(@as(i64, @intCast(away * step)) + jitter);
            model.masked = true;
            if (reset_after <= away) {
                const before = @min(reset_after * step, absence);
                model.wait_ms(before);
                reset_chip(&model);
                model.wait_ms(absence - before);
                try start_driver(&state, &model);
            } else {
                model.wait_ms(absence);
                model.masked = false;
                model.run_handlers();
            }
            if (jitter == 0) try expect_refreshes(&state, &model);
            const may_be_wrong = absence + 1_000 >= 12 * step;
            for (0..4) |_| {
                if (state.is_set()) {
                    if (!may_be_wrong) {
                        try truth.expect(&state, &model);
                    } else if (try state.get_time() + Truth.tolerance < truth.now(&model)) {
                        wrong += 1;
                        break;
                    }
                } else try testing.expect(reset_after <= away and absence > 0);
                model.wait_ms(6 * step);
            }
            // Only a wrap that nobody has seen takes the date.
            if (reset_after <= away and !may_be_wrong and !state.is_set())
                try testing.expect((phase * step + 100) / wrap_ms != (phase * step + 100 + absence + 1) / wrap_ms);
        }
    };
    // The limit is one.
    try testing.expect(wrong > 0);
}

const Work = enum { set_time, set_alarm, clear_alarm, set_sleep_end, run, calibrate, init };

fn do(model: *Model, work: Work) !void {
    switch (work) {
        .set_time => try model.state.set_time(today + date_jump),
        .set_alarm => try model.state.set_alarm(today + 100, ring),
        .clear_alarm => model.state.clear_alarm(),
        .set_sleep_end => try act(model, .set_sleep_end, today + 60),
        .run => model.wait_ms(2),
        .calibrate => try model.state.calibrate(0),
        .init => try model.state.init(),
    }
}

const date_jump = 1_000_000;

test "a reset at any access and with a wrap at any point leaves the right date or none" {
    for ([_]bool{ false, true }) |keeps_flags| for (std.enums.values(Work)) |work| {
        var kept: usize = 0;
        var lost: usize = 0;
        // The event is a wrap or a quarter.
        for ([_]u32{ 0, 1 << 30, 3 << 30 }) |event| for (0..40) |ticks| {
            const after_measurement: u32 = if (work == .calibrate and ticks >= 20) 32_768 else 0;
            var resets: Model.Resets = .{};
            var model: Model = .{ .keeps_flags = keeps_flags };
            var state: State = undefined;
            try start(&state, &model);
            model.kept.count = event -% @as(u32, @intCast(ticks)) -% 1 -% after_measurement;
            try state.set_time(today);
            const truth: Truth = .{ .date = today, .at = model.now };
            if (work == .init) {
                reset_chip(&model);
                attach(&state, &model);
            }
            model.resets = &resets;
            try do(&model, work);
            for (resets.items[0..resets.len]) |reset| {
                model.now = reset.at;
                try restart(&state, &model, reset.kept);
                if (!state.is_set()) {
                    lost += 1;
                    try testing.expectError(error.NotSet, state.get_time());
                    // The erased record stays erased.
                    try restart(&state, &model, model.kept);
                    try testing.expect(!state.is_set());
                    continue;
                }
                kept += 1;
                var tolerance: u64 = 4;
                for (0..4) |_| {
                    const date = try state.get_time();
                    const expected = truth.now(&model);
                    try expect_near(if (work == .set_time and date > expected + date_jump / 2) expected + date_jump else expected, date, tolerance);
                    model.wait_ms(wrap_ms / 2);
                    // The measured rate can be a tick in a second off.
                    if (work == .calibrate) tolerance += wrap_ms / 2 / 32_768;
                }
            }
        };
        try testing.expect(kept > 100);
        if (work != .clear_alarm) try testing.expect(lost > 20);
    };
}

test "a handler that is late by a quarter of a wrap, and that a wrap overtakes, leaves the right date" {
    for ([_]bool{ false, true }) |keeps_flags| for (0..40) |ticks| {
        var resets: Model.Resets = .{};
        var model: Model = .{ .keeps_flags = keeps_flags };
        var state: State = undefined;
        try start(&state, &model);
        model.kept.count = (3 << 30) - 20;
        try state.set_time(today);
        model.masked = true;
        model.wait_ms(1);
        try testing.expect(model.kept.match);
        model.kept.count = 0 -% @as(u32, @intCast(ticks)) -% 1;
        const truth: Truth = .{ .date = try state.get_time(), .at = model.now };
        model.masked = false;
        model.resets = &resets;
        model.run_handlers();
        model.wait_ms(2);
        try testing.expectEqual(1, state.high);
        for (resets.items[0..resets.len]) |reset| {
            model.now = reset.at;
            try restart(&state, &model, reset.kept);
            if (state.is_set()) try truth.expect(&state, &model);
        }
    };
}

/// Whatever has happened, the mark follows the count.
fn expect_refreshes(state: *State, model: *Model) !void {
    // Something can still be on its way.
    model.wait_ms(2);
    try testing.expect(model.kept.match_interrupt and model.kept.overflow_interrupt);
    if (!state.is_set()) return;
    var copy: Model = model.*;
    var copy_state: State = state.*;
    copy_state.io = &copy;
    copy.state = &copy_state;
    const ringing_ = ringing;
    ringing = &copy;
    defer ringing = ringing_;
    for (0..6) |_| {
        const record: *const rtc.Record = @ptrCast(@alignCast(&copy.kept.record));
        try testing.expect(record.checksum != 0);
        try testing.expectEqual(copy_state.high, record.high);
        try testing.expect(copy.kept.count >= record.mark and copy.kept.count - record.mark <= (1 << 30) + 100);
        copy.wait_ms(wrap_ms / 7);
    }
}

test "the mark follows the count after every call, whatever interrupts it" {
    for ([_]bool{ false, true }) |keeps_flags| for ([_]bool{ false, true }) |armed| {
        for ([_]Work{ .set_time, .set_alarm, .clear_alarm, .set_sleep_end, .init, .run }) |outer| {
            inline for (comptime std.enums.values(Call)) |inner| {
                for ([_]u32{ 1 << 20, (1 << 30) - 10, 0 -% @as(u32, 10) }) |count| {
                    var last: ?struct { Kept, u64, u64, u32, bool } = null;
                    var at: u64 = 1;
                    while (true) : (at += 1) {
                        const action = struct {
                            fn run(other: *Model) void {
                                // A new image has no date at first.
                                act(other, inner, today + 40) catch {};
                            }
                        }.run;
                        // Slow, so that few of the accesses only wait.
                        var model: Model = .{ .keeps_flags = keeps_flags, .access_cycles = 240 };
                        var state: State = undefined;
                        try start(&state, &model);
                        model.kept.count = count;
                        try state.set_time(today);
                        if (armed) try state.set_alarm(today + 1, ring);
                        if (outer == .init) {
                            reset_chip(&model);
                            attach(&state, &model);
                        }
                        model.action = action;
                        model.act_at = model.accesses + at;
                        try do(&model, outer);
                        const acted = model.acted;
                        model.act_at = null;
                        const now = .{ model.kept.without_count(), state.armed, state.refresh, state.high, state.alarm == null };
                        if (last == null or !std.meta.eql(last.?, now)) try expect_refreshes(&state, &model);
                        last = now;
                        if (!acted) break;
                    }
                }
            }
        }
    };
}

test "a clock that ends in init leaves the driver off and no record" {
    const actions = struct {
        fn end(model: *Model) void {
            model.never_synchronizes = true;
        }
    };
    // In the second one the first count of `init` is from before an overflow whose flag is there.
    var last: u64 = 0;
    for ([_]u32{ 0, 3 }) |ticks| {
        var at: u64 = 1;
        while (true) : (at += 1) {
            var model: Model = .{};
            var state: State = undefined;
            const left = try good_record(&state, &model);
            model.kept = left;
            if (ticks != 0) model.kept.count = 0 -% ticks;
            reset_chip(&model);
            attach(&state, &model);
            model.action = actions.end;
            model.act_at = at;
            if (state.init()) |_| {
                // The last read of `init` was over, or it has not needed any.
                if (!model.acted) break;
                continue;
            } else |err| try testing.expectEqual(error.Timeout, err);
            try testing.expectError(error.NotRunning, state.get_time());
            try testing.expectEqual(0, model.kept.record[0]);
            try testing.expect(!model.line_enabled and !model.masked);
        }
        try testing.expect(at > last + 50);
        last = at;
    }
}

test "a clock that ends in calibrate leaves no alarm" {
    var at: u64 = 1;
    var changed: usize = 0;
    while (true) : (at += 1) {
        var model: Model = .{ .rate = rtc.max_rate, .action = struct {
            fn run(other: *Model) void {
                other.never_synchronizes = true;
            }
        }.run };
        var state: State = undefined;
        try start(&state, &model);
        try state.set_time(today);
        try state.set_alarm(today + 100_000, ring);
        const clock = state.clock;
        model.act_at = model.accesses + at;
        const result = state.calibrate(0);
        if (!model.acted) break;
        result catch |err| {
            try testing.expectEqual(error.Timeout, err);
            try testing.expect(state.alarm == null);
            changed += @intFromBool(!std.meta.eql(clock, state.clock));
        };
    }
    // The rate can be new after an error.
    try testing.expect(changed > 0);
}
