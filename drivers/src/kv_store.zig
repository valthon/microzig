//! Power-loss-safe key-value storage on a single-owner NOR flash region.
//! See docs/design/kv-store.md for the layout and recovery rules.
const std = @import("std");

pub const Options = struct {
    sector_count: usize,
    max_value_len: usize,
};

fn erased(bytes: []const u8) bool {
    return std.mem.allEqual(u8, bytes, 0xff);
}

fn zeros(bytes: []const u8) u32 {
    var count: u32 = 0;
    for (bytes) |byte| count += @popCount(~byte);
    return count;
}

fn key_has_pointer(comptime T: type) bool {
    switch (@typeInfo(T)) {
        .pointer => return true,
        .optional => |info| return key_has_pointer(info.child),
        .array => |info| return key_has_pointer(info.child),
        .vector => |info| return key_has_pointer(info.child),
        .@"struct" => |info| {
            inline for (info.field_types, info.field_attrs) |field, attrs|
                if (!attrs.@"comptime" and key_has_pointer(field)) return true;
        },
        .@"union" => |info| {
            inline for (info.field_types) |field|
                if (key_has_pointer(field)) return true;
        },
        else => {},
    }
    return false;
}

fn valid_key(comptime T: type) bool {
    if (!std.meta.hasUniqueRepresentation(T) or key_has_pointer(T)) return false;
    return switch (@typeInfo(T)) {
        .int, .@"enum" => true,
        .array => |array| valid_key(array.child),
        .@"struct" => |info| info.layout == .@"extern",
        else => false,
    };
}

/// Flash is a backend handle (a value or pointer). Offsets are region-relative
/// u32s. All flash operations are synchronous and return Flash.Error.
pub fn Store(comptime Flash: type, comptime Key: type, comptime options: Options) type {
    const Backend = switch (@typeInfo(Flash)) {
        .pointer => |pointer| pointer.child,
        else => Flash,
    };
    const read_size: usize = Backend.read_size;
    const write_size: usize = Backend.write_size;
    const erase_size: usize = Backend.erase_size;
    const sector_count = options.sector_count;
    const max_value_len = options.max_value_len;
    const key_size = @sizeOf(Key);
    const marker_len = 16;
    const header_len = 16;

    if (!valid_key(Key)) @compileError("Key must be a pointer-free integer, enum, array or extern struct with a unique representation");
    if (!std.math.isPowerOfTwo(read_size) or !std.math.isPowerOfTwo(write_size) or
        !std.math.isPowerOfTwo(erase_size) or read_size > write_size or write_size > 256)
        @compileError("flash sizes must be powers of two with read_size <= write_size <= 256");
    if (sector_count < 2 or sector_count * erase_size > std.math.maxInt(u32))
        @compileError("flash region must contain at least two sectors and fit in u32 offsets");
    if (max_value_len == 0 or key_size + max_value_len > std.math.maxInt(u16))
        @compileError("key and maximum value length must fit in the item header, with room for a value");

    const marker_stride = std.mem.alignForward(usize, marker_len, write_size);
    const items_start = marker_stride + write_size;
    const header_stride = std.mem.alignForward(usize, header_len, write_size);
    const max_stride = header_stride + std.mem.alignForward(usize, key_size + max_value_len + 1, write_size);
    if (erase_size < items_start + max_stride)
        @compileError("flash sector cannot hold a maximum-stride item");
    const capacity = (sector_count - 1) * (erase_size - items_start - max_stride);
    if (capacity < max_stride) @compileError("live bytes bound cannot hold a maximum-stride item");

    const format_id = blk: {
        var geometry: [6 * @sizeOf(u32)]u8 = undefined;
        for ([_]u32{ 1, write_size, erase_size, sector_count, key_size, max_value_len }, 0..) |field, i| {
            std.mem.writeInt(u32, geometry[i * 4 ..][0..4], field, .little);
        }
        break :blk std.hash.Crc32.hash(&geometry);
    };

    return struct {
        const Self = @This();
        const Crc = std.hash.Crc32;
        const FlashError = Backend.Error || error{VerifyFailed};
        pub const InitError = FlashError || error{ Corrupt, FormatMismatch };
        const OpenError = InitError || error{NotOpen};
        pub const FetchError = OpenError || error{BufferTooSmall};
        pub const FetchAsError = OpenError || error{LengthMismatch};
        pub const StoreError = OpenError || error{ EmptyValue, ValueTooLong, NoSpace };
        pub const FormatError = FlashError;
        pub const RemoveError = OpenError;
        pub const PurgeError = OpenError;

        const State = enum { closed, failed, stale, open };
        const KeyBytes = [key_size]u8;
        const Item = struct {
            offset: usize,
            len: usize,
            crc: u32,
            zero_count: ?u32,

            fn stride(item: Item) usize {
                return item_stride(item.len);
            }

            fn value_len(item: Item) usize {
                return item.len - key_size;
            }
        };
        const Ring = struct {
            active: usize = 0,
            seq: u32 = 0,
            data_count: usize = 0,
        };
        const Classification = struct {
            ring: Ring,
            foreign: bool,
            duplicate: bool,
            formatting: ?usize,
        };

        state: State = .closed,
        flash: Flash = undefined,
        ring: Ring = .{},
        append_offset: usize = undefined,
        full: bool = undefined,
        live_bytes: usize = undefined,
        scratch: [256]u8 align(4) = undefined,

        pub fn init(self: *Self, flash: Flash) InitError!void {
            self.flash = flash;
            self.state = .failed;

            const classification = try self.classify();
            if (classification.foreign) return error.FormatMismatch;
            if (classification.duplicate) return error.Corrupt;
            if (classification.formatting) |fence| {
                try self.finish_format(fence);
                return;
            }

            self.ring = classification.ring;
            if (self.ring.seq == 0) {
                try self.erase_if_dirty(0);
                try self.open_first();
            } else {
                try self.scan_active();
            }
            try self.erase_if_dirty(next_sector(self.ring.active));
            self.live_bytes = try self.count_live_bytes();
            if (self.live_bytes > capacity) return error.Corrupt;
            self.state = .open;
        }

        pub fn format(self: *Self, flash: Flash) FormatError!void {
            self.flash = flash;
            self.state = .stale;
            const classification = try self.classify();
            if (!classification.foreign and !classification.duplicate) {
                if (classification.formatting) |fence| return self.finish_format(fence);
                const ring = classification.ring;
                if (ring.seq != 0) {
                    const fence = next_sector(ring.active);
                    try self.erase_if_dirty(fence);
                    try self.write_marker(fence, 0);
                    try self.mark_ready(fence);

                    return self.finish_format(fence);
                }
            }

            for (0..sector_count) |sector| try self.erase_if_dirty(sector);
            try self.open_first();
            self.state = .open;
        }

        pub fn fetch(self: *Self, key: Key, dest: []u8) FetchError!?[]u8 {
            try self.ensure_open();
            const item = (try self.find(std.mem.asBytes(&key), null)) orelse return null;
            const len = item.value_len();
            if (len == 0) return null;
            if (dest.len < len) return error.BufferTooSmall;
            try self.read_bytes(item.offset + header_stride + key_size, dest[0..len]);
            return dest[0..len];
        }

        /// Reads the native byte representation of T. Use the same type and
        /// representation that was passed to store_as.
        pub fn fetch_as(self: *Self, key: Key, comptime T: type) FetchAsError!?T {
            try self.ensure_open();
            const item = (try self.find(std.mem.asBytes(&key), null)) orelse return null;
            if (item.value_len() == 0) return null;
            if (item.value_len() != @sizeOf(T)) return error.LengthMismatch;
            var value: T = undefined;
            try self.read_bytes(item.offset + header_stride + key_size, std.mem.asBytes(&value));
            return value;
        }

        /// Visit each live value once, in unspecified order. The callback
        /// may use the value only for the duration of the call and must not
        /// call back into this store. A buffer of max_value_len bytes fits all values.
        pub fn visit(self: *Self, buffer: []u8, context: anytype, comptime visitor: anytype) !void {
            try self.ensure_open();
            var walk: LiveWalk = .{};
            while (try walk.next(self)) |entry| {
                const len = entry.item.len - key_size;
                if (buffer.len < len) return error.BufferTooSmall;
                const value = buffer[0..len];
                try self.read_bytes(@as(usize, entry.item.offset) + header_stride + key_size, value);
                try visitor(context, std.mem.bytesToValue(Key, &entry.key), value);
            }
        }

        pub fn store(self: *Self, key: Key, value: []const u8) StoreError!void {
            if (value.len == 0) return error.EmptyValue;
            if (value.len > max_value_len) return error.ValueTooLong;
            try self.ensure_open();
            const bytes = std.mem.asBytes(&key);
            const old = try self.find(bytes, null);
            const old_stride = if (old) |item| item.stride() else 0;
            const size = item_stride(key_size + value.len);
            if (size > capacity - (self.live_bytes - old_stride)) return error.NoSpace;
            try self.append(bytes, value, if (old) |item| item.len else null);
        }

        pub fn store_as(self: *Self, key: Key, value: anytype) StoreError!void {
            if (@sizeOf(@TypeOf(value)) == 0)
                @compileError("typed value must occupy at least one byte");
            if (@sizeOf(@TypeOf(value)) > max_value_len)
                @compileError("typed value exceeds max_value_len");
            return self.store(key, std.mem.asBytes(&value));
        }

        pub fn remove(self: *Self, key: Key) RemoveError!void {
            try self.ensure_open();
            const bytes = std.mem.asBytes(&key);
            const old = (try self.find(bytes, null)) orelse return;
            if (old.value_len() != 0) try self.append(bytes, &.{}, old.len);
        }

        /// Remove live keys selected by a stable predicate. The predicate
        /// must not call back into this store. Each removal commits separately.
        pub fn remove_where(self: *Self, context: anytype, comptime matches: fn (@TypeOf(context), Key) bool) RemoveError!usize {
            try self.ensure_open();
            var removed: usize = 0;
            var walk: LiveWalk = .{};
            while (try walk.next(self)) |entry| {
                if (!matches(context, std.mem.bytesToValue(Key, &entry.key))) continue;
                const seq = self.ring.seq;
                try self.append(&entry.key, &.{}, entry.item.len);
                removed += 1;
                // A compaction can move unvisited records into the new active
                // sector. Restart from there. Committed tombstones mask keys
                // already removed.
                if (self.ring.seq != seq) walk = .{};
            }
            return removed;
        }

        pub fn purge(self: *Self) PurgeError!void {
            try self.ensure_open();
            for (0..sector_count - 1) |_| try self.compact();
        }

        fn ensure_open(self: *Self) OpenError!void {
            switch (self.state) {
                .closed, .failed => return error.NotOpen,
                .stale => try self.init(self.flash),
                .open => {},
            }
        }

        fn sector_start(sector: usize) usize {
            return sector * erase_size;
        }

        fn next_sector(sector: usize) usize {
            return (sector + 1) % sector_count;
        }

        fn older_sector(active: usize, back: usize) usize {
            return (active + sector_count - back) % sector_count;
        }

        fn item_stride(len: usize) usize {
            return header_stride + std.mem.alignForward(usize, len + 1, write_size);
        }

        fn classify(self: *Self) FlashError!Classification {
            var sequences: [sector_count]?u32 = @splat(null);
            var result: Classification = .{ .ring = .{}, .foreign = false, .duplicate = false, .formatting = null };

            for (&sequences, 0..) |*sequence, sector| {
                const base = sector_start(sector);
                try self.read_unit(base, marker_stride);
                const id = std.mem.readInt(u32, self.scratch[0..4], .little);
                const id_inv = std.mem.readInt(u32, self.scratch[4..8], .little);
                const seq = std.mem.readInt(u32, self.scratch[8..12], .little);
                const seq_inv = std.mem.readInt(u32, self.scratch[12..16], .little);
                try self.read_unit(base + marker_stride, write_size);
                if (id_inv != ~id) continue;
                if (id != format_id) {
                    result.foreign = true;
                    continue;
                }
                if (seq_inv != ~seq or erased(self.scratch[0..write_size])) continue;
                if (std.mem.containsAtLeast(?u32, sequences[0..sector], 1, &.{seq}))
                    result.duplicate = true;
                sequence.* = seq;
                if (seq == 0) {
                    result.formatting = sector;
                } else if (seq > result.ring.seq) {
                    result.ring = .{ .active = sector, .seq = seq };
                }
            }

            for (1..sector_count - 1) |back| {
                if (back >= result.ring.seq) break;
                const sector = older_sector(result.ring.active, back);
                if (sequences[sector] != result.ring.seq - @as(u32, @intCast(back))) break;
                result.ring.data_count = back;
            }
            return result;
        }

        fn open_first(self: *Self) FlashError!void {
            try self.write_marker(0, 1);
            try self.mark_ready(0);
            self.ring = .{ .seq = 1 };
            self.append_offset = items_start;
            self.live_bytes = 0;
            self.full = false;
        }

        fn finish_format(self: *Self, fence: usize) FlashError!void {
            for (0..sector_count) |sector| {
                if (sector != fence) try self.erase_if_dirty(sector);
            }
            try self.erase_if_dirty(fence);
            try self.open_first();
            self.state = .open;
        }

        fn write_marker(self: *Self, sector: usize, seq: u32) FlashError!void {
            var marker: [marker_stride]u8 = @splat(0xff);
            std.mem.writeInt(u32, marker[0..4], format_id, .little);
            std.mem.writeInt(u32, marker[4..8], ~format_id, .little);
            std.mem.writeInt(u32, marker[8..12], seq, .little);
            std.mem.writeInt(u32, marker[12..16], ~seq, .little);
            for (0..marker_stride / write_size) |i| {
                const offset = i * write_size;
                try self.program(sector_start(sector) + offset, marker[offset..][0..write_size]);
            }
        }

        fn mark_ready(self: *Self, sector: usize) FlashError!void {
            var ready: [write_size]u8 = @splat(0xff);
            ready[0] = 0xfe;
            try self.program(sector_start(sector) + marker_stride, &ready);
        }

        /// Walks structural headers. A damaged body leaves the stride known,
        /// so subsequent items can still be considered.
        const Cursor = struct {
            offset: usize,
            end: usize,
            torn: bool = false,

            fn in_sector(sector: usize) Cursor {
                const base = sector_start(sector);
                return .{ .offset = base + items_start, .end = base + erase_size };
            }

            fn next(cursor: *Cursor, self: *Self, key: ?*KeyBytes) FlashError!?Item {
                const remaining = cursor.end - cursor.offset;
                if (remaining < header_stride) return null;
                const prefix = comptime header_stride + std.mem.alignForward(usize, key_size, read_size);
                const combined = prefix <= 256 and key != null and prefix <= remaining;
                try self.read_unit(cursor.offset, if (combined) prefix else header_stride);
                const header = self.scratch[0..header_stride];
                if (erased(header)) return null;
                const len = std.mem.readInt(u16, header[0..2], .little);
                const len_inv = std.mem.readInt(u16, header[2..4], .little);
                if (len_inv != ~len or len < key_size or len > key_size + max_value_len or
                    item_stride(len) > remaining)
                {
                    cursor.torn = true;
                    return null;
                }
                const count = std.mem.readInt(u32, header[8..12], .little);
                const count_inv = std.mem.readInt(u32, header[12..16], .little);
                const item: Item = .{
                    .offset = cursor.offset,
                    .len = len,
                    .crc = std.mem.readInt(u32, header[4..8], .little),
                    .zero_count = if (count_inv == ~count) count else null,
                };
                cursor.offset += item.stride();
                if (key) |dest| {
                    if (item.zero_count != null) {
                        if (comptime prefix <= 256) {
                            if (combined) {
                                dest.* = self.scratch[header_stride..][0..key_size].*;
                                return item;
                            }
                        }
                        try self.read_bytes(item.offset + header_stride, dest);
                    }
                }
                return item;
            }
        };

        fn scan_active(self: *Self) FlashError!void {
            var cursor: Cursor = .in_sector(self.ring.active);
            var last_invalid = false;
            while (try cursor.next(self, null)) |item| last_invalid = !try self.valid_item(item);
            self.append_offset = cursor.offset;
            self.full = last_invalid or cursor.torn or !try self.range_erased(cursor.offset, cursor.end);
        }

        const LiveItem = struct {
            offset: u32,
            len: u16,
        };

        const LiveEntry = struct { key: KeyBytes, item: LiveItem };

        const LiveCursor = struct {
            // Bound the stack cost even for large keys. An oversized sector
            // falls back to checking each item against newer positions.
            // At least one entry, so keys too large for the 2 KiB table still compile.
            const limit = @max(1, @min(128, 2048 / @sizeOf(LiveEntry), (erase_size - items_start) / item_stride(key_size)));

            entries: [limit]LiveEntry = undefined,
            count: usize = 0,
            fallback: ?Cursor = null,

            fn index_of(live: *const LiveCursor, key: *const KeyBytes) ?usize {
                for (live.entries[0..live.count], 0..) |*entry, index| {
                    if (std.mem.eql(u8, key, &entry.key)) return index;
                }
                return null;
            }

            fn load(live: *LiveCursor, self: *Self, back: usize) FlashError!void {
                live.count = 0;
                live.fallback = null;
                const source: Cursor = .in_sector(older_sector(self.ring.active, back));
                var cursor = source;
                var key: KeyBytes = undefined;
                while (try cursor.next(self, &key)) |item| {
                    if (!try self.valid_item(item)) continue;
                    const index = live.index_of(&key) orelse live.count;
                    if (index == limit) {
                        live.fallback = source;
                        return;
                    }
                    if (index == live.count) live.count += 1;
                    live.entries[index] = .{ .key = key, .item = .{
                        .offset = @intCast(item.offset),
                        .len = @intCast(item.len),
                    } };
                }

                // A valid newer record masks this sector's record, including
                // when the newer record is a tombstone.
                for (0..back) |newer| {
                    cursor = .in_sector(older_sector(self.ring.active, newer));
                    while (live.count != 0) {
                        const item = (try cursor.next(self, &key)) orelse break;
                        if (item.zero_count == null) continue;
                        const index = live.index_of(&key) orelse continue;
                        if (!try self.valid_item(item)) continue;
                        live.count -= 1;
                        live.entries[index] = live.entries[live.count];
                    }
                }
            }

            fn next(live: *LiveCursor, self: *Self) FlashError!?LiveEntry {
                if (live.fallback) |*cursor| {
                    var key: KeyBytes = undefined;
                    while (try cursor.next(self, &key)) |item| {
                        if (try self.valid_item(item) and try self.find(&key, item) == null)
                            return .{ .key = key, .item = .{ .offset = @intCast(item.offset), .len = @intCast(item.len) } };
                    }
                    return null;
                }
                if (live.count == 0) return null;
                live.count -= 1;
                return live.entries[live.count];
            }
        };

        const LiveWalk = struct {
            live: LiveCursor = .{},
            next_back: usize = 0,

            fn next(walk: *LiveWalk, self: *Self) FlashError!?LiveEntry {
                while (true) {
                    while (try walk.live.next(self)) |entry| {
                        if (entry.item.len != key_size) return entry;
                    }
                    if (walk.next_back > self.ring.data_count) return null;
                    try walk.live.load(self, walk.next_back);
                    walk.next_back += 1;
                }
            }
        };

        fn count_live_bytes(self: *Self) FlashError!usize {
            var total: usize = 0;
            var live: LiveCursor = .{};
            for (0..self.ring.data_count + 1) |back| {
                try live.load(self, back);
                while (try live.next(self)) |entry| total += item_stride(entry.item.len);
            }
            return total;
        }

        fn find(self: *Self, key: *const KeyBytes, after: ?Item) FlashError!?Item {
            for (0..self.ring.data_count + 1) |back| {
                const sector = older_sector(self.ring.active, back);
                var cursor: Cursor = .in_sector(sector);
                const start_after = if (after) |item|
                    if (sector == item.offset / erase_size) item.offset + item.stride() else null
                else
                    null;
                if (start_after) |offset| cursor.offset = offset;
                var latest: ?Item = null;
                var candidate: KeyBytes = undefined;
                while (try cursor.next(self, &candidate)) |item| {
                    if (item.zero_count == null) continue;
                    if (std.mem.eql(u8, key, &candidate) and try self.valid_item(item)) latest = item;
                }
                if (latest != null or start_after != null) return latest;
            }
            return null;
        }

        fn start_crc(len: usize) Crc {
            var bytes: [2]u8 = undefined;
            std.mem.writeInt(u16, &bytes, @intCast(len), .little);
            var crc = Crc.init();
            crc.update(&bytes);
            return crc;
        }

        fn crc_zeros(crc: u32) u32 {
            return @popCount(~crc);
        }

        fn valid_item(self: *Self, item: Item) FlashError!bool {
            const expected_zeros = item.zero_count orelse return false;
            var count = crc_zeros(item.crc);
            var crc = start_crc(item.len);
            var offset = item.offset + header_stride;
            var remaining = item.len;
            while (remaining >= 256) : (remaining -= 256) {
                try self.read_unit(offset, 256);
                crc.update(&self.scratch);
                count += zeros(&self.scratch);
                offset += 256;
            }
            try self.read_unit(offset, std.mem.alignForward(usize, remaining + 1, read_size));
            if (self.scratch[remaining] != 0) return false;
            crc.update(self.scratch[0..remaining]);
            count += zeros(self.scratch[0..remaining]);
            return count == expected_zeros and crc.final() == item.crc;
        }

        fn append(self: *Self, key: *const KeyBytes, value: []const u8, old_len: ?usize) (FlashError || error{Corrupt})!void {
            const size = item_stride(key_size + value.len);
            var compactions: usize = 0;
            while (self.full or size > sector_end(self.ring.active) - self.append_offset) : (compactions += 1) {
                if (compactions == sector_count - 1) return error.Corrupt;
                try self.compact();
            }
            // A compaction can drop the previous tombstone for this key.
            var previous_len = old_len;
            if (compactions != 0 and old_len == key_size) {
                previous_len = if (try self.find(key, null)) |item| item.len else null;
            }
            try self.write_item(self.append_offset, key, value);
            self.append_offset += size;
            if (previous_len) |len| self.live_bytes -= item_stride(len);
            self.live_bytes += size;
        }

        fn sector_end(sector: usize) usize {
            return sector_start(sector + 1);
        }

        fn write_item(self: *Self, offset: usize, key: *const KeyBytes, value: []const u8) FlashError!void {
            const len = key_size + value.len;
            var crc = start_crc(len);
            crc.update(key);
            crc.update(value);
            const checksum = crc.final();
            const count = crc_zeros(checksum) + zeros(key) + zeros(value);

            var header: [header_stride]u8 = @splat(0xff);
            const encoded_len: u16 = @intCast(len);
            std.mem.writeInt(u16, header[0..2], encoded_len, .little);
            std.mem.writeInt(u16, header[2..4], ~encoded_len, .little);
            std.mem.writeInt(u32, header[4..8], checksum, .little);
            std.mem.writeInt(u32, header[8..12], count, .little);
            std.mem.writeInt(u32, header[12..16], ~count, .little);
            for (0..header_stride / write_size) |i| {
                const pos = i * write_size;
                try self.program(offset + pos, header[pos..][0..write_size]);
            }

            var pos: usize = 0;
            while (pos <= len) : (pos += write_size) {
                var unit: [write_size]u8 = @splat(0xff);
                for (&unit, pos..) |*byte, index| {
                    if (index >= len) {
                        if (index == len) byte.* = 0;
                        break;
                    }
                    byte.* = if (index < key_size) key[index] else value[index - key_size];
                }
                try self.program(offset + header_stride + pos, &unit);
            }
        }

        fn compact(self: *Self) (FlashError || error{Corrupt})!void {
            if (self.ring.seq == std.math.maxInt(u32)) return error.Corrupt;
            const new = next_sector(self.ring.active);
            const source = next_sector(new);
            const reclaim = self.ring.data_count == sector_count - 2;
            try self.erase_if_dirty(new);
            try self.write_marker(new, self.ring.seq + 1);

            var dest = sector_start(new) + items_start;
            var dropped: usize = 0;
            if (reclaim) {
                var live: LiveCursor = .{};
                try live.load(self, self.ring.data_count);
                while (try live.next(self)) |entry| {
                    const item = entry.item;
                    const stride = item_stride(item.len);
                    if (item.len == key_size) {
                        dropped += stride;
                        continue;
                    }
                    var pos: usize = 0;
                    while (pos < stride) : (pos += write_size) {
                        try self.read_unit(@as(usize, item.offset) + pos, write_size);
                        const unit = self.scratch[0..write_size].*;
                        try self.program(dest + pos, &unit);
                    }
                    dest += stride;
                }
            }

            try self.mark_ready(new);
            if (reclaim) try self.erase_if_dirty(source);
            self.ring = .{
                .active = new,
                .seq = self.ring.seq + 1,
                .data_count = @min(self.ring.data_count + 1, sector_count - 2),
            };
            self.append_offset = dest;
            self.live_bytes -= dropped;
            self.full = false;
        }

        fn read_unit(self: *Self, offset: usize, len: usize) FlashError!void {
            errdefer self.state = .stale;
            try self.flash.read(@intCast(offset), self.scratch[0..len]);
        }

        fn read_bytes(self: *Self, offset: usize, dest: []u8) FlashError!void {
            var copied: usize = 0;
            while (copied < dest.len) {
                const addr = offset + copied;
                const start = std.mem.alignBackward(usize, addr, read_size);
                const skip = addr - start;
                const len = @min(dest.len - copied, 256 - skip);
                try self.read_unit(start, std.mem.alignForward(usize, skip + len, read_size));
                @memcpy(dest[copied..][0..len], self.scratch[skip..][0..len]);
                copied += len;
            }
        }

        fn range_erased(self: *Self, start: usize, end: usize) FlashError!bool {
            var offset = start;
            while (offset < end) {
                const len = @min(end - offset, 256);
                try self.read_unit(offset, len);
                if (!erased(self.scratch[0..len])) return false;
                offset += len;
            }
            return true;
        }

        fn erase_if_dirty(self: *Self, sector: usize) FlashError!void {
            errdefer self.state = .stale;
            const start = sector_start(sector);
            const end = sector_end(sector);
            if (try self.range_erased(start, end)) return;
            try self.flash.erase(@intCast(start));
            if (!try self.range_erased(start, end)) return error.VerifyFailed;
        }

        fn program(self: *Self, offset: usize, bytes: *const [write_size]u8) FlashError!void {
            errdefer self.state = .stale;
            try self.read_unit(offset, write_size);
            if (!erased(self.scratch[0..write_size])) return error.VerifyFailed;
            @memcpy(self.scratch[0..write_size], bytes);
            try self.flash.write(@intCast(offset), self.scratch[0..write_size]);
            try self.read_unit(offset, write_size);
            if (!std.mem.eql(u8, self.scratch[0..write_size], bytes)) return error.VerifyFailed;
        }
    };
}

/// In-memory NOR backend for host tests. Power stays off until disarm.
pub fn TestFlash(comptime program_bytes: usize, comptime read_bytes: usize, comptime erase_bytes: usize) type {
    return struct {
        const Self = @This();
        pub const write_size = program_bytes;
        pub const read_size = read_bytes;
        pub const erase_size = erase_bytes;
        pub const Error = error{ PowerLoss, Injected, InvalidAccess, NotErased };
        pub const Pattern = enum { none, seeded, all, keep_markers, clear_markers, marker_only, markers_seeded };
        pub const Fault = union(enum) {
            backend,
            cut: Pattern,
            late_error: Pattern,
            short_success: Pattern,
        };
        const Tripwire = struct {
            index: usize,
            fault: Fault,
            seed: u64,
        };

        mem: []u8,
        calls: usize = 0,
        mutations: usize = 0,
        dirty_program: bool = false,
        dead: bool = false,
        triggered: bool = false,
        tripped_erase: bool = false,
        tripwire: ?Tripwire = null,

        /// Inject on the zero-based I/O call for backend errors, or the
        /// zero-based program or erase for faults that can change flash.
        pub fn arm(self: *Self, index: usize, fault: Fault, seed: u64) void {
            self.disarm();
            self.tripwire = .{ .index = index, .fault = fault, .seed = seed };
        }

        pub fn disarm(self: *Self) void {
            self.calls = 0;
            self.mutations = 0;
            self.dead = false;
            self.triggered = false;
            self.tripped_erase = false;
            self.tripwire = null;
        }

        fn access(self: *Self, offset: usize, len: usize, unit: usize) Error![]u8 {
            if (offset % unit != 0 or len == 0 or len % unit != 0 or
                offset > self.mem.len or len > self.mem.len - offset)
                return error.InvalidAccess;
            return self.mem[offset..][0..len];
        }

        fn begin(self: *Self, mutating: bool) Error!?Tripwire {
            if (self.dead) return error.PowerLoss;
            const call = self.calls;
            const mutation = self.mutations;
            self.calls += 1;
            if (mutating) self.mutations += 1;
            const trip = self.tripwire orelse return null;
            switch (trip.fault) {
                .backend => if (call != trip.index) return null,
                .cut, .late_error, .short_success => if (!mutating or mutation != trip.index) return null,
            }
            self.triggered = true;
            switch (trip.fault) {
                .backend => return error.Injected,
                .cut => self.dead = true,
                .late_error, .short_success => {},
            }
            return trip;
        }

        pub fn read(self: *Self, offset: u32, dest: []u8) Error!void {
            if (dest.len > 256) return error.InvalidAccess;
            const region = try self.access(offset, dest.len, read_size);
            _ = try self.begin(false);
            @memcpy(dest, region);
        }

        pub fn write(self: *Self, offset: u32, bytes: []const u8) Error!void {
            if (bytes.len > 256) return error.InvalidAccess;
            const region = try self.access(offset, bytes.len, write_size);
            if (!erased(region)) {
                self.dirty_program = true;
                return error.NotErased;
            }

            if (try self.begin(true)) |trip| {
                const pattern = switch (trip.fault) {
                    .cut, .late_error, .short_success => |pattern| pattern,
                    .backend => return error.Injected,
                };
                var prng = std.Random.DefaultPrng.init(trip.seed);
                for (region, bytes) |*dest, src| {
                    const mask: u8 = switch (pattern) {
                        .none => 0,
                        .seeded => prng.random().int(u8),
                        .all => 0xff,
                        .keep_markers, .clear_markers, .marker_only, .markers_seeded => return error.InvalidAccess,
                    };
                    dest.* &= src | ~mask;
                }
                if (self.dead) return error.PowerLoss;
                if (trip.fault == .late_error) return error.Injected;
            } else {
                for (region, bytes) |*dest, src| dest.* &= src;
            }
        }

        pub fn erase(self: *Self, offset: u32) Error!void {
            const region = try self.access(offset, erase_size, erase_size);
            if (try self.begin(true)) |trip| {
                self.tripped_erase = true;
                const pattern = switch (trip.fault) {
                    .cut, .late_error, .short_success => |pattern| pattern,
                    .backend => return error.Injected,
                };
                var prng = std.Random.DefaultPrng.init(trip.seed);
                const marker_end = std.mem.alignForward(usize, 16, write_size);
                const items_start = marker_end + write_size;
                for (region, 0..) |*dest, i| {
                    const mask: u8 = switch (pattern) {
                        .none => 0,
                        .seeded => prng.random().int(u8),
                        .all => 0xff,
                        .keep_markers => if (i < items_start) 0 else 0xff,
                        .clear_markers => if (i < items_start) 0xff else 0,
                        .marker_only => if (i >= marker_end and i < items_start) 0xff else 0,
                        .markers_seeded => if (i < items_start) 0 else prng.random().int(u8),
                    };
                    dest.* |= mask;
                }
                if (self.dead) return error.PowerLoss;
                if (trip.fault == .late_error) return error.Injected;
            } else {
                @memset(region, 0xff);
            }
        }
    };
}

const testing = std.testing;

fn Evidence(comptime unit: usize, comptime sectors: usize, comptime sector_size: usize, comptime key_count: usize) type {
    return struct {
        const F = TestFlash(unit, if (unit == 4) 4 else 1, sector_size);
        const S = Store(*F, u8, .{ .sector_count = sectors, .max_value_len = 8 });
        const Image = [sector_size * sectors]u8;
        const Model = [key_count]?u32;
        const empty: Model = @splat(null);
        const Action = union(enum) {
            init,
            format,
            purge,
            get: u8,
            put: struct { key: u8, value: u32 },
            remove: u8,
        };
        const Check = enum { first_cut, backend, late_error };
        // The program patterns come first, followed by erase-only patterns.
        const patterns: []const F.Pattern = &.{ .none, .seeded, .all, .keep_markers, .clear_markers, .marker_only, .markers_seeded };

        fn run(s: *S, flash: *F, action: Action) !void {
            switch (action) {
                .init => try s.init(flash),
                .format => try s.format(flash),
                .purge => try s.purge(),
                .get => |key| _ = try s.fetch_as(key, u32),
                .put => |put| try s.store_as(put.key, put.value),
                .remove => |key| try s.remove(key),
            }
        }

        fn changed(model: Model, action: Action) Model {
            var result = model;
            switch (action) {
                .init, .purge, .get => {},
                .format => result = empty,
                .put => |put| result[put.key] = put.value,
                .remove => |key| result[key] = null,
            }
            return result;
        }

        fn expect_model(s: *S, flash: *F, before: Model, after: Model) !void {
            var matches_before = true;
            var matches_after = true;
            for (before, after, 0..) |old, new, key| {
                const actual = try s.fetch_as(@intCast(key), u32);
                matches_before = matches_before and actual == old;
                matches_after = matches_after and actual == new;
                if (actual != old and actual != new) {
                    std.debug.print("unit={} sectors={} key={} got={?} old={?} new={?}\n", .{ unit, sectors, key, actual, old, new });
                    return error.UnexpectedValue;
                }
            }
            try testing.expect(matches_before or matches_after);
            try testing.expect(!flash.dirty_program);
        }

        fn restore(s: *S, flash: *F, action: Action) !void {
            switch (action) {
                .init, .format => {},
                else => try s.init(flash),
            }
            flash.disarm();
        }

        const SecondCuts = struct {
            cases: usize = 0,
            reopen: bool = false,

            fn cover(self: *SecondCuts, image: Image, before: Model, after: Model) !void {
                defer self.cases += 1;
                if (self.cases % 16 != 0) return;
                var intact = image;
                var flash: F = .{ .mem = &intact };
                var s: S = .{};
                try s.init(&flash);
                const reopen_mutations = flash.mutations;
                if (reopen_mutations != 0) {
                    try sweep_second(image, .init, reopen_mutations, before, after);
                    self.reopen = true;
                }
                const restored = intact;
                flash.disarm();
                try s.purge();
                try sweep_second(restored, .purge, flash.mutations, before, after);
            }
        };

        fn sweep_second(image: Image, action: Action, count: usize, before: Model, after: Model) !void {
            for (0..count) |index| {
                for (patterns) |pattern| {
                    var mem = image;
                    var flash: F = .{ .mem = &mem };
                    var s: S = .{};
                    try restore(&s, &flash, action);
                    flash.arm(index, .{ .cut = pattern }, 0xa031 + index);
                    try testing.expectError(error.PowerLoss, run(&s, &flash, action));
                    const tripped_erase = flash.tripped_erase;
                    flash.disarm();
                    try s.init(&flash);
                    try expect_model(&s, &flash, before, after);
                    if (pattern == .all and !tripped_erase) break;
                }
            }
        }

        fn sweep(image: *Image, action: Action, before: Model, check: Check, second: ?*SecondCuts) !void {
            var good = image.*;
            var probe: F = .{ .mem = &good };
            var s: S = .{};
            try restore(&s, &probe, action);
            try run(&s, &probe, action);
            const after = changed(before, action);
            const count = if (check == .backend) probe.calls else probe.mutations;
            try expect_model(&s, &probe, after, after);

            for (0..count) |index| {
                for (if (check == .backend) patterns[0..1] else patterns) |pattern| {
                    var mem = image.*;
                    var flash: F = .{ .mem = &mem };
                    s = .{};
                    try restore(&s, &flash, action);
                    const fault: F.Fault = switch (check) {
                        .backend => .backend,
                        .first_cut => .{ .cut = pattern },
                        .late_error => .{ .late_error = pattern },
                    };
                    flash.arm(index, fault, 0x7b51 + 17 * index);
                    try testing.expectError(if (check == .first_cut) error.PowerLoss else error.Injected, run(&s, &flash, action));
                    try testing.expect(flash.triggered);
                    try testing.expectEqual(S.State.stale, s.state);
                    const tripped_erase = flash.tripped_erase;
                    flash.disarm();
                    if (second) |coverage| try coverage.cover(mem, before, after);
                    if (check == .first_cut) {
                        s = .{};
                        try s.init(&flash);
                    }
                    // Backend errors use the same handle so the next fetch must reopen it.
                    try expect_model(&s, &flash, before, after);
                    if (pattern == .all and !tripped_erase) break;
                }
            }
            image.* = good;
        }

        fn exercise_power() !void {
            var image: Image = @splat(0xff);
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try s.init(&flash);
            var second: SecondCuts = .{};
            _ = try sweep_wrapped(&image, .first_cut, &second);
            try s.init(&flash);
            try testing.expect(s.ring.seq > sectors);
            try testing.expect(second.reopen);
        }

        fn sweep_wrapped(image: *Image, check: Check, second: ?*SecondCuts) !Model {
            var model = empty;
            const steps = (sectors + 1) * (sector_size / S.item_stride(5) + 1);
            for (0..steps) |i| {
                const key: u8 = @intCast(i % model.len);
                const action: Action = if (i % 7 == 3) .{ .remove = key } else .{ .put = .{ .key = key, .value = @intCast(i * 0x0103 + 0x8040) } };
                try sweep(image, action, model, check, second);
                model = changed(model, action);
            }
            return model;
        }

        fn fill_active(s: *S, model: *Model) !void {
            try s.store_as(0, @as(u32, 11));
            model[0] = 11;
            try s.store_as(1, @as(u32, 22));
            model[1] = 22;
            var i: u32 = 30;
            while (S.item_stride(5) <= S.sector_end(s.ring.active) - s.append_offset) : (i += 1) {
                try s.store_as(0, i);
                model[0] = i;
            }
        }

        fn exercise_backend() !void {
            var image: Image = @splat(0xff);
            try sweep(&image, .init, empty, .backend, null);
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try s.init(&flash);
            var model = empty;
            try fill_active(&s, &model);
            try sweep(&image, .{ .get = 0 }, model, .backend, null);
            const put: Action = .{ .put = .{ .key = 0, .value = 1234 } };
            try sweep(&image, put, model, .backend, null);
            model = changed(model, put);
            try sweep(&image, .{ .remove = 1 }, model, .backend, null);
            model[1] = null;
            try sweep(&image, .format, model, .backend, null);
        }

        fn exercise_late_errors() !void {
            var image: Image = @splat(0xff);
            try sweep(&image, .init, empty, .late_error, null);
            const model = try sweep_wrapped(&image, .late_error, null);
            try sweep(&image, .format, model, .late_error, null);
        }

        fn exercise_purge() !void {
            var image: Image = @splat(0xff);
            var model = empty;
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try s.init(&flash);
            // A deletion on a ring that has never compacted.
            try s.store_as(0, @as(u32, 11));
            try s.store_as(1, @as(u32, 22));
            try s.remove(1);
            model[0] = 11;
            try check_purge(&image, model);

            try s.init(&flash);
            while (s.ring.seq <= sectors) {
                try fill_active(&s, &model);
            }
            try s.remove(1);
            model[1] = null;
            try check_purge(&image, model);
        }

        fn check_purge(image: *Image, model: Model) !void {
            var error_image = image.*;
            try sweep(&error_image, .purge, model, .backend, null);
            var second: SecondCuts = .{};
            try sweep(image, .purge, model, .first_cut, &second);
            var flash: F = .{ .mem = image };
            var s: S = .{};
            try s.init(&flash);
            try testing.expectEqual(S.item_stride(5), s.live_bytes);
            // Only the one still-live value can remain in any sector.
            for (0..sectors) |sector| {
                var cursor: S.Cursor = .in_sector(sector);
                while (try cursor.next(&s, null)) |item| {
                    var key: u8 = undefined;
                    try s.read_bytes(item.offset + std.mem.alignForward(usize, 16, unit), std.mem.asBytes(&key));
                    try testing.expectEqual(@as(u8, 0), key);
                    var value: u32 = undefined;
                    try s.read_bytes(item.offset + std.mem.alignForward(usize, 16, unit) + 1, std.mem.asBytes(&value));
                    try testing.expectEqual(model[0].?, value);
                }
            }
        }

        fn exercise_init_format() !void {
            var image: Image = @splat(0xff);
            try sweep(&image, .init, empty, .first_cut, null);
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try s.init(&flash);
            var model = empty;
            while (s.ring.seq <= sectors) try fill_active(&s, &model);
            try sweep(&image, .format, model, .first_cut, null);
            try testing.expect(erased(image[sector_size..]));
        }

        fn exercise_not_full() !void {
            var image: Image = @splat(0xff);
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try s.init(&flash);
            try s.store_as(0, @as(u32, 42));
            try s.init(&flash);
            try testing.expectEqual(@as(usize, 0), s.ring.data_count);
            const base = s.append_offset;
            // An erased header followed by a dirty tail still forces compaction.
            image[base + std.mem.alignForward(usize, 16, unit)] = 0;
            try s.init(&flash);
            try testing.expect(s.full);
            try s.store_as(1, @as(u32, 43));
            try testing.expectEqual(@as(u32, 2), s.ring.seq);
            try expect_model(&s, &flash, .{ 42, 43, null }, .{ 42, 43, null });
        }

        fn exercise_geometry() !void {
            var image: Image = @splat(0xff);
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            const Other = Store(*F, u8, .{ .sector_count = sectors, .max_value_len = 7 });
            var other: Other = .{};
            try s.init(&flash);
            try testing.expectError(error.FormatMismatch, other.init(&flash));
            try testing.expectError(error.NotOpen, other.purge());
            try other.format(&flash);
            try testing.expectError(error.FormatMismatch, s.init(&flash));
        }

        fn exercise_torn_foreign() !void {
            var image: Image = @splat(0xff);
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try s.init(&flash);
            const own_id = std.mem.readInt(u32, image[0..4], .little);
            const marker = image[sector_size..][0..16];
            const ready = sector_size + std.mem.alignForward(usize, 16, unit);

            // Both subset relationships, and a torn sequence with an intact
            // foreign ID pair. Readiness is irrelevant to foreign detection.
            for ([_]u32{ own_id & (own_id -% 1), own_id | (own_id +% 1) }) |foreign| {
                try testing.expect(foreign != own_id);
                std.mem.writeInt(u32, marker[0..4], foreign, .little);
                std.mem.writeInt(u32, marker[4..8], ~foreign, .little);
                marker[8] = 0x7f;
                try testing.expectError(error.FormatMismatch, s.init(&flash));
                try testing.expectError(error.NotOpen, s.fetch_as(0, u32));

                // Restore a bit of the foreign ID pair to erased. Even if a
                // raw ID field could be ours, the pair can no longer match.
                marker[0] |= 1;
                marker[4] |= 1;
                std.mem.writeInt(u32, marker[8..12], 100, .little);
                std.mem.writeInt(u32, marker[12..16], ~@as(u32, 100), .little);
                image[ready] = 0xfe;
                try s.init(&flash);
                try testing.expect(erased(image[sector_size..][0..sector_size]));
                try testing.expectEqual(@as(u32, 1), s.ring.seq);
            }

            try s.write_marker(1, 1);
            try s.mark_ready(1);
            try testing.expectError(error.Corrupt, s.init(&flash));
            try s.format(&flash);
            try expect_model(&s, &flash, empty, empty);
        }

        fn exercise_verify() !void {
            var image: Image = @splat(0xff);
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try s.init(&flash);
            flash.arm(0, .{ .short_success = .none }, 0);
            try testing.expectError(error.VerifyFailed, s.store_as(0, @as(u32, 7)));
            try testing.expectEqual(S.State.stale, s.state);
            flash.disarm();
            try expect_model(&s, &flash, empty, empty);

            image[s.append_offset] = 0;
            flash.disarm();
            try testing.expectError(error.VerifyFailed, s.store_as(0, @as(u32, 7)));
            try testing.expectEqual(@as(usize, 0), flash.mutations);
            try expect_model(&s, &flash, empty, empty);
            try s.store_as(0, @as(u32, 7));

            image[S.sector_start(S.next_sector(s.ring.active))] = 0;
            flash.arm(0, .{ .short_success = .none }, 0);
            try testing.expectError(error.VerifyFailed, s.init(&flash));
            try testing.expectEqual(S.State.stale, s.state);
            flash.disarm();
            try expect_model(&s, &flash, .{ 7, null, null }, .{ 7, null, null });
        }

        fn exercise_dirty() !void {
            var image: Image = undefined;
            var prng = std.Random.DefaultPrng.init(0x8827);
            prng.random().bytes(&image);
            var format_image = image;
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try s.init(&flash);
            try expect_model(&s, &flash, empty, empty);
            try testing.expect(erased(image[sector_size..][0..sector_size]));
            flash.mem = &format_image;
            try s.format(&flash);
            try expect_model(&s, &flash, empty, empty);
            try testing.expect(erased(format_image[sector_size..]));
        }

        fn exercise_capacity() !void {
            var image: Image = @splat(0xff);
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try testing.expectError(error.NotOpen, s.remove(0));
            try s.init(&flash);
            const stride = S.item_stride(9);
            const payload = sector_size - std.mem.alignForward(usize, 16, unit) - unit;
            const bound = (sectors - 1) * (payload - stride);
            const keys = (bound + stride - 1) / stride;
            var remaining = bound;
            for (0..keys) |i| {
                const size = @min(stride, remaining - (keys - i - 1) * S.item_stride(2));
                var len: usize = 1;
                while (S.item_stride(1 + len) < size) : (len += 1) {}
                const data: [8]u8 = @splat(0x35);
                try s.store(@intCast(i), data[0..len]);
                remaining -= S.item_stride(1 + len);
            }
            try testing.expectEqual(@as(usize, 0), remaining);
            try testing.expectEqual(bound, s.live_bytes);
            flash.disarm();
            try testing.expectError(error.NoSpace, s.store_as(250, @as(u8, 1)));
            try testing.expectError(error.EmptyValue, s.store(1, &.{}));
            try testing.expectError(error.ValueTooLong, s.store(1, &@as([9]u8, @splat(0))));
            try testing.expectError(error.BufferTooSmall, s.fetch(0, &.{}));
            try testing.expectError(error.LengthMismatch, s.fetch_as(0, [9]u8));
            try s.remove(250);
            try testing.expectEqual(@as(usize, 0), flash.mutations);
            try s.remove(0);
            flash.disarm();
            try s.remove(0);
            try testing.expectEqual(@as(usize, 0), flash.mutations);
            try testing.expectEqual(@as(?u8, null), try s.fetch_as(0, u8));
            try s.init(&flash);
            try testing.expect(s.live_bytes <= bound);
            try testing.expect(!flash.dirty_program);
        }
    };
}

fn matrix(comptime name: []const u8) !void {
    inline for (.{ 1, 4, 256 }) |unit| {
        inline for (.{ 2, 3, 5 }) |sectors| {
            const E = Evidence(unit, sectors, if (unit == 256) 4096 else 128, 3);
            try @field(E, name)();
        }
    }
}

test "power cut at every operation" {
    try matrix("exercise_power");
}

test "backend errors" {
    try matrix("exercise_backend");
}

test "late backend errors" {
    try matrix("exercise_late_errors");
}

test "purge" {
    try matrix("exercise_purge");
}

test "cut during first init and format" {
    try matrix("exercise_init_format");
}

test "ring not yet full" {
    try matrix("exercise_not_full");
}

test "geometry change" {
    try matrix("exercise_geometry");
}

test "torn foreign marker" {
    try matrix("exercise_torn_foreign");
}

test "verify program and erase" {
    try matrix("exercise_verify");
}

test "dirty fresh region" {
    try matrix("exercise_dirty");
}

test "capacity" {
    try matrix("exercise_capacity");
}

test "init and compacting store read counts" {
    const F = TestFlash(4, 4, 4096);
    inline for (.{ 2, 5 }) |sectors| {
        const S = Store(*F, u8, .{ .sector_count = sectors, .max_value_len = 8 });
        var image: [F.erase_size * sectors]u8 = @splat(0xff);
        var flash: F = .{ .mem = &image };
        var s: S = .{};
        try s.init(&flash);
        var i: usize = 0;
        while (s.ring.seq <= 2 * sectors or S.item_stride(2) <= S.sector_end(s.ring.active) - s.append_offset) : (i += 1)
            try s.store_as(@intCast(i % 100), @as(u8, @truncate(i)));

        const seq = s.ring.seq;
        flash.disarm();
        try s.init(&flash);
        const init_reads = flash.calls - flash.mutations;
        try testing.expect(init_reads < (if (sectors == 2) @as(usize, 2_000) else 6_000));

        flash.disarm();
        try s.store_as(5, @as(u8, 1));
        const store_reads = flash.calls - flash.mutations;
        try testing.expect(store_reads < 4_000);
        try testing.expect(s.ring.seq > seq);
        try testing.expectEqual(@as(?u8, 1), try s.fetch_as(5, u8));
    }
}

test "live key table overflow" {
    const F = TestFlash(4, 4, 4096);
    const S = Store(*F, u8, .{ .sector_count = 2, .max_value_len = 1 });
    var image: [2 * F.erase_size]u8 = @splat(0xff);
    var flash: F = .{ .mem = &image };
    var s: S = .{};
    try s.init(&flash);
    for (0..S.LiveCursor.limit + 1) |key| try s.store_as(@intCast(key), @as(u8, @intCast(key)));
    try s.store_as(0, @as(u8, 250));
    try s.remove(1);
    try s.init(&flash);
    try testing.expectEqual((S.LiveCursor.limit + 1) * S.item_stride(2), s.live_bytes);
    try s.purge();
    try s.init(&flash);
    try testing.expectEqual(S.LiveCursor.limit * S.item_stride(2), s.live_bytes);
    try testing.expectEqual(@as(?u8, 250), try s.fetch_as(0, u8));
    try testing.expectEqual(@as(?u8, null), try s.fetch_as(1, u8));
    for (2..S.LiveCursor.limit + 1) |key|
        try testing.expectEqual(@as(?u8, @intCast(key)), try s.fetch_as(@intCast(key), u8));
}

test "visit reports only live values after a torn update" {
    const F = TestFlash(4, 4, 128);
    const S = Store(*F, u8, .{ .sector_count = 3, .max_value_len = 4 });
    var image: [3 * F.erase_size]u8 = @splat(0xff);
    var flash: F = .{ .mem = &image };
    var s: S = .{};
    try s.init(&flash);
    try s.store_as(1, @as(u32, 10));
    try s.store_as(2, @as(u32, 20));
    try s.store_as(3, @as(u32, 30));
    try s.store_as(1, @as(u32, 11));
    try s.store_as(1, @as(u32, 12));
    try s.remove(2);
    try s.store_as(4, @as(u32, 40));
    try testing.expectEqual(@as(usize, 1), s.ring.data_count);

    // Program the update header and first body unit, then cut before the
    // final unit that commits it.
    flash.arm(5, .{ .cut = .none }, 0);
    try testing.expectError(error.PowerLoss, s.store_as(3, @as(u32, 31)));
    flash.disarm();
    try s.init(&flash);
    flash.disarm();

    var seen: [5]?u32 = @splat(null);
    var buffer: [4]u8 = undefined;
    try s.visit(&buffer, &seen, struct {
        fn record(values: *[5]?u32, key: u8, value: []const u8) !void {
            try testing.expect(key < values.len);
            try testing.expectEqual(null, values[key]);
            try testing.expectEqual(@as(usize, 4), value.len);
            values[key] = std.mem.bytesToValue(u32, value[0..4]);
        }
    }.record);
    try testing.expectEqual([5]?u32{ null, 12, null, 30, 40 }, seen);
    try testing.expectEqual(@as(usize, 0), flash.mutations);
}

test "remove_where resumes after cuts and compaction" {
    const F = TestFlash(4, 4, 128);
    const S = Store(*F, u8, .{ .sector_count = 3, .max_value_len = 4 });
    const matches = struct {
        fn even(_: void, key: u8) bool {
            return key % 2 == 0;
        }
    }.even;
    var image: [3 * F.erase_size]u8 = @splat(0xff);
    var flash: F = .{ .mem = &image };
    var s: S = .{};
    try s.init(&flash);
    for (0..6) |key| try s.store_as(@intCast(key), @as(u32, @intCast(key + 10)));
    try s.store_as(5, @as(u32, 20));
    try s.store_as(5, @as(u32, 25));
    const original = image;
    const seq = s.ring.seq;
    flash.disarm();
    try testing.expectEqual(@as(usize, 3), try s.remove_where({}, matches));
    try testing.expect(s.ring.seq > seq);
    const writes = flash.mutations;

    for (0..writes) |cut| {
        image = original;
        try s.init(&flash);
        flash.arm(cut, .{ .cut = .seeded }, 12);
        try testing.expectError(error.PowerLoss, s.remove_where({}, matches));
        flash.disarm();
        try s.init(&flash);
        var remaining: usize = 0;
        for (0..6) |index| {
            const key: u8 = @intCast(index);
            const value = try s.fetch_as(key, u32);
            if (matches({}, key)) {
                if (value) |old| {
                    try testing.expectEqual(@as(u32, key) + 10, old);
                    remaining += 1;
                }
            } else {
                try testing.expectEqual(@as(?u32, if (key == 5) 25 else @as(u32, key) + 10), value);
            }
        }
        try testing.expectEqual(remaining, try s.remove_where({}, matches));
        try testing.expectEqual(@as(usize, 0), try s.remove_where({}, matches));
        try testing.expect(!flash.dirty_program);
    }
}

test "sequence maximum rejects compaction before writing" {
    const E = Evidence(4, 3, 128, 3);
    var image: E.Image = @splat(0xff);
    var flash: E.F = .{ .mem = &image };
    var s: E.S = .{ .flash = &flash };
    try s.write_marker(0, std.math.maxInt(u32));
    try s.mark_ready(0);
    try s.init(&flash);
    var model = E.empty;
    try E.fill_active(&s, &model);
    flash.disarm();
    try testing.expectError(error.Corrupt, s.store_as(0, @as(u32, 1)));
    try testing.expectError(error.Corrupt, s.purge());
    try testing.expectError(error.Corrupt, s.remove(0));
    try testing.expectEqual(@as(usize, 0), flash.mutations);
    try E.expect_model(&s, &flash, model, model);
}

test "init rejects excessive live bytes" {
    const E = Evidence(4, 2, 128, 3);
    var image: E.Image = @splat(0xff);
    var flash: E.F = .{ .mem = &image };
    var s: E.S = .{};
    try s.init(&flash);
    // Write intact records directly, bypassing store's capacity check.
    const stride = E.S.item_stride(5);
    for (0..4) |key|
        try s.write_item(s.append_offset + key * stride, &.{@intCast(key)}, &.{ 1, 2, 3, 4 });
    try testing.expectError(error.Corrupt, s.init(&flash));
    try testing.expectError(error.NotOpen, s.fetch_as(0, u32));
}

test "store cuts during two compactions" {
    inline for (.{ 1, 4 }) |unit| {
        const E = Evidence(unit, 3, 128, 8);
        var image: E.Image = @splat(0xff);
        var flash: E.F = .{ .mem = &image };
        var s: E.S = .{};
        try s.init(&flash);
        const stride = E.S.item_stride(5);
        const per_sector = (E.S.sector_end(0) - s.append_offset) / stride;
        var model = E.empty;
        // Keep a full sector of live keys, then fill the active sector
        // with two keys and enough superseded items to force compaction.
        for (0..per_sector + 2) |key| {
            const value: u32 = @intCast(key + 100);
            try s.store_as(@intCast(key), value);
            model[key] = value;
        }
        const key: u8 = @intCast(per_sector);
        for (0..per_sector - 2) |i| {
            const value: u32 = @intCast(i + 200);
            try s.store_as(key, value);
            model[key] = value;
        }
        const seq = s.ring.seq;
        try E.sweep(&image, .{ .put = .{ .key = key, .value = 0xdead } }, model, .first_cut, null);
        try s.init(&flash);
        try testing.expectEqual(seq + 2, s.ring.seq);
    }
}

test "invalid store arguments leave stale flash untouched" {
    const E = Evidence(4, 2, 128, 3);
    var image: E.Image = @splat(0xff);
    var flash: E.F = .{ .mem = &image };
    var s: E.S = .{};
    try s.init(&flash);
    try s.store_as(0, @as(u32, 7));
    // Fail the reclaim erase. The preceding programs fill the same prefix
    // in the new sector as the marker, ready unit and item occupy here.
    flash.arm(s.append_offset / E.F.write_size, .{ .late_error = .none }, 0);
    try testing.expectError(error.Injected, s.purge());
    try testing.expect(flash.tripped_erase);
    flash.disarm();
    try testing.expectError(error.EmptyValue, s.store(0, &.{}));
    try testing.expectError(error.ValueTooLong, s.store(0, &@as([9]u8, @splat(0))));
    try testing.expectEqual(@as(usize, 0), flash.calls);
    try testing.expectEqual(@as(?u32, 7), try s.fetch_as(0, u32));
    try testing.expectEqual(@as(usize, 1), flash.mutations);
}

test "keys reject nested pointer fields" {
    try testing.expect(valid_key(extern struct { bytes: [4]u8 }));
    try testing.expect(!valid_key(extern struct { pointers: [2]?*u8 }));
    try testing.expect(!valid_key(extern struct { nested: extern struct { pointer: *const u8 } }));
}

test "repro: power cut at every flash unit after every prefix" {
    const E = Evidence(4, 4, 1024, 8);
    var image: E.Image = @splat(0xff);
    var flash: E.F = .{ .mem = &image };
    var s: E.S = .{};
    try s.init(&flash);
    var model = E.empty;
    // The draft replayed the same suffix from each prefix snapshot. Sweep
    // each distinct mutation in the shared trace once.
    for (0..120 + 200) |i| {
        const key: u8 = @intCast(i % model.len);
        const action: E.Action = .{ .put = .{ .key = key, .value = @intCast(i) } };
        try E.sweep(&image, action, model, .first_cut, null);
        model = E.changed(model, action);
    }
    try s.init(&flash);
    try testing.expect(s.ring.seq > 4);
}

test "torn item with a matching CRC" {
    const E = Evidence(256, 2, 4096, 3);
    var image: E.Image = @splat(0xff);
    var flash: E.F = .{ .mem = &image };
    var s: E.S = .{};
    try s.init(&flash);
    try s.store_as(1, @as(u32, 42));
    const offset = s.append_offset;

    const intended: [8]u8 = @splat(0);
    const torn = [_]u8{ 0x41, 0x06, 0x71, 0xdb, 0x01, 0, 0, 0 };
    const len_and_key = [_]u8{ 9, 0, 1 };
    var crc = std.hash.Crc32.init();
    crc.update(&len_and_key);
    var collision = crc;
    crc.update(&intended);
    collision.update(&torn);
    try testing.expectEqual(crc.final(), collision.final());

    try s.store(1, &intended);
    // Missing zero bits in the final program unit. The stored CRC and the
    // final zero byte still match, so the complemented count must reject it.
    @memcpy(image[offset + 256 + 1 ..][0..torn.len], &torn);
    try s.init(&flash);
    try testing.expect(s.full);
    try testing.expectEqual(@as(?u32, 42), try s.fetch_as(1, u32));
}

test "multi-unit native values and unaligned caller buffers" {
    const F = TestFlash(256, 4, 4096);
    const S = Store(*F, [260]u8, .{ .sector_count = 2, .max_value_len = 768 });
    var image: [8192]u8 = @splat(0xff);
    var flash: F = .{ .mem = &image };
    var s: S = .{};
    try s.init(&flash);

    var value: [768]u8 = undefined;
    for (&value, 0..) |*byte, i| byte.* = @truncate(i + i / 256);
    const key: [260]u8 = @splat(7);
    try s.store_as(key, value);
    try s.purge();
    try s.init(&flash);
    var dest: [769]u8 align(4) = undefined;
    const result = (try s.fetch(key, dest[1..])).?;
    try testing.expectEqualSlices(u8, &value, result);
    try testing.expectEqual(value, (try s.fetch_as(key, [768]u8)).?);
    try testing.expect(!flash.dirty_program);
}

test "a key larger than the live-key table compiles and keeps live bytes" {
    const F = TestFlash(4, 4, 8192);
    const S = Store(*F, [2048]u8, .{ .sector_count = 3, .max_value_len = 4 });
    var image: [3 * 8192]u8 = @splat(0xff);
    var flash: F = .{ .mem = &image };
    var s: S = .{};
    try s.init(&flash);
    for (0..9) |i| {
        const key: [2048]u8 = @splat(@intCast(i % 3));
        try s.store_as(key, @as(u32, @intCast(i)));
    }
    try s.remove(@splat(1));
    const tracked = s.live_bytes;
    try s.init(&flash);
    try testing.expectEqual(tracked, s.live_bytes);
    try s.purge();
    try testing.expectEqual(@as(?u32, 6), try s.fetch_as(@splat(0), u32));
    try testing.expectEqual(@as(?u32, null), try s.fetch_as(@splat(1), u32));
    try testing.expectEqual(@as(?u32, 8), try s.fetch_as(@splat(2), u32));
}
