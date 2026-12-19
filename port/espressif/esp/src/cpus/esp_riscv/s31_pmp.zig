//! S31 PMP layout and installation, shared by startup and host tests.
const std = @import("std");
const address_readback = @import("s31_pma.zig").address_readback;
const Region = struct { addr: u32, config: u32 };
fn napot(base: u32, size: u32) u32 {
    return (base | (size / 2 - 1)) >> 2;
}

pub const cfg = 0x3A0;
pub const addr = 0x3B0;
const lock = 0x80;
const r = 1;
const rw = 3;
const rx = 5;
const rwx = 7;

fn tor(end: u32, permissions: u8) Region {
    return .{ .addr = end >> 2, .config = lock | 8 | permissions };
}

fn bound(end: u32) Region {
    return .{ .addr = end >> 2, .config = lock };
}

pub inline fn layout(drom: u32, iram_text_end: u32, flash_text_page: u32) [16]Region {
    const split_rom = drom > 0x2F80_0000 and drom < 0x2F85_0000 and drom % 128 == 0;
    const unused: Region = .{ .addr = 0, .config = 0 };
    return [16]Region{
        tor(0x2000_0000, rwx),
        tor(0x2E00_0000, rw),
        bound(if (split_rom) drom else 0x2F80_0000),
        tor(0x2F85_0000, if (split_rom) r else rx),
        bound(0x2F00_0000),
        tor(iram_text_end, rx),
        tor(0x2F08_0000, rw),
        bound(0x4000_0000),
        tor(flash_text_page, r),
        tor(0x4400_0000, rx),
        .{ .addr = napot(0x5000_0000, 0x0400_0000), .config = lock | 24 | rw },
        unused,
        bound(0x2E00_0000),
        tor(0x2E00_8000, rw),
        unused,
        unused,
    };
}

pub inline fn validate(io: anytype) error{BootLocked}!void {
    inline for (0..4) |i| {
        if (io.read(cfg + i) & 0x8080_8080 != 0) return error.BootLocked;
    }
}

pub inline fn install(io: anytype, regions: [16]Region) void {
    inline for (0..4) |i| io.write(cfg + i, 0);
    inline for (regions, 0..) |region, i| io.write(addr + i, region.addr);
    inline for (0..4) |i| {
        var config: u32 = 0;
        inline for (0..4) |j| config |= regions[i * 4 + j].config << (j * 8);
        io.write(cfg + i, config);
    }
}

pub inline fn verify(io: anytype, regions: [16]Region) error{ ConfigurationMismatch, AddressMismatch }!void {
    inline for (0..4) |i| {
        var config: u32 = 0;
        inline for (0..4) |j| config |= regions[i * 4 + j].config << (j * 8);
        if (io.read(cfg + i) != config) return error.ConfigurationMismatch;
    }
    inline for (regions, 0..) |region, i| {
        if (io.read(addr + i) != address_readback(region.addr, region.config & 0x18 == 0x18))
            return error.AddressMismatch;
    }
}

const Model = struct {
    configs: [4]u32 = @splat(0),
    addresses: [16]u32 = @splat(0),

    fn config(self: *Model, i: usize) u8 {
        return @truncate(self.configs[i / 4] >> @as(u5, @intCast((i % 4) * 8)));
    }

    fn read(self: *Model, comptime csr: u12) u32 {
        if (csr < addr) return self.configs[csr - cfg];
        const i = csr - addr;
        return if (self.config(i) & 0x18 == 0x18)
            self.addresses[i] | 0xF
        else
            self.addresses[i] & 0xFFFF_FFE0;
    }

    fn write(self: *Model, comptime csr: u12, value: u32) void {
        if (csr >= addr) {
            const i = csr - addr;
            if (self.config(i) & lock != 0) return;
            if (i < 15 and self.config(i + 1) & 0x98 == 0x88) return;
            self.addresses[i] = value;
        } else {
            const i = csr - cfg;
            for (0..4) |j| {
                const shift: u5 = @intCast(j * 8);
                if (self.config(i * 4 + j) & lock != 0) continue;
                const mask = @as(u32, 0xFF) << shift;
                self.configs[i] = (self.configs[i] & ~mask) | (value & mask);
            }
        }
    }
};

test "PMP install and verify matches the S31 Zero JTAG snapshot" {
    // r17 linker boundaries and ROM split, frozen independently of layout().
    const regions = layout(0x2f848000, 0x2f002300, 0x40010000);
    const configs = [_]u32{ 0x89808b8f, 0x808b8d80, 0x009b8d89, 0x00008b80 };
    const addresses = [_]u32{
        0x08000000, 0x0b800000, 0x0be12000, 0x0be14000,
        0x0bc00000, 0x0bc008c0, 0x0bc20000, 0x10000000,
        0x10004000, 0x11000000, 0x147fffff, 0,
        0x0b800000, 0x0b802000, 0,          0,
    };
    var model: Model = .{};
    try validate(&model);
    install(&model, regions);
    try verify(&model, regions);
    inline for (0..4) |i| try std.testing.expectEqual(configs[i], model.read(cfg + i));
    inline for (0..16) |i| try std.testing.expectEqual(addresses[i], model.read(addr + i));
}

test "PMP verification masks granule bits but rejects every readable bit change" {
    @setEvalBranchQuota(10_000);
    var regions = layout(0, 0x2f00237f, 0x40010000);
    // Exercise a NAPOT write whose forced-one bits were written as zero.
    regions[10].addr &= ~@as(u32, 0xF);
    var installed: Model = .{};
    install(&installed, regions);
    try verify(&installed, regions);
    try std.testing.expectEqual(@as(u32, 0x0bc008df), installed.addresses[5]);
    inline for (0..16) |i| {
        for (0..32) |bit| {
            var model = installed;
            model.addresses[i] ^= @as(u32, 1) << @intCast(bit);
            const forced_bits: usize = if (regions[i].config & 0x18 == 0x18) 4 else 5;
            if (bit < forced_bits) try verify(&model, regions) else try std.testing.expectError(error.AddressMismatch, verify(&model, regions));
        }
    }
    for (0..4) |i| {
        for (0..32) |bit| {
            var model = installed;
            model.configs[i] ^= @as(u32, 1) << @intCast(bit);
            try std.testing.expectError(error.ConfigurationMismatch, verify(&model, regions));
        }
    }
}

test "PMP model preserves stored bit 4 across OFF TOR and NAPOT reads" {
    var model: Model = .{};
    model.write(addr, 0x12345670);
    try std.testing.expectEqual(@as(u32, 0x12345660), model.read(addr));
    model.write(cfg, 8);
    try std.testing.expectEqual(@as(u32, 0x12345660), model.read(addr));
    model.write(cfg, 24);
    try std.testing.expectEqual(@as(u32, 0x1234567f), model.read(addr));
    model.write(addr, 0x12345660);
    try std.testing.expectEqual(@as(u32, 0x1234566f), model.read(addr));
}
