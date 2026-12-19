const microzig = @import("microzig");
const variant = @import("variant").chip;
pub const d8c = variant == .v30x_d8c or variant == .v307;
pub const sdio = if (variant == .v307) @import("sdio.zig") else void;
pub const eth = if (variant == .v307) @import("eth.zig") else void;
pub const pins = @import("pins.zig");
pub const gpio = @import("gpio.zig");
pub const clocks = @import("clocks.zig");
pub const time = @import("time.zig");
pub const dma = @import("dma.zig");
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
pub const usb = @import("usbhs.zig");
pub const usbd = @import("usbd.zig");
pub const usbfs = @import("usbfs.zig");

/// HSI (High Speed Internal) oscillator frequency
/// This is the fixed internal RC oscillator frequency for CH32V30x
pub const hsi_frequency: u32 = 8_000_000; // 8 MHz

/// Startup options an application sets in `microzig_options.hal`: the time base, its
/// `use_tim2_timebase` alias and the clock preset (docs/design/ch32v-startup.md).
pub const HAL_Options = struct {
    timebase: ?time.Timebase = null,
    use_tim2_timebase: ?bool = null,
    clock_preset: ?clocks.Preset = clocks.board_preset(),
};

/// Default interrupt handlers provided by the HAL
pub const default_interrupts: microzig.cpu.InterruptOptions = .{
    .NMI = clocks.css_nmi,
    .TIM2 = if (time.uses_tim2()) time.tim2_handler else null,
    .USB_HP_CAN1_TX = if (can_use.enables_can1()) irq_share.dispatch else null,
    .USB_LP_CAN1_RX0 = if (can_use.enables_can1()) irq_share.dispatch else null,
    .CAN1_RX1 = if (can_use.enables_can1()) can.can1_interrupt else null,
    .CAN1_SCE = if (can_use.enables_can1()) can.can1_interrupt else null,
    .CAN2_TX = if (can.has_can2 and can_use.enables_can2()) can.can2_interrupt else null,
    .CAN2_RX0 = if (can.has_can2 and can_use.enables_can2()) can.can2_interrupt else null,
    .CAN2_RX1 = if (can.has_can2 and can_use.enables_can2()) can.can2_interrupt else null,
    .CAN2_SCE = if (can.has_can2 and can_use.enables_can2()) can.can2_interrupt else null,
};

/// Initialize HAL subsystems used by default
pub fn init() void {
    clocks.ensure_ready() catch |err| @panic(@errorName(err));
}
