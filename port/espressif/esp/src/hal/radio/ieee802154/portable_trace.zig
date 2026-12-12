//! Trace records and chained CCA accounting shared by the bench and host tests.
const std = @import("std");
const core = @import("portable_core.zig");
const Radio = if (@import("builtin").is_test)
    @import("drivers").base.IEEE802154_Radio
else
    @import("microzig").drivers.base.IEEE802154_Radio;

pub const TracePoint = enum {
    guard_begin,
    guard,
    service,
    ack_drain,
    raw_watchdog,
    elapsed_watchdog,
    compare_first,
    terminal_first,
    cca_assess_start_lower,
    cca_assess_start,
    cca_assess_end_lower,
    cca_assess_end,
    cca_trigger_start,
    cca_trigger_end,
    cca_transition_lower,
    cca_transition_upper,
    slot_due,
    stop,
    stop_command,
    retired,
    final,
    stale_clear,
    stale_cleared,
    rx_start,
    rx_sfd,
    rx_done,
    legacy_pending,
    enhanced_notify,
    own_ack_done,
    cca_before_launch,
    cca_launch,
    tx_before_launch,
    tx_launch,
    tx_sfd,
    tx_done,
    peer_ack,
    tx_abort,
    ed_start,
    ed_done,
    reset,
    reset_verified,
    reset_unverified,
    software_busy_slot,
};

pub const DispatchOrigin = enum { foreground, slot29 };

const SnapshotTrace = struct {
    phase: core.Phase,
    role: ?core.Role,
    target: u64,
    guard_rx: ?u3,
    rx_status: u32,
    process: u32,
    rx_dma_prefix: ?[12]u8,
};

pub const TraceSample = struct {
    origin: DispatchOrigin,
    quiet: bool,
    usj_overlap: bool = false,
    point: TracePoint,
    us: u64,
    tx_state: u4,
    tx_proc: u1,
    arm: u32,
    close: u32,
    raw: u13 = 0,
    rx_reason: u5 = 0,
    tx_reason: u5 = 0,
    snapshot: ?SnapshotTrace = null,
};

pub const CcaCharges = struct {
    software_busy: usize,

    pub fn from_trace(samples: []const TraceSample) CcaCharges {
        var count: usize = 0;
        for (samples) |entry| {
            if (entry.point == .software_busy_slot) count += 1;
        }
        return .{ .software_busy = count };
    }

    pub fn accounted_for(self: CcaCharges, status: Radio.TxStatus, max_backoffs: u8, clear: usize, hardware_busy: usize) bool {
        const slots = 1 + @as(usize, max_backoffs);
        const busy = hardware_busy + self.software_busy;
        return switch (status) {
            .sent => clear == 1 and clear + busy <= slots,
            .channel_access_failure => clear == 0 and busy == slots,
            else => false,
        };
    }
};

test "chained CCA exhausts only with all busy charges accounted for" {
    const receiving: TraceSample = .{
        .point = .rx_sfd,
        .origin = .slot29,
        .quiet = true,
        .us = 0,
        .tx_state = 0,
        .tx_proc = 0,
        .arm = 116,
        .close = 81,
    };
    var samples: [4]TraceSample = @splat(receiving);
    for (samples[1..], 1..) |*entry, slot| {
        entry.point = .software_busy_slot;
        entry.us = slot * 320;
    }
    for (0..4) |charges| {
        const evidence = CcaCharges.from_trace(samples[0 .. 1 + charges]);
        try std.testing.expectEqual(charges, evidence.software_busy);
        try std.testing.expectEqual(charges == 2, evidence.accounted_for(.channel_access_failure, 1, 0, 0));
        try std.testing.expectEqual(charges == 1, evidence.accounted_for(.channel_access_failure, 1, 0, 1));
        try std.testing.expectEqual(charges == 0, evidence.accounted_for(.channel_access_failure, 1, 0, 2));
        try std.testing.expect(!evidence.accounted_for(.channel_access_failure, 1, 1, 0));
    }
}
