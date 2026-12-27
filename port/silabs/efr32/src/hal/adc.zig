const mz = @import("microzig");
const hal = @import("../hal.zig");
const clocks = hal.clocks;
const gpio = hal.gpio;
const sequence = @import("adc_sequence.zig");

const p = mz.chip.peripherals;
const adc = p.IADC0;

pub const Instance = enum { IADC0 };
pub const Internal = enum { vss, avdd_div4 };
pub const Error = sequence.Error || error{ Busy, Closed };

pub fn resources(comptime instance: Instance, comptime pin: ?gpio.Pin) []const hal.ownership.Resource {
    const own = hal.ownership;
    const peripheral = own.Resource{ .peripheral = @field(own.Peripheral, @tagName(instance)) };
    if (pin) |pad| return &.{ peripheral, .{ .pin = pad }, .{ .analog_bus = pad.analog_bus() } };
    return &.{peripheral};
}

const cleanup_us = 200;
const source = clocks.kernel_clock(.iadc0);
const fastest = @as(u64, source.source_hz) * (1_000_000 + @as(u64, source.tolerance.high_ppm));
const slowest = @as(u64, source.source_hz) * (1_000_000 - @as(u64, source.tolerance.low_ppm));

fn ceil_div(n: u64, d: u64) u64 {
    return (n + d - 1) / d;
}

// RM §§23.3.2–3. Round against the fastest possible source.
const hs_div = ceil_div(fastest, 40_000_000 * 1_000_000);
const adc_div = @max(if (hs_div == 1) 1 else 2, ceil_div(fastest, hs_div * 10_000_000 * 1_000_000));
const timebase = ceil_div(fastest, hs_div * 1_000_000 * 1_000_000);

pub fn Adc(comptime pin: ?gpio.Pin) type {
    return AdcWithGain(pin, .unity);
}

pub const Gain = enum { half, unity };

pub fn AdcWithGain(comptime pin: ?gpio.Pin, comptime analog_gain: Gain) type {
    comptime {
        if (pin) |pad| pad.validate();
        if (hs_div > 4 or adc_div > 1024 or timebase > 128 or slowest < hs_div * adc_div * 100_000 * 1_000_000)
            @compileError("IADC clock is outside its supported range");
    }
    return struct {
        const Self = @This();
        const Mode = enum { closed, opened, reset_needed, closing };
        mode: Mode = .closed,
        allocated: bool = false,

        pub fn init(self: *Self, limit: clocks.Deadline) Error!void {
            if (self.mode != .closed and self.mode != .reset_needed) return error.Busy;
            if (limit.expired()) return error.Timeout;
            clocks.enable(.iadc0);
            self.mode = .reset_needed;
            var hw: Hardware = .{ .trace = null, .analog_gain = analog_gain };
            try sequence.disable(&hw, limit);
            if (limit.expired()) return error.Timeout;
            if (pin) |pad| if (!self.allocated) {
                pad.analog(true);
                self.allocated = true;
            };
            sequence.configure(hw);
            self.mode = .opened;
        }

        pub fn sample(self: *Self, input: Internal, limit: clocks.Deadline) Error!u12 {
            return self.sample_traced(input, limit, null);
        }

        pub fn sample_traced(self: *Self, input: Internal, limit: clocks.Deadline, trace: ?*Trace) Error!u12 {
            const selection = hal.register_value(&adc.SINGLE, .{
                .PORTPOS = .SUPPLY,
                .PINPOS = @as(u4, switch (input) {
                    .vss => 2,
                    .avdd_div4 => 0,
                }),
                .PORTNEG = .GND,
            });
            return self.read(selection, limit, trace);
        }

        pub fn sample_pin(self: *Self, limit: clocks.Deadline) Error!u12 {
            const pad = pin orelse @compileError("IADC GPIO input requires a claimed pin");
            const selection = hal.register_value(&adc.SINGLE, .{
                .PORTPOS = switch (pad.port) {
                    .a => .PORTA,
                    .b => .PORTB,
                    .c => .PORTC,
                    .d => .PORTD,
                },
                .PINPOS = pad.index,
                .PORTNEG = .GND,
            });
            return self.read(selection, limit, null);
        }

        fn read(self: *Self, selection: Selection, limit: clocks.Deadline, trace: ?*Trace) Error!u12 {
            if (self.mode == .reset_needed) try self.init(limit);
            if (self.mode != .opened) return error.Closed;
            if (limit.expired()) return error.Timeout;
            var hw: Hardware = .{ .trace = trace };
            const value = sequence.convert(&hw, selection, limit) catch |err| {
                const cleanup = clocks.cpu_deadline(cleanup_us);
                sequence.recover(&hw, cleanup) catch {
                    self.mode = .reset_needed;
                    sequence.disable(&hw, clocks.cpu_deadline(cleanup_us)) catch {};
                };
                return err;
            };
            if (trace) |log| log.finished = hw.last_status;
            return value;
        }

        pub fn deinit(self: *Self) Error!void {
            if (self.mode == .closed) return;
            self.mode = .closing;
            var hw: Hardware = .{ .trace = null };
            try sequence.disable(&hw, clocks.cpu_deadline(cleanup_us));
            if (pin) |pad| if (self.allocated) {
                pad.analog(false);
                self.allocated = false;
            };
            clocks.disable(.iadc0);
            self.mode = .closed;
        }
    };
}

const Selection = @TypeOf(adc.SINGLE.read());
const Snapshot = @TypeOf(adc.STATUS.read());

/// The observer receives the raw status just before START and the status
/// snapshot that confirmed a successful return.
pub const Trace = struct {
    before_start: ?Snapshot = null,
    finished: ?Snapshot = null,
    starts: u32 = 0,
    pops: u32 = 0,
};

const Hardware = struct {
    analog_gain: Gain = .unity,
    trace: ?*Trace,
    last_status: ?Snapshot = null,

    pub fn configure_control(_: @This()) void {
        clocks.select_kernel_clock(.iadc0);
        adc.CTRL.write(hal.register_value(&adc.CTRL, .{ .HSCLKRATE = hs_div - 1, .TIMEBASE = timebase - 1 }));
    }

    pub fn configure_fields(self: @This()) void {
        const cfg = &adc.CFG[0];
        const setting: @TypeOf(cfg.CFG.read().ANALOGGAIN) = if (self.analog_gain == .half) .ANAGAIN0P5 else .ANAGAIN1;
        cfg.CFG.write(hal.register_value(&cfg.CFG, .{
            .ADCMODE = .NORMAL,
            .ANALOGGAIN = setting,
            .OSRHS = .HISPD2,
            .REFSEL = .VBGR,
            .DIGAVG = .AVG1,
        }));
        cfg.SCHED.write(hal.register_value(&cfg.SCHED, .{ .PRESCALE = adc_div - 1 }));

        // RM §23.3.6.1: NORMAL/OSR2 uses the same gain and offset
        // calibration for 0.5x and 1x. SDK IADC_init uses 1210 mV for VBGR.
        const gain = @backingInt(p.DEVINFO.IADC0GAIN0.read().GAINCANA1);
        const offset: i16 = @bitCast(@backingInt(p.DEVINFO.IADC0NORMALOFFSETCAL0.read().OFFSETANA1NORM));
        const gain_low: u13 = @truncate(gain);
        const gain_high: u1 = @truncate(gain >> 15);
        const zero = (@as(f32, @floatFromInt(offset)) * (1250.0 / 1210.0)) * 4.0 + 81920.0;
        const correction = if (gain_high == 1 and gain_low == 0)
            -zero
        else
            524288.0 - (@as(f32, @floatFromInt(gain)) / 32768.0) * (zero + 524288.0);
        const signed: i18 = @intFromFloat(@max(-131072.0, @min(131071.0, @round(correction))));
        cfg.SCALE.write(hal.register_value(&cfg.SCALE, .{
            .OFFSET = @as(u18, @bitCast(signed)),
            .GAIN13LSB = gain_low,
            .GAIN3MSB = gain_high,
        }));

        adc.IEN.write(hal.register_value(&adc.IEN, .{}));
        adc.TRIGGER.write(hal.register_value(&adc.TRIGGER, .{
            .SINGLETRIGSEL = .IMMEDIATE,
            .SINGLETRIGACTION = .ONCE,
            .SINGLETAILGATE = .TAILGATEOFF,
        }));
        adc.SINGLEFIFOCFG.write(hal.register_value(&adc.SINGLEFIFOCFG, .{ .ALIGNMENT = .RIGHT12, .DVL = .VALID1 }));
    }

    pub fn enable(_: @This()) void {
        adc.EN.write(hal.register_value(&adc.EN, .{ .EN = .ENABLE }));
    }

    pub fn enabled(_: @This()) bool {
        return adc.EN.read().EN == .ENABLE;
    }

    pub fn disable(_: @This()) void {
        adc.EN.write(hal.register_value(&adc.EN, .{ .EN = .DISABLE }));
    }

    pub fn wait_disabled(_: @This(), limit: clocks.Deadline) bool {
        return clocks.wait_bits(&adc.EN, &.{ "EN", "DISABLING" }, false, limit);
    }

    pub fn status(self: *@This()) sequence.Status {
        const s = adc.STATUS.read();
        self.last_status = s;
        return .{
            .queue = @backingInt(s.SINGLEQEN) != 0,
            .pending = @backingInt(s.SINGLEQUEUEPENDING) != 0,
            .converting = @backingInt(s.CONVERTING) != 0,
            .sync = @backingInt(s.SYNCBUSY) != 0,
            .writing = @backingInt(s.SINGLEWRITEPENDING) != 0,
            .flushing = @backingInt(s.SINGLEFIFOFLUSHING) != 0,
            .valid = @backingInt(s.SINGLEFIFODV) != 0,
        };
    }

    pub fn input(_: *@This(), selection: Selection) void {
        adc.SINGLE.write(selection);
    }

    pub fn command(self: *@This(), action: sequence.Command) void {
        switch (action) {
            .start => {
                if (self.trace) |log| {
                    log.before_start = adc.STATUS.read();
                    log.starts += 1;
                }
                adc.CMD.write(hal.register_value(&adc.CMD, .{ .SINGLESTART = 1 }));
            },
            .stop => adc.CMD.write(hal.register_value(&adc.CMD, .{ .SINGLESTOP = 1 })),
            .flush => adc.CMD.write(hal.register_value(&adc.CMD, .{ .SINGLEFIFOFLUSH = 1 })),
        }
    }

    pub fn check_errors(_: *@This()) sequence.Error!void {
        const flags = adc.IF.read();
        if (@backingInt(flags.PORTALLOCERR) != 0) return error.Allocation;
        if (@backingInt(flags.POLARITYERR) != 0) return error.Polarity;
        if (@backingInt(flags.SINGLEFIFOOF) != 0) return error.Overflow;
    }

    pub fn clear_flags(_: *@This()) void {
        hal.write_alias_bits(&adc.IF, .clear, &.{ "PORTALLOCERR", "POLARITYERR", "SINGLEFIFOOF", "SINGLEFIFOUF", "SINGLEDONE", "SINGLECMP", "SINGLEFIFODVL" });
    }

    pub fn count(_: *@This()) u4 {
        return @backingInt(adc.SINGLEFIFOSTAT.read().FIFOREADCNT);
    }

    pub fn pop(self: *@This()) u12 {
        if (self.trace) |log| log.pops += 1;
        return @truncate(@backingInt(adc.SINGLEFIFODATA.read().DATA));
    }
};
