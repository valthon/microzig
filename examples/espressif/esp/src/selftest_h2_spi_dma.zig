const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const selftest = @import("h2_bus_selftest.zig");
const spi = hal.spi.instance.SPI2;
const duration: microzig.drivers.time.Duration = .from_ms(100);

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });
comptime {
    microzig.export_startup();
}

var tx: [10000]u8 align(4) = undefined;
var rx: [10004]u8 align(4) = undefined;
var tx_descriptors: [3]hal.gdma.Descriptor = undefined;
var rx_descriptors: [3]hal.gdma.Descriptor = undefined;

fn setup() void {
    spi.apply(.{ .clock_config = .default, .baud_rate = 1_000_000 });
    const data = selftest.pads[0];
    const clock = selftest.pads[1];
    data.apply(.{ .output_enable = true, .input_enable = true });
    clock.apply(.{ .output_enable = true });
    spi.connect_pins(.{ .data = .{ .single_two_wires = .{ .mosi = data, .miso = data } }, .clk = clock });
}

fn dma(len: usize, timing: *?selftest.Timing) !void {
    setup();
    @memset(&rx, 0xa5);
    const start = hal.time.get_time_since_boot();
    try spi.transfer_dma_blocking(.{
        .tx = tx[0..len],
        .rx = rx[0..len],
        .tx_descriptors = &tx_descriptors,
        .rx_descriptors = &rx_descriptors,
    }, duration);
    if (len == tx.len) {
        // 10,000 bytes at 1 Mbit/s should take 80 ms on the wire.
        const elapsed_us = hal.time.get_time_since_boot().diff(start).to_us();
        try (selftest.Timing{
            .measurement = "dma_throughput",
            .measured = elapsed_us,
            .expected = 80_000,
            .unit = .us,
            .tolerance_pct = 10,
        }).expect(timing);
    }
    if (!std.mem.eql(u8, tx[0..len], rx[0..len])) return error.DataMismatch;
    if (!std.mem.allEqual(u8, rx[len..], 0xa5)) return error.GuardCorrupted;
}

/// ESP-IDF v6.1.1 soc/esp32h2 register/soc/gpio_reg.h and
/// include/soc/gpio_sig_map.h: invert FSPIQ on the input route. A stale
/// transmit FIFO can never match the complement received from the pad.
fn invert_input() void {
    selftest.pads[0].connect_input_to_peripheral(.{ .signal = .fspiq, .invert = true });
}

fn fifo() !void {
    invert_input();
    try spi.transceive_blocking_timeout(tx[0..64], rx[0..64], duration);
    try expect_complement(64);
}

fn fifo_chunks() !void {
    // A timeout in an earlier check leaves SPI2 reset.
    setup();
    invert_input();
    for ([_]usize{ 15, 16, 64, 200 }) |len| {
        @memset(&rx, 0xa5);
        spi.transceive_blocking(tx[0..len], rx[0..len]);
        try expect_complement(len);
        if (!std.mem.allEqual(u8, rx[len..], 0xa5)) return error.GuardCorrupted;
    }
}

fn expect_complement(len: usize) !void {
    for (tx[0..len], rx[0..len]) |sent, received| {
        if (received != ~sent) return error.DataMismatch;
    }
}

pub fn main() void {
    hal.gdma.init();
    for (&tx, 0..) |*byte, i| byte.* = @truncate(i *% 113 +% (i >> 3) +% 17);
    const results = [_]selftest.Result{
        selftest.run_timed("dma_one_byte", dma, .{1}),
        selftest.run_timed("dma_cross_descriptor", dma, .{4096}),
        selftest.run_timed("dma_three_descriptors", dma, .{10000}),
        selftest.run("fifo_after_dma_inverted", fifo()),
        selftest.run("fifo_chunks_inverted", fifo_chunks()),
    };
    for (selftest.pads[0..2]) |pin| pin.apply(.{});
    selftest.report("spi_dma", &results);
}
