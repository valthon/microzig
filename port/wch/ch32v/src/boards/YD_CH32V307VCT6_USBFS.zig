//! YD-CH32V307VCT6 with `hal.usb` on the USBFS (OTG_FS) controller, whose D-/D+ are PA11/PA12
//! (CH32V20x_30x datasheet V1.0, Table 3-1). Everything else is the YD-CH32V307VCT6 board.
const hal = @import("microzig").hal;
const yd = @import("YD_CH32V307VCT6.zig");

pub const product_string = "YD-CH32V307VCT6";

pub const usb_driver: hal.USB_Driver = .usbfs;
/// USBFS takes its pins when enabled (CH32FV2x_V3x RM v2.2, Table 10-10).
pub const usb_setup: hal.usb.Setup = .{};

pub const clock_preset = yd.clock_preset;
pub const cpu_frequency = yd.cpu_frequency;
pub const uart_setup = yd.uart_setup;
pub const link_led = yd.link_led;
pub const activity_led = yd.activity_led;

/// The YD board's init, then the USBFS clock: 48 MHz from the 96 MHz PLL through USBPRE. RCC_CFGR2
/// bit 31 stays at its reset value 0, the PLL clock; CH32FV2x_V3x RM v2.2 §3.3.5.6 names it
/// USBFSSRC as the USBFS source select, and its RCC_CFGR2 table names it USBHSSRC.
pub fn init() void {
    _ = yd.init();
    hal.clocks.enable_usbfs_clock() catch |err| @panic(@errorName(err));
}
