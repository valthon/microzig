//! Model of the ESP32-C6 PCR clock enable and reset bits for the startup tests.
pub const config = .{ .chip_name = "ESP32-C6" };

pub const interrupt = struct {
    pub fn enter_critical_section() struct {
        pub fn leave(_: @This()) void {}
    } {
        return .{};
    }
};

pub const chip = struct {
    pub const peripherals = struct {
        pub const PCR: PcrRegisters = .{};
        pub const INTPRI = struct {};
    };
};

const PcrRegisters = struct {
    UART0_CONF: Register("UART0_CLK_EN", "UART0_RST_EN") = .{},
    UART1_CONF: Register("UART1_CLK_EN", "UART1_RST_EN") = .{},
    MSPI_CONF: Register("MSPI_CLK_EN", "MSPI_RST_EN") = .{},
    I2C_CONF: Register("I2C_CLK_EN", "I2C_RST_EN") = .{},
    UHCI_CONF: Register("UHCI_CLK_EN", "UHCI_RST_EN") = .{},
    RMT_CONF: Register("RMT_CLK_EN", "RMT_RST_EN") = .{},
    LEDC_CONF: Register("LEDC_CLK_EN", "LEDC_RST_EN") = .{},
    TIMERGROUP0_CONF: Register("TG0_CLK_EN", "TG0_RST_EN") = .{},
    TIMERGROUP1_CONF: Register("TG1_CLK_EN", "TG1_RST_EN") = .{},
    SYSTIMER_CONF: Register("SYSTIMER_CLK_EN", "SYSTIMER_RST_EN") = .{},
    TWAI0_CONF: Register("TWAI0_CLK_EN", "TWAI0_RST_EN") = .{},
    TWAI1_CONF: Register("TWAI1_CLK_EN", "TWAI1_RST_EN") = .{},
    I2S_CONF: Register("I2S_CLK_EN", "I2S_RST_EN") = .{},
    SARADC_CONF: Register("SARADC_CLK_EN", "SARADC_RST_EN") = .{},
    TSENS_CLK_CONF: Register("TSENS_CLK_EN", "TSENS_RST_EN") = .{},
    USB_DEVICE_CONF: Register("USB_DEVICE_CLK_EN", "USB_DEVICE_RST_EN") = .{},
    INTMTX_CONF: Register("INTMTX_CLK_EN", "INTMTX_RST_EN") = .{},
    PCNT_CONF: Register("PCNT_CLK_EN", "PCNT_RST_EN") = .{},
    ETM_CONF: Register("ETM_CLK_EN", "ETM_RST_EN") = .{},
    PWM_CONF: Register("PWM_CLK_EN", "PWM_RST_EN") = .{},
    PARL_IO_CONF: Register("PARL_CLK_EN", "PARL_RST_EN") = .{},
    SDIO_SLAVE_CONF: Register("SDIO_SLAVE_CLK_EN", "SDIO_SLAVE_RST_EN") = .{},
    PVT_MONITOR_CONF: Register("PVT_MONITOR_CLK_EN", "PVT_MONITOR_RST_EN") = .{},
    GDMA_CONF: Register("GDMA_CLK_EN", "GDMA_RST_EN") = .{},
    SPI2_CONF: Register("SPI2_CLK_EN", "SPI2_RST_EN") = .{},
    AES_CONF: Register("AES_CLK_EN", "AES_RST_EN") = .{},
    SHA_CONF: Register("SHA_CLK_EN", "SHA_RST_EN") = .{},
    RSA_CONF: Register("RSA_CLK_EN", "RSA_RST_EN") = .{},
    ECC_CONF: Register("ECC_CLK_EN", "ECC_RST_EN") = .{},
    DS_CONF: Register("DS_CLK_EN", "DS_RST_EN") = .{},
    HMAC_CONF: Register("HMAC_CLK_EN", "HMAC_RST_EN") = .{},
    IOMUX_CONF: Register("IOMUX_CLK_EN", "IOMUX_RST_EN") = .{},
    MEM_MONITOR_CONF: Register("MEM_MONITOR_CLK_EN", "MEM_MONITOR_RST_EN") = .{},
    REGDMA_CONF: Register("REGDMA_CLK_EN", "REGDMA_RST_EN") = .{},
    RETENTION_CONF: Register("RETENTION_CLK_EN", "RETENTION_RST_EN") = .{},
    TRACE_CONF: Register("TRACE_CLK_EN", "TRACE_RST_EN") = .{},
    ASSIST_CONF: Register("ASSIST_CLK_EN", "ASSIST_RST_EN") = .{},
    CACHE_CONF: Register("CACHE_CLK_EN", "CACHE_RST_EN") = .{},
    MODEM_APB_CONF: Register("MODEM_APB_CLK_EN", "MODEM_RST_EN") = .{},
};

/// Holds only the clock enable (bit 0) and the reset (bit 1). The other fields of the register are
/// not modelled, and the hardware places the two bits elsewhere in `TSENS_CLK_CONF`.
pub fn Register(comptime clock_enable: []const u8, comptime reset: []const u8) type {
    return struct {
        var stored: u2 = 0b01;
        var reset_with_clock = false;

        const Self = @This();
        const Fields = @Struct(.@"packed", u2, &.{ clock_enable, reset }, &.{ u1, u1 }, &.{ .{}, .{} });

        /// Sets what the last boot left in the register.
        pub fn start(_: Self, left: u2) void {
            stored = left;
            reset_with_clock = false;
        }

        pub fn value(_: Self) u2 {
            return stored;
        }

        /// Whether the block was in reset with its clock on since `start`.
        pub fn was_reset_with_clock(_: Self) bool {
            return reset_with_clock;
        }

        pub fn read(_: Self) Fields {
            return @bitCast(stored);
        }

        pub fn write_raw(_: Self, bits: u2) void {
            stored = bits;
            if (bits == 0b11) reset_with_clock = true;
        }
    };
}
