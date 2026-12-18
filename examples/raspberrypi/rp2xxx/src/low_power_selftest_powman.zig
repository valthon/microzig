//! RP2350 self-test cases that cross switched-core power loss.

const m = @import("microzig");
const protocol = @import("low_power_selftest_protocol.zig");
const harness = @import("low_power_selftest.zig");
const hal = m.hal;
const lp = hal.low_power;
const aon = hal.rtc;
const POWMAN = m.chip.peripherals.POWMAN;

const run_magic: u32 = 0x4c50_5000;
const scratch_pattern: u32 = 0x51a7_cafe;
const persistent_pattern: u8 = 0x5b;
const alarm_delay_ms = 200;
const gpio_backstop_ms = 1_000;
const gpio_number = 20;
const wake_pin: hal.gpio.Pin = @fromBackingInt(@intCast(gpio_number));

const bootrom_stage = 8;
const gpio_stage = 9;
const waiting_stage = 10;
const debugger_stage = 11;
const bootrom_refusal_stage = 12;
const final_stage = bootrom_refusal_stage + 1;

var held = false;
var held_core_sleep: u32 = 0;
var acknowledged = false;
var hold_next_request = false;
var allow_bootrom_wait = false;
var waiting_reads: u16 = 0;
var cancel_reads: u16 = 0;
var pending_lines: u2 = 0;
var forced_pending: u64 = 0;
var wfi_returns: u8 = 0;
var lead_sample: u64 = 0;
var lead_to_request_ms: u64 = 0;

pub const hooks = struct {
    pub fn powman_allow_bootrom_wait() bool {
        return allow_bootrom_wait;
    }

    pub fn powman_before_request() error{Busy}!bool {
        harness.mark_step();
        if (!hold_next_request) return false;
        hold_next_request = false;
        @atomicStore(bool, &acknowledged, false, .release);
        @atomicStore(bool, &held, true, .release);
        hal.multicore.unpark() catch {
            @atomicStore(bool, &held, false, .release);
            return error.Busy;
        };
        const deadline = hal.time.deadline_in_ms(30);
        while (!@atomicLoad(bool, &acknowledged, .acquire)) {
            if (deadline.is_reached_by(hal.time.get_time_since_boot())) {
                @atomicStore(bool, &held, false, .release);
                return error.Busy;
            }
        }
        // RP2350 §3.8.6.3 and Table 433. MSLEEP is hart-local. Core 1
        // publishes its readback before acknowledging the hold.
        const core0_sleep = if (hal.compatibility.arch == .riscv) m.cpu.csr.msleep.read_raw() else 0;
        const core1_sleep = @atomicLoad(u32, &held_core_sleep, .acquire);
        const sleep_armed = if (hal.compatibility.arch == .riscv)
            !protocol.p1_both_cores_awake(core0_sleep, core1_sleep)
        else
            m.cpu.peripherals.scb.SCR.read().SLEEPDEEP != 0;
        if (!protocol.p1_probe_can_request(@atomicLoad(bool, &held, .acquire), @atomicLoad(bool, &acknowledged, .acquire), sleep_armed))
            return error.Busy;
        // App-owned scratch 4. The high byte identifies the poll-only
        // request and the remaining bytes survive a switched-core restart.
        POWMAN.SCRATCH4.write_raw(0x5000_0000 | (core0_sleep & 7) | ((core1_sleep & 7) << 4));
        return true;
    }

    pub fn powman_waiting(reads: u16, pending: u2) void {
        waiting_reads = reads;
        pending_lines = pending;
    }

    pub fn powman_cancel(reads: u16) void {
        cancel_reads = reads;
    }

    pub fn powman_wfi_returns(count: u8) void {
        wfi_returns = count;
    }

    pub fn powman_lead_sample(now: u64) void {
        lead_sample = now;
    }

    pub fn powman_request_sample(now: u64, poll_only: bool, first_state: u32) void {
        harness.mark_step();
        lead_to_request_ms = now -% lead_sample;
        if (poll_only)
            POWMAN.SCRATCH4.write_raw(POWMAN.SCRATCH4.raw | (1 << 24) | ((first_state & 0x3fff) << 8));
    }

    pub fn powman_observe(waiting: bool) void {
        if (hal.compatibility.arch == .riscv and waiting)
            POWMAN.SCRATCH4.write_raw(POWMAN.SCRATCH4.raw | 0x80);
    }

    pub fn powman_committed() noreturn {
        if (hal.compatibility.arch != .riscv) {
            while (true) m.cpu.wfi();
        }
        // Application SCRATCH3 records completed observational polls.
        // Leave the committed request and all wake configuration alone.
        var polls: u32 = 0;
        while (true) {
            const state = POWMAN.STATE.read();
            if (state.WAITING != 0 and state.PWRUP_WHILE_WAITING == 0 and
                state.REQ_IGNORED == 0 and state.BAD_SW_REQ == 0)
                powman_observe(true);
            polls +|= 1;
            POWMAN.SCRATCH3.write_raw(polls);
        }
    }
};

/// Called on core 1 after it receives the FIFO unpark word.
pub fn core1_unparked() void {
    if (!@atomicLoad(bool, &held, .acquire)) return;
    const sleep = if (hal.compatibility.arch == .riscv) m.cpu.csr.msleep.read_raw() else 0;
    if (hal.compatibility.arch == .riscv) m.cpu.csr.msleep.clear_raw(3);
    defer if (hal.compatibility.arch == .riscv) m.cpu.csr.msleep.write_raw(sleep);
    const active_sleep = if (hal.compatibility.arch == .riscv) m.cpu.csr.msleep.read_raw() else 0;
    @atomicStore(u32, &held_core_sleep, active_sleep, .release);
    @atomicStore(bool, &acknowledged, true, .release);
    while (@atomicLoad(bool, &held, .acquire)) m.cpu.nop();
}

pub fn run() !void {
    POWMAN.SCRATCH0.write_raw(scratch_pattern);
    POWMAN.SCRATCH2.write_raw(0);
    try continue_run(0);
}

pub fn has_continuation() bool {
    const marker = POWMAN.SCRATCH1.raw;
    const stage: u4 = @truncate(marker);
    return marker & ~@as(u32, 0xf) == run_magic and stage < final_stage and
        lp.wake_reason().requested_state != null;
}

/// Consume the app's continuation record after the HAL captured the wake latches.
pub fn resume_boot() bool {
    const marker = POWMAN.SCRATCH1.raw;
    if (!has_continuation()) {
        POWMAN.SCRATCH1.write_raw(0);
        return false;
    }
    const stage: u4 = @truncate(marker);
    POWMAN.SCRATCH1.write_raw(0);
    const waiting_evidence = POWMAN.SCRATCH4.raw;
    const committed_polls = if (hal.compatibility.arch == .riscv) POWMAN.SCRATCH3.raw else 0;
    POWMAN.SCRATCH4.write_raw(0);
    harness.end_case();

    const reason = lp.wake_reason();
    harness.log("P1 stage={d} cause={s} state={any} off_ms={any} last=0x{x} current=0x{x}\r\n", .{
        stage,                        @tagName(reason.cause),       reason.requested_state, reason.off_ms,
        reason.raw.last_swcore_pwrup, reason.raw.current_pwrup_req,
    });
    // POWMAN survives P1. The next request must see the abort IRQs released.
    const clean = POWMAN.INTE.raw == 0;
    switch (stage) {
        0...7 => record_alarm(stage, if (clean) check_alarm(stage) else error.PowmanWakeIrqRetained),
        gpio_stage => {
            disable_ext_output();
            harness.result("p1_gpio", if (!clean) error.PowmanWakeIrqRetained else if (reason.cause == .gpio and reason.gpio_mask & (1 << gpio_number) != 0) {} else error.GpioWakeMissing);
        },
        bootrom_refusal_stage => harness.result("p1_core1", error.ProductionBootromWaitEnteredP1),
        bootrom_stage => harness.result("p1_core1", if (!clean) error.PowmanWakeIrqRetained else if (reason.cause == .alarm) {} else error.BootromAlarmWakeMissing),
        waiting_stage => {
            harness.log("INFO p1_waiting retained msleep0={x} msleep1={x} state={x}", .{
                waiting_evidence & 7, (waiting_evidence >> 4) & 7, (waiting_evidence >> 8) & 0x3fff,
            });
            if (hal.compatibility.arch == .riscv) {
                harness.log("INFO p1_waiting committed polls={d}", .{committed_polls});
                harness.result("p1_waiting", if (!clean) error.PowmanWakeIrqRetained else if (protocol.p1_characterization(waiting_evidence, reason.cause == .alarm, reason.requested_state, reason.off_ms, alarm_delay_ms)) {} else error.PowmanCommitWitness);
            } else {
                harness.result("p1_waiting", error.UnexpectedPowmanRestart);
            }
        },
        debugger_stage => {
            harness.result("p1_debugger", if (!clean) error.PowmanWakeIrqRetained else if (reason.cause == .alarm and reason.raw.scratch7 & (1 << 10) != 0) {} else error.DebuggerWakeMissing);
        },
        else => unreachable,
    }

    const next = if (stage == bootrom_refusal_stage) bootrom_stage + 1 else stage + 1;
    continue_run(next) catch |err| {
        harness.log("P1 continuation failed {s}\r\n", .{@errorName(err)});
    };
    harness.finish();
    return true;
}

fn enter_power_down(domains: lp.Domains, wake: anytype, comptime opts: lp.Options) lp.Error!void {
    harness.suspend_guard();
    defer harness.resume_guard();
    try lp.power_down(domains, wake, opts);
}

fn case_name(stage: u4) []const u8 {
    return switch (stage) {
        0...7 => "p1_alarm",
        gpio_stage => "p1_gpio",
        bootrom_stage => "p1_core1",
        waiting_stage => "p1_waiting",
        debugger_stage => "p1_debugger",
        else => unreachable,
    };
}

fn continue_run(start: u4) !void {
    var stage = start;
    while (stage <= debugger_stage) : (stage += 1) {
        defer harness.end_case();
        try harness.begin_case(case_name(stage), true);
        const ready = if (stage == bootrom_stage)
            hal.multicore.get_core1_state() == .bootrom_wait
        else blk: {
            harness.ensure_core1_parked() catch break :blk false;
            break :blk true;
        };
        if (!ready) {
            if (stage <= 7) record_alarm(stage, error.Core1StateUnavailable) else harness.result(case_name(stage), error.Core1StateUnavailable);
            continue;
        }
        POWMAN.SCRATCH1.write_raw(run_magic | stage);

        const result = switch (stage) {
            0...7 => alarm_request(stage),
            gpio_stage => gpio_request(),
            bootrom_stage => bootrom_request(),
            waiting_stage => waiting_request(),
            debugger_stage => debugger_request(),
            else => unreachable,
        };
        POWMAN.SCRATCH1.write_raw(0);
        try harness.usb_up();

        switch (stage) {
            0...7 => record_alarm(stage, result),
            gpio_stage => {
                disable_ext_output();
                harness.result("p1_gpio", result);
            },
            bootrom_stage => harness.result("p1_core1", result),
            waiting_stage => {
                harness.log("P1 abort waiting_reads={d} cancel_reads={d} pending44_45=0b{b:0>2} wfi_returns={d} lead_to_req_ms={d} forced_pending={x}\r\n", .{
                    waiting_reads, cancel_reads, pending_lines, wfi_returns, lead_to_request_ms, forced_pending,
                });
                harness.result("p1_waiting", result);
            },
            debugger_stage => harness.result("p1_debugger", result),
            else => unreachable,
        }
    }
    POWMAN.SCRATCH2.write_raw(0);
}

fn alarm_request(stage: u4) lp.Error!void {
    @memset(lp.persistent, persistent_pattern);
    harness.usb_down();
    enter_power_down(.{
        .xip = stage & 4 == 0,
        .sram0 = stage & 2 == 0,
        .sram1 = stage & 1 == 0,
    }, .{ .aon_alarm = aon.get_time() + alarm_delay_ms }, .{ .ignore_debugger = true }) catch |err| {
        if (err == error.Timeout) lp.retry_restore() catch return error.Timeout;
        return err;
    };
}

fn check_alarm(stage: u4) !void {
    const reason = lp.wake_reason();
    if (reason.cause != .alarm or reason.requested_state != (8 | stage)) return error.AlarmWakeMissing;
    const off_ms = reason.off_ms orelse return error.OffTimeMissing;
    if (off_ms < alarm_delay_ms - 10) return error.OffTimeTooShort;
    if (POWMAN.SCRATCH0.raw != scratch_pattern) return error.ScratchLost;

    const expected: u8 = if (stage & 1 == 0) persistent_pattern else 0;
    for (lp.persistent) |byte| if (byte != expected) return error.PersistentContentMismatch;
}

fn record_alarm(stage: u4, result: anyerror!void) void {
    result catch |err| {
        const shift: u5 = @as(u5, stage) + (if (err == error.Core1StateUnavailable) @as(u5, 8) else 0);
        POWMAN.SCRATCH2.write_raw(POWMAN.SCRATCH2.raw | (@as(u32, 1) << shift));
        harness.log("P1 alarm domains_off=0x{x} failed {s}\r\n", .{ stage, @errorName(err) });
    };
    if (stage == 7) {
        const failures = POWMAN.SCRATCH2.raw;
        harness.log("P1 alarm failed_states=0x{x} skipped_states=0x{x}\r\n", .{ failures & 0xff, failures >> 8 });
        harness.result("p1_alarm", if (failures & 0xff != 0) error.PowmanAlarmCasesFailed else if (failures != 0) error.Core1StateUnavailable else {});
    }
}

fn gpio_request() lp.Error!void {
    // RP2350 §6.2.3.4: the sequencer drives a dedicated output after SWCORE
    // has powered down. Test whether it also reaches its own PWRUP input.
    wake_pin.set_function(.sio);
    wake_pin.put(0);
    wake_pin.set_direction(.out);
    const config: @TypeOf(POWMAN.EXT_CTRL0.read()) = .{
        .GPIO_SELECT = gpio_number,
        .INIT = 1,
        .INIT_STATE = 0,
        .LP_ENTRY_STATE = 1,
        .LP_EXIT_STATE = 1,
    };
    POWMAN.EXT_CTRL0.write_raw(0x5afe_0000 | @as(u32, @bitCast(config)));
    harness.usb_down();
    try enter_power_down(.{}, .{
        .gpio = &[_]lp.PowerWakePin{.{ .pin = wake_pin, .high = true }},
        .aon_alarm = aon.get_time() + gpio_backstop_ms,
    }, .{ .ignore_debugger = true });
}

fn disable_ext_output() void {
    // RP2350 Table 527: GPIO_SELECT=31 disables the sequencer output.
    POWMAN.EXT_CTRL0.write_raw(0x5afe_0000 | 31);
    wake_pin.set_function(.sio);
    wake_pin.set_direction(.in);
}

fn waiting_request() anyerror!void {
    waiting_reads = 0;
    cancel_reads = 0;
    pending_lines = 0;
    forced_pending = 0;
    wfi_returns = 0;
    defer {
        hold_next_request = false;
        @atomicStore(bool, &held, false, .release);
    }

    harness.usb_down();
    wake_pin.set_function(.sio);
    {
        const pad = wake_pin.get_pads_reg();
        const saved_iso = pad.read().ISO;
        pad.modify(.{ .ISO = 1 });
        defer pad.modify(.{ .ISO = saved_iso });
        enter_power_down(.{}, .{
            .gpio = &[_]lp.PowerWakePin{.{ .pin = wake_pin, .high = true }},
            .aon_alarm = aon.get_time() + alarm_delay_ms,
        }, .{}) catch |err| if (err != error.WakePinUnusable) return err;
    }
    {
        try aon.alarm.set_power_up();
        const checked = enter_power_down(.{}, .{ .gpio = &[_]lp.PowerWakePin{.{ .pin = wake_pin, .high = true }} }, .{});
        try aon.alarm.clear_power_up();
        checked catch |err| if (err != error.WakeSourceOwned) return err;
    }
    {
        // Table 548 ignores invalid sources (including the reset SOURCE).
        // Select an inactive level on a valid pin to test slot ownership.
        const saved = POWMAN.PWRUP3.read();
        defer POWMAN.PWRUP3.write_raw(0x5afe_0000 | (@as(u32, @bitCast(saved)) & 0x1ff));
        POWMAN.PWRUP3.write_raw(0x5afe_0000 | protocol.unowned_powman_slot(gpio_number, wake_pin.read() != 0));
        if (POWMAN.PWRUP3.read().ENABLE == 0) return error.PowmanSlotNotEnabled;
        enter_power_down(.{}, .{ .aon_alarm = aon.get_time() + alarm_delay_ms }, .{}) catch |err| {
            if (err != error.WakeSourceOwned) return err;
        };
    }
    {
        hal.hw.set_alias(&POWMAN.INTF).write_raw(1 << 2);
        defer forced_pending = harness.release_forced_irq(&POWMAN.INTF, &POWMAN.INTS, 1 << 2, &.{ .POWMAN_IRQ_POW, .POWMAN_IRQ_TIMER });
        enter_power_down(.{}, .{ .aon_alarm = aon.get_time() + alarm_delay_ms }, .{}) catch |err| {
            if (err != error.WakeIrqForced) return err;
        };
    }
    enter_power_down(.{}, .{ .aon_alarm = aon.get_time() + 9 }, .{ .ignore_debugger = true }) catch |err| {
        if (err != error.DeadlineTooClose) return err;
    };
    POWMAN.SCRATCH4.write_raw(0);
    if (hal.compatibility.arch == .riscv) POWMAN.SCRATCH3.write_raw(0);
    hold_next_request = true;
    enter_power_down(.{}, .{ .aon_alarm = aon.get_time() + alarm_delay_ms }, .{ .ignore_debugger = true }) catch |err| {
        if (hal.compatibility.arch == .riscv) return error.PowmanCharacterizationReturned;
        if (err != error.Woken) return err;
        if (!@atomicLoad(bool, &acknowledged, .acquire) or pending_lines == 0) return error.WaitingWakeNotObserved;
        if (waiting_reads == 0 or waiting_reads > 500 or cancel_reads == 0 or cancel_reads > 500 or wfi_returns > 16 or lead_to_request_ms >= 10)
            return error.PowmanBoundExceeded;
    };
}

fn bootrom_request() anyerror!void {
    harness.usb_down();
    if (hal.multicore.get_core1_state() != .bootrom_wait) return error.CoreOneAlreadyLaunched;
    POWMAN.SCRATCH1.write_raw(run_magic | bootrom_refusal_stage);
    enter_power_down(.{}, .{ .aon_alarm = aon.get_time() + alarm_delay_ms }, .{ .ignore_debugger = true }) catch |err| {
        if (err != error.Busy) return err;
    };

    // Only the experiment bypasses the production Busy rule. If the bootrom
    // WFI condition is inadequate, the AON alarm can abort POWMAN WAITING.
    POWMAN.SCRATCH1.write_raw(run_magic | bootrom_stage);
    allow_bootrom_wait = true;
    defer allow_bootrom_wait = false;
    try enter_power_down(.{}, .{ .aon_alarm = aon.get_time() + alarm_delay_ms }, .{ .ignore_debugger = true });
}

fn debugger_request() lp.Error!void {
    harness.usb_down();
    try enter_power_down(.{}, .{ .aon_alarm = aon.get_time() + alarm_delay_ms }, .{ .ignore_debugger = true });
}
