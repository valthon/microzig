//! Interrupt-driven 8N1 UART with caller-owned rings.
const mz = @import("microzig");
const hal = @import("../hal.zig");
const clocks = hal.clocks;
const irq = mz.cpu.interrupt;
const p = mz.chip.peripherals;
const receive = @import("uart_receive.zig");
const state = @import("uart_buffered_state.zig");
const eusart = @import("eusart_sequence.zig");
const uart_baud = @import("clocks/uart_baud.zig");
const pins = @import("uart_pins.zig");
const StreamDevice = mz.drivers.base.StreamDevice;

pub const Instance = pins.Instance;
pub const Entry = state.Entry;
pub const Error = receive.Error || error{ NotConnected, Busy, InvalidBuffers, InvalidBaud, SetupCleanupTimeout };
pub const Config = struct {
    baud: u32,
    tolerance_ppm: u32,
    loopback: bool = false,
};

// Setup/cleanup are separate from the caller's wire deadline.
const setup_budget_us = 1000;
const cleanup_budget_us = 1000;

pub fn resources(comptime instance: Instance, comptime tx: hal.gpio.Pin, comptime rx: hal.gpio.Pin) []const hal.ownership.Resource {
    pins.validate(instance, tx, rx);
    return &.{
        .{ .peripheral = switch (instance) {
            .usart0 => .USART0,
            .eusart0 => .EUSART0,
            .eusart1 => .EUSART1,
        } },
        .{ .pin = tx },
        .{ .pin = rx },
    };
}

const Owner = struct {
    claimed: bool = false,
    queues: ?*state.State = null,
};

const owners = struct {
    var usart0: Owner = .{};
    var eusart0: Owner = .{};
    var eusart1: Owner = .{};
};

/// Install this type's IRQ handlers for the selected instance. Keep the
/// handle and rings stationary from init through successful deinit.
/// Blocking calls require IRQ service and one owning foreground context.
/// If init returns SetupCleanupTimeout, keep the handle stationary and call
/// deinit to finish releasing the instance.
pub fn BufferedUart(comptime instance: Instance, comptime tx: hal.gpio.Pin, comptime rx: hal.gpio.Pin) type {
    pins.validate(instance, tx, rx);
    const reg = switch (instance) {
        .usart0 => p.USART0,
        .eusart0 => p.EUSART0,
        .eusart1 => p.EUSART1,
    };
    const rx_vector: mz.cpu.Interrupt = switch (instance) {
        .usart0 => .USART0_RX,
        .eusart0 => .EUSART0_RX,
        .eusart1 => .EUSART1_RX,
    };
    const tx_vector: mz.cpu.Interrupt = switch (instance) {
        .usart0 => .USART0_TX,
        .eusart0 => .EUSART0_TX,
        .eusart1 => .EUSART1_TX,
    };
    const gate: clocks.Gate = @field(clocks.Gate, @tagName(instance));
    const legacy = instance == .usart0;
    const ip: state.Ip = if (legacy) .usart else .eusart;
    const route = switch (instance) {
        .usart0 => &p.GPIO.USARTROUTE[0],
        .eusart0 => &p.GPIO.EUSARTROUTE[0],
        .eusart1 => &p.GPIO.EUSARTROUTE[1],
    };
    // RM §§20.3.2.6, 20.3.2.9, 21.3.2.5.1 and 21.3.2.6.1.
    const depth = if (legacy) 2 else eusart.fifo_depth;
    const owner = &@field(owners, @tagName(instance));
    const rx_ready = if (legacy) "RXDATAV" else "RXFL";
    const tx_space = if (legacy) "TXBL" else "TXFL";

    return struct {
        const Self = @This();
        pub const OperationError = receive.Error || error{NotConnected};

        queues: state.State = undefined,
        phase: state.Phase = .closed,
        actual_baud: u32 = 0,

        pub fn init(self: *Self, config: Config, rx_ring: []Entry, tx_ring: []u8) Error!void {
            if (rx_ring.len == 0 or tx_ring.len == 0) return error.InvalidBuffers;
            const kernel = clocks.kernel_clock(gate);
            const baud = uart_baud.select(kernel.source_hz, kernel.tolerance.low_ppm, kernel.tolerance.high_ppm, config.baud, config.tolerance_ppm) orelse
                return error.InvalidBaud;
            {
                const cs = mz.interrupt.enter_critical_section();
                defer cs.leave();
                if (owner.claimed) return error.Busy;
                owner.claimed = true;
                self.phase = .stopping;
            }

            self.setup(config.loopback, baud, rx_ring, tx_ring) catch |err| {
                self.deinit(clocks.cpu_deadline(0)) catch return error.SetupCleanupTimeout;
                return err;
            };
        }

        fn setup(self: *Self, loopback: bool, baud: uart_baud.Baud, rx_ring: []Entry, tx_ring: []u8) error{Timeout}!void {
            clocks.enable(gate);
            const limit = clocks.cpu_deadline(setup_budget_us);
            reg.IEN.write(hal.register_value(&reg.IEN, .{}));
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{}));
            if (legacy) {
                try disable_usart(limit);
                reg.EN.write(hal.register_value(&reg.EN, .{ .EN = 1 }));
                reg.CTRL.write(hal.register_value(&reg.CTRL, .{
                    .OVS = .X16,
                    .TXBIL = 1,
                    .LOOPBK = @intFromBool(loopback),
                }));
                reg.CTRLX.write(hal.register_value(&reg.CTRLX, .{}));
                reg.FRAME.write(.{ .DATABITS = .EIGHT, .PARITY = .NONE, .STOPBITS = .ONE });
                reg.CLKDIV.write(hal.register_value(&reg.CLKDIV, .{ .DIV = baud.divider }));
            } else {
                try eusart.reset(reg, limit);
                if (instance == .eusart0) clocks.select_kernel_clock(gate);
                reg.CFG0.write(hal.register_value(&reg.CFG0, .{ .LOOPBK = @intFromBool(loopback) }));
            }
            configure_route(loopback);
            if (legacy) {
                if (limit.expired()) return error.Timeout;
                reg.CMD.write(hal.register_value(&reg.CMD, .{ .TXEN = 1, .RXEN = 1 }));
                if (!clocks.wait_bits(&reg.STATUS, &.{ "TXENS", "RXENS" }, true, limit)) return error.Timeout;
            } else try eusart.enable(reg, baud.divider, limit);
            hal.write_alias_bits(&route.ROUTEEN, .set, &.{"TXPEN"});

            const cs = mz.interrupt.enter_critical_section();
            defer cs.leave();
            self.queues = state.State.init(rx_ring, tx_ring);
            self.actual_baud = baud.actual;
            self.phase = .open;
            owner.queues = &self.queues;
            inline for (.{ rx_vector, tx_vector }) |vector| {
                irq.clear_pending(vector);
                irq.set_priority(vector, @fromBackingInt(@intCast(8)));
                irq.enable(vector);
            }
            hal.write_alias_bits(&reg.IEN, .set, &.{ rx_ready, "RXOF" });
        }

        fn configure_route(loopback: bool) void {
            // LOOPBK samples the routed TX pad (RM §§20.3.2.14, 21.3.2.7).
            tx.output(true);
            rx.input();
            route.TXROUTE.write(hal.register_value(&route.TXROUTE, .{ .PORT = @backingInt(tx.port), .PIN = tx.index }));
            route.RXROUTE.write(hal.register_value(&route.RXROUTE, .{ .PORT = @backingInt(rx.port), .PIN = rx.index }));
            // A routed TX pin is low while EN is clear, which a receiver takes for an octet.
            // Loopback needs the route before its receiver starts.
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{ .TXPEN = @intFromBool(loopback), .RXPEN = @intFromBool(!loopback) }));
        }

        fn disable_usart(limit: clocks.Deadline) error{Timeout}!void {
            if (@backingInt(reg.EN.read().EN) == 0) return;
            if (limit.expired()) return error.Timeout;
            reg.CMD.write(hal.register_value(&reg.CMD, .{ .TXDIS = 1, .RXDIS = 1 }));
            if (!clocks.wait_bits(&reg.STATUS, &.{ "TXENS", "RXENS" }, false, limit)) return error.Timeout;
            reg.CMD.write(hal.register_value(&reg.CMD, .{ .CLEARRX = 1, .CLEARTX = 1 }));
            hal.write_alias_bits(&reg.IF, .clear, &.{ "RXOF", "RXUF", "RXFULL", "PERR", "FERR", "TXC", "TXOF" });
            reg.EN.write(hal.register_value(&reg.EN, .{}));
        }

        pub fn deinit(self: *Self, limit: clocks.Deadline) error{ Timeout, NotConnected }!void {
            return state.deinit(&self.phase, Closing{ .uart = self }, limit);
        }

        const Closing = struct {
            uart: *Self,

            pub fn flush(self: Closing, limit: clocks.Deadline) error{ Timeout, NotConnected }!void {
                return self.uart.flush(limit);
            }

            pub fn mask(_: Closing) void {
                const cs = mz.interrupt.enter_critical_section();
                defer cs.leave();
                reg.IEN.write(hal.register_value(&reg.IEN, .{}));
                irq.disable(rx_vector);
                irq.disable(tx_vector);
            }

            pub fn disable(_: Closing) error{Timeout}!void {
                const limit = clocks.cpu_deadline(cleanup_budget_us);
                hal.write_alias_bits(&route.ROUTEEN, .clear, &.{"TXPEN"});
                if (legacy) {
                    try disable_usart(limit);
                } else {
                    try eusart.disable(reg, limit);
                    try eusart.discard_rx(reg, limit);
                    (Registers{}).ack_rx(ip);
                    (Registers{}).clear_overrun();
                }
            }

            pub fn release(_: Closing) void {
                route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{}));
                // Without a pull-up the released line can fall, and a receiver sees a start bit.
                tx.input_pull(.up);
                rx.disable();
                asm volatile ("dsb" ::: .{ .memory = true });
                const cs = mz.interrupt.enter_critical_section();
                defer cs.leave();
                irq.clear_pending(rx_vector);
                irq.clear_pending(tx_vector);
                owner.queues = null;
                owner.claimed = false;
                clocks.disable(gate);
            }
        };

        // RX and TX have equal priority. Foreground accesses mask IRQs for
        // one ring element at a time. No higher-priority ISR touches the rings.
        pub fn rx_interrupt() callconv(.c) void {
            if (owner.queues) |queues| queues.rx_service(Registers{}, depth, ip);
        }

        pub fn tx_interrupt() callconv(.c) void {
            if (owner.queues) |queues| queues.tx_service(Registers{}, depth, ip);
        }

        pub fn readv(self: *Self, chunks: []const []u8, limit: clocks.Deadline) OperationError!usize {
            if (self.phase != .open) return error.NotConnected;
            return self.queues.readv(chunks, Registers{}, limit);
        }

        pub fn writev(self: *Self, chunks: []const []const u8, limit: clocks.Deadline) OperationError!usize {
            if (self.phase != .open) return error.NotConnected;
            return self.queues.writev(chunks, Registers{}, limit);
        }

        pub fn flush(self: *Self, limit: clocks.Deadline) error{ Timeout, NotConnected }!void {
            if (self.phase != .open) return error.NotConnected;
            return self.queues.flush(Registers{}, limit);
        }

        /// A caller-owned adapter. Retire before deinit or moving the handle.
        pub const Adapter = @import("uart_stream.zig").Adapter(Self, StreamDevice, StreamClock);

        pub fn is_open(self: *const Self) bool {
            return self.phase == .open;
        }

        const StreamClock = struct {
            pub const cpu_hz = clocks.rates.cpu;

            pub fn cycles() u32 {
                return clocks.cycles();
            }
        };

        const Registers = struct {
            pub fn lock(_: Registers) mz.interrupt.CriticalSection {
                return mz.interrupt.enter_critical_section();
            }

            pub fn data_ready(_: Registers) bool {
                return @backingInt(@field(reg.STATUS.read(), rx_ready)) != 0;
            }

            pub fn overrun(_: Registers) bool {
                return @backingInt(reg.IF.read().RXOF) != 0;
            }

            pub fn clear_overrun(_: Registers) void {
                hal.write_alias_bits(&reg.IF, .clear, &.{"RXOF"});
            }

            pub fn pop(_: Registers, comptime kind: state.Ip) receive.Frame {
                if (kind == .usart) {
                    const frame = reg.RXDATAX.read();
                    return .{
                        .data = @truncate(@backingInt(frame.RXDATA)),
                        .parity = @backingInt(frame.PERR) != 0,
                        .framing = @backingInt(frame.FERR) != 0,
                    };
                }
                return state.eusart_frame(@backingInt(reg.RXDATA.read().RXDATA));
            }

            pub fn ack_rx(_: Registers, comptime kind: state.Ip) void {
                hal.write_alias_bits(&reg.IF, .clear, if (kind == .usart)
                    &.{ "PERR", "FERR" }
                else
                    &.{ "RXFL", "PERR", "FERR" });
            }

            pub fn pend_rx(_: Registers) void {
                irq.set_pending(rx_vector);
            }

            pub fn feed(_: Registers, enabled: bool) void {
                hal.write_alias_bits(&reg.IEN, if (enabled) .set else .clear, &.{tx_space});
            }

            pub fn space(_: Registers) bool {
                return @backingInt(@field(reg.STATUS.read(), tx_space)) != 0;
            }

            pub fn clear_completion(_: Registers) void {
                hal.write_alias_bits(&reg.IF, .clear, &.{"TXC"});
            }

            pub fn push(_: Registers, byte: u8) void {
                reg.TXDATA.write(hal.register_value(&reg.TXDATA, .{ .TXDATA = byte }));
            }

            pub fn ack_tx(_: Registers) void {
                hal.write_alias_bits(&reg.IF, .clear, &.{"TXFL"});
            }

            pub fn pend_tx(_: Registers) void {
                irq.set_pending(tx_vector);
            }

            pub fn complete(_: Registers) bool {
                return @backingInt(reg.IF.read().TXC) != 0 and @backingInt(reg.STATUS.read().TXC) != 0;
            }
        };
    };
}

/// Read under the caller's interrupt mask, alongside the hardware TX status.
pub fn tx_queued(comptime instance: Instance) bool {
    const queues = @field(owners, @tagName(instance)).queues orelse return false;
    return queues.tx.len != 0;
}
