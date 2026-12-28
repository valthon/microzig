const std = @import("std");
const microzig = @import("microzig");
const peripherals = microzig.chip.peripherals;
const compatibility = @import("compatibility.zig");
const h2_clocks = @import("clocks/esp32_h2.zig");
const rtos = @import("rtos.zig");
const systimer = @import("systimer.zig");
const time = @import("time.zig");
const shared = @import("shared-registers");

/// Reads a hardware RNG word. On C3 this also enables RC_FAST as an entropy source.
/// CK8M_FORCE_PU keeps RC_FAST on through Light-sleep and Deep-sleep
/// (ESP32-C3 TRM v1.4 section 9.3, xpd_rc_oscilator). Per section 24.4, an ADC source is
/// recommended as well for maximum entropy; RC_FAST alone does not guarantee that.
/// On C6, TRM v1.2 §26.4 requires an active SAR ADC or radio ADC for true
/// randomness. This function does not enable an ADC; without one C6 returns
/// pseudo-random values. Do not use that configuration for cryptography.
/// On H2, see ESP-IDF v6.1.1 bootloader_random_esp32h2.c. The caller must
/// enable an ADC entropy source for cryptographic use.
/// Requires HAL initialization and the monotonic system timer (all chips).
/// On H2, call from foreground/task context with interrupts enabled. Defer interrupt
/// requests to a task. RTOS callers wait for each word in FIFO order.
/// With H2 BLE enabled, the caller yields and retries if the controller keeps winning the spacing wait.
/// C3 TRM v1.4 §24.3 caps reads at 1 MHz.
/// S31 uses the C6 spacing model in foreground and interrupt context. S31
/// retries health faults after reset and startup qualification, then panics.
/// ESP-IDF v6.1.1 esp_random does not check the S31 TRNG health flags.
pub fn random_u32() u32 {
    @import("primary_guard.zig").require_primary();
    if (compatibility.chip == .esp32_h2) return random_h2(H2_Sampler{});
    return random_spaced(SpacedSampler{});
}

/// The low 32 bits of SYSTIMER unit 0 at the last C3/C6/S31 RNG read or clock-gate
/// change, by any caller. Written only under the mask. A 32-bit word, because
/// the spin reads it unmasked while the BLE hook may write it from an
/// interrupt: an aligned 32-bit load cannot tear. It wraps every 268 s at
/// 16 MHz, which can only make an old stamp look recent: one extra wait.
var last_read_ticks: u32 = 0;

/// C6 TRM v1.2 §26.3 and C3 TRM v1.4 §24.3 advise at most 1 MHz with SAR ADC
/// noise (5 MHz with the radio ADC); keep the stricter 1 us, plus one tick for
/// the phase of the first sampled tick. IDF's hw_random.c spaces reads by its
/// own test rate instead, which is not a TRM rule.
fn c3c6_spacing() u32 {
    return @intCast(systimer.ticks_per_us() + 1);
}

/// Spin unmasked until the spacing since the last read by any caller has
/// passed, then in one short masked step: the LP guard, the clock-gate test
/// (a modify restamps and spins again), the spacing recheck, the read and the
/// stamp. A nested reader between the spin and the mask sends the caller back
/// to the spin, so no two reads are closer than the spacing.
fn random_spaced(sampler: anytype) u32 {
    const spacing = c3c6_spacing();
    while (true) {
        while (sampler.now_ticks() -% @atomicLoad(u32, sampler.stamp(), .monotonic) < spacing) {}
        const cs = sampler.enter_critical_section();
        defer cs.leave();
        sampler.guard();
        if (sampler.gate_closed()) |forcing_on| {
            sampler.open_gate();
            // C3 TRM sections 24.4 and 9.8 specify no direct-enable settling
            // interval. Allow 50 us when first forcing RC_FAST on; this is a
            // software startup allowance, not a TRM minimum.
            if (forcing_on) sampler.settle();
            @atomicStore(u32, sampler.stamp(), sampler.now_ticks(), .monotonic);
            continue;
        }
        const now = sampler.now_ticks();
        if (now -% @atomicLoad(u32, sampler.stamp(), .monotonic) < spacing) continue;
        const value = sampler.read_data();
        // S31 recovery may have spent milliseconds qualifying the source.
        const stamp = if (comptime @TypeOf(sampler) == SpacedSampler)
            (if (compatibility.chip == .esp32_s31) sampler.now_ticks() else now)
        else
            now;
        @atomicStore(u32, sampler.stamp(), stamp, .monotonic);
        return value;
    }
}

// Written once during HAL startup and read by the board self-test.
var s31_startup_us: u32 = 0;

pub fn s31_startup_result() u32 {
    @import("primary_guard.zig").require_primary();
    return s31_startup_us;
}

fn s31_healthy() bool {
    const trng = peripherals.TRNG;
    return trng.INT_RAW.read().ERROR_INT_RAW == 0 and
        trng.DEBUG_CONF.read().HEALTH_TEST_ERROR_CODE == 0;
}

/// ESP32-S31 TRM pre-release v0.2 §20.5; IDF v6.1.1 hal/esp32s31/include/hal/rng_ll.h.
fn s31_start() error{HealthFault}!void {
    const clock = &peripherals.LP_PERICLKRST.RNG_CTRL;
    const trng = peripherals.TRNG;
    clock.modify(.{ .LP_RNG_CLK_EN = 1 });
    trng.DATE.modify(.{ .CLK_EN = 1 });
    clock.modify(.{ .LP_RNG_RST_EN = 1 });
    clock.modify(.{ .LP_RNG_RST_EN = 0 });
    trng.CONF.modify(.{
        .NOISE_SOURCE_SEL = 1 << 4,
        .NOISE_POS_SEL = 1 << 4,
        .REPETITION_VALUE_C = 0x1f,
        .ADPATIVE_VALUE_C = 0x12,
    });
    trng.DEBUG_CONF.modify(.{ .STARTUP_TEST_LIMIT = 1024, .HEALTH_TEST_BYPASS = 0 });
    trng.CONF.modify(.{ .RANDOM_OUTPUT_MODE = 1, .NOISE_CRC_EN = 1, .SAMPLE_ENABLE = 1 });
    trng.DEBUG_CONF.modify(.{ .STARTUP_TEST_START = 1 });

    const unit = systimer.unit(0);
    const begin = unit.try_read() catch @panic("S31 TRNG startup timer unavailable");
    trng.SW_READ_ST.write(.{ .SW_RANDOM_REQ = 1 });
    while (true) {
        const now = unit.try_read() catch @panic("S31 TRNG startup timer unavailable");
        const elapsed = now -% begin;
        const valid = trng.SW_READ_ST.read().SW_DATA_VALID != 0;
        switch (s31_qualification(s31_healthy(), valid, elapsed, 10_000 * systimer.ticks_per_us())) {
            .waiting => continue,
            .health_error => return error.HealthFault,
            .timeout => @panic("S31 TRNG startup qualification timed out"),
            .qualified => {
                s31_startup_us = @intCast(elapsed / systimer.ticks_per_us());
                return;
            },
        }
    }
}

const S31_Registers = struct {
    fn start() error{HealthFault}!void {
        try s31_start();
        // Every retry read still observes the sampler's minimum spacing.
        time.sleep_us(2);
    }
    fn record_fault() void {
        s31_record_fault();
    }
    fn record_recovery() void {
        s31_recoveries +|= 1;
    }

    fn healthy() bool {
        return s31_healthy();
    }

    fn data() u32 {
        return peripherals.TRNG.CRC_SYNC_DATA.read().SW_CRC_RANDOM_DATA_SYNC;
    }
};

// Two resets per entry, shared by startup faults and read faults.
const s31_restart_limit = 2;
var s31_recoveries: u32 = 0;
var s31_last_error_code: u32 = 0;
var s31_last_error_flag: u32 = 0;

pub fn s31_recovery_result() struct { recoveries: u32, last_error_code: u32 } {
    @import("primary_guard.zig").require_primary();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return .{ .recoveries = s31_recoveries, .last_error_code = s31_last_error_code };
}

fn s31_record_fault() void {
    s31_last_error_code = peripherals.TRNG.DEBUG_CONF.read().HEALTH_TEST_ERROR_CODE;
    s31_last_error_flag = peripherals.TRNG.INT_RAW.read().ERROR_INT_RAW;
}

fn s31_panic() noreturn {
    std.debug.panic("S31 TRNG health test failed: HEALTH_TEST_ERROR_CODE={d} INT_RAW.ERROR_INT_RAW={d}", .{ s31_last_error_code, s31_last_error_flag });
}

// The same budget covers faults while qualifying and faults on retried words.
fn s31_attempt(comptime Source: type, startup: bool) error{HealthFault}!u32 {
    var restarts: usize = 0;
    var start = startup;
    while (true) {
        const qualified = if (start) blk: {
            Source.start() catch break :blk false;
            break :blk true;
        } else true;
        if (qualified and Source.healthy()) {
            const word = Source.data();
            if (Source.healthy()) return word;
        }
        Source.record_fault();
        if (restarts == s31_restart_limit) return error.HealthFault;
        restarts += 1;
        Source.record_recovery();
        start = true;
    }
}

pub fn enable_s31() void {
    @import("primary_guard.zig").require_primary();
    _ = s31_attempt(S31_Registers, true) catch s31_panic();
}

inline fn s31_read(comptime Registers: type) u32 {
    return s31_attempt(Registers, false) catch s31_panic();
}

test "S31 faults discard words and bound startup and read recovery" {
    const Model = struct {
        var faults: usize = 0;
        var starts: usize = 0;
        var reads: usize = 0;
        var recoveries: usize = 0;
        var startup_fault = false;
        fn start() error{HealthFault}!void {
            starts += 1;
            if (startup_fault) return error.HealthFault;
        }
        fn healthy() bool {
            // Fault only after the affected data read.
            return reads == 0 or reads > faults;
        }
        fn data() u32 {
            reads += 1;
            return if (reads <= faults) 0xdead else 42;
        }
        fn record_fault() void {}
        fn record_recovery() void {
            recoveries += 1;
            // Reset clears health state, but the next read can fail again.
            reads = 0;
            if (faults != 99 and faults != 0) faults -= 1;
        }
    };
    Model.faults = 1;
    try std.testing.expectEqual(42, try s31_attempt(Model, false));
    try std.testing.expectEqual(1, Model.starts);
    try std.testing.expectEqual(1, Model.recoveries);
    Model.faults = 99;
    Model.reads = 0;
    Model.starts = 0;
    Model.recoveries = 0;
    try std.testing.expectError(error.HealthFault, s31_attempt(Model, false));
    try std.testing.expectEqual(s31_restart_limit, Model.starts);
    Model.startup_fault = true;
    Model.starts = 0;
    try std.testing.expectError(error.HealthFault, s31_attempt(Model, true));
    try std.testing.expectEqual(s31_restart_limit + 1, Model.starts);
}

const S31_Qualification = enum { waiting, qualified, health_error, timeout };

fn s31_qualification(healthy: bool, data_valid: bool, elapsed: u52, bound: u52) S31_Qualification {
    if (!healthy) return .health_error;
    if (elapsed >= bound) return .timeout;
    if (data_valid) return .qualified;
    return .waiting;
}

test "S31 TRNG startup requires healthy valid data within the bound" {
    const bound = 10_000;
    try std.testing.expectEqual(S31_Qualification.waiting, s31_qualification(true, false, 0, bound));
    try std.testing.expectEqual(S31_Qualification.qualified, s31_qualification(true, true, bound - 1, bound));
    try std.testing.expectEqual(S31_Qualification.timeout, s31_qualification(true, false, bound, bound));
    try std.testing.expectEqual(S31_Qualification.timeout, s31_qualification(true, true, bound, bound));
    try std.testing.expectEqual(S31_Qualification.health_error, s31_qualification(false, true, bound - 1, bound));
}

/// C3 TRM sections 24.4 and 9.8, RTC_CNTL_CLK_CONF_REG. The SVD uses CK8M names
/// for FOSC; DIG_CLK8M_EN is the TRM's DIG_FOSC_EN (bit 10), clear at reset and
/// left clear by light sleep (sleep.zig). CK8M_FORCE_PU keeps RC_FAST on through
/// Light-sleep and Deep-sleep (C3 TRM v1.4 section 9.3, xpd_rc_oscilator).
const c3_gate_open = .{ .ENB_CK8M = 0, .CK8M_FORCE_PD = 0, .CK8M_FORCE_PU = 1, .DIG_CLK8M_EN = 1 };
/// C6 TRM v1.2 §8.4, LP_CLKRST_LP_CLK_PO_EN_REG; both gates are open from reset.
/// RC_FAST stays powered in active mode; this ungates its LP output and the RNG
/// clock. ADC entropy remains the caller's responsibility.
const c6_gate_open = .{ .FOSC_OEN = 1, .RNG_OEN = 1 };

/// Whether any field the gate modify writes differs from its target, so the
/// test is false exactly when the modify would change nothing.
inline fn gate_differs(value: anytype, comptime target: anytype) bool {
    inline for (@typeInfo(@TypeOf(target)).@"struct".field_names) |name| {
        if (@field(value, name) != @field(target, name)) return true;
    }
    return false;
}

inline fn c3_gate_closed(clock: anytype) ?bool {
    if (!gate_differs(clock, c3_gate_open)) return null;
    // The 50 us allowance keys on the three oscillator fields.
    return clock.ENB_CK8M != 0 or clock.CK8M_FORCE_PD != 0 or clock.CK8M_FORCE_PU == 0;
}

inline fn c6_gate_closed(gates: anytype) ?bool {
    return if (gate_differs(gates, c6_gate_open)) false else null;
}

/// The site of the masked sections of a word, for `interrupt.critical_sections`.
pub const CriticalSectionSite = enum { entropy_word };

const WordSections = microzig.interrupt.critical_sections(CriticalSectionSite.entropy_word);
const WordSection = @TypeOf(WordSections.enter_critical_section());

const SpacedSampler = struct {
    inline fn enter_critical_section(_: SpacedSampler) WordSection {
        return WordSections.enter_critical_section();
    }

    inline fn guard(_: SpacedSampler) void {
        if (compatibility.chip == .esp32_c6) guard_c6_rng();
    }

    inline fn stamp(_: SpacedSampler) *u32 {
        return &last_read_ticks;
    }

    fn now_ticks(_: SpacedSampler) u32 {
        return @truncate(systimer.unit(0).read());
    }

    /// For RAM code: an inlined snapshot that can time out.
    inline fn try_now_ticks(_: SpacedSampler) error{Timeout}!u32 {
        return @truncate(try systimer.Unit.unit0.try_read_resident());
    }

    /// Null when every field the gate modify writes already holds its value;
    /// otherwise whether C3 is first forcing RC_FAST on.
    inline fn gate_closed(_: SpacedSampler) ?bool {
        return switch (compatibility.chip) {
            .esp32_c3 => c3_gate_closed(peripherals.RTC_CNTL.CLK_CONF.read()),
            .esp32_c6 => c6_gate_closed(peripherals.LP_CLKRST.LP_CLK_PO_EN.read()),
            .esp32_s31 => null,
            .esp32_p4 => @compileError("hal.rng is not ported to ESP32-P4"),
            .esp32_h2 => unreachable,
        };
    }

    inline fn open_gate(_: SpacedSampler) void {
        switch (compatibility.chip) {
            .esp32_c3 => peripherals.RTC_CNTL.CLK_CONF.modify(c3_gate_open),
            .esp32_c6 => peripherals.LP_CLKRST.LP_CLK_PO_EN.modify(c6_gate_open),
            .esp32_h2, .esp32_s31 => unreachable,
            .esp32_p4 => @compileError("hal.rng is not ported to ESP32-P4"),
        }
    }

    fn settle(_: SpacedSampler) void {
        time.sleep_us(50);
    }

    inline fn read_data(_: SpacedSampler) u32 {
        if (compatibility.chip == .esp32_s31) return s31_read(S31_Registers);
        return peripherals.RNG.DATA;
    }
};

const H2_Sample = struct {
    // SYSTIMER has 52 bits at 16 ticks/us. Use its native rollover in microseconds.
    at: u48,
    clock_generation: u32,
};

const SampleTickets = struct {
    next: u32 = 0,
    serving: u32 = 0,

    fn take(tickets: *SampleTickets) u32 {
        return @atomicRmw(u32, &tickets.next, .Add, 1, .monotonic);
    }

    fn is_served(tickets: *const SampleTickets, ticket: u32) bool {
        return @atomicLoad(u32, &tickets.serving, .acquire) == ticket;
    }

    fn release(tickets: *SampleTickets, ticket: u32) void {
        @atomicStore(u32, &tickets.serving, ticket +% 1, .release);
    }
};

fn random_h2(sampler: anytype) u32 {
    const tickets = sampler.ticket_queue();
    const ticket = tickets.take();
    defer tickets.release(ticket);
    // The RTOS self-test synchronizes at reservation, before the owner can
    // sample and before a queued caller can sleep. Other builds omit the hook.
    const root = @import("root");
    if (@hasDecl(root, "h2_rng_selftest_ticket"))
        root.h2_rng_selftest_ticket(tickets.is_served(ticket));
    while (!tickets.is_served(ticket)) sampler.wait_for_turn();
    if (comptime (@TypeOf(sampler) == H2_Sampler or @TypeOf(sampler) == Checked_H2_Sampler) and shared_with_ble())
        return sample_h2_with_hook(sampler, &H2_Sampler.last) catch @panic("H2 RNG: sampling timed out");
    return sample_h2(sampler);
}

fn sample_h2(sampler: anytype) u32 {
    const last = sampler.last_sample();
    const clocks_started = enabled: {
        const cs = sampler.enter_critical_section();
        defer cs.leave();
        break :enabled sampler.enable_clocks();
    };
    const generation = sampler.clock_generation();
    const apb_hz = sampler.apb_hz();
    const previous = if (clocks_started) null else last;
    const start = if (previous) |sample| sample.at else sampler.now_us();

    // ESP-IDF v6.1.1 esp_hw_support/hw_random.c uses 1536 APB cycles.
    // Keep the 50 us RC_FAST startup allowance (rtc_clk_8m_enable) and pad
    // by 1 us for the truncated timestamp.
    const slow_delay = 1537;
    var delay = @max(50, (1_536_000_000 + apb_hz - 1) / apb_hz) + 1;
    if (previous) |sample| {
        if (sample.clock_generation != generation) delay = slow_delay;
    }
    const value, const sampled_generation = while (true) {
        sampler.wait_spacing(start, delay);
        const cs = sampler.enter_critical_section();
        defer cs.leave();
        const current_generation = sampler.clock_generation();
        if (delay == slow_delay or generation == current_generation)
            break .{ sampler.sample(), current_generation };
        // The rate changed during the interval. The slowest supported APB
        // rate bounds the whole interval, even if the clock changes again.
        delay = slow_delay;
    };

    // Capture after the read so the timestamp is conservative. The current
    // ticket keeps other callers out while SYSTIMER polling runs unmasked.
    const at = sampler.now_us();
    const cs = sampler.enter_critical_section();
    defer cs.leave();
    sampler.publish_sample(.{ .at = at, .clock_generation = sampled_generation });
    return value;
}

const H2_Sampler = struct {
    var tickets: SampleTickets = .{};
    // All H2 RNG APIs use this history. BLE images need tick precision
    // to share it between the task sampler and the interrupt hook.
    var last: if (shared_with_ble()) ?SharedSample else ?H2_Sample = null;

    fn ticket_queue(_: H2_Sampler) *SampleTickets {
        return &tickets;
    }

    fn wait_for_turn(_: H2_Sampler) void {
        // Without a scheduler there is only one foreground caller. Sleep
        // rather than reschedule so even a lower-priority owner can run.
        std.debug.assert(rtos.is_initialized());
        rtos.sleep(.from_ticks(1));
    }

    fn yield_after_contention(_: H2_Sampler) void {
        // Before scheduler initialization the foreground retries with interrupts enabled.
        if (rtos.is_initialized()) rtos.sleep(.from_ticks(1));
    }

    fn last_sample(_: H2_Sampler) ?H2_Sample {
        return last;
    }

    fn publish_sample(_: H2_Sampler, sample_time: H2_Sample) void {
        last = sample_time;
    }

    fn enter_critical_section(_: H2_Sampler) WordSection {
        return WordSections.enter_critical_section();
    }

    fn enable_clocks(_: H2_Sampler) bool {
        // ESP-IDF v6.1.1 esp_hal_clock/esp32h2/include/hal/clk_tree_ll.h
        // powers RC_FAST through the PMU. lp_clkrst_reg.h defines the gates.
        const gates = peripherals.LP_CLKRST.LP_CLK_PO_EN.read();
        if (gates.FOSC_OEN != 0 and gates.RNG_OEN != 0 and
            peripherals.PMU.HP_SLEEP_LP_CK_POWER.read().HP_SLEEP_XPD_FOSC_CLK != 0 and
            peripherals.LP_PERI.CLK_EN.read().RNG_CK_EN != 0)
            return false;

        shared.modify(&peripherals.PMU.HP_SLEEP_LP_CK_POWER, .{ .HP_SLEEP_XPD_FOSC_CLK = 1 });
        shared.modify(&peripherals.LP_CLKRST.LP_CLK_PO_EN, .{ .FOSC_OEN = 1, .RNG_OEN = 1 });
        shared.modify(&peripherals.LP_PERI.CLK_EN, .{ .RNG_CK_EN = 1 });
        return true;
    }

    fn clock_generation(_: H2_Sampler) u32 {
        return h2_clocks.bus_clock_generation();
    }

    fn apb_hz(_: H2_Sampler) u32 {
        return if (h2_clocks.read_frequencies()) |freq|
            freq.apb_clk_freq
        else
            // Slowest supported APB configuration: H2 TRM v1.2 §§7.2.3–7.2.4.
            1_000_000;
    }

    fn now_us(_: H2_Sampler) u48 {
        const ticks = systimer.Unit.unit0.try_read() catch @panic("H2 RNG: SYSTIMER snapshot timed out");
        return @intCast(ticks / systimer.ticks_per_us());
    }

    // Inline: the BLE controller's random hook runs in RAM (`random_u32_spaced`). Only BLE
    // images use these two.
    inline fn now_ticks(_: H2_Sampler) error{Timeout}!u52 {
        return systimer.Unit.unit0.try_read_resident();
    }

    fn spacing_timeouts(_: H2_Sampler) u32 {
        return controller_spacing_timeouts;
    }

    inline fn wait_ticks(_: H2_Sampler, start: u52, ticks: u32) error{Timeout}!void {
        return systimer.Unit.unit0.wait_ticks_resident(start, ticks);
    }

    fn wait_spacing(sampler: H2_Sampler, start: u48, duration: u32) void {
        while (sampler.now_us() -% start < duration) {}
    }

    fn sample(_: H2_Sampler) u32 {
        // lpperi_reg.h LPPERI_REG_OFFSET selects the data register by
        // LP_PERI date. The original SVD address reads RNG_CFG on ECO5.
        if (peripherals.LP_PERI.DATE.read().LPPERI_DATE >= 0x2308030)
            return peripherals.LP_RNG_ECO5.DATA.read().RND_DATA;
        return peripherals.LP_PERI.RNG_DATA.read().RND_DATA;
    }
};

/// Fills a buffer one word at a time under the same contract as random_u32().
/// On H2, contention can block between words.
pub fn read(buf: []u8) void {
    @import("primary_guard.zig").require_primary();
    var i: usize = 0;
    while (i < buf.len) : (i += 4) {
        const count = @min(buf.len - i, 4);
        const value = random_u32();
        @memcpy(buf[i .. i + count], std.mem.asBytes(&value)[0..count]);
    }
}

const SamplingModel = struct {
    const Self = @This();
    const rtos_tick_us = 1000;

    now: u48 = 0,
    irq_period: u32 = 80,
    next_irq: u48 = 80,
    irq_pending: bool = false,
    serviced_irqs: u32 = 0,
    delayed_irqs: u32 = 0,
    masked_since: ?u48 = null,
    max_masked_us: u48 = 0,

    tickets: SampleTickets = .{},
    periodic_sampler: bool = false,
    periodic_ticket: ?u32 = null,
    periodic_sample: ?u32 = null,
    sleeps: u32 = 0,
    last: ?H2_Sample = null,
    clocks_running: bool = false,
    frequency: u32 = 32_000_000,
    generation: u32 = 0,
    reconfigure_on_wait: bool = false,

    // Model costs in whole microseconds. These exercise interrupt timing and
    // the single pending bit with nonzero work in every masked scope. They
    // are inputs to the model, not measurements of H2 execution latency.
    const CriticalSection = struct {
        model: *Self,

        fn leave(cs: @This()) void {
            const model = cs.model;
            model.advance_by(1); // Restore the interrupt state.
            model.max_masked_us = @max(model.max_masked_us, model.now - model.masked_since.?);
            model.masked_since = null;
            model.deliver_irq();
        }
    };

    fn deliver_irq(model: *Self) void {
        if (model.irq_pending and model.masked_since == null) {
            model.irq_pending = false;
            model.serviced_irqs += 1;
            // Dispatch the periodic sampler as a task after the ISR. Take its
            // ticket now and retain it until the scheduler next runs the task.
            if (model.periodic_sampler and model.periodic_ticket == null)
                model.periodic_ticket = model.tickets.take();
        }
    }

    fn advance_to(model: *Self, deadline: u48) void {
        std.debug.assert(deadline >= model.now);
        while (model.next_irq <= deadline) : (model.next_irq += model.irq_period) {
            model.now = model.next_irq;
            // H2 TRM v1.2 §§12.4.5, 12.7: the periodic alarm has one pending bit.
            model.irq_pending = true;
            if (model.masked_since != null) model.delayed_irqs += 1;
            model.deliver_irq();
        }
        model.now = deadline;
    }

    fn advance_by(model: *Self, elapsed: u48) void {
        model.advance_to(model.now + elapsed);
    }

    fn run_periodic_task(model: *Self) ?u32 {
        const ticket = model.periodic_ticket orelse return null;
        if (!model.tickets.is_served(ticket)) return null;
        const value = sample_h2(model);
        model.periodic_sample = value;
        model.periodic_ticket = null;
        model.tickets.release(ticket);
        return value;
    }

    fn ticket_queue(model: *Self) *SampleTickets {
        return &model.tickets;
    }

    fn wait_for_turn(model: *Self) void {
        std.debug.assert(model.masked_since == null);
        model.sleeps += 1;
        const wake = (model.now / rtos_tick_us + 1) * rtos_tick_us;
        {
            const cs = model.enter_critical_section();
            defer cs.leave();
            model.advance_by(12); // Insert one sleeper and switch tasks.
        }
        _ = model.run_periodic_task() orelse @panic("queued sampler was overtaken");
        model.advance_to(@max(wake, model.now));
    }

    fn last_sample(model: *Self) ?H2_Sample {
        return model.last;
    }

    fn publish_sample(model: *Self, value: H2_Sample) void {
        std.debug.assert(model.masked_since != null);
        model.advance_by(3); // Timestamp and clock generation stores.
        model.last = value;
    }

    fn enable_clocks(model: *Self) bool {
        std.debug.assert(model.masked_since != null);
        model.advance_by(3); // Check three gate registers.
        if (model.clocks_running) return false;
        model.advance_by(6); // Read and write each gate register.
        model.clocks_running = true;
        return true;
    }

    fn clock_generation(model: *Self) u32 {
        model.advance_by(1);
        return model.generation;
    }

    fn apb_hz(model: *Self) u32 {
        // read_frequencies() masks five register reads and divider decoding.
        const cs = model.enter_critical_section();
        defer cs.leave();
        model.advance_by(9);
        return model.frequency;
    }

    fn enter_critical_section(model: *Self) CriticalSection {
        std.debug.assert(model.masked_since == null);
        model.masked_since = model.now;
        model.advance_by(1);
        return .{ .model = model };
    }

    fn now_us(model: *Self) u48 {
        std.debug.assert(model.masked_since == null);
        model.advance_by(2); // Snapshot the system timer with interrupts enabled.
        return model.now;
    }

    fn wait_spacing(model: *Self, start: u48, duration: u32) void {
        std.debug.assert(model.masked_since == null);
        if (model.reconfigure_on_wait) {
            // The clock was slowed and then restored before the sampler ran again.
            model.generation += 2;
            model.reconfigure_on_wait = false;
        }
        model.advance_to(@max(model.now, start + duration));
    }

    fn sample(model: *Self) u32 {
        std.debug.assert(model.masked_since != null);
        const sampled_at = model.now;
        model.advance_by(2); // Chip revision and RNG data registers.
        return @intCast(sampled_at);
    }
};

test "H2 foreground sampling completes alongside an 80 us periodic sampler" {
    var model: SamplingModel = .{ .periodic_sampler = true };
    model.advance_to(model.next_irq);
    _ = model.run_periodic_task() orelse return error.MissingSample; // Warm the clocks.
    model.advance_to(model.next_irq);
    const first = model.run_periodic_task() orelse return error.MissingSample;
    model.advance_to(model.next_irq);
    const second = model.run_periodic_task() orelse return error.MissingSample;
    try std.testing.expectEqual(@as(u32, 80), second - first);

    const foreground = random_h2(&model);
    const reacquired = random_h2(&model);
    const periodic = model.periodic_sample orelse return error.MissingSample;
    try std.testing.expectEqual(@as(u32, 1), model.sleeps);
    try std.testing.expect(foreground > second and periodic > foreground and reacquired > periodic);
    try std.testing.expect((periodic - foreground) * 32 >= 1536);
    try std.testing.expect((reacquired - periodic) * 32 >= 1536);
}

test "H2 equal-priority owner cannot overtake a queued sampler on repeated reacquisition" {
    var model: SamplingModel = .{
        .tickets = .{ .next = 0xffff_fffe, .serving = 0xffff_fffe },
        .periodic_sampler = true,
        .next_irq = 10_000,
    };
    _ = random_h2(&model);

    for (1..5) |round| {
        // The periodic task reserves its turn while the owner is spacing.
        model.next_irq = model.now + 25;
        const holder_sample = random_h2(&model);
        const waiter = model.periodic_ticket orelse return error.MissingWaiter;
        try std.testing.expect(model.tickets.is_served(waiter));

        // Schedule the old owner first, as the RTOS can do after an
        // equal-priority unlock. Its actual next call must sleep and let the
        // peer sample. A free lock would let this caller sample again first.
        model.next_irq = model.now + 10_000;
        const reacquired = random_h2(&model);
        try std.testing.expectEqual(@as(u32, @intCast(round)), model.sleeps);
        const peer_sample = model.periodic_sample orelse return error.MissingSample;
        try std.testing.expect(holder_sample < peer_sample and peer_sample < reacquired);
    }
}

test "H2 repeated 1 MHz APB samples preserve all 1 ms RTOS ticks" {
    var model: SamplingModel = .{
        .frequency = 1_000_000,
        .irq_period = SamplingModel.rtos_tick_us,
        .next_irq = SamplingModel.rtos_tick_us,
    };
    // Force a contended call and start its scheduler section across a tick
    // boundary. The queued peer also exercises the cold-clock path.
    model.periodic_ticket = model.tickets.take();
    model.advance_to(998);
    var previous = random_h2(&model);
    for (0..31) |_| {
        const next = random_h2(&model);
        try std.testing.expect(next - previous >= 1536);
        previous = next;
    }
    try std.testing.expectEqual(@as(u32, 1), model.sleeps);
    try std.testing.expect(model.delayed_irqs > 0);
    try std.testing.expectEqual(model.now / model.irq_period, model.serviced_irqs);
    try std.testing.expectEqual(@as(u48, 14), model.max_masked_us);
}

test "H2 clock changes during or between samples use the minimum APB rate" {
    var model: SamplingModel = .{};
    _ = random_h2(&model);
    const first_at = model.last.?.at;
    model.reconfigure_on_wait = true;
    const second = random_h2(&model);
    try std.testing.expectEqual(first_at + 1537 + 2, second);
    const second_at = model.last.?.at;
    model.generation += 2;
    try std.testing.expectEqual(second_at + 1537 + 2, random_h2(&model));
}

// At 16 MHz, IDF v6.1.1 esp_hw_support/hw_random.c's 1536 APB cycles
// take 96 us. Budget at most 100 us for this wait (one tenth of the port's
// default 1 ms RTOS tick in rtos.Options), with clock/read overhead separate.
pub const h2_ble_min_apb_hz = 16_000_000;
const h2_apb_spacing = 1536;

fn shared_with_ble() bool {
    return compatibility.chip == .esp32_h2 and microzig.options.hal.radio.radios.ble;
}

const SharedSample = struct {
    at: u52,
    clock_generation: u32,
};

fn spacing_ticks(apb_hz: u32) u32 {
    const numerator = h2_apb_spacing * 1_000_000 * @as(u64, systimer.ticks_per_us());
    // Cover the phase of the initial SYSTIMER tick.
    return @intCast((numerator + apb_hz - 1) / apb_hz + 1);
}

/// Sample in task context for startup or SMP. Controller contention is retried.
/// A hardware timing failure supplies no key material.
pub fn ble_random_u32() error{Timeout}!u32 {
    if (comptime !shared_with_ble()) @compileError("the H2 BLE task RNG requires an ESP32-H2 BLE image");
    const sampler = H2_Sampler{};
    const tickets = sampler.ticket_queue();
    const ticket = tickets.take();
    defer tickets.release(ticket);
    while (!tickets.is_served(ticket)) sampler.wait_for_turn();
    return sample_h2_with_hook(sampler, &H2_Sampler.last);
}

pub fn c6_ble_random_u32() error{Timeout}!u32 {
    if (compatibility.chip != .esp32_c6 or !microzig.options.hal.radio.radios.ble)
        @compileError("the C6 BLE task RNG requires an ESP32-C6 BLE image");
    return sample_c6_ble(false);
}

var controller_spacing_timeouts: u32 = 0;

/// Number of controller hook timing failures, wrapping at 32 bits.
pub fn ble_spacing_timeouts() u32 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return controller_spacing_timeouts;
}

/// The context-free controller hook cannot return an error. On timeout it
/// reads once, updates the diagnostic, and returns without waiting again.
pub fn random_u32_spaced() linksection(".ram_text") u32 {
    if (compatibility.chip != .esp32_h2) return sample_c6_ble(true);
    if (comptime !shared_with_ble()) @compileError("the H2 spaced RNG hook requires BLE");
    return sample_spaced_h2(H2_Sampler{}, &H2_Sampler.last, @import("clocks/esp32_h2_ble.zig").apb_frequency(), &controller_spacing_timeouts);
}

fn sample_c6_ble(comptime controller_hook: bool) linksection(".ram_text") if (controller_hook) u32 else error{Timeout}!u32 {
    return sample_hook(SpacedSampler{}, controller_hook, &controller_spacing_timeouts);
}

/// The C6 BLE read, already masked (controller hook) or masked here (task):
/// the guard, the gate test (a modify restamps), a masked wait until the
/// spacing from the shared stamp, the read and the stamp. At most `spacing`
/// snapshots are waited; on a timeout the hook still reads once and counts
/// it, and the task returns `error.Timeout`.
fn sample_hook(sampler: anytype, comptime controller_hook: bool, timeouts: *u32) linksection(".ram_text") if (controller_hook) u32 else error{Timeout}!u32 {
    const cs = sampler.enter_critical_section();
    defer cs.leave();
    sampler.guard();
    const spacing = c3c6_spacing();
    const spaced: ?u32 = spaced: {
        var now = sampler.try_now_ticks() catch break :spaced null;
        if (sampler.gate_closed() != null) {
            sampler.open_gate();
            // S31 recovery may have spent milliseconds qualifying the source.
            const stamp = if (comptime @TypeOf(sampler) == SpacedSampler)
                (if (compatibility.chip == .esp32_s31) sampler.now_ticks() else now)
            else
                now;
            @atomicStore(u32, sampler.stamp(), stamp, .monotonic);
        }
        const last = @atomicLoad(u32, sampler.stamp(), .monotonic);
        var waited: u32 = 0;
        while (now -% last < spacing) : (waited += 1) {
            if (waited == spacing) break :spaced null;
            now = sampler.try_now_ticks() catch break :spaced null;
        }
        break :spaced now;
    };
    const now = spaced orelse {
        if (!controller_hook) return error.Timeout;
        timeouts.* +%= 1;
        return sampler.read_data();
    };
    const value = sampler.read_data();
    // S31 recovery may have spent milliseconds qualifying the source.
    const stamp = if (comptime @TypeOf(sampler) == SpacedSampler)
        (if (compatibility.chip == .esp32_s31) sampler.now_ticks() else now)
    else
        now;
    @atomicStore(u32, sampler.stamp(), stamp, .monotonic);
    return value;
}

fn sample_spaced_h2(sampler: anytype, latest: *?SharedSample, apb_hz: u32, timeouts: *u32) linksection(".ram_text") u32 {
    const cs = sampler.enter_critical_section();
    defer cs.leave();
    const spaced = spaced: {
        // An absent timestamp after a failed snapshot requires full spacing
        // once the timer is readable again.
        const start = if (latest.*) |last| last.at else sampler.now_ticks() catch break :spaced false;
        sampler.wait_ticks(start, spacing_ticks(apb_hz)) catch break :spaced false;
        break :spaced true;
    };
    const value = sampler.sample();
    if (spaced) {
        if (sampler.now_ticks()) |at| {
            latest.* = .{ .at = at, .clock_generation = sampler.clock_generation() };
            return value;
        } else |_| {}
    }
    latest.* = null;
    timeouts.* +%= 1;
    return value;
}

fn sample_h2_with_hook(sampler: anytype, latest: *?SharedSample) error{Timeout}!u32 {
    while (true) {
        return try_sample_h2_with_hook(sampler, latest) catch |err| switch (err) {
            error.Contended => {
                sampler.yield_after_contention();
                continue;
            },
            error.Timeout => return error.Timeout,
        };
    }
}

fn try_sample_h2_with_hook(sampler: anytype, latest: *?SharedSample) error{ Timeout, Contended }!u32 {
    var cold_start: ?SharedSample = null;
    var observed_timeouts: ?u32 = null;
    // Check under the mask before each wait and after the last one.
    const max_waits = 8;
    for (0..max_waits + 1) |waits| {
        const start, const duration = blk: {
            const cs = sampler.enter_critical_section();
            defer cs.leave();
            const generation = sampler.clock_generation();
            const apb_hz = sampler.apb_hz();
            const timeouts = sampler.spacing_timeouts();
            if (sampler.enable_clocks()) {
                latest.* = null;
                cold_start = null;
            }
            if (latest.* == null and observed_timeouts != timeouts) cold_start = null;
            observed_timeouts = timeouts;
            if (latest.* == null and cold_start == null)
                cold_start = .{ .at = try sampler.now_ticks(), .clock_generation = generation };
            const now = try sampler.now_ticks();

            // A hook may have consumed the accumulated entropy during the
            // task's unmasked wait. Re-read the timestamp and the clock rate
            // together before touching the data register.
            const previous = latest.* orelse cold_start orelse unreachable;
            const start = previous.at;
            const spacing = spacing_ticks(if (previous.clock_generation != generation)
                1_000_000
            else
                apb_hz);
            const duration = if (latest.* == null)
                @max(spacing, 50 * systimer.ticks_per_us() + 1)
            else
                spacing;
            if (now -% start >= duration) {
                const value = sampler.sample();
                // A failed snapshot after this read invalidates the old
                // timestamp, so the next caller must wait full spacing.
                latest.* = null;
                latest.* = .{ .at = try sampler.now_ticks(), .clock_generation = generation };
                return value;
            }
            break :blk .{ start, duration };
        };
        if (waits == max_waits) break;
        try sampler.wait_ticks(start, @intCast(duration));
    }
    return error.Contended;
}

test "H2 task sampling rechecks its deadline when the BLE hook reads RNG" {
    const Model = struct {
        const Self = @This();
        now: u52 = 0,
        masked: bool = false,
        clocks_running: bool = false,
        hook_waits: usize = 0,
        hook_sample: ?u32 = null,
        latest: ?SharedSample = null,
        masked_wait: u52 = 0,
        timeouts: u32 = 0,
        stalled: bool = false,
        samples: usize = 0,
        yields: usize = 0,

        const frequency = h2_ble_min_apb_hz;
        const Section = struct {
            model: *Self,
            fn leave(cs: Section) void {
                cs.model.masked = false;
            }
        };
        fn enter_critical_section(model: *Self) Section {
            std.debug.assert(!model.masked);
            model.masked = true;
            return .{ .model = model };
        }
        fn enable_clocks(model: *Self) bool {
            const was_running = model.clocks_running;
            model.clocks_running = true;
            return !was_running;
        }
        fn clock_generation(_: *Self) u32 {
            return 0;
        }
        fn apb_hz(_: *Self) u32 {
            return frequency;
        }
        fn spacing_timeouts(model: *Self) u32 {
            return model.timeouts;
        }
        fn yield_after_contention(model: *Self) void {
            std.debug.assert(!model.masked);
            model.yields += 1;
        }
        fn now_ticks(model: *Self) error{Timeout}!u52 {
            return model.now;
        }
        fn sample(model: *Self) u32 {
            std.debug.assert(model.masked);
            model.samples += 1;
            return @intCast(model.now);
        }
        fn wait_ticks(model: *Self, start: u52, duration: u32) error{Timeout}!void {
            if (model.stalled) return error.Timeout;
            if (!model.masked and model.hook_waits != 0) {
                model.hook_waits -= 1;
                model.hook_sample = sample_spaced_h2(model, &model.latest, frequency, &model.timeouts);
            }
            const remaining = duration -| (model.now -% start);
            if (model.masked) model.masked_wait += remaining;
            model.now +%= remaining;
        }
    };

    var model: Model = .{};
    const spacing = spacing_ticks(Model.frequency);
    const first = try sample_h2_with_hook(&model, &model.latest);
    model.hook_waits = 1;
    const next = try sample_h2_with_hook(&model, &model.latest);
    try std.testing.expectEqual(1537, model.masked_wait);
    try std.testing.expectEqual(first + spacing, model.hook_sample);
    try std.testing.expectEqual(first + 2 * spacing, next);

    model.stalled = true;
    try std.testing.expectError(error.Timeout, sample_h2_with_hook(&model, &model.latest));
    try std.testing.expectEqual(3, model.samples);
    _ = sample_spaced_h2(&model, &model.latest, Model.frequency, &model.timeouts);
    try std.testing.expectEqual(4, model.samples);
    try std.testing.expectEqual(1, model.timeouts);
    try std.testing.expectEqual(null, model.latest);

    model.stalled = false;
    const recovered = try sample_h2_with_hook(&model, &model.latest);
    try std.testing.expectEqual(next + spacing, recovered);

    model.hook_waits = 7;
    const before_contention = try sample_h2_with_hook(&model, &model.latest);
    try std.testing.expectEqual(recovered + 8 * spacing, before_contention);
    try std.testing.expectEqual(0, model.hook_waits);
    try std.testing.expectEqual(0, model.yields);

    model.hook_waits = 9;
    const after_contention = try sample_h2_with_hook(&model, &model.latest);
    try std.testing.expectEqual(0, model.hook_waits);
    try std.testing.expectEqual(1, model.yields);
    try std.testing.expectEqual(before_contention + 9 * spacing, model.hook_sample);
    try std.testing.expectEqual(before_contention + 10 * spacing, after_contention);
}

/// A C3/C6 sampler model: a fake SYSTIMER that advances one tick per read,
/// fake gate registers, a guard that asserts the mask, and a BLE hook that
/// can run during the task's unmasked spin or between its spin and its mask.
const SpacedModel = struct {
    const Self = @This();
    const C3_Clock = struct { ENB_CK8M: u1 = 1, CK8M_FORCE_PD: u1 = 0, CK8M_FORCE_PU: u1 = 0, DIG_CLK8M_EN: u1 = 0 };
    const C6_Gates = struct { FOSC_OEN: u1 = 1, RNG_OEN: u1 = 1 };

    c3: bool = false,
    clock: C3_Clock = .{},
    gates: C6_Gates = .{},
    now: u32 = 1000,
    stamp_word: u32 = 0,
    masked: bool = false,
    guarded: bool = false,
    reads: [16]u32 = undefined,
    read_count: usize = 0,
    modifies: usize = 0,
    last_modify: ?u32 = null,
    settles: usize = 0,
    hook_in_spin: usize = 0,
    hook_before_mask: usize = 0,
    hook_timeouts: u32 = 0,

    const Section = struct {
        model: *Self,
        fn leave(cs: Section) void {
            cs.model.masked = false;
            cs.model.guarded = false;
        }
    };

    fn enter_critical_section(model: *Self) Section {
        std.debug.assert(!model.masked);
        if (model.hook_before_mask != 0) {
            model.hook_before_mask -= 1;
            _ = sample_hook(model, true, &model.hook_timeouts);
        }
        model.masked = true;
        return .{ .model = model };
    }

    fn guard(model: *Self) void {
        std.debug.assert(model.masked);
        model.guarded = true;
    }

    fn require_lp_access(model: *Self) void {
        std.debug.assert(model.masked and model.guarded);
    }

    fn stamp(model: *Self) *u32 {
        return &model.stamp_word;
    }

    fn now_ticks(model: *Self) u32 {
        if (!model.masked and model.hook_in_spin != 0) {
            model.hook_in_spin -= 1;
            _ = sample_hook(model, true, &model.hook_timeouts);
        }
        model.now +%= 1;
        return model.now;
    }

    fn try_now_ticks(model: *Self) error{Timeout}!u32 {
        std.debug.assert(model.masked);
        model.now +%= 1;
        return model.now;
    }

    fn gate_closed(model: *Self) ?bool {
        model.require_lp_access();
        return if (model.c3) c3_gate_closed(model.clock) else c6_gate_closed(model.gates);
    }

    fn open_gate(model: *Self) void {
        model.require_lp_access();
        model.modifies += 1;
        model.last_modify = model.now;
        if (model.c3) {
            inline for (@typeInfo(@TypeOf(c3_gate_open)).@"struct".field_names) |name| @field(model.clock, name) = @field(c3_gate_open, name);
        } else {
            inline for (@typeInfo(@TypeOf(c6_gate_open)).@"struct".field_names) |name| @field(model.gates, name) = @field(c6_gate_open, name);
        }
    }

    fn settle(model: *Self) void {
        std.debug.assert(model.masked);
        model.settles += 1;
        model.now +%= 50 * 16;
    }

    fn read_data(model: *Self) u32 {
        model.require_lp_access();
        const spacing = c3c6_spacing();
        if (model.read_count != 0)
            std.debug.assert(model.now -% model.reads[model.read_count - 1] >= spacing);
        if (model.last_modify) |at| std.debug.assert(model.now -% at >= spacing);
        model.reads[model.read_count] = model.now;
        model.read_count += 1;
        return model.now;
    }
};

test "C3/C6 RNG reads are spaced across callers, including a hook between the spin and the mask" {
    var model: SpacedModel = .{};
    _ = random_spaced(&model);
    model.hook_before_mask = 1;
    _ = random_spaced(&model);
    _ = random_spaced(&model);
    try std.testing.expectEqual(4, model.read_count);
    for (model.reads[1..model.read_count], model.reads[0 .. model.read_count - 1]) |later, earlier|
        try std.testing.expect(later -% earlier >= c3c6_spacing());
    try std.testing.expectEqual(0, model.modifies);
    try std.testing.expectEqual(0, model.hook_timeouts);
}

test "C3/C6 RNG: a hook read during the unmasked spin extends the spin" {
    var model: SpacedModel = .{};
    const first = random_spaced(&model);
    model.hook_in_spin = 3;
    const next = random_spaced(&model);
    try std.testing.expectEqual(5, model.read_count);
    // The task read follows the last hook read by at least the spacing.
    try std.testing.expect(next -% model.reads[3] >= c3c6_spacing());
    try std.testing.expect(next -% first >= 4 * c3c6_spacing());
    try std.testing.expectEqual(next, model.stamp_word);
}

test "C3/C6 RNG gate modify runs exactly when a field it writes differs, and restamps" {
    // C6: each of the two gate fields.
    for ([_]SpacedModel.C6_Gates{ .{}, .{ .FOSC_OEN = 0 }, .{ .RNG_OEN = 0 }, .{ .FOSC_OEN = 0, .RNG_OEN = 0 } }, 0..) |gates, index| {
        var model: SpacedModel = .{ .gates = gates, .stamp_word = 0 };
        _ = random_spaced(&model);
        try std.testing.expectEqual(@as(usize, if (index == 0) 0 else 1), model.modifies);
        try std.testing.expectEqual(0, model.settles);
    }
    // C3: all sixteen states of the four fields; the 50 us allowance only
    // when the three oscillator fields are not yet forced on.
    for (0..16) |bits| {
        const clock: SpacedModel.C3_Clock = .{
            .ENB_CK8M = @truncate(bits),
            .CK8M_FORCE_PD = @truncate(bits >> 1),
            .CK8M_FORCE_PU = @truncate(bits >> 2),
            .DIG_CLK8M_EN = @truncate(bits >> 3),
        };
        var model: SpacedModel = .{ .c3 = true, .clock = clock };
        _ = random_spaced(&model);
        const open = clock.ENB_CK8M == 0 and clock.CK8M_FORCE_PD == 0 and clock.CK8M_FORCE_PU == 1;
        try std.testing.expectEqual(@as(usize, if (open and clock.DIG_CLK8M_EN == 1) 0 else 1), model.modifies);
        try std.testing.expectEqual(@as(usize, if (open) 0 else 1), model.settles);
        // read_data asserted the read is at least the spacing after the modify.
        try std.testing.expectEqual(1, model.read_count);
    }
}

test "C3 RNG: FORCE_PU set with DIG_CLK8M_EN clear takes the modify and the restamp before the read" {
    var model: SpacedModel = .{ .c3 = true, .clock = .{ .ENB_CK8M = 0, .CK8M_FORCE_PU = 1, .DIG_CLK8M_EN = 0 }, .stamp_word = 0 };
    const value = random_spaced(&model);
    try std.testing.expectEqual(1, model.modifies);
    try std.testing.expectEqual(0, model.settles);
    try std.testing.expectEqual(1, model.clock.DIG_CLK8M_EN);
    try std.testing.expect(value -% model.last_modify.? >= c3c6_spacing());
}

test "C3/C6 RNG spacing holds across the 32-bit stamp wrap" {
    var model: SpacedModel = .{ .now = std.math.maxInt(u32) - 5 };
    model.stamp_word = model.now;
    const first = random_spaced(&model);
    try std.testing.expect(first < 100);
    try std.testing.expect(first -% (std.math.maxInt(u32) - 5) >= c3c6_spacing());
    const second = random_spaced(&model);
    try std.testing.expect(second -% first >= c3c6_spacing());
}

test "C6 BLE hook and random_u32 share the timestamp" {
    var model: SpacedModel = .{};
    const task = random_spaced(&model);
    model.masked = false;
    const hook = blk: {
        // The controller calls the hook with interrupts already masked; the
        // model masks inside sample_hook.
        break :blk sample_hook(&model, true, &model.hook_timeouts);
    };
    try std.testing.expect(hook -% task >= c3c6_spacing());
    try std.testing.expectEqual(hook, model.stamp_word);
    const after = random_spaced(&model);
    try std.testing.expect(after -% hook >= c3c6_spacing());
    // A closed gate in the hook: modify, restamp, then the full spacing.
    model.gates = .{ .RNG_OEN = 0 };
    const gated = try sample_hook(&model, false, &model.hook_timeouts);
    try std.testing.expectEqual(1, model.modifies);
    try std.testing.expect(gated -% model.last_modify.? >= c3c6_spacing());
    try std.testing.expectEqual(0, model.hook_timeouts);
}

test "C6 checked reads share the spacing and a rejected read still restamps" {
    const Checks = struct {
        var model: *SpacedModel = undefined;
        var result = true;
        var calls: usize = 0;
        fn check() bool {
            std.debug.assert(model.masked);
            calls += 1;
            return result;
        }
    };
    var model: SpacedModel = .{};
    Checks.model = &model;
    var accepted = false;
    const first = random_spaced(CheckedSpaced(*SpacedModel){ .inner = &model, .check = Checks.check, .accepted = &accepted });
    try std.testing.expect(accepted);
    try std.testing.expectEqual(2, Checks.calls);
    try std.testing.expectEqual(first, model.stamp_word);
    Checks.result = false;
    _ = random_spaced(CheckedSpaced(*SpacedModel){ .inner = &model, .check = Checks.check, .accepted = &accepted });
    try std.testing.expect(!accepted);
    try std.testing.expectEqual(model.reads[1], model.stamp_word);
    // read_data asserts that every read follows the previous one by the spacing.
    _ = random_spaced(&model);
    try std.testing.expectEqual(3, model.read_count);
}

inline fn guard_c6_rng() void {
    if (comptime @import("lp_companion_config.zig").enabled)
        @import("lp_companion_hp.zig").require_hp_owned_lp_access();
}

pub const Check = *const fn () bool;

/// Read once at the normal spacing and reject the word if either check
/// fails. The foreground caller decides when to retry or change sources.
pub fn random_u32_checked(check: Check) ?u32 {
    comptime require_sar_option();
    var accepted = false;
    const word = if (compatibility.chip == .esp32_h2)
        random_h2(Checked_H2_Sampler{ .check = check, .accepted = &accepted })
    else
        random_spaced(CheckedSpaced(SpacedSampler){ .inner = .{}, .check = check, .accepted = &accepted });
    return if (accepted) word else null;
}

/// The C6 path of random_u32 with the checks around its masked read. A
/// rejected read still restamps, so the next read by any caller is spaced.
fn CheckedSpaced(comptime Inner: type) type {
    return struct {
        const Self = @This();
        inner: Inner,
        check: Check,
        accepted: *bool,

        fn enter_critical_section(self: Self) @TypeOf(self.inner.enter_critical_section()) {
            return self.inner.enter_critical_section();
        }
        fn guard(self: Self) void {
            self.inner.guard();
        }
        fn stamp(self: Self) *u32 {
            return self.inner.stamp();
        }
        fn now_ticks(self: Self) u32 {
            return self.inner.now_ticks();
        }
        fn gate_closed(self: Self) ?bool {
            return self.inner.gate_closed();
        }
        fn open_gate(self: Self) void {
            self.inner.open_gate();
        }
        fn settle(self: Self) void {
            self.inner.settle();
        }
        fn sample(self: Self) u32 {
            return self.inner.read_data();
        }
        fn read_data(self: Self) u32 {
            const value = checked_sample(self.check, self);
            self.accepted.* = value != null;
            return value orelse 0;
        }
    };
}

inline fn checked_sample(check: Check, sampler: anytype) ?u32 {
    const before = check();
    const value = sampler.sample();
    const after = check();
    return if (before and after) value else null;
}

// The checked sampler shares the underlying clocks, ticket queue and sample
// history. Only the read inside the existing critical section is decorated.
const Checked_H2_Sampler = struct {
    check: Check,
    accepted: *bool,

    fn ticket_queue(_: Checked_H2_Sampler) *SampleTickets {
        return H2_Sampler.ticket_queue(.{});
    }

    fn wait_for_turn(_: Checked_H2_Sampler) void {
        H2_Sampler.wait_for_turn(.{});
    }

    fn last_sample(_: Checked_H2_Sampler) ?H2_Sample {
        return H2_Sampler.last_sample(.{});
    }

    fn publish_sample(_: Checked_H2_Sampler, value: H2_Sample) void {
        H2_Sampler.publish_sample(.{}, value);
    }

    fn enter_critical_section(_: Checked_H2_Sampler) WordSection {
        return H2_Sampler.enter_critical_section(.{});
    }

    fn enable_clocks(_: Checked_H2_Sampler) bool {
        return H2_Sampler.enable_clocks(.{});
    }

    fn clock_generation(_: Checked_H2_Sampler) u32 {
        return H2_Sampler.clock_generation(.{});
    }

    fn apb_hz(_: Checked_H2_Sampler) u32 {
        return H2_Sampler.apb_hz(.{});
    }

    fn now_us(_: Checked_H2_Sampler) u48 {
        return H2_Sampler.now_us(.{});
    }

    fn wait_spacing(_: Checked_H2_Sampler, start: u48, duration: u32) void {
        H2_Sampler.wait_spacing(.{}, start, duration);
    }

    fn spacing_timeouts(_: Checked_H2_Sampler) u32 {
        return H2_Sampler.spacing_timeouts(.{});
    }

    fn yield_after_contention(_: Checked_H2_Sampler) void {
        H2_Sampler.yield_after_contention(.{});
    }

    fn now_ticks(_: Checked_H2_Sampler) error{Timeout}!u52 {
        return H2_Sampler.now_ticks(.{});
    }

    fn wait_ticks(_: Checked_H2_Sampler, start: u52, duration: u32) error{Timeout}!void {
        return H2_Sampler.wait_ticks(.{}, start, duration);
    }

    fn sample(sampler: Checked_H2_Sampler) u32 {
        const value = checked_sample(sampler.check, H2_Sampler{});
        sampler.accepted.* = value != null;
        // The existing sampling loop still publishes the time of a rejected
        // read. Only random_u32_checked can expose this return value.
        return value orelse 0;
    }
};

pub const RfUser = enum(u2) { osi, c6_ble, h2_ieee802154, h2_ble };
const sar = @import("analog/sar_entropy.zig");
const sar_test = @import("builtin").is_test and @hasDecl(microzig, "sar_test");

pub fn sar_option_enabled() bool {
    const root = @import("root");
    return @hasDecl(root, "rng_sar_entropy") and root.rng_sar_entropy;
}

fn require_sar_option() void {
    if (comptime sar_test) return;
    if (!sar_option_enabled() or compatibility.chip == .esp32_c3)
        @compileError("enable the ESP HAL rng_sar_entropy option on ESP32-C6 or ESP32-H2");
    if (!@hasDecl(@import("root"), "microzig_options"))
        @compileError("rng_sar_entropy requires explicit microzig_options in the image root");
}

const SarState = struct {
    rf: std.EnumSet(RfUser) = .{},
    started: ?u52 = null,
    adc_reserved: bool = false,
    cleanup_pending: bool = false,

    fn ready(state: SarState, now: u52, settle: u52) bool {
        const start = state.started orelse return false;
        return state.rf.count() == 0 and now -% start >= settle;
    }
};

var sar_state: SarState = .{};

fn sar_settle_ticks() u52 {
    // At least one cycle of the ESP-IDF bootloader RNG SAR trigger: 200
    // cycles at XTAL / 15, including margin for initial conversion.
    // C6 TRM v1.2 §26.3 and H2 TRM v1.2 §27.3.
    return 200 * systimer.ticks_per_us();
}

/// Start or stop the SAR source. False on refusal, setup failure, or disable.
pub fn sar_entropy(on: bool) bool {
    comptime require_sar_option();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!on) {
        disable_sar();
        return false;
    }
    if (sar_state.rf.count() != 0 or sar_state.adc_reserved) return false;
    if (sar_state.started != null) return true;
    sar_state.started = start_sar() catch {
        // Calibration is set again on the next SAR setup or ADC reading.
        // Keep guarding ADC and RF if the source or the bus may still be active.
        sar_state.cleanup_pending = sar.disable().needs_retry();
        return false;
    };
    sar_state.cleanup_pending = false;
    return true;
}

fn start_sar() !u52 {
    try sar.enable();
    return sar_timestamp();
}

fn sar_timestamp() error{Timeout}!u52 {
    if (comptime sar_test) return microzig.sar_test.timestamp();
    return systimer.Unit.unit0.try_read();
}

fn disable_sar() void {
    if (sar_state.started == null and !sar_state.cleanup_pending) return;
    sar.disable().panic_on_failure();
    sar_state.started = null;
    sar_state.cleanup_pending = false;
}

/// Call with interrupts masked, as in random_u32_checked.
pub fn sar_entropy_ready() bool {
    comptime require_sar_option();
    return sar_state.ready(sar_timestamp() catch return false, sar_settle_ticks());
}

/// The caller holds the same mask as sar_entropy_ready.
pub fn sar_entropy_running() bool {
    comptime require_sar_option();
    return sar_state.started != null;
}

/// True while SAR entropy owns the ADC or its analog writes still need cleanup.
/// ADC caller holds the same interrupt guard for its entire operation.
pub fn sar_entropy_active() bool {
    comptime require_sar_option();
    return sar_state.started != null or sar_state.cleanup_pending;
}

/// Adc1 has no deinit and retains its configuration for this boot. Called with interrupts masked
/// before ADC init. False if the ADC already had the SAR.
pub fn reserve_sar_for_adc() bool {
    comptime require_sar_option();
    defer sar_state.adc_reserved = true;
    return !sar_state.adc_reserved;
}

/// After an ADC init that reserved the SAR and failed.
pub fn release_sar_from_adc() void {
    comptime require_sar_option();
    sar_state.adc_reserved = false;
}

pub fn hold_rf(user: RfUser) void {
    comptime require_sar_option();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    disable_sar();
    sar_state.rf.insert(user);
}

pub fn release_rf(user: RfUser) void {
    comptime require_sar_option();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    sar_state.rf.remove(user);
}

test "checked reads discard a word if either check fails" {
    const Model = struct {
        var stage: u8 = 0;
        var before: bool = false;
        var after: bool = false;
        fn check() bool {
            stage += 1;
            return switch (stage) {
                1 => before,
                3 => after,
                else => @panic("check and read are out of order"),
            };
        }
        fn sample(_: @This()) u32 {
            std.debug.assert(stage == 1);
            stage += 1;
            return 42;
        }
    };
    for ([_]bool{ false, true }) |before| {
        for ([_]bool{ false, true }) |after| {
            Model.stage = 0;
            Model.before = before;
            Model.after = after;
            try std.testing.expectEqual(if (before and after) @as(?u32, 42) else null, checked_sample(Model.check, Model{}));
            try std.testing.expectEqual(3, Model.stage);
        }
    }
}

test "SAR check covers settle time, RF holds, and rollover" {
    var state: SarState = .{ .started = std.math.maxInt(u52) - 2 };
    try std.testing.expect(!state.ready(1, 5));
    try std.testing.expect(state.ready(2, 5));
    state.rf.insert(.osi);
    try std.testing.expect(!state.ready(3, 5));
    state.rf.remove(.osi);
    state.started = null;
    try std.testing.expect(!state.ready(3, 5));
}
