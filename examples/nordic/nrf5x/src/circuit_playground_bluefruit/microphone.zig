const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const common = @import("circuit_playground");
const Console = @import("console.zig").Console;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

// nRF52840 PS v1.11 §6.15.4. At (32 MHz / 31) / 64, a buffer spans about 63 ms.
// Keep the foreground service gap below half a buffer so a late poll
// cannot mistake a reused DMA pointer for a valid buffer transition.
var samples: [3][1024]i16 align(4) = undefined;
const service_budget_us = 25_000;
/// Buffers to discard at the start, about 2 s. The output removes DC with one pole
/// of about 4096 samples, so the offset of the start reads as a loud sound for
/// several of these. This is measured; the datasheet does not give it.
const settling_buffers = 8 * 4096 / samples[0].len;
const boundary_budget_us = 90_000;

pub fn main() void {
    var console = Console.init();
    while (console.serial() == null) console.poll();

    board.set_peripheral_power(true);
    board.mic_data.set_pull(.down);
    var pdm = hal.pdm.Pdm.init(.{
        .clk = board.mic_clk,
        .din = board.mic_data,
        .edge = board.mic_edge,
    }) catch |err| console.fail("PDM init: {s}", .{@errorName(err)});
    capture(&console, &pdm) catch |err| {
        pdm.request_stop();
        const expires = common.deadline(100_000);
        while (!pdm.take_event(.stopped)) {
            if (expires.is_reached_by(hal.time.get_time_since_boot())) break;
        }
        const stopped = if (pdm.deinit()) |_| true else |_| false;
        console.fail("PDM capture stopped: {s}, DMA released={}", .{ @errorName(err), stopped });
    };
}

fn capture(console: *Console, pdm: *hal.pdm.Pdm) !noreturn {
    try pdm.start(&samples[0]);
    const first = common.deadline(service_budget_us);
    while (!first.is_reached_by(hal.time.get_time_since_boot())) {
        if (pdm.take_event(.started)) break;
    } else return error.StartTimeout;
    try pdm.queue_buffer(&samples[1]);

    var active: usize = 0;
    var started = false;
    var ended = false;
    var last_poll = hal.time.get_time_since_boot().to_us();
    var last_boundary = last_poll;
    var sequence: u64 = 0;
    var dropped: u64 = 0;
    var line: [144]u8 = undefined;
    var pending: []const u8 = &.{};
    var generation = console.device.get_configuration_generation();
    while (true) {
        const now = hal.time.get_time_since_boot().to_us();
        if (now - last_poll >= service_budget_us or now - last_boundary >= boundary_budget_us)
            return error.DmaOverrun;
        last_poll = now;
        if (pdm.take_event(.started)) {
            if (started) return error.DmaOverrun;
            started = true;
        }
        if (pdm.take_event(.end)) {
            if (ended) return error.DmaOverrun;
            ended = true;
        }
        if (started and ended) {
            const completed = active;
            active = (active + 1) % samples.len;
            // The third buffer is free. Keep the completed one out of the
            // DMA queue until the next boundary so measurement owns it.
            try pdm.queue_buffer(&samples[(active + 1) % samples.len]);
            started = false;
            ended = false;
            last_boundary = now;
            sequence += 1;
            if (sequence > settling_buffers) {
                if (pending.len != 0 or console.serial() == null) {
                    dropped += 1;
                } else {
                    const levels = measure(&samples[completed]);
                    pending = try std.fmt.bufPrint(&line, "buffer={d} rms={d:.1} dBFS peak={d:.1} dBFS skipped_reports={d}\r\n", .{
                        sequence, levels.rms, levels.peak, dropped,
                    });
                }
            }
        }

        console.poll();
        const current_generation = console.device.get_configuration_generation();
        if (generation != current_generation) {
            generation = current_generation;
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
