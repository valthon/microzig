const mz = @import("microzig");
const flash = mz.hal.flash;
const page = flash.physical_page_size;

pub const journal = 0;
pub const scratch = page;
pub const store = 2 * page;

pub const budgets: flash.Budgets = .{
    .word_us = 1000,
    .page_us = 50_000,
    .word_cleanup_us = 1000,
    .page_cleanup_us = 50_000,
};

extern const efr32_flash_storage_start: u8;

pub fn physical_base() usize {
    return @intFromPtr(&efr32_flash_storage_start);
}

pub fn word(address: usize) u32 {
    const ptr: *const volatile u32 = @ptrFromInt(address);
    return ptr.*;
}
