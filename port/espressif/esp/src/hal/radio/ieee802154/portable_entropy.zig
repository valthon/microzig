//! Internal energy-detection arm used as a checked RNG noise source.
const std = @import("std");

pub const enabled = if (@import("builtin").is_test)
    @hasDecl(@import("portable-host-options"), "entropy") and @import("portable-host-options").entropy
else
    @hasDecl(@import("root"), "rng_sar_entropy") and @import("root").rng_sar_entropy;

// The ramp is the vendor's constant, provisional until GAP-ramp. The MAC
// watchdog separately accounts for it and a service guard.
pub const ramp_us = 146;
pub const duration_us = 2400;
pub const retry_us = 100_000;

pub const End = enum { complete, aborted, coex_refused, stopped, fault };
pub const EnableError = error{ Busy, CallbackBusy, RouteOccupied, HardwareFault };
pub const Arm = struct {
    generation: u32,
    started: ?u64 = null,

    pub fn ready(arm: Arm, generation: u32, now: u64, ed_done: bool, rx_abort: bool) bool {
        const started = arm.started orelse return false;
        const elapsed = now -% started;
        return arm.generation == generation and elapsed >= ramp_us and elapsed < duration_us and !ed_done and !rx_abort;
    }
};

pub fn put_word(output: []u8, word: u32) []u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, word, .little);
    const count = @min(bytes.len, output.len);
    @memcpy(output[0..count], bytes[0..count]);
    return output[count..];
}

/// Each D entry is a fresh chance to use SAR or borrow an RF lease.
/// A Busy is ended by another context: a peer start's task, the admission
/// worker or Resolve. `source.wait_busy()` lets that context run before the
/// retry and returns false where it cannot run, which ends the draw.
pub fn fill(source: anytype, output: []u8, initially_disabled: bool) bool {
    var remaining = output;
    var borrowed = false;
    defer if (borrowed) {
        _ = source.disable_entropy_rf();
    };
    var disabled = initially_disabled;
    var spent: u64 = 0;
    var active = false;
    var added_word = false;
    while (remaining.len != 0 or active) {
        if (disabled) {
            remaining = source.fill_from_sar(remaining);
            if (remaining.len == 0) return true;
            while (true) {
                source.enable_entropy_rf() catch |err| {
                    if (err == error.Busy and source.wait_busy()) continue;
                    return false;
                };
                break;
            }
            borrowed = true;
            disabled = false;
        }
        if (active and remaining.len != 0) if (source.read_arm_word()) |word| {
            remaining = put_word(remaining, word);
            added_word = true;
        };
        const end = source.arm_status(!active) catch |err| {
            if (err == error.Busy and source.wait_busy()) continue;
            return false;
        };
        if (end) |terminal| {
            active = false;
            if (terminal == .fault) {
                borrowed = false;
                disabled = true;
            }
            if (added_word) {
                spent = 0;
            } else if (terminal == .aborted or terminal == .fault) {
                spent += duration_us;
                if (spent >= retry_us) return false;
            }
            added_word = false;
        } else active = true;
    }
    return true;
}

test "entropy arm rejects ramp, terminal, stale generation and expired draws" {
    const arm: Arm = .{ .generation = 37, .started = 10 };
    try std.testing.expect(!arm.ready(37, 10 + ramp_us - 1, false, false));
    try std.testing.expect(arm.ready(37, 10 + ramp_us, false, false));
    try std.testing.expect(!arm.ready(37, 10 + ramp_us, true, false));
    try std.testing.expect(!arm.ready(37, 10 + ramp_us, false, true));
    try std.testing.expect(!arm.ready(38, 10 + ramp_us, false, false));
    try std.testing.expect(!arm.ready(37, 10 + duration_us, false, false));
}

test "step 2 disabled entropy falls back from checked SAR and releases RF on success or failure" {
    const Source = struct {
        now: u64 = 0,
        disabled: bool = true,
        sar_all: bool = false,
        fail_arm: bool = false,
        enabled_count: usize = 0,
        disabled_count: usize = 0,

        pub fn entropy_disabled(self: *const @This()) bool {
            return self.disabled;
        }
        pub fn fill_from_sar(self: *const @This(), bytes: []u8) []u8 {
            const remaining = put_word(bytes, 0x04030201);
            return if (self.sar_all) put_word(remaining, 0x08070605) else remaining;
        }
        pub fn enable_entropy_rf(self: *@This()) EnableError!void {
            self.enabled_count += 1;
            self.disabled = false;
        }
        pub fn disable_entropy_rf(self: *@This()) bool {
            self.disabled_count += 1;
            self.disabled = true;
            return true;
        }
        pub fn entropy_time(self: *const @This()) ?u64 {
            return self.now;
        }
        pub fn arm_status(self: *@This(), start: bool) error{ Busy, HardwareFault }!?End {
            if (start and self.fail_arm) return error.HardwareFault;
            if (start) return null;
            self.now += duration_us;
            return .complete;
        }
        pub fn wait_busy(_: *@This()) bool {
            return true;
        }
        pub fn read_arm_word(_: *const @This()) ?u32 {
            return 0x08070605;
        }
    };
    for ([_]enum { sar, fallback, failed }{ .sar, .fallback, .failed }) |mode| {
        var source: Source = .{ .sar_all = mode == .sar, .fail_arm = mode == .failed };
        var output: [7]u8 = @splat(0);
        try std.testing.expectEqual(mode != .failed, fill(&source, &output, true));
        const expected: []const u8 = if (mode == .failed) &.{ 1, 2, 3, 4, 0, 0, 0 } else &.{ 1, 2, 3, 4, 5, 6, 7 };
        try std.testing.expectEqualSlices(u8, expected, &output);
        try std.testing.expect(source.disabled);
        try std.testing.expectEqual(@intFromBool(mode != .sar), source.enabled_count);
        try std.testing.expectEqual(source.enabled_count, source.disabled_count);
    }
}

test "step 2 entropy deadline counts aborted arms but neither Busy nor coexistence refusals" {
    const Source = struct {
        now: u64 = 0,
        admission_calls: usize = 0,
        ends: usize = 0,
        aborts: usize,

        pub fn fill_from_sar(_: *const @This(), bytes: []u8) []u8 {
            return bytes;
        }
        pub fn enable_entropy_rf(_: *@This()) EnableError!void {
            return error.HardwareFault;
        }
        pub fn disable_entropy_rf(_: *@This()) bool {
            return true;
        }
        pub fn entropy_time(self: *const @This()) ?u64 {
            return self.now;
        }
        pub fn arm_status(self: *@This(), start: bool) error{ Busy, HardwareFault }!?End {
            if (start) {
                self.admission_calls += 1;
                if (self.admission_calls % 2 != 0) {
                    self.now += retry_us + 1;
                    return error.Busy;
                }
                return null;
            }
            self.ends += 1;
            if (self.ends == 1 or self.ends == 2) {
                self.now += retry_us * 2;
                return if (self.ends == 1) .complete else .coex_refused;
            }
            if (self.ends <= self.aborts + 2) {
                self.now += retry_us + duration_us;
                return .aborted;
            }
            return .complete;
        }
        pub fn wait_busy(_: *@This()) bool {
            return true;
        }
        pub fn read_arm_word(self: *const @This()) ?u32 {
            return if (self.ends == self.aborts + 2) 0x04030201 else null;
        }
    };
    const abort_limit = (retry_us + duration_us - 1) / duration_us;
    for ([_]usize{ abort_limit - 1, abort_limit }) |aborts| {
        var source: Source = .{ .aborts = aborts };
        var output: [4]u8 = @splat(0);
        const works = aborts < abort_limit;
        try std.testing.expectEqual(works, fill(&source, &output, false));
        try std.testing.expectEqual(aborts + 2 + @intFromBool(works), source.ends);
        try std.testing.expectEqualSlices(u8, if (works) &.{ 1, 2, 3, 4 } else &.{ 0, 0, 0, 0 }, &output);
    }
}

test "round 5 entropy reapplies the disabled cell after a settled fault" {
    const Source = struct {
        disabled: bool = false,
        faulted: bool = false,
        borrows: usize = 0,
        closes: usize = 0,
        pub fn entropy_disabled(self: *const @This()) bool {
            return self.disabled;
        }
        pub fn fill_from_sar(_: *const @This(), bytes: []u8) []u8 {
            return bytes;
        }
        pub fn enable_entropy_rf(self: *@This()) EnableError!void {
            self.borrows += 1;
            self.disabled = false;
        }
        pub fn disable_entropy_rf(self: *@This()) bool {
            self.closes += 1;
            self.disabled = true;
            return true;
        }
        pub fn arm_status(self: *@This(), start: bool) error{ Busy, InvalidState }!?End {
            if (start) return if (self.disabled) error.InvalidState else null;
            if (self.faulted) return .complete;
            self.faulted = true;
            self.disabled = true;
            return .fault;
        }
        pub fn wait_busy(_: *@This()) bool {
            return true;
        }
        pub fn read_arm_word(self: *const @This()) ?u32 {
            return if (self.faulted) 0x04030201 else null;
        }
    };
    var source: Source = .{};
    var bytes: [4]u8 = @splat(0);
    try std.testing.expect(fill(&source, &bytes, false));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &bytes);
    try std.testing.expectEqual(1, source.borrows);
    try std.testing.expectEqual(1, source.closes);
}

test "round 5 entropy retries only transient Enable Busy and preserves words after failed Disable" {
    const Source = struct {
        enable_calls: usize = 0,
        closes: usize = 0,
        enable_error: ?EnableError,
        pub fn fill_from_sar(_: *const @This(), bytes: []u8) []u8 {
            return bytes;
        }
        pub fn enable_entropy_rf(self: *@This()) EnableError!void {
            self.enable_calls += 1;
            if (self.enable_error) |err| {
                if (err == error.Busy and self.enable_calls == 2) return;
                return err;
            }
        }
        pub fn disable_entropy_rf(self: *@This()) bool {
            self.closes += 1;
            return false;
        }
        pub fn arm_status(_: *@This(), start: bool) error{ Busy, HardwareFault }!?End {
            return if (start) null else .complete;
        }
        pub fn wait_busy(_: *@This()) bool {
            return true;
        }
        pub fn read_arm_word(_: *const @This()) ?u32 {
            return 0x04030201;
        }
    };
    for ([_]EnableError{ error.Busy, error.CallbackBusy, error.HardwareFault }) |err| {
        var source: Source = .{ .enable_error = err };
        var bytes: [4]u8 = @splat(0);
        try std.testing.expectEqual(err == error.Busy, fill(&source, &bytes, true));
        try std.testing.expectEqual(if (err == error.Busy) @as(usize, 2) else 1, source.enable_calls);
        try std.testing.expectEqual(@as(usize, @intFromBool(err == error.Busy)), source.closes);
        try std.testing.expectEqualSlices(u8, if (err == error.Busy) &.{ 1, 2, 3, 4 } else &.{ 0, 0, 0, 0 }, &bytes);
    }
}

test "round 5 entropy charges faults returned by admission and never charges STOP" {
    const Source = struct {
        enables: usize = 0,
        closes: usize = 0,
        stops: usize,
        faults: usize,
        pub fn fill_from_sar(_: *const @This(), bytes: []u8) []u8 {
            return bytes;
        }
        pub fn enable_entropy_rf(self: *@This()) EnableError!void {
            self.enables += 1;
        }
        pub fn disable_entropy_rf(self: *@This()) bool {
            self.closes += 1;
            return true;
        }
        pub fn arm_status(self: *@This(), start: bool) error{ Busy, HardwareFault }!?End {
            if (!start) return .complete;
            if (self.stops != 0) {
                self.stops -= 1;
                return .stopped;
            }
            if (self.faults != 0) {
                self.faults -= 1;
                return .fault;
            }
            return null;
        }
        pub fn wait_busy(_: *@This()) bool {
            return true;
        }
        pub fn read_arm_word(_: *const @This()) ?u32 {
            return 0x04030201;
        }
    };
    const limit = (retry_us + duration_us - 1) / duration_us;
    for ([_]usize{ limit - 1, limit }) |faults| {
        var source: Source = .{ .stops = limit * 2, .faults = faults };
        var bytes: [4]u8 = @splat(0);
        try std.testing.expectEqual(faults < limit, fill(&source, &bytes, false));
        try std.testing.expectEqual(if (faults < limit) faults else faults - 1, source.enables);
        try std.testing.expectEqual(@as(usize, @intFromBool(faults < limit)), source.closes);
    }
}

test "entropy lets the context that ends a Busy run before each retry and gives up where it cannot" {
    const Site = enum { enable, arm };
    const Source = struct {
        site: Site,
        can_wait: bool,
        // A peer start or pause held by another context until it runs.
        held: bool = true,
        calls: usize = 0,
        waits: usize = 0,
        enables: usize = 0,
        closes: usize = 0,

        fn busy(self: *@This()) bool {
            self.calls += 1;
            return self.held;
        }
        pub fn fill_from_sar(_: *const @This(), bytes: []u8) []u8 {
            return bytes;
        }
        pub fn enable_entropy_rf(self: *@This()) EnableError!void {
            // Bound the regression on the old code, which retried without yielding.
            if (self.calls > 64) return error.HardwareFault;
            if (self.site == .enable and self.busy()) return error.Busy;
            self.enables += 1;
        }
        pub fn disable_entropy_rf(self: *@This()) bool {
            self.closes += 1;
            return true;
        }
        pub fn arm_status(self: *@This(), start: bool) error{ Busy, HardwareFault }!?End {
            if (self.calls > 64) return error.HardwareFault;
            if (!start) return .complete;
            if (self.site == .arm and self.busy()) return error.Busy;
            return null;
        }
        pub fn wait_busy(self: *@This()) bool {
            self.waits += 1;
            if (!self.can_wait) return false;
            self.held = false;
            return true;
        }
        pub fn read_arm_word(_: *const @This()) ?u32 {
            return 0x04030201;
        }
    };
    for ([_]Site{ .enable, .arm }) |site| {
        for ([_]bool{ true, false }) |can_wait| {
            var source: Source = .{ .site = site, .can_wait = can_wait };
            var bytes: [4]u8 = @splat(0);
            try std.testing.expectEqual(can_wait, fill(&source, &bytes, true));
            try std.testing.expectEqual(1, source.waits);
            try std.testing.expectEqual(@as(usize, if (can_wait) 2 else 1), source.calls);
            try std.testing.expectEqualSlices(u8, if (can_wait) &.{ 1, 2, 3, 4 } else &.{ 0, 0, 0, 0 }, &bytes);
            try std.testing.expectEqual(source.enables, source.closes);
        }
    }
}
