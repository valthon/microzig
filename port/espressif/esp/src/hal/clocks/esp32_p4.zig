//! ESP-IDF v6.1.1 esp_hal_clock/esp32p4/include/hal/clk_tree_ll.h and
//! esp_hw_support/port/esp32p4/rtc_clk.c define this clock tree and switch order.
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const hp = @import("hp_sys_clkrst.zig");
const efuse = @import("../efuse_p4.zig");
const analog = @import("../pmu_analog_p4.zig");
const p = microzig.chip.peripherals;
const regs = p.HP_SYS_CLKRST;
const aon = p.LP_AON_CLKRST;
const source = &aon.LP_AONCLKRST_HP_CLK_CTRL;

pub const xtal_hz = 40_000_000;
pub const cpll_hz: u32 = if (efuse.family == .v3) 400_000_000 else 360_000_000;
pub const cpll_configs = [_]hp.Config{
    .{ .source = .cpll, .dividers = .{ .mem = 2, .apb = 2 } },
    .{ .source = .cpll, .dividers = .{ .cpu = 2, .apb = 2 } },
    .{ .source = .cpll, .dividers = .{ .cpu = 4 } },
};
pub const Frequencies = hp.Frequencies;

// Owned by the clock controller and accessed with local interrupts masked.
var cpll_qualified = false;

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
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        _ = try wait_update();
        // The source mux is live. Switch to XTAL before reprogramming
        // dividers or CPLL, and latch all dividers before selecting CPLL.
        source.modify(.{ .LP_AONCLKRST_HP_ROOT_CLK_SRC_SEL = 0 });
        const fields = cfg.encode();
        regs.ROOT_CLK_CTRL0.modify(.{
            .REG_CPU_CLK_DIV_NUM = fields.cpu_minus_one,
            .REG_CPU_CLK_DIV_NUMERATOR = 0,
            .REG_CPU_CLK_DIV_DENOMINATOR = 0,
        });
        regs.ROOT_CLK_CTRL1.modify(.{
            .REG_MEM_CLK_DIV_NUM = fields.mem_minus_one,
            .REG_MEM_CLK_DIV_NUMERATOR = 0,
            .REG_MEM_CLK_DIV_DENOMINATOR = 0,
            .REG_SYS_CLK_DIV_NUM = fields.sys_minus_one,
        });
        regs.ROOT_CLK_CTRL2.modify(.{
            .REG_SYS_CLK_DIV_NUMERATOR = 0,
            .REG_SYS_CLK_DIV_DENOMINATOR = 0,
            .REG_APB_CLK_DIV_NUM = fields.apb_minus_one,
            .REG_APB_CLK_DIV_NUMERATOR = 0,
        });
        regs.ROOT_CLK_CTRL3.modify(.{ .REG_APB_CLK_DIV_DENOMINATOR = 0 });
        regs.ROOT_CLK_CTRL0.modify(.{ .REG_SOC_CLK_DIV_UPDATE = 1 });
        const polls = try wait_update();
        if (self.source == .cpll) {
            if (!cpll_qualified or source.read().LP_AONCLKRST_HP_CPLL_400M_CLK_EN == 0 or try read_cpll_hz() != cpll_hz)
                try program_cpll();
            source.modify(.{ .LP_AONCLKRST_HP_ROOT_CLK_SRC_SEL = 1 });
        }
        const actual = try read_frequencies();
        const expected = fields.decode(if (self.source == .cpll) cpll_hz else xtal_hz, .mem);
        if (!std.meta.eql(actual, expected)) return error.ClockReadback;
        return polls;
    }
};

fn wait_update() error{ClockUpdateTimeout}!u32 {
    return hp.wait_for_update(&regs.ROOT_CLK_CTRL0, "REG_SOC_CLK_DIV_UPDATE", 4096);
}

pub fn read_frequencies() !Frequencies {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    _ = try wait_update();
    const source_hz = switch (source.read().LP_AONCLKRST_HP_ROOT_CLK_SRC_SEL) {
        0 => @as(u32, xtal_hz),
        1 => try read_cpll_hz(),
        else => return error.UnsupportedRate,
    };
    const r0 = regs.ROOT_CLK_CTRL0.read();
    const r1 = regs.ROOT_CLK_CTRL1.read();
    const r2 = regs.ROOT_CLK_CTRL2.read();
    if (r1.REG_MEM_CLK_DIV_NUM > 1 or r0.REG_CPU_CLK_DIV_NUMERATOR != 0 or r1.REG_MEM_CLK_DIV_NUMERATOR != 0 or
        r2.REG_SYS_CLK_DIV_NUMERATOR != 0 or r2.REG_APB_CLK_DIV_NUMERATOR != 0)
        return error.UnsupportedRate;
    return (hp.Readback{
        .cpu_minus_one = r0.REG_CPU_CLK_DIV_NUM,
        .mem_minus_one = @intCast(r1.REG_MEM_CLK_DIV_NUM),
        .sys_minus_one = r1.REG_SYS_CLK_DIV_NUM,
        .apb_minus_one = r2.REG_APB_CLK_DIV_NUM,
    }).decode(source_hz, .mem);
}

fn early_cpll() bool {
    const rev = efuse.revision();
    return rev.major == 0 and rev.minor < 1;
}

fn read_cpll_hz() !u32 {
    const bus = analog.Bus.begin();
    defer bus.end();
    const div: u32 = try analog.read(.cpll, 3);
    const ref_div: u32 = (try analog.read(.cpll, 2)) & 15;
    return @intCast(@as(u64, xtal_hz) * (div + if (early_cpll()) @as(u32, 4) else 0) / (ref_div + 1));
}

fn program_cpll() !void {
    cpll_qualified = false;
    const bus = analog.Bus.begin();
    defer bus.end();
    // clk_ll_cpll_enable and hw_ver3/hw_ver1 soc/pmu_reg.h: these are
    // PMU strobes for CPLL power, its analog I2C power, and its root gate.
    p.PMU.IMM_HP_CK_POWER.write_raw((1 << 27) | (1 << 23));
    p.PMU.IMM_HP_CK_POWER.write_raw(1 << 17);
    source.modify(.{ .LP_AONCLKRST_HP_CPLL_400M_CLK_EN = 1 });
    errdefer {
        source.modify(.{ .LP_AONCLKRST_HP_CPLL_400M_CLK_EN = 0 });
        // clk_ll_cpll_disable: gate CPLL before releasing its power.
        p.PMU.IMM_HP_CK_POWER.write_raw(1 << 1);
        p.PMU.IMM_HP_CK_POWER.write_raw((1 << 11) | (1 << 7));
    }
    const cal = &regs.ANA_PLL_CTRL0;
    cal.modify(.{ .REG_CPU_PLL_CAL_STOP = 0 });
    defer cal.modify(.{ .REG_CPU_PLL_CAL_STOP = 1 });
    // clk_ll_cpll_set_config and soc/regi2c_cpll.h.
    try analog.write(.cpll, 2, 0x50);
    try analog.write(.cpll, 3, @intCast(cpll_hz / xtal_hz - if (early_cpll()) @as(u32, 4) else 0));
    try analog.write(.cpll, 6, 0x73);
    for (0..100_000) |_| {
        if (cal.read().REG_CPU_PLL_CAL_END != 0) {
            try settle_us(10); // IDF waits 10 µs for true stop.
            cpll_qualified = true;
            return;
        }
    }
    return error.CpllCalibrationTimeout;
}

pub const Module = enum { systimer, uart0, uart1, usj, sdmmc, emac };

// IDF v6.1.1 P4 systimer_ll, uart_ll, usb_serial_jtag_ll, sdmmc_ll, emac_ll.
// Each gate or reset is a per-module bit in a word shared with other modules.
pub fn enable(comptime module: Module) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    switch (module) {
        .systimer => {
            regs.SOC_CLK_CTRL2.modify(.{ .REG_SYSTIMER_APB_CLK_EN = 1 });
            regs.PERI_CLK_CTRL21.modify(.{ .REG_SYSTIMER_CLK_SRC_SEL = 0, .REG_SYSTIMER_CLK_EN = 1 });
        },
        .uart0 => {
            regs.SOC_CLK_CTRL1.modify(.{ .REG_UART0_SYS_CLK_EN = 1 });
            regs.SOC_CLK_CTRL2.modify(.{ .REG_UART0_APB_CLK_EN = 1 });
            regs.PERI_CLK_CTRL110.modify(.{ .REG_UART0_CLK_SRC_SEL = @import("../uart/timing.zig").p4_source.selector, .REG_UART0_CLK_EN = 1 });
        },
        .uart1 => {
            regs.SOC_CLK_CTRL1.modify(.{ .REG_UART1_SYS_CLK_EN = 1 });
            regs.SOC_CLK_CTRL2.modify(.{ .REG_UART1_APB_CLK_EN = 1 });
            regs.PERI_CLK_CTRL111.modify(.{ .REG_UART1_CLK_SRC_SEL = @import("../uart/timing.zig").p4_source.selector, .REG_UART1_CLK_EN = 1 });
        },
        .usj => {
            regs.SOC_CLK_CTRL2.modify(.{ .REG_USB_DEVICE_APB_CLK_EN = 1 });
            aon.LP_AONCLKRST_HP_USB_CLKRST_CTRL0.modify(.{ .LP_AONCLKRST_USB_DEVICE_48M_CLK_EN = 1 });
        },
        .sdmmc => regs.SOC_CLK_CTRL1.modify(.{ .REG_SDMMC_SYS_CLK_EN = 1 }),
        .emac => regs.SOC_CLK_CTRL1.modify(.{ .REG_EMAC_SYS_CLK_EN = 1 }),
    }
}

pub fn reset(comptime module: Module) void {
    const reg, const mask = switch (module) {
        .systimer => gate(&regs.HP_RST_EN1, .{"REG_RST_EN_STIMER"}),
        .uart0 => gate(&regs.HP_RST_EN1, .{ "REG_RST_EN_UART0_APB", "REG_RST_EN_UART0_CORE" }),
        .uart1 => gate(&regs.HP_RST_EN1, .{ "REG_RST_EN_UART1_APB", "REG_RST_EN_UART1_CORE" }),
        .usj => gate(&aon.LP_AONCLKRST_HP_USB_CLKRST_CTRL1, .{"LP_AONCLKRST_RST_EN_USB_DEVICE"}),
        .sdmmc => gate(&aon.LP_AONCLKRST_HP_SDMMC_EMAC_RST_CTRL, .{"LP_AONCLKRST_RST_EN_SDMMC"}),
        .emac => gate(&aon.LP_AONCLKRST_HP_SDMMC_EMAC_RST_CTRL, .{"LP_AONCLKRST_RST_EN_EMAC"}),
    };
    const module_gate: hp.ModuleGate = .{ .register = reg, .enable_bits = 0, .reset_bits = mask };
    module_gate.reset(shared, microzig.interrupt);
}

fn gate(reg: anytype, comptime bits: anytype) struct { *volatile u32, u32 } {
    var mask: u32 = 0;
    inline for (bits) |bit| mask |= @as(u32, 1) << @bitOffsetOf(@TypeOf(reg.read()), bit);
    return .{ &reg.raw, mask };
}

pub fn init_systimer() void {
    enable(.systimer);
    shared.guarded_modify(microzig.interrupt, &p.SYSTIMER.CONF, .{ .CLK_EN = 1 });
}

pub fn init_usb() error{ UsjPhyRemapped, UsjClockUnavailable }!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const phy = p.LP_SYS.USB_CTRL.read();
    if (phy.SW_HW_USB_PHY_SEL != 0 and phy.SW_USB_PHY_SEL != 0) return error.UsjPhyRemapped;
    // These gate/divider defaults are already present in IDF v5.5.1
    // soc/esp32p4/register/soc/lp_clkrst_reg.h:845,906 (1 and 9).
    // Its bootloader_hardware_init also corrects ECO0 SPLL to 480 MHz.
    // Preserve the running clock and controller to retain host attachment.
    const usb_clock = aon.LP_AONCLKRST_HP_USB_CLKRST_CTRL0.read();
    if (source.read().LP_AONCLKRST_HP_SPLL_480M_CLK_EN == 0 or usb_clock.LP_AONCLKRST_USB_48M_DIV_NUM != 9)
        return error.UsjClockUnavailable;
    enable(.usj);
    p.P4_USB_DEVICE.CONF0.modify(.{ .PHY_SEL = 0, .USB_PAD_ENABLE = 1 });
}

test "P4 CPLL configurations decode against MEM as SYS parent" {
    for ([_]u32{ 360_000_000, 400_000_000 }) |hz| {
        const expected = [_]Frequencies{
            .{ .cpu = hz, .mem = hz / 2, .sys = hz / 2, .apb = hz / 4 },
            .{ .cpu = hz / 2, .mem = hz / 2, .sys = hz / 2, .apb = hz / 4 },
            .{ .cpu = hz / 4, .mem = hz / 4, .sys = hz / 4, .apb = hz / 4 },
        };
        for (cpll_configs, expected) |cfg, rates| {
            try cfg.validate(xtal_hz, &cpll_configs);
            try std.testing.expectEqual(rates, cfg.encode().decode(hz, .mem));
        }
    }
    try std.testing.expectError(error.UnsupportedRate, (hp.Config{ .source = .cpll }).validate(xtal_hz, &cpll_configs));
    try std.testing.expectError(error.InvalidDivider, (hp.Config{ .source = .cpll, .dividers = .{ .cpu = 0 } }).validate(xtal_hz, &cpll_configs));
}

pub fn settle_us(us: u16) !void {
    const systimer = @import("../systimer.zig");
    const unit = systimer.unit(0);
    try unit.delay_ticks(@as(u32, us) * @as(u32, @intCast(systimer.ticks_per_us())) + 1);
}
