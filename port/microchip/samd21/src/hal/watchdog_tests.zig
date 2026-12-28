//! Runs the state machine of watchdog.zig on a model of the WDT. "DS" is DS40001882L.
const std = @import("std");
const clocks = @import("clocks.zig");
const watchdog = @import("watchdog.zig");
const testing = std.testing;

pub const State = watchdog.State(*Model);
const Config = watchdog.Config;

/// Every access takes one unit of time, and a cycle of the watchdog's clock takes some of them.
pub const Model = struct {
    const accesses_in_cycle = 10;
    /// Only DS 18.8.2 says that a write of CONFIG synchronizes, and DS 18.6.5 does not.
    const readings = [_]bool{ true, false };
    /// How long SYNCBUSY stays set at most (DS 14.3.1.8).
    const latency = 6 * accesses_in_cycle;
    const Channel = struct { clock: watchdog.Clock, locked: bool = false };
    const Fault = enum { none, no_clock, never_synchronizes, ignores_reset };

    state: *State = undefined,
    fault: Fault = .none,
    config_synchronizes: bool = true,
    /// From a write until it acts. SYNCBUSY can stay set for longer.
    delay: u64 = latency,
    now: u64 = 0,
    masked: bool = false,
    /// A handler feeds before the access with this number.
    feed_at: ?u64 = null,
    interrupt_feeds: usize = 0,
    /// Whether the NVIC runs the handler. It does so once after the flag was set, even if the interrupt is off by then.
    has_nvic: bool = false,
    line_enabled: bool = false,
    handler_pending: bool = false,

    bus_open: bool = false,
    channel: ?Channel = null,
    ctrl: watchdog.Control = .{},
    settings_: watchdog.Settings = .{ .period = 0xb, .closed_window = 0xb, .warning = 0xb },
    interrupt_on: bool = false,
    flag: bool = false,
    /// What is under way to the clock domain, and the units of time that it still takes.
    pending: enum { none, ctrl, config, clear } = .none,
    pending_left: u64 = 0,
    /// Since the last restart, in units of time.
    count: ?u64 = null,
    restarts: usize = 0,
    configured: usize = 0,
    reset_by_key: bool = false,
    timed_out: bool = false,

    fn access(model: *Model) void {
        model.now += 1;
        model.run_handler();
        model.tick();
    }

    fn run_handler(model: *Model) void {
        if (model.feed_at) |at| if (model.now >= at and !model.masked) {
            model.feed_at = null;
            model.interrupt_feeds += 1;
            model.state.feed();
        };
        if (model.has_nvic and model.handler_pending and model.line_enabled and !model.masked) {
            model.handler_pending = false;
            model.state.interrupt();
        }
    }

    fn tick(model: *Model) void {
        // A block without a clock neither counts nor synchronizes.
        if (model.channel == null or model.fault == .never_synchronizes) return;
        if (model.count) |*count| {
            count.* += 1;
            const cycles = count.* / accesses_in_cycle;
            const closed: u64 = if (model.ctrl.window) model.closed_cycles() else 0;
            const warning = if (model.ctrl.window) closed else length(model.settings_.warning);
            const total = closed + length(model.settings_.period);
            // DS 18.6.4.
            if (cycles == warning and warning < total and count.* % accesses_in_cycle == 0) {
                model.flag = true;
                if (model.interrupt_on) model.handler_pending = true;
            }
            if (cycles >= total) model.timed_out = true;
        }
        if (model.pending == .none) return;
        model.pending_left -= 1;
        if (latency - model.pending_left == model.delay) model.act();
        if (model.pending_left == 0) model.pending = .none;
    }

    fn act(model: *Model) void {
        if (model.pending == .config) return;
        if (model.pending == .clear and model.ctrl.window and model.count.? / accesses_in_cycle < model.closed_cycles())
            model.reset_by_key = true;
        model.count = if (model.ctrl.enabled or model.ctrl.always_on) 0 else null;
        model.restarts += 1;
    }

    /// DS 18.8.2 and 18.8.3. What a reserved value does is unknown.
    fn length(field: u4) u64 {
        return @as(u64, 8) << field;
    }

    fn closed_cycles(model: *const Model) u64 {
        return length(model.settings_.closed_window);
    }

    pub fn wait_cycles(model: *Model, cycles: usize) void {
        for (0..cycles * accesses_in_cycle) |_| model.access();
    }

    fn register(model: *Model) void {
        std.debug.assert(model.bus_open);
        model.access();
    }

    /// DS 14.3.1.2 and 14.3.1.6. The access would hold the bus.
    fn expect_idle(model: *Model) void {
        std.debug.assert(model.pending == .none);
    }

    fn synchronize(model: *Model, what: @TypeOf(model.pending)) void {
        model.pending = what;
        model.pending_left = latency;
    }

    const CriticalSection = struct {
        model: *Model,
        was_masked: bool,

        pub fn leave(cs: CriticalSection) void {
            cs.model.masked = cs.was_masked;
            cs.model.run_handler();
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        model.access();
        defer model.masked = true;
        return .{ .model = model, .was_masked = model.masked };
    }

    pub fn open_bus(model: *Model) void {
        model.access();
        model.bus_open = true;
    }

    pub fn connect_clock(model: *Model, comptime clock: watchdog.Clock) clocks.Error!void {
        model.access();
        if (model.fault == .no_clock) return error.Timeout;
        if (model.channel) |channel| {
            const same = channel.clock.generator == clock.generator;
            if (channel.locked) return if (same and channel.clock.divider == clock.divider) {} else error.ChannelLocked;
            if (!same) return error.ChannelInUse;
        }
        model.channel = .{ .clock = clock, .locked = clock.lock };
    }

    pub fn disconnect_clock(model: *Model) clocks.Error!void {
        model.access();
        if (model.channel.?.locked) return error.ChannelLocked;
        // DS 15.6.3.3. The channel gets the CPU clock for a moment.
        std.debug.assert(model.count == null);
        model.channel = null;
    }

    pub fn is_busy(model: *Model) bool {
        model.register();
        return model.pending != .none;
    }

    pub fn control(model: *Model) watchdog.Control {
        model.register();
        // DS 14.3.1.2. The read of a register on its way holds the bus.
        std.debug.assert(model.pending != .ctrl);
        return model.ctrl;
    }

    pub fn set_control(model: *Model, value: watchdog.Control) void {
        model.register();
        model.expect_idle();
        // DS 18.6.3.1.
        std.debug.assert(!model.ctrl.always_on);
        std.debug.assert(!value.always_on or model.channel != null);
        // DS 18.6.2.1. A mode change is discarded while enabled or being enabled.
        if (model.ctrl.enabled or value.enabled or value.always_on)
            std.debug.assert(value.window == model.ctrl.window or (!value.enabled and !value.always_on));
        model.ctrl = value;
        model.synchronize(.ctrl);
    }

    pub fn settings(model: *Model) watchdog.Settings {
        model.register();
        std.debug.assert(model.pending != .config);
        return model.settings_;
    }

    pub fn set_warning(model: *Model, warning: watchdog.Period) void {
        model.register();
        model.expect_off();
        // An APB register, whose write waits only for one of ENABLE (DS 14.3.1.6).
        std.debug.assert(model.pending != .ctrl);
        model.settings_.warning = @backingInt(warning);
    }

    pub fn set_periods(model: *Model, period: watchdog.Period, closed_window: watchdog.Period) void {
        model.register();
        model.expect_off();
        model.expect_idle();
        model.settings_.period = @backingInt(period);
        model.settings_.closed_window = @backingInt(closed_window);
        model.configured += 1;
        if (model.config_synchronizes) model.synchronize(.config);
    }

    /// DS 18.6.2.1. The write would be discarded.
    fn expect_off(model: *Model) void {
        std.debug.assert(!model.ctrl.enabled and !model.ctrl.always_on);
    }

    pub fn clear(model: *Model, value: u8) void {
        model.register();
        model.expect_idle();
        std.debug.assert(model.ctrl.enabled or model.ctrl.always_on);
        if (value != watchdog.key) {
            // DS 18.6.2.4.
            if (model.fault != .ignores_reset) model.reset_by_key = true;
            return;
        }
        model.synchronize(.clear);
    }

    pub fn has_flag(model: *Model) bool {
        model.register();
        return model.flag;
    }

    pub fn clear_flag(model: *Model) void {
        model.register();
        std.debug.assert(model.pending != .ctrl);
        model.flag = false;
    }

    pub fn enable_interrupt(model: *Model) void {
        model.register();
        std.debug.assert(model.pending != .ctrl);
        model.interrupt_on = true;
        model.latch();
    }

    pub fn enable_line(model: *Model) void {
        model.access();
        model.line_enabled = true;
    }

    fn latch(model: *Model) void {
        if (model.flag and model.interrupt_on) model.handler_pending = true;
    }

    /// What `hal.init` does to the lines of the NVIC. The request stays while the flag is set (ARM B3.4).
    pub fn disable_lines(model: *Model) void {
        model.line_enabled = false;
        model.clear_pending();
    }

    pub fn clear_pending(model: *Model) void {
        model.handler_pending = false;
        model.latch();
    }

    /// The software reset of GCLK in `hal.init`.
    pub fn reset_clocks(model: *Model) void {
        if (!model.channel.?.locked) model.channel = null;
    }

    pub fn disable_interrupt(model: *Model) void {
        model.register();
        std.debug.assert(model.pending != .ctrl);
        model.interrupt_on = false;
    }

    /// An earlier image has started it with settings of its own, and nothing but the hardware remembers.
    fn inherit(model: *Model, control_: watchdog.Control, clock: watchdog.Clock) void {
        model.channel = .{ .clock = clock, .locked = clock.lock };
        model.ctrl = control_;
        model.settings_ = .{ .period = 0xa, .closed_window = 0x3, .warning = 0x2 };
        model.count = 0;
    }

    fn expect_runs(model: *Model, comptime config: Config) !void {
        try testing.expect(model.count != null and model.pending == .none);
        try testing.expectEqual(watchdog.Control{
            .enabled = !config.always_on,
            .always_on = config.always_on,
            .window = config.closed_window != null,
        }, model.ctrl);
        try testing.expectEqual(@backingInt(config.period), model.settings_.period);
        if (config.closed_window) |window| try testing.expectEqual(@backingInt(window), model.settings_.closed_window);
        if (config.early_warning) |warning| if (warning.after) |after| try testing.expectEqual(@backingInt(after), model.settings_.warning);
        try testing.expectEqual(config.clock.generator, model.channel.?.clock.generator);
        try testing.expectEqual(config.clock.divider, model.channel.?.clock.divider);
        try testing.expectEqual(config.clock.lock, model.channel.?.locked);
        try testing.expect(!model.timed_out and !model.reset_by_key);
    }
};

const slow: watchdog.Clock = .{ .generator = .GCLK5, .divider = 32 };
const locked: watchdog.Clock = .{ .generator = .GCLK5, .divider = 32, .lock = true };
const normal: Config = .{ .clock = slow, .period = .@"1024" };
const windowed: Config = .{ .clock = slow, .period = .@"512", .closed_window = .@"128" };
const always: Config = .{ .clock = locked, .period = .@"2048", .always_on = true };

var warnings: usize = 0;

fn count_warning() void {
    warnings += 1;
}

const warned: Config = .{ .clock = slow, .period = .@"1024", .early_warning = .{ .after = .@"256", .callback = count_warning } };

pub fn attach(state: *State, model: *Model) void {
    state.* = .{ .io = model };
    model.state = state;
}

test "a start takes effect whatever ran before" {
    const Before = enum { nothing, unclocked, normal, window, other_generator };
    for (std.enums.values(Before)) |before| for (Model.readings) |config_synchronizes| {
        inline for (.{ normal, windowed, warned, always, Config{ .period = .@"16384" } }) |config| {
            var model: Model = .{ .config_synchronizes = config_synchronizes };
            var state: State = undefined;
            attach(&state, &model);
            switch (before) {
                .nothing => {},
                .unclocked => {
                    model.inherit(.{ .enabled = true }, slow);
                    model.channel = null;
                },
                .normal => model.inherit(.{ .enabled = true }, slow),
                .window => model.inherit(.{ .enabled = true, .window = true }, slow),
                .other_generator => model.inherit(.{ .enabled = true }, .{ .generator = .GCLK7 }),
            }
            try state.start(config);
            try model.expect_runs(config);
            try testing.expectEqual(config.early_warning != null, model.interrupt_on);
        }
    };
}

test "a start during a feed of the earlier image waits for it" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    model.inherit(.{ .enabled = true }, slow);
    model.synchronize(.clear);
    try state.start(windowed);
    try model.expect_runs(windowed);
}

test "an always-on watchdog accepts only the settings that it has" {
    const inherited: Config = .{ .clock = locked, .period = .@"8192", .always_on = true };
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    model.inherit(.{ .always_on = true }, locked);

    try state.start(inherited);
    // It feeds, so that the caller has a whole period.
    try testing.expect(model.pending == .clear);
    try state.start(.{ .clock = locked, .period = .@"8192", .early_warning = .{ .after = .@"32", .callback = count_warning } });
    try testing.expect(model.interrupt_on);

    try testing.expectError(error.AlwaysOn, state.start(.{ .clock = locked, .period = .@"4096" }));
    try testing.expectError(error.AlwaysOn, state.start(.{ .clock = locked, .period = .@"8192", .closed_window = .@"64" }));
    try testing.expectError(error.AlwaysOn, state.start(.{ .clock = locked, .period = .@"8192", .early_warning = .{ .after = .@"64" } }));
    try testing.expectError(error.ChannelLocked, state.start(.{ .period = .@"8192" }));
    try testing.expectError(error.AlwaysOn, state.stop());
    try testing.expect(model.ctrl.always_on);
    try testing.expectEqual(0, model.configured);
}

test "an always-on watchdog with a reserved length is not the requested one" {
    const Field = enum { period, closed_window, warning };
    for (std.enums.values(Field)) |field| {
        var model: Model = .{};
        var state: State = undefined;
        attach(&state, &model);
        const window = field == .closed_window;
        model.inherit(.{ .always_on = true, .window = window }, locked);
        switch (field) {
            inline else => |tag| @field(model.settings_, @tagName(tag)) = 0xc,
        }
        try testing.expectError(error.AlwaysOn, if (window)
            state.start(.{ .clock = locked, .period = .@"8192", .closed_window = .@"64" })
        else
            state.start(.{ .clock = locked, .period = .@"8192", .early_warning = .{ .after = .@"32" } }));
    }
}

test "an always-on watchdog with a window is not fed by the start" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    model.inherit(.{ .always_on = true, .window = true }, locked);
    try state.start(.{ .clock = locked, .period = .@"8192", .closed_window = .@"64" });
    try testing.expectError(error.AlwaysOn, state.start(.{ .clock = locked, .period = .@"8192", .closed_window = .@"128" }));
    model.wait_cycles(20);
    try testing.expectEqual(0, model.restarts);
    try testing.expect(!model.reset_by_key);
}

test "a locked channel with another clock is an error and leaves the watchdog off" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    model.inherit(.{ .enabled = true }, locked);
    try testing.expectError(error.ChannelLocked, state.start(.{ .period = .@"1024" }));
    try testing.expectError(error.ChannelLocked, state.start(.{ .clock = .{ .generator = .GCLK5, .divider = 16 }, .period = .@"1024" }));
    try testing.expectEqual(watchdog.Control{}, model.ctrl);
    try state.start(.{ .clock = locked, .period = .@"1024" });
}

test "the watchdog resets after the period unless it is fed" {
    inline for (.{ normal, windowed }) |config| {
        var model: Model = .{};
        var state: State = undefined;
        attach(&state, &model);
        try state.start(config);
        const closed = if (config.closed_window) |closed| closed.cycles() else 0;
        const total = closed + config.period.cycles();
        for (0..3) |_| {
            model.wait_cycles(total - 8);
            state.feed();
        }
        try testing.expect(!model.timed_out and !model.reset_by_key);
        model.wait_cycles(total + 8);
        try testing.expect(model.timed_out);
    }
}

test "a feed in the closed window resets, and one after the warning does not" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    try state.start(windowed);
    try testing.expect(!state.has_warned());
    model.wait_cycles(129);
    try testing.expect(state.has_warned());
    state.feed();
    model.wait_cycles(20);
    try testing.expect(!state.has_warned() and !model.reset_by_key);
    state.feed();
    model.wait_cycles(20);
    try testing.expect(model.reset_by_key);
}

test "a feed never waits, and is dropped while a write is under way" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    try state.start(normal);
    model.restarts = 0;
    const before = model.now;
    for (0..3) |_| state.feed();
    try testing.expect(model.now - before < Model.latency);
    model.wait_cycles(10);
    try testing.expectEqual(1, model.restarts);
}

test "a feed does nothing while the watchdog is off" {
    var model: Model = .{ .bus_open = true };
    var state: State = undefined;
    attach(&state, &model);
    state.feed();
    try testing.expect(model.pending == .none);
}

test "feeds as far apart as promised are in time after a dropped one, whenever a write acts" {
    for (1..7) |cycles| for ([_]usize{ 1, 5, 6 }) |gap| {
        var model: Model = .{ .delay = cycles * Model.accesses_in_cycle };
        var state: State = undefined;
        attach(&state, &model);
        try state.start(normal);
        for (0..3) |_| {
            state.feed();
            const fed = model.now;
            while (model.now < fed + gap * Model.accesses_in_cycle - 1) model.access();
            state.feed();
            // Less than a cycle passes in the accesses of the feeds.
            model.wait_cycles(1024 - 8);
        }
        try testing.expect(!model.timed_out);
    };
}

test "has_warned is false while the watchdog is off, but for a flag that an earlier image has left" {
    var model: Model = .{ .bus_open = true };
    var state: State = undefined;
    attach(&state, &model);
    try testing.expect(!state.has_warned());
    model.flag = true;
    try testing.expect(state.has_warned());
    try state.start(normal);
    try testing.expect(!state.has_warned());
    try state.stop();
    try testing.expect(!state.has_warned());
}

test "a handler can feed between any two accesses" {
    const Call = enum { start, feed, stop };
    for (Model.readings) |config_synchronizes| for (std.enums.values(Call)) |call| {
        var at: u64 = 1;
        while (true) : (at += 1) {
            var model: Model = .{ .bus_open = true, .config_synchronizes = config_synchronizes };
            var state: State = undefined;
            attach(&state, &model);
            if (call == .start) model.inherit(.{ .enabled = true }, slow) else try state.start(normal);
            model.feed_at = model.now + at;
            switch (call) {
                .start => try state.start(normal),
                .feed => state.feed(),
                .stop => try state.stop(),
            }
            const fed = model.interrupt_feeds != 0;
            model.feed_at = null;
            model.wait_cycles(10);
            if (call == .stop) {
                try testing.expect(model.count == null and !model.ctrl.enabled);
            } else {
                try model.expect_runs(normal);
            }
            if (!fed) break;
        }
        try testing.expect(at > 3);
    };
}

test "stop ends the counting and the warning" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    try state.start(warned);
    model.wait_cycles(300);
    try testing.expect(model.flag);
    try state.stop();
    try testing.expect(!state.has_warned() and !model.interrupt_on and model.count == null);
    // Another stop does not write.
    model.fault = .never_synchronizes;
    try state.stop();
    model.fault = .none;
    model.wait_cycles(2000);
    try testing.expect(!model.timed_out);
}

test "a warning that comes while the watchdog turns off does not stay" {
    // The model's write takes six cycles, so the warning is due before it, during it or never.
    for (245 * Model.accesses_in_cycle..260 * Model.accesses_in_cycle) |accesses| {
        const End = enum { stop, failed_start };
        for (std.enums.values(End)) |end| {
            var model: Model = .{ .has_nvic = true };
            var state: State = undefined;
            attach(&state, &model);
            try state.start(warned);
            for (0..accesses) |_| model.access();
            switch (end) {
                .stop => try state.stop(),
                .failed_start => {
                    model.channel.?.locked = true;
                    try testing.expectError(error.ChannelLocked, state.start(.{ .period = .@"1024" }));
                },
            }
            try testing.expect(model.count == null and !state.has_warned());
        }
    }
}

test "a handler can ask whether the watchdog runs at any time" {
    var model: Model = .{ .bus_open = true };
    var state: State = undefined;
    attach(&state, &model);
    try testing.expect(!state.is_running());
    try state.start(normal);
    try testing.expect(state.is_running());
    state.feed();
    try testing.expect(state.is_running());
    // CTRL is on its way, and without a clock it stays there.
    model.wait_cycles(10);
    model.fault = .never_synchronizes;
    try testing.expectError(error.Timeout, state.stop());
    const before = model.now;
    try testing.expect(state.is_running());
    try testing.expect(model.now - before < Model.latency);
    model.fault = .none;
    model.wait_cycles(10);
    try testing.expect(!state.is_running());
}

test "the handler calls back once in a period, and not after a feed" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    warnings = 0;
    try state.start(warned);
    state.interrupt();
    try testing.expectEqual(0, warnings);
    model.wait_cycles(257);
    state.interrupt();
    state.interrupt();
    try testing.expectEqual(1, warnings);
    state.feed();
    model.wait_cycles(257 + 6);
    // The feed comes between the interrupt and its handler.
    state.feed();
    state.interrupt();
    try testing.expectEqual(1, warnings);
    // A start without a callback forgets it.
    inline for (.{ normal, Config{ .clock = slow, .period = .@"1024", .early_warning = .{ .after = .@"256" } } }) |quiet| {
        try state.start(warned);
        try state.start(quiet);
        try testing.expect(state.callback == null and !model.interrupt_on);
    }
}

test "a watchdog that does not synchronize ends every wait" {
    var model: Model = .{ .fault = .never_synchronizes };
    var state: State = undefined;
    attach(&state, &model);
    model.inherit(.{ .enabled = true }, slow);
    try testing.expectError(error.Timeout, state.start(normal));
    try testing.expectError(error.Timeout, state.stop());
    state.feed();
    state.expire();
    try testing.expect(!model.reset_by_key);
}

test "a clock that fails leaves the watchdog off" {
    var model: Model = .{ .fault = .no_clock };
    var state: State = undefined;
    attach(&state, &model);
    model.inherit(.{ .enabled = true }, slow);
    try testing.expectError(error.Timeout, state.start(normal));
    try testing.expectEqual(watchdog.Control{}, model.ctrl);
}

test "a reset request waits for a feed, and returns if no reset comes" {
    var model: Model = .{};
    var state: State = undefined;
    attach(&state, &model);
    try state.start(normal);
    state.feed();
    model.fault = .ignores_reset;
    state.expire();
    try testing.expect(!model.reset_by_key);
    model.fault = .none;
    model.count = 0;
    state.expire();
    try testing.expect(model.reset_by_key);

    var off: Model = .{ .bus_open = true };
    attach(&state, &off);
    state.expire();
    try testing.expect(!off.reset_by_key);
}

test "a time is never rounded down, at the fastest oscillator up to 85 °C" {
    // DS Table 37-56, and eight cycles for a feed that was dropped and the phase.
    try testing.expectEqual(.@"4096", watchdog.shortest(3_000_000, 32));
    try testing.expectEqual(.@"4096", watchdog.shortest(3_441_530, 32));
    try testing.expectEqual(.@"8192", watchdog.shortest(3_441_531, 32));
    try testing.expectEqual(.@"16", watchdog.shortest(210, 1));
    try testing.expectEqual(.@"32", watchdog.shortest(211, 1));
    try testing.expectEqual(.@"16384", watchdog.shortest(400_000, 1));
    try testing.expectEqual(null, watchdog.shortest(500_000, 1));
    // `Period.at_least` promises what `times` says.
    inline for (.{ 1_000, 250_000, 10_000_000 }) |us| {
        const period = watchdog.Period.at_least(us, slow);
        try testing.expect(watchdog.times(.{ .clock = slow, .period = period }).feed_before_us >= us);
    }
}

test "the times hold at both ends of the oscillator's range" {
    const slow_times = watchdog.times(normal);
    try testing.expectEqual(0, slow_times.feed_after_us);
    try testing.expectEqual(1016 * 32 * 1_000_000 / 38_011, slow_times.feed_before_us);
    try testing.expectEqual(1032 * 32 * 1_000_000 / 25_559 + 1, slow_times.resets_by_us);
    const window_times = watchdog.times(windowed);
    try testing.expectEqual(136 * 32 * 1_000_000 / 25_559 + 1, window_times.feed_after_us);
    try testing.expectEqual(632 * 32 * 1_000_000 / 38_011, window_times.feed_before_us);
}

test "a config that the block cannot run is refused" {
    for ([_]Config{ normal, windowed, warned, always, .{ .period = .@"512" } }) |config|
        try testing.expectEqual(null, watchdog.problem(config));
    for ([_]Config{
        .{ .clock = .{ .divider = 32 }, .period = .@"512" },
        .{ .period = .@"512", .always_on = true },
        .{ .period = .@"8" },
        .{ .period = .@"512", .early_warning = .{} },
        .{ .period = .@"512", .early_warning = .{ .after = .@"512" } },
        .{ .period = .@"512", .closed_window = .@"64", .early_warning = .{ .after = .@"32" } },
    }) |config| try testing.expect(watchdog.problem(config) != null);
}
