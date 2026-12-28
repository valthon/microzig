//! RP2xxx low-power self-test for the pio-hwtest USB CDC runner.
const std = @import("std");
const m = @import("microzig");
const hal = m.hal;
const low = hal.low_power;
const multicore = hal.multicore;
const chip = hal.compatibility.chip;
const rp2350_arm = chip == .RP2350 and hal.compatibility.arch == .arm;
const usb = m.core.usb;
const protocol = @import("low_power_selftest_protocol.zig");
const cdc_write = @import("pio_selftest/cdc_write.zig");
const usb_serial = @import("pio_selftest/usb_serial.zig");
const dormant = @import("low_power_selftest_dormant.zig");
const has_xosc_companion = @hasDecl(m.board, "has_cyw43") and m.board.has_cyw43;
const companion = @import("low_power_selftest_companion.zig");
var suite_complete = false;
const powman = if (chip == .RP2350) @import("low_power_selftest_powman.zig") else struct {};
const timer = hal.system_timer.num(0);
const test_irq: m.cpu.Interrupt = if (chip == .RP2040) .TIMER_IRQ_0 else .TIMER0_IRQ_0;
const sys_hz = hal.clock_config.get_frequency(.clk_sys).?;
pub const board_name = m.config.board_name orelse "unknown";

pub const std_options = m.std_options(.{});
pub const panic = m.panic;
pub const microzig_options: m.Options = .{ .interrupts = if (chip == .RP2040)
    .{ .TIMER_IRQ_0 = .{ .c = irq_probe } }
else
    .{ .TIMER0_IRQ_0 = .{ .c = irq_probe } } };
pub const low_power_test = struct {
    pub const powman_observe = powman.hooks.powman_observe;
    pub const powman_committed = powman.hooks.powman_committed;
    pub const mark_sleep_wait = @import("root").mark_sleep_wait;
    pub const mark_rtc_armed = @import("root").mark_rtc_armed;
    pub const before_dormant_arm = @import("root").before_dormant_arm;
    pub const clock_restore = dormant.clock_restore;
    pub const mark_guard_restore = dormant.mark_guard_restore;
    pub const finish_guard_restore = dormant.finish_guard_restore;
    pub const skip_raw_recheck = dormant.skip_raw_recheck;
    pub const rtc_seconds_only = dormant.rtc_seconds_only;
    pub const mark_lead_check = dormant.mark_lead_check;
    pub const mark_dormant_write = @import("root").mark_dormant_write;
    pub const mark_dormant_wake = @import("root").mark_dormant_wake;
    pub const powman_waiting = powman.hooks.powman_waiting;
    pub const powman_wfi_returns = powman.hooks.powman_wfi_returns;
    pub const powman_cancel = powman.hooks.powman_cancel;
    pub const powman_before_request = powman.hooks.powman_before_request;
    pub const powman_allow_bootrom_wait = powman.hooks.powman_allow_bootrom_wait;
    pub const powman_lead_sample = powman.hooks.powman_lead_sample;
    pub const powman_request_sample = powman.hooks.powman_request_sample;
};
comptime {
    _ = m.export_startup();
}

const USB_Device = hal.usb.Polled(.{});
var device: USB_Device = undefined;
var usb_live = false;
var controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .runtime_serial = usb_serial.get,
    .device_capabilities = USB_Device.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Low-power self-test", .itf_data_str = "Low-power self-test data" } },
)}) = .init;

var line_buf: [256]u8 = undefined;

const watchdog = m.chip.peripherals.WATCHDOG;
const marker_magic = 0x4c50_0000;
const watchdog_budget_us = 8_000_000;
const Case = enum(u8) {
    sleep_system_timer = 1,
    sleep_platform_timer,
    sleep_gpio,
    deadlines,
    dormant_timer,
    dormant_gpio,
    dormant_asserted,
    rtc_already_matching,
    aon_tick_switch,
    sleep_core1,
    busy_and_stopped,
    p1_alarm,
    p1_gpio,
    p1_core1,
    p1_waiting,
    p1_debugger,
    sleep_core1_parked,
    xosc_gpio_comparison,
    xosc_companion,
};
var current_case: Case = undefined;
var step: u8 = 0;

extern fn _entry_point() callconv(.naked) noreturn;

fn arm_watchdog() void {
    configure_watchdog(watchdog_budget_us, true);
}

fn configure_watchdog(duration_us: @FieldType(hal.watchdog.Config, "duration_us"), pause_during_debug: bool) void {
    hal.watchdog.apply(.{ .duration_us = duration_us, .pause_during_debug = pause_during_debug });
    if (chip == .RP2040 or protocol.watchdog_bootsel(rp2350_arm)) {
        select_watchdog_recovery();
    } else {
        // RP2350 §5.2.4.1. Clear the watchdog boot vector magic so the
        // next boot runs this flash image and reports the retained step.
        watchdog.SCRATCH4.write_raw(0);
    }
}

fn select_watchdog_recovery() void {
    const magic: u32 = 0xb007c0d3;
    if (chip == .RP2040) {
        // RP2040 §2.8.1.1 and §2.13.4: preserve the RAM load while
        // resetting both processors and SIO. The retained image entry
        // sets up MSP and reruns MicroZig initialization.
        m.chip.peripherals.PSM.WDSEL.write(.{ .SIO = 1, .PROC0 = 1, .PROC1 = 1 });
        const vector = protocol.ram_watchdog_vector(@intFromPtr(&_entry_point), 0x2004_2000);
        watchdog.SCRATCH5.write_raw(vector[1]);
        watchdog.SCRATCH6.write_raw(vector[2]);
        watchdog.SCRATCH7.write_raw(vector[3]);
        watchdog.SCRATCH4.write_raw(vector[0]);
        return;
    } else {
        // RP2350 §5.2.4.1. A watchdog boot with PC=magic, SP=2 selects BOOTSEL.
        watchdog.SCRATCH5.write_raw(magic ^ 0x4ff83f2d);
        watchdog.SCRATCH6.write_raw(2);
        watchdog.SCRATCH7.write_raw(magic);
    }
    watchdog.SCRATCH4.write_raw(magic);
}

// First WFI entry and first return get separate reboot markers.
var sleep_wait_marked = false;
var sleep_return_marked = false;

fn mark_sleep_wait(returned: bool) void {
    const marked = if (returned) &sleep_return_marked else &sleep_wait_marked;
    if (!marked.*) {
        marked.* = true;
        mark_step();
    }
}

pub fn mark_step() void {
    if (step == 0) return;
    const marker = marker_magic | (@as(u32, @backingInt(current_case)) << 8) | step;
    watchdog.SCRATCH0.write_raw(marker);
    // RP2350 Table 554: app scratch survives SWCORE power-down.
    if (chip == .RP2350) m.chip.peripherals.POWMAN.SCRATCH5.write_raw(marker);
    step += 1;
}

var checked_initial_rtc = false;

fn check_initial_rtc() !void {
    if (chip != .RP2040 or checked_initial_rtc) return;
    // Both setters already hold at reset and need no rtc.apply.
    try hal.rtc.alarm.disable();
    try hal.rtc.disable();
    try expect_error(error.UnsupportedConfig, sleep(.{
        .rtc_alarm = hal.rtc.DateTime{ .year = 2026, .month = 12, .day = 14, .day_of_week = .Monday, .hour = 0, .minute = 0, .second = 2 },
        .system_timer = now_us() + 10_000,
    }, .{}));
    checked_initial_rtc = true;
}

pub fn begin_case(name: []const u8, unguarded: bool) !void {
    current_case = std.meta.stringToEnum(Case, name) orelse unreachable;
    step = 1;
    mark_step();
    arm_watchdog();
    try check_initial_rtc();
    try start_wall_clock();
    if (unguarded) {
        log("INFO {s} watchdog disabled during low-power entry", .{name});
        service_usb(100_000);
    }
}

pub fn suspend_guard() void {
    mark_step();
    hal.watchdog.disable();
}

pub fn resume_guard() void {
    mark_step();
    arm_watchdog();
}

pub fn end_case() void {
    hal.watchdog.disable();
    watchdog.SCRATCH4.write_raw(0);
    watchdog.SCRATCH0.write_raw(0);
    if (chip == .RP2350) m.chip.peripherals.POWMAN.SCRATCH5.write_raw(0);
    step = 0;
}

fn report_previous_hang(marker: u32) void {
    inline for (comptime std.meta.tags(Case)) |case| {
        if (@as(u8, @truncate(marker >> 8)) == @backingInt(case)) {
            if (case == .xosc_gpio_comparison or case == .xosc_companion)
                log("INFO {s} hang at step {d}", .{ @tagName(case), @as(u8, @truncate(marker)) })
            else
                log("TEST {s} FAIL hang at {s}/{d}", .{ @tagName(case), @tagName(case), @as(u8, @truncate(marker)) });
            return;
        }
    }
}

fn run_case(name: []const u8, body: *const fn () anyerror!void) void {
    const outcome = run_case_body(name, body);
    result(name, outcome);
    end_case();
}

fn run_case_body(name: []const u8, body: *const fn () anyerror!void) !void {
    try begin_case(name, false);
    mark_step();
    try body();
}

/// The suite takes USB down and up on purpose, and the host counts its results across those
/// enumerations, so each line goes whole to the terminal current when it starts, or not at all.
pub fn log(comptime fmt: []const u8, args: anytype) void {
    if (!usb_live) return;
    const owner = cdc_write.identity(&controller) orelse return;
    const tx = std.mem.print(&line_buf, fmt ++ "\r\n", args) catch return;
    _ = cdc_write.write(&device, &controller, owner, tx, now_us, now_us() + 500_000);
}
pub fn result(name: []const u8, case_result: anyerror!void) void {
    if (case_result) {
        log("TEST {s} PASS", .{name});
    } else |err| {
        if (err == error.BootromWaitAlreadyUsed)
            log("TEST {s} SKIP requested core 1 state unavailable", .{name})
        else if (err == error.Core1StateUnavailable)
            log("TEST {s} FAIL requested core 1 state unavailable, actual={s}", .{ name, @tagName(multicore.get_core1_state()) })
        else
            log("TEST {s} FAIL error.{s}", .{ name, @errorName(err) });
    }
}
pub fn finish() void {
    suite_complete = true;
    // The host counts results across P1 boots.
    log("SUMMARY board={s}", .{board_name});
}
pub fn service_usb(us: u64) void {
    const end = now_us() + us;
    while (now_us() < end) device.poll(&controller);
}
pub fn usb_down() void {
    mark_step();
    if (!usb_live) return;
    service_usb(100_000);
    device.deinit(&controller);
    usb_live = false;
}
pub fn usb_up() !void {
    mark_step();
    if (usb_live) return;
    device = .init();
    const end = now_us() + 5_000_000;
    while (controller.drivers() == null) {
        device.poll(&controller);
        if (now_us() >= end) {
            device.deinit(&controller);
            return error.UsbEnumerationTimeout;
        }
    }
    usb_live = true;
    // Keep polling while the host rediscovers its COM port.
    service_usb(500_000);
}
fn now_us() u64 {
    return timer.read();
}
fn board_line() void {
    const package = if (chip == .RP2040) "RP2040" else if (m.chip.peripherals.SYSINFO.PACKAGE_SEL.read().PACKAGE_SEL == 1) "RP2350A" else "RP2350B";
    log("BOARD {s} chip={s} package={s} sys_hz={}", .{ board_name, @tagName(chip), package, sys_hz });
}

var aon: if (chip == .RP2350) hal.rtc.Timer else void = if (chip == .RP2350) .{} else {};
pub fn aon_timer() *hal.rtc.Timer {
    return &aon;
}
fn start_wall_clock() !void {
    if (chip == .RP2040) {
        try hal.rtc.apply(hal.clock_config);
        try hal.rtc.irq.disable();
        try hal.rtc.alarm.disable();
    } else {
        try hal.rtc.irq.disable();
        try hal.rtc.alarm.disable();
        try hal.rtc.alarm.clear_power_up();
        try hal.rtc.alarm.clear_expired();
        try hal.rtc.disable();
        // RP2350 Table 529: use the internal LPOSC even across repeated runs.
        hal.hw.clear_alias(&m.chip.peripherals.POWMAN.EXT_TIME_REF).write_raw(0x5afe_0000 | (1 << 4));
        try aon.set_use_1hz_clock(false);
        try aon.set_lposc_frequency(32_768);
        try aon.set_xosc_frequency(hal.clock_config.ref.?.frequency());
        try aon.set_clock_source(.xosc);
        try aon.set_time(0);
        try aon.enable();
        const end = now_us() + 10_000;
        while (hal.rtc.get_clock_source() != .xosc or hal.rtc.clock_switch_pending()) {
            if (now_us() >= end) return error.AonTickTimeout;
        }
    }
}
fn rtc_target() !hal.rtc.DateTime {
    var target: hal.rtc.DateTime = .{
        .year = 2026,
        .month = 12,
        .day = 14,
        .day_of_week = .Monday,
        .hour = 0,
        .minute = 0,
        .second = 0,
    };
    try hal.rtc.set_datetime(target);
    // RP2040 §4.8.4 and §4.8.5.2: LOAD crosses into clk_rtc. Confirm
    // the new calendar before asking the HAL to apply post-arm rule W3.
    const CalendarClock = struct {
        pub const read = hal.rtc.get_datetime;
        pub fn now_us() u64 {
            return timer.read();
        }
    };
    try protocol.wait_for_rtc_load(CalendarClock, target, now_us() + 10_000);
    target.second = 2;
    return target;
}

pub fn sleep(wake: anytype, comptime opts: low.Options) low.Error!low.WakeResult {
    sleep_wait_marked = false;
    sleep_return_marked = false;
    mark_step();
    return low.sleep(wake, opts);
}

const FixtureGuard = struct {
    pub const suspend_guard = @import("root").suspend_guard;
    pub const resume_guard = @import("root").resume_guard;
    pub const sleep = @import("root").sleep;
};

fn timer_sleep_witness() !void {
    const witness = hal.pwm.get_pwm(18).slice();
    witness.set_clk_div(.{ .int = 250, .frac = 0 });
    witness.set_wrap(0xffff);
    const counter = &witness.get_registers().ctr;
    counter.write_raw(0);
    witness.enable();
    defer witness.disable();
    const start = now_us();
    const wake = try sleep(.{ .system_timer = start + 20_000 }, .{});
    const elapsed = now_us() - start;
    const ticks = counter.raw;
    log("# system sleep elapsed_us={} pwm_ticks={}", .{ elapsed, ticks });
    if (!wake.system_timer or elapsed < 20_000 or ticks > sys_hz / 250 / 500) return error.SleepWitness;
}
fn test_sleep_platform_timer() !void {
    try platform_sleep_witness(multicore.get_core1_state());
}

fn test_sleep_gpio() !void {
    const cs = m.interrupt.enter_critical_section();
    defer cs.leave();
    const number = if (chip == .RP2040) 18 else 20;
    const pin = hal.gpio.num(number);
    const pwm = hal.pwm.get_pwm(number);
    const slice = pwm.slice();
    // The system alarm ends the wait if IO_BANK0 cannot detect the PWM edge.
    const wrap = sys_hz / 250 / 20 - 1;
    slice.set_clk_div(.{ .int = 250, .frac = 0 });
    slice.set_wrap(@intCast(wrap));
    pwm.set_level(@intCast(wrap / 2));
    slice.get_registers().ctr.write_raw(0);
    pin.set_function(.pwm);
    pin.set_input_enabled(true);
    slice.enable();
    defer {
        slice.disable();
        pin.set_function(.sio);
    }
    const off_start = now_us();
    const gated = try sleep(.{
        .system_timer = off_start + 100_000,
        .gpio = &[_]low.GPIO_Wake{.{ .pin = pin, .events = .{ .fall = 1 } }},
    }, .{});
    const off_elapsed = now_us() - off_start;
    const off_ticks = slice.get_registers().ctr.raw;
    slice.get_registers().ctr.write_raw(0);
    const start = now_us();
    const wake = try sleep(.{
        .system_timer = start + 100_000,
        .gpio = &[_]low.GPIO_Wake{.{ .pin = pin, .events = .{ .fall = 1 } }},
    }, .{
        // CLK_SYS_PWM, RP2040 Table 250 / RP2350 §8.1.7 SLEEP_EN0.
        .keep = .{ .en0 = 1 << (if (chip == .RP2040) 17 else 25) },
    });
    const on_elapsed = now_us() - start;
    const on_ticks = slice.get_registers().ctr.raw;
    log("# gpio sleep gated_us={} gated_pwm_ticks={} kept_us={} kept_pwm_ticks={} gpio=0x{x} backstop={}", .{
        off_elapsed, off_ticks, on_elapsed, on_ticks, wake.gpio, wake.system_timer,
    });
    if (!gated.system_timer or gated.gpio != 0 or off_elapsed < 100_000 or off_ticks > sys_hz / 250 / 500 or
        on_ticks < wrap / 4 or wake.gpio != (@as(u48, 1) << number) or wake.system_timer)
        return error.GpioSleepWitness;
}

var irq_result: u32 = 0;
fn irq_probe() callconv(.c) void {
    _ = low.sleep(.{}, .{}) catch |err| {
        @atomicStore(u32, &irq_result, if (err == error.Busy) 1 else 2, .release);
        return;
    };
    @atomicStore(u32, &irq_result, 2, .release);
}

var hold_core1 = false;
fn core1_main() void {
    while (true) {
        _ = multicore.park() catch @panic("core 1 could not park");
        while (@atomicLoad(bool, &hold_core1, .acquire)) m.cpu.nop();
        if (chip == .RP2350) powman.core1_unparked();
    }
}
pub fn ensure_core1_parked() !void {
    if (multicore.get_core1_state() == .bootrom_wait) multicore.launch_core1(core1_main);
    const end = now_us() + 100_000;
    while (multicore.get_core1_state() != .parked) {
        if (now_us() >= end) return error.Core1ParkTimeout;
    }
}
fn test_sleep_core1() !void {
    if (multicore.get_core1_state() != .bootrom_wait) return error.BootromWaitAlreadyUsed;
    try platform_sleep_witness(.bootrom_wait);
}

fn test_sleep_core1_parked() !void {
    ensure_core1_parked() catch return error.Core1StateUnavailable;
    try platform_sleep_witness(.parked);
}

fn platform_sleep_witness(expected: @TypeOf(multicore.get_core1_state())) !void {
    const core1_state = multicore.get_core1_state();
    if (core1_state != expected) return error.Core1StateUnavailable;
    const slice = hal.pwm.get_pwm(18).slice();
    const counter = &slice.get_registers().ctr;
    slice.set_clk_div(.{ .int = 250, .frac = 0 });
    slice.set_wrap(0xffff);
    const wrap_mask = @as(u32, 1) << @as(u5, @intCast(@backingInt(slice)));
    const raw_interrupts = &m.chip.peripherals.PWM.INTR;
    counter.write_raw(0);
    slice.enable();
    defer {
        slice.disable();
        raw_interrupts.write_raw(wrap_mask);
    }
    hal.time.sleep_us(2_000);
    if (counter.raw < sys_hz / 250 / 1000) return error.PwmWitnessNotRunning;

    // RTC date loads and logging must happen outside the measured interval.
    const rtc = if (chip == .RP2040) try rtc_target() else {};
    raw_interrupts.write_raw(wrap_mask);
    counter.write_raw(0);
    const wall_start = if (chip == .RP2350) hal.rtc.get_time() else 0;
    const start = now_us();
    const wake = if (chip == .RP2040)
        try protocol.rtc_fixture_sleep(FixtureGuard, .{ .rtc_alarm = rtc, .system_timer = start + 2_500_000 }, low.Options{})
    else
        try sleep(.{ .aon_alarm = wall_start + 50, .system_timer = start + 250_000 }, .{});
    const ticks = counter.raw;
    const elapsed = now_us() - start;
    const wrapped = raw_interrupts.raw & wrap_mask != 0;
    log("# core1={s} timer_elapsed_us={} gated_pwm_ticks={} pwm_wrapped={}", .{ @tagName(core1_state), elapsed, ticks, wrapped });
    const platform_alarm = if (chip == .RP2040)
        wake.rtc_alarm and hal.rtc.get_datetime().second >= rtc.second
    else
        wake.aon_alarm and hal.rtc.get_time() -| wall_start >= 50;
    if (!platform_alarm or wake.system_timer or wrapped or
        ticks > sys_hz / 250 / 500 or elapsed < 20_000) return error.Core1ClockGatingWitness;
}

fn expect_error(expected: anyerror, got: anyerror!low.WakeResult) !void {
    if (got) |_| {
        return error.WakeUnexpectedlyAccepted;
    } else |err| {
        if (err != expected) return err;
    }
}

fn test_dma_busy() !void {
    const pio = hal.pio.num(0);
    const sm = hal.pio.StateMachine.sm0;
    const channel = hal.dma.claim_unused_channel() orelse return error.NoDmaChannel;
    defer channel.unclaim();
    // Stall a one-word receive and release it with PUSH after the check.
    var rx: [1]u32 = .{0};
    try channel.setup_transfer(&rx, hal.dma.DMA_ReadTarget{
        .addr = @intFromPtr(pio.sm_get_rx_fifo(sm)),
        .dreq = pio.sm_dreq(sm, .rx),
    }, .{ .enable = true, .trigger = true });
    const checked = if (channel.is_busy())
        expect_error(error.Busy, sleep(.{ .system_timer = now_us() + 10_000 }, .{}))
    else
        error.DmaDidNotStall;
    const push = comptime hal.pio.assemble(".program i\n.pio_version " ++ (if (chip == .RP2040) "0" else "1") ++ "\npush noblock", .{}).get_program_by_name("i").instructions[0];
    pio.sm_exec(sm, @bitCast(push));
    const end = now_us() + 10_000;
    while (channel.is_busy()) {
        if (now_us() >= end) hal.rom.reset_to_usb_boot_with_options(0, 0);
    }
    try checked;
}

fn test_masked_external_any_irq() !void {
    if (hal.compatibility.arch != .riscv) return;
    const cs = m.interrupt.enter_critical_section();
    defer cs.leave();
    const mie = m.cpu.csr.mie.read_raw();
    m.cpu.interrupt.core.disable(.MachineExternal);
    m.cpu.interrupt.enable(test_irq);
    m.cpu.interrupt.set_pending(test_irq);
    defer {
        m.cpu.interrupt.clear_pending(test_irq);
        m.cpu.interrupt.disable(test_irq);
        m.cpu.csr.mie.write_raw(mie);
    }
    const wake = try sleep(.{ .system_timer = now_us() + 10_000, .any_irq = true }, .{});
    if (!wake.system_timer or wake.any_irq or m.cpu.csr.mie.read_raw() & (1 << 11) != 0 or
        !m.cpu.interrupt.is_pending(test_irq) or !m.cpu.interrupt.is_enabled(test_irq))
        return error.MaskedApplicationWake;
}

fn test_rtc_waits_at_applied_rate() !void {
    // Global.apply temporarily switches clk_sys to clk_ref. RP2040
    // §4.1.2.1 and E16 require clk_sys above clk_usb while USB runs.
    const Fixture = struct {
        pub const usb_down = @import("root").usb_down;
        pub const usb_up = @import("root").usb_up;
        pub const probe = probe_rtc_at_applied_rate;
    };
    try protocol.with_usb_detached(Fixture);
    log("# rtc synchronization checked at clk_rtc_hz={}", .{slow_rtc_clock.rtc.?.frequency()});
}

const slow_rtc_clock = if (chip == .RP2040) blk: {
    var cfg = hal.clock_config;
    cfg.rtc.?.integer_divisor = 12_000;
    break :blk cfg;
} else {};

fn probe_rtc_at_applied_rate() !void {
    const slow = slow_rtc_clock;
    try hal.rtc.alarm.disable();
    try hal.rtc.disable();
    slow.apply();
    const checked = test_rtc_synchronization(slow);
    hal.clock_config.apply();
    try hal.rtc.apply(hal.clock_config);
    try checked;
}

var rtc_match_active_at_arm: ?bool = null;

fn mark_rtc_armed(active: bool) void {
    rtc_match_active_at_arm = active;
}

fn test_rtc_synchronization(comptime config: hal.clocks.config.Global) !void {
    const Fixture = struct {
        var target: hal.rtc.DateTime = undefined;
        pub fn prepare_calendar() !void {
            target = try prepare_rtc_synchronization(config);
        }
        pub const reload_guard = arm_watchdog;
        pub fn sleep_with_backstop() !void {
            try sleep_rtc_synchronization(config, target);
        }
    };
    try protocol.guarded_rtc_probe(Fixture);
}

fn prepare_rtc_synchronization(comptime config: hal.clocks.config.Global) !hal.rtc.DateTime {
    try hal.rtc.apply(config);
    try hal.rtc.disable();
    try hal.rtc.enable();
    try hal.rtc.alarm.configure(.{ .second = 30 });
    try hal.rtc.alarm.disable();
    try hal.rtc.alarm.enable();
    try hal.rtc.alarm.disable();
    rtc_match_active_at_arm = null;
    return rtc_target();
}

fn sleep_rtc_synchronization(comptime config: hal.clocks.config.Global, target: hal.rtc.DateTime) !void {
    const start = now_us();
    // Keep the watchdog armed. The TIMER lead and RTC synchronization
    // bound at 4 kHz fit comfortably inside the fixture guard (D2).
    const wake = try sleep(.{ .rtc_alarm = target, .system_timer = start + 30_000 }, .{ .clocks = config });
    try hal.rtc.alarm.disable();
    if (rtc_match_active_at_arm != true or !wake.system_timer)
        return error.RtcMatchInactiveAtEntry;
}

fn check_config_refusals() !void {
    const clocks = m.chip.peripherals.CLOCKS;
    const wake = hal.gpio.num(18);
    const pads = wake.get_pads_reg();
    const saved_pad = pads.raw;
    const keep0 = clocks.SLEEP_EN0.raw;
    const keep1 = clocks.SLEEP_EN1.raw;
    const alarm = timer.get_regs().ALARM3.raw;
    const ref_off = if (chip == .RP2040) @as(u32, 2) << 8 else @as(u32, 2) << 16;
    clocks.CLK_REF_DIV.write_raw(ref_off);
    const checked_ref = sleep(.{ .system_timer = now_us() + 10_000 }, .{});
    hal.clock_config.apply();
    try expect_error(error.UnsupportedConfig, checked_ref);
    if (clocks.SLEEP_EN0.raw != keep0 or clocks.SLEEP_EN1.raw != keep1 or
        timer.get_regs().ALARM3.raw != alarm or pads.raw != saved_pad) return error.CheckWroteHardware;

    const partial = comptime hal.clocks.config.preset.output_to_gpio(.{
        .gpout0 = .{ .source = .src_xosc, .integer_divisor = 1000 },
    }, hal.clock_config);
    const full = comptime blk: {
        var cfg = hal.clock_config;
        cfg.gpout0 = partial.gpout0;
        break :blk cfg;
    };
    try expect_error(error.UnsupportedConfig, sleep(.{ .system_timer = now_us() + 10_000 }, .{ .clocks = full }));
    partial.apply();
    defer {
        clocks.CLK_GPOUT0_CTRL.modify(.{ .ENABLE = 0 });
        hal.clock_config.apply();
    }
    try expect_error(error.UnsupportedConfig, sleep(.{ .system_timer = now_us() + 10_000 }, .{}));
    full.apply();
    const after = try sleep(.{ .system_timer = now_us() + 10_000 }, .{ .clocks = full });
    if (!after.system_timer) return error.ReappliedClockDidNotWake;

    if (chip == .RP2350) {
        try aon.set_use_1hz_clock(true);
        const checked_sync = sleep(.{ .aon_alarm = hal.rtc.get_time() + 50, .system_timer = now_us() + 250_000 }, .{ .clocks = full });
        try aon.set_use_1hz_clock(false);
        try expect_error(error.UnsupportedConfig, checked_sync);

        const divider = &m.chip.peripherals.POWMAN.LPOSC_FREQ_KHZ_INT;
        divider.write_raw(0x5afe_0021);
        const checked_divider = sleep(.{ .aon_alarm = hal.rtc.get_time() + 50, .system_timer = now_us() + 250_000 }, .{ .clocks = full });
        try aon.set_lposc_frequency(32_768);
        try expect_error(error.UnsupportedConfig, checked_divider);
    } else {
        const target = try rtc_target();
        const ctrl = &m.chip.peripherals.RTC.CTRL;
        hal.hw.set_alias(ctrl).write_raw(1 << 8);
        const checked_leap = sleep(.{ .rtc_alarm = target, .system_timer = now_us() + 2_500_000 }, .{ .clocks = full });
        hal.hw.clear_alias(ctrl).write_raw(1 << 8);
        try expect_error(error.UnsupportedConfig, checked_leap);
    }
}

fn probe_stopped_timer() anyerror!void {
    const deadline = now_us() + 20_000;
    const mask: hal.resets.Mask = if (chip == .RP2040) .only(.timer) else .only(.timer1);
    hal.resets.reset_block(mask);
    defer hal.resets.unreset_block_wait(mask);
    try expect_error(error.WakeSourceStopped, low.sleep(.{ .system_timer = deadline }, .{
        .timer = if (chip == .RP2040) 0 else 1,
    }));
}

fn test_busy_and_stopped() !void {
    // RP2040 §4.6 and §4.7.2: resetting TIMER invalidates the time
    // origin of the watchdog estimate even though the tick keeps running.
    if (chip == .RP2040)
        try protocol.stopped_timer_probe(FixtureGuard, probe_stopped_timer)
    else
        try probe_stopped_timer();
    try test_dma_busy();
    try test_wake_ownership();
    try test_masked_external_any_irq();
    // RP2350-E12: USB status signals need clk_sys faster than clk_usb,
    // and these probes reconfigure the clock tree.
    {
        const Fixture = struct {
            pub const usb_down = @import("root").usb_down;
            pub const usb_up = @import("root").usb_up;
            pub const probe = check_config_refusals;
        };
        try protocol.with_usb_detached(Fixture);
    }
    if (chip == .RP2040) {
        mark_step();
        try test_rtc_waits_at_applied_rate();
        const target = try rtc_target();
        try expect_error(error.Busy, low.dormant(.{ .rtc_alarm = target }, .xosc_for_rtc, .{}));
        {
            const rtc_clock = &m.chip.peripherals.CLOCKS.CLK_RTC_CTRL;
            rtc_clock.modify(.{ .ENABLE = 0 });
            defer rtc_clock.modify(.{ .ENABLE = 1 });
            try expect_error(error.UnsupportedConfig, sleep(.{
                .rtc_alarm = target,
                .system_timer = now_us() + 5_000,
            }, .{}));
            if (hal.rtc.disable()) |_| return error.StoppedRtcDidNotTimeout else |err| {
                if (err != error.Timeout) return err;
            }
        }
        try expect_error(error.UnsupportedConfig, sleep(.{ .rtc_alarm = target, .system_timer = now_us() + 5_000 }, .{}));
        try hal.rtc.enable();
        try hal.rtc.disable();
        const checked = expect_error(error.WakeSourceStopped, sleep(.{ .rtc_alarm = target, .system_timer = now_us() + 5_000 }, .{}));
        try hal.rtc.enable();
        try checked;
    } else {
        const target = hal.rtc.get_time() + 50;
        try expect_error(error.Busy, low.dormant(.{ .aon_alarm = target }, .lposc, .{}));
        try hal.rtc.disable();
        const checked = expect_error(error.WakeSourceStopped, sleep(.{ .aon_alarm = target, .system_timer = now_us() + 5_000 }, .{}));
        try aon.enable();
        try checked;
    }
    try ensure_core1_parked();
    {
        @atomicStore(bool, &hold_core1, true, .release);
        defer @atomicStore(bool, &hold_core1, false, .release);
        try multicore.unpark();
        try expect_error(error.Busy, sleep(.{ .system_timer = now_us() + 10_000 }, .{}));
    }
    try ensure_core1_parked();
    {
        @atomicStore(bool, &hold_core1, true, .release);
        defer @atomicStore(bool, &hold_core1, false, .release);
        if (!multicore.fifo.is_write_ready()) return error.FifoNotReady;
        multicore.fifo.write(0x1234_5678);
        try expect_error(error.Busy, sleep(.{ .system_timer = now_us() + 10_000 }, .{}));
    }
    try ensure_core1_parked();

    @atomicStore(u32, &irq_result, 0, .release);
    {
        const cs = m.interrupt.enter_critical_section();
        defer cs.leave();
        m.cpu.interrupt.enable(test_irq);
        defer {
            m.cpu.interrupt.disable(test_irq);
            m.cpu.interrupt.clear_pending(test_irq);
        }
        m.cpu.interrupt.set_pending(test_irq);
        const wake = try sleep(.{ .system_timer = now_us() + 10_000 }, .{});
        if (!wake.system_timer or m.interrupt.globally_enabled() or @atomicLoad(u32, &irq_result, .acquire) != 0)
            return error.InterruptMask;
        if (!m.cpu.interrupt.is_enabled(test_irq) or !m.cpu.interrupt.is_pending(test_irq)) return error.PendingIrqLost;

        m.interrupt.enable_interrupts();
        defer m.interrupt.disable_interrupts();
        const irq_deadline = now_us() + 10_000;
        while (@atomicLoad(u32, &irq_result, .acquire) == 0) {
            if (now_us() >= irq_deadline) return error.IsrDidNotRun;
        }
        if (@atomicLoad(u32, &irq_result, .acquire) != 1) return error.IsrNotRejected;
    }

    mark_step();
    configure_watchdog(100_000, false);
    defer resume_guard();
    try expect_error(error.WatchdogConflict, sleep(.{ .system_timer = now_us() + 10_000 }, .{}));
    configure_watchdog(100_000, true);
    try expect_error(error.WatchdogConflict, sleep(.{ .system_timer = now_us() + 150_000 }, .{}));
    if (chip == .RP2040)
        try expect_error(error.WatchdogConflict, sleep(.{ .rtc_alarm = try rtc_target() }, .{}))
    else
        try expect_error(error.WatchdogConflict, sleep(.{ .aon_alarm = hal.rtc.get_time() + 50 }, .{}));
    hal.watchdog.update(300_000);
    const remaining = hal.watchdog.remaining_us();
    const pet_wake = try sleep(.{ .system_timer = now_us() + 10_000 }, .{});
    hal.watchdog.disable();
    log("# watchdog remaining_us={} after pet", .{remaining});
    if (!pet_wake.system_timer or remaining < 250_000 or remaining > 300_000) return error.WatchdogRemaining;

    if (chip == .RP2040) {
        configure_watchdog(300_000, true);
        timer.write(now_us());
        try expect_error(error.WatchdogConflict, sleep(.{ .system_timer = now_us() + 10_000 }, .{}));
        hal.watchdog.update(300_000);
        timer.set_paused(true);
        timer.set_paused(false);
        try expect_error(error.WatchdogConflict, sleep(.{ .system_timer = now_us() + 10_000 }, .{}));
        hal.watchdog.disable();
        hal.watchdog.update(300_000);
        hal.watchdog.enable();
        select_watchdog_recovery();
        hal.watchdog.disable();
        const paused = hal.watchdog.remaining_us();
        service_usb(310_000);
        if (hal.watchdog.remaining_us() != paused) return error.WatchdogPausedTime;
        hal.watchdog.enable();
        select_watchdog_recovery();
        const resumed = hal.watchdog.remaining_us();
        const resumed_wake = try sleep(.{ .system_timer = now_us() + 10_000 }, .{});
        hal.watchdog.disable();
        log("# watchdog paused_us={} resumed_us={}", .{ paused, resumed });
        if (resumed < 250_000 or resumed > paused or !resumed_wake.system_timer) return error.WatchdogPausedTime;
    }
}

fn test_wake_ownership() !void {
    const cs = m.interrupt.enter_critical_section();
    defer cs.leave();
    const p = m.chip.peripherals;
    const alarm3_bit = 1 << 3;
    {
        const force = &timer.get_regs().INTF;
        hal.hw.set_alias(force).write_raw(alarm3_bit);
        defer _ = release_forced_irq(force, &timer.get_regs().INTS, alarm3_bit, &.{if (chip == .RP2040) .TIMER_IRQ_3 else .TIMER0_IRQ_3});
        try expect_error(error.WakeIrqForced, sleep(.{ .system_timer = now_us() + 10_000 }, .{}));
    }
    {
        const pin = hal.gpio.num(18);
        pin.set_function(.sio);
        pin.set_direction(.in);
        pin.set_input_enabled(true);
        const gpio_wake = [_]low.GPIO_Wake{.{ .pin = pin, .events = .{ .fall = 1 } }};
        // GPIO18 uses INTE2, nibble two. O3 covers the other core's route.
        const proc1_bit = @as(u32, 1) << 10;
        hal.hw.set_alias(&p.IO_BANK0.PROC1_INTE2).write_raw(proc1_bit);
        const owned = sleep(.{ .gpio = &gpio_wake, .system_timer = now_us() + 10_000 }, .{});
        hal.hw.clear_alias(&p.IO_BANK0.PROC1_INTE2).write_raw(proc1_bit);
        try expect_error(error.WakeSourceOwned, owned);
        pin.set_input_enabled(false);
        const unusable = sleep(.{ .gpio = &gpio_wake, .system_timer = now_us() + 10_000 }, .{});
        pin.set_input_enabled(true);
        try expect_error(error.WakePinUnusable, unusable);
        if (hal.compatibility.arch == .arm) {
            m.cpu.interrupt.set_pending(.IO_IRQ_BANK0);
            const pending = sleep(.{ .gpio = &gpio_wake, .system_timer = now_us() + 10_000 }, .{});
            m.cpu.interrupt.clear_pending(.IO_IRQ_BANK0);
            try expect_error(error.WakeIrqPending, pending);
        }
        const wake = try sleep(.{ .gpio = &gpio_wake, .system_timer = now_us() + 10_000 }, .{});
        if (!wake.system_timer) return error.ExplicitAlarmLost;
    }
    {
        const original = p.CLOCKS.SLEEP_EN1.raw;
        const timer_gate = 1 << (if (chip == .RP2040) 5 else 19);
        p.CLOCKS.SLEEP_EN1.write_raw(original & ~@as(u32, timer_gate));
        defer p.CLOCKS.SLEEP_EN1.write_raw(original);
        const wake = try sleep(.{ .system_timer = now_us() + 10_000, .any_irq = true }, .{});
        if (!wake.system_timer) return error.ExplicitAlarmLost;
    }
    if (chip == .RP2040) {
        hal.hw.set_alias(&p.RTC.INTF).write_raw(1);
        defer _ = release_forced_irq(&p.RTC.INTF, &p.RTC.INTS, 1, &.{.RTC_IRQ});
        try expect_error(error.WakeIrqForced, sleep(.{ .rtc_alarm = try rtc_target() }, .{}));
    } else {
        hal.hw.set_alias(&p.POWMAN.INTF).write_raw(1 << 1);
        defer _ = release_forced_irq(&p.POWMAN.INTF, &p.POWMAN.INTS, 1 << 1, &.{.POWMAN_IRQ_TIMER});
        try expect_error(error.WakeIrqForced, sleep(.{ .aon_alarm = hal.rtc.get_time() + 50 }, .{}));
    }
}

pub fn release_forced_irq(force: anytype, status: anytype, mask: u32, comptime lines: []const m.cpu.Interrupt) u64 {
    const Source = struct {
        force: @TypeOf(force),
        status: @TypeOf(status),
        mask: u32,

        pub fn clear_force(self: @This()) void {
            hal.hw.clear_alias(self.force).write_raw(@truncate(self.mask));
            _ = self.status.raw;
        }

        pub fn clear_pending(_: @This()) void {
            if (hal.compatibility.arch == .arm) {
                m.cpu.dsb();
                inline for (lines) |line| m.cpu.interrupt.clear_pending(line);
            }
        }
    };
    var pending: u64 = 0;
    if (hal.compatibility.arch == .arm) inline for (lines) |line| {
        if (m.cpu.interrupt.is_pending(line)) pending |= @as(u64, 1) << @as(u6, @intCast(@backingInt(line)));
    };
    protocol.release_forced_irq(Source{ .force = force, .status = status, .mask = mask });
    return pending;
}

var guarded_pin: ?hal.gpio.Pin = null;

fn before_dormant_arm() error{Timeout}!void {
    const pin = guarded_pin orelse return;
    // Start from a fresh low half-cycle so only a subsequent rising edge
    // can wake XOSC. A falling transient at clock stop cannot match.
    const end = now_us() + 600_000;
    while (pin.read() == 0) {
        if (now_us() >= end) return error.Timeout;
    }
    while (pin.read() != 0) {
        if (now_us() >= end) return error.Timeout;
    }
}

fn xosc_gpio_comparison() !void {
    try ensure_core1_parked();
    const static_pin = hal.gpio.num(2);
    static_pin.set_function(.sio);
    static_pin.set_direction(.in);
    static_pin.set_input_enabled(true);
    static_pin.set_pull(.down);
    defer static_pin.set_pull(.disabled);
    const events = protocol.guarded_dormant_wake(hal.gpio.IRQ_Events);
    const pin = hal.gpio.num(21);
    const config = comptime blk: {
        var cfg = hal.clock_config;
        cfg.gpout0 = .{
            .input = .{ .source = .src_lposc, .freq = cfg.get_frequency(.src_lposc).? },
            .integer_divisor = 8192,
        };
        break :blk cfg;
    };
    // The GPOUT route supplies the wake; GPIO2 is a static control.
    const pins = [_]low.GPIO_Wake{
        .{ .pin = pin, .events = events },
        .{ .pin = static_pin, .events = events },
    };
    log("INFO guarded XOSC entering GPIO comparison", .{});
    // RP2350-E12: USB status signals need clk_sys faster than clk_usb,
    // so USB stays down while the GPOUT configuration is applied.
    usb_down();
    const wake = wake: {
        config.apply();
        pin.set_function(.gpck);
        pin.set_input_enabled(true);
        defer {
            pin.set_function(.sio);
            m.chip.peripherals.CLOCKS.CLK_GPOUT0_CTRL.modify(.{ .ENABLE = 0 });
            hal.clock_config.apply();
        }
        guarded_pin = pin;
        defer guarded_pin = null;
        mark_step();
        const dormant_result = low.dormant(.{
            .gpio = &pins,
        }, .xosc, .{ .clocks = config });
        if (dormant_result) |_| {} else |err| {
            if (err == error.Timeout) low.retry_restore() catch |restore_err| return restore_err;
        }
        break :wake dormant_result;
    };
    try usb_up();
    const outcome = try wake;
    log("INFO xosc_gpio_comparison static_edge={} gpout_edge={}", .{
        outcome.gpio & (1 << 2) != 0, outcome.gpio & (1 << 21) != 0,
    });
    if (outcome.unknown or outcome.gpio_unknown or outcome.gpio != 1 << 21)
        return error.GpioComparisonUnexpectedWake;
}

fn core1_allows_suite_progress() bool {
    const state = multicore.get_core1_state();
    if (protocol.can_continue_with_core1(state)) return true;
    log("INFO low-power suite stopped: core 1 is {s}; dependent cases did not run", .{@tagName(state)});
    log("SUMMARY board={s}", .{board_name});
    return false;
}

fn run_all() void {
    suite_complete = false;
    if (!core1_allows_suite_progress()) return;
    run_case("sleep_system_timer", timer_sleep_witness);
    run_case("sleep_platform_timer", test_sleep_platform_timer);
    run_case("sleep_gpio", test_sleep_gpio);
    run_case("sleep_core1", test_sleep_core1);
    run_case("sleep_core1_parked", test_sleep_core1_parked);
    if (!core1_allows_suite_progress()) return;
    run_case("busy_and_stopped", test_busy_and_stopped);
    if (!core1_allows_suite_progress()) return;
    if (chip == .RP2350) {
        run_case("aon_tick_switch", dormant.aon_tick_switch);
        run_case_body("xosc_gpio_comparison", xosc_gpio_comparison) catch |err|
            log("INFO xosc_gpio_comparison error.{s}", .{@errorName(err)});
        end_case();
    }
    dormant.run();
    if (chip == .RP2350) {
        powman.run() catch |err| log("# P1 interrupted by error.{s}", .{@errorName(err)});
    }
    finish();
}
pub fn main() !void {
    const resume_busy_suite = chip == .RP2040 and watchdog.REASON.raw & 3 != 0 and
        watchdog.SCRATCH0.raw & 0xffff_ff00 == marker_magic | (@as(u32, @backingInt(Case.busy_and_stopped)) << 8);
    if (chip == .RP2040 and watchdog.REASON.raw & 3 != 0) {
        // The watchdog reset preserves SRAM, including initialized .data.
        // Reset CDC state and force the host to enumerate it again.
        hal.resets.reset(.only(.usbctrl));
        hal.time.sleep_ms(100);
        controller = .init;
    }
    usb_serial.init();
    try usb_up();
    const watchdog_marker = watchdog.SCRATCH0.raw;
    const marker = if (chip == .RP2350 and watchdog_marker & 0xffff_0000 != marker_magic)
        m.chip.peripherals.POWMAN.SCRATCH5.raw
    else
        watchdog_marker;
    const interrupted = marker & 0xffff_0000 == marker_magic and (chip == .RP2040 or !powman.has_continuation());
    if (interrupted) {
        report_previous_hang(marker);
        if (chip == .RP2350) {
            const reason = low.wake_reason();
            log(protocol.recovery_format, .{
                reason.raw.chip_reset, reason.raw.last_swcore_pwrup, reason.raw.scratch7,
            });
        }
    }
    if (hal.compatibility.arch == .riscv) m.cpu.interrupt.core.enable(.MachineExternal);
    if (chip == .RP2350) _ = powman.resume_boot();
    if (interrupted) end_case();
    if (resume_busy_suite) {
        dormant.run();
        finish();
    }
    var parser: protocol.CommandParser = .{};
    var input_owner: ?cdc_write.Identity = null;
    while (true) {
        device.poll(&controller);
        const current = cdc_write.identity(&controller);
        if (!cdc_write.Identity.eql(input_owner, current)) {
            input_owner = current;
            parser = .{};
        }
        const owner = current orelse continue;
        var commands: [16]u8 = undefined;
        const count = controller.drivers().?.serial.read(&commands);
        for (commands[0..count]) |byte| {
            if (parser.push(byte)) |command| {
                if (command.len == 1) {
                    handle_command(command[0]);
                } else if (has_xosc_companion and suite_complete) {
                    companion.command(command);
                }
                // A command that polled across a reopen ends the batch: the rest was typed
                // into the old terminal.
                if (!cdc_write.Identity.eql(cdc_write.identity(&controller), owner)) break;
            }
        }
    }
}

fn handle_command(byte: u8) void {
    switch (byte) {
        'i' => board_line(),
        'r' => run_all(),
        'b' => hal.rom.reset_to_usb_boot(),
        'q' => hal.rom.reset_to_flash(),
        else => {},
    }
}

pub fn mark_dormant_write() void {
    dormant.mark_dormant_write();
    if (has_xosc_companion) companion.mark_entry();
}

pub fn mark_dormant_wake() void {
    if (has_xosc_companion) companion.mark_wake();
}
