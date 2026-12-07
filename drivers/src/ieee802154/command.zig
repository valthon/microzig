const std = @import("std");

pub const Channels = struct {
    values: [16]u8 = undefined,
    len: usize = 0,
    dwell_us: u64 = 100_000,
};

pub const Start = struct {
    channels: Channels,
    id: []const u8,
    time_us: ?u64,
    bad_fcs: bool,
};

pub const Command = union(enum) {
    start: Start,
    tune: Channels,
    stop,
    status,
    invalid: []const u8,
};

pub const max_id_len = 64;

pub fn parse(line: []const u8) Command {
    var tokens = std.mem.tokenizeAny(u8, line, " \t");
    const name = tokens.next() orelse return .{ .invalid = "error unknown command" };
    const kind = std.meta.stringToEnum(enum { start, tune, stop, status }, name) orelse
        return .{ .invalid = "error unknown command" };

    return switch (kind) {
        .start => .{ .start = parse_settings(&tokens, true) orelse return .{ .invalid = "error start invalid" } },
        .tune => .{ .tune = (parse_settings(&tokens, false) orelse return .{ .invalid = "error tune invalid" }).channels },
        .stop => if (tokens.next() == null) .stop else .{ .invalid = "error stop invalid" },
        .status => if (tokens.next() == null) .status else .{ .invalid = "error status invalid" },
    };
}

fn parse_settings(tokens: *std.mem.TokenIterator(u8, .any), start: bool) ?Start {
    var result: Start = .{ .channels = .{}, .id = "", .time_us = null, .bad_fcs = false };
    var seen: std.EnumSet(enum { channels, dwell, id, time, fcs }) = .{};
    while (tokens.next()) |arg| {
        const equals = std.mem.indexOfScalar(u8, arg, '=') orelse return null;
        const key = std.meta.stringToEnum(@TypeOf(seen).Key, arg[0..equals]) orelse return null;
        const value = arg[equals + 1 ..];
        if (seen.contains(key) or value.len == 0) return null;
        seen.insert(key);
        switch (key) {
            .channels => parse_channels(&result.channels, value) orelse return null,
            .dwell => {
                const ms = decimal(u32, value) orelse return null;
                if (ms < 10) return null;
                result.channels.dwell_us = @as(u64, ms) * 1000;
            },
            .id => {
                if (!start or value.len > max_id_len) return null;
                for (value) |byte| if (!std.ascii.isHex(byte)) return null;
                result.id = value;
            },
            .time => {
                if (!start) return null;
                result.time_us = decimal(u64, value) orelse return null;
            },
            .fcs => {
                if (!start) return null;
                if (std.mem.eql(u8, value, "all")) {
                    result.bad_fcs = true;
                } else if (!std.mem.eql(u8, value, "good")) return null;
            },
        }
    }
    return if (seen.contains(.channels)) result else null;
}

fn parse_channels(channels: *Channels, list: []const u8) ?void {
    var parts = std.mem.splitScalar(u8, list, ',');
    var seen: u16 = 0;
    while (parts.next()) |part| {
        var range = std.mem.splitScalar(u8, part, '-');
        const first = decimal(u8, range.first()) orelse return null;
        const last = if (range.next()) |end| decimal(u8, end) orelse return null else first;
        if (first < 11 or last > 26 or last < first or range.next() != null) return null;
        for (first..@as(usize, last) + 1) |ch| {
            const bit = @as(u16, 1) << @intCast(ch - 11);
            if (seen & bit != 0) continue;
            seen |= bit;
            channels.values[channels.len] = @intCast(ch);
            channels.len += 1;
        }
    }
}

fn decimal(comptime T: type, value: []const u8) ?T {
    for (value) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(T, value, 10) catch null;
}
