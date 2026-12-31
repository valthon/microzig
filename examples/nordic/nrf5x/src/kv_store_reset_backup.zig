//! The flash that the key-value store reset self-test overwrites, in RAM: a host reads it before the
//! run and sends it back afterwards. The commands of the self-test are parsed here too.
const std = @import("std");

pub const Region = enum { internal, qspi };

/// The bytes of one `put`, whose line has to fit `lines.zig`, and of one transfer to the flash.
pub const chunk = 128;

pub const Command = union(enum) {
    ping,
    uf2,
    hang,
    run,
    dump: Region,
    put: Put,
    commit: Commit,

    pub const Put = struct { region: Region, offset: u32, hex: []const u8 };
    pub const Commit = struct { region: Region, crc: u32 };

    /// Null for anything that is not exactly a command. The result borrows `line`.
    pub fn parse(line: []const u8) ?Command {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const name = std.meta.stringToEnum(std.meta.Tag(Command), words.next() orelse return null) orelse return null;
        const command: Command = switch (name) {
            .dump => .{ .dump = parse_region(words.next()) orelse return null },
            .put => .{ .put = .{
                .region = parse_region(words.next()) orelse return null,
                .offset = parse_hex(words.next()) orelse return null,
                .hex = words.next() orelse return null,
            } },
            .commit => .{ .commit = .{
                .region = parse_region(words.next()) orelse return null,
                .crc = parse_hex(words.next()) orelse return null,
            } },
            inline else => |tag| tag,
        };
        return if (words.next() == null) command else null;
    }

    fn parse_region(word: ?[]const u8) ?Region {
        return std.meta.stringToEnum(Region, word orelse return null);
    }

    fn parse_hex(word: ?[]const u8) ?u32 {
        return std.fmt.parseInt(u32, word orelse return null, 16) catch null;
    }
};

pub fn Backup(comptime size: u32) type {
    return struct {
        const Self = @This();

        bytes: [size]u8 align(4) = undefined,
        /// Which chunks a `put` has filled since the last commit.
        filled: std.StaticBitSet(size / chunk) = .empty,

        pub fn put(self: *Self, offset: u32, hex: []const u8) error{ BadOffset, BadData }!void {
            if (offset % chunk != 0 or offset >= size) return error.BadOffset;
            if (hex.len != 2 * chunk) return error.BadData;
            const slot = offset / chunk;
            self.filled.unset(slot);
            _ = std.fmt.hexToBytes(self.bytes[offset..][0..chunk], hex) catch return error.BadData;
            self.filled.set(slot);
        }

        /// Writes the sectors of `flash` that differ and reads them back. Writes nothing unless every
        /// chunk arrived and the CRC-32 fits. Returns how many sectors it wrote. `poll` is called
        /// before each sector.
        pub fn commit(self: *Self, flash: anytype, crc: u32, comptime poll: fn () void) !u32 {
            const Flash = @TypeOf(flash);
            comptime std.debug.assert(size % Flash.erase_size == 0);
            if (self.filled.count() != size / chunk) return error.Incomplete;
            if (std.hash.Crc32.hash(&self.bytes) != crc) return error.WrongCrc;
            self.filled = .empty;
            var written: u32 = 0;
            var offset: u32 = 0;
            while (offset < size) : (offset += Flash.erase_size) {
                poll();
                const wanted = self.bytes[offset..][0..Flash.erase_size];
                if (try matches(flash, offset, wanted)) continue;
                try flash.erase(offset);
                var at: u32 = 0;
                while (at < wanted.len) : (at += chunk) try flash.write(offset + at, wanted[at..][0..chunk]);
                if (!try matches(flash, offset, wanted)) return error.NotRestored;
                written += 1;
            }
            return written;
        }

        fn matches(flash: anytype, start: u32, wanted: []const u8) !bool {
            var got: [chunk]u8 align(4) = undefined;
            var at: u32 = 0;
            while (at < wanted.len) : (at += chunk) {
                try flash.read(start + at, &got);
                if (!std.mem.eql(u8, &got, wanted[at..][0..chunk])) return false;
            }
            return true;
        }
    };
}

test "commands parse exactly" {
    try std.testing.expectEqual(Command.run, Command.parse(" run ").?);
    try std.testing.expectEqual(Command.uf2, Command.parse("uf2").?);
    try std.testing.expectEqual(Region.qspi, Command.parse("dump qspi").?.dump);
    const put = Command.parse("put internal 80 00ff").?.put;
    try std.testing.expectEqual(0x80, put.offset);
    try std.testing.expectEqualStrings("00ff", put.hex);
    try std.testing.expectEqual(0xdeadbeef, Command.parse("commit qspi deadbeef").?.commit.crc);
    for ([_][]const u8{ "", " ", "runs", "run now", "dump", "dump flash", "put internal", "put internal 80", "put internal xx 00", "commit qspi", "commit qspi 123456789", "hang hang" }) |line|
        try std.testing.expect(Command.parse(line) == null);
}

const TestFlash = struct {
    const erase_size = 256;
    const Fault = enum { none, stuck };
    const Error = error{TransferTooLarge};

    bytes: *[512]u8,
    erases: *u32,
    fault: Fault = .none,

    fn read(self: TestFlash, offset: u32, dest: []u8) Error!void {
        if (dest.len > chunk) return error.TransferTooLarge;
        @memcpy(dest, self.bytes[offset..][0..dest.len]);
    }
    fn write(self: TestFlash, offset: u32, data: []const u8) Error!void {
        if (data.len > chunk) return error.TransferTooLarge;
        for (self.bytes[offset..][0..data.len], data) |*to, from| to.* &= from;
        if (self.fault == .stuck) self.bytes[offset] ^= 1;
    }
    fn erase(self: TestFlash, offset: u32) Error!void {
        self.erases.* += 1;
        @memset(self.bytes[offset..][0..erase_size], 0xff);
    }
};

fn no_poll() void {}

test "a region comes back, and only sectors that differ are written" {
    var saved: [512]u8 = undefined;
    for (&saved, 0..) |*byte, i| byte.* = @truncate(i *% 37);
    var now = saved;
    @memset(now[300..310], 0);
    var erases: u32 = 0;
    const flash: TestFlash = .{ .bytes = &now, .erases = &erases };
    var backup: Backup(512) = .{};
    const crc = std.hash.Crc32.hash(&saved);

    const before = now;
    try std.testing.expectError(error.Incomplete, backup.commit(flash, crc, no_poll));
    for (0..4) |i| {
        const hex = std.fmt.bytesToHex(saved[i * chunk ..][0..chunk], .lower);
        if (i != 2) try backup.put(@intCast(i * chunk), &hex);
    }
    try std.testing.expectError(error.Incomplete, backup.commit(flash, crc, no_poll));
    try backup.put(2 * chunk, &std.fmt.bytesToHex(saved[2 * chunk ..][0..chunk], .lower));
    try std.testing.expectError(error.WrongCrc, backup.commit(flash, crc ^ 1, no_poll));
    try std.testing.expectEqualSlices(u8, &before, &now);

    try std.testing.expectEqual(1, try backup.commit(flash, crc, no_poll));
    try std.testing.expectEqualSlices(u8, &saved, &now);
    try std.testing.expectEqual(1, erases);
    try std.testing.expectError(error.Incomplete, backup.commit(flash, crc, no_poll));
}

test "a sector that does not read back fails" {
    var now: [512]u8 = @splat(0);
    var erases: u32 = 0;
    var backup: Backup(512) = .{};
    const hex: [2 * chunk]u8 = @splat('a');
    for (0..4) |i| try backup.put(@intCast(i * chunk), &hex);
    try std.testing.expectError(error.NotRestored, backup.commit(
        TestFlash{ .bytes = &now, .erases = &erases, .fault = .stuck },
        std.hash.Crc32.hash(&@as([512]u8, @splat(0xaa))),
        no_poll,
    ));
}

test "a bad put is refused and does not count as filled" {
    var backup: Backup(512) = .{};
    const good: [2 * chunk]u8 = @splat('0');
    try std.testing.expectError(error.BadOffset, backup.put(64, &good));
    try std.testing.expectError(error.BadOffset, backup.put(512, &good));
    try std.testing.expectError(error.BadData, backup.put(0, good[1..]));
    try backup.put(0, &good);
    var bad = good;
    bad[9] = 'x';
    try std.testing.expectError(error.BadData, backup.put(0, &bad));
    try std.testing.expectEqual(0, backup.filled.count());
}
