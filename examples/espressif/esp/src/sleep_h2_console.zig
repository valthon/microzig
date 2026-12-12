//! Bench-side device protocol shared by the H2 sleep firmware cases.
const std = @import("std");
const hal = @import("microzig").hal;
const usj = hal.usb_serial_jtag;

fn drain_input() void {
    for (0..256) |_| {
        if (!usj.rx_fifo_available()) return;
        _ = usj.rx_fifo_read();
    }
}

fn receive(expected: []const u8, prompt: []const u8) bool {
    var matched: usize = 0;
    for (0..10_000) |ms| {
        if (ms % 1000 == 0) send: {
            usj.lock_tx(hal.time.deadline_from(hal.time.get_time_since_boot(), .from_ms(2))) catch break :send;
            defer usj.unlock_tx();
            if (usj.tx_fifo_full()) break :send;
            for (prompt) |byte| usj.tx_fifo_write(byte);
            usj.tx_fifo_flush();
        }
        for (0..64) |_| {
            if (!usj.rx_fifo_available()) break;
            const byte = usj.rx_fifo_read();
            matched = if (byte == expected[matched]) matched + 1 else @intFromBool(byte == expected[0]);
            if (matched == expected.len) return true;
        }
        hal.rom.delay_us(1000);
    }
    return false;
}

pub fn check_usb() error{ NoUsbRequest, NoUsbAck }!void {
    // As in the C6 tests, wait for the host and use both CDC directions.
    hal.rom.delay_us(1_500_000);
    drain_input();
    if (!receive("USJ?", "SELFTEST USJ? send USJ?\r\n")) return error.NoUsbRequest;
    const nonce = hal.rng.random_u32();
    var line: [24]u8 = undefined;
    var ack: [12]u8 = undefined;
    const message = std.fmt.bufPrint(&line, "USJ nonce={x:0>8}\r\n", .{nonce}) catch unreachable;
    const expected = std.fmt.bufPrint(&ack, "ACK {x:0>8}", .{nonce}) catch unreachable;
    if (!receive(expected, message)) return error.NoUsbAck;
}

pub fn wait_for_arm() void {
    drain_input();
    while (!receive("S", "SELFTEST ARMED? send S\r\n")) {}
}
