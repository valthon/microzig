//! SPI controller on a SERCOM. Blocking; the DMAC moves the data of longer transfers.
//! See docs/design/samd21-sercom.md. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const dmac = @import("dmac.zig");
const rates = @import("sercom_rates.zig");
const sercom = @import("sercom.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;

pub const Config = struct {
    sercom: u3,
    sck: Pin,
    mosi: Pin,
    /// The same pin as `mosi` loops the output back through its pad (DS 27.6.3.4).
    miso: Pin,
    /// The driver takes the fastest step that is not above this, 8 MHz at most.
    rate_hz: u32 = 8_000_000,
    mode: Mode = .mode0,
    bit_order: enum { msb_first, lsb_first } = .msb_first,
    /// Sent while reading.
    fill: u8 = 0,
    /// Transfers of this many bytes and more use the DMAC.
    dma_threshold: usize = dma_threshold,
};

/// Clock polarity in bit 1 and phase in bit 0.
pub const Mode = enum(u2) { mode0, mode1, mode2, mode3 };

pub const Error = error{
    /// Another driver holds the SERCOM, or another caller the bus.
    Busy,
    Timeout,
    Overrun,
    DmaFailed,
};

/// Identifies who selected a device on the bus.
pub const Holder = *const anyopaque;

/// Below this, setting up two channels takes longer than it saves.
pub const dma_threshold = 16;

/// Each configuration is one driver, and its state is in the type. Functions work in any context; an
/// ISR that interrupts a transfer gets `Busy`.
pub fn Bus(comptime config: Config) type {
    return struct {
        const Block = sercom.Block(config.sercom);
        const regs = &Block.regs.SPIM;
        const step = rates.spi_step(.{ .nominal_hz = clocks.main_hz, .max_hz = clocks.max_hz }, config.rate_hz) catch
            @compileError("this SPI rate is too slow for the clock");
        /// The rate at the clock's nominal rate.
        pub const rate_hz = step.nominal_hz;

        const user: sercom.User = .{ .detach = &detach };
        const fill: u8 = config.fill;
        const loops_back = std.meta.eql(config.miso, config.mosi);

        var engine: Engine(Registers) = .{ .io = .{}, .dma_threshold = config.dma_threshold };
        /// Valid in every phase but `off`.
        var receive_channel: dmac.Channel = undefined;
        var transmit_channel: dmac.Channel = undefined;

        /// `Busy` if another driver holds the SERCOM.
        pub fn init() (clocks.Error || error{ Busy, NoChannel })!void {
            if (engine.phase != .off) @panic("the SPI bus is already initialized");
            try Block.connect(.GCLK0);
            receive_channel = try dmac.claim();
            errdefer receive_channel.release();
            transmit_channel = try dmac.claim();
            errdefer transmit_channel.release();
            try engine.start_up();
        }

        /// No transfer may run, and no device may be selected.
        pub fn deinit() void {
            if (engine.phase == .off) return;
            engine.shut_down();
            Block.leave(&user);
            for ([_]dmac.Channel{ receive_channel, transmit_channel }) |channel| {
                // A channel that does not stop can't be used again, so nobody gets it.
                if (channel.stop()) |_| channel.release() else |_| {}
            }
        }

        pub fn write(bytes: []const u8) Error!void {
            try engine.transfer(null, .{ .bytes = bytes.ptr }, null, bytes.len);
        }

        pub fn read(buffer: []u8) Error!void {
            try engine.transfer(null, .{ .fill = &fill }, buffer.ptr, buffer.len);
        }

        /// The buffers have the same length. They can be the same memory.
        pub fn transceive(bytes: []const u8, buffer: []u8) Error!void {
            if (bytes.len != buffer.len) @panic("SPI transceive needs equal lengths");
            try engine.transfer(null, .{ .bytes = bytes.ptr }, buffer.ptr, buffer.len);
        }

        /// Keeps the bus for the transfers of one holder. SCK then has the idle level of this mode, so
        /// that no clock edge follows when the caller selects the device.
        pub fn select(holder: Holder) error{ Busy, Timeout }!void {
            try engine.select(holder);
        }

        pub fn deselect(holder: Holder) void {
            engine.deselect(holder);
        }

        pub fn is_selected(holder: Holder) bool {
            return engine.selected == holder;
        }

        pub fn write_selected(holder: Holder, bytes: []const u8) Error!void {
            try engine.transfer(holder, .{ .bytes = bytes.ptr }, null, bytes.len);
        }

        pub fn read_selected(holder: Holder, buffer: []u8) Error!void {
            try engine.transfer(holder, .{ .fill = &fill }, buffer.ptr, buffer.len);
        }

        pub fn transceive_selected(holder: Holder, bytes: []const u8, buffer: []u8) Error!void {
            if (bytes.len != buffer.len) @panic("SPI transceive needs equal lengths");
            try engine.transfer(holder, .{ .bytes = bytes.ptr }, buffer.ptr, buffer.len);
        }

        /// The pins keep their idle levels, so that a device that stays selected sees no clock edge.
        fn detach() void {
            config.sck.put(@intCast(@backingInt(config.mode) >> 1));
            config.mosi.put(0);
            if (!loops_back) config.miso.set_direction(.in);
            for ([_]Pin{ config.sck, config.mosi }) |pin| pin.set_direction(.out);
            for ([_]Pin{ config.sck, config.mosi, config.miso }) |pin| pin.set_function(null);
        }

        const Registers = struct {
            const mosi_pad = pad_of(config.mosi);
            const miso_pad = pad_of(config.miso);
            const sck_pad = pad_of(config.sck);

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

            fn configure(_: Registers) error{Timeout}!void {
                try Block.reset();
                const mode = @backingInt(config.mode);
                var control: @TypeOf(regs.CTRLA.read()) = .{
                    .SWRST = 0,
                    .ENABLE = 0,
                    .MODE = .SPI_MASTER,
                    .RUNSTDBY = 0,
                    // An overflow shows at once, and not after the bytes before it were read.
                    .IBON = 1,
                    .DOPO = @fromBackingInt(comptime output_pinout(mosi_pad, sck_pad) orelse
                        @compileError("these pads can't be MOSI and SCK of one SPI (DS 27.8.1)")),
                    .DIPO = @fromBackingInt(comptime input_pinout()),
                    .FORM = .SPI_FRAME,
                    .CPHA = @fromBackingInt(@as(u1, @truncate(mode))),
                    .CPOL = @fromBackingInt(@as(u1, @truncate(mode >> 1))),
                    .DORD = switch (config.bit_order) {
                        .msb_first => .MSB,
                        .lsb_first => .LSB,
                    },
                };
                regs.CTRLA.write(control);
                regs.BAUD.write(.{ .BAUD = step.baud });
                regs.CTRLB.write_raw(receiver_enable);
                try Block.synchronize();
                control.ENABLE = 1;
                regs.CTRLA.write(control);
                try Block.synchronize();
                // Only the enabled block drives SCK to its idle level.
                Block.attach(config.sck, sck_pad);
                Block.attach(config.mosi, mosi_pad);
                if (!loops_back) Block.attach(config.miso, miso_pad);
            }

            fn input_pinout() u2 {
                if (miso_pad == sck_pad or (miso_pad == mosi_pad and !loops_back))
                    @compileError("MISO needs an SPI pad of its own");
                return miso_pad;
            }

            fn timeout(_: Registers, count: usize) time.Timeout {
                return .init(timeout_us(count, rate_hz));
            }

            fn reached(_: Registers, comptime event: Event) bool {
                const flags = regs.INTFLAG.read();
                return switch (event) {
                    .transmit_ready => flags.DRE != 0,
                    .received => flags.RXC != 0,
                    .transmitted => flags.TXC != 0,
                };
            }

            fn clear_transmitted(_: Registers) void {
                regs.INTFLAG.write_raw(transmit_complete);
            }

            fn send(_: Registers, byte: u8) void {
                regs.DATA.write_raw(byte);
            }

            fn receive(_: Registers) u8 {
                return @truncate(regs.DATA.raw);
            }

            fn overflowed(_: Registers) bool {
                return regs.STATUS.read().BUFOVF != 0;
            }

            fn clear_overflow(_: Registers) void {
                regs.STATUS.write_raw(buffer_overflow);
                regs.INTFLAG.write_raw(error_flag);
            }

            fn start_receive(_: Registers, buffer: [*]u8, count: u16) error{Timeout}!void {
                receive_channel.start(.{
                    .source = .{ .fixed = @intFromPtr(&regs.DATA) },
                    .destination = .{ .increment = @intFromPtr(buffer) },
                    .beat = .byte,
                    .count = count,
                    .trigger = .sercom_receive(config.sercom),
                    // A late byte is lost here, but only makes a gap on the other channel.
                    .priority = .level1,
                }) catch |err| switch (err) {
                    error.Timeout => |e| return e,
                    error.InvalidLength => unreachable,
                };
            }

            fn start_transmit(_: Registers, source: Source, count: u16) error{Timeout}!void {
                transmit_channel.start(.{
                    .source = switch (source) {
                        .bytes => |bytes| .{ .increment = @intFromPtr(bytes) },
                        .fill => |byte| .{ .fixed = @intFromPtr(byte) },
                    },
                    .destination = .{ .fixed = @intFromPtr(&regs.DATA) },
                    .beat = .byte,
                    .count = count,
                    .trigger = .sercom_transmit(config.sercom),
                }) catch |err| switch (err) {
                    error.Timeout => |e| return e,
                    error.InvalidLength => unreachable,
                };
            }

            fn poll(_: Registers, side: Side) ?dmac.Result {
                return channel_of(side).poll();
            }

            fn stop(_: Registers, side: Side) error{Timeout}!void {
                try channel_of(side).stop();
            }

            fn channel_of(side: Side) dmac.Channel {
                return switch (side) {
                    .receive => receive_channel,
                    .transmit => transmit_channel,
                };
            }
        };
    };
}

// DS 27.8.2, 27.8.6 and 27.8.7.
const receiver_enable = 1 << 17;
const transmit_complete = 1 << 1;
const error_flag = 1 << 7;
const buffer_overflow = 1 << 2;

/// `CTRLA.DOPO`, DS 27.8.1.
fn output_pinout(mosi_pad: u2, sck_pad: u2) ?u2 {
    return for ([_][2]u2{ .{ 0, 1 }, .{ 2, 3 }, .{ 3, 1 }, .{ 0, 3 } }, 0..) |pads, pinout| {
        if (pads[0] == mosi_pad and pads[1] == sck_pad) break @intCast(pinout);
    } else null;
}

/// Twice the time on the wire, and enough for a preemption by a row erase of the flash (DS Table
/// 37-45).
fn timeout_us(count: usize, rate_hz: u32) u32 {
    return 10_000 + @as(u32, @intCast(count)) * (std.math.divCeil(u32, 16_000_000, rate_hz) catch unreachable);
}

pub const Source = union(enum) {
    bytes: [*]const u8,
    /// Sent again for every byte.
    fill: *const u8,
};

pub const Event = enum { transmit_ready, received, transmitted };
pub const Side = enum { receive, transmit };

/// The transfer state machine. `Io` accesses the SERCOM, the DMA channels and the time, so that host
/// tests can run it on a model.
pub fn Engine(comptime Io: type) type {
    return struct {
        const Self = @This();

        io: Io,
        dma_threshold: usize = dma_threshold,
        phase: enum { off, idle, moving } = .off,
        selected: ?Holder = null,

        pub fn start_up(self: *Self) error{Busy}!void {
            try self.io.enter();
            self.phase = .idle;
        }

        pub fn select(self: *Self, holder: Holder) error{ Busy, Timeout }!void {
            {
                const cs = self.io.enter_critical_section();
                defer cs.leave();
                switch (self.phase) {
                    .off => @panic("selected a device on an SPI bus that is off"),
                    .moving => return error.Busy,
                    .idle => {},
                }
                if (self.selected != null) return error.Busy;
                self.selected = holder;
            }
            errdefer self.deselect(holder);
            // Another bus on the same pins can have left SCK at the other level.
            try self.begin(holder);
            defer self.end();
            if (try self.io.acquire() == .configure) self.io.configure() catch |err| {
                self.io.leave();
                return err;
            };
            self.io.release();
        }

        pub fn deselect(self: *Self, holder: Holder) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.selected != holder) @panic("deselected an SPI device that is not selected");
            if (self.phase == .moving) @panic("deselected an SPI device during its transfer");
            self.selected = null;
        }

        pub fn shut_down(self: *Self) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            if (self.phase == .moving or self.selected != null) @panic("the SPI bus is in use");
            self.phase = .off;
        }

        /// `holder` is null for a transfer outside of any selection. Without `in` the received bytes
        /// are dropped.
        pub fn transfer(self: *Self, holder: ?Holder, out: Source, in: ?[*]u8, count: usize) Error!void {
            try self.begin(holder);
            defer self.end();
            if (count == 0) return;
            const acquired = try self.io.acquire();
            self.move(acquired, out, in, count) catch |err| {
                // The reset in `leave` ends the DMA requests of a channel that does not stop.
                self.io.stop(.receive) catch {};
                self.io.stop(.transmit) catch {};
                self.io.leave();
                return err;
            };
            self.io.release();
        }

        fn begin(self: *Self, holder: ?Holder) error{Busy}!void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            switch (self.phase) {
                .off => @panic("a transfer on an SPI bus that is off"),
                .moving => return error.Busy,
                .idle => {},
            }
            if (self.selected != holder) return error.Busy;
            self.phase = .moving;
        }

        fn end(self: *Self) void {
            const cs = self.io.enter_critical_section();
            defer cs.leave();
            self.phase = .idle;
        }

        fn move(self: *Self, acquired: sercom.Acquired, out: Source, in: ?[*]u8, count: usize) Error!void {
            if (acquired == .configure) try self.io.configure();
            if (count < self.dma_threshold) return self.move_by_cpu(out, in, count);
            var done: usize = 0;
            while (done < count) {
                const part: u16 = @intCast(@min(count - done, std.math.maxInt(u16)));
                try self.move_by_dma(switch (out) {
                    .bytes => |bytes| .{ .bytes = bytes + done },
                    .fill => out,
                }, if (in) |buffer| buffer + done else null, part);
                done += part;
            }
        }

        /// At most two bytes are in flight. The receive buffer holds both, so nothing is lost however
        /// long an interrupt stalls the loop.
        fn move_by_cpu(self: *Self, out: Source, in: ?[*]u8, count: usize) Error!void {
            self.io.send(byte_of(out, 0));
            for (0..count) |i| {
                if (i + 1 < count) {
                    try self.wait(.transmit_ready);
                    self.io.send(byte_of(out, i + 1));
                }
                try self.wait(.received);
                const byte = self.io.receive();
                if (in) |buffer| buffer[i] = byte;
            }
            try self.wait(.transmitted);
        }

        fn byte_of(out: Source, i: usize) u8 {
            return switch (out) {
                .bytes => |bytes| bytes[i],
                .fill => |byte| byte.*,
            };
        }

        fn move_by_dma(self: *Self, out: Source, in: ?[*]u8, count: u16) Error!void {
            // It may only show the end of this part.
            self.io.clear_transmitted();
            if (in) |buffer| self.io.start_receive(buffer, count) catch return error.DmaFailed;
            self.io.start_transmit(out, count) catch return error.DmaFailed;

            // From here on the hardware needs no CPU, so a preemption can't use up the time-out.
            var timeout = self.io.timeout(count);
            var received = in == null;
            var sent = false;
            var expired = false;
            while (true) {
                if (!received) received = try self.ended(.receive);
                if (!sent) sent = try self.ended(.transmit);
                if (in != null and self.io.overflowed()) return error.Overrun;
                if (received and sent) break;
                if (expired) return error.Timeout;
                expired = timeout.expired();
            }
            try self.wait(.transmitted);
            if (in == null) try self.drop_received();
        }

        fn ended(self: *Self, side: Side) error{DmaFailed}!bool {
            const result = self.io.poll(side) orelse return false;
            return if (result == .done) true else error.DmaFailed;
        }

        /// Empties the receiver, so that the next read starts with its own first byte.
        fn drop_received(self: *Self) error{Timeout}!void {
            // The buffer has two levels.
            for (0..4) |_| {
                if (!self.io.reached(.received)) break;
                _ = self.io.receive();
            } else return error.Timeout;
            self.io.clear_overflow();
        }

        /// For an event of the two bytes that can be in flight.
        fn wait(self: *Self, comptime event: Event) error{Timeout}!void {
            // At the fast rates the event comes before the time could be read.
            if (self.look(event)) return;
            var timeout = self.io.timeout(2);
            while (!timeout.expired()) {
                if (self.look(event)) return;
            }
            // A preemption can outlast the time-out.
            if (!self.look(event)) return error.Timeout;
        }

        fn look(self: *Self, comptime event: Event) bool {
            for (0..32) |_| {
                if (self.io.reached(event)) return true;
            }
            return false;
        }
    };
}

/// Pairs of equal length from two lists of chunks. Ends with the shorter list.
pub const ChunkPairs = struct {
    out: []const []const u8,
    in: []const []u8,
    out_used: usize = 0,
    in_used: usize = 0,

    pub fn next(pairs: *ChunkPairs) ?struct { out: []const u8, in: []u8 } {
        while (pairs.out.len > 0 and pairs.out_used == pairs.out[0].len) {
            pairs.out = pairs.out[1..];
            pairs.out_used = 0;
        }
        while (pairs.in.len > 0 and pairs.in_used == pairs.in[0].len) {
            pairs.in = pairs.in[1..];
            pairs.in_used = 0;
        }
        if (pairs.out.len == 0 or pairs.in.len == 0) return null;
        const out = pairs.out[0][pairs.out_used..];
        const in = pairs.in[0][pairs.in_used..];
        const len = @min(out.len, in.len);
        pairs.out_used += len;
        pairs.in_used += len;
        return .{ .out = out[0..len], .in = in[0..len] };
    }
};

const testing = std.testing;

test "output pinouts" {
    try testing.expectEqual(0, output_pinout(0, 1));
    // The flash and the pads of the Circuit Playground Express, and its NeoPixels.
    try testing.expectEqual(1, output_pinout(2, 3));
    try testing.expectEqual(2, output_pinout(3, 1));
    try testing.expectEqual(3, output_pinout(0, 3));
    try testing.expectEqual(null, output_pinout(1, 0));
    try testing.expectEqual(null, output_pinout(2, 1));
}

test "time-outs are twice the time on the wire, plus the margin" {
    try testing.expectEqual(10_002, timeout_us(1, 8_000_000));
    try testing.expectEqual(10_000 + 65535 * 4, timeout_us(65535, 4_000_000));
    try testing.expectEqual(10_000 + 65535 * 171, timeout_us(65535, 93_750));
}

test "chunks of two lists are paired by their common length" {
    var a: [3]u8 = undefined;
    var b: [0]u8 = undefined;
    var c: [4]u8 = undefined;
    var pairs: ChunkPairs = .{ .out = &.{ "", "ab", "cde", "", "fg" }, .in = &.{ &a, &b, &c } };
    var total: usize = 0;
    for ([_][]const u8{ "ab", "c", "de", "fg" }, [_][]u8{ a[0..2], a[2..3], c[0..2], c[2..4] }) |out, in| {
        const pair = pairs.next().?;
        try testing.expectEqualStrings(out, pair.out);
        try testing.expectEqual(in.ptr, pair.in.ptr);
        try testing.expectEqual(in.len, pair.in.len);
        total += pair.in.len;
    }
    try testing.expectEqual(null, pairs.next());
    try testing.expectEqual(7, total);
    var short: ChunkPairs = .{ .out = &.{"abc"}, .in = &.{&b} };
    try testing.expectEqual(null, short.next());
}
