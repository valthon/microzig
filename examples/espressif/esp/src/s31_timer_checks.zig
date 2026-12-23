//! No-wire TIMG qualification on the Waveshare ESP32-S31-Zero: both timers of
//! one group against SYSTIMER, one-shot and periodic alarms with IRQ delivery,
//! snapshot timeout, sibling isolation and the group-reset watchdog policy.
const microzig = @import("microzig");
const timer = microzig.hal.timer;
const irq = microzig.cpu.interrupt;
const systimer = microzig.hal.systimer;

pub fn Checks(comptime id: timer.GroupId, comptime t0_line: microzig.cpu.Interrupt, comptime t1_line: microzig.cpu.Interrupt) type {
    return struct {
        const G = timer.Group(id);
        const regs = switch (id) {
            .timg0 => microzig.chip.peripherals.TIMG0,
            .timg1 => microzig.chip.peripherals.TIMG1,
        };
        var group: G = .{};

        pub const t0_handler = G.timer0_interrupt_handler;
        pub const t1_handler = G.timer1_interrupt_handler;

        pub const Result = struct {
            passed: bool = false,
            stage: []const u8 = "claim",
            /// TIMG ticks and SYSTIMER microseconds over the same free-run window.
            counted: [2]u64 = .{ 0, 0 },
            reference_us: [2]u64 = .{ 0, 0 },
            periodic_alarms: [2]u32 = .{ 0, 0 },
            one_shot_overshoot: [2]u64 = .{ 0, 0 },
        };

        fn now_us() ?u64 {
            const ticks = systimer.unit(0).try_read() catch return null;
            return ticks / systimer.ticks_per_us();
        }

        // Independent of SYSTIMER: successful snapshots may still be frozen.
        const wait_poll_limit = 10_000_000;

        fn wait_us(us: u64) bool {
            const start = now_us() orelse return false;
            for (0..wait_poll_limit) |_| {
                const now = now_us() orelse return false;
                if (now -% start >= us) return true;
            }
            return false;
        }

        fn wait_completion(t: timer.Timer, timeout_us: u64) ?timer.Completion {
            const start = now_us() orelse return null;
            for (0..wait_poll_limit) |_| {
                const completion = group.poll(t) catch return null;
                const now = now_us() orelse return null;
                if (now -% start >= timeout_us) return null;
                if (completion) |value| return value;
            }
            return null;
        }

        /// Wait for the alarm ISR to run without servicing the timer: a
        /// `poll` or `status` acknowledges a latched alarm, and one that
        /// wins the race with the interrupt entry leaves no ISR to count.
        fn wait_interrupt(t: timer.Timer, seen: u32, timeout_us: u64) bool {
            const start = now_us() orelse return false;
            for (0..wait_poll_limit) |_| {
                if ((group.interrupts_seen(t) catch return false) > seen) return true;
                const now = now_us() orelse return false;
                if (now -% start >= timeout_us) return false;
            }
            return false;
        }

        fn expect_error(result: anytype, expected: anyerror) bool {
            if (result) |_| return false else |err| return err == expected;
        }

        fn cleanup() bool {
            var clean = true;
            for ([_]timer.Timer{ .t0, .t1 }) |t| {
                // A timer this check already released reports Unavailable.
                group.stop(t, 10_000, 100_000) catch |err| {
                    if (err != error.Unavailable) clean = false;
                };
                _ = group.poll(t) catch |err| {
                    if (err != error.Unavailable) clean = false;
                };
                group.deinit(t) catch {
                    clean = false;
                };
            }
            return clean;
        }

        pub fn run() Result {
            if (!expect_error(group.read(.t0, 1000, 1000), error.Unavailable)) return .{ .stage = "off_read" };
            if (!expect_error(group.start(.t1), error.Unavailable)) return .{ .stage = "off_start" };
            const watchdog_before = regs.WDTCONFIG0.raw;
            group.claim(.t0, t0_line) catch |err| return .{ .stage = @errorName(err) };
            group.claim(.t1, t1_line) catch |err| {
                group.deinit(.t0) catch return .{ .stage = "cleanup_retained" };
                return .{ .stage = @errorName(err) };
            };
            const enabled = irq.globally_enabled();
            const threshold = irq.get_priority_threshold();
            irq.set_priority_threshold(.zero);
            irq.enable_interrupts();
            defer {
                if (!enabled) irq.disable_interrupts();
                irq.set_priority_threshold(threshold);
            }
            var result: Result = .{};
            // Claim gates the group without a reset: the watchdog word is untouched.
            if (regs.WDTCONFIG0.raw != watchdog_before) {
                result.stage = "claim_touched_watchdog";
            } else {
                run_claimed(&result);
            }
            if (!cleanup()) {
                result.passed = false;
                result.stage = "cleanup_retained";
            }
            return result;
        }

        fn run_claimed(result: *Result) void {
            if (!expect_error(group.claim(.t0, null), error.Busy)) return fail(result, "double_claim");
            for ([_]timer.Timer{ .t0, .t1 }) |t| {
                group.configure(t, .{}) catch return fail(result, "configure");
                const rate = group.rate_hz(t) catch return fail(result, "rate");
                if (rate != 1_000_000) return fail(result, "rate_value");
                if ((group.read(t, 1000, 1000) catch return fail(result, "ready_read")) != 0) return fail(result, "initial_count");
            }
            // Both timers free-run against SYSTIMER over the same window.
            const g0 = group.start(.t0) catch return fail(result, "free_start");
            _ = group.start(.t1) catch return fail(result, "free_start_t1");
            if (!expect_error(group.start(.t0), error.Busy)) return fail(result, "busy_start");
            if (!expect_error(group.set_alarm(.t0, .{ .target = 10 }), error.Busy)) return fail(result, "busy_alarm");
            if (!expect_error(group.configure(.t0, .{}), error.Busy)) return fail(result, "busy_configure");
            const begin_us = now_us() orelse return fail(result, "systimer");
            var begin: [2]timer.Count = undefined;
            for ([_]timer.Timer{ .t0, .t1 }, 0..) |t, i| begin[i] = group.read(t, 1000, 100_000) catch return fail(result, "active_read");
            if (!wait_us(5000)) return fail(result, "systimer_wait");
            var end: [2]timer.Count = undefined;
            for ([_]timer.Timer{ .t0, .t1 }, 0..) |t, i| end[i] = group.read(t, 1000, 100_000) catch return fail(result, "active_read_end");
            const end_us = now_us() orelse return fail(result, "systimer");
            for (0..2) |i| {
                result.counted[i] = timer.elapsed(begin[i], end[i]);
                result.reference_us[i] = end_us -% begin_us;
                // 1 MHz counter versus SYSTIMER µs: allow 1% plus read skew.
                const reference = result.reference_us[i];
                const delta = if (result.counted[i] > reference) result.counted[i] - reference else reference - result.counted[i];
                if (delta > reference / 100 + 50) return fail(result, "rate_vs_systimer");
            }
            group.stop(.t0, 10_000, 100_000) catch return fail(result, "free_stop");
            const free = (group.poll(.t0) catch return fail(result, "free_poll")) orelse return fail(result, "free_completion");
            if (free.generation != g0 or free.outcome != .stopped or free.alarms != 0) return fail(result, "free_outcome");
            const frozen = free.count orelse return fail(result, "free_count");
            if (frozen < end[0]) return fail(result, "free_count_value");
            if ((group.read(.t0, 1000, 1000) catch return fail(result, "stopped_read")) != frozen) return fail(result, "not_frozen");
            // Stopping timer 0 left timer 1 running.
            if ((group.status(.t1) catch return fail(result, "sibling_status")) != .active) return fail(result, "sibling_stopped");
            group.stop(.t1, 10_000, 100_000) catch return fail(result, "free_stop_t1");
            _ = (group.poll(.t1) catch return fail(result, "free_poll_t1")) orelse return fail(result, "free_completion_t1");

            for ([_]timer.Timer{ .t0, .t1 }, 0..) |t, i| {
                const sibling: timer.Timer = if (t == .t0) .t1 else .t0;
                // Sibling free-runs throughout and must stay active.
                _ = group.start(sibling) catch return fail(result, "sibling_start");
                // One-shot alarm 500 µs ahead, delivered by IRQ.
                const seen = group.interrupts_seen(t) catch return fail(result, "isr_count");
                const now = group.read(t, 1000, 100_000) catch return fail(result, "oneshot_read");
                const delay_ticks = group.ticks_from_us(t, 500) catch return fail(result, "oneshot_ticks");
                const target = timer.target_after(now, delay_ticks) catch return fail(result, "oneshot_target");
                group.set_alarm(t, .{ .target = target }) catch return fail(result, "oneshot_alarm");
                const generation = group.start(t) catch return fail(result, "oneshot_start");
                if (!wait_interrupt(t, seen, 100_000)) return fail(result, "oneshot_irq");
                const shot = wait_completion(t, 100_000) orelse return fail(result, "oneshot_completion");
                if (shot.generation != generation or shot.outcome != .alarm or shot.alarms != 1) return fail(result, "oneshot_outcome");
                const count = shot.count orelse return fail(result, "oneshot_count");
                if (count < target) return fail(result, "oneshot_early");
                result.one_shot_overshoot[i] = count - target;
                if ((group.poll(t) catch return fail(result, "oneshot_poll")) != null) return fail(result, "oneshot_duplicate");
                if ((group.status(sibling) catch return fail(result, "sibling_status")) != .active) return fail(result, "sibling_disturbed");

                // Periodic alarm every 200 µs, reloading to 0; stop ends it.
                group.configure(t, .{}) catch return fail(result, "periodic_configure");
                const period_ticks = group.ticks_from_us(t, 200) catch return fail(result, "periodic_ticks");
                group.set_alarm(t, .{ .target = period_ticks, .mode = .periodic, .reload = 0 }) catch return fail(result, "periodic_alarm");
                const periodic_seen = group.interrupts_seen(t) catch return fail(result, "isr_count");
                const periodic = group.start(t) catch return fail(result, "periodic_start");
                if (!wait_us(2000)) return fail(result, "periodic_wait");
                if ((group.status(t) catch return fail(result, "periodic_status")) != .active) return fail(result, "periodic_terminated");
                const within = group.read(t, 1000, 100_000) catch return fail(result, "periodic_read");
                if (within > period_ticks) return fail(result, "periodic_no_reload");
                group.stop(t, 10_000, 100_000) catch return fail(result, "periodic_stop");
                const stopped = (group.poll(t) catch return fail(result, "periodic_poll")) orelse return fail(result, "periodic_completion");
                result.periodic_alarms[i] = stopped.alarms;
                if (stopped.generation != periodic or stopped.outcome != .stopped or stopped.alarms < 3) return fail(result, "periodic_outcome");
                if ((group.interrupts_seen(t) catch return fail(result, "isr_count")) - periodic_seen < 3) return fail(result, "periodic_irq");
                group.set_alarm(t, null) catch return fail(result, "alarm_clear");

                group.stop(sibling, 10_000, 100_000) catch return fail(result, "sibling_stop");
                _ = (group.poll(sibling) catch return fail(result, "sibling_poll")) orelse return fail(result, "sibling_completion");
            }

            if (!snapshot_timeout()) return fail(result, "snapshot_timeout");

            // Group reset is refused while the sibling is claimed, then allowed
            // once timer 1 is released; it leaves the flash-boot watchdog off.
            if (!expect_error(group.recover(.t0), error.Failed)) return fail(result, "shared_recover");
            group.deinit(.t1) catch return fail(result, "release_t1");
            group.configure(.t0, .{ .initial = 1234 }) catch return fail(result, "recover_configure");
            group.recover(.t0) catch return fail(result, "recover");
            const watchdog = regs.WDTCONFIG0.read();
            if (watchdog.WDT_FLASHBOOT_MOD_EN != 0 or watchdog.WDT_EN != 0) return fail(result, "watchdog_after_reset");
            if ((group.read(.t0, 1000, 1000) catch return fail(result, "recovered_read")) != 1234) return fail(result, "recovered_config");
            group.claim(.t1, t1_line) catch return fail(result, "reclaim_t1");
            result.passed = true;
            result.stage = "done";
        }

        /// Gate timer 0's counter clock so TxUPDATE cannot complete; the bounded
        /// read must report SnapshotTimeout and the next read with the clock
        /// restored must succeed. Test fixture only: the driver owns this field.
        fn snapshot_timeout() bool {
            const clock = switch (id) {
                .timg0 => &microzig.chip.peripherals.HP_SYS_CLKRST.TIMERGRP0_CTRL0,
                .timg1 => &microzig.chip.peripherals.HP_SYS_CLKRST.TIMERGRP1_CTRL0,
            };
            const field = switch (id) {
                .timg0 => "REG_TIMERGRP0_T0_CLK_EN",
                .timg1 => "REG_TIMERGRP1_T0_CLK_EN",
            };
            const gate: u32 = @as(u32, 1) << @bitOffsetOf(@TypeOf(clock.read()), field);
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                clock.raw &= ~gate;
            }
            const timed_out = expect_error(group.read(.t0, 200, 1_000_000), error.SnapshotTimeout);
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                clock.raw |= gate;
            }
            _ = group.read(.t0, 1000, 100_000) catch return false;
            return timed_out;
        }

        fn fail(result: *Result, stage: []const u8) void {
            result.stage = stage;
        }
    };
}
