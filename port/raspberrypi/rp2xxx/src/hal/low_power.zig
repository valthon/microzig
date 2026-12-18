const std = @import("std");
const m = @import("microzig");
const chip = @import("compatibility.zig").chip;
const p = m.chip.peripherals;
const clocks = @import("clocks.zig");
const dormant_clocks = @import("low_power_clocks.zig");
const irq = @import("low_power_irq.zig");
const plan = @import("low_power_plan.zig");
const multicore = @import("multicore.zig");
const gpio = @import("gpio.zig");
const dma = @import("dma.zig");
const watchdog = @import("watchdog.zig");
const system = @import("system_timer.zig");
const rtc = @import("rtc.zig");
const aon = @import("always_on_timer.zig");
const powman = @import("low_power_powman.zig");
const root = @import("root");

pub const DormantSource = dormant_clocks.Source;
pub const Domains = if (chip == .RP2350) powman.Domains else @compileError("POWMAN requires RP2350");
pub const PowerWakePin = if (chip == .RP2350) powman.WakePin else @compileError("POWMAN requires RP2350");
pub const persistent = if (chip == .RP2350) &powman.persistent else @compileError("POWMAN requires RP2350");
pub const wake_reason = if (chip == .RP2350) powman.wake_reason else @compileError("POWMAN requires RP2350");
pub const capture_boot_evidence = if (chip == .RP2350) capture_boot else @compileError("POWMAN requires RP2350");

pub const GPIO_Wake = struct { pin: gpio.Pin, events: gpio.IRQ_Events };
pub const Keep = struct { en0: u32 = 0, en1: u32 = 0 };
pub const Options = struct {
    clocks: clocks.config.Global = m.hal.clock_config,
    timer: u1 = 0,
    timer_alarm: system.Alarm = .alarm3,
    keep: Keep = .{},
    /// RP2350-E9. Disable the input buffers of these unused bank 0 pins
    /// for the transaction. A pin selected for wake cannot be in this mask.
    isolate_pins: u48 = 0,
    ignore_debugger: bool = false,
    vreg_unlock: bool = true,
};
pub const Error = error{ NoWakeSource, Busy, InvalidPin, WakeSourceOwned, WakeIrqPending, WakePinUnusable, WatchdogConflict, InvalidDeadline, UnsupportedConfig, WakeSourceStopped, WakeIrqForced, DeadlineTooClose, DeadlineTooFar, Rejected, Woken, Timeout };
pub const WakeResult = struct {
    system_timer: bool = false,
    rtc_alarm: bool = false,
    aon_alarm: bool = false,
    gpio: u48 = 0,
    gpio_unknown: bool = false,
    unknown: bool = false,
    any_irq: bool = false,
    slept_ms: ?u64 = null,

    fn pending(result: WakeResult) bool {
        return result.system_timer or result.rtc_alarm or result.aon_alarm or result.gpio != 0 or result.gpio_unknown or result.any_irq or result.unknown;
    }
};

const Mode = enum { sleep, dormant, power_down };
const Phase = plan.Phase;
var phase: Phase = if (chip == .RP2350) .boot else .active;
var recovery: Recovery = .{};

// The public RTC facade uses this guard before touching application state.
// Internal transaction code uses the private RTC and AON drivers directly.
pub fn check_wake_configuration(tick_source: bool) error{Busy}!void {
    return plan.check_wake_configuration(@atomicLoad(Phase, &phase, .acquire), tick_source);
}

fn capture_boot() void {
    if (@atomicLoad(Phase, &phase, .acquire) != .boot) return;
    powman.capture_boot_evidence();
    set_phase(.active);
}

fn Wake(comptime mode: Mode) type {
    return struct {
        system_timer: ?u64 = null,
        rtc_alarm: if (chip == .RP2040) ?rtc.DateTime else void = if (chip == .RP2040) null else {},
        aon_alarm: ?u64 = null,
        gpio: if (mode == .power_down) []const powman.WakePin else []const GPIO_Wake = &.{},
        any_irq: bool = false,
    };
}

fn normalize(comptime mode: Mode, comptime source: DormantSource, input: anytype) Wake(mode) {
    var wake: Wake(mode) = .{};
    inline for (@typeInfo(@TypeOf(input)).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "system_timer") or std.mem.eql(u8, name, "any_irq")) {
            if (mode != .sleep) @compileError(name ++ " is available only in sleep");
        }
        if (comptime std.mem.eql(u8, name, "rtc_alarm")) {
            if (chip != .RP2040) @compileError("use aon_alarm on RP2350");
        }
        if (comptime std.mem.eql(u8, name, "aon_alarm")) {
            if (chip != .RP2350) @compileError("use rtc_alarm on RP2040");
            if (mode == .dormant and source != .lposc) @compileError("AON dormant wake requires .lposc");
        }
        if (comptime mode == .dormant and std.mem.eql(u8, name, "rtc_alarm") and source != .xosc_for_rtc)
            @compileError("RTC dormant wake requires .xosc_for_rtc");
        @field(wake, name) = @field(input, name);
    }
    return wake;
}

/// System timer deadlines are absolute microseconds. AON deadlines are absolute milliseconds.
pub fn sleep(wake: anytype, comptime opts: Options) Error!WakeResult {
    return idle(.sleep, .xosc, normalize(.sleep, .xosc, wake), opts);
}

/// Wake in place. slept_ms is null when no wall clock survived.
pub fn dormant(wake: anytype, comptime source: DormantSource, comptime opts: Options) Error!WakeResult {
    if (chip == .RP2040 and source == .lposc) @compileError("RP2040 has no LPOSC");
    if (chip == .RP2350 and source == .xosc_for_rtc) @compileError("RP2350 has no RTC");
    return idle(.dormant, source, normalize(.dormant, source, wake), opts);
}

pub fn power_down(domains: Domains, input: anytype, comptime opts: Options) Error!noreturn {
    if (m.config.ram_image) @compileError("POWMAN power-down requires a flash image");
    const wake = normalize(.power_down, .lposc, input);
    const cs = m.interrupt.enter_critical_section();
    defer cs.leave();
    const snapshot = irq.Snapshot.capture();
    try begin();
    errdefer end_check();
    try snapshot.check_local(false, false);
    _ = try check(.power_down, .lposc, wake, opts);
    const state = try powman.check(domains, wake.gpio);
    recovery = .{ .p1 = .{} };
    set_phase(.prepare);
    var immediate: Immediate = .{ .snapshot = snapshot };
    recovery.record.enables = true;
    immediate.isolated = isolate_inputs(opts.isolate_pins);
    immediate.snapshot.?.disable_non_wake();
    if (immediate.snapshot.?.check_local(false, true)) |_| {} else |err| {
        try complete(.power_down, opts, &immediate);
        return err;
    }
    recovery.record.wake = true;
    recovery.record.cancel = true;
    remember_aon_tick();
    const result = request_power_down(state, wake, opts, &immediate.snapshot.?);
    try complete(.power_down, opts, &immediate);
    return result;
}

fn request_power_down(state: u4, wake: Wake(.power_down), comptime opts: Options, snapshot: *irq.Snapshot) Error {
    recovery.p1.?.prepare(state, wake.gpio, wake.aon_alarm, opts.ignore_debugger, opts.vreg_unlock) catch |err| return err;
    const poll_only = if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "powman_before_request"))
        root.low_power_test.powman_before_request() catch return error.Busy
    else
        false;
    if (!poll_only) snapshot.prepare_sleep(false) catch return error.Timeout;
    if (wake.aon_alarm) |target| {
        const now = aon.get_time();
        if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "powman_lead_sample"))
            root.low_power_test.powman_lead_sample(now);
        plan.check_lead(now, target, 10) catch |err| return err;
    }
    set_phase(.power_down_wait);
    return recovery.p1.?.request(state, poll_only);
}

fn begin() error{Busy}!void {
    if (m.hal.get_cpu_id() != 0 or irq.in_isr()) return error.Busy;
    if (@cmpxchgStrong(Phase, &phase, .active, .check, .acq_rel, .acquire) != null) return error.Busy;
}

pub fn clock_applied() void {
    if (@atomicLoad(Phase, &phase, .acquire) == .restore_failed) recovery.record.clocks = false;
}

pub fn mark_power_down_committed() void {
    set_phase(.power_down_committed);
}

fn set_phase(next: Phase) void {
    @atomicStore(Phase, &phase, next, .release);
}

fn end_check() void {
    _ = @cmpxchgStrong(Phase, &phase, .check, .active, .release, .monotonic);
}

const Checked = struct {
    rtc_enabled: bool = false,
    watchdog_enabled: bool = false,
};

fn check(comptime mode: Mode, comptime source: DormantSource, wake: Wake(mode), comptime opts: Options) Error!Checked {
    comptime dormant_clocks.validate_config(opts.clocks);
    if (mode == .dormant and source == .xosc_for_rtc and opts.clocks.rtc == null)
        @compileError(".xosc_for_rtc requires clk_rtc in opts.clocks");
    if (chip == .RP2040 and opts.timer != 0) @compileError("RP2040 only has TIMER0");
    if (chip == .RP2040 and opts.isolate_pins != 0) @compileError("isolate_pins is an RP2350 option");
    const has_rtc = if (chip == .RP2040) wake.rtc_alarm != null else false;
    if (wake.gpio.len == 0 and wake.system_timer == null and wake.aon_alarm == null and !has_rtc and !wake.any_irq)
        return error.NoWakeSource;
    const core1 = multicore.get_core1_state();
    if (plan.core1_busy(core1)) return error.Busy;
    if (mode == .power_down and core1 == .bootrom_wait) {
        const test_bootrom_wait = if (@hasDecl(root, "low_power_test") and
            @hasDecl(root.low_power_test, "powman_allow_bootrom_wait"))
            root.low_power_test.powman_allow_bootrom_wait()
        else
            false;
        if (!test_bootrom_wait or wake.aon_alarm == null) return error.Busy;
    }
    for (0..if (chip == .RP2040) @as(usize, 12) else 16) |index| {
        if (dma.channel(@intCast(index)).get_regs().ctrl_trig.read().BUSY != 0) return error.Busy;
    }
    if (mode != .sleep and p.USB.MAIN_CTRL.read().CONTROLLER_EN != 0) return error.Busy;
    const wd = p.WATCHDOG.CTRL.read();
    try dormant_clocks.check(opts.clocks, mode == .dormant);
    inline for (.{ p.UART0, p.UART1 }) |uart| try check_uart(uart, opts);

    if (wake.gpio.len != 0 or opts.isolate_pins != 0) {
        if (!out_of_reset(.only(.io_bank0)) or !out_of_reset(.only(.pads_bank0)) or
            (chip == .RP2350 and !out_of_reset(.only(.sysinfo)))) return error.WakeSourceStopped;
    }
    const count = gpio_count();
    if (@as(u64, opts.isolate_pins) >> @as(u6, @intCast(count)) != 0) return error.InvalidPin;
    var pins = opts.isolate_pins;
    for (wake.gpio) |pin| {
        const n = @backingInt(pin.pin);
        if (n >= count) return error.InvalidPin;
        if (mode != .power_down and @as(u4, @bitCast(pin.events)) == 0) return error.InvalidPin;
        const bit = @as(u48, 1) << n;
        if (pins & bit != 0) return error.InvalidPin;
        pins |= bit;
        const pad = pin.pin.get_pads_reg().read();
        try plan.check_pad(pad.IE != 0, if (chip == .RP2350) pad.ISO != 0 else false);
        try plan.check_gpio_route(false, false, gpio.wake_pin_owned(pin.pin), false);
    }
    if (mode == .dormant or (mode == .sleep and wake.gpio.len != 0)) {
        const dormant_route = mode == .dormant;
        try plan.check_gpio_route(gpio.wake_route_enabled(dormant_route), dormant_route and gpio.qspi_dormant_enabled(), false, gpio.wake_irq_forced(dormant_route));
    }
    if (mode == .sleep and wake.gpio.len != 0) try irq.check_line(.IO_IRQ_BANK0);

    var result = Checked{};
    const timer = system.num(opts.timer);
    const regs = timer.get_regs();
    var timer_lead: ?u64 = null;
    if (wake.system_timer) |target| {
        if (!system_timer_running(opts.timer)) return error.WakeSourceStopped;
        const locked = if (chip == .RP2350) regs.LOCKED.read().LOCKED != 0 else false;
        try plan.check_alarm_ownership(false, false, locked or (regs.ARMED.raw | regs.INTE.raw) & alarm_bit(opts) != 0, false);
        if (regs.INTF.raw & alarm_bit(opts) != 0) return error.WakeIrqForced;
        try irq.check_line(timer_line(opts));
        const ahead = target -| timer.read();
        if (ahead >= 1 << 31) return error.DeadlineTooFar;
        timer_lead = ahead;
    }

    if (chip == .RP2040) {
        const rtc_ready = out_of_reset(.only(.rtc));
        if (has_rtc and !rtc_ready) return error.WakeSourceStopped;
        if (rtc_ready) {
            const match = p.RTC.IRQ_SETUP_0.read();
            try plan.check_alarm_ownership(match.MATCH_ENA != 0 or match.MATCH_ACTIVE != 0 or p.RTC.INTE.read().RTC != 0, false, false, false);
        }
        if ((has_rtc or mode == .dormant) and rtc_ready) {
            const hz = opts.clocks.get_frequency(.clk_rtc);
            result.rtc_enabled = rtc.admitted(hz) catch |err| if (has_rtc) return err else false;
        }
        if (wake.rtc_alarm) |target| {
            if (p.RTC.INTF.read().RTC != 0) return error.WakeIrqForced;
            try irq.check_line(.RTC_IRQ);
            if (!result.rtc_enabled) return error.WakeSourceStopped;
            try plan.check_rtc_date(target);
            try plan.check_rtc_date(rtc.get_datetime());
        }
    } else {
        try plan.check_alarm_ownership(false, aon.alarm.is_enabled() or aon.alarm.get_power_up(), false, mode == .power_down and powman.slots_enabled());
        if (mode != .sleep or wake.aon_alarm != null) {
            try aon.check_record(@import("clocks/common.zig").xosc_freq);
        }
        if (mode == .power_down or (mode == .sleep and wake.aon_alarm != null)) {
            try plan.check_alarm_ownership(false, false, false, p.POWMAN.INTE.raw != 0);
            if (p.POWMAN.INTF.raw != 0) return error.WakeIrqForced;
            try irq.check_line(.POWMAN_IRQ_TIMER);
            if (mode == .power_down) try irq.check_line(.POWMAN_IRQ_POW);
        }
        if (wake.aon_alarm != null) {
            const source_now = aon.get_clock_source();
            if (!aon.is_enabled() or source_now == .none) return error.WakeSourceStopped;
            // RP2350 §12.10.5.3: the XOSC input is actually clk_ref.
            if (mode == .sleep and source_now == .xosc and (p.CLOCKS.CLK_REF_SELECTED.raw != 0x4 or
                p.CLOCKS.ENABLED0.raw & aon_sleep_clocks.en0 == 0))
                return error.WakeSourceStopped;
        }
    }

    result.watchdog_enabled = wd.ENABLE != 0;
    if (result.watchdog_enabled) {
        if (mode != .power_down and !timer_out_of_reset(opts.timer)) return error.WakeSourceStopped;
        const dbg = regs.DBGPAUSE.read();
        try (plan.Watchdog{
            .enabled = true,
            .mode = switch (mode) {
                .sleep => .sleep,
                .dormant => .dormant,
                .power_down => .power_down,
            },
            .timer_lead_us = timer_lead,
            .prepare_us = if (mode != .sleep) 0 else if (has_rtc)
                plan.rtc_arm_budget_us(opts.clocks.get_frequency(.clk_rtc).?)
            else if (chip == .RP2350 and m.hal.compatibility.arch == .arm)
                irq.wic_wait_us
            else
                0,
            .same_tick = system_timer_running(opts.timer),
            .debug_agrees = (dbg.DBG0 == 0 or wd.PAUSE_DBG0 != 0) and (dbg.DBG1 == 0 or wd.PAUSE_DBG1 != 0),
            .tracked = chip != .RP2040 or watchdog.tracks_enabled(),
            .dormant_freezes = source == .xosc,
            .restore_us = if (mode == .dormant) dormant_clocks.restore_budget_us(opts.clocks, chip == .RP2350 and aon.is_enabled() and aon.get_clock_source() != .lposc) else 0,
            .remaining_us = watchdog.remaining_us(),
        }).check();
    }
    return result;
}

fn out_of_reset(mask: m.hal.resets.Mask) bool {
    const bits: u32 = @bitCast(mask);
    return p.RESETS.RESET.raw & bits == 0 and m.hal.resets.reset_done(mask);
}

fn timer_out_of_reset(comptime index: u1) bool {
    return out_of_reset(if (chip == .RP2040) .only(.timer) else if (index == 0) .only(.timer0) else .only(.timer1));
}

fn system_timer_running(comptime index: u1) bool {
    if (!timer_out_of_reset(index)) return false;
    const regs = system.num(index).get_regs();
    return plan.timer_available(false, true, regs.PAUSE.read().PAUSE != 0, chip == .RP2040 or regs.SOURCE.read().CLK_SYS == .TICK);
}

fn gpio_count() u8 {
    if (chip == .RP2040) return 30;
    return if (p.SYSINFO.PACKAGE_SEL.read().PACKAGE_SEL == 1) 30 else 48;
}

fn isolate_inputs(mask: u48) u48 {
    var enabled: u48 = 0;
    var pins = mask;
    while (pins != 0) {
        const index: u6 = @intCast(@ctz(pins));
        const bit = @as(u48, 1) << index;
        const pin = gpio.num(index);
        if (pin.get_pads_reg().read().IE != 0) enabled |= bit;
        pin.set_input_enabled(false);
        pins &= ~bit;
    }
    return enabled;
}

fn restore_inputs(enabled: u48) void {
    var pins = enabled;
    while (pins != 0) {
        const index: u6 = @intCast(@ctz(pins));
        gpio.num(index).set_input_enabled(true);
        pins &= ~(@as(u48, 1) << index);
    }
}

fn check_uart(uart: anytype, comptime opts: Options) error{Busy}!void {
    if (uart.UARTCR.read().UARTEN == 0 or uart.UARTFR.read().BUSY == 0) return;
    const peri_hz = if (opts.clocks.peri) |cfg| cfg.frequency() else return error.Busy;
    const sys_hz = opts.clocks.get_frequency(.clk_sys) orelse opts.clocks.sys_freq orelse return error.Busy;
    const divider = @as(u64, uart.UARTIBRD.read().BAUD_DIVINT) * 64 + uart.UARTFBRD.read().BAUD_DIVFRAC;
    // RP2040 §4.2, RP2350 §12.1. The UART baud is clk_peri * 4 / divider.
    const bound = (320 * divider * sys_hz) / (4 * @as(u64, peri_hz));
    var reads = @max(1, bound);
    while (reads != 0) : (reads -= 1) {
        if (uart.UARTFR.read().BUSY == 0) return;
    }
    return error.Busy;
}

fn alarm_bit(comptime opts: Options) u32 {
    return @as(u32, 1) << @backingInt(opts.timer_alarm);
}

fn timer_line(comptime opts: Options) m.cpu.Interrupt {
    return @field(m.cpu.Interrupt, if (chip == .RP2040)
        std.fmt.comptimePrint("TIMER_IRQ_{d}", .{@backingInt(opts.timer_alarm)})
    else
        std.fmt.comptimePrint("TIMER{d}_IRQ_{d}", .{ opts.timer, @backingInt(opts.timer_alarm) }));
}

const Armed = struct {
    system_timer: bool = false,
    rtc_alarm: bool = false,
    aon_alarm: bool = false,
    gpio: usize = 0,
};

const Immediate = struct {
    snapshot: ?irq.Snapshot = null,
    sleep_clocks: ?Keep = null,
    isolated: u48 = 0,
    armed: Armed = .{},
    pins: []const GPIO_Wake = &.{},
};

fn idle(comptime mode: Mode, comptime source: DormantSource, wake: Wake(mode), comptime opts: Options) Error!WakeResult {
    const cs = m.interrupt.enter_critical_section();
    defer cs.leave();

    const snapshot = irq.Snapshot.capture();

    try begin();
    errdefer end_check();
    try snapshot.check_local(wake.any_irq, false);

    const checked = try check(mode, source, wake, opts);

    recovery = .{};
    set_phase(.prepare);
    var immediate: Immediate = .{ .pins = wake.gpio };
    recovery.record.enables = true;
    immediate.isolated = isolate_inputs(opts.isolate_pins);
    immediate.snapshot = snapshot;

    if (!wake.any_irq) {
        immediate.snapshot.?.disable_non_wake();
        // A local exception can pend in the interval between Check and
        // masking SysTick. Preserve it and leave without entering WFI.
        if (immediate.snapshot.?.check_local(false, true)) |_| {} else |err| {
            try complete(mode, opts, &immediate);
            return err;
        }
    }

    if (wake.any_irq) immediate.snapshot.?.keep_application_wake();
    const common = @import("clocks/common.zig");
    if ((mode == .dormant and source == .xosc and checked.watchdog_enabled) or
        (mode == .sleep and system_timer_running(opts.timer)))
        common.poll_timer = system.num(opts.timer);
    defer common.poll_timer = null;
    const result = enter(mode, source, wake, opts, checked, &immediate);
    const measure_restore = comptime mode == .dormant and @hasDecl(root, "low_power_test") and
        @hasDecl(root.low_power_test, "mark_guard_restore");
    if (measure_restore and checked.watchdog_enabled)
        root.low_power_test.mark_guard_restore(dormant_clocks.restore_budget_us(opts.clocks, recovery.record.tick));

    const restored = complete(mode, opts, &immediate);
    if (measure_restore and checked.watchdog_enabled) root.low_power_test.finish_guard_restore();
    try restored;
    return result;
}

fn remember_aon_tick() void {
    const source = aon.get_clock_source();
    if (aon.is_enabled() and source != .none and source != .lposc) {
        recovery.aon_source = source;
        recovery.record.tick = true;
    }
}

fn enter(
    comptime mode: Mode,
    comptime source: DormantSource,
    wake: Wake(mode),
    comptime opts: Options,
    checked: Checked,
    immediate: *Immediate,
) Error!WakeResult {
    if (mode == .dormant) {
        if (chip == .RP2350 and aon.is_enabled()) {
            remember_aon_tick();
            try powman.switch_aon_tick(.lposc);
        }
        const Restore = struct {
            fn run() error{Timeout}!void {
                var reads: dormant_clocks.WaitReads = @splat(.{});
                if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "clock_restore")) {
                    try dormant_clocks.restore_measured(opts.clocks, source, &reads);
                    root.low_power_test.clock_restore(reads);
                } else {
                    try dormant_clocks.restore(opts.clocks, source);
                }
            }
        };
        recovery.clocks = Restore.run;
        recovery.record.clocks = true;
        try dormant_clocks.prepare(opts.clocks, source);
    }

    if (mode == .dormant and @hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "before_dormant_arm"))
        try root.low_power_test.before_dormant_arm();
    recovery.record.wake = true;

    arm_wake(mode, wake, opts, &immediate.armed) catch |err| {
        if (mode == .sleep and err == error.DeadlineTooClose and immediate.armed.system_timer) {
            const fired = system.num(opts.timer).get_regs().INTR.raw & alarm_bit(opts) != 0;
            try plan.timer_fired_at_backstop(fired);
            return .{
                .system_timer = fired,
                .rtc_alarm = if (chip == .RP2040) immediate.armed.rtc_alarm and p.RTC.INTR.read().RTC != 0 else false,
            };
        }
        return err;
    };
    if (mode == .sleep) {
        immediate.sleep_clocks = capture_sleep();

        const keep = effective_sleep_clocks(wake, opts, checked.watchdog_enabled);

        p.CLOCKS.SLEEP_EN0.write_raw(keep.en0);

        p.CLOCKS.SLEEP_EN1.write_raw(keep.en1);

        try immediate.snapshot.?.prepare_sleep(false);
    }
    const started = if (mode == .dormant) wall_time(opts, source, checked.rtc_enabled) else null;
    if (mode == .dormant and @hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "mark_lead_check"))
        root.low_power_test.mark_lead_check();

    try check_armed_deadlines(mode, wake, opts);

    var result = read_wake(mode, wake, opts, immediate.snapshot.?);
    const skip_recheck = if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "skip_raw_recheck")) root.low_power_test.skip_raw_recheck() else false;
    if (!result.pending() or skip_recheck) {
        set_phase(.asleep);
        if (mode == .sleep) {
            while (true) {
                if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "mark_sleep_wait"))
                    root.low_power_test.mark_sleep_wait(false);

                irq.wait();

                if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "mark_sleep_wait"))
                    root.low_power_test.mark_sleep_wait(true);

                result = read_wake(mode, wake, opts, immediate.snapshot.?);
                if (result.pending()) break;

                clear_spurious_sleep(wake, opts);

                result = read_wake(mode, wake, opts, immediate.snapshot.?);
                if (result.pending()) break;
            }
        } else {
            if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "mark_dormant_write"))
                root.low_power_test.mark_dormant_write();
            try dormant_clocks.enter(opts.clocks, source);
            if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "mark_dormant_wake"))
                root.low_power_test.mark_dormant_wake();
            result = read_wake(mode, wake, opts, immediate.snapshot.?);
            switch (plan.dormant_fallback(result.pending(), wake.gpio.len != 0)) {
                .none => {},
                .gpio_unknown => result.gpio_unknown = true,
                .unknown => result.unknown = true,
            }
        }
    }
    if (started) |start| result.slept_ms = (wall_time(opts, source, checked.rtc_enabled) orelse start) -| start;
    return result;
}

fn arm_wake(comptime mode: Mode, wake: Wake(mode), comptime opts: Options, armed: *Armed) Error!void {
    if (mode == .sleep and wake.system_timer != null) {
        const timer = system.num(opts.timer);
        const target = wake.system_timer.?;
        _ = try plan.system_lead(timer.read(), target);
        armed.system_timer = true;
        timer.clear_interrupt(opts.timer_alarm);
        timer.schedule_alarm(opts.timer_alarm, @truncate(target));
        timer.set_interrupt_enabled(opts.timer_alarm, true);
        irq.enable(timer_line(opts));
    }
    if (chip == .RP2040) {
        if (wake.rtc_alarm) |target| {
            armed.rtc_alarm = true;
            const partial = if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "rtc_seconds_only"))
                root.low_power_test.rtc_seconds_only()
            else
                false;
            const budget_us = plan.rtc_arm_budget_us(opts.clocks.get_frequency(.clk_rtc).?);
            rtc.irq.enable();
            try rtc.alarm.arm_owned(if (partial) .{ .second = target.second } else .{
                .year = target.year,
                .month = target.month,
                .day = target.day,
                .hour = target.hour,
                .minute = target.minute,
                .second = target.second,
            }, budget_us, wake.system_timer);
            if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "mark_rtc_armed"))
                root.low_power_test.mark_rtc_armed(p.RTC.IRQ_SETUP_0.read().MATCH_ACTIVE != 0);
            if (mode == .sleep) irq.enable(.RTC_IRQ);
        }
    } else if (wake.aon_alarm) |target| {
        armed.aon_alarm = true;
        powman.arm_immediate_alarm(target, mode == .sleep);
        if (mode == .sleep) irq.enable(.POWMAN_IRQ_TIMER);
    }
    for (wake.gpio) |pin| {
        armed.gpio += 1;
        gpio.clear_wake_edges(pin.pin, pin.events);
        gpio.replace_wake_events(pin.pin, mode == .dormant, pin.events);
    }
    if (mode == .sleep and wake.gpio.len != 0) irq.enable(.IO_IRQ_BANK0);
}

fn check_armed_deadlines(comptime mode: Mode, wake: Wake(mode), comptime opts: Options) error{DeadlineTooClose}!void {
    if (wake.system_timer) |target| {
        const timer = system.num(opts.timer);
        const now = timer.read_low();
        if (plan.system_missed(now, @truncate(target), timer.get_regs().INTR.raw & alarm_bit(opts) != 0)) return error.DeadlineTooClose;
    }
    if (chip == .RP2040) {
        if (wake.rtc_alarm) |target| {
            const now = plan.rtc_seconds(rtc.get_datetime());
            const target_seconds = plan.rtc_seconds(target);
            if (mode == .dormant) {
                const partial = if (@hasDecl(root, "low_power_test") and @hasDecl(root.low_power_test, "rtc_seconds_only"))
                    root.low_power_test.rtc_seconds_only()
                else
                    false;
                // The fixture intentionally observes an already matching
                // seconds-only alarm, including the case where activation
                // crosses the current second.
                if (partial) return;
                try plan.check_lead(now, target_seconds, 2);
            }
            if (plan.absolute_missed(now, target_seconds, p.RTC.INTR.read().RTC != 0)) return error.DeadlineTooClose;
        }
    } else if (wake.aon_alarm) |target| {
        const now = aon.get_time();
        if (mode == .dormant) try plan.check_lead(now, target, 10);
        if (plan.absolute_missed(now, target, aon.alarm.has_expired())) return error.DeadlineTooClose;
    }
}

fn read_wake(comptime mode: Mode, wake: Wake(mode), comptime opts: Options, snapshot: irq.Snapshot) WakeResult {
    var result: WakeResult = .{};
    // The edge latches survive oscillator restart. Sample them across the
    // entire bank before reading any live levels (RP2040 §2.19.3, RP2350 §9.5).
    for (wake.gpio) |pin| {
        if (gpio.wake_event_pending(pin.pin, .{ .rise = pin.events.rise, .fall = pin.events.fall }))
            result.gpio |= @as(u48, 1) << @backingInt(pin.pin);
    }
    for (wake.gpio) |pin| {
        if (gpio.wake_event_pending(pin.pin, .{ .high = pin.events.high, .low = pin.events.low }))
            result.gpio |= @as(u48, 1) << @backingInt(pin.pin);
    }
    if (wake.system_timer != null) result.system_timer = system.num(opts.timer).get_regs().INTR.raw & alarm_bit(opts) != 0;
    if (chip == .RP2040) {
        if (wake.rtc_alarm != null) result.rtc_alarm = p.RTC.INTR.read().RTC != 0;
    } else if (wake.aon_alarm != null) {
        result.aon_alarm = aon.alarm.has_expired();
    }
    if (mode == .sleep and wake.any_irq and !result.pending()) {
        var hal_lines: u64 = 0;
        if (wake.system_timer != null) hal_lines |= irq.line_mask(timer_line(opts));
        if (wake.gpio.len != 0) hal_lines |= irq.line_mask(.IO_IRQ_BANK0);
        if (chip == .RP2040) {
            if (wake.rtc_alarm != null) hal_lines |= irq.line_mask(.RTC_IRQ);
        } else if (wake.aon_alarm != null) hal_lines |= irq.line_mask(.POWMAN_IRQ_TIMER);
        result.any_irq = snapshot.application_pending(hal_lines);
    }
    return result;
}

fn wall_time(comptime opts: Options, comptime source: DormantSource, rtc_enabled: bool) ?u64 {
    if (chip == .RP2350) return if (aon.is_enabled()) aon.get_time() else null;
    if (!dormant_clocks.rtc_survives(opts.clocks, source) or !rtc_enabled) return null;
    const now = rtc.get_datetime();
    plan.check_rtc_date(now) catch return null;
    return plan.rtc_seconds(now) * 1000;
}

fn capture_sleep() Keep {
    return .{ .en0 = p.CLOCKS.SLEEP_EN0.raw, .en1 = p.CLOCKS.SLEEP_EN1.raw };
}

fn clear_spurious_sleep(wake: Wake(.sleep), comptime opts: Options) void {
    if (wake.system_timer != null) irq.clear_pending(timer_line(opts));
    if (wake.gpio.len != 0) irq.clear_pending(.IO_IRQ_BANK0);
    if (chip == .RP2040) {
        if (wake.rtc_alarm != null) irq.clear_pending(.RTC_IRQ);
    } else if (wake.aon_alarm != null) {
        irq.clear_pending(.POWMAN_IRQ_TIMER);
    }
}

fn wake_sleep_clocks(wake: Wake(.sleep), comptime opts: Options) Keep {
    var keep: Keep = .{};
    // RP2040 Table 251 and RP2350 SLEEP_EN register descriptions.
    if (chip == .RP2040) {
        if (wake.rtc_alarm != null) keep.en0 |= rtc_sleep_clocks.en0;
        if (wake.gpio.len != 0) keep.en0 |= 1 << 8;
    } else {
        if (wake.aon_alarm != null) keep.en0 |= aon_sleep_clocks.en0;
        if (wake.gpio.len != 0) keep.en0 |= 1 << 13;
    }
    if (wake.system_timer != null) keep.en1 |= system_sleep_clocks(opts.timer).en1;
    return keep;
}

const rtc_sleep_clocks: Keep = .{ .en0 = 1 << 21 };
const aon_sleep_clocks: Keep = .{ .en0 = 1 << 23 };

fn system_sleep_clocks(comptime index: u1) Keep {
    return .{ .en1 = if (chip == .RP2040) 1 << 5 else plan.rp2350_timer_keep(index) };
}

fn effective_sleep_clocks(wake: Wake(.sleep), comptime opts: Options, watchdog_enabled: bool) Keep {
    const original = if (wake.any_irq) capture_sleep() else opts.keep;
    var keep = wake_sleep_clocks(wake, opts);
    keep.en0 |= original.en0;
    keep.en1 |= original.en1;
    if (p.USB.MAIN_CTRL.read().CONTROLLER_EN != 0)
        keep.en1 |= if (chip == .RP2040) 3 << 10 else 3 << 26;
    if (watchdog_enabled) keep.en1 |= if (chip == .RP2040) 1 << 12 else (1 << 28) | (3 << 17);
    return keep;
}

const Recovery = struct {
    record: plan.Restore = .{},
    clocks: ?*const fn () error{Timeout}!void = null,
    aon_source: if (chip == .RP2350) ?aon.ClockSource else void = if (chip == .RP2350) null else {},
    p1: if (chip == .RP2350) ?powman.Transaction else void = if (chip == .RP2350) null else {},
};

fn release_wake(comptime mode: Mode, comptime opts: Options, immediate: *const Immediate) void {
    const armed = immediate.armed;
    if (mode == .power_down) {
        recovery.p1.?.release();
        return;
    }
    if (armed.system_timer) {
        const timer = system.num(opts.timer);
        timer.stop_alarm(opts.timer_alarm);
        timer.clear_interrupt(opts.timer_alarm);
        timer.set_interrupt_enabled(opts.timer_alarm, false);
        irq.clear_pending(timer_line(opts));
        m.cpu.interrupt.disable(timer_line(opts));
    }
    if (chip == .RP2350 and armed.aon_alarm) {
        powman.release_immediate_alarm();
        if (mode == .sleep) {
            irq.clear_pending(.POWMAN_IRQ_TIMER);
            m.cpu.interrupt.disable(.POWMAN_IRQ_TIMER);
        }
    }
    if (chip == .RP2040 and armed.rtc_alarm) {
        const Release = struct {
            pub fn disable_irq(_: @This()) void {
                rtc.irq.disable();
            }
            pub fn clear_pending(_: @This()) void {
                irq.clear_pending(.RTC_IRQ);
            }
            pub fn disable_match(_: @This()) void {
                rtc.alarm.disable_owned();
                if (mode == .sleep) m.cpu.interrupt.disable(.RTC_IRQ);
            }
        };
        plan.release_rtc(Release{});
    }
    for (immediate.pins[0..armed.gpio]) |pin| {
        gpio.replace_wake_events(pin.pin, mode == .dormant, .{});
        gpio.clear_wake_edges(pin.pin, pin.events);
    }
    if (mode == .sleep and armed.gpio != 0) {
        irq.clear_pending(.IO_IRQ_BANK0);
        m.cpu.interrupt.disable(.IO_IRQ_BANK0);
    }
}

fn complete(comptime mode: Mode, comptime opts: Options, immediate: ?*const Immediate) error{Timeout}!void {
    const Operations = struct {
        immediate: ?*const Immediate,

        pub fn run(self: @This(), comptime step: plan.Restore.Step) error{Timeout}!void {
            switch (step) {
                .wake => {
                    release_wake(mode, opts, self.immediate.?);
                },
                .cancel => if (chip == .RP2350) try recovery.p1.?.confirm_cancel(),
                .clocks => try recovery.clocks.?(),
                .tick => if (chip == .RP2350) try powman.switch_aon_tick(recovery.aon_source.?),
                .enables => {
                    const entry = self.immediate.?;
                    restore_inputs(entry.isolated);
                    if (entry.sleep_clocks) |saved| {
                        p.CLOCKS.SLEEP_EN0.write_raw(saved.en0);
                        p.CLOCKS.SLEEP_EN1.write_raw(saved.en1);
                    }

                    if (entry.snapshot) |saved| saved.restore();
                },
            }
        }
    };
    set_phase(.restore);
    recovery.record.walk(Operations{ .immediate = immediate }) catch |err| {
        set_phase(.restore_failed);
        return err;
    };
    set_phase(.active);
}

pub fn retry_restore() error{ Busy, Timeout }!void {
    const cs = m.interrupt.enter_critical_section();
    defer cs.leave();
    if (m.hal.get_cpu_id() != 0 or irq.in_isr()) return error.Busy;
    if (@atomicLoad(Phase, &phase, .acquire) == .active) return;
    if (plan.core1_busy(multicore.get_core1_state())) return error.Busy;
    // Recovery may follow application clock changes. Use read bounds, which
    // remain valid when the original tick source has stopped.
    if (@cmpxchgStrong(Phase, &phase, .restore_failed, .restore, .acq_rel, .acquire) != null) return error.Busy;
    // The immediate record (wake sources, pads and masks) always completed.
    try complete(.dormant, .{}, null);
}
