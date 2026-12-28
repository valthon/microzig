//! Destructive: reserves the last 4 KiB of the external flash for this test.
const std = @import("std");
const mz = @import("microzig");
const board = mz.board;
const Nor = mz.drivers.storage.SPI_NOR;
const selftest = @import("selftest.zig");

pub const microzig_options: mz.Options = .{ .hal = .{
    .claims = &.{ board.flash_claim, board.battery_claim },
} };
pub const panic = mz.panic;

comptime {
    mz.export_startup();
}

pub fn main() void {
    selftest.reopen_console();
    var results: selftest.Results = .{};
    test_flash() catch |err| results.check("SPI NOR", false, "{s}", .{@errorName(err)});
    test_battery() catch |err| results.check("battery", false, "{s}", .{@errorName(err)});
    results.repeat("board_selftest");
}

fn test_flash() !void {
    // DS Table 4.44. These settings affect all normal outputs on A and B.
    board.flash_sck.set_slew_rate(6);
    board.flash_mosi.set_slew_rate(6);
    var bus: board.FlashBus = .{};
    bus.init(board.flash_config.max_hz) catch |err| {
        if (err == error.ResetTimeout) try bus.deinit();
        return err;
    };
    const result = check_flash(&bus);
    try bus.deinit();
    board.flash_sck.output(false);
    board.flash_mosi.output(false);
    return result;
}

fn check_flash(bus: *board.FlashBus) !void {
    var device = try board.FlashDevice.init(bus, board.flash_config);
    var adapter = try board.FlashDevice.Adapter.init(&device, 100_000);
    defer adapter.retire() catch @panic("SPI still selected");
    const flash = try board.open_flash(&adapter);
    const id = flash.identity;
    selftest.print("SPI NOR JEDEC {X:0>2} {X:0>2} {X:0>2}, {d} bytes\r\n", .{ id.manufacturer, id.memory_type, id.capacity, flash.size });

    // The erase below must reach the last sector, not one in the middle.
    if (flash.size != 4 * 1024 * 1024) return error.WrongSize;
    const sector = flash.size - Nor.sector_size;
    var expected: [Nor.sector_size]u8 = undefined;
    // Distinguish swapped or repeated pages as well as errors within a page.
    for (&expected, 0..) |*byte, i| byte.* = @truncate(i * 37 + i / Nor.page_size + 11);
    var actual: [expected.len]u8 = undefined;
    try flash.erase_sector(sector);
    try flash.read(sector, &actual);
    if (!std.mem.allEqual(u8, &actual, 0xff)) return error.EraseMismatch;
    try flash.write(sector, &expected);
    try flash.read(sector, &actual);
    if (!std.mem.eql(u8, &actual, &expected)) return error.ProgramMismatch;
    {
        // An error can leave the flash asleep, and a reset of the processor does not wake it.
        errdefer flash.wake() catch |err| selftest.print("SPI NOR may be asleep: {s}. Remove power.\r\n", .{@errorName(err)});
        try flash.deep_power_down();
        try flash.wake();
    }
    @memset(&actual, 0);
    const start = mz.hal.time.get_time_since_boot();
    try flash.read(sector, &actual);
    const elapsed_us = mz.hal.time.get_time_since_boot() - start;
    if (!std.mem.eql(u8, &actual, &expected)) return error.WakeMismatch;
    // Leave U8 awake for the raw SFDP tests after a processor-only reset.
    if (elapsed_us == 0) return error.ClockStopped;
    selftest.print("SCK {d} Hz, {d} bytes in {d} us, {d} B/s\r\n", .{
        device.actual_hz, actual.len, elapsed_us, actual.len * 1_000_000 / elapsed_us,
    });
    selftest.print("Last sector: erase, page crossing and wake read ok\r\n", .{});
}

fn test_battery() !void {
    var adc: board.Battery_ADC = .{};
    const result = measure(&adc);
    try adc.deinit();
    return result;
}

fn measure(adc: *board.Battery_ADC) !void {
    try adc.init(mz.hal.clocks.cpu_deadline(200));
    var low: u16 = std.math.maxInt(u16);
    var high: u16 = 0;
    for (0..50) |_| {
        const mv = try board.battery_mv(adc);
        low = @min(low, mv);
        high = @max(high, mv);
    }
    selftest.print("Battery: 50 readings, min {d} mV, max {d} mV. No battery is OK (USB can drive BAT).\r\n", .{ low, high });
    if (high < 1000) selftest.print("No battery voltage detected or cell very low.\r\n", .{});
    if (high == 4839) return error.AdcSaturated;
}
