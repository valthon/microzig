//! ESP-IDF v6.1.1 esp_phy/src/phy_common.c runs the BT/802.15.4
//! temperature, RFPLL and TX-power update from its periodic timer task.
const std = @import("std");
const rtos = @import("../../rtos.zig");
const time = @import("../../time.zig");
const period_us = @import("../phy_modems.zig").track_period_us;

extern fn phy_param_track_tot(wifi: bool, bt_154: bool) void;

pub const Tracker = struct {
    mutex: rtos.Mutex = .{},
    changed: rtos.Semaphore = .init(0, 1),
    task: *rtos.Task = undefined,
    allocator: std.mem.Allocator = undefined,
    stopping: bool = false,
    period_start: ?u48 = null,
    last_track: u48 = 0,

    pub fn init(self: *Tracker, allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
        self.allocator = allocator;
        self.task = try rtos.spawn(allocator, run, .{self}, .{
            .name = "esp154_phy",
        });
        rtos.reserve_phy_priority(self.task);
    }

    pub fn deinit(self: *Tracker) void {
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            std.debug.assert(self.period_start == null);
            self.stopping = true;
        }
        self.changed.give();
        rtos.join_and_free_with_args(self.allocator, self.task, std.meta.ArgsTuple(@TypeOf(run)));
    }

    pub fn arm(self: *Tracker) void {
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            const now = clock();
            // IDF refreshes overdue settings immediately on RF wake.
            if (now -% self.last_track > period_us) self.track(now);
            self.period_start = now;
        }
        self.changed.give();
    }

    pub fn disarm(self: *Tracker) void {
        {
            // Wait for any in-flight blob call. A runnable timeout must
            // recheck the deadline after taking this same lock.
            self.mutex.lock();
            defer self.mutex.unlock();
            self.period_start = null;
        }
        self.changed.give();
    }

    fn clock() u48 {
        // SYSTIMER's 52-bit count divided by 16 ticks per microsecond.
        return @truncate(time.get_time_since_boot().to_us());
    }

    fn track(self: *Tracker, now: u48) void {
        self.last_track = now;
        phy_param_track_tot(false, true);
    }

    fn run(self: *Tracker) void {
        while (true) {
            const delay: rtos.Timeout = blk: {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.stopping) return;
                const start = self.period_start orelse break :blk .never;
                const now = clock();
                const elapsed = now -% start;
                const remaining: u32 = if (elapsed >= period_us) track_now: {
                    self.track(now);
                    self.period_start = now;
                    break :track_now period_us;
                } else @intCast(period_us - elapsed);
                const tick = rtos.Duration.us_per_tick;
                break :blk .{ .after = .from_us(remaining + tick - 1) };
            };
            self.changed.take_with_timeout(delay) catch |err| switch (err) {
                error.Timeout => continue,
            };
        }
    }
};
