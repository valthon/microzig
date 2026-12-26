const microzig = @import("microzig");
const console = @import("selftest_console.zig");
const reports = @import("selftest_wdg_report.zig");
const retained = @import("selftest_retained.zig");
const hal = microzig.hal;
const backup = hal.backup;
const Rtc = hal.rtc.Rtc;
const clock = hal.time;
const Duration = microzig.drivers.time.Duration;

const magic = 0x5254;
const initial_marker = magic - 2;
const reset_pending = magic - 1;
const snapshot_ready = magic + 1;
const retention_lines = 3;
const counter_before_reset = 0x0123_0000;
// Eight times the default LSI rate, so the warm-boot rate check cannot pass
// on the pre-reset prescaler anywhere in the LSI range.
const fast_prescaler = 4_874;
const warm_window_ms = 4_000;

pub const ch32v_usbd = console.ch32v_usbd;
pub const std_options = microzig.std_options(.{});

pub const microzig_options: microzig.Options = .{ .hal = .{ .timebase = .systick } };

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    retained.claim(.rtc, BackupStore{}) catch {};
    console.init();
    while (true) {
        console.wait_for_host();
        run() catch |err| console.print("FAIL RTC {t}", .{err}) catch continue;
    }
}

const BackupStore = struct {
    pub fn write(_: BackupStore, index: u6, value: u16) !void {
        try backup.write(index, value);
    }
};

fn run() !void {
    const marker = backup.read(retained.rtc_marker);
    if (marker == reset_pending) return prompt_reset();
    if (marker < magic or marker > snapshot_ready + retention_lines)
        try backup.write(retained.rtc_marker, initial_marker);
    const timeout: Duration = .from_ms(10);
    {
        const rtc = try Rtc.init(.{ .source = .lsi }, timeout);
        defer rtc.deinit();
        if (marker >= magic and marker <= snapshot_ready + retention_lines) {
            if (marker == magic) {
                const count = try rtc.counter();
                const cause = hal.watchdog.reset_cause();
                // The RTC ran on fast_prescaler before the reset; init must
                // have restored the default rate.
                const start = clock.get_time_since_boot().to_us();
                console.poll_for(.from_ms(warm_window_ms));
                const ticks = (try rtc.counter()) -% count;
                const elapsed = clock.get_time_since_boot().to_us() - start;
                const rate_ok = lsi_ticks_in_range(ticks, elapsed);
                try backup.write(7, @truncate(count));
                try backup.write(8, @truncate(count >> 16));
                try backup.write(retained.shared_progress, @as(u16, @intFromBool(cause.software)) |
                    (@as(u16, @intFromBool(rate_ok)) << 1) | (@as(u16, @min(ticks, 0xff)) << 8));
                try backup.write(retained.rtc_marker, snapshot_ready);
            }
            try reports.deliver(RetentionReport{}, retention_lines);
            try backup.write(retained.rtc_marker, initial_marker);
            return;
        }

        if (Rtc.init(.{ .source = .lsi }, timeout)) |extra| {
            extra.deinit();
            try console.check(false, "RTC Busy", "second init succeeded", .{});
            return;
        } else |err| {
            try console.check(err == error.Busy, "RTC Busy", "{t}", .{err});
        }

        const before_timeout = try rtc.counter();
        const late_write = rtc.set_counter(before_timeout +% 0x10000, .from_us(0));
        const rejected = if (late_write) |_| false else |err| err == error.Timeout;
        const after_timeout = try rtc.counter();
        try console.check(rejected and after_timeout -% before_timeout <= 1, "RTC expired write", "old={} new={}", .{ before_timeout, after_timeout });

        const status = &microzig.chip.peripherals.RTC.CTLRL;
        var saw_transition = false;
        var sync_us: u64 = 0;
        for (0..4) |_| {
            const was_set = status.read().RSF != 0;
            const start_resync = clock.get_time_since_boot().to_us();
            const saw_clear = try rtc.resync();
            const now_set = status.read().RSF != 0;
            sync_us = clock.get_time_since_boot().to_us() - start_resync;
            saw_transition = was_set and saw_clear and now_set and sync_us <= rtc.sync_us;
            if (saw_transition) break;
        }
        try console.check(saw_transition, "Resync", "edge={} us={} lim={}", .{
            saw_transition, sync_us, rtc.sync_us,
        });

        // Count over ten seconds.
        const initial = try rtc.counter();
        const start = clock.get_time_since_boot().to_us();
        console.poll_for(.from_ms(10_000));
        const count = (try rtc.counter()) -% initial;
        const elapsed = clock.get_time_since_boot().to_us() - start;
        const range = lsi_tick_range(elapsed);
        try console.check(lsi_ticks_in_range(count, elapsed), "RTC LSI", "ticks={}", .{count});
        try console.print("RTC LSI us={}", .{elapsed});
        try console.print("RTC LSI expected={}..{}", .{ range.min, range.max });

        const old_alarm = (try rtc.counter()) +% 1;
        try rtc.set_alarm(old_alarm, timeout);
        const old_deadline = clock.deadline_after(.from_ms(4000));
        while (status.read().ALRF == 0) {
            console.poll();
            old_deadline.check(clock.get_time_since_boot()) catch break;
        }
        const old_pending = status.read().ALRF != 0;
        const now = try rtc.counter();
        try rtc.set_alarm(now +% 2, timeout);
        const old_cleared = !rtc.take_flags().alarm;
        try console.check(old_pending and old_cleared, "RTC alarm replacement", "pending={} clear={}", .{ old_pending, old_cleared });
        const end_alarm = clock.deadline_after(.from_ms(4000));
        var alarm = false;
        while (!alarm) {
            console.poll();
            alarm = rtc.take_flags().alarm;
            end_alarm.check(clock.get_time_since_boot()) catch break;
        }
        try console.check(alarm, "RTC alarm", "target={} count={}", .{ now +% 2, try rtc.counter() });
    }
    try check_init_error(Rtc.init(.{ .source = .lse }, timeout), error.SourceLocked, "RTC SourceLocked");
    // Supply an explicit frequency to compile this negative test. The missing
    // divider is rejected before an oscillator is enabled.
    try check_init_error(Rtc.init(.{ .source = .{ .hse = .{} }, .hse_frequency = 8_000_000 }, timeout), error.LotDependent, "RTC LotDependent");
    // Model firmware that ran the RTC on another prescaler before a reset.
    // The next init must commit its own prescaler and keep the counter.
    const resumed = try Rtc.init(.{ .source = .lsi, .prescaler = fast_prescaler }, timeout);
    defer resumed.deinit();
    try resumed.set_counter(counter_before_reset, timeout);
    try backup.write(6, 0xa55a);
    try backup.write(retained.rtc_marker, reset_pending);
    try prompt_reset();
}

fn prompt_reset() !void {
    try console.print("RTC resetting. Reopen CDC and send a byte.", .{});
    // The bench capture lost every line printed in the seconds before this
    // reset. Keep serving USB for a while so the host can read them first.
    console.poll_for(.from_ms(1000));
    hal.watchdog.clear_reset_cause();
    try backup.write(retained.rtc_marker, magic);
    console.software_reset();
}

const RetentionReport = struct {
    pub fn read_progress(_: RetentionReport) u16 {
        return backup.read(retained.rtc_marker) - snapshot_ready;
    }

    pub fn write_progress(_: RetentionReport, line: u16) !void {
        try backup.write(retained.rtc_marker, snapshot_ready + line);
    }

    pub fn send_line(_: RetentionReport, line: u16, checkpoint: anytype) !void {
        const flags = backup.read(retained.shared_progress);
        const software = flags & 1 != 0;
        switch (line) {
            0 => {
                const rate_ok = flags & 2 != 0;
                const ticks = flags >> 8;
                try console.check_checkpoint(checkpoint, software and rate_ok, "RTC warm prescaler", "ticks={} in {} ms", .{ ticks, warm_window_ms });
            },
            1 => {
                const count = (@as(u32, backup.read(8)) << 16) | backup.read(7);
                try console.check_checkpoint(checkpoint, software and count >= counter_before_reset, "RTC reset retention", "sw={} old={x} now={x}", .{ software, counter_before_reset, count });
            },
            2 => {
                const data = backup.read(6);
                try console.check_checkpoint(checkpoint, software and data == 0xa55a, "backup reset retention", "data=0x{x}", .{data});
            },
            else => unreachable,
        }
    }
};

// Default LSI prescaler divides by 39_000. The LSI bounds come from DS V2.7
// Table 4-14; the unknown phase at the first sample admits one tick of
// quantization on either side.
fn lsi_tick_range(elapsed_us: u64) struct { min: u64, max: u64 } {
    return .{
        .min = elapsed_us * 25_000 / (39_000 * 1_000_000),
        .max = (elapsed_us * 60_000 + 39_000 * 1_000_000 - 1) / (39_000 * 1_000_000),
    };
}

fn lsi_ticks_in_range(ticks: u32, elapsed_us: u64) bool {
    const range = lsi_tick_range(elapsed_us);
    return ticks >= range.min and ticks <= range.max;
}

fn check_init_error(result: hal.rtc.Error!Rtc, expected: hal.rtc.Error, comptime name: []const u8) !void {
    if (result) |rtc| {
        rtc.deinit();
        try console.check(false, name, "init succeeded", .{});
    } else |err| {
        try console.check(err == expected, name, "{t}", .{err});
    }
}
