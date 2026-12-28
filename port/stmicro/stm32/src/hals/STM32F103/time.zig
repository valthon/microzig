//High-level API for timekeeping

const std = @import("std");
const microzig = @import("microzig");
const rcc = @import("rcc.zig");
const bkp = @import("backup.zig");
const rtc = @import("rtc.zig");
const timer = @import("../common/timer_v1.zig");
const time = microzig.drivers.time;

//timer ctx
var tim_ctx: ?timer.GP_Timer = null;
var tick_rate: TickRate = .init(1_000_000);
var period: u32 = 0;
var get_time: ?*const fn () time.Absolute = null;
var deinit_fn: ?*const fn () void = null;
/// Keeps a sleep that starts at the end of a tick from ending early.
var extra_us: u32 = 0;

/// One tick, and a microsecond more if it is not a whole number of them. `ticks` ticks take `us`.
fn tick_margin_us(us: u32, ticks: u32) u32 {
    return us / ticks + if (us % ticks == 0) @as(u32, 0) else 2;
}

/// The timer divides its clock by a whole number, so a tick is a microsecond only if the clock is
/// a whole number of MHz. Otherwise a tick is shorter, or one clock period if that is below 1 MHz.
const TickRate = struct {
    clock_hz: u32,
    divider: u32,

    fn init(clock_hz: u32) TickRate {
        return .{ .clock_hz = clock_hz, .divider = @max(1, clock_hz / 1_000_000) };
    }

    /// The time of `clock_hz` ticks.
    fn scale_us(rate: TickRate) u32 {
        return rate.divider * 1_000_000;
    }

    fn to_us(rate: TickRate, ticks: u64) u64 {
        const scale = rate.scale_us();
        if (scale == rate.clock_hz) return ticks;
        // Quotient and remainder apart, so that the product stays inside a u64.
        return ticks / rate.clock_hz * scale + ticks % rate.clock_hz * scale / rate.clock_hz;
    }
};

pub fn deinit() void {
    const callback = deinit_fn orelse return;
    callback();
}

///Starts time counting using RTC.
///NOTE: it is necessary to configure the RTC clock source before starting
///NOTE: not recommended for applications that require microsecond precision
///NOTE: initialize once per backup domain reset
pub fn init_rtc() void {
    //Enable Backup domain clocks
    rcc.enable_clock(.PWR);
    rcc.enable_clock(.BKP);

    //disable Write protection to write into RTC register
    bkp.set_data_protection(false);
    rtc.enable(true);

    rtc.apply(.{
        .counter_start_value = 0,
        .prescaler = @intCast(rcc.get_clock(.RTC) - 1),
    });
    // HSE/128 is a special case that requires DBP always disabled
    if (microzig.chip.peripherals.RCC.BDCR.read().RTCSEL != .HSE) {
        bkp.set_data_protection(true);
        rcc.disable_clock(.PWR);
        rcc.disable_clock(.BKP);
    }
    extra_us = tick_margin_us(1_000_000, rcc.get_clock(.RTC));
    get_time = rtc_get_time_since_boot;
    deinit_fn = deinit_rtc;
}
///timekeeping with timers based on the STM32_Driver from Rust Embassy:
///https://github.com/embassy-rs/embassy/blob/539837a7485381f83ef078595a4e248a0ea11436/embassy-stm32/src/time_driver.rs#L176
///NOTE: deinit does not disable the peripheral clock
pub fn init_timer(comptime tim: timer.Instances) void {
    //comptime checks
    comptime {
        const tim_n = @tagName(tim);
        const tim_id = tim_n[3] - '0';
        if (tim_id > 5) @compileError("Only timer 2-5 are supported for now");
    }
    const tim_id = @field(rcc.Peripherals, @tagName(tim));
    const rate: TickRate = .init(rcc.get_clock(tim_id));
    rcc.enable_clock(tim_id);

    const gptim = timer.GP_Timer.init(tim);
    //configure the timer with interrupt on overflow
    gptim.timer_general_config(.{
        .prescaler = @intCast(rate.divider - 1),
        .enable_update_interrupt = true,
        .counter_mode = .up,
    });
    //configure channel CC1 with interrupt on compare
    gptim.configure_ccr(0, .{
        .ch_mode = .{ .compare = .{ .mode = .ActiveOnMatch } },
        .channel_interrupt_enable = true,
    });

    gptim.load_ccr(0, 0x8000);
    gptim.software_update();

    //clear any pending interrupt before starting
    gptim.clear_interrupts();

    microzig.interrupt.enable_interrupts();
    microzig.interrupt.enable(@field(microzig.cpu.Interrupt, @tagName(tim)));
    gptim.start();

    tim_ctx = gptim;
    tick_rate = rate;
    extra_us = tick_margin_us(rate.scale_us(), rate.clock_hz);
    get_time = timer_get_time_since_boot;
    deinit_fn = deinit_timer;
}

fn deinit_rtc() void {
    rcc.enable_clock(.PWR);
    rcc.enable_clock(.BKP);

    //disable Write protection to write into RTC register
    bkp.set_data_protection(false);
    rtc.enable(false);

    rcc.disable_clock(.PWR);
    rcc.disable_clock(.BKP);

    deinit_fn = null;
    get_time = null;
}

fn rtc_get_time_since_boot() time.Absolute {
    const rtc_freq: u64 = rcc.get_clock(.RTC);
    var sec: u64 = rtc.read_counter();
    var sec_frac: u64 = rtc.read_frac();
    const sec2: u64 = rtc.read_counter();

    //check for roll over
    if (sec != sec2) {
        @branchHint(.unlikely); // a very rare case due to the high speed of APB1 compared to the RTC
        sec = sec2;
        sec_frac = rtc.read_frac();
    }

    const frac = rtc_freq - sec_frac;
    const us: u64 = (sec * 1_000_000) + (frac * 1_000_000) / rtc_freq;
    return @fromBackingInt(us);
}

fn deinit_timer() void {
    get_time = null;
    deinit_fn = null;
    const tim = tim_ctx orelse return;
    tim.stop();
    tim.clear_interrupts();
    tim.clear_configs();
    tim_ctx = null;
    period = 0;
}

fn timer_get_time_since_boot() time.Absolute {
    const tim = tim_ctx orelse return @fromBackingInt(0);
    const p = microzig.cpu.atomic.load(u32, &period, .acquire);
    const counter = tim.get_counter();
    const ticks = (@as(u64, p) << 15) + @as(u64, counter ^ ((p & 1) << 15));
    return .from_us(tick_rate.to_us(ticks));
}

pub fn TIM_handler() callconv(.c) void {
    const gptim = tim_ctx orelse return;
    const event = gptim.get_interrupt_flags();
    if (event.update or event.channel1) {
        _ = microzig.cpu.atomic.add(u32, &period, 1);
    }
    gptim.clear_interrupts();
}

pub fn get_time_since_boot() time.Absolute {
    const callback = get_time orelse return @fromBackingInt(0);
    return callback();
}

pub fn sleep_ms(time_ms: u32) void {
    sleep_us(time.Duration.from_ms(time_ms).to_us());
}

/// Sleeps for at least `time_us` microseconds.
pub fn sleep_us(time_us: u64) void {
    if (time_us == 0) return;
    // One tick more, because the sleep may start at the end of a tick.
    const end_time = time.make_timeout_us(get_time_since_boot(), time_us +| extra_us);
    while (!end_time.is_reached_by(get_time_since_boot())) {}
}

test "sleep_ms sleeps for the requested time for every length" {
    // Advances with every reading, so a sleep of any length ends.
    const Clock = struct {
        var now_us: u64 = 0;
        var step_us: u64 = 1;

        fn read() time.Absolute {
            now_us += step_us;
            return .from_us(now_us);
        }
    };
    get_time = Clock.read;
    defer get_time = null;
    // The product with 1000 passes the range of a u32 from 4_294_968 ms.
    for ([_]u32{ 0, 1, 1_000, 4_294_967, 4_294_968, std.math.maxInt(u32) }) |ms| {
        const us = @as(u64, ms) * 1_000;
        Clock.step_us = us / 8 + 1;
        const start = Clock.now_us;
        sleep_ms(ms);
        const elapsed = Clock.now_us - start;
        try std.testing.expect(elapsed >= us);
        try std.testing.expect(elapsed <= us + 2 * Clock.step_us);
    }
}

test "sleep_us never ends early, wherever in a tick it starts" {
    const Clock = struct {
        var now_ns: u64 = 0;
        // This many ticks take `scale_us`.
        var hz: u64 = 0;
        var scale_us: u64 = 0;

        fn read() time.Absolute {
            now_ns += 100;
            const ticks = now_ns * hz / (scale_us * 1_000);
            return .from_us(ticks * scale_us / hz);
        }
    };
    get_time = Clock.read;
    defer get_time = null;
    defer extra_us = 0;
    const Case = struct { hz: u32, scale_us: u32 = 1_000_000 };
    // The LSE, HSE/128, and the timer at 1 MHz, 500 kHz and 4.5 MHz.
    for ([_]Case{
        .{ .hz = 32_768 },
        .{ .hz = 62_500 },
        .{ .hz = 1_000_000 },
        .{ .hz = 500_000 },
        .{ .hz = 4_500_000, .scale_us = TickRate.init(4_500_000).scale_us() },
    }) |case| {
        Clock.hz = case.hz;
        Clock.scale_us = case.scale_us;
        extra_us = tick_margin_us(case.scale_us, case.hz);
        const tick_ns = @as(u64, case.scale_us) * 1_000 / case.hz + 1;
        for ([_]u64{ 1, 10, 31, 1_000 }) |us| {
            for (0..50) |phase| {
                Clock.now_ns = 1_000_000 + phase * 700;
                const start = Clock.now_ns + 100; // The first reading.
                sleep_us(us);
                const elapsed = Clock.now_ns - start;
                try std.testing.expect(elapsed >= us * 1_000);
                try std.testing.expect(elapsed <= us * 1_000 + 3 * tick_ns + 1_000);
            }
        }
    }
}

test "the timer keeps time for every clock" {
    // 500 kHz is slower than a tick of 1 us. APB1 can run its timers at 4.5 MHz, from 36 MHz.
    for ([_]u32{ 500_000, 1_000_000, 4_500_000, 8_192_000, 11_059_200, 72_000_000 }) |hz| {
        const rate: TickRate = .init(hz);
        for ([_]u64{ 1, 1_000, 86_400 * 365 * 100 }) |seconds| {
            const ticks = seconds * hz / rate.divider;
            const us = rate.to_us(ticks);
            try std.testing.expect(us <= seconds * 1_000_000);
            try std.testing.expect(us + 3 >= seconds * 1_000_000);
        }
    }
}
