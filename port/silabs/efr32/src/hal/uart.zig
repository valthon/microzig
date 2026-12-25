const mz = @import("microzig");
const hal = @import("../hal.zig");
const receive = @import("uart_receive.zig");
const arithmetic = @import("time_arithmetic.zig");
const pins = @import("uart_pins.zig");
const uart = mz.chip.peripherals.USART0;

// USART0's single RX consumer owns this state across all Uart instantiations.
var drain_after_overrun = false;

pub const Instance = enum { usart0 };

/// Resources can be declared before HAL options and clock rates are resolved.
pub fn resources(comptime instance: Instance, comptime tx: hal.gpio.Pin, comptime rx: hal.gpio.Pin) []const hal.ownership.Resource {
    pins.validate(.usart0, tx, rx);
    return &.{
        .{ .peripheral = switch (instance) {
            .usart0 => .USART0,
        } },
        .{ .pin = tx },
        .{ .pin = rx },
    };
}

pub fn Uart(comptime tx: hal.gpio.Pin, comptime rx: hal.gpio.Pin, comptime baud: u32) type {
    pins.validate(.usart0, tx, rx);
    const plan = @import("clocks/plan.zig");
    const divider = plan.uart_divider(hal.clocks.rates.pclk, hal.clocks.pclk_tolerance, baud);

    return struct {
        pub const Error = receive.Error;

        pub fn init(limit: hal.clocks.Deadline) Error!void {
            return configure(divider, limit);
        }

        /// Best-effort diagnostic only. PCLK must be the undivided FSRCO.
        pub fn init_fsrco_for_panic(limit: hal.clocks.Deadline) Error!void {
            const accuracy = comptime plan.tolerance(.fsrco);
            const selected_baud = comptime @import("clocks/uart_baud.zig").select(plan.fsrco_hz, accuracy.low_ppm, accuracy.high_ppm, baud, 1_000_000) orelse
                return error.Timeout;
            return configure(selected_baud.divider, limit);
        }

        fn configure(clock_divider: u20, limit: hal.clocks.Deadline) Error!void {
            hal.clocks.enable(.usart0);
            uart.EN.write(hal.register_value(&uart.EN, .{ .EN = 1 }));
            uart.CMD.write(hal.register_value(&uart.CMD, .{ .TXDIS = 1, .RXDIS = 1 }));
            if (!hal.clocks.wait_bits(&uart.STATUS, &.{ "RXENS", "TXENS" }, false, limit)) return error.Timeout;
            uart.CMD.write(hal.register_value(&uart.CMD, .{ .CLEARRX = 1, .CLEARTX = 1 }));
            hal.write_alias_bits(&uart.IF, .clear, &.{"RXOF"});
            drain_after_overrun = false;
            // Keep errored frames in the FIFO so read can report their status.
            uart.CTRL.write(hal.register_value(&uart.CTRL, .{ .OVS = .X16, .SKIPPERRF = 0 }));
            uart.FRAME.write(.{ .DATABITS = .EIGHT, .PARITY = .NONE, .STOPBITS = .ONE });
            uart.CLKDIV.write(hal.register_value(&uart.CLKDIV, .{ .DIV = clock_divider }));
            const route = &mz.chip.peripherals.GPIO.USARTROUTE[0];
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{}));
            tx.output(true);
            rx.input();
            route.TXROUTE.write(.{ .PORT = @fromBackingInt(@backingInt(tx.port)), .PIN = @fromBackingInt(tx.index) });
            route.RXROUTE.write(.{ .PORT = @fromBackingInt(@backingInt(rx.port)), .PIN = @fromBackingInt(rx.index) });
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{ .TXPEN = 1, .RXPEN = 1 }));
            uart.CMD.write(hal.register_value(&uart.CMD, .{ .TXEN = 1, .RXEN = 1 }));
            if (!hal.clocks.wait_bits(&uart.STATUS, &.{ "RXENS", "TXENS" }, true, limit)) return error.Timeout;
        }

        pub fn write(bytes: []const u8, limit: hal.clocks.Deadline) Error!void {
            for (bytes) |byte| {
                if (limit.expired()) return error.Timeout;
                if (!hal.clocks.wait_bits(&uart.STATUS, &.{"TXBL"}, true, limit)) return error.Timeout;
                if (limit.expired()) return error.Timeout;
                uart.TXDATA.write(.{ .TXDATA = @fromBackingInt(byte) });
            }
        }

        pub fn flush(limit: hal.clocks.Deadline) Error!void {
            if (!hal.clocks.wait_bits(&uart.STATUS, &.{"TXC"}, true, limit)) return error.Timeout;
        }

        /// Call from a single RX consumer. After reporting Overrun, the next
        /// read drains a FIFO entry before reporting any further overrun.
        /// A parity or framing error consumes only the affected entry.
        pub fn read(limit: hal.clocks.Deadline) Error!u8 {
            return receive.read(ReceiveRegisters{}, limit, &drain_after_overrun);
        }

        /// Time to send `bytes` twice over, up to the longest deadline. Split a
        /// write that needs more.
        pub fn deadline_for(bytes: usize) hal.clocks.Deadline {
            return deadline_for_rate(bytes, hal.clocks.rates.cpu);
        }

        /// Use the active CPU rate when executing before clock startup.
        pub fn deadline_for_rate(bytes: usize, cpu_hz: u32) hal.clocks.Deadline {
            // 8N1 is 10 bit times per byte. Allow the same time again for
            // servicing the FIFO plus three frames for those already queued.
            const wire_us = ((@as(u64, bytes) + 3) * 20_000_000 + baud - 1) / baud;
            const max_us = @as(u64, arithmetic.longest_budget) * 1_000_000 / cpu_hz;
            return hal.clocks.deadline_at_rate(@intCast(@min(wire_us, max_us)), cpu_hz);
        }
    };
}

const ReceiveRegisters = struct {
    pub inline fn data_ready(_: ReceiveRegisters) bool {
        return @backingInt(uart.STATUS.read().RXDATAV) != 0;
    }

    pub inline fn overrun(_: ReceiveRegisters) bool {
        return @backingInt(uart.IF.read().RXOF) != 0;
    }

    pub inline fn clear_overrun(_: ReceiveRegisters) void {
        // RM §20.3.2.8: acknowledge overflow without popping data.
        hal.write_alias_bits(&uart.IF, .clear, &.{"RXOF"});
    }

    pub inline fn pop(_: ReceiveRegisters) receive.Frame {
        // RXDATAX reports errors for this FIFO entry (RM §20.3.2.14).
        const data = uart.RXDATAX.read();
        return .{
            .data = @truncate(@backingInt(data.RXDATA)),
            .parity = @backingInt(data.PERR) != 0,
            .framing = @backingInt(data.FERR) != 0,
        };
    }
};
