const std = @import("std");
const microzig = @import("microzig");
const time = microzig.drivers.time;

const systimer = @import("systimer.zig");

var initialized: bool = false;

/// Whether `init` has run. ESP32-S31 only: other chips do not record it, so the
/// query is refused at compile time there rather than answer false.
pub fn is_initialized() bool {
    @import("primary_guard.zig").require_primary();
    if (@import("compatibility.zig").chip != .esp32_s31)
        @compileError("time.is_initialized is ESP32-S31 only");
    return initialized;
}

pub fn init() void {
    @import("primary_guard.zig").require_primary();
    systimer.unit(0).apply(.enabled);
    if (@import("compatibility.zig").chip == .esp32_s31) initialized = true;
}

/// Time since boot, extended across the 52-bit SYSTIMER wrap (about 8.9 years).
/// The extension needs one read of this clock at least every 2^51 counter ticks
/// (about 4.46 years). Once it has been read, RTOS images refresh it from the
/// tick interrupt. An image
/// without the RTOS must read it at least that often itself: after a longer gap
/// the result can move backward at the next wrap. See
/// docs/design/esp-shared-registers.md, rule 9.
pub fn get_time_since_boot() time.Absolute {
    @import("primary_guard.zig").require_primary();
    return @fromBackingInt(get_time());
}

pub noinline fn get_time_for_paired_timer() linksection(".iram1.esp154") time.Absolute {
    @import("primary_guard.zig").require_primary();
    return .from_us(systimer.Unit.unit0.read_extended_resident(paired_clock_failure) / systimer.ticks_per_us());
}

fn paired_clock_failure() linksection(".iram1.esp154") noreturn {
    @import("radio/fatal.zig").panic("Wi-Fi timer SYSTIMER snapshot failed");
}

/// Clock for fatal diagnostics, including panics before time initialization.
pub fn get_time_since_boot_for_panic() time.Absolute {
    @import("primary_guard.zig").require_primary();
    return .from_us(systimer.unit(0).read_extended_or_fallback() / systimer.ticks_per_us());
}

pub fn sleep_ms(time_ms: u32) void {
    @import("primary_guard.zig").require_primary();
    sleep_us(@as(u64, time_ms) * 1000);
}

/// Sleeps for at least `time_us` microseconds.
pub fn sleep_us(time_us: u64) void {
    @import("primary_guard.zig").require_primary();
    if (time_us == 0) return;
    // One tick more, because the sleep may start at the end of a tick.
    const end_time = deadline_from(get_time_since_boot(), .from_us(time_us +| 1));
    while (!end_time.is_reached_by(get_time_since_boot())) {}
}

/// Resolve a relative timeout without wrapping or using the no-deadline sentinel.
pub fn deadline_from(since: time.Absolute, timeout: ?time.Duration) time.Deadline {
    const duration = timeout orelse return .no_deadline;
    const sum = @as(u65, since.to_us()) + duration.to_us();
    return .init_absolute(.from_us(@intCast(@min(sum, std.math.maxInt(u64) - 1))));
}

fn get_time() u64 {
    return systimer.unit(0).read_extended() / systimer.ticks_per_us();
}

test "ESP time sleep_ms keeps the full millisecond product" {
    if (!@hasDecl(microzig, "radio_test")) return error.SkipZigTest;
    const timeline = systimer.TestTimeline;
    timeline.reset();
    defer timeline.reset();
    const ms = std.math.maxInt(u32);
    const delay_ticks = @as(u52, ms) * 1000 * systimer.ticks_per_us();
    // Every read advances half the requested delay and a little more. Shortening the delay
    // to a u32 product would let the first poll return.
    timeline.set_samples(0, delay_ticks / 4 + systimer.ticks_per_us());
    sleep_ms(ms);
    try std.testing.expectEqual(6, timeline.requests());
}

test "ESP relative deadlines preserve finite timeouts near the extended clock limit" {
    const since: time.Absolute = .from_us(std.math.maxInt(u60));
    const max = std.math.maxInt(u64);
    try std.testing.expectEqual(since.to_us() + 1, deadline_from(since, .from_us(1)).timeout.to_us());
    for ([_]u64{ max - since.to_us(), max }) |duration| {
        const deadline = deadline_from(since, .from_us(duration));
        try std.testing.expectEqual(max - 1, deadline.timeout.to_us());
        try std.testing.expect(!deadline.is_reached_by(since));
    }
    try std.testing.expect(!deadline_from(since, null).can_be_reached());
}

test "ESP time sleep_us never ends early, wherever in a microsecond it starts" {
    if (!@hasDecl(microzig, "radio_test")) return error.SkipZigTest;
    const timeline = systimer.TestTimeline;
    defer timeline.reset();
    const per_us = systimer.ticks_per_us();
    for ([_]u52{ 1, 10, 100 }) |us| {
        for (0..per_us) |phase| {
            timeline.reset();
            const start: u52 = @intCast(100 * per_us + phase);
            timeline.seed_ticks(start);
            sleep_us(us);
            // One counter tick passes with every reading.
            const elapsed = timeline.requests() - 1;
            try std.testing.expect(elapsed >= us * per_us);
            try std.testing.expect(elapsed <= (us + 2) * per_us);
        }
    }
}
