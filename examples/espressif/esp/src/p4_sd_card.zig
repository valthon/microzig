//! ESP32-P4-Function-EV-Board microSD, logging through the board console.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
pub const Host = hal.sdmmc.Host;
const Card = microzig.drivers.storage.SD_Card(Host);
pub const options = @import("sd_options");
const tests = @import("sd_test").Suite(@This());
const log = std.log.scoped(.sd_card);
pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = microzig.board.console.logger.log });
comptime {
    microzig.export_startup();
}
pub var host: Host = .{};
pub var card: Card = .{ .host = &host };
pub const Outcome = enum { not_run, disabled, passed, failed };
pub const Summary = struct {
    identify: Outcome = .not_run,
    raw_multi: Outcome = if (options.raw_test) .not_run else .disabled,
    raw_unaligned: Outcome = if (options.raw_test) .not_run else .disabled,
    raw_restore: Outcome = if (options.raw_test) .not_run else .disabled,
    fat: Outcome = .not_run,
    block_addressed: bool = false,
    bus_width: microzig.drivers.base.SD_Host.BusWidth = .one_bit,
    clock_hz: u32 = 0,
    blocks: u64 = 0,
    write_us: u64 = 0,
    read_us: u64 = 0,
};
pub fn init() void {
    hal.init();
    microzig.board.console.init() catch |err| @panic(@errorName(err));
}
pub fn main() void {
    var summary: Summary = .{};
    tests.run_tests(&summary);
    log.info("Identify {t}, raw multi {t}, raw unaligned {t}, raw restore {t}, FAT {t}", .{
        summary.identify, summary.raw_multi, summary.raw_unaligned, summary.raw_restore, summary.fat,
    });
    log.info("{} blocks, {t}, {} Hz", .{ summary.blocks, summary.bus_width, summary.clock_hz });
    const bytes: u64 = tests.fat_buffer.len * tests.iterations;
    if (summary.write_us != 0) log.info("FAT write + sync {} B/s", .{bytes * 1_000_000 / summary.write_us});
    if (summary.read_us != 0) log.info("FAT read {} B/s", .{bytes * 1_000_000 / summary.read_us});
    if (comptime @hasDecl(microzig.board.console.logger, "flush")) microzig.board.console.logger.flush(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(100))) catch |err| {
        log.err("USB flush {t}", .{err});
    };
}
pub fn identified(_: *Summary) void {}
pub fn clear_fault() void {}
pub fn report_status() void {
    log.err("SDHOST phase {t}", .{host.phase});
}
