const microzig = @import("microzig");
const cpu = microzig.cpu;
const time = microzig.drivers.time;

const peripherals = microzig.chip.peripherals;
const PFIC = peripherals.PFIC;
const TIM2 = peripherals.TIM2;

const systick = @import("systick_deadline.zig");

pub const Timebase = enum { tim2, systick, none };

pub fn selection() Timebase {
    if (!@hasDecl(microzig, "HAL_Options")) return .tim2;
    const options = microzig.options.hal;
    const alias: ?Timebase = if (options.use_tim2_timebase) |enabled|
        if (enabled) .tim2 else .systick
    else
        null;
    if (options.timebase) |profile| {
        if (alias != null and alias.? != profile)
            @compileError("timebase and use_tim2_timebase disagree");
        return profile;
    }
    if (alias) |profile| return profile;
    const root_init = if (@hasDecl(microzig, "has_root_init"))
        microzig.has_root_init
    else
        @hasDecl(@import("root"), "init");
    if (microzig.config.has_board and @hasDecl(microzig.board, "timebase_default")) {
        const defaults = microzig.board.timebase_default;
        return if (root_init) defaults.root else defaults.implicit;
    }
    return if (root_init) .systick else .tim2;
}

pub fn uses_tim2() bool {
    return selection() == .tim2;
}

var overflows: u64 = 0;
var timer_hz: u32 = 0;
var tick_numerator: u32 = 0;
const us_per_second = 1_000_000;

pub fn freeze() void {
    switch (comptime selection()) {
        .none => {},
        .systick => {
            PFIC.STK_CTLR.modify(.{ .STE = 0, .STIE = 0 });
            _ = systick.read_ticks();
            PFIC.STK_CTLR.write_raw(0);
            PFIC.STK_SR.write_raw(0);
            cpu.interrupt.clear_pending(.SysTick);
        },
        .tim2 => {
            microzig.hal.clocks.enable_peripheral_clock(.TIM2);
            TIM2.CTLR1.modify(.{ .CEN = 0 });
            _ = sample_counter(TIM2, 0);
            TIM2.DMAINTENR.modify(.{ .UIE = 0 });
            TIM2.INTFR.write_raw(0);
        },
    }
}

/// Called once by the startup coordinator with global interrupts masked.
pub fn start(clocks: anytype) void {
    switch (comptime selection()) {
        .none => {},
        .systick => systick.start_counter(clocks.hclk),
        .tim2 => {
            // RM V2.5 §3.3.1: APB1 timer input doubles if divided.
            const frequency = if (clocks.pclk1 == clocks.hclk) clocks.pclk1 else 2 * clocks.pclk1;
            const divisor = @max(1, frequency / us_per_second);
            timer_hz = frequency;
            tick_numerator = divisor * us_per_second;
            // RM §3.4.6 and §15.4: reset inherited slave, trigger and counter modes.
            @import("rcc_gate.zig").pulse_reset(.APB1PRSTR, "TIM2RST");
            TIM2.PSC.write(.{ .PSC = @intCast(divisor - 1) });
            TIM2.ATRLR.write_raw(0xffff);
            TIM2.SWEVGR.write(.{ .UG = 1 });
            TIM2.INTFR.write_raw(0);
            cpu.interrupt.clear_pending(.TIM2);
            TIM2.DMAINTENR.modify(.{ .UIE = 1 });
            TIM2.CTLR1.modify(.{ .CEN = 1 });
        },
    }
}

pub fn enable_irq() void {
    if (comptime uses_tim2()) cpu.interrupt.enable(.TIM2);
}

pub fn is_usable() bool {
    if (comptime uses_tim2()) {
        if (!microzig.interrupt.globally_enabled() or !cpu.interrupt.is_enabled(.TIM2)) return false;
    }
    return is_running();
}

/// Counter state for a bounded critical section after timed admission.
pub fn is_running() bool {
    return switch (comptime selection()) {
        .none => false,
        .systick => microzig.hal.clocks.is_ready() and systick.is_running(),
        .tim2 => microzig.hal.clocks.is_ready() and timer_hz != 0 and
            TIM2.CTLR1.read().CEN != 0 and TIM2.DMAINTENR.read().UIE != 0,
    };
}

pub const PolledClock = struct {
    origin: u64,

    pub fn init() error{ClockUnavailable}!PolledClock {
        if (!is_running()) return error.ClockUnavailable;
        return .{ .origin = get_time_since_boot().to_us() };
    }

    pub fn now_us(self: PolledClock) u64 {
        return get_time_since_boot().to_us() - self.origin;
    }

    pub fn now_ms(self: PolledClock) u64 {
        return self.now_us() / 1000;
    }
};

/// TIM2 interrupt handler.
///
/// This should be registered in the chip default_interrupts
/// ```zig
/// pub const default_interrupts: microzig.cpu.InterruptOptions = .{
///    .TIM2 = time.tim2_handler,
/// };
/// ```
pub fn tim2_handler() callconv(cpu.riscv_calling_convention) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    if (TIM2.INTFR.read().UIF == 0) return;
    // RM §15.4.5: UIF is cleared by writing zero. TIM2 is reserved for timekeeping.
    TIM2.INTFR.write_raw(0);
    overflows +%= 1;
    asm volatile ("" ::: .{ .memory = true });
}

fn sample_counter(timer: anytype, high: u64) u64 {
    const pending_before = timer.INTFR.read().UIF != 0;
    var low = timer.CNT.read().CNT;
    const pending = pending_before or timer.INTFR.read().UIF != 0;
    // If the overflow followed the first flag read, sample CNT again so
    // the low word belongs to the same period as the pending update.
    if (pending and !pending_before) low = timer.CNT.read().CNT;
    return ((high +% @intFromBool(pending)) << 16) | low;
}

fn ticks_to_us(ticks: u64, numerator: u32, frequency: u32) u64 {
    if (numerator == frequency) return ticks;
    // Scale the quotient and remainder separately to avoid overflowing the product.
    return ticks / frequency * numerator + (ticks % frequency) * numerator / frequency;
}

/// Convert a finite absolute deadline to the first expired raw tick.
pub fn boot_tick_limit(deadline: time.Deadline) ?u64 {
    if (!deadline.can_be_reached()) return null;
    return ticks_for_us(deadline.timeout.to_us());
}

fn ticks_for_us(us: u64) ?u64 {
    const numerator = if (comptime uses_tim2()) tick_numerator else us_per_second;
    const hz = if (comptime uses_tim2()) timer_hz else tick_hz();
    if (numerator == 0 or hz == 0) @panic("CH32V time is unavailable");
    // ceil(us * hz / numerator), split as ticks_to_us splits it so no 128-bit divide reaches
    // the image: (q * numerator + r) * hz / numerator = q * hz + r * hz / numerator, and
    // r * hz < 2^64 because both are below 2^32.
    const whole = @mulWithOverflow(us / numerator, @as(u64, hz));
    if (whole[1] != 0) return null;
    const part = ((us % numerator) * hz + numerator - 1) / numerator;
    const ticks = @addWithOverflow(whole[0], part);
    return if (ticks[1] == 0) ticks[0] else null;
}

pub fn get_ticks() u64 {
    if (!microzig.hal.clocks.is_ready()) @panic("CH32V time is unavailable");
    switch (comptime selection()) {
        .none => @panic("CH32V time is unavailable"),
        .systick => return systick.read_ticks(),
        .tim2 => {
            if (timer_hz == 0) @panic("CH32V time is unavailable");
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            return sample_counter(TIM2, overflows);
        },
    }
}

pub fn tick_hz() u32 {
    if (!microzig.hal.clocks.is_ready()) @panic("CH32V time is unavailable");
    return switch (comptime selection()) {
        .none => @panic("CH32V time is unavailable"),
        .systick => systick.frequency(),
        .tim2 => if (tick_numerator != 0)
            @intCast(@as(u64, timer_hz) * us_per_second / tick_numerator)
        else
            @panic("CH32V time is unavailable"),
    };
}

/// TIM2 requires interrupt service before another rollover after a pending wrap.
pub fn get_time_since_boot() time.Absolute {
    return switch (comptime selection()) {
        .none => @panic("CH32V time is unavailable"),
        .systick => .from_us(systick.ticks_to_us(get_ticks(), tick_hz())),
        .tim2 => if (timer_hz != 0)
            .from_us(ticks_to_us(get_ticks(), tick_numerator, timer_hz))
        else
            @panic("CH32V time is unavailable"),
    };
}

pub fn sleep_ms(time_ms: u32) void {
    sleep_us(@as(u64, time_ms) * 1000);
}

pub fn sleep_us(time_us: u64) void {
    if (time_us == 0) return;
    if (!is_usable()) @panic("CH32V time is unavailable");
    var remaining = time_us;
    while (remaining > 0) {
        const chunk: u32 = @intCast(@min(remaining, 1_000_000));
        delay_us_admitted(chunk);
        remaining -= chunk;
    }
}

pub fn delay_us(us: u32) void {
    if (us == 0) return;
    if (!is_usable()) @panic("CH32V time is unavailable");
    delay_us_admitted(us);
}

/// For a timed operation already admitted by its foreground entry point.
/// A TIM2 caller holding off IRQ service must stay within half a rollover.
pub fn delay_us_admitted(us: u32) void {
    if (us == 0) return;
    const ticks = ticks_for_us(us).? + 1;
    const start_ticks = get_ticks();
    while (get_ticks() -% start_ticks < ticks) {}
}

/// Raw deadline for short peripheral waits on the selected HAL counter.
pub fn tick_deadline_after(duration: time.Duration) systick.TickDeadline {
    const budget = ticks_for_us(duration.to_us());
    return .{ .start = get_ticks(), .budget = if (duration.to_us() == 0) 0 else if (budget) |ticks| ticks +| 1 else @import("std").math.maxInt(u64) };
}

pub fn deadline_in_ms(time_ms: u32) time.Deadline {
    return deadline_in_us(@as(u64, time_ms) * 1000);
}

pub fn deadline_after(duration: time.Duration) time.Deadline {
    return deadline_in_us(duration.to_us());
}

pub fn deadline_in_us(time_us: u64) time.Deadline {
    if (!is_usable()) @panic("CH32V time is unavailable");
    return deadline_after_admitted(.from_us(time_us));
}

/// Sample the selected counter after foreground admission, including within
/// a bounded critical section. The caller supplies IRQ service for long waits.
pub fn deadline_after_admitted(duration: time.Duration) time.Deadline {
    const time_us = duration.to_us();
    const now = get_time_since_boot().to_us();
    const latest = @import("std").math.maxInt(u64) - 1;
    const scale = if (comptime uses_tim2()) tick_numerator else us_per_second;
    const rate = if (comptime uses_tim2()) timer_hz else tick_hz();
    const quantum = (scale + rate - 1) / rate;
    return .init_absolute(.from_us(@min(latest, now +| time_us +| if (time_us == 0) 0 else quantum)));
}

/// Poll only before the deadline, and recheck the clock before returning a
/// polled completion or error. The status flags carry no event timestamp.
/// A zero poll limit returns Timeout without polling.
pub fn wait_until_ready(
    context: anytype,
    comptime poll: anytype,
    deadline: anytype,
    comptime now: anytype,
    comptime poll_limit: ?u32,
) !void {
    if (comptime poll_limit == 0) return error.Timeout;

    var remaining: u32 = poll_limit orelse 0;
    while (true) {
        try deadline.check(now());
        const ready = poll(context);
        try deadline.check(now());
        if (try ready) return;
        if (comptime poll_limit != null) {
            remaining -= 1;
            if (remaining == 0) return error.Timeout;
        }
    }
}

test "zero poll limit times out without polling" {
    const Fake = struct {
        fn poll(_: void) error{UnexpectedPoll}!bool {
            return error.UnexpectedPoll;
        }

        fn now() time.Absolute {
            return .from_us(0);
        }
    };
    const deadline = time.Deadline.init_relative(.from_us(0), .from_us(1));
    try @import("std").testing.expectError(error.Timeout, wait_until_ready({}, Fake.poll, deadline, Fake.now, 0));
}

test "expired deadline times out without polling" {
    const Fake = struct {
        fn poll(_: void) error{UnexpectedPoll}!bool {
            return error.UnexpectedPoll;
        }

        fn now() time.Absolute {
            return .from_us(5);
        }
    };
    const deadline = time.Deadline.init_absolute(.from_us(5));
    try @import("std").testing.expectError(error.Timeout, wait_until_ready({}, Fake.poll, deadline, Fake.now, null));
}

test "deadline takes precedence over readiness or a hardware error observed late" {
    const Fake = struct {
        var clock: time.Absolute = .from_us(0);

        fn poll(result: error{HardwareFailure}!bool) error{HardwareFailure}!bool {
            clock = .from_us(5);
            return result;
        }

        fn now() time.Absolute {
            return clock;
        }
    };
    const testing = @import("std").testing;
    const deadline = time.Deadline.init_absolute(.from_us(5));
    Fake.clock = .from_us(4);
    try testing.expectError(error.Timeout, wait_until_ready(@as(error{HardwareFailure}!bool, true), Fake.poll, deadline, Fake.now, 1));
    Fake.clock = .from_us(4);
    try testing.expectError(error.Timeout, wait_until_ready(@as(error{HardwareFailure}!bool, error.HardwareFailure), Fake.poll, deadline, Fake.now, 1));
}

test "TIM2 snapshots count through delayed interrupt and pending rollover" {
    const Fake = struct {
        const Status = struct {
            before: u1,
            after: u1,
            reads: u2 = 0,

            fn read(status: *@This()) struct { UIF: u1 } {
                const pending = if (status.reads == 0) status.before else status.after;
                status.reads += 1;
                return .{ .UIF = pending };
            }
        };
        const Count = struct {
            before: u16,
            after: u16,
            reads: u2 = 0,

            fn read(count: *@This()) struct { CNT: u16 } {
                const value = if (count.reads == 0) count.before else count.after;
                count.reads += 1;
                return .{ .CNT = value };
            }
        };

        const Deadline = struct {
            expires_at: u64,

            fn check(deadline: @This(), current: u64) error{Timeout}!void {
                if (current >= deadline.expires_at) return error.Timeout;
            }
        };
        var active_timer: *@This() = undefined;

        INTFR: Status,
        CNT: Count,

        fn now() u64 {
            return sample_counter(active_timer, 0);
        }

        fn ready(_: void) error{}!bool {
            return true;
        }
    };

    const testing = @import("std").testing;
    var timer: Fake = .{
        .INTFR = .{ .before = 0, .after = 0 },
        .CNT = .{ .before = 10_123, .after = 0 },
    };
    // Over ten of the old 1 ms ticks elapsed without any ISR.
    try testing.expectEqual(10_123, sample_counter(&timer, 0));
    timer.INTFR.reads = 0;
    timer.CNT.reads = 0;
    Fake.active_timer = &timer;
    const deadline: Fake.Deadline = .{ .expires_at = 10_000 };
    try testing.expectError(error.Timeout, wait_until_ready({}, Fake.ready, deadline, Fake.now, null));

    timer = .{ .INTFR = .{ .before = 0, .after = 1 }, .CNT = .{ .before = 0xffff, .after = 2 } };
    try testing.expectEqual(65_538, sample_counter(&timer, 0));

    timer = .{ .INTFR = .{ .before = 1, .after = 1 }, .CNT = .{ .before = 3, .after = 0 } };
    try testing.expectEqual(65_539, sample_counter(&timer, 0));

    timer = .{ .INTFR = .{ .before = 0, .after = 0 }, .CNT = .{ .before = 4, .after = 0 } };
    try testing.expectEqual(65_540, sample_counter(&timer, 1));
    try testing.expectEqual(2000, ticks_to_us(2100, 21_000_000, 22_050_000));
}

test "TIM2 release rejects a sample advanced during scaled timestamp conversion" {
    const testing = @import("std").testing;
    const old = .{ timer_hz, tick_numerator, overflows, TIM2.CNT.raw, TIM2.INTFR.raw };
    defer {
        timer_hz = old[0];
        tick_numerator = old[1];
        overflows = old[2];
        TIM2.CNT.write_raw(old[3]);
        TIM2.INTFR.write_raw(old[4]);
    }
    timer_hz = 12_288_000;
    tick_numerator = 12_000_000;
    overflows = 0;
    TIM2.INTFR.write_raw(0);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    TIM2.CNT.write_raw(1023);
    const release = @import("systick_deadline.zig").BootDeadline.init(.init_absolute(.from_us(1000)));
    try release.check();
    TIM2.CNT.write_raw(1024);
    try testing.expectError(error.Timeout, release.check());
}

test "ticks_for_us rounds up and overflows exactly as the 128-bit quotient" {
    const std = @import("std");
    const max = std.math.maxInt(u64);
    const Reference = struct {
        fn ticks(us: u64, numerator: u32, hz: u32) ?u64 {
            const exact = (@as(u128, us) * hz + numerator - 1) / numerator;
            return if (exact <= max) @intCast(exact) else null;
        }

        fn check(us: u64, numerator: u32, hz: u32) !void {
            const expected = ticks(us, numerator, hz);
            const actual = ticks_for_us(us);
            if (!std.meta.eql(expected, actual)) {
                std.debug.print("us={d} numerator={d} hz={d}: expected {?d}, got {?d}\n", .{ us, numerator, hz, expected, actual });
                return error.TestUnexpectedResult;
            }
        }
    };
    try std.testing.expect(comptime uses_tim2());
    const old = .{ timer_hz, tick_numerator };
    defer {
        timer_hz = old[0];
        tick_numerator = old[1];
    }

    const values = [_]u32{ 1, 7, 1_000_000, 6_000_000, 12_000_000, 12_288_000, 144_000_000, std.math.maxInt(u32) };
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    for (values) |numerator| for (values) |hz| {
        tick_numerator = numerator;
        timer_hz = hz;
        for ([_]u64{ 0, 1, 2, numerator - 1, numerator, @as(u64, numerator) + 1, std.math.maxInt(u32), max - 1, max }) |us|
            try Reference.check(us, numerator, hz);
        // The last `us` whose rounded-up quotient fits, and the first whose whole part
        // `us / numerator * hz` overflows.
        const fits: u64 = @intCast(@min(max, @as(u128, max) * numerator / hz));
        const whole_overflows: u64 = @intCast(@min(max, (@as(u128, @as(u64, max) / hz) + 1) * numerator));
        for ([_]u64{ fits, whole_overflows }) |boundary| {
            var offset: u64 = 0;
            while (offset <= 64) : (offset += 1) {
                try Reference.check(boundary -| offset, numerator, hz);
                try Reference.check(boundary +| offset, numerator, hz);
            }
        }
        var sample: usize = 0;
        while (sample < 2_000) : (sample += 1) {
            try Reference.check(random.int(u64), numerator, hz);
            try Reference.check(random.int(u32), numerator, hz);
            try Reference.check(random.int(u64) >> random.int(u6), numerator, hz);
        }
    };
}
