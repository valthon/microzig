const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const clocks = hal.clocks;
const reset = @import("boot_reset.zig");
const serial = mz.board.usb_serial;
const p = mz.chip.peripherals;
const rtc = p.SYSRTC0;
const systick = mz.cpu.peripherals.systick;

const marker = 0x4d473234;
const reset_requested: comptime_int = hal.field_mask(&p.EMU.RSTCAUSE, &.{"SYSREQ"});
const attempt_marker = 0xb2b8_cdcb;
const rtc_enable_bits = hal.field_mask(&rtc.EN, &.{ "EN", "DISABLING" });
const smu_alias_fault = hal.field_mask(&p.SMU.IF, &.{"PPUSEC"});
const lfxo_running = hal.register_value(&p.LFXO.CTRL, .{ .FORCEEN = 1 });

// Retention fields in their on-SRAM record order.
const facts = [_][]const u8{ "VSCALE", "EMU_CTRL.EM2DBGEN", "EMU_RSTCTRL", "SYSRTC_RUNNING", "LFXO_RUNNING", "EMU_LOCK" };
const retention_gates = &.{ "LFXO", "SYSRTC0" };

const ResetRecord = extern struct {
    magic: u32,
    expected: [facts.len]u32,
    checksum: u32,

    fn digest(record: ResetRecord) u32 {
        var hash = record.magic;
        for (record.expected) |word| hash = (hash ^ word) *% 0x01000193;
        return hash;
    }
};

extern var boot_reset_record: ResetRecord;
const reset_record: *volatile ResetRecord = &boot_reset_record;

var before_reset: ?ResetRecord = null;
var after_reset: [facts.len]u32 = undefined;
var buram_after_reset: u32 = undefined;
var reset_action: reset.Action = .request_reset;

var serial_ready = false;
var sampled_time: u64 = 0;
var samples: u32 = 0;
var isr_reversed = false;

pub const microzig_options: mz.Options = .{
    .interrupts = .{ .SysTick = .{ .c = sample_time } },
};

pub const std_options = mz.std_options(.{ .logFn = log });
pub const panic = std.debug.FullPanic(panic_message);

comptime {
    mz.export_startup();
}

fn read_retention(register: anytype) @TypeOf(register.*).underlying_type {
    return @bitCast(register.raw | hal.security.secure_alias(register).raw);
}

pub fn init() void {
    hal.early_core_init();
    const cause = hal.power.read_reset_cause();
    if (cause & reset_requested != 0) {
        hal.write_alias_bits(hal.security.secure_alias(&p.CMU.CLKEN0), .set, &.{"BURAM"});
        hal.write_alias_bits(&p.CMU.CLKEN0, .set, &.{"BURAM"});
        const attempted = @backingInt(read_retention(&p.BURAM.RET[1].REG).RETREG) == attempt_marker;
        const record = reset_record.*;
        reset_action = reset.decide(record.magic == marker and record.checksum == record.digest(), attempted);
        if (reset_action == .report_retention) {
            buram_after_reset = @backingInt(read_retention(&p.BURAM.RET[0].REG).RETREG);
            before_reset = record;
            hal.write_alias_bits(hal.security.secure_alias(&p.CMU.CLKEN0), .set, retention_gates);
            hal.write_alias_bits(&p.CMU.CLKEN0, .set, retention_gates);
            const emu_status = read_retention(&p.EMU.STATUS);
            after_reset = .{
                @backingInt(emu_status.VSCALE),
                @backingInt(read_retention(&p.EMU.CTRL).EM2DBGEN),
                @as(u32, @bitCast(read_retention(&p.EMU.RSTCTRL))) & hal.power.reset_control_mask,
                @backingInt(read_retention(&rtc.STATUS).RUNNING),
                @backingInt(read_retention(&p.LFXO.STATUS).RDY),
                @backingInt(emu_status.LOCK),
            };
        }
        // Consume the marker before the record: a reset between them, or later in
        // startup, must not look like a lost record. Only one alias lands here.
        hal.security.secure_alias(&p.BURAM.RET[1].REG).write(.{ .RETREG = @fromBackingInt(0) });
        p.BURAM.RET[1].REG.write(.{ .RETREG = @fromBackingInt(0) });
        reset_record.magic = 0;
    }
    hal.init();
}

fn transmit(bytes: []const u8) void {
    if (!serial_ready) return;
    serial.write(bytes, serial.deadline_for(bytes.len)) catch {
        serial_ready = false;
    };
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buffer, fmt, args) catch @panic("Self-test line exceeds buffer");
    transmit(line);
}

fn log(comptime level: std.log.Level, comptime scope: @TypeOf(.enum_literal), comptime fmt: []const u8, args: anytype) void {
    print(@tagName(level) ++ " " ++ @tagName(scope) ++ ": " ++ fmt ++ "\r\n", args);
}

fn panic_message(message: []const u8, _: ?usize) noreturn {
    mz.cpu.interrupt.disable_interrupts();
    const early = !serial_ready;
    if (early) {
        hal.security.init();
        hal.write_alias_bits(&p.CMU.CLKEN0, .set, &.{ "SYSCFG", "FSRCO", "GPIO" });
        hal.write_alias_bits(&p.CMU.CLKEN1, .set, &.{"MSC"});
        clocks.select_fsrco_for_panic();
        clocks.start_cycle_counter();
    }
    const led = mz.board.user_led;
    led.output(true);
    const mhz: u32 = if (early) 20 else 78;
    while (true) {
        const start = clocks.cycles();
        if (!serial_ready) {
            const configured = if (early)
                serial.init_fsrco_for_panic(clocks.deadline(5000, 22))
            else
                serial.init(serial.deadline_for(1));
            if (configured) |_| {
                serial_ready = true;
            } else |_| {
                // Keep blinking and retry the diagnostic on the next period.
            }
        }
        transmit("panic: ");
        transmit(message);
        transmit("\r\nboot_selftest: FAIL (");
        if (early) transmit("startup: ");
        for (message) |byte| {
            const clean = if (byte == '\r' or byte == '\n') ' ' else byte;
            transmit(&.{clean});
        }
        transmit(")\r\n");
        if (serial_ready) serial.flush(serial.deadline_for(0)) catch {
            serial_ready = false;
        };
        led.put(false);
        panic_wait(start, 100_000 * mhz);
        led.put(true);
        panic_wait(start, 200_000 * mhz);
        led.put(false);
        panic_wait(start, 300_000 * mhz);
        led.put(true);
        panic_wait(start, 5_000_000 * mhz);
    }
}

fn panic_wait(start: u32, ticks: u32) void {
    // Also bounded if the DWT counter itself stopped.
    for (0..ticks) |_| {
        if (clocks.cycles() -% start >= ticks) return;
    }
}

fn cycle_counter_running() bool {
    const core = mz.cpu.peripherals;
    if (core.dcb.DEMCR.read().TRCENA == 0 or core.dwt.CTRL.read().CYCCNTENA == 0) return false;
    const start = clocks.cycles();
    return clocks.cycles() != start;
}

fn measure_lfxo() error{ Timeout, CycleCounterStopped }!u32 {
    clocks.start_cycle_counter();
    const lfxo = p.LFXO;
    lfxo.CTRL.write(hal.register_value(&lfxo.CTRL, .{ .DISONDEMAND = 1 }));
    const stopped = clocks.deadline(clocks.lfxo_limit_us, 78);
    if (!clocks.wait_bits(&lfxo.STATUS, &.{ "ENS", "RDY" }, false, stopped)) return error.Timeout;
    const counting = cycle_counter_running();
    const limit = clocks.deadline(clocks.lfxo_limit_us, 78);
    lfxo.CTRL.write(lfxo_running);
    if (!clocks.wait_bits(&lfxo.STATUS, &.{"RDY"}, true, limit)) return error.Timeout;
    const elapsed = clocks.cycles() -% limit.start;
    if (!counting or elapsed == 0 or !cycle_counter_running()) return error.CycleCounterStopped;
    return elapsed;
}

fn rtc_start() bool {
    rtc.LOCK.write(.{ .LOCKKEY = .UNLOCK });
    rtc.EN.write(hal.register_value(&rtc.EN, .{ .EN = 1 }));
    const limit = clocks.deadline(5000, 78);
    rtc.CMD.write(hal.register_value(&rtc.CMD, .{ .START = 1 }));
    return clocks.wait_bits(&rtc.STATUS, &.{"RUNNING"}, true, limit);
}

fn prepare_reset() noreturn {
    mz.cpu.interrupt.disable_interrupts();
    hal.write_alias_bits(&p.CMU.CLKEN0, .set, retention_gates);
    var ctrl = hal.power.control_defaults;
    ctrl.EM2DBGEN = @fromBackingInt(1);
    p.EMU.CTRL.write(ctrl);
    // Change the lockup response while leaving SYSRESETREQ enabled.
    hal.write_alias_bits(&p.EMU.RSTCTRL, .set, &.{"LOCKUPRMODE"});

    // BURAM survives SYSRESETREQ independently of the SRAM record (RM §17.4.1).
    p.BURAM.RET[0].REG.write(.{ .RETREG = @fromBackingInt(marker) });
    p.BURAM.RET[1].REG.write(.{ .RETREG = @fromBackingInt(attempt_marker) });
    if (@backingInt(p.BURAM.RET[1].REG.read().RETREG) != attempt_marker)
        @panic("reset_retention: could not arm the reset attempt");

    // A panic after the clock change must reinitialize the UART for FSRCO.
    serial_ready = false;
    p.CMU.EM01GRPACLKCTRL.write(.{ .CLKSEL = .FSRCO });
    p.CMU.EM01GRPCCLKCTRL.write(.{ .CLKSEL = .FSRCO });
    clocks.select_fsrco();
    p.MSC.READCTRL.write(.{ .MODE = .WS1 });
    hal.power.set_voltage(.low);
    // Any value other than UNLOCK locks EMU (EFR32xG24 RM, EMU_LOCK).
    const emu_lock_key = 0;
    p.EMU.LOCK.write(.{ .LOCKKEY = @fromBackingInt(emu_lock_key) });
    const emu_status = p.EMU.STATUS.read();
    var record: ResetRecord = .{
        .magic = marker,
        .expected = .{
            @backingInt(emu_status.VSCALE),
            @backingInt(p.EMU.CTRL.read().EM2DBGEN),
            p.EMU.RSTCTRL.raw & hal.power.reset_control_mask,
            @backingInt(rtc.STATUS.read().RUNNING),
            @backingInt(p.LFXO.STATUS.read().RDY),
            @backingInt(emu_status.LOCK),
        },
        .checksum = 0,
    };
    record.checksum = record.digest();
    reset_record.* = record;
    hal.power.request_reset();
}

fn sample_time() callconv(.c) void {
    const now = hal.time.get_time_since_boot();
    if (now < sampled_time) isr_reversed = true;
    sampled_time = now;
    samples += 1;
}

const Edge = struct {
    elapsed: u64,
    reads: u32,
    monotonic: bool,
    crossed: bool,
    interrupts: u32,
    epochs: u32,
};

fn check_edge(boundary: hal.time.Boundary) Edge {
    clocks.start_cycle_counter();
    var preset: hal.time.BoundarySample = undefined;
    {
        const cs = mz.interrupt.enter_critical_section();
        defer cs.leave();
        preset = hal.time.preset_boundary_for_selftest(boundary);
        sampled_time = hal.time.get_time_since_boot();
        samples = 0;
        isr_reversed = false;
        // Sample every 16 us, independently of TIMER1's own interrupt.
        systick.LOAD.write(.{ .RELOAD = 16 * 78 - 1 });
        systick.VAL.write(.{ .CURRENT = 0 });
        systick.CTRL.write(.{ .ENABLE = 1, .TICKINT = 1, .CLKSOURCE = 1, .COUNTFLAG = 0 });
    }
    const first = hal.time.get_time_since_boot();
    var last = first;
    var good = true;
    const limit = clocks.deadline(512, 78);
    for (0..limit.budget) |_| {
        const now = hal.time.get_time_since_boot();
        if (now < last) good = false;
        last = now;
        if (now -| first >= 256 or limit.expired()) break;
    }
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    hal.stop_systick();
    const after = hal.time.boundary_sample_for_selftest();
    const crossed = switch (boundary) {
        .half_period => after.counter >= 0x8000_0000,
        .full_wrap => after.counter < preset.counter,
    };
    return .{
        .elapsed = last -| first,
        .reads = samples,
        .monotonic = good and !isr_reversed,
        .crossed = crossed,
        .interrupts = after.interrupts,
        .epochs = after.epoch -% preset.epoch,
    };
}

const ClockSample = struct { rtc_ticks: u32, timer_ticks: u32, cpu_cycles: ?u32 };

fn sample_clocks() ?ClockSample {
    clocks.start_cycle_counter();
    const counting = cycle_counter_running();
    const first_rtc = @backingInt(rtc.CNT.read().CNT);
    const sync_deadline = clocks.deadline(5000, 78);
    for (0..sync_deadline.budget) |_| {
        if (@backingInt(rtc.CNT.read().CNT) != first_rtc) break;
        if (sync_deadline.expired()) return null;
    } else return null;
    const rtc_start_count = @backingInt(rtc.CNT.read().CNT);
    const timer_start = @backingInt(p.TIMER1.CNT.read().CNT);
    const cpu_start = clocks.cycles();
    // One eighth of a second keeps the endpoint quantization well below 1000 ppm.
    const limit = clocks.deadline(250_000, 78);
    for (0..limit.budget) |_| {
        const ticks = @backingInt(rtc.CNT.read().CNT) -% rtc_start_count;
        if (ticks >= 4096) {
            const timer_ticks = @backingInt(p.TIMER1.CNT.read().CNT) -% timer_start;
            const elapsed = clocks.cycles() -% cpu_start;
            return .{
                .rtc_ticks = ticks,
                .timer_ticks = timer_ticks,
                .cpu_cycles = if (counting and elapsed != 0 and cycle_counter_running()) elapsed else null,
            };
        }
        if (limit.expired()) return null;
    }
    return null;
}

fn ppm(measured: u64, expected: u64) i64 {
    if (expected == 0) return 1_000_000;
    return @divTrunc((@as(i64, @intCast(measured)) - @as(i64, @intCast(expected))) * 1_000_000, @as(i64, @intCast(expected)));
}

fn test_alias() u32 {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    _ = hal.security.secure_alias(&p.GPIO.IPVERSION).raw;
    const flags = p.SMU.IF.raw;
    hal.security.clear_faults();
    return flags;
}

const Results = struct {
    names: [160]u8 = undefined,
    len: usize = 0,

    fn check(self: *Results, comptime name: []const u8, pass: bool, comptime fmt: []const u8, args: anytype) void {
        print(name ++ ": " ++ fmt ++ " {s}\r\n", args ++ .{if (pass) "ok" else "fail"});
        if (!pass) {
            if (self.len != 0) {
                self.names[self.len] = ',';
                self.len += 1;
            }
            @memcpy(self.names[self.len..][0..name.len], name);
            self.len += name.len;
        }
    }

    fn finish(self: *const Results) void {
        if (self.len == 0) print("boot_selftest: PASS\r\n", .{}) else print("boot_selftest: FAIL ({s})\r\n", .{self.names[0..self.len]});
    }
};

pub fn main() void {
    // Capture recovery before the test changes the restored registers.
    // RM §1.2 allows reserved-bit readback to vary. Show the full word but
    // compare documented fields (§15.5.2, §12.5.11, §12.5.15 and §9.5.5.2).
    const recovery = [_]struct { name: []const u8, actual: u32, expected: u32, mask: u32 = 0xffff_ffff }{
        .{ .name = "SYSRTC_EN", .actual = rtc.EN.raw, .expected = 0, .mask = rtc_enable_bits },
        .{
            .name = "EMU_CTRL",
            .actual = p.EMU.CTRL.raw,
            .expected = @bitCast(hal.power.control_defaults),
            .mask = hal.field_mask(&p.EMU.CTRL, &.{
                "EM2DBGEN", "TEMPAVGNUM", "FLASHPWRUPONDEMAND", "EFPDIRECTMODEEN", "EFPDRVDECOUPLE", "EFPDRVDVDD",
            }) | @as(u32, @bitCast(hal.register_value(&p.EMU.CTRL, .{ .EM23VSCALE = 3 }))),
        },
        .{
            .name = "EMU_RSTCTRL",
            .actual = p.EMU.RSTCTRL.raw,
            .expected = hal.power.reset_control_word,
            .mask = hal.power.reset_control_mask,
        },
        .{
            .name = "EMU_STATUS.VSCALE",
            .actual = @backingInt(p.EMU.STATUS.read().VSCALE),
            .expected = @backingInt(hal.register_value(&p.EMU.STATUS, .{ .VSCALE = .VSCALE2 }).VSCALE),
        },
        .{
            .name = "LFXO_CTRL",
            .actual = p.LFXO.CTRL.raw,
            .expected = @bitCast(lfxo_running),
            .mask = hal.field_mask(&p.LFXO.CTRL, &.{ "FORCEEN", "DISONDEMAND", "FAILDETEN", "FAILDETEM4WUEN" }),
        },
        .{
            .name = "CMU_SYSCLKCTRL.CLKSEL",
            .actual = @backingInt(p.CMU.SYSCLKCTRL.read().CLKSEL),
            .expected = @backingInt(hal.register_value(&p.CMU.SYSCLKCTRL, .{ .CLKSEL = .HFRCODPLL }).CLKSEL),
        },
    };
    // Startup leaves DWT running after its initial enable. If it has stopped,
    // either startup interval may have been truncated. Check before rearming.
    const startup_counted = cycle_counter_running();
    clocks.start_cycle_counter();

    mz.board.user_led.output(true);
    serial.init(serial.deadline_for(1)) catch @panic("USB serial initialization timed out");
    serial_ready = true;
    clocks.enable(.buram);
    const lfxo_cycles = measure_lfxo();
    const lfxo_ready = if (lfxo_cycles) |_| true else |err| err == error.CycleCounterStopped;
    const rtc_running = lfxo_ready and rtc_start();
    if (reset_action == .request_reset) {
        print("reset_retention: no valid record, requesting one software reset\r\n", .{});
        serial.flush(serial.deadline_for(0)) catch {
            serial_ready = false;
        };
        prepare_reset();
    }

    const half = check_edge(.half_period);
    const wrap = check_edge(.full_wrap);
    const sample = if (rtc_running) sample_clocks() else null;
    const flags = test_alias();
    while (true) {
        const started = hal.time.get_time_since_boot();
        var results: Results = .{};
        const cause = hal.power.reset_cause;
        results.check("reset_cause", cause & reset_requested != 0, "0x{x}, required mask 0x{x}", .{ cause, reset_requested });
        if (reset_action == .record_lost)
            results.check("reset_retention", false, "reset record lost after one attempt", .{});
        var recovered = true;
        for (recovery) |item| {
            const matches = item.actual & item.mask == item.expected & item.mask;
            recovered = recovered and matches;
            print("  {s}: read=0x{x} expected=0x{x} mask=0x{x} {s}\r\n", .{
                item.name, item.actual, item.expected, item.mask, if (matches) "ok" else "fail",
            });
        }
        results.check("reset_recovery", recovered and rtc_running, "SYSRTC running={d}, expected 1", .{@intFromBool(rtc_running)});
        if (before_reset) |record| {
            const distinct_reset_values = [_]u32{ 2, 0, hal.power.reset_control_word & hal.power.reset_control_mask, 0, 0, 0 };
            inline for (facts, record.expected, after_reset, distinct_reset_values) |name, was, now, baseline| {
                if (was != baseline)
                    print("retained {s}: set=0x{x} read=0x{x} {s}\r\n", .{ name, was, now, if (was == now) "kept" else "lost" })
                else
                    print("retained {s}: set=0x{x} read=0x{x} untested\r\n", .{ name, was, now });
            }
        } else {
            inline for (facts) |name| print("retained {s}: untested, reset record unavailable\r\n", .{name});
        }
        if (before_reset != null)
            print("retained BURAM: set=0x{x} read=0x{x} {s}\r\n", .{ marker, buram_after_reset, if (buram_after_reset == marker) "kept" else "lost" })
        else
            print("retained BURAM: untested, reset record unavailable\r\n", .{});
        const observed = sample orelse ClockSample{ .rtc_ticks = 0, .timer_ticks = 0, .cpu_cycles = null };
        if (observed.cpu_cycles) |cpu_cycles| {
            const cpu_timer = ppm(cpu_cycles, @as(u64, observed.timer_ticks) * 78);
            const cpu_rtc = ppm(@as(u64, cpu_cycles) * 32768, @as(u64, observed.rtc_ticks) * 78_000_000);
            results.check("cpu_timer", @abs(cpu_timer) <= 1000, "cycles={d} TIMER1={d} error={d} ppm, limit +/-1000 ppm", .{ cpu_cycles, observed.timer_ticks, cpu_timer });
            results.check("cpu_rtc", @abs(cpu_rtc) <= 2000, "cycles={d} SYSRTC={d} error={d} ppm, limit +/-2000 ppm", .{ cpu_cycles, observed.rtc_ticks, cpu_rtc });
        } else {
            const reason = if (sample != null) "cycle counter stopped during measurement" else "clock sample unavailable";
            results.check("cpu_timer", false, "{s}", .{reason});
            results.check("cpu_rtc", false, "{s}", .{reason});
        }
        const timer_rtc = ppm(@as(u64, observed.timer_ticks) * 32768, @as(u64, observed.rtc_ticks) * 1_000_000);
        results.check("timer_rtc", sample != null and @abs(timer_rtc) <= 2000, "TIMER1={d} SYSRTC={d} error={d} ppm, limit +/-2000 ppm", .{ observed.timer_ticks, observed.rtc_ticks, timer_rtc });
        // Run the same checks against both timer boundaries.
        inline for (.{ hal.time.Boundary.half_period, hal.time.Boundary.full_wrap }, .{ half, wrap }) |boundary, edge| {
            const event = boundary.event();
            const passed = edge.monotonic and edge.crossed and edge.elapsed >= 256 and
                edge.reads != 0 and edge.epochs == 1 and edge.interrupts == event;
            results.check(
                @tagName(boundary),
                passed,
                "elapsed={d} us samples={d} monotonic={d} crossed={d} epochs={d} IRQ=0x{x}, " ++
                    "min 256 us and 1 sample, required monotonic crossing, 1 epoch and IRQ=0x{x}",
                .{ edge.elapsed, edge.reads, @intFromBool(edge.monotonic), @intFromBool(edge.crossed), edge.epochs, edge.interrupts, event },
            );
        }
        results.check("smu_alias", flags & smu_alias_fault != 0, "flags=0x{x}, required mask 0x10000", .{flags});
        if (lfxo_cycles) |elapsed| {
            results.check("lfxo_start", elapsed <= clocks.lfxo_limit_us * 78, "{d} us, limit {d} us", .{ elapsed / 78, clocks.lfxo_limit_us });
        } else |err| switch (err) {
            error.Timeout => results.check("lfxo_start", false, "still starting, limit {d} us", .{clocks.lfxo_limit_us}),
            error.CycleCounterStopped => results.check("lfxo_start", false, "cycle counter stopped during measurement", .{}),
        }
        inline for (.{ "hfxo_start", "dpll_lock" }, .{ clocks.hfxo_cycles, clocks.dpll_cycles }, .{ clocks.hfxo_limit_us, clocks.dpll_limit_us }) |name, elapsed, limit| {
            if (!startup_counted or elapsed == 0)
                print("{s}: untested, cycle counter stopped by the debugger\r\n", .{name})
            else
                results.check(name, elapsed <= limit * 22, "~{d} us, limit {d} us", .{ elapsed / 20, limit });
        }
        results.finish();
        for (1..11) |step| {
            const target = started + @as(u64, step) * 500_000;
            hal.time.sleep_us(@intCast(target -| hal.time.get_time_since_boot()));
            mz.board.user_led.toggle();
        }
    }
}
