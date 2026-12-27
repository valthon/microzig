//! Drives se_sequence.zig against a model of the mailbox and the Secure Engine.
//! The model computes real results, sees memory only as of the last barrier,
//! and stops a test that breaks the order of the FIFO accesses.
const std = @import("std");
const se = @import("se_sequence.zig");
const P256 = std.crypto.ecc.P256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const ram = 0x2000_0000;
const look_us = 10;
const command_us = 200;
const cpu_mhz = 78;

pub const Reply = struct {
    code: u4 = 0,
    /// Null for an engine that never answers.
    after_us: ?u64 = command_us,
    /// Bytes to return instead of the right result.
    output: ?[]const u8 = null,
};

const Sent = struct {
    header: u32,
    words: [8]u32 = @splat(0),
    count: usize = 0,
    chain: [3]se.Descriptor = undefined,
    inputs: usize = 0,
    output: se.Descriptor = undefined,
};

const Model = struct {
    memory: []u8,
    seen: []u8,
    now: u64 = 0,
    /// `cycles` stands still.
    clock_stopped: bool = false,
    /// `time_us` stands still.
    time_stopped: bool = false,
    foreground: bool = true,
    gate: enum { closed, opened, usable } = .closed,
    /// Sends for which the FIFO reports room before it reports none.
    room: usize = std.math.maxInt(usize),
    room_seen: bool = false,
    /// Responses in the FIFO that belong to no command.
    stale: usize = 0,
    replies: [8]Reply = @splat(.{}),
    sent: [16]Sent = undefined,
    commands: usize = 0,
    /// The command that the engine is running.
    running: ?struct { reply: Reply, due: ?u64, result: [64]u8, len: usize } = null,
    unread: ?struct { address: u32, bytes: [64]u8, len: usize } = null,
    looks: usize = 0,
    /// An interrupt that runs right after a look, and the looks before it.
    interrupt_us: u64 = 0,
    interrupt_skip: usize = 0,
    private: [32]u8 = small_scalar(7),
    random: std.Random.DefaultPrng = .init(1),

    fn touch(self: *Model) void {
        if (!self.foreground) @panic("register access in the wrong context");
        if (self.gate != .usable) @panic("register access before the clock gate is open for certain");
    }

    fn bytes(self: *Model, from: []u8, address: u32, len: usize) []u8 {
        if (address < ram or address - ram + len > self.memory.len) @panic("address outside the driver's blocks");
        if (address % 4 != 0) @panic("unaligned address");
        return from[address - ram ..][0..len];
    }

    fn descriptor(self: *Model, from: []u8, address: u32) se.Descriptor {
        return std.mem.bytesToValue(se.Descriptor, self.bytes(from, address, 12));
    }

    /// The engine has all words of a message.
    fn accept(self: *Model, message: *Sent) void {
        var input: [2048]u8 = undefined;
        var len: usize = 0;
        var next = message.words[1];
        while (next > 1) {
            const step = self.descriptor(self.seen, next);
            message.chain[message.inputs] = step;
            message.inputs += 1;
            const part = step.length & 0x0fff_ffff;
            @memcpy(input[len..][0..part], self.bytes(self.seen, step.address, part));
            len += part;
            next = step.next;
        }
        message.output = self.descriptor(self.seen, message.words[2]);
        const output = self.bytes(self.seen, message.output.address, message.output.length & 0x0fff_ffff);
        if (!wiped(output)) @panic("command sent with an old output");
        var result: [64]u8 = @splat(0xee);
        const size = self.compute(message, input[0..len], &result);
        const reply = self.replies[self.commands - 1];
        if (reply.output) |other| @memcpy(result[0..other.len], other);
        self.running = .{
            .reply = reply,
            .due = if (reply.after_us) |delay| self.now + delay else null,
            .result = result,
            .len = size,
        };
    }

    fn compute(self: *Model, message: *const Sent, input: []const u8, result: *[64]u8) usize {
        const command = std.enums.fromInt(se.Command, message.words[0]) orelse @panic("command outside the closed list");
        switch (command) {
            .random => {
                self.random.random().bytes(result);
                return message.words[3];
            },
            .hash_blocks => {
                var hash: Sha256 = .init(.{});
                for (&hash.s, 0..) |*word, i| word.* = std.mem.readInt(u32, input[4 * i ..][0..4], .big);
                if (message.words[3] != input.len - 32) @panic("hash length differs from its input");
                hash.update(input[32..]);
                for (hash.s, 0..) |word, i| std.mem.writeInt(u32, result[4 * i ..][0..4], word, .big);
                return 32;
            },
            .create_key => {
                result[0..32].* = self.private;
                return 32;
            },
            .read_public_key => {
                result.* = multiply_bytes(input[0..32].*, base_point) orelse @splat(0xee);
                return 64;
            },
            .multiply => {
                const point: se.Point = .{ .x = input[32..64].*, .y = input[64..96].* };
                result.* = multiply_bytes(input[0..32].*, point) orelse @splat(0xee);
                return 64;
            },
        }
    }

    /// Let the engine finish what is due by now.
    fn run(self: *Model) void {
        const command = &(self.running orelse return);
        const due = command.due orelse return;
        if (self.now < due or self.unread != null) return;
        const message = &self.sent[self.commands - 1];
        // The engine follows the descriptor as RAM holds it when it writes.
        const output = self.descriptor(self.memory, message.words[2]);
        if (!std.meta.eql(output, message.output)) @panic("descriptor changed while the engine used it");
        self.unread = .{ .address = output.address, .bytes = command.result, .len = command.len };
    }
};

fn IO(comptime time_base: bool) type {
    return struct {
        model: *Model,

        const Self = @This();
        pub const has_time = time_base;

        pub fn foreground(self: Self) bool {
            return self.model.foreground;
        }
        pub fn address(self: Self, pointer: *const anyopaque) u32 {
            return ram + @as(u32, @intCast(@intFromPtr(pointer) - @intFromPtr(self.model.memory.ptr)));
        }
        pub fn open_clock(self: Self) void {
            self.model.gate = .opened;
        }
        pub fn clock_barrier(self: Self) void {
            if (self.model.gate == .closed) @panic("barrier before the gate is opened");
            self.model.gate = .usable;
        }
        pub fn sync(self: Self) void {
            const model = self.model;
            @memcpy(model.seen, model.memory);
        }
        pub fn response_ready(self: Self) bool {
            const model = self.model;
            model.touch();
            model.looks += 1;
            model.now += look_us;
            if (model.stale != 0) return true;
            model.run();
            defer if (model.interrupt_skip == 0) {
                model.now += model.interrupt_us;
                model.interrupt_us = 0;
            } else {
                model.interrupt_skip -= 1;
            };
            return model.unread != null;
        }
        pub fn read_header(self: Self) u32 {
            const model = self.model;
            model.touch();
            if (model.stale != 0) {
                model.stale -= 1;
                return 4;
            }
            const result = model.unread orelse @panic("FIFO read before RXINT");
            const code = model.running.?.reply.code;
            @memcpy(model.bytes(model.memory, result.address, result.len), result.bytes[0..result.len]);
            model.unread = null;
            model.running = null;
            return @as(u32, code) << 16 | 4;
        }
        pub fn has_room(self: Self) bool {
            const model = self.model;
            model.touch();
            model.room_seen = model.room != 0;
            return model.room_seen;
        }
        pub fn write_header(self: Self, word: u32) void {
            const model = self.model;
            model.touch();
            if (model.running != null) @panic("command sent while one is outstanding");
            if (!model.room_seen) @panic("command sent without room");
            model.room_seen = false;
            model.room -= 1;
            model.sent[model.commands] = .{ .header = word };
            model.commands += 1;
        }
        pub fn write_fifo(self: Self, word: u32) void {
            const model = self.model;
            model.touch();
            const message = &model.sent[model.commands - 1];
            message.words[message.count] = word;
            message.count += 1;
            if (4 * (message.count + 1) == message.header) model.accept(message);
        }
        pub fn limit(_: Self, us: u32) u32 {
            return us;
        }
        pub fn time_us(self: Self) u64 {
            if (!time_base) @compileError("no time base");
            return if (self.model.time_stopped) 0 else self.model.now;
        }
        pub fn cycles(self: Self) u32 {
            return if (self.model.clock_stopped) 0 else @truncate(self.model.now * cpu_mhz);
        }
        pub fn cycle_budget(_: Self, us: u32) u32 {
            return us * cpu_mhz;
        }
    };
}

fn HarnessOf(comptime time_base: bool) type {
    return struct {
        const Self = @This();
        const Memory = struct { driver: se.Driver(IO(time_base)), hash: se.HashBuffer align(4) };

        model: Model,
        memory: Memory,
        seen: [@sizeOf(Memory)]u8,

        /// A mailbox before `init`.
        fn create(self: *Self) void {
            self.seen = @splat(0);
            self.memory = .{ .driver = .{ .io = .{ .model = &self.model } }, .hash = undefined };
            self.model = .{ .memory = std.mem.asBytes(&self.memory), .seen = &self.seen };
        }

        /// A mailbox after `init`, with the record of its command dropped.
        pub fn ready(self: *Self) !void {
            self.create();
            try self.memory.driver.init();
            self.forget();
        }

        /// Start a new script for the commands that follow.
        pub fn forget(self: *Self) void {
            self.model.commands = 0;
            self.model.replies = @splat(.{});
            self.model.looks = 0;
        }

        pub fn answer(self: *Self, replies: []const Reply) void {
            @memcpy(self.model.replies[self.model.commands..][0..replies.len], replies);
        }

        fn hash(self: *Self, state: *[8]u32, blocks: []const u8) se.Error!void {
            return self.memory.driver.sha256_blocks(&self.memory.hash, state, blocks);
        }

        fn hash_one(self: *Self) se.Error!void {
            var state = initial_state;
            return self.hash(&state, &abc_block);
        }

        /// Let a late command finish.
        fn finish_late(self: *Self) void {
            self.model.running.?.due = self.model.now;
        }
    };
}

pub const Harness = HarnessOf(true);

const initial_state = Sha256.init(.{}).s;
const abc_block: [64]u8 = blk: {
    var block: [64]u8 = @splat(0);
    block[0..4].* = "abc\x80".*;
    block[63] = 24;
    break :blk block;
};

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

fn small_scalar(value: u8) [32]u8 {
    var scalar: [32]u8 = @splat(0);
    scalar[31] = value;
    return scalar;
}

const order = hex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551");
const field = hex("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff");

fn below(value: [32]u8) [32]u8 {
    var result = value;
    result[31] -= 1;
    return result;
}

const base_point: se.Point = .{
    .x = hex("6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296"),
    .y = hex("4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"),
};
// NIST CAVP ECC CDH, P-256, COUNT = 0.
pub const peer: se.Point = .{
    .x = hex("700c48f77f56584c5cc632ca65640db91b6bacce3a4df6b42ce7cc838833d287"),
    .y = hex("db71e509e3fd9b060ddb20ba5c51dcc5948d46fbf640dfe0441782cab85fa4ac"),
};
pub const secret = hex("7d7dc5f71eb29ddaf80d6214632eeae03d9058af1fb6d22ed80badb62bc1a534");
pub const shared_x = hex("46fc62106420ff012e54a434fbdd2d25ccc5852060561e68040dd7778997bd7b");

fn multiply_bytes(scalar: [32]u8, point: se.Point) ?[64]u8 {
    const input = P256.fromSerializedAffineCoordinates(point.x, point.y, .big) catch return null;
    const affine = (input.mul(scalar, .big) catch return null).affineCoordinates();
    return affine.x.toBytes(.big) ++ affine.y.toBytes(.big);
}

fn wiped(bytes: []const u8) bool {
    return std.mem.allEqual(u8, bytes, 0);
}

pub fn data_wiped(block: *const se.Block) bool {
    const wanted = wiped(std.mem.asBytes(&block.first)) and wiped(std.mem.asBytes(&block.second)) and
        wiped(std.mem.asBytes(&block.output));
    if (wanted != block.data_wiped()) @panic("data_wiped is wrong");
    return wanted;
}

pub fn all_wiped(block: *const se.Block) bool {
    return wiped(std.mem.asBytes(block));
}

fn poll_result(driver: anytype) !se.Result {
    for (0..10_000) |_| {
        if (try driver.poll()) |result| return result;
    }
    return error.NoResult;
}

test "the command list holds the five permitted words and no other" {
    // SDK sli_se_manager_mailbox.h: TRNG_GET_RANDOM, HASHUPDATE with the
    // SHA-256 option, CREATE_KEY, READPUB_KEY and DH.
    const permitted = [_]u32{ 0x0700_0000, 0x0301_0400, 0x0200_0000, 0x0201_0000, 0x0e00_0000 };
    const info = @typeInfo(se.Command).@"enum";
    try expect(info.mode == .exhaustive);
    try expectEqual(permitted.len, info.field_values.len);
    inline for (permitted, info.field_values) |word, value| try expectEqual(word, value);
}

test "a random request carries its length and one output" {
    var h: Harness = undefined;
    try h.ready();
    var out: [5]u8 = undefined;
    try h.memory.driver.random(&out);
    const call = h.memory.driver.io.address(&h.memory.driver.call);
    const sent = h.model.sent[0];
    try expectEqual(20, sent.header);
    try std.testing.expectEqualSlices(u32, &.{ 0x0700_0000, 0, call + 36, 8 }, sent.words[0..sent.count]);
    try expectEqual(0, sent.inputs);
    try expectEqual(se.Descriptor{ .address = call + 144, .next = 1, .length = 0x2000_0008 }, sent.output);
}

test "a multiplication carries an empty authorization, the key and the peer" {
    var h: Harness = undefined;
    try h.ready();
    _ = try h.memory.driver.p256_multiply(&secret, &peer);
    const call = h.memory.driver.io.address(&h.memory.driver.call);
    const sent = h.model.sent[0];
    try expectEqual(24, sent.header);
    try std.testing.expectEqualSlices(u32, &.{ 0x0e00_0000, call, call + 36, 0x8000_401f, 0x40 }, sent.words[0..sent.count]);
    try expectEqual([_]se.Descriptor{
        .{ .address = call + 48, .next = call + 12, .length = 0x2000_0000 },
        .{ .address = call + 48, .next = call + 24, .length = 0x2000_0020 },
        .{ .address = call + 80, .next = 1, .length = 0x2000_0040 },
    }, sent.chain);
    try expectEqual(se.Descriptor{ .address = call + 144, .next = 1, .length = 0x2000_0040 }, sent.output);
}

test "a key pair is one key request and one public key request" {
    var h: Harness = undefined;
    try h.ready();
    try h.memory.driver.start_key_pair();
    _ = try poll_result(&h.memory.driver);
    const job = h.memory.driver.io.address(&h.memory.driver.job_block);
    try expectEqual(2, h.model.commands);
    const create = h.model.sent[0];
    try expectEqual(20, create.header);
    try std.testing.expectEqualSlices(u32, &.{ 0x0200_0000, job, job + 36, 0x8000_401f }, create.words[0..create.count]);
    try expectEqual(1, create.inputs);
    try expectEqual(se.Descriptor{ .address = job + 48, .next = 1, .length = 0x2000_0000 }, create.chain[0]);
    try expectEqual(0x2000_0020, create.output.length);
    const read = h.model.sent[1];
    try expectEqual(20, read.header);
    try std.testing.expectEqualSlices(u32, &.{ 0x0201_0000, job, job + 36, 0x8000_401f }, read.words[0..read.count]);
    try expectEqual(2, read.inputs);
    try expectEqual(0x2000_0000, read.chain[0].length);
    try expectEqual(se.Descriptor{ .address = job + 48, .next = 1, .length = 0x2000_0020 }, read.chain[1]);
    try expectEqual(0x2000_0040, read.output.length);
}

test "a hash carries the big-endian chaining value and the copied blocks" {
    var h: Harness = undefined;
    try h.ready();
    // One byte off, so that the driver's copy is what the engine reads.
    var input: [1025]u8 = undefined;
    h.model.random.random().bytes(&input);
    var state = initial_state;
    try h.hash(&state, input[1..]);
    var software: Sha256 = .init(.{});
    software.update(input[1..]);
    try expectEqual(software.s, state);
    const call = h.memory.driver.io.address(&h.memory.driver.call);
    const buffer = h.memory.driver.io.address(&h.memory.hash);
    const sent = h.model.sent[0];
    try expectEqual(20, sent.header);
    try std.testing.expectEqualSlices(u32, &.{ 0x0301_0400, call, call + 36, 1024 }, sent.words[0..sent.count]);
    try expectEqual(2, sent.inputs);
    try expectEqual(se.Descriptor{ .address = call + 48, .next = call + 12, .length = 0x2000_0020 }, sent.chain[0]);
    try expectEqual(se.Descriptor{ .address = buffer, .next = 1, .length = 0x2000_0400 }, sent.chain[1]);
    try expect(wiped(&h.memory.hash));
    try expect(all_wiped(&h.memory.driver.call));
}

test "init proves the mailbox with a known answer" {
    var h: Harness = undefined;
    h.create();
    try h.memory.driver.init();
    try expectEqual(1, h.model.commands);
    try expectEqual(0x0301_0400, h.model.sent[0].words[0]);
    try expectEqual(64, h.model.sent[0].words[3]);
    try expect(all_wiped(&h.memory.driver.call));
    try h.memory.driver.init();
    try expectEqual(1, h.model.commands);
}

test "init drops what the FIFO holds, up to its depth" {
    var h: Harness = undefined;
    h.create();
    h.model.stale = 64;
    try h.memory.driver.init();
    try expectEqual(64, h.memory.driver.unexpected);
    // A response beyond that is taken for the answer and fails the check.
    h.create();
    h.model.stale = 65;
    try expectError(error.HardwareFault, h.memory.driver.init());
}

test "a failed init leaves the mailbox off" {
    for ([_]Reply{ .{ .output = &@as([32]u8, @splat(0x5a)) }, .{ .output = &@as([32]u8, @splat(0)) }, .{ .code = 5 }, .{ .code = 7 } }) |reply| {
        var h: Harness = undefined;
        h.create();
        h.answer(&.{reply});
        try expectError(error.HardwareFault, h.memory.driver.init());
        try expectEqual(1, h.model.commands);
        try expect(all_wiped(&h.memory.driver.call));
        try expectError(error.Unavailable, h.hash_one());
        try h.memory.driver.init();
        try h.hash_one();
    }
}

test "init without room is unavailable" {
    var h: Harness = undefined;
    h.create();
    h.model.room = 0;
    try expectError(error.Unavailable, h.memory.driver.init());
    try expectEqual(0, h.model.commands);
    try expectError(error.Unavailable, h.hash_one());
}

test "a late init is retried only after its response" {
    var h: Harness = undefined;
    h.create();
    h.answer(&.{.{ .after_us = null }});
    try expectError(error.Timeout, h.memory.driver.init());
    const block = h.memory.driver.call;
    try expect(data_wiped(&block));
    try expect(!all_wiped(&block));
    try expectError(error.Unavailable, h.memory.driver.init());
    try expectEqual(1, h.model.commands);
    try expectEqual(block, h.memory.driver.call);
    h.finish_late();
    // Every other call sees the response too, but the mailbox is off then.
    try expect(h.memory.driver.settle());
    try expect(all_wiped(&h.memory.driver.call));
    try expectError(error.Unavailable, h.hash_one());
    try h.memory.driver.init();
    try h.hash_one();

    h.create();
    h.answer(&.{.{ .after_us = null }});
    try expectError(error.Timeout, h.memory.driver.init());
    h.finish_late();
    try h.memory.driver.init();
    try expectEqual(2, h.model.commands);
    try h.hash_one();
}

test "random returns the bytes of the responses in order and nothing behind them" {
    var h: Harness = undefined;
    try h.ready();
    // No byte value repeats within or across the two responses.
    var first: [64]u8 = undefined;
    var second: [64]u8 = undefined;
    for (&first, &second, 0..) |*a, *b, i| {
        a.* = @intCast(i + 1);
        b.* = @intCast(i + 65);
    }
    const wanted = first ++ second;
    for (0..66) |len| {
        h.forget();
        h.answer(&.{ .{ .output = &first }, .{ .output = &second } });
        var out: [70]u8 = @splat(0xaa);
        try h.memory.driver.random(out[0..len]);
        try expectEqual((len + 63) / 64, h.model.commands);
        try std.testing.expectEqualSlices(u8, wanted[0..len], out[0..len]);
        try expect(std.mem.allEqual(u8, out[len..], 0xaa));
        try expect(all_wiped(&h.memory.driver.call));
    }
}

test "every random failure returns zeroes" {
    const cases = [_]struct { replies: []const Reply = &.{}, room: usize = 9, expected: se.Error }{
        .{ .replies = &.{.{ .code = 5 }}, .expected = error.CommandRejected },
        .{ .replies = &.{ .{}, .{ .code = 7 } }, .expected = error.CommandRejected },
        .{ .replies = &.{ .{}, .{ .after_us = null } }, .expected = error.Timeout },
        .{ .room = 0, .expected = error.Unavailable },
        .{ .room = 1, .expected = error.HardwareFault },
    };
    for (cases) |case| {
        var h: Harness = undefined;
        try h.ready();
        h.answer(case.replies);
        h.model.room = case.room;
        var out: [100]u8 = @splat(0xaa);
        try expectError(case.expected, h.memory.driver.random(&out));
        try expect(wiped(&out));
        try expect(data_wiped(&h.memory.driver.call));
    }
    var h: Harness = undefined;
    try h.ready();
    h.model.foreground = false;
    var out: [4]u8 = @splat(0xaa);
    try expectError(error.WrongContext, h.memory.driver.random(&out));
    try expect(wiped(&out));
}

test "each response code of a hash and of a multiplication" {
    for (0..16) |value| {
        const code: u4 = @intCast(value);
        var h: Harness = undefined;
        try h.ready();
        h.answer(&@as([3]Reply, @splat(.{ .code = code })));
        var state = initial_state;
        if (code == 0) {
            try h.hash(&state, &abc_block);
        } else {
            try expectError(error.CommandRejected, h.hash(&state, &abc_block));
            try expectEqual(initial_state, state);
        }
        try expectEqual(1, h.model.commands);
        try expect(all_wiped(&h.memory.driver.call));

        h.forget();
        h.answer(&@as([3]Reply, @splat(.{ .code = code })));
        if (code == 0) {
            const result = try h.memory.driver.p256_multiply(&secret, &peer);
            try expectEqual(shared_x, result.x);
        } else {
            try expectError(error.CommandRejected, h.memory.driver.p256_multiply(&secret, &peer));
        }
        // INTERNAL_ERROR and CRYPTO_ERROR may be a random failure.
        try expectEqual(@as(usize, if (code == 5 or code == 6) 3 else 1), h.model.commands);
        try expect(all_wiped(&h.memory.driver.call));

        h.forget();
        h.answer(&@as([3]Reply, @splat(.{ .code = code })));
        try h.memory.driver.start_multiply(&secret, &peer);
        if (code == 0) {
            try expectEqual(shared_x, (try poll_result(&h.memory.driver)).point.x);
        } else {
            try expectError(error.CommandRejected, poll_result(&h.memory.driver));
        }
        try expectEqual(@as(usize, if (code == 5 or code == 6) 3 else 1), h.model.commands);
        try expect(all_wiped(&h.memory.driver.job_block));
        try expectError(error.NoJob, h.memory.driver.poll());
    }
}

test "one or two failed attempts of a multiplication are repeated" {
    for (1..3) |failures| {
        var h: Harness = undefined;
        try h.ready();
        for (0..failures) |i| h.model.replies[i].code = 6;
        const result = try h.memory.driver.p256_multiply(&secret, &peer);
        try expectEqual(shared_x, result.x);
        try expectEqual(failures + 1, h.model.commands);

        h.forget();
        for (0..failures) |i| h.model.replies[i].code = 5;
        try h.memory.driver.start_multiply(&secret, &peer);
        try expectEqual(shared_x, (try poll_result(&h.memory.driver)).point.x);
        try expectEqual(failures + 1, h.model.commands);

        h.forget();
        // CREATE_KEY passes, then READPUB_KEY fails.
        for (1..failures + 1) |i| h.model.replies[i].code = 5;
        try h.memory.driver.start_key_pair();
        const pair = (try poll_result(&h.memory.driver)).key_pair;
        try expectEqual(small_scalar(7), pair.private);
        try expectEqual(multiply_bytes(small_scalar(7), base_point).?, pair.public.x ++ pair.public.y);
        try expectEqual(failures + 2, h.model.commands);
    }
}

test "a failed key request is not repeated" {
    var h: Harness = undefined;
    try h.ready();
    h.answer(&.{.{ .code = 5 }});
    try h.memory.driver.start_key_pair();
    try expectError(error.CommandRejected, poll_result(&h.memory.driver));
    try expectEqual(1, h.model.commands);
    try expect(all_wiped(&h.memory.driver.job_block));
}

test "a retry without room is a fault" {
    var h: Harness = undefined;
    try h.ready();
    h.model.room = 1;
    h.answer(&.{.{ .code = 6 }});
    try expectError(error.HardwareFault, h.memory.driver.p256_multiply(&secret, &peer));
    try expect(all_wiped(&h.memory.driver.call));

    h.forget();
    h.model.room = 1;
    h.answer(&.{.{ .code = 6 }});
    try h.memory.driver.start_multiply(&secret, &peer);
    try expectError(error.HardwareFault, poll_result(&h.memory.driver));
    try expect(all_wiped(&h.memory.driver.job_block));

    h.model.room = 1;
    try h.memory.driver.start_key_pair();
    try expectError(error.HardwareFault, poll_result(&h.memory.driver));
    try expect(all_wiped(&h.memory.driver.job_block));
}

test "a first command without room is unavailable and leaves no job" {
    var h: Harness = undefined;
    try h.ready();
    h.model.room = 0;
    try expectError(error.Unavailable, h.hash_one());
    try expectError(error.Unavailable, h.memory.driver.p256_multiply(&secret, &peer));
    try expectError(error.Unavailable, h.memory.driver.start_key_pair());
    try expectError(error.NoJob, h.memory.driver.poll());
    try expectError(error.Unavailable, h.memory.driver.start_multiply(&secret, &peer));
    try expectError(error.NoJob, h.memory.driver.poll());
    try expectEqual(0, h.model.commands);
    try expect(all_wiped(&h.memory.driver.call));
    try expect(all_wiped(&h.memory.driver.job_block));
}

test "a response wins over a limit that has passed" {
    var h: Harness = undefined;
    try h.ready();
    // Due with the look that comes at or after the limit.
    h.answer(&.{.{ .after_us = 10_000 }});
    try h.hash_one();
    h.forget();
    h.answer(&.{.{ .after_us = 25_000 }});
    try h.memory.driver.start_multiply(&secret, &peer);
    h.model.now += 60_000;
    try expectEqual(shared_x, (try h.memory.driver.poll()).?.point.x);
}

test "an interrupt behind a look does not turn a response into a timeout" {
    var h: Harness = undefined;
    try h.ready();
    h.answer(&.{.{ .after_us = 30_000 }});
    try h.memory.driver.start_multiply(&secret, &peer);
    h.model.interrupt_us = 40_000;
    try expectEqual(null, try h.memory.driver.poll());
    try expectEqual(shared_x, (try h.memory.driver.poll()).?.point.x);

    h.forget();
    h.answer(&.{.{ .after_us = 30_000 }});
    try h.memory.driver.start_multiply(&secret, &peer);
    h.model.interrupt_us = 40_000;
    try expect(h.memory.driver.settle());
    _ = try h.memory.driver.poll();

    h.forget();
    h.answer(&.{.{ .after_us = 5_000 }});
    // The first look is for old responses, the second for this one.
    h.model.interrupt_us = 20_000;
    h.model.interrupt_skip = 1;
    try h.hash_one();
}

test "scalars and points outside the group are refused before a command" {
    var h: Harness = undefined;
    try h.ready();
    var above = order;
    above[31] += 1;
    for ([_][32]u8{ @splat(0), order, above, @splat(0xff) }) |scalar| {
        try expectError(error.InvalidScalar, h.memory.driver.p256_multiply(&scalar, &peer));
        try expectError(error.InvalidScalar, h.memory.driver.start_multiply(&scalar, &peer));
        try expectError(error.NoJob, h.memory.driver.poll());
    }
    // x = 0 is on the curve with this y, so x = p would be accepted if the
    // coordinate were reduced. The same holds for y with y = p + y'.
    const zero_x: se.Point = .{ .x = @splat(0), .y = hex("66485c780e2f83d72433bd5d84a06bb6541c2af31dae871728bf856a174f93f4") };
    var off_curve = peer;
    off_curve.y[31] ^= 1;
    for ([_]se.Point{
        off_curve,
        .{ .x = @splat(0), .y = @splat(0) },
        .{ .x = field, .y = zero_x.y },
        .{ .x = peer.x, .y = field },
        .{ .x = @splat(0xff), .y = peer.y },
    }) |point| {
        try expectError(error.InvalidPoint, h.memory.driver.p256_multiply(&secret, &point));
        try expectError(error.InvalidPoint, h.memory.driver.start_multiply(&secret, &point));
        try expectError(error.NoJob, h.memory.driver.poll());
    }
    try expectEqual(0, h.model.commands);
    _ = try h.memory.driver.p256_multiply(&secret, &zero_x);
    const one = try h.memory.driver.p256_multiply(&small_scalar(1), &peer);
    try expectEqual(peer, one);
    const negative = try h.memory.driver.p256_multiply(&below(order), &peer);
    try expectEqual(peer.x, negative.x);
    try expect(!std.mem.eql(u8, &peer.y, &negative.y));
}

test "a result that is not a point is a fault" {
    const wrong = [_][64]u8{ @splat(0), @splat(0xff), peer.x ++ peer.x, field ++ peer.y };
    for (&wrong) |*bytes| {
        var h: Harness = undefined;
        try h.ready();
        h.answer(&.{ .{ .output = bytes }, .{ .output = bytes }, .{}, .{ .output = bytes } });
        try expectError(error.HardwareFault, h.memory.driver.p256_multiply(&secret, &peer));
        try h.memory.driver.start_multiply(&secret, &peer);
        try expectError(error.HardwareFault, poll_result(&h.memory.driver));
        try h.memory.driver.start_key_pair();
        try expectError(error.HardwareFault, poll_result(&h.memory.driver));
        try expect(all_wiped(&h.memory.driver.call));
        try expect(all_wiped(&h.memory.driver.job_block));
    }
}

test "a private key outside the group is a fault" {
    for (&[_][32]u8{ @splat(0), order }) |*bytes| {
        var h: Harness = undefined;
        try h.ready();
        h.answer(&.{.{ .output = bytes }});
        try h.memory.driver.start_key_pair();
        try expectError(error.HardwareFault, poll_result(&h.memory.driver));
        try expectEqual(1, h.model.commands);
        try expect(all_wiped(&h.memory.driver.job_block));
    }
}

/// Columns of the entry point table. The late ones say whose command is late.
const State = enum { off, idle, late_off, late, running, done, done_missed, done_call_late };

fn arrange(h: *Harness, state: State) !void {
    h.create();
    const driver = &h.memory.driver;
    switch (state) {
        .off => return,
        .late_off => {
            h.answer(&.{.{ .after_us = null }});
            try expectError(error.Timeout, driver.init());
            return;
        },
        else => try h.ready(),
    }
    switch (state) {
        .off, .late_off, .idle => {},
        .late => {
            h.answer(&.{.{ .after_us = null }});
            try expectError(error.Timeout, h.hash_one());
        },
        .running, .done_missed => {
            h.answer(&.{.{ .after_us = null }});
            try driver.start_multiply(&secret, &peer);
            if (state == .done_missed) {
                try expect(!driver.settle());
                try expect(data_wiped(&driver.job_block));
            }
        },
        .done, .done_call_late => {
            try driver.start_multiply(&secret, &peer);
            try expect(driver.settle());
            if (state == .done_call_late) {
                h.model.replies[1].after_us = null;
                try expectError(error.Timeout, h.hash_one());
            }
        },
    }
}

test "init in every state" {
    var h: Harness = undefined;
    for (std.enums.values(State)) |state| {
        try arrange(&h, state);
        const before = h.model.commands;
        const job = h.memory.driver.job;
        switch (state) {
            .late_off, .late, .done_missed, .done_call_late => {
                try expectError(error.Unavailable, h.memory.driver.init());
                try expectEqual(before, h.model.commands);
                h.finish_late();
                try h.memory.driver.init();
                try expectEqual(before + @intFromBool(state == .late_off), h.model.commands);
            },
            else => {
                try h.memory.driver.init();
                try expectEqual(before + @intFromBool(state == .off), h.model.commands);
            },
        }
        try expectEqual(job, h.memory.driver.job);
    }
}

test "random in every state" {
    var h: Harness = undefined;
    var out: [4]u8 = undefined;
    for (std.enums.values(State)) |state| {
        try arrange(&h, state);
        const before = h.model.commands;
        switch (state) {
            .idle, .done => try h.memory.driver.random(&out),
            else => {
                try expectError(error.Unavailable, h.memory.driver.random(&out));
                try expectEqual(before, h.model.commands);
                if (state == .off) continue;
                h.finish_late();
                if (state == .late_off) {
                    try expectError(error.Unavailable, h.memory.driver.random(&out));
                } else {
                    try h.memory.driver.random(&out);
                }
            },
        }
    }
}

test "random waits for a running job" {
    var h: Harness = undefined;
    try h.ready();
    h.answer(&.{.{ .after_us = 5_000 }});
    try h.memory.driver.start_multiply(&secret, &peer);
    var out: [4]u8 = undefined;
    try h.memory.driver.random(&out);
    try expectEqual(.done, h.memory.driver.job);
    try expectEqual(shared_x, (try h.memory.driver.poll()).?.point.x);
}

test "random behind a job that misses its limit" {
    var h: Harness = undefined;
    try h.ready();
    h.answer(&.{.{ .after_us = null }});
    try h.memory.driver.start_multiply(&secret, &peer);
    var out: [4]u8 = undefined;
    try expectError(error.Unavailable, h.memory.driver.random(&out));
    try expectError(error.Timeout, h.memory.driver.poll());
    try expectError(error.NoJob, h.memory.driver.poll());
}

test "a hash and a multiplication in every state" {
    var h: Harness = undefined;
    for ([_]bool{ false, true }) |multiply| {
        for (std.enums.values(State)) |state| {
            try arrange(&h, state);
            const before = h.model.commands;
            switch (state) {
                .idle, .done => try synchronous(&h, multiply),
                else => {
                    const looks = h.model.looks;
                    const now = h.model.now;
                    const job = h.memory.driver.job_block;
                    try expectError(error.Unavailable, synchronous(&h, multiply));
                    try expectEqual(before, h.model.commands);
                    // At most one look, no wait, and the job unchanged.
                    try expect(h.model.looks - looks <= 1 and h.model.now - now <= look_us);
                    try expectEqual(job, h.memory.driver.job_block);
                    if (state == .off) continue;
                    if (state == .running) {
                        // The same after the job's limit, which is for poll.
                        h.model.now += 60_000;
                        try expectError(error.Unavailable, synchronous(&h, multiply));
                        try expectEqual(.running, h.memory.driver.job);
                    }
                    h.finish_late();
                    if (state == .late_off) {
                        try expectError(error.Unavailable, synchronous(&h, multiply));
                    } else {
                        try synchronous(&h, multiply);
                    }
                },
            }
        }
    }
}

fn synchronous(h: *Harness, multiply: bool) !void {
    if (multiply) {
        const result = try h.memory.driver.p256_multiply(&secret, &peer);
        try expectEqual(shared_x, result.x);
    } else try h.hash_one();
}

test "start in every state" {
    var h: Harness = undefined;
    for ([_]bool{ false, true }) |multiply| {
        for (std.enums.values(State)) |state| {
            try arrange(&h, state);
            const before = h.model.commands;
            switch (state) {
                .idle => try start(&h, multiply),
                .running, .done, .done_missed, .done_call_late => {
                    const job = h.memory.driver.job_block;
                    try expectError(error.Busy, start(&h, multiply));
                    try expectEqual(job, h.memory.driver.job_block);
                },
                .off => try expectError(error.Unavailable, start(&h, multiply)),
                .late, .late_off => {
                    try expectError(error.Unavailable, start(&h, multiply));
                    try expectEqual(before, h.model.commands);
                    h.finish_late();
                    if (state == .late_off)
                        try expectError(error.Unavailable, start(&h, multiply))
                    else
                        try start(&h, multiply);
                },
            }
        }
    }
}

fn start(h: *Harness, multiply: bool) !void {
    if (multiply) return h.memory.driver.start_multiply(&secret, &peer);
    return h.memory.driver.start_key_pair();
}

test "poll in every state" {
    var h: Harness = undefined;
    for (std.enums.values(State)) |state| {
        try arrange(&h, state);
        const driver = &h.memory.driver;
        switch (state) {
            .off, .idle => try expectError(error.NoJob, driver.poll()),
            .late, .late_off => {
                try expectError(error.NoJob, driver.poll());
                try expect(!all_wiped(&driver.call));
                h.finish_late();
                try expectError(error.NoJob, driver.poll());
                try expect(all_wiped(&driver.call));
            },
            .running => {
                const looks = h.model.looks;
                try expectEqual(null, try driver.poll());
                try expectEqual(1, h.model.looks - looks);
                h.model.now += 25_000;
                try expectError(error.Timeout, driver.poll());
                try expectError(error.NoJob, driver.poll());
            },
            .done, .done_call_late => {
                try expectEqual(shared_x, (try driver.poll()).?.point.x);
                try expect(all_wiped(&driver.job_block));
            },
            .done_missed => {
                try expectError(error.Timeout, driver.poll());
                try expect(data_wiped(&driver.job_block));
                try expect(!all_wiped(&driver.job_block));
            },
        }
    }
}

test "cancel in every state" {
    var h: Harness = undefined;
    for (std.enums.values(State)) |state| {
        for ([_]bool{ false, true }) |answered| {
            try arrange(&h, state);
            const driver = &h.memory.driver;
            if (answered) {
                if (h.model.running == null) continue;
                h.finish_late();
            }
            driver.cancel();
            try expectEqual(.none, driver.job);
            const own = (state == .running or state == .done_missed) and !answered;
            try expect(data_wiped(&driver.job_block));
            try expectEqual(!own, all_wiped(&driver.job_block));
            const call = (state == .late or state == .late_off or state == .done_call_late) and !answered;
            try expect(data_wiped(&driver.call));
            try expectEqual(!call, all_wiped(&driver.call));
            try expectError(error.NoJob, driver.poll());
            driver.cancel();
        }
    }
}

test "settle in every state" {
    var h: Harness = undefined;
    for (std.enums.values(State)) |state| {
        try arrange(&h, state);
        const driver = &h.memory.driver;
        const expected = switch (state) {
            .off, .idle, .done => true,
            else => false,
        };
        try expectEqual(expected, driver.settle());
        if (expected) continue;
        if (state == .running) try expectEqual(.done, driver.job);
        h.finish_late();
        try expect(driver.settle());
    }
}

test "every call refuses the wrong context before it touches anything" {
    var h: Harness = undefined;
    for (std.enums.values(State)) |state| {
        try arrange(&h, state);
        h.model.foreground = false;
        const driver = &h.memory.driver;
        const before = h.memory;
        try expectEqual(state == .running, driver.command_running());
        try expectError(error.WrongContext, driver.init());
        var out: [4]u8 = undefined;
        try expectError(error.WrongContext, driver.random(&out));
        try expectError(error.WrongContext, h.hash_one());
        // The context comes before the arguments.
        try expectError(error.WrongContext, driver.p256_multiply(&@splat(0), &peer));
        try expectError(error.WrongContext, driver.start_multiply(&@splat(0), &peer));
        try expectError(error.WrongContext, driver.start_key_pair());
        try expectError(error.WrongContext, driver.poll());
        driver.cancel();
        try expect(!driver.settle());
        try expectEqual(before.driver.call, driver.call);
        try expectEqual(before.driver.job_block, driver.job_block);
        try expectEqual(before.driver.job, driver.job);
    }
}

test "the phase comes before the arguments" {
    var h: Harness = undefined;
    h.create();
    try expectError(error.Unavailable, h.memory.driver.p256_multiply(&@splat(0), &peer));
    try expectError(error.Unavailable, h.memory.driver.start_multiply(&@splat(0), &peer));
    try arrange(&h, .running);
    try expectError(error.Busy, h.memory.driver.start_multiply(&@splat(0), &peer));
}

const Miss = enum { poll, settle, cancel };

test "a late job is wiped by every call that sees its response" {
    const Call = enum { init, random, hash, multiply, start_key_pair, start_multiply, poll, cancel, settle };
    var h: Harness = undefined;
    for (std.enums.values(Miss)) |miss| {
        for (std.enums.values(Call)) |call| {
            for ([_]bool{ false, true }) |key_pair| {
                try h.ready();
                const driver = &h.memory.driver;
                h.answer(&.{.{ .after_us = null }});
                try start(&h, !key_pair);
                switch (miss) {
                    .poll => {
                        h.model.now += 60_000;
                        try expectError(error.Timeout, driver.poll());
                    },
                    .settle => {
                        try expect(!driver.settle());
                        try expectError(error.Timeout, driver.poll());
                    },
                    .cancel => driver.cancel(),
                }
                try expect(data_wiped(&driver.job_block));
                try expect(!all_wiped(&driver.job_block));
                // The result arrives after the job has ended.
                h.finish_late();
                var out: [4]u8 = undefined;
                switch (call) {
                    .init => try driver.init(),
                    .random => try driver.random(&out),
                    .hash => try h.hash_one(),
                    .multiply => _ = try driver.p256_multiply(&secret, &peer),
                    .start_key_pair => try driver.start_key_pair(),
                    .start_multiply => try driver.start_multiply(&secret, &peer),
                    .poll => try expectError(error.NoJob, driver.poll()),
                    .cancel => driver.cancel(),
                    .settle => try expect(driver.settle()),
                }
                switch (call) {
                    .start_key_pair, .start_multiply => {
                        try expect(wiped(std.mem.asBytes(&driver.job_block.output)));
                        _ = try poll_result(driver);
                    },
                    else => {},
                }
                try expect(all_wiped(&driver.job_block));
                try h.hash_one();
            }
        }
    }
}

test "a job response stored by a hash that then misses its own limit" {
    for ([_]bool{ false, true }) |answered| {
        var h: Harness = undefined;
        try h.ready();
        const driver = &h.memory.driver;
        h.answer(&.{ .{}, .{ .after_us = null } });
        try driver.start_multiply(&secret, &peer);
        h.model.now += 5_000;
        try expectError(error.Timeout, h.hash_one());
        try expectEqual(.done, driver.job);
        try expect(!data_wiped(&driver.job_block));
        try expect(data_wiped(&driver.call));
        if (answered) h.finish_late();
        driver.cancel();
        try expect(all_wiped(&driver.job_block));
        try expectEqual(answered, all_wiped(&driver.call));
        if (!answered) {
            h.finish_late();
            driver.cancel();
        }
        try expect(all_wiped(&driver.call));
        try h.hash_one();
    }
}

test "a late command of a call stops the next command of a job, not its result" {
    var h: Harness = undefined;
    for ([_]bool{ false, true }) |answered| {
        try h.ready();
        const driver = &h.memory.driver;
        h.answer(&.{ .{}, .{ .after_us = null } });
        try driver.start_key_pair();
        h.model.now += 5_000;
        try expectError(error.Timeout, h.hash_one());
        if (answered) {
            h.finish_late();
            _ = (try poll_result(driver)).key_pair;
        } else {
            try expectError(error.HardwareFault, driver.poll());
            try expectError(error.NoJob, driver.poll());
        }
        try expect(all_wiped(&driver.job_block));
    }
}

test "a stored response keeps its attempt count" {
    var h: Harness = undefined;
    try h.ready();
    const driver = &h.memory.driver;
    h.answer(&@as([4]Reply, @splat(.{ .code = 6 })));
    try driver.start_multiply(&secret, &peer);
    try expect(driver.settle());
    try expectEqual(null, try driver.poll());
    try expect(driver.settle());
    try expectEqual(null, try driver.poll());
    try expect(driver.settle());
    try expectError(error.CommandRejected, driver.poll());
    try expectEqual(3, h.model.commands);
}

/// The calls that wait for the command of a job.
const Settler = enum {
    settle,
    settle_until,
    random,
    cancel,

    fn run(settler: Settler, driver: anytype) void {
        var out: [4]u8 = undefined;
        switch (settler) {
            .settle => _ = driver.settle(),
            .settle_until => _ = driver.settle_until(At{ .model = driver.io.model, .us = std.math.maxInt(u64) }) catch unreachable,
            .random => driver.random(&out) catch {},
            .cancel => driver.cancel(),
        }
    }
};

/// The deadline of a caller.
const At = struct {
    model: *const Model,
    us: u64,

    pub fn expired(self: At) bool {
        return self.model.now >= self.us;
    }
};

test "a wait for a job ends at the limit that began with its command" {
    var h: Harness = undefined;
    for (std.enums.values(Settler)) |settler| {
        for ([_]bool{ false, true }) |multiply| {
            const limit: u64 = if (multiply) 25_000 else 10_000;
            for ([_]?u64{ limit - 1, null }) |after| {
                try h.ready();
                const driver = &h.memory.driver;
                // A wait that began anew, or one that ended at once, would
                // miss one of the two cases.
                h.answer(&.{.{ .after_us = after }});
                const started = h.model.now;
                try start(&h, multiply);
                h.model.now = started + limit - 1_000;
                settler.run(driver);
                try expectEqual(after != null, driver.phase != .late);
                if (settler != .cancel and after != null) try expect(driver.outcome != null);
                if (after == null) {
                    try expect(h.model.now - started >= limit);
                    try expect(h.model.now - started <= limit + 3 * look_us);
                }
            }
        }
    }
}

test "a wait for a job ends when the time stands still" {
    var h: Harness = undefined;
    for (std.enums.values(Settler)) |settler| {
        for ([_]bool{ false, true }) |multiply| {
            try h.ready();
            const driver = &h.memory.driver;
            h.answer(&.{.{ .after_us = null }});
            h.model.time_stopped = true;
            try start(&h, multiply);
            const looks = h.model.looks;
            settler.run(driver);
            try expect(driver.phase == .late);
            // `random` and `cancel` look once more for the late response.
            const more: usize = if (settler == .random or settler == .cancel) 1 else 0;
            const limit: usize = if (multiply) 25_000 else 10_000;
            try expectEqual(limit * cpu_mhz, h.model.looks - looks - more);
            // The stopped time never reaches the limit, so a response that
            // comes after more looks than the limit has microseconds counts.
            try h.ready();
            h.model.time_stopped = true;
            h.answer(&.{.{ .after_us = 10 * limit }});
            try start(&h, multiply);
            settler.run(driver);
            try expect(driver.phase != .late);
        }
    }
}

test "a caller's deadline ends settle and leaves the job running" {
    var h: Harness = undefined;
    for ([_]bool{ false, true }) |multiply| {
        try h.ready();
        const driver = &h.memory.driver;
        h.answer(&.{.{ .after_us = 6_000 }});
        const started = h.model.now;
        try start(&h, multiply);
        const before = driver.*;
        for ([_]u64{ 0, 1_000, 3_000 }) |after| {
            const deadline: At = .{ .model = &h.model, .us = started + after };
            const entered = h.model.now;
            try expectError(error.Timeout, driver.settle_until(deadline));
            try expect(h.model.now >= deadline.us);
            try expect(h.model.now <= @max(deadline.us, entered) + 2 * look_us);
            try expectEqual(before.job_block, driver.job_block);
            try expectEqual(before.phase, driver.phase);
            try expectEqual(.running, driver.job);
            try expectEqual(before.job_limit, driver.job_limit);
        }
        try expectEqual(1, h.model.commands);
        // The same job ends in the right result.
        switch (try poll_result(driver)) {
            .point => |point| try expectEqual(shared_x, point.x),
            .key_pair => |pair| try expectEqual(small_scalar(7), pair.private),
        }
        try expect(all_wiped(&driver.job_block));
    }
}

test "settle takes a response that is there before the caller's deadline" {
    var h: Harness = undefined;
    try h.ready();
    const driver = &h.memory.driver;
    h.answer(&.{.{ .after_us = 6_000 }});
    const started = h.model.now;
    try driver.start_multiply(&secret, &peer);
    try expect(try driver.settle_until(At{ .model = &h.model, .us = started + 7_000 }));
    try expect(h.model.now - started <= 6_000 + 2 * look_us);
    try expectEqual(shared_x, (try driver.poll()).?.point.x);

    // Also if the deadline has passed by the time of the call.
    h.forget();
    try driver.start_multiply(&secret, &peer);
    h.model.now += 50_000;
    try expect(try driver.settle_until(At{ .model = &h.model, .us = 0 }));
    try expectEqual(shared_x, (try driver.poll()).?.point.x);
}

test "a caller's deadline does not matter without a running job" {
    var h: Harness = undefined;
    for (std.enums.values(State)) |state| {
        if (state == .running) continue;
        try arrange(&h, state);
        const now = h.model.now;
        const quiet = try h.memory.driver.settle_until(At{ .model = &h.model, .us = 0 });
        try expectEqual(state == .off or state == .idle or state == .done, quiet);
        try expect(h.model.now - now <= look_us);
    }
}

test "the limits of each command" {
    var h: Harness = undefined;
    h.create();
    h.answer(&.{.{ .after_us = null }});
    try expectError(error.Timeout, h.memory.driver.init());
    try expect(h.model.now >= 10_000 and h.model.now <= 10_000 + 3 * look_us);
    for ([_]bool{ false, true }) |multiply| {
        try h.ready();
        h.answer(&.{.{ .after_us = null }});
        const started = h.model.now;
        try expectError(error.Timeout, synchronous(&h, multiply));
        const limit: u64 = if (multiply) 25_000 else 10_000;
        try expect(h.model.now - started >= limit and h.model.now - started <= limit + 3 * look_us);
    }
    try h.ready();
    h.answer(&.{.{ .after_us = null }});
    try h.memory.driver.start_key_pair();
    h.model.now += 9_000;
    try expectEqual(null, try h.memory.driver.poll());
    h.model.now += 1_000;
    try expectError(error.Timeout, h.memory.driver.poll());
}

test "a stopped cycle counter does not lengthen a wait on the time base" {
    var h: Harness = undefined;
    try h.ready();
    h.model.clock_stopped = true;
    h.answer(&.{ .{ .after_us = 5_000 }, .{ .after_us = null } });
    _ = try h.memory.driver.p256_multiply(&secret, &peer);
    const started = h.model.now;
    try expectError(error.Timeout, h.memory.driver.p256_multiply(&secret, &peer));
    try expect(h.model.now - started >= 25_000 and h.model.now - started <= 25_000 + 3 * look_us);
}

test "a wait of a call ends when the time stands still" {
    var h: Harness = undefined;
    for ([_]bool{ false, true }) |multiply| {
        try h.ready();
        h.model.time_stopped = true;
        const limit: usize = if (multiply) 25_000 else 10_000;
        h.answer(&.{ .{ .after_us = 10 * limit }, .{ .after_us = null } });
        try synchronous(&h, multiply);
        const looks = h.model.looks;
        try expectError(error.Timeout, synchronous(&h, multiply));
        // One look before the command is for old responses.
        try expectEqual(limit * cpu_mhz, h.model.looks - looks - 1);
    }
}

test "without a time base a wait ends on cycles, or on looks if they stand still" {
    for ([_]bool{ false, true }) |stopped| {
        var h: HarnessOf(false) = undefined;
        try h.ready();
        h.model.clock_stopped = stopped;
        h.answer(&.{.{ .after_us = null }});
        const looks = h.model.looks;
        const started = h.model.now;
        try expectError(error.Timeout, h.hash_one());
        if (stopped) {
            try expectEqual(10_000 * cpu_mhz, h.model.looks - looks - 1);
        } else {
            try expect(h.model.now - started >= 10_000 and h.model.now - started <= 10_000 + 3 * look_us);
        }
        try expect(!h.memory.driver.settle());
        h.finish_late();
        try expect(h.memory.driver.settle());
        var out: [4]u8 = undefined;
        try h.memory.driver.random(&out);
        h.memory.driver.cancel();
    }
}

test "responses without a command are dropped and counted" {
    var h: Harness = undefined;
    try h.ready();
    h.model.stale = 2;
    try h.hash_one();
    try expectEqual(2, h.memory.driver.unexpected);
}
