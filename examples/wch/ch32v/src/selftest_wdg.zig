const std = @import("std");
const microzig = @import("microzig");
const console = @import("selftest_console.zig");
const hal = microzig.hal;
const watchdog = hal.watchdog;
const backup = hal.backup;
const clock = hal.time;
const peripherals = microzig.chip.peripherals;
const WWDG = peripherals.WWDG;
const journal = @import("selftest_wdg_report.zig");
const retained = @import("selftest_retained.zig");
const magic = journal.magic;
const iwdg_configured = 1;
const early_reset_limit_us = journal.early_reset_limit_us;
const iwdg_timeout_us = 100_000;
const wwdg_prescaler = 3;
const wwdg_reload = 0x7f;
const Stage = enum(u16) { iwdg = 1, late, early };

pub const ch32v_usbd = console.ch32v_usbd;
pub const std_options = microzig.std_options(.{});

pub const microzig_options: microzig.Options = .{ .hal = .{ .timebase = .systick } };

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    const boot_cause = watchdog.reset_cause();
    retained.claim(.wdg, BackupStore{}) catch {};
    console.init();
    while (true) {
        console.wait_for_host();
        run(boot_cause) catch |err| console.print("FAIL watchdog {t}", .{err}) catch continue;
    }
}

const BackupStore = struct {
    pub fn write(_: BackupStore, index: u6, value: u16) !void {
        try backup.write(index, value);
    }
};

const Marker = struct {
    pub fn write_marker(_: Marker, value: u16) !void {
        try backup.write(retained.wdg_marker, value);
    }
};

const Report = struct {
    stage: Stage,
    cause: watchdog.ResetCause,
    failure: ?journal.Failure = null,

    pub fn write_marker(_: Report, value: u16) !void {
        try (Marker{}).write_marker(value);
    }

    pub fn prepare_next(self: Report) !u16 {
        const next: u16 = if (self.pass()) switch (self.stage) {
            .iwdg => @backingInt(Stage.late),
            .late => @backingInt(Stage.early),
            .early => @backingInt(Stage.iwdg),
        } else @backingInt(Stage.iwdg);
        // Retain the completed stage and its successor before the first
        // report line. A report retry still decodes the low byte.
        try backup.write(2, @backingInt(self.stage) | (next << 8));
        return next;
    }

    pub fn enable_clock(_: Report) void {
        hal.clocks.enable_peripheral_clock(.WWDG);
    }

    pub fn read_wdga(_: Report) u1 {
        return WWDG.CTLR.read().WDGA;
    }

    pub fn read_progress(_: Report) u16 {
        return backup.read(retained.shared_progress);
    }

    pub fn write_progress(_: Report, line: u16) !void {
        try backup.write(retained.shared_progress, line);
    }

    fn pass(self: Report) bool {
        if (self.failure != null) return false;
        const elapsed = backup.read(3);
        const evidence = backup.read(4);
        const bounds = reset_sample_bounds(self.stage);
        return elapsed >= bounds.min and elapsed <= bounds.max and switch (self.stage) {
            .iwdg => self.cause.iwdg and !self.cause.wwdg and evidence == iwdg_configured,
            .late => self.cause.wwdg and !self.cause.iwdg and evidence == 3,
            .early => self.cause.wwdg and !self.cause.iwdg and evidence > 0x41,
        };
    }

    pub fn send(self: Report) !bool {
        const passed = self.pass();
        const stage_lines: u16 = if (self.failure != null) 0 else switch (self.stage) {
            .iwdg => 0,
            .late => 2,
            .early => 1,
        };
        try journal.deliver(self, 3 + stage_lines + @intFromBool(self.stage == .early or !passed));
        return passed;
    }

    pub fn send_line(self: Report, line: u16, checkpoint: anytype) !void {
        const cause = self.cause;
        const elapsed = backup.read(3);
        const evidence = backup.read(4);
        if (line == 0) {
            if (self.failure) |failure| return console.print_checkpoint(checkpoint, journal.failure_fmt, .{ failure, self.stage, elapsed });
            const bounds = reset_sample_bounds(self.stage);
            return console.check_checkpoint(checkpoint, self.pass(), "watchdog reset", "{t} ms={} expected={}..{}", .{
                self.stage, elapsed, bounds.min, bounds.max,
            });
        }
        if (line == 1) return console.print_checkpoint(checkpoint, journal.cause_fmt, .{ cause.iwdg, cause.wwdg, cause.software });
        if (line == 2) return console.print_checkpoint(checkpoint, journal.other_cause_fmt, .{ cause.pin, cause.por, cause.lockup });
        if (self.failure == null) switch (self.stage) {
            .late => switch (line) {
                3 => return console.check_checkpoint(checkpoint, evidence & 1 != 0, "WWDG TooEarly", "window=0x41", .{}),
                4 => return console.check_checkpoint(checkpoint, evidence & 2 != 0, "WWDG OutOfRange", "reload=0x3f", .{}),
                else => {},
            },
            .early => if (line == 3) return console.check_checkpoint(checkpoint, self.pass(), "WWDG early feed", "counter=0x{x}", .{evidence}),
            .iwdg => {},
        };
        const wdga = journal.stopped(self);
        try console.check_checkpoint(checkpoint, wdga == 0, "WWDG stopped after reset", "WDGA={}", .{wdga});
    }
};

const NegativeFeeds = struct {
    armed_failure: *?journal.Failure,

    pub fn publish(self: NegativeFeeds) !void {
        try backup.write(retained.wdg_marker, magic);
        watchdog.wwdg.start(.{ .prescaler = wwdg_prescaler, .window = 0x41, .counter = wwdg_reload }) catch |err| {
            try backup.write(retained.wdg_marker, @backingInt(Stage.late));
            return err;
        };
        self.armed_failure.* = .feed_evidence;
    }

    pub fn probe(_: NegativeFeeds, which: journal.Probe) !void {
        const passed = switch (which) {
            .too_early => is_error(watchdog.wwdg.feed(0x7f), error.TooEarly),
            .out_of_range => is_error(watchdog.wwdg.feed(0x3f), error.OutOfRange),
        };
        if (passed) try backup.write(4, backup.read(4) | @as(u16, switch (which) {
            .too_early => 1,
            .out_of_range => 2,
        }));
    }
};

fn run(cause: watchdog.ResetCause) !void {
    const marker = backup.read(retained.wdg_marker);
    const failure = std.enums.fromInt(journal.Failure, marker);
    if (marker == magic or failure != null) {
        const previous = std.enums.fromInt(Stage, backup.read(2) & 0xff) orelse return error.InvalidStage;
        const passed = try journal.report(Report{ .stage = previous, .cause = cause, .failure = failure });
        if (previous == .early or !passed) return;
    }

    const next = std.enums.fromInt(Stage, backup.read(retained.wdg_marker)) orelse .iwdg;
    const ready = @backingInt(next);
    try backup.write(retained.wdg_marker, ready);
    try console.print("Run {t}. Reopen CDC and send a byte after reset.", .{next});
    try backup.write(2, @backingInt(next));
    try backup.write(3, 0);
    try backup.write(4, 0);
    try backup.write(retained.shared_progress, 0);
    watchdog.clear_reset_cause();

    // RM V2.5 §7.2.1 and Table 32-4. Only run in the default software
    // configuration so a system reset leaves the IWDG off.
    if (peripherals.FLASH.OBR.read().IWDGSW == 0) {
        try console.print("FAIL watchdog bench requires software IWDG option IWDGSW=1", .{});
        return;
    }
    var armed_failure: ?journal.Failure = null;
    errdefer if (armed_failure) |failure_tag| reset_after_failure(failure_tag);
    const started = switch (next) {
        .iwdg => start: {
            try backup.write(retained.wdg_marker, magic);
            const started = clock.get_time_since_boot().to_us();
            watchdog.iwdg.start(.{ .timeout_us = iwdg_timeout_us, .bound = .at_least }) catch |err| {
                const raw = microzig.chip.peripherals;
                const status: *volatile microzig.mmio.Mmio(u16) = @ptrCast(&raw.IWDG.STATR);
                try backup.write(retained.wdg_marker, ready);
                const elapsed_us = clock.get_time_since_boot().to_us() - started;
                const rcc_status = raw.RCC.RSTSCKR.raw;
                const iwdg_status = status.raw;
                try console.print("FAIL IWDG start {t}", .{err});
                try console.print("IWDG us={} RCC={x} status={x}", .{ elapsed_us, rcc_status, iwdg_status });
                // Startup never armed. Keep IWDG ready for retry.
                return;
            };
            armed_failure = .iwdg_evidence;
            const armed_at = clock.get_time_since_boot().to_us();
            try backup.write(4, iwdg_configured);
            break :start armed_at;
        },
        .late => start: {
            const failure_tag = journal.invalid_window_failure();
            try journal.retain_failure(Marker{}, failure_tag);
            const rejected_start = watchdog.wwdg.start(.{ .prescaler = wwdg_prescaler, .window = 0x40, .counter = wwdg_reload });
            if (rejected_start) |_| {
                reset_after_failure(failure_tag);
            } else |err| {
                try backup.write(retained.wdg_marker, ready);
                if (err != error.OutOfRange) return err;
            }
            try console.check(true, "WWDG invalid window", "window=0x40", .{});
            try console.print("WWDG tick_pclk_cycles={} pclk_hz={}", .{
                watchdog.wwdg.tick_pclk_cycles(wwdg_prescaler), hal.clocks.get_freqs().pclk1,
            });
            const started = clock.get_time_since_boot().to_us();
            try journal.probe_feeds(NegativeFeeds{ .armed_failure = &armed_failure });
            break :start started;
        },
        .early => start: {
            try backup.write(retained.wdg_marker, magic);
            watchdog.wwdg.start(.{ .prescaler = wwdg_prescaler, .window = 0x41, .counter = wwdg_reload }) catch |err| {
                try backup.write(retained.wdg_marker, ready);
                return err;
            };
            armed_failure = .early_evidence;
            try backup.write(4, WWDG.CTLR.read().T);
            // Intentionally exercise the silicon reset. The HAL refuses this write.
            const started = clock.get_time_since_boot().to_us();
            WWDG.CTLR.write(.{ .WDGA = 1, .T = 0x7f });
            break :start started;
        },
    };

    var last_ms: u16 = 0;
    while (true) {
        const sample = journal.observe(clock.get_time_since_boot().to_us() - started, last_ms, next == .early);
        if (sample.invalidate) {
            armed_failure = .early_evidence;
            try backup.write(4, 0);
        }
        if (sample.ms != last_ms) {
            armed_failure = .elapsed_sample;
            try backup.write(3, sample.ms);
            last_ms = sample.ms;
        }
        if (sample.expired) reset_after_failure(.missing);
    }
}

// An armed trial only returns to the command loop through a system reset.
fn reset_after_failure(failure: journal.Failure) noreturn {
    // Stage was written before arming. Publish the failure in one retained
    // write, then reset without waiting for CDC.
    journal.retain_failure(Marker{}, failure) catch {};
    console.software_reset();
}

const Bounds = struct { min: u16, max: u16 };

fn reset_sample_bounds(stage: Stage) Bounds {
    // The last retained sample is quantized to 1 ms. Allow 2 ms for
    // sampling and the final backup write. IWDG time is sampled after
    // arming: 6000 cycles cover 100–240 ms at 60–25 kHz.
    if (stage == .iwdg) return .{
        .min = iwdg_timeout_us / 1000 - 2,
        .max = (iwdg_timeout_us * 60 / 25 + 999) / 1000 + 1,
    };
    if (stage == .early) return .{ .min = 0, .max = early_reset_limit_us / 1000 - 1 };

    // RM §8.2.1: the first decrement may start partway through a tick.
    // From 0x7f to 0x3f, there are 63 full ticks and up to one partial tick.
    const tick = watchdog.wwdg.tick_pclk_cycles(wwdg_prescaler);
    const pclk1 = hal.clocks.get_freqs().pclk1;
    const full = wwdg_reload - 0x40;
    return .{
        .min = @intCast(@as(u64, full) * tick * 1000 / pclk1 -| 2),
        .max = @intCast((@as(u64, full + 1) * tick * 1000 + pclk1 - 1) / pclk1 + 1),
    };
}

fn is_error(result: anytype, expected: anyerror) bool {
    result catch |err| return err == expected;
    return false;
}
