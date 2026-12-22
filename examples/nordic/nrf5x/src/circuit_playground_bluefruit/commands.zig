//! Command dispatch that cannot carry input from one USB session into the next.
const std = @import("std");

/// Frame `bytes` with `lines` and pass each line to `run`. When `run` reports
/// that the session ended, discard the rest of the batch and any partial line.
pub fn dispatch(
    lines: anytype,
    bytes: []const u8,
    context: anytype,
    comptime run: fn (@TypeOf(context), []const u8) error{Disconnected}!void,
) error{Disconnected}!void {
    errdefer lines.clear();
    for (bytes) |byte| {
        const line = lines.push(byte) orelse continue;
        try run(context, line);
    }
}

const TestLines = struct {
    buffer: [8]u8 = undefined,
    len: usize = 0,

    fn push(self: *TestLines, byte: u8) ?[]const u8 {
        if (byte == '\n') {
            defer self.len = 0;
            return self.buffer[0..self.len];
        }
        self.buffer[self.len] = byte;
        self.len += 1;
        return null;
    }

    fn clear(self: *TestLines) void {
        self.len = 0;
    }
};

const TestSession = struct {
    ran: usize = 0,
    disconnect_after: usize,

    fn run(self: *TestSession, line: []const u8) error{Disconnected}!void {
        std.testing.expectEqualStrings("read", line) catch @panic("wrong line");
        self.ran += 1;
        if (self.ran == self.disconnect_after) return error.Disconnected;
    }
};

test "commands batched behind a disconnect never run" {
    var lines: TestLines = .{};
    var session: TestSession = .{ .disconnect_after = 1 };
    try std.testing.expectError(error.Disconnected, dispatch(&lines, "read\nread\nre", &session, TestSession.run));
    try std.testing.expectEqual(1, session.ran);
    try std.testing.expectEqual(0, lines.len);
}

test "every command of a live session runs, and a partial line is kept" {
    var lines: TestLines = .{};
    var session: TestSession = .{ .disconnect_after = 0 };
    try dispatch(&lines, "read\nread\nre", &session, TestSession.run);
    try dispatch(&lines, "ad\n", &session, TestSession.run);
    try std.testing.expectEqual(3, session.ran);
}
