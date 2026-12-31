//! Host-only microzig stand-in. Uses the actual generated C6 register types
//! and PMU plans, with a recording bus for CPU clock transactions.
const std = @import("std");
pub const chip = @import("chip");
pub const config = .{ .chip_name = "ESP32-C6" };
pub const drivers = @import("drivers");
pub const cpu = struct {
    pub const TrapFrame = opaque {};
    pub const Interrupt = enum { interrupt31 };
    pub const interrupt = struct {
        pub fn map(_: enum { pmu }, _: Interrupt) void {}
        pub fn enable(_: Interrupt) void {}
    };
};
const profile = @import("sleep-test-options");
pub const lp_deep_companion = profile.companion;
pub const lp_companion_bench_watchdog = profile.bench;
pub var test_companion_debug_resume: u8 = 0;
pub var test_companion_periods: c6.Periods = .{ .slow = 3_495_253, .fast = 26_214 };

pub var test_companion_memory: c6.CompanionMemory = undefined;
pub var test_companion_ram: [0x3fe0 / 4]u32 = undefined;
const descriptor: c6.companion.Descriptor = .{ .ext1 = 1 };
const companion_image = image: {
    var image: [0x98]u8 = @splat(0);
    image[0x84..0x94].* = descriptor.encode();
    std.mem.writeInt(u32, image[0x94..0x98], 0x5000_0098, .little);
    break :image image;
};

pub const options = .{
    .interrupts = .{},
    .hal = .{
        .lp_companion_descriptor = @as(?c6.companion.Descriptor, descriptor),
        .lp_companion_image = &companion_image,
        .recover_usb_at_startup = false,
        .rtos = .{ .enable = false },
        .radio = .{ .radios = struct {
            pub fn coexistence(_: @This()) bool {
                return false;
            }
        }{} },
    },
};

pub const usb_sleep_trace = struct {
    pub var active = false;
    var holds: usize = 0;
    var reset_waits: usize = 0;
    var dirty_wait: bool = false;

    pub fn read_conf0() @TypeOf(p.USB_DEVICE.CONF0.read()) {
        return p.USB_DEVICE.CONF0.read();
    }

    fn record_wait() void {
        dirty_wait = dirty_wait or (request_usb == null and pads_at_ocode != 0) or
            p.LP_WDT.CONFIG0.read().WDT_EN != 0 or
            p.LP_AON.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_STATUS != 0 or
            p.PMU.SLP_WAKEUP_CNTL2.read().WAKEUP_ENA != 0 or
            p.PMU.SLP_WAKEUP_CNTL1.read().SLP_REJECT_EN != 0 or
            p.PMU.INT_RAW.read().SOC_SLEEP_REJECT_INT_RAW != 0 or
            p.PMU.INT_RAW.read().SOC_WAKEUP_INT_RAW != 0 or
            p.LP_TIMER.INT_RAW.read().SOC_WAKEUP_INT_RAW != 0;
    }

    pub fn detach_hold() void {
        holds += 1;
        record_wait();
        const after = rtc_tick +% 1500;
        if (armed_target) |target| {
            if (target >= rtc_tick and target <= after)
                p.LP_TIMER.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 1 });
        }
        rtc_tick = after;
        record_wait();
    }

    pub fn reset_wait() void {
        reset_waits += 1;
        record_wait();
    }
};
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
    if (comptime profile.companion) return error.SkipZigTest;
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
    if (comptime profile.companion) return error.SkipZigTest;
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
    if (comptime profile.companion) return error.SkipZigTest;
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
    pub const cache = struct {
        pub fn init() void {}
    };
    pub const time = struct {
        pub fn init() void {}
    };
    pub const wdt = struct {};
    pub const rtos = struct {};
    pub const usb_serial_jtag = struct {
        pub fn init_interrupt() void {}
    };
    pub const systimer = struct {
        pub fn unit(_: u1) @This() {
            return .{};
        }

        pub fn try_read(_: @This()) error{Timeout}!u64 {
            systimer_ticks += 1;
            return systimer_ticks;
        }

        pub fn ticks_per_us() u32 {
            return 1;
        }
    };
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
        pub const Config = struct {
            pub fn apply(_: Config) void {}
        };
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
var words: [256]Word = undefined;
var words_len: usize = 0;
var clock_writes: [16]ClockSnapshot = undefined;
var clock_writes_len: usize = 0;
var rom_mhz: u32 = 0;
var pll_settles: [4]usize = @splat(0);
var pll_bus_clock: ?ClockSnapshot = null;

var request_usb: ?struct { pads: @TypeOf(p.USB_DEVICE.CONF0.read()), previous: usize, previous_write: bool } = null;
var last_access: usize = 0;
var last_access_write = false;
var conf0_reads: usize = 0;
var rtc_tick: u32 = 0;
var systimer_ticks: u64 = 0;
var rtc_stalled = false;
var ocode_stuck = false;
var stall_after_alarm_program = false;
var armed_target: ?u48 = null;
var injected_ext1: u8 = 0;
var inject_consumer_latches = false;
var public_sleep_terminal = false;
var terminal_wake = false;
var usb_writes: usize = 0;
var pads_at_ocode: ?u1 = null;

fn store(address: usize, value: u32) void {
    for (words[0..words_len]) |*word| {
        if (word.address == address) {
            word.value = value;
            return;
        }
    }
    words[words_len] = .{ .address = address, .value = value };
    words_len += 1;
}

fn peek(address: usize) @TypeOf(p.USB_DEVICE.CONF0.read()) {
    for (words[0..words_len]) |word| {
        if (word.address == address) return @bitCast(word.value);
    }
    return @bitCast(@as(u32, 0));
}

pub fn Mmio(comptime Packed: type) type {
    return packed struct(u32) {
        const Self = @This();
        pub const underlying_type = Packed;
        raw: u32,

        pub fn read(self: *volatile Self) Packed {
            last_access = @intFromPtr(self);
            last_access_write = false;
            if (last_access == @intFromPtr(&p.USB_DEVICE.CONF0)) conf0_reads += 1;
            for (words[0..words_len]) |word| {
                if (word.address == @intFromPtr(self)) return @bitCast(word.value);
            }
            return @bitCast(@as(u32, 0));
        }

        pub fn write_raw(self: *volatile Self, value: u32) void {
            const address = @intFromPtr(self);
            if (address == @intFromPtr(&p.USB_DEVICE.CONF0)) usb_writes += 1;
            if (address == @intFromPtr(&p.PMU.SLP_WAKEUP_CNTL0)) {
                const previous = last_access;
                const previous_write = last_access_write;
                request_usb = .{ .pads = peek(@intFromPtr(&p.USB_DEVICE.CONF0)), .previous = previous, .previous_write = previous_write };
                if (public_sleep_terminal) {
                    if (inject_consumer_latches) {
                        p.PMU.INT_RAW.modify(.{ .SW_INT_RAW = 1, .LP_CPU_EXC_INT_RAW = 1 });
                        p.UART0.INT_RAW.modify(.{ .WAKEUP_INT_RAW = 1 });
                        p.UART1.INT_RAW.modify(.{ .WAKEUP_INT_RAW = 1 });
                    }
                    if (injected_ext1 != 0) {
                        var ext = p.LP_AON.EXT_WAKEUP_CNTL.read();
                        ext.EXT_WAKEUP_STATUS = injected_ext1;
                        store(@intFromPtr(&p.LP_AON.EXT_WAKEUP_CNTL), @bitCast(ext));
                    }
                    p.PMU.INT_RAW.modify(.{
                        .SOC_WAKEUP_INT_RAW = @as(u1, @intFromBool(terminal_wake)),
                        .SOC_SLEEP_REJECT_INT_RAW = @as(u1, @intFromBool(!terminal_wake)),
                    });
                    if (armed_target != null) p.LP_TIMER.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 1 });
                }
            }
            if (address == @intFromPtr(&p.LP_TIMER.TAR0_HIGH)) {
                const high: @TypeOf(p.LP_TIMER.TAR0_HIGH.read()) = @bitCast(value);
                if (high.MAIN_TIMER_TAR_EN0 != 0)
                    armed_target = (@as(u48, high.MAIN_TIMER_TAR_HIGH0) << 32) | p.LP_TIMER.TAR0_LOW.read().MAIN_TIMER_TAR_LOW0;
                if (high.MAIN_TIMER_TAR_EN0 != 0 and stall_after_alarm_program) rtc_stalled = true;
            }
            if (address == @intFromPtr(&p.LP_AON.EXT_WAKEUP_CNTL)) {
                var ext: @TypeOf(p.LP_AON.EXT_WAKEUP_CNTL.read()) = @bitCast(value);
                ext.EXT_WAKEUP_STATUS = if (ext.EXT_WAKEUP_STATUS_CLR != 0) 0 else p.LP_AON.EXT_WAKEUP_CNTL.read().EXT_WAKEUP_STATUS;
                ext.EXT_WAKEUP_STATUS_CLR = 0;
                store(address, @bitCast(ext));
                last_access = address;
                last_access_write = true;
                return;
            }
            if (address == @intFromPtr(&p.PMU.SLP_WAKEUP_CNTL4)) {
                const clear: @TypeOf(p.PMU.SLP_WAKEUP_CNTL4.read()) = @bitCast(value);
                if (clear.SLP_REJECT_CAUSE_CLR != 0) p.PMU.SLP_WAKEUP_STATUS1.modify(.{ .REJECT_CAUSE = 0 });
            }
            if (address == @intFromPtr(&p.PMU.HP_INT_CLR)) {
                const clear: @TypeOf(p.PMU.HP_INT_CLR.read()) = @bitCast(value);
                if (clear.SOC_SLEEP_REJECT_INT_CLR != 0) p.PMU.INT_RAW.modify(.{ .SOC_SLEEP_REJECT_INT_RAW = 0 });
                if (clear.SOC_WAKEUP_INT_CLR != 0) p.PMU.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 0 });
            }
            if (address == @intFromPtr(&p.LP_TIMER.INT_CLR)) {
                const clear: @TypeOf(p.LP_TIMER.INT_CLR.read()) = @bitCast(value);
                if (clear.SOC_WAKEUP_INT_CLR != 0) p.LP_TIMER.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 0 });
            }
            if (address == @intFromPtr(&p.LP_TIMER.UPDATE) and public_sleep_terminal and !rtc_stalled) {
                rtc_tick +%= 1;
                p.LP_TIMER.MAIN_BUF0_LOW.write(.{ .MAIN_TIMER_BUF0_LOW = rtc_tick });
            }
            if (address == @intFromPtr(&p.PMU.IMM_HP_CK_POWER)) {
                const power: @TypeOf(p.PMU.IMM_HP_CK_POWER.read()) = @bitCast(value);
                if (power.TIE_LOW_XPD_BBPLL != 0) pads_at_ocode = peek(@intFromPtr(&p.USB_DEVICE.CONF0)).USB_PAD_ENABLE;
            }
            defer {
                last_access = address;
                last_access_write = true;
            }
            store(address, value);
            if (address == @intFromPtr(&p.I2C_ANA_MST.I2C1_CTRL)) {
                const cmd = p.I2C_ANA_MST.I2C1_CTRL.read();
                if (cmd.SLAVE_ID == 0x66 and pll_bus_clock == null)
                    pll_bus_clock = ClockSnapshot.capture();
                if (cmd.SLAVE_ID == 0x61 and cmd.REGISTER == 3 and cmd.WRITE == 0) {
                    var done = cmd;
                    done.DATA = if (ocode_stuck) 0 else 9;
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

        pub fn modify_one(self: *volatile Self, comptime name: []const u8, value: @FieldType(Packed, name)) void {
            var current = self.read();
            @field(current, name) = value;
            self.write(current);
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
    rtc_tick = 0;
    armed_target = null;
    injected_ext1 = 0;
    inject_consumer_latches = false;
    public_sleep_terminal = false;
    rtc_stalled = false;
    stall_after_alarm_program = false;
    systimer_ticks = 0;
    terminal_wake = false;
    request_usb = null;
    usb_sleep_trace.active = false;
    usb_sleep_trace.holds = 0;
    usb_sleep_trace.reset_waits = 0;
    usb_sleep_trace.dirty_wait = false;
    clock_writes_len = 0;
    rom_mhz = 0;
    pll_settles = @splat(0);
    pll_bus_clock = null;
    pads_at_ocode = null;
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
    if (comptime profile.bench) return error.SkipZigTest;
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
    if (comptime profile.bench) return error.SkipZigTest;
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

fn expect_pll_bus_on_xtal40() !void {
    const at_calibration = pll_bus_clock orelse return error.NoCalibration;
    try std.testing.expectEqual(@as(u2, 0), at_calibration.sys.SOC_CLK_SEL);
    try std.testing.expectEqual(@as(u8, 0), at_calibration.cpu.CPU_LS_DIV_NUM);
    try std.testing.expectEqual(@as(u8, 0), at_calibration.ahb.AHB_LS_DIV_NUM);
    try std.testing.expectEqual(@as(u32, 40), at_calibration.rom_cpu_ticks_per_us);
}

fn request_light_sleep() !void {
    p.PMU.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 1 });
    p.EFUSE.STATUS.modify(.{ .STATE = 1 });
    try std.testing.expectEqual(.woke, c6.request_sleep(false, {}, null));
}

test "C6 XTAL light sleep recalibrates the PLL USB needs on restore" {
    if (comptime profile.bench) return error.SkipZigTest;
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
    if (comptime profile.bench) return error.SkipZigTest;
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
    if (comptime profile.companion) return error.SkipZigTest;
    const saved = seed_clock(0, 7, 7);
    p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
    try c6.ocode_with_usb_off(3_495_253, null);
    try std.testing.expect(!c6.clocks.pll_uncalibrated);
    try expect_pll_bus_on_xtal40();
    try std.testing.expectEqualDeep(saved, ClockSnapshot.capture());
}

test "C6 PLL light sleep invalidates then calibrates once on restore" {
    if (comptime profile.bench) return error.SkipZigTest;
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

test "software o-code runs with the pads off on first sleep" {
    if (comptime profile.companion) return error.SkipZigTest;
    for ([_]bool{ false, true }) |deep| {
        setup_public_sleep();
        c6.sleep.test_reset_initialization();
        p.LP_CLKRST.RESET_CAUSE.modify(.{ .RESET_CAUSE = 1 });
        p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
        const config_value: c6.sleep.Config = .{ .timer_ticks = 8, .usb_policy = .detach_and_wait_for_host };
        if (deep) {
            try std.testing.expectError(error.Rejected, c6.sleep.enter_deep_sleep(config_value));
        } else {
            try std.testing.expectError(error.Rejected, c6.sleep.enter_light_sleep(config_value));
        }
        try std.testing.expectEqual(@as(?u1, 0), pads_at_ocode);
        try std.testing.expectEqual(0, request_usb.?.pads.USB_PAD_ENABLE);
        try std.testing.expectEqual(3, usb_writes);
        try std.testing.expectEqual(1, usb_sleep_trace.holds);
        try std.testing.expectEqual(1, usb_sleep_trace.reset_waits);
        try std.testing.expect(!usb_sleep_trace.dirty_wait);
    }
}

test "software o-code runs with the pads off on companion cold start" {
    if (comptime !profile.companion or profile.bench) return error.SkipZigTest;
    for ([_]bool{ false, true }) |pll_ready| {
        setup_public_sleep();
        p.LP_CLKRST.RESET_CAUSE.modify(.{ .RESET_CAUSE = 1 });
        c6.companion.test_capture_cold_boot();
        p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = @intFromBool(pll_ready) });
        c6.companion.init_sequence(.{});
        const result = c6.companion.startup_result();
        if (pll_ready) try result else try std.testing.expectError(error.Timeout, result);
        try std.testing.expectEqual(@as(?u1, 0), pads_at_ocode);
        try std.testing.expectEqual(@as(u1, @intFromBool(pll_ready)), p.USB_DEVICE.CONF0.read().USB_PAD_ENABLE);
        try std.testing.expectEqual(@as(usize, @intFromBool(pll_ready)), usb_sleep_trace.holds);
        try std.testing.expectEqual(0, usb_sleep_trace.reset_waits);
        try std.testing.expect(!usb_sleep_trace.dirty_wait);
    }
}

test "companion cold start reattaches when o-code times out but the PLL is restored" {
    if (comptime !profile.companion or profile.bench) return error.SkipZigTest;
    setup_public_sleep();
    ocode_stuck = true;
    defer ocode_stuck = false;
    p.LP_CLKRST.RESET_CAUSE.modify(.{ .RESET_CAUSE = 1 });
    c6.companion.test_capture_cold_boot();
    p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
    c6.companion.init_sequence(.{});
    try std.testing.expectError(error.Timeout, c6.companion.startup_result());
    try std.testing.expectEqual(@as(?u1, 0), pads_at_ocode);
    try std.testing.expectEqual(@as(u1, 1), p.USB_DEVICE.CONF0.read().USB_PAD_ENABLE);
    try std.testing.expectEqual(@as(usize, 1), usb_sleep_trace.holds);
    try std.testing.expectEqual(0, usb_sleep_trace.reset_waits);
    try std.testing.expect(!usb_sleep_trace.dirty_wait);
}

test "C6 cleanup disables wake and reject delivery before acknowledging terminal latches" {
    const expect = std.testing;
    _ = seed_clock(0, 0, 0);
    p.PMU.SLP_WAKEUP_CNTL2.write(.{ .WAKEUP_ENA = 0x18 });
    p.PMU.SLP_WAKEUP_CNTL1.write(.{ .SLP_REJECT_EN = 1, .SLEEP_REJECT_ENA = 0x18 });
    p.LP_TIMER.TAR0_HIGH.write(.{ .MAIN_TIMER_TAR_EN0 = 1 });

    const cleanup = c6.cleanup_plan(8, true);
    const rows = cleanup.rows[0..cleanup.len];
    try expect.expectEqualStrings("SLP_WAKEUP_CNTL2", rows[0].name);
    try expect.expectEqualStrings("SLP_WAKEUP_CNTL1", rows[1].name);
    try expect.expectEqualStrings("TAR0_LOW", rows[2].name);
    try expect.expectEqualStrings("TAR0_HIGH", rows[3].name);
    try expect.expectEqualStrings("INT_CLR", rows[4].name);
    try expect.expectEqualStrings("HP_INT_CLR", rows[5].name);
    try expect.expectEqualStrings("SLP_WAKEUP_CNTL4", rows[6].name);
    cleanup.apply(0x34);

    try expect.expectEqual(0, p.PMU.SLP_WAKEUP_CNTL2.read().WAKEUP_ENA);
    try expect.expectEqual(0, p.PMU.SLP_WAKEUP_CNTL1.read().SLEEP_REJECT_ENA);
    try expect.expectEqual(0, p.PMU.SLP_WAKEUP_CNTL1.read().SLP_REJECT_EN);
    try expect.expectEqual(@as(u48, 1 << 47) + 8, armed_target.?);
}

fn setup_public_sleep() void {
    _ = seed_clock(0, 0, 0);
    public_sleep_terminal = true;
    p.USB_DEVICE.CONF0.write(.{ .USB_PAD_ENABLE = 1, .DP_PULLUP = 1 });
    p.TIMG0.RTCCALICFG.modify(.{ .RTC_CALI_RDY = 1 });
    p.TIMG0.RTCCALICFG1.modify(.{ .RTC_CALI_VALUE = 273_067 });
    p.EFUSE.STATUS.modify(.{ .STATE = 1 });
    c6.usb.test_record_sleep(true);
    usb_writes = 0;
    conf0_reads = 0;
}

test "C6 sleep never requests with the pads enabled and USB waits follow wake cleanup" {
    if (comptime profile.companion) return error.SkipZigTest;
    for ([_]bool{ false, true }) |deep| {
        setup_public_sleep();
        injected_ext1 = 1;
        p.LP_AON.GPIO_MUX.modify(.{ .SEL = 1 });
        var diag: c6.sleep.Diagnostics = .{};
        const sleep_config: c6.sleep.Config = .{
            .timer_ticks = 8,
            .ext1 = .{ .pins = 1, .levels = 1 },
            .usb_policy = .detach_and_wait_for_host,
            .diagnostics = &diag,
        };

        if (deep) {
            try std.testing.expectError(error.Rejected, c6.sleep.enter_deep_sleep(sleep_config));
        } else {
            try std.testing.expectError(error.Rejected, c6.sleep.enter_light_sleep(sleep_config));
        }
        try std.testing.expectEqual(1, usb_sleep_trace.holds);
        try std.testing.expectEqual(1, usb_sleep_trace.reset_waits);
        try std.testing.expect(!usb_sleep_trace.dirty_wait);
        try std.testing.expectEqual(@as(?bool, true), diag.usb_bus_reset);
        try std.testing.expectEqual(@as(@TypeOf(p.USB_DEVICE.CONF0.read()), .{
            .USB_PAD_ENABLE = 0,
            .PAD_PULL_OVERRIDE = 1,
            .DP_PULLUP = 0,
            .DP_PULLDOWN = 1,
            .DM_PULLUP = 0,
            .DM_PULLDOWN = 0,
        }), request_usb.?.pads);
        try std.testing.expectEqual(@intFromPtr(&p.USB_DEVICE.CONF0), request_usb.?.previous);
        try std.testing.expect(request_usb.?.previous_write);
    }
}

test "C6 standalone public sleep classifies every error by its USB effects" {
    for ([_]bool{ false, true }) |pending_reset| {
        for ([_]c6.usb.TestSleepLoggerMode{ .call_driven, .service, .zero_hold }) |mode| {
            const zero = mode == .zero_hold;
            if (comptime profile.companion) return error.SkipZigTest;
            const Sleep = c6.sleep;
            const expect = std.testing;
            inline for (@typeInfo(Sleep.Error).error_set.error_names.?) |entry| {
                const err: Sleep.Error = @field(Sleep.Error, entry);
                for ([_]bool{ false, true }) |deep| {
                    setup_public_sleep();
                    c6.usb.test_record_sleep_without_host();
                    var diag: c6.sleep.Diagnostics = .{ .wake = 127, .reject = 127, .interrupt_raw = 127, .usb_bus_reset = true };
                    var config_value: Sleep.Config = .{ .timer_ticks = 8, .usb_policy = .detach_and_wait_for_host };
                    const stage: enum { admission, preparation, request } = switch (err) {
                        error.InvalidTimer => stage: {
                            config_value.bench_recovery = true;
                            config_value.bench_reset_ticks = 8;
                            break :stage .admission;
                        },
                        error.InvalidPin => stage: {
                            config_value.gpio = .{ .pin = 8, .level = 1 };
                            break :stage .admission;
                        },
                        error.InvalidWakeConfig => stage: {
                            config_value.ext1 = .{ .pins = 0, .levels = 0 };
                            break :stage .admission;
                        },
                        error.NoWakeSource => stage: {
                            config_value.timer_ticks = null;
                            break :stage .admission;
                        },
                        error.UnsupportedClock => stage: {
                            p.PCR.SYSCLK_CONF.modify(.{ .SOC_CLK_SEL = 2 });
                            break :stage .admission;
                        },
                        error.UnsupportedUartMode => stage: {
                            if (deep) continue; // Deep sleep rejects UART in configuration.
                            config_value.uart0 = true;
                            p.UART0.SLEEP_CONF2.modify(.{ .WK_MODE_SEL = 1 });
                            break :stage .admission;
                        },
                        error.UsbSerialJtagActive => stage: {
                            if (zero) {
                                config_value.usb_policy = .refuse;
                            } else {
                                if (deep) config_value.usb_policy = .detach;
                                c6.usb.test_sleep_raw_grant();
                            }
                            break :stage .admission;
                        },
                        error.RadioActive => stage: {
                            c6.set_radio_calibrating(true);
                            break :stage .admission;
                        },
                        error.CalibrationBusy => stage: {
                            p.PCR.TIMERGROUP0_CONF.modify(.{ .TG0_CLK_EN = 1 });
                            p.TIMG0.RTCCALICFG.modify(.{ .RTC_CALI_START = 1, .RTC_CALI_RDY = 0 });
                            break :stage .admission;
                        },
                        error.WatchdogActive => stage: {
                            config_value.bench_recovery = true;
                            p.LP_WDT.CONFIG0.modify(.{ .WDT_EN = 1 });
                            break :stage .admission;
                        },
                        error.TimerExpired => stage: {
                            config_value.timer_ticks = 1;
                            break :stage .preparation;
                        },
                        error.Timeout => stage: {
                            p.TIMG0.RTCCALICFG2.modify(.{ .RTC_CALI_TIMEOUT = 1 });
                            break :stage .preparation;
                        },
                        error.Busy => stage: {
                            try c6.rsa_owner.acquire();
                            break :stage .admission;
                        },
                        error.Rejected => .request,
                        error.UnexpectedWake => stage: {
                            if (!deep) continue; // Light sleep returns the wake cause.
                            terminal_wake = true;
                            p.PMU.SLP_WAKEUP_STATUS0.modify(.{ .WAKEUP_CAUSE = 0x10 });
                            p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
                            break :stage .request;
                        },
                    };
                    defer c6.set_radio_calibrating(false);
                    defer c6.rsa_owner.release();

                    config_value.diagnostics = &diag;
                    if (stage != .request) seed_unowned_pmu();
                    const pmu_before = if (stage != .request) pmu_snapshot() else undefined;
                    c6.usb.test_sleep_logger(mode, stage != .request and pending_reset);
                    const usb_before = c6.usb.test_sleep_snapshot();
                    const before = c6.usb.test_sleep_usb_time();
                    if (deep) {
                        try expect.expectError(err, Sleep.enter_deep_sleep(config_value));
                    } else {
                        try expect.expectError(err, Sleep.enter_light_sleep(config_value));
                    }
                    if (stage != .request) try expect.expectEqualDeep(usb_before, c6.usb.test_sleep_snapshot());
                    if (stage != .request) try expect.expectEqualDeep(pmu_before, pmu_snapshot());
                    try expect.expect(diag.wake != 127 and diag.reject != 127 and diag.interrupt_raw != 127);
                    try expect.expectEqual(null, diag.usb_bus_reset);
                    try expect.expectEqual(stage != .admission, c6.usb.test_sleep_usb_prepared());
                    if (stage == .admission) {
                        try c6.usb.test_expect_no_usb_aux_accesses();
                        try expect.expectEqual(before, c6.usb.test_sleep_usb_time());
                        try expect.expectEqual(@as(usize, @intFromBool(err == error.UsbSerialJtagActive)), conf0_reads);
                    }
                    try expect.expectEqual(stage == .request, request_usb != null);
                    try expect.expectEqual(@as(usize, if (stage == .request) 3 else 0), usb_writes);
                    try expect.expectEqual(@as(usize, if (stage == .request) 1 else 0), usb_sleep_trace.holds);
                    try expect.expectEqual(0, usb_sleep_trace.reset_waits);
                    try expect.expect(!usb_sleep_trace.dirty_wait);
                    try expect.expectEqual(1, p.USB_DEVICE.CONF0.read().USB_PAD_ENABLE);
                }
            }
        }
    }
}

test "pads stay off when the PLL does not calibrate" {
    if (comptime profile.companion) return error.SkipZigTest;
    for ([_]bool{ false, true }) |deep| {
        for ([_]u2{ 0, 1 }) |source| {
            setup_public_sleep();
            p.PCR.SYSCLK_CONF.modify(.{ .SOC_CLK_SEL = source });
            terminal_wake = true;
            p.PMU.SLP_WAKEUP_STATUS0.modify(.{ .WAKEUP_CAUSE = 0x10 });
            const config_value: c6.sleep.Config = .{ .timer_ticks = 8, .usb_policy = .detach_and_wait_for_host };
            if (deep) {
                try std.testing.expectError(error.Timeout, c6.sleep.enter_deep_sleep(config_value));
            } else {
                try std.testing.expectError(error.Timeout, c6.sleep.enter_light_sleep(config_value));
            }
            try std.testing.expectEqual(@intFromPtr(&p.USB_DEVICE.CONF0), request_usb.?.previous);
            try std.testing.expect(request_usb.?.previous_write);
            try std.testing.expectEqual(1, usb_writes);
            try std.testing.expectEqual(0, p.USB_DEVICE.CONF0.read().USB_PAD_ENABLE);
            try std.testing.expectEqual(0, usb_sleep_trace.holds);
            try std.testing.expectEqual(0, usb_sleep_trace.reset_waits);
        }
    }
}

test "C6 timeout after a request releases the watchdog before USB recovery" {
    if (comptime profile.companion) return error.SkipZigTest;
    for ([_]bool{ false, true }) |deep| {
        setup_public_sleep();
        p.EFUSE.STATUS.modify(.{ .STATE = 0 });
        const config_value: c6.sleep.Config = .{ .timer_ticks = 8, .usb_policy = .detach_and_wait_for_host };
        if (deep) {
            try std.testing.expectError(error.Timeout, c6.sleep.enter_deep_sleep(config_value));
        } else {
            try std.testing.expectError(error.Timeout, c6.sleep.enter_light_sleep(config_value));
        }
        try std.testing.expectEqual(1, usb_sleep_trace.holds);
        try std.testing.expectEqual(1, usb_sleep_trace.reset_waits);
        try std.testing.expect(!usb_sleep_trace.dirty_wait);
    }
}

test "C6 short timed sleep is not expired by the detach" {
    if (comptime profile.companion) return error.SkipZigTest;
    setup_public_sleep();
    terminal_wake = true;
    p.PMU.SLP_WAKEUP_STATUS0.modify(.{ .WAKEUP_CAUSE = 0x10 });
    p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
    const wake = try c6.sleep.enter_light_sleep(.{ .timer_ticks = 8, .usb_policy = .detach_and_wait_for_host });
    try std.testing.expectEqual(0x10, wake.raw);
    try std.testing.expectEqual(1, usb_sleep_trace.holds);
    try std.testing.expectEqual(1, usb_sleep_trace.reset_waits);
    try std.testing.expect(!usb_sleep_trace.dirty_wait);
}

test "C6 retires LP and UART wake selections while preserving consumer latches" {
    if (comptime profile.companion) return error.SkipZigTest;
    setup_public_sleep();
    inject_consumer_latches = true;
    try std.testing.expectError(error.Rejected, c6.sleep.enter_light_sleep(.{
        .uart0 = true,
        .uart1 = true,
        .lp_core = true,
        .usb_policy = .detach_and_wait_for_host,
    }));
    try std.testing.expect(!usb_sleep_trace.dirty_wait);
    try std.testing.expectEqual(1, usb_sleep_trace.holds);
    try std.testing.expectEqual(1, usb_sleep_trace.reset_waits);
    try std.testing.expectEqual(1, p.PMU.INT_RAW.read().SW_INT_RAW);
    try std.testing.expectEqual(1, p.PMU.INT_RAW.read().LP_CPU_EXC_INT_RAW);
    try std.testing.expectEqual(1, p.UART0.INT_RAW.read().WAKEUP_INT_RAW);
    try std.testing.expectEqual(1, p.UART1.INT_RAW.read().WAKEUP_INT_RAW);
    try std.testing.expectEqual(null, armed_target);
}

fn enter_companion(config_value: c6.sleep.CompanionConfig) c6.sleep.Error!noreturn {
    return if (profile.bench)
        c6.sleep.enter_companion_bench_deep_sleep(config_value)
    else
        c6.sleep.enter_deep_sleep(config_value);
}

test "C6 companion deep sleep is refused during an RSA operation" {
    if (comptime !profile.companion) return error.SkipZigTest;
    setup_public_sleep();
    c6.usb.test_record_sleep_without_host();
    c6.companion.test_sleep_context(.awake);
    try c6.rsa_owner.acquire();
    defer c6.rsa_owner.release();
    const before = pmu_snapshot();
    try std.testing.expectError(error.Busy, enter_companion(.{ .timer_ticks = 20, .usb_policy = if (profile.bench) .refuse else .detach_and_wait_for_host }));
    try std.testing.expectEqualDeep(before, pmu_snapshot());
    try std.testing.expectEqual(0, usb_writes);
}

fn no_clock_write() bool {
    return clock_writes_len == 0 and rom_mhz == 81;
}

test "C6 analog read is refused, not fatal, after the LP companion stopped" {
    if (comptime !profile.companion) return error.SkipZigTest;
    setup_public_sleep();
    c6.companion.test_sleep_context(.stop_requested);
    try std.testing.expectError(error.LpResourceOwned, @as(anyerror!u8, c6.read_analog(6)));
}

test "C6 clock change during an RSA operation panics before any write" {
    const runner = @import("root");
    if (comptime !@hasDecl(runner, "expect_panic")) return error.SkipZigTest;
    _ = seed_clock(1, 1, 0);
    try c6.rsa_owner.acquire();
    runner.expect_panic("ESP32-C6 clock change during an RSA operation", no_clock_write);
    c6.clocks.Config.default.apply();
}

test "C6 public companion and bench deep sleep classify every error by its USB effects" {
    for ([_]bool{ false, true }) |pending_reset| {
        for ([_]c6.usb.TestSleepLoggerMode{ .call_driven, .service, .zero_hold }) |mode| {
            const zero = mode == .zero_hold;
            if (comptime !profile.companion) return error.SkipZigTest;
            const expect = std.testing;
            const Error = c6.sleep.Error;
            inline for (@typeInfo(Error).error_set.error_names.?) |entry| {
                const err: Error = @field(Error, entry);
                setup_public_sleep();
                c6.usb.test_record_sleep_without_host();
                c6.companion.test_sleep_context(.awake);
                var diag: c6.sleep.Diagnostics = .{ .wake = 127, .reject = 127, .interrupt_raw = 127, .usb_bus_reset = true };
                var config_value: c6.sleep.CompanionConfig = .{
                    .timer_ticks = 20,
                    .usb_policy = if (profile.bench) .refuse else .detach_and_wait_for_host,
                    .bench_reset_ticks = if (profile.bench) 100 else null,
                };
                if (profile.bench) {
                    p.LP_WDT.CONFIG0.modify(.{ .WDT_EN = 1, .WDT_STG0 = 4 });
                    p.LP_WDT.CONFIG1.modify(.{ .WDT_STG0_HOLD = 100 });
                }
                const stage: enum { admission, preparation, request, unavailable } = switch (err) {
                    error.InvalidTimer => stage: {
                        config_value.bench_reset_ticks = 0;
                        break :stage .admission;
                    },
                    error.InvalidPin => stage: {
                        config_value.ext1 = .{ .pins = 1, .levels = 1 };
                        break :stage .admission;
                    },
                    error.InvalidWakeConfig => stage: {
                        if (profile.bench) {
                            config_value.usb_policy = .detach;
                        } else {
                            config_value.ext1 = .{ .pins = 0, .levels = 0 };
                        }
                        break :stage .admission;
                    },
                    // Companion software wake always supplies a source. Companion
                    // sleep uses retained calibration and has no HP UART wake options.
                    error.NoWakeSource, error.CalibrationBusy, error.UnsupportedUartMode => .unavailable,
                    // These are reported by companion cold-start preflight.
                    error.InvalidImage, error.InvalidBaud, error.InvalidTiming => .unavailable,
                    error.UnsupportedClock => stage: {
                        p.LP_CLKRST.LP_CLK_CONF.modify(.{ .FAST_CLK_SEL = 1 });
                        break :stage .admission;
                    },
                    error.UsbSerialJtagActive => stage: {
                        if (profile.bench) break :stage .unavailable;
                        if (zero) {
                            config_value.usb_policy = .refuse;
                        } else {
                            c6.usb.test_sleep_raw_grant();
                        }
                        break :stage .admission;
                    },
                    error.RadioActive => stage: {
                        c6.set_radio_calibrating(true);
                        break :stage .admission;
                    },
                    error.WatchdogActive => stage: {
                        if (profile.bench) break :stage .unavailable;
                        config_value.bench_reset_ticks = 100;
                        p.LP_WDT.CONFIG0.modify(.{ .WDT_EN = 1 });
                        break :stage .admission;
                    },
                    error.Busy => stage: {
                        c6.companion.test_sleep_context(.boot);
                        break :stage .admission;
                    },
                    error.LpResetRequired => stage: {
                        c6.companion.test_sleep_context(.unknown);
                        break :stage .admission;
                    },
                    error.DebuggerAttached => stage: {
                        p.ASSIST_DEBUG.C0RE_0_DEBUG_MODE.modify(.{ .CORE_0_DEBUG_MODULE_ACTIVE = 1 });
                        break :stage .admission;
                    },
                    error.ResourceOwned => stage: {
                        config_value.ext1 = .{ .pins = 2, .levels = 2 };
                        break :stage .admission;
                    },
                    error.TimerExpired => stage: {
                        config_value.timer_ticks = 1;
                        break :stage .preparation;
                    },
                    error.Timeout => stage: {
                        stall_after_alarm_program = true;
                        break :stage .preparation;
                    },
                    error.Rejected => .request,
                    error.UnexpectedWake => stage: {
                        terminal_wake = true;
                        p.PMU.SLP_WAKEUP_STATUS0.modify(.{ .WAKEUP_CAUSE = 0x10 });
                        p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
                        break :stage .request;
                    },
                };
                defer c6.set_radio_calibrating(false);

                if (stage != .unavailable) {
                    config_value.diagnostics = &diag;
                    if (stage != .request) seed_unowned_pmu();
                    const pmu_before = if (stage != .request) pmu_snapshot() else undefined;
                    c6.usb.test_sleep_logger(mode, stage != .request and pending_reset);
                    const usb_before = c6.usb.test_sleep_snapshot();
                    const before = c6.usb.test_sleep_usb_time();
                    try expect.expectError(err, enter_companion(config_value));
                    if (stage != .request) try expect.expectEqualDeep(usb_before, c6.usb.test_sleep_snapshot());
                    if (stage != .request) try expect.expectEqualDeep(pmu_before, pmu_snapshot());
                    try expect.expect(diag.wake != 127 and diag.reject != 127 and diag.interrupt_raw != 127);
                    try expect.expectEqual(null, diag.usb_bus_reset);
                    try expect.expectEqual(!profile.bench and stage != .admission, c6.usb.test_sleep_usb_prepared());
                    if (profile.bench or stage == .admission) try expect.expectEqual(before, c6.usb.test_sleep_usb_time());
                    if (stage == .admission) {
                        try c6.usb.test_expect_no_usb_aux_accesses();
                        try expect.expectEqual(@as(usize, @intFromBool(err == error.UsbSerialJtagActive)), conf0_reads);
                    }
                    try expect.expectEqual(stage == .request, request_usb != null);
                    const detached = stage == .request and !profile.bench;
                    if (request_usb) |request| {
                        try expect.expectEqual(@as(u1, @intFromBool(profile.bench)), request.pads.USB_PAD_ENABLE);
                        if (detached) {
                            try expect.expectEqual(@intFromPtr(&p.USB_DEVICE.CONF0), request.previous);
                            try expect.expect(request.previous_write);
                        }
                    }
                    try expect.expectEqual(@as(usize, if (detached) 3 else 0), usb_writes);
                    try expect.expectEqual(@as(usize, @intFromBool(detached)), usb_sleep_trace.holds);
                    try expect.expectEqual(0, usb_sleep_trace.reset_waits);
                    try expect.expect(!usb_sleep_trace.dirty_wait);
                }
            }
        }
    }
}

test "C6 companion sleep preserves late raw doorbell and fault latches through USB recovery" {
    if (comptime !profile.companion or profile.bench) return error.SkipZigTest;
    setup_public_sleep();
    c6.companion.test_sleep_context(.awake);
    inject_consumer_latches = true;
    try std.testing.expectError(error.Rejected, c6.sleep.enter_deep_sleep(.{
        .timer_ticks = 20,
        .usb_policy = .detach_and_wait_for_host,
    }));
    try std.testing.expectEqual(1, usb_sleep_trace.holds);
    try std.testing.expectEqual(1, usb_sleep_trace.reset_waits);
    try std.testing.expect(!usb_sleep_trace.dirty_wait);
    try std.testing.expectEqual(1, p.PMU.INT_RAW.read().SW_INT_RAW);
    try std.testing.expectEqual(1, p.PMU.INT_RAW.read().LP_CPU_EXC_INT_RAW);
}

test "C6 companion pre-request doorbell rejection does not drop the pads or wait" {
    if (comptime !profile.companion or profile.bench) return error.SkipZigTest;
    for ([_]c6.usb.TestSleepLoggerMode{ .call_driven, .service, .zero_hold }) |mode| {
        setup_public_sleep();
        c6.companion.test_sleep_context(.awake);
        c6.usb.test_record_sleep_without_host();
        c6.usb.test_sleep_logger(mode, true);
        const before = c6.usb.test_sleep_snapshot();
        p.PMU.INT_RAW.modify(.{ .SW_INT_RAW = 1 });
        try std.testing.expectError(error.Rejected, c6.sleep.enter_deep_sleep(.{
            .timer_ticks = 20,
            .usb_policy = .detach_and_wait_for_host,
        }));
        try std.testing.expect(c6.usb.test_sleep_usb_prepared());
        try std.testing.expectEqual(null, request_usb);
        try std.testing.expectEqual(0, usb_writes);
        try std.testing.expectEqual(0, usb_sleep_trace.holds);
        try std.testing.expectEqual(0, usb_sleep_trace.reset_waits);
        try std.testing.expectEqual(1, p.PMU.INT_RAW.read().SW_INT_RAW);
        try std.testing.expectEqualDeep(before, c6.usb.test_sleep_snapshot());
    }
}

test "C6 pads-off standalone and companion sleep read only CONF0" {
    for ([_]bool{ false, true }) |zero| {
        const expect = std.testing;
        for ([_]bool{ false, true }) |busy| {
            inline for (@typeInfo(c6.sleep.USB_Policy).@"enum".field_values) |value| {
                const policy: c6.sleep.USB_Policy = @fromBackingInt(@intCast(value));
                if (comptime profile.companion) {
                    setup_public_sleep_without_pads();
                    c6.usb.test_sleep_zero_hold(zero);
                    c6.usb.test_sleep_busy_logger(busy);
                    defer c6.usb.test_sleep_busy_logger(false);
                    c6.companion.test_sleep_context(.awake);
                    if (profile.bench) {
                        p.LP_WDT.CONFIG0.modify(.{ .WDT_EN = 1, .WDT_STG0 = 4 });
                        p.LP_WDT.CONFIG1.modify(.{ .WDT_STG0_HOLD = 100 });
                    }
                    const before = c6.usb.test_sleep_usb_time();
                    try expect.expectError(if (profile.bench and policy != .refuse) error.InvalidWakeConfig else error.Rejected, enter_companion(.{
                        .timer_ticks = 20,
                        .bench_reset_ticks = if (profile.bench) 100 else null,
                        .usb_policy = policy,
                    }));
                    try expect_c6_pads_off(before, if (profile.bench) 0 else 1);
                } else {
                    for ([_]bool{ false, true }) |deep| {
                        setup_public_sleep_without_pads();
                        c6.usb.test_sleep_zero_hold(zero);
                        c6.usb.test_sleep_busy_logger(busy);
                        defer c6.usb.test_sleep_busy_logger(false);
                        const before = c6.usb.test_sleep_usb_time();
                        const config_value: c6.sleep.Config = .{ .timer_ticks = 8, .usb_policy = policy };
                        if (deep) {
                            try expect.expectError(error.Rejected, c6.sleep.enter_deep_sleep(config_value));
                        } else {
                            try expect.expectError(error.Rejected, c6.sleep.enter_light_sleep(config_value));
                        }
                        try expect_c6_pads_off(before, 1);
                    }
                }
            }
        }
    }
}

fn setup_public_sleep_without_pads() void {
    setup_public_sleep();
    p.USB_DEVICE.CONF0.write(.{ .USB_PAD_ENABLE = 0 });
    usb_writes = 0;
    c6.usb.test_record_sleep_without_host();
}

fn expect_c6_pads_off(before: u64, reads: usize) !void {
    const expect = std.testing;
    try expect.expectEqual(reads, conf0_reads);
    try expect.expectEqual(before, c6.usb.test_sleep_usb_time());
    try expect.expectEqual(0, usb_writes);
    try expect.expectEqual(0, usb_sleep_trace.holds);
    try expect.expectEqual(0, usb_sleep_trace.reset_waits);
    try c6.usb.test_expect_no_usb_aux_accesses();
}

test "C6 pads-off reconnect and companion cold o-code read only CONF0" {
    for ([_]bool{ false, true }) |zero| {
        setup_public_sleep_without_pads();
        c6.usb.test_sleep_zero_hold(zero);
        const before = c6.usb.test_sleep_usb_time();
        if (comptime profile.companion) {
            p.LP_CLKRST.RESET_CAUSE.modify(.{ .RESET_CAUSE = 1 });
            c6.companion.test_capture_cold_boot();
            p.I2C_ANA_MST.ANA_CONF0.modify(.{ .BBPLL_CAL_DONE = 1 });
            c6.companion.init_sequence(.{});
            try c6.companion.startup_result();
            try std.testing.expectEqual(@as(?u1, 0), pads_at_ocode);
        } else {
            try std.testing.expectEqual(null, try c6.usb.reconnect(.{}));
        }
        try expect_c6_pads_off(before, 1);
    }
}

test "C6 implicit watchdog overflow is refused before USB accounting" {
    if (comptime profile.companion) return error.SkipZigTest;
    for ([_]bool{ false, true }) |deep| {
        setup_public_sleep();
        c6.usb.test_record_sleep_without_host();
        const before = c6.usb.test_sleep_usb_time();
        const config_value: c6.sleep.Config = .{ .timer_ticks = 0x1fffffffe, .bench_recovery = true, .usb_policy = .detach_and_wait_for_host };
        if (deep) {
            try std.testing.expectError(error.InvalidTimer, c6.sleep.enter_deep_sleep(config_value));
        } else {
            try std.testing.expectError(error.InvalidTimer, c6.sleep.enter_light_sleep(config_value));
        }
        try expect_c6_pads_off(before, 0);
        try std.testing.expectEqual(null, request_usb);
    }
}

test "C6 late timer refusal leaves unarmed PMU selections and latches alone" {
    if (comptime profile.companion) return error.SkipZigTest;
    setup_public_sleep();
    seed_unowned_pmu();
    const before = pmu_snapshot();
    try std.testing.expectError(error.TimerExpired, c6.sleep.enter_light_sleep(.{
        .timer_ticks = 1,
        .usb_policy = .detach_and_wait_for_host,
    }));
    try std.testing.expectEqualDeep(before, pmu_snapshot());
}

test "C6 refuses a timer that expires while arming, before the pads drop" {
    if (comptime profile.companion) return error.SkipZigTest;
    setup_public_sleep();
    const Late = struct {
        fn step(at: c6.sleep.Step) void {
            if (at == .request) rtc_tick +%= 1 << 20;
        }
    };
    try std.testing.expectError(error.TimerExpired, c6.sleep.enter_light_sleep(.{
        .timer_ticks = 1000,
        .usb_policy = .detach,
        .trace = Late.step,
    }));
    try std.testing.expectEqual(null, request_usb);
    try std.testing.expectEqual(@as(u1, 1), p.USB_DEVICE.CONF0.read().USB_PAD_ENABLE);
    try std.testing.expectEqual(0, usb_sleep_trace.holds);
    try std.testing.expectEqual(0, p.PMU.SLP_WAKEUP_CNTL2.read().WAKEUP_ENA);
}

fn seed_unowned_pmu() void {
    const enable: @TypeOf(p.PMU.SLP_WAKEUP_CNTL2.read()) = .{ .WAKEUP_ENA = 0x80 };
    const reject: @TypeOf(p.PMU.SLP_WAKEUP_CNTL1.read()) = .{ .SLP_REJECT_EN = 1, .SLEEP_REJECT_ENA = 0x40 };
    p.PMU.SLP_WAKEUP_CNTL2.write(enable);
    p.PMU.SLP_WAKEUP_CNTL1.write(reject);
    p.PMU.INT_RAW.modify(.{ .SOC_WAKEUP_INT_RAW = 1, .SOC_SLEEP_REJECT_INT_RAW = 1 });
    p.PMU.SLP_WAKEUP_STATUS1.modify(.{ .REJECT_CAUSE = 0x40 });
    p.PMU.SLP_WAKEUP_STATUS0.modify(.{ .WAKEUP_CAUSE = 0x80 });
    const ext: @TypeOf(p.LP_AON.EXT_WAKEUP_CNTL.read()) = .{ .EXT_WAKEUP_STATUS = 1 };
    store(@intFromPtr(&p.LP_AON.EXT_WAKEUP_CNTL), @bitCast(ext));
}

fn pmu_snapshot() [6]u32 {
    return .{
        @bitCast(p.PMU.SLP_WAKEUP_CNTL2.read()),
        @bitCast(p.PMU.SLP_WAKEUP_CNTL1.read()),
        @bitCast(p.PMU.INT_RAW.read()),
        @bitCast(p.PMU.SLP_WAKEUP_STATUS0.read()),
        @bitCast(p.PMU.SLP_WAKEUP_STATUS1.read()),
        @bitCast(p.LP_AON.EXT_WAKEUP_CNTL.read()),
    };
}

test "C6 sleep with a busy logger reads disabled CONF0 once" {
    if (comptime profile.companion) return error.SkipZigTest;
    setup_public_sleep_without_pads();
    c6.usb.test_sleep_raw_grant();
    const before = c6.usb.test_sleep_usb_time();
    try std.testing.expectError(error.Rejected, c6.sleep.enter_light_sleep(.{
        .timer_ticks = 8,
        .usb_policy = .detach_and_wait_for_host,
    }));
    try expect_c6_pads_off(before, 1);
}

test "C6 cleanup preserves a late EXT1 latch when this attempt has no EXT1 selection" {
    for ([_]bool{ false, true }) |deep| {
        if (profile.companion and !deep) continue;
        setup_public_sleep();
        injected_ext1 = 2;
        p.LP_AON.EXT_WAKEUP_CNTL.modify(.{ .EXT_WAKEUP_SEL = 2 });
        if (comptime profile.companion) {
            c6.companion.test_sleep_context(.awake);
            if (profile.bench) {
                p.LP_WDT.CONFIG0.modify(.{ .WDT_EN = 1, .WDT_STG0 = 4 });
                p.LP_WDT.CONFIG1.modify(.{ .WDT_STG0_HOLD = 100 });
            }
            try std.testing.expectError(error.Rejected, enter_companion(.{
                .timer_ticks = 20,
                .bench_reset_ticks = if (profile.bench) 100 else null,
                .usb_policy = if (profile.bench) .refuse else .detach,
            }));
        } else if (deep) {
            try std.testing.expectError(error.Rejected, c6.sleep.enter_deep_sleep(.{ .timer_ticks = 8, .usb_policy = .detach }));
        } else {
            try std.testing.expectError(error.Rejected, c6.sleep.enter_light_sleep(.{ .timer_ticks = 8, .usb_policy = .detach }));
        }
        const ext1 = p.LP_AON.EXT_WAKEUP_CNTL.read();
        try std.testing.expectEqual(2, ext1.EXT_WAKEUP_SEL);
        try std.testing.expectEqual(2, ext1.EXT_WAKEUP_STATUS);
    }
}
