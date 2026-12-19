//! ESP-IDF v6.1.1 soc/esp32p4/include/soc/{interrupts,clic_reg}.h.
const std = @import("std");
const peripherals = @import("microzig").chip.peripherals;
const clic = @import("clic.zig");
const matrix = peripherals.INTERRUPT_CORE0;
const map0 = &peripherals.P4_INTERRUPT_MAP.MAP0;
const Map = @TypeOf(map0.*);

pub const parked_line = 22;
pub const threshold_access: clic.ThresholdAccess = if (std.Target.riscv.featureSetHas(@import("builtin").cpu.features, .b)) .csr else .mmio;
pub const Source = if (threshold_access == .csr) AllSources else v1_sources();
pub const SourceStatus = u160;

pub fn level_config() @TypeOf(if (threshold_access == .csr) &peripherals.CLIC_V3_CONFIG.INT_CONFIG else &peripherals.CLIC.INT_CONFIG) {
    return if (threshold_access == .csr) &peripherals.CLIC_V3_CONFIG.INT_CONFIG else &peripherals.CLIC.INT_CONFIG;
}

pub fn source_map(source: Source) *volatile Map {
    const maps: *volatile [136]Map = @ptrCast(map0);
    comptime {
        std.debug.assert(@offsetOf(@TypeOf(matrix.*), "ASSIST_DEBUG_INT_MAP") == 127 * @sizeOf(Map));
        std.debug.assert(@offsetOf(@TypeOf(matrix.*), "AXI_PERF_MON_INT_MAP") == 135 * @sizeOf(Map));
    }
    return &maps[@backingInt(source)];
}

pub fn source_status() SourceStatus {
    var result: SourceStatus = 0;
    inline for (0..4) |index| {
        const reg = @field(matrix, std.fmt.comptimePrint("INTR_STATUS_REG_{d}", .{index}));
        result |= @as(SourceStatus, reg.raw) << (index * 32);
    }
    if (threshold_access == .csr)
        result |= @as(SourceStatus, matrix.INTR_STATUS_REG_4.raw & 0x7) << 133;
    return result;
}

fn v1_sources() type {
    const names = @typeInfo(AllSources).@"enum".field_names;
    const all_values = @typeInfo(AllSources).@"enum".field_values;
    var values: [128]u8 = undefined;
    for (&values, all_values[0..values.len]) |*value, source| value.* = source;
    return @Enum(u8, .exhaustive, names[0..values.len], &values);
}

const AllSources = enum(u8) {
    lp_rtc = 0,
    lp_wdt = 1,
    lp_timer_reg0 = 2,
    lp_timer_reg1 = 3,
    mb_hp = 4,
    mb_lp = 5,
    pmu_0 = 6,
    pmu_1 = 7,
    lp_anaperi = 8,
    lp_adc = 9,
    lp_gpio = 10,
    lp_i2c = 11,
    lp_i2s = 12,
    lp_spi = 13,
    lp_touch = 14,
    lp_tsens = 15,
    lp_uart = 16,
    lp_efuse = 17,
    lp_sw = 18,
    lp_sysreg = 19,
    lp_huk = 20,
    sys_icm = 21,
    usb_device = 22,
    sdio_host = 23,
    dw_gdma = 24,
    spi2 = 25,
    spi3 = 26,
    i2s0 = 27,
    i2s1 = 28,
    i2s2 = 29,
    uhci0 = 30,
    uart0 = 31,
    uart1 = 32,
    uart2 = 33,
    uart3 = 34,
    uart4 = 35,
    lcd_cam = 36,
    adc = 37,
    pwm0 = 38,
    pwm1 = 39,
    twai0 = 40,
    twai1 = 41,
    twai2 = 42,
    rmt = 43,
    i2c0 = 44,
    i2c1 = 45,
    tg0_t0 = 46,
    tg0_t1 = 47,
    tg0_wdt_level = 48,
    tg1_t0 = 49,
    tg1_t1 = 50,
    tg1_wdt_level = 51,
    ledc = 52,
    systimer_target0 = 53,
    systimer_target1 = 54,
    systimer_target2 = 55,
    ahb_pdma_in_ch0 = 56,
    ahb_pdma_in_ch1 = 57,
    ahb_pdma_in_ch2 = 58,
    ahb_pdma_out_ch0 = 59,
    ahb_pdma_out_ch1 = 60,
    ahb_pdma_out_ch2 = 61,
    axi_pdma_in_ch0 = 62,
    axi_pdma_in_ch1 = 63,
    axi_pdma_in_ch2 = 64,
    axi_pdma_out_ch0 = 65,
    axi_pdma_out_ch1 = 66,
    axi_pdma_out_ch2 = 67,
    rsa = 68,
    aes = 69,
    sha = 70,
    ecc = 71,
    ecdsa = 72,
    km = 73,
    gpio0 = 74,
    gpio1 = 75,
    gpio2 = 76,
    gpio3 = 77,
    gpio_pad_comp = 78,
    cpu_interrupt_0 = 79,
    cpu_interrupt_1 = 80,
    cpu_interrupt_2 = 81,
    cpu_interrupt_3 = 82,
    cache = 83,
    mspi = 84,
    csi_bridge = 85,
    dsi_bridge = 86,
    csi = 87,
    dsi = 88,
    gmii_phy = 89,
    lpi = 90,
    pmt = 91,
    eth_mac = 92,
    usb_otg = 93,
    usb_otg_endp_multi_proc = 94,
    jpeg = 95,
    ppa = 96,
    core0_trace = 97,
    core1_trace = 98,
    hp_core_ctrl = 99,
    isp = 100,
    i3c_mst = 101,
    i3c_slv = 102,
    usb_otg11_ch0 = 103,
    dma2d_in_ch0 = 104,
    dma2d_in_ch1 = 105,
    dma2d_out_ch0 = 106,
    dma2d_out_ch1 = 107,
    dma2d_out_ch2 = 108,
    psram_mspi = 109,
    hp_sysreg = 110,
    pcnt = 111,
    hp_pau = 112,
    hp_parlio_rx = 113,
    hp_parlio_tx = 114,
    h264_dma2d_out_ch0 = 115,
    h264_dma2d_out_ch1 = 116,
    h264_dma2d_out_ch2 = 117,
    h264_dma2d_out_ch3 = 118,
    h264_dma2d_out_ch4 = 119,
    h264_dma2d_in_ch0 = 120,
    h264_dma2d_in_ch1 = 121,
    h264_dma2d_in_ch2 = 122,
    h264_dma2d_in_ch3 = 123,
    h264_dma2d_in_ch4 = 124,
    h264_dma2d_in_ch5 = 125,
    h264_reg = 126,
    assist_debug = 127,
    dma2d_in_ch2 = 133,
    dma2d_out_ch3 = 134,
    axi_perf_mon = 135,
};

// Written once with MIE clear, before BSS, in RAM independent of L2 layout.
pub var l2_at_entry: u32 linksection(".boot.data") = 0;

extern fn Cache_Set_L2_Cache_Mode(size: u32, ways: u32, line: u32) void;
extern fn Cache_Invalidate_All(map: u32) c_int;
extern fn Cache_Invalidate_Addr(map: u32, addr: u32, size: u32) c_int;

// IDF v6.1.1 hal/cache_hal.c:57-76 and esp32p4/rom/cache.h:96-110.
// No flash constants, BSS, logging or other app code may be used here.
pub fn configure_l2() linksection(".boot.text") void {
    l2_at_entry = peripherals.CACHE.L2_CACHE_CACHESIZE_CONF.raw;
    // cache_hal.c:106-113 invalidates external L1 windows first. Never
    // invalidate internal RAM: the entry, stack and loader data live there.
    // ext_mem_defs.h supplies these equal-sized flash and PSRAM windows.
    inline for (.{ 0x4000_0000, 0x4800_0000 }) |addr| {
        _ = Cache_Invalidate_Addr(3, addr, 0x0400_0000); // both L1 I-caches
        _ = Cache_Invalidate_Addr(1 << 4, addr, 0x0400_0000); // L1 D-cache
    }
    Cache_Set_L2_Cache_Mode(9, 8, 3); // CACHE_SIZE_128K, 8 ways, CACHE_LINE_SIZE_64B
    _ = Cache_Invalidate_All(1 << 5); // CACHE_MAP_L2_CACHE
}
