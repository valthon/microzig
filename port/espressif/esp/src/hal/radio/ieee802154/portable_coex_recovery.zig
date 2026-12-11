//! Post-hook retirement shared by the masked executor and hardware fixtures.

pub const Latches = struct { raw: u13, tx_reason: u5, now: u64 };

pub inline fn retire(hw: anytype, saved: u9, cutoff: u64, stop_cutoff: u64, hook_clock_ok: bool) bool {
    const deadline = if (before(cutoff, stop_cutoff)) cutoff else stop_cutoff;
    const inactive = hw.wait_inactive(deadline);
    const after_hook = hw.policy();
    hw.restore_policy(@truncate(saved >> 8));
    if (!inactive or !valid_recovery_policy(saved, after_hook, hw.policy()) or !hw.in_time(deadline)) return false;

    const latches = hw.sample();
    hw.clear(latches.raw);
    return hw.inactive() and valid_recovery_latches(latches.raw, latches.tx_reason) and
        hook_clock_ok and before(latches.now, deadline) and hw.in_time(deadline);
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
        value: u9 = 0x81,
        stopped: bool = true,
        stopped_after_sample: bool = true,
        sample_count: u8 = 0,
        cleared: ?u13 = null,
        latches: Latches = .{ .raw = 0, .tx_reason = 0, .now = 99 },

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

        fn in_time(_: *@This(), _: u64) bool {
            return true;
        }
    };
    var dma: Fixture = .{ .stopped = false };
    try testing.expect(!retire(&dma, 0x181, 101, 100, true));
    try testing.expectEqual(0x181, dma.value);
    try testing.expectEqual(0, dma.sample_count);
    try testing.expect(dma.cleared == null);

    var restarted: Fixture = .{ .stopped_after_sample = false };
    try testing.expect(!retire(&restarted, 0x181, 101, 100, true));
    try testing.expectEqual(1, restarted.sample_count);

    var changed_policy: Fixture = .{ .value = 0x181 };
    try testing.expect(!retire(&changed_policy, 0x181, 101, 100, true));
    try testing.expectEqual(0, changed_policy.sample_count);

    const Events = @import("portable_events.zig").Events;
    for ([_]Events{ .{ .tx_sfd = true }, .{ .tx_end = true }, .{ .rx_end = true }, .{ .peer_ack = true } }) |event| {
        var late_packet: Fixture = .{ .latches = .{ .raw = @bitCast(event), .tx_reason = 17, .now = 99 } };
        try testing.expect(!retire(&late_packet, 0x181, 101, 100, true));
    }

    var old_break: Fixture = .{ .latches = .{ .raw = 0x20, .tx_reason = 18, .now = 99 } };
    try testing.expect(retire(&old_break, 0x181, 101, 100, true));
    try testing.expectEqual(old_break.latches.raw, old_break.cleared.?);
    try testing.expectEqual(1, old_break.sample_count);
}
