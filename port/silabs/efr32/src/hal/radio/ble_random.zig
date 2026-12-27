//! Controller randomness. Only counter reservation needs exclusion. An interrupt
//! may use the same generator even while software AES is in progress.
const std = @import("std");
const Mask = @import("ble_calls.zig").Mask;
const Block = [16]u8;
const Aes = std.crypto.core.aes.Aes128;

pub const Generator = struct {
    key: Block,
    counter: u128,

    pub fn seed(self: *Generator, bytes: *const [32]u8) void {
        self.key = bytes[0..16].*;
        self.counter = std.mem.readInt(u128, bytes[16..32], .big);
    }

    fn reserve(self: *Generator, comptime mask: Mask) u128 {
        const old = mask.enter();
        defer mask.leave(old);
        const value = self.counter;
        self.counter +%= 1;
        return value;
    }

    pub fn fill(self: *Generator, comptime mask: Mask, comptime encrypt: anytype, failures: *u32, out: []u8) void {
        var stream: Block = undefined;
        defer std.crypto.secureZero(u8, &stream);
        var input: Block = undefined;
        defer std.crypto.secureZero(u8, &input);
        var rest = out;
        while (rest.len != 0) {
            std.mem.writeInt(u128, &input, self.reserve(mask), .big);
            encrypt(&self.key, &input, &stream) catch {
                _ = @atomicRmw(u32, failures, .Add, 1, .monotonic);
                var cipher = Aes.initEnc(self.key);
                defer std.crypto.secureZero(u8, std.mem.asBytes(&cipher));
                cipher.encrypt(&stream, &input);
            };
            const n = @min(rest.len, stream.len);
            @memcpy(rest[0..n], stream[0..n]);
            rest = rest[n..];
        }
    }
};

const Fake = struct {
    const mask: Mask = .{ .enter = enter, .leave = leave };
    var generator: Generator = undefined;
    var nested: bool = false;
    var next: u128 = undefined;
    var failures: u32 = 0;
    var fail: bool = false;

    fn interrupt() void {
        if (nested) return;
        nested = true;
        defer nested = false;
        var block: Block = undefined;
        generator.fill(mask, encrypt, &failures, &block);
    }

    fn enter() bool {
        interrupt();
        return false;
    }

    fn leave(_: bool) void {
        interrupt();
    }

    fn encrypt(key: *const Block, input: *const Block, out: *Block) error{Busy}!void {
        interrupt();
        // Three nested requests surround each outer block. The one before
        // entry reserves first, the other two run before outer encryption.
        const value = std.mem.readInt(u128, input, .big);
        if (nested) {
            if (value != next) @panic("nested counter reused");
            next +%= if (next % 4 == 0) 2 else 1;
        } else if (value != next -% 3) @panic("outer counter reused");
        if (fail) return error.Busy;
        Aes.initEnc(key.*).encrypt(out, input);
    }
};

test "nested requests around reservation and encryption, all tails and software fallback" {
    const bytes = @as([16]u8, @splat(0x55)) ++ @as([15]u8, @splat(0xff)) ++ [_]u8{0xfc};
    const cipher = Aes.initEnc(bytes[0..16].*);
    for ([_]bool{ false, true }) |fail| {
        Fake.fail = fail;
        for (0..262) |len| {
            Fake.generator.seed(&bytes);
            Fake.next = Fake.generator.counter;
            var out: [262]u8 = @splat(0xaa);
            Fake.failures = 0;
            Fake.generator.fill(Fake.mask, Fake.encrypt, &Fake.failures, out[0..len]);
            const blocks = (len + 15) / 16;
            try std.testing.expectEqual(if (fail) blocks * 4 else 0, Fake.failures);
            try std.testing.expectEqual(0xaa, out[len]);
            var offset: usize = 0;
            while (offset < len) : (offset += 16) {
                var input: Block = undefined;
                std.mem.writeInt(u128, &input, @as(u128, offset / 16) * 4 -% 3, .big);
                var expected: Block = undefined;
                cipher.encrypt(&expected, &input);
                const n = @min(16, len - offset);
                try std.testing.expectEqualSlices(u8, expected[0..n], out[offset..][0..n]);
            }
            try std.testing.expectEqual(Fake.next, Fake.generator.counter);
        }
    }
}
