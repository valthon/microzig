//! WS2812 LEDs (NeoPixels) on an SPI data output. The DMAC sends a frame while the CPU goes on.
//! See docs/design/samd21-sercom.md. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const dmac = @import("dmac.zig");
const rates = @import("sercom_rates.zig");
const sercom = @import("sercom.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;

pub const Color = microzig.drivers.led.ws2812.Color;

pub const Config = struct {
    sercom: u3,
    /// On PAD0, PAD2 or PAD3 of the SERCOM. Low while no frame is sent.
    data: Pin,
    led_count: usize,
};

pub const Error = error{
    /// Another driver holds the SERCOM.
    Busy,
    DmaFailed,
    Timeout,
    TooManyLeds,
};

/// Each configuration is one chain, and its state is in the type. Between frames other drivers can use
/// the SERCOM. All functions belong to one context at a time.
pub fn Ws2812(comptime config: Config) type {
    return struct {
        const Block = sercom.Block(config.sercom);
        const regs = &Block.regs.SPIM;
        const step = blk: {
            const exact = rates.spi_step(.{ .nominal_hz = clocks.main_hz, .max_hz = clocks.max_hz }, bit_hz) catch unreachable;
            if (exact.nominal_hz != bit_hz) @compileError("the times of WS2812 LEDs need a 48 MHz clock");
            break :blk exact;
        };

        const user: sercom.User = .{ .detach = &detach, .advance = &advance };
        var engine: Engine(Registers, config.led_count) = .{ .io = .{} };
        /// Valid in every phase but `off`.
        var channel: dmac.Channel = undefined;

        /// `Busy` if another driver holds the SERCOM. Sends nothing, so the LEDs keep their colors.
        pub fn init() (clocks.Error || error{ Busy, NoChannel })!void {
            if (engine.phase != .off) @panic("the NeoPixels are already initialized");
            try Block.connect(.GCLK0);
            channel = try dmac.claim();
            errdefer channel.release();
            try engine.start_up();
            config.data.set_input_enable(true);
        }

        /// Waits for the end of a frame.
        pub fn deinit() void {
            if (engine.phase == .off) return;
            engine.shut_down();
            // A channel that does not stop can't be used again, so nobody gets it.
            if (channel.stop()) |_| channel.release() else |_| {}
        }

        /// Starts a frame and returns, after a wait for the end of the one before and the 300 us between
        /// two. LEDs beyond the slice keep their colors, which are black after `init`. An error can also be
        /// that of the frame before; this one has not started then.
        pub fn write(colors: []const Color) Error!void {
            try engine.write(colors);
        }

        /// Waits until all LEDs have their colors. They show them 300 us later.
        pub fn flush() error{ DmaFailed, Timeout }!void {
            try engine.flush();
        }

        fn detach() void {
            config.data.put(0);
            config.data.set_direction(.out);
            config.data.set_function(null);
        }

        fn advance() void {
            _ = channel.poll();
        }

        fn on_frame_end(_: ?*anyopaque, result: dmac.Result) void {
            engine.end(result);
        }

        const Registers = struct {
            const pad = sercom.find_pad(config.data, config.sercom) orelse
                @compileError(std.fmt.comptimePrint("P{c}{d:0>2} is not a pin of SERCOM{d} (DS Table 7-1)", .{
                    std.ascii.toUpper(@tagName(config.data.port)[0]), config.data.number, config.sercom,
                }));

            fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
                return microzig.interrupt.enter_critical_section();
            }

            fn enter(_: Registers) error{Busy}!void {
                try Block.enter(&user);
            }

            fn acquire(_: Registers) error{Busy}!sercom.Acquired {
                return Block.acquire(&user);
            }

            fn release(_: Registers) void {
                Block.release(&user);
            }

            fn leave(_: Registers) void {
                Block.leave(&user);
            }

            fn control(enabled: u1) @TypeOf(regs.CTRLA.read()) {
                return .{
                    .SWRST = 0,
                    .ENABLE = enabled,
                    .MODE = .SPI_MASTER,
                    .RUNSTDBY = 0,
                    .IBON = 0,
                    // SCK is on a pad that no pin is connected to.
                    .DOPO = @fromBackingInt(comptime output_pinout(pad) orelse
                        @compileError("this pad can't be the data output of an SPI (DS 27.8.1)")),
                    // The receiver only times the first byte (DS 27.6.3.4).
                    .DIPO = @fromBackingInt(pad),
                    .FORM = .SPI_FRAME,
                    .CPHA = @fromBackingInt(0),
                    .CPOL = @fromBackingInt(0),
                    .DORD = .MSB,
                };
            }

            /// Leaves the block disabled.
            fn configure(_: Registers) error{Timeout}!void {
                try Block.reset();
                regs.CTRLA.write(control(0));
                regs.BAUD.write(.{ .BAUD = step.baud });
                try Block.synchronize();
            }

            fn enable(_: Registers) error{Timeout}!void {
                regs.CTRLB.write_raw(receiver_enable);
                regs.CTRLA.write(control(1));
                try Block.synchronize();
            }

            fn disable(_: Registers) error{Timeout}!void {
                // Empties the receiver too (DS 27.8.2), so that the next `RXC` is that of a new frame.
                regs.CTRLB.write_raw(0);
                try Block.synchronize();
                regs.CTRLA.write(control(0));
                try Block.synchronize();
            }

            fn received(_: Registers) bool {
                return regs.INTFLAG.read().RXC != 0;
            }

            fn attach(_: Registers) void {
                Block.attach(config.data, pad);
            }

            fn detach(_: Registers) void {
                user.detach();
            }

            fn start(_: Registers, frame: []const u8) error{Timeout}!void {
                channel.start(.{
                    .source = .{ .increment = @intFromPtr(frame.ptr) },
                    .destination = .{ .fixed = @intFromPtr(&regs.DATA) },
                    .beat = .byte,
                    .count = frame.len,
                    .trigger = .sercom_transmit(config.sercom),
                    // A gap in the stream would change a bit.
                    .priority = .level3,
                    .on_done = .init(&on_frame_end, null),
                }) catch |err| switch (err) {
                    error.Timeout => |e| return e,
                    error.InvalidLength => unreachable,
                };
            }

            fn poll(_: Registers) void {
                advance();
            }

            fn stop(_: Registers) error{Timeout}!void {
                try channel.stop();
            }

            fn now(_: Registers) u64 {
                return time.get_ticks();
            }

            fn timeout_since(_: Registers, begin: u64, us: u32) time.Timeout {
                return .since(begin, us);
            }
        };
    };
}

// DS 27.8.2.
const receiver_enable = 1 << 17;

/// `CTRLA.DOPO`, DS 27.8.1.
fn output_pinout(pad: u2) ?u2 {
    return switch (pad) {
        0 => 0,
        1 => null,
        2 => 1,
        3 => 2,
    };
}

/// Four SPI bits for each bit of a color.
const bit_hz = 3_000_000;
/// Black, for a pair of bits.
const two_zeros = 0b1000_1000;
/// Bytes of low level before the colors. The pin is attached during them.
pub const leading = 4;
/// The DMA ends when the last byte is written, one byte before it is sent.
pub const trailing = 2;
/// Bytes for the 24 bits of a color.
const color_size = 12;

/// The longest that any version of the LEDs needs (WS2812B-V5 data sheet, "Data transfer time").
const latch_us = 300;
/// Several times the 2.7 us of a byte.
const first_byte_us = 20;

pub fn frame_length(led_count: usize) usize {
    return leading + led_count * color_size + trailing;
}

/// Twice the time on the wire, and enough for a preemption by a row erase of the flash (DS Table
/// 37-45).
pub fn frame_timeout_us(led_count: usize) u32 {
    return @intCast(10_000 + 2 * 8 * frame_length(led_count) / (bit_hz / 1_000_000));
}

/// Green, red, blue, and the most significant bit first (WS2812B data sheet).
fn encode(color: Color) [color_size]u8 {
    const patterns = [4]u8{ two_zeros, 0b1000_1100, 0b1100_1000, 0b1100_1100 };
    const bits = @as(u24, color.g) << 16 | @as(u24, color.r) << 8 | color.b;
    var encoded: [color_size]u8 = undefined;
    for (&encoded, 0..) |*byte, i| byte.* = patterns[@as(u2, @truncate(bits >> @intCast(22 - 2 * i)))];
    return encoded;
}

/// The state machine of a chain. `Io` accesses the SERCOM, the pin, the DMA channel and the time, so
/// that host tests can run it on a model.
pub fn Engine(comptime Io: type, comptime led_count: usize) type {
    if (led_count == 0) @compileError("a chain needs at least one LED");
    if (frame_length(led_count) > std.math.maxInt(u16)) @compileError("this chain is too long for one DMA block");
    return struct {
        const Self = @This();

        io: Io,
        phase: enum { off, idle, sending } = .off,
        /// The frame before did not end well, and nobody knows yet.
        failed: bool = false,
        /// The time when the pin went low after the last frame.
        idle_since: u64 = 0,
        /// The DMAC reads it while `sending`.
        frame: [frame_length(led_count)]u8 = undefined,

        pub fn start_up(self: *Self) error{Busy}!void {
            try self.io.enter();
            @memset(&self.frame, 0);
            @memset(self.frame[leading..][0 .. led_count * color_size], two_zeros);
            self.idle_since = self.io.now();
            self.phase = .idle;
        }

        pub fn shut_down(self: *Self) void {
            // An error of the last frame has no one left to go to, also not after the next `start_up`.
            _ = self.wait_for_idle() catch {};
            self.io.leave();
            self.phase = .off;
        }

        pub fn write(self: *Self, colors: []const Color) Error!void {
            if (self.phase == .off) @panic("wrote to NeoPixels that are off");
            if (colors.len > led_count) return error.TooManyLeds;
            const idle_since = try self.wait_for_idle();
            for (colors, 0..) |color, i| self.frame[leading + i * color_size ..][0..color_size].* = encode(color);
            var latch = self.io.timeout_since(idle_since, latch_us);
            while (!latch.expired()) {}

            // The stream does not wait for the pin. An ISR that finds the claim taken can also count on a
            // running channel that ends it.
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            const acquired = try self.io.acquire();
            self.start(acquired) catch |err| {
                // The reset in `leave` ends the requests of a channel that does not stop.
                self.io.stop() catch {};
                self.io.leave();
                return err;
            };
            self.phase = .sending;
        }

        fn start(self: *Self, acquired: sercom.Acquired) error{ DmaFailed, Timeout }!void {
            if (acquired == .configure) try self.io.configure();
            try self.io.enable();
            var timeout = self.io.timeout_since(self.io.now(), first_byte_us);
            var expired = false;
            self.io.start(&self.frame) catch return error.DmaFailed;
            // The level of the output is not known before the first byte.
            while (!self.look_for_byte()) {
                if (expired) return error.DmaFailed;
                expired = timeout.expired();
            }
            self.io.attach();
        }

        /// The time is read only rarely, because that takes longer than the look.
        fn look_for_byte(self: *Self) bool {
            for (0..32) |_| {
                if (self.io.received()) return true;
            }
            return false;
        }

        pub fn flush(self: *Self) error{ DmaFailed, Timeout }!void {
            if (self.phase == .off) return;
            _ = try self.wait_for_idle();
        }

        /// Returns `idle_since`.
        fn wait_for_idle(self: *Self) error{ DmaFailed, Timeout }!u64 {
            var timeout = self.io.timeout_since(self.io.now(), comptime frame_timeout_us(led_count));
            var expired = false;
            while (true) {
                {
                    const cs = self.io.enter_critical_section();
                    defer cs.leave();
                    // Calls `end` if the channel is done, also when the interrupt can't.
                    self.io.poll();
                    if (self.phase != .sending) {
                        defer self.failed = false;
                        return if (self.failed) error.DmaFailed else self.idle_since;
                    }
                    if (expired) {
                        self.io.stop() catch {};
                        self.io.leave();
                        self.rest();
                        return error.Timeout;
                    }
                }
                expired = timeout.expired();
            }
        }

        /// Called in the critical section that took the result of the channel. After `done` the first
        /// trailing byte is on the wire.
        pub fn end(self: *Self, result: dmac.Result) void {
            self.failed = result != .done;
            if (self.failed) self.io.leave() else {
                self.io.detach();
                if (self.io.disable()) |_| self.io.release() else |_| self.io.leave();
            }
            self.rest();
        }

        fn rest(self: *Self) void {
            self.idle_since = self.io.now();
            self.phase = .idle;
        }
    };
}

const testing = std.testing;

test "encoded words of known colors" {
    // Green first, each nibble is one bit.
    const Case = struct { Color, u96 };
    for ([_]Case{
        .{ .{ .r = 0, .g = 0, .b = 0 }, 0x88888888_88888888_88888888 },
        .{ .{ .r = 0, .g = 0x80, .b = 0 }, 0xc8888888_88888888_88888888 },
        .{ .{ .r = 0xff, .g = 0, .b = 0 }, 0x88888888_cccccccc_88888888 },
        .{ .{ .r = 0, .g = 0, .b = 0x01 }, 0x88888888_88888888_8888888c },
        .{ .{ .r = 0x4b, .g = 0x1e, .b = 0xd2 }, 0x888cccc8_8c88c8cc_cc8c88c8 },
    }) |case| {
        const color, const words = case;
        try testing.expectEqual(words, std.mem.readInt(u96, &encode(color), .big));
    }
}

test "bit times against the limits of both data sheets, over the clock's range" {
    const Limits = struct { min: u32, max: u32 };
    const Sheet = struct { high: [2]Limits, low: [2]Limits };
    // "Data transfer time", in ns, for a 0 and a 1.
    const first: Sheet = .{
        .high = .{ .{ .min = 250, .max = 550 }, .{ .min = 650, .max = 950 } },
        .low = .{ .{ .min = 700, .max = 1000 }, .{ .min = 300, .max = 600 } },
    };
    const v5: Sheet = .{
        .high = .{ .{ .min = 220, .max = 380 }, .{ .min = 580, .max = 1000 } },
        .low = .{ .{ .min = 580, .max = 1000 }, .{ .min = 580, .max = 1000 } },
    };
    const step = try rates.spi_step(.{ .nominal_hz = 48_000_000, .max_hz = 49_000_000 }, bit_hz);
    try testing.expectEqual(bit_hz, step.nominal_hz);
    // DS Table 37-52.
    for ([_]u32{ 45_000_000, 49_000_000 }) |clock_hz| for ([_]Sheet{ first, v5 }, 0..) |sheet, version| for (0..2) |bit| {
        const pattern: u4 = @truncate(encode(.{ .r = 0, .g = 0, .b = @intCast(bit) })[color_size - 1]);
        const high: u32 = @popCount(pattern);
        // One pulse at the start of the bit.
        try testing.expectEqual(@as(u4, 0xf) << @intCast(4 - high), pattern);
        const divider = 2 * (@as(u32, step.baud) + 1) * 1000;
        const high_ns = high * divider / (clock_hz / 1_000_000);
        const low_ns = (4 - high) * divider / (clock_hz / 1_000_000);
        try testing.expect(high_ns >= sheet.high[bit].min and high_ns <= sheet.high[bit].max);
        try testing.expect(low_ns >= sheet.low[bit].min);
        // What the design accepts above the maximum.
        const excess = [2][2]u32{ .{ 67, 111 }, .{ 67, 0 } };
        try testing.expect(low_ns <= sheet.low[bit].max + excess[version][bit]);
    };
}

test "output pinouts" {
    try testing.expectEqual(2, output_pinout(3));
    try testing.expectEqual(1, output_pinout(2));
    try testing.expectEqual(0, output_pinout(0));
    try testing.expectEqual(null, output_pinout(1));
}

test "the longest wait for a frame" {
    // Ten LEDs take 336 us.
    try testing.expectEqual(10_672, frame_timeout_us(10));
}
