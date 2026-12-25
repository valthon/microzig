const std = @import("std");

pub const Error = error{ Timeout, Allocation, Polarity, Overflow, UnexpectedFifo };
pub const Status = struct {
    queue: bool = false,
    pending: bool = false,
    converting: bool = false,
    sync: bool = false,
    writing: bool = false,
    flushing: bool = false,
    valid: bool = false,

    pub fn idle(self: Status) bool {
        return !self.queue and !self.pending and !self.converting and !self.sync and !self.writing and !self.flushing;
    }
};

fn wait_idle(hw: anytype, limit: anytype, comptime check_errors: bool) Error!void {
    for (0..@max(limit.budget, 1)) |_| {
        const status = hw.status();
        if (check_errors) try hw.check_errors();
        if (status.idle()) return;
        if (limit.expired()) break;
    }
    return error.Timeout;
}

fn wait_written(hw: anytype, limit: anytype, comptime wait_input: bool) Error!void {
    for (0..@max(limit.budget, 1)) |_| {
        const status = hw.status();
        if (!status.sync and (!wait_input or !status.writing)) return;
        if (limit.expired()) break;
    }
    return error.Timeout;
}

fn flush(hw: anytype, limit: anytype) Error!void {
    try command(hw, .flush, limit);
    for (0..@max(limit.budget, 1)) |_| {
        const status = hw.status();
        if (status.idle() and !status.valid and hw.count() == 0) return;
        if (limit.expired()) break;
    }
    return error.Timeout;
}

pub const Command = enum { start, stop, flush };

pub inline fn configure(hw: anytype) void {
    hw.configure_control();
    hw.configure_fields();
    hw.enable();
}

pub inline fn disable(hw: anytype, limit: anytype) Error!void {
    if (hw.enabled()) {
        // RM §4.2.4.4.5. EN=0 stalls behind a pending SYNC write or enable.
        try wait_written(hw, limit, false);
        hw.disable();
    }
    if (!hw.wait_disabled(limit)) return error.Timeout;
}

// RM §4.2.4.4.3. STOP can stall behind a pending SINGLE or CMD write.
fn command(hw: anytype, action: Command, limit: anytype) Error!void {
    try wait_written(hw, limit, true);
    if (limit.expired() or !hw.enabled()) return error.Timeout;
    hw.command(action);
}

/// One deadline covers input synchronization, flushing, warmup and conversion.
pub inline fn convert(hw: anytype, input: anytype, limit: anytype) Error!u12 {
    try wait_idle(hw, limit, false);
    if (limit.expired() or !hw.enabled()) return error.Timeout;
    hw.input(input);
    try flush(hw, limit);
    hw.clear_flags();
    try command(hw, .start, limit);

    for (0..@max(limit.budget, 1)) |_| {
        const status = hw.status();
        const count = hw.count();
        try hw.check_errors();
        if (count > 1) return error.UnexpectedFifo;
        if (count == 1 and status.valid) {
            const result = hw.pop();
            try wait_idle(hw, limit, true);
            if (hw.count() != 0) return error.UnexpectedFifo;
            try hw.check_errors();
            return result;
        }
        if (limit.expired()) break;
    }
    return error.Timeout;
}

pub inline fn recover(hw: anytype, limit: anytype) Error!void {
    try command(hw, .stop, limit);
    try wait_idle(hw, limit, false);
    try flush(hw, limit);
    hw.clear_flags();
}

const Model = struct {
    const Limit = struct {
        budget: u32 = 16,
        fn expired(_: @This()) bool {
            return false;
        }
    };

    const Register = enum { ctrl, cfg, enable, disable, single, start, stop, flush };
    const Write = struct { register: Register, en: bool, syncbusy: bool };
    writes: [24]Write = undefined,
    writes_used: usize = 0,
    en: bool = true,
    syncbusy: bool = false,
    stuck_sync: bool = false,
    rejected: bool = false,

    phase: enum { ready, written, flushed, started, popped, stopped } = .ready,
    deferred: enum { queue, write, sync_write, flush, data, none } = .none,
    delay: u32 = 0,
    starts: u32 = 0,
    pops: u32 = 0,
    fail: ?Error = null,
    late_error: bool = false,
    stall_stop: bool = false,
    cleared: bool = false,
    defer_return: bool = false,

    fn write(self: *@This(), register: Register) bool {
        self.writes[self.writes_used] = .{ .register = register, .en = self.en, .syncbusy = self.syncbusy };
        self.writes_used += 1;
        if (self.rejected) return false;
        switch (register) {
            .ctrl, .cfg, .enable => if (!self.en) return true,
            .disable => if (self.en and !self.syncbusy) return true,
            else => if (self.en and !self.syncbusy and self.delay == 0) {
                self.syncbusy = true;
                return true;
            },
        }
        self.rejected = true;
        return false;
    }

    fn enabled(self: *@This()) bool {
        return self.en;
    }

    fn configure_control(self: *@This()) void {
        _ = self.write(.ctrl);
    }

    fn configure_fields(self: *@This()) void {
        _ = self.write(.cfg);
    }

    fn enable(self: *@This()) void {
        if (self.write(.enable)) {
            self.en = true;
            self.syncbusy = true;
        }
    }

    fn disable(self: *@This()) void {
        if (self.write(.disable)) self.en = false;
    }

    fn wait_disabled(self: *@This(), _: Limit) bool {
        return !self.en;
    }

    fn status(self: *@This()) Status {
        if (self.syncbusy and self.stuck_sync) return .{ .sync = true };
        const sync = self.syncbusy;
        self.syncbusy = self.delay != 0 and self.deferred == .sync_write;
        if (self.delay != 0) {
            self.delay -= 1;
            return switch (self.deferred) {
                .queue => .{ .queue = true },
                .write => .{ .writing = true },
                .sync_write => .{ .sync = true },
                .flush => .{ .flushing = true },
                .data => .{ .valid = true },
                .none => unreachable,
            };
        }
        if (sync) return .{ .sync = true };
        if (self.phase == .stopped and self.stall_stop) return .{ .pending = true };
        return .{ .valid = self.phase == .started };
    }

    fn input(self: *@This(), _: u8) void {
        if (!self.write(.single)) return;
        self.phase = .written;
        self.cleared = false;
        if (self.deferred == .write or self.deferred == .sync_write) self.delay = 3;
    }

    fn command(self: *@This(), action: Command) void {
        if (!self.write(switch (action) {
            .start => .start,
            .stop => .stop,
            .flush => .flush,
        })) return;
        switch (action) {
            .start => {
                std.debug.assert(self.phase == .flushed and self.cleared);
                self.phase = .started;
                self.starts += 1;
            },
            .stop => {
                self.phase = .stopped;
                self.cleared = false;
            },
            .flush => {
                std.debug.assert(self.phase == .written or self.phase == .stopped);
                std.debug.assert(!(self.phase == .stopped and self.stall_stop));
                self.phase = .flushed;
                if (self.deferred == .flush or self.deferred == .data) self.delay = 3;
            },
        }
    }

    fn count(self: *@This()) u4 {
        return @intFromBool(self.phase == .started);
    }
    fn clear_flags(self: *@This()) void {
        if (self.rejected) return;
        std.debug.assert(self.phase == .flushed and self.delay == 0);
        self.cleared = true;
    }
    fn check_errors(self: *@This()) Error!void {
        if (self.rejected) return error.UnexpectedFifo;
        if (!self.late_error or self.phase == .popped) if (self.fail) |err| return err;
    }
    fn pop(self: *@This()) u12 {
        std.debug.assert(self.phase == .started);
        self.phase = .popped;
        self.pops += 1;
        if (self.defer_return) {
            self.deferred = .queue;
            self.delay = 3;
        }
        return @intCast(self.starts);
    }
};

test "IADC defers start independently for queue disable, write sync and FIFO flush" {
    inline for (.{ .queue, .write, .sync_write, .flush, .data }) |deferred| {
        var model: Model = .{ .deferred = deferred };
        if (deferred == .queue) model.delay = 3;
        try std.testing.expectEqual(@as(u12, 1), try convert(&model, @as(u8, 2), Model.Limit{}));
        try std.testing.expectEqual(@as(u12, 2), try convert(&model, @as(u8, 0), Model.Limit{}));
        try std.testing.expectEqual(@as(u32, 2), model.pops);
        try std.testing.expect(!model.rejected);
    }
}

test "IADC prioritizes faults over FIFO data and checks again after the pop" {
    for ([_]Error{ error.Allocation, error.Polarity, error.Overflow }) |fault| {
        var model: Model = .{ .fail = fault };
        try std.testing.expectError(fault, convert(&model, @as(u8, 0), Model.Limit{}));
        try std.testing.expectEqual(@as(u32, 0), model.pops);
        model.late_error = true;
        try std.testing.expectError(fault, convert(&model, @as(u8, 0), Model.Limit{}));
        try std.testing.expectEqual(@as(u32, 1), model.pops);
    }
}

test "IADC recovery stops before flushing and leaves flags intact on timeout" {
    var model: Model = .{ .stall_stop = true, .deferred = .flush };
    try std.testing.expectError(error.Timeout, recover(&model, Model.Limit{}));
    try std.testing.expect(!model.cleared);
    model.stall_stop = false;
    try recover(&model, Model.Limit{});
    try std.testing.expect(model.cleared);
}

test "IADC waits for queue disable after the FIFO pop" {
    var model: Model = .{ .defer_return = true };
    try std.testing.expectEqual(@as(u12, 1), try convert(&model, @as(u8, 0), Model.Limit{}));
    try std.testing.expectEqual(@as(u32, 0), model.delay);
}

test "IADC configures before EN and records each synchronized write" {
    var model: Model = .{ .en = false, .deferred = .sync_write };
    configure(&model);
    try std.testing.expectEqual(@as(u12, 1), try convert(&model, @as(u8, 0), Model.Limit{}));
    try std.testing.expect(!model.rejected);
    try std.testing.expectEqualSlices(Model.Write, &.{
        .{ .register = .ctrl, .en = false, .syncbusy = false },
        .{ .register = .cfg, .en = false, .syncbusy = false },
        .{ .register = .enable, .en = false, .syncbusy = false },
        .{ .register = .single, .en = true, .syncbusy = false },
        .{ .register = .flush, .en = true, .syncbusy = false },
        .{ .register = .start, .en = true, .syncbusy = false },
    }, model.writes[0..model.writes_used]);
}

test "IADC recovery waits for pending SINGLE or CMD and skips STOP if sync stalls" {
    inline for (.{ Model.Register.single, Model.Register.start }) |prior| {
        var model: Model = .{ .syncbusy = true, .stuck_sync = true };
        model.writes[0] = .{ .register = prior, .en = true, .syncbusy = false };
        model.writes_used = 1;
        try std.testing.expectError(error.Timeout, recover(&model, Model.Limit{}));
        try std.testing.expectEqual(@as(usize, 1), model.writes_used);
        try std.testing.expect(!model.rejected and !model.cleared);
        model.stuck_sync = false;
        try recover(&model, Model.Limit{});
        try std.testing.expectEqualSlices(Model.Write, &.{
            .{ .register = .stop, .en = true, .syncbusy = false },
            .{ .register = .flush, .en = true, .syncbusy = false },
        }, model.writes[1..model.writes_used]);
        try std.testing.expect(!model.rejected and model.cleared);
    }
}

test "IADC refuses synchronized access when disabled" {
    var model: Model = .{ .en = false };
    try std.testing.expectError(error.Timeout, convert(&model, @as(u8, 0), Model.Limit{}));
    try std.testing.expectError(error.Timeout, recover(&model, Model.Limit{}));
    try std.testing.expectEqual(@as(usize, 0), model.writes_used);
}

test "IADC fallback leaves EN untouched while SYNCBUSY is stuck" {
    var model: Model = .{ .syncbusy = true, .stuck_sync = true };
    try std.testing.expectError(error.Timeout, disable(&model, Model.Limit{}));
    try std.testing.expectEqual(@as(usize, 0), model.writes_used);
    try std.testing.expect(model.en and !model.rejected);

    model.stuck_sync = false;
    try disable(&model, Model.Limit{});
    try std.testing.expectEqualSlices(Model.Write, &.{
        .{ .register = .disable, .en = true, .syncbusy = false },
    }, model.writes[0..model.writes_used]);
    try std.testing.expect(!model.en and !model.rejected);
}
