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
/// C3 TRM v1.4 §24.3 caps reads at 1 MHz.
pub fn random_u32() u32 {
    if (compatibility.chip == .esp32_h2) return random_h2(H2Sampler{});

    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();

    const enabling = switch (compatibility.chip) {
        .esp32_h2 => unreachable,
        .esp32_c3 => blk: {
            const RTC_CNTL = microzig.chip.peripherals.RTC_CNTL;
            const clock = RTC_CNTL.CLK_CONF.read();
            const forcing_on = clock.ENB_CK8M != 0 or clock.CK8M_FORCE_PD != 0 or clock.CK8M_FORCE_PU == 0;

            // C3 TRM sections 24.4 and 9.8, RTC_CNTL_CLK_CONF_REG. The SVD uses CK8M
            // names for FOSC; DIG_CLK8M_EN is the TRM's DIG_FOSC_EN (bit 10).
            RTC_CNTL.CLK_CONF.modify(.{
                .ENB_CK8M = 0,
                .CK8M_FORCE_PD = 0,
                .CK8M_FORCE_PU = 1,
                .DIG_CLK8M_EN = 1,
            });
            break :blk forcing_on;
        },
        .esp32_c6 => blk: {
            // C6 TRM v1.2 §8.4, LP_CLKRST_LP_CLK_PO_EN_REG; §26.3.
            // RC_FAST stays powered in active mode; ungate its LP output
            // and the RNG clock. ADC entropy remains the caller's responsibility.
            microzig.chip.peripherals.LP_CLKRST.LP_CLK_PO_EN.modify(.{
                .FOSC_OEN = 1,
                .RNG_OEN = 1,
            });
            // The oscillator is not powered up here, only its output ungated.
            break :blk false;
        },
    };

    // C3 TRM section 24.4 recommends an ADC source for maximum entropy; it does not
    // require an ADC when RC_FAST is enabled. Section 24.3 calls 1 MHz advisable.
    // Neither specifies a direct-enable settling interval. FOSC_WAIT (9.8,
    // TIMER1) configures the PMU's wait in RTC slow cycles, not a fixed delay
    // for this software sequence. Allow 50 us when first forcing RC_FAST on;
    // this is a software startup allowance, not a TRM-specified minimum.
    if (enabling)
        time.sleep_us(50);

    // sleep_us truncates the initial timestamp to microseconds. Waiting for two
    // timestamp increments guarantees at least one full microsecond before each
    // read, including the first. Keep interrupts masked through the read so a
    // nested caller cannot consume the accumulated entropy during this wait.
    time.sleep_us(2);
    return peripherals.RNG.DATA;
}

const H2Sample = struct {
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

const H2Sampler = struct {
    var tickets: SampleTickets = .{};
    var last: ?H2Sample = null;

    fn ticket_queue(_: H2Sampler) *SampleTickets {
        return &tickets;
    }

    fn wait_for_turn(_: H2Sampler) void {
        // Without a scheduler there is only one foreground caller. Sleep
        // rather than reschedule so even a lower-priority owner can run.
        std.debug.assert(rtos.is_initialized());
        rtos.sleep(.from_ticks(1));
    }

    fn last_sample(_: H2Sampler) ?H2Sample {
        return last;
    }

    fn publish_sample(_: H2Sampler, sample_time: H2Sample) void {
        last = sample_time;
    }

    fn enter_critical_section(_: H2Sampler) microzig.interrupt.CriticalSection {
        return microzig.interrupt.enter_critical_section();
    }

    fn enable_clocks(_: H2Sampler) bool {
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

    fn clock_generation(_: H2Sampler) u32 {
        return h2_clocks.bus_clock_generation();
    }

    fn apb_hz(_: H2Sampler) u32 {
        return if (h2_clocks.read_frequencies()) |freq|
            freq.apb_clk_freq
        else
            // Slowest supported APB configuration: H2 TRM v1.2 §§7.2.3–7.2.4.
            1_000_000;
    }

    fn now_us(_: H2Sampler) u48 {
        const ticks = systimer.Unit.unit0.try_read() catch @panic("H2 RNG: SYSTIMER snapshot timed out");
        return @intCast(ticks / systimer.ticks_per_us());
    }

    fn wait_spacing(sampler: H2Sampler, start: u48, duration: u32) void {
        while (sampler.now_us() -% start < duration) {}
    }

    fn sample(_: H2Sampler) u32 {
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
    last: ?H2Sample = null,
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

    fn last_sample(model: *Self) ?H2Sample {
        return model.last;
    }

    fn publish_sample(model: *Self, value: H2Sample) void {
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
