//! Dataset keys and dense positions over a private log-structured store.
const std = @import("std");
const kv = @import("drivers").kv_store;
const Dataset = @import("owner.zig").Dataset;

pub const Key = extern struct { key: u16, slot: u16 };
pub const Record = struct { count: u16, bytes: u16 };
pub const Limits = [16]Record;
const format: u8 = 1;

/// Limits for the coordinator example. Applications supply their configured
/// capacities for the ZCL and Green Power features they register.
pub const coordinator_limits: Limits = .{
    .{ .count = 0, .bytes = 0 }, // Unused.
    .{ .count = 1, .bytes = 68 }, // COMMON_DATA
    .{ .count = 0, .bytes = 0 }, // Reserved.
    .{ .count = 1, .bytes = 68 }, // Reserved PARENT_INFO slot.
    .{ .count = 64, .bytes = 20 },
    .{ .count = 16, .bytes = 34 },
    .{ .count = 16, .bytes = 12 },
    .{ .count = 64, .bytes = 27 },
    .{ .count = 1, .bytes = 4 }, // NIB_CNTR
    .{ .count = 64, .bytes = 48 },
    .{ .count = 0, .bytes = 27 },
    .{ .count = 0, .bytes = 0 },
    .{ .count = 0, .bytes = 8 },
    .{ .count = 0, .bytes = 30 },
    .{ .count = 0, .bytes = 0 },
    .{ .count = 0, .bytes = 0 },
};

pub const end_device_limits: Limits = limits: {
    var result = coordinator_limits;
    result[4].count = 0;
    result[7].count = 0;
    result[9].count = 4;
    break :limits result;
};

pub fn Store(comptime FlashHandle: type, comptime sector_count: usize, comptime limits: Limits) type {
    const Backend = switch (@typeInfo(FlashHandle)) {
        .pointer => |info| info.child,
        else => FlashHandle,
    };
    const geometry = comptime blk: {
        const write = Backend.write_size;
        const header = std.mem.alignForward(usize, 16, write);
        var live: usize = 0;
        var max_value: usize = 0;
        var slots: usize = 0;
        var offsets: [limits.len]usize = undefined;
        for (limits, &offsets) |limit, *offset| {
            offset.* = slots;
            if (limit.count == 0) continue;
            slots += limit.count;
            const record = @as(usize, limit.bytes) + 1;
            max_value = @max(max_value, record);
            live += limit.count * (header + std.mem.alignForward(usize, @sizeOf(Key) + record + 1, write));
        }
        const max_stride = header + std.mem.alignForward(usize, @sizeOf(Key) + max_value + 1, write);
        const reserved = header + write + max_stride;
        if (sector_count < 2 or reserved >= Backend.erase_size or
            (sector_count - 1) * (Backend.erase_size - reserved) < live)
            @compileError("Zigbee datasets exceed the configured flash geometry");
        break :blk .{ .slots = slots, .max_value = max_value, .offsets = offsets };
    };
    const Storage = kv.Store(FlashHandle, Key, .{ .sector_count = sector_count, .max_value_len = geometry.max_value });

    return struct {
        const Self = @This();
        pub const Flash = FlashHandle;

        storage: Storage = .{},
        occupied: [geometry.slots]bool = @splat(false),
        open: bool = false,

        pub fn init(self: *Self, flash: Flash) (Storage.InitError || Storage.FetchError || error{InvalidFormat})!void {
            self.open = false;
            try self.storage.init(flash);
            self.occupied = @splat(false);
            var buffer: [geometry.max_value]u8 = undefined;
            try self.storage.visit(&buffer, self, load_entry);
            self.open = true;
        }

        fn load_entry(self: *Self, item: Key, bytes: []const u8) error{InvalidFormat}!void {
            const occupied = self.entries(item.key);
            if (item.slot >= occupied.len) return;
            _ = try payload(bytes);
            occupied[item.slot] = true;
        }

        pub fn deinit(self: *Self) void {
            self.* = .{};
        }

        fn entries(self: *Self, key: u16) []bool {
            if (key >= limits.len) return &.{};
            return self.occupied[geometry.offsets[key]..][0..limits[key].count];
        }

        fn item_at(self: *Self, key: u16, index: c_int) error{NotFound}!Key {
            if (index < 0) return error.NotFound;
            var remaining: usize = @intCast(index);
            for (self.entries(key), 0..) |entry, slot| {
                if (!entry) continue;
                if (remaining == 0) return .{ .key = key, .slot = @intCast(slot) };
                remaining -= 1;
            }
            return error.NotFound;
        }

        fn payload(bytes: []const u8) error{InvalidFormat}![]const u8 {
            if (bytes.len == 0 or bytes[0] != format) return error.InvalidFormat;
            return bytes[1..];
        }

        pub fn get(self: *Self, key: u16, index: c_int, out: ?[*]u8, length: ?*u16) (Storage.FetchError || error{ InvalidFormat, NotFound, ShortBuffer })!void {
            if (!self.open) return error.NotOpen;
            const item = try self.item_at(key, index);
            var buffer: [geometry.max_value]u8 = undefined;
            const bytes = try payload((try self.storage.fetch(item, &buffer)) orelse return error.InvalidFormat);
            if (out) |dest| {
                const capacity = if (length) |len| len.* else 0;
                if (capacity < bytes.len) return error.ShortBuffer;
                @memcpy(dest[0..bytes.len], bytes);
            }
            if (length) |len| len.* = @intCast(bytes.len);
        }

        fn put(self: *Self, key: u16, slot: u16, data: []const u8) Storage.StoreError!void {
            if (data.len > limits[key].bytes) return error.ValueTooLong;
            var bytes: [geometry.max_value]u8 = undefined;
            bytes[0] = format;
            @memcpy(bytes[1..][0..data.len], data);
            self.storage.store(.{ .key = key, .slot = slot }, bytes[0 .. data.len + 1]) catch |err| {
                if (err != error.NoSpace) self.open = false;
                return err;
            };
            self.entries(key)[slot] = true;
        }

        pub fn set(self: *Self, key: u16, data: []const u8) (Storage.StoreError || error{UnexpectedKey})!void {
            if (!self.open) return error.NotOpen;
            if (key != 1 and key != 3 and key != 8) return error.UnexpectedKey;
            if (self.entries(key).len != 1) return error.UnexpectedKey;
            try self.put(key, 0, data);
        }

        pub fn add(self: *Self, key: u16, data: []const u8) (Storage.StoreError || error{UnexpectedKey})!void {
            if (!self.open) return error.NotOpen;
            if (key == 1 or key == 3 or key == 8) return error.UnexpectedKey;
            for (self.entries(key), 0..) |entry, slot| {
                if (!entry) return self.put(key, @intCast(slot), data);
            }
            return error.NoSpace;
        }

        pub fn delete(self: *Self, key: u16, index: c_int) (Storage.RemoveError || error{NotFound})!void {
            if (!self.open) return error.NotOpen;
            if (key >= limits.len) return error.NotFound;
            const occupied = self.entries(key);
            if (index != -1) {
                const item = try self.item_at(key, index);
                self.storage.remove(item) catch |err| {
                    self.open = false;
                    return err;
                };
                occupied[item.slot] = false;
                return;
            }
            const removed = self.storage.remove_where(key, matches_key) catch |err| {
                // Any earlier tombstones may already have committed.
                self.open = false;
                return err;
            };
            @memset(occupied, false);
            if (removed == 0) return error.NotFound;
        }

        fn matches_key(key: u16, item: Key) bool {
            return item.key == key;
        }

        pub fn wipe(self: *Self) Storage.FormatError!void {
            self.open = false;
            try self.storage.format(self.storage.flash);
            self.occupied = @splat(false);
            self.open = true;
        }

        pub fn callbacks(self: *Self) Dataset {
            const Call = struct {
                fn from(ptr: *anyopaque) *Self {
                    return @ptrCast(@alignCast(ptr));
                }

                fn get(ptr: *anyopaque, key: u16, index: c_int, out: ?[*]u8, length: ?*u16) anyerror!void {
                    return from(ptr).get(key, index, out, length);
                }

                fn set(ptr: *anyopaque, key: u16, data: []const u8) anyerror!void {
                    return from(ptr).set(key, data);
                }

                fn add(ptr: *anyopaque, key: u16, data: []const u8) anyerror!void {
                    return from(ptr).add(key, data);
                }

                fn delete(ptr: *anyopaque, key: u16, index: c_int) anyerror!void {
                    return from(ptr).delete(key, index);
                }

                fn wipe(ptr: *anyopaque) anyerror!void {
                    return from(ptr).wipe();
                }
            };
            return .{ .ptr = self, .get = Call.get, .set = Call.set, .add = Call.add, .delete = Call.delete, .wipe = Call.wipe };
        }
    };
}
