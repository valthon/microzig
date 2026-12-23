//! Up-count PWM, one-shot brake and polled capture on S31 (TRM §§31.3–31.4).
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("../clocks/esp32_s31.zig");
const gpio_impl = @import("../gpio/esp32_s31.zig");
const guard = @import("../primary_guard.zig");
const logic = @import("s31.zig");
const gpio = microzig.hal.gpio;
const p = microzig.chip.peripherals;

pub const Unit = logic.Unit;
pub const Channel = logic.Channel;
pub const Output = logic.Output;
pub const Instance = enum { mcpwm0, mcpwm1, mcpwm2, mcpwm3 };
pub const Duties = struct { a: u32, b: u32 };
pub const Fault = struct { pin: gpio.Pin, active_level: u1 };
pub const Config = struct {
    divider: u32,
    period: u32,
    idle_level: u1 = 0,
    pads: [2]?gpio.Pin = @splat(null),
    fault: ?Fault = null,
};
pub const Edge = enum(u1) { rising, falling };
pub const Edges = enum(u2) { falling = 1, rising = 2, both = 3 };
pub const Capture = struct { pin: gpio.Pin, edges: Edges };
pub const Sample = struct { value: u32, edge: Edge };
pub const Error = clocks.LeaseError || error{ ClockUpdateTimeout, UnsupportedRate, InvalidConfig, InvalidDuty, Faulted };

const UnitState = struct {
    period: u16,
    idle_level: u1,
    pads: [2]?gpio.Pin,
    running: bool = false,
    /// An input active during clear_fault can lose its hardware flag.
    clear_failed: bool = false,
};
const State = struct {
    units: [3]?UnitState = @splat(null),
    reset_failed: bool = false,
};
var owners: [4]?*State = @splat(null);

/// Keep the handle stationary while owned. The caller owns the supplied pads
/// and enables the input on each pad used for capture or fault detection.
pub fn Group(comptime instance: Instance) type {
    const index = @backingInt(instance);
    const number = std.fmt.comptimePrint("{d}", .{index});
    const regs = @field(p, "MCPWM" ++ number);
    const clock_name = "MCPWM" ++ number;
    const clock = &@field(p.HP_SYS_CLKRST, clock_name ++ "_CTRL0");
    const clock_source = "REG_" ++ clock_name ++ "_CLK_SRC_SEL";
    const clock_divider = "REG_" ++ clock_name ++ "_CLK_DIV_NUM";
    const ins = gpio.signals.input;
    const outs = gpio.signals.output;
    const output_signals = ([4][3][2]gpio.OutputSignal{
        .{ .{ outs.pwm0_ch0_a_pad_out, outs.pwm0_ch0_b_pad_out }, .{ outs.pwm0_ch1_a_pad_out, outs.pwm0_ch1_b_pad_out }, .{ outs.pwm0_ch2_a_pad_out, outs.pwm0_ch2_b_pad_out } },
        .{ .{ outs.pwm1_ch0_a_pad_out, outs.pwm1_ch0_b_pad_out }, .{ outs.pwm1_ch1_a_pad_out, outs.pwm1_ch1_b_pad_out }, .{ outs.pwm1_ch2_a_pad_out, outs.pwm1_ch2_b_pad_out } },
        .{ .{ outs.pwm2_ch0_a_pad_out, outs.pwm2_ch0_b_pad_out }, .{ outs.pwm2_ch1_a_pad_out, outs.pwm2_ch1_b_pad_out }, .{ outs.pwm2_ch2_a_pad_out, outs.pwm2_ch2_b_pad_out } },
        .{ .{ outs.pwm3_ch0_a_pad_out, outs.pwm3_ch0_b_pad_out }, .{ outs.pwm3_ch1_a_pad_out, outs.pwm3_ch1_b_pad_out }, .{ outs.pwm3_ch2_a_pad_out, outs.pwm3_ch2_b_pad_out } },
    })[index];
    const capture_signals = ([4][3]gpio.InputSignal{
        .{ ins.pwm0_cap0_pad_in, ins.pwm0_cap1_pad_in, ins.pwm0_cap2_pad_in },
        .{ ins.pwm1_cap0_pad_in, ins.pwm1_cap1_pad_in, ins.pwm1_cap2_pad_in },
        .{ ins.pwm2_cap0_pad_in, ins.pwm2_cap1_pad_in, ins.pwm2_cap2_pad_in },
        .{ ins.pwm3_cap0_pad_in, ins.pwm3_cap1_pad_in, ins.pwm3_cap2_pad_in },
    })[index];
    const fault_base = @backingInt(@field(ins, "pwm" ++ number ++ "_f0_pad_in"));

    return struct {
        const Self = @This();

        lease: clocks.PeripheralLease = .{},
        state: State = .{},
        saved_clock: @TypeOf(clock.read()) = undefined,

        pub fn init(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (microzig.cpu.interrupt.current_level() != 0 or owners[index] != null) return error.Busy;
            try self.lease.claim(@field(clocks.Peripheral, @tagName(instance)), .xtal);
            self.lease.reset() catch |err| {
                try self.lease.deinit();
                return err;
            };
            self.saved_clock = clock.read();
            set_clock(0, 0);
            regs.UPDATE_CFG.write(.{ .GLOBAL_UP_EN = 1, .OP0_UP_EN = 1, .OP1_UP_EN = 1, .OP2_UP_EN = 1 });
            regs.CAP_TIMER_CFG.write(.{ .CAP_TIMER_EN = 1 });
            owners[index] = &self.state;
        }

        pub fn configure(self: *Self, unit: Unit, config: Config) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_ready();
            const n = @backingInt(unit);
            if (microzig.cpu.interrupt.current_level() != 0 or self.state.units[n] != null) return error.Busy;
            var pins: [2]?u8 = @splat(null);
            for (config.pads, &pins) |pad, *pin| {
                if (pad) |output| pin.* = @backingInt(output);
            }
            const timer_word = try logic.timer_word(config.divider, config.period, pins);
            for (config.pads) |maybe_pad| {
                const pad = maybe_pad orelse continue;
                gpio_impl.assert_usb_disabled(@backingInt(pad));
                for (owners) |owner| {
                    const state = owner orelse continue;
                    for (state.units) |configured| {
                        const other = configured orelse continue;
                        if (other.pads[0] == pad or other.pads[1] == pad) return error.Busy;
                    }
                }
            }
            if (config.fault) |fault| gpio_impl.assert_usb_disabled(@backingInt(fault.pin));

            switch (unit) {
                .unit0 => regs.OPERATOR_TIMERSEL.modify(.{ .OPERATOR0_TIMERSEL = n }),
                .unit1 => regs.OPERATOR_TIMERSEL.modify(.{ .OPERATOR1_TIMERSEL = n }),
                .unit2 => regs.OPERATOR_TIMERSEL.modify(.{ .OPERATOR2_TIMERSEL = n }),
            }
            timer_config[n].write_raw(timer_word);
            dead_time[n].write(.{ .DB_A_OUTBYPASS = 1, .DB_B_OUTBYPASS = 1 });
            generator_config[n].write(.{});
            actions_a[n].write_raw(logic.waveform(.a));
            actions_b[n].write_raw(logic.waveform(.b));
            force[n].write_raw(logic.idle_force(config.idle_level));
            for (config.pads, output_signals[n]) |maybe_pad, signal| {
                const pad = maybe_pad orelse continue;
                pad.connect_peripheral_to_output(.{ .signal = signal });
                gpio_impl.set_function(@backingInt(pad), @backingInt(gpio.AlternateFunction.function1));
                pad.set_output_enabled(true);
            }

            if (config.fault) |fault| {
                fault.pin.connect_input_to_peripheral(.{ .signal = @fromBackingInt(fault_base + @as(u8, n)) });
                brake_config[n].write_raw(logic.brake(unit, config.idle_level));
                regs.INT_CLR.write_raw(logic.fault_flag(unit));
                switch (unit) {
                    .unit0 => regs.FAULT_DETECT.modify(.{ .F0_POLE = fault.active_level, .F0_EN = 1 }),
                    .unit1 => regs.FAULT_DETECT.modify(.{ .F1_POLE = fault.active_level, .F1_EN = 1 }),
                    .unit2 => regs.FAULT_DETECT.modify(.{ .F2_POLE = fault.active_level, .F2_EN = 1 }),
                }
            }
            timer_start[n].write(.{ .TIMER_MOD = 1, .TIMER_START = 2 });
            self.state.units[n] = .{ .period = @intCast(config.period), .idle_level = config.idle_level, .pads = config.pads };
        }

        pub fn start(self: *Self, unit: Unit, duties: Duties) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const state = try self.require_unit(unit);
            if (state.clear_failed or fault_pending(unit)) return error.Faulted;
            if (state.running) return error.Busy;
            const a = try logic.duty_word(state.period, duties.a);
            const b = try logic.duty_word(state.period, duties.b);
            const n = @backingInt(unit);
            compare_mode[n].write(.{});
            compare_a[n].write(.{ .CMPR_A = a });
            compare_b[n].write(.{ .CMPR_B = b });
            compare_mode[n].write_raw(logic.compare_at_period);
            force[n].write_raw(logic.release_at_zero);
            state.running = true;
        }

        pub fn set_duty(self: *Self, unit: Unit, output: Output, duty: u32) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const state = try self.require_unit(unit);
            if (!state.running) return error.Unavailable;
            const value = try logic.duty_word(state.period, duty);
            const n = @backingInt(unit);
            switch (output) {
                .a => compare_a[n].write(.{ .CMPR_A = value }),
                .b => compare_b[n].write(.{ .CMPR_B = value }),
            }
        }

        pub fn stop(self: *Self, unit: Unit) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            hold(unit, try self.require_unit(unit));
        }

        pub fn faulted(self: *Self, unit: Unit) Error!bool {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const state = try self.require_unit(unit);
            return state.clear_failed or fault_pending(unit);
        }

        pub fn clear_fault(self: *Self, unit: Unit) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const state = try self.require_unit(unit);
            hold(unit, state);
            state.clear_failed = true;
            if (input_active(unit)) return error.Faulted;
            regs.INT_CLR.write_raw(logic.fault_flag(unit));
            const clear = brake_clear[@backingInt(unit)];
            clear.write(.{ .TZ_CLR_OST = 0 });
            clear.write(.{ .TZ_CLR_OST = 1 });
            if (fault_pending(unit)) return error.Faulted;
            state.clear_failed = false;
        }

        pub fn configure_capture(self: *Self, channel: Channel, capture: ?Capture) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_ready();
            if (capture) |input| gpio_impl.assert_usb_disabled(@backingInt(input.pin));
            const n = @backingInt(channel);
            capture_config[n].write(.{});
            if (capture) |input| input.pin.connect_input_to_peripheral(.{ .signal = capture_signals[n] });
            regs.INT_CLR.write_raw(logic.capture_flag(channel));
            if (capture) |input| {
                capture_config[n].write(.{ .CAP_EN = 1, .CAP_MODE = @backingInt(input.edges) });
            }
        }

        pub fn read_capture(self: *Self, channel: Channel) Error!?Sample {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.require_ready();
            const n = @backingInt(channel);
            if (capture_config[n].read().CAP_EN == 0) return error.Unavailable;
            const flag = logic.capture_flag(channel);
            if (regs.INT_RAW.raw & flag == 0) return null;
            for (0..3) |_| {
                regs.INT_CLR.write_raw(flag);
                const value = capture_value[n].read().CAP_VALUE;
                const edges = regs.CAP_STATUS.read();
                const edge: Edge = @fromBackingInt(switch (channel) {
                    .channel0 => edges.CAP0_EDGE,
                    .channel1 => edges.CAP1_EDGE,
                    .channel2 => edges.CAP2_EDGE,
                });
                if (regs.INT_RAW.raw & flag == 0) return .{ .value = value, .edge = edge };
            }
            return error.Busy;
        }

        pub fn deinit(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (microzig.cpu.interrupt.current_level() != 0) return error.Busy;
            if (owners[index] != &self.state) return;
            for (self.state.units) |maybe_unit| {
                if (maybe_unit) |unit| {
                    if (unit.running) return error.Busy;
                }
            }
            try self.lease.check_reset();
            for (self.state.units) |maybe_unit| {
                const unit = maybe_unit orelse continue;
                for (unit.pads) |maybe_pad| {
                    const pad = maybe_pad orelse continue;
                    pad.put(unit.idle_level);
                    pad.connect_peripheral_to_output(.{ .signal = .gpio });
                }
            }
            self.state.reset_failed = true;
            try self.lease.reset();
            set_clock(@field(self.saved_clock, clock_source), @field(self.saved_clock, clock_divider));
            try self.lease.deinit();
            owners[index] = null;
            self.* = .{};
        }

        fn require_ready(self: *const Self) error{Unavailable}!void {
            if (owners[index] != &self.state or self.state.reset_failed) return error.Unavailable;
        }

        fn require_unit(self: *Self, unit: Unit) error{Unavailable}!*UnitState {
            try self.require_ready();
            if (self.state.units[@backingInt(unit)]) |*state| return state;
            return error.Unavailable;
        }

        fn fault_pending(unit: Unit) bool {
            return regs.INT_RAW.raw & logic.fault_flag(unit) != 0 or input_active(unit);
        }

        fn input_active(unit: Unit) bool {
            const live = regs.FAULT_DETECT.read();
            return switch (unit) {
                .unit0 => live.EVENT_F0,
                .unit1 => live.EVENT_F1,
                .unit2 => live.EVENT_F2,
            } != 0;
        }

        fn hold(unit: Unit, state: *UnitState) void {
            force[@backingInt(unit)].write_raw(logic.idle_force(state.idle_level));
            state.running = false;
        }

        fn set_clock(source: u2, divider: u8) void {
            var word = clock.read();
            @field(word, clock_source) = source;
            @field(word, clock_divider) = divider;
            clock.write(word);
        }

        const timer_config = registers("TIMER", "_CFG0");
        const timer_start = registers("TIMER", "_CFG1");
        const generator_config = registers("GEN", "_CFG0");
        const compare_mode = registers("GEN", "_STMP_CFG");
        const compare_a = registers("GEN", "_TSTMP_A");
        const compare_b = registers("GEN", "_TSTMP_B");
        const actions_a = registers("GEN", "_A");
        const actions_b = registers("GEN", "_B");
        const force = registers("GEN", "_FORCE");
        const dead_time = registers("DT", "_CFG");
        const brake_config = registers("FH", "_CFG0");
        const brake_clear = registers("FH", "_CFG1");
        const capture_config = registers("CAP_CH", "_CFG");
        const capture_value = registers("CAP_CH", "");

        fn registers(comptime prefix: []const u8, comptime suffix: []const u8) [3]@TypeOf(&@field(regs, prefix ++ "0" ++ suffix)) {
            var result: [3]@TypeOf(&@field(regs, prefix ++ "0" ++ suffix)) = undefined;
            for (&result, 0..) |*reg, i| {
                reg.* = @ptrCast(&@field(regs, std.fmt.comptimePrint("{s}{d}{s}", .{ prefix, i, suffix })));
            }
            return result;
        }
    };
}
