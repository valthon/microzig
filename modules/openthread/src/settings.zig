//! OpenThread settings over an exclusively owned key-value store. See
//! docs/design/openthread.md §6 for the on-flash layout and recovery contract.
const std = @import("std");
const options = @import("openthread_options");
const kv_store = @import("microzig").drivers.kv_store;

pub const Key = extern struct { key: u16, slot: u16 };

const value_format: u8 = 1;
/// OT_OPERATIONAL_DATASET_MAX_LENGTH plus the value format byte.
pub const max_value_len = 254 + 1;

/// Keys passed to SettingsDriver::Add in OpenThread v2026.12.0 settings.cpp.
/// ThreadDirectKeyInfo uses either the literal key or key reference setting.
pub const default_multi_keys = [_]u16{ 0x0005, 0x0010, 0x0013, 0x0014 };

// All remaining settings keys from include/openthread/platform/settings.h.
const single_key_count = 12;

pub const Config = struct {
    max_children: u16 = options.max_children,
    additional_multi_keys: []const u16 = &.{},
    /// Number of distinct additional keys that can occupy a single slot.
    additional_single_keys: usize = 0,
};

/// Use these options to construct the store with Key. The bound reserves a
/// maximum-size record for every built-in single-valued key, every declared
/// additional single-valued key, and every slot of each multi-valued key.
/// An application must account for all of its additional keys in config.
pub fn store_options(comptime Flash: type, comptime sector_count: usize, comptime config: Config) kv_store.Options {
    const Backend = switch (@typeInfo(Flash)) {
        .pointer => |pointer| pointer.child,
        else => Flash,
    };
    const write_size = Backend.write_size;
    const erase_size = Backend.erase_size;
    const keys = comptime multi_keys(config);

    // Match kv_store.Store's on-flash layout and live-byte bound. The driver
    // keeps a spare sector and reserves one maximum-stride append per data sector.
    const header_stride = std.mem.alignForward(usize, 16, write_size);
    const items_start = header_stride + write_size;
    const stride = header_stride + std.mem.alignForward(usize, @sizeOf(Key) + max_value_len + 1, write_size);
    const records = single_key_count + @as(comptime_int, config.additional_single_keys) +
        @as(comptime_int, keys.len) * config.max_children;
    if (sector_count < 2 or erase_size < items_start + stride or
        @as(comptime_int, sector_count - 1) * (erase_size - items_start - stride) < records * stride)
        @compileError("settings store geometry cannot reserve space for all configured settings");

    return .{ .sector_count = sector_count, .max_value_len = max_value_len };
}

fn multi_keys(comptime config: Config) [default_multi_keys.len + config.additional_multi_keys.len]u16 {
    if (config.max_children == 0) @compileError("settings must allow at least one slot per multi-valued key");
    const keys = default_multi_keys ++ config.additional_multi_keys[0..config.additional_multi_keys.len].*;
    for (keys, 0..) |key, i| {
        if (std.mem.findScalar(u16, keys[0..i], key) != null)
            @compileError("duplicate multi-valued settings key");
    }
    return keys;
}

pub fn Settings(comptime Store: type) type {
    return SettingsWithConfig(Store, .{});
}

/// Config and store geometry must stay consistent across reopen. A failed
/// mutation can have reached flash, so reopen before using the cache again.
pub fn SettingsWithConfig(comptime Store: type, comptime config: Config) type {
    const keys = comptime multi_keys(config);
    const Slots = std.bit_set.Static(config.max_children);
    const Flash = @FieldType(Store, "flash");
    const Backend = switch (@typeInfo(Flash)) {
        .pointer => |pointer| pointer.child,
        else => Flash,
    };
    // These two names mean something to the caller other than a failed flash.
    for (@typeInfo(Backend.Error).error_set.error_names orelse &.{}) |name| {
        if (std.mem.eql(u8, name, "NotFound") or std.mem.eql(u8, name, "NoSpace"))
            @compileError("a flash backend's error set must not contain " ++ name);
    }

    return struct {
        const Self = @This();

        pub const InitError = Store.InitError || Store.FetchError || error{InvalidValueFormat};
        pub const GetError = Store.FetchError || error{ NotFound, InvalidValueFormat };
        pub const SetError = Store.StoreError;
        pub const AddError = SetError || Store.FetchError || error{InvalidValueFormat};
        pub const DeleteError = Store.RemoveError || GetError;
        pub const WipeError = Store.FormatError || error{NotOpen};

        store: Store = .{},
        occupied: [keys.len]Slots = @splat(Slots.empty),
        open: bool = false,

        pub fn init(self: *Self, flash: Flash) InitError!void {
            self.open = false;
            try self.store.init(flash);
            for (keys, &self.occupied) |key, *slots| {
                slots.* = Slots.empty;
                for (0..config.max_children) |slot| {
                    var buffer: [max_value_len]u8 = undefined;
                    if (try self.fetch(.{ .key = key, .slot = @intCast(slot) }, &buffer) != null)
                        slots.set(slot);
                }
            }
            self.open = true;
        }

        pub fn deinit(self: *Self) void {
            self.* = .{};
        }

        /// With a length pointer, returns the full payload length and copies
        /// at most the input length and slice capacity. With no length
        /// pointer, tests presence without touching the destination.
        pub fn get(self: *Self, key: u16, index: c_int, dest: ?[]u8, length: ?*u16) GetError!void {
            if (!self.open) return error.NotOpen;
            const slot = slot_at(self.slots_for(key), index) orelse return error.NotFound;
            var buffer: [max_value_len]u8 = undefined;
            const payload = (try self.fetch(.{ .key = key, .slot = slot }, &buffer)) orelse return error.NotFound;

            if (length) |len| {
                if (dest) |out| {
                    const copied = @min(out.len, len.*, payload.len);
                    @memcpy(out[0..copied], payload[0..copied]);
                }
                len.* = @intCast(payload.len);
            }
        }

        /// OpenThread calls Set only on an empty key or a key managed by Set.
        pub fn set(self: *Self, key: u16, value: []const u8) SetError!void {
            if (!self.open) return error.NotOpen;
            try self.write(.{ .key = key, .slot = 0 }, value);
            if (self.slots_for(key)) |slots| slots.set(0);
        }

        pub fn add(self: *Self, key: u16, value: []const u8) AddError!void {
            if (!self.open) return error.NotOpen;
            if (self.slots_for(key)) |slots| {
                var free = slots.iterator(.{ .kind = .unset });
                const slot = free.next() orelse return error.NoSpace;
                try self.write(.{ .key = key, .slot = @intCast(slot) }, value);
                slots.set(slot);
            } else {
                var buffer: [max_value_len]u8 = undefined;
                if (try self.fetch(.{ .key = key, .slot = 0 }, &buffer) != null) return error.NoSpace;
                try self.write(.{ .key = key, .slot = 0 }, value);
            }
        }

        pub fn delete(self: *Self, key: u16, index: c_int) DeleteError!void {
            if (!self.open) return error.NotOpen;
            const slots = self.slots_for(key);
            if (index == -1) {
                if (slots) |occupied| {
                    if (occupied.count() == 0) return error.NotFound;
                    var iter = occupied.iterator(.{});
                    // Each removal commits independently. Reopen after a cut
                    // recovers the entries whose removal had yet to commit.
                    while (iter.next()) |slot|
                        try self.remove(.{ .key = key, .slot = @intCast(slot) });
                    occupied.* = Slots.empty;
                    return;
                }
            }

            const slot = slot_at(slots, if (index == -1) 0 else index) orelse return error.NotFound;
            const store_key: Key = .{ .key = key, .slot = slot };
            if (slots == null) {
                var buffer: [max_value_len]u8 = undefined;
                if (try self.fetch(store_key, &buffer) == null) return error.NotFound;
            }
            try self.remove(store_key);
            if (slots) |occupied| occupied.unset(slot);
        }

        pub fn wipe(self: *Self) WipeError!void {
            if (!self.open) return error.NotOpen;
            self.open = false;
            try self.store.format(self.store.flash);
            self.occupied = @splat(Slots.empty);
            self.open = true;
        }

        fn slots_for(self: *Self, key: u16) ?*Slots {
            const i = std.mem.findScalar(u16, &keys, key) orelse return null;
            return &self.occupied[i];
        }

        fn slot_at(slots: ?*const Slots, index: c_int) ?u16 {
            if (index < 0) return null;
            if (slots) |occupied| {
                var iter = occupied.iterator(.{});
                for (0..@intCast(index)) |_| _ = iter.next() orelse return null;
                return @intCast(iter.next() orelse return null);
            }
            return if (index == 0) 0 else null;
        }

        fn fetch(self: *Self, key: Key, buffer: *[max_value_len]u8) (Store.FetchError || error{InvalidValueFormat})!?[]const u8 {
            const value = (try self.store.fetch(key, buffer)) orelse return null;
            if (value.len == 0 or value[0] != value_format) return error.InvalidValueFormat;
            return value[1..];
        }

        fn write(self: *Self, key: Key, value: []const u8) SetError!void {
            var buffer: [max_value_len]u8 = undefined;
            if (value.len > buffer.len - 1) return error.ValueTooLong;
            buffer[0] = value_format;
            @memcpy(buffer[1..][0..value.len], value);
            self.store.store(key, buffer[0 .. value.len + 1]) catch |err| {
                if (err != error.NoSpace) self.open = false;
                return err;
            };
        }

        fn remove(self: *Self, key: Key) Store.RemoveError!void {
            errdefer self.open = false;
            try self.store.remove(key);
        }
    };
}
