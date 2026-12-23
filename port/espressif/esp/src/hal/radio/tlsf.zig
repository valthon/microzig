//! The shared radio heap: a two-level segregated-fit (TLSF) allocator with
//! constant time per allocation and free under its interrupt guard.
//!
//! The block layout and the size mapping follow Matthew Conte's tlsf 3.1
//! (BSD-3-Clause), as ESP-IDF v6.1.1 vendors it (`components/heap/tlsf/`),
//! with the granule raised from 4 to 8 bytes:
//! - A used block exposes a 4-byte size word before the user data. The word
//!   before it, the previous-physical link, lies in the tail of the previous
//!   block and is valid only while that block is free
//!   (`tlsf_block_functions.h:43-80`).
//! - Block sizes stay 4 mod 8, so with the first user pointer 8-aligned every
//!   user pointer is 8-aligned: the next block's data begins `size + 4` bytes on.
//!   A split leaves `s - s1 - 4` and a merge gives `s1 + s2 + 4`, both 4 mod 8.
//! - The minimum block, 12 bytes, holds the two free-list links and the next
//!   block's previous-physical link.
//!
//! Links are 32-bit offsets from the pool base, so the layout is the same on
//! the RV32 target and on 64-bit hosts. The lookups use a branch search for
//! the highest set bit, with no table, because RV32IMAC has no Zbb and a
//! lookup table would land in a merged constant pool outside the heap's RAM
//! sections.
const std = @import("std");
const assert = std.debug.assert;
const Alignment = std.mem.Alignment;
const microzig = @import("microzig");
const host_test = @import("callback_context.zig").host_test;
const heap_record = @import("heap_record.zig");

const granule_log2 = 3;
const granule = 1 << granule_log2;
const sl_log2 = 4;
const sl_count = 1 << sl_log2;
const fl_shift = sl_log2 + granule_log2;
const small_block_size = 1 << fl_shift;
/// The largest buffer `Tlsf.init` accepts: the top of the 16-256 KiB range
/// for which IDF chooses a second-level count of 16 (`tlsf.c:45-47`).
pub const max_buffer_len = 256 * 1024;
/// The first level, as IDF's `control_construct` computes it from the pool
/// size (`tlsf.c:42`, 32 - clz), here for the largest first block, which is
/// below `max_buffer_len`.
const fl_max_log2 = 32 - @clz(@as(u32, max_buffer_len - 1));
const fl_count = fl_max_log2 - fl_shift + 1;
const block_size_max: u32 = 1 << fl_max_log2;
comptime {
    assert(block_size_max >= max_buffer_len);
}

/// The size word before the user data.
const size_overhead = 4;
/// From a block's previous-physical link to its user data.
const data_offset = 8;
const block_size_min = 12;
/// The split remainder must hold a minimum block and its size word.
const split_min = block_size_min + size_overhead;

const free_bit: u32 = 1;
const prev_free_bit: u32 = 2;
const flag_bits: u32 = free_bit | prev_free_bit;
const no_block: u32 = std.math.maxInt(u32);

const Block = extern struct {
    prev_phys: u32,
    size_flags: u32,
    next_free: u32,
    prev_free: u32,

    fn size(self: *const Block) u32 {
        return self.size_flags & ~flag_bits;
    }

    fn set_size(self: *Block, value: u32) void {
        self.size_flags = value | (self.size_flags & flag_bits);
    }

    fn is_free(self: *const Block) bool {
        return self.size_flags & free_bit != 0;
    }

    fn is_prev_free(self: *const Block) bool {
        return self.size_flags & prev_free_bit != 0;
    }

    fn set_free(self: *Block, free: bool) void {
        self.size_flags = if (free) self.size_flags | free_bit else self.size_flags & ~free_bit;
    }

    fn set_prev_free(self: *Block, free: bool) void {
        self.size_flags = if (free) self.size_flags | prev_free_bit else self.size_flags & ~prev_free_bit;
    }
};

pub const Error = error{ BufferTooSmall, BufferTooLarge };

/// The core allocator's masked lock. Host tests mask through the stub's
/// critical section the same way.
const Lock = if (host_test) struct {
    held: ?@TypeOf(microzig.interrupt.enter_critical_section()) = null,

    fn lock(self: *@This()) void {
        const cs = microzig.interrupt.enter_critical_section();
        if (self.held != null) @panic("mutex already locked");
        self.held = cs;
    }

    fn unlock(self: *@This()) void {
        const cs = self.held.?;
        self.held = null;
        cs.leave();
    }
} else microzig.interrupt.Mutex;

pub const Tlsf = struct {
    /// The first block's address; every link is an offset from it.
    base: usize,
    fl_bitmap: u32 = 0,
    sl_bitmap: [fl_count]u32 = @splat(0),
    heads: [fl_count][sl_count]u32 = @splat(@splat(no_block)),
    /// The sum of the free blocks' sizes, kept by insert and remove.
    free_bytes: usize = 0,
    /// `free_bytes` at init: the whole pool as one free block.
    pool_bytes: usize = 0,
    /// The least `free_bytes` after a completed allocation or resize.
    free_low_water: usize = 0,
    mutex: Lock = .{},
    /// Host tests: requests above the 8-byte granule's alignment.
    over_aligned_requests: if (host_test) usize else void = if (host_test) 0 else {},
    /// Host tests: free-list operations and bitmap scans.
    test_ops: if (host_test) usize else void = if (host_test) 0 else {},

    /// One pool over `buffer`, at most `max_buffer_len` (256 KiB) long.
    pub fn init(buffer: []u8) Error!Tlsf {
        if (buffer.len > max_buffer_len) return error.BufferTooLarge;
        const start = @intFromPtr(buffer.ptr);
        // The first size word sits at 4 mod 8, with its previous-physical
        // word inside the buffer.
        const first_size_word = ((start + size_overhead + 3) & ~@as(usize, 7)) + 4;
        // The bytes before the first size word, then the first block's size
        // word, its data, and the sentinel's size word.
        const lead = first_size_word - start;
        if (buffer.len < lead + 2 * size_overhead + block_size_min) return error.BufferTooSmall;
        const room = buffer.len - lead - 2 * size_overhead;
        const block_size = ((room - 4) & ~@as(usize, 7)) + 4;
        assert(block_size < block_size_max);

        var self: Tlsf = .{ .base = first_size_word - 4 };
        const first = self.block_at(0);
        first.size_flags = @intCast(block_size);
        const sentinel = self.next_of(first);
        sentinel.size_flags = 0;
        first.set_prev_free(false);
        self.mark_free(first);
        self.insert(first);
        self.pool_bytes = self.free_bytes;
        self.free_low_water = self.free_bytes;
        return self;
    }

    pub fn allocator(self: *Tlsf) std.mem.Allocator {
        // Every allocator with this vtable comes from here, after the store.
        @as(*volatile ?*const std.mem.Allocator.VTable, &heap_record.tlsf_vtable).* = &vtable;
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// The bytes in free blocks, under the guard in constant time.
    pub fn free_heap(self: *Tlsf) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.free_bytes;
    }

    pub const Usage = struct {
        /// The most bytes outside free blocks, user data and size words,
        /// after any completed allocation or resize since init.
        peak_used: usize,
        /// The pool's bytes at init, all in one free block.
        pool: usize,
    };

    /// The peak use since init, under the guard. The heap counts it because
    /// init writes the sentinel's size word into the buffer's last word, so
    /// painting the buffer cannot show how far allocations reached.
    pub fn usage(self: *Tlsf) Usage {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ .peak_used = self.pool_bytes - self.free_low_water, .pool = self.pool_bytes };
    }

    /// Its address identifies a heap that writes the exhaustion record
    /// (`heap_record.records`).
    pub const vtable: std.mem.Allocator.VTable = .{
        .alloc = do_alloc,
        .resize = do_resize,
        .remap = std.mem.Allocator.noRemap,
        .free = do_free,
    };

    /// Writes the radio exhaustion record when the pool cannot serve the
    /// request, and closes its episode on success, inside the guard.
    fn do_alloc(ptr: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Tlsf = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (heap_record.fault_fires()) {
            heap_record.write_failure_locked(len, ret_addr);
            return null;
        }
        const before = heap_record.sequence_snapshot();
        const result = self.alloc_locked(len, @as(usize, 1) << @backingInt(alignment)) orelse {
            heap_record.write_failure_locked(len, ret_addr);
            return null;
        };
        heap_record.close_episode_locked(before);
        return result;
    }

    fn do_resize(ptr: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        const self: *Tlsf = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.resize_locked(memory.ptr, new_len);
    }

    fn do_free(ptr: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const self: *Tlsf = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.free_locked(memory.ptr);
    }

    fn alloc_locked(self: *Tlsf, len: usize, align_bytes: usize) ?[*]u8 {
        const size = adjust_size(len) orelse return null;
        if (align_bytes <= granule) {
            const block = self.take_fit(size) orelse return null;
            return self.prepare_used(block, size);
        }
        if (host_test) self.over_aligned_requests += 1;
        // TLSF's leading-gap trim (IDF `tlsf.c:542-610`): search for room to
        // cut a free block of at least the minimum ahead of the aligned data.
        const gap_minimum = split_min;
        const padded = adjust_size(@as(usize, size) +| align_bytes +| gap_minimum) orelse return null;
        var block = self.take_fit(padded) orelse return null;
        const data = self.data_of(block);
        var aligned = (data + align_bytes - 1) & ~(align_bytes - 1);
        var gap = aligned - data;
        if (gap != 0 and gap < gap_minimum) {
            const offset = @max(gap_minimum - gap, align_bytes);
            aligned = (aligned + offset + align_bytes - 1) & ~(align_bytes - 1);
            gap = aligned - data;
        }
        if (gap != 0) block = self.trim_free_leading(block, @intCast(gap));
        return self.prepare_used(block, size);
    }

    fn free_locked(self: *Tlsf, data: [*]u8) void {
        var block = self.block_of(data);
        assert(!block.is_free());
        self.mark_free(block);
        if (block.is_prev_free()) {
            const prev = self.block_at(block.prev_phys);
            self.remove(prev);
            block = self.absorb(prev, block);
        }
        const next = self.next_of(block);
        if (next.is_free()) {
            self.remove(next);
            block = self.absorb(block, next);
        }
        self.insert(block);
    }

    /// Grow into a free successor or shrink, in place. Constant time.
    fn resize_locked(self: *Tlsf, data: [*]u8, new_len: usize) bool {
        const size = adjust_size(new_len) orelse return false;
        const block = self.block_of(data);
        const current = block.size();
        if (size > current) {
            const next = self.next_of(block);
            if (!next.is_free() or current + size_overhead + next.size() < size) return false;
            self.remove(next);
            block.set_size(current + size_overhead + next.size());
            self.next_of(block).set_prev_free(false);
        }
        self.trim_used(block, size);
        self.note_free_low();
        return true;
    }

    /// Round a request to a block size: at least the minimum, 4 mod 8.
    fn adjust_size(len: usize) ?u32 {
        if (len >= block_size_max) return null;
        const size: u32 = @intCast(@max(len, block_size_min));
        return ((size + 3) & ~@as(u32, 7)) + 4;
    }

    /// Unlink a free block of at least `size`, or null.
    fn take_fit(self: *Tlsf, size: u32) ?*Block {
        var fl, var sl = mapping_search(size);
        if (fl >= fl_count) return null;
        if (host_test) self.test_ops += 1;
        var sl_map = self.sl_bitmap[fl] & (~@as(u32, 0) << @intCast(sl));
        if (sl_map == 0) {
            if (host_test) self.test_ops += 1;
            const fl_map = self.fl_bitmap & (~@as(u32, 0) << @intCast(fl + 1));
            if (fl_map == 0) return null;
            fl = ffs(fl_map);
            sl_map = self.sl_bitmap[fl];
        }
        sl = ffs(sl_map);
        const block = self.block_at(self.heads[fl][sl]);
        self.remove_at(block, fl, sl);
        return block;
    }

    /// Split off the tail beyond `size` as a free block, then mark used.
    fn prepare_used(self: *Tlsf, block: *Block, size: u32) [*]u8 {
        if (block.size() >= size + split_min) {
            self.insert(self.split(block, size));
        }
        block.set_free(false);
        self.next_of(block).set_prev_free(false);
        self.note_free_low();
        return @ptrFromInt(self.data_of(block));
    }

    /// Lower the low-water mark once an operation has returned every
    /// remainder to the lists. Mid-operation a taken block is off the lists
    /// whole, which would overstate the use.
    fn note_free_low(self: *Tlsf) void {
        self.free_low_water = @min(self.free_low_water, self.free_bytes);
    }

    /// Return the tail of a used block beyond `size` to the pool, merged
    /// with a free successor.
    fn trim_used(self: *Tlsf, block: *Block, size: u32) void {
        if (block.size() < size + split_min) return;
        var rest = self.split(block, size);
        rest.set_prev_free(false);
        const next = self.next_of(rest);
        if (next.is_free()) {
            self.remove(next);
            rest = self.absorb(rest, next);
        }
        self.insert(rest);
    }

    /// Cut a leading free block of `gap - 4` bytes off a taken block; the
    /// rest, whose data starts `gap` bytes on, is returned.
    fn trim_free_leading(self: *Tlsf, block: *Block, gap: u32) *Block {
        const lead_size = gap - size_overhead;
        assert(block.size() >= lead_size + split_min);
        const rest = self.split(block, lead_size);
        rest.prev_phys = self.offset_of(block);
        rest.set_prev_free(true);
        self.insert(block);
        return rest;
    }

    /// Cut `block` to `size` and return the remainder, marked free and
    /// linked to its successor; neither is on a list.
    fn split(self: *Tlsf, block: *Block, size: u32) *Block {
        const rest_size = block.size() - size - size_overhead;
        block.set_size(size);
        const rest = self.next_of(block);
        rest.size_flags = rest_size;
        self.mark_free(rest);
        return rest;
    }

    /// Merge `next` into its physical predecessor `block`.
    fn absorb(self: *Tlsf, block: *Block, next: *Block) *Block {
        block.set_size(block.size() + size_overhead + next.size());
        self.next_of(block).prev_phys = self.offset_of(block);
        return block;
    }

    fn mark_free(self: *Tlsf, block: *Block) void {
        block.set_free(true);
        const next = self.next_of(block);
        next.prev_phys = self.offset_of(block);
        next.set_prev_free(true);
    }

    fn insert(self: *Tlsf, block: *Block) void {
        if (host_test) self.test_ops += 1;
        const fl, const sl = mapping_insert(block.size());
        const offset = self.offset_of(block);
        const head = self.heads[fl][sl];
        block.next_free = head;
        block.prev_free = no_block;
        if (head != no_block) self.block_at(head).prev_free = offset;
        self.heads[fl][sl] = offset;
        self.fl_bitmap |= @as(u32, 1) << @intCast(fl);
        self.sl_bitmap[fl] |= @as(u32, 1) << @intCast(sl);
        self.free_bytes += block.size();
    }

    fn remove(self: *Tlsf, block: *Block) void {
        const fl, const sl = mapping_insert(block.size());
        self.remove_at(block, fl, sl);
    }

    fn remove_at(self: *Tlsf, block: *Block, fl: u32, sl: u32) void {
        if (host_test) self.test_ops += 1;
        if (block.prev_free != no_block) self.block_at(block.prev_free).next_free = block.next_free;
        if (block.next_free != no_block) self.block_at(block.next_free).prev_free = block.prev_free;
        if (self.heads[fl][sl] == self.offset_of(block)) {
            self.heads[fl][sl] = block.next_free;
            if (block.next_free == no_block) {
                self.sl_bitmap[fl] &= ~(@as(u32, 1) << @intCast(sl));
                if (self.sl_bitmap[fl] == 0) self.fl_bitmap &= ~(@as(u32, 1) << @intCast(fl));
            }
        }
        self.free_bytes -= block.size();
    }

    fn block_at(self: *const Tlsf, offset: u32) *Block {
        return @ptrFromInt(self.base + offset);
    }

    fn offset_of(self: *const Tlsf, block: *const Block) u32 {
        return @intCast(@intFromPtr(block) - self.base);
    }

    fn next_of(self: *const Tlsf, block: *const Block) *Block {
        return self.block_at(self.offset_of(block) + size_overhead + block.size());
    }

    fn data_of(self: *const Tlsf, block: *const Block) usize {
        return self.base + self.offset_of(block) + data_offset;
    }

    fn block_of(_: *const Tlsf, data: [*]u8) *Block {
        return @ptrFromInt(@intFromPtr(data) - data_offset);
    }
};

/// The class holding blocks of `size` (IDF `mapping_insert`).
fn mapping_insert(size: u32) struct { u32, u32 } {
    if (size < small_block_size) return .{ 0, size / (small_block_size / sl_count) };
    const fl = fls(size);
    const sl = (size >> @intCast(fl - sl_log2)) ^ (1 << sl_log2);
    return .{ fl - (fl_shift - 1), sl };
}

/// The first class whose every block holds `size` (IDF `mapping_search`).
fn mapping_search(size: u32) struct { u32, u32 } {
    if (size < small_block_size) return mapping_insert(size);
    const round = (@as(u32, 1) << @intCast(fls(size) - sl_log2)) - 1;
    return mapping_insert(size + round);
}

/// The index of the highest set bit of a nonzero word: a five-step branch
/// search, with no lookup table.
fn fls(word: u32) u32 {
    assert(word != 0);
    var x = word;
    var bit: u32 = 0;
    if (x & 0xffff0000 != 0) {
        x >>= 16;
        bit += 16;
    }
    if (x & 0xff00 != 0) {
        x >>= 8;
        bit += 8;
    }
    if (x & 0xf0 != 0) {
        x >>= 4;
        bit += 4;
    }
    if (x & 0xc != 0) {
        x >>= 2;
        bit += 2;
    }
    if (x & 0x2 != 0) bit += 1;
    return bit;
}

/// The index of the lowest set bit of a nonzero word.
fn ffs(word: u32) u32 {
    return fls(word & (~word +% 1));
}

// Host tests ------------------------------------------------------------

const testing = std.testing;

fn check_invariants(heap: *Tlsf, buffer: []const u8) !void {
    // Walk physical blocks from the first to the sentinel.
    var offset: u32 = 0;
    var free_sum: usize = 0;
    var prev_was_free = false;
    while (true) {
        const block = heap.block_at(offset);
        try testing.expect(@intFromPtr(block) >= @intFromPtr(buffer.ptr));
        try testing.expect(@intFromPtr(&block.size_flags) + 4 <= @intFromPtr(buffer.ptr) + buffer.len);
        try testing.expectEqual(prev_was_free, block.is_prev_free());
        if (block.size() == 0) break;
        try testing.expectEqual(@as(u32, 4), block.size() % 8);
        try testing.expect(block.size() >= block_size_min);
        try testing.expectEqual(@as(usize, 0), heap.data_of(block) % 8);
        if (block.is_free()) {
            try testing.expect(!prev_was_free);
            try testing.expectEqual(offset, heap.next_of(block).prev_phys);
            free_sum += block.size();
        }
        prev_was_free = block.is_free();
        offset = heap.offset_of(heap.next_of(block));
    }
    try testing.expectEqual(free_sum, heap.free_bytes);
    // Every listed block is free, in its class, and the bitmaps agree.
    var listed: usize = 0;
    for (0..fl_count) |fl| {
        for (0..sl_count) |sl| {
            const has_bit = heap.sl_bitmap[fl] & (@as(u32, 1) << @intCast(sl)) != 0;
            try testing.expectEqual(heap.heads[fl][sl] != no_block, has_bit);
            var link = heap.heads[fl][sl];
            var prev: u32 = no_block;
            while (link != no_block) {
                const block = heap.block_at(link);
                try testing.expect(block.is_free());
                try testing.expectEqual(prev, block.prev_free);
                const class_fl, const class_sl = mapping_insert(block.size());
                try testing.expectEqual(@as(u32, @intCast(fl)), class_fl);
                try testing.expectEqual(@as(u32, @intCast(sl)), class_sl);
                listed += block.size();
                prev = link;
                link = block.next_free;
            }
        }
        try testing.expectEqual(heap.sl_bitmap[fl] != 0, heap.fl_bitmap & (@as(u32, 1) << @intCast(fl)) != 0);
    }
    try testing.expectEqual(free_sum, listed);
}

test "tlsf: fls and ffs without a table" {
    for (0..32) |bit| {
        const word = @as(u32, 1) << @intCast(bit);
        try testing.expectEqual(@as(u32, @intCast(bit)), fls(word));
        try testing.expectEqual(@as(u32, @intCast(bit)), fls(word | (word >> 1)));
        try testing.expectEqual(@as(u32, @intCast(bit)), ffs(word | (word << 1)));
    }
    try testing.expectEqual(@as(u32, 31), fls(0xffffffff));
    try testing.expectEqual(@as(u32, 0), ffs(0xffffffff));
}

test "tlsf: a 256 KiB maximum gives twelve first-level rows and blocks below 2^18" {
    try testing.expectEqual(12, fl_count);
    const fl, _ = mapping_insert(block_size_max - 4);
    try testing.expectEqual(fl_count - 1, fl);
}

test "tlsf: split and merge restore one free block" {
    var buffer: [4096]u8 align(16) = undefined;
    var heap: Tlsf = try .init(&buffer);
    const whole = heap.free_bytes;
    const gpa = heap.allocator();
    const a = try gpa.alloc(u8, 100);
    const b = try gpa.alloc(u8, 13);
    const c_ = try gpa.alloc(u8, 1);
    try check_invariants(&heap, &buffer);
    // align8(max(n, 12) + 4) bytes per allocation.
    try testing.expectEqual(whole - 104 - 24 - 16, heap.free_bytes);
    gpa.free(b);
    try check_invariants(&heap, &buffer);
    gpa.free(a); // merges with the freed b
    try check_invariants(&heap, &buffer);
    gpa.free(c_); // merges with both neighbours
    try check_invariants(&heap, &buffer);
    try testing.expectEqual(whole, heap.free_bytes);
    try testing.expectEqual(@as(u32, 1), @popCount(heap.fl_bitmap));
}

test "tlsf: every alignment the Zig allocator asks for" {
    var buffer: [16384]u8 align(16) = undefined;
    // Start 4 bytes in, so the pool base is not the buffer's alignment.
    var heap: Tlsf = try .init(buffer[4..]);
    const gpa = heap.allocator();
    var held: [12][]u8 = undefined;
    inline for (0..12) |log2| {
        const alignment: Alignment = @fromBackingInt(@intCast(log2));
        const memory = gpa.rawAlloc(40 + log2, alignment, @returnAddress()) orelse return error.OutOfMemory;
        try testing.expect(alignment.check(@intFromPtr(memory)));
        @memset(memory[0 .. 40 + log2], 0xa5);
        held[log2] = memory[0 .. 40 + log2];
        try check_invariants(&heap, buffer[4..]);
    }
    try testing.expectEqual(@as(usize, 8), heap.over_aligned_requests);
    const whole = blk: {
        var probe_buffer: [16384]u8 align(16) = undefined;
        const probe: Tlsf = try .init(probe_buffer[4..]);
        break :blk probe.free_bytes;
    };
    inline for (0..12) |log2| gpa.rawFree(held[log2], @fromBackingInt(@intCast(log2)), @returnAddress());
    try check_invariants(&heap, buffer[4..]);
    try testing.expectEqual(whole, heap.free_bytes);
}

test "tlsf: exhaustion fails and freeing recovers" {
    var buffer: [2048]u8 align(16) = undefined;
    var heap: Tlsf = try .init(&buffer);
    const gpa = heap.allocator();
    const whole = heap.free_bytes;
    var held: [256][]u8 = undefined;
    var count: usize = 0;
    while (gpa.alloc(u8, 20)) |memory| : (count += 1) held[count] = memory else |_| {}
    try testing.expect(count > 10);
    try testing.expectError(error.OutOfMemory, gpa.alloc(u8, 20));
    try testing.expectError(error.OutOfMemory, gpa.alloc(u8, whole + 1));
    try check_invariants(&heap, &buffer);
    for (held[0..count]) |memory| gpa.free(memory);
    try check_invariants(&heap, &buffer);
    try testing.expectEqual(whole, heap.free_bytes);
    // TLSF searches a class whose every block fits, so the largest request
    // it serves from one free block is below that block's size class.
    const half = try gpa.alloc(u8, whole / 2);
    gpa.free(half);
    try testing.expectError(error.OutOfMemory, gpa.alloc(u8, block_size_max));
}

test "tlsf: init rejects a buffer too small for one block" {
    var small: [16]u8 align(16) = undefined;
    try testing.expectError(error.BufferTooSmall, Tlsf.init(&small));
}

test "tlsf: init returns BufferTooSmall for every buffer too short for one block" {
    var storage: [96]u8 align(16) = undefined;
    // Every length and every start offset: a short buffer is an error, never an
    // integer overflow, and the first length that fits yields a valid pool.
    for (0..8) |offset| {
        var fitted = false;
        for (0..64) |len| {
            const buffer = storage[offset..][0..len];
            if (Tlsf.init(buffer)) |*heap_const| {
                var heap = heap_const.*;
                fitted = true;
                try check_invariants(&heap, buffer);
                try testing.expect(heap.free_bytes >= block_size_min);
            } else |err| {
                try testing.expectEqual(error.BufferTooSmall, err);
                // Once one length fits, every longer one does.
                try testing.expect(!fitted);
            }
        }
        try testing.expect(fitted);
    }
}

test "tlsf: a buffer of exactly the maximum length is one pool" {
    const buffer = try testing.allocator.alignedAlloc(u8, .@"16", max_buffer_len);
    defer testing.allocator.free(buffer);
    // A 160 KiB radio heap: its first block also needs the top row.
    var mid: Tlsf = try .init(buffer[0 .. 160 * 1024]);
    try check_invariants(&mid, buffer[0 .. 160 * 1024]);
    var heap: Tlsf = try .init(buffer);
    try check_invariants(&heap, buffer);
    const whole = heap.free_bytes;
    try testing.expect(whole > 255 * 1024);
    // The first block sits in the top first-level row.
    const fl, _ = mapping_insert(@intCast(whole));
    try testing.expectEqual(fl_count - 1, fl);
    const gpa = heap.allocator();
    const big = try gpa.alloc(u8, 192 * 1024);
    @memset(big, 0x5a);
    const small = try gpa.alloc(u8, 40);
    try check_invariants(&heap, buffer);
    gpa.free(big);
    gpa.free(small);
    try check_invariants(&heap, buffer);
    try testing.expectEqual(whole, heap.free_bytes);
}

test "tlsf: init rejects a buffer one byte over the maximum" {
    const buffer = try testing.allocator.alignedAlloc(u8, .@"16", max_buffer_len + 1);
    defer testing.allocator.free(buffer);
    try testing.expectError(error.BufferTooLarge, Tlsf.init(buffer));
}

test "tlsf: resize grows into a free successor and shrinks in place" {
    var buffer: [4096]u8 align(16) = undefined;
    var heap: Tlsf = try .init(&buffer);
    const gpa = heap.allocator();
    const whole = heap.free_bytes;
    const a = try gpa.alloc(u8, 64);
    const b = try gpa.alloc(u8, 64);
    try testing.expect(!gpa.resize(a, 200)); // b is used
    gpa.free(b);
    try testing.expect(gpa.resize(a, 200));
    try check_invariants(&heap, &buffer);
    try testing.expect(gpa.resize(a.ptr[0..200], 16));
    try check_invariants(&heap, &buffer);
    gpa.free(a.ptr[0..16]);
    try check_invariants(&heap, &buffer);
    try testing.expectEqual(whole, heap.free_bytes);
}

test "tlsf: usage keeps the peak of bytes in use, not the extent of writes" {
    var buffer: [4096]u8 align(16) = undefined;
    @memset(&buffer, 0xa5);
    var heap: Tlsf = try .init(&buffer);
    // Init alone writes the buffer's last word: a paint scan reads it all as used.
    try testing.expect(!std.mem.allEqual(u8, buffer[buffer.len - 4 ..], 0xa5));
    const pool = heap.free_bytes;
    try testing.expectEqual(Tlsf.Usage{ .peak_used = 0, .pool = pool }, heap.usage());
    const gpa = heap.allocator();
    // Taking the whole pool to split it is not use: one byte costs 16.
    const one = try gpa.alloc(u8, 1);
    try testing.expectEqual(@as(usize, 16), heap.usage().peak_used);
    const a = try gpa.alloc(u8, 100);
    try testing.expectEqual(@as(usize, 16 + 104), heap.usage().peak_used);
    gpa.free(a);
    gpa.free(one);
    try testing.expectEqual(pool, heap.free_bytes);
    try testing.expectEqual(@as(usize, 120), heap.usage().peak_used);
    // Growing in place counts; shrinking keeps the peak.
    const b = try gpa.alloc(u8, 64);
    try testing.expect(gpa.resize(b, 400));
    const grown = heap.usage().peak_used;
    try testing.expectEqual(pool - heap.free_bytes, grown);
    try testing.expect(grown > 120);
    try testing.expect(gpa.resize(b.ptr[0..400], 16));
    try testing.expectEqual(grown, heap.usage().peak_used);
    gpa.free(b.ptr[0..16]);
    // An over-aligned request counts its block, not the leading gap it
    // returns to the pool.
    const c_ = gpa.rawAlloc(40, .@"64", @returnAddress()) orelse return error.OutOfMemory;
    try testing.expect(pool - heap.free_bytes < grown);
    try testing.expectEqual(grown, heap.usage().peak_used);
    gpa.rawFree(c_[0..40], .@"64", @returnAddress());
    try check_invariants(&heap, &buffer);
}

test "tlsf: a randomized trace matches a reference model" {
    var buffer: [32768]u8 align(16) = undefined;
    var heap: Tlsf = try .init(&buffer);
    const gpa = heap.allocator();
    const whole = heap.free_bytes;
    var prng: std.Random.DefaultPrng = .init(0x7f5a_2c19);
    const random = prng.random();
    const Live = struct { memory: []u8, alignment: Alignment, fill: u8 };
    var live: [200]Live = undefined;
    var count: usize = 0;
    var peak: usize = 0;
    for (0..20_000) |step| {
        if (count < live.len and (count == 0 or random.boolean())) {
            const len = 1 + random.uintLessThan(usize, if (random.uintLessThan(u8, 8) == 0) 2048 else 96);
            const alignment: Alignment = @fromBackingInt(@intCast(if (random.uintLessThan(u8, 10) == 0) random.uintLessThan(u8, 7) else random.uintLessThan(u8, 4)));
            const memory = gpa.rawAlloc(len, alignment, @returnAddress()) orelse continue;
            try testing.expect(alignment.check(@intFromPtr(memory)));
            try testing.expect(@intFromPtr(memory) >= @intFromPtr(&buffer) and @intFromPtr(memory) + len <= @intFromPtr(&buffer) + buffer.len);
            const fill: u8 = @truncate(step);
            @memset(memory[0..len], fill);
            live[count] = .{ .memory = memory[0..len], .alignment = alignment, .fill = fill };
            count += 1;
            peak = @max(peak, whole - heap.free_bytes);
        } else {
            const index = random.uintLessThan(usize, count);
            const entry = live[index];
            // The reference model: no other allocation wrote these bytes.
            for (entry.memory) |byte| try testing.expectEqual(entry.fill, byte);
            gpa.rawFree(entry.memory, entry.alignment, @returnAddress());
            count -= 1;
            live[index] = live[count];
        }
        if (step % 64 == 0) try check_invariants(&heap, &buffer);
    }
    for (live[0..count]) |entry| {
        for (entry.memory) |byte| try testing.expectEqual(entry.fill, byte);
        gpa.rawFree(entry.memory, entry.alignment, @returnAddress());
    }
    try check_invariants(&heap, &buffer);
    try testing.expectEqual(whole, heap.free_bytes);
    try testing.expectEqual(Tlsf.Usage{ .peak_used = peak, .pool = whole }, heap.usage());
}

test "tlsf: work per alloc and free does not grow with the free blocks" {
    var counts: [3][2]usize = undefined;
    for ([_]usize{ 1, 100, 1000 }, 0..) |free_blocks, row| {
        const buffer = try testing.allocator.alignedAlloc(u8, .@"16", 120 * 1024);
        defer testing.allocator.free(buffer);
        var heap: Tlsf = try .init(buffer);
        const gpa = heap.allocator();
        // Alternate held and freed 52-byte blocks, so `free_blocks` small free
        // blocks sit in one class below the request's.
        var held: [2000][]u8 = undefined;
        for (0..2 * free_blocks) |i| held[i] = try gpa.alloc(u8, 52);
        var i: usize = 0;
        while (i < 2 * free_blocks) : (i += 2) gpa.free(held[i]);
        try check_invariants(&heap, buffer);
        heap.test_ops = 0;
        const memory = try gpa.alloc(u8, 300);
        counts[row][0] = heap.test_ops;
        heap.test_ops = 0;
        gpa.free(memory);
        counts[row][1] = heap.test_ops;
        try check_invariants(&heap, buffer);
    }
    for (counts[1..]) |row| {
        try testing.expectEqual(counts[0][0], row[0]);
        try testing.expectEqual(counts[0][1], row[1]);
    }
}
