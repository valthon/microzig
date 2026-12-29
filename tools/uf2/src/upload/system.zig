//! What the uploader needs from the operating system. All that differs between systems is behind this.

const std = @import("std");
const builtin = @import("builtin");
const impl = if (builtin.target.os.tag == .windows) @import("system/windows.zig") else @import("system/posix.zig");

/// A place where a drive is mounted.
pub const Mount = struct {
    path: []const u8,
    /// The block device, on Linux. A mount can outlive it.
    device: ?[]const u8 = null,

    /// Whether the system no longer has the block device.
    pub fn is_gone(mount: Mount, io: std.Io) bool {
        std.Io.Dir.cwd().access(io, mount.device orelse return false, .{}) catch |err| return err == error.FileNotFound;
        return false;
    }
};

/// `init() void`: call this once, before anything else here.
pub const init = impl.init;

/// `mounts(arena, io) ![]const Mount`: the mounts that can be a loader's drive.
pub const mounts = impl.mounts;

/// `mount_at(arena, io, path) !Mount`: the mount at a path that the user gave.
pub const mount_at = impl.mount_at;

/// `touch(io, port) !void`: opens the serial port at 1200 baud and closes it, at which DTR falls. An
/// image can take that as the request to return to its loader.
pub const touch = impl.touch;

/// A file to write once:
/// - `create(io, path) CreateError!File` replaces an old file.
/// - `write_and_sync(file, io, bytes) WriteError!void` returns once the drive has the bytes.
///   `error.VolumeChanged`: Windows has dropped the open file, and a new one can work.
/// - `close(file, io) WriteError!void` can be the first to report that a write failed.
pub const File = impl.File;

/// `describe(err) []const u8`: the name of the error that a function here returned last.
pub const describe = impl.describe;

test {
    _ = impl;
}
