//! WS2812-style addressable LEDs through one nRF52840 PWM sequence, one PWM period for each bit.
//! Design: docs/design/nrf52840-pwm-audio-touch.md.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const gpio = @import("gpio.zig");
const pwm = @import("pwm.zig");

const Color = microzig.drivers.led.Color;
const ClockDevice = microzig.drivers.base.ClockDevice;
const Duration = microzig.drivers.time.Duration;

/// More than any of these parts needs to latch: the V5 asks for more than 280 µs.
const latch_us = 300;
const ticks_per_us = 16;
const bits_per_led = 24;

/// No bit timing suits every part sold as a WS2812, so the caller names it.
pub const Part = enum {
    ws2812b,
    ws2812b_v5,
    sk6812,

    /// Falling-edge polarity, so a compare value is the high time, in ticks of 62.5 ns. Each part's
    /// timing keeps the largest distance from its limits that whole ticks allow.
    pub fn timing(part: Part) struct { countertop: u15, zero: u16, one: u16 } {
        return switch (part) {
            .ws2812b => .{ .countertop = 20, .zero = 0x8000 | 6, .one = 0x8000 | 13 },
            .ws2812b_v5, .sk6812 => .{ .countertop = 20, .zero = 0x8000 | 5, .one = 0x8000 | 10 },
        };
    }
};

pub const Options = struct {
    /// The PWM instance the chain owns from `init` to `deinit`.
    instance: pwm.Pwm,
    part: Part,
    max_leds: usize = 1,
};

/// A chain of LEDs on one pin. The driver holds the EasyDMA buffer, so an initialized value must
/// stay where it is, in data RAM.
pub fn Ws2812(comptime options: Options) type {
    const timing = options.part.timing();
    // Low for the whole period.
    const latch_word = 0x8000;
    const latch_words = std.math.divCeil(comptime_int, latch_us * ticks_per_us, timing.countertop) catch unreachable;
    const max_words = options.max_leds * bits_per_led + latch_words;
    if (max_words > std.math.maxInt(u15))
        @compileError("the LEDs need more PWM words than one sequence holds");
    // Twice the longest sequence, and 1 ms.
    const longest_wait: Duration = .from_us(2 * max_words * timing.countertop / ticks_per_us + 1000);

    return struct {
        const Self = @This();
        const instance = options.instance;

        words: [max_words]u16 align(4),
        clock: ClockDevice,
        /// EasyDMA owns `words`.
        sending: bool,

        /// Take the PWM instance and the pin, which idles low.
        pub fn init(chain: *Self, pin: gpio.Pin, clock: ClockDevice) error{ Busy, InvalidConfig, InvalidSequence, Disabled, NotInRam }!void {
            chain.* = .{ .words = @splat(latch_word), .clock = clock, .sending = false };
            try instance.init(.{
                .outputs = .{ .{ .pin = pin }, null, null, null },
                .countertop = timing.countertop,
                .shortcuts = .{ .SEQEND0_STOP = .Enabled },
            });
            errdefer instance.deinit();
            try instance.set_sequence(.seq0, .{ .words = &chain.words });
        }

        /// Wait until the chain has latched, then release the instance. The pin stays a low output.
        pub fn deinit(chain: *Self) error{Timeout}!void {
            try chain.flush();
            instance.deinit();
        }

        /// Show `colors` on the first LEDs of the chain. Wait for the write before, start this one
        /// and return. HFXO must run, and keep running until `flush` returns.
        pub fn write(chain: *Self, colors: []const Color) error{ TooManyLeds, ClockNotRunning, Timeout, Disabled, InvalidSequence, NotInRam, MissingSequence }!void {
            if (colors.len > options.max_leds) return error.TooManyLeds;
            try chain.flush();
            if (!clocks.hfxo.is_running()) return error.ClockNotRunning;

            const words = chain.words[0 .. colors.len * bits_per_led + latch_words];
            for (colors, 0..) |color, i| encode(color, words[i * bits_per_led ..][0..bits_per_led]);
            @memset(words[colors.len * bits_per_led ..], latch_word);

            try instance.set_sequence(.seq0, .{ .words = words });
            try instance.start(.seq0);
            chain.sending = true;
        }

        /// Wait until the last `write` has been sent and latched.
        pub fn flush(chain: *Self) error{Timeout}!void {
            if (!chain.sending) return;
            try instance.wait_stopped(chain.clock, longest_wait);
            chain.sending = false;
        }

        /// Green, red, blue, the most significant bit first.
        fn encode(color: Color, words: *[bits_per_led]u16) void {
            const bits = @as(u24, color.g) << 16 | @as(u24, color.r) << 8 | color.b;
            for (words, 0..) |*word, i|
                word.* = if (bits << @intCast(i) & 1 << 23 != 0) timing.one else timing.zero;
        }
    };
}
