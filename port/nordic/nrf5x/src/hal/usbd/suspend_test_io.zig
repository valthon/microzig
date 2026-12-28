//! Host register additions for the suspend paths. Packet and cause registers
//! still use the USB HAL's existing register fake.
const microzig = @import("microzig");
const regs = microzig.chip.peripherals.USBD;
const Dir = microzig.core.usb.types.Dir;

const PowerStatus = @TypeOf(microzig.chip.peripherals.POWER.USBREGSTATUS.read());
/// The VBUS detach tests share POWER.USBREGSTATUS with the register fake.
pub const power = &microzig.chip.peripherals.POWER.USBREGSTATUS;
pub var power_reads: usize = 0;
pub var unplug_after_read = false;
pub var sof = false;
pub var sof_interrupt = false;
pub var sof_clears: usize = 0;
pub var sof_pended_on_enable = false;
pub var counter_enabled = false;
pub var counter_available = true;
pub var counter_running = true;
pub var cycle: u32 = 0;
/// How far the counter advances per read. The default ends a guard at its first read; a test
/// that watches inside a guard sets a smaller step.
pub var cycle_step: u32 = default_cycle_step;
pub const default_cycle_step = 32_000;
pub var drive_at: ?u32 = null;
pub var cause_at_drive: u32 = 0;
pub var on_cycle: ?*const fn () void = null;
pub var on_dma_start: ?*const fn () void = null;
pub var on_tail_read: ?*const fn () void = null;
pub var irq_entries: usize = 0;
/// Calls of `system_reset`. On the target the call does not return.
pub var system_resets: usize = 0;

pub fn reset() void {
    microzig.testing_io.reset();
    power_reads = 0;
    unplug_after_read = false;
    sof = false;
    sof_interrupt = false;
    sof_clears = 0;
    sof_pended_on_enable = false;
    counter_enabled = false;
    counter_available = true;
    counter_running = true;
    cycle = 0;
    cycle_step = default_cycle_step;
    drive_at = null;
    cause_at_drive = 0;
    on_cycle = null;
    on_dma_start = null;
    on_tail_read = null;
    irq_entries = 0;
    system_resets = 0;
}

pub fn read_power() PowerStatus {
    power_reads += 1;
    const sampled = power.*;
    if (unplug_after_read) power.VBUSDETECT = .NoVbus;
    return sampled;
}

pub fn read_sof() bool {
    return sof;
}

pub fn clear_sof() void {
    sof = false;
    sof_clears += 1;
}

pub fn enable_sof(enabled: bool) void {
    const was_enabled = sof_interrupt;
    sof_interrupt = enabled;
    if (enabled and !was_enabled and sof) {
        sof_pended_on_enable = true;
        pend_irq();
    }
}

pub fn latch_sof() void {
    sof = true;
    if (sof_interrupt) pend_irq();
}

pub fn drive_resume() void {
    drive_at = cycle;
    cause_at_drive = regs.EVENTCAUSE.raw;
    latch_cause(1 << 9);
}

pub fn latch_cause(cause: u32) void {
    regs.EVENTCAUSE.raw |= cause;
    regs.EVENTS_USBEVENT.raw = 1;
    pend_irq();
}

fn pend_irq() void {
    microzig.testing_io.irq_pending = true;
    if (microzig.testing_io.irq_enabled) take_irq();
}

pub fn take_irq() void {
    if (!microzig.testing_io.irq_pending) return;
    irq_entries += 1;
    microzig.testing_io.irq_pending = false;
    microzig.testing_io.irq_enabled = false;
}

pub fn read_notification_causes() u32 {
    const sampled = regs.EVENTCAUSE.raw;
    if (on_tail_read) |hook| hook();
    return sampled;
}

pub fn enable_counter() error{CycleCounterUnavailable}!void {
    if (!counter_available) return error.CycleCounterUnavailable;
    counter_enabled = true;
}

pub fn cycles() u32 {
    if (counter_running) cycle +%= cycle_step;
    if (on_cycle) |hook| hook();
    return cycle;
}

pub fn start_dma(dir: Dir, i: u4) void {
    switch (dir) {
        .in => regs.TASKS_STARTEPIN[i].write_raw(1),
        .out => regs.TASKS_STARTEPOUT[i].write_raw(1),
    }
    if (on_dma_start) |hook| hook();
}

pub fn system_reset() void {
    system_resets += 1;
}
