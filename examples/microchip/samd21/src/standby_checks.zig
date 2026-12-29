//! What the self-tests of the standby share: the sleep and what it must not change, the ways out of one that never ends, and
//! the proof that the clocks stand still.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const checks = @import("sleep_checks.zig");
const hal = microzig.hal;
const power = hal.power;
const rtc = hal.rtc;
const note = checks.note;
const stamp = checks.stamp;

const cycles_per_us = hal.clocks.main_hz / 1_000_000;
/// How much longer than at 48 MHz the driver takes.
pub const slowness = 48 / cycles_per_us;

/// Ends a sleep whose own end never comes. The check that sleeps then has failed, and gives up.
var has_warned: checks.Flag = .init(false);

fn on_warning() void {
    has_warned.store(true, .release);
}

/// The clock that crash_report.zig has locked.
pub const watchdog_clock: @FieldType(hal.watchdog.Config, "clock") = .{ .generator = .GCLK5, .divider = 32, .lock = true };
/// Of the watchdog, in ticks of the RTC. Both count the same oscillator.
pub const watchdog_ticks = 32;

/// As crash_report.zig has it, with a warning after half the time. Each `enter` gives both again.
pub fn start_backstop() void {
    if (!note(hal.watchdog.start(.{
        .clock = watchdog_clock,
        .period = .@"16384",
        .early_warning = .{ .after = .@"8192", .callback = on_warning },
    }))) @panic("the watchdog does not run");
}

/// A second way out of the sleeps without a time, if the watchdog does not end them either. Until `rtc.clear_alarm`.
pub fn set_backstop_alarm() bool {
    return note(rtc.set_alarm((rtc.get_time() catch 0) + 12_000, on_warning));
}

/// `step` is an enum value of the test.
pub fn enter(step: anytype) void {
    self_test.enter(step);
    wait_for_feed();
    has_warned.store(false, .monotonic);
}

/// In a check with many short rounds. It does not take a warning back.
pub fn feed_at(round: usize) void {
    if (round % 100 != 0) return;
    hal.watchdog.feed();
    wait_for_feed();
}

/// Otherwise the next standby does it, which would move the events of its check.
pub fn wait_for_feed() void {
    var timeout: hal.time.Timeout = .init(10_000);
    while (is_feed_on_its_way() and !timeout.expired()) {}
}

pub fn is_feed_on_its_way() bool {
    return microzig.chip.peripherals.WDT.STATUS.read().SYNCBUSY != 0;
}

pub fn is_late() bool {
    return has_warned.load(.acquire);
}

/// What a sleep has to leave as it was.
const Masks = struct {
    interrupts: u32,
    sleep_control: u32,
    systick: u32,
    wake_lines: u32,
    is_open: bool,
    has_sleep_end: bool,

    fn read() Masks {
        const cpu = microzig.cpu.peripherals;
        return .{
            .interrupts = cpu.nvic.ISER,
            .sleep_control = cpu.scb.SCR.raw,
            // Without the flag of a wrap.
            .systick = cpu.systick.CTRL.raw & 7,
            .wake_lines = microzig.chip.peripherals.EIC.WAKEUP.raw,
            .is_open = microzig.interrupt.globally_enabled(),
            .has_sleep_end = rtc.has_sleep_end(),
        };
    }
};

pub var calls: u32 = 0;
/// Calls after which a mask, a sleep mode or the RTC was not as before.
pub var disturbed: u16 = 0;

/// Every sleep of a test.
pub fn sleep(comptime mode: power.Mode, until: ?u64, guard: anytype) power.Slept {
    const before: Masks = .read();
    const slept = power.sleep(mode, if (until) |us| .from_us(us) else null, guard) catch |err| failed: {
        _ = note(err);
        break :failed power.Slept{ .reason = .interrupt, .depth = null };
    };
    calls += 1;
    if (!std.meta.eql(before, Masks.read())) disturbed +|= 1;
    return slept;
}

/// Whether it was one, as far as the driver can say.
pub fn is_standby(slept: power.Slept) bool {
    return slept.depth == .standby and !slept.held_by.any();
}

/// CPU cycles, without those that a standby has missed.
pub fn awake_cycles() u64 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return hal.time.get_ticks() - hal.time.get_offset() * cycles_per_us;
}

/// Of a sleep, from the start of the call to the stamp after it. The driver and the handlers of the RTC take a part.
pub const around_ticks = 100 + 30 * slowness;

pub fn set_alarm_in(ms: u64) bool {
    checks.announced.store(false, .monotonic);
    return note(rtc.set_alarm((rtc.get_time() catch 0) + ms, checks.ring));
}

/// What three clocks counted through one second: ticks of the RTC, and CPU cycles by SysTick and by TC4.
pub const Counters = extern struct {
    ticks: u32 = 0,
    cycles: u32 = 0,
    timer_cycles: u32 = 0,

    /// One count is 21 µs at 48 MHz, and the timer wraps after more than a second.
    pub const divider = 1_024;

    /// Whether only the RTC went on. The CPU sets the compare and reads the RTC while the others run.
    pub fn are_of_standby(counters: Counters) bool {
        const most = (checks.handlers_us + 600 * slowness) * cycles_per_us;
        return counters.cycles < most and counters.timer_cycles < most;
    }
};

pub fn count_through(comptime mode: power.Mode, counters: *Counters) bool {
    var works = note(checks.start_timer(.DIV1024));
    const first = stamp();
    const first_cycles = awake_cycles();
    const first_count = checks.timer_count();
    works = set_alarm_in(1_000) and works;
    while (!checks.announced.load(.acquire) and !is_late()) {
        works = sleep(mode, null, checks.Announced{ .flag = &checks.announced }).depth == mode and works;
    }
    counters.cycles = @truncate(awake_cycles() - first_cycles);
    counters.timer_cycles = @as(u32, checks.timer_count() -% first_count) * Counters.divider;
    counters.ticks = @truncate(stamp().count - first.count);
    // The next user resets it.
    checks.timer.CTRLA.modify(.{ .ENABLE = 0 });
    return works and !is_late();
}
