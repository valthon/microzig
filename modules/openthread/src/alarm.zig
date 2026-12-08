const c = @import("c");
const owner = @import("owner.zig");

const Kind = enum(u1) {
    milli,
    micro,

    fn tick_us(kind: Kind) u64 {
        return switch (kind) {
            .milli => 1000,
            .micro => 1,
        };
    }

    fn now(kind: Kind, us: u64) u32 {
        return @truncate(us / kind.tick_us());
    }
};

pub fn process(node: *owner.Owner, instance: *c.otInstance) void {
    inline for (.{ Kind.milli, Kind.micro }) |kind| {
        const index = @backingInt(kind);
        if (node.alarms[index]) |alarm| {
            if (alarm.remaining(kind.now(node.now_us())) == 0) {
                node.alarms[index] = null;
                switch (kind) {
                    .milli => c.otPlatAlarmMilliFired(instance),
                    .micro => c.otPlatAlarmMicroFired(instance),
                }
            }
        }
    }
}

pub fn next_deadline(node: *const owner.Owner, now: u64) ?u64 {
    var earliest: ?u64 = null;
    inline for (.{ Kind.milli, Kind.micro }) |kind| {
        if (node.alarms[@backingInt(kind)]) |alarm| {
            const tick = kind.tick_us();
            const remaining = alarm.remaining(kind.now(now));
            const deadline = if (remaining == 0) now else (now - now % tick) +| (@as(u64, remaining) * tick);
            earliest = @min(earliest orelse deadline, deadline);
        }
    }
    return earliest;
}

export fn otPlatAlarmMilliGetNow() u32 {
    return Kind.milli.now(owner.current().now_us());
}

export fn otPlatAlarmMicroGetNow() u32 {
    return Kind.micro.now(owner.current().now_us());
}

export fn otPlatAlarmMilliStartAt(instance: *c.otInstance, start: u32, duration: u32) void {
    owner.from(instance).alarms[@backingInt(Kind.milli)] = .{ .start = start, .duration = duration };
}

export fn otPlatAlarmMicroStartAt(instance: *c.otInstance, start: u32, duration: u32) void {
    owner.from(instance).alarms[@backingInt(Kind.micro)] = .{ .start = start, .duration = duration };
}

export fn otPlatAlarmMilliStop(instance: *c.otInstance) void {
    owner.from(instance).alarms[@backingInt(Kind.milli)] = null;
}

export fn otPlatAlarmMicroStop(instance: *c.otInstance) void {
    owner.from(instance).alarms[@backingInt(Kind.micro)] = null;
}
