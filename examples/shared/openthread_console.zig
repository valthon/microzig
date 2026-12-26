//! The serial side of the OpenThread command-line examples: line editing, the commands the examples
//! add to OpenThread's, output that never holds up the radio, and the main loop's timing.
const std = @import("std");
const Lines = @import("lines").Lines;

/// `openthread` is the module, and `Board` is the example's serial port and clock:
///
/// - `connection() ?u32` or `?u64` services the port. It returns a number that changes whenever the
///   host's terminal does, when it connects again or opens the port anew, or null while the port
///   has no connection to a host at all. A port that is connected before a terminal opens it returns
///   a number then too, so that a host that sends without opening one is answered.
/// - `read(buffer: []u8) usize` and `write(bytes: []const u8) usize` move what fits, without waiting.
/// - `flush() void` sends what `write` took, if the port still holds it. It follows every write.
/// - `run_command(command: []const u8) bool` runs a command of the board. It returns false for any
///   other text.
/// - `now_us() u64` is the time since boot.
///
/// The state is in container variables, because OpenThread's command line writes through a bare
/// function pointer.
pub fn CommandLine(comptime openthread: type, comptime Board: type) type {
    return struct {
        var lines: Lines = .{};
        var line: [openthread.cli.max_line_len + 1]u8 = undefined;
        var logged_faults: u32 = 0;
        var longest_process_us: u64 = 0;
        var longest_command_us: u64 = 0;

        comptime {
            // A line cut at the end of the buffer must be too long for OpenThread.
            std.debug.assert(Lines.capacity > openthread.cli.max_line_len);
        }

        /// Text waiting for the host, so that one that does not read never holds up the radio. Text
        /// that does not fit is dropped.
        pub const out = struct {
            var buffer: [16 * 1024]u8 = undefined;
            var head: usize = 0;
            var len: usize = 0;

            pub fn write(text: []const u8) void {
                for (text[0..@min(text.len, buffer.len - len)]) |byte| {
                    buffer[(head + len) % buffer.len] = byte;
                    len += 1;
                }
            }

            pub fn print(comptime format: []const u8, args: anytype) void {
                var text: [512]u8 = undefined;
                write(std.fmt.bufPrint(&text, format, args) catch "(line too long)\r\n");
            }

            /// Pass what fits to the port. Requires a connection.
            pub fn send() void {
                const n = Board.write(buffer[head..@min(head + len, buffer.len)]);
                head = (head + n) % buffer.len;
                len -= n;
                Board.flush();
            }
        };

        /// One pass of the main loop, after `openthread.cli.init(node.instance, out.write)`.
        pub fn step(node: anytype) void {
            const start = Board.now_us();
            node.process();
            const processed = Board.now_us();
            if (node.adapter.fault_total() != logged_faults) log_faults(&node.adapter);
            if (read_command()) |command| run_command(node, command);
            longest_process_us = @max(longest_process_us, processed - start);
            longest_command_us = @max(longest_command_us, Board.now_us() - processed);
        }

        /// The command is borrowed until the next call. The board's own commands run here.
        pub fn read_command() ?[]const u8 {
            const connection: ?u64 = if (Board.connection()) |number| number else null;
            lines.sync(connection);
            if (connection == null) return null;
            defer out.send();

            for (0..64) |_| {
                var byte: [1]u8 = undefined;
                if (Board.read(&byte) == 0) break;
                switch (byte[0]) {
                    0x08, 0x7f => {
                        if (lines.len != 0) {
                            lines.len -= 1;
                            out.write("\x08 \x08");
                        }
                        continue;
                    },
                    '\r' => out.write("\r\n"),
                    '\n' => if (lines.len != 0) out.write("\r\n"),
                    else => {
                        // Not echoed either, so that the host shows what the buffer holds.
                        if (lines.len == Lines.capacity) continue;
                        out.write(&byte);
                    },
                }
                const pushed = lines.push(byte[0]) orelse continue;
                // One that fills the buffer may have lost its end. Keep its blanks, so that it is refused.
                const command = if (pushed.len == Lines.capacity) pushed else std.mem.trim(u8, pushed, " \t");
                if (Board.run_command(command)) return null;
                return command;
            }
            return null;
        }

        /// Print the driver's faults, for the main loop and the `fatal` hook. A logger may wait for the
        /// host; `out` does not, and the radio is live here.
        pub fn log_faults(adapter: anytype) void {
            logged_faults = adapter.fault_total();
            out.print("\r\nradio faults: {f}\r\n", .{fault_list(adapter)});
        }

        fn run_command(node: anytype, command: []const u8) void {
            if (command.len >= line.len) return out.write("Error: the line is too long\r\n> ");
            if (std.mem.eql(u8, command, "stats")) return print_stats(&node.adapter);
            @memcpy(line[0..command.len], command);
            line[command.len] = 0;
            openthread.cli.input_line(line[0..command.len :0]);
        }

        fn print_stats(adapter: anytype) void {
            out.print("radio faults: {f}\r\nlongest process: {d} us\r\nlongest command: {d} us\r\nDone\r\n> ", .{
                fault_list(adapter), longest_process_us, longest_command_us,
            });
            longest_process_us = 0;
            longest_command_us = 0;
        }
    };
}

fn fault_list(adapter: anytype) FaultList(@TypeOf(adapter)) {
    return .{ .adapter = adapter };
}

/// Formats as `0`, or as the total and the count of each reason: `3 (radio_reset 2, clock_stalled 1)`.
fn FaultList(comptime AdapterPointer: type) type {
    return struct {
        adapter: AdapterPointer,

        pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("{d}", .{self.adapter.fault_total()});
            var separator: []const u8 = " (";
            var faults = self.adapter.faults;
            var reasons = faults.iterator();
            while (reasons.next()) |reason| {
                if (reason.value.* == 0) continue;
                try writer.print("{s}{t} {d}", .{ separator, reason.key, reason.value.* });
                separator = ", ";
            }
            if (separator[0] == ',') try writer.writeByte(')');
        }
    };
}

const Fake = struct {
    var connected: ?u32 = 1;
    var input: []const u8 = "";
    var room: usize = 0;
    var output: std.ArrayList(u8) = .empty;
    var flushes: usize = 0;
    var clock_us: u64 = 0;
    var board_commands: usize = 0;
    var command: std.ArrayList(u8) = .empty;

    const module = struct {
        const cli = struct {
            const max_line_len = 15;

            fn input_line(text: [:0]u8) void {
                command.clearRetainingCapacity();
                command.appendSlice(std.testing.allocator, text) catch @panic("out of memory");
                clock_us += 70;
            }
        };
    };

    fn connection() ?u32 {
        return connected;
    }

    fn read(buffer: []u8) usize {
        const n = @min(buffer.len, input.len);
        @memcpy(buffer[0..n], input[0..n]);
        input = input[n..];
        return n;
    }

    fn write(bytes: []const u8) usize {
        const n = @min(bytes.len, room);
        output.appendSlice(std.testing.allocator, bytes[0..n]) catch @panic("out of memory");
        room -= n;
        return n;
    }

    fn flush() void {
        flushes += 1;
    }

    fn run_command(text: []const u8) bool {
        if (!std.mem.eql(u8, text, "board")) return false;
        board_commands += 1;
        return true;
    }

    fn now_us() u64 {
        return clock_us;
    }

    const Node = struct {
        const Reason = enum { radio_reset, radio_timeout, clock_stalled };
        const Adapter = struct {
            faults: std.EnumArray(Reason, u32) = .initFill(0),

            fn fault_total(self: *const Adapter) u32 {
                var total: u32 = 0;
                for (self.faults.values) |count| total += count;
                return total;
            }
        };
        adapter: Adapter = .{},

        fn process(_: *Node) void {
            clock_us += 40;
        }
    };

    /// Empty the port and return what it received.
    fn drain(cli: type) []const u8 {
        output.clearRetainingCapacity();
        room = std.math.maxInt(usize);
        cli.out.send();
        room = 0;
        return output.items;
    }

    fn deinit() void {
        output.clearAndFree(std.testing.allocator);
        command.clearAndFree(std.testing.allocator);
    }
};

test "commands are echoed, edited and passed on, and output waits for the host" {
    defer Fake.deinit();
    const cli = CommandLine(Fake.module, Fake);
    var node: Fake.Node = .{};
    Fake.input = "stax\x7fte \r\nboard\rthis line is too long\r";
    cli.step(&node);
    try std.testing.expectEqualStrings("state", Fake.command.items);
    try std.testing.expectEqual(0, Fake.output.items.len);
    cli.step(&node);
    try std.testing.expectEqual(1, Fake.board_commands);
    cli.step(&node);
    try std.testing.expectEqualStrings("state", Fake.command.items);
    try std.testing.expectEqualStrings(
        "stax\x08 \x08te \r\nboard\r\nthis line is too long\r\nError: the line is too long\r\n> ",
        Fake.drain(cli),
    );
    try std.testing.expect(Fake.flushes != 0);
}

test "a line that fills the buffer is refused, or runs once it is shortened" {
    defer Fake.deinit();
    const cli = CommandLine(Fake.module, struct {
        pub const connection = Fake.connection;
        pub const read = Fake.read;
        pub const write = Fake.write;
        pub const flush = Fake.flush;
        pub const run_command = Fake.run_command;
        pub const now_us = Fake.now_us;
    });
    var node: Fake.Node = .{};
    const kept = "state" ++ @as([Lines.capacity - 5]u8, @splat('x'));
    const refused = "\r\nError: the line is too long\r\n> ";

    Fake.input = kept ++ "yz\r";
    while (Fake.input.len != 0) cli.step(&node);
    try std.testing.expectEqualStrings("", Fake.command.items);
    try std.testing.expectEqualStrings(kept ++ refused, Fake.drain(cli));

    // The host shows what the buffer holds, so erasing the shown x leaves the command.
    Fake.input = kept ++ "yz" ++ @as([Lines.capacity - 5]u8, @splat(0x7f)) ++ "\r";
    while (Fake.input.len != 0) cli.step(&node);
    try std.testing.expectEqualStrings("state", Fake.command.items);

    // Its blanks would trim to a command that lost its end.
    Fake.input = "ping" ++ @as([Lines.capacity - 4]u8, @splat(' ')) ++ "yz\r";
    while (Fake.input.len != 0) cli.step(&node);
    try std.testing.expectEqualStrings("state", Fake.command.items);
}

test "a partial command does not outlive its connection" {
    defer Fake.deinit();
    const cli = CommandLine(Fake.module, struct {
        pub const connection = Fake.connection;
        pub const read = Fake.read;
        pub const write = Fake.write;
        pub const flush = Fake.flush;
        pub const run_command = Fake.run_command;
        pub const now_us = Fake.now_us;
    });
    var node: Fake.Node = .{};
    defer Fake.connected = 1;
    Fake.input = "sta";
    cli.step(&node);
    Fake.connected = 2;
    Fake.input = "ch";
    cli.step(&node);
    Fake.connected = null;
    cli.step(&node);
    Fake.connected = 2;
    Fake.input = "ping\n";
    cli.step(&node);
    try std.testing.expectEqualStrings("ping", Fake.command.items);
}

test "stats report the faults by reason and the longest pass" {
    defer Fake.deinit();
    const cli = CommandLine(Fake.module, struct {
        pub const connection = Fake.connection;
        pub const read = Fake.read;
        pub const write = Fake.write;
        pub const flush = Fake.flush;
        pub const run_command = Fake.run_command;
        pub const now_us = Fake.now_us;
    });
    var node: Fake.Node = .{};
    Fake.input = "state\r";
    cli.step(&node);
    Fake.input = "stats\r";
    cli.step(&node);
    try std.testing.expectEqualStrings(
        "state\r\nstats\r\nradio faults: 0\r\nlongest process: 40 us\r\nlongest command: 70 us\r\nDone\r\n> ",
        Fake.drain(cli),
    );

    node.adapter.faults.set(.radio_reset, 2);
    node.adapter.faults.set(.clock_stalled, 1);
    var text: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "3 (radio_reset 2, clock_stalled 1)",
        try std.fmt.bufPrint(&text, "{f}", .{fault_list(&node.adapter)}),
    );
}

test "a new fault is printed once, and waits for the host" {
    defer Fake.deinit();
    const cli = CommandLine(Fake.module, struct {
        pub const connection = Fake.connection;
        pub const read = Fake.read;
        pub const write = Fake.write;
        pub const flush = Fake.flush;
        pub const run_command = Fake.run_command;
        pub const now_us = Fake.now_us;
    });
    var node: Fake.Node = .{};
    cli.step(&node);
    node.adapter.faults.set(.radio_timeout, 1);
    cli.step(&node);
    cli.step(&node);
    try std.testing.expectEqual(0, Fake.output.items.len);
    try std.testing.expectEqualStrings("\r\nradio faults: 1 (radio_timeout 1)\r\n", Fake.drain(cli));
}

test "output past the buffer is dropped and what is held keeps its order" {
    defer Fake.deinit();
    const cli = CommandLine(Fake.module, struct {
        pub const write = Fake.write;
        pub const flush = Fake.flush;
    });
    cli.out.write("head");
    try std.testing.expectEqualStrings("head", Fake.drain(cli));
    for (0..16 * 1024 / 8) |_| cli.out.write("01234567");
    cli.out.write("lost");
    const first = Fake.drain(cli).len;
    const rest = Fake.drain(cli);
    try std.testing.expectEqual(16 * 1024, first + rest.len);
    try std.testing.expectEqualStrings("4567", rest);
}
