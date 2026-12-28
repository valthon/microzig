//! Model of the ESP32-H2 PCR clock enable and reset bits for the startup tests.
const c6 = @import("test_system_c6_microzig.zig");
const Register = c6.Register;

pub const config = .{ .chip_name = "ESP32-H2" };
pub const interrupt = c6.interrupt;

pub const chip = struct {
    pub const peripherals = struct {
        pub const PCR: PcrRegisters = .{};
        pub const INTPRI = struct {};
    };
};

const PcrRegisters = struct {
    UART0_CONF: Register("UART0_CLK_EN", "UART0_RST_EN") = .{},
    UART1_CONF: Register("UART1_CLK_EN", "UART1_RST_EN") = .{},
    TIMERGROUP0_CONF: Register("TG0_CLK_EN", "TG0_RST_EN") = .{},
    TIMERGROUP1_CONF: Register("TG1_CLK_EN", "TG1_RST_EN") = .{},
    SYSTIMER_CONF: Register("SYSTIMER_CLK_EN", "SYSTIMER_RST_EN") = .{},
    USB_DEVICE_CONF: Register("USB_DEVICE_CLK_EN", "USB_DEVICE_RST_EN") = .{},
    IOMUX_CONF: Register("IOMUX_CLK_EN", "IOMUX_RST_EN") = .{},
    I2C0_CONF: Register("I2C0_CLK_EN", "I2C0_RST_EN") = .{},
    I2C1_CONF: Register("I2C1_CLK_EN", "I2C1_RST_EN") = .{},
    I2S_CONF: Register("I2S_CLK_EN", "I2S_RST_EN") = .{},
    TWAI0_CONF: Register("TWAI0_CLK_EN", "TWAI0_RST_EN") = .{},
    PCNT_CONF: Register("PCNT_CLK_EN", "PCNT_RST_EN") = .{},
    PWM_CONF: Register("PWM_CLK_EN", "PWM_RST_EN") = .{},
    RMT_CONF: Register("RMT_CLK_EN", "RMT_RST_EN") = .{},
    GDMA_CONF: Register("GDMA_CLK_EN", "GDMA_RST_EN") = .{},
    SPI2_CONF: Register("SPI2_CLK_EN", "SPI2_RST_EN") = .{},
    MODEM_CONF: Register("MODEM_CLK_EN", "MODEM_RST_EN") = .{},
};
