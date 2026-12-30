//! When a sleeping 802.15.4 MAC gives its share of the scheme to Wi-Fi: the
//! decisions of docs/design/esp-ieee802154-coex.md, "Status during Sleep".
//! The interrupt mask serializes all calls.
const std = @import("std");

pub const Activity = enum { off, asleep, awake };
pub const Target = enum { none, held, released };

pub const Next = union(enum) {
    /// Nothing until the next wake.
    idle,
    /// Look again in this many microseconds, never zero.
    wait: u64,
    /// The status that the vendor call has to give.
    change: Target,
};

/// The states of Wi-Fi in which a set of another protocol's status restarts the scheme's phases
/// (`coex_schm_status_bit_set` in libcoexist): a scan and connecting, which end by themselves, and
/// a connectionless module such as ESP-NOW without a station connection, which may never end.
const wifi_transient = 0x1 | 0x2;
const wifi_connectionless = 0x40;
/// How long a Sleep beside a connectionless module is at least before it releases the status.
const connectionless_sleep_us = 1_000_000;
/// Wi-Fi clears all of its bits and then sets one, also when nothing changes.
const wifi_settle_us = 1_000;

pub const State = struct {
    /// The status in the arbiter, or the one that the call in progress gives it.
    target: Target = .none,
    activity: Activity = .off,
    /// Null when the clock could not be read: that Sleep keeps the status.
    asleep_since_us: ?u64 = null,
    wifi: enum { other, transient, connectionless } = .other,
    /// When its last clear counts as the end of that.
    wifi_settled_us: u64 = 0,

    /// Note what the MAC does now. Returns whether the admission task has to look at it.
    pub inline fn record(self: *State, activity: Activity, comptime clock: fn () ?u64) bool {
        if (activity == self.activity) return false;
        self.activity = activity;
        switch (activity) {
            .off => return false,
            .asleep => {
                self.asleep_since_us = clock();
                return self.target != .none;
            },
            .awake => return self.target == .released,
        }
    }

    /// Note a change of the scheme's status bits by Wi-Fi. Returns as `record`.
    pub inline fn record_wifi(self: *State, set: bool, kind: u32, mask: u32, comptime clock: fn () ?u64) bool {
        if (kind != 0 or mask & (wifi_transient | wifi_connectionless) == 0) return false;
        if (set) {
            self.wifi = if (mask & wifi_transient != 0) .transient else .connectionless;
            return false;
        }
        if (self.wifi == .other) return false;
        // Without the time of the clear, the status stays until the next one.
        self.wifi_settled_us = (clock() orelse return false) + wifi_settle_us;
        self.wifi = .other;
        return self.target == .held;
    }

    /// Wi-Fi is gone, and with it its status.
    pub fn retire_wifi(self: *State) void {
        self.wifi = .other;
        self.wifi_settled_us = 0;
    }

    pub fn next(self: *const State, now_us: ?u64, delay_us: u32) Next {
        switch (self.activity) {
            .off => return .idle,
            .awake => return if (self.target == .released) .{ .change = .held } else .idle,
            .asleep => {
                // Else each wake would restart the phases, and 802.15.4's would never come.
                if (self.target != .held or self.wifi == .transient) return .idle;
                const since = self.asleep_since_us orelse return .idle;
                const now = now_us orelse return .idle;
                const least_us: u32 = if (self.wifi == .connectionless) connectionless_sleep_us else 0;
                const due = @max(since + @max(delay_us, least_us), self.wifi_settled_us);
                return if (now < due) .{ .wait = due - now } else .{ .change = .released };
            },
        }
    }
};

const TestClock = struct {
    var us: ?u64 = 0;

    fn now() ?u64 {
        return us;
    }
};

test "a MAC keeps its status until it has slept for the delay" {
    const t = std.testing;
    for ([_]u32{ 0, 1, 10_000, std.math.maxInt(u32) }) |delay| {
        var state: State = .{ .target = .held };
        TestClock.us = 500;
        try t.expect(!state.record(.awake, TestClock.now));
        try t.expectEqual(Next.idle, state.next(500, delay));
        try t.expect(state.record(.asleep, TestClock.now));
        if (delay != 0) {
            try t.expectEqual(Next{ .wait = delay }, state.next(500, delay));
            try t.expectEqual(Next{ .wait = 1 }, state.next(499 + @as(u64, delay), delay));
        }
        try t.expectEqual(Next{ .change = .released }, state.next(500 + @as(u64, delay), delay));
    }
}

test "a MAC that is off never changes the status" {
    const t = std.testing;
    for ([_]Target{ .none, .held, .released }) |target| {
        var state: State = .{ .target = target, .activity = .awake };
        TestClock.us = 0;
        try t.expect(!state.record(.off, TestClock.now));
        try t.expectEqual(Next.idle, state.next(1_000_000, 0));
    }
}

test "without an enrollment nothing changes the status" {
    const t = std.testing;
    var state: State = .{};
    TestClock.us = 0;
    for ([_]Activity{ .asleep, .awake, .asleep }) |activity| {
        try t.expect(!state.record(activity, TestClock.now));
        try t.expectEqual(Next.idle, state.next(1_000_000, 0));
    }
}

test "a failed clock read keeps the status, and restoring needs no clock" {
    const t = std.testing;
    var state: State = .{ .target = .held, .activity = .awake };
    TestClock.us = null;
    try t.expect(state.record(.asleep, TestClock.now));
    try t.expectEqual(Next.idle, state.next(1_000_000, 0));
    TestClock.us = 0;
    _ = state.record(.awake, TestClock.now);
    _ = state.record(.asleep, TestClock.now);
    try t.expectEqual(Next.idle, state.next(null, 0));
    state.target = .released;
    try t.expect(state.record(.awake, TestClock.now));
    try t.expectEqual(Next{ .change = .held }, state.next(null, 0));
}

test "a MAC keeps its status while Wi-Fi scans or connects" {
    const t = std.testing;
    for ([_]u32{ 0x1, 0x2 }) |phased| {
        var state: State = .{ .target = .held, .activity = .awake };
        TestClock.us = 0;
        try t.expect(!state.record_wifi(true, 0, phased, TestClock.now));
        _ = state.record(.asleep, TestClock.now);
        try t.expectEqual(Next.idle, state.next(1_000_000, 0));
        // The library clears all its bits and sets the next one.
        TestClock.us = 2_000_000;
        try t.expect(state.record_wifi(false, 0, 0xffff, TestClock.now));
        try t.expectEqual(Next{ .wait = wifi_settle_us }, state.next(2_000_000, 0));
        try t.expect(!state.record_wifi(true, 0, phased, TestClock.now));
        try t.expectEqual(Next.idle, state.next(3_000_000, 0));
        TestClock.us = null;
        try t.expect(!state.record_wifi(false, 0, 0xffff, TestClock.now));
        try t.expectEqual(Next.idle, state.next(3_000_000, 0));
        TestClock.us = 2_000_000;
        _ = state.record_wifi(false, 0, 0xffff, TestClock.now);
        _ = state.record_wifi(true, 0, 0x4, TestClock.now);
        try t.expectEqual(Next{ .change = .released }, state.next(3_000_000, 0));
        // A wake in a scan still sets it.
        state.target = .released;
        _ = state.record_wifi(true, 0, phased, TestClock.now);
        try t.expect(state.record(.awake, TestClock.now));
        try t.expectEqual(Next{ .change = .held }, state.next(3_000_000, 0));
    }
}

test "beside ESP-NOW only a long Sleep gives the status up" {
    const t = std.testing;
    var state: State = .{ .target = .held, .activity = .asleep, .asleep_since_us = 0 };
    TestClock.us = 0;
    _ = state.record_wifi(false, 0, 0xffff, TestClock.now);
    _ = state.record_wifi(true, 0, 0x40, TestClock.now);
    try t.expectEqual(Next{ .wait = 990_000 }, state.next(10_000, 10_000));
    try t.expectEqual(Next{ .change = .released }, state.next(1_000_000, 10_000));
    try t.expectEqual(Next{ .wait = 1_000_000 }, state.next(1_000_000, 2_000_000));
    // The station connects.
    try t.expect(state.record_wifi(false, 0, 0xffff, TestClock.now));
    _ = state.record_wifi(true, 0, 0x4, TestClock.now);
    try t.expectEqual(Next{ .change = .released }, state.next(10_000, 10_000));
}

test "only Wi-Fi's own phased states keep the status" {
    const t = std.testing;
    for ([_][2]u32{ .{ 0, 0x4 }, .{ 1, 0x1 }, .{ 4, 0x1 } }) |status| {
        var state: State = .{ .target = .held, .activity = .asleep, .asleep_since_us = 0 };
        TestClock.us = 0;
        _ = state.record_wifi(true, status[0], status[1], TestClock.now);
        try t.expectEqual(Next{ .change = .released }, state.next(1_000_000, 0));
    }
}
