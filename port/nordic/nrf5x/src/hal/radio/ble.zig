const microzig = @import("microzig");

pub fn reset() noreturn {
    microzig.cpu.interrupt.disable_interrupts();
    nvic_system_reset();
}

// CMSIS Core (core_cm4.h, NVIC_SystemReset). The translated header exposes
// an extern declaration for this inline routine, so issue the request via Mmio.
fn nvic_system_reset() noreturn {
    const scb = microzig.cpu.peripherals.scb;
    asm volatile ("dsb" ::: .{ .memory = true });
    scb.AIRCR.write(.{
        .VECTRESET = 0,
        .VECTCLRACTIVE = 0,
        .SYSRESETREQ = 1,
        .PRIGROUP = scb.AIRCR.read().PRIGROUP,
        .ENDIANNESS = 0,
        .VECTKEY = 0x05FA,
    });
    asm volatile ("dsb" ::: .{ .memory = true });
    while (true) microzig.cpu.nop();
}
