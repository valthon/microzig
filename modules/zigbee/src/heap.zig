const std = @import("std");

const alignment: std.mem.Alignment = .@"8";
const prefix = alignment.toByteUnits();

pub const Heap = struct {
    allocator: std.mem.Allocator,
    live: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),
    failures: std.atomic.Value(usize) = .init(0),

    pub fn alloc(self: *Heap, requested: usize) ?[*]u8 {
        // The core expects newlib's freeable allocation for a zero-size request.
        const size = @max(requested, 1);
        const total = std.math.add(usize, size, prefix) catch return self.exhausted();
        const buffer = self.allocator.rawAlloc(total, alignment, @returnAddress()) orelse return self.exhausted();
        const length: *usize = @ptrCast(@alignCast(buffer));
        length.* = size;
        self.grow(total);
        return buffer + prefix;
    }

    pub fn calloc(self: *Heap, count: usize, size: usize) ?[*]u8 {
        const length = std.math.mul(usize, count, size) catch return self.exhausted();
        const ptr = self.alloc(length) orelse return null;
        @memset(ptr[0..length], 0);
        return ptr;
    }

    pub fn free(self: *Heap, ptr: ?[*]u8) void {
        const payload = ptr orelse return;
        const block = allocation(payload);
        _ = self.live.fetchSub(block.len, .monotonic);
        self.allocator.rawFree(block, alignment, @returnAddress());
    }

    pub fn realloc(self: *Heap, ptr: ?[*]u8, size: usize) ?[*]u8 {
        const payload = ptr orelse return self.alloc(size);
        if (size == 0) {
            self.free(payload);
            return null;
        }
        const total = std.math.add(usize, size, prefix) catch return self.exhausted();
        const block = allocation(payload);
        const old_size = block.len - prefix;
        if (self.allocator.rawResize(block, alignment, total, @returnAddress())) {
            const length: *usize = @ptrCast(@alignCast(block.ptr));
            length.* = size;
            if (size > old_size) {
                self.grow(size - old_size);
            } else {
                _ = self.live.fetchSub(old_size - size, .monotonic);
            }
            return payload;
        }
        const new = self.alloc(size) orelse return null;
        const copied = @min(old_size, size);
        @memcpy(new[0..copied], payload[0..copied]);
        self.free(payload);
        return new;
    }

    fn grow(self: *Heap, size: usize) void {
        const used = self.live.fetchAdd(size, .monotonic) + size;
        _ = self.peak.fetchMax(used, .monotonic);
    }

    fn exhausted(self: *Heap) ?[*]u8 {
        _ = self.failures.fetchAdd(1, .monotonic);
        return null;
    }

    fn allocation(payload: [*]u8) []u8 {
        const base = payload - prefix;
        const length: *const usize = @ptrCast(@alignCast(base));
        return base[0 .. prefix + length.*];
    }
};

test "C heap preserves the old allocation on exhaustion and supports realloc variants" {
    var buffer: [80]u8 align(8) = undefined;
    var pool = std.heap.FixedBufferAllocator.init(&buffer);
    var heap: Heap = .{ .allocator = pool.allocator() };
    const a = heap.realloc(null, 16).?;
    @memset(a[0..16], 0xa5);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(a) % alignment.toByteUnits());
    try std.testing.expect(heap.realloc(a, 200) == null);
    try std.testing.expectEqual(@as(u8, 0xa5), a[15]);
    const b = heap.realloc(a, 32).?;
    try std.testing.expectEqual(@as(u8, 0xa5), b[15]);
    const c = heap.realloc(b, 8).?;
    try std.testing.expectEqual(@as(u8, 0xa5), c[7]);
    try std.testing.expect(heap.realloc(c, 0) == null);
    try std.testing.expectEqual(@as(usize, 0), heap.live.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 40), heap.peak.load(.monotonic));
    try std.testing.expect(heap.calloc(usize_max, 2) == null);
    const zeroed = heap.calloc(2, 3).?;
    try std.testing.expectEqualSlices(u8, &@as([6]u8, @splat(0)), zeroed[0..6]);
    heap.free(zeroed);
    try std.testing.expectEqual(@as(usize, 2), heap.failures.load(.monotonic));
}

const usize_max = std.math.maxInt(usize);

test "zero-size C allocations are distinct and freeable" {
    var heap: Heap = .{ .allocator = std.testing.allocator };
    {
        const empty = heap.alloc(0) orelse return error.TestUnexpectedResult;
        defer heap.free(empty);
        const no_items = heap.calloc(0, usize_max) orelse return error.TestUnexpectedResult;
        defer heap.free(no_items);
        const no_bytes = heap.calloc(usize_max, 0) orelse return error.TestUnexpectedResult;
        defer heap.free(no_bytes);
        try std.testing.expect(empty != no_items and empty != no_bytes and no_items != no_bytes);
    }
    try std.testing.expectEqual(@as(usize, 0), heap.live.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), heap.failures.load(.monotonic));
}
