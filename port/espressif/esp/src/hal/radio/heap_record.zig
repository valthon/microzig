//! The image's one radio heap exhaustion record and the recording allocator
//! (docs/design/esp-radio.md, "Exhaustion record"). The record writers, the
//! shared heap (`tlsf.zig:Tlsf.do_alloc`) and `Recording`, write it on a
//! failed allocation; a successful allocation closes the failure episode.
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const callbacks = @import("callback_context.zig");
const fatal = @import("fatal.zig");

// The record helpers run inside RAM functions. Their calls to plain functions
// are forced inline, so no build mode leaves a call to flash in that code, and
// the code that RAM functions reach turns runtime safety off: a failed check
// would call the flash-resident panic handler.
inline fn in_isr() bool {
    return @call(.always_inline, callbacks.in_isr, .{});
}

inline fn current_task() @TypeOf(callbacks.current_task()) {
    return @call(.always_inline, callbacks.current_task, .{});
}

// The mask is `microzig.interrupt`'s critical section, written out here:
// core's is a plain function over the CPU's plain `globally_enabled` and
// `fence`, which a Debug image calls in flash. Clearing MIE in one `csrrci`
// also reads its previous state.
const Masked = if (builtin.is_test)
    @TypeOf(microzig.interrupt.enter_critical_section())
else
    struct { enable_on_leave: bool };

inline fn cs_enter() Masked {
    if (builtin.is_test) return microzig.interrupt.enter_critical_section();
    const mstatus = asm volatile ("csrrci %[old], mstatus, 8"
        : [old] "=r" (-> u32),
        :
        : .{ .memory = true });
    asm volatile ("fence" ::: .{ .memory = true });
    return .{ .enable_on_leave = mstatus & 8 != 0 };
}

inline fn cs_leave(cs: Masked) void {
    if (builtin.is_test) return cs.leave();
    if (cs.enable_on_leave) {
        asm volatile ("fence" ::: .{ .memory = true });
        asm volatile ("csrsi mstatus, 8" ::: .{ .memory = true });
    }
}

/// `hal.radio.fail_stop_on_allocation_failure`.
pub const fail_stop = @import("../rtos.zig").radio_fail_stop;
/// The mark `begin_reported` saves; nothing without the option.
pub const ReportedMark = if (fail_stop) bool else void;
const root = @import("root");
const Task = @import("../rtos.zig").Task;

/// The blob slot a bench image fails once (docs/design/esp-radio.md,
/// "Test plan"): the root's `esp_radio_heap_fault`.
pub const FaultSite = enum { timer_setfn, npl_eventq_init, blob_malloc };
/// A bench root names a fault site. In host tests the radio-probes runner
/// declares `esp_radio_heap_fault_host` and a test picks the site at run time
/// in `test_fault_site`.
pub const fault_bench = @hasDecl(root, "esp_radio_heap_fault") or
    (builtin.is_test and @hasDecl(root, "esp_radio_heap_fault_host"));
/// Host tests: the site the bench fault fails.
pub var test_fault_site: ?FaultSite = null;
const Fault = struct {
    /// The task whose next allocation through a record writer fails.
    armed: ?*Task = null,
    fired: bool = false,
    /// The name of the task the fault fired on, copied when it fires so the
    /// fail-stop can print it from RAM.
    task_name: [16]u8 = undefined,
    task_name_len: u8 = 0,
};
var fault: if (fault_bench) Fault else void = if (fault_bench) .{} else {};

comptime {
    if (@hasDecl(root, "esp_radio_heap_fault")) {
        const site: FaultSite = root.esp_radio_heap_fault;
        if (site == .blob_malloc and !fail_stop)
            @compileError("the blob_malloc bench fault needs hal.radio.fail_stop_on_allocation_failure");
    }
}

// The unguarded reads below are single aligned loads, atomic on these
// single-core chips. They are volatile rather than `@atomicLoad`, which the
// C3 (no A extension) lowers to a libatomic call in flash.

/// The record as `heap_exhaustion()` returns it.
pub const Snapshot = extern struct {
    /// Failed allocations through a record writer; saturates.
    count: u32 = 0,
    /// Incremented by every failure; wraps. Only for the episode close.
    sequence: u32 = 0,
    /// The last failed request's size in bytes.
    last_size: usize = 0,
    /// The `ret_addr` the allocator received for the last failed request.
    last_return_address: usize = 0,
    episode_open: bool = false,
    episode_logged: bool = false,
};

/// Written under the interrupt mask: the shared heap's guard, or the
/// recording allocator's own. Exported so a debugger can read it by name.
var record: Snapshot = .{};

comptime {
    @export(&record, .{ .name = "esp_radio_heap_record" });
}

/// A failure through a record writer. The caller holds the interrupt mask.
pub inline fn write_failure_locked(len: usize, ret_addr: usize) void {
    @setRuntimeSafety(false);
    if (record.count != std.math.maxInt(u32)) record.count += 1;
    record.sequence +%= 1;
    record.last_size = len;
    record.last_return_address = ret_addr;
    if (!record.episode_open) {
        record.episode_open = true;
        record.episode_logged = false;
    }
}

/// The sequence number a success compares against; read before allocating.
pub inline fn sequence_snapshot() u32 {
    return @as(*const volatile u32, &record.sequence).*;
}

/// A success closes the episode when no failure was counted after its
/// snapshot. The caller holds the interrupt mask.
pub inline fn close_episode_locked(before: u32) void {
    if (record.episode_open and record.sequence == before) record.episode_open = false;
}

/// `close_episode_locked` for a writer that holds no mask: the guard is taken
/// only when an episode is open.
inline fn close_episode(before: u32) void {
    if (!@as(*const volatile bool, &record.episode_open).*) return;
    const cs = cs_enter();
    defer cs_leave(cs);
    close_episode_locked(before);
}

inline fn write_failure(len: usize, ret_addr: usize) void {
    const cs = cs_enter();
    defer cs_leave(cs);
    write_failure_locked(len, ret_addr);
}

/// A task-context failure path claims the episode's one log line. An ISR
/// never claims; the next task-context claim logs for it.
pub fn claim_log() bool {
    if (in_isr()) return false;
    const cs = cs_enter();
    defer cs_leave(cs);
    if (record.count == 0 or record.episode_logged) return false;
    record.episode_logged = true;
    return true;
}

/// The record, from task or ISR context. In RAM: `hal.radio.heap_exhaustion`
/// reads it, and an application may call that with the flash cache off.
pub fn snapshot() linksection(".ram_text") Snapshot {
    @setRuntimeSafety(false);
    const cs = cs_enter();
    defer cs_leave(cs);
    return record;
}

/// The record for a reader that already masks interrupts: the fail-stop.
pub inline fn snapshot_masked() Snapshot {
    return record;
}

inline fn fault_selected(comptime site: FaultSite) bool {
    const selected: ?FaultSite = if (@hasDecl(root, "esp_radio_heap_fault")) root.esp_radio_heap_fault else test_fault_site;
    return if (selected) |chosen| chosen == site else false;
}

/// Called immediately before an injectable site's allocation. When `site`
/// is the bench root's and the fault has not fired, arms the fault with the
/// current task. A `blob_malloc` site arms only outside a reported blob
/// call. Empty without a bench root.
pub inline fn fault_site(comptime site: FaultSite) void {
    if (comptime !fault_bench or (site == .blob_malloc and !fail_stop)) return;
    if (!fault_selected(site) or in_isr()) return;
    const task = current_task();
    if (comptime site == .blob_malloc) {
        if (task.reports_allocation_failure) return;
    }
    const cs = cs_enter();
    defer cs_leave(cs);
    if (!fault.fired and fault.armed == null) fault.armed = task;
}

/// Called after the site's allocation returns, so an armed fault never
/// outlives its site.
pub inline fn fault_site_done(comptime site: FaultSite) void {
    if (comptime !fault_bench or (site == .blob_malloc and !fail_stop)) return;
    if (!fault_selected(site) or in_isr()) return;
    const task = current_task();
    const cs = cs_enter();
    defer cs_leave(cs);
    if (fault.armed) |armed| {
        if (armed == task) fault.armed = null;
    }
}

/// The record writers' first check. On a call from the arming task outside
/// an ISR it disarms the fault, sets the root's `esp_coex_fault_reached` and
/// returns true; the writer then takes its failure path without touching the
/// heap. Comptime-false without a bench root.
pub inline fn fault_fires() bool {
    if (comptime !fault_bench) return false;
    @setRuntimeSafety(false);
    if (in_isr()) return false;
    const task = current_task();
    const cs = cs_enter();
    defer cs_leave(cs);
    const armed = fault.armed orelse return false;
    if (armed != task) return false;
    fault.armed = null;
    fault.fired = true;
    if (task.name) |name| {
        const len = @min(name.len, fault.task_name.len);
        for (0..len) |index| fault.task_name[index] = name[index];
        fault.task_name_len = @intCast(len);
    }
    root.esp_coex_fault_reached = true;
    return true;
}

/// A bench root's verdict suffix, `; heap fault <site> fired in task
/// <name>` or `; heap fault <site> not fired`, written from RAM with the
/// interrupts masked. Empty without a bench root.
pub inline fn write_fault_landing(sink: anytype) void {
    if (comptime !@hasDecl(root, "esp_radio_heap_fault")) return;
    @setRuntimeSafety(false);
    const Text = struct {
        const site linksection(".dram1.radio_fatal") = ("; heap fault " ++ @tagName(@as(FaultSite, root.esp_radio_heap_fault))).*;
        const fired linksection(".dram1.radio_fatal") = " fired in task ".*;
        const not_fired linksection(".dram1.radio_fatal") = " not fired".*;
    };
    write_text(sink, &Text.site);
    if (!fault.fired) return write_text(sink, &Text.not_fired);
    write_text(sink, &Text.fired);
    write_text(sink, fault.task_name[0..fault.task_name_len]);
}

/// The address of `tlsf.zig:Tlsf.vtable`, which `Tlsf.allocator` stores, so an
/// image that never builds a TLSF heap does not link one for `records`.
/// Before any heap is built no allocator can carry that vtable.
pub var tlsf_vtable: ?*const Allocator.VTable = null;

/// True when `a` writes the record itself, so it is used unwrapped and a
/// failure is counted once.
pub inline fn records(a: Allocator) bool {
    return a.vtable == &Recording.vtable or a.vtable == @as(*const volatile ?*const Allocator.VTable, &tlsf_vtable).*;
}

/// Forwards to the allocator `backing` points at and writes the record when
/// it fails. Resize and remap refusals are not exhaustion and are not
/// counted. Its code and vtable are in RAM: the BLE hooks and NPL callbacks
/// reach it from RAM code.
pub const Recording = struct {
    backing: *const Allocator,

    /// `backing` must not already record (`records`); the callers that
    /// build one check it.
    pub inline fn allocator(self: Recording) Allocator {
        return .{ .ptr = @constCast(self.backing), .vtable = &vtable };
    }

    pub const vtable: Allocator.VTable linksection(".dram1.radio_heap_record") = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) linksection(".ram_text") ?[*]u8 {
        @setRuntimeSafety(false);
        const backing: *const Allocator = @ptrCast(@alignCast(ctx));
        if (fault_fires()) {
            write_failure(len, ret_addr);
            return null;
        }
        const before = sequence_snapshot();
        const result = backing.rawAlloc(len, alignment, ret_addr) orelse {
            write_failure(len, ret_addr);
            return null;
        };
        close_episode(before);
        return result;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) linksection(".ram_text") bool {
        @setRuntimeSafety(false);
        const backing: *const Allocator = @ptrCast(@alignCast(ctx));
        return backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) linksection(".ram_text") ?[*]u8 {
        @setRuntimeSafety(false);
        const backing: *const Allocator = @ptrCast(@alignCast(ctx));
        return backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) linksection(".ram_text") void {
        @setRuntimeSafety(false);
        const backing: *const Allocator = @ptrCast(@alignCast(ctx));
        backing.rawFree(memory, alignment, ret_addr);
    }
};

/// The allocator a recording route hands out over `backing`: `backing`
/// itself when it already records, otherwise a `Recording` over it.
pub inline fn over(backing: *const Allocator) Allocator {
    if (records(backing.*)) return backing.*;
    return (Recording{ .backing = backing }).allocator();
}

/// Marks the current task as inside a blob call whose allocation failure
/// the HAL returns as a Zig error, and returns the previous mark for
/// `end_reported`. Task context only.
pub inline fn begin_reported() ReportedMark {
    if (comptime !fail_stop) return {};
    const task = current_task();
    const saved = task.reports_allocation_failure;
    task.reports_allocation_failure = true;
    return saved;
}

/// Restores the mark `begin_reported` returned, so an inner reported call
/// leaves an outer one marked.
pub inline fn end_reported(saved: ReportedMark) void {
    if (comptime !fail_stop) return;
    current_task().reports_allocation_failure = saved;
}

/// A blob-facing slot's failure path, after the record writer has written
/// the record. With the option it stops unless the current task is inside a
/// reported blob call; an ISR is never inside one. Without it, nothing.
pub inline fn slot_failed() void {
    if (comptime fail_stop) slot_failed_stop();
}

fn slot_failed_stop() linksection(".ram_text") void {
    @setRuntimeSafety(false);
    if (!in_isr() and current_task().reports_allocation_failure) return;
    fatal.stop(fatal.heap_exhausted);
}

/// Writes the exhaustion line, `radio heap exhaustion: count <n>, last size
/// <n>, last return address 0x<hex>`, one byte at a time to `sink.write`,
/// with its text in RAM and without `std.fmt`, so the fail-stop can print it
/// with the flash cache off. Runtime safety is off for the same reason: a
/// failed check would call the flash-resident panic handler.
pub inline fn write_line(snap: Snapshot, sink: anytype) void {
    @setRuntimeSafety(false);
    write_text(sink, &line_text.count);
    write_decimal(sink, snap.count);
    write_text(sink, &line_text.size);
    write_decimal(sink, snap.last_size);
    write_text(sink, &line_text.address);
    var shift: usize = @bitSizeOf(usize);
    while (shift != 0) {
        shift -= 4;
        const digit: u8 = @truncate((snap.last_return_address >> @intCast(shift)) & 0xf);
        sink.write(if (digit < 10) '0' + digit else 'a' - 10 + digit);
    }
}

const line_text = struct {
    const count linksection(".dram1.radio_fatal") = "radio heap exhaustion: count ".*;
    const size linksection(".dram1.radio_fatal") = ", last size ".*;
    const address linksection(".dram1.radio_fatal") = ", last return address 0x".*;
};

inline fn write_text(sink: anytype, text: []const u8) void {
    @setRuntimeSafety(false);
    for (text) |byte| sink.write(byte);
}

inline fn write_decimal(sink: anytype, value: usize) void {
    @setRuntimeSafety(false);
    var digits: [20]u8 = undefined;
    var len: usize = 0;
    var rest = value;
    while (true) {
        digits[len] = '0' + @as(u8, @intCast(rest % 10));
        len += 1;
        rest /= 10;
        if (rest == 0) break;
    }
    while (len != 0) {
        len -= 1;
        sink.write(digits[len]);
    }
}

/// Host tests: clear the record before reading it.
pub fn reset_for_test() void {
    comptime std.debug.assert(builtin.is_test);
    record = .{};
    if (fail_stop) callbacks.current_task().reports_allocation_failure = false;
    if (fault_bench) fault = .{};
}

/// Host tests: this call's return address. Two calls bracket a call site
/// in a debug build, which emits the calls in source order.
pub noinline fn here() usize {
    comptime std.debug.assert(builtin.is_test);
    return @returnAddress();
}

/// Host tests: the last failure was recorded with a return address between
/// two `here()` calls, the call site of the slot under test.
pub fn expect_failure_between(count: u32, last_size: ?usize, before: usize, after: usize) !void {
    comptime std.debug.assert(builtin.is_test);
    const snap = snapshot();
    try std.testing.expectEqual(count, snap.count);
    if (last_size) |size| try std.testing.expectEqual(size, snap.last_size);
    try std.testing.expect(snap.last_return_address > before and snap.last_return_address < after);
}

const testing = std.testing;

test "the fail-stop mark is a Task field only with the option" {
    const rtos = @import("../rtos.zig");
    const Mark = @FieldType(rtos.Task, "reports_allocation_failure");
    try testing.expectEqual(fail_stop, Mark == bool);
    try testing.expectEqual(@as(usize, if (fail_stop) 1 else 0), @sizeOf(Mark));
    try testing.expectEqual(ReportedMark, Mark);
}

test "the fail-stop mark nests: a failure after an inner reported call returns does not stop" {
    if (!fail_stop) return error.SkipZigTest;
    const blob_osi = @import("blob_osi.zig");
    reset_for_test();
    var route: blob_osi.TestCallbackRoute = .{};
    route.install(.failing);
    defer route.restore();
    const outer = begin_reported();
    {
        const inner = begin_reported();
        defer end_reported(inner);
        try testing.expectEqual(null, blob_osi.malloc(8));
    }
    try testing.expect(callbacks.current_task().reports_allocation_failure);
    try testing.expectEqual(null, blob_osi.malloc(8));
    end_reported(outer);
    try testing.expect(!callbacks.current_task().reports_allocation_failure);
    try testing.expectEqual(2, snapshot().count);
}

const LineBuffer = struct {
    bytes: [128]u8 = undefined,
    len: usize = 0,

    fn write(self: *LineBuffer, byte: u8) void {
        self.bytes[self.len] = byte;
        self.len += 1;
    }

    fn line(self: *const LineBuffer) []const u8 {
        return self.bytes[0..self.len];
    }
};

test "the exhaustion line's RAM formatter writes known values" {
    var buffer: LineBuffer = .{};
    write_line(.{ .count = 3, .last_size = 128, .last_return_address = 0x4200abcd }, &buffer);
    const all_zeros = "0000000000000000";
    const zeros = all_zeros[0 .. @sizeOf(usize) * 2 - 8];
    try testing.expectEqualStrings("radio heap exhaustion: count 3, last size 128, last return address 0x" ++ zeros ++ "4200abcd", buffer.line());
    buffer = .{};
    write_line(.{ .count = std.math.maxInt(u32), .last_size = 0, .last_return_address = 0 }, &buffer);
    try testing.expectEqualStrings("radio heap exhaustion: count 4294967295, last size 0, last return address 0x" ++ all_zeros[0 .. @sizeOf(usize) * 2], buffer.line());
}

const Failing = struct {
    var fail = true;
    var backing: Allocator = undefined;

    fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        if (fail) return null;
        return testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(_: *anyopaque, _: []u8, _: Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn free(_: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        testing.allocator.rawFree(memory, alignment, ret_addr);
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = Allocator.noRemap, .free = free };
    const allocator: Allocator = .{ .ptr = undefined, .vtable = &vtable };
};

test "a recording allocator counts a failure with its size and return address" {
    reset_for_test();
    const backing = Failing.allocator;
    const recording = over(&backing);
    Failing.fail = true;
    try testing.expectEqual(null, recording.rawAlloc(24, .@"8", 0x1234));
    const snap = snapshot();
    try testing.expectEqual(1, snap.count);
    try testing.expectEqual(24, snap.last_size);
    try testing.expectEqual(0x1234, snap.last_return_address);
    try testing.expect(snap.episode_open and !snap.episode_logged);
}

test "a resize refusal is not counted" {
    reset_for_test();
    const backing = Failing.allocator;
    const recording = over(&backing);
    Failing.fail = false;
    const memory = recording.rawAlloc(16, .@"8", 0) orelse return error.TestUnexpectedResult;
    defer recording.rawFree(memory[0..16], .@"8", 0);
    try testing.expect(!recording.rawResize(memory[0..16], .@"8", 64, 0));
    try testing.expectEqual(null, recording.rawRemap(memory[0..16], .@"8", 64, 0));
    try testing.expectEqual(0, snapshot().count);
}

test "the record count saturates while the sequence number wraps" {
    reset_for_test();
    record.count = std.math.maxInt(u32) - 1;
    record.sequence = std.math.maxInt(u32);
    write_failure(8, 1);
    try testing.expectEqual(std.math.maxInt(u32), snapshot().count);
    try testing.expectEqual(0, snapshot().sequence);
    write_failure(8, 2);
    try testing.expectEqual(std.math.maxInt(u32), snapshot().count);
    try testing.expectEqual(1, snapshot().sequence);
    try testing.expectEqual(2, snapshot().last_return_address);
}

test "an episode logs once and a success closes it" {
    reset_for_test();
    const backing = Failing.allocator;
    const recording = over(&backing);
    Failing.fail = true;
    _ = recording.rawAlloc(8, .@"8", 0);
    try testing.expect(claim_log());
    _ = recording.rawAlloc(8, .@"8", 0);
    try testing.expect(!claim_log());
    Failing.fail = false;
    const memory = recording.rawAlloc(8, .@"8", 0) orelse return error.TestUnexpectedResult;
    recording.rawFree(memory[0..8], .@"8", 0);
    try testing.expect(!snapshot().episode_open);
    Failing.fail = true;
    _ = recording.rawAlloc(8, .@"8", 0);
    try testing.expect(snapshot().episode_open);
    try testing.expect(claim_log());
    try testing.expectEqual(3, snapshot().count);
}

test "a failure counted after a success's snapshot leaves the episode open" {
    reset_for_test();
    write_failure(8, 0);
    const before = sequence_snapshot();
    // An ISR or another task fails between the snapshot and the close.
    write_failure(16, 0);
    close_episode(before);
    try testing.expect(snapshot().episode_open);
    // With the count saturated the sequence number still tells them apart.
    record.count = std.math.maxInt(u32);
    const saturated = sequence_snapshot();
    write_failure(16, 0);
    close_episode(saturated);
    try testing.expect(snapshot().episode_open);
    close_episode(sequence_snapshot());
    try testing.expect(!snapshot().episode_open);
}

test "a success between a task failure's record write and its claim does not drop the log" {
    reset_for_test();
    write_failure(8, 0);
    close_episode(sequence_snapshot());
    try testing.expect(!snapshot().episode_open);
    try testing.expect(claim_log());
    try testing.expect(!claim_log());
}

test "an ISR failure does not claim the log" {
    if (!callbacks.host_test) return error.SkipZigTest;
    reset_for_test();
    microzig.radio_test.in_isr = true;
    defer microzig.radio_test.in_isr = false;
    write_failure(8, 0);
    try testing.expect(!claim_log());
    microzig.radio_test.in_isr = false;
    try testing.expect(claim_log());
}

test "a recording allocator over one that records returns it unwrapped and counts once" {
    reset_for_test();
    const backing = Failing.allocator;
    const first = over(&backing);
    const second = over(&first);
    try testing.expectEqual(first.vtable, second.vtable);
    try testing.expectEqual(first.ptr, second.ptr);
    Failing.fail = true;
    try testing.expectEqual(null, second.rawAlloc(8, .@"8", 0));
    try testing.expectEqual(1, snapshot().count);

    var buffer: [256]u8 align(8) = undefined;
    var heap: @import("tlsf.zig").Tlsf = try .init(&buffer);
    const shared = heap.allocator();
    const over_shared = over(&shared);
    try testing.expectEqual(shared.vtable, over_shared.vtable);
}

test "the shared heap writes the record when it is exhausted" {
    reset_for_test();
    var buffer: [128]u8 align(8) = undefined;
    var heap: @import("tlsf.zig").Tlsf = try .init(&buffer);
    const shared = heap.allocator();
    try testing.expectEqual(null, shared.rawAlloc(512, .@"8", 0x5678));
    var snap = snapshot();
    try testing.expectEqual(1, snap.count);
    try testing.expectEqual(512, snap.last_size);
    try testing.expectEqual(0x5678, snap.last_return_address);
    try testing.expect(snap.episode_open);
    const memory = shared.rawAlloc(8, .@"8", 0) orelse return error.TestUnexpectedResult;
    shared.rawFree(memory[0..8], .@"8", 0);
    snap = snapshot();
    try testing.expect(!snap.episode_open);
    try testing.expectEqual(1, snap.count);
}

test "the bench fault fails only the arming task's allocation, once" {
    if (comptime !fault_bench) return error.SkipZigTest;
    const rtos = @import("../rtos.zig");
    reset_for_test();
    root.esp_coex_fault_reached = false;
    var task: Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    var other: Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    callbacks.host_current = &task;
    defer callbacks.host_current = null;
    test_fault_site = .npl_eventq_init;
    defer test_fault_site = null;
    const backing = std.testing.allocator;
    const gpa = (Recording{ .backing = &backing }).allocator();

    // Another site does not arm.
    fault_site(.timer_setfn);
    gpa.free(try gpa.alloc(u8, 8));
    fault_site_done(.timer_setfn);

    fault_site(.npl_eventq_init);
    {
        const isr = rtos.TestScheduler.enter_isr();
        defer isr.leave();
        gpa.free(try gpa.alloc(u8, 8));
    }
    callbacks.host_current = &other;
    gpa.free(try gpa.alloc(u8, 8));
    callbacks.host_current = &task;
    try std.testing.expect(!root.esp_coex_fault_reached);
    try std.testing.expectEqual(0, snapshot().count);
    try std.testing.expectError(error.OutOfMemory, gpa.alloc(u8, 24));
    fault_site_done(.npl_eventq_init);
    try std.testing.expect(root.esp_coex_fault_reached);
    try std.testing.expectEqual(1, snapshot().count);
    try std.testing.expectEqual(24, snapshot().last_size);

    // It has fired: the site does not arm again.
    fault_site(.npl_eventq_init);
    gpa.free(try gpa.alloc(u8, 8));
    fault_site_done(.npl_eventq_init);
    try std.testing.expectEqual(1, snapshot().count);
}

test "the bench fault site disarms after its allocation returns" {
    if (comptime !fault_bench) return error.SkipZigTest;
    reset_for_test();
    root.esp_coex_fault_reached = false;
    test_fault_site = .timer_setfn;
    defer test_fault_site = null;
    const backing = std.testing.allocator;
    const gpa = (Recording{ .backing = &backing }).allocator();
    fault_site(.timer_setfn);
    fault_site_done(.timer_setfn);
    gpa.free(try gpa.alloc(u8, 8));
    try std.testing.expect(!root.esp_coex_fault_reached);
    // A fault that never fired arms at the next pass through the site.
    fault_site(.timer_setfn);
    try std.testing.expectError(error.OutOfMemory, gpa.alloc(u8, 8));
    try std.testing.expect(root.esp_coex_fault_reached);
}

test "the shared heap consumes the armed bench fault without touching its pool" {
    if (comptime !fault_bench) return error.SkipZigTest;
    const Tlsf = @import("tlsf.zig").Tlsf;
    reset_for_test();
    root.esp_coex_fault_reached = false;
    test_fault_site = .timer_setfn;
    defer test_fault_site = null;
    var buffer: [2048]u8 align(16) = undefined;
    var heap: Tlsf = try .init(&buffer);
    const gpa = heap.allocator();
    const free_before = heap.free_bytes;
    fault_site(.timer_setfn);
    try std.testing.expectError(error.OutOfMemory, gpa.alloc(u8, 40));
    fault_site_done(.timer_setfn);
    try std.testing.expect(root.esp_coex_fault_reached);
    try std.testing.expectEqual(1, snapshot().count);
    try std.testing.expectEqual(40, snapshot().last_size);
    try std.testing.expectEqual(free_before, heap.free_bytes);
    gpa.free(try gpa.alloc(u8, 40));
}
