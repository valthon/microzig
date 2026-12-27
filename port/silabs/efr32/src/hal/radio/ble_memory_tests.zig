const std = @import("std");
const testing = std.testing;
const memory = @import("ble_memory.zig");
const Heap = memory.Heap(1024, .{ .enter = enter, .leave = leave });
var heap: Heap = .{};
var given: ?*Heap = &heap;
const api = memory.Bindings(Heap, &given);
var masked = false;
var interrupt: ?*const fn () void = null;
var nested: ?*anyopaque = null;
var pool: memory.Pool = .{};

fn enter() bool {
    const old = masked;
    masked = true;
    return old;
}

fn leave(old: bool) void {
    std.debug.assert(masked);
    masked = old;
    if (!old) {
        const run = interrupt orelse return;
        interrupt = null;
        run();
    }
}

fn take_heap() void {
    nested = api.sl_malloc(16);
}

fn take_pool() void {
    std.debug.assert(api.sl_memory_pool_alloc(&pool, &nested) == .ok);
}

fn bytes(ptr: *anyopaque, size: usize) []u8 {
    return @as([*]u8, @ptrCast(ptr))[0..size];
}

test "an interrupt on return from allocation cannot take the same block" {
    heap = .{};
    interrupt = take_heap;
    const first = api.sl_malloc(16).?;
    try testing.expect(nested != null and nested != first);
    api.sl_free(first);
    api.sl_free(nested);
    nested = null;
    try testing.expectEqual(.ok, api.sl_memory_create_pool(5, 2, &pool));
    interrupt = take_pool;
    var block: ?*anyopaque = null;
    try testing.expectEqual(.ok, api.sl_memory_pool_alloc(&pool, &block));
    try testing.expect(nested != null and nested != block);
    try testing.expect(api.sl_memory_pool_free(&pool, first) != .ok);
    try testing.expectEqual(.ok, api.sl_memory_pool_free(&pool, block));
    try testing.expect(api.sl_memory_pool_free(&pool, block) != .ok);
    try testing.expectEqual(.ok, api.sl_memory_pool_free(&pool, nested));
    try testing.expectEqual(.ok, api.sl_memory_delete_pool(&pool));
    try testing.expect(!masked);
}

// Model the array in eight-byte units. A live tag owns its header,
// payload and any last unit too small to split off as another block.
const Model = struct {
    owners: [128]?usize = @splat(null),
    peak: usize = 0,

    fn allocate(self: *Model, tag: usize, size: usize) bool {
        const needed = 1 + (size + 7) / 8;
        var run: usize = 0;
        for (self.owners, 0..) |owner, i| {
            run = if (owner == null) run + 1 else 0;
            if (run != needed) continue;
            var end = i + 1;
            if (end < self.owners.len and self.owners[end] == null and
                (end + 1 == self.owners.len or self.owners[end + 1] != null)) end += 1;
            @memset(self.owners[i + 1 - run .. end], tag);
            var used: usize = 0;
            for (self.owners) |o| {
                if (o != null) used += 8;
            }
            self.peak = @max(self.peak, used);
            return true;
        }
        return false;
    }

    fn release(self: *Model, tag: usize) void {
        for (&self.owners) |*owner| {
            if (owner.* == tag) owner.* = null;
        }
    }
};

test "random heap allocations keep their contents and coalesce back to one block" {
    heap = .{};
    try testing.expectEqual(0, heap.memory_used());
    var prng: std.Random.DefaultPrng = .init(72);
    const random = prng.random();
    var live: [32]?[]u8 = @splat(null);
    var model: Model = .{};
    var exhausted = false;
    for (0..3000) |_| {
        const i = random.uintLessThan(usize, live.len);
        if (live[i]) |block| {
            model.release(i);
            api.sl_free(block.ptr);
            live[i] = null;
        } else {
            const size = 1 + random.uintLessThan(usize, 128);
            const result = api.sl_malloc(size);
            try testing.expectEqual(model.allocate(i, size), result != null);
            if (result) |ptr| {
                try testing.expectEqual(0, @intFromPtr(ptr) % 8);
                live[i] = bytes(ptr, size);
                @memset(live[i].?, @intCast(i));
            } else exhausted = true;
        }
        for (live, 0..) |slot, tag| {
            const block = slot orelse continue;
            try testing.expect(std.mem.allEqual(u8, block, @intCast(tag)));
        }
        try testing.expectEqual(model.peak, heap.memory_used());
    }
    for (live) |slot| if (slot) |block| api.sl_free(block.ptr);
    try testing.expect(exhausted);
    try testing.expectEqual(model.peak, heap.memory_used());
    try testing.expect(api.sl_malloc(std.math.maxInt(usize)) == null);
    try testing.expect(api.sl_calloc(std.math.maxInt(usize), 2) == null);
    const all = api.sl_calloc(127, 8).?;
    try testing.expect(std.mem.allEqual(u8, bytes(all, 1016), 0));
    try testing.expect(api.sl_malloc(1) == null);
    try testing.expectEqual(1024, heap.memory_used());
    api.sl_free(all);
    api.sl_free(null);
}

test "pool quota survives heap exhaustion, random returns and handle reuse" {
    heap = .{};
    var handle: ?*memory.Pool = null;
    try testing.expectEqual(@sizeOf(memory.Pool), api.sl_memory_pool_handle_get_size());
    try testing.expectEqual(.ok, api.sl_memory_pool_handle_alloc(&handle));
    const p = handle.?;
    try testing.expect(api.sl_memory_create_pool(std.math.maxInt(usize), 2, p) != .ok);
    try testing.expect(api.sl_memory_create_pool(128, 20, p) != .ok);
    try testing.expectEqual(.ok, api.sl_memory_create_pool_advanced(null, 13, 9, 16, p));
    var rest: [64]?*anyopaque = @splat(null);
    for (&rest) |*slot| slot.* = api.sl_malloc(8) orelse break;
    try testing.expect(api.sl_malloc(8) == null);
    var live: [9]?*anyopaque = @splat(null);
    var count: usize = 0;
    var prng: std.Random.DefaultPrng = .init(132);
    for (0..500) |step| {
        const i = if (step < 9) step else prng.random().uintLessThan(usize, live.len);
        if (live[i]) |ptr| {
            try testing.expectEqual(.ok, api.sl_memory_pool_free(p, ptr));
            live[i] = null;
            count -= 1;
        } else {
            try testing.expectEqual(.ok, api.sl_memory_pool_alloc(p, &live[i]));
            try testing.expectEqual(0, @intFromPtr(live[i].?) % 16);
            @memset(bytes(live[i].?, 13), @intCast(i));
            count += 1;
        }
        for (live, 0..) |slot, tag| if (slot) |ptr| {
            try testing.expect(std.mem.allEqual(u8, bytes(ptr, 13), @intCast(tag)));
        };
        try testing.expectEqual(9, api.sl_memory_pool_get_total_block_count(p));
        try testing.expectEqual(count, api.sl_memory_pool_get_used_block_count(p));
        try testing.expectEqual(9 - count, api.sl_memory_pool_get_free_block_count(p));
        if (count == 9) {
            var extra: ?*anyopaque = null;
            try testing.expect(api.sl_memory_pool_alloc(p, &extra) != .ok);
            try testing.expect(api.sl_memory_delete_pool(p) != .ok);
        }
    }
    for (live) |slot| if (slot) |ptr| try testing.expectEqual(.ok, api.sl_memory_pool_free(p, ptr));
    try testing.expectEqual(.ok, api.sl_memory_delete_pool(p));
    for (rest) |ptr| api.sl_free(ptr);
    try testing.expectEqual(.ok, api.sl_memory_create_pool(7, 1, p));
    var last: ?*anyopaque = null;
    try testing.expectEqual(.ok, api.sl_memory_pool_alloc(p, &last));
    try testing.expectEqual(.ok, api.sl_memory_delete_pool_force(p));
    try testing.expectEqual(.ok, api.sl_memory_pool_handle_free(p));
    const all = api.sl_malloc(1016).?;
    api.sl_free(all);
}

test "lightweight pool defaults, bad reservations and exhaustion" {
    memory.export_functions(Heap, &given);
    heap = .{};
    var p: memory.Pool = .{};
    try testing.expectEqual(.not_supported, api.sl_memory_create_pool_advanced(&p, 1, 1, 8, &p));
    try testing.expectEqual(.invalid_parameter, api.sl_memory_create_pool_advanced(null, 1, 1, 3, &p));
    try testing.expectEqual(.ok, api.sl_memory_create_pool_advanced(null, 1, 1, 0xffffffff, &p));
    var block: ?*anyopaque = null;
    try testing.expectEqual(.ok, api.sl_memory_pool_alloc(&p, &block));
    try testing.expectEqual(0, @intFromPtr(block.?) % 8);
    var extra = block;
    try testing.expectEqual(.empty, api.sl_memory_pool_alloc(&p, &extra));
    try testing.expect(extra == null);
    try testing.expectEqual(.ok, api.sl_memory_pool_free(&p, block));
    try testing.expectEqual(.ok, api.sl_memory_delete_pool(&p));
    const all = api.sl_malloc(1016).?;
    var handle: ?*memory.Pool = &p;
    try testing.expectEqual(.allocation_failed, api.sl_memory_pool_handle_alloc(&handle));
    try testing.expect(handle == null);
    api.sl_free(all);
}

test "live controller bytes expose growth below an unchanged startup peak" {
    heap = .{};
    const temporary = api.sl_malloc(64).?;
    const peak = heap.memory_used();
    api.sl_free(temporary);
    try testing.expectEqual(0, heap.live_bytes());
    const small = api.sl_malloc(8).?;
    defer api.sl_free(small);
    try testing.expectEqual(peak, heap.memory_used());
    try testing.expectEqual(16, heap.live_bytes());
    try testing.expect(!masked);
}

test "no call reaches a heap before the application has given one" {
    heap = .{};
    given = null;
    defer given = &heap;
    var unmade: memory.Pool = .{};
    try testing.expectEqual(null, api.sl_malloc(8));
    try testing.expectEqual(null, api.sl_calloc(1, 8));
    api.sl_free(null);
    try testing.expectEqual(.allocation_failed, api.sl_memory_create_pool(8, 1, &unmade));
    try testing.expectEqual(.invalid_state, api.sl_memory_delete_pool(&unmade));
    try testing.expectEqual(0, heap.memory_used());
}

test "an allocation without a pool clears the caller's pointer" {
    var byte: u8 = 0;
    var block: ?*anyopaque = &byte;
    try testing.expectEqual(.null_pointer, api.sl_memory_pool_alloc(null, &block));
    try testing.expectEqual(null, block);
}
