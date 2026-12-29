//! The drives of UF2 loaders.

const std = @import("std");
const builtin = @import("builtin");
const system = @import("system.zig");
const watchdog = @import("watchdog.zig");
const Chip = @import("chip.zig").Chip;
const TestDrive = @import("TestDrive.zig");

const Allocator = std.mem.Allocator;
const Mount = system.Mount;

/// Every loader's drive holds this file.
pub const info_name = "INFO_UF2.TXT";
const info_max = 1024;

pub const Drive = struct {
    mount: Mount,
    /// The contents of `INFO_UF2.TXT`.
    info: []const u8,

    /// Names the board, or its chip.
    pub fn board_id(drive: Drive) []const u8 {
        var lines = std.mem.tokenizeAny(u8, drive.info, "\r\n");
        while (lines.next()) |line| {
            const key = "Board-ID:";
            if (std.ascii.startsWithIgnoreCase(line, key)) return std.mem.trim(u8, line[key.len..], " \t");
        }
        return "unknown board";
    }

    pub fn chip(drive: Drive) ?Chip {
        return .from_board_id(drive.board_id());
    }

    /// Whether the same loader is still there. It has left once the system no longer finds it. Any
    /// other error can come from a drive that is still there.
    pub fn is_present(drive: Drive, io: std.Io) bool {
        if (drive.mount.is_gone(io)) return false;
        var buffer: [info_max]u8 = undefined;
        const info = read_info(io, drive.mount, &buffer) catch |err| return err != error.FileNotFound;
        return std.mem.eql(u8, drive.info, info);
    }
};

fn read_info(io: std.Io, mount: Mount, buffer: *[info_max]u8) ![]const u8 {
    watchdog.expect(io, mount.path, .{});
    defer watchdog.done(io);
    var dir = try std.Io.Dir.cwd().openDir(io, mount.path, .{});
    defer dir.close(io);
    return dir.readFile(io, info_name, buffer);
}

/// The drives of all loaders.
pub fn list(arena: Allocator, io: std.Io) ![]const Drive {
    var drives: std.ArrayList(Drive) = .empty;
    for (try system.mounts(arena, io)) |mount| {
        var buffer: [info_max]u8 = undefined;
        const info = read_info(io, mount, &buffer) catch continue;
        const drive: Drive = .{ .mount = mount, .info = try arena.dupe(u8, info) };
        if (drive.is_present(io)) try drives.append(arena, drive);
    }
    return drives.items;
}

/// The paths that are or can be the drive of a loader now. A drive that appears later is at none of them.
pub fn taken(arena: Allocator, io: std.Io) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (try system.mounts(arena, io)) |mount|
        if (is_taken(io, mount)) try paths.append(arena, mount.path);
    return paths.items;
}

/// False if the device is gone, or if the drive has no `INFO_UF2.TXT` and so can be the running board's
/// own: the loader's drive can take that place. Any other error can come from a loader's drive that is
/// not ready.
fn is_taken(io: std.Io, mount: Mount) bool {
    if (mount.is_gone(io)) return false;
    var buffer: [info_max]u8 = undefined;
    _ = read_info(io, mount, &buffer) catch |err| return err != error.FileNotFound;
    return true;
}

/// The drive at `path`, which the user named. No other drive is touched.
pub fn at(arena: Allocator, io: std.Io, path: []const u8) !Drive {
    const mount = mount: {
        watchdog.expect(io, path, .{});
        defer watchdog.done(io);
        break :mount try system.mount_at(arena, io, path);
    };
    var buffer: [info_max]u8 = undefined;
    const info = try read_info(io, mount, &buffer);
    return .{ .mount = mount, .info = try arena.dupe(u8, info) };
}

test "the board that a drive names" {
    const nrf: Drive = .{ .mount = .{ .path = "" }, .info = "UF2 Bootloader 0.6.1\r\nModel: Seeed XIAO nRF52840\r\nBoard-ID: nRF52840-SeeedXiao-v1\r\n" };
    try std.testing.expectEqualStrings("nRF52840-SeeedXiao-v1", nrf.board_id());
    try std.testing.expectEqual(.nrf52840, nrf.chip().?);

    const ch32: Drive = .{ .mount = .{ .path = "" }, .info = "UF2 Bootloader v1.0.0\nModel: QT Py CH32V203\nBoard-ID: CH32V203G6-QTPy\n" };
    try std.testing.expectEqual(.ch32v203, ch32.chip().?);

    const other: Drive = .{ .mount = .{ .path = "" }, .info = "UF2 Bootloader\n" };
    try std.testing.expectEqualStrings("unknown board", other.board_id());
    try std.testing.expectEqual(null, other.chip());
}

test "the drives before a touch" {
    const io = std.testing.io;
    var test_drive: TestDrive = undefined;
    try test_drive.init();
    defer test_drive.deinit();
    const mount = test_drive.drive.mount;

    try std.testing.expect(is_taken(io, mount));
    // A mount that has outlived its device.
    try std.testing.expect(!is_taken(io, .{ .path = mount.path, .device = "no such device" }));
    try test_drive.tmp.dir.deleteFile(io, info_name);
    try std.testing.expect(!is_taken(io, mount));
    // A loader's drive that cannot be read yet.
    try test_drive.tmp.dir.createDir(io, info_name, .default_dir);
    try std.testing.expect(is_taken(io, mount));
}

test "a drive that cannot be read has not left" {
    const io = std.testing.io;
    var test_drive: TestDrive = undefined;
    try test_drive.init();
    defer test_drive.deinit();
    const drive = &test_drive.drive;

    try test_drive.tmp.dir.deleteFile(io, info_name);
    try std.testing.expect(!drive.is_present(io));
    // A read of this fails, but not because it is gone.
    try test_drive.tmp.dir.createDir(io, info_name, .default_dir);
    try std.testing.expect(drive.is_present(io));

    // The same for the block device. A name that is too long is an error, but not that it is gone.
    drive.mount.device = &@as([300]u8, @splat('a'));
    if (builtin.target.os.tag == .linux) try std.testing.expect(drive.is_present(io));
    drive.mount.device = try std.Io.Dir.path.join(test_drive.arena_state.allocator(), &.{ drive.mount.path, "device" });
    try std.testing.expect(!drive.is_present(io));
}
