//! What a step of the hardware probe prints with. The results must outlive the USB
//! connection: they go into a log first, and a step that needs nobody goes on
//! without a host.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const Log = @import("probe_log.zig").Log;

/// More than three times what all steps without a person print.
var log: Log(64 * 1024) = .{};

pub const Probe = ProbeOver(@import("console.zig").Console, struct {
    pub fn now_us() u64 {
        return hal.time.get_time_since_boot().to_us();
    }

    pub const sleep_us = hal.time.sleep_us;
});

/// `Console` is the USB console, and `clock` has `now_us() u64` and `sleep_us(u64)`.
fn ProbeOver(comptime Console: type, comptime clock: type) type {
    return struct {
        const Self = @This();

        console: Console,
        /// The configuration and terminal session that a step with a person began in. It
        /// ends when that session does.
        attended: ?Console.Identity = null,
        /// How often a host has configured the device since the start. A reset of the
        /// bus adds one.
        configurations: u32 = 0,
        configured: bool = false,
        /// Lines of which the host took nothing or only a part within the time limit.
        cut_lines: u32 = 0,
        /// Lines that found no connection.
        unsent_lines: u32 = 0,

        pub fn init() Self {
            return .{ .console = .init() };
        }

        /// Serve USB. Call this at least every few tens of milliseconds: a host gives up
        /// on a device that leaves its requests without an answer, and resets it.
        pub fn poll(self: *Self) void {
            self.console.poll();
            const configured = self.console.serial() != null;
            if (configured and !self.configured) self.configurations += 1;
            self.configured = configured;
        }

        /// Serve USB for this long, and at least once.
        pub fn poll_for(self: *Self, us: u64) void {
            const expires = clock.now_us() + us;
            while (true) {
                self.poll();
                if (clock.now_us() >= expires) return;
            }
        }

        /// Wait and serve USB meanwhile, except in the last 2 ms, so that the wait ends
        /// on time.
        pub fn sleep_us(self: *Self, us: u64) void {
            const quiet_us = 2_000;
            const end = clock.now_us() + us;
            if (us > quiet_us) self.poll_for(us - quiet_us);
            clock.sleep_us(end -| clock.now_us());
        }

        /// Keep one line in the log and send it. A line of an attended step goes only to the
        /// session the step began in, and ends the step once that session has ended.
        pub fn print(self: *Self, comptime fmt: []const u8, args: anytype) error{Disconnected}!void {
            const owner = self.attended orelse return self.record(fmt, args);
            var buffer: [240]u8 = undefined;
            const line = format(&buffer, fmt, args);
            log.add(line);
            if (self.console.serial_for(owner) == null) return error.Disconnected;
            self.send_to(owner, line);
            if (self.console.serial_for(owner) == null) return error.Disconnected;
        }

        /// Keep one line in the log and send it if there is a connection.
        pub fn record(self: *Self, comptime fmt: []const u8, args: anytype) void {
            var buffer: [240]u8 = undefined;
            const line = format(&buffer, fmt, args);
            log.add(line);
            self.send(line);
        }

        /// Send one line that is no result.
        pub fn show(self: *Self, comptime fmt: []const u8, args: anytype) void {
            var buffer: [240]u8 = undefined;
            self.send(format(&buffer, fmt, args));
        }

        fn format(buffer: *[240]u8, comptime fmt: []const u8, args: anytype) []const u8 {
            return std.fmt.bufPrint(buffer, fmt ++ "\r\n", args) catch "Probe line too long\r\n";
        }

        fn send(self: *Self, line: []const u8) void {
            const owner = self.console.identity() orelse {
                self.unsent_lines += 1;
                return;
            };
            self.send_to(owner, line);
        }

        fn send_to(self: *Self, owner: Console.Identity, line: []const u8) void {
            switch (self.write(owner, line)) {
                .taken => {},
                .cut => self.cut_lines += 1,
                .disconnected => self.unsent_lines += 1,
            }
        }

        /// Give up after 100 ms in which the host takes nothing, or once `owner` is no longer
        /// the current session.
        fn write(self: *Self, owner: Console.Identity, bytes: []const u8) enum { taken, cut, disconnected } {
            var rest = bytes;
            var expires = clock.now_us() + 100_000;
            while (self.console.serial_for(owner)) |serial| {
                const accepted = serial.write(rest);
                rest = rest[accepted..];
                if (rest.len == 0 and serial.flush()) return .taken;
                if (accepted != 0) {
                    expires = clock.now_us() + 100_000;
                } else if (clock.now_us() >= expires) {
                    // What is buffered follows once the host reads again.
                    return if (rest.len == 0) .taken else .cut;
                }
                self.poll();
            }
            return .disconnected;
        }

        /// What the connection has been through, to tell a reset of the bus from a host
        /// that did not read.
        pub fn show_link(self: *Self) void {
            // The session generation changes at every DTR edge, and starts again with each configuration.
            const edges = if (self.console.serial()) |serial| serial.session().generation else 0;
            self.show("usb configured={d} times since the start, port opened or closed={d} times in this configuration, lines cut={d}, lines without a connection={d}", .{
                self.configurations, edges, self.cut_lines, self.unsent_lines,
            });
            self.show("log bytes={d} overwritten_lines={d}", .{ log.len, log.overwritten });
        }

        /// Send the log again. Ends early if the host stops reading.
        pub fn show_log(self: *Self) void {
            self.show("=== log of {d} bytes, {d} older lines overwritten", .{ log.len, log.overwritten });
            const owner = self.console.identity() orelse return;
            for (log.parts()) |part| {
                if (self.write(owner, part) == .taken) continue;
                return self.show("=== log cut, press p again", .{});
            }
            self.show("=== end of the log", .{});
        }
    };
}

const testing = std.testing;

/// A console whose sessions are numbers, and whose polls can change the session.
const FakeConsole = struct {
    pub const Identity = u32;

    const Serial = struct {
        /// The session each byte was written in.
        sent: [64]struct { session: u32, byte: u8 } = undefined,
        len: usize = 0,
        /// The session `write` runs in.
        session_now: u32 = 0,

        pub fn write(self: *Serial, bytes: []const u8) usize {
            for (bytes) |byte| {
                self.sent[self.len] = .{ .session = self.session_now, .byte = byte };
                self.len += 1;
            }
            return bytes.len;
        }

        pub fn flush(_: *Serial) bool {
            return true;
        }

        fn text_in(self: *const Serial, session: u32, buffer: []u8) []const u8 {
            var n: usize = 0;
            for (self.sent[0..self.len]) |entry| {
                if (entry.session != session) continue;
                buffer[n] = entry.byte;
                n += 1;
            }
            return buffer[0..n];
        }
    };

    current: ?u32 = 1,
    /// The session the next poll makes current.
    after_poll: ?u32 = 1,
    port: Serial = .{},

    pub fn init() FakeConsole {
        return .{};
    }

    pub fn poll(self: *FakeConsole) void {
        self.current = self.after_poll;
    }

    pub fn serial(self: *FakeConsole) ?*Serial {
        self.port.session_now = self.current orelse return null;
        return &self.port;
    }

    pub fn identity(self: *FakeConsole) ?u32 {
        return self.current;
    }

    pub fn serial_for(self: *FakeConsole, owner: u32) ?*Serial {
        if (self.current != owner) return null;
        return self.serial();
    }
};

const FakeClock = struct {
    pub fn now_us() u64 {
        return 0;
    }

    pub fn sleep_us(_: u64) void {}
};

test "a line of an attended step never reaches a terminal that opened after the step began" {
    var probe = ProbeOver(FakeConsole, FakeClock).init();
    probe.attended = probe.console.identity();
    try probe.print("first", .{});
    // A poll between two lines ends the session.
    probe.console.after_poll = 2;
    probe.poll();
    const logged = log.len;
    try testing.expectError(error.Disconnected, probe.print("second", .{}));
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("first\r\n", probe.console.port.text_in(1, &buffer));
    try testing.expectEqualStrings("", probe.console.port.text_in(2, &buffer));
    // The log keeps the line all the same.
    try testing.expectEqual(logged + "second\r\n".len, log.len);
}

test "a line that is not attended goes to the session current when it is sent" {
    var probe = ProbeOver(FakeConsole, FakeClock).init();
    probe.record("first", .{});
    probe.console.after_poll = 2;
    probe.poll();
    probe.record("second", .{});
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("first\r\n", probe.console.port.text_in(1, &buffer));
    try testing.expectEqualStrings("second\r\n", probe.console.port.text_in(2, &buffer));
}
