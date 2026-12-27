//! SHA-256 (FIPS 180-4) on the Secure Engine, with short runs in software.
//! See docs/design/efr32mg24-crypto.md.
const std = @import("std");
const Software = std.crypto.hash.sha2.Sha256;

/// The Secure Engine needs the same time for 64 bytes as for 1 KiB. Shorter
/// runs are faster in software.
pub const min_run = 512;
pub const run_max = 1024;

pub const Error = error{ Timeout, CommandRejected, HardwareFault };

const se = @import("se.zig");

/// Add whole blocks to a chaining value of native words. The state changes
/// only on success. During a P-256 job, in an interrupt handler and before
/// `se.init` software does all the work.
pub fn compress(state: *[8]u32, blocks: []const u8) Error!void {
    return compress_with(se, state, blocks);
}

/// Has the declarations of std's type that its HMAC and HKDF use. An error of
/// the engine makes it compute the same blocks in software, so it cannot
/// fail, and works in any context.
pub const Sha256 = Sha256With(se);

fn compress_with(comptime engine: type, state: *[8]u32, blocks: []const u8) Error!void {
    var next = state.*;
    defer std.crypto.secureZero(u32, &next);
    var engine_ran = false;
    var rest = blocks;
    while (rest.len != 0) {
        const run = rest[0..@min(rest.len, run_max)];
        rest = rest[run.len..];
        if (run.len >= min_run) {
            if (engine.sha256_blocks(&next, run)) |_| {
                engine_ran = true;
                continue;
            } else |err| switch (err) {
                // Nothing explains a mailbox that has just worked.
                error.Unavailable => if (engine_ran) return error.HardwareFault,
                error.WrongContext => {},
                else => |other| return other,
            }
        }
        compress_software(&next, run);
    }
    state.* = next;
}

fn Sha256With(comptime engine: type) type {
    return struct {
        pub const block_length = Software.block_length;
        pub const digest_length = Software.digest_length;
        pub const Options = struct {};
        const Self = @This();

        state: [8]u32 = initial_state,
        partial: [block_length]u8 = @splat(0),
        partial_len: u8 = 0,
        total_len: u64 = 0,

        pub fn init(_: Options) Self {
            return .{};
        }

        pub fn hash(input: []const u8, out: *[digest_length]u8, options: Options) void {
            var self: Self = .init(options);
            defer self.deinit();
            self.update(input);
            self.final(out);
        }

        pub fn update(self: *Self, input: []const u8) void {
            self.total_len += input.len;
            var rest = input;
            if (self.partial_len != 0) {
                const len = @min(rest.len, block_length - self.partial_len);
                @memcpy(self.partial[self.partial_len..][0..len], rest[0..len]);
                self.partial_len += @intCast(len);
                rest = rest[len..];
                if (self.partial_len < block_length) return;
                self.add(&self.partial);
                self.partial_len = 0;
            }
            const whole = rest.len - rest.len % block_length;
            self.add(rest[0..whole]);
            rest = rest[whole..];
            @memcpy(self.partial[0..rest.len], rest);
            self.partial_len = @intCast(rest.len);
        }

        /// Padding of FIPS 180-4 5.1.1.
        pub fn final(self: *Self, out: *[digest_length]u8) void {
            self.partial[self.partial_len] = 0x80;
            @memset(self.partial[self.partial_len + 1 ..], 0);
            if (self.partial_len >= block_length - 8) {
                self.add(&self.partial);
                self.partial = @splat(0);
            }
            std.mem.writeInt(u64, self.partial[block_length - 8 ..], self.total_len * 8, .big);
            self.add(&self.partial);
            for (self.state, 0..) |word, i| std.mem.writeInt(u32, out[4 * i ..][0..4], word, .big);
        }

        pub fn deinit(self: *Self) void {
            std.crypto.secureZero(u8, std.mem.asBytes(self));
        }

        fn add(self: *Self, blocks: []const u8) void {
            compress_with(engine, &self.state, blocks) catch compress_software(&self.state, blocks);
        }
    };
}

const initial_state = Software.init(.{}).s;

/// Whole blocks through std's public interface: with an empty buffer `update`
/// only compresses.
fn compress_software(state: *[8]u32, blocks: []const u8) void {
    var hash: Software = .init(.{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hash));
    hash.s = state.*;
    hash.update(blocks);
    state.* = hash.s;
}

/// A Secure Engine that computes in software and fails on request.
const Model = struct {
    var fail_at: ?usize = null;
    var failure: anyerror = error.Unavailable;
    var runs: usize = 0;
    var longest: usize = 0;
    var shortest: usize = 0;

    fn reset(at: ?usize, err: anyerror) void {
        fail_at = at;
        failure = err;
        runs = 0;
        longest = 0;
        shortest = std.math.maxInt(usize);
    }

    fn sha256_blocks(state: *[8]u32, blocks: []const u8) error{ WrongContext, Unavailable, Timeout, CommandRejected, HardwareFault }!void {
        defer runs += 1;
        longest = @max(longest, blocks.len);
        shortest = @min(shortest, blocks.len);
        if (blocks.len == 0 or blocks.len > run_max or blocks.len % 64 != 0) unreachable;
        if (fail_at) |at| {
            if (runs >= at) return @errorCast(failure);
        }
        state.* = reference(state.*, blocks);
    }
};
const ModelSha256 = Sha256With(Model);
const engine_errors = [_]anyerror{ error.Timeout, error.CommandRejected, error.HardwareFault };
const expectEqual = std.testing.expectEqual;

fn reference(state: [8]u32, blocks: []const u8) [8]u32 {
    var hash: Software = .init(.{});
    hash.s = state;
    hash.update(blocks);
    return hash.s;
}

fn message(comptime len: usize) [len]u8 {
    var bytes: [len]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i *% 167 +% i / 256);
    return bytes;
}

test "runs from min_run up go to the engine, shorter ones to software" {
    const input = message(4096);
    const start = Software.init(.{}).s;
    for ([_]struct { len: usize, runs: usize }{
        .{ .len = 0, .runs = 0 },
        .{ .len = 64, .runs = 0 },
        .{ .len = 448, .runs = 0 },
        .{ .len = 512, .runs = 1 },
        .{ .len = 1024, .runs = 1 },
        .{ .len = 1472, .runs = 1 },
        .{ .len = 1536, .runs = 2 },
        .{ .len = 4096, .runs = 4 },
    }) |case| {
        Model.reset(null, error.Unavailable);
        var state = start;
        try compress_with(Model, &state, input[0..case.len]);
        try expectEqual(reference(start, input[0..case.len]), state);
        try expectEqual(case.runs, Model.runs);
        if (case.runs != 0) try std.testing.expect(Model.longest <= 1024 and Model.shortest >= 512);
    }
}

test "an engine that is not available is replaced by software, run by run" {
    const input = message(4096);
    const start = Software.init(.{}).s;
    for ([_]anyerror{ error.Unavailable, error.WrongContext }) |err| {
        Model.reset(0, err);
        var state = start;
        try compress_with(Model, &state, &input);
        try expectEqual(reference(start, &input), state);
        try expectEqual(4, Model.runs);
    }
}

test "an engine that goes away within a call is a fault" {
    const input = message(4096);
    for (1..4) |at| {
        Model.reset(at, error.Unavailable);
        var state = Software.init(.{}).s;
        const before = state;
        try std.testing.expectError(error.HardwareFault, compress_with(Model, &state, &input));
        try expectEqual(before, state);
    }
}

test "an error at any command leaves the state" {
    const input = message(4096 + 128);
    for (engine_errors) |err| {
        for (0..4) |at| {
            Model.reset(at, err);
            var state = Software.init(.{}).s;
            const before = state;
            try std.testing.expectError(err, compress_with(Model, &state, &input));
            try expectEqual(before, state);
        }
    }
}

test "digests around every block boundary and over every split" {
    const input = message(200);
    Model.reset(null, error.Unavailable);
    for (0..input.len + 1) |len| {
        var wanted: [32]u8 = undefined;
        Software.hash(input[0..len], &wanted, .{});
        for (0..len + 1) |split| {
            var hash: ModelSha256 = .init(.{});
            hash.update(input[0..split]);
            hash.update(input[split..len]);
            var digest: [32]u8 = undefined;
            hash.final(&digest);
            try expectEqual(wanted, digest);
        }
    }
}

test "digests are right with an error at each command" {
    const input = message(5000);
    var wanted: [32]u8 = undefined;
    Software.hash(&input, &wanted, .{});
    for (engine_errors ++ .{ error.Unavailable, error.WrongContext }) |err| {
        for (0..5) |at| {
            for ([_]usize{ 0, 1, 63, 64, 65, 700, 2048, 4999 }) |split| {
                Model.reset(at, err);
                var hash: ModelSha256 = .init(.{});
                hash.update(input[0..split]);
                hash.update(input[split..]);
                var digest: [32]u8 = undefined;
                hash.final(&digest);
                try expectEqual(wanted, digest);
            }
            Model.reset(at, err);
            var digest: [32]u8 = undefined;
            ModelSha256.hash(&input, &digest, .{});
            try expectEqual(wanted, digest);
        }
    }
}

test "a copy goes on apart from its source" {
    const input = message(300);
    Model.reset(null, error.Unavailable);
    var one: ModelSha256 = .init(.{});
    one.update(input[0..100]);
    var two = one;
    one.update(input[100..200]);
    two.update(input[200..]);
    var digests: [2][32]u8 = undefined;
    one.final(&digests[0]);
    two.final(&digests[1]);
    var software: Software = .init(.{});
    software.update(input[0..100]);
    var other = software;
    software.update(input[100..200]);
    other.update(input[200..]);
    try expectEqual(software.finalResult(), digests[0]);
    try expectEqual(other.finalResult(), digests[1]);
}

test "std's HMAC and HKDF accept the type" {
    const input = message(1500);
    const Hmac = std.crypto.auth.hmac.Hmac;
    Model.reset(null, error.Unavailable);
    var ours: [32]u8 = undefined;
    var theirs: [32]u8 = undefined;
    Hmac(ModelSha256).create(&ours, &input, "key");
    Hmac(Software).create(&theirs, &input, "key");
    try expectEqual(theirs, ours);
    const Hkdf = std.crypto.kdf.hkdf.Hkdf;
    try expectEqual(Hkdf(Hmac(Software)).extract("salt", "key"), Hkdf(Hmac(ModelSha256)).extract("salt", "key"));
}

test "deinit wipes the key material" {
    Model.reset(null, error.Unavailable);
    var hash: ModelSha256 = .init(.{});
    hash.update("secret");
    hash.deinit();
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&hash), 0));
}
