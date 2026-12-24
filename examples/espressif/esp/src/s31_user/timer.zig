const std = @import("std");
const microzig = @import("microzig");
const systimer = microzig.hal.systimer;
const irq = microzig.cpu.interrupt;
const alarm = systimer.alarm(0);
const line: microzig.cpu.Interrupt = .interrupt8;

pub var expiries: std.atomic.Value(u32) = .init(0);

pub fn handler(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    alarm.clear_interrupt();
    _ = expiries.fetchAdd(1, .release);
}

pub fn init() void {
    systimer.unit(0).apply(.enabled);
    irq.map(alarm.interrupt_source(), line);
    irq.set_type(line, .level);
    irq.set_priority(line, .lowest);
    alarm.set_enabled(false);
    alarm.set_unit(systimer.unit(0));
    alarm.clear_interrupt();
    alarm.set_interrupt_enabled(true);
    irq.enable(line);
}

pub fn arm(period_us: u16) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    disable_and_clear();
    expiries.store(0, .monotonic);
    alarm.set_period(@intCast(period_us * systimer.ticks_per_us()));
    // ESP32-S31 esp-hal systimer.rs, Alarm.load_value: toggle PERIOD_MODE
    // after loading the period to restart the comparator's period sequence.
    alarm.set_mode(.target);
    alarm.set_mode(.period);
    alarm.clear_interrupt();
    alarm.set_enabled(true);
}

pub fn stop() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    disable_and_clear();
}

fn disable_and_clear() void {
    alarm.set_enabled(false);
    alarm.clear_interrupt();
}

pub fn caused_trap(cause: u32) bool {
    // ESP CLIC design: peripheral line = 16 + slot, in EXCCODE[11:0].
    return cause >> 31 != 0 and @as(u12, @truncate(cause)) == 16 + @as(u12, @backingInt(line));
}

pub fn next_target() ?u52 {
    // ESP32-S31 SVD, SYSTIMER.REAL_TARGET0_HI/LO: actual COMP0 target.
    const regs = microzig.chip.peripherals.SYSTIMER;
    const high = regs.REAL_TARGET0_HI.read().TARGET0_HI_RO;
    const low = regs.REAL_TARGET0_LO.read().TARGET0_LO_RO;
    if (regs.REAL_TARGET0_HI.read().TARGET0_HI_RO != high) return null;
    return (@as(u52, high) << 32) | low;
}
