const mz = @import("microzig");
const hal = @import("../hal.zig");
const receive = @import("uart_receive.zig");
const arithmetic = @import("time_arithmetic.zig");
const uart = mz.chip.peripherals.USART0;

// USART0's single RX consumer owns this state across all Uart instantiations.
var drain_after_overrun = false;

pub fn Uart(comptime tx: hal.gpio.Pin, comptime rx: hal.gpio.Pin, comptime baud: u32) type {
    tx.validate();
    rx.validate();
    if (tx.port == rx.port and tx.index == rx.index) @compileError("USART needs distinct TX and RX pins");
    const plan = @import("clocks/plan.zig");
    const divider = plan.uart_divider(hal.clocks.rates.pclk, hal.clocks.pclk_tolerance, baud);

    return struct {
        pub const Error = receive.Error;

        pub fn init(limit: hal.clocks.Deadline) Error!void {
            return configure(divider, limit);
        }

        /// Best-effort diagnostic only. PCLK must be the undivided FSRCO.
        pub fn init_fsrco_for_panic(limit: hal.clocks.Deadline) Error!void {
            const nominal_divider = (40_000_000 + baud / 2) / baud;
            if (nominal_divider < 32 or nominal_divider - 32 > 0xfffff) return error.Timeout;
            return configure(@intCast(nominal_divider - 32), limit);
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
            for (0..@max(limit.budget, 1)) |_| {
                const ready = @backingInt(uart.STATUS.read().RXDATAV) != 0;
                const overrun = @backingInt(uart.IF.read().RXOF) != 0;
                switch (receive.status(overrun, ready, drain_after_overrun)) {
                    .report_overrun => {
                        // RM §20.3.2.8: acknowledge the overflow without popping data.
                        hal.write_alias_bits(&uart.IF, .clear, &.{"RXOF"});
                        drain_after_overrun = true;
                        return error.Overrun;
                    },
                    .read_byte => {
                        // RXDATAV guards against underflow. RXDATAX associates
                        // parity and framing flags with this entry, unlike IF.
                        const data = uart.RXDATAX.read();
                        drain_after_overrun = false;
                        return receive.byte(
                            @truncate(@backingInt(data.RXDATA)),
                            @backingInt(data.PERR) != 0,
                            @backingInt(data.FERR) != 0,
                        );
                    },
                    .wait => {},
                }
                if (limit.expired()) break;
            }
            return error.Timeout;
        }

        /// Time to send `bytes` twice over, up to the longest deadline. Split a
        /// write that needs more.
        pub fn deadline_for(bytes: usize) hal.clocks.Deadline {
            // 8N1 is 10 bit times per byte. Allow the same time again for
            // servicing the FIFO plus three frames for those already queued.
            const wire_us = ((@as(u64, bytes) + 3) * 20_000_000 + baud - 1) / baud;
            return hal.clocks.deadline(@intCast(@min(wire_us, arithmetic.longest_budget / 78)), 78);
        }
    };
}
