const std = @import("std");
const microzig = @import("microzig");
const regs = microzig.chip.peripherals.CACHE;
const Family = @import("p4_revision.zig").Family;
const family = @import("p4_revision.zig").family;

pub const line_size = 64;
const alias_offset = 0x4000_0000;

const Range = struct {
    addr: u32,
    size: u28,

    fn checked(revision: Family, addr: usize, size: usize) error{ Unaligned, OutsideRam }!Range {
        if ((addr | size) & (line_size - 1) != 0) return error.Unaligned;
        if (!in_app_ram(revision, addr, size)) return error.OutsideRam;
        return .{ .addr = @intCast(addr), .size = @intCast(size) };
    }
};

pub fn in_app_ram(revision: Family, addr: usize, size: usize) bool {
    const end = std.math.add(usize, addr, size) catch return false;
    return switch (revision) {
        .v3 => addr >= 0x4ff2_0000 and end <= 0x4ffa_dfc0,
        .v1 => (addr >= 0x4ff0_0000 and end <= 0x4ff2_bbd0) or
            (addr >= 0x4ff4_0000 and end <= 0x4ffa_0000),
    };
}

// One-hot register encodings, IDF v6.1.1 P4 cache_reg.h.
fn l2_size_kib(raw: u32) ?u32 {
    return switch (raw) {
        1 << 9 => 128,
        1 << 10 => 256,
        1 << 11 => 512,
        else => null,
    };
}

fn check_l2_size(raw: u32) error{L2Layout}!void {
    if (l2_size_kib(raw) != 128) return error.L2Layout;
}

pub fn init() void {
    check_l2_size(regs.L2_CACHE_CACHESIZE_CONF.raw) catch
        @panic("P4 startup did not set the 128 KiB L2 cache layout");
    if (regs.L1_DCACHE_BLOCKSIZE_CONF.read().L1_DCACHE_BLOCKSIZE_64 == 0 or
        regs.L1_BYPASS_CACHE_CONF.read().BYPASS_L1_DCACHE_EN != 0)
        @panic("P4 bootloader did not enable 64-byte L1 D-cache lines");
}

pub fn uncached_alias(range: []u8) []volatile u8 {
    if (range.len == 0) return range;
    const addr = @intFromPtr(range.ptr);
    if (!in_app_ram(family, addr, range.len)) @panic("P4 cache alias requires application RAM");
    const bytes: [*]volatile u8 = @ptrFromInt(addr + alias_offset);
    return bytes[0..range.len];
}

pub fn writeback(range: []const u8) void {
    sync(range, .writeback);
}

pub fn invalidate(range: []const u8) void {
    sync(range, .invalidate);
}

pub fn writeback_invalidate(range: []const u8) void {
    sync(range, .writeback_invalidate);
}

const Op = enum { invalidate, writeback, writeback_invalidate };

fn checked_range(range: []const u8) Range {
    return Range.checked(family, @intFromPtr(range.ptr), range.len) catch
        @panic("P4 cache range must cover whole application RAM cache lines");
}

// ESP-IDF v6.1.1 esp_rom_cache_writeback_esp32p4_esp32s31.c and TRM §9.3.3.2.
fn sync(range: []const u8, op: Op) void {
    if (range.len == 0) return;
    const valid = checked_range(range);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });

    regs.SYNC_MAP.write(.{ .SYNC_MAP = 1 << 4 }); // CACHE_MAP_L1_DCACHE
    regs.SYNC_ADDR.write(.{ .SYNC_ADDR = valid.addr });
    regs.SYNC_SIZE.write(.{ .SYNC_SIZE = valid.size });
    const command: @TypeOf(regs.SYNC_CTRL.read()) = switch (op) {
        .invalidate => .{ .INVALIDATE_ENA = 1, .CLEAN_ENA = 0, .WRITEBACK_ENA = 0, .WRITEBACK_INVALIDATE_ENA = 0, .SYNC_DONE = 0, .SYNC_RGID = 0 },
        .writeback => .{ .INVALIDATE_ENA = 0, .CLEAN_ENA = 0, .WRITEBACK_ENA = 1, .WRITEBACK_INVALIDATE_ENA = 0, .SYNC_DONE = 0, .SYNC_RGID = 0 },
        .writeback_invalidate => .{ .INVALIDATE_ENA = 0, .CLEAN_ENA = 0, .WRITEBACK_ENA = 0, .WRITEBACK_INVALIDATE_ENA = 1, .SYNC_DONE = 0, .SYNC_RGID = 0 },
    };
    for (0..@as(usize, if (op == .invalidate) 1 else 2)) |_| {
        regs.SYNC_CTRL.write(command);
        wait_done();
    }
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

fn wait_done() void {
    for (0..1_000_000) |_| {
        if (regs.SYNC_CTRL.read().SYNC_DONE != 0) return;
    }
    @panic("P4 L1 cache sync timed out");
}

test "P4 cache range validation preserves whole lines and rejects holes" {
    try std.testing.expectEqual(Range{ .addr = 0x4ff2_0000, .size = 128 }, try Range.checked(.v3, 0x4ff2_0000, 128));
    try std.testing.expectError(error.Unaligned, Range.checked(.v3, 0x4ff2_0001, 64));
    try std.testing.expectError(error.Unaligned, Range.checked(.v3, 0x4ff2_0000, 63));
    try std.testing.expectError(error.OutsideRam, Range.checked(.v1, 0x4ff2_bb80, 128));
    try std.testing.expectError(error.OutsideRam, Range.checked(.v1, 0x4ff3_0000, 64));
    try std.testing.expectError(error.OutsideRam, Range.checked(.v3, 0x8ff2_0000, 64));
    _ = try Range.checked(.v1, 0x4ff4_0000, 64);
    try std.testing.expect(in_app_ram(.v3, 0x4ff2_0004, 16)); // sub-line DMA descriptor
    try std.testing.expect(!in_app_ram(.v3, std.math.maxInt(usize) - 31, 64));
}

test "P4 L2 ROM encoding and post-set register check" {
    try std.testing.expectEqual(@as(?u32, 128), l2_size_kib(0x200));
    try std.testing.expectEqual(@as(?u32, 256), l2_size_kib(0x400));
    try std.testing.expectEqual(@as(?u32, 512), l2_size_kib(0x800));
    try std.testing.expectEqual(@as(?u32, null), l2_size_kib(0x600));
    try check_l2_size(0x200);
    for ([_]u32{ 0, 1 << 10, 1 << 11, (1 << 9) | (1 << 10), 128 * 1024 }) |raw|
        try std.testing.expectError(error.L2Layout, check_l2_size(raw));
}
