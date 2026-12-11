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
        fail: enum { none, acquire, cutoff, pulse, restore, release },
        held: bool = false,
        pulses: usize = 0,
        restores: usize = 0,
        releases: usize = 0,
        expire_after_pulse: bool = false,

        fn acquire_and_verify(self: *@This()) bool {
            self.held = true;
            return self.fail != .acquire;
        }
        fn in_time(self: *@This()) bool {
            return self.fail != .cutoff and !(self.expire_after_pulse and self.pulses != 0);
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

    var expired: Probe = .{ .fail = .cutoff };
    try testing.expectError(error.HardwareFault, run(&expired));
    try testing.expect(!expired.held);
    try testing.expectEqual(0, expired.pulses);

    var no_edge: Probe = .{ .fail = .pulse };
    try testing.expectError(error.HardwareFault, run(&no_edge));
    try testing.expect(no_edge.held);
    try testing.expectEqual(0, no_edge.restores);

    var late_pulse: Probe = .{ .fail = .none, .expire_after_pulse = true };
    try testing.expectError(error.HardwareFault, run(&late_pulse));
    try testing.expect(late_pulse.held);
    try testing.expectEqual(1, late_pulse.pulses);
    try testing.expectEqual(0, late_pulse.restores);
    try testing.expectEqual(0, late_pulse.releases);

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
pub inline fn authorize(hardware: anytype) error{ ParkProofFailed, ClockUnavailable, ParkCutoff }!Cutoff {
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

/// Sample the device before the clock, including the read that first sees idle.
pub inline fn wait_inactive(hardware: anytype, cutoff: u64) bool {
    while (true) {
        const idle = hardware.inactive();
        if (hardware.reached(cutoff)) return false;
        if (idle) return true;
    }
}

test "reset permission consumes fresh parked evidence before checking expiry" {
    const testing = @import("std").testing;
    const Probe = struct {
        process: bool = false,
        latch: bool = false,
        captured_latch: bool = false,
        now: u52 = 0,
        cutoff: u52 = 2,

        fn observe_parked(self: *@This()) bool {
            self.captured_latch = self.latch;
            self.now += 1;
            return !self.process and !self.latch;
        }

        fn sample_before(self: *@This()) error{ParkCutoff}!Cutoff {
            if (!before(u52, self.now, self.cutoff)) return error.ParkCutoff;
            return @fromBackingInt(self.now);
        }
    };
    var probe: Probe = .{};
    try testing.expectEqual(@as(Cutoff, @fromBackingInt(1)), try authorize(&probe));
    try testing.expectError(error.ParkCutoff, authorize(&probe));
    probe.now = 0;
    probe.latch = true;
    try testing.expectError(error.ParkProofFailed, authorize(&probe));
    try testing.expect(probe.captured_latch);
    probe.latch = false;
    probe.process = true;
    try testing.expectError(error.ParkProofFailed, authorize(&probe));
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

/// Park once. The same lease and cutoff govern shutdown, restart and rearm.
pub fn restart(comptime Error: type, hardware: anytype) Error!void {
    try hardware.prepare();
    const park = hardware.stop_parked() catch |err| {
        hardware.cancel();
        return err;
    };
    try hardware.start_parked(park);
}

test "incumbent restart spends the stop and start time from one park budget" {
    const testing = @import("std").testing;
    const Probe = struct {
        now: u52 = 0,
        fail_allocation: bool = false,
        stopped: bool = false,
        refuse_stop: bool = false,
        cancelled: bool = false,
        const Lease = struct {
            cutoff: u52,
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
            const cutoff = self.now +% 10_000;
            self.now +%= 6_000;
            return .{ .cutoff = cutoff };
        }

        fn start_parked(self: *@This(), lease: Lease) error{HardwareFault}!void {
            self.now +%= 4_000;
            if (!before(u52, self.now, lease.cutoff)) return error.HardwareFault;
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
    try testing.expectError(error.HardwareFault, restart(RestartError, &probe));
    try testing.expect(probe.stopped);
}
