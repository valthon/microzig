//! Power-loss-safe key-value storage on a single-owner NOR flash region.
//! See docs/design/kv-store.md for the layout and recovery rules.
const std = @import("std");

/// Only for tests of the conversion, on the host and on boards: the store as it wrote version 1.
pub const version_1 = @import("kv_store_v1.zig");

pub const Options = struct {
    sector_count: usize,
    max_value_len: usize,
};

/// In the length of an item: a commit unit and a proof unit follow it.
const appended: u16 = 0x8000;
// Bit 0 of both halves of both words is 1, so neither, nor a part of one, reads as a length and its complement.
const commit_word = 0x3c5b_a5c1;
const guard_word = 0x2cd5_9a33;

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

/// What a value of `value_len` bytes counts against `capacity`.
pub fn value_size(comptime Flash: type, comptime Key: type, comptime options: Options, comptime value_len: usize) usize {
    if (value_len == 0 or value_len > options.max_value_len) @compileError("the value length must be between 1 and max_value_len");
    return Store(Flash, Key, options).item_size(@sizeOf(Key) + value_len);
}

/// The most that the values in a store can take together, each as `value_size` has it. A set of
/// values that keeps to it always fits.
pub fn capacity(comptime Flash: type, comptime Key: type, comptime options: Options) usize {
    return Store(Flash, Key, options).live_bytes_max;
}

/// Flash is a backend handle (a value or pointer). Offsets are region-relative
/// u32s. All flash operations are synchronous and return Flash.Error. A write
/// programs its bytes over whatever the target reads.
///
/// A store that version 1 of this driver wrote is converted by the first init,
/// once and one way. A backend whose `write_size` was another one at that time
/// declares that value as `v1_write_size`.
pub fn Store(comptime Flash: type, comptime Key: type, comptime options: Options) type {
    const Backend = switch (@typeInfo(Flash)) {
        .pointer => |pointer| pointer.child,
        else => Flash,
    };
    // Counts together with what the caller evaluates in the same declaration.
    @setEvalBranchQuota(10_000);
    const align_up = std.mem.alignForward;
    const read_size: usize = Backend.read_size;
    const write_size: usize = Backend.write_size;
    const erase_size: usize = Backend.erase_size;
    const sector_count = options.sector_count;
    const max_value_len = options.max_value_len;
    const key_size = @sizeOf(Key);
    // Every field starts on a unit.
    const unit: usize = @max(write_size, 4);
    const marker_len = 16;
    const header_len = 8;
    const slot_count = 3;

    if (!valid_key(Key)) @compileError("Key must be a pointer-free integer, enum, array or extern struct with a unique representation");
    if (!std.math.isPowerOfTwo(read_size) or !std.math.isPowerOfTwo(write_size) or
        !std.math.isPowerOfTwo(erase_size) or read_size > write_size or write_size > 256)
        @compileError("flash sizes must be powers of two with read_size <= write_size <= 256");
    if (sector_count < 2 or sector_count > std.math.maxInt(u16) or sector_count * erase_size > std.math.maxInt(u32))
        @compileError("flash region must contain at least two sectors and fit in u32 offsets");
    if (max_value_len == 0 or key_size + max_value_len > appended - 1)
        @compileError("key and maximum value length must fit in the item header, with room for a value");

    const marker_size = align_up(usize, marker_len, unit);
    const mask_len = align_up(usize, sector_count, 16) / 8;
    const slot_size = align_up(usize, 2 * mask_len, unit);
    const items_start = marker_size + slot_count * slot_size;
    const max_append = align_up(usize, header_len + key_size + max_value_len, unit) + 2 * unit;
    if (erase_size < items_start + max_append)
        @compileError("flash sector cannot hold a maximum-size item");
    const payload = erase_size - items_start;
    const bound = (sector_count - 1) * (payload - max_append);
    if (bound < max_append) @compileError("live bytes bound cannot hold a maximum-size item");

    const v1_unit: usize = if (@hasDecl(Backend, "v1_write_size")) Backend.v1_write_size else write_size;
    if (!std.math.isPowerOfTwo(v1_unit) or v1_unit < write_size or v1_unit > 256)
        @compileError("v1_write_size must be a power of two with write_size <= v1_write_size <= 256");
    const v1_ready = align_up(usize, marker_len, v1_unit);
    const v1_items_start = v1_ready + v1_unit;
    const v1_header_size = align_up(usize, 16, v1_unit);

    return struct {
        const Self = @This();
        const Crc = std.hash.Crc32;
        const FlashError = Backend.Error || error{VerifyFailed};
        /// `NoSpace` is a version 1 store that does not fit in the new format. Only `format` leads
        /// out of that, or firmware that knows version 1 if init has not written anything yet.
        pub const InitError = FlashError || error{ Corrupt, FormatMismatch, NoSpace };
        const OpenError = InitError || error{NotOpen};
        pub const FetchError = OpenError || error{BufferTooSmall};
        pub const FetchAsError = OpenError || error{LengthMismatch};
        pub const StoreError = OpenError || error{ EmptyValue, ValueTooLong };
        pub const FormatError = FlashError;
        pub const RemoveError = OpenError;
        pub const PurgeError = OpenError;

        const live_bytes_max = bound;
        const v1_id = format_id(1, v1_unit);
        const v2_id = format_id(2, write_size);
        /// A sector with all ones as `seq` would not be valid.
        const last_seq = std.math.maxInt(u32) - 1;

        const State = enum { closed, failed, stale, open };
        const KeyBytes = [key_size]u8;
        const Mask = std.bit_set.Static(sector_count);

        /// What the marker and the slots of one sector read.
        const Head = struct {
            kind: enum { erased, invalid, foreign, v1, v2 } = .invalid,
            seq: u32 = 0,
            ready: bool = false,
            /// The sectors of the log, if ready.
            mask: Mask = .empty,
            slot_exact: [slot_count]bool = @splat(false),
            slot_erased: [slot_count]bool = @splat(false),
            /// The ready unit of version 1 reads as `confirm_v1` writes it.
            v1_confirmed: bool = false,
        };
        const Heads = [sector_count]Head;
        const Found = enum { nothing, v1_format, store };

        state: State = .closed,
        flash: Flash = undefined,
        /// The sectors that hold the values, newest first.
        log: [sector_count]u16 = undefined,
        log_len: usize = 0,
        /// How many of them are of version 1: the oldest ones. None when init or format returns.
        v1_len: usize = 0,
        seq: u32 = 0,
        append_offset: usize = undefined,
        live_bytes: usize = undefined,
        /// Nothing at append_offset can be undecided: this session opened the sector or put guards there.
        settled: bool = false,
        /// Sectors that this session has erased and not used.
        blank: Mask = .empty,
        scratch: [256]u8 align(4) = undefined,

        pub fn init(self: *Self, flash: Flash) InitError!void {
            self.flash = flash;
            // An item that version 1 left undecided can verify at one read and not at the next.
            var tries: usize = 8;
            var confirmed: ?usize = null;
            while (true) {
                tries -= 1;
                self.state = .failed;
                return self.open(&confirmed) catch |err| {
                    if (err == error.VerifyFailed and tries != 0) continue;
                    self.state = switch (err) {
                        error.Corrupt, error.FormatMismatch, error.NoSpace => .failed,
                        else => .stale,
                    };
                    return err;
                };
            }
        }

        /// `confirmed` is the sector that this call of init has already confirmed.
        fn open(self: *Self, confirmed: *?usize) InitError!void {
            var heads: Heads = undefined;
            const found = try self.find_log(&heads);
            if (found == .store and self.v1_len == self.log_len) try self.check_room();
            const slots_settled = try self.settle(&heads, confirmed);
            if (found != .store) {
                try self.open_empty();
            } else {
                if (self.v1_len != 0) {
                    // The newest one first: every sector of version 2 is then newer than any of version 1.
                    while (self.v1_len != 0) try self.compact(self.log_len - self.v1_len);
                } else if (!try self.scan_active() or !slots_settled) {
                    try self.compact(0);
                }
                self.live_bytes = try self.count_live_bytes();
                if (self.live_bytes > live_bytes_max) return error.Corrupt;
            }
            self.state = .open;
        }

        pub fn format(self: *Self, flash: Flash) FormatError!void {
            self.flash = flash;
            self.state = .stale;
            var heads: Heads = undefined;
            const usable = if (self.find_log(&heads)) |_| self.seq < last_seq else |err| switch (err) {
                error.Corrupt, error.FormatMismatch => false,
                else => |other| return other,
            };
            if (usable) {
                var confirmed: ?usize = null;
                _ = try self.settle(&heads, &confirmed);
                try self.open_empty();
                try self.erase_free();
            } else {
                self.log_len = 0;
                self.v1_len = 0;
                self.seq = 0;
                for (0..sector_count) |sector| try self.erase(sector);
                try self.open_empty();
            }
            self.state = .open;
        }

        pub fn fetch(self: *Self, key: Key, dest: []u8) FetchError!?[]u8 {
            try self.ensure_open();
            const item = (try self.find_live(key)) orelse return null;
            const len = item.len - key_size;
            if (dest.len < len) return error.BufferTooSmall;
            try self.read_value(item.offset, std.mem.asBytes(&key), dest[0..len]);
            return dest[0..len];
        }

        /// Reads the native byte representation of T. Use the same type and
        /// representation that was passed to store_as.
        pub fn fetch_as(self: *Self, key: Key, comptime T: type) FetchAsError!?T {
            try self.ensure_open();
            const item = (try self.find_live(key)) orelse return null;
            if (item.len - key_size != @sizeOf(T)) return error.LengthMismatch;
            var value: T = undefined;
            try self.read_value(item.offset, std.mem.asBytes(&key), std.mem.asBytes(&value));
            return value;
        }

        /// Visit each live value once, in unspecified order. The callback
        /// may use the value only for the duration of the call and must not
        /// call back into this store. A buffer of max_value_len bytes fits all values.
        pub fn visit(self: *Self, buffer: []u8, context: anytype, comptime visitor: anytype) !void {
            try self.ensure_open();
            var walk: LiveWalk = .{};
            while (try walk.next(self)) |entry| {
                const len = entry.len - key_size;
                if (buffer.len < len) return error.BufferTooSmall;
                try self.read_value(entry.offset, &entry.key, buffer[0..len]);
                try visitor(context, std.mem.bytesToValue(Key, &entry.key), buffer[0..len]);
            }
        }

        pub fn store(self: *Self, key: Key, value: []const u8) StoreError!void {
            if (value.len == 0) return error.EmptyValue;
            if (value.len > max_value_len) return error.ValueTooLong;
            try self.ensure_open();
            const old_size = if (try self.find_live(key)) |item| item_size(item.len) else 0;
            const live_bytes = self.live_bytes - old_size + item_size(key_size + value.len);
            if (live_bytes > live_bytes_max) return error.NoSpace;
            try self.append(std.mem.asBytes(&key), value);
            self.live_bytes = live_bytes;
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
            const old = (try self.find_live(key)) orelse return;
            try self.append(std.mem.asBytes(&key), &.{});
            self.live_bytes -= item_size(old.len);
        }

        /// Remove live keys selected by a stable predicate. The predicate
        /// must not call back into this store. Each removal commits separately.
        pub fn remove_where(self: *Self, context: anytype, comptime matches: fn (@TypeOf(context), Key) bool) RemoveError!usize {
            try self.ensure_open();
            var removed: usize = 0;
            var walk: LiveWalk = .{};
            while (try walk.next(self)) |entry| {
                if (!matches(context, std.mem.bytesToValue(Key, &entry.key))) continue;
                const seq = self.seq;
                try self.append(&entry.key, &.{});
                self.live_bytes -= item_size(entry.len);
                removed += 1;
                // A compaction can move unvisited records into the new active
                // sector. Restart from there. Committed tombstones mask keys
                // already removed.
                if (self.seq != seq) walk = .{};
            }
            return removed;
        }

        /// Leaves no superseded or removed value in flash.
        pub fn purge(self: *Self) PurgeError!void {
            try self.ensure_open();
            for (0..self.log_len) |_| try self.compact(self.log_len - 1);
            try self.erase_free();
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

        fn in_log(self: *const Self, sector: usize) bool {
            return std.mem.findScalar(u16, self.log[0..self.log_len], @intCast(sector)) != null;
        }

        // Markers and slots.

        fn format_id(version: u32, version_unit: u32) u32 {
            @setEvalBranchQuota(10_000);
            var geometry: [6 * @sizeOf(u32)]u8 = undefined;
            for ([_]u32{ version, version_unit, erase_size, sector_count, key_size, max_value_len }, 0..) |field, i|
                std.mem.writeInt(u32, geometry[i * 4 ..][0..4], field, .little);
            return Crc.hash(&geometry);
        }

        fn slot_start(sector: usize, slot: usize) usize {
            return sector_start(sector) + marker_size + slot * slot_size;
        }

        fn slot_bytes(mask: Mask) [slot_size]u8 {
            var bytes: [slot_size]u8 = @splat(0xff);
            @memset(bytes[0..mask_len], 0);
            var sectors = mask.iterator(.{});
            while (sectors.next()) |sector| bytes[sector / 8] |= @as(u8, 1) << @intCast(sector % 8);
            for (bytes[0..mask_len], bytes[mask_len..][0..mask_len]) |byte, *inverse| inverse.* = ~byte;
            return bytes;
        }

        fn read_head(self: *Self, sector: usize) FlashError!Head {
            var head: Head = .{};
            var marker: [marker_len]u8 = undefined;
            try self.read_bytes(sector_start(sector), &marker);
            if (erased(&marker)) {
                head.kind = .erased;
                return head;
            }

            // A sector that was declared void has a bit that is zero in both halves of its last slot.
            var void_sector = false;
            var masks: [slot_count]Mask = undefined;
            for (&masks, 0..) |*mask, slot| {
                var bytes: [2 * mask_len]u8 = undefined;
                try self.read_bytes(slot_start(sector, slot), &bytes);
                head.slot_erased[slot] = erased(&bytes);
                mask.* = .empty;
                var exact = true;
                for (bytes[0..mask_len], bytes[mask_len..], 0..) |byte, inverse, i| {
                    if (byte != ~inverse) exact = false;
                    if (slot == slot_count - 1 and byte | inverse != 0xff) void_sector = true;
                    for (0..8) |bit| {
                        if (byte >> @intCast(bit) & 1 == 0) continue;
                        if (i * 8 + bit < sector_count) mask.set(i * 8 + bit) else exact = false;
                    }
                }
                head.slot_exact[slot] = exact and mask.isSet(sector) and mask.count() < sector_count;
            }

            const id = std.mem.readInt(u32, marker[0..4], .little);
            const seq = std.mem.readInt(u32, marker[8..12], .little);
            const seq_pair = std.mem.readInt(u32, marker[12..16], .little) == ~seq;
            // A cut erase can leave one unit reading zero beside one reading erased.
            if (std.mem.readInt(u32, marker[4..8], .little) != ~id or id == 0 or ~id == 0) return head;
            if (id != v1_id and id != v2_id) {
                // A cut marker of ours can read as another id, but not before its second pair is programmed.
                if (seq_pair) head.kind = .foreign;
                return head;
            }
            // Version 1 uses 0 to record a format.
            if (!seq_pair or ~seq == 0 or (seq == 0 and id == v2_id)) return head;
            head.seq = seq;
            if (id == v1_id) {
                var ready: [v1_unit]u8 = undefined;
                try self.read_bytes(sector_start(sector) + v1_ready, &ready);
                head.kind = .v1;
                head.ready = !erased(&ready);
                // Version 1 itself programs the lowest bit.
                ready[0] &= 0xfe;
                head.v1_confirmed = std.mem.allEqual(u8, &ready, 0);
                return head;
            }
            head.kind = .v2;
            for (masks, head.slot_exact, 0..) |mask, exact, slot| {
                if (!exact or (slot == 0 and void_sector)) continue;
                head.ready = true;
                head.mask = mask;
            }
            return head;
        }

        /// Reads every marker and slot once, and orders the log. Writes nothing.
        fn find_log(self: *Self, heads: *Heads) (FlashError || error{ Corrupt, FormatMismatch })!Found {
            self.log_len = 0;
            self.v1_len = 0;
            self.seq = 0;
            self.settled = false;
            self.blank = .empty;

            var newest: ?usize = null;
            var foreign = false;
            for (heads, 0..) |*head, sector| {
                head.* = try self.read_head(sector);
                if (head.kind == .foreign) foreign = true;
                if (!head.ready) continue;
                const best = heads[newest orelse sector];
                // A sector of version 1 counts only if none of version 2 is ready.
                if (newest == null or (head.kind == best.kind and head.seq > best.seq) or
                    (head.kind == .v2 and best.kind == .v1)) newest = sector;
            }
            // Beside a ready sector of ours it is a cut marker of ours that reads as another id.
            const active = newest orelse return if (foreign) error.FormatMismatch else .nothing;
            const kind = heads[active].kind;
            var v1_format: ?usize = null;
            for (heads, 0..) |*head, sector| {
                if (!head.ready or head.kind != kind) continue;
                for (heads[0..sector]) |*other| {
                    if (other.ready and other.kind == kind and other.seq == head.seq) return error.Corrupt;
                }
                if (head.seq == 0) v1_format = sector;
            }
            if (v1_format) |sector| {
                self.log[0] = @intCast(sector);
                self.log_len = 1;
                self.v1_len = 1;
                return .v1_format;
            }

            self.seq = heads[active].seq;
            if (kind == .v1) {
                for (0..sector_count - 1) |back| {
                    const sector = (active + sector_count - back) % sector_count;
                    const head = heads[sector];
                    if (back >= self.seq or !head.ready or head.kind != .v1 or head.seq != self.seq - back) break;
                    self.log[back] = @intCast(sector);
                    self.log_len += 1;
                }
                self.v1_len = self.log_len;
                return .store;
            }
            var members = heads[active].mask.iterator(.{});
            while (members.next()) |sector| {
                const head = heads[sector];
                if (head.kind != .v1 and head.kind != .v2) return error.Corrupt;
                if (sector != active and head.seq >= self.seq) return error.Corrupt;
                var at = self.log_len;
                while (at > 0 and heads[self.log[at - 1]].seq < head.seq) : (at -= 1) self.log[at] = self.log[at - 1];
                self.log[at] = @intCast(sector);
                self.log_len += 1;
                if (head.kind == .v1) self.v1_len += 1;
            }
            return .store;
        }

        /// Makes what `find_log` read permanent, and clears away what must not become an answer.
        /// Returns whether the slots of the active sector were beyond doubt already.
        fn settle(self: *Self, heads: *const Heads, confirmed: *?usize) FlashError!bool {
            var slots_settled = true;
            if (self.v1_len != self.log_len) {
                slots_settled = try self.confirm(&heads[self.log[0]], confirmed);
            } else if (self.log_len != 0) {
                try self.confirm_v1(heads, confirmed);
            }
            for (heads, 0..) |*head, sector| {
                if (head.ready or head.kind == .erased or self.in_log(sector)) continue;
                // The start of an erase could complete the first slot while it damages the copies.
                if (head.slot_erased[slot_count - 1])
                    try self.program_unchecked(slot_start(sector, slot_count - 1), &@as([slot_size]u8, @splat(0)));
                if (head.kind != .v2) try self.void_v1_marker(sector);
                try self.erase(sector);
            }
            return slots_settled;
        }

        /// The first slot may be the last thing that was written before a cut. The programs go once to a
        /// sector in a call of init: a second one would settle nothing.
        fn confirm(self: *Self, head: *const Head, confirmed: *?usize) FlashError!bool {
            const sector: usize = self.log[0];
            if (confirmed.* == sector) return false;
            if (head.slot_exact[slot_count - 1]) return true;
            for (1..slot_count) |slot| {
                if (head.slot_erased[slot]) try self.program_unchecked(slot_start(sector, slot), &slot_bytes(head.mask));
            }
            confirmed.* = sector;
            return false;
        }

        /// Version 1 erases the sector that a new one replaces after it programs the ready unit of the new
        /// one, and before anything else. If the replaced sector is still there, that unit is in doubt.
        fn confirm_v1(self: *Self, heads: *const Heads, confirmed: *?usize) FlashError!void {
            const sector: usize = self.log[0];
            const replaced = heads[(sector + 1) % sector_count];
            const in_doubt = heads[sector].seq == 0 or
                (replaced.kind == .v1 and replaced.ready and self.seq >= sector_count and replaced.seq == self.seq - (sector_count - 1));
            if (!in_doubt or heads[sector].v1_confirmed or confirmed.* == sector) return;
            try self.program_unchecked(sector_start(sector) + v1_ready, &@as([v1_unit]u8, @splat(0)));
            confirmed.* = sector;
        }

        /// While version 1 holds all values, the start of an erase could complete a cut marker of version 1 and
        /// program a bit of its ready unit, which would make that sector the newest. Zeros go over `~id` first.
        fn void_v1_marker(self: *Self, sector: usize) FlashError!void {
            if (self.v1_len == 0 or self.v1_len != self.log_len) return;
            var bytes: [align_up(usize, 8, unit)]u8 = @splat(0xff);
            @memset(bytes[4..8], 0);
            // With small units `id` itself is not programmed again.
            const skip = if (unit < 8) 4 else 0;
            try self.program_unchecked(sector_start(sector) + skip, bytes[skip..]);
        }

        /// Whether each sector of version 1 fits into one of version 2, and all values under the bound.
        fn check_room(self: *Self) InitError!void {
            for (0..self.log_len) |index| {
                if (try self.copied_bytes(index) > payload) return error.NoSpace;
            }
            if (try self.count_live_bytes() > live_bytes_max) return error.NoSpace;
        }

        // Each function with a table of live keys stays a function of its own, so that the stack never
        // holds two of them.

        noinline fn copied_bytes(self: *Self, index: usize) FlashError!usize {
            var total: usize = 0;
            var live: LiveCursor = .init(index);
            while (try live.next(self)) |entry| {
                if (entry.len != key_size or index != self.log_len - 1) total += item_size(entry.len);
            }
            return total;
        }

        // Items.

        /// An item is copied without the commit and proof units, and counts as that much.
        fn item_size(len: usize) usize {
            return align_up(usize, header_len + len, unit);
        }

        const Item = struct {
            offset: usize,
            len: usize,
            crc: u32,
            v1: bool = false,
            appended: bool = false,

            fn data(item: Item) usize {
                return item.offset + if (item.v1) v1_header_size else header_len;
            }
        };

        /// The items of a sector in the order in which they were written. See the parser in the design.
        const Cursor = struct {
            offset: usize,
            end: usize,
            v1: bool = false,
            last: ?Item = null,
            /// A header without its commit unit ended the items.
            open_item: bool = false,
            /// There is something else than a guard after the last item.
            junk: bool = false,

            /// The first unit of an item and the one after it, and the key if a transfer holds it.
            const window: usize = @max(2 * unit, @min(256, align_up(usize, header_len + key_size, read_size)));

            fn in_sector(sector: usize) Cursor {
                return .{ .offset = sector_start(sector) + items_start, .end = sector_start(sector + 1) };
            }

            /// The key that `key` gets is from another read than the CRC: `valid` has the one that counts.
            fn next(cursor: *Cursor, self: *Self, key: ?*KeyBytes) FlashError!?Item {
                if (cursor.v1) return cursor.next_v1(self, key);
                while (cursor.offset < cursor.end) {
                    const at = cursor.offset;
                    // What is beyond the sector is neither erased nor a guard.
                    var bytes: [window]u8 = @splat(0);
                    try self.read_bytes(at, bytes[0..@min(window, cursor.end - at)]);
                    if (erased(bytes[0..unit])) {
                        // A cut unit can read erased. What follows it does not.
                        if (try self.range_erased(at + unit, @min(cursor.end, at + 3 * unit))) return null;
                        cursor.offset += unit;
                        continue;
                    }

                    const field = std.mem.readInt(u16, bytes[0..2], .little);
                    const len = field & ~appended;
                    const is_appended = field & appended != 0;
                    const size = item_size(len) + if (is_appended) 2 * unit else 0;
                    if (std.mem.readInt(u16, bytes[2..4], .little) != ~field or len < key_size or
                        len > key_size + max_value_len or size > cursor.end - at)
                    {
                        if (!is_pattern(bytes[0..unit], guard_word)) cursor.junk = true;
                        cursor.offset += unit;
                        continue;
                    }

                    const item: Item = .{
                        .offset = at,
                        .len = len,
                        .crc = std.mem.readInt(u32, bytes[4..8], .little),
                        .appended = is_appended,
                    };
                    // The first unit of a header that a cut ended has a guard after it, or the end of the items.
                    const guarded = is_pattern(bytes[unit..][0..unit], guard_word);
                    var checked_key: KeyBytes = undefined;
                    if ((!is_appended or try self.reads_pattern(at + item_size(len), commit_word)) and
                        (!guarded or try self.valid(item, &checked_key)))
                    {
                        if (key) |dest| {
                            if (comptime header_len + key_size <= window)
                                dest.* = bytes[header_len..][0..key_size].*
                            else
                                try self.read_bytes(item.data(), dest);
                        }
                        cursor.offset += size;
                        cursor.last = item;
                        cursor.junk = false;
                        return item;
                    }
                    if (!guarded) {
                        cursor.open_item = true;
                        return null;
                    }
                    cursor.junk = true;
                    cursor.offset += unit;
                }
                return null;
            }

            fn next_v1(cursor: *Cursor, self: *Self, key: ?*KeyBytes) FlashError!?Item {
                const remaining = cursor.end - cursor.offset;
                if (remaining < v1_header_size) return null;
                var header: [header_len]u8 = undefined;
                try self.read_bytes(cursor.offset, &header);
                const len = std.mem.readInt(u16, header[0..2], .little);
                const size = v1_header_size + align_up(usize, @as(usize, len) + 1, v1_unit);
                if (std.mem.readInt(u16, header[2..4], .little) != ~len or len < key_size or
                    len > key_size + max_value_len or size > remaining) return null;
                const item: Item = .{
                    .offset = cursor.offset,
                    .len = len,
                    .crc = std.mem.readInt(u32, header[4..8], .little),
                    .v1 = true,
                };
                if (key) |dest| try self.read_bytes(item.data(), dest);
                cursor.offset += size;
                return item;
            }
        };

        fn start_crc(len: usize) Crc {
            var bytes: [2]u8 = undefined;
            std.mem.writeInt(u16, &bytes, @intCast(len), .little);
            var crc = Crc.init();
            crc.update(&bytes);
            return crc;
        }

        /// Whether the CRC of the item verifies. `key` gets the key from the same read.
        fn valid(self: *Self, item: Item, key: *KeyBytes) FlashError!bool {
            var crc = start_crc(item.len);
            var zero_count: u32 = @popCount(~item.crc);
            var pos: usize = 0;
            while (pos < item.len) {
                const bytes = try self.read_chunk(item.data() + pos, item.len - pos);
                if (pos < key_size) {
                    const len = @min(bytes.len, key_size - pos);
                    @memcpy(key[pos..][0..len], bytes[0..len]);
                }
                crc.update(bytes);
                if (item.v1) zero_count += zeros(bytes);
                pos += bytes.len;
            }
            if (crc.final() != item.crc) return false;
            if (!item.v1) return true;
            var counts: [8]u8 = undefined;
            try self.read_bytes(item.offset + 8, &counts);
            if (std.mem.readInt(u32, counts[0..4], .little) != zero_count or
                std.mem.readInt(u32, counts[4..8], .little) != ~zero_count) return false;
            const tail = try self.read_chunk(item.data() + item.len, 1);
            return tail[0] == 0;
        }

        /// Reads the value of a valid item. The CRC is taken over the bytes that the caller gets.
        fn read_value(self: *Self, offset: usize, key: *const KeyBytes, dest: []u8) FlashError!void {
            var expected: [4]u8 = undefined;
            try self.read_bytes(offset + 4, &expected);
            try self.read_bytes(offset + header_len + key_size, dest);
            var crc = start_crc(key_size + dest.len);
            crc.update(key);
            crc.update(dest);
            if (crc.final() == std.mem.readInt(u32, &expected, .little)) return;
            self.state = .stale;
            return error.VerifyFailed;
        }

        /// Finds the end of the items of the active sector. Returns whether it ends as a finished change leaves it.
        fn scan_active(self: *Self) FlashError!bool {
            var cursor: Cursor = .in_sector(self.log[0]);
            while (try cursor.next(self, null)) |_| {}
            self.append_offset = cursor.offset;
            if (cursor.open_item or cursor.junk) return false;
            if (cursor.last) |item| {
                // The proof unit says that the commit unit completed.
                if (item.appended and !try self.reads_pattern(item.offset + item_size(item.len) + unit, commit_word)) return false;
            }
            return self.range_erased(cursor.offset, cursor.end);
        }

        const LiveEntry = struct { key: KeyBytes, offset: u32, len: u16 };

        /// The items of one sector of the log that no newer sector replaces, one for each key. A pass
        /// decides all about its keys, from one read of each item.
        const LiveCursor = struct {
            // Bound the stack cost even for large keys. A sector with more keys takes more passes.
            // At least one entry, so keys too large for the 2 KiB table still compile.
            const limit: usize = @max(1, @min(128, 2048 / @sizeOf(LiveEntry), payload / item_size(key_size)));

            entries: [limit]LiveEntry = undefined,
            count: usize = 0,
            index: usize,
            /// The largest key of the passes before this one.
            floor: ?KeyBytes = null,
            /// There are keys above those of this pass.
            more: bool = true,

            fn init(index: usize) LiveCursor {
                return .{ .index = index };
            }

            fn items_of(self: *const Self, index: usize) Cursor {
                const sector = self.log[index];
                var cursor: Cursor = .in_sector(sector);
                if (index >= self.log_len - self.v1_len) {
                    cursor.v1 = true;
                    cursor.offset = sector_start(sector) + v1_items_start;
                }
                return cursor;
            }

            fn index_of(live: *const LiveCursor, key: *const KeyBytes) ?usize {
                for (live.entries[0..live.count], 0..) |*entry, index| {
                    if (std.mem.eql(u8, key, &entry.key)) return index;
                }
                return null;
            }

            fn largest(live: *const LiveCursor) usize {
                var result: usize = 0;
                for (live.entries[0..live.count], 0..) |*entry, index| {
                    if (std.mem.order(u8, &entry.key, &live.entries[result].key) == .gt) result = index;
                }
                return result;
            }

            fn pass(live: *LiveCursor, self: *Self) FlashError!void {
                live.more = false;
                var key: KeyBytes = undefined;
                var cursor = items_of(self, live.index);
                while (try cursor.next(self, null)) |item| {
                    if (!try self.valid(item, &key)) continue;
                    if (live.floor) |*floor| if (std.mem.order(u8, &key, floor) != .gt) continue;
                    var index = live.index_of(&key) orelse live.count;
                    if (index == limit) {
                        // Keep the smallest keys. The next pass takes those above them.
                        live.more = true;
                        index = live.largest();
                        if (std.mem.order(u8, &key, &live.entries[index].key) == .gt) continue;
                    }
                    if (index == live.count) live.count += 1;
                    live.entries[index] = .{ .key = key, .offset = @intCast(item.offset), .len = @intCast(item.len) };
                }
                if (live.more) live.floor = live.entries[live.largest()].key;

                // A valid newer record masks this sector's record, including
                // when the newer record is a tombstone.
                for (0..live.index) |newer| {
                    cursor = items_of(self, newer);
                    while (live.count != 0) {
                        const item = (try cursor.next(self, &key)) orelse break;
                        if (live.index_of(&key) == null or !try self.valid(item, &key)) continue;
                        const index = live.index_of(&key) orelse continue;
                        live.count -= 1;
                        live.entries[index] = live.entries[live.count];
                    }
                }
            }

            fn next(live: *LiveCursor, self: *Self) FlashError!?LiveEntry {
                while (live.count == 0) {
                    if (!live.more) return null;
                    try live.pass(self);
                }
                live.count -= 1;
                return live.entries[live.count];
            }
        };

        /// The live values of the whole log.
        const LiveWalk = struct {
            live: LiveCursor = .init(0),

            fn next(walk: *LiveWalk, self: *Self) FlashError!?LiveEntry {
                while (walk.live.index < self.log_len) {
                    while (try walk.live.next(self)) |entry| {
                        if (entry.len != key_size) return entry;
                    }
                    walk.live = .init(walk.live.index + 1);
                }
                return null;
            }
        };

        noinline fn count_live_bytes(self: *Self) FlashError!usize {
            var total: usize = 0;
            var walk: LiveWalk = .{};
            while (try walk.next(self)) |entry| total += item_size(entry.len);
            return total;
        }

        /// The newest item of the key, unless it is a tombstone.
        fn find_live(self: *Self, key: Key) FlashError!?Item {
            const bytes = std.mem.asBytes(&key);
            for (self.log[0..self.log_len]) |sector| {
                var cursor: Cursor = .in_sector(sector);
                var latest: ?Item = null;
                var candidate: KeyBytes = undefined;
                while (try cursor.next(self, &candidate)) |item| {
                    if (!std.mem.eql(u8, bytes, &candidate) or !try self.valid(item, &candidate)) continue;
                    if (std.mem.eql(u8, bytes, &candidate)) latest = item;
                }
                if (latest) |item| return if (item.len == key_size) null else item;
            }
            return null;
        }

        // Writing.

        fn room(self: *const Self) usize {
            return sector_start(self.log[0] + 1) - self.append_offset;
        }

        fn append(self: *Self, key: *const KeyBytes, value: []const u8) OpenError!void {
            const len = key_size + value.len;
            const size = item_size(len) + 2 * unit;
            const guards: usize = if (self.settled) 0 else 2;
            if (guards * unit + size <= self.room()) {
                for (0..guards) |_| {
                    try self.program_unchecked(self.append_offset, &pattern(guard_word));
                    self.append_offset += unit;
                }
                self.settled = true;
            } else {
                for (0..sector_count - 1) |_| {
                    try self.compact(if (self.log_len == sector_count - 1) self.log_len - 1 else null);
                    if (size <= self.room()) break;
                } else return error.Corrupt;
            }

            var crc = start_crc(len);
            crc.update(key);
            crc.update(value);
            const commit = self.append_offset + item_size(len);
            try self.write_item(self.append_offset, @as(u16, @intCast(len)) | appended, crc.final(), .{ .ram = .{ .key = key, .value = value } });
            try self.program(commit, &pattern(commit_word));
            try self.program(commit + unit, &pattern(commit_word));
            self.append_offset += size;
        }

        const Source = union(enum) {
            ram: struct { key: *const KeyBytes, value: []const u8 },
            /// The offset of the key and value.
            flash: usize,
        };

        fn write_item(self: *Self, offset: usize, len_field: u16, crc: u32, source: Source) FlashError!void {
            const len = len_field & ~appended;
            var header: [header_len]u8 = undefined;
            std.mem.writeInt(u16, header[0..2], len_field, .little);
            std.mem.writeInt(u16, header[2..4], ~len_field, .little);
            std.mem.writeInt(u32, header[4..8], crc, .little);

            var pos: usize = 0;
            while (pos < item_size(len)) : (pos += unit) {
                var bytes: [unit]u8 = @splat(0xff);
                const header_part = @min(unit, header_len -| pos);
                @memcpy(bytes[0..header_part], header[@min(pos, header_len)..][0..header_part]);
                const from = (pos + header_part) -| header_len;
                const data = bytes[header_part..][0..@min(unit - header_part, len - from)];
                switch (source) {
                    .flash => |start| try self.read_bytes(start + from, data),
                    .ram => |item| for (data, from..) |*byte, i| {
                        byte.* = if (i < key_size) item.key[i] else item.value[i - key_size];
                    },
                }
                try self.program(offset + pos, &bytes);
            }
        }

        fn free_sector(self: *const Self) usize {
            var sector: usize = if (self.log_len == 0) 0 else (self.log[0] + 1) % sector_count;
            while (self.in_log(sector)) sector = (sector + 1) % sector_count;
            return sector;
        }

        /// Opens a free sector as the newest of the log. The sector at `source` in the log leaves it, and
        /// what it holds that is live goes along.
        noinline fn compact(self: *Self, source: ?usize) InitError!void {
            if (self.seq >= last_seq) return error.Corrupt;
            const new = self.free_sector();
            try self.start_sector(new);
            var dest = sector_start(new) + items_start;
            var mask: Mask = .empty;
            mask.set(new);
            for (self.log[0..self.log_len], 0..) |sector, index| {
                if (index != source) mask.set(sector);
            }
            if (source) |index| {
                const oldest = index == self.log_len - 1;
                const source_header: usize = if (index >= self.log_len - self.v1_len) v1_header_size else header_len;
                var live: LiveCursor = .init(index);
                while (try live.next(self)) |entry| {
                    // A tombstone in the oldest sector has nothing left to hide.
                    if (entry.len == key_size and oldest) continue;
                    if (item_size(entry.len) > sector_start(new + 1) - dest) return error.NoSpace;
                    try self.copy_item(entry, source_header, dest);
                    dest += item_size(entry.len);
                }
            }
            try self.finish_sector(new, mask);

            const last = source orelse self.log_len;
            std.mem.copyBackwards(u16, self.log[1 .. last + 1], self.log[0..last]);
            self.log[0] = @intCast(new);
            if (source == null) self.log_len += 1;
            self.v1_len -|= 1;
            self.append_offset = dest;
        }

        fn copy_item(self: *Self, entry: LiveEntry, source_header: usize, dest: usize) FlashError!void {
            var crc_bytes: [4]u8 = undefined;
            try self.read_bytes(entry.offset + 4, &crc_bytes);
            const crc = std.mem.readInt(u32, &crc_bytes, .little);
            try self.write_item(dest, entry.len, crc, .{ .flash = entry.offset + source_header });
            // An undecided item of version 1 can read differently this time.
            var key: KeyBytes = undefined;
            if (try self.valid(.{ .offset = dest, .len = entry.len, .crc = crc }, &key) and
                std.mem.eql(u8, &key, &entry.key)) return;
            self.state = .stale;
            return error.VerifyFailed;
        }

        /// Opens a free sector as a log of its own.
        fn open_empty(self: *Self) FlashError!void {
            const new = self.free_sector();
            try self.start_sector(new);
            var mask: Mask = .empty;
            mask.set(new);
            try self.finish_sector(new, mask);
            self.log[0] = @intCast(new);
            self.log_len = 1;
            self.v1_len = 0;
            self.append_offset = sector_start(new) + items_start;
            self.live_bytes = 0;
        }

        fn start_sector(self: *Self, sector: usize) FlashError!void {
            if (!self.blank.isSet(sector)) {
                try self.void_v1_marker(sector);
                try self.erase(sector);
            }
            self.blank.unset(sector);
            const seq = self.seq + 1;
            var marker: [marker_size]u8 = @splat(0xff);
            for ([_]u32{ v2_id, ~v2_id, seq, ~seq }, 0..) |field, i|
                std.mem.writeInt(u32, marker[i * 4 ..][0..4], field, .little);
            try self.program(sector_start(sector), &marker);
        }

        /// Makes the sector the active one, with the first slot.
        fn finish_sector(self: *Self, sector: usize, mask: Mask) FlashError!void {
            for (0..slot_count) |slot| try self.program(slot_start(sector, slot), &slot_bytes(mask));
            self.seq += 1;
            self.settled = true;
        }

        fn erase_free(self: *Self) FlashError!void {
            for (0..sector_count) |sector| {
                if (!self.in_log(sector) and !self.blank.isSet(sector)) try self.erase(sector);
            }
        }

        // Flash.

        fn pattern(word: u32) [unit]u8 {
            var bytes: [unit]u8 = @splat(0);
            std.mem.writeInt(u32, bytes[0..4], word, .little);
            return bytes;
        }

        fn is_pattern(bytes: *const [unit]u8, word: u32) bool {
            return std.mem.readInt(u32, bytes[0..4], .little) == word and std.mem.allEqual(u8, bytes[4..], 0);
        }

        fn reads_pattern(self: *Self, offset: usize, word: u32) FlashError!bool {
            try self.read_unit(offset, unit);
            return is_pattern(self.scratch[0..unit], word);
        }

        fn read_unit(self: *Self, offset: usize, len: usize) FlashError!void {
            errdefer self.state = .stale;
            try self.flash.read(@intCast(offset), self.scratch[0..len]);
        }

        /// As much of a range of any alignment as one transfer holds. The next read ends its life.
        fn read_chunk(self: *Self, offset: usize, len: usize) FlashError![]const u8 {
            const start = std.mem.alignBackward(usize, offset, read_size);
            const skip = offset - start;
            const count = @min(len, self.scratch.len - skip);
            try self.read_unit(start, align_up(usize, skip + count, read_size));
            return self.scratch[skip..][0..count];
        }

        fn read_bytes(self: *Self, offset: usize, dest: []u8) FlashError!void {
            var copied: usize = 0;
            while (copied < dest.len) {
                const bytes = try self.read_chunk(offset + copied, dest.len - copied);
                @memcpy(dest[copied..][0..bytes.len], bytes);
                copied += bytes.len;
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

        fn erase(self: *Self, sector: usize) FlashError!void {
            errdefer self.state = .stale;
            try self.flash.erase(@intCast(sector_start(sector)));
            if (!try self.range_erased(sector_start(sector), sector_start(sector + 1))) return error.VerifyFailed;
            self.blank.set(sector);
        }

        /// Programs whatever the place reads, and does not read it back: a cut may have left it undecided.
        fn program_unchecked(self: *Self, offset: usize, bytes: []const u8) FlashError!void {
            errdefer self.state = .stale;
            var pos: usize = 0;
            while (pos < bytes.len) : (pos += write_size) {
                @memcpy(self.scratch[0..write_size], bytes[pos..][0..write_size]);
                try self.flash.write(@intCast(offset + pos), self.scratch[0..write_size]);
            }
        }

        fn program(self: *Self, offset: usize, bytes: []const u8) FlashError!void {
            errdefer self.state = .stale;
            var pos: usize = 0;
            while (pos < bytes.len) : (pos += unit) {
                const data = bytes[pos..][0..unit];
                if (!try self.range_erased(offset + pos, offset + pos + unit)) return error.VerifyFailed;
                try self.program_unchecked(offset + pos, data);
                try self.read_unit(offset + pos, unit);
                if (!std.mem.eql(u8, self.scratch[0..unit], data)) return error.VerifyFailed;
            }
        }
    };
}

/// In-memory NOR backend for host tests. Power stays off until disarm.
pub fn TestFlash(comptime program_bytes: usize, comptime read_bytes: usize, comptime erase_bytes: usize) type {
    return ConvertingTestFlash(program_bytes, read_bytes, erase_bytes, program_bytes);
}

/// TestFlash for a store that version 1 wrote with another program size.
pub fn ConvertingTestFlash(comptime program_bytes: usize, comptime read_bytes: usize, comptime erase_bytes: usize, comptime v1_program_bytes: usize) type {
    return struct {
        const Self = @This();
        pub const write_size = program_bytes;
        pub const read_size = read_bytes;
        pub const erase_size = erase_bytes;
        pub const v1_write_size = v1_program_bytes;
        pub const Error = error{ PowerLoss, Injected, InvalidAccess };

        /// What a fault makes of the bits that its program or erase was changing.
        pub const Pattern = enum {
            none,
            seeded,
            all,
            // For erases only, up to `programs_first`.
            keep_markers,
            clear_markers,
            slots_only,
            markers_seeded,
            // From here on they need `cells`.
            /// As measured on a SAMD21: some ones are lost, then all bits are zero, then ones come back.
            programs_first,
            undecided,
            one_undecided_rest_old,
            one_undecided_rest_new,
            /// Old, new and undecided.
            mixed,

            fn needs_cells(pattern: Pattern) bool {
                return @backingInt(pattern) >= @backingInt(Pattern.programs_first);
            }

            fn for_program(pattern: Pattern) bool {
                return switch (pattern) {
                    .keep_markers, .clear_markers, .slots_only, .markers_seeded, .programs_first => false,
                    else => true,
                };
            }
        };
        pub const Fault = union(enum) {
            backend,
            /// The read returns one wrong bit.
            wrong_read,
            cut: Pattern,
            late_error: Pattern,
            /// Leaves no bit undecided.
            short_success: Pattern,
        };
        const Tripwire = struct {
            index: usize,
            fault: Fault,
            seed: u64,
        };

        /// How the undecided bits read.
        pub const Reading = enum {
            zeros,
            ones,
            /// Drawn at each read.
            chance,
            mostly_zeros,
            mostly_ones,
            /// Drawn once for each time that the power comes on.
            steady,
            /// Each unit by itself as a `Picture` or by chance, the same until the power goes.
            pictures,
            /// The pictures change at some reads.
            drifting,
        };
        /// How a whole unit reads that a cut left undecided.
        pub const Picture = enum {
            by_reading,
            zeros,
            ones,
            /// As its first or its last program since the last complete erase would have left it.
            first_program,
            last_program,
        };
        /// What the model knows about a byte of `mem`.
        pub const Cell = struct {
            undecided: u8 = 0,
            picture: Picture = .by_reading,
            first: u8 = 0xff,
            last: u8 = 0xff,
            /// Since the last complete erase of the sector.
            programs: u8 = 0,
            faults: u8 = 0,
        };
        const picture_size: usize = @max(program_bytes, 4);

        mem: []u8,
        /// One for each byte of `mem`, or none: then a cut leaves each bit old or new.
        cells: []Cell = &.{},
        reading: Reading = .chance,
        prng: std.Random.DefaultPrng = .init(0),
        boot: u64 = 0,
        calls: usize = 0,
        mutations: usize = 0,
        dirty_program: bool = false,
        /// With `cells`: a unit had more programs than one, and one for each fault, since the last erase.
        over_programmed: bool = false,
        dead: bool = false,
        triggered: bool = false,
        tripped_erase: bool = false,
        tripwire: ?Tripwire = null,

        /// Inject on the zero-based I/O call for backend errors and wrong reads, or the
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
            self.boot = self.prng.random().int(u64);
        }

        fn access(self: *Self, offset: usize, len: usize, unit: usize) Error![]u8 {
            if (offset % unit != 0 or len == 0 or len % unit != 0 or
                offset > self.mem.len or len > self.mem.len - offset)
                return error.InvalidAccess;
            return self.mem[offset..][0..len];
        }

        fn cells_of(self: *Self, offset: usize, len: usize) []Cell {
            return if (self.cells.len == 0) &.{} else self.cells[offset..][0..len];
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
                .wrong_read => if (mutating or call != trip.index) return null,
                .cut, .late_error, .short_success => if (!mutating or mutation != trip.index) return null,
            }
            self.triggered = true;
            switch (trip.fault) {
                .backend => {
                    self.count_fault();
                    return error.Injected;
                },
                .cut => self.dead = true,
                .wrong_read, .late_error, .short_success => {},
            }
            return trip;
        }

        fn count_fault(self: *Self) void {
            for (self.cells) |*cell| cell.faults +|= 1;
        }

        fn finish(self: *Self, trip: Tripwire) Error!void {
            self.count_fault();
            switch (trip.fault) {
                .cut => return error.PowerLoss,
                .late_error => return error.Injected,
                .backend, .wrong_read, .short_success => {},
            }
        }

        fn pattern_of(trip: Tripwire) Pattern {
            return switch (trip.fault) {
                .cut, .late_error, .short_success => |pattern| pattern,
                .backend, .wrong_read => unreachable,
            };
        }

        fn undecided_reads(self: *Self, cell: *const Cell, offset: usize) u8 {
            const r = self.prng.random();
            const reading = self.reading;
            const unit = std.hash.int(self.boot +% (offset / picture_size) *% 0x9e37_79b9);
            const drawn: Picture = if (reading == .pictures or reading == .drifting) switch (unit % 8) {
                0, 1 => .ones,
                2 => .zeros,
                3, 4 => .first_program,
                5, 6 => .last_program,
                else => .by_reading,
            } else .by_reading;
            return switch (if (cell.picture == .by_reading) drawn else cell.picture) {
                .zeros => 0,
                .ones => 0xff,
                .first_program => cell.first,
                .last_program => cell.last,
                .by_reading => switch (reading) {
                    .zeros => 0,
                    .ones => 0xff,
                    .chance, .pictures, .drifting => r.int(u8),
                    .mostly_zeros => r.int(u8) & r.int(u8) & r.int(u8) & r.int(u8),
                    .mostly_ones => r.int(u8) | r.int(u8) | r.int(u8) | r.int(u8),
                    .steady => @truncate(std.hash.int(self.boot +% offset)),
                },
            };
        }

        pub fn read(self: *Self, offset: u32, dest: []u8) Error!void {
            if (dest.len > 256) return error.InvalidAccess;
            const region = try self.access(offset, dest.len, read_size);
            const trip = try self.begin(false);
            @memcpy(dest, region);
            if (self.reading == .drifting and self.prng.random().uintLessThan(u8, 64) == 0)
                self.boot = self.prng.random().int(u64);
            const cells = self.cells_of(offset, dest.len);
            for (dest[0..cells.len], cells, offset..) |*byte, *cell, at| {
                if (cell.undecided != 0) byte.* = (byte.* & ~cell.undecided) | (cell.undecided & self.undecided_reads(cell, at));
            }
            if (trip != null) {
                self.count_fault();
                dest[dest.len / 2] ^= 4;
            }
        }

        /// The bits of one byte that a fault changes, and those that it leaves undecided.
        const Split = struct { done: u8 = 0, undecided: u8 = 0 };

        fn split(pattern: Pattern, target: u8, r: std.Random, lone: *bool) Split {
            switch (pattern) {
                .none => return .{},
                .seeded => return .{ .done = target & r.int(u8) },
                .all => return .{ .done = target },
                .undecided => return .{ .undecided = target },
                .mixed => {
                    const undecided = target & r.int(u8);
                    return .{ .done = target & ~undecided & r.int(u8), .undecided = undecided };
                },
                .one_undecided_rest_old, .one_undecided_rest_new => {
                    const undecided = if (lone.*) target & (~target +% 1) else 0;
                    if (undecided != 0) lone.* = false;
                    return .{ .done = if (pattern == .one_undecided_rest_new) target & ~undecided else 0, .undecided = undecided };
                },
                .keep_markers, .clear_markers, .slots_only, .markers_seeded, .programs_first => unreachable,
            }
        }

        pub fn write(self: *Self, offset: u32, bytes: []const u8) Error!void {
            if (bytes.len > 256) return error.InvalidAccess;
            const region = try self.access(offset, bytes.len, write_size);
            const trip = try self.begin(true);
            if (!erased(region)) self.dirty_program = true;
            const cells = self.cells_of(offset, bytes.len);
            for (cells, bytes[0..cells.len]) |*cell, src| {
                if (cell.programs == 0) cell.first = src;
                cell.last = src;
                cell.programs +|= 1;
                if (cell.programs > @as(usize, cell.faults) + 1) self.over_programmed = true;
            }
            const fault = trip orelse {
                for (region, bytes) |*dest, src| dest.* &= src;
                return;
            };

            const pattern = pattern_of(fault);
            if (!pattern.for_program() or (pattern.needs_cells() and cells.len == 0)) return error.InvalidAccess;
            var prng = std.Random.DefaultPrng.init(fault.seed);
            const r = prng.random();
            // Which bit is the undecided one.
            var skip = if (r.boolean()) 0 else r.uintLessThan(usize, @min(bytes.len, 24));
            var lone = true;
            for (region, bytes, 0..) |*dest, src, i| {
                const undecided = if (cells.len == 0) 0 else cells[i].undecided;
                var held = false;
                const parts = split(pattern, dest.* & ~src & ~undecided, r, if (skip == 0) &lone else &held);
                skip -|= 1;
                dest.* &= ~parts.done;
                if (cells.len != 0 and fault.fault != .short_success) cells[i].undecided |= parts.undecided;
            }
            return self.finish(fault);
        }

        pub fn erase(self: *Self, offset: u32) Error!void {
            const region = try self.access(offset, erase_size, erase_size);
            const cells = self.cells_of(offset, erase_size);
            const fault = try self.begin(true) orelse {
                @memset(region, 0xff);
                @memset(cells, .{});
                return;
            };
            self.tripped_erase = true;

            const pattern = pattern_of(fault);
            if (pattern.needs_cells() and cells.len == 0) return error.InvalidAccess;
            defer if (fault.fault == .short_success) clear_undecided(region, cells);
            var prng = std.Random.DefaultPrng.init(fault.seed);
            const r = prng.random();
            if (pattern == .programs_first) {
                program_first(region, cells, r);
                return self.finish(fault);
            }
            const marker_end = std.mem.alignForward(usize, 16, picture_size);
            const items_start = marker_end + 3 * picture_size;
            const through = pattern != .none and r.boolean();
            var skip = if (r.boolean()) 0 else r.uintLessThan(usize, erase_size / 2);
            var lone = true;
            for (region, 0..) |*dest, i| {
                const undecided = if (cells.len == 0) 0 else cells[i].undecided;
                var held = false;
                const target = ~dest.* & ~undecided;
                const parts: Split = switch (pattern) {
                    .keep_markers => .{ .done = if (i < items_start) 0 else target },
                    .clear_markers => .{ .done = if (i < items_start) target else 0 },
                    .slots_only => .{ .done = if (i >= marker_end and i < items_start) target else 0 },
                    .markers_seeded => .{ .done = if (i < items_start) 0 else target & r.int(u8) },
                    else => split(pattern, target, r, if (skip == 0) &lone else &held),
                };
                skip -|= 1;
                dest.* |= parts.done;
                if (cells.len == 0) continue;
                const cell = &cells[i];
                if (parts.undecided != 0) {
                    cell.undecided |= parts.undecided;
                    cell.first = r.int(u8);
                    cell.last = r.int(u8);
                }
                if (pattern == .none) continue;
                // Bits that were undecided before turn to one with the others, or some of them do.
                const cleared = undecided & if (through) 0xff else r.int(u8);
                dest.* |= cleared;
                cell.undecided &= ~cleared;
            }
            return self.finish(fault);
        }

        /// A cut in an erase that programs first, in a sector of one or of four erase blocks.
        fn program_first(sector: []u8, sector_cells: []Cell, r: std.Random) void {
            const block_size = erase_size / @as(usize, if (r.boolean()) 1 else 4);
            const start = r.uintLessThan(usize, erase_size / block_size) * block_size;
            @memset(sector[0..start], 0xff);
            for (sector_cells[0..start]) |*cell| cell.undecided = 0;
            const block = sector[start..][0..block_size];
            const cells = sector_cells[start..][0..block_size];

            const leaves_undecided = r.uintLessThan(u8, 4) == 0;
            const sparse = r.uintLessThan(u8, 8);
            switch (r.uintLessThan(u8, 10)) {
                0...3 => {
                    // A few ones are lost, near the header or anywhere.
                    if (r.uintLessThan(u8, 4) != 0) clear_undecided(block, cells);
                    const from = if (r.boolean()) 0 else r.uintLessThan(usize, block_size);
                    const reach = @min(block_size - from, if (r.boolean()) block_size else 64);
                    for (0..r.uintLessThan(usize, 6)) |_| {
                        const at = from + r.uintLessThan(usize, reach);
                        lose(&block[at], &cells[at], @as(u8, 1) << r.int(u3), leaves_undecided);
                    }
                },
                4, 5 => {
                    if (r.uintLessThan(u8, 4) != 0) clear_undecided(block, cells);
                    for (block, cells) |*byte, *cell| {
                        var bits = r.int(u8);
                        for (0..sparse) |_| bits &= r.int(u8);
                        lose(byte, cell, bits, leaves_undecided);
                    }
                },
                // All bits are zero, and then the first or most of the ones are back.
                else => |phase| for (block, cells) |*byte, *cell| {
                    var ones: u8 = if (phase == 6) 0 else r.int(u8);
                    if (phase != 6) for (0..sparse) |_| {
                        if (phase == 7) ones &= r.int(u8) else ones |= r.int(u8);
                    };
                    byte.* = ones;
                    cell.undecided = if (leaves_undecided) r.int(u8) & r.int(u8) & ~ones else 0;
                },
            }
        }

        fn clear_undecided(block: []u8, cells: []Cell) void {
            for (block[0..cells.len], cells) |*byte, *cell| {
                byte.* &= ~cell.undecided;
                cell.undecided = 0;
            }
        }

        fn lose(byte: *u8, cell: *Cell, bits: u8, leaves_undecided: bool) void {
            if (leaves_undecided) {
                cell.undecided |= bits & byte.*;
            } else {
                byte.* &= ~bits;
                cell.undecided &= ~bits;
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
        /// What a change of `run` takes of the active sector.
        const field: usize = @max(unit, 4);
        const put_size = S.item_size(5) + 2 * field;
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
        const patterns: []const F.Pattern = &.{ .none, .seeded, .all, .keep_markers, .clear_markers, .slots_only, .markers_seeded };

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
            try testing.expect(s.seq > sectors);
            try testing.expect(second.reopen);
        }

        fn sweep_wrapped(image: *Image, check: Check, second: ?*SecondCuts) !Model {
            var model = empty;
            const steps = (sectors + 1) * (sector_size / put_size + 1);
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
            while (put_size <= s.room()) : (i += 1) {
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
            while (s.seq <= sectors) {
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
            try testing.expectEqual(S.item_size(5), s.live_bytes);
            // Only the one still-live value can remain in any sector.
            for (0..sectors) |sector| {
                var cursor: S.Cursor = .in_sector(sector);
                while (try cursor.next(&s, null)) |item| {
                    var key: u8 = undefined;
                    try s.read_bytes(item.data(), std.mem.asBytes(&key));
                    try testing.expectEqual(@as(u8, 0), key);
                    var value: u32 = undefined;
                    try s.read_bytes(item.data() + 1, std.mem.asBytes(&value));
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
            while (s.seq <= sectors) try fill_active(&s, &model);
            try sweep(&image, .format, model, .first_cut, null);
            try s.init(&flash);
            try expect_one_sector(&s, &image);
        }

        fn expect_one_sector(s: *S, image: *const Image) !void {
            try testing.expectEqual(@as(usize, 1), s.log_len);
            for (0..sectors) |sector| {
                if (sector != s.log[0]) try testing.expect(erased(image[S.sector_start(sector)..][0..sector_size]));
            }
        }

        fn exercise_not_full() !void {
            var image: Image = @splat(0xff);
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try s.init(&flash);
            try s.store_as(0, @as(u32, 42));
            try s.init(&flash);
            try testing.expectEqual(@as(usize, 1), s.log_len);
            // An erased unit followed by a dirty one still forces a rewrite.
            image[s.append_offset + field] = 0;
            try s.init(&flash);
            try testing.expectEqual(@as(u32, 2), s.seq);
            try s.store_as(1, @as(u32, 43));
            try testing.expectEqual(@as(u32, 2), s.seq);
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
            const with_store = image;
            const marker = image[sector_size..][0..16];

            // Both subset relationships.
            for ([_]u32{ own_id & (own_id -% 1), own_id | (own_id +% 1) }) |foreign| {
                try testing.expect(foreign != own_id);
                image = @splat(0xff);
                std.mem.writeInt(u32, marker[0..4], foreign, .little);
                std.mem.writeInt(u32, marker[4..8], ~foreign, .little);
                std.mem.writeInt(u32, marker[8..12], 100, .little);
                std.mem.writeInt(u32, marker[12..16], ~@as(u32, 100), .little);
                const intact = image;
                try testing.expectError(error.FormatMismatch, s.init(&flash));
                try testing.expectError(error.NotOpen, s.fetch_as(0, u32));
                try testing.expectEqual(intact, image);

                // A cut marker of ours can read as a foreign pair and a torn sequence, or
                // as anything beside a store. The first pair of a foreign one can be torn.
                for (0..3) |case| {
                    image = intact;
                    switch (case) {
                        0 => marker[8] = 0x7f,
                        1 => {
                            marker[0] |= 1;
                            marker[4] |= 1;
                        },
                        else => image[0..sector_size].* = with_store[0..sector_size].*,
                    }
                    try s.init(&flash);
                    try testing.expect(erased(image[sector_size..][0..sector_size]));
                    try testing.expectEqual(@as(u32, 1), s.seq);
                }
            }

            s.seq = 0;
            try s.start_sector(1);
            var mask: S.Mask = .empty;
            mask.set(1);
            try s.finish_sector(1, mask);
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

            try s.store_as(0, @as(u32, 7));
            image[s.append_offset] = 0;
            flash.disarm();
            try testing.expectError(error.VerifyFailed, s.store_as(0, @as(u32, 8)));
            try testing.expectEqual(@as(usize, 0), flash.mutations);
            try expect_model(&s, &flash, .{ 7, null, null }, .{ 7, null, null });

            // The first erase of a purge.
            image[S.sector_start(s.free_sector())] = 0;
            s.blank = .empty;
            flash.arm(0, .{ .short_success = .none }, 0);
            try testing.expectError(error.VerifyFailed, s.purge());
            try testing.expect(flash.tripped_erase);
            try testing.expectEqual(S.State.stale, s.state);
            flash.disarm();
            try expect_model(&s, &flash, .{ 7, null, null }, .{ 7, null, null });

            // An open starts again: the void slot, then the erase.
            image[S.sector_start(s.free_sector())] = 0;
            flash.arm(field / unit, .{ .short_success = .none }, 0);
            try s.init(&flash);
            try testing.expect(flash.tripped_erase);
            try testing.expectEqual(field / unit + 2, flash.mutations);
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
            try expect_one_sector(&s, &image);
            flash.mem = &format_image;
            try s.format(&flash);
            try expect_model(&s, &flash, empty, empty);
            try expect_one_sector(&s, &format_image);
        }

        fn exercise_capacity() !void {
            var image: Image = @splat(0xff);
            var flash: F = .{ .mem = &image };
            var s: S = .{};
            try testing.expectError(error.NotOpen, s.remove(0));
            try s.init(&flash);
            const stride = std.mem.alignForward(usize, 8 + 9, field);
            const payload = sector_size - std.mem.alignForward(usize, 16, field) - 3 * field;
            const bound = (sectors - 1) * (payload - stride - 2 * field);
            try testing.expectEqual(bound, capacity(*F, u8, .{ .sector_count = sectors, .max_value_len = 8 }));
            try testing.expectEqual(stride, value_size(*F, u8, .{ .sector_count = sectors, .max_value_len = 8 }, 8));
            const keys = (bound + stride - 1) / stride;
            var remaining = bound;
            for (0..keys) |i| {
                const size = @min(stride, remaining - (keys - i - 1) * S.item_size(2));
                var len: usize = 1;
                while (S.item_size(1 + len) < size) : (len += 1) {}
                const data: [8]u8 = @splat(0x35);
                try s.store(@intCast(i), data[0..len]);
                remaining -= S.item_size(1 + len);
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
        while (s.seq <= 2 * sectors or S.item_size(2) + 8 <= s.room()) : (i += 1)
            try s.store_as(@intCast(i % 100), @as(u8, @truncate(i)));

        const seq = s.seq;
        flash.disarm();
        try s.init(&flash);
        const init_reads = flash.calls - flash.mutations;
        try testing.expect(init_reads < (if (sectors == 2) @as(usize, 2_000) else 6_000));

        flash.disarm();
        try s.store_as(5, @as(u8, 1));
        const store_reads = flash.calls - flash.mutations;
        try testing.expect(store_reads < 4_000);
        try testing.expect(s.seq > seq);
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
    try testing.expectEqual(S.LiveCursor.limit * S.item_size(2), s.live_bytes);
    try s.purge();
    try s.init(&flash);
    try testing.expectEqual(S.LiveCursor.limit * S.item_size(2), s.live_bytes);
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
    try testing.expectEqual(@as(usize, 2), s.log_len);

    // Program the whole update, then cut before the unit that commits it.
    flash.arm(4, .{ .cut = .none }, 0);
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
    const seq = s.seq;
    flash.disarm();
    try testing.expectEqual(@as(usize, 3), try s.remove_where({}, matches));
    try testing.expect(s.seq > seq);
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
    s.seq = E.S.last_seq - 1;
    try s.open_empty();
    s.state = .open;
    var model = E.empty;
    try E.fill_active(&s, &model);
    flash.disarm();
    try testing.expectError(error.Corrupt, s.store_as(0, @as(u32, 1)));
    try testing.expectError(error.Corrupt, s.purge());
    try testing.expectError(error.Corrupt, s.remove(0));
    try testing.expectEqual(@as(usize, 0), flash.mutations);
    try s.init(&flash);
    try E.expect_model(&s, &flash, model, model);
    try s.format(&flash);
    try testing.expectEqual(@as(u32, 1), s.seq);
    try E.expect_model(&s, &flash, E.empty, E.empty);
}

test "init rejects excessive live bytes" {
    const E = Evidence(4, 2, 128, 3);
    var image: E.Image = @splat(0xff);
    var flash: E.F = .{ .mem = &image };
    var s: E.S = .{};
    try s.init(&flash);
    // Write intact records directly, bypassing store's capacity check.
    for (0..5) |i| {
        const key = [_]u8{@intCast(i)};
        const value: [4]u8 = .{ 1, 2, 3, 4 };
        var crc = E.S.start_crc(5);
        crc.update(&key);
        crc.update(&value);
        try s.write_item(s.append_offset + i * E.S.item_size(5), 5, crc.final(), .{ .ram = .{ .key = &key, .value = &value } });
    }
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
        var model = E.empty;
        var prng: std.Random.DefaultPrng = .init(1);
        for (0..1000) |i| {
            const before = image;
            try s.init(&flash);
            const seq = s.seq;
            const action: E.Action = .{ .put = .{ .key = prng.random().uintLessThan(u8, 8), .value = @intCast(i + 100) } };
            try E.run(&s, &flash, action);
            if (s.seq == seq + 2) {
                image = before;
                break try E.sweep(&image, action, model, .first_cut, null);
            }
            model = E.changed(model, action);
        } else return error.TestUnexpectedResult;
    }
}

test "invalid store arguments leave stale flash untouched" {
    const E = Evidence(4, 2, 128, 3);
    var image: E.Image = @splat(0xff);
    var flash: E.F = .{ .mem = &image };
    var s: E.S = .{};
    try s.init(&flash);
    try s.store_as(0, @as(u32, 7));
    // Fail the erase of the new sector.
    flash.arm(0, .{ .late_error = .none }, 0);
    try testing.expectError(error.Injected, s.purge());
    try testing.expect(flash.tripped_erase);
    flash.disarm();
    try testing.expectError(error.EmptyValue, s.store(0, &.{}));
    try testing.expectError(error.ValueTooLong, s.store(0, &@as([9]u8, @splat(0))));
    try testing.expectEqual(@as(usize, 0), flash.calls);
    try testing.expectEqual(@as(?u32, 7), try s.fetch_as(0, u32));
    try testing.expectEqual(@as(usize, 0), flash.mutations);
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
    try testing.expect(s.seq > 4);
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
    // Missing zero bits in the only unit of the item. The stored CRC still
    // matches, so the missing commit unit must reject it.
    @memcpy(image[offset + 8 + 1 ..][0..torn.len], &torn);
    @memset(image[offset + 256 ..][0 .. 2 * 256], 0xff);
    try s.init(&flash);
    try testing.expectEqual(@as(u32, 2), s.seq);
    try testing.expectEqual(@as(?u32, 42), try s.fetch_as(1, u32));
}

test "multi-unit native values and unaligned caller buffers" {
    const F = TestFlash(256, 4, 8192);
    const S = Store(*F, [260]u8, .{ .sector_count = 2, .max_value_len = 768 });
    var image: [2 * F.erase_size]u8 = @splat(0xff);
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
