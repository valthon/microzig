//! UART on a SERCOM. The DMAC sends out of a ring, and one interrupt per byte receives into another.
//! See docs/design/samd21-sercom.md. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const dmac = @import("dmac.zig");
const power_holds = @import("power_holds.zig");
const rates = @import("sercom_rates.zig");
const sercom = @import("sercom.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;

pub const Config = struct {
    sercom: u3,
    tx: Pin,
    /// The same pin as `tx` loops the output back through its pad (DS 26.6.3.6).
    rx: Pin,
    /// Up to a sixteenth of the clock. The settings are within 1 % of this, or do not compile.
    /// Receiving while sending can lose bytes near 1 Mbaud with a 48 MHz CPU; `take_errors` reports them.
    /// The self-test covers 500 kbaud.
    baud: u32 = 115_200,
    /// 5 to 8.
    data_bits: u4 = 8,
    parity: enum { none, even, odd } = .none,
    stop_bits: enum { one, two } = .one,
    /// A clock other than the CPU's, for one that is more exact.
    reference: ?Reference = null,
    /// In bytes, powers of two.
    transmit_size: usize = 256,
    receive_size: usize = 256,
};

/// A generator that the image has configured, at 1 MHz or more.
pub const Reference = struct { generator: clocks.Generator, hz: u32 };

pub const Error = error{
    NotConnected,
    Timeout,
    /// Bytes were lost on the way out. Until `take_errors`.
    DmaFailed,
};

pub const Errors = struct {
    /// Bytes came faster than the handler or the reader took them.
    overrun: bool = false,
    /// A byte without its stop bit. It is dropped, as one with a parity error is.
    frame: bool = false,
    parity: bool = false,
    transmit_failed: bool = false,
};

/// Each configuration is one driver, and its state is in the type. `write`, `flush` and `log` belong to
/// one context at a time, `read` to one.
pub fn Port(comptime config: Config) type {
    return struct {
        const Block = sercom.Block(config.sercom);
        const regs = &Block.regs.USART_INT;
        const clock: rates.Clock = if (config.reference) |reference| slow: {
            // The waits for the block count register reads.
            if (reference.hz < 1_000_000) @compileError("the reference of a UART has to run at 1 MHz or more");
            break :slow .{ .nominal_hz = reference.hz, .max_hz = reference.hz };
        } else .{ .nominal_hz = clocks.main_hz, .max_hz = clocks.max_hz };
        const setting = (rates.uart_baud(clock, config.baud) catch |err| @compileError(switch (err) {
            error.TooFast => "this baud rate is above a sixteenth of the clock",
            error.TooSlow => "this baud rate is too slow for the clock",
            error.Inexact => "the clock has no setting within 1 % of this baud rate",
        })).setting;
        const line = "SERCOM" ++ std.fmt.comptimePrint("{d}", .{config.sercom});

        const timing: Timing = .{
            .baud = config.baud,
            .bits = 1 + @as(u8, config.data_bits) + @intFromBool(config.parity != .none) + switch (config.stop_bits) {
                .one => 1,
                .two => 2,
            },
        };
        /// Of a call with a `null` time-out.
        pub const default_write_timeout_us = timing.timeout_us(config.transmit_size);
        pub const default_flush_timeout_us = timing.timeout_us(config.transmit_size + 2);
        pub const default_read_timeout_us = 1_000_000;

        const user: sercom.User = .{ .detach = &detach };
        var engine: Engine(Registers, config.transmit_size, config.receive_size) = .{ .io = .{} };
        /// Valid while the port is on.
        var channel: dmac.Channel = undefined;

        /// Holds the SERCOM until `deinit`, since bytes can arrive at any time. `Busy` if another driver
        /// holds it.
        pub fn init() (clocks.Error || error{ Busy, NoChannel })!void {
            if (comptime !handler_installed())
                @compileError("a UART needs `." ++ line ++ " = .{ .c = Port.interrupt }` in microzig_options.interrupts");
            if (engine.phase != .off) @panic("the UART is already initialized");
            try Block.connect(if (config.reference) |reference| reference.generator else .GCLK0);
            channel = try dmac.claim();
            errdefer channel.release();
            try engine.start_up();
            microzig.interrupt.enable(@field(microzig.cpu.Interrupt, line));
        }

        /// Drops what has not been sent or read. `flush` first to send it.
        pub fn deinit() void {
            if (engine.phase == .off) return;
            engine.shut_down();
            // A channel that does not stop can't be used again, so nobody gets it.
            if (channel.stop()) |_| channel.release() else |_| {}
        }

        /// Copies as many bytes as fit and returns their number. Waits only if none fit.
        pub fn write(bytes: []const u8, timeout_us: ?u32) Error!usize {
            return engine.write(bytes, timeout_us orelse default_write_timeout_us);
        }

        /// Waits until the last byte has left the pin. Works with interrupts masked, as `write` does.
        pub fn flush(timeout_us: ?u32) Error!void {
            try engine.flush(timeout_us orelse default_flush_timeout_us);
        }

        /// Returns the bytes that are there. Waits only for the first one.
        pub fn read(buffer: []u8, timeout_us: ?u32) Error!usize {
            return engine.read(buffer, timeout_us orelse default_read_timeout_us);
        }

        /// What went wrong since the last call.
        pub fn take_errors() Errors {
            return engine.take_errors();
        }

        /// A `logFn` for `microzig.std_options`. Never waits: it drops what does not fit in the ring.
        pub fn log(
            comptime level: std.log.Level,
            comptime scope: @TypeOf(.EnumLiteral),
            comptime format: []const u8,
            args: anytype,
        ) void {
            const prefix = comptime level.asText() ++ if (scope == .default) ": " else " (" ++ @tagName(scope) ++ "): ";
            var writer: std.Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } };
            writer.print(prefix ++ format ++ "\r\n", args) catch {};
        }

        fn drain(_: *std.Io.Writer, chunks: []const []const u8, repeats: usize) std.Io.Writer.Error!usize {
            var total: usize = 0;
            for (chunks[0 .. chunks.len - 1]) |chunk| {
                engine.offer(chunk);
                total += chunk.len;
            }
            const last = chunks[chunks.len - 1];
            for (0..repeats) |_| engine.offer(last);
            return total + repeats * last.len;
        }

        pub fn interrupt() callconv(.c) void {
            engine.interrupt();
        }

        fn handler_installed() bool {
            const handler = @field(microzig.options.interrupts, line) orelse return false;
            return handler.c == &interrupt;
        }

        /// The other side sees an idle line.
        fn detach() void {
            config.tx.put(1);
            config.tx.set_direction(.out);
            config.tx.set_function(null);
            if (Registers.loops_back) return;
            config.rx.set_direction(.in);
            config.rx.set_function(null);
        }

        fn on_part_end(_: ?*anyopaque, result: dmac.Result) void {
            engine.end_part(result);
        }

        const Registers = struct {
            const loops_back = std.meta.eql(config.tx, config.rx);
            const tx_pad = pad_of(config.tx);
            const rx_pad = pad_of(config.rx);

            fn pad_of(comptime pin: Pin) u2 {
                return sercom.find_pad(pin, config.sercom) orelse @compileError(
                    std.fmt.comptimePrint("P{c}{d:0>2} is not a pin of SERCOM{d} (DS Table 7-1)", .{
                        std.ascii.toUpper(@tagName(pin.port)[0]), pin.number, config.sercom,
                    }),
                );
            }

            fn enter_critical_section(_: Registers) microzig.interrupt.CriticalSection {
                return microzig.interrupt.enter_critical_section();
            }

            fn prevent_standby(_: Registers) void {
                power_holds.hold(.uart);
            }

            fn allow_standby(_: Registers) void {
                power_holds.release(.uart);
            }

            fn acquire(_: Registers) error{Busy}!void {
                // The block is never released with its settings, so they are never in place here.
                _ = try Block.acquire(&user);
            }

            fn leave(_: Registers) void {
                Block.leave(&user);
            }

            fn configure(_: Registers) error{Timeout}!void {
                try Block.reset();
                var control: @TypeOf(regs.CTRLA.read()) = .{
                    .SWRST = 0,
                    .ENABLE = 0,
                    .MODE = .USART_INT_CLK,
                    .RUNSTDBY = 0,
                    // An overflow shows at once, and not after the bytes before it were read.
                    .IBON = 1,
                    .SAMPR = switch (setting) {
                        .arithmetic => .@"16X_ARITHMETIC",
                        .fractional => .@"16X_FRACTIONAL",
                    },
                    .TXPO = switch (tx_pad) {
                        0 => .PAD0,
                        2 => .PAD1,
                        else => @compileError("a UART can only send on PAD0 and PAD2 (DS 26.8.1)"),
                    },
                    .RXPO = @fromBackingInt(rx_pad),
                    .SAMPA = .ADJ0,
                    .FORM = if (config.parity == .none) .USART_FRAME_NO_PARITY else .USART_FRAME_WITH_PARITY,
                    .CMODE = .ASYNC,
                    .CPOL = .IDLE_LOW,
                    .DORD = .LSB,
                };
                regs.CTRLA.write(control);
                regs.CTRLB.write_raw(frame | transmitter_enable);
                regs.BAUD.write_raw(switch (setting) {
                    .arithmetic => |value| value,
                    .fractional => |value| @bitCast(value),
                });
                try Block.synchronize();
                control.ENABLE = 1;
                regs.CTRLA.write(control);
                try Block.synchronize();
                Block.attach(config.tx, tx_pad);
                if (!loops_back) Block.attach(config.rx, rx_pad);
                // Not before the pin shows an idle line, or the first byte could be a wrong one.
                regs.CTRLB.write_raw(frame | transmitter_enable | receiver_enable);
                try Block.synchronize();
            }

            /// `CTRLB`, DS 26.8.2.
            const frame: u32 = switch (config.data_bits) {
                8 => 0,
                5, 6, 7 => |bits| bits,
                else => @compileError("a UART has 5 to 8 data bits"),
            } | @as(u32, @intFromBool(config.stop_bits == .two)) << 6 | @as(u32, @intFromBool(config.parity == .odd)) << 13;

            fn timeout(_: Registers, us: u32) time.Timeout {
                return .init(us);
            }

            fn enable_interrupt(_: Registers) void {
                regs.INTENSET.write_raw(receive_complete);
            }

            fn disable_interrupt(_: Registers) void {
                regs.INTENCLR.write_raw(receive_complete);
            }

            fn received(_: Registers) bool {
                return regs.INTFLAG.raw & receive_complete != 0;
            }

            fn transmitted(_: Registers) bool {
                return regs.INTFLAG.raw & transmit_complete != 0;
            }

            fn status(_: Registers) Status {
                return @bitCast(regs.STATUS.raw);
            }

            fn clear_errors(_: Registers, found: Status) void {
                regs.STATUS.write_raw(@as(u16, @bitCast(found)) & status_errors);
                regs.INTFLAG.write_raw(error_flag);
            }

            fn receive(_: Registers) u8 {
                return @truncate(regs.DATA.raw);
            }

            fn start_transmit(_: Registers, bytes: []const u8) error{Timeout}!void {
                channel.start(.{
                    .source = .{ .increment = @intFromPtr(bytes.ptr) },
                    .destination = .{ .fixed = @intFromPtr(&regs.DATA) },
                    .beat = .byte,
                    .count = bytes.len,
                    .trigger = .sercom_transmit(config.sercom),
                    .on_done = .init(&on_part_end, null),
                }) catch |err| switch (err) {
                    error.Timeout => |e| return e,
                    error.InvalidLength => unreachable,
                };
            }

            fn poll_transmit(_: Registers) void {
                _ = channel.poll();
            }

            fn stop_transmit(_: Registers) error{Timeout}!void {
                try channel.stop();
            }
        };
    };
}

// DS 26.8.2, 26.8.7 and 26.8.8.
const transmitter_enable = 1 << 16;
const receiver_enable = 1 << 17;
const transmit_complete = 1 << 1;
const receive_complete = 1 << 2;
const error_flag = 1 << 7;
const status_errors = 0b0011_0111;

/// STATUS, DS 26.8.8. The first two are those of the byte that is read next.
pub const Status = packed struct(u16) {
    parity: bool = false,
    frame: bool = false,
    overflow: bool = false,
    reserved: u13 = 0,
};

const Timing = struct {
    baud: u32,
    /// Of one character.
    bits: u8,

    /// Twice the time on the wire, and enough for a preemption by a row erase of the flash (DS Table
    /// 37-45).
    fn timeout_us(timing: Timing, count: usize) u32 {
        const twice_bits = 2 * @as(u64, count) * timing.bits;
        return std.math.lossyCast(u32, 10_000 + (std.math.divCeil(u64, twice_bits * 1_000_000, timing.baud) catch unreachable));
    }
};

/// One side writes `head` and the other one `tail`. Both count bytes and wrap at the end of their type.
fn Ring(comptime size: usize) type {
    // The DMAC moves up to 65535 bytes at once.
    if (!std.math.isPowerOfTwo(size) or size > 32768)
        @compileError("the size of a ring is a power of two, up to 32768");
    return struct {
        const Self = @This();

        bytes: [size]u8 = undefined,
        head: std.atomic.Value(usize) = .init(0),
        tail: std.atomic.Value(usize) = .init(0),

        fn used(ring: *const Self) usize {
            return ring.head.load(.acquire) -% ring.tail.load(.acquire);
        }

        /// The number of bytes that fit.
        fn put(ring: *Self, bytes: []const u8) usize {
            const head = ring.head.raw;
            const count = @min(bytes.len, size - ring.used());
            for (bytes[0..count], 0..) |byte, i| ring.bytes[(head +% i) % size] = byte;
            // The other side may read them from here on.
            ring.head.store(head +% count, .release);
            return count;
        }

        fn take(ring: *Self, buffer: []u8) usize {
            const tail = ring.tail.raw;
            const count = @min(buffer.len, ring.used());
            for (buffer[0..count], 0..) |*byte, i| byte.* = ring.bytes[(tail +% i) % size];
            ring.free(count);
            return count;
        }

        fn free(ring: *Self, count: usize) void {
            ring.tail.store(ring.tail.raw +% count, .release);
        }

        /// The bytes up to the end of the ring or of its memory.
        fn contiguous(ring: *const Self) []const u8 {
            const start = ring.tail.raw % size;
            return ring.bytes[start..][0..@min(ring.used(), size - start)];
        }

        fn drop(ring: *Self) void {
            ring.tail.store(ring.head.load(.acquire), .release);
        }
    };
}

/// A handler that finds a byte after every read must not hold the CPU.
const bytes_per_interrupt = 4;

/// The rings and their two ends. `Io` accesses the SERCOM, the DMA channel and the time, so that host
/// tests can run it on a model.
pub fn Engine(comptime Io: type, comptime transmit_size: usize, comptime receive_size: usize) type {
    return struct {
        const Self = @This();

        io: Io,
        phase: enum { off, on } = .off,
        outgoing: Ring(transmit_size) = .{},
        incoming: Ring(receive_size) = .{},
        /// Bytes at the tail of `outgoing` that the DMAC reads. 0 if it does not run.
        sending: usize = 0,
        /// The block has sent something, so `TXC` tells when it has finished.
        used: bool = false,
        /// Separate bytes in memory, so that two handlers can each set their own.
        errors: Errors = .{},

        pub fn start_up(self: *Self) error{ Busy, Timeout }!void {
            try self.io.acquire();
            // Bytes can arrive at any time.
            self.io.prevent_standby();
            self.io.configure() catch |err| {
                self.io.leave();
                self.io.allow_standby();
                return err;
            };
            self.phase = .on;
            self.io.enable_interrupt();
        }

        pub fn shut_down(self: *Self) void {
            // A handler or a `log` between these steps would find half of them done.
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.io.disable_interrupt();
            // The reset in `leave` ends the requests of a channel that does not stop.
            self.io.stop_transmit() catch {};
            self.io.leave();
            self.outgoing.drop();
            self.incoming.drop();
            self.sending = 0;
            self.used = false;
            self.errors = .{};
            self.phase = .off;
            self.io.allow_standby();
        }

        pub fn write(self: *Self, bytes: []const u8, timeout_us: u32) Error!usize {
            if (self.phase == .off) return error.NotConnected;
            if (self.errors.transmit_failed) return error.DmaFailed;
            if (bytes.len == 0) return 0;
            var timeout = self.io.timeout(timeout_us);
            var expired = false;
            while (true) {
                const count = self.send(bytes);
                if (self.transmit_failed()) return error.DmaFailed;
                if (count > 0) return count;
                if (expired) return error.Timeout;
                expired = timeout.expired();
                self.io.poll_transmit();
            }
        }

        pub fn offer(self: *Self, bytes: []const u8) void {
            if (self.phase == .off) return;
            _ = self.send(bytes);
        }

        pub fn flush(self: *Self, timeout_us: u32) Error!void {
            if (self.phase == .off) return error.NotConnected;
            var timeout = self.io.timeout(timeout_us);
            var expired = false;
            while (true) {
                self.io.poll_transmit();
                if (self.transmit_failed()) return error.DmaFailed;
                // Each write of the DMAC clears `TXC`, so after its last one an old flag is gone.
                if (self.outgoing.used() == 0 and (!self.used or self.io.transmitted())) return;
                if (expired) return error.Timeout;
                expired = timeout.expired();
            }
        }

        pub fn read(self: *Self, buffer: []u8, timeout_us: u32) Error!usize {
            if (self.phase == .off) return error.NotConnected;
            if (buffer.len == 0) return 0;
            var timeout = self.io.timeout(timeout_us);
            var expired = false;
            while (true) {
                const count = self.incoming.take(buffer);
                if (count > 0) return count;
                if (expired) return error.Timeout;
                expired = timeout.expired();
            }
        }

        pub fn take_errors(self: *Self) Errors {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            defer self.errors = .{};
            return self.errors;
        }

        fn transmit_failed(self: *Self) bool {
            return @as(*const volatile bool, &self.errors.transmit_failed).*;
        }

        /// The number of bytes that fit.
        fn send(self: *Self, bytes: []const u8) usize {
            const count = self.outgoing.put(bytes);
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            // The end of the running part starts the next one, also if it is latched now.
            if (self.sending == 0) self.start_part();
            return count;
        }

        /// Called in a critical section, while the channel is idle.
        fn start_part(self: *Self) void {
            const part = self.outgoing.contiguous();
            self.sending = part.len;
            if (part.len == 0) return;
            self.io.start_transmit(part) catch {
                // Makes the channel usable again, if anything does.
                self.io.stop_transmit() catch {};
                self.fail();
            };
        }

        /// Called in the critical section that took the result of the channel.
        pub fn end_part(self: *Self, result: dmac.Result) void {
            if (result != .done) return self.fail();
            self.outgoing.free(self.sending);
            self.used = true;
            self.start_part();
        }

        fn fail(self: *Self) void {
            self.outgoing.drop();
            self.sending = 0;
            self.errors.transmit_failed = true;
        }

        pub fn interrupt(self: *Self) void {
            if (self.phase == .off) return;
            for (0..bytes_per_interrupt) |_| {
                if (!self.io.received()) return;
                // These bits are for the byte that is read next, so they come first (DS 26.8.8).
                const status = self.io.status();
                self.io.clear_errors(status);
                const byte = self.io.receive();
                // Some byte after those in the buffer was lost.
                if (status.overflow) self.errors.overrun = true;
                if (status.frame) self.errors.frame = true;
                if (status.parity) self.errors.parity = true;
                if (status.frame or status.parity) continue;
                if (self.incoming.put(&.{byte}) == 0) self.errors.overrun = true;
            }
        }
    };
}

const testing = std.testing;

test "time-outs are twice the time on the wire, plus the margin" {
    try testing.expectEqual(10_000 + 44_445, (Timing{ .baud = 115_200, .bits = 10 }).timeout_us(256));
    try testing.expectEqual(10_000 + 24, (Timing{ .baud = 1_000_000, .bits = 12 }).timeout_us(1));
    try testing.expectEqual(std.math.maxInt(u32), (Timing{ .baud = 50, .bits = 12 }).timeout_us(1 << 20));
}

test "a ring keeps the order over the ends of its memory and of its counters" {
    var ring: Ring(8) = .{};
    // Close to the end of the counters, so they wrap in the middle.
    ring.head = .init(std.math.maxInt(usize) - 20);
    ring.tail = .init(std.math.maxInt(usize) - 20);
    var written: u8 = 0;
    var read: u8 = 0;
    for (0..200) |i| {
        var chunk: [9]u8 = undefined;
        for (&chunk, written..) |*byte, value| byte.* = @truncate(value);
        const fits = 8 - ring.used();
        const count = ring.put(chunk[0 .. i % 10]);
        try testing.expectEqual(@min(i % 10, fits), count);
        written +%= @intCast(count);
        const part = ring.contiguous();
        for (part, read..) |byte, value| try testing.expectEqual(@as(u8, @truncate(value)), byte);
        try testing.expect(part.len > 0 or ring.used() == 0);
        const taken = ring.take(chunk[0 .. i % 7]);
        for (chunk[0..taken]) |byte| {
            try testing.expectEqual(read, byte);
            read +%= 1;
        }
    }
    _ = ring.put("abc");
    ring.drop();
    try testing.expectEqual(0, ring.used());
}
