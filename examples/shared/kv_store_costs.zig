//! What an open and a store of the key-value store cost on a board: time, stack and flash operations.
//! The checks beside the figures show that each call did what its step is named after.
const std = @import("std");
const microzig = @import("microzig");
const stack_probe = @import("stack_probe.zig");
const kv_store = microzig.drivers.kv_store;

pub const Step = enum {
    /// Positive control of the stack figures.
    stack_probe,
    /// The open that converts a store of version 1.
    convert,
    /// The open of a store with one copy of each value.
    open,
    /// A store that finds room.
    append,
    /// A store that has to compact first.
    compact,
    /// The open of a store whose active sector is full.
    open_full,
    /// Positive control of the value checks: they notice when the newest value reads damaged. The
    /// store returns the value before it then.
    damage,
};

pub const Cost = struct {
    calls: u32 = 0,
    us_min: u64 = std.math.maxInt(u64),
    us_max: u64 = 0,
    /// Null if a call went beyond the probe's span.
    stack: ?usize = 0,
    /// The most for one call.
    programs: u32 = 0,
    erases: u32 = 0,

    fn add(self: *Cost, one: Cost) void {
        self.calls += one.calls;
        self.us_min = @min(self.us_min, one.us_min);
        self.us_max = @max(self.us_max, one.us_max);
        self.stack = if (self.stack) |a| if (one.stack) |b| @max(a, b) else null else null;
        self.programs = @max(self.programs, one.programs);
        self.erases = @max(self.erases, one.erases);
    }

    pub fn print(self: Cost, comptime log: anytype, name: []const u8, step: []const u8) void {
        log("KV reset {s} STEP {s} PASS calls={d} us_min={d} us_max={d} stack{s}{d} programs={d} erases={d}", .{
            name,                               step,          self.calls,  self.us_min, self.us_max, if (self.stack == null) ">" else "=",
            self.stack orelse stack_probe.span, self.programs, self.erases,
        });
    }
};

/// The figures of one region, for repeated reports.
pub const Costs = struct {
    name: []const u8 = "",
    steps: std.EnumArray(Step, ?Cost) = .initFill(null),

    pub fn report(self: Costs, comptime log: anytype) void {
        for (std.enums.values(Step)) |step| {
            if (self.steps.get(step)) |cost| cost.print(log, self.name, @tagName(step));
        }
    }
};

/// Runs `operation` and returns what it cost. `backend` counts the programs and erases.
pub fn measure(comptime Board: type, backend: anytype, context: anytype, comptime operation: anytype) !Cost {
    const Timed = struct {
        context: @TypeOf(context),
        us: u64 = 0,

        fn call(self: *@This()) !void {
            const start = Board.now_us();
            try @call(.never_inline, operation, .{self.context});
            self.us = Board.now_us() - start;
        }
    };
    var timed: Timed = .{ .context = context };
    backend.programs = 0;
    backend.erases = 0;
    var cost: Cost = .{ .calls = 1 };
    try stack_probe.measure(&timed, Timed.call, &cost.stack);
    cost.us_min = timed.us;
    cost.us_max = timed.us;
    cost.programs = backend.programs;
    cost.erases = backend.erases;
    return cost;
}

pub fn measure_open(comptime Board: type, backend: anytype, store: anytype) !Cost {
    const Open = struct {
        store: @TypeOf(store),
        backend: @TypeOf(backend),

        fn call(self: @This()) !void {
            try self.store.init(self.backend);
        }
    };
    return measure(Board, backend, Open{ .store = store, .backend = backend }, Open.call);
}

/// The key of the Thread settings and of the Zigbee datasets.
const Key = extern struct { key: u16, slot: u16 };
const value_len = 40;

fn value_of(slot: usize, generation: u32) [value_len]u8 {
    var bytes: [value_len]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(slot * 31 +% generation *% 7 +% i);
    return bytes;
}

/// Runs every step over the region of `backend`, which must be as for a new store afterwards. The
/// backend counts its programs and erases, keeps the offset of the first program since it was
/// cleared, and inverts one byte of what it reads if told so.
pub fn run(comptime Board: type, backend: anytype, comptime sector_count: usize, costs: *Costs) !void {
    var step: Step = .stack_probe;
    steps(Board, backend, sector_count, costs, &step) catch |err| {
        Board.log("KV reset {s} STEP {t} FAIL error={s}", .{ costs.name, step, @errorName(err) });
        return err;
    };
}

fn steps(comptime Board: type, backend: anytype, comptime sector_count: usize, costs: *Costs, step: *Step) !void {
    const Backend = @typeInfo(@TypeOf(backend)).pointer.child;
    const options: kv_store.Options = .{ .sector_count = sector_count, .max_value_len = 255 };
    const Store = kv_store.Store(*Backend, Key, options);
    const OldStore = kv_store.version_1.Store(*Backend, Key, options);
    const item_size = comptime kv_store.value_size(*Backend, Key, options, value_len);
    const slot_count = comptime @min(16, kv_store.capacity(*Backend, Key, options) / 2 / item_size);
    const Values = struct {
        generations: [slot_count]u32 = @splat(0),

        const Self = @This();

        fn key(slot: usize) Key {
            return .{ .key = 5, .slot = @intCast(slot) };
        }

        fn put(self: *Self, store: anytype, slot: usize) !void {
            try store.store(key(slot), &value_of(slot, self.generations[slot] + 1));
            self.generations[slot] += 1;
        }

        fn check(self: *const Self, store: *Store) !void {
            var buffer: [options.max_value_len]u8 = undefined;
            for (self.generations, 0..) |generation, slot| {
                const got = try store.fetch(key(slot), &buffer) orelse return error.ValueLost;
                if (!std.mem.eql(u8, got, &value_of(slot, generation))) return error.UnexpectedValue;
            }
            if (try store.fetch(key(slot_count), &buffer) != null) return error.RemovedValueReturned;
        }
    };
    var values: Values = .{};
    const done = struct {
        fn done(all: *Costs, which: Step, cost: Cost) void {
            all.steps.set(which, cost);
            cost.print(Board.log, all.name, @tagName(which));
        }
    }.done;

    const control = try stack_probe.check();
    done(costs, .stack_probe, .{ .calls = 1, .us_min = 0, .stack = control });

    step.* = .convert;
    try erase_all(backend, sector_count);
    {
        var old: OldStore = .{};
        try old.init(backend);
        for (0..2) |_| {
            for (0..slot_count) |slot| try values.put(&old, slot);
        }
        try old.store(Values.key(slot_count), &value_of(slot_count, 0));
        try old.remove(Values.key(slot_count));
    }
    var store: Store = .{};
    const convert = try measure_open(Board, backend, &store);
    try values.check(&store);
    if (convert.programs == 0) return error.NotConverted;
    {
        // The writer of version 1 has to refuse what it read a moment ago.
        var old: OldStore = .{};
        if (old.init(backend)) |_| return error.NotConverted else |err| if (err != error.FormatMismatch) return err;
    }
    done(costs, .convert, convert);

    step.* = .open;
    store = .{};
    const open = try measure_open(Board, backend, &store);
    try values.check(&store);
    if (open.programs != 0 or open.erases != 0) return error.CleanOpenWrote;
    done(costs, .open, open);

    // An append programs the item, two units that commit it and at most two guards before it.
    step.* = .append;
    const append_programs = item_size / Backend.write_size + 4;
    const Put = struct {
        values: *Values,
        store: *Store,
        slot: usize,

        fn call(self: @This()) !void {
            try self.values.put(self.store, self.slot);
        }
    };
    var append: Cost = .{};
    var compact: Cost = .{};
    var slot: usize = 0;
    // The appends that a sector takes after the store that compacted into it.
    var room: usize = 0;
    var last_room: ?usize = null;
    var left: usize = (sector_count + 2) * Backend.erase_size / item_size;
    while (last_room == null or compact.calls < 3) : (left -= 1) {
        if (left == 0) return error.NoCompaction;
        const cost = try measure(Board, backend, Put{ .values = &values, .store = &store, .slot = slot }, Put.call);
        slot = (slot + 1) % slot_count;
        if (cost.programs <= append_programs) {
            append.add(cost);
            room += 1;
        } else {
            if (compact.calls != 0) last_room = room;
            room = 0;
            compact.add(cost);
        }
    }
    try values.check(&store);
    if (append.calls == 0) return error.NoAppend;
    done(costs, .append, append);
    step.* = .compact;
    if (compact.erases == 0) return error.NoErase;
    done(costs, .compact, compact);

    step.* = .open_full;
    for (0..last_room.?) |_| {
        try values.put(&store, slot);
        slot = (slot + 1) % slot_count;
    }
    store = .{};
    const open_full = try measure_open(Board, backend, &store);
    try values.check(&store);
    if (open_full.programs != 0 or open_full.erases != 0) return error.CleanOpenWrote;
    done(costs, .open_full, open_full);

    // After a purge the next store has room, so that its first program is the header of the item.
    step.* = .damage;
    try store.purge();
    backend.first_program = null;
    try values.put(&store, 0);
    const item = backend.first_program orelse return error.NothingProgrammed;
    // The header of an item takes eight bytes and the key follows it (docs/design/kv-store.md).
    backend.inverted = item + 8 + @sizeOf(Key);
    if (values.check(&store)) |_| return error.DamageNotSeen else |err| if (err != error.UnexpectedValue) return err;
    var buffer: [options.max_value_len]u8 = undefined;
    const before = try store.fetch(Values.key(0), &buffer) orelse return error.ValueLost;
    if (!std.mem.eql(u8, before, &value_of(0, values.generations[0] - 1))) return error.WrongBytesReturned;
    backend.inverted = null;
    try values.check(&store);
    done(costs, .damage, .{ .calls = 1, .us_min = 0 });

    try erase_all(backend, sector_count);
}

fn erase_all(backend: anytype, comptime sector_count: usize) !void {
    for (0..sector_count) |sector| try backend.erase(@intCast(sector * @TypeOf(backend.*).erase_size));
}
