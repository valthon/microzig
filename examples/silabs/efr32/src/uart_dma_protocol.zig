const std = @import("std");
pub const rates = [_]u32{ 115200, 230400, 460800, 921600 };

pub const Parser = struct {
    frame: [9]u8 = @splat(0xff),
    last_valid: u64 = 0,
    last_octet: u64 = 0,

    pub fn expire(self: *Parser, now: u64, rate: u32) bool {
        // At the default rate only silence can invalidate a partial command.
        // At other rates even continuous noise must allow recovery.
        const start = if (rate == rates[0]) self.last_octet else self.last_valid;
        if (now - start < 3_000_000) return false;
        self.* = .{ .last_valid = now, .last_octet = now };
        return true;
    }

    pub fn discard(self: *Parser) void {
        // Zero is the first byte of the sync word. Never synthesize it.
        self.frame = @splat(0xff);
    }

    pub fn push(self: *Parser, b: u8, now: u64) ?struct { op: u8, arg: u8 } {
        self.last_octet = now;
        const frame = &self.frame;
        std.mem.copyForwards(u8, frame[0..8], frame[1..]);
        frame[8] = b;
        if (!std.mem.eql(u8, frame[0..5], "\x00MG24") or b != 0x7e or frame[7] != (frame[5] ^ frame[6] ^ 0xa5)) return null;
        return .{ .op = frame[5], .arg = frame[6] };
    }
};

test "every split of every command survives the default-rate timeout boundary" {
    for ("BPFKC", [_]u8{ 3, 1, 0, 0, 0 }) |op, arg| {
        const bytes = "\x00MG24".* ++ [_]u8{ op, arg, op ^ arg ^ 0xa5, 0x7e };
        for (1..bytes.len) |split| {
            var parser = Parser{};
            for (bytes, 0..) |b, i| {
                const now: u64 = if (i < split) 2_999_999 else 3_000_001;
                _ = parser.expire(now, rates[0]);
                if (parser.push(b, now)) |cmd| {
                    try std.testing.expectEqual(bytes.len - 1, i);
                    try std.testing.expectEqual(op, cmd.op);
                    try std.testing.expectEqual(arg, cmd.arg);
                } else try std.testing.expect(i != bytes.len - 1);
            }
        }
    }
}

test "fallback at a high rate and silence at the default discard stale fragments" {
    for (rates) |rate| {
        var parser = Parser{ .last_valid = 17 };
        for ("\x00MG24B") |b| _ = parser.push(b, 2_999_999);
        try std.testing.expect(!parser.expire(3_000_016, rate));
        const deadline: u64 = if (rate == rates[0]) 5_999_999 else 3_000_017;
        try std.testing.expect(parser.expire(deadline, rate));
        for ([_]u8{ 3, 'B' ^ 3 ^ 0xa5, 0x7e }) |b| try std.testing.expect(parser.push(b, deadline) == null);
    }
}

test "a discarded NUL cannot prefix a command across a loss or timeout" {
    var parser = Parser{};
    _ = parser.push(0, 1);
    parser.discard();
    for ("MG24B".* ++ [_]u8{ 3, 'B' ^ 3 ^ 0xa5, 0x7e }) |b| try std.testing.expect(parser.push(b, 2) == null);
}
