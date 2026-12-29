//! Linux and macOS.

const std = @import("std");
const builtin = @import("builtin");
const Mount = @import("../system.zig").Mount;

const Allocator = std.mem.Allocator;
const native_os = builtin.target.os.tag;

pub fn init() void {}

pub fn mounts(arena: Allocator, io: std.Io) ![]const Mount {
    return switch (native_os) {
        .linux => parse_mounts(arena, try read_proc_mounts(arena, io)),
        .macos => volumes(arena, io),
        else => error.UnsupportedSystem,
    };
}

pub fn mount_at(arena: Allocator, io: std.Io, path: []const u8) !Mount {
    if (native_os == .linux) {
        const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, path, arena);
        // The last one mounted at a path hides the others.
        var found: Mount = .{ .path = path };
        for (try mounts(arena, io)) |mount| if (std.mem.eql(u8, mount.path, absolute)) {
            found.device = mount.device;
        };
        return found;
    }
    return .{ .path = path };
}

fn volumes(arena: Allocator, io: std.Io) ![]const Mount {
    var list: std.ArrayList(Mount) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(io, "/Volumes", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry|
        try list.append(arena, .{ .path = try arena.print("/Volumes/{s}", .{entry.name}) });
    return list.items;
}

fn read_proc_mounts(arena: Allocator, io: std.Io) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(io, "/proc/self/mounts", .{});
    defer file.close(io);
    // The size of this file reads as 0, and only a streaming reader goes on after that.
    var reader = file.readerStreaming(io, &.{});
    return reader.interface.allocRemaining(arena, .limited(1 << 20));
}

/// The FAT file systems in the text of `/proc/self/mounts`, see fstab(5).
fn parse_mounts(arena: Allocator, text: []const u8) ![]const Mount {
    var list: std.ArrayList(Mount) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const device = fields.next() orelse continue;
        const path = fields.next() orelse continue;
        const kind = fields.next() orelse continue;
        if (!std.mem.eql(u8, kind, "vfat") or !std.mem.startsWith(u8, device, "/dev/")) continue;
        try list.append(arena, .{ .path = try unescape(arena, path), .device = device });
    }
    return list.items;
}

/// Spaces and the like are written as a backslash and three octal digits.
fn unescape(arena: Allocator, text: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 4 <= text.len) {
            if (std.fmt.parseInt(u8, text[i + 1 ..][0..3], 8)) |byte| {
                try result.append(arena, byte);
                i += 3;
                continue;
            } else |_| {}
        }
        try result.append(arena, text[i]);
    }
    return result.items;
}

pub fn touch(io: std.Io, port: []const u8) !void {
    const posix = std.posix;
    const file = try std.Io.Dir.cwd().openFile(io, port, .{ .mode = .read_write, .allow_ctty = false });
    defer file.close(io);
    var settings = try posix.tcgetattr(file.handle);
    // DTR falls at the close.
    settings.cflag.HUPCL = true;
    settings.ispeed = .B1200;
    settings.ospeed = .B1200;
    if (native_os == .linux) {
        // The kernel takes the speed from the control flags: CBAUD in termios(3).
        const cbaud: u32 = 0o010017;
        const flags: u32 = @bitCast(settings.cflag);
        settings.cflag = @bitCast(flags & ~cbaud | @backingInt(posix.speed_t.B1200));
    }
    try posix.tcsetattr(file.handle, .NOW, settings);
}

pub const File = struct {
    file: std.Io.File,

    pub const CreateError = std.Io.File.OpenError;
    pub const WriteError = error{VolumeChanged} || std.Io.File.Writer.Error || std.Io.File.SyncError;

    pub fn create(io: std.Io, path: []const u8) CreateError!File {
        return .{ .file = try std.Io.Dir.cwd().createFile(io, path, .{}) };
    }

    pub fn write_and_sync(file: File, io: std.Io, bytes: []const u8) WriteError!void {
        try file.file.writeStreamingAll(io, bytes);
        try file.file.sync(io);
    }

    pub fn close(file: File, io: std.Io) WriteError!void {
        file.file.close(io);
    }
};

pub fn describe(err: anyerror) []const u8 {
    return @errorName(err);
}

test "FAT mounts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const list = try parse_mounts(arena_state.allocator(),
        \\/dev/sda1 / ext4 rw,relatime 0 0
        \\/dev/sdb1 /media/user/RPI-RP2 vfat rw,nosuid 0 0
        \\/dev/sdc /media/user/MY\040BOARD vfat rw,nosuid 0 0
        \\proc /proc proc rw 0 0
        \\
    );
    try std.testing.expectEqual(2, list.len);
    try std.testing.expectEqualStrings("/media/user/RPI-RP2", list[0].path);
    try std.testing.expectEqualStrings("/dev/sdb1", list[0].device.?);
    try std.testing.expectEqualStrings("/media/user/MY BOARD", list[1].path);
}

test "the system's list of mounts has text" {
    if (native_os != .linux) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expect((try read_proc_mounts(arena_state.allocator(), std.testing.io)).len > 0);
}
