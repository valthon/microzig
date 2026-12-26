//! Averaged readings of one analog input at a time, as a fraction of the supply.
//! See docs/design/samd21-adc.md. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const calibration = @import("calibration.zig");
const clocks = @import("clocks.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;

pub const Error = clocks.Error || error{
    /// A reading runs. Only an ISR can see this.
    Busy,
    NotReady,
};

/// The count of an input at the supply.
pub const full_scale = 4096;

pub const Reading = struct {
    /// 0 to `full_scale`.
    count: u16,

    pub fn is_saturated(reading: Reading) bool {
        return reading.count == full_scale;
    }

    /// The converter's largest code stands for the supply and everything above it.
    fn from_code(code: u16) Reading {
        return .{ .count = if (code >= full_scale - 1) full_scale else code };
    }
};

pub const Input = union(enum) {
    /// `from_pin` checks the pin at compile time.
    pin: Pin,
    /// A quarter of the I/O supply.
    supply_quarter,
    /// 1.1 V.
    bandgap,
    /// The DAC's output, which its driver has turned on (DS 33.8.8).
    dac,

    pub fn from_pin(comptime pin: Pin) Input {
        if (comptime pin_channel(pin) == null)
            @compileError(std.fmt.comptimePrint("P{c}{d:0>2} is not an analog input of this chip (DS Table 7-1)", .{
                std.ascii.toUpper(@tagName(pin.port)[0]), pin.number,
            }));
        return .{ .pin = pin };
    }

    /// `INPUTCTRL.MUXPOS`, DS 33.8.8.
    pub fn channel(input: Input) u5 {
        return switch (input) {
            .pin => |pin| pin_channel(pin) orelse @panic("this pin is not an analog input"),
            .bandgap => 0x19,
            .supply_quarter => 0x1b,
            .dac => 0x1c,
        };
    }
};

/// DS Table 7-1, for the 48-pin package.
pub fn pin_channel(pin: Pin) ?u5 {
    return switch (pin.port) {
        .a => switch (pin.number) {
            2, 3 => pin.number - 2,
            4...7 => pin.number,
            8...11 => pin.number + 8,
            else => null,
        },
        .b => switch (pin.number) {
            2, 3 => pin.number + 8,
            8, 9 => pin.number - 6,
            else => null,
        },
    };
}

/// Does nothing if the ADC is already on.
pub fn init() Error!void {
    try engine.init();
}

/// The ADC is off after an error too, but its clock may still run.
pub fn deinit() Error!void {
    try engine.deinit();
}

/// Averages 16 conversions, in less than 1 ms. A pin stays on its analog function.
pub fn read(input: Input) Error!Reading {
    return engine.read(input);
}

var engine: Engine(Registers) = .{ .io = .{} };

pub const Wait = enum { synchronized, reset_done, result };

/// Four times the length of a reading at 1.5 MHz.
pub const read_timeout_us = 2_000;

/// The state machine. `Io` makes the register accesses, one for each call, so that host tests can run
/// it on a model of the ADC.
pub fn Engine(comptime Io: type) type {
    return struct {
        const Self = @This();

        io: Io,
        /// `converting` also while `init` and `deinit` run.
        phase: enum { off, idle, converting } = .off,

        pub fn init(self: *Self) Error!void {
            if (!try self.take(.off)) return;
            errdefer self.phase = .off;
            self.io.open_bus_gate();
            try self.io.connect_clock();
            self.start_up() catch |err| {
                self.shut_down() catch {};
                return err;
            };
            self.phase = .idle;
        }

        pub fn deinit(self: *Self) Error!void {
            if (!try self.take(.idle)) return;
            defer self.phase = .off;
            try self.shut_down();
        }

        pub fn read(self: *Self, input: Input) Error!Reading {
            if (!try self.take(.idle)) return error.NotReady;
            const code = self.convert(input) catch |err| {
                self.start_up() catch {
                    self.shut_down() catch {};
                    self.phase = .off;
                    return err;
                };
                self.phase = .idle;
                return err;
            };
            self.phase = .idle;
            return .from_code(code);
        }

        /// False if the ADC is not in the phase `from`.
        fn take(self: *Self, comptime from: @FieldType(Self, "phase")) error{Busy}!bool {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.phase == .converting) return error.Busy;
            if (self.phase != from) return false;
            self.phase = .converting;
            return true;
        }

        fn start_up(self: *Self) error{Timeout}!void {
            try self.reset();
            var timeout = self.io.timeout(read_timeout_us);
            self.io.configure();
            try self.wait(.synchronized, &timeout);
            self.io.enable();
            try self.wait(.synchronized, &timeout);
            // DS 33.6.2.1. The first conversion with a new reference must not be used.
            _ = try self.convert(.supply_quarter);
        }

        fn shut_down(self: *Self) clocks.Error!void {
            const result = self.reset();
            // DS 33.6.2.2, ER 1.5.1. The clock stops before the gate shuts.
            try self.io.disconnect_clock();
            self.io.close_bus_gate();
            return result;
        }

        fn reset(self: *Self) error{Timeout}!void {
            var timeout = self.io.timeout(read_timeout_us);
            try self.wait(.synchronized, &timeout);
            // DS 33.6.2.2. The ADC must be disabled before its reset.
            self.io.disable();
            try self.wait(.synchronized, &timeout);
            self.io.reset();
            try self.wait(.reset_done, &timeout);
        }

        fn convert(self: *Self, input: Input) error{Timeout}!u16 {
            var timeout = self.io.timeout(read_timeout_us);
            if (input == .pin) self.io.connect_pin(input.pin);
            if (input == .bandgap) self.io.set_bandgap_output(true);
            defer if (input == .bandgap) self.io.set_bandgap_output(false);
            // DS 33.6.15. An access to a synchronized register would stall the bus until the one before is
            // done, so each write is followed by a wait.
            self.io.select_input(input.channel());
            try self.wait(.synchronized, &timeout);
            self.io.clear_flags();
            self.io.start();
            try self.wait(.synchronized, &timeout);
            try self.wait(.result, &timeout);
            return self.io.result();
        }

        fn wait(self: *Self, comptime event: Wait, timeout: anytype) error{Timeout}!void {
            var expired = false;
            while (!self.io.reached(event)) {
                if (expired) return error.Timeout;
                expired = timeout.expired();
            }
        }
    };
}

/// `CTRLB.PRESCALER` divides by 4 at 0 and by twice as much at each step (DS 33.8.5).
pub const Prescaler = u3;

/// The sample time is 64 half clocks. The bandgap needs 10 us (DS Table 37-24).
const min_sample_us = 20;

/// The fastest clock with a sample time of `min_sample_us`, also at the source's highest rate.
pub fn choose_prescaler(nominal_hz: u32, highest_hz: u32) ?Prescaler {
    for (0..8) |step| {
        const divider = @as(u32, 4) << @intCast(step);
        if (highest_hz / divider > 32_000_000 / min_sample_us) continue;
        // DS Table 37-24.
        return if (nominal_hz / divider >= 30_000) @intCast(step) else null;
    }
    return null;
}

const Registers = struct {
    const regs = microzig.chip.peripherals.ADC;
    const prescaler = choose_prescaler(clocks.main_hz, clocks.max_hz) orelse
        @compileError("the ADC has no prescaler for this clock (DS Table 37-24)");

    fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
        return microzig.interrupt.enter_critical_section();
    }

    fn timeout(_: Registers, us: u32) time.Timeout {
        return .init(us);
    }

    fn open_bus_gate(_: Registers) void {
        clocks.open_bus(.adc);
    }

    fn close_bus_gate(_: Registers) void {
        clocks.disable_bus(.adc);
    }

    fn connect_clock(_: Registers) clocks.Error!void {
        try clocks.connect(.ADC, .GCLK0);
    }

    fn disconnect_clock(_: Registers) clocks.Error!void {
        try clocks.disconnect(.ADC);
    }

    fn reached(_: Registers, comptime event: Wait) bool {
        return switch (event) {
            .synchronized => regs.STATUS.read().SYNCBUSY == 0,
            .reset_done => regs.STATUS.read().SYNCBUSY == 0 and regs.CTRLA.read().SWRST == 0,
            .result => regs.INTFLAG.read().RESRDY != 0,
        };
    }

    fn disable(_: Registers) void {
        regs.CTRLA.write(.{ .SWRST = 0, .ENABLE = 0, .RUNSTDBY = 0 });
    }

    fn reset(_: Registers) void {
        regs.CTRLA.write(.{ .SWRST = 1, .ENABLE = 0, .RUNSTDBY = 0 });
    }

    fn configure(_: Registers) void {
        const factory = calibration.adc();
        regs.CALIB.write(.{ .LINEARITY_CAL = factory.linearity, .BIAS_CAL = factory.bias });
        // Half the supply. With a gain of one half, full scale is the supply.
        regs.REFCTRL.write(.{ .REFSEL = .INTVCC1, .REFCOMP = 0 });
        // DS Table 33-3. The average of 16 samples has 12 bits.
        regs.AVGCTRL.write(.{ .SAMPLENUM = .@"16", .ADJRES = 4 });
        regs.SAMPCTRL.write(.{ .SAMPLEN = 63 });
        regs.CTRLB.write(.{
            .DIFFMODE = 0,
            .LEFTADJ = 0,
            .FREERUN = 0,
            .CORREN = 0,
            .RESSEL = .@"16BIT",
            .PRESCALER = @fromBackingInt(prescaler),
        });
    }

    fn enable(_: Registers) void {
        regs.CTRLA.write(.{ .SWRST = 0, .ENABLE = 1, .RUNSTDBY = 0 });
    }

    /// Function B also turns the pin's digital input buffer off.
    fn connect_pin(_: Registers, pin: Pin) void {
        pin.set_function(.b);
    }

    fn set_bandgap_output(_: Registers, enabled: bool) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        microzig.chip.peripherals.SYSCTRL.VREF.modify(.{ .BGOUTEN = @intFromBool(enabled) });
    }

    fn select_input(_: Registers, channel: u5) void {
        regs.INPUTCTRL.write(.{
            .MUXPOS = @fromBackingInt(channel),
            .MUXNEG = .GND,
            .INPUTSCAN = 0,
            .INPUTOFFSET = 0,
            .GAIN = .DIV2,
        });
    }

    fn clear_flags(_: Registers) void {
        regs.INTFLAG.write(.{ .RESRDY = 1, .OVERRUN = 1, .WINMON = 0, .SYNCRDY = 0 });
    }

    fn start(_: Registers) void {
        regs.SWTRIG.write(.{ .FLUSH = 0, .START = 1 });
    }

    /// Clears `RESRDY` too.
    fn result(_: Registers) u16 {
        return regs.RESULT.read().RESULT;
    }
};
