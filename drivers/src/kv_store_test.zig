//! Tests of the key-value store on a flash on which a cut leaves undecided bits: random and
//! exhaustive cuts, the conversion of version 1, and every row of the tables in
//! docs/design/kv-store.md. The backend here follows what the store does with a reader of its own.
const std = @import("std");
const kv_store = @import("kv_store");
const version_1 = kv_store.version_1;
const testing = std.testing;
/// How many times as many random runs as in a normal test.
const effort = @import("options").effort;
const Random = std.Random;

const Geometry = struct {
    write: usize,
    read: usize,
    sector: usize,
    sectors: usize,
    longest: usize,
    v1_write: usize,
};
const words: Geometry = .{ .write = 4, .read = 4, .sector = 256, .sectors = 3, .longest = 20, .v1_write = 4 };
const words_2: Geometry = .{ .write = 4, .read = 4, .sector = 256, .sectors = 2, .longest = 20, .v1_write = 4 };
const words_5: Geometry = .{ .write = 4, .read = 1, .sector = 256, .sectors = 5, .longest = 20, .v1_write = 4 };
/// Each ready slot takes two units.
const words_17: Geometry = .{ .write = 4, .read = 4, .sector = 256, .sectors = 17, .longest = 20, .v1_write = 4 };
const bytes: Geometry = .{ .write = 1, .read = 1, .sector = 256, .sectors = 3, .longest = 20, .v1_write = 1 };
const quads: Geometry = .{ .write = 16, .read = 1, .sector = 2048, .sectors = 3, .longest = 60, .v1_write = 256 };
const pages_64: Geometry = .{ .write = 64, .read = 4, .sector = 1024, .sectors = 3, .longest = 90, .v1_write = 64 };
const pages_256: Geometry = .{ .write = 256, .read = 1, .sector = 4096, .sectors = 3, .longest = 300, .v1_write = 256 };
const all_geometries = [_]Geometry{ words, words_2, words_5, words_17, bytes, quads, pages_64, pages_256 };
const main_geometries = [_]Geometry{ words, bytes, quads, pages_64, pages_256 };

/// What a program or an erase is for. A cut can come in each.
const Step = enum {
    erase,
    marker,
    copy,
    slot_1,
    slot_2,
    slot_3,
    guard,
    first_unit,
    rest_of_item,
    commit,
    proof,
    confirm,
    void_slot,
    discard,
    v1_confirm,
    v1_zeros,
};
/// What an open can find.
const Row = enum {
    free_erased,
    free_v2,
    free_v1,
    opening_v2,
    opening_v1,
    opening_invalid,
    active_v2,
    active_v1,
    data_v2,
    data_v1,
    data_not_ready,
    foreign_beside_store,
    no_store,
    store_v2,
    store_v1,
    store_mixed,
    v1_format,
    foreign,
    same_seq,
    named_invalid,
    named_newer,
    copied_item,
    appended_item,
    item_before_guard,
    header_before_guard,
    guard,
    erased_unit,
    junk,
    open_item,
    end_erased,
    end_of_sector,
    certain,
    no_proof,
    dirty_tail,
};
const Call = enum { init, format, fetch, fetch_as, visit, store, remove, remove_where, purge };
const State = enum { closed, failed, stale, open };
const Refusal = enum { Corrupt, FormatMismatch, NoSpace, NotOpen, EmptyValue, ValueTooLong, BufferTooSmall, LengthMismatch, VerifyFailed };

/// What the tests before the last one have reached.
const reached = struct {
    var cuts: std.EnumArray(Step, usize) = .initFill(0);
    var rows: std.EnumArray(Row, usize) = .initFill(0);
    var calls: std.EnumArray(Call, std.EnumArray(State, usize)) = .initFill(.initFill(0));
    var refusals: std.EnumArray(Refusal, usize) = .initFill(0);
    var repeated_opens: usize = 0;
    var tests: usize = 0;

    fn count(array: anytype, key: @TypeOf(array.*).Key) void {
        array.getPtr(key).* += 1;
    }
};

const keys = 4;
const Value = struct { version: u16, len: u16 };
const Op = union(enum) {
    store: struct { key: u32, len: u16 },
    remove: u32,
    remove_where: u32,
    purge,
    format,

    fn selects(mask: u32, key: u32) bool {
        return mask >> @intCast(key) & 1 != 0;
    }
};

fn Rig(comptime g: Geometry) type {
    return struct {
        const Self = @This();
        const unit: usize = @max(g.write, 4);
        const size = g.sector * g.sectors;
        const Nor = kv_store.ConvertingTestFlash(g.write, g.read, g.sector, g.v1_write);
        const Mask = std.bit_set.Static(g.sectors);
        const marker_size = std.mem.alignForward(usize, 16, unit);
        const mask_len = std.mem.alignForward(usize, g.sectors, 16) / 8;
        const slot_size = std.mem.alignForward(usize, 2 * mask_len, unit);
        const items_start = marker_size + 3 * slot_size;
        const v1_ready = std.mem.alignForward(usize, 16, g.v1_write);
        const v1_items_start = v1_ready + g.v1_write;
        const head_len = @max(items_start, v1_items_start);
        const options: kv_store.Options = .{ .sector_count = g.sectors, .max_value_len = g.longest };
        const S = kv_store.Store(Device, u32, options);
        const S1 = version_1.Store(OldDevice, u32, options);
        const capacity = kv_store.capacity(Device, u32, options);

        mem: [size]u8 = @splat(0xff),
        cells: [size]Nor.Cell = @splat(.{}),
        nor: Nor = .{ .mem = &.{} },
        s: S = .{},
        old: S1 = .{},
        /// The changes go to version 1.
        with_v1: bool = false,
        prng: Random.DefaultPrng = .init(0),

        now: [keys]?Value = @splat(null),
        /// The other value that a key can have after a cut change.
        maybe: [keys]??Value = @splat(null),
        version: u16 = 0,
        format_failed: bool = false,

        // What the store has read and does, as `Device` sees it.
        first_read: [g.sectors * head_len]u8 = undefined,
        first_known: [g.sectors * head_len]bool = @splat(false),
        last_read: [size]u8 = @splat(0xff),
        attempts: usize = 0,
        decided: bool = true,
        parsed: bool = true,
        found: Found = .nothing,
        log: Mask = .empty,
        v1_log: Mask = .empty,
        opening: Mask = .empty,
        active: usize = 0,
        just_erased: Mask = .empty,
        /// The next read is that of a marker that was just programmed.
        reads_back: bool = false,
        /// The last read was all erased.
        saw_erased: bool = false,
        /// The sector that got its marker last.
        fresh: usize = g.sectors,
        formatting: bool = false,
        item_len: usize = 0,
        step: Step = .erase,
        cut_step: ?Step = null,
        erase_pattern: Nor.Pattern = .all,
        /// Cut the first program or erase of this step after `cut_skip` of them.
        cut_on: ?Step = null,
        cut_skip: usize = 0,
        cut_fault: Nor.Fault = .{ .cut = .undecided },
        cut_place: struct { usize, usize } = .{ 0, 0 },
        cut_at: usize = 0,
        erase_fails: bool = false,
        log_touched: ?Step = null,
        row_over_programmed: bool = false,
        /// Version 1 has started again after a cut.
        v1_repaired: bool = false,

        const Found = enum { nothing, v1_format, store, foreign, corrupt };

        const Device = struct {
            rig: *Self,

            pub const Error = Nor.Error;
            pub const write_size = g.write;
            pub const read_size = g.read;
            pub const erase_size = g.sector;
            pub const v1_write_size = g.v1_write;

            pub fn read(device: Device, offset: u32, dest: []u8) Error!void {
                const rig = device.rig;
                try rig.flash().read(offset, dest);
                rig.saw_read(offset, dest);
            }

            pub fn write(device: Device, offset: u32, data: []const u8) Error!void {
                const rig = device.rig;
                rig.before_write(offset);
                if (rig.cut_now()) {
                    rig.cut_place = .{ offset / unit * unit, unit };
                    rig.cut_at = offset;
                }
                try rig.flash().write(offset, data);
                rig.after_write(offset, data);
            }

            pub fn erase(device: Device, offset: u32) Error!void {
                const rig = device.rig;
                rig.before_erase(offset / g.sector);
                if (rig.erase_fails) return;
                if (rig.cut_now()) {
                    rig.cut_place = .{ offset, g.sector };
                    switch (rig.nor.tripwire.?.fault) {
                        .cut, .late_error, .short_success => |*pattern| pattern.* = rig.erase_pattern,
                        else => {},
                    }
                }
                try rig.flash().erase(offset);
                rig.just_erased.set(offset / g.sector);
            }
        };

        /// The same flash with the program size that version 1 had.
        const OldDevice = struct {
            rig: *Self,

            pub const Error = Nor.Error;
            pub const write_size = g.v1_write;
            pub const read_size = g.read;
            pub const erase_size = g.sector;

            pub fn read(device: OldDevice, offset: u32, dest: []u8) Error!void {
                return device.rig.flash().read(offset, dest);
            }

            pub fn write(device: OldDevice, offset: u32, data: []const u8) Error!void {
                const rig = device.rig;
                if (rig.trips_now()) {
                    rig.cut_place = .{ offset, data.len };
                    rig.cut_at = offset;
                }
                return rig.flash().write(offset, data);
            }

            pub fn erase(device: OldDevice, offset: u32) Error!void {
                const rig = device.rig;
                if (rig.trips_now()) {
                    rig.cut_place = .{ offset, g.sector };
                    rig.nor.tripwire.?.fault = .{ .cut = rig.erase_pattern };
                }
                return rig.flash().erase(offset);
            }
        };

        fn flash(rig: *Self) *Nor {
            rig.nor.mem = &rig.mem;
            rig.nor.cells = &rig.cells;
            return &rig.nor;
        }

        /// Copies a rig, whose stores then use the flash of the copy.
        fn copy(rig: *Self, from: *const Self) void {
            rig.* = from.*;
            rig.s.flash = .{ .rig = rig };
            rig.old.flash = .{ .rig = rig };
        }

        // Faults.

        fn power_on(rig: *Self, reading: Nor.Reading) void {
            rig.nor.reading = reading;
            rig.nor.disarm();
            rig.cut_on = null;
            rig.s = .{};
        }

        /// Without a new boot. Counts from here.
        fn arm(rig: *Self, index: usize, fault: Nor.Fault) void {
            rig.nor.calls = 0;
            rig.nor.mutations = 0;
            rig.nor.triggered = false;
            rig.nor.tripwire = .{ .index = index, .fault = fault, .seed = rig.prng.random().int(u64) };
            rig.erase_pattern = rig.prng.random().enumValue(ErasePattern).pattern();
            rig.cut_step = null;
        }

        fn arm_step(rig: *Self, step: Step, skip: usize, fault: Nor.Fault) void {
            rig.arm(std.math.maxInt(usize), fault);
            rig.cut_on = step;
            rig.cut_skip = skip;
        }

        fn calm(rig: *Self) void {
            rig.nor.tripwire = null;
            rig.cut_on = null;
            rig.nor.mutations = 0;
            rig.nor.calls = 0;
        }

        fn trips_now(rig: *const Self) bool {
            const trip = rig.nor.tripwire orelse return false;
            return !rig.nor.dead and trip.index == rig.nor.mutations and trip.fault != .backend and trip.fault != .wrong_read;
        }

        fn cut_now(rig: *Self) bool {
            if (rig.cut_on == rig.step) {
                if (rig.cut_skip == 0) {
                    rig.nor.tripwire.?.index = rig.nor.mutations;
                    rig.cut_on = null;
                } else rig.cut_skip -= 1;
            }
            if (!rig.trips_now()) return false;
            rig.cut_step = rig.step;
            reached.count(&reached.cuts, rig.step);
            return true;
        }

        const ProgramPattern = enum {
            none,
            all,
            undecided,
            one_undecided_rest_old,
            one_undecided_rest_new,
            mixed,

            fn pattern(self: ProgramPattern) Nor.Pattern {
                return switch (self) {
                    inline else => |tag| @field(Nor.Pattern, @tagName(tag)),
                };
            }
        };
        const ErasePattern = enum {
            none,
            all,
            undecided,
            one_undecided_rest_old,
            one_undecided_rest_new,
            mixed,
            programs_first,
            programs_first_too,
            programs_first_as_well,

            fn pattern(self: ErasePattern) Nor.Pattern {
                return switch (self) {
                    .programs_first, .programs_first_too, .programs_first_as_well => .programs_first,
                    inline else => |tag| @field(Nor.Pattern, @tagName(tag)),
                };
            }
        };

        fn any_cut(r: Random) Nor.Fault {
            return .{ .cut = r.enumValue(ProgramPattern).pattern() };
        }

        /// A cut, or an error after which the power is still on.
        fn any_fault(r: Random) Nor.Fault {
            const pattern = r.enumValue(ProgramPattern).pattern();
            return switch (r.uintLessThan(u8, 6)) {
                0, 1, 2 => .{ .cut = pattern },
                3 => .{ .late_error = pattern },
                4 => .{ .short_success = pattern },
                else => .backend,
            };
        }

        fn any_reading(r: Random) Nor.Reading {
            return r.enumValue(Nor.Reading);
        }

        fn was_fault(rig: *const Self, err: anyerror) bool {
            if (!rig.nor.triggered) return false;
            return switch (err) {
                error.PowerLoss, error.Injected => true,
                error.VerifyFailed => rig.nor.tripwire != null and rig.nor.tripwire.?.fault == .short_success,
                else => false,
            };
        }

        // What the store sees and does.

        fn start_attempt(rig: *Self) void {
            rig.attempts += 1;
            rig.first_known = @splat(false);
            rig.decided = false;
            rig.parsed = false;
            rig.just_erased = .empty;
            rig.fresh = g.sectors;
        }

        fn saw_read(rig: *Self, offset: usize, data: []const u8) void {
            // An open forgets the log, and then reads the marker of the first sector first.
            // With units of its size the store also reads that marker before and after it programs it.
            const before_program = unit == 16 and rig.fresh == g.sectors and rig.just_erased.isSet(0) and rig.saw_erased and
                std.mem.allEqual(u8, rig.last_read[0..g.sector], 0xff);
            if (offset == 0 and data.len == 16 and rig.s.log_len == 0 and rig.s.seq == 0 and !before_program and !rig.reads_back) rig.start_attempt();
            rig.reads_back = false;
            rig.saw_erased = std.mem.allEqual(u8, data, 0xff);
            @memcpy(rig.last_read[offset..][0..data.len], data);
            if (rig.decided) return;
            for (data, offset..) |byte, at| {
                if (at % g.sector >= head_len) return;
                const index = at / g.sector * head_len + at % g.sector;
                if (!rig.first_known[index]) rig.first_read[index] = byte;
                rig.first_known[index] = true;
            }
        }

        fn before_write(rig: *Self, offset: usize) void {
            rig.decide();
            const sector = offset / g.sector;
            const at = offset % g.sector;
            const in_log = rig.log.isSet(sector);
            if (at < marker_size) {
                rig.step = if (rig.just_erased.isSet(sector)) .marker else .v1_zeros;
                if (rig.step == .marker) rig.fresh = sector;
            } else if (rig.v1_log.isSet(sector)) {
                rig.step = .v1_confirm;
            } else if (at < items_start) {
                rig.step = if (sector == rig.fresh)
                    @fromBackingInt(@intCast(@backingInt(Step.slot_1) + (at - marker_size) / slot_size))
                else if (in_log) .confirm else .void_slot;
            } else if (!in_log) {
                rig.step = .copy;
            } else if (!rig.s.settled) {
                rig.step = .guard;
            } else {
                const item = std.mem.alignForward(usize, 8 + rig.item_len, unit);
                const rel = offset - rig.s.append_offset;
                rig.step = if (rel < unit) .first_unit else if (rel < item) .rest_of_item else if (rel < item + unit) .commit else .proof;
            }
            if (rig.step != .confirm and rig.step != .v1_confirm and rig.step != .void_slot) rig.parse();
            if (in_log and (rig.step == .void_slot or rig.step == .v1_zeros)) rig.log_touched = rig.step;
            // Version 1 can have started a shorter log after a cut, whose ready units are finished.
            if (rig.v1_repaired and rig.step == .v1_confirm) {
                for (rig.cells[offset..][0..g.write]) |*cell| cell.faults = @max(cell.faults, cell.programs);
            }
        }

        fn after_write(rig: *Self, offset: usize, data: []const u8) void {
            const sector = offset / g.sector;
            const end = offset % g.sector + data.len;
            rig.reads_back = rig.step == .marker;
            if (rig.step == .slot_1 and end == marker_size + slot_size) {
                // From here on the new mask is the log.
                rig.log = .empty;
                const mask = rig.mem[sector * g.sector + marker_size ..][0..mask_len];
                for (0..g.sectors) |i| {
                    if (mask[i / 8] >> @intCast(i % 8) & 1 != 0) rig.log.set(i);
                }
                rig.v1_log.setIntersection(rig.log);
                rig.active = sector;
                rig.found = .store;
            }
            if (g.write == 64 and !rig.v1_repaired) {
                // Eight programs for each four pages of a SAMD21, up to one cut.
                const row = offset / 256 * 256;
                var programs: usize = 0;
                for (0..4) |page| programs += rig.cells[row + page * 64].programs;
                if (programs > 8 and rig.cells[offset].faults <= 1) rig.row_over_programmed = true;
            }
        }

        fn before_erase(rig: *Self, sector: usize) void {
            rig.decide();
            rig.step = if (rig.opening.isSet(sector)) .discard else .erase;
            if (rig.step == .erase) rig.parse();
            rig.opening.unset(sector);
            const gives_up = rig.formatting and rig.s.log_len == 0;
            if (rig.log.isSet(sector) and !gives_up) rig.log_touched = rig.step;
        }

        const Head = struct {
            kind: enum { erased, invalid, foreign, v1, v2 },
            seq: u32 = 0,
            ready: bool = false,
            mask: Mask = .empty,
        };

        fn format_id(version: u32, write: u32) u32 {
            var fields: [6 * 4]u8 = undefined;
            for ([_]u32{ version, write, g.sector, g.sectors, 4, g.longest }, 0..) |field, i|
                std.mem.writeInt(u32, fields[i * 4 ..][0..4], field, .little);
            return std.hash.Crc32.hash(&fields);
        }

        fn read_slot(data: *const [2 * mask_len]u8, sector: usize) ?Mask {
            var mask: Mask = .empty;
            for (0..8 * mask_len) |i| {
                const one = data[i / 8] >> @intCast(i % 8) & 1 != 0;
                const inverse = data[mask_len + i / 8] >> @intCast(i % 8) & 1 != 0;
                if (one == inverse or (one and i >= g.sectors)) return null;
                if (one) mask.set(i);
            }
            return if (mask.isSet(sector) and mask.count() != g.sectors) mask else null;
        }

        /// The first two steps of an open, as the design has them.
        fn read_head(rig: *const Self, sector: usize) Head {
            const head = rig.first_read[sector * head_len ..][0..head_len];
            if (std.mem.allEqual(u8, head[0..16], 0xff)) return .{ .kind = .erased };
            const id = std.mem.readInt(u32, head[0..4], .little);
            const seq = std.mem.readInt(u32, head[8..12], .little);
            const seq_pair = seq == ~std.mem.readInt(u32, head[12..16], .little);
            if (id != ~std.mem.readInt(u32, head[4..8], .little) or id == 0 or id == std.math.maxInt(u32)) return .{ .kind = .invalid };
            const is_v1 = id == format_id(1, g.v1_write);
            if (!is_v1 and id != format_id(2, g.write)) return .{ .kind = if (seq_pair) .foreign else .invalid };
            if (!seq_pair or seq == std.math.maxInt(u32) or (seq == 0 and !is_v1)) return .{ .kind = .invalid };
            if (is_v1) {
                const ready = rig.last_read[sector * g.sector + v1_ready ..][0..g.v1_write];
                return .{ .kind = .v1, .seq = seq, .ready = !std.mem.allEqual(u8, ready, 0xff) };
            }
            var result: Head = .{ .kind = .v2, .seq = seq };
            const slots = head[marker_size..];
            var is_void = false;
            for (slots[2 * slot_size ..][0..mask_len], slots[2 * slot_size + mask_len ..][0..mask_len]) |byte, inverse| {
                if (byte | inverse != 0xff) is_void = true;
            }
            for (0..3) |slot| {
                if (slot == 0 and is_void) continue;
                result.mask = read_slot(slots[slot * slot_size ..][0 .. 2 * mask_len], sector) orelse continue;
                result.ready = true;
            }
            return result;
        }

        fn decide(rig: *Self) void {
            if (rig.decided) return;
            rig.decided = true;
            rig.log = .empty;
            rig.v1_log = .empty;
            rig.opening = .empty;

            var heads: [g.sectors]Head = undefined;
            var foreign = false;
            var newest: ?usize = null;
            for (&heads, 0..) |*head, sector| {
                head.* = rig.read_head(sector);
                if (head.kind == .foreign) foreign = true;
                if (!head.ready) continue;
                const best = heads[newest orelse sector];
                if (newest == null or @backingInt(head.kind) > @backingInt(best.kind) or
                    (head.kind == best.kind and head.seq > best.seq)) newest = sector;
            }
            rig.found = rig.find_log(&heads, newest, foreign);
            for (&heads, 0..) |*head, sector| {
                const logged = rig.log.isSet(sector);
                if (logged) {
                    if (!head.ready) reached.count(&reached.rows, .data_not_ready);
                    const is_active = sector == rig.active;
                    reached.count(&reached.rows, if (head.kind == .v1)
                        if (is_active) .active_v1 else .data_v1
                    else if (is_active) .active_v2 else .data_v2);
                } else if (rig.found == .foreign or rig.found == .corrupt) {
                    // No phase is found.
                } else if (head.kind == .erased) {
                    reached.count(&reached.rows, .free_erased);
                } else if (head.ready) {
                    reached.count(&reached.rows, if (head.kind == .v1) .free_v1 else .free_v2);
                } else {
                    rig.opening.set(sector);
                    if (head.kind == .foreign) reached.count(&reached.rows, .foreign_beside_store);
                    reached.count(&reached.rows, switch (head.kind) {
                        .v1 => .opening_v1,
                        .v2 => .opening_v2,
                        else => .opening_invalid,
                    });
                }
            }
        }

        fn find_log(rig: *Self, heads: *const [g.sectors]Head, newest: ?usize, foreign: bool) Found {
            const active = newest orelse {
                reached.count(&reached.rows, if (foreign) .foreign else .no_store);
                return if (foreign) .foreign else .nothing;
            };
            rig.active = active;
            const kind = heads[active].kind;
            var v1_format: ?usize = null;
            for (heads, 0..) |head, sector| {
                if (!head.ready or head.kind != kind) continue;
                for (heads[sector + 1 ..]) |other| if (other.ready and other.kind == kind and other.seq == head.seq) {
                    reached.count(&reached.rows, .same_seq);
                    return .corrupt;
                };
                if (head.seq == 0) v1_format = sector;
            }
            if (v1_format) |sector| {
                reached.count(&reached.rows, .v1_format);
                rig.active = sector;
                rig.log.set(sector);
                rig.v1_log.set(sector);
                return .v1_format;
            }
            if (kind == .v1) {
                reached.count(&reached.rows, .store_v1);
                var sector = active;
                var seq = heads[active].seq;
                while (rig.log.count() < g.sectors - 1 and seq > 0 and heads[sector].ready and heads[sector].kind == .v1 and heads[sector].seq == seq) {
                    rig.log.set(sector);
                    sector = (sector + g.sectors - 1) % g.sectors;
                    seq -= 1;
                }
                rig.v1_log = rig.log;
                return .store;
            }
            var members = heads[active].mask.iterator(.{});
            while (members.next()) |sector| {
                const head = heads[sector];
                const invalid = head.kind != .v1 and head.kind != .v2;
                if (invalid or (sector != active and head.seq >= heads[active].seq)) {
                    reached.count(&reached.rows, if (invalid) .named_invalid else .named_newer);
                    rig.v1_log = .empty;
                    return .corrupt;
                }
                if (head.kind == .v1) rig.v1_log.set(sector);
            }
            rig.log = heads[active].mask;
            reached.count(&reached.rows, if (rig.v1_log.count() == 0) .store_v2 else .store_mixed);
            return .store;
        }

        fn is_word(rig: *const Self, at: usize, word: u32) bool {
            if (at + unit > (rig.active + 1) * g.sector) return false;
            var pattern: [unit]u8 = @splat(0);
            std.mem.writeInt(u32, pattern[0..4], word, .little);
            return std.mem.eql(u8, &pattern, rig.last_read[at..][0..unit]);
        }

        /// The parser of the design over what the store has read of the active sector.
        fn parse(rig: *Self) void {
            if (rig.parsed) return;
            rig.parsed = true;
            if (rig.found != .store or rig.v1_log.count() != 0 or rig.formatting) return;
            const rows = &reached.rows;
            const image = &rig.last_read;
            const end = (rig.active + 1) * g.sector;
            var at = rig.active * g.sector + items_start;
            var proof_missing = false;
            var dirty = false;
            while (at < end) {
                const here = image[at..][0..unit];
                if (std.mem.allEqual(u8, here, 0xff)) {
                    if (std.mem.allEqual(u8, image[at..@min(end, at + 3 * unit)], 0xff)) {
                        reached.count(rows, .end_erased);
                        dirty = dirty or !std.mem.allEqual(u8, image[at..end], 0xff);
                        if (dirty) reached.count(rows, .dirty_tail);
                        break;
                    }
                    reached.count(rows, .erased_unit);
                    at += unit;
                    continue;
                }
                const field = std.mem.readInt(u16, here[0..2], .little);
                const len: usize = field & 0x7fff;
                const is_appended = field & 0x8000 != 0;
                const item = std.mem.alignForward(usize, 8 + len, unit);
                const all = item + if (is_appended) 2 * unit else 0;
                const guarded = rig.is_word(at + unit, 0x2cd5_9a33);
                if (field != ~std.mem.readInt(u16, here[2..4], .little) or len < 4 or len > 4 + g.longest or at + all > end) {
                    const guard = rig.is_word(at, 0x2cd5_9a33);
                    reached.count(rows, if (guard) .guard else .junk);
                    dirty = dirty or !guard;
                    at += unit;
                    continue;
                }
                var crc = std.hash.Crc32.init();
                crc.update(&.{ @truncate(len), @truncate(len >> 8) });
                crc.update(image[at + 8 ..][0..len]);
                const verifies = crc.final() == std.mem.readInt(u32, image[at + 4 ..][0..4], .little);
                if ((is_appended and !rig.is_word(at + item, 0x3c5b_a5c1)) or (guarded and !verifies)) {
                    at += unit;
                    dirty = true;
                    if (!guarded) return reached.count(rows, .open_item);
                    reached.count(rows, .header_before_guard);
                    continue;
                }
                if (guarded) reached.count(rows, .item_before_guard);
                reached.count(rows, if (is_appended) .appended_item else .copied_item);
                proof_missing = is_appended and !rig.is_word(at + item + unit, 0x3c5b_a5c1);
                dirty = false;
                at += all;
            } else reached.count(rows, .end_of_sector);
            if (proof_missing) reached.count(rows, .no_proof);
            if (!proof_missing and !dirty) reached.count(rows, .certain);
        }

        // Calls.

        fn called(rig: *const Self, call: Call) void {
            reached.count(reached.calls.getPtr(call), switch (rig.s.state) {
                inline else => |state| @field(State, @tagName(state)),
            });
        }

        fn fail(rig: *const Self, comptime what: []const u8, args: anytype) error{TestUnexpectedResult} {
            std.debug.print("write size {}, {} sectors: " ++ what ++ "; last cut in {?t}\n", .{ g.write, g.sectors } ++ args ++ .{rig.cut_step});
            return error.TestUnexpectedResult;
        }

        fn check_rules(rig: *Self) !void {
            if (rig.log_touched) |step| return rig.fail("{t} of a sector of the log", .{step});
            if (rig.nor.over_programmed) return rig.fail("too many programs of a unit in {t}", .{rig.step});
            if (rig.row_over_programmed) return rig.fail("too many programs of a row in {t}", .{rig.step});
        }

        /// Opens the store as version 2. Checks the answer against the reader above.
        fn open(rig: *Self) !void {
            rig.called(.init);
            rig.decided = true;
            rig.reads_back = false;
            rig.saw_erased = false;
            rig.just_erased = .empty;
            rig.fresh = g.sectors;
            const attempts = rig.attempts;
            const result = rig.s.init(.{ .rig = rig });
            rig.decide();
            rig.parse();
            if (rig.attempts > attempts + 1) reached.repeated_opens += 1;
            try rig.check_rules();
            if (result) |_| {
                if (rig.found == .foreign or rig.found == .corrupt) return rig.fail("opened a store that is {t}", .{rig.found});
                if (rig.opening.count() != 0) return rig.fail("an unfinished sector is left", .{});
                if (rig.v1_log.count() != 0) return rig.fail("a sector of version 1 is left", .{});
                if (rig.log.count() != rig.s.log_len) return rig.fail("not the log of the store", .{});
                for (rig.s.log[0..rig.s.log_len]) |sector| {
                    if (!rig.log.isSet(sector)) return rig.fail("not the log of the store", .{});
                }
            } else |err| switch (err) {
                error.FormatMismatch => if (rig.found != .foreign) return rig.fail("foreign", .{}),
                else => {},
            }
            return result;
        }

        fn value_bytes(key: usize, value: Value, buffer: *[g.longest]u8) []u8 {
            for (buffer[0..value.len], 0..) |*byte, i|
                byte.* = @truncate(std.hash.int(@as(u64, key) << 32 | @as(u64, value.version) << 12 | i));
            std.mem.writeInt(u16, buffer[0..2], value.version, .little);
            return buffer[0..value.len];
        }

        fn matches(key: usize, value: ?Value, got: ?[]const u8) bool {
            const want = value orelse return got == null;
            var buffer: [g.longest]u8 = undefined;
            return std.mem.eql(u8, got orelse return false, value_bytes(key, want, &buffer));
        }

        /// Reads all, twice. The first answer for a key whose change was cut has to stay.
        fn check(rig: *Self) !void {
            var buffer: [g.longest]u8 = undefined;
            if (rig.format_failed) {
                // A cut format keeps all or nothing.
                for (0..keys) |key| {
                    if (try rig.s.fetch(@intCast(key), &buffer) != null) break;
                } else {
                    rig.now = @splat(null);
                    rig.maybe = @splat(null);
                }
                rig.format_failed = false;
            }
            for (0..2) |_| for (0..keys) |key| {
                rig.called(.fetch);
                const got = rig.s.fetch(@intCast(key), &buffer) catch |err| return rig.fail("fetch {t}", .{err});
                if (!matches(key, rig.now[key], got)) {
                    const other = rig.maybe[key];
                    if (other == null or !matches(key, other.?, got))
                        return rig.fail("key {} is not version {any} but {any}", .{ key, rig.now[key], if (got) |value| value[0..@min(2, value.len)] else null });
                    rig.now[key] = other.?;
                }
                rig.maybe[key] = null;
            };
            var seen: struct {
                rig: *Self,
                keys: u32 = 0,

                fn visit(self: *@This(), key: u32, value: []u8) !void {
                    if (Op.selects(self.keys, key) or !matches(key, self.rig.now[key], value)) return error.TestUnexpectedResult;
                    self.keys |= @as(u32, 1) << @intCast(key);
                }
            } = .{ .rig = rig };
            rig.called(.visit);
            rig.s.visit(&buffer, &seen, @TypeOf(seen).visit) catch |err| return rig.fail("visit {t}", .{err});
            for (rig.now, 0..) |value, key| {
                if (Op.selects(seen.keys, @intCast(key)) != (value != null)) return rig.fail("visit of key {}", .{key});
            }
            try rig.check_rules();
        }

        fn over_bound(rig: *const Self, key: u32, len: usize) bool {
            var total = std.mem.alignForward(usize, 12 + len, unit);
            for (rig.now, 0..) |value, other| {
                if (other != key) if (value) |v| {
                    total += std.mem.alignForward(usize, 12 + @as(usize, v.len), unit);
                };
            }
            return total > capacity;
        }

        fn run_v1(rig: *Self, op: Op, value: []const u8) !void {
            switch (op) {
                .store => |change| try rig.old.store(change.key, value),
                .remove => |key| try rig.old.remove(key),
                .format => try rig.old.format(.{ .rig = rig }),
                .remove_where, .purge => unreachable,
            }
        }

        fn run(rig: *Self, op: Op, value: []const u8) !void {
            switch (op) {
                .store => |change| try rig.s.store(change.key, value),
                .remove => |key| try rig.s.remove(key),
                .remove_where => |mask| {
                    const removed = try rig.s.remove_where(mask, Op.selects);
                    var expected: usize = 0;
                    for (rig.now, 0..) |old, key| expected += @intFromBool(old != null and Op.selects(mask, @intCast(key)));
                    if (removed != expected) return error.WrongCount;
                },
                .purge => try rig.s.purge(),
                .format => {
                    rig.formatting = true;
                    defer rig.formatting = false;
                    try rig.s.format(.{ .rig = rig });
                },
            }
        }

        /// Returns whether it was done: false after a cut or an error of the backend.
        fn apply(rig: *Self, op: Op) !bool {
            if (!rig.with_v1) rig.called(switch (op) {
                inline else => |_, tag| @field(Call, @tagName(tag)),
            });
            var buffer: [g.longest]u8 = undefined;
            var value: []const u8 = &.{};
            var next = rig.now;
            rig.item_len = 4;
            switch (op) {
                .store => |change| {
                    rig.version += 1;
                    const new: Value = .{ .version = rig.version, .len = change.len };
                    next[change.key] = new;
                    value = value_bytes(change.key, new, &buffer);
                    rig.item_len = 4 + value.len;
                },
                .remove => |key| next[key] = null,
                .remove_where => |mask| for (&next, 0..) |*slot, key| {
                    if (Op.selects(mask, @intCast(key))) slot.* = null;
                },
                .purge => {},
                .format => next = @splat(null),
            }
            const result = if (rig.with_v1) rig.run_v1(op, value) else rig.run(op, value);
            if (!rig.with_v1) try rig.check_rules();
            result catch |err| {
                if (rig.was_fault(err)) {
                    if (op == .format) rig.format_failed = true else for (&rig.maybe, rig.now, next, 0..) |*maybe, old, new, key| {
                        const affected = switch (op) {
                            .store => |change| change.key == key,
                            .remove => |only| only == key,
                            .remove_where => |mask| Op.selects(mask, @intCast(key)) and old != null,
                            else => false,
                        };
                        if (affected) maybe.* = @as(?Value, new);
                    }
                    return false;
                }
                if (op == .store and err == error.NoSpace and (rig.with_v1 or rig.over_bound(op.store.key, op.store.len))) return true;
                // What a cut has left undecided can spoil a later program of version 1.
                if (rig.with_v1 and rig.v1_repaired and err == error.VerifyFailed) return false;
                // It can also read differently later in the boot, and then version 1 miscounts its live
                // bytes. Firmware with version 1 panics there with safety checks and goes on without them.
                // Only version 1 gets this allowance: version 2 may return no error here.
                if (rig.with_v1 and rig.v1_repaired and err == error.Corrupt) return false;
                return rig.fail("{t} returned {t}", .{ op, err });
            };
            if (op == .store and !rig.with_v1 and rig.over_bound(op.store.key, op.store.len)) return rig.fail("stored beyond the bound", .{});
            rig.now = next;
            if (op == .format) rig.format_failed = false;
            return true;
        }

        fn any_change(r: Random) Op {
            if (r.uintLessThan(u8, 4) == 0) return .{ .remove = r.uintLessThan(u32, keys) };
            const long = r.boolean();
            return .{ .store = .{ .key = r.uintLessThan(u32, keys), .len = 2 + if (long) r.uintAtMost(u16, g.longest - 2) else r.uintLessThan(u16, 6) } };
        }

        fn any_op(r: Random) Op {
            return switch (r.uintLessThan(u8, 100)) {
                0...3 => .purge,
                4...6 => .format,
                7...11 => .{ .remove_where = r.uintLessThan(u32, 1 << keys) },
                else => any_change(r),
            };
        }

        /// A change that depends on `i` only.
        fn step_of(i: usize) Op {
            if (i % 7 == 5) return .{ .remove = @intCast(i % keys) };
            return .{ .store = .{ .key = @intCast((i * 5 + i / 4) % keys), .len = @intCast(2 + i * 11 % (g.longest - 1)) } };
        }

        /// Opens the store as it is, checks it, and makes changes until every sector was used again.
        fn use_all_sectors(rig: *Self) !void {
            rig.calm();
            var opened: Mask = .empty;
            for (0..2000) |i| {
                if (!try rig.apply(any_change(rig.prng.random()))) return error.TestUnexpectedResult;
                opened.set(rig.s.log[0]);
                if (i % 8 == 0) try rig.check();
                if (opened.count() == g.sectors) return rig.check();
            }
            return rig.fail("sectors are never used", .{});
        }

        /// Reopens a few times and changes a little, without cuts.
        fn finish(rig: *Self) !void {
            const r = rig.prng.random();
            for (0..3) |round| {
                rig.power_on(if (round % 2 == 0) .pictures else any_reading(r));
                rig.open() catch |err| return rig.fail("a later open: {t}", .{err});
                try rig.check();
                if (round != 0) continue;
                for (0..2) |i| if (!try rig.apply(step_of(i))) return error.TestUnexpectedResult;
                try rig.check();
            }
        }

        fn start_v1(rig: *Self) !void {
            rig.with_v1 = true;
            try rig.old.init(.{ .rig = rig });
        }

        /// From here on version 2 has the flash.
        fn upgrade(rig: *Self) void {
            rig.with_v1 = false;
            rig.nor.over_programmed = false;
            // What version 1 has programmed more than once is not for version 2 to answer for.
            for (&rig.cells) |*cell| {
                if (cell.programs > 1) cell.faults = @max(cell.faults, cell.programs);
            }
        }

        // The runs.

        /// Whether the open after a cut in this step has to write.
        fn always_repaired(step: Step) bool {
            return switch (step) {
                .copy, .slot_1, .slot_2, .rest_of_item, .commit => true,
                else => false,
            };
        }

        /// Every cut of `op`, each followed by every cut of the next open and of the change after that.
        fn sweep_op(base: *const Self, op: ?Op) !void {
            const State1 = struct {
                var one: Self = undefined;
                var two: Self = undefined;
            };
            const one = &State1.one;
            const two = &State1.two;
            for (std.enums.values(ProgramPattern)) |pattern| {
                for (0..10_000) |first| {
                    one.copy(base);
                    one.prng = .init(first * 8 + @backingInt(pattern));
                    one.arm(first, .{ .cut = pattern.pattern() });
                    if (op) |change| {
                        if (try one.apply(change)) break;
                    } else {
                        if (one.open()) |_| break else |err| if (!one.was_fault(err)) return one.fail("open {t}", .{err});
                    }
                    if (one.with_v1) one.upgrade();
                    const step = one.cut_step;
                    for (0..10_000) |second| {
                        two.copy(one);
                        const r = two.prng.random();
                        two.prng.seed(first * 100_000 + second * 8 + @backingInt(pattern));
                        two.power_on(any_reading(r));
                        two.arm(second, any_cut(r));
                        const cut_again = if (two.open()) |_| blk: {
                            if (step != null and always_repaired(step.?) and two.nor.mutations == 0) return two.fail("not repaired after {t}", .{step.?});
                            try two.check();
                            break :blk !try two.apply(.{ .store = .{ .key = 2, .len = 9 } });
                        } else |err| blk: {
                            if (!two.was_fault(err)) return two.fail("open {t}", .{err});
                            break :blk true;
                        };
                        try two.finish();
                        if (!cut_again) break;
                    }
                }
            }
        }

        /// The cuts of the changes that follow the first `prefix` ones.
        fn sweep(prefix: usize, from_v1: bool, reopened: bool) !void {
            const base = &struct {
                var rig: Self = undefined;
            }.rig;
            base.* = .{};
            base.power_on(.zeros);
            if (from_v1) try base.start_v1() else try base.open();
            for (0..prefix) |i| _ = try base.apply(step_of(i));
            if (reopened) {
                if (from_v1) {
                    base.old = .{};
                    try base.old.init(.{ .rig = base });
                } else {
                    base.power_on(.zeros);
                    try base.open();
                }
            }
            base.calm();
            try base.sweep_op(.{ .store = .{ .key = 1, .len = g.longest } });
            try base.sweep_op(.{ .remove = @intCast(prefix % keys) });
            if (from_v1) {
                base.upgrade();
                try base.sweep_op(null);
                try base.sweep_op(.format);
                return;
            }
            try base.sweep_op(.{ .remove_where = 0b0111 });
            try base.sweep_op(.purge);
            try base.sweep_op(.format);
        }

        const Start = enum { fresh, v1, v1_repaired };

        /// Random changes, cuts and errors, with at most two of these in a row.
        fn life(seed: u64, start: Start) !void {
            var rig: Self = .{ .prng = .init(seed) };
            const r = rig.prng.random();
            rig.nor.prng = .init(seed);
            var row: usize = 0;
            if (start != .fresh) {
                rig.nor.disarm();
                try rig.start_v1();
                const boots = if (start == .v1) 1 else 1 + r.uintLessThan(usize, 4);
                for (0..boots) |boot| {
                    rig.arm(r.uintLessThan(usize, 60), any_cut(r));
                    for (0..r.uintLessThan(usize, 60)) |_| if (!try rig.apply(any_change(r))) {
                        row = 1;
                        break;
                    };
                    if (boot + 1 == boots) break;
                    rig.v1_repaired = true;
                    // Version 1 miscounts its live bytes if a bit reads differently later in a boot.
                    rig.power_on(([_]Nor.Reading{ .zeros, .ones, .steady, .pictures })[r.uintLessThan(usize, 4)]);
                    rig.old = .{};
                    // Version 1 can lose all here.
                    rig.old.init(.{ .rig = &rig }) catch return;
                }
                rig.upgrade();
            }
            var adopt = rig.v1_repaired;
            var read_zeros = false;
            for (0..8) |_| {
                while (true) {
                    rig.power_on(if (read_zeros) .zeros else any_reading(r));
                    if (row < 2 and r.uintLessThan(u8, 5) < 2) rig.arm(r.uintLessThan(usize, if (r.boolean()) 4 else 30), any_cut(r));
                    if (rig.open()) |_| break else |err| {
                        if (rig.was_fault(err)) {
                            row += 1;
                            continue;
                        }
                        // The one marker that version 1 can spoil. It can read as invalid for a while.
                        if (start == .v1_repaired and !read_zeros and err == error.Corrupt and rig.nor.mutations == 0) {
                            read_zeros = true;
                            continue;
                        }
                        return rig.fail("seed {} open {t}", .{ seed, err });
                    }
                }
                rig.calm();
                read_zeros = false;
                if (adopt) {
                    // What version 1 has kept is what counts.
                    adopt = false;
                    for (&rig.now, 0..) |*value, key| {
                        var buffer: [g.longest]u8 = undefined;
                        const got = try rig.s.fetch(@intCast(key), &buffer);
                        value.* = if (got) |data| .{ .version = std.mem.readInt(u16, data[0..2], .little), .len = @intCast(data.len) } else null;
                    }
                    rig.maybe = @splat(null);
                }
                rig.check() catch |err| {
                    std.debug.print("seed {}\n", .{seed});
                    return err;
                };
                const changes = 1 + r.uintLessThan(usize, @as(usize, 2) << r.uintLessThan(u5, 5));
                const fault_at = r.uintLessThan(usize, 2 * changes);
                for (0..changes) |i| {
                    if (i == fault_at and row < 2) rig.arm(r.uintLessThan(usize, if (r.boolean()) 4 else 40), any_fault(r));
                    const done = try rig.apply(any_op(r));
                    if (done and rig.nor.mutations != 0) row = 0;
                    if (done) continue;
                    row += 1;
                    if (rig.nor.dead) break;
                    // The same handle goes on. Its next call opens the store, and can fail again.
                    if (row < 2 and r.uintLessThan(u8, 4) == 0) {
                        rig.arm(r.uintLessThan(usize, 12), .{ .late_error = r.enumValue(ProgramPattern).pattern() });
                        var buffer: [g.longest]u8 = undefined;
                        if (rig.s.fetch(0, &buffer)) |_| {} else |err| {
                            if (!rig.was_fault(err)) return rig.fail("seed {} fetch {t}", .{ seed, err });
                            row += 1;
                        }
                    }
                    rig.calm();
                    try rig.check();
                }
                if (!rig.nor.dead) rig.calm();
            }
        }

        /// A cut in a compaction, and one in the first steps of the open after it.
        fn early(seed: u64, from_v1: bool) !void {
            var before: Self = undefined;
            var rig: Self = .{ .prng = .init(seed) };
            const r = rig.prng.random();
            rig.nor.disarm();
            if (from_v1) try rig.start_v1() else try rig.open();
            const compactions = 1 + r.uintLessThan(usize, 4);
            var seen: usize = 0;
            for (0..1000) |i| {
                before.copy(&rig);
                // Every other run changes some keys rarely, so that the oldest sector still holds values.
                const key = if (seed % 2 == 0 or i < keys) i % keys else @min(r.uintLessThan(usize, keys), r.uintLessThan(usize, keys), r.uintLessThan(usize, keys));
                const op: Op = .{ .store = .{ .key = @intCast(key), .len = 2 + r.uintLessThan(u16, 12) } };
                const seq = rig.sequence();
                rig.calm();
                _ = try rig.apply(op);
                if (rig.sequence() == seq) continue;
                seen += 1;
                if (seen < compactions) continue;
                const writes = rig.nor.mutations;
                const prng = rig.prng;
                rig.copy(&before);
                rig.prng = prng;
                rig.arm(r.uintLessThan(usize, writes), any_cut(r));
                if (try rig.apply(op)) return error.TestUnexpectedResult;
                break;
            }
            if (from_v1) rig.upgrade();
            rig.power_on(any_reading(r));
            rig.arm(r.uintLessThan(usize, 6), any_cut(r));
            if (rig.open()) |_| {} else |err| if (!rig.was_fault(err)) return rig.fail("seed {} open {t}", .{ seed, err });
            rig.finish() catch |err| {
                std.debug.print("early cut, seed {}, from version 1 {}\n", .{ seed, from_v1 });
                return err;
            };
        }

        fn sequence(rig: *const Self) u32 {
            return if (rig.with_v1) rig.old.ring.seq else rig.s.seq;
        }

        /// How the units read that the cuts left undecided, one after the other.
        fn set_pictures(rig: *Self, places: []const struct { usize, usize }, pictures: usize) void {
            for (places, 0..) |place, i| {
                const picture: Nor.Picture = switch (pictures >> @intCast(2 * i) & 3) {
                    0 => .ones,
                    1 => .zeros,
                    2 => .first_program,
                    else => .last_program,
                };
                for (rig.cells[place[0]..][0..place[1]]) |*cell| cell.picture = picture;
            }
        }

        /// Two cuts, each in any step, with every way in which the two units can read before the second
        /// cut, after it, and after a change that no cut disturbs.
        fn two_steps(from_v1: bool) !void {
            const state = &struct {
                var base: Self = undefined;
                var one: Self = undefined;
                var two: Self = undefined;
                var three: Self = undefined;
                var last: Self = undefined;
            };
            for (0..if (from_v1) 1 else 3) |start| {
                state.base = .{};
                state.base.power_on(.zeros);
                if (from_v1) try state.base.start_v1() else try state.base.open();
                for (0..3) |i| _ = try state.base.apply(.{ .store = .{ .key = @intCast(i), .len = @intCast(4 + 3 * i) } });
                if (start == 1) _ = try state.base.apply(.purge);
                if (start == 2) {
                    state.base.power_on(.zeros);
                    try state.base.open();
                }
                if (from_v1) {
                    // Until the next change compacts. The value of key 0 is in the oldest sector only.
                    for (0..1000) |_| {
                        state.one.copy(&state.base);
                        _ = try state.one.apply(.{ .store = .{ .key = 1, .len = 6 } });
                        if (state.one.sequence() == g.sectors + 1) break;
                        state.base.copy(&state.one);
                    }
                }
                state.base.calm();
                const op: Op = if (start == 1) .purge else .{ .store = .{ .key = 1, .len = 6 } };
                for (0..1000) |first| {
                    state.one.copy(&state.base);
                    state.one.arm(first, .{ .cut = .undecided });
                    if (try state.one.apply(op)) break;
                    if (from_v1) state.one.upgrade();
                    for (std.enums.values(Step)) |step| for (0..3) |skip| for (0..4) |before| {
                        const two = &state.two;
                        two.copy(&state.one);
                        two.power_on(.zeros);
                        const places = [_]@TypeOf(two.cut_place){ two.cut_place, undefined };
                        two.set_pictures(places[0..1], before);
                        two.arm_step(step, skip, .{ .cut = .undecided });
                        if (two.open()) |_| {
                            try two.check();
                            if (try two.apply(.{ .store = .{ .key = 2, .len = 4 } })) continue;
                        } else |err| if (!two.was_fault(err)) return two.fail("open {t}", .{err});
                        const both = [_]@TypeOf(two.cut_place){ places[0], two.cut_place };
                        for (0..16) |after| {
                            const three = &state.three;
                            three.copy(two);
                            three.power_on(.zeros);
                            three.set_pictures(&both, after);
                            three.open() catch |err| return three.fail("open {t}", .{err});
                            try three.check();
                            _ = try three.apply(.{ .store = .{ .key = 3, .len = 5 } });
                            for (0..16) |later| {
                                const last = &state.last;
                                last.copy(three);
                                last.power_on(.zeros);
                                last.set_pictures(&both, later);
                                last.open() catch |err| return last.fail("open {t}", .{err});
                                last.check() catch |err| {
                                    std.debug.print("cut {} then {t} {}, reading {} {} {}\n", .{ first, step, skip, before, after, later });
                                    return err;
                                };
                            }
                        }
                    };
                }
            }
        }

        /// The first unit of an item is cut and then the first guard, which goes to the same place, and
        /// both read erased. After another change the unit reads as the header that it was. The commit
        /// unit of the later item can be where that header would have its own.
        fn covered_header(cut_len: u16, len: u16) !void {
            var rig: Self = .{ .prng = .init(cut_len) };
            rig.power_on(.zeros);
            try rig.open();
            _ = try rig.apply(.{ .store = .{ .key = 0, .len = 4 } });
            var places: [1]@TypeOf(rig.cut_place) = undefined;
            for ([_]Step{ .first_unit, .guard }) |step| {
                rig.arm_step(step, 0, .{ .cut = .undecided });
                if (try rig.apply(.{ .store = .{ .key = 1, .len = cut_len } })) return error.TestUnexpectedResult;
                if (step == .guard) try testing.expectEqual(places[0], rig.cut_place);
                places[0] = rig.cut_place;
                rig.power_on(.zeros);
                rig.set_pictures(&places, 0);
                try rig.open();
                try rig.check();
            }
            _ = try rig.apply(.{ .store = .{ .key = 2, .len = len } });
            for (0..4) |pictures| {
                rig.power_on(.zeros);
                rig.set_pictures(&places, pictures);
                rig.open() catch |err| return rig.fail("open {t}", .{err});
                try rig.check();
            }
        }

        const Completed = enum { slot, v1_marker, v1_ready };

        /// The program that completes a slot 1, or a marker or ready unit of version 1, is cut and does not
        /// count at the next open. That one is cut early in the erase of the sector, which completes
        /// what was cut and damages a copy or, in place of a missing ready unit, programs a bit of it.
        fn completed_by_erase(comptime what: Completed) !void {
            const from_v1 = what != .slot;
            var rig: Self = .{};
            rig.power_on(.zeros);
            if (from_v1) try rig.start_v1() else try rig.open();
            for (0..keys) |key| _ = try rig.apply(.{ .store = .{ .key = @intCast(key), .len = 4 } });
            const op: Op = .{ .store = .{ .key = 0, .len = 6 } };
            var before: Self = undefined;
            for (0..1000) |_| {
                // The other values are in the oldest sector only.
                before.copy(&rig);
                _ = try rig.apply(op);
                if (rig.sequence() == g.sectors) break;
            } else return error.TestUnexpectedResult;
            const start = if (from_v1) rig.old.ring.active * g.sector else rig.active * g.sector;

            // The bytes after it, if any, are 0xff.
            const cut_at = start + switch (what) {
                .slot => marker_size + if (g.write == 1) 2 else slot_size - g.write,
                .v1_marker => if (g.v1_write < 16) 12 else 0,
                .v1_ready => v1_ready,
            };
            for (0..1000) |index| {
                rig.copy(&before);
                rig.arm(index, .{ .cut = .undecided });
                if (try rig.apply(op)) return error.TestUnexpectedResult;
                if (rig.cut_at == cut_at) break;
            }
            if (from_v1) rig.upgrade();
            rig.power_on(if (what == .v1_marker) .zeros else .ones);
            rig.arm_step(.discard, 0, .{ .cut = .none });
            rig.erase_pattern = .none;
            if (rig.open()) |_| return error.TestUnexpectedResult else |err| if (!rig.was_fault(err)) return err;

            for (rig.mem[start..][0..g.sector], rig.cells[start..][0..g.sector]) |*byte, *cell| {
                if (cell.undecided != 0) byte.* &= cell.first;
                cell.undecided = 0;
            }
            const damaged = &rig.mem[
                start + switch (what) {
                    .slot => items_start,
                    .v1_marker => v1_ready,
                    .v1_ready => v1_items_start,
                }
            ];
            damaged.* &= damaged.* -% 1;
            rig.power_on(.zeros);
            rig.open() catch |err| return rig.fail("open {t}", .{err});
            try rig.check();
            try rig.finish();
        }

        /// A store of version 1 whose sectors have all been used, with a value whose only copy is
        /// in the sector before the newest. Returns that sector.
        fn spread_v1(rig: *Self, more: usize) !struct { sector: usize, item: usize } {
            rig.power_on(.zeros);
            try rig.start_v1();
            var left = more;
            var where: [keys]u32 = @splat(0);
            for (0..10_000) |i| {
                const key = i % keys;
                _ = try rig.apply(.{ .store = .{ .key = @intCast(key), .len = 12 } });
                where[key] = rig.sequence();
                if (rig.sequence() < g.sectors + 2) continue;
                for (where, rig.now, 0..) |at, value, other| if (at == rig.sequence() - 1) {
                    if (left == 0) {
                        const sector = (rig.old.ring.active + g.sectors - 1) % g.sectors;
                        var buffer: [g.longest]u8 = undefined;
                        const data = value_bytes(other, value.?, &buffer);
                        const item = std.mem.find(u8, rig.mem[sector * g.sector ..][0..g.sector], data).?;
                        rig.upgrade();
                        rig.calm();
                        return .{ .sector = sector, .item = sector * g.sector + item };
                    }
                    left -= 1;
                    break;
                };
            }
            return error.TestUnexpectedResult;
        }

        /// The first converted sector names one of version 1 whose ready unit or marker has an undecided bit.
        fn named_v1(more: usize, comptime what: enum { ready, marker }) !void {
            var base: Self = .{ .prng = .init(more) };
            const place = try base.spread_v1(more);
            base.arm_step(.slot_3, 0, .{ .cut = .all });
            if (base.open()) |_| return error.TestUnexpectedResult else |err| if (!base.was_fault(err)) return err;
            const at = place.sector * g.sector + if (what == .ready) v1_ready else 0;
            const bit = ~base.mem[at] & (base.mem[at] +% 1);
            try testing.expect(bit != 0);
            base.cells[at].undecided = bit;

            for ([_]Nor.Reading{ .ones, .zeros }) |reading| for (0..1000) |cut| {
                var rig: Self = undefined;
                rig.copy(&base);
                rig.prng = .init(cut);
                rig.power_on(reading);
                rig.arm(cut, any_cut(rig.prng.random()));
                const done = if (rig.open()) |_| true else |err| blk: {
                    if (what == .marker and reading == .ones) {
                        try testing.expectEqual(error.Corrupt, err);
                        try testing.expectEqual(@as(usize, 0), rig.nor.mutations);
                        break;
                    }
                    if (!rig.was_fault(err)) return rig.fail("open {t}", .{err});
                    rig.power_on(reading);
                    rig.open() catch |later| return rig.fail("the next open: {t}", .{later});
                    break :blk false;
                };
                try rig.check();
                if (done) break;
            };
        }

        /// An open that has to start again because of an undecided item of version 1 does not
        /// confirm again. The check of the programs is in `check_rules`.
        fn repeated_open(seed: u64) !void {
            var rig: Self = .{ .prng = .init(seed) };
            const place = try rig.spread_v1(seed % 4);
            rig.arm_step(if (seed & 1 == 0) .slot_3 else .slot_2, 0, .{ .cut = .undecided });
            if (rig.open()) |_| return error.TestUnexpectedResult else |err| if (!rig.was_fault(err)) return err;
            rig.nor.prng = .init(seed);
            rig.set_pictures(&.{rig.cut_place}, 0);
            rig.cells[place.item + 5].undecided = 0x10;
            rig.power_on(.chance);
            if (rig.open()) |_| {} else |err| if (err != error.VerifyFailed) return rig.fail("open {t}", .{err});
            try rig.check_rules();
        }

        const Region = enum { erased, dirty, foreign, foreign_v1, young, wrapped, cut, same_seq, missing, last_seq, v1_young, v1_wrapped, v1_cut, v1_format_cut, mixed };

        /// `format` over any region, with cuts and errors, with a handle in any state, and then use.
        fn formats(seed: u64, region: Region) !void {
            var rig: Self = .{ .prng = .init(seed) };
            const r = rig.prng.random();
            rig.nor.prng = .init(seed);
            rig.power_on(.chance);
            // Whether a store is there that opens.
            var usable = true;
            var cuts: usize = 0;
            switch (region) {
                .erased => {},
                .dirty => {
                    r.bytes(&rig.mem);
                    usable = false;
                },
                .foreign => {
                    var other: kv_store.Store(Device, u32, .{ .sector_count = g.sectors, .max_value_len = g.longest - 1 }) = .{};
                    try other.init(.{ .rig = &rig });
                    try other.store(1, "abc");
                    usable = false;
                },
                .foreign_v1 => {
                    var other: version_1.Store(OldDevice, u32, .{ .sector_count = g.sectors, .max_value_len = g.longest - 1 }) = .{};
                    try other.init(.{ .rig = &rig });
                    try other.store(1, "abc");
                    usable = false;
                },
                .young, .wrapped, .cut, .same_seq, .missing, .last_seq => {
                    try rig.open();
                    if (region != .young) try rig.use_all_sectors();
                    for (0..r.uintLessThan(usize, 6)) |_| _ = try rig.apply(any_change(r));
                    if (region == .cut) {
                        rig.arm(r.uintLessThan(usize, 20), any_cut(r));
                        while (try rig.apply(any_change(r))) {}
                        cuts = 1;
                    }
                    if (region == .same_seq) {
                        rig.make_ready(rig.log.complement().findFirstSet().?, rig.s.seq);
                        usable = false;
                    }
                    if (region == .missing and rig.s.log_len > 1) {
                        try rig.flash().erase(@intCast(rig.s.log[1] * g.sector));
                        usable = false;
                    }
                    if (region == .last_seq) {
                        rig.s.seq = std.math.maxInt(u32) - 1 - @as(u32, @intCast(rig.s.log_len));
                        _ = try rig.apply(.purge);
                        usable = false;
                    }
                },
                .v1_young, .v1_wrapped, .v1_cut, .v1_format_cut, .mixed => {
                    try rig.start_v1();
                    for (0..if (region == .v1_young) r.uintLessThan(usize, 5) else 20 + r.uintLessThan(usize, 40)) |_| _ = try rig.apply(any_change(r));
                    if (region == .v1_cut) {
                        rig.arm(r.uintLessThan(usize, 20), any_cut(r));
                        while (try rig.apply(any_change(r))) {}
                        cuts = 1;
                    }
                    if (region == .v1_format_cut) {
                        rig.arm(r.uintLessThan(usize, 3 + g.sectors), any_cut(r));
                        if (!try rig.apply(.format)) cuts = 1;
                    }
                    rig.upgrade();
                    if (region == .mixed) {
                        rig.arm(3 + r.uintLessThan(usize, 12 * g.sectors), any_cut(r));
                        if (rig.open()) |_| {} else |err| {
                            if (!rig.was_fault(err)) return err;
                            cuts = 1;
                        }
                    }
                },
            }

            // The handle is new, or as an open leaves it.
            rig.power_on(any_reading(r));
            if (r.boolean()) {
                if (r.uintLessThan(u8, 4) == 0) rig.arm(r.uintLessThan(usize, 20), .backend);
                if (rig.open()) |_| {
                    rig.calm();
                    if (usable) try rig.check();
                } else |err| if (usable and !rig.was_fault(err)) return rig.fail("seed {} {t} open {t}", .{ seed, region, err });
            }
            while (true) {
                rig.calm();
                if (cuts < 2 and r.uintLessThan(u8, 4) != 0) {
                    const pattern = r.enumValue(ProgramPattern).pattern();
                    rig.arm(r.uintLessThan(usize, if (r.boolean()) 6 else 12 + 2 * g.sectors), if (r.uintLessThan(u8, 4) == 0) .{ .late_error = pattern } else .{ .cut = pattern });
                }
                if (rig.apply(.format) catch |err| {
                    std.debug.print("seed {} region {t}\n", .{ seed, region });
                    return err;
                }) break;
                cuts += 1;
                if (rig.nor.dead) rig.power_on(any_reading(r));
                rig.calm();
                if (r.boolean()) continue;
                // An open in place of a second format.
                if (rig.open()) |_| {
                    if (!usable) continue;
                    break;
                } else |err| if (usable) return rig.fail("seed {} {t} open after a cut format: {t}", .{ seed, region, err });
            }
            rig.calm();
            try rig.check();
            try rig.use_all_sectors();
            try rig.finish();
        }

        /// Makes a sector of version 2 ready that names only itself.
        fn make_ready(rig: *Self, sector: usize, number: u32) void {
            const start = sector * g.sector;
            @memset(rig.mem[start..][0..g.sector], 0xff);
            @memset(rig.cells[start..][0..g.sector], .{});
            const id = format_id(2, g.write);
            for ([_]u32{ id, ~id, number, ~number }, 0..) |field, i|
                std.mem.writeInt(u32, rig.mem[start + i * 4 ..][0..4], field, .little);
            for (0..3) |slot| rig.name_sectors(sector, slot, &.{sector});
        }

        fn name_sectors(rig: *Self, sector: usize, slot: usize, named: []const usize) void {
            const at = rig.mem[sector * g.sector + marker_size + slot * slot_size ..];
            @memset(at[0..mask_len], 0);
            @memset(at[mask_len..][0..mask_len], 0xff);
            for (named) |other| {
                at[other / 8] |= @as(u8, 1) << @intCast(other % 8);
                at[mask_len + other / 8] &= ~(@as(u8, 1) << @intCast(other % 8));
            }
        }
    };
}

fn runs(normal: usize) usize {
    return normal * effort;
}

test "every cut of a change, then every cut of the open and of the next change" {
    reached.tests += 1;
    inline for (.{ words, words_2, bytes, quads, pages_64, pages_256 }) |g| {
        for (0..runs(1)) |i| {
            try Rig(g).sweep(3 + 5 * i, false, false);
            try Rig(g).sweep(8 + 5 * i, false, true);
        }
    }
}

test "every cut of the first open" {
    reached.tests += 1;
    inline for (all_geometries) |g| {
        const base = &struct {
            var rig: Rig(g) = undefined;
        }.rig;
        base.* = .{};
        try base.sweep_op(null);
    }
}

test "every cut of a change of version 1 and of the upgrade" {
    reached.tests += 1;
    inline for (.{ words, bytes, quads, pages_64, pages_256 }) |g| {
        for (0..runs(1)) |i| try Rig(g).sweep(17 + 5 * i, true, false);
    }
}

test "random changes, cuts and errors" {
    reached.tests += 1;
    inline for (all_geometries) |g| {
        for (0..runs(if (g.write == 256) 300 else 1500)) |seed| try Rig(g).life(seed, .fresh);
    }
}

test "random runs from version 1" {
    reached.tests += 1;
    inline for (all_geometries) |g| {
        for (0..runs(if (g.write == 256) 200 else 1000)) |seed| {
            try Rig(g).life(seed, .v1);
            try Rig(g).life(seed, .v1_repaired);
        }
    }
}

test "a cut compaction, then a cut early in the open" {
    reached.tests += 1;
    inline for (main_geometries) |g| {
        for (0..runs(if (g.write == 256) 500 else 3000)) |seed| {
            try Rig(g).early(seed, false);
            try Rig(g).early(seed, true);
        }
    }
}

test "two cuts and every reading of the two units" {
    reached.tests += 1;
    try Rig(words).two_steps(false);
    try Rig(words).two_steps(true);
}

test "a cut header comes back under guards" {
    reached.tests += 1;
    inline for (main_geometries) |g| {
        const step = @max(1, g.longest / 20);
        for (1..g.longest / step) |cut_len| for (1..g.longest / step) |len|
            try Rig(g).covered_header(@intCast(1 + cut_len * step), @intCast(1 + len * step));
    }
}

test "an early cut in an erase completes what was cut" {
    reached.tests += 1;
    inline for (main_geometries) |g| {
        try Rig(g).completed_by_erase(.slot);
        try Rig(g).completed_by_erase(.v1_marker);
        try Rig(g).completed_by_erase(.v1_ready);
    }
}

test "a sector of version 1 that the active one names reads as not ready or not valid" {
    reached.tests += 1;
    inline for (main_geometries) |g| {
        for (0..runs(3)) |more| {
            try Rig(g).named_v1(more, .ready);
            try Rig(g).named_v1(more, .marker);
        }
    }
}

test "an open that starts again confirms once" {
    reached.tests += 1;
    const before = reached.repeated_opens;
    inline for (main_geometries) |g| {
        for (0..runs(40)) |seed| try Rig(g).repeated_open(seed);
    }
    try testing.expect(reached.repeated_opens > before);
}

test "format of every region" {
    reached.tests += 1;
    inline for (all_geometries) |g| {
        for (std.enums.values(Rig(g).Region)) |region| {
            for (0..runs(if (g.write == 256) 20 else 60)) |seed| try Rig(g).formats(seed, region);
        }
    }
}

test "a clean end leaves nothing to write" {
    reached.tests += 1;
    inline for (all_geometries) |g| {
        var rig: Rig(g) = .{};
        rig.power_on(.zeros);
        try rig.open();
        for (0..400) |_| {
            try testing.expect(try rig.apply(Rig(g).any_op(rig.prng.random())));
            // Half of the changes begin a session.
            if (rig.prng.random().boolean()) continue;
            rig.power_on(.zeros);
            try rig.open();
            try testing.expectEqual(@as(usize, 0), rig.nor.mutations);
            try rig.check();
        }
    }
}

fn expect_refusal(refusal: anyerror, result: anytype) !void {
    try testing.expectError(refusal, result);
    inline for (comptime std.enums.values(Refusal)) |known| {
        if (std.mem.eql(u8, @errorName(refusal), @tagName(known))) reached.count(&reached.refusals, known);
    }
}

fn ignore(_: void, _: u32, _: []u8) !void {}

fn every(_: void, _: u32) bool {
    return true;
}

/// Every call but `init` and `format`.
fn expect_not_open(rig: anytype) !void {
    var buffer: [4]u8 = undefined;
    const s = &rig.s;
    for (std.enums.values(Call)) |call| {
        if (call != .init and call != .format) rig.called(call);
    }
    try expect_refusal(error.NotOpen, s.fetch(1, &buffer));
    try expect_refusal(error.NotOpen, s.fetch_as(1, u32));
    try expect_refusal(error.NotOpen, s.visit(&buffer, {}, ignore));
    try expect_refusal(error.NotOpen, s.store(1, "abc"));
    try expect_refusal(error.NotOpen, s.store_as(1, @as(u32, 1)));
    try expect_refusal(error.NotOpen, s.remove(1));
    try expect_refusal(error.NotOpen, s.remove_where({}, every));
    try expect_refusal(error.NotOpen, s.purge());
}

test "every call in every state, and every error" {
    reached.tests += 1;
    inline for (all_geometries) |g| {
        const R = Rig(g);
        var rig: R = .{};
        var buffer: [g.longest]u8 = undefined;
        const long: [g.longest + 1]u8 = @splat(0x5a);

        rig.power_on(.zeros);
        try expect_not_open(&rig);
        try rig.open();
        try rig.s.store(1, "abc");
        rig.calm();
        try expect_refusal(error.EmptyValue, rig.s.store(1, ""));
        try expect_refusal(error.ValueTooLong, rig.s.store(1, &long));
        try expect_refusal(error.BufferTooSmall, rig.s.fetch(1, buffer[0..2]));
        try expect_refusal(error.BufferTooSmall, rig.s.visit(buffer[0..2], {}, ignore));
        try expect_refusal(error.LengthMismatch, rig.s.fetch_as(1, u32));
        try testing.expectEqual(@as(?[3]u8, "abc".*), try rig.s.fetch_as(1, [3]u8));
        try testing.expectEqual(null, try rig.s.fetch(7, &buffer));
        try rig.s.remove(7);
        try testing.expectEqual(@as(usize, 0), rig.nor.mutations);

        // Each call on a stale store, and on an open one.
        for (0..2) |stale| for (std.enums.values(Call)) |call| {
            if (stale == 0) {
                rig.arm(0, .backend);
                try testing.expectError(error.Injected, rig.s.fetch(1, &buffer));
                rig.calm();
            }
            rig.called(call);
            switch (call) {
                .init => try rig.s.init(.{ .rig = &rig }),
                .format => {
                    try rig.s.format(.{ .rig = &rig });
                    try testing.expectEqual(null, try rig.s.fetch(1, &buffer));
                    try rig.s.store(1, "abc");
                },
                .fetch => try testing.expectEqualStrings("abc", (try rig.s.fetch(1, &buffer)).?),
                .fetch_as => _ = try rig.s.fetch_as(1, [3]u8),
                .visit => try rig.s.visit(&buffer, {}, ignore),
                .store => try rig.s.store(1, "abc"),
                .remove => try rig.s.remove(2),
                .remove_where => {
                    try testing.expectEqual(@as(usize, 1), try rig.s.remove_where({}, every));
                    try rig.s.store(1, "abc");
                },
                .purge => try rig.s.purge(),
            }
            try testing.expectEqualStrings("abc", (try rig.s.fetch(1, &buffer)).?);
        };

        // An error in any read or write of a first open, then the next call.
        for (0..10_000) |index| {
            rig = .{};
            rig.arm(index, .backend);
            const failed = if (rig.s.init(.{ .rig = &rig })) |_| false else |err| blk: {
                try testing.expectEqual(error.Injected, err);
                break :blk true;
            };
            rig.calm();
            try rig.s.store(3, "abc");
            try testing.expectEqualStrings("abc", (try rig.s.fetch(3, &buffer)).?);
            if (!failed) break;
        }

        // Every erase fails: the open starts again seven times.
        rig = .{};
        @memset(&rig.mem, 0);
        rig.erase_fails = true;
        try expect_refusal(error.VerifyFailed, rig.s.init(.{ .rig = &rig }));
        try testing.expectEqual(@as(usize, 8), rig.attempts);
        rig.erase_fails = false;
        try rig.s.store(3, "abc");
        try rig.check_rules();
    }
}

test "a wrong read never gives wrong bytes" {
    reached.tests += 1;
    inline for (main_geometries) |g| {
        var rig: Rig(g) = .{};
        var buffer: [g.longest]u8 = undefined;
        const value: [g.longest]u8 = @splat(0x5a);
        rig.power_on(.zeros);
        try rig.open();
        for (0..3) |key| try rig.s.store(@intCast(key), &value);
        const uniform = struct {
            fn visit(_: void, _: u32, data: []u8) !void {
                try testing.expect(std.mem.allEqual(u8, data, 0x5a));
            }
        }.visit;
        var refused: usize = 0;
        for ([_]bool{ false, true }) |visits| for (0..10_000) |index| {
            rig.arm(index, .wrong_read);
            if (visits) {
                if (rig.s.visit(&buffer, {}, uniform)) |_| {} else |err| {
                    try testing.expectEqual(error.VerifyFailed, err);
                    refused += 1;
                }
            } else if (rig.s.fetch(1, &buffer)) |got| {
                if (got) |data| try uniform({}, 1, data);
            } else |err| {
                try testing.expectEqual(error.VerifyFailed, err);
                refused += 1;
            }
            if (!rig.nor.triggered) break;
        };
        try testing.expect(refused != 0);
    }
}

test "foreign and corrupt regions stay as they are" {
    reached.tests += 1;
    inline for (all_geometries) |g| {
        const R = Rig(g);
        const other_options: kv_store.Options = .{ .sector_count = g.sectors, .max_value_len = g.longest - 1 };
        const Case = enum { foreign, foreign_v1, same_seq, newer, missing, over_bound };
        for (std.enums.values(Case)) |case| {
            var rig: R = .{};
            rig.power_on(.zeros);
            switch (case) {
                .foreign => {
                    var other: kv_store.Store(R.Device, u32, other_options) = .{};
                    try other.init(.{ .rig = &rig });
                    try other.store(1, "abc");
                },
                .foreign_v1 => {
                    var other: version_1.Store(R.OldDevice, u32, other_options) = .{};
                    try other.init(.{ .rig = &rig });
                    try other.store(1, "abc");
                },
                .same_seq => {
                    rig.make_ready(0, 5);
                    rig.make_ready(1, 5);
                },
                .newer, .missing => {
                    // With two sectors a mask that names both is no mask.
                    if (g.sectors == 2) continue;
                    rig.make_ready(1, 5);
                    if (case == .newer) rig.make_ready(0, 6);
                    // Not ready, but its marker is newer than that of the sector that names it.
                    if (case == .newer) @memset(rig.mem[R.marker_size..R.items_start], 0xff);
                    for (0..3) |slot| rig.name_sectors(1, slot, &.{ 0, 1 });
                },
                .over_bound => {
                    var key: u32 = 0;
                    var logged: [g.sectors - 1]usize = undefined;
                    for (&logged, 0..) |*sector, i| {
                        sector.* = i;
                        rig.make_ready(i, @intCast(i + 1));
                        for (0..3) |slot| rig.name_sectors(i, slot, logged[0 .. i + 1]);
                        const size = std.mem.alignForward(usize, 12 + g.longest, R.unit);
                        var at = i * g.sector + R.items_start;
                        while (at + size <= (i + 1) * g.sector) : (at += size) {
                            const len: u16 = 4 + g.longest;
                            var data: [len]u8 = @splat(0x5a);
                            data[0..4].* = std.mem.asBytes(&key).*;
                            var crc = std.hash.Crc32.init();
                            crc.update(&.{ len & 0xff, len >> 8 });
                            crc.update(&data);
                            std.mem.writeInt(u16, rig.mem[at..][0..2], len, .little);
                            std.mem.writeInt(u16, rig.mem[at + 2 ..][0..2], ~len, .little);
                            std.mem.writeInt(u32, rig.mem[at + 4 ..][0..4], crc.final(), .little);
                            rig.mem[at + 8 ..][0..len].* = data;
                            key += 1;
                        }
                    }
                },
            }
            const image = rig.mem;
            rig.calm();
            const refusal: anyerror = if (case == .foreign or case == .foreign_v1) error.FormatMismatch else error.Corrupt;
            try expect_refusal(refusal, rig.open());
            try testing.expectEqual(@as(usize, 0), rig.nor.mutations);
            try testing.expectEqualSlices(u8, &image, &rig.mem);
            try expect_not_open(&rig);
            rig.called(.init);
            try expect_refusal(refusal, rig.s.init(.{ .rig = &rig }));
            try testing.expect(try rig.apply(.format));
            try rig.check();
            try rig.use_all_sectors();
        }
    }
}

test "values fit up to the bound, also after cuts" {
    reached.tests += 1;
    inline for (main_geometries) |g| {
        const R = Rig(g);
        for (0..runs(6)) |seed| {
            var rig: R = .{ .prng = .init(seed) };
            const r = rig.prng.random();
            rig.power_on(.chance);
            try rig.s.init(.{ .rig = &rig });
            var lens: [64]u16 = @splat(0);
            var fills: [64]u8 = undefined;
            var refused: usize = 0;
            var row: usize = 0;
            for (0..500) |_| {
                const key = r.uintLessThan(usize, lens.len);
                const len: u16 = if (r.uintLessThan(u8, 8) == 0) 0 else if (r.boolean()) g.longest else 1 + r.uintLessThan(u16, g.longest);
                const fill = r.int(u8);
                var value: [g.longest]u8 = @splat(fill);
                rig.calm();
                if (row < 2 and r.uintLessThan(u8, 6) == 0) rig.arm(r.uintLessThan(usize, 60), R.any_cut(r));
                rig.item_len = 4 + len;
                var total = if (len == 0) 0 else std.mem.alignForward(usize, 12 + @as(usize, len), R.unit);
                for (lens, 0..) |other, i| {
                    if (i != key and other != 0) total += std.mem.alignForward(usize, 12 + @as(usize, other), R.unit);
                }
                const result = if (len == 0) rig.s.remove(@intCast(key)) else rig.s.store(@intCast(key), value[0..len]);
                if (result) |_| {
                    try testing.expect(len == 0 or total <= R.capacity);
                    lens[key] = len;
                    fills[key] = fill;
                    if (rig.nor.mutations != 0) row = 0;
                    continue;
                } else |err| if (err == error.NoSpace) {
                    try testing.expect(len != 0 and total > R.capacity);
                    refused += 1;
                    continue;
                } else if (!rig.was_fault(err)) return err;
                row += 1;
                while (true) {
                    rig.power_on(R.any_reading(r));
                    if (row < 2 and r.boolean()) rig.arm(r.uintLessThan(usize, 40), R.any_cut(r));
                    if (rig.open()) |_| break else |err| if (!rig.was_fault(err)) return err;
                    row += 1;
                }
                rig.calm();
                for (&lens, &fills, 0..) |*old_len, *old_fill, i| {
                    const got = try rig.s.fetch(@intCast(i), &value);
                    const got_len = if (got) |data| data.len else 0;
                    if (i == key and got_len == len and (len == 0 or got.?[0] == fill)) {
                        old_len.* = len;
                        old_fill.* = fill;
                    }
                    try testing.expectEqual(@as(usize, old_len.*), got_len);
                    if (got) |data| try testing.expect(std.mem.allEqual(u8, data, old_fill.*));
                }
            }
            if (g.write != 4 and g.write != 1) continue;
            try testing.expect(refused != 0);
        }
    }
}

test "full stores of version 1 are converted or stay as they are" {
    reached.tests += 1;
    var too_full: usize = 0;
    inline for (all_geometries) |g| {
        const R = Rig(g);
        for (0..runs(30)) |seed| {
            var rig: R = .{ .prng = .init(seed) };
            const r = rig.prng.random();
            rig.power_on(.zeros);
            try rig.start_v1();
            var lens: [128]u16 = @splat(0);
            const value: [g.longest]u8 = @splat(0x5a);
            var buffer: [g.longest]u8 = undefined;
            // One length for all keys or any, and the lengths that gain nothing from the shorter header.
            const tight: u16 = @intCast(std.mem.alignBackward(usize, 4 + g.longest, R.unit) -| (9 + seed % 2));
            var refused: usize = 0;
            while (refused < 6) {
                const key = r.uintLessThan(u32, @min(lens.len, 4 * R.size / (16 + g.longest)));
                const len: u16 = switch (seed % 4) {
                    0 => g.longest,
                    1 => 1 + r.uintLessThan(u16, 8),
                    2 => 1 + r.uintLessThan(u16, g.longest),
                    else => @max(1, tight),
                };
                if (lens[key] != 0 and r.uintLessThan(usize, 200) == 0) refused += 1;
                rig.old.store(key, value[0..len]) catch |err| {
                    try testing.expectEqual(error.NoSpace, err);
                    refused += 1;
                    continue;
                };
                lens[key] = len;
                if (r.uintLessThan(u8, 12) == 0) {
                    try rig.old.remove(key);
                    lens[key] = 0;
                }
            }
            rig.upgrade();
            rig.calm();
            const image = rig.mem;
            if (rig.open()) |_| {
                for (lens, 0..) |len, key| {
                    const got = try rig.s.fetch(@intCast(key), &buffer);
                    try testing.expectEqual(@as(usize, len), if (got) |data| data.len else 0);
                }
                // There is no way back.
                try testing.expectError(error.FormatMismatch, rig.old.init(.{ .rig = &rig }));
                rig.calm();
                try rig.open();
                try testing.expectEqual(@as(usize, 0), rig.nor.mutations);
            } else |err| {
                try expect_refusal(error.NoSpace, @as(anyerror!void, err));
                try testing.expectEqualSlices(u8, &image, &rig.mem);
                try testing.expectEqual(@as(usize, 0), rig.nor.mutations);
                try expect_not_open(&rig);
                too_full += 1;
                try rig.old.init(.{ .rig = &rig });
                for (lens, 0..) |len, key| {
                    const got = try rig.old.fetch(@intCast(key), &buffer);
                    try testing.expectEqual(@as(usize, len), if (got) |data| data.len else 0);
                }
                try testing.expect(try rig.apply(.format));
                try rig.use_all_sectors();
            }
        }
    }
    try testing.expect(too_full != 0);
}

/// The room rule of docs/design/kv-store.md, "Upgrade from version 1", for 4-byte units.
fn always_converts(comptime Flash: type, comptime Key: type, comptime options: kv_store.Options) bool {
    const longest = kv_store.value_size(Flash, Key, options, options.max_value_len);
    return options.sector_count <= 16 and (options.sector_count - 2) * longest <= kv_store.capacity(Flash, Key, options);
}

test "a store of version 1 that does not fit stays as it is" {
    reached.tests += 1;
    const F = kv_store.TestFlash(4, 4, 256);
    const options: kv_store.Options = .{ .sector_count = 4, .max_value_len = 123 };
    comptime std.debug.assert(!always_converts(*F, u32, options));
    var image: [4 * F.erase_size]u8 = @splat(0xff);
    var flash: F = .{ .mem = &image };
    const value: [115]u8 = @splat(0x5a);
    var old: version_1.Store(*F, u32, options) = .{};
    try old.init(&flash);
    for (0..2) |key| try old.store(@intCast(key), &value);

    const before = image;
    flash.disarm();
    var s: kv_store.Store(*F, u32, options) = .{};
    try testing.expectError(error.NoSpace, s.init(&flash));
    try testing.expectEqual(@as(usize, 0), flash.mutations);
    try testing.expectEqualSlices(u8, &before, &image);

    // The way on: version 1, and less in the store.
    old = .{};
    try old.init(&flash);
    var buffer: [123]u8 = undefined;
    for (0..2) |key| try testing.expectEqualSlices(u8, &value, (try old.fetch(@intCast(key), &buffer)).?);
    try old.remove(1);
    try s.init(&flash);
    try testing.expectEqualSlices(u8, &value, (try s.fetch(0, &buffer)).?);
    try testing.expectEqual(null, try s.fetch(1, &buffer));
}

test "every full store of version 1 is converted if the room rule holds" {
    reached.tests += 1;
    const words_256 = kv_store.TestFlash(4, 4, 256);
    const words_4096 = kv_store.TestFlash(4, 4, 4096);
    const quads_4096 = kv_store.ConvertingTestFlash(16, 4, 4096, 256);
    const pages_4096 = kv_store.TestFlash(256, 4, 4096);
    inline for (.{
        // The self-tests of the examples.
        .{ words_4096, u8, 2, 4 },
        .{ words_4096, u32, 2, 4 },
        .{ words_4096, u32, 2, 255 },
        .{ pages_4096, u32, 2, 4 },
        // Two and three sectors, whatever the values. Then more, with values that are not too long.
        .{ words_256, u32, 2, 92 },
        .{ words_256, u32, 3, 123 },
        .{ words_256, u32, 4, 118 },
        .{ words_256, u32, 5, 108 },
        .{ words_256, u32, 16, 96 },
        // A smaller unit.
        .{ quads_4096, u32, 2, 255 },
        .{ quads_4096, u32, 5, 1000 },
    }) |row| {
        const F, const Key, const sectors, const longest = row;
        const options: kv_store.Options = .{ .sector_count = sectors, .max_value_len = longest };
        if (F.write_size == 4) comptime std.debug.assert(always_converts(*F, Key, options));
        const OldFlash = kv_store.TestFlash(F.v1_write_size, F.read_size, F.erase_size);
        for (0..runs(12)) |seed| {
            var image: [sectors * F.erase_size]u8 = @splat(0xff);
            var old_flash: OldFlash = .{ .mem = &image };
            var flash: F = .{ .mem = &image };
            var prng: Random.DefaultPrng = .init(seed);
            const r = prng.random();
            var old: version_1.Store(*OldFlash, Key, options) = .{};
            try old.init(&old_flash);
            var lens: [250]u16 = @splat(0);
            const value: [longest]u8 = @splat(0x5a);
            var buffer: [longest]u8 = undefined;
            const one_len = 1 + r.uintLessThan(u16, longest);
            const key_count = if (r.boolean()) lens.len else 1 + r.uintLessThan(usize, lens.len);
            var changes: usize = 0;
            var refused: usize = 0;
            while (refused < 8 and changes < 2 * lens.len) : (changes += 1) {
                const key = r.uintLessThan(usize, key_count);
                const len = switch (seed % 3) {
                    0 => longest,
                    1 => one_len,
                    else => 1 + r.uintLessThan(u16, longest),
                };
                old.store(@intCast(key), value[0..len]) catch |err| {
                    try testing.expectEqual(error.NoSpace, err);
                    refused += 1;
                    continue;
                };
                lens[key] = len;
            }
            var s: kv_store.Store(*F, Key, options) = .{};
            try s.init(&flash);
            for (lens, 0..) |len, key| {
                const got = try s.fetch(@intCast(key), &buffer);
                try testing.expectEqual(@as(usize, len), if (got) |data| data.len else 0);
            }
        }
    }
}

test "a table of one key" {
    reached.tests += 1;
    const F = kv_store.TestFlash(4, 4, 8192);
    const Key = [1020]u8;
    const S = kv_store.Store(*F, Key, .{ .sector_count = 3, .max_value_len = 8 });
    const S1 = version_1.Store(*F, Key, .{ .sector_count = 3, .max_value_len = 8 });
    for (0..runs(60)) |seed| {
        var image: [3 * F.erase_size]u8 = @splat(0xff);
        var cells: [image.len]F.Cell = @splat(.{});
        var flash: F = .{ .mem = &image, .cells = &cells, .prng = .init(seed) };
        var prng: Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var values: [6]?u64 = @splat(null);
        if (seed % 2 == 1) {
            var old: S1 = .{};
            try old.init(&flash);
            for (0..20) |i| {
                const key = r.uintLessThan(u8, values.len);
                try old.store(@splat(key), std.mem.asBytes(&@as(u64, i)));
                values[key] = i;
            }
        }
        var s: S = .{};
        for (0..12) |round| {
            flash.reading = r.enumValue(F.Reading);
            flash.disarm();
            s = .{};
            try s.init(&flash);
            for (0..12) |i| {
                const key = r.uintLessThan(u8, values.len);
                const value: ?u64 = if (r.uintLessThan(u8, 4) == 0) null else round * 100 + i;
                if (i == 8) flash.arm(r.uintLessThan(usize, 600), .{ .cut = .undecided }, seed);
                const result = if (value) |v| s.store_as(@splat(key), v) else s.remove(@splat(key));
                if (result) |_| {
                    values[key] = value;
                    continue;
                } else |err| try testing.expectEqual(error.PowerLoss, err);
                flash.disarm();
                try s.init(&flash);
                const got = try s.fetch_as(@splat(key), u64);
                try testing.expect(got == value or got == values[key]);
                values[key] = got;
                break;
            }
            flash.disarm();
            for (values, 0..) |value, key| try testing.expectEqual(value, try s.fetch_as(@splat(@intCast(key)), u64));
        }
    }
}

// The last one: it counts what those before it have done.
test "every row of the tables is reached" {
    if (reached.tests != @import("builtin").test_functions.len - 1) return error.SkipZigTest;
    for (std.enums.values(Step)) |step| {
        if (reached.cuts.get(step) == 0) std.debug.print("no cut in {t}\n", .{step});
        try testing.expect(reached.cuts.get(step) != 0);
    }
    for (std.enums.values(Row)) |row| {
        if (reached.rows.get(row) == 0) std.debug.print("not found: {t}\n", .{row});
        try testing.expect(reached.rows.get(row) != 0);
    }
    for (std.enums.values(Call)) |call| for (std.enums.values(State)) |state| {
        if (reached.calls.get(call).get(state) == 0) std.debug.print("no {t} while {t}\n", .{ call, state });
        try testing.expect(reached.calls.get(call).get(state) != 0);
    };
    for (std.enums.values(Refusal)) |refusal| {
        if (reached.refusals.get(refusal) == 0) std.debug.print("no error {t}\n", .{refusal});
        try testing.expect(reached.refusals.get(refusal) != 0);
    }
}
