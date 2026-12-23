const std = @import("std");

test "s31_ledc_period_duty_boundaries" {
    const eq = std.testing.expectEqual;
    const err = std.testing.expectError;
    try eq(@as(u18, 256), try divider(40_000_000, .{ .frequency_hz = 5_000_000, .resolution = 3 }));
    try eq(@as(u18, 10000), try divider(40_000_000, .{ .frequency_hz = 1000, .resolution = 10 }));
    try eq(@as(u18, 262143), try divider(262143, .{ .frequency_hz = 128, .resolution = 1 }));
    try err(error.InvalidConfig, divider(262144, .{ .frequency_hz = 128, .resolution = 1 }));
    try eq(@as(u18, 512), try divider(40_000_000, .{ .frequency_hz = 5_000_001, .resolution = 2 }));
    try err(error.InvalidConfig, divider(40_000_000, .{ .frequency_hz = 6_000_000, .resolution = 2 }));
    try err(error.InvalidConfig, divider(40_000_000, .{ .frequency_hz = 6_000_000, .resolution = 3 }));
    try err(error.InvalidConfig, divider(40_000_000, .{ .frequency_hz = 0, .resolution = 3 }));
    try err(error.InvalidConfig, divider(40_000_000, .{ .frequency_hz = 1000, .resolution = 21 }));
    try err(error.InvalidConfig, divider(40_000_000, .{ .frequency_hz = 1000, .resolution = 0 }));
    try eq(@as(u25, 0), try duty_word(20, 0));
    try eq(@as(u25, 1 << 24), try duty_word(20, 1 << 20));
    try err(error.InvalidDuty, duty_word(20, (1 << 20) + 1));
}

test "s31_ledc_shared_timer_busy" {
    var state: State = .{};
    const err = std.testing.expectError;
    try err(error.Unavailable, state.check_start(0, 0, 35, 1, null));
    state.resolutions[0] = 3;
    state.resolutions[1] = 3;
    try err(error.InvalidDuty, state.check_start(0, 0, 35, 9, null));
    _ = try state.check_start(0, 0, 35, 8, null);
    state.start(0, 0, 35, false);
    try err(error.Busy, state.check_timer(0));
    try state.check_timer(1);
    try err(error.Busy, state.check_start(0, 0, 54, 1, null));
    try err(error.Busy, state.check_start(1, 0, 35, 1, null));
    var sibling: State = .{};
    sibling.resolutions[0] = 3;
    try err(error.Busy, sibling.check_start(0, 0, 35, 1, &state));
    _ = try state.check_start(1, 0, 54, 1, null);
    state.start(1, 0, 54, true);
    state.active[0] = null;
    try err(error.Busy, state.check_timer(0));
    try err(error.Busy, state.check_start(0, 1, 35, 1, null));
    _ = try sibling.check_start(0, 0, 35, 1, &state);
    state.active[1] = null;
    try state.check_timer(0);
    try std.testing.expect(!state.has_active());
}

pub const TimerConfig = struct { frequency_hz: u32, resolution: u5 };

pub fn divider(source_hz: u32, config: TimerConfig) error{InvalidConfig}!u18 {
    if (config.frequency_hz == 0 or config.resolution == 0 or config.resolution > 20)
        return error.InvalidConfig;
    const period = @as(u64, 1) << config.resolution;
    const denominator = period * config.frequency_hz;
    const rounded = (@as(u64, source_hz) * 256 + denominator / 2) / denominator;
    if (rounded < 256 or rounded > std.math.maxInt(u18) or rounded * period < 8 * 256)
        return error.InvalidConfig;
    return @intCast(rounded);
}

pub fn duty_word(resolution: u5, duty: u32) error{InvalidDuty}!u25 {
    if (resolution == 0 or resolution > 20 or duty > @as(u32, 1) << resolution) return error.InvalidDuty;
    return @as(u25, @intCast(duty)) << 4;
}

pub const Active = struct { pin: u6, idle: bool };

pub const State = struct {
    resolutions: [4]u5 = @splat(0),
    bindings: [8]?u2 = @splat(null),
    active: [8]?Active = @splat(null),

    pub fn check_start(self: *const State, channel: u3, timer: u2, pin: u6, duty: u32, sibling: ?*const State) error{ Unavailable, Busy, InvalidDuty }!u25 {
        if (self.active[channel] != null or (self.bindings[channel] orelse timer) != timer or self.drives(pin))
            return error.Busy;
        if (sibling) |other| if (other.drives(pin)) return error.Busy;
        const resolution = self.resolutions[timer];
        if (resolution == 0) return error.Unavailable;
        return duty_word(resolution, duty);
    }

    pub fn start(self: *State, channel: u3, timer: u2, pin: u6, idle: bool) void {
        self.bindings[channel] = timer;
        self.active[channel] = .{ .pin = pin, .idle = idle };
    }

    pub fn check_timer(self: *const State, timer: u2) error{Busy}!void {
        for (self.active, self.bindings) |active, binding| {
            if (active != null and binding == timer) return error.Busy;
        }
    }

    pub fn has_active(self: *const State) bool {
        for (self.active) |active| if (active != null) return true;
        return false;
    }

    fn drives(self: *const State, pin: u6) bool {
        for (self.active) |active| {
            if (active) |output| if (output.pin == pin) return true;
        }
        return false;
    }
};
