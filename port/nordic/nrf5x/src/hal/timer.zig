//! nRF52840 TIMER peripheral (Product Specification v1.11, §6.30).
const std = @import("std");
const microzig = @import("microzig");
const compatibility = @import("compatibility.zig");
const peripherals = microzig.chip.peripherals;
const Regs = microzig.chip.types.peripherals.TIMER0;

pub const Config = struct {
    mode: enum { timer, counter } = .timer,
    width: enum { bits8, bits16, bits24, bits32 } = .bits32,
    prescaler: u4 = 4,
};

pub const Shortcuts = struct {
    clear: bool = false,
    stop: bool = false,
};

const ble_enabled = microzig.options.hal.ble;

pub const Timer = if (ble_enabled) enum(u3) {
    timer1 = 1,
    timer2 = 2,
    timer3 = 3,
    timer4 = 4,

    pub const interrupt = Operations.interrupt;
    pub const apply = Operations.apply;
    pub const start = Operations.start;
    pub const stop = Operations.stop;
    pub const stop_endpoint = Operations.stop_endpoint;
    pub const shutdown = Operations.shutdown;
    pub const quiesce = Operations.quiesce;
    pub const clear = Operations.clear;
    pub const count = Operations.count;
    pub const capture = Operations.capture;
    pub const capture_endpoint = Operations.capture_endpoint;
    pub const captured = Operations.captured;
    pub const set_compare = Operations.set_compare;
    pub const compare_endpoint = Operations.compare_endpoint;
    pub const compare_pending = Operations.compare_pending;
    pub const clear_compare = Operations.clear_compare;
    pub const set_compare_interrupt = Operations.set_compare_interrupt;
    pub const set_shortcuts = Operations.set_shortcuts;
} else enum {
    timer0,
    timer1,
    timer2,
    timer3,
    timer4,

    pub const interrupt = Operations.interrupt;
    pub const apply = Operations.apply;
    pub const start = Operations.start;
    pub const stop = Operations.stop;
    pub const stop_endpoint = Operations.stop_endpoint;
    pub const shutdown = Operations.shutdown;
    pub const quiesce = Operations.quiesce;
    pub const clear = Operations.clear;
    pub const count = Operations.count;
    pub const capture = Operations.capture;
    pub const capture_endpoint = Operations.capture_endpoint;
    pub const captured = Operations.captured;
    pub const set_compare = Operations.set_compare;
    pub const compare_endpoint = Operations.compare_endpoint;
    pub const compare_pending = Operations.compare_pending;
    pub const clear_compare = Operations.clear_compare;
    pub const set_compare_interrupt = Operations.set_compare_interrupt;
    pub const set_shortcuts = Operations.set_shortcuts;
};

const Operations = struct {
    fn regs(timer: Timer) *volatile Regs {
        if (compatibility.chip != .nrf52840) compatibility.unsupported_chip("TIMER");
        if (ble_enabled) return ([_]*volatile Regs{ peripherals.TIMER1, peripherals.TIMER2, peripherals.TIMER3, peripherals.TIMER4 })[@backingInt(timer) - 1];
        return switch (timer) {
            .timer0 => peripherals.TIMER0,
            .timer1 => peripherals.TIMER1,
            .timer2 => peripherals.TIMER2,
            .timer3 => peripherals.TIMER3,
            .timer4 => peripherals.TIMER4,
        };
    }

    fn interrupt(comptime timer: Timer) microzig.cpu.Interrupt {
        if (ble_enabled) return ([_]microzig.cpu.Interrupt{ .TIMER1, .TIMER2, .TIMER3, .TIMER4 })[@backingInt(timer) - 1];
        return switch (timer) {
            .timer0 => .TIMER0,
            .timer1 => .TIMER1,
            .timer2 => .TIMER2,
            .timer3 => .TIMER3,
            .timer4 => .TIMER4,
        };
    }

    fn channel_index(comptime timer: Timer, comptime channel: u3) usize {
        const count_limit = switch (timer) {
            .timer3, .timer4 => 6,
            else => 4,
        };
        if (channel >= count_limit) @compileError("invalid TIMER capture/compare channel");
        return channel;
    }

    /// Configure a stopped timer. The tick rate in timer mode is 16 MHz / 2^prescaler.
    fn apply(timer: Timer, config: Config) error{InvalidPrescaler}!void {
        if (config.prescaler > 9) return error.InvalidPrescaler;
        const r = regs(timer);
        r.MODE.write(.{ .MODE = switch (config.mode) {
            .timer => .Timer,
            .counter => .LowPowerCounter,
        } });
        r.BITMODE.write(.{ .BITMODE = switch (config.width) {
            .bits8 => .@"08Bit",
            .bits16 => .@"16Bit",
            .bits24 => .@"24Bit",
            .bits32 => .@"32Bit",
        } });
        r.PRESCALER.write(.{ .PRESCALER = config.prescaler });
    }

    fn start(timer: Timer) void {
        regs(timer).TASKS_START.write_raw(1);
    }

    /// On affected nRF52840 silicon (anomaly 78), STOP alone leaves excess
    /// current. For low-power shutdown, call `shutdown` afterwards.
    fn stop(timer: Timer) void {
        regs(timer).TASKS_STOP.write_raw(1);
    }

    /// The task that stops the timer, for PPI.
    fn stop_endpoint(timer: Timer) *volatile @FieldType(Regs, "TASKS_STOP") {
        return &regs(timer).TASKS_STOP;
    }

    /// Remove the current that a stopped timer keeps drawing (nRF52840 anomaly 78).
    fn shutdown(timer: Timer) void {
        regs(timer).TASKS_SHUTDOWN.write_raw(1);
    }

    /// Stop the timer and drop every shortcut and interrupt that an earlier user left enabled.
    fn quiesce(timer: Timer) void {
        const r = regs(timer);
        r.TASKS_STOP.write_raw(1);
        r.SHORTS.write(.{});
        r.INTENCLR.write_raw(0xffff_ffff);
        // PS v1.11 §6.1.8, Interrupt clearing.
        _ = r.INTENCLR.raw;
    }

    fn clear(timer: Timer) void {
        regs(timer).TASKS_CLEAR.write_raw(1);
    }

    fn count(timer: Timer) void {
        regs(timer).TASKS_COUNT.write_raw(1);
    }

    /// Capture overwrites the channel's compare value.
    fn capture(comptime timer: Timer, comptime channel: u3) u32 {
        const i = comptime channel_index(timer, channel);
        const r = regs(timer);
        r.TASKS_CAPTURE[i].write_raw(1);
        return r.CC[i].read().CC;
    }

    /// The task that copies the counter to the channel's register, for PPI.
    fn capture_endpoint(comptime timer: Timer, comptime channel: u3) *volatile @typeInfo(@FieldType(Regs, "TASKS_CAPTURE")).array.child {
        return &regs(timer).TASKS_CAPTURE[comptime channel_index(timer, channel)];
    }

    /// The channel's register as it is, without a new capture.
    fn captured(comptime timer: Timer, comptime channel: u3) u32 {
        return regs(timer).CC[comptime channel_index(timer, channel)].read().CC;
    }

    /// Hardware uses the low bits selected by BITMODE.
    fn set_compare(comptime timer: Timer, comptime channel: u3, value: u32) void {
        regs(timer).CC[comptime channel_index(timer, channel)].write(.{ .CC = value });
    }

    fn compare_endpoint(comptime timer: Timer, comptime channel: u3) *volatile @typeInfo(@FieldType(Regs, "EVENTS_COMPARE")).array.child {
        return &regs(timer).EVENTS_COMPARE[comptime channel_index(timer, channel)];
    }

    fn compare_pending(comptime timer: Timer, comptime channel: u3) bool {
        return compare_endpoint(timer, channel).raw != 0;
    }

    fn clear_compare(comptime timer: Timer, comptime channel: u3) void {
        const event = compare_endpoint(timer, channel);
        event.write_raw(0);
        // PS v1.11 §6.1, Interrupt clearing.
        _ = event.raw;
    }

    fn set_compare_interrupt(comptime timer: Timer, comptime channel: u3, enabled: bool) void {
        const field = comptime std.fmt.comptimePrint("COMPARE{d}", .{channel_index(timer, channel)});
        const r = regs(timer);
        const mask = 1 << @bitOffsetOf(@TypeOf(r.INTENSET).underlying_type, field);
        if (enabled) {
            r.INTENSET.write_raw(mask);
        } else {
            r.INTENCLR.write_raw(mask);
            _ = r.INTENCLR.raw;
        }
    }

    /// With the STOP shortcut, also trigger TASKS_SHUTDOWN after the timer
    /// has stopped if low current is required (nRF52840 anomaly 78).
    fn set_shortcuts(comptime timer: Timer, comptime channel: u3, shortcuts: Shortcuts) void {
        const i = comptime channel_index(timer, channel);
        const clear_field = comptime std.fmt.comptimePrint("COMPARE{d}_CLEAR", .{i});
        const stop_field = comptime std.fmt.comptimePrint("COMPARE{d}_STOP", .{i});
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();

        const r = regs(timer);
        var value = r.SHORTS.read();
        @field(value, clear_field) = if (shortcuts.clear) .Enabled else .Disabled;
        @field(value, stop_field) = if (shortcuts.stop) .Enabled else .Disabled;
        r.SHORTS.write(value);
    }
};
