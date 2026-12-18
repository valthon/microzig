//! No-wiring Waveshare ESP32-S31-Zero Phase 1 and 2 qualification.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const irq = microzig.cpu.interrupt;
const csr = microzig.cpu.csr;
const usb = hal.usb_serial_jtag;
const systimer = hal.systimer;
const unit = systimer.unit(0);
const alarm = systimer.alarm(0);
const software = hal.system.CPU_Interrupt.cpu_interrupt_0;
const same_level = hal.system.CPU_Interrupt.cpu_interrupt_1;

// Waveshare ESP32-S31-Zero schematic (8feb078e), page 1. GPIO35 and
// GPIO54 are pads outside the USB, SPI flash and strapping functions.
const uart_pad = hal.gpio.num(35);
const gpio_pad = hal.gpio.num(54);
var runtime_pad: u8 = 54;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = usb.logger.log });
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

extern const s31_null_instruction: u8;
extern const s31_null_resume: u8;
extern const s31_flash_instruction: u8;
extern const s31_flash_resume: u8;

var expected_fault: AtomicWord = .init(0);
var protection_fault: AtomicWord = .init(0);

fn probe_null() callconv(.naked) void {
    asm volatile (
        \\.option push
        \\.option norvc
        \\.globl s31_null_instruction
        \\s31_null_instruction:
        \\lw zero, 0(zero)
        \\.globl s31_null_resume
        \\s31_null_resume:
        \\ret
        \\.option pop
    );
}

fn probe_flash() align(4) callconv(.naked) void {
    asm volatile (
        \\.option push
        \\.option norvc
        \\la t0, s31_flash_instruction
        \\lw t1, 0(t0)
        \\.globl s31_flash_instruction
        \\s31_flash_instruction:
        \\sw t1, 0(t0)
        \\.globl s31_flash_resume
        \\s31_flash_resume:
        \\ret
        \\.option pop
    );
}

fn exception_handler(frame: *microzig.cpu.TrapFrame) callconv(.c) void {
    const cause = irq.current_line(frame);
    const pc = csr.mepc.read_raw();
    const expected = expected_fault.load(.monotonic);
    const resume_pc = if (cause == 5 and expected == 5 and pc == @intFromPtr(&s31_null_instruction))
        &s31_null_resume
    else if (cause == 7 and expected == 7 and pc == @intFromPtr(&s31_flash_instruction))
        &s31_flash_resume
    else
        null;
    if (resume_pc) |address| {
        protection_fault.store(cause, .monotonic);
        csr.mepc.write_raw(@intFromPtr(address));
        return;
    }
    if (cause != 11 or exception_deliveries.fetchAdd(1, .monotonic) != 0)
        @panic("unexpected S31 self-test exception");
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
    const bitmanip = asm volatile (
        \\li a0, 0x123
        \\li t0, 5
        \\sh1add a0, t0, a0
        \\andn a0, a0, t0
        \\c.zext.b a0
        : [value] "={a0}" (-> u32),
        :
        : .{ .t0 = true });
    return result == @as(u32, @bitCast(@as(f32, 3.75))) and bitmanip == 0x28;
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
    const parked = matrix.CORE_0_INTR_MAP65.read().MAP == 22 and irq.get_mapped_interrupt(software.source()) == null;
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
    hal.gpio.num(@as(*volatile u8, &runtime_pad).*).put(1);
    while (same_level_checks.load(.acquire) == 0 and csr.cycle.read_raw() -% now < 640_000) {}
    const cycle_delta = alarm_cycle.load(.monotonic) -% alarm_start_cycle.load(.monotonic);
    const tick_delta = alarm_tick.load(.monotonic) -% alarm_start_tick.load(.monotonic);
    const nested = gpio_checks.load(.acquire) == 15 and same_level_checks.load(.acquire) == 1 and irq.current_level() == 0;
    return .{
        .timing = nested and tick_delta >= 80 * 16 and tick_delta <= 100 * 16 and
            cycle_delta >= 79 * 320 and cycle_delta <= 102 * 320,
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
        readback.sys != expected_hz / div.sys or
        readback.apb != expected_hz / div.sys / div.apb)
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

const uart_message = "S31 UART1";

const UART_Attempt = struct {
    stage: []const u8 = "not_run",
    /// SYSTIMER ticks from the first FIFO write until the transmitter is idle.
    tx_ticks: u64 = 0,
    count: usize = 0,
    bytes: [uart_message.len]u8 = @splat(0),
    int_raw: u32 = 0,

    fn passed(self: UART_Attempt) bool {
        return std.mem.eql(u8, self.stage, "ok");
    }
};

/// Transmits the message, then drains the RX FIFO without stopping at a
/// receive error, so a failure still shows what arrived and when.
fn uart_exchange(uart: hal.uart.UART) UART_Attempt {
    const r = microzig.chip.peripherals.UART1;
    var result: UART_Attempt = .{};
    const start = unit.read();
    uart.write_blocking(uart_message, .from_ms(10)) catch {
        result.stage = "write";
        return result;
    };
    uart.flush_blocking(.from_ms(10)) catch {
        result.stage = "flush";
        return result;
    };
    result.tx_ticks = unit.read() -% start;
    // Two character times for the receiver to move the last byte to the FIFO.
    unit.wait_ticks(unit.read(), 2 * 16 * 87) catch {};
    result.int_raw = r.INT_RAW.raw;
    result.count = @min(r.STATUS.read().RXFIFO_CNT, result.bytes.len);
    for (result.bytes[0..result.count]) |*byte| byte.* = r.FIFO.read().RXFIFO_RD_BYTE;
    const errors = result.int_raw & 0b11100; // PARITY_ERR, FRM_ERR, RXFIFO_OVF
    result.stage = if (errors != 0) "rx_error" else if (result.count != uart_message.len)
        "short"
    else if (!std.mem.eql(u8, uart_message, &result.bytes))
        "compare"
    else
        "ok";
    return result;
}

const UART_Result = struct {
    init: []const u8 = "ok",
    pad: UART_Attempt = .{},
    internal: UART_Attempt = .{},
    out_sel: u32 = 0,
    in_sel: u32 = 0,
    output_enabled: u1 = 0,
    mux: u32 = 0,
    clkdiv: u32 = 0,
    conf0: u32 = 0,
    rx_filt: u32 = 0,
    clkrst: u32 = 0,

    fn passed(self: UART_Result) bool {
        return std.mem.eql(u8, self.init, "ok") and self.pad.passed() and self.internal.passed();
    }
};

const UART0_Route = struct {
    live_init: []const u8 = "ok",
    idle_init: []const u8 = "ok",
    live_kept: bool,
    live_in_sel: u32,
    /// UART0's RXD level with GPIO59 pulled up, then down.
    pulled_up: u1,
    pulled_down: u1,
    idle_held: bool,
    idle_in_sel: u32,

    fn passed(self: @This()) bool {
        return std.mem.eql(u8, self.live_init, "ok") and std.mem.eql(u8, self.idle_init, "ok") and
            self.live_kept and self.pulled_up == 1 and self.pulled_down == 0 and self.idle_held;
    }
};

/// UART0 init keeps RXD's IO MUX route while GPIO59 carries it, and RXD
/// then follows the pad; with the pad's input off, init holds RXD high
/// through the matrix (constant 1: FUNC_IN_SEL 0x80, SIG_IN_SEL 1). GPIO59
/// and the RXD selector are restored afterwards; UART0 is left at the
/// HAL's default configuration.
fn uart0_route() UART0_Route {
    const p = microzig.chip.peripherals;
    const in_sel: *volatile [256]u32 = @ptrCast(&p.GPIO.FUNC0_IN_SEL_CFG);
    const rxd = @backingInt(hal.gpio.InputSignal.u0rxd);
    const saved_pad = p.IO_MUX.GPIO59.raw;
    const saved_sel = in_sel[rxd];
    defer {
        p.IO_MUX.GPIO59.raw = saved_pad;
        in_sel[rxd] = saved_sel;
    }
    const uart = hal.uart.instance.num(0);
    var result: UART0_Route = .{ .live_kept = false, .live_in_sel = 0, .pulled_up = 0, .pulled_down = 1, .idle_held = false, .idle_in_sel = 0 };
    p.IO_MUX.GPIO59.modify(.{ .MCU_SEL = 0, .FUN_IE = 1 });
    in_sel[rxd] = 0xc0;
    uart.init(.{}) catch |err| {
        result.live_init = @errorName(err);
    };
    result.live_in_sel = in_sel[rxd];
    result.live_kept = result.live_in_sel == 0xc0;
    p.IO_MUX.GPIO59.modify(.{ .FUN_WPU = 1, .FUN_WPD = 0 });
    hal.time.sleep_us(100);
    result.pulled_up = p.UART0.STATUS.read().RXD;
    p.IO_MUX.GPIO59.modify(.{ .FUN_WPU = 0, .FUN_WPD = 1 });
    hal.time.sleep_us(100);
    result.pulled_down = p.UART0.STATUS.read().RXD;
    p.IO_MUX.GPIO59.modify(.{ .FUN_IE = 0 });
    in_sel[rxd] = 0xc0;
    uart.init(.{}) catch |err| {
        result.idle_init = @errorName(err);
    };
    result.idle_in_sel = in_sel[rxd];
    result.idle_held = result.idle_in_sel == 0x280;
    return result;
}

const LP_Mux = struct { set: bool, cleared: bool, neighbour_kept: bool };

/// Pin.apply hands GPIO2 back from the LP IO MUX and leaves GPIO3's
/// selection alone. Every register the check writes is restored.
fn lp_mux_handback() LP_Mux {
    const p = microzig.chip.peripherals;
    const pin = hal.gpio.num(2);
    const saved_pad = p.IO_MUX.GPIO2.raw;
    const saved_padctrl = p.LP_SYS.PADCTRL.raw;
    const saved_out_sel = p.GPIO.FUNC2_OUT_SEL_CFG.raw;
    const saved_pin = p.GPIO.PIN2.raw;
    const saved_enable = p.GPIO.ENABLE.raw;
    defer {
        p.IO_MUX.GPIO2.raw = saved_pad;
        p.GPIO.FUNC2_OUT_SEL_CFG.raw = saved_out_sel;
        p.GPIO.PIN2.raw = saved_pin;
        p.GPIO.ENABLE.raw = saved_enable;
        p.LP_SYS.PADCTRL.raw = saved_padctrl;
    }
    const selected = p.LP_SYS.PADCTRL.read().PAD_MUX_SEL;
    p.LP_SYS.PADCTRL.modify(.{ .PAD_MUX_SEL = selected | 0b1100 });
    const set = p.LP_SYS.PADCTRL.read().PAD_MUX_SEL & 0b1100 == 0b1100;
    pin.apply(.{});
    const after = p.LP_SYS.PADCTRL.read().PAD_MUX_SEL;
    return .{ .set = set, .cleared = after & 0b100 == 0, .neighbour_kept = after & 0b1000 != 0 };
}

fn uart_loopback() UART_Result {
    const p = microzig.chip.peripherals;
    const uart = hal.uart.instance.num(1);
    var result: UART_Result = .{};
    uart.init(.{}) catch |err| return .{ .init = @errorName(err) };
    uart.connect_pins(.{ .tx = uart_pad, .rx = uart_pad });
    defer {
        hal.gpio.connect_constant_to_peripheral(.u1rxd, 1);
        uart_pad.apply(.{});
    }
    result.out_sel = p.GPIO.FUNC35_OUT_SEL_CFG.raw;
    result.in_sel = p.GPIO.FUNC13_IN_SEL_CFG.raw;
    result.output_enabled = @intFromBool(p.GPIO.ENABLE1.raw & (1 << (35 - 32)) != 0);
    result.mux = p.IO_MUX.GPIO35.raw;
    result.clkdiv = p.UART1.CLKDIV_SYNC.raw;
    result.conf0 = p.UART1.CONF0_SYNC.raw;
    result.rx_filt = p.UART1.RX_FILT.raw;
    result.clkrst = p.HP_SYS_CLKRST.UART1_CTRL0.raw;
    result.pad = uart_exchange(uart);

    // UART-internal loopback separates the UART core from the matrix.
    uart.init(.{}) catch |err| {
        result.init = @errorName(err);
        return result;
    };
    if (!set_loopback(true)) {
        result.init = "loopback_update_timeout";
        return result;
    }
    result.internal = uart_exchange(uart);
    if (!set_loopback(false)) result.init = "loopback_update_timeout";
    return result;
}

/// Bounded like the HAL's own REG_UPDATE waits (hal/uart/esp32_c6.zig).
fn set_loopback(enable: bool) bool {
    const r = microzig.chip.peripherals.UART1;
    r.CONF0_SYNC.modify(.{ .LOOPBACK = @intFromBool(enable) });
    r.REG_UPDATE.write(.{ .REG_UPDATE = 1 });
    const deadline = hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(100));
    while (r.REG_UPDATE.read().REG_UPDATE != 0) {
        if (deadline.is_reached_by(hal.time.get_time_since_boot())) return false;
    }
    return true;
}

const SourcePolarity = struct { idle: bool, pended: bool, cleared: bool };

/// Reads the interrupt matrix status bit of a FROM_CPU source with the
/// source idle, pended and cleared again, under the mask so nothing is
/// delivered. Active-high status reads false, true, false.
fn source_polarity() SourcePolarity {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const source = software.source();
    const idle = irq.Status.init().is_set(source);
    software.set_pending(true);
    const pended = irq.Status.init().is_set(source);
    software.set_pending(false);
    return .{ .idle = idle, .pended = pended, .cleared = irq.Status.init().is_set(source) };
}

const Report = struct {
    output: *std.Io.Writer,
    passed: usize = 0,
    failed: usize = 0,
    sent: usize = 0,

    fn flush_pending(self: *Report, timeout_ms: u32) void {
        const pending = self.output.buffered()[self.sent..];
        if (pending.len == 0) return;
        usb.logger.write_diagnostic(pending, .from_ms(timeout_ms)) catch return;
        self.sent += pending.len;
    }

    fn check(self: *Report, comptime name: []const u8, passed: bool, comptime extra: []const u8, args: anytype) void {
        self.passed += @intFromBool(passed);
        self.failed += @intFromBool(!passed);
        self.output.print("SELFTEST s31 " ++ name ++ " {s}" ++ extra ++ "\r\n", .{if (passed) "PASS" else "FAIL"} ++ args) catch @panic("S31 self-test report buffer full");
        self.flush_pending(50);
    }
};

fn protection_probe(comptime cause: u32) u32 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    protection_fault.store(0, .monotonic);
    expected_fault.store(cause, .monotonic);
    defer expected_fault.store(0, .monotonic);
    const probe = if (cause == 5) &probe_null else &probe_flash;
    asm volatile ("jalr %[probe]"
        :
        : [probe] "r" (probe),
        : .{ .ra = true, .t0 = true, .t1 = true, .memory = true });
    return protection_fault.load(.monotonic);
}

fn memory_pattern(buffer: []align(4) u8) bool {
    const words: [*]volatile u32 = @ptrCast(buffer.ptr);
    for (0..buffer.len / 4) |i| words[i] = @as(u32, @intCast(i)) ^ 0xA5C3_918E;
    asm volatile ("fence rw, rw" ::: .{ .memory = true });
    for (0..buffer.len / 4) |i| {
        if (words[i] != @as(u32, @intCast(i)) ^ 0xA5C3_918E) return false;
    }
    return true;
}

fn phase_two(report: *Report) void {
    const null_cause = protection_probe(5);
    report.check("protection_null", null_cause == 5, " cause={d}", .{null_cause});
    const flash_cause = protection_probe(7);
    report.check("protection_flash", flash_cause == 7, " cause={d}", .{flash_cause});
    const reclaimed = hal.system.reclaimed_ram();
    report.check("ram_reclaimed", reclaimed.len == 56 * 1024 and memory_pattern(reclaimed), " bytes={d}", .{reclaimed.len});
    // Retry any unsent diagnostics before entering the mask-ROM probe.
    report.flush_pending(500);
    const memory = hal.system.psram.init() catch |err| {
        report.check("psram_size", false, " stage={s}", .{@errorName(err)});
        report.check("psram_pattern", false, " bytes=0", .{});
        return;
    };
    report.check("psram_size", memory.len == 32 * 1024 * 1024, " bytes={d}", .{memory.len});
    report.check("psram_pattern", memory_pattern(memory), " bytes={d}", .{memory.len});
}

var policy_before_hal_init: bool = false;
var clock_before_hal_init: bool = false;

pub fn init() void {
    const pmp = asm volatile ("csrr %[value], pmpcfg0"
        : [value] "=r" (-> u32),
    );
    const pma = asm volatile ("csrr %[value], 0xbc0"
        : [value] "=r" (-> u32),
    );
    policy_before_hal_init = pmp & 0x80 != 0 and pma & (1 << 29) != 0;
    unit.apply(.disabled);
    if (hal.clocks.Config.from_common(hal.clocks.pll_f240m_config).apply()) |_| {
        const frequencies = hal.clocks.read_frequencies() catch null;
        clock_before_hal_init = if (frequencies) |f| f.cpu == 240_000_000 else false;
    } else |_| {}
    hal.init();
}

pub fn main() void {
    usb.init() catch |err| @panic(@errorName(err));
    var bytes: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var report: Report = .{ .output = &writer };
    writer.writeAll("\r\n") catch @panic("S31 self-test report buffer full");
    report.check("boot", true, "", .{});
    report.check("usj", true, "", .{});
    report.check("protection_before_init", policy_before_hal_init, "", .{});
    report.check("clock_before_init", clock_before_hal_init, "", .{});
    report.check("mnlbits", microzig.chip.peripherals.CLIC.INT_CONFIG.read().MNLBITS == 3, "", .{});
    report.check("cpu_features", feature_check(), "", .{});
    asm volatile ("ecall" ::: .{ .memory = true });
    report.check("exception_resume", exception_deliveries.load(.monotonic) == 1, "", .{});
    const mac = hal.efuse.read_mac();
    const rev = hal.efuse.revision();
    const block = hal.efuse.block_version();
    report.check("efuse", mac[0] & 1 == 0 and !std.mem.allEqual(u8, &mac, 0) and rev.major == 0, " mac={s} revision=v{d}.{d} block=v{d}.{d}", .{ std.fmt.bytesToHex(mac, .lower), rev.major, rev.minor, block.major, block.minor });
    report.check("regulator", hal.clocks.regulator_ready(), "", .{});

    const checks = fp_and_threshold();
    report.check("threshold", checks.threshold, " release_to_handler_cycles={d}", .{threshold_release_cycles.load(.monotonic)});
    report.check("fp_context", checks.fp, "", .{});
    report.check("dispatch_masked", checks.dispatch, "", .{});
    report.check("from_cpu", checks.pend, "", .{});
    report.check("parking", checks.parking, "", .{});
    const polarity = source_polarity();
    report.check("source_status", !polarity.idle and polarity.pended and !polarity.cleared, " idle={} pended={} cleared={}", .{ polarity.idle, polarity.pended, polarity.cleared });
    const timing = timer_and_nesting();
    report.check("nesting", timing.nested, "", .{});
    report.check("systimer", timing.timing, " cycles={d} ticks={d}", .{ timing.latency_cycles, timing.latency_ticks });
    const uart = uart_loopback();
    report.check("gpio_matrix_uart", uart.passed(), " init={s} out_sel=0x{x} in_sel=0x{x} oe={d} mux=0x{x} clkdiv=0x{x} conf0=0x{x} rx_filt=0x{x} clkrst=0x{x}", .{ uart.init, uart.out_sel, uart.in_sel, uart.output_enabled, uart.mux, uart.clkdiv, uart.conf0, uart.rx_filt, uart.clkrst });
    inline for (.{ "pad", "internal" }) |name| {
        const attempt = @field(uart, name);
        report.check("uart_" ++ name, attempt.passed(), " stage={s} tx_ticks={d} int_raw=0x{x} rx={x}", .{ attempt.stage, attempt.tx_ticks, attempt.int_raw, attempt.bytes[0..attempt.count] });
    }
    const route = uart0_route();
    report.check("uart0_rx_route", route.passed(), " init={s}/{s} live_in_sel=0x{x} pulled_up={d} pulled_down={d} idle_in_sel=0x{x}", .{ route.live_init, route.idle_init, route.live_in_sel, route.pulled_up, route.pulled_down, route.idle_in_sel });
    const lp_mux = lp_mux_handback();
    report.check("lp_mux_handback", lp_mux.set and lp_mux.cleared and lp_mux.neighbour_kept, " set={} cleared={} neighbour_kept={}", .{ lp_mux.set, lp_mux.cleared, lp_mux.neighbour_kept });

    var max_polls: u32 = 0;
    for (hal.clocks.cpll_configs, [_]u32{ 320_000_000, 160_000_000, 80_000_000, 53_333_333 }) |config, hz| {
        const clock = check_clock(hal.clocks.Config.from_common(config), hz, &max_polls);
        report.check("clock", clock.passed(), " cpu_hz={d} stage={s} cycles={d} expected={d}", .{ hz, clock.stage, clock.cycles, clock.expected });
    }
    for (1..256) |div| {
        if (hal.clocks.xtal_hz % div != 0) continue;
        const hz: u32 = @intCast(hal.clocks.xtal_hz / div);
        const config: hal.clocks.Config = .{ .source = .xtal, .dividers = .{ .cpu = @intCast(div) } };
        {
            const clock = check_clock(config, hz, &max_polls);
            report.check("clock", clock.passed(), " cpu_hz={d} stage={s} cycles={d} expected={d}", .{ hz, clock.stage, clock.cycles, clock.expected });
        }
    }
    const pll_clock = check_clock(hal.clocks.Config.from_common(hal.clocks.pll_f240m_config), 240_000_000, &max_polls);
    report.check("clock_pll_f240m", pll_clock.passed(), " stage={s} cycles={d} expected={d}", .{ pll_clock.stage, pll_clock.cycles, pll_clock.expected });
    const restored = hal.clocks.Config.default.apply() catch 0;
    max_polls = @max(max_polls, restored);
    report.check("clock_restore", restored != 0, " update_polls_max={d}", .{max_polls});

    const first = hal.rng.random_u32();
    var second: [4]u8 = undefined;
    hal.rng.read(&second);
    const recovery = hal.rng.recovery_result();
    report.check("trng", first != std.mem.readInt(u32, &second, .little), " startup_us={d} recoveries={d} last_error_code={d}", .{ hal.rng.startup_result(), recovery.recoveries, recovery.last_error_code });
    phase_two(&report);
    writer.print("SELFTEST s31 DONE pass={d} fail={d}\r\n", .{ report.passed, report.failed }) catch
        @panic("S31 self-test report buffer full");

    report.flush_pending(500);

    // Repeat the complete report for hosts that open the port after reset.
    while (true) {
        usb.logger.write_diagnostic(writer.buffered(), .from_ms(500)) catch |err| switch (err) {
            error.Busy, error.Timeout => continue,
        };
        hal.time.sleep_ms(1000);
    }
}
