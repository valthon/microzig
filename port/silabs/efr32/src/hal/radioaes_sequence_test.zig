//! Drives radioaes_sequence.zig against a model of RADIOAES. The model
//! follows the descriptors, sees memory only as of the last barrier, and stops
//! a test that touches the engine in a wrong order.
const std = @import("std");
const radioaes = @import("radioaes_sequence.zig");
const Aes = std.crypto.core.aes.Aes128;
const Descriptor = radioaes.Descriptor;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualSlices = std.testing.expectEqualSlices;

const ram = 0x2000_0000;
/// Distance of the engine's and the packet's memory.
const region_size = 0x1000;
const limit_cycles = 2340;
const looks_max = 82;

fn packet_budget(len: usize) radioaes.Budget {
    const blocks = 3 + 2 * ((len + 15) / 16);
    return .{ .cycles = @intCast(limit_cycles + 471 * blocks), .looks = looks_max + 40 * blocks };
}

const Write = struct {
    address: u32,
    bytes: [252]u8 = undefined,
    len: usize,
};

/// The most writes of one operation: payload and MIC.
const Writes = struct {
    items: [2]Write = undefined,
    len: usize = 0,

    fn add(self: *Writes, address: u32, bytes: []const u8) void {
        const write = &self.items[self.len];
        write.* = .{ .address = address, .len = bytes.len };
        @memcpy(write.bytes[0..bytes.len], bytes);
        self.len += 1;
    }
};

pub const Model = struct {
    regions: [2]struct { memory: []u8, seen: []u8 },
    now: u32 = 0xffff_ff00,
    clock_stopped: bool = false,
    depth: usize = 0,
    gate: enum { closed, opened, usable } = .closed,
    ready: struct { flags: bool = false, control: bool = false, addresses: bool = false } = .{},
    fetch: u32 = 0,
    push: u32 = 0,
    /// Looks until the engine is idle again.
    busy_for: usize = 0,
    /// Looks that the next operation needs.
    block_looks: usize = 7,
    pending: ?Writes = null,
    /// Written by the engine, visible to the CPU after the next barrier.
    written: Writes = .{},
    /// The next operation ends without an error and without its output.
    mute_next: bool = false,
    error_flag: bool = false,
    fail_next: bool = false,
    /// Cycles that pass while the descriptors are written.
    staging_cycles: u32 = 100,
    interrupt: ?*const fn () void = null,
    look_cycles: u32 = 20,
    looks: usize = 0,
    starts: usize = 0,
    masks: [8]u32 = undefined,
    /// Longest time and most looks in one masked section.
    section: struct { start: u32 = 0, looks: usize = 0, cycles: u32 = 0, most_looks: usize = 0 } = .{},

    fn touch(self: *Model) void {
        if (self.depth == 0) @panic("register access outside the masked section");
        if (self.gate != .usable) @panic("register access before the clock gate is open for certain");
    }

    fn bytes(self: *Model, comptime view: enum { memory, seen }, address: u32, len: usize) []u8 {
        const index = (address -% ram) / region_size;
        if (index >= self.regions.len) @panic("address outside the driver's memory");
        const region = @field(self.regions[index], @tagName(view));
        const offset = (address - ram) % region_size;
        if (offset + len > region.len) @panic("access past the driver's memory");
        if (address % 4 != 0) @panic("unaligned address");
        return region[offset..][0..len];
    }

    fn descriptor(self: *Model, address: u32) Descriptor {
        return std.mem.bytesToValue(Descriptor, self.bytes(.seen, address, 16));
    }

    fn chain(self: *Model, first: u32, steps: *[6]Descriptor) []Descriptor {
        var next = first;
        for (steps, 1..) |*step, len| {
            step.* = self.descriptor(next);
            next = step.next;
            if (next == 1) return steps[0..len];
        }
        @panic("chain without an end");
    }

    fn word(self: *Model, address: u32) u32 {
        return std.mem.readInt(u32, self.bytes(.seen, address, 4)[0..4], .little);
    }

    fn run(self: *Model) void {
        var fetch_steps: [6]Descriptor = undefined;
        var push_steps: [6]Descriptor = undefined;
        const fetch = self.chain(self.fetch, &fetch_steps);
        const push = self.chain(self.push, &push_steps);
        if (fetch[0].length != 0x2000_0004 or fetch[0].tag != 0x6811) @panic("the mask does not come first");
        const mask = self.word(fetch[0].address);
        if (mask >> 31 == 0) @panic("mask without its top bit");
        self.masks[self.starts % self.masks.len] = mask;
        self.pending = if (fetch[1].tag == 0x811) self.ecb(fetch, push) else self.ccm(fetch, push);
        if (self.mute_next) self.pending = .{};
        self.mute_next = false;
        self.busy_for = self.block_looks;
        self.starts += 1;
    }

    fn check(steps: []const Descriptor, wanted: []const [2]u32) void {
        if (steps.len != wanted.len) @panic("chain has a wrong length");
        for (steps, wanted) |step, value| {
            if (step.length != value[0] or step.tag != value[1]) @panic("wrong descriptor");
        }
    }

    /// Lengths and tags of sli_aes_crypt_ecb_radio.
    fn ecb(self: *Model, fetch: []const Descriptor, push: []const Descriptor) Writes {
        check(fetch[1..], &.{ .{ 16, 0x811 }, .{ 4, 0x11 }, .{ 16, 0x21 } });
        check(push, &.{.{ 16, 0x21 }});
        if (self.word(fetch[2].address) != 0x100) @panic("wrong mode");
        var out: [16]u8 = undefined;
        Aes.initEnc(self.bytes(.seen, fetch[1].address, 16)[0..16].*)
            .encrypt(&out, self.bytes(.seen, fetch[3].address, 16)[0..16]);
        var writes: Writes = .{};
        writes.add(push[0].address, &out);
        return writes;
    }

    /// Lengths and tags of aes_ccm_radio, called by aes_ccm_ble.
    fn ccm(self: *Model, fetch: []const Descriptor, push: []const Descriptor) Writes {
        const decrypt = switch (self.word(fetch[1].address)) {
            0x2000 => false,
            0x2001 => true,
            else => @panic("wrong mode"),
        };
        const first = self.bytes(.seen, fetch[3].address, 19);
        const len: u32 = std.mem.readInt(u16, first[14..16], .big);
        const padding = (16 - len % 16) % 16;

        const realign = 0x2000_0000;
        var fetch_buffer: [5][2]u32 = undefined;
        var wanted_fetch: std.ArrayList([2]u32) = .initBuffer(&fetch_buffer);
        wanted_fetch.appendSliceAssumeCapacity(&.{ .{ realign | 4, 0x11 }, .{ realign | 16, 0x811 }, .{ realign | 19, 0xd41 } });
        if (len != 0) wanted_fetch.appendAssumeCapacity(.{ realign | len, 1 | padding << 8 });
        if (decrypt) wanted_fetch.appendAssumeCapacity(.{ realign | 4, 0xc01 });
        wanted_fetch.items[wanted_fetch.items.len - 1][1] |= 0x20;
        check(fetch[1..], wanted_fetch.items);

        const discard = 0x4000_0000;
        var push_buffer: [5][2]u32 = undefined;
        var wanted_push: std.ArrayList([2]u32) = .initBuffer(&push_buffer);
        wanted_push.appendAssumeCapacity(.{ discard | 32, 0 });
        if (len != 0) wanted_push.appendAssumeCapacity(.{ len, 0 });
        if (padding != 0) wanted_push.appendAssumeCapacity(.{ discard | padding, 0 });
        wanted_push.appendSliceAssumeCapacity(&.{ .{ 4, 0 }, .{ discard | 12, 0 } });
        check(push, wanted_push.items);

        // Core Vol 6 Part E 2: one byte of additional data in a block of its
        // own, a MIC of 4 bytes and a length field of 2 bytes.
        if (first[0] != 0x49 or first[16] != 0 or first[17] != 1) @panic("wrong first blocks");
        const aes = Aes.initEnc(self.bytes(.seen, fetch[2].address, 16)[0..16].*);
        const input: []const u8 = if (len != 0) self.bytes(.seen, fetch[4].address, len) else &.{};
        var output: [252]u8 = undefined;
        var chaining: [16]u8 = undefined;
        aes.encrypt(&chaining, first[0..16]);
        for (chaining[0..3], first[16..19]) |*c, byte| c.* ^= byte;
        aes.encrypt(&chaining, &chaining);
        var stream: [16]u8 = undefined;
        for (input, 0..) |byte, i| {
            if (i % 16 == 0) stream = key_stream(aes, first, i / 16 + 1);
            output[i] = byte ^ stream[i % 16];
            chaining[i % 16] ^= if (decrypt) output[i] else byte;
            if (i % 16 == 15 or i + 1 == len) aes.encrypt(&chaining, &chaining);
        }
        stream = key_stream(aes, first, 0);
        var mic: [4]u8 = undefined;
        for (&mic, chaining[0..4], stream[0..4]) |*m, c, k| m.* = c ^ k;
        if (decrypt) {
            const received = self.bytes(.seen, fetch[fetch.len - 1].address, 4);
            for (&mic, received) |*m, byte| m.* ^= byte;
        }

        var writes: Writes = .{};
        if (len != 0) writes.add(push[1].address, output[0..len]);
        writes.add(push[push.len - 2].address, &mic);
        return writes;
    }

    fn key_stream(aes: anytype, first: []const u8, counter: usize) [16]u8 {
        var block: [16]u8 = undefined;
        block[0] = 1;
        block[1..14].* = first[1..14].*;
        std.mem.writeInt(u16, block[14..16], @intCast(counter), .big);
        aes.encrypt(&block, &block);
        return block;
    }

    /// The engine finishes and writes its output.
    pub fn finish(self: *Model) void {
        self.busy_for = 0;
        if (self.pending) |result| {
            self.written = result;
            self.pending = null;
            if (self.fail_next) self.error_flag = true;
            self.fail_next = false;
        }
    }
};

const root = @This();

pub const IO = struct {
    model: *Model,

    pub const block_budget: radioaes.Budget = .{ .cycles = limit_cycles, .looks = looks_max };
    pub const packet_budget = root.packet_budget;

    pub fn enter(self: IO) usize {
        const model = self.model;
        if (model.depth == 0) {
            model.section.start = model.now;
            model.section.looks = 0;
        }
        defer model.depth += 1;
        return model.depth;
    }
    pub fn leave(self: IO, previous: usize) void {
        const model = self.model;
        if (model.depth != previous + 1) @panic("sections are not nested");
        model.depth = previous;
        if (previous == 0) {
            model.section.cycles = @max(model.section.cycles, model.now -% model.section.start);
            model.section.most_looks = @max(model.section.most_looks, model.section.looks);
        }
    }
    pub fn address(self: IO, pointer: *const anyopaque) u32 {
        for (self.model.regions, 0..) |region, i| {
            const offset = @intFromPtr(pointer) -% @intFromPtr(region.memory.ptr);
            if (offset < region.memory.len) return @intCast(ram + i * region_size + offset);
        }
        @panic("address outside the driver's memory");
    }
    pub fn open_clock(self: IO) void {
        if (self.model.depth == 0) @panic("clock opened outside the masked section");
        self.model.gate = .opened;
    }
    pub fn clock_barrier(self: IO) void {
        if (self.model.gate == .closed) @panic("barrier before the gate is opened");
        self.model.gate = .usable;
    }
    pub fn cycles(self: IO) u32 {
        return if (self.model.clock_stopped) 0 else self.model.now;
    }
    pub fn expired(_: IO, elapsed: u32, cycles_max: u32) bool {
        return elapsed >= cycles_max;
    }
    pub fn busy(self: IO) bool {
        const model = self.model;
        model.touch();
        model.looks += 1;
        model.section.looks += 1;
        model.now +%= model.look_cycles;
        if (model.busy_for != 0) {
            model.busy_for -= 1;
            if (model.busy_for == 0) model.finish();
        }
        return model.busy_for != 0;
    }
    pub fn faulted(self: IO) bool {
        self.model.touch();
        return self.model.error_flag;
    }
    pub fn clear_faults(self: IO) void {
        self.model.touch();
        self.model.error_flag = false;
        self.model.ready.flags = true;
    }
    pub fn enable_scatter_gather(self: IO) void {
        self.model.touch();
        self.model.ready.control = true;
    }
    pub fn set_addresses(self: IO, fetch: u32, push: u32) void {
        self.model.touch();
        self.model.fetch = fetch;
        self.model.push = push;
        self.model.ready.addresses = true;
        self.model.now +%= self.model.staging_cycles;
    }
    pub fn barrier(self: IO) void {
        const model = self.model;
        for (model.written.items[0..model.written.len]) |*write| {
            @memcpy(model.bytes(.memory, write.address, write.len), write.bytes[0..write.len]);
        }
        model.written = .{};
        for (model.regions) |region| @memcpy(region.seen, region.memory);
    }
    pub fn start(self: IO) void {
        const model = self.model;
        model.touch();
        if (model.busy_for != 0) @panic("engine started while it is busy");
        if (!model.ready.flags or !model.ready.control or !model.ready.addresses) @panic("engine started before it is set up");
        model.ready = .{};
        model.run();
        if (model.interrupt) |handler| handler();
    }
};

pub const Harness = struct {
    const Engine = radioaes.Engine(IO);

    model: Model,
    engine: Engine,
    packet: radioaes.Packet,
    seen: struct { engine: [@sizeOf(Engine)]u8, packet: [@sizeOf(radioaes.Packet)]u8 },

    pub fn create(self: *Harness) void {
        self.engine = .{ .io = .{ .model = &self.model } };
        self.packet = std.mem.zeroes(radioaes.Packet);
        self.model = .{ .regions = .{
            .{ .memory = std.mem.asBytes(&self.engine), .seen = &self.seen.engine },
            .{ .memory = std.mem.asBytes(&self.packet), .seen = &self.seen.packet },
        } };
        self.seen = .{ .engine = @splat(0), .packet = @splat(0) };
    }

    pub fn ready(self: *Harness) !void {
        self.create();
        try self.engine.init(0x1234_5678);
    }

    /// Leave a block running behind its limit.
    fn miss(self: *Harness) !void {
        self.model.block_looks = 10_000;
        var out: [16]u8 = undefined;
        try expectError(error.Timeout, self.engine.encrypt(&key, &plaintext, &out));
        self.model.block_looks = 7;
    }

    fn known_answer(self: *Harness) !void {
        var out: [16]u8 = undefined;
        try self.engine.encrypt(&key, &plaintext, &out);
        try expectEqual(ciphertext, out);
        try expect(self.wiped());
        try expectEqual(.idle, self.engine.phase);
    }

    fn wiped(self: *const Harness) bool {
        return std.mem.allEqual(u8, std.mem.asBytes(&self.engine.data), 0) and
            std.mem.allEqual(u8, std.mem.asBytes(&self.packet.data), 0);
    }

    fn ccm(self: *Harness, payload: []u8, mic: radioaes.Mic) radioaes.PacketError!void {
        return self.engine.ccm_ble(&self.packet, &samples.key, &samples.items[0].nonce, samples.items[0].header, payload, mic);
    }

    /// Leave a packet of `len` bytes running behind its limit.
    fn miss_packet(self: *Harness, len: usize) !void {
        self.model.block_looks = 100_000;
        var payload: [251]u8 = @splat(0xaa);
        var mic: [4]u8 = @splat(0xaa);
        try expectError(error.Timeout, self.ccm(payload[0..len], .{ .write = &mic }));
        try expect(std.mem.allEqual(u8, payload[0..len], 0) and std.mem.allEqual(u8, &mic, 0));
        self.model.block_looks = 7;
    }

    fn known_packet(self: *Harness) !void {
        for (samples.items) |sample| {
            var buffer: [27]u8 = undefined;
            const payload = buffer[0..sample.plain.len];
            @memcpy(payload, sample.plain);
            var mic: [4]u8 = undefined;
            try self.engine.ccm_ble(&self.packet, &samples.key, &sample.nonce, sample.header, payload, .{ .write = &mic });
            try expectEqualSlices(u8, sample.cipher, payload);
            try expectEqual(sample.mic, mic);
            try expect(self.wiped());
            try self.engine.ccm_ble(&self.packet, &samples.key, &sample.nonce, sample.header, payload, .{ .check = &sample.mic });
            try expectEqualSlices(u8, sample.plain, payload);
            try expect(self.wiped());
            try expectEqual(.idle, self.engine.phase);
        }
    }
};

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

// FIPS 197 Appendix C.1.
const key = hex("000102030405060708090a0b0c0d0e0f");
const plaintext = hex("00112233445566778899aabbccddeeff");
const ciphertext = hex("69c4e0d86a7b0430d8cdb78070b4c55a");

/// Core Vol 6 Part C 1: START_ENC_RSP and a data packet of each side.
/// The headers there are 0f, 07, 0e and 06, here without NESN, SN and MD.
const samples = struct {
    const key = hex("99ad1b5226a37e3e058e3b8e27c2c666");
    const Sample = struct { nonce: [13]u8, header: u8, plain: []const u8, cipher: []const u8, mic: [4]u8 };
    const items = [_]Sample{
        .{
            .nonce = hex("000000008024abdcbabebaafde"),
            .header = 0x03,
            .plain = &hex("06"),
            .cipher = &hex("9f"),
            .mic = hex("cda7f448"),
        },
        .{
            .nonce = hex("000000000024abdcbabebaafde"),
            .header = 0x03,
            .plain = &hex("06"),
            .cipher = &hex("a3"),
            .mic = hex("4c13a415"),
        },
        .{
            .nonce = hex("010000008024abdcbabebaafde"),
            .header = 0x02,
            .plain = &hex("1700636465666768696a6b6c6d6e6f707131323334353637383930"),
            .cipher = &hex("7a70d66415226df26b17839a060405596bd6564f796b5b9ce6ff32"),
            .mic = hex("f75a6d33"),
        },
        .{
            .nonce = hex("010000000024abdcbabebaafde"),
            .header = 0x02,
            .plain = &hex("170037363534333231304142434445464748494a4b4c4d4e4f5051"),
            .cipher = &hex("f38881e7bd94c9c369b9a66846dd4786aa8c39ce540d0dae3adcdf"),
            .mic = hex("89b96088"),
        },
    };
};

/// CCM out of the standard library's CBC-MAC and CTR. The library's own CCM
/// has no public variant with a MIC of 4 bytes.
fn std_ccm(comptime mic_len: usize, block_key: [16]u8, nonce: [13]u8, header: u8, payload: []u8, mic: *[mic_len]u8) void {
    var first: [32]u8 = @splat(0);
    first[0] = 0x40 | (mic_len - 2) / 2 << 3 | 1;
    first[1..14].* = nonce;
    std.mem.writeInt(u16, first[14..16], @intCast(payload.len), .big);
    first[17] = 1;
    first[18] = header;
    const zeros: [16]u8 = @splat(0);
    var mac: std.crypto.auth.cbc_mac.CbcMacAes128 = .init(&block_key);
    mac.update(&first);
    mac.update(payload);
    mac.update(zeros[0 .. (16 - payload.len % 16) % 16]);
    var full: [16]u8 = undefined;
    mac.final(&full);

    const aes = Aes.initEnc(block_key);
    var counter: [16]u8 = @splat(0);
    counter[0] = 1;
    counter[1..14].* = nonce;
    var stream: [16]u8 = undefined;
    aes.encrypt(&stream, &counter);
    for (mic, full[0..mic_len], stream[0..mic_len]) |*m, a, b| m.* = a ^ b;
    counter[15] = 1;
    std.crypto.core.modes.ctr(@TypeOf(aes), aes, payload, payload, counter, .big);
}

test "a block is encrypted in FIPS 197 byte order from any alignment" {
    var h: Harness = undefined;
    try h.ready();
    for (0..4) |offset| {
        var bytes: [3 * 20]u8 = @splat(0xaa);
        bytes[offset..][0..16].* = key;
        bytes[20 + offset ..][0..16].* = plaintext;
        try h.engine.encrypt(bytes[offset..][0..16], bytes[20 + offset ..][0..16], bytes[40 + offset ..][0..16]);
        try expectEqual(ciphertext, bytes[40 + offset ..][0..16].*);
        try expect(std.mem.allEqual(u8, bytes[40 .. 40 + offset], 0xaa) and std.mem.allEqual(u8, bytes[56 + offset ..], 0xaa));
        try expect(h.wiped());
    }
    try expectEqual(0, h.model.depth);
}

test "input and output may be the same block" {
    var h: Harness = undefined;
    try h.ready();
    var block = plaintext;
    try h.engine.encrypt(&key, &block, &block);
    try expectEqual(ciphertext, block);
}

test "the mask changes with every block and keeps its top bit" {
    var h: Harness = undefined;
    h.create();
    try h.engine.init(0xffff_fffd);
    for (0..4) |_| try h.known_answer();
    try expectEqual([4]u32{ 0xffff_fffe, 0xffff_ffff, 0x8000_0000, 0x8000_0001 }, h.model.masks[0..4].*);
    try h.engine.init(5);
    try h.known_answer();
    try expectEqual(0x8000_0006, h.model.masks[4]);
}

test "a block before init" {
    var h: Harness = undefined;
    h.create();
    var out: [16]u8 = @splat(0xaa);
    try expectError(error.Unavailable, h.engine.encrypt(&key, &plaintext, &out));
    try expect(h.engine.quiet());
    try expectEqual(0, h.model.looks);
    try expect(std.mem.allEqual(u8, &out, 0xaa));
    try expectEqual(.off, h.engine.phase);
    try h.engine.init(1);
    try h.known_answer();
}

test "init and quiet while idle" {
    var h: Harness = undefined;
    try h.ready();
    try h.known_answer();
    try expect(h.engine.quiet());
    try h.engine.init(9);
    try expect(h.engine.quiet());
    try h.known_answer();
}

/// The handler has no argument, so the harness is static.
var nested: Harness = undefined;
var nested_calls: usize = 0;

test "a call that interrupts another changes nothing" {
    try nested.ready();
    nested_calls = 0;
    nested.model.interrupt = &struct {
        fn handler() void {
            const engine = &nested.engine;
            const before = engine.*;
            var out: [16]u8 = @splat(0xaa);
            expectError(error.WrongContext, engine.encrypt(&plaintext, &key, &out)) catch @panic("encrypt");
            expectError(error.WrongContext, engine.init(3)) catch @panic("init");
            const packet_before = nested.packet;
            var mic: [4]u8 = @splat(0xaa);
            var payload: [5]u8 = @splat(0xaa);
            expectError(error.WrongContext, nested.ccm(&payload, .{ .write = &mic })) catch @panic("ccm_ble");
            if (!std.mem.allEqual(u8, &payload, 0) or !std.mem.allEqual(u8, &mic, 0)) @panic("plaintext stays");
            if (!std.meta.eql(packet_before, nested.packet)) @panic("packet changed");
            if (engine.quiet()) @panic("quiet");
            if (!std.meta.eql(before, engine.*) or !std.mem.allEqual(u8, &out, 0xaa)) @panic("state changed");
            nested_calls += 1;
        }
    }.handler;
    try nested.known_answer();
    try nested.known_packet();
    try expectEqual(nested.model.starts, nested_calls);
}

test "an engine that is busy at entry is waited for" {
    var h: Harness = undefined;
    try h.ready();
    h.model.busy_for = 10;
    try h.known_answer();
}

test "an engine that stays busy at entry is left alone" {
    var h: Harness = undefined;
    try h.ready();
    for ([_]bool{ false, true }) |stopped| {
        h.model.clock_stopped = stopped;
        h.model.look_cycles = if (stopped) 20 else 60;
        h.model.busy_for = 10_000;
        h.model.section = .{};
        const starts = h.model.starts;
        var out: [16]u8 = @splat(0xaa);
        try expectError(error.Timeout, h.engine.encrypt(&key, &plaintext, &out));
        try expectEqual(starts, h.model.starts);
        try expectEqual(.idle, h.engine.phase);
        try expect(h.wiped() and std.mem.allEqual(u8, &out, 0xaa));
        // Time ends the first wait and the number of looks the second.
        if (stopped) {
            try expectEqual(looks_max, h.model.section.most_looks);
        } else {
            try expect(h.model.section.cycles >= limit_cycles and h.model.section.cycles <= limit_cycles + 2 * 60);
        }
        h.model.busy_for = 0;
        try h.known_answer();
    }
}

test "an engine that becomes idle too late gets no block" {
    var h: Harness = undefined;
    try h.ready();
    var out: [16]u8 = @splat(0xaa);
    // The limit passes while the block is staged.
    h.model.staging_cycles = limit_cycles;
    h.model.busy_for = 3;
    try expectError(error.Timeout, h.engine.encrypt(&key, &plaintext, &out));
    try expectEqual(0, h.model.starts);
    try expectEqual(.idle, h.engine.phase);
    try expect(h.wiped() and std.mem.allEqual(u8, &out, 0xaa));
    h.model.staging_cycles = 100;
    try h.known_answer();

    // The same with the last look that a call may take.
    h.model.clock_stopped = true;
    h.model.busy_for = looks_max;
    try expectError(error.Timeout, h.engine.encrypt(&key, &plaintext, &out));
    try expectEqual(1, h.model.starts);
    try h.known_answer();
}

test "a block that is finished at the limit counts" {
    var h: Harness = undefined;
    try h.ready();
    // Slow enough that the time ends the wait, not the number of looks. The
    // entry look and the staging take 160 cycles.
    h.model.look_cycles = 60;
    h.model.block_looks = (limit_cycles - 160 + 59) / 60 + 1;
    try h.known_answer();
    h.model.block_looks += 1;
    var out: [16]u8 = undefined;
    try expectError(error.Timeout, h.engine.encrypt(&key, &plaintext, &out));
    try h.ready();
    h.model.clock_stopped = true;
    h.model.block_looks = looks_max - 1;
    try h.known_answer();
    h.model.block_looks = looks_max;
    try expectError(error.Timeout, h.engine.encrypt(&key, &plaintext, &out));
}

test "an error flag spoils the block, an old one does not" {
    var h: Harness = undefined;
    try h.ready();
    h.model.fail_next = true;
    var out: [16]u8 = @splat(0xaa);
    try expectError(error.EngineFault, h.engine.encrypt(&key, &plaintext, &out));
    h.engine.io.barrier();
    try expect(h.wiped() and std.mem.allEqual(u8, &out, 0xaa));
    try expect(h.model.error_flag);
    try h.known_answer();
}

test "an engine that writes nothing gives no block" {
    var h: Harness = undefined;
    try h.ready();
    try h.known_answer();
    h.model.mute_next = true;
    var out: [16]u8 = @splat(0xaa);
    try expectError(error.EngineFault, h.engine.encrypt(&key, &plaintext, &out));
    try expect(std.mem.allEqual(u8, &out, 0xaa) and h.wiped());
    try h.known_answer();
}

test "a late block stops everything until it has finished" {
    var h: Harness = undefined;
    for ([_]bool{ false, true }) |stopped| {
        try h.ready();
        h.model.clock_stopped = stopped;
        try h.miss();
        try expectEqual(.late, h.engine.phase);
        try expect(h.wiped());
        const before = h.engine;
        const looks = h.model.looks;
        var out: [16]u8 = @splat(0xaa);
        try expectError(error.Unavailable, h.engine.encrypt(&key, &plaintext, &out));
        try expectError(error.Unavailable, h.engine.init(77));
        try expect(!h.engine.quiet());
        try expectEqual(looks + 3, h.model.looks);
        try expectEqual(1, h.model.starts);
        // Mask and descriptors are still in use.
        try expect(std.meta.eql(before, h.engine));
        try expect(std.mem.allEqual(u8, &out, 0xaa));
    }
}

test "a late block is wiped by the call that finds it finished" {
    const Call = enum { init, encrypt, quiet };
    var h: Harness = undefined;
    for (std.enums.values(Call)) |call| {
        for ([_]bool{ false, true }) |failed| {
            try h.ready();
            try h.miss();
            h.model.fail_next = failed;
            h.model.finish();
            switch (call) {
                .init => try h.engine.init(5),
                .encrypt => try h.known_answer(),
                .quiet => try expect(h.engine.quiet()),
            }
            h.engine.io.barrier();
            try expect(h.wiped());
            try expectEqual(.idle, h.engine.phase);
            try h.known_answer();
        }
    }
}

test "the look for a late block counts against the looks of the call" {
    var h: Harness = undefined;
    try h.ready();
    h.model.clock_stopped = true;
    try h.miss();
    h.model.finish();
    h.model.section = .{};
    try h.miss();
    try expectEqual(looks_max, h.model.section.most_looks);
}

test "a masked section ends soon after the limit" {
    var h: Harness = undefined;
    try h.ready();
    h.model.look_cycles = 60;
    try h.miss();
    try expect(h.model.section.cycles >= limit_cycles);
    try expect(h.model.section.cycles <= limit_cycles + 2 * 60);
}

test "the oracle agrees with the standard library's CCM" {
    const ccm = std.crypto.aead.aes_ccm;
    var prng: std.Random.DefaultPrng = .init(1);
    inline for (.{ ccm.Aes128Ccm8, ccm.Aes128Ccm16 }) |Ccm| {
        for (0..252) |len| {
            var plain: [251]u8 = undefined;
            prng.random().bytes(&plain);
            var expected: [251]u8 = undefined;
            var expected_mic: [Ccm.tag_length]u8 = undefined;
            const header: u8 = @truncate(len);
            Ccm.encrypt(expected[0..len], &expected_mic, plain[0..len], &.{header}, samples.items[2].nonce, samples.key);
            var mic: [Ccm.tag_length]u8 = undefined;
            std_ccm(Ccm.tag_length, samples.key, samples.items[2].nonce, header, plain[0..len], &mic);
            try expectEqualSlices(u8, expected[0..len], plain[0..len]);
            try expectEqual(expected_mic, mic);
        }
    }
    for (samples.items) |sample| {
        var buffer: [27]u8 = undefined;
        const payload = buffer[0..sample.plain.len];
        @memcpy(payload, sample.plain);
        var mic: [4]u8 = undefined;
        std_ccm(4, samples.key, sample.nonce, sample.header, payload, &mic);
        try expectEqualSlices(u8, sample.cipher, payload);
        try expectEqual(sample.mic, mic);
    }
}

test "packets of the Core's sample data, also between blocks" {
    var h: Harness = undefined;
    try h.ready();
    for (0..2) |_| {
        try h.known_packet();
        try h.known_answer();
    }
}

test "packets of every length agree with software in both directions" {
    var h: Harness = undefined;
    try h.ready();
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    for (0..252) |len| {
        const offset = len / 16 % 4;
        var packet_key: [16]u8 = undefined;
        var nonce: [13]u8 = undefined;
        random.bytes(&packet_key);
        random.bytes(&nonce);
        const header = random.int(u8);
        var plain: [260]u8 = undefined;
        random.bytes(&plain);
        var buffer = plain;
        const payload = buffer[offset..][0..len];
        var expected = plain;
        var expected_mic: [4]u8 = undefined;
        std_ccm(4, packet_key, nonce, header, expected[offset..][0..len], &expected_mic);

        var mic: [4]u8 = undefined;
        try h.engine.ccm_ble(&h.packet, &packet_key, &nonce, header, payload, .{ .write = &mic });
        try expectEqual(expected, buffer);
        try expectEqual(expected_mic, mic);
        try expect(h.wiped());
        try h.engine.ccm_ble(&h.packet, &packet_key, &nonce, header, payload, .{ .check = &mic });
        try expectEqual(plain, buffer);
        try expect(h.wiped());
    }
}

test "a changed MIC, payload, header or nonce gives no plaintext" {
    var h: Harness = undefined;
    try h.ready();
    for (samples.items) |sample| {
        const Part = enum { mic, payload, header, nonce };
        for (std.enums.values(Part)) |part| {
            const count = switch (part) {
                .mic => 4,
                .payload => sample.cipher.len,
                .header => 1,
                .nonce => 13,
            };
            for (0..count) |i| for ([_]u8{ 1, 0x80 }) |bit| {
                var buffer: [27]u8 = undefined;
                const payload = buffer[0..sample.cipher.len];
                @memcpy(payload, sample.cipher);
                var mic = sample.mic;
                var header = sample.header;
                var nonce = sample.nonce;
                switch (part) {
                    .mic => mic[i] ^= bit,
                    .payload => payload[i] ^= bit,
                    .header => header ^= bit,
                    .nonce => nonce[i] ^= bit,
                }
                try expectError(error.AuthenticationFailed, h.engine.ccm_ble(&h.packet, &samples.key, &nonce, header, payload, .{ .check = &mic }));
                try expect(std.mem.allEqual(u8, payload, 0) and h.wiped());
                try expectEqual(.idle, h.engine.phase);
            };
        }
    }
    try h.known_packet();
}

test "a packet that fails leaves neither payload nor key" {
    const Failure = enum { off, too_long, busy, idle_too_late, late, fault, no_output };
    var h: Harness = undefined;
    for (std.enums.values(Failure)) |failure| for ([_]bool{ false, true }) |decrypt| for ([_]bool{ false, true }) |stopped| {
        for ([_]usize{ 0, 1, 27, 251 }) |payload_len| {
            const len = if (failure == .too_long) 252 else payload_len;
            // Staging takes no time while the clock stands still.
            if (failure == .idle_too_late and stopped) continue;
            if (failure == .off) h.create() else try h.ready();
            h.model.clock_stopped = stopped;
            switch (failure) {
                .off, .too_long => {},
                .busy => h.model.busy_for = 100_000,
                .idle_too_late => h.model.staging_cycles = packet_budget(len).cycles,
                .late => h.model.block_looks = 100_000,
                .fault => h.model.fail_next = true,
                .no_output => h.model.mute_next = true,
            }
            var payload: [252]u8 = @splat(0xaa);
            var mic: [4]u8 = @splat(0xaa);
            const expected: radioaes.PacketError = switch (failure) {
                .off => error.Unavailable,
                .too_long => error.InvalidLength,
                .busy, .idle_too_late, .late => error.Timeout,
                .fault => error.EngineFault,
                .no_output => if (decrypt) error.AuthenticationFailed else error.EngineFault,
            };
            try expectError(expected, h.ccm(payload[0..len], if (decrypt) .{ .check = &mic } else .{ .write = &mic }));
            try expect(std.mem.allEqual(u8, payload[0..len], 0) and std.mem.allEqual(u8, payload[len..], 0xaa));
            try expect(std.mem.allEqual(u8, &mic, if (decrypt) 0xaa else 0));
            // A write that the CPU has not seen must not come after the wipe.
            h.engine.io.barrier();
            try expect(h.wiped());
            try expectEqual(@as(usize, switch (failure) {
                .late, .fault, .no_output => 1,
                else => 0,
            }), h.model.starts);
            try expectEqual(@as(@TypeOf(h.engine.phase), switch (failure) {
                .off => .off,
                .late => .late,
                else => .idle,
            }), h.engine.phase);
            try expectEqual(0, h.model.depth);
            if (failure == .busy) h.model.busy_for = 0;
            h.model.staging_cycles = 100;
            h.model.block_looks = 7;
            if (failure == .late) h.model.finish();
            if (failure == .off) try h.engine.init(1);
            try h.known_packet();
            try h.known_answer();
        }
    };
}

test "a late packet stops blocks and packets until it has finished" {
    var h: Harness = undefined;
    try h.ready();
    try h.miss_packet(251);
    const engine = h.engine;
    const packet = h.packet;
    var out: [16]u8 = @splat(0xaa);
    var payload: [5]u8 = @splat(0xaa);
    try expectError(error.Unavailable, h.engine.encrypt(&key, &plaintext, &out));
    try expectError(error.Unavailable, h.ccm(&payload, .{ .check = &samples.items[0].mic }));
    try expectError(error.Unavailable, h.engine.init(77));
    try expect(!h.engine.quiet());
    try expect(std.mem.allEqual(u8, &payload, 0) and std.mem.allEqual(u8, &out, 0xaa));
    // Mask, mode and descriptors are still in use.
    try expect(std.meta.eql(engine, h.engine) and std.meta.eql(packet, h.packet));
    try expectEqual(1, h.model.starts);
}

test "every call wipes the output of a late packet and works" {
    const Call = enum { block, packet, init, quiet };
    var h: Harness = undefined;
    for (std.enums.values(Call)) |call| for ([_]usize{ 0, 1, 27, 251 }) |len| {
        try h.ready();
        try h.miss_packet(len);
        h.model.finish();
        // The output is written, but the CPU does not see it yet.
        switch (call) {
            .block => try h.known_answer(),
            .packet => try h.known_packet(),
            .init => try h.engine.init(5),
            .quiet => try expect(h.engine.quiet()),
        }
        h.engine.io.barrier();
        try expect(h.wiped());
        try h.known_packet();
        try h.known_answer();
    };
}

test "a packet after a late block" {
    var h: Harness = undefined;
    try h.ready();
    try h.miss();
    var payload: [27]u8 = @splat(0xaa);
    var mic: [4]u8 = undefined;
    try expectError(error.Unavailable, h.ccm(&payload, .{ .write = &mic }));
    h.model.finish();
    try h.known_packet();
    h.engine.io.barrier();
    try expect(h.wiped());
    try h.known_answer();
}

test "the limit of a packet grows with its length" {
    var h: Harness = undefined;
    for ([_]usize{ 0, 1, 16, 17, 27, 251 }) |len| {
        const budget = packet_budget(len);
        var payload: [251]u8 = @splat(0);
        var mic: [4]u8 = undefined;
        try h.ready();
        h.model.look_cycles = 60;
        h.model.block_looks = (budget.cycles - 160 + 59) / 60 + 1;
        try h.ccm(payload[0..len], .{ .write = &mic });
        h.model.block_looks += 1;
        try expectError(error.Timeout, h.ccm(payload[0..len], .{ .write = &mic }));
        try expect(h.model.section.cycles >= budget.cycles and h.model.section.cycles <= budget.cycles + 2 * 60);

        try h.ready();
        h.model.clock_stopped = true;
        h.model.block_looks = budget.looks - 1;
        try h.ccm(payload[0..len], .{ .write = &mic });
        h.model.block_looks += 1;
        try expectError(error.Timeout, h.ccm(payload[0..len], .{ .write = &mic }));
        try expectEqual(budget.looks, h.model.section.most_looks);
    }
}
