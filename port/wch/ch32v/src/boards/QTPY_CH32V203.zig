//! Adafruit QT Py CH32V203 (CH32V203G6U6).
//! https://learn.adafruit.com/adafruit-qt-py-ch32v203/pinouts
const hal = @import("microzig").hal;
const Pin = hal.gpio.Pin;

pub const product_string = "Adafruit QT Py CH32V203";
pub const usb_serial = "someserial";
pub const selftest_serial_string = "CH32V-SELFTEST";

pub const usb_driver: hal.USB_Driver = .usbd;
pub const usb_setup: hal.usb.Setup = .{
    .dm_pin = Pin.init(0, 11), // PA11
    .dp_pin = Pin.init(0, 12), // PA12
};

// The board has no HSE or LSE crystal.
pub const clock_preset: hal.clocks.Preset = .{
    .source = .hsi,
    .target_frequency = 48_000_000,
};
pub const cpu_frequency = clock_preset.target_frequency;

pub fn init() void {
    hal.clocks.ensure_ready() catch |err| @panic(@errorName(err));
    hal.clocks.enable_usbd_clock() catch |err| @panic(@errorName(err));
}

pub const pins = struct {
    pub const a0 = Pin.init(1, 1); // PB1
    pub const a1 = Pin.init(1, 0); // PB0
    pub const a2 = Pin.init(0, 1); // PA1
    pub const a3 = Pin.init(0, 0); // PA0

    pub const tx = Pin.init(0, 2); // PA2
    pub const rx = Pin.init(0, 3); // PA3
    pub const sck = Pin.init(0, 5); // PA5
    pub const miso = Pin.init(0, 6); // PA6
    pub const mosi = Pin.init(0, 7); // PA7
    pub const sda = Pin.init(1, 7); // PB7
    pub const scl = Pin.init(1, 6); // PB6

    pub const neopixel = Pin.init(0, 4); // PA4
    pub const boot0 = Pin.init(1, 8); // PB8
};

pub const uart_setup: hal.usart.Setup = .{
    .instance = .USART2,
    .tx_pin = pins.tx,
    .rx_pin = pins.rx,
};

pub const i2c_setup: hal.i2c.Setup = .{
    .instance = hal.i2c.instance.I2C1,
    .scl_pin = pins.scl,
    .sda_pin = pins.sda,
};

pub const spi_setup: hal.spi.Setup = .{
    .instance = hal.spi.instance.SPI1,
    .sck_pin = pins.sck,
    .miso_pin = pins.miso,
    .mosi_pin = pins.mosi,
};
