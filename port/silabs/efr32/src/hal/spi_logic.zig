const std = @import("std");

const Rate = struct { register: u20, nominal: u32, worst: u32 };

pub fn divider(legacy: bool, hz: u32, divisor: u2, high_ppm: u32, max_hz: u32) ?Rate {
    if (max_hz == 0) return null;
    // RM §§20.3.3.2, 20.5 CLKDIV, 21.3.3.2. USART's DIV field omits
    // the three reserved low bits of the register.
    const scale: u64 = if (legacy) 32 else 1;
    const factor: u64 = @as(u64, divisor) * (if (legacy) @as(u64, 2) else 1);
    const base: u64 = @as(u64, hz) * scale;
    const worst = base * (1_000_000 + @as(u64, high_ppm));
    const units = @max(scale, std.math.divCeil(u64, worst, factor * max_hz * 1_000_000) catch unreachable);
    const register = units - scale;
    if (register > if (legacy) @as(u64, std.math.maxInt(u20)) else std.math.maxInt(u8)) return null;
    return .{
        .register = @intCast(register),
        .nominal = @intCast(base / (factor * units)),
        .worst = @intCast(std.math.divCeil(u64, worst, factor * units * 1_000_000) catch unreachable),
    };
}

pub const Kind = enum { write, read, combined, duplex };
pub const Plan = struct { total: usize, skip: usize };

pub fn plan(kind: Kind, writes: []const []const u8, reads: []const []u8) ?Plan {
    const sent = total(writes) orelse return null;
    const received = total(reads) orelse return null;
    // Combined transfers consume the entire command before storing replies.
    if (kind == .duplex) {
        for (writes) |src| for (reads) |dst| {
            if (overlap(src, dst)) return null;
        };
    }
    for (reads, 0..) |dst, index| for (reads[0..index]) |earlier| {
        if (overlap(dst, earlier)) return null;
    };
    return switch (kind) {
        .write => .{ .total = sent, .skip = sent },
        .read => .{ .total = received, .skip = 0 },
        .combined => .{ .total = std.math.add(usize, sent, received) catch return null, .skip = sent },
        .duplex => if (sent == received) .{ .total = sent, .skip = 0 } else null,
    };
}

pub fn overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const left = @intFromPtr(a.ptr);
    const right = @intFromPtr(b.ptr);
    return if (left <= right) right - left < a.len else left - right < b.len;
}

fn total(chunks: anytype) ?usize {
    var count: usize = 0;
    for (chunks) |part| count = std.math.add(usize, count, part.len) catch return null;
    return count;
}

pub fn Cursor(comptime Slice: type) type {
    return struct {
        chunks: []const Slice,
        offset: usize = 0,

        pub fn next(self: *@This()) ?@TypeOf(&@as(Slice, undefined)[0]) {
            while (self.chunks.len != 0) {
                const part = self.chunks[0];
                if (self.offset < part.len) {
                    defer self.offset += 1;
                    return &part[self.offset];
                }
                self.chunks = self.chunks[1..];
                self.offset = 0;
            }
            return null;
        }
    };
}

test "SPI divider chooses the fastest permitted encoding" {
    const testing = std.testing;
    for ([_]bool{ false, true }) |legacy| {
        for ([_]u32{ 300_000, 1_000_000, 12_345_678, 48_000_000 }) |ceiling| {
            const hz = 39_000_001;
            const tolerance = 150;
            const factor: u64 = if (legacy) 2 else 1;
            const scale: u64 = if (legacy) 32 else 1;
            const numerator: u64 = @as(u64, hz) * scale * (1_000_000 + tolerance);
            const resolution: u64 = factor * 1_000_000 * ceiling;
            const selected = divider(legacy, hz, 1, tolerance, ceiling) orelse return error.TestUnexpectedResult;
            const actual_units = scale + selected.register;
            try testing.expect(actual_units * resolution >= numerator);
            if (actual_units > scale) try testing.expect((actual_units - 1) * resolution < numerator);
        }
    }
    try testing.expectEqual(null, divider(false, 78_000_000, 1, 0, 300_000));
    try testing.expectEqual(null, divider(true, 78_000_000, 1, 0, 0));
}

test "SPI vector planning, gaps and duplex overlap" {
    const testing = std.testing;
    var rx = [_]u8{ 1, 2, 3 };
    try testing.expectEqual(Plan{ .total = 5, .skip = 2 }, plan(.combined, &.{ "", "ab" }, &.{ rx[0..0], &rx }).?);
    try testing.expectEqual(Plan{ .total = 0, .skip = 0 }, plan(.duplex, &.{""}, &.{rx[0..0]}).?);
    try testing.expectEqual(null, plan(.duplex, &.{"ab"}, &.{&rx}));
    try testing.expectEqual(null, plan(.duplex, &.{rx[0..1]}, &.{rx[0..1]}));
    try testing.expectEqual(null, plan(.combined, &.{"ab"}, &.{ rx[0..2], rx[1..3] }));
    var cursor: Cursor([]const u8) = .{ .chunks = &.{ "", "a", "", "bc", "" } };
    for ("abc") |byte| try testing.expectEqual(byte, cursor.next().?.*);
    try testing.expectEqual(null, cursor.next());
}

pub fn disconnect(io: anytype) void {
    if (!io.is_selected()) return;
    io.release_select();
    io.end_selection();
}

pub fn admit_connection(selected: bool, limit: anytype) error{ DeviceBusy, Timeout }!void {
    if (selected) return error.DeviceBusy;
    if (limit.expired()) return error.Timeout;
}

pub fn admit_teardown(selected: bool) error{DeviceBusy}!void {
    if (selected) return error.DeviceBusy;
}

test "SPI Connect rejects contention before evaluating the deadline" {
    const testing = std.testing;
    const Limit = struct {
        timed_out: bool,

        pub fn expired(self: @This()) bool {
            return self.timed_out;
        }
    };
    try testing.expectError(error.DeviceBusy, admit_connection(true, Limit{ .timed_out = true }));
    try testing.expectError(error.Timeout, admit_connection(false, Limit{ .timed_out = true }));
    try admit_connection(false, Limit{ .timed_out = false });
}

test "SPI Disconnect releases CS before ending selection and is idempotent" {
    const testing = std.testing;
    const Device = struct {
        selected: bool = true,
        asserted: bool = true,

        pub fn release_select(self: *@This()) void {
            if (!self.selected or !self.asserted) @panic("invalid release");
            self.asserted = false;
        }

        pub fn is_selected(self: *@This()) bool {
            return self.selected;
        }

        pub fn end_selection(self: *@This()) void {
            if (self.asserted) @panic("selection ended before CS release");
            self.selected = false;
        }
    };
    var device: Device = .{};
    disconnect(&device);
    disconnect(&device);
    try testing.expect(!device.selected and !device.asserted);
}

test "SPI Deinit requires a released selection" {
    try std.testing.expectError(error.DeviceBusy, admit_teardown(true));
    try admit_teardown(false);
}
