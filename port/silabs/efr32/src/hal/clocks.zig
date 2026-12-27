const Bus = @import("power_bus.zig").Bus;
const power_sequence = @import("power_sequence.zig");
const mz = @import("microzig");
const hal = @import("../hal.zig");
const p = mz.chip.peripherals;
const cmu = p.CMU;
const plan = @import("clocks/plan.zig");
const tuning = @import("clocks/tuning.zig");
const arithmetic = @import("time_arithmetic.zig");
pub const Config = plan.Config;
pub const LfSource = plan.LfSource;
pub const TimeBase = plan.TimeBase;
pub const selected = plan.resolve(hal.options.clock orelse hal.board_options.clock, hal.board_options.hfxo_hz, hal.options.time_base);
pub const rates = selected.rates;
pub const fsrco_hz = plan.fsrco_hz;
pub const pclk_tolerance = plan.tolerance(selected.config.sysclk);
pub const timer_tolerance = plan.tolerance(selected.config.em01a);

pub const dpll_limit_us = 50_000;
// DS Tables 4.25–4.26 give typical starts of 188 us and 52 ms.
// Qualification and the board's 12.5 pF crystal warrant additional margin.
const hfxo_amplitude_us = 188 * 16;
/// Start with the search for the core bias.
pub var hfxo_limit_us: u32 = 0;
/// Start with the stored bias, as after every sleep.
pub var hfxo_wake_limit_us: u32 = 0;

pub fn read_hfxo_limits() void {
    const xtalcfg = Bus.read(&p.HFXO0.XTALCFG);
    // RM §9.2.5.2, in encoding order. The written minima, rather than
    // the names of the encodings, define the delay.
    const steady_us = [_]u32{ 16, 41, 83, 125, 166, 208, 250, 333, 416, 500, 666, 833, 1666, 2500, 4166, 7500 };
    const bias_us = [_]u32{ 8, 20, 41, 62, 83, 104, 125, 166, 208, 250, 333, 416, 833, 1250, 2083, 3750 };
    const steady_index: u4 = @backingInt(xtalcfg.TIMEOUTSTEADY);
    const bias_index: u4 = @backingInt(xtalcfg.TIMEOUTCBLSB);
    // The bias algorithm has no specified step count. Budget a settling
    // interval for every code in the 8-bit COREBIASANA range and one final
    // interval after restoring the selected code. Both delays can run 40% long.
    const search_us = 257 * bias_us[bias_index];
    hfxo_wake_limit_us = hfxo_amplitude_us + (steady_us[steady_index] * 14 + 9) / 10;
    hfxo_limit_us = hfxo_amplitude_us + ((steady_us[steady_index] + search_us) * 14 + 9) / 10;
}
// Add the reset configuration's 32768-cycle qualification (RM §9.5.5.3).
pub const lfxo_limit_us = 1_000_000 + 52_000 * 16;
// DS Table 4.29: 11.7 ms typical in precision mode. Add four low-frequency
// synchronization cycles (RM §4.2.4.4.4) and use a fourfold margin.
const lfrco_sync_us = 4 * (11_700 + 4 * 32);
pub var hfxo_cycles: u32 = 0;
pub var dpll_cycles: u32 = 0;

/// DWT CYCCNT. ARM Cortex-M33 DWT registers use the PPB and need no CMU gate.
const core = mz.cpu.peripherals;

pub fn start_cycle_counter() void {
    core.dcb.DEMCR.modify(.{ .TRCENA = 1 });
    core.dwt.CYCCNT = 0;
    core.dwt.CTRL.modify(.{ .CYCCNTENA = 1 });
}

pub fn cycles() u32 {
    if (@import("builtin").is_test and @import("builtin").cpu.arch != .thumb and !@hasDecl(mz, "power_bus")) return mz.cpu.cycles();
    return Bus.read(&core.dwt.CYCCNT);
}

pub const Deadline = struct {
    start: u32,
    budget: u32,

    pub fn expired(self: Deadline) bool {
        return cycles() -% self.start >= self.budget;
    }
};

/// Panics if the time is longer than half the range of the 32-bit cycle
/// counter, about 27 s at 78 MHz. Poll `expired` at least that often.
pub fn deadline(us: u32, max_mhz: u32) Deadline {
    const budget = arithmetic.cycle_budget(us, max_mhz) orelse @panic("Deadline is too long for the cycle counter");
    return .{ .start = cycles(), .budget = budget };
}

pub fn minimum_cpu_cycles(us: u32) ?u32 {
    return arithmetic.minimum_ticks(us, rates.cpu, pclk_tolerance.high_ppm);
}

pub const cycle_budget_at_rate = arithmetic.cycle_budget_hz;

pub fn deadline_at_rate(us: u32, cpu_hz: u32) Deadline {
    const budget = cycle_budget_at_rate(us, cpu_hz) orelse @panic("Deadline is too long for the cycle counter");
    return .{ .start = cycles(), .budget = budget };
}

pub fn cpu_cycle_budget(us: u32) ?u32 {
    return cycle_budget_at_rate(us, rates.cpu);
}

/// Use after the configured CPU clock has been installed.
pub fn cpu_deadline(us: u32) Deadline {
    return deadline_at_rate(us, rates.cpu);
}

/// A ready event wins if it is already visible when the deadline is checked.
pub fn wait(register: anytype, mask: u32, wanted: u32, limit: Deadline) bool {
    return power_sequence.poll(Bus.read_raw, register, mask, wanted, limit);
}

pub fn wait_or_panic(register: anytype, mask: u32, wanted: u32, limit: Deadline, comptime message: []const u8) void {
    if (!wait(register, mask, wanted, limit)) @panic(message);
}

pub const Gate = enum {
    ldma,
    prs,
    timer0,
    timer1,
    timer2,
    timer3,
    timer4,
    usart0,
    eusart0,
    eusart1,
    i2c0,
    i2c1,
    iadc0,
    wdog0,
    msc,
    sysrtc,
    gpio,
    buram,
    burtc,
    semailbox,
    radioaes,
};

pub fn enable(comptime gate: Gate) void {
    gate_write(gate, .set);
}

pub fn disable(comptime gate: Gate) void {
    switch (gate) {
        // Startup, shared bus and crypto gates stay open once enabled (startup and crypto designs).
        .msc, .sysrtc, .gpio, .ldma, .prs, .semailbox, .radioaes => @compileError("This EFR32 gate stays open"),
        .timer1 => if (hal.options.time_base == .timer1) @compileError("TIMER1 belongs to the time base"),
        else => {},
    }
    gate_write(gate, .clear);
}

/// Goes between an opened gate and the first access to a register behind it.
/// The write to the gate has then completed, and no later instruction has run
/// before (Armv8-M Architecture Reference Manual, B7.2.10 and B7.2.12).
pub fn gate_barrier() void {
    Bus.dsb();
    Bus.isb();
}

pub const KernelClock = struct {
    // The nominal frequency is source_hz / divisor. Keep the division exact
    // even when a custom PCLK gives LSPCLK a half-Hz nominal rate.
    source_hz: u32,
    divisor: u2 = 1,
    tolerance: plan.Tolerance,
};

const hclk: KernelClock = .{ .source_hz = rates.cpu, .tolerance = pclk_tolerance };
const pclk: KernelClock = .{ .source_hz = rates.pclk, .tolerance = pclk_tolerance };

/// LDMAXBAR is on PCLK while the LDMA engine runs on HCLK (RM Fig. 8.1).
pub const ldmaxbar_clock = pclk;

/// Functional clock before the peripheral's own divider. For flash and PRS
/// this reports the host clock. Flash mutation timing is independent of HCLK,
/// and synchronous PRS signals follow their peripheral clock (RM §§6.3, 13.3).
pub fn kernel_clock(comptime gate: Gate) KernelClock {
    // RM Figs. 8.1–8.3 and CMU_EUSART0CLKCTRL.CLKSEL.
    return switch (gate) {
        .ldma, .msc => hclk,
        .usart0, .i2c1, .prs => pclk,
        .i2c0 => .{ .source_hz = rates.pclk, .divisor = 2, .tolerance = pclk_tolerance },
        .timer0, .timer1, .timer2, .timer3, .timer4, .iadc0 => .{
            .source_hz = rates.em01a,
            .tolerance = timer_tolerance,
        },
        .eusart0, .eusart1 => .{
            .source_hz = rates.em01c,
            .tolerance = plan.tolerance(selected.config.em01c),
        },
        // EFR32MG24 Data Sheet Table 4.30, 944–1095 Hz.
        .wdog0 => .{ .source_hz = 1000, .tolerance = .{ .low_ppm = 56_000, .high_ppm = 95_000 } },
        else => @compileError("No driver kernel clock for " ++ @tagName(gate)),
    };
}

/// Select the source used by kernel_clock. Call with the peripheral disabled
/// and any disable synchronization complete (RM §§4.2.4.4, 8.5).
pub fn select_kernel_clock(comptime gate: Gate) void {
    switch (gate) {
        .eusart0 => cmu.EUSART0CLKCTRL.write(.{ .CLKSEL = .EM01GRPCCLK }),
        .iadc0 => cmu.IADCCLKCTRL.write(.{ .CLKSEL = .EM01GRPACLK }),
        .wdog0 => cmu.WDOG0CLKCTRL.write(.{ .CLKSEL = .ULFRCO }),
        else => @compileError("No driver clock mux for " ++ @tagName(gate)),
    }
}

/// Poll a single snapshot of the named bits per iteration.
pub inline fn wait_bits(register: anytype, comptime names: []const []const u8, comptime set: bool, limit: Deadline) bool {
    const mask = hal.field_mask(register, names);
    return wait(register, mask, if (set) mask else 0, limit);
}

fn wait_bits_or_panic(register: anytype, comptime names: []const []const u8, comptime set: bool, limit: Deadline, comptime message: []const u8) void {
    if (!wait_bits(register, names, set, limit)) @panic(message);
}

fn gate_write(comptime gate: Gate, action: hal.RegisterAlias) void {
    const fields = comptime gate_fields(gate);
    switch (gate) {
        .eusart0, .eusart1, .msc, .semailbox => Bus.alias_bits(&cmu.CLKEN1, action, fields),
        else => Bus.alias_bits(&cmu.CLKEN0, action, fields),
    }
}

fn gate_fields(comptime gate: Gate) []const []const u8 {
    return switch (gate) {
        .ldma => &.{ "LDMA", "LDMAXBAR" },
        .prs => &.{"PRS"},
        .timer0 => &.{"TIMER0"},
        .timer1 => &.{"TIMER1"},
        .timer2 => &.{"TIMER2"},
        .timer3 => &.{"TIMER3"},
        .timer4 => &.{"TIMER4"},
        .usart0 => &.{"USART0"},
        .eusart0 => &.{"EUSART0"},
        .eusart1 => &.{"EUSART1"},
        .i2c0 => &.{"I2C0"},
        .i2c1 => &.{"I2C1"},
        .iadc0 => &.{"IADC0"},
        .wdog0 => &.{"WDOG0"},
        .msc => &.{"MSC"},
        .sysrtc => &.{"SYSRTC0"},
        .gpio => &.{"GPIO"},
        .buram => &.{"BURAM"},
        .burtc => &.{"BURTC"},
        .semailbox => &.{"SEMAILBOXHOST"},
        .radioaes => &.{"RADIOAES"},
    };
}

pub fn open_startup_gates() void {
    const startup_fields = [_][]const u8{
        "SYSCFG", "DPLL0", "HFRCO0", "HFXO0", "FSRCO", "LFRCO", "LFXO", "GPIO", "SYSRTC0",
    };
    const fields: []const []const u8 = if (hal.options.time_base == .timer1)
        &(startup_fields ++ .{"TIMER1"})
    else
        &startup_fields;
    hal.write_alias_bits(&cmu.CLKEN0, .set, fields);
    hal.write_alias_bits(&cmu.CLKEN1, .set, &.{"MSC"});
}

/// Used by the self-test's panic path once peripheral attribution is set.
pub fn select_fsrco_for_panic() void {
    const wait_states = Bus.read(&p.MSC.READCTRL).MODE;
    if (wait_states == .WS0) Bus.write(&p.MSC.READCTRL, .{ .MODE = .WS1 });
    Bus.write(&cmu.SYSCLKCTRL, hal.register_value(&cmu.SYSCLKCTRL, .{ .CLKSEL = .FSRCO }));
    Bus.dsb();
    Bus.isb();
}

pub fn select_fsrco() void {
    Bus.modify(&cmu.SYSCLKCTRL, .{ .CLKSEL = .FSRCO });
    Bus.dsb();
    Bus.isb();
}

fn start_hfxo() void {
    const hfxo = p.HFXO0;
    hfxo.LOCK.write(.{ .LOCKKEY = .UNLOCK });
    read_hfxo_limits();
    hal.write_alias_bits(&hfxo.CTRL, .set, &.{"DISONDEMAND"});
    hal.write_alias_bits(&hfxo.CTRL, .clear, &.{"FORCEEN"});
    wait_bits_or_panic(&hfxo.STATUS, &.{ "SYNCBUSY", "ENS" }, false, deadline(hfxo_limit_us, 22), "HFXO disable timed out");
    const token: *const volatile u16 = @ptrFromInt(0x0fe00100);
    const device: ?u8 = if (p.DEVINFO.MODULEINFO.read().HFXOCALVAL == .VALID)
        @backingInt(p.DEVINFO.MODXOCAL.read().HFXOCTUNEXIANA)
    else
        null;
    const trim = tuning.hfxo(device, token.*, hal.board_options.hfxo_tuning);
    var xtal = hfxo.XTALCTRL.read();
    xtal.CTUNEXIANA = @fromBackingInt(@intCast(trim.xi));
    xtal.CTUNEXOANA = @fromBackingInt(@intCast(trim.xo));
    hfxo.XTALCTRL.write(xtal);
    const target = deadline(hfxo_limit_us, 22);
    hal.write_alias_bits(&hfxo.CTRL, .set, &.{"FORCEEN"});
    wait_bits_or_panic(&hfxo.STATUS, &.{ "RDY", "COREBIASOPTRDY" }, true, target, "HFXO start timed out");
    hfxo_cycles = cycles() -% target.start;
    hal.write_alias_bits(&hfxo.CTRL, .clear, &.{"DISONDEMAND"});
}

fn start_dpll(comptime ratio: plan.Dpll) void {
    const dpll = p.DPLL0;
    dpll.LOCK.write(.{ .LOCKKEY = .UNLOCK });
    stop_dpll();
    const index = selected.hfrco_cal_index.?;
    // RM §9.3.3.3 requires the factory CAL word for the selected band.
    const factory = &p.DEVINFO.HFRCODPLLCAL[index].HFRCODPLLCAL;
    wait_bits_or_panic(&p.HFRCO0.STATUS, &.{ "FREQBSY", "SYNCBUSY" }, false, deadline(20, 22), "HFRCO tuning busy");
    // Preserve the factory word other than the two unnamed bits 7 and 14.
    p.HFRCO0.CAL.write_raw(factory.raw & 0xffff_bf7f);
    wait_bits_or_panic(&p.HFRCO0.STATUS, &.{ "FREQBSY", "SYNCBUSY" }, false, deadline(20, 22), "HFRCO tuning timed out");
    cmu.DPLLREFCLKCTRL.write(.{ .CLKSEL = .HFXO });
    dpll.CFG1.write(.{ .N = @fromBackingInt(ratio.n), .M = @fromBackingInt(ratio.m) });
    dpll.CFG.write(hal.register_value(&dpll.CFG, .{
        .MODE = .PLL,
        .EDGESEL = 1, // Falling edge.
        .AUTORECOVER = 1,
    }));
    lock_dpll();
}

inline fn stop_dpll() void {
    const clock: SleepClock = .{};
    clock.disable_dpll();
    clock.wait_dpll_disabled();
}

inline fn lock_dpll() void {
    const dpll = p.DPLL0;
    Bus.alias_bits(&dpll.IF, .clear, &.{ "LOCK", "LOCKFAILLOW", "LOCKFAILHIGH" });
    const target = deadline(dpll_limit_us, 22);
    Bus.write(&dpll.EN, hal.register_value(&dpll.EN, .{ .EN = 1 }));
    for (0..target.budget) |_| {
        const flags = Bus.read_raw(&dpll.IF);
        if (flags & hal.field_mask(&dpll.IF, &.{ "LOCKFAILLOW", "LOCKFAILHIGH" }) != 0) @panic("DPLL lock failed");
        if (flags & hal.field_mask(&dpll.IF, &.{"LOCK"}) != 0) {
            dpll_cycles = cycles() -% target.start;
            return;
        }
        if (target.expired()) break;
    }
    @panic("DPLL lock timed out");
}

fn group_mux(comptime source: plan.Source) @TypeOf(.enum_literal) {
    return switch (source) {
        .dpll => .HFRCODPLL,
        .hfxo => .HFXO,
        .fsrco => .FSRCO,
    };
}

const needs_hfxo = selected.dpll != null or selected.config.sysclk == .hfxo or
    selected.config.em01a == .hfxo or selected.config.em01c == .hfxo;

pub fn init_high_frequency() void {
    if (needs_hfxo) start_hfxo();

    var sysclk = hal.register_value(&cmu.SYSCLKCTRL, .{
        .CLKSEL = .FSRCO,
        .PCLKPRESC = if (selected.config.pclk_div == .div2) .DIV2 else .DIV1,
        .RHCLKPRESC = if (selected.config.rhclk_div == .div2) .DIV2 else .DIV1,
    });
    p.MSC.READCTRL.write(.{ .MODE = @fromBackingInt(selected.flash_wait_states) });
    cmu.SYSCLKCTRL.write(sysclk);
    if (selected.dpll) |ratio| {
        cmu.EM01GRPACLKCTRL.write(.{ .CLKSEL = .FSRCO });
        cmu.EM01GRPCCLKCTRL.write(.{ .CLKSEL = .FSRCO });
        start_dpll(ratio);
    }

    restore_muxes(&sysclk);
}

inline fn restore_muxes(sysclk: *@TypeOf(Bus.read(&cmu.SYSCLKCTRL))) void {
    Bus.write(&cmu.EM01GRPACLKCTRL, .{ .CLKSEL = group_mux(selected.config.em01a) });
    Bus.write(&cmu.EM01GRPCCLKCTRL, .{ .CLKSEL = group_mux(selected.config.em01c) });
    sysclk.CLKSEL = switch (selected.config.sysclk) {
        .fsrco => .FSRCO,
        .dpll => .HFRCODPLL,
        .hfxo => .HFXO,
    };
    Bus.write(&cmu.SYSCLKCTRL, sysclk.*);
    Bus.dsb();
    Bus.isb();

    if (needs_hfxo)
        Bus.alias_bits(&p.HFXO0.CTRL, .clear, &.{"FORCEEN"});
}

/// Enter with the time base stopped and interrupts masked.
pub fn suspend_high_frequency() void {
    power_sequence.suspend_high_frequency(SleepClock{}, selected.dpll != null);
}

/// Resume using the retained oscillator calibration and DPLL ratio.
pub fn resume_high_frequency() void {
    power_sequence.resume_high_frequency(SleepClock{}, needs_hfxo, selected.dpll != null);
}

const SleepClock = struct {
    pub inline fn switch_to_fsrco(_: SleepClock) void {
        select_fsrco();
        Bus.write(&cmu.EM01GRPACLKCTRL, .{ .CLKSEL = .FSRCO });
        Bus.write(&cmu.EM01GRPCCLKCTRL, .{ .CLKSEL = .FSRCO });
    }

    pub inline fn disable_dpll(_: SleepClock) void {
        Bus.write(&p.DPLL0.EN, hal.register_value(&p.DPLL0.EN, .{ .EN = .DEFAULT }));
    }

    pub inline fn wait_dpll_disabled(_: SleepClock) void {
        // RM §9.4.3 and §8.3.8 require DPLL off before the reference changes.
        const stopped = deadline(dpll_limit_us, 22);
        wait_bits_or_panic(&p.DPLL0.EN, &.{"DISABLING"}, false, stopped, "DPLL disable timed out");
        wait_bits_or_panic(&p.DPLL0.STATUS, &.{"ENS"}, false, stopped, "DPLL still enabled");
    }

    pub inline fn disconnect_reference(_: SleepClock) void {
        Bus.write(&cmu.DPLLREFCLKCTRL, .{ .CLKSEL = .DISABLED });
    }

    pub inline fn wake_hfxo(_: SleepClock) void {
        Bus.alias_bits(&p.HFXO0.CTRL, .set, &.{"FORCEEN"});
        const limit = deadline(hfxo_wake_limit_us, 22);
        wait_bits_or_panic(&p.HFXO0.STATUS, &.{"RDY"}, true, limit, "HFXO resume timed out");
        hfxo_cycles = cycles() -% limit.start;
    }

    pub inline fn connect_reference(_: SleepClock) void {
        Bus.write(&cmu.DPLLREFCLKCTRL, .{ .CLKSEL = .HFXO });
    }

    pub inline fn wake_dpll(_: SleepClock) void {
        lock_dpll();
    }

    pub inline fn restore_selected_muxes(_: SleepClock) void {
        restore_sleep_muxes();
    }
};

fn restore_sleep_muxes() void {
    var sysclk = Bus.read(&cmu.SYSCLKCTRL);
    restore_muxes(&sysclk);
}

pub fn low_frequency_ready() bool {
    return Bus.read_raw(&p.LFXO.STATUS) & hal.field_mask(&p.LFXO.STATUS, &.{"RDY"}) != 0;
}

pub fn init_low_frequency() void {
    const lf = hal.options.low_frequency orelse hal.board_options.low_frequency;
    const rtc = p.SYSRTC0;
    const lfxo = p.LFXO;
    const lfrco = p.LFRCO;
    lfrco.LOCK.write(.{ .LOCKKEY = .UNLOCK });
    if (rtc.EN.raw & hal.field_mask(&rtc.EN, &.{ "EN", "DISABLING" }) != 0) {
        // SYSRTC defaults to LFRCO after reset. Keep its request serviceable
        // even if the previous firmware left the oscillator forced off.
        hal.write_alias_bits(&lfrco.CTRL, .clear, &.{"DISONDEMAND"});
        rtc.LOCK.write(.{ .LOCKKEY = .UNLOCK });
        rtc.SWRST.write(hal.register_value(&rtc.SWRST, .{ .SWRST = 1 }));
        const reset_limit = deadline(lfrco_sync_us, 78);
        wait_bits_or_panic(&rtc.SWRST, &.{"RESETTING"}, false, reset_limit, "SYSRTC reset timed out");
        wait_bits_or_panic(&rtc.EN, &.{ "EN", "DISABLING" }, false, reset_limit, "SYSRTC still enabled");
    }
    lfxo.LOCK.write(.{ .LOCKKEY = .UNLOCK });
    if (lf == .lfxo) {
        const cal = hal.register_value(&lfxo.CAL, .{
            .GAIN = hal.board_options.lfxo_gain,
            .CAPTUNE = tuning.lfxo_captune(hal.board_options.lfxo_tuning),
        });
        const cfg = hal.register_value(&lfxo.CFG, .{
            .AGC = 1,
            .MODE = .XTAL,
            .TIMEOUT = .CYCLES32K,
        });
        const running = hal.register_value(&lfxo.CTRL, .{ .FORCEEN = 1 });
        // Compare the entire retained configuration, including unnamed bits.
        if (@backingInt(lfxo.STATUS.read().ENS) == 0 or lfxo.CTRL.raw != @as(u32, @bitCast(running)) or
            lfxo.CAL.raw != @as(u32, @bitCast(cal)) or lfxo.CFG.raw != @as(u32, @bitCast(cfg)))
        {
            lfxo.CTRL.write(hal.register_value(&lfxo.CTRL, .{ .DISONDEMAND = 1 }));
            const stopped = deadline(lfxo_limit_us, 78);
            wait_bits_or_panic(&lfxo.STATUS, &.{"ENS"}, false, stopped, "LFXO disable timed out");
            wait_bits_or_panic(&lfxo.SYNCBUSY, &.{"CAL"}, false, stopped, "LFXO calibration still busy");
            lfxo.CFG.write(cfg);
            lfxo.CAL.write(cal);
            lfxo.CTRL.write(running);
        }
    } else if (lf == .lfrco) {
        const running = hal.register_value(&lfrco.CTRL, .{ .FORCEEN = 1 });
        const cfg = hal.register_value(&lfrco.CFG, .{ .HIGHPRECEN = 0 });
        if (lfrco.CTRL.raw != @as(u32, @bitCast(running)) or lfrco.CFG.raw != @as(u32, @bitCast(cfg)) or
            @backingInt(lfrco.STATUS.read().ENS) == 0)
        {
            // Move the live EM4 clock away while changing LFRCO configuration.
            cmu.EM4GRPACLKCTRL.write(.{ .CLKSEL = .ULFRCO });
            lfrco.CTRL.write(hal.register_value(&lfrco.CTRL, .{ .DISONDEMAND = 1 }));
            wait_bits_or_panic(&lfrco.STATUS, &.{"ENS"}, false, deadline(lfrco_sync_us, 78), "LFRCO disable timed out");
            lfrco.CFG.write(cfg);
            lfrco.CTRL.write(running);
        }
    }
    if (lf != .none) {
        const mux = if (lf == .lfxo) .LFXO else .LFRCO;
        cmu.SYSRTC0CLKCTRL.write(.{ .CLKSEL = mux });
        cmu.WDOG0CLKCTRL.write(.{ .CLKSEL = mux });
        cmu.WDOG1CLKCTRL.write(.{ .CLKSEL = mux });
        cmu.EM23GRPACLKCTRL.write(.{ .CLKSEL = mux });
        cmu.EM4GRPACLKCTRL.write(.{ .CLKSEL = mux });
    }
    if (lf != .lfxo) hal.write_alias_bits(&lfxo.CTRL, .clear, &.{"FORCEEN"});
    if (lf != .lfrco) hal.write_alias_bits(&lfrco.CTRL, .clear, &.{"FORCEEN"});
}

pub fn gate_enabled(comptime gate: Gate) bool {
    const fields = comptime gate_fields(gate);
    const register = switch (gate) {
        .eusart0, .eusart1, .msc, .semailbox => &cmu.CLKEN1,
        else => &cmu.CLKEN0,
    };
    return Bus.read_raw(register) & hal.field_mask(register, fields) != 0;
}
