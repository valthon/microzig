//! Polled pulse counters on ESP32-S31. TRM §§28.4–28.5 and ESP-IDF pcnt_ll.h.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("../clocks/esp32_s31.zig");
const guard = @import("../primary_guard.zig");
const gpio_impl = @import("../gpio/esp32_s31.zig");
const logic = @import("s31.zig");
const gpio = microzig.hal.gpio;
const systimer = microzig.hal.systimer;
const p = microzig.chip.peripherals;

pub const Event = logic.Event;
pub const EdgeAction = logic.EdgeAction;
pub const ControlAction = logic.ControlAction;
pub const Input = struct { pin: gpio.Pin, invert: bool = false };
pub const Control = struct { input: Input, high: ControlAction = .keep, low: ControlAction = .keep };
pub const Channel = struct {
    signal: Input,
    rising: EdgeAction = .hold,
    falling: EdgeAction = .hold,
    control: ?Control = null,
};
pub const Config = struct {
    low_limit: i16 = -32768,
    high_limit: i16 = 32767,
    thresholds: [2]?i16 = @splat(null),
    filter_ns: u32 = 0,
    channels: [2]?Channel = @splat(null),
};
pub const Error = clocks.LeaseError || error{ ClockUpdateTimeout, UnsupportedRate, InvalidConfig, Timeout };
pub const Instance = enum { pcnt0, pcnt1 };
const Phase = enum { unconfigured, settling, stopped, counting };
var owners: [2]?*clocks.PeripheralLease = @splat(null);

/// Keep the handle stationary while owned. The caller owns the supplied pads.
pub fn Group(comptime instance: Instance) type {
    const first = instance == .pcnt0;
    const index = @backingInt(instance);
    const regs = if (first) p.PCNT0 else p.PCNT1;
    const inputs = gpio.signals.input;
    const pulse_base = @backingInt(if (first) inputs.pcnt0_sig_ch0_in0 else inputs.pcnt1_sig_ch0_in0);
    const control_base = @backingInt(if (first) inputs.pcnt0_ctrl_ch0_in0 else inputs.pcnt1_ctrl_ch0_in0);
    const clear_base = @backingInt(if (first) inputs.pcnt0_rst_in0 else inputs.pcnt1_rst_in0);

    return struct {
        const Self = @This();

        lease: clocks.PeripheralLease = .{},
        phases: [4]Phase = @splat(.unconfigured),
        faulted: bool = false,

        pub fn init(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (microzig.cpu.interrupt.current_level() != 0 or owners[index] != null) return error.Busy;
            try self.lease.claim(if (first) .pcnt0 else .pcnt1, .apb);
            self.lease.reset() catch |err| {
                try self.lease.deinit();
                return err;
            };
            regs.CTRL.modify(.{
                .CNT_PAUSE_U0 = 1,
                .CNT_PAUSE_U1 = 1,
                .CNT_PAUSE_U2 = 1,
                .CNT_PAUSE_U3 = 1,
                .PULSE_CNT_RST_U0 = 0,
                .PULSE_CNT_RST_U1 = 0,
                .PULSE_CNT_RST_U2 = 0,
                .PULSE_CNT_RST_U3 = 0,
            });
            owners[index] = &self.lease;
        }

        pub fn configure(self: *Self, unit: u2, config: Config) Error!void {
            guard.require_primary();
            const masked = microzig.cpu.interrupt.dispatch_masked();
            const wait_ticks = prepare: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.require_ready();
                if (masked) return error.Busy;
                switch (self.phases[unit]) {
                    .counting, .settling => return error.Busy,
                    .unconfigured, .stopped => {},
                }
                const settings: logic.Settings = .{
                    .low_limit = config.low_limit,
                    .high_limit = config.high_limit,
                    .thresholds = config.thresholds,
                    .filter_ns = config.filter_ns,
                };
                const cycles = try logic.filter_cycles(settings, self.lease.rate_hz);
                var modes: [2]logic.Mode = @splat(.{});
                for (config.channels, &modes) |maybe_channel, *mode| {
                    if (maybe_channel) |channel| {
                        gpio_impl.assert_usb_disabled(@backingInt(channel.signal.pin));
                        mode.rising = channel.rising;
                        mode.falling = channel.falling;
                        if (channel.control) |control| {
                            gpio_impl.assert_usb_disabled(@backingInt(control.input.pin));
                            mode.high = control.high;
                            mode.low = control.low;
                        }
                    }
                }

                self.phases[unit] = .settling;
                const words = logic.words(settings, cycles, modes);
                limits[unit].write_raw(words.conf2);
                thresholds[unit].write_raw(words.conf1);
                modes_registers[unit].write_raw(words.conf0);
                for (config.channels, 0..) |maybe_channel, i| {
                    const offset = @as(u8, @intCast(i)) * 4 + @as(u8, unit);
                    const channel = maybe_channel orelse {
                        route(pulse_base + offset, null);
                        route(control_base + offset, null);
                        continue;
                    };
                    route(pulse_base + offset, channel.signal);
                    route(control_base + offset, if (channel.control) |control| control.input else null);
                }
                gpio_impl.set_input_constant(clear_base + @as(u8, unit), 0);
                break :prepare logic.settle_us(cycles, self.lease.rate_hz) * @as(u32, @intCast(systimer.ticks_per_us()));
            };

            const settled = wait_for_filter(wait_ticks);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            settled catch |err| {
                self.phases[unit] = .unconfigured;
                return err;
            };
            clear_counter(unit);
            regs.INT_CLR.write_raw(unit_bit(unit));
            self.phases[unit] = .stopped;
        }

        pub fn start(self: *Self, unit: u2) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_unit(unit);
            regs.CTRL.write_raw(regs.CTRL.raw & ~(clear_bit(unit) << 1));
            self.phases[unit] = .counting;
        }

        pub fn stop(self: *Self, unit: u2) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_unit(unit);
            regs.CTRL.write_raw(regs.CTRL.raw | (clear_bit(unit) << 1));
            self.phases[unit] = .stopped;
        }

        pub fn clear(self: *Self, unit: u2) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_unit(unit);
            clear_counter(unit);
        }

        pub fn count(self: *Self, unit: u2) Error!i16 {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_unit(unit);
            return @bitCast(counters[unit].read().PULSE_CNT_U);
        }

        pub fn take_event(self: *Self, unit: u2) Error!?Event {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_unit(unit);
            const bit = unit_bit(unit);
            if (regs.INT_RAW.raw & bit == 0) return null;
            // A racing event can be reported twice. It remains pending if it
            // arrives after this acknowledgement.
            regs.INT_CLR.write_raw(bit);
            return logic.event(statuses[unit].raw);
        }

        pub fn deinit(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (microzig.cpu.interrupt.current_level() != 0) return error.Busy;
            if (owners[index] != &self.lease) return;
            for (self.phases) |phase| {
                if (phase == .counting or phase == .settling) return error.Busy;
            }
            try self.lease.check_reset();
            self.faulted = true;
            try self.lease.reset();
            try self.lease.deinit();
            owners[index] = null;
            self.* = .{};
        }

        fn require_ready(self: *const Self) error{Unavailable}!void {
            if (owners[index] != &self.lease or self.faulted) return error.Unavailable;
        }

        fn require_unit(self: *const Self, unit: u2) error{Unavailable}!void {
            try self.require_ready();
            switch (self.phases[unit]) {
                .unconfigured, .settling => return error.Unavailable,
                .stopped, .counting => {},
            }
        }

        fn clear_counter(unit: u2) void {
            const word = regs.CTRL.raw;
            regs.CTRL.write_raw(word | clear_bit(unit));
            regs.CTRL.write_raw(word & ~clear_bit(unit));
        }

        const modes_registers = registers("_CONF0");
        const thresholds = registers("_CONF1");
        const limits = registers("_CONF2");
        const counters = registers("_CNT");
        const statuses = registers("_STATUS");

        fn registers(comptime suffix: []const u8) [4]@TypeOf(&@field(regs, "U0" ++ suffix)) {
            var result: [4]@TypeOf(&@field(regs, "U0" ++ suffix)) = undefined;
            for (&result, 0..) |*reg, i| {
                reg.* = @ptrCast(&@field(regs, std.fmt.comptimePrint("U{d}{s}", .{ i, suffix })));
            }
            return result;
        }
    };
}

fn wait_for_filter(ticks: u32) error{Timeout}!void {
    if (ticks == 0) return;
    const timer = systimer.unit(0);
    const start = try timer.try_read();
    for (0..ticks) |_| {
        const now = try timer.try_read();
        if (now -% start >= ticks) return;
    }
    return error.Timeout;
}

fn route(signal: u8, input: ?Input) void {
    if (input) |pad| {
        gpio_impl.set_input_signal(signal, @backingInt(pad.pin), pad.invert);
    } else {
        gpio_impl.set_input_constant(signal, 0);
    }
}

fn unit_bit(unit: u2) u32 {
    return @as(u32, 1) << unit;
}

fn clear_bit(unit: u2) u32 {
    return @as(u32, 1) << (@as(u3, unit) * 2);
}
