//! ESP32-P4-Function-EV-Board schematic v1.5.2, sheets 2 and 5.
const gpio = @import("microzig").hal.gpio;

pub const sd = struct {
    pub const function: gpio.AlternateFunction = .function0;
    pub const clk = gpio.num(43);
    pub const cmd = gpio.num(44);
    pub const data = .{ gpio.num(39), gpio.num(40), gpio.num(41), gpio.num(42) };
    pub const io_ldo = @import("microzig").hal.ldo.Channel.vo4;
    // Q8 powers the card by default. R230 is not fitted and CD only reaches TP10.
};

pub const ethernet = struct {
    pub const rmii_function: gpio.AlternateFunction = .function3;
    pub const ref_clk = gpio.num(50);
    pub const tx_en = gpio.num(49);
    pub const txd = .{ gpio.num(34), gpio.num(35) };
    pub const crs_dv = gpio.num(28);
    pub const rxd = .{ gpio.num(29), gpio.num(30) };
    pub const mdc = gpio.num(31);
    pub const mdio = gpio.num(52);
    pub const phy_reset_n = gpio.num(51);
    pub const phy_address: u5 = 1;
};

pub const uart0_tx = gpio.num(37);
pub const uart0_rx = gpio.num(38);
const selection = @import("p4_console_selection.zig");
pub const console_kind = selection.console(if (@import("p4_board_options").uart_console) .v1_4 else .v1_5);
pub const console = if (console_kind == .uart0)
    @import("p4_uart_console.zig")
else
    @import("microzig").hal.usb_serial_jtag;
pub const console_name = @tagName(console_kind);
