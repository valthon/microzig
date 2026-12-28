//! The microzig module of `adc_init_test.zig`: an ADC1 whose offset is known, an analog bus, and
//! the time that passes while interrupts are masked. Only delays take time.
const std = @import("std");
pub const drivers = @import("drivers");
pub const config = .{ .chip_name = @import("options").chip_name };

/// The offset code from which each attenuation reads zero on internal ground.
pub const ground_codes = [4]u12{ 1601, 1702, 1803, 1904 };
pub const pad_value: u12 = 1234;

/// Called whenever interrupts are enabled again.
pub var on_unmask: ?*const fn () void = null;
/// The conversion that never ends, counted from here.
pub var stuck_after: ?usize = null;
pub var ground = false;
pub var conversions: usize = 0;
pub var longest_mask_us: u64 = 0;
pub var most_conversions_per_mask: usize = 0;

var now_us: u64 = 0;
var masked_at: ?u64 = null;
var masked_conversions: usize = 0;
/// The LP companion was checked since interrupts were masked.
var companion_checked = false;
var offset: u12 = 0;
var done = false;
var result: u12 = 0;

pub fn reset() void {
    std.debug.assert(masked_at == null);
    on_unmask = null;
    stuck_after = null;
    conversions = 0;
    longest_mask_us = 0;
    most_conversions_per_mask = 0;
}

pub const interrupt = struct {
    pub fn enter_critical_section() Section {
        if (masked_at != null) return .{ .outermost = false };
        masked_at = now_us;
        masked_conversions = 0;
        companion_checked = false;
        return .{ .outermost = true };
    }

    const Section = struct {
        outermost: bool,

        pub fn leave(self: Section) void {
            if (!self.outermost) return;
            longest_mask_us = @max(longest_mask_us, now_us - masked_at.?);
            most_conversions_per_mask = @max(most_conversions_per_mask, masked_conversions);
            masked_at = null;
            if (on_unmask) |callback| callback();
        }
    };
};

export fn ets_delay_us(us: u32) callconv(.c) void {
    now_us += us;
}

pub const adc_test = struct {
    /// A build with an LP companion, which only the C6 has.
    pub const lp_companion = struct {
        pub const enabled = std.mem.eql(u8, config.chip_name, "ESP32-C6");

        pub fn require_access(_: u5) void {
            std.debug.assert(masked_at != null);
            companion_checked = true;
        }
    };

    pub const time = struct {
        pub fn get_time_since_boot() drivers.time.Absolute {
            now_us += 1;
            return .from_us(now_us);
        }
    };

    pub const analog = struct {
        pub const Error = error{ Timeout, VerificationFailed };

        pub fn enable() void {
            std.debug.assert(masked_at != null);
        }

        pub fn write_mask(reg: u8, comptime msb: u3, comptime lsb: u3, value: u8) Error!void {
            const cs = interrupt.enter_critical_section();
            defer cs.leave();
            const is_h2 = comptime std.mem.eql(u8, config.chip_name, "ESP32-H2");
            if (reg == 0) offset = offset & 0xf00 | value;
            if (reg == 1) offset = offset & 0x0ff | @as(u12, @intCast(value)) << 8;
            if (if (is_h2) reg == 8 and msb == 1 and lsb == 1 else reg == 7 and msb == 5 and lsb == 5) ground = value == 1;
        }
    };
};

fn convert(channel: u4, atten: u2) void {
    std.debug.assert(masked_at != null);
    if (adc_test.lp_companion.enabled and channel != 15) std.debug.assert(companion_checked);
    conversions += 1;
    masked_conversions += 1;
    if (stuck_after) |count| if (conversions > count) return;
    done = true;
    result = if (channel == 15 and ground) ground_codes[atten] -| offset else pad_value;
}

fn Register(comptime Fields: type, comptime on_write: fn (old: Fields, new: Fields) void) type {
    return struct {
        value: Fields = .{},

        pub fn read(self: *@This()) Fields {
            return self.value;
        }
        pub fn write(self: *@This(), value: Fields) void {
            const old = self.value;
            self.value = value;
            on_write(old, value);
        }
        pub fn write_raw(self: *@This(), value: u32) void {
            self.write(@bitCast(value));
        }
        pub fn modify(self: *@This(), fields: anytype) void {
            var value = self.value;
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| @field(value, name) = @field(fields, name);
            self.write(value);
        }
    };
}

fn Plain(comptime Fields: type) type {
    return Register(Fields, struct {
        fn ignore(_: Fields, _: Fields) void {}
    }.ignore);
}

const Sample = packed struct(u32) {
    SARADC_ONETIME_START: u1 = 0,
    SARADC1_ONETIME_SAMPLE: u1 = 0,
    SARADC2_ONETIME_SAMPLE: u1 = 0,
    SARADC_ONETIME_CHANNEL: u4 = 0,
    SARADC_ONETIME_ATTEN: u2 = 0,
    padding: u23 = 0,

    fn start(old: Sample, new: Sample) void {
        if (old.SARADC_ONETIME_START == 0 and new.SARADC_ONETIME_START == 1 and new.SARADC1_ONETIME_SAMPLE == 1)
            convert(new.SARADC_ONETIME_CHANNEL, new.SARADC_ONETIME_ATTEN);
    }
};

const Clear = packed struct(u32) {
    APB_SARADC1_DONE_INT_CLR: u1 = 0,
    padding: u31 = 0,

    fn clear(_: Clear, new: Clear) void {
        if (new.APB_SARADC1_DONE_INT_CLR == 1) done = false;
    }
};

var pcr: struct {
    SARADC_CONF: Plain(packed struct(u32) { SARADC_RST_EN: u1 = 0, SARADC_REG_CLK_EN: u1 = 0, SARADC_REG_RST_EN: u1 = 0, padding: u29 = 0 }) = .{},
    SARADC_CLKM_CONF: Plain(struct { SARADC_CLKM_EN: u1 = 0, SARADC_CLKM_SEL: u2 = 0, SARADC_CLKM_DIV_NUM: u8 = 0, SARADC_CLKM_DIV_A: u6 = 0, SARADC_CLKM_DIV_B: u6 = 0 }) = .{},
    SAR_CLK_DIV: Plain(struct { SAR1_CLK_DIV_NUM: u8 = 0 }) = .{},
} = .{};
var modem: struct {
    CLK_CONF_POWER_ST: Plain(packed struct(u32) { CLK_FE_ST_MAP: u4 = 0, padding: u28 = 0 }) = .{},
    CLK_CONF1: Plain(packed struct(u32) { CLK_FE_APB_EN: u1 = 0, CLK_FE_80M_EN: u1 = 0, padding: u30 = 0 }) = .{},
} = .{};
var adc: struct {
    CTRL: Plain(struct { SARADC_SAR_CLK_GATED: u1 = 0, SARADC_SAR_CLK_DIV: u8 = 0, SARADC_XPD_SAR_FORCE: u2 = 0, SARADC2_PWDET_DRV: u1 = 0, SARADC_START_FORCE: u1 = 0, SARADC_START: u1 = 0 }) = .{},
    CTRL2: Plain(struct { SARADC_TIMER_EN: u1 = 0, SARADC_MEAS_NUM_LIMIT: u1 = 0, SARADC_SAR1_INV: u1 = 0 }) = .{},
    FSM_WAIT: Plain(struct { SARADC_RSTB_WAIT: u8 = 0, SARADC_XPD_WAIT: u8 = 0, SARADC_STANDBY_WAIT: u8 = 0 }) = .{},
    FILTER_CTRL0: Plain(struct { APB_SARADC_FILTER_CHANNEL0: u4 = 0, APB_SARADC_FILTER_CHANNEL1: u4 = 0 }) = .{},
    ONETIME_SAMPLE: Register(Sample, Sample.start) = .{},
    INT_CLR: Register(Clear, Clear.clear) = .{},
    INT_RAW: struct {
        pub fn read(_: @This()) struct { APB_SARADC1_DONE_INT_RAW: u1 } {
            return .{ .APB_SARADC1_DONE_INT_RAW = @intFromBool(done) };
        }
    } = .{},
    SAR1DATA_STATUS: struct {
        pub fn read(_: @This()) struct { APB_SARADC1_DATA: u17 } {
            return .{ .APB_SARADC1_DATA = result };
        }
    } = .{},
} = .{};

/// An unprogrammed eFuse, for which the driver calibrates itself.
fn Fuse(comptime Fields: type) type {
    return struct {
        pub fn read(_: @This()) Fields {
            return std.mem.zeroes(Fields);
        }
    };
}
const Word = packed struct(u32) { value: u32 };

pub const chip = struct {
    pub const peripherals = struct {
        pub const PCR = &pcr;
        pub const APB_SARADC = &adc;
        pub const MODEM_SYSCON = &modem;
        pub const PMU = struct {
            pub const CLK_STATE0 = Fuse(struct { ICG_MODEM_CODE_STATE: u2 }){};
        };
        pub const EFUSE = struct {
            pub const RD_MAC_SPI_SYS_0 = Fuse(Word){};
            pub const RD_MAC_SPI_SYS_1 = Fuse(Word){};
            pub const RD_MAC_SPI_SYS_2 = Fuse(Word){};
            pub const RD_MAC_SPI_SYS_3 = Fuse(Word){};
            pub const RD_MAC_SPI_SYS_4 = Fuse(Word){};
            pub const RD_MAC_SPI_SYS_5 = Fuse(Word){};
            pub const RD_SYS_PART1_DATA0 = Fuse(Word){};
            pub const RD_SYS_PART1_DATA1 = Fuse(Word){};
            pub const RD_SYS_PART1_DATA2 = Fuse(Word){};
            pub const RD_SYS_PART1_DATA3 = Fuse(Word){};
            pub const RD_SYS_PART1_DATA4 = Fuse(packed struct(u32) { SYS_DATA_PART1_4: u32 }){};
            pub const RD_SYS_PART1_DATA5 = Fuse(packed struct(u32) { SYS_DATA_PART1_5: u32 }){};
            pub const RD_SYS_PART1_DATA6 = Fuse(packed struct(u32) { SYS_DATA_PART1_6: u32 }){};
            pub const RD_SYS_PART1_DATA7 = Fuse(packed struct(u32) { SYS_DATA_PART1_7: u32 }){};
        };
    };
};
