//! Bounded USB Serial/JTAG reporting for tests of the SYSTIMER clock.
const std = @import("std");
const microzig = @import("microzig");
const usb_serial_jtag = microzig.hal.usb_serial_jtag;
const Port = struct {
    // The driver's tx_fifo_full() times its recovery with SYSTIMER.
    // C3 TRM v1.4 register 30.6 and C6 TRM v1.2 register 32.2.
    fn tx_fifo_full() bool {
        return microzig.chip.peripherals.USB_DEVICE.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE == 0;
    }
    const tx_fifo_write = usb_serial_jtag.tx_fifo_write;
    const tx_fifo_flush = usb_serial_jtag.tx_fifo_flush;
};
var boot_tx_checked = false;

// The caller owns USB TX. Share one poll budget across all packets in a line,
// including the wait for the final packet. FIFO protocol is described in
// C3 TRM v1.4 §30.3.2 and C6 TRM v1.2 §32.3.2.
pub fn log(comptime name: []const u8, comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    // Start on a fresh line even if the previous attempt delivered a fragment.
    const line = std.mem.print(&buffer, "\r\n" ++ format ++ "\r\n", args) catch
        ("\r\nSELFTEST " ++ name ++ " report: FAIL formatting overflow\r\n");
    if (microzig.options.hal.usb_serial_jtag_log_hold_size != 0)
        @compileError("clock-independent USB diagnostics require logger holding disabled");
    write_line(Port, &boot_tx_checked, line);
}

fn write_line(comptime usb: type, checked: *bool, line: []const u8) void {
    // Mirror the port logger's first-write recovery before spending the line budget.
    if (!checked.*) {
        checked.* = true;
        if (usb.tx_fifo_full()) usb.tx_fifo_flush();
    }

    var polls_left: usize = 1_000_000;
    var offset: usize = 0;
    while (true) {
        while (usb.tx_fifo_full()) {
            if (polls_left == 0) {
                // Same stuck-IN-buffer recovery as the port logger, without
                // consulting systimer. No bytes are retained in software.
                usb.tx_fifo_flush();
                return;
            }
            polls_left -= 1;
        }
        // Wait for the final packet too, using the same remaining budget.
        if (offset == line.len) return;
        const packet = line[offset..][0..@min(64, line.len - offset)];
        for (packet) |byte| usb.tx_fifo_write(byte);
        // A full 64-byte packet is committed automatically.
        if (packet.len < 64) usb.tx_fifo_flush();
        offset += packet.len;
    }
}

test "recover a stuck boot FIFO before sending the first line" {
    const Fake_USB = struct {
        var full = true;
        var byte: ?u8 = null;
        var flushes: usize = 0;

        fn tx_fifo_full() bool {
            return full;
        }

        fn tx_fifo_write(value: u8) void {
            std.debug.assert(!full);
            byte = value;
        }

        fn tx_fifo_flush() void {
            full = false;
            flushes += 1;
        }
    };

    var checked = false;
    write_line(Fake_USB, &checked, "a");
    try std.testing.expectEqual(@as(?u8, 'a'), Fake_USB.byte);
    try std.testing.expectEqual(2, Fake_USB.flushes);
    write_line(Fake_USB, &checked, "b");
    try std.testing.expectEqual(@as(?u8, 'b'), Fake_USB.byte);
    try std.testing.expectEqual(3, Fake_USB.flushes);
}
