//! Plays 16-bit mono samples through the DAC on PA02. A timer paces the DMAC, which moves the samples, and
//! an amplifier goes on only around them. See docs/design/samd21-audio.md. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const dmac = @import("dmac.zig");
const power_holds = @import("power_holds.zig");
const time = @import("time.zig");
const Digital_IO = microzig.drivers.base.Digital_IO;
const Pin = @import("gpio.zig").Pin;

pub const Amplifier = struct {
    /// Must stay valid. `init` makes it an output.
    enable: Digital_IO,
    /// The level that turns the amplifier on.
    active: Digital_IO.State = .high,
};

pub const Options = struct {
    /// The rate of the samples. Exactly one of this and `clocks_per_sample`.
    rate_hz: ?u32 = null,
    /// The same as a number of CPU clocks, for example `Microphone.clocks_per_sample`.
    clocks_per_sample: ?u32 = null,
    /// Samples in a half of the ring. The handler has the time of one half to fill the other one. Null
    /// chooses the smallest power of two that lasts 8 ms.
    frames: ?u16 = null,
    /// Samples that `write` can queue, a power of two.
    queue_frames: u32 = 512,
    /// Null if nothing has to be turned on.
    amplifier: ?Amplifier,
    /// How long the output stays at mid-scale before the amplifier goes on, and how long `stop` waits after
    /// turning it off before the output returns to mid-scale.
    settle_ms: u16 = 50,
};

pub const Phase = enum { off, ready, playing, faulted };

pub const Status = struct {
    phase: Phase,
    /// Samples that wait to be played.
    queued: usize,
    /// Halves of the ring that the queue could not fill. Counts from `start`, like the next two.
    underruns: u32,
    /// Halves that have ended.
    halves: u32,
    /// Pauses in which the output held its last sample, since the handler ran too late. Each counts at the
    /// end of the first half after it.
    pauses: u32,
};

pub const AmplifierError = Digital_IO.SetDirError || Digital_IO.WriteError;
pub const InitError = clocks.Error || AmplifierError || error{Busy};

pub const StartError = AmplifierError || dmac.ClaimRingError || error{
    /// `stop` clears it.
    BusError,
    Busy,
    NotReady,
};

pub const FlushError = error{
    /// The DMAC could not move a sample, and the ring has stopped. `stop` clears it.
    BusError,
    NotPlaying,
    Timeout,
};

/// The chip has one DAC, and its state is in the type. The driver also takes TC5 and, while it plays, a DMA
/// ring. All functions belong to one context at a time, with interrupts enabled. The image needs the
/// interrupt handler of `hal.dmac`.
pub fn Output(comptime options: Options) type {
    const clocks_per_sample_option = clocks_of(options);
    const frames_option: comptime_int = options.frames orelse default_frames(clocks.main_hz, clocks_per_sample_option);

    if (clocks_per_sample_option > max_clocks_per_sample) @compileError("the timer cannot count to the length of a sample");
    // The hand-over of a ring is tested up to this rate. The DAC itself could do more.
    if (clocks_per_sample_option < 960) @compileError("a sample must last at least 960 CPU clocks");
    // DS Table 37-45. Erasing a flash row masks interrupts for 6 ms.
    if (clocks_per_sample_option * frames_option < clocks.max_hz / 10_000 * 75)
        @compileError("a half of the output's ring must last at least 7.5 ms");
    if (options.queue_frames < frames_option) @compileError("the queue must hold a half of the output's ring");

    return struct {
        /// Of the main clock.
        pub const clocks_per_sample = clocks_per_sample_option;
        pub const frames = frames_option;

        /// All zeros, so that the buffers take no flash. `init` sets the options.
        var engine: Engine(Registers, frames, options.queue_frames) = .{
            .io = .{},
            .amplifier = null,
            .settle_ms = 0,
        };

        /// Turns the amplifier off, and then the DAC on, at mid-scale. Does nothing if that is already done.
        pub fn init() InitError!void {
            engine.amplifier = options.amplifier;
            engine.settle_ms = options.settle_ms;
            try engine.init();
        }

        /// The pin floats afterwards. After an error the clock of the DAC may still run.
        pub fn deinit() (clocks.Error || error{Busy})!void {
            try engine.deinit();
        }

        /// Plays silence for `settle_ms`, turns the amplifier on and then plays what is queued.
        pub fn start() StartError!void {
            try engine.start();
        }

        /// Queues samples and returns how many fitted. Never waits. Before `start` it fills the queue.
        pub fn write(samples: []const i16) usize {
            return engine.write(samples);
        }

        /// Waits until everything that is queued has been heard.
        pub fn flush(timeout_us: u32) FlushError!void {
            try engine.flush(timeout_us);
        }

        /// Turns the amplifier off, drops what is queued and returns to mid-scale after `settle_ms`. After an
        /// error of the amplifier the output has stopped all the same. After a `Timeout` it may still run,
        /// and another `stop` tries again.
        pub fn stop() AmplifierError!void {
            try engine.stop();
        }

        pub fn status() Status {
            return engine.status();
        }

        const Registers = struct {
            const pin: Pin = .{ .port = .a, .number = 2 };
            const dac = microzig.chip.peripherals.DAC;
            const timer = &microzig.chip.peripherals.TC5.COUNT16;

            pub fn prevent_standby(_: Registers) void {
                power_holds.hold(.audio_output);
            }

            pub fn allow_standby(_: Registers) void {
                power_holds.release(.audio_output);
            }

            pub fn open_buses(_: Registers) void {
                clocks.open_bus(.tc5);
                clocks.open_bus(.dac);
            }

            pub fn close_dac_bus(_: Registers) void {
                clocks.disable_bus(.dac);
            }

            pub fn connect_timer_clock(_: Registers) clocks.Error!void {
                try clocks.connect(.TC4_TC5, .GCLK0);
            }

            pub fn connect_dac_clock(_: Registers) clocks.Error!void {
                try clocks.connect(.DAC, .GCLK0);
            }

            pub fn disconnect_dac_clock(_: Registers) clocks.Error!void {
                try clocks.disconnect(.DAC);
            }

            pub fn is_synchronized(_: Registers, comptime block: Block) bool {
                return switch (block) {
                    .dac => dac.STATUS.read().SYNCBUSY == 0,
                    .timer => timer.STATUS.read().SYNCBUSY == 0,
                };
            }

            pub fn control_dac(_: Registers, state: Control) void {
                dac.CTRLA.write(.{
                    .SWRST = @intFromBool(state == .reset),
                    .ENABLE = @intFromBool(state == .on),
                    .RUNSTDBY = 0,
                });
            }

            /// Its full scale is the supply. The ten bits come from the top of `DATA`.
            pub fn configure_dac(_: Registers) void {
                dac.CTRLB.write(.{ .EOEN = 1, .IOEN = 0, .LEFTADJ = 1, .VPD = 0, .BDWP = 0, .REFSEL = .AVCC });
            }

            pub fn write_dac(_: Registers, level: u16) void {
                dac.DATA.write(.{ .DATA = level });
            }

            pub fn set_pin(_: Registers, connected: bool) void {
                pin.set_function(if (connected) .b else null);
            }

            pub fn control_timer(_: Registers, state: Control) void {
                timer.CTRLA.write(.{
                    .SWRST = @intFromBool(state == .reset),
                    .ENABLE = @intFromBool(state == .on),
                    .MODE = .COUNT16,
                    // `CC0` is the period (DS 30.6.2.6.2).
                    .WAVEGEN = .MFRQ,
                    .PRESCALER = .DIV1,
                    .RUNSTDBY = 0,
                    .PRESCSYNC = .GCLK,
                });
            }

            pub fn set_timer_period(_: Registers) void {
                timer.CC[0].write(.{ .CC = clocks_per_sample - 1 });
            }

            pub fn claim_ring(_: Registers) dmac.ClaimRingError!dmac.Ring {
                return dmac.claim_ring();
            }

            pub fn start_ring(_: Registers, ring: dmac.Ring, stream: dmac.Stream) error{ InvalidLength, Timeout }!void {
                try ring.start(stream);
            }

            pub fn stop_ring(_: Registers, ring: dmac.Ring) error{Timeout}!void {
                try ring.stop();
            }

            pub fn release_ring(_: Registers, ring: dmac.Ring) void {
                ring.release();
            }

            pub fn data_register(_: Registers) usize {
                return @intFromPtr(&dac.DATA);
            }

            pub fn barrier(_: Registers) void {
                asm volatile ("" ::: .{ .memory = true });
            }

            pub fn sleep_ms(_: Registers, ms: u32) void {
                time.sleep_ms(ms);
            }

            pub fn timeout(_: Registers, us: u32) time.Timeout {
                return .init(us);
            }
        };
    };
}

const max_clocks_per_sample = 1 << 16;

fn clocks_of(comptime options: Options) comptime_int {
    if ((options.rate_hz == null) == (options.clocks_per_sample == null))
        @compileError("the output needs either `rate_hz` or `clocks_per_sample`");
    if (options.clocks_per_sample) |count| return count;
    return clocks_per_sample_at(clocks.main_hz, options.rate_hz.?) orelse
        @compileError(std.fmt.comptimePrint("no number of clocks gives {d} samples per second within half a percent", .{options.rate_hz.?}));
}

/// The nearest number of clocks, or null if its rate differs by more than half a percent.
pub fn clocks_per_sample_at(main_hz: u32, rate_hz: u32) ?u32 {
    if (rate_hz == 0) return null;
    const count = main_hz / rate_hz + @intFromBool(main_hz % rate_hz >= rate_hz - rate_hz / 2);
    const product = @as(u64, count) * rate_hz;
    if (@max(product, main_hz) - @min(product, main_hz) > product / 200) return null;
    return count;
}

/// The smallest power of two that lasts 8 ms.
pub fn default_frames(main_hz: u32, clocks_per_sample: u32) u32 {
    return std.math.ceilPowerOfTwoAssert(u32, std.math.divCeil(u32, main_hz / 125, clocks_per_sample) catch unreachable);
}

/// TC5 overflow, DS 20.8.19. Its compare trigger works only once (ER 1.17.3).
const trigger: dmac.Trigger = @fromBackingInt(0x1e);

pub const Control = enum { off, on, reset };
pub const Block = enum { dac, timer };

/// The DAC's code for silence.
const mid_scale = level_of(0);

/// The DAC counts from the ground up.
fn level_of(sample: i16) u16 {
    return @as(u16, @bitCast(sample)) ^ 0x8000;
}

/// `DATA` is left-adjusted, and the DAC has ten bits.
const dac_step = 1 << 6;

/// Far above the few clock periods that a write to the DAC or the timer needs (DS 14.3.1.8).
const synchronization_limit = 10_000;

/// The driver's state machine. `Io` makes the accesses to the hardware, so that host tests can run it on a
/// model.
pub fn Engine(comptime Io: type, comptime frames: u16, comptime queue_frames: u32) type {
    return struct {
        const Self = @This();

        io: Io,
        amplifier: ?Amplifier,
        settle_ms: u16,
        phase: enum { off, ready, playing } = .off,
        dac_clock_open: bool = false,
        /// Valid while playing.
        ring: dmac.Ring = undefined,
        queue: microzig.drivers.audio.SampleQueue(queue_frames) = .empty,
        /// The DMAC reads one half while the handler fills the other one in place.
        halves: [2][frames]u16 = undefined,
        /// The handler may take from the queue.
        released: bool = false,
        /// Halves that have ended since `start`. Only the interrupt handler writes this and the next two
        /// while the ring runs.
        ended: u32 = 0,
        pauses: u32 = 0,
        failed: bool = false,
        /// The bits that the DAC dropped from the last sample. The handler adds them to the next one, so that
        /// the average is exact.
        residue: u32 = 0,
        /// The queue's count at `start`.
        underruns_before: u32 = 0,

        pub fn init(self: *Self) InitError!void {
            switch (self.phase) {
                .off => {},
                .ready => return,
                .playing => return error.Busy,
            }
            if (self.amplifier) |amplifier| {
                // The level comes first, so that the pin does not start with the other one.
                try self.switch_amplifier(false);
                try amplifier.enable.set_direction(.output);
            }
            // A standby takes the output away from mid-scale (DS 35.6.6), which is heard.
            self.io.prevent_standby();
            self.start_up() catch |err| {
                self.shut_down() catch {};
                self.io.allow_standby();
                return err;
            };
            self.phase = .ready;
        }

        pub fn deinit(self: *Self) (clocks.Error || error{Busy})!void {
            switch (self.phase) {
                .off => return,
                .ready => {},
                .playing => return error.Busy,
            }
            self.phase = .off;
            defer self.io.allow_standby();
            self.queue.discard();
            try self.shut_down();
        }

        fn start_up(self: *Self) clocks.Error!void {
            self.io.open_buses();
            try self.io.connect_timer_clock();
            self.io.connect_dac_clock() catch |err| {
                // It can still start. The other errors are about a clock of another user.
                if (err == error.Timeout) self.dac_clock_open = true;
                return err;
            };
            self.dac_clock_open = true;

            // DS 30.6.2.2. The timer must be off before its reset.
            try self.control(.timer, .off);
            try self.control(.timer, .reset);
            // This sets the mode, and with it the meaning of the period.
            try self.control(.timer, .off);
            self.io.set_timer_period();
            try self.synchronize(.timer);

            try self.control(.dac, .reset);
            self.io.configure_dac();
            try self.control(.dac, .on);
            try self.write_level(mid_scale);
            self.io.set_pin(true);
        }

        /// The timer's bus gate stays open, since another timer shares its clock (ER 1.5.1).
        fn shut_down(self: *Self) clocks.Error!void {
            self.io.set_pin(false);
            var result: clocks.Error!void = {};
            if (self.dac_clock_open) {
                result = self.control(.dac, .off);
                try self.io.disconnect_dac_clock();
                self.dac_clock_open = false;
            }
            self.io.close_dac_bus();
            return result;
        }

        pub fn start(self: *Self) StartError!void {
            switch (self.phase) {
                .off => return error.NotReady,
                .ready => {},
                .playing => return if (self.has_failed()) error.BusError else error.Busy,
            }
            self.ring = try self.io.claim_ring();
            self.phase = .playing;
            self.run_up() catch |err| {
                // The caller learns the phase from `status`, and calls `stop`.
                if (err == error.BusError) return err;
                self.switch_amplifier(false) catch {};
                // A ring that does not stop cannot be used again, so nobody gets it.
                self.halt() catch {};
                self.phase = .ready;
                return err;
            };
        }

        fn run_up(self: *Self) StartError!void {
            for (&self.halves) |*half| @memset(half, mid_scale);
            self.released = false;
            self.ended = 0;
            self.pauses = 0;
            self.failed = false;
            self.residue = 0;
            self.underruns_before = self.queue.underrun_count();
            self.io.start_ring(self.ring, .{
                .buffer = @intFromPtr(&self.halves),
                .half_length = frames,
                .register = self.io.data_register(),
                .direction = .from_memory,
                .beat = .half_word,
                .trigger = trigger,
                .on_half = .{ .function = &end_half, .context = self },
            }) catch |err| return switch (err) {
                error.InvalidLength => unreachable, // `frames` has 16 bits and is not 0.
                error.Timeout => error.Timeout,
            };
            try self.control(.timer, .on);
            self.io.sleep_ms(self.settle_ms);
            if (self.has_failed()) return error.BusError;
            try self.switch_amplifier(true);
            @atomicStore(bool, &self.released, true, .monotonic);
        }

        pub fn stop(self: *Self) AmplifierError!void {
            if (self.phase != .playing) return;
            const switched = self.switch_amplifier(false);
            self.io.sleep_ms(self.settle_ms);
            try self.halt();
            // The handler was the queue's consumer.
            self.queue.discard();
            self.phase = .ready;
            return switched;
        }

        /// Stops ring and timer and returns to mid-scale. Another call goes on where one failed.
        fn halt(self: *Self) error{Timeout}!void {
            // In this order. Without its triggers a ring that does not stop moves nothing more.
            const stopped = self.io.stop_ring(self.ring);
            const timer_off = self.control(.timer, .off);
            try stopped;
            try timer_off;
            try self.write_level(mid_scale);
            self.io.release_ring(self.ring);
        }

        pub fn write(self: *Self, samples: []const i16) usize {
            if (self.phase == .off or self.is_faulted()) return 0;
            return self.queue.write(samples);
        }

        pub fn flush(self: *Self, timeout_us: u32) FlushError!void {
            if (self.phase != .playing) return if (self.queue.len() == 0) {} else error.NotPlaying;
            var timeout = self.io.timeout(timeout_us);
            // Set when the queue is empty. The handler has put its last sample into a half that begins at
            // the next end, at the latest, and lasts until the one after.
            var emptied_at: ?u32 = null;
            while (true) {
                const expired = timeout.expired();
                if (self.has_failed()) return error.BusError;
                // In this order. A count from before the end that emptied the queue would be too low by one.
                const is_empty = self.queue.len() == 0;
                self.io.barrier();
                const ended = self.count_ended();
                if (emptied_at) |at| {
                    if (ended -% at >= 2) return;
                } else if (is_empty) {
                    emptied_at = ended;
                }
                if (expired) return error.Timeout;
            }
        }

        pub fn status(self: *const Self) Status {
            return .{
                .phase = switch (self.phase) {
                    .off => .off,
                    .ready => .ready,
                    .playing => if (self.has_failed()) .faulted else .playing,
                },
                .queued = self.queue.len(),
                .underruns = self.queue.underrun_count() -% self.underruns_before,
                .halves = self.count_ended(),
                .pauses = @atomicLoad(u32, &self.pauses, .monotonic),
            };
        }

        /// Runs in the interrupt handler of the DMAC.
        fn end_half(context: ?*anyopaque, half: dmac.Half) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            switch (half) {
                .ended => |ended| {
                    self.fill(&self.halves[ended.half]);
                    self.io.barrier();
                    @atomicStore(u32, &self.pauses, self.pauses +% @intFromBool(ended.paused), .monotonic);
                    @atomicStore(u32, &self.ended, self.ended +% 1, .monotonic);
                },
                .bus_error => {
                    self.io.control_timer(.off);
                    @atomicStore(bool, &self.failed, true, .monotonic);
                },
            }
        }

        fn fill(self: *Self, half: *[frames]u16) void {
            if (!@atomicLoad(bool, &self.released, .monotonic)) return @memset(half, mid_scale);
            _ = self.queue.take(@ptrCast(half));
            var residue = self.residue;
            for (half) |*level| {
                const sum = @min(level_of(@bitCast(level.*)) + residue, std.math.maxInt(u16));
                level.* = @intCast(sum);
                residue = sum % dac_step;
            }
            self.residue = residue;
        }

        fn has_failed(self: *const Self) bool {
            return @atomicLoad(bool, &self.failed, .monotonic);
        }

        fn is_faulted(self: *const Self) bool {
            return self.phase == .playing and self.has_failed();
        }

        fn count_ended(self: *const Self) u32 {
            return @atomicLoad(u32, &self.ended, .monotonic);
        }

        fn switch_amplifier(self: *Self, on: bool) Digital_IO.WriteError!void {
            const amplifier = self.amplifier orelse return;
            try amplifier.enable.write(if (on) amplifier.active else amplifier.active.invert());
        }

        fn write_level(self: *Self, level: u16) error{Timeout}!void {
            // DS 35.6.7. The DAC discards a write during the synchronization of the one before.
            try self.synchronize(.dac);
            self.io.write_dac(level);
            try self.synchronize(.dac);
        }

        fn control(self: *Self, comptime block: Block, state: Control) error{Timeout}!void {
            try self.synchronize(block);
            switch (block) {
                .dac => self.io.control_dac(state),
                .timer => self.io.control_timer(state),
            }
            try self.synchronize(block);
        }

        fn synchronize(self: *Self, comptime block: Block) error{Timeout}!void {
            for (0..synchronization_limit) |_| {
                if (self.io.is_synchronized(block)) return;
            }
            return error.Timeout;
        }
    };
}
