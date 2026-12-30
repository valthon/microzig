//! Pulse-width signals from the timers for control applications. A new duty counts from the next period, so every pulse
//! is whole. See docs/design/samd21-pwm.md. "DS" is DS40001882L, "ER" DS80000760M.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const control_timers = @import("control_timers.zig");
const power_holds = @import("power_holds.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;

pub const Timer = control_timers.Timer;

pub const Output = struct {
    pin: Pin,
    /// Low for the active part of the period.
    inverted: bool = false,
    /// The level whenever the PWM is not running.
    idle_high: bool = false,
};

pub const Prescaler = enum(u3) {
    div1,
    div2,
    div4,
    div8,
    div16,
    div64,
    div256,
    div1024,

    pub fn divisor(prescaler: Prescaler) u32 {
        return switch (prescaler) {
            .div1 => 1,
            .div2 => 2,
            .div4 => 4,
            .div8 => 8,
            .div16 => 16,
            .div64 => 64,
            .div256 => 256,
            .div1024 => 1024,
        };
    }
};

pub const StartError = clocks.Error || error{ Busy, InvalidDuty, InvalidRate, Stopped };
pub const UpdateError = error{ InvalidDuty, Timeout, WrongMode };

pub fn channel_count(timer: Timer) usize {
    return switch (timer) {
        .tcc0 => 4,
        .tcc1, .tcc2 => 2,
    };
}

/// One timer with a pad on one or more of its channels. The state is in the type. A running PWM keeps `power.sleep` at
/// idle. A panic does not stop it, so the panic handler of a program that moves something calls `stop`.
pub fn Pwm(comptime timer: Timer, comptime outputs: [channel_count(timer)]?Output) type {
    return struct {
        const Self = Driver(timer, outputs, clocks.main_hz, Registers);
        const instance = @field(microzig.chip.peripherals, upper_name(timer));

        pub const PwmRate = Self.PwmRate;

        var driver: Self = .{ .io = .{} };

        /// The fastest rate that is not above `target_hz`, with the most steps.
        pub fn rate(target_hz: u32) error{InvalidRate}!PwmRate {
            return Self.rate(target_hz);
        }

        /// Duties are active ticks by channel, from 0 to `period_ticks`, and 0 for a channel without a pad. The first
        /// pulse begins with the next period. `Stopped` if a handler has called `stop` meanwhile.
        pub fn start(pwm_rate: PwmRate, duties: [outputs.len]u32) StartError!void {
            try driver.start(pwm_rate, duties);
        }

        /// Counts from the next period. The last of several calls in a period wins.
        pub fn set_duty(comptime channel: u2, ticks: u32) UpdateError!void {
            try driver.set_duty(channel, ticks);
        }

        /// All of them count from the same period.
        pub fn set_duties(duties: [outputs.len]u32) UpdateError!void {
            try driver.set_duties(duties);
        }

        /// Turns the pads to their idle level before it waits for anything. Works in any handler, whatever it has
        /// interrupted. After a `Timeout` the pads are at rest and the timer is not free, and it can be called again.
        pub fn stop() error{Timeout}!void {
            try driver.stop();
        }

        const Registers = struct {
            fn registers(_: Registers) @TypeOf(instance) {
                return instance;
            }

            fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
                return microzig.interrupt.enter_critical_section();
            }

            pub fn timeout(_: Registers, us: u32) time.Timeout {
                return .init(us);
            }

            fn claim_timer(_: Registers) error{Busy}!void {
                try control_timers.claim(&.{timer});
            }

            fn release_timer(_: Registers) void {
                control_timers.release(&.{timer});
            }

            fn prevent_standby(_: Registers) void {
                power_holds.hold(.pwm);
            }

            fn allow_standby(_: Registers) void {
                power_holds.release(.pwm);
            }

            fn connect_clock(_: Registers) clocks.Error!void {
                clocks.open_bus(@field(clocks.Bus, @tagName(timer)));
                try clocks.connect(switch (timer) {
                    .tcc0, .tcc1 => .TCC0_TCC1,
                    .tcc2 => .TCC2_TC3,
                }, .GCLK0);
            }

            fn put(_: Registers, pin: Pin, level: u1) void {
                pin.put(level);
            }

            fn set_direction(_: Registers, pin: Pin, direction: Pin.Direction) void {
                pin.set_direction(direction);
            }

            fn set_input_enable(_: Registers, pin: Pin, enabled: bool) void {
                pin.set_input_enable(enabled);
            }

            fn set_function(_: Registers, pin: Pin, function: ?Pin.Function) void {
                pin.set_function(function);
            }
        };
    };
}

fn upper_name(comptime timer: Timer) []const u8 {
    return switch (timer) {
        .tcc0 => "TCC0",
        .tcc1 => "TCC1",
        .tcc2 => "TCC2",
    };
}

/// `WO[output]` of a timer on a pad.
pub const Route = struct { function: Pin.Function, output: u3 };
pub const RouteError = error{ NoOutput, WrongChannel, MissingOnRevisionA };

/// Finds the pad in DS Table 7-1.
pub fn route(timer: Timer, channel: usize, pin: Pin) RouteError!Route {
    // ER 1.16.18.
    if (timer == .tcc0 and pin.port == .a and (pin.number == 16 or pin.number == 17)) return error.MissingOnRevisionA;
    const found = find_output(timer, pin) orelse return error.NoOutput;
    // DS Table 31-4, with WEXCTRL.OTMX at 0.
    if (found.output % channel_count(timer) != channel) return error.WrongChannel;
    return found;
}

fn find_output(timer: Timer, pin: Pin) ?Route {
    const function: Pin.Function, const output: u3 = switch (timer) {
        .tcc0 => switch (pin.port) {
            .a => switch (pin.number) {
                4, 8 => .{ .e, 0 },
                5, 9 => .{ .e, 1 },
                10, 18 => .{ .f, 2 },
                11, 19 => .{ .f, 3 },
                14, 22 => .{ .f, 4 },
                15, 23 => .{ .f, 5 },
                12, 20 => .{ .f, 6 },
                13, 21 => .{ .f, 7 },
                else => return null,
            },
            .b => switch (pin.number) {
                10 => .{ .f, 4 },
                11 => .{ .f, 5 },
                else => return null,
            },
        },
        .tcc1 => switch (pin.port) {
            .a => switch (pin.number) {
                6, 10, 30 => .{ .e, 0 },
                7, 11, 31 => .{ .e, 1 },
                8, 24 => .{ .f, 2 },
                9, 25 => .{ .f, 3 },
                else => return null,
            },
            .b => return null,
        },
        .tcc2 => switch (pin.port) {
            .a => switch (pin.number) {
                0, 12, 16 => .{ .e, 0 },
                1, 13, 17 => .{ .e, 1 },
                else => return null,
            },
            .b => return null,
        },
    };
    return .{ .function = function, .output = output };
}

fn require_route(comptime timer: Timer, comptime channel: usize, comptime pin: Pin) Route {
    const pad = std.fmt.comptimePrint("P{c}{d:0>2}", .{ std.ascii.toUpper(@tagName(pin.port)[0]), pin.number });
    return route(timer, channel, pin) catch |err| @compileError(switch (err) {
        error.NoOutput => upper_name(timer) ++ " has no output on " ++ pad,
        error.WrongChannel => std.fmt.comptimePrint("{s} belongs to channel {d} of {s}, not to channel {d}", .{
            pad, find_output(timer, pin).?.output % channel_count(timer), upper_name(timer), channel,
        }),
        error.MissingOnRevisionA => pad ++ " has no output of TCC0 on silicon revision A (ER 1.16.18). Use TCC2",
    });
}

/// The driver's state machine. `Io` gives the registers of the timer, the pads, the claim and the critical sections, so
/// that host tests can run it on a model.
pub fn Driver(
    comptime timer: Timer,
    comptime outputs: [channel_count(timer)]?Output,
    comptime clock_hz: u32,
    comptime Io: type,
) type {
    const routes: [outputs.len]?Route = comptime blk: {
        var found: [outputs.len]?Route = @splat(null);
        for (outputs, &found, 0..) |output, *slot, channel| {
            if (output) |out| slot.* = require_route(timer, channel, out.pin);
        }
        for (found) |slot| if (slot != null) break :blk found;
        @compileError("a PWM needs a pad on at least one channel");
    };

    return struct {
        const Self = @This();
        const Phase = enum { off, starting, running, stopping, stuck };

        /// One less than the counter could do, so that a full duty still fits the compare register (DS Table 7-7).
        const max_period_ticks = switch (timer) {
            .tcc0, .tcc1 => 0xff_ffff,
            .tcc2 => 0xffff,
        };

        /// Of this driver alone, since another timer can have another width.
        pub const PwmRate = struct {
            prescaler: Prescaler,
            period_ticks: u32,

            /// Rounded down.
            pub fn hz(self: PwmRate) u32 {
                return @intCast(clock_hz / (@as(u64, self.prescaler.divisor()) * self.period_ticks));
            }

            /// The nearest number of ticks. One that is too large for a `u32` becomes a duty that every call refuses.
            pub fn ticks_for_us(self: PwmRate, us: u32) u32 {
                const divisor = @as(u64, self.prescaler.divisor()) * 1_000_000;
                return std.math.lossyCast(u32, (@as(u64, us) * clock_hz + divisor / 2) / divisor);
            }
        };

        io: Io,
        phase: Phase = .off,
        /// Found by `start` when it is about to give the pads away.
        stop_requested: bool = false,
        /// Valid in `running`.
        period_ticks: u32 = 0,

        pub fn rate(target_hz: u32) error{InvalidRate}!PwmRate {
            if (target_hz == 0 or target_hz > clock_hz / 2) return error.InvalidRate;
            for (std.enums.values(Prescaler)) |prescaler| {
                const ticks_hz = @as(u64, prescaler.divisor()) * target_hz;
                const period_ticks = (clock_hz + ticks_hz - 1) / ticks_hz;
                if (period_ticks <= max_period_ticks)
                    return .{ .prescaler = prescaler, .period_ticks = @intCast(period_ticks) };
            }
            return error.InvalidRate;
        }

        pub fn start(self: *Self, pwm_rate: PwmRate, duties: [outputs.len]u32) StartError!void {
            if (pwm_rate.period_ticks < 2 or pwm_rate.period_ticks > max_period_ticks) return error.InvalidRate;
            try check_duties(duties, pwm_rate.period_ticks);
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                if (self.phase != .off) return error.Busy;
                try self.io.claim_timer();
                self.io.prevent_standby();
                self.stop_requested = false;
                self.phase = .starting;
            }
            self.start_up(pwm_rate, duties) catch |err| {
                {
                    const cs = self.io.enter_critical_section();
                    defer cs.leave();
                    self.phase = .stopping;
                }
                try self.shut_down();
                return err;
            };
        }

        fn start_up(self: *Self, pwm_rate: PwmRate, duties: [outputs.len]u32) StartError!void {
            const io = self.io;
            self.period_ticks = pwm_rate.period_ticks;
            try io.connect_clock();
            const timer_registers = io.registers();
            try control_timers.reset(io, timer_registers);
            const control = @as(u32, @backingInt(pwm_rate.prescaler)) << 8;
            timer_registers.CTRLA.write_raw(control);
            timer_registers.WAVE.write_raw(2); // Normal PWM.
            timer_registers.DRVCTRL.write_raw(inverted_outputs());
            // The one register that keeps its value through the reset (DS 31.8.8).
            timer_registers.DBGCTRL.write_raw(0);
            timer_registers.PER.write_raw(pwm_rate.period_ticks - 1);
            for (timer_registers.CC[0..outputs.len]) |*compare| compare.write_raw(0);
            try control_timers.synchronize(io, timer_registers, control_timers.all_bits);

            self.rest_pads();
            timer_registers.CTRLA.write_raw(control | enable);
            // Locked, so that all duties begin together after the pads have changed hands.
            timer_registers.CTRLBSET.write_raw(lock_update);
            try control_timers.synchronize(io, timer_registers, control_timers.all_bits);
            inline for (routes, duties, 0..) |found, ticks, channel| if (found != null) self.write_duty(channel, ticks);
            try control_timers.synchronize(io, timer_registers, control_timers.all_bits);

            const cs = io.enter_critical_section();
            defer cs.leave();
            if (self.stop_requested) return error.Stopped;
            inline for (outputs, routes) |output, found| {
                if (output) |out| io.set_function(out.pin, found.?.function);
            }
            timer_registers.CTRLBCLR.write_raw(lock_update);
            self.phase = .running;
        }

        pub fn set_duty(self: *Self, comptime channel: u2, ticks: u32) UpdateError!void {
            comptime if (channel >= outputs.len or outputs[channel] == null) @compileError("this PWM channel has no pad");
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.phase != .running) return error.WrongMode;
            if (ticks > self.period_ticks) return error.InvalidDuty;
            try self.lock_duties();
            self.write_duty(channel, ticks);
            try self.unlock_duties();
        }

        pub fn set_duties(self: *Self, duties: [outputs.len]u32) UpdateError!void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.phase != .running) return error.WrongMode;
            try check_duties(duties, self.period_ticks);
            try self.lock_duties();
            inline for (routes, duties, 0..) |found, ticks, channel| if (found != null) self.write_duty(channel, ticks);
            try self.unlock_duties();
        }

        /// The end of a period copies nothing from here on, not even a duty that already waits. A write that meets the end
        /// of a period without this never counts.
        fn lock_duties(self: *Self) error{Timeout}!void {
            const timer_registers = self.io.registers();
            try control_timers.synchronize(self.io, timer_registers, lock_busy);
            timer_registers.CTRLBSET.write_raw(lock_update);
            // An earlier duty can still be on its way.
            try control_timers.synchronize(self.io, timer_registers, lock_busy | buffers_busy);
        }

        fn unlock_duties(self: *Self) error{Timeout}!void {
            const timer_registers = self.io.registers();
            try control_timers.synchronize(self.io, timer_registers, buffers_busy);
            timer_registers.CTRLBCLR.write_raw(lock_update);
        }

        pub fn stop(self: *Self) error{Timeout}!void {
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                switch (self.phase) {
                    .off, .stopping => return,
                    .running, .stuck => {
                        self.rest_pads();
                        self.phase = .stopping;
                    },
                    .starting => {
                        self.rest_pads();
                        self.stop_requested = true;
                        return;
                    },
                }
            }
            try self.shut_down();
        }

        /// The caller has entered `stopping`.
        fn shut_down(self: *Self) error{Timeout}!void {
            const result = control_timers.reset(self.io, self.io.registers());
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            result catch |err| {
                self.phase = .stuck;
                return err;
            };
            self.phase = .off;
            self.io.allow_standby();
            self.io.release_timer();
        }

        /// To the GPIO, at the idle level.
        fn rest_pads(self: *Self) void {
            inline for (outputs) |output| if (output) |out| {
                self.io.put(out.pin, @intFromBool(out.idle_high));
                self.io.set_direction(out.pin, .out);
                self.io.set_function(out.pin, null);
                self.io.set_input_enable(out.pin, true);
            };
        }

        /// The output goes inactive when the counter gets to this value (DS 31.6.2.5.5). It never gets to a full duty,
        /// which is one more than `PER`.
        fn write_duty(self: *Self, comptime channel: usize, ticks: u32) void {
            self.io.registers().CCB[channel].write_raw(ticks);
        }

        fn check_duties(duties: [outputs.len]u32, period_ticks: u32) error{InvalidDuty}!void {
            for (outputs, duties) |output, ticks| {
                if (ticks > period_ticks or (output == null and ticks != 0)) return error.InvalidDuty;
            }
        }

        fn inverted_outputs() u32 {
            comptime var bits: u32 = 0;
            comptime for (outputs, routes) |output, found| {
                if (output) |out| if (out.inverted) {
                    bits |= 1 << (16 + @as(u5, found.?.output)); // INVEN
                };
            };
            return bits;
        }
    };
}

/// `CTRLA.ENABLE`.
const enable = 1 << 1;
/// `CTRLBSET.LUPD` and `CTRLBCLR.LUPD`.
const lock_update = 1 << 1;
/// `SYNCBUSY.CTRLB`.
const lock_busy = 1 << 2;
const buffers_busy = buffer_busy(0) | buffer_busy(1) | buffer_busy(2) | buffer_busy(3);

/// `SYNCBUSY.CCBx`.
fn buffer_busy(comptime channel: u2) u32 {
    return 1 << (19 + @as(u5, channel));
}
