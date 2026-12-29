//! For tests: a directory in the place of a loader's drive.

const std = @import("std");
const drives = @import("drives.zig");

const TestDrive = @This();

arena_state: std.heap.ArenaAllocator,
tmp: std.testing.TmpDir,
drive: drives.Drive,

pub fn init(test_drive: *TestDrive) !void {
    const io = std.testing.io;
    test_drive.arena_state = .init(std.testing.allocator);
    errdefer test_drive.arena_state.deinit();
    const arena = test_drive.arena_state.allocator();
    test_drive.tmp = std.testing.tmpDir(.{});
    errdefer test_drive.tmp.cleanup();
    try test_drive.tmp.dir.writeFile(io, .{ .sub_path = drives.info_name, .data = "Board-ID: Test\r\n" });
    test_drive.drive = try drives.at(arena, io, try test_drive.tmp.dir.realPathFileAlloc(io, ".", arena));
}

pub fn deinit(test_drive: *TestDrive) void {
    test_drive.tmp.cleanup();
    test_drive.arena_state.deinit();
}
