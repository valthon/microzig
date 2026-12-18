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
pub const Frequencies = hp.Frequencies;

pub const Config = struct {
    source: hp.Source,
    dividers: hp.Dividers = .{},

    pub const default: Config = from_common(cpll_configs[0]);

    pub fn from_common(config: hp.Config) Config {
        return .{ .source = config.source, .dividers = config.dividers };
    }

    pub fn apply(self: Config) !u32 {
        const cfg: hp.Config = .{ .source = self.source, .dividers = self.dividers };
        try cfg.validate(xtal_hz, &cpll_configs);
        const fields = cfg.encode();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        // Avoid overwriting a previous update still in flight.
        if (regs.ROOT_CLK_CTRL0.read().REG_SOC_CLK_UPDATE != 0) return error.ClockUpdateTimeout;
        if (self.source == .cpll and self.dividers.cpu < 4 and !regulator_ready())
            return error.RegulatorNotReady;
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
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (regs.ROOT_CLK_CTRL0.read().REG_SOC_CLK_UPDATE != 0) return error.ClockUpdateTimeout;
    const source_hz: u32 = switch (@as(hp.Source, @fromBackingInt(regs.SOC_CLK_SEL.read().REG_SOC_CLK_SEL))) {
        .xtal => xtal_hz,
        .cpll => cpll_hz,
        .rc_fast, .pll_f240m => return error.UnsupportedRate,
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
pub fn configure_regulator() void {
    regulator.modify(.{
        .HP_ACTIVE_HP_REGULATOR_DBIAS = 28,
        .DIG_REGULATOR0_DBIAS_SEL = 1,
        .DIG_DBIAS_INIT = 1,
        .HP_ACTIVE_HP_REGULATOR_XPD = 1,
    });
    if (!regulator_ready()) @panic("S31 HP regulator configuration failed to latch");
}

pub fn regulator_ready() bool {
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
    gates[@backingInt(module)].enable(shared, microzig.interrupt);
}

pub fn reset(module: Module) void {
    gates[@backingInt(module)].reset(shared, microzig.interrupt);
}

pub fn init_systimer() void {
    shared.guarded_modify(microzig.interrupt, &regs.SYSTIMER_CTRL0, .{ .REG_SYSTIMER_CLK_SRC_SEL = 0 });
    enable(.systimer);
    // IDF systimer_ll_enable_clock keeps the internal register clock on.
    shared.guarded_modify(microzig.interrupt, &microzig.chip.peripherals.SYSTIMER.CONF, .{ .CLK_EN = 1 });
}

const USB_BBPLL_Error = error{ BbpllCalibrationTimeout, SystimerUnavailable };

/// Return whether this call started and calibrated the USB clock source.
pub fn ensure_usb_bbpll(comptime systimer: type) USB_BBPLL_Error!bool {
    const p = microzig.chip.peripherals;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const active = &p.PMU_HP_CLOCK.HP_ACTIVE_HP_CK_POWER;
    const root_gate = &p.HP_ALIVE_SYS.HP_CLK_CTRL;
    const power_on = .{ .HP_ACTIVE_XPD_BBPLL = 1, .HP_ACTIVE_XPD_BBPLL_I2C = 1 };

    // clk_ll_bbpll_disable clears the root gate. The PMU active-state
    // configuration can be zero while the factory USB connection is live.
    if (root_gate.read().HP_SPLL_480M_CLK_EN != 0) {
        active.modify(power_on);
        return false;
    }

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
    p.LP_PERICLKRST.I2CMST_CTRL.modify(.{ .LP_I2CMST_CLK_EN = 1 });
    const limit: u32 = @intCast(10_000 * systimer.ticks_per_us());
    try qualify_bbpll(cal, systimer.unit(0), limit);
    return true;
}

fn qualify_bbpll(cal: anytype, unit: anytype, limit: u32) USB_BBPLL_Error!void {
    const start = unit.try_read() catch return error.SystimerUnavailable;
    cal.modify(.{ .REG_BBPLL_CAL_STOP = 1 });
    try wait_bbpll_calibration(cal, unit, start, limit, 0);
    cal.modify(.{ .REG_BBPLL_CAL_STOP = 0 });
    try wait_bbpll_calibration(cal, unit, start, limit, 1);
    cal.modify(.{ .REG_BBPLL_CAL_STOP = 1 });
}

fn wait_bbpll_calibration(cal: anytype, unit: anytype, start: u52, limit: u32, expected: u1) USB_BBPLL_Error!void {
    for (0..limit) |_| {
        const now = unit.try_read() catch return error.SystimerUnavailable;
        if (now -% start >= limit) break;
        if (cal.read().REG_BBPLL_CAL_END == expected) return;
    }
    return error.BbpllCalibrationTimeout;
}

test "BBPLL qualification requires a fresh low to high completion" {
    const Model = struct {
        samples: []const u1,
        reads: usize = 0,
        ticks: u52 = 0,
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
            self.ticks += 1;
            return self.ticks;
        }
    };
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
