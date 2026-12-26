//! Watches two address ranges with the comparators of the DWT, which records
//! every access of the CPU to them. Section numbers are those of the Armv8-M
//! Architecture Reference Manual, DDI 0553B.z.
const std = @import("std");

/// Both ends belong to the range (E2.1.107).
pub const Range = struct { first: u32, last: u32 };

/// Fields of DWT_FUNCTIONn (D1.2.64).
const Function = packed struct(u32) {
    match: enum(u4) { disabled = 0, address = 0b0100, address_limit = 0b0111, _ } = .disabled,
    action: enum(u2) { match_only = 0, _ } = .match_only,
    _: u4 = 0,
    size: u2 = 0,
    __: u12 = 0,
    matched: bool = false,
    ___: u2 = 0,
    id: u5 = 0,

    fn same_setup(self: Function, other: Function) bool {
        return self.match == other.match and self.action == other.action and self.size == other.size;
    }
};
/// Bits of ID: the comparator can compare data addresses, and be a limit.
const id_address = 0b01000;
const id_limit = 0b10000;

/// IO reaches the registers. It has
/// - `count()`: DWT_CTRL.NUMCOMP;
/// - `read_function(n)`, `write_function(n, word)`: DWT_FUNCTIONn, where a
///   read clears `MATCHED`;
/// - `read_address(n)`, `write_address(n, word)`: DWT_COMPn;
/// - `enable_trace()`, `trace_enabled()`: DEMCR.TRCENA;
/// - `sync()`: a DSB.
pub fn Watch(comptime IO: type) type {
    return struct {
        const Self = @This();
        /// Comparator n compares the start of a range and n + 1 its limit.
        /// Only the first one has a defined `MATCHED` (D1.2.64).
        const comparators = [2]u8{ 0, 2 };
        const address: Function = .{ .match = .address };
        const limit: Function = .{ .match = .address_limit };

        io: IO,
        ranges: [2]Range,

        pub fn arm(io: IO, ranges: [2]Range) error{NoRangeComparators}!Self {
            io.enable_trace();
            if (io.count() < 4) return error.NoRangeComparators;
            for (comparators, ranges) |n, range| {
                const first: Function = @bitCast(io.read_function(n));
                const second: Function = @bitCast(io.read_function(n + 1));
                if (first.id & id_address == 0 or second.id & id_limit == 0) return error.NoRangeComparators;
                io.write_function(n, 0);
                io.write_function(n + 1, 0);
                io.write_address(n, range.first);
                io.write_address(n + 1, range.last);
                // A limit beside a disabled comparator matches nothing. A
                // start without its limit would match one word (B14.2.3).
                io.write_function(n + 1, @bitCast(limit));
                io.write_function(n, @bitCast(address));
            }
            const self: Self = .{ .io = io, .ranges = ranges };
            io.sync();
            for (comparators) |n| _ = io.read_function(n);
            return self;
        }

        /// The ranges that were accessed since the last look. An error means
        /// that the watch has been disturbed and may have missed something.
        pub fn look(self: *const Self) error{Disturbed}![2]bool {
            const io = self.io;
            // A match is visible after a DSB (B14.2.6).
            io.sync();
            var intact = io.trace_enabled();
            var matched: [2]bool = undefined;
            for (comparators, self.ranges, &matched) |n, range, *seen| {
                const first: Function = @bitCast(io.read_function(n));
                const second: Function = @bitCast(io.read_function(n + 1));
                seen.* = first.matched;
                intact = intact and first.same_setup(address) and second.same_setup(limit) and
                    io.read_address(n) == range.first and io.read_address(n + 1) == range.last;
            }
            return if (intact) matched else error.Disturbed;
        }
    };
}

const testing = std.testing;

/// Two pairs of comparators that follow `DWT_DataAddressMatch`.
const Model = struct {
    addresses: [4]u32 = @splat(0xffff_ffff),
    functions: [4]Function = .{
        .{ .id = 0b01011, .matched = true },
        .{ .id = 0b11010, .matched = true },
        .{ .id = 0b01010, .matched = true },
        .{ .id = 0b11010, .matched = true },
    },
    trace: bool = false,
    available: u4 = 4,
    /// Accesses whose match is not visible yet. At first they belong to an
    /// earlier setup.
    pending: [4]bool = @splat(true),

    fn access(self: *Model, address: u32) void {
        if (!self.trace) return;
        for (0..4) |n| {
            if (self.functions[n].match != .address) continue;
            const linked = n + 1 < 4 and self.functions[n + 1].match == .address_limit;
            const inside = address >= self.addresses[n] and address <= self.addresses[n + 1];
            if (if (linked) inside else address & ~@as(u32, 3) == self.addresses[n]) self.pending[n] = true;
        }
    }

    pub fn count(self: *Model) u4 {
        return self.available;
    }

    pub fn read_function(self: *Model, n: u8) u32 {
        defer self.functions[n].matched = false;
        return @bitCast(self.functions[n]);
    }

    pub fn write_function(self: *Model, n: u8, word: u32) void {
        const value: Function = @bitCast(word);
        if (value.match == .address_limit) std.debug.assert(self.functions[n - 1].match == .disabled and
            self.functions[n].id & id_limit != 0);
        if (value.match == .address) std.debug.assert(self.functions[n + 1].match == .address_limit and
            self.addresses[n] < self.addresses[n + 1]);
        self.functions[n].match = value.match;
        self.functions[n].action = value.action;
        self.functions[n].size = value.size;
    }

    pub fn read_address(self: *Model, n: u8) u32 {
        return self.addresses[n];
    }

    pub fn write_address(self: *Model, n: u8, word: u32) void {
        std.debug.assert(self.functions[n].match == .disabled);
        self.addresses[n] = word;
    }

    pub fn enable_trace(self: *Model) void {
        self.trace = true;
    }

    pub fn trace_enabled(self: *Model) bool {
        return self.trace;
    }

    pub fn sync(self: *Model) void {
        for (&self.pending, &self.functions) |*waiting, *function| {
            function.matched = function.matched or waiting.*;
            waiting.* = false;
        }
    }
};

const watched = [2]Range{ .{ .first = 0x5400_0000, .last = 0x5400_7fff }, .{ .first = 0x4c00_0000, .last = 0x4cff_ffff } };

test "each range records its own accesses, from the first to the last byte" {
    var model: Model = .{};
    const watch: Watch(*Model) = try .arm(&model, watched);
    try testing.expectEqual(.{ false, false }, try watch.look());
    for ([_]struct { address: u32, matched: [2]bool }{
        .{ .address = 0x53ff_ffff, .matched = .{ false, false } },
        .{ .address = 0x5400_0000, .matched = .{ true, false } },
        .{ .address = 0x5400_7fff, .matched = .{ true, false } },
        .{ .address = 0x5400_8000, .matched = .{ false, false } },
        .{ .address = 0x4bff_ffff, .matched = .{ false, false } },
        .{ .address = 0x4c00_0044, .matched = .{ false, true } },
        .{ .address = 0x4cff_ffff, .matched = .{ false, true } },
        .{ .address = 0x4d00_0000, .matched = .{ false, false } },
    }) |case| {
        model.access(case.address);
        try testing.expectEqual(case.matched, try watch.look());
        try testing.expectEqual(.{ false, false }, try watch.look());
    }
}

test "a watch that something changed reports no result" {
    for (0..6) |change| {
        var model: Model = .{};
        const watch: Watch(*Model) = try .arm(&model, watched);
        switch (change) {
            0 => model.trace = false,
            1 => model.functions[2].match = .disabled,
            2 => model.functions[3].match = .disabled,
            3 => model.addresses[0] += 4,
            4 => model.addresses[3] -= 4,
            else => model.functions[0].size = 1,
        }
        try testing.expectError(error.Disturbed, watch.look());
    }
}

test "a chip without range comparators is refused" {
    var model: Model = .{ .available = 2 };
    try testing.expectError(error.NoRangeComparators, Watch(*Model).arm(&model, watched));
    model = .{};
    model.functions[3].id = 0b01010;
    try testing.expectError(error.NoRangeComparators, Watch(*Model).arm(&model, watched));
    model = .{};
    model.functions[2].id = 0;
    try testing.expectError(error.NoRangeComparators, Watch(*Model).arm(&model, watched));
}
