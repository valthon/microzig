const std = @import("std");

pub const Rate = struct {
    source_hz: u32,
    divisor: u32,

    pub fn hz(self: Rate) u32 {
        return self.source_hz / self.divisor;
    }
};

// RM §§19.3.2.4, 19.3.3.9. Reserve one compare count above TOP.
pub fn period_rate(source: u32, target: u32, max_period: u32) ?struct { rate: Rate, period: u32 } {
    if (target == 0 or source < target) return null;
    const cycles = ceil_div(source, target);
    const divisor = ceil_div(cycles, max_period);
    if (divisor > 1024) return null;
    return .{
        .rate = .{ .source_hz = source, .divisor = @intCast(divisor) },
        .period = @intCast(ceil_div(cycles, divisor)),
    };
}

pub fn ceil_div(numerator: u64, denominator: u64) u64 {
    return (numerator + denominator - 1) / denominator;
}

pub const PwmOutput = struct {
    duty: u32,
    inverted: bool,

    pub fn initial_active(self: PwmOutput) bool {
        return self.duty != 0;
    }

    pub fn initial_high(self: PwmOutput) bool {
        return self.initial_active() != self.inverted;
    }
};

pub const ChannelConfig = union(enum) {
    off,
    compare: u32,
    pwm: PwmOutput,
};

/// RM §4.2.4.4.3. Each SYNC write makes the whole block pending.
pub inline fn wait_sync(hw: anytype, limit: anytype) error{Timeout}!void {
    if (!hw.synchronized(limit) or limit.expired()) return error.Timeout;
}

/// The caller has confirmed disable and disconnected the output routes.
pub inline fn setup(hw: anytype, divisor: u32, one_shot: bool, channels: [3]ChannelConfig, top: u32, limit: anytype) error{Timeout}!void {
    hw.configure(divisor, one_shot);
    inline for (channels, 0..) |channel, index| {
        hw.channel_config(index, .off);
        if (channel != .off) hw.channel_config(index, channel);
    }
    hw.enable();
    try wait_sync(hw, limit);
    hw.write_count(0);
    try wait_sync(hw, limit);
    hw.write_top(top);
    inline for (channels, 0..) |channel, index| {
        try wait_sync(hw, limit);
        hw.channel_control(index, channel);
        switch (channel) {
            .off => {},
            .compare => |trigger| {
                try wait_sync(hw, limit);
                hw.active(index, trigger);
            },
            .pwm => |pwm| {
                try wait_sync(hw, limit);
                hw.active(index, pwm.duty);
                try update_duty(hw, index, pwm.duty, limit);
            },
        }
    }
    try wait_sync(hw, limit);
}

pub inline fn update_duty(hw: anytype, comptime channel: usize, duty: u32, limit: anytype) error{Timeout}!void {
    try wait_sync(hw, limit);
    hw.buffered(channel, duty);
}

pub inline fn enable_pwm(hw: anytype, limit: anytype) error{Timeout}!void {
    try wait_sync(hw, limit);
    hw.connect_outputs();
}

// EFR32MG24 data sheet Table 6.7. All CC channels of an instance
// have the same DBUS port connectivity.
pub const Instance = enum(u3) { TIMER0, TIMER1, TIMER2, TIMER3, TIMER4 };
pub fn can_route(instance: Instance, port: u2) bool {
    return switch (instance) {
        .TIMER0, .TIMER1 => true,
        .TIMER2, .TIMER4 => port < 2,
        .TIMER3 => port >= 2,
    };
}

pub fn compare_top(trigger: u32, max_count: u32) ?u32 {
    if (trigger == 0 or trigger >= max_count) return null;
    return trigger + 1;
}

pub const Compare = enum { completed, cancelled };

pub inline fn finish_compare(hw: anytype, limit: anytype) error{Timeout}!Compare {
    if (!hw.wait_stopped(limit)) return error.Timeout;
    if (!hw.compare_pending()) return .cancelled;
    hw.clear_compare();
    return .completed;
}

pub inline fn start(hw: anytype, limit: anytype) error{Timeout}!void {
    try wait_sync(hw, limit);
    hw.start();
}

pub inline fn stop(hw: anytype, limit: anytype) error{Timeout}!void {
    try wait_sync(hw, limit);
    hw.stop();
    if (!hw.wait_stopped(limit)) return error.Timeout;
}

pub inline fn disable(hw: anytype, limit: anytype) error{Timeout}!void {
    if (hw.enabled()) {
        // RM §4.2.4.4.5. EN=0 stalls while synchronization is pending.
        if (!hw.synchronized(limit)) return error.Timeout;
        hw.disable();
    }
    if (!hw.wait_disabled(limit)) return error.Timeout;
}

pub inline fn count(hw: anytype, limit: anytype) error{Timeout}!u32 {
    if (!hw.synchronized(limit)) return error.Timeout;
    return hw.read_count();
}

pub inline fn arm_compare(hw: anytype, limit: anytype) error{Timeout}!void {
    try wait_sync(hw, limit);
    hw.clear_compare();
    hw.start();
}

test "PWM rate uses the smallest fitting divisor and leaves room for full duty" {
    const result = period_rate(78_000_000, 1000, 65535).?;
    try std.testing.expectEqual(@as(u32, 2), result.rate.divisor);
    try std.testing.expectEqual(@as(u32, 39000), result.period);
    try std.testing.expectEqual(@as(u32, 3), period_rate(196605, 1, 65535).?.rate.divisor);
    try std.testing.expectEqual(@as(u32, 65535), period_rate(65535, 1, 65535).?.period);
    try std.testing.expect(period_rate(67_107_841, 1, 65535) == null);
}

const CompareModel = struct {
    stopped: bool = false,
    pending: bool = true,
    ready: bool = true,
    latch_on_stop: bool = false,
    started: bool = false,

    const Limit = struct {
        fn expired(_: @This()) bool {
            return false;
        }
    };

    fn synchronized(self: *@This(), _: Limit) bool {
        return self.ready;
    }
    fn wait_stopped(self: *@This(), _: Limit) bool {
        self.stopped = self.ready;
        if (self.stopped and self.latch_on_stop) self.pending = true;
        return self.stopped;
    }
    fn compare_pending(self: *@This()) bool {
        std.debug.assert(self.stopped);
        return self.pending;
    }
    fn clear_compare(self: *@This()) void {
        self.pending = false;
    }
    fn start(self: *@This()) void {
        std.debug.assert(!self.pending);
        self.started = true;
    }
};

test "one shot clears stale compare and consumes a fresh event only after stop" {
    var hw: CompareModel = .{ .latch_on_stop = true };
    try arm_compare(&hw, CompareModel.Limit{});
    try std.testing.expect(hw.started);
    try std.testing.expectEqual(Compare.completed, try finish_compare(&hw, CompareModel.Limit{}));
    hw.latch_on_stop = false;
    try std.testing.expectEqual(Compare.cancelled, try finish_compare(&hw, CompareModel.Limit{}));
}

test "one shot cannot arm or consume compare while synchronization stalls" {
    var hw: CompareModel = .{ .ready = false };
    try std.testing.expectError(error.Timeout, arm_compare(&hw, CompareModel.Limit{}));
    try std.testing.expectError(error.Timeout, finish_compare(&hw, CompareModel.Limit{}));
    try std.testing.expect(hw.pending and !hw.started);
}

test "one shot reserves one count between compare and overflow" {
    try std.testing.expectEqual(@as(?u32, 65535), compare_top(65534, 65535));
    try std.testing.expectEqual(@as(?u32, null), compare_top(65535, 65535));
}

test "PWM leaves output route off until synchronization completes" {
    const Model = struct {
        ready: bool = false,
        routed: bool = false,

        fn synchronized(self: *@This(), _: CompareModel.Limit) bool {
            return self.ready;
        }
        fn connect_outputs(self: *@This()) void {
            self.routed = true;
        }
    };
    var model: Model = .{};
    try std.testing.expectError(error.Timeout, enable_pwm(&model, CompareModel.Limit{}));
    try std.testing.expect(!model.routed);
    model.ready = true;
    try enable_pwm(&model, CompareModel.Limit{});
    try std.testing.expect(model.routed);
}

const TimerModel = struct {
    const Register = enum { cfg, cc_cfg, en, cnt, top, cc_ctrl, oc, ocb, start, stop, route };
    const Write = struct {
        register: Register,
        channel: usize,
        value: u32,
        enabled: bool,
        syncbusy: bool,
    };

    writes: [32]Write = undefined,
    writes_used: usize = 0,
    en: bool = false,
    busy: bool = false,
    stalled: bool = false,
    rejected: bool = false,
    pending: bool = true,

    fn write(self: *@This(), register: Register, channel: usize, value: u32) bool {
        self.writes[self.writes_used] = .{ .register = register, .channel = channel, .value = value, .enabled = self.en, .syncbusy = self.busy };
        self.writes_used += 1;
        switch (register) {
            .cfg, .cc_cfg => if (!self.en) return true,
            .en => if ((value == 0 and self.en and !self.busy) or (value == 1 and !self.en)) return true,
            .route => if (self.en and !self.busy) return true,
            else => if (self.en and !self.busy) {
                self.busy = true;
                return true;
            },
        }
        self.rejected = true;
        return false;
    }

    fn configure(self: *@This(), divisor: u32, _: bool) void {
        _ = self.write(.cfg, 0, divisor);
    }
    fn channel_config(self: *@This(), comptime index: usize, channel: ChannelConfig) void {
        _ = self.write(.cc_cfg, index, if (channel == .pwm) @intFromBool(channel.pwm.initial_active()) else 0);
    }
    fn enable(self: *@This()) void {
        if (self.write(.en, 0, 1)) {
            self.en = true;
            self.busy = true;
        }
    }
    fn enabled(self: *@This()) bool {
        return self.en;
    }
    fn disable(self: *@This()) void {
        if (self.write(.en, 0, 0)) self.en = false;
    }
    fn wait_disabled(self: *@This(), _: CompareModel.Limit) bool {
        return !self.en;
    }
    fn write_count(self: *@This(), ticks: u32) void {
        _ = self.write(.cnt, 0, ticks);
    }
    fn write_top(self: *@This(), ticks: u32) void {
        _ = self.write(.top, 0, ticks);
    }
    fn channel_control(self: *@This(), comptime index: usize, channel: ChannelConfig) void {
        _ = self.write(.cc_ctrl, index, if (channel == .pwm) @intFromBool(channel.pwm.inverted) else 0);
    }
    fn active(self: *@This(), comptime index: usize, ticks: u32) void {
        _ = self.write(.oc, index, ticks);
    }
    fn buffered(self: *@This(), comptime index: usize, ticks: u32) void {
        _ = self.write(.ocb, index, ticks);
    }
    fn synchronized(self: *@This(), _: CompareModel.Limit) bool {
        if (self.stalled and self.busy) return false;
        self.busy = false;
        return true;
    }
    fn connect_outputs(self: *@This()) void {
        _ = self.write(.route, 0, 1);
    }
    fn start(self: *@This()) void {
        if (self.pending) self.rejected = true;
        _ = self.write(.start, 0, 1);
    }
    fn stop(self: *@This()) void {
        _ = self.write(.stop, 0, 1);
    }
    fn wait_stopped(self: *@This(), limit: CompareModel.Limit) bool {
        return self.synchronized(limit);
    }
    fn read_count(self: *@This()) u32 {
        if (self.busy) self.rejected = true;
        return 42;
    }
    fn clear_compare(self: *@This()) void {
        self.pending = false;
    }
};

test "TIMER PWM configures before EN and synchronizes every write across channels" {
    var hw: TimerModel = .{ .pending = false };
    const limit: CompareModel.Limit = .{};
    const channels: [3]ChannelConfig = .{
        .{ .pwm = .{ .duty = 0, .inverted = true } },
        .{ .pwm = .{ .duty = 40, .inverted = true } },
        .{ .pwm = .{ .duty = 100, .inverted = false } },
    };
    try setup(&hw, 1, false, channels, 99, limit);
    try enable_pwm(&hw, limit);
    try start(&hw, limit);
    try update_duty(&hw, 1, 60, limit);
    try std.testing.expectEqual(@as(u32, 42), try count(&hw, limit));
    try update_duty(&hw, 1, 80, limit);
    try stop(&hw, limit);
    try std.testing.expect(!hw.rejected);
    const writes = hw.writes[0..hw.writes_used];
    try std.testing.expectEqual(TimerModel.Register.cfg, writes[0].register);
    try std.testing.expectEqual(TimerModel.Register.en, writes[7].register);
    try std.testing.expectEqual(TimerModel.Register.cnt, writes[8].register);
    try std.testing.expectEqual(TimerModel.Register.top, writes[9].register);
    for (channels, 0..) |channel, index| {
        const pwm = channel.pwm;
        const cfg = writes[2 + index * 2];
        try std.testing.expectEqual(@as(u32, @intFromBool(pwm.duty != 0)), cfg.value);
        const j = 10 + index * 3;
        try std.testing.expectEqual(TimerModel.Write{ .register = .cc_ctrl, .channel = index, .value = @intFromBool(pwm.inverted), .enabled = true, .syncbusy = false }, writes[j]);
        try std.testing.expectEqual(TimerModel.Write{ .register = .oc, .channel = index, .value = pwm.duty, .enabled = true, .syncbusy = false }, writes[j + 1]);
        try std.testing.expectEqual(TimerModel.Write{ .register = .ocb, .channel = index, .value = pwm.duty, .enabled = true, .syncbusy = false }, writes[j + 2]);
        try std.testing.expectEqual((pwm.duty != 0) != pwm.inverted, pwm.initial_high());
    }
    try std.testing.expectEqual(TimerModel.Register.route, writes[19].register);
    try std.testing.expectEqual(TimerModel.Register.start, writes[20].register);
    try std.testing.expectEqual(TimerModel.Register.ocb, writes[21].register);
    try std.testing.expectEqual(TimerModel.Register.ocb, writes[22].register);
    try std.testing.expectEqual(TimerModel.Register.stop, writes[23].register);
}

test "TIMER compare setup waits between CNT, TOP, CC control, OC and START" {
    var hw: TimerModel = .{};
    const limit: CompareModel.Limit = .{};
    try setup(&hw, 1, true, .{ .{ .compare = 42 }, .off, .off }, 43, limit);
    try arm_compare(&hw, limit);
    try std.testing.expect(!hw.rejected and !hw.pending);
    const writes = hw.writes[0..hw.writes_used];
    try std.testing.expectEqual(TimerModel.Register.en, writes[5].register);
    try std.testing.expectEqual(TimerModel.Register.cnt, writes[6].register);
    try std.testing.expectEqual(TimerModel.Register.top, writes[7].register);
    try std.testing.expectEqual(TimerModel.Register.cc_ctrl, writes[8].register);
    try std.testing.expectEqual(TimerModel.Register.oc, writes[9].register);
    try std.testing.expectEqual(@as(u32, 42), writes[9].value);
    try std.testing.expectEqual(TimerModel.Register.start, writes[12].register);
}

test "TIMER pending write prevents setup, count, duty, stop and START" {
    var hw: TimerModel = .{ .stalled = true };
    const limit: CompareModel.Limit = .{};
    try std.testing.expectError(error.Timeout, setup(&hw, 1, false, @splat(.off), 99, limit));
    const writes = hw.writes_used;
    try std.testing.expectError(error.Timeout, count(&hw, limit));
    try std.testing.expectError(error.Timeout, update_duty(&hw, 0, 1, limit));
    try std.testing.expectError(error.Timeout, stop(&hw, limit));
    try std.testing.expectError(error.Timeout, start(&hw, limit));
    try std.testing.expectError(error.Timeout, disable(&hw, limit));
    try std.testing.expectEqual(writes, hw.writes_used);
    hw.stalled = false;
    try disable(&hw, limit);
    try std.testing.expectEqual(TimerModel.Write{ .register = .en, .channel = 0, .value = 0, .enabled = true, .syncbusy = false }, hw.writes[writes]);
    try std.testing.expect(!hw.rejected);
}

test "TIMER CC routing follows the datasheet port matrix" {
    const allowed = [_][4]bool{
        .{ true, true, true, true },
        .{ true, true, true, true },
        .{ true, true, false, false },
        .{ false, false, true, true },
        .{ true, true, false, false },
    };
    for (allowed, 0..) |ports, instance| {
        for (ports, 0..) |expected, port| {
            try std.testing.expectEqual(expected, can_route(@fromBackingInt(@intCast(instance)), @intCast(port)));
        }
    }
}
