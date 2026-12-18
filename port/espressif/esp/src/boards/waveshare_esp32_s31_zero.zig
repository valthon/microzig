//! Waveshare ESP32-S31-Zero schematic, revision 8feb078e, page 1.
const gpio = @import("microzig").hal.gpio;

pub const rgb_data = gpio.num(60);
pub const boot = gpio.num(61);
pub const usb_dm = gpio.num(33);
pub const usb_dp = gpio.num(34);
pub const uart0_tx = gpio.num(58);
pub const uart0_rx = gpio.num(59);
