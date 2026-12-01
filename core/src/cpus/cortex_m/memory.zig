//! Opt-in C memory routines for freestanding Cortex-M firmware.

const builtin = @import("builtin");
const std = @import("std");

const Word = u32;
const word_size = @sizeOf(Word);
const word_mask = word_size - 1;

pub fn export_symbols() void {
    comptime {
        const target = builtin.target;
        if (target.os.tag != .freestanding or target.cpu.arch != .thumb or
            !std.Target.arm.featureSetHas(target.cpu.features, .mclass))
            @compileError("Cortex-M memory exports require a freestanding Cortex-M target");

        @export(&copy, .{ .name = "memcpy", .linkage = .strong });
        @export(&set, .{ .name = "memset", .linkage = .strong });
        @export(&move, .{ .name = "memmove", .linkage = .strong });
    }
}

fn copy(noalias dest: ?[*]u8, noalias src: ?[*]const u8, len: usize) callconv(.c) ?[*]u8 {
    @setRuntimeSafety(false);
    if (len != 0) copy_forward(dest.?, src.?, len);
    return dest;
}

fn set(dest: ?[*]u8, value: c_int, len: usize) callconv(.c) ?[*]u8 {
    @setRuntimeSafety(false);
    if (len == 0) return dest;

    const bytes: [*]volatile u8 = dest.?;
    const byte: u8 = @truncate(@as(c_uint, @bitCast(value)));
    const head = @min(len, (0 -% @intFromPtr(bytes)) & word_mask);
    for (0..head) |i| bytes[i] = byte;

    const word_count = (len - head) / word_size;
    const word: Word = @as(Word, byte) * 0x01010101;
    if (word_count != 0) {
        const words: [*]volatile Word = @ptrCast(@alignCast(bytes + head));
        for (0..word_count) |i| words[i] = word;
    }
    for (head + word_count * word_size..len) |i| bytes[i] = byte;
    return dest;
}

fn move(dest: ?[*]u8, src: ?[*]const u8, len: usize) callconv(.c) ?[*]u8 {
    @setRuntimeSafety(false);
    if (len == 0 or @intFromPtr(dest) == @intFromPtr(src)) return dest;

    const dest_addr = @intFromPtr(dest);
    const src_addr = @intFromPtr(src);
    if (dest_addr < src_addr or dest_addr - src_addr >= len) {
        copy_forward(dest.?, src.?, len);
    } else {
        copy_backward(dest.?, src.?, len);
    }
    return dest;
}

// Volatile accesses prevent loop-idiom recognition from lowering these loops
// to calls to the very symbols they implement. Word accesses require both
// pointers to reach natural alignment at the same offset.
inline fn copy_forward(dest: [*]volatile u8, src: [*]const volatile u8, len: usize) void {
    @setRuntimeSafety(false);
    var offset: usize = 0;
    if ((@intFromPtr(dest) ^ @intFromPtr(src)) & word_mask == 0) {
        const head = @min(len, (0 -% @intFromPtr(dest)) & word_mask);
        while (offset < head) : (offset += 1) dest[offset] = src[offset];

        const word_count = (len - offset) / word_size;
        if (word_count != 0) {
            const dest_words: [*]volatile Word = @ptrCast(@alignCast(dest + offset));
            const src_words: [*]const volatile Word = @ptrCast(@alignCast(src + offset));
            for (0..word_count) |i| dest_words[i] = src_words[i];
            offset += word_count * word_size;
        }
    }
    while (offset < len) : (offset += 1) dest[offset] = src[offset];
}

inline fn copy_backward(dest: [*]volatile u8, src: [*]const volatile u8, len: usize) void {
    @setRuntimeSafety(false);
    var remaining = len;
    if ((@intFromPtr(dest) ^ @intFromPtr(src)) & word_mask == 0) {
        const tail = @min(len, (@intFromPtr(dest) +% len) & word_mask);
        while (remaining > len - tail) {
            remaining -= 1;
            dest[remaining] = src[remaining];
        }
        while (remaining >= word_size) {
            remaining -= word_size;
            const dest_word: *volatile Word = @ptrCast(@alignCast(dest + remaining));
            const src_word: *const volatile Word = @ptrCast(@alignCast(src + remaining));
            dest_word.* = src_word.*;
        }
    }
    while (remaining != 0) {
        remaining -= 1;
        dest[remaining] = src[remaining];
    }
}

test "copy and set for every byte alignment and lengths through 300" {
    var prng = std.Random.DefaultPrng.init(0x428);
    const random = prng.random();
    var lengths: [301]usize = undefined;
    for (&lengths, 0..) |*len, i| len.* = i;
    random.shuffle(usize, &lengths);

    var source: [308]u8 align(word_size) = undefined;
    var dest: [308]u8 align(word_size) = undefined;
    var expected: [308]u8 = undefined;
    random.bytes(&source);

    for (0..word_size) |dest_alignment| {
        const dst = word_size + dest_alignment;
        for (lengths) |len| {
            for (0..word_size) |src| {
                @memset(&dest, 0xa5);
                expected = dest;
                @memcpy(expected[dst..][0..len], source[src..][0..len]);
                try std.testing.expectEqual(dest[dst..].ptr, copy(dest[dst..].ptr, source[src..].ptr, len).?);
                try std.testing.expectEqualSlices(u8, &expected, &dest);
            }

            const value = random.int(c_int);
            @memset(&dest, 0xa5);
            expected = dest;
            @memset(expected[dst..][0..len], @truncate(@as(c_uint, @bitCast(value))));
            try std.testing.expectEqual(dest[dst..].ptr, set(dest[dst..].ptr, value, len).?);
            try std.testing.expectEqualSlices(u8, &expected, &dest);
        }
    }

    try std.testing.expectEqual(null, copy(null, null, 0));
    try std.testing.expectEqual(null, set(null, -1, 0));
}

test "move for both overlap directions and identical pointers" {
    var prng = std.Random.DefaultPrng.init(0x256);
    const random = prng.random();
    var initial: [316]u8 = undefined;
    var dest: [316]u8 align(word_size) = undefined;
    var expected: [316]u8 = undefined;
    random.bytes(&initial);

    // The two offset ranges exercise every alignment pair, including equal
    // alignments at a nonzero distance so that overlapping word moves run.
    for (0..2 * word_size) |src| {
        for (0..2 * word_size) |dst| {
            for (0..301) |len| {
                dest = initial;
                expected = initial;
                @memcpy(expected[dst..][0..len], initial[src..][0..len]);
                try std.testing.expectEqual(dest[dst..].ptr, move(dest[dst..].ptr, dest[src..].ptr, len).?);
                try std.testing.expectEqualSlices(u8, &expected, &dest);
            }
        }
    }
    try std.testing.expectEqual(null, move(null, null, 0));
}
