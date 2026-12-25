// Simplicity SDK 2026.12.0 masks include these bits without naming fields.
// Match the exact missing bits so that a lost or newly added field fails generation.
pub const mask_gaps = [_]struct { []const u8, u32 }{
    .{ "_CMU_RADIOCLKCTRL", 0x2 },
    .{ "_CMU_STATUS", 0x38000 },
    .{ "_CMU_SYSCLKCTRL", 0x100 },
    .{ "_DCDC_IEN", 0x100 },
    .{ "_DCDC_IF", 0x100 },
    .{ "_DCDC_STATUS", 0x500 },
    .{ "_DCDC_SYNCBUSY", 0x70 },
    .{ "_DEVINFO_EMUTEMP", 0x1FFF0000 },
    .{ "_EMU_BOD3SENSE", 0x70 },
    .{ "_EMU_CMD", 0x200 },
    .{ "_EMU_IEN", 0x40000 },
    .{ "_EMU_IF", 0x40000 },
    .{ "_EMU_RSTCAUSE", 0x6D000 },
    .{ "_EMU_RSTCTRL", 0xC006C102 },
    .{ "_EMU_STATUS", 0xFFFFE800 },
    .{ "_GPCRC_CMD", 0x80000000 },
    .{ "_GPIO_CMU_ROUTEEN", 0x8 },
    .{ "_HFXO_BUFOUTCTRL", 0x40000000 },
    .{ "_HFXO_CFG", 0xA0000000 },
    .{ "_HFXO_CTRL", 0x80000000 },
    .{ "_HFXO_STATUS", 0x40000 },
    .{ "_IADC_STATUS", 0xC00 },
    .{ "_SMU_PPUPATD0", 0x1 },
    .{ "_SMU_PPUSATD0", 0x1 },
    .{ "_SYSCFG_CHIPREVHW", 0xFF000000 },
    .{ "_SYSRTC_STATUS", 0x4 },
    .{ "_SYSRTC_SYNCBUSY", 0x8 },
    .{ "_USART_CTRLX", 0x80000000 },
    .{ "_USART_IRCTRL", 0x80 },
};

// Instance restrictions on top of the SDK's common C register layouts.
pub const exclusions = [_]struct { instance: []const u8, register: []const u8, field: ?[]const u8 = null, mode: ?[]const u8 = null }{
    // EFR32xG24 RM Rev. 1.1 §§21.3.2.14, 21.3.2.16, 21.3.2.18.
    .{ .instance = "EUSART1", .register = "_EUSART_IRLFCFG" },
    .{ .instance = "EUSART1", .register = "_EUSART_CFG1", .field = "TXDMAWU" },
    .{ .instance = "EUSART1", .register = "_EUSART_CFG1", .field = "RXDMAWU" },
    .{ .instance = "EUSART1", .register = "_EUSART_IF", .field = "CSWU" },
    .{ .instance = "EUSART1", .register = "_EUSART_IEN", .field = "CSWU" },
    // EFR32MG24 datasheet Rev. 1.2, Table 2.1: this ordering code has
    // Normal IADC mode only. RM §§23.3.3–23.3.4 tie OSRHA and the 2.5 V
    // reference range to High-Accuracy mode.
    .{ .instance = "IADC0", .register = "_IADC_CFG", .field = "ADCMODE", .mode = "HIGHSPEED" },
    .{ .instance = "IADC0", .register = "_IADC_CFG", .field = "ADCMODE", .mode = "HIGHACCURACY" },
    .{ .instance = "IADC0", .register = "_IADC_CFG", .field = "OSRHA" },
    .{ .instance = "IADC0", .register = "_IADC_CFG", .field = "REFSEL", .mode = "VREF2P5" },
    // RM §§9.3.3.2.1 and 9.3.5.2. EM23 on-demand applies to HFRCOEM23.
    .{ .instance = "HFRCO0", .register = "_HFRCO_CTRL", .field = "EM23ONDEMAND" },
};
