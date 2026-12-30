//! Runs the state machine of pwm.zig on a model of a TCC and its pads. "DS" is DS40001882L.
const std = @import("std");
const clocks = @import("clocks.zig");
const control_timers = @import("control_timers.zig");
const infrared_tests = @import("infrared_tests.zig");
const pwm = @import("pwm.zig");
const servo_pulse = @import("servo_pulse");
const Pin = @import("gpio.zig").Pin;
const testing = std.testing;

const a2: Pin = .{ .port = .a, .number = 6 };
const a3: Pin = .{ .port = .a, .number = 7 };
const red_led: Pin = .{ .port = .a, .number = 17 };

const Level = enum { low, high, floating };

/// A timer whose every register needs some ticks to arrive, and the pads of its channels. Each access takes one tick.
const Chip = struct {
    /// Of a `CCB`, the slowest.
    const arrival_ticks = 14;
    const history_length = 256;

    const Name = enum { CTRLA, CTRLBCLR, CTRLBSET, WAVE, DRVCTRL, DBGCTRL, PER, CC, CCB };

    const Register = struct {
        chip: *Chip = undefined,
        name: Name,
        index: u2 = 0,
        /// Of `CTRLA` alone, which the driver reads.
        raw: u32 = 0,

        pub fn write_raw(register: *Register, value: u32) void {
            register.chip.write(register.name, register.index, value);
        }
    };

    const Registers = struct {
        SYNCBUSY: struct { raw: u32 = 0 } = .{},
        CTRLA: Register = .{ .name = .CTRLA },
        CTRLBCLR: Register = .{ .name = .CTRLBCLR },
        CTRLBSET: Register = .{ .name = .CTRLBSET },
        WAVE: Register = .{ .name = .WAVE },
        DRVCTRL: Register = .{ .name = .DRVCTRL },
        DBGCTRL: Register = .{ .name = .DBGCTRL },
        PER: Register = .{ .name = .PER },
        CC: [4]Register = indexed(.CC),
        CCB: [4]Register = indexed(.CCB),

        fn indexed(name: Name) [4]Register {
            var of_channels: [4]Register = undefined;
            for (&of_channels, 0..) |*register, index| register.* = .{ .name = name, .index = @intCast(index) };
            return of_channels;
        }
    };

    const Pad = struct {
        pin: Pin,
        /// `WO` of the timer that this pad can carry.
        output: u3,
        function: ?Pin.Function = null,
        direction: Pin.Direction = .in,
        latch: u1 = 0,
        input_enabled: bool = false,
        /// What an input reads.
        outside: Level = .floating,
        idle: Level,
        inactive: Level,

        level: Level = .floating,
        /// Changes of the level at the pin.
        edges: u32 = 0,
        /// Times when the pad did not have the idle level.
        ticks_off_idle: u32 = 0,
        active_in_period: u32 = 0,
    };

    timer: control_timers.Timer,
    registers_: Registers = .{},
    pads: [4]?Pad = @splat(null),
    claims: *control_timers.Claims,
    holds: u32 = 0,

    /// Ticks that a register needs. A `CCB` needs some more, as the chip gives no order between two registers.
    pace: u32 = arrival_ticks - 5,
    /// By bit of `SYNCBUSY`: what arrives, and when.
    arriving: [32]?struct { name: Name, value: u32, in: u32 } = @splat(null),
    enabled: bool = false,
    control: u32 = 0,
    wave: u32 = 0,
    drive: u32 = 0,
    debug: u32 = 1,
    period: u32 = 0,
    compare: [4]u32 = @splat(0),
    buffer: [4]?u32 = @splat(null),
    locked: bool = false,
    count: u32 = 0,
    /// Active ticks of each channel at its pad, for each period.
    history: [history_length][4]u32 = undefined,
    periods: usize = 0,

    clock: enum { off, on, taken } = .off,
    /// No register arrives from this access on.
    frozen_at: ?u32 = null,
    /// Bits of `SYNCBUSY` that only a reset clears.
    broken: u32 = 0,
    /// Writes that the chip discards, as an earlier one is still on its way (DS 14.3.2.2).
    dropped: u32 = 0,
    accesses: u32 = 0,
    /// Waits in a critical section.
    masked_waits: u32 = 0,

    masked: u32 = 0,
    /// Moments at which a handler can run, and the one at which it does.
    openings: u32 = 0,
    interrupt_at: ?u32 = null,
    handler: ?struct { context: *anyopaque, run: *const fn (*anyopaque) void } = null,
    in_handler: bool = false,

    fn connect(chip: *Chip) void {
        inline for (.{ "CTRLA", "CTRLBCLR", "CTRLBSET", "WAVE", "DRVCTRL", "DBGCTRL", "PER" }) |name|
            @field(chip.registers_, name).chip = chip;
        for (&chip.registers_.CC, &chip.registers_.CCB) |*compare, *buffer| {
            compare.chip = chip;
            buffer.chip = chip;
        }
        chip.observe();
        for (&chip.pads) |*slot| if (slot.*) |*pad| {
            pad.edges = 0;
        };
    }

    fn busy_bit(name: Name, index: u2) ?u5 {
        return switch (name) {
            .CTRLA => 1,
            .CTRLBCLR, .CTRLBSET => 2,
            .WAVE => 6,
            .PER => 7,
            .CC => 8 + @as(u5, index),
            .CCB => 19 + @as(u5, index),
            // Without a synchronization (DS 31.6.6).
            .DRVCTRL, .DBGCTRL => null,
        };
    }

    fn write(chip: *Chip, name: Name, index: u2, value: u32) void {
        chip.access();
        std.debug.assert(chip.clock != .off);
        std.debug.assert(index < pwm.channel_count(chip.timer));
        const enabling = if (chip.arriving[1]) |next| next.value & 2 != 0 else chip.enabled;
        switch (name) {
            .WAVE, .DRVCTRL, .PER, .CC => std.debug.assert(!enabling),
            .CTRLA => if (chip.enabled) {
                // DS 31.6.2.2.
                std.debug.assert(value & 1 == 0);
                // The prescaler stays, also in the write that turns the timer off (DS 31.6.2.1).
                std.debug.assert(value & ~@as(u32, 2) == chip.control);
            },
            else => {},
        }
        const bit = busy_bit(name, index) orelse return chip.arrive(name, index, value);
        const busy = &chip.registers_.SYNCBUSY.raw;
        if (busy.* & @as(u32, 1) << bit != 0 or busy.* & 1 != 0) {
            chip.dropped += 1;
            return;
        }
        busy.* |= @as(u32, 1) << bit;
        if (name == .CTRLA and value & 1 != 0) busy.* |= 1;
        chip.arriving[bit] = .{ .name = name, .value = value, .in = if (name == .CCB) chip.pace + 5 else chip.pace };
    }

    fn arrive(chip: *Chip, name: Name, index: u2, value: u32) void {
        defer chip.registers_.CTRLA.raw = chip.control | @as(u32, @intFromBool(chip.enabled)) << 1;
        switch (name) {
            .CTRLA => if (value & 1 != 0) {
                // DS 31.6.2.2: all registers but DBGCTRL.
                chip.enabled = false;
                chip.control = 0;
                chip.wave = 0;
                chip.drive = 0;
                chip.period = 0xff_ffff;
                chip.compare = @splat(0);
                chip.buffer = @splat(null);
                chip.locked = false;
                chip.count = 0;
                chip.arriving = @splat(null);
                chip.registers_.SYNCBUSY.raw = 0;
            } else {
                if (!chip.enabled and value & 2 != 0) chip.count = 0;
                chip.enabled = value & 2 != 0;
                chip.control = value & ~@as(u32, 2);
            },
            .CTRLBSET => chip.locked = chip.locked or value & 2 != 0,
            .CTRLBCLR => chip.locked = chip.locked and value & 2 == 0,
            .WAVE => chip.wave = value,
            .DRVCTRL => chip.drive = value,
            .DBGCTRL => chip.debug = value,
            .PER => chip.period = value,
            .CC => chip.compare[index] = value,
            .CCB => {
                // A duty that arrives at the very end of a period is lost. DS 31.6.2.6 does not say so, the chip does it.
                if (chip.enabled and chip.count == chip.period and !chip.locked) return;
                chip.buffer[index] = value;
            },
        }
    }

    /// One tick of the timer.
    fn tick(chip: *Chip) void {
        const frozen = if (chip.frozen_at) |at| chip.accesses >= at else false;
        if (chip.clock == .on and !frozen) for (&chip.arriving, 0..) |*slot, bit| if (slot.*) |*next| {
            if (chip.broken >> @intCast(bit) & 1 != 0) continue;
            next.in -= 1;
            if (next.in != 0) continue;
            const write_done = next.*;
            slot.* = null;
            chip.registers_.SYNCBUSY.raw &= ~(@as(u32, 1) << @intCast(bit));
            const index: u2 = switch (write_done.name) {
                .CC => @intCast(bit - 8),
                .CCB => @intCast(bit - 19),
                else => 0,
            };
            chip.arrive(write_done.name, index, write_done.value);
        };
        chip.observe();
        if (!chip.enabled) return;
        for (&chip.pads) |*slot| if (slot.*) |*pad| {
            if (pad.level != pad.inactive and pad.function != null) pad.active_in_period += 1;
        };
        if (chip.count < chip.period) {
            chip.count += 1;
            return;
        }
        chip.count = 0;
        for (&chip.pads, &chip.history[chip.periods % history_length]) |*slot, *active| {
            active.* = 0;
            if (slot.*) |*pad| {
                active.* = pad.active_in_period;
                pad.active_in_period = 0;
            }
        }
        chip.periods += 1;
        if (!chip.locked) for (&chip.compare, &chip.buffer) |*compare, *buffer| {
            if (buffer.*) |value| compare.* = value;
            buffer.* = null;
        };
    }

    /// The one that the next period begins with.
    fn next_duty(chip: *Chip, channel: usize) u32 {
        chip.wait(arrival_ticks);
        return chip.buffer[channel] orelse chip.compare[channel];
    }

    fn wait(chip: *Chip, ticks: usize) void {
        for (0..ticks) |_| chip.tick();
    }

    /// DS 31.6.2.5.5: active from the start of a period to the match of the compare register.
    fn output_level(chip: *const Chip, output: u3) Level {
        if (!chip.enabled) return .floating;
        std.debug.assert(chip.wave == 2);
        const active = chip.count < chip.compare[output % pwm.channel_count(chip.timer)];
        const inverted = chip.drive >> (16 + @as(u5, output)) & 1 != 0;
        return if (active != inverted) .high else .low;
    }

    fn observe(chip: *Chip) void {
        for (&chip.pads) |*slot| if (slot.*) |*pad| {
            const level: Level = if (pad.function != null)
                chip.output_level(pad.output)
            else if (pad.direction == .out)
                (if (pad.latch == 1) .high else .low)
            else
                pad.outside;
            pad.edges += @intFromBool(level != pad.level);
            pad.level = level;
            pad.ticks_off_idle += @intFromBool(level != pad.idle);
        };
    }

    fn access(chip: *Chip) void {
        chip.open();
        chip.accesses += 1;
        chip.tick();
    }

    /// The handler can run here, unless interrupts are masked.
    fn open(chip: *Chip) void {
        if (chip.masked != 0 or chip.in_handler) return;
        chip.openings += 1;
        if (chip.interrupt_at != chip.openings) return;
        chip.in_handler = true;
        chip.handler.?.run(chip.handler.?.context);
        chip.in_handler = false;
    }

    fn find(chip: *Chip, pin: Pin) *Pad {
        for (&chip.pads) |*slot| if (slot.*) |*pad| if (std.meta.eql(pad.pin, pin)) return pad;
        unreachable;
    }

    pub fn registers(chip: *Chip) *Registers {
        return &chip.registers_;
    }

    pub fn enter_critical_section(chip: *Chip) CriticalSection {
        chip.access();
        chip.masked += 1;
        return .{ .chip = chip };
    }

    const CriticalSection = struct {
        chip: *Chip,

        pub fn leave(cs: CriticalSection) void {
            cs.chip.masked -= 1;
            cs.chip.open();
        }
    };

    pub fn timeout(chip: *Chip, us: u32) Timeout {
        if (chip.masked != 0) chip.masked_waits += 1;
        return .{ .chip = chip, .left = us };
    }

    const Timeout = struct {
        chip: *Chip,
        left: u32,

        pub fn expired(self: *Timeout) bool {
            self.chip.access();
            self.left -|= 1;
            return self.left == 0;
        }
    };

    pub fn claim_timer(chip: *Chip) error{Busy}!void {
        try chip.claims.take(&.{chip.timer});
    }

    pub fn release_timer(chip: *Chip) void {
        std.debug.assert(chip.claims.taken.contains(chip.timer));
        chip.claims.give_back(&.{chip.timer});
    }

    pub fn prevent_standby(chip: *Chip) void {
        chip.holds += 1;
    }

    pub fn allow_standby(chip: *Chip) void {
        chip.holds -= 1;
    }

    pub fn connect_clock(chip: *Chip) clocks.Error!void {
        chip.access();
        if (chip.clock == .taken) {
            // It still runs, from another generator.
            chip.clock = .on;
            return error.ChannelInUse;
        }
        chip.clock = .on;
    }

    pub fn put(chip: *Chip, pin: Pin, level: u1) void {
        chip.access();
        chip.find(pin).latch = level;
        chip.observe();
    }

    pub fn set_direction(chip: *Chip, pin: Pin, direction: Pin.Direction) void {
        chip.access();
        chip.find(pin).direction = direction;
        chip.observe();
    }

    pub fn set_input_enable(chip: *Chip, pin: Pin, enabled: bool) void {
        chip.access();
        chip.find(pin).input_enabled = enabled;
    }

    pub fn set_function(chip: *Chip, pin: Pin, function: ?Pin.Function) void {
        chip.access();
        chip.find(pin).function = function;
        chip.observe();
    }
};

const clock_hz = 48_000_000;

/// What a handler or the foreground can call.
const Call = enum { start, set_duty, set_duties, stop };

fn Bench(comptime timer: pwm.Timer, comptime outputs: [pwm.channel_count(timer)]?pwm.Output) type {
    return struct {
        const Self = @This();
        const Driver = pwm.Driver(timer, outputs, clock_hz, *Chip);
        const Duties = [outputs.len]u32;
        const Result = (pwm.StartError || pwm.UpdateError)!void;
        const Before = enum { inputs_low, outputs_off_idle };

        const old: Duties = blk: {
            var duties: Duties = @splat(0);
            for (outputs, &duties, 0..) |output, *ticks, channel| if (output != null) {
                ticks.* = 10 + channel;
            };
            break :blk duties;
        };
        const new: Duties = blk: {
            var duties: Duties = old;
            for (&duties) |*ticks| if (ticks.* != 0) {
                ticks.* += 20;
            };
            break :blk duties;
        };
        const first_channel = blk: {
            for (outputs, 0..) |output, channel| if (output != null) break :blk channel;
        };
        const default_rate: Driver.PwmRate = .{ .prescaler = .div1, .period_ticks = 50 };

        claims: control_timers.Claims = .{},
        chip: Chip = undefined,
        driver: Driver = undefined,
        rate: Driver.PwmRate = default_rate,

        call_in_handler: Call = .stop,
        phase_at_interrupt: ?@FieldType(Driver, "phase") = null,
        handler_result: Result = undefined,
        /// The pads were at idle and the GPIO's when the handler's call returned.
        idle_after_handler: bool = false,

        fn connect(self: *Self, before: Before) void {
            self.chip = .{ .timer = timer, .claims = &self.claims };
            for (outputs, self.chip.pads[0..outputs.len], 0..) |output, *slot, channel| if (output) |out| {
                const idle: Level = if (out.idle_high) .high else .low;
                const other: Level = if (out.idle_high) .low else .high;
                slot.* = .{
                    .pin = out.pin,
                    .output = (pwm.route(timer, channel, out.pin) catch unreachable).output,
                    .idle = idle,
                    .inactive = if (out.inverted) .high else .low,
                    .outside = other,
                    .direction = if (before == .outputs_off_idle) .out else .in,
                    .latch = @intFromBool(!out.idle_high),
                };
            };
            // As an earlier image can have left it.
            self.chip.enabled = true;
            self.chip.control = 5 << 8;
            self.chip.registers_.CTRLA.raw = 5 << 8 | 2;
            self.chip.wave = 2;
            self.chip.drive = 0xffff_0000;
            self.chip.period = 3;
            self.chip.compare = @splat(2);
            self.chip.connect();
            self.driver = .{ .io = &self.chip };
        }

        fn interrupt(self: *Self, at: u32, call: Call) void {
            self.call_in_handler = call;
            self.phase_at_interrupt = null;
            self.chip.openings = 0;
            self.chip.interrupt_at = at;
            self.chip.handler = .{ .context = self, .run = handle };
        }

        fn handle(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.phase_at_interrupt = self.driver.phase;
            self.handler_result = self.run(self.call_in_handler);
            self.idle_after_handler = self.pads_rest();
            for (&self.chip.pads) |*slot| if (slot.*) |*pad| {
                pad.ticks_off_idle = 0;
            };
        }

        fn run(self: *Self, call: Call) Result {
            return switch (call) {
                .start => self.driver.start(self.rate, old),
                .set_duty => self.driver.set_duty(first_channel, new[first_channel]),
                .set_duties => self.driver.set_duties(new),
                .stop => self.driver.stop(),
            };
        }

        fn call_directly(self: *Self, call: Call, in_handler: bool) Result {
            self.chip.in_handler = in_handler;
            defer self.chip.in_handler = false;
            return self.run(call);
        }

        fn pads_rest(self: *const Self) bool {
            for (self.chip.pads) |slot| if (slot) |pad| {
                if (pad.level != pad.idle or pad.function != null) return false;
            };
            return true;
        }

        fn expect_rest(self: *const Self) !void {
            try testing.expect(self.pads_rest());
            for (self.chip.pads) |slot| if (slot) |pad| {
                try testing.expectEqual(.out, pad.direction);
                try testing.expect(pad.input_enabled);
            };
        }

        fn expect_untouched(self: *const Self, before: Before) !void {
            for (self.chip.pads) |slot| if (slot) |pad| {
                try testing.expect(pad.level != pad.idle);
                try testing.expectEqual(null, pad.function);
                try testing.expectEqual(if (before == .inputs_low) Pin.Direction.in else .out, pad.direction);
            };
        }

        /// Off, with nothing held.
        fn expect_free(self: *const Self) !void {
            try testing.expectEqual(.off, self.driver.phase);
            try testing.expect(!self.chip.enabled);
            try testing.expect(self.claims.taken.eql(.empty));
            try testing.expectEqual(0, self.chip.holds);
            try testing.expectEqual(0, self.chip.dropped);
            try testing.expectEqual(0, self.chip.masked);
        }

        fn expect_held(self: *const Self) !void {
            try testing.expect(self.claims.taken.eql(.initOne(timer)));
            try testing.expectEqual(1, self.chip.holds);
        }

        fn wait_periods(self: *Self, periods: usize) void {
            const until = self.chip.periods + periods;
            for (0..periods * self.rate.period_ticks + 1) |_| {
                if (self.chip.periods == until) return;
                self.chip.wait(1);
            }
            @panic("the timer does not count");
        }

        /// From the next period on.
        fn expect_duties(self: *Self, duties: Duties) !void {
            self.wait_periods(3);
            const measured = self.chip.history[(self.chip.periods - 1) % Chip.history_length];
            try testing.expectEqualSlices(u32, &duties, measured[0..outputs.len]);
        }

        fn begin(self: *Self) !void {
            self.connect(.inputs_low);
            try self.driver.start(self.rate, old);
            try self.expect_held();
            try self.expect_duties(old);
        }

        fn expect_start_works(self: *Self) !void {
            self.chip.interrupt_at = null;
            self.chip.frozen_at = null;
            try self.driver.start(self.rate, old);
            try self.expect_duties(old);
            try self.driver.stop();
            try self.expect_rest();
            try self.expect_free();
        }
    };
}

const Pair = Bench(.tcc1, .{ .{ .pin = a2 }, .{ .pin = a3 } });
const Four = Bench(.tcc0, .{
    .{ .pin = .{ .port = .a, .number = 8 } },
    .{ .pin = .{ .port = .a, .number = 5 }, .inverted = true, .idle_high = true },
    null,
    .{ .pin = .{ .port = .a, .number = 19 } },
});
const RedLed = Bench(.tcc2, .{ null, .{ .pin = red_led } });

test "a rate is the fastest that is not above the request, with the most steps" {
    inline for (.{ 8_000_000, 48_000_000 }) |source_hz| {
        inline for (.{ .tcc0, .tcc1, .tcc2 }) |timer| {
            const pads: [pwm.channel_count(timer)]?pwm.Output = switch (timer) {
                .tcc0 => .{ .{ .pin = .{ .port = .a, .number = 4 } }, null, null, null },
                .tcc1 => .{ .{ .pin = a2 }, null },
                .tcc2 => .{ null, .{ .pin = red_led } },
                else => unreachable,
            };
            const Driver = pwm.Driver(timer, pads, source_hz, *Chip);
            const most: u64 = if (timer == .tcc2) 0xffff else 0xff_ffff;
            try testing.expectError(error.InvalidRate, Driver.rate(0));
            try testing.expectError(error.InvalidRate, Driver.rate(source_hz / 2 + 1));
            try testing.expectError(error.InvalidRate, Driver.rate(std.math.maxInt(u32)));
            try testing.expectEqual(2, (try Driver.rate(source_hz / 2)).period_ticks);

            var target_hz: u32 = 1;
            while (target_hz <= source_hz / 2) : (target_hz += 1 + target_hz / 50) {
                const rate = try Driver.rate(target_hz);
                const divisor: u64 = rate.prescaler.divisor();
                try testing.expect(rate.period_ticks >= 2 and rate.period_ticks <= most);
                try testing.expect(divisor * rate.period_ticks * target_hz >= source_hz);
                // One tick less is too fast, and the next smaller prescaler has no room.
                try testing.expect(divisor * (rate.period_ticks - 1) * target_hz < source_hz);
                if (rate.prescaler != .div1) {
                    const smaller: pwm.Prescaler = @fromBackingInt(@backingInt(rate.prescaler) - 1);
                    try testing.expect(@as(u64, smaller.divisor()) * most * target_hz < source_hz);
                }
                try testing.expect(rate.hz() <= target_hz);
                try testing.expectEqual(source_hz / (divisor * rate.period_ticks), rate.hz());
            }
        }
    }
    const fine = try Pair.Driver.rate(50);
    try testing.expectEqual(Pair.Driver.PwmRate{ .prescaler = .div1, .period_ticks = 960_000 }, fine);
    const coarse = try RedLed.Driver.rate(50);
    try testing.expectEqual(RedLed.Driver.PwmRate{ .prescaler = .div16, .period_ticks = 60_000 }, coarse);
}

test "microseconds become the nearest number of ticks" {
    const fine = try Pair.Driver.rate(50);
    try testing.expectEqual(0, fine.ticks_for_us(0));
    try testing.expectEqual(72_000, fine.ticks_for_us(1_500));
    try testing.expectEqual(fine.period_ticks, fine.ticks_for_us(20_000));
    try testing.expectEqual(std.math.maxInt(u32), fine.ticks_for_us(std.math.maxInt(u32)));
    // 1.5 ticks, 21.33 µs each: up, and a little less: down.
    const coarse: RedLed.Driver.PwmRate = .{ .prescaler = .div1024, .period_ticks = 100 };
    try testing.expectEqual(2, coarse.ticks_for_us(32));
    try testing.expectEqual(1, coarse.ticks_for_us(31));
}

test "a hand-built rate has to fit the timer" {
    inline for (.{ Pair, RedLed }) |Kind| {
        const most: u32 = if (Kind == RedLed) 0xffff else 0xff_ffff;
        for ([_]struct { u32, bool }{ .{ 0, false }, .{ 1, false }, .{ 2, true }, .{ most, true }, .{ most + 1, false } }) |case| {
            const period_ticks, const fits = case;
            var bench: Kind = .{};
            bench.connect(.inputs_low);
            const result = bench.driver.start(.{ .prescaler = .div1, .period_ticks = period_ticks }, @splat(0));
            if (fits) {
                try result;
                try testing.expectEqual(period_ticks - 1, bench.chip.period);
                continue;
            }
            try testing.expectError(error.InvalidRate, result);
            try testing.expectEqual(0, bench.chip.accesses);
            try testing.expect(bench.claims.taken.eql(.empty));
        }
    }
}

test "the pads are those of the register definition" {
    const definition = @embedFile("register_definition");
    for (std.enums.values(pwm.Timer)) |timer| {
        var found: std.EnumMap(enum { e, f }, [2]u32) = .init(.{ .e = @splat(0), .f = @splat(0) });
        const opening = switch (timer) {
            inline else => |known| "<instance name=\"" ++ comptime upper(known) ++ "\">",
        };
        const from = std.mem.indexOf(u8, definition, opening).?;
        const instance = definition[from..std.mem.indexOfPos(u8, definition, from, "</instance>").?];
        var lines = std.mem.tokenizeScalar(u8, instance, '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "<signal group=\"WO\"") == null) continue;
            const pad = attribute(line, "pad");
            const pin: Pin = .{
                .port = if (pad[1] == 'A') .a else .b,
                .number = try std.fmt.parseInt(u5, pad[2..], 10),
            };
            const output = try std.fmt.parseInt(u3, attribute(line, "index"), 10);
            const function: Pin.Function = if (attribute(line, "function")[0] == 'E') .e else .f;
            const channel = output % pwm.channel_count(timer);
            if (timer == .tcc0 and pin.port == .a and (pin.number == 16 or pin.number == 17)) {
                try testing.expectError(error.MissingOnRevisionA, pwm.route(timer, channel, pin));
                continue;
            }
            try testing.expectEqual(pwm.Route{ .function = function, .output = output }, try pwm.route(timer, channel, pin));
            try testing.expectError(error.WrongChannel, pwm.route(timer, channel + 1, pin));
            const pins = found.getPtr(if (function == .e) .e else .f).?;
            pins[@backingInt(pin.port)] |= @as(u32, 1) << pin.number;
        }
        // No other pad.
        for ([_]@FieldType(Pin, "port"){ .a, .b }) |port| for (0..32) |number| {
            const pin: Pin = .{ .port = port, .number = @intCast(number) };
            const listed = (found.get(.e).?[@backingInt(port)] | found.get(.f).?[@backingInt(port)]) >> pin.number & 1 != 0;
            var routed = false;
            for (0..pwm.channel_count(timer)) |channel| {
                if (pwm.route(timer, channel, pin)) |_| routed = true else |_| {}
            }
            try testing.expectEqual(listed, routed);
        };
    }
    try testing.expectError(error.NoOutput, pwm.route(.tcc1, 0, .{ .port = .b, .number = 9 }));
}

fn upper(comptime timer: pwm.Timer) []const u8 {
    return switch (timer) {
        .tcc0 => "TCC0",
        .tcc1 => "TCC1",
        .tcc2 => "TCC2",
    };
}

fn attribute(line: []const u8, comptime name: []const u8) []const u8 {
    const opening = name ++ "=\"";
    const from = std.mem.indexOf(u8, line, opening).? + opening.len;
    return line[from..std.mem.indexOfScalarPos(u8, line, from, '"').?];
}

test "a start resets what an earlier image has left and makes the asked pulses" {
    inline for (.{ Pair, Four, RedLed }) |Kind| {
        var bench: Kind = .{};
        try bench.begin();
        try testing.expectEqual(0, bench.chip.debug);
        try testing.expectEqual(49, bench.chip.period);
        try bench.driver.set_duties(Kind.new);
        try bench.expect_duties(Kind.new);
        // The ends.
        for ([_]u32{ 0, 1, 49, 50 }) |ticks| {
            var duties = Kind.new;
            for (&duties) |*duty| if (duty.* != 0) {
                duty.* = ticks;
            };
            try bench.driver.set_duties(duties);
            try bench.expect_duties(duties);
            const edges = bench.chip.pads[1].?.edges;
            bench.wait_periods(4);
            const expected: u32 = if (ticks == 0 or ticks == 50) 0 else 8;
            try testing.expectEqual(edges + expected, bench.chip.pads[1].?.edges);
        }
        try bench.driver.stop();
        try bench.expect_rest();
        try bench.expect_free();
    }
}

test "each prescaler has its number" {
    // DS 31.8.1.
    const numbers = [_]struct { pwm.Prescaler, u32, u32 }{
        .{ .div1, 1, 0 },
        .{ .div2, 2, 1 },
        .{ .div4, 4, 2 },
        .{ .div8, 8, 3 },
        .{ .div16, 16, 4 },
        .{ .div64, 64, 5 },
        .{ .div256, 256, 6 },
        .{ .div1024, 1024, 7 },
    };
    for (numbers) |case| {
        const prescaler, const divisor, const number = case;
        try testing.expectEqual(divisor, prescaler.divisor());
        var bench: Pair = .{ .rate = .{ .prescaler = prescaler, .period_ticks = 50 } };
        bench.connect(.inputs_low);
        try bench.driver.start(bench.rate, Pair.old);
        try testing.expectEqual(number << 8, bench.chip.control);
        try bench.driver.stop();
        try bench.expect_free();
    }
}

test "a duty can be anything up to the whole period" {
    var bench: Four = .{};
    bench.connect(.inputs_low);
    try testing.expectError(error.InvalidDuty, bench.driver.start(bench.rate, .{ 51, 0, 0, 0 }));
    try testing.expectError(error.InvalidDuty, bench.driver.start(bench.rate, .{ 0, 0, 1, 0 }));
    try testing.expectEqual(0, bench.chip.accesses);
    try bench.driver.start(bench.rate, Four.old);
    try testing.expectError(error.InvalidDuty, bench.driver.set_duty(0, 51));
    try testing.expectError(error.InvalidDuty, bench.driver.set_duties(.{ 1, 1, 0, 51 }));
    try testing.expectError(error.InvalidDuty, bench.driver.set_duties(.{ 1, 1, 1, 1 }));
    try bench.expect_duties(Four.old);
    try bench.driver.set_duty(3, 50);
    try bench.expect_duties(.{ Four.old[0], Four.old[1], 0, 50 });
}

test "the first pulses are whole and begin together, wherever the period ends in the start" {
    for (2..260) |variant| {
        const period_ticks: u32 = @intCast(2 + variant / 2);
        var bench: Pair = .{ .rate = .{ .prescaler = .div1, .period_ticks = period_ticks } };
        bench.connect(.inputs_low);
        if (variant % 2 == 0) bench.chip.pace = 1;
        const duties = [_]u32{ period_ticks / 2, period_ticks };
        try bench.driver.start(bench.rate, duties);
        bench.chip.wait(Chip.arrival_ticks);
        bench.wait_periods(2);
        var begun = false;
        for (bench.chip.history[0..bench.chip.periods]) |active| {
            begun = begun or active[0] != 0 or active[1] != 0;
            const expected: [2]u32 = if (begun) duties else @splat(0);
            try testing.expectEqualSlices(u32, &expected, active[0..2]);
        }
        try testing.expect(begun);
        try testing.expectEqual(0, bench.chip.dropped);
    }
}

test "every pulse has the old or the new duty, wherever the period ends in an update" {
    for (0..100) |moment| {
        for ([_]Call{ .set_duty, .set_duties }) |call| {
            var bench: Pair = .{};
            try bench.begin();
            bench.chip.wait(moment);
            const from = bench.chip.periods;
            // The second begins while the first is still on its way.
            try bench.run(call);
            const last: Pair.Duties = .{ 40, 5 };
            if (call == .set_duty) try bench.driver.set_duty(0, last[0]) else try bench.driver.set_duties(last);
            bench.wait_periods(3);

            const sequence = [_]Pair.Duties{ Pair.old, Pair.new, last };
            var at: usize = 0;
            for (bench.chip.history[from..bench.chip.periods]) |active| {
                while (at < sequence.len and !same_duties(call, active, sequence[at])) at += 1;
                try testing.expect(at < sequence.len);
            }
            try testing.expectEqual(2, at);
            try testing.expectEqual(0, bench.chip.dropped);
        }
    }
}

/// `set_duty` changes channel 0 alone.
fn same_duties(call: Call, active: [4]u32, duties: Pair.Duties) bool {
    return active[0] == duties[0] and active[1] == if (call == .set_duty) Pair.old[1] else duties[1];
}

test "the pad leaves its idle level only for the inactive one, and only once, before the first pulse" {
    inline for (.{ false, true }) |inverted| {
        inline for (.{ false, true }) |idle_high| {
            const Kind = Bench(.tcc1, .{ .{ .pin = a2, .inverted = inverted, .idle_high = idle_high }, null });
            for (0..50) |moment| {
                var bench: Kind = .{};
                bench.connect(.inputs_low);
                const pad = &bench.chip.pads[0].?;
                // As a pull of the board keeps it, while the latch has the other level.
                pad.outside = pad.idle;
                bench.chip.observe();
                pad.edges = 0;
                try bench.driver.start(bench.rate, .{ 10, 0 });
                const handover: u32 = @intFromBool(inverted != idle_high);
                try testing.expectEqual(handover, pad.edges);
                try testing.expectEqual(pad.inactive, pad.level);
                bench.wait_periods(1);
                try testing.expectEqual(handover, pad.edges);
                bench.wait_periods(2);
                try testing.expectEqual(handover + 4, pad.edges);

                bench.chip.wait(moment);
                const waits = bench.chip.masked_waits;
                const edges = pad.edges;
                const was_idle = pad.level == pad.idle;
                try bench.driver.stop();
                // One of the timer's can come on the way to the critical section.
                try testing.expect(pad.edges <= edges + 1 + @intFromBool(was_idle));
                try testing.expectEqual(waits, bench.chip.masked_waits);
                try bench.expect_rest();
                try bench.expect_free();
                const at_rest = pad.edges;
                bench.chip.wait(200);
                try testing.expectEqual(at_rest, pad.edges);
            }
        }
    }
}

test "a stop in a handler, at every moment of every call" {
    inline for (.{ Pair, Four }) |Kind| {
        for (std.enums.values(Kind.Before)) |before| {
            for (std.enums.values(Call)) |call| {
                var at: u32 = 1;
                while (true) : (at += 1) {
                    var bench: Kind = .{};
                    if (call == .start) bench.connect(before) else try bench.begin();
                    const waits = bench.chip.masked_waits;
                    bench.interrupt(at, .stop);
                    const result = bench.run(call);
                    // It came after the call.
                    const phase = bench.phase_at_interrupt orelse break;
                    try bench.handler_result;
                    const untouched = call == .start and phase == .off;
                    try testing.expectEqual(!untouched, bench.idle_after_handler);
                    if (!untouched) for (bench.chip.pads) |slot| if (slot) |pad| {
                        try testing.expectEqual(0, pad.ticks_off_idle);
                    };
                    switch (call) {
                        .start => switch (phase) {
                            .off, .running => try result,
                            .starting, .stopping => try testing.expectError(error.Stopped, result),
                            .stuck => return error.TestUnexpectedResult,
                        },
                        .set_duty, .set_duties => if (result) |_| {
                            // Between the end of the critical section and the return.
                            try testing.expectEqual(.running, phase);
                        } else |err| try testing.expectEqual(error.WrongMode, err),
                        .stop => try result,
                    }
                    if (call == .start or call == .stop) try testing.expectEqual(waits, bench.chip.masked_waits);
                    if (untouched) try bench.driver.stop();
                    try bench.expect_rest();
                    try bench.expect_free();
                    bench.chip.wait(200);
                    try testing.expect(bench.pads_rest());
                    try bench.expect_start_works();
                }
                try testing.expect(at > 2);
            }
        }
    }
}

test "a start or an update in a handler, at every moment of every call" {
    for ([_]Call{ .start, .set_duty, .set_duties }) |inner| {
        for (std.enums.values(Call)) |call| {
            var at: u32 = 1;
            while (true) : (at += 1) {
                var bench: Pair = .{};
                if (call == .start) bench.connect(.inputs_low) else try bench.begin();
                bench.interrupt(at, inner);
                const result = bench.run(call);
                const phase = bench.phase_at_interrupt orelse break;
                if (inner == .start) {
                    if (phase == .off) try bench.handler_result else try testing.expectError(error.Busy, bench.handler_result);
                } else {
                    if (phase == .running) try bench.handler_result else try testing.expectError(error.WrongMode, bench.handler_result);
                }
                // A start that finds another one running.
                if (call == .start and inner == .start and phase == .off)
                    try testing.expectError(error.Busy, result)
                else
                    try result;
                try testing.expectEqual(0, bench.chip.dropped);
                if (bench.driver.phase == .running) {
                    bench.wait_periods(3);
                    // Whole pulses of one call or of the other.
                    const active = bench.chip.history[(bench.chip.periods - 1) % Chip.history_length];
                    try testing.expect(active[0] == Pair.old[0] or active[0] == Pair.new[0]);
                    try testing.expect(active[1] == Pair.old[1] or active[1] == Pair.new[1]);
                    if (call != .set_duty and inner != .set_duty)
                        try testing.expectEqual(active[0] == Pair.old[0], active[1] == Pair.old[1]);
                    try bench.driver.stop();
                }
                try bench.expect_rest();
                try bench.expect_free();
                try bench.expect_start_works();
            }
            try testing.expect(at > 2);
        }
    }
}

test "every call in every phase, from the foreground and from a handler" {
    const Outcome = pwm.StartError || pwm.UpdateError || error{Done};
    const Phase = @FieldType(Pair.Driver, "phase");
    const expected = std.EnumArray(Phase, std.EnumArray(Call, Outcome)).init(.{
        .off = .init(.{ .start = error.Done, .set_duty = error.WrongMode, .set_duties = error.WrongMode, .stop = error.Done }),
        .starting = .init(.{ .start = error.Busy, .set_duty = error.WrongMode, .set_duties = error.WrongMode, .stop = error.Done }),
        .running = .init(.{ .start = error.Busy, .set_duty = error.Done, .set_duties = error.Done, .stop = error.Done }),
        .stopping = .init(.{ .start = error.Busy, .set_duty = error.WrongMode, .set_duties = error.WrongMode, .stop = error.Done }),
        .stuck = .init(.{ .start = error.Busy, .set_duty = error.WrongMode, .set_duties = error.WrongMode, .stop = error.Done }),
    });
    for (std.enums.values(Phase)) |phase| {
        for (std.enums.values(Call)) |call| {
            for ([_]bool{ false, true }) |in_handler| {
                var bench: Pair = .{};
                bench.connect(.inputs_low);
                try bench.expect_start_works();
                const result: Pair.Result = switch (phase) {
                    .off => bench.call_directly(call, in_handler),
                    .running, .stuck => blk: {
                        try bench.driver.start(bench.rate, Pair.old);
                        if (phase == .stuck) {
                            bench.chip.frozen_at = bench.chip.accesses;
                            try testing.expectError(error.Timeout, bench.driver.stop());
                            bench.chip.frozen_at = null;
                        }
                        try testing.expectEqual(phase, bench.driver.phase);
                        break :blk bench.call_directly(call, in_handler);
                    },
                    // Only a handler can see these.
                    .starting, .stopping => blk: {
                        if (!in_handler) continue;
                        if (phase == .stopping) try bench.driver.start(bench.rate, Pair.old);
                        bench.interrupt(if (phase == .starting) 12 else 4, call);
                        const outer = if (phase == .starting) bench.run(.start) else bench.run(.stop);
                        try testing.expectEqual(phase, bench.phase_at_interrupt.?);
                        if (phase == .starting and call == .stop)
                            try testing.expectError(error.Stopped, outer)
                        else
                            try outer;
                        break :blk bench.handler_result;
                    },
                };
                const outcome: Outcome = if (result) |_| error.Done else |err| err;
                try testing.expectEqual(expected.get(phase).get(call), outcome);
                bench.chip.interrupt_at = null;
                try bench.driver.stop();
                try bench.expect_free();
                try testing.expectEqual(0, bench.chip.masked);
            }
        }
    }
}

test "wrong arguments win over the phase in a start, and the phase over them in an update" {
    var bench: Pair = .{};
    bench.connect(.inputs_low);
    try testing.expectError(error.WrongMode, bench.driver.set_duty(0, 51));
    try testing.expectError(error.WrongMode, bench.driver.set_duties(.{ 51, 0 }));
    try bench.driver.start(bench.rate, Pair.old);
    try testing.expectError(error.InvalidDuty, bench.driver.start(bench.rate, .{ 51, 0 }));
    try testing.expectError(error.InvalidRate, bench.driver.start(.{ .prescaler = .div1, .period_ticks = 1 }, .{ 0, 0 }));
    try testing.expectError(error.Busy, bench.driver.start(bench.rate, Pair.old));
}

test "a timer that stops answering in a start" {
    var frozen_at: u32 = 0;
    while (true) : (frozen_at += 1) {
        var bench: Pair = .{};
        bench.connect(.inputs_low);
        bench.chip.frozen_at = frozen_at;
        if (bench.driver.start(bench.rate, Pair.old)) |_| break else |err| try testing.expectEqual(error.Timeout, err);
        // The reset has not worked either.
        try testing.expectEqual(.stuck, bench.driver.phase);
        try bench.expect_held();
        if (bench.chip.pads[0].?.direction == .in) try bench.expect_untouched(.inputs_low) else try bench.expect_rest();
        try testing.expectError(error.Timeout, bench.driver.stop());
        try bench.expect_rest();
        try bench.expect_held();
        try testing.expectError(error.Busy, bench.driver.start(bench.rate, Pair.old));
        bench.chip.frozen_at = null;
        // A write that was lost before is not one of the next start.
        bench.chip.dropped = 0;
        try bench.driver.stop();
        try bench.expect_free();
        try bench.expect_start_works();
    }
    try testing.expect(frozen_at > 60);
}

test "a register that a reset repairs, and a clock channel of someone else" {
    for ([_]u5{ 2, 6, 7, 8, 9, 19, 20 }) |bit| {
        var bench: Pair = .{};
        bench.connect(.inputs_low);
        bench.chip.broken = @as(u32, 1) << bit;
        try testing.expectError(error.Timeout, bench.driver.start(bench.rate, Pair.old));
        try bench.expect_free();
        if (bit >= 19 or bit == 2) try bench.expect_rest() else try bench.expect_untouched(.inputs_low);
        bench.chip.broken = 0;
        try bench.expect_start_works();
    }
    for (std.enums.values(Pair.Before)) |before| {
        var bench: Pair = .{};
        bench.connect(before);
        bench.chip.clock = .taken;
        try testing.expectError(error.ChannelInUse, bench.driver.start(bench.rate, Pair.old));
        try bench.expect_free();
        try bench.expect_untouched(before);
        try bench.expect_start_works();
    }
}

test "a timer that stops answering in an update or in a stop" {
    for ([_]Call{ .set_duty, .set_duties, .stop }) |call| {
        var after: u32 = 0;
        while (true) : (after += 1) {
            var bench: Pair = .{};
            try bench.begin();
            // An earlier duty is on its way, so the first wait has something to wait for.
            if (call != .stop) try bench.driver.set_duty(0, 3);
            bench.chip.frozen_at = bench.chip.accesses + after;
            if (bench.run(call)) |_| break else |err| try testing.expectEqual(error.Timeout, err);
            try bench.expect_held();
            bench.chip.frozen_at = null;
            if (call == .stop) {
                try testing.expectEqual(.stuck, bench.driver.phase);
                try bench.expect_rest();
                try bench.driver.stop();
            } else {
                try testing.expectEqual(.running, bench.driver.phase);
                // The same call again repairs the value and the lock.
                bench.chip.wait(20);
                try bench.run(call);
                try bench.expect_duties(if (call == .set_duty) .{ Pair.new[0], Pair.old[1] } else Pair.new);
                try bench.driver.stop();
            }
            try bench.expect_rest();
            try bench.expect_free();
        }
        try testing.expect(after > 2);
    }
}

test "infrared and PWM do not share a timer" {
    var remote: infrared_tests.OutputBench = .{};
    remote.connect();
    var bench: Pair = .{};
    bench.connect(.inputs_low);
    bench.chip.claims = &remote.model.timers;
    try remote.sender.init();
    try testing.expectError(error.Busy, bench.driver.start(bench.rate, Pair.old));
    try bench.expect_untouched(.inputs_low);
    try testing.expectEqual(0, bench.chip.holds);
    var led: RedLed = .{};
    led.connect(.inputs_low);
    led.chip.claims = &remote.model.timers;
    try led.driver.start(led.rate, RedLed.old);

    try remote.sender.deinit();
    try bench.driver.start(bench.rate, Pair.old);
    try testing.expectError(error.Busy, remote.sender.init());
    try bench.expect_duties(Pair.old);
    try bench.driver.stop();
    try remote.sender.init();
}

test "the servo routine for the drivers of several chips" {
    var bench: Pair = .{ .rate = try Pair.Driver.rate(servo_pulse.rate_hz) };
    bench.connect(.inputs_low);
    try bench.driver.start(bench.rate, .{ 0, 0 });
    for ([_]u16{ 1_000, 1_500, 2_000 }) |pulse_us| {
        try servo_pulse.set(Pair.Driver, 0, bench.rate, pulse_us, .{&bench.driver}, .{});
        try testing.expectEqual(bench.rate.ticks_for_us(pulse_us), bench.chip.next_duty(0));
    }
}
