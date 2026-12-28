//! Descriptor encoding and channel choice of the DMA controller. Pure, so the host tests it.
//! "DS" is DS40001882L.
const std = @import("std");

pub const channel_count = 12;

pub const ring_count = 2;
/// Two for each ring. The lowest ones, since only these have event inputs and outputs (DS 20.8.19).
pub const ring_channel_count = 2 * ring_count;

/// The driver's own. The lowest one that no ring needs, since the lowest number goes first in a level (DS 20.6.2.4).
pub const own_channel = ring_channel_count;
/// The channels above, for transfers of one block.
pub const claimable_count = channel_count - 1 - own_channel;

/// The unit of one bus access. Its bytes move together.
pub const Beat = enum(u2) {
    byte,
    half_word,
    word,

    pub fn bytes(beat: Beat) usize {
        return @as(usize, 1) << @backingInt(beat);
    }
};

/// One end of a transfer.
pub const Address = union(enum) {
    /// The same address for every beat, as for a peripheral's data register.
    fixed: usize,
    /// The address of the first beat. Every beat moves on by its own size.
    increment: usize,

    fn is_aligned(address: Address, beat: Beat) bool {
        return switch (address) {
            inline else => |start| start % beat.bytes() == 0,
        };
    }

    /// DS 20.6.2.7. An incrementing address is given as the end of the block.
    fn encode(address: Address, beat: Beat, count: u16) u32 {
        return @intCast(switch (address) {
            .fixed => |start| start,
            .increment => |start| start + count * beat.bytes(),
        });
    }
};

/// A transfer descriptor in SRAM, DS 20.10.
pub const Descriptor = extern struct {
    control: Control,
    count: u16,
    source: u32,
    destination: u32,
    /// 0 ends the transfer after this block.
    next: u32,

    pub const Control = packed struct(u16) {
        valid: bool,
        /// 1 gives an event at the end of the block.
        event_output: u2 = 0,
        /// 1 sets the completion flag at the end of the block. Without it none is set (DS 20.8.22).
        block_action: u2 = 1,
        reserved: u3 = 0,
        beat: Beat,
        source_increment: bool,
        destination_increment: bool,
        step_select: u1 = 0,
        step_size: u3 = 0,
    };

    pub const invalid = std.mem.zeroes(Descriptor);
};

pub fn encode(source: Address, destination: Address, beat: Beat, count: usize) error{InvalidLength}!Descriptor {
    // DS 20.10.2. `BTCNT` has 16 bits.
    if (count == 0 or count > std.math.maxInt(u16)) return error.InvalidLength;
    if (!source.is_aligned(beat) or !destination.is_aligned(beat))
        @panic("DMA address is not aligned to the beat size");
    const beats: u16 = @intCast(count);
    return .{
        .control = .{
            .valid = true,
            .beat = beat,
            .source_increment = source == .increment,
            .destination_increment = destination == .increment,
        },
        .count = beats,
        .source = source.encode(beat, beats),
        .destination = destination.encode(beat, beats),
        .next = 0,
    };
}

pub const Phase = enum { free, idle, running, stuck };

/// A free channel for one-block transfers, the highest first.
pub fn choose_channel(phases: *const [channel_count]Phase) ?u4 {
    var channel: u4 = channel_count;
    while (channel > own_channel + 1) {
        channel -= 1;
        if (phases[channel] == .free) return channel;
    }
    return null;
}

/// The DMAC channel for a half of a ring.
pub fn ring_channel(ring: u1, half: u1) u2 {
    return @as(u2, ring) * 2 + half;
}

/// The lowest free one. Both channels of a ring have the same phase.
pub fn choose_ring(phases: *const [channel_count]Phase) ?u1 {
    for (0..ring_count) |ring| {
        if (phases[ring_channel(@intCast(ring), 0)] == .free) return @intCast(ring);
    }
    return null;
}

fn encode_words(source: Address, destination: Address, beat: Beat, count: usize) ![4]u32 {
    const descriptor = try encode(source, destination, beat, count);
    return @as(*align(4) const [4]u32, @ptrCast(&descriptor)).*;
}

test "descriptor words and end addresses for every beat size and increment" {
    const testing = std.testing;
    const Case = struct { Beat, u16, u32 };
    // BLOCKACT INT and VALID are 0x0009, BEATSIZE is at bit 8, SRCINC at 10 and DSTINC at 11 (DS 20.10.1).
    for ([_]Case{ .{ .byte, 0x0009, 7 }, .{ .half_word, 0x0109, 14 }, .{ .word, 0x0209, 28 } }) |case| {
        const beat, const control, const length = case;
        const start = 0x2000_0100;
        const register = 0x4200_1428;
        const fixed_fixed: [4]u32 = try encode_words(.{ .fixed = register }, .{ .fixed = register }, beat, 7);
        try testing.expectEqual([4]u32{ 7 << 16 | @as(u32, control), register, register, 0 }, fixed_fixed);
        const to_register: [4]u32 = try encode_words(.{ .increment = start }, .{ .fixed = register }, beat, 7);
        try testing.expectEqual([4]u32{ 7 << 16 | @as(u32, control) | 0x400, start + length, register, 0 }, to_register);
        const from_register: [4]u32 = try encode_words(.{ .fixed = register }, .{ .increment = start }, beat, 7);
        try testing.expectEqual([4]u32{ 7 << 16 | @as(u32, control) | 0x800, register, start + length, 0 }, from_register);
        const memory: [4]u32 = try encode_words(.{ .increment = start }, .{ .increment = start + 64 }, beat, 7);
        try testing.expectEqual([4]u32{ 7 << 16 | @as(u32, control) | 0xc00, start + length, start + 64 + length, 0 }, memory);
    }
}

test "block length limits" {
    const testing = std.testing;
    const from: Address = .{ .increment = 0x2000_0000 };
    const to: Address = .{ .fixed = 0x4200_0828 };
    try testing.expectError(error.InvalidLength, encode(from, to, .word, 0));
    try testing.expectError(error.InvalidLength, encode(from, to, .word, 65536));
    try testing.expectEqual(0x2000_0004, (try encode(from, to, .word, 1)).source);
    const longest = try encode(from, to, .word, 65535);
    try testing.expectEqual(0x2003_fffc, longest.source);
    try testing.expectEqual(65535, longest.count);
}

test "the highest free channel is chosen" {
    const expect = std.testing.expectEqual;
    var phases: [channel_count]Phase = @splat(.free);
    try expect(11, choose_channel(&phases));
    phases[11] = .stuck;
    try expect(10, choose_channel(&phases));
    phases = @splat(.idle);
    try expect(null, choose_channel(&phases));
    phases[own_channel] = .free;
    try expect(null, choose_channel(&phases));
    phases[own_channel + 1] = .free;
    try expect(own_channel + 1, choose_channel(&phases));
}

test "one-block transfers and rings never share a channel" {
    const expect = std.testing.expectEqual;
    var phases: [channel_count]Phase = @splat(.free);
    try expect(0, choose_ring(&phases));
    phases[0..2].* = @splat(.idle);
    try expect(1, choose_ring(&phases));
    phases[2..4].* = @splat(.running);
    try expect(null, choose_ring(&phases));
    phases = @splat(.idle);
    phases[0..ring_channel_count].* = @splat(.free);
    try expect(null, choose_channel(&phases));
}
