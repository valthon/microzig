//! Sets the level of the brown-out detector. It first looks at the supply with a detector that resets nothing, and arms the
//! detector only after that. The progress is in RAM that outlives a reset. See README.md for the checks and the record, and
//! "Supply" in docs/design/samd21.md for the driver.
const std = @import("std");
const microzig = @import("microzig");
const self_test = @import("self_test.zig");
const crash_report = @import("crash_report.zig");
const options = @import("self_test_options");
const PlannedResets = @import("planned_resets.zig").PlannedResets;
const usb_console = @import("usb_console.zig");
const hal = microzig.hal;
const board = microzig.board;
const brown_out = hal.brown_out;
const sysctrl = microzig.chip.peripherals.SYSCTRL;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .USB = self_test.usb_interrupt,
        .DMAC = .{ .c = hal.dmac.interrupt },
        .RTC = .{ .c = hal.rtc.interrupt },
    },
};
comptime {
    _ = microzig.export_startup();
}

const name = "brown_out_self_test";
const magic = 0x3132_4f42; // "BO21"

const Check = enum(u5) {
    supply,
    set,
    no_reset,
    refusals,
    // After the resets.
    request,
    /// The detector is armed, and off in each standby.
    standby,
    watchdog,
};

/// Where the test is, for the record of a hang.
const Step = enum(u32) {
    startup,
    /// The detector is on without an action, at the level to come and then at a higher one.
    supply,
    set,
    /// The detector is armed, and the load comes and goes.
    load,
    refusals,
    // `request` and `watchdog` end with a reset.
    request,
    standby,
    watchdog,
    record,
    blink,
};
const resets = [_]Step{ .request, .watchdog };

/// The regulator holds more than this. See the constant.
const config: brown_out.Config = .{ .supply_mv = board.least_supply_mv };

/// Nothing writes to this one.
const StoreFlash = hal.drivers.InternalFlash(.{ .start = options.store_start, .end = options.store_end });

/// What a detector without an action has seen.
const Watch = extern struct {
    level: u32 = 0,
    reads: u32 = 0,
    /// Reads that had the supply below the level, and whether `INTFLAG` has kept one.
    below: u32 = 0,
    kept: u32 = 0,
};

const Error = enum(u32) {
    none,
    supply_too_low,
    timeout,
    detector_off,
    without_reset,
    level_too_low,
    other,
    not_restored,
    /// The driver of the settings store does not say the same as `check`, or it looks at the detector when it should not.
    store_differs,

    fn of(result: anyerror!void) Error {
        result catch |err| return switch (err) {
            error.SupplyTooLow => .supply_too_low,
            error.Timeout => .timeout,
            error.NotRestored => .not_restored,
            error.BrownOutDetectorOff => .detector_off,
            error.BrownOutWithoutReset => .without_reset,
            error.BrownOutLevelTooLow => .level_too_low,
            else => .other,
        };
        return .none;
    }
};

const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 1,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    /// `RCAUSE` at the start of the test, and of one that the test did not expect.
    first_cause: u32 = 0,
    unexpected_cause: u32 = 0,
    /// `DSU.DID`, with the revision of the chip.
    device_id: u32 = 0,
    /// `BOD33` as the image finds it, and the two words of the user row (DS Table 10-7).
    found: u32 = 0,
    user_row: [2]u32 = @splat(0),
    /// At the level to come, and at the highest one below the least supply of the board.
    watches: [2]Watch = @splat(.{}),
    /// `BOD33` after `set`, what `set` returned, and its time in CPU cycles.
    set_value: u32 = 0,
    set_error: Error = .none,
    set_cycles: u32 = 0,
    /// The detector has seen the supply below its level while it was armed.
    armed_kept: u32 = 0,
    /// Of `check` and of the store's flash driver: as found, after `set`, with a low level, without an action, with the detector off.
    check_errors: [5]Error = @splat(.none),
    /// After each of `resets`.
    causes: [resets.len]u32 = @splat(0),
    values: [resets.len]u32 = @splat(0),
    first_error: Error = .none,
    /// Sleeps in standby with the armed detector, then `BOD33` and whether it has seen a low supply.
    standbys: u32 = 0,
    standby_value: u32 = 0,
    standby_kept: u32 = 0,
    reserved: [11]u32 = @splat(0),
    checksum: u32 = 0,

    comptime {
        if (@sizeOf(Record) != 3 * hal.flash.page_size) @compileError("three pages");
    }
};

var record: Record = .{};
var resumed: ?Step = null;
const planned_resets = PlannedResets(Step, Record);

pub fn init() void {
    if (planned_resets.take()) |last| {
        record = last.record;
        resumed = last.step;
    }
    self_test.init(.{ .name = name, .magic = magic, .console = .off });
}

pub fn main() void {
    const cause = microzig.chip.peripherals.PM.RCAUSE.raw;
    const found: u32 = @bitCast(brown_out.read_control());
    if (resumed == null) {
        self_test.region.erase_row(self_test.row) catch {};
        record.first_cause = cause;
        record.found = found;
        record.device_id = microzig.chip.peripherals.DSU.DID.raw;
        record.user_row = @as(*const volatile [2]u32, @ptrFromInt(0x0080_4000)).*;
        // The detector must not reset this test again and again.
        if (hal.reset.cause() == .brown_out_supply) end_after(cause);
        usb_console.start(name, .live);
        check_without_reset();
        usb_console.stop();
        reset(.request);
    }
    const step = resumed.?;
    const wanted: hal.reset.Cause = switch (step) {
        .request => .system_request,
        .watchdog => .watchdog,
        // It came in one of the steps before.
        else => end_after(cause),
    };
    const at = std.mem.findScalar(Step, &resets, step).?;
    record.causes[at] = cause;
    record.values[at] = found;
    // DS Table 16-2. The level of `set` is gone, so each start of a program has to set it.
    mark(if (step == .request) .request else .watchdog, hal.reset.cause() == wanted and found == record.found);
    if (step == .request) {
        // As before the first one, so that the level could stay.
        if (note(brown_out.set(config)) != .none) finish();
        enter(.standby);
        check_standby();
        reset(.watchdog);
    }
    finish();
}

fn reset(step: Step) noreturn {
    self_test.enter(step);
    planned_resets.save(step, record);
    crash_report.expect_reset();
    if (step == .request) hal.reset.request();
    hal.watchdog.reset();
}

/// After a reset that the test did not cause.
fn end_after(cause: u32) noreturn {
    record.unexpected_cause = cause;
    mark(.no_reset, false);
    finish();
}

fn finish() noreturn {
    planned_resets.forget();
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

/// Keeps the first error.
fn note(result: anyerror!void) Error {
    const err: Error = .of(result);
    if (record.first_error == .none) record.first_error = err;
    return err;
}

fn enter(step: Step) void {
    self_test.enter(step);
    // For a start after a reset by the detector.
    planned_resets.save(step, record);
}

fn check_without_reset() void {
    record.check_errors[0] = check_guard();
    enter(.supply);
    if (note(Pixels.init()) != .none) finish();
    const level = brown_out.level_of(config);
    const is_good = watch(&record.watches[0], level) and watch(&record.watches[1], highest_level());
    mark(.supply, is_good);
    // Nothing has armed the detector so far. Without this measurement nothing does.
    if (!is_good) {
        _ = note(brown_out.restore(@bitCast(record.found)));
        finish();
    }

    enter(.set);
    const start = hal.time.get_ticks();
    record.set_error = note(brown_out.set(config));
    record.set_cycles = self_test.narrow(u32, hal.time.get_ticks() - start);
    record.set_value = @bitCast(brown_out.read_control());
    const found: brown_out.Control = @bitCast(record.found);
    const expected: brown_out.Control = .{ .enable = true, .hysteresis = true, .action = .reset, .run_in_standby = found.run_in_standby, .level = level };
    record.check_errors[1] = check_guard();
    mark(.set, record.set_error == .none and record.set_value == @as(u32, @bitCast(expected)) and record.check_errors[1] == .none);

    enter(.load);
    clear_kept();
    for (0..load_steps) |step| put_load(step);
    record.armed_kept = kept();
    // A reset would have come between.
    mark(.no_reset, record.armed_kept == 0);

    enter(.refusals);
    _ = note(brown_out.set(.{ .supply_mv = board.least_supply_mv, .floor_mv = 1620 }));
    record.check_errors[2] = check_guard();
    _ = note(brown_out.configure(.{ .enable = true, .hysteresis = true, .level = level }));
    record.check_errors[3] = check_guard();
    _ = note(brown_out.configure(.{ .level = level }));
    record.check_errors[4] = check_guard();
    mark(.refusals, std.mem.eql(Error, record.check_errors[2..], &.{ .level_too_low, .without_reset, .detector_off }));
    _ = note(brown_out.set(config));
}

/// Whether the detector guards the flash.
/// A settings store starts only then, unless the program says that something else guards the supply.
fn check_guard() Error {
    const err: Error = .of(brown_out.check());
    _ = StoreFlash.init(.{ .supply_guard = .elsewhere }) catch return .store_differs;
    var of_store: Error = .none;
    if (StoreFlash.init(.{})) |_| {} else |refusal| of_store = .of(refusal);
    if (of_store != err) return .store_differs;
    return err;
}

/// The detector starts again at the end of each standby, and must not take its own start for a low supply.
fn check_standby() void {
    if (note(hal.rtc.init()) != .none) return;
    clear_kept();
    for (0..sleep_count) |_| {
        const slept = hal.power.sleep(.standby, .from_us(hal.time.get_time_since_boot().to_us() + sleep_us), Nothing{}) catch |err| {
            _ = note(err);
            return;
        };
        if (slept.depth == .standby) record.standbys += 1;
    }
    record.standby_kept = kept();
    record.standby_value = @bitCast(brown_out.read_control());
    mark(.standby, record.standbys == sleep_count and record.standby_kept == 0 and record.standby_value == record.set_value);
}

const sleep_count = 50;
/// The first one waits for the write that has fed the watchdog, which can take 7.5 ms, and has to sleep after it.
const sleep_us = 20_000;

const Nothing = struct {
    pub fn ready(_: Nothing) bool {
        return false;
    }
};

/// The highest one that no regular supply of the board trips.
fn highest_level() u6 {
    const group: brown_out.Group = .of(@intCast(microzig.chip.peripherals.DSU.DID.read().REVISION));
    var level = brown_out.level_of(config);
    while (group.rising_max_mv(level + 1)) |mv| : (level += 1) {
        if (mv > board.least_supply_mv) break;
    }
    return level;
}

fn watch(result: *Watch, level: u6) bool {
    result.level = level;
    if (note(brown_out.configure(.{ .enable = true, .hysteresis = true, .level = level })) != .none) return false;
    // Longer than the start-up time of the detector.
    hal.time.sleep_ms(1);
    clear_kept();
    for (0..load_steps) |step| {
        set_pixels(step);
        const start = hal.time.get_ticks();
        while (hal.time.get_ticks() - start < load_ms * (hal.clocks.main_hz / 1000)) {
            const status = brown_out.read_status();
            result.reads += 1;
            if (!status.ready or status.below) result.below += 1;
        }
    }
    result.kept = kept();
    return result.below == 0 and result.kept == 0;
}

/// `INTFLAG` keeps each rise of `PCLKSR.BOD33DET` (DS 17.8.3).
fn kept() u32 {
    return @intFromBool(sysctrl.INTFLAG.read().BOD33DET != 0);
}

fn clear_kept() void {
    // Only a one clears a flag. BOD33DET is bit 10.
    sysctrl.INTFLAG.write_raw(1 << 10);
}

// The load: the pixels go on and off, next to the host on USB.

const Pixels = hal.ws2812.Ws2812(.{ .sercom = 5, .data = board.neopixels, .led_count = 10 });
const load_ms = 50;
const load_steps = 60;
/// Full brightness is 255. All ten at full white could take more than a USB port has to give.
const brightness = 64;

fn put_load(step: usize) void {
    set_pixels(step);
    hal.time.sleep_ms(load_ms);
}

fn set_pixels(step: usize) void {
    const value: u8 = if (step % 2 == 0) brightness else 0;
    const colors: [10]hal.ws2812.Color = @splat(.{ .r = value, .g = value, .b = value });
    _ = note(Pixels.write(&colors));
}
