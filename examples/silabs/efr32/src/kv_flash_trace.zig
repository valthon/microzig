const std = @import("std");
const kv = @import("kv_store");
const sequence = @import("flash_sequence");

const Model = struct {
    pub const Error = sequence.Error;
    pub const read_size = 4;
    pub const write_size = 4;
    pub const erase_size = 4096;

    words: [2 * erase_size / 4 * 2]u32 = @splat(sequence.erased),
    attempts: [2 * erase_size / 4]u8 = @splat(0),
    fault_target: ?usize = null,
    fail_next: bool = false,
    erases: usize = 0,
    now: u32 = 0,
    elapsed_per_command: u32 = 0,
    last_deadline: Deadline = .{ .start = 0, .budget = 0 },
    /// Time that a job of the Secure Engine still needs.
    job: u32 = 0,
    masked: bool = false,
    settles: usize = 0,
    settle_limit: ?Deadline = null,
    commands: usize = 0,
    locked: bool = false,

    const Deadline = struct { start: u32, budget: u32 };

    pub fn cycles(self: *Model) u32 {
        return self.now;
    }

    pub fn read(self: *Model, offset: u32, bytes: []u8) Error!void {
        for (0..bytes.len / read_size) |i| {
            std.mem.writeInt(u32, bytes[i * read_size ..][0..read_size], self.mapped(2 * offset + 8 * i), .little);
        }
    }

    pub fn write(self: *Model, offset: u32, bytes: []const u8) Error!void {
        try sequence.program_words(self, 2 * offset, bytes, @as(?Deadline, null), 10, 0);
    }

    pub fn erase(self: *Model, offset: u32) Error!void {
        @memset(self.words[2 * offset / 4 ..][0 .. 2 * erase_size / 4], sequence.erased);
        @memset(self.attempts[offset / 4 ..][0 .. erase_size / 4], 0);
        self.erases += 1;
    }

    pub fn mapped(self: *Model, address: usize) u32 {
        return self.words[address / 4];
    }

    pub fn page_locked(self: *Model, _: usize) bool {
        return self.locked;
    }

    pub fn settle(self: *Model, limit: ?Deadline) error{ Timeout, Busy }!void {
        self.settles += 1;
        if (self.masked and self.job != 0) return error.Busy;
        self.settle_limit = limit;
        const left = if (limit) |deadline| deadline.budget -| (self.now -% deadline.start) else self.job;
        self.now +%= @min(self.job, left);
        self.job -|= left;
        if (self.job != 0) return error.Timeout;
    }

    pub fn mutate(self: *Model, address: usize, op: sequence.Operation, limit: Deadline, _: u32) Error!void {
        std.debug.assert(address % 8 == 0);
        if (self.job != 0) @panic("flash command during a job");
        self.commands += 1;
        self.last_deadline = limit;
        self.now +%= @min(self.elapsed_per_command, limit.budget);
        if (self.elapsed_per_command >= limit.budget) return error.Timeout;
        if (op == .erase) return self.erase(@intCast(address / 2));
        self.attempts[address / 8] += 1;
        if (self.attempts[address / 8] > 2) return error.ControllerFault;
        if (self.fail_next) {
            self.fail_next = false;
            self.fault_target = address;
            return error.ControllerFault;
        }
        self.words[address / 4] &= op.program;
    }
};

const Store = kv.Store(*Model, u8, .{ .sector_count = 2, .max_value_len = 4 });

test "KV surfaces an invisible first-open program failure and erases that sector before it is used" {
    var flash: Model = .{ .fail_next = true };
    var original: Store = .{};
    try std.testing.expectError(error.ControllerFault, original.init(&flash));
    const failed = flash.fault_target.?;
    try std.testing.expectEqual(sequence.erased, flash.mapped(failed));

    var reopened: Store = .{};
    try reopened.init(&flash);
    try reopened.store_as(1, @as(u32, 0x12345678));
    var after: Store = .{};
    try after.init(&flash);
    try std.testing.expectEqual(@as(?u32, 0x12345678), try after.fetch_as(1, u32));
    try std.testing.expectEqual(@as(u8, 1), flash.attempts[failed / 8]);
    // One erase for each of the two opens that began the sector.
    try std.testing.expectEqual(@as(usize, 2), flash.erases);
}

test "KV surfaces an invisible append-header program failure and programs the erased unit once more" {
    var flash: Model = .{};
    var original: Store = .{};
    try original.init(&flash);
    try original.store_as(1, @as(u32, 0x11111111));
    const erases = flash.erases;
    flash.fail_next = true;
    try std.testing.expectError(error.ControllerFault, original.store_as(1, @as(u32, 0x22222222)));
    const failed = flash.fault_target.?;
    try std.testing.expectEqual(sequence.erased, flash.mapped(failed));

    var reopened: Store = .{};
    try reopened.init(&flash);
    try std.testing.expectEqual(@as(?u32, 0x11111111), try reopened.fetch_as(1, u32));
    try reopened.store_as(1, @as(u32, 0x22222222));
    var after: Store = .{};
    try after.init(&flash);
    try std.testing.expectEqual(@as(?u32, 0x22222222), try after.fetch_as(1, u32));
    try std.testing.expectEqual(@as(u8, 2), flash.attempts[failed / 8]);
    try std.testing.expectEqual(erases, flash.erases);
}

test "packing programs over any word, skips all-ones and leaves the upper half erased" {
    var flash: Model = .{};
    try flash.write(0, &.{ 0xff, 0xff, 0xff, 0xff, 0x78, 0x56, 0x34, 0x12 });
    try std.testing.expectEqualSlices(u32, &.{ sequence.erased, sequence.erased, 0x12345678, sequence.erased }, flash.words[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1 }, flash.attempts[0..2]);
    try flash.write(0, &.{ 0xff, 0xff, 0xff, 0xff, 0x0f, 0x0f, 0x0f, 0x0f });
    try std.testing.expectEqualSlices(u32, &.{ sequence.erased, sequence.erased, 0x0204_0608, sequence.erased }, flash.words[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 2 }, flash.attempts[0..2]);
}

test "MSC starts each word with its own budget and caps it at the caller deadline" {
    const words: [12]u8 = @splat(0x42);
    var stalled: Model = .{ .elapsed_per_command = 20 };
    try std.testing.expectError(error.Timeout, stalled.write(0, &words));
    try std.testing.expectEqual(@as(u32, 10), stalled.now);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, stalled.attempts[0..3]);

    var fresh: Model = .{ .now = 100, .elapsed_per_command = 8 };
    try fresh.write(0, &words);
    try std.testing.expectEqual(Model.Deadline{ .start = 116, .budget = 10 }, fresh.last_deadline);

    var bounded: Model = .{ .now = 0xffff_fff8, .elapsed_per_command = 8 };
    const call: ?Model.Deadline = .{ .start = bounded.now, .budget = 13 };
    try std.testing.expectError(error.Timeout, sequence.program_words(&bounded, 0, &words, call, 10, 0));
    try std.testing.expectEqual(Model.Deadline{ .start = 0, .budget = 5 }, bounded.last_deadline);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0 }, bounded.attempts[0..3]);
    try std.testing.expectError(error.Timeout, sequence.issue(&bounded, 0, .erase, call, 50, 0));
    try std.testing.expectEqual(@as(usize, 0), bounded.erases);

    try sequence.issue(&bounded, 0, .erase, @as(?Model.Deadline, null), 50, 0);
    try std.testing.expectEqual(Model.Deadline{ .start = 5, .budget = 50 }, bounded.last_deadline);
    try std.testing.expectEqual(@as(usize, 1), bounded.erases);
}

test "a job is waited for before the first flash command, without a limit if the caller has none" {
    for ([_]bool{ false, true }) |erase| {
        var flash: Model = .{ .job = 1_000 };
        const words: [8]u8 = @splat(0x42);
        if (erase)
            try sequence.erase_page(&flash, 0, @as(?Model.Deadline, null), 10, 0)
        else
            try sequence.program_words(&flash, 0, &words, @as(?Model.Deadline, null), 10, 0);
        try std.testing.expectEqual(@as(usize, 1), flash.settles);
        try std.testing.expectEqual(@as(?Model.Deadline, null), flash.settle_limit);
        try std.testing.expectEqual(@as(u32, 1_000), flash.now);
        try std.testing.expectEqual(@as(usize, if (erase) 1 else 2), flash.commands);
    }
    var flash: Model = .{ .job = 1_000 };
    try sequence.program_words(&flash, 0, &.{}, @as(?Model.Deadline, null), 10, 0);
    // Nothing to program.
    const ones: [8]u8 = @splat(0xff);
    try sequence.program_words(&flash, 0, &ones, @as(?Model.Deadline, null), 10, 0);
    try std.testing.expectEqual(@as(usize, 0), flash.settles);
}

test "a job that outlasts the caller's deadline stops the call before the first flash command" {
    const words: [8]u8 = @splat(0x42);
    for ([_]bool{ false, true }) |erase| {
        var flash: Model = .{ .job = 1_000, .now = 0xffff_fff8 };
        flash.words[5] = 7;
        const before = flash.words;
        const call: ?Model.Deadline = .{ .start = flash.now, .budget = 400 };
        const result = if (erase)
            sequence.erase_page(&flash, 0, call, 10, 0)
        else
            sequence.program_words(&flash, 0, &words, call, 10, 0);
        try std.testing.expectError(error.Timeout, result);
        try std.testing.expectEqual(@as(usize, 0), flash.commands);
        try std.testing.expectEqualSlices(u32, &before, &flash.words);
        // The job has only used up the caller's time.
        try std.testing.expectEqual(@as(u32, 600), flash.job);
        try std.testing.expectEqual(@as(u32, 392), flash.now);
    }
    // A job that ends in time leaves the rest of it to the flash command.
    var flash: Model = .{ .job = 395 };
    try sequence.erase_page(&flash, 0, @as(?Model.Deadline, .{ .start = 0, .budget = 400 }), 10, 0);
    try std.testing.expectEqual(Model.Deadline{ .start = 395, .budget = 5 }, flash.last_deadline);
}

test "a job that cannot be waited for stops the call before the first flash command" {
    const words: [8]u8 = @splat(0x42);
    for ([_]bool{ false, true }) |erase| {
        var flash: Model = .{ .job = 1_000, .masked = true };
        const none: ?Model.Deadline = null;
        const result = if (erase)
            sequence.erase_page(&flash, 0, none, 10, 0)
        else
            sequence.program_words(&flash, 0, &words, none, 10, 0);
        try std.testing.expectError(error.Busy, result);
        try std.testing.expectEqual(@as(usize, 0), flash.commands);
    }
}

test "a locked page is refused without a wait" {
    var flash: Model = .{ .job = 1_000, .locked = true };
    try std.testing.expectError(error.Locked, sequence.erase_page(&flash, 0, @as(?Model.Deadline, null), 10, 0));
    try std.testing.expectEqual(@as(usize, 0), flash.settles);
}
