//! Continuous 16-bit PCM playback on one pin through an nRF52840 PWM instance and EasyDMA.
//! Design and invariants: docs/design/nrf52840-pwm-audio-touch.md.
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const gpio = @import("gpio.zig");
const pwm = @import("pwm.zig");

const Digital_IO = microzig.drivers.base.Digital_IO;
const ClockDevice = microzig.drivers.base.ClockDevice;
const Duration = microzig.drivers.time.Duration;

const clock_hz = 16_000_000;
const max_repeats = 64;

pub const Options = struct {
    /// The PWM instance the output owns from `init` to `deinit`. Route its interrupt
    /// (`pwm.Pwm.interrupt`) to `Output.interrupt`.
    instance: pwm.Pwm,
    rate_hz: u32,
    /// The PWM frequency is this or higher. A lower one gives more amplitude steps. It must stay
    /// well above hearing, and can change how much an amplifier without an input filter hisses.
    min_carrier_hz: u32 = 62_500,
    /// Samples in one buffer. The interrupt has one buffer's duration to refill the next one,
    /// and holds this many samples on its stack while it does.
    frames: u16 = 128,
    /// Samples `write` can queue ahead, a power of two.
    queue_capacity: u32 = 1024,
};

/// A pin that silences the amplifier while it is at `active`.
pub const Mute = struct {
    io: Digital_IO,
    active: Digital_IO.State,
};

pub const Config = struct {
    pin: gpio.Pin,
    mute: ?Mute = null,
    clock: ClockDevice,
};

pub const Phase = enum { off, playing, stopping };

pub const Status = struct {
    phase: Phase,
    /// Samples waiting to be played.
    queued: usize,
    /// Buffers the queue could not fill.
    underruns: u32,
    /// Times playback was stopped and started again because the interrupt ran too late.
    resyncs: u32,
    /// Queued samples that such a restart lost.
    dropped: u32,
};

/// How one sample becomes PWM periods.
pub const Format = struct {
    /// PWM periods for each sample.
    repeats: u8,
    countertop: u15,

    pub fn rate_hz(format: Format) u32 {
        const cycles = @as(u32, format.repeats) * format.countertop;
        return (clock_hz + cycles / 2) / cycles;
    }
};

/// The format whose rate is nearest, with the largest COUNTERTOP among equals.
pub fn choose_format(rate_hz: u32, min_carrier_hz: u32) error{UnsupportedRate}!Format {
    if (rate_hz == 0 or min_carrier_hz == 0) return error.UnsupportedRate;
    const max_countertop = @min(clock_hz / min_carrier_hz, std.math.maxInt(u15));
    var best: Format = undefined;
    var best_error: u64 = std.math.maxInt(u64);
    for (1..max_repeats + 1) |repeats| {
        const cycles = repeats * @as(u64, rate_hz);
        const countertop = (clock_hz + cycles / 2) / cycles;
        // PS PWM, COUNTERTOP: 3 is the lowest.
        if (countertop < 3) break;
        if (countertop > max_countertop) continue;
        const product = countertop * cycles;
        const rate_error = @max(product, clock_hz) - @min(product, clock_hz);
        if (rate_error < best_error) {
            best_error = rate_error;
            best = .{ .repeats = @intCast(repeats), .countertop = @intCast(countertop) };
        }
    }
    // Reject an error above half a percent.
    if (best_error > clock_hz / 200) return error.UnsupportedRate;
    return best;
}

/// Falling-edge polarity (bit 15), so the compare value is the high time. Mid-scale is silence.
pub fn sample_word(countertop: u15, sample: i32) u16 {
    const compare = countertop / 2 + ((sample * countertop) >> 16);
    return 0x8000 | @as(u16, @intCast(std.math.clamp(compare, 1, countertop - 1)));
}

/// Fill the periods of one sample in equal steps from the previous one.
pub fn interpolate(countertop: u15, previous: i16, sample: i16, words: []u16) void {
    const step = @as(i32, sample) - previous;
    for (words, 1..) |*word, k|
        word.* = sample_word(countertop, previous + @divTrunc(step * @as(i32, @intCast(k)), @as(i32, @intCast(words.len))));
}

/// Playback of a queue of samples. The driver holds the EasyDMA buffers, so an initialized value
/// must stay where it is, in data RAM. All calls but `interrupt` belong to one foreground context.
pub fn Output(comptime options: Options) type {
    const format = choose_format(options.rate_hz, options.min_carrier_hz) catch
        @compileError(std.fmt.comptimePrint("no PWM format plays {d} Hz within half a percent with a carrier of at least {d} Hz", .{ options.rate_hz, options.min_carrier_hz }));
    const words_per_buffer = @as(u32, options.frames) * format.repeats;
    if (words_per_buffer > std.math.maxInt(u15))
        @compileError("a buffer holds more PWM words than one sequence");
    // Anomaly 183: a one-word sequence 1 raises a false SEQEND with the LOOPSDONE shortcuts.
    if (words_per_buffer < 2)
        @compileError("a buffer needs at least two PWM words");

    return struct {
        const Self = @This();
        const instance = options.instance;
        const line = instance.interrupt();

        /// The rate playback really has.
        pub const achieved_rate_hz = format.rate_hz();
        pub const Queue = microzig.drivers.audio.SampleQueue(options.queue_capacity);
        const Buffer = struct { words: [words_per_buffer]u16 align(4) };

        queue: Queue,
        /// Two buffers for each sequence. EasyDMA may read the one `named` picks.
        buffers: [2][2]Buffer,
        named: [2]u1,
        mute: ?Mute,
        clock: ClockDevice,

        /// Foreground only.
        phase: Phase,
        /// `dropped` as of the last `start` or `flush`.
        reported_drops: u32,

        /// Owned by the interrupt while its line is enabled, else by the foreground.
        recovery: enum { idle, playing, resyncing },
        /// The sequence whose start comes next.
        next: u1,
        /// Sequence 0 has not started since the restart.
        first: bool,
        /// The last sample converted, where interpolation starts.
        previous: i16,

        /// Written by the foreground: refills may take from the queue.
        released: bool,
        /// Written by the interrupt.
        resyncs: u32,
        dropped: u32,
        /// Sequence starts seen.
        starts: u32,

        /// Mute the amplifier, then take the PWM instance and the pin, which idles low.
        pub fn init(output: *Self, config: Config) (Digital_IO.WriteError || error{ Busy, InvalidConfig, InvalidSequence, Disabled, NotInRam })!void {
            output.* = .{
                .queue = .empty,
                .buffers = undefined,
                .named = .{ 0, 0 },
                .mute = config.mute,
                .clock = config.clock,
                .phase = .off,
                .reported_drops = 0,
                .recovery = .idle,
                .next = 0,
                .first = true,
                .previous = 0,
                .released = false,
                .resyncs = 0,
                .dropped = 0,
                .starts = 0,
            };
            try output.set_muted(true);
            try instance.init(.{
                .outputs = .{ .{ .pin = config.pin }, null, null, null },
                .countertop = format.countertop,
                .loops = 1,
            });
            errdefer instance.deinit();
            try instance.set_sequence(.seq0, .{ .words = &output.buffers[0][0].words });
            try instance.set_sequence(.seq1, .{ .words = &output.buffers[1][0].words });
        }

        /// Release the instance. The pin stays a low output.
        pub fn deinit(output: *Self) error{Busy}!void {
            if (output.phase != .off) return error.Busy;
            instance.deinit();
        }

        /// Start with silence, let the output settle at mid-scale for `settle`, unmute, and only
        /// then play what is queued. HFXO must run, and keep running until `stop`. If the
        /// amplifier can't be unmuted, stop as `stop` does and return that error.
        pub fn start(output: *Self, settle: Duration) (Digital_IO.WriteError || error{ Busy, ClockNotRunning })!void {
            if (output.phase != .off) return error.Busy;
            if (!clocks.hfxo.is_running()) return error.ClockNotRunning;
            try output.set_muted(true);

            output.phase = .playing;
            output.reported_drops = output.dropped;
            output.begin();
            microzig.cpu.interrupt.enable(line);
            output.clock.sleep_us(settle.to_us());

            output.set_muted(false) catch |err| {
                output.stop() catch {}; // The first error is the cause; the phase tells the rest.
                return err;
            };
            @atomicStore(bool, &output.released, true, .release);
        }

        /// Queue samples and return how many fit. Never waits.
        pub fn write(output: *Self, samples: []const i16) usize {
            if (output.phase == .stopping) return 0;
            return output.queue.write(samples);
        }

        /// Wait until everything queued has been heard, and for at least `timeout` before giving up.
        /// `SamplesDropped` if a resync lost some of what was written since `start` or the last
        /// `flush`.
        pub fn flush(output: *Self, timeout: Duration) error{ NotPlaying, SamplesDropped, Timeout }!void {
            switch (output.phase) {
                .off => return if (output.queue.len() == 0) {} else error.NotPlaying,
                .stopping => return error.NotPlaying,
                .playing => {},
            }
            var wait: pwm.Wait = .init(output.clock, timeout);
            while (output.queue.len() != 0)
                if (wait.is_over() and output.queue.len() != 0) return error.Timeout;
            // The refill that took the last sample may not have counted its start yet. Its buffer
            // starts at the next one and ends at the one after.
            const taken_at = @atomicLoad(u32, &output.starts, .acquire);
            while (output.starts_since(taken_at) < 3)
                if (wait.is_over() and output.starts_since(taken_at) < 3) return error.Timeout;

            const dropped = @atomicLoad(u32, &output.dropped, .acquire);
            defer output.reported_drops = dropped;
            if (dropped != output.reported_drops) return error.SamplesDropped;
        }

        /// Mute, stop at the end of the PWM period and drop what is queued. The instance stops
        /// even if muting fails; then that error is returned and the amplifier's state is
        /// unknown. After `Timeout` the instance still runs, and `stop` can be called again. When
        /// already off, only mute again.
        pub fn stop(output: *Self) (Digital_IO.WriteError || error{Timeout})!void {
            const muted = output.set_muted(true);
            if (output.phase == .off) return muted;

            if (output.phase == .playing) {
                microzig.cpu.interrupt.disable(line);
                synchronize();
                // From here on nothing preempts this. A resync has already requested the stop.
                if (output.recovery == .playing) instance.request_stop();
                output.recovery = .idle;
                output.phase = .stopping;
            }
            // STOP takes effect within one PWM period (PS PWM, TASKS_STOP), far less than the limit.
            try instance.wait_stopped(output.clock, .from_ms(1));

            inline for (.{ .seq0_started, .seq1_started, .stopped }) |event|
                instance.set_interrupt(event, false);
            for (std.enums.values(pwm.Event)) |event| _ = instance.take_event(event);
            microzig.cpu.interrupt.clear_pending(line);
            output.queue.discard();
            @atomicStore(bool, &output.released, false, .release);
            output.phase = .off;
            return muted;
        }

        pub fn status(output: *const Self) Status {
            return .{
                .phase = output.phase,
                .queued = output.queue.len(),
                .underruns = output.queue.underrun_count(),
                .resyncs = @atomicLoad(u32, &output.resyncs, .monotonic),
                .dropped = @atomicLoad(u32, &output.dropped, .monotonic),
            };
        }

        /// Call from the PWM instance's interrupt handler.
        pub fn interrupt(output: *Self) void {
            switch (output.recovery) {
                .idle => {},
                .playing => output.handle_start(),
                .resyncing => if (instance.event_latched(.stopped)) {
                    instance.set_interrupt(.stopped, false);
                    output.begin();
                },
            }
        }

        /// Hand over the next buffer. Slot `n` has started, so slot `m` has ended and starts again
        /// after one buffer.
        fn handle_start(output: *Self) void {
            const n = output.next;
            const m = 1 - n;
            const expected = instance.event_latched(started(n));
            const other = instance.event_latched(started(m));
            if (!expected and !other) return;
            if (output.first) {
                // Slot 1 has yet to play its first buffer. Leave its start latched if it is there.
                _ = instance.take_event(started(0));
                output.first = false;
            } else {
                if (!expected or other) return output.resync(0);
                _ = instance.take_event(started(n));
                _ = instance.take_event(ended(m));
                const spare = 1 - output.named[m];
                const buffer = &output.buffers[m][spare];
                const taken = output.fill(buffer);
                instance.replace_words(slot(m), &buffer.words);
                output.named[m] = spare;
                // Slot n raises SEQEND when it applies its last word, and SEQSTART reads the pointer
                // of slot m no earlier than that. Without SEQEND the pointer was in time.
                if (instance.event_latched(ended(n))) return output.resync(taken);
            }
            output.next = m;
            count(&output.starts, 1);
        }

        /// A start was missed, or may have been. Stop, and start again from `STOPPED`.
        fn resync(output: *Self, lost: u32) void {
            count(&output.dropped, lost);
            count(&output.resyncs, 1);
            instance.set_interrupt(.seq0_started, false);
            instance.set_interrupt(.seq1_started, false);
            instance.request_stop();
            instance.set_interrupt(.stopped, true);
            output.recovery = .resyncing;
        }

        /// Fill one buffer of each slot and start sequence 0. Nothing may be running.
        fn begin(output: *Self) void {
            for (&output.buffers, output.named) |*pair, named| _ = output.fill(&pair[named]);
            output.next = 0;
            output.first = true;
            output.recovery = .playing;
            instance.set_shortcuts(.{ .LOOPSDONE_SEQSTART0 = .Enabled });
            instance.restart(.seq0);
            instance.set_interrupt(.seq0_started, true);
            instance.set_interrupt(.seq1_started, true);
        }

        /// Convert the next samples, or silence until playback is released. Return how many came
        /// from the queue.
        fn fill(output: *Self, buffer: *Buffer) u32 {
            var samples: [options.frames]i16 = @splat(0);
            const taken = if (@atomicLoad(bool, &output.released, .acquire)) output.queue.take(&samples) else 0;
            var words: []u16 = &buffer.words;
            for (samples) |sample| {
                interpolate(format.countertop, output.previous, sample, words[0..format.repeats]);
                words = words[format.repeats..];
                output.previous = sample;
            }
            return @intCast(taken);
        }

        fn starts_since(output: *const Self, starts: u32) u32 {
            return @atomicLoad(u32, &output.starts, .acquire) -% starts;
        }

        fn set_muted(output: *Self, muted: bool) Digital_IO.WriteError!void {
            const mute = output.mute orelse return;
            try mute.io.write(if (muted) mute.active else mute.active.invert());
        }

        fn slot(n: u1) pwm.Slot {
            return @fromBackingInt(n);
        }

        fn started(n: u1) pwm.Event {
            return if (n == 0) .seq0_started else .seq1_started;
        }

        fn ended(n: u1) pwm.Event {
            return if (n == 0) .seq0_end else .seq1_end;
        }

        /// Add to a counter only the interrupt writes.
        fn count(counter: *u32, amount: u32) void {
            @atomicStore(u32, counter, counter.* +% amount, .release);
        }
    };
}

/// Return after a disabled interrupt can no longer be taken (Armv7-M Architecture Reference
/// Manual, "Synchronization of System Control Space updates").
fn synchronize() void {
    if (builtin.is_test) return microzig.cpu.dmb();
    asm volatile (
        \\dsb
        \\isb
        ::: .{ .memory = true });
}
