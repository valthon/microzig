const std = @import("std");
const kv = @import("drivers").kv_store;
const datasets = @import("datasets.zig");

const Flash = kv.TestFlash(4, 4, 512);
const test_limits: datasets.Limits = limits: {
    var limits: datasets.Limits = @splat(.{ .count = 0, .bytes = 0 });
    limits[8] = .{ .count = 1, .bytes = 4 };
    limits[5] = .{ .count = 8, .bytes = 1 };
    break :limits limits;
};
const Store = datasets.Store(*Flash, 3, test_limits);

test "lower counter reservations survive cuts as either old or new" {
    var original: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &original };
    var store: Store = .{};
    try store.init(&flash);
    const old = [_]u8{ 0, 8, 0, 128 };
    const new = [_]u8{ 0, 4, 0, 0 };
    try store.set(8, &old);
    var sample = original;
    flash = .{ .mem = &sample };
    try store.init(&flash);
    flash.disarm();
    try store.set(8, &new);
    const writes = flash.mutations;
    try std.testing.expect(writes > 0);
    for (0..writes) |cut| {
        sample = original;
        flash = .{ .mem = &sample };
        try store.init(&flash);
        flash.arm(cut, .{ .cut = .seeded }, 10);
        try std.testing.expectError(error.PowerLoss, store.set(8, &new));
        flash.disarm();
        try store.init(&flash);
        var value: [4]u8 = undefined;
        var len: u16 = value.len;
        try store.get(8, 0, &value, &len);
        try std.testing.expectEqual(@as(u16, 4), len);
        try std.testing.expect(std.mem.eql(u8, &value, &old) or std.mem.eql(u8, &value, &new));
    }
}

test "dense dataset positions follow the occupied slots over random mutations" {
    var buffer: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &buffer };
    var store: Store = .{};
    try store.init(&flash);
    var model: [8]?u8 = @splat(null);
    var generator: std.Random.DefaultPrng = .init(53);
    const rand = generator.random();
    for (0..256) |step| {
        switch (rand.uintLessThan(u8, 8)) {
            0 => {
                var stored = false;
                for (model) |slot| if (slot != null) {
                    stored = true;
                };
                if (stored) {
                    try store.delete(5, -1);
                    model = @splat(null);
                } else try std.testing.expectError(error.NotFound, store.delete(5, -1));
            },
            1, 2, 3 => {
                const index = rand.uintLessThan(u8, model.len);
                var count: u8 = 0;
                for (&model) |*slot| {
                    if (slot.* == null) continue;
                    if (count == index) {
                        try store.delete(5, index);
                        slot.* = null;
                        break;
                    }
                    count += 1;
                } else try std.testing.expectError(error.NotFound, store.delete(5, index));
            },
            else => {
                const value: u8 = @intCast(step);
                for (&model) |*slot| {
                    if (slot.* != null) continue;
                    try store.add(5, &.{value});
                    slot.* = value;
                    break;
                } else try std.testing.expectError(error.NoSpace, store.add(5, &.{value}));
            },
        }
        try store.init(&flash);
        var index: c_int = 0;
        for (model) |slot| {
            const expected = slot orelse continue;
            var value: [1]u8 = undefined;
            var len: u16 = 1;
            try store.get(5, index, &value, &len);
            try std.testing.expectEqual(@as(u16, 1), len);
            try std.testing.expectEqual(expected, value[0]);
            index += 1;
        }
        try std.testing.expectError(error.NotFound, store.get(5, index, null, null));
    }
    try store.wipe();
    try store.add(5, &.{});
    var len: u16 = 0;
    try store.get(5, 0, null, &len);
    try std.testing.expectEqual(@as(u16, 0), len);
}

const owner = @import("owner.zig");
const radio_test = @import("radio_test.zig");
const radio = @import("radio.zig");
const c = @import("c");

test "dataset reads through the platform copy the full value or leave the outputs untouched" {
    var memory: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &memory };
    const payload = [_]u8{ 1, 2, 3, 4 };
    var store: Store = .{};
    try store.init(&flash);
    try store.set(8, &payload);
    try store.init(&flash);

    var state: owner.Owner = .{
        .radio = undefined,
        .alarms = undefined,
        .heap = undefined,
        .datasets = store.callbacks(),
        .aes = null,
        .entropy = undefined,
    };
    owner.active.store(&state, .release);
    defer owner.active.store(null, .release);

    const sentinel: [5]u8 = @splat(0xff);
    var value = sentinel;
    var len: u16 = 3;
    try std.testing.expectEqual(c.EZB_ERR_NOT_FOUND, c.ezb_plat_datasets_get(8, 0, &value, &len));
    try std.testing.expectEqual(@as(u16, 3), len);
    try std.testing.expectEqual(sentinel, value);
    try std.testing.expectEqual(c.EZB_ERR_NOT_FOUND, c.ezb_plat_datasets_get(8, 0, &value, null));
    try std.testing.expectEqual(sentinel, value);

    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_datasets_get(8, 0, null, null));
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_datasets_get(8, 0, null, &len));
    try std.testing.expectEqual(@as(u16, payload.len), len);
    try std.testing.expectEqual(c.EZB_ERR_NONE, c.ezb_plat_datasets_get(8, 0, &value, &len));
    try std.testing.expectEqual(@as(u16, payload.len), len);
    try std.testing.expectEqual(payload ++ .{0xff}, value);
}

test "delete-all after reducing or disabling a key removes old sparse slots" {
    inline for (.{ 2, 0 }) |reduced_count| {
        const Reduced = datasets.Store(*Flash, 3, limits: {
            var limits = test_limits;
            limits[5].count = reduced_count;
            break :limits limits;
        });
        var memory: [1536]u8 = @splat(0xff);
        var flash: Flash = .{ .mem = &memory };
        var original: Store = .{};
        try original.init(&flash);
        try original.set(8, &.{ 1, 2, 3, 4 });
        for (0..8) |slot| try original.add(5, &.{@intCast(slot)});
        for (0..7) |_| try original.delete(5, 0);

        var reduced: Reduced = .{};
        try reduced.init(&flash);
        try std.testing.expectError(error.NotFound, reduced.get(5, 0, null, null));
        try reduced.delete(5, -1);
        try std.testing.expectError(error.NotFound, reduced.delete(5, -1));

        try original.init(&flash);
        try std.testing.expectError(error.NotFound, original.get(5, 0, null, null));
        try original.get(8, 0, null, null);
    }
}

test "delete-all invalidates the slot index if a tombstone commits before a flash error" {
    var memory: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &memory };
    var store: Store = .{};
    try store.init(&flash);
    try store.add(5, &.{1});
    try store.add(5, &.{2});

    // Two units of header and one of key, then the commit unit and the proof unit.
    flash.arm(4, .{ .late_error = .all }, 0);
    try std.testing.expectError(error.Injected, store.delete(5, -1));
    try std.testing.expectError(error.NotOpen, store.get(5, 0, null, null));
    flash.disarm();
    try store.init(&flash);
    try store.get(5, 0, null, null);
    try std.testing.expectError(error.NotFound, store.get(5, 1, null, null));
    try store.delete(5, -1);
    try std.testing.expectError(error.NotFound, store.get(5, 0, null, null));
}

test "dataset init and delete-all bound flash reads on a populated coordinator" {
    const CoordinatorFlash = kv.TestFlash(4, 4, 4096);
    const Coordinator = datasets.Store(*CoordinatorFlash, 5, datasets.coordinator_limits);
    var memory: [5 * CoordinatorFlash.erase_size]u8 = @splat(0xff);
    var flash: CoordinatorFlash = .{ .mem = &memory };
    var store: Coordinator = .{};
    try store.init(&flash);
    const common: [68]u8 = @splat(1);
    try store.set(1, &common);
    inline for (.{ 4, 5, 7, 9 }) |key| {
        const limit = datasets.coordinator_limits[key];
        const bytes: [limit.bytes]u8 = @splat(key);
        for (0..limit.count) |_| try store.add(key, &bytes);
    }

    // 208 multi-record entries plus common data. Count reads separately
    // from program and erase calls, including the reads used to verify writes.
    flash.disarm();
    try store.init(&flash);
    try std.testing.expect(flash.calls - flash.mutations < 3_000);

    inline for (.{ 6, 10 }) |key| {
        flash.disarm();
        try std.testing.expectError(error.NotFound, store.delete(key, -1));
        try std.testing.expect(flash.calls < 1_000);
        try std.testing.expectEqual(@as(usize, 0), flash.mutations);
    }

    flash.disarm();
    try store.delete(1, -1);
    try std.testing.expect(flash.calls - flash.mutations < 1_000);

    flash.disarm();
    try store.delete(4, -1);
    try std.testing.expect(flash.calls - flash.mutations < 5_000);
    try store.init(&flash);
    try std.testing.expectError(error.NotFound, store.get(4, 0, null, null));
    try std.testing.expectError(error.NotFound, store.get(1, 0, null, null));
    try store.get(9, 63, null, null);
}

test "a full dataset store of version 1 is converted in every tree configuration" {
    const Sectors = kv.TestFlash(4, 4, 4096);
    // The coordinator and the sleepy end device, with the ZCL records of the examples.
    inline for (.{ .{ 5, datasets.coordinator_limits }, .{ 3, datasets.end_device_limits } }) |row| {
        const sectors, const base = row;
        const limits = comptime with_zcl: {
            var limits: datasets.Limits = base;
            limits[10] = .{ .count = 8, .bytes = 27 };
            limits[14] = .{ .count = 8, .bytes = 64 };
            break :with_zcl limits;
        };
        const longest = 68 + 1;
        var image: [sectors * Sectors.erase_size]u8 = @splat(0xff);
        var flash: Sectors = .{ .mem = &image };
        var old: kv.version_1.Store(*Sectors, datasets.Key, .{ .sector_count = sectors, .max_value_len = longest }) = .{};
        try old.init(&flash);
        // A value begins with the value format. The second round leaves superseded records behind.
        const value = [_]u8{1} ++ @as([longest - 1]u8, @splat(0x55));
        for (0..2) |_| for (limits, 0..) |limit, key| for (0..limit.count) |slot| {
            try old.store(.{ .key = @intCast(key), .slot = @intCast(slot) }, value[0 .. limit.bytes + 1]);
        };

        // `FormatMismatch` here if `longest` were not the greatest length of the datasets.
        var store: datasets.Store(*Sectors, sectors, limits) = .{};
        try store.init(&flash);
        for (limits, 0..) |limit, key| {
            for (0..limit.count) |slot| {
                var bytes: [longest]u8 = undefined;
                var len: u16 = bytes.len;
                try store.get(@intCast(key), @intCast(slot), &bytes, &len);
                try std.testing.expectEqualSlices(u8, value[1..][0..limit.bytes], bytes[0..len]);
            }
        }
    }
}

extern fn microzig_zigbee_test_catch_fatal(*const fn () callconv(.c) void) c_int;
extern fn microzig_zigbee_test_fatal() noreturn;
extern fn ezb_plat_datasets_set(u16, [*]const u8, u16) c_int;

var fail_reason: ?radio.FatalReason = null;

fn intercept(reason: radio.FatalReason, _: radio.FaultKinds) noreturn {
    fail_reason = reason;
    microzig_zigbee_test_fatal();
}

fn reserve_counter() callconv(.c) void {
    const value = [_]u8{ 0, 4, 0, 0 };
    _ = ezb_plat_datasets_set(8, &value, value.len);
}

test "failure to store a frame reservation disables the radio before the fatal callback" {
    var memory: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &memory };
    var store: Store = .{};
    try store.init(&flash);
    try store.set(8, &.{ 0, 8, 0, 128 });

    var fake: radio_test.Fake = .{};
    var state: owner.Owner = .{
        .radio = undefined,
        .alarms = undefined,
        .heap = undefined,
        .datasets = store.callbacks(),
        .aes = null,
        .entropy = undefined,
    };
    try state.radio.init(fake.radio(), intercept, @splat(0));
    state.radio.enable();
    owner.active.store(&state, .release);
    defer owner.active.store(null, .release);

    flash.arm(0, .backend, 0);
    fake.queue(.{ .fault = .{ .reason = .radio_timeout } });
    fail_reason = null;
    try std.testing.expectEqual(@as(c_int, 1), microzig_zigbee_test_catch_fatal(reserve_counter));
    try std.testing.expectEqual(.store, fail_reason.?);
    try std.testing.expectEqual(@as(u32, 1), state.radio.fault_counts.get(.radio_timeout));
    try std.testing.expectEqual(.disabled, fake.phase);
    try std.testing.expectEqual(@as(usize, 0), fake.tx_len);
}

fn read_counter() callconv(.c) void {
    _ = c.ezb_plat_datasets_get(8, 0, null, null);
}

test "reading an invalid dataset format disables the radio and reports a fatal store error" {
    var memory: [1536]u8 = @splat(0xff);
    var flash: Flash = .{ .mem = &memory };
    var store: Store = .{};
    try store.init(&flash);
    try store.set(8, &.{ 0, 8, 0, 128 });
    // Write a valid KV record with an invalid Zigbee dataset format byte.
    try store.storage.store(.{ .key = 8, .slot = 0 }, &.{0xff});
    try std.testing.expectError(error.InvalidFormat, store.get(8, 0, null, null));

    var fake: radio_test.Fake = .{};
    var state: owner.Owner = .{
        .radio = undefined,
        .alarms = undefined,
        .heap = undefined,
        .datasets = store.callbacks(),
        .aes = null,
        .entropy = undefined,
    };
    try state.radio.init(fake.radio(), intercept, @splat(0));
    state.radio.enable();
    owner.active.store(&state, .release);
    defer owner.active.store(null, .release);

    fail_reason = null;
    try std.testing.expectEqual(@as(c_int, 1), microzig_zigbee_test_catch_fatal(read_counter));
    try std.testing.expectEqual(@as(?radio.FatalReason, .store), fail_reason);
    try std.testing.expectEqual(.disabled, fake.phase);
}
