//! Public TSENS ownership when the C6 or H2 PHY can also program the sensor.
//! The PHY mutex serializes configuration and samples. The settle wait after a
//! configuration runs with the mutex released and the CPU yielded: parked BLE
//! and 802.15.4 resets take the same mutex against a deadline, and the task
//! that owns one may run below the reader's priority.
//!
//! Before the scheduler starts, no parked reset can run (BLE refuses to start
//! without it) and no PHY tracking pass can run. The foreground is the only
//! caller then: it skips the PHY mutex, which needs a scheduler, and waits by
//! polling.
const std = @import("std");
const microzig = @import("microzig");
const is_h2 = @import("../compatibility.zig").chip == .esp32_h2;
const native = if (is_h2) @import("esp32_h2.zig") else @import("esp32_c6.zig");
const analog = @import("../analog/esp32_c6.zig");
const osi = @import("../radio/osi.zig");
const rtos = @import("../rtos.zig");
const time = @import("../time.zig");
const settle_gate = @import("settle_gate.zig");
const p = microzig.chip.peripherals;
const adc = p.APB_SARADC;

var public_power = false;
var range_dirty = false;
/// When the public HAL last programmed the sensor, under the PHY mutex.
var configured_at_us: u64 = 0;

/// Power the sensor for public use. Never sleeps holding the PHY mutex; the
/// first read_celsius waits out the settle time.
pub fn init() analog.Error!void {
    Gate.lock();
    defer Gate.unlock();
    if (public_power) return configure();
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try native.power_up();
        configured_at_us = time.get_time_since_boot().to_us();
    }
    public_power = true;
}

pub fn read_celsius() f32 {
    return settle_gate.sample_after_settle(Gate);
}

const Gate = struct {
    pub const settle_us = native.settle_us;
    pub const Sample = f32;

    // Only the foreground calls before the scheduler starts, and it cannot
    // start the scheduler between lock and unlock, so both see the same state.
    pub fn lock() void {
        if (rtos.is_initialized()) osi.phy_temperature_lock();
    }

    pub fn unlock() void {
        if (rtos.is_initialized()) osi.phy_temperature_unlock();
    }

    pub fn prepare_locked() void {
        if (range_dirty) configure() catch @panic(if (is_h2) "H2 temperature range restore failed" else "C6 temperature range restore failed");
    }

    pub fn configured_at_locked() u64 {
        return configured_at_us;
    }

    pub fn now_us() u64 {
        return time.get_time_since_boot().to_us();
    }

    /// Yield rather than spin: a reader above a parked reset owner's
    /// priority must not consume that owner's cutoff.
    pub fn sleep_us(us: u64) void {
        if (!rtos.is_initialized()) return time.sleep_us(us);
        rtos.sleep(.from_us_at_least(@intCast(@min(us, std.math.maxInt(u32)))));
    }

    pub fn sample_locked() f32 {
        return native.read_default_range();
    }
};

/// The pinned PHY calls the weak hook while the PHY mutex is held.
pub fn phy_set_tsens_power(enabled: bool) callconv(.c) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    adc.APB_TSENS_CTRL.modify(.{ .TSENS_PU = @intFromBool(public_power or enabled) });
}

/// Called by the PHY with its mutex held, after it may have reprogrammed the sensor.
pub fn restore_after_phy() void {
    if (!public_power) return;
    configure() catch {
        range_dirty = true;
        return;
    };
}

/// Caller holds the PHY mutex.
fn configure() analog.Error!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try native.configure_locked(false);
    range_dirty = false;
    configured_at_us = time.get_time_since_boot().to_us();
}
