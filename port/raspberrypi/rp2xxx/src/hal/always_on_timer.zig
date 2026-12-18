//! RP2350 always-on timer in POWMAN. See the RP2350 datasheet §6.4 and §12.10.
//! Callers must serialize configuration changes across cores and interrupt handlers.

const builtin = @import("builtin");
const microzig = @import("microzig");
const hw = @import("hw.zig");

const Register = enum {
    TIMER,
    INTE,
    READ_TIME_UPPER,
    READ_TIME_LOWER,
    SET_TIME_15TO0,
    SET_TIME_31TO16,
    SET_TIME_47TO32,
    SET_TIME_63TO48,
    ALARM_TIME_15TO0,
    ALARM_TIME_31TO16,
    ALARM_TIME_47TO32,
    ALARM_TIME_63TO48,
    LPOSC_FREQ_KHZ_INT,
    LPOSC_FREQ_KHZ_FRAC,
    XOSC_FREQ_KHZ_INT,
    XOSC_FREQ_KHZ_FRAC,
};

const io = if (builtin.is_test and builtin.os.tag != .freestanding)
    @import("always_on_timer_test.zig").SimulatedMmio(Register)
else
    HardwareMmio;

const HardwareMmio = struct {
    const powman = microzig.chip.peripherals.POWMAN;

    inline fn read(comptime reg: Register) u32 {
        return @bitCast(@field(powman, @tagName(reg)).read());
    }

    inline fn write(comptime reg: Register, value: u32) void {
        @field(powman, @tagName(reg)).write_raw(value);
    }

    inline fn set_bits(comptime reg: Register, value: u32) void {
        hw.set_alias(&@field(powman, @tagName(reg))).write_raw(value);
    }

    inline fn clear_bits(comptime reg: Register, value: u32) void {
        hw.clear_alias(&@field(powman, @tagName(reg))).write_raw(value);
    }
};

// RP2350 datasheet §6.4, TIMER and INTE register descriptions.
const password: u32 = 0x5afe_0000;
const run = 1 << 1;
const alarm_enable = 1 << 4;
const power_up_on_alarm = 1 << 5;
const alarm_pending = 1 << 6;
const use_lposc = 1 << 8;
const use_xosc = 1 << 9;
const use_gpio_1khz = 1 << 10;
const tick_requests = use_lposc | use_xosc | use_gpio_1khz;
const use_gpio_1hz = 1 << 13;
const using_xosc = 1 << 16;
const using_lposc = 1 << 17;
const using_gpio_1khz = 1 << 18;
const using_gpio_1hz = 1 << 19;
const timer_irq = 1 << 1;

pub const ClockSource = enum {
    lposc,
    xosc,
    gpio_1khz,
    /// No active clock source is reported.
    none,
};

var recorded_source: ClockSource = .lposc;
var recorded_sync = false;
// RP2350 §12.10.5 and POWMAN frequency register reset values.
var recorded_lposc: TickDivider = .{ .khz = 32, .frac = 0xc49c };
var recorded_xosc: TickDivider = .{ .khz = 12000, .frac = 0 };

pub fn check_record(xosc_hz: u32) error{ Busy, UnsupportedConfig }!void {
    const control = io.read(.TIMER);
    if (control & run == 0) return;
    const active = control & (using_xosc | using_lposc | using_gpio_1khz);
    const external = microzig.chip.peripherals.POWMAN.EXT_TIME_REF.read().DRIVE_LPCK != 0;
    try check_snapshot(control, active, external, read_dividers(), xosc_hz);
}

fn read_dividers() [4]u32 {
    return .{ io.read(.LPOSC_FREQ_KHZ_INT), io.read(.LPOSC_FREQ_KHZ_FRAC), io.read(.XOSC_FREQ_KHZ_INT), io.read(.XOSC_FREQ_KHZ_FRAC) };
}

/// Save the HAL's record, including while the timer is stopped and Check
/// skips the hardware comparison. Never promote a raw divider write to the record.
pub fn p1_divider_record() [2]u32 {
    return .{ @bitCast(recorded_lposc), @bitCast(recorded_xosc) };
}

/// The divider defaults are initialized at boot. A reset of POWMAN or its
/// timer leaves no admitted source until the application configures or starts it.
pub fn clear_boot_admission() void {
    recorded_source = .none;
}

pub fn restore_p1_dividers(dividers: [2]u32) void {
    recorded_lposc = @bitCast(dividers[0]);
    recorded_xosc = @bitCast(dividers[1]);
}

fn check_snapshot(control: u32, active: u32, external: bool, live: [4]u32, xosc_hz: u32) error{ Busy, UnsupportedConfig }!void {
    const expected: u32 = switch (recorded_source) {
        .lposc => using_lposc,
        .xosc => using_xosc,
        else => return error.UnsupportedConfig,
    };
    if (recorded_sync or external or control & (use_gpio_1hz | using_gpio_1hz | using_gpio_1khz) != 0)
        return error.UnsupportedConfig;
    const recorded = [4]u32{ recorded_lposc.khz, recorded_lposc.frac, recorded_xosc.khz, recorded_xosc.frac };
    if (!@import("std").meta.eql(live, recorded)) return error.UnsupportedConfig;
    if (expected == using_xosc) {
        const divider = TickDivider.from_hz(xosc_hz, 29_000_000) catch return error.UnsupportedConfig;
        if (!@import("std").meta.eql(divider, recorded_xosc)) return error.UnsupportedConfig;
    }
    if (control & tick_requests != 0) return error.Busy;
    if (active != expected) return error.UnsupportedConfig;
}

/// Request an internal switch without replacing the application's record.
pub fn request_clock_source(source: ClockSource) void {
    const request = tick_request(source);
    io.clear_bits(.TIMER, password | (tick_requests & ~request));
    io.set_bits(.TIMER, password | request);
}

/// Caller-owned clock requests for the single POWMAN timer. Keep one instance
/// for the timer and configure it through the setters. The defaults request
/// LPOSC with external 1 Hz synchronisation disabled on the next start.
pub const Timer = struct {
    requested_source: ClockSource = .lposc,
    requested_1hz_sync: bool = false,

    /// Request a tick source without stopping the timer (§12.10.5).
    /// The switch can complete asynchronously. XOSC requires clk_ref to be driven by
    /// XOSC, and GPIO requires a configured external time reference (§12.10.7).
    /// Selecting GPIO while running can advance the count by up to 1 ms.
    /// Set the time after selecting GPIO (§12.10.5.4).
    pub fn set_clock_source(self: *Timer, source: ClockSource) void {
        if (source == .none) @panic("Cannot set clock source to none.");
        self.requested_source = source;
        recorded_source = source;
        request_clock_source(source);
    }

    /// Enable or disable synchronisation to the configured external 1 Hz reference
    /// (§12.10.6). The timer continues to count milliseconds.
    pub fn set_use_1hz_clock(self: *Timer, use_1hz: bool) void {
        self.requested_1hz_sync = use_1hz;
        recorded_sync = use_1hz;
        if (use_1hz) {
            io.set_bits(.TIMER, password | use_gpio_1hz);
        } else {
            io.clear_bits(.TIMER, password | use_gpio_1hz);
        }
    }

    /// Stage the saved clock selection and then start or resume the timer.
    /// Repeated calls while running leave the live count alone.
    pub fn enable(self: *const Timer) void {
        if (!is_enabled()) self.start();
    }

    /// Set the time in milliseconds, preserving the previous run state.
    /// If stopped, the value is staged until enable loads it (§12.10.3).
    pub fn set_time(self: *const Timer, time: u64) void {
        const was_running = is_enabled();
        if (was_running) io.clear_bits(.TIMER, password | run);
        write_time(.{ .SET_TIME_15TO0, .SET_TIME_31TO16, .SET_TIME_47TO32, .SET_TIME_63TO48 }, time);
        if (was_running) self.start();
    }

    /// Program the LPOSC divider for a whole-Hz frequency of 2,000 to 63,999 Hz
    /// (§12.10.5.1–2). Pause and resume a running timer if the divider changes.
    pub fn set_lposc_frequency(self: *const Timer, frequency_hz: u32) error{FrequencyOutOfRange}!void {
        const divider = try TickDivider.from_hz(frequency_hz, 63_999);
        recorded_lposc = divider;
        self.write_divider(.LPOSC_FREQ_KHZ_INT, .LPOSC_FREQ_KHZ_FRAC, divider);
    }

    /// Program the XOSC divider for a whole-Hz clk_ref frequency of 2 kHz to 29 MHz
    /// (§12.10.5.3). Pause and resume a running timer if the divider changes.
    pub fn set_xosc_frequency(self: *const Timer, frequency_hz: u32) error{FrequencyOutOfRange}!void {
        const divider = try TickDivider.from_hz(frequency_hz, 29_000_000);
        recorded_xosc = divider;
        self.write_divider(.XOSC_FREQ_KHZ_INT, .XOSC_FREQ_KHZ_FRAC, divider);
    }

    fn write_divider(self: *const Timer, comptime int_reg: Register, comptime frac_reg: Register, divider: TickDivider) void {
        if (io.read(int_reg) == divider.khz and io.read(frac_reg) == divider.frac) return;
        // A source request can take effect asynchronously (§12.10.5). Write
        // both halves with RUN clear so either source can be active safely.
        const was_running = is_enabled();
        if (was_running) pause();
        io.write(int_reg, password | divider.khz);
        io.write(frac_reg, password | divider.frac);
        if (was_running) self.start();
    }

    fn start(self: *const Timer) void {
        recorded_source = self.requested_source;
        recorded_sync = self.requested_1hz_sync;
        const sync_request: u32 = if (self.requested_1hz_sync) use_gpio_1hz else 0;
        const requests = tick_request(self.requested_source) | sync_request;

        // Stage the configuration while stopped, as Pico SDK 2.3.1 hardware_powman
        // does for its divider and external reference setup (§12.10.5–6).
        io.clear_bits(.TIMER, password | ((tick_requests | use_gpio_1hz) & ~requests));
        io.set_bits(.TIMER, password | requests);
        io.set_bits(.TIMER, password | run);
    }
};

fn tick_request(source: ClockSource) u32 {
    return switch (source) {
        .lposc => use_lposc,
        .xosc => use_xosc,
        .gpio_1khz => use_gpio_1khz,
        .none => 0,
    };
}

/// Read the active tick source, which can lag a switch request.
pub fn get_clock_source() ClockSource {
    const status = io.read(.TIMER);
    if (status & using_xosc != 0) return .xosc;
    if (status & using_lposc != 0) return .lposc;
    if (status & using_gpio_1khz != 0) return .gpio_1khz;
    return .none;
}

pub fn clock_switch_pending() bool {
    return io.read(.TIMER) & tick_requests != 0;
}

/// Read the hardware 1 Hz synchronisation status, which can lag a request.
pub fn get_use_1hz_clock() bool {
    return io.read(.TIMER) & using_gpio_1hz != 0;
}

const TickDivider = packed struct(u32) {
    khz: u16,
    frac: u16,

    fn from_hz(frequency_hz: u32, max_hz: u32) error{FrequencyOutOfRange}!TickDivider {
        if (frequency_hz < 2_000 or frequency_hz > max_hz) return error.FrequencyOutOfRange;
        // Match Pico SDK 2.3.1 hardware_powman: truncate the fractional kHz to 16 bits.
        return .{
            .khz = @intCast(frequency_hz / 1_000),
            .frac = @intCast((frequency_hz % 1_000) * 65_536 / 1_000),
        };
    }
};

/// Get the programmed LPOSC frequency in Hz.
pub fn get_lposc_frequency() f32 {
    return read_frequency(.LPOSC_FREQ_KHZ_INT, .LPOSC_FREQ_KHZ_FRAC);
}

/// Get the programmed XOSC reference frequency in Hz.
pub fn get_xosc_frequency() f32 {
    return read_frequency(.XOSC_FREQ_KHZ_INT, .XOSC_FREQ_KHZ_FRAC);
}

fn read_frequency(comptime int_reg: Register, comptime frac_reg: Register) f32 {
    const khz: u16 = @truncate(io.read(int_reg));
    const frac: u16 = @truncate(io.read(frac_reg));
    return (@as(f32, @floatFromInt(khz)) + @as(f32, @floatFromInt(frac)) / 65_536) * 1_000;
}

/// Read the current count in milliseconds. A time staged while stopped takes
/// effect when the timer is enabled (§12.10.3).
pub fn get_time() u64 {
    var upper = io.read(.READ_TIME_UPPER);
    // §12.10.3 and Pico SDK 2.3.1 hardware_powman. A retry handles a carry;
    // another carry needs another 2^32 ticks.
    while (true) {
        const lower = io.read(.READ_TIME_LOWER);
        const next_upper = io.read(.READ_TIME_UPPER);
        if (upper == next_upper) return @as(u64, upper) << 32 | lower;
        upper = next_upper;
    }
}

fn write_time(comptime regs: [4]Register, time: u64) void {
    inline for (regs, 0..) |reg, i| {
        const word: u16 = @truncate(time >> (16 * i));
        io.write(reg, password | word);
    }
}

/// Stop the timer and save its stopped count for the next enable (§12.10.3).
pub fn disable() void {
    if (is_enabled()) pause();
}

fn pause() void {
    io.clear_bits(.TIMER, password | run);
    write_time(.{ .SET_TIME_15TO0, .SET_TIME_31TO16, .SET_TIME_47TO32, .SET_TIME_63TO48 }, get_time());
}

pub fn is_enabled() bool {
    return io.read(.TIMER) & run != 0;
}

pub const alarm = struct {
    pub fn is_enabled() bool {
        return io.read(.TIMER) & alarm_enable != 0;
    }

    pub fn disable() void {
        io.clear_bits(.TIMER, password | alarm_enable);
    }

    pub fn enable() void {
        io.set_bits(.TIMER, password | alarm_enable);
    }

    /// Get the alarm time in milliseconds.
    pub fn get_time() u64 {
        const low = io.read(.ALARM_TIME_15TO0);
        const mid_low = io.read(.ALARM_TIME_31TO16);
        const mid_high = io.read(.ALARM_TIME_47TO32);
        const high = io.read(.ALARM_TIME_63TO48);
        return @as(u64, high) << 48 | @as(u64, mid_high) << 32 | @as(u64, mid_low) << 16 | low;
    }

    /// Set the alarm time in milliseconds and optionally arm it. A pending
    /// expiry remains latched. To discard a previous expiry before arming,
    /// call disable and then clear_expired before setting the new time.
    pub fn set_time(time: u64, enable_alarm: bool) void {
        // §12.10.4 requires disabling the alarm before changing its time.
        alarm.disable();
        write_time(.{ .ALARM_TIME_15TO0, .ALARM_TIME_31TO16, .ALARM_TIME_47TO32, .ALARM_TIME_63TO48 }, time);
        if (enable_alarm) alarm.enable();
    }

    pub fn has_expired() bool {
        return io.read(.TIMER) & alarm_pending != 0;
    }

    /// Acknowledge the pending alarm. Disable an expired alarm before
    /// acknowledging it to prevent the comparator from asserting it again.
    pub fn clear_expired() void {
        // Use the CLR alias for this W1C field, as in Pico SDK powman_clear_alarm.
        io.clear_bits(.TIMER, password | alarm_pending);
    }

    /// Read the PWRUP_ON_ALARM flag. Wakeup also requires the alarm to be
    /// enabled (RP2350 datasheet §6.2.3.2).
    pub fn get_power_up() bool {
        return io.read(.TIMER) & power_up_on_alarm != 0;
    }

    /// Clear the PWRUP_ON_ALARM flag.
    /// Requires Secure access (§12.10.4).
    pub fn clear_power_up() void {
        io.clear_bits(.TIMER, password | power_up_on_alarm);
    }

    /// Set PWRUP_ON_ALARM. Enable the alarm as well to arm wakeup (§6.2.3.2).
    /// Requires Secure access (§12.10.4).
    pub fn set_power_up() void {
        io.set_bits(.TIMER, password | power_up_on_alarm);
    }
};

/// Control the peripheral's timer interrupt enable.
pub const irq = struct {
    // INTE is unprotected (§6.4).
    pub fn disable() void {
        io.clear_bits(.INTE, timer_irq);
    }

    pub fn enable() void {
        io.set_bits(.INTE, timer_irq);
    }
};

test "check refuses aon outside the record" {
    const testing = @import("std").testing;
    recorded_source = .lposc;
    recorded_sync = false;
    recorded_lposc = .{ .khz = 32, .frac = 0xc49c };
    recorded_xosc = .{ .khz = 12000, .frac = 0 };
    const reset_values = [4]u32{ 32, 0xc49c, 12000, 0 };
    try check_snapshot(run, using_lposc, false, reset_values, 12_000_000);
    try testing.expectError(error.UnsupportedConfig, check_snapshot(run, using_lposc, true, reset_values, 12_000_000));
    try testing.expectError(error.UnsupportedConfig, check_snapshot(run | use_gpio_1hz, using_lposc, false, reset_values, 12_000_000));
    try testing.expectError(error.UnsupportedConfig, check_snapshot(run | using_gpio_1khz, using_gpio_1khz, false, reset_values, 12_000_000));
    try testing.expectError(error.UnsupportedConfig, check_snapshot(run, using_xosc, false, reset_values, 12_000_000));
    for (reset_values, 0..) |_, i| {
        var changed = reset_values;
        changed[i] +%= 1;
        try testing.expectError(error.UnsupportedConfig, check_snapshot(run, using_lposc, false, changed, 12_000_000));
    }
}

test "POWMAN reset leaves no AON admission until the application configures it" {
    const testing = @import("std").testing;
    recorded_source = .lposc;
    recorded_sync = false;
    recorded_lposc = .{ .khz = 32, .frac = 0xc49c };
    recorded_xosc = .{ .khz = 12000, .frac = 0 };
    const reset_values = [4]u32{ 32, 0xc49c, 12000, 0 };
    clear_boot_admission();
    try testing.expectError(error.UnsupportedConfig, check_snapshot(run, using_lposc, false, reset_values, 12_000_000));
}

test "P1 restores entry-validated dividers even if boot sees different registers" {
    const testing = @import("std").testing;
    const entry = [4]u32{ 33, 123, 16000, 0 };
    recorded_source = .lposc;
    recorded_sync = false;
    recorded_lposc = .{ .khz = 33, .frac = 123 };
    recorded_xosc = .{ .khz = 16000, .frac = 0 };
    try check_snapshot(run, using_lposc, false, entry, 16_000_000);
    const saved = p1_divider_record();

    recorded_lposc = .{ .khz = 32, .frac = 0xc49c };
    recorded_xosc = .{ .khz = 12000, .frac = 0 };
    try testing.expectError(error.UnsupportedConfig, check_snapshot(run, using_lposc, false, entry, 16_000_000));
    restore_p1_dividers(saved);

    try testing.expectError(error.UnsupportedConfig, check_snapshot(run, using_lposc, false, .{ 33, 124, 16000, 0 }, 16_000_000));
    try testing.expectError(error.UnsupportedConfig, check_snapshot(run, using_lposc, true, entry, 16_000_000));
    try check_snapshot(run, using_lposc, false, entry, 16_000_000);
    recorded_source = .xosc;
    try check_snapshot(run, using_xosc, false, entry, 16_000_000);
    try testing.expectError(error.UnsupportedConfig, check_snapshot(run, using_xosc, false, entry, 12_000_000));
}

test "GPIO-only P1 with timer stopped does not admit raw divider changes" {
    const testing = @import("std").testing;
    recorded_source = .lposc;
    recorded_sync = false;
    recorded_lposc = .{ .khz = 32, .frac = 0xc49c };
    recorded_xosc = .{ .khz = 12000, .frac = 0 };
    const saved = p1_divider_record();
    restore_p1_dividers(saved);

    const raw = [4]u32{ 33, 124, 16000, 0 };
    try testing.expectError(error.UnsupportedConfig, check_snapshot(run, using_lposc, false, raw, 16_000_000));
    try check_snapshot(run, using_lposc, false, .{ 32, 0xc49c, 12000, 0 }, 12_000_000);
}
