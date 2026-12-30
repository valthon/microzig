//! The order of the steps of a sleep. See docs/design/samd21-low-power.md. `io` makes the accesses, so that host tests can
//! run it on a model. "ER" is the errata DS80000760M.
const std = @import("std");
pub const Holds = @import("power_holds.zig").Holds;

pub const Mode = enum {
    /// Idle 0. Only the CPU stands still.
    idle,
    /// Only the RTC, the watchdog and the detection of pin levels go on. RAM and registers keep their content.
    standby,
};

pub const Error = error{
    /// Called from a handler or with interrupts masked.
    NotForeground,
    /// A sleep with `until`, and every standby, needs the RTC. `rtc.init` has not succeeded, or its clock does not answer.
    RtcNotRunning,
};

pub const Slept = struct {
    /// Why the call has ended. If several reasons apply, it is the first one here.
    reason: enum {
        /// The guard said so.
        ready,
        /// A line of `eic.attach_wake` had its level.
        pin,
        /// `until` has come.
        deadline,
        /// Something else has ended the sleep: an interrupt, whose handler has run, or a WFI that has ended without one.
        interrupt,
    },
    /// Of the last WFI, null if there was none. It is what the chip was asked for. An interrupt that was already pending
    /// ends either at once.
    depth: ?Mode,
    /// The lines of `eic.attach_wake` whose level has ended the sleep, or was there when it ended.
    lines: u16 = 0,
    /// Why the last WFI of a requested standby was an idle. Empty otherwise.
    held_by: Holds = .{},

    fn because(slept: Slept, reason: @FieldType(Slept, "reason")) Slept {
        var result = slept;
        result.reason = reason;
        return result;
    }
};

/// With less than this left the CPU does not sleep, since setting the compare takes about as long.
pub const min_idle_us = 1_000;

/// With less than this left a standby is an idle. Setting the compare and the way back take up to 1.2 ms.
pub const min_standby_us = 2_000;

/// How long one call waits in all for a write to the watchdog. The longest one takes 7.5 ms.
pub const watchdog_wait_us = 10_000;

/// SysTick's period with every clock.
const wrap_us = 1 << 18;

/// The RTC's count wraps before, which ends a sleep. It keeps the products below 2^64.
const longest_us = 1 << 38;

pub fn sleep(io: anytype, comptime mode: Mode, until: ?u64, guard: anytype) Error!Slept {
    if (!io.is_foreground()) return error.NotForeground;
    if ((until != null or mode == .standby) and !io.rtc_is_running()) return error.RtcNotRunning;
    var slept: Slept = .{ .reason = .interrupt, .depth = null };
    var watchdog_left_us: u64 = watchdog_wait_us;
    // What only this function finds, and keeps the sleep at idle.
    var found: Holds = .{};
    while (true) {
        if (until) |end| {
            const left = end -| io.now();
            if (left < min_idle_us) {
                while (true) {
                    if (guard.ready()) return slept.because(.ready);
                    if (io.now() >= end) return slept.because(.deadline);
                }
            }
            found.too_short = left < min_standby_us;
        }
        var depth: Mode = .idle;
        if (mode == .standby) {
            if (!io.holds().with(found).any()) depth = .standby;
            if (depth == .standby and io.watchdog_is_busy()) {
                const began = io.now();
                while (true) {
                    if (guard.ready()) return slept.because(.ready);
                    const now = io.now();
                    if (until) |end| if (now >= end) return slept.because(.deadline);
                    if (!io.watchdog_is_busy()) break;
                    if (now - began >= watchdog_left_us) {
                        found.watchdog = true;
                        break;
                    }
                }
                watchdog_left_us -|= io.now() - began;
                continue;
            }
        }
        var has_end = false;
        if (until) |end| {
            if (depth == .standby or is_before_wrap(io, io.now(), end)) {
                has_end = set_end(io, depth, end) catch return error.RtcNotRunning;
                if (!has_end) continue;
            }
        }
        const before = if (depth == .standby) io.stamp() catch {
            if (has_end) io.clear_sleep_end();
            return error.RtcNotRunning;
        } else undefined;

        const cs = io.enter_critical_section();
        defer cs.leave();
        defer if (has_end) io.clear_sleep_end();
        if (guard.ready()) return slept.because(.ready);
        if (until) |end| {
            const now = io.now();
            if (now >= end) return slept.because(.deadline);
            // The compare has come already, or the time has moved into the period of SysTick that ends after `end`.
            if (if (has_end) !io.has_sleep_end() else is_before_wrap(io, now, end)) continue;
        }
        var held_by: Holds = .{};
        if (mode == .standby) {
            // A handler can have changed it, also by a write to the watchdog.
            held_by = io.holds().with(found);
            if (held_by.any() != (depth == .idle)) continue;
            if (depth == .standby and io.watchdog_is_busy()) continue;
        }
        io.arm_wake_lines();
        if (depth == .standby and !stop_systick(io)) {
            const lines = io.take_wake_lines();
            if (lines == 0) continue;
            slept.lines = lines;
            return slept.because(.pin);
        }
        io.wait_for_interrupt(depth);
        slept.depth = depth;
        slept.held_by = held_by;
        var has_failed = false;
        if (depth == .standby) {
            start_systick(io);
            if (io.stamp()) |after| {
                io.advance(missed_us(before, after, io.fastest_rate(), io.cycles_per_us()));
            } else |_| has_failed = true;
        }
        const goes_on = io.is_only_early_compare();
        const has_come = if (until) |end| io.now() >= end else false;
        slept.lines = io.take_wake_lines();
        if (has_failed) return error.RtcNotRunning;
        if (slept.lines != 0) return slept.because(.pin);
        if (has_come) return slept.because(.deadline);
        if (!goes_on) return slept.because(.interrupt);
    }
}

/// Otherwise SysTick ends an idle before the compare.
fn is_before_wrap(io: anytype, now: u64, end: u64) bool {
    const offset = io.time_offset();
    return (end - offset) / wrap_us == (now - offset) / wrap_us;
}

/// False if handlers have run until `end`. For an idle the compare is early by as much as the RTC may be faster than its
/// slowest rate and by the age of the count, never late. For a standby `hal.time` has gained enough when it comes.
fn set_end(io: anytype, depth: Mode, end: u64) !bool {
    const stamp = try io.stamp();
    const now = stamp.cycles / io.cycles_per_us();
    if (now >= end) return false;
    const left: u64 = @min(end - now, longest_us);
    const ticks = switch (depth) {
        .idle => left * io.slowest_rate() / 1_000_000_000,
        // `missed_us` takes one off, and rounds down.
        .standby => (left * io.fastest_rate() + 999_999_999) / 1_000_000_000 + 2,
    };
    try io.set_sleep_end(stamp.count + ticks);
    return true;
}

/// ER 1.5.7: no interrupt of SysTick may meet the entry into Standby. False if one is pending, whose wrap the handler has
/// to count first.
fn stop_systick(io: anytype) bool {
    _ = io.take_wrap();
    io.set_wrap_interrupt(false);
    if (!io.is_wrap_pending()) return true;
    io.set_wrap_interrupt(true);
    return false;
}

/// SysTick stands still in Standby, but not before and after it, nor with a debugger.
fn start_systick(io: anytype) void {
    io.set_wrap_interrupt(true);
    // With the interrupt pending the handler counts it.
    if (io.take_wrap() and !io.is_wrap_pending()) io.count_wrap();
}

/// What SysTick has missed at least between two stamps, in microseconds.
fn missed_us(before: anytype, after: @TypeOf(before), fastest_rate: u32, cycles_per_us: u32) u64 {
    // Both counts are some ticks old. One tick is for ages that differ by one. Two wraps of the count are the most that a stamp can show.
    const ticks: u64 = @min((after.count -| before.count) -| 1, 1 << 33);
    const passed = ticks * 1_000_000_000 / fastest_rate;
    // From the synchronization of the count on, not from the time that was read after it. `hal.time` can have lost a period in between, if a
    // handler has masked interrupts for so long.
    const cycles = after.cycles -| before.cycles + before.delay;
    return passed -| (cycles + cycles_per_us - 1) / cycles_per_us;
}

test "the time that SysTick has missed is never more than what has passed" {
    const Stamp = struct { count: u64, cycles: u64, delay: u64 };
    const expect = std.testing.expect;
    const fastest = 38_011_000;
    for ([_]u64{ 0, 1, 2, 3, 100, 38_011, 1 << 32, 1 << 33 }) |ticks| for ([_]u32{ 8, 48 }) |mhz| for ([_]u64{ 0, 1, 47, 48, 5_000 }) |cycles| for ([_]u64{ 0, 960 }) |delay| {
        const before: Stamp = .{ .count = 1 << 40, .cycles = 1 << 50, .delay = delay };
        const after: Stamp = .{ .count = before.count + ticks, .cycles = before.cycles + cycles, .delay = 0 };
        const missed = missed_us(before, after, fastest, mhz);
        // Both sides in units of 1 / (rate * mhz). The first stamp can be at the end of its tick, and the second one at the
        // start.
        const passed = @as(u128, ticks) * 1_000_000_000 * mhz;
        const least = @as(u128, ticks -| 1) * 1_000_000_000 * mhz;
        if (missed != 0) try expect(@as(u128, missed * mhz + cycles + delay) * fastest <= least);
        // Two ticks and two microseconds are the most that the bound costs.
        try expect(@as(u128, missed * mhz + cycles + delay + 2 * mhz) * fastest + 2_000_000_000 * @as(u128, mhz) >= passed);
        try std.testing.expectEqual(0, missed_us(after, before, fastest, mhz));
    };
}
