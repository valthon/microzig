//! ESP32-C6 SYSTIMER repair and LP timer target 0 ownership.
const microzig = @import("microzig");
const systimer = @import("systimer.zig");
const logic = @import("systimer_guard_logic.zig");
pub const missing_sample = logic.missing_sample;
const load = @import("systimer_load.zig").load;
const lp_timer = @import("lp_timer.zig");
const timer = microzig.chip.peripherals.LP_TIMER;
const root = @import("root");
const bench = if (@hasDecl(root, "esp_systimer_guard_bench")) root.esp_systimer_guard_bench else null;

pub const Status = struct {
    /// Count loads, including a second load if the first has not settled.
    repairs: [2]u32 = .{ 0, 0 },
    last_loss: [2]u52 = .{ 0, 0 },
};

pub const Result = struct {
    unit0: u64,
    unit1: u64,
    conclusive: bool,
};

pub const Disabled = struct {
    pub fn status() Status {
        return .{};
    }
};

pub const source: microzig.cpu.interrupt.Source = .lp_rtc_timer;
const Phase = enum { off, active, suspended };

// All accesses take the HP core's critical section or run inside its tick ISR.
var phase: Phase = .off;
var estimate: logic.State = .{ .offset = 0, .phase = .settling };
var estimate_ready: bool = false;
var counters: Status = .{};

pub fn status() Status {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return counters;
}

/// Call holding the same critical section as the prospective write.
pub inline fn owns_units() bool {
    return phase != .off;
}

/// Boot with interrupts masked and the radio still off. Anchor the scheduler
/// to the latest unit 1 sample, even if the first bracket cannot seed an offset.
pub fn start() u52 {
    var samples: logic.Samples = undefined;
    bracket(&samples);
    seed(&samples);
    phase = .active;
    acknowledge();
    arm_watchdog();
    timer.INT_ENA.modify(.{ .SOC_WAKEUP_INT_ENA = 1 });
    const count = logic.latest(missing_sample, samples.unit1_before, samples.unit1_after);
    if (count == missing_sample) @trap();
    return @truncate(count);
}

noinline fn sample(comptime unit: systimer.Unit) linksection(".ram_text") u64 {
    return unit.try_read() catch return missing_sample;
}

inline fn seed(samples: *const logic.Samples) void {
    const offset = logic.initial_offset(samples);
    if (offset == missing_sample) return;
    estimate.offset = @truncate(offset);
    estimate.phase = .settling;
    estimate_ready = true;
}

noinline fn bracket(out: *logic.Samples) linksection(".ram_text") void {
    const started = if (@TypeOf(bench) != @TypeOf(null)) bench.cycles() else {};
    const skip = if (@TypeOf(bench) != @TypeOf(null)) bench.skip_bracket() else false;
    out.unit0_before = if (skip) missing_sample else sample(.unit0);
    out.unit1_before = sample(.unit1);
    out.unit0_after = sample(.unit0);
    out.unit1_after = sample(.unit1);
    if (@TypeOf(bench) != @TypeOf(null)) bench.bracket(started, out.*);
}

pub noinline fn check() linksection(".ram_text") Result {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (phase != .active) return .{ .unit0 = sample(.unit0), .unit1 = sample(.unit1), .conclusive = false };

    // Bound the service even when the hardware does not acknowledge a load.
    // The second bracket can confirm or issue one more load.
    var result: Result = .{ .unit0 = missing_sample, .unit1 = missing_sample, .conclusive = false };
    for (0..2) |attempt| {
        var samples: logic.Samples = undefined;
        bracket(&samples);
        result.unit0 = logic.latest(result.unit0, samples.unit0_before, samples.unit0_after);
        result.unit1 = logic.latest(result.unit1, samples.unit1_before, samples.unit1_after);
        result.conclusive = false;
        if (!estimate_ready) {
            seed(&samples);
            if (estimate_ready and attempt == 0) continue;
            break;
        }
        var midpoint: i52 = undefined;
        const verdict = logic.classify(&samples, estimate.offset, &midpoint);
        switch (verdict) {
            .inconclusive => break,
            .agree => {
                if (estimate.phase == .settling) {
                    estimate.offset +%= @bitCast(midpoint);
                    estimate.phase = .watching;
                }
                result.conclusive = true;
                break;
            },
            // A fresh snapshot of the healthy unit anchors each load.
            .unit0_behind, .unit1_behind => {
                const unit0_behind = verdict == .unit0_behind;
                const good = if (unit0_behind) sample(.unit1) else sample(.unit0);
                if (good == missing_sample) break;
                const unit: systimer.Unit = if (unit0_behind) .unit0 else .unit1;
                const good_count: u52 = @truncate(good);
                load(unit, if (unit0_behind) good_count -% estimate.offset else good_count +% estimate.offset);
                const i = @backingInt(unit);
                counters.repairs[i] +|= 1;
                counters.last_loss[i] = @abs(midpoint);
                estimate.phase = .settling;
                if (attempt != 0) {
                    if (unit0_behind) {
                        result.unit0 = logic.latest(result.unit0, missing_sample, sample(.unit0));
                        result.unit1 = good;
                    } else {
                        result.unit0 = good;
                        result.unit1 = logic.latest(result.unit1, missing_sample, sample(.unit1));
                    }
                }
            },
        }
    }
    return result;
}

pub inline fn watchdog_pending() bool {
    return phase == .active and timer.INT_ST.read().SOC_WAKEUP_INT_ST != 0;
}

pub inline fn acknowledge() void {
    timer.INT_CLR.write(.{ .SOC_WAKEUP_INT_CLR = 1, .OVERFLOW_CLR = 0 });
}

pub fn arm_watchdog() linksection(".ram_text") void {
    const slow_clock = microzig.chip.peripherals.LP_CLKRST.LP_CLK_CONF.read().SLOW_CLK_SEL;
    set_watchdog_target(lp_timer.now() +% logic.watchdog_ticks(slow_clock));
}

inline fn set_watchdog_target(value: u48) void {
    // Same load sequence as sleep_c6.alarm_plan. TAR_EN0 is a load
    // strobe, so the old compare remains live until the last write.
    timer.TAR0_HIGH.write(.{ .MAIN_TIMER_TAR_HIGH0 = @truncate(value >> 32), .MAIN_TIMER_TAR_EN0 = 0 });
    timer.TAR0_LOW.write(.{ .MAIN_TIMER_TAR_LOW0 = @truncate(value) });
    timer.TAR0_HIGH.write(.{ .MAIN_TIMER_TAR_HIGH0 = @truncate(value >> 32), .MAIN_TIMER_TAR_EN0 = 1 });
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

pub fn suspend_for_sleep() void {
    switch (phase) {
        .off => return,
        .suspended => @panic("SYSTIMER guard is already suspended"),
        .active => {},
    }
    _ = check();
    timer.INT_ENA.modify(.{ .SOC_WAKEUP_INT_ENA = 0 });
    set_watchdog_target(lp_timer.now() +% (@as(u48, 1) << 47));
    acknowledge();
    phase = .suspended;
}

pub fn resume_after_sleep() void {
    switch (phase) {
        .off => return,
        .active => @panic("SYSTIMER guard is not suspended"),
        .suspended => {},
    }
    phase = .active;
    _ = check();
    arm_watchdog();
    acknowledge();
    timer.INT_ENA.modify(.{ .SOC_WAKEUP_INT_ENA = 1 });
}

/// The qualification image alone can inject a counter loss.
pub inline fn inject_load(unit: systimer.Unit, value: u52) void {
    if (@TypeOf(bench) == @TypeOf(null)) @compileError("SYSTIMER fault injection is available only in its self-test");
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    load(unit, value);
}
