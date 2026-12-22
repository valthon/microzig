//! When does EasyDMA read the pointer of the next sequence? The audio output
//! assumes that this is no earlier than `SEQEND` of the running one
//! (docs/design/nrf52840-pwm-audio-touch.md, "Audio: hand-over"). Delay the
//! interrupt so that it hands a buffer over around that moment, and look at the
//! pin to see which buffer is played. The amplifier stays muted.
const std = @import("std");
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const common = @import("circuit_playground");
const result_name = common.result_name;
const stopwatch = common.stopwatch;
const handover = @import("handover.zig");
const Probe = @import("probe.zig").Probe;

const frames = 128;
const queue_frames = 4096;
const options: hal.pwm_audio.Options = .{ .instance = .pwm0, .rate_hz = 16_000, .frames = frames, .queue_capacity = queue_frames };
const Output = hal.pwm_audio.Output(options);
comptime {
    const format = hal.pwm_audio.choose_format(options.rate_hz, options.min_carrier_hz) catch unreachable;
    if (format.countertop != handover.pwm_period) @compileError("the samples of the pin assume another PWM period");
}
const ticks_per_buffer = frames * stopwatch.ticks_per_us * 1_000_000 / Output.achieved_rate_hz;

/// Holds the DMA buffers.
var output: Output = undefined;

/// How long the interrupt waits, in ticks from its entry. Zero is not at all.
/// Set by the foreground, cleared by the interrupt.
var delay: u32 = 0;
/// The length of the last interrupt that did not wait.
var usual_ticks: u32 = 0;
/// Written by the interrupt before it clears `delay`.
var late: Late = undefined;

const Late = struct {
    /// Ticks from the entry of the interrupt to its end.
    end: u32,
    resynced: bool,
    /// The buffer that was handed over.
    buffer: u32,
};
/// Samples written to the queue since `start`, in whole buffers.
var written: u32 = 0;

pub fn interrupt() callconv(.c) void {
    const entry = stopwatch.now_in_interrupt();
    const wait = @atomicLoad(u32, &delay, .acquire);
    if (wait == 0) {
        output.interrupt();
        @atomicStore(u32, &usual_ticks, stopwatch.now_in_interrupt() -% entry, .monotonic);
        return;
    }
    while (stopwatch.now_in_interrupt() -% entry < wait) {}
    const before = output.status().resyncs;
    output.interrupt();
    const end = stopwatch.now_in_interrupt() -% entry;
    const after = output.status();
    late = .{
        .end = end,
        .resynced = after.resyncs != before,
        .buffer = (written - @as(u32, @intCast(after.queued))) / frames - 1,
    };
    @atomicStore(u32, &delay, 0, .release);
}

pub fn late_handover(probe: *Probe) !void {
    board.speaker_enable.put(0);
    board.speaker_enable.set_direction(.out);
    try stopwatch.start();
    defer stopwatch.stop();
    try output.init(.{ .pin = board.speaker_audio, .clock = hal.drivers.clock_device() });
    defer output.deinit() catch {}; // Only `Busy`, after `stop` has reported why.
    written = 0;
    @atomicStore(u32, &delay, 0, .release);
    refill();
    try output.start(.from_ms(20));
    // PWM drives the pin; the input buffer shows its level.
    board.speaker_audio.set_input_buffer(.connect);
    defer board.speaker_audio.set_input_buffer(.disconnect);
    var progress: Progress = .{};
    const swept = sweep(probe, &progress);
    const status = output.status();
    const starts = @atomicLoad(u32, &output.starts, .monotonic);
    const stopped = output.stop();
    if (std.meta.eql(swept, error.Disconnected)) return error.Disconnected;
    const totals = progress.totals;
    try probe.print("late_handover new={d} resync={d} stale={d} unclear={d} last_target={d} us starts={d} queued={d} underruns={d} resyncs={d} sweep={s} stop={s}", .{
        totals[0],     totals[1],        totals[2],      totals[3],          progress.target_us,   starts,
        status.queued, status.underruns, status.resyncs, result_name(swept), result_name(stopped),
    });
    try swept;
    try stopped;
}

/// Counts for each `handover.Outcome`, and how late the last hand-over was meant
/// to end.
const Progress = struct { totals: [4]u32 = @splat(0), target_us: i32 = 0 };

fn sweep(probe: *Probe, progress: *Progress) !void {
    // Around the last PWM period of the buffer, 16 us, which SEQEND starts.
    var target_us: i32 = -45;
    while (target_us <= 15) : (target_us += 1) {
        progress.target_us = target_us;
        const underruns = output.status().underruns;
        refill();
        // Let a resynchronization settle, and the usual length be measured.
        try wait_starts(probe, 6);
        const length = @atomicLoad(u32, &usual_ticks, .monotonic);
        const end: u32 = @intCast(@as(i32, ticks_per_buffer) + target_us * stopwatch.ticks_per_us);
        if (length >= end) return error.InterruptTooLong;
        // No USB from here to the last sample, which is some 20 ms.
        @atomicStore(u32, &delay, end - length, .release);
        const expires = common.deadline(50_000);
        while (@atomicLoad(u32, &delay, .acquire) != 0)
            if (expires.is_reached_by(hal.time.get_time_since_boot())) return error.PlaybackStopped;

        // The buffer in question starts now and lasts 8 ms.
        hal.time.sleep_ms(2);
        const level = sample_level(3_000);
        const outcome = handover.judge(late.resynced, handover.is_high(late.buffer), level.high_percent);
        progress.totals[@backingInt(outcome)] += 1;
        try probe.print("late_handover end={d} ns from the buffer's end buffer={d} high={d}% expected={s} result={s} reads={d} underruns={d}", .{
            @divTrunc((@as(i32, @intCast(late.end)) - ticks_per_buffer) * 1000, stopwatch.ticks_per_us),
            late.buffer,
            level.high_percent,
            if (handover.is_high(late.buffer)) "high" else "low",
            @tagName(outcome),
            level.reads,
            output.status().underruns -% underruns,
        });
    }
}

/// Fill the queue with whole buffers of the pattern.
fn refill() void {
    while (queue_frames - output.status().queued >= frames) {
        const level: i16 = if (handover.is_high(written / frames)) 16_000 else -16_000;
        const samples: [frames]i16 = @splat(level);
        written += @intCast(output.write(&samples));
    }
}

fn wait_starts(probe: *Probe, count: u32) !void {
    const first = @atomicLoad(u32, &output.starts, .acquire);
    const expires = common.deadline(200_000);
    while (@atomicLoad(u32, &output.starts, .acquire) -% first < count) {
        if (expires.is_reached_by(hal.time.get_time_since_boot())) return error.PlaybackStopped;
        probe.poll();
    }
}

/// The share of `reads` that found the audio pin high.
const Level = struct { high_percent: u32, reads: u32 };

fn sample_level(us: u32) Level {
    const start = stopwatch.now();
    var planned = start;
    var high: u32 = 0;
    var reads: u32 = 0;
    while (stopwatch.now() -% start < us * stopwatch.ticks_per_us) : (reads += 1) {
        planned = handover.next_sample(planned, stopwatch.now());
        while (@as(i32, @bitCast(planned -% stopwatch.now())) > 0) {}
        high += board.speaker_audio.read();
    }
    return .{ .high_percent = if (reads == 0) 0 else high * 100 / reads, .reads = reads };
}
