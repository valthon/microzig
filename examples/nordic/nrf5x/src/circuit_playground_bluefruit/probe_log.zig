//! The last lines that the hardware probe printed, for when USB lost them.
const std = @import("std");

/// Keeps whole lines. The oldest make room for new ones.
pub fn Log(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        // Not undefined, so that a debug build does not store it in flash.
        buffer: [capacity]u8 = @splat(0),
        /// Where the oldest byte is.
        start: usize = 0,
        len: usize = 0,
        /// Lines that made room.
        overwritten: u32 = 0,

        /// `line` ends with a line feed and has no other.
        pub fn add(self: *Self, line: []const u8) void {
            std.debug.assert(line.len <= capacity and line[line.len - 1] == '\n');
            while (capacity - self.len < line.len) self.drop_line();
            for (line) |byte| {
                self.buffer[(self.start + self.len) % capacity] = byte;
                self.len += 1;
            }
        }

        fn drop_line(self: *Self) void {
            while (true) {
                const byte = self.buffer[self.start];
                self.start = (self.start + 1) % capacity;
                self.len -= 1;
                if (byte == '\n') break;
            }
            self.overwritten += 1;
        }

        /// The text in order, in two parts because it can wrap.
        pub fn parts(self: *const Self) [2][]const u8 {
            const first = @min(self.len, capacity - self.start);
            return .{ self.buffer[self.start..][0..first], self.buffer[0 .. self.len - first] };
        }
    };
}

fn expect_text(expected: []const u8, log: anytype) !void {
    var text: [64]u8 = undefined;
    const parts = log.parts();
    try std.testing.expectEqualStrings(expected, try std.mem.print(&text, "{s}{s}", .{ parts[0], parts[1] }));
}

test "lines come back in order" {
    var log: Log(16) = .{};
    try expect_text("", &log);
    log.add("one\r\n");
    log.add("two\r\n");
    try expect_text("one\r\ntwo\r\n", &log);
    try std.testing.expectEqual(0, log.overwritten);
}

test "a full log gives up its oldest lines, whole and counted" {
    var log: Log(16) = .{};
    log.add("one\r\n");
    log.add("two\r\n");
    log.add("three\r\n");
    try expect_text("two\r\nthree\r\n", &log);
    try std.testing.expectEqual(1, log.overwritten);
    log.add("sixteen bytes.\r\n");
    try expect_text("sixteen bytes.\r\n", &log);
    try std.testing.expectEqual(3, log.overwritten);
    for (0..10) |_| log.add("a\n");
    try expect_text("a\na\na\na\na\na\na\na\n", &log);
    try std.testing.expectEqual(6, log.overwritten);
}
