//! Pause admission handoffs shared by the target and the host fixture.
const std = @import("std");
const episode = @import("association_episode.zig");
const sleep_status = @import("coex_sleep_status.zig");

pub inline fn service_alarm_locked(current: *episode.State, failed: *bool, key: episode.Deadline, now: ?u64, comptime hooks: type) bool {
    const at = now orelse {
        failed.* = failed.* or current.held();
        hooks.signal();
        return true;
    };
    const previous = current.status.phase;
    if (!current.alarm(key, at)) return false;
    if (published_unclaimed_expiry(current, previous)) {
        if (hooks.incumbent_locked()) |handle| handle.pause_notify_locked();
    }
    hooks.signal();
    return true;
}

inline fn published_unclaimed_expiry(current: *const episode.State, previous: episode.Phase) bool {
    return previous == .available and current.status.phase == .expired;
}

pub fn claim_locked(current: *episode.State, now: u64, eligible: bool, mac: anytype) bool {
    const previous = current.status.phase;
    const claimed = current.claim(now, eligible, eligible and mac.?.pause_idle_locked());
    if (published_unclaimed_expiry(current, previous)) {
        if (mac) |handle| handle.pause_notify_locked();
    }
    return claimed;
}

pub inline fn publish_fault_locked(current: *episode.State, now: u64, handle: anytype, comptime hooks: type) void {
    current.fault(now);
    // Close the alarm before notifying. RF cleanup remains task work.
    hooks.disarm();
    handle.pause_notify_locked();
    hooks.signal();
}

pub fn WorkerWork(comptime Handle: type) type {
    return union(enum) { stop, idle, cleanup: *Handle, status: sleep_status.Target };
}

/// Select cleanup with interrupts masked. Keep the pin through the RF
/// handoff, then publish cleanup completion under the mask again.
pub fn worker_step(comptime worker: type) bool {
    const work = blk: {
        const cs = worker.enter();
        defer cs.leave();
        break :blk worker.next_locked();
    };
    switch (work) {
        .stop => return false,
        .idle => {},
        .cleanup => |handle| {
            handle.pause_cleanup_rf();
            const cs = worker.enter();
            defer cs.leave();
            worker.cleaned_locked(handle);
        },
        .status => |target| worker.change_status(target),
    }
    return true;
}

pub fn complete_cleanup_locked(current: *episode.State, pin: anytype, handle: anytype) void {
    current.status.phase = .available;
    pin.* = null;
    handle.pause_notify_locked();
}

// The host runs the production alarm, claim and worker handoffs. This
// fixture substitutes only the interrupt mask, hardware and RTOS hooks.
const TestWiring = struct {
    var current: episode.State = .{};
    var client: Client = .{};
    var pin: ?*Client = null;
    var masked = false;
    var failed = false;
    var disarmed = false;
    var signals: usize = 0;
    var now: u64 = 0;
    var work: enum { claim, fault } = .claim;

    const Client = struct {
        hook: ?*const fn (*Client) void = null,
        notices: [2]episode.Status = undefined,
        count: usize = 0,
        cleaned: bool = false,

        fn pause_idle_locked(_: *const Client) bool {
            std.debug.assert(masked);
            return false;
        }

        fn pause_notify_locked(self: *Client) void {
            std.debug.assert(masked);
            if (self.hook) |call| call(self);
        }

        fn pause_cleanup_rf(self: *Client) void {
            std.debug.assert(!masked and pin == self and current.status.phase == .fault_cleanup);
            std.debug.assert(disarmed and signals == 1 and self.count == 1);
            self.cleaned = true;
        }

        fn read_notice(self: *Client) void {
            self.notices[self.count] = current.status;
            self.count += 1;
        }
    };

    fn init() void {
        current = .{};
        client = .{ .hook = Client.read_notice };
        pin = null;
        masked = false;
        failed = false;
        disarmed = false;
        signals = 0;
        now = 0;
        work = .claim;
        current.install();
        current.set(10);
    }

    fn incumbent_locked() ?*Client {
        std.debug.assert(masked);
        return &client;
    }

    fn signal() void {
        std.debug.assert(masked);
        signals += 1;
    }

    fn disarm() void {
        std.debug.assert(masked);
        disarmed = true;
    }

    const Guard = struct {
        fn leave(_: Guard) void {
            std.debug.assert(masked);
            masked = false;
        }
    };

    fn enter() Guard {
        std.debug.assert(!masked);
        masked = true;
        return .{};
    }

    fn run_alarm(key: episode.Deadline, at: u64) bool {
        const guard = enter();
        defer guard.leave();
        return service_alarm_locked(&current, &failed, key, at, TestWiring);
    }

    fn next_locked() WorkerWork(Client) {
        std.debug.assert(masked);
        switch (work) {
            .claim => {
                // The installed MAC is disabled and cannot take a claim.
                std.debug.assert(!claim_locked(&current, now, false, incumbent_locked()));
                return .idle;
            },
            .fault => {
                publish_fault_locked(&current, now, pin.?, TestWiring);
                return .{ .cleanup = pin.? };
            },
        }
    }

    fn change_status(_: sleep_status.Target) void {
        unreachable;
    }

    fn cleaned_locked(handle: *Client) void {
        std.debug.assert(masked and handle.cleaned and pin == handle);
        complete_cleanup_locked(&current, &pin, handle);
    }
};

test "association alarm wakes an already registered disabled MAC client once for unclaimed expiry" {
    const t = std.testing;
    const fixture = TestWiring;
    fixture.init();
    const key = fixture.current.next_deadline().?;
    try t.expect(!fixture.run_alarm(key, key.at_us - 1));
    try t.expectEqual(@as(usize, 0), fixture.client.count);
    try t.expect(fixture.run_alarm(key, key.at_us + 5));
    try t.expectEqual(@as(usize, 1), fixture.signals);
    try t.expectEqual(@as(usize, 1), fixture.client.count);
    try t.expectEqual(episode.Phase.expired, fixture.client.notices[0].phase);
    try t.expectEqual(episode.Release{
        .sequence = key.episode.sequence,
        .outcome = .expired,
        .at_us = key.at_us + 5,
    }, fixture.client.notices[0].last_release.?);
    fixture.now = key.at_us + 1_000;
    try t.expect(fixture.run_alarm(key, fixture.now));
    try t.expect(worker_step(fixture));
    try t.expectEqual(@as(usize, 1), fixture.client.count);
}

test "association worker wakes an already registered disabled MAC client once for unclaimed expiry" {
    const t = std.testing;
    const fixture = TestWiring;
    fixture.init();
    const key = fixture.current.next_deadline().?;
    fixture.now = key.at_us - 1;
    try t.expect(worker_step(fixture));
    try t.expectEqual(@as(usize, 0), fixture.client.count);
    fixture.now = key.at_us + 7;
    try t.expect(worker_step(fixture));
    try t.expectEqual(@as(usize, 1), fixture.client.count);
    try t.expectEqual(episode.Release{
        .sequence = key.episode.sequence,
        .outcome = .expired,
        .at_us = fixture.now,
    }, fixture.client.notices[0].last_release.?);
    try t.expect(fixture.run_alarm(key, fixture.now + 1));
    try t.expectEqual(@as(usize, 1), fixture.client.count);
}

test "association fault publishes before the worker releases RF outside the mask" {
    const t = std.testing;
    const fixture = TestWiring;
    fixture.init();
    try t.expect(fixture.current.claim(11, true, false));
    fixture.current.quiet(12);
    fixture.pin = &fixture.client;
    fixture.now = 13;
    fixture.work = .fault;
    try t.expect(worker_step(fixture));
    try t.expect(fixture.client.cleaned and fixture.pin == null and !fixture.masked);
    try t.expectEqual(@as(usize, 2), fixture.client.count);
    try t.expectEqual(episode.Phase.fault_cleanup, fixture.client.notices[0].phase);
    try t.expectEqual(episode.Outcome.fault, fixture.client.notices[0].last_release.?.outcome);
    try t.expectEqual(episode.Phase.available, fixture.client.notices[1].phase);
    try t.expectEqual(fixture.client.notices[0].last_release, fixture.client.notices[1].last_release);
}
