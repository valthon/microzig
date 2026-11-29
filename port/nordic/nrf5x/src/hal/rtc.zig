//! nRF52840 RTC1 and RTC2 (Product Specification v1.11, §6.22).
const microzig = @import("microzig");
const compatibility = @import("compatibility.zig");
const peripherals = microzig.chip.peripherals;
const Regs = microzig.chip.types.peripherals.RTC0;
const InterruptBits = @FieldType(Regs, "INTENSET").underlying_type;

pub const Event = enum(u5) {
    tick = @bitOffsetOf(InterruptBits, "TICK"),
    overflow = @bitOffsetOf(InterruptBits, "OVRFLW"),
    compare0 = @bitOffsetOf(InterruptBits, "COMPARE0"),
    compare1 = @bitOffsetOf(InterruptBits, "COMPARE1"),
    compare2 = @bitOffsetOf(InterruptBits, "COMPARE2"),
    compare3 = @bitOffsetOf(InterruptBits, "COMPARE3"),

    fn mask(event: Event) u32 {
        return @as(u32, 1) << @backingInt(event);
    }
};

const ble_enabled = !@import("builtin").is_test and microzig.options.hal.ble;

pub const Rtc = if (ble_enabled) enum(u1) {
    rtc2 = 1,

    pub const interrupt = Operations.interrupt;
    pub const apply = Operations.apply;
    pub const start = Operations.start;
    pub const stop = Operations.stop;
    pub const clear = Operations.clear;
    pub const counter = Operations.counter;
    pub const set_compare = Operations.set_compare;
    pub const event_endpoint = Operations.event_endpoint;
    pub const event_pending = Operations.event_pending;
    pub const clear_event = Operations.clear_event;
    pub const set_event_enabled = Operations.set_event_enabled;
    pub const set_interrupt = Operations.set_interrupt;
} else enum {
    rtc1,
    rtc2,

    pub const interrupt = Operations.interrupt;
    pub const apply = Operations.apply;
    pub const start = Operations.start;
    pub const stop = Operations.stop;
    pub const clear = Operations.clear;
    pub const counter = Operations.counter;
    pub const set_compare = Operations.set_compare;
    pub const event_endpoint = Operations.event_endpoint;
    pub const event_pending = Operations.event_pending;
    pub const clear_event = Operations.clear_event;
    pub const set_event_enabled = Operations.set_event_enabled;
    pub const set_interrupt = Operations.set_interrupt;
};

const Operations = struct {
    fn regs(rtc: Rtc) *volatile Regs {
        if (compatibility.chip != .nrf52840) compatibility.unsupported_chip("RTC");
        if (ble_enabled) return peripherals.RTC2;
        return switch (rtc) {
            .rtc1 => peripherals.RTC1,
            .rtc2 => peripherals.RTC2,
        };
    }

    fn interrupt(comptime rtc: Rtc) microzig.cpu.Interrupt {
        if (ble_enabled) return .RTC2;
        return switch (rtc) {
            .rtc1 => .RTC1,
            .rtc2 => .RTC2,
        };
    }

    /// Set the divider (prescaler + 1) of the 32.768 kHz LFCLK while stopped.
    fn apply(rtc: Rtc, prescaler: u12) void {
        regs(rtc).PRESCALER.write(.{ .PRESCALER = prescaler });
    }

    fn start(rtc: Rtc) void {
        regs(rtc).TASKS_START.write_raw(1);
    }

    /// The task is asynchronous. Allow up to 46 us on a running LFCLK (§6.22.8).
    fn stop(rtc: Rtc) void {
        regs(rtc).TASKS_STOP.write_raw(1);
    }

    /// The task is asynchronous. Allow up to 46 us on a running LFCLK (§6.22.8).
    fn clear(rtc: Rtc) void {
        regs(rtc).TASKS_CLEAR.write_raw(1);
    }

    fn counter(rtc: Rtc) u24 {
        return regs(rtc).COUNTER.read().COUNTER;
    }

    /// Set an absolute compare tick. While running, leave at least two ticks
    /// at the write. An old compare within the next two ticks can still fire.
    /// Program a stopped RTC for initial setup (§6.22.7).
    fn set_compare(rtc: Rtc, channel: u2, tick: u24) void {
        regs(rtc).CC[channel].write(.{ .COMPARE = tick });
    }

    fn event_register(rtc: Rtc, comptime event: Event) *volatile switch (event) {
        .tick => @FieldType(Regs, "EVENTS_TICK"),
        .overflow => @FieldType(Regs, "EVENTS_OVRFLW"),
        else => @typeInfo(@FieldType(Regs, "EVENTS_COMPARE")).array.child,
    } {
        const r = regs(rtc);
        return switch (event) {
            .tick => &r.EVENTS_TICK,
            .overflow => &r.EVENTS_OVRFLW,
            else => &r.EVENTS_COMPARE[@backingInt(event) - @backingInt(Event.compare0)],
        };
    }

    /// Enable event routing before using this endpoint with PPI.
    /// On nRF52840 (anomaly 179), avoid CPU access to this RTC's registers
    /// while waiting for a PPI-routed compare. Such access can trigger the
    /// routed task twice. The compare interrupt may still be enabled.
    fn event_endpoint(rtc: Rtc, comptime event: Event) *volatile anyopaque {
        return event_register(rtc, event);
    }

    fn event_pending(rtc: Rtc, comptime event: Event) bool {
        return event_register(rtc, event).raw != 0;
    }

    fn clear_event(rtc: Rtc, comptime event: Event) void {
        const reg = event_register(rtc, event);
        reg.write_raw(0);
        // PS v1.11 §6.1.8, Interrupt clearing.
        _ = reg.raw;
    }

    /// Enable an event for polling or PPI, independently of IRQ delivery.
    fn set_event_enabled(rtc: Rtc, event: Event, enabled: bool) void {
        const r = regs(rtc);
        if (enabled) r.EVTENSET.write_raw(event.mask()) else r.EVTENCLR.write_raw(event.mask());
    }

    fn set_interrupt(rtc: Rtc, event: Event, enabled: bool) void {
        const r = regs(rtc);
        if (enabled) {
            r.INTENSET.write_raw(event.mask());
        } else {
            r.INTENCLR.write_raw(event.mask());
            _ = r.INTENCLR.raw;
        }
    }
};
