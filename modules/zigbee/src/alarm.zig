const std = @import("std");
const Clock = @import("drivers").base.ClockDevice;

pub const Alarms = struct {
    clock: Clock,
    targets: [2]?u32 = .{ null, null },

    const kinds = [_]Kind{ .micro, .milli };

    pub const Kind = enum(u1) {
        milli,
        micro,

        fn unit(kind: Kind) u64 {
            return switch (kind) {
                .milli => 1000,
                .micro => 1,
            };
        }
    };

    pub fn now_us(self: *const Alarms) u64 {
        return self.clock.get_time_since_boot().to_us();
    }

    pub fn now(self: *const Alarms, kind: Kind) u32 {
        return @truncate(self.now_us() / kind.unit());
    }

    pub fn start(self: *Alarms, kind: Kind, t0: u32, dt: u32) void {
        self.targets[@backingInt(kind)] = t0 +% dt;
    }

    pub fn stop(self: *Alarms, kind: Kind) void {
        self.targets[@backingInt(kind)] = null;
    }

    fn elapsed_since_target(tick: u32, target: u32) i32 {
        // The ESP-IDF adapter tests the sign of this wrapped difference.
        return @bitCast(tick -% target);
    }

    pub fn process(self: *Alarms, context: anytype, comptime fired: fn (@TypeOf(context), Kind) void) void {
        for (kinds) |kind| {
            const target = self.targets[@backingInt(kind)] orelse continue;
            if (elapsed_since_target(self.now(kind), target) < 0) continue;
            self.stop(kind);
            fired(context, kind);
        }
    }

    pub fn next_deadline(self: *const Alarms) ?u64 {
        const time = self.now_us();
        var earliest: ?u64 = null;
        for (kinds) |kind| {
            const target = self.targets[@backingInt(kind)] orelse continue;
            const unit = kind.unit();
            const elapsed = elapsed_since_target(@truncate(time / unit), target);
            if (elapsed >= 0) return time;
            // Widen before negation so exactly half a cycle stays in the future.
            const remaining: u64 = @intCast(-@as(i64, elapsed));
            const deadline = time - time % unit +| (remaining * unit);
            earliest = @min(earliest orelse deadline, deadline);
        }
        return earliest;
    }
};

test "alarm follows the ESP-IDF signed target comparison" {
    const wrap: u64 = 1 << 32;
    const half = wrap / 2;
    const cases = [_]struct {
        start_tick: ?u64 = null,
        now_tick: u64,
        reference: u32,
        delay: u32,
        due_tick: u64,
    }{
        .{ .now_tick = 100, .reference = 110, .delay = 20, .due_tick = 130 },
        .{ .now_tick = 100, .reference = 90, .delay = 20, .due_tick = 110 },
        .{ .now_tick = 100, .reference = 90, .delay = 5, .due_tick = 100 },
        .{ .now_tick = wrap - 5, .reference = 2, .delay = 3, .due_tick = wrap + 5 },
        .{ .now_tick = wrap + 5, .reference = 0xffff_fffc, .delay = 10, .due_tick = wrap + 6 },
        .{ .now_tick = 100, .reference = 110, .delay = 0x7fff_ffff, .due_tick = 100 },
        .{ .now_tick = 100, .reference = 101, .delay = 0x7fff_ffff, .due_tick = 100 + half },
        .{ .now_tick = 3_600_000_000, .reference = 1_400_000_000, .delay = 20, .due_tick = wrap + 1_400_000_020 },
        .{ .start_tick = 90, .now_tick = 100 + half, .reference = 90, .delay = 10, .due_tick = wrap + 100 },
    };
    const record = struct {
        fn fired(count: *usize, _: Alarms.Kind) void {
            count.* += 1;
        }
    }.fired;
    for (Alarms.kinds) |kind| {
        const unit = kind.unit();
        for (cases) |case| {
            var clock: Clock.TestDevice = .init();
            var alarms: Alarms = .{ .clock = clock.clock_device() };
            var count: usize = 0;
            const now_us = case.now_tick * unit + unit - 1;
            const due_us = @max(now_us, case.due_tick * unit);
            clock.set_time((case.start_tick orelse case.now_tick) * unit + unit - 1);
            alarms.start(kind, case.reference, case.delay);
            clock.set_time(now_us);
            try std.testing.expectEqual(@as(?u64, due_us), alarms.next_deadline());
            if (now_us < due_us) {
                alarms.process(&count, record);
                clock.set_time(due_us - 1);
                alarms.process(&count, record);
                try std.testing.expectEqual(@as(usize, 0), count);
            }
            clock.set_time(due_us);
            alarms.process(&count, record);
            alarms.process(&count, record);
            try std.testing.expectEqual(@as(usize, 1), count);
            try std.testing.expectEqual(null, alarms.next_deadline());
        }
    }
}

test "microsecond alarm callback can cancel a due millisecond alarm" {
    const Fixture = struct {
        alarms: Alarms,
        count: usize = 0,

        fn fired(self: *@This(), kind: Alarms.Kind) void {
            self.count += 1;
            if (kind == .micro) self.alarms.stop(.milli);
        }
    };
    var clock: Clock.TestDevice = .init();
    var fixture: Fixture = .{ .alarms = .{ .clock = clock.clock_device() } };
    fixture.alarms.start(.milli, 0, 0);
    fixture.alarms.start(.micro, 0, 0);
    fixture.alarms.process(&fixture, Fixture.fired);
    try std.testing.expectEqual(@as(usize, 1), fixture.count);
    try std.testing.expectEqual(null, fixture.alarms.next_deadline());
}

test "alarms wrap, clear before callback and allow rearm" {
    const Fixture = struct {
        alarms: Alarms,
        count: usize = 0,

        fn fired(self: *@This(), kind: Alarms.Kind) void {
            self.count += 1;
            if (self.count == 1) self.alarms.start(kind, self.alarms.now(kind), 4);
        }
    };
    for (Alarms.kinds) |kind| {
        var clock: Clock.TestDevice = .init();
        var fixture: Fixture = .{ .alarms = .{ .clock = clock.clock_device() } };
        const unit = kind.unit();
        clock.set_time(@as(u64, 0xffff_fffe) * unit);
        fixture.alarms.start(kind, fixture.alarms.now(kind), 3);
        const first = (@as(u64, 1) << 32) * unit + unit;
        try std.testing.expectEqual(first, fixture.alarms.next_deadline().?);
        clock.elapse_time(2 * unit);
        fixture.alarms.process(&fixture, Fixture.fired);
        try std.testing.expectEqual(@as(usize, 0), fixture.count);
        clock.elapse_time(unit);
        fixture.alarms.process(&fixture, Fixture.fired);
        try std.testing.expectEqual(first + 4 * unit, fixture.alarms.next_deadline().?);
        clock.elapse_time(4 * unit);
        fixture.alarms.process(&fixture, Fixture.fired);
        fixture.alarms.process(&fixture, Fixture.fired);
        try std.testing.expectEqual(@as(usize, 2), fixture.count);
        try std.testing.expect(fixture.alarms.next_deadline() == null);
    }
}
