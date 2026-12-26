//! The result lines of a self-test, kept to be printed again for a console that
//! opened late.
const std = @import("std");

pub fn Report(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        text: [capacity]u8 = undefined,
        len: usize = 0,
        dropped: u32 = 0,

        pub fn line(self: *Self, comptime fmt: []const u8, args: anytype) void {
            std.log.info(fmt, args);
            const written = std.fmt.bufPrint(self.text[self.len..], fmt ++ "\n", args) catch {
                self.dropped += 1;
                return;
            };
            self.len += written.len;
        }

        pub fn replay(self: *const Self, suite: []const u8) void {
            std.log.info("SELFTEST {s} REPEAT every result line follows again, dropped={d}", .{ suite, self.dropped });
            var lines = std.mem.tokenizeScalar(u8, self.text[0..self.len], '\n');
            while (lines.next()) |text| std.log.info("{s}", .{text});
        }
    };
}
