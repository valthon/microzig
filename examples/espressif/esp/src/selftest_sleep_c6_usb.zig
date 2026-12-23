//! Recovery for C6 sleep self-tests that require an attached USB console.
const microzig = @import("microzig");
const wdt = microzig.hal.wdt;
const usb = microzig.chip.peripherals.USB_DEVICE;

pub fn reset_if_detached() void {
    if (usb.CONF0.read().USB_PAD_ENABLE != 0) return;
    // Sleep leaves the pads off when BBPLL cannot be restored. Use the
    // RTC watchdog, clocked independently of BBPLL (C6 TRM v1.2 §15.2.2.2).
    // A fresh boot waits for the host to arm another trial.
    const off: wdt.RtcStage = .{ .timeout = 0 };
    wdt.Rtc.configure(.{ .{ .action = .reset_system, .timeout = 4096 }, off, off, off });
    while (true) asm volatile ("nop");
}
