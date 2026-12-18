//! S31 PMA encoding: ESP-IDF v6.1.1 riscv/include/riscv/csr.h:52-85.
const std = @import("std");
pub const cfg = 0xBC0;
pub const addr = 0xBD0;
const lock: u32 = 1 << 29;
const pma_none = lock | 1;
const pma_tor = (1 << 30) | pma_none;
const pma_rx = (1 << 4) | (1 << 2);
const pma_rw = (1 << 4) | (1 << 3);
const Region = struct { addr: u32, config: u32 };
// Two independent TOR chains, separated by the null and PSRAM NAPOT rules.
// Entry 8 is a bound, not TOR: entry 7's raw address is 0x147fffff.
pub const layout = [_]Region{
    .{ .addr = 0x5400_0000 >> 2, .config = pma_none },
    .{ .addr = 0xA000_0000 >> 2, .config = pma_tor },
    .{ .addr = 0xA400_0000 >> 2, .config = pma_tor | pma_rx },
    .{ .addr = 0xC000_0000 >> 2, .config = pma_tor },
    .{ .addr = 0xC400_0000 >> 2, .config = pma_tor | pma_rw },
    .{ .addr = 0xFFFF_FFFF >> 2, .config = pma_tor },
    .{ .addr = napot(0, 0x1000_0000), .config = 0xC000_0000 | pma_none },
    .{ .addr = napot(0x5000_0000, 0x0400_0000), .config = 0xC000_0000 | pma_none | pma_rw | pma_rx },
    .{ .addr = 0x2E00_8000 >> 2, .config = pma_none },
    .{ .addr = 0x2F00_0000 >> 2, .config = pma_tor },
    .{ .addr = 0x2F08_0000 >> 2, .config = pma_none },
    .{ .addr = 0x2F80_0000 >> 2, .config = pma_tor },
    .{ .addr = 0x2F85_0000 >> 2, .config = pma_tor | pma_rx },
    .{ .addr = 0x4000_0000 >> 2, .config = pma_tor },
    .{ .addr = 0x4400_0000 >> 2, .config = pma_tor | pma_rx },
    .{ .addr = 0x5000_0000 >> 2, .config = pma_tor },
};

fn napot(base: u32, size: u32) u32 {
    return (base | (size / 2 - 1)) >> 2;
}

// S31 has G = 5 (128 bytes): RISC-V Privileged ISA, PMP address matching.
// PMA uses the same address granule; its A field lives in bits 31:30.
pub inline fn address_readback(value: u32, is_napot: bool) u32 {
    return if (is_napot) value | 0xF else value & ~@as(u32, 0x1F);
}

pub inline fn validate(io: anytype) error{BootLocked}!void {
    inline for (layout, 0..) |region, i| {
        const config = io.read(cfg + i);
        if (config & lock != 0 and
            (i != 7 or config != region.config or io.read(addr + i) != address_readback(region.addr, region.config >> 30 == 3)))
            return error.BootLocked;
    }
}

// The caller validates both PMA and PMP before either bank is changed.
pub inline fn install(io: anytype) void {
    inline for (0..16) |offset| {
        const i = 15 - offset;
        if (io.read(cfg + i) & lock == 0) {
            io.write(cfg + i, 0);
            io.write(addr + i, 0);
        }
    }
    inline for (layout, 0..) |region, i| {
        if (io.read(cfg + i) & lock == 0) {
            io.write(addr + i, region.addr);
            io.write(cfg + i, region.config);
        }
    }
}

pub inline fn verify(io: anytype) error{ReadbackMismatch}!void {
    inline for (layout, 0..) |region, i| {
        if (io.read(cfg + i) != region.config or io.read(addr + i) != address_readback(region.addr, region.config >> 30 == 3))
            return error.ReadbackMismatch;
    }
}

const Model = struct {
    entries: [16]Region = @splat(.{ .addr = 0, .config = 0 }),
    writes: usize = 0,

    fn read(self: *Model, comptime csr: u12) u32 {
        if (csr < addr) return self.entries[csr - cfg].config;
        const entry = self.entries[csr - addr];
        return if (entry.config >> 30 == 3) entry.addr | 0xF else entry.addr & 0xFFFF_FFE0;
    }

    fn write(self: *Model, comptime csr: u12, value: u32) void {
        self.writes += 1;
        const i = if (csr >= addr) csr - addr else csr - cfg;
        if (self.entries[i].config & lock != 0) return;
        if (csr >= addr) self.entries[i].addr = value else self.entries[i].config = value;
    }
};

fn factory_boot() Model {
    var model: Model = .{};
    model.entries = @splat(.{ .addr = 0, .config = 0x08000000 });
    model.entries[7] = .{ .addr = 0x147fffff, .config = 0xe000001d };
    model.entries[12] = .{ .addr = 0x0b800fff, .config = 0xc0000019 };
    model.entries[13] = .{ .addr = 0x0be0ffff, .config = 0xc0000015 };
    model.entries[14] = .{ .addr = 0x0bc0ffff, .config = 0xc000001d };
    model.entries[15] = .{ .addr = 0x13ffffff, .config = 0xc0000015 };
    return model;
}

test "PMA install accepts both bootloaders and verifies identical locked tables" {
    var unlocked = factory_boot();
    unlocked.entries[7].config &= ~lock;
    var factory = factory_boot();
    try validate(&unlocked);
    try validate(&factory);
    install(&unlocked);
    install(&factory);
    try verify(&unlocked);
    try verify(&factory);
    try std.testing.expectEqualDeep(unlocked.entries, factory.entries);
    try std.testing.expectEqualDeep(layout, factory.entries);
}

test "PMA refuses every other boot lock and every changed readable bit of slot 7" {
    for (0..16) |i| {
        if (i == 7) continue;
        var model = factory_boot();
        model.entries[i] = layout[i];
        try std.testing.expectError(error.BootLocked, validate(&model));
        try std.testing.expectEqual(@as(usize, 0), model.writes);
    }
    for (0..32) |bit| {
        const mask = @as(u32, 1) << @intCast(bit);
        var model = factory_boot();
        model.entries[7].addr ^= mask;
        if (bit < 4) try validate(&model) else try std.testing.expectError(error.BootLocked, validate(&model));
        model = factory_boot();
        if (mask == lock) continue;
        model.entries[7].config ^= mask;
        try std.testing.expectError(error.BootLocked, validate(&model));
    }
}

test "every PMA TOR range has its intended raw predecessor bound" {
    const Range = struct { slot: usize, low: u32, high: u32 };
    const ranges = [_]Range{
        .{ .slot = 1, .low = 0x54000000, .high = 0xa0000000 },
        .{ .slot = 2, .low = 0xa0000000, .high = 0xa4000000 },
        .{ .slot = 3, .low = 0xa4000000, .high = 0xc0000000 },
        .{ .slot = 4, .low = 0xc0000000, .high = 0xc4000000 },
        .{ .slot = 5, .low = 0xc4000000, .high = 0xfffffffc },
        .{ .slot = 9, .low = 0x2e008000, .high = 0x2f000000 },
        .{ .slot = 11, .low = 0x2f080000, .high = 0x2f800000 },
        .{ .slot = 12, .low = 0x2f800000, .high = 0x2f850000 },
        .{ .slot = 13, .low = 0x2f850000, .high = 0x40000000 },
        .{ .slot = 14, .low = 0x40000000, .high = 0x44000000 },
        .{ .slot = 15, .low = 0x44000000, .high = 0x50000000 },
    };
    var model = factory_boot();
    try validate(&model);
    install(&model);
    var count: usize = 0;
    for (model.entries) |entry| {
        if (entry.config >> 30 == 1) count += 1;
    }
    try std.testing.expectEqual(ranges.len, count);
    for (ranges) |range| {
        try std.testing.expectEqual(@as(u32, 1), model.entries[range.slot].config >> 30);
        try std.testing.expectEqual(range.low, model.entries[range.slot - 1].addr << 2);
        try std.testing.expectEqual(range.high, model.entries[range.slot].addr << 2);
    }
}

test "PMA readback rejects every changed readable address or configuration bit" {
    for (0..16) |i| {
        for (0..32) |bit| {
            const mask = @as(u32, 1) << @intCast(bit);
            var model: Model = .{ .entries = layout };
            model.entries[i].addr ^= mask;
            const forced_bits: usize = if (layout[i].config >> 30 == 3) 4 else 5;
            if (bit < forced_bits) try verify(&model) else try std.testing.expectError(error.ReadbackMismatch, verify(&model));
            model.entries = layout;
            model.entries[i].config ^= mask;
            try std.testing.expectError(error.ReadbackMismatch, verify(&model));
        }
    }
}

test "PMA install and verify matches the S31 Zero JTAG snapshot" {
    const addresses = [_]u32{
        0x15000000, 0x28000000, 0x29000000, 0x30000000,
        0x31000000, 0x3fffffe0, 0x01ffffff, 0x147fffff,
        0x0b802000, 0x0bc00000, 0x0bc20000, 0x0be00000,
        0x0be14000, 0x10000000, 0x11000000, 0x14000000,
    };
    const configs = [_]u32{
        0x20000001, 0x60000001, 0x60000015, 0x60000001,
        0x60000019, 0x60000001, 0xe0000001, 0xe000001d,
        0x20000001, 0x60000001, 0x20000001, 0x60000001,
        0x60000015, 0x60000001, 0x60000015, 0x60000001,
    };
    var model = factory_boot();
    try validate(&model);
    install(&model);
    try verify(&model);
    inline for (0..16) |i| {
        try std.testing.expectEqual(addresses[i], model.read(addr + i));
        try std.testing.expectEqual(configs[i], model.read(cfg + i));
    }
    // Preserve the IDF write, even though its low bits cannot be read back.
    try std.testing.expectEqual(@as(u32, 0x3fffffff), model.entries[5].addr);
}

test "128-byte address readback forces only the mode-dependent bits" {
    try std.testing.expectEqual(@as(u32, 0x12345660), address_readback(0x1234567f, false));
    try std.testing.expectEqual(@as(u32, 0x1234566f), address_readback(0x12345660, true));
    try std.testing.expectEqual(@as(u32, 0x1234567f), address_readback(0x12345670, true));
}
