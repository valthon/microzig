//! An infrared transmitter, whose frames the timers and the DMAC make, and a receiver, whose marks a timer
//! measures. See docs/design/samd21-infrared.md. "DS" is DS40001882L.
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const dmac = @import("dmac.zig");
const eic = @import("eic.zig");
const events = @import("events.zig");
const power_holds = @import("power_holds.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;
const nec = microzig.drivers.ir.nec;

/// Uses TCC0, TCC1 and a DMA channel. The state is in the type. All functions belong to one context at a
/// time.
pub fn Transmitter(comptime options: struct {
    /// Lights the LED while high.
    pin: Pin,
}) type {
    return struct {
        const pin = options.pin;
        const carrier = peripherals.TCC0;
        const unit_timer = peripherals.TCC1;

        var sender: Sender(Registers, pulse_clocks) = .{ .io = .{} };
        /// Valid in every phase but `off`.
        var channel: dmac.Channel = undefined;

        /// Does nothing if the transmitter is already on. `Busy` while it sends.
        pub fn init() (clocks.Error || error{ Busy, NoChannel })!void {
            try sender.init();
        }

        /// Starts a frame and returns. Each entry stands for 562.5 us, true for carrier. The slice is free
        /// afterwards. The LED is dark after the last entry. A few entries of carrier are also the light for a
        /// reading of a proximity sensor.
        pub fn send(units: []const bool) error{ Busy, NotReady, Timeout, TooLong }!void {
            try sender.send(units);
        }

        /// Waits for the end of the frame, which goes on after a `Timeout`. `BusError` tells once that the
        /// last frame was cut off.
        pub fn wait(timeout_us: u32) error{ BusError, NotReady, Timeout }!void {
            try sender.wait(timeout_us);
        }

        /// Ends a frame at once and turns the LED off.
        pub fn stop() void {
            sender.stop();
        }

        /// The pin is an input afterwards. `Busy` while a frame is sent.
        pub fn deinit() error{Busy}!void {
            try sender.deinit();
        }

        fn on_transfer_end(_: ?*anyopaque, result: dmac.Result) void {
            sender.end(result);
        }

        const Registers = struct {
            const settings = &peripherals.PORT.GROUP[@backingInt(pin.port)].PINCFG[pin.number];

            comptime {
                const on_carrier_timer = pin.port == .a and (pin.number == 15 or pin.number == 23) or
                    pin.port == .b and pin.number == 11;
                if (!on_carrier_timer) @compileError("the infrared LED needs a pin with TCC0/WO[5] (DS Table 7-1)");
            }

            fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
                return microzig.interrupt.enter_critical_section();
            }

            pub fn timeout(_: Registers, us: u32) time.Timeout {
                return .init(us);
            }

            fn prevent_standby(_: Registers) void {
                power_holds.hold(.infrared);
            }

            fn allow_standby(_: Registers) void {
                power_holds.release(.infrared);
            }

            fn start_up(io: Registers) (clocks.Error || error{NoChannel})!void {
                clocks.open_bus(.tcc0);
                clocks.open_bus(.tcc1);
                try clocks.connect(.TCC0_TCC1, .GCLK0);

                try reset_control_timer(io, carrier);
                carrier.WAVE.write_raw(2); // Normal PWM.
                carrier.PER.write_raw(carrier_clocks - 1);
                try reset_control_timer(io, unit_timer);
                unit_timer.PER.write_raw(unit_clocks - 1);
                try synchronize_control_timer(io, carrier);
                try synchronize_control_timer(io, unit_timer);

                channel = try dmac.claim();
                pin.put(0);
                pin.set_direction(.out);
                pin.set_input_enable(true);
                // Leaves the multiplexer at TCC0 for `connect_pin`.
                pin.set_function(.f);
                pin.set_function(null);
            }

            fn shut_down(_: Registers) void {
                pin.set_direction(.in);
                // A channel that does not stop can't be used again, so nobody gets it.
                if (channel.stop()) |_| channel.release() else |_| {}
            }

            fn connect_pin(_: Registers, connected: bool) void {
                settings.modify(.{ .PMUXEN = @intFromBool(connected) });
            }

            /// The buffer first, or it could still change the compare value.
            fn clear_pulse(io: Registers) error{Timeout}!void {
                try synchronize_control_timer(io, carrier);
                carrier.CCB[1].write_raw(0);
                try synchronize_control_timer(io, carrier);
                carrier.CC[1].write_raw(0);
                try synchronize_control_timer(io, carrier);
                try synchronize_control_timer(io, unit_timer);
            }

            fn clear_overflow(_: Registers) void {
                unit_timer.INTFLAG.write_raw(1); // OVF
            }

            fn start_transfer(_: Registers, envelope: []const u32) error{Timeout}!void {
                channel.start(.{
                    .source = .{ .increment = @intFromPtr(envelope.ptr) },
                    .destination = .{ .fixed = @intFromPtr(&carrier.CCB[1]) },
                    .beat = .word,
                    .count = envelope.len,
                    .trigger = unit_overflow,
                    .on_done = .init(&on_transfer_end, null),
                }) catch |err| switch (err) {
                    error.Timeout => |e| return e,
                    error.InvalidLength => unreachable,
                };
            }

            fn poll_transfer(_: Registers) void {
                _ = channel.poll();
            }

            fn stop_transfer(_: Registers) error{Timeout}!void {
                try channel.stop();
            }

            fn start_timers(_: Registers) void {
                carrier.CTRLA.write_raw(1 << 1); // ENABLE
                unit_timer.CTRLA.write_raw(1 << 1);
            }

            fn stop_timers(io: Registers) error{Timeout}!void {
                // They can have started just now.
                try synchronize_control_timer(io, unit_timer);
                unit_timer.CTRLA.write_raw(0);
                try synchronize_control_timer(io, carrier);
                carrier.CTRLA.write_raw(0);
            }
        };
    };
}

/// Uses TC3 and channel 0 of the event system. The state is in the type. All functions but `interrupt`
/// belong to one context at a time.
pub fn Receiver(comptime options: struct {
    /// Low while the receiver module sees the carrier.
    pin: Pin,
    /// The protocol, with the interface of the NEC decoder.
    Decoder: type = nec.Decoder,
}) type {
    return struct {
        const pin = options.pin;
        const timer = &peripherals.TC3.COUNT16;

        pub const Frame = options.Decoder.Result;

        var listener: Listener(Registers, options.Decoder, clocks.main_hz) = .{ .io = .{} };

        /// Does nothing if the receiver is already on. `Busy` if the pin's external interrupt line is taken.
        /// The pin's pull stays as it is.
        pub fn init() eic.Error!void {
            if (comptime !handler_installed())
                @compileError("the infrared receiver needs its `interrupt` as TC3 in microzig_options.interrupts");
            try listener.init();
        }

        /// The last complete frame, once.
        pub fn poll() ?Frame {
            return listener.poll();
        }

        /// Counts since `init`.
        pub fn status() Status {
            return listener.status();
        }

        /// Drops a frame that was not taken.
        pub fn deinit() void {
            listener.deinit();
        }

        /// Install it as `microzig_options.interrupts.TC3`.
        pub fn interrupt() callconv(.c) void {
            listener.interrupt();
        }

        fn handler_installed() bool {
            const handler = microzig.options.interrupts.TC3 orelse return false;
            return handler.c == &interrupt;
        }

        const Registers = struct {
            const evsys = peripherals.EVSYS;

            fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
                return microzig.interrupt.enter_critical_section();
            }

            fn prevent_standby(_: Registers) void {
                power_holds.hold(.infrared);
            }

            fn allow_standby(_: Registers) void {
                power_holds.release(.infrared);
            }

            fn start_up(_: Registers) eic.Error!void {
                clocks.open_bus(.evsys);
                clocks.open_bus(.tc3);
                try clocks.connect(.TCC2_TC3, .GCLK0);
                try eic.attach_event(pin, .low);
                errdefer eic.detach(pin);

                try reset_timer(timer);
                timer.CTRLC.write(.{ .INVEN0 = 0, .INVEN1 = 0, .CPTEN0 = 1, .CPTEN1 = 1 });
                timer.EVCTRL.write(.{ .EVACT = .PWP, .TCINV = 0, .TCEI = 1, .OVFEO = 0, .MCEO0 = 0, .MCEO1 = 0 });
                try synchronize_timer(timer);
                timer.CTRLA.write(.{
                    .SWRST = 0,
                    .ENABLE = 1,
                    .MODE = .COUNT16,
                    .WAVEGEN = .NFRQ,
                    .PRESCALER = .DIV16,
                    .RUNSTDBY = 0,
                    .PRESCSYNC = .GCLK,
                });
                try synchronize_timer(timer);

                // DS 24.6.2.3 wants the user first.
                connect_timer(true);
                evsys.CHANNEL.write(.{
                    .CHANNEL = event_channel,
                    .SWEVT = 0,
                    .EVGEN = first_line_event + @as(u7, eic.line_of(pin)),
                    .PATH = .ASYNCHRONOUS,
                    .EDGSEL = .NO_EVT_OUTPUT,
                });
            }

            fn shut_down(_: Registers) void {
                eic.detach(pin);
                connect_timer(false);
                evsys.CHANNEL.write(.{
                    .CHANNEL = event_channel,
                    .SWEVT = 0,
                    .EVGEN = 0,
                    .PATH = .SYNCHRONOUS,
                    .EDGSEL = .NO_EVT_OUTPUT,
                });
                // The next `init` tries again and reports it.
                reset_timer(timer) catch {};
            }

            fn connect_timer(connected: bool) void {
                // DS Table 24-2. 0 is no channel.
                evsys.USER.write(.{
                    .USER = 0x12,
                    .CHANNEL = @fromBackingInt(if (connected) event_channel + 1 else 0),
                });
            }

            fn enable_interrupt(_: Registers) void {
                timer.INTENSET.write(.{ .OVF = 0, .ERR = 0, .SYNCRDY = 0, .MC0 = 0, .MC1 = 1 });
                microzig.interrupt.enable(.TC3);
            }

            fn disable_interrupt(_: Registers) void {
                timer.INTENCLR.write(.{ .OVF = 0, .ERR = 0, .SYNCRDY = 0, .MC0 = 0, .MC1 = 1 });
            }

            fn read_mark(_: Registers) u16 {
                return timer.CC[0].read().CC;
            }

            fn read_period(_: Registers) u16 {
                return timer.CC[1].read().CC;
            }

            fn flags(_: Registers) CaptureFlags {
                const all = timer.INTFLAG.read();
                return .{ .overflow = all.OVF != 0, .capture_lost = all.ERR != 0 };
            }

            fn clear_flags(_: Registers, set: CaptureFlags) void {
                timer.INTFLAG.write(.{
                    .OVF = @intFromBool(set.overflow),
                    .ERR = @intFromBool(set.capture_lost),
                    .SYNCRDY = 0,
                    .MC0 = 0,
                    .MC1 = 0,
                });
            }
        };
    };
}

pub const Status = struct {
    /// Frames that broke off after their header, or whose times were lost because the handler came too late.
    /// A frame whose header was lost is not counted.
    dropped: u32 = 0,
    /// Frames that came before `poll` took the one before.
    overruns: u32 = 0,
};

pub const CaptureFlags = struct {
    /// The counter has wrapped, so the period is wrong.
    overflow: bool = false,
    /// The hardware kept an older time instead of a new one.
    capture_lost: bool = false,
};

const peripherals = microzig.chip.peripherals;

/// The center frequency of the usual receiver modules.
const carrier_hz = 38_000;
const carrier_clocks = (clocks.main_hz + carrier_hz / 2) / carrier_hz;
/// The usual duty cycle of remote controls.
const pulse_clocks = carrier_clocks / 3;
const unit_clocks = clocks.main_hz / 1_000_000 * nec.unit_ns / 1_000;
/// The DMA trigger of an overflow of TCC1, DS 20.8.19.
const unit_overflow: dmac.Trigger = @fromBackingInt(0x12);

const event_channel = events.infrared;
/// Of `EXTINT0`, DS Table 24-3. The lines follow it.
const first_line_event = 0x0c;
const capture_prescaler = 16;

/// Far above the few clock periods of a synchronization (DS 14.3.1.7).
const synchronization_timeout_us = 1_000;

/// `timer` is a TC in 16-bit mode. An image that started without a reset can inherit a running one.
fn reset_timer(timer: anytype) error{Timeout}!void {
    try synchronize_timer(timer);
    // DS 30.6.2.2 wants it disabled first.
    timer.CTRLA.modify(.{ .ENABLE = 0 });
    try synchronize_timer(timer);
    timer.CTRLA.write_raw(1); // SWRST
    try synchronize_timer(timer);
}

fn synchronize_timer(timer: anytype) error{Timeout}!void {
    var timeout: time.Timeout = .init(synchronization_timeout_us);
    var expired = false;
    while (timer.STATUS.read().SYNCBUSY != 0) {
        if (expired) return error.Timeout;
        expired = timeout.expired();
    }
}

/// `timer` is a TCC. `io` makes the time-outs, as in `Sender`.
pub fn reset_control_timer(io: anytype, timer: anytype) error{Timeout}!void {
    // DS 31.6.2.2 wants it disabled first. After a standby the other bits can stay set until this reset (ER 1.16.7).
    const swrst_and_enable = 0b11;
    try wait_for_bits(io, timer, swrst_and_enable);
    timer.CTRLA.write_raw(0);
    try wait_for_bits(io, timer, swrst_and_enable);
    timer.CTRLA.write_raw(1); // SWRST
    try wait_for_bits(io, timer, swrst_and_enable);
}

fn synchronize_control_timer(io: anytype, timer: anytype) error{Timeout}!void {
    try wait_for_bits(io, timer, 0xffff_ffff);
}

/// Until these bits of `SYNCBUSY` are 0.
fn wait_for_bits(io: anytype, timer: anytype, bits: u32) error{Timeout}!void {
    var timeout = io.timeout(synchronization_timeout_us);
    var expired = false;
    while (timer.SYNCBUSY.raw & bits != 0) {
        if (expired) return error.Timeout;
        expired = timeout.expired();
    }
}

/// The state machine of the transmitter. `Io` makes the accesses to the timers, the pin and the DMA channel,
/// so that host tests can run it on a model. `pulse_width` is that of the carrier, in its clocks.
pub fn Sender(comptime Io: type, comptime pulse_width: u32) type {
    return struct {
        const Self = @This();
        const Phase = enum { off, idle, sending };

        io: Io,
        phase: Phase = .off,
        /// A bus error cut the last frame off, and nobody knows yet.
        failed: bool = false,
        /// The carrier's pulse for each unit, in clocks. The DMAC reads them while `sending`.
        envelope: [nec.max_units + 1]u32 = undefined,

        pub fn init(self: *Self) (clocks.Error || error{ Busy, NoChannel })!void {
            switch (self.current_phase()) {
                .off => {},
                .idle => return,
                .sending => return error.Busy,
            }
            self.io.prevent_standby();
            errdefer self.io.allow_standby();
            try self.io.start_up();
            self.failed = false;
            self.phase = .idle;
        }

        pub fn send(self: *Self, units: []const bool) error{ Busy, NotReady, Timeout, TooLong }!void {
            try self.require_idle();
            if (units.len > nec.max_units) return error.TooLong;
            for (units, self.envelope[0..units.len]) |lit, *pulse| pulse.* = if (lit) pulse_width else 0;
            self.envelope[units.len] = 0;
            // A frame that was cut off can have left a pulse, which the lead-in would show.
            try self.io.clear_pulse();
            // An old overflow would start the first beat at once (ER 1.16.4).
            self.io.clear_overflow();
            self.failed = false;
            // No beat before the timers run, so the callback finds this phase.
            self.phase = .sending;
            self.io.start_transfer(self.envelope[0 .. units.len + 1]) catch |err| {
                // Only this makes the channel usable again.
                self.io.stop_transfer() catch {};
                self.phase = .idle;
                return err;
            };
            // Before the timers: a frame that ends while this is interrupted takes the pin back.
            self.io.connect_pin(true);
            self.io.start_timers();
        }

        pub fn wait(self: *Self, timeout_us: u32) error{ BusError, NotReady, Timeout }!void {
            var timeout = self.io.timeout(timeout_us);
            var expired = false;
            while (true) {
                switch (self.current_phase()) {
                    .off => return error.NotReady,
                    .idle => {
                        defer self.failed = false;
                        return if (self.failed) error.BusError;
                    },
                    .sending => {},
                }
                if (expired) return error.Timeout;
                expired = timeout.expired();
            }
        }

        pub fn stop(self: *Self) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.phase != .sending) return;
            // Drops a result that waits for its interrupt. Without the timers a channel that does not stop gets
            // no more triggers.
            self.io.stop_transfer() catch {};
            self.rest();
        }

        pub fn deinit(self: *Self) error{Busy}!void {
            self.require_idle() catch |err| switch (err) {
                error.NotReady => return,
                error.Busy => |e| return e,
            };
            self.io.shut_down();
            self.phase = .off;
            self.io.allow_standby();
        }

        fn require_idle(self: *Self) error{ Busy, NotReady }!void {
            switch (self.current_phase()) {
                .off => return error.NotReady,
                .idle => {},
                .sending => return error.Busy,
            }
        }

        fn current_phase(self: *Self) Phase {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            // Calls `end` if the channel is done, also when the interrupt can't.
            if (self.phase == .sending) self.io.poll_transfer();
            return self.phase;
        }

        /// Called in the critical section that took the result of the channel.
        pub fn end(self: *Self, result: dmac.Result) void {
            self.failed = result == .bus_error;
            self.rest();
        }

        fn rest(self: *Self) void {
            // First, since the timers can fail to stop. After a whole frame it cuts at most the last pulse.
            self.io.connect_pin(false);
            self.io.stop_timers() catch {};
            self.phase = .idle;
        }
    };
}

/// The state machine of the receiver. `Io` is as in `Sender`.
pub fn Listener(comptime Io: type, comptime Decoder: type, comptime timer_hz: u32) type {
    return struct {
        const Self = @This();

        io: Io,
        on: bool = false,
        decoder: Decoder = .init,
        /// Complete, and not taken yet.
        frame: ?Decoder.Result = null,
        counts: Status = .{},

        pub fn init(self: *Self) eic.Error!void {
            if (self.on) return;
            self.io.prevent_standby();
            errdefer self.io.allow_standby();
            try self.io.start_up();
            self.decoder = .init;
            self.counts = .{};
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.on = true;
            self.io.enable_interrupt();
        }

        pub fn deinit(self: *Self) void {
            if (!self.on) return;
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                self.io.disable_interrupt();
                self.on = false;
                self.frame = null;
            }
            self.io.shut_down();
            self.io.allow_standby();
        }

        pub fn poll(self: *Self) ?Decoder.Result {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            defer self.frame = null;
            return self.frame;
        }

        pub fn status(self: *Self) Status {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            return self.counts;
        }

        /// At the start of a mark, for the mark before it.
        pub fn interrupt(self: *Self) void {
            // The interrupt controller can keep one from before `deinit`.
            if (!self.on) return;
            // This clears `MC0` and `MC1` (DS 30.10.10). An error flag that is read after it can belong to this
            // interval, and one that comes later belongs to the next interrupt.
            const mark = self.io.read_mark();
            const period = self.io.read_period();
            const flags = self.io.flags();
            if (flags.overflow or flags.capture_lost) {
                self.io.clear_flags(flags);
                if (self.decoder.is_receiving()) self.counts.dropped +%= 1;
                self.decoder.reset();
                return;
            }
            const frame = self.decoder.feed(microseconds(mark), microseconds(period)) orelse return;
            if (self.frame == null) self.frame = frame else self.counts.overruns +%= 1;
        }

        fn microseconds(ticks: u16) u32 {
            return @as(u32, ticks) * capture_prescaler / (timer_hz / 1_000_000);
        }
    };
}
