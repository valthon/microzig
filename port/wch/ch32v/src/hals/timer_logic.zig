const std = @import("std");

pub const Instance = enum { tim1, tim2, tim3, tim4, tim5, tim6, tim7, tim8, tim9, tim10 };

// RM §14.3.10 Table 14-2 and §15.3.8 Figure 15-2.
// TIM2 ITR1 has no unambiguous timer source (RM §10.3.2.2).
pub fn shared_itr(slave: Instance, index: u2) bool {
    return slave == .tim2 and index == 1;
}
pub fn itr_source(slave: Instance, index: u2) ?Instance {
    const sources: [4]?Instance = switch (slave) {
        .tim1 => .{ .tim5, .tim2, .tim3, .tim4 },
        .tim2 => .{ .tim1, null, .tim3, .tim4 },
        .tim3 => .{ .tim1, .tim2, .tim5, .tim4 },
        .tim4 => .{ .tim1, .tim2, .tim3, .tim8 },
        .tim5 => .{ .tim2, .tim3, .tim4, .tim8 },
        .tim8 => .{ .tim1, .tim2, .tim4, .tim5 },
        .tim9 => .{ .tim10, .tim5, .tim6, .tim7 },
        .tim10 => .{ .tim9, .tim2, .tim4, .tim5 },
        .tim6, .tim7 => return null,
    };
    return sources[index];
}

pub fn itr_index(slave: Instance, master: Instance) ?u2 {
    for (0..4) |i| {
        if (itr_source(slave, @intCast(i)) == master) return @intCast(i);
    }
    return null;
}

pub const Dividers = struct { prescaler: u16, period: u32 };

/// Edge-aligned PWM with exactly resolution steps. Round the input divider
/// to the nearest integer and reject frequencies outside its representable range.
pub fn frequency(clock: u32, hz: u32, resolution: u32, max_period: u32) error{OutOfRange}!Dividers {
    if (hz == 0 or resolution < 2 or resolution - 1 > max_period) return error.OutOfRange;
    const requested = @as(u64, hz) * resolution;
    if (requested > clock or requested *| 65_536 < clock) return error.OutOfRange;
    const divisor = (@as(u64, clock) + requested / 2) / requested;
    return .{ .prescaler = @intCast(divisor - 1), .period = resolution - 1 };
}

/// Encode the shortest dead time at least as long as ticks (in tDTS units).
/// RM §14.4.18, DTG.
pub fn dead_time(ticks: u16) error{OutOfRange}!u8 {
    if (ticks <= 127) return @intCast(ticks);
    if (ticks <= 254) return 0x80 | @as(u8, @intCast((ticks + 1) / 2 - 64));
    if (ticks <= 504) return 0xc0 | @as(u8, @intCast((ticks + 7) / 8 - 32));
    if (ticks <= 1008) return 0xe0 | @as(u8, @intCast((ticks + 15) / 16 - 32));
    return error.OutOfRange;
}

test "timer: prescaler and period use the requested frequency and resolution" {
    try std.testing.expectEqual(Dividers{ .prescaler = 47, .period = 999 }, try frequency(48_000_000, 1_000, 1000, 65535));
    try std.testing.expectEqual(Dividers{ .prescaler = 48, .period = 999 }, try frequency(48_500_000, 1_000, 1000, 65535));
    try std.testing.expectEqual(Dividers{ .prescaler = 65535, .period = 1 }, try frequency(131072, 1, 2, 65535));
    try std.testing.expectError(error.OutOfRange, frequency(131073, 1, 2, 65535));
    try std.testing.expectError(error.OutOfRange, frequency(48_000_000, 0, 1000, 65535));
    try std.testing.expectError(error.OutOfRange, frequency(48_000_000, 1_000, 0, 65535));
    try std.testing.expectError(error.OutOfRange, frequency(48_000_000, 1_000, 1, 65535));
    try std.testing.expectError(error.OutOfRange, frequency(48_000_000, 1, 65537, 65535));
    try std.testing.expectEqual(65536, (try frequency(48_000_000, 1, 65537, 0xffffffff)).period);
}

test "timer: dead-time encodes the four RM ranges and rounds upward" {
    for ([_]struct { ticks: u16, code: u8 }{
        .{ .ticks = 0, .code = 0 },       .{ .ticks = 127, .code = 0x7f },
        .{ .ticks = 128, .code = 0x80 },  .{ .ticks = 129, .code = 0x81 },
        .{ .ticks = 254, .code = 0xbf },  .{ .ticks = 255, .code = 0xc0 },
        .{ .ticks = 504, .code = 0xdf },  .{ .ticks = 505, .code = 0xe0 },
        .{ .ticks = 1008, .code = 0xff },
    }) |step| try std.testing.expectEqual(step.code, try dead_time(step.ticks));
    try std.testing.expectError(error.OutOfRange, dead_time(1009));
}

test "timer: ITR table resolves directional connections and basic timers have none" {
    try std.testing.expectEqual(.tim1, itr_source(.tim3, 0));
    try std.testing.expectEqual(.tim5, itr_source(.tim1, 0));
    try std.testing.expectEqual(null, itr_source(.tim2, 1));
    try std.testing.expectEqual(null, itr_index(.tim2, .tim8));
    try std.testing.expect(shared_itr(.tim2, 1));
    try std.testing.expect(!shared_itr(.tim3, 1));
    try std.testing.expectEqual(2, itr_index(.tim9, .tim6));
    try std.testing.expectEqual(3, itr_index(.tim5, .tim8));
    try std.testing.expectEqual(null, itr_index(.tim3, .tim8));
    try std.testing.expectEqual(null, itr_source(.tim6, 0));
}

pub const CaptureOutcome = enum { pending, complete, overcapture, failed, expired };

pub fn CaptureResult(comptime Counter: type) type {
    return struct {
        reference: Counter,
        samples: []const Counter,

        pub fn from_staging(staging: []const Counter) @This() {
            return .{ .reference = staging[0], .samples = staging[1..] };
        }
    };
}

pub fn capture_poll(bus: anytype, deadline: anytype) CaptureOutcome {
    // RM §11.2.1: DMA stores the sample before decrementing CNTR.
    const remaining = bus.remaining();
    const overcapture = bus.overcapture();
    const failed = bus.failed();
    return capture_outcome(remaining, overcapture, failed, deadline.expired());
}

pub fn capture_outcome(remaining: u16, overcapture: bool, failed: bool, expired: bool) CaptureOutcome {
    if (remaining != 0 and failed) return .failed;
    if (overcapture) return .overcapture;
    if (remaining == 0) return .complete;
    if (expired) return .expired;
    return .pending;
}

test "timer: capture poll precedence" {
    try std.testing.expectEqual(.failed, capture_outcome(2, true, true, true));
    try std.testing.expectEqual(.overcapture, capture_outcome(0, true, false, true));
    try std.testing.expectEqual(.complete, capture_outcome(0, false, false, true));
    try std.testing.expectEqual(.expired, capture_outcome(2, false, false, true));
    try std.testing.expectEqual(.pending, capture_outcome(1, false, false, false));
}

test "timer: capture trace reads CNTR then INTFR and never revisits overcapture" {
    const Fake = struct {
        count: u16,
        flags: bool = false,
        transfer_error: bool = false,
        step: u8 = 0,

        pub fn remaining(self: *@This()) u16 {
            std.debug.assert(self.step == 0);
            self.step = 1;
            return self.count;
        }

        pub fn overcapture(self: *@This()) bool {
            std.debug.assert(self.step == 1);
            self.step = 2;
            const sampled = self.flags;
            self.flags = true;
            return sampled;
        }

        pub fn failed(self: *@This()) bool {
            std.debug.assert(self.step == 2);
            self.step = 3;
            return self.transfer_error;
        }

        pub fn expired(self: *@This()) bool {
            std.debug.assert(self.step == 3);
            return true;
        }
    };
    var completed: Fake = .{ .count = 0 };
    try std.testing.expectEqual(.complete, capture_poll(&completed, &completed));
    try std.testing.expect(completed.flags);
    var overwrite: Fake = .{ .count = 0, .flags = true };
    try std.testing.expectEqual(.overcapture, capture_poll(&overwrite, &overwrite));
    var fault: Fake = .{ .count = 1, .flags = true, .transfer_error = true };
    try std.testing.expectEqual(.failed, capture_poll(&fault, &fault));
    var partial: Fake = .{ .count = 1 };
    try std.testing.expectEqual(.expired, capture_poll(&partial, &partial));
}

test "timer: both input levels preserve the first DMA word as phase reference" {
    const samples = [_][3]u16{ .{ 110, 1000, 2000 }, .{ 1000, 2000, 3000 } };
    for (&samples) |*staging| {
        const result = CaptureResult(u16).from_staging(staging);
        try std.testing.expectEqual(staging[0], result.reference);
        try std.testing.expectEqualSlices(u16, staging[1..], result.samples);
        try std.testing.expectEqual(1000, result.samples[1] -% result.samples[0]);
    }
}

pub const Reg = enum(u5) {
    ctlr1,
    ctlr2,
    smcfgr,
    dmaintenr,
    intfr,
    swevgr,
    chctlr1,
    chctlr2,
    ccer,
    cnt,
    psc,
    atrlr,
    rptcr,
    ch1cvr,
    ch2cvr,
    ch3cvr,
    ch4cvr,
    bdtr,
    dmacfgr,
    dmaadr,
};

pub fn burst_range_allowed(first: Reg, n: u5, advanced_timer: bool, to_timer: bool) bool {
    const begin: u6 = @backingInt(first);
    const end = begin + n;
    if (end > @backingInt(Reg.dmacfgr) or (!advanced_timer and end > @backingInt(Reg.bdtr)) or
        (!advanced_timer and begin <= @backingInt(Reg.rptcr) and end > @backingInt(Reg.rptcr)))
        return false;
    const write_only = @backingInt(Reg.swevgr);
    if (!to_timer and begin <= write_only and end > write_only) return false;
    if (to_timer and (begin < @backingInt(Reg.atrlr) or end > @backingInt(Reg.bdtr)))
        return false;
    return true;
}

pub fn compare_writable(channel_mode: u8) bool {
    const input_selection = channel_mode & 0b11;
    const preload = channel_mode & (1 << 3) != 0;
    return input_selection == 0 and preload;
}

test "timer: burst read excludes the write-only software event register" {
    for ([_]bool{ false, true }) |advanced_timer| {
        try std.testing.expect(!burst_range_allowed(.swevgr, 1, advanced_timer, false));
        try std.testing.expect(!burst_range_allowed(.intfr, 3, advanced_timer, false));
        try std.testing.expect(burst_range_allowed(.intfr, 1, advanced_timer, false));
    }
}

test "timer: CCR writes require output mode and preload" {
    try std.testing.expect(compare_writable(0x68));
    try std.testing.expect(!compare_writable(0));
    try std.testing.expect(!compare_writable(0x60));
    for ([_]u8{ 1, 2, 3, 0xf1 }) |mode|
        try std.testing.expect(!compare_writable(mode));
}

pub fn validate_burst_values(first: Reg, n: u5, data: []const u16) error{OutOfRange}!void {
    const start_index = @backingInt(first);
    for ([_]Reg{ .atrlr, .rptcr }) |reg| {
        const slot = @backingInt(reg);
        if (slot < start_index) continue;
        var index: usize = slot - start_index;
        if (index >= n) continue;
        while (index < data.len) : (index += n) {
            const value = data[index];
            if (reg == .atrlr and value == 0) return error.OutOfRange;
            // RM §14.4.13: REP is eight bits; the high bits are reserved.
            if (reg == .rptcr and value > std.math.maxInt(u8)) return error.OutOfRange;
        }
    }
}

test "timer: RPTCR rejects reserved bits in a single slot and in later bursts" {
    try std.testing.expectError(error.OutOfRange, validate_burst_values(.rptcr, 1, &.{256}));
    try std.testing.expectError(error.OutOfRange, validate_burst_values(.atrlr, 3, &.{ 100, 255, 5, 100, 256, 5 }));
    try validate_burst_values(.rptcr, 1, &.{ 0, 255 });
    try validate_burst_values(.atrlr, 3, &.{ 100, 255, 256 });
}

pub fn stop_counter(bus: anytype, comptime basic: bool) void {
    if (!basic and bus.slave_trigger()) {
        bus.disable_slave();
        bus.disable_counter();
    } else {
        bus.disable_counter();
        if (!basic) bus.disable_slave();
    }
    if (bus.counter_enabled()) bus.disable_counter();
}

test "timer: stop cannot add ticks by switching a running counter to its internal clock" {
    const Fake = struct {
        running: bool = true,
        count: u16 = 42,
        pub fn slave_trigger(_: *@This()) bool {
            return false;
        }
        pub fn counter_enabled(self: *@This()) bool {
            return self.running;
        }
        pub fn disable_slave(self: *@This()) void {
            if (self.running) self.count += 1;
        }
        pub fn disable_counter(self: *@This()) void {
            self.running = false;
        }
    };
    var bus: Fake = .{};
    stop_counter(&bus, false);
    try std.testing.expectEqual(42, bus.count);
    try std.testing.expect(!bus.running);
}

test "timer: TRGI between stop writes cannot leave CEN set" {
    const Fake = struct {
        trigger: bool = true,
        running: bool = true,
        pub fn slave_trigger(self: *@This()) bool {
            return self.trigger;
        }
        pub fn counter_enabled(self: *@This()) bool {
            return self.running;
        }
        pub fn disable_slave(self: *@This()) void {
            self.trigger = false;
        }
        pub fn disable_counter(self: *@This()) void {
            self.running = false;
            // TRGI arrives before the next register access.
            if (self.trigger) self.running = true;
        }
    };
    var bus: Fake = .{};
    stop_counter(&bus, false);
    try std.testing.expect(!bus.running);
}
