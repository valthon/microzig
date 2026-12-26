//! Whether noise reaches the RNG in the states that the 802.15.4 driver draws
//! in. Runs alone: no peer and no wiring. Channel 26, receive only.
//!
//! The words look random with and without a noise source, so the test looks for
//! linear dependence between bursts of words (`rng_rank.zig`). RC_FAST_CLK also
//! seeds the RNG by its asynchronous edges (C6 TRM v1.2 section 26.3, H2 TRM
//! v1.2 section 27.3), and would hide a missing ADC source, so it is off while
//! bursts are read. The negative control reads the RNG with the radio disabled
//! and no source, before and after the other states. Unless it shows the missing
//! noise both times, every check ends with NO VERDICT.
//! docs/design/esp-openthread.md, GAP-rng, has the method and its limits.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const cycle_counter = @import("cycle_counter.zig");
const rank = @import("rng_rank.zig");
const stack_usage = @import("stack_usage.zig");
const verdict = @import("timed_launch_verdict.zig");
const microzig = bench.microzig;
const hal = bench.hal;
const peripherals = microzig.chip.peripherals;
const is_h2 = hal.compatibility.chip == .esp32_h2;

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable: hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
pub const rng_sar_entropy = true;
comptime {
    bench.export_startup();
}

const suite = "ieee802154_rng";
const channel = 26;
const cycles_per_us = hal.clocks.Config.default.cpu_clk_freq / 1_000_000;

/// What the heap leaves for the main stack.
const main_stack_len = 24 * 1024;
var heap: microzig.Allocator = undefined;
var device: bench.Driver = .{};
var report: @import("result_report.zig").Report(8 * 1024) = .{};
var tally: verdict.Tally = .{};

/// Time between two reads of a burst.
const Spacing = enum {
    /// For the high-speed ADC, which gives two bits in each APB cycle.
    short,
    /// For the SAR ADC, which samples about every 15 us on the H2. The C6
    /// passes its bits on with RC_FAST_CLK.
    long,

    fn cycles(self: Spacing) u32 {
        return switch (self) {
            .short => 2 * cycles_per_us,
            .long => 60 * cycles_per_us,
        };
    }
};

const Schedule = struct {
    /// Cycles between two reads of a burst.
    spacing: u32,
    /// Cycles that every read is moved against the alignment.
    shift: u32 = 0,
};

/// One LP bus clock is at most this many CPU cycles.
const shifts = 16;

/// Static: the sets are too large for a stack.
var basis: rank.Basis = undefined;
var candidates: [16]rank.Times = undefined;

pub fn main() void {
    const stack: stack_usage.Main = .paint(@intFromPtr(microzig.utilities.end_of_stack) - main_stack_len);
    cycle_counter.start();
    run() catch |err| print_check("execution", tally.abandon(err), "error={s}", .{@errorName(err)});
    const used: verdict.Stack = .{ .size = stack.len(), .free = stack.untouched() };
    print_check("stack_main", tally.count_stack(used), "free={d} of={d} margin={d}", .{ used.free, used.size, verdict.Stack.margin });
    while (true) {
        report.replay(suite);
        std.log.info("SELFTEST {s} END result={s} pass={d} fail={d} no_verdict={d}", .{ suite, tally.result(), tally.passed, tally.failed, tally.undecided });
        bench.pause_ms(2000);
    }
}

fn print_check(name: []const u8, counted: verdict.Verdict, comptime fmt: []const u8, args: anytype) void {
    report.line("SELFTEST {s} {s} {s} " ++ fmt, .{ suite, name, counted.text() } ++ args);
}

const Controls = struct { short: rank.Control = .{}, long: rank.Control = .{} };

fn run() !void {
    var controls: Controls = .{};
    report.line("RESULT {s} method words={d} bursts={d} control_limit={d} margin={d} short_us={d} long_us={d}", .{
        suite,                                  rank.words,                            rank.bursts, rank.control_limit, rank.margin,
        Spacing.short.cycles() / cycles_per_us, Spacing.long.cycles() / cycles_per_us,
    });
    // With RC_FAST_CLK on, for comparison only.
    _ = measure("disabled_rc_fast", .short, Quiet, .open);
    _ = measure("disabled_rc_fast", .long, Quiet, .open);

    controls.short.before = measure("control_before", .short, Quiet, .closed);
    controls.long.before = measure("control_before", .long, Quiet, .closed);
    const sar = sar: {
        if (!hal.rng.sar_entropy(true)) return error.SarRefused;
        defer _ = hal.rng.sar_entropy(false);
        // A whole microsecond past the settle time of table 5.
        hal.time.sleep_us(201);
        break :sar measure("sar", .long, Sar, .closed);
    };
    const receive, const sleep, const arm = try measure_radio();
    controls.short.after = measure("control_after", .short, Quiet, .closed);
    controls.long.after = measure("control_after", .long, Quiet, .closed);

    judge_control("control_short", controls.short);
    judge_control("control_long", controls.long);
    // The C6 hands the SAR ADC's bits on with RC_FAST_CLK (C6 TRM v1.2 section
    // 26.3), which this test turns off: a C6 without them is undecided.
    const with_sar = controls.long.judge(sar);
    judge("sar", if (!is_h2 and with_sar == .fail) .no_verdict else with_sar, controls.long, sar);
    judge("arm", controls.short.judge(arm), controls.short, arm);
    judge("receive", controls.short.judge(receive), controls.short, receive);
    // The driver takes no words in this state, so neither answer is a failure.
    report.line("RESULT {s} sleep noise={s}", .{ suite, switch (controls.short.judge(sleep)) {
        .pass => "yes",
        .fail => "no",
        .no_verdict => "undecided",
    } });
}

/// R, portable Sleep (phase I) and the entropy arm, in that order.
noinline fn measure_radio() ![3]?rank.Reading {
    heap = try microzig.Allocator.init_with_heap(main_stack_len);
    const radio = try bench.open(&device, heap.allocator(), 1);
    defer {
        radio.disable() catch |err| print_check("disable", tally.abandon(err), "error={s}", .{@errorName(err)});
        device.deinit() catch |err| print_check("deinit", tally.abandon(err), "error={s}", .{@errorName(err)});
    }
    try radio.receive(channel);
    bench.pause_ms(2);
    const receive = measure("receive", .short, Receive, .closed);
    try radio.sleep();
    bench.pause_ms(2);
    const sleep = measure("sleep", .short, Sleep, .closed);
    const arm = measure("arm", .short, Arm, .closed);
    _ = Arm.end();
    return .{ receive, sleep, arm };
}

fn judge_control(name: []const u8, control: rank.Control) void {
    const before, const after = .{ rank_of(control.before), rank_of(control.after) };
    print_check(name, tally.count(control.verdict()), "rank_before={?d} rank_after={?d} limit={d}", .{ before, after, rank.control_limit });
}

fn judge(name: []const u8, measured: verdict.Verdict, control: rank.Control, reading: ?rank.Reading) void {
    print_check(name, tally.count(measured), "rank={?d} control={?d} margin={d} of={d}", .{ rank_of(reading), control.span(), rank.margin, rank.bursts });
}

fn rank_of(reading: ?rank.Reading) ?usize {
    return if (reading) |value| value.rank else null;
}

/// The rank of the bursts read in one state, all with the same read times. Null
/// if the state ended or if RC_FAST_CLK was not in the wanted state all along.
noinline fn measure(name: []const u8, spacing: Spacing, comptime State: type, fast: RcFast) ?rank.Reading {
    basis = .{};
    const saved = fast.set();
    defer saved.restore();
    const before = RcFast.runs();
    var burst: rank.Burst = undefined;
    var times: rank.Times = undefined;
    // One pass warms the caches.
    var alive = State.take(.{ .spacing = spacing.cycles() }, &burst, &times);
    // How well the read times repeat depends on where the reads lie against the
    // bus clock, so take the shift at which they repeat best.
    var schedule: Schedule = .{ .spacing = spacing.cycles() };
    var pattern: rank.Times = undefined;
    var repeats: usize = 0;
    for (0..shifts) |shift| {
        const tried: Schedule = .{ .spacing = spacing.cycles(), .shift = @intCast(shift) };
        for (&candidates) |*candidate| alive = alive and State.take(tried, &burst, candidate);
        if (!alive) break;
        const usual, const count = rank.usual(&candidates);
        if (count > repeats) {
            schedule = tried;
            pattern = usual.*;
            repeats = count;
        }
    }
    var taken: usize = 0;
    while (alive and basis.added < rank.bursts and taken < 8 * rank.bursts) : (taken += 1) {
        alive = State.take(schedule, &burst, &times);
        if (alive and std.mem.eql(u32, &times, &pattern)) basis.add(&burst);
    }
    const after = RcFast.runs();
    const held = fast.holds() and before == (fast == .open) and after == before;
    report.line("RESULT {s} {s}_{s} rank={d} used={d} taken={d} shift={d} repeats={d} state_held={} rc_fast_before={} rc_fast_after={} first_read={d} last_read={d} first_word={x:0>8}", .{
        suite, name, @tagName(spacing), basis.rank, basis.added, taken, schedule.shift, repeats, alive, before, after, if (alive) pattern[0] else 0, if (alive) pattern[rank.words - 1] else 0, if (alive) burst[0] else 0,
    });
    return if (alive and held) basis.reading() else null;
}

/// Disabled, with no source.
const Quiet = struct {
    fn take(schedule: Schedule, burst: *rank.Burst, times: *rank.Times) bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (device.state.phase != .D or hal.rng.sar_entropy_ready()) return false;
        read_burst(schedule, burst, times);
        return true;
    }
};

const Sar = struct {
    fn take(schedule: Schedule, burst: *rank.Burst, times: *rank.Times) bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!hal.rng.sar_entropy_ready()) return false;
        read_burst(schedule, burst, times);
        return true;
    }
};

const Receive = Phase(.R);
const Sleep = Phase(.I);

fn Phase(comptime phase: @FieldType(@FieldType(bench.Driver, "state"), "phase")) type {
    return struct {
        fn take(schedule: Schedule, burst: *rank.Burst, times: *rank.Times) bool {
            // A frame on air can hold the receiver for its length and its ACK.
            var tries: u32 = 0;
            while (tries < 100) : (tries += 1) {
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    if (device.state.phase == phase) {
                        read_burst(schedule, burst, times);
                        return true;
                    }
                }
                bench.pause_ms(1);
            }
            return false;
        }
    };
}

/// The driver's internal energy detection, inside the span in which it takes
/// words.
const Arm = struct {
    var running = false;

    fn take(schedule: Schedule, burst: *rank.Burst, times: *rank.Times) bool {
        const begin = device.entropy_time() orelse return false;
        while ((device.entropy_time() orelse return false) -% begin < 100_000) {
            if (!running) {
                running = (device.arm_status(true) catch |err| {
                    if (err == error.Busy) continue;
                    return false;
                }) == null;
                continue;
            }
            if (read(schedule, burst, times)) return true;
            running = (device.arm_status(false) catch return false) == null;
        }
        return false;
    }

    /// The driver's own check on both sides of the burst.
    fn read(schedule: Schedule, burst: *rank.Burst, times: *rank.Times) bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!device.executor.entropy_word_ready(&device.state)) return false;
        read_burst(schedule, burst, times);
        return device.executor.entropy_word_ready(&device.state);
    }

    fn end() bool {
        const begin = device.entropy_time() orelse return false;
        while (running and (device.entropy_time() orelse return false) -% begin < 100_000)
            running = (device.arm_status(false) catch return false) == null;
        return !running;
    }
};

/// Interrupts are masked. The first read aligns the loop with the clock of the
/// LP bus, which divides the CPU clock's source, so every burst has the same
/// phase to it.
noinline fn read_burst(schedule: Schedule, burst: *rank.Burst, times: *rank.Times) void {
    _ = read_word();
    const origin = cycle_counter.read();
    var due = schedule.spacing + schedule.shift;
    for (burst, times) |*word, *time| {
        while (cycle_counter.read() -% origin < due) {}
        word.* = read_word();
        time.* = cycle_counter.read() -% origin;
        due += schedule.spacing;
    }
}

/// The data register alone: `hal.rng` turns RC_FAST_CLK on again.
inline fn read_word() u32 {
    if (!is_h2) return peripherals.RNG.DATA;
    // lpperi_reg.h LPPERI_REG_OFFSET: later chips moved the register.
    if (peripherals.LP_PERI.DATE.read().LPPERI_DATE >= 0x2308030)
        return peripherals.LP_RNG_ECO5.DATA.read().RND_DATA;
    return peripherals.LP_PERI.RNG_DATA.read().RND_DATA;
}

/// The RC_FAST oscillator.
const RcFast = enum {
    open,
    closed,

    const Saved = struct {
        select: @FieldType(@TypeOf(peripherals.LP_CLKRST.LP_CLK_CONF).underlying_type, "FAST_CLK_SEL"),

        fn restore(self: Saved) void {
            peripherals.PMU.HP_SLEEP_LP_CK_POWER.modify(.{ .HP_SLEEP_XPD_FOSC_CLK = 1 });
            // The allowance of ESP-IDF v6.1.1 rtc_clk_8m_enable.
            hal.time.sleep_us(51);
            peripherals.LP_CLKRST.LP_CLK_CONF.modify(.{ .FAST_CLK_SEL = self.select });
            hal.time.sleep_us(4);
        }
    };

    fn set(self: RcFast) Saved {
        const saved: Saved = .{ .select = peripherals.LP_CLKRST.LP_CLK_CONF.read().FAST_CLK_SEL };
        if (self == .closed) {
            // The LP bus and the PMU run from LP_FAST: give it XTAL / 2 before
            // its oscillator stops (lp_clkrst_reg.h FAST_CLK_SEL).
            peripherals.LP_CLKRST.LP_CLK_CONF.modify(.{ .FAST_CLK_SEL = 1 });
            hal.time.sleep_us(4);
            peripherals.PMU.HP_SLEEP_LP_CK_POWER.modify(.{ .HP_SLEEP_XPD_FOSC_CLK = 0 });
            hal.time.sleep_us(51);
        }
        return saved;
    }

    fn holds(self: RcFast) bool {
        const powered = peripherals.PMU.HP_SLEEP_LP_CK_POWER.read().HP_SLEEP_XPD_FOSC_CLK != 0;
        return powered == (self == .open);
    }

    /// Whether TIMG0's calibration counts edges of the clock (ESP-IDF v6.1.1
    /// rtc_time.c). 64 cycles take 8 us, or 256 us on the chips that divide
    /// the clock by 32 before the counter.
    fn runs() bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const gate = peripherals.PCR.TIMERGROUP0_CONF.read();
        const to_hp = peripherals.LP_CLKRST.CLK_TO_HP.read();
        const timer = peripherals.TIMG0;
        peripherals.PCR.TIMERGROUP0_CONF.modify(.{ .TG0_CLK_EN = 1, .TG0_RST_EN = 0 });
        peripherals.LP_CLKRST.CLK_TO_HP.modify(.{ .ICG_HP_FOSC = 1 });
        const config = timer.RTCCALICFG.read();
        const timeout = timer.RTCCALICFG2.read().RTC_CALI_TIMEOUT_THRES;
        defer {
            timer.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT_THRES = timeout });
            timer.RTCCALICFG.write(config);
            peripherals.LP_CLKRST.CLK_TO_HP.write(to_hp);
            peripherals.PCR.TIMERGROUP0_CONF.write(gate);
        }
        timer.RTCCALICFG.modify(.{ .RTC_CALI_START_CYCLING = 0, .RTC_CALI_START = 0, .RTC_CALI_CLK_SEL = 1, .RTC_CALI_MAX = 64 });
        timer.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT_THRES = 0x1ffffff });
        timer.RTCCALICFG.modify(.{ .RTC_CALI_START = 1 });
        const begin = cycle_counter.read();
        while (cycle_counter.read() -% begin < 2_000 * cycles_per_us)
            if (timer.RTCCALICFG.read().RTC_CALI_RDY != 0) return true;
        return false;
    }
};
