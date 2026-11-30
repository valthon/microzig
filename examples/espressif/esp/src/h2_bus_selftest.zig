const std = @import("std");
const microzig = @import("microzig");

// ESP32-H2 datasheet v1.3 §§2.3.1–2.3.3, 3: these bonded pads are
// outside the USB, flash and strapping groups.
const gpio = microzig.hal.gpio;
pub const pads: []const gpio.Pin = &.{
    gpio.num(10), gpio.num(11), gpio.num(12), gpio.num(13), gpio.num(14),
    gpio.num(0),  gpio.num(1),  gpio.num(2),  gpio.num(3),
};

pub const Result = struct {
    name: []const u8,
    failure: ?anyerror,
    timing: ?Timing = null,
    details: []const u8 = "",
};

pub const Timing = struct {
    measurement: []const u8,
    measured: u64,
    expected: u64,
    unit: enum { rmt_ticks, us },
    tolerance_pct: u32,
    periods: usize = 1,
    longest_run: ?usize = null,

    pub fn expect(self: Timing, failure: *?Timing) error{TimingOutOfRange}!void {
        const lower = self.expected - self.expected * self.tolerance_pct / 100;
        const upper = self.expected + self.expected * self.tolerance_pct / 100;
        if (self.measured < lower or self.measured > upper) {
            failure.* = self;
            return error.TimingOutOfRange;
        }
    }
};

pub fn report(comptime name: []const u8, results: []const Result) noreturn {
    var pass: usize = 0;
    for (results) |result| {
        if (result.failure == null) pass += 1;
    }
    while (true) {
        for (results) |result| {
            if (result.failure) |err| {
                if (result.timing) |timing| {
                    std.log.err("SELFTEST " ++ name ++ " {s}: FAIL {s} {s} measured={d} expected={d} unit={s} tolerance={d}% periods={d}", .{
                        result.name,     @errorName(err),       timing.measurement,   timing.measured,
                        timing.expected, @tagName(timing.unit), timing.tolerance_pct, timing.periods,
                    });
                    if (timing.longest_run) |longest| {
                        std.log.err("SELFTEST " ++ name ++ " {s}: {s} longest_matching_run={d} required_run={d}", .{
                            result.name, timing.measurement, longest, timing.periods,
                        });
                    }
                } else {
                    std.log.err("SELFTEST " ++ name ++ " {s}: FAIL {s}", .{ result.name, @errorName(err) });
                }
                if (result.details.len != 0)
                    std.log.err("SELFTEST " ++ name ++ " {s}: {s}", .{ result.name, result.details });
            } else {
                std.log.info("SELFTEST " ++ name ++ " {s}: PASS", .{result.name});
            }
        }
        std.log.info("SELFTEST " ++ name ++ " DONE pass={d} fail={d}", .{ pass, results.len - pass });
        microzig.hal.time.sleep_ms(1000);
    }
}

pub fn run(comptime name: []const u8, result: anytype) Result {
    result catch |err| return .{ .name = name, .failure = err };
    return .{ .name = name, .failure = null };
}

pub fn run_timed(comptime name: []const u8, comptime check: anytype, args: anytype) Result {
    var timing: ?Timing = null;
    const result = @call(.auto, check, args ++ .{&timing});
    var verdict = run(name, result);
    verdict.timing = timing;
    return verdict;
}

// H2 TRM v1.2 §§37.3.2–3, 37.3.5 and ESP-IDF v6.1.1
// esp_hal_rmt/esp32h2/include/hal/rmt_ll.h. RMT RX0 (hardware channel 2)
// timestamps actual pad transitions on its own XTAL/2 clock path. It can
// retain the first 48 symbols of long transfers without servicing an IRQ.
pub const Capture = struct {
    const hal = microzig.hal;
    const RMT = microzig.chip.peripherals.RMT;
    const PCR = microzig.chip.peripherals.PCR;
    pub const ticks_per_us = 16;
    const memory_words = 48;
    const memory_start = 2 * memory_words;
    const Pulse = packed struct(u16) { ticks: u15, level: u1 };
    const Symbol = packed struct(u32) { first: Pulse, second: Pulse };

    pulses: [2 * memory_words]Pulse = undefined,
    len: usize = 0,

    pub fn start(pin: gpio.Pin) void {
        hal.system.enable_clocks_and_release_reset(.{ .rmt = true });
        hal.system.peripheral_reset(.{ .rmt = true });
        PCR.RMT_SCLK_CONF.modify(.{
            .RMT_SCLK_SEL = 0,
            .RMT_SCLK_DIV_NUM = 0,
            .RMT_SCLK_DIV_A = 0,
            .RMT_SCLK_DIV_B = 0,
            .RMT_SCLK_EN = 1,
        });
        RMT.SYS_CONF.modify(.{ .APB_FIFO_MASK = 0, .RMT_MEM_FORCE_PD = 0, .RMT_MEM_FORCE_PU = 1, .CLK_EN = 1 });
        // ESP-IDF v6.1.1 soc/esp32h2/include/soc/gpio_sig_map.h, RMT_SIG_IN0_IDX.
        pin.connect_input_to_peripheral(.{ .signal = .rmt_sig_in0 });
        RMT.INT_ENA.write_raw(0);
        // TRM v1.2 §37.3.6 requires a configuration update before
        // changing the clock, idle threshold, carrier or RX enable.
        update_rx();
        RMT.RX_CH0CONF0.modify(.{
            .DIV_CNT_CH2 = 2,
            .IDLE_THRES_CH2 = 0x7fff,
            .MEM_SIZE_CH2 = 1,
            .CARRIER_EN_CH2 = 0,
        });
        RMT.RX_CH0CONF1.modify(.{ .MEM_WR_RST_CH2 = 1, .APB_MEM_RST_CH2 = 1 });
        RMT.RX_CH0CONF1.modify(.{
            .MEM_WR_RST_CH2 = 0,
            .APB_MEM_RST_CH2 = 0,
            .MEM_OWNER_CH2 = 1,
            .RX_FILTER_EN_CH2 = 0,
            .MEM_RX_WRAP_EN_CH2 = 0,
        });
        set_rx_enabled(1);
    }

    fn update_rx() void {
        RMT.RX_CH0CONF1.modify_one("CONF_UPDATE_CH2", 1);
    }

    fn set_rx_enabled(enabled: u1) void {
        update_rx();
        RMT.RX_CH0CONF1.modify_one("RX_EN_CH2", enabled);
        // ESP-IDF v6.1.1 rmt_ll_rx_enable also commits the RX_EN write.
        update_rx();
    }

    pub fn stop() void {
        hal.system.peripheral_reset_set(.{ .rmt = true });
    }

    pub fn read() !Capture {
        const timeout = microzig.drivers.time.make_timeout_us(hal.time.get_time_since_boot(), 4_000);
        while (true) {
            const status = RMT.RX_CH0STATUS.read();
            if (status.MEM_OWNER_ERR_CH2 != 0) return error.CaptureMemoryOwner;
            if (status.MEM_FULL_CH2 != 0 or RMT.INT_RAW.read().CH2_RX_END_INT_RAW != 0) break;
            if (timeout.is_reached_by(hal.time.get_time_since_boot())) return error.CaptureTimeout;
        }
        const status = RMT.RX_CH0STATUS.read();
        const words = if (status.MEM_FULL_CH2 != 0) memory_words else @min(memory_words, status.MEM_WADDR_EX_CH2 -| memory_start);
        set_rx_enabled(0);
        RMT.RX_CH0CONF1.modify(.{ .MEM_OWNER_CH2 = 0, .APB_MEM_RST_CH2 = 1 });
        RMT.RX_CH0CONF1.modify(.{ .APB_MEM_RST_CH2 = 0 });

        var capture: Capture = .{};
        for (0..words) |_| {
            // The SVD calls the channel-2 FIFO TX_CH2DATA; channel 2 is RX.
            const symbol: Symbol = @bitCast(RMT.TX_CH2DATA.read().CHDATA);
            for ([_]Pulse{ symbol.first, symbol.second }) |pulse| {
                if (pulse.ticks == 0) return capture;
                capture.pulses[capture.len] = pulse;
                capture.len += 1;
            }
        }
        return capture;
    }

    /// Find a sustained run of the expected period. PARL_IO first stretches
    /// the pad clock for setup. Each pair allows two ticks of edge quantization,
    /// while the run as a whole must be within 2% of the requested period.
    pub fn expect_period(self: *const Capture, us: u32, cycles: usize, measurement: []const u8, failure: *?Timing) !void {
        const expected = us * ticks_per_us;
        var count: usize = 0;
        var longest: usize = 0;
        var closest: ?u32 = null;
        var total: u32 = 0;
        var i: usize = 0;
        while (i + 1 < self.len) : (i += 2) {
            const first = self.pulses[i];
            const second = self.pulses[i + 1];
            const ticks = @as(u32, first.ticks) + second.ticks;
            const allowance = expected / 50 + 2;
            if (first.level != second.level) {
                if (closest == null or @abs(@as(i64, ticks) - expected) < @abs(@as(i64, closest.?) - expected))
                    closest = ticks;
            }
            if (first.level == second.level or ticks + allowance < expected or ticks > expected + allowance) {
                count = 0;
                total = 0;
                continue;
            }
            count += 1;
            longest = @max(longest, count);
            total += ticks;
            if (count == cycles) return (Timing{
                .measurement = measurement,
                .measured = total,
                .expected = expected * @as(u64, count),
                .unit = .rmt_ticks,
                .tolerance_pct = 2,
                .periods = count,
            }).expect(failure);
        }
        failure.* = .{
            .measurement = measurement,
            .measured = closest orelse 0,
            .expected = expected,
            .unit = .rmt_ticks,
            .tolerance_pct = 2,
            .periods = cycles,
            .longest_run = longest,
        };
        return error.ClockPeriodOutOfRange;
    }
};
