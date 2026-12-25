const std = @import("std");
const mz = @import("microzig");
const hal = @import("../hal.zig");
const clocks = hal.clocks;
const gpio = hal.gpio;
const ownership = hal.ownership;
const sequence = @import("timer_sequence.zig");

pub const Instance = sequence.Instance;
pub const Rate = sequence.Rate;
pub const Compare = sequence.Compare;
pub const Error = error{ Timeout, InvalidRate, InvalidDuty, InvalidCompare, Busy, WrongMode };

pub const Output = struct {
    pin: gpio.Pin,
    inverted: bool = false,
    idle_high: bool = false,
};

pub fn resources(comptime instance: Instance, comptime outputs: [3]?Output) []const ownership.Resource {
    comptime {
        var claims: []const ownership.Resource = &.{.{ .peripheral = @field(ownership.Peripheral, @tagName(instance)) }};
        for (outputs) |output| if (output) |out| {
            validate_output(instance, out);
            claims = claims ++ .{ownership.Resource{ .pin = out.pin }};
        };
        return claims;
    }
}

fn validate_output(comptime instance: Instance, comptime output: Output) void {
    output.pin.validate();
    if (!sequence.can_route(instance, @backingInt(output.pin.port)))
        @compileError("TIMER instance cannot route a CC channel to the selected GPIO port");
}

pub fn Timer(comptime instance: Instance, comptime outputs: [3]?Output) type {
    if (instance == .TIMER1 and hal.options.time_base == .timer1)
        @compileError("TIMER1 belongs to the time base");
    comptime for (outputs) |output| if (output) |out| validate_output(instance, out);
    const p = mz.chip.peripherals;
    const regs = @field(p, @tagName(instance));
    const gate: clocks.Gate = switch (instance) {
        .TIMER0 => .timer0,
        .TIMER1 => .timer1,
        .TIMER2 => .timer2,
        .TIMER3 => .timer3,
        .TIMER4 => .timer4,
    };
    const route = &p.GPIO.TIMERROUTE[@backingInt(instance)];
    const Counter = @typeInfo(@FieldType(@TypeOf(regs.CNT).underlying_type, "CNT")).@"enum".tag_type;
    const max_count = std.math.maxInt(Counter);
    const cleanup_us = 100;

    return struct {
        const Self = @This();
        const Mode = enum { closed, idle, counter, compare, pwm_ready, pwm, stopping };
        mode: Mode = .closed,
        compare_armed: bool = false,
        rate: Rate = undefined,
        period_ticks: u32 = 0,

        fn prepare(self: *Self, limit: clocks.Deadline) Error!void {
            if (self.mode != .closed and self.mode != .idle) return error.Busy;
            if (limit.expired()) return error.Timeout;
            if (self.mode == .closed) clocks.enable(gate);
            self.mode = .stopping;
            if (Hardware.enabled(.{})) try sequence.stop(Hardware{}, limit);
            try sequence.disable(Hardware{}, limit);
            if (limit.expired()) return error.Timeout;
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{}));
            regs.IEN.write(hal.register_value(&regs.IEN, .{}));
            hal.write_alias_bits(&regs.IF, .clear, &.{"OF"});
        }

        fn divider(max_nominal_hz: u32) Error!u32 {
            if (max_nominal_hz == 0) return error.InvalidRate;
            const divisor = sequence.ceil_div(clocks.kernel_clock(gate).source_hz, max_nominal_hz);
            if (divisor > 1024) return error.InvalidRate;
            return @intCast(divisor);
        }

        /// Rates are nominal. The clock's error, `hal.clocks.timer_tolerance`,
        /// comes on top: up to 40 ppm from the crystal and 6 percent fast or
        /// 14 percent slow from FSRCO. Allow for it where a compare must not
        /// come early.
        pub fn start_counter(self: *Self, max_nominal_hz: u32, limit: clocks.Deadline) Error!Rate {
            const divisor = try divider(max_nominal_hz);
            try self.prepare(limit);
            try sequence.setup(Hardware{}, divisor, false, @splat(.off), max_count, limit);
            try sequence.start(Hardware{}, limit);
            self.rate = .{ .source_hz = clocks.kernel_clock(gate).source_hz, .divisor = divisor };
            self.mode = .counter;
            return self.rate;
        }

        /// Arm a compare at a positive count, with room for TOP above it.
        pub fn start_compare(self: *Self, max_nominal_hz: u32, trigger: u32, limit: clocks.Deadline) Error!Rate {
            const top = sequence.compare_top(trigger, max_count) orelse return error.InvalidCompare;
            const divisor = try divider(max_nominal_hz);
            try self.prepare(limit);
            try sequence.setup(Hardware{}, divisor, true, .{ .{ .compare = trigger }, .off, .off }, top, limit);
            try sequence.arm_compare(Hardware{}, limit);
            self.rate = .{ .source_hz = clocks.kernel_clock(gate).source_hz, .divisor = divisor };
            self.compare_armed = true;
            self.mode = .compare;
            return self.rate;
        }

        /// A timeout leaves the shot armed for a later wait or explicit stop.
        pub fn wait_compare(self: *Self, limit: clocks.Deadline) Error!Compare {
            if (self.mode != .compare) return error.WrongMode;
            const outcome = try sequence.finish_compare(Hardware{}, limit);
            self.compare_armed = false;
            self.mode = .idle;
            return outcome;
        }

        pub const PwmRate = struct {
            counter: Rate,
            period_ticks: u32,

            pub fn hz(self: PwmRate) u32 {
                const period_divisor = @as(u64, self.counter.divisor) * self.period_ticks;
                return @intCast(self.counter.source_hz / period_divisor);
            }
        };

        /// Duty entries for unrouted channels must be zero.
        pub fn configure_pwm(self: *Self, target_hz: u32, duty: [3]u32, limit: clocks.Deadline) Error!PwmRate {
            const timing = sequence.period_rate(clocks.kernel_clock(gate).source_hz, target_hz, max_count) orelse return error.InvalidRate;
            inline for (outputs, duty) |output, ticks| {
                if (ticks > timing.period or (output == null and ticks != 0)) return error.InvalidDuty;
            }
            try self.prepare(limit);
            var channels: [3]sequence.ChannelConfig = @splat(.off);
            inline for (outputs, duty, 0..) |output, ticks, channel| {
                if (output) |out| {
                    const pwm: sequence.PwmOutput = .{ .duty = ticks, .inverted = out.inverted };
                    out.pin.output(pwm.initial_high());
                    channels[channel] = .{ .pwm = pwm };
                    const pin_route = &@field(route.*, route_field(channel));
                    pin_route.write(hal.register_value(pin_route, .{ .PORT = @backingInt(out.pin.port), .PIN = out.pin.index }));
                }
            }
            try sequence.setup(Hardware{}, timing.rate.divisor, false, channels, timing.period - 1, limit);
            try sequence.enable_pwm(Hardware{}, limit);
            self.rate = timing.rate;
            self.period_ticks = timing.period;
            self.mode = .pwm_ready;
            return .{ .counter = timing.rate, .period_ticks = timing.period };
        }

        pub fn start_pwm(self: *Self, limit: clocks.Deadline) Error!void {
            if (self.mode != .pwm_ready) return error.WrongMode;
            try sequence.start(Hardware{}, limit);
            self.mode = .pwm;
        }

        pub fn set_duty(self: *Self, comptime channel: u2, ticks: u32, limit: clocks.Deadline) Error!void {
            comptime if (channel >= outputs.len or outputs[channel] == null) @compileError("PWM channel has no output");
            if (self.mode != .pwm) return error.WrongMode;
            if (ticks > self.period_ticks) return error.InvalidDuty;
            try sequence.update_duty(Hardware{}, channel, ticks, limit);
        }

        pub fn count(self: *const Self, limit: clocks.Deadline) Error!u32 {
            if (self.mode == .closed) return error.WrongMode;
            return sequence.count(Hardware{}, limit);
        }

        /// Stop remains retryable if synchronization times out.
        pub fn stop(self: *Self, limit: clocks.Deadline) Error!?Compare {
            if (self.mode == .closed or self.mode == .idle) return null;
            self.mode = .stopping;
            if (Hardware.enabled(.{})) try sequence.stop(Hardware{}, limit);
            const outcome = if (self.compare_armed) try sequence.finish_compare(Hardware{}, limit) else null;
            self.compare_armed = false;
            inline for (outputs) |output| if (output) |out| {
                out.pin.put(out.idle_high);
            };
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{}));
            self.mode = .idle;
            return outcome;
        }

        pub fn deinit(self: *Self) Error!void {
            if (self.mode == .closed) return;
            const limit = clocks.cpu_deadline(cleanup_us);
            _ = try self.stop(limit);
            self.mode = .stopping;
            try sequence.disable(Hardware{}, limit);
            clocks.disable(gate);
            self.mode = .closed;
        }

        const Hardware = struct {
            pub fn configure(_: @This(), divisor: u32, one_shot: bool) void {
                regs.CFG.write(hal.register_value(&regs.CFG, .{ .PRESC = divisor - 1, .OSMEN = @intFromBool(one_shot) }));
            }

            pub fn channel_config(_: @This(), comptime index: usize, channel: sequence.ChannelConfig) void {
                const cc = &regs.CC[index];
                cc.CFG.write(switch (channel) {
                    .off => hal.register_value(&cc.CFG, .{}),
                    .compare => hal.register_value(&cc.CFG, .{ .MODE = .OUTPUTCOMPARE }),
                    .pwm => |pwm| hal.register_value(&cc.CFG, .{ .MODE = .PWM, .COIST = @intFromBool(pwm.initial_active()) }),
                });
            }

            pub fn enable(_: @This()) void {
                regs.EN.write(hal.register_value(&regs.EN, .{ .EN = 1 }));
            }

            pub fn enabled(_: @This()) bool {
                return @backingInt(regs.EN.read().EN) != 0;
            }

            pub fn disable(_: @This()) void {
                regs.EN.write(hal.register_value(&regs.EN, .{ .EN = 0 }));
            }

            pub fn wait_disabled(_: @This(), limit: clocks.Deadline) bool {
                return clocks.wait_bits(&regs.EN, &.{ "EN", "DISABLING" }, false, limit);
            }

            pub fn write_count(_: @This(), ticks: u32) void {
                regs.CNT.write(hal.register_value(&regs.CNT, .{ .CNT = ticks }));
            }

            pub fn write_top(_: @This(), ticks: u32) void {
                regs.TOP.write(hal.register_value(&regs.TOP, .{ .TOP = ticks }));
            }

            pub fn channel_control(_: @This(), comptime index: usize, channel: sequence.ChannelConfig) void {
                const cc = &regs.CC[index];
                cc.CTRL.write(switch (channel) {
                    .off, .compare => hal.register_value(&cc.CTRL, .{}),
                    .pwm => |pwm| hal.register_value(&cc.CTRL, .{
                        .OUTINV = @intFromBool(pwm.inverted),
                        .COFOA = .SET,
                        .CMOA = .CLEAR,
                    }),
                });
            }

            pub fn active(_: @This(), comptime index: usize, ticks: u32) void {
                const cc = &regs.CC[index];
                cc.OC.write(hal.register_value(&cc.OC, .{ .OC = ticks }));
            }

            pub fn buffered(_: @This(), comptime index: usize, ticks: u32) void {
                const cc = &regs.CC[index];
                cc.OCB.write(hal.register_value(&cc.OCB, .{ .OCB = ticks }));
            }

            pub fn synchronized(_: @This(), limit: clocks.Deadline) bool {
                return clocks.wait_bits(&regs.STATUS, &.{"SYNCBUSY"}, false, limit);
            }

            pub fn connect_outputs(_: @This()) void {
                inline for (outputs, 0..) |output, channel| {
                    if (output != null) hal.write_alias_bits(&route.ROUTEEN, .set, &.{route_enable_field(channel)});
                }
            }

            pub fn wait_stopped(_: @This(), limit: clocks.Deadline) bool {
                return clocks.wait_bits(&regs.STATUS, &.{ "RUNNING", "SYNCBUSY" }, false, limit);
            }

            pub fn read_count(_: @This()) u32 {
                return @backingInt(regs.CNT.read().CNT);
            }

            pub fn stop(_: @This()) void {
                regs.CMD.write(hal.register_value(&regs.CMD, .{ .STOP = 1 }));
            }

            pub fn start(_: @This()) void {
                regs.CMD.write(hal.register_value(&regs.CMD, .{ .START = 1 }));
            }

            pub fn compare_pending(_: @This()) bool {
                return @backingInt(regs.IF.read().CC0) != 0;
            }

            pub fn clear_compare(_: @This()) void {
                hal.write_alias_bits(&regs.IF, .clear, &.{"CC0"});
            }
        };
    };
}

fn route_field(comptime channel: usize) []const u8 {
    return std.fmt.comptimePrint("CC{d}ROUTE", .{channel});
}

fn route_enable_field(comptime channel: usize) []const u8 {
    return std.fmt.comptimePrint("CC{d}PEN", .{channel});
}
