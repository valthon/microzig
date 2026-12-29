//! Copies an image to a loader's drive, and tells whether the board took it.

const std = @import("std");
const drives = @import("drives.zig");
const watchdog = @import("watchdog.zig");
const Image = @import("image.zig").Image;
const TestDrive = @import("TestDrive.zig");

const Drive = drives.Drive;
const File = @import("system.zig").File;

/// More than 8 characters. Windows needs several directory entries for such a name and one for a
/// short name. A create that takes one entry can fail on a drive that has been mounted for long: the
/// loader has forgotten the entries that Windows remembers.
const file_name = "microzig-upload.uf2";

const poll_interval: std.Io.Duration = .fromMilliseconds(50);

pub const Departure = struct {
    /// How long a loader may take from the last block to its reset.
    after_copy: std.Io.Duration = .fromSeconds(30),
    /// How long the system may take from the first error to the removal of a drive that is gone.
    after_error: std.Io.Duration = .fromSeconds(5),
};

pub const Error = error{
    /// The file lacks blocks for this board.
    Truncated,
    /// The board has the whole file and stays in its loader.
    StillThere,
    /// The drive went away before the board had the whole image.
    LeftEarly,
    /// Windows does not let the file be created. `system.describe` has the reason.
    CreateRefused,
} || File.CreateError || File.WriteError || std.mem.Allocator.Error || std.Io.Cancelable;

/// Returns once the board has the whole image and has left its loader.
pub fn load(arena: std.mem.Allocator, io: std.Io, drive: Drive, image: Image, departure: Departure) Error!void {
    return load_through(File, arena, io, drive, image, departure);
}

fn load_through(comptime DriveFile: type, arena: std.mem.Allocator, io: std.Io, drive: Drive, image: Image, departure: Departure) Error!void {
    // Windows can drop the open file soon after the drive appeared, as seen with the loader of the
    // CH32V203. A new file then works. If the drive has left, another one can be at its path.
    return copy(DriveFile, arena, io, drive, image, departure) catch |err| switch (err) {
        error.VolumeChanged => if (drive.is_present(io)) copy(DriveFile, arena, io, drive, image, departure) else error.LeftEarly,
        else => err,
    };
}

fn copy(comptime DriveFile: type, arena: std.mem.Allocator, io: std.Io, drive: Drive, image: Image, departure: Departure) Error!void {
    const last_block = try image.last_block(drive.chip());
    const path = try std.Io.Dir.path.join(arena, &.{ drive.mount.path, file_name });
    const file = start_copy(DriveFile, io, drive, path, image.bytes[0..last_block]) catch |err| {
        if (err == error.VolumeChanged) return err;
        if (try leaves(io, drive, departure.after_error)) return error.LeftEarly;
        return err;
    };

    // The loader may leave as soon as it has the last block, before the system has written the rest
    // of its own data. An error counts only if the drive stays.
    const end = finish_copy(DriveFile, io, drive, file, image.bytes[last_block..]);
    if (try leaves(io, drive, if (end) |_| departure.after_copy else |_| departure.after_error)) return;
    try end;
    return error.StillThere;
}

/// Whether the drive goes away within `timeout`.
fn leaves(io: std.Io, drive: Drive, timeout: std.Io.Duration) std.Io.Cancelable!bool {
    const start: std.Io.Timestamp = .now(io, .awake);
    while (drive.is_present(io)) {
        if (start.untilNow(io, .awake).nanoseconds >= timeout.nanoseconds) return false;
        try io.sleep(poll_interval, .awake);
    }
    return true;
}

/// Everything before the last block. No loader leaves before it has that one, so each error counts.
fn start_copy(comptime DriveFile: type, io: std.Io, drive: Drive, path: []const u8, bytes: []const u8) (error{LeftEarly} || File.CreateError || File.WriteError)!DriveFile {
    watchdog.expect(io, drive.mount.path, .{});
    defer watchdog.done(io);
    const file: DriveFile = try .create(io, path);
    errdefer file.close(io) catch {};
    watchdog.expect(io, drive.mount.path, .{ .bytes = bytes.len });
    try file.write_and_sync(io, bytes);
    // Without the drive, the file can be in the directory where it was mounted.
    if (!drive.is_present(io)) return error.LeftEarly;
    return file;
}

fn finish_copy(comptime DriveFile: type, io: std.Io, drive: Drive, file: DriveFile, bytes: []const u8) File.WriteError!void {
    watchdog.expect(io, drive.mount.path, .{
        .bytes = bytes.len,
        .advice = "The board may have the whole image: check whether it runs, else unplug it and retry.",
    });
    defer watchdog.done(io);
    const written = file.write_and_sync(io, bytes);
    const closed = file.close(io);
    try written;
    try closed;
}

const test_image: Image = .{ .bytes = &@as([1024]u8, @splat(0x5a)), .parts = &.{.{ .family = null, .last_block = 512 }} };

/// Leaves as a loader does, once the whole image is there.
fn test_leave(dir: std.Io.Dir, io: std.Io) !void {
    while (true) {
        if (dir.statFile(io, file_name, .{})) |stat| {
            if (stat.size == test_image.bytes.len) return dir.deleteFile(io, drives.info_name);
        } else |err| if (err == error.Canceled) return err;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "an upload ends when the loader leaves" {
    const io = std.testing.io;
    var test_drive: TestDrive = undefined;
    try test_drive.init();
    defer test_drive.deinit();

    var loader = try io.concurrent(test_leave, .{ test_drive.tmp.dir, io });
    defer loader.cancel(io) catch {};
    try load(test_drive.arena_state.allocator(), io, test_drive.drive, test_image, .{});
    try loader.await(io);

    var buffer: [2048]u8 = undefined;
    try std.testing.expectEqualSlices(u8, test_image.bytes, try test_drive.tmp.dir.readFile(io, file_name, &buffer));
}

/// A file that Windows drops at some writes, on the drive of a loader that leaves once it has both
/// parts of the image.
const DroppedFile = struct {
    file: File,

    /// A bit for each write, the first one in bit 0.
    var drops: u8 = 0;
    var leaves_at_drop = false;
    var dir: std.Io.Dir = undefined;
    var parts: u8 = 0;

    fn create(io: std.Io, path: []const u8) File.CreateError!DroppedFile {
        parts = 0;
        return .{ .file = try .create(io, path) };
    }

    fn write_and_sync(dropped: DroppedFile, io: std.Io, bytes: []const u8) File.WriteError!void {
        const drop = drops & 1 != 0;
        drops >>= 1;
        if (!drop) {
            try dropped.file.write_and_sync(io, bytes);
            parts += 1;
        }
        if (if (drop) leaves_at_drop else parts == 2) dir.deleteFile(io, drives.info_name) catch unreachable;
        if (drop) return error.VolumeChanged;
    }

    fn close(dropped: DroppedFile, io: std.Io) File.WriteError!void {
        return dropped.file.close(io);
    }

    /// The size of the file at the end, or the error of the upload.
    fn test_load(which_drops: u8, leaves_then: bool) !u64 {
        const io = std.testing.io;
        var test_drive: TestDrive = undefined;
        try test_drive.init();
        defer test_drive.deinit();
        dir = test_drive.tmp.dir;
        drops = which_drops;
        leaves_at_drop = leaves_then;

        const result = load_through(DroppedFile, test_drive.arena_state.allocator(), io, test_drive.drive, test_image, .{ .after_error = .fromMilliseconds(1) });
        const size = (try dir.statFile(io, file_name, .{})).size;
        // Nothing more is written once the drive has left.
        if (leaves_then) try std.testing.expectEqual(0, size);
        try result;
        return size;
    }
};

test "a file that Windows drops is copied once more" {
    // At the start of the image, and at its last block.
    try std.testing.expectEqual(test_image.bytes.len, try DroppedFile.test_load(0b01, false));
    try std.testing.expectEqual(test_image.bytes.len, try DroppedFile.test_load(0b10, false));
    try std.testing.expectError(error.VolumeChanged, DroppedFile.test_load(0b11, false));
    try std.testing.expectError(error.LeftEarly, DroppedFile.test_load(0b01, true));
}

test "a loader that stays did not take the image" {
    const io = std.testing.io;
    var test_drive: TestDrive = undefined;
    try test_drive.init();
    defer test_drive.deinit();

    try std.testing.expectError(error.StillThere, load(
        test_drive.arena_state.allocator(),
        io,
        test_drive.drive,
        test_image,
        .{ .after_copy = .fromMilliseconds(1) },
    ));
}

test "a drive that left before the copy did not take the image" {
    const io = std.testing.io;
    var test_drive: TestDrive = undefined;
    try test_drive.init();
    defer test_drive.deinit();

    // The directory where the drive was mounted can remain, and take files.
    try test_drive.tmp.dir.deleteFile(io, drives.info_name);
    try std.testing.expectError(error.LeftEarly, load(
        test_drive.arena_state.allocator(),
        io,
        test_drive.drive,
        test_image,
        .{},
    ));
}
