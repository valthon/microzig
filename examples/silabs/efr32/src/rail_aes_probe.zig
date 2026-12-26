//! The calls of `rail_calls_probe` that end in a block of the radio's AES engine.
//! They are apart from the image so that a test on the host can run them.
const std = @import("std");

/// The seed needs a started radio.
pub fn run(calls: anytype, results: anytype) void {
    const aes = calls.aes.?;
    var seed: [4]u8 = undefined;
    // This image does not claim the Secure Engine.
    results.check("aes.random", !aes.random(&seed), "false", .{});
    calls.mask();
    const filled = calls.entropy(&seed);
    calls.unmask();
    // A short read leaves the rest of the seed undefined, and the engine may not run without one.
    if (!filled) return results.check("entropy, seed", false, "short read", .{});
    results.check("entropy, seed", true, "{x}", .{&seed});

    // FIPS 197, appendix C.1.
    var key: [16]u8 = undefined;
    for (&key, 0..) |*octet, i| octet.* = @intCast(i);
    var input: [16]u8 = undefined;
    for (&input, 0..) |*octet, i| octet.* = @intCast(i * 0x11);
    var output: [16]u8 = undefined;
    const answer = [_]u8{ 0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30, 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a };
    aes.seed(std.mem.readInt(u32, &seed, .little));
    if (aes.block(&key, &output, &input)) {
        results.check("aes.block", std.mem.eql(u8, &output, &answer), "{x}", .{&output});
    } else |err| results.check("aes.block", false, "{t}", .{err});
}

const Results = struct {
    failed: ?[]const u8 = null,
    count: u32 = 0,

    fn check(self: *Results, comptime name: []const u8, pass: bool, comptime fmt: []const u8, args: anytype) void {
        self.count += 1;
        var line: [128]u8 = undefined;
        _ = std.mem.print(&line, fmt, args) catch unreachable;
        if (!pass) self.failed = self.failed orelse name;
    }
};

/// Fills as much of a buffer as `available` allows, as RAIL does.
const FakeCalls = struct {
    const bits = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    var available: usize = undefined;
    var seeds: std.ArrayList(u32) = undefined;
    var seed_buffer: [4]u32 = undefined;
    var blocks: u32 = undefined;

    aes: ?struct {
        fn random(_: @This(), _: *[4]u8) bool {
            return false;
        }

        fn seed(_: @This(), value: u32) void {
            seeds.appendAssumeCapacity(value);
        }

        fn block(_: @This(), key: *const [16]u8, output: *[16]u8, input: *const [16]u8) error{Timeout}!void {
            blocks += 1;
            std.crypto.core.aes.Aes128.initEnc(key.*).encrypt(output, input);
        }
    } = .{},

    fn start(count: usize) FakeCalls {
        available = count;
        seeds = .initBuffer(&seed_buffer);
        blocks = 0;
        return .{};
    }

    fn mask(_: FakeCalls) void {}
    fn unmask(_: FakeCalls) void {}

    fn entropy(_: FakeCalls, out: []u8) bool {
        const count = @min(out.len, available);
        @memcpy(out[0..count], bits[0..count]);
        return count == out.len;
    }
};

test "a full seed is used" {
    var results: Results = .{};
    run(FakeCalls.start(4), &results);
    try std.testing.expectEqual(null, results.failed);
    try std.testing.expectEqualSlices(u32, &.{0x44332211}, FakeCalls.seeds.items);
    try std.testing.expectEqual(1, FakeCalls.blocks);
}

test "a short read of the entropy seeds nothing" {
    for (0..4) |available| {
        var results: Results = .{};
        run(FakeCalls.start(available), &results);
        try std.testing.expectEqualStrings("entropy, seed", results.failed.?);
        try std.testing.expectEqual(0, FakeCalls.seeds.items.len);
        try std.testing.expectEqual(0, FakeCalls.blocks);
    }
}
