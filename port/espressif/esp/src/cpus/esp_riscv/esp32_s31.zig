// ESP-IDF v6.1.1, soc/esp32s31/include/soc/interrupts.h.
pub const Source = enum(u8) {
    sys_icm = 0,
    axi_perf_mon = 1,
    usb_device = 2,
    sdio_host = 3,
    spi2 = 4,
    spi3 = 5,
    i2s0 = 6,
    i2s1 = 7,
    uhci0 = 8,
    uart0 = 9,
    uart1 = 10,
    uart2 = 11,
    uart3 = 12,
    lcd_cam = 13,
    pwm0 = 14,
    pwm1 = 15,
    pwm2 = 16,
    pwm3 = 17,
    twai0 = 18,
    twai0_timer = 19,
    twai1 = 20,
    twai1_timer = 21,
    rmt = 22,
    i2c0 = 23,
    i2c1 = 24,
    timergrp0_t0 = 25,
    timergrp0_t1 = 26,
    timergrp0_wdt = 27,
    timergrp1_t0 = 28,
    timergrp1_t1 = 29,
    timergrp1_wdt = 30,
    ledc0 = 31,
    ledc1 = 32,
    systimer_target0 = 33,
    systimer_target1 = 34,
    systimer_target2 = 35,
    ahb_pdma_in_ch0 = 36,
    ahb_pdma_in_ch1 = 37,
    ahb_pdma_in_ch2 = 38,
    ahb_pdma_in_ch3 = 39,
    ahb_pdma_in_ch4 = 40,
    ahb_pdma_out_ch0 = 41,
    ahb_pdma_out_ch1 = 42,
    ahb_pdma_out_ch2 = 43,
    ahb_pdma_out_ch3 = 44,
    ahb_pdma_out_ch4 = 45,
    asrc_chnl0 = 46,
    asrc_chnl1 = 47,
    axi_pdma_in_ch0 = 48,
    axi_pdma_in_ch1 = 49,
    axi_pdma_in_ch2 = 50,
    axi_pdma_out_ch0 = 51,
    axi_pdma_out_ch1 = 52,
    axi_pdma_out_ch2 = 53,
    rsa = 54,
    aes = 55,
    sha = 56,
    ecc = 57,
    ecdsa = 58,
    km = 59,
    rma = 60,
    gpio0 = 61,
    gpio1 = 62,
    gpio2 = 63,
    gpio3 = 64,
    cpu_interrupt_0 = 65,
    cpu_interrupt_1 = 66,
    cpu_interrupt_2 = 67,
    cpu_interrupt_3 = 68,
    cache = 69,
    cpu_apm_m0 = 70,
    cpu_apm_m1 = 71,
    cpu_apm_m2 = 72,
    cpu_apm_m3 = 73,
    hp_mem_apm_m0 = 74,
    hp_mem_apm_m1 = 75,
    hp_mem_apm_m2 = 76,
    hp_mem_apm_m3 = 77,
    hp_mem_apm_m4 = 78,
    hp_mem_apm_m5 = 79,
    cpu_peri0_timeout = 80,
    cpu_peri1_timeout = 81,
    hp_peri0_timeout = 82,
    hp_peri1_timeout = 83,
    hp_apm_m0 = 84,
    hp_apm_m1 = 85,
    hp_apm_m2 = 86,
    hp_apm_m3 = 87,
    hp_apm_m4 = 88,
    hp_apm_m5 = 89,
    hp_apm_m6 = 90,
    hp_peri0_pms = 91,
    hp_peri1_pms = 92,
    cpu0_peri_pms = 93,
    cpu1_peri_pms = 94,
    mspi_flash = 95,
    lpi = 96,
    pmt = 97,
    sbd = 98,
    usb_otghs = 99,
    usb_otghs_endp_multi_proc = 100,
    jpeg = 101,
    ppa = 102,
    core0_trace = 103,
    core1_trace = 104,
    dma2d_in_ch0 = 105,
    dma2d_in_ch1 = 106,
    dma2d_in_ch2 = 107,
    dma2d_out_ch0 = 108,
    dma2d_out_ch1 = 109,
    dma2d_out_ch2 = 110,
    dma2d_out_ch3 = 111,
    mspi_psram = 112,
    hp_sysreg = 113,
    pcnt0 = 114,
    pcnt1 = 115,
    hp_pau = 116,
    hp_parlio_rx = 117,
    hp_parlio_tx = 118,
    assist_debug = 119,
    modem_wifi_mac = 120,
    modem_wifi_mac_nmi = 121,
    modem_wifi_pwr = 122,
    modem_wifi_bb = 123,
    modem_bt_mac = 124,
    modem_bt_bb = 125,
    modem_bt_bb_nmi = 126,
    modem_lp_timer = 127,
    modem_coex = 128,
    modem_ble_timer = 129,
    modem_ble_sec = 130,
    modem_i2c_mst = 131,
    modem_zb_mac = 132,
    modem_bt_mac_int1 = 133,
    cordic = 134,
    zero_det = 135,
    lp_wdt = 136,
    lp_timer_reg_0 = 137,
    lp_timer_reg_1 = 138,
    mb_hp = 139,
    mb_lp = 140,
    pmu_reg_0 = 141,
    pmu_reg_1 = 142,
    lp_anaperi = 143,
    lp_adc = 144,
    lp_dac = 145,
    lp_gpio = 146,
    lp_i2c = 147,
    lp_spi = 148,
    lp_touch = 149,
    lp_tsens = 150,
    lp_uart = 151,
    lp_efuse = 152,
    lp_sw = 153,
    lp_trng = 154,
    lp_sysreg = 155,
    lp_apm_m0 = 156,
    lp_apm_m1 = 157,
    lp_apm_m2 = 158,
    lp_apm_m3 = 159,
    lp_peri0_pms = 160,
    lp_peri1_pms = 161,
    lp_huk = 162,
    lp_peri_timeout = 163,
    lp_ahb_pdma_in_ch0 = 164,
    lp_ahb_pdma_in_ch1 = 165,
    lp_ahb_pdma_out_ch0 = 166,
    lp_ahb_pdma_out_ch1 = 167,
    lp_sw_invalid_sleep = 168,
};

const std = @import("std");
const microzig = @import("microzig");
const clic = @import("clic.zig");
const matrix = microzig.chip.peripherals.INTERRUPT_CORE0;
const peer_matrix = microzig.chip.peripherals.INTERRUPT_CORE1;
const Map = @FieldType(@TypeOf(matrix.*), "CORE_0_INTR_MAP0");
pub const SourceStatus = u192;

pub const parked_line = 22;
pub const threshold_access: clic.ThresholdAccess = .csr;

/// ESP-IDF v6.1.1 riscv/include/riscv/rv_utils.h:91-99.
pub inline fn core_id() u1 {
    return @truncate(microzig.cpu.csr.mhartid.read());
}

pub inline fn source_map(source: Source) *volatile Map {
    const maps: *volatile [169]Map = if (core_id() == 0)
        @ptrCast(&matrix.CORE_0_INTR_MAP0)
    else
        @ptrCast(&peer_matrix.CORE_1_INTR_MAP0);
    comptime std.debug.assert(@offsetOf(@TypeOf(matrix.*), "CORE_0_INTR_MAP168") == 168 * @sizeOf(Map));
    comptime std.debug.assert(@offsetOf(@TypeOf(peer_matrix.*), "CORE_1_INTR_MAP168") == 168 * @sizeOf(Map));
    return &maps[@backingInt(source)];
}

pub fn source_status() SourceStatus {
    const Word = @FieldType(@TypeOf(matrix.*), "CORE_0_INTR_STATUS0");
    comptime std.debug.assert(@offsetOf(@TypeOf(matrix.*), "CORE_0_INTR_STATUS5") - @offsetOf(@TypeOf(matrix.*), "CORE_0_INTR_STATUS0") == 5 * @sizeOf(Word));
    comptime std.debug.assert(@offsetOf(@TypeOf(peer_matrix.*), "CORE_1_INTR_STATUS5") - @offsetOf(@TypeOf(peer_matrix.*), "CORE_1_INTR_STATUS0") == 5 * @sizeOf(Word));
    const words: *volatile [6]Word = if (core_id() == 0)
        @ptrCast(&matrix.CORE_0_INTR_STATUS0)
    else
        @ptrCast(&peer_matrix.CORE_1_INTR_STATUS0);
    var result: SourceStatus = 0;
    inline for (0..6) |index| {
        result |= @as(SourceStatus, words[index].read().INT_STATUS_0) << (index * 32);
    }
    return result;
}
