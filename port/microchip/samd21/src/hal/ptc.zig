//! Capacitance of touch pads with the Peripheral Touch Controller, one pad at a time and polled.
//! See docs/design/samd21-touch.md, which also names the source of each register fact: the data sheet
//! has no register description. "DS" is DS40001882L, "ER" DS80000760M.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;

pub const Options = struct {
    /// The pads that `measure` accepts.
    pads: []const Pad,
    /// The image must not use this generator for anything else, unless with the same settings.
    generator: clocks.Generator,
    /// Divides the oscillator of the CPU clock. The default is the smallest even divider that keeps the
    /// PTC at 4 MHz or less.
    divider: u8 = default_divider(clocks.max_hz),
};

/// A pin with a self-capacitance line.
pub const Pad = struct {
    pin: Pin,
    line: u4,

    pub fn from_pin(comptime pin: Pin) Pad {
        return .{ .pin = pin, .line = comptime find_line(pin) orelse @compileError(
            std.fmt.comptimePrint("P{c}{d:0>2} has no Y line of the PTC (DS Table 7-1)", .{
                std.ascii.toUpper(@tagName(pin.port)[0]), pin.number,
            }),
        ) };
    }
};

/// DS Table 7-1, function B.
pub fn find_line(pin: Pin) ?u4 {
    return switch (pin.port) {
        .a => if (pin.number >= 2 and pin.number <= 7) @intCast(pin.number - 2) else null,
        .b => if (pin.number <= 9) @intCast(pin.number + 6) else null,
    };
}

/// The values other than `samples` are the defaults of Adafruit's FreeTouch.
pub const Settings = struct {
    samples: Samples = .@"16",
    series_resistor: SeriesResistor = .none,
    /// Cancels the pad's own capacitance.
    compensation: u14 = 0x2000,
    /// The integration capacitor.
    gain: u6 = 0x3f,
};

/// Readings that one measurement adds up.
pub const Samples = enum(u3) {
    @"1",
    @"2",
    @"4",
    @"8",
    @"16",
    @"32",
    @"64",

    pub fn count(samples: Samples) u16 {
        return @as(u16, 1) << @backingInt(samples);
    }

    /// The largest sum.
    pub fn full_scale(samples: Samples) u16 {
        return samples.count() * converter_maximum;
    }
};

pub const SeriesResistor = enum(u2) { none, @"20k", @"50k", @"100k" };

/// The converter has 10 bits (DS Figure 36-2).
const converter_maximum = 1023;

pub const Error = clocks.Error || error{
    /// The caller interrupted another call.
    Busy,
    /// `init` has not run, or a call since then ended with an error.
    NotReady,
};

/// DS 36.5.2.
const slowest_hz = 400_000;
const fastest_hz = 4_000_000;

/// The range of an oscillator, over its tolerance.
pub const Range = struct { min_hz: u32, max_hz: u32 };

/// Whether the PTC's clock stays in its range over that of the oscillator.
pub fn divider_fits(source: Range, divider: u8) bool {
    const by = @max(divider, 1);
    return source.max_hz <= fastest_hz * @as(u32, by) and source.min_hz >= slowest_hz * @as(u32, by);
}

/// Bounds of the driver's waits. How long the block takes is not documented, so both are choices,
/// counted in clocks of the PTC and far above any use of a pad.
pub const Timeouts = struct {
    /// Until `SYNC` clears.
    sync_us: u32,
    /// Until `CONVERT` clears: 64 samples of 1,500 clocks.
    conversion_us: u32,

    pub fn at(slowest_ptc_hz: u32) Timeouts {
        return .{ .sync_us = duration_us(4_000, slowest_ptc_hz), .conversion_us = duration_us(64 * 1_500, slowest_ptc_hz) };
    }

    fn duration_us(ptc_clocks: u64, hz: u32) u32 {
        return @intCast(std.math.divCeil(u64, ptc_clocks * 1_000_000, hz) catch unreachable);
    }
};

pub fn default_divider(comptime source_hz: u32) u8 {
    return comptime for (1..128) |half| {
        if (source_hz / (2 * half) <= fastest_hz) break 2 * half;
    } else unreachable;
}

/// Each configuration is one driver, and its state is in the type. An image has one.
pub fn Touch(comptime options: Options) type {
    comptime {
        if (options.pads.len == 0) @compileError("the PTC needs a pad to measure");
        if (!divider_fits(.{ .min_hz = clocks.min_hz, .max_hz = clocks.max_hz }, options.divider))
            @compileError("this divider takes the PTC out of 400 kHz to 4 MHz (DS 36.5.2)");
    }
    return struct {
        /// Those of `measure`, for tests that use `registers`.
        pub const timeouts: Timeouts = .at(clocks.min_hz / @max(options.divider, 1));

        var controller: Controller(Hardware) = .{ .io = .{}, .lines = lines_of(options.pads), .timeouts = timeouts };

        /// Does nothing if the driver runs already.
        pub fn init() Error!void {
            return controller.init();
        }

        /// The pads keep function B, without a pull.
        pub fn deinit() Error!void {
            return controller.deinit();
        }

        /// The sum over the samples, so its range grows with their number. A finger raises it. Takes the
        /// pad's pin for the PTC and leaves it there.
        pub fn measure(comptime pad: Pad, settings: Settings) Error!u16 {
            comptime {
                for (options.pads) |known| {
                    if (std.meta.eql(known, pad)) break;
                } else @compileError("this pad is not in the options of the PTC driver");
            }
            return controller.measure(pad, settings);
        }

        const Hardware = struct {
            /// DS 15.8.3, GCLK_PTC. The ATDF does not list it.
            const channel: clocks.Channel = @fromBackingInt(0x22);

            pub fn enter_critical_section(_: Hardware) microzig.interrupt.CriticalSection {
                return microzig.interrupt.enter_critical_section();
            }

            /// ER 1.5.1. The bus gate opens before the generic clock, and stays open after an error, when
            /// the clock may be on.
            pub fn open(_: Hardware) clocks.Error!void {
                clocks.open_bus(.ptc);
                try clocks.configure_generator(
                    options.generator,
                    if (clocks.config.source == .osc8m) .OSC8M else .DFLL48M,
                    options.divider,
                );
                try clocks.connect(channel, options.generator);
            }

            pub fn close(_: Hardware) clocks.Error!void {
                try clocks.disconnect(channel);
                clocks.disable_bus(.ptc);
            }

            pub fn read(_: Hardware, comptime register: Register) Fields(register) {
                return registers.read(register);
            }

            pub fn write(_: Hardware, comptime register: Register, value: Fields(register)) void {
                registers.write(register, value);
            }

            pub fn attach(_: Hardware, pad: Pad) void {
                pad.pin.set_direction(.in);
                // Only PA24 and PA25 refuse a pull, and none of them always works.
                pad.pin.set_pull(.none) catch unreachable;
                pad.pin.set_function(.b);
            }

            pub fn timeout(_: Hardware, us: u32) time.Timeout {
                return .init(us);
            }
        };
    };
}

fn lines_of(comptime pads: []const Pad) u16 {
    comptime var lines: u16 = 0;
    inline for (pads) |pad| lines |= 1 << pad.line;
    return lines;
}

/// Offsets of the registers that the driver uses. Each access is one byte, as in FreeTouch. Only the
/// result is read with one access of 16 bits, which no source confirms.
pub const Register = enum(u8) {
    CTRLA = 0x00,
    SYNC = 0x01,
    /// FreeTouch's register dump calls it a prescaler.
    UNNAMED = 0x04,
    CTRLC = 0x05,
    INTENCLR = 0x08,
    INTFLAG = 0x0a,
    FREQCTRL = 0x0c,
    CONVCTRL = 0x0d,
    YSELECTL = 0x10,
    YSELECTH = 0x11,
    YENABLEL = 0x14,
    YENABLEH = 0x15,
    COMPCAPL = 0x18,
    COMPCAPH = 0x19,
    INTCAP = 0x1a,
    SERRES = 0x1b,
    RESULT = 0x1c,
    BURSTMODE = 0x20,
};

pub fn Fields(comptime register: Register) type {
    return switch (register) {
        .CTRLA => packed struct(u8) { SWRST: u1, ENABLE: u1, RUNSTDBY: u1, reserved3: u5 },
        .SYNC => packed struct(u8) { reserved0: u7, BUSY: u1 },
        .UNNAMED => packed struct(u8) { CLEARED: u4, reserved4: u4 },
        .CTRLC => packed struct(u8) { INIT: u1, reserved1: u7 },
        .INTENCLR, .INTFLAG => packed struct(u8) { EOC: u1, WCO: u1, reserved2: u6 = 0 },
        .FREQCTRL => packed struct(u8) { SAMPLEDELAY: u4, FREQSPREADEN: u1, CLEARED: u2, reserved7: u1 },
        .CONVCTRL => packed struct(u8) { ADCACCUM: u3, reserved3: u4 = 0, CONVERT: u1 },
        .YSELECTL, .YSELECTH, .YENABLEL, .YENABLEH => packed struct(u8) { LINES: u8 },
        .COMPCAPL, .BURSTMODE => packed struct(u8) { VALUE: u8 },
        .COMPCAPH, .INTCAP => packed struct(u8) { VALUE: u6, reserved6: u2 = 0 },
        .SERRES => packed struct(u8) { RESISTOR: SeriesResistor, reserved2: u6 = 0 },
        .RESULT => packed struct(u16) { SUM: u16 },
    };
}

/// The block itself, for tests. These do not wait for `SYNC`.
pub const registers = struct {
    /// From the ATDF, which has no registers for it.
    const base = 0x4200_4c00;

    fn pointer(comptime register: Register) *volatile microzig.mmio.Mmio(Fields(register)) {
        return @ptrFromInt(base + @as(u32, @backingInt(register)));
    }

    pub fn read(comptime register: Register) Fields(register) {
        return pointer(register).read();
    }

    pub fn write(comptime register: Register, value: Fields(register)) void {
        pointer(register).write(value);
    }
};

/// Without an explanation in FreeTouch.
const burst_mode = 0xa4;

/// The driver's state machine. `Io` makes single register accesses, so that host tests can run it on
/// a model.
pub fn Controller(comptime Io: type) type {
    return struct {
        const Self = @This();

        io: Io,
        /// Of all pads.
        lines: u16,
        timeouts: Timeouts,
        /// `taken` while a call holds the block.
        phase: enum { off, idle, taken } = .off,

        pub fn init(self: *Self) Error!void {
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                switch (self.phase) {
                    .off => self.phase = .taken,
                    .idle => return,
                    .taken => return error.Busy,
                }
            }
            self.io.open() catch |err| {
                self.set_phase(.off);
                return err;
            };
            errdefer self.abandon();
            try self.configure();
            self.set_phase(.idle);
        }

        pub fn deinit(self: *Self) Error!void {
            if (try self.take() == .off) return;
            errdefer self.abandon();
            try self.set_enabled(0);
            try self.synchronize();
            self.reset();
            // The reset is over before its clock stops.
            try self.wait(is_reset, self.timeouts.sync_us);
            try self.io.close();
            self.set_phase(.off);
        }

        pub fn measure(self: *Self, pad: Pad, settings: Settings) Error!u16 {
            if (try self.take() == .off) return error.NotReady;
            errdefer self.abandon();
            const sum = try self.convert(pad, settings);
            self.set_phase(.idle);
            return sum;
        }

        /// Takes an idle block. One that is off stays off.
        fn take(self: *Self) error{Busy}!enum { off, taken } {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            switch (self.phase) {
                .off => return .off,
                .idle => self.phase = .taken,
                .taken => return error.Busy,
            }
            return .taken;
        }

        fn set_phase(self: *Self, phase: @FieldType(Self, "phase")) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.phase = phase;
        }

        /// The block did not answer. A later `init` starts it again, and stops it first if this could not.
        fn abandon(self: *Self) void {
            self.reset();
            self.wait(is_reset, self.timeouts.sync_us) catch {};
            self.io.close() catch {};
            self.set_phase(.off);
        }

        fn configure(self: *Self) Error!void {
            try self.set_enabled(0);
            var unnamed = try self.read(.UNNAMED);
            unnamed.CLEARED = 0;
            try self.write(.UNNAMED, unnamed);
            var frequency = try self.read(.FREQCTRL);
            frequency.CLEARED = 0;
            frequency.FREQSPREADEN = 0;
            frequency.SAMPLEDELAY = 0;
            try self.write(.FREQCTRL, frequency);
            var control_c = try self.read(.CTRLC);
            control_c.INIT = 1;
            try self.write(.CTRLC, control_c);
            var control_a = try self.read(.CTRLA);
            control_a.RUNSTDBY = 1;
            try self.write(.CTRLA, control_a);
            try self.write(.INTENCLR, .{ .EOC = 1, .WCO = 1 });
            // Written only here, because nobody says whether the enabled block takes it.
            try self.write(.YENABLEL, .{ .LINES = @truncate(self.lines) });
            try self.write(.YENABLEH, .{ .LINES = @truncate(self.lines >> 8) });
            try self.set_enabled(1);
            try self.synchronize();
        }

        fn convert(self: *Self, pad: Pad, settings: Settings) error{Timeout}!u16 {
            self.io.attach(pad);
            try self.write(.INTFLAG, .{ .EOC = 1, .WCO = 1 });
            const line = @as(u16, 1) << pad.line;
            try self.write(.YSELECTL, .{ .LINES = @truncate(line) });
            try self.write(.YSELECTH, .{ .LINES = @truncate(line >> 8) });
            try self.write(.SERRES, .{ .RESISTOR = settings.series_resistor });
            const samples = @backingInt(settings.samples);
            try self.write(.CONVCTRL, .{ .ADCACCUM = samples, .CONVERT = 0 });
            try self.write(.COMPCAPL, .{ .VALUE = @truncate(settings.compensation) });
            try self.write(.COMPCAPH, .{ .VALUE = @intCast(settings.compensation >> 8) });
            try self.write(.INTCAP, .{ .VALUE = settings.gain });
            try self.write(.BURSTMODE, .{ .VALUE = burst_mode });
            try self.write(.CONVCTRL, .{ .ADCACCUM = samples, .CONVERT = 1 });
            // `SYNC` counts against the same bound, since it could stay set until the end.
            try self.wait(is_converted, self.timeouts.conversion_us);
            return (try self.read(.RESULT)).SUM;
        }

        fn set_enabled(self: *Self, enabled: u1) error{Timeout}!void {
            var control = try self.read(.CTRLA);
            control.ENABLE = enabled;
            try self.write(.CTRLA, control);
        }

        /// The only access that does not wait for `SYNC`: after an error it may never clear.
        fn reset(self: *Self) void {
            self.io.write(.CTRLA, .{ .SWRST = 1, .ENABLE = 0, .RUNSTDBY = 0, .reserved3 = 0 });
        }

        fn read(self: *Self, comptime register: Register) error{Timeout}!Fields(register) {
            try self.synchronize();
            return self.io.read(register);
        }

        fn write(self: *Self, comptime register: Register, value: Fields(register)) error{Timeout}!void {
            try self.synchronize();
            self.io.write(register, value);
        }

        fn synchronize(self: *Self) error{Timeout}!void {
            try self.wait(is_synchronized, self.timeouts.sync_us);
        }

        fn is_synchronized(self: *Self) bool {
            return self.io.read(.SYNC).BUSY == 0;
        }

        fn is_converted(self: *Self) bool {
            return self.is_synchronized() and self.io.read(.CONVCTRL).CONVERT == 0;
        }

        fn is_reset(self: *Self) bool {
            return self.is_synchronized() and self.io.read(.CTRLA).SWRST == 0;
        }

        fn wait(self: *Self, comptime done: fn (*Self) bool, us: u32) error{Timeout}!void {
            if (done(self)) return;
            var timeout = self.io.timeout(us);
            while (true) {
                const expired = timeout.expired();
                // A preemption can outlast the time-out.
                if (done(self)) return;
                if (expired) return error.Timeout;
            }
        }
    };
}
