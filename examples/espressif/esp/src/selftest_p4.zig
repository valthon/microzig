//! No-wiring qualification for ESP32-P4-Function-EV-Board.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const irq = microzig.cpu.interrupt;
const csr = microzig.cpu.csr;
const console = microzig.board.console;
const systimer = hal.systimer;
const unit = systimer.unit(0);
const alarm = systimer.alarm(0);
const software = hal.system.CPU_Interrupt.cpu_interrupt_0;
const same_level = hal.system.CPU_Interrupt.cpu_interrupt_1;

// GPIO48 is on J1 (board schematic v1.5.2, sheets 2–3). The input observes its own output.
const gpio_pad = hal.gpio.num(48);

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = console.logger.log });
pub const microzig_options: microzig.Options = .{
    .interrupts = .{
        .Exception = .{ .c = exception_handler },
        .interrupt8 = .{ .c = software_handler },
        .interrupt9 = .{ .c = gpio_handler },
        .interrupt10 = .{ .c = timer_handler },
        .interrupt11 = .{ .c = same_level_handler },
    },
};

comptime {
    microzig.export_startup();
}

const AtomicWord = std.atomic.Value(u32);
var threshold_release_cycles: AtomicWord = .init(0);
var delivered: AtomicWord = .init(0);
var software_deliveries: AtomicWord = .init(0);
var exception_deliveries: AtomicWord = .init(0);
var alarm_entered: std.atomic.Value(bool) = .init(false);
var alarm_cycle: AtomicWord = .init(0);
var alarm_tick: std.atomic.Value(u32) = .init(0);
var threshold_release_start: AtomicWord = .init(0);
var alarm_start_cycle: AtomicWord = .init(0);
var alarm_start_tick: AtomicWord = .init(0);
var gpio_checks: AtomicWord = .init(0);
var same_level_checks: AtomicWord = .init(0);

fn exception_handler(frame: *microzig.cpu.TrapFrame) callconv(.c) void {
    if (irq.current_line(frame) != 11 or exception_deliveries.fetchAdd(1, .monotonic) != 0)
        @panic("unexpected P4 self-test exception");
    // ECALL is always a 32-bit instruction.
    csr.mepc.write_raw(csr.mepc.read_raw() + 4);
}

fn software_handler(frame: *microzig.cpu.TrapFrame) callconv(.c) void {
    threshold_release_cycles.store(csr.cycle.read_raw() -% threshold_release_start.load(.monotonic), .monotonic);
    software.set_pending(false);
    var flags: u32 = 1;
    if (irq.current_line(frame) == 24 and irq.current_level() == 1 and irq.dispatch_masked()) flags |= 2;
    asm volatile (
        \\fmv.w.x ft0, zero
        \\csrwi fcsr, 0
        ::: .{ .f0 = true, .memory = true });
    _ = software_deliveries.fetchAdd(1, .monotonic);
    delivered.store(flags, .release);
}

fn gpio_handler(frame: *microzig.cpu.TrapFrame) callconv(.c) void {
    gpio_pad.set_interrupt_enabled(false);
    gpio_pad.clear_interrupt();
    var flags: u32 = @intFromBool(irq.current_line(frame) == 25 and irq.current_level() == 1);
    same_level.set_pending(true);
    {
        // A higher-priority interrupt (the USB logger) between the two
        // counter reads would skew the cycle count against the tick count.
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const now = sample_counters();
        alarm_start_cycle.store(now.cycle, .monotonic);
        alarm_start_tick.store(@truncate(now.tick), .monotonic);
        alarm.set_target(@intCast(now.tick +% 80 * systimer.ticks_per_us()));
        alarm.set_enabled(true);
    }
    // This bounded test-only wait demonstrates preemption inside the handler.
    const begin = csr.cycle.read_raw();
    while (csr.cycle.read_raw() -% begin < 320_000) {
        if (alarm_entered.load(.acquire)) {
            flags |= 2;
            break;
        }
    }
    if (same_level_checks.load(.acquire) == 0) flags |= 4;
    if (irq.current_line(frame) == 25 and irq.current_level() == 1) flags |= 8;
    gpio_checks.store(flags, .release);
}

fn timer_handler(frame: *microzig.cpu.TrapFrame) callconv(.c) void {
    const received = sample_counters();
    const received_tick: u32 = @truncate(received.tick);
    const received_cycle = received.cycle;
    alarm.set_enabled(false);
    alarm.clear_interrupt();
    if (irq.current_line(frame) == 26 and irq.current_level() == 3) {
        alarm_tick.store(received_tick, .monotonic);
        alarm_cycle.store(received_cycle, .monotonic);
        alarm_entered.store(true, .release);
    }
}

fn same_level_handler(frame: *microzig.cpu.TrapFrame) callconv(.c) void {
    same_level.set_pending(false);
    if (irq.current_line(frame) == 27 and irq.current_level() == 1 and gpio_checks.load(.acquire) != 0)
        same_level_checks.store(1, .release);
}

fn feature_check() bool {
    const result = asm volatile (
        \\li a0, 0x3fc00000
        \\fmv.w.x ft0, a0
        \\fmadd.s ft0, ft0, ft0, ft0
        \\fmv.x.w a0, ft0
        : [value] "={a0}" (-> u32),
        :
        : .{ .f0 = true });
    if (result != @as(u32, @bitCast(@as(f32, 3.75)))) return false;
    if (hal.efuse.family == .v1) return true;
    const bitmanip = asm volatile (
        \\li a0, 0x123
        \\li t0, 5
        \\sh1add a0, t0, a0
        \\andn a0, a0, t0
        \\bseti a0, a0, 6
        : [value] "={a0}" (-> u32),
        :
        : .{ .t0 = true });
    return bitmanip == 0x168;
}

fn fp_and_threshold() struct { threshold: bool, fp: bool, dispatch: bool, pend: bool, parking: bool } {
    const slot = .interrupt8;
    irq.map(software.source(), slot);
    irq.set_priority(slot, .lowest);
    irq.enable(slot);
    defer {
        irq.disable(slot);
        irq.map(software.source(), null);
    }

    const dispatch_thread = !irq.dispatch_masked();
    const masked = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        break :blk irq.dispatch_masked();
    };

    const old_fs = csr.mstatus.read().fs;
    const old_fcsr = asm volatile ("csrr %[saved], fcsr"
        : [saved] "=r" (-> u32),
    );
    defer {
        asm volatile ("csrw fcsr, %[saved]"
            :
            : [saved] "r" (old_fcsr),
            : .{ .memory = true });
        csr.mstatus.modify(.{ .fs = old_fs });
    }

    var threshold = true;
    var fp = true;
    var dispatch = dispatch_thread and masked;
    var pend = true;
    const fp_states = [_]@TypeOf(old_fs){ .dirty, .initial, .clean };
    for (fp_states, 1..) |fs, expected_deliveries| {
        delivered.store(0, .monotonic);
        irq.set_priority_threshold(@fromBackingInt(2));
        software.set_pending(true);
        hal.time.sleep_us(100);
        const held = irq.is_pending(slot) and delivered.load(.acquire) == 0;

        // The handler clears both values. Set FS only after seeding them.
        asm volatile (
            \\li t0, 0x3f800000
            \\fmv.w.x ft0, t0
            \\li t0, 0x20
            \\csrw fcsr, t0
            ::: .{ .t0 = true, .f0 = true, .memory = true });
        csr.mstatus.modify(.{ .fs = fs });
        threshold_release_start.store(csr.cycle.read_raw(), .monotonic);
        irq.set_priority_threshold(.lowest);
        const now = csr.cycle.read_raw();
        while (delivered.load(.acquire) == 0 and csr.cycle.read_raw() -% now < 320_000) {}
        const resumed_fs = csr.mstatus.read().fs;
        const fp_bits = asm volatile ("fmv.x.w %[bits], ft0"
            : [bits] "=r" (-> u32),
            :
            : .{ .memory = true });
        const fp_state = asm volatile ("csrr %[state], fcsr"
            : [state] "=r" (-> u32),
            :
            : .{ .memory = true });

        const flags = delivered.load(.acquire);
        threshold = threshold and held and flags != 0 and irq.get_priority_threshold() == .zero;
        fp = fp and flags != 0 and resumed_fs == fs and fp_bits == 0x3f800000 and fp_state == 0x20;
        dispatch = dispatch and flags & 3 == 3;
        pend = pend and !irq.is_pending(slot) and software_deliveries.load(.acquire) == expected_deliveries;
    }

    irq.map(software.source(), null);
    const matrix = microzig.chip.peripherals.INTERRUPT_CORE0;
    const parked = matrix.CPU_INT_FROM_CPU_0_MAP.read().CORE0_CPU_INT_FROM_CPU_0_MAP == 22 and irq.get_mapped_interrupt(software.source()) == null;
    software.set_pending(true);
    hal.time.sleep_us(100);
    const quiet = !irq.is_pending(slot) and software_deliveries.load(.acquire) == fp_states.len;
    software.set_pending(false);
    return .{
        .threshold = threshold,
        .fp = fp,
        .dispatch = dispatch,
        .pend = pend,
        .parking = parked and quiet,
    };
}

fn timer_and_nesting() struct { timing: bool, nested: bool, latency_cycles: u32, latency_ticks: u32 } {
    irq.map(.gpio0, .interrupt9);
    irq.map(alarm.interrupt_source(), .interrupt10);
    irq.map(same_level.source(), .interrupt11);
    irq.set_priority(.interrupt9, .lowest);
    irq.set_priority(.interrupt10, @fromBackingInt(3));
    irq.set_priority(.interrupt11, .lowest);
    irq.enable(.interrupt9);
    irq.enable(.interrupt10);
    irq.enable(.interrupt11);
    defer {
        irq.disable(.interrupt9);
        irq.disable(.interrupt10);
        irq.disable(.interrupt11);
        irq.map(.gpio0, null);
        irq.map(alarm.interrupt_source(), null);
        irq.map(same_level.source(), null);
        same_level.set_pending(false);
        alarm.set_enabled(false);
        alarm.set_interrupt_enabled(false);
        alarm.clear_interrupt();
        gpio_pad.set_interrupt_enabled(false);
        gpio_pad.set_interrupt_type(.disabled);
        gpio_pad.clear_interrupt();
        gpio_pad.apply(.{});
    }
    gpio_pad.put(0);
    gpio_pad.apply(.{ .output_enable = true, .input_enable = true });
    gpio_pad.set_interrupt_type(.rising_edge);
    gpio_pad.clear_interrupt();
    gpio_pad.set_interrupt_enabled(true);
    alarm.set_enabled(false);
    alarm.set_unit(unit);
    alarm.set_mode(.target);
    alarm.clear_interrupt();
    alarm.set_interrupt_enabled(true);

    const now = csr.cycle.read_raw();
    gpio_pad.put(1);
    while (same_level_checks.load(.acquire) == 0 and csr.cycle.read_raw() -% now < 640_000) {}
    const cycle_delta = alarm_cycle.load(.monotonic) -% alarm_start_cycle.load(.monotonic);
    const tick_delta = alarm_tick.load(.monotonic) -% alarm_start_tick.load(.monotonic);
    const nested = gpio_checks.load(.acquire) == 15 and same_level_checks.load(.acquire) == 1 and irq.current_level() == 0;
    return .{
        .timing = nested and tick_delta >= 80 * 16 and tick_delta <= 100 * 16 and
            cycle_delta >= 79 * (hal.clocks.cpll_hz / 1_000_000) and cycle_delta <= 102 * (hal.clocks.cpll_hz / 1_000_000),
        .nested = nested,
        .latency_cycles = cycle_delta,
        .latency_ticks = tick_delta,
    };
}

const ClockResult = struct {
    stage: []const u8 = "ok",
    cycles: u64 = 0,
    expected: u64 = 0,

    fn passed(self: ClockResult) bool {
        return std.mem.eql(u8, self.stage, "ok") and
            self.cycles >= self.expected * 99 / 100 and self.cycles <= self.expected * 101 / 100;
    }
};

fn check_clock(config: hal.clocks.Config, expected_hz: u32, max_polls: *u32) ClockResult {
    const polls = config.apply() catch |err| return .{ .stage = @errorName(err) };
    max_polls.* = @max(max_polls.*, polls);
    const readback = hal.clocks.read_frequencies() catch |err| return .{ .stage = @errorName(err) };
    const div = config.dividers;
    if (readback.cpu != expected_hz or
        readback.mem != expected_hz / div.mem or
        readback.sys != expected_hz / div.mem / div.sys or
        readback.apb != expected_hz / div.mem / div.sys / div.apb)
        return .{ .stage = "readback" };
    // A SYSTIMER read costs a fixed number of CPU cycles, which exceeds 1% of
    // a 100 ms sample at the lowest XTAL dividers. Bracket each tick read with
    // cycle reads and use the bracket midpoint, so each endpoint samples both
    // counters at the same instant.
    const start = sample_counters();
    const sample_ticks: u32 = @intCast(100_000 * systimer.ticks_per_us());
    unit.wait_ticks(@intCast(start.tick), sample_ticks) catch |err| return .{ .stage = @errorName(err) };
    const end = sample_counters();
    return .{
        .cycles = end.cycle -% start.cycle,
        .expected = @as(u64, expected_hz) * (end.tick -% start.tick) / 16_000_000,
    };
}

/// The cycle CSR is 32 bits wide and wraps every 13 s at 320 MHz, so
/// cycle differences use wrapping arithmetic.
fn sample_counters() struct { tick: u64, cycle: u32 } {
    const before = csr.cycle.read_raw();
    const tick: u64 = unit.read();
    const after = csr.cycle.read_raw();
    return .{ .tick = tick, .cycle = before +% (after -% before) / 2 };
}

const Report = struct {
    output: *std.Io.Writer,
    passed: usize = 0,
    failed: usize = 0,

    fn check(self: *Report, comptime name: []const u8, passed: bool, comptime extra: []const u8, args: anytype) void {
        self.passed += @intFromBool(passed);
        self.failed += @intFromBool(!passed);
        self.output.print("SELFTEST p4 " ++ name ++ " {s}" ++ extra ++ "\r\n", .{if (passed) "PASS" else "FAIL"} ++ args) catch @panic("P4 self-test report buffer full");
    }
};

var cache_bytes: [32 * hal.cache.line_size]u8 align(hal.cache.line_size) = undefined;

fn cache_check() bool {
    const alias = hal.cache.uncached_alias(&cache_bytes);
    // Volatile accesses prevent the compiler from folding reads across
    // maintenance operations or treating the two virtual addresses as the
    // same pointer. The cache is the only bridge between the two views.
    const cached: []volatile u8 = &cache_bytes;
    @memset(&cache_bytes, 0);
    hal.cache.writeback(&cache_bytes);

    var passed = true;
    for (0..cache_bytes.len / hal.cache.line_size) |index| {
        const offset = index * hal.cache.line_size;
        const line = cache_bytes[offset..][0..hal.cache.line_size];
        const pattern: u8 = @intCast(index + 1);

        cached[offset] = pattern;
        passed = passed and alias[offset] == 0;
        hal.cache.writeback(line);
        passed = passed and alias[offset] == pattern;

        alias[offset] = pattern ^ 0xff;
        microzig.cpu.fence();
        passed = passed and cached[offset] == pattern;
        hal.cache.invalidate(line);
        passed = passed and cached[offset] == (pattern ^ 0xff);

        cached[offset] = pattern ^ 0x55;
        hal.cache.writeback_invalidate(line);
        passed = passed and alias[offset] == (pattern ^ 0x55);
        alias[offset] = 0;
        microzig.cpu.fence();
        passed = passed and cached[offset] == 0;
    }
    return passed;
}

fn io_mux_check() bool {
    gpio_pad.apply(.{});
    defer gpio_pad.apply(.{});
    const mux = &microzig.chip.peripherals.IO_MUX.gpio48;
    gpio_pad.set_function(microzig.board.sd.function);
    const sd_ok = mux.read().GPIO48_MCU_SEL == 0;
    gpio_pad.set_function(microzig.board.ethernet.rmii_function);
    return sd_ok and mux.read().GPIO48_MCU_SEL == 3;
}

pub fn main() void {
    console.init() catch |err| @panic(@errorName(err));
    var bytes: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var report: Report = .{ .output = &writer };
    const mac = hal.efuse.read_mac();
    const rev = hal.efuse.revision();
    report.check("boot", hal.efuse.family.supports(rev), " revision=v{d}.{d} mac={s} l2_kib=128 l2_at_entry=0x{x}", .{
        rev.major, rev.minor, std.fmt.bytesToHex(mac, .lower), hal.cache.l2_at_entry(),
    });
    report.check(microzig.board.console_name, true, "", .{});
    const p = microzig.chip.peripherals;
    const mnlbits = if (hal.efuse.family == .v3) p.CLIC_V3_CONFIG.INT_CONFIG.read().MNLBITS else p.CLIC.INT_CONFIG.read().MNLBITS;
    report.check("mnlbits", mnlbits == 3, "", .{});
    report.check("cpu_features", feature_check(), "", .{});
    asm volatile ("ecall" ::: .{ .memory = true });
    report.check("exception_resume", exception_deliveries.load(.monotonic) == 1, "", .{});

    const checks = fp_and_threshold();
    report.check("threshold", checks.threshold, " release_to_handler_cycles={d}", .{threshold_release_cycles.load(.monotonic)});
    report.check("fp_context", checks.fp, "", .{});
    report.check("dispatch_masked", checks.dispatch, "", .{});
    report.check("from_cpu", checks.pend, "", .{});
    report.check("parking", checks.parking, "", .{});
    report.check("io_mux_function", io_mux_check(), "", .{});
    const timing = timer_and_nesting();
    report.check("nesting", timing.nested, "", .{});
    report.check("systimer", timing.timing, " cycles={d} ticks={d}", .{ timing.latency_cycles, timing.latency_ticks });

    var max_polls: u32 = 0;
    for (hal.clocks.cpll_configs) |config| {
        const hz = @as(u32, hal.clocks.cpll_hz) / config.dividers.cpu;
        const clock = check_clock(hal.clocks.Config.from_common(config), hz, &max_polls);
        report.check("clock", clock.passed(), " cpu_hz={d} stage={s} cycles={d} expected={d}", .{ hz, clock.stage, clock.cycles, clock.expected });
    }
    for (1..256) |div| {
        if (hal.clocks.xtal_hz % div != 0) continue;
        const hz: u32 = @intCast(hal.clocks.xtal_hz / div);
        const clock = check_clock(.{ .source = .xtal, .dividers = .{ .cpu = @intCast(div) } }, hz, &max_polls);
        report.check("clock", clock.passed(), " cpu_hz={d} stage={s} cycles={d} expected={d}", .{ hz, clock.stage, clock.cycles, clock.expected });
    }
    const restored = hal.clocks.Config.default.apply() catch 0;
    report.check("clock_restore", restored != 0, " update_polls_max={d}", .{@max(max_polls, restored)});
    report.check("cache_alias", cache_check(), "", .{});

    const vo4 = microzig.board.sd.io_ldo;
    const rail_enabled = blk: {
        vo4.enable(3300) catch break :blk false;
        break :blk vo4.is_rail_enabled();
    };
    report.check("ldo_vo4", rail_enabled, " millivolts=3300", .{});
    writer.print("SELFTEST p4 DONE pass={d} fail={d}\r\n", .{ report.passed, report.failed }) catch
        @panic("P4 self-test report buffer full");

    while (true) {
        console.logger.write_diagnostic(writer.buffered(), .from_ms(500)) catch |err| switch (err) {
            error.Busy, error.Timeout => continue,
        };
        hal.time.sleep_ms(1000);
    }
}
