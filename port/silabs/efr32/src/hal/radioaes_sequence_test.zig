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

const ram = 0x2000_0000;
const limit_cycles = 2340;
const looks_max = 82;

pub const Model = struct {
    memory: []u8,
    seen: []u8,
    now: u32 = 0xffff_ff00,
    clock_stopped: bool = false,
    depth: usize = 0,
    gate: enum { closed, opened, usable } = .closed,
    ready: struct { flags: bool = false, control: bool = false, addresses: bool = false } = .{},
    fetch: u32 = 0,
    push: u32 = 0,
    /// Looks until the engine is idle again.
    busy_for: usize = 0,
    /// Looks that the next block needs.
    block_looks: usize = 7,
    pending: ?struct { address: u32, block: [16]u8 } = null,
    /// Written by the engine, visible to the CPU after the next barrier.
    written: ?struct { address: u32, block: [16]u8 } = null,
    error_flag: bool = false,
    fail_next: bool = false,
    /// The engine becomes idle without an output.
    mute_next: bool = false,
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

    fn bytes(self: *Model, from: []u8, address: u32, len: usize) []u8 {
        if (address < ram or address - ram + len > self.memory.len) @panic("address outside the driver's memory");
        if (address % 4 != 0) @panic("unaligned address");
        return from[address - ram ..][0..len];
    }

    fn descriptor(self: *Model, address: u32) Descriptor {
        return std.mem.bytesToValue(Descriptor, self.bytes(self.seen, address, 16));
    }

    fn run(self: *Model) void {
        var steps: [4]Descriptor = undefined;
        var next = self.fetch;
        for (&steps, 0..) |*step, i| {
            step.* = self.descriptor(next);
            next = step.next;
            if ((next == 1) != (i == 3)) @panic("fetch chain has a wrong length");
        }
        const push = self.descriptor(self.push);
        // Tags and flags of sli_aes_crypt_ecb_radio.
        const wanted = [_][2]u32{ .{ 0x2000_0004, 0x6811 }, .{ 16, 0x811 }, .{ 4, 0x11 }, .{ 16, 0x21 } };
        for (steps, wanted) |step, value| {
            if (step.length != value[0] or step.tag != value[1]) @panic("wrong fetch descriptor");
        }
        if (push.length != 16 or push.tag != 0x21 or push.next != 1) @panic("wrong push descriptor");
        const mask = std.mem.readInt(u32, self.bytes(self.seen, steps[0].address, 4)[0..4], .little);
        if (mask >> 31 == 0) @panic("mask without its top bit");
        self.masks[self.starts % self.masks.len] = mask;
        const mode = std.mem.readInt(u32, self.bytes(self.seen, steps[2].address, 4)[0..4], .little);
        if (mode != 0x100) @panic("wrong mode");
        const key_bytes = self.bytes(self.seen, steps[1].address, 16);
        var out: [16]u8 = undefined;
        Aes.initEnc(key_bytes[0..16].*).encrypt(&out, self.bytes(self.seen, steps[3].address, 16)[0..16]);
        self.pending = .{ .address = push.address, .block = out };
        self.busy_for = self.block_looks;
        self.starts += 1;
    }

    /// The engine finishes and writes its output.
    pub fn finish(self: *Model) void {
        self.busy_for = 0;
        if (self.pending) |result| {
            if (!self.mute_next) self.written = .{ .address = result.address, .block = result.block };
            self.mute_next = false;
            self.pending = null;
            if (self.fail_next) self.error_flag = true;
            self.fail_next = false;
        }
    }
};

pub const IO = struct {
    model: *Model,

    pub const looks = looks_max;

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
        return ram + @as(u32, @intCast(@intFromPtr(pointer) - @intFromPtr(self.model.memory.ptr)));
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
    pub fn expired(_: IO, elapsed: u32) bool {
        return elapsed >= limit_cycles;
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
        if (model.written) |result| @memcpy(model.bytes(model.memory, result.address, 16), &result.block);
        model.written = null;
        @memcpy(model.seen, model.memory);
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
    seen: [@sizeOf(Engine)]u8,

    pub fn create(self: *Harness) void {
        self.engine = .{ .io = .{ .model = &self.model } };
        self.model = .{ .memory = std.mem.asBytes(&self.engine), .seen = &self.seen };
        self.seen = @splat(0);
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
        const engine = &self.engine;
        return std.mem.allEqual(u32, &engine.key, 0) and std.mem.allEqual(u32, &engine.input, 0) and
            std.mem.allEqual(u32, &engine.output, 0);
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

test "a call that interrupts a block changes nothing" {
    try nested.ready();
    nested.model.interrupt = &struct {
        fn handler() void {
            const engine = &nested.engine;
            const before = engine.*;
            var out: [16]u8 = @splat(0xaa);
            expectError(error.WrongContext, engine.encrypt(&plaintext, &key, &out)) catch @panic("encrypt");
            expectError(error.WrongContext, engine.init(3)) catch @panic("init");
            if (engine.quiet()) @panic("quiet");
            if (!std.meta.eql(before, engine.*) or !std.mem.allEqual(u8, &out, 0xaa)) @panic("state changed");
            nested_calls += 1;
        }
    }.handler;
    try nested.known_answer();
    try expectEqual(1, nested_calls);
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
