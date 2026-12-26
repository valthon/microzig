//! Secured TX preparation under the portable MAC mask, and the timing of the
//! enhanced ACK that portable_ack_first.zig sends.
const std = @import("std");
const words = @import("words.zig");
const is_test = @import("builtin").is_test;

pub const enabled = if (is_test)
    @hasDecl(@import("portable-host-options"), "enhanced") and @import("portable-host-options").enhanced
else
    @hasDecl(@import("root"), "ieee802154_enhanced") and @import("root").ieee802154_enhanced;

pub const is_h2 = if (is_test) @import("portable-host-options").is_h2 else @import("microzig").hal.compatibility.chip == .esp32_h2;

pub const codec = if (is_test) @import("drivers").ieee802154 else @import("microzig").drivers.ieee802154;
pub const Radio = if (is_test) @import("drivers").base.IEEE802154_Radio else @import("microzig").drivers.base.IEEE802154_Radio;
const keys = codec.keys;

const AckTiming = struct {
    setup_lead_us: u32,
    guard_us: u32,

    pub fn budget(self: AckTiming) u32 {
        return 192 - self.setup_lead_us - self.guard_us;
    }
};

// Provisional for each chip until GAP-enhack qualifies setup lead and guard.
const c6_ack_timing: AckTiming = .{ .setup_lead_us = 48, .guard_us = 16 };
const h2_ack_timing: AckTiming = .{ .setup_lead_us = 48, .guard_us = 16 };
pub const irq_entry_allowance_us = 64;

/// The driver calls the client's callback under its mask, where a miss of the
/// flash cache delays the service of an RX END (esp-openthread.md "No flash
/// under the mask"). The placement check cannot see an address that a client
/// registers, so registration checks it.
pub fn check_notify(notify: ?Radio.Notify) void {
    if (notify) |client| if (in_flash(@intFromPtr(client.call)))
        @panic("with ieee802154_enhanced the 802.15.4 notify callback must be in RAM");
}

/// The window through which the C6 and the H2 map the flash.
fn in_flash(address: usize) bool {
    return address >= 0x4200_0000 and address < 0x4300_0000;
}

test "a notify callback in flash is told from one in RAM" {
    for ([_]usize{ 0x4200_0000, 0x4202_74ae, 0x42ff_fffe }) |address| try std.testing.expect(in_flash(address));
    for ([_]usize{ 0x4000_0000, 0x41ff_fffe, 0x4300_0000, 0x4080_0000, 0x4084_fffe }) |address| try std.testing.expect(!in_flash(address));
}

pub fn ack_timing(comptime h2: bool) AckTiming {
    return if (h2) h2_ack_timing else c6_ack_timing;
}

pub const Tx = struct {
    taken: ?keys.TakenCounter = null,
    counter: ?u32 = null,
    sealed: bool = false,
};

/// A seed for each TX's CSMA-CA backoffs, from the words that Enable draws.
pub const Backoffs = struct {
    state: u32 = 0,

    pub fn stir(self: *Backoffs, word: u32) void {
        self.state ^= word;
    }

    /// `clock` parts two boards that drew the same word.
    pub fn next(self: *Backoffs, clock: u32) u32 {
        self.state +%= 0x9e37_79b9;
        return std.hash.int(self.state ^ clock);
    }
};

pub const Results = struct {
    ack_never_launched: bool = false,
    tx_refused: bool = false,
    index: u1 = 0,
    len: usize = 0,
    headers: [2][Radio.max_frame_len]u8 = undefined,

    pub fn begin(self: *Results) void {
        // The next TX cannot be admitted until the last terminal was polled.
        // Its header can still be borrowed until the next poll.
        self.index ^= 1;
        self.len = 0;
    }

    pub fn record(self: *Results, bytes: []const u8) void {
        @memcpy(self.headers[self.index][0..bytes.len], bytes);
        self.len = bytes.len;
    }

    pub fn header(self: *const Results) ?[]const u8 {
        return if (self.len != 0) self.headers[self.index][0..self.len] else null;
    }
};

pub const Seal = enum { unsecured, mic, engine };

/// Keep the intended bytes outside DMA, including the length and FCS
/// placeholders. The fence precedes reads of the actual transmit buffer.
/// Both buffers are aligned so that the words of one are those of the other.
pub fn stage_and_verify(executor: anytype, dma: *align(4) [128]u8, staged: []align(4) const u8) linksection(".iram1.esp154") bool {
    const actual = dma[0..staged.len];
    words.copy(actual, staged);
    executor.frame_readback_fence(actual);
    return words.equal(actual, staged);
}

/// From the clock sample that plans an untimed command, or from a configured
/// MAC, to a prepared frame of any length at any security level
/// (esp-openthread.md table 5, "Preparation lead").
pub const tx_preparation_lead_us = 64;
pub const TxCommand = enum { issued, late, fault };
/// A command issued this far past its planned time still counts as on
/// time. The wait polls the clock, so its first sample at or past the target
/// can be one read past it, plus the loop's own time (esp-openthread.md
/// table 5). The SFD then follows the CSL phase written into the frame by at
/// most this much, a small part of the 160 µs CSL phase unit.
pub const tx_command_late_tolerance_us = 5;
/// From the clock sample that arms an untimed TX's watchdog to the one that
/// plans its first preparation pass. All of it runs from RAM, and the
/// retirement of the previous owner comes before it (`State.start_tx`).
pub const tx_launch_steps_us = 148;
/// Launch reserve of that watchdog (esp-openthread.md table 7): those steps and
/// two preparation passes, up to the latest command.
pub const tx_launch_reserve_us: u32 = if (enabled) tx_launch_steps_us + 2 * (tx_preparation_lead_us + tx_command_late_tolerance_us) else 0;
/// A masked section that launches no untimed TX, from its first sample to the
/// unmask (esp-openthread.md table 5): the call's own work, and what falls due
/// in the section, which is one more window that ends and one that opens.
pub const call_section_us = 252;
pub const due_work_us = 196;
pub const section_us = call_section_us + due_work_us;
/// Any masked section that launches an untimed TX, or a `transmit` that arms
/// its backoff: from its first sample to the clock sample above, with the work
/// that falls due, and from the command to the unmask. A launch at a backoff
/// slot or a retry does part of the first after the command.
pub const tx_section_start_us = 432;
pub const tx_section_end_us = 28;
/// The whole section, without a CSL frame's wait for its command.
pub const tx_section_us = tx_section_start_us + tx_launch_steps_us + tx_preparation_lead_us + tx_section_end_us;
/// Consecutive reads of one microsecond before a timed launch treats the
/// clock as stopped. Neither chip's CPU runs above 160 MHz and a clock
/// read takes several cycles, so a running clock changes well within 160
/// reads. This bound never ends a wait for a running clock, however fast
/// it reads; the target time ends that wait.
pub const tx_command_stall_reads = 1024;

pub fn command_late(now: u64, command_us: u64) bool {
    return @as(i64, @bitCast(now -% command_us)) > tx_command_late_tolerance_us;
}

/// Wait for a timed launch's command time. `clock.read()` returns null on
/// a clock fault. `.issued` means issue the command now.
pub fn await_tx_command(clock: anytype, command_us: u64) linksection(".iram1.esp154") TxCommand {
    var previous: ?u64 = null;
    var unchanged: u32 = 0;
    while (true) {
        const observed = clock.read() orelse return .fault;
        if (command_late(observed, command_us)) return .late;
        const delta: i64 = @bitCast(observed -% command_us);
        if (delta >= 0) return .issued;
        // The target was planned one lead after an earlier read, so a
        // sample farther ahead of it means the clock went back.
        if (delta < -@as(i64, tx_preparation_lead_us)) return .fault;
        if (previous == observed) {
            unchanged += 1;
            if (unchanged == tx_command_stall_reads) return .fault;
        } else {
            previous = observed;
            unchanged = 0;
        }
    }
}

pub fn await_launch_clock(executor: anytype, command_us: u64) linksection(".iram1.esp154") TxCommand {
    const Clock = struct {
        executor: @TypeOf(executor),

        pub inline fn read(sampler: @This()) ?u64 {
            const now = sampler.executor.clock();
            return if (sampler.executor.clock_fault) null else now;
        }
    };
    const result = await_tx_command(Clock{ .executor = executor }, command_us);
    if (result == .fault) executor.latch_clock_fault();
    return result;
}

/// A time for each way a TX command starts: straight to TX, or CCA first.
const Leads = struct {
    direct: u32,
    chained: u32,

    fn of(self: Leads, chained: bool) u32 {
        return if (chained) self.chained else self.direct;
    }
};

/// TX command to the end of the SFD at the antenna, ±19 µs (esp-openthread.md
/// table 5, "Command to end of SFD at the antenna").
const c6_command_to_sfd: Leads = .{ .direct = 237, .chained = 463 };
const h2_command_to_sfd: Leads = .{ .direct = 242, .chained = 467 };

/// The end of the PHR, which the CSL phase counts from.
pub fn tx_csl_reference(comptime h2: bool, command_us: u64, chained: bool) u64 {
    const sfd = if (h2) h2_command_to_sfd else c6_command_to_sfd;
    return command_us +% (sfd.of(chained) + 32);
}

/// The checks a launch makes before its first preparation pass. Returns the
/// live key, null for an unsecured frame, or `error.Refused`.
fn launch_key(state: *keys.State, plan: *const keys.TxPlan, bytes: []const u8) linksection(".iram1.esp154") error{Refused}!?*keys.Key {
    const csl = if (plan.csl_offset != null) state.csl orelse return error.Refused else null;
    if (csl != null and csl.?.period == 0) return error.Refused;
    // A matched resend cannot edit its authenticated header. Refuse it
    // if that header still advertises a schedule that has been disabled.
    if (plan.resend_counter != null and (state.csl == null or state.csl.?.period == 0)) {
        const header = codec.frame.parse(bytes) catch return error.Refused;
        var ies = header.header_ies;
        while (codec.frame.next_header_ie(&ies) catch return error.Refused) |ie| {
            if (ie.id == codec.frame.csl_ie_id and (ie.bytes.len == 4 or ie.bytes.len == 6)) return error.Refused;
        }
    }
    return if (plan.security != .none) plan.live_key(&state.keys) orelse error.Refused else null;
}

/// One preparation pass: engine off and read back, the CSL IE for a launch
/// at `target`, the counter and seal, then the DMA copy and read-back.
fn prepare_pass(
    state: *keys.State,
    executor: anytype,
    attempt: *Tx,
    plan: *const keys.TxPlan,
    key: ?*keys.Key,
    counter: *?u32,
    dma: *align(4) [128]u8,
    staged: []align(4) u8,
    extended: [8]u8,
    chained: bool,
    target: ?u64,
) linksection(".iram1.esp154") bool {
    const bytes = staged[1 .. staged.len - Radio.fcs_len];
    if (state.csl) |config| if (plan.csl_offset) |offset| {
        const phase = codec.ack.csl_phase(config.period, tx_csl_reference(is_h2, target.?, chained), state.sample_us).?;
        const field = bytes[offset..][0..4];
        std.mem.writeInt(u16, field[0..2], phase, .little);
        std.mem.writeInt(u16, field[2..4], config.period, .little);
    };
    if (key) |slot| {
        if (counter.* == null) {
            const taken = slot.take() orelse return false;
            attempt.taken = taken;
            attempt.counter = taken.counter;
            counter.* = taken.counter;
        }
        std.mem.writeInt(u32, bytes[plan.aux + 1 ..][0..4], counter.*.?, .little);
        if (!executor.seal_frame(&slot.bytes, extended, plan.level, counter.*.?, bytes, plan.payload, plan.mic))
            return false;
    }
    return stage_and_verify(executor, dma, staged);
}

pub fn launch_tx(
    state: *keys.State,
    executor: anytype,
    attempt: *Tx,
    plan: *const keys.TxPlan,
    dma: *align(4) [128]u8,
    staged: []align(4) u8,
    extended: [8]u8,
    chained: bool,
) linksection(".iram1.esp154") bool {
    attempt.sealed = false;
    const key = launch_key(state, plan, staged[1 .. staged.len - Radio.fcs_len]) catch return false;
    const csl = plan.csl_offset != null;
    // No command has occurred between preparations for one launch. Keep
    // the reservation through one reseal and return it if both miss.
    var counter = plan.resend_counter orelse if (!csl) attempt.counter else null;
    for (0..2) |_| {
        executor.clear_security();
        if (!executor.security_disabled()) return false;
        const target = if (csl) executor.clock() +% tx_preparation_lead_us else null;
        if (!prepare_pass(state, executor, attempt, plan, key, &counter, dma, staged, extended, chained, target)) return false;
        switch (executor.launch_tx_command(chained, target)) {
            .issued => {
                attempt.sealed = key != null;
                return true;
            },
            .late => continue,
            .fault => return false,
        }
    }
    return false;
}

/// The launch stage's preparation for a timed TX (esp-openthread.md
/// proposal 6): counter, CSL IE and security as for a launch command, with
/// the CSL phase from the launch tick, and no command. The timed-launch
/// call that follows starts the MAC through TIMER0.
pub fn prepare_timed_tx(
    state: *keys.State,
    executor: anytype,
    attempt: *Tx,
    plan: *const keys.TxPlan,
    dma: *align(4) [128]u8,
    staged: []align(4) u8,
    extended: [8]u8,
    chained: bool,
    tick: u64,
) linksection(".iram1.esp154") bool {
    attempt.sealed = false;
    const key = launch_key(state, plan, staged[1 .. staged.len - Radio.fcs_len]) catch return false;
    var counter = plan.resend_counter orelse attempt.counter;
    executor.clear_security();
    if (!executor.security_disabled()) return false;
    if (!prepare_pass(state, executor, attempt, plan, key, &counter, dma, staged, extended, chained, tick)) return false;
    attempt.sealed = key != null;
    return true;
}

/// Timed TX start skew S (esp-openthread.md table 5): the skew check stops a
/// launch whose `now2` read, in the clock's 1/16 µs ticks, comes later than
/// this after the whole microsecond of `now1`. The TIMER0 start write lies
/// before `now2`, so S also bounds the overflow against the launch tick. An
/// undisturbed launch is charged for its own clock reads and timer writes.
pub const timed_launch_skew_us = 9;
/// The radio interface's `tx_at_lateness_us`: S, plus the count that TIMER0's
/// run is uncertain by (ieee802154-enhanced.md decision 6). Null without the
/// enhanced option.
pub const tx_at_lateness_us: ?u16 = if (enabled) timed_launch_skew_us + 1 else null;
/// Launch margin M: a launch tick less than this after `now1` is refused. It
/// covers the time from TIMER0's start write to the skew path's stop write.
pub const timed_launch_margin_us = 8;
/// The far stage's service up to `now1`, without the frame's preparation.
pub const timed_stage_work_us = 180;
/// Far stage to launch tick: masked service latency, stage work, frame
/// preparation and M (esp-openthread.md table 5).
pub const timed_stage_lead_us = irq_entry_allowance_us + timed_stage_work_us + tx_preparation_lead_us + timed_launch_margin_us;
/// Vendor `IEEE802154_RX_RAMPUP_TIME_US` (ESP-IDF v6.1.1 esp_ieee802154_dev.h); GAP-ramp.
pub const rx_ramp_us = 146;
/// Window service guard: masked service latency and the steps from the
/// interrupt's entry to a window's RX_START.
pub const window_service_guard_us = 164;
/// The radio deadline for a window's start comes this long before it.
pub const window_open_lead_us = rx_ramp_us + window_service_guard_us;
comptime {
    // A successor on another channel ends the open window this early.
    if (window_open_lead_us > Radio.receive_at_handover_us) @compileError("the window open lead is longer than the handover that receive_at allows");
}
/// From a window's end to the close's sample of the MAC: an SFD latched by
/// then is still received (esp-openthread.md proposal 7).
pub const window_close_latency_us = 128;
/// The longest `tx_at_us` ahead of now that `transmit` accepts.
pub const timed_tx_horizon_us: u64 = 1 << 31;

/// Launch tick to the end of the SFD where a receiver of the same chip stamps
/// it (esp-openthread.md table 5, "Launch offset"). The H2 value for direct TX
/// is derived from the CCA→TX one.
const c6_launch_offset: Leads = .{ .direct = 253, .chained = 478 };
const h2_launch_offset: Leads = .{ .direct = 256, .chained = 482 };

pub fn timed_launch_offset_us(comptime h2: bool, chained: bool) u32 {
    return (if (h2) h2_launch_offset else c6_launch_offset).of(chained);
}

/// The call to `transmit` until the frame is queued, with nothing of it in the
/// cache and the flash read as the bootloader set it (esp-openthread.md table 5,
/// "Timed admission").
pub const timed_admission_us = 892;

/// The radio interface's `tx_at_lead_us`: admission, stage lead and the longer
/// launch offset. Null without the enhanced option.
pub fn tx_at_lead_us(comptime h2: bool) ?u16 {
    return if (enabled) timed_admission_us + timed_stage_lead_us + timed_launch_offset_us(h2, true) else null;
}

/// The timed-launch self-test: the image root declares
/// `esp_ieee802154_launch_bench`.
pub const launch_bench = !is_test and enabled and @hasDecl(@import("root"), "esp_ieee802154_launch_bench") and @import("root").esp_ieee802154_launch_bench;

/// The timed-launch measurement: the image root declares
/// `esp_ieee802154_launch_probe`. Only such an image records step times, and
/// only it can raise the skew limit or lengthen the stage lead.
pub const launch_probe = !is_test and enabled and @hasDecl(@import("root"), "esp_ieee802154_launch_probe") and @import("root").esp_ieee802154_launch_probe;

/// Points of the launch stage in the order it passes them.
pub const LaunchMark = enum {
    /// The radio interrupt handler's entry.
    entry,
    /// The far stage is due, after the interrupt's ordinary service.
    service,
    /// The I, R or Rw owner is retired.
    retired,
    /// The MAC is configured as for a launch command.
    configured,
    /// The frame is prepared.
    prepared,
    /// The ETM route is enabled.
    routed,
    /// `now1` is read.
    now1,
    /// The TIMER1 threshold and start are written.
    timer1,
    /// The TIMER0 threshold and start are written.
    timer0,
    /// `now2` is read.
    now2,
};

pub inline fn mark_launch(executor: anytype, comptime point: LaunchMark) void {
    if (@hasDecl(@TypeOf(executor.*), "mark_launch")) executor.mark_launch(point);
}

pub const TimedLaunch = enum {
    /// TIMER0 runs toward the tick with the route enabled.
    armed,
    /// Less than M ahead of `now1`: nothing started, the route is off.
    refused,
    /// A clock fault on `now1`: nothing started, the route is off.
    refused_fault,
    /// The skew check found the overflow latch clear: stopped before the ramp.
    skew_clear,
    /// The skew check found the latch set and issued STOP in the ramp.
    skew_stopped,
    /// A clock fault on `now2`: TIMER0 stopped, the route off, the latch unread.
    skew_fault,
};

/// The timed-launch call (esp-openthread.md proposal 6, steps 1-5), under
/// the executor mask. `terminal_us` is the TIMER1 terminal budget after the
/// tick. Neither timer goes through `arm_timer`: both thresholds come from
/// the one `now1` read.
pub fn timed_launch(executor: anytype, chained: bool, tick: u64, terminal_us: u32, generation: u32) linksection(".iram1.esp154") TimedLaunch {
    executor.launch_route(true, chained);
    mark_launch(executor, .routed);
    const now1 = executor.clock();
    mark_launch(executor, .now1);
    if (executor.clock_fault) {
        executor.launch_route(false, chained);
        return .refused_fault;
    }
    const ahead: i64 = @bitCast(tick -% now1);
    if (ahead < timed_launch_margin_us) {
        executor.launch_route(false, chained);
        return .refused;
    }
    const delay: u32 = @intCast(ahead);
    executor.launch_timers(delay, delay + terminal_us, generation);
    const now2 = executor.clock();
    mark_launch(executor, .now2);
    if (executor.clock_fault) {
        _ = executor.launch_halt(false);
        return .skew_fault;
    }
    // The limit is one in the clock's ticks: whole microseconds would let the
    // last one run on for almost another.
    const span = now2 -% now1;
    const limit = if (@hasDecl(@TypeOf(executor.*), "launch_skew_limit_us")) executor.launch_skew_limit_us() else timed_launch_skew_us;
    if (span < limit or (span == limit and executor.clock_phase() == 0)) return .armed;
    return if (executor.launch_halt(true)) .skew_stopped else .skew_clear;
}

const ScriptedClock = struct {
    start: u64,
    reads_per_us: u64 = 1,
    skip_after: ?u64 = null,
    skip_us: u64 = 0,
    stop_at: ?u64 = null,
    fault_at: ?u64 = null,
    reads: u64 = 0,

    fn read(self: *ScriptedClock) ?u64 {
        defer self.reads += 1;
        var now = self.start + self.reads / self.reads_per_us;
        if (self.stop_at) |stop| now = @min(now, stop);
        if (self.skip_after) |edge| if (now > edge) {
            now += self.skip_us;
        };
        if (self.fault_at) |fault| if (now >= fault) return null;
        return now;
    }
};

test "a timed TX command issues when a clock sample steps over its microsecond" {
    const target: u64 = 1_000;
    var skips: ScriptedClock = .{ .start = target - 3, .skip_after = target - 1, .skip_us = 1 };
    try std.testing.expectEqual(TxCommand.issued, await_tx_command(&skips, target));
    var tolerated: ScriptedClock = .{ .start = target - 3, .skip_after = target - 1, .skip_us = tx_command_late_tolerance_us };
    try std.testing.expectEqual(TxCommand.issued, await_tx_command(&tolerated, target));
    var late: ScriptedClock = .{ .start = target - 3, .skip_after = target - 1, .skip_us = tx_command_late_tolerance_us + 1 };
    try std.testing.expectEqual(TxCommand.late, await_tx_command(&late, target));
    try std.testing.expect(!command_late(target + tx_command_late_tolerance_us, target));
    try std.testing.expect(command_late(target + tx_command_late_tolerance_us + 1, target));
}

test "a timed TX command wait is bounded by time, not by how fast the clock reads" {
    const target: u64 = 1_000;
    const lead = tx_preparation_lead_us;
    // A 160 MHz core reading a register-backed clock in a handful of cycles.
    var fast: ScriptedClock = .{ .start = target - lead, .reads_per_us = 40 };
    try std.testing.expectEqual(TxCommand.issued, await_tx_command(&fast, target));
    var stopped: ScriptedClock = .{ .start = target - lead, .stop_at = target - 10 };
    try std.testing.expectEqual(TxCommand.fault, await_tx_command(&stopped, target));
    var faulted: ScriptedClock = .{ .start = target - lead, .fault_at = target - 1 };
    try std.testing.expectEqual(TxCommand.fault, await_tx_command(&faulted, target));
    var behind: ScriptedClock = .{ .start = target - lead - 1 };
    try std.testing.expectEqual(TxCommand.fault, await_tx_command(&behind, target));
}

test "tx_at_lateness_us is the start skew plus one with the enhanced option and absent without it" {
    if (enabled) {
        try std.testing.expectEqual(@as(?u16, timed_launch_skew_us + 1), tx_at_lateness_us);
    } else try std.testing.expectEqual(@as(?u16, null), tx_at_lateness_us);
}

test "staging copies a frame of any length and finds one changed octet" {
    const Memory = struct {
        fault: ?usize = null,

        pub fn frame_readback_fence(self: *@This(), frame: []u8) void {
            if (self.fault) |at| frame[at] ^= 1;
        }
    };
    var source: [128]u8 align(4) = undefined;
    for (&source, 0..) |*byte, i| byte.* = @truncate(i * 29 + 0x81);
    for (1..129) |len| {
        const staged = source[0..len];
        var dma: [128]u8 align(4) = @splat(0);
        var memory: Memory = .{};
        try std.testing.expect(stage_and_verify(&memory, &dma, staged));
        try std.testing.expectEqualSlices(u8, staged, dma[0..len]);
        for (0..len) |at| {
            memory.fault = at;
            try std.testing.expect(!stage_and_verify(&memory, &dma, staged));
        }
    }
}
