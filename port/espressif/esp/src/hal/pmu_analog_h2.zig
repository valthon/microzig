//! ESP-IDF v6.1.1 esp_hal_regi2c/esp32h2/regi2c_impl.c and
//! soc/esp32h2/include/soc/regi2c_{pmu,bias,bbpll}.h.
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const rom = if (@hasDecl(microzig, "testing_rom")) microzig.testing_rom else @import("rom.zig").functions;
const mst = p.I2C_ANA_MST;
const modem = p.MODEM_LPCON;
const Error = error{ AnalogTimeout, PllTimeout };

const Slave = enum(u8) { pll = 0x66, bias = 0x6a, pmu = 0x6d };
const Control = @TypeOf(&mst.I2C0_CTRL);

const Bus = struct {
    gate: u1,
    force: u1,
    mask: u24,

    inline fn begin() Bus {
        const gate = modem.CLK_CONF.read().CLK_I2C_MST_EN;
        const force = modem.CLK_CONF_FORCE_ON.read().CLK_I2C_MST_FO;
        modem.CLK_CONF.modify(.{ .CLK_I2C_MST_EN = 1 });
        modem.CLK_CONF_FORCE_ON.modify(.{ .CLK_I2C_MST_FO = 1 });
        return .{ .gate = gate, .force = force, .mask = mst.ANA_CONF1.read().READ_MASK };
    }

    inline fn end(self: Bus) void {
        mst.ANA_CONF1.modify(.{ .READ_MASK = self.mask });
        modem.CLK_CONF_FORCE_ON.modify(.{ .CLK_I2C_MST_FO = self.force });
        modem.CLK_CONF.modify(.{ .CLK_I2C_MST_EN = self.gate });
    }
};

inline fn select(comptime slave: Slave) Control {
    const cfg = mst.ANA_CONF2.read();
    const route = switch (slave) {
        .pll => cfg.BBPLL_MST_SEL,
        .bias => cfg.BIAS_MST_SEL,
        .pmu => cfg.PMU_MST_SEL,
    };
    mst.ANA_CONF1.write(.{ .READ_MASK = ~(@as(u24, 1) << switch (slave) {
        .pll => 7,
        .bias => 6,
        .pmu => 10,
    }) });
    return if (route != 0) &mst.I2C0_CTRL else @ptrCast(&mst.I2C1_CTRL);
}

inline fn wait(ctrl: Control) error{AnalogTimeout}!void {
    for (0..4096) |_| {
        if (ctrl.read().BUSY == 0) return;
    }
    return error.AnalogTimeout;
}

inline fn read(ctrl: Control, comptime slave: Slave, reg: u8) error{AnalogTimeout}!u8 {
    try wait(ctrl);
    ctrl.write(.{ .SLAVE_ID = @backingInt(slave), .REGISTER = reg, .DATA = 0, .WRITE = 0, .BUSY = 0 });
    try wait(ctrl);
    return ctrl.read().DATA;
}

inline fn update(comptime slave: Slave, reg: u8, mask: u8, value: u8) error{AnalogTimeout}!void {
    const ctrl = select(slave);
    const data = (try read(ctrl, slave, reg) & ~mask) | value;
    ctrl.write(.{ .SLAVE_ID = @backingInt(slave), .REGISTER = reg, .DATA = data, .WRITE = 1, .BUSY = 0 });
    try wait(ctrl);
}

/// Caller holds the interrupt mask. The modem's register clock is on.
/// soc/esp32h2/include/soc/regi2c_brownout.h: a low and a high reference.
pub fn write_brownout_threshold(code: u3) error{AnalogTimeout}!void {
    const bus = Bus.begin();
    defer bus.end();
    try update(.pmu, 19, 0xfc, @as(u8, code) << 5 | @as(u8, code) << 2);
}

pub fn read_brownout_threshold() error{AnalogTimeout}!u3 {
    const bus = Bus.begin();
    defer bus.end();
    return @truncate(try read(select(.pmu), .pmu, 19) >> 2);
}

pub fn handoff_regulators() error{AnalogTimeout}!void {
    const bus = Bus.begin();
    defer bus.end();
    // PMU handles both active and sleep dreg, and controls the regulator
    // and transceiver power (pmu_init.c:pmu_init).
    try update(.pmu, 8, 0x0f, 0);
    try update(.pmu, 9, 0x30, 0);
    try update(.pmu, 15, 0x04, 0);
    try update(.bias, 0, 0xf0, 0x80);
}

/// CPU and MSPI are already on XTAL. Do not carry a partly calibrated
/// analog PLL into a digital-system reset. Match IDF v6.1.1 H2
/// clk_tree_ll.h:clk_ll_bbpll_disable (gate first, then remove power).
pub inline fn power_down_failed_pll() void {
    p.PMU.IMM_HP_CK_POWER.write(.{ .TIE_LOW_GLOBAL_BBPLL_ICG = 1 });
    p.PMU.IMM_HP_CK_POWER.write(.{ .TIE_LOW_XPD_BBPLL = 1, .TIE_LOW_XPD_BBPLL_I2C = 1 });
    if (!@hasDecl(microzig, "usb_sleep_trace")) asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

/// Cache off, CPU already on 32 MHz XTAL with ROM frequency updated.
pub noinline fn restore_pll(force_timeout: bool) linksection(".ram_text") Error!void {
    const bus = Bus.begin();
    defer bus.end();

    // H2 pmu_sleep.c:pmu_sleep_finish; low-temperature bias configuration.
    try update(.bias, 0, 0xf0, 0x80);
    p.PMU.IMM_HP_CK_POWER.write(.{
        .TIE_HIGH_XPD_BB_I2C = 1,
        .TIE_HIGH_XPD_BBPLL_I2C = 1,
        .TIE_HIGH_XPD_BBPLL = 1,
    });
    p.PMU.IMM_HP_CK_POWER.write(.{ .TIE_HIGH_GLOBAL_BBPLL_ICG = 1 });

    // H2 clk_tree_ll.h and rtc_clk.c. 96 MHz BBPLL also feeds PLL_F64M.
    mst.ANA_CONF0.modify(.{ .BBPLL_STOP_FORCE_HIGH = 0 });
    mst.ANA_CONF0.modify(.{ .BBPLL_STOP_FORCE_LOW = 1 });
    defer {
        mst.ANA_CONF0.modify(.{ .BBPLL_STOP_FORCE_LOW = 0 });
        mst.ANA_CONF0.modify(.{ .BBPLL_STOP_FORCE_HIGH = 1 });
    }
    try update(.pll, 2, 0x0f, 0);
    try update(.pll, 3, 0x3f, 1);
    try update(.pll, 5, 0xf0, 0x70);

    for (0..1024) |_| {
        if (!force_timeout and mst.ANA_CONF0.read().BBPLL_CAL_DONE != 0) {
            rom.ets_delay_us(10);
            return;
        }
        rom.ets_delay_us(1);
    }
    return error.PllTimeout;
}
