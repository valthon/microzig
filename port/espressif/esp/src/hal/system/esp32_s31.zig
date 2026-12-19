const microzig = @import("microzig");
const shared = @import("shared-registers");
const clocks = @import("../clocks/esp32_s31.zig");
const peripherals = microzig.chip.peripherals;
const startup = @import("hp_startup.zig");
/// Pure configuration type: default images do not instantiate the launch module.
pub const MulticoreOptions = struct {
    enable: bool = false,
    reason_mask: u32 = 0xffff_ffff,
    on_doorbell: ?*const fn (u32) void = null,
};
pub const multicore = @import("multicore_s31.zig");
pub const psram = @import("../psram_s31.zig");

/// Identity of the calling HP core (ESP-IDF v6.1.1 rv_utils.h:91-99).
pub inline fn core_id() u1 {
    return @truncate(microzig.cpu.csr.mhartid.read());
}

/// Global startup is owned by core 0, including explicit calls after launch.
pub inline fn require_primary_init() void {
    if (@inComptime()) return;
    if (comptime microzig.options.hal.multicore.enable) {
        if (core_id() != 0) multicore.secondary_fault(.primary_handler_wrong_core);
        asm volatile ("" ::: .{ .memory = true });
    }
}

/// Runs with MIE clear before the CPU installs its CLIC vectors.
pub fn early_init() void {
    require_primary_init();
    @import("../wdt.zig").disable_at_boot();
    // ESP-IDF v6.1.1 esp_system/port/cpu_start.c, S31 single-core mode.
    shared.modify(&peripherals.HP_SYS_CLKRST.HPCORE1_CTRL0, .{
        .REG_CORE1_CPU_CLK_EN = 0,
        .REG_CORE1_CLIC_CLK_EN = 0,
        .REG_CORE1_GLOBAL_RST_EN = 1,
    });
    startup.enable_branch_predictor();
    startup.disable_wfe();
}

pub fn init(config: clocks.Config) void {
    require_primary_init();
    clocks.configure_regulator() catch @panic("S31 HP regulator configuration failed to latch");
    clocks.ensure_systimer_unit0() catch |err| @panic(@errorName(err));
    _ = config.apply() catch @panic("S31 CPU clock switch failed");
    @import("../rng.zig").enable_s31();
}

pub const CPU_Interrupt = enum(u2) {
    cpu_interrupt_0,
    cpu_interrupt_1,
    cpu_interrupt_2,
    cpu_interrupt_3,

    pub fn source(self: CPU_Interrupt) microzig.cpu.interrupt.Source {
        return @fromBackingInt(@as(u8, @backingInt(microzig.cpu.interrupt.Source.cpu_interrupt_0)) + @backingInt(self));
    }

    /// Caller owns this FROM_CPU line and serializes its producers.
    /// Multicore reserves lines 0/1 for doorbells; CLIC probes borrow 2/3
    /// before RTOS startup. Routing and CLIC configuration are CPU-local.
    /// ESP-IDF v6.1.1 soc/esp32s31/register/soc/hp_sys_reg.h.
    pub fn set_pending(self: CPU_Interrupt, pending: bool) void {
        const hp = peripherals.HP_SYS;
        switch (self) {
            .cpu_interrupt_0 => hp.HP_CPU_INT_FROM_CPU_0.write(.{ .HP_CPU_INT_FROM_CPU_0 = @intFromBool(pending) }),
            .cpu_interrupt_1 => hp.HP_CPU_INT_FROM_CPU_1.write(.{ .HP_CPU_INT_FROM_CPU_1 = @intFromBool(pending) }),
            .cpu_interrupt_2 => hp.HP_CPU_INT_FROM_CPU_2.write(.{ .HP_CPU_INT_FROM_CPU_2 = @intFromBool(pending) }),
            .cpu_interrupt_3 => hp.HP_CPU_INT_FROM_CPU_3.write(.{ .HP_CPU_INT_FROM_CPU_3 = @intFromBool(pending) }),
        }
    }
};

extern var microzig_reclaimed_ram_start: u8;
extern var microzig_reclaimed_ram_end: u8;

/// Bootloader workspace available after application handoff.
pub fn reclaimed_ram() []align(16) u8 {
    const start = @intFromPtr(&microzig_reclaimed_ram_start);
    const end = @intFromPtr(&microzig_reclaimed_ram_end);
    return @as([*]align(16) u8, @ptrFromInt(start))[0 .. end - start];
}
