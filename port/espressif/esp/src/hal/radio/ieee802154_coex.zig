//! The pinned C6 coexistence ABI used by portable IEEE 802.15.4.
const microzig = @import("microzig");
const systimer = @import("../systimer.zig");
const std = @import("std");
const c = @import("esp-wifi-driver");
const fatal = @import("coex_fatal.zig");

pub const PtiScene = enum(c.ieee802154_coex_event_t) {
    middle = c.IEEE802154_MIDDLE,
    low = c.IEEE802154_LOW,
    idle = c.IEEE802154_IDLE,
};
pub const esp_coex_ieee802154_status_enable = c.esp_coex_ieee802154_status_enable;
pub const esp_coex_ieee802154_status_disable = c.esp_coex_ieee802154_status_disable;
pub const coex_hw_timer_disable = @import("c6-ieee802154-coex-abi").coex_hw_timer_disable;
extern var coex_pti_tab_ptr: ?*const anyopaque;
extern var coex_pti_tab: [48]u8;

pub fn table_ready() bool {
    const table = @intFromPtr(coex_pti_tab_ptr orelse return false);
    // C6 TRM, System and Memory, Internal SRAM.
    return table == @intFromPtr(&coex_pti_tab) and table >= 0x40800000 and table + coex_pti_tab.len <= 0x40880000;
}

pub inline fn txrx_scene(scene: PtiScene) void {
    c.esp_coex_ieee802154_txrx_pti_set(@backingInt(scene));
}

pub inline fn ack_middle() void {
    c.esp_coex_ieee802154_ack_pti_set(@backingInt(PtiScene.middle));
}

pub const Loss = enum { data, own_ack, peer_ack, tx, ed };
pub const MacProof = struct {
    check: enum {
        park_event_en,
        park_event_status,
        park_txrx_status,
        park_cpu_enabled,
        park_cpu_pending,
        park_zb_route,
        park_zb_pending,
        park_wake_route,
        park_wake_pending,
        mac_clocks,
        reset_assert,
        reset_release,
        cutoff,
        configure_ack_pti,
        configure_scene_pti,
        txon_delay,
        txoff_delay,
        rxon_delay,
        txrx_switch_delay,
        acquire_txrx_status,
        active_zb_route,
        active_wake_route,
        active_cpu_enabled,
        acquire_event_en,
        acquire_cpu_type,
        acquire_cpu_priority,
        arm_event_en,
        arm_rx_abort_intr_ctrl,
        arm_tx_abort_interrupt_control,
        rx_channel,
        rx_ack_power,
        rx_pan,
        rx_short,
        rx_extended_lo,
        rx_extended_hi,
        rx_ack_pending,
        rx_control,
    },
    expected: u32,
    actual: u32,
};

const root = @import("root");
pub const bench_diagnostics = @hasDecl(root, "esp_ieee802154_coex_bench");

pub const GrantCounts = struct {
    latches: [5]u32 = @splat(0),
    hardware: [5]u32 = @splat(0),
};

pub const Diagnostics = struct {
    recovery_launch: u32 = 0,
    recovery_bypass: u32 = 0,
    recovery_fault: u32 = 0,
    park_guard_deferrals: u32 = 0,
    park_owed_entries: u32 = 0,
    park_process: u32 = 0,
    park_packet_latches: u13 = 0,
    isolate_fault: u8 = 0,
    mac_sample: [4]u32 = @splat(0),
    settlement_fault: ?struct {
        phase: @import("ieee802154/portable_core.zig").Phase,
        mode: @import("ieee802154/portable_core.zig").Settlement,
        close: ?@import("ieee802154/portable_core.zig").Close,
        arm: u32,
        mac: [4]u32,
        rx_reason: u8,
        tx_reason: u8,
        abort_delta: ?u16,
    } = null,
    timeout: ?@import("ieee802154/portable_core.zig").Timeout = null,
    park_timeout: ?@import("ieee802154/portable_core.zig").Timeout = null,
    stop_timeout: ?@import("ieee802154/portable_core.zig").StopTimeout = null,
    timeout_hardware: ?struct {
        mac: [4]u32,
        dma: [2]u32,
        m4_mode: u2,
        hp_apm: u32,
        lp_apm0: u32,
        lp_apm: u32,
    } = null,
    peer_expiries: u32 = 0,
    peer_abort: PeerAbortCounter = .{},
    first_peer_expiry: ?struct {
        arm: u32,
        now: u64,
        target: u64,
        mac: [4]u32,
        pti: u32,
        ack_timeout: u16,
        abort_delta: ?u16,
    } = null,
    recovery_cases: [2]u4 = .{ 0, 0 },
};

const recovery = @import("ieee802154/portable_coex_recovery.zig");
pub const valid_recovery_policy = recovery.valid_recovery_policy;
pub const valid_recovery_latches = recovery.valid_recovery_latches;

pub const PeerAbortCounter = struct {
    arm: u32 = 0,
    baseline: ?u16 = null,

    pub fn delta(self: PeerAbortCounter, arm: u32, current: u16) linksection(".iram1.esp154") ?u16 {
        if (arm != self.arm) return null;
        return current -% (self.baseline orelse return null);
    }
};

test "peer abort delta includes pre-TX_DONE loss and belongs to one arm" {
    const counter: PeerAbortCounter = .{ .arm = 7, .baseline = 0xfffe };
    try std.testing.expectEqual(@as(?u16, 4), counter.delta(7, 2));
    try std.testing.expectEqual(@as(?u16, null), counter.delta(8, 2));
    try std.testing.expectEqual(@as(?u16, null), (PeerAbortCounter{}).delta(0, 2));
}

pub const Protocol = enum { wifi, ble, ieee802154 };

pub const Votes = struct {
    active: std.EnumSet(Protocol) = .{},

    pub fn enable(self: *Votes, protocol: Protocol, call: anytype) c_int {
        if (self.active.contains(protocol)) return 0;
        const rc = call();
        if (rc == 0) self.active.insert(protocol);
        return rc;
    }

    pub fn disable(self: *Votes, protocol: Protocol, call: anytype) void {
        if (!self.active.contains(protocol)) return;
        if (call()) self.active.remove(protocol);
    }
};

const break_poll_limit = 8;
const BreakClock = struct {
    last: i64 = 0,
    first: ?i64 = null,
    active: bool = false,
    failed: bool = false,
    polls: u8 = 0,

    inline fn sample(self: *BreakClock, now: ?i64) i64 {
        if (self.active) {
            if (self.first) |base| {
                if (self.failed or self.polls == break_poll_limit or now == null or now.? < self.last) {
                    self.failed = true;
                    return base +% 4;
                }
            } else {
                self.first = now orelse self.last;
                self.failed = now == null;
            }
            self.polls +%= 1;
        }
        if (now) |valid| self.last = valid;
        return self.last;
    }
};

var clock: BreakClock = .{};

pub inline fn counter_ticks() ?u52 {
    return @import("../systimer_read.zig").try_read_bounded(systimer.Counter(.unit0){}, 1, 4, 2) catch null;
}

pub inline fn public_ticks() error{Timeout}!u52 {
    if (@import("radios.zig").host_pair_fixture) return rtos.TestScheduler.timer_ticks();
    return @import("../systimer_read.zig").try_read(systimer.Counter(.unit0){});
}

const rtos = @import("../rtos.zig");
pub const Cutoff = @import("coex_cutoff.zig").Cutoff;

pub inline fn lifecycle_now() error{Timeout}!Cutoff {
    return @fromBackingInt(try public_ticks());
}

// The BLE lifecycle is serialized. A preempting task or ISR keeps its own
// ABI wait policy even while the lifecycle task is inside a vendor call.
var park_wait: ?struct { owner: *rtos.Task, cutoff: Cutoff } = null;

pub const ParkTimingError = error{ ClockUnavailable, ParkCutoff, ParkLockTimeout };

pub const ParkDiagnostic = struct {
    step: []const u8,
    timing: ?ParkTimingError = null,
    expected: u32 = 0,
    actual: u32 = 0,
    address: usize = 0,
    mask: u32 = 0,
    check: ?@FieldType(MacProof, "check") = null,

    pub fn format(self: ParkDiagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.timing) |err| {
            try w.print("timing step={s} reason={t}", .{ self.step, err });
        } else {
            try w.print("fault step={s} check={?t} addr=0x{x} mask=0x{x} expected=0x{x} actual=0x{x}", .{
                self.step, self.check, self.address, self.mask, self.expected, self.actual,
            });
        }
    }
};
var park_failure: ?ParkDiagnostic = null;
var btbb_readback: ?struct { before: u32, after: u32 } = null;

pub fn record_park_failure(sample: ParkDiagnostic) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (park_failure == null) park_failure = sample;
}

pub fn record_park_timing(step: []const u8, timing: ParkTimingError) void {
    record_park_failure(.{ .step = step, .timing = timing });
}

pub fn park_failure_snapshot() ?ParkDiagnostic {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return park_failure;
}

pub fn record_btbb_readback(before_word: u32, after_word: u32) void {
    if (!@import("ieee802154_coex_trace.zig").enabled) @compileError("select the register ownership bench");
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    btbb_readback = .{ .before = before_word, .after = after_word };
}

/// The lifecycle owner calls this after restoring or sealing the parked routes.
pub noinline fn report_park_diagnostics() void {
    const trace = @import("ieee802154_coex_trace.zig").enabled;
    const samples = capture: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const samples = .{ park_failure, if (trace) btbb_readback else null };
        park_failure = null;
        if (trace) btbb_readback = null;
        break :capture samples;
    };
    if (samples[0]) |sample| std.log.err("COEX park {f}", .{sample});
    if (trace) if (samples[1]) |sample| std.log.info("COEX BTBB reg=0x600a08fc before=0x{x} after=0x{x} blob_field=0xc800", .{ sample.before, sample.after });
}

pub fn begin_park_wait(cutoff: Cutoff) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    park_wait = .{ .owner = rtos.get_current_task(), .cutoff = cutoff };
}

pub fn end_park_wait() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    park_wait = null;
}

pub fn parked_cutoff() linksection(".ram_text") ?Cutoff {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const wait = park_wait orelse return null;
    return if (!rtos.in_isr() and wait.owner == rtos.get_current_task()) wait.cutoff else null;
}

pub inline fn whole_ticks_before(now: Cutoff, cutoff: Cutoff, tick_hz: u32) error{Timeout}!u32 {
    if (!now.before(cutoff)) return error.Timeout;
    const alarm_period = systimer.ticks_per_us() * 1_000_000 / tick_hz;
    return @intCast(@min(@as(u52, @backingInt(cutoff) -% @backingInt(now)) / alarm_period, std.math.maxInt(u32)));
}

pub fn park_wait_ticks(cutoff: Cutoff) linksection(".ram_text") error{Timeout}!u32 {
    return whole_ticks_before(try lifecycle_now(), cutoff, rtos.Duration.tick_hz);
}

pub const WaitDeadline = struct {
    cutoff: Cutoff,

    pub inline fn remaining_ticks(self: WaitDeadline) error{Timeout}!u32 {
        return park_wait_ticks(self.cutoff);
    }
};

test "paired lifecycle waits use only whole ticks remaining before a wrapping cutoff" {
    const expect = std.testing.expectEqual;
    try expect(0, try whole_ticks_before(@fromBackingInt(100), @fromBackingInt(16_099), 1000));
    try expect(1, try whole_ticks_before(@fromBackingInt(100), @fromBackingInt(16_100), 1000));
    try expect(1, try whole_ticks_before(@fromBackingInt(std.math.maxInt(u52)), @fromBackingInt(16_000), 1000));
    try std.testing.expectError(error.Timeout, whole_ticks_before(@fromBackingInt(100), @fromBackingInt(100), 1000));
}

/// A free lock can be acquired even in the final sub-tick of the budget.
pub fn lock_before(mutex: *@import("../rtos.zig").Mutex, cutoff: Cutoff) error{Timeout}!void {
    try rtos.lock_until(mutex, .never, WaitDeadline{ .cutoff = cutoff });
}

/// Admit a free lock during the final positive sub-tick of the budget.
pub fn lock_before_or_fault(mutex: *rtos.Mutex, cutoff: Cutoff, comptime clock_fault: [:0]const u8) error{Timeout}!void {
    const Deadline = struct {
        cutoff: Cutoff,

        pub inline fn remaining_ticks(self: @This()) error{Timeout}!u32 {
            const now = lifecycle_now() catch fatal.panic(clock_fault);
            return whole_ticks_before(now, self.cutoff, rtos.Duration.tick_hz);
        }
    };
    try rtos.lock_until(mutex, .never, Deadline{ .cutoff = cutoff });
}

test "paired RF lock rejects an expired cutoff even when free" {
    if (!@import("radios.zig").host_pair_fixture) return error.SkipZigTest;
    var task: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    rtos.TestScheduler.init(&task);
    var mutex: rtos.Mutex = .{};
    const now = try lifecycle_now();
    try std.testing.expectError(error.Timeout, lock_before_or_fault(&mutex, now, "test clock unavailable"));
    try lock_before_or_fault(&mutex, now.add(1), "test clock unavailable");
    mutex.unlock();
}

pub fn release_now() linksection(".ram_text") Cutoff {
    return lifecycle_now() catch fatal.panic("common release clock readback failed");
}

pub fn require_release_time(cutoff: Cutoff) void {
    if (!release_now().before(cutoff)) fatal.panic("common release cutoff expired");
}

const ReleaseDeadline = struct {
    cutoff: Cutoff,

    pub inline fn remaining_ticks(self: ReleaseDeadline) error{Timeout}!u32 {
        return whole_ticks_before(release_now(), self.cutoff, rtos.Duration.tick_hz) catch fatal.panic("common release cutoff expired");
    }
};

/// Classify the clock sample at wait enrollment, while the scheduler still
/// holds its mask. A returned timeout means the lock could not be acquired.
pub fn lock_for_release(mutex: *rtos.Mutex, cutoff: Cutoff, comptime lock_fault: [:0]const u8) void {
    rtos.lock_until(mutex, .never, ReleaseDeadline{ .cutoff = cutoff }) catch fatal.panic(lock_fault);
}

pub fn whole_ticks_while_parked(park: anytype) error{ ClockUnavailable, ParkCutoff }!u32 {
    const now = try park.sample_before();
    return whole_ticks_before(now, park.cutoff, rtos.Duration.tick_hz) catch unreachable;
}

pub fn lock_while_parked(mutex: *rtos.Mutex, park: anytype) ParkTimingError!void {
    _ = try park.sample_before();
    lock_before(mutex, park.cutoff) catch {
        _ = try park.sample_before();
        return error.ParkLockTimeout;
    };
    errdefer mutex.unlock();
    _ = try park.sample_before();
}

pub fn time_us() linksection(".iram1.esp154") callconv(.c) i64 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (clock.active and (clock.failed or clock.polls == break_poll_limit)) return clock.sample(null);
    return clock.sample(if (counter_ticks()) |ticks| @intCast(ticks / 16) else null);
}

pub fn run_break(comptime bench_enabled: bool, force_launch: bool) linksection(".iram1.esp154") struct { clock_ok: bool, launched: bool } {
    clock = .{ .active = true, .last = clock.last };
    if (bench_enabled and force_launch) {
        if (!bench_launch_entry_matches()) {
            clock.active = false;
            return .{ .clock_ok = false, .launched = false };
        }
        comptime @export(&bench_launch_entry, .{ .name = "esp154_bench_launch_entry" });
        esp154_bench_launch_entry();
    } else {
        c.esp_coex_ieee802154_coex_break_notify();
    }
    clock.active = false;
    return .{ .clock_ok = !clock.failed, .launched = clock.first != null };
}

extern const hal_ieee802154_coex_break_notify: [10]u16;

inline fn bench_launch_entry_matches() bool {
    const code: [*]const volatile u16 = @ptrCast(&hal_ieee802154_coex_break_notify);
    // Check the pinned selector and the first instruction of its fallthrough.
    // The trampoline supplies the MAC base in a5.
    inline for ([_]u16{ 0x37b7, 0x600a, 0x8713, 0x08c7, 0x4318, 0x06b7, 0x0004, 0x8f75, 0xef25, 0x1101 }, 0..) |word, i| {
        if (code[i] != word) return false;
    }
    return true;
}

extern fn esp154_bench_launch_entry() callconv(.c) void;

fn bench_launch_entry() linksection(".iram1.esp154") callconv(.naked) void {
    asm volatile (
        \\lui a5, 0x600a3
        \\j hal_ieee802154_coex_break_notify + 0x12
    );
}

test "coex votes count every live protocol once in either order" {
    const Fake = struct {
        var refs: usize = 0;
        fn enable() c_int {
            refs += 1;
            return 0;
        }
        fn disable() bool {
            refs -= 1;
            return true;
        }
    };
    for ([_][2]Protocol{ .{ .wifi, .ieee802154 }, .{ .ieee802154, .ble } }) |order| {
        var votes: Votes = .{};
        for (order) |protocol| {
            try std.testing.expectEqual(0, votes.enable(protocol, Fake.enable));
            try std.testing.expectEqual(0, votes.enable(protocol, Fake.enable));
        }
        try std.testing.expectEqual(2, Fake.refs);
        votes.disable(order[0], Fake.disable);
        votes.disable(order[0], Fake.disable);
        try std.testing.expectEqual(1, Fake.refs);
        votes.disable(order[1], Fake.disable);
        try std.testing.expectEqual(0, Fake.refs);
    }
}

test "break clock exits through the blob STOP path on invalid or stalled samples" {
    var invalid: BreakClock = .{ .active = true, .last = 30 };
    try std.testing.expectEqual(30, invalid.sample(null));
    try std.testing.expectEqual(34, invalid.sample(31));
    try std.testing.expect(invalid.failed);
    try std.testing.expectEqual(30, invalid.last);

    var stalled: BreakClock = .{ .active = true };
    for (0..break_poll_limit) |_| try std.testing.expectEqual(90, stalled.sample(90));
    try std.testing.expectEqual(94, stalled.sample(90));
    try std.testing.expect(stalled.failed);
    stalled.active = false;
    try std.testing.expectEqual(91, stalled.sample(91));
}

test "coex recovery policy verification includes CLOSE_RF_SEL and the saved byte" {
    for ([_]u9{ 0x83, 0x183 }) |saved| {
        try std.testing.expect(valid_recovery_policy(saved, 0x83, saved));
        try std.testing.expect(!valid_recovery_policy(saved, 0x82, saved));
        try std.testing.expect(!valid_recovery_policy(saved, 0x183, saved));
        try std.testing.expect(!valid_recovery_policy(saved, 0x83, saved ^ 0x100));
    }
}

test "fresh K aborts earn no completion and a post-hook PPDU fails verification" {
    try std.testing.expect(valid_recovery_latches(0, 0));
    try std.testing.expect(valid_recovery_latches(0x20, 17));
    try std.testing.expect(valid_recovery_latches(0x20, 18));
    try std.testing.expect(!valid_recovery_latches(0x20, 7));
    try std.testing.expect(!valid_recovery_latches(0x21, 18));
    try std.testing.expect(!valid_recovery_latches(0x800, 0));
}
