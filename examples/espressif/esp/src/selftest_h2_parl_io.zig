const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const selftest = @import("h2_bus_selftest.zig");

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log, .log_level = .info });
comptime {
    microzig.export_startup();
}

const RxValid = enum { tx_valid, lane1_high, lane1_low };

fn check(width: hal.parl_io.Width, lines: []const hal.gpio.Pin, valid: ?hal.gpio.Pin, rx_valid: RxValid, timing: *?selftest.Timing) !void {
    const block_receive = rx_valid == .lane1_low;
    var tx: [128]u8 align(4) = undefined;
    var rx: [132]u8 align(4) = @splat(0xa5);
    var tx_desc: [1]hal.gdma.Descriptor = undefined;
    var rx_desc: [1]hal.gdma.Descriptor = undefined;
    for (&tx, 0..) |*byte, i| {
        byte.* = @truncate(i *% 113 +% (i >> 3));
        // Two-bit symbols carry the fixture's valid level on lane 1.
        switch (rx_valid) {
            .tx_valid => {},
            .lane1_high => byte.* |= 0xaa,
            .lane1_low => byte.* &= 0x55,
        }
    }
    const clock = selftest.pads[8];

    defer {
        for (lines) |pin| pin.apply(.{});
        clock.apply(.{});
        if (valid) |pin| pin.apply(.{});
    }
    const observed = if (block_receive) valid.? else clock;
    observed.put(0);
    observed.apply(.{ .input_enable = true, .output_enable = true });
    selftest.Capture.start(observed);
    defer selftest.Capture.stop();
    const transfer = hal.parl_io.Port(2).transfer(.{
        .width = width,
        .clock_divider = 32,
        .tx_data = lines,
        .rx_data = lines,
        .tx_clock = clock,
        .rx_clock = clock,
        .tx_valid = valid,
        .rx_valid = if (rx_valid == .tx_valid) valid else lines[1],
    }, .{
        .tx = &tx,
        .rx = rx[0..tx.len],
        .tx_descriptors = &tx_desc,
        .rx_descriptors = &rx_desc,
    }, 100_000);
    if (block_receive) {
        transfer catch |err| {
            if (err != error.Timeout) return err;
            if (!std.mem.allEqual(u8, &rx, 0xa5)) return error.UnexpectedData;
            // H2 TRM v1.2 §§38.5.9, 38.6.2: TX valid stays high for the frame.
            // A full-width pulse proves TX ran during this rejected transfer.
            const captured = try selftest.Capture.read();
            if (captured.len == 0 or captured.pulses[0].level != 1) return error.NoTxFrame;
            const frame_us = tx.len * 4; // two bits per 1 MHz clock
            try (selftest.Timing{
                .measurement = "tx_valid",
                .measured = captured.pulses[0].ticks,
                .expected = frame_us * selftest.Capture.ticks_per_us,
                .unit = .rmt_ticks,
                .tolerance_pct = 2,
            }).expect(timing);
            return;
        };
        return error.ValidIgnored;
    }
    try transfer;
    if (!std.mem.eql(u8, &tx, rx[0..tx.len])) return error.DataMismatch;
    if (!std.mem.allEqual(u8, rx[tx.len..], 0xa5)) return error.GuardCorrupted;
    // H2 TRM v1.2 §38.5.1. 32 MHz XTAL / 32 = 1 MHz.
    const captured = try selftest.Capture.read();
    try captured.expect_period(1, 16, "tx_clock", timing);
}

fn check_valid_low(timing: *?selftest.Timing) !void {
    const lines = selftest.pads[0..2];
    const valid = selftest.pads[2];
    try check(.bits2, lines, valid, .lane1_high, timing);
    try check(.bits2, lines, valid, .lane1_low, timing);
    try check(.bits2, lines, valid, .lane1_high, timing);
}

pub fn main() void {
    hal.gdma.init();
    selftest.report("parl_io", &.{
        selftest.run_timed("bits1_valid", check, .{ .bits1, selftest.pads[0..1], selftest.pads[2], .tx_valid }),
        selftest.run_timed("bits2_valid", check, .{ .bits2, selftest.pads[0..2], selftest.pads[2], .tx_valid }),
        selftest.run_timed("valid_low_blocks_rx", check_valid_low, .{}),
        selftest.run_timed("bits8", check, .{ .bits8, selftest.pads[0..8], null, .tx_valid }),
        selftest.run_timed("bits4", check, .{ .bits4, selftest.pads[0..4], null, .tx_valid }),
    });
}
