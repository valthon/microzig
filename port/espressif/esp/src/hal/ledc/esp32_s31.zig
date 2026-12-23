//! Fixed-duty PWM on ESP32-S31. TRM §30.4 and ESP-IDF ledc_ll.h.
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const clocks = @import("../clocks/esp32_s31.zig");
const guard = @import("../primary_guard.zig");
const gpio_impl = @import("../gpio/esp32_s31.zig");
const logic = @import("s31.zig");
const gpio = microzig.hal.gpio;
const p = microzig.chip.peripherals;

pub const TimerConfig = logic.TimerConfig;
pub const StartConfig = struct { timer: u2, pin: gpio.Pin, duty: u32, idle_level: u1 = 0 };
pub const Error = clocks.LeaseError || error{ ClockUpdateTimeout, InvalidConfig, InvalidDuty, UnsupportedRate };
pub const Instance = enum { ledc0, ledc1 };
const Range = packed struct(u32) { up: bool, cycles: u10, scale: u10, steps: u10, reserved: u1 = 0 };

var owners: [2]?*logic.State = @splat(null);

/// Keep the handle stationary while owned. The caller owns the pads it supplies;
/// `start` leaves their HP drive strength, pulls and open-drain setting as they
/// are and takes pads 0–7 out of the LP IO MUX.
pub fn Group(comptime instance: Instance) type {
    const first = instance == .ledc0;
    const index = @backingInt(instance);
    const regs = if (first) p.LEDC0 else p.LEDC1;
    const clock_word = &p.HP_SYS_CLKRST.LEDC_CTRL0;
    const clock_field = if (first) "REG_LEDC0_CLK_SRC_SEL" else "REG_LEDC1_CLK_SRC_SEL";
    const memory = if (first) &p.HP_SYS.LEDC0_MEM_LP_CTRL else &p.HP_SYS.LEDC1_MEM_LP_CTRL;
    const signal_base = @backingInt(if (first) gpio.signals.output.ledc0_ls_sig_out_pad_out0 else gpio.signals.output.ledc1_ls_sig_out_pad_out0);

    return struct {
        const Self = @This();

        lease: clocks.PeripheralLease = .{},
        state: logic.State = .{},
        previous_clock: u2 = undefined,
        previous_memory: u32 = undefined,
        faulted: bool = false,
        /// Channels stopped since their last start.
        stopped: [8]bool = @splat(false),

        pub fn init(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (microzig.cpu.interrupt.current_level() != 0 or owners[index] != null) return error.Busy;
            try self.lease.claim(if (first) .ledc0 else .ledc1, .xtal);
            self.lease.reset() catch |err| {
                try self.lease.deinit();
                return err;
            };
            self.previous_clock = @field(clock_word.read(), clock_field);
            self.previous_memory = memory.raw;
            set_source(0);
            if (first) {
                shared.modify(memory, .{ .LEDC0_MEM_FORCE_CTRL = 1, .LEDC0_MEM_LP_EN = 0 });
            } else {
                shared.modify(memory, .{ .LEDC1_MEM_FORCE_CTRL = 1, .LEDC1_MEM_LP_EN = 0 });
            }
            owners[index] = &self.state;
        }

        pub fn configure_timer(self: *Self, timer: u2, config: TimerConfig) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_ready();
            try self.state.check_timer(timer);
            const div = try logic.divider(self.lease.rate_hz, config);
            const conf = timer_registers[timer];
            regs.TIMER_POWER_UP_CONF.write_raw(regs.TIMER_POWER_UP_CONF.raw | (@as(u32, 1) << timer));
            var word: @TypeOf(conf.read()) = .{ .CLK_DIV_TIMER = div, .TIMER_DUTY_RES = config.resolution, .TIMER_RST = 1 };
            conf.write(word);
            word.TIMER_PARA_UP = 1;
            conf.write(word);
            word.TIMER_PARA_UP = 0;
            word.TIMER_RST = 0;
            conf.write(word);
            self.state.resolutions[timer] = config.resolution;
        }

        pub fn start(self: *Self, channel: u3, config: StartConfig) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_ready();
            const pin = @backingInt(config.pin);
            const duty = try self.state.check_start(channel, config.timer, pin, config.duty, owners[1 - index]);
            // Until the stop reaches the output, the channel still drives its old duty.
            if (self.stopped[channel] and regs.INT_RAW.raw & duty_end(channel) == 0) return error.Busy;
            self.stopped[channel] = false;
            gpio_impl.assert_usb_disabled(pin);
            gpio_idle(config.pin, config.idle_level);
            gpio_impl.set_function(pin, @backingInt(gpio.AlternateFunction.function1));
            config.pin.set_output_enabled(true);
            regs.CH_POWER_UP_CONF.write_raw(regs.CH_POWER_UP_CONF.raw | (@as(u32, 1) << channel));
            hpoint_registers[channel].write(.{ .HPOINT_CH = 0 });
            duty_registers[channel].write(.{ .DUTY_CH = duty });

            // LEDC_CHn_MEM is RAM, not registers, so the SVD omits it (TRM Table 30.8-1).
            const ranges: *volatile [16]microzig.mmio.Mmio(Range) = @ptrFromInt(@intFromPtr(regs) + 0x400 + @as(usize, channel) * 0x40);
            ranges[0].write(.{ .up = true, .cycles = 1, .scale = 0, .steps = 1 });
            for (ranges[1..]) |*range| range.write_raw(0);
            gamma_registers[channel].write(.{ .CH_GAMMA_ENTRY_NUM = 1 });
            start_registers[channel].write(.{ .DUTY_START_CH = 1 });
            const conf = channel_registers[channel];
            var word: @TypeOf(conf.read()) = .{
                .TIMER_SEL_CH = config.timer,
                .IDLE_LV_CH = config.idle_level,
            };
            conf.write(word);
            // Route before enabling: the next overflow starts the first pulse.
            config.pin.connect_peripheral_to_output(.{ .signal = @fromBackingInt(signal_base + @as(u9, channel)) });
            word.SIG_OUT_EN_CH = 1;
            word.PARA_UP_CH = 1;
            conf.write(word);
            self.state.start(channel, config.timer, pin, config.idle_level != 0);
        }

        pub fn set_duty(self: *Self, channel: u3, duty: u32) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_ready();
            if (self.state.active[channel] == null) return error.Unavailable;
            const timer = self.state.bindings[channel].?;
            const value = try logic.duty_word(self.state.resolutions[timer], duty);
            duty_registers[channel].write(.{ .DUTY_CH = value });
            start_registers[channel].write(.{ .DUTY_START_CH = 1 });
            channel_registers[channel].modify(.{ .PARA_UP_CH = 1 });
        }

        pub fn stop(self: *Self, channel: u3) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_ready();
            const active = self.state.active[channel] orelse return;
            gpio_idle(@fromBackingInt(active.pin), @intFromBool(active.idle));
            channel_registers[channel].modify(.{ .SIG_OUT_EN_CH = 0, .PARA_UP_CH = 1 });
            // The disable is submitted before the clear, so a change that ends after
            // the clear, also an earlier one, ends at a rollover that applied the
            // disable. No status shows when the request has crossed to the PWM clock.
            // The read adds delay, on the assumption that the crossing is shorter.
            _ = channel_registers[channel].read();
            regs.INT_CLR.write_raw(duty_end(channel));
            // Submitted after the clear, so that the flag always sets again.
            start_registers[channel].write(.{ .DUTY_START_CH = 1 });
            channel_registers[channel].modify(.{ .PARA_UP_CH = 1 });
            self.stopped[channel] = true;
            self.state.active[channel] = null;
        }

        pub fn deinit(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (microzig.cpu.interrupt.current_level() != 0) return error.Busy;
            if (owners[index] != &self.state) return;
            if (self.state.has_active()) return error.Busy;
            try self.lease.check_reset();
            self.faulted = true;
            try self.lease.reset();
            memory.raw = self.previous_memory;
            set_source(self.previous_clock);
            try self.lease.deinit();
            owners[index] = null;
            self.* = .{};
        }

        /// DUTY_CHNG_END_CHn in the interrupt registers.
        fn duty_end(channel: u3) u32 {
            return @as(u32, 1 << 4) << channel;
        }

        fn require_ready(self: *const Self) error{Unavailable}!void {
            if (owners[index] != &self.state or self.faulted) return error.Unavailable;
        }

        fn set_source(source: u2) void {
            if (first) {
                shared.modify(clock_word, .{ .REG_LEDC0_CLK_SRC_SEL = source });
            } else {
                shared.modify(clock_word, .{ .REG_LEDC1_CLK_SRC_SEL = source });
            }
        }

        const timer_registers = registers("TIMER", "_CONF", 4);
        const channel_registers = registers("CH", "_CONF0", 8);
        const hpoint_registers = registers("CH", "_HPOINT", 8);
        const duty_registers = registers("CH", "_DUTY", 8);
        const start_registers = registers("CH", "_CONF1", 8);
        const gamma_registers = registers("CH", "_GAMMA_CONF", 8);

        fn registers(comptime prefix: []const u8, comptime suffix: []const u8, comptime count: usize) [count]Register(prefix, suffix) {
            var result: [count]Register(prefix, suffix) = undefined;
            for (&result, 0..) |*register, i| {
                register.* = @ptrCast(&@field(regs, std.fmt.comptimePrint("{s}{d}{s}", .{ prefix, i, suffix })));
            }
            return result;
        }

        fn Register(comptime prefix: []const u8, comptime suffix: []const u8) type {
            return @TypeOf(&@field(regs, prefix ++ "0" ++ suffix));
        }
    };
}

fn gpio_idle(pin: gpio.Pin, level: u1) void {
    pin.put(level);
    pin.connect_peripheral_to_output(.{ .signal = .gpio });
}
