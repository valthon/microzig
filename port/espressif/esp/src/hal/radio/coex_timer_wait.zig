const std = @import("std");

/// A committed wait: block until scheduler tick `t0 + delay_ticks` (never when
/// null), where `t0` is the tick sampled with the native clock under the same
/// interrupt guard. `floor_us` is the earliest native instant that tick can begin.
pub const Wait = struct {
    delay_ticks: ?u32,
    floor_us: u64,
};

/// Round a wait for `key` up to a whole scheduler tick. `n0` is the native
/// clock read with the tick count, so the sampled tick began at or before `n0`,
/// and `key > n0`. The wait ends less than one tick before or after `key`; an
/// early end leaves less than one tick to `key`, so the next commit waits one
/// tick and ends after it.
pub fn round(key: ?u64, n0: u64, tick_hz: u32) Wait {
    const deadline = key orelse return .{ .delay_ticks = null, .floor_us = std.math.maxInt(u64) };
    std.debug.assert(deadline > n0);
    const scaled = (deadline - n0) *| tick_hz;
    const ticks: u32 = @intCast(std.math.clamp(scaled / 1_000_000 + @intFromBool(scaled % 1_000_000 != 0), 1, std.math.maxInt(u32)));
    return .{
        .delay_ticks = ticks,
        .floor_us = n0 +| (@as(u64, ticks - 1) * 1_000_000) / tick_hz,
    };
}

test "a committed key costs at most two wakes and dispatches less than one tick after it" {
    for ([_]u32{ 1000, 100, 300 }) |tick_hz| {
        const tick_us: u64 = 1_000_000 / tick_hz;
        // Tick k begins at k * 1e6 / tick_hz (floored to whole microseconds).
        const begin = struct {
            fn at(tick: u64, hz: u32) u64 {
                return tick * 1_000_000 / hz;
            }
        }.at;
        var phase: u64 = 0;
        while (phase < tick_us) : (phase += @max(1, tick_us / 37)) {
            var distance: u64 = 1;
            while (distance < 5 * tick_us) : (distance += @max(1, tick_us / 13)) {
                const t0: u64 = 7;
                var now = begin(t0, tick_hz) + phase;
                if (now >= begin(t0 + 1, tick_hz)) continue;
                const key = now + distance;
                var tick = t0;
                var wakes: usize = 0;
                while (now < key) {
                    const wait = round(key, now, tick_hz);
                    const wake_tick = tick + wait.delay_ticks.?;
                    // The committed tick never begins at or before its floor.
                    try std.testing.expect(begin(wake_tick, tick_hz) > wait.floor_us);
                    tick = wake_tick;
                    now = begin(wake_tick, tick_hz);
                    wakes += 1;
                }
                try std.testing.expect(wakes <= 2);
                try std.testing.expect(now - key < tick_us);
            }
        }
    }
}

test "high priority repeating 500 us timer lets a lower priority task run" {
    const Scheduler = struct {
        us_per_tick: u32,
        now_us: u64 = 0,
        worker_ready_us: u64 = 0,
        worker_runs: usize = 0,
        callback_runs: usize = 0,
        application_runs: usize = 0,

        // Dispatch the timer worker whenever ready. Only blocking it allows
        // the application to run. Advance the simulated clock independently.
        fn run(self: *@This()) void {
            var deadline: u64 = 500;
            var dispatched_in_generation = false;
            while (self.now_us < 10 * self.us_per_tick) : (self.now_us += 100) {
                if (self.worker_ready_us > self.now_us) {
                    self.application_runs += 1;
                    continue;
                }
                self.worker_runs += 1;
                // A wake starts a new generation.
                dispatched_in_generation = false;
                if (deadline <= self.now_us) {
                    self.callback_runs += 1;
                    dispatched_in_generation = true;
                    deadline = self.now_us + 500;
                }
                const tick = self.now_us / self.us_per_tick;
                if (deadline <= self.now_us and dispatched_in_generation) {
                    // Due again in the same generation: sleep one tick.
                    self.worker_ready_us = (tick + 1) * self.us_per_tick;
                } else {
                    const wait = round(deadline, self.now_us, 1_000_000 / self.us_per_tick);
                    self.worker_ready_us = (tick + wait.delay_ticks.?) * self.us_per_tick;
                }
            }
        }
    };
    for ([_]u32{ 1000, 10_000 }) |us_per_tick| {
        var scheduler: Scheduler = .{ .us_per_tick = us_per_tick };
        scheduler.run();
        try std.testing.expect(scheduler.callback_runs >= 9);
        try std.testing.expect(scheduler.application_runs > scheduler.worker_runs);
    }
}
