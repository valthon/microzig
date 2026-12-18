//! Case and command mode rules shared by the C3 bench image and host tests.
const std = @import("std");

pub const Case = enum(u8) {
    timer = 1,
    gpio_high,
    gpio_low,
    multi,
    retain,
    asserted,
    refusals,
    expired,
    recovery,
    pad_settle,
    usb,
};

pub fn valid_mode(case: Case, mode: u8) bool {
    return switch (case) {
        .gpio_low, .asserted, .pad_settle => mode <= 1,
        .multi => mode <= 2,
        else => mode == 0,
    };
}

pub fn permits_deep_wake(case: Case, mode: u8) bool {
    return valid_mode(case, mode) and switch (case) {
        .asserted, .refusals, .recovery => false,
        .pad_settle => mode == 0,
        else => true,
    };
}

test "C3 pad settling held-active run requires refusal in the original boot" {
    try std.testing.expect(permits_deep_wake(.pad_settle, 0));
    try std.testing.expect(!permits_deep_wake(.pad_settle, 1));
    try std.testing.expect(!permits_deep_wake(.pad_settle, 2));
}

test "C3 deep wake verdict honors the selected case and recorded command mode" {
    for ([_]Case{ .asserted, .recovery, .refusals }) |case| {
        try std.testing.expect(!permits_deep_wake(case, 0));
        try std.testing.expect(!permits_deep_wake(case, 1));
    }
    try std.testing.expect(permits_deep_wake(.gpio_low, 1));
    try std.testing.expect(permits_deep_wake(.multi, 2));
    try std.testing.expect(!permits_deep_wake(.multi, 3));
    try std.testing.expect(!permits_deep_wake(.timer, 1));
}

pub const absent_request: u32 = 0xffff_ffff;
pub const present_request: u32 = 0x4333_5251;

pub fn matches_request(tag: u32, stored_token: u32, token: u32) bool {
    return tag == present_request and stored_token == token;
}

pub fn matches_wake(raw: u17, pins: u6, expected_pins: u6) bool {
    return if (expected_pins == 0)
        raw == 8 and pins == 0
    else
        raw == 4 and pins == expected_pins;
}

test "a missing breadcrumb cannot certify any token" {
    for ([_]u32{ 0, 0x4333_5251, 0xffff_ffff }) |token| {
        try std.testing.expect(!matches_request(absent_request, token, token));
        try std.testing.expect(matches_request(present_request, token, token));
        try std.testing.expect(!matches_request(present_request, token ^ 1, token));
    }
}

test "bench wake uses the entire raw bitmap" {
    try std.testing.expect(matches_wake(8, 0, 0));
    try std.testing.expect(matches_wake(4, 16, 16));
    try std.testing.expect(!matches_wake(0x10008, 0, 0));
    try std.testing.expect(!matches_wake(0x10004, 16, 16));
}

pub const retained_tag: u32 = 0x4333_434e;
pub const canary: u32 = 0xc345_e5a9;
const cold_counter: [3]u32 = .{ retained_tag, canary, 0 };

pub const Result = struct {
    token: ?u32,
    failure: ?[]const u8,

    fn report(self: Result, case: Case, console: anytype) error{ Busy, Timeout, NoSpaceLeft }!void {
        var buffer: [384]u8 = undefined;
        // Start a fresh line even if a previous write stopped mid-line.
        const failed = self.failure != null;
        const block = try std.fmt.bufPrint(&buffer, "\r\nRESULT token={?x}\r\n{s}{s}{s}\r\nSELFTEST sleep_c3_deep_{s} DONE pass={d} fail={d}\r\n", .{
            self.token,
            if (failed) "\r\nFAIL " else "",
            self.failure orelse "",
            if (failed) "\r\n" else "",
            @tagName(case),
            @intFromBool(!failed),
            @intFromBool(failed),
        });
        try console.write(block);
    }
};

pub const Command = struct {
    token: u32,
    mode: u8 = 0,
};

fn parse_command(line: []const u8) ?Command {
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    if (!std.mem.eql(u8, fields.next() orelse return null, "S")) return null;
    const token = std.fmt.parseInt(u32, fields.next() orelse return null, 16) catch return null;
    const mode = if (fields.next()) |value|
        std.fmt.parseInt(u8, value, 10) catch return null
    else
        0;
    if (fields.next() != null) return null;
    return .{ .token = token, .mode = mode };
}

pub fn handle_command(case: Case, input: []const u8, result: *?Result, console: anytype) void {
    if (std.mem.eql(u8, input, "?")) {
        console.status(case);
        if (result.*) |pending| {
            // The next status query can retry from RESULT after a partial write.
            pending.report(case, console) catch return;
        }
    } else if (parse_command(input)) |command| {
        result.* = .{ .token = command.token, .failure = console.run(command) };
    }
}

pub fn snapshot_counter(counter: *volatile [3]u32) u32 {
    // A zero retained word cannot distinguish an intact first wake from a clear.
    if (counter[2] == 0) counter[2] = 1;
    return counter[2];
}

pub fn counter_wake_failure(counter: *volatile [3]u32, expected: u32) ?[]const u8 {
    if (counter[0] != retained_tag or counter[1] != canary or counter[2] != expected)
        return "retained counter tag, canary or value changed during sleep";
    counter[2] +%= 1;
    return null;
}

pub const Boot = enum { cold, deep_wake, other };

pub fn cold_boot(case: Case, cold: bool, counter: *volatile [3]u32) ?Result {
    if (case != .retain or !cold) return null;
    counter.* = cold_counter;
    return .{
        .token = null,
        .failure = if (std.meta.eql(counter.*, cold_counter)) null else "cold retained counter initialization readback",
    };
}

pub fn start_check(case: Case, boot: Boot, raw: u17, counter: *const volatile [3]u32) ?[]const u8 {
    if (case != .timer and case != .retain) return null;
    if (boot == .other) return "expected a cold boot or a deep-sleep wake";
    if (case == .timer and boot == .cold and raw != 0) return "cold boot wake cause is not empty";
    if (case == .retain) {
        const saved = counter.*;
        if (saved[0] != retained_tag or saved[1] != canary) return "retained counter tag or canary";
        if (boot == .cold and saved[2] != 0) return "cold retained counter is not zero";
    }
    return null;
}

pub fn send_status(console: anytype, case: Case, reset: u6, wake: u17, gpio: u6) error{ Busy, Timeout }!void {
    var buffer: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, "\r\nSTATUS image=sleep_c3_deep_{s} reset=0x{x} wake=0x{x} gpio=0x{x}\r\n", .{
        @tagName(case), reset, wake, gpio,
    }) catch unreachable; // Bounded by the integer widths and the longest case name.
    try console.write(line);
}

pub fn send_arm(console: anytype, case: Case, token: u32, hz: u48, deadline: u32) error{ Busy, Timeout }!void {
    var buffer: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, "\r\nARM token={x} image=sleep_c3_deep_{s} hz={d} deadline_ticks={d}\r\n", .{
        token, @tagName(case), hz, deadline,
    }) catch unreachable; // Bounded by the integer widths and the longest case name.
    try console.write(line);
}

test "timer and retain admit another attempt from a timer wake" {
    const warmed = [3]u32{ retained_tag, canary, 1 };
    const corrupt = [3]u32{ 0, canary, 0 };
    try std.testing.expect(start_check(.timer, .deep_wake, 8, &cold_counter) == null);
    try std.testing.expect(start_check(.retain, .deep_wake, 8, &warmed) == null);
    try std.testing.expect(start_check(.timer, .cold, 8, &cold_counter) != null);
    try std.testing.expect(start_check(.retain, .cold, 0, &corrupt) != null);
    try std.testing.expect(start_check(.retain, .cold, 0, &warmed) != null);
}

test "retain reports verified cold initialization without an attempt token" {
    var counter = [3]u32{ retained_tag, canary, 12 };
    const result = cold_boot(.retain, true, &counter) orelse return error.MissingColdVerdict;
    try std.testing.expect(result.failure == null);
    try std.testing.expectEqual(@as(?u32, null), result.token);
    try std.testing.expectEqual(cold_counter, counter);
    try std.testing.expect(cold_boot(.retain, false, &counter) == null);
    try std.testing.expect(cold_boot(.timer, true, &counter) == null);
}

const TestConsole = struct {
    output: [512]u8 = undefined,
    length: usize = 0,
    stall: bool = false,
    counter: [3]u32 = cold_counter,

    fn status(self: *@This(), case: Case) void {
        send_status(self, case, 5, 8, 0) catch return;
    }

    fn run(_: *@This(), _: Command) ?[]const u8 {
        return "TimerExpired";
    }

    fn write(self: *@This(), line: []const u8) error{ Busy, Timeout }!void {
        // A stalled write delivers the prefix and times out before the reason.
        const delivered = if (self.stall) line[0..(std.mem.indexOf(u8, line, "FAIL ") orelse 0)] else line;
        @memcpy(self.output[self.length..][0..delivered.len], delivered);
        self.length += delivered.len;
        if (self.stall) return error.Timeout;
    }

    fn received(self: *const @This()) []const u8 {
        return self.output[0..self.length];
    }
};

test "status retries the whole failing verdict and a new S replaces it" {
    var console: TestConsole = .{ .stall = true };
    var pending: ?Result = null;
    handle_command(.timer, "S 2a 0", &pending, &console);
    handle_command(.timer, "?", &pending, &console);
    try std.testing.expect(std.mem.indexOf(u8, console.received(), "SELFTEST") == null);
    console.stall = false;
    console.length = 0;
    handle_command(.timer, "?", &pending, &console);
    const verdict = "RESULT token=2a\r\n\r\nFAIL TimerExpired\r\n\r\nSELFTEST sleep_c3_deep_timer DONE pass=0 fail=1\r\n";
    try std.testing.expect(std.mem.endsWith(u8, console.received(), verdict));
    handle_command(.timer, "?", &pending, &console);
    try std.testing.expectEqual(2, std.mem.count(u8, console.received(), verdict));
    console.length = 0;
    handle_command(.timer, "S 2b 0", &pending, &console);
    handle_command(.timer, "?", &pending, &console);
    try std.testing.expect(std.mem.indexOf(u8, console.received(), "RESULT token=2a") == null);
    try std.testing.expect(std.mem.indexOf(u8, console.received(), "RESULT token=2b") != null);
}

test "status retries the tokenless cold verdict after a failed USB write" {
    var console: TestConsole = .{ .stall = true };
    var pending = cold_boot(.retain, true, &console.counter);
    handle_command(.retain, "?", &pending, &console);
    console.stall = false;
    console.length = 0;
    handle_command(.retain, "?", &pending, &console);
    try std.testing.expect(std.mem.endsWith(u8, console.received(), "RESULT token=null\r\n\r\nSELFTEST sleep_c3_deep_retain DONE pass=1 fail=0\r\n"));
}

test "ARM requires a confirmed write even when logger flush would succeed" {
    const Console = struct {
        received: [128]u8 = undefined,
        length: usize = 0,
        stalled: bool = true,

        fn write(self: *@This(), line: []const u8) error{ Busy, Timeout }!void {
            if (self.stalled) return error.Timeout;
            @memcpy(self.received[0..line.len], line);
            self.length = line.len;
        }
    };
    var console: Console = .{};
    try std.testing.expectError(error.Timeout, send_arm(&console, .timer, 42, 150_000, 1_800_000));
    try std.testing.expectEqual(0, console.length);
    console.stalled = false;
    try send_arm(&console, .timer, 42, 150_000, 1_800_000);
    try std.testing.expectEqualStrings(
        "\r\nARM token=2a image=sleep_c3_deep_timer hz=150000 deadline_ticks=1800000\r\n",
        console.received[0..console.length],
    );
}

test "new ARM starts fresh after a partial line" {
    var arm: TestConsole = .{};
    try arm.write("ARM token=1 image=sleep_c3_deep_timer hz=150000 deadline_ticks=18");
    try send_arm(&arm, .timer, 42, 150_000, 1_800_000);
    try std.testing.expect(std.mem.indexOf(u8, arm.received(), "\nARM token=2a") != null);
}

test "queried STATUS starts fresh after a partial verdict" {
    var status: TestConsole = .{};
    try status.write("SELFTEST sleep_c3_deep_timer DONE pass=0");
    var pending: ?Result = .{ .token = 42, .failure = "TimerExpired" };
    handle_command(.timer, "?", &pending, &status);
    try std.testing.expect(std.mem.indexOf(u8, status.received(), "\nSTATUS image=") != null);
    try std.testing.expect(std.mem.indexOf(u8, status.received(), "\nRESULT token=2a") != null);
}
