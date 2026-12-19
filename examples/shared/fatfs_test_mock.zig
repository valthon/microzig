const std = @import("std");
pub const FRESULT = u8;
pub const FR_OK = 0;
pub const FR_EXIST = 8;
pub const FA_WRITE = 1;
pub const FA_READ = 2;
pub const FA_CREATE_ALWAYS = 8;
pub const FA_CREATE_NEW = 4;
pub const UINT = usize;
pub const FATFS = struct {};
pub const FIL = struct { pos: usize = 0 };
pub const Fault = enum { none, write, short_write, sync, seek, read, short_read, compare, close, unlink };
var fault: Fault = .none;
pub var exists = false;
pub var occupied: usize = 1;
pub var originals: [10][32]u8 = undefined;
var created: ?usize = null;
pub var open = false;
pub var mounted = false;
pub var other_file_unchanged = true;
var data: [65537]u8 = undefined;
var size: usize = data.len;
pub fn reset(f: Fault) void {
    fault = f;
    exists = false;
    occupied = 1;
    created = null;
    for (&originals, 0..) |*bytes, i| @memset(bytes, @intCast(i + 17));
    open = false;
    mounted = false;
    other_file_unchanged = true;
    size = data.len;
    @memset(&data, 0xa5);
}
fn fail(f: Fault) bool {
    if (fault != f) return false;
    fault = .none;
    return true;
}
fn path(p: []const u8) usize {
    const names = [_][]const u8{ "0:/SDTEST.BIN", "0:/SDTEST1.BIN", "0:/SDTEST2.BIN", "0:/SDTEST3.BIN", "0:/SDTEST4.BIN", "0:/SDTEST5.BIN", "0:/SDTEST6.BIN", "0:/SDTEST7.BIN", "0:/SDTEST8.BIN", "0:/SDTEST9.BIN" };
    for (names, 0..) |name, i| {
        if (std.mem.eql(u8, p, name)) return i;
    }
    @panic("unexpected file touched");
}
pub fn f_mount(volume: ?*FATFS, _: []const u8, _: u8) FRESULT {
    mounted = volume != null;
    open = false;
    return FR_OK;
}
pub fn f_open(file: *FIL, name: []const u8, flags: u8) FRESULT {
    const index = path(name);
    if (index < occupied) {
        if (flags & FA_CREATE_NEW != 0) return FR_EXIST;
        originals[index][0] = 0;
        return 1;
    }
    if (flags & FA_CREATE_NEW == 0) return 1;
    created = index;
    size = 0;
    exists = true;
    open = true;
    file.* = .{};
    return FR_OK;
}
pub fn f_write(file: *FIL, buf: []const u8, len: usize, written: *UINT) FRESULT {
    if (fail(.write)) return 1;
    written.* = if (fail(.short_write)) len - 1 else len;
    @memcpy(data[file.pos..][0..written.*], buf[0..written.*]);
    file.pos += written.*;
    size = @max(size, file.pos);
    return FR_OK;
}
pub fn f_sync(_: *FIL) FRESULT {
    return if (fail(.sync)) 1 else FR_OK;
}
pub fn f_lseek(file: *FIL, pos: usize) FRESULT {
    if (fail(.seek)) return 1;
    file.pos = pos;
    return FR_OK;
}
pub fn f_read(file: *FIL, buf: []u8, len: usize, got: *UINT) FRESULT {
    if (fail(.read)) return 1;
    got.* = @min(len, size - file.pos);
    if (fail(.short_read)) got.* -= 1;
    @memcpy(buf[0..got.*], data[file.pos..][0..got.*]);
    file.pos += got.*;
    if (fail(.compare)) buf[0] ^= 1;
    return FR_OK;
}
pub fn f_close(_: *FIL) FRESULT {
    if (fail(.close)) return 1;
    open = false;
    return FR_OK;
}
pub fn f_unlink(name: []const u8) FRESULT {
    if (created == null or path(name) != created.?) @panic("unlink unowned file");
    if (open or fail(.unlink)) return 1;
    exists = false;
    return FR_OK;
}
// diskio ABI declarations used by the shared adapter; the mock never calls it.
pub const BYTE = u8;
pub const WORD = u16;
pub const DWORD = u32;
pub const LBA_t = u32;
pub const DRESULT = u8;
pub const DSTATUS = u8;
pub const RES_OK = 0;
pub const RES_NOTRDY = 3;
pub const RES_PARERR = 4;
pub const RES_ERROR = 1;
pub const STA_NOINIT = 1;
pub const CTRL_SYNC = 0;
pub const GET_SECTOR_COUNT = 1;
pub const GET_SECTOR_SIZE = 2;
pub const GET_BLOCK_SIZE = 3;
