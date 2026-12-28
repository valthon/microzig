///
/// Basic timekeeping for the nRF5x series MCUs.
///
/// This module uses CC[2] on RTC0, or RTC1 in a BLE image.
/// It also sets up an interrupt to fire at certain values so that we are able to count them and
/// keep time for centuries.
const std = @import("std");
const microzig = @import("microzig");
const time = microzig.drivers.time;
const clocks = microzig.hal.clocks;
const compatibility = microzig.hal.compatibility;

const version: enum {
    nrf51,
    nrf52,
} = switch (compatibility.chip) {
    .nrf51 => .nrf51,
    .nrf52, .nrf52833, .nrf52840 => .nrf52,
    else => compatibility.unsupported_chip("time"),
};

const ble_enabled = microzig.options.hal.ble;
pub const rtc_interrupt_line: microzig.cpu.Interrupt = if (ble_enabled) .RTC1 else .RTC0;
const rtc = @field(microzig.chip.peripherals, @tagName(rtc_interrupt_line));
const COMPARE_INDEX = 2;
const TIMER_BITS = 23;

/// Stored the high bits of the current time, giving us 55 (23+32) instead of just 24 bits
/// Must use atomic operations to load/store
var period: u32 = 0;

// Published once the BLE bring-up has started RTC1. The RTC ISR does not read it.
var rtc_started: bool = false;

pub fn init() void {
    if (ble_enabled) @compileError("hal.time.init is unavailable with hal.ble");
    clocks.lfclk.set_source(.RC);
    clocks.lfclk.start();
    clocks.lfclk.calibrate();
    start_rtc();

    // Preserve the RTC0 startup sequence.
    while (rtc.COUNTER.read().COUNTER != 0) {}
}

/// HAL-internal, for Ble.init step 6 after successful MPSL initialization.
/// MPSL has waited for LFCLK (mpsl_clock.h, skip_wait_lfclk_started).
pub fn start_ble() error{ AlreadyStarted, LfclkStopped }!void {
    if (!ble_enabled) @compileError("RTC1 timekeeping requires hal.ble");
    if (@atomicLoad(bool, &rtc_started, .acquire)) return error.AlreadyStarted;
    // nRF52840 PS v1.11, CLOCK, LFCLKSTAT. Check status without configuring MPSL's clock.
    if (microzig.chip.peripherals.CLOCK.LFCLKSTAT.read().STATE != .Running)
        return error.LfclkStopped;

    start_rtc();
    @atomicStore(bool, &rtc_started, true, .release);
}

inline fn start_rtc() void {
    // We only use 23 of 24 bits of the RTC to avoid a race condition where time_since_boot() is
    // called during an overflow, where we read the high bits, then an overflow occurs, then we read
    // the low bits, which overflowed and would be near 0. This means that we have to increment the
    // 'period' on two different events:
    // First, when it hits the halfway point, and again on overflow.

    microzig.cpu.interrupt.enable(rtc_interrupt_line);

    // Enable interrupt firing on compare AND on overflow
    rtc.INTENSET.modify(.{
        .COMPARE2 = .Enabled,
        .OVRFLW = .Enabled,
    });
    // Set the comparator to trigger on overflow of bottom 23 bits
    rtc.CC[COMPARE_INDEX].write(.{ .COMPARE = 0x800000 });

    // Clear counter, then start timer
    switch (version) {
        .nrf51 => {
            rtc.TASKS_CLEAR = 1;
            rtc.TASKS_START = 1;
        },
        .nrf52 => {
            rtc.TASKS_CLEAR.write_raw(1);
            rtc.TASKS_START.write_raw(1);
        },
    }
}

/// Handle both overflow and compare interrupts. Update the period which acts as the high bits of
/// the elapsed time.
pub fn rtc_interrupt() callconv(.c) void {
    switch (version) {
        .nrf51 => {
            if (rtc.EVENTS_OVRFLW == 1) {
                rtc.EVENTS_OVRFLW = 0;
                next_period();
            }

            if (rtc.EVENTS_COMPARE[COMPARE_INDEX] == 1) {
                rtc.EVENTS_COMPARE[COMPARE_INDEX] = 0;
                next_period();
            }
        },
        .nrf52 => {
            if (rtc.EVENTS_OVRFLW.raw == 1) {
                rtc.EVENTS_OVRFLW.write_raw(0);
                next_period();
            }

            if (rtc.EVENTS_COMPARE[COMPARE_INDEX].raw == 1) {
                rtc.EVENTS_COMPARE[COMPARE_INDEX].write_raw(0);
                next_period();
            }
        },
    }
}

inline fn next_period() void {
    _ = microzig.cpu.atomic.add(u32, &period, 1);
}

/// Calculate the full 55 bit value of the RTC. We have to take into account whether the period
/// counter is odd or even, flipping the top bit of the counter when it's off.
fn calc_ticks(p: u32, counter: u24) u64 {
    return (@as(u64, p) << TIMER_BITS) + @as(u64, counter ^ ((p & 1) << TIMER_BITS));
}

fn time_ready(ble: bool, started: bool) bool {
    return !ble or started;
}

const test_ble = @import("builtin").is_test and ble_enabled;
pub const testing = if (test_ble) struct {
    // Capture the panic message without stopping the host test runner.
    pub var on_panic: ?*const fn ([]const u8) void = null;

    pub fn reset() void {
        @atomicStore(bool, &rtc_started, false, .release);
    }

    pub fn ready() bool {
        return time_ready(ble_enabled, @atomicLoad(bool, &rtc_started, .acquire));
    }
} else struct {};

/// HAL-internal clock precondition, shared by the BLE transport.
pub fn panic_before_ble_init() void {
    const message = "hal.time before hal.ble init";
    if (test_ble) {
        if (testing.on_panic) |handler| {
            handler(message);
            return;
        }
    }
    @panic(message);
}

pub fn get_time_since_boot() time.Absolute {
    if (ble_enabled) {
        if (!time_ready(ble_enabled, @atomicLoad(bool, &rtc_started, .acquire))) {
            panic_before_ble_init();
            return @fromBackingInt(0);
        }
    }
    return read_unchecked();
}

/// HAL-internal reading for SWI5, including signals before RTC1 has started.
pub inline fn read_unchecked() time.Absolute {
    const p = microzig.cpu.atomic.load(u32, &period, .acquire);
    const ticks = calc_ticks(p, rtc_counter());
    // RTC updates at 32768 hertz, so we can just multiply by 1M, then shift 15
    return @fromBackingInt((ticks * 1_000_000) >> 15);
}

/// The wrapping count of the time RTC (RTC0, or RTC1 in a BLE image), without the software
/// extension maintained by the RTC ISR. In a BLE image it has the precondition of
/// `get_time_since_boot`: RTC1 runs only once `Ble.init` has started it.
pub fn get_rtc_ticks() u24 {
    if (ble_enabled) {
        if (!time_ready(ble_enabled, @atomicLoad(bool, &rtc_started, .acquire))) {
            panic_before_ble_init();
            return 0;
        }
    }
    return rtc_counter();
}

inline fn rtc_counter() u24 {
    return rtc.COUNTER.read().COUNTER;
}

pub fn sleep_ms(time_ms: u32) void {
    sleep_us(time.Duration.from_ms(time_ms).to_us());
}

/// Sleeps for at least `time_us` microseconds.
pub fn sleep_us(time_us: u64) void {
    if (time_us == 0) return;
    // One tick of 30.5 us more, because the sleep may start at the end of a tick, and the rounding
    // of the clock to microseconds.
    const end_time = time.make_timeout_us(get_time_since_boot(), time_us +| 32);
    while (!end_time.is_reached_by(get_time_since_boot())) {}
}

test "tick calculations" {
    try std.testing.expectEqual(calc_ticks(0, 0x000000), 0x0_000000);
    try std.testing.expectEqual(calc_ticks(0, 0x000001), 0x0_000001);
    try std.testing.expectEqual(calc_ticks(0, 0x7FFFFF), 0x0_7FFFFF);
    try std.testing.expectEqual(calc_ticks(1, 0x7FFFFF), 0x1_7FFFFF);
    try std.testing.expectEqual(calc_ticks(0, 0x800000), 0x0_800000);
    try std.testing.expectEqual(calc_ticks(1, 0x800000), 0x0_800000);
    try std.testing.expectEqual(calc_ticks(1, 0x800001), 0x0_800001);
    try std.testing.expectEqual(calc_ticks(1, 0xFFFFFF), 0x0_FFFFFF);
    try std.testing.expectEqual(calc_ticks(2, 0xFFFFFF), 0x1_FFFFFF);
    try std.testing.expectEqual(calc_ticks(1, 0x000000), 0x1_000000);
    try std.testing.expectEqual(calc_ticks(2, 0x000000), 0x1_000000);
}

test "time: time_ready for every combination of the BLE option and RTC state" {
    try std.testing.expect(time_ready(false, false));
    try std.testing.expect(time_ready(false, true));
    try std.testing.expect(!time_ready(true, false));
    try std.testing.expect(time_ready(true, true));
}
