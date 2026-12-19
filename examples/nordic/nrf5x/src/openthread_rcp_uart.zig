//! UARTE transport for the XIAO's TX/RX pins (xiao_nrf52840_sense.zig).
const microzig = @import("microzig");
const Transport = @import("openthread").Rcp.Transport;
const nrf = microzig.hal;
const board = microzig.board;
const regs = microzig.chip.peripherals.UARTE0;

pub const Link = struct {
    // 8N1 at 460800 fills a 512-byte DMA buffer in 11.11 ms.
    const idle_us = 150;
    const stop_timeout_us = 1_000;
    const rx_size = 512;
    const RxPhase = enum { active, stopping, flushing };
    const TxPhase = enum { idle, active, stopping };

    rx: [2][rx_size]u8 = undefined,
    slot: u1 = 0,
    next_armed: bool = false,
    ring: [2048]u8 = undefined,
    head: usize = 0,
    len: usize = 0,
    rx_phase: RxPhase = .active,
    rx_progress: ?u64 = null,
    rx_discarding: bool = false,
    rx_deadline: u64 = 0,
    flags_due: u2 = 0,

    tx: [128]u8 = undefined,
    remaining: []const u8 = &.{},
    tx_phase: TxPhase = .idle,
    tx_deadline: u64 = 0,

    pub fn init(self: *Link) void {
        self.* = .{};
        board.uart_tx.put(1);
        board.uart_tx.set_direction(.out);
        board.uart_rx.set_direction(.in);
        board.uart_rx.set_input_buffer(.connect);
        board.uart_rx.set_pull(.up);
        // nRF52840 PS v1.11, UARTE, Pin configuration and EasyDMA.
        regs.ENABLE.write(.{ .ENABLE = .Disabled });
        regs.PSEL.TXD.write(.{ .PIN = board.uart_tx.index(), .PORT = board.uart_tx.port(), .CONNECT = .Connected });
        regs.PSEL.RXD.write(.{ .PIN = board.uart_rx.index(), .PORT = board.uart_rx.port(), .CONNECT = .Connected });
        regs.PSEL.CTS.write(.{ .CONNECT = .Disconnected });
        regs.PSEL.RTS.write(.{ .CONNECT = .Disconnected });
        regs.CONFIG.write(.{ .HWFC = .Disabled, .PARITY = .Excluded });
        regs.BAUDRATE.write(.{ .BAUDRATE = .Baud460800 });
        regs.ERRORSRC.write_raw(regs.ERRORSRC.raw);
        regs.EVENTS_ERROR.write_raw(0);
        regs.ENABLE.write(.{ .ENABLE = .Enabled });
        self.start_rx(regs);
        const started = nrf.time.get_time_since_boot().to_us();
        while (regs.EVENTS_RXSTARTED.raw == 0) {
            if (nrf.time.get_time_since_boot().to_us() - started >= stop_timeout_us)
                @panic("UARTE RX start timed out");
        }
        self.arm_next_rx(regs);
    }

    pub fn transport(self: *Link) Transport {
        return .{ .context = self, .always_open = true, .vtable = &.{
            .poll = poll,
            .send = send,
            .sent = sent,
            .abort = abort,
            .receive = receive,
            .dtr = dtr,
            .dtr_drops = zero,
            .session = zero,
        } };
    }

    fn cast(ptr: *anyopaque) *Link {
        return @ptrCast(@alignCast(ptr));
    }

    fn start_rx(self: *Link, comptime uart: anytype) void {
        uart.SHORTS.write(.{ .ENDRX_STARTRX = .Disabled });
        self.next_armed = false;
        uart.EVENTS_ENDRX.write_raw(0);
        uart.EVENTS_RXSTARTED.write_raw(0);
        uart.EVENTS_RXDRDY.write_raw(0);
        self.set_rx_buffer(uart, self.slot);
        uart.TASKS_STARTRX.write_raw(1);
        self.rx_phase = .active;
        self.rx_progress = null;
    }

    fn set_rx_buffer(self: *Link, comptime uart: anytype, slot: u1) void {
        uart.RXD.PTR.write(.{ .PTR = @intFromPtr(&self.rx[slot]) });
        uart.RXD.MAXCNT.write(.{ .MAXCNT = rx_size });
    }

    fn arm_next_rx(self: *Link, comptime uart: anytype) void {
        // nRF52840 PS v1.11, UARTE, EasyDMA and SHORTS. RXSTARTED
        // releases the double-buffered pointer for the next transfer.
        uart.EVENTS_RXSTARTED.write_raw(0);
        self.set_rx_buffer(uart, self.slot ^ 1);
        uart.SHORTS.write(.{ .ENDRX_STARTRX = .Enabled });
        self.next_armed = true;
    }

    fn stop_rx(self: *Link, comptime uart: anytype, now: u64) void {
        uart.SHORTS.write(.{ .ENDRX_STARTRX = .Disabled });
        uart.EVENTS_RXTO.write_raw(0);
        uart.TASKS_STOPRX.write_raw(1);
        self.rx_phase = .stopping;
        self.rx_deadline = now + stop_timeout_us;
    }

    fn discard_rx(self: *Link) void {
        self.len = 0;
        self.flags_due = 2;
    }

    fn push(self: *Link, slot: u1, count: usize) void {
        if (self.rx_discarding) return;
        if (count > self.ring.len - self.len) {
            self.discard_rx();
            return;
        }
        for (self.rx[slot][0..count]) |byte| {
            self.ring[(self.head + self.len) % self.ring.len] = byte;
            self.len += 1;
        }
    }

    fn poll_rx(self: *Link, comptime uart: anytype, now: u64) void {
        // nRF52840 PS v1.11, UARTE, Reception. Only ENDRX or RXTO
        // makes AMOUNT and the DMA buffer available to the CPU.
        if (uart.EVENTS_ERROR.raw != 0) {
            uart.EVENTS_ERROR.write_raw(0);
            uart.ERRORSRC.write_raw(uart.ERRORSRC.raw);
            self.discard_rx();
            if (self.rx_phase == .active) self.stop_rx(uart, now);
        }
        switch (self.rx_phase) {
            .active => {
                if (uart.EVENTS_ENDRX.raw != 0) {
                    const slot = self.slot;
                    self.slot ^= 1;
                    uart.EVENTS_ENDRX.write_raw(0);
                    if (self.next_armed) {
                        // The shortcut already started the alternate buffer.
                        self.next_armed = false;
                    } else self.start_rx(uart);
                    self.push(slot, rx_size);
                    self.rx_progress = now;
                }
                if (!self.next_armed and uart.EVENTS_RXSTARTED.raw != 0) self.arm_next_rx(uart);
                if (uart.EVENTS_RXDRDY.raw != 0) {
                    uart.EVENTS_RXDRDY.write_raw(0);
                    self.rx_progress = now;
                } else if (self.rx_progress) |last| {
                    if (now - last >= idle_us) self.stop_rx(uart, now);
                }
            },
            .stopping => {
                if (uart.EVENTS_RXTO.raw == 0) {
                    if (now >= self.rx_deadline) @panic("UARTE RX stop timed out");
                    return;
                }
                // ENDRX may have taken the shortcut just before STOPRX
                // disabled it. RXSTARTED distinguishes that handoff.
                if (self.next_armed and uart.EVENTS_RXSTARTED.raw != 0) {
                    self.push(self.slot, rx_size);
                    self.slot ^= 1;
                }
                const count = uart.RXD.AMOUNT.read().AMOUNT;
                const slot = self.slot;
                self.slot ^= 1;
                self.set_rx_buffer(uart, self.slot);
                uart.EVENTS_ENDRX.write_raw(0);
                uart.EVENTS_RXSTARTED.write_raw(0);
                uart.TASKS_FLUSHRX.write_raw(1);
                self.rx_phase = .flushing;
                self.rx_deadline = now + stop_timeout_us;
                self.push(slot, count);
            },
            .flushing => {
                if (uart.EVENTS_ENDRX.raw == 0) {
                    if (now >= self.rx_deadline) @panic("UARTE RX flush timed out");
                    return;
                }
                // nrfx_uarte.c rx_flush: an empty FIFO can leave AMOUNT stale.
                // RXSTARTED marks a flush that transferred bytes (nRF52840 PS
                // v1.11, UARTE, Reception and EasyDMA).
                const count = if (uart.EVENTS_RXSTARTED.raw != 0) uart.RXD.AMOUNT.read().AMOUNT else 0;
                const slot = self.slot;
                self.slot ^= 1;
                self.start_rx(uart);
                self.push(slot, count);
                self.rx_discarding = false;
            },
        }
    }

    fn poll(ptr: *anyopaque) void {
        const self = cast(ptr);
        const now = nrf.time.get_time_since_boot().to_us();
        self.poll_rx(regs, now);
        // Restart after an idle gap before handing control to Spinel. In
        // particular, a PHY_RSSI read must never delay an outstanding FLUSHRX.
        while (self.rx_phase != .active) self.poll_rx(regs, nrf.time.get_time_since_boot().to_us());
        if (self.tx_phase == .stopping) {
            if (regs.EVENTS_TXSTOPPED.raw != 0) {
                self.tx_phase = .idle;
            } else if (now >= self.tx_deadline) @panic("UARTE TX stop timed out");
        }
    }

    fn send(ptr: *anyopaque, bytes: []const u8) void {
        cast(ptr).remaining = bytes;
    }

    fn sent(ptr: *anyopaque) bool {
        const self = cast(ptr);
        switch (self.tx_phase) {
            .stopping => return false,
            .active => {
                if (regs.EVENTS_ENDTX.raw == 0) return false;
                self.tx_phase = .idle;
            },
            .idle => {},
        }
        if (self.remaining.len == 0) return true;
        const len = @min(self.remaining.len, self.tx.len);
        @memcpy(self.tx[0..len], self.remaining[0..len]);
        self.remaining = self.remaining[len..];
        regs.TXD.PTR.write(.{ .PTR = @intFromPtr(&self.tx) });
        regs.TXD.MAXCNT.write(.{ .MAXCNT = @intCast(len) });
        regs.EVENTS_ENDTX.write_raw(0);
        regs.TASKS_STARTTX.write_raw(1);
        self.tx_phase = .active;
        return false;
    }

    fn abort_rx(self: *Link, comptime uart: anytype, now: u64) void {
        self.discard_rx();
        self.rx_discarding = true;
        if (self.rx_phase == .active) self.stop_rx(uart, now);
    }

    fn abort(ptr: *anyopaque) void {
        const self = cast(ptr);
        self.remaining = &.{};
        self.abort_rx(regs, nrf.time.get_time_since_boot().to_us());
        while (self.rx_discarding) self.poll_rx(regs, nrf.time.get_time_since_boot().to_us());
        if (self.tx_phase == .active) {
            const now = nrf.time.get_time_since_boot().to_us();
            regs.EVENTS_TXSTOPPED.write_raw(0);
            regs.TASKS_STOPTX.write_raw(1);
            self.tx_phase = .stopping;
            self.tx_deadline = now + stop_timeout_us;
        }
    }

    fn receive(ptr: *anyopaque, buffer: []u8) usize {
        const self = cast(ptr);
        const marker = @min(@as(usize, self.flags_due), buffer.len);
        @memset(buffer[0..marker], 0x7e);
        self.flags_due -= @intCast(marker);
        var count: usize = 0;
        // Bound a foreground pass to one complete Spinel command. A literal
        // flag cannot occur in a frame body without HDLC escaping.
        for (buffer[marker..][0..@min(buffer.len - marker, self.len)]) |*byte| {
            byte.* = self.ring[self.head];
            self.head = (self.head + 1) % self.ring.len;
            count += 1;
            if (byte.* == 0x7e) break;
        }
        self.len -= count;
        return marker + count;
    }

    fn dtr(_: *anyopaque) bool {
        return true;
    }

    fn zero(_: *anyopaque) u32 {
        return 0;
    }
};

const Fixture = struct {
    const Raw = struct {
        raw: u32 = 0,
        fn write_raw(self: *Raw, value: u32) void {
            self.raw = value;
        }
        fn write(self: *Raw, value: anytype) void {
            self.raw = @intFromBool(value.ENDRX_STARTRX == .Enabled);
        }
    };
    const Register = struct {
        value: usize = 0,
        fn write(self: *Register, fields: anytype) void {
            self.value = if (@hasField(@TypeOf(fields), "PTR")) fields.PTR else fields.MAXCNT;
        }
        fn read(self: *Register) struct { AMOUNT: usize } {
            return .{ .AMOUNT = self.value };
        }
    };
    var uart: struct {
        SHORTS: Raw = .{},
        EVENTS_ENDRX: Raw = .{},
        EVENTS_RXDRDY: Raw = .{},
        EVENTS_RXTO: Raw = .{},
        EVENTS_RXSTARTED: Raw = .{},
        EVENTS_ERROR: Raw = .{},
        ERRORSRC: Raw = .{},
        TASKS_STARTRX: Raw = .{},
        TASKS_STOPRX: Raw = .{},
        TASKS_FLUSHRX: Raw = .{},
        RXD: struct { PTR: Register = .{}, MAXCNT: Register = .{}, AMOUNT: Register = .{} } = .{},
    } = .{};
    var active: ?[*]u8 = null;
    var offset: usize = 0;
    fn start() void {
        active = @ptrFromInt(uart.RXD.PTR.value);
        offset = 0;
        uart.EVENTS_RXSTARTED.raw = 1;
        uart.TASKS_STARTRX.raw = 0;
    }
    fn byte(value: u8) !void {
        const buffer = active orelse return error.RxFifoOverflow;
        buffer[offset] = value;
        offset += 1;
        uart.EVENTS_RXDRDY.raw = 1;
        if (offset == uart.RXD.MAXCNT.value) {
            uart.RXD.AMOUNT.value = offset;
            uart.EVENTS_ENDRX.raw = 1;
            if (uart.SHORTS.raw != 0) start() else active = null;
        }
    }
};

/// UARTE register fixture used by the RCP sequence tests.
pub const TestRx = struct {
    link: Link = .{},
    fifo: []const u8,

    pub fn buffer(self: *TestRx, reset: []const u8, stale: []const u8) !void {
        Fixture.uart = .{};
        const uart = &Fixture.uart;
        self.link.start_rx(uart);
        Fixture.start();
        self.link.poll_rx(uart, 0);
        for (reset) |byte| try Fixture.byte(byte);
        for (reset.len..Link.rx_size) |_| try Fixture.byte(0x7e);
        for (stale) |byte| try Fixture.byte(byte);
        self.link.poll_rx(uart, 100);
    }

    pub fn receive(ptr: *anyopaque, bytes: []u8) usize {
        const self: *TestRx = @ptrCast(@alignCast(ptr));
        return Link.receive(&self.link, bytes);
    }

    pub fn abort(ptr: *anyopaque) void {
        const self: *TestRx = @ptrCast(@alignCast(ptr));
        const uart = &Fixture.uart;
        self.link.abort_rx(uart, 110);
        uart.RXD.AMOUNT.value = Fixture.offset;
        uart.EVENTS_RXTO.raw = 1;
        self.link.poll_rx(uart, 120);
        @memcpy(self.link.rx[self.link.slot][0..self.fifo.len], self.fifo);
        uart.RXD.AMOUNT.value = self.fifo.len;
        uart.EVENTS_RXSTARTED.raw = 1;
        uart.EVENTS_ENDRX.raw = 1;
        self.link.poll_rx(uart, 130);
    }
};

fn read_test_stream(link: *Link, output: []u8) usize {
    var count: usize = 0;
    while (count < output.len) {
        const len = Link.receive(link, output[count..]);
        if (len == 0) break;
        count += len;
    }
    return count;
}

test "a short command after a full DMA buffer does not publish stale flush bytes" {
    const std = @import("std");
    const uart = &Fixture.uart;
    const short = [_]u8{ 0x7e, 0x81, 0x02, 0x01, 0x7e };

    for ([_]bool{ false, true }) |fifo_received| {
        Fixture.uart = .{};
        var link: Link = .{};
        link.start_rx(uart);
        Fixture.start();
        link.poll_rx(uart, 0);
        @memset(&link.rx[0], 0x42);
        uart.RXD.AMOUNT.value = link.rx[0].len;
        uart.EVENTS_ENDRX.raw = 1;
        Fixture.start();
        link.poll_rx(uart, 100);
        try std.testing.expectEqual(1, link.slot);

        link.rx[1][0..short.len].* = short;
        uart.EVENTS_RXDRDY.raw = 1;
        link.poll_rx(uart, 120);
        link.poll_rx(uart, 270);
        try std.testing.expectEqual(1, uart.TASKS_STOPRX.raw);
        uart.RXD.AMOUNT.value = short.len;
        uart.EVENTS_RXTO.raw = 1;
        link.poll_rx(uart, 280);
        try std.testing.expectEqual(1, uart.TASKS_FLUSHRX.raw);
        try std.testing.expectEqual(0, uart.EVENTS_RXSTARTED.raw);

        if (fifo_received) {
            link.rx[0][0] = 0x7e;
            uart.EVENTS_RXSTARTED.raw = 1;
            uart.RXD.AMOUNT.value = 1;
        }
        uart.EVENTS_ENDRX.raw = 1;
        link.poll_rx(uart, 300);

        var wire: [Link.rx_size + short.len + 2]u8 = undefined;
        const count = read_test_stream(&link, &wire);
        const boundary = link.rx[0].len;
        try std.testing.expectEqual(boundary + short.len + @intFromBool(fifo_received), count);
        try std.testing.expectEqualSlices(u8, &short, wire[boundary..][0..short.len]);
        if (fifo_received) try std.testing.expectEqual(0x7e, wire[count - 1]);
    }
}

test "continuous UART burst crosses three DMA buffers despite a stalled poll" {
    const std = @import("std");
    Fixture.uart = .{};
    var link: Link = .{};
    link.start_rx(&Fixture.uart);
    Fixture.start();
    link.poll_rx(&Fixture.uart, 0);
    const size = link.rx[0].len;
    var stream: [3 * Link.rx_size]u8 = undefined;
    const byte_us = 22;
    const stalled_bytes = 47;
    for (&stream, 0..) |*value, i| {
        value.* = @truncate(i *% 157 +% i / size);
        try Fixture.byte(value.*);
        if (i % size == stalled_bytes - 1 and i >= size)
            link.poll_rx(&Fixture.uart, (i + 1) * byte_us);
    }
    link.poll_rx(&Fixture.uart, stream.len * byte_us);
    var output: @TypeOf(stream) = undefined;
    try std.testing.expectEqual(stream.len, read_test_stream(&link, &output));
    try std.testing.expectEqual(0, link.len);
    try std.testing.expectEqualSlices(u8, &stream, &output);
}

test "idle stop retains both buffers if ENDRX took the shortcut first" {
    const std = @import("std");
    Fixture.uart = .{};
    var link: Link = .{};
    const uart = &Fixture.uart;
    link.start_rx(uart);
    Fixture.start();
    link.poll_rx(uart, 0);
    for (0..Link.rx_size) |_| try Fixture.byte(0x42);
    try Fixture.byte(0x81);
    // The shortcut won the race, but foreground has not processed ENDRX.
    link.stop_rx(uart, 100);
    uart.RXD.AMOUNT.value = 1;
    uart.EVENTS_RXTO.raw = 1;
    link.poll_rx(uart, 110);
    uart.EVENTS_ENDRX.raw = 1;
    link.poll_rx(uart, 120);

    var output: [Link.rx_size + 2]u8 = undefined;
    try std.testing.expectEqual(Link.rx_size + 1, read_test_stream(&link, &output));
    for (output[0..Link.rx_size]) |byte| try std.testing.expectEqual(0x42, byte);
    try std.testing.expectEqual(0x81, output[Link.rx_size]);
}

test "UART abort retires the alternate DMA buffer and FIFO" {
    const std = @import("std");
    Fixture.uart = .{};
    const uart = &Fixture.uart;
    var link: Link = .{};
    link.start_rx(uart);
    Fixture.start();
    link.poll_rx(uart, 0);
    for (0..Link.rx_size) |_| try Fixture.byte(0x42);
    link.poll_rx(uart, 100);
    try Fixture.byte(0x81);
    link.abort_rx(uart, 110);
    try std.testing.expectEqual(1, uart.TASKS_STOPRX.raw);
    uart.RXD.AMOUNT.value = 1;
    uart.EVENTS_RXTO.raw = 1;
    link.poll_rx(uart, 120);
    try std.testing.expectEqual(1, uart.TASKS_FLUSHRX.raw);
    link.rx[link.slot][0] = 0x82;
    uart.RXD.AMOUNT.value = 1;
    uart.EVENTS_RXSTARTED.raw = 1;
    uart.EVENTS_ENDRX.raw = 1;
    link.poll_rx(uart, 130);
    var output: [Link.rx_size + 2]u8 = undefined;
    try std.testing.expectEqual(2, read_test_stream(&link, &output));
    try std.testing.expectEqualSlices(u8, &.{ 0x7e, 0x7e }, output[0..2]);
    try std.testing.expectEqual(.active, link.rx_phase);
}
