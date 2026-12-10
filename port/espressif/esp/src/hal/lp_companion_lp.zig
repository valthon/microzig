//! LP foreground protocol and local IRQ 30 service.
const microzig = @import("microzig");
const abi = @import("lp_companion_abi.zig");
const shared = @import("lp_companion_shared.zig");
const config = @import("lp_companion_config.zig");
const p = shared.p;
const pmu = shared.pmu;
const mem = shared.memory;
const uart = p.LP_UART;
const timer = p.LP_TIMER;
const root = @import("root");

pub const Descriptor = abi.Descriptor;
pub const descriptor = config.descriptor;
pub const descriptor_bytes = descriptor.encode();
pub const panic = @import("lp-companion-panic").Api;

pub const Events = struct {
    kick: bool = false,
    uart_match: bool = false,
    gpio: u8 = 0,
    levels: u8 = 0,
    timer: bool = false,

    fn any(self: Events) bool {
        return self.kick or self.uart_match or self.gpio != 0 or self.timer;
    }
};

const uart_match = descriptor.uart != null and descriptor.uart.?.match != null;
const edges = descriptor.rising | descriptor.falling;
var running = false;
var pending: Events = .{};

pub fn require_running() void {
    if (!running or mem.fault.state != @backingInt(abi.FaultState.empty))
        @panic("ESP32-C6 LP companion is not running");
}
var uart_open = false;
var uart_needs_result = false;
var uart_pmu_discard = false;
var uart_retry_armed = false;
var saw_zero = false;
var observed_wake: u32 = 0;

pub fn validate() void {
    config.validate();
    if (microzig.options.interrupts.handler != null or microzig.options.interrupts.exception != null)
        @compileError("ESP32-C6 LP companion owns LP interrupt and exception dispatch");
    if (!@hasDecl(root, "panic") or root.panic != panic)
        @compileError("ESP32-C6 LP companion must install its panic handler in the LP image root");
}

fn delivery(enable: bool) void {
    if (enable) {
        asm volatile ("csrs mie, %[mask]"
            :
            : [mask] "r" (@as(u32, 1 << 30)),
            : .{ .memory = true });
    } else {
        asm volatile ("csrc mie, %[mask]"
            :
            : [mask] "r" (@as(u32, 1 << 30)),
            : .{ .memory = true });
    }
}

fn restart() callconv(.c) void {
    if (mem.fault.state != @backingInt(abi.FaultState.empty)) park();
    if (uart_match) uart_open = p.LP_PERI.MEM_CTRL.read().UART_WAKEUP_EN != 0;
    lp_companion_poll_pmu(true);
    running = true;
    // Service the initial kick before aggregate delivery is restored.
    microzig.cpu.interrupt.enable_interrupts();
}

pub fn input() u32 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    require_running();
    shared.fence();
    return mem.input;
}

fn slot_free() bool {
    shared.fence();
    return abi.next_sequence(pmu.INT_RAW.read().SW_INT_RAW != 0, mem.sequence, mem.header.consumed) != null;
}

pub fn publish(payload: [4]u32) error{Busy}!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    require_running();
    if (uart_match and !uart_needs_result) return error.Busy;
    shared.fence();
    const sequence = abi.next_sequence(pmu.INT_RAW.read().SW_INT_RAW != 0, mem.sequence, mem.header.consumed) orelse return error.Busy;
    observed_wake = 0;
    saw_zero = pmu.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE == 0;
    p.LP_AON.STORE9.write(.{ .LP_AON_STORE9 = 1 });
    mem.payload = payload;
    shared.fence();
    mem.sequence = sequence;
    shared.ring_hp();
    if (uart_match) uart_needs_result = false;
}

fn capture_kick() void {
    pending.kick = true;
    pmu.LP_INT_CLR.write(.{ .HP_SW_TRIGGER_INT_CLR = 1 });
    shared.fence();
}

fn capture_uart() void {
    pending.uart_match = true;
    uart_needs_result = true;
    uart_open = false;
    uart_pmu_discard = false;
    uart.INT_ENA.modify(.{ .WAKEUP_INT_ENA = 0 });
    p.LP_PERI.MEM_CTRL.modify(.{ .UART_WAKEUP_EN = 0 });
    uart.INT_CLR.write(.{ .WAKEUP_INT_CLR = 1 });
}

fn capture_gpio(captured: u8) void {
    config.bench("on_gpio_capture", .{captured});
    pending.gpio |= captured;
    pending.levels = (pending.levels & ~captured) | (p.LP_IO.IN.read().DATA_NEXT & captured);
    p.LP_IO.STATUS_W1TC.write(.{ .STATUS_W1TC = captured });
}

fn disarm_timer() void {
    uart_retry_armed = false;
    timer.TAR1_HIGH.modify(.{ .MAIN_TIMER_TAR_EN1 = 0 });
    timer.LP_INT_ENA.modify(.{ .MAIN_TIMER_LP_INT_ENA = 0 });
    shared.fence();
}

fn clear_timer() void {
    timer.LP_INT_CLR.write(.{ .MAIN_TIMER_LP_INT_CLR = 1 });
}

fn capture_timer() void {
    pending.timer = true;
    disarm_timer();
    clear_timer();
}

fn timer_disable() void {
    // Keep an expiry that arrives before cancellation pending. Only the
    // compare bit belongs to this operation.
    const armed = timer.LP_INT_ENA.read().MAIN_TIMER_LP_INT_ENA != 0;
    disarm_timer();
    if (armed and timer.LP_INT_RAW.read().MAIN_TIMER_LP_INT_RAW != 0) pending.timer = true;
    clear_timer();
}

fn timer_cancel() void {
    @import("lp_timer_park.zig").park();
    timer_disable();
}

// TRM §3.10 register 3.28. This map is local IRQ routing, independent of
// PMU wake selection (Table 3.9-1). Only owned, enabled sources are serviceable.
const irq_io: u6 = 1 << 0;
const irq_uart: u6 = 1 << 2;
const irq_timer: u6 = 1 << 3;
const irq_pmu: u6 = 1 << 5;
/// Bit 4 is the modem's LP interrupt, which 802.15.4 activity on HP was
/// measured to assert. The companion owns nothing behind it, so it is
/// ignored like IDF v6.1.1 `lp_core_interrupt.c` does.
const irq_modem: u6 = 1 << 4;
const owned_irq: u6 = irq_pmu |
    @as(u6, if (edges != 0) irq_io else 0) |
    @as(u6, if (uart_match) irq_uart else 0) |
    @as(u6, if (descriptor.target1) irq_timer else 0);

fn irq_status() u6 {
    return p.LP_PERI.INTERRUPT_SOURCE.read().LP_INTERRUPT_SOURCE & ~irq_modem;
}

const kick_bit: u32 = 1 << 31;
const match_bit: u32 = 1 << 19;
const compare_bit: u32 = 1 << 31;

const Snapshot = struct {
    unowned: u6,
    kick: bool,
    uart: bool,
    gpio: u8,
    timer: bool,

    fn read(comptime path: enum { irq, pmu }) Snapshot {
        const aggregate = irq_status();
        const selection = if (path == .pmu) pmu.LP_CPU_PWR1.read().LP_CPU_WAKEUP_EN else 0;
        const gpio = p.LP_IO.STATUS.read().INTERRUPT;
        const pmu_status = if (path == .pmu) pmu.LP_INT_RAW.raw else pmu.LP_INT_ST.raw;
        const sample_uart = descriptor.uart != null or aggregate & irq_uart != 0;
        const uart_status = if (sample_uart)
            if (path == .pmu) uart.INT_RAW.raw else uart.INT_ST.raw
        else
            0;
        const timer_status = if (path == .pmu) timer.LP_INT_RAW.raw else timer.LP_INT_ST.raw;

        // PMU uses raw latches for wake capture. For unowned IRQs, qualify
        // those same samples with the enables rather than reading ST again.
        const pmu_enabled = if (path == .pmu) pmu_status & pmu.LP_INT_ENA.raw else pmu_status;
        const uart_enabled = if (path == .pmu and sample_uart)
            uart_status & uart.INT_ENA.raw
        else
            uart_status;
        const timer_enabled = if (path == .pmu) timer_status & timer.LP_INT_ENA.raw else timer_status;
        var unowned = aggregate & ~owned_irq;
        if (gpio & ~edges != 0) unowned |= irq_io;
        if (pmu_enabled & ~kick_bit != 0) unowned |= irq_pmu;
        if (uart_enabled & ~@as(u32, if (uart_match and uart_open) match_bit else 0) != 0) unowned |= irq_uart;
        if (timer_enabled & ~@as(u32, if (descriptor.target1) compare_bit else 0) != 0) unowned |= irq_timer;

        return .{
            .unowned = unowned,
            .kick = pmu_status & kick_bit != 0 and (path == .irq or selection & 1 != 0),
            .uart = uart_match and uart_status & match_bit != 0 and (path == .irq or selection & 2 != 0),
            .gpio = if (path == .irq or selection & 4 != 0) gpio else 0,
            .timer = descriptor.target1 and timer_status & compare_bit != 0 and (path == .irq or selection & 16 != 0),
        };
    }

    fn capture(self: Snapshot) u6 {
        var captured: u6 = 0;
        if (self.kick) {
            capture_kick();
            captured |= irq_pmu;
        }
        if (self.gpio != 0) {
            capture_gpio(self.gpio);
            captured |= irq_io;
        }
        if (uart_open and self.uart) {
            capture_uart();
            captured |= irq_uart;
        }
        if (self.timer) {
            capture_timer();
            captured |= irq_timer;
        }
        return captured;
    }
};

fn dispatch_irq(pc: u32, cause: u32, value: u32) callconv(.c) void {
    delivery(false);
    const snapshot = Snapshot.read(.irq);
    if (snapshot.unowned != 0) {
        config.bench("sample_trap_csrs", .{});
        capture_fault(.unhandled_irq, pc, cause, value, snapshot.unowned);
    }
    const captured = snapshot.capture();
    config.bench("on_irq", .{captured});
}

fn poll_irq() callconv(.c) void {
    delivery(false);
    const snapshot = Snapshot.read(.irq);
    if (snapshot.unowned != 0) polled_fault(snapshot.unowned);
    _ = snapshot.capture();
}

fn capture_pmu(reset_vector: bool) callconv(.c) void {
    // ESP-IDF v6.1.1 lp_core_utils.c:45–99: qualify retained raw latches
    // with the PMU selection, which is independent of the IRQ 30 map.
    delivery(false);
    const snapshot = Snapshot.read(.pmu);
    if (snapshot.unowned != 0) polled_fault(snapshot.unowned);
    const captured = snapshot.capture();
    config.bench("on_pmu_wake", .{ captured, reset_vector });
    if (uart_match and !snapshot.uart and !pending.kick and snapshot.gpio == 0 and !snapshot.timer)
        uart_pmu_discard = true;
}

fn rearm_uart() error{Timeout}!void {
    if (uart_open or uart_needs_result or !slot_free()) return;
    if (uart_retry_armed) timer_cancel();
    const start = cycles();
    // With the gate closed, the UART receives a match as ordinary data. Flush
    // it, open the gate with IRQ masked, then discard through an ordered
    // clear. Only an assertion after that clear belongs to the new window.
    // TRM §§3.9.3, 27.4.8; IDF v6.1.1 lp_core_utils.c:38–42,54–65.
    // Drop the RX faults of that data first: a fault raised after this clear
    // may belong to a byte that stays queued.
    uart.INT_CLR.write(.{ .PARITY_ERR_INT_CLR = 1, .FRM_ERR_INT_CLR = 1, .RXFIFO_OVF_INT_CLR = 1 });
    shared.fence();
    while (uart.STATUS.read().RXFIFO_CNT != 0) {
        _ = uart.FIFO.read();
        if (cycles() -% start >= 100_000) return error.Timeout;
    }
    uart.INT_CLR.write(.{ .WAKEUP_INT_CLR = 1 });
    shared.fence();
    config.bench("uart_before_gate", .{});
    p.LP_PERI.MEM_CTRL.modify(.{ .UART_WAKEUP_EN = 1 });
    shared.fence();
    uart.INT_CLR.write(.{ .WAKEUP_INT_CLR = 1 });
    shared.fence();
    uart_open = true;
    uart.INT_ENA.modify(.{ .WAKEUP_INT_ENA = 1 });
    config.bench("uart_after_rearm", .{});
}

pub fn events() Events {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    require_running();
    lp_companion_poll_irq();
    const work = pending;
    pending = .{};
    return work;
}

/// Re-enable local delivery after application foreground has handled events.
pub fn service_complete() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    require_running();
    delivery(true);
}

pub fn arm_after(ticks: u47) error{ InvalidInterval, Timeout }!void {
    if (comptime !descriptor.target1) @compileError("ESP32-C6 LP companion target 1 is undeclared");
    // TRM §§3.9.2,12.4.2.5. Leave room for the programmed 255-cycle
    // stall wait and for the cold plan's 450 us minimum plus 500 us LP
    // analog wait even at the allowed 1 MHz upper limit of RTC_SLOW.
    if (ticks < (if (descriptor.pmu_sleep) @as(u47, 2048) else 8)) return error.InvalidInterval;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    require_running();
    const target = (try @import("lp_companion_rtc.zig").try_now(false, false)) +% @as(u48, ticks);
    timer_disable();
    timer.TAR1_LOW.write(.{ .MAIN_TIMER_TAR_LOW1 = @truncate(target) });
    timer.TAR1_HIGH.write(.{ .MAIN_TIMER_TAR_HIGH1 = @truncate(target >> 32), .MAIN_TIMER_TAR_EN1 = 1 });
    shared.fence();
    // The old compare stays live until that write replaces it.
    clear_timer();
    timer.LP_INT_ENA.write(.{ .MAIN_TIMER_LP_INT_ENA = 1 });
}

pub fn disable_timer() void {
    if (comptime !descriptor.target1) @compileError("ESP32-C6 LP companion target 1 is undeclared");
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    require_running();
    timer_cancel();
}

fn retain_hp_cause() bool {
    if (slot_free()) return true;
    const saved = p.LP_AON.STORE9.raw;
    if (saved & abi.encode_store9(abi.software_wake) == abi.encode_store9(abi.software_wake)) return true;
    if (!saw_zero) return false;
    const live = pmu.SLP_WAKEUP_STATUS0.read().WAKEUP_CAUSE;
    if (live & abi.software_wake != 0) observed_wake = live;
    if (observed_wake == 0) return false;
    p.LP_AON.STORE9.write(.{ .LP_AON_STORE9 = saved | abi.encode_store9(observed_wake) });
    shared.fence();
    return true;
}

/// Reconcile work, rearm the detector and wait. PMU mode normally restarts
/// at the vector. The explicit debug resume profile preserves the continuation.
pub fn wait() error{ Timeout, InvalidInterval }!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    require_running();
    delivery(false);
    if (uart_match) {
        try rearm_uart();
        if (!uart_open and timer.LP_INT_ENA.read().MAIN_TIMER_LP_INT_ENA == 0 and !pending.timer) {
            try arm_after(if (descriptor.pmu_sleep) 4096 else 1024);
            uart_retry_armed = true;
        }
    }
    if (pending.any() or irq_status() != 0) {
        lp_companion_poll_irq();
        return;
    }
    if (descriptor.pmu_sleep and
        (!uart_match or (uart_open and !uart_pmu_discard)) and retain_hp_cause())
    {
        // TAR_EN1 is a write trigger (see lp_timer_park.zig). The LP
        // timer IRQ stays enabled from compare programming until disarm.
        if (descriptor.target1 and timer.LP_INT_ENA.read().MAIN_TIMER_LP_INT_ENA != 0) {
            const target = (@as(u48, timer.TAR1_HIGH.read().MAIN_TIMER_TAR_HIGH1) << 32) | timer.TAR1_LOW.read().MAIN_TIMER_TAR_LOW1;
            const remaining = target -% (try @import("lp_companion_rtc.zig").try_now(false, false));
            if (remaining < 2048 or remaining >= (@as(u48, 1) << 47)) {
                interrupt_wait(cs);
                return;
            }
        }
        if (irq_status() == 0) {
            config.bench("before_pmu_sleep", .{});
            // Preserve the current wake selection, as in ESP-IDF v6.1.1
            // lp_core_ll_request_sleep(). Once HP submits stop, any later
            // LP attempt must strobe with wake masked even if PWR1 is stale.
            if (shared.stop_submitted.* == 0) {
                shared.fence();
                config.bench("before_pmu_sleep_request", .{});
                lp_companion_request_sleep();
            } else {
                shared.fence();
                pmu.LP_CPU_PWR1.write(.{ .LP_CPU_SLEEP_REQ = 1 });
                shared.fence();
            }
            // Stay clocked through the PMU stall handshake. IDF v6.1.1
            // lp_core_utils.c uses a running loop after the sleep strobe.
            // WFI can suppress a stall acknowledgement (TRM §3.9.2).
            const start = cycles();
            const stall_wait = @as(u32, pmu.LP_CPU_PWR0.read().LP_CPU_SLP_STALL_WAIT) + 1;
            while (cycles() -% start < stall_wait and irq_status() == 0) {}
            if (descriptor.debug_pmu_sleep and pmu.LP_CPU_PWR0.read().LP_CPU_SLP_RESET_EN == 0) {
                wait_for_interrupt();
                lp_companion_poll_pmu(false);
            } else {
                // If pending work prevented the stall, service the enabled
                // interrupt. Only reset-vector entry can claim a restart.
                interrupt_wait(cs);
            }
            return;
        }
    }
    interrupt_wait(cs);
}

extern fn lp_companion_request_sleep() void;

fn request_sleep() callconv(.naked) void {
    const address = @intFromPtr(&pmu.LP_CPU_PWR1);
    const base = (address + 0x800) & ~@as(usize, 0xfff);
    const offset = @as(isize, @intCast(address)) - @as(isize, @intCast(base));
    const request: u32 = @bitCast(@as(@TypeOf(pmu.LP_CPU_PWR1.read()), .{ .LP_CPU_SLEEP_REQ = 1 }));
    // wait() already masks MIE. Pin it here with the load-to-fence
    // sequence so the linked ELF independently checks the stop window.
    asm volatile (
        \\.option push
        \\.option norvc
        \\csrci mstatus, 8
        \\lui t0, %[base]
        \\lw t1, %[offset](t0)
        \\lui t2, %[request]
        \\or t1, t1, t2
        \\sw t1, %[offset](t0)
        \\fence iorw, iorw
        \\ret
        \\.option pop
        :
        : [base] "i" (base >> 12),
          [offset] "i" (offset),
          [request] "i" (request >> 12),
    );
}

fn wait_for_interrupt() void {
    delivery(true);
    // Keep global MIE masked across WFI to close the check-to-wait race.
    if (irq_status() == 0) {
        config.bench("before_wfi", .{false});
        asm volatile ("wfi" ::: .{ .memory = true });
    }
}

fn interrupt_wait(cs: microzig.interrupt.CriticalSection) void {
    wait_for_interrupt();
    // Give a pending enabled IRQ its vector before foreground can clear it.
    // RISC-V Privileged Architecture, Machine Interrupt Registers.
    if (cs.enable_on_leave) asm volatile (
        \\csrsi mstatus, 8
        \\csrci mstatus, 8
        ::: .{ .memory = true });
    lp_companion_poll_irq();
}

pub fn cycles() u32 {
    return asm volatile ("csrr %[value], mcycle"
        : [value] "=r" (-> u32),
    );
}

fn panic_entry() callconv(.naked) noreturn {
    asm volatile (
        \\csrci mstatus, 8
        \\csrw mie, zero
        \\la sp, __lp_fault_stack_top
        \\.globl lp_companion_panic_pc
        \\lp_companion_panic_pc:
        \\auipc a1, 0
        \\li a0, %[kind]
        \\li a2, 0
        \\li a3, 0
        \\li a4, 0
        \\tail lp_companion_capture_fault
        :
        : [kind] "i" (@backingInt(abi.FaultKind.panic)),
    );
}

fn polled_fault(sources: u6) noreturn {
    capture_fault(.unowned_source, 0, 0, 0, sources);
}

extern fn lp_companion_poll_irq() void;
extern fn lp_companion_poll_pmu(reset_vector: bool) void;

// Callers mask global interrupts. Classification and any fault capture use
// the emergency stack. A successful poll restores the interrupted frame.
const poll_enter =
    \\mv t0, sp
    \\la sp, __lp_fault_stack_top
    \\addi sp, sp, -16
    \\sw t0, 0(sp)
    \\sw ra, 4(sp)
;
const poll_leave =
    \\lw ra, 4(sp)
    \\lw sp, 0(sp)
    \\ret
;

fn poll_irq_entry() callconv(.naked) void {
    asm volatile (poll_enter ++ "\ncall lp_companion_classify_irq\n" ++ poll_leave);
}

fn poll_pmu_entry() callconv(.naked) void {
    asm volatile (poll_enter ++ "\ncall lp_companion_classify_pmu\n" ++ poll_leave);
}

extern fn lp_companion_raise_trap() noreturn;

fn capture_fault_c(kind: u32, pc: u32, cause: u32, value: u32, sources: u32) callconv(.c) noreturn {
    capture_fault(@fromBackingInt(kind), pc, cause, value, @intCast(sources));
}

fn capture_fault(kind: abi.FaultKind, pc: u32, cause: u32, value: u32, sources: u6) noreturn {
    if (mem.fault.state != @backingInt(abi.FaultState.empty)) park();
    mem.fault.state = @backingInt(abi.FaultState.capturing);
    shared.fence();
    write_fault(kind, pc, cause, value, sources);
    lp_companion_raise_trap();
}

fn sync_fault(pc: u32, cause: u32, value: u32) callconv(.c) noreturn {
    config.bench("sample_trap_csrs", .{});
    write_fault(if (cause >> 31 != 0) .unhandled_irq else .trap, pc, cause, value, 0);
    terminal();
}

fn write_fault(kind: abi.FaultKind, pc: u32, cause: u32, value: u32, sources: u6) void {
    config.bench("before_fault_commit", .{});
    mem.fault.kind = @backingInt(kind);
    mem.fault.mepc = pc;
    mem.fault.mcause = cause;
    mem.fault.mtval = value;
    mem.fault.sources = sources;
    shared.fence();
    mem.fault.state = @backingInt(abi.FaultState.committed);
    shared.fence();
}

fn terminal() callconv(.c) noreturn {
    config.bench("before_fault_ring", .{});
    shared.ring_hp();
    if (descriptor.uart != null and descriptor.uart.?.fault_output) dump_fault();
    park();
}

fn dump_fault() void {
    const words = [4]u32{ mem.fault.kind, mem.fault.mepc, mem.fault.mcause, mem.fault.mtval };
    const start = cycles();
    for (words) |word| {
        var remaining: u6 = 32;
        while (remaining != 0) {
            remaining -= 4;
            const nibble: u4 = @truncate(word >> @as(u5, @intCast(remaining)));
            while (uart.AFIFO_STATUS.read().TX_AFIFO_FULL != 0) {
                if (cycles() -% start >= 500_000) return;
            }
            uart.FIFO.write(.{ .RXFIFO_RD_BYTE = "0123456789abcdef"[nibble] });
        }
        if (cycles() -% start >= 500_000) return;
        if (uart.AFIFO_STATUS.read().TX_AFIFO_FULL == 0) uart.FIFO.write(.{ .RXFIFO_RD_BYTE = '\n' });
    }
}

fn park() noreturn {
    microzig.cpu.interrupt.disable_interrupts();
    delivery(false);
    config.bench("before_wfi", .{true});
    while (true) asm volatile ("wfi");
}

const impl = @This();

pub const Api = struct {
    pub const Descriptor = impl.Descriptor;
    pub const descriptor = impl.descriptor;
    pub const descriptor_bytes = impl.descriptor_bytes;
    pub const panic = impl.panic;
    pub const Events = impl.Events;
    pub const input = impl.input;
    pub const publish = impl.publish;
    pub const events = impl.events;
    pub const service_complete = impl.service_complete;
    pub const arm_after = impl.arm_after;
    pub const disable_timer = impl.disable_timer;
    pub const wait = impl.wait;
    pub const cycles = impl.cycles;
};

pub fn export_cpu_hooks() void {
    validate();
    @export(&restart, .{ .name = "lp_companion_restart" });
    @export(&dispatch_irq, .{ .name = "lp_dispatch_companion" });
    @export(&panic_entry, .{ .name = "lp_companion_panic_entry" });
    @export(&poll_irq_entry, .{ .name = "lp_companion_poll_irq" });
    @export(&poll_pmu_entry, .{ .name = "lp_companion_poll_pmu" });
    if (descriptor.pmu_sleep)
        @export(&request_sleep, .{ .name = "lp_companion_request_sleep" });
    @export(&poll_irq, .{ .name = "lp_companion_classify_irq" });
    @export(&capture_pmu, .{ .name = "lp_companion_classify_pmu" });
    @export(&capture_fault_c, .{ .name = "lp_companion_capture_fault" });
    @export(&sync_fault, .{ .name = "lp_companion_sync_fault" });
    @export(&terminal, .{ .name = "lp_companion_terminal" });
}
