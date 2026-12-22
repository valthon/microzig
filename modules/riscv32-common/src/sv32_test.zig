const std = @import("std");
const sv32 = @import("sv32.zig");
const expect = std.testing.expect;
const equals = std.testing.expectEqual;
const expect_error = std.testing.expectError;
const page = sv32.page_size;
const mega = sv32.megapage_size;

const Memory = struct {
    var tables: [4]sv32.Table = undefined;
    var data: [3 * page]u8 = undefined;
    const data_base = 4 * page;

    pub fn physical(ptr: *const anyopaque) u64 {
        return @intFromPtr(ptr) - @intFromPtr(&tables);
    }

    pub fn pointer(addr: u32) [*]u8 {
        return if (addr < data_base)
            @as([*]u8, @ptrCast(&tables)) + addr
        else
            @as([*]u8, &data) + (addr - data_base);
    }
};

const Space = sv32.AddressSpace(Memory);

fn unchanged(snapshot: *const [4]sv32.Table) !void {
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(snapshot), std.mem.asBytes(&Memory.tables));
}

test "encodings and geometry" {
    try equals(4096, @sizeOf(sv32.Table));
    try equals(4096, @alignOf(sv32.Table));
    const satp: sv32.Satp = .{ .mode = .sv32, .asid = 0x155, .ppn = 0x23456 };
    try equals(@as(u32, 0xd5423456), @as(u32, @bitCast(satp)));
    const space = try Space.init(&Memory.tables);
    try equals(@as(u32, 0x80000000), @as(u32, @bitCast(space.satp())));
    try expect_error(error.OutOfTables, Space.init(Memory.tables[0..0]));
}

test "map failures leave root and pool intact" {
    _ = try Space.init(&Memory.tables);
    var space = try Space.init(Memory.tables[0..2]);
    try space.map(mega + page, page, page, .read);
    const snapshot = Memory.tables;
    try expect_error(error.Unaligned, space.map(1, 0, page, .read));
    try unchanged(&snapshot);
    try expect_error(error.Unaligned, space.map(0, 1, page, .read));
    try unchanged(&snapshot);
    try expect_error(error.Unaligned, space.map(0, 0, 1, .read));
    try unchanged(&snapshot);
    try expect_error(error.OutOfRange, space.map(0xfffff000, 0, 2 * page, .read));
    try unchanged(&snapshot);
    try expect_error(error.OutOfRange, space.map(0, 0xfffff000, 2 * page, .read));
    try unchanged(&snapshot);
    try expect_error(error.AlreadyMapped, space.map(mega, mega, mega, .read));
    try unchanged(&snapshot);
    try expect_error(error.AlreadyMapped, space.map(mega, 0, 2 * page, .read));
    try unchanged(&snapshot);
    try expect_error(error.OutOfTables, space.map(0, page, mega + page, .read));
    try unchanged(&snapshot);
}

test "protect and unmap failures leave all table bytes intact" {
    var space = try Space.init(&Memory.tables);
    try space.map(0, 0, mega + page, .read_write);
    const snapshot = Memory.tables;
    inline for (.{ "protect", "unmap" }) |operation| {
        const fn_edit = @field(Space, operation);
        inline for (.{
            .{ error.Unaligned, 0, 1 },
            .{ error.OutOfRange, 0xfffff000, 2 * page },
            .{ error.NotMapped, 0, mega + 2 * page },
            .{ error.SplitsMegapage, page, mega },
        }) |case| {
            const args = .{ &space, case[1], case[2] };
            try expect_error(case[0], @call(.auto, fn_edit, if (comptime std.mem.eql(u8, operation, "protect")) args ++ .{sv32.Permissions.read} else args));
            try unchanged(&snapshot);
        }
    }
}

test "megapages, leaf reuse, and the last page of the 32-bit address range" {
    var space = try Space.init(Memory.tables[0..2]);
    try space.map(0, 0, mega, .read_write);
    try expect(space.tables[0].entries[0].write);
    try equals(@as(u32, mega - 1), space.translate(mega - 1, .store).?);
    try space.protect(0, mega, .execute);
    try equals(null, space.translate(0, .load));
    try space.unmap(0, mega);
    try space.map(mega, page, mega, .read);
    try expect(!space.tables[0].entries[1].read);
    try space.unmap(mega, mega);
    try space.map(0xfffff000, 0xfffff000, page, .read_write);
    try equals(@as(u32, 0xffffffff), space.translate(0xffffffff, .store).?);
    try space.protect(0xfffff000, page, .read);
    try equals(null, space.translate(0xffffffff, .store));
    try space.unmap(0xfffff000, page);
    try expect(!space.tables[0].entries[1023].valid);
    try space.map(page, page, page, .read_write);
    try equals(@as(u32, 0xd7 | (1 << 10)), @as(u32, @bitCast(space.tables[1].entries[1])));
}

test "copies validate the last page before moving bytes" {
    var space = try Space.init(&Memory.tables);
    try space.map(page, Memory.data_base + page, page, .read_write);
    try space.map(2 * page, Memory.data_base, page, .execute);
    @memset(&Memory.data, 0xaa);
    var bytes = [_]u8{ 1, 2, 3, 4 };
    try expect_error(error.Fault, space.copy_from_user(&bytes, 2 * page - 2));
    try equals([4]u8{ 1, 2, 3, 4 }, bytes);
    try expect_error(error.Fault, space.copy_to_user(2 * page - 2, &bytes));
    for (Memory.data) |byte| try equals(@as(u8, 0xaa), byte);

    try space.protect(2 * page, page, .read_write);
    try space.copy_to_user(2 * page - 2, &bytes);
    try equals([2]u8{ 1, 2 }, Memory.data[2 * page - 2 ..][0..2].*);
    try equals([2]u8{ 3, 4 }, Memory.data[0..2].*);
    bytes = @splat(0);
    try space.copy_from_user(&bytes, 2 * page - 2);
    try equals([4]u8{ 1, 2, 3, 4 }, bytes);
    try space.map(0xfffff000, Memory.data_base, page, .read_write);
    try space.copy_to_user(0xffffffff, &.{42});
    try expect_error(error.Fault, space.copy_to_user(0xffffffff, &.{ 0, 0 }));
    try space.copy_from_user(bytes[0..1], 0xffffffff);
    try equals(@as(u8, 42), bytes[0]);
}

// Decode raw bits independently of Entry, the production permission checks
// and the production physical-address calculations.
fn reference(virtual: u32, access: sv32.Access) ?u32 {
    const vpn = [2]u32{ (virtual >> 12) & 1023, virtual >> 22 };
    var table: usize = 0;
    for ([_]usize{ 1, 0 }) |level| {
        const pte: u32 = @bitCast(Memory.tables[table].entries[vpn[level]]);
        const rwx = (pte >> 1) & 7;
        if (pte & 1 == 0 or rwx & 3 == 2) return null;
        const ppn = pte >> 10;
        if (rwx == 0) {
            if (level == 0 or pte & 0xd0 != 0 or ppn >= Memory.tables.len) return null;
            table = ppn;
            continue;
        }
        const required: u32 = switch (access) {
            .load => 0x52,
            .store => 0xd4,
            .fetch => 0x58,
        };
        if (pte & required != required or ppn >> 20 != 0) return null;
        if (level == 0) return (ppn << 12) | (virtual & 0xfff);
        if (ppn & 1023 != 0) return null;
        return (ppn << 12) | (virtual & 0x3fffff);
    }
    return null;
}

test "translate agrees with an independent raw Sv32 walk over random tables" {
    var prng = std.Random.DefaultPrng.init(0x5a32);
    const random = prng.random();
    const space = try Space.init(&Memory.tables);
    for (0..12) |_| {
        for (&Memory.tables, 0..) |*table, level| {
            for (&table.entries) |*entry| {
                const flags = random.int(u10);
                const ppn = random.int(u22);
                const raw: u32 = switch (random.uintLessThan(u8, 4)) {
                    0 => (@as(u32, ppn) << 10) | flags,
                    1 => (@as(u32, ppn) << 10) | (flags & 0xff) | 0xd1,
                    2 => if (level == 0)
                        (@as(u32, ppn & 0xffc00) << 10) | flags | 0xd1
                    else
                        (@as(u32, ppn & 0xfffff) << 10) | (flags & 0xff) | 0xd1,
                    else => (@as(u32, random.uintLessThan(u2, 3) + 1) << 10) | 1,
                };
                entry.* = @bitCast(raw);
            }
        }
        for (0..8192) |_| {
            const virtual = random.int(u32);
            inline for (std.meta.tags(sv32.Access)) |access| {
                try equals(reference(virtual, access), space.translate(virtual, access));
            }
        }
    }
}

test "identity reaches physical address zero" {
    try equals(@as(usize, 0), @intFromPtr(sv32.Identity.pointer(0)));
    const IdentitySpace = sv32.AddressSpace(sv32.Identity);
    _ = &IdentitySpace.copy_from_user;
    _ = &IdentitySpace.copy_to_user;
}
