const microzig = @import("microzig");
const hal = microzig.hal;
const dog: hal.wdt.Main = .mwdt0;

// ESP-IDF v6.1.1 soc/esp32h2/include/soc/{soc,reset_reasons}.h.
// Digital core reset preserves LP SRAM outside the startup image. Keep
// the test journal below the bootloader reserve and separate from RWDT's.
const journal: *volatile [2]u32 = @ptrFromInt(0x50000028);

pub fn take_timeout(marker: u32) bool {
    const cause = microzig.chip.peripherals.LP_CLKRST.RESET_CAUSE.read().RESET_CAUSE;
    const timed_out = journal[0] == marker and journal[1] == ~marker and cause == 0x07;
    clear();
    return timed_out;
}

pub fn arm(marker: u32) error{InvalidPrescaler}!void {
    journal[0] = marker;
    journal[1] = ~marker;
    asm volatile ("fence iorw, iorw");
    errdefer clear();
    // ESP-IDF v6.1.1 esp_hal_wdt/esp32h2/include/hal/mwdt_ll.h:
    // PLL_F48M divided by 48 gives one tick per microsecond.
    try dog.configure(48, false, .{
        .{ .timeout = 10_000_000, .action = .reset_core },
        .{ .timeout = 1 },
        .{ .timeout = 1 },
        .{ .timeout = 1 },
    });
}

pub fn feed() void {
    dog.feed();
}

pub fn disarm() void {
    dog.disable();
    clear();
}

fn clear() void {
    journal[0] = 0;
    journal[1] = 0;
    asm volatile ("fence iorw, iorw");
}
