//! Host register boundary for HAL tests.
const std = @import("std");
const assert = std.debug.assert;
const Mmio = @import("core").mmio.Mmio;
pub const drivers = @import("drivers");

pub const chip = struct {
    pub const peripherals = struct {
        pub const DMA1 = &dma1;
        pub const DMA2 = &dma2;
        pub const TIM2 = &tim2;
        pub const PFIC = &pfic;
        pub const RCC = &rcc;
        pub const RTC = &rtc;
        pub const BKP = &bkp;
        pub const PWR = &pwr;
        pub const IWDG = &iwdg;
        pub const EXTEND = &extend;
        pub const GPIOA = &gpio_ports[0];
        pub const GPIOB = &gpio_ports[1];
        pub const GPIOC = &gpio_ports[2];
        pub const GPIOD = &gpio_ports[3];
    };

    pub const types = struct {
        pub const peripherals = struct {
            pub const DMA1 = DMA_Registers;
        };
    };
};

pub const hal = struct {
    pub const hsi_frequency = 8_000_000;
    pub const clocks = struct {
        pub var frequency: u32 = 8_000_000;

        pub fn is_ready() bool {
            return true;
        }

        pub fn enable_peripheral_clock(peripheral: enum { DMA1, DMA2, TIM2 }) void {
            if (peripheral == .DMA2) rcc.AHBPCENR.modify(.{ .DMA2EN = 1 });
        }

        pub fn get_freqs() struct { pclk1: u32, hclk: u32 } {
            return .{ .pclk1 = frequency, .hclk = frequency };
        }
    };
};

pub const cpu = struct {
    pub const riscv_calling_convention: @import("std").builtin.CallingConvention = .auto;
    pub const interrupt = struct {
        var tim2_enabled: bool = false;
        pub fn enable(_: enum { TIM2 }) void {
            tim2_enabled = true;
        }
        pub fn is_enabled(_: enum { TIM2 }) bool {
            return tim2_enabled;
        }
        pub fn clear_pending(line: enum { TIM2, SysTick }) void {
            switch (line) {
                .TIM2 => pfic.IPRR2.write_raw(1 << (44 - 32)),
                .SysTick => pfic.IPRR1.write_raw(1 << 12),
            }
        }
    };
};

pub const interrupt = struct {
    pub var enabled = true;

    pub fn globally_enabled() bool {
        return enabled;
    }

    pub fn enter_critical_section() CriticalSection {
        const previous = enabled;
        enabled = false;
        return .{ .previous = previous };
    }

    pub const CriticalSection = struct {
        previous: bool,

        pub fn leave(section: CriticalSection) void {
            enabled = section.previous;
        }
    };
};

const Word = Mmio(u32);

const DMA_Config = Mmio(packed struct(u32) {
    EN: u1 = 0,
    TCIE: u1 = 0,
    HTIE: u1 = 0,
    TEIE: u1 = 0,
    DIR: u1 = 0,
    CIRC: u1 = 0,
    PINC: u1 = 0,
    MINC: u1 = 0,
    PSIZE: u2 = 0,
    MSIZE: u2 = 0,
    PL: u2 = 0,
    MEM2MEM: u1 = 0,
    reserved_15: u17 = 0,
});
const DMA_Count = Mmio(packed struct(u32) { NDT: u16 = 0, reserved: u16 = 0 });
const DMA_Registers = struct {
    // WCH CH32F/V20x_V30x_V31x RM §11.3.1–2, DMAx_INTFR and DMAx_INTFCR.
    // Tests inject hardware status directly into INTFR.
    INTFR: Mmio(packed struct(u32) {
        GIF1: u1 = 0,
        TCIF1: u1 = 0,
        padding_2: u22 = 0,
        GIF7: u1 = 0,
        TCIF7: u1 = 0,
        HTIF7: u1 = 0,
        TEIF7: u1 = 0,
        padding_28: u4 = 0,
    }) = .{ .raw = 0 },
    INTFCR: Word = .{ .raw = 0 },
    CFGR1: DMA_Config = .{ .raw = 0 },
    CNTR1: DMA_Count = .{ .raw = 0 },
    PADDR1: Word = .{ .raw = 0 },
    MADDR1: Word = .{ .raw = 0 },
    CFGR7: DMA_Config = .{ .raw = 0 },
    CNTR7: DMA_Count = .{ .raw = 0 },
    PADDR7: Word = .{ .raw = 0 },
    MADDR7: Word = .{ .raw = 0 },
};
var dma1: DMA_Registers = .{};
var dma2: struct {
    INTFR: Word = .{ .raw = 0 },
    INTFCR: Word = .{ .raw = 0 },
    CFGR4: DMA_Config = .{ .raw = 0 },
    CNTR4: DMA_Count = .{ .raw = 0 },
    PADDR4: Word = .{ .raw = 0 },
    MADDR4: Word = .{ .raw = 0 },
} = .{};

const ConfigRegister = struct {
    raw: u32 = 0,
    writes: usize = 0,

    pub fn write_raw(reg: *ConfigRegister, value: u32) void {
        reg.raw = value;
        reg.writes += 1;
    }
};

const GPIO_Port = struct {
    CFGLR: ConfigRegister = .{},
    CFGHR: ConfigRegister = .{},
    INDR: Word = .{ .raw = 0 },
    OUTDR: Word = .{ .raw = 0 },
    BSHR: Word = .{ .raw = 0 },
    BCR: Word = .{ .raw = 0 },
};
var gpio_ports: [4]GPIO_Port = @splat(.{});

var bkp: extern struct {
    reserved: u32 = 0,
    DATAR1: Word = .{ .raw = 0 },
    DATAR2_10: [9]Word = @splat(.{ .raw = 0 }),
    TPCTLR: Mmio(packed struct(u32) { TPE: u1, TPAL: u1, reserved: u30 = 0 }) = .{ .raw = 0 },
    TPCSR: Mmio(packed struct(u32) { TEF: u1, reserved: u31 = 0 }) = .{ .raw = 0 },
} = .{};

var iwdg: extern struct {
    CTLR: Word = .{ .raw = 0 },
    PSCR: Word = .{ .raw = 0 },
    RLDR: Word = .{ .raw = 0 },
    STATR: Word = .{ .raw = 0 },
} = .{};

var pwr: struct {
    CTLR: Mmio(packed struct(u32) { DBP: u1, reserved: u31 = 0 }) = .{ .raw = 0 },
} = .{};

/// An RCC gate or reset register. A simulated interrupt sets `pending_isr`
/// at the next access made with interrupts enabled, between the read and
/// the write of a read-modify-write, as it can on the hardware.
fn RccRegister(comptime Value: type, comptime on_isr: ?fn () void, comptime on_reset: ?fn (u32) void) type {
    return struct {
        const Self = @This();

        raw: u32 = 0,
        pending_isr: u32 = 0,
        /// Writes made with interrupts enabled, and resets asserted.
        unmasked_writes: u32 = 0,
        pulses: u32 = 0,

        pub fn read(reg: *Self) Value {
            return @bitCast(reg.raw);
        }

        pub fn write_raw(reg: *Self, value: u32) void {
            reg.service_pending_isr();
            if (interrupt.enabled) reg.unmasked_writes += 1;
            if (value & ~reg.raw != 0) {
                reg.pulses += 1;
                if (on_reset) |hook| hook(value);
            }
            reg.raw = value;
        }

        pub fn modify(reg: *Self, fields: anytype) void {
            var value = reg.read();
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field|
                @field(value, field) = @field(fields, field);
            reg.write_raw(@bitCast(value));
        }

        pub fn modify_one(reg: *Self, comptime field: []const u8, value: @FieldType(Value, field)) void {
            var current = reg.read();
            @field(current, field) = value;
            reg.write_raw(@bitCast(current));
        }

        pub fn service_pending_isr(reg: *Self) void {
            if (reg.pending_isr == 0 or !interrupt.enabled) return;
            reg.raw |= reg.pending_isr;
            reg.pending_isr = 0;
            if (on_isr) |hook| hook();
        }
    };
}

// Field layouts from chips/ch32v20x.svd.
const Apb1Gate = RccRegister(packed struct(u32) {
    TIM2EN: u1 = 0,
    TIM3EN: u1 = 0,
    TIM4EN: u1 = 0,
    TIM5EN: u1 = 0,
    TIM6EN: u1 = 0,
    TIM7EN: u1 = 0,
    USART6_EN: u1 = 0,
    USART7_EN: u1 = 0,
    USART8_EN: u1 = 0,
    padding_9: u2 = 0,
    WWDGEN: u1 = 0,
    padding_12: u2 = 0,
    SPI2EN: u1 = 0,
    SPI3EN: u1 = 0,
    padding_16: u1 = 0,
    USART2EN: u1 = 0,
    USART3EN: u1 = 0,
    UART4EN: u1 = 0,
    UART5EN: u1 = 0,
    I2C1EN: u1 = 0,
    I2C2EN: u1 = 0,
    USBDEN: u1 = 0,
    padding_24: u1 = 0,
    CAN1EN: u1 = 0,
    CAN2EN: u1 = 0,
    BKPEN: u1 = 0,
    PWREN: u1 = 0,
    DACEN: u1 = 0,
    padding_30: u2 = 0,
}, null, null);

const Apb2Gate = RccRegister(packed struct(u32) {
    AFIOEN: u1 = 0,
    padding_1: u1 = 0,
    IOPAEN: u1 = 0,
    IOPBEN: u1 = 0,
    IOPCEN: u1 = 0,
    IOPDEN: u1 = 0,
    IOPEEN: u1 = 0,
    padding_7: u2 = 0,
    ADC1EN: u1 = 0,
    ADC2EN: u1 = 0,
    TIM1EN: u1 = 0,
    SPI1EN: u1 = 0,
    TIM8EN: u1 = 0,
    USART1EN: u1 = 0,
    padding_15: u4 = 0,
    TIM9_EN: u1 = 0,
    TIM10_EN: u1 = 0,
    padding_21: u11 = 0,
}, null, null);

const AhbGate = RccRegister(packed struct(u32) {
    DMA1EN: u1 = 0,
    DMA2EN: u1 = 0,
    SRAMEN: u1 = 0,
    padding_3: u1 = 0,
    FLITFEN: u1 = 0,
    padding_5: u1 = 0,
    CRCEN: u1 = 0,
    padding_7: u1 = 0,
    FSMCEN: u1 = 0,
    TRNG_EN: u1 = 0,
    SDIOEN: u1 = 0,
    USBHS_EN: u1 = 0,
    OTG_EN: u1 = 0,
    DVP_EN: u1 = 0,
    ETHMACEN: u1 = 0,
    ETHMACTXEN: u1 = 0,
    ETHMACRXEN: u1 = 0,
    padding_17: u15 = 0,
}, start_dma2, null);

/// The interrupt that enables DMA2 also starts its channel 4.
fn start_dma2() void {
    if (rcc.AHBPCENR.read().DMA2EN != 0) dma2.CFGR4.modify(.{ .EN = 1 });
}

const Apb1Reset = RccRegister(packed struct(u32) {
    TIM2RST: u1 = 0,
    TIM3RST: u1 = 0,
    TIM4RST: u1 = 0,
    TIM5RST: u1 = 0,
    TIM6RST: u1 = 0,
    TIM7RST: u1 = 0,
    UART6RST: u1 = 0,
    UART7RST: u1 = 0,
    UART8RST: u1 = 0,
    padding_9: u2 = 0,
    WWDGRST: u1 = 0,
    padding_12: u2 = 0,
    SPI2RST: u1 = 0,
    SPI3RST: u1 = 0,
    padding_16: u1 = 0,
    USART2RST: u1 = 0,
    USART3RST: u1 = 0,
    USART4RST: u1 = 0,
    USART5RST: u1 = 0,
    I2C1RST: u1 = 0,
    I2C2RST: u1 = 0,
    USBDRST: u1 = 0,
    padding_24: u1 = 0,
    CAN1RST: u1 = 0,
    CAN2RST: u1 = 0,
    BKPRST: u1 = 0,
    PWRRST: u1 = 0,
    DACRST: u1 = 0,
    padding_30: u2 = 0,
}, null, reset_tim2);

fn reset_tim2(value: u32) void {
    if (value & 1 != 0) tim2 = .{};
}

const Apb2Reset = RccRegister(packed struct(u32) {
    AFIORST: u1 = 0,
    padding_1: u1 = 0,
    IOPARST: u1 = 0,
    IOPBRST: u1 = 0,
    IOPCRST: u1 = 0,
    IOPDRST: u1 = 0,
    IOPERST: u1 = 0,
    padding_7: u2 = 0,
    ADC1RST: u1 = 0,
    ADC2RST: u1 = 0,
    TIM1RST: u1 = 0,
    SPI1RST: u1 = 0,
    TIM8RST: u1 = 0,
    USART1RST: u1 = 0,
    padding_15: u4 = 0,
    TIM9RST: u1 = 0,
    TIM10RST: u1 = 0,
    padding_21: u11 = 0,
}, null, null);

var rcc: struct {
    CTLR: ClockControl = .{},
    INTR: ClockInterrupt = .{},
    CFGR0: ClockConfig = .{},
    CFGR2: ConnectivityConfig = .{},
    APB1PCENR: Apb1Gate = .{},
    APB2PCENR: Apb2Gate = .{},
    AHBPCENR: AhbGate = .{},
    APB1PRSTR: Apb1Reset = .{},
    APB2PRSTR: Apb2Reset = .{},
    RSTSCKR: ResetStatus = .{},
    BDCTLR: Mmio(packed struct(u32) {
        LSEON: u1 = 0,
        LSERDY: u1 = 0,
        RTCSEL: u2 = 0,
        RTCEN: u1 = 0,
        reserved: u27 = 0,
    }) = .{ .raw = 0 },
} = .{};

const ResetStatus = struct {
    const Value = packed struct(u32) {
        LSION: u1 = 0,
        LSIRDY: u1 = 0,
        padding: u22 = 0,
        RMVF: u1 = 0,
        reserved_25: u1 = 0,
        PINRSTF: u1 = 0,
        PORRSTF: u1 = 0,
        SFTRSTF: u1 = 0,
        IWDGRSTF: u1 = 0,
        WWDGRSTF: u1 = 0,
        reserved_31: u1 = 0,
    };

    raw: u32 = 0,

    pub fn read(reg: *const ResetStatus) Value {
        return @bitCast(reg.raw);
    }

    pub fn write(reg: *ResetStatus, value: Value) void {
        var status = if (value.RMVF != 0) Value{} else reg.read();
        status.LSION = value.LSION;
        status.LSIRDY = value.LSION;
        reg.raw = @bitCast(status);
    }
};

var extend: struct { EXTEND_CTR: LockupRegister = .{} } = .{};

const LockupRegister = struct {
    latched: bool = false,
    hsi_prescaler: u1 = 0,
    eth_10m: u1 = 0,
    pending_clear: bool = true,

    pub fn read(reg: *LockupRegister) struct { LOCKUP_RSTF: u1, HSIPRE: u1 = 0, ETH10M: u1 = 0, ETHRGMII: u1 = 0 } {
        // Simulate a pending ISR clearing both registers after RCC was read.
        if (reg.pending_clear and interrupt.enabled) {
            rcc.RSTSCKR.raw = 0;
            reg.latched = false;
        }
        return .{ .LOCKUP_RSTF = @intFromBool(reg.latched), .HSIPRE = reg.hsi_prescaler, .ETH10M = reg.eth_10m };
    }

    pub fn write(reg: *LockupRegister, value: @TypeOf(reg.read())) void {
        if (value.LOCKUP_RSTF != 0) reg.latched = false;
        reg.hsi_prescaler = value.HSIPRE;
        reg.eth_10m = value.ETH10M;
    }

    pub fn modify(reg: *LockupRegister, fields: anytype) void {
        var value = reg.read();
        inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field|
            @field(value, field) = @field(fields, field);
        reg.write(value);
    }
};

const RtcHalf = Mmio(packed struct(u32) { ALR: u16, padding: u16 = 0 });
var rtc: struct {
    CTLRL: RtcControl = .{},
    PSCRH: Mmio(packed struct(u32) { PRL: u4, padding: u28 = 0 }) = .{ .raw = 0 },
    PSCRL: Mmio(packed struct(u32) { PRL: u16, padding: u16 = 0 }) = .{ .raw = 0 },
    CNTH: Mmio(packed struct(u32) { CNT: u16, padding: u16 = 0 }) = .{ .raw = 0 },
    CNTL: Mmio(packed struct(u32) { CNT: u16, padding: u16 = 0 }) = .{ .raw = 0 },
    ALRMH: RtcHalf = .{ .raw = 0 },
    ALRML: RtcHalf = .{ .raw = 0 },
} = .{};

const RtcControl = struct {
    status: packed struct(u32) {
        SECF: u1 = 0,
        ALRF: u1 = 0,
        OWF: u1 = 0,
        RSF: u1 = 1,
        CNF: u1 = 0,
        RTOFF: u1 = 1,
        padding: u26 = 0,
    } = .{},
    ticks_on_config: u32 = 0,

    pub fn read(reg: *RtcControl) @TypeOf(reg.status) {
        return reg.status;
    }

    pub fn write_raw(reg: *RtcControl, value: u32) void {
        const was_configuring = reg.status.CNF != 0;
        const flags: u32 = @bitCast(reg.status);
        reg.status = @bitCast((flags & (value | 0x20) & 0x2f) | (value & 0x10));
        if (rcc.BDCTLR.read().RTCEN != 0) reg.status.RSF = 1;
        if (!was_configuring and reg.status.CNF != 0)
            tim2.CNT.raw += reg.ticks_on_config;
    }
};
var pfic: struct {
    STK_SR: Word = .{ .raw = 0 },
    IRER1: Word = .{ .raw = 0 },
    IRER2: Word = .{ .raw = 0 },
    IRER3: Word = .{ .raw = 0 },
    IRER4: Word = .{ .raw = 0 },
    IPRR1: Word = .{ .raw = 0 },
    IPRR2: Word = .{ .raw = 0 },
    IPRR3: Word = .{ .raw = 0 },
    IPRR4: Word = .{ .raw = 0 },
    ITHRESDR: Word = .{ .raw = 0 },
    VTFADDRR0: Word = .{ .raw = 0 },
    VTFADDRR1: Word = .{ .raw = 0 },
    VTFADDRR2: Word = .{ .raw = 0 },
    VTFADDRR3: Word = .{ .raw = 0 },
    STK_CTLR: Mmio(packed struct(u32) { STE: u1, STIE: u1, STCLK: u1, STRE: u1, MODE: u1, padding: u27 = 0 }) = .{ .raw = 0 },
    STK_CNTL: Word = .{ .raw = 0 },
    STK_CNTH: Word = .{ .raw = 0 },
} = .{};

var tim2: struct {
    CTLR1: Mmio(packed struct(u32) { CEN: u1, padding_1: u2 = 0, OPM: u1 = 0, padding_4: u28 = 0 }) = .{ .raw = 0 },
    SMCFGR: Word = .{ .raw = 0 },
    DMAINTENR: Mmio(packed struct(u32) { UIE: u1, padding: u31 = 0 }) = .{ .raw = 0 },
    PSC: Mmio(packed struct(u32) { PSC: u16, padding: u16 = 0 }) = .{ .raw = 0 },
    ATRLR: Word = .{ .raw = 0 },
    SWEVGR: UpdateEvent = .{},
    INTFR: Mmio(packed struct(u32) { UIF: u1, padding: u31 = 0 }) = .{ .raw = 0 },
    CNT: TimerCount = .{},
} = .{};

const UpdateEvent = struct {
    pub fn write(_: *UpdateEvent, event: struct { UG: u1 }) void {
        assert(!interrupt.enabled);
        assert(tim2.CTLR1.read().CEN == 0 and tim2.DMAINTENR.read().UIE == 0);
        if (event.UG == 1) {
            tim2.CNT.raw = 0;
            tim2.INTFR.raw = 1;
        }
    }
};

const ClockInterrupt = struct {
    const Value = packed struct(u32) { CSSF: u1 = 0, CSSC: u1 = 0, padding: u30 = 0 };
    raw: Value = .{},

    pub fn read(reg: *ClockInterrupt) Value {
        return reg.raw;
    }

    pub fn write(reg: *ClockInterrupt, value: Value) void {
        if (value.CSSC != 0) reg.raw.CSSF = 0;
    }
};

const ClockControl = struct {
    status: packed struct(u32) {
        HSIRDY: u1 = 0,
        HSERDY: u1 = 0,
        PLLRDY: u1 = 0,
        PLL2RDY: u1 = 0,
        PLL3RDY: u1 = 0,
        CSSON: u1 = 0,
        HSEBYP: u1 = 0,
        reserved: u25 = 0,
    } = .{},
    hse_stuck: bool = false,

    pub fn read(reg: *ClockControl) @TypeOf(reg.status) {
        return reg.status;
    }

    pub fn modify(reg: *ClockControl, fields: anytype) void {
        if (@hasField(@TypeOf(fields), "HSION")) reg.status.HSIRDY = fields.HSION;
        if (@hasField(@TypeOf(fields), "HSEON") and !reg.hse_stuck) reg.status.HSERDY = fields.HSEON;
        if (@hasField(@TypeOf(fields), "CSSON")) reg.status.CSSON = fields.CSSON;
        if (@hasField(@TypeOf(fields), "HSEBYP")) {
            assert(reg.status.HSERDY == 0);
            reg.status.HSEBYP = fields.HSEBYP;
        }
        if (@hasField(@TypeOf(fields), "PLLON")) reg.status.PLLRDY = fields.PLLON;
        if (@hasField(@TypeOf(fields), "PLL2ON")) reg.status.PLL2RDY = fields.PLL2ON;
        if (@hasField(@TypeOf(fields), "PLL3ON")) reg.status.PLL3RDY = fields.PLL3ON;
    }
};

const ClockConfig = struct {
    watch_apb1: bool = false,
    removed_pll_prescaler: bool = false,
    status: packed struct(u32) {
        SWS: u2 = 0,
        HPRE: u4 = 0,
        PPRE1: u3 = 0,
        PPRE2: u3 = 0,
        PLLSRC: u1 = 0,
        PLLXTPRE: u1 = 0,
        PLLMUL: u4 = 0,
        USBPRE: u2 = 0,
        ADCPRE: u2 = 0,
        reserved: u10 = 0,
    } = .{},

    pub fn read(reg: *ClockConfig) @TypeOf(reg.status) {
        return reg.status;
    }

    pub fn modify(reg: *ClockConfig, fields: anytype) void {
        if (@hasField(@TypeOf(fields), "PPRE1")) {
            if (reg.watch_apb1 and reg.status.SWS == 2 and reg.status.PPRE1 >= 4 and fields.PPRE1 < 4)
                reg.removed_pll_prescaler = true;
        }
        inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field| {
            @field(reg.status, if (std.mem.eql(u8, field, "SW")) "SWS" else field) = @field(fields, field);
        }
    }
};

const TimerCount = struct {
    const Value = packed struct(u32) { CNT: u16, padding: u16 = 0 };

    raw: u32 = 0,
    advance_on_read: u16 = 0,

    pub fn read(reg: *TimerCount) Value {
        const value: Value = @bitCast(reg.raw);
        if (tim2.CTLR1.read().CEN != 0) reg.raw = value.CNT +% reg.advance_on_read;
        return value;
    }

    pub fn write(reg: *TimerCount, value: Value) void {
        reg.raw = @bitCast(value);
    }

    pub fn write_raw(reg: *TimerCount, value: u32) void {
        reg.raw = value;
    }
};

const ConnectivityConfig = struct {
    const Value = struct {
        PREDIV1: u4 = 0,
        PREDIV1SRC: u1 = 0,
        PREDIV2: u4 = 0,
        PLL2MUL: u4 = 0,
    };
    value: Value = .{},

    pub fn read(reg: *const ConnectivityConfig) Value {
        return reg.value;
    }

    pub fn modify(reg: *ConnectivityConfig, value: Value) void {
        const status = rcc.CTLR.read();
        assert(status.PLLRDY == 0 and status.PLL2RDY == 0 and status.PLL3RDY == 0);
        reg.value = value;
    }
};
