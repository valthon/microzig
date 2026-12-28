//! Post-hook retirement shared by the masked executor and hardware fixtures.

pub const Latches = struct { raw: u13, tx_reason: u5, now: u64 };

/// K's run budget, from the admission clock read to the return of `retire`:
/// ceil8(1.25 x 26 x 160 / f + t_read) us, for a slowest CPU clock of f MHz.
/// 26 us is the longest K recorded at 160 MHz over both branches (hook
/// launched and bypassed) with the instruction cache on and off; 1.25 is the
/// stated margin; t_read is one SYSTIMER clock read, about 2.1 us measured
/// with the cache on and off.
pub fn longest_run_us(comptime slowest_cpu_mhz: comptime_int) u32 {
    const run: f64 = 1.25 * 26.0 * 160.0 / @as(f64, slowest_cpu_mhz) + 2.1;
    return @intFromFloat(@ceil(run / 8) * 8);
}

pub const Admission = union(enum) { run: u64, refuse, fault };

/// `stop_cutoff` is the synchronous STOP cutoff of this handoff, already the
/// earlier of clock + 10 ms and the park cutoff. The settled attempt's
/// terminal does not bound K: its producer is verified stopped.
pub inline fn admit(now: u64, stop_cutoff: u64, clock_fault: bool, budget_us: u32) Admission {
    if (clock_fault) return .fault;
    if (@as(i64, @bitCast(stop_cutoff -% now)) < budget_us) return .refuse;
    return .{ .run = now +% budget_us }; // never later than stop_cutoff, by the check above
}

pub inline fn retire(hw: anytype, saved: u9, deadline: u64, hook_clock_ok: bool) bool {
    const inactive = hw.wait_inactive(deadline);
    const after_hook = hw.policy();
    hw.restore_policy(@truncate(saved >> 8));
    if (!inactive or !valid_recovery_policy(saved, after_hook, hw.policy()) or !hw.in_time(deadline)) return false;

    const latches = hw.sample();
    hw.clear(latches.raw);
    return hw.inactive() and valid_recovery_latches(latches.raw, latches.tx_reason) and
        hook_clock_ok and before(latches.now, deadline) and hw.in_time(deadline);
}

/// A hook that consumed its poll budget already overran K. Distinguish
/// that outcome from failure of the clock before reporting the fault.
pub noinline fn probe_overrun_clock(executor: anytype) linksection(".iram1.esp154") void {
    if (executor.clock_fault) return;
    _ = executor.clock();
    const before_ticks = executor.public_clock.last;
    for (0..@TypeOf(executor.public_clock).stall_reads) |_| {
        if (executor.clock_fault) return;
        _ = executor.clock();
        if (executor.public_clock.last != before_ticks) return;
    }
}

/// Latch a failed hook clock, and probe an exhausted poll budget before
/// reporting it as a K overrun.
pub inline fn settle_hook_clock(executor: anytype, status: anytype) void {
    switch (status) {
        .clock_fault => executor.latch_clock_fault(),
        .poll_budget => probe_overrun_clock(executor),
        else => {},
    }
}

inline fn before(now: u64, deadline: u64) bool {
    return @as(i64, @bitCast(now -% deadline)) < 0;
}

pub inline fn valid_recovery_policy(saved: u9, after_hook: u9, restored: u9) bool {
    return after_hook == saved & 0xff and restored == saved;
}

pub inline fn valid_recovery_latches(raw: u13, tx_reason: u5) bool {
    // Only timer/wake latches and TX_STOP/TX_COEX_BREAK may survive K.
    return raw & 0x1cdf == 0 and (raw & 0x20 == 0 or tx_reason == 17 or tx_reason == 18);
}

test "K must retire its DMA and reread the new producer after the hook" {
    const testing = @import("std").testing;
    const Fixture = struct {
        value: u9 = 0x88,
        stopped: bool = true,
        stopped_after_sample: bool = true,
        sample_count: u8 = 0,
        cleared: ?u13 = null,
        latches: Latches = .{ .raw = 0, .tx_reason = 0, .now = 99 },
        /// The clock crosses the deadline once this many latch samples ran.
        late_after_samples: u8 = 0xff,

        fn wait_inactive(self: *@This(), deadline: u64) bool {
            testing.expectEqual(100, deadline) catch unreachable;
            return self.stopped;
        }

        fn policy(self: *@This()) u9 {
            return self.value;
        }

        fn restore_policy(self: *@This(), bit: u1) void {
            self.value = (self.value & 0xff) | @as(u9, bit) << 8;
        }

        fn sample(self: *@This()) Latches {
            self.sample_count += 1;
            return self.latches;
        }

        fn clear(self: *@This(), raw: u13) void {
            self.cleared = raw;
        }

        fn inactive(self: *@This()) bool {
            return self.stopped_after_sample;
        }

        fn in_time(self: *@This(), deadline: u64) bool {
            testing.expectEqual(100, deadline) catch unreachable;
            return self.sample_count < self.late_after_samples;
        }
    };
    var dma: Fixture = .{ .stopped = false };
    try testing.expect(!retire(&dma, 0x188, 100, true));
    try testing.expectEqual(0x188, dma.value);
    try testing.expectEqual(0, dma.sample_count);
    try testing.expect(dma.cleared == null);

    var restarted: Fixture = .{ .stopped_after_sample = false };
    try testing.expect(!retire(&restarted, 0x188, 100, true));
    try testing.expectEqual(1, restarted.sample_count);

    var changed_policy: Fixture = .{ .value = 0x188 };
    try testing.expect(!retire(&changed_policy, 0x188, 100, true));
    try testing.expectEqual(0, changed_policy.sample_count);

    const Events = @import("portable_events.zig").Events;
    for ([_]Events{ .{ .tx_sfd = true }, .{ .tx_end = true }, .{ .rx_end = true }, .{ .peer_ack = true } }) |event| {
        var late_packet: Fixture = .{ .latches = .{ .raw = @bitCast(event), .tx_reason = 17, .now = 99 } };
        try testing.expect(!retire(&late_packet, 0x188, 100, true));
    }

    var old_break: Fixture = .{ .latches = .{ .raw = 0x20, .tx_reason = 18, .now = 99 } };
    try testing.expect(retire(&old_break, 0x188, 100, true));
    try testing.expectEqual(old_break.latches.raw, old_break.cleared.?);
    try testing.expectEqual(1, old_break.sample_count);

    var overrun: Fixture = .{ .late_after_samples = 1 };
    try testing.expect(!retire(&overrun, 0x188, 100, true));
    try testing.expectEqual(1, overrun.sample_count);

    var late_hook: Fixture = .{ .late_after_samples = 0 };
    try testing.expect(!retire(&late_hook, 0x188, 100, true));
    try testing.expectEqual(0, late_hook.sample_count);
}

test "K is admitted against the STOP cutoff only" {
    const k_budget_us = longest_run_us(160);
    const testing = @import("std").testing;
    // K entry 20 us before and 20 us after the settled frame's terminal.
    const terminal: u64 = 50_000;
    for ([_]u64{ terminal - 20, terminal + 20 }) |entry| {
        try testing.expectEqual(Admission{ .run = entry + k_budget_us }, admit(entry, entry + 10_000, false, k_budget_us));
    }
    const now = terminal;
    const stop = now + 10_000;
    try testing.expectEqual(Admission.refuse, admit(now, now + k_budget_us - 1, false, k_budget_us));
    try testing.expectEqual(Admission{ .run = now + k_budget_us }, admit(now, now + k_budget_us, false, k_budget_us));
    // A park cutoff folded into the STOP cutoff refuses the same way.
    try testing.expectEqual(Admission.refuse, admit(now, now + 10, false, k_budget_us));
    try testing.expectEqual(Admission.refuse, admit(now, now - 10, false, k_budget_us));
    try testing.expectEqual(Admission.fault, admit(now, stop, true, k_budget_us));

    const near_wrap: u64 = @import("std").math.maxInt(u64) - 5;
    try testing.expectEqual(Admission{ .run = near_wrap +% k_budget_us }, admit(near_wrap, near_wrap +% 10_000, false, k_budget_us));
}
