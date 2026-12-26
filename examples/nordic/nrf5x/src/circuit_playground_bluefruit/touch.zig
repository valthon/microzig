//! Report the touch pads A1 to A6 and TX: raw counts, presses and releases.
//! Keep your hands off the pads while the program starts.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const TouchPad = microzig.drivers.input.TouchPad;
const common = @import("circuit_playground");
const touch_pads = common.touch_pads;
const pads = touch_pads.pads;
const TouchStats = common.touch_stats.TouchStats;
const Console = @import("console.zig").Console;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

/// A press takes three readings in a row.
const scan_period_us = 20_000;
const report_period_us = 1_000_000;

const Channel = struct {
    detector: TouchPad,
    /// The first readings, while the detector learns its baseline from them.
    rest: TouchStats = .{},
    latest: touch_pads.Reading = .{ .ticks = 0, .saturated = false },
    /// Why the last reading failed. The other pads go on.
    failure: ?anyerror = null,
    presses: u32 = 0,
    /// Whether the host was last told that the pad is pressed.
    reported: bool = false,
};

pub fn main() void {
    var console = Console.init();
    run(&console) catch |err| console.fail("Touch: {s}", .{@errorName(err)});
}

fn run(console: *Console) !noreturn {
    const sensor: touch_pads.Sensor = try .init();
    var channels: [pads.len]Channel = undefined;
    for (&channels) |*channel| channel.* = .{ .detector = try .init(touch_pads.thresholds) };

    var line: [240]u8 = undefined;
    var pending: []const u8 = &.{};
    var owner = console.identity();
    // Whether the terminal has yet to see the baseline.
    var greet = false;
    var next_scan: u64 = 0;
    var next_report: u64 = 0;
    while (true) {
        console.poll();
        const now = hal.time.get_time_since_boot().to_us();
        if (now >= next_scan) {
            next_scan = now + scan_period_us;
            for (&channels, pads) |*channel, pad| {
                update(sensor, channel, pad);
                console.poll();
            }
        }

        // Never wait for the host here: the scan sets how long a press takes.
        const opened = console.terminal_opened();
        // A new configuration or terminal session drops the line in progress; CDC drops
        // its unsent bytes too.
        const current = console.identity();
        if (!Console.Identity.eql(owner, current)) {
            owner = current;
            pending = &.{};
        }
        const serial = console.serial() orelse {
            pending = &.{};
            continue;
        };
        var input: [16]u8 = undefined;
        const key = serial.read(&input) != 0;
        if (opened or key) greet = true;
        if (pending.len == 0 and is_learned(&channels)) {
            if (greet) {
                greet = false;
                pending = try describe_rest(&line, &channels);
            } else if (try describe_change(&line, &channels)) |change| {
                pending = change;
            } else if (now >= next_report) {
                next_report = now + report_period_us;
                pending = try describe_readings(&line, &channels);
            }
        }
        pending = pending[serial.write(pending)..];
        _ = serial.flush();
    }
}

fn update(sensor: touch_pads.Sensor, channel: *Channel, pad: touch_pads.Pad) void {
    channel.latest = touch_pads.read(sensor, pad.pin) catch |err| {
        channel.failure = err;
        return;
    };
    channel.failure = null;
    if (channel.rest.readings < touch_pads.thresholds.learn)
        channel.rest.add(channel.latest.ticks, channel.latest.saturated);
    if (channel.detector.update(channel.latest.ticks) == .pressed) channel.presses += 1;
}

/// A pad that can't be measured keeps nobody waiting.
fn is_learned(channels: *const [pads.len]Channel) bool {
    for (channels) |channel| {
        if (channel.failure == null and channel.rest.readings < touch_pads.thresholds.learn) return false;
    }
    return true;
}

fn describe_rest(line: []u8, channels: *const [pads.len]Channel) ![]const u8 {
    var writer: std.Io.Writer = .fixed(line);
    try writer.writeAll("baseline at start:");
    for (channels, pads) |channel, pad| {
        if (channel.failure) |err|
            try writer.print(" {s}={s}", .{ pad.name, @errorName(err) })
        else
            try writer.print(" {s}={d}", .{ pad.name, channel.rest.mean() });
    }
    try writer.print(" press=+{d} release=+{d}\r\n", .{ touch_pads.thresholds.press_threshold, touch_pads.thresholds.release_threshold });
    return writer.buffered();
}

/// The first pad whose state the host does not know yet. A press and release
/// while the host is slow show up only in the counts.
fn describe_change(line: []u8, channels: *[pads.len]Channel) !?[]const u8 {
    for (channels, pads) |*channel, pad| {
        const pressed = channel.detector.is_pressed();
        if (pressed == channel.reported) continue;
        channel.reported = pressed;
        return try std.mem.print(line, "{s} {s} reading={d}\r\n", .{
            pad.name, if (pressed) "pressed" else "released", channel.latest.ticks,
        });
    }
    return null;
}

fn describe_readings(line: []u8, channels: *const [pads.len]Channel) ![]const u8 {
    var writer: std.Io.Writer = .fixed(line);
    try writer.writeAll("readings:");
    for (channels, pads) |channel, pad| {
        if (channel.failure) |err|
            try writer.print(" {s}={s}", .{ pad.name, @errorName(err) })
        else
            try writer.print(" {s}={d}{s}", .{ pad.name, channel.latest.ticks, if (channel.latest.saturated) " saturated" else "" });
    }
    try writer.writeAll(" presses:");
    for (channels) |channel| try writer.print(" {d}", .{channel.presses});
    try writer.writeAll("\r\n");
    return writer.buffered();
}
