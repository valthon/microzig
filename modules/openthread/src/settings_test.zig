const std = @import("std");
const kv_store = @import("microzig").drivers.kv_store;
const settings = @import("settings.zig");
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;
const expect_error = std.testing.expectError;

const Flash = kv_store.TestFlash(4, 4, 1024);
const Store = kv_store.Store(*Flash, settings.Key, .{ .sector_count = 2, .max_value_len = settings.max_value_len });
const config: settings.Config = .{ .max_children = 3, .additional_multi_keys = &.{0x8001} };
const Settings = settings.SettingsWithConfig(Store, config);
const Image = [2 * Flash.erase_size]u8;
const child = settings.default_multi_keys[0];
const vendor = config.additional_multi_keys[0];
const single = 0x0001;
const keys = [_]u16{ single, child, vendor };
const Values = [config.max_children]?u8;
const Snapshot = [keys.len]Values;

fn read_values(s: *Settings, key: u16) !Values {
    var result: Values = @splat(null);
    for (&result, 0..) |*entry, i| {
        var value: [1]u8 = undefined;
        var len: u16 = value.len;
        s.get(key, @intCast(i), &value, &len) catch |err| switch (err) {
            error.NotFound => break,
            else => return err,
        };
        try expect_equal(1, len);
        entry.* = value[0];
    }
    try expect_error(error.NotFound, s.get(key, config.max_children, null, null));
    return result;
}

fn snapshot(s: *Settings) !Snapshot {
    var result: Snapshot = undefined;
    for (keys, &result) |key, *values| values.* = try read_values(s, key);
    return result;
}

test "settings get handles presence, length, truncation, and empty values" {
    var image: Image = @splat(0xff);
    var flash: Flash = .{ .mem = &image };
    var s: settings.Settings(Store) = .{};
    try s.init(&flash);

    var dest: [5]u8 = @splat(0xaa);
    var len: u16 = 2;
    try expect_error(error.NotFound, s.get(single, 0, &dest, &len));
    try expect_equal(2, len);
    try s.set(single, "abcd");
    try s.get(single, 0, null, null);
    try s.get(single, 0, &dest, null);
    try expect_equal(@as([5]u8, @splat(0xaa)), dest);
    try s.get(single, 0, &dest, &len);
    try expect_equal(4, len);
    try expect_equal([_]u8{ 'a', 'b', 0xaa, 0xaa, 0xaa }, dest);
    len = 0;
    try s.get(single, 0, null, &len);
    try expect_equal(4, len);
    try expect_error(error.NotFound, s.get(single, -1, null, null));

    try s.set(single, &.{});
    try s.get(single, 0, &dest, &len);
    try expect_equal(0, len);
    try s.delete(single, -1);
    try expect_error(error.NotFound, s.delete(single, -1));
}

test "settings random calls agree with unordered model across reopen" {
    var image: Image = @splat(0xff);
    var flash: Flash = .{ .mem = &image };
    var s: Settings = .{};
    try s.init(&flash);

    const empty: Snapshot = @splat(@splat(null));
    var model = empty;
    var prng = std.Random.DefaultPrng.init(0x9a8d_dc2a);
    const random = prng.random();

    for (0..600) |step| {
        const key_index = random.uintLessThan(usize, keys.len);
        const key = keys[key_index];
        const is_single = key == single;
        const limit: usize = if (is_single) 1 else config.max_children;
        const entries = model[key_index][0..limit];
        const free = std.mem.indexOfScalar(?u8, entries, null);
        const current = try read_values(&s, key);
        const index = random.uintLessThan(usize, config.max_children);
        const value: u8 = @truncate(step);

        switch (random.uintLessThan(u8, 32)) {
            0 => {
                try s.wipe();
                model = empty;
            },
            1...4 => if (is_single) {
                try s.set(key, &.{value});
                entries[0] = value;
            },
            5...12 => if (free) |slot| {
                try s.add(key, &.{value});
                entries[slot] = value;
            } else try expect_error(error.NoSpace, s.add(key, &.{value})),
            13...18 => if (current[index]) |old| {
                try s.delete(key, @intCast(index));
                const slot = std.mem.indexOfScalar(?u8, entries, old) orelse return error.ModelMismatch;
                entries[slot] = null;
            } else try expect_error(error.NotFound, s.delete(key, @intCast(index))),
            19...21 => {
                if (std.mem.allEqual(?u8, entries, null))
                    try expect_error(error.NotFound, s.delete(key, -1))
                else
                    try s.delete(key, -1);
                @memset(entries, null);
            },
            22...24 => {
                s.deinit();
                try expect_error(error.NotOpen, s.get(key, 0, null, null));
                try s.init(&flash);
            },
            else => {},
        }

        const actual = try snapshot(&s);
        for (model, actual) |expected, observed| {
            var unmatched = expected;
            for (observed) |entry| if (entry) |observed_value| {
                const slot = std.mem.indexOfScalar(?u8, &unmatched, observed_value) orelse return error.ModelMismatch;
                unmatched[slot] = null;
            };
            try expect(std.mem.allEqual(?u8, &unmatched, null));
        }
    }
}

const Operation = enum {
    init,
    get,
    set,
    add,
    add_single,
    delete,
    delete_single,
    delete_all,
    wipe,

    fn run(op: Operation, s: *Settings, flash: *Flash) !void {
        switch (op) {
            .init => try s.init(flash),
            .get => try s.get(child, 0, null, null),
            .set => try s.set(single, &.{9}),
            .add => try s.add(child, &.{9}),
            .add_single => try s.add(0x8002, &.{9}),
            .delete => try s.delete(child, 0),
            .delete_single => try s.delete(single, 0),
            .delete_all => try s.delete(child, -1),
            .wipe => try s.wipe(),
        }
    }
};

fn populated_image() !Image {
    var image: Image = @splat(0xff);
    var flash: Flash = .{ .mem = &image };
    var s: Settings = .{};
    try s.init(&flash);
    try s.add(child, &.{1});
    try s.add(child, &.{2});
    try s.add(child, &.{3});
    try s.delete(child, 1);
    try s.add(vendor, &.{4});
    // Fill the active sector to force compaction on the next append.
    for (0..36) |_| try s.set(single, &.{5});
    try expect(Flash.erase_size - s.store.append_offset % Flash.erase_size < comptime kv_store.value_size(*Flash, settings.Key, .{ .sector_count = 2, .max_value_len = settings.max_value_len }, 2) + 8);
    return image;
}

test "settings power cuts at every program and erase" {
    const patterns = [_]Flash.Pattern{ .none, .seeded, .all, .undecided };
    const populated = try populated_image();
    const blank: Image = @splat(0xff);
    for (std.enums.values(Operation)) |op| {
        var image = if (op == .init) blank else populated;
        var cells: [image.len]Flash.Cell = @splat(.{});
        var flash: Flash = .{ .mem = &image, .cells = &cells, .reading = .chance };
        var s: Settings = .{};
        if (op != .init) try s.init(&flash);
        const before_image = image;
        const before: Snapshot = if (op == .init) @splat(@splat(null)) else try snapshot(&s);
        flash.disarm();
        try op.run(&s, &flash);
        const mutations = flash.mutations;
        const after = try snapshot(&s);
        const single_added = op == .add_single;

        for (0..mutations) |cut| {
            for (patterns) |pattern| {
                image = before_image;
                cells = @splat(.{});
                if (op != .init) try s.init(&flash);
                flash.arm(cut, .{ .cut = pattern }, cut);
                try expect_error(error.PowerLoss, op.run(&s, &flash));
                try expect(flash.triggered);
                flash.disarm();
                s.deinit();
                try s.init(&flash);
                const recovered = try snapshot(&s);
                if (op == .delete_all) {
                    // The design commits one removal at a time, in slot order.
                    const intermediate: Snapshot = .{
                        before[0], .{ before[1][1], null, null }, before[2],
                    };
                    try expect(std.meta.eql(recovered, before) or std.meta.eql(recovered, intermediate) or
                        std.meta.eql(recovered, after));
                } else {
                    try expect(std.meta.eql(recovered, before) or std.meta.eql(recovered, after));
                }
                if (single_added) {
                    var value: [1]u8 = undefined;
                    var len: u16 = value.len;
                    if (s.get(0x8002, 0, &value, &len)) |_| {
                        try expect_equal(1, len);
                        try expect_equal(9, value[0]);
                    } else |err| try expect_equal(error.NotFound, err);
                }
                try expect(!flash.over_programmed);
            }
        }
    }
}

test "settings propagate store errors at every I/O and can reopen" {
    const populated = try populated_image();
    for (std.enums.values(Operation)) |op| {
        var image = populated;
        var flash: Flash = .{ .mem = &image };
        var s: Settings = .{};
        try s.init(&flash);
        flash.disarm();
        try op.run(&s, &flash);
        const calls = flash.calls;
        try expect(calls > 0);

        for (0..calls) |call| {
            image = populated;
            try s.init(&flash);
            flash.arm(call, .backend, 0);
            try expect_error(error.Injected, op.run(&s, &flash));
            try expect(flash.triggered);
            flash.disarm();
            try s.init(&flash);
        }
    }
}

test "settings distinguish full flash from full slots and preserve existing values" {
    var image: Image = @splat(0xff);
    var flash: Flash = .{ .mem = &image };
    var s: Settings = .{};
    try s.init(&flash);
    const payload = @as([settings.max_value_len - 1]u8, @splat(0x55));
    try s.set(single, &payload);
    try s.set(0x0002, &payload);
    try expect_error(error.NoSpace, s.set(0x0003, &payload));
    try expect_error(error.NoSpace, s.add(child, &payload));
    try s.add(child, &.{1});
    try s.add(child, &.{2});
    try s.add(child, &.{3});
    try expect_error(error.NoSpace, s.add(child, &.{4}));
    try expect_equal(Values{ 1, 2, 3 }, try read_values(&s, child));
    try s.delete(child, 1);
    try s.add(child, &.{4});
    try expect_equal(Values{ 1, 4, 3 }, try read_values(&s, child));
    var len: u16 = 0;
    try s.get(single, 0, null, &len);
    try expect_equal(payload.len, len);
}

test "checked geometry leaves room for each single-valued setting after filling slots" {
    const sectors = 12;
    const options = comptime settings.store_options(*Flash, sectors, config);
    const SizedStore = kv_store.Store(*Flash, settings.Key, options);
    var image: [sectors * Flash.erase_size]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &image };
    var s: settings.SettingsWithConfig(SizedStore, config) = .{};
    try s.init(&flash);

    const payload = @as([settings.max_value_len - 1]u8, @splat(0x55));
    for (settings.default_multi_keys ++ [_]u16{vendor}) |key| {
        for (0..config.max_children) |_| try s.add(key, &payload);
        try expect_error(error.NoSpace, s.add(key, &payload));
    }
    for ([_]u16{ 1, 2, 3, 4, 7, 8, 11, 12, 13, 15, 17, 18 }) |key| {
        try s.set(key, &payload);
    }
}

test "a full settings store of version 1 is converted in every tree configuration" {
    const Sectors = kv_store.TestFlash(4, 4, 4096);
    // ESP and nRF52840, then EFR32.
    inline for (.{ .{ 5, 10 }, .{ 4, 7 } }) |row| {
        const sectors, const max_children = row;
        const tree: settings.Config = .{ .max_children = max_children };
        const options = comptime settings.store_options(*Sectors, sectors, tree);
        var image: [sectors * Sectors.erase_size]u8 = @splat(0xff);
        var flash: Sectors = .{ .mem = &image };
        var old: kv_store.version_1.Store(*Sectors, settings.Key, options) = .{};
        try old.init(&flash);
        // A value begins with the value format.
        const value = [_]u8{1} ++ @as([settings.max_value_len - 1]u8, @splat(0x55));
        const single_keys = [_]u16{ 1, 2, 3, 4, 7, 8, 11, 12, 13, 15, 17, 18 };
        // The second round leaves superseded records behind.
        for (0..2) |_| {
            for (single_keys) |key| try old.store(.{ .key = key, .slot = 0 }, &value);
            for (settings.default_multi_keys) |key| {
                for (0..max_children) |slot| try old.store(.{ .key = key, .slot = @intCast(slot) }, &value);
            }
        }

        var s: settings.SettingsWithConfig(kv_store.Store(*Sectors, settings.Key, options), tree) = .{};
        try s.init(&flash);
        for (single_keys) |key| {
            var payload: [settings.max_value_len]u8 = undefined;
            var len: u16 = payload.len;
            try s.get(key, 0, &payload, &len);
            try std.testing.expectEqualSlices(u8, value[1..], payload[0..len]);
        }
        for (settings.default_multi_keys) |key| {
            try s.get(key, max_children - 1, null, null);
            try expect_error(error.NoSpace, s.add(key, value[1..]));
        }
    }
}

test "settings rebuild sparse occupancy after a write reports a late error" {
    var image: Image = @splat(0xff);
    var flash: Flash = .{ .mem = &image };
    var s: Settings = .{};
    try s.init(&flash);
    try s.add(child, &.{1});
    try s.add(child, &.{2});
    try s.add(child, &.{3});
    try s.delete(child, 1);
    s.deinit();
    try s.init(&flash);
    try expect_equal(Values{ 1, 3, null }, try read_values(&s, child));

    const before = image;
    flash.disarm();
    try s.add(child, &.{4});
    const last_write = flash.mutations - 1;

    image = before;
    try s.init(&flash);
    flash.arm(last_write, .{ .late_error = .all }, 0);
    try expect_error(error.Injected, s.add(child, &.{4}));
    try expect_error(error.NotOpen, s.get(child, 0, null, null));
    flash.disarm();
    try s.init(&flash);
    try expect_equal(Values{ 1, 4, 3 }, try read_values(&s, child));
}
