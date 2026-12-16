//! A standalone shared reset holds its leases through both reset edges and restore.
const Cutoff = @import("coex_cutoff.zig").Cutoff;
pub fn run(hardware: anytype) error{HardwareFault}!void {
    if (!hardware.in_time()) return error.HardwareFault;
    if (!hardware.acquire_and_verify()) return error.HardwareFault;
    if (!hardware.in_time()) return error.HardwareFault;
    if (!hardware.pulse()) return error.HardwareFault;
    if (!hardware.in_time()) return error.HardwareFault;
    if (!hardware.restore_and_verify()) return error.HardwareFault;
    if (!hardware.in_time()) return error.HardwareFault;
    if (!hardware.release_and_verify()) return error.HardwareFault;
}

test "temporary reset leases verify before pulse and stay pinned on failure" {
    const std = @import("std");
    const testing = std.testing;
    const Probe = struct {
        fail: enum { none, acquire, backstop, pulse, restore, release },
        held: bool = false,
        pulses: usize = 0,
        restores: usize = 0,
        releases: usize = 0,
        backstop_after_pulse: bool = false,

        fn acquire_and_verify(self: *@This()) bool {
            self.held = true;
            return self.fail != .acquire;
        }
        fn in_time(self: *@This()) bool {
            return self.fail != .backstop and !(self.backstop_after_pulse and self.pulses != 0);
        }

        fn pulse(self: *@This()) bool {
            std.debug.assert(self.held);
            self.pulses += 1;
            return self.fail != .pulse;
        }
        fn restore_and_verify(self: *@This()) bool {
            std.debug.assert(self.held);
            self.restores += 1;
            return self.fail != .restore;
        }
        fn release_and_verify(self: *@This()) bool {
            std.debug.assert(self.held);
            self.releases += 1;
            if (self.fail == .release) return false;
            self.held = false;
            return true;
        }
    };

    var healthy: Probe = .{ .fail = .none };
    try run(&healthy);
    try testing.expect(!healthy.held);
    try testing.expectEqual(1, healthy.releases);

    var no_clock: Probe = .{ .fail = .acquire };
    try testing.expectError(error.HardwareFault, run(&no_clock));
    try testing.expect(no_clock.held);
    try testing.expectEqual(0, no_clock.pulses);

    var past_backstop: Probe = .{ .fail = .backstop };
    try testing.expectError(error.HardwareFault, run(&past_backstop));
    try testing.expect(!past_backstop.held);
    try testing.expectEqual(0, past_backstop.pulses);

    var no_edge: Probe = .{ .fail = .pulse };
    try testing.expectError(error.HardwareFault, run(&no_edge));
    try testing.expect(no_edge.held);
    try testing.expectEqual(0, no_edge.restores);

    var backstop_pulse: Probe = .{ .fail = .none, .backstop_after_pulse = true };
    try testing.expectError(error.HardwareFault, run(&backstop_pulse));
    try testing.expect(backstop_pulse.held);
    try testing.expectEqual(1, backstop_pulse.pulses);
    try testing.expectEqual(0, backstop_pulse.restores);
    try testing.expectEqual(0, backstop_pulse.releases);

    var no_restore: Probe = .{ .fail = .restore };
    try testing.expectError(error.HardwareFault, run(&no_restore));
    try testing.expect(no_restore.held);
    try testing.expectEqual(0, no_restore.releases);

    var no_release: Probe = .{ .fail = .release };
    try testing.expectError(error.HardwareFault, run(&no_release));
    try testing.expect(no_release.held);
}

/// Read the retirement evidence before sampling time. The caller holds the
/// producer mask and pulses immediately on success.
pub inline fn authorize(hardware: anytype) error{ ParkProofFailed, ClockUnavailable, ParkBackstop }!Cutoff {
    if (!hardware.observe_parked()) return error.ParkProofFailed;
    return hardware.sample_before();
}

/// A cold MAC has no admitted work. Normalize its event enables without
/// clearing latches or changing a live producer's routes.
pub inline fn mask_cold_mac(hardware: anytype) bool {
    if (!hardware.idle()) return false;
    hardware.mask_events();
    return true;
}

test "cold MAC masks boot event enables only while idle and unrouted" {
    const testing = @import("std").testing;
    const Mac = struct {
        process: bool = false,
        routed: bool = false,
        latch: bool = false,
        enabled: u13 = 0x1fff,

        fn idle(self: *@This()) bool {
            return !self.process and !self.routed and !self.latch;
        }
        fn mask_events(self: *@This()) void {
            self.enabled = 0;
        }
    };
    for ([_]Mac{ .{ .process = true }, .{ .routed = true }, .{ .latch = true } }) |busy| {
        var mac = busy;
        try testing.expect(!mask_cold_mac(&mac));
        try testing.expectEqual(busy, mac);
    }
    var cold: Mac = .{};
    try testing.expect(mask_cold_mac(&cold));
    try testing.expectEqual(@as(u13, 0), cold.enabled);
}

pub inline fn before(comptime T: type, now: T, cutoff: T) bool {
    const Signed = @Int(.signed, @bitSizeOf(T));
    return @as(Signed, @bitCast(now -% cutoff)) < 0;
}

pub const ParkBudget = enum(u52) {
    ordinary = 10_000,
    // The Wi-Fi + BLE traces reached 10.211 ms at the failed start
    // marker. Allow 2 ms for remaining restore/rearm and service jitter,
    // rounded up to the next quarter millisecond.
    triple_restart = 12_250,

    pub fn ticks(self: ParkBudget) u52 {
        return @backingInt(self) * 16;
    }
};

/// ESP SYSTIMER public ticks are 1/16 microsecond. Start this budget
/// after live settlement, or when an unowned reset begins.
pub inline fn parked_cutoff(now: u52, budget: ParkBudget) u52 {
    return now +% budget.ticks();
}

/// Port policy, from the same instant as the budget: above the longest delay
/// the owner meets (masked HAL work, a flash erase, a zero-hold USB reconnect
/// at its 1 s default bus reset timeout) and below the 2 s an RCP host waits
/// for a spinel response. A parked reset still running at the backstop
/// stops the chip; past the budget it only records its lateness.
pub const park_backstop_us: u52 = 1_500_000;

pub inline fn park_backstop(start: Cutoff) Cutoff {
    return start.add(park_backstop_us * 16);
}

pub const Lateness = struct {
    /// SYSTIMER ticks past the budget's end.
    ticks: u52,
    past_backstop: bool,
};

/// Null while the budget lasts. A park sample past it is late, and fatal
/// only once the backstop has passed too.
pub inline fn lateness(now: Cutoff, cutoff: Cutoff, backstop: Cutoff) ?Lateness {
    if (now.before(cutoff)) return null;
    return .{ .ticks = @backingInt(now) -% @backingInt(cutoff), .past_backstop = !now.before(backstop) };
}

/// The sample that ends every park and brackets its restore: past the budget
/// it records the lateness; past the backstop it stops the chip at `step`.
pub inline fn final_sample(park: anytype, comptime step: []const u8) Cutoff {
    return park.sample_before() catch |err| switch (err) {
        error.ParkBackstop => @panic("shared radio park backstop passed at " ++ step),
        error.ClockUnavailable => @panic("shared radio park clock failed at " ++ step),
    };
}

/// End a park with no live MAC: publish the peer's producers, then take
/// the final sample.
pub inline fn finish_cold(park: anytype, publisher: anytype) void {
    if (@TypeOf(publisher) != void) publisher.publish(park);
    _ = final_sample(park, "PeerPark.finish.cold");
}

/// Sample the device before the clock, including the read that first sees idle.
pub inline fn wait_inactive(hardware: anytype, cutoff: u64) bool {
    while (true) {
        const idle = hardware.inactive();
        if (hardware.reached(cutoff)) return false;
        if (idle) return true;
    }
}

test "reset permission consumes fresh parked evidence and fails only past the backstop" {
    const testing = @import("std").testing;
    const Probe = struct {
        process: bool = false,
        latch: bool = false,
        captured_latch: bool = false,
        now: u52 = 0,
        late: u32 = 0,
        const cutoff: Cutoff = @fromBackingInt(2);
        const backstop: Cutoff = @fromBackingInt(3);

        fn observe_parked(self: *@This()) bool {
            self.captured_latch = self.latch;
            self.now += 1;
            return !self.process and !self.latch;
        }

        fn sample_before(self: *@This()) error{ParkBackstop}!Cutoff {
            const now: Cutoff = @fromBackingInt(self.now);
            const late = lateness(now, cutoff, backstop) orelse return now;
            self.late += 1;
            if (late.past_backstop) return error.ParkBackstop;
            return now;
        }
    };
    var probe: Probe = .{};
    try testing.expectEqual(@as(Cutoff, @fromBackingInt(1)), try authorize(&probe));
    try testing.expectEqual(@as(Cutoff, @fromBackingInt(2)), try authorize(&probe));
    try testing.expectEqual(1, probe.late);
    try testing.expectError(error.ParkBackstop, authorize(&probe));
    try testing.expectEqual(2, probe.late);
    probe.now = 0;
    probe.latch = true;
    try testing.expectError(error.ParkProofFailed, authorize(&probe));
    try testing.expect(probe.captured_latch);
    probe.latch = false;
    probe.process = true;
    try testing.expectError(error.ParkProofFailed, authorize(&probe));
}

test "a cold park publishes its producers before the final sample" {
    const testing = @import("std").testing;
    const Event = enum { publish, sample };
    const Log = struct {
        events: [2]Event = undefined,
        len: usize = 0,

        fn add(self: *@This(), event: Event) void {
            self.events[self.len] = event;
            self.len += 1;
        }
    };
    const Park = struct {
        log: *Log,

        fn sample_before(self: @This()) error{ ParkBackstop, ClockUnavailable }!Cutoff {
            self.log.add(.sample);
            return @fromBackingInt(1);
        }
    };
    const Publisher = struct {
        log: *Log,

        fn publish(self: @This(), park: Park) void {
            _ = park;
            self.log.add(.publish);
        }
    };
    var log: Log = .{};
    finish_cold(Park{ .log = &log }, Publisher{ .log = &log });
    try testing.expectEqualSlices(Event, &.{ .publish, .sample }, log.events[0..log.len]);
}

test "the first inactive process read at or after the cutoff cannot authorize STOP retirement" {
    const testing = @import("std").testing;
    const Probe = struct {
        now: u64,
        reads: u8 = 0,

        fn inactive(self: *@This()) bool {
            self.reads += 1;
            self.now += 1;
            return self.reads == 2;
        }

        fn reached(self: *@This(), cutoff: u64) bool {
            return !before(u64, self.now, cutoff);
        }
    };
    var timely: Probe = .{ .now = 37 };
    try testing.expect(wait_inactive(&timely, 40));
    var late: Probe = .{ .now = 38 };
    try testing.expect(!wait_inactive(&late, 40));
    try testing.expectEqual(2, late.reads);
}

/// Park once. The same lease, budget and backstop govern shutdown, restart and rearm.
pub fn restart(comptime Error: type, hardware: anytype) Error!void {
    try hardware.prepare();
    const park = hardware.stop_parked() catch |err| {
        hardware.cancel();
        return err;
    };
    try hardware.start_parked(park);
}

test "incumbent restart spends the stop and start time from one park budget and backstop" {
    const testing = @import("std").testing;
    const Probe = struct {
        now: u52 = 0,
        fail_allocation: bool = false,
        stopped: bool = false,
        refuse_stop: bool = false,
        cancelled: bool = false,
        start_ticks: u52 = 4_000,
        late: bool = false,
        const Lease = struct {
            cutoff: Cutoff,
            backstop: Cutoff,
        };

        fn prepare(self: *@This()) error{OutOfMemory}!void {
            if (self.fail_allocation) return error.OutOfMemory;
        }

        fn cancel(self: *@This()) void {
            self.cancelled = true;
        }

        fn stop_parked(self: *@This()) error{Busy}!Lease {
            if (self.refuse_stop) return error.Busy;
            self.stopped = true;
            const started: Cutoff = @fromBackingInt(self.now);
            self.now +%= 6_000;
            return .{ .cutoff = started.add(10_000), .backstop = started.add(20_000) };
        }

        fn start_parked(self: *@This(), lease: Lease) error{HardwareFault}!void {
            self.now +%= self.start_ticks;
            const late = lateness(@fromBackingInt(self.now), lease.cutoff, lease.backstop) orelse return;
            self.late = true;
            if (late.past_backstop) return error.HardwareFault;
        }
    };
    var probe: Probe = .{ .now = ~@as(u52, 0) - 1 };
    const RestartError = error{ Busy, HardwareFault, OutOfMemory };
    probe.fail_allocation = true;
    try testing.expectError(error.OutOfMemory, restart(RestartError, &probe));
    try testing.expect(!probe.stopped and !probe.cancelled);
    probe.fail_allocation = false;
    probe.refuse_stop = true;
    try testing.expectError(error.Busy, restart(RestartError, &probe));
    try testing.expect(!probe.stopped and probe.cancelled);
    probe.refuse_stop = false;
    // The start reaches the budget's end: recorded, and the restart finishes.
    try restart(RestartError, &probe);
    try testing.expect(probe.stopped and probe.late);
    probe.late = false;
    probe.start_ticks = 14_000;
    try testing.expectError(error.HardwareFault, restart(RestartError, &probe));
    try testing.expect(probe.late);
}

test "a park sample is late from the budget's end and past the backstop from its own" {
    const testing = @import("std").testing;
    const start: Cutoff = @fromBackingInt(~@as(u52, 0) - 5);
    const cutoff = start.add(ParkBudget.ordinary.ticks());
    const backstop = park_backstop(start);
    try testing.expectEqual(start.add(1_500_000 * 16), backstop);
    try testing.expectEqual(@as(?Lateness, null), lateness(start, cutoff, backstop));
    try testing.expectEqual(@as(?Lateness, null), lateness(cutoff.add(~@as(u52, 0)), cutoff, backstop));
    try testing.expectEqual(@as(?Lateness, .{ .ticks = 0, .past_backstop = false }), lateness(cutoff, cutoff, backstop));
    try testing.expectEqual(@as(?Lateness, .{ .ticks = 7, .past_backstop = false }), lateness(cutoff.add(7), cutoff, backstop));
    const at_backstop = @backingInt(backstop) -% @backingInt(cutoff);
    try testing.expectEqual(@as(?Lateness, .{ .ticks = at_backstop - 1, .past_backstop = false }), lateness(backstop.add(~@as(u52, 0)), cutoff, backstop));
    try testing.expectEqual(@as(?Lateness, .{ .ticks = at_backstop, .past_backstop = true }), lateness(backstop, cutoff, backstop));
}
