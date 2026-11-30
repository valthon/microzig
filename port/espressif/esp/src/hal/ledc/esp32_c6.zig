//! ESP32-C6 LEDC: TRM v1.2 §35.3.2–35.3.4.
const shared = @import("shared-registers");
const std = @import("std");
const microzig = @import("microzig");
const LEDC = microzig.chip.peripherals.LEDC;

const is_h2 = @import("../compatibility.zig").chip == .esp32_h2;
const clocks = if (is_h2) @import("../clocks/esp32_h2.zig") else @import("../clocks.zig");
const Precision = if (is_h2) u5 else u4;
const Duty = if (is_h2) u21 else u15;
// ESP-IDF v6.1.1 soc/esp32h2/include/soc/soc_caps.h, SOC_LEDC_TIMER_BIT_WIDTH.
const max_precision = if (is_h2) 20 else 14;
const gpio = @import("../gpio.zig");
const system = @import("../system.zig");

// ESP-IDF v6.1.1 esp_hal_ledc/esp32h2/include/hal/ledc_ll.h and
// soc/esp32h2/include/soc/clk_tree_defs.h (LEDC_USE_PLL_DIV_CLK).
pub const ClockSource = if (is_h2) enum(u2) { xtal_clk = 0, pll_f96m_clk = 2 } else enum(u2) {
    pll_f80m_clk = 1,
    xtal_clk = 3,
};

const ClockChangeResult = if (is_h2) error{Busy}!void else void;
const TimerChangeError = if (is_h2) error{ Busy, InvalidDuty } else error{};
const TimerChangeResult = if (is_h2) TimerChangeError!void else void;

/// Enables the LEDC peripheral and sets the clock source.
pub fn apply(clock_source: ClockSource) ClockChangeResult {
    if (is_h2) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        microzig.chip.peripherals.PCR.LEDC_CONF.modify(.{ .LEDC_CLK_EN = 1, .LEDC_RST_EN = 0 });
    } else {
        system.enable_clocks_and_release_reset(.{ .ledc = true });
    }

    return set_clock_source(clock_source);
}

/// Timers configuration is specific to a clock source. If changed, all active
/// timers must be reconfigured. H2 refuses clock changes while a channel
/// has a pending duty update.
pub fn set_clock_source(clock_source: ClockSource) ClockChangeResult {
    const cs = if (is_h2) microzig.interrupt.enter_critical_section() else {};
    defer if (is_h2) cs.leave();

    if (is_h2) {
        const current = microzig.chip.peripherals.PCR.LEDC_SCLK_CONF.read();
        if (current.LEDC_SCLK_SEL == @backingInt(clock_source) and current.LEDC_SCLK_EN == 1) return;
        try require_quiescence();
    }
    // C6 TRM v1.2 §35.3.2.1: functional source lives in PCR.
    const clock = &microzig.chip.peripherals.PCR.LEDC_SCLK_CONF;
    const fields = .{ .LEDC_SCLK_SEL = @backingInt(clock_source), .LEDC_SCLK_EN = 1 };
    if (is_h2) shared.modify(clock, fields) else shared.guarded_modify(microzig.interrupt, clock, fields);
}

const ClockSourceError = if (is_h2) error{UnsupportedClockSource} else error{};

pub fn get_clock_source() (if (is_h2) ClockSourceError!ClockSource else ClockSource) {
    const selector = microzig.chip.peripherals.PCR.LEDC_SCLK_CONF.read().LEDC_SCLK_SEL;
    // ESP-IDF v6.1.1 esp_hal_ledc/esp32h2/include/hal/ledc_ll.h:
    // selector 1 is RC_FAST and selector 3 is unsupported.
    if (is_h2) return switch (selector) {
        0 => .xtal_clk,
        2 => .pll_f96m_clk,
        else => error.UnsupportedClockSource,
    };
    return @fromBackingInt(selector);
}

pub fn timer(num: u2) Timer {
    return @fromBackingInt(num);
}

pub fn channel(num: if (is_h2) u3 else u2) (if (is_h2) error{InvalidChannel}!Channel else Channel) {
    if (is_h2 and num >= channel_count) return error.InvalidChannel;
    return @fromBackingInt(num);
}

inline fn comptime_fail_or_error(msg: []const u8, fmt_args: anytype, err: anytype) !void {
    if (@inComptime()) {
        @compileError(std.fmt.comptimePrint(msg, fmt_args));
    } else {
        return err;
    }
}

pub const Timer = enum(u2) {
    timer0 = 0,
    timer1 = 1,
    timer2 = 2,
    timer3 = 3,

    pub const Config = struct {
        clock_config: clocks.Config,
        /// The frequency of the timer in Hz.
        frequency: u32,
        /// The number of precision bits for the timer. Takes values from 1 to 14 on C6 or 1 to 20 on H2.
        precision: Precision,

        pub const Error = error{
            InvalidFrequency,
            InvalidPrecision,
        };

        fn resolve(config: Config, clock_source: ClockSource) Error!u18 {
            const src_freq = if (is_h2) switch (clock_source) {
                .pll_f96m_clk => clocks.pll_clk_freq,
                .xtal_clk => clocks.xtal_clk_freq,
            } else switch (clock_source) {
                .pll_f80m_clk => 80_000_000,
                .xtal_clk => clocks.xtal_clk_freq,
            };

            if (config.frequency == 0) try comptime_fail_or_error("frequency must be greater than 0", .{}, error.InvalidFrequency);

            if (config.precision <= 0 or config.precision > max_precision) try comptime_fail_or_error(
                "invalid precision: {} (must be greater than 0 and less than or equal to {})",
                .{ config.precision, max_precision },
                error.InvalidPrecision,
            );

            const divider = (@as(u64, src_freq) << 8) / config.frequency / (@as(u64, 1) << config.precision);
            if (divider < 256) try comptime_fail_or_error("frequency too high: {}", .{config.frequency}, error.InvalidFrequency);
            if (divider > std.math.maxInt(u18)) try comptime_fail_or_error("frequency too low: {}", .{config.frequency}, error.InvalidFrequency);

            return @truncate(divider);
        }
    };

    /// Resolves the timer configuration against the supplied source at comptime.
    /// On H2, returns Busy during a channel update and InvalidDuty
    /// when a bound channel's current duty exceeds the requested range.
    pub fn apply(tim: Timer, comptime config: Config, comptime clock_source: ClockSource) TimerChangeResult {
        const resolved_config = comptime config.resolve(clock_source) catch unreachable;
        const cs = if (is_h2) microzig.interrupt.enter_critical_section() else {};
        defer if (is_h2) cs.leave();

        if (is_h2) try tim.check_bound_channels(config.precision);
        apply_internal(tim, config, resolved_config);
    }

    /// Resolves the timer configuration using the current peripheral clock.
    /// On H2, enforces the same bound-channel checks as apply.
    pub fn apply_runtime(tim: Timer, config: Config) (Config.Error || ClockSourceError || TimerChangeError)!void {
        const cs = if (is_h2) microzig.interrupt.enter_critical_section() else {};
        defer if (is_h2) cs.leave();

        const clock_source = if (is_h2) try get_clock_source() else get_clock_source();
        const resolved_config = try config.resolve(clock_source);
        if (is_h2) try tim.check_bound_channels(config.precision);
        apply_internal(tim, config, resolved_config);
    }

    fn check_bound_channels(tim: Timer, precision: Precision) TimerChangeError!void {
        // H2 TRM v1.2 §35.3.3: a staged TIMER_SEL takes effect at the next
        // overflow. A pending rebind can still drive its previous timer.
        try require_quiescence();
        const limit: u32 = @as(u32, @intCast(maximum_duty(precision))) << 4;
        for (std.enums.values(Channel)) |chan| {
            const regs = ChannelOps.get_regs(chan);
            // The H2 channel's programmed timer and live duty come from
            // CHn_CONF0 and CHn_DUTY_R (H2 TRM v1.2 §35.5).
            if (regs.conf0.read().TIMER_SEL_CH != @backingInt(tim) or !ChannelOps.has_update(chan))
                continue;
            if (regs.duty_r.read().DUTY_CH_R > limit) return error.InvalidDuty;
        }
    }

    fn apply_internal(tim: Timer, config: Config, divider: u18) void {
        const regs = tim.get_regs();

        regs.conf.modify(.{
            .TIMER_DUTY_RES = config.precision,
            .CLK_DIV_TIMER = divider,
            .TIMER_PAUSE = 0,
            .TIMER_RST = 0,
            .TICK_SEL_TIMER = 0,
        });

        regs.conf.modify(.{
            .TIMER_PARA_UP = 1,
        });
    }

    inline fn get_regs(tim: Timer) *volatile extern struct {
        conf: @TypeOf(LEDC.TIMER0_CONF),
        value: @TypeOf(LEDC.TIMER0_VALUE),
    } {
        return switch (tim) {
            .timer0 => @ptrCast(@alignCast(&LEDC.TIMER0_CONF)),
            .timer1 => @ptrCast(@alignCast(&LEDC.TIMER1_CONF)),
            .timer2 => @ptrCast(@alignCast(&LEDC.TIMER2_CONF)),
            .timer3 => @ptrCast(@alignCast(&LEDC.TIMER3_CONF)),
        };
    }
};

// ESP-IDF v6.1.1 soc/esp32h2/include/soc/soc_caps.h, SOC_LEDC_CHANNEL_NUM.
const channel_count = if (is_h2) 6 else 4;
pub const Channel = if (is_h2) enum(u3) {
    channel0,
    channel1,
    channel2,
    channel3,
    channel4,
    channel5,

    pub const Config = ChannelOps.Config;
    pub const DutyFadeOptions = ChannelOps.DutyFadeOptions;
    pub const apply = ChannelOps.apply;
    pub const connect_pin = ChannelOps.connect_pin;
    pub const set_duty = ChannelOps.set_duty;
    pub const fade_duty_blocking = ChannelOps.fade_duty_blocking;
    pub const start_duty_fade = ChannelOps.start_duty_fade;
    pub const is_duty_fade_done = ChannelOps.is_duty_fade_done;
} else enum(u2) {
    channel0,
    channel1,
    channel2,
    channel3,

    pub const Config = ChannelOps.Config;
    pub const DutyFadeOptions = ChannelOps.DutyFadeOptions;
    pub const apply = ChannelOps.apply;
    pub const connect_pin = ChannelOps.connect_pin;
    pub const set_duty = ChannelOps.set_duty;
    pub const fade_duty_blocking = ChannelOps.fade_duty_blocking;
    pub const start_duty_fade = ChannelOps.start_duty_fade;
    pub const is_duty_fade_done = ChannelOps.is_duty_fade_done;
};

const DutyError = error{ InvalidDuty, TimerNotConfigured };
const ApplyError = error{Busy} || DutyError;
const StartError = ApplyError || error{ NotConfigured, InvalidIncrement };
const StartResult = if (is_h2) StartError!void else void;
const ApplyResult = if (is_h2) ApplyError!void else void;
const FadeResult = (error{Timeout} || if (is_h2) StartError else error{})!void;

// H2 channel reservations cover the gamma writes until hardware owns the
// update. Access the set only with interrupts masked.
var submitting: std.EnumSet(Channel) = .empty;

fn require_quiescence() error{Busy}!void {
    if (submitting.count() != 0) return error.Busy;
    for (std.enums.values(Channel)) |chan| {
        if (ChannelOps.has_update(chan) and !ChannelOps.fade_done(chan)) return error.Busy;
    }
}

fn maximum_duty(precision: Precision) i32 {
    var maximum = @as(i32, 1) << precision;
    if (precision == max_precision) {
        // ESP-IDF v6.1.1 docs/en/api-reference/peripherals/ledc.rst:
        // 100% duty at 20 bits overflows before H2 wafer revision v1.2.
        const rev = @import("../efuse_h2.zig").revision();
        if (rev.major == 0 or (rev.major == 1 and rev.minor < 2)) maximum -= 1;
    }
    return maximum;
}

const ChannelOps = struct {
    pub const Config = struct {
        timer: Timer,
        initial_duty: Duty = 0,
    };

    /// On H2, the caller owns the channel and its raw completion flag from
    /// first apply through completion. Run apply before setting duty or fading.
    /// Reconfiguration returns Busy until the previous update completes.
    pub fn apply(chan: Channel, config: Config) ApplyResult {
        if (is_h2) {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (submitting.contains(chan) or (has_update(chan) and !fade_done(chan))) return error.Busy;
            try validate_duty(config.timer, config.initial_duty, fixed_duty);
            submitting.insert(chan);
        }
        defer if (is_h2) release_submission(chan);

        const regs = get_regs(chan);
        regs.hpoint.write(.{ .HPOINT_CH = 0 });
        regs.conf0.modify(.{
            .TIMER_SEL_CH = @backingInt(config.timer),
            .SIG_OUT_EN_CH = 1,
        });

        program_fade(chan, config.initial_duty, fixed_duty);
    }

    /// Connects the channel to the provided pin.
    pub fn connect_pin(chan: Channel, pin: gpio.Pin) void {
        pin.connect_peripheral_to_output(.{
            // ESP-IDF v6.1.1 soc/esp32h2/include/soc/gpio_sig_map.h, LEDC_LS_SIG_OUTn_IDX.
            .signal = if (is_h2) @fromBackingInt(@backingInt(chan)) else switch (chan) {
                .channel0 => .ledc_ls_sig0,
                .channel1 => .ledc_ls_sig1,
                .channel2 => .ledc_ls_sig2,
                .channel3 => .ledc_ls_sig3,
            },
        });
    }

    // A fixed duty still needs DUTY_START and PARA_UP to latch a zero-scale
    // range (H2 TRM v1.2 §§35.3.3, 35.3.4.1, C6 TRM v1.2 §35.5).
    const fixed_duty: DutyFadeOptions = .{ .increment = 0, .cycle = 1, .duration = 1 };

    /// Sets a constant duty cycle. On H2 the update owns the channel until done.
    pub fn set_duty(chan: Channel, duty: Duty) StartResult {
        return start_duty_fade(chan, duty, fixed_duty);
    }

    /// Starts a fade duty and waits for it to complete.
    pub fn fade_duty_blocking(chan: Channel, starting_duty: Duty, options: DutyFadeOptions, timeout_us: u64) FadeResult {
        if (is_h2) try start_duty_fade(chan, starting_duty, options) else start_duty_fade(chan, starting_duty, options);
        const time = @import("../time.zig");
        const start = time.get_time_since_boot().to_us();
        while (!is_duty_fade_done(chan)) {
            if (time.get_time_since_boot().to_us() - start >= timeout_us) return error.Timeout;
        }
    }

    /// Starts a duty cycle fade. On H2, Busy leaves the pending operation
    /// intact. After a timeout, poll for completion before retrying.
    pub fn start_duty_fade(chan: Channel, starting_duty: Duty, options: DutyFadeOptions) StartResult {
        if (is_h2) {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (submitting.contains(chan)) return error.Busy;
            if (!has_update(chan)) return error.NotConfigured;
            if (!fade_done(chan)) return error.Busy;
            // H2 TRM v1.2 §35.5, CHn_GAMMA_WR: the scale holds 10 bits.
            if (@abs(options.increment) > std.math.maxInt(u10)) return error.InvalidIncrement;
            const timer_sel: Timer = @fromBackingInt(get_regs(chan).conf0.read().TIMER_SEL_CH);
            try validate_duty(timer_sel, starting_duty, options);
            submitting.insert(chan);
        }
        defer if (is_h2) release_submission(chan);
        program_fade(chan, starting_duty, options);
    }

    fn release_submission(chan: Channel) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        submitting.remove(chan);
    }

    fn validate_duty(timer_sel: Timer, start: Duty, options: DutyFadeOptions) DutyError!void {
        const precision = timer_sel.get_regs().conf.read().TIMER_DUTY_RES;
        if (precision == 0 or precision > max_precision) return error.TimerNotConfigured;

        const maximum = maximum_duty(precision);
        const end = @as(i32, start) + @as(i32, options.increment) * options.duration;
        if (start > maximum or end < 0 or end > maximum) return error.InvalidDuty;
    }

    fn has_update(chan: Channel) bool {
        // H2 TRM v1.2 §35.5 and ESP-IDF v6.1.1
        // soc/esp32h2/register/soc/ledc_reg.h: the R/W gamma range count
        // starts at zero and is outside the PARA_UP shadow fields. We
        // program one range on first apply and leave it set. DUTY_START
        // self-clears, so it cannot mark an update waiting for DONE.
        return gamma_conf(chan).read().CH_GAMMA_ENTRY_NUM != 0;
    }

    fn program_fade(chan: Channel, starting_duty: Duty, options: DutyFadeOptions) void {
        const regs = get_regs(chan);
        regs.duty.write(.{ .DUTY_CH = @as(@Int(.unsigned, @bitSizeOf(Duty) + 4), starting_duty) << 4 });

        switch (chan) {
            inline else => |ch| {
                const field = std.fmt.comptimePrint("DUTY_CHNG_END_CH{d}_INT_CLR", .{@backingInt(ch)});
                var clear: @TypeOf(LEDC.INT_CLR.read()) = @bitCast(@as(u32, 0));
                @field(clear, field) = 1;
                LEDC.INT_CLR.write(clear);
            },
        }

        // C6 TRM v1.2 §35.3.4.1: program one gamma range, then latch it.
        const gamma = gamma_regs(chan);
        // Match ESP-IDF v6.1.1 esp_hal_ledc/esp32h2/include/hal/ledc_ll.h
        // ledc_ll_set_fade_param_range's synchronization
        // workaround between the APB and LEDC clock domains.
        gamma.wr_addr.write(.{ .CH_GAMMA_WR_ADDR = 0 });
        microzig.hal.rom.delay_us(5);
        gamma.wr.write(.{
            .CH_GAMMA_DUTY_INC = @intFromBool(options.increment >= 0),
            .CH_GAMMA_DUTY_NUM = options.duration,
            .CH_GAMMA_DUTY_CYCLE = options.cycle,
            .CH_GAMMA_SCALE = @truncate(@abs(options.increment)),
        });
        gamma.wr_addr.write(.{ .CH_GAMMA_WR_ADDR = 0 });
        microzig.hal.rom.delay_us(5);
        gamma_conf(chan).write(.{ .CH_GAMMA_ENTRY_NUM = 1 });
        regs.conf1.write(.{ .DUTY_START_CH = 1 });

        regs.conf0.modify(.{ .PARA_UP_CH = 1 });
    }

    /// Returns true if the previous duty cycle fade is complete.
    pub fn is_duty_fade_done(chan: Channel) bool {
        if (is_h2) {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            return !submitting.contains(chan) and fade_done(chan);
        }
        return fade_done(chan);
    }

    fn fade_done(chan: Channel) bool {
        const raw = LEDC.INT_RAW.read();
        return switch (chan) {
            inline else => |ch| @field(raw, std.fmt.comptimePrint("DUTY_CHNG_END_CH{d}_INT_RAW", .{@backingInt(ch)})) == 1,
        };
    }

    pub const DutyFadeOptions = struct {
        increment: i11,
        // Every `cycle` ticks the duty cycle is incremented by `increment`.
        cycle: u10,
        // The fade lasts for `duration` ticks.
        duration: u10,
    };

    fn gamma_regs(chan: Channel) *volatile extern struct {
        wr: @TypeOf(LEDC.CH0_GAMMA_WR),
        wr_addr: @TypeOf(LEDC.CH0_GAMMA_WR_ADDR),
        rd_addr: @TypeOf(LEDC.CH0_GAMMA_RD_ADDR),
        rd_data: @TypeOf(LEDC.CH0_GAMMA_RD_DATA),
    } {
        return switch (chan) {
            inline else => |ch| @ptrCast(&@field(LEDC, std.fmt.comptimePrint("CH{d}_GAMMA_WR", .{@backingInt(ch)}))),
        };
    }

    fn gamma_conf(chan: Channel) *volatile @TypeOf(LEDC.CH0_GAMMA_CONF) {
        return switch (chan) {
            inline else => |ch| @ptrCast(&@field(LEDC, std.fmt.comptimePrint("CH{d}_GAMMA_CONF", .{@backingInt(ch)}))),
        };
    }

    inline fn get_regs(chan: Channel) *volatile extern struct {
        conf0: @TypeOf(LEDC.CH0_CONF0),
        hpoint: @TypeOf(LEDC.CH0_HPOINT),
        duty: @TypeOf(LEDC.CH0_DUTY),
        conf1: @TypeOf(LEDC.CH0_CONF1),
        duty_r: @TypeOf(LEDC.CH0_DUTY_R),
    } {
        return switch (chan) {
            inline else => |ch| @ptrCast(&@field(LEDC, std.fmt.comptimePrint("CH{d}_CONF0", .{@backingInt(ch)}))),
        };
    }
};
