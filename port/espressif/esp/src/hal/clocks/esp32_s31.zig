//! ESP-IDF v6.1.1 esp_hal_clock/esp32s31/include/hal/clk_tree_ll.h and
//! esp_hw_support/port/esp32s31/rtc_clk.c define the supported clock tree.
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const hp = @import("hp_sys_clkrst.zig");
const regs = microzig.chip.peripherals.HP_SYS_CLKRST;
const regulator = &microzig.chip.peripherals.PMU.HP_ACTIVE_HP_REGULATOR0;
const sys_parent: hp.SysParent = .cpu;

pub const xtal_hz = 40_000_000;
pub const cpll_hz = 320_000_000;
pub const cpll_configs = [_]hp.Config{
    .{ .source = .cpll, .dividers = .{ .mem = 2, .sys = 3, .apb = 2 } },
    .{ .source = .cpll, .dividers = .{ .cpu = 2, .sys = 2, .apb = 2 } },
    .{ .source = .cpll, .dividers = .{ .cpu = 4, .apb = 2 } },
    .{ .source = .cpll, .dividers = .{ .cpu = 6 } },
};
pub const pll_f240m_config: hp.Config = .{ .source = .pll_f240m, .dividers = .{ .mem = 2, .sys = 3, .apb = 2 } };
const accepted_pll_configs = cpll_configs ++ [_]hp.Config{pll_f240m_config};
const ref_240m = &regs.REF_240M_CTRL0;
pub const Frequencies = hp.Frequencies;

pub const Config = struct {
    source: hp.Source,
    dividers: hp.Dividers = .{},

    pub const default: Config = from_common(cpll_configs[0]);

    pub fn from_common(config: hp.Config) Config {
        return .{ .source = config.source, .dividers = config.dividers };
    }

    pub fn apply(self: Config) !u32 {
        @import("../primary_guard.zig").require_primary();
        const cfg: hp.Config = .{ .source = self.source, .dividers = self.dividers };
        try cfg.validate(xtal_hz, &accepted_pll_configs);
        const fields = cfg.encode();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (peripheral_leases != 0) return error.Busy;
        // Avoid overwriting a previous update still in flight.
        if (regs.ROOT_CLK_CTRL0.read().REG_SOC_CLK_UPDATE != 0) return error.ClockUpdateTimeout;
        const source_hz: u32 = switch (self.source) {
            .xtal => xtal_hz,
            .cpll => cpll_hz,
            .pll_f240m => 240_000_000,
            .rc_fast => unreachable, // Rejected by validate.
        };
        const cpu_hz = source_hz / self.dividers.cpu;
        if (microzig.hal.system.psram.is_mapped() and cpu_hz / self.dividers.sys < 10_000_000)
            return error.PsramClockTooSlow;
        if (self.source == .pll_f240m and ref_240m.read().REG_REF_240M_CLK_DIV_NUM != 1)
            return error.UnsupportedRate;
        if (cpu_hz > 80_000_000) try configure_regulator();
        if (self.source == .pll_f240m) {
            _ = try ensure_usb_bbpll(microzig.hal.systimer);
        }
        enable_ref_240m(ref_240m, self.source);
        regs.CPU_FREQ_CTRL0.modify(.{
            .REG_CPU_CLK_DIV_NUM = fields.cpu_minus_one,
            .REG_CPU_CLK_DIV_NUMERATOR = 0,
            .REG_CPU_CLK_DIV_DENOMINATOR = 0,
        });
        regs.MEM_FREQ_CTRL0.modify(.{ .REG_MEM_CLK_DIV_NUM = fields.mem_minus_one });
        regs.SYS_FREQ_CTRL0.modify(.{
            .REG_SYS_CLK_DIV_NUM = fields.sys_minus_one,
            .REG_SYS_CLK_DIV_NUMERATOR = 0,
            .REG_SYS_CLK_DIV_DENOMINATOR = 0,
        });
        regs.APB_FREQ_CTRL0.modify(.{
            .REG_APB_CLK_DIV_NUM = fields.apb_minus_one,
            .REG_APB_CLK_DIV_NUMERATOR = 0,
            .REG_APB_CLK_DIV_DENOMINATOR = 0,
        });
        regs.SOC_CLK_SEL.modify(.{ .REG_SOC_CLK_SEL = @backingInt(self.source) });
        regs.ROOT_CLK_CTRL0.modify(.{ .REG_SOC_CLK_UPDATE = 1 });
        return hp.wait_for_update(&regs.ROOT_CLK_CTRL0, "REG_SOC_CLK_UPDATE", 4096);
    }
};

pub fn read_frequencies() error{ ClockUpdateTimeout, UnsupportedRate }!Frequencies {
    @import("../primary_guard.zig").require_primary();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (regs.ROOT_CLK_CTRL0.read().REG_SOC_CLK_UPDATE != 0) return error.ClockUpdateTimeout;
    const source_hz: u32 = switch (@as(hp.Source, @fromBackingInt(regs.SOC_CLK_SEL.read().REG_SOC_CLK_SEL))) {
        .xtal => xtal_hz,
        .cpll => cpll_hz,
        .pll_f240m => blk: {
            const ref = ref_240m.read();
            if (ref.REG_REF_240M_CLK_EN == 0 or ref.REG_REF_240M_CLK_DIV_NUM != 1)
                return error.UnsupportedRate;
            break :blk 240_000_000;
        },
        .rc_fast => return error.UnsupportedRate,
    };
    const cpu = regs.CPU_FREQ_CTRL0.read();
    const sys = regs.SYS_FREQ_CTRL0.read();
    const apb = regs.APB_FREQ_CTRL0.read();
    if (cpu.REG_CPU_CLK_DIV_NUMERATOR != 0 or sys.REG_SYS_CLK_DIV_NUMERATOR != 0 or apb.REG_APB_CLK_DIV_NUMERATOR != 0)
        return error.UnsupportedRate;
    const readback: hp.Readback = .{
        .cpu_minus_one = cpu.REG_CPU_CLK_DIV_NUM,
        .mem_minus_one = regs.MEM_FREQ_CTRL0.read().REG_MEM_CLK_DIV_NUM,
        .sys_minus_one = sys.REG_SYS_CLK_DIV_NUM,
        .apb_minus_one = apb.REG_APB_CLK_DIV_NUM,
    };
    return readback.decode(source_hz, sys_parent);
}

/// ESP-IDF v6.1.1 esp_hw_support/port/esp32s31/{pmu_init.c,pmu_param.c}.
pub fn configure_regulator() error{RegulatorNotReady}!void {
    @import("../primary_guard.zig").require_primary();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (regulator_ready()) return;
    regulator.modify(.{
        .HP_ACTIVE_HP_REGULATOR_DBIAS = 28,
        .DIG_REGULATOR0_DBIAS_SEL = 1,
        .DIG_DBIAS_INIT = 1,
        .HP_ACTIVE_HP_REGULATOR_XPD = 1,
    });
    if (!regulator_ready()) return error.RegulatorNotReady;
}

pub fn regulator_ready() bool {
    @import("../primary_guard.zig").require_primary();
    const value = regulator.read();
    return value.HP_ACTIVE_HP_REGULATOR_DBIAS == 28 and
        value.DIG_REGULATOR0_DBIAS_SEL == 1 and value.HP_ACTIVE_HP_REGULATOR_XPD == 1;
}

pub const Module = enum { systimer, uart0, uart1 };
const gates: [3]hp.ModuleGate = .{
    gate(&regs.SYSTIMER_CTRL0, @bitOffsetOf(@TypeOf(regs.SYSTIMER_CTRL0.read()), "REG_SYSTIMER_APB_CLK_EN"), @bitOffsetOf(@TypeOf(regs.SYSTIMER_CTRL0.read()), "REG_SYSTIMER_CLK_EN"), 0, @bitOffsetOf(@TypeOf(regs.SYSTIMER_CTRL0.read()), "REG_SYSTIMER_RST_EN")),
    uart_gate(&regs.UART0_CTRL0, "UART0"),
    uart_gate(&regs.UART1_CTRL0, "UART1"),
};

fn gate(reg: anytype, comptime apb: u5, comptime functional: u5, extra_enable: u32, comptime reset_bit: u5) hp.ModuleGate {
    return .{
        .register = &reg.raw,
        .enable_bits = (@as(u32, 1) << apb) | (@as(u32, 1) << functional) | extra_enable,
        .reset_bits = @as(u32, 1) << reset_bit,
    };
}

fn uart_gate(reg: anytype, comptime prefix: []const u8) hp.ModuleGate {
    const Word = @TypeOf(reg.read());
    var result = gate(reg, @bitOffsetOf(Word, "REG_" ++ prefix ++ "_APB_CLK_EN"), @bitOffsetOf(Word, "REG_" ++ prefix ++ "_CLK_EN"), @as(u32, 1) << @bitOffsetOf(Word, "REG_" ++ prefix ++ "_SYS_CLK_EN"), @bitOffsetOf(Word, "REG_" ++ prefix ++ "_CORE_RST_EN"));
    result.reset_bits |= @as(u32, 1) << @bitOffsetOf(Word, "REG_" ++ prefix ++ "_APB_RST_EN");
    return result;
}

pub fn enable(module: Module) void {
    @import("../primary_guard.zig").require_primary();
    gates[@backingInt(module)].enable(shared, microzig.interrupt);
}

pub fn reset(module: Module) void {
    @import("../primary_guard.zig").require_primary();
    gates[@backingInt(module)].reset(shared, microzig.interrupt);
}

fn enable_ref_240m(reg: anytype, source: hp.Source) void {
    if (source == .pll_f240m) _ = open_gate(reg, "REG_REF_240M_CLK_EN");
}

/// Caller serializes all changes to the gate.
pub fn open_gate(reg: anytype, comptime field: []const u8) bool {
    @import("../primary_guard.zig").require_primary();
    if (@field(reg.read(), field) != 0) return false;
    reg.modify_one(field, 1);
    return true;
}

pub fn release_gate(reg: anytype, comptime field: []const u8, opened: bool) void {
    @import("../primary_guard.zig").require_primary();
    if (opened) reg.modify_one(field, 0);
}

pub fn init_systimer() void {
    @import("../primary_guard.zig").require_primary();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const clock = &regs.SYSTIMER_CTRL0;
    const conf = &microzig.chip.peripherals.SYSTIMER.CONF;
    _ = open_gate(clock, "REG_SYSTIMER_APB_CLK_EN");
    const state = conf.read();
    if (state.TIMER_UNIT0_WORK_EN == 0 and state.TIMER_UNIT1_WORK_EN == 0)
        clock.modify(.{ .REG_SYSTIMER_CLK_SRC_SEL = 0 });
    _ = open_gate(clock, "REG_SYSTIMER_CLK_EN");
    _ = open_gate(conf, "CLK_EN");
}

pub const SystimerError = error{ SystimerUnavailable, SystimerClockMismatch };

/// Start the XTAL-backed unit only when both counters are stopped.
pub fn ensure_systimer_unit0() SystimerError!void {
    @import("../primary_guard.zig").require_primary();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try prepare_deadline_timer(&regs.SYSTIMER_CTRL0, &microzig.chip.peripherals.SYSTIMER.CONF, microzig.hal.systimer.unit(0));
}

fn prepare_deadline_timer(clock: anytype, conf: anytype, unit: anytype) SystimerError!void {
    const previous = clock.read();
    const opened_apb = open_gate(clock, "REG_SYSTIMER_APB_CLK_EN");
    errdefer release_gate(clock, "REG_SYSTIMER_APB_CLK_EN", opened_apb);

    // WORK_EN controls counting even when the register interface auto-gates.
    const state = conf.read();
    const stopped = state.TIMER_UNIT0_WORK_EN == 0 and state.TIMER_UNIT1_WORK_EN == 0;
    if (!stopped and previous.REG_SYSTIMER_CLK_SRC_SEL != 0) return error.SystimerClockMismatch;
    if (!stopped and state.TIMER_UNIT0_WORK_EN == 0) return error.SystimerUnavailable;
    if (!stopped and previous.REG_SYSTIMER_RST_EN != 0) return error.SystimerUnavailable;

    if (stopped) clock.modify(.{ .REG_SYSTIMER_CLK_SRC_SEL = 0, .REG_SYSTIMER_RST_EN = 0 });
    errdefer if (stopped) clock.modify(.{
        .REG_SYSTIMER_CLK_SRC_SEL = previous.REG_SYSTIMER_CLK_SRC_SEL,
        .REG_SYSTIMER_RST_EN = previous.REG_SYSTIMER_RST_EN,
    });

    const opened_clock = open_gate(clock, "REG_SYSTIMER_CLK_EN");
    errdefer release_gate(clock, "REG_SYSTIMER_CLK_EN", opened_clock);
    if (stopped) conf.modify(.{
        .TIMER_UNIT0_WORK_EN = 1,
        .TIMER_UNIT0_CORE0_STALL_EN = 0,
        .TIMER_UNIT0_CORE1_STALL_EN = 0,
    });
    errdefer if (stopped) conf.modify(.{
        .TIMER_UNIT0_WORK_EN = 0,
        .TIMER_UNIT0_CORE0_STALL_EN = state.TIMER_UNIT0_CORE0_STALL_EN,
        .TIMER_UNIT0_CORE1_STALL_EN = state.TIMER_UNIT0_CORE1_STALL_EN,
    });

    const start = unit.try_read() catch return error.SystimerUnavailable;
    for (0..32) |_| {
        const now = unit.try_read() catch return error.SystimerUnavailable;
        if (now != start) return;
    }
    return error.SystimerUnavailable;
}

pub const ReferenceClockError = SystimerError || error{ BbpllCalibrationTimeout, BbpllInUse };

/// Return whether this call started and calibrated the USB clock source.
pub fn ensure_usb_bbpll(comptime systimer: type) ReferenceClockError!bool {
    @import("../primary_guard.zig").require_primary();
    const p = microzig.chip.peripherals;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try ensure_systimer_unit0();
    const active = &p.PMU_HP_CLOCK.HP_ACTIVE_HP_CK_POWER;
    const root_gate = &p.HP_ALIVE_SYS.HP_CLK_CTRL;
    const power_on = .{ .HP_ACTIVE_XPD_BBPLL = 1, .HP_ACTIVE_XPD_BBPLL_I2C = 1 };

    // clk_ll_bbpll_disable clears the root gate. Preserve a running PLL.
    if (root_gate.read().HP_SPLL_480M_CLK_EN != 0) return false;
    const previous_power = active.read();
    if (previous_power.HP_ACTIVE_XPD_BBPLL != 0 or previous_power.HP_ACTIVE_XPD_BBPLL_I2C != 0)
        return error.BbpllInUse;

    // IDF clk_tree_ll.h:166-183. IMM_HP_CK_POWER_1 takes write strobes.
    const force = &p.PMU_HP_CLOCK.IMM_HP_CK_POWER_1;
    const Word = @TypeOf(force.*).underlying_type;
    const high_power = @as(u32, 1) << @bitOffsetOf(Word, "TIE_HIGH_XPD_BBPLL") |
        @as(u32, 1) << @bitOffsetOf(Word, "TIE_HIGH_XPD_BBPLL_I2C");
    const high_clock = @as(u32, 1) << @bitOffsetOf(Word, "TIE_HIGH_GLOBAL_BBPLL_ICG");
    force.write_raw(high_power);
    force.write_raw(high_clock);
    root_gate.modify(.{ .HP_SPLL_480M_CLK_EN = 1 });
    active.modify(power_on);

    const cal = &regs.ANA_PLL_CTRL0;
    const i2c_master = &p.LP_PERICLKRST.I2CMST_CTRL;
    const opened_i2c = open_gate(i2c_master, "LP_I2CMST_CLK_EN");
    defer release_gate(i2c_master, "LP_I2CMST_CLK_EN", opened_i2c);
    errdefer {
        cal.modify(.{ .REG_BBPLL_CAL_STOP = 1 });
        force.write_raw(@as(u32, 1) << @bitOffsetOf(Word, "TIE_LOW_GLOBAL_BBPLL_ICG"));
        force.write_raw(@as(u32, 1) << @bitOffsetOf(Word, "TIE_LOW_XPD_BBPLL") |
            @as(u32, 1) << @bitOffsetOf(Word, "TIE_LOW_XPD_BBPLL_I2C"));
        root_gate.modify(.{ .HP_SPLL_480M_CLK_EN = 0 });
        active.modify(.{ .HP_ACTIVE_XPD_BBPLL = 0, .HP_ACTIVE_XPD_BBPLL_I2C = 0 });
    }

    // IDF lowpower/port/esp32s31/sleep_clock.c:29-36 enables the I2C
    // master, starts hardware self-calibration, waits for END and stops it.
    // Establish a low END first so completion belongs to this start.
    const limit: u32 = @intCast(10_000 * systimer.ticks_per_us());
    try qualify_bbpll(cal, systimer.unit(0), limit);
    return true;
}

fn qualify_bbpll(cal: anytype, unit: anytype, limit: u32) ReferenceClockError!void {
    const start = unit.try_read() catch return error.SystimerUnavailable;
    cal.modify(.{ .REG_BBPLL_CAL_STOP = 1 });
    try wait_bbpll_calibration(cal, unit, start, limit, 0);
    cal.modify(.{ .REG_BBPLL_CAL_STOP = 0 });
    try wait_bbpll_calibration(cal, unit, start, limit, 1);
    cal.modify(.{ .REG_BBPLL_CAL_STOP = 1 });
}

fn wait_bbpll_calibration(cal: anytype, unit: anytype, start: u52, limit: u32, expected: u1) ReferenceClockError!void {
    for (0..limit) |_| {
        const now = unit.try_read() catch return error.SystimerUnavailable;
        if (now -% start >= limit) return error.BbpllCalibrationTimeout;
        if (cal.read().REG_BBPLL_CAL_END == expected) return;
    }
    return error.SystimerUnavailable;
}

test "BBPLL qualification requires a fresh low to high completion" {
    const Model = struct {
        samples: []const u1,
        reads: usize = 0,
        ticks: u52 = 0,
        running: bool = true,
        stops: [3]u1 = undefined,
        writes: usize = 0,

        fn read(self: *@This()) struct { REG_BBPLL_CAL_END: u1 } {
            const sample = self.samples[@min(self.reads, self.samples.len - 1)];
            self.reads += 1;
            return .{ .REG_BBPLL_CAL_END = sample };
        }

        fn modify(self: *@This(), fields: anytype) void {
            self.stops[self.writes] = fields.REG_BBPLL_CAL_STOP;
            self.writes += 1;
        }

        fn try_read(self: *@This()) error{Timeout}!u52 {
            if (self.running) self.ticks += 1;
            return self.ticks;
        }
    };
    var stopped: Model = .{ .samples = &.{1}, .running = false };
    try std.testing.expectError(error.SystimerUnavailable, qualify_bbpll(&stopped, &stopped, 8));

    var stale: Model = .{ .samples = &.{1} };
    try std.testing.expectError(error.BbpllCalibrationTimeout, qualify_bbpll(&stale, &stale, 8));
    try std.testing.expectEqualSlices(u1, &.{1}, stale.stops[0..stale.writes]);

    var unfinished: Model = .{ .samples = &.{ 1, 0 } };
    try std.testing.expectError(error.BbpllCalibrationTimeout, qualify_bbpll(&unfinished, &unfinished, 8));
    try std.testing.expectEqualSlices(u1, &.{ 1, 0 }, unfinished.stops[0..unfinished.writes]);

    var fresh: Model = .{ .samples = &.{ 1, 0, 0, 1 } };
    try qualify_bbpll(&fresh, &fresh, 8);
    try std.testing.expectEqualSlices(u1, &.{ 1, 0, 1 }, fresh.stops[0..fresh.writes]);
}

test "validate S31 clocks and decode readback for both SYS parents" {
    for (cpll_configs, [_]Frequencies{
        .{ .cpu = 320_000_000, .mem = 160_000_000, .sys = 106_666_666, .apb = 53_333_333 },
        .{ .cpu = 160_000_000, .mem = 160_000_000, .sys = 80_000_000, .apb = 40_000_000 },
        .{ .cpu = 80_000_000, .mem = 80_000_000, .sys = 80_000_000, .apb = 40_000_000 },
        .{ .cpu = 53_333_333, .mem = 53_333_333, .sys = 53_333_333, .apb = 53_333_333 },
    }) |config, expected| {
        try config.validate(xtal_hz, &cpll_configs);
        try std.testing.expectEqual(expected, config.encode().decode(cpll_hz, sys_parent));
    }
    const divided_xtal: hp.Config = .{ .source = .xtal, .dividers = .{ .cpu = 8 } };
    try divided_xtal.validate(xtal_hz, &cpll_configs);
    try std.testing.expectEqual(@as(u32, 5_000_000), divided_xtal.encode().decode(xtal_hz, .cpu).apb);
    try std.testing.expectEqual(@as(u32, 26_666_666), cpll_configs[0].encode().decode(cpll_hz, .mem).apb);
    for ([_]hp.Config{
        .{ .source = .xtal, .dividers = .{ .cpu = 0 } },
        .{ .source = .xtal, .dividers = .{ .cpu = 256 } },
        .{ .source = .xtal, .dividers = .{ .mem = 3 } },
        .{ .source = .xtal, .dividers = .{ .sys = 257 } },
        .{ .source = .xtal, .dividers = .{ .apb = 0 } },
    }) |config| try std.testing.expectError(error.InvalidDivider, config.validate(xtal_hz, &cpll_configs));
    for ([_]hp.Config{
        .{ .source = .xtal, .dividers = .{ .cpu = 3 } },
        .{ .source = .cpll },
        .{ .source = .pll_f240m },
    }) |config| try std.testing.expectError(error.UnsupportedRate, config.validate(xtal_hz, &cpll_configs));
}

fn RegisterModel(comptime Word: type) type {
    return struct {
        value: Word = .{},
        writes: usize = 0,

        fn read(self: *@This()) Word {
            return self.value;
        }

        fn modify(self: *@This(), fields: anytype) void {
            self.writes += 1;
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field|
                @field(self.value, field) = @field(fields, field);
        }

        fn modify_one(self: *@This(), comptime field: []const u8, value: u1) void {
            self.writes += 1;
            @field(self.value, field) = value;
        }
    };
}

test "S31 deadline timer preserves either running counter with auto clock gating" {
    const Clock = RegisterModel(struct {
        REG_SYSTIMER_CLK_EN: u1 = 1,
        REG_SYSTIMER_APB_CLK_EN: u1 = 1,
        REG_SYSTIMER_CLK_SRC_SEL: u1 = 1,
        REG_SYSTIMER_RST_EN: u1 = 0,
    });
    const Conf = RegisterModel(struct {
        CLK_EN: u1 = 0,
        TIMER_UNIT0_WORK_EN: u1 = 0,
        TIMER_UNIT1_WORK_EN: u1 = 0,
        TIMER_UNIT0_CORE0_STALL_EN: u1 = 1,
        TIMER_UNIT0_CORE1_STALL_EN: u1 = 1,
    });
    const Counter = struct {
        tick: u52 = 0,
        running: bool = true,

        fn try_read(self: *@This()) error{Timeout}!u52 {
            if (self.running) self.tick += 1;
            return self.tick;
        }
    };
    var tick: Counter = .{};
    var clock: Clock = .{};
    var conf: Conf = .{ .value = .{ .TIMER_UNIT0_WORK_EN = 1 } };
    try std.testing.expectError(error.SystimerClockMismatch, prepare_deadline_timer(&clock, &conf, &tick));
    conf.value = .{ .TIMER_UNIT1_WORK_EN = 1 };
    try std.testing.expectError(error.SystimerClockMismatch, prepare_deadline_timer(&clock, &conf, &tick));
    try std.testing.expectEqual(0, clock.writes);
    try std.testing.expectEqual(0, conf.writes);

    clock.value.REG_SYSTIMER_CLK_SRC_SEL = 0;
    try std.testing.expectError(error.SystimerUnavailable, prepare_deadline_timer(&clock, &conf, &tick));
    try std.testing.expectEqual(0, conf.writes);

    conf.value = .{ .TIMER_UNIT0_WORK_EN = 1 };
    try prepare_deadline_timer(&clock, &conf, &tick);
    try std.testing.expectEqual(0, clock.writes);
    try std.testing.expectEqual(0, conf.writes);

    clock.value = .{ .REG_SYSTIMER_APB_CLK_EN = 0, .REG_SYSTIMER_CLK_EN = 0, .REG_SYSTIMER_RST_EN = 1 };
    conf.value = .{};
    const previous_clock = clock.value;
    const previous_conf = conf.value;
    tick.running = false;
    try std.testing.expectError(error.SystimerUnavailable, prepare_deadline_timer(&clock, &conf, &tick));
    try std.testing.expectEqual(previous_clock, clock.value);
    try std.testing.expectEqual(previous_conf, conf.value);
    tick.running = true;
    try prepare_deadline_timer(&clock, &conf, &tick);
    try std.testing.expectEqual(0, clock.value.REG_SYSTIMER_CLK_SRC_SEL);
    try std.testing.expectEqual(1, conf.value.TIMER_UNIT0_WORK_EN);
}

test "S31 CPU switches leave REF_240M open for other users" {
    const Ref = RegisterModel(struct { REG_REF_240M_CLK_EN: u1 = 1 });
    var model: Ref = .{};
    for ([_]hp.Source{ .xtal, .pll_f240m, .xtal, .cpll }) |source| {
        enable_ref_240m(&model, source);
        try std.testing.expectEqual(1, model.value.REG_REF_240M_CLK_EN);
    }
    try std.testing.expectEqual(0, model.writes);
    model.value.REG_REF_240M_CLK_EN = 0;
    enable_ref_240m(&model, .pll_f240m);
    enable_ref_240m(&model, .xtal);
    try std.testing.expectEqual(1, model.value.REG_REF_240M_CLK_EN);
    try std.testing.expectEqual(1, model.writes);
}

test "S31 shared gate cleanup releases only gates opened by the caller" {
    const Gate = RegisterModel(struct { enabled: u1 = 1 });
    var model: Gate = .{};
    const inherited = open_gate(&model, "enabled");
    release_gate(&model, "enabled", inherited);
    try std.testing.expectEqual(1, model.value.enabled);
    try std.testing.expectEqual(0, model.writes);

    model.value.enabled = 0;
    const acquired = open_gate(&model, "enabled");
    release_gate(&model, "enabled", acquired);
    try std.testing.expectEqual(0, model.value.enabled);
    try std.testing.expectEqual(2, model.writes);
}

/// Peripheral clocks hold the current tree rate until their last owner leaves.
/// IDF v6.1.1 target LL clock/reset bindings are listed in the peripheral design.
pub const Peripheral = enum {
    i2c0,
    i2c1,
    gpspi2,
    gpspi3,
    ledc0,
    ledc1,
    rmt,
    timg0,
    timg1,
    ahb_dma,
    axi_dma,
    lp_dma,
    adc,
    twai0,
    twai1,
    i2s0,
    i2s1,
    pcnt0,
    pcnt1,
    mcpwm0,
    mcpwm1,
    mcpwm2,
    mcpwm3,
};
pub const Parent = enum { xtal, sys, apb };
pub const LeaseError = error{ Busy, Unavailable, ReadbackFailed };
const peripheral_count = @typeInfo(Peripheral).@"enum".field_names.len;
const GateState = struct { head: ?*PeripheralLease = null, opened: u32 = 0 };
var peripheral_states: [peripheral_count]GateState = @splat(.{});
var peripheral_leases: u16 = 0;

/// Stationary caller-owned storage. Do not move or copy a live lease.
pub const PeripheralLease = struct {
    next: ?*PeripheralLease = null,
    peripheral: Peripheral = .i2c0,
    rate_hz: u32 = 0,

    pub fn claim(self: *PeripheralLease, peripheral: Peripheral, parent: Parent) (LeaseError || error{ ClockUpdateTimeout, UnsupportedRate })!void {
        @import("../primary_guard.zig").require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (find_lease(self) != null or peripheral_leases == std.math.maxInt(u16)) return error.Busy;
        const frequencies = try read_frequencies();
        const rate = switch (parent) {
            .xtal => xtal_hz,
            .sys => frequencies.sys,
            .apb => frequencies.apb,
        };
        return self.claim_locked(peripheral, rate, peripheral_gate(peripheral));
    }

    fn claim_locked(self: *PeripheralLease, peripheral: Peripheral, rate: u32, binding: hp.ModuleGate) LeaseError!void {
        if (find_lease(self) != null or peripheral_leases == std.math.maxInt(u16)) return error.Busy;
        const state = &peripheral_states[@backingInt(peripheral)];
        const word = shared.VolatileWord{ .ptr = binding.register };
        if (state.head == null) {
            state.opened = binding.enable_bits & ~word.read();
            word.write(word.read() | binding.enable_bits);
            if (word.read() & (binding.enable_bits | binding.reset_bits) != binding.enable_bits) {
                word.write(word.read() & ~state.opened);
                state.opened = 0;
                return error.ReadbackFailed;
            }
        }
        self.* = .{ .next = state.head, .peripheral = peripheral, .rate_hz = rate };
        state.head = self;
        peripheral_leases += 1;
    }

    /// Check reset admission without touching hardware. Hold an outer critical
    /// section through reset when reserving driver fault state between them.
    pub fn check_reset(self: *PeripheralLease) LeaseError!void {
        @import("../primary_guard.zig").require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const state = find_lease(self) orelse return error.Unavailable;
        if (state.head != self or self.next != null) return error.Busy;
    }

    /// Reset is distinct from acquiring a gate, and requires exclusive ownership.
    pub fn reset(self: *PeripheralLease) LeaseError!void {
        @import("../primary_guard.zig").require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.check_reset();
        const binding = peripheral_gate(self.peripheral);
        binding.reset(shared, microzig.interrupt);
        // Group reset restores FLASHBOOT protection. Disable it before returning.
        // IDF esp_hal_timg/esp32s31/include/hal/timg_ll.h:35-75.
        switch (self.peripheral) {
            .timg0 => shared.disable_main_watchdog(microzig.interrupt, microzig.chip.peripherals.TIMG0, 0x50d83aa1),
            .timg1 => shared.disable_main_watchdog(microzig.interrupt, microzig.chip.peripherals.TIMG1, 0x50d83aa1),
            else => {},
        }
        if (binding.register.* & binding.reset_bits != 0) return error.ReadbackFailed;
    }

    pub fn readback(self: *PeripheralLease) LeaseError!bool {
        @import("../primary_guard.zig").require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        _ = find_lease(self) orelse return error.Unavailable;
        const binding = peripheral_gate(self.peripheral);
        return binding.register.* & (binding.enable_bits | binding.reset_bits) == binding.enable_bits;
    }

    /// Caller establishes peripheral idle before releasing its gate and rate.
    pub fn deinit(self: *PeripheralLease) LeaseError!void {
        @import("../primary_guard.zig").require_primary();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const state = find_lease(self) orelse return;
        self.deinit_locked(state, peripheral_gate(self.peripheral));
    }

    fn deinit_locked(self: *PeripheralLease, state: *GateState, binding: hp.ModuleGate) void {
        var link = &state.head;
        while (link.*) |node| {
            if (node == self) {
                link.* = node.next;
                break;
            }
            link = &node.next;
        }
        if (state.head == null) {
            binding.register.* &= ~state.opened;
            state.opened = 0;
        }
        peripheral_leases -= 1;
        self.* = .{};
    }
};

fn find_lease(lease: *PeripheralLease) ?*GateState {
    for (&peripheral_states) |*state| {
        var node = state.head;
        while (node) |current| : (node = current.next) {
            if (current == lease) return state;
        }
    }
    return null;
}

fn peripheral_binding(reg: anytype, comptime enables: []const []const u8, comptime reset_field: []const u8) hp.ModuleGate {
    const Word = @TypeOf(reg.read());
    var bits: u32 = 0;
    inline for (enables) |field| bits |= @as(u32, 1) << @bitOffsetOf(Word, field);
    return .{ .register = &reg.raw, .enable_bits = bits, .reset_bits = @as(u32, 1) << @bitOffsetOf(Word, reset_field) };
}

fn peripheral_gate(peripheral: Peripheral) hp.ModuleGate {
    const lp = microzig.chip.peripherals.LP_PERICLKRST;
    return switch (peripheral) {
        .i2c0 => peripheral_binding(&regs.I2C0_CTRL0, &.{ "REG_I2C0_APB_CLK_EN", "REG_I2C0_CLK_EN" }, "REG_I2C0_RST_EN"),
        .i2c1 => peripheral_binding(&regs.I2C1_CTRL0, &.{ "REG_I2C1_APB_CLK_EN", "REG_I2C1_CLK_EN" }, "REG_I2C1_RST_EN"),
        .gpspi2 => peripheral_binding(&regs.GPSPI2_CTRL0, &.{ "REG_GPSPI2_SYS_CLK_EN", "REG_GPSPI2_APB_CLK_EN", "REG_GPSPI2_HS_CLK_EN", "REG_GPSPI2_MST_CLK_EN" }, "REG_GPSPI2_RST_EN"),
        .gpspi3 => peripheral_binding(&regs.GPSPI3_CTRL0, &.{ "REG_GPSPI3_SYS_CLK_EN", "REG_GPSPI3_APB_CLK_EN", "REG_GPSPI3_HS_CLK_EN", "REG_GPSPI3_MST_CLK_EN" }, "REG_GPSPI3_RST_EN"),
        .ledc0 => peripheral_binding(&regs.LEDC_CTRL0, &.{ "REG_LEDC0_APB_CLK_EN", "REG_LEDC0_CLK_EN" }, "REG_LEDC0_RST_EN"),
        .ledc1 => peripheral_binding(&regs.LEDC_CTRL0, &.{ "REG_LEDC1_APB_CLK_EN", "REG_LEDC1_CLK_EN" }, "REG_LEDC1_RST_EN"),
        .rmt => peripheral_binding(&regs.RMT_CTRL0, &.{ "REG_RMT_SYS_CLK_EN", "REG_RMT_CLK_EN" }, "REG_RMT_RST_EN"),
        .timg0 => peripheral_binding(&regs.TIMERGRP0_CTRL0, &.{"REG_TIMERGRP0_APB_CLK_EN"}, "REG_TIMERGRP0_RST_EN"),
        .timg1 => peripheral_binding(&regs.TIMERGRP1_CTRL0, &.{"REG_TIMERGRP1_APB_CLK_EN"}, "REG_TIMERGRP1_RST_EN"),
        .ahb_dma => peripheral_binding(&regs.AHB_PDMA_CTRL0, &.{"REG_AHB_PDMA_SYS_CLK_EN"}, "REG_AHB_PDMA_RST_EN"),
        .axi_dma => peripheral_binding(&regs.AXI_PDMA_CTRL0, &.{"REG_AXI_PDMA_SYS_CLK_EN"}, "REG_AXI_PDMA_RST_EN"),
        .lp_dma => peripheral_binding(&lp.AHB_DMA_CTRL, &.{"LP_AHB_DMA_CLK_EN"}, "LP_AHB_DMA_RST_EN"),
        .adc => peripheral_binding(&lp.ADC_CTRL, &.{"LP_ADC_CLK_EN"}, "LP_ADC_RST_EN"),
        .twai0 => peripheral_binding(&regs.TWAI0_CTRL0, &.{ "REG_TWAI0_APB_CLK_EN", "REG_TWAI0_CLK_EN" }, "REG_TWAI0_RST_EN"),
        .twai1 => peripheral_binding(&regs.TWAI1_CTRL0, &.{ "REG_TWAI1_APB_CLK_EN", "REG_TWAI1_CLK_EN" }, "REG_TWAI1_RST_EN"),
        .i2s0 => peripheral_binding(&regs.I2S0_CTRL0, &.{"REG_I2S0_APB_CLK_EN"}, "REG_I2S0_APB_RST_EN"),
        .i2s1 => peripheral_binding(&regs.I2S1_CTRL0, &.{"REG_I2S1_APB_CLK_EN"}, "REG_I2S1_APB_RST_EN"),
        .pcnt0 => peripheral_binding(&regs.PCNT_CTRL0, &.{"REG_PCNT0_APB_CLK_EN"}, "REG_PCNT0_RST_EN"),
        .pcnt1 => peripheral_binding(&regs.PCNT_CTRL0, &.{"REG_PCNT1_APB_CLK_EN"}, "REG_PCNT1_RST_EN"),
        .mcpwm0 => peripheral_binding(&regs.MCPWM0_CTRL0, &.{ "REG_MCPWM0_APB_CLK_EN", "REG_MCPWM0_CLK_EN" }, "REG_MCPWM0_RST_EN"),
        .mcpwm1 => peripheral_binding(&regs.MCPWM1_CTRL0, &.{ "REG_MCPWM1_APB_CLK_EN", "REG_MCPWM1_CLK_EN" }, "REG_MCPWM1_RST_EN"),
        .mcpwm2 => peripheral_binding(&regs.MCPWM2_CTRL0, &.{ "REG_MCPWM2_APB_CLK_EN", "REG_MCPWM2_CLK_EN" }, "REG_MCPWM2_RST_EN"),
        .mcpwm3 => peripheral_binding(&regs.MCPWM3_CTRL0, &.{ "REG_MCPWM3_APB_CLK_EN", "REG_MCPWM3_CLK_EN" }, "REG_MCPWM3_RST_EN"),
    };
}

test "S31 gate leases retain inherited bits, siblings and rates" {
    var word: u32 = 0x80000001;
    const binding: hp.ModuleGate = .{ .register = &word, .enable_bits = 3, .reset_bits = 4 };
    var first: PeripheralLease = .{};
    var second: PeripheralLease = .{};
    try first.claim_locked(.ledc0, 40_000_000, binding);
    try std.testing.expectEqual(0x80000003, word);
    try std.testing.expectError(error.Busy, first.claim_locked(.ledc1, 40_000_000, binding));
    try second.claim_locked(.ledc0, 40_000_000, binding);
    try std.testing.expectEqual(2, peripheral_leases);
    first.deinit_locked(find_lease(&first).?, binding);
    try std.testing.expect(find_lease(&first) == null);
    try std.testing.expect(find_lease(&second) != null);
    try std.testing.expectEqual(0x80000003, word);
    second.deinit_locked(find_lease(&second).?, binding);
    try std.testing.expectEqual(0x80000001, word);
    try std.testing.expectEqual(0, peripheral_leases);
    try std.testing.expect(find_lease(&second) == null);
}

test "S31 shared clock word preserves independently leased groups" {
    var word: u32 = 0x80000000;
    const first_gate: hp.ModuleGate = .{ .register = &word, .enable_bits = 3, .reset_bits = 4 };
    const second_gate: hp.ModuleGate = .{ .register = &word, .enable_bits = 0x30, .reset_bits = 0x40 };
    var first: PeripheralLease = .{};
    var second: PeripheralLease = .{};
    try first.claim_locked(.ledc0, xtal_hz, first_gate);
    try second.claim_locked(.ledc1, xtal_hz, second_gate);
    try std.testing.expectEqual(0x80000033, word);
    first.deinit_locked(find_lease(&first).?, first_gate);
    try std.testing.expectEqual(0x80000030, word);
    second.deinit_locked(find_lease(&second).?, second_gate);
    try std.testing.expectEqual(0x80000000, word);
    word = 4;
    try std.testing.expectError(error.ReadbackFailed, first.claim_locked(.ledc0, xtal_hz, first_gate));
    try std.testing.expectEqual(4, word);
    try std.testing.expectEqual(0, peripheral_leases);
    try std.testing.expect(find_lease(&first) == null);
}
