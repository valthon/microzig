//! Watchdog recovery workload and its separate, append-only verdict journal.
const std = @import("std");
const microzig = @import("microzig");
const kv_store_costs = @import("kv_store_costs.zig");
const kv_store = microzig.drivers.kv_store;

pub const cycles = 12;
pub const store_sectors = 2;
/// The most regions that a board can measure: its first ones.
const max_regions = 2;

const Key = enum(u8) { first, second, present, absent };
const Operation = enum { store, remove, purge, upgrade };
const guard_value: u32 = 0x35bca7d1;

const Trial = struct {
    operation: Operation,
    key: Key,
    new: u4,

    fn changes_key(self: Trial) bool {
        return self.operation == .store or self.operation == .remove;
    }
};

fn trial(index: usize) Trial {
    // The first half starts from an erased region, the second one from a store of version 1.
    if (index == cycles / 2) return .{ .operation = .upgrade, .key = .first, .new = 0 };
    const key: Key = if ((index / 3) % 2 == 0) .first else .second;
    return switch (index % 3) {
        0 => .{ .operation = .store, .key = key, .new = @intCast(index + 2) },
        1 => .{ .operation = .remove, .key = key, .new = 0 },
        else => .{ .operation = .purge, .key = key, .new = 0 },
    };
}

fn value(token: u4) ?u32 {
    return if (token == 0) null else @as(u32, token) * 0x1020304;
}

const magic = 0x4b57;
const Checkpoint = packed struct(u32) {
    first: u4,
    second: u4,
    index: u8,
    tag: u16 = magic,
};

const Resume = struct {
    check: Checkpoint,
    seed: u32,
};

pub const Boot = enum {
    pin_or_power_on,
    cut_watchdog,
    uf2_return,
    other,
};

const Crc32 = std.hash.Crc32;

pub fn mapped_image_crc(start: usize, end: usize) u32 {
    const image: [*]const u8 = @ptrFromInt(start);
    return Crc32.hash(image[0 .. end - start]);
}

pub const Startup = struct {
    boot: Boot,
    raw_reset: u64,
    image_crc: u32,
};

const Failure = struct {
    const code_capacity = 56;
    code: [code_capacity]u8 = @splat(0),
    len: u8,

    fn init(cause: anyerror) Failure {
        const name = @errorName(cause);
        var result: Failure = .{ .len = @intCast(@min(name.len, code_capacity)) };
        @memcpy(result.code[0..result.len], name[0..result.len]);
        return result;
    }
};

pub const Verdict = struct {
    passed: usize = 0,
    failed: u8 = 0,
    failure: ?Failure = null,
    replayed: bool = false,

    pub fn fail(passed: usize, cause: anyerror) Verdict {
        return .{ .passed = passed, .failed = 1, .failure = .init(cause) };
    }

    pub fn detail(self: *const Verdict) []const u8 {
        return if (self.failure) |*failure| failure.code[0..failure.len] else "complete";
    }

    pub fn report(self: Verdict, comptime log: anytype) void {
        const prefix = if (self.replayed) "REPLAY " else "";
        if (self.failed != 0) {
            log("SELFTEST kv_store_reset {s}FAIL pass={d} fail={d} error={s}", .{
                prefix, self.passed, self.failed, self.detail(),
            });
        } else {
            log("SELFTEST kv_store_reset {s}PASS pass={d} fail=0", .{ prefix, self.passed });
        }
    }
};

pub const Report = struct {
    boot: Boot,
    raw_reset: u64,
    journal: ?std.meta.Tag(JournalState),
    verdict: Verdict,
    /// Empty in a replay: the journal keeps the verdict only.
    costs: [max_regions]kv_store_costs.Costs = @splat(.{}),

    fn log_startup(self: Report, comptime log: anytype) void {
        const matched = if (self.journal) |journal| switch (journal) {
            .empty => "n/a",
            .stale, .failed_without_start => "false",
            else => "true",
        } else "n/a";
        log("KV reset boot={t} raw_reset=0x{x} journal={s} image_crc_matched={s}", .{
            self.boot, self.raw_reset, if (self.journal) |journal| @tagName(journal) else "unavailable", matched,
        });
    }

    pub fn report(self: Report, comptime log: anytype) void {
        self.log_startup(log);
        for (self.costs) |costs| costs.report(log);
        self.verdict.report(log);
    }
};

pub fn setup_failed(boot: Boot, raw_reset: u64, cause: anyerror) Report {
    return .{ .boot = boot, .raw_reset = raw_reset, .journal = null, .verdict = .fail(0, cause) };
}

pub fn erase_journal(journal: anytype) !void {
    try journal.erase(0);
    // Confirm the erase before rebooting or reusing any journal slot.
    const Flash = @TypeOf(journal);
    var bytes: [std.mem.alignForward(usize, 16, Flash.write_size)]u8 = undefined;
    var offset: u32 = 0;
    while (offset < Flash.erase_size) : (offset += bytes.len) {
        try journal.read(offset, &bytes);
        if (!std.mem.allEqual(u8, &bytes, 0xff)) return error.JournalEraseFailed;
    }
}

const JournalState = union(enum) {
    empty,
    stale,
    started,
    active: Resume,
    complete,
    failed: Verdict,
    failed_without_start: Verdict,
    invalid,
};

/// Board.exercise invokes session.exercise for each region in order, and then session.measure for
/// each that it measures. An error from any region poisons the run, even between cuts.
pub fn run(comptime Board: type, journal: anytype, startup: Startup, context: anytype) Report {
    var session: Session(@TypeOf(journal), Board.region_count) = .{ .journal = journal };
    const state = session.scan(startup.image_crc) catch |err| {
        const report = setup_failed(startup.boot, startup.raw_reset, err);
        session.persist_failure(Board, startup.image_crc, report.verdict);
        return report;
    };
    var report: Report = .{
        .boot = startup.boot,
        .raw_reset = startup.raw_reset,
        .journal = std.meta.activeTag(state),
        .verdict = .{},
    };
    report.log_startup(Board.log);
    report.verdict = execute(Board, &session, startup, state, context) catch |err| blk: {
        const verdict: Verdict = .fail(session.passed, err);
        session.persist_failure(Board, startup.image_crc, verdict);
        break :blk verdict;
    };
    report.costs = session.costs;
    return report;
}

fn execute(comptime Board: type, session: anytype, startup: Startup, state: JournalState, context: anytype) !Verdict {
    if (try session.start(Board, startup, state)) |verdict| return verdict;
    try Board.exercise(session, context);
    if (session.passed != Board.region_count * cycles) return error.IncompleteRun;
    try session.append(session.passed, .{ 0, 0 });
    return .{ .passed = session.passed };
}

fn Session(comptime JournalFlash: type, comptime region_count: usize) type {
    const total = region_count * cycles;
    const entry_size = std.mem.alignForward(usize, 16, JournalFlash.write_size);
    const failure_size = std.mem.alignForward(usize, 8 + Failure.code_capacity, entry_size);
    const checkpoints_offset = entry_size + failure_size;
    const start_tag: u32 = 0x4b565331;
    const image_bound_failure: u8 = 0xfe;
    comptime std.debug.assert(total <= 255 and checkpoints_offset + (total + 1) * entry_size <= JournalFlash.erase_size);
    comptime std.debug.assert(JournalFlash.erase_size % entry_size == 0);
    const Entry = [entry_size]u8;

    return struct {
        const Self = @This();

        journal: JournalFlash,
        passed: usize = 0,
        checkpoint: ?Resume = null,
        seed: u32 = 0,
        costs: [max_regions]kv_store_costs.Costs = @splat(.{}),

        fn scan(self: Self, image_crc: u32) JournalFlash.Error!JournalState {
            var entry: Entry = undefined;
            try self.journal.read(0, &entry);
            const matched = std.mem.eql(u8, &entry, &start_record(image_crc));
            const blank_start = std.mem.allEqual(u8, &entry, 0xff);
            var failure: [failure_size]u8 = undefined;
            try self.journal.read(entry_size, &failure);
            const blank_failure = std.mem.allEqual(u8, &failure, 0xff);
            if (!blank_failure) {
                const code = failure[8..][0..Failure.code_capacity];
                const checksum = std.mem.readInt(u32, failure[0..4], .little);
                const crc = Crc32.hash(failure[4..]);
                // Image-bound failures can be replayed even if the start slot
                // could not be repaired. Older records rely on a matching start.
                const valid_checksum = switch (failure[7]) {
                    image_bound_failure => checksum == (crc ^ image_crc),
                    0xff => matched and checksum == crc,
                    else => false,
                };
                if (valid_checksum and failure[4] <= total and failure[5] == 1 and
                    failure[6] > 0 and failure[6] <= code.len)
                {
                    const verdict: Verdict = .{
                        .passed = failure[4],
                        .failed = failure[5],
                        .failure = .{ .code = code.*, .len = failure[6] },
                        .replayed = true,
                    };
                    return if (matched) .{ .failed = verdict } else .{ .failed_without_start = verdict };
                }
                // A partially programmed FAIL record also latches failure.
                if (matched) {
                    var verdict: Verdict = .fail(0, error.InvalidFailureRecord);
                    verdict.replayed = true;
                    return .{ .failed = verdict };
                }
            }
            if (!matched) {
                if (!blank_start or !blank_failure) return .stale;
                // A legacy journal or interrupted erase can have data after
                // the blank records. Check the entire sector before reuse.
                var offset: u32 = checkpoints_offset;
                while (offset < JournalFlash.erase_size) : (offset += entry_size) {
                    try self.journal.read(offset, &entry);
                    if (!std.mem.allEqual(u8, &entry, 0xff)) return .stale;
                }
                return .empty;
            }

            var latest: ?Resume = null;
            var gap = false;
            for (0..(JournalFlash.erase_size - checkpoints_offset) / entry_size) |index| {
                try self.journal.read(checkpoint_offset(index), &entry);
                if (std.mem.allEqual(u8, &entry, 0xff)) {
                    gap = true;
                    continue;
                }
                if (gap or index > total) return .invalid;
                const encoded = std.mem.readInt(u32, entry[0..4], .little);
                const check: Checkpoint = @bitCast(encoded);
                const seed = std.mem.readInt(u32, entry[8..12], .little);
                if (check.tag != magic or check.index != index or
                    std.mem.readInt(u32, entry[4..8], .little) != ~encoded or
                    std.mem.readInt(u32, entry[12..16], .little) != ~seed or
                    !std.mem.allEqual(u8, entry[16..], 0xff))
                    return .invalid;
                if (latest) |previous| if (seed != previous.seed) return .invalid;
                latest = .{ .check = check, .seed = seed };
            }
            const last = latest orelse return .started;
            return if (last.check.index == total) .complete else .{ .active = last };
        }

        fn start_record(image_crc: u32) Entry {
            var entry: Entry = @splat(0xff);
            std.mem.writeInt(u32, entry[0..4], start_tag, .little);
            std.mem.writeInt(u32, entry[4..8], ~start_tag, .little);
            std.mem.writeInt(u32, entry[8..12], image_crc, .little);
            std.mem.writeInt(u32, entry[12..16], ~image_crc, .little);
            return entry;
        }

        fn start(self: *Self, comptime Board: type, startup: Startup, state: JournalState) !?Verdict {
            switch (state) {
                .active => |last| {
                    self.passed = last.check.index;
                    if (startup.boot != .cut_watchdog) return error.ExpectedWatchdogReset;
                    self.checkpoint = last;
                    self.seed = last.seed;
                    return null;
                },
                .complete, .failed, .failed_without_start, .invalid => {
                    if (startup.boot != .pin_or_power_on) switch (state) {
                        .complete => return .{ .passed = total, .replayed = true },
                        .failed, .failed_without_start => |verdict| return verdict,
                        else => return error.InvalidCheckpoint,
                    };
                    try erase_journal(self.journal);
                },
                .stale => try erase_journal(self.journal),
                .empty, .started => {},
            }
            if (state != .started) try self.write_verified(0, &start_record(startup.image_crc));
            self.seed = try Board.seed();
            Board.log("KV reset seed=0x{x}", .{self.seed});
            return null;
        }

        fn persist_failure(self: Self, comptime Board: type, image_crc: u32, verdict: Verdict) void {
            const start_error: ?(JournalFlash.Error || error{JournalWriteFailed}) =
                if (self.ensure_start_record(image_crc)) |_| null else |err| err;
            // An image-bound failure can survive even if the start slot
            // could not be restored.
            self.latch_failure(image_crc, verdict) catch |err| {
                if (start_error) |cause| Board.log("KV reset could not restore start record: {s}", .{@errorName(cause)});
                Board.log("KV reset could not persist {s}: {s}", .{ verdict.detail(), @errorName(err) });
            };
        }

        fn ensure_start_record(self: Self, image_crc: u32) !void {
            const expected = start_record(image_crc);
            var observed: Entry = undefined;
            if (self.journal.read(0, &observed)) |_| {
                if (std.mem.eql(u8, &observed, &expected)) return;
            } else |_| {
                // The initial read failed. Try programming and verifying anyway.
            }
            try self.write_verified(0, &expected);
        }

        fn latch_failure(self: Self, image_crc: u32, verdict: Verdict) !void {
            const failure = verdict.failure.?;
            var entry: [failure_size]u8 = @splat(0xff);
            entry[4] = @intCast(verdict.passed);
            entry[5] = verdict.failed;
            entry[6] = failure.len;
            entry[7] = image_bound_failure;
            @memcpy(entry[8..][0..Failure.code_capacity], &failure.code);
            std.mem.writeInt(u32, entry[0..4], Crc32.hash(entry[4..]) ^ image_crc, .little);
            try self.write_verified(entry_size, &entry);
        }

        fn checkpoint_offset(index: usize) u32 {
            return @intCast(checkpoints_offset + index * entry_size);
        }

        fn append(self: Self, index: usize, expected: [2]u4) !void {
            const encoded: u32 = @bitCast(Checkpoint{
                .first = expected[0],
                .second = expected[1],
                .index = @intCast(index),
            });
            var entry: Entry = @splat(0xff);
            std.mem.writeInt(u32, entry[0..4], encoded, .little);
            std.mem.writeInt(u32, entry[4..8], ~encoded, .little);
            std.mem.writeInt(u32, entry[8..12], self.seed, .little);
            std.mem.writeInt(u32, entry[12..16], ~self.seed, .little);
            try self.write_verified(checkpoint_offset(index), &entry);
        }

        fn write_verified(self: Self, offset: u32, data: anytype) !void {
            try self.journal.write(offset, data);
            var observed: @TypeOf(data.*) = undefined;
            try self.journal.read(offset, &observed);
            if (!std.mem.eql(u8, data, &observed)) return error.JournalWriteFailed;
        }

        pub fn exercise(self: *Self, comptime Board: type, flash: anytype, region: usize, name: []const u8) !void {
            const start_index = region * cycles;
            const end_index = start_index + cycles;
            if (self.passed >= end_index) return;
            const Flash = @TypeOf(flash);
            const CutFlash = Interruptible(Flash, Board);
            const options: kv_store.Options = .{ .sector_count = store_sectors, .max_value_len = @sizeOf(u32) };
            const Store = kv_store.Store(*CutFlash, Key, options);
            const OldStore = kv_store.version_1.Store(*CutFlash, Key, options);
            var backend: CutFlash = .{ .flash = flash };
            var store: Store = .{};
            var expected: [2]u4 = .{ 1, 1 };
            if (self.checkpoint) |last| {
                const opened = try kv_store_costs.measure_open(Board, &backend, &store);
                expected = .{ last.check.first, last.check.second };
                const index = self.passed;
                const attempted = trial(index - start_index);
                const cut = plan(Flash, self.seed, index, expected);
                // A cut between operations leaves whole ones, so the plan says what is left to do.
                if (!Board.arm_before_io and cut.repair != (opened.programs + opened.erases != 0)) {
                    Board.log("KV reset {s} open after cut: programs={d} erases={d} repair_expected={}", .{
                        name, opened.programs, opened.erases, cut.repair,
                    });
                    return error.UnexpectedRepair;
                }
                for ([_]Key{ .first, .second, .present, .absent }) |key| {
                    const got = try store.fetch_as(key, u32);
                    const before = switch (key) {
                        .first, .second => value(expected[@backingInt(key)]),
                        .present => guard_value,
                        .absent => null,
                    };
                    const changed = attempted.changes_key() and attempted.key == key;
                    const after = if (changed) value(attempted.new) else before;
                    const outcome: Outcome = if (!changed)
                        .old
                    else if (cut.commit_unit and @hasDecl(Board, "cuts_inside_programs") and Board.cuts_inside_programs)
                        .either
                    else
                        cut.outcome();
                    if (!outcome.accepts(before, after, got)) {
                        Board.log("KV reset {s} key={t} expected={t} old={?x} new={?x} got={?x}", .{
                            name, key, outcome, before, after, got,
                        });
                        return error.UnexpectedValue;
                    }
                    if (changed and got == after) expected[@backingInt(key)] = attempted.new;
                }
                self.checkpoint = null;
                self.passed += 1;
                Board.log("KV reset {s} verified cycle={d}", .{ name, self.passed - start_index });
                opened.print(Board.log, name, "open_after_cut");
                if (self.passed == end_index) return;
            } else {
                // Over what an earlier run left, and then over nothing.
                try store.format(&backend);
                try erase_store(&backend);
                try fill(&store, &backend);
            }

            const index = self.passed;
            const next = trial(index - start_index);
            if (next.operation == .remove and expected[@backingInt(next.key)] == 0) {
                try store.store_as(next.key, value(1).?);
                expected[@backingInt(next.key)] = 1;
            }
            switch (next.operation) {
                // The purge leaves nothing for the append to compact, so its cut is in the item. That of a
                // purge is in the compaction itself.
                .store, .remove => try store.purge(),
                .purge => {},
                .upgrade => {
                    expected = .{ 1, 1 };
                    try erase_store(&backend);
                    var old: OldStore = .{};
                    try fill(&old, &backend);
                    try old.store(.absent, std.mem.asBytes(&guard_value));
                    try old.remove(.absent);
                },
            }

            try self.append(index, expected);
            const cut = plan(Flash, self.seed, index, expected);
            Board.log("KV reset {s} ARM cycle={d} op={t} {s}={d} timeout_us={d}", .{
                name, index - start_index + 1, next.operation, if (cut.erase) "erase" else "program", cut.ordinal, cut.delay_us,
            });
            backend.cut = cut;
            const operation = switch (next.operation) {
                .store => store.store_as(next.key, value(next.new).?),
                .remove => store.remove(next.key),
                .purge => store.purge(),
                .upgrade => store.init(&backend),
            };
            operation catch |err| {
                if (backend.armed_io_failed) return error.ArmedFlashOperationFailed;
                return err;
            };
            return error.CutPointNotReached;
        }

        /// What the store costs in the region, once every cut is done. Leaves the region erased.
        pub fn measure(self: *Self, comptime Board: type, flash: anytype, region: usize, name: []const u8) !void {
            if (self.passed != total) return error.IncompleteRun;
            var backend: Interruptible(@TypeOf(flash), Board) = .{ .flash = flash };
            std.debug.assert(region < max_regions);
            self.costs[region].name = name;
            try kv_store_costs.run(Board, &backend, store_sectors, &self.costs[region]);
        }

        fn erase_store(backend: anytype) !void {
            for (0..store_sectors) |sector| try backend.erase(@intCast(sector * @TypeOf(backend.*).erase_size));
        }

        fn fill(store: anytype, backend: anytype) !void {
            try store.init(backend);
            try store.store(.first, std.mem.asBytes(&value(2).?));
            try store.store(.first, std.mem.asBytes(&value(1).?));
            try store.store(.second, std.mem.asBytes(&value(1).?));
            try store.store(.present, std.mem.asBytes(&guard_value));
        }
    };
}

const Outcome = enum {
    old,
    new,
    /// The cut fell inside the program of the commit unit.
    either,

    fn accepts(outcome: Outcome, before: ?u32, after: ?u32, got: ?u32) bool {
        return switch (outcome) {
            .old => got == before,
            .new => got == after,
            .either => got == before or got == after,
        };
    }
};

const Cut = struct {
    erase: bool,
    ordinal: usize,
    delay_us: u32,
    /// The commit unit is programmed by then.
    committed: bool,
    commit_unit: bool,
    /// After a cut between operations the open has something to write.
    repair: bool,

    fn outcome(cut: Cut) Outcome {
        return if (cut.committed) .new else .old;
    }
};

fn plan(comptime Flash: type, seed: u32, index: usize, expected: [2]u4) Cut {
    const local = index % cycles;
    const op = trial(local).operation;
    var prng = std.Random.DefaultPrng.init((@as(u64, seed) << 32) | index);
    const random = prng.random();
    const erase = switch (op) {
        .store, .remove => false,
        .purge => (local / 3) % 2 == 0,
        .upgrade => random.uintLessThan(u8, 4) == 0,
    };

    // An append is the item, header first, then the commit unit and the proof unit. A compaction of
    // Store writes the marker, all live items (the guard is always present) and the three slots. The
    // slots of two sectors take four bytes each. The upgrade confirms the marker of version 1 and then
    // compacts the one sector that holds data.
    comptime std.debug.assert(Flash.write_size >= 4);
    const live_units = units(Flash, 8 + @sizeOf(Key) + @sizeOf(u32));
    const tombstone_units = units(Flash, 8 + @sizeOf(Key));
    const candidates = switch (op) {
        .store => live_units + 2,
        .remove => tombstone_units + 2,
        .purge, .upgrade => units(Flash, 16) + live_units * (1 + @as(usize, @intFromBool(expected[0] != 0)) +
            @as(usize, @intFromBool(expected[1] != 0))) + 3 + @as(usize, @intFromBool(op == .upgrade)),
    };
    const ordinal: usize = if (erase) 0 else switch (local) {
        0 => 0,
        1 => candidates - 3,
        4 => candidates - 2,
        3, 5 => candidates - 1,
        else => random.uintLessThan(usize, candidates),
    };
    return .{
        .erase = erase,
        .ordinal = ordinal,
        // nRF52840 PS v1.11 §§6.36 (WDT), 4.3 (NVMC) and 6.19 (QSPI).
        // The erase sweep can overlap an erase. The program sweep cannot
        // interrupt an internal word program. See docs/design/kv-store.md.
        .delay_us = random.intRangeAtMost(u32, 500, if (erase) 16_000 else 3_000),
        .committed = ordinal >= candidates - 2,
        .commit_unit = ordinal == candidates - 2,
        .repair = if (erase) op == .upgrade else ordinal != candidates - 1,
    };
}

fn units(comptime Flash: type, size: usize) usize {
    return std.mem.alignForward(usize, size, Flash.write_size) / Flash.write_size;
}

fn Interruptible(comptime Flash: type, comptime Board: type) type {
    return struct {
        pub const Error = Flash.Error || Board.WatchdogError || error{WatchdogDidNotReset};
        pub const write_size = Flash.write_size;
        pub const read_size = Flash.read_size;
        pub const erase_size = Flash.erase_size;
        pub const v1_write_size = if (@hasDecl(Flash, "v1_write_size")) Flash.v1_write_size else Flash.write_size;

        const Self = @This();

        flash: Flash,
        cut: ?Cut = null,
        armed_io_failed: bool = false,
        programs: u32 = 0,
        erases: u32 = 0,
        first_program: ?u32 = null,
        /// The offset of a byte that reads inverted.
        inverted: ?u32 = null,

        pub fn read(self: *Self, offset: u32, dest: []u8) Error!void {
            try self.flash.read(offset, dest);
            if (self.inverted) |at| {
                if (at >= offset and at - offset < dest.len) dest[at - offset] ^= 0xff;
            }
        }

        pub fn write(self: *Self, offset: u32, data: []const u8) Error!void {
            self.programs += 1;
            if (self.first_program == null) self.first_program = offset;
            const delay = self.cut_delay(false);
            if (Board.arm_before_io) if (delay) |us| try Board.arm(us);
            self.flash.write(offset, data) catch |err| {
                if (Board.arm_before_io and delay != null) self.note_io_failure();
                return err;
            };
            if (delay) |us| {
                if (!Board.arm_before_io) try Board.arm(us);
                return Board.wait_for_reset();
            }
        }

        pub fn erase(self: *Self, offset: u32) Error!void {
            self.erases += 1;
            const delay = self.cut_delay(true);
            if (delay) |us| {
                try Board.arm(us);
                if (!Board.arm_before_io) return Board.wait_for_reset();
            }
            self.flash.erase(offset) catch |err| {
                if (Board.arm_before_io and delay != null) self.note_io_failure();
                return err;
            };
            if (delay != null) return Board.wait_for_reset();
        }

        fn note_io_failure(self: *Self) void {
            // A running watchdog may reset the CPU while it writes the FAIL
            // record. The XIAO's retained word carries the failure across it.
            Board.record_io_failure();
            self.armed_io_failed = true;
        }

        fn cut_delay(self: *Self, erasing: bool) ?u32 {
            const cut = if (self.cut) |*cut| cut else return null;
            if (cut.erase != erasing) return null;
            if (cut.ordinal != 0) {
                cut.ordinal -= 1;
                return null;
            }
            return cut.delay_us;
        }
    };
}

const TestJournal = struct {
    const Error = error{};
    const write_size = 4;
    const erase_size = 512;
    const Fault = enum { none, erase, start_write, all_writes };

    bytes: *[erase_size]u8,
    erases: *usize,
    fault: Fault = .none,

    fn read(self: TestJournal, offset: u32, dest: []u8) Error!void {
        @memcpy(dest, self.bytes[offset..][0..dest.len]);
    }

    fn write(self: TestJournal, offset: u32, data: []const u8) Error!void {
        if (self.fault == .all_writes) return;
        const count = if (self.fault == .start_write and offset == 0) data.len / 2 else data.len;
        for (self.bytes[offset..][0..count], data[0..count]) |*dest, byte| dest.* &= byte;
    }

    fn erase(self: TestJournal, offset: u32) Error!void {
        std.debug.assert(offset == 0);
        self.erases.* += 1;
        if (self.fault != .erase) @memset(self.bytes, 0xff);
    }
};

const TestBoard = struct {
    const region_count = 1;
    var report_buf: [128]u8 = undefined;
    var report_line: []const u8 = "";
    var startup_buf: [128]u8 = undefined;
    var startup_line: []const u8 = "";

    fn exercise(session: anytype, fail: bool) !void {
        if (fail) {
            session.passed = 3;
            return error.UnexpectedValue;
        }
        for (0..cycles) |index| try session.append(index, .{ 1, 1 });
        session.passed = cycles;
    }

    fn log(comptime fmt: []const u8, args: anytype) void {
        if (comptime std.mem.startsWith(u8, fmt, "KV reset boot=")) {
            startup_line = std.fmt.bufPrint(&startup_buf, fmt, args) catch unreachable;
        } else {
            report_line = std.fmt.bufPrint(&report_buf, fmt, args) catch unreachable;
        }
    }

    fn seed() error{}!u32 {
        return 123;
    }

    fn boot(journal: TestJournal, class: Boot, crc: u32, fail: bool) Verdict {
        const report = run(TestBoard, journal, .{ .boot = class, .raw_reset = 0, .image_crc = crc }, fail);
        startup_line = "";
        report.report(log);
        return report.verdict;
    }
};

test "journal boot policy and verdict reporting" {
    const crc = 0x12345678;
    var bytes: [TestJournal.erase_size]u8 = @splat(0xff);
    var erases: usize = 0;
    const journal: TestJournal = .{ .bytes = &bytes, .erases = &erases };
    for ([_]bool{ false, true }) |fail| {
        @memset(&bytes, 0xff);
        const first = TestBoard.boot(journal, .pin_or_power_on, crc, fail);
        try std.testing.expect(!first.replayed);
        try std.testing.expectEqualStrings(
            "KV reset boot=pin_or_power_on raw_reset=0x0 journal=empty image_crc_matched=n/a",
            TestBoard.startup_line,
        );
        try std.testing.expectEqual(@as(u8, @intFromBool(fail)), first.failed);
        const finished = bytes;
        for (std.enums.values(Boot)) |class| {
            bytes = finished;
            erases = 0;
            const same = TestBoard.boot(journal, class, crc, false);
            if (class == .pin_or_power_on) {
                try std.testing.expect(!same.replayed);
                try std.testing.expectEqual(cycles, same.passed);
                try std.testing.expectEqual(1, erases);
            } else {
                try std.testing.expect(same.replayed);
                try std.testing.expectEqual(first.failed, same.failed);
                try std.testing.expectEqual(first.passed, same.passed);
                try std.testing.expectEqualStrings(first.detail(), same.detail());
                const expected = if (fail)
                    "SELFTEST kv_store_reset REPLAY FAIL pass=3 fail=1 error=UnexpectedValue"
                else
                    "SELFTEST kv_store_reset REPLAY PASS pass=12 fail=0";
                try std.testing.expectEqualStrings(expected, TestBoard.report_line);
                try std.testing.expectStringEndsWith(TestBoard.startup_line, if (fail)
                    "journal=failed image_crc_matched=true"
                else
                    "journal=complete image_crc_matched=true");
                try std.testing.expectEqualSlices(u8, &finished, &bytes);
                try std.testing.expectEqual(0, erases);
            }

            bytes = finished;
            erases = 0;
            const different = TestBoard.boot(journal, class, crc + 1, false);
            try std.testing.expect(!different.replayed);
            try std.testing.expectEqual(cycles, different.passed);
            try std.testing.expectEqual(1, erases);
            try std.testing.expect(TestBoard.boot(journal, .other, crc + 1, false).replayed);
        }

        bytes = finished;
        try erase_journal(journal); // The CDC rerun command erases before rebooting.
        const rerun = TestBoard.boot(journal, .other, crc, false);
        try std.testing.expect(!rerun.replayed);
        try std.testing.expectEqual(cycles, rerun.passed);
        try std.testing.expectEqualStrings("SELFTEST kv_store_reset PASS pass=12 fail=0", TestBoard.report_line);
    }
}

test "journal erase verification failure supersedes a previous PASS" {
    const crc = 0x12345678;
    var bytes: [TestJournal.erase_size]u8 = @splat(0xff);
    var erases: usize = 0;
    var journal: TestJournal = .{ .bytes = &bytes, .erases = &erases };
    try std.testing.expectEqual(cycles, TestBoard.boot(journal, .pin_or_power_on, crc, false).passed);
    const finished = bytes;
    // Test both a matching start and one belonging to a previous image.
    for ([_]u32{ crc, crc + 1 }) |current_crc| {
        bytes = finished;
        journal.fault = .erase;
        const live = TestBoard.boot(journal, .pin_or_power_on, current_crc, false);
        try std.testing.expect(!live.replayed);
        try std.testing.expectEqualStrings("JournalEraseFailed", live.detail());
        journal.fault = .none;
        const replay = TestBoard.boot(journal, .uf2_return, current_crc, false);
        try std.testing.expect(replay.replayed);
        try std.testing.expectEqualStrings(live.detail(), replay.detail());
    }
}

test "journal start verification failure can replay with a torn start" {
    const crc = 0x12345678;
    var bytes: [TestJournal.erase_size]u8 = @splat(0xff);
    var erases: usize = 0;
    var journal: TestJournal = .{ .bytes = &bytes, .erases = &erases, .fault = .start_write };
    const live = TestBoard.boot(journal, .pin_or_power_on, crc, false);
    try std.testing.expect(!live.replayed);
    try std.testing.expectEqualStrings("JournalWriteFailed", live.detail());
    journal.fault = .none;
    const replay = TestBoard.boot(journal, .other, crc, false);
    try std.testing.expect(replay.replayed);
    try std.testing.expectEqualStrings(live.detail(), replay.detail());
    try std.testing.expectStringEndsWith(TestBoard.startup_line, "journal=failed_without_start image_crc_matched=false");
    const different = TestBoard.boot(journal, .other, crc + 1, false);
    try std.testing.expect(!different.replayed);
    try std.testing.expectEqual(cycles, different.passed);
}

test "unwritable blank journal fails on every boot" {
    var bytes: [TestJournal.erase_size]u8 = @splat(0xff);
    var erases: usize = 0;
    const journal: TestJournal = .{ .bytes = &bytes, .erases = &erases, .fault = .all_writes };
    for (std.enums.values(Boot)) |class| {
        const live = TestBoard.boot(journal, class, 0x12345678, false);
        try std.testing.expect(!live.replayed);
        try std.testing.expectEqualStrings("JournalWriteFailed", live.detail());
    }
}

test "boundary append cuts require exactly the value implied by the commit unit" {
    const Flash = struct {
        const write_size = 4;
    };
    const before = value(1);
    const stored = value(trial(3).new);
    const early = plan(Flash, 0, 1, .{ 1, 1 });
    const commit = plan(Flash, 0, 4, .{ 1, 1 });
    const proof = plan(Flash, 0, 3, .{ 1, 1 });
    try std.testing.expect(early.outcome().accepts(stored, null, stored));
    try std.testing.expect(!early.outcome().accepts(stored, null, null));
    try std.testing.expect(commit.outcome().accepts(stored, null, null));
    try std.testing.expect(!commit.outcome().accepts(stored, null, stored));
    try std.testing.expect(proof.outcome().accepts(before, stored, stored));
    try std.testing.expect(!proof.outcome().accepts(before, stored, before));
}

/// The whole workload on `kv_store.TestFlash`. The call that would wait for the reset ends the boot.
/// With `inside` the power goes while the selected operation changes its bits, and bits stay undecided.
fn ResetSimulation(comptime unit: usize, comptime inside: bool) type {
    return struct {
        const Nor = kv_store.TestFlash(unit, 4, 4096);
        const Session1 = Session(TestJournal, 1);

        var nor: Nor = undefined;
        var clock: u64 = 0;
        var cells: [store_sectors * Nor.erase_size]Nor.Cell = undefined;
        var counts: Counts = .{};
        var planned: struct { erase: bool, ordinal: usize, before: Counts } = undefined;

        const Counts = struct { programs: usize = 0, erases: usize = 0 };

        const Flash = struct {
            pub const Error = Nor.Error;
            pub const write_size = Nor.write_size;
            pub const read_size = Nor.read_size;
            pub const erase_size = Nor.erase_size;

            pub fn read(_: Flash, offset: u32, dest: []u8) Error!void {
                try nor.read(offset, dest);
            }

            pub fn write(_: Flash, offset: u32, data: []const u8) Error!void {
                try nor.write(offset, data);
                counts.programs += 1;
            }

            pub fn erase(_: Flash, offset: u32) Error!void {
                try nor.erase(offset);
                counts.erases += 1;
            }
        };

        const Board = struct {
            const WatchdogError = error{};
            const arm_before_io = inside;
            pub const cuts_inside_programs = inside;

            pub fn log(comptime fmt: []const u8, args: anytype) void {
                if (comptime std.mem.indexOf(u8, fmt, " ARM ") == null) return;
                planned = .{ .erase = std.mem.eql(u8, args[3], "erase"), .ordinal = args[4], .before = counts };
            }

            pub fn now_us() u64 {
                clock += 1;
                return clock;
            }

            fn seed() error{}!u32 {
                return 0;
            }

            fn arm(delay_us: u32) WatchdogError!void {
                const patterns = [_]Nor.Pattern{ .none, .seeded, .all, .undecided, .one_undecided_rest_old, .one_undecided_rest_new, .mixed };
                if (inside) nor.arm(0, .{ .cut = patterns[delay_us % patterns.len] }, delay_us);
            }

            fn wait_for_reset() error{WatchdogDidNotReset}!void {
                return error.WatchdogDidNotReset;
            }

            fn record_io_failure() void {}
        };

        /// A cut between operations comes before the erase, or right after the program.
        fn check_cut() !void {
            if (planned.erase)
                try std.testing.expectEqual(planned.before.erases + planned.ordinal, counts.erases)
            else
                try std.testing.expectEqual(planned.before.programs + planned.ordinal + 1, counts.programs);
        }

        fn run_all(seed: u32) !void {
            var image: [store_sectors * Nor.erase_size]u8 = @splat(0x5a);
            @memset(&cells, .{});
            nor = .{ .mem = &image, .cells = if (inside) &cells else &.{} };
            var bytes: [TestJournal.erase_size]u8 = @splat(0xff);
            var erases: usize = 0;
            const journal: TestJournal = .{ .bytes = &bytes, .erases = &erases };
            for (0..cycles + 1) |boot| {
                var session: Session1 = .{ .journal = journal };
                const state = try session.scan(0);
                try std.testing.expectEqual(@as(?Verdict, null), try session.start(Board, .{
                    .boot = if (boot == 0) .pin_or_power_on else .cut_watchdog,
                    .raw_reset = 0,
                    .image_crc = 0,
                }, state));
                if (boot == 0) session.seed = seed;
                const result = session.exercise(Board, Flash{}, 0, "simulation");
                try std.testing.expectEqual(boot, session.passed);
                if (boot == cycles) {
                    try result;
                    // The figures do not depend on the seed.
                    if (seed == 0) try check_costs(&session);
                    return;
                }
                if (inside) {
                    try std.testing.expectError(error.ArmedFlashOperationFailed, result);
                    nor.disarm();
                } else {
                    try std.testing.expectError(error.WatchdogDidNotReset, result);
                    try check_cut();
                }
                try std.testing.expectError(error.IncompleteRun, session.measure(Board, Flash{}, 0, "simulation"));
            }
        }

        fn check_costs(session: *Session1) !void {
            try session.measure(Board, Flash{}, 0, "simulation");
            const steps = &session.costs[0].steps;
            for (std.enums.values(kv_store_costs.Step)) |step| try std.testing.expect(steps.get(step) != null);
            for ([_]kv_store_costs.Step{ .open, .open_full, .damage }) |step|
                try std.testing.expectEqual(0, steps.get(step).?.programs + steps.get(step).?.erases);
            try std.testing.expect(steps.get(.convert).?.erases != 0);
            try std.testing.expect(steps.get(.compact).?.erases != 0);
            try std.testing.expect(steps.get(.append).?.programs < steps.get(.compact).?.programs);
            // The region is as for a new store.
            try std.testing.expect(std.mem.allEqual(u8, nor.mem, 0xff));

            // A flash that fails in the middle fails the step.
            nor.arm(400, .backend, 0);
            defer nor.disarm();
            try std.testing.expectError(error.Injected, session.measure(Board, Flash{}, 0, "simulation"));
        }
    };
}

test "every cut point of the plan is reached and every value checks" {
    inline for (.{ 4, 16, 256 }) |unit| {
        for (0..200) |seed| {
            try ResetSimulation(unit, false).run_all(@intCast(seed));
            try ResetSimulation(unit, true).run_all(@intCast(seed));
        }
    }
}
