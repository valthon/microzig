const std = @import("std");
const testing = @import("std").testing;
pub const magic = 0x5744;
pub const Failure = enum(u16) { missing = 0x5745, aborted, invalid_window, iwdg_evidence, feed_evidence, early_evidence, elapsed_sample };

pub fn report(io: anytype) !bool {
    const next = try io.prepare_next();
    const pass = try io.send();
    try io.write_marker(next);
    return pass;
}

pub fn retain_failure(io: anytype, failure: Failure) !void {
    try io.write_marker(@backingInt(failure));
}

pub fn stopped(io: anytype) u1 {
    io.enable_clock();
    return io.read_wdga();
}

test "CDC failure preserves the pending reset report for retry" {
    var io: Fake = .{ .offline = true };
    try testing.expectError(error.Disconnected, report(&io));
    try testing.expectEqual(@as(u16, magic), io.marker);
    io.offline = false;
    try testing.expect(try report(&io));
    try testing.expectEqual(@as(u16, 0), io.marker);
}

test "missing reset and armed abort survive reboot with CDC offline" {
    var io: Fake = .{ .offline = true };
    for ([_]Failure{ .missing, .aborted }) |failure| {
        try retain_failure(&io, failure);
        try testing.expectEqual(@backingInt(failure), io.marker);
    }
}

test "stopped check reads live WDGA through an enabled clock" {
    var io: Fake = .{};
    try testing.expectEqual(@as(u1, 1), stopped(&io));
}

const Fake = struct {
    marker: u16 = magic,
    offline: bool = false,
    enabled: bool = false,
    successor: u16 = 0,
    prepared: bool = false,

    fn prepare_next(self: *Fake) !u16 {
        self.prepared = true;
        return self.successor;
    }
    fn send(self: *Fake) !bool {
        try testing.expect(self.prepared);
        if (self.offline) return error.Disconnected;
        return true;
    }
    fn write_marker(self: *Fake, value: u16) !void {
        self.marker = value;
    }
    fn enable_clock(self: *Fake) void {
        self.enabled = true;
    }
    fn read_wdga(self: *Fake) u1 {
        return @intFromBool(self.enabled);
    }
};

pub fn deliver(io: anytype, count: u16) !void {
    for (io.read_progress()..count) |index| {
        try io.send_line(@intCast(index), QueueCheckpoint(@TypeOf(io)){
            .io = io,
            .next = @intCast(index + 1),
        });
    }
}

fn QueueCheckpoint(comptime Io: type) type {
    return struct {
        io: Io,
        next: u16,

        pub fn queued(self: @This()) !void {
            try self.io.write_progress(self.next);
        }
    };
}

pub fn probe_feeds(io: anytype) !void {
    try io.publish();
    try io.probe(.too_early);
    try io.probe(.out_of_range);
}

pub const Probe = enum { too_early, out_of_range };

pub const failure_fmt = "FAIL watchdog {t} {t} last_elapsed_ms={}";
pub const cause_fmt = "Reset IWDG={} WWDG={} software={}";
pub const other_cause_fmt = "Reset pin={} por={} lockup={}";

test "watchdog and RTC line delivery resumes after each successful line" {
    for (1..3) |disconnect_at| {
        var io: DeliveryTest = .{ .disconnect_at = @intCast(disconnect_at) };
        try testing.expectError(error.Disconnected, deliver(&io, 3));
        io.disconnect_at = null;
        try deliver(&io, 3);
        try testing.expectEqual([3]u8{ 1, 1, 1 }, io.deliveries);
    }
}

const DeliveryTest = struct {
    next: u16 = 0,
    disconnect_at: ?u16,
    deliveries: [3]u8 = @splat(0),
    timeout_after_queue: ?u16 = null,

    fn read_progress(self: *DeliveryTest) u16 {
        return self.next;
    }
    fn write_progress(self: *DeliveryTest, value: u16) !void {
        self.next = value;
    }
    fn send_line(self: *DeliveryTest, line: u16, checkpoint: anytype) !void {
        if (line == self.disconnect_at) return error.Disconnected;
        self.deliveries[line] += 1;
        try checkpoint.queued();
        if (line == self.timeout_after_queue) return error.Timeout;
    }
};

test "each negative WWDG feed has a retained marker before it can reset" {
    for ([_]Probe{ .too_early, .out_of_range }) |reset_at| {
        var io: ProbeTest = .{ .reset_at = reset_at };
        try testing.expectError(error.SimulatedReset, probe_feeds(&io));
        try testing.expect(io.pending);
    }
}

const ProbeTest = struct {
    reset_at: Probe,
    pending: bool = false,

    fn publish(self: *ProbeTest) !void {
        self.pending = true;
    }
    fn probe(self: *ProbeTest, which: Probe) !void {
        if (which == self.reset_at) return error.SimulatedReset;
    }
};

test "fallback watchdog lines include retained elapsed time and reboot cause" {
    var buffer: [64]u8 = undefined;
    for ([_]Failure{ .missing, .aborted }) |failure| {
        const line = try std.fmt.bufPrint(&buffer, failure_fmt, .{ failure, @as(enum { early }, .early), @as(u16, 1000) });
        try testing.expect(std.mem.indexOf(u8, line, "last_elapsed_ms=1000") != null);
        const cause = try std.fmt.bufPrint(&buffer, cause_fmt, .{ false, true, true });
        try testing.expect(std.mem.indexOf(u8, cause, "WWDG=true software=true") != null);
    }
}

pub const early_reset_limit_us = 5_000;
pub const observation_limit_us = 1_000_000;

pub fn observe(elapsed_us: u64, last_ms: u16, early: bool) struct { ms: u16, invalidate: bool, expired: bool } {
    const ms: u16 = @intCast(@min(elapsed_us, observation_limit_us) / 1_000);
    const limit_ms = early_reset_limit_us / 1_000;
    const invalidate = early and last_ms < limit_ms and ms >= limit_ms;
    return .{ .ms = ms, .invalidate = invalidate, .expired = elapsed_us >= observation_limit_us };
}

test "a survived early feed records elapsed time until late expiry" {
    const at_limit = observe(5_000, 4, true);
    try testing.expect(at_limit.invalidate);
    const late = observe(86_000, 85, true);
    try testing.expectEqual(@as(u16, 86), late.ms);
    try testing.expect(!late.invalidate);
    const missing = observe(1_000_001, 999, true);
    try testing.expectEqual(@as(u16, 1000), missing.ms);
    try testing.expect(missing.expired);
}

test "lost prompt after either successful watchdog report retains its successor" {
    for ([_]u16{ 2, 3 }) |successor| {
        var io: Fake = .{ .successor = successor };
        try testing.expect(try report(&io));
        // The start prompt disconnects before the arm write.
        try testing.expectEqual(successor, io.marker);
    }
}

pub fn invalid_window_failure() Failure {
    return .invalid_window;
}

test "accepted invalid WWDG window retains a check-specific report tag" {
    var io: Fake = .{};
    try retain_failure(&io, invalid_window_failure());
    const failure = std.enums.fromInt(Failure, io.marker).?;
    try testing.expectEqualStrings("invalid_window", @tagName(failure));
}

test "timeout after queueing first, middle or final retained line never replays it" {
    for (0..3) |line| {
        var io: DeliveryTest = .{ .disconnect_at = null, .timeout_after_queue = @intCast(line) };
        try testing.expectError(error.Timeout, deliver(&io, 3));
        io.timeout_after_queue = null;
        try deliver(&io, 3);
        try testing.expectEqual([3]u8{ 1, 1, 1 }, io.deliveries);
    }
}
