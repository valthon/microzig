//! Connection-scoped MPSL measurements for the pairing gate.
const std = @import("std");

pub const max_gap_us = 2_000 - 32;
pub const max_step_us = 1_000 - 32;
pub const min_control_gap_us = 100_000 + 32;

const Snapshot = struct {
    at_us: u64,
    longest_gap_us: u64,
    pends: u64,

    fn read(source: anytype) Snapshot {
        const stats = source.low_priority_stats();
        return .{
            .at_us = source.now_us(),
            .longest_gap_us = stats.longest_gap_us,
            .pends = stats.handled,
        };
    }
};

pub const Window = struct {
    before: ?Snapshot = null,
    after: ?Snapshot = null,

    pub fn open(self: *Window, source: anytype) void {
        std.debug.assert(self.before == null);
        self.before = .read(source);
    }

    pub fn close(self: *Window, source: anytype) void {
        std.debug.assert(self.before != null and self.after == null);
        self.after = .read(source);
    }

    pub fn duration_us(self: Window) ?u64 {
        const end = self.after orelse return null;
        return end.at_us - self.before.?.at_us;
    }

    pub fn passes(self: Window, control: bool) bool {
        const end = self.after orelse return false;
        if (end.pends == 0) return false;
        return if (control) end.longest_gap_us >= min_control_gap_us else end.longest_gap_us <= max_gap_us;
    }
};

/// The control deliberately stays in one foreground call without servicing MPSL.
pub fn step_job(provider: anytype, control: bool) @TypeOf(provider.unit()) {
    while (true) {
        const result = try provider.unit();
        if (result != null or !control) return result;
    }
}

const FakeMpsl = struct {
    time: u64 = 0,
    pending_at: ?u64 = null,
    injections: u32 = 0,
    reads: u32 = 0,

    fn pend_swi5(self: *FakeMpsl) void {
        self.injections += 1;
        if (self.pending_at == null) self.pending_at = self.time;
    }

    fn now_us(self: *const FakeMpsl) u64 {
        return self.time;
    }

    fn low_priority_stats(self: *FakeMpsl) struct { longest_gap_us: u64, handled: u64 } {
        self.reads += 1;
        if (self.pending_at) |at| return .{ .longest_gap_us = self.time - at, .handled = 1 };
        return .{ .longest_gap_us = 0, .handled = 0 };
    }
};

const FakeProvider = struct {
    mpsl: *FakeMpsl,
    unit_us: u64,
    remaining: u32,

    fn unit(self: *FakeProvider) error{CryptoFailed}!?bool {
        self.mpsl.pend_swi5();
        self.mpsl.time += self.unit_us;
        self.remaining -= 1;
        return if (self.remaining == 0) true else null;
    }
};

test "ble_gate: a pend in the last step before disconnect counts in the repetition's window" {
    var mpsl: FakeMpsl = .{};
    var provider: FakeProvider = .{ .mpsl = &mpsl, .unit_us = 500, .remaining = 2 };
    var window: Window = .{};
    window.open(&mpsl);
    try std.testing.expectEqual(@as(?bool, null), try step_job(&provider, false));
    window.close(&mpsl);

    try std.testing.expectEqual(@as(u32, 1), mpsl.injections);
    try std.testing.expectEqual(@as(u32, 2), mpsl.reads);
    try std.testing.expectEqual(@as(u64, 0), window.before.?.pends);
    try std.testing.expectEqual(@as(u64, 1), window.after.?.pends);
    try std.testing.expectEqual(@as(u64, 500), window.after.?.longest_gap_us);
    try std.testing.expect(window.passes(false));
}

test "ble_gate: the control's whole-job step shows a gap at least the step's length" {
    var mpsl: FakeMpsl = .{};
    var provider: FakeProvider = .{ .mpsl = &mpsl, .unit_us = 40_000, .remaining = 3 };
    var window: Window = .{};
    window.open(&mpsl);
    const start = mpsl.now_us();
    try std.testing.expectEqual(@as(?bool, true), try step_job(&provider, true));
    const elapsed = mpsl.now_us() - start;
    window.close(&mpsl);

    try std.testing.expectEqual(@as(u32, 3), mpsl.injections);
    try std.testing.expectEqual(@as(u32, 2), mpsl.reads);
    try std.testing.expectEqual(@as(u64, 1), window.after.?.pends);
    try std.testing.expectEqual(@as(u64, 120_000), elapsed);
    try std.testing.expect(window.after.?.longest_gap_us >= elapsed);
    try std.testing.expect(window.passes(true));
    try std.testing.expect(!window.passes(false));
}
