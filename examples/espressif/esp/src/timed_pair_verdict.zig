const std = @import("std");
const BleTiming = @import("coex_qualification.zig").BleTiming;

pub const Traffic = struct {
    pub const wifi_limit_us = 250_000;

    last: ?u64 = null,
    count: u32 = 0,
    longest_us: u64 = 0,
    ble_gap_failed: bool = false,
    /// The end of the measurements. An answer that is read after it is taken as of then.
    end: u64 = std.math.maxInt(u64),

    pub fn record(self: *Traffic, received: u64) void {
        const at = @min(received, self.end);
        if (self.last) |last| self.longest_us = @max(self.longest_us, at -| last);
        self.last = @max(self.last orelse at, at);
        self.count += 1;
    }

    pub fn record_ble(self: *Traffic, received: u64, timing: *const BleTiming) void {
        const at = @min(received, self.end);
        const last = self.last orelse at;
        if (!timing.gap_passes(&.{}, last, @max(last, at))) self.ble_gap_failed = true;
        self.record(received);
    }

    pub fn longest_gap(self: Traffic) u64 {
        return @max(self.longest_us, self.end -| (self.last orelse self.end));
    }

    pub fn passes(self: Traffic, initial: ?u32, current: ?u32, timing: ?*const BleTiming) bool {
        if (!same_connection(initial, current)) return false;
        const last = self.last orelse return false;
        if (timing) |ble| return !self.ble_gap_failed and ble.gap_passes(&.{}, last, self.end);
        return self.longest_gap() <= wifi_limit_us;
    }
};

pub fn same_connection(initial: ?u32, current: ?u32) bool {
    return initial != null and initial == current;
}

fn ending(traffic: Traffic, end: u64) Traffic {
    var ended = traffic;
    ended.end = end;
    return ended;
}

test "partner gaps include the tail and require the same connection" {
    const expect = std.testing.expect;
    var traffic: Traffic = .{};
    try expect(!ending(traffic, 0).passes(1, 1, null));
    traffic.record(1_000_000);
    try expect(traffic.count == 1 and ending(traffic, 1_000_000).longest_gap() == 0);
    traffic.record(1_200_000);
    traffic.record(1_450_000);
    try expect(traffic.count == 3 and ending(traffic, 1_700_000).passes(1, 1, null));
    try expect(!ending(traffic, 1_700_001).passes(1, 1, null));
    try expect(!ending(traffic, 1_700_000).passes(1, 2, null));
    try expect(!ending(traffic, 1_700_000).passes(1, null, null));
    traffic.record(1_700_001);
    try expect(ending(traffic, 1_700_001).longest_gap() == 250_001);
    try expect(!ending(traffic, 1_700_001).passes(1, 1, null));
}

test "an answer that is read after the end closes the gap before it" {
    var traffic: Traffic = .{};
    traffic.record(1_000_000);
    traffic.end = 1_260_000;
    try std.testing.expect(!traffic.passes(1, 1, null));
    traffic.record(1_150_000);
    try std.testing.expect(traffic.passes(1, 1, null));

    traffic = .{ .end = 1_240_000, .last = 1_000_000, .count = 1 };
    traffic.record(1_300_000);
    try std.testing.expect(traffic.passes(1, 1, null));
}

test "BLE echo gaps follow the parameters in force through each gap and at the tail" {
    const BleConnection = @import("coex_qualification.zig").BleConnection;
    const slow: BleConnection = .{ .interval_us = 50_000, .peripheral_latency = 1, .supervision_us = 2_560_000 };
    const fast: BleConnection = .{ .interval_us = 25_000, .peripheral_latency = 0, .supervision_us = 400_000 };
    var timing: BleTiming = .{};
    timing.record(0, slow.limits());
    timing.record(350_000, fast.limits());
    try std.testing.expectEqual(2_360_000, timing.at(0).?.gap_us);
    try std.testing.expectEqual(350_000, timing.at(350_000).?.gap_us);
    var traffic: Traffic = .{};
    traffic.record_ble(20_000, &timing);
    traffic.record_ble(360_000, &timing);
    try std.testing.expect(ending(traffic, 710_000).passes(1, 1, &timing));
    try std.testing.expect(!ending(traffic, 710_001).passes(1, 1, &timing));
    traffic.record_ble(710_001, &timing);
    timing.record(720_000, slow.limits());
    try std.testing.expect(!ending(traffic, 730_000).passes(1, 1, &timing));
}
