const microzig = @import("microzig");
const matrix = microzig.chip.peripherals.INTERRUPT_CORE0;
const plic = @import("esp32_c6.zig");

// ESP32-H2 TRM v1.2 §7.5.1 PCR_INTMTX_CONF_REG and ESP-IDF v6.1.1
// soc/esp32h2/register/soc/plic_reg.h use the same layout as C6.
pub const init_interrupt_matrix = plic.init_interrupt_matrix;
pub const cpu_int_enable = plic.cpu_int_enable;
pub const cpu_int_type = plic.cpu_int_type;
pub const cpu_int_clear = plic.cpu_int_clear;
pub const cpu_int_eip_status = plic.cpu_int_eip_status;
pub const cpu_int_thresh = plic.cpu_int_thresh;
pub const cpu_int_pri = plic.cpu_int_pri;

// ESP32-H2 TRM v1.2 §§1.6.2, 1.7 assigns 0, 3, 4, 7 to CLINT.
// ESP-IDF v6.1.1 esp_hw_support/port/esp32h2/esp_cpu_intr.c also reserves 6.
pub const sdk_disabled_interrupt: u5 = 6;
pub const peripheral_interrupt_mask = plic.peripheral_interrupt_mask & ~(@as(u32, 1) << sdk_disabled_interrupt);

pub fn is_peripheral_interrupt(id: u5) bool {
    return peripheral_interrupt_mask & (@as(u32, 1) << id) != 0;
}

// ESP-IDF v6.1.1 components/soc/esp32h2/include/soc/interrupts.h.
pub const Source = enum(u7) {
    pmu = 0,
    efuse = 1,
    lp_rtc_timer = 2,
    lp_ble_timer = 3,
    lp_wdt = 4,
    lp_peri_timeout = 5,
    lp_apm_m0 = 6,
    cpu_intr_from_cpu_0 = 7,
    cpu_intr_from_cpu_1 = 8,
    cpu_intr_from_cpu_2 = 9,
    cpu_intr_from_cpu_3 = 10,
    assist_debug = 11,
    trace = 12,
    cache = 13,
    cpu_peri_timeout = 14,
    bt_mac = 15,
    bt_bb = 16,
    bt_bb_nmi = 17,
    coex = 18,
    ble_timer = 19,
    ble_sec = 20,
    zb_mac = 21,
    gpio = 22,
    gpio_nmi = 23,
    pau = 24,
    hp_peri_timeout = 25,
    hp_apm_m0 = 26,
    hp_apm_m1 = 27,
    hp_apm_m2 = 28,
    hp_apm_m3 = 29,
    spi1 = 30,
    i2s0 = 31,
    uhci0 = 32,
    uart0 = 33,
    uart1 = 34,
    ledc = 35,
    twai0 = 36,
    usb_device = 37,
    rmt = 38,
    i2c_ext0 = 39,
    i2c_ext1 = 40,
    tg0_t0 = 41,
    tg0_wdt = 42,
    tg1_t0 = 43,
    tg1_wdt = 44,
    systimer_target0 = 45,
    systimer_target1 = 46,
    systimer_target2 = 47,
    apb_adc = 48,
    mcpwm0 = 49,
    pcnt = 50,
    parl_io_tx = 51,
    parl_io_rx = 52,
    dma_in_ch0 = 53,
    dma_in_ch1 = 54,
    dma_in_ch2 = 55,
    dma_out_ch0 = 56,
    dma_out_ch1 = 57,
    dma_out_ch2 = 58,
    spi2 = 59,
    aes = 60,
    sha = 61,
    rsa = 62,
    ecc = 63,
    ecdsa = 64,
};

pub const SourceStatus = u65;

pub fn source_status() SourceStatus {
    return matrix.INT_STATUS_REG_0.raw |
        (@as(SourceStatus, matrix.INT_STATUS_REG_1.raw) << 32) |
        (@as(SourceStatus, @as(u1, @truncate(matrix.INT_STATUS_REG_2.raw))) << 64);
}

pub fn source_map(source: Source) *volatile u32 {
    // ESP32-H2 TRM v1.2 §9.6.1, interrupt map registers are contiguous.
    const registers: [*]volatile @TypeOf(matrix.PMU_INTR_MAP) = @ptrCast(&matrix.PMU_INTR_MAP);
    return &registers[@backingInt(source)].raw;
}
