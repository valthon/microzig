const std = @import("std");
const microzig = @import("microzig");
const capture = @import("capture.zig");
const Console = @import("console.zig").Console;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

/// Buffers to discard at the start.
const settling_buffers = capture.settling_samples / capture.buffer_len;

pub fn main() void {
    var console = Console.init();
    while (console.serial() == null) console.poll();

    var microphone = capture.Capture.init(.default) catch |err| console.fail("PDM init: {s}", .{@errorName(err)});
    report(&console, &microphone) catch |err| {
        const stopped = if (microphone.stop()) |_| true else |_| false;
        console.fail("PDM capture stopped: {s}, DMA released={}", .{ @errorName(err), stopped });
    };
}

fn report(console: *Console, microphone: *capture.Capture) !noreturn {
    try microphone.start();
    var sequence: u64 = 0;
    var dropped: u64 = 0;
    var line: [144]u8 = undefined;
    var pending: []const u8 = &.{};
    var owner = console.identity();
    while (true) {
        if (try microphone.poll()) |buffer| {
            sequence += 1;
            if (sequence > settling_buffers) {
                if (pending.len != 0 or console.serial() == null) {
                    dropped += 1;
                } else {
                    const levels = measure(buffer);
                    pending = try std.fmt.bufPrint(&line, "buffer={d} rms={d:.1} dBFS peak={d:.1} dBFS skipped_reports={d}\r\n", .{
                        sequence, levels.rms, levels.peak, dropped,
                    });
                }
            }
        }

        console.poll();
        // A new configuration or terminal session drops the line in progress; CDC drops
        // its unsent bytes too.
        const current = console.identity();
        if (!Console.Identity.eql(owner, current)) {
            owner = current;
            if (pending.len != 0) dropped += 1;
            pending = &.{};
        }
        if (console.serial()) |serial| {
            pending = pending[serial.write(pending)..];
            _ = serial.flush();
        } else if (pending.len != 0) {
            pending = &.{};
            dropped += 1;
        }
    }
}

fn measure(buffer: []const i16) struct { rms: f32, peak: f32 } {
    var sum: u64 = 0;
    var peak: u32 = 0;
    for (buffer) |sample| {
        const amplitude = @abs(@as(i32, sample));
        peak = @max(peak, amplitude);
        sum += amplitude * amplitude;
    }
    const full_scale = 32768.0;
    const mean_square = @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(buffer.len));
    return .{
        .rms = if (sum == 0) -std.math.inf(f32) else 10 * @log10(mean_square / (full_scale * full_scale)),
        .peak = if (peak == 0) -std.math.inf(f32) else 20 * @log10(@as(f32, @floatFromInt(peak)) / full_scale),
    };
}
