//! No wiring. Run the flash and flashless variants and collect the USB Serial/JTAG output.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const usb_report = @import("systimer_usb_report.zig");
const irq = microzig.cpu.interrupt;
const csr = microzig.cpu.csr;
const p = microzig.chip.peripherals;
const systimer = p.SYSTIMER;
const c3 = hal.compatibility.chip == .esp32_c3;

const producer: hal.timer.Group = .timg1;
const software: hal.system.CPU_Interrupt = .cpu_interrupt_0;
const clear_probe: hal.system.CPU_Interrupt = .cpu_interrupt_1;
const cpu_hz = 160_000_000;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = log,
});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .usb_serial_jtag_log_hold_size = 0 },
    .interrupts = .{
        .interrupt1 = .{ .c = software_isr },
        .interrupt2 = .{ .c = producer_isr },
    },
};

comptime {
    _ = microzig.export_startup();
}

const Check = enum { irq_enable, irq_type, irq_clear_latch, irq_clear, systimer_conf, systimer_int_ena, peripheral_clock, timg_int_ena };
const checks = std.enums.values(Check);
const Counts = [checks.len]u32;

const Owner = struct {
    enabled: bool = false,
    misses: Counts = @splat(0),

    fn expect(self: *Owner, check: Check, matched: bool) void {
        if (!matched) self.misses[@backingInt(check)] += 1;
    }

    fn verify(self: *Owner, comptime in_isr: bool) void {
        const int: microzig.cpu.Interrupt = if (in_isr) .interrupt10 else .interrupt11;
        const conf = systimer.CONF.read();
        const ena = systimer.INT_ENA.read();
        const timg_ena = p.TIMG0.INT_ENA_TIMERS.read();
        self.expect(.irq_enable, irq.is_enabled(int) == self.enabled);
        self.expect(.irq_type, (irq.get_type(int) == .edge) == self.enabled);
        self.expect(.systimer_conf, (if (in_isr) conf.TARGET1_WORK_EN else conf.TARGET0_WORK_EN) == @intFromBool(self.enabled));
        self.expect(.systimer_int_ena, (if (in_isr) ena.TARGET1_INT_ENA else ena.TARGET0_INT_ENA) == @intFromBool(self.enabled));
        self.expect(.timg_int_ena, (if (in_isr) timg_ena.WDT_INT_ENA else timg_ena.T0_INT_ENA) == @intFromBool(self.enabled));

        if (c3) {
            const low = p.SYSTEM.PERIP_CLK_EN0.read();
            const high = p.SYSTEM.PERIP_CLK_EN1.read();
            self.expect(.peripheral_clock, (if (in_isr) low.UART1_CLK_EN else low.I2C_EXT0_CLK_EN) == @intFromBool(self.enabled));
            self.expect(.peripheral_clock, (if (in_isr) high.CRYPTO_SHA_CLK_EN else high.CRYPTO_AES_CLK_EN) == @intFromBool(self.enabled));
        } else {
            const conf_pcr = p.PCR.PARL_IO_CONF.read();
            self.expect(.peripheral_clock, (if (in_isr) conf_pcr.PARL_CLK_EN else conf_pcr.PARL_RST_EN) == @intFromBool(self.enabled));
        }
    }

    fn set(self: *Owner, comptime in_isr: bool, enabled: bool) void {
        self.enabled = enabled;
        const int: microzig.cpu.Interrupt = if (in_isr) .interrupt10 else .interrupt11;
        const alarm = hal.systimer.alarm(if (in_isr) 1 else 0);
        if (enabled) irq.enable(int) else irq.disable(int);
        irq.set_type(int, if (enabled) .edge else .level);
        alarm.set_enabled(enabled);
        alarm.set_interrupt_enabled(enabled);
        if (in_isr) {
            const wdt: hal.wdt.Main = .mwdt0;
            wdt.set_interrupt_enabled(enabled);
        } else {
            hal.timer.Group.timg0.set_interrupt_enabled(enabled);
        }

        if (c3) {
            const mask: hal.system.PeripheralMask = if (in_isr)
                .{ .uart1 = true, .crypto_sha = true }
            else
                .{ .i2c_ext0 = true, .crypto_aes = true };
            if (enabled) hal.system.clocks_enable_set(mask) else hal.system.clocks_enable_clear(mask);
        } else {
            if (in_isr) {
                if (enabled) hal.system.clocks_enable_set(.{ .parl_io = true }) else hal.system.clocks_enable_clear(.{ .parl_io = true });
            } else {
                if (enabled) hal.system.peripheral_reset_set(.{ .parl_io = true }) else hal.system.peripheral_reset_clear(.{ .parl_io = true });
            }
        }
    }
};

var interrupt_owner: Owner = .{};
var interrupts_seen: u32 = 0;

fn producer_isr(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    producer.clear_interrupt();
    producer.arm_alarm();
    software.set_pending(true);
}

fn software_isr(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    software.set_pending(false);
    irq.clear_pending(.interrupt1);
    interrupt_owner.expect(.irq_clear, !irq.is_pending(.interrupt1));
    interrupt_owner.verify(true);
    interrupt_owner.set(true, !interrupt_owner.enabled);
    interrupt_owner.verify(true);
    interrupts_seen += 1;
    // Bound retriggering if acknowledgement is broken.
    if (interrupts_seen >= 20_000) irq.disable(.interrupt1);
}

fn log(
    comptime _: std.log.Level,
    comptime _: @TypeOf(.EnumLiteral),
    comptime format: []const u8,
    args: anytype,
) void {
    usb_report.log("shared_regs", format, args);
}

fn report(name: []const u8, passed: bool, value: u64, label: []const u8, pass_count: *usize) void {
    if (passed) pass_count.* += 1;
    std.log.info("SELFTEST shared_regs {s}: {s} {s}={d}", .{ name, if (passed) "PASS" else "FAIL", label, value });
}

const ClearProbe = struct { latched: bool, cleared: bool };

fn line12_pending() bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    irq.enable(.interrupt12);
    const pending = irq.is_pending(.interrupt12);
    irq.disable(.interrupt12);
    return pending;
}

fn check_foreground_clear() ClearProbe {
    // C3 TRM v1.4 §1.5.2 and C6 TRM v1.2 §1.6.2: pending is
    // observable on an enabled line. Mask globally while observing it,
    // then disable the line before clearing the unclaimed edge.
    // Start clean, so a latch left by an earlier failed flush cannot pass.
    if (line12_pending()) {
        irq.clear_pending(.interrupt12);
        if (line12_pending()) return .{ .latched = false, .cleared = false };
    }
    const latched = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        irq.enable(.interrupt12);
        clear_probe.set_pending(true);
        // Give the matrix a bounded time to route the edge to the CPU line.
        var pending = false;
        const begin = cycle_count();
        while (!pending and cycle_count() -% begin < 1_000) pending = irq.is_pending(.interrupt12);
        clear_probe.set_pending(false);
        irq.disable(.interrupt12);
        break :blk pending;
    };
    irq.clear_pending(.interrupt12);
    // A flush counts only after an observed edge.
    return .{ .latched = latched, .cleared = latched and !line12_pending() };
}

fn lost_updates(pass_count: *usize) void {
    var foreground: Owner = .{};
    hal.timer.Group.timg0.configure(.{});

    // Alarm bits are exercised without routing the SYSTIMER sources to the CPU.
    for (0..2) |i| {
        const alarm = hal.systimer.alarm(@intCast(i));
        alarm.set_target(std.math.maxInt(u52));
    }
    foreground.set(false, false);
    interrupt_owner.set(true, false);

    software.set_pending(false);
    irq.map(software.source(), .interrupt1);
    irq.set_priority(.interrupt1, .highest);
    irq.set_type(.interrupt1, .edge);
    irq.clear_pending(.interrupt1);
    irq.enable(.interrupt1);

    clear_probe.set_pending(false);
    irq.map(clear_probe.source(), .interrupt12);
    irq.set_priority(.interrupt12, .lowest);
    irq.set_type(.interrupt12, .edge);
    irq.disable(.interrupt12);
    irq.clear_pending(.interrupt12);

    producer.configure(.{ .divider = 40, .use_xtal = true });
    producer.set_alarm(37, true);
    producer.arm_alarm();
    producer.set_interrupt_enabled(true);
    irq.map(producer.interrupt_source(), .interrupt2);
    irq.set_priority(.interrupt2, .lowest);
    irq.set_type(.interrupt2, .level);
    irq.enable(.interrupt2);
    irq.enable_interrupts();
    producer.set_enabled(true);

    const start = cycle_count();
    const completed = for (0..10_000) |_| {
        if (cycle_count() -% start >= 2 * cpu_hz) break false;
        foreground.verify(false);
        foreground.set(false, !foreground.enabled);
        foreground.verify(false);

        const probe = check_foreground_clear();
        foreground.expect(.irq_clear_latch, probe.latched);
        foreground.expect(.irq_clear, probe.cleared);
    } else true;

    producer.set_enabled(false);
    producer.set_interrupt_enabled(false);
    irq.disable(.interrupt2);
    irq.disable(.interrupt1);
    software.set_pending(false);
    producer.clear_interrupt();
    foreground.verify(false);
    interrupt_owner.verify(true);
    const ran = completed and interrupts_seen >= 100 and interrupts_seen < 20_000;
    for (checks, 0..) |check, i| {
        const misses = foreground.misses[i] + interrupt_owner.misses[i];
        report(@tagName(check), ran and misses == 0, misses, "mismatches", pass_count);
    }
    report("software_irq_rate", ran, interrupts_seen, "entries", pass_count);
}

fn cycle_count() u32 {
    return csr.mpccr.read_raw();
}

fn start_cycle_counter() void {
    // ESP-IDF v6.1.1 riscv/rv_utils.h rv_utils_get_cycle_count and the C3/C6
    // soc_caps.h SOC_CPU_HAS_CSR_PC select the HP core performance counter.
    csr.mpcmr.write(.{ .count_en = 0 });
    csr.mpcer.write(.{ .cycle = 1 });
    csr.mpccr.write_raw(0);
    csr.mpcmr.write(.{ .count_en = 1 });
}

fn latch_latency(pass_count: *usize) void {
    const limit = 4096;
    const start = cycle_count();
    var longest: usize = 0;
    const complete = measure: for (0..10_000) |_| {
        if (cycle_count() -% start >= cpu_hz) break false;
        systimer.UNIT0_OP.write(.{ .TIMER_UNIT0_UPDATE = 1 });
        for (1..limit + 1) |polls| {
            if (systimer.UNIT0_OP.read().TIMER_UNIT0_VALUE_VALID != 0) {
                longest = @max(longest, polls);
                break;
            }
        } else {
            longest = limit;
            break :measure false;
        }
    } else true;
    report("systimer_latency", complete, longest, "max_polls", pass_count);
}

fn stale_latch(pass_count: *usize) void {
    const check_start = cycle_count();
    const cycles = cpu_hz / 1_000;
    const clock = hal.systimer.unit(0);
    var largest_shortfall: u52 = 0;
    var complete = true;
    for (0..128) |_| {
        if (cycle_count() -% check_start >= cpu_hz) {
            complete = false;
            break;
        }
        const before = clock.try_read() catch {
            complete = false;
            break;
        };
        const start = cycle_count();
        for (0..cycles) |_| {
            if (cycle_count() -% start >= cycles) break;
        } else {
            complete = false;
            break;
        }
        const after = clock.try_read() catch {
            complete = false;
            break;
        };
        const expected = (cycles / (cpu_hz / 1_000_000)) * hal.systimer.ticks_per_us();
        largest_shortfall = @max(largest_shortfall, expected -| (after -| before));
    }
    report("stale_latch", complete and largest_shortfall == 0, largest_shortfall, "max_shortfall_ticks", pass_count);
}

fn sleep_check(pass_count: *usize) void {
    const clock = hal.systimer.unit(0);
    const sleep_us = 10_000;
    const cycle_budget = cpu_hz / 10; // Allow 100 ms to observe 10 ms of SYSTIMER progress.
    const start_cycles = cycle_count();
    var elapsed_us: u52 = 0;
    const complete = blk: {
        const start = clock.try_read() catch break :blk false;
        // Also cap attempts so an unavailable cycle counter cannot hang the check.
        for (0..1_000_000) |_| {
            if (cycle_count() -% start_cycles >= cycle_budget) break;
            const now = clock.try_read() catch break;
            elapsed_us = (now -| start) / hal.systimer.ticks_per_us();
            if (elapsed_us >= sleep_us) break :blk cycle_count() -% start_cycles < cycle_budget;
        }
        break :blk false;
    };
    report("hal_time_sleep", complete, elapsed_us, "elapsed_us", pass_count);
}

pub fn main() void {
    const clock_config = comptime hal.clocks.Config.init_comptime(cpu_hz);
    clock_config.apply();
    hal.rom.delay_us(1_500_000);
    start_cycle_counter();
    var passed: usize = 0;
    lost_updates(&passed);
    latch_latency(&passed);
    stale_latch(&passed);
    sleep_check(&passed);
    const total = checks.len + 4;
    while (true) {
        std.log.info("SELFTEST shared_regs DONE pass={d} fail={d}", .{ passed, total - passed });
        // Pace the summary on the cycle counter, which stays running.
        const begin = cycle_count();
        while (cycle_count() -% begin < 3 * cpu_hz) {}
    }
}
