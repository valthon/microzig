const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const Group = hal.timer.Group;
const irq = microzig.cpu.interrupt;
const is_h2 = hal.compatibility.chip == .esp32_h2;
const pll_divider = (Group.Config{}).divider;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .logFn = hal.usb_serial_jtag.logger.log,
    .log_level = .info,
});
pub const microzig_options: microzig.Options = if (is_h2) .{
    .interrupts = .{ .interrupt1 = .{ .c = shared_enable_interrupt } },
} else .{};

comptime {
    _ = microzig.export_startup();
}

fn now_us() u64 {
    if (is_h2) {
        const cycles = microzig.cpu.csr.mpccr.read_raw();
        return cycles / (hal.clock_config.cpu_clk_freq / 1_000_000);
    }
    return hal.systimer.unit(0).read() / hal.systimer.ticks_per_us();
}

const Result = struct {
    name: []const u8,
    passed: bool = false,
    observed: u64 = 0,
};

fn rate(g: Group, result: *Result) !void {
    const use_xtal = is_h2 and g == .timg1;
    g.configure(.{
        .use_xtal = use_xtal,
        .divider = if (use_xtal) hal.clocks.xtal_clk_freq / 1_000_000 else pll_divider,
    });
    defer g.set_enabled(false);
    g.set_enabled(true);
    const start = now_us();
    const before = try g.read();
    hal.time.sleep_ms(50);
    const after = try g.read();
    const elapsed = now_us() - start;
    const ticks = after -% before;
    result.observed = ticks;
    const difference = if (ticks > elapsed) ticks - elapsed else elapsed - ticks;
    result.passed = elapsed >= 50000 and difference * 100 <= elapsed;
}

fn alarm_check(result: *Result) !void {
    const g: Group = .timg0;
    g.configure(.{});
    defer g.set_enabled(false);
    if (is_h2) {
        // The matrix mapping itself remains disabled for this raw/status check.
        microzig.cpu.interrupt.map(g.interrupt_source(), null);
    }
    g.set_interrupt_enabled(true);
    defer g.set_interrupt_enabled(false);
    g.set_alarm(20000, false);
    g.arm_alarm();
    const start = now_us();
    g.set_enabled(true);
    for (0..10_000_000) |_| {
        if (g.interrupt_raw()) break;
        if (now_us() - start > 100000) return;
    } else return;
    const count = try g.read();
    result.observed = count;
    result.passed = count >= 20000 and count <= 20200 and g.interrupt_status();
    g.clear_interrupt();
    result.passed = result.passed and !g.interrupt_raw();
}

fn reload_check(result: *Result) !void {
    const g: Group = .timg1;
    g.configure(.{});
    defer g.set_enabled(false);
    g.set_reload(1234);
    g.reload();
    g.set_alarm(21234, true);
    g.arm_alarm();
    g.set_enabled(true);
    var passed: u64 = 0;
    for (0..3) |_| {
        const start = now_us();
        for (0..10_000_000) |_| {
            if (g.interrupt_raw()) break;
            if (now_us() - start > 100000) return;
        } else return;
        const count = try g.read();
        const elapsed = now_us() - start;
        // The counter must have reloaded to 1234, not continued past 21234.
        if (count < 1234 or count > 1434 or elapsed < 19000 or elapsed > 21000) return;
        passed += 1;
        g.clear_interrupt();
        g.arm_alarm();
    }
    result.observed = passed;
    result.passed = passed == 3;
}

fn watchdog_checks(w: hal.wdt.Main, timeout: *Result, fed: *Result) !void {
    // No reset action is configured at any stage.
    const stages: [4]hal.wdt.Stage = .{
        .{ .timeout = 40000, .action = .interrupt },
        .{ .timeout = 1000000 },
        .{ .timeout = 1000000 },
        .{ .timeout = 1000000 },
    };
    if (is_h2 and w == .mwdt0) Group.timg0.enable_clock();
    w.set_interrupt_enabled(false); // Poll RAW; never route this to the CPU.
    const use_xtal = is_h2 and w == .mwdt1;
    const divider: u16 = if (use_xtal) hal.clocks.xtal_clk_freq / 1_000_000 else pll_divider;
    try w.configure(divider, use_xtal, stages);
    defer w.disable();
    const start = now_us();
    for (0..12_000_000) |_| {
        if (w.interrupt_raw()) break;
        if (now_us() - start > 120000) return;
    } else return;
    const elapsed = now_us() - start;
    timeout.observed = elapsed;
    timeout.passed = elapsed >= 39000 and elapsed <= 41000;
    w.disable();
    w.clear_interrupt();
    try w.configure(divider, use_xtal, stages);
    var prevented = true;
    const feed_start = now_us();
    for (0..6) |_| {
        const interval_start = now_us();
        hal.time.sleep_ms(10);
        const interval = now_us() - interval_start;
        if (interval < 10_000 or interval >= 39_000 or w.interrupt_raw()) prevented = false;
        w.feed();
    }
    // The measured feed interval must outlast the unfed stage.
    fed.observed = now_us() - feed_start;
    fed.passed = prevented and fed.observed >= 60_000 and !w.interrupt_raw();
    // Confirm the fed watchdog still expires when feeding stops.
    const last_feed = now_us();
    for (0..12_000_000) |_| {
        if (w.interrupt_raw()) break;
        if (now_us() - last_feed > 120000) {
            fed.passed = false;
            return;
        }
    } else {
        fed.passed = false;
        return;
    }
    const after_feed = now_us() - last_feed;
    fed.passed = fed.passed and after_feed >= 39000 and after_feed <= 41000;
    w.clear_interrupt();
}

const shared_timer: Group = .timg0;
const shared_watchdog: hal.wdt.Main = .mwdt0;
const interrupt_timer: Group = .timg1;
// Foreground initializes with the source disabled and reads under a critical
// section. Only the ISR changes the expected bit once the timer is running.
var shared_enable: struct {
    watchdog_in_isr: bool = false,
    count: u32 = 0,
    lost_update: bool = false,
} = .{};

fn interrupt_bit_matches() bool {
    const bits = shared_timer.registers().INT_ENA_TIMERS.read();
    const enabled = if (shared_enable.watchdog_in_isr) bits.WDT_INT_ENA else bits.T0_INT_ENA;
    return enabled == @as(u1, @truncate(shared_enable.count));
}

fn shared_enable_interrupt(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    interrupt_timer.clear_interrupt();
    if (!interrupt_bit_matches()) shared_enable.lost_update = true;
    shared_enable.count += 1;
    const enabled = shared_enable.count & 1 != 0;
    if (shared_enable.watchdog_in_isr)
        shared_watchdog.set_interrupt_enabled(enabled)
    else
        shared_timer.set_interrupt_enabled(enabled);
    interrupt_timer.arm_alarm();
}

fn check_shared_enable(watchdog_in_isr: bool, result: *Result) void {
    // H2 TRM v1.2 §13.6. TIMG1 drives delivery, independently of both
    // enables under test in TIMG0. The ISR checks its previous write before
    // toggling so that a lost update cannot be hidden by the next toggle.
    shared_timer.clear_interrupt();
    shared_watchdog.clear_interrupt();
    shared_timer.set_interrupt_enabled(false);
    shared_watchdog.set_interrupt_enabled(false);
    shared_enable = .{ .watchdog_in_isr = watchdog_in_isr };
    interrupt_timer.configure(.{});
    interrupt_timer.set_alarm(19, true);
    irq.set_type(.interrupt1, .level);
    irq.set_priority(.interrupt1, .highest);
    irq.map(interrupt_timer.interrupt_source(), .interrupt1);
    irq.enable(.interrupt1);
    irq.enable_interrupts();
    defer {
        irq.disable(.interrupt1);
        irq.map(interrupt_timer.interrupt_source(), null);
        interrupt_timer.set_enabled(false);
        interrupt_timer.set_interrupt_enabled(false);
        interrupt_timer.clear_interrupt();
        shared_timer.set_interrupt_enabled(false);
        shared_watchdog.set_interrupt_enabled(false);
    }
    interrupt_timer.set_interrupt_enabled(true);
    interrupt_timer.arm_alarm();
    interrupt_timer.set_enabled(true);

    const start = now_us();
    var enabled = false;
    while (now_us() - start < 60_000) {
        for (0..64) |_| {
            enabled = !enabled;
            if (watchdog_in_isr)
                shared_timer.set_interrupt_enabled(enabled)
            else
                shared_watchdog.set_interrupt_enabled(enabled);
        }
        if (!irq.globally_enabled()) return;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        result.observed = shared_enable.count;
        if (shared_enable.lost_update or !interrupt_bit_matches()) return;
        if (shared_enable.count >= 512) {
            shared_timer.set_interrupt_enabled(false);
            if (irq.globally_enabled()) return;
            shared_watchdog.set_interrupt_enabled(false);
            result.passed = !irq.globally_enabled();
            return;
        }
    }
}

pub fn main() void {
    if (is_h2) {
        // ESP32-H2 TRM v1.2 §1.5.2, MPCER/MPCMR/MPCCR.
        const csr = microzig.cpu.csr;
        csr.mpcmr.write(.{ .count_en = 0, .count_sat = 0 });
        csr.mpcer.write(.{ .cycle = 1 });
        csr.mpccr.write_raw(0);
        csr.mpcmr.write(.{ .count_en = 1, .count_sat = 0 });
    }
    var results = [_]Result{
        .{ .name = "timg0_rate" },
        .{ .name = "timg1_rate" },
        .{ .name = "alarm" },
        .{ .name = "auto_reload" },
        .{ .name = "mwdt1_timeout" },
        .{ .name = "mwdt1_feed" },
    } ++ (if (is_h2) [_]Result{
        .{ .name = "mwdt0_timeout" },
        .{ .name = "mwdt0_feed" },
        .{ .name = "shared_enable_watchdog_isr" },
        .{ .name = "shared_enable_timer_isr" },
    } else [_]Result{});
    // A latch timeout leaves that check failed; all remaining checks still run.
    rate(.timg0, &results[0]) catch |err| {
        results[0].passed = false;
        results[0].observed = @intFromError(err);
    };
    rate(.timg1, &results[1]) catch |err| {
        results[1].passed = false;
        results[1].observed = @intFromError(err);
    };
    alarm_check(&results[2]) catch |err| {
        results[2].passed = false;
        results[2].observed = @intFromError(err);
    };
    reload_check(&results[3]) catch |err| {
        results[3].passed = false;
        results[3].observed = @intFromError(err);
    };
    watchdog_checks(.mwdt1, &results[4], &results[5]) catch |err| {
        results[4].passed = false;
        results[4].observed = @intFromError(err);
    };
    if (is_h2) watchdog_checks(.mwdt0, &results[6], &results[7]) catch |err| {
        results[6].observed = @intFromError(err);
    };
    if (is_h2) {
        check_shared_enable(true, &results[8]);
        check_shared_enable(false, &results[9]);
    }
    hal.time.sleep_ms(1500);
    while (true) {
        var pass: usize = 0;
        for (results) |result| {
            if (result.passed) pass += 1;
            std.log.info("SELFTEST timers {s}: {s} observed={d}", .{
                result.name, if (result.passed) "PASS" else "FAIL", result.observed,
            });
        }
        std.log.info("SELFTEST timers DONE pass={d} fail={d}", .{ pass, results.len - pass });
        hal.time.sleep_ms(1000);
    }
}
