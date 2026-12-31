const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const lp = hal.lp_companion;
const profile = @import("lp_deep_profile.zig");
const journal = @import("lp_bench_journal.zig");
const p = microzig.chip.peripherals;
const pmu = p.PMU;
const aon = p.LP_AON;
const commands = profile.command;
const usb = hal.usb_serial_jtag;
const watchdog = hal.wdt.CompanionBench;
const words: [*]volatile u32 = @ptrFromInt(0x5000_3f00);

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = usb.logger.log });
pub const lp_deep_companion = true;
pub const lp_companion_bench_watchdog = true;
pub const microzig_options: microzig.Options = .{ .cpu = .{ .on_fatal = .halt }, .hal = .{
    .lp_companion_descriptor = profile.descriptor,
    .lp_companion_image = @embedFile("lp_image"),
} };
comptime {
    microzig.export_startup();
}

var raw_at_boot: Snapshot = undefined;
var diagnostics: hal.sleep.Diagnostics = .{};
var pre_request_interrupt_raw: u32 = 0;
var injection_error = false;
var failed_wait: []const u8 = "-";
var last_sleep_step: ?hal.sleep.Step = null;
var boot_reject: u32 = 0;
var boot_stage: u32 = 0;
var boot_step: u32 = 0;
var boot_reset_step: ?ResetStep = null;
var boot_reset_raw: u32 = 0;
var boot_pmu_requests: u32 = 0;
var hp_pmu_clock_starts: u32 = 0;
const pmu_clock_starts = if (profile.variant == .uart_pmu) profile.uart_pmu_clock_starts else &hp_pmu_clock_starts;
var stop_power_before: u32 = 0;
var stop_wake_before_remask: ?u16 = null;
var stop_wake_before_mask: ?u16 = null;
var stop_wake_after_replay: ?u16 = null;
var trial_id: ?[32]u8 = null;
var canary_recovered = false;
var boot_canary_entered = false;
var canary_setup_recorded = false;
var canary_id: ?u64 = null;
var canary_usb_timeout = false;
const CanaryTrace = profile.CanaryTrace;
var canary_trace_at_boot: ?struct {
    progress: u32,
    progress_cycle: u32,
    reset_entries: u32,
    starts: u32,
    ready: u32,
    irq_entries: u32,
    fault: CanaryTrace.FaultContext,
} = null;
const canary_start_line = "LP_RECOVERY START id={x:0>16}\r\n";
const canary_pending_tag = 0x6c70_ca00;
const canary_setup_tag = 0x6c70_ca01;
const BoundaryOutcome = enum { rejected, woke };
var boundary_outcome: BoundaryOutcome = undefined;
var boundary_cause: u32 = 0;
var reset_attempts: u32 = 0;
const reset_tag: u32 = 0x6c70_0000 | (@as(u32, @backingInt(profile.variant)) << 8);
const reset_attempt: *volatile u32 = @ptrFromInt(0x5000_3ff0);
const retained_step: *volatile u32 = @ptrFromInt(0x5000_3ff4);
const retained_reset_step = hal.system.companion_bench_reset_marker;
const journal_word: *volatile u32 = @ptrFromInt(journal.address);
const journal_tag = reset_tag ^ 0x0001_0000;
var boot_decision: journal.Decision = undefined;
var boot_journal: journal.Journal = undefined;
var prior_transition: ?journal.Transition = null;
var boot_evidence_ready = false;
var boot_retained_injection = false;

inline fn record_transition(transition: journal.Transition) void {
    boot_journal.transition = transition;
    journal_word.* = boot_journal.word(journal_tag);
    profile.fence();
}

fn skip_lp_startup() bool {
    return !boot_decision.runs_test();
}
const expected_hp_reset: u5 = 0x0c; // ROM software CPU reset, TRM v1.2 Table 8.1-1.
const ResetStep = enum(u8) { armed = 1, trigger = 2, hp_startup = 4 };
fn request_hp_reset() void {
    reset_hp() catch {
        injection_error = true;
    };
}
var ocode_clocks: [3]u32 = undefined;
var ocode_wake_before: ?u16 = null;
var ocode_pads_off = false;
var ocode_reattached = false;
var ocode_timed_out_on_xtal = false;
var transition_masked = false;
var drain_mask_checks: u8 = 0;
var hp_irq_entries: u32 = 0;
var hp_software_captures: u32 = 0;
var hp_exception_captures: u32 = 0;

pub const lp_companion_bench = if (profile.variant == .recovery_canary) struct {
    pub const watchdog_only = {};
    pub const before_boot_capture = before_capture;
    pub const skip_lp_startup = @import("root").skip_lp_startup;

    pub inline fn before_sleep_request() void {
        // Start the LP witness's cycle budget at the PMU request.
        inject(commands.recovery_canary);
        record_transition(.canary);
    }
} else if (profile.variant == .uart_calibration_timeout) struct {
    pub const force_calibration_timeout = true;
    pub const before_boot_capture = before_capture;
    pub const skip_lp_startup = @import("root").skip_lp_startup;
} else if (profile.variant == .ocode_snapshot_timeout) struct {
    pub const before_boot_capture = before_capture;
    pub const skip_lp_startup = @import("root").skip_lp_startup;

    pub fn before_ocode_clock_switch() void {
        ocode_pads_off = p.USB_DEVICE.CONF0.read().USB_PAD_ENABLE == 0;
        ocode_clocks = hp_clocks();
        ocode_wake_before = pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN;
    }

    pub fn on_ocode_snapshot_timeout() void {
        ocode_timed_out_on_xtal = p.PCR.SYSCLK_CONF.read().SOC_CLK_SEL == 0;
    }
} else struct {
    pub const before_boot_capture = before_capture;
    pub const skip_lp_startup = @import("root").skip_lp_startup;
    pub const timer_pmu_target0_test = profile.variant == .timer_pmu;
    pub fn reset_injection_failed() bool {
        return injection_error;
    }

    pub fn after_consumption() void {
        if (comptime profile.uart_deep) {
            if (profile.stage.* == 1) {
                profile.stage.* = 2;
                request_hp_reset();
            }
        }
    }

    pub fn on_final_sleep_check(raw: u32) void {
        pre_request_interrupt_raw = raw;
    }

    pub fn after_final_trap_check() void {
        switch (profile.variant) {
            .trap_after_check => inject(commands.trap),
            else => {},
        }
    }

    pub inline fn before_sleep_request() void {
        record_transition(.sleep);
        if (comptime profile.variant == .result_at_request) inject(commands.report);
        if (comptime profile.variant == .independent_wake) {
            // Ask LP to signal the peer after the final pending check. The
            // pair may arrive on either side of the PMU request.
            if (profile.stage.* == 3) inject(commands.boundary_pair);
        }
        if (comptime profile.uart_deep) {
            profile.uart_entry_request.* = profile.stage.*;
            profile.fence();
        }
    }

    pub fn after_stop_invalidation() void {
        if (comptime profile.variant == .stop_interrupted) request_hp_reset();
    }

    pub fn before_stop_wake_mask() void {
        if (comptime profile.stop_race) {
            stop_wake_before_mask = pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN;
            profile.stage.* = 1;
            profile.fence();
        }
    }

    pub fn before_stop_remask() void {
        if (comptime profile.stop_race)
            stop_wake_before_remask = pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN;
        if (comptime profile.variant == .stop_pmu_race_wake) {
            inject_stop_wake() catch |err| {
                failed_wait = @errorName(err);
                injection_error = true;
            };
        }
    }

    pub fn before_startup_delivery() void {
        if (comptime profile.shared_irq == .attach) {
            if (lp.boot().classification == .attach) stage_shared_irq() catch {
                injection_error = true;
            };
        }
    }

    pub fn before_rollback_delivery() void {
        if (comptime profile.shared_irq == .rollback) {
            if (microzig.interrupt.globally_enabled() or exception_masked() or
                software_masked() != profile.mask_software_first)
                injection_error = true;
            inject(commands.trap);
            wait_raw("exception_pending", exception_pending) catch {
                injection_error = true;
            };
        }
    }

    pub fn after_startup_delivery() void {
        if (comptime profile.shared_irq == .attach) {
            if (lp.boot().classification == .attach) witness_transition_masking();
        }
    }

    pub fn after_rollback_delivery() void {
        if (comptime profile.shared_irq == .rollback) witness_transition_masking();
    }

    pub fn after_drain_delivery() void {
        if (comptime profile.shared_irq != .none) {
            if (microzig.interrupt.globally_enabled() or !exception_masked() or !exception_pending() or
                software_pending() or software_masked())
                injection_error = true;
            drain_mask_checks += 1;
        }
    }

    pub fn on_hp_irq(software: bool, exception: bool) void {
        hp_irq_entries +%= 1;
        if (software) hp_software_captures +%= 1;
        if (exception) hp_exception_captures +%= 1;
    }
};

fn before_capture(classification: @FieldType(lp.BootEvidence, "classification")) void {
    if (comptime profile.needs_debugger) {
        // Give the USB-JTAG host time to attach after the download-mode
        // reset, before cold startup selects the LP debug sleep policy.
        var attached_samples: u8 = 0;
        for (0..200) |_| {
            attached_samples = if (lp.debugger_attached()) attached_samples + 1 else 0;
            if (attached_samples == 4) break;
            watchdog.feed();
            hal.rom.functions.ets_delay_us(100_000);
        }
    }
    boot_reset_raw = p.LP_CLKRST.RESET_CAUSE.raw;
    const reason: u5 = @truncate(boot_reset_raw);
    const previous = if (reason == 1) null else journal.Journal.read(journal_word.*, journal_tag);
    if (previous) |prior| {
        prior_transition = prior.transition;
        boot_evidence_ready = prior.evidence_ready;
    }
    if (comptime profile.variant != .recovery_canary) {
        if (previous) |prior| {
            if (prior.evidence_ready)
                boot_retained_injection = prior.retained_reset_attempt(reset_attempt.*, reset_tag);
        }
        if (boot_retained_injection) {
            reset_attempts = journal.reset_attempt_limit;
            const marker = retained_reset_step.*;
            if (marker & 0xffff_ff00 == reset_tag)
                boot_reset_step = std.enums.fromInt(ResetStep, marker & 0xff);
        }
    }
    if (boot_evidence_ready and retained_step.* & 0xffff_ff00 == reset_tag)
        boot_step = retained_step.* & 0xff;
    const expected_class = comptime switch (profile.variant) {
        .mismatch, .power_cycle, .stop_interrupted => .unknown,
        else => .attach,
    };
    const requested_sleep = boot_step == @backingInt(hal.sleep.Step.request);
    const observed: journal.Transition = if (reason == 5 and classification == .deep_attach and requested_sleep)
        .sleep
    else if (reason == expected_hp_reset and boot_reset_step == .trigger and classification == expected_class)
        .software_reset
    else if (profile.variant == .recovery_canary and reason == 0x10 and classification == .cold and requested_sleep and
        profile.canary_attempt.* == canary_setup_tag and profile.canary_entered.* == 1)
        .canary
    else
        .running;
    // Download-mode starts use an RWDT reset. A matching journal always
    // takes precedence over the cold classification.
    const entry = journal.Journal.enter(previous, classification == .cold, observed);
    boot_decision = entry.decision;
    boot_journal = entry.journal;
    record_transition(entry.journal.transition);
    if (boot_decision == .continuation and observed == .software_reset) mark_reset(.hp_startup);

    if (comptime profile.variant == .timer_pmu) {
        if (boot_decision == .continuation and classification == .deep_attach) {
            if (profile.stage.* == 2) {
                // Wait for the outstanding result's backup before HAL capture.
                for (0..400) |_| {
                    if (store9_saved_and_timer_idle()) break;
                    hal.rom.functions.ets_delay_us(1000);
                }
            }
        }
    }
    raw_at_boot = Snapshot.read();
    if (comptime profile.variant == .recovery_canary) {
        // TRM v1.2 §8.1.1 preserves internal memory across system resets.
        // Table 8.1-1 identifies RWDT reset reason 0x10 as a system reset.
        const attempt = profile.canary_attempt.*;
        canary_recovered = boot_decision == .continuation and observed == .canary;
        if (boot_evidence_ready and (attempt == canary_pending_tag or attempt == canary_setup_tag)) {
            boot_canary_entered = profile.canary_entered.* == 1;
            canary_setup_recorded = attempt == canary_setup_tag;
            canary_id = profile.canary_id.*;
            canary_usb_timeout = profile.canary_usb_timeout.* != 0;
            profile.fence();
            canary_trace_at_boot = .{
                .progress = CanaryTrace.progress.*,
                .progress_cycle = CanaryTrace.progress_cycle.*,
                .reset_entries = CanaryTrace.reset_entries.*,
                .starts = profile.starts.*,
                .ready = profile.ready.*,
                .irq_entries = profile.irq_entries.*,
                .fault = CanaryTrace.fault.*,
            };
        }
    }
    boot_reject = pmu.SLP_WAKEUP_STATUS1.read().REJECT_CAUSE;
    // The snapshot is still used by the cold-preflight no-write fixtures.
    if (!boot_evidence_ready) return;
    boot_stage = profile.stage.*;
    if (comptime profile.paired) {
        if (profile.trial_tag.* == reset_tag) trial_id = valid_trial_id();
    }
    if (comptime profile.descriptor.pmu_sleep) boot_pmu_requests = profile.pmu_requests.*;
    if (boot_decision != .continuation or reason != 5) return;
    switch (profile.variant) {
        .fault_before_deadline => profile.stage.* = 2,
        else => {},
    }
}

var report_bytes: [4096]u8 = undefined;
const power_witness = profile.variant == .power_cycle or profile.variant == .ocode_snapshot_timeout;
// Retry one complete record throughout the delivery window. A newline
// separates it from any fragment left by a disconnect during a prior write.
// Neither a write nor the retry delay may run past the window's end.
fn offer_console(bytes: []const u8, window_ms: u32, retained_timeout: ?*volatile u32, comptime keep_alive: bool) void {
    const end = hal.time.get_time_since_boot().add_duration(.from_ms(window_ms));
    while (true) {
        const now = hal.time.get_time_since_boot();
        if (end.is_reached_by(now)) return;
        if (keep_alive) watchdog.feed();
        const left_ms = end.diff(now).to_us() / 1000;
        _ = usb.write_blocking(bytes, deadline(@intCast(@min(left_ms, 100)))) catch |err| switch (err) {
            error.Busy => 0, // Retry within the same delivery window.
            error.Timeout => timed_out: {
                if (retained_timeout) |record| {
                    record.* = 1;
                    profile.fence();
                }
                break :timed_out 0;
            },
        };
        const after = hal.time.get_time_since_boot();
        if (end.is_reached_by(after)) return;
        hal.time.sleep_ms(@intCast(@min(end.diff(after).to_us() / 1000, 250)));
    }
}

pub fn main() void {
    watchdog.refresh();
    hal.system.enable_clocks_and_release_reset(.{ .usb_device = true });
    if (comptime profile.variant == .ocode_snapshot_timeout) {
        // On a failed PLL restore the pads stay off: let the bench watchdog
        // reset. With the PHY clock back, startup has reattached the port
        // and the application can report the forced timeout.
        if (p.PCR.SYSCLK_CONF.read().SOC_CLK_SEL != 1) while (true) asm volatile ("wfi");
        ocode_reattached = p.USB_DEVICE.CONF0.read().USB_PAD_ENABLE == 1;
    }
    p.USB_DEVICE.CONF0.modify(.{ .PHY_SEL = 0, .PAD_PULL_OVERRIDE = 0, .USB_PAD_ENABLE = 1 });
    if (boot_decision != .fresh) {
        _ = usb.reconnect(.{}) catch @panic("reconnect refused: a radio is live");
    }

    const result: anyerror!u8 = if (boot_decision.runs_test()) run_test: {
        if (boot_decision == .fresh and lp.startup_phase() == .awake) {
            // The cold loader has cleared the bank below these three words.
            reset_attempt.* = 0;
            retained_reset_step.* = 0;
            retained_step.* = 0;
            profile.fence();
            boot_journal.evidence_ready = true;
            record_transition(.running);
        }
        const result = run();
        record_transition(.terminal);
        break :run_test result;
    } else switch (boot_decision) {
        .fresh, .continuation => unreachable,
        .limit => error.BenchBootLimit,
        .finished => error.TrialAlreadyFinished,
        .unexpected => if (lp.boot().reset == 0x10) error.BenchRecoveryDeadline else error.UnexpectedBenchReset,
    };
    watchdog.refresh();
    var report: std.Io.Writer = .fixed(&report_bytes);
    write_report(&report, result) catch @panic("bench verdict exceeds buffer");
    var power_request: ConsoleId = .{};
    while (true) {
        offer_console(report.buffered(), 1000, null, true);
        if (comptime power_witness) reply_to_power_probe(&power_request, result);
    }
}

fn reply_to_power_probe(request: *ConsoleId, result: anyerror!u8) void {
    // Read at most two lines per replay so console input cannot starve the watchdog.
    for (0..68) |_| {
        if (!usb.rx_fifo_available()) break;
        const id = request.push(usb.rx_fifo_read()) orelse continue;
        // LP_TIMER counts from power-on in LP_SLOW_CLK ticks. Use the default
        // RC_SLOW source for the runner's age bound (C6 TRM v1.2 §§8.2, 12.4.3).
        if (@as(u5, @truncate(boot_reset_raw)) != 1 or p.LP_CLKRST.LP_CLK_CONF.read().SLOW_CLK_SEL != 0) continue;
        const ticks = power_ticks() orelse continue;
        const passes = result catch 0;
        var storage: [192]u8 = undefined;
        const reply = std.fmt.bufPrint(&storage, "\r\nLP_POWER id={s} variant={s} reset=0x{x} ticks={d} pass={d} fail={d} END\r\n", .{
            &id, @tagName(profile.variant), boot_reset_raw, ticks, passes, @intFromBool(passes == 0),
        }) catch unreachable;
        _ = usb.write_blocking(reply, deadline(100)) catch 0;
    }
}

fn power_ticks() ?u48 {
    // Neither fixture gives LP target 1 or uses LP timer snapshots on LP.
    // The o-code refusal cannot use the companion's application RTC API,
    // which requires successful startup. Capture only the free-running count.
    comptime std.debug.assert(!profile.descriptor.target1);
    const timer = p.LP_TIMER;
    const limit = deadline(1);
    var previous: ?u48 = null;
    while (!expired(limit)) {
        timer.UPDATE.write(.{ .MAIN_TIMER_UPDATE = 1 });
        profile.fence();
        const high = timer.MAIN_BUF0_HIGH.read().MAIN_TIMER_BUF0_HIGH;
        const low = timer.MAIN_BUF0_LOW.read().MAIN_TIMER_BUF0_LOW;
        if (high != timer.MAIN_BUF0_HIGH.read().MAIN_TIMER_BUF0_HIGH) continue;
        const ticks = (@as(u48, high) << 32) | low;
        if (previous) |old| {
            if (ticks > old) return ticks;
        }
        previous = ticks;
    }
    return null;
}

fn write_report(output: *std.Io.Writer, result: anyerror!u8) std.Io.Writer.Error!void {
    try output.print("\r\nLP_BENCH boot={d} decision={s} expected={s} reset=0x{x} prior_sleep=0x{x} stage={d}\r\n", .{
        boot_journal.boots, @tagName(boot_decision), if (prior_transition) |prior| @tagName(prior) else "absent",
        boot_reset_raw,     boot_step,               boot_stage,
    });
    if (comptime profile.variant == .recovery_canary) {
        if (canary_id) |id| try output.print(canary_start_line, .{id});
        if (canary_recovered) try output.writeAll("LP_RECOVERY RECOVERED\r\n");
        if (canary_usb_timeout) try output.writeAll("LP_RECOVERY start_usb=timeout\r\n");
        if (canary_setup_recorded)
            try output.writeAll("LP_RECOVERY setup=deep_sleep wake=none deadline=rtc_watchdog\r\n");
        const evidence = lp.boot();
        try output.print("LP_RECOVERY reset=0x{x} boot={s} entered={d}\r\n", .{
            evidence.reset, @tagName(evidence.classification), @intFromBool(boot_canary_entered),
        });
        if (canary_trace_at_boot) |captured| {
            try output.print("LP_RECOVERY lp progress=0x{x} step_mcycle=0x{x} resets={d} starts={d} command={d}/{d} irq={d}\r\n", .{
                captured.progress, captured.progress_cycle, captured.reset_entries, captured.starts, raw_at_boot.mem[0], captured.ready, captured.irq_entries,
            });
            // Only a committed synchronous trap has the naked entry's context.
            if (raw_at_boot.mem[10] == 2 and raw_at_boot.mem[11] == @backingInt(lp.FaultKind.trap)) {
                try output.print("LP_RECOVERY trap mepc=0x{x} mcause=0x{x} mtval=0x{x} mcycle=0x{x} ra=0x{x} sp=0x{x} progress=0x{x} step_mcycle=0x{x} lp_raw=0x{x} clk_state=0x{x}\r\n", .{
                    raw_at_boot.mem[12], raw_at_boot.mem[13],     raw_at_boot.mem[14],           captured.fault.mcycle, captured.fault.ra,
                    captured.fault.sp,   captured.fault.progress, captured.fault.progress_cycle, captured.fault.lp_raw, captured.fault.clk_state,
                });
            }
        }
    }
    if (comptime power_witness) try output.writeAll("LP_POWER ready END\r\n");
    if (comptime profile.variant != .recovery_canary) {
        if (reset_attempts != 0) {
            try output.print("LP_HP_RESET reset=0x{x} raw=0x{x} boot={s} attempt={d} step={s} prior_sleep=0x{x}\r\n", .{
                lp.boot().reset,                                          boot_reset_raw, @tagName(lp.boot().classification), reset_attempts,
                if (boot_reset_step) |step| @tagName(step) else "absent", boot_step,
            });
        }
        if (lp.boot().reset == 0x0f)
            try output.print("LP_HP_RESET brownout retention={s}\r\n", .{
                if (boot_retained_injection) "validated_injection" else "ambiguous",
            });
        if (profile.descriptor.pmu_sleep and boot_journal.evidence_ready)
            try output.print("LP_PMU wake=0x{x}/0x{x} store9=0x{x} requests={d}/{d} starts={d} restarts={d} continuations={d} clock_starts={d} pwr0=0x{x}\r\n", .{
                lp.boot().before,       lp.boot().after,             lp.boot().store9,   boot_pmu_requests,   profile.pmu_requests.*, profile.starts.*,
                profile.pmu_restarts.*, profile.pmu_continuations.*, pmu_clock_starts.*, pmu.LP_CPU_PWR0.raw,
            });
        if (profile.stop and boot_journal.evidence_ready)
            try output.print("LP_STOP pwr0=0x{x}/0x{x} wake_sel=0x{x} fault={d}/{d} pc=0x{x}\r\n", .{
                stop_power_before, pmu.LP_CPU_PWR0.raw, pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN, words[10], words[11], words[12],
            });
        if (comptime profile.stop_race) {
            try output.writeAll("LP_STOP");
            try write_stop_mask(output, "wake_before_remask", stop_wake_before_remask);
            try write_stop_mask(output, "wake_before_mask", stop_wake_before_mask);
            if (comptime profile.variant == .stop_pmu_race_wake)
                try write_stop_mask(output, "wake_after_replay", stop_wake_after_replay);
            try output.writeAll("\r\n");
        }
    }
    const label: []const u8 = if (trial_id) |*value| value else "-";
    const passes = result catch |err| {
        try print_failure_evidence(output);
        if (comptime profile.paired)
            try output.print("LP_TRIAL id={s} SELFTEST lp_deep_{s} DONE pass=0 fail=1 error={s} END\r\n", .{
                label, @tagName(profile.variant), @errorName(err),
            })
        else {
            try output.print("SELFTEST lp_deep_{s} FAIL {s}\r\n", .{ @tagName(profile.variant), @errorName(err) });
            try output.print("SELFTEST lp_deep_{s} DONE pass=0 fail=1\r\n", .{@tagName(profile.variant)});
        }
        return;
    };
    if (comptime profile.paired)
        try output.print("LP_TRIAL id={s} ", .{label});
    try output.print("SELFTEST lp_deep_{s} DONE pass={d} fail=0", .{ @tagName(profile.variant), passes });
    if (comptime profile.variant == .independent_wake)
        try output.print(" outcome={s} cause=0x{x} gpio_captures=1", .{ @tagName(boundary_outcome), boundary_cause });
    if (comptime profile.paired) try output.writeAll(" END");
    try output.writeAll("\r\n");
}

fn id_digit(byte: u8) bool {
    return std.ascii.isDigit(byte) or (byte >= 'a' and byte <= 'f');
}

fn valid_trial_id() ?[32]u8 {
    const id = profile.trial_id.*;
    for (id) |byte| {
        if (!id_digit(byte)) return null;
    }
    return id;
}

const ConsoleId = struct {
    id: [32]u8 = undefined,
    len: usize = 0,

    fn push(self: *ConsoleId, byte: u8) ?[32]u8 {
        if (byte == '\r') return null;
        if (byte == '\n') {
            defer self.len = 0;
            return if (self.len == self.id.len) self.id else null;
        }
        if (self.len < self.id.len and id_digit(byte)) {
            self.id[self.len] = byte;
            self.len += 1;
        } else self.len = self.id.len + 1;
        return null;
    }
};

fn receive_trial() !void {
    const limit = deadline(30_000);
    var input: ConsoleId = .{};
    var prompt = deadline(0);
    while (!expired(limit)) {
        if (expired(prompt)) {
            watchdog.feed();
            _ = usb.write_blocking("\r\nLP_TRIAL send 32 lowercase hex digits END\r\n", deadline(100)) catch 0;
            prompt = deadline(500);
        }
        if (!usb.rx_fifo_available()) {
            hal.time.sleep_ms(1);
            continue;
        }
        if (input.push(usb.rx_fifo_read())) |id| {
            profile.trial_id.* = id;
            profile.fence();
            profile.trial_tag.* = reset_tag;
            profile.fence();
            trial_id = id;
            return;
        }
    }
    return error.MissingTrialId;
}

fn print_failure_evidence(output: *std.Io.Writer) std.Io.Writer.Error!void {
    const boot = lp.boot();
    try output.print("reset=0x{x} boot={s} phase={s} reset_attempts={d} stage={d} boot_stage={d}\r\n", .{
        boot.reset,                                              @tagName(boot.classification), @tagName(lp.startup_phase()), reset_attempts,
        if (boot_journal.evidence_ready) profile.stage.* else 0, boot_stage,
    });
    try output.print("boot wake=0x{x}/0x{x} reject=0x{x} store9=0x{x} hp_raw=0x{x} lp_raw=0x{x}\r\n", .{
        boot.before, boot.after, boot_reject, boot.store9, boot.hp_interrupts, boot.lp_interrupts,
    });
    try output.print("sleep step=0x{x} prior_step=0x{x} wake=0x{x} reject=0x{x} raw=0x{x} wait={s}\r\n", .{
        if (last_sleep_step) |step| @backingInt(step) else 0, boot_step,
        diagnostics.wake,                                     diagnostics.reject,
        diagnostics.interrupt_raw,                            failed_wait,
    });
    try output.print("pre-request hp_raw=0x{x}\r\n", .{pre_request_interrupt_raw});
    try output.print("live hp_raw=0x{x} hp_ena=0x{x} lp_raw=0x{x} pwr0=0x{x} pwr1=0x{x} tar1=0x{x}\r\n", .{
        pmu.INT_RAW.raw, pmu.HP_INT_ENA.raw, pmu.LP_INT_RAW.raw, pmu.LP_CPU_PWR0.raw, pmu.LP_CPU_PWR1.raw, p.LP_TIMER.TAR1_HIGH.raw,
    });
    if (boot_journal.evidence_ready) try output.print("live seq={d} consumed={d} fault={d}/{d} cause=0x{x} pc=0x{x}\r\n", .{
        words[1], words[9], words[10], words[11], words[13], words[12],
    });
    if (boot.reset == 1) {
        try output.print("boot SRAM invalid after chip reset raw=0x{x}\r\n", .{boot_reset_raw});
    } else if (boot.reset == 0x0f) {
        try output.print("boot brownout raw=0x{x} retained_injection={d}\r\n", .{ boot_reset_raw, @intFromBool(boot_retained_injection) });
    }
    if (boot_evidence_ready and (boot.reset != 0x0f or boot_retained_injection)) {
        try output.print("boot seq={d} consumed={d} fault={d}/{d} mepc=0x{x} mcause=0x{x} mtval=0x{x}\r\n", .{
            raw_at_boot.mem[1],  raw_at_boot.mem[9],  raw_at_boot.mem[10], raw_at_boot.mem[11],
            raw_at_boot.mem[12], raw_at_boot.mem[13], raw_at_boot.mem[14],
        });
    }
    try output.print("lp timer raw=0x{x} ena=0x{x} agg=0x{x}\r\n", .{
        p.LP_TIMER.LP_INT_RAW.raw, p.LP_TIMER.LP_INT_ENA.raw, p.LP_PERI.INTERRUPT_SOURCE.raw,
    });
    if (boot_journal.evidence_ready) try output.print("lp starts={d} command={d}/{d} irq={d} fault value=0x{x} sources=0x{x}\r\n", .{
        profile.starts.*, words[0], profile.ready.*, profile.irq_entries.*, words[14], words[15],
    });
    try output.print("hp irq={d}/{d}/{d}\r\n", .{ hp_irq_entries, hp_software_captures, hp_exception_captures });
    if (comptime profile.variant == .ocode_snapshot_timeout) {
        if (ocode_wake_before) |wake| {
            const after = hp_clocks();
            try output.print("LP_OCODE clocks_before=0x{x}/0x{x}/0x{x} clocks_after=0x{x}/0x{x}/0x{x} wake_before=0x{x} timeout_on_xtal={d}\r\n", .{
                ocode_clocks[0], ocode_clocks[1], ocode_clocks[2], after[0], after[1], after[2], wake, @intFromBool(ocode_timed_out_on_xtal),
            });
        }
    }
}

fn run() !u8 {
    if (comptime profile.variant == .uart_calibration_timeout) return preflight_refusal();
    if (comptime profile.variant == .ocode_snapshot_timeout) return ocode_refusal();
    const evidence = lp.boot();
    if (comptime profile.variant == .recovery_canary) return recovery_canary(evidence);
    if ((comptime injects_hp_reset()) and boot_decision == .continuation and evidence.reset == expected_hp_reset) {
        try require_hp_reset_witness(evidence);
    }
    if (evidence.classification == .unknown) return unknown_boot();
    try lp.startup_result();
    if (injection_error) return error.InjectionFailed;
    if (comptime profile.paired) {
        if (evidence.classification == .cold) {
            if (trial_id != null) return error.UnexpectedColdReset;
            try receive_trial();
        } else if (trial_id == null) return error.MissingTrialId;
    }
    if (comptime profile.shared_irq != .none or profile.variant == .timer_irq or profile.variant == .timer_pmu) {
        if (evidence.classification == .cold) try wait_raw("LP reached main", lp_started);
    }
    if (comptime profile.shared_irq != .none) return shared_irq();
    if (comptime profile.debugger) return debugger();
    if (comptime profile.stop) return stop_lp();
    switch (profile.variant) {
        .timer_irq => return timer_irq(evidence),
        .timer_pmu => return timer_pmu(evidence),
        .debug_pmu_attached => return debug_pmu_timer(),
        .independent_wake => return independent_wake(evidence),
        .uart_irq, .uart_pmu => return uart_detector(evidence),
        .attach, .mismatch, .stop_interrupted, .power_cycle => return attach_or_stop(evidence),
        .lp_irq_kick, .lp_irq_uart, .lp_irq_gpio, .lp_irq_timer, .debug_irq_attached => return lp_irq(),
        else => return wake_test(evidence),
    }
}

fn injects_hp_reset() bool {
    return profile.uart_deep or profile.shared_irq == .attach or switch (profile.variant) {
        .timer_irq, .attach, .mismatch, .stop_interrupted, .power_cycle => true,
        else => false,
    };
}

fn require_hp_reset_witness(evidence: lp.BootEvidence) !void {
    if (evidence.reset != expected_hp_reset or reset_attempts != journal.reset_attempt_limit or boot_reset_step != .trigger)
        return error.MissingResetStrobe;
}

fn recovery_canary(evidence: lp.BootEvidence) !u8 {
    if (canary_recovered) {
        if (evidence.classification != .cold) return error.WrongRecoveryReset;
        if (boot_step == 0 or !canary_setup_recorded) return error.MissingRecoverySetup;
        if (boot_step != @backingInt(hal.sleep.Step.request) or !boot_canary_entered)
            return error.RecoveryBeforeDeepEntry;
        return 1;
    }
    if (evidence.classification != .cold) return error.ExpectedColdStart;
    try lp.startup_result();
    clear_sleep_start();
    const low = hal.rng.random_u32();
    const high = hal.rng.random_u32();
    profile.canary_id.* = (@as(u64, high) << 32) | low;
    profile.canary_usb_timeout.* = 0;
    profile.fence();
    profile.canary_attempt.* = canary_pending_tag;
    profile.fence();
    sleep(.{}) catch |err| {
        canary_usb_timeout = profile.canary_usb_timeout.* != 0;
        profile.canary_attempt.* = 0;
        profile.fence();
        return err;
    };
}

fn offer_canary_start() void {
    // The watchdog is already running. Leave time for PMU entry inside its
    // 450,000 slow ticks (RC_SLOW nominally 136 kHz, TRM v1.2 §8.2.3).
    var storage: [64]u8 = undefined;
    const id = profile.canary_id.*;
    canary_id = id;
    const line = std.fmt.bufPrint(&storage, "\r\n" ++ canary_start_line, .{id}) catch
        @panic("canary START exceeds buffer");
    offer_console(line, 1500, profile.canary_usb_timeout, false);
}

fn hp_clocks() [3]u32 {
    return .{ p.PCR.SYSCLK_CONF.raw, p.PCR.CPU_FREQ_CONF.raw, p.PCR.AHB_FREQ_CONF.raw };
}

fn ocode_refusal() !u8 {
    if (!ocode_pads_off) return error.UsbPadsEnabledDuringOcode;
    if (!ocode_reattached) return error.UsbPadsOffAfterOcode;
    if (lp.boot().reset != 1) return error.ExpectedPowerOn;
    if (lp.startup_result()) |_| return error.AcceptedFailedCalibration else |err| {
        if (err != error.Timeout or lp.startup_phase() != .cold_setup_failed)
            return error.WrongStartupRefusal;
    }
    if (ocode_wake_before == null or !ocode_timed_out_on_xtal or !std.meta.eql(ocode_clocks, hp_clocks()) or
        p.PCR.SYSCLK_CONF.read().SOC_CLK_SEL != 1)
        return error.MissingOcodeClockRestore;
    if (words[6] != 0 or pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN != ocode_wake_before.? or
        pmu.LP_INT_RAW.read().HP_SW_TRIGGER_INT_RAW != 0)
        return error.LaunchedAfterOcodeTimeout;
    return 1;
}

const Snapshot = struct {
    mem: [16]u32,
    mux: u32,
    hold: u32,
    selection: u8,
    io: u32,
    gates: u32,
    detector: u32,
    timer: u32,
    clocks: u32,

    fn read() Snapshot {
        var result: Snapshot = undefined;
        for (&result.mem, 0..) |*word, i| word.* = words[i];
        result.mux = aon.GPIO_MUX.raw;
        result.hold = aon.GPIO_HOLD0.raw;
        result.selection = aon.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_SEL;
        const gates = p.LP_PERI.CLK_EN.read();
        result.io = if (gates.LP_IO_CK_EN != 0) p.LP_IO.GPIO2.raw else 0;
        result.gates = @bitCast(gates);
        result.detector = p.LP_PERI.MEM_CTRL.raw;
        result.timer = p.LP_TIMER.TAR1_HIGH.raw;
        result.clocks = p.LP_CLKRST.LP_CLK_CONF.raw;
        return result;
    }
};

fn preflight_refusal() !u8 {
    if (lp.startup_result()) |_| return error.AcceptedUnsupportedLaunch else |err| {
        if (err != error.Timeout or lp.startup_phase() != .preflight_failed)
            return error.WrongStartupRefusal;
    }
    if (!std.meta.eql(raw_at_boot, Snapshot.read())) return error.PreflightWroteLpState;
    return 1;
}

fn start_command(stage: u32, input: u32) !void {
    profile.stage.* = stage;
    try lp.kick(input);
}

fn timer_irq(evidence: lp.BootEvidence) !u8 {
    if (p.LP_PERI.CLK_EN.read().LP_IO_CK_EN == 0) return error.MissingLpIoClock;
    switch (evidence.classification) {
        .cold => {
            offer_console("\r\nLP_TIMER_IRQ step=first_sleep\r\n", 750, null, false);
            try exercise_unclaimed_pad();
            try start_command(1, commands.timer);
            try sleep(.{});
        },
        .deep_attach => {
            const stage = profile.stage.*;
            const result = try result_from_deep(evidence);
            if (result.sequence != stage or result.payload[0] != stage or result.payload[1] != 1)
                return error.ReloadedOrMissingProgress;
            if (profile.irq_captures[3] != stage or !target1_idle()) return error.MissingTarget1Vector;
            if (stage == 1) {
                offer_console("\r\nLP_TIMER_IRQ step=second_sleep\r\n", 750, null, false);
                try start_command(2, commands.timer_again);
                try sleep(.{});
            }
            if (stage != 2) return error.WrongStage;
            profile.saved.* = p.LP_TIMER.TAR1_HIGH.raw;
            profile.stamp.* = p.LP_CLKRST.LP_CLK_CONF.raw;
            profile.stage.* = 3;
            try reset_hp();
        },
        .attach => {
            if (profile.stage.* != 3 or evidence.cause.raw != 0 or profile.starts.* != 1 or
                p.LP_TIMER.TAR1_HIGH.raw != profile.saved.* or p.LP_CLKRST.LP_CLK_CONF.raw != profile.stamp.* or
                Snapshot.read().io != raw_at_boot.io)
                return error.ChangedRetainedConfiguration;
            const boot_gates: @TypeOf(p.LP_PERI.CLK_EN.read()) = @bitCast(raw_at_boot.gates);
            if (boot_gates.LP_IO_CK_EN == 0) return error.MissingRetainedLpIoClock;
            try exercise_unclaimed_pad();
            return 3;
        },
        else => return error.WrongBoot,
    }
}

fn exercise_unclaimed_pad() !void {
    hal.lp_io.apply(2, .{ .output = true, .initial_level = 1 });
    const selected = aon.GPIO_MUX.read().SEL & 4 != 0;
    const output = p.LP_IO.OUT_ENABLE.read().ENABLE & 4 != 0;
    hal.lp_io.release(2);
    if (!selected or !output or aon.GPIO_MUX.read().SEL & 4 != 0 or
        p.LP_IO.OUT_ENABLE.read().ENABLE & 4 != 0)
        return error.UnclaimedLpPadDidNotRoundTrip;
}

fn timer_pmu(evidence: lp.BootEvidence) !u8 {
    if (pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN != 0x11 or
        pmu.LP_CPU_PWR0.read().LP_CPU_SLP_RESET_EN == 0) return error.WrongLpWakeSources;
    if (evidence.classification == .cold) {
        // Leave LP parked with no target 1 or software publication. Target 0
        // supplies a real HP wake cause that LP cannot raise again.
        try wait_pmu_request(0, target1_idle);
        profile.stage.* = 1;
        try sleep(.{ .timer_ticks = 90_000 });
    }
    if (profile.stage.* == 1) {
        try verify_timer_wake_retained(evidence);
        clear_sleep_start();
        try start_command(2, commands.timer);
        try sleep(.{});
    }
    if (profile.stage.* != 2 or profile.timer_hold_request.* == 0)
        return error.MissingPmuSleepWitness;
    if (!store9_saved_and_timer_idle() or evidence.store9 != 0x1001) return error.MissingStore9Backup;
    if (evidence.cause.raw != 0x800 or !evidence.cause.bit31_unknown) return error.WrongBackupWake;
    const result = try result_from_deep(evidence);
    if (result.sequence != 1 or result.payload[0] != 1 or result.payload[1] < 2 or
        result.payload[3] != 2 or profile.pmu_continuations.* != 0)
        return error.MissingLpRestart;
    try lp.kick(commands.report_again);
    const next = try await_result();
    if (next.sequence != 2 or next.payload[0] != 2 or aon.STORE9.raw != 1) return error.StaleStore9Backup;
    return 3;
}

fn verify_timer_wake_retained(evidence: lp.BootEvidence) !void {
    if (evidence.classification != .deep_attach or evidence.cause.raw != profile.hp_timer_wake or
        profile.pmu_restarts.* != 0 or profile.count.* != 0)
        return error.MissingTarget0Wake;

    // Retire the one-shot before LP runs. Check that doing so did not
    // erase the latched wake cause we are about to test.
    p.LP_TIMER.TAR0_HIGH.modify(.{ .MAIN_TIMER_TAR_EN0 = 0 });
    profile.fence();
    if (pmu.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE != profile.hp_timer_wake)
        return error.MissingTarget0Wake;

    const previous_request = profile.pmu_requests.*;
    try lp.kick(commands.timer_hold);
    try wait_raw("target 1 restarted LP after the sleep request", timer_hold_restarted);
    const request = profile.timer_hold_vector_request.*;
    const sample = profile.timer_sleep_sample.*;
    const state: profile.TimerSleepSample.State = @bitCast(sample.state);
    const live = pmu.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE;
    const restart_live = profile.saved.*;
    if (request <= previous_request or state.request != request or !state.target_armed or state.backed_up or
        sample.live != profile.hp_timer_wake or profile.count.* != 0 or software_pending())
        return error.MissingPmuSleepWitness;
    if (restart_live != profile.hp_timer_wake or live != profile.hp_timer_wake)
        return error.ChangedPmuTimerWake;
    // The vector capture precedes foreground service of the compare.
    // Wait for its next idle request before changing the LP command phase.
    try wait_pmu_request(request, target1_idle);
    profile.timer_hold_request.* = request;
    profile.fence();
}

fn timer_hold_restarted() bool {
    return profile.pmu_restarts.* == 1 and target1_idle();
}

fn store9_saved_and_timer_idle() bool {
    return target1_idle() and aon.STORE9.raw == 0x1001;
}

fn independent_wake(evidence: lp.BootEvidence) !u8 {
    const ext1: hal.sleep.Ext1Wake = .{ .pins = 8, .levels = 8 };
    if (evidence.classification == .cold) {
        profile.saved.* = p.LP_IO.GPIO2.raw;
        profile.stage.* = 1;
        try sleep(.{ .timer_ticks = 90_000 });
    }
    if (evidence.classification != .deep_attach or profile.starts.* != 1 or p.LP_IO.GPIO2.raw != profile.saved.*)
        return error.LpPadChanged;
    switch (profile.stage.*) {
        1 => {
            if (evidence.cause.raw != 0x10) return error.WrongTimerWake;
            try verify_lp_progress(commands.report, 1);
            clear_sleep_start();
            try start_command(2, commands.deep_entry);
            try sleep(.{ .ext1 = ext1 });
        },
        2 => {
            if (evidence.cause.raw != 2 or evidence.cause.gpio_pins != 8) return error.WrongExt1Wake;
            try verify_lp_progress(commands.report_again, 2);
            // LP lowered GPIO0 before reporting progress. Wait for the peer
            // to release GPIO3 before arming the paired stimulus.
            try wait_raw("boundary_pads_low", boundary_pads_low);
            profile.stage.* = 3;
            profile.fence();
            sleep(.{ .ext1 = ext1 }) catch |err| {
                if (err != error.Rejected or diagnostics.reject & 0x802 == 0 or diagnostics.reject & ~@as(u32, 0x802) != 0 or
                    p.LP_IO.GPIO2.raw != profile.saved.* or profile.starts.* != 1)
                    return err;
                try verify_boundary_latches(diagnostics.reject);
                return finish_boundary(.rejected, diagnostics.reject);
            };
        },
        3 => {
            if (evidence.cause.raw & 0x802 == 0 or evidence.cause.raw & ~@as(u32, 0x802) != 0)
                return error.WrongBoundaryWake;
            if (evidence.cause.ext1 and evidence.cause.gpio_pins != 8) return error.WrongExt1Wake;
            return finish_boundary(.woke, evidence.cause.raw);
        },
        else => return error.WrongStage,
    }
}

fn clear_sleep_start() void {
    // Retire the sleep-start latch left by the preceding sleep.
    pmu.LP_INT_CLR.write(.{ .ACTIVE_SWITCH_SLEEP_START_INT_CLR = 1 });
}

fn boundary_pads_low() bool {
    return p.LP_IO.IN.read().DATA_NEXT & 12 == 0;
}

fn verify_lp_progress(command: u32, sequence: u32) !void {
    try lp.kick(command);
    const result = try await_result();
    if (result.sequence != sequence or result.payload[0] != sequence or
        result.payload[1] != 1 or profile.ready.* != command)
        return error.MissingLpProgress;
}

fn verify_boundary_latches(bits: u32) !void {
    if (bits & 2 != 0 and aon.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_STATUS & 8 == 0)
        return error.MissingExt1Latch;
}

fn finish_boundary(outcome: BoundaryOutcome, cause: u32) !u8 {
    // HP reaches this once, on either PMU rejection or deep boot. Both
    // paths consume the same LP publication through the retained drain.
    const result = try await_result();
    if (result.sequence != 3 or result.payload[0] != 4 or result.payload[1] != 1 or
        profile.boundary_gpio_captures.* != 1)
        return error.WrongBoundaryGpioCapture;
    boundary_outcome = outcome;
    boundary_cause = cause;
    return 3;
}

fn uart_detector(evidence: lp.BootEvidence) !u8 {
    if (evidence.classification == .cold) {
        try start_uart_command(1, commands.uart_entry, 0);
        try sleep(.{});
    }
    if (evidence.classification == .attach and profile.stage.* == 2) {
        if (p.LP_PERI.MEM_CTRL.read().UART_WAKEUP_EN != 0 or pmu.INT_RAW.read().SW_INT_RAW == 0 or
            (try lp.drain()) != null)
            return error.BadConsumptionRecovery;
        const limit = deadline(3500);
        while (profile.witness.* == 0 or p.LP_PERI.MEM_CTRL.read().UART_WAKEUP_EN == 0) {
            if (expired(limit)) return error.MissingRearm;
        }
        if (words[1] != 1 or pmu.INT_RAW.read().SW_INT_RAW != 0) return error.AcceptedClosedWindow;
        try start_uart_command(3, commands.uart_entry_again, boot_pmu_requests);
        try sleep(.{});
    }
    if (evidence.classification != .deep_attach or evidence.cause.raw != 0x800)
        return error.WrongUartWake;
    const expected: u32 = if (profile.stage.* == 1) 1 else 2;
    if (comptime profile.variant == .uart_pmu) {
        if (pmu_clock_starts.* != expected or profile.pmu_restarts.* != expected or
            profile.pmu_continuations.* != 0 or profile.irq_captures[1] != 0)
            return error.MissingPmuUartCapture;
    } else {
        if (profile.irq_captures[1] != expected) return error.MissingUartVector;
    }
    if (profile.stage.* == 1) {
        // Inspect without consuming first so the reset injection only follows
        // a verified match delivered after the peer's non-match interval.
        if (words[1] != 1 or words[2] != 0x4c5021 or profile.uart_nonmatch_sent.* != 1)
            return error.PrematureUartWake;
        _ = try lp.drain(); // The after-consumption hook resets HP here.
        return error.ResetInjectionDidNotRun;
    }
    const result = try result_from_deep(evidence);
    if (profile.stage.* != 3 or result.sequence != 2 or result.payload[0] != 0x4c5021 or profile.witness.* != 1 or profile.uart_nonmatch_sent.* != 3)
        return error.WrongSecondResult;
    return 3;
}

fn uart_detector_ready() bool {
    if (!uart_armed_in_isolation() or pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN != 0x13)
        return false;
    return if (profile.variant == .uart_pmu) true else in_wait() and !stalled();
}

fn start_uart_command(comptime stage: u32, input: u32, previous_requests: u32) !void {
    defer if (profile.variant == .uart_pmu) pmu_clock_channel.enable(false);
    if (comptime profile.variant == .uart_pmu) {
        try configure_pmu_clock_witness();
        try wait_pmu_request(previous_requests, uart_detector_ready);
        try arm_pmu_clock_witness();
    } else try wait_raw("uart_detector_ready", uart_detector_ready);
    if (stage == 1 and p.LP_IO.IN.read().DATA_NEXT & 5 != 0) return error.EarlyNonmatchStrobe;
    try start_command(stage, input);
    if (comptime profile.variant == .uart_pmu) try wait_pmu_clock_start();
}

fn uart_armed_in_isolation() bool {
    return target1_idle() and !kick_pending() and p.LP_PERI.MEM_CTRL.read().UART_WAKEUP_EN != 0 and
        p.LP_UART.INT_ENA.read().WAKEUP_INT_ENA != 0 and p.LP_UART.INT_RAW.read().WAKEUP_INT_RAW == 0;
}

fn wake_test(evidence: lp.BootEvidence) !u8 {
    if (evidence.classification == .cold) {
        profile.stage.* = 1;
        if (comptime profile.gpio_deep) {
            try wait_raw("gpio_irq_ready", gpio_irq_ready);
            clear_sleep_start();
            try lp.kick(commands.deep_entry);
        }
        switch (profile.variant) {
            .i2c, .trap, .panic, .safety_panic, .unhandled_irq, .unowned_source, .fault_before_deadline, .fault_after_deadline => try lp.kick(commands.timer),
            else => {},
        }
        sleep(.{}) catch |err| {
            if (injection_error or err != error.Rejected) return err;
            return switch (profile.variant) {
                .result_before_request => if (software_raw(pre_request_interrupt_raw) and
                    !exception_raw(pre_request_interrupt_raw) and try verify_rejected_result()) 1 else error.MissingResultRejection,
                .result_at_request => if (diagnostics.reject == 0x800 and try verify_rejected_result()) 1 else error.MissingResultRejection,
                .trap_before_check => if (exception_raw(diagnostics.interrupt_raw) and try verify_fault(.trap)) 1 else error.MissingTrapRejection,
                else => err,
            };
        };
    }
    if (evidence.classification != .deep_attach) return error.WrongBoot;
    switch (profile.variant) {
        .trap, .panic, .safety_panic, .unhandled_irq, .unowned_source, .trap_after_check, .fault_before_deadline, .fault_after_deadline => {
            if (!evidence.cause.trap) return error.MissingTrapWake;
            if (profile.variant == .trap_after_check) {
                if (evidence.cause.software) return error.SoftwareWakeNotIsolated;
                profile.stage.* = 2;
            }
            const kind: lp.FaultKind = switch (profile.variant) {
                .panic, .safety_panic => .panic,
                .unhandled_irq => .unhandled_irq,
                .unowned_source => .unowned_source,
                else => .trap,
            };
            if (profile.variant == .fault_after_deadline) {
                if (try lp.fault() != .fault_record_unavailable) return error.FaultDeadlineNotExercised;
                profile.stage.* = 2;
                try wait_raw("fault_committed", fault_committed);
            }
            if (!try verify_fault(kind)) return error.WrongFault;
            return 1;
        },
        .gpio, .pulse, .i2c, .result_at_request => {
            const result = try result_from_deep(evidence);
            const expected: u32 = switch (profile.variant) {
                .gpio, .pulse => 4,
                .i2c => 0x80,
                else => 1,
            };
            if (result.payload[0] != expected or result.sequence != 1) return error.WrongResult;
            if (comptime profile.variant == .gpio or profile.variant == .pulse) {
                const edges: u32 = if (profile.variant == .pulse) 3 else 1;
                if (result.payload[2] != edges or profile.irq_captures[2] != edges)
                    return error.MissingGpioVector;
            }
            if (profile.variant == .i2c and result.payload[3] != 3) return error.MissingI2cGuards;
            return if (profile.variant == .i2c) 2 else 1;
        },
        else => return error.UnexpectedDeepBoot,
    }
}

fn verify_rejected_result() !bool {
    const result = (try lp.drain()) orelse return false;
    return result.sequence == 1 and result.payload[0] == 1;
}

fn fault_committed() bool {
    return words[10] == 2;
}

fn verify_fault(kind: lp.FaultKind) !bool {
    switch (try lp.fault()) {
        .record => |first| {
            if (first.kind != @backingInt(kind) or
                profile.fault_sp.* < hal.lp_core.sram_base + hal.lp_core.image_limit or profile.fault_sp.* > 0x5000_3a00) return false;
            const csrs = profile.trap_csrs.*;
            if (kind == .trap or kind == .unhandled_irq) {
                if (!std.mem.eql(u32, &csrs, &.{ first.mepc, first.mcause, first.mtval })) return false;
            }
            switch (kind) {
                .trap => if (first.mepc != profile.observed.* or first.mcause != 2 or first.sources != 0) return false,
                .panic => if (first.mepc != profile.observed.* or first.mepc < hal.lp_core.sram_base or
                    first.mepc >= hal.lp_core.sram_base + hal.lp_core.image_limit or first.mcause != 0 or first.mtval != 0 or first.sources != 0) return false,
                .unhandled_irq => {
                    if (first.mepc < hal.lp_core.sram_base or first.mepc >= hal.lp_core.sram_base + hal.lp_core.image_limit or
                        first.mcause != 0x8000_001e or first.sources != 1 << 5) return false;
                },
                .unowned_source => if (first.mepc != 0 or first.mcause != 0 or first.mtval != 0 or
                    first.sources != 1 << 5 or profile.trap_csrs[1] != 0) return false,
            }
            if (comptime profile.stop_phase == .faulted) return true;
            const starts = profile.starts.*;
            const count = profile.count.*;
            hal.time.sleep_ms(20);
            const second = try lp.fault();
            return second == .record and std.meta.eql(first, second.record) and profile.starts.* == starts and profile.count.* == count;
        },
        else => return false,
    }
}

fn shared_irq() !u8 {
    if (lp.boot().classification == .cold) switch (profile.shared_irq) {
        .awake => try stage_shared_irq(),
        .attach => try reset_hp(),
        .rollback => {
            if (profile.mask_software_first) {
                try lp.kick(commands.report);
                try wait_raw("software_masked", software_masked);
            }
            sleep(.{}) catch |err| {
                if (err != error.Rejected or !software_raw(pre_request_interrupt_raw)) return err;
            };
        },
        else => unreachable,
    };
    if (injection_error) return error.InjectionFailed;
    if (profile.shared_irq == .awake) {
        try wait_raw("both_sources_masked", both_sources_masked);
    } else if (!transition_masked) return error.MissingTransitionMask;
    const initial = sample_hp_captures();
    const expected_software: u32 = @intFromBool(profile.shared_irq == .awake or
        (profile.shared_irq == .rollback and profile.mask_software_first));
    const expected_exception: u32 = @intFromBool(profile.shared_irq == .awake);
    const expected_entries: u32 = if (profile.shared_irq == .awake)
        (if (profile.mask_software_first) 2 else 1)
    else
        expected_software;
    if (initial.software != expected_software or initial.exception != expected_exception or initial.entries != expected_entries)
        return error.WrongSharedIrqCapture;
    const result = (try lp.drain()) orelse return error.LostSharedIrqResult;
    if (result.sequence != 1 or !try verify_fault(.trap) or !exception_pending())
        return error.LostSharedIrqFault;
    if (software_pending() or software_masked()) return error.DidNotRearmSoftware;

    // Release the LP terminal doorbell after rearm to exercise the
    // source-13 vector with the preserved exception still masked.
    if (!std.meta.eql(initial, sample_hp_captures())) return error.UnexpectedSharedIrq;
    profile.stage.* = 1;
    profile.fence();
    try wait_raw("software_masked", software_masked);
    const next = sample_hp_captures();
    if (next.software -% initial.software != 1 or next.exception != initial.exception or next.entries -% initial.entries != 1 or
        !exception_pending() or !exception_masked())
        return error.MissingSharedIrqRearm;
    if ((try lp.drain()) != null or software_pending() or software_masked() or
        !exception_pending() or !exception_masked() or !std.meta.eql(next, sample_hp_captures()) or
        injection_error or drain_mask_checks != 2)
        return error.RepeatedSharedIrq;
    return 1;
}

fn witness_transition_masking() void {
    transition_masked = !microzig.interrupt.globally_enabled() and both_sources_masked();
    if (!transition_masked) injection_error = true;
}

fn sample_hp_captures() struct { entries: u32, software: u32, exception: u32 } {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return .{ .entries = hp_irq_entries, .software = hp_software_captures, .exception = hp_exception_captures };
}

fn stage_shared_irq() !void {
    const was_enabled = microzig.interrupt.globally_enabled();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (comptime profile.shared_irq == .attach)
        pmu.HP_INT_ENA.modify(.{ .SW_INT_ENA = 1, .LP_CPU_EXC_INT_ENA = 1 });
    try lp.kick(commands.report);
    try wait_raw("software_pending", software_pending);
    if (profile.mask_software_first) {
        if (was_enabled) {
            // Allow the live source-13 handler to mask software delivery.
            microzig.cpu.interrupt.enable_interrupts();
            defer microzig.cpu.interrupt.disable_interrupts();
            try wait_raw("software_masked", software_masked);
        } else {
            pmu.HP_INT_ENA.modify(.{ .SW_INT_ENA = 0 });
        }
    }
    try lp.kick(commands.trap);
    try wait_raw("exception_pending", exception_pending);
}

fn lp_irq() !u8 {
    if (lp.boot().classification != .cold) return error.ExpectedColdStart;
    if (comptime profile.variant == .debug_irq_attached) {
        if (!lp.debugger_attached()) return error.WrongDebugCondition;
        if (pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN != 0x11 or
            pmu.LP_CPU_PWR0.read().LP_CPU_SLP_RESET_EN == 0) return error.WrongLpWakeSources;
    }
    const source = switch (profile.variant) {
        .lp_irq_kick => 0,
        .lp_irq_uart => 1,
        .lp_irq_gpio => 2,
        .lp_irq_timer, .debug_irq_attached => 3,
        else => unreachable,
    };
    try wait_raw("lp_irq_ready", lp_irq_ready);
    for (0..2) |index| {
        const captures = profile.irq_captures.*;
        const entries = profile.irq_entries.*;
        const retries = profile.uart_retry_captures.*;
        const acknowledgements = profile.acknowledgements.*;
        switch (profile.variant) {
            .lp_irq_kick => try lp.kick(if (index == 0) commands.report else commands.report_again),
            .lp_irq_timer, .debug_irq_attached => try lp.kick(if (index == 0) commands.timer else commands.timer_again),
            else => try await_stimulus(index + 1),
        }
        try wait_raw("software_pending", software_pending);
        const entered = profile.irq_entries.*;
        const captured = profile.irq_captures.*;
        if (comptime profile.variant == .lp_irq_uart) {
            if (index == 0) {
                // Leave the first result outstanding to exercise the retry
                // window before the drain acknowledgment can reopen UART.
                const limit = deadline(1000);
                while (profile.uart_retry_captures.* == retries) {
                    if (expired(limit)) return error.MissingUartRetryVector;
                }
                if (p.LP_PERI.MEM_CTRL.read().UART_WAKEUP_EN != 0)
                    return error.RearmedBeforeDrain;
            }
        }
        const result = (try lp.drain()) orelse return error.MissingLpIrqResult;
        if (result.sequence != index + 1 or result.payload[2] != index + 1 or result.payload[1] != 1)
            return error.RepeatedLpCapture;
        const limit = deadline(1000);
        while (profile.acknowledgements.* == acknowledgements or !lp_irq_ready()) {
            if (expired(limit)) return error.MissingLpAcknowledgement;
        }
        if (profile.acknowledgements.* -% acknowledgements != 1)
            return error.RepeatedLpAcknowledgement;
        const expected: u32 = if (profile.irq_timer) 2 else 1;
        if (entered -% entries != expected) return error.WrongLpIrqEntryCount;
        for (0..captured.len) |i| {
            const delta: u32 = @intFromBool(i == source or (profile.irq_timer and i == 0));
            if (captured[i] -% captures[i] != delta or profile.irq_captures[i] != captured[i])
                return error.WrongLpIrqCaptureCount;
        }
    }
    return 1;
}

fn await_stimulus(trial: usize) !void {
    var bytes: [128]u8 = undefined;
    const id = trial_id orelse return error.MissingTrialId;
    const message = std.mem.print(&bytes, "\r\nLP_TRIAL id={s} SELFTEST lp_deep_{s} STIMULUS {d} END\r\n", .{
        &id, @tagName(profile.variant), trial,
    }) catch unreachable;
    const limit = deadline(30_000);
    while (!software_pending()) {
        if (expired(limit)) return error.MissingStimulus;
        watchdog.feed();
        _ = usb.write_blocking(message, deadline(100)) catch 0;
        hal.time.sleep_ms(250);
    }
}

fn lp_irq_ready() bool {
    if (kick_pending()) return false;
    const ready = switch (profile.variant) {
        .lp_irq_uart => uart_armed_in_isolation(),
        .lp_irq_gpio => gpio_armed(),
        .lp_irq_timer, .debug_irq_attached => target1_idle(),
        else => true,
    };
    return ready and in_wait() and !stalled();
}

fn gpio_armed() bool {
    const pin = p.LP_IO.PIN2.read();
    return pin.INT_TYPE == 1 and pin.WAKEUP_ENABLE != 0 and p.LP_IO.STATUS.read().INTERRUPT & 4 == 0;
}

fn gpio_irq_ready() bool {
    return !kick_pending() and gpio_armed() and in_wait() and !stalled();
}

fn kick_pending() bool {
    return pmu.LP_INT_RAW.read().HP_SW_TRIGGER_INT_RAW != 0;
}

fn lp_started() bool {
    return profile.starts.* != 0 and !kick_pending();
}

fn target1_idle() bool {
    return p.LP_TIMER.LP_INT_ENA.read().MAIN_TIMER_LP_INT_ENA == 0 and
        p.LP_TIMER.LP_INT_RAW.read().MAIN_TIMER_LP_INT_RAW == 0;
}

fn debug_pmu_timer() !u8 {
    if (lp.boot().classification != .cold or !lp.debugger_attached()) return error.WrongDebugCondition;
    try configure_pmu_clock_witness();
    defer pmu_clock_channel.enable(false);
    var previous_requests: u32 = 0;
    for (0..2) |index| {
        try wait_pmu_request(previous_requests, target1_idle);
        if (pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN != 0x11 or
            pmu.LP_CPU_PWR0.read().LP_CPU_SLP_RESET_EN == 0) return error.WrongLpWakeSources;
        if (index == 0) try expect_debug_stop_refused();
        const starts = profile.starts.*;
        try arm_pmu_clock_witness();
        try lp.kick(if (index == 0) commands.timer else commands.timer_again);
        try wait_pmu_clock_start();
        pmu_clock_channel.enable(false);
        try wait_raw_until("software_pending", software_pending, deadline(3500));
        // The timer result is outstanding. Use the count before the drain
        // acknowledgement as the baseline for the next idle transition.
        previous_requests = profile.pmu_requests.*;
        const result = (try lp.drain()) orelse return error.MissingResult;
        if (result.sequence != index + 1 or result.payload[1] != starts + 2 or
            profile.pmu_restarts.* != index + 1 or profile.pmu_continuations.* != 0 or profile.irq_captures[3] != 0)
            return error.MissingPmuTimerRestart;
    }
    return 1;
}

fn debugger() !u8 {
    const attached = profile.variant == .debug_attached;
    if (lp.debugger_attached() != attached) return error.WrongDebugCondition;
    try configure_pmu_clock_witness();
    defer pmu_clock_channel.enable(false);
    try wait_pmu_request(0, target1_idle);
    const starts = profile.starts.*;
    if (starts != 1 or pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN != 1 or
        (pmu.LP_CPU_PWR0.read().LP_CPU_SLP_RESET_EN == 0) != attached)
        return error.WrongDebugWaitProfile;
    try expect_debug_stop_refused();
    const captures = if (attached) profile.pmu_continuations else profile.pmu_restarts;
    const previous = captures.*;
    try arm_pmu_clock_witness();
    try lp.kick(commands.report);
    try wait_pmu_clock_start();
    try wait_raw("software_pending", software_pending);
    if (captures.* != previous + 1) return error.MissingPmuKickCapture;
    const result = (try lp.drain()) orelse return error.MissingResult;
    if (result.payload[1] != starts + @as(u32, if (attached) 0 else 1))
        return error.WrongLpStartCount;
    if (attached) {
        sleep(.{}) catch |err| {
            if (err != error.DebuggerAttached) return err;
            return 2;
        };
        return error.DebugSleepAccepted;
    }
    return 1;
}

fn expect_debug_stop_refused() !void {
    const before = Snapshot.read();
    const power = pmu.LP_CPU_PWR0.raw;
    const wake = pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN;
    if (lp.stop()) |_| return error.DebugStopAccepted else |err| {
        if (err != error.DebuggerAttached) return err;
    }
    if (lp.startup_phase() != .awake or !std.meta.eql(before, Snapshot.read()) or
        pmu.LP_CPU_PWR0.raw != power or pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN != wake)
        return error.DebugStopChangedState;
}

fn attach_or_stop(evidence: lp.BootEvidence) !u8 {
    if (evidence.classification == .attach) {
        if (profile.variant != .attach or profile.stage.* != 1 or profile.starts.* != 1 or
            raw_at_boot.selection != 8 or raw_at_boot.hold & 8 == 0 or
            aon.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_SEL != 0 or aon.GPIO_HOLD0.raw != raw_at_boot.hold & ~@as(u32, 8))
            return error.DidNotReleaseHeldExt1;
        return 1;
    }
    if (evidence.classification != .cold) return error.ExpectedColdStart;
    if (comptime profile.variant == .power_cycle) {
        // GPIO10 and GPIO11 have no pin on chips with in-package flash.
        const strap = hal.gpio.num(18);
        strap.apply(.{ .input_enable = true, .pull = .down });
        // GPIO18 resets with its pull-up on. Let the pull-down discharge it.
        hal.time.sleep_ms(1);
        if (strap.read() == 1) {
            if (raw_at_boot.selection != 0 or raw_at_boot.hold & 8 != 0) return error.ColdResetRetainedHolds;
            const deadline_start = deadline(1000);
            while (profile.starts.* == 0) {
                if (expired(deadline_start)) return error.MissingColdStart;
            }
            const former = hal.gpio.num(3);
            former.apply(.{ .output_enable = true });
            former.put(1);
            if (profile.starts.* != 1 or aon.GPIO_MUX.read().SEL & 8 != 0) return error.FormerExt1StillOwned;
            return 1;
        }
    }
    profile.stage.* = 1;
    if (comptime profile.variant == .stop_interrupted) {
        try wait_raw("in_wait", in_wait);
        try lp.stop();
        return error.ResetInjectionDidNotRun;
    }
    try wait_raw("LP reached main", lp_started);
    try reset_with_ext1_hold();
}

fn reset_with_ext1_hold() !noreturn {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const gpio3 = 8;
    const ext = aon.EXT_WAKEUP_CNTL.read();
    if (ext.EXT_WAKEUP_SEL != 0 or aon.GPIO_HOLD0.read().GPIO_HOLD0 & gpio3 != 0)
        return error.Ext1AlreadySelectedOrHeld;
    // Cold startup already configured the descriptor's input. Publish the
    // selection before holding it so attach can release exactly this pad.
    // ESP32-C6 TRM v1.2 §7.9 and registers 12.58, 12.60.
    aon.EXT_WAKEUP_CNTL.modify(.{ .EXT_WAKEUP_SEL = gpio3, .EXT_WAKEUP_LV = gpio3, .EXT_WAKEUP_STATUS_CLR = 0 });
    profile.fence();
    aon.GPIO_HOLD0.modify(.{ .GPIO_HOLD0 = aon.GPIO_HOLD0.read().GPIO_HOLD0 | gpio3 });
    defer {
        aon.GPIO_HOLD0.modify(.{ .GPIO_HOLD0 = aon.GPIO_HOLD0.read().GPIO_HOLD0 & ~@as(u32, gpio3) });
        profile.fence();
        aon.EXT_WAKEUP_CNTL.modify(.{ .EXT_WAKEUP_SEL = ext.EXT_WAKEUP_SEL, .EXT_WAKEUP_LV = ext.EXT_WAKEUP_LV, .EXT_WAKEUP_STATUS_CLR = 0 });
    }
    if (aon.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_SEL != gpio3 or aon.GPIO_HOLD0.read().GPIO_HOLD0 & gpio3 == 0)
        return error.MissingExt1Hold;
    if (comptime profile.variant != .attach) words[8] ^= 1; // Inject a mismatched CRC.
    try reset_hp();
}

fn unknown_boot() !u8 {
    switch (profile.variant) {
        .mismatch, .stop_interrupted, .power_cycle => {},
        else => return error.UnexpectedUnknownIdentity,
    }
    try require_hp_reset_witness(lp.boot());
    if (lp.startup_result()) |_| return error.AttachedUnknownIdentity else |err| {
        if (err != error.LpResetRequired or lp.startup_phase() != .unknown) return err;
    }
    if (!std.meta.eql(raw_at_boot, Snapshot.read())) return error.UnknownBootWroteLpState;
    if (profile.variant != .stop_interrupted and (raw_at_boot.hold & 8 == 0 or raw_at_boot.selection != 8))
        return error.NoPriorExt1Hold;
    if (comptime profile.variant == .power_cycle) {
        offer_console("\r\nSELFTEST lp_deep_power_cycle POWER_CYCLE END\r\n", 120_000, null, true);
        return error.MissingPowerCycle;
    }
    return 1;
}

fn stop_lp() !u8 {
    try configure_pmu_clock_witness();
    // The guarded ETM API accepts changes only while the companion is awake.
    defer if (lp.startup_phase() == .awake) pmu_clock_channel.enable(false);
    watchdog.refresh();
    if (comptime profile.stop_phase == .pmu) {
        // Validate the startup sleep by its response to the first doorbell.
        try wait_pmu_request(0, target1_idle);
        if (profile.acknowledgements.* != 0) return error.StartupCountedAsStopAcknowledgement;
        try arm_pmu_clock_witness();
    }
    const startup_starts = profile.starts.*;
    const command = switch (profile.stop_phase) {
        .running => commands.hold_running,
        .faulted => commands.trap,
        else => commands.report,
    };
    try lp.kick(command);
    if (comptime profile.stop_phase == .pmu) {
        try wait_pmu_clock_start();
        pmu_clock_channel.enable(false);
    }
    switch (profile.stop_phase) {
        .faulted => {
            try wait_raw("exception_pending", exception_pending);
            if (!try verify_fault(.trap)) return error.MissingFault;
            try wait_raw("faulted_in_wait", in_wait);
        },
        else => {
            try wait_raw("software_pending", software_pending);
            if (words[1] != 1 or words[2] != 1) return error.MissingStopResult;
            if (comptime profile.stop_phase == .pmu) {
                if (profile.starts.* != startup_starts +% 1) return error.MissingLpRestart;
            }
            switch (profile.stop_phase) {
                .pmu => {
                    const requests = profile.pmu_requests.*;
                    const result = (try lp.drain()) orelse return error.MissingStopResult;
                    if (result.sequence != 1 or result.payload[0] != 1) return error.MissingStopResult;
                    if (comptime profile.stop_race) {
                        try wait_raw("LP reached sleep-request boundary", at_stop_sleep_request);
                    } else {
                        try wait_pmu_request(requests, target1_idle);
                    }
                    if (pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN != 1) return error.WrongLpWakeSources;
                },
                .wfi => try wait_raw("in_wait", in_wait),
                .running => try wait_raw("lp_running", lp_running),
                else => {},
            }
        },
    }
    const before = Snapshot.read();
    stop_power_before = pmu.LP_CPU_PWR0.raw;
    // Arm while HP still owns ETM and leave the route live through the kick.
    try arm_pmu_clock_witness();
    if (lp.debugger_attached()) return error.DebuggerAttached;
    const heartbeat = if (comptime profile.stop_phase == .running) profile.heartbeat.* else {};
    hal.time.sleep_us(100);
    if (comptime profile.stop_phase == .running) {
        if (heartbeat == profile.heartbeat.*) return error.MissingRunningHeartbeat;
    }

    try lp.stop();
    if (injection_error) return error.StopInjectionFailed;
    if (lp.startup_phase() != .stop_requested or pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN != 0)
        return error.MissingStopRequest;

    const stopped_at = hal.time.get_time_since_boot();
    const quiet_sample: microzig.drivers.time.Deadline = .init_relative(stopped_at, .from_ms(1));
    const settled: microzig.drivers.time.Deadline = .init_relative(stopped_at, .from_ms(10));
    while (!expired(quiet_sample)) {}
    const quiet_heartbeat = profile.heartbeat.*;
    while (!expired(settled)) {}
    const settled_clock = pmu_clock_pin.read();
    const settled_heartbeat = profile.heartbeat.*;
    const starts = profile.starts.*;
    const pending_before_kick = kick_pending();
    pmu.HP_LP_CPU_COMM.write(.{ .HP_TRIGGER_LP = 1 });
    const masked = deadline(10);
    while (!expired(masked)) {}
    const masked_wake = pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN;
    const masked_clock = pmu_clock_pin.read();
    const masked_heartbeat = profile.heartbeat.*;
    const after = Snapshot.read();
    const after_starts = profile.starts.*;

    // A fresh clock start with only HP wake enabled proves the witness
    // worked. The raw doorbells are deliberate bench-only controls.
    kick_with_wake_enabled();
    const control = deadline(10);
    while (!expired(control)) {}
    const control_clock = pmu_clock_pin.read();
    pmu.LP_CPU_PWR1.write(.{ .LP_CPU_WAKEUP_EN = 0, .LP_CPU_SLEEP_REQ = 1 });

    if (pending_before_kick or settled_clock != 0 or masked_clock != 0 or
        quiet_heartbeat != settled_heartbeat or settled_heartbeat != masked_heartbeat or
        masked_wake != 0 or starts != after_starts)
        return error.LpActiveAfterStop;
    if (control_clock == 0) return error.MissingPmuClockStart;
    if (after.mem[6] != 0 or
        !std.mem.eql(u32, before.mem[0..6], after.mem[0..6]) or !std.mem.eql(u32, before.mem[10..16], after.mem[10..16]))
        return error.StopChangedRetainedRecords;
    return 1;
}

fn kick_with_wake_enabled() void {
    pmu.LP_CPU_PWR1.write(.{ .LP_CPU_WAKEUP_EN = 1 });
    profile.fence();
    pmu.HP_LP_CPU_COMM.write(.{ .HP_TRIGGER_LP = 1 });
}

fn write_stop_mask(output: *std.Io.Writer, field: []const u8, mask: ?u16) std.Io.Writer.Error!void {
    if (mask) |value|
        try output.print(" {s}=0x{x}", .{ field, value })
    else
        try output.print(" {s}=unsampled", .{field});
}

fn inject_stop_wake() !void {
    const before_mask = stop_wake_before_mask orelse return error.WrongStopInjectionMask;
    if (before_mask != 1) return error.WrongStopInjectionMask;
    const before_remask = stop_wake_before_remask orelse return error.WrongStopInjectionMask;
    switch (before_remask) {
        0 => {
            // HP masked wake and put LP to sleep without a stale store
            // restoring the kick mask. Replay that store before kicking.
            pmu.LP_CPU_PWR1.write(.{ .LP_CPU_WAKEUP_EN = before_mask, .LP_CPU_SLEEP_REQ = 1 });
            profile.fence();
        },
        1 => {}, // LP's stale store already restored the kick mask.
        else => return error.WrongStopInjectionMask,
    }
    const readback = pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN;
    if (before_remask == 0) stop_wake_after_replay = readback;
    if (readback != 1) return error.MissingTransientWakeMask;

    // The following kick must actually start the clock and restart LP.
    hal.time.sleep_ms(1);
    if (pmu_clock_pin.read() != 0 or kick_pending()) return error.UnsolicitedPmuClockStart;

    const starts = profile.starts.*;
    const restarts = profile.pmu_restarts.*;
    profile.stage.* = 2;
    profile.fence();
    pmu.HP_LP_CPU_COMM.write(.{ .HP_TRIGGER_LP = 1 });
    try wait_pmu_clock_start();
    try wait_raw_until("LP running after transient wake", stop_wake_running, deadline(10));
    if (profile.starts.* != starts + 1 or profile.pmu_restarts.* != restarts + 1)
        return error.MissingPmuKickCapture;
    // Clear the intentional start witness before testing the post-stop kick.
    // HP is stopping: keep the ETM route armed and clear only the HP latch.
    pmu_clock_pin.put(0);
    if (pmu_clock_pin.read() != 0 or kick_pending()) return error.UnsolicitedPmuClockStart;
}

fn stop_wake_running() bool {
    return profile.observed.* == 2 and lp_running() and !kick_pending();
}

fn at_stop_sleep_request() bool {
    return profile.observed.* == 1 and !kick_pending();
}

fn trace(step: hal.sleep.Step) void {
    switch (step) {
        .restore_power, .restored, .restore_usb => {},
        else => {
            last_sleep_step = step;
            retained_step.* = reset_tag | @backingInt(step);
            profile.fence();
        },
    }
    switch (step) {
        .usb => if (comptime profile.variant == .recovery_canary) offer_canary_start(),
        .request => switch (profile.variant) {
            .recovery_canary => {
                const reject = pmu.SLP_WAKEUP_CNTL1.read();
                if (pmu.SLP_WAKEUP_CNTL2.read().WAKEUP_ENA == 0 and
                    reject.SLP_REJECT_EN == 0 and reject.SLEEP_REJECT_ENA == 0)
                {
                    profile.canary_attempt.* = canary_setup_tag;
                    profile.fence();
                    canary_setup_recorded = true;
                }
            },
            .result_before_request, .hp_irq_rollback_both => {
                inject(commands.report);
                wait_raw("software_pending", software_pending) catch {
                    injection_error = true;
                };
            },
            .trap_before_check => {
                inject(commands.trap);
                wait_raw("exception_pending", exception_pending) catch {
                    injection_error = true;
                };
            },
            else => {},
        },
        else => {},
    }
}

fn checked_sleep_config(config: hal.sleep.CompanionConfig) error{ MissingRecoveryDeadline, LateWakeTimer }!hal.sleep.CompanionConfig {
    const recovery_ticks = config.bench_reset_ticks orelse return error.MissingRecoveryDeadline;
    if (recovery_ticks == 0) return error.MissingRecoveryDeadline;
    if (config.timer_ticks) |ticks| {
        if (ticks >= recovery_ticks) return error.LateWakeTimer;
    }
    return config;
}

comptime {
    for ([_]hal.sleep.CompanionConfig{ .{}, .{ .bench_reset_ticks = 0 } }) |config| {
        if (checked_sleep_config(config)) |_| {
            @compileError("unguarded bench sleep accepted");
        } else |err| {
            if (err != error.MissingRecoveryDeadline) @compileError("wrong unguarded sleep error");
        }
    }
    _ = checked_sleep_config(.{ .bench_reset_ticks = 450_000 }) catch @compileError("watchdog-only sleep refused");
}

fn sleep(comptime config: hal.sleep.CompanionConfig) (hal.sleep.Error || error{BenchBootLimit})!noreturn {
    if (boot_journal.boots >= journal.boot_limit) return error.BenchBootLimit;
    const selected = comptime blk: {
        if (config.bench_reset_ticks != null) @compileError("bench sleep owns the RTC-watchdog deadline");
        var guarded = config;
        guarded.bench_reset_ticks = if (profile.variant == .recovery_canary) 450_000 else watchdog.recovery_ticks;
        guarded.diagnostics = &diagnostics;
        guarded.trace = trace;
        break :blk checked_sleep_config(guarded) catch |err| @compileError(@errorName(err));
    };
    hal.usb_serial_jtag.logger.flush(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(150))) catch {
        // Keep the reset or sleep test bounded with no host reading.
    };
    return hal.sleep.enter_companion_bench_deep_sleep(selected) catch |err| {
        watchdog.refresh();
        record_transition(.running);
        return err;
    };
}

inline fn inject(input: u32) void {
    // Intentional bench-only injection while the HP lifecycle owns entry.
    words[0] = input;
    profile.fence();
    pmu.HP_LP_CPU_COMM.write(.{ .HP_TRIGGER_LP = 1 });
}

fn result_from_deep(evidence: lp.BootEvidence) !lp.Result {
    if (evidence.classification != .deep_attach or evidence.cause.raw != 0x800)
        return error.WrongWake;
    return (try lp.drain()) orelse error.MissingResult;
}

fn await_result() !lp.Result {
    const limit = deadline(3500);
    while (!expired(limit)) {
        if (try lp.drain()) |result| return result;
    }
    return error.ResultTimeout;
}

fn wait_raw(comptime name: []const u8, comptime ready: fn () bool) error{Timeout}!void {
    return wait_raw_until(name, ready, deadline(1000));
}

fn wait_raw_until(comptime name: []const u8, comptime ready: fn () bool, limit: microzig.drivers.time.Deadline) error{Timeout}!void {
    while (!ready()) {
        if (expired(limit)) {
            failed_wait = name;
            return error.Timeout;
        }
    }
}

fn software_pending() bool {
    return pmu.INT_RAW.read().SW_INT_RAW != 0;
}

fn exception_pending() bool {
    return pmu.INT_RAW.read().LP_CPU_EXC_INT_RAW != 0;
}

fn software_raw(raw: u32) bool {
    const status: @TypeOf(pmu.INT_RAW.read()) = @bitCast(raw);
    return status.SW_INT_RAW != 0;
}

fn exception_raw(raw: u32) bool {
    const status: @TypeOf(pmu.INT_RAW.read()) = @bitCast(raw);
    return status.LP_CPU_EXC_INT_RAW != 0;
}

fn both_sources_masked() bool {
    const enabled = pmu.HP_INT_ENA.read();
    return enabled.SW_INT_ENA == 0 and enabled.LP_CPU_EXC_INT_ENA == 0 and software_pending() and exception_pending();
}

fn exception_masked() bool {
    return pmu.HP_INT_ENA.read().LP_CPU_EXC_INT_ENA == 0;
}

fn software_masked() bool {
    return pmu.HP_INT_ENA.read().SW_INT_ENA == 0;
}

fn stalled() bool {
    return pmu.LP_CPU_PWR0.read().LP_CPU_STALL_RDY != 0;
}

fn wait_pmu_request(previous: u32, comptime idle: fn () bool) error{Timeout}!void {
    const limit = deadline(1000);
    while (!expired(limit)) {
        const request = profile.pmu_requests.*;
        if (request == previous or kick_pending() or !idle()) continue;
        // TRM v1.2 §3.9.2. Allow the 255-cycle stall interval to finish.
        // The subsequent clock-start event is the hardware witness.
        hal.time.sleep_ms(1);
        if (profile.pmu_requests.* == request and !kick_pending() and idle()) return;
    }
    failed_wait = "fresh idle LP PMU request";
    return error.Timeout;
}

const pmu_clock_pin = hal.gpio.num(10);
const pmu_clock_channel = hal.etm.channel(0);

fn configure_pmu_clock_witness() !void {
    hal.etm.apply();
    pmu_clock_pin.apply(.{ .input_enable = true, .output_enable = true });
    // TRM v1.2 §3.8 and Table 11.3-1. The event means the LP clock starts.
    const start: hal.etm.Event = @fromBackingInt(134);
    try pmu_clock_channel.apply(start, hal.etm.gpio_task(10, 0, .set, true));
}

fn arm_pmu_clock_witness() error{UnsolicitedPmuClockStart}!void {
    pmu_clock_channel.enable(false);
    pmu_clock_pin.put(0);
    pmu_clock_channel.enable(true);
    if (pmu_clock_pin.read() != 0 or kick_pending()) return error.UnsolicitedPmuClockStart;
}

fn wait_pmu_clock_start() error{MissingPmuClockStart}!void {
    // In the ordinary debug timer the next compare is at least 32,000
    // slow ticks away (32 ms even at the maximum accepted 1 MHz).
    const limit = deadline(10);
    while (!expired(limit)) {
        if (pmu_clock_pin.read() == 0) continue;
        pmu_clock_starts.* += 1;
        if (comptime profile.variant == .uart_pmu) profile.fence();
        return;
    }
    return error.MissingPmuClockStart;
}

fn in_wait() bool {
    return pmu.LP_CPU_PWR0.read().LP_CPU_WAITI_RDY != 0;
}

fn lp_running() bool {
    return profile.observed.* != 0 and !in_wait() and !stalled();
}

fn deadline(ms: u32) microzig.drivers.time.Deadline {
    return .init_relative(hal.time.get_time_since_boot(), .from_ms(ms));
}

fn expired(limit: microzig.drivers.time.Deadline) bool {
    return limit.is_reached_by(hal.time.get_time_since_boot());
}

fn record_reset_attempt() void {
    reset_attempts += 1;
    const attempt = reset_tag | reset_attempts;
    retained_reset_step.* = 0;
    profile.fence();
    reset_attempt.* = attempt;
    mark_reset(.armed);
}

fn reset_hp() !noreturn {
    try boot_journal.check_reset_budget(reset_attempts);
    if (p.USB_DEVICE.CONF0.read().USB_PAD_ENABLE != 1 or p.USB_DEVICE.CONF0.read().PAD_PULL_OVERRIDE != 0)
        return error.UsbDetachedBeforeReset;
    usb.logger.flush(deadline(150)) catch {
        // Keep the reset test bounded with no host reading.
    };
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    watchdog.refresh();
    record_reset_attempt();
    if (comptime profile.variant == .timer_irq)
        offer_console("\r\nLP_TIMER_IRQ step=restart\r\n", 750, null, false);
    record_transition(.software_reset);
    hal.system.reset_companion_bench(reset_tag | @backingInt(ResetStep.trigger));
}

inline fn mark_reset(step: ResetStep) void {
    retained_reset_step.* = reset_tag | @backingInt(step);
    profile.fence();
}

comptime {
    // IDF v6.1.1 pmu_reg.h. STALL_RDY and WAITI_RDY are distinct.
    const Power = @TypeOf(pmu.LP_CPU_PWR0.read());
    if (@bitOffsetOf(Power, "LP_CPU_STALL_RDY") != 1 or @bitOffsetOf(Power, "LP_CPU_WAITI_RDY") != 0 or
        @bitOffsetOf(@TypeOf(pmu.LP_CPU_PWR1.read()), "LP_CPU_SLEEP_REQ") != 31)
        @compileError("wrong C6 LP stop status or request bit");
}
