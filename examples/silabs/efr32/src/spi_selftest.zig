const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const spi = hal.spi;
const p = mz.chip.peripherals;
const selftest = @import("selftest.zig");
const deadline = hal.clocks.cpu_deadline;

// XIAO MGM240S schematic sheet 6, U8.
const cs: hal.gpio.Pin = .{ .port = .a, .index = 6 };
const sck: hal.gpio.Pin = .{ .port = .a, .index = 0 };
const mosi: hal.gpio.Pin = .{ .port = .b, .index = 0 };
const miso: hal.gpio.Pin = .{ .port = .b, .index = 1 };
const uart_tx: hal.gpio.Pin = .{ .port = .a, .index = 5 };
const command = [_]u8{ 0x5a, 0, 0, 0, 0 };
const read_budget = 20_000;

pub const microzig_options: mz.Options = .{
    .hal = .{
        .reserve_board_console = false,
        // The test releases each instance before reassigning the shared pads.
        .claims = &.{.{ .owner = "SPI, LDMA and sequential UART self-test", .resources = spi.resources(.usart0, sck, mosi, miso) ++ spi.resources(.eusart0, sck, mosi, miso)[0..1] ++
            spi.resources(.eusart1, sck, mosi, miso)[0..1] ++ spi.selection_resources(cs) ++ &[_]hal.ownership.Resource{
            .{ .pin = uart_tx },
            .{ .pin = mz.board.pins[12] },
            .{ .pin = mz.board.pins[11] },
        } }},
    },
};
pub const panic = std.debug.FullPanic(panic_handler);
pub const std_options = mz.std_options(.{});

comptime {
    mz.export_startup();
}

fn panic_handler(_: []const u8, _: ?usize) noreturn {
    selftest.signal_panic();
}

pub fn main() void {
    var results: selftest.Results = .{};
    check_copy(u8, &results);
    check_copy(u32, &results);

    // The USART0 console is opened only after its SPI clock and routes are released.
    run(.usart0, &results) catch |err| results.check("USART0 SPI operation", false, "{s}", .{@errorName(err)});
    selftest.reopen_console();
    inline for (.{ spi.Instance.eusart0, spi.Instance.eusart1 }) |instance| {
        selftest.print("SPI self-test {s}\r\n", .{@tagName(instance)});
        run(instance, &results) catch |err| results.check(@tagName(instance) ++ " SPI operation", false, "{s}", .{@errorName(err)});
        uart_reopen(instance, &results) catch |err| results.check(@tagName(instance) ++ " UART loopback", false, "{s}", .{@errorName(err)});
    }
    results.repeat("spi_selftest");
}

fn run(comptime instance: spi.Instance, results: *selftest.Results) spi.Error!void {
    const Bus = spi.Host(instance, sck, mosi, miso);
    var bus: Bus = .{};
    bus.init(1_000_000) catch |err| {
        if (err == error.ResetTimeout) bus.deinit() catch @panic("SPI teardown timed out");
        return err;
    };
    defer bus.deinit() catch @panic("SPI teardown timed out");
    var device = try Bus.Device(cs).init(&bus, .{ .max_hz = 1_000_000, .setup_us = 1, .hold_us = 1 });
    defer device.disconnect();
    const prefix = @tagName(instance) ++ " ";

    var header: [16]u8 = undefined;
    try polled_read(&device, 0, &header);
    results.check(prefix ++ "polled SFDP signature", std.mem.eql(u8, header[0..4], "SFDP"), "", .{});
    const bfpt = std.mem.readInt(u24, header[12..15], .little);
    var table: [8]u8 = undefined;
    try polled_read(&device, bfpt, &table);
    results.check(prefix ++ "polled BFPT density", density(&table), "", .{});

    var expected: [300]u8 = undefined;
    try polled_read(&device, 0, &expected);
    var guarded: [302]u8 = @splat(0xb6);
    const received = guarded[1..301];
    {
        try device.connect(deadline(read_budget));
        defer device.disconnect();
        try device.writev_then_readv(&.{ command[0..2], "", command[2..] }, &.{ received[0..17], received[17..17], received[17..] }, deadline(read_budget));
    }
    results.check(prefix ++ "staged DMA DONE and count", bus.dma_bytes == command.len + received.len, "{d}", .{bus.dma_bytes});
    results.check(prefix ++ "staged SFDP and guards", std.mem.eql(u8, received, &expected) and guarded[0] == 0xb6 and guarded[301] == 0xb6, "", .{});

    var staged_bfpt: [24]u8 = undefined;
    const table_command = address_command(bfpt);
    {
        try device.connect(deadline(read_budget));
        defer device.disconnect();
        try device.writev_then_readv(&.{&table_command}, &.{&staged_bfpt}, deadline(read_budget));
    }
    results.check(prefix ++ "staged BFPT density", density(staged_bfpt[0..8]) and bus.dma_bytes == table_command.len + staged_bfpt.len, "", .{});

    const duplex_tx = command ++ @as([expected.len]u8, @splat(0xff));
    var duplex_rx: [duplex_tx.len + 2]u8 = @splat(0xc5);
    {
        try device.connect(deadline(read_budget));
        defer device.disconnect();
        try device.transceivev(&.{duplex_tx[0..]}, &.{ duplex_rx[1..10], duplex_rx[10 .. duplex_rx.len - 1] }, deadline(read_budget));
    }
    results.check(prefix ++ "full duplex SFDP offset", std.mem.eql(u8, duplex_rx[1 + command.len .. duplex_rx.len - 1], &expected) and
        duplex_rx[0] == 0xc5 and duplex_rx[duplex_rx.len - 1] == 0xc5 and bus.dma_bytes == duplex_tx.len, "", .{});

    {
        try device.connect(deadline(read_budget));
        defer device.disconnect();
        try device.writev(&.{&command}, deadline(read_budget));
        results.check(prefix ++ "stale DMA request and fresh reply", try device.check_stale_request(deadline(read_budget)), "", .{});
    }

    // Bytes left in the FIFO by a failed transfer would shift the next command.
    try device.connect(deadline(read_budget));
    const abandoned = device.inject_shift_timeout(1000, deadline(read_budget));
    device.disconnect();
    // The next connect would repeat a reset that failed or did not run here.
    const enable = &@field(p, switch (instance) {
        .usart0 => "USART0",
        .eusart0 => "EUSART0",
        .eusart1 => "EUSART1",
    }).EN;
    results.check(prefix ++ "first reset completes", bus.healthy and @as(u32, @bitCast(enable.read())) == 0, "", .{});
    try polled_read(&device, 0, &header);
    results.check(prefix ++ "queued bytes discarded", (if (abandoned) |_| false else |err| err == error.Timeout) and std.mem.eql(u8, header[0..4], "SFDP"), "", .{});

    try device.connect(deadline(read_budget));
    const timeout = device.inject_shift_timeout(0, deadline(read_budget));
    results.check(prefix ++ "deadline leaves CS inactive", (if (timeout) |_| false else |err| err == error.Timeout) and cs.get(), "", .{});
    results.check(prefix ++ "reset timeout marks bus unhealthy", !bus.healthy, "", .{});
    results.check(prefix ++ "failed selection rejects I/O", if (device.writev(&.{&command}, deadline(read_budget))) |_| false else |err| err == error.NotConnected, "", .{});
    device.disconnect();
    results.check(prefix ++ "disconnect ends failed selection", bus.selected == null, "", .{});
    try polled_read(&device, 0, &header);
    results.check(prefix ++ "connect retries reset", bus.healthy and std.mem.eql(u8, header[0..4], "SFDP"), "", .{});
}

fn address_command(address: u24) [5]u8 {
    var bytes = command;
    std.mem.writeInt(u24, bytes[1..4], address, .big);
    return bytes;
}

fn polled_read(device: anytype, address: u24, out: []u8) spi.Error!void {
    const limit = deadline(read_budget);
    try device.connect(limit);
    defer device.disconnect();
    const bytes = address_command(address);
    try device.writev(&.{&bytes}, limit);
    var remaining = out;
    while (remaining.len != 0) {
        const count = @min(remaining.len, 16);
        _ = try device.readv(&.{remaining[0..count]}, limit);
        remaining = remaining[count..];
    }
}

fn density(bytes: *const [8]u8) bool {
    // JESD216 BFPT DWORD 2, density in bits minus one.
    return std.mem.readInt(u32, bytes[4..8], .little) == 32 * 1024 * 1024 - 1;
}

fn check_copy(comptime T: type, results: *selftest.Results) void {
    var src = [_]T{ 0x15, 0x32, 0x64, 0xa8, 0xfe };
    if (T == u32) src[1] = 0x91a3c572;
    var dst: [src.len + 2]T = @splat(0x55);
    const result = spi.check_dma_copy(T, &src, dst[1 .. dst.len - 1], deadline(1000));
    results.check(if (T == u8) "LDMA byte copy" else "LDMA aligned word copy", (if (result) |_| true else |_| false) and std.mem.eql(T, &src, dst[1 .. dst.len - 1]) and dst[0] == 0x55 and dst[dst.len - 1] == 0x55, "", .{});
}

fn uart_reopen(comptime instance: spi.Instance, results: *selftest.Results) !void {
    const gate = @field(hal.clocks.Gate, @tagName(instance));
    const reg = @field(p, if (instance == .eusart0) "EUSART0" else "EUSART1");
    const route = &p.GPIO.EUSARTROUTE[if (instance == .eusart0) 0 else 1];
    const sequence = hal.spi.eusart_lifecycle;
    hal.clocks.enable(gate);
    if (!hal.clocks.wait_bits(&reg.EN, &.{ "EN", "DISABLING" }, false, deadline(1000))) return error.Timeout;
    if (instance == .eusart0) hal.clocks.select_kernel_clock(gate);
    uart_tx.output(true);
    route.TXROUTE.write(hal.register_value(&route.TXROUTE, .{ .PORT = @backingInt(uart_tx.port), .PIN = uart_tx.index }));
    hal.write_alias_bits(&route.ROUTEEN, .set, &.{"TXPEN"});
    const source = hal.clocks.kernel_clock(gate).source_hz;
    const divider: u20 = @intCast((@as(u64, source) * 32 / (16 * 115_200)) - 32);
    inline for (.{ @as(u8, 0x69), @as(u8, 0xa7) }, 0..) |marker, index| {
        reg.CFG0.write(hal.register_value(&reg.CFG0, .{ .LOOPBK = 1 }));
        try sequence.enable(reg, divider, deadline(1000));
        const limit = deadline(1000);
        reg.TXDATA.write(hal.register_value(&reg.TXDATA, .{ .TXDATA = marker }));
        const ready = hal.clocks.wait_bits(&reg.STATUS, &.{"RXFL"}, true, limit);
        const data = if (ready) @backingInt(reg.RXDATA.read().RXDATA) else 0;
        results.check(@tagName(instance) ++ " UART loopback", ready and data == marker, "pass {d}", .{index + 1});
        const disabled = sequence.disable(reg, deadline(1000));
        results.check(@tagName(instance) ++ " UART disable", if (disabled) |_| true else |_| false, "pass {d}", .{index + 1});
        try disabled;
    }
    route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{}));
    uart_tx.disable();
    hal.clocks.disable(gate);
}
