const std = @import("std");

pub const restore_lead_us = 2000;
pub const min_deep_us = 4000;
pub const min_light_us = 10;
pub const busy_recheck_us = 1000;
pub const max_overrun_us = 150_000;
pub const longest_us = (1 << 30) * 1_000_000 / 32_768;

pub const Mode = enum { em1, em2 };
pub const Depth = enum { awake, em1, em2 };
pub const Reason = enum { ready, deadline, pin, interrupt, limit };
pub const End = struct {
    us: u64,
    reason: Reason,

    pub fn from_call(now: u64, until: ?u64) End {
        const limit = now +| longest_us;
        if (until) |deadline| {
            if (deadline <= limit) return .{ .us = deadline, .reason = .deadline };
        }
        return .{ .us = limit, .reason = .limit };
    }
};

pub const Hold = enum { none, debug_window, low_frequency_clock, too_short, radio, peripheral };
pub const Part = struct { depth: Mode, until: u64, held_by: Hold };
pub const Conditions = struct {
    mode: Mode = .em2,
    radio: bool = false,
    debug_until: u64 = 0,
    lf_ready: bool = true,
    busy: bool = false,
};

pub fn choose(now: u64, end: End, conditions: Conditions) Part {
    if (conditions.mode == .em1) return .{ .depth = .em1, .until = end.us, .held_by = .none };
    if (conditions.radio) return .{ .depth = .em1, .until = end.us, .held_by = .radio };
    if (now < conditions.debug_until)
        return .{ .depth = .em1, .until = @min(end.us, conditions.debug_until), .held_by = .debug_window };
    if (!conditions.lf_ready)
        return .{ .depth = .em1, .until = end.us, .held_by = .low_frequency_clock };
    if (conditions.busy)
        return .{ .depth = .em1, .until = @min(end.us, now +| busy_recheck_us), .held_by = .peripheral };
    if (end.us -| now < min_deep_us)
        return .{ .depth = .em1, .until = end.us, .held_by = .too_short };
    return .{ .depth = .em2, .until = end.us - restore_lead_us, .held_by = .none };
}

pub fn light_can_wait(now: u64, until: u64) bool {
    return until -| now >= min_light_us;
}

// RM §15.3.3: a compare match takes effect one tick later.
pub fn compare_value(target: u32) u32 {
    return target -% 1;
}

pub fn wake_tick(counter: u32, remaining_us: u64) u32 {
    std.debug.assert(remaining_us <= longest_us);
    return counter +% @as(u32, @intCast(remaining_us * 32_768 / 1_000_000));
}

pub fn target_live(counter: u32, target: u32) bool {
    const distance = target -% counter;
    return distance >= 3 and distance < 1 << 31;
}

pub fn elapsed_us(start: u32, finish: u32) u64 {
    return (@as(u64, finish -% start) * 1_000_000 + 16_384) / 32_768;
}

// RM §16.3.5 and Table 16.1: 32-bit compare and LFXO divided by 32.
pub fn burtc_ticks(us: u64) error{ TooShort, TooLong }!u32 {
    const max_us = @as(u64, std.math.maxInt(u32)) * 1_000_000 / 1024;
    if (us > max_us) return error.TooLong;
    const counts = (us * 1024 + 999_999) / 1_000_000;
    if (counts < 10) return error.TooShort;
    return @intCast(counts);
}

pub fn burtc_target_live(count: u32, target: u32, matched: bool) bool {
    return !matched and target -| count >= 2;
}

pub fn debug_window_us(cause: u32, window_ms: u32) u64 {
    const known = @import("reset_causes.zig").decode(cause);
    // RM §12.5.16: POR, PIN and SYSREQ. Startup can turn an unknown cause
    // into SYSREQ, so give software resets the same recovery window.
    return if (known == 0 or known & ((1 << 6) | 3) != 0) @as(u64, window_ms) * 1000 else 0;
}

pub fn foreground(ipsr: u32, primask: u32, faultmask: u32, basepri: u32) bool {
    return (ipsr | primask | faultmask | basepri) == 0;
}

pub fn allows_low_voltage(low_power: bool, radio: bool) bool {
    return !low_power and !radio;
}

pub const RetainedHeader = struct {
    metadata: u32,
    checksum: u32,

    pub fn init(version: u8, bytes: []const u8) RetainedHeader {
        const metadata = 0x4d47_0000 | (@as(u32, version) << 8) | @as(u32, @intCast(bytes.len));
        var crc = std.hash.Crc32.init();
        crc.update(&@as([4]u8, @bitCast(metadata)));
        crc.update(bytes);
        return .{ .metadata = metadata, .checksum = crc.final() };
    }

    pub fn valid(self: RetainedHeader, version: u8, bytes: []const u8) bool {
        const expected = init(version, bytes);
        return self.metadata == expected.metadata and self.checksum == expected.checksum;
    }
};

test "end bounds every depth" {
    const rows: []const Conditions = &.{
        .{ .mode = .em1 },      .{ .radio = true }, .{ .debug_until = longest_us },
        .{ .lf_ready = false }, .{ .busy = true },  .{},
    };
    for (rows) |conditions| {
        for ([_]u64{ longest_us - 1, longest_us, longest_us + 1 }) |until| {
            const end = End.from_call(0, until);
            try std.testing.expectEqual(@min(until, longest_us), end.us);
            try std.testing.expectEqual(if (until <= longest_us) Reason.deadline else .limit, end.reason);
            const part = choose(0, end, conditions);
            const expected = if (conditions.busy) busy_recheck_us else if (part.depth == .em2) end.us - restore_lead_us else end.us;
            try std.testing.expectEqual(expected, part.until);
        }
    }
    const end = End.from_call(0, min_deep_us - 1);
    try std.testing.expectEqual(Part{ .depth = .em1, .until = end.us, .held_by = .too_short }, choose(0, end, .{}));
}

test "limit is fixed at the call" {
    const start = 100;
    const end = End.from_call(start, null);
    const lead = choose(start, end, .{});
    try std.testing.expectEqual(start + longest_us - restore_lead_us, lead.until);
    const tail = choose(lead.until, end, .{});
    try std.testing.expectEqual(start + longest_us, tail.until);
    try std.testing.expectEqual(Reason.limit, end.reason);
}

test "deadline before LFXO is ready" {
    const end = End.from_call(0, 50);
    try std.testing.expectEqual(Part{ .depth = .em1, .until = 50, .held_by = .low_frequency_clock }, choose(0, end, .{ .lf_ready = false }));
}

test "deadline passes while arming EM1" {
    try std.testing.expect(light_can_wait(90, 100));
    try std.testing.expect(!light_can_wait(91, 100));
    try std.testing.expect(!light_can_wait(101, 100));
}

test "wake tick across the wrap" {
    try std.testing.expectEqual(@as(u32, 0x10), wake_tick(0xffff_fff0, 1000));
    try std.testing.expectEqual(@as(u32, 0x0f), compare_value(0x10));
    try std.testing.expectEqual(@as(u32, 0xffff_ffff), compare_value(0));
    try std.testing.expect(target_live(0xffff_ffff, 2));
    try std.testing.expect(!target_live(0, 2));
    try std.testing.expect(!target_live(3, 2));
    try std.testing.expect(!target_live(0, 1 << 31));
}

test "elapsed time" {
    try std.testing.expectEqual(@as(u64, 0), elapsed_us(7, 7));
    try std.testing.expectEqual(@as(u64, 31), elapsed_us(0xffff_ffff, 0));
    try std.testing.expectEqual(@as(u64, 61), elapsed_us(0xffff_ffff, 1));
    try std.testing.expectEqual(@as(u64, 1_000_000), elapsed_us(0xffff_fff0, 0x7ff0));
    try std.testing.expectEqual(longest_us, elapsed_us(1, 1 + (1 << 30)));
}

test "BURTC range" {
    try std.testing.expectError(error.TooShort, burtc_ticks(0));
    try std.testing.expectError(error.TooShort, burtc_ticks(8789));
    try std.testing.expectEqual(@as(u32, 10), try burtc_ticks(8790));
    try std.testing.expectEqual(std.math.maxInt(u32), try burtc_ticks(4_194_303_999_023));
    try std.testing.expectError(error.TooLong, burtc_ticks(4_194_303_999_024));
    try std.testing.expectError(error.TooLong, burtc_ticks(std.math.maxInt(u64)));
    try std.testing.expect(burtc_target_live(8, 10, false));
    try std.testing.expect(!burtc_target_live(9, 10, false));
    try std.testing.expect(!burtc_target_live(0, 10, true));
}

test "retained words are checked" {
    const payload: [120]u8 = @splat(0x55);
    const header = RetainedHeader.init(5, &payload);
    try std.testing.expect(header.valid(5, &payload));
    try std.testing.expect(!header.valid(6, &payload));
    try std.testing.expect(!header.valid(5, payload[0..119]));
    for (0..32) |bit| {
        const mask = @as(u32, 1) << @intCast(bit);
        try std.testing.expect(!(RetainedHeader{ .metadata = header.metadata ^ mask, .checksum = header.checksum }).valid(5, &payload));
        try std.testing.expect(!(RetainedHeader{ .metadata = header.metadata, .checksum = header.checksum ^ mask }).valid(5, &payload));
    }
    for (0..payload.len * 8) |bit| {
        var damaged = payload;
        damaged[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        try std.testing.expect(!header.valid(5, &damaged));
    }
}

test "debug window by reset cause" {
    try std.testing.expectEqual(@as(u64, 1_000_000), debug_window_us(0, 1000));
    for (0..14) |bit| {
        const expected: u64 = if (bit < 2 or bit == 6 or bit == 12) 1_000_000 else 0;
        try std.testing.expectEqual(expected, debug_window_us(@as(u32, 1) << @intCast(bit), 1000));
    }
}

test "radio holds EM1" {
    const end = End.from_call(0, 10_000);
    try std.testing.expectEqual(Part{ .depth = .em1, .until = 10_000, .held_by = .radio }, choose(0, end, .{ .radio = true }));
}

test "context and voltage are refused" {
    try std.testing.expect(foreground(0, 0, 0, 0));
    try std.testing.expect(!foreground(1, 0, 0, 0));
    try std.testing.expect(!foreground(0, 1, 0, 0));
    try std.testing.expect(!foreground(0, 0, 1, 0));
    try std.testing.expect(!foreground(0, 0, 0, 1));
    try std.testing.expect(allows_low_voltage(false, false));
    try std.testing.expect(!allows_low_voltage(true, false));
    try std.testing.expect(!allows_low_voltage(false, true));
}

test "watchdog reserve" {
    const reserve = max_overrun_us + 1000;
    const now = 200;
    for ([_]u32{ reserve - 1, reserve, reserve + 1 }) |period| {
        const feed_by = now + (period -| reserve);
        try std.testing.expect(!light_can_wait(now, End.from_call(now, feed_by).us));
    }
    try std.testing.expect(!light_can_wait(now, End.from_call(now, now - 1).us));
}

pub const Rule = enum { synchronous, engine, transmits, runs, continues, power };

const Peripheral = @import("ownership_peripheral.zig").Peripheral;

pub fn rule(instance: Peripheral) Rule {
    return switch (instance) {
        .I2C0, .I2C1, .IADC0, .MSC => .synchronous,
        .SEMAILBOX, .RADIOAES => .engine,
        .USART0, .EUSART0, .EUSART1 => .transmits,
        .TIMER0, .TIMER2, .TIMER3, .TIMER4 => .runs,
        .WDOG0 => .continues,
        .TIMER1, .SYSRTC0, .LFXO, .BURTC, .BURAM => .power,
    };
}

pub const WakeRoute = union(enum) { exti: u4, em4: u4 };
pub const WakeAssignment = struct { route: WakeRoute, em4: ?u4 };

/// EFR32MG24 DS Table 6.5 and RM §24.3.10.1.
pub fn assign_wake_pin(port: u2, index: u4, em4: bool, used_exti: *u16) error{ NoWakeRoute, NoExtiLine }!WakeAssignment {
    const channel: ?u4 = switch (port) {
        0 => if (index == 5) 0 else null,
        1 => switch (index) {
            1 => 3,
            3 => 4,
            else => null,
        },
        2 => switch (index) {
            0 => 6,
            5 => 7,
            7 => 8,
            else => null,
        },
        3 => switch (index) {
            2 => 9,
            5 => 10,
            else => null,
        },
    };
    if (em4 and channel == null) return error.NoWakeRoute;
    const em4_channel = if (em4) channel else null;
    if (port >= 2) return .{ .route = .{ .em4 = channel orelse return error.NoWakeRoute }, .em4 = em4_channel };

    const group = index & 0xc;
    for (0..4) |offset| {
        const line = group + @as(u4, @intCast(offset));
        const bit = @as(u16, 1) << line;
        if (used_exti.* & bit == 0) {
            used_exti.* |= bit;
            return .{ .route = .{ .exti = line }, .em4 = em4_channel };
        }
    }
    return error.NoExtiLine;
}

test "wake pin assignment" {
    var used: u16 = 0;
    try std.testing.expectEqual(@as(u4, 0), (try assign_wake_pin(0, 3, false, &used)).route.exti);
    try std.testing.expectEqual(@as(u4, 1), (try assign_wake_pin(1, 0, false, &used)).route.exti);
    try std.testing.expectEqual(@as(u4, 2), (try assign_wake_pin(0, 2, false, &used)).route.exti);
    try std.testing.expectEqual(@as(u4, 3), (try assign_wake_pin(1, 1, false, &used)).route.exti);
    try std.testing.expectError(error.NoExtiLine, assign_wake_pin(1, 3, false, &used));
    const pa5 = try assign_wake_pin(0, 5, true, &used);
    try std.testing.expectEqual(@as(u4, 4), pa5.route.exti);
    try std.testing.expectEqual(@as(?u4, 0), pa5.em4);
    const pc0 = try assign_wake_pin(2, 0, false, &used);
    try std.testing.expectEqual(@as(u4, 6), pc0.route.em4);
    try std.testing.expectEqual(@as(?u4, null), pc0.em4);
    const pd2 = try assign_wake_pin(3, 2, true, &used);
    try std.testing.expectEqual(@as(u4, 9), pd2.route.em4);
    try std.testing.expectEqual(@as(?u4, 9), pd2.em4);
    try std.testing.expectError(error.NoWakeRoute, assign_wake_pin(2, 1, false, &used));
    try std.testing.expectError(error.NoWakeRoute, assign_wake_pin(0, 3, true, &used));
}

test "each condition holds the depth at EM1" {
    const end = End.from_call(0, 20_000);
    for ([_]Conditions{
        .{ .mode = .em1 }, .{ .radio = true }, .{ .debug_until = 3000 }, .{ .lf_ready = false }, .{ .busy = true },
    }) |conditions| {
        try std.testing.expectEqual(Mode.em1, choose(0, end, conditions).depth);
    }
    const short = End.from_call(0, min_deep_us - 1);
    try std.testing.expectEqual(Mode.em1, choose(0, short, .{}).depth);
    try std.testing.expectEqual(Mode.em2, choose(0, end, .{}).depth);
}

test "busy engine holds EM1 until it answers" {
    const end = End.from_call(0, 10_000);
    const busy = choose(0, end, .{ .busy = true });
    try std.testing.expectEqual(Part{ .depth = .em1, .until = busy_recheck_us, .held_by = .peripheral }, busy);
    try std.testing.expectEqual(Mode.em1, choose(busy.until, end, .{ .busy = true }).depth);
    try std.testing.expectEqual(Mode.em2, choose(busy.until, end, .{}).depth);
}

test "peripheral rules remain exhaustive" {
    for (std.enums.values(Peripheral)) |instance| {
        _ = rule(instance);
    }
}

pub fn transmitter_busy(enabled: bool, idle: bool, queued: u32) bool {
    return enabled and (!idle or queued != 0);
}

test "serial transmitter state from reset to completion" {
    try std.testing.expect(!transmitter_busy(false, true, 0));
    try std.testing.expect(!transmitter_busy(true, true, 0));
    try std.testing.expect(transmitter_busy(true, false, 0));
    try std.testing.expect(transmitter_busy(true, true, 1));
    try std.testing.expect(!transmitter_busy(true, true, 0));
}

test "MG24B220F1536IM48 wake routes" {
    // Device header GPIO_EM4WU*_PORT and _PIN and DS Table 6.5.
    const expected = [4][16]?u4{
        .{ null, null, null, null, null, 0, null, null, null, null, null, null, null, null, null, null },
        .{ null, 3, null, 4, null, null, null, null, null, null, null, null, null, null, null, null },
        .{ 6, null, null, null, null, 7, null, 8, null, null, null, null, null, null, null, null },
        .{ null, null, 9, null, null, 10, null, null, null, null, null, null, null, null, null, null },
    };
    for (expected, 0..) |row, port| for (row, 0..) |channel, pin| {
        for ([_]bool{ false, true }) |em4| {
            var used: u16 = 0;
            const assignment = assign_wake_pin(@intCast(port), @intCast(pin), em4, &used);
            if ((em4 or port >= 2) and channel == null) {
                try std.testing.expectError(error.NoWakeRoute, assignment);
            } else {
                const route = try assignment;
                try std.testing.expectEqual(if (em4) channel else null, route.em4);
                if (port >= 2) {
                    try std.testing.expectEqual(channel.?, route.route.em4);
                } else {
                    try std.testing.expectEqual(@as(u4, @intCast(pin & 12)), route.route.exti);
                }
            }
        }
    };
}
