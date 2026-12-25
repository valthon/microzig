//! The serial side of the OpenThread command-line examples: line editing, the commands the examples
//! add to OpenThread's, output that never holds up the radio, and the main loop's timing.
const std = @import("std");
const Lines = @import("lines").Lines;

/// The longest line `report_header` writes, less the length of the suite's name.
pub const report_header_max = "SELFTEST  REPORT bytes=4294967295 crc32=00000000\r\n".len;

/// The line before a self-test image's repeated report: the report's length and CRC-32
/// (ISO-HDLC, as `zlib.crc32`), so that a host that opened the port late or lost bytes can tell
/// a whole copy from a spliced one.
pub fn report_header(buffer: []u8, comptime suite: []const u8, report: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "SELFTEST " ++ suite ++ " REPORT bytes={d} crc32={x:0>8}\r\n", .{
        report.len, std.hash.Crc32.hash(report),
    }) catch unreachable;
}

/// `openthread` is the module, and `Board` is the example's serial port and clock:
///
/// - `connection() ?u32` or `?u64` services the port. It returns a number that changes whenever the
///   host's terminal does, when it connects again or opens the port anew, or null while the port
///   has no connection to a host at all. A port that is connected before a terminal opens it returns
///   a number then too, so that a host that sends without opening one is answered.
/// - `awaiting_terminal() bool`, optional, is true while no terminal has opened the connection yet
///   and the first one to open it will start a new connection number. Text for that first terminal
///   is held meanwhile, rather than handed to a port that would drop it when the number changes.
///   It changes only in `connection`. Without it, a port never awaits a terminal.
/// - `read(buffer: []u8) usize` and `write(bytes: []const u8) usize` move what fits, without waiting.
/// - `flush() void` sends what `write` took, if the port still holds it. It follows every write.
/// - `run_command(command: []const u8) bool` runs a command of the board. It returns false for any
///   other text.
/// - `now_us() u64` is the time since boot.
/// - `output_len: comptime_int`, optional, is the size of the output buffer in bytes.
///
/// The state is in container variables, because OpenThread's command line writes through a bare
/// function pointer.
pub fn CommandLine(comptime openthread: type, comptime Board: type) type {
    return struct {
        var lines: Lines = .{};
        var line: [openthread.cli.max_line_len + 1]u8 = undefined;
        /// The last byte read was a CR, so that a LF after it ends no second line.
        var after_cr = false;
        var logged_faults: u32 = 0;
        var longest_process_us: u64 = 0;
        var longest_command_us: u64 = 0;

        comptime {
            // A line cut at the end of the buffer must be too long for OpenThread.
            std.debug.assert(Lines.capacity > openthread.cli.max_line_len);
        }

        /// Text waiting for the host, so that one that does not read never holds up the radio. Text
        /// that does not fit is dropped.
        ///
        /// Text belongs to one connection, as `Board.connection()` numbers it, and a change of
        /// connection drops the text queued for the old one. OpenThread's CLI gives its output no
        /// command identity and has no way to cancel a pending command, so `out` attributes it. The
        /// interpreter runs one command at a time: from the line it accepts until the result line,
        /// line ending and prompt that `Interpreter::OutputResult` writes, and it ignores lines sent
        /// in between (src/cli/cli.cpp, `Interpreter::ProcessLine`). All output in that span is the
        /// command's, and goes only to the connection that sent it. Output outside a command, such
        /// as a log line, goes to the connection current when it is produced. Text produced while
        /// there is no connection at all, or while the connection awaits its first terminal, waits
        /// for the first one. A host that sends on a connection awaiting a terminal is that first one.
        pub const out = struct {
            pub const capacity = if (@hasDecl(Board, "output_len")) Board.output_len else 16 * 1024;
            var buffer: [capacity]u8 = undefined;
            var head: usize = 0;
            var len: usize = 0;
            /// The connection the queued text belongs to. Null while the text waits for a first one.
            var owner: ?u64 = null;
            /// The connection at the last `sync`.
            var current: ?u64 = null;
            /// The current connection awaits its first terminal (`Board.awaiting_terminal`), and its
            /// host has sent nothing.
            var awaiting = false;
            /// The connection a host sent on while it awaited a terminal.
            var heard: ?u64 = null;
            /// The connection that sent the command the interpreter is running.
            var command: ?u64 = null;
            /// How far the output has gone through the end of that command.
            var ending: enum { none, result, line_end } = .none;

            /// Call after every poll of the port with its connection.
            pub fn sync(connection: ?u64) void {
                awaiting = connection != null and !same(heard, connection) and
                    @hasDecl(Board, "awaiting_terminal") and Board.awaiting_terminal();
                if (same(current, connection)) return;
                current = connection;
                if (owner != null) {
                    owner = null;
                    head = 0;
                    len = 0;
                }
            }

            /// Call when the host sends on the current connection: one that awaited a terminal now has
            /// its first, and the text held for it goes there.
            pub fn hear() void {
                if (!awaiting) return;
                awaiting = false;
                heard = current;
            }

            /// Call before giving the interpreter a nonempty line. A line given while a command is
            /// pending is ignored by the interpreter, and leaves the output with that command.
            pub fn dispatch() void {
                if (command != null) return;
                command = current;
                ending = .none;
            }

            /// Text of this application, for the current connection, or the first terminal while it
            /// awaits one.
            pub fn write(text: []const u8) void {
                if (owner == null and !awaiting) owner = current;
                for (text[0..@min(text.len, buffer.len - len)]) |byte| {
                    buffer[(head + len) % buffer.len] = byte;
                    len += 1;
                }
            }

            /// One piece of the interpreter's output: the callback for `openthread.cli.init`.
            pub fn reply(text: []const u8) void {
                const sender = command orelse return write(text);
                if (same(sender, current)) write(text);
                // `OutputLine` writes the result and the line ending separately, then the prompt.
                ending = switch (ending) {
                    .none => if (std.mem.eql(u8, text, "Done") or std.mem.startsWith(u8, text, "Error ")) .result else .none,
                    .result => if (std.mem.eql(u8, text, "\r\n")) .line_end else .none,
                    .line_end => if (std.mem.eql(u8, text, "> ")) {
                        command = null;
                        return;
                    } else .none,
                };
            }

            /// Hold all of `text` or none of it: false, with nothing held, when it does not fit.
            pub fn write_whole(text: []const u8) bool {
                if (text.len > buffer.len - len) return false;
                write(text);
                return true;
            }

            pub fn print(comptime format: []const u8, args: anytype) void {
                var text: [512]u8 = undefined;
                write(std.fmt.bufPrint(&text, format, args) catch "(line too long)\r\n");
            }

            /// Drop what is held, for a host whose session ended.
            pub fn clear() void {
                head = 0;
                len = 0;
                owner = null;
            }

            /// The bytes held for the host.
            pub fn pending() usize {
                return len;
            }

            /// The bytes held for the host, oldest first, in at most two parts, for a caller that
            /// delivers them itself and then calls `clear`. Borrowed until the next write or send.
            pub fn held() [2][]const u8 {
                const first = buffer[head..@min(head + len, buffer.len)];
                return .{ first, buffer[0 .. len - first.len] };
            }

            /// Pass what fits to the port. Requires a connection. Holds the text while the connection
            /// awaits its first terminal.
            pub fn send() void {
                if (awaiting) return;
                if (len != 0 and owner == null) owner = current;
                const n = Board.write(buffer[head..@min(head + len, buffer.len)]);
                head = (head + n) % buffer.len;
                len -= n;
                Board.flush();
            }
        };

        /// One pass of the main loop, after `openthread.cli.init(node.instance, out.reply)`.
        pub fn step(node: anytype) void {
            const start = Board.now_us();
            node.process();
            const processed = Board.now_us();
            if (node.adapter.fault_total() != logged_faults) log_faults(&node.adapter);
            if (read_command()) |command| run_command(node, command);
            longest_process_us = @max(longest_process_us, processed - start);
            longest_command_us = @max(longest_command_us, Board.now_us() - processed);
        }

        /// Drop a partial command when the serial driver reports lost input.
        pub fn discard_input() void {
            lines.clear();
        }

        /// The command is borrowed until the next call. The board's own commands run here.
        pub fn read_command() ?[]const u8 {
            const connection: ?u64 = if (Board.connection()) |number| number else null;
            if (!same(lines.connection, connection)) after_cr = false;
            lines.sync(connection);
            out.sync(connection);
            if (connection == null) return null;
            defer out.send();

            for (0..64) |_| {
                var byte: [1]u8 = undefined;
                if (Board.read(&byte) == 0) break;
                out.hear();
                const crlf = after_cr and byte[0] == '\n';
                after_cr = byte[0] == '\r';
                switch (byte[0]) {
                    0x08, 0x7f => {
                        if (lines.len != 0) {
                            lines.len -= 1;
                            out.write("\x08 \x08");
                        }
                        continue;
                    },
                    '\r', '\n' => {
                        // The CR of a CRLF ended the line already.
                        if (crlf) continue;
                        out.write("\r\n");
                    },
                    else => {
                        // Not echoed either, so that the host shows what the buffer holds.
                        if (lines.len == Lines.capacity) continue;
                        out.write(&byte);
                    },
                }
                // Nothing is pushed past the buffer, so a line end that returns no line ends an
                // empty one.
                const pushed = lines.push(byte[0]) orelse "";
                if (byte[0] != '\r' and byte[0] != '\n') continue;
                // One that fills the buffer may have lost its end. Keep its blanks, so that it is refused.
                const command = if (pushed.len == Lines.capacity) pushed else std.mem.trim(u8, pushed, " \t");
                // An empty line is answered here with a prompt, and is not dispatched: the interpreter
                // answers one with a prompt alone and no result line, which `out` would not see end.
                if (command.len == 0) {
                    out.write("> ");
                    continue;
                }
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
            out.dispatch();
            @memcpy(line[0..command.len], command);
            line[command.len] = 0;
            openthread.cli.input_line(line[0..command.len :0]);
        }

        /// The `stats` reply, for a board that prints its own figures first.
        pub fn print_stats(adapter: anytype) void {
            out.print("radio faults: {f}\r\nlongest process: {d} us\r\nlongest command: {d} us\r\nDone\r\n> ", .{
                fault_list(adapter), longest_process_us, longest_command_us,
            });
            longest_process_us = 0;
            longest_command_us = 0;
        }
    };
}

fn same(a: ?u64, b: ?u64) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return x == y;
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

test "a report header carries the report's length and CRC-32" {
    var buffer: [report_header_max + "ecc_kat".len]u8 = undefined;
    try std.testing.expectEqualStrings(
        "SELFTEST ecc_kat REPORT bytes=9 crc32=cbf43926\r\n",
        report_header(&buffer, "ecc_kat", "123456789"),
    );
}

test "a whole write holds all of its text or none" {
    const cli = CommandLine(Fake.module, struct {
        pub const connection = Fake.connection;
        pub const read = Fake.read;
        pub const write = Fake.write;
        pub const flush = Fake.flush;
        pub const run_command = Fake.run_command;
        pub const now_us = Fake.now_us;
    });
    cli.out.clear();
    defer cli.out.clear();
    const filler: [cli.out.capacity - 4]u8 = @splat('x');
    try std.testing.expect(cli.out.write_whole(&filler));
    try std.testing.expect(!cli.out.write_whole("12345"));
    try std.testing.expectEqual(filler.len, cli.out.pending());
    try std.testing.expect(cli.out.write_whole("1234"));
    try std.testing.expectEqual(cli.out.capacity, cli.out.pending());
}

test "held text comes out oldest first across the end of the buffer" {
    defer Fake.deinit();
    const cli = CommandLine(Fake.module, Fake);
    cli.out.clear();
    defer cli.out.clear();
    try std.testing.expectEqual(0, cli.out.held()[0].len + cli.out.held()[1].len);
    const filler: [cli.out.capacity - 3]u8 = @splat('x');
    cli.out.write(&filler);
    Fake.room = filler.len;
    cli.out.send();
    try std.testing.expectEqual(0, cli.out.pending());
    cli.out.write("Done\r\n> ");
    const parts = cli.out.held();
    try std.testing.expectEqualStrings("Don", parts[0]);
    try std.testing.expectEqualStrings("e\r\n> ", parts[1]);
}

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

test "an empty line is answered with one prompt and is not dispatched" {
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
    // CRLF, LF, CR, then blanks alone.
    Fake.input = "\r\n\n\r \t\r\n";
    while (Fake.input.len != 0) cli.step(&node);
    // A CR at the end of one read and its LF in the next end one line.
    Fake.input = "\r";
    cli.step(&node);
    Fake.input = "\n";
    cli.step(&node);
    try std.testing.expectEqualStrings("", Fake.command.items);
    try std.testing.expectEqualStrings("\r\n> \r\n> \r\n>  \t\r\n> \r\n> ", Fake.drain(cli));

    // A line feed in a new terminal ends a line of its own.
    Fake.input = "\r";
    cli.step(&node);
    Fake.connected = 2;
    Fake.input = "\n";
    cli.step(&node);
    try std.testing.expectEqualStrings("\r\n> ", Fake.drain(cli));
    try std.testing.expectEqualStrings("", Fake.command.items);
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

/// OpenThread's interpreter as far as output attribution sees it (src/cli/cli.cpp
/// `Interpreter::ProcessLine` and `OutputResult`, src/cli/cli_utils.cpp `OutputLine`): each
/// formatted piece reaches the output callback on its own, and a command ends with its result
/// line, a line ending and the prompt.
fn finish_command(cli: type, rows: []const []const u8) void {
    for (rows) |row| {
        cli.out.reply(row);
        cli.out.reply("\r\n");
    }
    cli.out.reply("Done");
    cli.out.reply("\r\n");
    cli.out.reply("> ");
}

test "a reply to a command from a closed terminal never reaches the reopened one" {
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
    // A scan answers after the line that started it has returned.
    Fake.input = "scan\r";
    cli.step(&node);
    try std.testing.expectEqualStrings("scan", Fake.command.items);
    try std.testing.expectEqualStrings("scan\r\n", Fake.drain(cli));

    // The host closes the terminal and opens it again; the scan is still running.
    Fake.connected = 2;
    cli.step(&node);
    cli.out.reply("| PAN  |");
    Fake.connected = 3;
    // The interpreter ignores a line sent while the scan is pending.
    Fake.input = "leader\r";
    cli.step(&node);
    finish_command(cli, &.{"| 1234 |"});
    try std.testing.expectEqualStrings("leader\r\n", Fake.drain(cli));

    // The next command from the reopened terminal gets its reply, and so does a log line.
    Fake.input = "leader\r";
    cli.step(&node);
    finish_command(cli, &.{"leader"});
    cli.out.write("log line\r\n");
    try std.testing.expectEqualStrings("leader\r\nleader\r\nDone\r\n> log line\r\n", Fake.drain(cli));
}

test "text queued for a terminal is dropped when it closes" {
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
    cli.step(&node);
    cli.out.write("unsent\r\n");
    Fake.connected = 2;
    cli.step(&node);
    cli.out.write("> ");
    try std.testing.expectEqualStrings("> ", Fake.drain(cli));
}

test "text queued before any terminal goes to the first one" {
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
    Fake.connected = null;
    cli.step(&node);
    cli.out.write("boot\r\n> ");
    Fake.connected = 1;
    cli.step(&node);
    try std.testing.expectEqualStrings("boot\r\n> ", Fake.drain(cli));
}

/// A port that is connected before any terminal has opened it, and whose first terminal is a new
/// connection, such as a CDC port in its Initial session. One for each test, so that none shares
/// another's command line.
fn Unopened(comptime id: u8) type {
    return struct {
        // A type that captures nothing is the same for every call.
        const test_id = id;
        var awaiting = true;

        pub const connection = Fake.connection;
        pub const read = Fake.read;
        pub const write = Fake.write;
        pub const flush = Fake.flush;
        pub const run_command = Fake.run_command;
        pub const now_us = Fake.now_us;

        pub fn awaiting_terminal() bool {
            return awaiting;
        }
    };
}

test "text queued on a port no terminal has opened goes to the first one" {
    defer Fake.deinit();
    const Port = Unopened(0);
    const cli = CommandLine(Fake.module, Port);
    var node: Fake.Node = .{};
    defer Fake.connected = 1;
    defer Port.awaiting = true;
    Fake.connected = 1;
    Port.awaiting = true;
    cli.out.write("notice\r\n> ");
    // The port would take it all, and lose it when the terminal opens.
    Fake.room = std.math.maxInt(usize);
    defer Fake.room = 0;
    cli.step(&node);
    cli.out.write("log line\r\n");
    cli.step(&node);
    try std.testing.expectEqual(0, Fake.output.items.len);

    // The terminal opens a new connection.
    Fake.connected = 2;
    Port.awaiting = false;
    cli.step(&node);
    try std.testing.expectEqualStrings("notice\r\n> log line\r\n", Fake.output.items);
}

test "a host that types without opening a terminal is the first one" {
    defer Fake.deinit();
    const Port = Unopened(1);
    const cli = CommandLine(Fake.module, Port);
    var node: Fake.Node = .{};
    defer Fake.connected = 1;
    defer Port.awaiting = true;
    Fake.connected = 1;
    Port.awaiting = true;
    cli.out.write("notice\r\n> ");
    cli.step(&node);
    Fake.input = "state\r";
    cli.step(&node);
    try std.testing.expectEqualStrings("state", Fake.command.items);
    finish_command(cli, &.{"detached"});
    try std.testing.expectEqualStrings("notice\r\n> state\r\ndetached\r\nDone\r\n> ", Fake.drain(cli));

    // Its text is its own, and does not wait for a terminal that opens later.
    cli.out.write("unsent\r\n");
    Fake.connected = 2;
    Port.awaiting = false;
    cli.step(&node);
    try std.testing.expectEqualStrings("", Fake.drain(cli));
}

test "cleared output is not sent, and what follows is" {
    defer Fake.deinit();
    const cli = CommandLine(Fake.module, struct {
        pub const write = Fake.write;
        pub const flush = Fake.flush;
    });
    cli.out.write("stale");
    try std.testing.expectEqual(5, cli.out.pending());
    cli.out.clear();
    try std.testing.expectEqual(0, cli.out.pending());
    cli.out.write("fresh");
    try std.testing.expectEqualStrings("fresh", Fake.drain(cli));
    try std.testing.expectEqual(0, cli.out.pending());
}
