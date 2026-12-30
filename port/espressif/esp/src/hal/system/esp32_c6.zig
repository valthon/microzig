const shared = @import("shared-registers");
const std = @import("std");
const microzig = @import("microzig");

const is_h2 = @import("../compatibility.zig").chip == .esp32_h2;
const PCR = microzig.chip.peripherals.PCR;
const INTPRI = microzig.chip.peripherals.INTPRI;

/// Peripheral mask for the PCR configuration registers.
///
/// Unlike the esp32c3, which gathers every peripheral into two PERIP_CLK_ENx bitmasks, the
/// esp32c6 gives each peripheral its own PCR configuration register holding a clock enable and a
/// reset bit. The mask below is therefore a plain set of flags rather than a hardware layout.
// H2 PCR fields used by its port (ESP-IDF v6.1.1 soc/esp32h2/register/soc/pcr_reg.h).
pub const PeripheralMask = if (is_h2) packed struct {
    uart0: bool = false,
    uart1: bool = false,
    timergroup0: bool = false,
    timergroup1: bool = false,
    systimer: bool = false,
    usb_device: bool = false,
    iomux: bool = false,
    i2c_ext0: bool = false,
    i2c_ext1: bool = false,
    i2s0: bool = false,
    twai0: bool = false,
    pcnt: bool = false,
    mcpwm: bool = false,
    rmt: bool = false,
    dma: bool = false,
    spi2: bool = false,
    modem: bool = false,
} else packed struct {
    pub const empty: PeripheralMask = .{};
    pub const all: PeripheralMask = empty.inverse();

    pub const keep_enabled: PeripheralMask = .{
        .uart0 = true,
        .usb_device = true,
        .systimer = true,
        .intmtx = true,
        .iomux = true,
        .cache = true,
        .assist = true,

        // NOTE: MSPI drives the flash the code is executing from.
        .mspi = true,

        // Its PCR bits outlive a core reset, and the second-stage bootloader needs the block.
        .modem_apb = true,
    };

    pub const all_but_keep_enabled: PeripheralMask = all.subtract(keep_enabled.inverse());

    uart0: bool = false,
    uart1: bool = false,
    mspi: bool = false,
    i2c_ext0: bool = false,
    uhci0: bool = false,
    rmt: bool = false,
    ledc: bool = false,
    timergroup0: bool = false,
    timergroup1: bool = false,
    systimer: bool = false,
    twai0: bool = false,
    twai1: bool = false,
    i2s0: bool = false,
    apb_saradc: bool = false,
    tsens: bool = false,
    usb_device: bool = false,
    intmtx: bool = false,
    pcnt: bool = false,
    etm: bool = false,
    mcpwm: bool = false,
    parl_io: bool = false,
    sdio_slave: bool = false,
    pvt_monitor: bool = false,
    dma: bool = false,
    spi2: bool = false,
    crypto_aes: bool = false,
    crypto_sha: bool = false,
    crypto_rsa: bool = false,
    crypto_ecc: bool = false,
    crypto_ds: bool = false,
    crypto_hmac: bool = false,
    iomux: bool = false,
    mem_monitor: bool = false,
    regdma: bool = false,
    retention: bool = false,
    trace: bool = false,
    assist: bool = false,
    cache: bool = false,
    modem_apb: bool = false,

    const Backing = @typeInfo(PeripheralMask).@"struct".backing_integer.?;

    /// Combines two peripherals masks. Binary or.
    pub fn combine(self: PeripheralMask, other: PeripheralMask) PeripheralMask {
        return @bitCast(@as(Backing, @bitCast(self)) | @as(Backing, @bitCast(other)));
    }

    /// Subtracts two peripherals masks. Binary and.
    pub fn subtract(self: PeripheralMask, other: PeripheralMask) PeripheralMask {
        return @bitCast(@as(Backing, @bitCast(self)) & @as(Backing, @bitCast(other)));
    }

    /// Inverses the peripheral mask. Binary not.
    pub fn inverse(self: PeripheralMask) PeripheralMask {
        return @bitCast(~@as(Backing, @bitCast(self)));
    }
};

/// Maps a `PeripheralMask` field onto the PCR configuration register that gates it.
const Mapping = struct {
    /// Name of the `PeripheralMask` field.
    field: []const u8,
    /// Name of the PCR configuration register.
    register: []const u8,
    /// Prefix of the `_CLK_EN` and `_RST_EN` fields inside that register. It does not always
    /// match the name of the register, TIMERGROUP0_CONF holds TG0_CLK_EN for example.
    prefix: []const u8,
};

const mappings: []const Mapping = &.{
    .{ .field = "uart0", .register = "UART0_CONF", .prefix = "UART0" },
    .{ .field = "uart1", .register = "UART1_CONF", .prefix = "UART1" },
    .{ .field = "mspi", .register = "MSPI_CONF", .prefix = "MSPI" },
    if (is_h2) .{ .field = "i2c_ext0", .register = "I2C0_CONF", .prefix = "I2C0" } else .{ .field = "i2c_ext0", .register = "I2C_CONF", .prefix = "I2C" },
    .{ .field = "i2c_ext1", .register = "I2C1_CONF", .prefix = "I2C1" },
    .{ .field = "uhci0", .register = "UHCI_CONF", .prefix = "UHCI" },
    .{ .field = "rmt", .register = "RMT_CONF", .prefix = "RMT" },
    .{ .field = "ledc", .register = "LEDC_CONF", .prefix = "LEDC" },
    .{ .field = "timergroup0", .register = "TIMERGROUP0_CONF", .prefix = "TG0" },
    .{ .field = "timergroup1", .register = "TIMERGROUP1_CONF", .prefix = "TG1" },
    .{ .field = "systimer", .register = "SYSTIMER_CONF", .prefix = "SYSTIMER" },
    .{ .field = "twai0", .register = "TWAI0_CONF", .prefix = "TWAI0" },
    .{ .field = "twai1", .register = "TWAI1_CONF", .prefix = "TWAI1" },
    .{ .field = "i2s0", .register = "I2S_CONF", .prefix = "I2S" },
    .{ .field = "apb_saradc", .register = "SARADC_CONF", .prefix = "SARADC" },
    .{ .field = "tsens", .register = "TSENS_CLK_CONF", .prefix = "TSENS" },
    .{ .field = "usb_device", .register = "USB_DEVICE_CONF", .prefix = "USB_DEVICE" },
    .{ .field = "intmtx", .register = "INTMTX_CONF", .prefix = "INTMTX" },
    .{ .field = "pcnt", .register = "PCNT_CONF", .prefix = "PCNT" },
    .{ .field = "etm", .register = "ETM_CONF", .prefix = "ETM" },
    .{ .field = "mcpwm", .register = "PWM_CONF", .prefix = "PWM" },
    .{ .field = "parl_io", .register = "PARL_IO_CONF", .prefix = "PARL" },
    .{ .field = "sdio_slave", .register = "SDIO_SLAVE_CONF", .prefix = "SDIO_SLAVE" },
    .{ .field = "pvt_monitor", .register = "PVT_MONITOR_CONF", .prefix = "PVT_MONITOR" },
    .{ .field = "dma", .register = "GDMA_CONF", .prefix = "GDMA" },
    .{ .field = "spi2", .register = "SPI2_CONF", .prefix = "SPI2" },
    .{ .field = "crypto_aes", .register = "AES_CONF", .prefix = "AES" },
    .{ .field = "crypto_sha", .register = "SHA_CONF", .prefix = "SHA" },
    .{ .field = "crypto_rsa", .register = "RSA_CONF", .prefix = "RSA" },
    .{ .field = "crypto_ecc", .register = "ECC_CONF", .prefix = "ECC" },
    .{ .field = "crypto_ds", .register = "DS_CONF", .prefix = "DS" },
    .{ .field = "crypto_hmac", .register = "HMAC_CONF", .prefix = "HMAC" },
    .{ .field = "iomux", .register = "IOMUX_CONF", .prefix = "IOMUX" },
    .{ .field = "mem_monitor", .register = "MEM_MONITOR_CONF", .prefix = "MEM_MONITOR" },
    .{ .field = "regdma", .register = "REGDMA_CONF", .prefix = "REGDMA" },
    .{ .field = "retention", .register = "RETENTION_CONF", .prefix = "RETENTION" },
    .{ .field = "trace", .register = "TRACE_CONF", .prefix = "TRACE" },
    .{ .field = "assist", .register = "ASSIST_CONF", .prefix = "ASSIST" },
    .{ .field = "cache", .register = "CACHE_CONF", .prefix = "CACHE" },
    // NOTE: the modem block gates its clock and its reset from the same register, but the reset
    // bit is called MODEM_RST_EN rather than MODEM_APB_RST_EN.
    .{ .field = "modem_apb", .register = "MODEM_APB_CONF", .prefix = "MODEM_APB" },
    .{ .field = "modem", .register = "MODEM_CONF", .prefix = "MODEM" },
};

comptime {
    // Every mask field must be backed by a mapping, otherwise setting it would silently do
    // nothing.
    @setEvalBranchQuota(@typeInfo(PeripheralMask).@"struct".field_names.len * mappings.len * 16);
    for (@typeInfo(PeripheralMask).@"struct".field_names) |field| {
        for (mappings) |mapping| {
            if (std.mem.eql(u8, mapping.field, field)) break;
        } else @compileError("no PCR mapping for peripheral mask field \"" ++ field ++ "\"");
    }
}

const Bit = enum {
    clock_enable,
    reset,

    fn suffix(bit: Bit) []const u8 {
        return switch (bit) {
            .clock_enable => "_CLK_EN",
            .reset => "_RST_EN",
        };
    }
};

fn write_bit(mask: PeripheralMask, comptime bit: Bit, value: u1) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    guard_etm(mask);
    write_bit_locked(mask, bit, value);
}

const companion = @import("../lp_companion_config.zig");

inline fn guard_etm(mask: PeripheralMask) void {
    if (comptime companion.enabled) {
        if (mask.etm) @import("../lp_companion_hp.zig").require_hp_owned_lp_access();
    }
}

fn write_bit_locked(mask: PeripheralMask, comptime bit: Bit, value: u1) void {
    inline for (mappings) |mapping| {
        if (@hasField(PeripheralMask, mapping.field) and @field(mask, mapping.field)) {
            const register = &@field(PCR, mapping.register);
            const name = comptime blk: {
                // MODEM_APB_CONF is the one register whose reset bit does not repeat the full
                // prefix of its clock enable bit.
                if (bit == .reset and std.mem.eql(u8, mapping.register, "MODEM_APB_CONF"))
                    break :blk "MODEM_RST_EN";
                break :blk mapping.prefix ++ bit.suffix();
            };

            const Fields = @Struct(.auto, null, &.{name}, &.{u1}, &.{.{}});
            var fields: Fields = undefined;
            @field(fields, name) = value;
            shared.modify(register, fields);
        }
    }
}

/// Disables most peripheral clocks and puts peripherals in the reset state to bring them to a
/// known state.
pub fn init() void {
    if (comptime companion.enabled) {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        @import("../lp_companion_hp.zig").require_hp_owned_lp_access();
        init_impl(false);
        return;
    }
    init_impl(false);
}

pub fn init_companion_hp() void {
    @import("../lp_companion_hp.zig").require_initializing();
    init_impl(true);
}

pub fn reset_etm_cold() void {
    @import("../lp_companion_hp.zig").require_cold_setup();
    write_bit_locked(.{ .etm = true }, .clock_enable, 0);
    write_bit_locked(.{ .etm = true }, .reset, 1);
}

inline fn init_impl(comptime preserve_etm: bool) void {
    if (is_h2) {
        // A core reset, such as the one a USB host requests, does not reset the radio. Its MAC can
        // still receive, and its clock gates stay as the last application left them. ESP-IDF resets
        // it before a restart (v6.1.1 esp_system/port/soc/esp32h2/system_internal.c).
        write_bit(.{ .modem = true }, .reset, 1);
        // Keep the bootloader's USB configuration while ensuring its bus
        // clock and the IO MUX clock are enabled.
        enable_clocks_and_release_reset(.{ .usb_device = true, .iomux = true, .modem = true });
        return;
    }

    // ESP-IDF v6.0.2 bootloader_init_mem (also called by the application):
    // disable access-path filters and set every implemented master to TEE.
    // C6 TRM v1.2 §§16.3.1, 16.3.2.3, 16.4: mode 0 is TEE; other masters
    // reset to REE2. Region boundaries/permissions are left untouched.
    const peripherals = microzig.chip.peripherals;
    peripherals.HP_APM.FUNC_CTRL.write(.{});
    if (comptime !companion.enabled) {
        peripherals.LP_APM0.FUNC_CTRL.write(.{});
        peripherals.LP_APM.FUNC_CTRL.write(.{});
    }
    // IDF soc/esp32c6/apm_defs.h APM_MASTER_MASK_ALL.
    inline for (0..32) |id| {
        if (0x03cd007f & (@as(u32, 1) << id) != 0) {
            const name = std.fmt.comptimePrint("M{d}", .{id});
            @field(peripherals.TEE, name ++ "_MODE_CTRL").modify_one(name ++ "_MODE", 0);
        }
    }
    if (comptime !companion.enabled)
        peripherals.LP_TEE.M0_MODE_CTRL.modify(.{ .M0_MODE = 0 });

    reset_peripherals(preserve_etm);
}

inline fn reset_peripherals(comptime preserve_etm: bool) void {
    if (preserve_etm) {
        var mask: PeripheralMask = .all_but_keep_enabled;
        mask.etm = false;
        write_bit_locked(mask, .clock_enable, 0);
        write_bit_locked(mask, .reset, 1);
    } else {
        clocks_enable_clear(.all_but_keep_enabled);
        peripheral_reset_set(.all_but_keep_enabled);
    }

    // Put the modem registers back to their defaults but leave them reachable, as ESP-IDF does
    // (v6.1.1 esp_system/port/soc/esp32c6/system_internal.c). A core reset, such as the one a
    // USB host requests, keeps PCR_MODEM_APB_CONF. If it finds the block gated or held in reset,
    // the bootloader cannot turn on the analog I2C clock and aborts in regi2c_enable_block().
    clocks_enable_set(.{ .modem_apb = true });
    peripheral_reset(.{ .modem_apb = true });
}

test "startup leaves the modem registers reset to defaults and reachable" {
    const modem = if (is_h2) PCR.MODEM_CONF else PCR.MODEM_APB_CONF;
    // Defaults, the block gated and held in reset, and each of the two alone.
    for ([_]u2{ 0b01, 0b10, 0b00, 0b11 }) |leftover| {
        modem.start(leftover);
        if (is_h2) init() else reset_peripherals(false);
        try std.testing.expectEqual(0b01, modem.value());
        try std.testing.expect(modem.was_reset_with_clock());
    }
}

test "startup gates and resets every peripheral outside keep_enabled" {
    // The H2 startup leaves the other peripherals as the bootloader set them.
    if (is_h2) return error.SkipZigTest;
    inline for (mappings) |mapping| {
        if (@hasField(PeripheralMask, mapping.field)) @field(PCR, mapping.register).start(0b01);
    }
    reset_peripherals(false);
    inline for (mappings) |mapping| {
        if (@hasField(PeripheralMask, mapping.field)) {
            const kept = @field(PeripheralMask.keep_enabled, mapping.field);
            try std.testing.expectEqual(if (kept) 0b01 else 0b10, @field(PCR, mapping.register).value());
        }
    }
}

/// Sets the clock enable bits of the peripherals in the mask.
pub fn clocks_enable_set(mask: PeripheralMask) void {
    write_bit(mask, .clock_enable, 1);
}

/// Clears the clock enable bits of the peripherals in the mask.
pub fn clocks_enable_clear(mask: PeripheralMask) void {
    write_bit(mask, .clock_enable, 0);
}

/// Sets and clears the reset bits of the peripherals in the mask. Resets the peripherals.
pub fn peripheral_reset(mask: PeripheralMask) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    guard_etm(mask);
    write_bit_locked(mask, .reset, 1);
    write_bit_locked(mask, .reset, 0);
}

/// Sets the reset bits of the peripherals in the mask.
pub fn peripheral_reset_set(mask: PeripheralMask) void {
    write_bit(mask, .reset, 1);
}

/// Clears the reset bits of the peripherals in the mask.
pub fn peripheral_reset_clear(mask: PeripheralMask) void {
    write_bit(mask, .reset, 0);
}

/// Enable clocks and release peripherals from reset.
pub fn enable_clocks_and_release_reset(mask: PeripheralMask) void {
    if (comptime companion.enabled) {
        if (mask.etm) {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            guard_etm(mask);
            write_bit_locked(mask, .clock_enable, 1);
            write_bit_locked(mask, .reset, 0);
            return;
        }
    }
    clocks_enable_set(mask);
    peripheral_reset_clear(mask);
}

pub const CPU_Interrupt = enum {
    cpu_interrupt_0,
    cpu_interrupt_1,
    cpu_interrupt_2,
    cpu_interrupt_3,

    // H2: ESP-IDF v6.1.1 soc/esp32h2/include/soc/interrupts.h and
    // soc/esp32h2/register/soc/intpri_reg.h define the same software interrupt interface.
    pub fn source(cpu_interrupt: CPU_Interrupt) microzig.cpu.interrupt.Source {
        return switch (cpu_interrupt) {
            .cpu_interrupt_0 => .cpu_intr_from_cpu_0,
            .cpu_interrupt_1 => .cpu_intr_from_cpu_1,
            .cpu_interrupt_2 => .cpu_intr_from_cpu_2,
            .cpu_interrupt_3 => .cpu_intr_from_cpu_3,
        };
    }

    pub fn set_pending(cpu_interrupt: CPU_Interrupt, enabled: bool) void {
        const regs: @TypeOf(&INTPRI.CPU_INTR_FROM_CPU_0) = switch (cpu_interrupt) {
            .cpu_interrupt_0 => @ptrCast(&INTPRI.CPU_INTR_FROM_CPU_0),
            .cpu_interrupt_1 => @ptrCast(&INTPRI.CPU_INTR_FROM_CPU_1),
            .cpu_interrupt_2 => @ptrCast(&INTPRI.CPU_INTR_FROM_CPU_2),
            .cpu_interrupt_3 => @ptrCast(&INTPRI.CPU_INTR_FROM_CPU_3),
        };
        regs.write(.{
            .CPU_INTR_FROM_CPU_0 = @intFromBool(enabled),
        });
    }
};
