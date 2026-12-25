//! Capacitive touch pads on nRF52840 pins, each with a resistor to ground. A measurement charges
//! the pad, holds it high with the internal pull-up until GPIOTE watches it, and lets GPIOTE, PPI
//! and a TIMER time its discharge from there, which a touch makes longer.
//! Feed the counts to `drivers.input.TouchPad`. Design: docs/design/nrf52840-pwm-audio-touch.md.
const microzig = @import("microzig");
const gpio = @import("gpio.zig");
const gpiote = @import("gpiote.zig");
const ppi = @import("ppi.zig");
const timer_hal = @import("timer.zig");

const Duration = microzig.drivers.time.Duration;

/// Far above the discharge of a touched pad through 1 MΩ.
pub const default_timeout: Duration = .from_ms(1);
const max_timeout: Duration = .from_ms(1000);

const ticks_per_us = 16;
const charge_ticks = 10 * ticks_per_us;
/// Several times what an edge takes through GPIOTE and PPI to the timer.
const edge_latency_ticks = 4 * ticks_per_us;
/// Reads of a running timer that can return the same count. One read takes longer than one tick.
const max_equal_reads = 100;

/// What the sensor owns from `init` on. Nobody else may use them.
pub const Options = struct {
    timer: timer_hal.Timer,
    ppi: ppi.Channel,
    gpiote: gpiote.Channel,
};

pub const Reading = struct {
    /// Discharge time in ticks of 62.5 ns, at most the timeout.
    ticks: u32,
    /// The pad was still high at the timeout.
    saturated: bool,
};

pub fn Sensor(comptime options: Options) type {
    if (@backingInt(options.ppi) >= 20) @compileError("PPI channels 20 to 31 have fixed endpoints");
    if (options.ppi.is_reserved()) @compileError("the radio stack of this image uses this PPI channel");
    if (microzig.options.hal.ieee802154 and options.timer == .timer3)
        @compileError("the IEEE 802.15.4 driver uses TIMER3");

    return struct {
        const Self = @This();
        const timer = options.timer;
        // Capture registers of the timer.
        const release_channel = 0;
        const edge_channel = 1;
        const now_channel = 2;

        /// Take the timer and both channels. Between measurements they are off, so there is
        /// nothing to release afterwards.
        pub fn init() error{Busy}!Self {
            if (options.ppi.enabled() or options.gpiote.enabled()) return error.Busy;
            timer.quiesce();
            timer.apply(.{ .mode = .timer, .width = .bits32, .prescaler = 0 }) catch |err| switch (err) {
                error.InvalidPrescaler => unreachable, // 0 is valid.
            };
            return .{};
        }

        /// Charge the pad and time its discharge, waiting up to `timeout`, at most a second.
        /// Interrupts during the wait do not change the result. Afterwards the pad is driven low,
        /// or left an input if something holds it high.
        ///
        /// `error.PadLow` is a pad that is low although the internal pull-up of 11 to 16 kΩ
        /// (PS v1.11 §6.9.3) should hold it high. Its resistance to ground is far below that of a
        /// pad's resistor. `error.EdgeMissed` is a pad that fell without an event from GPIOTE, so its
        /// time is not known. `error.Timeout` is a timer that does not count.
        pub fn measure(_: Self, pin: gpio.Pin, timeout: Duration) error{
            InvalidTimeout,
            InvalidPin,
            PinInUse,
            PadLow,
            EdgeMissed,
            Timeout,
        }!Reading {
            if (timeout.to_us() == 0 or timeout.to_us() > max_timeout.to_us()) return error.InvalidTimeout;
            const limit: u32 = @intCast(timeout.to_us() * ticks_per_us);
            try options.gpiote.check_pin(pin);

            defer finish(pin);
            // One left from before would work against the charge.
            pin.set_pull(.disabled);
            pin.set_input_buffer(.connect);
            timer.start();

            pin.put(1);
            pin.set_direction(.out);
            // The count starts anywhere and can wrap, so only differences are used.
            var clock: Clock = try .init();
            const charging = clock.last;
            while (clock.last -% charging < charge_ticks) try clock.read();

            // The pull-up takes over from the drive and holds the pad until GPIOTE watches it. A pad
            // still driven when event mode takes it over can fall without an event.
            pin.set_pull(.up);
            pin.set_direction(.in);
            try options.gpiote.configure_event(pin, .falling);
            // Only now, so that an event from that change is not captured.
            options.ppi.connect(
                options.gpiote.event_endpoint(),
                timer.capture_endpoint(edge_channel),
                timer.stop_endpoint(),
            ) catch |err| switch (err) {
                error.FixedChannel => unreachable, // Checked at compile time.
            };
            options.ppi.enable();

            const released = try release(pin);
            while (true) {
                try clock.read();
                if (clock.edge()) |edge| {
                    const ticks = edge -% released;
                    // An edge before the release stopped the timer, so the release has its count.
                    if (@as(i32, @bitCast(ticks)) <= 0) return error.PadLow;
                    return .{ .ticks = @min(ticks, limit), .saturated = ticks > limit };
                }
                if (clock.last -% released <= limit) continue;
                if (pin.read() == 1) return .{ .ticks = limit, .saturated = true };
                // It fell just now, or without an event.
                if (!try clock.edge_follows()) return error.EdgeMissed;
            }
        }

        /// Let go of the pad and return the count at that moment.
        fn release(pin: gpio.Pin) error{PadLow}!u32 {
            const config = pin.config_register();
            var without_pull = config.read();
            without_pull.PULL = .disabled;
            const capture = timer.capture_endpoint(release_channel);

            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            // The time between these two writes is part of every result.
            capture.write_raw(1);
            config.write(without_pull);
            // With a pad's resistor it is still high here, so this pad did not stay high on the
            // pull-up. Its edge can have come before there was a count, or before GPIOTE watched.
            if (pin.read() == 0) return error.PadLow;
            return timer.captured(release_channel);
        }

        fn finish(pin: gpio.Pin) void {
            options.ppi.disable();
            options.ppi.set_fork(null);
            // An error can come while the pad is still driven high, or held high by the pull-up.
            pin.set_direction(.in);
            options.gpiote.disable();
            pin.set_pull(.disabled);
            timer.stop();
            timer.shutdown();
            pin.put(0);
            if (pin.read() == 0) pin.set_direction(.out);
        }

        /// The running timer, with an error if it does not count.
        const Clock = struct {
            last: u32,
            /// What the edge register holds until there is an edge.
            no_edge: u32,

            /// Call before the PPI channel is on.
            fn init() error{Timeout}!Clock {
                var clock: Clock = .{ .last = timer.capture(now_channel), .no_edge = timer.captured(edge_channel) };
                // The timer counts once a capture differs from the one before.
                try clock.read();
                // An edge comes after the charge, so its count is another one: the timer would
                // have to run for 268 s to come back to this.
                clock.no_edge = timer.capture(edge_channel);
                return clock;
            }

            /// The count at the edge, once there was one.
            fn edge(clock: Clock) ?u32 {
                const count = timer.captured(edge_channel);
                return if (count != clock.no_edge) count else null;
            }

            /// Whether there is an edge once one that has already happened had time to arrive.
            fn edge_follows(clock: *Clock) error{Timeout}!bool {
                // Not the count before: an interrupt can have come between it and the edge.
                try clock.read();
                const from = clock.last;
                while (clock.edge() == null) {
                    if (clock.last -% from > edge_latency_ticks) return false;
                    try clock.read();
                }
                return true;
            }

            fn read(clock: *Clock) error{Timeout}!void {
                for (0..max_equal_reads) |_| {
                    const now = timer.capture(now_channel);
                    if (now != clock.last) {
                        clock.last = now;
                        return;
                    }
                    // The edge stops the timer.
                    if (clock.edge() != null) return;
                }
                return error.Timeout;
            }
        };
    };
}
