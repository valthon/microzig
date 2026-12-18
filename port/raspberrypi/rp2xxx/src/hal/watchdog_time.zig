pub fn remaining_from_load(load_us: u24, elapsed_us: u64) u24 {
    return @intCast(load_us -| elapsed_us);
}

pub const RunTime = struct {
    loaded_us: u24 = 0,
    elapsed_us: u64 = 0,
    started_at: ?u64 = null,
    timer_stamp: ?u32 = null,

    pub fn timer_unchanged(self: RunTime, stamp: ?u32) bool {
        return stamp != null and self.timer_stamp == stamp;
    }

    pub fn elapsed(self: RunTime, now: u64) u64 {
        return self.elapsed_us +| if (self.started_at) |start| now -% start else 0;
    }

    pub fn remaining_us(self: RunTime, now: u64) u24 {
        return remaining_from_load(self.loaded_us, self.elapsed(now));
    }

    pub fn pause(self: *RunTime, now: u64) void {
        self.elapsed_us = self.elapsed(now);
        self.started_at = null;
    }
};

test "watchdog remaining from load and elapsed" {
    const testing = @import("std").testing;
    try testing.expectEqual(500, remaining_from_load(500, 0));
    try testing.expectEqual(1, remaining_from_load(500, 499));
    try testing.expectEqual(0, remaining_from_load(500, 500));
    try testing.expectEqual(0, remaining_from_load(500, 1 << 32));
}

test "watchdog remaining across disable" {
    const testing = @import("std").testing;
    var time: RunTime = .{ .started_at = 100 };
    time.pause(200);
    time.pause(700);
    try testing.expectEqual(400, remaining_from_load(500, time.elapsed(1000)));
    time.started_at = 1000;
    try testing.expectEqual(300, remaining_from_load(500, time.elapsed(1100)));
}

test "watchdog remaining across timer write" {
    const testing = @import("std").testing;
    var time: RunTime = .{ .timer_stamp = 4 };
    try testing.expect(time.timer_unchanged(4));
    try testing.expect(!time.timer_unchanged(null));
    try testing.expect(!time.timer_unchanged(6));
    time = .{ .timer_stamp = 6 };
    try testing.expect(time.timer_unchanged(6));
}
