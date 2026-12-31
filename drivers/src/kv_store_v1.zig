//! The store as it wrote format version 1. Not for use in firmware: it makes the regions
//! that the tests of the conversion open, on the host and in the board self-tests, and it says
//! what firmware with version 1 makes of a region. Its rules do not change any more.
const std = @import("std");
const Options = @import("kv_store.zig").Options;

fn erased(bytes: []const u8) bool {
    return std.mem.allEqual(u8, bytes, 0xff);
}

/// `a - b` in the count of live bytes. After a cut, an item can read differently later in the same
/// boot, and then version 1 takes away more than it has counted. A build with safety checks stopped
/// there, any other wraps. The tests go on, so with safety checks this is an error here.
inline fn less(a: usize, b: usize) error{Corrupt}!usize {
    if (std.debug.runtime_safety and b > a) return error.Corrupt;
    return a - b;
}

fn zeros(bytes: []const u8) u32 {
    var count: u32 = 0;
    for (bytes) |byte| count += @popCount(~byte);
    return count;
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
    const bound = (sector_count - 1) * (erase_size - items_start - max_stride);
    if (bound < max_stride) @compileError("live bytes bound cannot hold a maximum-stride item");

    const format_id = blk: {
        @setEvalBranchQuota(10_000);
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
        pub const StoreError = OpenError || error{ EmptyValue, ValueTooLong, NoSpace };
        pub const FormatError = FlashError;
        pub const RemoveError = OpenError;

        const live_bytes_max = bound;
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
            if (self.live_bytes > live_bytes_max) return error.Corrupt;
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

        pub fn store(self: *Self, key: Key, value: []const u8) StoreError!void {
            if (value.len == 0) return error.EmptyValue;
            if (value.len > max_value_len) return error.ValueTooLong;
            try self.ensure_open();
            const bytes = std.mem.asBytes(&key);
            const old = try self.find(bytes, null);
            const old_stride = if (old) |item| item.stride() else 0;
            const size = item_stride(key_size + value.len);
            if (size > try less(live_bytes_max, try less(self.live_bytes, old_stride))) return error.NoSpace;
            try self.append(bytes, value, if (old) |item| item.len else null);
        }

        pub fn remove(self: *Self, key: Key) RemoveError!void {
            try self.ensure_open();
            const bytes = std.mem.asBytes(&key);
            const old = (try self.find(bytes, null)) orelse return;
            if (old.value_len() != 0) try self.append(bytes, &.{}, old.len);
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
            if (previous_len) |len| self.live_bytes = try less(self.live_bytes, item_stride(len));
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
            self.live_bytes = try less(self.live_bytes, dropped);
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
