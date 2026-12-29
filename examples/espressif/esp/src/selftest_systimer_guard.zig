//! No wiring or radio peer. The two builds use 1 kHz and 1 Hz scheduler ticks.
//! The receive case is promiscuous, with hardware ACKs disabled.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const microzig = bench.microzig;
const hal = bench.hal;
const csr = microzig.cpu.csr;
const scheduler = hal.rtos;
const systimer = hal.systimer;
const guard = hal.systimer_guard;
const sleep = hal.clocks.sleep;
const p = microzig.chip.peripherals;
const tick_hz = @import("systimer_guard_options").tick_hz;
const tick_alarm: systimer.Alarm = .alarm0;
const aux_alarm: systimer.Alarm = .alarm1;
pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const esp_ieee802154_portable: hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
pub const microzig_options: microzig.Options = opts: {
    var options = bench.options();
    options.hal.systimer_guard = .on;
    options.hal.rtos.tick_freq = .from_hz(tick_hz);
    break :opts options;
};

comptime {
    bench.export_startup();
}

var skip_next: bool = false;
var fail_next_restore: bool = false;
var first_attempt: ?u32 = null;
var snapshot_cycles: u32 = 0;
var service_cycles: u32 = 0;
var span_ticks: u52 = 0;
var measure_healthy: bool = false;

pub const esp_systimer_guard_bench = struct {
    pub inline fn cycles() u32 {
        return csr.mpccr.read_raw();
    }

    pub inline fn skip_bracket() bool {
        defer skip_next = false;
        return skip_next;
    }

    pub inline fn bracket(start: u32, samples: anytype) void {
        if (first_attempt == null) first_attempt = start;
        if (!measure_healthy) return;
        if (samples.unit0_before == guard.missing_sample or samples.unit1_before == guard.missing_sample or
            samples.unit0_after == guard.missing_sample or samples.unit1_after == guard.missing_sample) return;
        const a: u52 = @truncate(samples.unit0_before);
        const b: u52 = @truncate(samples.unit1_before);
        const c: u52 = @truncate(samples.unit0_after);
        const d: u52 = @truncate(samples.unit1_after);
        span_ticks = @max(span_ticks, c -% a, d -% b);
        snapshot_cycles = @max(snapshot_cycles, @This().cycles() -% start);
    }

    pub inline fn service(start: u32) void {
        if (measure_healthy) service_cycles = @max(service_cycles, @This().cycles() -% start);
    }

    pub fn fail_restore() bool {
        defer fail_next_restore = false;
        return fail_next_restore;
    }
};
const cycles = esp_systimer_guard_bench.cycles;

const Case = struct {
    name: []const u8,
    ok: bool = false,
    first_us: u32 = 0,
    repair_us: u32 = 0,
    error_ticks: u52 = 0,
    time_error_us: u64 = 0,
    target_delta: u52 = 0,
    hardware_delta: u52 = 0,
    tick_delta: u64 = 0,
    elapsed_us: u32 = 0,
};
var results: [15]Case = undefined;
var case_count: usize = 0;
var cpu_mhz: u32 = 0;

fn result(name: []const u8) *Case {
    const slot = &results[case_count];
    case_count += 1;
    slot.* = .{ .name = name };
    return slot;
}

fn wait_us(us: u32) void {
    const start = cycles();
    while (cycles() -% start < us * cpu_mhz) {}
}

fn tick_count() u64 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return scheduler.now_ticks();
}

fn pending(alarm: systimer.Alarm) bool {
    const bits = p.SYSTIMER.INT_RAW.read();
    return switch (alarm) {
        .alarm0 => bits.TARGET0_INT_RAW != 0,
        .alarm1 => bits.TARGET1_INT_RAW != 0,
        .alarm2 => bits.TARGET2_INT_RAW != 0,
    };
}

const Injection = struct {
    original: u52,
    at: u32,
    ticks: u64,
    target: u52,
    time_us: u64,
    frozen: bool,
};

fn tick_target() u52 {
    // SYSTIMER target read-back registers expose the loaded compare
    // (C6 TRM v1.2 §13.4.2). The caller masks scheduler updates.
    const hi: u20 = p.SYSTIMER.REAL_TARGET0_HI.read().TARGET0_HI_RO;
    return (@as(u52, hi) << 32) | p.SYSTIMER.REAL_TARGET0_LO.read().TARGET0_LO_RO;
}

fn inject(unit: systimer.Unit, wait_pending: bool, miss: bool) ?Injection {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (wait_pending) {
        const start = cycles();
        while (!pending(tick_alarm)) {
            if (cycles() -% start >= (1_000_000 / tick_hz + 20_000) * cpu_mhz) return null;
        }
    } else if (pending(tick_alarm)) return null;

    const before = hal.time.get_time_since_boot();
    const original = unit.try_read() catch return null;
    // With either build, waiting for boot to finish sets a bit large
    // enough to defer the original compare beyond an LP watchdog interval.
    if (original < 1 << 20) return null;
    const loss: u52 = @as(u52, 1) << @as(u6, @intCast(51 - @clz(original)));
    const at = cycles();
    guard.inject_load(unit, original & ~loss);
    first_attempt = null;
    skip_next = miss;
    return .{
        .original = original,
        .at = at,
        .ticks = scheduler.now_ticks(),
        .target = tick_target(),
        .time_us = before.to_us(),
        .frozen = hal.time.get_time_since_boot().to_us() >= before.to_us(),
    };
}

fn loss_case(name: []const u8, unit: systimer.Unit, wait_pending: bool, miss: bool) void {
    measure_loss(result(name), unit, wait_pending, miss);
}

fn measure_loss(out: *Case, unit: systimer.Unit, wait_pending: bool, miss: bool) void {
    const i = @backingInt(unit);
    const repairs = guard.status().repairs[i];
    const injected = inject(unit, wait_pending, miss) orelse again: {
        if (wait_pending) return;
        wait_us(200);
        break :again inject(unit, false, miss) orelse return;
    };
    var checked: u32 = undefined;
    while (true) {
        // Read the time last: the guard can run between the two reads, and
        // the repair would then look older than its first attempt.
        const repaired = guard.status().repairs[i] != repairs;
        checked = cycles();
        if (repaired) break;
        if (checked -% injected.at >= 120_000 * cpu_mhz) return;
    }
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        out.first_us = ((first_attempt orelse return) -% injected.at) / cpu_mhz;
    }
    out.repair_us = (checked -% injected.at) / cpu_mhz;
    const measured = unit.try_read() catch return;
    const wall_ticks = @as(u52, cycles() -% injected.at) * 16 / cpu_mhz;
    out.hardware_delta = measured -% injected.original;
    const err: i52 = @bitCast(out.hardware_delta -% wall_ticks);
    out.error_ticks = @abs(err);
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        out.tick_delta = scheduler.now_ticks() -% injected.ticks;
        out.target_delta = tick_target() -% injected.target;
    }
    const elapsed = hal.time.get_time_since_boot().to_us() -| injected.time_us;
    out.elapsed_us = (cycles() -% injected.at) / cpu_mhz;
    out.time_error_us = @max(elapsed, out.elapsed_us) - @min(elapsed, out.elapsed_us);
    const target_matches_ticks = out.target_delta == out.tick_delta * (16_000_000 / tick_hz);
    out.ok = injected.frozen and out.error_ticks < 1024 and out.time_error_us < 80 and
        target_matches_ticks and (!wait_pending or out.tick_delta != 0) and out.first_us <= out.repair_us and
        out.first_us < 40_000 and out.tick_delta <= @as(u64, out.repair_us) * tick_hz / 1_000_000 + 2 and
        (!miss or out.repair_us > out.first_us + 5000);
}

fn armed_alarm() void {
    const out = result("armed_alarm_after_load");
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const before = systimer.Unit.unit1.try_read() catch return;
    const start = cycles();
    aux_alarm.set_enabled(false);
    aux_alarm.set_unit(.unit1);
    aux_alarm.set_mode(.target);
    aux_alarm.set_target(before +% 16_000);
    aux_alarm.clear_interrupt();
    aux_alarm.set_enabled(true);
    defer {
        aux_alarm.set_enabled(false);
        aux_alarm.clear_interrupt();
        // Leave the scheduler's unit at its original epoch.
        guard.inject_load(.unit1, before +% @as(u52, cycles() -% start) * 16 / cpu_mhz);
    }
    if (pending(aux_alarm)) return;
    guard.inject_load(.unit1, before +% 32_000);
    while (!pending(aux_alarm) and cycles() -% start < cpu_mhz * 100) {}
    out.elapsed_us = (cycles() -% start) / cpu_mhz;
    out.ok = pending(aux_alarm);
}

var slept_until: u32 = 0;
fn sleeper() void {
    scheduler.sleep(.from_ticks(2));
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    slept_until = cycles();
}

fn measure_sleep(allocator: std.mem.Allocator) void {
    const out = result("scheduler_sleep");
    const start = cycles();
    const first_tick = tick_count();
    const task = scheduler.spawn(allocator, sleeper, .{}, .{ .priority = .highest }) catch return;
    while (true) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (slept_until != 0) break;
        if (cycles() -% start > cpu_mhz * (4_000_000 / tick_hz + 100_000)) {
            scheduler.detach_task(task);
            return;
        }
    }
    scheduler.wait_and_free(allocator, task);
    out.elapsed_us = (slept_until -% start) / cpu_mhz;
    out.tick_delta = tick_count() -% first_tick;
    out.ok = out.tick_delta >= 2 and out.elapsed_us >= 1_000_000 / tick_hz and
        out.elapsed_us <= 2_000_000 / tick_hz + 5000;
}

var device: bench.Driver = .{};
fn receive_case(allocator: std.mem.Allocator) void {
    const out = result("receive_only");
    const radio = bench.open(&device, allocator, 1) catch return;
    defer {
        radio.disable() catch {
            out.ok = false;
        };
        device.deinit() catch {
            out.ok = false;
        };
    }
    radio.set_promiscuous(true);
    radio.receive(bench.channel) catch return;
    measure_loss(out, .unit1, false, false);
}

fn sleep_cases() void {
    const refused = result("sleep_refused");
    if (sleep.enter_light_sleep(.{ .timer_ticks = 0 })) |_| {} else |err| refused.ok = err == error.InvalidTimer;
    loss_case("after_refused", .unit1, false, false);

    const failed = result("sleep_failed");
    if (sleep.enter_light_sleep(.{ .timer_ticks = 1, .usb_policy = .detach })) |_| {} else |err| failed.ok = err == error.TimerExpired;
    loss_case("after_failed", .unit1, false, false);

    const completed = result("sleep_completed");
    if (sleep.enter_light_sleep(.{ .timer_ticks = 13_600, .usb_policy = .detach })) |wake| {
        completed.ok = wake.timer;
    } else |_| {}
    loss_case("after_completed", .unit0, false, false);

    const restore = result("pll_restore_failed");
    fail_next_restore = true;
    const fallback = sleep.enter_light_sleep(.{ .timer_ticks = 13_600, .usb_policy = .detach });
    fail_next_restore = false;
    cpu_mhz = hal.rom.functions.ets_get_cpu_frequency();
    if (fallback) |_| {} else |err| restore.ok = err == error.Timeout and cpu_mhz == 40;
    loss_case("xtal40_repair", .unit1, false, false);
}

const Timing = struct { snapshot: u32, service: u32, span: u52 };

fn measure_snapshots() Timing {
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        snapshot_cycles = 0;
        service_cycles = 0;
        span_ticks = 0;
        measure_healthy = true;
    }
    wait_us(25_000);
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    measure_healthy = false;
    return .{ .snapshot = snapshot_cycles, .service = service_cycles, .span = span_ticks };
}

pub fn main() void {
    csr.mpcmr.write(.{ .count_en = 0 });
    csr.mpcer.write(.{ .cycle = 1 });
    csr.mpccr.write_raw(0);
    csr.mpcmr.write(.{ .count_en = 1 });
    cpu_mhz = hal.rom.functions.ets_get_cpu_frequency();
    wait_us(400_000);

    const normal = measure_snapshots();
    loss_case("unit0", .unit0, false, false);
    loss_case("unit1", .unit1, false, false);
    loss_case("pending_tick", .unit1, true, false);
    if (tick_hz == 1) loss_case("unusable_first_check", .unit1, false, true);
    armed_alarm();
    if (microzig.Allocator.init_with_heap(32768)) |allocated| {
        var heap = allocated;
        measure_sleep(heap.allocator());
        receive_case(heap.allocator());
    } else |_| {
        _ = result("scheduler_sleep");
        _ = result("receive_only");
    }
    sleep_cases();
    const xtal = measure_snapshots();
    // The sleeps detach USB, so the host opens the port again at some later time.
    while (true) {
        wait_us(1_500_000);
        report(normal, xtal);
    }
}

fn report(normal: Timing, xtal: Timing) void {
    var passed: usize = 0;
    for (results[0..case_count]) |item| {
        passed += @intFromBool(item.ok);
        std.log.info("SELFTEST systimer_guard {s} {s} first_us={d} repair_us={d} error_ticks={d} time_error_us={d} hardware_delta={d} target_delta={d} tick_delta={d} elapsed_us={d}", .{
            item.name,          if (item.ok) "PASS" else "FAIL", item.first_us,     item.repair_us,  item.error_ticks,
            item.time_error_us, item.hardware_delta,             item.target_delta, item.tick_delta, item.elapsed_us,
        });
    }
    const budget_ok = normal.span <= 256 and xtal.span <= 256 and normal.snapshot != 0 and xtal.snapshot != 0;
    passed += @intFromBool(budget_ok);
    std.log.info("SELFTEST systimer_guard budget {s} tick_hz={d} bracket_limit=256 limit=512 nominal_lp_us=20000 wait_slice_ticks={d} snapshot_cycles={d} service_cycles={d} span_ticks={d} xtal40_cycles={d} xtal40_service_cycles={d} xtal40_span_ticks={d}", .{
        if (budget_ok) "PASS" else "FAIL",
        tick_hz,
        @max(1, tick_hz / 50),
        normal.snapshot,
        normal.service,
        normal.span,
        xtal.snapshot,
        xtal.service,
        xtal.span,
    });
    std.log.info("SELFTEST systimer_guard END pass={d} fail={d}", .{ passed, case_count + 1 - passed });
}
