const std = @import("std");

const Name = struct {
    bytes: []const u8,
    pos: usize,
    end: ?usize = null,
    remaining: usize = 255,

    // Compression pointers refer to an earlier occurrence of a suffix.
    fn label(self: *Name) ?[]const u8 {
        while (self.pos < self.bytes.len) {
            const len = self.bytes[self.pos];
            if (len >= 192) {
                if (self.pos + 2 > self.bytes.len) return null;
                const target = std.mem.readInt(u16, self.bytes[self.pos..][0..2], .big) & 0x3fff;
                if (target < 12 or target >= self.pos) return null;
                if (self.end == null) self.end = self.pos + 2;
                self.pos = target;
                continue;
            }
            self.pos += 1;
            if (len > 63 or len >= self.remaining or self.pos + len > self.bytes.len) return null;
            self.remaining -= 1 + len;
            const result = self.bytes[self.pos..][0..len];
            self.pos += len;
            return result;
        }
        return null;
    }

    fn after(self: Name) usize {
        return self.end orelse self.pos;
    }
};

pub fn questions_match(request: []const u8, response: []const u8) bool {
    if (request.len < 12 or response.len < 12 or request[4] != 0 or
        request[5] == 0 or request[5] > 2 or !std.mem.eql(u8, request[4..6], response[4..6])) return false;
    var i: usize = 12;
    var j: usize = 12;
    for (0..request[5]) |_| {
        var a: Name = .{ .bytes = request, .pos = i };
        var b: Name = .{ .bytes = response, .pos = j };
        while (true) {
            const expected = a.label() orelse return false;
            if (!std.ascii.eqlIgnoreCase(expected, b.label() orelse return false)) return false;
            if (expected.len == 0) break;
        }
        i = a.after();
        j = b.after();
        if (i + 4 > request.len or j + 4 > response.len or
            !std.mem.eql(u8, request[i..][0..4], response[j..][0..4])) return false;
        i += 4;
        j += 4;
    }
    return true;
}

test "question matching compares expanded labels, type and class in order" {
    const header = "\x00\x00\x01\x00\x00\x02\x00\x00\x00\x00\x00\x00";
    const first = header ++ "\x03box\x07example\x00\x00\x21\x00\x01";
    const pair = first ++ "\x03box\x07example\x00\x00\x10\x00\x01";
    const compressed = first ++ "\xc0\x0c\x00\x10\x00\x01";
    try std.testing.expect(questions_match(pair, compressed));
    try std.testing.expect(questions_match(compressed, pair));
    // Names are case-insensitive (RFC 1035 section 2.3.3).
    try std.testing.expect(questions_match(pair, header ++ "\x03Box\x07EXAMPLE\x00\x00\x21\x00\x01\xc0\x0c\x00\x10\x00\x01"));
    try std.testing.expect(!questions_match(pair, first ++ "\xc0\x10\x00\x10\x00\x01"));
    try std.testing.expect(!questions_match(pair, first ++ "\xc0\x0c\x00\x10\x00\x02"));
    try std.testing.expect(!questions_match(pair, first ++ "\xc0"));
    try std.testing.expect(!questions_match(pair, first ++ "\xc0\x1d\x00\x10\x00\x01"));
}
