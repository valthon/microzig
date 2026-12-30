//! Bounded USB console for the router-enabled measurement image.
const std = @import("std");

pub fn CommandLine(comptime thread: type, comptime Board: type) type {
    const root = @import("root");
    return struct {
        var line: [thread.cli.max_line_len + 1]u8 = undefined;
        var input: Input = .{};
        var previous_process_us: ?u64 = null;
        var longest_gap_us: u64 = 0;

        pub const out = struct {
            // Room for 64 longest status entries plus the counters and prompt.
            var buffer: [10 * 1024]u8 = undefined;
            var head: usize = 0;
            var len: usize = 0;

            pub fn write(bytes: []const u8) void {
                const cs = root.protect();
                defer cs.leave();
                const count = @min(bytes.len, buffer.len - len);
                const tail = (head + len) % buffer.len;
                const first = @min(count, buffer.len - tail);
                @memcpy(buffer[tail..][0..first], bytes[0..first]);
                @memcpy(buffer[0 .. count - first], bytes[first..count]);
                len += count;
            }

            pub const reply = write;

            pub fn print(comptime spec: []const u8, args: anytype) void {
                var text: [256]u8 = undefined;
                write(std.fmt.bufPrint(&text, spec, args) catch "(line too long)\r\n");
            }

            pub fn send() void {
                const cs = root.protect();
                defer cs.leave();
                const count = Board.write(buffer[head..][0..@min(len, buffer.len - head)]);
                head = (head + count) % buffer.len;
                len -= count;
                Board.flush();
            }

            fn pending() bool {
                const cs = root.protect();
                defer cs.leave();
                return len != 0;
            }
        };

        pub fn step() void {
            const now = Board.now_us();
            if (previous_process_us) |then| longest_gap_us = @max(longest_gap_us, now - then);
            previous_process_us = now;
            out.send();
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
