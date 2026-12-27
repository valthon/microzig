const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const power = hal.power;
const time = hal.time;
const clocks = hal.clocks;
const p = mz.chip.peripherals;
const serial = mz.board.usb_serial;
const vector = @import("crypto_selftest_plan.zig");
const deadline = clocks.cpu_deadline;
const config = @import("sleep_config");

const Variant = enum { standard, em4_reset, em2_reset, watchdog_em1, watchdog_em2, em4_probe, wake_pin, em2_debug };
const variant = @field(Variant, config.variant);
const xiao = mz.board;
const d0 = xiao.pins[0];
const pull_pin = xiao.pins[8];
const sck = xiao.pins[17];
const mosi = xiao.pins[15];
const miso = xiao.pins[16];
const SPI = hal.spi.Host(.eusart1, sck, mosi, miso);
const I2C = hal.i2c.Host(xiao.i2c_instance, xiao.i2c_scl, xiao.i2c_sda, true);
const outputs: [3]?hal.timer.Output = .{ .{ .pin = xiao.user_led, .inverted = true }, null, null };
const Pwm = hal.timer.Timer(.TIMER0, outputs);
const capture = p.TIMER2;

pub const microzig_options: mz.Options = .{
    .interrupts = .{ .TIMER2 = .{ .c = timer_interrupt }, .BURTC = .{ .c = burtc_interrupt } },
    .hal = .{
        .em2_debug = variant == .em2_debug,
        .low_power = .{ .wake_pins = &.{
            .{ .pin = d0, .level = .low, .pull = .up, .em4 = true },
            .{ .pin = pull_pin, .level = .high, .pull = .down },
        } },
        .claims = &.{
            .{ .owner = "SPI SFDP", .resources = hal.spi.resources(.eusart1, sck, mosi, miso) ++ hal.spi.selection_resources(xiao.flash_cs) },
            .{ .owner = "I2C", .resources = hal.i2c.resources(xiao.i2c_instance, xiao.i2c_scl, xiao.i2c_sda) },
            .{ .owner = "IADC", .resources = hal.adc.resources(.IADC0, null) },
            .{ .owner = "PWM", .resources = hal.timer.resources(.TIMER0, outputs) },
            .{ .owner = "Interrupt timing", .resources = hal.timer.resources(.TIMER2, @splat(null)) },
            hal.flash.resources(),
            hal.watchdog.resources(),
            hal.se.resources(),
        },
    },
};

pub const panic = mz.panic;

comptime {
    mz.export_startup();
}

const Record = extern struct {
    seconds: u32 = 0,
    failures: u32 = 0,
    stage: u32 = 0,
    mode: u32 = @backingInt(variant),
    cold_us: u32 = 0,
    cold_ok: u32 = 0,
    /// Slept since the last reset that opened the debug window.
    asleep_s: u32 = 0,
    /// EM4 wakes by D0, and touches that did not wake the chip.
    touches: u32 = 0,
    misses: u32 = 0,
};
const Memory = power.Retained(Record, 5);
const window_us: u64 = @as(u64, hal.options.low_power.?.debug_window_ms) * 1000;
const Stage = enum(u32) { start, timed_em4, watchdog, completed, watchdog_em4, pin_em4, pin_only_em4, reachable_em4 };

var serial_ready = false;

fn open_console() void {
    serial.init(serial.deadline_for(1)) catch @panic("Sleep self-test console setup failed");
    serial_ready = true;
    print("sleep_selftest ready\r\n", .{});
}

fn flush_console() void {
    if (serial_ready)
        serial.flush(serial.deadline_for(0)) catch @panic("Sleep self-test console did not drain");
}

fn print(comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const line = std.mem.print(&buffer, format, args) catch @panic("Sleep self-test report did not fit");
    serial.write(line, serial.deadline_for(line.len)) catch @panic("Sleep self-test console write failed");
}

const Results = struct {
    failures: u32 = 0,

    fn line(self: *Results, comptime name: []const u8, pass: bool, comptime format: []const u8, args: anytype) void {
        if (!pass) self.failures += 1;
        print("{s} " ++ format ++ " {s}\r\n", .{name} ++ args ++ .{if (pass) "PASS" else "FAIL"});
        flush_console();
    }

    fn finish(self: Results) void {
        print("sleep_selftest {d} failures {s}\r\n", .{ self.failures, if (self.failures != 0) "FAIL" else "PASS" });
        flush_console();
    }
};

const Idle = struct {
    pub fn ready(_: Idle) bool {
        return false;
    }
};

const Guard = struct {
    pub fn ready(_: Guard) bool {
        return @atomicLoad(u32, &interrupts, .monotonic) != 0;
    }
};

fn sleep(comptime mode: power.Mode, until: u64, guard: anytype) power.Slept {
    flush_console();
    return power.sleep(mode, until, guard) catch @panic("Invalid sleep context");
}

fn wait(comptime mode: power.Mode, us: u32) power.Slept {
    return sleep(mode, time.get_time_since_boot() + us, Idle{});
}

/// On is steady while the image waits for a touch. A pad keeps its level in EM2
/// and EM4.
fn set_led(on: bool) void {
    xiao.user_led.output(!on);
}

fn record() Record {
    const value = Memory.load() orelse return .{};
    return if (value.mode == @backingInt(variant)) value else .{};
}

pub fn main() void {
    var saved = record();
    // The recovery images count their time over every reset.
    if (variant == .em4_reset or variant == .em2_reset or variant == .em2_debug) {
        reachable_variant(&saved);
        return;
    }
    if (starts_over()) saved = .{};

    open_console();
    var results: Results = .{ .failures = saved.failures };
    if (variant == .em4_probe) {
        probe_trial(&results);
    } else if (variant == .watchdog_em1 or variant == .watchdog_em2) {
        watchdog_reset_trial(&results, &saved);
    } else if (variant == .wake_pin) {
        wake_pin_trial(&results, &saved);
    } else if (saved.stage == @backingInt(Stage.reachable_em4)) {
        const start = time.get_time_since_boot();
        const warm = wait(.em2, 15_000);
        results.line("Reachable", saved.cold_ok != 0 and power.em4_wake() != null and
            warm.depth == .em2 and warm.held_by != .debug_window, "cold={d} us warm={d} us", .{ saved.cold_us, time.get_time_since_boot() - start });
        run_standard(&results, &saved);
    } else if (saved.stage == @backingInt(Stage.timed_em4)) {
        const wake = power.em4_wake();
        if (wake == null or !wake.?.timed) results.failures += 1;
        watchdog_em4(&results, &saved) catch |err| {
            results.line("EM4", false, "8790 us ({s})", .{@errorName(err)});
            finish_em4(&saved, &results);
        };
    } else if (saved.stage == @backingInt(Stage.watchdog_em4)) {
        const wake = power.em4_wake();
        results.line("EM4", wake != null and wake.?.timed and !hal.watchdog.caused_reset(), "shortest=8790 us watchdog trial={d} s", .{saved.seconds});
        finish_em4(&saved, &results);
    } else if (saved.stage != @backingInt(Stage.completed)) {
        if (cold_reachability(&results, &saved)) run_standard(&results, &saved);
    }
    results.finish();
    if (variant == .wake_pin and results.failures == 0) blink();
}

fn blink() noreturn {
    while (true) {
        set_led(true);
        time.sleep_ms(100);
        set_led(false);
        time.sleep_ms(100);
    }
}

fn reachable_variant(saved: *Record) void {
    const slice_s = 5;
    const limit_s = 600;
    // Longer than a probe needs to find that the chip is asleep.
    const settled_s = 10;
    const resets_itself = variant != .em2_debug;
    if (starts_over()) saved.asleep_s = 0;
    var ok = true;
    if (variant == .em4_reset and saved.seconds < limit_s) {
        if (saved.asleep_s >= settled_s) power.request_reset();
        saved.seconds += slice_s;
        saved.asleep_s += slice_s;
        Memory.save(saved.*);
        power.enter_em4(.{ .after_us = slice_s * 1_000_000 }) catch {
            saved.failures = 1;
            saved.seconds = limit_s;
            Memory.save(saved.*);
        };
    } else if (variant != .em4_reset) {
        if (starts_over()) _ = wait(.em2, window_us);
        for (0..limit_s / slice_s) |_| {
            if (saved.seconds >= limit_s) break;
            if (resets_itself and saved.asleep_s >= settled_s) power.request_reset();
            const slept = wait(.em2, slice_s * 1_000_000);
            if (slept.depth != .em2 or slept.reason != .deadline) {
                ok = false;
                break;
            }
            saved.seconds += slice_s;
            saved.asleep_s += slice_s;
            Memory.save(saved.*);
        }
    }
    open_console();
    var results: Results = .{};
    results.line("Reachable", ok and saved.failures == 0 and saved.seconds >= limit_s, "{d} s", .{saved.seconds});
    results.finish();
}

/// The resets that get the debug window. A wake from EM4 or a watchdog reset
/// belongs to a run that is under way.
fn starts_over() bool {
    return power.reset_cause_bits(power.reset_cause) & hal.field_mask(&p.EMU.RSTCAUSE, &.{ "POR", "PIN", "SYSREQ" }) != 0;
}

/// Up to its end the debug window keeps the chip in EM1.
fn wait_out_window() void {
    while (time.get_time_since_boot() < window_us) time.sleep_ms(1);
}

fn cold_reachability(results: *Results, saved: *Record) bool {
    const boot = time.get_time_since_boot();
    if (!starts_over() or boot >= window_us - 110_000) {
        results.line("Reachable", false, "cause=0x{x} boot={d} us", .{ power.reset_cause, boot });
        return true;
    }
    const early = sleep(.em2, boot + 100_000, Idle{});
    const early_ok = early.depth == .em1 and early.held_by == .debug_window and early.reason == .deadline;
    const first = sleep(.em2, window_us + clocks.lfxo_limit_us + 15_000, Idle{});
    saved.cold_us = @intCast(@min(time.get_time_since_boot() - boot, std.math.maxInt(u32)));
    saved.cold_ok = @intFromBool(early_ok and first.depth == .em2 and first.reason == .deadline);
    saved.stage = @backingInt(Stage.reachable_em4);
    Memory.save(saved.*);
    flush_console();
    power.enter_em4(.{ .after_us = 20_000 }) catch |err|
        results.line("Reachable", false, "cold={d} us ({s})", .{ saved.cold_us, @errorName(err) });
    return true;
}

fn run_standard(results: *Results, saved: *Record) void {
    really_asleep(results);
    time_trials(results) catch |err| results.line("Time", false, "0 us ({s})", .{@errorName(err)});
    limits(results) catch |err| results.line("Limits", false, "0 us ({s})", .{@errorName(err)});
    restore_trial(results);
    lost_wake_trials(results) catch |err| results.line("Lost wake-ups", false, "0 events ({s})", .{@errorName(err)});
    pins_trial(results);
    drivers_trial(results) catch |err| results.line("Drivers", false, "0 trials ({s})", .{@errorName(err)});
    watchdog_trial(results) catch |err| results.line("Watchdog", false, "0 periods ({s})", .{@errorName(err)});

    saved.stage = @backingInt(Stage.timed_em4);
    saved.failures = results.failures;
    Memory.save(saved.*);
    flush_console();
    power.enter_em4(.{ .after_us = 8790 }) catch |err|
        results.line("EM4", false, "8790 us ({s})", .{@errorName(err)});
    saved.stage = @backingInt(Stage.completed);
    saved.failures = results.failures;
    Memory.save(saved.*);
}

fn finish_em4(saved: *Record, results: *Results) void {
    saved.stage = @backingInt(Stage.completed);
    saved.failures = results.failures;
    Memory.save(saved.*);
}

fn watchdog_em4(results: *Results, saved: *Record) !noreturn {
    const watchdog = hal.watchdog;
    const period = try watchdog.start(300_000, deadline(10_000));
    errdefer watchdog.stop(deadline(10_000)) catch @panic("Watchdog teardown");
    saved.stage = @backingInt(Stage.watchdog_em4);
    saved.seconds = period.max_us / 1_000_000 + 1;
    saved.failures = results.failures;
    Memory.save(saved.*);
    flush_console();
    return power.enter_em4(.{ .after_us = @as(u64, saved.seconds) * 1_000_000 });
}

fn wait_released() void {
    var quiet_ms: u32 = 0;
    while (quiet_ms < 50) : (time.sleep_ms(1)) quiet_ms = if (d0.get()) quiet_ms + 1 else 0;
}

const touches = 5;
/// Longer than the time between two touches of a wire that has contact.
const touch_limit_us = 3_000_000;

/// Sees whether D0 goes low while the chip is awake, then open again.
fn has_contact(limit_ms: u32) bool {
    for (0..limit_ms) |_| {
        if (!d0.get()) {
            wait_released();
            return true;
        }
        time.sleep_ms(1);
    }
    return false;
}

/// A sleep that the pin has to end starts only after a touch, so that a wire
/// without contact is not taken for a wake-up that fails. The chip is awake here.
fn await_contact() void {
    set_led(true);
    while (!has_contact(2000)) {
        print("No contact: touch D0 to GND again and again until the LED blinks.\r\n", .{});
        flush_console();
    }
}

/// Counts a sleep that no touch ended. Two touches within two seconds show that
/// some came during the sleep too.
fn missed(misses: *u32) bool {
    if (has_contact(1000) and has_contact(1000)) misses.* += 1;
    return misses.* >= 3;
}

fn pin_em2_trial(results: *Results) bool {
    wait_out_window();
    var misses: u32 = 0;
    var woken: u32 = 0;
    await_contact();
    print("Contact.\r\n", .{});
    while (woken < touches and misses < 3) {
        const woke = sleep(.em2, time.get_time_since_boot() + touch_limit_us, Idle{});
        if (woke.reason == .pin and woke.depth == .em2) woken += 1;
        if (woke.reason == .deadline) {
            if (missed(&misses)) break;
            await_contact();
        }
        wait_released();
    }
    results.line("Pins in EM2", woken == touches, "D0={d} wakes missed={d}", .{ woken, misses });
    return woken == touches;
}

/// D0 has to be open at the entry, and a touch can come at any time.
fn enter_em4_released(after_us: ?u64) power.Em4Error!noreturn {
    while (true) {
        wait_released();
        power.enter_em4(.{ .after_us = after_us }) catch |err|
            if (err != error.WakeActive) return err;
    }
}

/// `after_us` is only the way back for a touch that does not wake the chip.
fn enter_pin_em4(saved: *Record, after_us: ?u64) power.Em4Error!noreturn {
    saved.stage = @backingInt(if (after_us == null) Stage.pin_only_em4 else Stage.pin_em4);
    Memory.save(saved.*);
    await_contact();
    flush_console();
    return enter_em4_released(after_us);
}

/// An entry at the active level fails and leaves the running BURTC alone. The
/// pin is driven low, because the pull may be too weak for what the wire leads to,
/// and never high, because the wire may lead to GND.
fn wake_active_refused(results: *Results) void {
    // A character still in the console would refuse the entry first.
    flush_console();
    d0.wired_and(false, false, false);
    time.sleep_us(100);
    const before = p.BURTC.COMP.raw;
    const config_before = p.BURTC.CFG.raw;
    const running = @backingInt(p.BURTC.STATUS.read().RUNNING) != 0;
    const count = p.BURTC.CNT.raw;
    const wake_enable = p.BURTC.EM4WUEN.raw;
    const refusal: power.Em4Error = blk: {
        power.enter_em4(.{ .after_us = 20_000 }) catch |err| break :blk err;
    };
    d0.filtered_input(.up);
    time.sleep_ms(2);
    const untouched = p.BURTC.COMP.raw == before and p.BURTC.CFG.raw == config_before and
        running and @backingInt(p.BURTC.STATUS.read().RUNNING) != 0 and
        p.BURTC.CNT.raw > count and p.BURTC.EM4WUEN.raw == wake_enable;
    results.line("EM4 with D0 low", refusal == error.WakeActive and untouched, "refused={s} timer untouched={d}", .{ @errorName(refusal), @intFromBool(untouched) });
}

fn wake_pin_trial(results: *Results, saved: *Record) void {
    if (saved.stage == @backingInt(Stage.completed)) return;
    defer {
        set_led(false);
        finish_em4(saved, results);
    }
    const wake = power.em4_wake();
    const by_d0 = wake != null and wake.?.pins == 1 << 6;
    if (saved.stage == @backingInt(Stage.pin_only_em4)) {
        results.line("EM4 without a time", by_d0 and !wake.?.timed, "D0={d} event", .{@intFromBool(by_d0)});
        return;
    }
    if (saved.stage != @backingInt(Stage.pin_em4)) {
        if (!pin_em2_trial(results)) return;
    } else if (by_d0) {
        saved.touches += 1;
    } else if (wake == null or missed(&saved.misses)) {
        results.line("EM4", false, "D0={d} wakes missed={d}", .{ saved.touches, saved.misses });
        return;
    }
    if (saved.touches == touches) {
        results.line("EM4", true, "D0={d} wakes missed={d}", .{ saved.touches, saved.misses });
        wake_active_refused(results);
        saved.failures = results.failures;
    }
    enter_pin_em4(saved, if (saved.touches == touches) null else touch_limit_us) catch |err|
        results.line("EM4", false, "D0={d} wakes ({s})", .{ saved.touches, @errorName(err) });
}

/// The low 8 bits of the cycles that the core has slept (Armv8-M Architecture
/// Reference Manual, DWT_SLEEPCNT). CYCCNT goes on in EM1.
fn cycles_slept() u32 {
    const dwt = mz.cpu.peripherals.dwt;
    const slept_enable = 1 << 19; // DWT_CTRL.SLEEPEVTENA
    if (dwt.CTRL.raw & slept_enable == 0) dwt.CTRL.write_raw(dwt.CTRL.raw | slept_enable);
    const counter: *const volatile u32 = @ptrFromInt(0xe000_1010);
    return counter.* & 0xff;
}

fn really_asleep(results: *Results) void {
    const event = hal.field_mask(&p.EMU.IF, &.{"EM23WAKEUP"});
    hal.write_alias(&p.EMU.IF, .clear, event);
    var before = cycles_slept();
    time.sleep_us(1000);
    const awake_moved = cycles_slept() != before;
    var light = wait(.em1, 10_000);
    // The counter wraps, so one sleep could leave it as it was.
    var light_moved: u32 = 0;
    for (0..4) |index| {
        before = cycles_slept();
        const part = wait(.em1, @intCast(1000 + 137 * index));
        light_moved += @intFromBool(cycles_slept() != before);
        if (part.depth != .em1) light = part;
    }
    const light_flag = p.EMU.IF.raw & event != 0;
    const deep_at = clocks.cycles();
    const deep = wait(.em2, 20_000);
    const deep_cycles = clocks.cycles() -% deep_at;
    const deep_flag = p.EMU.IF.raw & event != 0;
    results.line("Really asleep", light.depth == .em1 and !awake_moved and light_moved >= 2 and !light_flag and deep.depth == .em2 and deep_flag and
        deep_cycles < 20_000 * (clocks.rates.cpu / 1_000_000), "EM1={d}/4 sleeps EM2={d} cycles wake={d} flag", .{ light_moved, deep_cycles, @intFromBool(deep_flag) });
}

fn time_trials(results: *Results) !void {
    try power.selftest.start_stopwatch();
    var max_error_us: u64 = 0;
    var pass = true;
    for ([_]u32{ power.min_deep_us + 500, 10_000, 1_000_000, 60_000_000 }) |interval| {
        if (interval == 60_000_000) {
            print("Time rate start\r\n", .{});
            flush_console();
        }
        const start = try power.selftest.sample_stopwatch();
        const wake = sleep(.em2, start.us + interval, Idle{});
        const finish = try power.selftest.sample_stopwatch();
        const elapsed = finish.us - start.us;
        const difference = stopwatch_error(start, finish);
        max_error_us = @max(max_error_us, difference);
        if (interval == 60_000_000) {
            print("Time rate end {d} us\r\n", .{elapsed});
            flush_console();
        }
        pass = pass and wake.depth == .em2 and wake.reason == .deadline and elapsed >= interval and difference <= 10;
    }
    const start = try power.selftest.sample_stopwatch();
    for (0..256) |_| {
        const wake = wait(.em2, 5000);
        pass = pass and wake.depth == .em2 and wake.reason == .deadline;
    }
    const finish = try power.selftest.sample_stopwatch();
    const drift = stopwatch_error(start, finish);
    results.line("Time", pass and drift <= 256 * 10, "max={d} us drift={d} us", .{ max_error_us, drift });
}

fn stopwatch_error(start: power.selftest.StopwatchSample, finish: power.selftest.StopwatchSample) u64 {
    const elapsed = finish.us - start.us;
    const ticks = finish.ticks -% start.ticks;
    const reference = (@as(u64, ticks) * 1_000_000 + 16_384) / 32_768;
    return @max(reference, elapsed) - @min(reference, elapsed);
}

fn limits(results: *Results) !void {
    var max_late: u64 = 0;
    var pass = true;
    const now = time.get_time_since_boot();
    pass = pass and sleep(.em1, now -| 1, Idle{}).depth == .awake;
    for ([_]u32{ power.min_light_us - 1, power.min_light_us, power.min_light_us + 1, power.min_deep_us - 1, power.min_deep_us, power.min_deep_us + 1 }) |duration| {
        const end = time.get_time_since_boot() + duration;
        const slept = sleep(.em2, end, Idle{});
        const after = time.get_time_since_boot();
        pass = pass and slept.reason == .deadline and after >= end;
        if (duration < power.min_deep_us) pass = pass and slept.depth != .em2;
        max_late = @max(max_late, after -| end);
    }
    try power.selftest.preset_sysrtc(0xffff_fff0);
    const wrapped = wait(.em2, 12_000);
    pass = pass and wrapped.reason == .deadline and wrapped.depth == .em2;
    const half: u64 = 1 << 31;
    for ([_]u64{ 1, 0 }) |parity| {
        for ([_]i32{ -1, 0, 1 }) |offset| {
            var epoch = time.get_time_since_boot() / half + 1;
            if (epoch & 1 != parity) epoch += 1;
            const stamp: u64 = @intCast(@as(i64, @intCast(epoch * half)) + offset);
            power.selftest.set_restore_trial(stamp);
            const woke = wait(.em2, 12_000);
            power.selftest.set_restore_trial(null);
            const after = time.get_time_since_boot();
            // Just before its half period, that interrupt can end the sleep.
            const reason_ok = woke.reason == .deadline or (offset == -1 and woke.reason == .interrupt);
            pass = pass and woke.depth == .em2 and reason_ok and
                after >= stamp and after -| stamp < 1000;
        }
    }
    results.line("Limits", pass and max_late <= power.max_overrun_us, "max={d} us late", .{max_late});
}

fn restore_trial(results: *Results) void {
    // The allocator helper reserves the live stack and guards it against
    // growth into the test span. The self-test allocates no heap objects.
    const free = mz.Allocator.heap(8192);
    for (free, 0..) |*cell, index| {
        const byte: *volatile u8 = cell;
        byte.* = @truncate(index ^ (index >> 8) ^ 0xa5);
    }
    var min_cycles: u32 = std.math.maxInt(u32);
    var max_cycles: u32 = 0;
    var min_hfxo: u32 = std.math.maxInt(u32);
    var max_hfxo: u32 = 0;
    var min_dpll: u32 = std.math.maxInt(u32);
    var max_dpll: u32 = 0;
    var min_restore: u32 = std.math.maxInt(u32);
    var max_restore: u32 = 0;
    var pass = true;
    for (0..16) |_| {
        const before = clocks.cycles();
        const slept = wait(.em2, 15_000);
        const cycles = clocks.cycles() -% before;
        min_cycles = @min(min_cycles, cycles);
        max_cycles = @max(max_cycles, cycles);
        min_restore = @min(min_restore, power.last_restore_us);
        max_restore = @max(max_restore, power.last_restore_us);
        min_hfxo = @min(min_hfxo, clocks.hfxo_cycles);
        max_hfxo = @max(max_hfxo, clocks.hfxo_cycles);
        min_dpll = @min(min_dpll, clocks.dpll_cycles);
        max_dpll = @max(max_dpll, clocks.dpll_cycles);
        pass = pass and slept.depth == .em2;
    }
    for (free, 0..) |*cell, index| {
        const byte: *const volatile u8 = cell;
        const expected: u8 = @truncate(index ^ (index >> 8) ^ 0xa5);
        pass = pass and byte.* == expected;
    }
    var clock_ppm: u64 = std.math.maxInt(u32);
    if (hal.clocks.gate_enabled(.burtc)) {
        const ticks = power.selftest.stopwatch_ticks();
        const cycles = clocks.cycles();
        time.sleep_us(100_000);
        const counted = clocks.cycles() -% cycles;
        const reference = @as(u64, power.selftest.stopwatch_ticks() -% ticks) * clocks.rates.cpu / 1024;
        const difference = @max(reference, counted) - @min(reference, counted);
        if (reference != 0) clock_ppm = difference * 1_000_000 / reference;
    }
    const scale = p.EMU.STATUS.read().VSCALE;
    const mux_ok = p.CMU.SYSCLKCTRL.read().CLKSEL == .HFRCODPLL and switch (clocks.selected.config.em01a) {
        .hfxo => p.CMU.EM01GRPACLKCTRL.read().CLKSEL == .HFXO,
        .dpll => p.CMU.EM01GRPACLKCTRL.read().CLKSEL == .HFRCODPLL,
        .fsrco => p.CMU.EM01GRPACLKCTRL.read().CLKSEL == .FSRCO,
    };
    const group_c_ok = switch (clocks.selected.config.em01c) {
        .hfxo => p.CMU.EM01GRPCCLKCTRL.read().CLKSEL == .HFXO,
        .dpll => p.CMU.EM01GRPCCLKCTRL.read().CLKSEL == .HFRCODPLL,
        .fsrco => p.CMU.EM01GRPCCLKCTRL.read().CLKSEL == .FSRCO,
    };
    results.line("Restore", pass and mux_ok and group_c_ok and scale == .VSCALE2 and clock_ppm < 12_000, "awake={d}..{d} cycles restore={d}..{d} us HFXO={d}..{d} cycles DPLL={d}..{d} cycles clock={d} ppm RAM={d} bytes VSCALE={d} level", .{ min_cycles, max_cycles, min_restore, max_restore, min_hfxo, max_hfxo, min_dpll, max_dpll, clock_ppm, free.len, @backingInt(scale) });
}

var interrupts: u32 = 0;
var change_pull: bool = false;

fn timer_interrupt() callconv(.c) void {
    hal.write_alias_bits(&capture.IF, .clear, &.{"CC0"});
    _ = @atomicRmw(u32, &interrupts, .Add, 1, .monotonic);
    if (change_pull) pull_pin.put(true);
    asm volatile ("dsb" ::: .{ .memory = true });
}

fn arm_timer2(comptime change: bool, us: u32) !void {
    const limit = deadline(1000);
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    hal.clocks.enable(.timer2);
    hal.clocks.gate_barrier();
    capture.EN.write_raw(0);
    if (!clocks.wait_bits(&capture.EN, &.{"DISABLING"}, false, limit)) return error.Timeout;
    const prescale = hal.clocks.kernel_clock(.timer2).source_hz / 1_000_000;
    capture.CFG.write(hal.register_value(&capture.CFG, .{ .PRESC = prescale - 1, .OSMEN = 1 }));
    const cc = &capture.CC[0];
    cc.CFG.write(hal.register_value(&cc.CFG, .{ .MODE = .OUTPUTCOMPARE }));
    capture.EN.write(hal.register_value(&capture.EN, .{ .EN = 1 }));
    capture.TOP.write_raw(us + 2);
    cc.OC.write_raw(us);
    capture.CNT.write_raw(0);
    capture.IEN.write(hal.register_value(&capture.IEN, .{ .CC0 = 1 }));
    hal.write_alias_bits(&capture.IF, .clear, &.{"CC0"});
    @atomicStore(u32, &interrupts, 0, .monotonic);
    change_pull = change;
    mz.cpu.interrupt.clear_pending(.TIMER2);
    mz.cpu.interrupt.enable(.TIMER2);
    capture.CMD.write(hal.register_value(&capture.CMD, .{ .START = 1 }));
}

fn burtc_interrupt() callconv(.c) void {
    hal.write_alias_bits(&p.BURTC.IF, .clear, &.{"COMP"});
    _ = @atomicRmw(u32, &interrupts, .Add, 1, .monotonic);
    mz.cpu.dsb();
}

fn lost_wake_trials(results: *Results) !void {
    var observed: u32 = 0;
    for (1..101) |delay| {
        try arm_timer2(false, @intCast(delay));
        const stop = time.get_time_since_boot() + 2000;
        const woke = power.sleep(.em1, stop, Guard{}) catch @panic("Invalid sleep context");
        const count = @atomicLoad(u32, &interrupts, .monotonic);
        if ((woke.reason == .ready or woke.reason == .interrupt) and count == 1) observed += 1;
    }
    var low_frequency: u32 = 0;
    var deep_wakes: u32 = 0;
    for (1..9) |ticks| {
        @atomicStore(u32, &interrupts, 0, .monotonic);
        try power.selftest.start_interrupt_trial(@intCast(ticks));
        const woke = power.sleep(.em2, time.get_time_since_boot() + 30_000, Guard{}) catch @panic("Invalid sleep context");
        power.selftest.stop_interrupt_trial();
        if ((woke.reason == .ready or woke.reason == .interrupt) and
            @atomicLoad(u32, &interrupts, .monotonic) == 1)
        {
            low_frequency += 1;
            if (woke.depth == .em2) deep_wakes += 1;
        }
    }
    results.line("Lost wake-ups", observed == 100 and low_frequency == 8 and deep_wakes != 0, "TIMER2={d}/100 events BURTC={d}/8 events EM2={d} wakes", .{ observed, low_frequency, deep_wakes });
}

/// LETIMER0 counts in EM2 and drives a pin of port A or B there: one low to
/// high edge after `ticks` of 32 kHz (RM §18.7, §18.12). Its interrupt stays off.
fn raise_pull_pin_after(ticks: u32) !void {
    const limit = deadline(2000);
    const letimer = p.LETIMER0;
    const route = &p.GPIO.LETIMERROUTE;
    hal.write_alias_bits(&p.CMU.CLKEN0, .set, &.{"LETIMER0"});
    hal.clocks.gate_barrier();
    letimer.CTRL.write(hal.register_value(&letimer.CTRL, .{ .REPMODE = .ONESHOT, .UFOA0 = .TOGGLE }));
    letimer.EN.write(hal.register_value(&letimer.EN, .{ .EN = 1 }));
    letimer.CNT.write_raw(ticks);
    letimer.REP0.write_raw(1);
    if (!clocks.wait_bits(&letimer.SYNCBUSY, &.{ "CNT", "REP0" }, false, limit)) return error.Timeout;
    route.OUT0ROUTE.write(hal.register_value(&route.OUT0ROUTE, .{ .PORT = @backingInt(pull_pin.port), .PIN = pull_pin.index }));
    route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{ .OUT0PEN = 1 }));
    pull_pin.output(false);
    letimer.CMD.write(hal.register_value(&letimer.CMD, .{ .START = 1 }));
    if (!clocks.wait_bits(&letimer.SYNCBUSY, &.{"START"}, false, limit)) return error.Timeout;
}

fn release_pull_pin() void {
    pull_pin.filtered_input(.down);
    p.GPIO.LETIMERROUTE.ROUTEEN.write_raw(0);
    // Disabling with a write under way is a bus fault (RM §4.2.4.4.5).
    if (p.LETIMER0.SYNCBUSY.raw == 0) p.LETIMER0.EN.write_raw(0);
}

fn pin_em2_wake() !u64 {
    defer release_pull_pin();
    try raise_pull_pin_after(1638);
    const start = time.get_time_since_boot();
    const woke = sleep(.em2, start + 1_000_000, Idle{});
    const slept = time.get_time_since_boot() - start;
    if (woke.reason != .pin or woke.depth != .em2) return error.NoPinWake;
    return slept;
}

fn pins_trial(results: *Results) void {
    xiao.quiet_pins();
    pull_pin.put(false);
    arm_timer2(true, 50) catch |err| {
        results.line("Pins", false, "0 events ({s})", .{@errorName(err)});
        return;
    };
    const pin_wake = power.sleep(.em1, time.get_time_since_boot() + 5000, Idle{}) catch @panic("Invalid sleep context");
    const pull_changed = pull_pin.get() and pin_wake.reason == .interrupt;
    pull_pin.put(false);
    const quiet = !xiao.antenna_power.get() and !xiao.battery_enable.get() and
        p.GPIO.P1.MODEL.read().MODE5 == .PUSHPULL and p.GPIO.P3.MODEL.read().MODE3 == .PUSHPULL and
        p.GPIO.P3.MODEL.read().MODE5 == .PUSHPULL and p.GPIO.P3.DOUT.raw & (1 << 5) == 0 and
        p.GPIO.P2.MODEH.read().MODE0 == .DISABLED and p.GPIO.P2.DOUT.raw & (1 << 8) == 0;
    const em2_us = pin_em2_wake() catch |err| {
        results.line("Pins", false, "EM2 ({s})", .{@errorName(err)});
        return;
    };
    // 1638 ticks are 50 ms.
    const on_time = em2_us >= 49_000 and em2_us <= 53_000;
    results.line("Pins", quiet and pull_changed and on_time, "EM1={d} event EM2={d} us", .{ @intFromBool(pull_changed), em2_us });
}

fn sfdp(device: *SPI.Device(xiao.flash_cs)) ![4]u8 {
    const target = deadline(20_000);
    const command = [_]u8{ 0x5a, 0, 0, 0, 0 };
    var bytes: [4]u8 = undefined;
    try device.connect(target);
    defer device.disconnect();
    try device.writev_then_readv(&.{&command}, &.{&bytes}, target);
    return bytes;
}

const flash_pattern: u32 = 0x4d47_3234;

fn drivers_trial(results: *Results) !void {
    var spi: SPI = .{};
    try spi.init(1_000_000);
    defer spi.deinit() catch @panic("SPI teardown");
    var dev = try SPI.Device(xiao.flash_cs).init(&spi, .{ .max_hz = 1_000_000, .setup_us = 1, .hold_us = 1 });
    for (0..8) |index| {
        print("Drivers UART {d} before\r\n", .{index});
        const slept = wait(.em2, 10_000);
        if (slept.depth != .em2 or slept.reason != .deadline) return error.NoDeepSleep;
        print("Drivers UART {d} after\r\n", .{index});
    }
    const spi_before = try sfdp(&dev);
    const spi_config = p.EUSART1.CFG0.raw;
    const marker: *const volatile u32 = &flash_pattern;
    const flash_before = marker.*;

    var i2c: I2C = .{};
    _ = try i2c.init(.{ .rise_ns = 1000, .fall_ns = 300 });
    defer i2c.deinit() catch @panic("I2C teardown");
    const i2c_before = p.I2C0.CLKDIV.raw;

    var adc: hal.adc.Adc(null) = .{};
    try adc.init(deadline(200));
    defer adc.deinit() catch @panic("IADC teardown");
    const adc_before = try adc.sample(.avdd_div4, deadline(200));

    var pwm: Pwm = .{};
    _ = try pwm.configure_pwm(10, .{ 5000, 0, 0 }, deadline(1000));
    defer pwm.deinit() catch @panic("PWM teardown");
    try pwm.start_pwm(deadline(1000));
    const pwm_sleep = wait(.em2, 10_000);
    _ = try pwm.stop(deadline(1000));

    try hal.se.init();
    const entry = vector.multiplications[0];
    const point: hal.se.Point = .{ .x = entry.peer.x, .y = entry.peer.y };
    flush_console();
    try hal.se.start_multiply(&entry.scalar, &point);
    const slept = power.sleep(.em2, time.get_time_since_boot() + 50_000, Idle{}) catch @panic("Invalid sleep context");
    const answer = try hal.se.poll();
    const shared_ok = if (answer) |result| result == .point and
        std.mem.eql(u8, &result.point.x, &entry.shared_x) else false;
    if (answer == null) hal.se.cancel();

    const spi_after = try sfdp(&dev);
    const adc_after = try adc.sample(.avdd_div4, deadline(200));
    const adc_delta = @max(adc_after, adc_before) - @min(adc_after, adc_before);
    const i2c_held = i2c_before == p.I2C0.CLKDIV.raw;
    const ok = pwm_sleep.depth == .em1 and pwm_sleep.held_by == .peripheral and pwm_sleep.held_by.peripheral == .TIMER0 and
        slept.depth == .em2 and shared_ok and std.mem.eql(u8, &spi_before, "SFDP") and std.mem.eql(u8, &spi_after, &spi_before) and
        p.EUSART1.CFG0.raw == spi_config and adc_delta < 128 and i2c_held and marker.* == flash_before and flash_before == flash_pattern;
    results.line("Drivers", ok, "IADC={d}..{d} counts I2C={d} divider SPI={d} bytes flash=0x{x} word", .{ adc_before, adc_after, i2c_before, spi_after.len, marker.* });
}

fn watchdog_trial(results: *Results) !void {
    const watchdog = hal.watchdog;
    const period = try watchdog.start(300_000, deadline(10_000));
    defer watchdog.stop(deadline(10_000)) catch @panic("Watchdog teardown");
    const reserve = power.max_overrun_us + watchdog.sync_margin_us + 1000;
    if (period.min_us <= reserve) return error.WatchdogTooShort;
    var both = true;
    inline for (.{ power.Mode.em1, .em2 }) |mode| {
        for (0..8) |_| {
            flush_console();
            const fed_at = time.get_time_since_boot();
            try watchdog.feed(deadline(watchdog.sync_margin_us));
            const slept = sleep(mode, fed_at + period.min_us - reserve, Idle{});
            both = both and slept.reason == .deadline and slept.depth == if (mode == .em1) power.Depth.em1 else .em2;
        }
    }
    results.line("Watchdog", both, "16 periods minimum={d} us", .{period.min_us});
}

fn watchdog_reset_trial(results: *Results, saved: *Record) void {
    const watchdog = hal.watchdog;
    if (saved.stage == @backingInt(Stage.watchdog)) {
        results.line("Watchdog", watchdog.caused_reset(), "cause=0x{x} flags", .{power.reset_cause});
        saved.stage = @backingInt(Stage.completed);
        Memory.save(saved.*);
        return;
    }
    if (saved.stage == @backingInt(Stage.completed)) return;
    wait_out_window();
    const mode: power.Mode = if (variant == .watchdog_em1) .em1 else .em2;
    const expected: power.Depth = if (mode == .em1) .em1 else .em2;
    flush_console();
    const period = watchdog.start(300_000, deadline(10_000)) catch |err| {
        results.line("Watchdog", false, "0 us ({s})", .{@errorName(err)});
        return;
    };
    power.selftest.start_interrupt_trial(16) catch |err| {
        watchdog.stop(deadline(10_000)) catch @panic("Watchdog teardown");
        results.line("Watchdog", false, "not run ({s})", .{@errorName(err)});
        return;
    };
    const admission = wait(mode, 50_000);
    power.selftest.stop_interrupt_trial();
    if (admission.depth != expected or admission.reason != .interrupt) {
        watchdog.stop(deadline(10_000)) catch @panic("Watchdog teardown");
        results.line("Watchdog", false, "not run (depth {s})", .{@tagName(admission.depth)});
        return;
    }
    saved.stage = @backingInt(Stage.watchdog);
    Memory.save(saved.*);
    _ = wait(mode, period.max_us + 20_000);
    watchdog.stop(deadline(10_000)) catch @panic("Watchdog teardown");
    saved.stage = @backingInt(Stage.completed);
    Memory.save(saved.*);
    results.line("Watchdog", false, "{d} us without reset", .{period.max_us});
}

fn probe_trial(results: *Results) void {
    const before = time.get_time_since_boot();
    power.enter_em4(.{ .after_us = 100_000 }) catch |err| {
        const returned = time.get_time_since_boot();
        time.sleep_us(1000);
        const elapsed = returned -| before;
        const resumed = time.get_time_since_boot() -| returned;
        results.line("EM4 with a probe attached", err == error.DebuggerAttached and resumed >= 1000, "return={d} us awake={d} us ({s})", .{ elapsed, resumed, @errorName(err) });
    };
}
