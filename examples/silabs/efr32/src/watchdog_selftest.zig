const mz = @import("microzig");
const frame = @import("selftest.zig");
const hal = mz.hal;
const watchdog = hal.watchdog;
const clocks = hal.clocks;
const time = hal.time;
const buram = mz.chip.peripherals.BURAM;

pub const panic = mz.panic;
pub const microzig_options: mz.Options = .{ .hal = .{ .claims = &.{watchdog.resources()} } };

comptime {
    mz.export_startup();
}

const attempt = 0x5744_4154;
const checkpoint = 0x5744_4348;
const request_us = 100_000;
const setup_us = 10_000;
// Time for a debug probe to halt the chip before each reset arms the watchdog.
const attach_ms = 2_000;

fn read(index: usize) u32 {
    return @backingInt(buram.RET[index].REG.read().RETREG);
}

fn put(index: usize, word: u32) void {
    buram.RET[index].REG.write(.{ .RETREG = @fromBackingInt(word) });
}

fn barrier() void {
    asm volatile ("dsb" ::: .{ .memory = true });
}

fn wait_until(target: u64) void {
    time.sleep_us(@intCast(target -| time.get_time_since_boot()));
}

fn exercise(results: *frame.Results) !void {
    const period = try watchdog.start(request_us, clocks.cpu_deadline(setup_us));
    // The first feed takes longest.
    const started = time.get_time_since_boot();
    try watchdog.feed(clocks.cpu_deadline(watchdog.sync_margin_us));
    const armed = time.get_time_since_boot();
    results.check("first feed", true, "{d} us", .{armed - started});
    const feed_at = started + period.min_us / 2;
    wait_until(feed_at);
    const feed_started = time.get_time_since_boot();
    try watchdog.feed(clocks.cpu_deadline(watchdog.sync_margin_us));
    const feed_done = time.get_time_since_boot();
    const unfed_latest = armed + period.max_us + watchdog.sync_margin_us;
    const fed_earliest = feed_started + period.min_us;
    const valid_window = feed_done < started + period.min_us and unfed_latest < fed_earliest;
    results.check("feed window", valid_window, "period_us={d}..{d}", .{ period.min_us, period.max_us });
    if (!valid_window) return error.InvalidFeedWindow;
    wait_until(unfed_latest + (fed_earliest - unfed_latest) / 2);
    if (time.get_time_since_boot() >= fed_earliest) return error.MissedCheckpoint;
    put(2, checkpoint);
    barrier();
    put(3, ~@as(u32, checkpoint));
    barrier();
    wait_until(feed_done + period.max_us + watchdog.sync_margin_us);
    return error.WatchdogDidNotReset;
}

pub fn main() void {
    clocks.enable(.buram);
    const attempted = read(0) == attempt and read(1) == ~@as(u32, attempt);
    const checked = read(2) == checkpoint and read(3) == ~@as(u32, checkpoint);
    // A debug probe or the reset pin can interrupt a run. Its markers prove nothing.
    const interrupted = hal.power.reset_cause & hal.field_mask(&mz.chip.peripherals.EMU.RSTCAUSE, &.{ "POR", "PIN", "SYSREQ" }) != 0;
    for (0..4) |index| put(index, 0);
    barrier();

    frame.reopen_console();
    var results: frame.Results = .{};
    if (watchdog.caused_reset() or (attempted and !interrupted)) {
        results.check("retained attempt", attempted, "marker", .{});
        results.check("post-feed checkpoint", checked, "marker", .{});
        results.check("WDOG0 reset", watchdog.caused_reset(), "cause=0x{x}", .{hal.power.reset_cause});
    } else {
        time.sleep_ms(attach_ms);
        frame.print("watchdog: arm and feed twice\r\n", .{});
        frame.flush();
        put(0, attempt);
        barrier();
        put(1, ~@as(u32, attempt));
        barrier();
        exercise(&results) catch |err| {
            watchdog.stop(clocks.cpu_deadline(setup_us)) catch {};
            for (0..4) |index| put(index, 0);
            barrier();
            results.check("watchdog reset sequence", false, "{s}", .{@errorName(err)});
        };
    }
    frame.flush();
    results.repeat("watchdog_selftest");
}
