const microzig = @import("microzig");
const uart = @import("../uart.zig");
const system = @import("../system.zig");
const time = @import("../time.zig");
const mtime = microzig.drivers.time;
const timing = @import("timing.zig");
const is_p4 = @import("../compatibility.zig").chip == .esp32_p4;
const p4_clocks = @import("../clocks/esp32_p4.zig");
const is_s31 = @import("../compatibility.zig").chip == .esp32_s31;
const hp_clocks = @import("../clocks/esp32_s31.zig");
const gpio = @import("../gpio.zig");
const gpio_s31 = @import("../gpio/esp32_s31.zig");

fn regs(index: u1) *volatile microzig.chip.types.peripherals.UART0 {
    return if (index == 0) microzig.chip.peripherals.UART0 else microzig.chip.peripherals.UART1;
}

pub fn init(index: u1, config: uart.Config) uart.ConfigError!void {
    const div = try timing.calculate(if (is_p4) timing.p4_source.hz else if (is_s31) hp_clocks.xtal_hz else @import("../clocks.zig").xtal_clk_freq, config.baud_rate);
    const r = regs(index);
    if (is_p4) {
        if (index == 0) p4_clocks.enable(.uart0) else p4_clocks.enable(.uart1);
        // IDF v6.1.1 P4 uart_ll_mem_power_by_pmu and uart_module_enable.
        r.MEM_CONF.modify(.{ .MEM_FORCE_PD = 0, .MEM_FORCE_PU = 0 });
        const rx_signal: gpio.InputSignal = if (index == 0) .u0rxd else .u1rxd;
        if (!(index == 0 and gpio_s31.uart0_rxd_on_iomux()) and gpio_s31.input_has_reset_routing(@backingInt(rx_signal)))
            gpio.connect_constant_to_peripheral(rx_signal, 1);
        if (index == 0) p4_clocks.reset(.uart0) else p4_clocks.reset(.uart1);
    } else if (is_s31) {
        const module: hp_clocks.Module = if (index == 0) .uart0 else .uart1;
        hp_clocks.enable(module);
        // The FIFO RAM resets to powered down (HP_SYS UARTn_MEM_LP_EN = 1);
        // FIFO reads and writes then move zeros. Hand it to the PMU, which
        // keeps it on while the HP domain is active, as IDF v6.1.1 does
        // (esp_driver_uart/src/uart.c uart_module_enable;
        // esp_hal_uart/esp32s31/include/hal/uart_ll.h
        // uart_ll_mem_set_low_power_mode, uart_ll_mem_power_by_pmu).
        const hp_sys = microzig.chip.peripherals.HP_SYS;
        if (index == 0)
            hp_sys.UART0_MEM_LP_CTRL.modify(.{ .UART0_MEM_LP_MODE = 2, .UART0_MEM_LP_EN = 0, .UART0_MEM_FORCE_CTRL = 0 })
        else
            hp_sys.UART1_MEM_LP_CTRL.modify(.{ .UART1_MEM_LP_MODE = 2, .UART1_MEM_LP_EN = 0, .UART1_MEM_FORCE_CTRL = 0 });
        // RXD resets to its IO MUX pad. UART1 has none and reads low, which
        // the receiver takes as a break in progress; frames received after
        // the pad is connected then come out corrupted. Hold such an
        // unconnected RXD high across the reset, as IDF v6.1.1
        // esp_driver_uart/src/uart.c uart_module_enable does, but keep
        // UART0's route while GPIO59 carries it.
        const rx_signal: gpio.InputSignal = if (index == 0) .u0rxd else .u1rxd;
        const iomux_rx = index == 0 and gpio_s31.uart0_rxd_on_iomux();
        if (!iomux_rx and gpio_s31.input_has_reset_routing(@backingInt(rx_signal)))
            gpio.connect_constant_to_peripheral(rx_signal, 1);
        hp_clocks.reset(module);
    } else {
        const mask: system.PeripheralMask = if (index == 0) .{ .uart0 = true } else .{ .uart1 = true };
        system.enable_clocks_and_release_reset(mask);
        // C6 TRM v1.2 §§27.4.1, 27.7.1: separate TX/RX core resets.
        r.CLK_CONF.modify(.{ .TX_RST_CORE = 1, .RX_RST_CORE = 1 });
        system.peripheral_reset(mask);
        r.CLK_CONF.modify(.{ .TX_RST_CORE = 0, .RX_RST_CORE = 0 });
    }
    r.INT_ENA.write_raw(0);
    const deadline = mtime.Deadline.init_relative(time.get_time_since_boot(), .from_ms(100));
    try wait_update(r, deadline);
    // PCR supplies the HP UART clock, including the predivider (C6 TRM
    // v1.2 §8.5.1 registers 8.2/8.5, §§27.3, 27.5.2).
    if (is_p4) {
        // IDF v6.1.1 P4 uart_ll_set_sclk: selector 0 is the 40 MHz
        // XTAL, independent of startup's CPU/MEM/APB clock switch.
        // _uart_ll_set_baudrate: divider shares the next UART's gate word.
        const shared = @import("shared-registers");
        const hp = microzig.chip.peripherals.HP_SYS_CLKRST;
        if (index == 0)
            shared.guarded_modify(microzig.interrupt, &hp.PERI_CLK_CTRL111, .{
                .REG_UART0_SCLK_DIV_NUM = div.clock,
                .REG_UART0_SCLK_DIV_NUMERATOR = 0,
                .REG_UART0_SCLK_DIV_DENOMINATOR = 0,
            })
        else
            shared.guarded_modify(microzig.interrupt, &hp.PERI_CLK_CTRL112, .{
                .REG_UART1_SCLK_DIV_NUM = div.clock,
                .REG_UART1_SCLK_DIV_NUMERATOR = 0,
                .REG_UART1_SCLK_DIV_DENOMINATOR = 0,
            });
    } else if (is_s31) {
        const regs_s31 = microzig.chip.peripherals.HP_SYS_CLKRST;
        // ESP-IDF v6.1.1 esp_hal_uart/esp32s31/include/hal/uart_ll.h,
        // uart_ll_set_sclk and _uart_ll_set_baudrate.
        const shared = @import("shared-registers");
        if (index == 0) {
            shared.guarded_modify(microzig.interrupt, &regs_s31.UART0_CTRL0, .{
                .REG_UART0_CLK_SRC_SEL = 0,
                .REG_UART0_SCLK_DIV_NUM = div.clock,
                .REG_UART0_SCLK_DIV_NUMERATOR = 0,
                .REG_UART0_SCLK_DIV_DENOMINATOR = 0,
            });
        } else {
            shared.guarded_modify(microzig.interrupt, &regs_s31.UART1_CTRL0, .{
                .REG_UART1_CLK_SRC_SEL = 0,
                .REG_UART1_SCLK_DIV_NUM = div.clock,
                .REG_UART1_SCLK_DIV_NUMERATOR = 0,
                .REG_UART1_SCLK_DIV_DENOMINATOR = 0,
            });
        }
    } else if (index == 0) {
        microzig.chip.peripherals.PCR.UART0_SCLK_CONF.write(.{
            .UART0_SCLK_SEL = 3,
            .UART0_SCLK_DIV_NUM = div.clock,
            .UART0_SCLK_EN = 1,
        });
    } else {
        microzig.chip.peripherals.PCR.UART1_SCLK_CONF.write(.{
            .UART1_SCLK_SEL = 3,
            .UART1_SCLK_DIV_NUM = div.clock,
            .UART1_SCLK_EN = 1,
        });
    }
    r.CLK_CONF.modify(.{ .TX_SCLK_EN = 0, .RX_SCLK_EN = 0 });
    // _SYNC registers cross into the core clock domain via REG_UPDATE (§27.5.1).
    r.IDLE_CONF_SYNC.modify(.{ .TX_IDLE_NUM = 0 });
    r.CLKDIV_SYNC.write(.{ .CLKDIV = div.integer, .CLKDIV_FRAG = div.fraction });
    r.CONF0_SYNC.write(.{
        .BIT_NUM = @backingInt(config.data_bits),
        .STOP_BIT_NUM = @backingInt(config.stop_bits),
        .PARITY_EN = @intFromBool(config.parity != .none),
        .PARITY = @intFromBool(config.parity == .odd),
        .MEM_CLK_EN = 1,
    });
    // HP UARTs have fixed, separate 128-byte RX/TX RAMs (§27.4.2),
    // so there are no C3-style MEM_CONF RX_SIZE/TX_SIZE fields to program.
    r.CONF1.write(.{ .RXFIFO_FULL_THRHD = 120, .TXFIFO_EMPTY_THRHD = 16 });
    r.CLK_CONF.modify(.{ .TX_SCLK_EN = 1, .RX_SCLK_EN = 1 });
    r.REG_UPDATE.write(.{ .REG_UPDATE = 1 });
    try wait_update(r, deadline);
    r.CONF0_SYNC.modify(.{ .RXFIFO_RST = 1, .TXFIFO_RST = 1 });
    r.REG_UPDATE.write(.{ .REG_UPDATE = 1 });
    try wait_update(r, deadline);
    r.CONF0_SYNC.modify(.{ .RXFIFO_RST = 0, .TXFIFO_RST = 0 });
    r.REG_UPDATE.write(.{ .REG_UPDATE = 1 });
    try wait_update(r, deadline);
    if (is_s31) {
        // ESP-IDF v6.1.1 soc/esp32s31/register/soc/uart_reg.h,
        // UART_INT_CLR_REG implements bits 0..19.
        r.INT_CLR.write_raw(0x000f_ffff);
    } else if (@import("../compatibility.zig").chip == .esp32_h2) {
        // ESP32-H2 TRM v1.2 §28.7.1, UART_INT_CLR_REG has 20 write-one clear bits.
        r.INT_CLR.write_raw(0x000f_ffff);
    } else {
        r.INT_CLR.write_raw(0xffff_ffff);
    }
}

fn wait_update(r: *volatile microzig.chip.types.peripherals.UART0, deadline: mtime.Deadline) error{Timeout}!void {
    while (r.REG_UPDATE.read().REG_UPDATE != 0) {
        if (deadline.is_reached_by(time.get_time_since_boot())) return error.Timeout;
    }
}
