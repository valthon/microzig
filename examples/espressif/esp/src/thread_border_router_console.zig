//! Bounded USB console for the router-enabled measurement image.
const std = @import("std");

pub fn CommandLine(comptime thread: type, comptime Board: type) type {
    const root = @import("root");
    return struct {
        var line: [thread.cli.max_line_len + 1]u8 = undefined;
        var input: Input = .{};
        var previous_process_us: ?u64 = null;
        var longest_gap_us: u64 = 0;

        // The status holds a lock while it prints, so it has to fit: 24 routes, the counters and the prompt.
        pub const out = Output(6 * 1024, root.protect, Board);

        pub fn step() void {
            const now = Board.now_us();
            if (previous_process_us) |then| longest_gap_us = @max(longest_gap_us, now - then);
            previous_process_us = now;
            out.begin(now);
            if (root.router_tick(!out.pending() and Board.drained())) return;
            // Let the previous response drain before accepting a new command.
            if (out.pending()) return;
            for (0..64) |_| {
                var byte: [1]u8 = undefined;
                if (Board.read(&byte) == 0) return;
                switch (input.feed(&line, byte[0])) {
                    .more => continue,
                    .too_long => out.write("Error 7: InvalidArgs\r\n> "),
                    .line => |text| dispatch(text),
                }
                return;
            }
        }

        fn dispatch(text: [:0]u8) void {
            if (text.len == 0) return out.write("> ");
            if (std.mem.eql(u8, text, "stats")) {
                root.router_stats();
                out.print("longest process gap: {d} us\r\nDone\r\n> ", .{longest_gap_us});
                longest_gap_us = 0;
            } else if (!root.router_command(text)) {
                thread.cli.input_line(text);
            }
        }
    };
}

/// A ring of `size` bytes in front of the board's serial port.
fn Output(comptime size: usize, comptime protect: anytype, comptime Board: type) type {
    return struct {
        /// What the replies of one pass may wait for the host: half of the longest
        /// gap that the router may leave between two `process` calls.
        const patience_us = 50_000;

        var buffer: [size]u8 = undefined;
        var head: usize = 0;
        var len: usize = 0;
        var deadline_us: u64 = 0;

        /// Never waits. Drops what does not fit.
        pub fn write(bytes: []const u8) void {
            _ = append(bytes);
        }

        fn begin(now_us: u64) void {
            deadline_us = now_us + patience_us;
            _ = send();
        }

        /// The reply to a command. A full ring drains to the host first. What still
        /// does not fit when the pass has waited enough is dropped: nobody reads it.
        pub fn reply(bytes: []const u8) void {
            var rest = bytes[append(bytes)..];
            while (rest.len != 0 and Board.now_us() < deadline_us) {
                if (send() != 0) rest = rest[append(rest)..];
            }
        }

        fn append(bytes: []const u8) usize {
            const cs = protect();
            defer cs.leave();
            const count = @min(bytes.len, buffer.len - len);
            const tail = (head + len) % buffer.len;
            const first = @min(count, buffer.len - tail);
            @memcpy(buffer[tail..][0..first], bytes[0..first]);
            @memcpy(buffer[0 .. count - first], bytes[first..count]);
            len += count;
            return count;
        }

        pub fn print(comptime spec: []const u8, args: anytype) void {
            var text: [256]u8 = undefined;
            write(std.fmt.bufPrint(&text, spec, args) catch "(line too long)\r\n");
        }

        pub fn send() usize {
            const cs = protect();
            defer cs.leave();
            const count = Board.write(buffer[head..][0..@min(len, buffer.len - head)]);
            head = (head + count) % buffer.len;
            len -= count;
            Board.flush();
            return count;
        }

        fn pending() bool {
            const cs = protect();
            defer cs.leave();
            return len != 0;
        }
    };
}

const Input = struct {
    len: usize = 0,
    overflow: bool = false,
    after_cr: bool = false,

    fn feed(self: *Input, line: []u8, byte: u8) union(enum) { more, too_long, line: [:0]u8 } {
        const crlf = self.after_cr and byte == '\n';
        self.after_cr = byte == '\r';
        if (crlf) return .more;
        if (byte == '\r' or byte == '\n') {
            defer {
                self.len = 0;
                self.overflow = false;
            }
            if (self.overflow) return .too_long;
            line[self.len] = 0;
            return .{ .line = line[0..self.len :0] };
        }
        if (self.len == line.len - 1) {
            self.overflow = true;
            return .more;
        }
        line[self.len] = byte;
        self.len += 1;
        return .more;
    }
};

test "scripted console accepts CRLF once and discards an overlong command" {
    var bytes: [4]u8 = undefined;
    var input: Input = .{};
    const expect = std.testing.expect;
    try expect(input.feed(&bytes, 'a') == .more);
    try std.testing.expectEqualStrings("a", input.feed(&bytes, '\r').line);
    try expect(input.feed(&bytes, '\n') == .more);
    for ("long") |byte| try expect(input.feed(&bytes, byte) == .more);
    try expect(input.feed(&bytes, '\n') == .too_long);
    try expect(input.feed(&bytes, 'a') == .more);
    try std.testing.expectEqualStrings("a", input.feed(&bytes, '\n').line);
}

const TestHost = struct {
    var now: u64 = 0;
    var reads = true;
    var packet_us: u64 = 0;
    var next_us: u64 = 0;
    var received: [16 * 1024]u8 = undefined;
    var count: usize = 0;

    const Unprotected = struct {
        fn leave(_: Unprotected) void {}
    };

    fn protect() Unprotected {
        return .{};
    }

    fn now_us() u64 {
        now += 10;
        return now;
    }

    fn write(bytes: []const u8) usize {
        if (!reads or now < next_us) return 0;
        next_us = now + packet_us;
        const packet = bytes[0..@min(bytes.len, 64)];
        @memcpy(received[count..][0..packet.len], packet);
        count += packet.len;
        return packet.len;
    }

    fn flush() void {}
};

fn test_listing(comptime out: type) void {
    out.begin(TestHost.now);
    var service: [718]u8 = undefined;
    for (0..10) |number| {
        @memset(&service, '0' + @as(u8, @intCast(number)));
        out.reply(&service);
    }
    out.reply("Done\r\n> ");
}

test "a reply longer than the ring arrives whole" {
    const out = Output(6 * 1024, TestHost.protect, TestHost);
    TestHost.reads = true;
    TestHost.packet_us = 1000;
    TestHost.count = 0;
    test_listing(out);
    while (out.pending()) out.begin(TestHost.now_us());
    const text = TestHost.received[0..TestHost.count];
    try std.testing.expectEqual(10 * 718 + 8, text.len);
    for (0..10) |number| try std.testing.expect(std.mem.allEqual(u8, text[number * 718 ..][0..718], '0' + @as(u8, @intCast(number))));
    try std.testing.expect(std.mem.endsWith(u8, text, "Done\r\n> "));
}

test "a slow or absent host holds a pass up for a bounded time" {
    const out = Output(1024, TestHost.protect, TestHost);
    for ([_]bool{ true, false }) |reads| {
        TestHost.reads = reads;
        TestHost.packet_us = 8000;
        const start = TestHost.now;
        test_listing(out);
        try std.testing.expect(TestHost.now - start < 51_000);
        TestHost.reads = true;
        while (out.pending()) out.begin(TestHost.now_us());
        TestHost.count = 0;
        out.reply("Done\r\n> ");
        while (out.pending()) out.begin(TestHost.now_us());
        try std.testing.expectEqualStrings("Done\r\n> ", TestHost.received[0..TestHost.count]);
    }
}
