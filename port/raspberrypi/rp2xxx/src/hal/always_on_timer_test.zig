const std = @import("std");
const timer = @import("always_on_timer.zig");

const Access = struct {
    kind: enum { read, write, set, clear },
    register: []const u8,
    value: u32,
};

var remaining: []const Access = &.{};

fn access(kind: @FieldType(Access, "kind"), register: []const u8) Access {
    if (remaining.len == 0) std.debug.panic("Unexpected {t} of {s}", .{ kind, register });
    const expected = remaining[0];
    remaining = remaining[1..];
    std.testing.expectEqual(expected.kind, kind) catch @panic("Wrong MMIO access type");
    std.testing.expectEqualStrings(expected.register, register) catch @panic("Wrong MMIO register");
    return expected;
}

pub fn SimulatedMmio(comptime Register: type) type {
    return struct {
        pub fn read(comptime reg: Register) u32 {
            return access(.read, @tagName(reg)).value;
        }

        pub fn write(comptime reg: Register, value: u32) void {
            check_write(.write, reg, value);
        }

        pub fn set_bits(comptime reg: Register, value: u32) void {
            check_write(.set, reg, value);
        }

        pub fn clear_bits(comptime reg: Register, value: u32) void {
            check_write(.clear, reg, value);
        }

        fn check_write(kind: @FieldType(Access, "kind"), comptime reg: Register, value: u32) void {
            const expected = access(kind, @tagName(reg));
            std.testing.expectEqual(expected.value, value) catch @panic("Wrong MMIO write value");
        }
    };
}

test "aon get_time tear" {
    remaining = &.{
        .{ .kind = .read, .register = "READ_TIME_UPPER", .value = 7 },
        .{ .kind = .read, .register = "READ_TIME_LOWER", .value = 0xffff_ffff },
        .{ .kind = .read, .register = "READ_TIME_UPPER", .value = 8 },
        .{ .kind = .read, .register = "READ_TIME_LOWER", .value = 1 },
        .{ .kind = .read, .register = "READ_TIME_UPPER", .value = 8 },
    };
    try std.testing.expectEqual(@as(u64, 0x8_0000_0001), timer.get_time());
    try std.testing.expectEqual(0, remaining.len);
}

test "aon writes never reload" {
    var control: timer.Timer = .{};
    remaining = &.{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0300 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0400 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_2000 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_2000 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0009_0052 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0002 },
        .{ .kind = .read, .register = "READ_TIME_UPPER", .value = 0x1234_5678 },
        .{ .kind = .read, .register = "READ_TIME_LOWER", .value = 0x9abc_def0 },
        .{ .kind = .read, .register = "READ_TIME_UPPER", .value = 0x1234_5678 },
        .{ .kind = .write, .register = "SET_TIME_15TO0", .value = 0x5afe_def0 },
        .{ .kind = .write, .register = "SET_TIME_31TO16", .value = 0x5afe_9abc },
        .{ .kind = .write, .register = "SET_TIME_47TO32", .value = 0x5afe_5678 },
        .{ .kind = .write, .register = "SET_TIME_63TO48", .value = 0x5afe_1234 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0009_0050 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0009_0050 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_2300 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0400 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0002 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0004_0052 },
    };
    control.set_clock_source(.gpio_1khz);
    control.set_use_1hz_clock(true);
    control.set_use_1hz_clock(false);
    timer.disable();
    timer.disable();
    control.enable();
    control.enable();
    try std.testing.expectEqual(0, remaining.len);
}

test "aon set_time stops first" {
    var control: timer.Timer = .{};
    const words = [_]Access{
        .{ .kind = .write, .register = "SET_TIME_15TO0", .value = 0x5afe_0001 },
        .{ .kind = .write, .register = "SET_TIME_31TO16", .value = 0x5afe_0002 },
        .{ .kind = .write, .register = "SET_TIME_47TO32", .value = 0x5afe_0003 },
        .{ .kind = .write, .register = "SET_TIME_63TO48", .value = 0x5afe_0004 },
    };
    remaining = &([_]Access{
        .{ .kind = .read, .register = "TIMER", .value = 0x50 },
    } ++ words);
    control.set_time(0x0004_0003_0002_0001);
    try std.testing.expectEqual(0, remaining.len);

    remaining = &([_]Access{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0500 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0200 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_2000 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0002_0052 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0002 },
    } ++ words ++ [_]Access{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0500 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_2200 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0002 },
    });
    control.set_clock_source(.xosc);
    control.set_use_1hz_clock(true);
    control.set_time(0x0004_0003_0002_0001);
    try std.testing.expectEqual(0, remaining.len);

    remaining = &([_]Access{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_2000 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0009_0052 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0002 },
    } ++ words ++ [_]Access{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_2500 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0200 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0002 },
    });
    control.set_use_1hz_clock(false);
    control.set_time(0x0004_0003_0002_0001);
    try std.testing.expectEqual(0, remaining.len);
}

test "aon alarm write order" {
    remaining = &.{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0010 },
        .{ .kind = .write, .register = "ALARM_TIME_15TO0", .value = 0x5afe_abcd },
        .{ .kind = .write, .register = "ALARM_TIME_31TO16", .value = 0x5afe_7890 },
        .{ .kind = .write, .register = "ALARM_TIME_47TO32", .value = 0x5afe_3456 },
        .{ .kind = .write, .register = "ALARM_TIME_63TO48", .value = 0x5afe_f012 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0010 },
        .{ .kind = .read, .register = "ALARM_TIME_15TO0", .value = 0xabcd },
        .{ .kind = .read, .register = "ALARM_TIME_31TO16", .value = 0x7890 },
        .{ .kind = .read, .register = "ALARM_TIME_47TO32", .value = 0x3456 },
        .{ .kind = .read, .register = "ALARM_TIME_63TO48", .value = 0xf012 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0001_0052 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0001_0052 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0020 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0001_0072 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0020 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0010 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0040 },
        .{ .kind = .set, .register = "INTE", .value = 2 },
        .{ .kind = .clear, .register = "INTE", .value = 2 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0001_0002 },
    };
    timer.alarm.set_time(0xf012_3456_7890_abcd, true);
    try std.testing.expectEqual(@as(u64, 0xf012_3456_7890_abcd), timer.alarm.get_time());
    try std.testing.expect(timer.alarm.is_enabled());
    try std.testing.expect(timer.alarm.has_expired());
    timer.alarm.set_power_up();
    try std.testing.expect(timer.alarm.get_power_up());
    timer.alarm.clear_power_up();
    timer.alarm.disable();
    timer.alarm.clear_expired();
    timer.irq.enable();
    timer.irq.disable();
    try std.testing.expectEqual(.xosc, timer.get_clock_source());
    try std.testing.expectEqual(0, remaining.len);
}

test "POWMAN can program an alarm and leave its comparator disabled" {
    remaining = &.{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0010 },
        .{ .kind = .write, .register = "ALARM_TIME_15TO0", .value = 0x5afe_7654 },
        .{ .kind = .write, .register = "ALARM_TIME_31TO16", .value = 0x5afe_3210 },
        .{ .kind = .write, .register = "ALARM_TIME_47TO32", .value = 0x5afe_ba98 },
        .{ .kind = .write, .register = "ALARM_TIME_63TO48", .value = 0x5afe_fedc },
        .{ .kind = .read, .register = "TIMER", .value = 0x62 },
        .{ .kind = .read, .register = "TIMER", .value = 0x62 },
        .{ .kind = .read, .register = "TIMER", .value = 0x62 },
    };
    timer.alarm.set_time(0xfedc_ba98_3210_7654, false);
    try std.testing.expect(!timer.alarm.is_enabled());
    try std.testing.expect(timer.alarm.has_expired());
    try std.testing.expect(timer.alarm.get_power_up());
    try std.testing.expectEqual(0, remaining.len);
}

test "POWMAN clock controls use separate request and status bits" {
    var control: timer.Timer = .{};
    remaining = &.{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0600 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0100 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0002_0042 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0500 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0200 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0001_0042 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0300 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0400 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0004_0042 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_2000 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0004_2042 },
        .{ .kind = .read, .register = "TIMER", .value = 0x000c_0042 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_2000 },
    };
    control.set_clock_source(.lposc);
    try std.testing.expectEqual(.lposc, timer.get_clock_source());
    control.set_clock_source(.xosc);
    try std.testing.expectEqual(.xosc, timer.get_clock_source());
    control.set_clock_source(.gpio_1khz);
    try std.testing.expectEqual(.gpio_1khz, timer.get_clock_source());
    control.set_use_1hz_clock(true);
    try std.testing.expect(!timer.get_use_1hz_clock());
    try std.testing.expect(timer.get_use_1hz_clock());
    control.set_use_1hz_clock(false);
    try std.testing.expectEqual(0, remaining.len);
}

test "POWMAN divider encodes integer and fractional kHz and checks ranges" {
    const control: timer.Timer = .{};
    remaining = &.{};
    try std.testing.expectError(error.FrequencyOutOfRange, control.set_lposc_frequency(1_999));
    try std.testing.expectError(error.FrequencyOutOfRange, control.set_lposc_frequency(64_000));
    try std.testing.expectError(error.FrequencyOutOfRange, control.set_xosc_frequency(0));
    try std.testing.expectError(error.FrequencyOutOfRange, control.set_xosc_frequency(29_000_001));
    try std.testing.expectError(error.FrequencyOutOfRange, control.set_xosc_frequency(std.math.maxInt(u32)));

    remaining = &.{
        .{ .kind = .read, .register = "LPOSC_FREQ_KHZ_INT", .value = 0 },
        .{ .kind = .read, .register = "TIMER", .value = 0x40 },
        .{ .kind = .write, .register = "LPOSC_FREQ_KHZ_INT", .value = 0x5afe_0020 },
        .{ .kind = .write, .register = "LPOSC_FREQ_KHZ_FRAC", .value = 0x5afe_c49b },
        .{ .kind = .read, .register = "LPOSC_FREQ_KHZ_INT", .value = 32 },
        .{ .kind = .read, .register = "LPOSC_FREQ_KHZ_FRAC", .value = 0xc49b },
        .{ .kind = .read, .register = "LPOSC_FREQ_KHZ_INT", .value = 32 },
        .{ .kind = .read, .register = "LPOSC_FREQ_KHZ_FRAC", .value = 0xc49b },
        .{ .kind = .read, .register = "LPOSC_FREQ_KHZ_INT", .value = 32 },
        .{ .kind = .read, .register = "TIMER", .value = 0 },
        .{ .kind = .write, .register = "LPOSC_FREQ_KHZ_INT", .value = 0x5afe_003f },
        .{ .kind = .write, .register = "LPOSC_FREQ_KHZ_FRAC", .value = 0x5afe_ffbe },
        .{ .kind = .read, .register = "XOSC_FREQ_KHZ_INT", .value = 12_000 },
        .{ .kind = .read, .register = "TIMER", .value = 0 },
        .{ .kind = .write, .register = "XOSC_FREQ_KHZ_INT", .value = 0x5afe_7148 },
        .{ .kind = .write, .register = "XOSC_FREQ_KHZ_FRAC", .value = 0x5afe_0000 },
        .{ .kind = .read, .register = "XOSC_FREQ_KHZ_INT", .value = 29_000 },
        .{ .kind = .read, .register = "XOSC_FREQ_KHZ_FRAC", .value = 0 },
    };
    try control.set_lposc_frequency(32_768);
    try std.testing.expectApproxEqAbs(@as(f32, 32_768), timer.get_lposc_frequency(), 0.016);
    try control.set_lposc_frequency(32_768);
    try control.set_lposc_frequency(63_999);
    try control.set_xosc_frequency(29_000_000);
    try std.testing.expectEqual(29_000_000.0, timer.get_xosc_frequency());
    try std.testing.expectEqual(0, remaining.len);
}

test "aon freq precondition" {
    var control: timer.Timer = .{};
    const pause_sequence = [_]Access{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0002 },
        .{ .kind = .read, .register = "READ_TIME_UPPER", .value = 0 },
        .{ .kind = .read, .register = "READ_TIME_LOWER", .value = 5 },
        .{ .kind = .read, .register = "READ_TIME_UPPER", .value = 0 },
        .{ .kind = .write, .register = "SET_TIME_15TO0", .value = 0x5afe_0005 },
        .{ .kind = .write, .register = "SET_TIME_31TO16", .value = 0x5afe_0000 },
        .{ .kind = .write, .register = "SET_TIME_47TO32", .value = 0x5afe_0000 },
        .{ .kind = .write, .register = "SET_TIME_63TO48", .value = 0x5afe_0000 },
    };
    remaining = &([_]Access{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0500 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0200 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_2000 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_2000 },
        .{ .kind = .read, .register = "XOSC_FREQ_KHZ_INT", .value = 12_000 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0009_0042 },
    } ++ pause_sequence ++ [_]Access{
        .{ .kind = .write, .register = "XOSC_FREQ_KHZ_INT", .value = 0x5afe_0002 },
        .{ .kind = .write, .register = "XOSC_FREQ_KHZ_FRAC", .value = 0x5afe_8000 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_2500 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0200 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0002 },
    });
    control.set_clock_source(.xosc);
    control.set_use_1hz_clock(true);
    control.set_use_1hz_clock(false);
    try control.set_xosc_frequency(2_500);
    try std.testing.expectEqual(0, remaining.len);

    // The timer still reports its previous tick source and 1 Hz sync.
    remaining = &([_]Access{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0300 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0400 },
        .{ .kind = .read, .register = "LPOSC_FREQ_KHZ_INT", .value = 32 },
        .{ .kind = .read, .register = "TIMER", .value = 0x0009_0042 },
    } ++ pause_sequence ++ [_]Access{
        .{ .kind = .write, .register = "LPOSC_FREQ_KHZ_INT", .value = 0x5afe_0002 },
        .{ .kind = .write, .register = "LPOSC_FREQ_KHZ_FRAC", .value = 0x5afe_8000 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_2300 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0400 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0002 },
    });
    control.set_clock_source(.gpio_1khz);
    try control.set_lposc_frequency(2_500);
    try std.testing.expectEqual(0, remaining.len);
}

test "POWMAN first start applies a clock configured while stopped" {
    var control: timer.Timer = .{};
    remaining = &.{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0500 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0200 },
        .{ .kind = .read, .register = "TIMER", .value = 0x200 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_2500 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0200 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0002 },
    };
    control.set_clock_source(.xosc);
    control.enable();
    try std.testing.expectEqual(0, remaining.len);
}

test "POWMAN initial defaults override retained clock requests and status" {
    const control: timer.Timer = .{};
    remaining = &.{
        // A retained XOSC request and active GPIO tick and sync are still
        // visible even though this instance requests LPOSC without sync.
        .{ .kind = .read, .register = "TIMER", .value = 0x000c_0200 },
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_2600 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0100 },
        .{ .kind = .set, .register = "TIMER", .value = 0x5afe_0002 },
    };
    control.enable();
    try std.testing.expectEqual(0, remaining.len);
}

test "aon w1c not rmw" {
    remaining = &.{
        .{ .kind = .clear, .register = "TIMER", .value = 0x5afe_0040 },
    };
    timer.alarm.clear_expired();
    try std.testing.expectEqual(0, remaining.len);
}
