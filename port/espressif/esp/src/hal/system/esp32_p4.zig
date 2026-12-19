const microzig = @import("microzig");
const shared = @import("shared-registers");
const p = microzig.chip.peripherals;
const clocks = @import("../clocks/esp32_p4.zig");
const efuse = @import("../efuse_p4.zig");

pub const CPU_Interrupt = @import("esp32_s31.zig").CPU_Interrupt;

/// Start behind IDF's second-stage loader with MIE clear.
pub fn early_init() void {
    @import("../wdt.zig").disable_at_boot();
    if (!efuse.family.supports(efuse.revision())) @panic("P4 image does not support this wafer revision");
    // ESP-IDF v6.1.1 esp_system/port/cpu_start.c, P4 single-core mode.
    const regs = p.HP_SYS_CLKRST;
    if (efuse.family == .v3) shared.modify(&regs.CPU_WAITI_CTRL0, .{ .REG_CORE1_WAITI_ICG_EN = 0 });
    shared.modify(&regs.SOC_CLK_CTRL0, .{ .REG_CORE1_CPU_CLK_EN = 0, .REG_CORE1_CLIC_CLK_EN = 0 });
    shared.modify(&regs.HP_RST_EN0, .{ .REG_RST_EN_CORE1_GLOBAL = 1 });
    @import("hp_startup.zig").enable_branch_predictor();
}

pub fn init(config: clocks.Config) void {
    @import("../time.zig").init();
    @import("../pmu_p4.zig").init() catch |err| @panic(@errorName(err));
    _ = config.apply() catch |err| @panic(@errorName(err));
    @import("../cache.zig").init();
}
