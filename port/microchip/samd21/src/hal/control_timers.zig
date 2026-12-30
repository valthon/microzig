//! Who has the timers for control applications (TCC0, TCC1 and TCC2), and the accesses that their drivers share. See
//! docs/design/samd21-pwm.md. "DS" is DS40001882L, "ER" DS80000760M.
const std = @import("std");
const microzig = @import("microzig");
const testing = std.testing;

pub const Timer = enum { tcc0, tcc1, tcc2 };

var claims: Claims = .{};

/// All of them or none. Runs in any context.
pub fn claim(comptime timers: []const Timer) error{Busy}!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try claims.take(timers);
}

/// Takes back one `claim`.
pub fn release(comptime timers: []const Timer) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    claims.give_back(timers);
}

pub const Claims = struct {
    taken: std.EnumSet(Timer) = .empty,

    pub fn take(self: *Claims, timers: []const Timer) error{Busy}!void {
        const wanted: std.EnumSet(Timer) = .initMany(timers);
        if (!self.taken.intersectWith(wanted).eql(.empty)) return error.Busy;
        self.taken.setUnion(wanted);
    }

    pub fn give_back(self: *Claims, timers: []const Timer) void {
        self.taken = self.taken.differenceWith(.initMany(timers));
    }
};

/// Far above the few clock periods of a synchronization (DS 14.3.1.8 for a TC, 14.3.2.7 for a TCC).
pub const synchronization_timeout_us = 1_000;

pub const all_bits = 0xffff_ffff;

/// Turns the timer off and resets it, all but `DBGCTRL`. `io` makes the time-outs, for the host tests.
pub fn reset(io: anytype, registers: anytype) error{Timeout}!void {
    const swrst = 1 << 0;
    const enable: u32 = 1 << 1;
    // After a standby the other bits can stay set until this reset (ER 1.16.7).
    try synchronize(io, registers, swrst | enable);
    // DS 31.6.2.2 wants it disabled first. The write that does it must not change the prescaler, which is protected until
    // the timer is off (DS 31.6.2.1): the chip answers with a HardFault.
    registers.CTRLA.write_raw(registers.CTRLA.raw & ~enable);
    try synchronize(io, registers, swrst | enable);
    registers.CTRLA.write_raw(swrst);
    try synchronize(io, registers, swrst | enable);
}

/// Waits until these bits of `SYNCBUSY` are 0.
pub fn synchronize(io: anytype, registers: anytype, busy: u32) error{Timeout}!void {
    // The usual case, and most of the time that a duty takes would go into the time-out.
    if (registers.SYNCBUSY.raw & busy == 0) return;
    var timeout = io.timeout(synchronization_timeout_us);
    var expired = false;
    while (registers.SYNCBUSY.raw & busy != 0) {
        if (expired) return error.Timeout;
        expired = timeout.expired();
    }
}

/// The two registers of a TCC that a reset uses. A write to `CTRLA` takes some looks at the clock to synchronize.
const Model = struct {
    const swrst = 1 << 0;
    const enable = 1 << 1;
    /// Of all other registers.
    const others = 0x7_fffc;
    /// `SWRST`, `ENABLE` and `RUNSTDBY`. The rest of `CTRLA` is protected while the timer is on.
    const unprotected: u32 = swrst | enable | 1 << 11;

    CTRLA: struct {
        raw: u32,

        fn timer(control: *@This()) *Model {
            return @alignCast(@fieldParentPtr("CTRLA", control));
        }

        pub fn write_raw(control: *@This(), value: u32) void {
            const self = control.timer();
            std.debug.assert(self.SYNCBUSY.raw & (swrst | enable) == 0);
            if (value & swrst != 0) {
                // DS 31.6.2.2.
                std.debug.assert(!self.is_enabled());
            } else if (self.is_enabled()) {
                // DS 31.6.2.1. The chip answers with a HardFault.
                std.debug.assert((value ^ control.raw) & ~unprotected == 0);
            }
            control.raw = value;
            self.resetting = value & swrst != 0;
            self.SYNCBUSY.raw |= value & swrst | enable;
            self.looks = 3;
        }
    } = .{ .raw = enable },
    SYNCBUSY: struct { raw: u32 } = .{ .raw = 0 },
    resetting: bool = false,
    looks: u32 = 0,
    resets: u32 = 0,
    /// A bit that never clears.
    stuck: u32 = 0,

    fn is_enabled(self: *const Model) bool {
        return self.CTRLA.raw & enable != 0;
    }

    pub fn timeout(self: *Model, us: u32) Timeout {
        return .{ .timer = self, .left = us };
    }

    const Timeout = struct {
        timer: *Model,
        left: u32,

        pub fn expired(self: *Timeout) bool {
            self.left -= 1;
            const timer = self.timer;
            timer.looks -|= 1;
            if (timer.looks == 0) {
                if (timer.resetting) {
                    timer.resetting = false;
                    timer.CTRLA.raw = 0;
                    timer.resets += 1;
                    timer.SYNCBUSY.raw = 0;
                }
                timer.SYNCBUSY.raw = timer.SYNCBUSY.raw & ~@as(u32, enable) | timer.stuck;
            }
            return self.left == 0;
        }
    };
};

test "a control timer whose synchronization bits stick after a standby can be reset" {
    // ER 1.16.7: until the reset.
    for ([_]u32{ 0, 1 << 2, 1 << 7, Model.others }) |sticking| {
        var timer: Model = .{ .SYNCBUSY = .{ .raw = sticking } };
        try reset(&timer, &timer);
        try testing.expectEqual(1, timer.resets);
        try testing.expectEqual(0, timer.SYNCBUSY.raw);
    }
    // These two bits belong to the reset itself.
    for ([_]u32{ Model.swrst, Model.enable }) |bit| {
        var timer: Model = .{ .SYNCBUSY = .{ .raw = bit }, .stuck = bit };
        try testing.expectError(error.Timeout, reset(&timer, &timer));
        try testing.expectEqual(0, timer.resets);
    }
}

test "a control timer that runs with any prescaler can be reset" {
    for (0..8) |prescaler| {
        const control: u32 = @intCast(prescaler << 8);
        for ([_]u32{ control, control | Model.enable, control | Model.enable | 1 << 11 }) |left| {
            var timer: Model = .{ .CTRLA = .{ .raw = left } };
            try reset(&timer, &timer);
            try testing.expectEqual(1, timer.resets);
            try testing.expectEqual(0, timer.CTRLA.raw);
        }
    }
}

test "a claim gets all of its timers or none" {
    var self: Claims = .{};
    try self.take(&.{.tcc1});
    try testing.expectError(error.Busy, self.take(&.{ .tcc0, .tcc1 }));
    try self.take(&.{.tcc0});
    try testing.expectError(error.Busy, self.take(&.{.tcc0}));
    self.give_back(&.{.tcc1});
    try testing.expectError(error.Busy, self.take(&.{ .tcc0, .tcc1 }));
    self.give_back(&.{.tcc0});
    try self.take(&.{ .tcc0, .tcc1 });
    try self.take(&.{.tcc2});
    self.give_back(&.{ .tcc0, .tcc1 });
    try testing.expect(self.taken.eql(.initOne(.tcc2)));
}
