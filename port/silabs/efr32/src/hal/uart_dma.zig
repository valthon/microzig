//! Foreground 8N1 EUSART0. Claim the pins, route and channels in HAL_Options.
const baud_config = @import("clocks/uart_baud.zig");

// EUSART0 is shared across all pin specializations in one foreground context.
var claimed = false;
const mz = @import("microzig");
const hal = @import("../hal.zig");
const clocks = hal.clocks;
const Pin = hal.gpio.Pin;
const ldma = @import("ldma.zig");
const eusart = @import("eusart_sequence.zig");
const state = @import("uart_dma_state.zig");
const reg = mz.chip.peripherals.EUSART0;
const route = &mz.chip.peripherals.GPIO.EUSARTROUTE[0];
const dma = mz.chip.peripherals.LDMA;
const io = ldma.Registers{};

pub const Instance = enum { eusart0 };
pub const Channels = struct { rx: u3 = 2, tx: u3 = 3 };

pub fn resources(comptime instance: Instance, comptime tx: Pin, comptime rx: Pin, comptime channels: Channels) []const hal.ownership.Resource {
    _ = instance;
    if (channels.rx != 2 or channels.tx != 3) @compileError("EUSART0 DMA requires LDMA channel 2 for RX and 3 for TX");
    return hal.uart_buffered.resources(.eusart0, tx, rx) ++ &[_]hal.ownership.Resource{ .{ .dma_channel = channels.rx }, .{ .dma_channel = channels.tx } };
}

// DWT counts CPU cycles. At the slowest CPU rate the wait is 10 ms,
// at the fastest FSRCO rate it still exceeds 8 ms (DS Table 4.28).
fn wait_limit() clocks.Deadline {
    const slow = comptime clocks.pclk_tolerance.minimum(clocks.rates.cpu);
    return .{ .start = clocks.cycles(), .budget = @intCast(slow / 100) };
}

pub fn DmaUart(comptime instance: Instance, comptime tx: Pin, comptime rx: Pin, comptime channels: Channels) type {
    comptime {
        _ = resources(instance, tx, rx, channels);
        // clocks/plan.zig, DS Tables 4.25 and 4.28. FSRCO is worst
        // at -14%/+6%. TIMER1 and the CPU can use different sources.
        const worst = @import("clocks/plan.zig").tolerance(.fsrco);
        if (@max(worst.low_ppm, worst.high_ppm) >= 250_000)
            @compileError("DmaUart requires clock tolerance below 25 percent");
        for (.{ clocks.timer_tolerance, clocks.pclk_tolerance, worst }) |tol| {
            if (tol.low_ppm > 140_000 or tol.high_ppm > 60_000)
                @compileError("DmaUart timing budget requires clocks within -14% to +6%");
        }
        if (hal.options.time_base != .timer1) @compileError("DmaUart requires TIMER1 time");
    }
    const r = @as(u8, 1) << channels.rx;
    const t = @as(u8, 1) << channels.tx;
    return state.Port(struct {
        const Self = @This();

        pub fn now(_: Self) u64 {
            return hal.time.get_time_since_boot();
        }

        pub fn check_ram(_: Self, bytes: []const u8) void {
            // EFR32MG24B220 main SRAM (RM Fig. 3.1, DS §1).
            const addr = @intFromPtr(bytes.ptr);
            if (addr < 0x2000_0000 or addr >= 0x2004_0000 or bytes.len > 0x2004_0000 - addr) @panic("DMA UART requires SRAM");
        }

        pub fn owner(_: Self) *bool {
            return &claimed;
        }

        pub fn select(_: Self, baud: u32) error{InvalidBaud}!baud_config.Baud {
            const kernel = clocks.kernel_clock(.eusart0);
            return baud_config.select(kernel.source_hz, kernel.tolerance.low_ppm, kernel.tolerance.high_ppm, baud, 20000) orelse error.InvalidBaud;
        }

        pub fn prepare(_: Self) error{Timeout}!void {
            ldma.init();
            ldma.stop(io, r | t, wait_limit()) catch {};
            clocks.enable(.eusart0);
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{}));
            try eusart.disable(reg, wait_limit());
            clocks.select_kernel_clock(.eusart0);
            tx.output(true);
            rx.input();
            route.TXROUTE.write(hal.register_value(&route.TXROUTE, .{ .PORT = @backingInt(tx.port), .PIN = tx.index }));
            route.RXROUTE.write(hal.register_value(&route.RXROUTE, .{ .PORT = @backingInt(rx.port), .PIN = rx.index }));
            // A routed TX pin is low while the block is off, which a receiver takes for an octet.
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{ .RXPEN = 1 }));
            try eusart.reset(reg, wait_limit());
        }

        pub fn enable(_: Self, divider: u20) error{Timeout}!void {
            try eusart.enable(reg, divider, wait_limit());
            hal.write_alias_bits(&route.ROUTEEN, .set, &.{"TXPEN"});
        }

        pub fn disable(_: Self) void {
            hal.write_alias_bits(&route.ROUTEEN, .clear, &.{"TXPEN"});
            eusart.disable(reg, wait_limit()) catch hal.power.request_reset();
        }

        pub fn close(_: Self) void {
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{}));
            // Without a pull-up the released line falls, and a receiver sees a start bit.
            tx.input_pull(.up);
            rx.disable();
            clocks.disable(.eusart0);
        }

        pub fn barrier(_: Self) void {
            io.barrier();
        }

        pub fn copy(_: Self, dest: []u8, src: []const u8) void {
            @memcpy(dest, src);
        }

        fn start(comptime channel: u3, desc: ldma.Descriptor, reload: ?*[4]u32) void {
            // init and stop leave the channel detached with requests blocked.
            const mask = @as(u8, 1) << channel;
            io.configure(channel, desc, reload);
            io.barrier();
            io.select(channel, .eusart0, desc.tx);
            io.enable(mask);
            io.admit(mask);
        }

        pub fn arm(_: Self, ring: *[2048]u8, descriptor: *[4]u32) void {
            start(channels.rx, .{ .src = @intFromPtr(&reg.RXDATA), .dst = @intFromPtr(ring), .count = ring.len - 1, .request = .eusart0 }, descriptor);
        }

        pub fn transmit(_: Self, bytes: []const u8) void {
            start(channels.tx, .{ .src = @intFromPtr(bytes.ptr), .dst = @intFromPtr(&reg.TXDATA), .count = @intCast(bytes.len - 1), .request = .eusart0, .tx = true }, null);
        }

        pub fn destination(_: Self, ring: *[2048]u8) usize {
            const offset = @backingInt(dma.CH[channels.rx].DST.read().DSTADDR) -% @intFromPtr(ring);
            if (offset > ring.len) @panic("DMA UART destination outside RX ring");
            return offset;
        }

        pub fn flags(_: Self) struct { rx: bool, tx: bool, fault: bool } {
            const f = io.flags();
            return .{ .rx = f.done & r != 0, .tx = f.done & t != 0, .fault = f.fault };
        }

        pub fn errors(_: Self) struct { overrun: bool, bad: bool } {
            const f = reg.IF.read();
            return .{ .overrun = @backingInt(f.RXOF) != 0, .bad = @backingInt(f.FERR) != 0 or @backingInt(f.PERR) != 0 };
        }

        pub fn clear_errors(_: Self) void {
            hal.write_alias_bits(&reg.IF, .clear, &.{ "RXOF", "FERR", "PERR" });
        }

        pub fn clear_done(_: Self) void {
            hal.write_alias(&dma.IF, .clear, r);
        }

        pub fn complete(_: Self) bool {
            return @backingInt(reg.STATUS.read().TXC) != 0;
        }

        pub fn stop(_: Self, read: bool, write: bool) bool {
            const mask = (if (read) r else 0) | (if (write) t else 0);
            ldma.stop(io, mask, wait_limit()) catch return true;
            return false;
        }

        pub fn status(_: Self) bool {
            return @backingInt(reg.STATUS.read().RXFL) != 0;
        }

        pub fn pop(_: Self) void {
            _ = reg.RXDATA.read();
        }

        pub fn clear_underflow(_: Self) void {
            hal.write_alias_bits(&reg.IF, .clear, &.{"RXUF"});
        }

        // RM §§21.3.2.5.1, 21.5.15: keep EN and RX live throughout.
        pub fn command(_: Self, comptime cmd: anytype) void {
            switch (cmd) {
                .off => reg.CMD.write(hal.register_value(&reg.CMD, .{ .TXDIS = 1 })),
                .clear => reg.CMD.write(hal.register_value(&reg.CMD, .{ .CLEARTX = 1 })),
                .on => reg.CMD.write(hal.register_value(&reg.CMD, .{ .TXEN = 1 })),
                else => @compileError("invalid TX command"),
            }
        }

        pub fn wait_command(_: Self, comptime cmd: anytype) void {
            const limit = wait_limit();
            if (!eusart.wait_bits(&reg.SYNCBUSY, &.{ "TXDIS", "TXEN", "RXEN", "RXDIS" }, false, limit) or
                !eusart.wait_bits(&reg.STATUS, &.{"CLEARTXBUSY"}, false, limit)) hal.power.request_reset();
            if (cmd == .off or cmd == .on) {
                if (!eusart.wait_bits(&reg.STATUS, &.{"TXENS"}, cmd == .on, limit)) hal.power.request_reset();
            }
        }

        pub fn pause_tx(_: Self, us: u32) void {
            // A callback counts toward the two-octet pause.
            // As in SPI, the iteration count covers a stopped cycle counter.
            const cycles = clocks.minimum_cpu_cycles(us) orelse @panic("DMA UART octet time out of range");
            const end = clocks.Deadline{ .start = clocks.cycles(), .budget = cycles };
            for (0..cycles) |_| if (end.expired()) break;
        }
    });
}
