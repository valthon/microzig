//! S31 TIMG general-purpose timer contract. TRM v0.2 §§7.4.1–7.4.4, 7.6–7.7;
//! IDF v6.1.1 esp_hal_timg/esp32s31/include/hal/timer_ll.h:92-330.
const std = @import("std");

pub const Timer = enum(u1) { t0, t1 };
pub const Mode = enum { one_shot, periodic };
pub const Phase = enum { off, ready, active, draining, stopping, fault };
/// `alarm`: a one-shot alarm ended the generation. `stopped`: the caller
/// stopped it first. `timeout`: stop could not prove the counter frozen.
pub const Outcome = enum { alarm, stopped, timeout };
pub const Count = u54;
pub const Completion = struct { generation: u64, outcome: Outcome, alarms: u32, count: ?Count = null };
pub const Error = error{ Busy, Unavailable, Failed, GenerationExhausted, InvalidDivider, InvalidAlarm, CounterWrap, SnapshotTimeout, SystimerUnavailable };

/// Counter value written by the alarm target and reload registers.
pub const Alarm = struct {
    target: Count,
    mode: Mode = .one_shot,
    /// Periodic alarms reload this value; it must lie below `target`.
    reload: Count = 0,
};

/// TIMG_Tx_DIVIDER encoding, TRM §7.4.1: field 0 divides by 65536, 1 and 2
/// both divide by 2. IDF timer_ll.h:166-174 admits divisors 2..65536 only.
pub fn divider_field(divider: u32) Error!u16 {
    if (divider < 2 or divider > 65536) return error.InvalidDivider;
    return if (divider == 65536) 0 else @intCast(divider);
}

/// Counter ticks per second rounded down. Use `ticks_from_us` for durations.
pub fn tick_hz(source_hz: u32, divider: u32) Error!u32 {
    _ = try divider_field(divider);
    const rate = source_hz / divider;
    if (rate == 0) return error.InvalidDivider;
    return rate;
}

/// Ticks in `us` microseconds at `source_hz / divider`, rounded down once.
/// Reject durations shorter than one tick or beyond the 54-bit counter.
pub fn ticks_from_us(source_hz: u32, divider: u32, us: u64) Error!Count {
    _ = try divider_field(divider);
    const ticks = @as(u128, source_hz) * us / (1_000_000 * @as(u64, divider));
    if (ticks == 0) return error.InvalidAlarm;
    return std.math.cast(Count, ticks) orelse error.CounterWrap;
}

const max_alarm_distance: Count = 1 << 53;

/// The alarm target `ticks` after `now`, without crossing the counter wrap.
/// TRM Table 7.4-1 limits a deferred up-counting alarm to 2^53 ticks ahead.
pub fn target_after(now: Count, ticks: Count) Error!Count {
    if (ticks == 0) return error.InvalidAlarm;
    const target = std.math.add(Count, now, ticks) catch return error.CounterWrap;
    if (ticks > max_alarm_distance) return error.InvalidAlarm;
    return target;
}

/// Counter ticks between two snapshots, modulo the 54-bit counter width.
pub fn elapsed(start: Count, end: Count) Count {
    return end -% start;
}

pub fn validate_alarm(alarm: Alarm) Error!void {
    if (alarm.mode != .periodic) return;
    // Require the deferred-alarm interval on every reload (TRM Table 7.4-1).
    if (alarm.reload >= alarm.target or alarm.target - alarm.reload > max_alarm_distance)
        return error.InvalidAlarm;
}

/// {TIMG_TxHI_REG, TIMG_TxLO_REG}; TxHI holds 22 bits (TRM §7.4.2).
pub fn combine(low: u32, high: u32) Count {
    return @as(Count, @as(u22, @truncate(high))) << 32 | low;
}

/// TRM §7.4.2 latch protocol, bounded by the caller's budget. `port` provides
/// `trigger()` (write TxUPDATE), `pending() bool` (TxUPDATE not yet cleared),
/// `expired() error{SystimerUnavailable}!bool` (deadline or poll backstop), `low() u32` and
/// `high() u32`. Host tests substitute a register model.
pub fn latch(port: anytype) Error!Count {
    port.trigger();
    while (true) {
        const pending = port.pending();
        if (try port.expired()) return error.SnapshotTimeout;
        if (!pending) break;
    }
    return combine(port.low(), port.high());
}

/// `alarm`: this timer's raw alarm bit. `final`: the counter is disabled and
/// this value was latched after the disable took effect.
pub const Snapshot = struct { alarm: bool = false, final: ?Count = null };

/// One timer's generation. A periodic alarm is progress; a one-shot alarm is
/// the terminal boundary. The reserved terminal slot survives a failed stop.
pub const Machine = struct {
    phase: Phase = .off,
    generation: u64 = 0,
    terminal: ?Completion = null,
    outcome: ?Outcome = null,
    alarms: u32 = 0,
    /// Alarm mode applied by `start`; null for a free-running counter.
    mode: ?Mode = null,

    pub fn claim(self: *Machine) Error!void {
        if (self.phase != .off) return error.Busy;
        self.phase = .ready;
    }

    pub fn configure(self: *const Machine) Error!void {
        if (self.phase == .off) return error.Unavailable;
        if (self.phase == .fault) return error.Failed;
        if (self.phase != .ready or self.terminal != null) return error.Busy;
    }

    pub fn start(self: *Machine, mode: ?Mode) Error!u64 {
        try self.configure();
        if (self.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
        self.generation += 1;
        self.outcome = null;
        self.alarms = 0;
        self.mode = mode;
        self.phase = .active;
        return self.generation;
    }

    /// Snapshot family: non-destructive count reads.
    pub fn read(self: *const Machine) Error!void {
        switch (self.phase) {
            .off => return error.Unavailable,
            .fault => return error.Failed,
            .stopping => return error.Busy,
            .ready, .active, .draining => {},
        }
    }

    pub fn reconcile(self: *Machine, snapshot: Snapshot) void {
        switch (self.phase) {
            // A ready timer's alarm is stale: acknowledged without a result.
            .off, .ready, .fault => return,
            .active, .draining, .stopping => {},
        }
        if (snapshot.alarm and self.mode != null) {
            self.alarms +|= 1;
            // The alarm latched before the counter froze: success wins over stop.
            if (self.mode == .one_shot and (self.outcome == null or self.outcome == .stopped)) {
                self.outcome = .alarm;
                if (self.phase == .active) self.phase = .draining;
            }
        }
        if (self.phase != .active and self.outcome != null) {
            if (snapshot.final) |count| self.finish(count);
        }
    }

    /// Call only after reconciling the latched alarm under the same mask.
    pub fn cancel(self: *Machine) Error!void {
        switch (self.phase) {
            .off => return error.Unavailable,
            .fault => return error.Failed,
            .ready, .stopping => return,
            .draining => {},
            .active => self.outcome = .stopped,
        }
        self.phase = .stopping;
    }

    pub fn failed_stop(self: *Machine) void {
        if (self.phase == .active or self.phase == .draining or self.phase == .stopping) {
            self.outcome = .timeout;
            self.phase = .fault;
        }
    }

    pub fn recover(self: *Machine, exclusive: bool) Error!void {
        if (self.phase == .off) return error.Unavailable;
        if (!exclusive) return error.Failed;
        if (self.terminal != null) {
            if (self.phase != .fault) return error.Busy;
            self.phase = .ready;
            return;
        }
        if (self.phase == .ready) return;
        if (self.phase != .fault) return error.Busy;
        if (self.outcome != null) {
            self.terminal = .{ .generation = self.generation, .outcome = self.outcome.?, .alarms = self.alarms };
        }
        self.phase = .ready;
    }

    fn finish(self: *Machine, count: Count) void {
        self.terminal = .{ .generation = self.generation, .outcome = self.outcome.?, .alarms = self.alarms, .count = count };
        self.phase = .ready;
    }

    pub fn poll(self: *Machine) ?Completion {
        const result = self.terminal;
        self.terminal = null;
        if (result != null) self.outcome = null;
        return result;
    }

    pub fn deinit(self: *Machine) Error!void {
        if (self.phase == .off) return;
        try self.configure();
        self.* = .{};
    }
};

const LatchModel = struct {
    counter: u64,
    clears_after: ?u32,
    polls_left: u32,
    triggered: bool = false,
    latched: u64 = 0,

    fn trigger(self: *LatchModel) void {
        self.triggered = true;
    }

    fn pending(self: *LatchModel) bool {
        if (!self.triggered) return false;
        const after = self.clears_after orelse return true;
        if (after == 0) {
            self.latched = self.counter;
            self.triggered = false;
            return false;
        }
        self.clears_after = after - 1;
        self.counter += 1; // the counter keeps advancing while the latch is pending
        return true;
    }

    fn expired(self: *LatchModel) error{SystimerUnavailable}!bool {
        if (self.polls_left == 0) return true;
        self.polls_left -= 1;
        return false;
    }

    fn low(self: *LatchModel) u32 {
        return @truncate(self.latched);
    }

    fn high(self: *LatchModel) u32 {
        // TxHI_REG reserved bits read zero; garbage above bit 21 must not leak.
        return @as(u32, @truncate(self.latched >> 32)) | 0xffc0_0000;
    }
};

test "S31 TIMG relative target rejects immediate alarm distance" {
    const horizon = 1 << 53;
    try std.testing.expectEqual(@as(Count, horizon), try target_after(0, horizon));
    try std.testing.expectError(error.InvalidAlarm, target_after(0, horizon + 1));
}

test "s31_timg_wrap_and_snapshot_timeout" {
    const max = std.math.maxInt(Count);
    try std.testing.expectEqual(@as(u16, 0), try divider_field(65536));
    try std.testing.expectEqual(@as(u16, 2), try divider_field(2));
    try std.testing.expectEqual(@as(u16, 65535), try divider_field(65535));
    for ([_]u32{ 0, 1, 65537, std.math.maxInt(u32) }) |divider|
        try std.testing.expectError(error.InvalidDivider, divider_field(divider));
    try std.testing.expectEqual(@as(u32, 1_000_000), try tick_hz(40_000_000, 40));
    try std.testing.expectError(error.InvalidDivider, tick_hz(1, 2));
    try std.testing.expectEqual(@as(Count, 1_000_000), try ticks_from_us(40_000_000, 40, 1_000_000));
    try std.testing.expectError(error.InvalidAlarm, ticks_from_us(40_000_000, 40, 0));
    try std.testing.expectError(error.CounterWrap, ticks_from_us(std.math.maxInt(u32), 2, std.math.maxInt(u64)));
    try std.testing.expectEqual(max, try target_after(max - 1, 1));
    try std.testing.expectError(error.CounterWrap, target_after(max, 1));
    try std.testing.expectError(error.CounterWrap, target_after(1, max));
    try std.testing.expectError(error.InvalidAlarm, target_after(0, 0));
    try std.testing.expectEqual(@as(Count, 3), elapsed(max - 1, 1));
    try std.testing.expectEqual(@as(Count, 0), elapsed(42, 42));
    try std.testing.expectEqual(max, combine(0xffff_ffff, 0xffff_ffff));
    try std.testing.expectEqual(@as(Count, 1) << 32, combine(0, 1));

    var settled: LatchModel = .{ .counter = (@as(u64, 0x2a_5555) << 32) | 0x1234_5678, .clears_after = 3, .polls_left = 10 };
    try std.testing.expectEqual(@as(Count, 0x2a_5555_1234_567b), try latch(&settled));
    var stuck: LatchModel = .{ .counter = 7, .clears_after = null, .polls_left = 4 };
    try std.testing.expectError(error.SnapshotTimeout, latch(&stuck));
    // Completion first observed after the budget is exhausted is too late.
    var edge: LatchModel = .{ .counter = 9, .clears_after = 2, .polls_left = 2 };
    try std.testing.expectError(error.SnapshotTimeout, latch(&edge));
    var late: LatchModel = .{ .counter = 9, .clears_after = 3, .polls_left = 2 };
    try std.testing.expectError(error.SnapshotTimeout, latch(&late));
}

test "S31 TIMG periodic alarm rejects distant reload targets" {
    try validate_alarm(.{ .target = (1 << 53) + 7, .mode = .periodic, .reload = 7 });
    try std.testing.expectError(error.InvalidAlarm, validate_alarm(.{
        .target = (1 << 53) + 8,
        .mode = .periodic,
        .reload = 7,
    }));
}

test "s31_timg_alarm_and_sibling_reset" {
    try validate_alarm(.{ .target = 10, .mode = .periodic, .reload = 9 });
    try std.testing.expectError(error.InvalidAlarm, validate_alarm(.{ .target = 10, .mode = .periodic, .reload = 10 }));
    try validate_alarm(.{ .target = 0, .mode = .one_shot, .reload = 99 });

    // One-shot: the alarm is terminal; the final count is published once.
    var one: Machine = .{};
    try one.claim();
    try std.testing.expectError(error.Busy, one.claim());
    const first = try one.start(.one_shot);
    one.reconcile(.{ .alarm = true });
    try std.testing.expectEqual(Phase.draining, one.phase);
    try one.read();
    try std.testing.expectError(error.Busy, one.start(.one_shot));
    one.reconcile(.{ .final = 1234 });
    try std.testing.expectEqual(Completion{ .generation = first, .outcome = .alarm, .alarms = 1, .count = 1234 }, one.poll().?);
    try std.testing.expect(one.poll() == null);

    // Periodic: alarms are progress; only stop ends the generation.
    const second = try one.start(.periodic);
    for (0..3) |_| one.reconcile(.{ .alarm = true });
    try std.testing.expectEqual(Phase.active, one.phase);
    one.reconcile(.{ .final = 5 }); // a final count is meaningless while active
    try std.testing.expect(one.terminal == null);
    try one.cancel();
    try std.testing.expectError(error.Busy, one.read());
    one.reconcile(.{ .alarm = true, .final = 77 });
    try std.testing.expectEqual(Completion{ .generation = second, .outcome = .stopped, .alarms = 4, .count = 77 }, one.poll().?);

    // A one-shot alarm latched before the counter froze wins over stop.
    const third = try one.start(.one_shot);
    try one.cancel();
    one.reconcile(.{ .alarm = true });
    one.reconcile(.{ .final = 9 });
    try std.testing.expectEqual(Outcome.alarm, one.poll().?.outcome);
    _ = third;

    // A stale alarm in ready is acknowledged without a result.
    one.reconcile(.{ .alarm = true, .final = 1 });
    try std.testing.expect(one.poll() == null);
    // A free-running counter counts no alarms and stops with its count.
    const free = try one.start(null);
    one.reconcile(.{ .alarm = true });
    try one.cancel();
    one.reconcile(.{ .final = 3 });
    try std.testing.expectEqual(Completion{ .generation = free, .outcome = .stopped, .alarms = 0, .count = 3 }, one.poll().?);

    // A failed stop keeps the slot reserved; only exclusive recovery publishes.
    _ = try one.start(.one_shot);
    try one.cancel();
    one.failed_stop();
    try std.testing.expect(one.poll() == null);
    try std.testing.expectError(error.Failed, one.start(.one_shot));
    try std.testing.expectError(error.Failed, one.read());
    try std.testing.expectError(error.Failed, one.deinit());
    // A live sibling timer makes the group reset non-exclusive.
    try std.testing.expectError(error.Failed, one.recover(false));
    try one.recover(true);
    const failed = one.poll().?;
    try std.testing.expectEqual(Outcome.timeout, failed.outcome);
    try std.testing.expect(failed.count == null);

    // Sibling machines are independent: one timer's stop leaves the other active.
    var sibling: Machine = .{};
    try sibling.claim();
    _ = try sibling.start(.periodic);
    _ = try one.start(null);
    try one.cancel();
    one.reconcile(.{ .final = 0 });
    try std.testing.expectEqual(Phase.active, sibling.phase);
    try std.testing.expectError(error.Busy, sibling.deinit());
    _ = one.poll();
    try one.deinit();
    try std.testing.expectEqual(Phase.off, one.phase);
}

test "S31 TIMG entry admission covers every phase" {
    const phases = [_]Phase{ .off, .ready, .active, .draining, .stopping, .fault };
    const configure = [_]?Error{ error.Unavailable, null, error.Busy, error.Busy, error.Busy, error.Failed };
    const read = [_]?Error{ error.Unavailable, null, null, null, error.Busy, error.Failed };
    for (phases, configure, read) |phase, expected_configure, expected_read| {
        const machine: Machine = .{ .phase = phase };
        if (expected_configure) |err| try std.testing.expectError(err, machine.configure()) else try machine.configure();
        if (expected_read) |err| try std.testing.expectError(err, machine.read()) else try machine.read();
    }
    var off: Machine = .{};
    try std.testing.expectError(error.Unavailable, off.cancel());
    try std.testing.expectError(error.Unavailable, off.recover(true));
    try off.deinit();
    var unread: Machine = .{ .phase = .ready, .terminal = .{ .generation = 1, .outcome = .alarm, .alarms = 1 } };
    try std.testing.expectError(error.Busy, unread.start(null));
    try std.testing.expectError(error.Busy, unread.recover(true));
    try std.testing.expectError(error.Busy, unread.deinit());
    var exhausted: Machine = .{ .phase = .ready, .generation = std.math.maxInt(u64) };
    try std.testing.expectError(error.GenerationExhausted, exhausted.start(null));
}

test "S31 TIMG machine releases generation and alarm progress" {
    var machine: Machine = .{};
    try machine.claim();
    _ = try machine.start(.one_shot);
    machine.reconcile(.{ .alarm = true, .final = 10 });
    _ = machine.poll();
    try machine.deinit();
    try std.testing.expectEqualDeep(Machine{}, machine);
}

test "s31_timg_duration_keeps_fractional_counter_rate" {
    try std.testing.expectEqual(@as(Count, 2_197_265), try ticks_from_us(40_000_000, 65536, 3_600_000_000));
    try std.testing.expectEqual(@as(Count, 1), try ticks_from_us(40_000_000, 65536, 1639));
    try std.testing.expectError(error.InvalidAlarm, ticks_from_us(40_000_000, 65536, 1638));
    try std.testing.expectError(error.InvalidDivider, ticks_from_us(40_000_000, 0, 1639));
}
