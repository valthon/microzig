//! ESP32-C6 LP UART, polling 8N1. TRM v1.2 §§27.4.1–27.4.4,
//! 27.5.1, 27.7.2; clock mux §8.5 LP_CLKRST_LPPERI_REG.
//! Reference: ESP-IDF lp_core_uart.c and esp32c6/hal/uart_ll.h.
//! HP or LP may own the controller, never both concurrently.
const microzig = @import("microzig");
const io = @import("lp_io.zig");
const p = microzig.chip.peripherals;
const u = p.LP_UART;
const companion = @import("lp_companion_config.zig");
pub const Error = error{ InvalidBaud, Timeout, RxFault };
pub const Config = struct {
    baud: u32 = 115200,
    clock: enum { lp_fast, xtal_d2 } = .lp_fast,
    /// Actual source frequency: calibrate LP_FAST for accurate external baud.
    source_hz: u32,
    loopback: bool = false,
};

pub fn apply(config: Config, poll_limit: u32) Error!void {
    if (comptime companion.enabled) @compileError("ESP32-C6 LP companion owns UART configuration");
    return apply_impl(config, poll_limit);
}

pub fn apply_cold(config: Config, poll_limit: u32) error{ InvalidBaud, Timeout }!void {
    if (comptime !companion.enabled or companion.is_lp) @compileError("LP cold UART setup is HP-only");
    @import("lp_companion_hp.zig").require_cold_setup();
    return apply_impl(config, poll_limit);
}

inline fn apply_impl(config: Config, poll_limit: u32) error{ InvalidBaud, Timeout }!void {
    if (config.baud == 0) return error.InvalidBaud;
    const divider = (@as(u64, config.source_hz) * 16) / config.baud;
    if (divider < 16 or divider > 0xffff) return error.InvalidBaud;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // TRM §27.4.1, IDF lp_uart_ll_enable_bus_clock/reset_register.
    p.LP_PERI.CLK_EN.modify(.{ .LP_UART_CK_EN = 1 });
    p.LP_PERI.RESET_EN.modify(.{ .LP_UART_RESET_EN = 1 });
    p.LP_PERI.RESET_EN.modify(.{ .LP_UART_RESET_EN = 0 });
    p.LP_CLKRST.LPPERI.modify(.{ .LP_UART_CLK_SEL = @intFromBool(config.clock == .xtal_d2) });
    u.CLK_CONF.modify(.{ .TX_SCLK_EN = 1, .RX_SCLK_EN = 1 });
    u.INT_ENA.raw = 0;
    u.INT_CLR.raw = 0x000c7fff; // Defined W1C flags only; reserved bits stay zero.
    u.CLKDIV_SYNC.write(.{ .CLKDIV = @intCast(divider >> 4), .CLKDIV_FRAG = @truncate(divider) });
    u.CONF0_SYNC.write(.{ .BIT_NUM = 3, .STOP_BIT_NUM = 1, .MEM_CLK_EN = 1, .LOOPBACK = @intFromBool(config.loopback), .RXFIFO_RST = 1, .TXFIFO_RST = 1 });
    try sync(poll_limit);
    u.CONF0_SYNC.modify(.{ .RXFIFO_RST = 0, .TXFIFO_RST = 0 });
    try sync(poll_limit);
    // TRM Table 7.13-1: fixed GPIO4 RX / GPIO5 TX. Loopback needs no pads.
    if (!config.loopback) {
        const apply_pad = if (companion.enabled) io.apply_cold else io.apply;
        apply_pad(4, .{ .function = .peripheral });
        apply_pad(5, .{ .function = .peripheral, .input = false, .output = true, .initial_level = 1 });
    }
}

pub fn configure_match(pattern: [3]u8) error{Timeout}!void {
    if (comptime !companion.enabled or companion.is_lp) @compileError("LP UART match setup is HP-only");
    @import("lp_companion_hp.zig").require_cold_setup();
    // ESP-IDF v6.1.1 uart_wakeup.c, uart_char_seq_wk_configure: the pattern
    // starts at CHAR0, CHAR_NUM is its length minus one, and a mask bit makes
    // that character a wildcard.
    u.SLEEP_CONF1.write(.{ .WK_CHAR0 = pattern[0] });
    u.SLEEP_CONF0.write(.{ .WK_CHAR1 = pattern[1], .WK_CHAR2 = pattern[2] });
    u.SLEEP_CONF2.modify(.{ .WK_MODE_SEL = 3, .WK_CHAR_NUM = pattern.len - 1, .WK_CHAR_MASK = 0 });
    try sync(100_000);
}

fn sync(poll_limit: u32) error{Timeout}!void {
    u.REG_UPDATE.write(.{ .REG_UPDATE = 1 });
    var left = poll_limit;
    while (u.REG_UPDATE.read().REG_UPDATE != 0) {
        if (left == 0) return error.Timeout;
        left -= 1;
    }
}

pub fn write_byte(byte: u8, poll_limit: u32) Error!void {
    if (comptime companion.enabled and (!companion.is_lp or companion.descriptor.uart == null))
        @compileError("ESP32-C6 LP UART transfers require the LP UART descriptor");
    if (companion.enabled and poll_limit >= 0x80000000) return error.Timeout;
    const cs = if (companion.enabled) microzig.interrupt.enter_critical_section() else {};
    defer if (companion.enabled) cs.leave();
    if (comptime companion.enabled) @import("lp_companion_lp.zig").require_running();
    const started = if (companion.enabled) microzig.hal.lp_companion.cycles() else {};
    var left = poll_limit;
    while (u.AFIFO_STATUS.read().TX_AFIFO_FULL != 0) {
        if (comptime companion.enabled) {
            if (microzig.hal.lp_companion.cycles() -% started >= poll_limit) return error.Timeout;
        } else {
            if (left == 0) return error.Timeout;
            left -= 1;
        }
    }
    u.FIFO.write(.{ .RXFIFO_RD_BYTE = byte });
}

pub fn read_byte(poll_limit: u32) Error!u8 {
    if (comptime companion.enabled and (!companion.is_lp or companion.descriptor.uart == null))
        @compileError("ESP32-C6 LP UART transfers require the LP UART descriptor");
    if (companion.enabled and poll_limit >= 0x80000000) return error.Timeout;
    const cs = if (companion.enabled) microzig.interrupt.enter_critical_section() else {};
    defer if (companion.enabled) cs.leave();
    if (comptime companion.enabled) @import("lp_companion_lp.zig").require_running();
    const started = if (companion.enabled) microzig.hal.lp_companion.cycles() else {};
    var left = poll_limit;
    while (true) {
        const raw = u.INT_RAW.read();
        if (raw.PARITY_ERR_INT_RAW != 0 or raw.FRM_ERR_INT_RAW != 0 or raw.RXFIFO_OVF_INT_RAW != 0) {
            u.INT_CLR.write(.{ .PARITY_ERR_INT_CLR = 1, .FRM_ERR_INT_CLR = 1, .RXFIFO_OVF_INT_CLR = 1 });
            return error.RxFault;
        }
        if (u.STATUS.read().RXFIFO_CNT != 0) return u.FIFO.read().RXFIFO_RD_BYTE;
        if (comptime companion.enabled) {
            if (microzig.hal.lp_companion.cycles() -% started >= poll_limit) return error.Timeout;
        } else {
            if (left == 0) return error.Timeout;
            left -= 1;
        }
    }
}

const impl = @This();

pub const CompanionApi = struct {
    pub const Error = impl.Error;
    pub const Config = impl.Config;
    pub const apply = impl.apply;
    pub const write_byte = impl.write_byte;
    pub const read_byte = impl.read_byte;
};
