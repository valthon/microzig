//! Queue of 16-bit PCM samples between one producer, usually the foreground, and one consumer,
//! usually the interrupt that refills an output's buffer.
//!
//! Every index and counter has one writer, so atomic loads and stores are enough, and the queue
//! works on cores without atomic read-modify-write instructions, such as Cortex-M0+.
const std = @import("std");
const builtin = @import("builtin");

/// `capacity` is the number of samples the queue holds, a power of two.
pub fn SampleQueue(comptime capacity: u32) type {
    if (!std.math.isPowerOfTwo(capacity) or capacity > 1 << 31)
        @compileError("the capacity of a sample queue must be a power of two that is at most 2^31");

    return struct {
        const Self = @This();

        samples: [capacity]i16,
        /// Samples ever written and ever taken. They wrap; only their difference counts.
        head: u32,
        tail: u32,
        underruns: u32,
        /// The last value given to the consumer, where a fade starts.
        last: i16,

        pub const empty: Self = .{
            .samples = @splat(0),
            .head = 0,
            .tail = 0,
            .underruns = 0,
            .last = 0,
        };

        /// Producer: queue as many samples as fit and return how many that was.
        pub fn write(queue: *Self, samples: []const i16) usize {
            const count = @min(samples.len, queue.free());
            queue.copy_in(samples[0..count]);
            queue.publish(count);
            return count;
        }

        /// Consumer: fill `out` and return how many of its samples came from the queue. When the
        /// queue runs dry the rest fades from the last value to zero, over several calls if `out`
        /// is short, and the call counts as one underrun.
        pub fn take(queue: *Self, out: []i16) usize {
            const count = @min(out.len, queue.len());
            queue.copy_out(out[0..count]);
            queue.release(count);
            if (count > 0) queue.last = out[count - 1];
            if (count < out.len) {
                for (out[count..]) |*sample| {
                    queue.last = faded(queue.last);
                    sample.* = queue.last;
                }
                store(&queue.underruns, queue.underruns +% 1);
            }
            return count;
        }

        /// Consumer: drop everything that is queued. The next fade starts from zero.
        pub fn discard(queue: *Self) void {
            queue.release(queue.len());
            queue.last = 0;
        }

        /// Samples queued now. Either side may ask.
        pub fn len(queue: *const Self) usize {
            return load(&queue.head) -% load(&queue.tail);
        }

        /// Calls of `take` that found too few samples. Either side may ask. It wraps.
        pub fn underrun_count(queue: *const Self) u32 {
            return load(&queue.underruns);
        }

        fn free(queue: *const Self) usize {
            return capacity - queue.len();
        }

        fn copy_in(queue: *Self, samples: []const i16) void {
            for (samples, 0..) |sample, i|
                queue.samples[index(queue.head, i)] = sample;
        }

        fn publish(queue: *Self, count: usize) void {
            store(&queue.head, queue.head +% @as(u32, @intCast(count)));
        }

        fn copy_out(queue: *const Self, out: []i16) void {
            for (out, 0..) |*sample, i|
                sample.* = queue.samples[index(queue.tail, i)];
        }

        fn release(queue: *Self, count: usize) void {
            store(&queue.tail, queue.tail +% @as(u32, @intCast(count)));
        }

        fn index(start: u32, offset: usize) usize {
            return (start +% @as(u32, @intCast(offset))) & (capacity - 1);
        }
    };
}

/// Cores without atomic instructions: LLVM turns atomic accesses into library calls there, which
/// only some ports provide. An aligned word access is atomic on them all the same, and a barrier
/// keeps the order.
const barrier: enum {
    /// The compiler emits atomic loads and stores inline.
    compiler,
    /// ARMv6-M: Cortex-M0, M0+ and M1 (ARMv6-M Architecture Reference Manual, "Single-copy
    /// atomicity").
    dmb,
    /// RISC-V without the A extension (RISC-V Unprivileged ISA, "RVWMO Memory Consistency Model"
    /// and "Memory Ordering Instructions").
    fence,
} = if (implements_armv6m(builtin.target.cpu)) .dmb else if (is_riscv_without_atomics(builtin.target.cpu)) .fence else .compiler;

fn implements_armv6m(cpu: std.Target.Cpu) bool {
    // ARMv7 and ARMv8-M carry the ARMv6-M feature too, and with it the ARMv8-M Baseline one.
    return cpu.has(.arm, .has_v6m) and !cpu.has(.arm, .has_v8m);
}

fn is_riscv_without_atomics(cpu: std.Target.Cpu) bool {
    return cpu.arch.isRiscv() and !cpu.hasAny(.riscv, &.{ .a, .zalrsc, .forced_atomics });
}

/// Read a word the other side writes. What it wrote before that word is visible afterwards.
fn load(word: *const u32) u32 {
    if (barrier == .compiler) return @atomicLoad(u32, word, .acquire);
    const value = @as(*const volatile u32, word).*;
    if (barrier == .dmb)
        asm volatile ("dmb" ::: .{ .memory = true })
    else
        asm volatile ("fence r, rw" ::: .{ .memory = true });
    return value;
}

/// Write a word for the other side to read, after everything that was written before it.
fn store(word: *u32, value: u32) void {
    if (barrier == .compiler) return @atomicStore(u32, word, value, .release);
    if (barrier == .dmb)
        asm volatile ("dmb" ::: .{ .memory = true })
    else
        asm volatile ("fence rw, w" ::: .{ .memory = true });
    @as(*volatile u32, word).* = value;
}

/// One step toward zero: a sixteenth of the value and at least 1, so that it ends exactly there.
fn faded(value: i16) i16 {
    return value - @divTrunc(value, 16) - std.math.sign(value);
}

const testing = std.testing;

test "only ARMv6-M cores get the explicit barriers" {
    const arm = std.Target.arm.cpu;
    for ([_]*const std.Target.Cpu.Model{ &arm.cortex_m0, &arm.cortex_m0plus, &arm.cortex_m1, &arm.sc000 }) |model|
        try testing.expect(implements_armv6m(model.toCpu(.thumb)));
    // ARMv4T to ARMv6 have no dmb instruction. On the later architectures the compiler emits
    // atomic loads and stores inline.
    for ([_]*const std.Target.Cpu.Model{
        &arm.arm7tdmi,  &arm.arm926ej_s, &arm.arm1176jzf_s, &arm.cortex_m3,
        &arm.cortex_m4, &arm.cortex_m7,  &arm.cortex_m23,   &arm.cortex_m33,
        &arm.cortex_a7, &arm.cortex_r5,
    }) |model| {
        errdefer std.debug.print("{s}\n", .{model.name});
        try testing.expect(!implements_armv6m(model.toCpu(.thumb)));
    }
    try testing.expect(!implements_armv6m(std.Target.x86.cpu.x86_64.toCpu(.x86_64)));
}

test "only RISC-V cores without atomic instructions get the explicit fences" {
    const riscv = std.Target.riscv;
    const base: std.Target.Cpu.Feature.Set = riscv.featureSet(&.{ .@"32bit", .c });
    for ([_]std.Target.riscv.Feature{ .e, .i, .m }) |feature| {
        var features = base;
        features.addFeature(@backingInt(feature));
        const cpu: std.Target.Cpu = .{ .arch = .riscv32, .model = &riscv.cpu.generic_rv32, .features = features };
        try testing.expect(is_riscv_without_atomics(cpu));
    }
    for ([_]std.Target.riscv.Feature{ .a, .zalrsc, .forced_atomics }) |feature| {
        var features = base;
        features.addFeature(@backingInt(feature));
        const cpu: std.Target.Cpu = .{ .arch = .riscv32, .model = &riscv.cpu.generic_rv32, .features = features };
        try testing.expect(!is_riscv_without_atomics(cpu));
    }
    try testing.expect(!is_riscv_without_atomics(std.Target.arm.cpu.cortex_m0.toCpu(.thumb)));
}

test "samples come out in order and every slot is usable" {
    var queue: SampleQueue(4) = .empty;
    try testing.expectEqual(4, queue.write(&.{ 1, 2, 3, 4, 5 }));
    try testing.expectEqual(0, queue.write(&.{5}));
    try testing.expectEqual(4, queue.len());

    var out: [3]i16 = undefined;
    try testing.expectEqual(3, queue.take(&out));
    try testing.expectEqualSlices(i16, &.{ 1, 2, 3 }, &out);
    try testing.expectEqual(2, queue.write(&.{ 5, 6 }));
    try testing.expectEqual(3, queue.take(&out));
    try testing.expectEqualSlices(i16, &.{ 4, 5, 6 }, &out);
    try testing.expectEqual(0, queue.underrun_count());
}

test "the counters wrap without losing a sample" {
    var queue: SampleQueue(8) = .empty;
    queue.head = std.math.maxInt(u32) - 2;
    queue.tail = queue.head;
    var next: i16 = 0;
    var expected: i16 = 0;
    for (0..5) |_| {
        var in: [6]i16 = undefined;
        for (&in) |*sample| {
            sample.* = next;
            next += 1;
        }
        try testing.expectEqual(6, queue.write(&in));
        var out: [6]i16 = undefined;
        try testing.expectEqual(6, queue.take(&out));
        for (out) |sample| {
            try testing.expectEqual(expected, sample);
            expected += 1;
        }
    }
}

test "every interleaving of one write and one take keeps the order" {
    const Queue = SampleQueue(4);
    // Each bit set of three out of six steps is one interleaving: a set bit is a producer step.
    for (0..64) |order| {
        if (@popCount(order) != 3) continue;
        for (0..5) |fill| for ([_]u32{ 0, 1, 3, std.math.maxInt(u32) - 1 }) |origin| {
            var queue: Queue = .empty;
            queue.head = origin;
            queue.tail = origin;
            var written: [8]i16 = .{ 10, 11, 12, 13, 14, 15, 16, 17 };
            try testing.expectEqual(fill, queue.write(written[0..fill]));

            var out: [3]i16 = @splat(-1);
            var room: usize = 0;
            var ready: usize = 0;
            var producer_step: u8 = 0;
            var consumer_step: u8 = 0;
            for (0..6) |bit| {
                if (order >> @intCast(bit) & 1 == 1) {
                    switch (producer_step) {
                        0 => room = @min(3, queue.free()),
                        1 => queue.copy_in(written[fill..][0..room]),
                        else => queue.publish(room),
                    }
                    producer_step += 1;
                } else {
                    switch (consumer_step) {
                        0 => ready = @min(out.len, queue.len()),
                        1 => queue.copy_out(out[0..ready]),
                        else => queue.release(ready),
                    }
                    consumer_step += 1;
                }
            }

            try testing.expect(ready >= @min(fill, out.len));
            try testing.expect(room >= @min(3, 4 - fill));
            try testing.expectEqualSlices(i16, written[0..ready], out[0..ready]);
            var rest: [4]i16 = undefined;
            const left = fill + room - ready;
            try testing.expectEqual(left, queue.len());
            try testing.expectEqual(left, queue.take(rest[0..left]));
            try testing.expectEqualSlices(i16, written[ready..][0..left], rest[0..left]);
        };
    }
}

test "a dry queue fades to zero over several calls and counts each" {
    var queue: SampleQueue(4) = .empty;
    try testing.expectEqual(2, queue.write(&.{ 5, -32768 }));
    var previous: i16 = -32768;
    var out: [4]i16 = undefined;
    try testing.expectEqual(2, queue.take(&out));
    try testing.expectEqualSlices(i16, &.{ 5, -32768 }, out[0..2]);
    var faded_samples: []const i16 = out[2..];
    var calls: u32 = 1;
    while (previous != 0) {
        for (faded_samples) |sample| {
            try testing.expect(sample > previous or (previous == 0 and sample == 0));
            previous = sample;
        }
        try testing.expect(calls < 100);
        try testing.expectEqual(calls, queue.underrun_count());
        try testing.expectEqual(0, queue.take(&out));
        faded_samples = &out;
        calls += 1;
    }
    try testing.expectEqualSlices(i16, &.{ 0, 0, 0, 0 }, &out);
}

test "a fade always ends at zero without crossing it" {
    for ([_]i16{ 32767, 17, 16, 1, 0, -1, -16, -17, -32768 }) |start| {
        var value = start;
        var steps: usize = 0;
        while (value != 0) : (steps += 1) {
            const next = faded(value);
            try testing.expect(@abs(next) < @abs(value));
            try testing.expect(next == 0 or std.math.sign(next) == std.math.sign(value));
            value = next;
        }
        try testing.expect(steps < 200);
        try testing.expectEqual(0, faded(value));
    }
}

test "discard empties the queue and silences the fade" {
    var queue: SampleQueue(4) = .empty;
    _ = queue.write(&.{ 1000, 2000, 3000 });
    var out: [2]i16 = undefined;
    _ = queue.take(&out);
    queue.discard();
    try testing.expectEqual(0, queue.len());
    try testing.expectEqual(0, queue.take(&out));
    try testing.expectEqualSlices(i16, &.{ 0, 0 }, &out);
    try testing.expectEqual(4, queue.write(&.{ 1, 2, 3, 4 }));
}
