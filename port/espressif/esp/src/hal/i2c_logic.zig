const std = @import("std");
const ConfigError = error{InvalidClkConfig};
const SOURCE_CLK_FREQ: u32 = 40_000_000;
pub const filter_threshold: u4 = 7;
pub const TimingModel = enum { legacy, h2 };

pub const RecoveryStopStep = enum {
    scl_low,
    sda_low,
    scl_release,
    sda_release,
};

// After nine hardware clocks with SDA released, generate STOP via open-drain
// GPIO. SDA must rise while SCL is high (NXP UM10204 Rev. 7.0 section 3.1.4).
pub const recovery_stop_steps = [_]RecoveryStopStep{
    .scl_low, .sda_low, .scl_release, .sda_release,
};

test "bus recovery STOP releases SDA only after SCL is high" {
    var scl = true;
    var sda = true;
    var stops: usize = 0;
    for (recovery_stop_steps) |step| {
        const previous_sda = sda;
        switch (step) {
            .scl_low => scl = false,
            .sda_low => sda = false,
            .scl_release => scl = true,
            .sda_release => sda = true,
        }
        if (scl and sda != previous_sda) {
            // A falling SDA here would be an unintended START, not STOP.
            try std.testing.expect(sda);
            stops += 1;
        }
    }
    try std.testing.expect(scl and sda);
    try std.testing.expectEqual(@as(usize, 1), stops);
}

// Register values, in divided I2C_SCLK cycles (TRM v1.4, section 28.4.7).
pub const Timing = struct {
    divider: u8,
    scl_filter: u4,
    low: u9,
    high: u9,
    wait_high: u7,
    sda_hold: u9,
    sda_sample: u9,
    setup: u9,
};

/// Validate both rates before invoking the controller's register programming.
pub fn configure(
    controller: anytype,
    comptime program: fn (@TypeOf(controller.*), Timing, ?Timing) void,
    source_clk: u32,
    apb_clk: u32,
    frequency: u32,
    model: TimingModel,
) ConfigError!void {
    const timing = try calculate_timing(source_clk, apb_clk, frequency, model);
    const recovery = if (controller.sda_pin != null and controller.scl_pin != null)
        try calculate_timing(source_clk, apb_clk, recovery_frequency, model)
    else
        null;
    program(controller.*, timing, recovery);
    controller.frequency = frequency;
}

pub const recovery_frequency = 100_000;

test "rejected configuration preserves the working rate and skips register programming" {
    const Controller = struct {
        frequency: u32 = 100_000,
        sda_pin: ?u8 = 10,
        scl_pin: ?u8 = 11,
        programmed: *?Timing,

        fn program(self: @This(), timing: Timing, recovery: ?Timing) void {
            std.debug.assert(self.frequency == 100_000);
            std.debug.assert(recovery != null);
            self.programmed.* = timing;
        }
    };
    const clock = 32_000_000;
    var programmed: ?Timing = null;
    var controller: Controller = .{ .programmed = &programmed };
    try std.testing.expectError(error.InvalidClkConfig, configure(&controller, Controller.program, clock, clock, 1_000_001, .h2));
    try std.testing.expectEqual(@as(u32, 100_000), controller.frequency);
    try std.testing.expectEqual(@as(?Timing, null), programmed);

    try configure(&controller, Controller.program, clock, clock, 400_000, .h2);
    try std.testing.expectEqual(@as(u32, 400_000), controller.frequency);
    try std.testing.expectEqual(try calculate_timing(clock, clock, 400_000, .h2), programmed.?);
}

pub fn calculate_timing(source_clk: u32, apb_clk: u32, bus_freq: u32, model: TimingModel) ConfigError!Timing {
    if (bus_freq == 0 or source_clk == 0 or apb_clk == 0)
        return error.InvalidClkConfig;
    // UM10204 Rev. 7.0 Table 11 limits Fast-mode Plus to 1 MHz.
    if (model == .h2 and bus_freq > 1_000_000) return error.InvalidClkConfig;

    // Prefer the existing divider, which leaves room for an asymmetric
    // low phase. H2 can also use the full range of its phase registers.
    const preferred_divider = @as(u64, source_clk) / (@as(u64, bus_freq) * 900) + 1;
    if (model == .legacy) {
        if (preferred_divider > 256) return error.InvalidClkConfig;
        return timing_at_divider(source_clk, apb_clk, bus_freq, preferred_divider, .legacy);
    }

    const divider = @min(preferred_divider, 256);
    if (timing_at_divider(source_clk, apb_clk, bus_freq, divider, .h2)) |timing| return timing else |_| {}
    // H2 TRM v1.2 §§30.4.7, 30.8. Skip dividers outside the range
    // representable by the low, high and wait-high registers.
    const max_wire_cycles = 512 + 511 + 127;
    const first = ceil_div(source_clk, @as(u64, bus_freq) * max_wire_cycles);
    const last = @min(256, (@as(u64, source_clk) - 1) / (20 * @as(u64, bus_freq)));
    var candidate = first;
    while (candidate <= last) : (candidate += 1) {
        if (candidate == divider) continue;
        return timing_at_divider(source_clk, apb_clk, bus_freq, candidate, .h2) catch continue;
    }
    return error.InvalidClkConfig;
}

fn ceil_div(numerator: u64, denominator: u64) u64 {
    return (numerator + denominator - 1) / denominator;
}

fn timing_at_divider(source_clk: u32, apb_clk: u32, bus_freq: u32, divider: u64, model: TimingModel) ConfigError!Timing {
    const wire_period = ceil_div(source_clk, divider * bus_freq);
    // UM10204 Rev. 7.0 Table 11, Standard-mode, Fast-mode and Fast-mode Plus.
    const min_low_ns: u64 = if (bus_freq <= 100_000) 4700 else if (bus_freq <= 400_000) 1300 else 500;
    const min_high_ns: u64 = if (bus_freq <= 100_000) 4000 else if (bus_freq <= 400_000) 600 else 260;
    const ns_denominator = divider * 1_000_000_000;
    const min_low = ceil_div(@as(u64, source_clk) * min_low_ns, ns_denominator);
    const min_high = ceil_div(@as(u64, source_clk) * min_high_ns, ns_denominator);
    // C3 TRM v1.4 §28.4.7 and H2 TRM v1.2 §30.4.7, limit 2:
    // 3*fSCLK <= (SDA_HOLD_TIME-4)*fAPB.
    const min_hold = 4 + ceil_div(3 * @as(u64, source_clk), divider * apb_clk);
    const data_setup_ns: u64 = if (bus_freq <= 100_000) 250 else if (bus_freq <= 400_000) 100 else 50;
    const min_setup = ceil_div(@as(u64, source_clk) * data_setup_ns, ns_denominator);
    const rise_ns: u64 = if (bus_freq <= 100_000) 1000 else if (bus_freq <= 400_000) 300 else 120;
    const rise_window = ceil_div(@as(u64, source_clk) * rise_ns, ns_denominator) - 1;
    // UM10204 Rev. 7.0 Table 11 notes 3 and 10: allow time for SDA to
    // settle after hold on an unstretched clock. In all three modes the
    // maximum SDA rise time is at least the maximum fall time.
    const data_valid_ns: u64 = if (bus_freq <= 100_000) 3450 else if (bus_freq <= 400_000) 900 else 450;
    const max_hold_cycles = @as(u64, source_clk) * (data_valid_ns - rise_ns) / ns_denominator;
    // UM10204 Rev. 7.0 Table 10 requires suppression of 50 ns spikes
    // in Fast and Fast-mode Plus. H2 TRM v1.2 §30.4.2 measures the
    // filter threshold in divided I2C_SCLK cycles.
    const min_filter = if (bus_freq <= 100_000) 0 else ceil_div(@as(u64, source_clk) * 50, ns_denominator);
    const phases = switch (model) {
        .legacy => blk: {
            // Retain the two-cycle C3/C6 margin measured at 400 kHz.
            const period = wire_period + 2;
            if (period <= 22 or period > 902) return error.InvalidClkConfig;
            const low = @max(min_low, preferred_low_cycles(period, bus_freq));
            break :blk Split{
                .period = period,
                .low = low,
                .wait_high = preferred_wait_cycles(period, low),
                .filter = filter_threshold,
            };
        },
        .h2 => blk: {
            // H2 TRM v1.2 §30.4.7: the hold field encodes cycles minus one.
            // If the APB minimum cannot fit, try another divider.
            if (min_hold + 1 > max_hold_cycles) return error.InvalidClkConfig;
            break :blk try h2_split(wire_period, bus_freq, min_low, min_high, min_hold + min_setup + 1, rise_window, min_filter);
        },
    };
    const low = phases.low;
    const wait_high = phases.wait_high;
    const overhead: u64 = if (model == .legacy) 2 else 0;
    if (low >= phases.period or low > 512 or phases.period - low <= wait_high + overhead)
        return error.InvalidClkConfig;
    const high = phases.period - low - wait_high - overhead;
    var sample_offset = (high -| wait_high) / 2;
    var sda_hold = @max(min_hold, low / 4);
    if (model == .h2) {
        // H2 TRM v1.2 §30.4.7 defines tSU;DAT from the raw low and hold
        // fields, and bounds the sample by restart setup and start hold.
        sda_hold = @min(sda_hold, low - 1 - min_setup, max_hold_cycles - 1);
        sample_offset = @min(sample_offset, 2 * (low - 1) - 1);
    }
    const sample = wait_high + sample_offset;
    const high_cycles = high + @intFromBool(model == .legacy);
    if (high > 511 or high_cycles < min_high or wait_high >= sample or sample >= high or sda_hold >= low - 1)
        return error.InvalidClkConfig;
    return .{
        .divider = @intCast(divider - 1),
        .scl_filter = phases.filter,
        .low = @intCast(low - 1),
        .high = @intCast(high),
        .wait_high = @intCast(wait_high),
        .sda_hold = @intCast(sda_hold),
        .sda_sample = @intCast(sample),
        .setup = @intCast(low - 1),
    };
}

fn preferred_low_cycles(period: u64, bus_freq: u32) u64 {
    return if (bus_freq <= 400_000) ceil_div(period * 53, 100) else period / 2;
}

fn preferred_wait_cycles(period: u64, low: u64) u64 {
    return @min(127, @max(filter_threshold + 1, (period -| low) / 8));
}

const Split = struct {
    period: u64,
    low: u64,
    wait_high: u64,
    filter: u4,
};

fn h2_split(
    period: u64,
    bus_freq: u32,
    min_low: u64,
    min_high: u64,
    low_for_data_setup: u64,
    rise_window: u64,
    min_filter: u64,
) ConfigError!Split {
    const low_min = @max(min_low, low_for_data_setup);
    const high_min = @max(2, min_high);
    if (period <= 20 or period < low_min + high_min or low_min > 512 or high_min > 511)
        return error.InvalidClkConfig;

    // ESP-IDF v6.1.1 esp_hal_i2c/esp32h2/include/hal/i2c_ll.h,
    // i2c_ll_master_set_bus_timing, applies a one-cycle offset only to LOW.
    // Rev v1.2 bench capture with LOW=152, HIGH=127, WAIT_HIGH=31
    // and filter=7 measured 311 XTAL clocks. That is LOW+1+HIGH+WAIT_HIGH.
    // H2 TRM v1.2 §30.4.7's extra synchronization and filter cycles did
    // not appear on the wire. Budget filter settling inside wait-high.
    const high_budget = period - low_min;
    const wait_max = @min(127, high_budget - high_min, (high_budget - 2) / 2);
    if (min_filter > @min(wait_max, filter_threshold)) return error.InvalidClkConfig;
    const filter = @max(min_filter, @min(filter_threshold, wait_max -| rise_window));
    const wait_min = @min(wait_max, rise_window + filter);
    const wait_floor = @max(wait_min, period -| (512 + 511));
    if (wait_floor > wait_max) return error.InvalidClkConfig;

    const preferred_low = @max(low_min, preferred_low_cycles(period, bus_freq));
    const wait_high = std.math.clamp(preferred_wait_cycles(period, preferred_low), wait_floor, wait_max);
    const low_max = @min(512, period - wait_high - @max(high_min, wait_high + 2));
    const low_floor = @max(low_min, period -| (wait_high + 511));
    return .{
        .period = period,
        .low = std.math.clamp(preferred_low, low_floor, low_max),
        .wait_high = wait_high,
        .filter = @intCast(filter),
    };
}

test "C3 timing respects empirical rate margin, I2C minima and APB hold limit" {
    for ([_]u32{ 10_000_000, 20_000_000, 40_000_000, 80_000_000 }) |apb| {
        for ([_]u32{ 1_000, 10_000, 80_000, 100_000, 400_000, 1_000_000 }) |frequency| {
            const timing = try calculate_timing(SOURCE_CLK_FREQ, apb, frequency, .legacy);
            const period = @as(u64, timing.low) + timing.high + timing.wait_high + 3;
            const divider = @as(u64, timing.divider) + 1;
            try std.testing.expect(SOURCE_CLK_FREQ <= divider * (period - 2) * frequency);
            const min_low_ns: u64 = if (frequency <= 100_000) 4700 else if (frequency <= 400_000) 1300 else 500;
            const min_high_ns: u64 = if (frequency <= 100_000) 4000 else if (frequency <= 400_000) 600 else 260;
            try std.testing.expect((@as(u64, timing.low) + 1) * divider * 1_000_000_000 >= min_low_ns * SOURCE_CLK_FREQ);
            try std.testing.expect((@as(u64, timing.high) + 1) * divider * 1_000_000_000 >= min_high_ns * SOURCE_CLK_FREQ);
            try std.testing.expect(3 * @as(u64, SOURCE_CLK_FREQ) <= (@as(u64, timing.sda_hold) - 4) * divider * apb);
            try std.testing.expect(timing.wait_high < timing.sda_sample);
            try std.testing.expect(timing.sda_sample < timing.high);
        }
    }
    for ([_]u32{ 0, 1, 2_000_000, std.math.maxInt(u32) }) |frequency|
        try std.testing.expectError(error.InvalidClkConfig, calculate_timing(SOURCE_CLK_FREQ, 80_000_000, frequency, .legacy));
    try std.testing.expectError(error.InvalidClkConfig, calculate_timing(SOURCE_CLK_FREQ, 0, 400_000, .legacy));
    try std.testing.expectError(error.InvalidClkConfig, calculate_timing(SOURCE_CLK_FREQ, 1, 400_000, .legacy));
}

test "H2 nominal wire period matches the bench cycle count" {
    for ([_]u32{ 50_000, 100_000, 400_000 }) |rate| {
        const timing = try calculate_timing(32_000_000, 32_000_000, rate, .h2);
        try std.testing.expectEqual(@as(u8, 0), timing.divider);
        const wire_cycles = @as(u32, timing.low) + timing.high + timing.wait_high + 1;
        try std.testing.expectEqual(32_000_000 / rate, wire_cycles);
        try std.testing.expectEqual(filter_threshold, timing.scl_filter);
    }
}

test "H2 fast-mode plus finds a legal split with spike suppression" {
    const source = 32_000_000;
    for ([_]u32{ 750_000, 800_000, 900_000, 970_000, 1_000_000 }) |rate| {
        _ = try calculate_timing(SOURCE_CLK_FREQ, 40_000_000, rate, .legacy);
        const timing = try calculate_timing(source, source, rate, .h2);
        try std.testing.expectEqual(@as(u8, 0), timing.divider);
        const wire_cycles = @as(u32, timing.low) + timing.high + timing.wait_high + 1;
        try std.testing.expectEqual((source + rate - 1) / rate, wire_cycles);
        try std.testing.expect(@as(u32, timing.low) + 1 >= 16); // 500 ns
        try std.testing.expect(timing.high >= 9); // 260 ns
        try std.testing.expect(timing.wait_high < timing.sda_sample and timing.sda_sample < timing.high);
    }
}

test "H2 rejects requests above the 1 MHz Fast-mode Plus limit" {
    const clock = 32_000_000;
    _ = try calculate_timing(clock, clock, 1_000_000, .h2);
    try std.testing.expectError(error.InvalidClkConfig, calculate_timing(clock, clock, 1_000_001, .h2));
    try std.testing.expectError(error.InvalidClkConfig, calculate_timing(clock, clock, 1_200_000, .h2));
}

const H2_TestLimits = struct {
    low_ns: u64,
    high_ns: u64,
    data_setup_ns: u64,
    data_valid_ns: u64,
    rise_ns: u64,
    spike_ns: u64,
};

// Independent search over the divider, low, wait and filter fields.
fn h2_has_legal_split(source: u32, apb: u32, rate: u32, limits: H2_TestLimits) bool {
    for (1..257) |divider| {
        const tick_ns = @as(u64, divider) * 1_000_000_000;
        const rate_divider = @as(u64, divider) * rate;
        const wire = (@as(u64, source) + rate_divider - 1) / rate_divider;
        if (wire <= 20 or wire > 1150 or source <= 20 * rate_divider) continue;
        const hold = 4 + (3 * @as(u64, source) + @as(u64, divider) * apb - 1) /
            (@as(u64, divider) * apb);
        if ((hold + 1) * tick_ns + limits.rise_ns * source > limits.data_valid_ns * source) continue;
        for (0..512) |low| {
            if (low + 1 >= wire) break;
            if ((low + 1) * tick_ns < limits.low_ns * source) continue;
            if (hold >= low or (low - hold) * tick_ns < limits.data_setup_ns * source) continue;
            for (0..128) |wait| {
                if (low + wait + 1 >= wire) break;
                for (0..8) |filter| {
                    if (filter * tick_ns < limits.spike_ns * source) continue;
                    if (filter > wait) continue;
                    if (filter == 7 and (wait + 1 - filter) * tick_ns < limits.rise_ns * source) continue;
                    const high = wire - low - wait - 1;
                    if (high < wait + 2 or high > 511) continue;
                    if (high * tick_ns >= limits.high_ns * source) return true;
                }
            }
        }
    }
    return false;
}

test "H2 timing grid preserves feasible base rates and meets bus timing limits" {
    const source = 32_000_000;
    const rates = [_]u32{
        174,     190,       1_000,   35_700,  38_324,  50_000,  59_926,  80_000,  100_000, 100_001,
        150_000, 160_000,   200_000, 300_000, 400_000, 400_001, 500_000, 750_000, 800_000, 969_697,
        970_000, 1_000_000,
    };
    for ([_]u32{ 1, 2, 4, 8, 10, 12, 16, 19, 20, 24, 32, 40, 48, 80 }) |apb_mhz| {
        const apb = apb_mhz * 1_000_000;
        for (0..rates.len + 1024) |i| {
            const rate = if (i < rates.len) rates[i] else 174 + @as(u32, @intCast(i - rates.len)) * 977;
            errdefer std.debug.print("H2 timing at {d} Hz with APB {d} Hz\n", .{ rate, apb });
            const limits: H2_TestLimits = if (rate <= 100_000)
                .{ .low_ns = 4700, .high_ns = 4000, .data_setup_ns = 250, .data_valid_ns = 3450, .rise_ns = 1000, .spike_ns = 0 }
            else if (rate <= 400_000)
                .{ .low_ns = 1300, .high_ns = 600, .data_setup_ns = 100, .data_valid_ns = 900, .rise_ns = 300, .spike_ns = 50 }
            else
                .{ .low_ns = 500, .high_ns = 260, .data_setup_ns = 50, .data_valid_ns = 450, .rise_ns = 120, .spike_ns = 50 };

            const base_accepted = (calculate_timing(SOURCE_CLK_FREQ, apb, rate, .legacy) catch null) != null or
                (calculate_timing(source, apb, rate, .legacy) catch null) != null;
            const timing = calculate_timing(source, apb, rate, .h2) catch {
                if (base_accepted) try std.testing.expect(!h2_has_legal_split(source, apb, rate, limits));
                continue;
            };

            const divider = @as(u64, timing.divider) + 1;
            const tick_ns = divider * 1_000_000_000;
            const wire = @as(u64, timing.low) + timing.high + timing.wait_high + 1;
            try std.testing.expectEqual(ceil_div(source, divider * rate), wire);
            try std.testing.expect(wire > 20);
            try std.testing.expect(timing.scl_filter <= 7);
            try std.testing.expect(@as(u64, timing.scl_filter) * tick_ns >= limits.spike_ns * source);
            try std.testing.expect(@as(u64, filter_threshold) * tick_ns >= limits.spike_ns * source);
            try std.testing.expect(timing.scl_filter <= timing.wait_high);
            if (timing.scl_filter == filter_threshold)
                try std.testing.expect((@as(u64, timing.wait_high) + 1 - timing.scl_filter) * tick_ns >= limits.rise_ns * source);
            try std.testing.expect((@as(u64, timing.low) + 1) * tick_ns >= limits.low_ns * source);
            try std.testing.expect(@as(u64, timing.high) * tick_ns >= limits.high_ns * source);
            // The common setup register covers START, repeated START, STOP
            // and the bus-free interval. tLOW is at least their minima.
            try std.testing.expect((@as(u64, timing.setup) + 1) * tick_ns >= limits.low_ns * source);
            try std.testing.expect(timing.sda_hold < timing.low);
            try std.testing.expect(@as(u64, timing.low - timing.sda_hold) * tick_ns >= limits.data_setup_ns * source);
            // The bus data-hold minimum is zero. Also check the stricter
            // controller hold bound for synchronization with APB.
            try std.testing.expect(timing.sda_hold >= 4);
            try std.testing.expect(3 * @as(u64, source) <= @as(u64, timing.sda_hold - 4) * divider * apb);
            const hold_ns_scaled = (@as(u64, timing.sda_hold) + 1) * tick_ns;
            const latest_valid = hold_ns_scaled + limits.rise_ns * source;
            try std.testing.expect(latest_valid <= limits.data_valid_ns * source);
            try std.testing.expect(latest_valid + limits.data_setup_ns * source <= (@as(u64, timing.low) + 1) * tick_ns);
            try std.testing.expect(@as(u32, timing.sda_hold) + timing.setup > filter_threshold + 3);
            try std.testing.expect(timing.wait_high < timing.sda_sample and timing.sda_sample < timing.high);
            try std.testing.expect(timing.sda_sample < @as(u32, timing.wait_high) + 2 * @as(u32, timing.setup));
        }
    }
}

test "H2 reserves the default-filter rise window and keeps reduced-filter spike suppression" {
    const source = 32_000_000;
    for ([_]u32{ 59_926, 200_000 }, [_]u32{ 1000, 300 }) |rate, rise_ns| {
        const timing = try calculate_timing(source, source, rate, .h2);
        try std.testing.expectEqual(filter_threshold, timing.scl_filter);
        const tick_ns = (@as(u64, timing.divider) + 1) * 1_000_000_000;
        try std.testing.expect((@as(u64, timing.wait_high) + 1 - timing.scl_filter) * tick_ns >= @as(u64, rise_ns) * source);
    }
    const timing = try calculate_timing(source, 24_000_000, 969_697, .h2);
    try std.testing.expect(timing.scl_filter < filter_threshold);
    const tick_ns = (@as(u64, timing.divider) + 1) * 1_000_000_000;
    try std.testing.expect(@as(u64, timing.scl_filter) * tick_ns >= 50 * source);
}

test "H2 rejects Fast-mode Plus when APB synchronization exhausts the SDA deadline" {
    const source = 32_000_000;
    try std.testing.expectError(error.InvalidClkConfig, calculate_timing(source, 8_000_000, 969_697, .h2));
    try std.testing.expectError(error.InvalidClkConfig, calculate_timing(source, 8_000_000, 1_000_000, .h2));
    try std.testing.expectError(error.InvalidClkConfig, calculate_timing(source, 19_000_000, 1_000_000, .h2));
    _ = try calculate_timing(source, 20_000_000, 1_000_000, .h2);
}

test "H2 1 MHz transfer uses a shorter SCL filter than bus clear" {
    const transfer = try calculate_timing(32_000_000, 32_000_000, 1_000_000, .h2);
    const recovery = try calculate_timing(32_000_000, 32_000_000, 100_000, .h2);
    try std.testing.expect(transfer.scl_filter >= 2 and transfer.scl_filter < filter_threshold);
    try std.testing.expectEqual(filter_threshold, recovery.scl_filter);
}

const Opcode = enum(u4) {
    RSTART = 6,
    WRITE = 1,
    READ = 3,
    STOP = 2,
    END = 4,
};

pub const Command = union(enum) {
    start,
    stop,
    end,
    write: struct {
        /// Expected ACK value for transmitter
        ack_exp: Ack,
        /// Enable ACK checking
        ack_check_en: bool,
        /// Data length in bytes (1-255)
        length: u8,
    },
    read: struct {
        /// ACK value to send after byte received
        ack_value: Ack,
        /// Data length in bytes (1-255)
        length: u8,
    },

    /// Convert command to register value
    pub fn to_value(self: Command) u14 {
        var cmd: u14 = 0;

        switch (self) {
            .start, .stop, .end => {
                cmd = 0;
            },
            .write => |write| {
                cmd = @as(u14, write.length);
            },
            .read => |read| {
                cmd = @as(u14, read.length);
            },
        }

        // Set opcode
        const opcode: Opcode = switch (self) {
            .start => .RSTART,
            .stop => .STOP,
            .end => .END,
            .write => .WRITE,
            .read => .READ,
        };
        cmd |= @as(u14, @backingInt(opcode)) << 11;

        // Set ack_check_en bit
        if (self == .write and self.write.ack_check_en) {
            cmd |= 1 << 8;
        }

        // Set ack_exp bit
        const ack_exp = if (self == .write) self.write.ack_exp else .nack;
        if (ack_exp == .nack) {
            cmd |= 1 << 9;
        }

        // Set ack_value bit
        const ack_value = if (self == .read) self.read.ack_value else .nack;
        if (ack_value == .nack) {
            cmd |= 1 << 10;
        }

        return cmd;
    }
};

// Splitting trailing ACK reads is an implementation choice, not a TRM rule:
// ESP32-C3 TRM v1.4 section 28.5.8 step 17 permits a single READ M; END.
// Never encode byte_num = 0 (section 28.4.9).
pub fn read_commands(length: u8, will_continue: bool) [4]?Command {
    std.debug.assert(length > 0);
    var commands: [4]?Command = @splat(null);
    const ack_length = if (will_continue) length else length - 1;
    const tail = @min(ack_length, if (will_continue) @as(u8, 2) else 1);
    var idx: usize = 0;
    if (ack_length > tail) {
        commands[idx] = .{ .read = .{ .ack_value = .ack, .length = ack_length - tail } };
        idx += 1;
    }
    for (0..tail) |_| {
        commands[idx] = .{ .read = .{ .ack_value = .ack, .length = 1 } };
        idx += 1;
    }
    if (!will_continue)
        commands[idx] = .{ .read = .{ .ack_value = .nack, .length = 1 } };
    return commands;
}

test "READ commands have nonzero byte counts across FIFO and slice boundaries" {
    for (1..33) |length| {
        for ([_]bool{ false, true }) |continues| {
            var total: usize = 0;
            var nacks: usize = 0;
            for (read_commands(@intCast(length), continues)) |command| {
                if (command) |cmd| {
                    try std.testing.expect(cmd.read.length > 0);
                    total += cmd.read.length;
                    if (cmd.read.ack_value == .nack) nacks += 1;
                }
            }
            try std.testing.expectEqual(length, total);
            try std.testing.expectEqual(@as(usize, if (continues) 0 else 1), nacks);
        }
    }
}

const Ack = enum(u1) {
    ack = 0,
    nack = 1,
};
