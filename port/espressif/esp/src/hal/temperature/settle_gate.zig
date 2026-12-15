//! Settle wait for a sensor whose configuration another lock holder can change.
//! The wait runs with the lock released, so a holder with a deadline never waits
//! behind it, and a sample is taken under the lock only once the newest
//! configuration has settled.
const std = @import("std");

/// Microseconds still to wait at `now_us` before a sample follows a settled
/// configuration made at `configured_at_us`. Both times are whole microseconds
/// rounded down, so the configuration may have happened up to 1 µs later than
/// recorded; one extra microsecond makes the real elapsed time at least
/// `settle_us`.
pub fn remaining_us(settle_us: u64, configured_at_us: u64, now_us: u64) u64 {
    return (settle_us + 1) -| (now_us -| configured_at_us);
}

/// `Env` provides, as declarations:
/// - `settle_us: u64`;
/// - `lock()` and `unlock()` for the lock that serializes configuration and samples;
/// - `prepare_locked()`, which restores the configuration if it is invalid;
/// - `configured_at_locked() u64`, the time of the last configuration;
/// - `now_us() u64`, `sleep_us(u64)` and `sample_locked() Env.Sample`.
pub fn sample_after_settle(comptime Env: type) Env.Sample {
    while (true) {
        const wait = blk: {
            Env.lock();
            defer Env.unlock();
            Env.prepare_locked();
            const wait = remaining_us(Env.settle_us, Env.configured_at_locked(), Env.now_us());
            if (wait == 0) return Env.sample_locked();
            break :blk wait;
        };
        // A configuration made during this wait moves the settle point; the
        // next pass waits for it.
        Env.sleep_us(wait);
    }
}

test "remaining settle time covers the microsecond floor of both clock reads" {
    try std.testing.expectEqual(@as(u64, 10_001), remaining_us(10_000, 500, 500));
    try std.testing.expectEqual(@as(u64, 1), remaining_us(10_000, 500, 10_500));
    try std.testing.expectEqual(@as(u64, 0), remaining_us(10_000, 500, 10_501));
    try std.testing.expectEqual(@as(u64, 0), remaining_us(10_000, 0, std.math.maxInt(u64)));
}

const TestEnv = struct {
    const settle_us: u64 = 10_000;
    const Sample = u64;

    var locked = false;
    var now: u64 = 0;
    var configured_at: u64 = 0;
    var dirty = false;
    var sleeps: u32 = 0;
    var reconfigure_during_sleep: u32 = 0;
    var slept_locked = false;

    fn reset() void {
        locked = false;
        now = 0;
        configured_at = 0;
        dirty = false;
        sleeps = 0;
        reconfigure_during_sleep = 0;
        slept_locked = false;
    }

    fn lock() void {
        std.debug.assert(!locked);
        locked = true;
    }

    fn unlock() void {
        std.debug.assert(locked);
        locked = false;
    }

    fn prepare_locked() void {
        std.debug.assert(locked);
        if (dirty) {
            configured_at = now;
            dirty = false;
        }
    }

    fn configured_at_locked() u64 {
        std.debug.assert(locked);
        return configured_at;
    }

    fn now_us() u64 {
        return now;
    }

    fn sleep_us(us: u64) void {
        if (locked) slept_locked = true;
        sleeps += 1;
        now += us;
        // Another lock holder (PHY tracking) reconfigures the sensor while
        // this caller waits.
        if (reconfigure_during_sleep != 0) {
            reconfigure_during_sleep -= 1;
            configured_at = now - 3;
        }
    }

    fn sample_locked() Sample {
        std.debug.assert(locked);
        return now - configured_at;
    }
};

test "settle wait releases the lock and samples only a settled configuration" {
    TestEnv.reset();
    defer TestEnv.reset();
    TestEnv.now = 50;
    TestEnv.dirty = true;
    // Two reconfigurations land during the waits; each restarts the settle time.
    TestEnv.reconfigure_during_sleep = 2;
    const settled_for = sample_after_settle(TestEnv);
    try std.testing.expect(!TestEnv.slept_locked);
    try std.testing.expect(!TestEnv.locked);
    try std.testing.expectEqual(@as(u32, 3), TestEnv.sleeps);
    try std.testing.expect(settled_for > TestEnv.settle_us);
}

test "settled configuration samples without waiting" {
    TestEnv.reset();
    defer TestEnv.reset();
    TestEnv.now = 2_000_000;
    TestEnv.configured_at = 1_000_000;
    _ = sample_after_settle(TestEnv);
    try std.testing.expectEqual(@as(u32, 0), TestEnv.sleeps);
    try std.testing.expect(!TestEnv.locked);
}
