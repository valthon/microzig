//! The radio fail-stop: reports a fault and halts in RAM, so it works with
//! the flash cache off and under `std.debug.no_panic`. Every radio image
//! links it (docs/design/esp-radio.md, "Radio fail-stop").
const builtin = @import("builtin");
const heap_record = @import("heap_record.zig");

pub const vote_timeout = "shared radio vote enable lock timed out";
pub const join_timeout = "common release timer worker join timed out";
pub const clock_readback = "common release clock readback mismatch";
pub const timer_setfn = "radio timer_setfn: out of memory";
pub const phy_calibration = "radio PHY calibration: out of memory";
pub const npl_alloc = "BLE NPL allocation failed";
pub const npl_event_pool = "BLE NPL event pool exhausted";
pub const heap_exhausted = "radio heap allocation failed";

extern fn ets_delay_us(us: u32) callconv(.c) void;

/// A bench root that declares `esp_coex_expected_fatal` (the step it
/// provokes) gets a PASS or FAIL verdict in front of the step. PASS also needs
/// `esp_coex_fault_reached`, which the injection site sets.
const expected_fatal: ?[]const u8 = if (@hasDecl(@import("root"), "esp_coex_expected_fatal"))
    @import("root").esp_coex_expected_fatal
else
    null;

/// Stops with a named step. The text is a RAM constant, so a fault with the
/// flash cache off can read it.
pub noinline fn stop(comptime step: []const u8) linksection(".ram_text") noreturn {
    @branchHint(.cold);
    const Text = struct {
        const bytes: [step.len]u8 linksection(".dram1.radio_fatal") = step[0..step.len].*;
    };
    panic(&Text.bytes);
}

/// Stops with a step whose storage the caller keeps readable, as a panic
/// handler's message is. After the step it writes the exhaustion line when
/// the radio heap record holds a failure. On the host it calls the test
/// root's `radio_fatal_hook(step, record)` when the root declares one, then
/// `@panic`.
pub noinline fn panic(step: []const u8) linksection(".ram_text") noreturn {
    @branchHint(.cold);
    // A safety check here would call the flash-resident panic handler, which a
    // fault with the flash cache off cannot run; off, Debug images also keep
    // the fail-stop small.
    @setRuntimeSafety(false);
    if (builtin.is_test) {
        const root = @import("root");
        if (@hasDecl(root, "radio_fatal_hook")) root.radio_fatal_hook(step, heap_record.snapshot());
        @panic(step);
    }
    const USB_SERIAL_JTAG = @import("microzig").chip.peripherals.USB_DEVICE;
    asm volatile ("csrci mstatus, 8" ::: .{ .memory = true });
    // The USB IN buffer can read full from boot with nothing committed, and a
    // commit releases it (usb_serial_jtag.zig release_stuck_tx); without this
    // an app that never logged over USB would lose the line there.
    if (USB_SERIAL_JTAG.EP1_CONF.read().SERIAL_IN_EP_DATA_FREE == 0)
        USB_SERIAL_JTAG.EP1_CONF.write(.{ .WR_DONE = 1 });
    var console: Console = .{};
    if (comptime expected_fatal != null) {
        const Expected = struct {
            const text = expected_fatal.?;
            const bytes: [text.len]u8 linksection(".dram1.radio_fatal") = text[0..text.len].*;
        };
        const pass = @import("root").esp_coex_fault_reached and matches(step, &Expected.bytes);
        // A fault bench can stop before the capture host reopens the port
        // after reset, so it repeats the verdict once a second instead of
        // halting silently.
        while (true) {
            console.write_text(if (pass) &verdict.pass else &verdict.fail);
            for (step) |byte| console.write(byte);
            heap_record.write_fault_landing(&console);
            end_line(&console);
            write_record(&console);
            ets_delay_us(1_000_000);
        }
    }
    write_line(&console, step);
    write_record(&console);
    @import("ble/abi.zig").halt_cache_off();
}

inline fn write_line(console: *Console, step: []const u8) void {
    @setRuntimeSafety(false);
    for (step) |byte| console.write(byte);
    end_line(console);
}

/// The exhaustion line, read with interrupts already masked.
inline fn write_record(console: *Console) void {
    @setRuntimeSafety(false);
    const record = heap_record.snapshot_masked();
    if (record.count == 0) return;
    heap_record.write_line(record, console);
    end_line(console);
}

inline fn end_line(console: *Console) void {
    console.write('\r');
    console.write('\n');
    @import("microzig").chip.peripherals.USB_DEVICE.EP1_CONF.write(.{ .WR_DONE = 1 });
}

/// Writes each byte to the UART0 and USB-Serial-JTAG transmit FIFOs directly,
/// the way ESP-IDF v6.1.1 components/esp_system/panic.c panic_print_char writes
/// its configured consoles, rather than through ROM uart_tx_one_char, whose USB
/// routing depends on ROM state that differs by chip, eFuse and bootloader.
/// Both outputs always get the text, so an app that drives another device on
/// UART0 sees it appended there before the halt. Each stall on a full FIFO
/// lasts at most 50 ms before that byte is dropped on that output; IDF waits
/// for UART0 without a bound.
/// UART_FIFO_REG/UART_STATUS_REG: C3 TRM v1.4 §26.6, C6 TRM v1.2 §27.6,
/// H2 TRM v1.2 §28.6; the 128-byte TX FIFO: H2 TRM v1.2 §28.4.2.
/// EP1/EP1_CONF: C3 TRM v1.4 §30.6, C6 TRM v1.2 §32.7, H2 TRM v1.2 §33.7.
const Console = struct {
    uart_waited_us: u32 = 0,
    usb_waited_us: u32 = 0,

    inline fn write_text(self: *Console, text: []const u8) void {
        @setRuntimeSafety(false);
        for (text) |byte| self.write(byte);
    }

    // One out-of-line copy keeps the fail-stop small; the RAM placement check
    // walks it from the fail-stop.
    pub noinline fn write(self: *Console, byte: u8) linksection(".ram_text") void {
        @setRuntimeSafety(false);
        const peripherals = @import("microzig").chip.peripherals;
        const UART0 = peripherals.UART0;
        const USB_SERIAL_JTAG = peripherals.USB_DEVICE;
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

/// The bench verdicts, RAM constants: a Debug build keeps comptime text as a
/// slice of flash.
const verdict = struct {
    const pass linksection(".dram1.radio_fatal") = "PASS ".*;
    const fail linksection(".dram1.radio_fatal") = "FAIL ".*;
};

inline fn matches(step: []const u8, expected: []const u8) bool {
    @setRuntimeSafety(false);
    if (step.len != expected.len) return false;
    for (step, expected) |byte, want| {
        if (byte != want) return false;
    }
    return true;
}
