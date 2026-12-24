const microzig = @import("microzig");
const abi = @import("lp_companion_abi.zig");
const config = @import("lp_companion_config.zig");

pub const memory: *volatile abi.Layout = if (@hasDecl(microzig, "test_companion_memory"))
    &microzig.test_companion_memory
else
    @ptrFromInt(abi.address);
pub const p = microzig.chip.peripherals;
pub const pmu = p.PMU;

// HP's cold launch debug policy, retained across HP resets.
pub const debug_resume: *volatile u8 = if (@hasDecl(microzig, "test_companion_debug_resume"))
    &microzig.test_companion_debug_resume
else
    @ptrFromInt(0x5000_3fdc);
// Cleared with LP RAM on cold launch. Only HP writes this during stop.
pub const stop_submitted: *volatile u8 = @ptrFromInt(0x5000_3fdd);

// Five instructions from the PWR1 load through its I/O fence. The companion
// timing budget allows sixteen LP clocks per instruction, pending bench validation.
pub const sleep_request_cycles = 5 * 16;

pub fn fence() void {
    if (@hasDecl(microzig, "test_companion_periods")) return;
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

pub fn hardware_wake_sources() u16 {
    // TRM Table 3.9-1: these are PMU selections. IRQ 30 has a different map.
    const descriptor = config.descriptor;
    return 1 |
        @as(u16, if (descriptor.uart != null and descriptor.uart.?.match != null) 2 else 0) |
        @as(u16, if (descriptor.rising | descriptor.falling != 0) 4 else 0) |
        @as(u16, if (descriptor.target1) 16 else 0);
}

pub fn ring_hp() void {
    fence();
    pmu.HP_LP_CPU_COMM.write(.{ .LP_TRIGGER_HP = 1 });
}

pub fn ring_lp() void {
    fence();
    pmu.HP_LP_CPU_COMM.write(.{ .HP_TRIGGER_LP = 1 });
}
