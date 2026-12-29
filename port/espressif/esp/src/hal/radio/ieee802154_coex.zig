//! The pinned C6 and H2 coexistence ABI used by portable IEEE 802.15.4.
const microzig = @import("microzig");
const systimer = @import("../systimer.zig");
const std = @import("std");
const c = @import("esp-wifi-driver");
const fatal = @import("fatal.zig");
const chip = @import("coex_chip.zig");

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
    // The H2 table is data in libcoexist.a, not a ROM pointer.
    if (chip.is_h2) return true;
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

    /// What the restore path's `.cutoff` check reads: 1 while the backstop
    /// is ahead, 0 once it has passed, 2 when the clock could not be read.
    pub inline fn restore_cutoff_reading(now: error{Timeout}!Cutoff, backstop: Cutoff) u32 {
        const sample = now catch return 2;
        return @intFromBool(sample.before(backstop));
    }

    /// Whether a failed restore proof is the passed backstop rather than a
    /// readback or clock failure.
    pub inline fn backstop_passed(proof: ?MacProof) bool {
        const failed = proof orelse return false;
        return failed.check == .cutoff and failed.actual == 0;
    }
};

test "a restore cutoff proof names the passed backstop apart from clock and readback failures" {
    const backstop: Cutoff = @fromBackingInt(100);
    try std.testing.expectEqual(1, MacProof.restore_cutoff_reading(@fromBackingInt(99), backstop));
    try std.testing.expectEqual(0, MacProof.restore_cutoff_reading(@fromBackingInt(100), backstop));
    try std.testing.expectEqual(2, MacProof.restore_cutoff_reading(error.Timeout, backstop));
    const cutoff_proof = struct {
        fn at(actual: u32) MacProof {
            return .{ .check = .cutoff, .expected = 1, .actual = MacProof.restore_cutoff_reading(@fromBackingInt(actual), backstop) };
        }
    };
    // finish_with panics "reset backstop passed" only for the passed backstop.
    try std.testing.expect(MacProof.backstop_passed(cutoff_proof.at(100)));
    try std.testing.expect(!MacProof.backstop_passed(.{ .check = .cutoff, .expected = 1, .actual = 2 }));
    try std.testing.expect(!MacProof.backstop_passed(.{ .check = .reset_release, .expected = 1, .actual = 0 }));
    try std.testing.expect(!MacProof.backstop_passed(null));
}

const root = @import("root");
pub const bench_diagnostics = @hasDecl(root, "esp_ieee802154_coex_bench");

pub const GrantCounts = struct {
    latches: [5]u32 = @splat(0),
    hardware: [5]u32 = @splat(0),
};

pub const Diagnostics = struct {
    recovery_launch: u32 = 0,
    recovery_bypass: u32 = 0,
    /// K refused: its budget did not fit before the STOP or park cutoff.
    recovery_skipped: u32 = 0,
    /// K failed: clock fault, unverified retirement, or a check past K's deadline.
    recovery_fault: u32 = 0,
    park_guard_deferrals: u32 = 0,
    park_owed_entries: u32 = 0,
    /// Shared reset bench owed stimulus waits, and how the last one ended.
    park_owed_waits: u32 = 0,
    park_owed_wait: ?@import("ieee802154/portable_core.zig").OwedWait = null,
    /// Parks that retired an RX break hold, and so ran no RX END guard.
    park_hold_retirements: u32 = 0,
    /// Shared reset bench: when the last park began, on the radio's public clock.
    park_start_us: u64 = 0,
    /// Longest time from the sample that found our own ACK's terminal to its
    /// STOP command. `ack_stop_limit_us` is the limit.
    ack_stop_max_us: u32 = 0,
    park_process: u32 = 0,
    park_packet_latches: u13 = 0,
    isolate_fault: u8 = 0,
    mac_sample: [4]u32 = @splat(0),
    /// The first settlement of the run that ended with a fault: its
    /// coexistence ACK abort delta, which the record does not hold.
    fault_abort: ?struct { delta: ?u16 } = null,
    /// The first-fault record, which the bench never takes: the first
    /// fault of the run.
    fault_record: ?@import("ieee802154/portable_fault_record.zig").Record = null,
    /// Batches that opened while the record was full.
    fault_record_lost: u32 = 0,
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
                if (self.failed) return base +% 4;
                if (self.polls >= break_poll_limit) {
                    self.polls = break_poll_limit + 1;
                    return base +% 4;
                }
                if (now == null or now.? < self.last) {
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

const BreakStatus = enum { ready, clock_fault, entry_mismatch, poll_budget };

fn break_status(sampled: BreakClock) BreakStatus {
    if (sampled.failed) return .clock_fault;
    return if (sampled.polls > break_poll_limit) .poll_budget else .ready;
}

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
var park_wait: ?struct { owner: *rtos.Task, backstop: Cutoff } = null;

pub const ParkTimingError = error{ ClockUnavailable, ParkBackstop, ParkLockTimeout };

const reset_transaction = @import("coex_reset_transaction.zig");

/// Parked reset lateness past the budget, kept in every portable
/// coexistence image. Ticks are SYSTIMER ticks (1/16 µs).
pub const ParkOverrun = struct {
    /// Transactions with any lateness.
    count: u32 = 0,
    /// Largest lateness of any transaction.
    max_ticks: u52 = 0,
    /// Largest lateness of the current transaction, until it is reported.
    current_ticks: ?u52 = null,

    pub fn record(self: *ParkOverrun, ticks: u52) linksection(".iram1.esp154") void {
        if (self.current_ticks) |current| {
            self.current_ticks = @max(current, ticks);
        } else {
            self.current_ticks = ticks;
            self.count +|= 1;
        }
        self.max_ticks = @max(self.max_ticks, ticks);
    }

    pub fn take_current(self: *ParkOverrun) ?u52 {
        defer self.current_ticks = null;
        return self.current_ticks;
    }
};
var park_overrun: ParkOverrun = .{};

pub const ParkOverrunSnapshot = struct { count: u32, max_ticks: u52 };

pub fn record_park_lateness(ticks: u52) linksection(".iram1.esp154") void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    park_overrun.record(ticks);
}

/// The park rule at every lateness check: a sample past the budget records
/// its lateness and continues; one past the backstop records and fails.
pub fn check_park_sample(now: Cutoff, cutoff: Cutoff, backstop: Cutoff) linksection(".iram1.esp154") error{ParkBackstop}!Cutoff {
    const late = reset_transaction.lateness(now, cutoff, backstop) orelse return now;
    record_park_lateness(late.ticks);
    if (late.past_backstop) return error.ParkBackstop;
    return now;
}

/// Late parked transactions since boot and the largest lateness of any.
pub fn park_overrun_snapshot() ParkOverrunSnapshot {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return .{ .count = park_overrun.count, .max_ticks = park_overrun.max_ticks };
}

/// The current transaction's largest lateness, cleared as
/// `report_park_diagnostics` clears it.
pub fn take_transaction_lateness() ?u52 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return park_overrun.take_current();
}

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
        const samples = .{ park_failure, if (trace) btbb_readback else null, park_overrun.take_current(), park_overrun };
        park_failure = null;
        if (trace) btbb_readback = null;
        break :capture samples;
    };
    if (samples[0]) |sample| std.log.err("COEX park {f}", .{sample});
    if (samples[2]) |ticks| std.log.err("COEX park overrun late_us={d} count={d} max_us={d}", .{ saturated_us(ticks), samples[3].count, saturated_us(samples[3].max_ticks) });
    if (trace) if (samples[1]) |sample| std.log.info("COEX BTBB reg=0x600a08fc before=0x{x} after=0x{x} blob_field=0x{x}", .{ sample.before, sample.after, chip.values.btbb_field.expected });
}

// u32 shares the image's existing integer formatter.
fn saturated_us(ticks: u52) u32 {
    return @intCast(@min(ticks / 16, std.math.maxInt(u32)));
}

/// Bound the calling task's lifecycle waits by the park backstop.
pub fn begin_park_wait(backstop: Cutoff) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    park_wait = .{ .owner = rtos.get_current_task(), .backstop = backstop };
}

pub fn end_park_wait() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    park_wait = null;
}

pub fn parked_backstop() linksection(".ram_text") ?Cutoff {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const wait = park_wait orelse return null;
    return if (!rtos.in_isr() and wait.owner == rtos.get_current_task()) wait.backstop else null;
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

/// Scheduler ticks a BLE NPL wait may sleep before the backstop: at least
/// one while the backstop is ahead, so the backstop alone never times the
/// wait out. Null once it has passed.
pub inline fn ticks_before_backstop(now: Cutoff, backstop: Cutoff, tick_hz: u32) ?u32 {
    return @max(whole_ticks_before(now, backstop, tick_hz) catch return null, 1);
}

/// Whether a fixed delay of `delay_ticks` scheduler ticks ends by the backstop.
pub inline fn delay_fits_backstop(now: Cutoff, backstop: Cutoff, delay_ticks: u64, tick_hz: u32) bool {
    return (whole_ticks_before(now, backstop, tick_hz) catch return false) >= delay_ticks;
}

/// Fails unless a BLE NPL delay of `delay_ticks` scheduler ticks ends by
/// the park backstop.
pub fn require_npl_delay_fits(backstop: Cutoff, delay_ticks: u64) linksection(".ram_text") void {
    const now = lifecycle_now() catch fatal.panic("shared radio BLE NPL delay clock unavailable");
    if (!delay_fits_backstop(now, backstop, delay_ticks, rtos.Duration.tick_hz)) {
        fatal.panic("shared radio BLE NPL delay ends past the reset backstop");
    }
}

/// The park backstop on a blocking BLE NPL wait. A scheduler timeout is
/// then only the one the controller requested; a wait that starts or
/// wakes past the backstop panics with `fault`, which names the wait.
pub const NplBackstop = struct {
    backstop: Cutoff,
    fault: []const u8,

    pub inline fn remaining_ticks(self: NplBackstop) error{Timeout}!u32 {
        return npl_backstop_ticks(self.backstop, self.fault);
    }
};

// Out of line: every scheduler wait instantiation shares one copy in RAM.
fn npl_backstop_ticks(backstop: Cutoff, fault: []const u8) linksection(".ram_text") u32 {
    const now = lifecycle_now() catch fatal.panic(fault);
    return ticks_before_backstop(now, backstop, rtos.Duration.tick_hz) orelse fatal.panic(fault);
}

test "BLE NPL waits keep at least a tick before the backstop and none past it" {
    const expect = std.testing.expectEqual;
    try expect(@as(?u32, 1), ticks_before_backstop(@fromBackingInt(100), @fromBackingInt(101), 1000));
    try expect(@as(?u32, 2), ticks_before_backstop(@fromBackingInt(100), @fromBackingInt(32_100), 1000));
    try expect(@as(?u32, null), ticks_before_backstop(@fromBackingInt(100), @fromBackingInt(100), 1000));
    try expect(true, delay_fits_backstop(@fromBackingInt(0), @fromBackingInt(32_000), 2, 1000));
    try expect(false, delay_fits_backstop(@fromBackingInt(0), @fromBackingInt(31_999), 2, 1000));
    try expect(false, delay_fits_backstop(@fromBackingInt(100), @fromBackingInt(100), 0, 1000));
}

test "paired lifecycle waits use only whole ticks remaining before a wrapping cutoff" {
    const expect = std.testing.expectEqual;
    try expect(0, try whole_ticks_before(@fromBackingInt(100), @fromBackingInt(16_099), 1000));
    try expect(1, try whole_ticks_before(@fromBackingInt(100), @fromBackingInt(16_100), 1000));
    try expect(1, try whole_ticks_before(@fromBackingInt(std.math.maxInt(u52)), @fromBackingInt(16_000), 1000));
    try std.testing.expectError(error.Timeout, whole_ticks_before(@fromBackingInt(100), @fromBackingInt(100), 1000));
}

test "park samples past the budget record lateness and fail only past the backstop" {
    const expect = std.testing.expectEqual;
    park_overrun = .{};
    defer park_overrun = .{};
    const cutoff: Cutoff = @fromBackingInt(1_000);
    const backstop: Cutoff = @fromBackingInt(5_000);
    try expect(@as(Cutoff, @fromBackingInt(999)), try check_park_sample(@fromBackingInt(999), cutoff, backstop));
    try expect(ParkOverrunSnapshot{ .count = 0, .max_ticks = 0 }, park_overrun_snapshot());
    try expect(@as(Cutoff, @fromBackingInt(1_300)), try check_park_sample(@fromBackingInt(1_300), cutoff, backstop));
    _ = try check_park_sample(@fromBackingInt(1_200), cutoff, backstop);
    try expect(ParkOverrunSnapshot{ .count = 1, .max_ticks = 300 }, park_overrun_snapshot());
    try std.testing.expectError(error.ParkBackstop, check_park_sample(@fromBackingInt(5_000), cutoff, backstop));
    // The transaction's report takes its maximum; the next late sample starts another.
    try expect(@as(?u52, 4_000), park_overrun.take_current());
    try expect(@as(?u52, null), park_overrun.take_current());
    _ = try check_park_sample(@fromBackingInt(1_100), cutoff, backstop);
    try expect(ParkOverrunSnapshot{ .count = 2, .max_ticks = 4_000 }, park_overrun_snapshot());
}

/// A free lock can be acquired even in the final sub-tick of the budget.
pub fn lock_before(mutex: *@import("../rtos.zig").Mutex, cutoff: Cutoff) error{Timeout}!void {
    try @call(.never_inline, rtos.lock_until, .{ mutex, .never, WaitDeadline{ .cutoff = cutoff } });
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

/// `PeerPark.sample_before`'s rule on the host clock, for a park whose
/// budget ended `late_ms` ago and whose backstop is `backstop_ms` ahead.
/// `PeerPark` itself needs an image root that declares the portable radio.
const TestPark = struct {
    cutoff: Cutoff,
    backstop: Cutoff,
    published: ?*bool = null,

    const Fixture = struct {
        var task: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
    };

    fn begin(late_ms: u52, backstop_ms: u52) !TestPark {
        rtos.TestScheduler.init(&Fixture.task);
        rtos.TestScheduler.advance(late_ms + 1);
        const now = @backingInt(try lifecycle_now());
        return .{ .cutoff = @fromBackingInt(now - late_ms * 16_000), .backstop = @fromBackingInt(now + backstop_ms * 16_000) };
    }

    pub fn sample_before(self: TestPark) error{ ClockUnavailable, ParkBackstop }!Cutoff {
        const now = lifecycle_now() catch return error.ClockUnavailable;
        return check_park_sample(now, self.cutoff, self.backstop);
    }

    // The publisher of a cold finish.
    pub fn publish(self: TestPark, park: TestPark) void {
        std.debug.assert(park.published == null or park.published.?.* == false);
        if (self.published) |flag| flag.* = true;
    }
};

test "paired lifecycle waits acquire a lock past the budget and record the lateness" {
    if (!@import("radios.zig").host_pair_fixture) return error.SkipZigTest;
    park_overrun = .{};
    defer park_overrun = .{};
    const park = try TestPark.begin(2, 1_500);
    var mutex: rtos.Mutex = .{};
    try lock_while_parked(&mutex, park);
    mutex.unlock();
    try std.testing.expectEqual(ParkOverrunSnapshot{ .count = 1, .max_ticks = 2 * 16_000 }, park_overrun_snapshot());
}

test "paired park final sample at a cold reset publishes and records the lateness" {
    if (!@import("radios.zig").host_pair_fixture) return error.SkipZigTest;
    park_overrun = .{};
    defer park_overrun = .{};
    var published = false;
    const park = try TestPark.begin(2, 10);
    reset_transaction.finish_cold(park, TestPark{ .cutoff = park.cutoff, .backstop = park.backstop, .published = &published });
    try std.testing.expect(published);
    try std.testing.expectEqual(ParkOverrunSnapshot{ .count = 1, .max_ticks = 2 * 16_000 }, park_overrun_snapshot());
}

test "paired park final sample at a cold reset panics past the backstop" {
    if (!@import("radios.zig").host_pair_fixture or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    reset_transaction.finish_cold(try TestPark.begin(2, 0), {});
}

/// The parked lifecycle task, and a lower-priority task to switch to while
/// it waits. Each switch runs the caller's wait slice out and switches back.
const NplWaitFixture = struct {
    var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .highest };
    var driver: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };

    fn begin() void {
        rtos.TestScheduler.init(&caller);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        var hptw = false;
        rtos.make_ready(&driver, &hptw);
    }

    fn expire_slice(_: *anyopaque, _: rtos.YieldAction) void {
        rtos.TestScheduler.advance(2);
        rtos.TestScheduler.yield_current(.reschedule);
    }
};

// `ble/npl.zig` reaches the park clock through `microzig.hal`, which the
// paired host fixture does not provide, so these drive the waits `sem_pend`
// and `time_delay` make with the same backstop and fault.
test "paired NPL backstop leaves a requested timeout that ends first to the caller" {
    if (!@import("radios.zig").host_pair_fixture) return error.SkipZigTest;
    NplWaitFixture.begin();
    rtos.TestScheduler.on_switch = .{ .context = &NplWaitFixture.caller, .run = NplWaitFixture.expire_slice };
    defer rtos.TestScheduler.on_switch = null;
    var sem: rtos.Semaphore = .init(0, 1);
    const backstop = (try lifecycle_now()).add(10 * 16_000);
    try std.testing.expectError(error.Timeout, rtos.take_with_cutoff(&sem, .{ .after = .from_ms(2) }, NplBackstop{
        .backstop = backstop,
        .fault = "shared radio BLE NPL semaphore pend passed the reset backstop",
    }));
}

test "paired NPL backstop panics when it ends a blocking wait in the scheduler" {
    if (!@import("radios.zig").host_pair_fixture or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    NplWaitFixture.begin();
    rtos.TestScheduler.on_switch = .{ .context = &NplWaitFixture.caller, .run = NplWaitFixture.expire_slice };
    defer rtos.TestScheduler.on_switch = null;
    var sem: rtos.Semaphore = .init(0, 1);
    const backstop = (try lifecycle_now()).add(2 * 16_000);
    // The requested 100 ms is still running when the backstop passes.
    rtos.take_with_cutoff(&sem, .{ .after = .from_ms(100) }, NplBackstop{
        .backstop = backstop,
        .fault = "shared radio BLE NPL semaphore pend passed the reset backstop",
    }) catch {};
}

test "paired NPL delay panics when it would end past the backstop" {
    if (!@import("radios.zig").host_pair_fixture or !@hasDecl(@import("root"), "stop_panic_runner")) return error.SkipZigTest;
    NplWaitFixture.begin();
    require_npl_delay_fits((try lifecycle_now()).add(5 * 16_000), rtos.Duration.from_ms(10).to_ticks());
}

pub fn release_now() linksection(".ram_text") Cutoff {
    return lifecycle_now() catch fatal.panic("common release clock readback failed");
}

/// The deadline of a final common release: the park backstop inside a
/// parked reset, else 50 ms (port policy) from the start of release.
pub const ReleaseDeadline = struct {
    cutoff: Cutoff,
    parked: bool,

    pub const bound_ticks: u52 = 50_000 * 16;

    pub fn after(start: Cutoff, park_backstop: ?Cutoff) ReleaseDeadline {
        const backstop = park_backstop orelse return .{ .cutoff = start.add(bound_ticks), .parked = false };
        return within_park(backstop);
    }

    pub fn within_park(backstop: Cutoff) ReleaseDeadline {
        return .{ .cutoff = backstop, .parked = true };
    }

    pub inline fn expired(self: ReleaseDeadline) noreturn {
        release_expired(self.parked);
    }

    pub inline fn remaining_ticks(self: ReleaseDeadline) error{Timeout}!u32 {
        return release_ticks(self.cutoff, self.parked);
    }
};

fn release_expired(parked: bool) linksection(".ram_text") noreturn {
    fatal.panic(if (parked) "common release backstop passed" else "common release cutoff expired");
}

fn release_ticks(cutoff: Cutoff, parked: bool) linksection(".ram_text") u32 {
    return whole_ticks_before(release_now(), cutoff, rtos.Duration.tick_hz) catch release_expired(parked);
}

pub fn require_release_time(deadline: ReleaseDeadline) void {
    if (!release_now().before(deadline.cutoff)) deadline.expired();
}

/// Inside a park, a release that took longer than its 50 ms bound records
/// the time past it as lateness.
pub fn record_release_lateness(start: Cutoff, deadline: ReleaseDeadline) void {
    if (!deadline.parked) return;
    const late = reset_transaction.lateness(release_now(), start.add(ReleaseDeadline.bound_ticks), deadline.cutoff) orelse return;
    record_park_lateness(late.ticks);
}

/// Classify the clock sample at wait enrollment, while the scheduler still
/// holds its mask. A returned timeout means the lock could not be acquired.
pub fn lock_for_release(mutex: *rtos.Mutex, deadline: ReleaseDeadline, comptime lock_fault: [:0]const u8) void {
    rtos.lock_until(mutex, .never, deadline) catch fatal.panic(lock_fault);
}

pub fn whole_ticks_while_parked(park: anytype) error{ ClockUnavailable, ParkBackstop }!u32 {
    const now = try park.sample_before();
    return whole_ticks_before(now, park.backstop, rtos.Duration.tick_hz) catch unreachable;
}

pub fn lock_while_parked(mutex: *rtos.Mutex, park: anytype) ParkTimingError!void {
    _ = try park.sample_before();
    lock_before(mutex, park.backstop) catch {
        _ = try park.sample_before();
        return error.ParkLockTimeout;
    };
    errdefer mutex.unlock();
    _ = try park.sample_before();
}

pub fn time_us() linksection(".iram1.esp154") callconv(.c) i64 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (clock.active and (clock.failed or clock.polls >= break_poll_limit)) return clock.sample(null);
    return clock.sample(if (counter_ticks()) |ticks| @intCast(ticks / 16) else null);
}

pub fn run_break(comptime bench_enabled: bool, force_launch: bool) linksection(".iram1.esp154") struct { status: BreakStatus, launched: bool } {
    // The H2 archive's notification is an empty function.
    if (chip.is_h2) return .{ .status = .ready, .launched = false };
    clock = .{ .active = true, .last = clock.last };
    if (bench_enabled and force_launch) {
        if (!bench_launch_entry_matches()) {
            clock.active = false;
            return .{ .status = .entry_mismatch, .launched = false };
        }
        comptime @export(&bench_launch_entry, .{ .name = "esp154_bench_launch_entry" });
        esp154_bench_launch_entry();
    } else {
        c.esp_coex_ieee802154_coex_break_notify();
    }
    clock.active = false;
    return .{ .status = break_status(clock), .launched = clock.first != null };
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
    try std.testing.expectEqual(.poll_budget, break_status(stalled));
    stalled.active = false;
    try std.testing.expectEqual(91, stalled.sample(91));
}

test "coex recovery policy verification includes CLOSE_RF_SEL and the saved byte" {
    // K follows a TX break, so it saves the C/T scene, MIDDLE.
    for ([_]u9{ 0x88, 0x188 }) |saved| {
        try std.testing.expect(valid_recovery_policy(saved, 0x88, saved));
        // A hook that left the old LOW TX scene fails verification.
        try std.testing.expect(!valid_recovery_policy(saved, 0x83, saved));
        try std.testing.expect(!valid_recovery_policy(saved, 0x188, saved));
        try std.testing.expect(!valid_recovery_policy(saved, 0x88, saved ^ 0x100));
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

test "K poll exhaustion is distinct from a snapshot failure" {
    for ([_]bool{ false, true }) |advancing| {
        var scripted: BreakClock = .{ .active = true };
        for (0..break_poll_limit + 1) |i| _ = scripted.sample(if (advancing) @intCast(90 + i) else 90);
        try std.testing.expectEqual(.poll_budget, break_status(scripted));
    }

    var invalid: BreakClock = .{ .active = true };
    _ = invalid.sample(90);
    _ = invalid.sample(89);
    try std.testing.expectEqual(.clock_fault, break_status(invalid));
}
