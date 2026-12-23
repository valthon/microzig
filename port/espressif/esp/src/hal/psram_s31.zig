//! Data-only PSRAM on the ESP32-S31 dedicated MSPI controller.
const microzig = @import("microzig");
const p = microzig.chip.peripherals;
const clocks = @import("clocks/esp32_s31.zig");
const timer = @import("systimer.zig");
const rom = @import("rom.zig").functions;
const mspi = p.MEMSPI2;
const power = p.PMU_HP_CLOCK;
const ctrl = &p.HP_SYS_CLKRST.PSRAM_CTRL0;
const pll = &p.HP_SYS_CLKRST.ANA_PLL_CTRL0;
const analog = p.I2C_ANA_MST;
const analog_gate = &p.MODEM_LPCON.CLK_CONF;
const page_size = 64 * 1024;
const page_count = 1024;

const Error = error{
    AnalogTimeout,
    MpllStopTimeout,
    MpllCalibrationTimeout,
    PsramResourcesBusy,
    PsramClockTooSlow,
    PsramEncryptionUnsupported,
    PsramDeviceUnsupported,
    PsramEchoMismatch,
    PsramMappingFailed,
} || clocks.SystimerError || error{ ClockUpdateTimeout, UnsupportedRate };

var result: ?Error![]align(4) u8 = null;

/// Called by the CPU clock driver with interrupts masked.
pub fn is_mapped() bool {
    @import("primary_guard.zig").require_primary();
    return if (result) |value| blk: {
        _ = value catch break :blk false;
        break :blk true;
    } else false;
}

/// Call from startup foreground code. The caller owns the returned RAM.
pub fn init() Error![]align(4) u8 {
    @import("primary_guard.zig").require_primary();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (result) |previous| return previous;
    if ((try clocks.read_frequencies()).sys < 10_000_000) return error.PsramClockTooSlow;
    if (@popCount(p.EFUSE.RD_REPEAT_DATA1.read().SPI_BOOT_CRYPT_CNT) % 2 != 0)
        return error.PsramEncryptionUnsupported;
    const active = power.HP_ACTIVE_HP_CK_POWER.read();
    // PSRAM_XPD says nothing about ownership: the supply this driver turned on
    // stays on across system, CPU and main-system watchdog resets.
    if (active.HP_ACTIVE_XPD_MPLL != 0 or active.HP_ACTIVE_XPD_MPLL_I2C != 0)
        return error.PsramResourcesBusy;
    try clocks.ensure_systimer_unit0();
    const initialized = initialize() catch |err| {
        if (err != error.SystimerUnavailable) result = err;
        return err;
    };
    result = initialized;
    return initialized;
}

fn initialize() Error![]align(4) u8 {
    // ESP-IDF esp_ldo_regulator.c:88-119 and S31 ldo_ll.h.
    const previous_trim = p.PMU.EXT_LDO_CTRL.read();
    errdefer p.PMU.EXT_LDO_CTRL.write(previous_trim);
    const trim = p.EFUSE_PSRAM.RD_SYS_PART1_DATA4.read();
    const calibrated = trim.SPI_LDO_1V8_DREF != 0 and trim.SPI_LDO_1V8_MUL != 0;
    p.PMU.EXT_LDO_CTRL.modify(.{ .EXT_CUR_LIM = 1 });
    p.PMU.EXT_LDO_CTRL.modify(.{
        .EXT_LDO_DREF = if (calibrated) trim.SPI_LDO_1V8_DREF else 6,
        .EXT_LDO_MUL = if (calibrated) trim.SPI_LDO_1V8_MUL else 5,
        .EXT_LDO_TIE_HIGH = 0,
        .EXT_LDO_EN_VDET = 1,
    });
    p.PMU.PSRAM_CFG.modify(.{ .PSRAM_XPD = 1 });
    errdefer p.PMU.PSRAM_CFG.modify(.{ .PSRAM_XPD = 0 });
    p.PMU.EXT_LDO_CTRL.modify(.{ .EXT_CUR_LIM = 0 });
    try settle_supply();

    // MPLL calibrates by itself when it powers up with CAL_STOP clear, its
    // reset value. Setting stop later leaves that CAL_END high, so the wait
    // for it to read low in configure_mpll would time out.
    pll.modify(.{ .REG_MSPI_CAL_STOP = 1 });
    mpll_strobe(.{"TIE_HIGH_GLOBAL_MPLL_ICG"});
    mpll_strobe(.{ "TIE_HIGH_XPD_MPLL", "TIE_HIGH_XPD_MPLL_I2C" });
    const root_gate = &p.HP_ALIVE_SYS.HP_CLK_CTRL;
    const opened_root = clocks.open_gate(root_gate, "HP_MPLL_500M_CLK_EN");
    power.HP_ACTIVE_HP_CK_POWER.modify(.{ .HP_ACTIVE_XPD_MPLL = 1, .HP_ACTIVE_XPD_MPLL_I2C = 1 });
    errdefer {
        mpll_strobe(.{"TIE_LOW_GLOBAL_MPLL_ICG"});
        mpll_strobe(.{ "TIE_LOW_XPD_MPLL", "TIE_LOW_XPD_MPLL_I2C" });
        clocks.release_gate(root_gate, "HP_MPLL_500M_CLK_EN", opened_root);
        power.HP_ACTIVE_HP_CK_POWER.modify(.{ .HP_ACTIVE_XPD_MPLL = 0, .HP_ACTIVE_XPD_MPLL_I2C = 0 });
    }
    const divider = &p.LP_AON_CLKRST.LP_AONCLKRST_MSPI_DIV;
    const previous_divider = divider.read();
    errdefer divider.modify(.{
        .LP_AONCLKRST_MSPI_REF_DIV = previous_divider.LP_AONCLKRST_MSPI_REF_DIV,
        .LP_AONCLKRST_MSPI_FB_DIV = previous_divider.LP_AONCLKRST_MSPI_FB_DIV,
    });
    try configure_mpll();

    const previous_mspi = ctrl.read();
    init_mspi();
    errdefer {
        // DBUS0 also serves flash. Revoke PSRAM mappings before shutting
        // down the dedicated controller, even if the device probe failed.
        rollback_mapping();
        ctrl.modify(.{
            .REG_PSRAM_AXI_RST_EN = 1,
            .REG_PSRAM_APB_RST_EN = 1,
            .REG_PSRAM_SYS_CLK_EN = previous_mspi.REG_PSRAM_SYS_CLK_EN,
            .REG_PSRAM_PLL_CLK_EN = previous_mspi.REG_PSRAM_PLL_CLK_EN,
            .REG_PSRAM_CLK_SRC_SEL = previous_mspi.REG_PSRAM_CLK_SRC_SEL,
        });
    }
    const size = try probe();
    configure_cache_controller();
    try map(size);
    return @as([*]align(4) u8, @ptrFromInt(0x5000_0000))[0..size];
}

fn mpll_strobe(comptime fields: anytype) void {
    const reg = &power.IMM_HP_CK_POWER_1;
    const Word = @TypeOf(reg.*).underlying_type;
    var mask: u32 = 0;
    inline for (fields) |field| mask |= @as(u32, 1) << @bitOffsetOf(Word, field);
    reg.write_raw(mask);
}

fn ticks() error{SystimerUnavailable}!u52 {
    return timer.unit(0).try_read() catch error.SystimerUnavailable;
}

fn settle_supply() error{SystimerUnavailable}!void {
    const start = try ticks();
    const delay: u32 = @intCast(1000 * timer.ticks_per_us() + 1);
    for (0..10 * delay) |_| {
        if ((try ticks()) -% start >= delay) return;
    }
    return error.SystimerUnavailable;
}

fn configure_mpll() Error!void {
    const opened_gate = clocks.open_gate(analog_gate, "CLK_I2C_MST_EN");
    defer clocks.release_gate(analog_gate, "CLK_I2C_MST_EN", opened_gate);
    const mask = analog.ANA_CONF1.read().READ_MASK;
    defer {
        analog.ANA_CONF1.write(.{ .READ_MASK = mask });
    }
    defer pll.modify(.{ .REG_MSPI_CAL_STOP = 1 });
    const div = &p.LP_AON_CLKRST.LP_AONCLKRST_MSPI_DIV;
    try analog_update(1, 0x03, 3);
    try analog_update(1, 0x04, 4);
    div.modify(.{ .LP_AONCLKRST_MSPI_REF_DIV = 1, .LP_AONCLKRST_MSPI_FB_DIV = 9 });
    try analog_update(3, 0x30, 0x30);
    try analog_update(1, 0x04, 0);

    const start = try ticks();
    if (!try wait_calibration(start, 0)) return error.MpllStopTimeout;
    pll.modify(.{ .REG_MSPI_CAL_STOP = 0 });
    div.modify(.{ .LP_AONCLKRST_MSPI_FB_DIV = 19 });
    if (!try wait_calibration(start, 1)) return error.MpllCalibrationTimeout;
}

fn wait_calibration(start: u52, expected: u1) error{SystimerUnavailable}!bool {
    const limit: u32 = @intCast(10_000 * timer.ticks_per_us());
    for (0..limit) |_| {
        if ((try ticks()) -% start >= limit) return false;
        if (pll.read().REG_MSPI_CAL_END == expected) return true;
    }
    return error.SystimerUnavailable;
}

const AnalogControl = @TypeOf(&analog.I2C0_CTRL);

fn analog_wait(reg: AnalogControl) error{AnalogTimeout}!void {
    for (0..4096) |_| {
        if (reg.read().BUSY == 0) return;
    }
    return error.AnalogTimeout;
}

fn analog_update(address: u8, mask: u8, value: u8) error{AnalogTimeout}!void {
    // S31 regi2c_impl.c:29-87,135-157; pmu_analog_h2.zig.
    const select = analog.ANA_CONF2.read().MPLL_MST_SEL;
    analog.ANA_CONF1.write(.{ .READ_MASK = ~(@as(u24, 1) << 14) });
    const reg = if (select != 0) &analog.I2C0_CTRL else @as(AnalogControl, @ptrCast(&analog.I2C1_CTRL));
    try analog_wait(reg);
    reg.write(.{ .SLAVE_ID = 0x0B, .REGISTER = address, .DATA = 0, .WRITE = 0, .BUSY = 0 });
    try analog_wait(reg);
    reg.write(.{ .SLAVE_ID = 0x0B, .REGISTER = address, .DATA = (reg.read().DATA & ~mask) | value, .WRITE = 1, .BUSY = 0 });
    try analog_wait(reg);
}

fn init_mspi() void {
    // ESP-IDF esp_psram_impl_ap_oct.c:368-447.
    ctrl.modify(.{ .REG_PSRAM_SYS_CLK_EN = 1, .REG_PSRAM_PLL_CLK_EN = 1 });
    ctrl.modify(.{ .REG_PSRAM_AXI_RST_EN = 1, .REG_PSRAM_APB_RST_EN = 1 });
    ctrl.modify(.{ .REG_PSRAM_APB_RST_EN = 0 });
    ctrl.modify(.{ .REG_PSRAM_AXI_RST_EN = 0, .REG_PSRAM_CLK_SRC_SEL = 1 });
    const pads = p.IOMUX_MSPI_PIN;
    inline for (.{ "D", "Q", "WP", "HOLD", "DQ4", "DQ5", "DQ6", "DQ7", "DQS_0", "CK", "CS" }) |pin| {
        @field(pads, "PSRAM_" ++ pin ++ "_PIN0").modify_one("REG_PSRAM_" ++ pin ++ "_DRV", 2);
    }
    pads.PSRAM_DQS_0_PIN0.modify(.{ .REG_PSRAM_DQS_0_XPD = 1 });
    mspi.SMEM_AC.modify(.{
        .CS_SETUP = 1,
        .CS_HOLD = 1,
        .CS_SETUP_TIME = 3,
        .CS_HOLD_TIME = 3,
        .CS_HOLD_DELAY = 2,
        .SPLIT_TRANS_EN = 1,
        .ECC_16TO18_BYTE_EN = 0,
    });
    mspi.SMEM_ECC_CTRL.modify(.{ .PAGE_SIZE = 3, .ECC_ADDR_EN = 0 });
    mspi.SMEM_PMS0_ATTR.modify(.{ .ECC = 0 });
    mspi.SRAM_CLK.modify(.{ .SCLKCNT_L = 9, .SCLKCNT_H = 4, .SCLKCNT_N = 9, .SCLK_EQU_SYSCLK = 0 });
    p.MEMSPI3.CLOCK.modify(.{ .CLKCNT_L = 9, .CLKCNT_H = 4, .CLKCNT_N = 9, .CLK_EQU_SYSCLK = 0 });
    mspi.SMEM_TIMING_CALI.modify(.{ .DLL_TIMING_CALI = 1 });
    mspi.TIMING_CALI.modify(.{ .DLL_TIMING_CALI = 1 });
}

fn transaction(command: u16, address: u32, dummy: u32, tx: ?*const u32, tx_bits: u32, rx: ?*u32, rx_bits: u32) void {
    var config: rom.UserCommand = .{
        .command = command,
        .command_bits = 16,
        .address = &address,
        .address_bits = 32,
        .tx = tx,
        .tx_bits = tx_bits,
        .rx = rx,
        .rx_bits = rx_bits,
        .dummy_bits = dummy,
    };
    rom.esp_rom_spi_set_op_mode(3, 7);
    rom.esp_rom_spi_cmd_config(3, &config);
    rom.esp_rom_spi_cmd_start(3, if (rx) |data| @ptrCast(data) else null, @intCast(rx_bits / 8), 1 << 1, false);
}

fn mode_update(address: u32, read_bits: u32, mask: u32, value: u32) void {
    var data: u32 = 0;
    transaction(0x4040, address, 8, null, 0, &data, read_bits);
    data = (data & ~mask) | value;
    transaction(0xC0C0, address, 0, &data, 16, null, 0);
}

fn probe() Error!usize {
    mode_update(0, 16, 0x3F, 0x28);
    mode_update(4, 16, 0xE0, 0x40);
    mode_update(8, 8, 0x4F, 0x0B);

    const reference: u32 = 0x5A6B7C8D;
    var data: u32 = 0;
    transaction(0x8080, 0, 8, &reference, 32, null, 0);
    transaction(0x0000, 0, 18, null, 0, &data, 32);
    if (data != reference) return error.PsramEchoMismatch;

    transaction(0x4040, 0, 8, null, 0, &data, 16);
    switch ((data >> 8) & 0x1F) {
        0x0D, 0x1A => {},
        else => return error.PsramDeviceUnsupported,
    }
    transaction(0x4040, 2, 8, null, 0, &data, 16);
    const mib: usize = switch (data & 7) {
        1 => 4,
        3 => 8,
        5 => 16,
        7 => 32,
        6 => 64,
        else => return error.PsramDeviceUnsupported,
    };
    return mib * 1024 * 1024;
}

fn configure_cache_controller() void {
    mspi.CACHE_SCTRL.modify(.{
        .CACHE_SRAM_USR_WCMD = 1,
        .CACHE_SRAM_USR_RCMD = 1,
        .SRAM_ADDR_BITLEN = 31,
        .CACHE_USR_SADDR_4BYTE = 1,
        .USR_WR_SRAM_DUMMY = 1,
        .USR_RD_SRAM_DUMMY = 1,
        .SRAM_WDUMMY_CYCLELEN = 7,
        .SRAM_RDUMMY_CYCLELEN = 17,
        .SRAM_OCT = 1,
    });
    mspi.SRAM_DWR_CMD.modify(.{ .CACHE_SRAM_USR_WR_CMD_BITLEN = 15, .CACHE_SRAM_USR_WR_CMD_VALUE = 0x8080 });
    mspi.SRAM_DRD_CMD.modify(.{ .CACHE_SRAM_USR_RD_CMD_BITLEN = 15, .CACHE_SRAM_USR_RD_CMD_VALUE = 0 });
    mspi.SRAM_CMD.modify(.{
        .SDUMMY_WOUT = 1,
        .SCMD_OCT = 1,
        .SADDR_OCT = 1,
        .SDIN_OCT = 1,
        .SDOUT_OCT = 1,
        .SDIN_HEX = 0,
        .SDOUT_HEX = 0,
    });
    mspi.SMEM_DDR.modify(.{ .EN = 1, .VAR_DUMMY = 1, .RDAT_SWP = 0, .WDAT_SWP = 0 });
    p.MEMSPI3.DDR.modify(.{ .VAR_DUMMY = 1 });
    mspi.CACHE_FCTRL.modify(.{ .AXI_REQ_EN = 1, .CLOSE_AXI_INF_EN = 0 });
    mspi.CTRL1.modify(.{ .AW_SPLICE_EN = 1, .AR_SPLICE_EN = 1 });
}

fn read_mmu_entry(page: usize) error{PsramMappingFailed}!u32 {
    mspi.MMU_ITEM_INDEX.write(.{ .MMU_ITEM_INDEX = @intCast(page) });
    if (mspi.MMU_ITEM_INDEX.read().MMU_ITEM_INDEX != page) return error.PsramMappingFailed;
    return mspi.MMU_ITEM_CONTENT.read().MMU_ITEM_CONTENT;
}

fn rollback_mapping() void {
    for (0..page_count) |page| {
        mspi.MMU_ITEM_INDEX.write(.{ .MMU_ITEM_INDEX = @intCast(page) });
        mspi.MMU_ITEM_CONTENT.write(.{ .MMU_ITEM_CONTENT = 0 });
    }
    for (0..page_count) |page| {
        const value = read_mmu_entry(page) catch @panic("S31 PSRAM MMU rollback index mismatch");
        if (value & 0x800 != 0) @panic("S31 PSRAM MMU rollback left a valid entry");
    }
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

fn map(size: usize) error{PsramMappingFailed}!void {
    mspi.MMU_POWER_CTRL.modify(.{ .MMU_PAGE_SIZE = 0 });
    if (mspi.MMU_POWER_CTRL.read().MMU_PAGE_SIZE != 0) return error.PsramMappingFailed;
    const pages = size / page_size;
    for (0..page_count) |page| {
        mspi.MMU_ITEM_INDEX.write(.{ .MMU_ITEM_INDEX = @intCast(page) });
        mspi.MMU_ITEM_CONTENT.write(.{ .MMU_ITEM_CONTENT = @intCast(if (page < pages) page | 0xC00 else 0) });
    }
    for (0..page_count) |page| {
        const value = try read_mmu_entry(page);
        if (page < pages) {
            if (value & 0x1FFF != page | 0xC00) return error.PsramMappingFailed;
        } else if (value & 0x800 != 0) return error.PsramMappingFailed;
    }
    p.CACHE.L1_DCACHE_CTRL.modify(.{ .L1_DCACHE_SHUT_DBUS0 = 0 });
    if (p.CACHE.L1_DCACHE_CTRL.read().L1_DCACHE_SHUT_DBUS0 != 0) return error.PsramMappingFailed;
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}
