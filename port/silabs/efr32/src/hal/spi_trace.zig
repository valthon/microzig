const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const mz = @import("microzig");
const hal = mz.hal;
const clocks = hal.clocks;
const m = &mz.model;
const p = mz.chip.peripherals;
const dma = p.LDMA;
const xbar = p.LDMAXBAR;
const serial = p.EUSART1;
const route = &p.GPIO.EUSARTROUTE[1];
const dout = &p.GPIO.P0.DOUT;
const ldma = @import("spi_ldma.zig");
const spi = @import("spi.zig");
const Bus = spi.Host(.eusart1, .{ .port = .a, .index = 2 }, .{ .port = .b, .index = 1 }, .{ .port = .b, .index = 2 });
const Device = Bus.Device(.{ .port = .a, .index = 6 });
const Other = Bus.Device(.{ .port = .a, .index = 7 });

const set = 0x1000;
const clear = 0x2000;
const barrier: mz.Access = .{ .kind = .barrier, .address = 0, .value = 0 };

fn write(reg: anytype, alias: usize, value: u32) mz.Access {
    return .{ .kind = .write, .address = @intFromPtr(reg) + alias, .value = value };
}

fn read(reg: anytype, value: u32) mz.Access {
    return .{ .kind = .read, .address = @intFromPtr(reg), .value = value };
}

fn expect_order(from: usize, wanted: []const mz.Access) !usize {
    var pos = from;
    for (wanted) |expected| {
        while (pos < m.len) : (pos += 1) {
            var observed = m.trace[pos];
            observed.cycle = 0;
            if (std.meta.eql(expected, observed)) break;
        }
        if (pos == m.len) {
            std.debug.print("Missing {s} at 0x{x} with value 0x{x}\n", .{ @tagName(expected.kind), expected.address, expected.value });
            return error.MissingRegisterAccess;
        }
        pos += 1;
    }
    return pos;
}

fn expect_exact(wanted: []const mz.Access) !void {
    try testing.expectEqual(wanted.len, m.len);
    _ = try expect_order(0, wanted);
}

test "LDMA initialization and Prepare publish exact pair descriptors before admission" {
    m.* = .{};
    ldma.init();
    _ = try expect_order(0, &.{
        write(&dma.EN, 0, 1),
        write(&dma.CTRL, 0, 4 << 24),
        write(&dma.IEN, 0, 0),
        write(&dma.REQDIS, set, 3),
        write(&dma.CHDIS, 0, 3),
    });
    const io: ldma.Registers = .{};
    for ([_]ldma.Request{ .usart0, .eusart0, .eusart1 }, [_]u32{ 0x40000, 0xf0000, 0x100000 }, [_]u32{ 2, 1, 1 }, [_]u32{ 0x03100120, 0x03900120, 0x03900120 }) |request, source, tx_signal, rx_control| {
        m.len = 0;
        m.seed(&dma.REQPEND, 3);
        m.dma_error = true;
        const limit = clocks.cpu_deadline(100);
        try ldma.prepare(io, ldma.pair, &.{
            .{ .src = 0x50000294, .dst = 0x20000200, .count = 18, .request = request },
            .{ .src = 0x20000100, .dst = 0x500002d4, .count = 18, .request = request, .tx = true },
        }, limit);
        try ldma.admit_pair(io, limit);
        const rx = &dma.CH[0];
        const tx = &dma.CH[1];
        // EFR32xG24 RM §§25.5, 25.7. The words are independent of the
        // generated field assignments in the driver.
        try expect_exact(&.{
            write(&dma.REQDIS, set, 3),
            write(&dma.REQCLEAR, 0, 3),
            write(&dma.CHDONE, clear, 3),
            write(&dma.IF, clear, 3),
            write(&rx.CFG, 0, 0),
            write(&rx.LOOP, 0, 0),
            write(&rx.CTRL, 0, rx_control),
            write(&rx.SRC, 0, 0x50000294),
            write(&rx.DST, 0, 0x20000200),
            write(&rx.LINK, 0, 0),
            write(&tx.CFG, 0, 0),
            write(&tx.LOOP, 0, 0),
            write(&tx.CTRL, 0, 0x30900120),
            write(&tx.SRC, 0, 0x20000100),
            write(&tx.DST, 0, 0x500002d4),
            write(&tx.LINK, 0, 0),
            barrier,
            write(&xbar.CH[0].REQSEL, 0, source),
            write(&xbar.CH[1].REQSEL, 0, source | tx_signal),
            write(&dma.CHEN, set, 3),
            write(&dma.REQDIS, clear, 1),
            write(&dma.REQDIS, clear, 2),
        });
        try testing.expectError(error.DmaFault, ldma.stop(io, 3, limit));
    }
}

test "LDMA Transfer uses both DONE bits and prioritizes ERROR and FIFO faults" {
    const Serial = struct {
        fifo_fault: bool = false,
        pub fn fault(self: @This()) bool {
            return self.fifo_fault;
        }
    };
    m.* = .{ .dma_flags = &.{ 2, 0x80000003 } };
    const io: ldma.Registers = .{};
    try testing.expectError(error.DmaFault, ldma.wait(io, Serial{}, 3, clocks.cpu_deadline(100)));
    try expect_exact(&.{ read(&dma.IF, 2), read(&dma.IF, 0x80000003) });
    m.len = 0;
    m.dma_flags = &.{3};
    try testing.expectError(error.FifoFault, ldma.wait(io, Serial{ .fifo_fault = true }, 3, clocks.cpu_deadline(100)));
    m.dma_flags = &.{1};
    try testing.expectError(error.Timeout, ldma.wait(io, Serial{}, 3, clocks.cpu_deadline(0)));
    m.dma_flags = &.{3};
    try ldma.wait(io, Serial{}, 3, clocks.cpu_deadline(0));
}

test "LDMA Stop observes both idle registers, detaches, judges late ERROR and drains requests" {
    m.* = .{
        .enabled_reads = &.{ 0, 1, 0 },
        .busy_reads = &.{ 2, 0, 0 },
        .pending_reads = &.{ 1, 0 },
        .dma_flags = &.{0x80000003},
    };
    try testing.expectError(error.DmaFault, ldma.stop(.{}, 3, clocks.cpu_deadline(100)));
    try expect_exact(&.{
        write(&dma.REQDIS, set, 3),
        write(&dma.CHDIS, 0, 3),
        read(&dma.CHSTATUS, 0),
        read(&dma.CHBUSY, 2),
        read(&dma.CHSTATUS, 1),
        read(&dma.CHBUSY, 0),
        read(&dma.CHSTATUS, 0),
        read(&dma.CHBUSY, 0),
        write(&xbar.CH[0].REQSEL, 0, 0),
        write(&xbar.CH[1].REQSEL, 0, 0),
        read(&dma.IF, 0x80000003),
        write(&dma.CHDONE, clear, 3),
        write(&dma.IF, clear, 0x80000003),
        write(&dma.REQCLEAR, 0, 3),
        read(&dma.REQPEND, 1),
        read(&dma.REQPEND, 0),
        barrier,
    });
}

test "LDMA Stop requests MCU reset for stuck busy, enabled or pending state" {
    // Run the noreturn reset path in a child so the test can observe it.
    for (0..3) |stuck| {
        m.* = .{ .expect_reset = true };
        switch (stuck) {
            0 => m.busy_reads = &.{ 1, 1 },
            1 => m.enabled_reads = &.{ 1, 1 },
            2 => m.pending_reads = &.{ 1, 1 },
            else => unreachable,
        }
        const pid = linux.fork();
        try testing.expect(linux.errno(pid) == .SUCCESS);
        if (pid == 0) {
            ldma.stop(.{}, 3, clocks.cpu_deadline(0)) catch linux.exit(1);
            linux.exit(0);
        }
        var status: i32 = undefined;
        try testing.expectEqual(pid, linux.waitpid(@intCast(pid), &status, 0));
        try testing.expectEqual(@as(i32, 99 << 8), status);
    }
}

const Fixture = struct {
    const address = 0x2000_0000;
    const page_size = 4096;
    bus: *Bus,

    fn map() !void {
        m.* = .{};
        const mapped = linux.mmap(@ptrFromInt(address), page_size, .{ .READ = true, .WRITE = true }, .{
            .TYPE = .PRIVATE,
            .FIXED_NOREPLACE = true,
            .ANONYMOUS = true,
        }, -1, 0);
        try testing.expectEqual(@as(usize, address), mapped);
    }

    fn unmap() void {
        if (linux.munmap(@ptrFromInt(address), page_size) != 0) @panic("SPI fixture unmap failed");
    }

    fn init(dma_ceiling: u32) !Fixture {
        try map();
        errdefer unmap();
        const bus: *Bus = @ptrFromInt(address);
        try bus.init(dma_ceiling);
        m.len = 0;
        return .{ .bus = bus };
    }

    fn close(self: Fixture) void {
        self.bus.deinit() catch @panic("SPI fixture left busy");
        unmap();
    }
};

test "SPI Connect programs mode, divider, idle latch and routes before timed selection" {
    const fixture = try Fixture.init(1_000_000);
    defer fixture.close();
    var device = try Device.init(fixture.bus, .{ .max_hz = 1_000_000, .mode = .mode3, .setup_us = 1_000 });
    try device.connect(clocks.cpu_deadline(2_000));
    defer device.disconnect();
    const after_assert = try expect_order(0, &.{
        write(&route.SCLKROUTE, 0, 0x20000),
        write(&route.TXROUTE, 0, 0x10001),
        write(&route.RXROUTE, 0, 0x20001),
        write(dout, set, 4),
        write(&serial.IEN, 0, 0),
        write(&serial.CFG0, 0, 0x401),
        write(&serial.CFG1, 0, 0),
        write(&serial.CFG2, 0, 0x15000007),
        write(&serial.FRAMECFG, 0, 0x1002),
        write(&serial.EN, 0, 1),
        write(&serial.CMD, 0, 5),
        write(&serial.IF, clear, 0xf1),
        write(&route.ROUTEEN, set, 0x1c),
        write(dout, clear, 0x40),
    });
    const asserted_at = m.trace[after_assert - 1].cycle;
    m.len = 0;
    try device.writev(&.{"x"}, clocks.cpu_deadline(100));
    const sent = try expect_order(0, &.{ write(&serial.IF, clear, 1), write(&serial.TXDATA, 0, 'x') });
    try testing.expect(m.trace[sent - 1].cycle - asserted_at >= 21_201);
}

test "SPI handle setup and retirement reject live selection without touching pins" {
    const fixture = try Fixture.init(0);
    defer fixture.close();
    const config: spi.Config = .{ .max_hz = 1_000_000 };
    var device = try Device.init(fixture.bus, config);
    var other = try Other.init(fixture.bus, config);
    var binding = try Device.Adapter.init(&device, 100);
    var other_binding = try Other.Adapter.init(&other, 100);
    try device.connect(clocks.cpu_deadline(100));
    defer device.disconnect();

    m.len = 0;
    try testing.expectError(error.DeviceBusy, Device.init(fixture.bus, config));
    try testing.expectError(error.DeviceBusy, Other.init(fixture.bus, config));
    try testing.expectError(error.DeviceBusy, Device.Adapter.init(&device, 100));
    try testing.expectError(error.DeviceBusy, Other.Adapter.init(&other, 100));
    try testing.expectError(error.DeviceBusy, binding.retire());
    try testing.expectError(error.DeviceBusy, other_binding.retire());
    try testing.expectError(error.DeviceBusy, other.connect(clocks.cpu_deadline(0)));
    try testing.expectError(error.DeviceBusy, fixture.bus.deinit());
    try testing.expectError(error.NotConnected, other.writev(&.{"x"}, clocks.cpu_deadline(100)));
    try testing.expectEqual(@as(usize, 0), m.len);
    device.disconnect();
    try binding.retire();
    try other_binding.retire();
    try testing.expectError(error.NotConnected, binding.datagram_device().write("x"));
}

test "SPI combined adapter consumes overlapping command across DMA stages and polling" {
    for ([_]u32{ 0, 1_000_000 }) |dma_ceiling| {
        const fixture = try Fixture.init(dma_ceiling);
        defer fixture.close();
        var device = try Device.init(fixture.bus, .{ .max_hz = 1_000_000 });
        var binding = try Device.Adapter.init(&device, 10_000);
        const datagram = binding.datagram_device();
        try datagram.connect();
        defer datagram.disconnect();
        var buffer: [300]u8 = undefined;
        for (&buffer, 0..) |*byte, i| byte.* = @truncate(i);
        const command = buffer;
        m.len = 0;
        try datagram.writev_then_readv(&.{ buffer[0..129], "", buffer[129..] }, &.{ buffer[5..10], buffer[10..13] });
        try testing.expectEqualSlices(u8, &command, m.wire[0..300]);
        try testing.expectEqualSlices(u8, &@as([8]u8, @splat(0xff)), m.wire[300..m.wire_len]);
        try testing.expectEqualSlices(u8, &@as([8]u8, @splat(0xa5)), buffer[5..13]);
        try testing.expectEqualSlices(u8, command[13..], buffer[13..]);
    }
}

fn expect_recovery(minimum_hold: u32) !void {
    const after_cut = try expect_order(0, &.{write(&route.ROUTEEN, clear, 8)});
    for (m.trace[0 .. after_cut - 1]) |access| {
        try testing.expect(access.kind != .write or access.address != @intFromPtr(&dma.CHDIS));
    }
    const after_release = try expect_order(after_cut, &.{
        write(&dma.REQDIS, set, 3),
        write(&dma.CHDIS, 0, 3),
        write(&xbar.CH[0].REQSEL, 0, 0),
        write(&xbar.CH[1].REQSEL, 0, 0),
        write(&dma.REQCLEAR, 0, 3),
        read(&dma.REQPEND, 0),
        barrier,
        write(dout, set, 0x40),
    });
    try testing.expect(m.trace[after_release - 1].cycle - m.trace[after_cut - 1].cycle >= minimum_hold);
    _ = try expect_order(after_release, &.{read(&serial.EN, 1)});
}

test "SPI I/O recovery cuts SCK before DMA stop and holds CS on fault and diagnostics" {
    const fixture = try Fixture.init(1_000_000);
    defer fixture.close();
    var device = try Device.init(fixture.bus, .{ .max_hz = 1_000_000, .hold_us = 1_000 });
    defer device.disconnect();
    try device.connect(clocks.cpu_deadline(100));
    m.len = 0;
    m.dma_error = true;
    try testing.expectError(error.DmaFault, device.writev(&.{&@as([17]u8, @splat(0xff))}, clocks.cpu_deadline(100)));
    try expect_recovery(21_201);
    try testing.expect(fixture.bus.healthy);
    try testing.expectError(error.NotConnected, device.writev(&.{"x"}, clocks.cpu_deadline(100)));
    device.disconnect();

    try device.connect(clocks.cpu_deadline(100));
    m.len = 0;
    m.rx_stalled = true;
    m.cycle_step = 16;
    try testing.expectError(error.Timeout, device.check_stale_request(clocks.cpu_deadline(100)));
    try expect_recovery(21_201);
    try testing.expectError(error.NotConnected, device.writev(&.{"x"}, clocks.cpu_deadline(100)));
}

test "SPI waits for shifter after DMA and disconnect holds CS exactly once" {
    const fixture = try Fixture.init(1_000_000);
    defer fixture.close();
    var device = try Device.init(fixture.bus, .{ .max_hz = 1_000_000, .hold_us = 1_000 });
    defer device.disconnect();
    try device.connect(clocks.cpu_deadline(100));
    m.len = 0;
    m.shifter_delay = 2;
    try device.writev(&.{&@as([17]u8, @splat(0xff))}, clocks.cpu_deadline(100));
    const stopped = try expect_order(0, &.{
        write(&serial.IF, clear, 1),
        write(&dma.REQDIS, clear, 2),
        read(&dma.IF, 3),
        read(&serial.STATUS, 0x43),
        read(&serial.STATUS, 0x43),
        read(&serial.STATUS, 0x63),
        write(&dma.REQDIS, set, 3),
        barrier,
    });
    const start = m.now;
    device.disconnect();
    const released = try expect_order(stopped, &.{write(dout, set, 0x40)});
    try testing.expect(m.trace[released - 1].cycle - start >= 21_201);
    const len = m.len;
    device.disconnect();
    try testing.expectEqual(len, m.len);

    try device.connect(clocks.cpu_deadline(100));
    m.len = 0;
    m.shifter_delay = 100;
    try testing.expectError(error.Timeout, device.writev(&.{&@as([17]u8, @splat(0xff))}, clocks.cpu_deadline(4)));
    try expect_recovery(21_201);
}

test "SPI deinit retries reset before releasing routes, pins and clock" {
    const fixture = try Fixture.init(0);
    defer Fixture.unmap();
    var device = try Device.init(fixture.bus, .{ .max_hz = 1_000_000 });
    try device.connect(clocks.cpu_deadline(100));
    m.len = 0;
    try testing.expectError(error.Timeout, device.inject_shift_timeout(0, clocks.cpu_deadline(100)));
    try expect_recovery(0);
    try testing.expect(!fixture.bus.healthy);
    device.disconnect();

    m.len = 0;
    m.reset_stalled = true;
    m.cycle_step = 1000;
    try testing.expectError(error.ResetTimeout, fixture.bus.deinit());
    try testing.expect(!fixture.bus.healthy);
    for (m.trace[0..m.len]) |access| {
        try testing.expect(access.kind != .write or access.address != @intFromPtr(&route.ROUTEEN));
    }

    m.len = 0;
    m.reset_stalled = false;
    try fixture.bus.deinit();
    const phase_set = write(&serial.CFG2, set, 4);
    const phase_clear = write(&serial.CFG2, clear, 4);
    _ = try expect_order(0, &.{
        write(&route.ROUTEEN, clear, 8),
        write(&serial.CMD, 0, 10),
        write(&serial.EN, 0, 0),
        phase_set,
        phase_clear,
        phase_set,
        phase_clear,
        phase_set,
        phase_clear,
        phase_set,
        phase_clear,
        write(&route.ROUTEEN, 0, 0),
        write(&p.CMU.CLKEN1, clear, @bitCast(hal.register_value(&p.CMU.CLKEN1, .{ .EUSART1 = 1 }))),
    });
    try testing.expectError(error.NotConnected, fixture.bus.deinit());
}

test "LDMA software copy selects NONE and uses SWREQ with byte and word descriptors" {
    const fixture = try Fixture.init(0);
    try fixture.bus.deinit();
    defer Fixture.unmap();
    const addr = Fixture.address + 2048;
    inline for (.{ u8, u32 }, .{ @as(u32, 0x00300020), @as(u32, 0x08300020) }) |T, ctrl| {
        const src: *[3]T = @ptrFromInt(addr);
        const dst: *[3]T = @ptrFromInt(addr + 64);
        src.* = .{ 0x12, 0x34, 0x56 };
        dst.* = @splat(0);
        m.len = 0;
        try spi.check_dma_copy(T, src, dst, clocks.cpu_deadline(100));
        try testing.expectEqual(src.*, dst.*);
        _ = try expect_order(0, &.{
            write(&dma.CH[0].CTRL, 0, ctrl),
            write(&dma.CH[0].SRC, 0, addr),
            write(&dma.CH[0].DST, 0, addr + 64),
            write(&dma.CH[0].LINK, 0, 0),
            barrier,
            write(&xbar.CH[0].REQSEL, 0, 0),
            write(&dma.CHEN, set, 1),
            write(&dma.SWREQ, 0, 1),
            read(&dma.IF, 1),
            write(&dma.CHDIS, 0, 1),
        });
    }
}

test "SPI stale diagnostic drains RX before replacement and waits before fresh TX" {
    const fixture = try Fixture.init(1_000_000);
    defer fixture.close();
    var device = try Device.init(fixture.bus, .{ .max_hz = 1_000_000 });
    defer device.disconnect();
    try device.connect(clocks.cpu_deadline(100));

    m.len = 0;
    m.replies = "SF";
    try testing.expect(try device.check_stale_request(clocks.cpu_deadline(100)));
    const admitted = try expect_order(0, &.{
        write(&dma.REQDIS, set, 1),
        write(&serial.TXDATA, 0, 0xff),
        write(&dma.CHDIS, 0, 1),
        write(&xbar.CH[0].REQSEL, 0, 0),
        write(&dma.REQCLEAR, 0, 1),
        read(&dma.REQPEND, 0),
        read(&serial.RXDATA, 'S'),
        write(&dma.REQCLEAR, 0, 3),
        write(&xbar.CH[0].REQSEL, 0, 0x100000),
        write(&dma.REQDIS, clear, 1),
    });
    const tx = try expect_order(admitted, &.{
        barrier,
        read(&dma.IF, 0),
        read(&dma.CH[0].CTRL, 0x03900000),
        write(&serial.IF, clear, 1),
        write(&dma.REQDIS, clear, 2),
    });
    try testing.expect(m.trace[tx - 1].cycle - m.trace[admitted - 1].cycle >= 213);
    try testing.expect(device.asserted);
    device.disconnect();

    try device.connect(clocks.cpu_deadline(100));
    m.len = 0;
    m.wire_len = 0;
    m.replies = "SF";
    m.dma_flags = &.{ 0, 0x80000000 };
    try testing.expectError(error.DmaFault, device.check_stale_request(clocks.cpu_deadline(100)));
    _ = try expect_order(0, &.{
        write(&dma.REQDIS, clear, 1),
        read(&dma.IF, 0x80000000),
        write(&route.ROUTEEN, clear, 8),
        write(&dma.CHDIS, 0, 3),
        write(dout, set, 0x40),
    });
    try testing.expectEqualSlices(u8, &.{0xff}, m.wire[0..m.wire_len]);
}

test "SPI failed Connect holds and clears CS before allowing another selection" {
    const fixture = try Fixture.init(0);
    defer fixture.close();
    var device = try Device.init(fixture.bus, .{ .max_hz = 1_000_000, .setup_us = 200, .hold_us = 10 });
    try testing.expectError(error.Timeout, device.connect(clocks.cpu_deadline(100)));
    const selected = try expect_order(0, &.{ write(&route.ROUTEEN, set, 0x1c), write(dout, clear, 0x40) });
    const cut = try expect_order(selected, &.{write(&route.ROUTEEN, clear, 8)});
    const released = try expect_order(cut, &.{write(dout, set, 0x40)});
    try testing.expect(m.trace[released - 1].cycle - m.trace[cut - 1].cycle >= 213);
    try testing.expect(!device.asserted);
    try testing.expectEqual(@as(?*anyopaque, null), fixture.bus.selected);
    try device.connect(clocks.cpu_deadline(400));
    device.disconnect();
}

test "SPI Connect configures legacy USART and selects EUSART0 kernel clock" {
    inline for (.{ spi.Instance.usart0, spi.Instance.eusart0 }) |instance| {
        try Fixture.map();
        defer Fixture.unmap();
        const PortBus = spi.Host(instance, .{ .port = .a, .index = 2 }, .{ .port = .b, .index = 1 }, .{ .port = .b, .index = 2 });
        const PortDevice = PortBus.Device(.{ .port = .a, .index = 6 });
        const bus: *PortBus = @ptrFromInt(Fixture.address);
        try bus.init(0);
        defer bus.deinit() catch @panic("SPI fixture left busy");
        var device = try PortDevice.init(bus, .{ .max_hz = 1_000_000, .mode = .mode1, .active_high = true });
        m.len = 0;
        try device.connect(clocks.cpu_deadline(100));
        defer device.disconnect();
        if (instance == .usart0) {
            const regs = p.USART0;
            _ = try expect_order(0, &.{
                write(&regs.IEN, 0, 0),
                write(&regs.EN, 0, 1),
                write(&regs.CTRL, 0, 0x601),
                write(&regs.CTRLX, 0, 0),
                write(&regs.TIMING, 0, 0),
                write(&regs.FRAME, 0, 5),
                write(&regs.CLKDIV, 0, 0x9a0),
                write(&regs.CMD, 0, 0x15),
                write(&regs.IF, clear, 0xf1),
                write(&p.GPIO.USARTROUTE[0].ROUTEEN, set, 0x1c),
                write(dout, set, 0x40),
            });
        } else {
            const regs = p.EUSART0;
            _ = try expect_order(0, &.{
                write(&p.CMU.EUSART0CLKCTRL, 0, 1),
                write(&regs.CFG0, 0, 0x401),
                write(&regs.CFG1, 0, 0),
                write(&regs.CFG2, 0, 0x15000005),
                write(&regs.FRAMECFG, 0, 0x1002),
                write(&p.GPIO.EUSARTROUTE[0].ROUTEEN, set, 0x1c),
                write(dout, set, 0x40),
            });
        }
    }
}

test "LDMA UART self-link and stop preserve the SPI pair" {
    try Fixture.map();
    defer Fixture.unmap();
    const shared = @import("ldma.zig");
    const io = shared.Registers{};
    const words: *[4]u32 = @ptrFromInt(Fixture.address);
    m.seed(&dma.CHSTATUS, 3);
    m.seed(&dma.IF, 3);
    m.seed(&xbar.CH[0].REQSEL, 0xf0000);
    shared.init();
    try shared.stop(io, 12, clocks.cpu_deadline(10_000));
    io.configure(2, .{ .src = @intFromPtr(&p.EUSART0.RXDATA), .dst = Fixture.address + 16, .count = 2047, .request = .eusart0 }, words);
    // RM §§25.3.7.1, 25.7.25–28: absolute self-link, byte, fixed
    // source, one per full request, IF.DONE at every descriptor.
    try testing.expectEqual([4]u32{ 0x03907ff0, @intFromPtr(&p.EUSART0.RXDATA), 0x20000010, 0x20000002 }, words.*);
    try testing.expectEqual(words[3], @as(u32, @bitCast(dma.CH[2].LINK.read())));
    io.enable(12);
    m.seed(&dma.IF, 15);
    try testing.expectEqual(15, io.flags().done);
    try shared.stop(io, 12, clocks.cpu_deadline(100));
    try testing.expectEqual(3, io.flags().done);
    try testing.expectEqual(3, @backingInt(dma.CHSTATUS.read().CHSTATUS));
    try testing.expectEqual(0xf0000, @as(u32, @bitCast(xbar.CH[0].REQSEL.read())));
    try testing.expectEqual(0, @as(u32, @bitCast(xbar.CH[2].REQSEL.read())));
    try testing.expectEqual(0, @as(u32, @bitCast(xbar.CH[3].REQSEL.read())));
}

test "LDMA Stop rechecks after expiry and leaves a later shared ERROR pending" {
    m.* = .{
        .busy_reads = &.{ 3, 0 },
        .enabled_reads = &.{ 3, 0 },
        .pending_reads = &.{ 1, 0 },
        .dma_flags = &.{0},
    };
    // The scripted IF read misses ERROR, which is set by the time IF_CLR is written.
    m.seed(&dma.IF, 0x80000003);
    try ldma.stop(.{}, 3, clocks.cpu_deadline(0));
    try testing.expect((ldma.Registers{}).flags().fault);
    try testing.expectEqual(0, m.busy_reads.len);
    try testing.expectEqual(0, m.pending_reads.len);
}
