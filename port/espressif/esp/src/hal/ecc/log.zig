//! `std.log.scoped` for the secret P-256 path's start and failure lines, which the host tests read
//! back: under `zig test` each line is formatted into `captured` instead, so a test can check the
//! text, that a once-per-boot line came once and that it was written with interrupts unmasked, and
//! an error line does not fail the test runner.
const std = @import("std");
const builtin = @import("builtin");

pub fn scoped(comptime scope: @EnumLiteral()) type {
    if (!builtin.is_test) return std.log.scoped(scope);
    return struct {
        pub fn err(comptime format: []const u8, args: anytype) void {
            captured.record(.err, format, args);
        }

        pub fn warn(comptime format: []const u8, args: anytype) void {
            captured.record(.warn, format, args);
        }

        pub fn info(comptime format: []const u8, args: anytype) void {
            captured.record(.info, format, args);
        }
    };
}

pub const captured = if (builtin.is_test) struct {
    /// `depth` is the critical sections open when the line was written (`interrupt.depth` of the
    /// test root's `microzig`): a line is written after its critical section has been left, so 0.
    pub const Line = struct { level: std.log.Level, text: []const u8, depth: u32 };

    var buffers: [16][320]u8 = undefined;
    var lines: [16]Line = undefined;
    pub var count: usize = 0;

    pub fn reset() void {
        count = 0;
    }

    fn record(level: std.log.Level, comptime format: []const u8, args: anytype) void {
        if (count == lines.len) @panic("ecc log capture full");
        const text = std.fmt.bufPrint(&buffers[count], format, args) catch @panic("ecc log line too long");
        lines[count] = .{ .level = level, .text = text, .depth = @import("microzig").interrupt.depth };
        count += 1;
    }

    pub fn all() []const Line {
        return lines[0..count];
    }

    /// How many captured lines at `level` contain `needle`.
    pub fn matching(level: std.log.Level, needle: []const u8) usize {
        var n: usize = 0;
        for (all()) |l| n += @intFromBool(l.level == level and std.mem.indexOf(u8, l.text, needle) != null);
        return n;
    }
} else struct {};
