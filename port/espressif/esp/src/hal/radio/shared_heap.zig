//! The one allocator route of a coexistence image: a pointer to the
//! application's `SharedHeap`, written once by `radio.attach_shared_heap`.
//!
//! The blobs call `malloc(size_t)` and `free(void *)` by symbol, and the
//! adapter table's `void *(*_malloc)(size_t size)` and `void (*_free)(void *p)`
//! (esp-wifi-sys `c/include/esp_private/wifi_os_adapter.h:73-74`) carry no
//! context argument, so the OSI callbacks in `osi.zig` cannot be handed an
//! allocator. They read this pointer through `osi.callback_allocator()`, as
//! does the Zig code that frees what the blobs allocated (the PP task, the
//! eloop reservation, the radio timer worker and its nodes). Port code
//! reaches it through this file, which `hal.radio` does not export.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tlsf = @import("tlsf.zig");
const Tlsf = tlsf.Tlsf;
const host_test = @import("callback_context.zig").host_test;

/// A TLSF heap (`tlsf.zig`): constant time per allocation and free under its
/// interrupt guard, because the BLE link-layer IRQ allocates through it.
pub const SharedHeap = struct {
    heap: Tlsf,

    /// The largest buffer `init` accepts.
    pub const max_buffer_len = tlsf.max_buffer_len;

    /// A heap over `buffer`. A buffer longer than `max_buffer_len` (256 KiB)
    /// returns `error.BufferTooLarge`; one too short for a single block
    /// returns `error.BufferTooSmall`.
    pub fn init(buffer: []u8) tlsf.Error!SharedHeap {
        return .{ .heap = try .init(buffer) };
    }
};

// Null until the attach; never changed after it.
var attached: std.atomic.Value(?*SharedHeap) = .init(null);

// Host tests only (`TestRoute`): an allocator that takes the route's place.
var test_override: if (host_test) ?Allocator else void = if (host_test) null else {};

/// The BLE RAM hooks use this directly to avoid the failing allocator.
pub fn route() ?Allocator {
    if (host_test) if (test_override) |test_allocator| return test_allocator;
    const heap = attached.load(.acquire) orelse return null;
    return heap.heap.allocator();
}

/// The caller holds the radio init lock.
pub fn attach(heap: *SharedHeap) error{SharedHeapAlreadyAttached}!void {
    if (attached.load(.acquire) != null) return error.SharedHeapAlreadyAttached;
    attached.store(heap, .release);
}

/// The attached heap's allocator, for radio init.
pub fn allocator() error{SharedHeapNotAttached}!Allocator {
    return route() orelse error.SharedHeapNotAttached;
}

/// The allocator `osi.callback_allocator()` returns: the attached heap's, or
/// `Allocator.failing` before the attach, so a callback cannot reach
/// storage nobody owns.
pub fn callback_allocator() Allocator {
    return route() orelse .failing;
}

/// Host tests: point the attached heap at `heap` (null detaches it) and
/// return the previous heap for the test to restore. An installed
/// `TestRoute` takes precedence over the attached heap, so while one is
/// installed the swap does not change where allocations go.
pub fn swap_for_test(heap: ?*SharedHeap) ?*SharedHeap {
    comptime std.debug.assert(host_test);
    return attached.swap(heap, .acq_rel);
}

/// Host tests: the heap the route points at.
pub fn attached_for_test() ?*SharedHeap {
    comptime std.debug.assert(host_test);
    return attached.load(.acquire);
}

/// Host tests: route every allocation that reads this route (radio init and
/// the callbacks) to the allocator `install` is given, until `restore`. The
/// route records exhaustion as the single-radio callback allocator does: an
/// allocator that does not record is wrapped in `heap_record.Recording`.
/// The route points into this value, so it stays in place while installed.
pub const TestRoute = struct {
    previous: ?Allocator = null,
    wrapped: Allocator = undefined,

    pub fn install(self: *TestRoute, test_allocator: Allocator) void {
        comptime std.debug.assert(host_test);
        self.previous = test_override;
        self.reroute(test_allocator);
    }

    /// Install `heap_allocator` as the attached heap's own allocator, which
    /// records itself and is never wrapped: for a test that stands in a
    /// fake vtable for the shared heap, such as the BLE residency check.
    pub fn install_as_heap(self: *TestRoute, heap_allocator: Allocator) void {
        comptime std.debug.assert(host_test);
        self.previous = test_override;
        test_override = heap_allocator;
    }

    /// Route to another allocator without restoring in between.
    pub fn reroute(self: *TestRoute, test_allocator: Allocator) void {
        self.wrapped = test_allocator;
        test_override = @import("heap_record.zig").over(&self.wrapped);
    }

    pub fn restore(self: *TestRoute) void {
        test_override = self.previous;
    }
};
