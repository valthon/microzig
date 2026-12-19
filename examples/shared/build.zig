const std = @import("std");

pub fn build(_: *std.Build) void {}

pub const add_fatfs = @import("fatfs_build.zig").add_fatfs;
