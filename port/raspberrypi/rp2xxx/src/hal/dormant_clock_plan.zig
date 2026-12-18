const std = @import("std");

pub const Source = enum { xosc, rosc, xosc_for_rtc, lposc };
pub const Stop = enum { plls, xosc, rosc };
pub const Oscillator = enum { xosc, rosc };

/// RP2040 §2.11.3 and RP2350 §6.5.3: the PLLs must be stopped before XOSC or
/// the DORMANT write. Only the oscillator written DORMANT restarts on wake.
pub fn stop(source: Source) []const Stop {
    return switch (source) {
        .xosc => &.{ .plls, .rosc },
        .rosc, .lposc => &.{ .plls, .xosc },
        .xosc_for_rtc => &.{.plls},
    };
}

pub fn restart(source: Source) ?Oscillator {
    return switch (source) {
        .xosc => .rosc,
        .rosc, .lposc => .xosc,
        .xosc_for_rtc => null,
    };
}

test "dormant plan stops PLLs first" {
    inline for (std.meta.tags(Source)) |source| {
        try std.testing.expectEqual(Stop.plls, stop(source)[0]);
    }
}

test "dormant plan restarts stopped oscillators" {
    inline for (std.meta.tags(Source)) |source| {
        const stopped = stop(source);
        if (stopped.len == 1) {
            try std.testing.expectEqual(null, restart(source));
        } else {
            try std.testing.expectEqualStrings(@tagName(stopped[1]), @tagName(restart(source).?));
        }
    }
}

pub const ClockRecord = struct {
    pub const Configuration = struct {
        identity: *const anyopaque,
        rtc_hz: ?u32,
        sys_hz: u32,
    };

    config: ?Configuration = null,
    tick_cycles: ?u9 = null,

    pub fn begin_apply(self: *ClockRecord) void {
        self.config = null;
    }

    pub fn finish_apply(self: *ClockRecord, config: Configuration) void {
        self.config = config;
    }

    pub fn matches(self: ClockRecord, identity: *const anyopaque, cycles: u9) bool {
        const config = self.config orelse return false;
        return config.identity == identity and self.tick_cycles == cycles;
    }
};

pub fn matches_if_configured(configured: bool, matches: bool) bool {
    return !configured or matches;
}

pub fn check_plls(comptime Pll: type, comptime sys: anytype, comptime usb: @TypeOf(sys), comptime dormant: bool) error{UnsupportedConfig}!void {
    if ((dormant or sys != null) and !Pll.sys.matches(sys)) return error.UnsupportedConfig;
    if ((dormant or usb != null) and !Pll.usb.matches(usb)) return error.UnsupportedConfig;
}

test "dormant refuses either omitted PLL if it is still running" {
    const FakePll = enum {
        sys,
        usb,

        var powered: [2]bool = .{ false, false };

        fn matches(pll: @This(), config: ?u8) bool {
            return powered[@backingInt(pll)] == (config != null);
        }
    };

    const omitted: ?u8 = null;
    FakePll.powered = .{ true, false };
    try check_plls(FakePll, omitted, omitted, false);
    try std.testing.expectError(error.UnsupportedConfig, check_plls(FakePll, omitted, omitted, true));
    try check_plls(FakePll, @as(?u8, 1), omitted, true);
    FakePll.powered = .{ false, true };
    try std.testing.expectError(error.UnsupportedConfig, check_plls(FakePll, omitted, omitted, true));
    try check_plls(FakePll, omitted, @as(?u8, 1), true);
    FakePll.powered = .{ false, false };
    try check_plls(FakePll, omitted, omitted, true);
}

pub fn fields_match(comparisons: anytype) bool {
    inline for (@typeInfo(@TypeOf(comparisons)).@"struct".field_names) |name| {
        if (!@field(comparisons, name)) return false;
    }
    return true;
}

pub inline fn disable_for_aux_switch(ctrl: anytype) void {
    // RP2350 CLOCKS CLK_*_CTRL: ENABLE must be low before clearing KILL.
    ctrl.modify(.{ .ENABLE = 0 });
    if (ctrl.read().KILL != 0) ctrl.modify(.{ .KILL = 0 });
}

test "aux clock reconfiguration releases KILL only after disabling the clock" {
    const Control = struct {
        const Bits = struct { ENABLE: u1 = 1, KILL: u1 = 1 };
        bits: Bits = .{},
        cleared_while_enabled: bool = false,

        pub fn read(self: *@This()) Bits {
            return self.bits;
        }

        pub fn modify(self: *@This(), fields: anytype) void {
            if (@hasField(@TypeOf(fields), "KILL")) {
                self.cleared_while_enabled = self.bits.ENABLE != 0;
                self.bits.KILL = fields.KILL;
            }
            if (@hasField(@TypeOf(fields), "ENABLE")) self.bits.ENABLE = fields.ENABLE;
        }
    };

    var ctrl: Control = .{};
    disable_for_aux_switch(&ctrl);
    try std.testing.expectEqual(Control.Bits{ .ENABLE = 0, .KILL = 0 }, ctrl.bits);
    try std.testing.expect(!ctrl.cleared_while_enabled);
}

pub const GeneratorReadback = struct {
    source: bool = true,
    aux: bool = true,
    enabled: bool = true,
    not_killed: bool = true,
    divider: bool = true,
    selected: bool = true,
};

pub const PllReadback = struct {
    lock: bool,
    bypass: bool,
    refdiv: bool,
    fbdiv: bool,
    powered: bool,
    vco: bool,
    postdivider_enabled: bool,
    integer_mode: bool,
    postdiv1: bool,
    postdiv2: bool,
};

pub const TickReadback = struct { enabled: bool, cycles: bool };

pub const ClockReadback = struct {
    xosc: bool,
    rosc_range: bool,
    rosc_freq_a: bool,
    rosc_freq_b: bool,
    rosc_div: bool,
    rosc_stable: bool,
    wake_en0: bool,
    wake_en1: bool,
    resus_off: bool,

    pub fn matches(self: ClockReadback) bool {
        return fields_match(self);
    }
};

test "check refuses clocks outside the record" {
    const a: u8 = 1;
    const b: u8 = 2;
    var record: ClockRecord = .{};
    try std.testing.expect(!record.matches(&a, 12));
    record.finish_apply(.{ .identity = &a, .rtc_hz = 4000, .sys_hz = 125_000_000 });
    try std.testing.expect(!record.matches(&a, 12));
    record.tick_cycles = 12;
    try std.testing.expect(record.matches(&a, 12));
    try std.testing.expect(!record.matches(&b, 12));
    try std.testing.expect(!record.matches(&a, 8));

    inline for (.{ ClockReadback, GeneratorReadback, PllReadback, TickReadback }) |Readback| {
        var readback: Readback = undefined;
        inline for (@typeInfo(Readback).@"struct".field_names) |name| @field(readback, name) = true;
        inline for (@typeInfo(Readback).@"struct".field_names) |name| {
            @field(readback, name) = false;
            try std.testing.expect(!fields_match(readback));
            @field(readback, name) = true;
        }
        try std.testing.expect(fields_match(readback));
    }
}

test "check ignores generators the config leaves null" {
    try std.testing.expect(matches_if_configured(false, false));
    try std.testing.expect(!matches_if_configured(true, false));
}

test "clock record cleared by failed apply" {
    const id: u8 = 1;
    var record: ClockRecord = .{ .tick_cycles = 12 };
    record.finish_apply(.{ .identity = &id, .rtc_hz = null, .sys_hz = 125_000_000 });
    record.begin_apply();
    try std.testing.expect(!record.matches(&id, 12));
}

test "apply keeps tick record" {
    const id: u8 = 1;
    var record: ClockRecord = .{ .tick_cycles = 12 };
    record.begin_apply();
    record.finish_apply(.{ .identity = &id, .rtc_hz = null, .sys_hz = 125_000_000 });
    try std.testing.expect(record.matches(&id, 12));
}

// Poll the RP2350 PLL CS register before installing the PLL as a clock source.
pub inline fn poll_pll_lock(source: anytype, max_reads: u32, duration_us: u32, qualify_reads: u32, qualify_us: u32) error{Timeout}!u32 {
    // Leave the postdivider off on timeout so readback cannot accept an
    // output that never completed qualification, even if live LOCK returns.
    errdefer source.stop_qualification();
    const lock = 1 << 31;
    const lock_lost = 1 << 30;
    const start = source.now();
    var qualified_since: ?u32 = null;
    var steady_reads: u32 = 0;
    var reads: u32 = 0;
    while (reads < max_reads) {
        const now = source.now();
        if (start) |time| {
            if (now.? -% time >= duration_us) break;
        }
        reads += 1;
        const cs = source.read();
        if (cs & lock == 0) {
            qualified_since = null;
            steady_reads = 0;
            continue;
        }
        if (qualified_since == null or cs & lock_lost != 0) {
            source.start_qualification();
            qualified_since = source.now() orelse 0;
            steady_reads = 0;
            continue;
        }
        steady_reads += 1;
        if (if (now) |time| time -% qualified_since.? >= qualify_us else steady_reads >= qualify_reads)
            return reads;
    }
    return error.Timeout;
}

test "RP2350 PLL restore waits past an initial lock followed by the dormant GPIO refusal" {
    const Trace = struct {
        const samples = [_]u32{ 0x40000001, 0xc0000001, 0x40000001, 0xc0000001, 0x80000001, 0x80000001 };
        reads: u32 = 0,
        qualifications: u32 = 0,
        timer_running: bool = false,
        postdivider_enabled: bool = false,

        pub fn now(self: *@This()) ?u32 {
            return if (self.timer_running) self.reads else null;
        }

        pub fn read(self: *@This()) u32 {
            defer self.reads += 1;
            return samples[self.reads];
        }

        pub fn start_qualification(self: *@This()) void {
            self.qualifications += 1;
            self.postdivider_enabled = true;
        }

        pub fn stop_qualification(self: *@This()) void {
            self.postdivider_enabled = false;
        }
    };
    var source: Trace = .{};
    const reads = try poll_pll_lock(&source, Trace.samples.len, 10_000, 2, 1_000);
    try std.testing.expectEqual(@as(u32, Trace.samples.len), reads);
    try std.testing.expectEqual(@as(u32, 2), source.qualifications);
    try std.testing.expect(source.postdivider_enabled);

    source = .{};
    try std.testing.expectError(error.Timeout, poll_pll_lock(&source, Trace.samples.len - 1, 10_000, 2, 1_000));
    try std.testing.expect(!source.postdivider_enabled);
    // The last sampled LOCK is high. Retrying must still reach qualification.
    source.reads = 0;
    try std.testing.expectEqual(@as(u32, Trace.samples.len), try poll_pll_lock(&source, Trace.samples.len, 10_000, 2, 1_000));
    try std.testing.expect(source.postdivider_enabled);

    source = .{ .timer_running = true };
    try std.testing.expectError(error.Timeout, poll_pll_lock(&source, Trace.samples.len, 5, 1, 1));
    try std.testing.expectEqual(@as(u32, 5), source.reads);
}
