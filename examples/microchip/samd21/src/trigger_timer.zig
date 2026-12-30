//! TC3 as a source of DMA triggers for `dma_self_test`, and TC4 as their counter. "DS" is DS40001882L.
const microzig = @import("microzig");
const hal = microzig.hal;
const p = microzig.chip.peripherals;
const timer = &p.TC3.COUNT8;
const counter = &p.TC4.COUNT16;

/// TC3 OVF, DS 20.8.19.
pub const trigger: hal.dmac.Trigger = @fromBackingInt(0x18);

/// The HAL uses the lower channels of the event system.
const event_channel = 5;

const Control = @TypeOf(timer.CTRLA.read());

/// Triggers once every `divider` times `counts` cycles of the main clock. The trigger counter starts at 0.
pub fn start(divider: @FieldType(Control, "PRESCALER"), counts: u8) error{ Timeout, ChannelInUse, ChannelLocked }!void {
    try start_counter();
    hal.clocks.open_bus(.tc3);
    try hal.clocks.connect(.TCC2_TC3, .GCLK0);
    try reset(timer);
    var control: Control = @bitCast(@as(u16, 0));
    control.MODE = .COUNT8;
    control.PRESCALER = divider;
    timer.CTRLA.write(control);
    try wait(timer);
    timer.PER.write(.{ .PER = counts - 1 });
    try wait(timer);
    timer.CC[0].write(.{ .CC = counts / 2 });
    try wait(timer);
    timer.EVCTRL.write(.{ .EVACT = .OFF, .TCINV = 0, .TCEI = 0, .OVFEO = 0, .MCEO0 = 1, .MCEO1 = 0 });
    control.ENABLE = 1;
    timer.CTRLA.write(control);
    try wait(timer);
}

pub fn stop() void {
    timer.CTRLA.write_raw(1);
}

/// The counter gets its event half a period before the trigger. A beat with this register as its source
/// therefore finds a number that does not change, also if it has to wait for other channels.
pub const count_register = &counter.COUNT;

pub fn count() u16 {
    return count_register.raw;
}

fn start_counter() !void {
    hal.clocks.open_bus(.tc4);
    try hal.clocks.connect(.TC4_TC5, .GCLK0);
    try reset(counter);
    counter.EVCTRL.write(.{ .EVACT = .COUNT, .TCINV = 0, .TCEI = 1, .OVFEO = 0, .MCEO0 = 0, .MCEO1 = 0 });
    hal.clocks.open_bus(.evsys);
    // DS Tables 24-2 and 24-3: the event action of TC4 and the first compare value of TC3.
    p.EVSYS.USER.write(.{ .USER = 0x13, .CHANNEL = @fromBackingInt(event_channel + 1) });
    p.EVSYS.CHANNEL.write(.{ .CHANNEL = event_channel, .SWEVT = 0, .EVGEN = 0x34, .PATH = .ASYNCHRONOUS, .EDGSEL = .NO_EVT_OUTPUT });
    var control: @TypeOf(counter.CTRLA.read()) = @bitCast(@as(u16, 0));
    control.MODE = .COUNT16;
    control.ENABLE = 1;
    counter.CTRLA.write(control);
    try wait(counter);
    // DS 14.3.1.5. The register follows the counter from here on, so each read of it is current.
    const offset = @intFromPtr(count_register) - @intFromPtr(counter);
    counter.READREQ.write(.{ .ADDR = @intCast(offset), .RCONT = 1, .RREQ = 1 });
    try wait(counter);
}

/// Of any timer in any mode.
pub fn reset(tc: anytype) error{Timeout}!void {
    try wait(tc);
    tc.CTRLA.write_raw(1); // SWRST
    for (0..1_000) |_| {
        if (tc.STATUS.read().SYNCBUSY == 0 and tc.CTRLA.read().SWRST == 0) return;
    }
    return error.Timeout;
}

pub fn wait(tc: anytype) error{Timeout}!void {
    for (0..1_000) |_| {
        if (tc.STATUS.read().SYNCBUSY == 0) return;
    }
    return error.Timeout;
}
