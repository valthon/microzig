//! implementation of `string.h`

const std = @import("std");

// Implemented in compiler_rt:
// * memcpy
// * memset
// * memcmp
// * memmove

// TODO: strcspn
// TODO: strerror
// TODO: strncat
// TODO: strpbrk
// TODO: strspn

/// https://en.cppreference.com/w/c/string/byte/strchr
export fn strchr(str: ?[*:0]const c_char, ch: c_int) ?[*:0]c_char {
    const s = str orelse return null;

    const searched: c_char = @bitCast(@as(u8, @truncate(@as(c_uint, @bitCast(ch)))));

    var i: usize = 0;
    while (true) {
        const actual = s[i];
        if (actual == searched)
            return @constCast(s + i);
        if (actual == 0)
            return null;
        i += 1;
    }
}

/// https://en.cppreference.com/w/c/string/byte/strlen
export fn strlen(str: ?[*:0]const c_char) usize {
    const s = str orelse return 0;
    return std.mem.len(s);
}

export fn strnlen(str: ?[*:0]const u8, n: usize) usize {
    const s = str orelse return 0;
    return if (std.mem.findScalar(u8, s[0..n], 0)) |index| index else n;
}

/// https://en.cppreference.com/w/c/string/byte/strncmp
export fn strncmp(lhs: ?[*:0]const c_char, rhs: ?[*:0]const c_char, count: usize) c_int {
    const lhs_s: [*:0]const u8 = @ptrCast(lhs orelse return if (rhs != null) 1 else 0);
    const rhs_s: [*:0]const u8 = @ptrCast(rhs orelse return if (lhs != null) -1 else 0);

    var i: usize = 0;
    while (i < count) {
        const l = lhs_s[i];
        const r = rhs_s[i];

        const d = @as(c_int, l) - @as(c_int, r);
        if (d != 0)
            return d;

        if (l == 0 and r == 0)
            return 0;
        std.debug.assert(l != 0);
        std.debug.assert(r != 0);

        i += 1;
    }
    return 0;
}

export fn memchr(ptr: [*]const u8, ch: c_int, n: usize) ?[*]u8 {
    const byte: u8 = @truncate(@as(c_uint, @bitCast(ch)));
    const index = std.mem.findScalar(u8, ptr[0..n], byte) orelse return null;
    return @constCast(ptr + index);
}

export fn strcmp(lhs: [*:0]const u8, rhs: [*:0]const u8) c_int {
    var i: usize = 0;
    while (lhs[i] != 0 and lhs[i] == rhs[i]) : (i += 1) {}
    return @as(c_int, lhs[i]) - @as(c_int, rhs[i]);
}

export fn strcpy(dst: [*]u8, src: [*:0]const u8) [*]u8 {
    const length = std.mem.len(src) + 1;
    @memcpy(dst[0..length], src[0..length]);
    return dst;
}

export fn strncpy(dst: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    var i: usize = 0;
    while (i < n and src[i] != 0) : (i += 1) dst[i] = src[i];
    @memset(dst[i..n], 0);
    return dst;
}

export fn strcat(dst: [*:0]u8, src: [*:0]const u8) [*]u8 {
    _ = strcpy(dst + std.mem.len(dst), src);
    return dst;
}

export fn strrchr(str: [*:0]const u8, ch: c_int) ?[*]u8 {
    const byte: u8 = @truncate(@as(c_uint, @bitCast(ch)));
    const index = std.mem.findScalarLast(u8, str[0 .. std.mem.len(str) + 1], byte) orelse return null;
    return @constCast(str + index);
}

export fn strstr(haystack: [*:0]const u8, needle: [*:0]const u8) ?[*]u8 {
    const index = std.mem.find(u8, std.mem.span(haystack), std.mem.span(needle)) orelse return null;
    return @constCast(haystack + index);
}

test "search" {
    const s = "a.b.c";
    const bytes: [*:0]const u8 = s;
    try std.testing.expectEqual(@as(?[*]u8, @constCast(bytes + 1)), memchr(s, '.', 5));
    try std.testing.expectEqual(null, memchr(s, 'c', 4));
    try std.testing.expectEqual(@as(?[*]u8, @constCast(bytes + 3)), strrchr(s, '.'));
    try std.testing.expectEqual(@as(?[*]u8, @constCast(bytes + 5)), strrchr(s, 0));
    try std.testing.expectEqual(null, strrchr(s, 'x'));
    try std.testing.expectEqual(@as(?[*]u8, @constCast(bytes + 2)), strstr(s, "b.c"));
    try std.testing.expectEqual(@as(?[*]u8, @constCast(bytes)), strstr(s, ""));
    try std.testing.expectEqual(null, strstr(s, "b.d"));
}

test "compare" {
    try std.testing.expectEqual(0, strcmp("ab", "ab"));
    try std.testing.expect(strcmp("ab", "abc") < 0);
    try std.testing.expect(strcmp("a\xff", "ab") > 0);
}

test "copy" {
    var buf: [6]u8 = @splat('x');
    _ = strcpy(&buf, "ab");
    try std.testing.expectEqualSlices(u8, "ab\x00xxx", &buf);
    _ = strcat(buf[0..2 :0], "c");
    try std.testing.expectEqualSlices(u8, "abc\x00xx", &buf);
    _ = strncpy(&buf, "xyz", 5);
    try std.testing.expectEqualSlices(u8, "xyz\x00\x00x", &buf);
    _ = strncpy(&buf, "pqr", 2);
    try std.testing.expectEqualSlices(u8, "pqz\x00\x00x", &buf);
}
