const microzig = @import("microzig");
const hal = microzig.hal;
const lp = hal.lp_companion;
const profile = @import("lp_deep_profile.zig");
const p = microzig.chip.peripherals;
const commands = profile.command;

pub const lp_deep_companion = true;
pub const microzig_options: microzig.Options = .{ .hal = .{
    .lp_companion_descriptor = profile.descriptor,
} };
pub const panic = lp.panic;
pub const lp_companion_bench_trace = if (profile.variant == .recovery_canary) profile.CanaryTrace else struct {};
comptime {
    microzig.export_startup();
    @export(&illegal, .{ .name = "lp_bench_illegal" });
}

extern fn lp_bench_illegal() noreturn;
extern const lp_companion_panic_pc: u8;

pub const lp_companion_bench = struct {
    pub fn on_gpio_capture(pins: u8) void {
        if (comptime profile.variant == .independent_wake) {
            if (pins & 4 != 0) profile.boundary_gpio_captures.* +%= 1;
        }
    }

    pub fn on_irq(sources: u6) void {
        // During UART tests target 1 is reserved for retries. Count them
        // separately even when an acknowledgment shares the vector.
        if (comptime profile.variant == .lp_irq_uart) {
            if (sources & (1 << 3) != 0) profile.uart_retry_captures.* +%= 1;
            if (sources == 1 << 3) return;
        }
        profile.irq_entries.* +%= 1;
        inline for (.{ 5, 2, 0, 3 }, 0..) |bit, index| {
            if (sources & (@as(u6, 1) << bit) != 0 and (profile.variant != .lp_irq_uart or bit != 3)) {
                // A drain acknowledgement rings the same doorbell. Only a
                // new command witnesses the kick this case is testing.
                const input: *const volatile u32 = @ptrFromInt(0x5000_3f00);
                if (bit != 5 or input.* != profile.ready.*)
                    profile.irq_captures[index] +%= 1;
            }
        }
    }

    pub fn on_pmu_wake(sources: u6, reset_vector: bool) void {
        // A co-captured kick cannot prove timer or UART restarted LP.
        const expected = switch (profile.variant) {
            .timer_pmu, .debug_pmu_attached => 1 << 3,
            .uart_pmu => 1 << 2,
            .debug_attached, .debug_detached, .stop_pmu_race_wake => 1 << 5,
            else => return,
        };
        if (sources != expected) return;
        if (comptime profile.variant == .timer_pmu) {
            if (profile.stage.* == 1 and reset_vector) {
                profile.saved.* = p.PMU.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE;
                profile.timer_hold_vector_request.* = profile.pmu_requests.*;
                profile.fence();
            }
        }
        const captures = if (reset_vector) profile.pmu_restarts else profile.pmu_continuations;
        captures.* +%= 1;
    }

    pub fn uart_before_gate() void {
        if (comptime !profile.uart_deep) return;
        const sequence: *const volatile u32 = @ptrFromInt(0x5000_3f04);
        if (sequence.* != 1) return;
        hal.lp_io.put(1, 1);
        const start = lp.cycles();
        // The peer sends the complete match, then raises GPIO2 while the
        // gate is closed. The transition on GPIO1 marks the injection point.
        // The peer first releases the nonmatch strobe from the first trial.
        while (hal.lp_io.read(2) != 0) {
            if (lp.cycles() -% start >= 20_000_000) @panic("nonmatch strobe not released");
        }
        // With the gate closed the UART receives normally, so the match goes
        // to the FIFO.
        while (hal.lp_io.read(2) == 0 or p.LP_UART.STATUS.read().RXFIFO_CNT < 3) {
            if (lp.cycles() -% start >= 20_000_000) @panic("missing UART rearm stimulus");
        }
        if (p.LP_PERI.MEM_CTRL.read().UART_WAKEUP_EN != 0)
            @panic("UART rearm stimulus arrived with gate open");
        profile.witness.* = 1;
    }

    pub fn uart_after_rearm() void {
        if (comptime profile.uart_deep) hal.lp_io.put(1, 0);
    }

    pub fn sample_trap_csrs() void {
        profile.trap_csrs.* = .{ read_csr("mepc"), read_csr("mcause"), read_csr("mtval") };
        if (comptime profile.variant == .recovery_canary) {
            const trace = profile.CanaryTrace;
            trace.fault.progress = trace.progress.*;
            trace.fault.progress_cycle = trace.progress_cycle.*;
            trace.fault.lp_raw = p.PMU.LP_INT_RAW.raw;
            trace.fault.clk_state = p.PMU.CLK_STATE0.raw;
        }
    }

    pub inline fn before_pmu_sleep() void {
        if (comptime profile.variant == .recovery_canary) profile.CanaryTrace.mark(.pmu_sleep, lp.cycles());
        if (comptime profile.stop_phase == .faulted) {
            // Trap at the sleep boundary, before the LP sleep strobe.
            if (profile.ready.* == commands.trap) fault();
        }
        if (comptime profile.descriptor.pmu_sleep) profile.pmu_requests.* +%= 1;
        if (comptime profile.variant == .timer_pmu) {
            // Keep the sleep-request sample that preceded the target-1
            // restart. Later idle requests must leave it for HP to read.
            if (profile.stage.* != 1 or profile.pmu_restarts.* != 0) return;
            profile.fence();
            const live = p.PMU.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE;
            const backed_up = p.LP_AON.STORE9.raw == 0x1001;
            const request = profile.pmu_requests.*;
            const sample = profile.timer_sleep_sample;
            sample.state = 0;
            profile.fence();
            sample.live = live;
            profile.fence();
            // TAR_EN1 is a write trigger (see lp_timer_park.zig).
            // LP enables the IRQ after programming the compare and masks
            // it when disarming. A pending expiry cannot witness this sleep.
            sample.state = @bitCast(profile.TimerSleepSample.State{
                .backed_up = backed_up,
                .target_armed = p.LP_TIMER.LP_INT_ENA.read().MAIN_TIMER_LP_INT_ENA != 0 and
                    p.LP_TIMER.LP_INT_RAW.read().MAIN_TIMER_LP_INT_RAW == 0,
                .request = @truncate(request),
            });
        }
    }

    pub inline fn before_wfi(terminal: bool) void {
        if (comptime profile.variant == .recovery_canary) profile.CanaryTrace.mark(if (terminal) .park else .wfi, lp.cycles());
        if (comptime profile.stop) profile.heartbeat.* +%= 1;
    }

    pub inline fn before_pmu_sleep_request() void {
        if (comptime profile.stop_race) {
            if (profile.acknowledgements.* == 0) return;
            // Stage the race outside the pinned sequence, after LP has
            // sampled the stop flag. Bound this wait if HP misses the rendezvous.
            profile.observed.* = 1;
            profile.fence();
            const start = lp.cycles();
            while (profile.stage.* == 0) {
                if (lp.cycles() -% start >= 20_000_000) @panic("HP did not release the stop race");
            }
        }
    }

    fn read_csr(comptime name: []const u8) u32 {
        return asm volatile ("csrr %[value], " ++ name
            : [value] "=r" (-> u32),
        );
    }

    pub fn before_fault_commit() void {
        profile.fault_sp.* = asm volatile ("mv %[value], sp"
            : [value] "=r" (-> u32),
        );
        if (comptime profile.variant == .fault_before_deadline or profile.variant == .fault_after_deadline) {
            const start = lp.cycles();
            while (profile.stage.* != 2 and lp.cycles() -% start < 40_000_000) {}
        }
    }

    pub fn before_fault_ring() void {
        if (comptime profile.shared_irq != .none) {
            const start = lp.cycles();
            while (profile.stage.* != 1 and lp.cycles() -% start < 40_000_000) {}
        }
        if (comptime profile.variant == .trap_after_check) {
            const start = lp.cycles();
            // Hardware trap wake starts HP before the software notification.
            while (profile.stage.* != 2 and lp.cycles() -% start < 40_000_000) {}
        }
    }
};

pub fn main() noreturn {
    profile.starts.* +%= 1;
    if (comptime profile.variant == .stop_pmu_race_wake) {
        if (profile.stage.* == 2) {
            // Keep the restarted core running until HP resubmits sleep.
            // An ordinary LP wait here could hide a missing HP strobe.
            profile.observed.* = 2;
            profile.fence();
            const start = lp.cycles();
            while (lp.cycles() -% start < 20_000_000) profile.heartbeat.* +%= 1;
            @panic("HP did not resubmit sleep");
        }
    }
    while (true) {
        if (comptime profile.stop) profile.heartbeat.* +%= 1;
        const work = lp.events();
        // events() has already cleared captured raw bits. Check the witness
        // before processing any kick in this batch, including on PMU restart.
        if (comptime profile.uart_deep) {
            const witness = profile.uart_entry_witness.*;
            if (work.uart_match and (witness == 0 or witness != profile.stage.*))
                @panic("UART match captured before HP entry witness");
        }
        if (work.kick) handle_kick();
        if (work.timer) handle_timer();
        if (work.uart_match) {
            if (comptime profile.uart_deep) {
                const start = lp.cycles();
                // GPIO0 is raised by the peer after the last stop bit.
                while (hal.lp_io.read(0) == 0) {
                    if (lp.cycles() -% start >= 100_000) @panic("missing UART transmit completion");
                }
                if (p.PMU.CLK_STATE0.read().STABLE_XPD_XTAL_STATE != 0 or
                    (profile.stage.* == 1 and hal.lp_io.read(2) == 0))
                    @panic("UART stimulus outside deep sleep");
                profile.uart_nonmatch_sent.* = profile.stage.*;
                hal.lp_io.put(3, 0);
            }
            profile.count.* +%= 1;
            publish(0x4c5021);
        }
        if (work.gpio != 0) {
            if (comptime profile.variant == .independent_wake)
                if (profile.stage.* != 3) @panic("unexpected GPIO boundary stimulus");
            profile.count.* +%= 1;
            if (profile.variant != .pulse or profile.count.* >= 3) {
                // The pad survives a USB reset. Left high, it would fight
                // the peer or stop it arming the next trial.
                if (comptime profile.variant == .independent_wake or profile.gpio_deep) hal.lp_io.put(0, 0);
                publish(work.gpio);
            }
        }
        lp.service_complete();
        lp.wait() catch @panic("companion wait refused");
    }
}

fn handle_kick() void {
    const input = lp.input();
    if (profile.ready.* == input) {
        if (comptime profile.lp_irq_bench) profile.acknowledgements.* +%= 1;
        if (comptime profile.stop_race) {
            // The startup and command doorbells can also repeat the input.
            const consumed: *const volatile u32 = @ptrFromInt(0x5000_3f24);
            if (input == commands.report and consumed.* == 1) profile.acknowledgements.* +%= 1;
        }
        return;
    }
    profile.ready.* = input;
    profile.fence();
    switch (input) {
        commands.timer_hold => if (comptime profile.variant == .timer_pmu) arm(4096),
        commands.timer, commands.timer_again => {
            if (comptime profile.descriptor.target1)
                arm(if (profile.irq_timer or profile.variant == .debug_pmu_attached) 32_000 else 120_000);
        },
        commands.report, commands.report_again, commands.hold_running => {
            if (comptime profile.variant == .independent_wake) {
                if (input == commands.report_again) hal.lp_io.put(0, 0);
            }
            profile.count.* +%= 1;
            publish(profile.count.*);
            if (input == commands.hold_running) {
                profile.observed.* = 1;
                const start = lp.cycles();
                while (lp.cycles() -% start < 20_000_000) profile.heartbeat.* +%= 1;
            }
        },
        commands.uart_entry, commands.uart_entry_again => {
            if (comptime profile.uart_deep) {
                const stage: u32 = if (input == commands.uart_entry) 1 else 3;
                const start = lp.cycles();
                // TRM §12.4.2.2. Assert the entry witness only after SLEEP_REQ
                // is imminent and HP's deep power policy has switched XTAL off.
                while (profile.uart_entry_request.* != stage or
                    p.PMU.CLK_STATE0.read().STABLE_XPD_XTAL_STATE != 0)
                {
                    if (lp.cycles() -% start >= 20_000_000) @panic("missing HP sleep entry");
                }
                if (hal.lp_io.read(0) != 0 or hal.lp_io.read(2) != 0 or p.LP_UART.INT_RAW.read().WAKEUP_INT_RAW != 0)
                    @panic("early UART stimulus");
                hal.lp_io.put(3, 1);
                profile.fence();
                // Close the interval between the pre-check and the output
                // write. A peer starting at GPIO3 cannot match a frame here.
                if (p.LP_UART.INT_RAW.read().WAKEUP_INT_RAW != 0)
                    @panic("UART match already latched at HP entry witness");
                profile.uart_entry_witness.* = stage;
            }
        },
        commands.deep_entry => {
            if (comptime profile.variant == .independent_wake or profile.gpio_deep) {
                const start = lp.cycles();
                // Tell the peer when it can drive the wake stimulus.
                // TRM v1.2 §§12.4.2.2, 12.8.
                while (p.PMU.LP_INT_RAW.read().ACTIVE_SWITCH_SLEEP_START_INT_RAW == 0 or
                    p.PMU.CLK_STATE0.read().STABLE_XPD_XTAL_STATE != 0)
                {
                    if (lp.cycles() -% start >= 20_000_000) @panic("missing HP sleep entry");
                }
                hal.lp_io.put(0, 1);
            }
        },
        commands.boundary_pair => {
            if (comptime profile.variant == .independent_wake) hal.lp_io.put(0, 1);
        },
        commands.recovery_canary => {
            if (comptime profile.variant == .recovery_canary) {
                const trace = profile.CanaryTrace;
                trace.mark(.command, lp.cycles());
                const start = lp.cycles();
                trace.mark(.witness, start);
                // TRM v1.2 §12.4.2.2. Require the deep policy to turn XTAL off.
                // On a setup failure return to WFI without ever notifying HP.
                var saw_start = false;
                while (true) {
                    if (!saw_start and p.PMU.LP_INT_RAW.read().ACTIVE_SWITCH_SLEEP_START_INT_RAW != 0) {
                        trace.mark(.sleep_start, lp.cycles());
                        saw_start = true;
                    }
                    if (saw_start and p.PMU.CLK_STATE0.read().STABLE_XPD_XTAL_STATE == 0) {
                        trace.mark(.xtal_off, lp.cycles());
                        break;
                    }
                    if (lp.cycles() -% start >= 20_000_000) return;
                }
                profile.canary_entered.* = 1;
                trace.mark(.entered, lp.cycles());
            }
        },
        commands.trap => {
            if (comptime profile.stop_phase == .faulted) return;
            if (comptime profile.variant == .trap_after_check) {
                // TRM §12.4.2.2: the deep profile powers down XTAL. This
                // isolates the trap after acceptance and before LP rings HP.
                const start = lp.cycles();
                while (p.PMU.CLK_STATE0.read().STABLE_XPD_XTAL_STATE != 0) {
                    if (lp.cycles() -% start >= 10_000_000) @panic("HP did not accept deep sleep");
                }
            }
            fault();
        },
        else => {},
    }
}

var timer_services: u32 = 0;

fn handle_timer() void {
    if (comptime profile.variant == .timer_pmu)
        if (profile.stage.* == 1) return; // Target 1 only witnesses completion of the wake-cause check.
    switch (profile.variant) {
        .timer_irq, .timer_pmu, .trap, .panic, .safety_panic, .unhandled_irq, .unowned_source, .fault_before_deadline, .fault_after_deadline => {
            // A compare expiring during HP USB/PMU preparation must not
            // turn a deep-wake test into a pre-request rejection test.
            const start = lp.cycles();
            while ((profile.variant != .timer_pmu or profile.count.* == 0) and
                p.PMU.CLK_STATE0.read().STABLE_XPD_XTAL_STATE != 0)
            {
                if (lp.cycles() -% start >= 20_000_000) @panic("HP did not accept timed sleep");
            }
        },
        else => {},
    }
    if (comptime profile.descriptor.target1 and !profile.descriptor.pmu_sleep and
        (profile.descriptor.uart == null or profile.variant == .unhandled_irq))
    {
        timer_services +%= 1;
        if (profile.irq_captures[3] != timer_services) @panic("timer service missed vector");
    }
    switch (profile.variant) {
        .trap, .panic, .safety_panic, .unhandled_irq, .unowned_source, .fault_before_deadline, .fault_after_deadline => fault(),
        .i2c => i2c_sample(),
        .timer_pmu => {
            // Revisit STORE9 policy on normal target-1 work passes while
            // the result is outstanding. HP determines when to publish next.
            if (profile.count.* == 0) {
                profile.count.* = 1;
                publish(1);
            }
            const backed_up = p.LP_AON.STORE9.raw & 0x1000 != 0;
            if (!backed_up) arm(4096);
        },
        .timer_irq, .lp_irq_timer, .debug_irq_attached, .debug_pmu_attached => {
            profile.count.* +%= 1;
            publish(profile.count.*);
        },
        else => {},
    }
}

fn arm(ticks: u47) void {
    lp.arm_after(ticks) catch @panic("companion alarm refused");
}

fn i2c_sample() void {
    if (p.PMU.CLK_STATE0.read().STABLE_XPD_XTAL_STATE != 0) {
        arm(12_000);
        return;
    }
    if (profile.observed.* & 1 == 0) {
        if (hal.lp_i2c.probe(0x55, 100_000)) |_| {
            @panic("unexpected address ACK");
        } else |err| {
            if (err == error.Nack) profile.observed.* |= 1;
        }
    }
    var sample: [1]u8 = undefined;
    if (hal.lp_i2c.read(0x42, &sample, 100_000)) |_| {
        if (sample[0] < 0x80) {
            profile.observed.* |= 2;
        } else if (profile.observed.* == 3) {
            profile.count.* +%= 1;
            publish(sample[0]);
            return;
        }
    } else |err| switch (err) {
        error.Nack, error.Timeout, error.Fifo, error.ArbitrationLost => {},
        else => @panic("invalid LP I2C transaction"),
    }
    arm(12_000);
}

fn publish(value: u32) void {
    const stamp = if (profile.variant == .timer_pmu and value == 1)
        profile.pmu_restarts.*
    else
        profile.observed.*;
    lp.publish(.{ value, profile.starts.*, profile.count.*, stamp }) catch |err| switch (err) {
        // GPIO pulse edges coalesce while HP has a result outstanding.
        error.Busy => {},
    };
}

fn illegal() callconv(.naked) noreturn {
    asm volatile ("csrw mvendorid, zero");
}

inline fn fault() noreturn {
    switch (profile.variant) {
        .panic, .safety_panic => {
            // A bad normal stack must not replace the initiating panic
            // with a store fault during the handoff.
            profile.observed.* = @intFromPtr(&lp_companion_panic_pc);
            profile.fence();
            asm volatile ("li sp, 0" ::: .{ .memory = true });
            if (comptime profile.variant == .safety_panic) {
                @setRuntimeSafety(true);
                unreachable;
            }
            @panic("LP companion self-test");
        },
        .unhandled_irq, .unowned_source => {
            // TRM §12.4.9: the first LP wake produces this raw PMU
            // interrupt. It is deliberately outside the owned source set.
            if (comptime profile.variant == .unowned_source) microzig.cpu.interrupt.disable_interrupts();
            p.PMU.LP_INT_ENA.modify(.{ .LP_CPU_WAKEUP_INT_ENA = 1 });
            if (comptime profile.variant == .unowned_source) {
                _ = lp.events();
                @panic("unowned source was not captured");
            }
            lp.service_complete();
            const start = lp.cycles();
            while (lp.cycles() -% start < 1_000_000) {}
            @panic("unhandled IRQ did not assert");
        },
        else => {
            profile.observed.* = @intFromPtr(&illegal);
            profile.fence();
            lp_bench_illegal();
        },
    }
}
