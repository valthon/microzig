//! RTC snapshot for simultaneous HP and LP users.
const microzig = @import("microzig");
const timer = microzig.chip.peripherals.LP_TIMER;
const config = @import("lp_companion_config.zig");
const abi = @import("lp_companion_abi.zig");

fn cycles() error{Timeout}!u32 {
    return if (config.is_lp)
        asm volatile ("csrr %[value], mcycle"
            : [value] "=r" (-> u32),
        )
    else
        @truncate(try microzig.hal.systimer.unit(0).try_read());
}

fn fence() void {
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

fn snapshot() ?u48 {
    const high = timer.MAIN_BUF0_HIGH.read().MAIN_TIMER_BUF0_HIGH;
    fence();
    const low = timer.MAIN_BUF0_LOW.read().MAIN_TIMER_BUF0_LOW;
    fence();
    const last_high = timer.MAIN_BUF0_HIGH.read().MAIN_TIMER_BUF0_HIGH;
    return abi.coherent_count(high, low, last_high);
}

pub inline fn now(comptime application: bool) u48 {
    return try_now(application, false) catch @panic("ESP32-C6 LP RTC timer snapshot did not advance");
}

pub fn try_now(comptime application: bool, comptime force_timeout: bool) error{Timeout}!u48 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (application) {
        if (comptime config.is_lp)
            @import("lp_companion_lp.zig").require_running()
        else
            @import("lp_companion_hp.zig").require_hp_owned_lp_access();
    }
    const started = try cycles();
    // The software deadline bounds retries. Successful reads require an
    // observed transition regardless of how long arbitration takes.
    const budget = if (config.is_lp) 1_250_000 else 1_000 * microzig.hal.systimer.ticks_per_us();
    var baseline: ?u48 = null;
    while ((try cycles()) -% started < budget) {
        if (snapshot()) |sample| {
            if (baseline) |old| {
                if (!force_timeout and abi.count_advanced(old, sample) and (try cycles()) -% started < budget) return sample;
            } else {
                baseline = sample;
            }
        }
        // TRM §12.4.3: a trigger shifts the previous count and records its
        // current count in BUF0. Observed advance witnesses a capture, even
        // if it came from the peer. Equal highs bracket LOW across captures.
        fence();
        timer.UPDATE.write(.{ .MAIN_TIMER_UPDATE = 1 });
        fence();
    }
    return error.Timeout;
}
