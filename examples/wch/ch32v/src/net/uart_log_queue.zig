const std = @import("std");

pub const Queue = struct {
    bytes: [512]u8 = undefined,
    head: usize = 0,
    len: usize = 0,
    dropped: u32 = 0,

    pub fn enqueue(self: *Queue, line: []const u8) void {
        if (line.len > self.bytes.len - self.len) {
            self.dropped +%= 1;
            return;
        }
        const tail = (self.head + self.len) % self.bytes.len;
        const first = @min(line.len, self.bytes.len - tail);
        @memcpy(self.bytes[tail..][0..first], line[0..first]);
        @memcpy(self.bytes[0 .. line.len - first], line[first..]);
        self.len += line.len;
    }

    /// Drop every queued byte.
    pub fn clear(self: *Queue) void {
        self.head = 0;
        self.len = 0;
    }

    pub fn drain(self: *Queue, uart: anytype) void {
        // At most one pass over the hardware TX capacity per byte. Return
        // to the Ethernet poll as soon as TXE clears or this budget expires.
        for (0..8) |_| {
            if (self.len == 0 or !uart.is_writeable()) return;
            uart.write_byte(self.bytes[self.head]);
            self.head = (self.head + 1) % self.bytes.len;
            self.len -= 1;
        }
    }
};

test "UART log drains only ready bytes and bounds each visit" {
    const UART = struct {
        out: [16]u8 = undefined,
        len: usize = 0,
        ready: usize = 0,

        fn is_writeable(self: *@This()) bool {
            return self.ready != 0;
        }

        fn write_byte(self: *@This(), byte: u8) void {
            self.out[self.len] = byte;
            self.len += 1;
            self.ready -= 1;
        }
    };
    var uart: UART = .{};
    var queue: Queue = .{ .head = 509 };
    queue.enqueue("0123456789");
    queue.drain(&uart);
    try std.testing.expectEqual(0, uart.len);
    uart.ready = 1;
    queue.drain(&uart);
    try std.testing.expectEqualStrings("0", uart.out[0..uart.len]);
    uart.ready = 16;
    queue.drain(&uart);
    try std.testing.expectEqualStrings("012345678", uart.out[0..uart.len]);
    queue.drain(&uart);
    try std.testing.expectEqualStrings("0123456789", uart.out[0..uart.len]);
}

test "UART log queue drops a whole line when capacity runs out" {
    var queue: Queue = .{};
    const chunk: [510]u8 = @splat('x');
    queue.enqueue(&chunk);
    queue.enqueue("lost");
    queue.enqueue("ok");
    try std.testing.expectEqual(1, queue.dropped);
    try std.testing.expectEqual(queue.bytes.len, queue.len);
    try std.testing.expectEqualStrings(&chunk, queue.bytes[0..510]);
    try std.testing.expectEqualStrings("ok", queue.bytes[510..]);
}
