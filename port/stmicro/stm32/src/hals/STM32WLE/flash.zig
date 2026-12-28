//! Page erase and double-word programming of the flash. The calls block, and are not for interrupts.
//! docs/design/stm32wle5-serial-loader.md has the sequence and its reasons.

const std = @import("std");
const microzig = @import("microzig");
const Registers = microzig.chip.types.peripherals.flash_wl.FLASH;

pub const base = 0x0800_0000;
pub const page_size = 2048;
/// Of the parts with 256 KB, the only ones this HAL supports.
pub const page_count = 128;

pub const Error = error{
    /// `FLASH_ACR.PES` holds back every operation. Nothing was changed.
    Suspended,
    /// The controller refused, or the flash does not hold what it should: write protection, or a
    /// write to a double word that is not erased.
    Failed,
};

const flash: *volatile Registers = microzig.chip.peripherals.FLASH;

/// Every error flag of FLASH_SR. Writing ones clears them (RM 3.8.4).
const all_errors = 0xC3FA;
/// FASTERR, MISSERR, PGSERR, SIZERR, PGAERR, WRPERR and PROGERR.
const operation_errors = 0x3F8;

pub fn erase_page(page: u7) Error!void {
    try prepare(flash);
    unlock();
    defer lock();
    flash.CR.modify(.{ .PER = 1, .PNB = page });
    flash.CR.modify(.{ .STRT = 1 });
    wait_until_idle();
    flash.CR.modify(.{ .PER = 0 });
    try finish();

    const words: *const volatile [page_size / 4]u32 = @ptrFromInt(base + @as(u32, page) * page_size);
    for (words) |*word| if (word.* != 0xFFFF_FFFF) return error.Failed;
}

/// Programs one erased double word. `address` is a multiple of 8.
pub fn write(address: u32, value: [2]u32) Error!void {
    std.debug.assert(address % 8 == 0 and address >= base and address < base + page_count * page_size);
    try prepare(flash);
    unlock();
    defer lock();
    flash.CR.modify(.{ .PG = 1 });
    const words: *volatile [2]u32 = @ptrFromInt(address);
    words[0] = value[0];
    // RM 3.3.8: the two words in this order.
    microzig.cpu.isb();
    words[1] = value[1];
    wait_until_idle();
    flash.CR.modify(.{ .PG = 0 });
    try finish();
    if (words[0] != value[0] or words[1] != value[1]) return error.Failed;
}

/// A suspended erase keeps BSY set for as long as PES is (RM 3.6), so PESD comes first in every turn.
fn prepare(regs: *volatile Registers) error{Suspended}!void {
    while (true) {
        const status = regs.SR.read();
        if (status.PESD == 1) return error.Suspended;
        if (status.BSY == 0) break;
    }
    regs.SR.raw = all_errors;
}

fn wait_until_idle() void {
    while (flash.SR.read().BSY == 1) {}
}

/// The caches still hold what the flash held before (RM 3.8.1).
fn finish() error{Failed}!void {
    const failed = flash.SR.raw & operation_errors != 0;
    const before = flash.ACR.read();
    flash.ACR.modify(.{ .ICEN = 0, .DCEN = 0 });
    flash.ACR.modify(.{ .ICRST = 1, .DCRST = 1 });
    flash.ACR.modify(.{ .ICRST = 0, .DCRST = 0 });
    flash.ACR.modify(.{ .ICEN = before.ICEN, .DCEN = before.DCEN });
    if (failed) return error.Failed;
}

fn unlock() void {
    // A key while the register is unlocked would lock it until the next reset (RM 3.3.6).
    if (flash.CR.read().LOCK == 0) return;
    flash.KEYR = 0x4567_0123;
    flash.KEYR = 0xCDEF_89AB;
}

fn lock() void {
    flash.CR.modify(.{ .LOCK = 1 });
}

test "a suspended flash is reported, also while it stays busy" {
    var regs = std.mem.zeroes(Registers);
    regs.SR.modify(.{ .PESD = 1, .BSY = 1 });
    const before = regs.SR.raw;
    try std.testing.expectError(error.Suspended, prepare(&regs));
    try std.testing.expectEqual(before, regs.SR.raw);

    regs.SR.modify(.{ .PESD = 0, .BSY = 0 });
    try prepare(&regs);
    try std.testing.expectEqual(all_errors, regs.SR.raw);
}
