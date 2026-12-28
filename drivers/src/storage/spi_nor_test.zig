const std = @import("std");
const mdf = @import("../root.zig");
const DatagramDevice = mdf.base.DatagramDevice;
const ClockDevice = mdf.base.ClockDevice;
const SPI_NOR = @import("spi_nor.zig").SPI_NOR;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;
const expect_error = std.testing.expectError;

/// A chip as the data sheets describe it. Each byte on the bus takes 1 us, and each selection 50 us, so that waits take
/// few steps.
const Chip = struct {
    const size = 0x10000;
    const Change = struct { command: u8, address: u24, length: usize };

    clock: ClockDevice.TestDevice = .{},
    data: [size]u8 = @splat(0xff),
    identity: [3]u8 = .{ 0xc8, 0x40, 0x10 },
    /// What the bus reads without a chip.
    absent: ?u8 = null,
    /// The status bits that the driver has no use for.
    other_status: u8 = 0,
    write_enabled: bool = false,
    busy_until: u64 = 0,
    ignores_writes_until: u64 = 0,
    /// After power-up.
    selectable_from: u64 = 0,
    protected: bool = false,
    program_us: u64 = 600,
    erase_us: u64 = 45_000,

    asleep: bool = false,
    selected: bool = false,
    ignored: bool = false,
    sent: [4 + 2 * SPI_NOR.page_size]u8 = undefined,
    sent_length: usize = 0,
    read_length: usize = 0,
    changes: [64]Change = undefined,
    change_count: usize = 0,
    /// Something that no chip accepts.
    misuse: ?[]const u8 = null,
    /// Fails the transfer with this number, counted from 1.
    failing_transfer: usize = 0,
    failing_after_transfer: usize = 0,
    transfers: usize = 0,
    connections: usize = 0,
    /// Holds the caller up once, after a status that says busy.
    hold_up: bool = false,

    fn driver(chip: *Chip) SPI_NOR.InitError!SPI_NOR {
        return .init(chip.device(), chip.clock.clock_device());
    }

    fn device(chip: *Chip) DatagramDevice {
        return .{ .ptr = chip, .vtable = &.{
            .connect_fn = connect,
            .disconnect_fn = disconnect,
            .writev_fn = writev,
            .readv_fn = null,
            .writev_then_readv_fn = writev_then_readv,
        } };
    }

    fn busy(chip: *const Chip) bool {
        return chip.clock.time < chip.busy_until;
    }

    fn connect(ctx: *anyopaque) DatagramDevice.ConnectError!void {
        const chip: *Chip = @ptrCast(@alignCast(ctx));
        if (chip.selected) return error.DeviceBusy;
        if (chip.clock.time < chip.selectable_from) chip.misuse = "selected before ready";
        chip.selected = true;
        chip.connections += 1;
        chip.clock.time += 50;
        chip.sent_length = 0;
        chip.read_length = 0;
        chip.ignored = chip.busy();
    }

    fn disconnect(ctx: *anyopaque) void {
        const chip: *Chip = @ptrCast(@alignCast(ctx));
        if (!chip.selected) chip.misuse = "disconnect without connect";
        chip.selected = false;
        const sent = chip.sent[0..chip.sent_length];
        if (sent.len == 0 or chip.absent != null) return;
        if (chip.ignored) {
            if (sent[0] != 0x05 and sent[0] != 0xab) chip.misuse = "a command to a busy chip";
            return;
        }
        if (chip.asleep and sent[0] != 0xab) chip.misuse = "command while asleep";
        switch (sent[0]) {
            0xab, 0xb9 => {
                if (sent.len != 1 or chip.read_length != 0) chip.misuse = "extra power command clocks";
                chip.asleep = sent[0] == 0xb9;
                chip.selectable_from = chip.clock.time + @as(u64, if (chip.asleep) 3 else 8);
            },
            0x06 => if (chip.clock.time >= chip.ignores_writes_until) {
                chip.write_enabled = true;
            },
            0x02, 0x20 => {
                if (!chip.write_enabled) chip.misuse = "a change without write enable";
                chip.write_enabled = false;
                if (!chip.protected) chip.change(sent);
            },
            else => {},
        }
    }

    fn change(chip: *Chip, sent: []const u8) void {
        const address = std.mem.readInt(u24, sent[1..4], .big);
        const bytes = sent[4..];
        if (sent[0] == 0x20) {
            if (bytes.len != 0) chip.misuse = "an erase with data";
            const start = address & ~@as(u24, SPI_NOR.sector_size - 1);
            @memset(chip.data[start..][0..SPI_NOR.sector_size], 0xff);
        } else {
            if (bytes.len == 0 or bytes.len > SPI_NOR.page_size) chip.misuse = "a program of a wrong length";
            const page = address & ~@as(u24, SPI_NOR.page_size - 1);
            for (bytes, 0..) |byte, i| chip.data[page + (address + i) % SPI_NOR.page_size] &= byte;
        }
        chip.busy_until = chip.clock.time +| if (sent[0] == 0x20) chip.erase_us else chip.program_us;
        chip.changes[chip.change_count] = .{ .command = sent[0], .address = address, .length = bytes.len };
        chip.change_count += 1;
    }

    fn writev(ctx: *anyopaque, chunks: []const []const u8) DatagramDevice.WriteError!void {
        const chip: *Chip = @ptrCast(@alignCast(ctx));
        if (!chip.selected) return error.NotConnected;
        chip.transfers += 1;
        if (chip.transfers == chip.failing_transfer) return error.IoError;
        for (chunks) |chunk| {
            @memcpy(chip.sent[chip.sent_length..][0..chunk.len], chunk);
            chip.sent_length += chunk.len;
            chip.clock.time += chunk.len;
        }
        if (chip.transfers == chip.failing_after_transfer) return error.IoError;
    }

    fn writev_then_readv(ctx: *anyopaque, out: []const []const u8, in: []const []u8) (DatagramDevice.WriteError || DatagramDevice.ReadError)!void {
        const chip: *Chip = @ptrCast(@alignCast(ctx));
        try writev(ctx, out);
        for (in) |chunk| {
            for (chunk) |*byte| {
                byte.* = chip.answer();
                chip.read_length += 1;
                chip.clock.time += 1;
            }
        }
    }

    fn answer(chip: *Chip) u8 {
        if (chip.absent) |level| return level;
        const i = chip.read_length;
        if (chip.sent[0] == 0x05) {
            const busy_now = chip.busy();
            if (busy_now and chip.hold_up) {
                chip.hold_up = false;
                chip.clock.time += 5_000_000;
            }
            return @as(u8, @intFromBool(busy_now)) | @as(u8, @intFromBool(chip.write_enabled)) << 1 | chip.other_status;
        }
        if (chip.ignored) return 0xff;
        return switch (chip.sent[0]) {
            0x9f => chip.identity[i],
            0x03 => chip.data[std.mem.readInt(u24, chip.sent[1..4], .big) + i],
            else => 0xff,
        };
    }

    fn check(chip: *const Chip) !void {
        if (chip.misuse) |text| {
            std.debug.print("{s}\n", .{text});
            return error.TestUnexpectedResult;
        }
        try expect(!chip.selected);
    }
};

test "identity and size of known and unknown chips" {
    const mebibyte = 1024 * 1024;
    for ([_]struct { [3]u8, u32 }{
        .{ .{ 0xc8, 0x40, 0x15 }, 2 * mebibyte }, // GD25Q16C
        .{ .{ 0xef, 0x40, 0x15 }, 2 * mebibyte }, // W25Q16JV
        .{ .{ 0x01, 0x40, 0x15 }, 2 * mebibyte }, // S25FL216K
        .{ .{ 0x77, 0x12, 0x10 }, 64 * 1024 },
        .{ .{ 0x77, 0x12, 0x18 }, 16 * mebibyte },
    }) |case| {
        const identity, const size = case;
        var chip: Chip = .{ .identity = identity };
        const flash = try chip.driver();
        try expect_equal(SPI_NOR.Identity{ .manufacturer = identity[0], .memory_type = identity[1], .capacity = identity[2] }, flash.identity);
        try expect_equal(size, flash.size);
        try chip.check();
    }
}

test "init refuses a capacity that is not a size it can address" {
    for ([_]u8{ 0x00, 0x0f, 0x19, 0x84, 0xff }) |capacity| {
        var chip: Chip = .{ .identity = .{ 0x77, 0x12, capacity } };
        try expect_error(error.UnknownCapacity, chip.driver());
        try chip.check();
    }
}

test "init reports a bus without a chip" {
    for ([_]u8{ 0x00, 0xff }) |level| {
        var chip: Chip = .{ .absent = level };
        try expect_error(error.NoDevice, chip.driver());
        try expect(chip.clock.time < 1_100_000);
        try chip.check();
    }
}

test "init waits until a chip can be selected after power-up" {
    // GD25Q16C, tVSL.
    var chip: Chip = .{ .selectable_from = 1_800 };
    _ = try chip.driver();
    try chip.check();
}

test "init waits for an erase from before a reset" {
    var chip: Chip = .{ .busy_until = 500_000 };
    const flash = try chip.driver();
    try expect_equal(0xc8, flash.identity.manufacturer);
    try chip.check();

    chip = .{ .busy_until = std.math.maxInt(u64) };
    try expect_error(error.Timeout, chip.driver());
    try expect(chip.clock.time < 1_100_000);
    try chip.check();
}

test "read at any address and up to the end" {
    var chip: Chip = .{};
    for (&chip.data, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% i / 251);
    const flash = try chip.driver();
    var buffer: [700]u8 = undefined;
    for ([_]struct { u32, usize }{ .{ 0, 1 }, .{ 255, 2 }, .{ 0x1234, 700 }, .{ Chip.size - 5, 5 } }) |case| {
        const address, const length = case;
        try flash.read(address, buffer[0..length]);
        try std.testing.expectEqualSlices(u8, chip.data[address..][0..length], buffer[0..length]);
    }
    try chip.check();
}

test "write splits at pages" {
    var data: [1000]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i *% 13 +% i / 251);
    for ([_]struct { u32, usize, []const usize }{
        .{ 0x1000, 256, &.{256} },
        .{ 0x1010, 240, &.{240} },
        .{ 0x1010, 241, &.{ 240, 1 } },
        .{ 0x10ff, 258, &.{ 1, 256, 1 } },
        .{ Chip.size - 300, 300, &.{ 44, 256 } },
        .{ 0x1000, 1000, &.{ 256, 256, 256, 232 } },
    }) |case| {
        const address, const length, const pieces = case;
        var chip: Chip = .{};
        const flash = try chip.driver();
        try flash.write(address, data[0..length]);
        // It is done when `write` returns.
        try expect(!chip.busy());
        try std.testing.expectEqualSlices(u8, data[0..length], chip.data[address..][0..length]);
        try expect(std.mem.allEqual(u8, chip.data[0..address], 0xff));
        try expect(std.mem.allEqual(u8, chip.data[address + length ..], 0xff));
        try expect_equal(pieces.len, chip.change_count);
        for (pieces, chip.changes[0..chip.change_count]) |piece, change| try expect_equal(piece, change.length);
        try chip.check();
    }
}

test "erase_sector erases its sector only" {
    var chip: Chip = .{ .data = @splat(0) };
    const flash = try chip.driver();
    try flash.erase_sector(0x3000);
    try expect(!chip.busy());
    try expect(std.mem.allEqual(u8, chip.data[0..0x3000], 0));
    try expect(std.mem.allEqual(u8, chip.data[0x3000..0x4000], 0xff));
    try expect(std.mem.allEqual(u8, chip.data[0x4000..], 0));
    try flash.erase_sector(Chip.size - SPI_NOR.sector_size);
    try expect(std.mem.allEqual(u8, chip.data[Chip.size - SPI_NOR.sector_size ..], 0xff));
    try chip.check();
}

test "ranges beyond the end and unaligned erases reach no chip" {
    var chip: Chip = .{};
    const flash = try chip.driver();
    const connections = chip.connections;
    var buffer: [2]u8 = @splat(0);
    for ([_]u32{ Chip.size - 1, Chip.size, Chip.size + 1, std.math.maxInt(u32) }) |address| {
        try expect_error(error.OutOfRange, flash.read(address, &buffer));
        try expect_error(error.OutOfRange, flash.write(address, &buffer));
    }
    try expect_error(error.OutOfRange, flash.erase_sector(Chip.size));
    try expect_error(error.Unaligned, flash.erase_sector(256));
    try flash.read(Chip.size, &.{});
    try flash.write(Chip.size, &.{});
    try expect_equal(connections, chip.connections);
}

test "the longest times of the data sheets are within the bounds" {
    var chip: Chip = .{ .program_us = 6_000, .erase_us = 500_000, .ignores_writes_until = 10_000 };
    const flash = try chip.driver();
    try flash.erase_sector(0);
    try flash.write(0, "text");
    try std.testing.expectEqualStrings("text", chip.data[0..4]);
    try chip.check();
}

test "a chip that never accepts write enable gets no change" {
    var chip: Chip = .{ .ignores_writes_until = std.math.maxInt(u64) };
    const flash = try chip.driver();
    try expect_error(error.WriteRefused, flash.write(0, "text"));
    try expect_error(error.WriteRefused, flash.erase_sector(0));
    try expect(chip.clock.time < 30_000);
    try expect_equal(0, chip.change_count);
    try chip.check();
}

test "the other status bits do not matter" {
    var chip: Chip = .{ .other_status = 0xfc };
    const flash = try chip.driver();
    try flash.write(0, "text");
    try std.testing.expectEqualStrings("text", chip.data[0..4]);
    try chip.check();
}

test "a time-out, and the next call waits for the chip" {
    var chip: Chip = .{ .program_us = 100_000, .erase_us = 1_500_000 };
    const flash = try chip.driver();
    const start = chip.clock.time;
    // The second page is not tried.
    try expect_error(error.Timeout, flash.write(0, &@as([300]u8, @splat(1))));
    try expect(chip.clock.time - start < 11_000);
    try expect_equal(1, chip.change_count);
    var buffer: [1]u8 = undefined;
    try flash.read(0, &buffer);
    try expect_equal(1, buffer[0]);

    try expect_error(error.Timeout, flash.erase_sector(0));
    chip.program_us = 600;
    try flash.write(0, "text");
    try std.testing.expectEqualStrings("text", chip.data[0..4]);
    try chip.check();

    chip.busy_until = std.math.maxInt(u64);
    try expect_error(error.Timeout, flash.read(0, &buffer));
    try expect_error(error.Timeout, flash.write(0, "text"));
    try expect_error(error.Timeout, flash.erase_sector(0));
    try chip.check();
}

test "a caller that was held up does not time out" {
    var chip: Chip = .{ .hold_up = true };
    const flash = try chip.driver();
    try flash.write(0, "text");
    try expect(!chip.hold_up);
    try chip.check();
}

test "a bus error at any transfer is returned and deselects the chip" {
    var probe: Chip = .{};
    const probe_flash = try probe.driver();
    const init_transfers = probe.transfers;
    try probe_flash.erase_sector(0);
    try probe_flash.write(250, "hello, world");
    const change_transfers = probe.transfers;

    for (1..init_transfers + 1) |number| {
        var chip: Chip = .{ .failing_transfer = number };
        try expect_error(error.IoError, chip.driver());
        try chip.check();
    }
    for (init_transfers + 1..change_transfers + 1) |number| {
        var chip: Chip = .{ .failing_transfer = number };
        const flash = try chip.driver();
        const result: SPI_NOR.EraseError!void = result: {
            flash.erase_sector(0) catch |err| break :result err;
            break :result flash.write(250, "hello, world");
        };
        try expect_error(error.IoError, result);
        try chip.check();
        // The driver keeps no state that an error could spoil.
        try flash.erase_sector(0);
        try flash.write(0, "text");
        try std.testing.expectEqualStrings("text", chip.data[0..4]);
        try chip.check();
    }
}

test "power commands wait for idle and leave CS high through entry and release" {
    var chip: Chip = .{ .asleep = true };
    const flash = try chip.driver();
    chip.busy_until = chip.clock.time + 500;
    try flash.deep_power_down();
    try expect(chip.asleep and chip.clock.time >= chip.selectable_from);
    try flash.wake();
    try expect(!chip.asleep and chip.clock.time >= chip.selectable_from);
    var byte: [1]u8 = undefined;
    try flash.read(0, &byte);
    try expect_equal(0xff, byte[0]);
    chip.busy_until = std.math.maxInt(u64);
    try expect_error(error.Timeout, flash.deep_power_down());
    try expect(!chip.asleep);
    try chip.check();
}

test "power command bus failures propagate and release CS" {
    var chip: Chip = .{};
    const flash = try chip.driver();
    chip.failing_transfer = chip.transfers + 2;
    try expect_error(error.IoError, flash.deep_power_down());
    try chip.check();
    try flash.deep_power_down();
    chip.failing_transfer = chip.transfers + 1;
    try expect_error(error.IoError, flash.wake());
    try chip.check();
    try flash.wake();
    try chip.check();
    // The chip has the command, and only its report is lost.
    chip.failing_after_transfer = chip.transfers + 2;
    try expect_error(error.IoError, flash.deep_power_down());
    try expect(chip.asleep and chip.clock.time >= chip.selectable_from);
    chip.failing_after_transfer = chip.transfers + 1;
    try expect_error(error.IoError, flash.wake());
    try expect(!chip.asleep and chip.clock.time >= chip.selectable_from);
    try chip.check();
}
