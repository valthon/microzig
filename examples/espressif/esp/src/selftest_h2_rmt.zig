//! Route RMT TX and RX to the same pad and check each captured pulse.
//! ESP-IDF v6.1.1 soc/esp32h2/include/soc/gpio_sig_map.h (RMT_SIG_IN0_IDX,
//! RMT_SIG_OUT0_IDX) and ESP32-H2 datasheet v1.3 §§2.3.1–2.3.3 (GPIO10).
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const rmt = hal.rmt;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });
comptime {
    microzig.export_startup();
}

fn exercise(comptime count: usize, comptime fractional: bool) !void {
    // H2 TRM v1.2 Table 7.2-1 and §37.3: XTAL at 32 MHz divided by
    // 128 gives 4 us per pulse tick. The guard closes the final tested low.
    // The wrap transfer additionally divides the RMT functional clock by
    // 1 + 1/2, making its pulse tick 6 us instead of 4 us.
    try rmt.init(.{ .numerator = if (fractional) 1 else 0, .denominator = if (fractional) 2 else 0 });
    const tick_us = if (fractional) 6 else 4;
    var sent: [count + 1]rmt.Item = undefined;
    var received: [count + 3]rmt.Item = undefined;
    var expected_us: u64 = 0;
    for (&sent, 0..) |*item, i| {
        item.* = .{
            .level0 = 1,
            .duration0 = @intCast(32 + i % 29),
            .level1 = 0,
            .duration1 = @intCast(42 + i % 19),
        };
        expected_us += (@as(u64, item.duration0) + item.duration1) * tick_us;
    }

    var rx = try rmt.Rx(2).start(&received, .{ .divider = divider, .idle_threshold = 200 });
    defer rx.stop();
    const began = hal.time.get_time_since_boot().to_us();
    var tx = try rmt.Tx(0).start(&sent, .{ .divider = divider });
    defer tx.stop();
    var tx_ended: ?u64 = null;
    var rx_done = false;
    for (0..1_000_000) |_| {
        if (tx_ended == null and try tx.poll()) tx_ended = hal.time.get_time_since_boot().to_us();
        if (!rx_done) rx_done = try rx.poll();
        if (rx_done and tx_ended != null) break;
        if (hal.time.get_time_since_boot().to_us() - began >= 250_000) break;
    }
    if (!rx_done) return error.Timeout;
    const elapsed = (tx_ended orelse return error.Timeout) - began;
    // Include setup and poll latency in the software measurement. A
    // shared clock error could otherwise affect TX and RX equally.
    if (@abs(@as(i64, @intCast(elapsed)) - @as(i64, @intCast(expected_us))) > 500)
        return error.UnexpectedDuration;
    tx.stop();
    rx.stop();
    if (!try tx.poll() or !try rx.poll()) return error.LostCompletion;
    if (rx.count < count or rx.count > sent.len + 1) return error.UnexpectedPulseCount;
    for (sent[0..count], received[0..count]) |want, got| {
        if (got.level0 != want.level0 or got.level1 != want.level1 or
            @abs(@as(i32, got.duration0) - want.duration0) > 1 or
            @abs(@as(i32, got.duration1) - want.duration1) > 1)
            return error.UnexpectedPulse;
    }
}

const divider = hal.clocks.xtal_clk_freq / 250_000; // 4 us per tick, see exercise.

fn cancelled(pin: hal.gpio.Pin) !void {
    try rmt.init(.{});
    var buffer: [1]rmt.Item = undefined;
    var rx = try rmt.Rx(2).start(&buffer, .{ .divider = divider });
    defer rx.stop();
    const long = [_]rmt.Item{.{ .level0 = 1, .duration0 = 10_000, .level1 = 0, .duration1 = 10_000 }};
    var tx = try rmt.Tx(0).start(&long, .{ .divider = divider });
    defer tx.stop();
    const started = hal.time.get_time_since_boot().to_us();
    while (pin.read() == 0) {
        if (hal.time.get_time_since_boot().to_us() - started >= 5_000) return error.TxNeverDrovePad;
    }
    if (try tx.poll() or try rx.poll()) return error.CompletedBeforeStop;
    tx.stop();
    rx.stop();
    // The first high lasts 40 ms at this divider. The bounded stop check
    // must observe idle well before that pulse could finish naturally.
    const stopped = hal.time.get_time_since_boot().to_us();
    while (pin.read() == 1) {
        if (hal.time.get_time_since_boot().to_us() - stopped >= 5_000) return error.TxStillDrivingPad;
    }
    if (tx.poll()) |_| return error.ExpectedTxCancelled else |err| if (err != error.Cancelled) return err;
    if (rx.poll()) |_| return error.ExpectedRxCancelled else |err| if (err != error.Cancelled) return err;
}

fn receive_without_space() !void {
    try rmt.init(.{});
    var buffer: [0]rmt.Item = .{};
    var rx = try rmt.Rx(2).start(&buffer, .{ .divider = divider });
    defer rx.stop();
    const pulses: [3]rmt.Item = @splat(.{ .level0 = 1, .duration0 = 64, .level1 = 0, .duration1 = 64 });
    var tx = try rmt.Tx(0).start(&pulses, .{ .divider = divider });
    defer tx.stop();
    const started = hal.time.get_time_since_boot().to_us();
    var tx_done = false;
    var no_space = false;
    while (hal.time.get_time_since_boot().to_us() - started < 50_000) {
        if (!tx_done) tx_done = try tx.poll();
        if (!no_space) {
            if (rx.poll()) |done| {
                if (done) return error.ExpectedBufferFull;
            } else |err| {
                if (err != error.BufferFull) return err;
                no_space = true;
            }
        }
        if (tx_done and no_space) {
            rx.stop();
            if (rx.poll()) |_| return error.ExpectedBufferFull else |err| {
                if (err != error.BufferFull) return err;
                return;
            }
        }
    }
    return error.Timeout;
}

pub fn main() void {
    const pin = hal.gpio.num(10);
    pin.put(0);
    pin.apply(.{ .input_enable = true, .output_enable = true });
    const signal = 71;
    pin.connect_peripheral_to_output(.{ .signal = @fromBackingInt(signal) });
    pin.connect_input_to_peripheral(.{ .signal = @fromBackingInt(signal) });
    const short = exercise(12, false);
    const wrap = exercise(137, true);
    const cancel = cancelled(pin);
    const full = receive_without_space();
    pin.apply(.{});

    while (true) {
        var passed: usize = 0;
        inline for (.{ "widths_and_rate", "wrap_and_fractional_rate", "cancelled", "buffer_full" }, .{ short, wrap, cancel, full }) |name, result| {
            if (result) |_| {
                passed += 1;
                std.log.info("SELFTEST rmt {s} PASS", .{name});
            } else |err| {
                std.log.info("SELFTEST rmt {s} FAIL error={s}", .{ name, @errorName(err) });
            }
        }
        std.log.info("SELFTEST rmt DONE pass={d} fail={d}", .{ passed, 4 - passed });
        hal.rom.delay_us(1_000_000);
    }
}
