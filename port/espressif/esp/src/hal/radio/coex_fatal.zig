//! Shared radio hooks can report a fault even when flash is inaccessible.
const peripherals = @import("microzig").chip.peripherals;
const UART0 = peripherals.UART0;
const USB_SERIAL_JTAG = peripherals.USB_DEVICE;

pub const vote_timeout = "shared radio vote enable lock timed out";
pub const join_timeout = "common release timer worker join timed out";
pub const clock_readback = "common release clock readback mismatch";

extern fn ets_delay_us(us: u32) callconv(.c) void;

/// A bench root that declares `esp_coex_expected_fatal` (the step it
/// provokes) gets a PASS or FAIL verdict in front of the step. PASS also needs
/// `esp_coex_fault_reached`, which the injection site sets.
const expected_fatal: ?[]const u8 = if (@hasDecl(@import("root"), "esp_coex_expected_fatal"))
    @import("root").esp_coex_expected_fatal
else
    null;

pub noinline fn panic(step: []const u8) linksection(".iram1.esp154") noreturn {
    if (@import("callback_context.zig").host_test) @panic(step);
    asm volatile ("csrci mstatus, 8" ::: .{ .memory = true });
    // The USB IN buffer can read full from boot with nothing committed, and a
    // commit releases it (usb_serial_jtag.zig release_stuck_tx); without this
    // an app that never logged over USB would lose the line there.
    if (USB_SERIAL_JTAG.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE == 0)
        USB_SERIAL_JTAG.EP1_CONF.write(.{ .WR_DONE = 1 });
    var console: Console = .{};
    if (comptime expected_fatal) |expected| {
        const pass = @import("root").esp_coex_fault_reached and matches(step, expected);
        // A fault bench can stop before the capture host reopens the port
        // after reset, so it repeats the verdict once a second instead of
        // halting silently.
        while (true) {
            if (pass) console.write_prefix("PASS ") else console.write_prefix("FAIL ");
            write_line(&console, step);
            ets_delay_us(1_000_000);
        }
    }
    write_line(&console, step);
    @import("ble/abi.zig").halt_cache_off();
}

inline fn write_line(console: *Console, step: []const u8) void {
    for (step) |byte| console.write(byte);
    console.write('\r');
    console.write('\n');
    USB_SERIAL_JTAG.EP1_CONF.write(.{ .WR_DONE = 1 });
}

/// Writes each byte to the UART0 and USB-Serial-JTAG transmit FIFOs directly,
/// the way ESP-IDF v6.1.1 components/esp_system/panic.c panic_print_char writes
/// its configured consoles, rather than through ROM uart_tx_one_char, whose USB
/// routing depends on ROM state that differs by chip, eFuse and bootloader.
/// Both outputs always get the text, so an app that drives another device on
/// UART0 sees it appended there before the halt. Each stall on a full FIFO
/// lasts at most 50 ms before that byte is dropped on that output; IDF waits
/// for UART0 without a bound.
/// UART_FIFO_REG/UART_STATUS_REG: C3 TRM v1.4 §26.6, C6 TRM v1.2 §27.6.
/// EP1/EP1_CONF: C3 TRM v1.4 §30.6, C6 TRM v1.2 §32.7.
const Console = struct {
    uart_waited_us: u32 = 0,
    usb_waited_us: u32 = 0,

    inline fn write_prefix(self: *Console, comptime prefix: []const u8) void {
        inline for (prefix) |byte| self.write(byte);
    }

    // One out-of-line copy keeps the fail-stop small; the RAM placement check
    // walks it from panic.
    noinline fn write(self: *Console, byte: u8) linksection(".iram1.esp154") void {
        while (UART0.STATUS.read().TXFIFO_CNT >= 128 and self.uart_waited_us < 50_000) {
            ets_delay_us(100);
            self.uart_waited_us += 100;
        }
        if (UART0.STATUS.read().TXFIFO_CNT < 128) {
            UART0.FIFO.write_raw(byte);
            self.uart_waited_us = 0;
        }
        while (USB_SERIAL_JTAG.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE == 0 and self.usb_waited_us < 50_000) {
            ets_delay_us(100);
            self.usb_waited_us += 100;
        }
        if (USB_SERIAL_JTAG.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE != 0) {
            USB_SERIAL_JTAG.EP1.write(.{ .RDWR_BYTE = byte });
            self.usb_waited_us = 0;
        }
    }
};

inline fn matches(step: []const u8, comptime expected: []const u8) bool {
    if (step.len != expected.len) return false;
    inline for (expected, 0..) |byte, index| {
        if (step[index] != byte) return false;
    }
    return true;
}
