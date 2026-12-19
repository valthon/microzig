const microzig = @import("microzig");
const dividers = @import("clock_dividers.zig");
const rcc_gate = @import("rcc_gate.zig");
const variant = @import("variant").chip;
const connectivity = (variant == .v30x_d8c or variant == .v307);

const RCC = microzig.chip.peripherals.RCC;
const EXTEND = microzig.chip.peripherals.EXTEND;

pub const GPIO_Block = enum {
    A,
    B,
    C,
    D,
};

pub fn enable_gpio_clock(block: GPIO_Block) void {
    // TODO: How do we know if we need to set the AFIOEN?
    switch (block) {
        .A => rcc_gate.modify(.APB2PCENR, .{
            .IOPAEN = 1,
            .AFIOEN = 1,
        }),
        .B => rcc_gate.modify(.APB2PCENR, .{
            .IOPBEN = 1,
            .AFIOEN = 1,
        }),
        .C => rcc_gate.modify(.APB2PCENR, .{
            .IOPCEN = 1,
            .AFIOEN = 1,
        }),
        .D => rcc_gate.modify(.APB2PCENR, .{
            .IOPDEN = 1,
            .AFIOEN = 1,
        }),
    }
}

/// Older name for the peripheral clock gate type.
pub const peripheral = Peripheral;

pub const Peripheral = enum {
    // AHB peripherals
    DMA1,
    DMA2,
    USBHS,
    USBOTG,
    Ethernet,

    // APB2 peripherals
    USART1,
    SPI1,
    ADC1,
    ADC2,
    TIM1,
    TIM8,
    TIM9,
    TIM10,

    // APB1 peripherals
    USART2,
    USART3,
    I2C1,
    I2C2,
    SPI2,
    TIM2,
    TIM3,
    TIM4,
    TIM5,
    TIM6,
    TIM7,
    WWDG,
    USBD,
    CAN1,
    CAN2,
    BKP,
    PWR,
};

/// Enable the clock gate for a peripheral present on the selected chip.
pub fn enable_peripheral_clock(p: Peripheral) void {
    switch (p) {
        // AHB peripherals
        .DMA1 => rcc_gate.modify(.AHBPCENR, .{ .DMA1EN = 1 }),
        .DMA2 => rcc_gate.modify(.AHBPCENR, .{ .DMA2EN = 1 }),
        .USBHS => rcc_gate.modify(.AHBPCENR, .{ .USBHS_EN = 1 }),
        .USBOTG => rcc_gate.modify(.AHBPCENR, .{ .OTG_EN = 1 }),
        .Ethernet => rcc_gate.modify(.AHBPCENR, .{ .ETHMACEN = 1, .ETHMACTXEN = 1, .ETHMACRXEN = 1 }),

        // APB2 peripherals (high-speed bus)
        .USART1 => rcc_gate.modify(.APB2PCENR, .{ .USART1EN = 1 }),
        .SPI1 => rcc_gate.modify(.APB2PCENR, .{ .SPI1EN = 1 }),
        .ADC1 => rcc_gate.modify(.APB2PCENR, .{ .ADC1EN = 1 }),
        .ADC2 => rcc_gate.modify(.APB2PCENR, .{ .ADC2EN = 1 }),
        .TIM1 => rcc_gate.modify(.APB2PCENR, .{ .TIM1EN = 1 }),
        // RM §3.4.7. The SVD spells TIM9EN and TIM10EN with an underscore.
        .TIM8 => rcc_gate.modify(.APB2PCENR, .{ .TIM8EN = 1 }),
        .TIM9 => rcc_gate.modify(.APB2PCENR, .{ .TIM9_EN = 1 }),
        .TIM10 => rcc_gate.modify(.APB2PCENR, .{ .TIM10_EN = 1 }),

        // APB1 peripherals (low-speed bus)
        .USART2 => rcc_gate.modify(.APB1PCENR, .{ .USART2EN = 1 }),
        .USART3 => rcc_gate.modify(.APB1PCENR, .{ .USART3EN = 1 }),
        .I2C1 => rcc_gate.modify(.APB1PCENR, .{ .I2C1EN = 1 }),
        .I2C2 => rcc_gate.modify(.APB1PCENR, .{ .I2C2EN = 1 }),
        .SPI2 => rcc_gate.modify(.APB1PCENR, .{ .SPI2EN = 1 }),
        .TIM2 => rcc_gate.modify(.APB1PCENR, .{ .TIM2EN = 1 }),
        .TIM3 => rcc_gate.modify(.APB1PCENR, .{ .TIM3EN = 1 }),
        .TIM4 => rcc_gate.modify(.APB1PCENR, .{ .TIM4EN = 1 }),
        .TIM5 => rcc_gate.modify(.APB1PCENR, .{ .TIM5EN = 1 }),
        .TIM6 => rcc_gate.modify(.APB1PCENR, .{ .TIM6EN = 1 }),
        .TIM7 => rcc_gate.modify(.APB1PCENR, .{ .TIM7EN = 1 }),
        .WWDG => rcc_gate.modify(.APB1PCENR, .{ .WWDGEN = 1 }),
        .USBD => rcc_gate.modify(.APB1PCENR, .{ .USBDEN = 1 }),
        // RM §3.4.8.
        .CAN1 => rcc_gate.modify(.APB1PCENR, .{ .CAN1EN = 1 }),
        .CAN2 => rcc_gate.modify(.APB1PCENR, .{ .CAN2EN = 1 }),
        .BKP => rcc_gate.modify(.APB1PCENR, .{ .BKPEN = 1 }),
        .PWR => rcc_gate.modify(.APB1PCENR, .{ .PWREN = 1 }),
    }
}

test "APB1 RMW excludes an ISR enabling backup power and WWDG" {
    const apb1 = &RCC.APB1PCENR;
    const isr_mask: u32 = 1 << 11 | 1 << 27 | 1 << 28;
    apb1.raw = 0;
    apb1.pending_isr = isr_mask;
    defer apb1.* = .{};

    enable_peripheral_clock(.I2C1);
    apb1.service_pending_isr();
    try @import("std").testing.expectEqual(isr_mask | 1 << 21, apb1.raw);
}

test "AHB and APB2 gate enables exclude an ISR enabling another gate" {
    const testing = @import("std").testing;
    const ahb = &RCC.AHBPCENR;
    const apb2 = &RCC.APB2PCENR;
    ahb.pending_isr = 1 << 1; // DMA2EN
    apb2.pending_isr = 1 << 0; // AFIOEN
    defer ahb.* = .{};
    defer apb2.* = .{};

    enable_peripheral_clock(.DMA1);
    enable_peripheral_clock(.USART1);
    ahb.service_pending_isr();
    apb2.service_pending_isr();
    try testing.expectEqual(1 << 0 | 1 << 1, ahb.raw);
    try testing.expectEqual(1 << 0 | 1 << 14, apb2.raw);
}

/// Enable AFIO (Alternate Function I/O) clock
/// Required for pin remapping and external interrupt configuration
pub fn enable_afio_clock() void {
    rcc_gate.modify(.APB2PCENR, .{ .AFIOEN = 1 });
}

// ============================================================================
// Clock Configuration System
// ============================================================================

pub const ClockSource = enum {
    /// High Speed Internal oscillator (8 MHz RC oscillator)
    hsi,
    /// High Speed External oscillator (crystal/oscillator)
    hse,
};

/// Clock configuration for a board
pub const Preset = struct {
    hse_mode: ?enum { crystal, bypass } = null,
    usbpre: u2 = 0,
    /// Clock source to use (HSI or HSE)
    source: ClockSource,
    /// Target CPU frequency in Hz
    target_frequency: u32,
    /// HSE crystal/oscillator frequency (required if source == .hse)
    hse_frequency: ?u32 = null,
    /// Actual base HSE divider if startup left an HSE PLL active with
    /// USBPRE=11. RM §3.4.2 makes this selection lot-dependent on V203RB.
    startup_usbpre11_hse_divider: ?dividers.Usbpre11HseDivider = null,
};

pub const Config = Preset;

const divided_hse = variant == .v203_d8 or variant == .v208;

/// Validate clock configuration at compile time and compute its PLL encoding.
fn pll_multiplier(comptime config: Config) ?u4 {
    switch (config.source) {
        .hsi => return switch (config.target_frequency) {
            8_000_000 => null,
            24_000_000, 48_000_000 => 4,
            else => @compileError("Unsupported target_frequency for HSI. Supported: 8 MHz, 24 MHz, 48 MHz"),
        },
        .hse => {
            const hse = config.hse_frequency orelse
                @compileError("hse_frequency must be specified when using HSE clock source");
            if (standard and config.hse_mode == null)
                @compileError("an HSE preset must declare crystal or bypass mode");
            if (hse == 0 or hse > 144_000_000) @compileError("HSE rate is outside the system clock range");
            if (config.target_frequency == hse) return null;
            if (config.target_frequency != 48_000_000 and config.target_frequency != 96_000_000 and config.target_frequency != 144_000_000)
                @compileError("Unsupported HSE target frequency. Use direct HSE, 48 MHz, 96 MHz or 144 MHz");
            return dividers.hse_multiplier(hse, config.target_frequency, if (connectivity) 1 else (dividers.hse_pll_denominator(divided_hse, config.usbpre, 0, config.startup_usbpre11_hse_divider) orelse
                @compileError("USBPRE=11 needs the actual HSE divider")) / 2, connectivity) orelse
                @compileError("HSE frequency and input divider cannot synthesize target_frequency with a supported PLL multiplier");
        },
    }
}

const standard = variant != .legacy;
const Phase = enum { startup, switching, ready, failed };
var phase: Phase = .startup;
var preset_applied = false;
var ever_claimed = false;
var cpu_handoff_done = false;
var hse_failed: u8 = 0;
/// The HSE rate `init_legacy` applied, which overrides the board's.
var legacy_hse_frequency: ?u32 = null;

pub fn board_preset() ?Preset {
    if (@hasDecl(microzig, "config") and microzig.config.has_board) {
        if (@hasDecl(microzig.board, "clock_preset")) return microzig.board.clock_preset;
        if (@hasDecl(microzig.board, "clock_config")) return microzig.board.clock_config;
    }
    return null;
}

fn selected_preset() ?Preset {
    return microzig.options.hal.clock_preset;
}

fn provenance() ?Preset {
    if (standard) return selected_preset() orelse board_preset();
    return board_preset();
}

fn board_hse_frequency() ?u32 {
    if (!standard) {
        if (legacy_hse_frequency) |frequency| return frequency;
    }
    return preset_hse_frequency();
}

fn board_startup_divider() ?dividers.Usbpre11HseDivider {
    return if (provenance()) |preset| preset.startup_usbpre11_hse_divider else null;
}

/// HSE frequency of the clock preset startup uses: the app's selection, else
/// the board's. Comptime-known; a legacy runtime `init` value is not included.
pub fn preset_hse_frequency() ?u32 {
    if (provenance()) |preset| {
        if (preset.hse_frequency) |frequency| return frequency;
    }
    return if (board_preset()) |preset| preset.hse_frequency else null;
}

pub fn hse_frequency() u32 {
    return board_hse_frequency() orelse 0;
}

const StartupError = error{ ClockLocked, ClockUnavailable, StartupTimeout, HseFailed };
const Ready = enum { hsi, hse, hse_stopped, pll_stopped, pll_locked };

// DS V2.7 Tables 4-11, 4-13 and 4-15. Allow at least 10 ms at
// maximum SYSCLK for each acknowledgment, including crystal startup.
const startup_poll_budget = 144_000_000 / 100;
const hsi_poll_budget = 8_000_000 / 100;

fn wait_ready(comptime ready: Ready, budget: u32) error{StartupTimeout}!void {
    for (0..budget) |_| {
        const status = RCC.CTLR.read();
        if (switch (ready) {
            .hsi => status.HSIRDY != 0,
            .hse => status.HSERDY != 0,
            .hse_stopped => status.HSERDY == 0,
            .pll_stopped => status.PLLRDY == 0 and
                (if (connectivity) status.PLL2RDY == 0 and status.PLL3RDY == 0 else true),
            .pll_locked => status.PLLRDY != 0,
        }) return;
    }
    return error.StartupTimeout;
}

fn select_source(comptime source: u2) error{StartupTimeout}!void {
    RCC.CFGR0.modify(.{ .SW = source });
    for (0..startup_poll_budget) |_| {
        if (RCC.CFGR0.read().SWS == source) return;
    }
    return error.StartupTimeout;
}

fn switch_to_hsi() error{StartupTimeout}!void {
    RCC.CTLR.modify(.{ .HSION = 1 });
    try wait_ready(.hsi, startup_poll_budget);
    try select_source(0);
    RCC.CFGR0.modify(.{ .HPRE = 0, .PPRE1 = 0, .PPRE2 = 0 });
    // RM V2.5 §3.4.12: retire both auxiliary PLLs before changing PREDIV2.
    if (connectivity) {
        RCC.CTLR.modify(.{ .PLLON = 0, .PLL2ON = 0, .PLL3ON = 0 });
    } else {
        RCC.CTLR.modify(.{ .PLLON = 0 });
    }
    try wait_ready(.pll_stopped, hsi_poll_budget);
    RCC.CTLR.modify(.{ .HSEON = 0 });
    try wait_ready(.hse_stopped, hsi_poll_budget);
}

fn acknowledge_css() bool {
    if (RCC.INTR.read().CSSF == 0) return false;
    @atomicStore(u8, &hse_failed, 1, .monotonic);
    // RM V2.5 §3.4.3: CSSC is write-one-to-clear. Preserve IRQ enables.
    var control = RCC.INTR.read();
    control.CSSC = 1;
    RCC.INTR.write(control);
    return true;
}

pub fn css_nmi() callconv(microzig.cpu.riscv_calling_convention) void {
    if (!acknowledge_css() and @atomicLoad(u8, &hse_failed, .monotonic) == 0)
        @panic("CH32V unexpected NMI");
}

fn interrupt_handoff() void {
    const pfic = microzig.chip.peripherals.PFIC;
    // RM V2.5 §9.5.2: PFIC write-one disable and pending clear.
    pfic.IRER1.write_raw(0xffff_5000);
    pfic.IPRR1.write_raw(0xffff_5000);
    pfic.IRER2.write_raw(0xffff_ffff);
    pfic.IPRR2.write_raw(0xffff_ffff);
    pfic.IRER3.write_raw(0xffff_ffff);
    pfic.IPRR3.write_raw(0xffff_ffff);
    pfic.IRER4.write_raw(0xff);
    pfic.IPRR4.write_raw(0xff);
    pfic.ITHRESDR.write_raw(0);
    pfic.VTFADDRR0.write_raw(0);
    pfic.VTFADDRR1.write_raw(0);
    pfic.VTFADDRR2.write_raw(0);
    pfic.VTFADDRR3.write_raw(0);
    RCC.CTLR.modify(.{ .CSSON = 0 });
    _ = acknowledge_css();
}

pub fn cpu_startup() void {
    interrupt_handoff();
    @import("time.zig").freeze();
    switch_to_hsi() catch |err| {
        phase = .failed;
        @panic(@errorName(err));
    };
    cpu_handoff_done = true;
}

fn apply(comptime config: Preset) (error{ StartupTimeout, HseFailed })!void {
    const multiplier = comptime pll_multiplier(config);
    if (standard and config.source == .hse and @atomicLoad(u8, &hse_failed, .monotonic) != 0)
        return error.HseFailed;
    try switch_to_hsi();
    if (config.source == .hse) {
        if (standard) RCC.CTLR.modify(.{ .HSEBYP = @intFromBool(config.hse_mode == .bypass) });
        RCC.CTLR.modify(.{ .HSEON = 1 });
        try wait_ready(.hse, hsi_poll_budget);
    }
    @import("extend.zig").modify(.{ .HSIPRE = @intFromBool(config.source == .hsi and multiplier != null and config.target_frequency == 48_000_000) });
    RCC.CFGR0.modify(.{
        .PLLSRC = @intFromBool(config.source == .hse and multiplier != null),
        .PLLXTPRE = 0,
        .PLLMUL = multiplier orelse 0,
        .USBPRE = config.usbpre,
        .ADCPRE = 0,
    });
    if (connectivity)
        RCC.CFGR2.modify(.{ .PREDIV1 = 0, .PREDIV1SRC = 0, .PREDIV2 = 0, .PLL2MUL = 0 });

    if (multiplier != null) {
        RCC.CTLR.modify(.{ .PLLON = 1 });
        try wait_ready(.pll_locked, hsi_poll_budget);
        if (config.target_frequency > 24_000_000) RCC.CFGR0.modify(.{ .PPRE1 = 4 });
        try select_source(2);
    } else if (config.source == .hse) {
        try select_source(1);
    }
}

pub fn init_legacy(comptime config: Config) void {
    if (config.hse_frequency) |frequency| legacy_hse_frequency = frequency;
    apply(config) catch |err| @panic(@errorName(err));
}

pub fn init() StartupError!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    switch (phase) {
        .ready => {
            if (ever_claimed or preset_applied) return error.ClockLocked;
            return;
        },
        .startup => {},
        .switching, .failed => return error.ClockUnavailable,
    }
    phase = .switching;
    errdefer phase = .failed;
    if (!cpu_handoff_done) {
        interrupt_handoff();
        @import("time.zig").freeze();
    }
    if (comptime selected_preset()) |preset| {
        try apply(preset);
        preset_applied = true;
    } else if (live_freqs() == null) {
        try switch_to_hsi();
    }
    const rates = live_freqs() orelse return error.ClockUnavailable;
    @import("time.zig").start(rates);
    phase = .ready;
    @import("time.zig").enable_irq();
}

/// Board and HAL entry may reuse Ready even after a driver claim.
pub fn ensure_ready() StartupError!void {
    if (!is_ready()) try init();
}

pub fn is_ready() bool {
    if (!standard or !@hasDecl(microzig, "config")) return true;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return phase == .ready;
}

pub fn note_claim() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    ever_claimed = true;
}

pub fn is_configured() bool {
    return is_ready() and preset_applied;
}

// ============================================================================
// Clock Speed Query Functions
// ============================================================================

pub const ClockSpeeds = struct {
    sysclk: u32,
    hclk: u32,
    pclk1: u32,
    pclk2: u32,
    adcclk: u32,
};

/// Use the snapshot once initialization has configured RCC. Before
/// initialization the stock startup can still use its known HSI clock.
pub fn get_freqs() ClockSpeeds {
    return try_get_freqs() orelse @panic("initialize clocks before querying an unknown HSE rate");
}

/// Return null when the inherited clock cannot be decoded safely.
pub fn try_get_freqs() ?ClockSpeeds {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (phase == .switching or phase == .failed) return null;
    if (!standard) return read_freqs(board_hse_frequency(), board_startup_divider());
    return live_freqs();
}

fn live_freqs() ?ClockSpeeds {
    const cfgr = RCC.CFGR0.read();
    const control = RCC.CTLR.read();
    if (cfgr.SWS == 3) return null;
    if (cfgr.SWS == 2 and control.PLLRDY == 0) return null;
    const external = dividers.source_uses_hse(cfgr.SWS, cfgr.PLLSRC != 0);
    if (external) {
        if (control.HSERDY == 0 or @atomicLoad(u8, &hse_failed, .monotonic) != 0 or
            (board_hse_frequency() orelse 0) == 0) return null;
        if (cfgr.SWS == 2) {
            if (!connectivity and cfgr.USBPRE == 3 and board_startup_divider() == null) return null;
            if (connectivity and RCC.CFGR2.read().PREDIV1SRC != 0 and control.PLL2RDY == 0) return null;
        }
    } else if (control.HSIRDY == 0) return null;
    const rates = read_freqs(board_hse_frequency(), board_startup_divider()) orelse return null;
    // RM V2.5 §3.2: the family system and bus clocks top out at 144 MHz.
    if (rates.sysclk > 144_000_000 or rates.pclk1 == 0) return null;
    return rates;
}

test "legacy HSE readback uses the rate init_legacy applied" {
    if (standard) return error.SkipZigTest;
    const testing = @import("std").testing;
    // An HSE source selected without a known rate cannot be decoded.
    RCC.CTLR.modify(.{ .HSEON = 1 });
    RCC.CFGR0.modify(.{ .SW = 1 });
    try testing.expectEqual(null, try_get_freqs());

    init_legacy(.{ .source = .hse, .hse_frequency = 12_000_000, .target_frequency = 12_000_000 });
    try testing.expectEqual(12_000_000, get_freqs().sysclk);
}

/// Return null when the selected source needs a rate nobody supplied.
fn read_freqs(hse: ?u32, startup_divider: ?dividers.Usbpre11HseDivider) ?ClockSpeeds {
    var sysclk: u32 = 0;
    const hsi = microzig.hal.hsi_frequency;

    const config = RCC.CFGR0.read();
    // The hardware changes SWS only once the requested source is active.
    if (config.SWS == 2) {
        const twice_mul = dividers.main_multiplier_twice(config.PLLMUL, connectivity);
        if (config.PLLSRC == 0) {
            const divisor: u32 = if (EXTEND.EXTEND_CTR.read().HSIPRE != 0) 2 else 4;
            sysclk = (hsi * twice_mul) / divisor;
        } else if (connectivity) {
            const pll = RCC.CFGR2.read();
            sysclk = dividers.connectivity_hse_pll(
                hse orelse return null,
                twice_mul,
                pll.PREDIV1,
                pll.PREDIV1SRC != 0,
                pll.PREDIV2,
                pll.PLL2MUL,
            );
        } else {
            const divisor = dividers.hse_pll_denominator(divided_hse, config.USBPRE, config.PLLXTPRE, startup_divider) orelse
                return null;
            const crystal_hz: u64 = hse orelse return null;
            sysclk = @intCast(@min((crystal_hz * twice_mul + divisor - 1) / divisor, 0xffff_ffff));
        }
    } else {
        sysclk = switch (config.SWS) {
            0 => hsi,
            1 => hse orelse return null,
            else => return null,
        };
    }

    const hclk = dividers.ahb_frequency(sysclk, config.HPRE);
    const pclk1 = hclk >> dividers.apb_shift(config.PPRE1);
    const pclk2 = hclk >> dividers.apb_shift(config.PPRE2);
    const adcclk = pclk2 / dividers.adc_divisor(config.ADCPRE);

    return .{
        .sysclk = sysclk,
        .hclk = hclk,
        .pclk1 = pclk1,
        .pclk2 = pclk2,
        .adcclk = adcclk,
    };
}

// ============================================================================
// Enable + configure USBFS/OTG clocks.
// ============================================================================
pub fn enable_usbfs_clock() error{ ClockUnavailable, UnsupportedClock }!void {
    try set_usb_divider();
    enable_peripheral_clock(.USBOTG);
}

pub fn enable_usbd_clock() error{ ClockUnavailable, UnsupportedClock }!void {
    try set_usb_divider();
    rcc_gate.modify(.APB1PCENR, .{ .USBDEN = 1 });
}

fn set_usb_divider() error{ ClockUnavailable, UnsupportedClock }!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!is_ready()) return error.ClockUnavailable;
    const rates = try_get_freqs() orelse return error.ClockUnavailable;
    const setting: u2 = switch (rates.sysclk) {
        48_000_000 => 0,
        96_000_000 => 1,
        144_000_000 => 2,
        else => return error.UnsupportedClock,
    };
    if (divided_hse) {
        if (RCC.CFGR0.read().USBPRE != setting) return error.UnsupportedClock;
    } else {
        RCC.CFGR0.modify(.{ .USBPRE = setting });
    }
}

// ============================================================================
// Enable + configure USBHS clocks.
// ============================================================================

/// This configures RCC_CFGR2 fields for the USBHS PHY PLL reference (if present),
/// selects whether the USBHS 48MHz clock comes from the system PLL clock or the USB PHY,
/// and enables the AHB clock gate for USBHS.
///
/// Note: The SVD names bit31 as `USBFSSRC`, but the reference manual
/// describes it as `USBHSSRC` ("USBHS 48MHz clock source selection").
pub const USB_HS_ClockConfig = struct {
    pub const RefSource = enum { hse, hsi };
    /// Desired PHY PLL reference frequency (the USBHSCLK field selects one of these).
    /// If null, we'll pick the highest one we can generate exactly: 8MHz, then 5MHz, 4MHz, 3MHz.
    pub const RefFreq = enum(u2) {
        mhz3 = 0b00,
        mhz4 = 0b01,
        mhz8 = 0b10,
        mhz5 = 0b11,
    };

    /// If true select USB PHY as the 48MHz source and enable the PHY internal PLL.
    /// If false, select PLL CLK as the 48MHz source (you must ensure a valid 48MHz PLL clock exists).
    use_phy_48mhz: bool = true,

    /// PHY PLL reference source (only used when use_phy_48mhz).
    ref_source: RefSource = .hse,

    /// Frequency of the chosen ref_source, in Hz.
    /// Typical: HSE crystal (e.g. 8_000_000, 12_000_000, 24_000_000) or HSI (often 8_000_000).
    ref_source_hz: u32,

    ref_freq: ?RefFreq = null,
};

fn div_to_usbhsdiv(div: u32) u3 {
    // RCC_CFGR2 USBHSDIV encoding:
    // 000: /1, 001: /2, ... 111: /8
    return @as(u3, @intCast(div - 1));
}

fn hz_for_ref(ref: USB_HS_ClockConfig.RefFreq) u32 {
    return switch (ref) {
        .mhz3 => 3_000_000,
        .mhz4 => 4_000_000,
        .mhz5 => 5_000_000,
        .mhz8 => 8_000_000,
    };
}

// TODO: ch32v30x 144MHz config

/// Selects USBHS Clock source, options are:
/// - "PLL CLK" 48MHz source (cfg.use_phy_48mhz = false), or
/// - "USB PHY" 48MHz source (cfg.use_phy_48mhz = true),
///   in which case it also configures the PHY PLL reference (USBHSCLK/USBHSPLLSRC/USBHSDIV)
///   and enables the PHY internal PLL (USBHSPLL).
pub fn enable_usbhs_clock(comptime cfg: USB_HS_ClockConfig) void {
    if (!is_ready() or try_get_freqs() == null) @panic("ClockUnavailable");
    // If caller prefers PLL CLK, set PLL CLK selection and keep PHY PLL off.
    if (!cfg.use_phy_48mhz) {
        RCC.CFGR2.modify(.{
            // SVD name mismatch: USBFSSRC field == USBHS 48MHz source select per RM.
            .USBFSSRC = 0, // 0: PLL CLK
            .USBHSPLL = 0, // PHY internal PLL disabled
        });
        enable_peripheral_clock(.USBHS);
        return;
    }

    // The system clock init may have already enabled this oscillator.
    switch (cfg.ref_source) {
        .hse => {
            if (RCC.CTLR.read().HSEON == 0) RCC.CTLR.modify(.{ .HSEON = 1 });
            wait_ready(.hse, startup_poll_budget) catch |err| @panic(@errorName(err));
        },
        .hsi => {
            if (RCC.CTLR.read().HSION == 0) RCC.CTLR.modify(.{ .HSION = 1 });
            wait_ready(.hsi, startup_poll_budget) catch |err| @panic(@errorName(err));
        },
    }

    // Choose a reference frequency and divider that is exactly achievable.
    const candidates = [_]USB_HS_ClockConfig.RefFreq{ .mhz8, .mhz5, .mhz4, .mhz3 };

    comptime var chosen_ref: USB_HS_ClockConfig.RefFreq = undefined;
    comptime var chosen_div: u32 = 0;
    comptime {
        if (cfg.ref_freq) |forced| {
            const want = hz_for_ref(forced);
            var found = false;
            for (1..9) |div| {
                if (cfg.ref_source_hz % div == 0 and (cfg.ref_source_hz / div) == want) {
                    chosen_ref = forced;
                    chosen_div = div;
                    found = true;
                    break;
                }
            }
            if (!found) {
                @compileError("USBHS PHY PLL ref cannot be generated exactly from ref_source_hz with /1..8 prescaler.");
            }
        } else {
            var found = false;
            for (candidates) |ref| {
                const want = hz_for_ref(ref);
                for (1..9) |div| {
                    if (cfg.ref_source_hz % div == 0 and (cfg.ref_source_hz / div) == want) {
                        chosen_ref = ref;
                        chosen_div = div;
                        found = true;
                        break;
                    }
                }
                if (found) break;
            }
            if (!found) {
                @compileError("USBHS PHY PLL ref cannot be generated: need 3/4/5/8MHz from ref_source_hz using /1..8 prescaler.");
            }
        }
    }
    // Program CFGR2:
    // - USBHSPLLSRC: 0=HSE, 1=HSI
    // - USBHSDIV: prescaler (/1..8)
    // - USBHSCLK: selects which ref freq the PHY PLL expects (3/4/8/5 MHz)
    // - USBHSPLL: enable PHY internal PLL
    // - USBHSSRC (SVD calls it USBFSSRC): 1=USB PHY as 48MHz source
    RCC.CFGR2.modify(.{
        .USBHSPLLSRC = switch (cfg.ref_source) {
            .hse => 0,
            .hsi => 1,
        },
        .USBHSDIV = div_to_usbhsdiv(chosen_div),
        .USBHSCLK = @as(u2, @backingInt(chosen_ref)),
        .USBHSPLL = 1,
        .USBFSSRC = 1, // RM: USBHS 48MHz clock source = USB PHY
    });

    enable_peripheral_clock(.USBHS);
}

// ============================================================================
// Convenience Functions for HAL Modules
// ============================================================================

/// Get the configured SYSCLK. Use get_hclk for the AHB clock.
pub fn get_sysclk() u32 {
    return get_freqs().sysclk;
}

/// Get the APB1 peripheral clock frequency (PCLK1).
pub fn get_pclk1() u32 {
    return get_freqs().pclk1;
}

/// Get the APB2 peripheral clock frequency (PCLK2).
pub fn get_pclk2() u32 {
    return get_freqs().pclk2;
}

/// Get the AHB clock frequency (HCLK).
/// This is typically the same as SYSCLK unless the AHB prescaler is configured.
pub fn get_hclk() u32 {
    return get_freqs().hclk;
}
