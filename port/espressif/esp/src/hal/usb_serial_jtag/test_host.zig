//! Deterministic FIFO/host seam; only selected by host unit tests.
const counter = @import("../systimer_read.zig");
const std = @import("std");
const Absolute = @import("microzig").drivers.time.Absolute;

pub var int_raw: u32 = 0;
pub var int_ena: u32 = 0;
pub var handler: ?*const fn () void = null;
pub var handler_runs: usize = 0;
pub var handler_service_runs: usize = 0;
pub var pended = false;
pub var before_source_status: ?*const fn () void = null;
pub var after_source_status: ?*const fn () void = null;
pub var frames = true;
pub var tokens = true;
/// Omit the drain edge when testing a revision where EMPTY latched early.
pub var latch_empty_on_drain = true;
pub var after_recommit: ?*const fn () void = null;
pub var after_commit: ?*const fn () void = null;
pub var after_drain: ?*const fn () void = null;
pub var pads_enabled = true;
/// A live radio lifecycle, as analog.sleep_blocked() reports it on the C6.
pub var radio_active = false;
/// Whether the caller was masked at the last radio check.
pub var radio_checked_masked: ?bool = null;
pub var after_status: ?*const fn () void = null;
pub var after_clear: ?*const fn (u32) void = null;
pub var after_unmask: ?*const fn () void = null;
pub var after_byte: ?*const fn () void = null;
pub const ServiceWrite = enum { byte, wr_done };
pub var before_service_write: ?*const fn (ServiceWrite) void = null;
var running_handler = false;
pub var higher_handler = false;
pub var after_pend: ?*const fn (bool) void = null;
var last_poll: ?u64 = null;

pub var never_latches = false;
pub var latch_requests: usize = 0;
var clock_state: counter.State = .{};

const NeverLatches = struct {
    pub fn request(_: @This()) void {
        latch_requests += 1;
    }

    pub fn valid(_: @This()) bool {
        return false;
    }

    pub fn low(_: @This()) u32 {
        return 0;
    }

    pub fn high(_: @This()) u20 {
        return 0;
    }
};
var bytes: [16384]u8 = undefined;
var lengths: [16384]u8 = undefined;
var len: usize = 0;
var packet_len: usize = 0;
var ready_at: u64 = 0;
var committed = false;
var commit_stuck = false;
var now: u64 = 0;
var critical_depth: usize = 0;
pub var preemption: ?struct { at_us: u64, run: *const fn () void } = null;
pub var latency_us: u64 = 0;
pub var time_reads_left: ?usize = null;
var reading = true;
pub var masked = false;
pub var stall_commit = false;
pub var stall_packet: ?usize = null;
pub var stuck_at_boot = false;
pub var enumerating = false;
pub var bus_reset_at_us: ?u64 = null;
pub var fifo_accesses: usize = 0;
pub var mask_entries: usize = 0;
pub var status_reads: usize = 0;
pub var byte_writes: usize = 0;
pub var wr_done_writes: usize = 0;
pub var packet_count: usize = 0;
pub var packets_read: usize = 0;
pub var last_commit_us: u64 = 0;
pub var recommits: usize = 0;
pub var last_recommit_raw: u32 = 0;
pub fn reset() void {
    len = 0;
    handler = null;
    handler_runs = 0;
    handler_service_runs = 0;
    pended = false;
    before_source_status = null;
    after_source_status = null;
    frames = true;
    tokens = true;
    latch_empty_on_drain = true;
    after_recommit = null;
    after_commit = null;
    after_drain = null;
    pads_enabled = true;
    radio_active = false;
    radio_checked_masked = null;
    after_status = null;
    after_byte = null;
    before_service_write = null;
    after_clear = null;
    after_unmask = null;
    running_handler = false;
    higher_handler = false;
    after_pend = null;
    last_poll = null;
    reset_controller();
    now = 0;
    critical_depth = 0;
    preemption = null;
    latency_us = 0;
    time_reads_left = null;
    never_latches = false;
    latch_requests = 0;
    clock_state = .{};
    reading = true;
    masked = false;
    stall_packet = null;
    stall_commit = false;
    enumerating = false;
    bus_reset_at_us = null;
    fifo_accesses = 0;
    mask_entries = 0;
    status_reads = 0;
    byte_writes = 0;
    wr_done_writes = 0;
    packet_count = 0;
    packets_read = 0;
    last_commit_us = 0;
    recommits = 0;
    last_recommit_raw = 0;
}
pub fn reset_controller() void {
    int_raw = 0;
    int_ena = 0;
    packet_len = 0;
    ready_at = 0;
    committed = false;
    commit_stuck = false;
    stuck_at_boot = false;
}
pub fn output() []const u8 {
    return bytes[0..len];
}
pub fn packet_lengths() []const u8 {
    return lengths[0..packets_read];
}
pub fn get_time_since_boot() Absolute {
    if (never_latches)
        return .from_us(clock_state.read(interrupt, NeverLatches{}, .unit0) / counter.ticks_per_us);
    return sample_clock();
}

pub fn get_time_since_boot_for_panic() Absolute {
    if (never_latches) {
        advance(1);
        return .from_us(clock_state.read_or_fallback(interrupt, NeverLatches{}) / counter.ticks_per_us);
    }
    return sample_clock();
}

fn sample_clock() Absolute {
    // A preemption at the sampling boundary can delay returning the sample.
    if (time_reads_left) |*left| {
        if (left.* == 0) @panic("fake USB logger clock read budget exhausted");
        left.* -= 1;
    }
    const sampled = now + 10;
    advance(10);
    return .from_us(@as(u48, @truncate(sampled)));
}
pub fn clock_us() u64 {
    return now;
}
pub fn clear_interrupts(bits: u32) void {
    int_raw &= ~bits;
    if (after_clear) |hook| hook(bits);
}

pub fn bus_reset() void {
    int_raw |= 1 << 9;
    if (committed or stuck_at_boot) int_raw |= 1 << 3;
    committed = false;
    commit_stuck = false;
    stuck_at_boot = false;
    packet_len = 0;
}

fn latch_events(previous: u64) void {
    if (bus_reset_at_us) |at| {
        if (now >= at) {
            bus_reset_at_us = null;
            bus_reset();
        }
    }
    if (frames and now / 1000 != previous / 1000) int_raw |= 1 << 1;
    // Under service, model one poll per frame. Call-driven tests also use
    // clock samples to model a token appearing during a synchronous wait.
    const poll = if (handler == null) now else now / 1000;
    if (tokens and reading and !enumerating and pads_enabled and (last_poll == null or poll != last_poll.?)) {
        last_poll = poll;
        int_raw |= 1 << 8;
    }
}

pub fn run_source_hook(slot: *?*const fn () void) void {
    const hook = slot.* orelse return;
    slot.* = null;
    hook();
}

fn dispatch() void {
    const call = handler orelse return;
    if (caller_masked() or running_handler) return;
    running_handler = true;
    defer running_handler = false;
    var budget: usize = 256;
    while (pended or int_raw & int_ena != 0) {
        if (budget == 0) @panic("USB logger interrupt storm");
        budget -= 1;
        handler_runs += 1;
        call();
    }
}

pub fn set_reading(active: bool) void {
    if (active and !reading) last_poll = null;
    reading = active;
    latch_events(now);
    consume();
    dispatch();
}
pub fn advance(us: u64) void {
    const previous = now;
    const end = now + us;
    if (preemption) |event| {
        if (!masked and !higher_handler and critical_depth == 0 and event.at_us <= end) {
            now = @max(now, event.at_us);
            consume();
            preemption = null;
            higher_handler = true;
            event.run();
            higher_handler = false;
        }
    }
    now = @max(now, end);
    latch_events(previous);
    consume();
    dispatch();
}
pub fn full() bool {
    fifo_accesses += 1;
    status_reads += 1;
    const value = stuck_at_boot or committed;
    if (after_status) |hook| {
        after_status = null;
        hook();
    }
    return value;
}
fn consume() void {
    if (!committed or commit_stuck or !reading or !pads_enabled or now < ready_at) return;
    @memcpy(bytes[len..][0..packet_len], packet[0..packet_len]);
    len += packet_len;
    lengths[packets_read] = @intCast(packet_len);
    packet_len = 0;
    committed = false;
    packets_read += 1;
    if (latch_empty_on_drain) int_raw |= 1 << 3;
    if (after_drain) |hook| hook();
}
pub fn observe_service_write(kind: ServiceWrite) void {
    if (before_service_write) |hook| hook(kind);
}

pub fn flush() void {
    wr_done_writes += 1;
    commit();
}

fn commit() void {
    fifo_accesses += 1;
    stuck_at_boot = false;
    if (committed) {
        recommits += 1;
        last_recommit_raw = int_raw;
        last_commit_us = now;
        if (commit_stuck and !enumerating and !stall_commit) {
            commit_stuck = false;
            ready_at = now + latency_us;
            consume();
        }
        if (after_recommit) |hook| {
            after_recommit = null;
            hook();
        }
        return;
    }
    committed = true;
    commit_stuck = enumerating or stall_commit;
    packet_count += 1;
    last_commit_us = now;
    ready_at = now + if (stall_packet == packet_count) @as(u64, 10_000) else latency_us;
    if (after_commit) |hook| {
        after_commit = null;
        hook();
    }
    consume();
}
var packet: [64]u8 = undefined;
pub fn write(byte: u8) void {
    fifo_accesses += 1;
    byte_writes += 1;
    std.debug.assert(!committed);
    packet[packet_len] = byte;
    packet_len += 1;
    if (packet_len == 64) commit();
    if (after_byte) |hook| {
        after_byte = null;
        hook();
    }
}
pub const interrupt = struct {
    pub const CriticalSection = struct {
        pub fn leave(_: @This()) void {
            critical_depth -= 1;
            if (critical_depth == 0 and !masked) {
                if (after_unmask) |hook| hook();
            }
            dispatch();
        }
    };
    pub fn enter_critical_section() CriticalSection {
        mask_entries += 1;
        critical_depth += 1;
        return .{};
    }
};

pub fn caller_masked() bool {
    return masked or critical_depth != 0 or running_handler or higher_handler;
}

pub fn set_pending(pending: bool) void {
    pended = pending;
    if (after_pend) |hook| hook(pending);
}

pub fn globally_masked() bool {
    return masked or critical_depth != 0;
}
