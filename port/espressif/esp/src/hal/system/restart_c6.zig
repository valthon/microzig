//! ESP-IDF v6.1.1 reference: components/esp_system/port/soc/esp32c6/system_internal.c.

const microzig = @import("microzig");
const shared = @import("shared-registers");
const clocks = @import("../clocks/esp32_c6.zig");
const rom = @import("../rom.zig").functions;
const wdt = @import("../wdt.zig");
const p = microzig.chip.peripherals;
const pcr = p.PCR;

extern fn Cache_Disable_ICache() callconv(.c) u32;
extern fn esp_rom_output_tx_wait_idle(port: u8) callconv(.c) void;
extern fn esp_rom_software_reset_cpu(cpu: c_int) callconv(.c) void;

pub fn restart() noreturn {
    // esp_restart_noos(): mask interrupts, arm the RTC watchdog across flash
    // boot, then disable both MWDTs.
    microzig.interrupt.disable_interrupts();
    arm_backstop();

    // MicroZig can leave a timer group held in reset. A running group
    // needs its APB clock to reach WDTCONFIG0 (C6 TRM v1.2 §8.5.1).
    if (pcr.TIMERGROUP0_CONF.read().TG0_RST_EN == 0) {
        pcr.TIMERGROUP0_CONF.modify(.{ .TG0_CLK_EN = 1 });
        wdt.Main.mwdt0.disable();
    }
    if (pcr.TIMERGROUP1_CONF.read().TG1_RST_EN == 0) {
        pcr.TIMERGROUP1_CONF.modify(.{ .TG1_CLK_EN = 1 });
        wdt.Main.mwdt1.disable();
    }
    restart_from_ram();
}

fn arm_backstop() void {
    const rtc = p.LP_WDT;
    const protection = shared.unlock(&rtc.WPROTECT, 0x50d83aa1);
    defer protection.lock();
    const hz: u32 = if (p.LP_CLKRST.LP_CLK_CONF.read().SLOW_CLK_SEL == 0) 136_000 else 32_768;
    const shift: u5 = @as(u5, p.EFUSE.RD_REPEAT_DATA1.read().WDT_DELAY_SEL) + 1;
    // Clear the enable, flash-boot mode and all actions before shortening
    // HOLD. A caller's running counter may already exceed the new HOLD.
    rtc.CONFIG0.write_raw(0);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    // IDF wdt_hal_init() (esp_hal_wdt/wdt_hal_iram.c) also masks the RWDT
    // interrupt and acknowledges a pending timeout, so nothing from this boot
    // reaches the next one. The Super Watchdog bits are left as they are.
    rtc.INT_ENA.modify(.{ .LP_WDT_INT_ENA = 0 });
    rtc.INT_CLR.write(.{ .LP_WDT_INT_CLR = 1 });
    // IDF clk_tree_defs.h gives the nominal RTC_SLOW rates.
    // C6 lpwdt_ll.h and TRM v1.2 §15.2.2.2 give the stage-0 eFuse scaling.
    rtc.CONFIG1.write(.{ .WDT_STG0_HOLD = hz >> shift });
    rtc.FEED.write(.{ .RTC_WDT_FEED = 1 });
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    // Use IDF's RESET_RTC fallback directly. Issue #157 confirms that
    // this system reset can recover the board with the modem gated.
    // C6 TRM v1.2 §15.6 gives the reset pulse widths.
    rtc.CONFIG0.write(.{
        // Flash-boot mode only, as IDF: the 2nd-stage bootloader clears it,
        // so a slow image load cannot turn the software reset into 0x10.
        .WDT_EN = 0,
        .WDT_FLASHBOOT_MOD_EN = 1,
        .WDT_PAUSE_IN_SLP = 0,
        .WDT_STG0 = @backingInt(wdt.RtcAction.reset_system),
        .WDT_STG1 = 0,
        .WDT_STG2 = 0,
        .WDT_STG3 = 0,
        .WDT_CHIP_RESET_EN = 0,
        .WDT_CHIP_RESET_WIDTH = 0,
        .WDT_PROCPU_RESET_EN = 1,
        .WDT_CPU_RESET_LENGTH = 7,
        .WDT_SYS_RESET_LENGTH = 7,
    });
}

noinline fn restart_from_ram() linksection(".ram_text") noreturn {
    // IDF esp_restart_noos() disables ICache before resetting MSPI.
    _ = Cache_Disable_ICache();

    // IDF esp_system_reset_modules_on_exit() drains the enabled HP UARTs
    // before reset. As there, the ROM wait is unbounded: a UART stalled by
    // hardware flow control can hold restart indefinitely.
    const uart0 = pcr.UART0_CONF.read();
    if (uart0.UART0_CLK_EN != 0 and uart0.UART0_RST_EN == 0) esp_rom_output_tx_wait_idle(0);
    const uart1 = pcr.UART1_CONF.read();
    if (uart1.UART1_CLK_EN != 0 and uart1.UART1_RST_EN == 0) esp_rom_output_tx_wait_idle(1);

    // Restore APB access first because MicroZig startup gates and resets
    // it. IDF modem_{syscon,lpcon}_ll_reset_all() pulses these reset bits.
    pcr.MODEM_APB_CONF.modify(.{ .MODEM_APB_CLK_EN = 1, .MODEM_RST_EN = 0 });
    p.MODEM_SYSCON.MODEM_RST_CONF.write_raw(0xffffffff);
    p.MODEM_SYSCON.MODEM_RST_CONF.write_raw(0);
    p.MODEM_LPCON.RST_CONF.write_raw(0xf);
    p.MODEM_LPCON.RST_CONF.write_raw(0);

    // IDF esp_system_reset_modules_on_exit(): keep REGDMA in reset until
    // the crypto group and RSA are ready.
    set_resets(exit_resets, 1);
    pcr.REGDMA_CONF.modify(.{ .REGDMA_RST_EN = 1 });
    set_resets(exit_resets, 0);
    set_resets(crypto_resets, 1);
    set_resets(crypto_resets, 0);
    pcr.ECC_PD_CTRL.modify(.{ .ECC_MEM_FORCE_PD = 0 });
    pcr.RSA_CONF.modify(.{ .RSA_RST_EN = 1 });
    pcr.RSA_CONF.modify(.{ .RSA_RST_EN = 0 });
    pcr.REGDMA_CONF.modify(.{ .REGDMA_RST_EN = 0 });

    // IDF restores UART0's source clock for ROM. Likewise, the C6
    // bootloader's regi2c_enable_block() needs the modem analog I2C gate.
    pcr.UART0_SCLK_CONF.modify(.{ .UART0_SCLK_EN = 1 });
    p.MODEM_LPCON.CLK_CONF.modify(.{ .CLK_I2C_MST_EN = 1 });

    // IDF rtc_clk_cpu_set_to_default_config(): select undivided XTAL and
    // keep BBPLL powered for USB Serial/JTAG. Increase CPU before AHB if
    // already on divided XTAL, maintaining the bus ratio (TRM §8.2.4.1).
    pcr.CPU_FREQ_CONF.modify(.{ .CPU_LS_DIV_NUM = 0 });
    pcr.AHB_FREQ_CONF.modify(.{ .AHB_LS_DIV_NUM = 0 });
    pcr.SYSCLK_CONF.modify(.{ .SOC_CLK_SEL = 0 });
    rom.ets_update_cpu_frequency(clocks.xtal_clk_freq / 1_000_000);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });

    // IDF esp_restart_noos(): reset PRO CPU and let ROM boot.
    esp_rom_software_reset_cpu(0);
    while (true) asm volatile ("nop");
}

const exit_resets = .{
    .{ "MSPI_CONF", "MSPI_RST_EN" },
    .{ "UART0_CONF", "UART0_RST_EN" },
    .{ "UART1_CONF", "UART1_RST_EN" },
    .{ "SYSTIMER_CONF", "SYSTIMER_RST_EN" },
    .{ "GDMA_CONF", "GDMA_RST_EN" },
    .{ "SDIO_SLAVE_CONF", "SDIO_SLAVE_RST_EN" },
    .{ "MODEM_APB_CONF", "MODEM_RST_EN" },
    .{ "PWM_CONF", "PWM_RST_EN" },
    .{ "ETM_CONF", "ETM_RST_EN" },
};
const crypto_resets = .{
    .{ "AES_CONF", "AES_RST_EN" },
    .{ "DS_CONF", "DS_RST_EN" },
    .{ "ECC_CONF", "ECC_RST_EN" },
    .{ "HMAC_CONF", "HMAC_RST_EN" },
    .{ "SHA_CONF", "SHA_RST_EN" },
};

inline fn set_resets(comptime resets: anytype, comptime value: u1) void {
    inline for (resets) |entry| @field(pcr, entry[0]).modify_one(entry[1], value);
}

/// The one LP SRAM word the bench reset writes: its trigger tag.
/// Fixed here so the bench reset cannot be pointed at a register.
pub const companion_bench_reset_marker: *volatile u32 = @ptrFromInt(0x5000_3ff8);

/// Runs with interrupts masked by the bench transaction. The marker is in LP
/// SRAM and can be written after the cache has been disabled.
pub noinline fn reset_companion_bench(trigger: u32) linksection(".ram_text") noreturn {
    if (comptime !@import("../lp_companion_config.zig").hp_bench)
        @compileError("reset_companion_bench requires a C6 companion bench");

    const bench = @import("../wdt/companion_bench.zig");
    bench.refresh();
    // Mirror application restart preparation without exposing its raw
    // reset path. This sequence runs with the cache disabled.
    // IDF esp_restart_noos() disables ICache before resetting MSPI.
    _ = Cache_Disable_ICache();

    // IDF esp_system_reset_modules_on_exit() drains the enabled HP UARTs
    // before reset. As there, the ROM wait is unbounded: a UART stalled by
    // hardware flow control can hold restart indefinitely.
    const uart0 = pcr.UART0_CONF.read();
    if (uart0.UART0_CLK_EN != 0 and uart0.UART0_RST_EN == 0) esp_rom_output_tx_wait_idle(0);
    const uart1 = pcr.UART1_CONF.read();
    if (uart1.UART1_CLK_EN != 0 and uart1.UART1_RST_EN == 0) esp_rom_output_tx_wait_idle(1);

    // Restore APB access first because MicroZig startup gates and resets
    // it. IDF modem_{syscon,lpcon}_ll_reset_all() pulses these reset bits.
    pcr.MODEM_APB_CONF.modify(.{ .MODEM_APB_CLK_EN = 1, .MODEM_RST_EN = 0 });
    p.MODEM_SYSCON.MODEM_RST_CONF.write_raw(0xffffffff);
    p.MODEM_SYSCON.MODEM_RST_CONF.write_raw(0);
    p.MODEM_LPCON.RST_CONF.write_raw(0xf);
    p.MODEM_LPCON.RST_CONF.write_raw(0);

    // IDF esp_system_reset_modules_on_exit(): keep REGDMA in reset until
    // the crypto group and RSA are ready.
    set_resets(exit_resets, 1);
    pcr.REGDMA_CONF.modify(.{ .REGDMA_RST_EN = 1 });
    set_resets(exit_resets, 0);
    set_resets(crypto_resets, 1);
    set_resets(crypto_resets, 0);
    pcr.ECC_PD_CTRL.modify(.{ .ECC_MEM_FORCE_PD = 0 });
    pcr.RSA_CONF.modify(.{ .RSA_RST_EN = 1 });
    pcr.RSA_CONF.modify(.{ .RSA_RST_EN = 0 });
    pcr.REGDMA_CONF.modify(.{ .REGDMA_RST_EN = 0 });

    // IDF restores UART0's source clock for ROM. Likewise, the C6
    // bootloader's regi2c_enable_block() needs the modem analog I2C gate.
    pcr.UART0_SCLK_CONF.modify(.{ .UART0_SCLK_EN = 1 });
    p.MODEM_LPCON.CLK_CONF.modify(.{ .CLK_I2C_MST_EN = 1 });

    // IDF rtc_clk_cpu_set_to_default_config(): select undivided XTAL and
    // keep BBPLL powered for USB Serial/JTAG. Increase CPU before AHB if
    // already on divided XTAL, maintaining the bus ratio (TRM §8.2.4.1).
    pcr.CPU_FREQ_CONF.modify(.{ .CPU_LS_DIV_NUM = 0 });
    pcr.AHB_FREQ_CONF.modify(.{ .AHB_LS_DIV_NUM = 0 });
    pcr.SYSCLK_CONF.modify(.{ .SOC_CLK_SEL = 0 });
    rom.ets_update_cpu_frequency(clocks.xtal_clk_freq / 1_000_000);
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });

    companion_bench_reset_marker.* = trigger;
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    bench.feed_while_masked();
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    // ESP-IDF v6.1.1 esp32c6.rom.ld. The bench linker script omits these
    // symbols, so only this guarded entry can name the reset addresses.
    const reset: *const fn (c_int) callconv(.c) void = @ptrFromInt(0x4000_0094);
    reset(0);
    // A ROM return leaves the cache disabled. Let the live RWDT recover.
    while (true) asm volatile ("nop");
}
