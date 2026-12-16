//! Stock-loader reset evidence, warm comparator cleanup and guard retirement.
//! One host arm starts a sequence. Each reset or sleep return requires a nonce.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const sleep = hal.sleep;
const lp = hal.lp_timer;
const usj = hal.usb_serial_jtag;
const console = @import("sleep_h2_console.zig");
const p = microzig.chip.peripherals;
const Periods = @TypeOf(hal.clocks.calibrate_lp() catch unreachable);

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = usj.logger.log, .log_level = .info });

comptime {
    _ = microzig.export_startup();
}

const Case = enum(u32) {
    stale_first_token = 1,
    stale_first_sleep,
    pll_timeout,
    prepare_unwind,
    light_reject,
    light_wake,
    deep_reject,
    unexpected_reset,
    after_unexpected_reset,
};

// LP SRAM outside the image load segments (H2 TRM v1.2 §§4.3, 11.6).
const marker: *volatile [3]u32 = @ptrFromInt(0x5000_00c0);
const signature: u32 = 0x4832_5200;
const pin = 10;

fn mark(case: Case) void {
    marker[2] = @backingInt(case);
    marker[0] = signature;
    marker[1] = ~signature;
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

fn take() ?Case {
    const valid = marker[0] == signature and marker[1] == ~signature;
    marker[0] = 0;
    marker[1] = 0;
    return if (valid) std.enums.fromInt(Case, marker[2]) else null;
}

fn report(ok: bool) noreturn {
    while (true) {
        std.log.info("SELFTEST sleep_h2_recovery DONE pass={d} fail={d}", .{ @intFromBool(ok), @intFromBool(!ok) });
        hal.rom.delay_us(3_000_000);
    }
}

pub fn main() void {
    run() catch |err| {
        std.log.err("SELFTEST sleep_h2_recovery {s}", .{@errorName(err)});
        report(false);
    };
    report(true);
}

fn run() !void {
    const case = take();
    const boot = sleep.wake_cause();
    const recovery = hal.wdt.H2_SleepGuard.take_recovery();
    hal.rom.delay_us(1_500_000);
    var attachment: usj.Attachment = .{};
    _ = usj.wait_for_host(.from_ms(500), &attachment);

    if (case == null) {
        console.wait_for_arm();
        if (recovery != null or boot.wake.raw != 0) return error.StaleInitialBoot;
        try stale_reset(.stale_first_token);
        return error.CpuResetReturned;
    }

    const current = case.?;
    if (boot.reset == .cpu_software)
        _ = usj.reconnect(.{ .attachment = &attachment }) catch |err| switch (err) {};
    try console.check_usb();
    const pending = p.LP_TIMER.INT_RAW.read().SOC_WAKEUP_INT_RAW != 0;
    std.log.info("SELFTEST sleep_h2_recovery case={s} reset=0x{x} wake=0x{x} early_alarm={} pending={} guard={?}", .{
        @tagName(current), @backingInt(boot.reset), boot.wake.raw, boot.early_alarm, pending, recovery,
    });
    if (boot.wake.raw != 0) return error.StaleWake;
    const periods = try hal.clocks.calibrate_lp();
    switch (current) {
        .stale_first_token => {
            if (boot.reset != .cpu_software or pending or !boot.early_alarm) return error.StaleTokenBoot;
            var token: lp.Token = .{};
            try lp.arm_after(&token, Periods.cycles(periods.slow, 250_000));
            if (try lp.pending(&token)) return error.StaleTokenPending;
            try lp.disable(&token);
            try stale_reset(.stale_first_sleep);
            return error.CpuResetReturned;
        },
        .stale_first_sleep => {
            if (boot.reset != .cpu_software or pending or !boot.early_alarm) return error.StaleSleepBoot;
            try timer_return(periods, &attachment);
            return pll_reset(periods, &attachment);
        },
        .pll_timeout => {
            if (boot.reset != .rtc_watchdog or recovery == null or recovery.?.milestone != @backingInt(sleep.RestoreStage.pll_reset_armed))
                return error.PllFallbackWitness;
            return retire_guard(.prepare_unwind, periods, &attachment);
        },
        .prepare_unwind, .light_reject, .light_wake, .deep_reject => {
            if (boot.reset != .rtc_watchdog or recovery != null or take() != null)
                return error.RetiredMarkerReappeared;
            return switch (current) {
                .prepare_unwind => retire_guard(.light_reject, periods, &attachment),
                .light_reject => retire_guard(.light_wake, periods, &attachment),
                .light_wake => retire_guard(.deep_reject, periods, &attachment),
                .deep_reject => unexpected_reset(periods, &attachment),
                else => unreachable,
            };
        },
        .unexpected_reset => {
            // The deliberate reset before a long deep timer must consume the
            // sleep guard marker once and report no deep wake.
            if (boot.reset != .rtc_watchdog or recovery == null or recovery.?.milestone != @backingInt(sleep.RestoreStage.requested))
                return error.ExpectedUnexpectedReset;
            if (hal.wdt.H2_SleepGuard.take_recovery() != null) return error.GuardConsumedTwice;
            return app_reset(.after_unexpected_reset, periods);
        },
        .after_unexpected_reset => {
            if (boot.reset != .rtc_watchdog or recovery != null) return error.UnexpectedMarkerReappeared;
        },
    }
}

fn stale_reset(case: Case) !void {
    flush_logs();
    var token: lp.Token = .{};
    try lp.arm_after(&token, 512);
    for (0..1000) |_| {
        if (try lp.pending(&token)) break;
        hal.rom.delay_us(50);
    } else return error.NoAlarmToPreserve;
    mark(case);
    // CPU-only reset preserves target 0 and its raw latch (TRM Table 7.1-1).
    p.LP_AON.CPUCORE0_CFG.modify(.{ .CPU_CORE0_SW_RESET = 1 });
    hal.rom.delay_us(10_000);
}

fn timer_return(periods: Periods, attachment: *usj.Attachment) !void {
    var d: sleep.Diagnostics = .{};
    const ticks = Periods.cycles(periods.slow, 100_000);
    // Disconnect requires interrupts masked from begin() through finish().
    const usb_cs = microzig.interrupt.enter_critical_section();
    const usb = usj.Disconnect.begin(.{ .attachment = attachment }) catch |err| switch (err) {};
    const result = sleep.enter_light_sleep(.{ .timer_ticks = ticks, .diagnostics = &d });
    _ = usb.finish();
    usb_cs.leave();
    try console.check_usb();
    const wake = try result;
    if (wake.raw != 16 or d.terminal_tick -% d.entry_tick < ticks) return error.StaleSleepWake;
}

fn pll_reset(periods: Periods, attachment: *usj.Attachment) !void {
    std.log.info("SELFTEST sleep_h2_recovery injecting PLL timeout", .{});
    mark(.pll_timeout);
    flush_logs();
    // Disconnect requires interrupts masked from begin() through finish().
    const usb_cs = microzig.interrupt.enter_critical_section();
    const usb = usj.Disconnect.begin(.{ .attachment = attachment }) catch |err| switch (err) {};
    const result = sleep.enter_light_sleep(.{
        .timer_ticks = Periods.cycles(periods.slow, 100_000),
        .bench = .{ .watchdog_runs = true, .force_pll_timeout = true },
    });
    _ = take();
    _ = usb.finish();
    usb_cs.leave();
    try console.check_usb();
    _ = try result;
    return error.PllTimeoutReturned;
}

fn cancel() bool {
    return false;
}

fn set_pin() !void {
    const pad = hal.gpio.num(pin);
    pad.put(1);
    pad.apply(.{ .input_enable = true, .output_enable = true });
    if (pad.read() == 0) return error.PadNotDriven;
}

fn retire_guard(case: Case, periods: Periods, attachment: *usj.Attachment) !void {
    const ticks = Periods.cycles(periods.slow, 100_000);
    var config: sleep.Config = .{ .timer_ticks = ticks, .bench = .{ .watchdog_runs = true } };
    if (case == .prepare_unwind) config.bench.?.before_request = &cancel;
    if (case == .light_reject or case == .deep_reject) {
        try set_pin();
        config.gpio = .{ .pin = pin, .level = 1 };
    }
    if (case == .deep_reject) flush_logs();
    // Disconnect requires interrupts masked from begin() through finish().
    const usb_cs = microzig.interrupt.enter_critical_section();
    const usb = usj.Disconnect.begin(.{ .attachment = attachment }) catch |err| switch (err) {};
    const result: sleep.Error!sleep.WakeCause = if (case == .deep_reject) blk: {
        mark(.deep_reject);
        const err = sleep.enter_deep_sleep(config) catch |err| err;
        _ = take();
        break :blk err;
    } else sleep.enter_light_sleep(config);
    _ = usb.finish();
    usb_cs.leave();
    try console.check_usb();
    switch (case) {
        .prepare_unwind => if (result != error.Cancelled) return error.ExpectedPrepareError,
        .light_reject, .deep_reject => if (result != error.Rejected) return error.ExpectedPinReject,
        .light_wake => if ((try result).raw != 16) return error.ExpectedTimerWake,
        else => unreachable,
    }
    if (hal.wdt.H2_SleepGuard.take_recovery() != null) return error.GuardNotRetired;

    return app_reset(case, periods);
}

fn flush_logs() void {
    usj.logger.flush(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(150))) catch {
        // Keep the reset or sleep test bounded with no host reading.
    };
}

fn app_reset(case: Case, periods: Periods) !void {
    mark(case);
    // Separate application RWDT at 500 ms. Its recovery must have no sleep
    // marker. Raw stage-0 hold uses the eFuse scale (H2 TRM §14.2.2).
    const shift = @as(u5, p.EFUSE.RD_REPEAT_DATA1.read().WDT_DELAY_SEL) + 1;
    const hold = Periods.cycles(periods.slow, 500_000) >> shift;
    flush_logs();
    hal.wdt.Rtc.configure(.{
        .{ .timeout = hold, .action = .reset_system },
        .{ .timeout = 0 },
        .{ .timeout = 0 },
        .{ .timeout = 0 },
    });
    hal.rom.delay_us(2_000_000);
    hal.wdt.Rtc.disable();
    return error.AppWatchdogDidNotReset;
}

fn unexpected_reset(periods: Periods, attachment: *usj.Attachment) !void {
    mark(.unexpected_reset);
    flush_logs();
    // Disconnect requires interrupts masked from begin() through finish().
    const usb_cs = microzig.interrupt.enter_critical_section();
    const usb = usj.Disconnect.begin(.{ .attachment = attachment }) catch |err| switch (err) {};
    const result = sleep.enter_deep_sleep(.{
        .timer_ticks = Periods.cycles(periods.slow, 10_000_000),
        .bench = .{ .reset_ticks = Periods.cycles(periods.slow, 500_000) },
    });
    _ = take();
    _ = usb.finish();
    usb_cs.leave();
    try console.check_usb();
    return result catch |err| err;
}
