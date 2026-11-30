//! ESP32-H2 retained-peripheral and deep sleep profiles.
//! ESP-IDF v6.1.1 esp_hw_support/port/esp32h2/{pmu_init,pmu_param,pmu_sleep}.c
//! and private_include/pmu_param.h. Field layout is H2 TRM v1.2 §11.10.
const p = @import("microzig").chip.peripherals;
const r = p.PMU;
const clock = @import("clocks/sleep_h2.zig");

pub const RegisterProbe = struct {
    phase: []const u8,
    name: []const u8,
    address: usize,
    current: u32,
    would_write: u32,
    mask: u32,
};
pub const Visitor = *const fn (RegisterProbe) void;

const Plan = struct {
    phase: []const u8,
    probe: ?Visitor,
    inline fn fields(self: Plan, comptime name: []const u8, values: anytype) void {
        const reg = &@field(r, name);
        if (self.probe) |visit| {
            const T = @TypeOf(reg.read());
            var mask: T = @bitCast(@as(u32, 0));
            var value: T = @bitCast(@as(u32, 0));
            inline for (@typeInfo(@TypeOf(values)).@"struct".field_names) |field| {
                @field(mask, field) = ~@as(@TypeOf(@field(mask, field)), 0);
                @field(value, field) = @field(values, field);
            }
            const bits: u32 = @bitCast(mask);
            const current = reg.raw;
            visit(.{
                .phase = self.phase,
                .name = name,
                .address = @intFromPtr(reg),
                .current = current,
                .would_write = (current & ~bits) | @as(u32, @bitCast(value)),
                .mask = bits,
            });
        } else reg.modify(values);
    }

    inline fn word(self: Plan, comptime name: []const u8, value: u32) void {
        const reg = &@field(r, name);
        if (self.probe) |visit| {
            visit(.{
                .phase = self.phase,
                .name = name,
                .address = @intFromPtr(reg),
                .current = reg.raw,
                .would_write = value,
                .mask = 0xffffffff,
            });
        } else reg.write_raw(value);
    }
};

const Bias = struct {
    hp: u5,
    lp: u5,
    deep_lp: u5,

    fn from_fuses() Bias {
        // efuse_hal_blk_version() and get_{act_hp,act_lp,slp_lp}_dbias.
        const data4 = p.EFUSE.RD_SYS_PART1_DATA4.read().SYS_DATA_PART1_4;
        const major: u2 = @truncate(data4 >> 5);
        const minor: u3 = @truncate(data4 >> 2);
        if (@as(u16, major) * 10 + minor < 3) return .{ .hp = 17, .lp = 18, .deep_lp = 6 };
        const fuse = p.EFUSE.RD_MAC_SYS_2.read();
        return .{
            .hp = if (fuse.ACTIVE_HP_DBIAS == 0) 17 else fuse.ACTIVE_HP_DBIAS +| 2,
            .lp = if (fuse.ACTIVE_LP_DBIAS == 0) 18 else fuse.ACTIVE_LP_DBIAS +| 2,
            .deep_lp = if (fuse.DSLP_DBIAS == 0) 6 else fuse.DSLP_DBIAS,
        };
    }
};

pub fn init(probe: ?Visitor) void {
    const plan: Plan = .{ .phase = "init", .probe = probe };
    const bias = Bias.from_fuses();

    // IDF clears all software domain overrides and leaves retention DMA off.
    inline for (.{
        "POWER_PD_TOP_CNTL",       "POWER_PD_HPAON_CNTL",   "POWER_PD_HPCPU_CNTL",
        "POWER_PD_HPPERI_RESERVE", "POWER_PD_HPWIFI_CNTL",  "POWER_PD_LPPERI_CNTL",
        "HP_ACTIVE_DIG_POWER",     "HP_ACTIVE_HP_SYS_CNTL", "HP_MODEM_ICG_HP_FUNC",
        "HP_MODEM_ICG_HP_APB",     "HP_MODEM_ICG_MODEM",    "HP_SLEEP_ICG_HP_APB",
    }) |name| plan.word(name, 0);
    plan.fields("POWER_PD_MEM_CNTL", .{ .FORCE_HP_MEM_NO_ISO = 0 });
    plan.word("HP_ACTIVE_ICG_HP_FUNC", 0xffffffff);
    plan.word("HP_ACTIVE_ICG_HP_APB", 0xffffffff);
    plan.word("HP_ACTIVE_ICG_MODEM", 0);
    plan.word("HP_ACTIVE_BACKUP_CLK", 0xffffffff);
    plan.word("HP_MODEM_BACKUP_CLK", 0xffffffff);
    plan.word("HP_SLEEP_BACKUP_CLK", 0xffffffff);
    plan.fields("HP_ACTIVE_BACKUP", .{
        .HP_SLEEP2ACTIVE_BACKUP_MODEM_CLK_CODE = 3,
        .HP_MODEM2ACTIVE_BACKUP_MODEM_CLK_CODE = 1,
        .HP_ACTIVE_RETENTION_MODE = 0,
        .HP_SLEEP2ACTIVE_RETENTION_EN = 0,
        .HP_MODEM2ACTIVE_RETENTION_EN = 0,
        .HP_SLEEP2ACTIVE_BACKUP_CLK_SEL = 0,
        .HP_MODEM2ACTIVE_BACKUP_CLK_SEL = 0,
        .HP_SLEEP2ACTIVE_BACKUP_MODE = 0,
        .HP_MODEM2ACTIVE_BACKUP_MODE = 2,
        .HP_SLEEP2ACTIVE_BACKUP_EN = 0,
        .HP_MODEM2ACTIVE_BACKUP_EN = 0,
    });
    plan.fields("HP_MODEM_BACKUP", .{
        .HP_SLEEP2MODEM_BACKUP_MODEM_CLK_CODE = 3,
        .HP_MODEM_RETENTION_MODE = 0,
        .HP_SLEEP2MODEM_RETENTION_EN = 0,
        .HP_SLEEP2MODEM_BACKUP_CLK_SEL = 0,
        .HP_SLEEP2MODEM_BACKUP_MODE = 1,
        .HP_SLEEP2MODEM_BACKUP_EN = 0,
    });
    plan.fields("HP_SLEEP_BACKUP", .{
        .HP_MODEM2SLEEP_BACKUP_MODEM_CLK_CODE = 3,
        .HP_ACTIVE2SLEEP_BACKUP_MODEM_CLK_CODE = 3,
        .HP_SLEEP_RETENTION_MODE = 0,
        .HP_MODEM2SLEEP_RETENTION_EN = 0,
        .HP_ACTIVE2SLEEP_RETENTION_EN = 0,
        .HP_MODEM2SLEEP_BACKUP_CLK_SEL = 0,
        .HP_ACTIVE2SLEEP_BACKUP_CLK_SEL = 0,
        .HP_MODEM2SLEEP_BACKUP_MODE = 5,
        .HP_ACTIVE2SLEEP_BACKUP_MODE = 4,
        .HP_MODEM2SLEEP_BACKUP_EN = 0,
        .HP_ACTIVE2SLEEP_BACKUP_EN = 0,
    });
    plan.fields("HP_ACTIVE_HP_CK_POWER", .{
        .HP_ACTIVE_I2C_ISO_EN = 0,
        .HP_ACTIVE_I2C_RETENTION = 0,
        .HP_ACTIVE_XPD_BB_I2C = 1,
        .HP_ACTIVE_XPD_BBPLL_I2C = 1,
        .HP_ACTIVE_XPD_BBPLL = 1,
    });
    plan.fields("HP_ACTIVE_SYSCLK", .{
        .HP_ACTIVE_DIG_SYS_CLK_NO_DIV = 0,
        .HP_ACTIVE_ICG_SYS_CLOCK_EN = 1,
        .HP_ACTIVE_SYS_CLK_SLP_SEL = 0,
        .HP_ACTIVE_ICG_SLP_SEL = 0,
        .HP_ACTIVE_DIG_SYS_CLK_SEL = 0,
    });
    plan.fields("HP_ACTIVE_BIAS", .{ .HP_ACTIVE_XPD_TRX = 1, .HP_ACTIVE_XPD_BIAS = 1, .HP_ACTIVE_PD_CUR = 0, .SLEEP = 0 });
    plan.fields("HP_ACTIVE_HP_REGULATOR0", .{
        .HP_ACTIVE_HP_REGULATOR_SLP_MEM_XPD = 0,
        .HP_ACTIVE_HP_REGULATOR_SLP_LOGIC_XPD = 0,
        .HP_ACTIVE_HP_REGULATOR_XPD = 1,
        .HP_ACTIVE_HP_REGULATOR_SLP_MEM_DBIAS = 0,
        .HP_ACTIVE_HP_REGULATOR_SLP_LOGIC_DBIAS = 0,
        .HP_ACTIVE_HP_REGULATOR_DBIAS = bias.hp,
    });
    plan.fields("HP_ACTIVE_HP_REGULATOR1", .{ .HP_ACTIVE_HP_REGULATOR_DRV_B = 0x1a });
    plan.fields("HP_ACTIVE_XTAL", .{ .HP_ACTIVE_XPD_XTAL = 1 });

    plan.fields("HP_MODEM_DIG_POWER", .{ .HP_MODEM_HP_MEM_DSLP = 1, .HP_MODEM_PD_HP_CPU_PD_EN = 1 });
    plan.fields("HP_MODEM_HP_CK_POWER", .{
        .HP_MODEM_I2C_ISO_EN = 0,
        .HP_MODEM_I2C_RETENTION = 0,
        .HP_MODEM_XPD_BB_I2C = 1,
        .HP_MODEM_XPD_BBPLL_I2C = 1,
        .HP_MODEM_XPD_BBPLL = 1,
    });
    plan.fields("HP_MODEM_SYSCLK", .{
        .HP_MODEM_DIG_SYS_CLK_NO_DIV = 0,
        .HP_MODEM_ICG_SYS_CLOCK_EN = 1,
        .HP_MODEM_SYS_CLK_SLP_SEL = 1,
        .HP_MODEM_ICG_SLP_SEL = 1,
        .HP_MODEM_DIG_SYS_CLK_SEL = 1,
    });
    plan.fields("HP_MODEM_HP_SYS_CNTL", .{
        .HP_MODEM_UART_WAKEUP_EN = 1,
        .HP_MODEM_LP_PAD_HOLD_ALL = 0,
        .HP_MODEM_HP_PAD_HOLD_ALL = 0,
        .HP_MODEM_DIG_PAD_SLP_SEL = 1,
        .HP_MODEM_DIG_PAUSE_WDT = 1,
        .HP_MODEM_DIG_CPU_STALL = 1,
    });
    plan.fields("HP_MODEM_BIAS", .{ .HP_MODEM_XPD_TRX = 1, .HP_MODEM_XPD_BIAS = 1, .HP_MODEM_PD_CUR = 0, .SLEEP = 0 });
    plan.fields("HP_MODEM_HP_REGULATOR0", .{
        .HP_MODEM_HP_REGULATOR_SLP_MEM_XPD = 0,
        .HP_MODEM_HP_REGULATOR_SLP_LOGIC_XPD = 0,
        .HP_MODEM_HP_REGULATOR_XPD = 1,
        .HP_MODEM_HP_REGULATOR_SLP_MEM_DBIAS = 0,
        .HP_MODEM_HP_REGULATOR_SLP_LOGIC_DBIAS = 0,
        .HP_MODEM_HP_REGULATOR_DBIAS = bias.hp,
    });
    plan.fields("HP_MODEM_HP_REGULATOR1", .{ .HP_MODEM_HP_REGULATOR_DRV_B = 0x1b });
    plan.fields("HP_MODEM_XTAL", .{ .HP_MODEM_XPD_XTAL = 1 });

    plan.fields("HP_SLEEP_LP_REGULATOR0", .{
        .HP_SLEEP_LP_REGULATOR_SLP_XPD = 0,
        .HP_SLEEP_LP_REGULATOR_XPD = 1,
        .HP_SLEEP_LP_REGULATOR_SLP_DBIAS = 0,
        .HP_SLEEP_LP_REGULATOR_DBIAS = bias.lp,
    });
    plan.fields("HP_SLEEP_LP_REGULATOR1", .{ .HP_SLEEP_LP_REGULATOR_DRV_B = 0 });
    plan.fields("SLP_WAKEUP_CNTL3", .{ .SLEEP_PRT_SEL = 2 });
    plan.fields("IMM_MODEM_ICG", .{ .UPDATE_DIG_ICG_MODEM_EN = 1 });
    plan.fields("IMM_SLEEP_SYSCLK", .{ .UPDATE_DIG_ICG_SWITCH = 1 });
}

pub const Profile = struct {
    deep: bool,
    ext1: bool,
    guard_runs: bool,
};

pub const Waits = struct {
    min: u8,
    lp_analog: u8,
    hp_analog: u16,
    power: u7,
    pll: u16,
    xtal: u16,

    pub fn init(periods: clock.Periods, deep: bool) error{UnsupportedClock}!Waits {
        const cycles = clock.Periods.cycles;
        const min = cycles(periods.slow, 450);
        // LP analog wait is in slow cycles (pmu_ll.h and the default
        // PMU_LP_ANALOG_WAIT_TARGET_CYCLES comment in pmu_param.h).
        const lp_analog = cycles(periods.slow, 154);
        const hp_analog = cycles(periods.fast, 154);
        const power = cycles(periods.fast, 2);
        const pll = cycles(periods.fast, 50);
        const xtal = cycles(if (deep) periods.fast else periods.slow, 250);
        if (min == 0 or lp_analog == 0 or hp_analog == 0 or power == 0 or
            min > 255 or lp_analog > 255 or hp_analog > 65535 or power > 127 or
            pll > 65535 or xtal > 65535) return error.UnsupportedClock;
        return .{
            .min = @intCast(min),
            .lp_analog = @intCast(lp_analog),
            .hp_analog = @intCast(hp_analog),
            .power = @intCast(power),
            .pll = @intCast(pll),
            .xtal = @intCast(xtal),
        };
    }
};

pub fn configure(profile: Profile, waits: Waits, probe: ?Visitor) void {
    const deep = profile.deep;
    const plan: Plan = .{ .phase = if (deep) "deep" else "light", .probe = probe };
    const bias = Bias.from_fuses();
    plan.fields("HP_SLEEP_DIG_POWER", .{
        .HP_SLEEP_VDD_SPI_PD_EN = @intFromBool(deep),
        .HP_SLEEP_HP_MEM_DSLP = 0,
        .HP_SLEEP_PD_HP_MEM_PD_EN = 0,
        .HP_SLEEP_PD_HP_WIFI_PD_EN = @intFromBool(deep),
        .HP_SLEEP_PD_HP_CPU_PD_EN = @intFromBool(deep),
        .HP_SLEEP_PD_HP_AON_PD_EN = 0,
        .HP_SLEEP_PD_TOP_PD_EN = @intFromBool(deep),
    });
    plan.fields("HP_SLEEP_HP_CK_POWER", .{
        .HP_SLEEP_I2C_ISO_EN = 1,
        .HP_SLEEP_I2C_RETENTION = 1,
        .HP_SLEEP_XPD_BB_I2C = 0,
        .HP_SLEEP_XPD_BBPLL_I2C = 0,
        .HP_SLEEP_XPD_BBPLL = 0,
    });
    plan.fields("HP_SLEEP_XTAL", .{ .HP_SLEEP_XPD_XTAL = @intFromBool(!deep) });
    plan.word("HP_SLEEP_LP_DIG_POWER", 0);
    plan.fields("HP_SLEEP_LP_CK_POWER", .{
        .HP_SLEEP_XPD_XTAL32K = 0,
        .HP_SLEEP_XPD_RC32K = 0,
        .HP_SLEEP_XPD_FOSC_CLK = 1,
        .HP_SLEEP_PD_OSC_CLK = 0,
    });
    plan.fields("LP_SLEEP_LP_DIG_POWER", .{
        .LP_SLEEP_BOD_SOURCE_SEL = 0,
        .LP_SLEEP_VDDBAT_MODE = 0,
        .LP_SLEEP_LP_MEM_DSLP = 1,
        .LP_SLEEP_PD_LP_PERI_PD_EN = @intFromBool(deep and !profile.ext1),
    });
    plan.fields("LP_SLEEP_LP_CK_POWER", .{
        .LP_SLEEP_XPD_XTAL32K = 0,
        .LP_SLEEP_XPD_RC32K = 0,
        .LP_SLEEP_XPD_FOSC_CLK = @intFromBool(!deep),
        .LP_SLEEP_PD_OSC_CLK = 0,
    });
    plan.fields("LP_SLEEP_XTAL", .{ .LP_SLEEP_XPD_XTAL = @intFromBool(!deep) });
    plan.word("HP_SLEEP_ICG_HP_FUNC", 0);
    plan.fields("HP_SLEEP_ICG_MODEM", .{ .HP_SLEEP_DIG_ICG_MODEM_CODE = 2 });
    plan.fields("HP_SLEEP_SYSCLK", .{
        .HP_SLEEP_DIG_SYS_CLK_NO_DIV = 0,
        .HP_SLEEP_ICG_SYS_CLOCK_EN = 0,
        .HP_SLEEP_SYS_CLK_SLP_SEL = 1,
        .HP_SLEEP_ICG_SLP_SEL = 1,
        .HP_SLEEP_DIG_SYS_CLK_SEL = 0,
    });
    plan.fields("HP_SLEEP_HP_SYS_CNTL", .{
        .HP_SLEEP_UART_WAKEUP_EN = 0,
        .HP_SLEEP_LP_PAD_HOLD_ALL = 0,
        .HP_SLEEP_HP_PAD_HOLD_ALL = 0,
        .HP_SLEEP_DIG_PAD_SLP_SEL = @intFromBool(!deep),
        .HP_SLEEP_DIG_PAUSE_WDT = @intFromBool(!profile.guard_runs),
        .HP_SLEEP_DIG_CPU_STALL = 1,
    });
    plan.fields("HP_SLEEP_BIAS", .{ .HP_SLEEP_XPD_TRX = @intFromBool(!deep), .HP_SLEEP_XPD_BIAS = 0, .HP_SLEEP_PD_CUR = 0, .SLEEP = 0 });
    plan.fields("HP_SLEEP_HP_REGULATOR0", .{
        .HP_SLEEP_HP_REGULATOR_SLP_MEM_XPD = 0,
        .HP_SLEEP_HP_REGULATOR_SLP_LOGIC_XPD = 0,
        .HP_SLEEP_HP_REGULATOR_XPD = @intFromBool(!deep),
        .HP_SLEEP_HP_REGULATOR_SLP_MEM_DBIAS = 0,
        .HP_SLEEP_HP_REGULATOR_SLP_LOGIC_DBIAS = 0,
        .HP_SLEEP_HP_REGULATOR_DBIAS = if (deep) @as(u5, 0) else bias.hp,
    });
    plan.fields("HP_SLEEP_HP_REGULATOR1", .{ .HP_SLEEP_HP_REGULATOR_DRV_B = if (deep) @as(u24, 0) else 0xfffff8 });
    plan.fields("LP_SLEEP_BIAS", .{ .LP_SLEEP_XPD_BIAS = 0, .LP_SLEEP_PD_CUR = @intFromBool(deep), .SLEEP = @intFromBool(deep) });
    plan.fields("LP_SLEEP_LP_REGULATOR0", .{
        .LP_SLEEP_LP_REGULATOR_SLP_XPD = 0,
        .LP_SLEEP_LP_REGULATOR_XPD = 1,
        .LP_SLEEP_LP_REGULATOR_SLP_DBIAS = 0,
        .LP_SLEEP_LP_REGULATOR_DBIAS = if (deep) bias.deep_lp else bias.lp,
    });
    plan.fields("LP_SLEEP_LP_REGULATOR1", .{ .LP_SLEEP_LP_REGULATOR_DRV_B = if (deep) @as(u4, 7) else 0 });

    // PMU_SLEEP_MC_DEFAULT and pmu_sleep_param_init use the calibrated clocks.
    plan.fields("SLP_WAKEUP_CNTL3", .{ .HP_MIN_SLP_VAL = waits.min, .LP_MIN_SLP_VAL = waits.min });
    plan.fields("SLP_WAKEUP_CNTL7", .{ .ANA_WAIT_TARGET = waits.hp_analog });
    plan.fields("SLP_WAKEUP_CNTL5", .{ .LP_ANA_WAIT_TARGET = waits.lp_analog });
    plan.fields("POWER_WAIT_TIMER0", .{ .DG_HP_POWERUP_TIMER = waits.power, .DG_HP_WAIT_TIMER = waits.power });
    plan.fields("POWER_WAIT_TIMER1", .{ .DG_LP_POWERUP_TIMER = waits.power, .DG_LP_WAIT_TIMER = waits.power });
    plan.fields("POWER_CK_WAIT_CNTL", .{ .WAIT_XTL_STABLE = waits.xtal, .WAIT_PLL_STABLE = waits.pll });
}
