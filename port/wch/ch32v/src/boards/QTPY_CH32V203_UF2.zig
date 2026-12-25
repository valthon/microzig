//! Adafruit QT Py CH32V203 with the image behind the resident UF2 loader
//! (port/wch/ch32v/uf2_loader). The image must poll a `uf2_loader.Guard`.
const board = @import("QTPY_CH32V203.zig");

pub const uf2_loader = @import("uf2_loader.zig");

pub const product_string = board.product_string;
pub const usb_serial = board.usb_serial;
pub const selftest_serial_string = board.selftest_serial_string;
pub const usb_driver = board.usb_driver;
pub const usb_setup = board.usb_setup;
pub const clock_preset = board.clock_preset;
pub const cpu_frequency = board.cpu_frequency;
pub const pins = board.pins;
pub const uart_setup = board.uart_setup;
pub const i2c_setup = board.i2c_setup;
pub const spi_setup = board.spi_setup;
pub const init = board.init;
