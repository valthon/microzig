//! Ordered operations shared by the C3 deep-sleep register backend and host tests.
const std = @import("std");

pub const half_range: u48 = 1 << 47;
pub const timer_wake: u17 = 8;
pub const gpio_wake: u17 = 4;

pub const ResetReason = enum(u6) {
    power_on = 0x01,
    deep_sleep = 0x05,
    rtc_watchdog_core = 0x09,
    rtc_watchdog_cpu = 0x0d,
    rtc_watchdog = 0x10,
    _,
};

pub const BootAction = enum { none, cleanup, retire, reset_rtc };
pub const Phase = enum(u32) {
    prepare = 0x4333_534c,
    requested = 0x4333_5352,
};

pub const Record = extern struct {
    tag: u32,
    mask: u8,
    complement: u8,

    pub fn phase(self: *const volatile Record) ?Phase {
        const mask, const complement = .{ self.mask, self.complement };
        if (mask > 0x3f or complement > 0x3f or mask ^ complement != 0x3f) return null;
        return switch (self.tag) {
            @backingInt(Phase.prepare) => .prepare,
            @backingInt(Phase.requested) => .requested,
            else => null,
        };
    }
};

pub fn boot_action(reset: ResetReason, phase: ?Phase) BootAction {
    const active = phase orelse return .none;
    return switch (@backingInt(reset)) {
        0x05 => .cleanup,
        0x03, 0x07, 0x08, 0x09, 0x0b, 0x0c, 0x0d, 0x11, 0x14, 0x15, 0x16, 0x17 => if (active == .prepare) .cleanup else .reset_rtc,
        else => .retire,
    };
}

pub const Wake = struct {
    timer: bool,
    gpio: bool,
    raw: u17,
    gpio_mask: u6 = 0,
};

pub fn decode(reset: ResetReason, raw: u17, status: u6) Wake {
    const valid = if (reset == .deep_sleep) raw else 0;
    return .{
        .timer = valid & timer_wake != 0,
        .gpio = valid & gpio_wake != 0,
        .raw = valid,
        .gpio_mask = if (valid & gpio_wake != 0) status else 0,
    };
}

pub const Deep_GPIO_Wake = struct {
    low_mask: u32 = 0,
    high_mask: u32 = 0,
    pull: enum { internal, external } = .internal,
    settle_us: u16 = 1000,

    pub inline fn mask(self: Deep_GPIO_Wake) u6 {
        return @truncate(self.low_mask | self.high_mask);
    }

    pub inline fn asserted(self: Deep_GPIO_Wake, levels: u32) bool {
        return (levels & self.high_mask) | (~levels & self.low_mask) != 0;
    }
};

pub fn validate(config: anytype) error{ InvalidTimer, InvalidPin, NoWakeSource }!Deep_GPIO_Wake {
    if (config.timer_ticks) |ticks| {
        if (ticks == 0 or ticks >= half_range) return error.InvalidTimer;
    }
    const gpio = if (config.gpio) |gpio| blk: {
        if (config.deep_gpio != null or gpio.pin >= 6) return error.InvalidPin;
        const bit = @as(u32, 1) << gpio.pin;
        break :blk if (gpio.level == 0) Deep_GPIO_Wake{ .low_mask = bit } else Deep_GPIO_Wake{ .high_mask = bit };
    } else config.deep_gpio orelse {
        if (config.timer_ticks == null) return error.NoWakeSource;
        return .{};
    };
    const mask = gpio.low_mask | gpio.high_mask;
    if (mask == 0 or mask > 0x3f or gpio.low_mask & gpio.high_mask != 0 or
        gpio.settle_us < 100 or gpio.settle_us > 10_000 or
        mask & 3 & ~@as(u32, config.deep_gpio01_available) != 0) return error.InvalidPin;
    return gpio;
}

// TRM v1.4 §§9.4.3–9.4.4. Live pad input brackets the latched RTC status.
// TRM v1.4 §§9.3.3, 9.8 registers 9.2–9.3 and 9.17.
pub inline fn replace_compare(io: anytype, target: u48) void {
    io.strobe_compare(target);
    io.fence();
    io.clear_timer();
}

pub inline fn timer_valid(target: u48, now: u48) bool {
    const remaining = target -% now;
    return remaining >= 4 and remaining < half_range;
}

pub inline fn poll_for_reject(io: anytype, start: u48) bool {
    while (io.sleep_status() & 2 == 0) {
        if (io.ticks() -% start >= 150) {
            if (io.sleep_status() & 2 != 0) return true;
            io.park();
            return false;
        }
    }
    return true;
}

pub const AttemptResult = enum { gpio_refused, timer_expired, hardware_reject, parked };

pub const Refusal = struct {
    pub const Check = enum { admission, pre_arm_level, post_arm, final_gpio, final_timer, hardware_reject };

    check: Check,
    levels: u32,
    gpio_status: u6,
    last_levels: ?u32 = null,
};

pub inline fn prepare_attempt(io: anytype, gpio: Deep_GPIO_Wake) bool {
    const mask = gpio.mask();
    const detector = io.configure_pads(gpio);
    if (mask == 0) return true;
    const levels = io.levels();
    if (gpio.asserted(levels)) {
        io.capture_pre_arm(levels);
    } else {
        io.arm_gpio(mask, detector);
        if (gpio_clear(io, gpio, .post_arm)) return true;
    }
    io.rollback(mask, false);
    return false;
}

inline fn gpio_clear(io: anytype, gpio: Deep_GPIO_Wake, comptime check: Refusal.Check) bool {
    if (gpio.mask() == 0) return true;
    const first = io.levels();
    const status = io.gpio_status();
    const last = io.levels();
    if (!gpio.asserted(first) and !gpio.asserted(last) and status & gpio.mask() == 0) return true;
    io.capture_refusal(.{ .check = check, .levels = first, .gpio_status = status, .last_levels = last });
    return false;
}

pub inline fn commit_attempt(io: anytype, gpio: Deep_GPIO_Wake, target: ?u48, now: u48) AttemptResult {
    const mask = gpio.mask();
    const outcome: AttemptResult = outcome: {
        // Keep each refusal as scalar control flow. An optional outcome can
        // lower to an address-selected constant in flash in ReleaseSmall.
        if (target) |compare| {
            if (!timer_valid(compare, now)) {
                io.capture_timer_refusal();
                break :outcome .timer_expired;
            }
        }
        if (!gpio_clear(io, gpio, .final_gpio)) break :outcome .gpio_refused;
        if (target != null and io.timer_pending()) {
            io.capture_timer_refusal();
            break :outcome .timer_expired;
        }
        const start = io.request_sleep(gpio, now);
        if (!poll_for_reject(io, start)) return .parked;
        io.capture_reject();
        break :outcome .hardware_reject;
    };
    io.rollback(mask, true);
    return outcome;
}

pub inline fn apply_boot_action(io: anytype, action: BootAction, mask: u6) void {
    switch (action) {
        .none => {},
        .retire => io.retire(),
        .reset_rtc => io.recover(),
        .cleanup => hold_cleanup(io, mask),
    }
}

pub inline fn park_compare(io: anytype) void {
    io.mask_timer_wake();
    io.mask_timer_interrupt();
    replace_compare(io, io.ticks() +% half_range);
}

pub inline fn hold_cleanup(io: anytype, mask: u6) void {
    io.disarm_gpio();
    io.release_holds(mask);
    io.clear_gpio();
    io.clear_sleep();
    park_compare(io);
    io.retire();
}

pub inline fn clear_boot_override(io: anytype) u1 {
    const old = io.boot_override();
    io.set_boot_override(0);
    return old;
}

pub const Resources = struct {
    holds: u6 = 0,
    autohold_enabled: bool = false,
    autohold_latched: bool = false,
    digital_force_hold: bool = false,
    rtc_force_hold: bool = false,
    flash_held: bool = false,
    watchdog_running: bool = false,
    watchdog_stages: [4]u3 = .{ 0, 0, 0, 0 },

    pub fn available(self: Resources, mask: u6) bool {
        return self.holds & mask == 0 and !self.autohold_enabled and !self.autohold_latched and
            !self.digital_force_hold and !(self.rtc_force_hold and mask != 0) and !self.flash_held and
            watchdog_compatible(self.watchdog_running, self.watchdog_stages);
    }
};

pub const Crystal = struct {
    software_power_control: bool = true,
    oscillator_on: bool = false,
    external_clock: bool = false,
    watchdog_on: bool = false,
    digital_clock_on: bool = false,

    pub fn pads_available(self: Crystal) bool {
        return self.software_power_control and !self.oscillator_on and !self.external_clock and
            !self.watchdog_on and !self.digital_clock_on;
    }
};

// clocks/esp32_c3.zig programs the XTAL divider minus one in the 10-bit
// SYSTEM_SYSCLK_CONF.PRE_DIV_CNT field (ESP32-C3 TRM v1.4 §6.2 and the
// SYSTEM_SYSCLK_CONF register in §6; IDF v6.1.1 system_reg.h:809–814).
// Admission accepts valid sub-MHz XTAL clocks even when they round down to zero.
pub fn cpu_mhz(slow_sel: u2, cpu_sel: u2, divider: u10, cpu_period: u2) ?u32 {
    if (slow_sel != 0) return null;
    return switch (cpu_sel) {
        0 => 40 / (@as(u32, divider) + 1),
        1 => if (divider == 0 and cpu_period <= 1) @as(u32, 80) << cpu_period else null,
        else => null,
    };
}

pub fn watchdog_compatible(enabled: bool, stages: [4]u3) bool {
    if (!enabled) return true;
    if (stages[0] != 4) return false;
    for (stages[1..]) |stage| if (stage != 0 and stage != 4) return false;
    return true;
}

// ESP-IDF v6.1.1 components/esp_hal_wdt/esp32c3/include/hal/rwdt_ll.h:92–128.
pub fn watchdog_hold(ticks: u32, scale: u2) u32 {
    const shift = @as(u3, scale) + 1;
    return (ticks >> shift) + @intFromBool(ticks & ((@as(u32, 1) << shift) - 1) != 0);
}

test "c3_deep_paused_watchdog_recovery" {
    try std.testing.expectEqual(.reset_rtc, boot_action(.rtc_watchdog_cpu, .requested));
    try std.testing.expectEqual(.retire, boot_action(.rtc_watchdog, .requested));
    try std.testing.expect(std.mem.indexOf(u8, @embedFile("sleep_c3_api.zig"), "recovery needs an external RTC-domain reset") != null);
}

test "c3_deep_source_validation" {
    const Config = struct {
        timer_ticks: ?u48 = null,
        gpio: ?struct { pin: u5, level: u1 } = null,
        deep_gpio: ?Deep_GPIO_Wake = null,
        deep_gpio01_available: u2 = 0,
    };
    try std.testing.expectError(error.NoWakeSource, validate(Config{}));
    for ([_]u48{ 0, half_range, std.math.maxInt(u48) }) |ticks| {
        try std.testing.expectError(error.InvalidTimer, validate(Config{ .timer_ticks = ticks }));
    }
    for ([_]Deep_GPIO_Wake{
        .{},                                  .{ .high_mask = 64 },                     .{ .low_mask = 8, .high_mask = 8 },
        .{ .high_mask = 8, .settle_us = 99 }, .{ .high_mask = 8, .settle_us = 10_001 }, .{ .low_mask = 1 },
        .{ .high_mask = 2 },
    }) |gpio| try std.testing.expectError(error.InvalidPin, validate(Config{ .deep_gpio = gpio }));
    try std.testing.expectError(error.InvalidPin, validate(Config{ .gpio = .{ .pin = 6, .level = 1 } }));
    try std.testing.expectError(error.InvalidPin, validate(Config{
        .gpio = .{ .pin = 5, .level = 1 },
        .deep_gpio = .{ .low_mask = 8 },
    }));
    const mixed = try validate(Config{
        .timer_ticks = half_range - 1,
        .deep_gpio = .{ .low_mask = 1, .high_mask = 2, .settle_us = 10_000 },
        .deep_gpio01_available = 3,
    });
    try std.testing.expectEqual(@as(u6, 3), mixed.mask());
    try std.testing.expect(!mixed.asserted(1));
    try std.testing.expect(mixed.asserted(0));
    try std.testing.expect(mixed.asserted(3));
    const shorthand = try validate(Config{ .gpio = .{ .pin = 5, .level = 0 } });
    try std.testing.expectEqual(@as(u32, 32), shorthand.low_mask);
    try std.testing.expectEqual(@as(u16, 1000), shorthand.settle_us);
}

test "c3_deep_boot_decode" {
    const raw = 0x10000 | timer_wake | gpio_wake;
    const deep = decode(.deep_sleep, raw, 0x12);
    try std.testing.expect(deep.gpio and deep.timer);
    try std.testing.expectEqual(@as(u17, raw), deep.raw);
    try std.testing.expectEqual(@as(u6, 0x12), deep.gpio_mask);
    try std.testing.expectEqual(@as(u6, 0), decode(.deep_sleep, timer_wake, 0x12).gpio_mask);
    for ([_]ResetReason{ .power_on, .rtc_watchdog, .rtc_watchdog_core, .rtc_watchdog_cpu, @fromBackingInt(@intCast(0x3f)) }) |reset| {
        try std.testing.expectEqual(Wake{ .timer = false, .gpio = false, .raw = 0 }, decode(reset, raw, 0x12));
    }
}

test "c3_deep_watchdog_setup_and_ownership" {
    for ([_]u32{ 68_000, 34_000, 17_000, 8_500 }, 0..) |hold, scale| {
        try std.testing.expectEqual(hold, watchdog_hold(136_000, @intCast(scale)));
        try std.testing.expectEqual(hold + 1, watchdog_hold(136_001, @intCast(scale)));
    }
    try std.testing.expect(watchdog_compatible(false, .{ 1, 2, 3, 0 }));
    try std.testing.expect(watchdog_compatible(true, .{ 4, 4, 0, 4 }));
    for (0..4) |index| {
        for ([_]u3{ 1, 2, 3, 5, 6, 7 }) |action| {
            var stages = [4]u3{ 4, 0, 0, 0 };
            stages[index] = action;
            try std.testing.expect(!(Resources{ .watchdog_running = true, .watchdog_stages = stages }).available(0));
        }
    }
    try std.testing.expect(!watchdog_compatible(true, .{ 0, 4, 0, 0 }));
}

test "c3_deep_pad_ownership" {
    for ([_]Crystal{
        .{ .software_power_control = false }, .{ .oscillator_on = true },    .{ .external_clock = true },
        .{ .watchdog_on = true },             .{ .digital_clock_on = true },
    }) |crystal| try std.testing.expect(!crystal.pads_available());
    try std.testing.expect((Crystal{}).pads_available());
    for ([_]Resources{
        .{ .holds = 16 },                .{ .autohold_enabled = true }, .{ .autohold_latched = true },
        .{ .digital_force_hold = true }, .{ .rtc_force_hold = true },   .{ .flash_held = true },
    }) |resources| try std.testing.expect(!resources.available(16));
    try std.testing.expect((Resources{ .holds = 8 }).available(16));
    try std.testing.expect((Resources{ .rtc_force_hold = true }).available(0));
}

test "c3_deep_clock_admission" {
    try std.testing.expectEqual(@as(?u32, 40), cpu_mhz(0, 0, 0, 0));
    try std.testing.expectEqual(@as(?u32, 20), cpu_mhz(0, 0, 1, 0));
    try std.testing.expectEqual(@as(?u32, 80), cpu_mhz(0, 1, 0, 0));
    try std.testing.expectEqual(@as(?u32, 160), cpu_mhz(0, 1, 0, 1));
    try std.testing.expectEqual(null, cpu_mhz(1, 1, 0, 0));
    try std.testing.expectEqual(null, cpu_mhz(0, 2, 0, 0));
    try std.testing.expectEqual(null, cpu_mhz(0, 1, 1, 0));
    try std.testing.expectEqual(null, cpu_mhz(0, 1, 0, 2));
    try std.testing.expectEqual(@as(?u32, 1), cpu_mhz(0, 0, 39, 0));
    try std.testing.expectEqual(@as(?u32, 0), cpu_mhz(0, 0, 79, 0));
    try std.testing.expectEqual(@as(?u32, 0), cpu_mhz(0, 0, 1022, 0));
    try std.testing.expectEqual(@as(?u32, 0), cpu_mhz(0, 0, 1023, 0));
}

test "c3_deep_timer_order_and_wrap" {
    const target = (std.math.maxInt(u48) - 1) +% @as(u48, 8);
    try std.testing.expectEqual(@as(u48, 6), target);
    try std.testing.expect(timer_valid(target, 2));
    try std.testing.expect(!timer_valid(target, 3));
    try std.testing.expect(!timer_valid(target, 7));
}
