const std = @import("std");

pub const Period = struct { selection: u4, min_us: u32, max_us: u32 };

// RM §26.3.1. Round the reported interval outwards.
pub fn choose(minimum_us: u32, slow: u32, fast: u32) error{InvalidPeriod}!Period {
    if (minimum_us != 0) {
        for (0..16) |selection| {
            const cycles = (@as(u64, 8) << @as(u4, @intCast(selection))) + 1;
            const scaled = cycles * 1_000_000;
            const earliest = scaled / fast;
            if (earliest >= minimum_us) return .{
                .selection = @intCast(selection),
                .min_us = @intCast(earliest),
                .max_us = @intCast((scaled + slow - 1) / slow),
            };
        }
    }
    return error.InvalidPeriod;
}

test "watchdog period uses the fastest oscillator for selection and rounds bounds outward" {
    // EFR32MG24 Data Sheet Table 4.30.
    try std.testing.expectEqual(Period{ .selection = 4, .min_us = 117_808, .max_us = 136_653 }, try choose(100_000, 944, 1095));
    try std.testing.expectEqual(@as(u4, 0), (try choose(8219, 944, 1095)).selection);
    try std.testing.expectEqual(@as(u4, 1), (try choose(8220, 944, 1095)).selection);
    try std.testing.expectError(error.InvalidPeriod, choose(0, 944, 1095));
    try std.testing.expectError(error.InvalidPeriod, choose(240_000_000, 944, 1095));
}

pub const State = enum { closed, cleanup, armed };
pub const Error = error{ InvalidPeriod, AlreadyArmed, NotArmed, Locked, Timeout };

pub fn start(state: *State, io: anytype, minimum_us: u32, slow: u32, fast: u32, limit: anytype) Error!Period {
    if (state.* == .armed) return error.AlreadyArmed;
    const selected = try choose(minimum_us, slow, fast);
    if (limit.expired()) return error.Timeout;
    if (io.clock_locked()) return error.Locked;
    io.gate(true);
    state.* = .cleanup;
    try disable(state, io, limit);
    if (limit.expired()) return error.Timeout;
    io.select_ulfrco();
    io.clear_flags();
    io.disable_interrupts();
    io.configure(selected.selection);
    if (limit.expired()) return error.Timeout;
    io.enable();
    try io.wait_enabled(limit);
    try io.drain(limit);
    state.* = .armed;
    return selected;
}

pub fn stop(state: *State, io: anytype, limit: anytype) Error!void {
    if (state.* == .closed) return;
    try disable(state, io, limit);
    io.clear_flags();
    io.gate(false);
    state.* = .closed;
}

// WDOG_CMD is write-only LFSYNC. Draining CMD before another write or
// clearing EN avoids the BUSFAULT described in RM §§4.2.4.4.4–5 and 26.4.
pub fn feed(io: anytype, limit: anytype) error{ Locked, NotArmed, Timeout }!void {
    if (io.locked()) return error.Locked;
    if (!io.enabled()) return error.NotArmed;
    try io.drain(limit);
    if (limit.expired()) return error.Timeout;
    io.clear();
    try io.drain(limit);
}

// An armed watchdog still counts until EN is cleared. It stays armed until
// then, so that the caller can feed it after an error.
fn disable(state: *State, io: anytype, limit: anytype) error{ Locked, Timeout }!void {
    if (io.locked()) return error.Locked;
    const enabled = io.enabled();
    if (enabled) {
        try io.drain(limit);
        if (limit.expired()) return error.Timeout;
    }
    state.* = .cleanup;
    if (enabled) io.disable();
    try io.wait_disabled(limit);
}

const Model = struct {
    on: bool = true,
    pending: bool = false,
    stuck: bool = false,
    clear_stuck: bool = false,
    clears: usize = 0,
    disables: usize = 0,
    clock_on: bool = true,
    cmu_locked: bool = false,
    wdog_locked: bool = false,
    disabling: bool = false,
    disabled_wait_stuck: bool = false,
    enable_wait_stuck: bool = false,
    enable_observed: bool = true,
    source_selected: bool = false,
    flags: bool = true,
    interrupts: bool = true,
    configuration: ?u4 = null,

    const Limit = struct {
        checks_before_expiry: ?*usize = null,

        fn expired(self: Limit) bool {
            const remaining = self.checks_before_expiry orelse return false;
            if (remaining.* == 0) return true;
            remaining.* -= 1;
            return false;
        }
    };

    fn clock_locked(self: *Model) bool {
        return self.cmu_locked;
    }

    fn gate(self: *Model, comptime open: bool) void {
        if (!open) std.debug.assert(!self.on and !self.disabling and !self.flags);
        self.clock_on = open;
    }

    fn locked(self: *Model) bool {
        std.debug.assert(self.clock_on);
        return self.wdog_locked;
    }

    fn select_ulfrco(self: *Model) void {
        std.debug.assert(self.clock_on and !self.on and !self.disabling);
        self.source_selected = true;
    }

    fn clear_flags(self: *Model) void {
        std.debug.assert(self.clock_on and !self.on and !self.disabling);
        self.flags = false;
    }

    fn disable_interrupts(self: *Model) void {
        std.debug.assert(!self.on and !self.disabling);
        self.interrupts = false;
    }

    fn configure(self: *Model, selection: u4) void {
        std.debug.assert(self.source_selected and !self.on and !self.flags and !self.interrupts);
        self.configuration = selection;
    }

    fn enable(self: *Model) void {
        std.debug.assert(self.configuration != null and !self.on and !self.disabling);
        self.on = true;
        self.enable_observed = false;
        self.pending = true;
    }

    fn wait_enabled(self: *Model, _: Limit) error{Timeout}!void {
        std.debug.assert(self.on);
        if (self.enable_wait_stuck) return error.Timeout;
        self.enable_observed = true;
    }

    fn enabled(self: *Model) bool {
        return self.on;
    }

    fn drain(self: *Model, _: Limit) error{Timeout}!void {
        std.debug.assert(self.on and self.enable_observed);
        if (self.pending and self.stuck) return error.Timeout;
        self.pending = false;
    }

    fn clear(self: *Model) void {
        std.debug.assert(self.on and !self.pending);
        self.pending = true;
        self.clears += 1;
        self.stuck = self.clear_stuck;
    }

    fn disable(self: *Model) void {
        std.debug.assert(self.on and !self.pending);
        self.on = false;
        self.disabling = true;
        self.disables += 1;
    }

    fn wait_disabled(self: *Model, _: Limit) error{Timeout}!void {
        std.debug.assert(!self.on);
        if (self.disabled_wait_stuck) return error.Timeout;
        self.disabling = false;
    }
};

test "watchdog feed drains both sides of its only CLEAR and rejects disabled hardware" {
    var model: Model = .{ .pending = true };
    try feed(&model, Model.Limit{});
    try std.testing.expectEqual(@as(usize, 1), model.clears);
    try std.testing.expect(!model.pending);

    model.on = false;
    try std.testing.expectError(error.NotArmed, feed(&model, Model.Limit{}));
    try std.testing.expectEqual(@as(usize, 1), model.clears);
}

test "watchdog stays armed for a feed when stop fails before clearing EN" {
    var model: Model = .{ .pending = true, .stuck = true };
    var state: State = .armed;
    try std.testing.expectError(error.Timeout, feed(&model, Model.Limit{}));
    try std.testing.expectError(error.Timeout, stop(&state, &model, Model.Limit{}));
    try std.testing.expectEqual(State.armed, state);
    try std.testing.expect(model.on);
    try std.testing.expectEqual(@as(usize, 0), model.clears);
    try std.testing.expectEqual(@as(usize, 0), model.disables);

    model.stuck = false;
    try feed(&model, Model.Limit{});
    try std.testing.expectEqual(@as(usize, 1), model.clears);
    try stop(&state, &model, Model.Limit{});
    try std.testing.expectEqual(State.closed, state);
    try std.testing.expectEqual(@as(usize, 1), model.disables);
}

test "watchdog start replaces an enabled instance in order and stop closes its gate" {
    var model: Model = .{ .clock_on = false, .pending = true };
    var state: State = .closed;
    const limit: Model.Limit = .{};
    const selected = try start(&state, &model, 100_000, 944, 1095, limit);
    try std.testing.expectEqual(@as(u4, 4), selected.selection);
    try std.testing.expectEqual(@as(?u4, 4), model.configuration);
    try std.testing.expectEqual(State.armed, state);
    try std.testing.expect(model.clock_on and model.on and !model.pending);
    try std.testing.expectError(error.AlreadyArmed, start(&state, &model, 100_000, 944, 1095, limit));
    try std.testing.expectEqual(@as(usize, 1), model.disables);
    model.flags = true;
    try stop(&state, &model, limit);
    try std.testing.expectEqual(State.closed, state);
    try std.testing.expect(!model.clock_on and !model.on);
    try stop(&state, &model, limit);
    try std.testing.expectEqual(@as(usize, 2), model.disables);
}

test "watchdog start checks locks and leaves failed transitions available for cleanup" {
    var model: Model = .{ .clock_on = false, .cmu_locked = true };
    var state: State = .closed;
    const limit: Model.Limit = .{};
    try std.testing.expectError(error.Locked, start(&state, &model, 100_000, 944, 1095, limit));
    try std.testing.expectEqual(State.closed, state);
    try std.testing.expect(!model.clock_on);
    model.cmu_locked = false;
    model.wdog_locked = true;
    try std.testing.expectError(error.Locked, start(&state, &model, 100_000, 944, 1095, limit));
    try std.testing.expectEqual(State.cleanup, state);
    try std.testing.expect(model.on and model.clock_on);

    model.wdog_locked = false;
    model.disabled_wait_stuck = true;
    try std.testing.expectError(error.Timeout, start(&state, &model, 100_000, 944, 1095, limit));
    try std.testing.expect(model.disabling and model.clock_on and model.configuration == null);

    model.disabled_wait_stuck = false;
    model.stuck = true;
    try std.testing.expectError(error.Timeout, start(&state, &model, 100_000, 944, 1095, limit));
    try std.testing.expectEqual(State.cleanup, state);
    try std.testing.expect(model.on and model.pending and model.clock_on);
    try std.testing.expectError(error.Timeout, stop(&state, &model, limit));
    try std.testing.expectEqual(State.cleanup, state);

    model.stuck = false;
    try stop(&state, &model, limit);
    try std.testing.expectEqual(State.closed, state);
}

test "watchdog start must observe EN before draining CMD and arming" {
    var model: Model = .{ .on = false, .clock_on = false, .enable_wait_stuck = true };
    var state: State = .closed;
    const limit: Model.Limit = .{};
    try std.testing.expectError(error.Timeout, start(&state, &model, 100_000, 944, 1095, limit));
    try std.testing.expectEqual(State.cleanup, state);
    try std.testing.expect(model.clock_on and model.on and model.pending);

    model.enable_wait_stuck = false;
    try model.wait_enabled(limit);
    try stop(&state, &model, limit);
    try std.testing.expectEqual(State.closed, state);
}

test "watchdog start honors deadline before gate, disable, configuration and enable" {
    const boundaries = [_]struct {
        clock_on: bool,
        on: bool,
        configuration: ?u4,
        state: State = .cleanup,
    }{
        .{ .clock_on = false, .on = true, .configuration = null, .state = .closed },
        .{ .clock_on = true, .on = true, .configuration = null },
        .{ .clock_on = true, .on = false, .configuration = null },
        .{ .clock_on = true, .on = false, .configuration = 4 },
    };
    for (boundaries, 0..) |expected, checks| {
        var model: Model = .{ .clock_on = false, .pending = true };
        var state: State = .closed;
        var remaining = checks;
        try std.testing.expectError(error.Timeout, start(&state, &model, 100_000, 944, 1095, Model.Limit{ .checks_before_expiry = &remaining }));
        try std.testing.expectEqual(expected.state, state);
        try std.testing.expectEqual(expected.clock_on, model.clock_on);
        try std.testing.expectEqual(expected.on, model.on);
        try std.testing.expectEqual(expected.configuration, model.configuration);
        try std.testing.expectEqual(expected.configuration != null, model.source_selected);
    }
}

test "watchdog feed honors deadline after draining and before CLEAR" {
    var model: Model = .{ .pending = true };
    var remaining: usize = 0;
    try std.testing.expectError(error.Timeout, feed(&model, Model.Limit{ .checks_before_expiry = &remaining }));
    try std.testing.expect(!model.pending);
    try std.testing.expectEqual(@as(usize, 0), model.clears);
}

test "watchdog stop honors deadline after draining and before clearing EN" {
    var model: Model = .{ .pending = true };
    var state: State = .armed;
    var remaining: usize = 0;
    try std.testing.expectError(error.Timeout, stop(&state, &model, Model.Limit{ .checks_before_expiry = &remaining }));
    try std.testing.expectEqual(State.armed, state);
    try std.testing.expect(model.on and model.clock_on and model.flags and !model.pending);
    try std.testing.expectEqual(@as(usize, 0), model.disables);
}

test "watchdog feed times out waiting for its CLEAR to synchronize" {
    var model: Model = .{ .clear_stuck = true };
    try std.testing.expectError(error.Timeout, feed(&model, Model.Limit{}));
    try std.testing.expectEqual(@as(usize, 1), model.clears);
    try std.testing.expect(model.pending);
}

test "watchdog stop refused by the lock leaves it armed" {
    var model: Model = .{ .wdog_locked = true };
    var state: State = .armed;
    try std.testing.expectError(error.Locked, stop(&state, &model, Model.Limit{}));
    try std.testing.expectEqual(State.armed, state);
    try std.testing.expect(model.on and model.clock_on);
}

test "watchdog stop keeps its gate open until disable synchronizes" {
    var model: Model = .{ .disabled_wait_stuck = true };
    var state: State = .armed;
    try std.testing.expectError(error.Timeout, stop(&state, &model, Model.Limit{}));
    try std.testing.expectEqual(State.cleanup, state);
    try std.testing.expect(!model.on and model.disabling and model.clock_on and model.flags);

    model.disabled_wait_stuck = false;
    try stop(&state, &model, Model.Limit{});
    try std.testing.expectEqual(State.closed, state);
    try std.testing.expectEqual(@as(usize, 1), model.disables);
}
