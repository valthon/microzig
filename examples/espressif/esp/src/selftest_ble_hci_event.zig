const std = @import("std");

/// Return the expected completion. The receiver keeps its event bytes alive
/// until the next read.
pub fn wait(receiver: anytype, deadline_us: u64, opcode: u16, return_len: u8) ![]const u8 {
    while (true) {
        const now = receiver.now_us();
        if (now >= deadline_us) return error.Timeout;
        const data = try receiver.next_event(@intCast((deadline_us - now + 999) / 1000));
        // A queue can return a packet after the task's timeout if one was
        // queued before it ran again. Enforce the absolute deadline here.
        if (receiver.now_us() >= deadline_us) return error.Timeout;
        if (try complete(data, opcode, return_len)) return data;
    }
}

fn complete(data: []const u8, opcode: u16, return_len: u8) !bool {
    if (data.len == 0) return error.InvalidEvent;
    if (data[0] == 0x10) return error.HardwareError;
    if (data.len < 2 or data.len != @as(usize, data[1]) + 2) return error.InvalidEvent;
    switch (data[0]) {
        0x0e => {
            if (data.len != @as(usize, return_len) + 5) return error.InvalidEvent;
            if (std.mem.readInt(u16, data[3..5], .little) != opcode) return error.UnexpectedOpcode;
            if (return_len != 0 and data[5] != 0) return error.CommandFailed;
            if (data[2] == 0) return error.NoCommandCredit;
            return true;
        },
        0x0f => {
            if (data.len != 6) return error.InvalidEvent;
            if (opcode == 0 or std.mem.readInt(u16, data[4..6], .little) != opcode)
                return error.UnexpectedOpcode;
            if (data[2] != 0) return error.CommandFailed;
            return false; // A successful status still needs a Command Complete.
        },
        else => return error.UnexpectedEvent,
    }
}

test "hardware error prevents accepting a later advertising probe completion" {
    const Fake = struct {
        const events: []const []const u8 = &.{
            &.{ 0x10, 1, 0x42 },
            &.{ 0x0e, 12, 1, 0x01, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        };
        reads: usize = 0,

        fn now_us(_: *@This()) u64 {
            return 0;
        }

        fn next_event(self: *@This(), _: u32) ![]const u8 {
            if (self.reads == events.len) return error.Timeout;
            defer self.reads += 1;
            return events[self.reads];
        }
    };
    var receiver: Fake = .{};
    try std.testing.expectError(error.HardwareError, wait(&receiver, 2000, 0x1001, 9));
    try std.testing.expectEqual(1, receiver.reads);
    try std.testing.expectEqualSlices(u8, Fake.events[1], try wait(&receiver, 2000, 0x1001, 9));
}

test "fractional waits round up and late completions fail readiness and commands" {
    const Fake = struct {
        time_us: u64 = 1000,
        opcode: u16,
        completion: [6]u8 = undefined,

        fn now_us(self: *@This()) u64 {
            return self.time_us;
        }

        fn next_event(self: *@This(), timeout_ms: u32) ![]const u8 {
            try std.testing.expectEqual(1, timeout_ms);
            self.time_us += 1001;
            self.completion = .{ 0x0e, if (self.opcode == 0) 3 else 4, 1, 0, 0, 0 };
            std.mem.writeInt(u16, self.completion[3..5], self.opcode, .little);
            return self.completion[0..if (self.opcode == 0) 5 else 6];
        }
    };
    for ([_]u16{ 0, 0x0c03 }) |opcode| {
        var receiver: Fake = .{ .opcode = opcode };
        try std.testing.expectError(error.Timeout, wait(&receiver, 1999, opcode, @intFromBool(opcode != 0)));
        try std.testing.expectEqual(2001, receiver.time_us);
    }
}

test "only expected command events are accepted" {
    try std.testing.expect(try complete(&.{ 0x0e, 3, 1, 0, 0 }, 0, 0));
    try std.testing.expect(!try complete(&.{ 0x0f, 4, 0, 0, 3, 0x0c }, 0x0c03, 1));
    try std.testing.expectError(error.CommandFailed, complete(&.{ 0x0f, 4, 1, 1, 3, 0x0c }, 0x0c03, 1));
    try std.testing.expectError(error.UnexpectedOpcode, complete(&.{ 0x0f, 4, 0, 1, 1, 0x10 }, 0x0c03, 1));
    try std.testing.expectError(error.UnexpectedOpcode, complete(&.{ 0x0e, 4, 1, 1, 0x10, 0 }, 0x0c03, 1));
    try std.testing.expectError(error.UnexpectedEvent, complete(&.{ 0x3e, 1, 2 }, 0x0c03, 1));
    try std.testing.expectError(error.NoCommandCredit, complete(&.{ 0x0e, 4, 0, 3, 0x0c, 0 }, 0x0c03, 1));
}
