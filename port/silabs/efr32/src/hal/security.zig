const mz = @import("microzig");
const hal = @import("../hal.zig");
const p = mz.chip.peripherals;
const cpu = mz.cpu.interrupt;

const violation_flags = &.{ "PPUSEC", "BMPUSEC" };
pub const fault_mask = hal.field_mask(&p.SMU.IF, violation_flags);
// Cortex-M33 Technical Reference Manual, SAU_CTRL.ALLNS.
const sau_all_nonsecure = 1 << 1;
const sa = 0x1000_0000;

pub fn secure_alias(register: anytype) @TypeOf(register) {
    return @ptrFromInt(@intFromPtr(register) - sa);
}

pub fn init() void {
    hal.write_alias_bits(secure_alias(&p.CMU.CLKEN1), .set, &.{"SMU"});
    hal.write_alias_bits(&p.CMU.CLKEN1, .set, &.{"SMU"});
    // Clear the entire first bank, including its unnamed bit 0.
    hal.write_alias(&p.SMU.PPUSATD0, .clear, 0xffff_ffff);
    // Keep the SMU and Secure Engine mailbox Secure.
    hal.write_alias_bits(&p.SMU.PPUSATD1, .clear, &.{
        "KEYSCAN", "DMEM",     "RADIOAES", "SMUCFGNS", "LETIMER0", "IADC0",
        "ACMP0",   "ACMP1",    "AMUXCP0",  "VDAC0",    "VDAC1",    "PCNT",
        "HFRCO1",  "HFXO0",    "I2C0",     "WDOG0",    "WDOG1",    "EUSART0",
        "MVP",     "AHBRADIO",
    });
    // ARMv8-M SAU disabled with ALLNS set leaves attribution to the IDAU.
    const sau_ctrl: *volatile mz.mmio.Mmio(u32) = @ptrFromInt(0xe000_edd0);
    sau_ctrl.write_raw(sau_all_nonsecure);
    asm volatile ("dsb\nisb" ::: .{ .memory = true });
    clear_faults();
    p.SMU.IEN.write(hal.register_value(&p.SMU.IEN, .{ .PPUSEC = 1, .BMPUSEC = 1 }));
    cpu.enable(.SMU_SECURE);
}

pub fn clear_faults() void {
    hal.write_alias_bits(&p.SMU.IF, .clear, &.{ "PPUPRIV", "PPUINST", "PPUSEC", "BMPUSEC" });
    asm volatile ("dsb" ::: .{ .memory = true });
    cpu.clear_pending(.SMU_SECURE);
}

pub fn check() void {
    if (p.SMU.IF.raw & fault_mask != 0) fault();
}

pub fn fault() callconv(.c) void {
    const std = @import("std");
    const flags = p.SMU.IF.read();
    const id = if (@backingInt(flags.PPUSEC) != 0) p.SMU.PPUFS.raw else p.SMU.BMPUFS.raw;
    std.debug.panic("SMU flags 0x{x}, fault source 0x{x}", .{ @as(u32, @bitCast(flags)), id });
}
