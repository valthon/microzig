//! ESP-IDF v6.1.1 esp_hw_support/port/esp32p4/{pmu_init,pmu_param,pmu_pvt}.c.
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const pmu = p.PMU;
const regs = p.HP_SYS_CLKRST;
const efuse = @import("efuse_p4.zig");
const clocks = @import("clocks/esp32_p4.zig");
const analog = @import("pmu_analog_p4.zig");

pub fn init() !void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    system_defaults();

    const block = efuse.block_version();
    if (block >= 2 and block != 100) try enable_pvt();
    try clocks.settle_us(1000);

    if (efuse.family == .v3) {
        pmu.RF_PWC.modify(.{ .MSPI_PHY_XPD = 1 });
        const bus = analog.Bus.begin();
        defer bus.end();
        // soc/esp32p4/include/soc/{regi2c_bias,regi2c_mpll}.h.
        try analog.write_mask(.bias, 0, 0xf0, 12 << 4);
        try analog.write_mask(.bias, 1, 0x0f, 12);
        try analog.write_mask(.mpll, 1, 0x03, 3);
    }
}

fn system_defaults() void {
    // Preserve the live regulator configuration left by the DCDC handoff,
    // and apply the active and sleep parameters used by pmu_init.
    pmu.HP_ACTIVE_DIG_POWER.write_raw(0);
    pmu.HP_ACTIVE_HP_CK_POWER.modify(.{
        .HP_ACTIVE_I2C_ISO_EN = 0,
        .HP_ACTIVE_I2C_RETENTION = 0,
        .HP_ACTIVE_XPD_PLL_I2C = 15,
        .HP_ACTIVE_XPD_PLL = 15,
    });
    pmu.HP_ACTIVE_XTAL.modify(.{ .HP_ACTIVE_XPD_XTAL = 1 });
    pmu.HP_ACTIVE_ICG_HP_FUNC.write_raw(0xffffffff);
    pmu.HP_ACTIVE_ICG_HP_APB.write_raw(0xffffffff);
    pmu.HP_ACTIVE_SYSCLK.modify(.{
        .HP_ACTIVE_DIG_SYS_CLK_NO_DIV = 0,
        .HP_ACTIVE_ICG_SYS_CLOCK_EN = 1,
        .HP_ACTIVE_SYS_CLK_SLP_SEL = 0,
        .HP_ACTIVE_ICG_SLP_SEL = 0,
        .HP_ACTIVE_DIG_SYS_CLK_SEL = 0,
    });
    pmu.HP_ACTIVE_HP_SYS_CNTL.modify(.{
        .HP_ACTIVE_UART_WAKEUP_EN = 0,
        .HP_ACTIVE_LP_PAD_HOLD_ALL = 0,
        .HP_ACTIVE_HP_PAD_HOLD_ALL = 0,
        .HP_ACTIVE_DIG_PAD_SLP_SEL = 0,
        .HP_ACTIVE_DIG_PAUSE_WDT = 0,
        .HP_ACTIVE_DIG_CPU_STALL = 0,
    });
    pmu.HP_ACTIVE_BIAS.modify(.{
        .HP_ACTIVE_DCM_VSET = 27,
        .HP_ACTIVE_DCM_MODE = 1,
        .HP_ACTIVE_XPD_BIAS = 1,
        .HP_ACTIVE_DBG_ATTEN = 0,
        .HP_ACTIVE_PD_CUR = 0,
        .SLEEP = 0,
    });
    pmu.HP_ACTIVE_HP_REGULATOR0.modify(.{
        .HP_ACTIVE_HP_REGULATOR_SLP_MEM_XPD = 0,
        .HP_ACTIVE_HP_REGULATOR_SLP_LOGIC_XPD = 0,
        .HP_ACTIVE_HP_REGULATOR_SLP_LOGIC_DBIAS = 0,
    });
    pmu.HP_ACTIVE_HP_REGULATOR1.modify(.{ .HP_ACTIVE_HP_REGULATOR_DRV_B = 0 });
    pmu.HP_ACTIVE_BACKUP.write(.{
        .HP_SLEEP2ACTIVE_BACKUP_MODEM_CLK_CODE = 2,
        .HP_MODEM2ACTIVE_BACKUP_MODEM_CLK_CODE = 2,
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
    pmu.HP_ACTIVE_BACKUP_CLK.write_raw(0xffffffff);

    pmu.HP_SLEEP_DIG_POWER.modify(.{ .HP_SLEEP_DCDC_SWITCH_PD_EN = 1 });
    pmu.HP_SLEEP_HP_CK_POWER.modify(.{
        .HP_SLEEP_I2C_ISO_EN = 1,
        .HP_SLEEP_I2C_RETENTION = 1,
        .HP_SLEEP_XPD_PLL_I2C = 15,
        .HP_SLEEP_XPD_PLL = 0,
    });
    pmu.HP_SLEEP_XTAL.modify(.{ .HP_SLEEP_XPD_XTAL = 0 });
    pmu.HP_SLEEP_ICG_HP_FUNC.write_raw(0);
    pmu.HP_SLEEP_ICG_HP_APB.write_raw(0);
    pmu.HP_SLEEP_SYSCLK.modify(.{
        .HP_SLEEP_DIG_SYS_CLK_NO_DIV = 0,
        .HP_SLEEP_ICG_SYS_CLOCK_EN = 0,
        .HP_SLEEP_SYS_CLK_SLP_SEL = 1,
        .HP_SLEEP_ICG_SLP_SEL = 1,
        .HP_SLEEP_DIG_SYS_CLK_SEL = 0,
    });
    pmu.HP_SLEEP_HP_SYS_CNTL.modify(.{
        .HP_SLEEP_UART_WAKEUP_EN = 1,
        .HP_SLEEP_LP_PAD_HOLD_ALL = 0,
        .HP_SLEEP_HP_PAD_HOLD_ALL = 0,
        .HP_SLEEP_DIG_PAD_SLP_SEL = 0,
        .HP_SLEEP_DIG_PAUSE_WDT = 1,
        .HP_SLEEP_DIG_CPU_STALL = 1,
    });
    pmu.HP_SLEEP_BIAS.modify(.{
        .HP_SLEEP_DCM_VSET = 0,
        .HP_SLEEP_DCM_MODE = 1,
        .HP_SLEEP_XPD_BIAS = 0,
        .HP_SLEEP_DBG_ATTEN = 0,
        .HP_SLEEP_PD_CUR = 1,
        .SLEEP = 1,
    });
    pmu.HP_SLEEP_HP_REGULATOR0.modify(.{
        .HP_SLEEP_HP_REGULATOR_SLP_MEM_XPD = 0,
        .HP_SLEEP_HP_REGULATOR_SLP_LOGIC_XPD = 0,
        .HP_SLEEP_HP_REGULATOR_SLP_LOGIC_DBIAS = 0,
    });
    pmu.HP_SLEEP_HP_REGULATOR1.modify(.{ .HP_SLEEP_HP_REGULATOR_DRV_B = 0 });
    pmu.HP_SLEEP_BACKUP.write(.{
        .HP_MODEM2SLEEP_BACKUP_MODEM_CLK_CODE = 0,
        .HP_ACTIVE2SLEEP_BACKUP_MODEM_CLK_CODE = 2,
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
    pmu.HP_SLEEP_BACKUP_CLK.write_raw(0xffffffff);

    pmu.HP_SLEEP_LP_DIG_POWER.write_raw(0);
    pmu.HP_SLEEP_LP_CK_POWER.modify(.{
        .HP_SLEEP_XPD_LPPLL = 0,
        .HP_SLEEP_XPD_XTAL32K = 1,
        .HP_SLEEP_XPD_RC32K = 1,
        .HP_SLEEP_XPD_FOSC_CLK = 1,
        .HP_SLEEP_PD_OSC_CLK = 0,
    });
    pmu.HP_SLEEP_LP_REGULATOR0.modify(.{ .HP_SLEEP_LP_REGULATOR_SLP_XPD = 0, .HP_SLEEP_LP_REGULATOR_SLP_DBIAS = 0 });
    pmu.HP_SLEEP_LP_REGULATOR1.modify(.{ .HP_SLEEP_LP_REGULATOR_DRV_B = 0 });
    pmu.LP_SLEEP_LP_DIG_POWER.write_raw(0);
    pmu.LP_SLEEP_LP_CK_POWER.write_raw(0);
    pmu.LP_SLEEP_XTAL.modify(.{ .LP_SLEEP_XPD_XTAL = 0 });
    pmu.LP_SLEEP_BIAS.modify(.{ .LP_SLEEP_XPD_BIAS = 0, .LP_SLEEP_DBG_ATTEN = 0, .LP_SLEEP_PD_CUR = 1, .SLEEP = 1 });
    pmu.LP_SLEEP_LP_REGULATOR0.modify(.{ .LP_SLEEP_LP_REGULATOR_SLP_XPD = 0, .LP_SLEEP_LP_REGULATOR_SLP_DBIAS = 0 });
    pmu.LP_SLEEP_LP_REGULATOR1.modify(.{ .LP_SLEEP_LP_REGULATOR_DRV_B = 0 });

    // Force defaults. Each word holds only the listed domain's force bits.
    pmu.POWER_PD_TOP_CNTL.write_raw(0);
    pmu.POWER_PD_CNNT_CNTL.write_raw(0);
    pmu.POWER_PD_HPMEM_CNTL.write_raw(0);
    pmu.POWER_PD_HP_CPU_CNTL.write_raw(0);
    pmu.POWER_PD_LPPERI_CNTL.write_raw(0);
    pmu.POWER_DCDC_SWITCH.write_raw(0);
}

fn enable_pvt() !void {
    const pvt = p.PVT;
    regs.HP_RST_EN0.modify(.{ .REG_RST_EN_PVT_PERI_GROUP4 = 1 });
    regs.HP_RST_EN0.modify(.{ .REG_RST_EN_PVT_PERI_GROUP4 = 0 });
    regs.REF_CLK_CTRL2.modify(.{ .REG_REF_160M_CLK_EN = 1 });
    regs.SOC_CLK_CTRL1.modify(.{ .REG_PVT_SYS_CLK_EN = 1 });
    pvt.DBIAS_TIMER.modify(.{ .TIMER_EN = 0 });
    try clocks.settle_us(1);

    // Monitor sites, filters and command values from P4 soc/rtc.h.
    pvt.DBIAS_CHANNEL_SEL0.modify(.{ .DBIAS_CHANNEL0_SEL = 49, .DBIAS_CHANNEL1_SEL = 53 });
    pvt.DBIAS_CHANNEL0_SEL.modify(.{ .DBIAS_CHANNEL0_CFG = 0x11fff });
    pvt.DBIAS_CHANNEL1_SEL.modify(.{ .DBIAS_CHANNEL1_CFG = 0x17fff });
    pvt.DBIAS_CHANNEL2_SEL.modify(.{ .DBIAS_CHANNEL2_CFG = 0x10000 });
    const gap = efuse.dbias_gap();
    const magnitude: i8 = @intCast(gap & 15);
    const offset = (if (gap & 16 != 0) -magnitude else magnitude) - 8;
    if (offset < -15 or offset > 7) return error.InvalidPvtBiasGap;
    const offset_bits = (@as(u17, @abs(offset)) << 11) | (@as(u17, @intFromBool(offset < 0)) << 16);
    pvt.DBIAS_CMD0.modify(.{ .DBIAS_CMD0 = offset_bits | 0x24 });
    pvt.DBIAS_CMD1.modify(.{ .DBIAS_CMD1 = offset_bits | 0x5 });
    pvt.DBIAS_CMD2.modify(.{ .DBIAS_CMD2 = offset_bits | 0x427 });
    pvt.DBIAS_TIMER.modify(.{ .TIMER_TARGET = 0xffff });
    regs.PERI_CLK_CTRL24.modify(.{ .REG_PVT_CLK_DIV_NUM = 1, .REG_PVT_CLK_EN = 1 });
    regs.PERI_CLK_CTRL25.modify(.{
        .REG_PVT_PERI_GROUP_CLK_DIV_NUM = 1,
        .REG_PVT_PERI_GROUP1_CLK_EN = 1,
        .REG_PVT_PERI_GROUP2_CLK_EN = 1,
        .REG_PVT_PERI_GROUP3_CLK_EN = 1,
        .REG_PVT_PERI_GROUP4_CLK_EN = 1,
    });
    pvt.COMB_PD_SITE3_UNIT0_VT1_CONF2.modify(.{ .MONITOR_EDG_MOD_VT1_PD_SITE3_UNIT0 = 1 });
    const monitor = &pvt.COMB_PD_SITE3_UNIT0_VT1_CONF1;
    monitor.modify(.{ .DELAY_LIMIT_VT1_PD_SITE3_UNIT0 = if (efuse.family == .v1) 164 else 160 });
    pvt.COMB_PD_SITE3_UNIT1_VT1_CONF1.modify(.{ .DELAY_LIMIT_VT1_PD_SITE3_UNIT1 = if (efuse.family == .v1) 157 else 153 });

    const regulator = &pmu.HP_ACTIVE_HP_REGULATOR0;
    regulator.modify(.{ .DIG_DBIAS_INIT = 1 });
    pvt.CLK_CFG.modify(.{ .MONITOR_CLK_PVT_EN = 1 });
    monitor.modify(.{ .MONITOR_EN_VT1_PD_SITE3_UNIT0 = 1 });
    try clocks.settle_us(10);
    regulator.modify(.{ .DIG_REGULATOR0_DBIAS_SEL = 0, .DIG_DBIAS_INIT = 0 });
    pvt.DBIAS_TIMER.modify(.{ .TIMER_EN = 1 });
    try clocks.settle_us(50);
    if (pvt.DBIAS_TIMER.read().TIMER_EN != 1 or regulator.read().DIG_REGULATOR0_DBIAS_SEL != 0)
        return error.PvtReadback;
}
