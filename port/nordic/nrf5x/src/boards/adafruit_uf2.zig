//! Adafruit nRF52 UF2 reset and recovery, and volatile QE for compatible SPI NOR.
const microzig = @import("microzig");
const nrf = microzig.hal;

/// Resets into the Adafruit bootloader's UF2 mode (USB drive and CDC), as a
/// double-tap on reset does. The bootloader reads POWER.GPREGRET at start and
/// takes 0x57, DFU_MAGIC_UF2_RESET, as this request
/// (Adafruit_nRF52_Bootloader src/main.c). The reset is AIRCR.SYSRESETREQ with
/// the 0x05FA key (ARMv7-M Architecture Reference Manual, B3.2.6), framed by
/// DSBs and keeping PRIGROUP, as CMSIS's NVIC_SystemReset does, so the
/// GPREGRET write completes before the reset. Should the reset still not
/// happen, the bootloader fallback's watchdog lands the board in UF2 mode.
pub fn reboot_to_bootloader() noreturn {
    microzig.chip.peripherals.POWER.GPREGRET.write(.{ .GPREGRET = 0x57 });
    reset();
}

/// Resets the chip. The bootloader starts the application again.
pub fn reset() noreturn {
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
    while (true) {}
}

/// Arm in the root init hook before starting the HAL. A watchdog reset clears
/// GPREGRET and GPREGRET2 and leaves RESETREAS.DOG set (measured on the XIAO nRF52840 Sense).
/// Adafruit_nRF52_Bootloader leaves RESETREAS for the application. DOG or LOCKUP
/// requests UF2 entry unless RESETPIN is set (nRF52840 anomaly 136).
///
/// Adafruit_nRF52_Bootloader 0.6.1 src/main.c gives software-requested UF2 mode
/// 3 s to enumerate. With no host, a hung image can cycle through UF2 and back.
///
/// Requests a nominal timeout of 1 through 131,072,000 ms for a fresh watchdog.
/// A watchdog already running keeps its configuration and last reload, including
/// across a soft reset (measured on the XIAO nRF52840 Sense). Service it with feed_bootloader_fallback.
///
/// The watchdog cannot be stopped (PS v1.11 §6.36). It keeps running through the soft reset into
/// the bootloader, which services it, so an application loaded afterwards inherits it running and
/// must service it with feed_bootloader_fallback too, even if it never arms one. Otherwise the
/// watchdog resets it, and leaves DOG set for the next image that calls this function.
///
/// Returns the boot reset flags observed before clearing them.
pub fn arm_bootloader_fallback(comptime timeout_ms: u32) nrf.power.ResetReason {
    const ticks = @as(u64, timeout_ms) * 32768 / 1000;
    if (ticks < 16 or ticks > 1 << 32)
        @compileError("bootloader fallback timeout must be between 1 and 131,072,000 ms");

    const reason = nrf.power.reset_reason();
    // RESETREAS accumulates across resets and is write-one-to-clear (PS v1.11,
    // POWER). Take ownership of the snapshot so the next boot sees fresh flags.
    nrf.power.clear_reset_reason(reason);
    if (reason.RESETPIN != .Detected and (reason.DOG == .Detected or reason.LOCKUP == .Detected))
        reboot_to_bootloader();

    nrf.wdt.configure(.{ .timeout_ticks = @intCast(ticks) }) catch |err| switch (err) {
        error.AlreadyRunning => return reason,
        error.InvalidTimeout, error.NoReloadRegisters => unreachable, // Checked above, with default RR0.
    };
    nrf.wdt.start();
    return reason;
}

/// Reload every enabled watchdog channel, including channels enabled by an
/// earlier image (nRF52840 PS v1.11 §6.36.1).
pub fn feed_bootloader_fallback() void {
    nrf.wdt.reload_enabled();
}

/// Retained progress word in the RAM excluded by the board target in build.zig.
/// It follows the MBR's first eight bytes and lies below the Adafruit bootloader's
/// RAM at 0x20008000 and its double-reset word at 0x20007F7C (linker/nrf52840.ld
/// and src/main.c).
pub const breadcrumb: *volatile u32 = @ptrFromInt(0x20000008);
pub const breadcrumb_magic: u32 = 0xB12D_0000;

/// Records `stage` (16 bits) in the breadcrumb word.
pub fn mark(stage: u16) void {
    breadcrumb.* = breadcrumb_magic | stage;
}

/// Enable quad I/O for this power cycle. Check the JEDEC ID before calling.
pub fn enable_flash_quad(flash: *nrf.qspi.QSPI) (nrf.qspi.Error || error{QuadEnableFailed})!void {
    // Preserve protection bits while setting QE (S9). The board must use
    // a part supporting 35h and the two-byte volatile 50h / 01h sequence.
    const qe = 1 << 1;
    try flash.wait_flash_ready();
    var high = [1]u8{0};
    try flash.custom_instruction(0x35, &high);
    if (high[0] & qe != 0) return;

    var low = [1]u8{0};
    try flash.custom_instruction(0x05, &low);
    var status = [2]u8{ low[0], high[0] | qe };
    try flash.custom_instruction(0x50, &.{});
    try flash.custom_instruction(0x01, &status);
    try flash.wait_flash_ready();
    high[0] = 0;
    try flash.custom_instruction(0x35, &high);
    if (high[0] & qe == 0) return error.QuadEnableFailed;
}
