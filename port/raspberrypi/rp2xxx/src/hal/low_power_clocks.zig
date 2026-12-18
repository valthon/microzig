const std = @import("std");
const microzig = @import("microzig");
const chip = @import("compatibility.zig").chip;
const common = @import("clocks/common.zig");
const pll = @import("pll.zig");
const plan = @import("dormant_clock_plan.zig");

const clocks = switch (chip) {
    .RP2040 => @import("clocks/rp2040.zig"),
    .RP2350 => @import("clocks/rp2350.zig"),
};
const Config = clocks.config.Global;
const Generator = clocks.Generator;
const ClockSource = clocks.Source;
const peripherals = microzig.chip.peripherals;
const CLOCKS = peripherals.CLOCKS;
const XOSC = peripherals.XOSC;
const ROSC = peripherals.ROSC;

pub const Source = plan.Source;
pub const WaitReads = [2]pll.WaitReads;

const BootClockRecord = struct {
    rosc_range: u32,
    freq_a: u32,
    freq_b: u32,
    div: u32,
    wake_en0: u32,
    wake_en1: u32,

    fn capture() BootClockRecord {
        return .{
            .rosc_range = ROSC.CTRL.raw & 0xfff,
            .freq_a = ROSC.FREQA.raw,
            .freq_b = ROSC.FREQB.raw,
            .div = ROSC.DIV.raw,
            .wake_en0 = CLOCKS.WAKE_EN0.raw,
            .wake_en1 = CLOCKS.WAKE_EN1.raw,
        };
    }
};

var boot_clocks: ?BootClockRecord = null;
pub fn capture_boot_clocks() void {
    if (boot_clocks == null) boot_clocks = .capture();
}

pub fn validate_config(comptime config: Config) void {
    const ref = config.ref orelse @compileError("low_power opts.clocks.ref must be set");
    if (config.sys == null) @compileError("low_power opts.clocks.sys must be set");
    inline for (comptime std.meta.tags(Generator)) |generator| {
        const field = @tagName(generator);
        if (comptime @field(config, field)) |cfg| {
            const source = comptime cfg.input.source;
            if (source == .src_gpin0 or source == .src_gpin1)
                @compileError("low_power opts.clocks." ++ field ++ " cannot use GPIN");
            if (cfg.input.freq != config.get_frequency(source))
                @compileError("low_power opts.clocks." ++ field ++ ".input.freq must match its configured source");
        }
    }
    if (ref.input.source != .src_xosc or ref.integer_divisor != 1)
        @compileError("low_power opts.clocks.ref must use XOSC with divisor 1");
}

pub fn check(comptime config: Config, comptime dormant: bool) error{UnsupportedConfig}!void {
    const cycles: u9 = common.xosc_freq / 1_000_000;
    if (!common.clock_record.matches(common.config_identity(config), cycles)) return error.UnsupportedConfig;
    const previous = boot_clocks orelse return error.UnsupportedConfig;
    const live = BootClockRecord.capture();
    if (!(plan.ClockReadback{
        .xosc = common.xosc.matches_config(),
        .rosc_range = previous.rosc_range == live.rosc_range,
        .rosc_freq_a = previous.freq_a == live.freq_a,
        .rosc_freq_b = previous.freq_b == live.freq_b,
        .rosc_div = previous.div == live.div,
        .rosc_stable = ROSC.STATUS.read().STABLE != 0,
        .wake_en0 = previous.wake_en0 == live.wake_en0,
        .wake_en1 = previous.wake_en1 == live.wake_en1,
        .resus_off = CLOCKS.CLK_SYS_RESUS_CTRL.read().ENABLE == 0,
    }).matches()) return error.UnsupportedConfig;
    if (chip == .RP2040) {
        const tick = peripherals.WATCHDOG.TICK.read();
        if (!plan.fields_match(plan.TickReadback{ .enabled = tick.ENABLE != 0, .cycles = tick.CYCLES == cycles }))
            return error.UnsupportedConfig;
    } else {
        inline for (.{ "PROC0", "PROC1", "TIMER0", "TIMER1", "WATCHDOG", "RISCV" }) |name| {
            if (!plan.fields_match(plan.TickReadback{
                .enabled = @field(peripherals.TICKS, name ++ "_CTRL").read().ENABLE != 0,
                .cycles = @field(@field(peripherals.TICKS, name ++ "_CYCLES").read(), name ++ "_CYCLES") == cycles,
            })) return error.UnsupportedConfig;
        }
    }
    inline for (comptime std.meta.tags(Generator)) |generator| {
        const cfg = @field(config, @tagName(generator));
        if (comptime cfg != null) {
            if (!plan.matches_if_configured(true, generator.matches(cfg))) return error.UnsupportedConfig;
        }
    }
    try plan.check_plls(pll.PLL, config.pll_sys, config.pll_usb, dormant);
}

pub fn rtc_survives(comptime config: Config, comptime source: Source) bool {
    return chip == .RP2040 and source == .xosc_for_rtc and config.rtc != null;
}

fn set_roots(
    comptime ref_source: ClockSource,
    comptime sys_source: ClockSource,
    comptime sys_hz: u32,
) error{Timeout}!void {
    const divider_one = switch (chip) {
        .RP2040 => 1 << 8,
        .RP2350 => 1 << 16,
    };

    // Switch clk_sys to clk_ref before changing the system AUX mux. Both root
    // muxes must have completed their switches before powering their old sources down.
    Generator.sys.set_source(.clk_ref);
    try Generator.sys.wait_source(0, sys_hz);
    Generator.ref.set_source(ref_source);
    try Generator.ref.wait_source(ref_source.src_for(.ref), sys_hz);
    Generator.ref.set_div(divider_one);

    if (comptime sys_source != .clk_ref) {
        Generator.sys.set_aux_source(sys_source);
        Generator.sys.set_source(sys_source);
        try Generator.sys.wait_source(sys_source.src_for(.sys), sys_hz);
    }
    Generator.sys.set_div(divider_one);
}

fn rtc_from_xosc(comptime config: Config, comptime sys_hz: u32) void {
    const rtc = config.rtc orelse @compileError(".xosc_for_rtc needs clk_rtc in the clock configuration");
    // Compute the exact ratio without truncating the configured RTC frequency.
    const numerator: u64 = @as(u64, common.xosc_freq) * rtc.integer_divisor * 256;
    comptime {
        if (numerator % rtc.input.freq != 0)
            @compileError("XOSC cannot reproduce the configured clk_rtc frequency at 1/256 divider resolution");
        if (numerator / rtc.input.freq < 256 or numerator / rtc.input.freq > std.math.maxInt(u32))
            @compileError("The configured clk_rtc frequency is outside the XOSC divider range");
    }
    if (comptime rtc.input.source == .src_xosc) return;

    // RP2040 §2.15.3.2: disable the old generator before switching AUXSRC.
    const div: u32 = @intCast(numerator / rtc.input.freq);
    Generator.rtc.disable();
    common.busy_wait_at_least(sys_hz / rtc.frequency() + 1);
    Generator.rtc.set_aux_source(.src_xosc);
    CLOCKS.CLK_RTC_DIV.write(.{ .FRAC = @truncate(div), .INT = @intCast(div >> 8) });
    Generator.rtc.enable();
}

pub fn prepare(comptime config: Config, comptime source: Source) error{Timeout}!void {
    const max_running_sys_hz = comptime root_read_rate(config);
    switch (source) {
        .xosc => try set_roots(.src_xosc, .clk_ref, max_running_sys_hz),
        .rosc, .xosc_for_rtc => try set_roots(.src_rosc, .clk_ref, max_running_sys_hz),
        .lposc => try set_roots(.src_lposc, .src_rosc, max_running_sys_hz),
    }

    // Remove auxiliary clock consumers before their PLL or oscillator stops.
    if (comptime config.usb != null) Generator.usb.disable();
    if (comptime config.adc != null) Generator.adc.disable();
    if (comptime config.peri != null) Generator.peri.disable();
    if (comptime chip == .RP2350 and config.hstx != null) Generator.hstx.disable();
    if (comptime chip == .RP2040) {
        if (comptime source == .xosc_for_rtc and config.rtc != null) {
            rtc_from_xosc(config, common.max_rosc_hz);
        } else if (comptime config.rtc != null and !rtc_survives(config, source)) {
            Generator.rtc.disable();
        }
    }
    inline for (.{ Generator.gpout0, Generator.gpout1, Generator.gpout2, Generator.gpout3 }) |gpout| {
        const gen = comptime @field(config, @tagName(gpout));
        const kept = comptime if (gen) |cfg| switch (source) {
            .xosc_for_rtc => cfg.input.source == .src_xosc,
            .lposc => cfg.input.source == .src_lposc,
            .xosc, .rosc => if (chip == .RP2350) cfg.input.source == .src_lposc else false,
        } else false;
        if (gen != null and !kept) gpout.disable();
    }

    inline for (comptime plan.stop(source)) |step| {
        switch (step) {
            .plls => {
                if (comptime config.pll_sys != null) pll.PLL.sys.power_down();
                if (comptime config.pll_usb != null) pll.PLL.usb.power_down();
            },
            .xosc => {
                XOSC.CTRL.modify(.{ .ENABLE = .DISABLE });
                _ = try common.poll_register(&XOSC.STATUS.raw, 1 << 31, 0, common.max_rosc_hz / 1000, 1000);
            },
            .rosc => {
                ROSC.CTRL.modify(.{ .ENABLE = .DISABLE });
                _ = try common.poll_register(&ROSC.STATUS.raw, 1 << 31, 0, common.xosc_freq / 1000, 1000);
            },
        }
    }
}

pub fn enter(comptime _: Config, comptime source: Source) error{Timeout}!void {
    switch (source) {
        .xosc => {
            XOSC.DORMANT.write(.{ .DORMANT = .dormant });
            try common.xosc.wait_stable(common.xosc_freq);
        },
        else => {
            ROSC.DORMANT.write(.{ .DORMANT = .dormant });
            try wait_rosc_stable(common.max_rosc_hz);
        },
    }
}

fn wait_rosc_stable(comptime sys_hz: u32) error{Timeout}!void {
    // RP2040 §2.17.7 and RP2350 §8.3.10 put ROSC startup around 1 µs.
    // Budget 1 ms here.
    _ = try common.poll_register(&ROSC.STATUS.raw, 1 << 31, 1 << 31, sys_hz / 1000, 1000);
}

pub fn restore(comptime config: Config, comptime source: Source) error{Timeout}!void {
    return restore_measured(config, source, null);
}

pub fn restore_measured(comptime config: Config, comptime source: Source, reads: ?*WaitReads) error{Timeout}!void {
    const fallback: ClockSource = if (source == .xosc) .src_xosc else .src_rosc;
    const fallback_hz = if (source == .xosc) common.xosc_freq else common.max_rosc_hz;
    const max_sys_hz = comptime @max(fallback_hz, config.get_frequency(.clk_sys) orelse 0, config.get_frequency(.clk_ref) orelse 0);
    try set_roots(fallback, .clk_ref, max_sys_hz);
    if (comptime plan.restart(source)) |oscillator| {
        switch (oscillator) {
            .xosc => if (!common.xosc.matches_config()) try common.xosc.init_bounded(fallback_hz),
            .rosc => {
                ROSC.CTRL.modify(.{ .ENABLE = .ENABLE });
                try wait_rosc_stable(fallback_hz);
            },
        }
    }

    config.apply_bounded(fallback_hz, reads) catch |err| {
        // Keep both roots on the woken oscillator for retry_restore.
        try set_roots(fallback, .clk_ref, max_sys_hz);
        return err;
    };
}

fn root_read_rate(comptime config: Config) u32 {
    return @max(config.get_frequency(.clk_sys) orelse 0, config.get_frequency(.clk_ref) orelse 0, common.max_rosc_hz, common.xosc_freq);
}

/// Every guarded dormant path keeps the recorded TIMER tick running.
pub fn restore_budget_us(comptime config: Config, aon_switch: bool) u32 {
    const plls: u32 = @as(u32, @intFromBool(config.pll_sys != null)) + @intFromBool(config.pll_usb != null);
    var settle: u32 = 0;
    inline for (comptime std.meta.tags(Generator)) |generator| {
        if (!generator.has_glitchless_mux()) {
            if (@field(config, @tagName(generator))) |cfg| {
                settle +|= common.settle_us(cfg.frequency());
            }
        }
    }
    return (10_000 + 2_000 + common.xosc.stable_us + plls * 2 * pll.wait_budget_ms * 1000 +
        if (aon_switch) @as(u32, 4000) else 0) +| settle;
}
