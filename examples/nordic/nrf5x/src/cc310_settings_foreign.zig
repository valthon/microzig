//! A bench aid for the Thread images' QSPI erase prompt on the XIAO nRF52840 Sense. It makes the
//! next Thread image, `cc310_kat` included, find other data in its settings region and wait for
//! `erase`, without erasing another application's data (`flash_claim.zig`). It looks at the region
//! first, as a Thread image does at start. Only if the region holds the Thread settings tag or is
//! blank does it write data that is not the tag at the region's start, erasing the tag's sector
//! first if the tag is there. If the region already holds other data, the prompt shows anyway, so
//! it erases and writes nothing. It prints `SELFTEST cc310_settings_foreign` lines once a terminal
//! opens the port, then serves the report and `uf2` like the other self-tests.
const std = @import("std");
const microzig = @import("microzig");
const harness = @import("selftest/harness.zig");
const flash_claim = @import("flash_claim.zig");
const hal = microzig.hal;
const board = microzig.board;
const QspiFlash = hal.drivers.QspiFlash;
const suite = "cc310_settings_foreign";
/// Not the tag, and a whole number of QSPI words.
const marker = "Not the MicroZig Thread tag.";

pub const panic = microzig.panic;
pub const init = harness.init;
pub const microzig_options: microzig.Options = .{ .hal = .{ .usb_track_dtr = true } };
pub const std_options = microzig.std_options(.{});
comptime {
    microzig.export_startup();
}

var qspi: hal.qspi.QSPI = .{};

pub fn main() void {
    harness.start_terminal();
    defer harness.finish_terminal(suite);
    run() catch |err| harness.check(suite, "setup", false, "error={s}", .{@errorName(err)});
}

fn run() !void {
    comptime std.debug.assert(marker.len % QspiFlash.write_size == 0);
    try qspi.init(board.flash_qspi_config);
    try qspi.wait_flash_ready();
    const id = try qspi.read_jedec_id();
    if (!std.mem.eql(u8, &id, &board.flash_jedec_id)) return error.UnexpectedJedecId;
    try board.enable_flash_quad(&qspi);
    const base = board.flash_qspi_config.capacity - flash_claim.qspi_region_from_end;
    const size = flash_claim.qspi_region_size(QspiFlash.erase_size);
    const region = try QspiFlash.init(&qspi, base, size);

    // The check a Thread image makes at start, before anything is written.
    const found = try flash_claim.inspect(region, size);
    switch (found) {
        .tag, .blank => {
            if (found == .tag) try region.erase(0);
            try region.write(0, marker);
            var written: [marker.len]u8 = undefined;
            try region.read(0, &written);
            harness.check(suite, "marker_written", std.mem.eql(u8, &written, marker), "at=0x{x} found={s}", .{ base, @tagName(found) });
        },
        .other => {
            var start: [marker.len]u8 = undefined;
            try region.read(0, &start);
            const what = if (std.mem.eql(u8, &start, marker)) "this image's marker" else "other data";
            harness.check(suite, "region_left_alone", true, "at=0x{x} found={s}: nothing erased or written; the next Thread image shows the erase prompt anyway", .{ base, what });
        },
    }
    harness.check(suite, "region_not_claimed", try flash_claim.inspect(region, size) == .other, "at=0x{x}", .{base});
    try qspi.deinit();
}
