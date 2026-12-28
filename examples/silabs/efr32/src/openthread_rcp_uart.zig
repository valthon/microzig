const std = @import("std");
const Framing = @import("spinel_uart").Framing;

pub fn Link(comptime Serial: type) type {
    return struct {
        const Self = @This();
        uart: Serial = .{},

        framing: Framing = .{ .flags_due = 2 },
        bytes: [256]u8 = undefined,
        head: usize = 0,
        len: usize = 0,

        pub fn transport(self: *Self) @import("openthread").Rcp.Transport {
            return .{ .context = self, .always_open = true, .vtable = &.{
                .poll = poll,
                .receive = receive,
                .abort = abort,
                .send = send,
                .sent = sent,
                .dtr = dtr,
                .terminal = zero,
                .session = zero,
            } };
        }

        fn cast(ptr: *anyopaque) *Self {
            return @ptrCast(@alignCast(ptr));
        }

        fn poll(ptr: *anyopaque) void {
            cast(ptr).uart.poll();
        }

        pub fn receive(ptr: *anyopaque, buffer: []u8) usize {
            const self = cast(ptr);
            if (self.len == 0) {
                self.head = 0;
                self.len = self.uart.receive(&self.bytes) catch blk: {
                    self.framing.reset();
                    break :blk 0;
                };
            }
            return self.framing.receive(buffer, &self.bytes, &self.head, &self.len);
        }

        pub fn abort(ptr: *anyopaque) void {
            const self = cast(ptr);
            self.uart.abort();
            self.len = 0;
            self.framing.reset();
        }

        fn send(ptr: *anyopaque, bytes: []const u8) void {
            cast(ptr).uart.send(bytes);
        }

        fn sent(ptr: *anyopaque) bool {
            return cast(ptr).uart.sent();
        }

        fn dtr(_: *anyopaque) bool {
            return true;
        }
        fn zero(_: *anyopaque) u32 {
            return 0;
        }
    };
}

const Fake = struct {
    input: []const u8 = &.{},
    lost: bool = false,
    pending: []const u8 = &.{},

    fn receive(self: *Fake, buffer: []u8) error{Lost}!usize {
        if (self.lost) {
            self.lost = false;
            return error.Lost;
        }
        const n = @min(buffer.len, self.input.len);
        @memcpy(buffer[0..n], self.input[0..n]);
        self.input = self.input[n..];
        return n;
    }

    fn abort(self: *Fake) void {
        self.* = .{};
    }

    fn send(self: *Fake, bytes: []const u8) void {
        self.pending = bytes;
    }

    fn sent(self: *Fake) bool {
        self.pending = self.pending[@min(2048, self.pending.len)..];
        return self.pending.len == 0;
    }
};

const TestLink = Link(Fake);

test "start and loss separate a split frame from the next commands" {
    var link: TestLink = .{};
    var buf: [32]u8 = undefined;
    link.uart.input = "ab";
    try std.testing.expectEqualStrings("~~ab", buf[0..TestLink.receive(&link, &buf)]);
    link.uart.input = "c~de~f";
    try std.testing.expectEqualStrings("c~", buf[0..TestLink.receive(&link, &buf)]);
    try std.testing.expectEqual(0, link.uart.input.len);
    try std.testing.expectEqualStrings("de~", buf[0..TestLink.receive(&link, &buf)]);
    try std.testing.expectEqualStrings("f", buf[0..TestLink.receive(&link, &buf)]);
    link.uart.lost = true;
    link.uart.input = "g~";
    try std.testing.expectEqualStrings("~~", buf[0..TestLink.receive(&link, &buf)]);
    try std.testing.expectEqualStrings("g~", buf[0..TestLink.receive(&link, &buf)]);
}

test "abort drops buffered and unread input and releases TX" {
    var link: TestLink = .{};
    var buf: [32]u8 = undefined;
    link.uart.input = "reset~old~";
    _ = TestLink.receive(&link, &buf);
    link.uart.input = "stale~";
    TestLink.send(&link, "busy");
    TestLink.abort(&link);
    try std.testing.expectEqualStrings("~~", buf[0..TestLink.receive(&link, &buf)]);
    try std.testing.expectEqual(0, link.uart.input.len);
    try std.testing.expectEqual(0, link.uart.pending.len);
}

test "the UART borrows a whole 2049-byte chunk across two transfers" {
    var link: TestLink = .{};
    var chunk: [2049]u8 = @splat(1);
    TestLink.send(&link, &chunk);
    try std.testing.expect(link.uart.pending.ptr == &chunk);
    try std.testing.expect(!TestLink.sent(&link));
    try std.testing.expect(TestLink.sent(&link));
}

/// Feed a reset and the following command in one DMA read. More bytes
/// arrive in the UART while Spinel handles the reset.
pub const TestRx = struct {
    link: TestLink = .{},
    bytes: [32]u8 = undefined,
    fifo: []const u8,

    pub fn buffer(self: *TestRx, reset: []const u8, stale: []const u8) !void {
        @memcpy(self.bytes[0..reset.len], reset);
        @memcpy(self.bytes[reset.len..][0..stale.len], stale);
        self.link.uart.input = self.bytes[0 .. reset.len + stale.len];
    }

    pub fn receive(ptr: *anyopaque, bytes: []u8) usize {
        const self: *TestRx = @ptrCast(@alignCast(ptr));
        const n = TestLink.receive(&self.link, bytes);
        if (self.fifo.len != 0) {
            self.link.uart.input = self.fifo;
            self.fifo = &.{};
        }
        return n;
    }

    pub fn abort(ptr: *anyopaque) void {
        const self: *TestRx = @ptrCast(@alignCast(ptr));
        TestLink.abort(&self.link);
    }
};
