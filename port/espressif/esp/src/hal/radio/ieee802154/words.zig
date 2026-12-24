//! Frame octets moved a word at a time, for the masked paths of the radio
//! interrupt. `@memcpy` and `std.mem.eql` can become calls to octet loops, and
//! the core has no unaligned load, so these split each slice at the word
//! boundaries. No load or store touches an octet outside the slices.
const std = @import("std");

/// Four octets at any alignment, least significant first.
pub inline fn load(bytes: *const [4]u8) u32 {
    return bytes[0] | @as(u32, bytes[1]) << 8 | @as(u32, bytes[2]) << 16 | @as(u32, bytes[3]) << 24;
}

/// `load`'s inverse.
pub inline fn store(bytes: *[4]u8, value: u32) void {
    inline for (bytes, 0..) |*byte, i| byte.* = @truncate(value >> 8 * i);
}

/// The octets before the first word boundary, at most `bytes.len`.
inline fn head_len(bytes: []const u8) usize {
    return @min(-%@intFromPtr(bytes.ptr) & 3, bytes.len);
}

/// Successive words of a slice at any alignment, with zeros past its end.
pub const Reader = struct {
    next: [*]const u8,
    left: usize,
    /// Octets read and not returned yet, in the low `held` bits.
    carry: u32,
    held: u5,

    pub inline fn init(bytes: []const u8) Reader {
        const head = head_len(bytes);
        return .{
            .next = bytes.ptr + head,
            .left = bytes.len - head,
            .carry = partial(bytes[0..head]),
            .held = @intCast(head * 8),
        };
    }

    pub inline fn word(self: *Reader) u32 {
        if (self.left >= 4) return self.whole_words(1)[0];
        defer self.left = 0;
        return self.shift(partial(self.next[0..self.left]));
    }

    /// Words of which at least `count * 4` octets are left.
    pub inline fn whole_words(self: *Reader, comptime count: usize) [count]u32 {
        const source: *const [count]u32 = @ptrCast(@alignCast(self.next));
        self.next += count * 4;
        self.left -= count * 4;
        var result: [count]u32 = undefined;
        inline for (&result, 0..) |*out, i| out.* = self.shift(std.mem.littleToNative(u32, source[i]));
        return result;
    }

    inline fn shift(self: *Reader, loaded: u32) u32 {
        // An aligned slice needs no shifts.
        if (self.held == 0) return loaded;
        defer self.carry = loaded >> 1 >> (31 - self.held);
        return self.carry | loaded << self.held;
    }

    /// Up to three octets, least significant first.
    inline fn partial(bytes: []const u8) u32 {
        var value: u32 = 0;
        var i = bytes.len;
        while (i != 0) {
            i -= 1;
            value = value << 8 | bytes[i];
        }
        return value;
    }
};

/// Copy into memory that another bus master reads.
pub fn copy(to: []volatile u8, from: []const u8) void {
    const head = head_len(@volatileCast(to));
    for (to[0..head], from[0..head]) |*out, byte| out.* = byte;
    const body: []volatile u32 = words_of([]volatile u32, to[head..]);
    var reader: Reader = .init(from[head..to.len]);
    var done: usize = 0;
    // The two buffers of a staged frame and of a settings generation have the same
    // alignment. A received frame can have another one.
    if (reader.held == 0) {
        while (body.len - done >= 4) : (done += 4) copy_four(body[done..][0..4], &reader);
    } else {
        // The octets that the reader carries are not in `left`.
        while (body.len - done >= 4 and reader.left >= 16) : (done += 4) copy_four(body[done..][0..4], &reader);
    }
    for (body[done..]) |*out| out.* = std.mem.nativeToLittle(u32, reader.word());
    var last = reader.word();
    for (to[head + body.len * 4 ..]) |*out| {
        out.* = @truncate(last);
        last >>= 8;
    }
}

inline fn copy_four(to: *volatile [4]u32, from: *Reader) void {
    const words = from.whole_words(4);
    inline for (to, words) |*out, value| out.* = std.mem.nativeToLittle(u32, value);
}

/// Read every octet of `actual` from memory and compare it with `expected`.
pub fn equal(actual: []const volatile u8, expected: []const u8) bool {
    const head = head_len(@volatileCast(actual));
    for (actual[0..head], expected[0..head]) |observed, byte| {
        if (observed != byte) return false;
    }
    const body: []const volatile u32 = words_of([]const volatile u32, actual[head..]);
    var reader: Reader = .init(expected[head..actual.len]);
    var done: usize = 0;
    if (reader.held == 0) while (body.len - done >= 4) : (done += 4) {
        const next = reader.whole_words(4);
        inline for (body[done..][0..4], next) |*observed, value| {
            if (std.mem.littleToNative(u32, observed.*) != value) return false;
        }
    };
    for (body[done..]) |*observed| {
        if (std.mem.littleToNative(u32, observed.*) != reader.word()) return false;
    }
    var last = reader.word();
    for (actual[head + body.len * 4 ..]) |observed| {
        if (observed != @as(u8, @truncate(last))) return false;
        last >>= 8;
    }
    return true;
}

/// The whole words of a slice, which starts at a boundary if it has any.
inline fn words_of(comptime Words: type, bytes: anytype) Words {
    const len = bytes.len / 4;
    if (len == 0) return &.{};
    const first: @TypeOf(@as(Words, undefined).ptr) = @ptrCast(@alignCast(bytes.ptr));
    return first[0..len];
}

/// Distinct octets around and inside every slice under test.
fn pattern(comptime step: u8) [140]u8 {
    var bytes: [140]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * step + 0x81);
    return bytes;
}

test "words load and store least significant octet first" {
    var bytes = [_]u8{ 0, 1, 2, 3, 0x84, 5 };
    try std.testing.expectEqual(@as(u32, 0x84030201), load(bytes[1..5]));
    store(bytes[1..5], 0xf4e3d2c1);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0xc1, 0xd2, 0xe3, 0xf4, 5 }, &bytes);
}

test "a reader returns every length at every alignment and then zeros" {
    const source align(4) = pattern(29);
    for (0..4) |offset| for (0..129) |len| {
        var reader: Reader = .init(source[offset..][0..len]);
        for (0..len / 4 + 3) |index| {
            var expected: [4]u8 = @splat(0);
            for (&expected, index * 4..) |*byte, i| {
                if (i < len) byte.* = source[offset + i];
            }
            try std.testing.expectEqual(load(&expected), reader.word());
        }
    };
}

test "a copy writes every length between every pair of alignments and nothing else" {
    const source align(4) = pattern(29);
    for (0..4) |to| for (0..4) |from| for (0..129) |len| {
        var actual align(4) = pattern(31);
        var expected = actual;
        for (expected[to..][0..len], source[from..][0..len]) |*out, byte| out.* = byte;
        copy(actual[to..][0..len], source[from..][0..len]);
        try std.testing.expectEqualSlices(u8, &expected, &actual);
    };
}

test "a comparison finds one wrong octet at every place and ignores those outside" {
    const source align(4) = pattern(29);
    for (0..4) |to| for (0..4) |from| for (0..129) |len| {
        var actual align(4) = pattern(31);
        const compared = actual[to..][0..len];
        const expected = source[from..][0..len];
        copy(compared, expected);
        try std.testing.expect(equal(compared, expected));
        for (compared) |*byte| {
            byte.* ^= 0x80;
            try std.testing.expect(!equal(compared, expected));
            byte.* ^= 0x80;
        }
    };
}
