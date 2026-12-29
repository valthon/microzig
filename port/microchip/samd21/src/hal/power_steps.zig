//! The order of the steps of a sleep. See docs/design/samd21-low-power.md. `io` makes the accesses, so that host tests can
//! run it on a model.

pub const Mode = enum {
    /// Idle 0. Only the CPU stands still.
    idle,
};

pub const Error = error{
    /// Called from a handler or with interrupts masked.
    NotForeground,
    /// A sleep with `until` needs the RTC. `rtc.init` has not succeeded, or its clock does not answer.
    RtcNotRunning,
};

pub const Slept = struct {
    /// Why the call has ended. If several reasons apply, it is the first one here.
    reason: enum {
        /// The guard said so.
        ready,
        /// `until` has come.
        deadline,
        /// Something else has ended the sleep: an interrupt, whose handler has run, or a WFI that has ended without one.
        interrupt,
    },
    /// Of the last WFI, null if there was none. An interrupt that was already pending ends it at once.
    depth: ?Mode,
};

/// With less than this left the CPU does not sleep, since setting the compare takes about as long.
pub const min_idle_us = 1_000;

/// SysTick's period with every clock.
const wrap_us = 1 << 18;

pub fn sleep(io: anytype, until: ?u64, guard: anytype) Error!Slept {
    if (!io.is_foreground()) return error.NotForeground;
    if (until != null and !io.rtc_is_running()) return error.RtcNotRunning;
    var depth: ?Mode = null;
    while (true) {
        var has_end = false;
        if (until) |end| {
            const now = io.now();
            if (end -| now < min_idle_us) {
                while (true) {
                    if (guard.ready()) return .{ .reason = .ready, .depth = depth };
                    if (io.now() >= end) return .{ .reason = .deadline, .depth = depth };
                }
            }
            if (is_before_wrap(now, end)) has_end = set_end(io, end) catch return error.RtcNotRunning;
        }

        const cs = io.enter_critical_section();
        defer cs.leave();
        defer if (has_end) io.clear_sleep_end();
        if (guard.ready()) return .{ .reason = .ready, .depth = depth };
        if (until) |end| {
            const now = io.now();
            if (now >= end) return .{ .reason = .deadline, .depth = depth };
            // The compare has come already, or the time has moved into the period of SysTick that ends after `end`.
            if (if (has_end) !io.has_sleep_end() else is_before_wrap(now, end)) continue;
        }
        io.wait_for_interrupt();
        depth = .idle;
        const goes_on = io.is_only_early_compare();
        if (until) |end| {
            if (io.now() >= end) return .{ .reason = .deadline, .depth = depth };
        }
        if (!goes_on) return .{ .reason = .interrupt, .depth = depth };
    }
}

/// Otherwise SysTick ends the sleep before the compare.
fn is_before_wrap(now: u64, end: u64) bool {
    return end / wrap_us == now / wrap_us;
}

/// False if handlers have run until `end`. The compare is early by as much as the RTC may be faster than its slowest
/// rate and by the age of the count, never late.
fn set_end(io: anytype, end: u64) !bool {
    const stamp = try io.stamp();
    const now = stamp.cycles / io.cycles_per_us();
    if (now >= end) return false;
    try io.set_sleep_end(stamp.count + (end - now) * io.slowest_rate() / 1_000_000_000);
    return true;
}
