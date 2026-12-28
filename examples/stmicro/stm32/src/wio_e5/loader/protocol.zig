//! The session of the Wio-E5 serial loader: a subset of the protocol of ST's ROM bootloader (AN3155).
//! It has no hardware access of its own, so it runs in host tests.
//! docs/design/stm32wle5-serial-loader.md has the phases, limits and rules.
//!
//! The `hardware` of `run` is a pointer to a type with:
//!
//! - `ticks_per_ms`, and `now() u32`: a clock that wraps after more than 20 s and is 0 at the reset.
//! - `receive() !?u8`: the next byte, null without one, or an error for a damaged or lost one.
//! - `restart_receiver()`: measures the speed of the line again, from an empty FIFO.
//! - `send(byte: u8)`: waits for room in the transmit FIFO.
//! - `read(address: u32) u8`: a byte of the flash.
//! - `erase_page(page: u7) bool` and `write(address: u32, value: [2]u32) bool`: false on an error. Both
//!   compare the flash with what it should hold.

const std = @import("std");

pub const flash_start = 0x0800_0000;
pub const flash_end = flash_start + page_count * page_size;
pub const image_start = flash_start + first_image_page * page_size;
const page_size = 2048;
const page_count = 128;
const first_image_page = 4;

const ram_start = 0x2000_0000;
const ram_end = 0x2001_0000;

const sync = 0x7F;
const ack = 0x79;
const nack = 0x1F;
const version = 0x31;

const window_ms = 500;
const idle_ms = 10_000;
const gap_ms = 1000;
const quiet_ms = 50;

const Command = enum(u8) {
    get = 0x00,
    get_version = 0x01,
    get_id = 0x02,
    read_memory = 0x11,
    go = 0x21,
    write_memory = 0x31,
    extended_erase = 0x44,
    _,

    const all = [_]u8{ 0x00, 0x01, 0x02, 0x11, 0x21, 0x31, 0x44 };
};

pub const Outcome = enum { reset, start_image };

/// From the reset to the start of the image, or to the next reset.
pub fn run(hardware: anytype) Outcome {
    const session: Session(@TypeOf(hardware)) = .{ .hardware = hardware };
    if (session.listen() == .start_image) return .start_image;
    session.answer(&.{ack});
    while (true) {
        const next = session.command() catch |err| switch (err) {
            error.Idle => return .reset,
            error.Damaged => {
                session.wait_for_silence();
                return .reset;
            },
        };
        if (next == .start_image) return .start_image;
    }
}

/// Whether the words at the start of an image can be its vectors.
fn is_valid_image(stack_pointer: u32, reset_vector: u32) bool {
    return stack_pointer % 8 == 0 and stack_pointer > ram_start and stack_pointer <= ram_end and
        reset_vector % 2 == 1 and reset_vector > image_start and reset_vector < flash_end;
}

fn Session(comptime Hardware: type) type {
    return struct {
        hardware: Hardware,

        const Self = @This();
        const ticks_per_ms = @typeInfo(Hardware).pointer.child.ticks_per_ms;

        /// Returns when a host is there, or when its time is over and there is an image to start.
        fn listen(self: Self) enum { host, start_image } {
            var window_open = true;
            while (true) {
                if (window_open and self.hardware.now() >= window_ms * ticks_per_ms) {
                    window_open = false;
                    if (self.has_image()) return .start_image;
                }
                const received = self.hardware.receive() catch {
                    self.hardware.restart_receiver();
                    continue;
                };
                const byte = received orelse continue;
                if (byte == sync) return .host;
                self.hardware.restart_receiver();
            }
        }

        fn command(self: Self) error{ Idle, Damaged }!enum { more, start_image } {
            const code = self.next(self.hardware.now(), idle_ms) catch |err| switch (err) {
                error.TimeLimit => return error.Idle,
                error.Damaged => return error.Damaged,
            };
            const complement = self.next(self.hardware.now(), gap_ms) catch return error.Damaged;
            if (complement != ~code) return self.reject();

            switch (@as(Command, @fromBackingInt(code))) {
                .get => {
                    self.answer(&.{ ack, Command.all.len, version });
                    self.answer(&Command.all);
                    self.answer(&.{ack});
                },
                .get_version => self.answer(&.{ ack, version, 0, 0, ack }),
                .get_id => self.answer(&.{ ack, 1, 0x04, 0x97, ack }),
                .read_memory => try self.read_memory(),
                .go => return if (try self.go()) .start_image else .more,
                .write_memory => try self.write_memory(),
                .extended_erase => try self.extended_erase(),
                _ => self.refuse(),
            }
            return .more;
        }

        fn read_memory(self: Self) error{Damaged}!void {
            const address = try self.receive_address();
            if (address < flash_start or address >= flash_end) return self.refuse();
            self.answer(&.{ack});
            var argument: [2]u8 = undefined;
            try self.receive(self.hardware.now(), &argument);
            if (argument[1] != ~argument[0]) return self.reject();
            const count = @as(u32, argument[0]) + 1;
            if (count > flash_end - address) return self.refuse();
            self.answer(&.{ack});
            for (0..count) |i| self.answer(&.{self.hardware.read(address + @as(u32, @intCast(i)))});
        }

        fn go(self: Self) error{Damaged}!bool {
            const address = try self.receive_address();
            const accepted = address == image_start and self.has_image();
            self.answer(&.{if (accepted) ack else nack});
            return accepted;
        }

        fn write_memory(self: Self) error{Damaged}!void {
            const address = try self.receive_address();
            if (address < image_start or address >= flash_end or address % 8 != 0) return self.refuse();
            self.answer(&.{ack});

            // The length, the data and the checksum.
            var argument: [1 + 256 + 1]u8 = undefined;
            const since = self.hardware.now();
            try self.receive(since, argument[0..1]);
            const count = @as(u32, argument[0]) + 1;
            try self.receive(since, argument[1..][0 .. count + 1]);
            if (xor(argument[0 .. count + 2]) != 0) return self.reject();
            if (count % 4 != 0 or count > flash_end - address) return self.refuse();

            // Fills the last double word.
            const data = argument[1..][0..std.mem.alignForward(u32, count, 8)];
            @memset(data[count..], 0xFF);
            for (0..data.len) |i| if (self.hardware.read(address + @as(u32, @intCast(i))) != 0xFF) return self.refuse();
            // From the end: the first double word is what makes an image valid, so it comes after everything else.
            var offset: u32 = @intCast(data.len);
            while (offset > 0) {
                offset -= 8;
                const value: [2]u32 = .{
                    std.mem.readInt(u32, data[offset..][0..4], .little),
                    std.mem.readInt(u32, data[offset + 4 ..][0..4], .little),
                };
                // It reads as erased already. Programmed with ones it would read the same, but could not be
                // programmed again (ES0506 2.2.2), and an image may want to.
                if (value[0] & value[1] == 0xFFFF_FFFF) continue;
                if (!self.hardware.write(address + offset, value)) return self.refuse();
            }
            self.answer(&.{ack});
        }

        fn extended_erase(self: Self) error{Damaged}!void {
            self.answer(&.{ack});
            // The count, the pages and the checksum.
            var argument: [2 + 2 * page_count + 1]u8 = undefined;
            const since = self.hardware.now();
            try self.receive(since, argument[0..2]);
            const code = std.mem.readInt(u16, argument[0..2], .big);
            if (code >= 0xFFFD) {
                try self.receive(since, argument[2..3]);
                if (xor(argument[0..3]) != 0) return self.reject();
                if (code != 0xFFFF) return self.refuse();
                for (first_image_page..page_count) |page| if (!self.hardware.erase_page(@intCast(page))) return self.refuse();
                return self.answer(&.{ack});
            }
            const count = @as(usize, code) + 1;
            if (count > page_count) return error.Damaged;
            try self.receive(since, argument[2..][0 .. 2 * count + 1]);
            if (xor(argument[0 .. 2 + 2 * count + 1]) != 0) return self.reject();
            const pages: []const [2]u8 = @ptrCast(argument[2..][0 .. 2 * count]);
            for (pages) |*page| switch (std.mem.readInt(u16, page, .big)) {
                first_image_page...page_count - 1 => {},
                else => return self.refuse(),
            };
            for (pages) |*page| if (!self.hardware.erase_page(@intCast(std.mem.readInt(u16, page, .big)))) return self.refuse();
            self.answer(&.{ack});
        }

        fn has_image(self: Self) bool {
            var vectors: [8]u8 = undefined;
            for (&vectors, image_start..) |*byte, address| byte.* = self.hardware.read(@intCast(address));
            return is_valid_image(std.mem.readInt(u32, vectors[0..4], .little), std.mem.readInt(u32, vectors[4..8], .little));
        }

        fn receive_address(self: Self) error{Damaged}!u32 {
            self.answer(&.{ack});
            var argument: [5]u8 = undefined;
            try self.receive(self.hardware.now(), &argument);
            if (xor(&argument) != 0) return self.reject();
            return std.mem.readInt(u32, argument[0..4], .big);
        }

        /// A part of an argument, whose limit counts from the answer before it.
        fn receive(self: Self, since: u32, buffer: []u8) error{Damaged}!void {
            for (buffer) |*byte| byte.* = self.next(since, gap_ms) catch return error.Damaged;
        }

        /// The limit counts when the loader looks, not when the byte arrived.
        fn next(self: Self, since: u32, comptime limit_ms: u32) error{ TimeLimit, Damaged }!u8 {
            while (true) {
                if (self.hardware.now() -% since >= limit_ms * ticks_per_ms) return error.TimeLimit;
                const received = self.hardware.receive() catch return error.Damaged;
                if (received) |byte| return byte;
            }
        }

        /// After a damaged command. Nothing the host still sends may count as a new session.
        fn wait_for_silence(self: Self) void {
            var since = self.hardware.now();
            while (true) {
                const now = self.hardware.now();
                if (now -% since >= quiet_ms * ticks_per_ms) return;
                const received = self.hardware.receive() catch 0;
                if (received != null) since = now;
            }
        }

        fn answer(self: Self, bytes: []const u8) void {
            for (bytes) |byte| self.hardware.send(byte);
        }

        /// The command arrived intact. The session goes on.
        fn refuse(self: Self) void {
            self.answer(&.{nack});
        }

        /// The command is damaged, so where the next one starts is unknown.
        fn reject(self: Self) error{Damaged} {
            self.answer(&.{nack});
            return error.Damaged;
        }
    };
}

fn xor(bytes: []const u8) u8 {
    var result: u8 = 0;
    for (bytes) |byte| result ^= byte;
    return result;
}

const testing = std.testing;

/// A board whose host sends `script`. Every poll that finds no byte takes one tick.
const Fake = struct {
    script: []const Step,
    clock: u32 = 0,
    /// When the last byte was sent or taken, from which the next step counts.
    last: u32 = 0,
    output: std.ArrayList(u8) = .empty,
    flash: [page_count * page_size]u8 = @splat(0xFF),
    operations: u32 = 0,
    fail_operation: ?u32 = null,
    restarts: u32 = 0,

    const ticks_per_ms = 4;

    /// Comes `after` ticks later than the byte before it, sent or received.
    const Step = struct { after: u32 = 0, input: union(enum) { byte: u8, damaged } };

    fn now(fake: *Fake) u32 {
        return fake.clock;
    }
    fn receive(fake: *Fake) error{Damaged}!?u8 {
        if (fake.script.len == 0 or fake.clock - fake.last < fake.script[0].after) {
            fake.clock += 1;
            return null;
        }
        const step = fake.script[0];
        fake.script = fake.script[1..];
        fake.last = fake.clock;
        return switch (step.input) {
            .byte => |byte| byte,
            .damaged => error.Damaged,
        };
    }
    fn restart_receiver(fake: *Fake) void {
        fake.restarts += 1;
    }
    fn send(fake: *Fake, byte: u8) void {
        fake.output.append(testing.allocator, byte) catch @panic("out of memory");
        fake.last = fake.clock;
    }
    fn read(fake: *Fake, address: u32) u8 {
        return fake.flash[address - flash_start];
    }
    fn operate(fake: *Fake, ticks: u32) bool {
        fake.clock += ticks;
        defer fake.operations += 1;
        return fake.operations != fake.fail_operation;
    }
    fn erase_page(fake: *Fake, page: u7) bool {
        if (!fake.operate(25 * ticks_per_ms)) return false;
        @memset(fake.flash[@as(usize, page) * page_size ..][0..page_size], 0xFF);
        return true;
    }
    fn write(fake: *Fake, address: u32, value: [2]u32) bool {
        if (!fake.operate(1)) return false;
        for (value, 0..) |word, i| std.mem.writeInt(u32, fake.flash[address - flash_start + 4 * i ..][0..4], word, .little);
        return true;
    }

    fn put_image(fake: *Fake) void {
        std.mem.writeInt(u32, fake.flash[image_start - flash_start ..][0..4], ram_end, .little);
        std.mem.writeInt(u32, fake.flash[image_start - flash_start + 4 ..][0..4], image_start + 0x201, .little);
    }
    fn expect(fake: *Fake, outcome: Outcome, output: []const u8) !void {
        defer fake.output.deinit(testing.allocator);
        try testing.expectEqual(outcome, run(fake));
        try testing.expectEqualSlices(u8, output, fake.output.items);
        try testing.expectEqual(0, fake.script.len);
    }
};

/// The bytes of a test's host. They follow each other, and the answers, at once.
inline fn bytes_of(comptime bytes: []const u8) []const Fake.Step {
    const steps = comptime blk: {
        @setEvalBranchQuota(10_000);
        var steps: [bytes.len]Fake.Step = undefined;
        for (&steps, bytes) |*step, byte| step.* = .{ .input = .{ .byte = byte } };
        break :blk steps;
    };
    return &steps;
}

inline fn with_checksum(comptime bytes: []const u8) []const u8 {
    return bytes ++ comptime &[_]u8{xor(bytes)};
}

const start = "\x7F";
const a = "\x79";
const n = "\x1F";
const read_command = "\x11\xEE";
const go_command = "\x21\xDE";
const write_command = "\x31\xCE";
const erase_command = "\x44\xBB";
const image_address = with_checksum("\x08\x00\x20\x00");

test "get, version and ID" {
    var fake: Fake = .{ .script = bytes_of(start ++ "\x00\xFF" ++ "\x01\xFE" ++ "\x02\xFD") };
    try fake.expect(.reset, a ++ a ++ "\x07\x31\x00\x01\x02\x11\x21\x31\x44" ++ a ++
        a ++ "\x31\x00\x00" ++ a ++ a ++ "\x01\x04\x97" ++ a);
}

test "unknown commands" {
    // Refused, and the session goes on.
    var unknown: Fake = .{ .script = bytes_of(start ++ "\x43\xBC" ++ "\x92\x6D" ++ "\x02\xFD") };
    try unknown.expect(.reset, a ++ n ++ n ++ a ++ "\x01\x04\x97" ++ a);

    // A wrong complement, here after a second 0x7F, ends it. What follows is dropped.
    var damaged: Fake = .{ .script = bytes_of(start ++ start ++ "\x02\xFD" ++ start) };
    try damaged.expect(.reset, a ++ n);
}

test "damaged commands" {
    const quiet = quiet_ms * Fake.ticks_per_ms;
    const gap = gap_ms * Fake.ticks_per_ms;
    const damage: []const Fake.Step = &.{.{ .input = .damaged }};
    const pause: []const Fake.Step = &.{.{ .after = gap, .input = .{ .byte = 0x55 } }};
    // More of the old command, always just before the line counts as quiet.
    const tail: []const Fake.Step = &.{
        .{ .after = quiet - 1, .input = .{ .byte = 0x7F } },
        .{ .after = quiet - 1, .input = .damaged },
        .{ .after = quiet - 1, .input = .{ .byte = 0x02 } },
    };
    inline for (comptime .{
        // A receive error instead of each kind of byte.
        .{ damage, a },
        .{ bytes_of("\x11") ++ damage, a },
        .{ bytes_of(read_command ++ "\x08") ++ damage, a ++ a },
        .{ bytes_of(read_command ++ image_address ++ "\x03") ++ damage, a ++ a ++ a },
        .{ bytes_of(write_command ++ image_address ++ "\x03\x01") ++ damage, a ++ a ++ a },
        .{ bytes_of(erase_command ++ "\x00") ++ damage, a ++ a },
        // Wrong complements and checksums.
        .{ bytes_of("\x11\xEF"), a ++ n },
        .{ bytes_of(read_command ++ "\x08\x00\x20\x00\x29"), a ++ a ++ n },
        .{ bytes_of(read_command ++ image_address ++ "\x03\x03"), a ++ a ++ a ++ n },
        .{ bytes_of(go_command ++ "\x08\x00\x20\x00\x00"), a ++ a ++ n },
        .{ bytes_of(write_command ++ image_address ++ "\x03\x01\x02\x03\x04\x04"), a ++ a ++ a ++ n },
        .{ bytes_of(erase_command ++ "\x00\x00\x00\x04\x05"), a ++ a ++ n },
        .{ bytes_of(erase_command ++ "\xFF\xFF\x01"), a ++ a ++ n },
        // More pages than the chip has.
        .{ bytes_of(erase_command ++ "\x00\x80"), a ++ a },
        .{ bytes_of(erase_command ++ "\xFF\xFC"), a ++ a },
    }) |case| {
        const script = comptime bytes_of(start) ++ case[0] ++ tail;
        var fake: Fake = .{ .script = script };
        try fake.expect(.reset, case[1]);
        // The silence counts from the last byte.
        try testing.expectEqual(3 * (quiet - 1) + quiet, fake.clock);
        try testing.expectEqual(0, fake.operations);
        try testing.expectEqual(0, fake.restarts);
    }
    // A pause of a second. The byte after it is not taken as part of the command.
    inline for (comptime .{
        .{ "\x11", a },
        .{ read_command, a ++ a },
        .{ read_command ++ image_address, a ++ a ++ a },
        .{ write_command ++ image_address, a ++ a ++ a },
        .{ erase_command, a ++ a },
    }) |case| {
        const script = comptime bytes_of(start ++ case[0]) ++ pause;
        var fake: Fake = .{ .script = script };
        try fake.expect(.reset, case[1]);
        try testing.expectEqual(gap + quiet, fake.clock);
        try testing.expectEqual(0, fake.operations);
    }
}

test "read memory" {
    const last_byte = comptime with_checksum("\x08\x03\xFF\xFF");
    var fake: Fake = .{
        .script = bytes_of(start ++ read_command ++ image_address ++ "\x03\xFC" ++
            // The last byte of the flash, and one more.
            read_command ++ last_byte ++ "\x00\xFF" ++ read_command ++ last_byte ++ "\x01\xFE" ++
            // Next to the flash.
            read_command ++ with_checksum("\x08\x04\x00\x00") ++ read_command ++ with_checksum("\x07\xFF\xFF\xFF") ++
            read_command ++ with_checksum("\x20\x00\x00\x00")),
    };
    fake.flash[0x2000..0x2004].* = "abcd".*;
    fake.flash[fake.flash.len - 1] = 'z';
    try fake.expect(.reset, a ++ a ++ a ++ a ++ "abcd" ++ a ++ a ++ a ++ "z" ++ a ++ a ++ n ++ a ++ n ++ a ++ n ++ a ++ n);

    // The loader itself, 256 bytes.
    var loader: Fake = .{ .script = bytes_of(start ++ read_command ++ with_checksum("\x08\x00\x00\x00") ++ "\xFF\x00") };
    @memset(loader.flash[0..256], 'l');
    try loader.expect(.reset, a ++ a ++ a ++ a ++ &@as([256]u8, @splat('l')));
}

test "go" {
    var fake: Fake = .{ .script = bytes_of(start ++ go_command ++ with_checksum("\x08\x00\x00\x00") ++
        go_command ++ with_checksum("\x08\x00\x20\x04") ++ go_command ++ image_address) };
    fake.put_image();
    try fake.expect(.start_image, a ++ a ++ n ++ a ++ n ++ a ++ a);

    var empty: Fake = .{ .script = bytes_of(start ++ go_command ++ image_address) };
    try empty.expect(.reset, a ++ a ++ n);
}

test "only an image with sound vectors starts" {
    const vector = image_start + 0x201;
    try testing.expect(is_valid_image(ram_end, vector));
    try testing.expect(is_valid_image(ram_start + 8, flash_end - 1));
    for ([_][2]u32{
        .{ 0xFFFF_FFFF, 0xFFFF_FFFF }, .{ 0, vector },
        .{ ram_start, vector },        .{ ram_end + 8, vector },
        .{ ram_end - 4, vector },      .{ ram_end, vector - 1 },
        .{ ram_end, flash_start + 1 }, .{ ram_end, flash_end + 1 },
        .{ ram_end, 0 },
    }) |vectors| try testing.expect(!is_valid_image(vectors[0], vectors[1]));
}

test "write memory" {
    const twelve = comptime with_checksum("\x0B0123456789ab");
    var fake: Fake = .{ .script = bytes_of(start ++ write_command ++ image_address ++ twelve) };
    try fake.expect(.reset, a ++ a ++ a ++ a);
    try testing.expectEqualStrings("0123456789ab\xFF\xFF\xFF\xFF\xFF", fake.flash[0x2000..0x2011]);
    try testing.expectEqual(2, fake.operations);

    // The last double word, and 256 bytes.
    var largest: Fake = .{ .script = bytes_of(start ++ write_command ++ with_checksum("\x08\x03\xFF\xF8") ++ with_checksum("\x07abcdefgh") ++
        write_command ++ image_address ++ with_checksum("\xFF" ++ &@as([256]u8, @splat('x')))) };
    try largest.expect(.reset, a ++ a ++ a ++ a ++ a ++ a ++ a);
    try testing.expectEqualStrings("abcdefgh", largest.flash[largest.flash.len - 8 ..]);
    try testing.expectEqual('x', largest.flash[0x20FF]);
    try testing.expectEqual(0xFF, largest.flash[0x2100]);

    inline for (comptime .{
        // The loader, a misaligned address, and past the end.
        .{ with_checksum("\x08\x00\x1F\xF8"), "" },
        .{ with_checksum("\x08\x00\x20\x04"), "" },
        .{ with_checksum("\x08\x04\x00\x00"), "" },
        .{ with_checksum("\x08\x03\xFF\xF8"), twelve },
        // Not a multiple of four bytes.
        .{ image_address, with_checksum("\x02abc") },
    }) |case| {
        var refused: Fake = .{ .script = bytes_of(start ++ write_command ++ case[0] ++ case[1]) };
        try refused.expect(.reset, a ++ a ++ (if (case[1].len == 0) "" else a) ++ n);
        try testing.expectEqual(0, refused.operations);
    }

    // Flash that is not erased anywhere in the double words to write.
    var used: Fake = .{ .script = bytes_of(start ++ write_command ++ image_address ++ twelve) };
    used.flash[0x200F] = 0xFE;
    try used.expect(.reset, a ++ a ++ a ++ n);
    try testing.expectEqual(0, used.operations);

    // An error of the second double word. The session goes on.
    var failing: Fake = .{ .script = bytes_of(start ++ write_command ++ image_address ++ twelve ++ "\x02\xFD"), .fail_operation = 1 };
    try failing.expect(.reset, a ++ a ++ a ++ n ++ a ++ "\x01\x04\x97" ++ a);

    // Double words of ones are not programmed.
    var gap: Fake = .{ .script = bytes_of(start ++ write_command ++ image_address ++
        with_checksum("\x1F" ++ "abcdefgh" ++ "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF" ++ "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFE" ++ "ijklmnop")) };
    try gap.expect(.reset, a ++ a ++ a ++ a);
    try testing.expectEqual(3, gap.operations);
    try testing.expectEqualStrings("abcdefgh" ++ &@as([15]u8, @splat(0xFF)) ++ "\xFE" ++ "ijklmnop", gap.flash[0x2000..0x2020]);
}

test "a write that is cut off leaves no valid image" {
    const vectors = comptime "\x00\x00\x01\x20" ++ "\x01\x22\x00\x08" ++ "24 bytes after the first."[0..24];
    const script = comptime bytes_of(start ++ write_command ++ image_address ++ with_checksum("\x1F" ++ vectors) ++ go_command ++ image_address);
    var whole: Fake = .{ .script = script };
    try whole.expect(.start_image, a ++ a ++ a ++ a ++ a ++ a);
    try testing.expectEqual(4, whole.operations);
    for (0..4) |operation| {
        var cut: Fake = .{ .script = script, .fail_operation = @intCast(operation) };
        try cut.expect(.reset, a ++ a ++ a ++ n ++ a ++ n);
    }
}

test "extended erase" {
    var fake: Fake = .{ .script = bytes_of(start ++ erase_command ++ with_checksum("\x00\x01\x00\x7F\x00\x04")) };
    @memset(&fake.flash, 0);
    try fake.expect(.reset, a ++ a ++ a);
    try testing.expectEqual(2, fake.operations);
    for (fake.flash, 0..) |byte, i|
        try testing.expectEqual(@as(u8, if (i / page_size == 4 or i / page_size == 127) 0xFF else 0), byte);

    var everything: Fake = .{ .script = bytes_of(start ++ erase_command ++ "\xFF\xFF\x00") };
    @memset(&everything.flash, 0);
    try everything.expect(.reset, a ++ a ++ a);
    for (everything.flash, 0..) |byte, i| try testing.expectEqual(@as(u8, if (i < 0x2000) 0 else 0xFF), byte);

    inline for (.{ "\x00\x01\x00\x04\x00\x03", "\x00\x00\x00\x80", "\x00\x00\x01\x04", "\xFF\xFE", "\xFF\xFD" }) |argument| {
        var refused: Fake = .{ .script = bytes_of(start ++ erase_command ++ with_checksum(argument)) };
        try refused.expect(.reset, a ++ a ++ n);
        try testing.expectEqual(0, refused.operations);
    }

    var failing: Fake = .{ .script = bytes_of(start ++ erase_command ++ with_checksum("\x00\x01\x00\x04\x00\x05")), .fail_operation = 0 };
    try failing.expect(.reset, a ++ a ++ n);
    try testing.expectEqual(1, failing.operations);
}

test "the listen window" {
    const window = window_ms * Fake.ticks_per_ms;
    var alone: Fake = .{ .script = &.{} };
    alone.put_image();
    try alone.expect(.start_image, "");
    try testing.expectEqual(window, alone.clock);

    // One tick before the end of the window.
    var in_time: Fake = .{ .script = &.{.{ .after = window - 1, .input = .{ .byte = sync } }} };
    in_time.put_image();
    try in_time.expect(.reset, a);

    // At its end the image starts, although a byte waits.
    var late: Fake = .{ .script = &.{.{ .after = window, .input = .{ .byte = sync } }} };
    late.put_image();
    defer late.output.deinit(testing.allocator);
    try testing.expectEqual(.start_image, run(&late));
    try testing.expectEqual(1, late.script.len);

    // Without an image there is no end.
    var empty: Fake = .{ .script = &.{.{ .after = 100 * window, .input = .{ .byte = sync } }} };
    try empty.expect(.reset, a);

    // Other bytes and errors measure the speed again. The window does not restart.
    var noise: Fake = .{ .script = &.{
        .{ .input = .{ .byte = 0x01 } },
        .{ .input = .damaged },
        .{ .after = window / 2, .input = .{ .byte = 0xFF } },
    } };
    noise.put_image();
    try noise.expect(.start_image, "");
    try testing.expectEqual(3, noise.restarts);
    try testing.expectEqual(window, noise.clock);
}

test "time limits of a session" {
    const idle = idle_ms * Fake.ticks_per_ms;
    const gap = gap_ms * Fake.ticks_per_ms;
    const Step = Fake.Step;

    // The last tick of each limit still counts.
    const slow_script = comptime @as([]const Step, &.{
        .{ .input = .{ .byte = sync } },
        .{ .after = idle - 1, .input = .{ .byte = 0x02 } },
        .{ .after = gap - 1, .input = .{ .byte = 0xFD } },
        .{ .after = idle - 1, .input = .{ .byte = 0x11 } },
        .{ .input = .{ .byte = 0xEE } },
    }) ++ bytes_of("\x08\x00\x20\x00") ++ @as([]const Step, &.{
        .{ .after = gap - 1, .input = .{ .byte = 0x28 } },
        .{ .after = gap - 1, .input = .{ .byte = 0x00 } },
        .{ .input = .{ .byte = 0xFF } },
    });
    var slow: Fake = .{ .script = slow_script };
    try slow.expect(.reset, a ++ a ++ "\x01\x04\x97" ++ a ++ a ++ a ++ a ++ "\xFF");

    // An argument has one second as a whole, not for each byte.
    const dribbling_script = comptime bytes_of(start ++ read_command ++ "\x08") ++ @as([]const Step, &.{
        .{ .after = gap / 2, .input = .{ .byte = 0x00 } },
        .{ .after = gap / 2, .input = .{ .byte = 0x20 } },
    });
    var dribbling: Fake = .{ .script = dribbling_script };
    try dribbling.expect(.reset, a ++ a);

    // The session ends when no command comes, and a byte that waits then is not taken.
    var idling: Fake = .{ .script = &.{ .{ .input = .{ .byte = sync } }, .{ .after = idle, .input = .{ .byte = 0x02 } } } };
    defer idling.output.deinit(testing.allocator);
    try testing.expectEqual(.reset, run(&idling));
    try testing.expectEqual(1, idling.script.len);
    try testing.expectEqual(idle, idling.clock);
}
