const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const flash = hal.flash;
const reservation = @import("flash_test_reservation.zig");
const TestError = flash.Error || reservation.Error || error{ImageUnverified};

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_level = .info,
});
comptime {
    _ = microzig.export_startup();
}

var pattern: [flash.sector_size]u8 = undefined;
var actual: [flash.sector_size]u8 = undefined;
const names = [_][]const u8{ "erase", "pattern", "nor_and", "bounds", "image_guard", "cache_port" };
const Evidence = struct {
    stage: []const u8 = "init",
    diagnostics: flash.Diagnostics = .{},
    scratch: u32 = 0,
    offset: usize = 0,
    expected: u32 = 0,
    observed: u32 = 0,
    comparison: bool = false,
};

pub fn main() void {
    var passed: [names.len]bool = @splat(false);
    var failure: ?TestError = null;
    var evidence: Evidence = .{};
    run(&passed, &evidence) catch |err| {
        failure = err;
    };
    hal.time.sleep_ms(1500);
    while (true) {
        var count: usize = 0;
        for (names, passed) |name, ok| {
            if (ok) count += 1;
            std.log.info("SELFTEST flash {s}: {s} scratch=0x{X} {s}", .{
                name, if (ok) "PASS" else "FAIL", evidence.scratch, if (failure) |err| @errorName(err) else "comparison",
            });
            if (!ok) {
                std.log.info("SELFTEST flash {s}: stopped_at={s}", .{ name, evidence.stage });
                if (evidence.comparison) std.log.info("SELFTEST flash {s}: offset=0x{X} expected=0x{X} observed=0x{X}", .{
                    name, evidence.offset, evidence.expected, evidence.observed,
                });
            }
        }
        if (count != passed.len) {
            const d = evidence.diagnostics;
            std.log.info("SELFTEST flash init: raw_rdid=0x{X} attached={}", .{ d.raw_rdid, d.attached });
            for ([_]@TypeOf(d.before){ d.before, d.after }, [_][]const u8{ "before", "after" }) |chip, when| {
                std.log.info("SELFTEST flash ROM {s}: id=0x{X} size=0x{X} block=0x{X} sector=0x{X} page=0x{X} status_mask=0x{X}", .{
                    when, chip.device_id, chip.chip_size, chip.block_size, chip.sector_size, chip.page_size, chip.status_mask,
                });
            }
        }
        std.log.info("SELFTEST flash DONE pass={d} fail={d}", .{ count, passed.len - count });
        hal.time.sleep_ms(1000);
    }
}

fn run(passed: *[names.len]bool, evidence: *Evidence) TestError!void {
    const port = cache_port();
    const device = try flash.Flash.init(.{ .diagnostics = &evidence.diagnostics });
    evidence.stage = "cache_port";
    for (port, cache_port(), cache_port_offsets) |before, after, offset| if (before != after and !microzig.config.ram_image) {
        evidence.offset = offset;
        evidence.expected = before;
        evidence.observed = after;
        evidence.comparison = true;
        return;
    };
    passed[5] = true;
    evidence.stage = "scratch_reservation";
    const reserved = try reserved_sector(device);
    const scratch = reserved.scratch;
    evidence.scratch = scratch;

    evidence.stage = "bounds";
    evidence.comparison = false;
    // Out-of-bounds check is a read, so a regression cannot erase low flash.
    var word: [4]u8 = undefined;
    if (device.read(device.size, &word)) |_| {} else |err| {
        passed[3] = err == error.OutOfBounds;
        if (!passed[3]) return err;
    }
    if (!passed[3]) {
        evidence.expected = 1; // Expected rejection, observed success.
        evidence.observed = 0;
        evidence.comparison = true;
        return;
    }
    evidence.stage = "image_guard";
    evidence.expected = reserved.image_end;
    evidence.observed = device.protected_end;
    evidence.comparison = true;
    if (device.allow_running_image or device.protected_end > scratch) return error.RunningImage;
    // Exercise the real validators without issuing a command to the live app.
    if (device.protected_end < reserved.image_end) return error.ImageUnverified;
    if (device.check_write(reserved.image_end - 4, 4)) |_| return else |err| {
        if (err != error.RunningImage) return err;
    }
    const last_sector = (reserved.image_end - 1) & ~@as(u32, flash.sector_size - 1);
    if (device.check_erase_sector(last_sector)) |_| return else |err| {
        if (err != error.RunningImage) return err;
    }
    passed[4] = true;

    evidence.stage = "erase";
    evidence.comparison = false;
    try device.erase_sector(scratch);
    try device.read(scratch, &actual);
    const initially_erased = std.mem.allEqual(u8, &actual, 0xff);
    if (!initially_erased) {
        for (actual, 0..) |byte, i| {
            if (byte != 0xff) {
                evidence.offset = scratch + i;
                evidence.expected = 0xff;
                evidence.observed = byte;
                evidence.comparison = true;
                return;
            }
        }
    }

    evidence.stage = "pattern";
    for (&pattern, 0..) |*byte, i| byte.* = @truncate((i *% 37) ^ (i >> 4) ^ 0xa5);
    try device.write(scratch, &pattern);
    try device.read(scratch, &actual);
    passed[1] = std.mem.eql(u8, &pattern, &actual);
    if (!passed[1]) {
        record_mismatch(evidence);
        return;
    }

    evidence.stage = "nor_and";
    // Includes attempts to set existing zero bits and clear existing one bits.
    // This source is const rodata in flash on both flash boot targets.
    const mask: [256]u8 = @splat(0x5a);
    var offset: u32 = 0;
    while (offset < pattern.len) : (offset += mask.len) {
        try device.write(scratch + offset, &mask);
    }
    for (&pattern) |*byte| byte.* &= 0x5a;
    try device.read(scratch, &actual);
    passed[2] = std.mem.eql(u8, &pattern, &actual);
    if (!passed[2]) {
        record_mismatch(evidence);
        return;
    }
    // Prove the sector changed from programmed bits to erased bits.
    evidence.stage = "erase_programmed";
    try device.erase_sector(scratch);
    try device.read(scratch, &actual);
    passed[0] = std.mem.allEqual(u8, &actual, 0xff);
    // No mmap API: the driver leaves all bootloader MMU mappings untouched.
}

/// SPI0's CTRL, CLOCK, USER, USER1 and USER2: how fast the cache fetches
/// (soc/esp32c6/register/soc/spi_mem_reg.h, the same on the C3 and the H2).
const cache_port_offsets = [_]u32{ 0x08, 0x14, 0x18, 0x1c, 0x20 };

fn cache_port() [cache_port_offsets.len]u32 {
    var values: [cache_port_offsets.len]u32 = undefined;
    for (&values, cache_port_offsets) |*value, offset|
        value.* = @as(*volatile u32, @ptrFromInt(@intFromPtr(microzig.chip.peripherals.SPI0) + offset)).*;
    return values;
}

const Reservation = struct {
    scratch: u32,
    image_end: u32,
};

fn reserved_sector(device: flash.Flash) TestError!Reservation {
    const pt = hal.partition_table;
    const configured_offset = @import("flash_test_options").table_offset;
    const table_offset = configured_offset orelse pt.default_offset;
    if (table_offset < pt.default_offset or table_offset % flash.sector_size != 0 or
        table_offset > device.size or device.size - table_offset < flash.sector_size)
        return error.ScratchUnreserved;

    var raw: [pt.table_size]u8 = undefined;
    try device.read(table_offset, &raw);
    const selected = try reservation.select(&raw, device.size, configured_offset);
    var image_end: u32 = 0;
    for (selected.table.entries[0..selected.table.count]) |entry| {
        if (entry.type == .app)
            image_end = @max(image_end, try installed_image_end(device, entry));
    }
    if (image_end == 0) return error.ImageUnverified;
    if (selected.scratch < image_end) return error.ScratchUnreserved;
    return .{ .scratch = selected.scratch, .image_end = image_end };
}

fn installed_image_end(device: flash.Flash, partition: hal.partition_table.Partition) TestError!u32 {
    // Read the image at the verified app partition, independently of the
    // byte count returned by Flash.init. ESP-IDF v6.1.1
    // bootloader_support/include/esp_app_format.h and MicroZig elf2image
    // define the header, segment headers, padded checksum and appended hash.
    const entry = @intFromPtr(@extern(*const u8, .{ .name = "_start" }));
    var header: [hal.esp_image.IMAGE_HEADER_LEN]u8 = undefined;
    if (partition.size < header.len) return error.ImageUnverified;
    try device.read(partition.offset, &header);
    if (header[0] != 0xe9 or std.mem.readInt(u32, header[4..8], .little) != entry) return 0;
    if (header[1] == 0 or header[1] > 16 or header[23] > 1) return error.ImageUnverified;

    var cursor: u32 = header.len;
    for (0..header[1]) |_| {
        var segment: [hal.esp_image.SEGMENT_HEADER_LEN]u8 = undefined;
        if (partition.size - cursor < segment.len) return error.ImageUnverified;
        try device.read(partition.offset + cursor, &segment);
        cursor += segment.len;
        const len = std.mem.readInt(u32, segment[4..8], .little);
        if (len % 4 != 0 or len > partition.size - cursor) return error.ImageUnverified;
        cursor += len;
    }
    const checksum_end = std.mem.alignForward(u32, cursor + 1, 16);
    const image_end = checksum_end + @as(u32, header[23]) * 32;
    if (image_end > partition.size) return error.ImageUnverified;
    return partition.offset + image_end;
}

fn record_mismatch(evidence: *Evidence) void {
    for (pattern, actual, 0..) |expected, observed, i| {
        if (expected != observed) {
            evidence.offset = evidence.scratch + i;
            evidence.expected = expected;
            evidence.observed = observed;
            evidence.comparison = true;
            return;
        }
    }
}
