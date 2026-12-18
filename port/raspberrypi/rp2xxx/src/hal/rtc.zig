const std = @import("std");
const microzig = @import("microzig");

const RTC = microzig.chip.peripherals.RTC;
const clocks = @import("clocks.zig");
const hw = @import("hw.zig");

/// RP2040 §4.8.4: allow four clk_rtc periods for a two-period synchronization.
pub fn wait_bound(comptime sys_hz: u32, comptime rtc_hz: u32) u32 {
    return comptime @intCast((4 * @as(u64, sys_hz) + rtc_hz - 1) / rtc_hz);
}

const common = @import("clocks/common.zig");
const plan = @import("low_power_plan.zig");
var record: ?plan.RtcRecord = null;

fn default_wait_bound() ?u32 {
    const clocks_record = common.clock_record.config orelse return null;
    return plan.rtc_wait_bound(@max(clocks_record.sys_hz, common.max_sys_hz), clocks_record.rtc_hz orelse return null);
}

pub fn admitted(frequency: ?u32) error{UnsupportedConfig}!bool {
    const ctrl = RTC.CTRL.read();
    return plan.check_rtc_record(record, frequency, ctrl.RTC_ENABLE != 0, ctrl.RTC_ACTIVE != 0, ctrl.FORCE_NOTLEAPYEAR != 0, RTC.CLKDIV_M1.read().CLKDIV_M1);
}

pub const DateTime = struct {
    year: u12,
    month: u4,
    day: u5,
    day_of_week: enum(u3) {
        Sunday = 0,
        Monday = 1,
        Tuesday = 2,
        Wednesday = 3,
        Thursday = 4,
        Friday = 5,
        Saturday = 6,
    },
    hour: u5,
    minute: u6,
    second: u6,
};

/// Configure and enable the RTC given a clock configuration that specifies what CLK_RTC frequency is
pub fn apply(comptime clock_config: clocks.config.Global) error{Timeout}!void {
    const hz = comptime clock_config.rtc.?.frequency();
    comptime std.debug.assert(hz >= 1 and hz <= 65536);
    const max_reads = default_wait_bound() orelse return error.Timeout;
    record = .{ .hz = hz, .state = .enabling };
    try change_enable(false, max_reads);
    RTC.CLKDIV_M1.write(.{ .CLKDIV_M1 = @intCast(hz - 1) });
    try change_enable(true, max_reads);
    record.?.state = .enabled;
}

pub fn enable() error{Timeout}!void {
    return set_enabled(true);
}

pub fn disable() error{Timeout}!void {
    return set_enabled(false);
}

fn set_enabled(comptime enabled: bool) error{Timeout}!void {
    const bits = RTC.CTRL.read();
    const final: plan.RtcState = if (enabled) .enabled else .disabled;
    if (!plan.rtc_needs_write(bits.RTC_ENABLE != 0, bits.RTC_ACTIVE != 0, enabled)) {
        if (record) |*entry| entry.state = final;
        return;
    }
    const max_reads = default_wait_bound() orelse return error.Timeout;
    if (record) |*entry| entry.state = if (enabled) .enabling else .disabling;
    try change_enable(enabled, max_reads);
    if (record) |*entry| entry.state = final;
}

fn change_enable(comptime enabled: bool, max_reads: u32) error{Timeout}!void {
    const current = RTC.CTRL.read();
    if (!plan.rtc_needs_write(current.RTC_ENABLE != 0, current.RTC_ACTIVE != 0, enabled)) return;
    const alias = if (enabled) hw.set_alias(&RTC.CTRL) else hw.clear_alias(&RTC.CTRL);
    alias.write(.{
        .RTC_ENABLE = 1,
        .RTC_ACTIVE = 0,
        .LOAD = 0,
        .FORCE_NOTLEAPYEAR = 0,
    });
    for (0..max_reads) |_| {
        if ((RTC.CTRL.read().RTC_ACTIVE == 1) == enabled) return;
    }
    return error.Timeout;
}

pub inline fn set_datetime(datetime: DateTime) void {
    RTC.SETUP_0.modify(.{
        .YEAR = datetime.year,
        .MONTH = datetime.month,
        .DAY = datetime.day,
    });
    RTC.SETUP_1.modify(.{
        .DOTW = @backingInt(datetime.day_of_week),
        .HOUR = datetime.hour,
        .MIN = datetime.minute,
        .SEC = datetime.second,
    });
    // Set alias to atomically load RTC values
    hw.set_alias(&RTC.CTRL).write(.{
        .RTC_ENABLE = 0,
        .RTC_ACTIVE = 0,
        .LOAD = 1,
        .FORCE_NOTLEAPYEAR = 0,
    });
}

pub inline fn get_datetime() DateTime {
    // Order is important for these as reading SETUP0 latches
    // SETUP1 to prevent changes happening in between register reads.
    //
    // TODO: I believe the compiler is forbidden from re-ordering these two
    //       volatile accesses, however this should be confirmed!
    const RTC0 = RTC.RTC_0.read();
    const RTC1 = RTC.RTC_1.read();

    return .{
        .year = RTC1.YEAR,
        .month = RTC1.MONTH,
        .day = RTC1.DAY,
        .day_of_week = @fromBackingInt(RTC0.DOTW),
        .hour = RTC0.HOUR,
        .minute = RTC0.MIN,
        .second = RTC0.SEC,
    };
}

/// For configuring time alarms that will generate interrupts
pub const alarm = struct {
    pub const Config = struct {
        year: ?u12 = null,
        month: ?u4 = null,
        day: ?u5 = null,
        day_of_week: ?@FieldType(DateTime, "day_of_week") = null,
        hour: ?u5 = null,
        minute: ?u6 = null,
        second: ?u6 = null,
    };

    /// Configure and enable an alarm to fire at values specified by config
    ///
    /// If a single alarm is desired at a specific datetime, all fields to make a datetime unique should be populated.
    /// For example:
    /// - The config .{.year = 2024, .month = 12, .day = 25, .hour = 8, .minute = 30, .second = 0}
    ///   Will fire an alarm at 12/25/2024 08:30:00
    ///
    /// For an alarm that fires on a set interval, only some fields should be specified. For example:
    /// - An alarm that fires once a minute at second "0" would have the config .{.second = 0}
    /// - An alarm that fires once an hour at minute "20" would have the config .{.minute = 20}
    /// - An alarm that fires 24 times a day at minute "20" but only on day "10" of the month would have the config .{.day = 10, .minute = 20}
    /// and so on...
    ///
    /// NOTE: To get an interrupt from an alarm, interrupts must also be enabled via irq.enable()
    ///
    pub fn configure(config: Config) error{Timeout}!void {
        const max_reads = default_wait_bound() orelse return error.Timeout;
        return configure_bounded(config, max_reads);
    }

    pub fn configure_bounded(config: Config, max_reads: u32) error{Timeout}!void {
        try disable_bounded(max_reads);
        program(config);
        try set_match_enabled(true, max_reads);
    }

    // Low power has exclusive ownership and Check observed MATCH_ACTIVE=0.
    pub fn arm_owned(config: Config, budget_us: u32, deadline: ?u64) error{ Timeout, DeadlineTooClose }!void {
        const reads = default_wait_bound() orelse return error.Timeout;
        const timer = common.poll_timer;
        const start = if (timer) |clock| clock.read_low() else 0;
        program(config);
        hw.set_alias(&RTC.IRQ_SETUP_0).write_raw(1 << 28);
        for (0..reads) |_| {
            if (timer) |clock| {
                const now = clock.read();
                if (deadline) |end| {
                    if (now >= end) return error.DeadlineTooClose;
                }
                if (@as(u32, @truncate(now)) -% start >= budget_us) return error.Timeout;
            }
            if (RTC.IRQ_SETUP_0.read().MATCH_ACTIVE != 0) return;
        }
        return error.Timeout;
    }

    pub fn disable_owned() void {
        hw.clear_alias(&RTC.IRQ_SETUP_0).write_raw(1 << 28);
    }

    fn program(config: Config) void {
        RTC.IRQ_SETUP_0.write(.{
            .YEAR = config.year orelse 0,
            .MONTH = config.month orelse 0,
            .DAY = config.day orelse 0,
            .YEAR_ENA = @intFromBool(config.year != null),
            .MONTH_ENA = @intFromBool(config.month != null),
            .DAY_ENA = @intFromBool(config.day != null),
            .MATCH_ENA = 0,
            .MATCH_ACTIVE = 0,
        });
        RTC.IRQ_SETUP_1.write(.{
            .DOTW = @backingInt(config.day_of_week orelse .Sunday),
            .HOUR = config.hour orelse 0,
            .MIN = config.minute orelse 0,
            .SEC = config.second orelse 0,
            .DOTW_ENA = @intFromBool(config.day_of_week != null),
            .HOUR_ENA = @intFromBool(config.hour != null),
            .MIN_ENA = @intFromBool(config.minute != null),
            .SEC_ENA = @intFromBool(config.second != null),
        });
    }

    /// Enable an alarm. The RTC interrupt itself is controlled by irq.enable.
    pub inline fn enable() error{Timeout}!void {
        return set_match_enabled(true, default_wait_bound());
    }

    /// Disable the RTC match comparator.
    pub inline fn disable() error{Timeout}!void {
        return set_match_enabled(false, default_wait_bound());
    }

    pub fn disable_bounded(max_reads: u32) error{Timeout}!void {
        try set_match_enabled(false, max_reads);
    }

    fn set_match_enabled(comptime enabled: bool, read_bound: ?u32) error{Timeout}!void {
        const bits = RTC.IRQ_SETUP_0.read();
        if (!plan.rtc_needs_write(bits.MATCH_ENA != 0, bits.MATCH_ACTIVE != 0, enabled)) return;
        const max_reads = read_bound orelse return error.Timeout;
        const alias = if (enabled) hw.set_alias(&RTC.IRQ_SETUP_0) else hw.clear_alias(&RTC.IRQ_SETUP_0);
        alias.write(.{
            .DAY = 0,
            .MONTH = 0,
            .YEAR = 0,
            .DAY_ENA = 0,
            .MONTH_ENA = 0,
            .YEAR_ENA = 0,
            .MATCH_ENA = 1,
            .MATCH_ACTIVE = 0,
        });
        for (0..max_reads) |_| {
            if ((RTC.IRQ_SETUP_0.read().MATCH_ACTIVE == 1) == enabled) return;
        }
        return error.Timeout;
    }
};

/// Control whether or not this peripheral's IRQ is enabled
pub const irq = struct {
    /// Disable interrupts being generated every time an alarm occurs
    pub inline fn disable() void {
        // Clear alias to atomically disable IRQ
        hw.clear_alias(&RTC.INTE).write(.{
            .RTC = 1,
        });
    }

    /// Enable interrupts being generated every time an alarm occurs
    pub inline fn enable() void {
        // Set alias to atomically enable IRQ
        hw.set_alias(&RTC.INTE).write(.{
            .RTC = 1,
        });
    }
};
