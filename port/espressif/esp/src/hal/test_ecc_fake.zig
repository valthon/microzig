//! Register model of the ECC accelerator and its PCR clock, reset and power fields for the
//! `hal/ecc.zig` host tests, on either chip. A START runs the operation at once with std's P-256,
//! unless the test makes that call hang or fail its verification. The model records what the
//! tests check: where the operand windows stood when reset was asserted and memory powered down,
//! and whether any operand was written while the engine was unpowered or still calculating.
const std = @import("std");
const Std = std.crypto.ecc.P256;

pub const Chip = enum { c6, h2 };

pub const interrupt = struct {
    /// Critical sections entered and not yet left.
    pub var depth: u32 = 0;

    pub fn enter_critical_section() struct {
        pub fn leave(_: @This()) void {
            depth -= 1;
        }
    } {
        depth += 1;
        return .{};
    }
};

pub const ecc_test = struct {
    pub const State = struct {
        /// Index of the START that never completes, or null.
        hang_on_start: ?u32 = null,
        /// Index of the START whose verification fails, or null.
        reject_on_start: ?u32 = null,
        /// Index of the START whose verification passes but whose product it stores with the low
        /// bit of y flipped, a result off the curve, or null.
        corrupt_on_start: ?u32 = null,

        starts: u32 = 0,
        /// K as written before each START, big-endian.
        start_scalars: [4][32]u8 = undefined,
        /// MULT_CONF's SECURITY_MODE at each START.
        start_security_modes: [4]u1 = @splat(0),
        /// PX and PY word writes between the previous START (or reset of the model) and each START.
        point_writes_before_start: [4]u32 = @splat(0),
        point_writes: u32 = 0,
        /// Writes to any modelled register.
        register_writes: u32 = 0,
        clock_enables: u32 = 0,
        running: bool = false,
        wrote_unpowered: bool = false,
        wrote_while_running: bool = false,
        reset_pulsed_while_running: bool = false,
        /// Every operand window held zero at the last reset assertion.
        zero_at_reset: bool = false,
        /// Every operand window held zero when the memory was last powered down.
        zero_at_power_down: bool = false,
        /// Clock off, reset asserted and memory powered down.
        powered_down: bool = true,
        /// Mode 3 with K = 1 stores 2·P, as the ESP32-C6 engine does (`hal/ecc.zig`,
        /// `multiply_mode`).
        doubles_one: bool = false,
    };

    pub var model: State = .{};

    pub fn reset() void {
        model = .{};
        memory = @splat(@splat(0xa5a5_a5a5));
        clock_on = false;
        in_reset = true;
        memory_powered = false;
        int_raw = false;
        verification = false;
    }
};

const state = &ecc_test.model;

/// Bank order: K, PX, PY, QX, QY, QZ; words little-endian as in the hardware.
var memory: [6][8]u32 = @splat(@splat(0xa5a5_a5a5));
var clock_on = false;
var in_reset = true;
var memory_powered = false;
var int_raw = false;
var verification = false;

/// Both chips have K, PX, PY and the Q windows (`hal/ecc.zig`, `operand_banks`).
fn banks(comptime chip: Chip) usize {
    _ = chip;
    return 6;
}

fn all_zero(comptime chip: Chip) bool {
    for (memory[0..banks(chip)]) |bank| for (bank) |word| if (word != 0) return false;
    return true;
}

fn bytes_of(bank: usize) [32]u8 {
    var out: [32]u8 = undefined;
    for (0..8) |i| std.mem.writeInt(u32, out[32 - (i + 1) * 4 ..][0..4], memory[bank][i], .big);
    return out;
}

fn store(bank: usize, bytes: [32]u8) void {
    for (0..8) |i| memory[bank][i] = std.mem.readInt(u32, bytes[32 - (i + 1) * 4 ..][0..4], .big);
}

fn update_power() void {
    state.powered_down = !clock_on and in_reset and !memory_powered;
}

fn reset_changed(comptime chip: Chip, asserted: bool) void {
    if (asserted and !in_reset) {
        if (state.running) state.reset_pulsed_while_running = true;
        state.running = false;
        int_raw = false;
        verification = false;
        state.zero_at_reset = all_zero(chip);
    }
    in_reset = asserted;
    update_power();
}

fn clock_changed(on: bool) void {
    if (on and !clock_on) state.clock_enables += 1;
    clock_on = on;
    update_power();
}

fn memory_power_changed(comptime chip: Chip, powered: bool) void {
    if (!powered and memory_powered) state.zero_at_power_down = all_zero(chip);
    memory_powered = powered;
    update_power();
}

fn start(work_mode: u2, security_mode: u1) void {
    const index = state.starts;
    state.starts += 1;
    state.start_scalars[index] = bytes_of(0);
    state.start_security_modes[index] = security_mode;
    state.point_writes_before_start[index] = state.point_writes;
    state.point_writes = 0;
    if (state.hang_on_start == index) {
        state.running = true;
        return;
    }
    var valid = state.reject_on_start != index;
    if (Std.fromSerializedAffineCoordinates(bytes_of(1), bytes_of(2), .big)) |point| {
        if (work_mode == 3) {
            const one = @as([31]u8, @splat(0)) ++ .{1};
            const k = if (state.doubles_one and std.mem.eql(u8, &bytes_of(0), &one)) @as([31]u8, @splat(0)) ++ .{2} else bytes_of(0);
            if (point.mulPublic(k, .big)) |product| {
                const a = product.affineCoordinates();
                var y = a.y.toBytes(.big);
                if (state.corrupt_on_start == index) y[31] ^= 1;
                store(1, a.x.toBytes(.big));
                store(2, y);
                // Mode 3 leaves Jacobian data in QX, QY, QZ: the H2's result (H2 TRM v1.2
                // §20.4.2.3), and on the C6 nonzero words that are not the product (bench #17).
                store(3, a.x.toBytes(.big));
                store(4, a.y.toBytes(.big));
                store(5, @as([31]u8, @splat(0)) ++ .{1});
            } else |_| valid = false;
        }
    } else |_| valid = false;
    verification = valid;
    int_raw = true;
}

fn Register(comptime Fields: type, comptime on_write: fn (old: Fields, new: Fields) void) type {
    return struct {
        var value: Fields = .{};

        pub fn read(_: @This()) Fields {
            return value;
        }

        pub fn write(_: @This(), new: Fields) void {
            state.register_writes += 1;
            const old = value;
            value = new;
            on_write(old, new);
        }

        pub fn write_raw(self: @This(), raw: @Int(.unsigned, @bitSizeOf(Fields))) void {
            self.write(@bitCast(raw));
        }

        pub fn modify_one(self: @This(), comptime name: []const u8, field: @FieldType(Fields, name)) void {
            var new = value;
            @field(new, name) = field;
            self.write(new);
        }

        pub fn modify(self: @This(), fields: anytype) void {
            var new = value;
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| @field(new, name) = @field(fields, name);
            self.write(new);
        }
    };
}

/// A C6 PCR configuration register with the clock enable in bit 0 and the reset in bit 1, and the
/// hooks of `test_system_c6_microzig.zig` that the `hal/system/esp32_c6.zig` startup tests call,
/// which this binary compiles too.
fn PcrConf(comptime Fields: type, comptime on_write: fn (old: Fields, new: Fields) void) type {
    return struct {
        var reset_with_clock = false;

        const Self = @This();
        const Inner = Register(Fields, struct {
            fn f(old: Fields, new: Fields) void {
                if (low_bits(new) == 0b11) reset_with_clock = true;
                on_write(old, new);
            }
        }.f);

        fn low_bits(fields: Fields) u2 {
            return @truncate(@as(u32, @bitCast(fields)));
        }

        /// Sets what the last boot left in the clock enable and reset bits.
        pub fn start(_: Self, left: u2) void {
            var new = Inner.read(.{});
            new = @bitCast((@as(u32, @bitCast(new)) & ~@as(u32, 0b11)) | left);
            Inner.write(.{}, new);
            reset_with_clock = false;
        }

        pub fn value(_: Self) u2 {
            return low_bits(Inner.read(.{}));
        }

        /// Whether the block was in reset with its clock on since `start`.
        pub fn was_reset_with_clock(_: Self) bool {
            return reset_with_clock;
        }

        pub fn read(_: Self) Fields {
            return Inner.read(.{});
        }

        pub fn write(_: Self, new: Fields) void {
            Inner.write(.{}, new);
        }

        pub fn write_raw(_: Self, raw: u32) void {
            Inner.write_raw(.{}, raw);
        }

        pub fn modify_one(_: Self, comptime name: []const u8, field: @FieldType(Fields, name)) void {
            Inner.modify_one(.{}, name, field);
        }

        pub fn modify(_: Self, fields: anytype) void {
            Inner.modify(.{}, fields);
        }
    };
}

fn ignore(comptime Fields: type) fn (Fields, Fields) void {
    return struct {
        fn f(_: Fields, _: Fields) void {}
    }.f;
}

fn Operand(comptime chip: Chip, comptime bank: usize, comptime word: usize) type {
    const Fields = struct { VALUE: u32 = 0 };
    return struct {
        pub fn read(_: @This()) Fields {
            return .{ .VALUE = memory[bank][word] };
        }

        pub fn write(_: @This(), new: Fields) void {
            state.register_writes += 1;
            if (!clock_on or in_reset or !memory_powered) state.wrote_unpowered = true;
            if (state.running) state.wrote_while_running = true;
            if (bank == 1 or bank == 2) state.point_writes += 1;
            memory[bank][word] = new.VALUE;
            _ = chip;
        }
    };
}

const bank_names = .{ "K", "PX", "PY", "QX", "QY", "QZ" };
const word_names = .{ "0", "1", "2", "3", "4", "5", "6", "7" };

fn Operands(comptime chip: Chip) type {
    const count = banks(chip) * 8;
    var names: [count][:0]const u8 = undefined;
    var types: [count]type = undefined;
    for (0..banks(chip)) |bank| for (0..8) |word| {
        names[bank * 8 + word] = bank_names[bank] ++ word_names[word];
        types[bank * 8 + word] = Operand(chip, bank, word);
    };
    return @Struct(.auto, null, &names, &types, &defaults(&types));
}

const MultConf = struct {
    KEY_LENGTH: u1 = 0,
    WORK_MODE: u2 = 0,
    MEM_CLOCK_GATE_FORCE_ON: u1 = 0,
    SECURITY_MODE: u1 = 0,
    START: u1 = 0,
    VERIFICATION_RESULT: u1 = 0,
};

fn mult_conf_written(_: MultConf, new: MultConf) void {
    if (new.START == 1 and !in_reset and clock_on) start(new.WORK_MODE, new.SECURITY_MODE);
}

const MultConfRegister = struct {
    const Inner = Register(MultConf, mult_conf_written);

    pub fn read(_: @This()) MultConf {
        var value = (Inner{}).read();
        value.VERIFICATION_RESULT = @intFromBool(verification);
        return value;
    }

    pub fn write(_: @This(), new: MultConf) void {
        (Inner{}).write(new);
    }
};

const IntRawRegister = struct {
    pub fn read(_: @This()) struct { CALC_DONE_INT_RAW: u1 } {
        return .{ .CALC_DONE_INT_RAW = @intFromBool(int_raw) };
    }
};

const IntClr = struct { CALC_DONE_INT_CLR: u1 = 0 };
fn int_clr_written(_: IntClr, new: IntClr) void {
    if (new.CALC_DONE_INT_CLR == 1) int_raw = false;
}

const IntEna = struct { CALC_DONE_INT_ENA: u1 = 0 };

fn PdCtrl(comptime chip: Chip) type {
    const Fields = packed struct(u32) { ECC_MEM_FORCE_PU: u1 = 1, ECC_MEM_PD: u1 = 1, ECC_MEM_FORCE_PD: u1 = 0, padding: u29 = 0 };
    return Register(Fields, struct {
        fn f(_: Fields, new: Fields) void {
            memory_power_changed(chip, new.ECC_MEM_PD == 0 and new.ECC_MEM_FORCE_PD == 0);
        }
    }.f);
}

fn EccConf(comptime chip: Chip) type {
    const Fields = packed struct(u32) { ECC_CLK_EN: u1 = 0, ECC_RST_EN: u1 = 1, padding: u30 = 0 };
    return PcrConf(Fields, struct {
        fn f(old: Fields, new: Fields) void {
            if (old.ECC_CLK_EN != new.ECC_CLK_EN) clock_changed(new.ECC_CLK_EN == 1);
            if (old.ECC_RST_EN != new.ECC_RST_EN) reset_changed(chip, new.ECC_RST_EN == 1);
        }
    }.f);
}

/// The C6 PCR configuration registers `hal/system/esp32_c6.zig` can address, with the prefixes
/// of their clock and reset fields; only ECC_CONF is modelled.
const c6_conf_registers = .{
    .{ "UART0_CONF", "UART0" },             .{ "UART1_CONF", "UART1" },
    .{ "MSPI_CONF", "MSPI" },               .{ "I2C_CONF", "I2C" },
    .{ "I2C1_CONF", "I2C1" },               .{ "UHCI_CONF", "UHCI" },
    .{ "RMT_CONF", "RMT" },                 .{ "LEDC_CONF", "LEDC" },
    .{ "TIMERGROUP0_CONF", "TG0" },         .{ "TIMERGROUP1_CONF", "TG1" },
    .{ "SYSTIMER_CONF", "SYSTIMER" },       .{ "TWAI0_CONF", "TWAI0" },
    .{ "TWAI1_CONF", "TWAI1" },             .{ "I2S_CONF", "I2S" },
    .{ "SARADC_CONF", "SARADC" },           .{ "TSENS_CLK_CONF", "TSENS" },
    .{ "USB_DEVICE_CONF", "USB_DEVICE" },   .{ "INTMTX_CONF", "INTMTX" },
    .{ "PCNT_CONF", "PCNT" },               .{ "ETM_CONF", "ETM" },
    .{ "PWM_CONF", "PWM" },                 .{ "PARL_IO_CONF", "PARL" },
    .{ "SDIO_SLAVE_CONF", "SDIO_SLAVE" },   .{ "PVT_MONITOR_CONF", "PVT_MONITOR" },
    .{ "GDMA_CONF", "GDMA" },               .{ "SPI2_CONF", "SPI2" },
    .{ "AES_CONF", "AES" },                 .{ "SHA_CONF", "SHA" },
    .{ "RSA_CONF", "RSA" },                 .{ "DS_CONF", "DS" },
    .{ "HMAC_CONF", "HMAC" },               .{ "IOMUX_CONF", "IOMUX" },
    .{ "MEM_MONITOR_CONF", "MEM_MONITOR" }, .{ "REGDMA_CONF", "REGDMA" },
    .{ "RETENTION_CONF", "RETENTION" },     .{ "TRACE_CONF", "TRACE" },
    .{ "ASSIST_CONF", "ASSIST" },           .{ "CACHE_CONF", "CACHE" },
};

fn OtherConf(comptime prefix: [:0]const u8, comptime reset_name: [:0]const u8) type {
    const Fields = @Struct(.@"packed", u32, &.{ prefix ++ "_CLK_EN", reset_name, "padding" }, &.{ u1, u1, u30 }, &.{
        .{ .default_value_ptr = &@as(u1, 0) },
        .{ .default_value_ptr = &@as(u1, 0) },
        .{ .default_value_ptr = &@as(u30, 0) },
    });
    return PcrConf(Fields, ignore(Fields));
}

const EcdsaConf = packed struct(u32) { ECDSA_RST_EN: u1 = 1, padding: u31 = 0 };

fn Pcr(comptime chip: Chip) type {
    if (chip == .h2) return struct {
        ECC_CONF: EccConf(.h2) = .{},
        ECC_PD_CTRL: PdCtrl(.h2) = .{},
        ECDSA_CONF: Register(EcdsaConf, ignore(EcdsaConf)) = .{},
    };
    const count = c6_conf_registers.len + 3;
    var names: [count][:0]const u8 = undefined;
    var types: [count]type = undefined;
    for (c6_conf_registers, 0..) |entry, i| {
        names[i] = entry[0];
        types[i] = OtherConf(entry[1], entry[1] ++ "_RST_EN");
    }
    names[count - 3] = "MODEM_APB_CONF";
    types[count - 3] = OtherConf("MODEM_APB", "MODEM_RST_EN");
    names[count - 2] = "ECC_CONF";
    types[count - 2] = EccConf(.c6);
    names[count - 1] = "ECC_PD_CTRL";
    types[count - 1] = PdCtrl(.c6);
    return @Struct(.auto, null, &names, &types, &defaults(&types));
}

/// Each field of a register block defaults to its zero-size register value.
fn defaults(comptime types: []const type) [types.len]std.lang.Type.Struct.FieldAttributes {
    var attrs: [types.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (&attrs, types) |*attr, T| attr.* = .{ .default_value_ptr = &T{} };
    return attrs;
}

pub fn peripherals(comptime chip: Chip) type {
    return struct {
        pub const ECC = .{
            .MULT_INT_ENA = Register(IntEna, ignore(IntEna)){},
            .MULT_INT_CLR = Register(IntClr, int_clr_written){},
            .MULT_INT_RAW = IntRawRegister{},
            .MULT_CONF = MultConfRegister{},
        };
        pub const ECC_CPU: Operands(chip) = .{};
        pub const PCR: Pcr(chip) = .{};
    };
}
