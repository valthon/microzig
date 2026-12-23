//! H2 native USB bench. Reopen after every detach or reset. Send S once at
//! ARMED?, then USJ? and ACK <nonce> after each sleep or reset.
//! The light-test summary includes the ROM rate check from the first (96 MHz)
//! timer sleep: "SELFTEST sleep_h2_light rom_rate: PASS|FAIL before=<n> after=<n>".
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const sleep = hal.sleep;
const usj = hal.usb_serial_jtag;
const console = @import("sleep_h2_console.zig");
const p = microzig.chip.peripherals;
const stage = @import("sleep_test_options").stage;
const Periods = @TypeOf(hal.clocks.calibrate_lp() catch unreachable);
const csr = microzig.cpu.csr;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .logFn = usj.logger.log,
    .log_level = .info,
});

comptime {
    _ = microzig.export_startup();
}

// H2 TRM v1.2 §§4.3, 11.6; retained LP SRAM, separate from the HAL marks.
const marker: *volatile [4]u32 = @ptrFromInt(0x5000_00a0);
const tag: u32 = 0x4832_5300 + @as(u32, stage);
const test_name = switch (stage) {
    1 => "sleep_h2_light",
    2 => "sleep_h2_deep",
    3 => "sleep_h2_guard",
    else => @compileError("Unknown H2 sleep test"),
};

const RomRate = struct { before: u32, after: u32, ok: bool };

fn report(result: bool, rom_rate: ?RomRate) noreturn {
    while (true) {
        var pass: usize = @intFromBool(result);
        var fail_count: usize = @intFromBool(!result);
        if (rom_rate) |rate| {
            pass += @intFromBool(rate.ok);
            fail_count += @intFromBool(!rate.ok);
            std.log.info("SELFTEST {s} rom_rate: {s} before={d} after={d}", .{
                test_name, if (rate.ok) "PASS" else "FAIL", rate.before, rate.after,
            });
        }
        std.log.info("SELFTEST {s} DONE pass={d} fail={d}", .{ test_name, pass, fail_count });
        hal.rom.delay_us(3_000_000);
    }
}

fn fail(err: anyerror) noreturn {
    std.log.err("SELFTEST {s} {s}", .{ test_name, @errorName(err) });
    report(false, null);
}

var probe_ok = true;
var pll_rows: u8 = 0;
fn probe(row: sleep.RegisterProbe) void {
    // IDF v6.1.1 H2 pmu_param.{c,h}, pmu_struct.h fields 29 and 30.
    const pll: u32 = 0x6000_0000;
    const active = std.mem.eql(u8, row.name, "HP_ACTIVE_HP_CK_POWER");
    const sleeping = std.mem.eql(u8, row.name, "HP_SLEEP_HP_CK_POWER");
    if (!active and !sleeping) return;
    const expected: u32 = if (active) pll else 0;
    probe_ok = probe_ok and (row.mask & pll == pll) and (row.would_write & pll == expected);
    pll_rows += 1;
    std.log.info("SELFTEST {s} {s} {s} current=0x{x} proposed=0x{x}", .{
        test_name, row.phase, row.name, row.current, row.would_write,
    });
}

fn read_flash() u32 {
    const value: *const volatile u32 = &flash_word;
    return value.*;
}

const flash_word: u32 = 0x419e_ab53;

const SavedClocks = struct {
    frequencies: hal.clocks.Frequencies,
    mspi: u32,
    mspi_div: u32,
    crypto: @FieldType(@TypeOf(p.PCR.SEC_CONF.read()), "SEC_CLK_SEL"),

    fn capture() error{ReadClocks}!SavedClocks {
        return .{
            .frequencies = hal.clocks.read_frequencies() orelse return error.ReadClocks,
            .mspi = p.PCR.MSPI_CONF.raw,
            .mspi_div = p.PCR.MSPI_CLK_CONF.raw,
            .crypto = p.PCR.SEC_CONF.read().SEC_CLK_SEL,
        };
    }

    fn verify(self: SavedClocks, d: sleep.Diagnostics) !void {
        if (d.restore_order != sleep.Diagnostics.complete_restore_order) return error.RestoreOrder;
        if (!std.meta.eql(self, try SavedClocks.capture())) return error.ClockRestore;
        if (read_flash() != 0x419e_ab53) return error.FlashRestore;
    }
};

fn light_test(periods: Periods, attachment: *usj.Attachment, us: u32, rom_rate: ?*?RomRate) !void {
    const before = try SavedClocks.capture();
    var canary = hal.rng.random_u32();
    const retained: *volatile u32 = &canary;
    const expected = retained.*;
    var d: sleep.Diagnostics = .{};
    const delay = Periods.cycles(periods.slow, us);
    std.log.info("SELFTEST {s} timer hz={d} ticks={d}", .{ test_name, before.frequencies.cpu_clk_freq, delay });

    // Disconnect requires interrupts masked from begin() through finish().
    const usb_cs = microzig.interrupt.enter_critical_section();
    const usb = usj.Disconnect.begin(.{ .attachment = attachment }) catch |err| switch (err) {};
    const config: sleep.Config = .{ .timer_ticks = delay, .bench = .{ .watchdog_runs = true }, .diagnostics = &d };
    const result = if (rom_rate) |rate| probe_rate: {
        const rom = hal.rom.functions;
        const real_rate = rom.ets_get_cpu_frequency();
        const sentinel = real_rate + 1;
        rom.ets_update_cpu_frequency(sentinel);
        const wake = sleep.enter_light_sleep(config);
        const after = rom.ets_get_cpu_frequency();
        rom.ets_update_cpu_frequency(real_rate);
        rate.* = .{
            .before = sentinel,
            .after = after,
            .ok = if (wake) |cause| cause.raw == 16 and after == sentinel else |_| false,
        };
        break :probe_rate wake;
    } else sleep.enter_light_sleep(config);
    const reset = usb.finish();
    usb_cs.leave();
    try console.check_usb();
    const cause = try result;

    const elapsed = d.terminal_tick -% d.entry_tick;
    const setup = d.request_tick -% d.entry_tick;
    const request_to_terminal = d.terminal_tick -% d.request_tick;
    const interval_us = (@as(u64, request_to_terminal) * periods.slow) >> 19;
    const active_us = d.active_cycles / 32;
    std.log.info("SELFTEST {s} wake=0x{x} reject=0x{x} request_ticks={d} active_us={d} interval_us={d} usb_reset={?}", .{
        test_name, d.wake, d.reject, request_to_terminal, active_us, interval_us, reset,
    });
    if (cause.raw != 16 or elapsed * 100 < @as(u64, delay) * 99 or elapsed * 100 > @as(u64, delay) * 120)
        return error.TimerWake;
    if (setup > Periods.cycles(periods.slow, 30_000)) return error.SetupTime;
    if (active_us == 0 or interval_us < @as(u64, active_us) + 1000 or @as(u64, active_us) * 10 > interval_us)
        return error.CpuDidNotStop;
    try before.verify(d);
    if (retained.* != expected) return error.RamRestore;
}

const driven_pin = 10;
const unrelated_pin = 11;
const driven_mask: u32 = 1 << driven_pin;
const unrelated_mask: u32 = 1 << unrelated_pin;

fn drive_pad(pin: u5, level: u1) !void {
    const pad = hal.gpio.num(pin);
    pad.put(level);
    pad.apply(.{ .input_enable = true, .output_enable = true });
    if (pad.read() != level) return error.PadLoopback;
}

fn reject_test(periods: Periods, attachment: *usj.Attachment) !void {
    const before = try SavedClocks.capture();
    try drive_pad(driven_pin, 1);
    defer hal.gpio.num(driven_pin).put(0);
    p.GPIO.STATUS_W1TS.write(.{ .STATUS_W1TS = unrelated_mask });
    defer p.GPIO.STATUS_W1TC.write(.{ .STATUS_W1TC = unrelated_mask });
    var d: sleep.Diagnostics = .{};
    std.log.info("SELFTEST {s} reject hz={d}", .{ test_name, before.frequencies.cpu_clk_freq });
    // Disconnect requires interrupts masked from begin() through finish().
    const usb_cs = microzig.interrupt.enter_critical_section();
    const usb = usj.Disconnect.begin(.{ .attachment = attachment }) catch |err| switch (err) {};
    const result = sleep.enter_light_sleep(.{
        .timer_ticks = Periods.cycles(periods.slow, 500_000),
        .digital_gpio = .{ .pin = driven_pin, .level = 1 },
        .bench = .{ .watchdog_runs = true },
        .diagnostics = &d,
    });
    const reset = usb.finish();
    usb_cs.leave();
    try console.check_usb();
    std.log.info("SELFTEST {s} reject=0x{x} gpio=0x{x} usb_reset={?}", .{ test_name, d.reject, d.raw_gpio, reset });
    if (result != error.Rejected or d.reject & 4 == 0) return error.GpioReject;
    try verify_gpio_cleanup(d.raw_gpio);
    try before.verify(d);
}

fn verify_gpio_cleanup(raw: u32) !void {
    const cfg = p.GPIO.PIN10.read();
    const late = p.GPIO.STATUS.read().INTERRUPT;
    if (cfg.INT_TYPE != 0 or cfg.WAKEUP_ENABLE != 0 or cfg.INT_ENA != 0) return error.GpioDetector;
    if (raw & (driven_mask | unrelated_mask) != (driven_mask | unrelated_mask) or
        late & (driven_mask | unrelated_mask) != unrelated_mask)
        return error.GpioLatchCleanup;
}

fn boot_test(periods: Periods, attachment: *usj.Attachment) !void {
    var config: sleep.Config = .{ .timer_ticks = Periods.cycles(periods.slow, 2_000_000) };
    if (stage == 3) {
        config.timer_ticks = Periods.cycles(periods.slow, 10_000_000);
        config.bench = .{ .reset_ticks = Periods.cycles(periods.slow, 3_000_000) };
    }
    std.log.info("SELFTEST {s} reset expected", .{test_name});
    usj.logger.flush(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(150))) catch {
        // Keep the reset or sleep test bounded with no host reading.
    };
    const start = sleep.rtc_ticks();
    marker[2] = @truncate(start);
    marker[3] = @truncate(config.timer_ticks.?);
    marker[0] = tag;
    marker[1] = ~tag;
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    // Disconnect requires interrupts masked from begin() through finish().
    const usb_cs = microzig.interrupt.enter_critical_section();
    const usb = usj.Disconnect.begin(.{ .attachment = attachment }) catch |err| switch (err) {};
    const result = if (stage == 2) sleep.enter_deep_sleep(config) else sleep.enter_light_sleep(config);
    marker[0] = 0;
    marker[1] = 0;
    _ = usb.finish();
    usb_cs.leave();
    try console.check_usb();
    _ = result catch |err| return err;
    return error.UnexpectedReturn;
}

pub fn main() void {
    const boot = sleep.wake_cause();
    const armed = marker[0] == tag and marker[1] == ~tag;
    const start = marker[2];
    const delay = marker[3];
    marker[0] = 0;
    marker[1] = 0;
    const guard = hal.wdt.H2_SleepGuard.take_recovery();
    hal.rom.delay_us(1_500_000);
    if (stage == 1 and guard != null) {
        console.check_usb() catch |err| fail(err);
        std.log.err("SELFTEST {s} recovery={?}", .{ test_name, guard });
        fail(error.SleepGuardReset);
    }
    if (stage != 1 and (armed or boot.reset == .deep_sleep or guard != null)) {
        console.check_usb() catch |err| fail(err);
        const elapsed = @as(u32, @truncate(sleep.rtc_ticks())) -% start;
        const ok = if (stage == 2)
            armed and boot.reset == .deep_sleep and boot.wake.raw == 16 and guard == null and elapsed >= delay
        else
            armed and boot.reset == .rtc_watchdog and boot.wake.raw == 0 and guard != null and guard.?.milestone == @backingInt(sleep.RestoreStage.requested);
        std.log.info("SELFTEST {s} reset=0x{x} wake=0x{x} armed={} guard={?} elapsed={d} target={d}", .{
            test_name, @backingInt(boot.reset), boot.wake.raw, armed, guard, elapsed, delay,
        });
        report(ok, null);
    }

    var attachment: usj.Attachment = .{};
    _ = usj.wait_for_host(.from_ms(1000), &attachment);
    console.wait_for_arm();
    if (stage == 1) {
        const periods = sleep.probe_registers(probe) catch |err| fail(err);
        if (!probe_ok or pll_rows != 3) fail(error.PmuPlan);
        if (sleep.enter_light_sleep(.{}) != error.NoWakeSource) fail(error.EmptyWake);
        csr.mpcmr.write(.{});
        csr.mpcer.write(.{ .cycle = 1 });
        csr.mpccr.write_raw(0);
        csr.mpcmr.write(.{ .count_en = 1 });
        const hz = [_]u32{ 96_000_000, 8_000_000, 16_000_000, 64_000_000 };
        const us = [_]u32{ 250_000, 100_000, 250_000, 500_000 };
        var rom_rate: ?RomRate = null;
        const passed = run_light_tests: {
            for (hz, us, 0..) |frequency, duration, i| {
                (hal.clocks.Config.init(frequency) catch |err| fail(err)).apply();
                light_test(periods, &attachment, duration, if (i == 0) &rom_rate else null) catch |err| {
                    std.log.err("SELFTEST {s} {s}", .{ test_name, @errorName(err) });
                    break :run_light_tests false;
                };
                reject_test(periods, &attachment) catch |err| {
                    std.log.err("SELFTEST {s} {s}", .{ test_name, @errorName(err) });
                    break :run_light_tests false;
                };
            }
            break :run_light_tests true;
        };
        report(passed, rom_rate);
    }
    const periods = hal.clocks.calibrate_lp() catch |err| fail(err);
    boot_test(periods, &attachment) catch |err| fail(err);
}
