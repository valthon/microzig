//! The lines and commands of the self-tests' console, see "The self-test console" in
//! docs/design/samd21-usb.md. It touches no hardware, so its tests run on the host.
const std = @import("std");
const bootloader_request = @import("bootloader_request");

/// `CommandLine` takes input at most once in this time. Otherwise a host that sends without a pause
/// would take most of the CPU from the test.
pub const input_interval_ms = 20;
/// One packet of USB full speed.
const input_max = 64;

/// A test that has written its record has passed or failed.
pub const State = enum(u8) { running, passed, failed };

/// What `status` tells about the test.
pub const Status = struct {
    name: []const u8,
    step: []const u8,
    /// The console's mode.
    mode: []const u8,
    state: State,
};

/// What a terminal session is known by. Nothing of one goes into the next.
pub const Session = struct {
    configuration: u32,
    generation: u32,
};

pub const Action = enum {
    none,
    /// Call `serve` again within a few milliseconds, also if the host sends nothing.
    call_again,
    /// The test is to end now.
    abort,
    /// The test has ended, and its board is to go back to the bootloader.
    leave,
};

pub const CommandLine = struct {
    line: [longest_command]u8 = undefined,
    /// More than `line` holds stands for a line that is too long.
    line_len: usize = 0,
    answer: [96]u8 = undefined,
    answer_len: usize = 0,
    sent: usize = 0,
    session: ?Session = null,
    watch: bootloader_request.Watch = .{},
    /// When it last took input, until `input_interval_ms` have passed.
    input_at: ?u64 = null,

    const Command = enum { status, abort, bootloader };
    const longest_command = @tagName(Command.bootloader).len;

    /// Call after each pass over the USB events with an open terminal's `port`, which has `read`, `write` and
    /// `flush` as in core's CDC class. `touches` is the count of closes at 1200 baud. `now` counts
    /// `ticks_per_ms`.
    pub fn serve(
        self: *CommandLine,
        port: anytype,
        session: Session,
        touches: u32,
        status: Status,
        now: u64,
        comptime ticks_per_ms: u32,
    ) Action {
        if (self.watch.update(touches)) return if (status.state == .running) .abort else .leave;
        if (!std.meta.eql(self.session, session)) {
            self.session = session;
            self.drop();
        }
        self.send(port);
        if (self.input_at) |at| {
            if (now -% at < input_interval_ms * ticks_per_ms) return .call_again;
            self.input_at = null;
        }
        // Until `read` is called again, the class does not listen for the packet after the next one. So the
        // controller refuses it without an interrupt.
        const action = self.take_input(port, status, now);
        self.send(port);
        if (action != .none) return action;
        return if (self.input_at != null) .call_again else .none;
    }

    /// Forgets a part of a line, and an answer that the host has not taken.
    pub fn drop(self: *CommandLine) void {
        self.line_len = 0;
        self.answer_len = 0;
        self.sent = 0;
    }

    fn send(self: *CommandLine, port: anytype) void {
        self.sent += port.write(self.answer[self.sent..self.answer_len]);
        // The end of the transfer brings the next call if the port is busy.
        _ = port.flush();
    }

    /// At most one line, and at most one packet of a longer one.
    fn take_input(self: *CommandLine, port: anytype, status: Status, now: u64) Action {
        for (0..input_max) |_| {
            var byte: [1]u8 = undefined;
            // The class returns nothing from the call that fetches a packet.
            if (port.read(&byte) == 0 and port.read(&byte) == 0) break;
            self.input_at = now;
            if (byte[0] != '\r' and byte[0] != '\n') {
                if (self.line_len < longest_command) self.line[self.line_len] = byte[0];
                self.line_len = @min(self.line_len + 1, longest_command + 1);
                continue;
            }
            // Also the second half of a CR LF.
            if (self.line_len == 0) continue;
            defer self.line_len = 0;
            return self.run(status);
        }
        return .none;
    }

    fn run(self: *CommandLine, status: Status) Action {
        const command: ?Command = if (self.line_len > longest_command)
            null
        else
            std.meta.stringToEnum(Command, self.line[0..self.line_len]);
        switch (command orelse {
            self.put(&.{"commands: status, abort, bootloader"});
            return .none;
        }) {
            .status => self.put(&.{
                "test=",     status.name, " step=",               status.step, " console=",
                status.mode, " state=",   @tagName(status.state),
            }),
            .abort => {
                self.put(&.{if (status.state == .running) "aborting" else "nothing runs"});
                if (status.state == .running) return .abort;
            },
            .bootloader => {
                self.put(&.{if (status.state == .running) "aborting" else "leaving"});
                return if (status.state == .running) .abort else .leave;
            },
        }
        return .none;
    }

    /// A host that does not read its last answer gets no other. Its commands still count.
    fn put(self: *CommandLine, parts: []const []const u8) void {
        if (self.sent != self.answer_len) return;
        self.sent = 0;
        var writer: std.Io.Writer = .fixed(&self.answer);
        for (parts) |part| writer.writeAll(part) catch {};
        writer.writeAll("\r\n") catch {};
        self.answer_len = writer.end;
    }
};

// Tests

const testing = std.testing;
const running: Status = .{ .name = "uart", .step = "rate", .mode = "windows", .state = .running };
const passed: Status = .{ .name = "uart", .step = "blink", .mode = "windows", .state = .passed };
const failed: Status = .{ .name = "uart", .step = "blink", .mode = "windows", .state = .failed };
const status_line = "test=uart step=rate console=windows state=running\r\n";
const help = "commands: status, abort, bootloader\r\n";
const interval = input_interval_ms * Bench.ticks_per_ms;

/// The CDC class as the console sees it: packets that wait, one that it is reading, and one that it sends.
const Port = struct {
    packets: []const []const u8 = &.{},
    unread: []const u8 = &.{},
    /// The class has been told that the next packet is there. That happens between two calls of `serve`.
    is_ready: bool = false,
    staged: [64]u8 = undefined,
    staged_len: usize = 0,
    host_reads: bool = true,
    is_busy: bool = false,
    received: [512]u8 = undefined,
    received_len: usize = 0,

    /// As the class does it: the call that finds the buffer empty fetches the next packet, but returns none of it.
    pub fn read(port: *Port, dst: []u8) usize {
        const len = @min(dst.len, port.unread.len);
        @memcpy(dst[0..len], port.unread[0..len]);
        port.unread = port.unread[len..];
        if (port.unread.len == 0 and port.is_ready and port.packets.len != 0) {
            port.is_ready = false;
            port.unread = port.packets[0];
            port.packets = port.packets[1..];
        }
        return len;
    }

    pub fn write(port: *Port, data: []const u8) usize {
        const len = @min(data.len, port.staged.len - port.staged_len);
        @memcpy(port.staged[port.staged_len..][0..len], data[0..len]);
        port.staged_len += len;
        if (port.staged_len == port.staged.len) _ = port.flush();
        return len;
    }

    pub fn flush(port: *Port) bool {
        if (port.staged_len == 0) return true;
        if (port.is_busy) return false;
        @memcpy(port.received[port.received_len..][0..port.staged_len], port.staged[0..port.staged_len]);
        port.received_len += port.staged_len;
        port.staged_len = 0;
        port.is_busy = true;
        return true;
    }
};

const Bench = struct {
    const ticks_per_ms = 10;

    console: CommandLine = .{},
    port: Port = .{},
    session: Session = .{ .configuration = 1, .generation = 1 },
    touches: u32 = 0,
    status: Status = running,
    now: u64 = 1_000,

    fn serve(bench: *Bench) Action {
        defer if (bench.port.host_reads) {
            bench.port.is_busy = false;
        };
        bench.port.is_ready = true;
        return bench.console.serve(&bench.port, bench.session, bench.touches, bench.status, bench.now, ticks_per_ms);
    }

    /// Until something other than a wait happens. Each call is a millisecond later.
    fn run(bench: *Bench, packets: []const []const u8) Action {
        bench.port.packets = packets;
        for (0..1_000) |_| {
            const action = bench.serve();
            if (action == .abort or action == .leave) return action;
            if (action == .none and bench.port.packets.len == 0 and !bench.port.is_busy and bench.port.staged_len == 0)
                return .none;
            bench.now += ticks_per_ms;
        }
        return .call_again;
    }

    fn expect(bench: *Bench, action: Action, packets: []const []const u8, answer: []const u8) !void {
        bench.port.received_len = 0;
        try testing.expectEqual(action, bench.run(packets));
        try testing.expectEqualStrings(answer, bench.port.received[0..bench.port.received_len]);
    }
};

test "a line is the same however the packets split or join it" {
    const text = "status\r\n";
    for (0..text.len + 1) |split| {
        var bench: Bench = .{};
        try bench.expect(.none, &.{ text[0..split], text[split..] }, status_line);
    }
    var bench: Bench = .{};
    try bench.expect(.none, &.{ "s", "", "t", "a", "t", "u", "s", "\n" }, status_line);
    try bench.expect(.none, &.{"status\nhelp\rstatus\r\nab"}, status_line ++ help ++ status_line);
    try bench.expect(.abort, &.{"ort\n"}, "aborting\r\n");
}

test "other lines and lines that are too long get one line of help, empty ones nothing" {
    var bench: Bench = .{};
    try bench.expect(.none, &.{"\r\n\n\r"}, "");
    for ([_][]const u8{ "x\n", "Abort\n", "abort \n", "abor\n", "bootloaderx\n", "bootloader bootloader\n" }) |line|
        try bench.expect(.none, &.{line}, help);
    const long: [64]u8 = @splat('a');
    try bench.expect(.none, &.{ &long, &long, &long, "abort", "\n" }, help);
    // The next line is whole again.
    try bench.expect(.none, &.{"status\n"}, status_line);
}

test "an answer of more than one packet arrives whole" {
    var bench: Bench = .{};
    bench.status = .{ .name = "microphone", .step = "goes_on_after_pauses_x", .mode = "windows", .state = .running };
    const answer = "test=microphone step=goes_on_after_pauses_x console=windows state=running\r\n";
    comptime std.debug.assert(answer.len > 64);
    try bench.expect(.none, &.{"status\n"}, answer);
    try bench.expect(.none, &.{"status\nstatus\n"}, answer ++ answer);
}

test "each command acts on a test that runs and on one that has ended" {
    const Case = struct { Status, []const u8, Action, []const u8 };
    for ([_]Case{
        .{ running, "abort\n", .abort, "aborting\r\n" },
        .{ running, "bootloader\n", .abort, "aborting\r\n" },
        .{ passed, "status\n", .none, "test=uart step=blink console=windows state=passed\r\n" },
        .{ passed, "abort\n", .none, "nothing runs\r\n" },
        .{ passed, "bootloader\n", .leave, "leaving\r\n" },
        .{ failed, "status\n", .none, "test=uart step=blink console=windows state=failed\r\n" },
        .{ failed, "abort\n", .none, "nothing runs\r\n" },
        .{ failed, "bootloader\n", .leave, "leaving\r\n" },
    }) |case| {
        const status, const line, const action, const answer = case;
        var bench: Bench = .{ .status = status };
        try bench.expect(action, &.{line}, answer);
    }
}

test "a close at 1200 baud aborts a test that runs, and leaves one that has ended" {
    for ([_]Status{ running, passed, failed }) |status| {
        var bench: Bench = .{ .status = status };
        try testing.expectEqual(.none, bench.serve());
        // Also within the interval, and with input that waits.
        try bench.expect(.none, &.{"x\n"}, help);
        bench.port.packets = &.{"status\n"};
        bench.touches += 1;
        try testing.expectEqual(if (status.state == .running) Action.abort else .leave, bench.serve());
    }
    // One from before the first call.
    var bench: Bench = .{ .touches = 1 };
    try testing.expectEqual(.abort, bench.serve());
}

test "input is taken once in each interval, one line or one packet of a longer one" {
    var bench: Bench = .{};
    const long: [64]u8 = @splat('a');
    bench.port.packets = &.{ "status\n", "status\nstatus\n", &long, "\nabort\n" };
    // The first line is answered at once.
    try testing.expectEqual(.call_again, bench.serve());
    try testing.expectEqualStrings(status_line, bench.port.received[0..bench.port.received_len]);
    const start = bench.now;
    for ([_]usize{ 2, 3, 3, 4 }, 1..) |answers, turn| {
        // Many calls do not make it faster.
        bench.now = start + turn * interval - 1;
        const before = bench.port.received_len;
        for (0..5) |_| try testing.expectEqual(.call_again, bench.serve());
        try testing.expectEqual(before, bench.port.received_len);
        bench.now += 1;
        try testing.expectEqual(.call_again, bench.serve());
        const text = bench.port.received[0..bench.port.received_len];
        try testing.expectEqual(answers, std.mem.count(u8, text, "\n"));
    }
    bench.now = start + 5 * interval;
    try testing.expectEqual(.abort, bench.serve());
}

test "what came in a quiet window acts at the first call after it" {
    // Nothing calls `serve` in a quiet window, however long it is.
    for ([_]u64{ 1, interval, 1_000 * interval }) |window| {
        for ([_]bool{ false, true }) |closes| {
            var bench: Bench = .{};
            try bench.expect(.none, &.{"x\n"}, help);
            if (closes) bench.touches += 1 else bench.port.packets = &.{"abort\n"};
            bench.now += window;
            try testing.expectEqual(.abort, bench.serve());
        }
    }
}

test "nothing is asked for while the host is silent" {
    var bench: Bench = .{};
    try bench.expect(.none, &.{"status\n"}, status_line);
    for (0..100) |_| {
        bench.now += 1;
        try testing.expectEqual(.none, bench.serve());
    }
}

test "a new session begins with an empty line and no old answer" {
    for ([_]Session{ .{ .configuration = 2, .generation = 1 }, .{ .configuration = 1, .generation = 2 } }) |session| {
        var bench: Bench = .{};
        try bench.expect(.none, &.{"abo"}, "");
        bench.session = session;
        try bench.expect(.none, &.{"rt\n"}, help);
    }
    var bench: Bench = .{ .port = .{ .host_reads = false } };
    bench.status.step = "a_name_that_makes_the_answer_longer_than_a_packet";
    bench.port.packets = &.{"status\n"};
    _ = bench.serve();
    try testing.expectEqual(64, bench.port.received_len);
    bench.port = .{};
    bench.session.generation += 1;
    bench.now += interval;
    try testing.expectEqual(.none, bench.serve());
    try testing.expectEqual(0, bench.port.received_len + bench.port.staged_len);
}

test "a line that a suspend cut is gone" {
    var bench: Bench = .{};
    try bench.expect(.none, &.{"abo"}, "");
    bench.console.drop();
    try bench.expect(.none, &.{"rt\n"}, help);
}

test "a host that does not read its answers can still abort" {
    var bench: Bench = .{ .port = .{ .host_reads = false } };
    bench.port.packets = &(@as([20][]const u8, @splat("status\n")) ++ .{"abort\n"});
    var action: Action = .none;
    for (0..1_000) |_| {
        action = bench.serve();
        if (action == .abort) break;
        bench.now += Bench.ticks_per_ms;
    }
    try testing.expectEqual(.abort, action);
    // What it finds later is whole lines.
    bench.port.host_reads = true;
    bench.port.is_busy = false;
    for (0..10) |_| _ = bench.serve();
    const text = bench.port.received[0..bench.port.received_len];
    var lines = std.mem.splitSequence(u8, text[0 .. text.len - 2], "\r\n");
    while (lines.next()) |line| if (!std.mem.eql(u8, line, "aborting"))
        try testing.expectEqualStrings(status_line[0 .. status_line.len - 2], line);
}
