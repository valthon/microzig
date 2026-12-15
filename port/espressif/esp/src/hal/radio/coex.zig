//! C6 ABI from IDF v5.5.1 esp_coex/include/private/esp_coexist_adapter.h:16-52.
//! Declare the versioned interface here because esp-wifi-sys also ships older headers.
const fatal = @import("coex_fatal.zig");
const std = @import("std");
const microzig = @import("microzig");
const Cutoff = @import("ieee802154_coex.zig").Cutoff;
const timer = @import("timer.zig");
const abi = @import("coex_abi.zig");
const osi = @import("osi.zig");
const rtos = @import("../rtos.zig");
const pair = @import("ieee802154_coex.zig");
const pair_trace = @import("ieee802154_coex_trace.zig");
const analog = @import("../analog/esp32_c6.zig");
const lpcon = microzig.chip.peripherals.MODEM_LPCON;

const Handle = ?*anyopaque;
const Adapter = abi.Adapter;

pub const ble_status_funcs: @import("ble/abi.zig").CoexFuncs linksection(".dram1.ble_coex_funcs") = .{
    .set = osi.coex_schm_status_bit_set,
    .clear = osi.coex_schm_status_bit_clear,
};

pub extern fn coex_status_get(bitmap: u8) u32;
pub extern fn coex_schm_get_phase_by_idx(index: c_int) ?*anyopaque;
extern fn esp_coex_adapter_register(*Adapter) c_int;
extern fn coex_pre_init() c_int;
extern fn coex_enable() c_int;
extern fn coex_disable() void;

pub const SemaphoreSlots = SemaphoreCallbacks(rtos, microzig.interrupt.enter_critical_section, osi.semphr_take);

const storage_callbacks = .{
    .semphr_create = create_semaphore,
    .semphr_delete = keep_semaphore,
    .malloc_internal = alloc_rom_funcs,
    .free = free_rom_funcs,
};

// esp_coex_adapter_register+0x5e saves this address in g_coa_funcs_p.
var adapter: Adapter = .{
    .task_yield_from_isr = osi.task_yield_from_isr,
    .semphr_create = storage_callbacks.semphr_create,
    .semphr_delete = storage_callbacks.semphr_delete,
    .semphr_take_from_isr = if (pair_selected) PairSemaphoreSlots.take_from_isr else SemaphoreSlots.take_from_isr,
    .semphr_give_from_isr = if (pair_selected) PairSemaphoreSlots.give_from_isr else SemaphoreSlots.give_from_isr,
    .semphr_take = if (pair_selected) PairSemaphoreSlots.take else SemaphoreSlots.take,
    .semphr_give = if (pair_selected) PairSemaphoreSlots.give else SemaphoreSlots.give,
    .is_in_isr = is_in_isr,
    .malloc_internal = storage_callbacks.malloc_internal,
    .free = storage_callbacks.free,
    .esp_timer_get_time = if (pair_selected) pair.time_us else osi.esp_timer_get_time,
    .env_is_chip = osi.env_is_chip,
    .timer_disarm = TimerSlots.disarm,
    .timer_done = TimerSlots.done,
    .timer_setfn = TimerSlots.setfn,
    .timer_arm_us = TimerSlots.arm_us,
    .debug_matrix_init = debug_matrix,
    .xtal_freq_get = osi.rtc_clk_xtal_freq_get,
};

// IDF v5.5.1 C6 libcoexist.a: coex_core_pre_init+0x26..0x2a stores the
// core semaphore at coex_env+0, coex_schm_init+0x24..0x2c the scheme
// semaphore at coex_schm_env+0x10. coex_core_deinit+0..2 just returns.
var semaphores: [2]rtos.Semaphore = undefined;
var semaphore_count: usize = 0;
var startup: abi.Startup(timer.Timer) = .{};

// coex_rom_osi_funcs_init+0x30..0x48 skips malloc if coexist_funcs is
// already set. Its only allocation is 14 RV32 function pointers, populated
// at +0x82..0x104 (ESP-IDF v6.1 C6 libcoexist.a; v5.5.1's had 13, without
// coex_schm_status_bitmap_get). The table survives final radio.deinit and
// arena release.
const RomFuncs = [14]u32;
var rom_funcs: RomFuncs = undefined;
var rom_funcs_in_use = false;

fn alloc_rom_funcs(size: usize) callconv(.c) Handle {
    if (size != @sizeOf(RomFuncs) or rom_funcs_in_use) return null;
    rom_funcs_in_use = true;
    return &rom_funcs;
}

fn free_rom_funcs(ptr: Handle) callconv(.c) void {
    // coex_rom_osi_funcs_deinit+0x18..0x1c frees then clears coexist_funcs.
    if (ptr == null) return;
    if (ptr != @as(Handle, &rom_funcs) or !rom_funcs_in_use) @panic("coex freed memory its adapter did not allocate");
    rom_funcs_in_use = false;
}

fn create_semaphore(max: u32, initial: u32) callconv(.c) Handle {
    if (semaphore_count == semaphores.len) return null;
    const slot = &semaphores[semaphore_count];
    slot.* = .init(initial, max);
    semaphore_count += 1;
    return slot;
}

fn keep_semaphore(_: Handle) callconv(.c) void {
    // On scheme init failure the core calls delete but retries using the saved
    // handle. Its boot-lifetime slot must remain initialized and exclusive.
}

/// Scheme timer slots require task context. In IDF v5.5.1 and v6.1.1 C6
/// libcoexist.a the only
/// slot loads are in coex_schm_change_phase (disarm +0x7e, arm +0xde), after
/// its call to coex_schm_lock at +0x14, which takes a task slot (+0x18);
/// coex_schm_deinit (done +0x10); and coex_schm_init (setfn +0x72), reached
/// only from coex_core_pre_init.
pub const TimerSlots = TimerCallbacks(rtos, struct {
    pub const disarm = if (pair_selected) pair_disarm else osi.timer_disarm;
    pub const done = if (pair_selected) pair_done else osi.timer_done;
    pub const arm_us = if (pair_selected) pair_arm else osi.timer_arm_us;

    // coex_schm_init+0x6a..0x7a passes the static key coex_schm_env+0x20
    // on every pre-init. Only timer_list holds the arena node, until timer.deinit.
    pub fn setfn(key: Handle, callback: Handle, arg: Handle) callconv(.c) void {
        if (pair_selected) {
            if (!enter_pair_timer()) return;
            defer pair_timer_mutex.unlock();
            timer.setfn_coex_reserved(&startup, @ptrCast(@alignCast(key)), @ptrCast(@alignCast(callback)), arg);
        } else timer.setfn_reserved(startup.take_timer(), @ptrCast(@alignCast(key)), @ptrCast(@alignCast(callback)), arg);
    }
});

fn pair_disarm(key: Handle) callconv(.c) void {
    if (!enter_pair_timer()) return;
    defer pair_timer_mutex.unlock();
    osi.timer_disarm(key);
}

fn pair_done(key: Handle) callconv(.c) void {
    if (!enter_pair_timer()) return;
    defer pair_timer_mutex.unlock();
    osi.timer_done(key);
}

fn pair_arm(key: Handle, us: u32, repeat: bool) callconv(.c) void {
    if (!enter_pair_timer()) return;
    defer pair_timer_mutex.unlock();
    osi.timer_arm_us(key, us, repeat);
}

pub fn TimerCallbacks(comptime Kernel: type, comptime Target: type) type {
    return struct {
        fn enter(comptime message: []const u8) void {
            if (Kernel.in_isr()) @panic(message);
        }

        pub fn disarm(key: Handle) callconv(.c) void {
            enter("coex timer_disarm requires task context");
            Target.disarm(key);
        }

        pub fn done(key: Handle) callconv(.c) void {
            enter("coex timer_done requires task context");
            Target.done(key);
        }

        pub fn setfn(key: Handle, callback: Handle, arg: Handle) callconv(.c) void {
            enter("coex timer_setfn requires task context");
            Target.setfn(key, callback, arg);
        }

        pub fn arm_us(key: Handle, us: u32, repeat: bool) callconv(.c) void {
            enter("coex timer_arm_us requires task context");
            Target.arm_us(key, us, repeat);
        }
    };
}

/// `gpa` backs the coex timer node, which stays on the radio timer list
/// until `timer.deinit`: the attached heap, as for every radio timer node.
pub fn init(gpa: std.mem.Allocator) !void {
    if (pair_selected) {
        comptime abi.verify_c6_headers(@import("esp-wifi-driver"));
        saved_clock = lpcon.COEX_LP_CLK_CONF.read();
        pair_clock_owned = true;
        if (!analog.arbiter_clock(true)) return error.CoexPreInitFailed;
        if (register_bench and fail_before_pre_init) {
            fail_before_pre_init = false;
            bench_pre_init_clock = @bitCast(saved_clock);
            return error.CoexPreInitFailed;
        }
        try startup.start(gpa, &adapter, esp_coex_adapter_register, pair_pre_init);
        return;
    }
    try startup.start(gpa, &adapter, esp_coex_adapter_register, coex_pre_init);
}

const root = @import("root");
const register_bench = @hasDecl(root, "esp_ieee802154_register_bench") and root.esp_ieee802154_register_bench;
pub var fail_before_pre_init = false;
pub var bench_pre_init_clock: ?u32 = null;

var saved_clock: @TypeOf(lpcon.COEX_LP_CLK_CONF.read()) = undefined;
var pair_clock_owned = false;
var pair_timer_mutex: rtos.Mutex = .{};
var pair_timer_submissions = false;
pub var test_pair_bad_readback = false;

fn lock_pair_timer() error{Timeout}!void {
    if (vendor_wait_cutoff()) |cutoff| return pair.lock_before(&pair_timer_mutex, cutoff);
    pair_timer_mutex.lock();
}

fn enter_pair_timer() bool {
    lock_pair_timer() catch @panic("shared radio adapter timer lock timed out");
    if (pair_timer_submissions) return true;
    pair_timer_mutex.unlock();
    return false;
}

fn pair_pre_init() c_int {
    {
        lock_pair_timer() catch @panic("shared radio pre-init timer lock timed out");
        defer pair_timer_mutex.unlock();
        pair_timer_submissions = true;
    }
    return checked_pre_init(PairStartupHardware{});
}

const PairStartupHardware = struct {
    fn gates(_: PairStartupHardware) u32 {
        return lpcon.CLK_CONF.raw;
    }

    fn pre_init(_: PairStartupHardware) c_int {
        return coex_pre_init();
    }

    fn repair_gate(_: PairStartupHardware) bool {
        return analog.arbiter_clock(true);
    }

    fn verify_ready(_: PairStartupHardware) bool {
        // The hardware pre-init selects XTAL / 50 for env_is_chip.
        return lpcon.COEX_LP_CLK_CONF.raw & 0xffff == 0x314 and pair.table_ready() and timers_inactive();
    }
};

fn checked_pre_init(hw: anytype) c_int {
    const other_gates = hw.gates() & 0xd;
    const rc = hw.pre_init();
    if (!hw.repair_gate() or hw.gates() & 0xd != other_gates) return -1;
    if (rc == 0 and !hw.verify_ready()) return -1;
    return rc;
}

/// Host tests only: time that passes after the timer worker is reclaimed.
pub var test_release_stall_ms: u32 = 0;

/// Inside a park the release runs to the park backstop and records time past
/// its 50 ms bound; outside one the 50 ms bound is fatal.
pub fn retire_pair(gpa: std.mem.Allocator, park_backstop: ?Cutoff) void {
    const start = pair.release_now();
    const deadline: pair.ReleaseDeadline = .after(start, park_backstop);
    defer pair.record_release_lateness(start, deadline);
    pair.require_release_time(deadline);
    timer.join_for_pair_retirement(deadline);
    pair.lock_for_release(&pair_timer_mutex, deadline, "common release adapter timer lock timed out");
    const ran_pre_init = pair_timer_submissions;
    pair_timer_submissions = false;
    pair_timer_mutex.unlock();
    timer.reclaim_retired_pair(gpa, deadline);
    if (@import("callback_context.zig").host_test) {
        if (test_release_stall_ms != 0) rtos.TestScheduler.advance((@as(u52, test_release_stall_ms) * rtos.Duration.tick_hz + 999) / 1000);
        verify_saved_clock(0, @intFromBool(test_pair_bad_readback));
    } else if (pair_clock_owned) {
        verify_pair_retirement(ran_pre_init, deadline);
        return;
    }
    pair.require_release_time(deadline);
}

fn verify_pair_retirement(ran_pre_init: bool, deadline: pair.ReleaseDeadline) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    pair.require_release_time(deadline);
    if (lpcon.CLK_CONF.read().CLK_COEX_EN == 0) fatal.panic("common release arbiter gate readback failed");
    if (ran_pre_init and !stop_owned_timers()) fatal.panic("common release hardware timer retirement failed");
    const before = if (pair_trace.enabled) lpcon.COEX_LP_CLK_CONF.raw else 0;
    @import("shared-registers").modify(&lpcon.COEX_LP_CLK_CONF, .{
        .CLK_COEX_LP_SEL_OSC_SLOW = saved_clock.CLK_COEX_LP_SEL_OSC_SLOW,
        .CLK_COEX_LP_SEL_OSC_FAST = saved_clock.CLK_COEX_LP_SEL_OSC_FAST,
        .CLK_COEX_LP_SEL_XTAL = saved_clock.CLK_COEX_LP_SEL_XTAL,
        .CLK_COEX_LP_SEL_XTAL32K = saved_clock.CLK_COEX_LP_SEL_XTAL32K,
        .CLK_COEX_LP_DIV_NUM = saved_clock.CLK_COEX_LP_DIV_NUM,
    });
    pair_trace.record(.arbiter_clock, &lpcon.COEX_LP_CLK_CONF, 0xffff, before);
    const expected: u32 = @bitCast(saved_clock);
    const actual = lpcon.COEX_LP_CLK_CONF.raw;
    verify_saved_clock(expected, actual);
    pair.require_release_time(deadline);
    if (!analog.arbiter_clock(false)) fatal.panic("common release arbiter gate readback failed");
    pair.require_release_time(deadline);
    if (@import("../radio.zig").bench_fault == .readback and root.esp_coex_fault_armed) {
        root.esp_coex_fault_reached = true;
        verify_saved_clock(expected, actual ^ 1);
    }
    pair_clock_owned = false;
}

fn verify_saved_clock(expected: u32, actual: u32) void {
    if (actual & 0xffff != expected & 0xffff) fatal.panic(fatal.clock_readback);
}

fn stop_owned_timers() bool {
    if (votes.active.count() != 0) return false;
    // coex_core_timer_idx_get uses indices 0..4 in the pinned archive.
    for (0..5) |index| {
        const enable: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(0x600af408 + 16 * index);
        const cancel: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(0x600af40c + 16 * index);
        const before_enable = if (pair_trace.enabled) enable.read() else 0;
        const before_cancel = if (pair_trace.enabled) cancel.read() else 0;
        pair.coex_hw_timer_disable(@intCast(index));
        if (pair_trace.enabled) asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
        pair_trace.record(.timer_retirement, enable, 1, before_enable);
        pair_trace.record(.timer_retirement, cancel, 1, before_cancel);
    }
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    return timers_inactive();
}

fn timers_inactive() bool {
    for (0..5) |index| {
        const enable: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(0x600af408 + 16 * index);
        if (enable.read() & 1 != 0) return false;
    }
    return true;
}

var vote_mutex: rtos.Mutex = .{};
var votes: pair.Votes = .{};

pub fn pair_enable(protocol: pair.Protocol) c_int {
    return pair_enable_before(protocol, null);
}

const VoteEnableDeadline = struct {
    cutoff: Cutoff,
    injected: bool,

    pub inline fn remaining_ticks(self: VoteEnableDeadline) error{Timeout}!u32 {
        const now = pair.lifecycle_now() catch fatal.panic("shared radio vote deadline clock unavailable");
        return pair.whole_ticks_before(now, self.cutoff, rtos.Duration.tick_hz) catch {
            if (@import("../radio.zig").bench_fault == .live and self.injected)
                root.esp_coex_fault_reached = true;
            return error.Timeout;
        };
    }
};

pub fn pair_enable_before(protocol: pair.Protocol, cutoff: ?Cutoff) c_int {
    const deadline = earlier_cutoff(cutoff, pair.parked_backstop());
    if (deadline) |end| {
        const injected = @import("../radio.zig").bench_fault == .live and protocol == .wifi and cutoff == end and root.esp_coex_fault_armed;
        rtos.lock_until(&vote_mutex, .never, VoteEnableDeadline{ .cutoff = end, .injected = injected }) catch fatal.panic(fatal.vote_timeout);
        set_vote_wait(.{ .owner = rtos.get_current_task(), .cutoff = end });
    } else vote_mutex.lock();
    defer vote_mutex.unlock();
    defer if (deadline != null) set_vote_wait(null);
    return votes.enable(protocol, enable_vote);
}

pub fn pair_disable(protocol: pair.Protocol) void {
    pair_disable_before(protocol, null);
}

// The vote mutex serializes this scope. Callback deadlines belong to the
// task retiring the vote and can be nested inside a radio park.
var vote_wait: ?struct { owner: *rtos.Task, cutoff: Cutoff } = null;

fn earlier_cutoff(first: ?Cutoff, second: ?Cutoff) ?Cutoff {
    const a = first orelse return second;
    const b = second orelse return a;
    return if (a.before(b)) a else b;
}

pub fn vendor_wait_cutoff() ?Cutoff {
    const park = pair.parked_backstop();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const wait = vote_wait orelse return park;
    if (rtos.in_isr() or wait.owner != rtos.get_current_task()) return park;
    return earlier_cutoff(park, wait.cutoff);
}

pub fn pair_disable_before(protocol: pair.Protocol, cutoff: ?Cutoff) void {
    const deadline = earlier_cutoff(cutoff, pair.parked_backstop());
    if (deadline) |end| {
        pair.lock_before(&vote_mutex, end) catch @panic("shared radio vote disable lock timed out");
        set_vote_wait(.{ .owner = rtos.get_current_task(), .cutoff = end });
    } else vote_mutex.lock();
    defer vote_mutex.unlock();
    defer if (deadline != null) set_vote_wait(null);

    votes.disable(protocol, disable_vote);
}

fn set_vote_wait(wait: @TypeOf(vote_wait)) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    vote_wait = wait;
}

fn check_vote_cutoff(comptime message: []const u8) void {
    const end = vendor_wait_cutoff() orelse return;
    const now = pair.lifecycle_now() catch @panic("shared radio vote deadline clock unavailable");
    if (!now.before(end)) @panic(message);
}

fn enable_vote() c_int {
    check_vote_cutoff("shared radio vote enable timed out");
    const result = coex_enable();
    check_vote_cutoff("shared radio vote enable timed out");
    return result;
}

fn disable_vote() bool {
    check_vote_cutoff("shared radio vote disable timed out");
    if (!@import("callback_context.zig").host_test) coex_disable();
    check_vote_cutoff("shared radio vote disable timed out");
    return true;
}

test "vote retirement inherits the earlier wrapping cutoff" {
    try std.testing.expectEqual(@as(?Cutoff, null), earlier_cutoff(null, null));
    try std.testing.expectEqual(@as(?Cutoff, @fromBackingInt(200)), earlier_cutoff(null, @fromBackingInt(200)));
    try std.testing.expectEqual(@as(?Cutoff, @fromBackingInt(100)), earlier_cutoff(@fromBackingInt(100), @fromBackingInt(200)));
    try std.testing.expectEqual(@as(?Cutoff, @fromBackingInt(std.math.maxInt(u52))), earlier_cutoff(@fromBackingInt(100), @fromBackingInt(std.math.maxInt(u52))));
}

fn is_in_isr() callconv(.c) c_int {
    return @intFromBool(rtos.in_isr());
}

fn debug_matrix(_: c_int, _: c_int, _: bool) callconv(.c) c_int {
    return 0x106; // ESP_ERR_NOT_SUPPORTED, esp_coex_adapter.c:146-153.
}

// IDF v5.5.1 esp_coex/esp32c6/esp_coex_adapter.c:87-99,136-144,165-169.
// C6 coex_schm_lock/unlock use the ordinary task slots (take with UINT32_MAX).
// The core lock selects the dedicated ISR slots through is_in_isr.
fn SemaphoreCallbacks(comptime Kernel: type, comptime enter: anytype, comptime task_take: anytype) type {
    return struct {
        /// Includes Wi-Fi calls routed through these slots in coex images.
        pub var task_calls: std.atomic.Value(u32) = .init(0);
        pub var from_isr_calls: std.atomic.Value(u32) = .init(0);

        fn enter_task_slot(comptime message: []const u8) void {
            if (Kernel.in_isr()) @panic(message);
            _ = task_calls.rmw(.Add, 1, .monotonic);
        }

        pub fn take(handle: Handle, ticks: u32) callconv(.c) i32 {
            if (ticks == 0 and Kernel.in_isr()) return take_from_isr(handle, null);
            enter_task_slot("coex semphr_take requires task context");
            return task_take(handle, ticks);
        }

        fn take_from_isr(handle: Handle, _: ?*i32) callconv(.c) i32 {
            _ = from_isr_calls.rmw(.Add, 1, .monotonic);
            const sem: *Kernel.Semaphore = @ptrCast(@alignCast(handle));
            return @intFromBool(sem.take_from_isr());
        }

        fn give_from_isr(handle: Handle, woken: ?*i32) callconv(.c) i32 {
            _ = from_isr_calls.rmw(.Add, 1, .monotonic);
            const sem: *Kernel.Semaphore = @ptrCast(@alignCast(handle));
            const cs = enter();
            defer cs.leave();
            if (sem.current_value == sem.max_value) return 0;
            var hptw = false;
            sem.give_from_isr(&hptw);
            if (hptw) {
                if (woken) |flag| flag.* = 1;
            }
            return 1;
        }

        pub fn give(handle: Handle) callconv(.c) i32 {
            enter_task_slot("coex semphr_give requires task context");
            const sem: *Kernel.Semaphore = @ptrCast(@alignCast(handle));
            const cs = enter();
            defer cs.leave();
            if (sem.current_value == sem.max_value) return 0;
            sem.give();
            return 1;
        }
    };
}

const PairSemaphoreSlots = struct {
    fn take(handle: Handle, ticks: u32) linksection(".iram1.esp154") callconv(.c) i32 {
        if (rtos.in_isr()) {
            if (ticks != 0) @import("coex_fatal.zig").panic("coex blocking semaphore take in ISR");
            return take_from_isr(handle, null);
        }
        return @call(.never_inline, SemaphoreSlots.take, .{ handle, ticks });
    }

    fn give(handle: Handle) linksection(".iram1.esp154") callconv(.c) i32 {
        if (rtos.in_isr()) @import("coex_fatal.zig").panic("coex task semaphore give in ISR");
        return @call(.never_inline, SemaphoreSlots.give, .{handle});
    }

    noinline fn take_from_isr(handle: Handle, woken: ?*i32) linksection(".iram1.esp154") callconv(.c) i32 {
        return SemaphoreSlots.take_from_isr(handle, woken);
    }

    noinline fn give_from_isr(handle: Handle, woken: ?*i32) linksection(".iram1.esp154") callconv(.c) i32 {
        return SemaphoreSlots.give_from_isr(handle, woken);
    }
};

/// The Wi-Fi table has no wake out-parameter, so request dispatch here.
pub fn wifi_semphr_give(handle: Handle) callconv(.c) i32 {
    if (!rtos.in_isr()) return SemaphoreSlots.give(handle);
    var woken: i32 = 0;
    const result = SemaphoreSlots.give_from_isr(handle, &woken);
    if (woken != 0) rtos.yield_from_isr();
    return result;
}

pub const pair_wifi_semphr_take = PairSemaphoreSlots.take;

pub fn pair_wifi_semphr_give(handle: Handle) linksection(".iram1.esp154") callconv(.c) i32 {
    if (!rtos.in_isr()) return @call(.never_inline, SemaphoreSlots.give, .{handle});
    var woken: i32 = 0;
    const result = PairSemaphoreSlots.give_from_isr(handle, &woken);
    if (woken != 0) rtos.yield_from_isr();
    return result;
}

pub const SemaphoreStats = struct { task_calls: u32, from_isr_calls: u32 };

pub fn semaphore_stats() SemaphoreStats {
    return .{
        .task_calls = SemaphoreSlots.task_calls.load(.monotonic),
        .from_isr_calls = SemaphoreSlots.from_isr_calls.load(.monotonic),
    };
}

// IDF v5.5.1 esp_phy/src/btbb_init.c:61-95. BLE owns a reference for
// the lifetime of its controller. 802.15.4 releases its reference at deinit.
var btbb_mutex: rtos.Mutex = .{};
var btbb: @import("shared_clocks.zig").Btbb = .{};

pub fn btbb_enable(print_version: u32) void {
    btbb_mutex.lock();
    defer btbb_mutex.unlock();
    btbb.enable(print_version, if (pair_selected) init_pair_btbb else @import("ble/abi.zig").bt_bb_v2_init_cmplx);
}

pub fn btbb_enable_parked(park: anytype) pair.ParkTimingError!void {
    try pair.lock_while_parked(&btbb_mutex, park);
    defer btbb_mutex.unlock();
    btbb.enable(0, init_pair_btbb);
}

fn init_pair_btbb(print_version: u32) void {
    @import("c6-ieee802154-coex-abi").bt_bb_v2_init_cmplx(@intCast(print_version));
}

const BtbbRestore = enum { leased, standalone };

pub fn restore_parked_btbb(park: anytype, mode: BtbbRestore) (pair.ParkTimingError || error{BtbbProofFailed})!void {
    try pair.lock_while_parked(&btbb_mutex, park);
    defer btbb_mutex.unlock();
    if (mode == .standalone) {
        if (btbb.refs != 0) {
            _ = restore_mismatch("standalone BTBB refs", 0, btbb.refs);
            return error.BtbbProofFailed;
        }
    } else if (btbb.refs == 0) {
        _ = restore_mismatch("live BTBB refs nonzero", 1, 0);
        return error.BtbbProofFailed;
    }
    if (!restore_btbb_locked(mode == .standalone)) return error.BtbbProofFailed;
}

fn restore_btbb_locked(standalone: bool) bool {
    const before = if (pair_trace.enabled) btbb_word(0x600a08fc) else 0;
    init_pair_btbb(0);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    // The blob writes bits 15:8, but C6 has returned bit 15 clear after
    // both standalone resets. Record that bit separately from the proved field.
    if (pair_trace.enabled) {
        pair.record_btbb_readback(before, btbb_word(0x600a08fc));
    }
    const timing = microzig.chip.peripherals.IEEE802154;
    const word = btbb_word(0x600a2010);
    const field_mask: u32 = if (standalone) 0x00007f00 else 0x0000ff00;
    return verify_btbb_word(0x600a08fc, field_mask, 0x0000c800 & field_mask) and
        verify_btbb_word(0x600a2014, 0x00ff0000, 0x000c0000) and
        verify_btbb_word(0x600a200c, 0x00000f80, 0x00000100) and
        verify_btbb_word(0x600a2008, 0x007e0000, 0) and
        verify_btbb_word(0x600a2018, 0x0000ffff, 0x0000280a) and
        verify_btbb_word(0x600a20b8, 0x7ffffe00, (23 << 23) | ((43 << 12) - 0x200)) and
        (btbb_timing_valid(word) or restore_mismatch("0x600a2010 (24 or 44 timing)", (24 << 24) | (24 << 5), word & 0xffe01ffc)) and
        verify_btbb_field("TXON_DELAY", 0x23, timing.TXON_DELAY.read().TXON_DELAY) and
        verify_btbb_field("TXOFF_DELAY", 0, timing.TXOFF_DELAY.read().TXOFF_DELAY) and
        verify_btbb_field("RXON_DELAY", 0x32, timing.RXON_DELAY.read().RXON_DELAY) and
        verify_btbb_field("TXRX_SWITCH_DELAY", 0x7f, timing.TXRX_SWITCH_DELAY.read().TXRX_SWITCH_DELAY);
}

inline fn verify_btbb_field(check: []const u8, expected: u32, actual: u32) bool {
    return actual == expected or restore_mismatch(check, expected, actual);
}

fn verify_btbb_word(address: usize, mask: u32, expected: u32) bool {
    const actual = btbb_word(address) & mask;
    if (actual == expected) return true;
    pair.record_park_failure(.{ .step = "restore_btbb_locked", .address = address, .mask = mask, .expected = expected, .actual = actual });
    return false;
}

noinline fn restore_mismatch(check: []const u8, expected: u32, actual: u32) bool {
    pair.record_park_failure(.{ .step = check, .expected = expected, .actual = actual });
    return false;
}

fn btbb_timing_valid(word: u32) bool {
    const configured = word & 0xffe01ffc;
    return configured == ((24 << 24) | (24 << 5)) or configured == ((24 << 24) | (44 << 5));
}

fn btbb_word(address: usize) u32 {
    const register: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(address);
    return register.read();
}

pub fn btbb_disable() void {
    btbb_mutex.lock();
    defer btbb_mutex.unlock();
    btbb.disable();
}

pub fn btbb_disable_parked(cutoff: Cutoff) error{Timeout}!void {
    try pair.lock_before(&btbb_mutex, cutoff);
    defer btbb_mutex.unlock();
    btbb.disable();
}

test "coex and Wi-Fi retain boot locks and ROM callbacks across fresh radio arenas" {
    const Sem = rtos.Semaphore;
    const Blob = struct {
        var adapter_ptr: *Adapter = undefined;
        var coexist_funcs: ?*RomFuncs = null;
        var wifi_api_lock: Handle = null;
        var wifi_global_lock: Handle = null;
        var core: ?*Sem = null;
        var scheme: ?*Sem = null;
        var fail_second = true;
        var reservation: abi.Startup(u32) = .{};
        var installed: ?*u32 = null;
        var calls: usize = 0;

        fn register(table: *Adapter) i32 {
            if (table.version != 2 or table.magic != 0xdeadbeaf) return 1;
            adapter_ptr = table;
            return 0;
        }

        fn pre_init() i32 {
            calls += 1;
            if (core == null) core = @ptrCast(@alignCast(adapter_ptr.semphr_create(1, 1)));
            if (scheme == null) {
                if (fail_second) {
                    // coex_core_pre_init calls the adapter's delete callback,
                    // retaining core for its next attempt.
                    adapter_ptr.semphr_delete(core);
                    return 0x101;
                }
                scheme = @ptrCast(@alignCast(adapter_ptr.semphr_create(1, 1)));
            }
            installed = reservation.take_timer();
            installed.?.* = 1;
            if (coexist_funcs == null) {
                const storage = adapter_ptr.malloc_internal(0x38) orelse return 0x101;
                coexist_funcs = @ptrCast(@alignCast(storage));
                // Distinct simulated ROM entries reveal any overwrite between inits.
                for (coexist_funcs.?, 0..) |*entry, idx| entry.* = @intCast(0x40000000 + 4 * idx);
            }
            return 0;
        }
    };
    const previous_semaphores = semaphores;
    const previous_count = semaphore_count;
    const previous_table = rom_funcs;
    const previous_in_use = rom_funcs_in_use;
    semaphore_count = 0;
    rom_funcs_in_use = false;
    defer {
        semaphores = previous_semaphores;
        semaphore_count = previous_count;
        rom_funcs = previous_table;
        rom_funcs_in_use = previous_in_use;
    }
    var table: Adapter = undefined;
    table.magic = 0xdeadbeaf;
    table.semphr_create = storage_callbacks.semphr_create;
    table.semphr_delete = storage_callbacks.semphr_delete;
    table.malloc_internal = storage_callbacks.malloc_internal;
    table.free = storage_callbacks.free;
    const expect = std.testing.expect;
    const expect_error = std.testing.expectError;
    table.version = 1;
    try expect_error(error.CoexAdapterRegistrationFailed, Blob.reservation.start(std.testing.allocator, &table, Blob.register, Blob.pre_init));
    try expect(Blob.calls == 0);
    table.version = 2;
    try expect_error(error.CoexPreInitFailed, Blob.reservation.start(std.testing.allocator, &table, Blob.register, Blob.pre_init));
    const core = Blob.core.?;
    try expect(core.current_value == 1);
    Blob.fail_second = false;
    const calls = Blob.calls;
    try expect_error(error.OutOfMemory, Blob.reservation.start(std.testing.failing_allocator, &table, Blob.register, Blob.pre_init));
    try expect(Blob.installed == null and Blob.calls == calls and Blob.scheme == null);

    var wifi_locks: osi.WifiBootLocks = .{};
    var buffers: [3][1024]u8 align(16) = undefined;
    var saved_scheme: ?*Sem = null;
    try expect(table.malloc_internal(0x35) == null);
    for (&buffers, 0..) |*buffer, session| {
        var arena = std.heap.FixedBufferAllocator.init(buffer);
        var route: @import("shared_heap.zig").TestRoute = .{};
        route.install(arena.allocator());
        defer route.restore();
        wifi_locks.install(&Blob.wifi_api_lock, &Blob.wifi_global_lock);
        try Blob.reservation.start(arena.allocator(), &table, Blob.register, Blob.pre_init);
        try expect(Blob.coexist_funcs.? == &rom_funcs);
        try expect(table.malloc_internal(0x38) == null); // never alias a live allocation
        const scheme = Blob.scheme.?;
        if (saved_scheme) |saved| try expect(scheme == saved);
        saved_scheme = scheme;
        try expect(Blob.core == core and core != scheme and semaphore_count == 2);
        try expect(core.current_value == 1 and scheme.current_value == 1);
        try expect(@intFromPtr(Blob.installed.?) >= @intFromPtr(buffer) and @intFromPtr(Blob.installed.?) < @intFromPtr(buffer) + buffer.len);
        try test_exhausted_wifi_shutdown(&arena, &route, session);
        arena.allocator().destroy(Blob.installed.?);
        Blob.installed = null;
        @memset(buffer, 0xaa);
        try expect(Blob.wifi_api_lock == @as(Handle, &wifi_locks.api));
        try expect(Blob.wifi_global_lock == @as(Handle, &wifi_locks.global));
        try expect(wifi_locks.api.recursive and wifi_locks.global.recursive);
        for (Blob.coexist_funcs.?, 0..) |entry, idx| try expect(entry == 0x40000000 + 4 * idx);
    }
    table.free(Blob.coexist_funcs);
    Blob.coexist_funcs = null;
    try expect(table.malloc_internal(0x38) == @as(Handle, &rom_funcs));
    table.free(&rom_funcs);
}

// Exercise the OSI storage and scheduler lists used by the C6 shutdown
// callbacks. Only the hardware context switch is replaced on the host.
fn test_exhausted_wifi_shutdown(arena: *std.heap.FixedBufferAllocator, route: *@import("shared_heap.zig").TestRoute, session: usize) !void {
    const Host = struct {
        var scheduler: rtos.RTOS_State = undefined;
        fn detach(task: *rtos.Task) void {
            scheduler.detach_task(task);
        }
        fn unexpected_exit(_: rtos.YieldAction) void {
            @panic("shutdown caller tried to delete itself");
        }
    };
    var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    Host.scheduler = .{
        .current_task = &caller,
        .current_sleep_queue = &Host.scheduler.sleep_queues[0],
        .overflow_sleep_queue = &Host.scheduler.sleep_queues[1],
    };

    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    route.reroute(failing.allocator());
    defer route.reroute(arena.allocator());
    const task_mem = try failing.allocator().alignedAlloc(u8, .@"16", @sizeOf(rtos.Task) + 128);
    const worker: *rtos.Task = @ptrCast(task_mem.ptr);
    worker.* = .{
        .context = undefined,
        .stack = task_mem[@sizeOf(rtos.Task)..],
        .priority = .lowest,
        .state = switch (session) {
            0 => .suspended, // blocked waiting for a PP queue message
            1 => .sleep_queue_1, // timed wait across tick rollover
            else => .suspended, // queued before the worker has started processing
        },
    };
    const queue_handle = osi.wifi_create_queue(4, 8) orelse return error.OutOfMemory;
    const slot: *?*osi.QueueWrapper = @ptrCast(@alignCast(queue_handle));
    const getters = &slot.*.?.inner.getters;
    var waiter: rtos.PriorityWaitQueue.Waiter = .{ .task = worker };
    rtos.TestScheduler.register_waiter(getters, &waiter);
    switch (worker.state) {
        .sleep_queue_1 => Host.scheduler.sleep_queues[1].append(&worker.node),
        .suspended => {},
        else => unreachable,
    }

    // Exhaust the actual session arena before the stop. Only the stop is
    // offered the reserved ioctl: its three steps run with `owner` set, as
    // WifiShutdown.stop sets it. The driver deinit and pp_delete_task run
    // after it is clear.
    failing.fail_index = failing.alloc_index;
    var shutdown: osi.WifiShutdown = .{ .owner = &caller, .worker = worker };
    for (0..3) |_| {
        const ioctl = shutdown.reserve_ioctl(&caller, 24) orelse return error.MissingShutdownIoctl;
        const bytes: *[24]u8 = @ptrCast(ioctl);
        try std.testing.expectEqualSlices(u8, &@as([24]u8, @splat(0)), bytes);
        @memset(bytes, 0xab);
        try std.testing.expect(shutdown.reserve_ioctl(worker, 24) == null);
        try std.testing.expect(shutdown.release_ioctl(ioctl));
    }
    // Once the stop returns `owner` is clear, so the driver deinit's ioctl is offered nothing.
    shutdown.owner = null;
    try std.testing.expect(shutdown.reserve_ioctl(&caller, 24) == null);
    try std.testing.expect(osi.semphr_create(1, 0) == null);
    shutdown.delete_task(worker, &caller, Host.detach, Host.unexpected_exit);
    try std.testing.expect(worker.state == .exited and getters.list.first == null);
    try std.testing.expect(Host.scheduler.sleep_queues[1].last == null and Host.scheduler.ready_queue.max_ready_priority() == null);
    osi.wifi_delete_queue(queue_handle);
    try std.testing.expect(slot.* == null);
    rtos.free_exited_task(failing.allocator(), worker);
    try std.testing.expect(failing.has_induced_failure and failing.allocated_bytes == failing.freed_bytes);
}

test "core ISR slots report a wake and ordinary scheme slots forward the task timeout" {
    const Kernel = struct {
        var interrupt = true;
        var task_take_calls: usize = 0;
        var task_timeout: u32 = 0;

        fn in_isr() bool {
            return interrupt;
        }
        fn enter() @This() {
            return .{};
        }
        fn leave(_: @This()) void {}
        fn task_take(handle: Handle, ticks: u32) i32 {
            // Stands in for osi.semphr_take, which forwards the timeout and
            // returns pdTRUE (1) on success and pdFALSE (0) on timeout. The
            // real one reads the RISC-V mscratch CSR and cannot run on the host.
            task_take_calls += 1;
            task_timeout = ticks;
            const sem: *Semaphore = @ptrCast(@alignCast(handle));
            if (sem.current_value == 0) return 0;
            sem.current_value -= 1;
            return 1;
        }

        const Semaphore = struct {
            current_value: u32 = 0,
            max_value: u32 = 1,
            higher_priority_waiter: bool = true,
            task_gives: usize = 0,

            fn take_from_isr(self: *@This()) bool {
                if (self.current_value == 0) return false;
                self.current_value -= 1;
                return true;
            }
            fn give_from_isr(self: *@This(), woken: *bool) void {
                self.current_value += 1;
                woken.* = self.higher_priority_waiter;
                self.higher_priority_waiter = false;
            }
            fn give(self: *@This()) void {
                self.task_gives += 1;
                self.current_value += 1;
            }
        };
    };
    const Slots = SemaphoreCallbacks(Kernel, Kernel.enter, Kernel.task_take);
    var table: Adapter = undefined;
    table.semphr_take = Slots.take;
    table.semphr_give = Slots.give;
    var lock: Kernel.Semaphore = .{};
    const forever = std.math.maxInt(u32);
    const expect = std.testing.expectEqual;

    table.semphr_take_from_isr = Slots.take_from_isr;
    table.semphr_give_from_isr = Slots.give_from_isr;
    var woken: i32 = 0;
    try expect(0, table.semphr_take_from_isr(&lock, &woken));
    try expect(1, table.semphr_give_from_isr(&lock, &woken));
    try expect(1, woken);
    try expect(0, table.semphr_give_from_isr(&lock, &woken));
    try expect(1, table.semphr_take_from_isr(&lock, &woken));
    try expect(0, table.semphr_take_from_isr(&lock, &woken));
    try expect(1, table.semphr_give_from_isr(&lock, &woken));
    try expect(0, lock.task_gives);
    try expect(0, Kernel.task_take_calls);

    Kernel.interrupt = false;
    try expect(1, table.semphr_take(&lock, forever));
    try expect(forever, Kernel.task_timeout);
    try expect(1, Kernel.task_take_calls);
    try expect(1, table.semphr_give(&lock));
    try expect(1, lock.task_gives);
}

const pair_selected = @import("ieee802154_admission.zig").selected;

test "pair pre-init repairs the gate before validating the table or returning a rollback" {
    const Hw = struct {
        gate_bits: u32 = 0xf,
        vendor_result: c_int = 0,
        can_repair: bool = true,
        table_ready: bool = true,
        verify_count: u8 = 0,

        fn gates(self: *@This()) u32 {
            return self.gate_bits;
        }
        fn pre_init(self: *@This()) c_int {
            self.gate_bits &= ~@as(u32, 2);
            return self.vendor_result;
        }
        fn repair_gate(self: *@This()) bool {
            if (self.can_repair) self.gate_bits |= 2;
            return self.can_repair;
        }
        fn verify_ready(self: *@This()) bool {
            self.verify_count += 1;
            return self.gate_bits & 2 != 0 and self.table_ready;
        }
    };
    var ok: Hw = .{};
    try std.testing.expectEqual(0, checked_pre_init(&ok));
    try std.testing.expectEqual(0xf, ok.gate_bits);
    try std.testing.expectEqual(1, ok.verify_count);
    var failed: Hw = .{ .vendor_result = -2 };
    try std.testing.expectEqual(-2, checked_pre_init(&failed));
    try std.testing.expectEqual(0xf, failed.gate_bits);
    try std.testing.expectEqual(0, failed.verify_count);
    var sealed: Hw = .{ .can_repair = false };
    try std.testing.expectEqual(-1, checked_pre_init(&sealed));
    try std.testing.expectEqual(0, sealed.verify_count);
    var missing_table: Hw = .{ .table_ready = false };
    try std.testing.expectEqual(-1, checked_pre_init(&missing_table));
}

test "C6 coexistence ISR slots take available semaphores without blocking" {
    const isr = rtos.TestScheduler.enter_isr();
    defer isr.leave();
    var sem: rtos.Semaphore = .init(1, 1);
    var woken: i32 = 0;
    try std.testing.expectEqual(1, SemaphoreSlots.take_from_isr(&sem, &woken));
    try std.testing.expectEqual(0, SemaphoreSlots.take_from_isr(&sem, &woken));
    try std.testing.expectEqual(1, SemaphoreSlots.give_from_isr(&sem, &woken));
    try std.testing.expectEqual(1, SemaphoreSlots.take(&sem, 0));
    try std.testing.expectEqual(0, SemaphoreSlots.take(&sem, 0));
    try std.testing.expectEqual(0, woken);
    try std.testing.expectEqual(null, sem.wait_queue.list.first);
}
