//! Backing allocations for the pinned BLE controller and its NPL objects.
//! Retain blocks acquired during startup for reuse by the same configuration.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const StartupMemory = struct {
    backing: Allocator = .{ .ptr = undefined, .vtable = &unbacked_vtable },
    phase: enum { record, replay, running } = .record,
    blocks: ?*Block = null,
    live_allocations: usize = 0,

    const Block = struct {
        next: ?*Block,
        len: usize,
        alignment: Alignment,
        reserved: bool,
        in_use: bool,

        fn payload_offset(alignment: Alignment) usize {
            return alignment.forward(@sizeOf(Block));
        }

        fn payload(self: *Block) [*]u8 {
            return @as([*]u8, @ptrCast(self)) + payload_offset(self.alignment);
        }

        fn release(self: *Block, backing: Allocator, caller: usize) linksection(".ram_text") void {
            const raw: [*]u8 = @ptrCast(self);
            backing.rawFree(raw[0 .. payload_offset(self.alignment) + self.len], self.alignment.max(.of(Block)), caller);
        }
    };

    pub fn allocator(self: *StartupMemory) Allocator {
        return .{ .ptr = self, .vtable = &startup_vtable };
    }

    pub fn replay(self: *StartupMemory) void {
        self.verify_retired();
        self.phase = .replay;
    }

    pub fn publish(self: *StartupMemory) void {
        self.phase = .running;
    }

    pub fn verify_retired(self: *const StartupMemory) void {
        if (self.live_allocations != 0) fail("BLE allocations still in use after stop");
    }

    pub fn deinit(self: *StartupMemory) void {
        self.verify_retired();
        while (self.blocks) |entry| {
            self.blocks = entry.next;
            entry.release(self.backing, @returnAddress());
        }
        self.* = .{};
    }

    const startup_vtable: Allocator.VTable linksection(".dram1.ble_startup") = .{
        .alloc = alloc,
        .resize = no_resize,
        .remap = no_remap,
        .free = free,
    };

    // The RAM hooks can reach the controller's initial state. The standard
    // failing allocator's unreachable slots can resolve to flash in ReleaseSmall.
    const unbacked_vtable: Allocator.VTable linksection(".dram1.ble_startup") = .{
        .alloc = no_alloc,
        .resize = no_resize,
        .remap = no_remap,
        .free = unbacked_free,
    };

    fn no_alloc(_: *anyopaque, _: usize, _: Alignment, _: usize) linksection(".ram_text") ?[*]u8 {
        return null;
    }

    fn unbacked_free(_: *anyopaque, _: []u8, _: Alignment, _: usize) linksection(".ram_text") void {
        fail("BLE startup free without backing allocator");
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, caller: usize) linksection(".ram_text") ?[*]u8 {
        const self: *StartupMemory = @ptrCast(@alignCast(ctx));
        const cs = if (builtin.is_test) {} else @import("microzig").interrupt.enter_critical_section();
        defer if (!builtin.is_test) cs.leave();

        if (self.phase != .running) {
            var block = self.blocks;
            while (block) |entry| : (block = entry.next) {
                if (!entry.in_use and entry.len == len and entry.alignment == alignment) {
                    entry.in_use = true;
                    self.live_allocations += 1;
                    return entry.payload();
                }
            }
            if (self.phase == .replay) fail("BLE startup allocation does not match reserved blocks");
        }
        const size = std.math.add(usize, Block.payload_offset(alignment), len) catch return null;
        const raw = self.backing.rawAlloc(size, alignment.max(.of(Block)), caller) orelse return null;
        const block: *Block = @ptrCast(@alignCast(raw));
        const reserved = self.phase == .record;
        block.* = .{
            .next = if (reserved) self.blocks else null,
            .len = len,
            .alignment = alignment,
            .reserved = reserved,
            .in_use = true,
        };
        if (reserved) self.blocks = block;
        self.live_allocations += 1;
        return block.payload();
    }

    fn no_resize(_: *anyopaque, _: []u8, _: Alignment, _: usize, _: usize) linksection(".ram_text") bool {
        return false;
    }

    fn no_remap(_: *anyopaque, _: []u8, _: Alignment, _: usize, _: usize) linksection(".ram_text") ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, caller: usize) linksection(".ram_text") void {
        const self: *StartupMemory = @ptrCast(@alignCast(ctx));
        const block: *Block = @ptrFromInt(@intFromPtr(memory.ptr) - Block.payload_offset(alignment));
        const cs = if (builtin.is_test) {} else @import("microzig").interrupt.enter_critical_section();
        defer if (!builtin.is_test) cs.leave();
        if (block.reserved) {
            if (!block.in_use) fail("BLE startup allocation freed twice");
            block.in_use = false;
        } else block.release(self.backing, caller);
        self.live_allocations -= 1;
    }
};

inline fn fail(comptime message: [:0]const u8) noreturn {
    if (builtin.is_test) @panic(message);
    @import("../coex_fatal.zig").panic(message);
}

test "BLE restart allocation uses retired startup blocks with an exhausted heap" {
    var heap: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var memory: StartupMemory = .{ .backing = heap.allocator() };
    defer memory.deinit();
    const gpa = memory.allocator();

    // One temporary controller block and two simultaneously live MSYS blocks.
    const tmp = try gpa.alloc(u32, 3);
    const first = try gpa.alloc(u32, 32);
    const second = try gpa.alloc(u32, 32);
    const task = try gpa.alignedAlloc(u8, .@"16", 256);
    gpa.free(tmp);
    memory.publish();
    const runtime = try gpa.alloc(u32, 64);
    gpa.free(runtime);
    gpa.free(first);
    gpa.free(second);
    gpa.free(task);
    heap.fail_index = heap.alloc_index;

    memory.replay();
    const replay_first = try gpa.alloc(u32, 32);
    const replay_tmp = try gpa.alloc(u32, 3);
    const replay_second = try gpa.alloc(u32, 32);
    const replay_task = try gpa.alignedAlloc(u8, .@"16", 256);
    try std.testing.expect(replay_first.ptr != replay_second.ptr);
    try std.testing.expect(replay_tmp.ptr == tmp.ptr);
    try std.testing.expect(replay_task.ptr == task.ptr);
    try std.testing.expect(!heap.has_induced_failure);
    try std.testing.expectError(error.OutOfMemory, heap.allocator().alloc(u32, 32));
    gpa.free(replay_tmp);
    gpa.free(replay_first);
    gpa.free(replay_second);
    gpa.free(replay_task);
}
