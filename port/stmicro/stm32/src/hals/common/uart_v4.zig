//! Polled driver for USART and LPUART version 4, the one with FIFOs and a prescaler.

const std = @import("std");
const microzig = @import("microzig");
const enums = @import("enums.zig");
const rcc = microzig.hal.rcc;
const usart_v4 = microzig.chip.types.peripherals.usart_v4;

pub const Parity = enum { none, even, odd };

pub const Config = struct {
    baud_rate: u32 = 115_200,
    /// Data bits are always eight. A parity bit is sent on top of them.
    parity: Parity = .none,
    stop_bits: enum { one, two } = .one,
};

pub const ConfigError = error{UnsupportedBaudRate};

/// Something has turned the peripheral, its transmitter or its bus clock off. Bytes that had not been sent are lost.
pub const WriteError = error{Disabled};

pub const ReadError = error{
    /// Bytes were lost some time after the last one that `read` returned. The bytes still in the
    /// FIFO follow.
    Overrun,
    /// The line damaged a byte, which is dropped.
    Framing,
    Parity,
    Noise,
};

pub fn Uart(comptime index: enums.UART_Type) type {
    const is_low_power = std.mem.startsWith(u8, @tagName(index), "LPUART");
    const Registers = if (is_low_power) usart_v4.LPUART else usart_v4.USART;

    return struct {
        const Self = @This();

        /// The caller has already given the pins their alternate function.
        pub fn init(config: Config) ConfigError!Self {
            const clock = try plan_clock(rcc.get_clock(enums.to_peripheral(index)), config.baud_rate, is_low_power);
            rcc.enable_clock(enums.to_peripheral(index));

            const regs = enums.get_regs(Registers, index);
            regs.CR1.raw = 0;
            regs.CR2.raw = 0;
            regs.CR3.raw = 0;
            regs.PRESC.write(.{ .PRESCALER = clock.prescaler });
            regs.BRR.raw = clock.brr;
            regs.CR2.modify(.{ .STOP = @as(usart_v4.STOP, if (config.stop_bits == .one) .Stop1 else .Stop2) });
            regs.CR1.modify(.{
                .FIFOEN = 1,
                // The word length counts the parity bit.
                .M0 = @as(usart_v4.M0, if (config.parity == .none) .Bit8 else .Bit9),
                .PCE = @intFromBool(config.parity != .none),
                .PS = @as(usart_v4.PS, if (config.parity == .odd) .Odd else .Even),
            });
            regs.CR1.modify(.{ .UE = 1 });
            regs.CR1.modify(.{ .TE = 1, .RE = 1 });
            return .{};
        }

        pub fn write(_: Self, data: []const u8) WriteError!void {
            return write_all(try clocked_regs(), data);
        }

        /// Waits until the last stop bit has left.
        pub fn flush(_: Self) WriteError!void {
            return wait_for(try clocked_regs(), "TC");
        }

        /// RM0461 6.2.21: without its bus clock the registers cannot be accessed.
        fn clocked_regs() WriteError!*volatile Registers {
            if (!rcc.is_clock_enabled(enums.to_peripheral(index))) return error.Disabled;
            return enums.get_regs(Registers, index);
        }

        /// The next received byte, or null if there is none. Something that is off receives nothing.
        pub fn read(_: Self) ReadError!?u8 {
            return read_byte(clocked_regs() catch return null);
        }

        pub fn writer(_: Self, buffer: []u8) std.Io.Writer {
            return .{ .vtable = &.{ .drain = drain }, .buffer = buffer };
        }

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const regs = clocked_regs() catch return error.WriteFailed;
            write_all(regs, w.buffered()) catch return error.WriteFailed;
            w.end = 0;
            var written: usize = 0;
            for (data[0 .. data.len - 1]) |bytes| {
                write_all(regs, bytes) catch return error.WriteFailed;
                written += bytes.len;
            }
            const pattern = data[data.len - 1];
            for (0..splat) |_| write_all(regs, pattern) catch return error.WriteFailed;
            return written + splat * pattern.len;
        }
    };
}

/// A log function that writes to a UART. Messages before `init` are dropped.
pub fn Logger(comptime index: enums.UART_Type) type {
    return struct {
        var uart: ?Uart(index) = null;

        pub fn init(console: Uart(index)) void {
            uart = console;
        }

        pub fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
            const console = uart orelse return;
            const prefix = comptime level.asText() ++ if (scope == .default) ": " else " (" ++ @tagName(scope) ++ "): ";
            var writer = console.writer(&.{});
            // There is nowhere to report a UART that is off.
            writer.print(prefix ++ format ++ "\r\n", args) catch {};
        }
    };
}

/// Waits for a flag of ISR. With UE or TE clear the flags look ready although nothing is sent.
fn wait_for(regs: anytype, comptime flag: []const u8) WriteError!void {
    while (true) {
        const control = regs.CR1.read();
        if (control.UE == 0 or control.TE == 0) return error.Disabled;
        if (@field(regs.ISR.read(), flag) == 1) return;
    }
}

fn write_all(regs: anytype, data: []const u8) WriteError!void {
    for (data) |byte| {
        // With the FIFO on, TXE means "not full".
        try wait_for(regs, "TXE");
        regs.TDR.raw = byte;
    }
}

fn read_byte(regs: anytype) ReadError!?u8 {
    const status = regs.ISR.read();
    if (status.ORE == 1) {
        // Reported first: where in the FIFO the gap is cannot be known, but it must not go
        // unnoticed until after the gap.
        regs.ICR.write(std.mem.zeroInit(@TypeOf(regs.ICR).underlying_type, .{ .ORE = 1 }));
        return error.Overrun;
    }
    if (status.RXNE == 0) return null;
    // The flags describe the byte that RDR returns next. That read brings up the flags of the byte
    // behind it, so they are cleared before it.
    const damaged = status.PE == 1 or status.FE == 1 or status.NE == 1;
    if (damaged) regs.ICR.write(std.mem.zeroInit(@TypeOf(regs.ICR).underlying_type, .{ .PE = 1, .FE = 1, .NE = 1 }));
    const byte: u8 = @truncate(regs.RDR.read().DR);
    if (!damaged) return byte;
    if (status.FE == 1) return error.Framing;
    if (status.PE == 1) return error.Parity;
    return error.Noise;
}

const Clock = struct { prescaler: usart_v4.PRESC, brr: u32 };

const prescalers = [_]struct { usart_v4.PRESC, u32 }{
    .{ .Div1, 1 },   .{ .Div2, 2 },   .{ .Div4, 4 },     .{ .Div6, 6 },
    .{ .Div8, 8 },   .{ .Div10, 10 }, .{ .Div12, 12 },   .{ .Div16, 16 },
    .{ .Div32, 32 }, .{ .Div64, 64 }, .{ .Div128, 128 }, .{ .Div256, 256 },
};

/// RM0461 33.5.7 and 34.4.7: a USART with 16 samples per bit counts BRR clocks per bit, from 16
/// up. An LPUART counts in 256ths of a clock over 20 bits, from 0x300 up. Below four
/// clocks per bit its transmitter jitters (ES0506 2.9.1), so that is refused.
fn plan_clock(kernel_hz: u32, baud_rate: u32, is_low_power: bool) ConfigError!Clock {
    if (baud_rate == 0) return error.UnsupportedBaudRate;
    const scale: u64 = if (is_low_power) 256 else 1;
    const min: u64 = if (is_low_power) 4 * 256 else 16;
    const max: u64 = if (is_low_power) 0xFFFFF else 0xFFFF;
    for (prescalers) |entry| {
        const prescaler, const divider = entry;
        const divisor = @as(u64, baud_rate) * divider;
        const brr = (scale * kernel_hz + divisor / 2) / divisor;
        if (brr < min) return error.UnsupportedBaudRate;
        if (brr <= max) return .{ .prescaler = prescaler, .brr = @intCast(brr) };
    }
    return error.UnsupportedBaudRate;
}

test "UART v4 picks the smallest prescaler that fits the baud rate" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Clock{ .prescaler = .Div1, .brr = 417 }, try plan_clock(48_000_000, 115_200, false));
    try expectEqual(Clock{ .prescaler = .Div1, .brr = 16 }, try plan_clock(48_000_000, 3_000_000, false));
    try expectEqual(Clock{ .prescaler = .Div4, .brr = 40_000 }, try plan_clock(48_000_000, 300, false));
    try expectEqual(Clock{ .prescaler = .Div1, .brr = 106_667 }, try plan_clock(48_000_000, 115_200, true));
    try expectEqual(Clock{ .prescaler = .Div2, .brr = 640_000 }, try plan_clock(48_000_000, 9600, true));
    try std.testing.expectError(error.UnsupportedBaudRate, plan_clock(48_000_000, 4_000_000, false));
    try std.testing.expectError(error.UnsupportedBaudRate, plan_clock(32_768, 9600, true));
    try std.testing.expectError(error.UnsupportedBaudRate, plan_clock(48_000_000, 0, false));
}

test "UART v4 reports a write to a UART that is off" {
    var regs = std.mem.zeroes(usart_v4.USART);
    regs.ISR.modify(.{ .TXE = 1, .TC = 1 });
    try std.testing.expectError(error.Disabled, write_all(&regs, "a"));
    try std.testing.expectError(error.Disabled, wait_for(&regs, "TC"));
    regs.CR1.modify(.{ .UE = 1, .TE = 0 });
    try std.testing.expectError(error.Disabled, write_all(&regs, "a"));
    try std.testing.expectEqual(0, regs.TDR.raw);

    regs.CR1.modify(.{ .TE = 1 });
    try write_all(&regs, "a");
    try wait_for(&regs, "TC");
    try std.testing.expectEqual('a', regs.TDR.raw);
}

test "UART v4 reports an overrun before it returns another byte" {
    var regs = std.mem.zeroes(usart_v4.USART);
    try std.testing.expectEqual(null, try read_byte(&regs));

    regs.ISR.modify(.{ .RXNE = 1, .ORE = 1 });
    regs.RDR.raw = 'a';
    try std.testing.expectError(error.Overrun, read_byte(&regs));
    try std.testing.expectEqual(1, regs.ICR.read().ORE);

    regs.ISR.modify(.{ .ORE = 0 });
    try std.testing.expectEqual('a', try read_byte(&regs));
}

test "UART v4 drops every damaged byte in the FIFO" {
    const Status = @FieldType(usart_v4.USART, "ISR").underlying_type;
    const Fifo = struct {
        const Entry = struct { byte: u9, status: Status };
        entries: []const Entry,
        cleared: bool = false,

        const ISR = struct {
            fifo: *Self,
            fn read(self: @This()) Status {
                if (self.fifo.entries.len == 0) return std.mem.zeroes(Status);
                var status = if (self.fifo.cleared) std.mem.zeroes(Status) else self.fifo.entries[0].status;
                status.RXNE = 1;
                return status;
            }
        };
        const ICR = struct {
            const underlying_type = @FieldType(usart_v4.USART, "ICR").underlying_type;
            fifo: *Self,
            fn write(self: @This(), value: underlying_type) void {
                self.fifo.cleared = value.PE == 1 and value.FE == 1 and value.NE == 1;
            }
        };
        const RDR = struct {
            fifo: *Self,
            fn read(self: @This()) struct { DR: u9 } {
                defer {
                    self.fifo.entries = self.fifo.entries[1..];
                    self.fifo.cleared = false;
                }
                return .{ .DR = self.fifo.entries[0].byte };
            }
        };
        const Self = @This();
    };
    var fifo: Fifo = .{ .entries = &.{
        .{ .byte = 'a', .status = std.mem.zeroInit(Status, .{ .FE = 1, .NE = 1 }) },
        .{ .byte = 'b', .status = std.mem.zeroInit(Status, .{ .PE = 1 }) },
        .{ .byte = 'c', .status = std.mem.zeroes(Status) },
    } };
    const regs = .{ .ISR = Fifo.ISR{ .fifo = &fifo }, .ICR = Fifo.ICR{ .fifo = &fifo }, .RDR = Fifo.RDR{ .fifo = &fifo } };
    try std.testing.expectError(error.Framing, read_byte(regs));
    try std.testing.expectError(error.Parity, read_byte(regs));
    try std.testing.expectEqual('c', try read_byte(regs));
    try std.testing.expectEqual(null, try read_byte(regs));
}
