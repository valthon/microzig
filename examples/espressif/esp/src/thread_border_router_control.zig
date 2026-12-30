const std = @import("std");

const WifiRequest = struct { on: bool, for_ms: ?u32 };
/// The names of `hal.radio.wifi.PowerSaveMode`.
pub const Sleep = enum { none, min, max };
pub const Command = union(enum) {
    invalid,
    status,
    start,
    stop,
    wifi: WifiRequest,
    access_point: bool,
    sleep: Sleep,
    netif: bool,
    load: struct { period_ms: u16, bytes: u16 },
    reset_wifi_counters: bool,
    restart,
    loader,
};

/// The bench's own command, or null for a line that belongs to OpenThread's CLI. OpenThread has
/// `router` and `counters` commands too, so there only the bench's subcommands are claimed.
pub fn parse(line: []const u8) ?Command {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    const group = words.next() orelse return null;
    const sub = words.next();
    if (std.mem.eql(u8, group, "router")) {
        const action = std.meta.stringToEnum(enum { status, start, stop }, sub orelse return null) orelse return null;
        if (words.next() != null) return .invalid;
        return switch (action) {
            .status => .status,
            .start => .start,
            .stop => .stop,
        };
    }
    if (std.mem.eql(u8, group, "wifi")) {
        if (std.mem.eql(u8, sub orelse return null, "sleep")) {
            const mode = std.meta.stringToEnum(Sleep, words.next() orelse return .invalid) orelse return .invalid;
            return if (words.next() == null) .{ .sleep = mode } else .invalid;
        }
        const action = std.meta.stringToEnum(enum { connect, disconnect, on, off, absent, present }, sub orelse return null) orelse return null;
        if (action == .absent or action == .present)
            return if (words.next() == null) .{ .access_point = action == .present } else .invalid;
        const duration = if (words.next()) |word| std.fmt.parseInt(u32, word, 10) catch return .invalid else null;
        if (duration == 0 or words.next() != null) return .invalid;
        return .{ .wifi = .{ .on = action == .connect or action == .on, .for_ms = duration } };
    }
    if (std.mem.eql(u8, group, "netif")) {
        const action = std.meta.stringToEnum(enum { up, down }, sub orelse return .invalid) orelse return .invalid;
        if (words.next() != null) return .invalid;
        return .{ .netif = action == .up };
    }
    if (std.mem.eql(u8, group, "load")) {
        const period = std.fmt.parseInt(u16, sub orelse return .invalid, 10) catch return .invalid;
        const bytes = std.fmt.parseInt(u16, words.next() orelse return .invalid, 10) catch return .invalid;
        if (words.next() != null) return .invalid;
        return .{ .load = .{ .period_ms = period, .bytes = bytes } };
    }
    if (std.mem.eql(u8, group, "counters")) {
        if (!std.mem.eql(u8, sub orelse return null, "wifi")) return null;
        const reset = words.next() orelse return .{ .reset_wifi_counters = false };
        if (!std.mem.eql(u8, reset, "reset") or words.next() != null) return .invalid;
        return .{ .reset_wifi_counters = true };
    }
    if (std.mem.eql(u8, group, "restart")) return if (sub == null) .restart else .invalid;
    if (std.mem.eql(u8, group, "loader")) return if (sub == null) .loader else .invalid;
    return null;
}

pub const WifiTimer = struct {
    request: ?WifiRequest = null,
    deadline: ?u64 = null,

    pub fn set(self: *WifiTimer, request: WifiRequest) void {
        self.* = .{ .request = if (request.for_ms != null) request else null };
    }

    pub fn tick(self: *WifiTimer, now_us: u64, carrier: bool) ?bool {
        const request = self.request orelse return null;
        if (self.deadline) |deadline| {
            if (now_us < deadline) return null;
            self.* = .{};
            return !request.on;
        }
        if (carrier == request.on) self.deadline = now_us +| @as(u64, request.for_ms.?) * 1000;
        return null;
    }
};

pub const Prefix = struct {
    address: [16]u8,
    length: u8,

    pub fn format(self: Prefix, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (0..8) |i| {
            if (i != 0) try writer.writeByte(':');
            try writer.print("{x}", .{std.mem.readInt(u16, self.address[i * 2 ..][0..2], .big)});
        }
        try writer.print("/{d}", .{self.length});
    }
};

pub const Status = struct {
    phase: []const u8,
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,
    mesh: ?Prefix = null,
    omr: ?Prefix = null,
    lan: ?Prefix = null,
};

pub const ChangeLog = struct {
    previous: Status = .{ .phase = "" },

    pub fn update(self: *ChangeLog, status: Status, print: anytype) void {
        const before = self.previous;
        if (!std.mem.eql(u8, before.phase, status.phase)) print("phase: {s}", .{status.phase});
        const name = status.name[0..status.name_len];
        if (!std.mem.eql(u8, before.name[0..before.name_len], name))
            print("network: {s}", .{name});
        inline for (.{ "mesh", "omr", "lan" }) |field| {
            const prefix = @field(status, field);
            if (!std.meta.eql(@field(before, field), prefix)) {
                if (prefix) |value| print(field ++ ": {f}", .{value}) else print(field ++ ": none", .{});
            }
        }
        self.previous = status;
    }
};

pub fn print_epochs(print: anytype, phase: []const u8, epoch: u64, seen: u64, stop: u64, losses: u64, reset_loss: u64, stop_losses: u64) void {
    print("phase: {s}\r\nepoch: {d}\r\nseen_epoch: {d}\r\nstop_epoch: {d}\r\nlosses: {d}\r\nreset_loss: {d}\r\nstop_losses: {d}\r\n", .{
        phase, epoch, seen, stop, losses, reset_loss, stop_losses,
    });
}

test "bench commands and timed Wi-Fi overrides" {
    const expect = std.testing.expectEqual;
    try expect(@as(?Command, .start), parse("router start"));
    try expect(@as(?Command, .invalid), parse("router stop now"));
    try expect(@as(?Command, .{ .netif = false }), parse("netif down"));
    try expect(@as(?Command, null), parse("state"));
    try expect(@as(?Command, .invalid), parse("wifi connect 0"));
    try expect(@as(?Command, .invalid), parse("wifi disconnect 4294967296"));
    try expect(@as(?Command, .{ .access_point = false }), parse("wifi absent"));
    try expect(@as(?Command, .invalid), parse("wifi present 1"));
    try expect(@as(?Command, .{ .sleep = .max }), parse("wifi sleep max"));
    try expect(@as(?Command, .invalid), parse("wifi sleep"));
    try expect(@as(?Command, .loader), parse("loader"));
    try expect(@as(?Command, .{ .load = .{ .period_ms = 20, .bytes = 64 } }), parse("load 20 64"));
    try expect(@as(?Command, .{ .reset_wifi_counters = true }), parse("counters wifi reset"));
    var timer: WifiTimer = .{};
    timer.set(parse("wifi disconnect 1").?.wifi);
    try expect(@as(?bool, null), timer.tick(1000, true));
    try expect(@as(?bool, null), timer.tick(1500, false));
    try expect(@as(?bool, null), timer.tick(2499, false));
    try expect(@as(?bool, true), timer.tick(2500, false));
    try expect(@as(?bool, null), timer.tick(2501, false));
    timer.set(parse("wifi connect 1").?.wifi);
    try expect(@as(?bool, null), timer.tick(2501, true));
    timer.set(parse("wifi disconnect").?.wifi);
    try expect(@as(?bool, null), timer.tick(3501, false));
}

test "OpenThread's own router and counters commands pass through" {
    for ([_][]const u8{
        "router",            "router table", "router list",        "router 0x4400",
        "counters",          "counters ip",  "counters mac reset", "counters mle",
        "counters br reset",
    }) |line| try std.testing.expectEqual(@as(?Command, null), parse(line));
    try std.testing.expectEqual(@as(?Command, .invalid), parse("counters wifi now"));
}

test "status logs a changed prefix once and reports its removal" {
    const Output = struct {
        var buffer: [256]u8 = undefined;
        var length: usize = 0;

        fn print(comptime spec: []const u8, args: anytype) void {
            const result = std.fmt.bufPrint(buffer[length..], spec ++ "\n", args) catch unreachable;
            length += result.len;
        }
    };
    var log: ChangeLog = .{};
    var status: Status = .{ .phase = "routing", .name = ("Test" ++ @as([12]u8, @splat(0))).*, .name_len = 4 };
    status.lan = .{ .address = .{ 0xfd, 0x42 } ++ @as([14]u8, @splat(0)), .length = 64 };
    log.update(status, Output.print);
    log.update(status, Output.print);
    status.lan = null;
    log.update(status, Output.print);
    try std.testing.expectEqualStrings("phase: routing\nnetwork: Test\nlan: fd42:0:0:0:0:0:0:0/64\nlan: none\n", Output.buffer[0..Output.length]);
}
