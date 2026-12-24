const std = @import("std");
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
pub const irq_share = @import("irq_share.zig");
const can_resources = @import("can_resources.zig");
const can_use = can_resources.use;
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
    /// Called by `irq_share.dispatch` on vectors 35 and 36 after the USBD and CAN1 services:
    /// the place for an application that schedules foreground polling from the USB interrupt.
    usbd_interrupt_hook: ?*const fn () void = null,
    /// The application's USB_LP_CAN1_RX0 handler calls `irq_share.dispatch()`. Without it,
    /// such a handler is a compile error in an image that declares `ch32v_usbd` true
    /// ("Merged-stage gate installation" in docs/design/usb-device.md).
    usbd_vector_from_application: bool = false,
};

const shared_owners: irq_share.Owners = .{ .usbd = can_resources.usbd, .can1 = can_use.enables_can1() };
const shared_default: ?microzig.cpu.InterruptHandler =
    if (irq_share.supplies_default(shared_owners)) irq_share.handler else null;

/// The vector table's rule for an application handler on a vector USBD shares with CAN1, or
/// null for every other vector (`cpus/main.zig: generate_vector_table`).
pub fn application_handler_rule(comptime name: []const u8) ?irq_share.Verdict {
    const line: irq_share.Line = if (std.mem.eql(u8, name, "USB_HP_CAN1_TX"))
        .usb_hp_can1_tx
    else if (std.mem.eql(u8, name, "USB_LP_CAN1_RX0"))
        .usb_lp_can1_rx0
    else
        return null;
    return irq_share.handler_verdict(
        shared_owners,
        line,
        microzig.options.overwrite_hal_interrupts,
        microzig.options.hal.usbd_vector_from_application,
    );
}

pub const usbd_vector_message = irq_share.usbd_vector_message;

pub const default_interrupts: microzig.cpu.InterruptOptions = .{
    .NMI = clocks.css_nmi,
    // TIM2 rollover extends the HAL time base when `.tim2` is selected.
    .TIM2 = if (time.uses_tim2()) time.tim2_handler else null,
    .USB_HP_CAN1_TX = shared_default,
    .USB_LP_CAN1_RX0 = shared_default,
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
