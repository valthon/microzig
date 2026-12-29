//! The Win32 calls of the uploader. std maps most errors of a drive that fails or leaves to
//! `error.Unexpected` and some to `unreachable`, so the file is written through these too.

const std = @import("std");
const windows = std.os.windows;
const Mount = @import("../system.zig").Mount;

const Allocator = std.mem.Allocator;
const HANDLE = windows.HANDLE;
const BOOL = c_int;
const DWORD = u32;

extern "kernel32" fn SetErrorMode(mode: u32) callconv(.winapi) u32;
extern "kernel32" fn GetLogicalDrives() callconv(.winapi) DWORD;
extern "kernel32" fn GetDriveTypeW(root: [*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, security: ?*anyopaque, disposition: DWORD, flags: DWORD, template: ?HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn WriteFile(file: HANDLE, bytes: [*]const u8, len: DWORD, written: *DWORD, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn FlushFileBuffers(file: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(object: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetCommState(file: HANDLE, dcb: *Dcb) callconv(.winapi) BOOL;
extern "kernel32" fn SetCommState(file: HANDLE, dcb: *const Dcb) callconv(.winapi) BOOL;

const Dcb = extern struct {
    length: DWORD = @sizeOf(Dcb),
    baud_rate: DWORD = 0,
    flags: packed struct(DWORD) {
        _0: u4 = 0,
        dtr_control: enum(u2) { disable, enable, handshake, _ } = .disable,
        _6: u26 = 0,
    } = .{},
    reserved: u16 = 0,
    xon_limit: u16 = 0,
    xoff_limit: u16 = 0,
    byte_size: u8 = 0,
    parity: u8 = 0,
    stop_bits: u8 = 0,
    chars: [5]u8 = @splat(0),
    reserved_1: u16 = 0,

    comptime {
        std.debug.assert(@sizeOf(Dcb) == 28);
    }
};

const generic_read = 0x80000000;
const generic_write = 0x40000000;
const create_always = 2;
const open_existing = 3;
const attribute_normal = 0x80;
const drive_removable = 2;
const sem_failcriticalerrors = 0x1;

/// The error behind the last error that is not from std.
var last_error: windows.Win32Error = .SUCCESS;

fn fail() error{Windows} {
    last_error = windows.GetLastError();
    return error.Windows;
}

pub fn init() void {
    // Else Windows opens a dialog for each empty card reader.
    _ = SetErrorMode(sem_failcriticalerrors);
}

/// The removable drives.
pub fn mounts(arena: Allocator, _: std.Io) ![]const Mount {
    var list: std.ArrayList(Mount) = .empty;
    const mask = GetLogicalDrives();
    for (0..26) |i| {
        if (mask >> @intCast(i) & 1 == 0) continue;
        const letter: u8 = 'A' + @as(u8, @intCast(i));
        if (GetDriveTypeW(&.{ letter, ':', '\\' }) == drive_removable)
            try list.append(arena, .{ .path = try arena.print("{c}:\\", .{letter}) });
    }
    return list.items;
}

pub fn mount_at(arena: Allocator, _: std.Io, path: []const u8) !Mount {
    // `E:` alone is the current directory of that drive.
    const is_letter = path.len == 2 and path[1] == ':';
    return .{ .path = if (is_letter) try arena.print("{s}\\", .{path}) else path };
}

const OpenError = error{ Windows, NameTooLong, InvalidWtf8 };

fn open(name: []const u8, access: DWORD, share: DWORD, disposition: DWORD) OpenError!HANDLE {
    var buffer: [1024]u16 = undefined;
    if (name.len >= buffer.len) return error.NameTooLong;
    const len = try std.unicode.wtf8ToWtf16Le(&buffer, name);
    buffer[len] = 0;
    const handle = CreateFileW(buffer[0..len :0], access, share, null, disposition, attribute_normal, null);
    return if (handle == windows.INVALID_HANDLE_VALUE) fail() else handle;
}

pub const File = struct {
    handle: HANDLE,

    pub const CreateError = error{ CreateRefused, NameTooLong, InvalidWtf8 };
    pub const WriteError = error{ Windows, VolumeChanged };

    pub fn create(_: std.Io, path: []const u8) CreateError!File {
        const handle = open(path, generic_write, 0, create_always) catch |err| return switch (err) {
            error.Windows => error.CreateRefused,
            error.NameTooLong, error.InvalidWtf8 => |other| other,
        };
        return .{ .handle = handle };
    }

    pub fn write_and_sync(file: File, _: std.Io, bytes: []const u8) WriteError!void {
        var rest = bytes;
        while (rest.len > 0) {
            var written: DWORD = 0;
            if (WriteFile(file.handle, rest.ptr, @intCast(rest.len), &written, null) == 0) return write_fail();
            rest = rest[written..];
        }
        if (FlushFileBuffers(file.handle) == 0) return write_fail();
    }

    fn write_fail() WriteError {
        const err = fail();
        return if (last_error == .FILE_INVALID) error.VolumeChanged else err;
    }

    pub fn close(file: File, _: std.Io) WriteError!void {
        if (CloseHandle(file.handle) == 0) return fail();
    }
};

/// The port is `COM7`, for example.
pub fn touch(_: std.Io, port: []const u8) !void {
    var buffer: [64]u8 = undefined;
    const handle = try open(try std.mem.print(&buffer, "\\\\.\\{s}", .{port}), generic_read | generic_write, 0, open_existing);
    defer _ = CloseHandle(handle);
    var dcb: Dcb = .{};
    if (GetCommState(handle, &dcb) == 0) return fail();
    dcb.baud_rate = 1200;
    // DTR falls at the close.
    dcb.flags.dtr_control = .enable;
    if (SetCommState(handle, &dcb) == 0) return fail();
}

pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.Windows, error.CreateRefused, error.VolumeChanged => std.enums.tagName(windows.Win32Error, last_error) orelse "unknown error",
        else => @errorName(err),
    };
}
