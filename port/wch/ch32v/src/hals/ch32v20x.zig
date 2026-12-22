const microzig = @import("microzig");

pub const drivers = @import("drivers.zig");
pub const pins = @import("pins.zig");
pub const gpio = @import("gpio.zig");
pub const clocks = @import("clocks.zig");
pub const time = @import("time.zig");
pub const systick_deadline = @import("systick_deadline.zig");
pub const dma_bounds = @import("dma_bounds.zig");
pub const flag_clear = @import("flag_clear.zig");
pub const flash = @import("flash.zig");
pub const watchdog = @import("watchdog.zig");
pub const rtc = @import("rtc.zig");
pub const backup = @import("backup.zig");
pub const power = @import("power.zig");
pub const can = @import("can.zig");
const irq_share = @import("irq_share.zig");
const can_use = @import("can_resources.zig").use;
pub const Claim = @import("claim.zig").Claim;
pub const adc = @import("adc.zig");
pub const timer = @import("timer.zig");
pub const i2c = @import("i2c.zig");
pub const usart = @import("usart.zig");
pub const spi = @import("spi.zig");
pub const dma = @import("dma.zig");
pub const USB_Driver = enum { usbd, usbfs };

pub const usb = if (microzig.config.has_board and @hasDecl(microzig.board, "usb_driver"))
    switch (microzig.board.usb_driver) {
        .usbd => @import("usbd.zig"),
        .usbfs => @import("usbfs.zig"),
    }
else
    @import("usbfs.zig");

/// HSI (High Speed Internal) oscillator frequency
/// This is the fixed internal RC oscillator frequency for CH32V20x
pub const hsi_frequency: u32 = 8_000_000; // 8 MHz

/// Startup options an application sets in `microzig_options.hal`: the time base, its
/// `use_tim2_timebase` alias and the clock preset (docs/design/ch32v-startup.md).
pub const HAL_Options = struct {
    timebase: ?time.Timebase = null,
    use_tim2_timebase: ?bool = null,
    clock_preset: ?clocks.Preset = clocks.board_preset(),
};

pub const default_interrupts: microzig.cpu.InterruptOptions = .{
    .NMI = clocks.css_nmi,
    // TIM2 rollover extends the HAL time base when `.tim2` is selected.
    .TIM2 = if (time.uses_tim2()) time.tim2_handler else null,
    .USB_HP_CAN1_TX = if (can_use.enables_can1()) irq_share.dispatch else null,
    .USB_LP_CAN1_RX0 = if (can_use.enables_can1()) irq_share.dispatch else null,
    .CAN1_RX1 = if (can_use.enables_can1()) can.can1_interrupt else null,
    .CAN1_SCE = if (can_use.enables_can1()) can.can1_interrupt else null,
};

pub fn init() void {
    clocks.ensure_ready() catch |err| @panic(@errorName(err));
}

test "hal tests" {
    _ = clocks;
    _ = dma;
    _ = gpio;
    _ = time;
    _ = i2c;
    _ = usart;
    _ = spi;
    _ = usb;
}
