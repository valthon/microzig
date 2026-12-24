//! Host-only microzig stand-in. Uses the actual generated C6 register types
//! and PMU plans, with a recording bus for CPU clock transactions.
const std = @import("std");
pub const chip = @import("chip");
pub const mmio = @This();
const c6 = @import("hal");
const pmu = c6.pmu;
const reference = pmu.idf_reference;

fn check_word(r: pmu.Row, name: []const u8, mask: u32, value: u32) !void {
    errdefer std.debug.print("PMU row {s}: HAL=0x{x:0>8} oracle=0x{x:0>8} fixture=0x{x:0>8}\n", .{ name, r.value, r.idf, value });
    try std.testing.expectEqualStrings(name, r.name);
    try std.testing.expectEqual(mask, r.mask);
    try std.testing.expectEqual(value, r.value);
    try std.testing.expectEqual(value, r.idf);
}

test "actual C6 plans match nine independent literal IDF v5.5.1 profiles" {
    inline for (reference.vectors) |v| {
        const cal = pmu.Calibration.from_fuses(.{ .version = v.fuses.version, .hp = v.fuses.hp, .lp = v.fuses.lp, .deep_dbg = v.fuses.deep_dbg, .deep_lp = v.fuses.deep_lp });
        try std.testing.expectEqual(v.bias.hp, cal.hp);
        try std.testing.expectEqual(v.bias.lp, cal.lp);
        try std.testing.expectEqual(v.bias.deep_dbg, cal.deep_dbg);
        try std.testing.expectEqual(v.bias.deep_lp, cal.deep_lp);
        const init = pmu.init_plan(cal);
        // IDF's LL packs all init table rows, including repeated writes.
        // The plan preserves untouched bits; compare each IDF word under its
        // actual HAL mask for every eFuse profile, not just the bias fields.
        inline for (v.init_words, 0..) |word, i| {
            const row = init.rows[i];
            try check_word(row, word.name, row.mask, word.value & row.mask);
        }
        const plan = try pmu.sleep_plan_for_clock(cal, .{ .slow = v.slow, .fast = v.fast }, v.deep, false, .{ .power_down_xtal = v.xtal_off });
        errdefer std.debug.print("fixture: {s}\n", .{v.name});
        try std.testing.expectEqual(v.words.len, plan.len);
        inline for (v.words, 0..) |word, i| try check_word(plan.rows[i], word.name, word.mask, word.value);
    }
}

test "the oracle detects the original fast/slow XTAL error and power/bias mutations" {
    const v = reference.vectors[1]; // default_deep, XTAL off
    const cal = pmu.Calibration.from_fuses(.{ .version = 0, .hp = 0, .lp = 0, .deep_dbg = 0, .deep_lp = 0 });
    const plan = try pmu.sleep_plan_for_clock(cal, .{ .slow = v.slow, .fast = v.fast }, true, false, .{});
    var checked: usize = 0;
    for (plan.rows[0..plan.len]) |r| {
        if (std.mem.eql(u8, r.name, "POWER_CK_WAIT_CNTL")) {
            // Previous implementation used slow cycles (37) for XTAL-off.
            const wrong = (r.value & 0xffff0000) | 37;
            try std.testing.expect(wrong != r.idf);
            try std.testing.expectEqual(@as(u32, 5000), r.idf & 0xffff);
            checked += 1;
        }
        if (std.mem.eql(u8, r.name, "HP_SLEEP_DIG_POWER") or std.mem.eql(u8, r.name, "LP_SLEEP_LP_REGULATOR0")) {
            const wrong = r.value ^ 0x08000000;
            try std.testing.expect(wrong != r.idf);
            checked += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), checked);
}

test "XTAL-off rejects XTAL LP_FAST; wake sources retain LP domains" {
    const cal = pmu.Calibration.from_fuses(.{ .version = 0, .hp = 0, .lp = 0, .deep_dbg = 0, .deep_lp = 0 });
    const clocks = .{ .slow = 3495253, .fast = 26214 };
    try std.testing.expectError(error.UnsupportedClock, pmu.sleep_plan_for_clock(cal, .{ .slow = clocks.slow, .fast = clocks.fast }, true, true, .{}));
    try std.testing.expectError(error.UnsupportedClock, pmu.sleep_plan_for_clock(cal, .{ .slow = clocks.slow, .fast = clocks.fast }, false, true, .{ .power_down_xtal = true }));
    _ = try pmu.sleep_plan_for_clock(cal, .{ .slow = clocks.slow, .fast = clocks.fast }, false, true, .{});
    inline for (.{ @as(u2, 0), @as(u2, 1), @as(u2, 2) }) |slow| {
        const plan = try pmu.sleep_plan_for_clock(cal, .{ .slow = clocks.slow, .fast = clocks.fast }, true, false, .{ .lp_core = true, .slow_source = slow });
        for (plan.rows[0..plan.len]) |row| {
            try std.testing.expectEqual(row.idf, row.value);
            if (std.mem.eql(u8, row.name, "LP_SLEEP_LP_DIG_POWER")) try std.testing.expectEqual(@as(u32, 0x40000000), row.value);
            if (std.mem.eql(u8, row.name, "LP_SLEEP_LP_CK_POWER")) {
                try std.testing.expect(row.value & 0x40000000 != 0);
                try std.testing.expectEqual(slow == 1, row.value & 0x10000000 != 0);
                try std.testing.expectEqual(slow == 2, row.value & 0x20000000 != 0);
            }
        }
    }
}

pub const interrupt = struct {
    pub fn enter_critical_section() @This() {
        return .{};
    }

    pub fn leave(_: @This()) void {}

    pub fn globally_enabled() bool {
        return false;
    }
};

pub const hal = struct {
    pub const rom = struct {
        pub fn Cache_Suspend_ICache() u32 {
            return 0;
        }

        pub fn Cache_Resume_ICache(_: u32) void {}

        pub const functions = @This();

        pub fn ets_update_cpu_frequency(mhz: u32) void {
            rom_mhz = mhz;
        }

        pub fn ets_get_cpu_frequency() u32 {
            return rom_mhz;
        }

        pub fn ets_delay_us(us: u32) void {
            if (us == 10 and p.I2C_ANA_MST.ANA_CONF0.read().BBPLL_STOP_FORCE_LOW != 0)
                pll_settles[p.PCR.SYSCLK_CONF.read().SOC_CLK_SEL] += 1;
        }
    };
    pub const clocks = struct {
        pub const Error = error{InvalidCpuClockFrequency};
    };
};

test "C6 clock config rejects fractional MHz" {
    const Config = @import("hal").clocks.Config;
    try std.testing.expectError(error.InvalidCpuClockFrequency, Config.init(1_250_000));
    try std.testing.expectError(error.InvalidCpuClockFrequency, Config.init(2_500_000));
    for ([_]u10{ 0, 5, 16, 32, 256 }) |div|
        try std.testing.expectError(error.InvalidCpuClockFrequency, Config.init_from_cpu_clock_source(.{ .xtal_clk = div }));
    try std.testing.expectEqual(@as(u32, 5_000_000), (try Config.init_from_cpu_clock_source(.{ .xtal_clk = 8 })).cpu_clk_freq);
}

const p = chip.peripherals;
const ClockSnapshot = @import("hal").ClockSnapshot;
const Word = struct { address: usize, value: u32 };
var words: [32]Word = undefined;
var words_len: usize = 0;
var clock_writes: [16]ClockSnapshot = undefined;
var clock_writes_len: usize = 0;
var rom_mhz: u32 = 0;
var pll_settles: [4]usize = @splat(0);
var pll_bus_clock: ?ClockSnapshot = null;

pub fn Mmio(comptime Packed: type) type {
    return packed struct(u32) {
        const Self = @This();
        pub const underlying_type = Packed;
        raw: u32,

        pub fn read(self: *volatile Self) Packed {
            for (words[0..words_len]) |word| {
                if (word.address == @intFromPtr(self)) return @bitCast(word.value);
            }
            return @bitCast(@as(u32, 0));
        }

        pub fn write_raw(self: *volatile Self, value: u32) void {
            const address = @intFromPtr(self);
            for (words[0..words_len]) |*word| {
                if (word.address == address) {
                    word.value = value;
                    break;
                }
            } else {
                words[words_len] = .{ .address = address, .value = value };
                words_len += 1;
            }
            if (address == @intFromPtr(&p.I2C_ANA_MST.I2C1_CTRL)) {
                const cmd = p.I2C_ANA_MST.I2C1_CTRL.read();
                if (cmd.SLAVE_ID == 0x66 and pll_bus_clock == null)
                    pll_bus_clock = ClockSnapshot.capture();
                if (cmd.SLAVE_ID == 0x61 and cmd.REGISTER == 3 and cmd.WRITE == 0) {
                    var done = cmd;
                    done.DATA = 9;
                    for (words[0..words_len]) |*word| {
                        if (word.address == address) word.value = @bitCast(done);
                    }
                }
            }
            if (address == @intFromPtr(&p.PCR.CPU_FREQ_CONF) or
                address == @intFromPtr(&p.PCR.AHB_FREQ_CONF) or
                address == @intFromPtr(&p.PCR.SYSCLK_CONF))
            {
                clock_writes[clock_writes_len] = ClockSnapshot.capture();
                clock_writes_len += 1;
            }
        }

        pub fn write(self: *volatile Self, value: Packed) void {
            self.write_raw(@bitCast(value));
        }

        pub fn modify(self: *volatile Self, fields: anytype) void {
            var value = self.read();
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name|
                @field(value, name) = @field(fields, name);
            self.write(value);
        }
    };
}

fn seed_clock(source: u2, cpu_div: u8, ahb_div: u8) ClockSnapshot {
    words_len = 0;
    clock_writes_len = 0;
    rom_mhz = 0;
    pll_settles = @splat(0);
    pll_bus_clock = null;
    @import("hal").clocks.pll_uncalibrated = false;
    p.PCR.SYSCLK_CONF.write(.{ .SOC_CLK_SEL = source });
    p.PCR.CPU_FREQ_CONF.write(.{ .CPU_LS_DIV_NUM = cpu_div, .CPU_HS_DIV_NUM = 1 });
    p.PCR.AHB_FREQ_CONF.write(.{ .AHB_LS_DIV_NUM = ahb_div, .AHB_HS_DIV_NUM = 3 });
    // Offset the caller's rate so recomputing it from the dividers fails.
    const nominal_mhz = if (source == 0) 40 / (@as(u32, cpu_div) + 1) else 80;
    rom_mhz = nominal_mhz + 1;
    clock_writes_len = 0;
    return ClockSnapshot.capture();
}

fn expect_clock_ratios() !void {
    for (clock_writes[0..clock_writes_len]) |clock| {
        if (clock.sys.SOC_CLK_SEL == 0) {
            const cpu_div = @as(u32, clock.cpu.CPU_LS_DIV_NUM) + 1;
            const ahb_div = @as(u32, clock.ahb.AHB_LS_DIV_NUM) + 1;
            try std.testing.expectEqual(@as(u32, 0), ahb_div % cpu_div);
        } else {
            const ahb_mhz = 160 / (@as(u32, clock.ahb.AHB_HS_DIV_NUM) + 1);
            const cpu_mhz = if (clock.cpu.CPU_HS_120M_FORCE != 0)
                120
            else
                160 / (@as(u32, clock.cpu.CPU_HS_DIV_NUM) + 1);
            try std.testing.expectEqual(@as(u32, 0), cpu_mhz % ahb_mhz);
        }
    }
}

test "C6 sleep entry and restore preserve the CPU to AHB ratio on divided XTAL" {
    for ([_]u8{ 1, 7 }) |ahb_div| {
        const saved = seed_clock(0, 1, ahb_div);
        saved.to_xtal();
        try std.testing.expectEqual(@as(u32, 40), rom_mhz);
        try saved.restore();
        try expect_clock_ratios();
        try std.testing.expectEqualDeep(saved, ClockSnapshot.capture());
        try std.testing.expectEqual(@as(u32, 21), rom_mhz);
    }
}

test "C6 sleep keeps dormant PLL dividers off XTAL" {
    const saved = seed_clock(1, 1, 0);
    p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
    saved.to_xtal();
    try std.testing.expectEqual(@as(u32, 40), rom_mhz);
    try saved.restore();
    try expect_clock_ratios();
    try std.testing.expectEqualDeep(saved, ClockSnapshot.capture());
    try std.testing.expectEqual(@as(u32, 81), rom_mhz);
}

test "C6 sleep keeps undivided XTAL if PLL recalibration fails" {
    const saved = seed_clock(1, 1, 0);
    saved.to_xtal();
    try request_light_sleep();
    try std.testing.expectError(error.Timeout, saved.restore());
    try expect_clock_ratios();
    const current = ClockSnapshot.capture();
    try std.testing.expectEqual(@as(u2, 0), current.sys.SOC_CLK_SEL);
    try std.testing.expectEqual(@as(u8, 0), current.cpu.CPU_LS_DIV_NUM);
    try std.testing.expectEqual(@as(u8, 0), current.ahb.AHB_LS_DIV_NUM);
    try std.testing.expectEqual(@as(u32, 40), rom_mhz);
    try std.testing.expect(@import("hal").clocks.pll_uncalibrated);
}

test "C6 apply recalibrates after a failed PLL restore" {
    const Config = @import("hal").clocks.Config;
    for ([_]u32{ 80, 120, 160 }) |mhz| {
        const saved = seed_clock(1, 1, 0);
        saved.to_xtal();
        try request_light_sleep();
        try std.testing.expectError(error.Timeout, saved.restore());
        pll_settles = @splat(0);
        p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
        (try Config.init(mhz * 1_000_000)).apply();

        try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, pll_settles);
        try std.testing.expectEqual(@as(u2, 1), p.PCR.SYSCLK_CONF.read().SOC_CLK_SEL);
        try std.testing.expectEqual(mhz, rom_mhz);
        try expect_clock_ratios();

        // Divider-only transitions on the running PLL skip calibration.
        Config.default.apply();
        try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, pll_settles);
    }
}

test "C6 apply reuses the running PLL after an XTAL config" {
    // No power-down occurred, so selection must reuse the boot calibration.
    const Config = @import("hal").clocks.Config;
    _ = seed_clock(1, 1, 0);
    (try Config.init(40_000_000)).apply();
    pll_settles = @splat(0);
    p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 0 });
    (try Config.init(160_000_000)).apply();
    try std.testing.expectEqual([4]usize{ 0, 0, 0, 0 }, pll_settles);
    try std.testing.expectEqual(@as(u2, 1), p.PCR.SYSCLK_CONF.read().SOC_CLK_SEL);
    try std.testing.expectEqual(@as(u32, 160), rom_mhz);
}

fn request_light_sleep() !void {
    p.PMU.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 1 });
    p.EFUSE.STATUS.modify(.{ .STATE = 1 });
    try std.testing.expectEqual(.woke, c6.request_sleep(false, {}));
}

fn expect_pll_bus_on_xtal40() !void {
    const at_calibration = pll_bus_clock orelse return error.NoCalibration;
    try std.testing.expectEqual(@as(u2, 0), at_calibration.sys.SOC_CLK_SEL);
    try std.testing.expectEqual(@as(u8, 0), at_calibration.cpu.CPU_LS_DIV_NUM);
    try std.testing.expectEqual(@as(u8, 0), at_calibration.ahb.AHB_LS_DIV_NUM);
    try std.testing.expectEqual(@as(u32, 40), at_calibration.rom_cpu_ticks_per_us);
}

test "C6 XTAL light sleep recalibrates the PLL USB needs on restore" {
    for ([_]u8{ 0, 7 }) |div| {
        const saved = seed_clock(0, div, div);
        saved.to_xtal();
        try request_light_sleep();
        p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
        try saved.restore();
        try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, pll_settles);
        try expect_pll_bus_on_xtal40();
        try std.testing.expect(!c6.clocks.pll_uncalibrated);
        try std.testing.expectEqualDeep(saved, ClockSnapshot.capture());
        try expect_clock_ratios();

        c6.clocks.Config.default.apply();
        try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, pll_settles);
    }
}

test "C6 XTAL light sleep returns the caller's clock if PLL calibration fails" {
    const saved = seed_clock(0, 7, 7);
    saved.to_xtal();
    try request_light_sleep();
    try std.testing.expectError(error.Timeout, saved.restore());
    try std.testing.expectEqualDeep(saved, ClockSnapshot.capture());
    try std.testing.expect(c6.clocks.pll_uncalibrated);
    try expect_clock_ratios();
}

test "C6 apply from XTAL/8 reaches XTAL40 before its first PLL bus transaction" {
    _ = seed_clock(0, 7, 7);
    c6.clocks.pll_uncalibrated = true;
    p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
    c6.clocks.Config.default.apply();
    const at_calibration = pll_bus_clock orelse return error.NoCalibration;
    try std.testing.expectEqual(@as(u2, 0), at_calibration.sys.SOC_CLK_SEL);
    try std.testing.expectEqual(@as(u8, 0), at_calibration.cpu.CPU_LS_DIV_NUM);
    try std.testing.expectEqual(@as(u8, 0), at_calibration.ahb.AHB_LS_DIV_NUM);
    try std.testing.expectEqual(@as(u32, 40), at_calibration.rom_cpu_ticks_per_us);
    try expect_clock_ratios();
    try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, pll_settles);
}

test "C6 abort before PMU request restores PLL without calibration" {
    const saved = seed_clock(1, 1, 0);
    saved.to_xtal();
    try saved.restore();
    try std.testing.expectEqual(@as(?ClockSnapshot, null), pll_bus_clock);
    try std.testing.expectEqualDeep(saved, ClockSnapshot.capture());
}

test "C6 software o-code on XTAL recalibrates the PLL it powered down" {
    const saved = seed_clock(0, 7, 7);
    p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
    try c6.ocode_init(3_495_253);
    try std.testing.expect(!c6.clocks.pll_uncalibrated);
    try expect_pll_bus_on_xtal40();
    try std.testing.expectEqualDeep(saved, ClockSnapshot.capture());
}

test "C6 PLL light sleep invalidates then calibrates once on restore" {
    const saved = seed_clock(1, 1, 0);
    saved.to_xtal();
    try request_light_sleep();
    const pending_on_wake = c6.clocks.pll_uncalibrated;
    p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
    try saved.restore();
    try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, pll_settles);
    try std.testing.expect(pending_on_wake);
    try std.testing.expect(!c6.clocks.pll_uncalibrated);
    try std.testing.expectEqualDeep(saved, ClockSnapshot.capture());
}
