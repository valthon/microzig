//! The controller's own heap. Free spans are in address order so a return
//! can join both neighbours without walking the allocated blocks.
const std = @import("std");
const Mask = @import("ble_calls.zig").Mask;

// sl_memory_manager.h, lightweight sl_memory_pool_t.
pub const Pool = extern struct {
    base: ?[*]u8 = null,
    head: ?*Node = null,
    count: usize = 0,
    stride: usize = 0,

    const Node = struct { next: ?*Node };
    // Immediately before the aligned blocks. The allocation starts with
    // one bit per block, so even a duplicate return takes constant time.
    const Info = struct { allocation: [*]u8, used: usize };

    fn info(self: *const Pool) *Info {
        return @ptrCast(@alignCast(self.base.? - @sizeOf(Info)));
    }

    fn mark(self: *Pool, ptr: *anyopaque, taken: bool) bool {
        const offset = @intFromPtr(ptr) -% @intFromPtr(self.base.?);
        if (offset >= self.count * self.stride or offset % self.stride != 0) return false;
        const i = offset / self.stride;
        const meta = self.info();
        const byte = &meta.allocation[i / 8];
        const bit = @as(u8, 1) << @intCast(i % 8);
        if ((byte.* & bit != 0) == taken) return false;
        byte.* ^= bit;
        if (taken) meta.used += 1 else meta.used -= 1;
        return true;
    }
};

// Values from platform/common/inc/sl_status.h.
const Status = enum(u32) {
    ok = 0,
    invalid_state = 2,
    not_supported = 0xf,
    allocation_failed = 0x19,
    empty = 0x1b,
    invalid_parameter = 0x21,
    null_pointer = 0x22,
};

pub fn Heap(comptime capacity: usize, comptime mask: Mask) type {
    const Header = extern struct { size: u32, next: u32 };
    const unit = @sizeOf(Header);
    const end: u32 = capacity - capacity % unit;
    if (end < 2 * unit) @compileError("Bluetooth heap needs room for a header and a block");

    return struct {
        const Self = @This();
        storage: [capacity]u8 align(8) = undefined,
        first: u32 = 0,
        initialized: bool = false,
        used: usize = 0,
        peak: usize = 0,

        fn header(self: *Self, offset: u32) *Header {
            return @ptrCast(@alignCast(&self.storage[offset]));
        }

        pub fn memory_used(self: *const Self) usize {
            const old = mask.enter();
            defer mask.leave(old);
            return self.peak;
        }

        pub fn live_bytes(self: *const Self) usize {
            const old = mask.enter();
            defer mask.leave(old);
            return self.used;
        }

        fn allocate(self: *Self, size: usize) ?[*]u8 {
            if (size == 0 or size > end - unit) return null;
            const needed: u32 = @intCast(unit + std.mem.alignForward(usize, size, unit));
            const old = mask.enter();
            defer mask.leave(old);
            if (!self.initialized) {
                self.header(0).* = .{ .size = end, .next = end };
                self.initialized = true;
            }
            var link = &self.first;
            while (link.* != end) {
                const offset = link.*;
                const span = self.header(offset);
                if (span.size < needed) {
                    link = &span.next;
                    continue;
                }
                const left = span.size - needed;
                if (left >= 2 * unit) {
                    link.* = offset + needed;
                    self.header(link.*).* = .{ .size = left, .next = span.next };
                    span.size = needed;
                } else link.* = span.next;
                self.used += span.size;
                self.peak = @max(self.peak, self.used);
                return self.storage[offset + unit ..].ptr;
            }
            return null;
        }

        // As for free(), ptr must be null or a live result of allocate.
        fn release(self: *Self, ptr: ?*anyopaque) void {
            const address = @intFromPtr(ptr orelse return);
            const offset: u32 = @intCast(address - @intFromPtr(&self.storage) - unit);
            const old = mask.enter();
            defer mask.leave(old);
            const span = self.header(offset);
            self.used -= span.size;
            var link = &self.first;
            var previous: ?u32 = null;
            while (link.* < offset) {
                previous = link.*;
                link = &self.header(link.*).next;
            }
            span.next = link.*;
            if (span.next != end and offset + span.size == span.next) {
                const next = self.header(span.next);
                span.size += next.size;
                span.next = next.next;
            }
            if (previous) |before| {
                const prev = self.header(before);
                if (before + prev.size == offset) {
                    prev.size += span.size;
                    prev.next = span.next;
                    return;
                }
            }
            link.* = offset;
        }

        fn create(self: *Self, pool: *Pool, size: usize, count: u32, alignment: usize) Status {
            const a = if (alignment == 0xffffffff) 8 else alignment;
            if (size == 0 or count == 0 or !std.math.isPowerOfTwo(a) or a > 512) return .invalid_parameter;
            if (size > capacity or count > capacity) return .allocation_failed;
            const boundary = @max(a, 8);
            const stride = std.mem.alignForward(usize, size, boundary);
            const bitmap = (@as(usize, count) + 7) / 8;
            const prefix = bitmap + @sizeOf(Pool.Info);
            const overhead = prefix + boundary - 1;
            if (count > (capacity -| overhead) / stride) return .allocation_failed;
            const allocation = self.allocate(overhead + stride * count) orelse return .allocation_failed;
            // Private until publication. Initializing a large pool need not
            // delay the radio for the length of the free list.
            @memset(allocation[0..bitmap], 0);
            const address = std.mem.alignForward(usize, @intFromPtr(allocation) + prefix, boundary);
            var result: Pool = .{ .base = @ptrFromInt(address), .count = count, .stride = stride };
            result.info().* = .{ .allocation = allocation, .used = 0 };
            var i: usize = count;
            while (i != 0) {
                i -= 1;
                const node: *Pool.Node = @ptrCast(@alignCast(result.base.? + i * stride));
                node.next = result.head;
                result.head = node;
            }
            const old = mask.enter();
            defer mask.leave(old);
            pool.* = result;
            return .ok;
        }

        fn delete(self: *Self, pool: *Pool, force: bool) Status {
            const old = mask.enter();
            defer mask.leave(old);
            if (pool.base == null) return .invalid_state;
            const meta = pool.info();
            if (!force and meta.used != 0) return .invalid_state;
            self.release(meta.allocation);
            pool.* = .{};
            return .ok;
        }

        fn take(pool: *Pool, out: *?*anyopaque) Status {
            const old = mask.enter();
            defer mask.leave(old);
            out.* = null;
            const node = pool.head orelse return .empty;
            if (!pool.mark(node, true)) return .invalid_state;
            pool.head = node.next;
            out.* = node;
            return .ok;
        }

        fn put(pool: *Pool, ptr: *anyopaque) Status {
            const old = mask.enter();
            defer mask.leave(old);
            if (pool.base == null or !pool.mark(ptr, false)) return .invalid_parameter;
            const node: *Pool.Node = @ptrCast(@alignCast(ptr));
            node.next = pool.head;
            pool.head = node;
            return .ok;
        }

        fn blocks(pool: ?*const Pool, which: enum { total, free, used }) u32 {
            const old = mask.enter();
            defer mask.leave(old);
            const p = pool orelse return 0;
            if (p.base == null) return 0;
            return @intCast(switch (which) {
                .total => p.count,
                .free => p.count - p.info().used,
                .used => p.info().used,
            });
        }
    };
}

/// The library's C calls carry no context, so `owner` routes them to the one
/// heap that the application gave. Without it no allocation succeeds.
pub fn Bindings(comptime H: type, comptime owner: *const ?*H) type {
    return struct {
        pub fn sl_malloc(size: usize) callconv(.c) ?*anyopaque {
            const heap = owner.* orelse return null;
            return heap.allocate(size);
        }

        pub fn sl_calloc(count: usize, size: usize) callconv(.c) ?*anyopaque {
            const len = std.math.mul(usize, count, size) catch return null;
            const ptr: [*]u8 = @ptrCast(sl_malloc(len) orelse return null);
            @memset(ptr[0..len], 0);
            return ptr;
        }

        pub fn sl_free(ptr: ?*anyopaque) callconv(.c) void {
            if (owner.*) |heap| heap.release(ptr);
        }

        pub fn sl_memory_create_pool(size: usize, count: u32, pool: ?*Pool) callconv(.c) Status {
            return sl_memory_create_pool_advanced(null, size, count, 8, pool);
        }

        pub fn sl_memory_create_pool_advanced(reservation: ?*anyopaque, size: usize, count: u32, alignment: usize, pool: ?*Pool) callconv(.c) Status {
            if (reservation != null) return .not_supported;
            const heap = owner.* orelse return .allocation_failed;
            return heap.create(pool orelse return .null_pointer, size, count, alignment);
        }

        pub fn sl_memory_delete_pool(pool: ?*Pool) callconv(.c) Status {
            const heap = owner.* orelse return .invalid_state;
            return heap.delete(pool orelse return .null_pointer, false);
        }

        pub fn sl_memory_delete_pool_force(pool: ?*Pool) callconv(.c) Status {
            const heap = owner.* orelse return .invalid_state;
            return heap.delete(pool orelse return .null_pointer, true);
        }

        pub fn sl_memory_delete_pool_no_unreserve(_: ?*Pool) callconv(.c) Status {
            return .not_supported;
        }

        pub fn sl_memory_pool_alloc(pool: ?*Pool, out: ?*?*anyopaque) callconv(.c) Status {
            const block = out orelse return .null_pointer;
            block.* = null;
            return H.take(pool orelse return .null_pointer, block);
        }

        pub fn sl_memory_pool_free(pool: ?*Pool, ptr: ?*anyopaque) callconv(.c) Status {
            return H.put(pool orelse return .null_pointer, ptr orelse return .null_pointer);
        }

        pub fn sl_memory_pool_handle_alloc(out: ?*?*Pool) callconv(.c) Status {
            const handle = out orelse return .null_pointer;
            handle.* = @ptrCast(@alignCast(sl_calloc(1, @sizeOf(Pool)) orelse {
                handle.* = null;
                return .allocation_failed;
            }));
            return .ok;
        }

        pub fn sl_memory_pool_handle_free(pool: ?*Pool) callconv(.c) Status {
            sl_free(pool orelse return .null_pointer);
            return .ok;
        }

        pub fn sl_memory_pool_handle_get_size() callconv(.c) u32 {
            return @sizeOf(Pool);
        }

        pub fn sl_memory_pool_get_total_block_count(pool: ?*const Pool) callconv(.c) u32 {
            return H.blocks(pool, .total);
        }

        pub fn sl_memory_pool_get_free_block_count(pool: ?*const Pool) callconv(.c) u32 {
            return H.blocks(pool, .free);
        }

        pub fn sl_memory_pool_get_used_block_count(pool: ?*const Pool) callconv(.c) u32 {
            return H.blocks(pool, .used);
        }
    };
}

pub fn export_functions(comptime H: type, comptime owner: *const ?*H) void {
    const api = Bindings(H, owner);
    comptime {
        for (std.meta.declarations(api)) |decl| {
            @export(&@field(api, decl), .{ .name = decl });
        }
    }
}
