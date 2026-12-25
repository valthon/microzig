const std = @import("std");
const core = @import("core.zig");
const pka = @import("pka.zig");
const p256 = @import("p256.zig");
const trng = @import("trng.zig");
const Reg = @import("registers.zig").Reg;

pub const Access = struct {
    direction: enum { read, write },
    reg: Reg,
    index: usize = 0,
    value: u32,
};

pub const Emulator = struct {
    pub var in_call = false;
    pub var trng_state: trng.State = .{};
    pub const Absolute = enum(u64) {
        _,

        pub fn to_us(self: Absolute) u64 {
            return @backingInt(self);
        }

        pub fn is_reached_by(self: Absolute, other: Absolute) bool {
            return other.to_us() >= self.to_us();
        }
    };
    var now_us: u64 = 0;
    var rng_clock = false;
    var noise = false;
    var sample_count: u32 = 0xffff;
    var sample_count_stuck = false;
    var rng_status: u32 = 0;
    pub var rng_next_status: u32 = 0;
    var rng_words: [6]u32 = @splat(0xaaaaaaaa);

    pub fn now() Absolute {
        rtc_reads += 1;
        defer now_us += 1;
        return @fromBackingInt(frozen_rtc orelse now_us -| rtc_lag_us);
    }
    var powered = false;
    var counter: u32 = 0;
    var cycle_step: u32 = 1;
    var cycles_available = true;
    var register_us: u64 = 0;
    var rtc_lag_us: u64 = 0;
    var frozen_rtc: ?u64 = null;
    var rtc_jump_us: u64 = 0;
    var rtc_reads: usize = 0;
    var interrupt_index: ?usize = null;
    var interrupt_us: u64 = 0;
    var preemption: ?struct {
        access: Access,
        duration_us: u64,
    } = null;
    var preempted_at: ?usize = null;
    var preempted_us: u64 = 0;
    var enable_pause_us: u64 = 0;
    var sample_ready_at: ?u64 = null;
    var enabled_at: u32 = 0;
    var signature_at: u32 = 1;
    var signature_reads: u32 = 0;
    var pka_busy = false;
    var pka_stall = false;
    var dma_result: enum { complete, bus_error, stall, hash_stall } = .complete;
    var dma_block: [64]u8 = undefined;
    var staged_address: usize = 0;
    var hash_state: [8]u32 = undefined;
    var next_hash_word: usize = 0;
    var irq: u32 = 0;
    var dma_pending = false;
    var resets: u8 = 0;
    var map: [pka.register_count]u32 = undefined;
    var mapped: u32 = 0;
    var lengths: [2]u32 = undefined;
    var sram: [1024]u32 = undefined;
    var read_addr: u32 = undefined;
    var write_addr: u32 = undefined;
    var trace: [32000]Access = undefined;
    var count: usize = 0;

    pub fn reset() void {
        std.debug.assert(!in_call and !powered);
        counter = 0;
        cycle_step = 1;
        cycles_available = true;
        register_us = 0;
        rtc_lag_us = 0;
        frozen_rtc = null;
        rtc_jump_us = 0;
        rtc_reads = 0;
        interrupt_index = null;
        interrupt_us = 0;
        preemption = null;
        preempted_at = null;
        preempted_us = 0;
        enable_pause_us = 0;
        sample_ready_at = null;
        enabled_at = 0;
        signature_at = 1;
        signature_reads = 0;
        count = 0;
        dma_result = .complete;
        staged_address = 0;
        irq = core.dma_done | core.dma_error;
        dma_pending = false;
        resets = 0;
        pka_stall = false;
        trng_state = .{};
        now_us = 0;
        rng_clock = false;
        noise = false;
        sample_count = 0xffff;
        sample_count_stuck = false;
        rng_status = 0;
        rng_next_status = 0;
        rng_words = @splat(0xaaaaaaaa);
    }

    pub fn accesses() []const Access {
        return trace[0..count];
    }

    fn record(access: Access) void {
        trace[count] = access;
        count += 1;
        now_us += rtc_jump_us;
        if (interrupt_index == count - 1) {
            preempted_at = count - 1;
            preempted_us = interrupt_us;
            advance(interrupt_us);
        }
        if (preemption) |interrupt| {
            if (std.meta.eql(access, interrupt.access)) {
                preemption = null;
                preempted_at = count - 1;
                preempted_us = interrupt.duration_us;
                advance(interrupt.duration_us);
            }
        }
    }

    pub fn read(comptime reg: Reg, index: usize) u32 {
        std.debug.assert(powered);
        advance(register_us);
        const value: u32 = switch (reg) {
            .host_signature => value: {
                signature_reads += 1;
                break :value if (signature_reads >= signature_at) core.signature else 0;
            },
            .pka_done => status: {
                if (pka_busy and pka_stall) break :status 0;
                pka_busy = false;
                break :status 1;
            },
            .pka_pipe => 1,
            .irr => irq,
            .hash_busy => @intFromBool(dma_result == .hash_stall),
            .hash_h => hash_state[index],
            .sample_cnt => sample_count,
            .rng_isr => status: {
                if (noise and sample_ready_at != null and now_us >= sample_ready_at.?) rng_status |= 1;
                break :status rng_status;
            },
            .ehr_data => data: {
                std.debug.assert(rng_clock and rng_status & 0x1f == 1);
                break :data rng_words[index];
            },
            .memory_map => map[index],
            .sram_rdata => data: {
                std.debug.assert(!pka_busy);
                defer read_addr += 1;
                break :data sram[read_addr];
            },
            else => @panic("unexpected CC310 read"),
        };
        record(.{ .direction = .read, .reg = reg, .index = index, .value = value });
        return value;
    }

    fn advance(us: u64) void {
        now_us += us;
        if (cycle_step != 0) counter +%= @intCast(us * core.cycles_per_us);
    }

    pub fn write(comptime reg: Reg, index: usize, value: u32) void {
        advance(register_us);
        if (reg == .enable) {
            std.debug.assert(powered != (value != 0));
            powered = value != 0;
            if (!powered) std.debug.assert(!rng_clock and !noise and rng_status & 2 == 0);
        } else {
            std.debug.assert(powered);
        }
        switch (reg) {
            .rng_clock => rng_clock = value != 0,
            .rng_reset => {
                std.debug.assert(rng_clock);
                rng_clock = false;
                noise = false;
                sample_count = 0xffff;
                rng_status = 0;
            },
            .sample_cnt => {
                std.debug.assert(rng_clock and !noise);
                if (!sample_count_stuck) sample_count = value;
            },
            .noise_source => {
                std.debug.assert(rng_clock);
                noise = value != 0;
                if (noise) {
                    enabled_at = counter;
                    rng_status |= rng_next_status;
                    advance(enable_pause_us);
                }
            },
            .rng_icr => rng_status &= ~(value & ~@as(u32, 2)),
            .trng_debug => std.debug.assert(rng_clock and !noise and value == 0x0a),
            .trng_config => std.debug.assert(rng_clock and !noise and value <= 3),
            .hash_init_state => if (value != 0) {
                next_hash_word = hash_state.len;
            } else {
                std.debug.assert(next_hash_word == 0);
            },
            .hash_h => {
                next_hash_word -= 1;
                std.debug.assert(index == next_hash_word);
                hash_state[index] = value;
            },
            .icr => irq &= ~value,
            .din_source => std.debug.assert(value == 1),
            .din_size => {
                std.debug.assert(value == 64 and irq == 0 and staged_address != 0);
                dma_pending = dma_result == .stall or dma_result == .bus_error;
                switch (dma_result) {
                    .stall => {},
                    .bus_error => irq = core.dma_error | core.dma_done,
                    .hash_stall => irq = core.dma_done,
                    .complete => {
                        irq = core.dma_done;
                        var hasher = Sha256.init(.{});
                        hasher.s = hash_state;
                        hasher.update(&dma_block);
                        hash_state = hasher.s;
                    },
                }
            },
            .hash_reset => resets |= 1,
            .din_reset => {
                if (dma_pending) {
                    const staging: *align(4) const [64]u8 = @ptrFromInt(staged_address);
                    std.debug.assert(std.mem.eql(u8, staging, &dma_block));
                    dma_pending = false;
                }
                resets |= 2;
            },
            .din_fifo_reset => {
                std.debug.assert(resets == 3);
                resets |= 4;
            },
            .pka_reset => {
                pka_busy = false;
                mapped = 0;
                map = @splat(0);
                lengths = @splat(0);
                // Poison to detect reads of a register that was never loaded or computed.
                sram = @splat(0xffffffff);
            },
            .pka_length => lengths[index] = value,
            .pka_special => std.debug.assert(value == (1 << 5) | (30 << 10) | (31 << 15)),
            .memory_map => {
                const mask = @as(u32, 1) << @intCast(index);
                std.debug.assert(mapped & mask == 0);
                mapped |= mask;
                map[index] = value;
            },
            .sram_waddr => {
                std.debug.assert(!pka_busy);
                write_addr = value;
            },
            .sram_raddr => {
                std.debug.assert(!pka_busy);
                read_addr = value;
            },
            .sram_wdata => {
                std.debug.assert(!pka_busy);
                sram[write_addr] = value;
                write_addr += 1;
            },
            .opcode => execute(@bitCast(value)),
            else => {},
        }
        record(.{ .direction = .write, .reg = reg, .index = index, .value = value });
    }

    fn value_at(address: u32) u384 {
        var value: u384 = 0;
        for (sram[address..][0..pka.register_words], 0..) |word, i|
            value |= @as(u384, word) << @as(u9, @intCast(i * 32));
        return value;
    }

    fn mod_mul(a: u384, b: u384) u384 {
        return @intCast((@as(u512, @as(u256, @intCast(a))) * @as(u256, @intCast(b))) % pka.modulus);
    }

    fn execute(instruction: pka.Instruction) void {
        std.debug.assert(!pka_busy and mapped == 0xffffffff);
        std.debug.assert(lengths[instruction.length] == switch (instruction.op) {
            .mul => @as(u32, 256),
            else => pka.register_words * 32,
        });
        std.debug.assert(value_at(map[0]) == pka.modulus);
        std.debug.assert(!instruction.discard and !instruction.immediate_left and !instruction.immediate_right);
        pka_busy = true;
        const a = value_at(map[instruction.left]);
        const b = value_at(map[instruction.right]);
        const overflow = @as(u384, 0xdeadbeef) << 256;
        const result: u384 = switch (instruction.op) {
            .add => (a + b) % pka.modulus,
            .sub => (a + pka.modulus - b) % pka.modulus,
            .mask => a & b,
            .mul => mod_mul(a, b) | overflow,
        };
        const dest = instruction.out;
        std.mem.swap(u32, &map[dest], &map[30]);
        for (sram[map[dest]..][0..pka.register_words], 0..) |*word, i|
            word.* = @truncate(result >> @as(u9, @intCast(i * 32)));
    }

    pub fn thread_mode() bool {
        return true;
    }

    pub fn enable_cycles() bool {
        return cycles_available;
    }

    pub fn cycles() u32 {
        defer counter +%= cycle_step;
        return counter;
    }

    pub fn reset_delay() void {}

    pub fn dma_source(staging: *align(4) const [64]u8) u32 {
        staged_address = @intFromPtr(staging);
        dma_block = staging.*;
        return 1;
    }
};

const D = core.Driver(Emulator, .{ .wait_bound = 4 });

fn noop(_: D.CallContext) core.Error!void {}

fn fault(_: D.CallContext) core.Error!void {
    return error.HardwareFault;
}

test "cc310: a wait finished at its bound is not a fault" {
    Emulator.reset();
    Emulator.cycle_step = 4;
    Emulator.signature_at = 2;
    try D.call(.add, noop, .{});
    try std.testing.expectEqual(@as(u32, 2), Emulator.signature_reads);

    // A stalled cycle counter still hits the turn bound plus the final read.
    Emulator.reset();
    Emulator.cycle_step = 0;
    Emulator.signature_at = 6;
    try std.testing.expectError(error.HardwareFault, D.call(.add, noop, .{}));
    try std.testing.expectEqual(@as(u32, 5), Emulator.signature_reads);
}

fn expect_off() !void {
    const trace = Emulator.accesses();
    try std.testing.expectEqualSlices(Access, &.{
        .{ .direction = .write, .reg = .rng_icr, .value = 0x3f },
        .{ .direction = .write, .reg = .icr, .value = 0x7f0 },
        .{ .direction = .write, .reg = .enable, .value = 0 },
    }, trace[trace.len - 3 ..]);
    try std.testing.expect(!Emulator.powered and !Emulator.in_call);
}

test "cc310: every exit path writes RNG_ICR, ICR, ENABLE = 0 in order" {
    Emulator.reset();
    try D.call(.add, noop, .{});
    try expect_off();

    Emulator.reset();
    try std.testing.expectError(error.HardwareFault, D.call(.add, fault, .{}));
    try expect_off();

    Emulator.reset();
    try std.testing.expectError(error.HardwareFault, D.call(.hash, fault, .{}));
    try expect_off();

    Emulator.reset();
    Emulator.signature_at = 6;
    try std.testing.expectError(error.HardwareFault, D.call(.hash, noop, .{}));
    try expect_off();
}

fn check_nested(_: D.CallContext) core.Error!void {
    const Other = core.Driver(Emulator, .{ .wait_bound = 20 });
    const Nested = struct {
        fn unexpected(_: Other.CallContext) core.Error!void {
            @panic("accepted a nested call");
        }
    };
    const count = Emulator.count;
    if (Other.call(.add, Nested.unexpected, .{})) {
        @panic("accepted a nested call");
    } else |err| {
        std.debug.assert(err == error.Busy);
    }
    const input: p256.Jacobian = @splat(@splat(0));
    var output = input;
    const affine: p256.Affine = @splat(@splat(0));
    const initial: [8]u32 = @splat(0);
    var digest = initial;
    for ([_]core.Error!void{
        Other.p256.double_jac(&output, &input),
        Other.p256.add_mixed(&output, &input, &affine),
        Other.p256.normalize_jac(&output),
        Other.hash.block(&digest, &@as([64]u8, @splat(0))),
    }) |result| {
        if (result) |_| {
            @panic("accepted work while CC310 was busy");
        } else |err| {
            std.debug.assert(err == error.Busy);
        }
    }
    std.debug.assert(std.meta.eql(input, output) and std.meta.eql(initial, digest));
    std.debug.assert(Emulator.powered and Emulator.count == count);
}

test "cc310: nested call returns Busy and leaves the block on" {
    Emulator.reset();
    try D.call(.add, check_nested, .{});
    try expect_off();
}

const Software = std.crypto.ecc.P256;
const Fe = Software.Fe;

fn to_point(p: Software) p256.Point {
    return .{ p256.decode(&p.x.toBytes(.big)), p256.decode(&p.y.toBytes(.big)), p256.decode(&p.z.toBytes(.big)) };
}

fn from_point(p: p256.Point) !Software {
    return .{
        .x = try Fe.fromBytes(p256.encode(p[0]), .big),
        .y = try Fe.fromBytes(p256.encode(p[1]), .big),
        .z = try Fe.fromBytes(p256.encode(p[2]), .big),
    };
}

fn expect_point(expected: Software, actual: Software) !void {
    try std.testing.expect(actual.sub(expected).z.isZero());
}

test "cc310 p256: complete PKA addition and doubling match software" {
    const p = Software.basePoint;
    const q = p.dbl().add(p).dbl();
    const points = [_]Software{ p, q, p.neg(), Software.identityElement };
    for (points) |left| {
        for (points) |right| {
            Emulator.reset();
            var result: p256.Point = undefined;
            try D.p256.add(.add, &result, &to_point(left), &to_point(right));
            try expect_point(left.add(right), try from_point(result));
        }
        Emulator.reset();
        var result: p256.Point = undefined;
        try D.p256.double(.dbl, &result, &to_point(left));
        try expect_point(left.dbl(), try from_point(result));
    }
}

fn to_jacobian(p: Software) p256.Jacobian {
    if (p.z.isZero()) return .{ p256.encode(pka.one), p256.encode(pka.one), @splat(0) };
    return .{ p.x.mul(p.z).toBytes(.big), p.y.mul(p.z.sq()).toBytes(.big), p.z.toBytes(.big) };
}

fn from_jacobian(p: p256.Jacobian) !Software {
    const z = try Fe.fromBytes(p[2], .big);
    if (z.isZero()) return Software.identityElement;
    const x = try Fe.fromBytes(p[0], .big);
    const y = try Fe.fromBytes(p[1], .big);
    const inv = z.invert();
    return .{ .x = x.mul(inv), .y = y.mul(inv.sq()), .z = z };
}

pub fn trace_without_data(out: []Access) []Access {
    const trace = Emulator.accesses();
    for (trace, out[0..trace.len]) |entry, *dest| {
        dest.* = entry;
        switch (entry.reg) {
            .sram_rdata, .sram_wdata => dest.value = 0,
            else => {},
        }
    }
    return out[0..trace.len];
}

test "cc310 p256: hook traces are input-independent" {
    try check_hook_traces(D, 0);
    try check_hook_traces(HarvestDriver, 1);
}

fn check_hook_traces(comptime Driver: type, status: u32) !void {
    const p = Software.basePoint;
    const q = p.dbl().add(p);
    const points = [_]Software{ p, q, p.neg(), Software.identityElement };
    const a = p.affineCoordinates();
    const affine: p256.Affine = .{ a.x.toBytes(.big), a.y.toBytes(.big) };
    var expected_buffer: [4096]Access = undefined;
    var actual_buffer: [4096]Access = undefined;
    inline for (.{ .double_jac, .add_mixed, .normalize_jac }) |hook| {
        var expected_trace: []Access = undefined;
        for (points, 0..) |point, i| {
            if (hook == .normalize_jac and point.z.isZero()) continue;
            Emulator.reset();
            Emulator.rng_next_status = status;
            const input = to_jacobian(point);
            var result = input;
            switch (hook) {
                .double_jac => try Driver.p256.double_jac(&result, &input),
                .add_mixed => try Driver.p256.add_mixed(&result, &input, &affine),
                .normalize_jac => try Driver.p256.normalize_jac(&result),
                else => unreachable,
            }
            const expected_point = switch (hook) {
                .double_jac => point.dbl(),
                .add_mixed => point.add(p),
                .normalize_jac => point,
                else => unreachable,
            };
            expect_point(expected_point, try from_jacobian(result)) catch |err| {
                std.debug.print("hook {s}, input {}\n", .{ @tagName(hook), i });
                return err;
            };
            if (i == 0) {
                expected_trace = trace_without_data(&expected_buffer);
            } else {
                try std.testing.expectEqualSlices(Access, expected_trace, trace_without_data(&actual_buffer));
            }
        }
    }
}

test "cc310 p256: square-and-multiply inversion agrees with software" {
    const z = pka.words(0xcafef00d);
    const expected = (try Software.Fe.fromBytes(@bitCast(z), .little)).invert().toBytes(.little);
    var actual: pka.Word = undefined;
    for (0..32) |unit| {
        Emulator.reset();
        try D.p256.invert(&actual, &z, unit, 32);
    }
    try std.testing.expectEqual(expected, @as([32]u8, @bitCast(actual)));

    const point = to_jacobian(Software.basePoint.dbl());
    var normalized = point;
    Emulator.reset();
    try D.p256.normalize_jac(&normalized);
    try expect_point(Software.basePoint.dbl(), try from_jacobian(normalized));
}

const Sha256 = std.crypto.hash.sha2.Sha256;

test "cc310 hash: DMA source is the staging block" {
    Emulator.reset();
    const input = &(@as([64]u8, @splat(0x12)));
    var software = Sha256.init(.{});
    var state = software.s;
    software.update(input);
    try D.hash.block(&state, input);
    try std.testing.expectEqual(software.s, state);
    try std.testing.expectEqual(input.*, Emulator.dma_block);
    try std.testing.expect(Emulator.staged_address != @intFromPtr(input));
    try expect_off();
}

test "cc310 hash: either wait fault or AHB_ERR resets HASH, DIN DMA and DIN FIFO" {
    for ([_]@TypeOf(Emulator.dma_result){ .stall, .bus_error, .hash_stall }) |mode| {
        Emulator.reset();
        Emulator.dma_result = mode;
        const initial = Sha256.init(.{}).s;
        var state = initial;
        try std.testing.expectError(error.HardwareFault, D.hash.block(&state, &@as([64]u8, @splat(0xb7))));
        try std.testing.expectEqual(initial, state);
        try std.testing.expectEqual(@as(u8, 7), Emulator.resets);
        try expect_off();
    }
}

const CollectDriver = core.Driver(Emulator, .{
    .wait_bound = 4,
    .trng_mode = .collect,
    .trng_step_costs = .{ .provisional = false, .power_span = 16 },
    .trng_wait_bound = 4,
    .trng_max_discards = 3,
});
const HarvestDriver = core.Driver(Emulator, .{
    .wait_bound = 4,
    .trng_mode = .harvest,
    .bench_harvest_all = true,
    .trng_max_discards = 3,
});
const Collect = CollectDriver.trng;
const Harvest = HarvestDriver.trng;

test "cc310 trng: mix consumes each harvested byte once and zeroes it" {
    Emulator.reset();
    Emulator.trng_state.stats.startup_remaining = 0;
    Emulator.rng_next_status = 1;
    try Collect.top_up();
    var first: [8]u8 = @splat(0xff);
    var rest: [32]u8 = @splat(0xff);
    try std.testing.expectEqual(@as(usize, 8), Collect.mix(&first));
    try std.testing.expectEqual(@as(usize, 16), Collect.mix(&rest));
    try std.testing.expectEqual(@as(usize, 0), Collect.mix(&first));
    try std.testing.expectEqual(@as([8]u8, @splat(0x55)), first);
    try std.testing.expectEqual(@as([16]u8, @splat(0x55)), rest[0..16].*);
    try std.testing.expectEqual(@as([16]u8, @splat(0xff)), rest[16..].*);
    try std.testing.expectEqual(@as([32]u8, @splat(0)), Emulator.trng_state.buffer);
}

test "cc310 trng: a collection appends only what fits and zeroes the rest" {
    for ([_]u8{ 0, 8, 31, 32 }) |buffered| {
        Emulator.reset();
        Emulator.trng_state.stats.startup_remaining = 0;
        Emulator.trng_state.stats.buffered = buffered;
        @memset(Emulator.trng_state.buffer[0..buffered], 0x42);
        Emulator.rng_next_status = 1;
        try Collect.top_up();
        const len = @min(@as(usize, buffered) + 24, 32);
        try std.testing.expectEqual(len, Collect.health().buffered);
        for (Emulator.trng_state.buffer[0..buffered]) |byte| try std.testing.expectEqual(@as(u8, 0x42), byte);
        for (Emulator.trng_state.buffer[buffered..len]) |byte| try std.testing.expectEqual(@as(u8, 0xaa), byte);
    }

    Emulator.reset();
    Emulator.trng_state.stats.startup_remaining = 0;
    Emulator.rng_next_status = 1;
    var bytes: [25]u8 = @splat(0xff);
    try Collect.xor_fill(&bytes, @fromBackingInt(400));
    try std.testing.expectEqual(@as([25]u8, @splat(0x55)), bytes);
    try std.testing.expectEqual(@as(u8, 23), Collect.health().buffered);
    try std.testing.expectEqual(@as([9]u8, @splat(0)), Emulator.trng_state.buffer[23..].*);
}

test "cc310 trng: a start read-back miss drops the collection, not the operation" {
    Emulator.reset();
    Emulator.sample_count_stuck = true;
    var point: p256.Point = undefined;
    try HarvestDriver.p256.double(.dbl, &point, &to_point(Software.basePoint));
    try expect_point(Software.basePoint.dbl(), try from_point(point));
    try std.testing.expectEqual(@as(u32, 1), Harvest.health().start_misses);
    var turns: usize = 0;
    for (Emulator.accesses()) |entry| {
        if (entry.reg == .sample_cnt and entry.direction == .read) turns += 1;
    }
    try std.testing.expectEqual(@as(usize, 8), turns);

    var jac: p256.Jacobian = undefined;
    try HarvestDriver.p256.double_jac(&jac, &to_jacobian(Software.basePoint));
    try expect_point(Software.basePoint.dbl(), try from_jacobian(jac));

    Emulator.reset();
    Emulator.sample_count_stuck = true;
    const input: [64]u8 = @splat(0x42);
    var expected = Sha256.init(.{});
    var actual = expected.s;
    expected.update(&input);
    try HarvestDriver.hash.block(&actual, &input);
    try std.testing.expectEqual(expected.s, actual);
    try std.testing.expectError(error.NotReady, Collect.top_up());
    try std.testing.expectEqual(@as(u32, 2), Collect.health().start_misses);
}

fn expect_rng_exit() !void {
    const trace = Emulator.accesses();
    const tail = trace[trace.len - 6 ..];
    try std.testing.expect(tail[1].value & 2 == 0);
    try std.testing.expectEqualSlices(Access, &.{
        .{ .direction = .write, .reg = .noise_source, .value = 0 },
        .{ .direction = .read, .reg = .rng_isr, .value = tail[1].value },
        .{ .direction = .write, .reg = .rng_icr, .value = 0x3f },
        .{ .direction = .write, .reg = .rng_clock, .value = 0 },
        .{ .direction = .write, .reg = .icr, .value = 0x7f0 },
        .{ .direction = .write, .reg = .enable, .value = 0 },
    }, tail);
}

test "cc310 trng: an exit after RNG_CLK = 1 writes NOISE_SOURCE = 0, RNG_ICR, RNG_CLK = 0, ICR, ENABLE = 0 in order" {
    Emulator.reset();
    try std.testing.expectError(error.NotReady, Collect.top_up());
    try expect_rng_exit();

    Emulator.reset();
    Emulator.sample_count_stuck = true;
    try std.testing.expectError(error.NotReady, Collect.top_up());
    try expect_rng_exit();

    Emulator.reset();
    Emulator.dma_result = .bus_error;
    var hash = Sha256.init(.{}).s;
    try std.testing.expectError(error.HardwareFault, HarvestDriver.hash.block(&hash, &@as([64]u8, @splat(0))));
    try expect_rng_exit();
}

test "cc310 trng: consecutive hardware discards latch at trng_max_discards" {
    Emulator.reset();
    for ([_]u32{ 2, 4, 8, 16 }) |bit| {
        Emulator.rng_next_status = bit | 1;
        try std.testing.expectError(error.NotReady, Collect.top_up());
        try std.testing.expectEqual(@as(u32, 1), Collect.health().consecutive_discards);
        try std.testing.expectEqual(@as(u32, 0), Emulator.rng_status);
        Emulator.rng_next_status = 1;
        try std.testing.expectError(error.NotReady, Collect.top_up());
        try std.testing.expectEqual(@as(u32, 0), Collect.health().consecutive_discards);
    }
    Emulator.rng_next_status = 4;
    try std.testing.expectError(error.NotReady, Collect.top_up());
    Emulator.rng_next_status = 0;
    try std.testing.expectError(error.NotReady, Collect.top_up());
    try std.testing.expectEqual(@as(u32, 1), Collect.health().consecutive_discards);
    Emulator.sample_count_stuck = true;
    try std.testing.expectError(error.NotReady, Collect.top_up());
    try std.testing.expectEqual(null, Collect.health().failure);
    try std.testing.expectError(error.TrngFailed, Collect.top_up());
    try std.testing.expectEqual(.hardware_discards, Collect.health().failure);
    try std.testing.expectEqual(@as(u32, 3), Collect.health().consecutive_discards);
}

test "cc310 trng: no byte is used before startup or after a failure" {
    Emulator.reset();
    Emulator.rng_next_status = 1;
    var out: [8]u8 = @splat(0x42);
    for (0..Collect.health().startup_remaining) |_| {
        try std.testing.expectError(error.NotReady, Collect.top_up());
        try std.testing.expectEqual(@as(usize, 0), Collect.mix(&out));
    }
    try Collect.top_up();
    try std.testing.expectEqual(@as(u8, 24), Collect.health().buffered);
    Emulator.rng_words = @splat(0);
    try std.testing.expectError(error.TrngFailed, Collect.top_up());
    try std.testing.expectEqual(.repetition, Collect.health().failure);
    try std.testing.expectEqual(@as([32]u8, @splat(0)), Emulator.trng_state.buffer);
    try std.testing.expectEqual(@as(usize, 0), Harvest.mix(&out));
    try std.testing.expectEqual(@as([8]u8, @splat(0x42)), out);
    try std.testing.expectError(error.TrngFailed, Collect.xor_fill(&out, @fromBackingInt(100)));
}

test "cc310 trng: a missing sample returns timeout without failing the RNG" {
    Emulator.reset();
    var out: [8]u8 = @splat(0x42);
    try std.testing.expectError(error.Timeout, Collect.xor_fill(&out, @fromBackingInt(400)));
    try std.testing.expectEqual(@as([8]u8, @splat(0x42)), out);
    try std.testing.expect(Collect.health().not_ready > 0);
    try std.testing.expectEqual(null, Collect.health().failure);
}

test "cc310 trng: calibration step spans cover XOR entry admission through return" {
    const Bench = core.Driver(Emulator, .{
        .trng_mode = .collect,
        .calibrating = true,
        .trng_bench = true,
    }).trng;
    Emulator.reset();
    Emulator.register_us = 1;
    Emulator.trng_state.stats.startup_remaining = 0;
    Emulator.rng_next_status = 1;
    Bench.spans = .{};
    var bytes: [2]u8 = @splat(0);
    const before = Emulator.cycles();
    try Bench.xor_fill(&bytes, @fromBackingInt(400));
    const returned_at = Emulator.cycles();
    Bench.bench_finish_steps(returned_at);

    var partitioned: u32 = 0;
    inline for (std.enums.values(trng.Step)) |step| {
        const span = @field(Bench.spans, @tagName(step));
        try std.testing.expectEqual(@as(u32, 1), span.n);
        partitioned += span.max;
    }
    // The first read inside xor_fill follows our outside reading by one emulated cycle.
    try std.testing.expectEqual(returned_at -% before -% Emulator.cycle_step, partitioned);
    try std.testing.expectEqual(@as([2]u8, @splat(0xaa)), bytes);
}

test "cc310 trng: calibration exercises the full configured read-back path" {
    const Bench = core.Driver(Emulator, .{
        .trng_mode = .collect,
        .calibrating = true,
        .trng_bench = true,
    }).trng;
    Emulator.reset();
    Bench.spans = .{};
    Bench.bench_full_readback = true;
    defer Bench.bench_full_readback = false;
    Emulator.rng_next_status = 1;
    const result = Bench.top_up();
    Bench.bench_finish_steps(Emulator.cycles());
    try std.testing.expectError(error.NotReady, result);
    try std.testing.expectEqual(@as(u32, 1), Bench.spans.full_readback_starts);
    try std.testing.expectEqual(Bench.start_turn_limit, Bench.spans.readback.n);
    try std.testing.expectEqual(@as(u32, 1), Bench.spans.start.n);
    try expect_rng_exit();
}

test "cc310 trng: calibration requires a final read-back miss through shutdown" {
    const Bench = core.Driver(Emulator, .{ .trng_mode = .collect, .calibrating = true, .trng_bench = true }).trng;
    Emulator.reset();
    Bench.spans = .{};
    Emulator.sample_count_stuck = true;
    Emulator.trng_state.stats.consecutive_discards = (core.Options{}).trng_max_discards - 1;
    Emulator.trng_state.stats.buffered = 31;
    Emulator.trng_state.buffer = @splat(0x42);
    const result = Bench.top_up();
    Bench.bench_finish_steps(Emulator.cycles());
    try std.testing.expectError(error.TrngFailed, result);
    try std.testing.expect(Bench.bench_buffer_is_clear());
    try expect_rng_exit();
    const latch = Bench.spans.full_readback_latch;
    try std.testing.expectEqual(@as(u32, 1), latch.n);
    try std.testing.expectEqual(Bench.spans.start.max + Bench.spans.off.max + Bench.spans.exit.max, latch.max);
    try std.testing.expectEqual(@as(u32, 0), Bench.spans.full_readback_miss.n);
}

test "cc310 trng: both retry loops stop after a capped sample wait with a frozen clock" {
    const Bench = core.Driver(Emulator, .{
        .trng_mode = .collect,
        .calibrating = true,
        .trng_wait_bound = 4,
    }).trng;
    for ([_]bool{ false, true }) |calibrate| {
        Emulator.reset();
        Emulator.frozen_rtc = 0;
        Emulator.cycle_step = 0;
        var out: [1]u8 = .{0x42};
        const deadline: Emulator.Absolute = @fromBackingInt(1000);
        const result = if (calibrate) Bench.bench_fill_buffer(deadline) else Bench.xor_fill(&out, deadline);
        try std.testing.expectError(error.Timeout, result);
        try std.testing.expectEqual(@as(u32, 1), Bench.health().started);
        try std.testing.expectEqual(@as(u32, 1), Bench.health().not_ready);
        try std.testing.expectEqual(@as([1]u8, .{0x42}), out);
        try expect_rng_exit();
    }
}

test "cc310 trng: both retry loops exhaust the opening count with a frozen clock" {
    const costs = comptime tuned: {
        var sample = trng.step_costs;
        sample.opening = 50;
        break :tuned sample;
    };
    const Bench = core.Driver(Emulator, .{
        .trng_mode = .collect,
        .calibrating = true,
        .trng_step_costs = costs,
    }).trng;
    // Fits one opening and a complete ready turn, but not two openings.
    const deadline: Emulator.Absolute = @fromBackingInt(32 + costs.margin + costs.opening_cost() + costs.harvest);
    for ([_]bool{ false, true }) |calibrate| {
        Emulator.reset();
        Emulator.frozen_rtc = 0;
        Emulator.rng_next_status = 1;
        Emulator.trng_state.stats.startup_remaining = 0;
        var out: [25]u8 = @splat(0x42);
        const result = if (calibrate) Bench.bench_fill_buffer(deadline) else Bench.xor_fill(&out, deadline);
        try std.testing.expectError(error.Timeout, result);
        try std.testing.expectEqual(@as(u32, 1), Bench.health().started);
        try std.testing.expectEqual(@as(u32, 1), Bench.health().harvested);
        if (calibrate) {
            try std.testing.expectEqual(@as(u8, 24), Bench.health().buffered);
        } else {
            try std.testing.expectEqualSlices(u8, &@as([24]u8, @splat(0xe8)), out[0..24]);
            try std.testing.expectEqual(@as(u8, 0x42), out[24]);
        }
        try expect_rng_exit();
    }
}

test "cc310 trng: only an eligible bracket records a full-buffer skip" {
    const Device = core.Driver(Emulator, .{ .trng_mode = .harvest });
    Emulator.reset();
    Emulator.trng_state.stats.buffered = 32;
    var digest = Sha256.init(.{}).s;
    try Device.hash.block(&digest, &@as([64]u8, @splat(0)));
    try std.testing.expectEqual(@as(u32, 0), Device.trng.health().skipped_full);
    var point = to_jacobian(Software.basePoint.dbl());
    try Device.p256.normalize_jac(&point);
    try std.testing.expectEqual(@as(u32, 1), Device.trng.health().skipped_full);
    try std.testing.expectEqual(@as(u32, 0), Device.trng.health().started);
}

test "cc310 trng: top_up_budget_fits at its boundary" {
    const default = trng.step_costs;
    const custom: trng.StepCosts = .{ .provisional = false, .opening = 12, .start = 80, .mix = 4 };
    inline for (.{ default, custom }) |costs| {
        const budget: u32 = @intCast(32 + costs.margin + costs.opening_cost());
        try std.testing.expect(trng.top_up_budget_fits(costs, budget));
        try std.testing.expect(!trng.top_up_budget_fits(costs, budget - 1));
    }
    const Boundary = core.Driver(Emulator, .{
        .trng_mode = .collect,
        .trng_step_costs = custom,
        .top_up_budget = 32 + custom.margin + custom.opening_cost(),
    }).trng;
    Emulator.reset();
    Emulator.now_us = 32;
    Emulator.rtc_lag_us = 32;
    Emulator.register_us = 4;
    try std.testing.expectError(error.NotReady, Boundary.top_up());
    try std.testing.expectEqual(@as(u32, 1), Boundary.health().started);
    try expect_rng_exit();
}

test "cc310 trng: power-up is bounded by C_up" {
    for ([_]u32{ 6, 8, 100 }) |ready_at| {
        Emulator.reset();
        Emulator.register_us = 4;
        Emulator.signature_at = ready_at;
        Emulator.rng_next_status = 1;
        if (ready_at > 8) {
            try std.testing.expectError(error.HardwareFault, Collect.top_up());
            try expect_off();
        } else {
            try std.testing.expectError(error.NotReady, Collect.top_up());
            try expect_rng_exit();
        }
        try std.testing.expectEqual(@min(ready_at, 8), Emulator.signature_reads);
        try std.testing.expect(Emulator.now_us < Collect.top_up_budget);
    }
    const NoDwt = core.Driver(Emulator, .{
        .trng_mode = .collect,
        .trng_step_costs = .{ .provisional = false, .power_span = 1 },
    }).trng;
    Emulator.reset();
    Emulator.cycles_available = false;
    Emulator.signature_at = 1000;
    try std.testing.expectError(error.HardwareFault, NoDwt.top_up());
    try std.testing.expectEqual(@as(u32, 129), Emulator.signature_reads);
    try expect_off();
}

test "cc310 trng: start checks bound own work" {
    const deadline = 400;
    var total: usize = 0;
    var commit_index: usize = 0;
    var baseline_us: u64 = 0;
    var index: usize = 0;
    while (true) : (index += 1) {
        Emulator.reset();
        Emulator.register_us = 4;
        Emulator.rtc_lag_us = 32;
        Emulator.now_us = 32;
        Emulator.rng_next_status = 1;
        Emulator.trng_state.stats.startup_remaining = 0;
        if (index != 0) {
            Emulator.interrupt_index = index - 1;
            Emulator.interrupt_us = deadline;
        }
        var out: [1]u8 = .{0x42};
        const result = Collect.xor_fill(&out, @fromBackingInt(deadline));
        if (index == 0) {
            try result;
            total = Emulator.accesses().len;
            baseline_us = Emulator.now_us;
            for (Emulator.accesses(), 0..) |access, i| {
                if (access.reg == .rng_isr and access.value == 1) {
                    commit_index = i;
                    break;
                }
            }
            try std.testing.expect(commit_index > 0 and baseline_us < deadline);
        } else if (index - 1 < commit_index) {
            try std.testing.expectError(error.Timeout, result);
            try std.testing.expectEqual(@as([1]u8, .{0x42}), out);
            for (Emulator.accesses()) |access| try std.testing.expect(access.reg != .ehr_data);
        } else {
            try result;
            try std.testing.expectEqual(@as([1]u8, .{0xe8}), out);
            try std.testing.expectEqual(baseline_us + deadline, Emulator.now_us);
        }
        try std.testing.expect(Emulator.now_us <= deadline + Emulator.preempted_us);
        try std.testing.expect(!Emulator.powered and !Emulator.rng_clock);
        try std.testing.expectEqual(@as(u32, 0), Collect.health().discarded);
        if (index == total) break;
    }
}

test "cc310 trng: a deadline is never a discard" {
    const Bench = core.Driver(Emulator, .{ .trng_mode = .harvest, .trng_bench = true }).trng;
    // One reset, one successful read-back turn, two polling turns, shutdown.
    for ([_]Access{
        .{ .direction = .write, .reg = .rng_reset, .value = 1 },
        .{ .direction = .write, .reg = .sample_cnt, .value = 128 },
        .{ .direction = .read, .reg = .sample_cnt, .value = 128 },
        .{ .direction = .read, .reg = .rng_isr, .value = 0 },
    }) |access| {
        Emulator.reset();
        for (0..4) |_| {
            Emulator.preemption = .{ .access = access, .duration_us = Collect.top_up_budget };
            try std.testing.expectError(error.NotReady, Collect.top_up());
        }
        try std.testing.expectEqual(@as(u32, 4), Collect.health().not_ready);
        try std.testing.expectEqual(@as(u32, 0), Collect.health().discarded);
        try std.testing.expectEqual(null, Collect.health().failure);

        Emulator.reset();
        Emulator.preemption = .{ .access = access, .duration_us = 1_000_000 };
        const measured = try Bench.measure(0, 128);
        try std.testing.expectEqual(@as(u32, 0), measured.status);
        try std.testing.expect(!measured.start_missed);
        try expect_rng_exit();
    }
}

test "cc310 trng: the initial XOR needs its own reservation" {
    Emulator.reset();
    Emulator.now_us = 100;
    Emulator.trng_state.stats.buffered = 1;
    Emulator.trng_state.buffer[0] = 0xff;
    var out: [1]u8 = .{0x42};
    try std.testing.expectError(error.Timeout, Collect.xor_fill(&out, @fromBackingInt(155)));
    try std.testing.expectEqual(@as([1]u8, .{0x42}), out);
    try std.testing.expectEqual(@as(u8, 1), Collect.health().buffered);
    try std.testing.expectEqual(@as(usize, 0), Emulator.accesses().len);
    try Collect.xor_fill(&out, @fromBackingInt(157));
    try std.testing.expectEqual(@as([1]u8, .{0xbd}), out);
}

test "cc310 trng: P-256 and HASH brackets use no deadline with or without harvest" {
    const source = Software.basePoint.dbl();
    for ([_]u32{ 0, 1, 2, 4, 8, 16 }) |status| {
        inline for (.{ D, HarvestDriver }) |Device| {
            Emulator.reset();
            Emulator.rtc_jump_us = 2000;
            Emulator.rng_next_status = status;
            var point = to_jacobian(source);
            try Device.p256.normalize_jac(&point);
            try expect_point(source, try from_jacobian(point));

            const peer = Software.basePoint;
            const jac = to_jacobian(peer);
            var result = jac;
            try Device.p256.double_jac(&result, &jac);
            try expect_point(peer.dbl(), try from_jacobian(result));
            result = to_jacobian(peer.dbl());
            const affine = peer.affineCoordinates();
            try Device.p256.add_mixed(&result, &result, &.{ affine.x.toBytes(.big), affine.y.toBytes(.big) });
            try expect_point(peer.dbl().add(peer), try from_jacobian(result));

            var projective: Device.p256.Projective = undefined;
            const base = Device.p256.from_software(peer);
            try Device.p256.double(.dbl, &projective, &base);
            try std.testing.expect(!std.mem.eql(u32, &base[0], &projective[0]));

            const block: [64]u8 = @splat(0x42);
            var software = Sha256.init(.{});
            var state = software.s;
            software.update(&block);
            try Device.hash.block(&state, &block);
            try std.testing.expectEqual(software.s, state);
            try std.testing.expectEqual(@as(usize, 0), Emulator.rtc_reads);
            try std.testing.expect(!Emulator.powered);
        }
    }
}

test "cc310 trng: sweep duration includes the oscillator enable write" {
    const Driver = core.Driver(Emulator, .{ .trng_mode = .harvest, .trng_bench = true });
    Emulator.reset();
    Emulator.register_us = 4;
    Emulator.rng_next_status = 1;
    Emulator.enable_pause_us = 40;
    const result = try Driver.trng.measure(0, 128);
    try std.testing.expectEqual(@as(u32, 1), result.status);
    try std.testing.expect(result.collection_cycles >= 48 * core.cycles_per_us);
}

test "cc310 pka: a stalled opcode resets the engine and permits the next call" {
    Emulator.reset();
    Emulator.pka_stall = true;
    const Short = core.Driver(Emulator, .{ .wait_bound = 4, .opcode_wait_bound = 0 });
    const base = pka.words(7);
    var value: pka.Word = undefined;
    try std.testing.expectError(error.HardwareFault, Short.p256.invert(&value, &base, 0, 32));
    try expect_off();
    var resets: usize = 0;
    for (Emulator.accesses()) |entry| {
        if (entry.reg == .pka_reset) resets += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), resets);
    Emulator.pka_stall = false;
    try D.p256.invert(&value, &base, 0, 32);
}
