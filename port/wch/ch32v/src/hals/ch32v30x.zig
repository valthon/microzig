const microzig = @import("microzig");
pub const d8c = @import("variant").d8c;
pub const sdio = if (@import("variant").ethernet) @import("sdio.zig") else void;
pub const eth = if (@import("variant").ethernet) @import("eth.zig") else void;
pub const pins = @import("pins.zig");
pub const gpio = @import("gpio.zig");
pub const clocks = @import("clocks.zig");
pub const time = @import("time.zig");
pub const dma = @import("dma.zig");
pub const i2c = @import("i2c.zig");
pub const usart = @import("usart.zig");
pub const usb = @import("usbhs.zig");
pub const usbfs = @import("usbfs.zig");

/// HSI (High Speed Internal) oscillator frequency
/// This is the fixed internal RC oscillator frequency for CH32V30x
pub const hsi_frequency: u32 = 8_000_000; // 8 MHz

/// Default interrupt handlers provided by the HAL
pub const default_interrupts: microzig.cpu.InterruptOptions = .{
    .TIM2 = time.tim2_handler,
};

/// Initialize HAL subsystems used by default
pub fn init() void {
    time.init();
}
