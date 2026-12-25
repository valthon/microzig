const std = @import("std");

pub const detail_capacity = 160;

pub const Failures = struct {
    names: [detail_capacity]u8 = undefined,
    len: usize = 0,
    omitted: bool = false,

    pub fn add(self: *Failures, name: []const u8) void {
        const separator: usize = @intFromBool(self.len != 0);
        if (name.len == 0 or name.len > (self.names.len - self.len) -| separator) {
            self.omitted = true;
            return;
        }
        if (separator != 0) {
            self.names[self.len] = ',';
            self.len += 1;
        }
        @memcpy(self.names[self.len..][0..name.len], name);
        self.len += name.len;
    }

    pub fn passed(self: *const Failures) bool {
        return self.len == 0 and !self.omitted;
    }
};

/// The transport supplies bounded open, write and flush operations.
pub fn Console(comptime Transport: type) type {
    return struct {
        transport: Transport,
        ready: bool = false,

        const Self = @This();

        pub fn reopen(self: *Self, early: bool) void {
            if (self.ready) return;
            self.transport.open(early) catch return;
            self.ready = true;
            // A write that timed out can have left part of a line on the wire.
            self.write("\r\n");
        }

        pub fn write(self: *Self, bytes: []const u8) void {
            if (!self.ready) return;
            self.transport.write(bytes) catch {
                self.ready = false;
            };
        }

        pub fn flush(self: *Self) void {
            if (!self.ready) return;
            self.transport.flush() catch {
                self.ready = false;
            };
        }

        pub fn report(self: *Self, comptime name: []const u8, failures: *const Failures) void {
            self.reopen(false);
            if (failures.passed()) {
                self.write(name ++ ": PASS\r\n");
            } else {
                const marker = if (!failures.omitted) "" else if (failures.len == 0) "..." else ",...";
                self.write_failure(name, "", failures.names[0..failures.len], marker);
            }
            self.flush();
        }

        pub fn write_failure(self: *Self, comptime name: []const u8, context: []const u8, detail: []const u8, marker: []const u8) void {
            const prefix = name ++ ": FAIL (";
            const suffix = ")\r\n";
            var buffer: [prefix.len + "startup: ".len + detail_capacity + ",...".len + suffix.len]u8 = undefined;
            const line = std.mem.print(&buffer, "{s}{s}{s}{s}" ++ suffix, .{
                prefix, context, detail, marker,
            }) catch prefix ++ "..." ++ suffix;
            self.write(line);
        }
    };
}

const TestTransport = struct {
    fail_open: bool = false,
    fail_write: bool = false,
    fail_flush: bool = false,
    opens: usize = 0,
    breaks: usize = 0,
    line: [256]u8 = undefined,
    len: usize = 0,

    fn open(self: *TestTransport, _: bool) error{Timeout}!void {
        self.opens += 1;
        if (self.fail_open) return error.Timeout;
    }

    fn write(self: *TestTransport, bytes: []const u8) error{Timeout}!void {
        if (self.fail_write) return error.Timeout;
        // Keep only the text after the line break that opens the console.
        if (std.mem.eql(u8, bytes, "\r\n")) {
            self.breaks += 1;
            return;
        }
        @memcpy(self.line[0..bytes.len], bytes);
        self.len = bytes.len;
    }

    fn flush(self: *TestTransport) error{Timeout}!void {
        if (self.fail_flush) return error.Timeout;
    }
};

test "verdict preserves whole names and marks omissions" {
    const long_name: [154]u8 = @splat('x');
    var failures: Failures = .{};
    failures.add(&long_name);
    failures.add("too long");
    failures.add("short");
    failures.add("another");
    var console: Console(TestTransport) = .{ .transport = .{} };
    console.report("spi", &failures);
    try std.testing.expectEqualStrings("spi: FAIL (" ++ long_name ++ ",short,...)\r\n", console.transport.line[0..console.transport.len]);
}

test "one oversized failure still produces a FAIL verdict" {
    var failures: Failures = .{};
    failures.add(&@as([161]u8, @splat('x')));
    var console: Console(TestTransport) = .{ .transport = .{} };
    console.report("spi", &failures);
    try std.testing.expectEqualStrings("spi: FAIL (...)\r\n", console.transport.line[0..console.transport.len]);
}

test "each verdict retries a failed open, write or flush" {
    var console: Console(TestTransport) = .{ .transport = .{ .fail_open = true } };
    const failures: Failures = .{};
    console.report("uart", &failures);
    try std.testing.expectEqual(1, console.transport.opens);
    try std.testing.expectEqual(0, console.transport.len);

    console.transport.fail_open = false;
    console.transport.fail_write = true;
    console.report("uart", &failures);
    try std.testing.expectEqual(2, console.transport.opens);
    try std.testing.expectEqual(0, console.transport.len);

    console.transport.fail_write = false;
    console.transport.fail_flush = true;
    console.report("uart", &failures);
    try std.testing.expectEqual(3, console.transport.opens);
    try std.testing.expect(!console.ready);

    console.transport.fail_flush = false;
    console.report("recovered", &failures);
    try std.testing.expectEqual(4, console.transport.opens);
    try std.testing.expectEqual(2, console.transport.breaks);
    try std.testing.expect(console.ready);
    try std.testing.expectEqualStrings("recovered: PASS\r\n", console.transport.line[0..console.transport.len]);
}
