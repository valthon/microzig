//! Runs the flash driver, its adapter and the key-value store on a model of NVMCTRL.
const std = @import("std");
const microzig = @import("microzig");
const flash = @import("flash.zig");
const brown_out = @import("brown_out.zig");
const adapters = @import("drivers.zig");
const kv_store = microzig.drivers.kv_store;
const testing = std.testing;

const page_size = flash.page_size;
const row_size = flash.row_size;
const sector_size = 2048;
const sector_count = 3;

/// The flash and the page buffer of DS 22.6.4. An access that the data sheet does not allow panics. The CPU does nothing
/// during a command, so each one takes effect at once and leaves READY low for some polls.
///
/// A cut does what was measured on a SAMD21G18A: docs/design/kv-store.md, "Fault model" and "A cut erase".
const Nvm = struct {
    const start = 0x3e000;
    const size = sector_count * sector_size;

    /// What a cut makes of the bits that its command was changing.
    const Effect = enum {
        nothing,
        /// All as they were, but for one that is undecided.
        begun,
        /// Each one old, new or undecided.
        mixed,
        undecided,
        /// All new, but for one that is undecided.
        ending,
        everything,
        // Of an erase alone, which first programs the row and then turns bits to one. The effects above are of the second part.
        /// Each one is still there, lost or undecided.
        ones_lost,
        all_zeros,

        fn of_write(effect: Effect) Effect {
            return switch (effect) {
                .ones_lost => .mixed,
                .all_zeros => .everything,
                else => |same| same,
            };
        }
    };
    const effects = std.enums.values(Effect);
    /// Loses power in a page write or row erase.
    const Cut = struct {
        at: union(enum) {
            command: usize,
            /// The next page write to this row.
            write_to_row: usize,
        },
        effect: Effect,
        seed: u64 = 0,
    };
    /// How undecided bits read.
    const Reading = enum { by_chance, mostly_zeros, mostly_ones, zeros, ones };

    /// What stays without power.
    const Cells = struct {
        words: [size / 4]u32 = @splat(0xffff_ffff),
        undecided: [size / 4]u32 = @splat(0),
        /// Page writes since the last complete erase of each row.
        writes: [size / row_size]usize = @splat(0),
    };
    var cells: Cells = undefined;
    var most_writes: usize = undefined;
    var prng: std.Random.DefaultPrng = undefined;

    var buffer: [page_size / 4]u32 = undefined;
    var loaded_page: ?usize = undefined;
    var erase_address: ?usize = undefined;
    var masked: bool = undefined;
    var busy_polls: usize = undefined;
    var reading: Reading = undefined;
    /// Page writes and row erases, also within the critical section.
    var commands: usize = undefined;
    var section_commands: usize = undefined;
    var cut: ?Cut = undefined;
    /// The row that the cut has hit.
    var cut_row: ?usize = undefined;
    var is_off: bool = undefined;
    var command_error: ?flash.Error = undefined;
    /// Bits that no page write clears.
    var stuck: u32 = undefined;
    /// Bits that no erase sets.
    var worn: u32 = undefined;

    fn reset() void {
        cells = .{};
        most_writes = 0;
        prng = .init(0);
        restart();
    }

    fn restart() void {
        // Left over from anything that has written to a flash address.
        @memset(&buffer, 0x5a5a_5a5a);
        loaded_page = null;
        erase_address = null;
        masked = false;
        busy_polls = 0;
        reading = prng.random().enumValue(Reading);
        commands = 0;
        cut = null;
        cut_row = null;
        is_off = false;
        command_error = null;
        stuck = 0;
        worn = 0;
    }

    pub fn enter_critical_section() struct {
        pub fn leave(_: @This()) void {
            masked = false;
        }
    } {
        std.debug.assert(!masked);
        masked = true;
        section_commands = 0;
        return .{};
    }

    fn index_of(address: usize) usize {
        std.debug.assert(masked and address % 4 == 0 and address >= start);
        return (address - start) / 4;
    }

    pub fn read_word(address: usize) u32 {
        const index = index_of(address);
        const undecided = cells.undecided[index];
        if (undecided == 0) return cells.words[index];
        const random = prng.random();
        const bits: u32 = switch (reading) {
            .by_chance => random.int(u32),
            .mostly_zeros => random.int(u32) & random.int(u32) & random.int(u32) & random.int(u32),
            .mostly_ones => random.int(u32) | random.int(u32) | random.int(u32) | random.int(u32),
            .zeros => 0,
            .ones => 0xffff_ffff,
        };
        return cells.words[index] & ~undecided | bits & undecided;
    }

    /// A second write to a word of the buffer can only clear bits, as in the flash (DS 22.6.4.4).
    pub fn load_word(address: usize, value: u32) void {
        _ = index_of(address);
        std.debug.assert(busy_polls == 0);
        const page = address - address % page_size;
        std.debug.assert(loaded_page == null or loaded_page == page);
        loaded_page = page;
        buffer[address % page_size / 4] &= value;
    }

    pub fn set_address(address: usize) void {
        std.debug.assert(masked and busy_polls == 0);
        erase_address = address;
    }

    pub fn issue(command: flash.Command) void {
        std.debug.assert(masked and busy_polls == 0);
        busy_polls = 3;
        if (command != .clear_page_buffer) {
            section_commands += 1;
            std.debug.assert(section_commands == 1);
            commands += 1;
        }
        if (is_off or command_error != null) return;
        switch (command) {
            .clear_page_buffer => {
                @memset(&buffer, 0xffff_ffff);
                loaded_page = null;
            },
            .write_page => {
                const first = index_of(loaded_page.?);
                const row = first * 4 / row_size;
                cells.writes[row] += 1;
                most_writes = @max(most_writes, cells.writes[row]);
                // DS 37.12.
                std.debug.assert(cells.writes[row] <= 8);
                const effect = take_effect(row, true);
                var turned: [page_size / 4]u32 = undefined;
                for (&turned, buffer, first..) |*bits, value, i| bits.* = ~value & ~stuck & (cells.words[i] | cells.undecided[i]);
                turn(first, &turned, .zeros, effect);
                @memset(&buffer, 0xffff_ffff);
                loaded_page = null;
            },
            .erase_row => {
                const row = (erase_address.? - start) / row_size;
                const first = row * row_size / 4;
                const words = cells.words[first..][0 .. row_size / 4];
                const undecided = cells.undecided[first..][0 .. row_size / 4];
                const effect = take_effect(row, false);
                if (effect == .nothing) return;
                if (effect == .ones_lost) {
                    var ones: [row_size / 4]u32 = undefined;
                    for (&ones, words, undecided) |*bits, word, open_bits| bits.* = word | open_bits;
                    return turn(first, &ones, .zeros, .mixed);
                }
                @memset(words, 0);
                @memset(undecided, 0);
                if (effect == .all_zeros) return;
                turn(first, &@as([row_size / 4]u32, @splat(~worn)), .ones, effect);
                if (effect == .everything) cells.writes[row] = 0;
            },
        }
    }

    fn take_effect(row: usize, is_write: bool) Effect {
        const active = cut orelse return .everything;
        switch (active.at) {
            .command => |command| if (command + 1 != commands) return .everything,
            .write_to_row => |target| if (!is_write or target != row) return .everything,
        }
        is_off = true;
        cut_row = row;
        prng = .init(active.seed);
        return if (is_write) active.effect.of_write() else active.effect;
    }

    fn turn(first: usize, bits: []const u32, to: enum { zeros, ones }, effect: Effect) void {
        const random = prng.random();
        var count: usize = 0;
        for (bits) |word| count += @popCount(word);
        var single = if (count == 0) 0 else random.uintLessThan(usize, count);
        for (bits, first..) |changing, i| {
            var one_bit: u32 = 0;
            var left = changing;
            while (left != 0) : (left &= left - 1) {
                if (single == 0) one_bit = left & (~left +% 1);
                single -%= 1;
            }
            const now_undecided: u32 = changing & switch (effect) {
                .nothing, .everything => 0,
                .begun, .ending => one_bit,
                .mixed => random.int(u32),
                .undecided => 0xffff_ffff,
                .ones_lost, .all_zeros => unreachable,
            };
            const new: u32 = changing & ~now_undecided & switch (effect) {
                .nothing, .begun, .undecided => 0,
                .mixed => random.int(u32),
                .ending, .everything => 0xffff_ffff,
                .ones_lost, .all_zeros => unreachable,
            };
            switch (to) {
                .zeros => cells.words[i] &= ~new,
                .ones => cells.words[i] |= new,
            }
            cells.undecided[i] = cells.undecided[i] & ~new | now_undecided;
        }
    }

    pub fn is_ready() bool {
        if (busy_polls == 0) return true;
        busy_polls -= 1;
        return false;
    }

    pub fn check_status() flash.Error!void {
        std.debug.assert(busy_polls == 0);
        if (is_off) return error.NvmError;
        if (command_error) |err| return err;
    }

    fn memory() *[size]u8 {
        return std.mem.asBytes(&cells.words);
    }
};

const Region = flash.RegionOn(Nvm);
const whole: Region = .{ .start = Nvm.start, .end = Nvm.start + Nvm.size };
const Detector = struct {
    var result: brown_out.CheckError!void = {};

    pub fn check() brown_out.CheckError!void {
        return result;
    }
};
const InternalFlash = adapters.InternalFlashOn(Region, whole, Detector);
const storage: InternalFlash = .{ .options = .{} };

fn numbered(comptime size: usize) [size]u8 {
    var bytes: [size]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 7 + i / page_size);
    return bytes;
}

test "InternalFlash refuses a supply that nothing guards, unless the caller says that something else does" {
    defer Detector.result = {};
    _ = try InternalFlash.init(.{});
    for ([_]brown_out.CheckError{ error.BrownOutDetectorOff, error.BrownOutWithoutReset, error.BrownOutLevelTooLow }) |expected| {
        Detector.result = expected;
        try testing.expectError(expected, InternalFlash.init(.{}));
        _ = try InternalFlash.init(.{ .supply_guard = .elsewhere });
    }
}

test "InternalFlash writes and reads whole units of its region" {
    Nvm.reset();
    const bytes = numbered(256);
    try storage.write(sector_size - 256, &bytes);
    try testing.expectEqualSlices(u8, &bytes, Nvm.memory()[sector_size - 256 ..][0..256]);
    try testing.expect(std.mem.allEqual(u8, Nvm.memory()[0 .. sector_size - 256], 0xff));
    try testing.expect(std.mem.allEqual(u8, Nvm.memory()[sector_size..], 0xff));

    // The buffers of the caller need no alignment.
    var dest: [257]u8 = undefined;
    try storage.read(sector_size - 256, dest[1..]);
    try testing.expectEqualSlices(u8, &bytes, dest[1..]);
    try storage.read(sector_size - 252, dest[1..][0..4]);
    try testing.expectEqualSlices(u8, bytes[4..8], dest[1..5]);
}

test "InternalFlash erases one sector, with interrupts let in between the rows" {
    Nvm.reset();
    @memset(Nvm.memory(), 0);
    // The model checks that no critical section has two commands.
    try storage.erase(sector_size);
    try testing.expectEqual(sector_size / row_size, Nvm.commands);
    try testing.expect(std.mem.allEqual(u8, Nvm.memory()[0..sector_size], 0));
    try testing.expect(std.mem.allEqual(u8, Nvm.memory()[sector_size..][0..sector_size], 0xff));
    try testing.expect(std.mem.allEqual(u8, Nvm.memory()[2 * sector_size ..], 0));
    try testing.expect(!Nvm.masked);
}

test "InternalFlash refuses what is outside, unaligned or too long before it touches the flash" {
    Nvm.reset();
    var bytes: [320]u8 = @splat(0);
    try testing.expectError(error.OutOfRegion, storage.read(Nvm.size, bytes[0..4]));
    try testing.expectError(error.OutOfRegion, storage.read(Nvm.size - 64, bytes[0..68]));
    try testing.expectError(error.OutOfRegion, storage.read(0xffff_fffc, bytes[0..8]));
    try testing.expectError(error.Unaligned, storage.read(2, bytes[0..4]));
    try testing.expectError(error.Unaligned, storage.read(0, bytes[0..6]));
    try testing.expectError(error.TransferTooLarge, storage.read(0, bytes[0..260]));
    try testing.expectError(error.OutOfRegion, storage.write(Nvm.size, bytes[0..64]));
    try testing.expectError(error.OutOfRegion, storage.write(Nvm.size - 64, bytes[0..128]));
    try testing.expectError(error.Unaligned, storage.write(32, bytes[0..64]));
    try testing.expectError(error.Unaligned, storage.write(0, bytes[0..32]));
    try testing.expectError(error.TransferTooLarge, storage.write(0, bytes[0..320]));
    try testing.expectError(error.OutOfRegion, storage.erase(Nvm.size));
    try testing.expectError(error.Unaligned, storage.erase(row_size));
    try testing.expectEqual(0, Nvm.commands);
}

test "InternalFlash writes over whatever a page reads, and does not check the result" {
    Nvm.reset();
    const bytes: [page_size]u8 = @splat(0x3c);
    try storage.write(0, &bytes);
    try storage.write(0, &@as([page_size]u8, @splat(0x5a)));
    try testing.expectEqualSlices(u8, &@as([page_size]u8, @splat(0x18)), Nvm.memory()[0..page_size]);

    // A page write that a cut left undecided settles in the bits that the next one turns to zero.
    Nvm.cut = .{ .at = .{ .command = Nvm.commands }, .effect = .undecided };
    try testing.expectError(error.NvmError, storage.write(page_size, &@as([page_size]u8, @splat(0x0f))));
    Nvm.restart();
    try testing.expectEqual(0xf0f0_f0f0, Nvm.cells.undecided[page_size / 4]);
    try storage.write(page_size, &@as([page_size]u8, @splat(0x3f)));
    try testing.expectEqual(0x3030_3030, Nvm.cells.undecided[page_size / 4]);

    Nvm.stuck = 0x100;
    try storage.write(2 * page_size, &@as([page_size]u8, @splat(0)));
    try testing.expectEqual(1, Nvm.memory()[2 * page_size + 1]);
}

test "InternalFlash passes on what the controller and an erase find" {
    const bytes: [page_size]u8 = @splat(0);
    for ([_]flash.Error{ error.ProgrammingError, error.LockError, error.NvmError }) |expected| {
        Nvm.reset();
        Nvm.command_error = expected;
        try testing.expectError(expected, storage.write(0, &bytes));
        try testing.expectError(expected, storage.erase(0));
        try testing.expect(!Nvm.masked);
    }
    Nvm.reset();
    Nvm.worn = 0x200;
    try testing.expectError(error.VerifyFailed, storage.erase(0));

    // A cut in the third row leaves the rows after it alone.
    Nvm.reset();
    @memset(Nvm.memory(), 0);
    Nvm.cut = .{ .at = .{ .command = 2 }, .effect = .mixed };
    try testing.expectError(error.NvmError, storage.erase(0));
    try testing.expect(std.mem.allEqual(u8, Nvm.memory()[0 .. 2 * row_size], 0xff));
    try testing.expect(std.mem.allEqual(u8, Nvm.memory()[3 * row_size ..], 0));
}

test "program_page wants an erased page and reads the result back" {
    const bytes: [page_size]u8 = @splat(0);
    Nvm.reset();
    try whole.program_page(whole.start, &bytes);
    try testing.expectError(error.NotErased, whole.program_page(whole.start, &bytes));
    try testing.expectEqual(1, Nvm.commands);
    Nvm.stuck = 0x100;
    try testing.expectError(error.VerifyFailed, whole.program_page(whole.start + page_size, &bytes));
    try testing.expect(!Nvm.masked);
}

test "a storage region is above the image, below the end of the flash and made of whole sectors" {
    const image_end = 0x3e000;
    try testing.expectEqual(null, adapters.storage_problem(0x3e000, 0x40000, image_end));
    try testing.expectEqual(null, adapters.storage_problem(0x3f000, 0x3f800, image_end));
    for ([_][2]usize{
        .{ 0x3e000, 0x3e000 }, // empty
        .{ 0x3f000, 0x3e000 },
        .{ 0x3e100, 0x3f000 }, // not at a sector
        .{ 0x3e000, 0x3f700 },
        .{ 0x3e000, 0x40800 }, // beyond the flash
        .{ 0x0000, 0x1000 }, // the bootloader
        .{ 0x3d800, 0x3f000 }, // the last sector of the image
    }) |region| try testing.expect(adapters.storage_problem(region[0], region[1], image_end) != null);
}

const Key = enum(u8) { a, b, c, d, untouched };
const keys = std.enums.values(Key);
const max_value_len = 150;
const store_options: kv_store.Options = .{ .sector_count = sector_count, .max_value_len = max_value_len };

/// The number of the operation that wrote each key, or zero.
const Contents = [keys.len]u32;

fn value_of(key: Key, version: u32, buffer: *[max_value_len]u8) []const u8 {
    var prng: std.Random.DefaultPrng = .init(@as(u64, version) << 8 | @backingInt(key));
    const value = buffer[0 .. 1 + prng.random().uintLessThan(usize, max_value_len)];
    prng.random().bytes(value);
    return value;
}

/// Every seventh one removes its key.
fn change_of(operation: u32) struct { Key, u32 } {
    return .{ @fromBackingInt(@as(u8, @intCast(operation % 4))), if (operation % 7 == 6) 0 else operation + 1 };
}

/// One version of the store in the flash of the model.
fn Subject(comptime Store: type) type {
    return struct {
        var store: Store = undefined;
        var contents: Contents = undefined;

        fn create() !void {
            var buffer: [max_value_len]u8 = undefined;
            Nvm.reset();
            store = .{};
            try store.init(storage);
            try store.store(.untouched, value_of(.untouched, 1, &buffer));
            contents = @splat(0);
            contents[@backingInt(Key.untouched)] = 1;
        }

        fn holds(key: Key, version: u32) !bool {
            var buffer: [max_value_len]u8 = undefined;
            const found = try store.fetch(key, &buffer) orelse return version == 0;
            var expected: [max_value_len]u8 = undefined;
            return version != 0 and std.mem.eql(u8, value_of(key, version, &expected), found);
        }

        fn change(operation: u32) !void {
            var buffer: [max_value_len]u8 = undefined;
            const key, const version = change_of(operation);
            if (version == 0) try store.remove(key) else try store.store(key, value_of(key, version, &buffer));
        }

        /// `check`, and then the change stays once the store has returned.
        fn goes_on_after(operation: u32) !bool {
            _ = check(operation) catch return false;
            try change(operation);
            try reopen(null);
            const key, const version = change_of(operation);
            return holds(key, version);
        }

        fn finish_change(operation: u32) void {
            const key, const version = change_of(operation);
            contents[@backingInt(key)] = version;
        }

        fn reopen(cut: ?Nvm.Cut) !void {
            Nvm.restart();
            Nvm.cut = cut;
            store = .{};
            store.init(storage) catch |err| if (!Nvm.is_off) return err;
        }

        /// After a cut in this change: the store opens, the key in work has its old or its new value, and every key gives the
        /// same answer at each read and after each start. Returns whether it is the new one.
        fn check(operation: u32) !bool {
            const key, const version = change_of(operation);
            try reopen(null);
            const is_new = try holds(key, version);
            for (0..3) |_| {
                for (keys, contents) |other, old| {
                    if (!try holds(other, if (is_new and other == key) version else old)) return error.WrongValue;
                }
                try reopen(null);
            }
            return is_new;
        }
    };
}

const Current = Subject(kv_store.Store(InternalFlash, Key, store_options));

test "without a cut the store writes a row at most four times between erases" {
    try Current.create();
    for (0..60) |operation| {
        try Current.change(@intCast(operation));
        Current.finish_change(@intCast(operation));
        if (operation % 5 == 0) try Current.reopen(null);
    }
    for (keys, Current.contents) |key, version| try testing.expect(try Current.holds(key, version));
    // Every sector has been erased and used again.
    try testing.expect(Current.store.seq > 2 * sector_count);
    try testing.expectEqual(4, Nvm.most_writes);
}

/// Cuts each command of each change with each effect, and then each command of the start after it. Returns how many checks
/// failed.
fn cut_everywhere(comptime S: type, operations: usize) !usize {
    var failures: usize = 0;
    try S.create();
    for (0..operations) |index| {
        const operation: u32 = @intCast(index);
        const before = Nvm.cells;
        try S.reopen(null);
        const first = Nvm.commands;
        try S.change(operation);
        const last = Nvm.commands;
        const after = Nvm.cells;

        for (Nvm.effects, 0..) |effect, effect_index| {
            for (first..last) |command| {
                Nvm.cells = before;
                try S.reopen(null);
                Nvm.cut = .{ .at = .{ .command = command }, .effect = effect, .seed = index << 16 | command };
                try testing.expectError(error.NvmError, S.change(operation));

                const cut_cells = Nvm.cells;
                var second: usize = 0;
                while (true) : (second += 1) {
                    Nvm.cells = cut_cells;
                    const next = Nvm.effects[(effect_index + command + second) % Nvm.effects.len];
                    const was_cut = is_cut: {
                        S.reopen(.{ .at = .{ .command = second }, .effect = next, .seed = command << 8 | second }) catch break :is_cut null;
                        break :is_cut Nvm.is_off;
                    };
                    if (was_cut == null or !try S.goes_on_after(operation)) failures += 1;
                    // The start had no more commands to cut.
                    if (was_cut != true) break;
                }
            }
        }
        Nvm.cells = after;
        try S.reopen(null);
        S.finish_change(operation);
    }
    return failures;
}

test "after two cuts in a row the store gives old or new values that stay" {
    try testing.expectEqual(0, try cut_everywhere(Current, 14));
    // The ring has gone round, so each sector has been cut in use, in a compaction and in its erase.
    try testing.expect(Current.store.seq > sector_count);
    // The model would have stopped at nine.
    try testing.expect(Nvm.most_writes <= 6);
}

test "the model fails a store that does not repair" {
    const Unrepaired = Subject(kv_store.version_1.Store(InternalFlash, Key, store_options));
    try testing.expect(try cut_everywhere(Unrepaired, 12) > 0);
}

test "a long run of changes with cuts keeps every value" {
    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    var cut_count: usize = 0;
    try Current.create();
    for (0..1500) |index| {
        const operation: u32 = @intCast(index);
        const cuts = random.uintLessThan(usize, 3);
        // Most changes have few commands.
        const span: usize = if (random.boolean()) 4 else 24;
        Nvm.cut = if (cuts == 0) null else .{
            .at = .{ .command = Nvm.commands + random.uintLessThan(usize, span) },
            .effect = random.enumValue(Nvm.Effect),
            .seed = random.int(u64),
        };
        Current.change(operation) catch |err| {
            if (!Nvm.is_off) return err;
            cut_count += 1;
            if (cuts == 2) {
                try Current.reopen(.{
                    .at = .{ .command = random.uintLessThan(usize, span) },
                    .effect = random.enumValue(Nvm.Effect),
                    .seed = random.int(u64),
                });
                cut_count += @intFromBool(Nvm.is_off);
            }
            if (try Current.check(operation)) Current.finish_change(operation);
            // The program does not always try again.
            if (random.boolean()) continue;
            try Current.change(operation);
        };
        Current.finish_change(operation);
        if (random.uintLessThan(usize, 8) == 0) try Current.reopen(null);
    }
    for (keys, Current.contents) |key, version| try testing.expect(try Current.holds(key, version));
    try testing.expect(cut_count > 500);
    // DS 37.12. The model checks it at each write, too.
    try testing.expect(Nvm.most_writes <= 8);
}

/// The most writes that a row gets when this many cuts in a row all hit it, and none of them changes a bit.
fn most_writes_after(cut_count: usize) !usize {
    var most: usize = 0;
    try Current.create();
    for (0..36) |index| {
        const operation: u32 = @intCast(index);
        const before = Nvm.cells;
        try Current.reopen(null);
        const first = Nvm.commands;
        try Current.change(operation);
        const last = Nvm.commands;
        const after = Nvm.cells;
        for (first..last) |command| {
            Nvm.cells = before;
            try Current.reopen(null);
            Nvm.most_writes = 0;
            Nvm.cut = .{ .at = .{ .command = command }, .effect = .nothing };
            try testing.expectError(error.NvmError, Current.change(operation));
            const row = Nvm.cut_row.?;
            for (1..cut_count) |_| {
                try Current.reopen(.{ .at = .{ .write_to_row = row }, .effect = .nothing });
                if (!Nvm.is_off) Current.change(operation) catch |err| if (!Nvm.is_off) return err;
            }
            try Current.reopen(null);
            try Current.change(operation);
            most = @max(most, Nvm.most_writes);
        }
        Nvm.cells = after;
        try Current.reopen(null);
        Current.finish_change(operation);
    }
    return most;
}

test "each cut in a row adds at most one write to a row" {
    // DS 37.12 allows eight, which the model checks at each write.
    for (1..5) |cut_count| try testing.expectEqual(4 + cut_count, try most_writes_after(cut_count));
}
