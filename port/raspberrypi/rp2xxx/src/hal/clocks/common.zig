const std = @import("std");
const assert = std.debug.assert;

const microzig = @import("microzig");
const peripherals = microzig.chip.peripherals;
const CLOCKS = peripherals.CLOCKS;
const XOSC = peripherals.XOSC;
const chip = @import("../compatibility.zig").chip;

// RP2040 §2.17.1 and RP2350 §8.3.1, including the faster A3 boot divider.
pub const max_rosc_hz = if (chip == .RP2040) 12_000_000 else 96_000_000;
// RP2040 §2.15.3 and RP2350 §8.1.3.
pub const max_sys_hz = if (chip == .RP2040) 200_000_000 else 150_000_000;

/// The current HAL requires XOSC configuration with the RP2xxx chip, although this isn't
/// strictly necessary as the system could be driven from an external clock.
/// TODO: Find a way to allow this to be "null" as it's not explicitly required as long
///       as a user isn't using XOSC functionality in their clock setup.
pub const xosc_freq = microzig.board.xosc_freq;

/// Nominal value of built-in relaxation oscillator, very imprecise and prone to drift over time
pub const rosc_freq = 6_500_000;

pub var clock_record: @import("../dormant_clock_plan.zig").ClockRecord = .{};

pub fn config_identity(comptime config: anytype) *const anyopaque {
    return @ptrCast(&struct {
        const value = config;
    }.value);
}

pub fn record_config(comptime config: anytype, comptime sys_hz: u32) void {
    clock_record.finish_apply(.{
        .identity = config_identity(config),
        .rtc_hz = if (chip == .RP2040) config.get_frequency(.clk_rtc) else null,
        .sys_hz = sys_hz,
    });
    if (config.ref != null and config.sys != null) @import("../low_power.zig").clock_applied();
}

pub const xosc = struct {
    const startup_delay_multiplier: comptime_int = if (@hasDecl(microzig.board, "xosc_startup_delay_multiplier"))
        microzig.board.xosc_startup_delay_multiplier
    else
        1;
    const startup_delay_ms = 1;

    const startup_delay_value = xosc_freq * startup_delay_ms / 1000 / 256 * startup_delay_multiplier;
    comptime {
        assert(startup_delay_value < (1 << 13));
    }
    const Range = @FieldType(@TypeOf(XOSC.CTRL).underlying_type, "FREQ_RANGE");
    const range: Range = if (xosc_freq <= 15_000_000)
        .@"1_15MHZ"
    else if (xosc_freq <= 30_000_000)
        .@"10_30MHZ"
    else if (xosc_freq <= 60_000_000)
        .@"25_60MHZ"
    else
        .@"40_100MHZ";

    pub fn init() void {
        init_bounded(max_sys_hz) catch @panic("XOSC startup timed out");
    }

    pub fn init_bounded(comptime sys_hz: u32) error{Timeout}!void {
        XOSC.STARTUP.modify(.{ .DELAY = startup_delay_value, .X4 = 0 });
        XOSC.CTRL.modify(.{ .FREQ_RANGE = range, .ENABLE = .ENABLE });
        try wait_stable(sys_hz);
    }

    pub fn matches_config() bool {
        const status = XOSC.STATUS.read();
        const startup = XOSC.STARTUP.read();
        return status.ENABLED == 1 and status.STABLE == 1 and
            XOSC.CTRL.read().FREQ_RANGE == range and startup.DELAY == startup_delay_value and startup.X4 == 0;
    }

    pub const stable_us: u32 = @intCast((2 * 256 * @as(u64, startup_delay_value) * 1_000_000 + xosc_freq - 1) / xosc_freq);

    pub fn stable_read_limit(comptime sys_hz: u32) u32 {
        // RP2040 §2.16.3 and RP2350 §8.2.4: two startup delays.
        return comptime @intCast((2 * 256 * @as(u64, startup_delay_value) * sys_hz + xosc_freq - 1) / xosc_freq);
    }

    pub fn wait_stable(comptime sys_hz: u32) error{Timeout}!void {
        _ = try poll_register(&XOSC.STATUS.raw, 1 << 31, 1 << 31, stable_read_limit(sys_hz), stable_us);
    }

    pub fn wait_cycles(value: u8) void {
        assert(is_enabled: {
            const status = XOSC.STATUS.read();
            break :is_enabled status.STABLE != 0 and status.ENABLED != 0;
        });

        // RP2040-E7: COUNT cannot be used for a reliable delay. Each loop
        // iteration takes at least one clk_sys cycle.
        const sys_hz = comptime @max(max_sys_hz, microzig.hal.clock_config.get_frequency(.clk_sys) orelse 0);
        const cycles = (@as(u64, value) * sys_hz + xosc_freq - 1) / xosc_freq;
        busy_wait_at_least(@intCast(cycles));
    }
};

/// Keep instruction fetches off XIP for the waits charged to the watchdog.
/// A guarded .xosc transaction uses the recorded TIMER tick.
pub var poll_timer: ?@import("../system_timer.zig").Timer = null;

pub noinline fn poll_register(reg: *const volatile u32, mask: u32, expected: u32, max_reads: u32, us: u32) linksection(".ram_text") error{Timeout}!u32 {
    @setRuntimeSafety(false);
    const Source = struct {
        register: *const volatile u32,
        timer: ?@import("../system_timer.zig").Timer,

        pub fn now(self: @This()) ?u32 {
            return if (self.timer) |timer| timer.read_low() else null;
        }

        pub fn read(self: @This()) u32 {
            return self.register.*;
        }
    };
    return @import("../low_power_plan.zig").poll_until(Source{ .register = reg, .timer = poll_timer }, mask, expected, max_reads, us);
}

/// Defines a clock generator's desired output frequency given an input source +
/// input frequency
pub fn GeneratorConfig(Source: type, IntegerDivisorType: type) type {
    return struct {
        input: struct {
            source: Source,
            freq: u32,
        },
        /// TODO: Currently we don't support non-integer division to avoid any
        ///       headaches with clock jitter.
        integer_divisor: IntegerDivisorType,

        pub fn frequency(cfg: @This()) u32 {
            return cfg.input.freq / cfg.integer_divisor;
        }
    };
}

/// Integer value to write to the glitchless SRC register to select the "AUX_SRC" source
pub const AUX_SRC_SETTING_SRC_REG = 1;

/// Common implementation for clock generator methods, independent of the
/// clock generator/source enum fields which differ between chips.
///
/// Note here that a single type handles all the clock generators, despite each
/// individual generator having *slightly* different settings and configuration
/// options. This is primarily in the interest of reducing code size, and leads
/// to lots of checks and asserts that fortunately all take place at
/// comptime.
pub fn GeneratorImpl(Generator: type, Source: type, IntegerDivisorType: type) type {
    return struct {

        // We can pretend the Generators are a homogeneous array of
        // register clusters for the sake of smaller codegen. Special
        // care needs to be taken when writing these values to account
        // for different bitfield patterns!
        pub const Regs = extern struct {
            ctrl: u32,
            div: u32,
            selected: u32,
        };

        comptime {
            assert(12 == @sizeOf(Regs));
            assert(24 == @sizeOf([2]Regs));
        }

        const generators = @as(*volatile [@typeInfo(Generator).@"enum".field_names.len]Regs, @ptrCast(CLOCKS));

        const CTRL_ENABLE_MASK = @as(u32, 1 << 11);
        const CTRL_SRC_MASK = @as(u32, 0x3);
        const CTRL_AUX_SRC_MASK = @as(u32, 0x1e0);

        pub fn get_regs(generator: Generator) *volatile Regs {
            return &generators[@backingInt(generator)];
        }

        pub fn has_glitchless_mux(generator: Generator) bool {
            return switch (generator) {
                .sys, .ref => true,
                else => false,
            };
        }

        pub fn matches(comptime generator: Generator, comptime cfg: ?GeneratorConfig(Source, IntegerDivisorType)) bool {
            const name = comptime "CLK_" ++ uppercase(@tagName(generator));
            const ctrl = @field(CLOCKS, name ++ "_CTRL").read();
            const expected = cfg orelse {
                if (comptime generator.has_glitchless_mux()) return false;
                return ctrl.ENABLE == 0;
            };

            const check = @import("../dormant_clock_plan.zig");
            var live: check.GeneratorReadback = .{};
            const source = expected.input.source;
            if (comptime generator.has_glitchless_mux()) {
                const src = comptime source.src_for(generator);
                live.source = @backingInt(ctrl.SRC) == src;
                live.selected = selected_source(generator, src);
            } else {
                live.enabled = ctrl.ENABLE != 0;
                live.not_killed = ctrl.KILL == 0;
            }
            if (comptime source.is_aux_src_for(generator))
                live.aux = @backingInt(ctrl.AUXSRC) == comptime source.aux_src_for(generator);
            if (comptime chip != .RP2040 or generator != .peri) {
                const shift = @bitSizeOf(u32) - @bitSizeOf(IntegerDivisorType);
                const expected_div: u32 = @as(u32, expected.integer_divisor) << shift;
                live.divider = generator.get_div() == expected_div;
            }
            return check.fields_match(live);
        }

        fn uppercase(comptime input: []const u8) []const u8 {
            const output = comptime converted: {
                var buf: [input.len]u8 = undefined;
                for (input, 0..) |c, i| buf[i] = std.ascii.toUpper(c);
                break :converted buf;
            };
            return &output;
        }

        pub fn enable(comptime generator: Generator) void {
            switch (generator) {
                .sys, .ref => {
                    @compileError("Can't enable/disable sys or ref clocks");
                },
                else => generator.get_regs().ctrl |= CTRL_ENABLE_MASK,
            }
        }

        // The bitfields for the *_SELECTED registers are actually a mask of which
        // source is selected. While switching sources it may read as 0, and that's
        // what this function is intended for: checking if the new source has
        // switched over yet.
        //
        // Some mention that this is only for the glitchless mux, so if it is non-glitchless then return true
        pub fn selected(comptime generator: Generator) bool {
            comptime assert(generator.has_glitchless_mux());
            return (0 != generator.get_regs().selected);
        }

        fn selected_source(comptime generator: Generator, comptime src: u32) bool {
            const name = comptime "CLK_" ++ uppercase(@tagName(generator)) ++ "_SELECTED";
            return @field(CLOCKS, name).raw == @as(u32, 1) << @intCast(src);
        }

        pub fn wait_source(comptime generator: Generator, comptime src: u32, comptime sys_hz: u32) error{Timeout}!void {
            // RP2040 §2.15.3.2 and RP2350 §8.1.3.2: wait for the glitchless mux.
            const name = comptime "CLK_" ++ uppercase(@tagName(generator)) ++ "_SELECTED";
            const bit = @as(u32, 1) << @intCast(src);
            _ = try poll_register(&@field(CLOCKS, name).raw, 0xffff_ffff, bit, sys_hz / 1000, 1000);
        }

        // Clears out the glitchless mux SRC register to 0, to ensure
        // SRC_AUX is not selected as the SRC.
        pub fn clear_source(generator: Generator) void {
            generator.get_regs().ctrl &= ~CTRL_SRC_MASK;
        }

        pub fn disable(comptime generator: Generator) void {
            switch (generator) {
                .sys, .ref => {
                    @compileError("Can't disable sys or ref clocks");
                },
                else => generator.get_regs().ctrl &= ~@as(u32, CTRL_ENABLE_MASK),
            }
        }

        pub fn set_source(comptime generator: Generator, comptime source: Source) void {
            comptime assert(generator.has_glitchless_mux());
            const gen_regs = generator.get_regs();
            const ctrl_value = gen_regs.ctrl;
            gen_regs.ctrl = (ctrl_value & ~CTRL_SRC_MASK) | (comptime source.src_for(generator));
        }

        pub fn set_aux_source(comptime generator: Generator, comptime source: Source) void {
            const gen_regs = generator.get_regs();
            const ctrl_value = gen_regs.ctrl;
            gen_regs.ctrl = (ctrl_value & ~CTRL_AUX_SRC_MASK) | (comptime source.aux_src_for(generator) << 5);
        }

        /// Configures a clock generator with setting validation.
        ///
        /// clk_sys frequency is required to be known for purposes of waiting for disable/enable
        /// to occur when switching non-glitchless sources.
        pub fn apply(comptime generator: Generator, comptime config: GeneratorConfig(Source, IntegerDivisorType), comptime sys_frequency: u32) void {
            generator.apply_bounded(config, sys_frequency, @max(sys_frequency, max_sys_hz)) catch @panic("clock mux switch timed out");
        }

        pub fn apply_bounded(
            comptime generator: Generator,
            comptime config: GeneratorConfig(Source, IntegerDivisorType),
            comptime sys_frequency: u32,
            comptime mux_sys_limit: u32,
        ) error{Timeout}!void {
            const input = config.input;
            if (generator.matches(config)) return;

            // Annoyingly RP2040 and RP2350 have different integer divisor bit positions, so
            // so do some checking to prevent bad footguns.
            comptime {
                assert(@bitSizeOf(u32) > @bitSizeOf(IntegerDivisorType));
                assert(@bitSizeOf(IntegerDivisorType) % 8 == 0);
            }
            const bitshift_amt = @bitSizeOf(u32) - @bitSizeOf(IntegerDivisorType);

            // TODO: Currently leave all fractional bits 0 to only support integer divisors
            const div: u32 = @as(u32, @intCast(config.integer_divisor)) << bitshift_amt;
            if (div > generator.get_div())
                generator.set_div(div);

            // Different types of switching (glitchless SRC switching vs glitch prone SRC_AUX switching) require different treatment
            const scenario: enum { GlitchlessWithAux, Glitchless, Standard } =
                comptime if (generator.has_glitchless_mux() and input.source.is_aux_src_for(generator)) .GlitchlessWithAux else if (generator.has_glitchless_mux()) .Glitchless else .Standard;

            switch (scenario) {
                .GlitchlessWithAux => {
                    // Ensure glitchless mux is switched away from AUX input
                    generator.clear_source();
                    try generator.wait_source(0, mux_sys_limit);

                    // Change AUX now that it isn't actively used by glitchless mux
                    generator.set_aux_source(input.source);

                    // Switch glitchless MUX to AUX
                    generator.set_source(input.source);
                    try generator.wait_source(input.source.src_for(generator), mux_sys_limit);
                },
                .Glitchless => {
                    // If we're just changing the glitchless MUX to a non "AUX" input,
                    // it's as simple as changing + waiting for it to complete.
                    generator.set_source(input.source);
                    try generator.wait_source(input.source.src_for(generator), mux_sys_limit);
                },
                .Standard => {
                    const name = comptime "CLK_" ++ uppercase(@tagName(generator)) ++ "_CTRL";
                    @import("../dormant_clock_plan.zig").disable_for_aux_switch(&@field(CLOCKS, name));
                    // This CPU delay cycle count is taken directly from the datasheet.
                    // It's ugly, but per the datasheet this is the only way to guarantee
                    // waiting long enough for the clock to be disabled properly.
                    // Switching the AUX on an active clock before it's fully disabled can lead to
                    // undefined behavior since clock glitches would propagate to the peripheral
                    // that is using the clock.
                    const delay_cycles: u32 = sys_frequency / config.frequency() + 1;

                    // From the pico SDK, spin waits for at LEAST delay_cycles amount of
                    // system clocks.
                    // TODO: should use `compatibility.arch` but for some reason it breaks the code.
                    if (poll_timer) |timer| {
                        const duration = comptime settle_us(config.frequency());
                        // Budget at least a millisecond of reads at the highest
                        // possible clk_sys, even for a short settle interval.
                        const read_limit = comptime (@as(u64, mux_sys_limit) * @max(duration, 1000) + 999_999) / 1_000_000;
                        var wait: @import("../low_power_plan.zig").TimerWait = .{
                            .start = timer.read_low(),
                            .duration_us = duration,
                            .reads_left = @intCast(read_limit),
                        };
                        while (true) switch (wait.poll(timer)) {
                            .waiting => {},
                            .elapsed => break,
                            .exhausted => return error.Timeout,
                        };
                    } else {
                        busy_wait_at_least(delay_cycles);
                    }

                    generator.set_aux_source(input.source);
                    generator.enable();
                },
            }

            generator.set_div(div);
        }
    };
}

pub fn calculate_integer_divisor(comptime input_freq: u32, comptime output_freq: u32, IntegerDivisorType: type) IntegerDivisorType {
    // source frequency has to be faster because dividing will always reduce.
    comptime assert(input_freq >= output_freq);

    const fixed_divisor: IntegerDivisorType = @intCast(input_freq / output_freq);
    // We operate under the assumptions elsewhere the output frequency will be EXACTLY the requested value,
    // so error if we can't get the exact requested value.
    comptime if ((input_freq % output_freq) != 0)
        @compileError(std.fmt.comptimePrint("Unable to integer divide input frequency: {d} evenly into requested output frequency: {d}. Closest valid frequency is: {d}", .{ input_freq, output_freq, input_freq / fixed_divisor }));

    return fixed_divisor;
}

pub fn settle_us(hz: u32) u32 {
    return 1 + (1_000_000 + hz - 1) / hz;
}

pub noinline fn busy_wait_at_least(delay_cycles: u32) linksection(".ram_text") void {
    var _cycles = delay_cycles * 3;

    const arch = microzig.hal.compatibility.arch;
    asm volatile (switch (arch) {
            .arm =>
            \\1: subs %[cycles], #3
            \\bcs 1b
            ,
            .riscv =>
            \\1:
            \\addi %[cycles], %[cycles], -2
            \\bgez %[cycles], 1b
            ,
        }
        : [cycles] "+r" (_cycles),
        :
        : switch (arch) {
          .arm => .{ .cpsr = true, .memory = true },
          .riscv => .{ .memory = true },
        });
}
