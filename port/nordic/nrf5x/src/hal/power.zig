//! Sleep and reset reason access.
const microzig = @import("microzig");
const compatibility = @import("compatibility.zig");
const power = microzig.chip.peripherals.POWER;

pub const ResetReason = @TypeOf(power.RESETREAS.read());

/// Sleep until an interrupt is pending. Use it instead of `cpu.wfi`: on an nRF52
/// the FPU's exception flags keep its interrupt pending, which can wake the chip
/// unexpectedly (anomaly 87), and this clears them first. It is `cpu.wfi` alone
/// when `microzig_options.cpu.enable_fpu` is false.
///
/// Returns after any wake, so call it in a loop. To sleep on a condition, check
/// the condition and call this in one critical section: a pending interrupt still
/// ends the sleep there, and runs when the section ends.
pub fn wait_for_interrupt() void {
    if (compatibility.chip == .nrf51 or !microzig.options.cpu.enable_fpu) return microzig.cpu.wfi();

    // No handler may set the flags again between the clear and the WFI.
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // FPSCR exception flags: IDC, IXC, UFC, OFC, DZC and IOC. The read back
    // completes the write before the pending bit is cleared. FPSCR is not a
    // clobber: LLVM reserves it, and the bits it does track do not change.
    asm volatile (
        \\vmrs r0, fpscr
        \\bic r0, r0, #0x9f
        \\vmsr fpscr, r0
        \\vmrs r0, fpscr
        ::: .{ .r0 = true });
    microzig.cpu.interrupt.clear_pending(.FPU);
    asm volatile (
        \\dsb
        \\wfi
        ::: .{ .memory = true });
}

/// Read the cumulative reset flags (nRF52840 PS v1.11 §§5.3.6–5.3.7).
pub fn reset_reason() ResetReason {
    return power.RESETREAS.read();
}

/// Clear the selected flags with a write-one-to-clear operation.
pub fn clear_reset_reason(reasons: ResetReason) void {
    power.RESETREAS.write(reasons);
}
