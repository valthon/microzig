//! Measures the watchdog's times, and lets it reset the chip. The progress is in RAM that outlives a reset.
//! See README.md for the checks and the record, and docs/design/samd21-watchdog.md for the driver.
const std = @import("std");
const microzig = @import("microzig");
const options = @import("self_test_options");
const self_test = @import("self_test.zig");
const crash_report = @import("crash_report.zig");
const usb_console = @import("usb_console.zig");
const hal = microzig.hal;
const watchdog = hal.watchdog;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{ .USB = self_test.usb_interrupt, .WDT = .{ .c = watchdog.interrupt } },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u5) {
    warning,
    feed,
    feed_time,
    window,
    stop,
    locked,
    // The resets, in the order of `resets`.
    early_feed,
    time_out,
    window_time_out,
    forced,
    request,
    // After the last reset.
    before_init,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    warning,
    window,
    stop,
    // The console runs in these two.
    feed,
    locked,
    // Each of these ends with a reset.
    early_feed,
    time_out,
    window_time_out,
    forced,
    request,
    // Starts before `hal.init`.
    before_init,
    record,
    blink,
};

const resets = [_]Step{ .early_feed, .time_out, .window_time_out, .forced, .request };

/// The last one is known to synchronize, so it shows that the measurement works.
const Synchronized = enum { config, ewctrl, ctrl };
const synchronized_count = @typeInfo(Synchronized).@"enum".field_names.len;

const name = "watchdog";
const magic = 0x31324457; // "WD21"

/// In place of a cause.
const no_reset = 0xffff_ffff;

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 2,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// 1 + the index in `Error`.
    first_error: u32 = 0,
    /// `RCAUSE` at the start of the test.
    first_cause: u32 = 0,
    /// CPU cycles from the start to the warning after 128 and after 512 watchdog cycles.
    warning_cycles: [2]u32 = @splat(0),
    /// How often the callback came in both.
    warnings: u32 = 0,
    /// Of the watchdog's clock, from the difference of the two.
    clock_hz: u32 = 0,
    /// CPU cycles of the longest feed, one of them right after another.
    feed_cycles: u32 = 0,
    /// CPU cycles until a closed window of 128 watchdog cycles opens, after the start and after a feed.
    opening_cycles: [2]u32 = @splat(0),
    /// `RCAUSE` after each reset, or `no_reset`.
    causes: [resets.len]u32 = @splat(0),
    /// CPU cycles from the start until the warning, and from the start or the early feed until the reset.
    warned_cycles: [resets.len]u32 = @splat(0),
    waited_cycles: [resets.len]u32 = @splat(0),
    /// CPU cycles from a write of each register in `Synchronized` until SYNCBUSY was first and last seen set, or zero.
    /// The data sheet has two answers for CONFIG.
    synchronization_start_cycles: [synchronized_count]u32 = @splat(0),
    synchronization_end_cycles: [synchronized_count]u32 = @splat(0),
    /// CPU cycles from the end of `hal.init` to the warning 256 watchdog cycles after a start before it, and the calls.
    before_init_cycles: u32 = 0,
    before_init_warnings: u32 = 0,
    /// As `warning_cycles`, in the same run.
    before_init_warning_cycles: [2]u32 = @splat(0),
    reserved: [8]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

var record: Record = .{};

/// The step whose reset has started this run.
var resumed: ?Step = null;

const Progress = extern struct {
    saved: Saved,
    /// Written while the step waits for its reset, so apart from the checksum.
    warned_cycles: u32,
    waited_cycles: u32,

    const Saved = extern struct {
        magic: u32 = valid,
        step: Step,
        record: Record,
        checksum: u32 = 0,

        fn crc(saved: *const Saved) u32 {
            return std.hash.Crc32.hash(std.mem.asBytes(saved)[0..@offsetOf(Saved, "checksum")]);
        }
    };

    const valid = 0x474f_5250; // "PROG"

    comptime {
        std.debug.assert(@sizeOf(Progress) <= options.progress_size);
    }
};

/// In RAM that the linker leaves out.
const progress: *volatile Progress = @ptrFromInt(options.progress_address);

/// `step` is about to reset the chip.
fn save(step: Step) void {
    var saved: Progress.Saved = .{ .step = step, .record = record };
    saved.checksum = saved.crc();
    progress.saved = saved;
    progress.warned_cycles = 0;
    progress.waited_cycles = 0;
}

/// Takes the progress of the last run. After power-up the RAM holds anything.
fn take_progress() void {
    const saved = progress.saved;
    progress.saved.magic = 0;
    if (saved.magic != Progress.valid or saved.checksum != saved.crc()) return;
    // The next start stores the hang or the panic instead.
    if (crash_report.crashed()) return;
    record = saved.record;
    resumed = saved.step;
}

pub fn init() void {
    take_progress();
    // `check_without_reset` starts the console.
    self_test.init(.{ .name = name, .magic = magic, .console = .off, .before_hal_init = start_before_init });
}

/// `hal.init` turns off the interrupt line that this start turns on, and has to turn it on again. A step may take as long
/// as any other, so a hang from here on is recorded.
fn start_before_init() void {
    if (resumed != .request) return;
    self_test.enter(Step.before_init);
    if (!note(watchdog.start(.{
        .clock = clock,
        .period = .@"16384",
        .early_warning = .{ .after = .@"256", .callback = warned },
    }))) crash_report.restart();
}

pub fn main() void {
    var next: usize = 0;
    if (resumed) |step| {
        next = std.mem.findScalar(Step, &resets, step).?;
        judge(next);
        next += 1;
    } else {
        self_test.region.erase_row(self_test.row) catch {};
        record.first_cause = raw_cause();
        check_without_reset();
        // The host would see each reset as an unplugged cable.
        usb_console.stop();
    }
    while (next < resets.len) : (next += 1) {
        const step = resets[next];
        self_test.enter(step);
        save(step);
        _ = note(wait_for_reset(step));
        // Only a watchdog that has failed gets here.
        crash_report.restart();
        record.causes[next] = no_reset;
        mark(check_of(next), false);
    }
    if (resumed == .request) check_before_init();
    progress.saved.magic = 0;
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn check_of(reset: usize) Check {
    return @fromBackingInt(@backingInt(Check.early_feed) + @as(u5, @intCast(reset)));
}

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

const Error = watchdog.Error;

/// Keeps the first error, and returns whether there was none.
fn note(result: Error!void) bool {
    result catch |err| {
        if (record.first_error == 0) record.first_error = switch (err) {
            error.Timeout => 1,
            error.ChannelInUse => 2,
            error.ChannelLocked => 3,
            error.AlwaysOn => 4,
        };
        return false;
    };
    return true;
}

fn raw_cause() u32 {
    return microzig.chip.peripherals.PM.RCAUSE.raw;
}

/// The one that crash_report.zig has locked. Nominally a cycle takes a millisecond.
const clock: watchdog.Clock = .{ .generator = .GCLK5, .divider = 32, .lock = true };

/// DS Table 37-56, for the temperatures up to 85 °C, and the tolerance of the CPU clock.
const slowest_cycle = @as(u64, hal.clocks.max_hz) * 32 / 25_559;
const fastest_cycle = @as(u64, hal.clocks.min_hz) * 32 / 38_011;

/// Watchdog cycles. SYNCBUSY stays set for up to six after a write (DS 14.3.1.8). A write acts within them, so the count can
/// begin that long before a start returns, or after a feed. The reads take time too.
const tolerance = 7;

/// `count` cycles of the watchdog and what they took, between two events that no write has delayed. It judges the times
/// around it. Those of another run are no measure, because the CPU clock can have another rate there.
const Ruler = struct {
    count: u32,
    cpu_cycles: u32,

    fn is_plausible(ruler: Ruler) bool {
        return ruler.cpu_cycles >= ruler.count * fastest_cycle and ruler.cpu_cycles <= ruler.count * slowest_cycle;
    }

    /// Whether `cpu_cycles` are `count` cycles of the watchdog.
    fn is_time(ruler: Ruler, cpu_cycles: u32, count: u32) bool {
        const measured = @as(u64, cpu_cycles) * ruler.count;
        return measured >= @as(u64, count - tolerance) * ruler.cpu_cycles and
            measured <= @as(u64, count + tolerance) * ruler.cpu_cycles;
    }
};

var warned_at: std.atomic.Value(u32) = .init(0);
var warnings: std.atomic.Value(u32) = .init(0);

fn warned() void {
    warned_at.store(@truncate(hal.time.get_ticks()), .monotonic);
    _ = warnings.fetchAdd(1, .monotonic);
}

fn check_without_reset() void {
    // With USB off, the CPU clock keeps its rate. The frames of a host would change it in the middle of a measurement.
    self_test.enter(Step.warning);
    const ruler = check_warning();
    crash_report.restart();
    self_test.enter(Step.window);
    check_window(ruler);
    crash_report.restart();

    // A watchdog that goes on resets the chip here, and the next start reports a hang in this step.
    self_test.enter(Step.stop);
    const stopped = note(watchdog.start(.{ .clock = clock, .period = .@"64" })) and watchdog.is_running() and note(watchdog.stop());
    hal.time.sleep_ms(200);
    mark(.stop, stopped and !watchdog.is_running() and measure_synchronization());
    crash_report.restart();

    // Nothing from here on compares a time.
    usb_console.start(name, .live);
    self_test.enter(Step.feed);
    check_feed();
    crash_report.restart();
    self_test.enter(Step.locked);
    const refused = is_locked(watchdog.start(.{ .period = .@"16384" })) and
        is_locked(watchdog.start(.{ .clock = .{ .generator = .GCLK5, .divider = 16 }, .period = .@"16384" }));
    mark(.locked, refused and !watchdog.is_running());
    crash_report.restart();
}

fn check_warning() Ruler {
    const ruler = measure_ruler(&record.warning_cycles);
    record.warnings = warnings.load(.monotonic);
    if (ruler.cpu_cycles != 0) record.clock_hz = @intCast(@as(u64, ruler.count) * hal.clocks.main_hz / ruler.cpu_cycles);
    mark(.warning, record.warnings == 2 and ruler.is_plausible() and ruler.is_time(record.warning_cycles[0], 128));
    return ruler;
}

/// Stores the times until the warnings after 128 and 512 cycles. They start and end alike, so their difference is free
/// of what the start takes. It is zero if something fails.
fn measure_ruler(warning_cycles: *[2]u32) Ruler {
    var works = true;
    inline for (.{ .@"128", .@"512" }, warning_cycles) |after, *cycles| {
        works = note(watchdog.start(.{
            .clock = clock,
            .period = .@"1024",
            .early_warning = .{ .after = after, .callback = warned },
        })) and works;
        const start: u32 = @truncate(hal.time.get_ticks());
        const before = warnings.load(.monotonic);
        // The slowest clock needs 641 ms.
        var timeout: hal.time.Timeout = .init(700_000);
        while (warnings.load(.monotonic) == before and !timeout.expired()) {}
        // A second call would come at once.
        hal.time.sleep_ms(20);
        if (warnings.load(.monotonic) != before) cycles.* = warned_at.load(.monotonic) -% start else works = false;
        works = note(watchdog.stop()) and works;
    }
    return .{ .count = 512 - 128, .cpu_cycles = if (works) warning_cycles[1] -| warning_cycles[0] else 0 };
}

/// The watchdog runs since `start_before_init`, and the time since `hal.init`. That takes less than
/// a cycle, which the tolerance has room for.
fn check_before_init() void {
    // The slowest clock needs 321 ms.
    var timeout: hal.time.Timeout = .init(400_000);
    while (warnings.load(.monotonic) == 0 and !timeout.expired()) {}
    // A second call would come at once.
    hal.time.sleep_ms(20);
    record.before_init_cycles = warned_at.load(.monotonic);
    record.before_init_warnings = warnings.load(.monotonic);
    const ruler = measure_ruler(&record.before_init_warning_cycles);
    mark(.before_init, record.before_init_warnings == 1 and ruler.is_plausible() and
        ruler.is_time(record.before_init_cycles, 256));
    crash_report.restart();
}

/// The watchdog is off and has its clock. Returns whether it is off again. Each write changes what the start in the step
/// `stop` has left in the register, because a write of the same value need not synchronize.
fn measure_synchronization() bool {
    const regs = microzig.chip.peripherals.WDT;
    for (
        std.enums.values(Synchronized),
        &record.synchronization_start_cycles,
        &record.synchronization_end_cycles,
    ) |register, *first, *last| {
        // Six cycles of the slowest clock are 7.5 ms. The rest is for a bit that rises late.
        var timeout: hal.time.Timeout = .init(20_000);
        const start = self_test.cycle_counter();
        switch (register) {
            // The longest period, so that the watchdog is off again long before it ends.
            .config => regs.CONFIG.write(.{
                .PER = @fromBackingInt(@backingInt(watchdog.Period.@"16384")),
                .WINDOW = @fromBackingInt(@backingInt(watchdog.Period.@"16384")),
            }),
            .ewctrl => regs.EWCTRL.write(.{ .EWOFFSET = @fromBackingInt(@backingInt(watchdog.Period.@"8192")) }),
            .ctrl => regs.CTRL.write(.{ .ENABLE = 1, .WEN = 0, .ALWAYSON = 0 }),
        }
        while (true) {
            if (regs.STATUS.read().SYNCBUSY != 0) {
                last.* = self_test.cycles_since(start);
                if (first.* == 0) first.* = last.*;
            }
            if (timeout.expired()) break;
        }
    }
    return note(watchdog.stop()) and !watchdog.is_running();
}

fn is_locked(result: Error!void) bool {
    result catch |err| return err == error.ChannelLocked;
    return false;
}

/// Without the feeds the warning would come in the third round.
fn check_feed() void {
    var works = note(watchdog.start(.{ .clock = clock, .period = .@"512", .early_warning = .{ .after = .@"256" } }));
    for (0..12) |_| {
        hal.time.sleep_ms(100);
        works = works and !watchdog.has_warned();
        if (!works) break;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        for (0..2) |_| {
            const start = self_test.cycle_counter();
            watchdog.feed();
            record.feed_cycles = @max(record.feed_cycles, self_test.cycles_since(start));
        }
    }
    mark(.feed, works and note(watchdog.stop()));
    // One watchdog cycle takes about 48,000 of these, and a write that holds the bus takes up to six of them.
    mark(.feed_time, record.feed_cycles != 0 and record.feed_cycles < 1_000);
}

fn check_window(ruler: Ruler) void {
    var works = note(watchdog.start(.{ .clock = clock, .period = .@"512", .closed_window = .@"128" }));
    for (&record.opening_cycles) |*cycles| {
        works = works and !watchdog.has_warned();
        cycles.* = wait_for_warning(200_000) orelse 0;
        works = works and ruler.is_time(cycles.*, 128);
        if (!works) break;
        // This is safe now, and closes the window again.
        watchdog.feed();
    }
    mark(.window, works and note(watchdog.stop()));
}

/// CPU cycles until the flag is set. Up to 89 s.
fn wait_for_warning(us: u32) ?u32 {
    const start = hal.time.get_ticks();
    var timeout: hal.time.Timeout = .init(us);
    while (!watchdog.has_warned()) if (timeout.expired()) return null;
    return @truncate(hal.time.get_ticks() - start);
}

/// Returns only if the reset does not come. No wait here is longer than the slowest clock needs. Until the watchdog
/// has started with the settings of the step, a reset is a hang.
fn wait_for_reset(step: Step) Error!void {
    switch (step) {
        .early_feed => {
            // The feed is far from both ends of the closed window.
            try watchdog.start(.{ .clock = clock, .period = .@"1024", .closed_window = .@"1024" });
            crash_report.expect_reset();
            hal.time.sleep_ms(100);
            watchdog.feed();
            store_time(500_000);
        },
        .time_out => {
            try watchdog.start(.{ .clock = clock, .period = .@"512", .early_warning = .{ .after = .@"256" } });
            crash_report.expect_reset();
            store_time(2_000_000);
        },
        .window_time_out => {
            try watchdog.start(.{ .clock = clock, .period = .@"512", .closed_window = .@"256" });
            crash_report.expect_reset();
            store_time(2_000_000);
        },
        .forced => {
            try watchdog.start(.{ .clock = clock, .period = .@"16384" });
            crash_report.expect_reset();
            watchdog.reset();
        },
        .request => {
            crash_report.expect_reset();
            hal.reset.request();
        },
        else => unreachable,
    }
}

/// The last value that it stores is the time of the reset.
fn store_time(us: u32) void {
    const start = hal.time.get_ticks();
    var timeout: hal.time.Timeout = .init(us);
    while (!timeout.expired()) {
        const now: u32 = @truncate(hal.time.get_ticks() - start);
        if (progress.warned_cycles == 0 and watchdog.has_warned()) progress.warned_cycles = now;
        progress.waited_cycles = now;
    }
}

/// After the reset of `resets[index]`.
fn judge(index: usize) void {
    const warned_cycles = progress.warned_cycles;
    const waited = progress.waited_cycles;
    record.causes[index] = raw_cause();
    record.warned_cycles[index] = warned_cycles;
    record.waited_cycles[index] = waited;
    const step = resets[index];
    const expected: hal.reset.Cause = if (step == .request) .system_request else .watchdog;
    mark(check_of(index), hal.reset.cause() == expected and switch (step) {
        .early_feed => waited != 0 and waited <= tolerance * slowest_cycle,
        .time_out => is_expiry(warned_cycles, waited, 256) and is_promised(waited, .{ .clock = clock, .period = .@"512" }),
        .window_time_out => is_expiry(warned_cycles, waited, 512),
        .forced, .request => true,
        else => unreachable,
    });
}

/// Whether the warning came after 256 cycles, and the reset `count` cycles after it.
fn is_expiry(warned_cycles: u32, waited: u32, count: u32) bool {
    const ruler: Ruler = .{ .count = count, .cpu_cycles = waited -| warned_cycles };
    return ruler.is_plausible() and ruler.is_time(warned_cycles, 256);
}

/// Whether the driver's `times` cover a time-out.
fn is_promised(waited: u32, comptime config: watchdog.Config) bool {
    const times = comptime watchdog.times(config);
    return waited >= times.feed_before_us * hal.clocks.min_hz / 1_000_000 and
        waited <= times.resets_by_us * hal.clocks.max_hz / 1_000_000;
}
