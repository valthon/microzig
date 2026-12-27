//! A PDM microphone on the I2S: clock on PA10 (SCK0), data on PA08 (SD1). The DMAC collects the bits, and
//! `read` turns them into 16-bit mono samples. See docs/design/samd21-audio.md. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("clocks.zig");
const dmac = @import("dmac.zig");
const pdm_decimator = @import("pdm_decimator.zig");
const time = @import("time.zig");
const Pin = @import("gpio.zig").Pin;

pub const Options = struct {
    /// Makes the bit clock, so nothing else can use it.
    generator: clocks.Generator,
    /// Of the 48 MHz clock. An odd one would give an uneven bit clock (DS 15.6.2.8). The default is for a
    /// microphone that needs 1 MHz, and gives 17,045 samples per second.
    divider: u8 = 44,
    /// Samples for each `read`. The driver holds 16 bytes of RAM for each.
    frames: u16 = 256,
};

pub const Phase = enum { off, starting, recording, faulted };

pub const Received = struct {
    /// Samples are missing before these or among them, and the first two are wrong. Also true for the first
    /// samples after `start`, and for two results after an overrun, which can have cost either of them a word.
    gap: bool,
};

pub const Status = struct {
    phase: Phase,
    /// Halves of the ring, of `frames` samples each, that no `read` returned. Counts from `start`.
    lost_halves: u32,
    /// Calls of `read` that found that the DMAC had not taken a word of 32 bits in time.
    overruns: u32,
};

pub const StartError = clocks.Error || error{
    /// `stop` clears it.
    BusError,
    NoChannel,
};

pub const ReadError = error{
    /// The DMAC could not move a word, and the ring has stopped. `stop` clears it.
    BusError,
    NotRunning,
    Timeout,
};

/// The I2S has one of it, and its state is in the type. All functions belong to one context at a time, with
/// interrupts enabled. The image needs the interrupt handler of `hal.dmac`.
pub fn Microphone(comptime options: Options) type {
    if (options.divider % 2 != 0 or options.divider == 0) @compileError("the divider of the microphone's clock must be even");
    if (clocks.main_hz != 48_000_000) @compileError("the microphone needs a 48 MHz clock");
    // DS Table 37-7, GCLK_I2S.
    if (clocks.max_hz / options.divider > 13_000_000) @compileError("the I2S clock can be 13 MHz at most");
    // DS Table 37-45. Erasing a flash row masks interrupts for that long, and the ring must not pause then.
    if (clocks_per_sample_of(options) * @as(comptime_int, options.frames) < clocks.max_hz / 1_000 * 6)
        @compileError("a half of the microphone's ring must last longer than 6 ms");

    return struct {
        /// Of the main clock.
        pub const clocks_per_sample = clocks_per_sample_of(options);
        /// Rounded.
        pub const rate_hz = (clocks.main_hz + clocks_per_sample / 2) / clocks_per_sample;
        pub const frames: comptime_int = options.frames;

        var engine: Engine(Registers, options.frames, start_up_halves) = .{ .io = .{} };

        const clock_pin: Pin = .{ .port = .a, .number = 10 };
        const data_pin: Pin = .{ .port = .a, .number = 8 };

        /// How long a microphone may need after its clock starts.
        const start_up_ms = 100;
        const start_up_halves = std.math.divCeil(u32, clocks.main_hz / 1_000 * start_up_ms, clocks_per_sample * frames) catch unreachable;

        /// Takes the pins and the generator.
        pub fn init() (clocks.Error || error{ Busy, NotSupported })!void {
            try engine.init();
        }

        pub fn deinit() error{Busy}!void {
            try engine.deinit();
        }

        /// Returns at once. The first samples come after about 100 ms, when the microphone has started.
        /// The microphone's constant offset fades out in the first 50 ms of them.
        pub fn start() StartError!void {
            try engine.start();
        }

        /// Waits for the next samples and computes them, which takes a part of the time that they last. A
        /// call that comes too late gets the newest samples, and the older ones are lost.
        pub fn read(samples: *[frames]i16, timeout_us: u32) ReadError!Received {
            return engine.read(samples, timeout_us);
        }

        /// After an error the microphone may still run. Another `stop` tries again.
        pub fn stop() clocks.Error!void {
            try engine.stop();
        }

        pub fn status() Status {
            return engine.status();
        }

        const Registers = struct {
            pub fn works_on_this_revision(_: Registers) bool {
                // ER 1.10.2, revision A.
                return microzig.chip.peripherals.DSU.DID.read().REVISION != 0;
            }

            pub fn attach(_: Registers) clocks.Error!void {
                try clocks.configure_generator(options.generator, .DFLL48M, options.divider);
                clock_pin.set_function(.g);
                data_pin.set_input_enable(true);
                data_pin.set_function(.g);
            }

            pub fn detach(_: Registers) void {
                clock_pin.set_function(null);
                data_pin.set_function(null);
                data_pin.set_input_enable(false);
            }

            const clock_channels = [clock_units]clocks.Channel{ .I2S_0, .I2S_1 };

            pub fn open_bus(_: Registers) void {
                clocks.open_bus(.i2s);
            }

            pub fn close_bus(_: Registers) void {
                clocks.disable_bus(.i2s);
            }

            pub fn connect_clock(_: Registers, unit: u1) clocks.Error!void {
                try clocks.connect(clock_channels[unit], options.generator);
            }

            pub fn disconnect_clock(_: Registers, unit: u1) clocks.Error!void {
                try clocks.disconnect(clock_channels[unit]);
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
                return @intFromPtr(&regs.DATA[1]);
            }

            pub fn control(_: Registers, state: Control) void {
                regs.CTRLA.write(.{
                    .SWRST = @intFromBool(state == .reset),
                    .ENABLE = @intFromBool(state == .enabled or state == .clocked or state == .receiving),
                    .CKEN0 = @intFromBool(state == .clocked or state == .receiving),
                    .CKEN1 = 0,
                    .SEREN0 = 0,
                    .SEREN1 = @intFromBool(state == .receiving),
                });
            }

            /// The flags for the bits of `CTRLA`. `DATA1` has its own, which the DMAC sets.
            pub fn is_control_synchronized(_: Registers) bool {
                return regs.SYNCBUSY.raw & 0x3f == 0;
            }

            /// Slots of 32 bits. The unit's clock is the bit clock. With one slot in each frame, as DS 29.6.6
            /// has it, the serializer receives no word (seen on revision D).
            pub fn configure_clock_unit(_: Registers) void {
                regs.CLKCTRL[0].write(.{
                    .SLOTSIZE = .@"32",
                    .NBSLOTS = 1, // Two slots.
                    .FSWIDTH = .SLOT,
                    .BITDELAY = .LJ,
                    .FSSEL = .SCKDIV,
                    .FSINV = 0,
                    .SCKSEL = .MCKDIV,
                    .MCKSEL = .GCLK,
                    .MCKEN = 0,
                    .MCKDIV = 0,
                    .MCKOUTDIV = 0,
                    .FSOUTINV = 0,
                    .SCKOUTINV = 0,
                    .MCKOUTINV = 0,
                });
            }

            /// DS 29.6.6 and ER 1.10.6. One microphone needs the normal receive mode.
            pub fn configure_serializer(_: Registers) void {
                regs.SERCTRL[1].write(.{
                    .SERMODE = .RX,
                    .TXDEFAULT = .ZERO,
                    .TXSAME = .ZERO,
                    .CLKSEL = .CLK0,
                    .SLOTADJ = .RIGHT,
                    .DATASIZE = .@"32",
                    .WORDADJ = .RIGHT,
                    .EXTEND = .ZERO,
                    .BITREV = .MSBIT,
                    .SLOTDIS0 = 0,
                    .SLOTDIS1 = 0,
                    .SLOTDIS2 = 0,
                    .SLOTDIS3 = 0,
                    .SLOTDIS4 = 0,
                    .SLOTDIS5 = 0,
                    .SLOTDIS6 = 0,
                    .SLOTDIS7 = 0,
                    .MONO = .STEREO,
                    .DMA = .SINGLE,
                    .RXLOOP = 0,
                });
            }

            pub fn has_overrun(_: Registers) bool {
                return regs.INTFLAG.read().RXOR1 != 0;
            }

            pub fn clear_overrun(_: Registers) void {
                regs.INTFLAG.write(.{
                    .RXRDY0 = 0,
                    .RXRDY1 = 0,
                    .RXOR0 = 0,
                    .RXOR1 = 1,
                    .TXRDY0 = 0,
                    .TXRDY1 = 0,
                    .TXUR0 = 0,
                    .TXUR1 = 0,
                });
            }

            pub fn barrier(_: Registers) void {
                asm volatile ("" ::: .{ .memory = true });
            }

            pub fn timeout(_: Registers, us: u32) time.Timeout {
                return .init(us);
            }
        };
    };
}

const regs = microzig.chip.peripherals.I2S;

fn clocks_per_sample_of(options: Options) comptime_int {
    return @as(comptime_int, options.divider) * pdm_decimator.decimation;
}

/// I2S RX 1, DS 20.8.19.
const trigger: dmac.Trigger = @fromBackingInt(0x2a);

/// What `CTRLA` turns on: the I2S, with `clocked` also clock unit 0, and with `receiving` also the serializer.
pub const Control = enum { off, enabled, clocked, receiving, reset };

/// Of the I2S. Each has a generic clock.
const clock_units = 2;

/// Far above the few periods of the bit clock that a write to `CTRLA` needs, and above a frame.
const synchronization_limit = 10_000;

/// The driver's state machine. `Io` makes the accesses to the hardware, so that host tests can run it on a
/// model.
pub fn Engine(comptime Io: type, comptime frames: u16, comptime start_up_halves: u32) type {
    return struct {
        const Self = @This();
        const words_per_half = pdm_decimator.words_per_sample * @as(usize, frames);

        comptime {
            if (words_per_half > std.math.maxInt(u16)) @compileError("a block of the DMAC has at most 65535 beats");
        }

        io: Io,
        attached: bool = false,
        phase: enum { off, starting, recording } = .off,
        /// Valid in every phase but `off`.
        ring: dmac.Ring = undefined,
        /// The last write to `CTRLA`.
        written: Control = .off,
        /// Of the I2S. Unit 0 starts first.
        open_clock_count: u2 = 0,
        /// The DMAC writes one half while `read` uses the other one.
        halves: [2][words_per_half]u32 = undefined,
        /// Halves that have ended since `start`. Only the interrupt handler writes it, `pauses` and `failed`.
        ended: u32 = 0,
        /// Of these, the ones that began after a pause of the ring. It counts such a half before `ended` does.
        pauses: u32 = 0,
        failed: bool = false,
        /// The value of `ended` for the last half that `read` has seen. Valid while recording.
        taken: u32 = undefined,
        /// The value of `pauses` after the last look at `ended`.
        pauses_seen: u32 = 0,
        /// For the next result.
        gap: bool = false,
        lost_halves: u32 = 0,
        overruns: u32 = 0,
        decimator: pdm_decimator.Decimator = .{},

        pub fn init(self: *Self) (clocks.Error || error{ Busy, NotSupported })!void {
            if (self.phase != .off) return error.Busy;
            if (!self.io.works_on_this_revision()) return error.NotSupported;
            try self.io.attach();
            self.attached = true;
        }

        pub fn deinit(self: *Self) error{Busy}!void {
            if (self.phase != .off) return error.Busy;
            if (!self.attached) return;
            self.io.detach();
            self.attached = false;
        }

        pub fn start(self: *Self) StartError!void {
            if (self.phase != .off) return if (self.has_failed()) error.BusError else {};
            if (!self.attached) @panic("started the microphone without `init`");

            const ring = try self.io.claim_ring();
            errdefer self.drop_ring(ring);
            try self.open_clocks();
            errdefer self.close_clocks() catch {};
            // ER 1.10.5. The reset can hang if the I2S is enabled.
            try self.turn_off();
            errdefer self.turn_off() catch {};
            try self.control(.reset);
            self.io.configure_clock_unit();
            self.io.configure_serializer();

            self.ended = 0;
            self.pauses = 0;
            self.pauses_seen = 0;
            self.failed = false;
            self.lost_halves = 0;
            self.overruns = 0;
            self.decimator = .{};
            // Before the I2S goes off. A ring whose triggers stop can take a word that did not come.
            errdefer self.io.stop_ring(ring) catch {};
            self.io.start_ring(ring, .{
                .buffer = @intFromPtr(&self.halves),
                .half_length = words_per_half,
                .register = self.io.data_register(),
                .direction = .to_memory,
                .beat = .word,
                .trigger = trigger,
                .on_half = .{ .function = &end_half, .context = self },
            }) catch |err| return switch (err) {
                error.InvalidLength => unreachable, // Checked above.
                error.Timeout => |e| e,
            };
            try self.control(.receiving);
            self.ring = ring;
            self.phase = .starting;
        }

        /// DS 29.9.1. The reset needs the clocks of both units.
        fn open_clocks(self: *Self) clocks.Error!void {
            self.io.open_bus();
            errdefer self.close_clocks() catch {};
            for (0..clock_units) |unit| {
                self.io.connect_clock(@intCast(unit)) catch |err| {
                    // It can still start. The other errors are about a clock of another user.
                    if (err == error.Timeout) self.count_clock(unit);
                    return err;
                };
                self.count_clock(unit);
            }
        }

        /// A `start` that failed can have left one that did not stop.
        fn count_clock(self: *Self, unit: usize) void {
            self.open_clock_count = @intCast(@max(self.open_clock_count, unit + 1));
        }

        /// Another call goes on where one failed. The bus gate stays open while a clock runs (ER 1.5.1).
        fn close_clocks(self: *Self) clocks.Error!void {
            while (self.open_clock_count != 0) : (self.open_clock_count -= 1)
                try self.io.disconnect_clock(@intCast(self.open_clock_count - 1));
            self.io.close_bus();
        }

        /// A ring that does not stop cannot be used again, so nobody gets it.
        fn drop_ring(self: *Self, ring: dmac.Ring) void {
            if (self.io.stop_ring(ring)) |_| self.io.release_ring(ring) else |_| {}
        }

        pub fn stop(self: *Self) clocks.Error!void {
            if (self.phase == .off) return;
            try self.io.stop_ring(self.ring);
            // Not if an earlier call has stopped one of the clocks.
            if (self.open_clock_count == clock_units) try self.turn_off();
            try self.close_clocks();
            self.io.release_ring(self.ring);
            self.phase = .off;
        }

        /// The serializer goes off first and its clock unit after it. If one write turns off all, the
        /// serializer's `SYNCBUSY` flag stays set for ever (seen on revision D). Nothing needs an order to turn on.
        /// Goes on where an earlier call failed.
        fn turn_off(self: *Self) error{Timeout}!void {
            while (true) {
                try self.synchronize();
                try self.control(switch (self.written) {
                    .receiving => .clocked,
                    .clocked => .enabled,
                    .enabled => .off,
                    .off, .reset => return,
                });
            }
        }

        /// DS 29.6.10. A write during the synchronization of the one before is a bus error.
        fn control(self: *Self, state: Control) error{Timeout}!void {
            try self.synchronize();
            self.io.control(state);
            self.written = state;
            try self.synchronize();
        }

        fn synchronize(self: *Self) error{Timeout}!void {
            for (0..synchronization_limit) |_| {
                if (self.io.is_control_synchronized()) return;
            }
            return error.Timeout;
        }

        /// Runs in the interrupt handler of the DMAC.
        fn end_half(context: ?*anyopaque, half: dmac.Half) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            switch (half) {
                .ended => |ended| {
                    if (ended.paused) @atomicStore(u32, &self.pauses, self.pauses +% 1, .monotonic);
                    @atomicStore(u32, &self.ended, self.ended +% 1, .release);
                },
                .bus_error => @atomicStore(bool, &self.failed, true, .monotonic),
            }
        }

        fn has_failed(self: *const Self) bool {
            return @atomicLoad(bool, &self.failed, .monotonic);
        }

        fn count_ended(self: *const Self) u32 {
            return @atomicLoad(u32, &self.ended, .acquire);
        }

        pub fn read(self: *Self, samples: *[frames]i16, timeout_us: u32) ReadError!Received {
            if (self.phase == .off) return error.NotRunning;
            var timeout = self.io.timeout(timeout_us);
            while (true) {
                const expired = timeout.expired();
                if (self.has_failed()) return error.BusError;
                if (self.take(samples)) |received| return received;
                if (expired) return error.Timeout;
            }
        }

        /// The newest half, if there is one that `read` has not seen, and if it stays whole until the end.
        fn take(self: *Self, samples: *[frames]i16) ?Received {
            const ended = self.count_ended();
            const pauses = @atomicLoad(u32, &self.pauses, .monotonic);
            // If the handler has run since the look at `ended`, this gap belongs to a later half. The current one is
            // then lost, and the gap stays.
            if (pauses != self.pauses_seen) self.gap = true;
            self.pauses_seen = pauses;
            if (self.phase == .starting) {
                if (ended < start_up_halves) return null;
                self.phase = .recording;
                self.taken = @max(start_up_halves, ended - 1);
                self.gap = true;
                self.io.clear_overrun();
            }
            const new = ended -% self.taken;
            if (new == 0) return null;
            self.taken = ended;
            if (new > 1) self.lose(new - 1);

            var decimator = self.decimator;
            // The DMAC has written this half.
            self.io.barrier();
            decimator.decimate(&self.halves[(ended -% 1) % 2], samples);
            self.io.barrier();
            if (self.count_ended() != ended) {
                // Since then the DMAC writes it again.
                self.lose(1);
                return null;
            }
            self.decimator = decimator;
            const overrun = self.io.has_overrun();
            if (overrun) {
                self.io.clear_overrun();
                self.overruns +%= 1;
                self.gap = true;
            }
            // The DMAC already writes the next half, and the lost word can belong to that one.
            defer self.gap = overrun;
            return .{ .gap = self.gap };
        }

        fn lose(self: *Self, halves: u32) void {
            self.lost_halves +%= halves;
            self.gap = true;
        }

        pub fn status(self: *const Self) Status {
            return .{
                .phase = switch (self.phase) {
                    .off => .off,
                    .starting => if (self.has_failed()) .faulted else .starting,
                    .recording => if (self.has_failed()) .faulted else .recording,
                },
                .lost_halves = self.lost_halves,
                .overruns = self.overruns,
            };
        }
    };
}
