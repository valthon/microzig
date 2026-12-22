//! ST LIS3DH I²C accelerometer. See docs/design/lis3dh.md for the FIFO and event contracts.
const std = @import("std");
const IMU = @import("../base/IMU.zig");
const Bus = @import("../base/I2C_Device.zig");
const Clock = @import("../base/ClockDevice.zig");
const Pin = @import("../base/Digital_IO.zig");
const Sync = @import("../imu/time_sync.zig").ChipClock(u32);

const rates = [_]u32{ 1_000, 10_000, 25_000, 50_000, 100_000, 200_000, 400_000, 1_344_000 };
const odr_codes = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 9 }; // DS Table 31.
const ranges = [_]u16{ 2, 4, 8, 16 };
const scales = [_]u32{ 62_500, 125_000, 250_000, 750_000 }; // DS Table 4, left justified.
const threshold_steps_mg = [_]u8{ 16, 32, 62, 186 }; // DS §8.23.
const events_supported: IMU.EventSet = .{ .single_tap = true, .double_tap = true, .free_fall = true, .wake_up = true, .orientation = true };
const frame_bytes = 6;
const fifo_depth = 32;
const scheduling_us = 1730;
/// How long a face must hold. A tap or a shake can pass the threshold of another face for a
/// few milliseconds.
const orientation_hold_ms = 50;
const period_numerator = 1_000_000_000;
const temperature_enable = 0xc0;
const fifo_enable = 0x40;
const fifo_stream = 0x80;
const bdu = 0x80;
const hr = 0x08;
const axes_on = 7;

const Reg = enum(u8) {
    out_adc3 = 0x0c,
    who_am_i = 0x0f,
    temp_cfg = 0x1f,
    ctrl1 = 0x20,
    ctrl2 = 0x21,
    ctrl3 = 0x22,
    ctrl4 = 0x23,
    ctrl5 = 0x24,
    ctrl6 = 0x25,
    reference = 0x26,
    status = 0x27,
    out_x = 0x28,
    fifo_ctrl = 0x2e,
    fifo_src = 0x2f,
    int1_cfg = 0x30,
    int1_src = 0x31,
    int1_ths = 0x32,
    int1_duration = 0x33,
    int2_cfg = 0x34,
    int2_src = 0x35,
    int2_ths = 0x36,
    int2_duration = 0x37,
    click_cfg = 0x38,
    click_src = 0x39,
    click_ths = 0x3a,
    time_limit = 0x3b,
    time_latency = 0x3c,
    time_window = 0x3d,
    act_ths = 0x3e,
    act_dur = 0x3f,
};

/// 6D position mode (DS §8.21): set while a known face is up, of those whose bit is set.
const any_face = 0xff;

const RegisterValue = struct { Reg, u8 };
/// `IA` of the three source registers (DS §8.22, §8.26, §8.30).
const source_active = 0x40;
const all_directions = 0x3f;
const EventKind = enum(u8) { tap, free_fall, wake_up, orientation };
const Generator = struct {
    cfg: Reg,
    src: Reg,
    threshold: Reg,
    duration: Reg,
    filter: u8,
    latch: u8,
    route: u8,
};
const generators = [_]Generator{
    .{ .cfg = .int1_cfg, .src = .int1_src, .threshold = .int1_ths, .duration = .int1_duration, .filter = 0x01, .latch = 0x08, .route = 0x40 },
    .{ .cfg = .int2_cfg, .src = .int2_src, .threshold = .int2_ths, .duration = .int2_duration, .filter = 0x02, .latch = 0x02, .route = 0x20 },
};
const EncodedEvents = struct {
    const Motion = struct { kind: EventKind, cfg: u8, threshold: u8, duration: u8 };
    motion: [2]Motion = @splat(.{ .kind = .free_fall, .cfg = 0, .threshold = 0, .duration = 0 }),
    click_cfg: u8 = 0,
    click: [4]u8 = @splat(0),
    filter: u8 = 0,
    latch: u8 = 0,
    route: u8 = 0,
};

// Each counter has one writer and carries only its own value, so an aligned word
// access is enough (Armv6-M: DDI 0419 §A3.5.1). Zig atomics would become library
// calls on cores without atomic instructions, which not every port provides.
const IRQ_Counter = struct {
    value: u32 align(4) = 0,

    comptime {
        if (@bitSizeOf(usize) < 32) @compileError("the LIS3DH driver needs a core that reads and writes 32 bits at once");
    }

    fn load(self: *const IRQ_Counter) u32 {
        return @as(*const volatile u32, &self.value).*;
    }

    fn store(self: *IRQ_Counter, value: u32) void {
        @as(*volatile u32, &self.value).* = value;
    }
};

/// The direction bit of a generator's source register, if exactly one is set.
fn one_direction(src: u8) ?u8 {
    const directions = src & all_directions;
    return if (@popCount(directions) == 1) directions else null;
}

fn ceil_div(value: u64, divisor: u64) u64 {
    return (value + divisor - 1) / divisor;
}

fn fast_rate(rate: u32) u32 {
    return @intCast(ceil_div(@as(u64, rate) * 11, 10));
}

fn slow_period(rate: u32) u32 {
    return @intCast(ceil_div(10 * @as(u64, period_numerator), @as(u64, rate) * 9));
}

fn steps(n: u64, d: u64, max: u8) IMU.Error!u8 {
    const encoded = ceil_div(n, d);
    if (encoded > max) return error.InvalidConfig;
    return @intCast(encoded);
}

fn encode_events(cfg: IMU.EventConfig, range: usize, rate: u32) IMU.Error!EncodedEvents {
    const on = cfg.enabled;
    if (on.single_tap and on.double_tap) return error.InvalidConfig;

    const fast: u64 = fast_rate(rate);
    var encoded: EncodedEvents = .{};
    if (on.single_tap or on.double_tap) {
        encoded.click_cfg = if (on.single_tap) 0x15 else 0x2a;
        encoded.filter = 0x04;
        encoded.route = 0x80;
        encoded.click = .{
            0x80 | try steps(@as(u64, cfg.tap_threshold_mg) * 128, @as(u64, ranges[range]) * 1000, 127),
            try steps(@as(u64, cfg.tap_shock_ms) * fast, 1_000_000, 127),
            try steps(@as(u64, cfg.tap_quiet_ms) * fast, 1_000_000, 255),
            if (on.double_tap) try steps(@as(u64, cfg.double_tap_gap_ms) * fast, 1_000_000, 255) else 0,
        };
    }

    // AN §6.3.3, §6.4, §7.1. Only wake-up uses the high-pass path.
    // `read_events` reads the last one first.
    const kinds = [_]EventKind{ .free_fall, .orientation, .wake_up };
    const modes = [_]u8{ 0x95, any_face, 0x2a };
    const thresholds = [_]u16{ cfg.free_fall_threshold_mg, 0, cfg.wake_up_threshold_mg };
    const durations = [_]u16{ cfg.free_fall_ms, orientation_hold_ms, cfg.wake_up_ms };
    const step = threshold_steps_mg[range];
    var n: usize = 0;
    for ([_]bool{ on.free_fall, on.orientation, on.wake_up }, 0..) |enabled, i| {
        if (!enabled) continue;
        if (n == generators.len) return error.InvalidConfig;
        const threshold = if (kinds[i] == .orientation) blk: {
            if (cfg.orientation_threshold_deg < 50 or cfg.orientation_threshold_deg > 70)
                return error.InvalidConfig;
            const sin_mg = comptime table: {
                var table: [21]u16 = undefined;
                for (&table, 50..) |*value, angle| {
                    value.* = @intFromFloat(@sin(@as(f64, @floatFromInt(angle)) * std.math.pi / 180.0) * 1000);
                }
                break :table table;
            };
            break :blk @as(u8, @intCast(sin_mg[cfg.orientation_threshold_deg - 50] / step));
        } else blk: {
            break :blk try steps(thresholds[i], step, 127);
        };
        encoded.motion[n] = .{
            .kind = kinds[i],
            .cfg = modes[i],
            .threshold = threshold,
            .duration = try steps(@as(u64, durations[i]) * fast, 1_000_000, 127),
        };
        if (kinds[i] == .wake_up) encoded.filter |= generators[n].filter;
        encoded.latch |= generators[n].latch;
        encoded.route |= generators[n].route;
        n += 1;
    }
    return encoded;
}

/// FIFO decode storage for up to half the chip FIFO. The caller owns bus serialization.
pub fn Stream(comptime decode_frames: u16) type {
    if (decode_frames == 0) @compileError("LIS3DH decode storage must hold one frame");
    const limit = @min(decode_frames, fifo_depth / 2);
    return struct {
        const Self = @This();
        const Phase = enum { off, idle, sampling, streaming, faulted };
        const Flags = packed struct(u8) {
            discard_first: bool = false,
            gap: bool = false,
            lost: bool = false,
            progress: bool = false,
            _: u4 = 0,
        };

        bus: Bus,
        address: Bus.Address,
        clock: Clock,
        int1: ?Pin,
        scl_hz: u32,
        max_read_bytes: usize,
        phase: Phase = .off,
        applied: ?IMU.Applied = null,
        irq: IRQ_Counter = .{},
        serviced_irq: IRQ_Counter = .{},
        flags: Flags = .{},
        ctrl1: u8 = 0,
        ctrl4: u8 = bdu,
        fifo_ctrl: u8 = 0,
        route: u8 = 0,
        events: IMU.EventConfig = .{},
        staged_events: ?IMU.EventConfig = null,
        encoded: EncodedEvents = .{},
        slots: [4]?IMU.MotionEvent = @splat(null),
        /// Sources whose last event was still set after it was read: the click engine, then
        /// the generators.
        held: [3]bool = @splat(false),
        /// A tap read before this time belongs to the last one reported.
        tap_quiet_until: u64 = 0,
        dropped_events: u16 = 0,
        consumed: u32 = 0,
        fifo_started_at: u64 = 0,
        temperature_ready_at: u64 = 0,
        sync: Sync = .{},
        last_host: ?u64 = null,
        deferred_error: ?IMU.Error = null,
        output: [@as(usize, limit) * frame_bytes]u8 = undefined,

        pub fn create(bus: Bus, address: Bus.Address, clock: Clock, int1: ?Pin, scl_hz: u32, max_read_bytes: usize) Self {
            return .{ .bus = bus, .address = address, .clock = clock, .int1 = int1, .scl_hz = scl_hz, .max_read_bytes = max_read_bytes };
        }

        pub fn imu(self: *Self) IMU {
            return IMU.bind(Self, self);
        }

        pub fn capabilities(self: *Self) IMU.Capabilities {
            return .{
                .accel_ranges_g = &ranges,
                .gyro_ranges_dps = &.{},
                .rates_mhz = &rates,
                .fifo_frames = fifo_depth,
                .max_batch_frames = limit,
                .chip_timestamp = false,
                .interrupt = self.int1 != null,
                .events = self.available_events(),
                .bandwidth_select = true,
                .temperature = .relative,
            };
        }

        /// Only INT1 shows that a source holds an event. To poll the sources instead would
        /// restart, with every read, the count of samples that the next event needs.
        fn available_events(self: *const Self) IMU.EventSet {
            return if (self.int1 != null) events_supported else .{};
        }

        fn now(self: *const Self) u64 {
            return self.clock.get_time_since_boot().to_us();
        }

        fn fault(self: *Self, err: IMU.Error) IMU.Error {
            self.phase = .faulted;
            self.applied = null;
            return err;
        }

        fn read(self: *Self, reg: Reg, out: []u8) IMU.Error!void {
            const cmd = @backingInt(reg) | (if (out.len > 1) @as(u8, 0x80) else 0);
            self.bus.write_then_read(self.address, &.{cmd}, out) catch |err|
                return self.fault(if (err == error.Timeout) error.Timeout else error.BusError);
        }

        fn byte(self: *Self, reg: Reg) IMU.Error!u8 {
            var out: [1]u8 = undefined;
            try self.read(reg, &out);
            return out[0];
        }

        fn write(self: *Self, reg: Reg, value: u8) IMU.Error!void {
            self.bus.write(self.address, &.{ @backingInt(reg), value }) catch |err|
                return self.fault(if (err == error.Timeout) error.Timeout else error.BusError);
        }

        fn write_regs(self: *Self, regs: []const RegisterValue) IMU.Error!void {
            for (regs) |entry| try self.write(entry[0], entry[1]);
        }

        fn check(self: *Self, reg: Reg, expected: u8) IMU.Error!void {
            if (try self.byte(reg) != expected) return self.fault(error.Faulted);
        }

        fn phase_error(self: *const Self) IMU.Error {
            return switch (self.phase) {
                .off => error.NotInitialized,
                .faulted => error.Faulted,
                else => error.Busy,
            };
        }

        fn take_deferred_error(self: *Self) IMU.Error!void {
            const err = self.deferred_error orelse return;
            self.deferred_error = null;
            return err;
        }

        pub fn init(self: *Self) IMU.Error!void {
            try self.take_deferred_error();
            if (self.phase != .off and self.phase != .faulted) return error.Busy;
            if (try self.byte(.who_am_i) != 0x33) return self.fault(error.NotFound);
            try self.write(.ctrl5, 0x80); // DS §8.12: reload factory trim.
            self.clock.sleep_ms(5);
            try self.write_regs(&.{
                .{ .ctrl1, 0 },     .{ .ctrl2, 0 },   .{ .ctrl3, 0 },     .{ .ctrl4, bdu },
                .{ .ctrl5, 0 },     .{ .ctrl6, 0 },   .{ .fifo_ctrl, 0 }, .{ .temp_cfg, temperature_enable },
                .{ .act_ths, 0 },   .{ .act_dur, 0 }, .{ .int1_cfg, 0 },  .{ .int2_cfg, 0 },
                .{ .click_cfg, 0 },
            });
            self.encoded = .{};
            try self.program_thresholds();
            try self.check(.ctrl1, 0);
            try self.check(.ctrl4, bdu);
            try self.clear_sources();
            self.events = .{};
            self.staged_events = null;
            self.applied = null;
            self.phase = .idle;
        }

        pub fn deinit(self: *Self) void {
            if (self.phase == .sampling or self.phase == .streaming) self.stop() catch |err|
                std.log.debug("LIS3DH stop: {s}", .{@errorName(err)});
            if (self.phase == .faulted) {
                for ([_]RegisterValue{ .{ .ctrl1, 0 }, .{ .ctrl3, 0 }, .{ .fifo_ctrl, 0 }, .{ .ctrl5, 0 } }) |entry|
                    self.write(entry[0], entry[1]) catch |err| std.log.debug("LIS3DH shutdown: {s}", .{@errorName(err)});
            }
            self.phase = .off;
            self.applied = null;
        }

        fn wire_us(self: *const Self, bytes: u64) u64 {
            return ceil_div(bytes * 9_000_000, self.scl_hz);
        }

        fn service_deadline(self: *const Self, batch: u16, fast: u32) IMU.Error!u32 {
            const chunk = @min(self.max_read_bytes / frame_bytes, batch);
            const full = batch / chunk;
            const tail = batch % chunk;
            const wire = 4 * self.wire_us(5) + 4 * self.wire_us(4) +
                full * self.wire_us(chunk * frame_bytes + 3) +
                (if (tail != 0) self.wire_us(tail * frame_bytes + 3) else 0) +
                2 * self.wire_us(3) + self.wire_us(9);
            const period = @as(u64, batch) * period_numerator / fast;
            // FIFO_SRC before each source, a second read of each source that holds an event, and
            // a write after an orientation.
            const events = 6 * self.wire_us(4) + self.wire_us(3);
            const pass = wire + events + scheduling_us;
            const deadline = (@as(u64, 29 - batch) * period_numerator / fast) -| (2 * pass);
            if (wire > period / 2 or pass > period or deadline == 0) return error.InvalidConfig;
            return @intCast(deadline);
        }

        pub fn configure(self: *Self, cfg: IMU.Config) IMU.Error!IMU.Applied {
            try self.take_deferred_error();
            if (self.phase != .idle) return self.phase_error();
            if (self.scl_hz == 0 or self.scl_hz > 400_000 or self.max_read_bytes < frame_bytes or
                cfg.batch_frames > limit or cfg.gyro_range_dps != null or cfg.mag_rate_mhz != null)
                return error.InvalidConfig;
            const ri = for (rates, 0..) |rate, i| {
                if (rate >= cfg.rate_mhz) break i;
            } else return error.InvalidConfig;
            const range = std.mem.indexOfScalar(u16, &ranges, cfg.accel_range_g orelse return error.InvalidConfig) orelse
                return error.InvalidConfig;
            const rate = rates[ri];
            const ceiling = cfg.bandwidth_mhz orelse rate / 2;
            const bw = if (rate / 2 <= ceiling) rate / 2 else if (rate / 9 <= ceiling) rate / 9 else return error.InvalidConfig;
            const deadline = if (cfg.batch_frames != 0) try self.service_deadline(cfg.batch_frames, fast_rate(rate)) else null;
            const requested = self.staged_events orelse self.events;
            self.encoded = encode_events(requested, range, rate) catch |err| {
                self.staged_events = null;
                return err;
            };
            self.events = requested;
            self.staged_events = null;
            self.applied = .{
                .rate_mhz = rate,
                .accel_range_g = cfg.accel_range_g,
                .gyro_range_dps = null,
                .batch_frames = cfg.batch_frames,
                .accel_ng_per_lsb = scales[range],
                .gyro_ndps_per_lsb = 0,
                .service_deadline_us = deadline,
                .accel_bandwidth_mhz = bw,
            };
            self.ctrl1 = odr_codes[ri] << 4 | axes_on;
            self.ctrl4 = bdu | @as(u8, @intCast(range * 16)) | (if (bw == rate / 9) @as(u8, hr) else 0);
            const nominal = @divTrunc(@as(i64, period_numerator) << 16, rate);
            self.sync = Sync.init(nominal, @max(1_000_000, @as(u64, period_numerator) * 256 / rate));
            return self.applied.?;
        }

        pub fn configure_events(self: *Self, cfg: IMU.EventConfig) IMU.Error!void {
            try self.take_deferred_error();
            if (self.phase != .idle) return self.phase_error();
            const unavailable = @as(u8, @bitCast(cfg.enabled)) & ~@as(u8, @bitCast(self.available_events()));
            if (unavailable != 0) return error.InvalidConfig;
            if (self.applied) |applied| {
                const range = std.mem.indexOfScalar(u16, &ranges, applied.accel_range_g.?).?;
                self.encoded = try encode_events(cfg, range, applied.rate_mhz);
                self.events = cfg;
            } else {
                _ = try encode_events(cfg, ranges.len - 1, rates[0]);
                self.staged_events = cfg;
            }
        }

        fn program_thresholds(self: *Self) IMU.Error!void {
            for (generators, self.encoded.motion) |gen, motion| {
                try self.write(gen.threshold, motion.threshold);
                try self.write(gen.duration, motion.duration);
            }
            const regs = [_]Reg{ .click_ths, .time_limit, .time_latency, .time_window };
            for (regs, self.encoded.click) |reg, value| try self.write(reg, value);
        }

        fn clear_sources(self: *Self) IMU.Error!void {
            for ([_]Reg{ .int1_src, .int2_src, .click_src }) |reg| _ = try self.byte(reg);
            self.held = @splat(false);
            self.tap_quiet_until = 0;
        }

        fn arm_events(self: *Self) IMU.Error!void {
            for (generators, self.encoded.motion) |gen, motion| try self.write(gen.cfg, motion.cfg);
            try self.write(.click_cfg, self.encoded.click_cfg);
        }

        fn reset_fifo(self: *Self) IMU.Error!void {
            try self.write(.fifo_ctrl, 0);
            self.fifo_started_at = self.now();
            try self.write(.fifo_ctrl, self.fifo_ctrl);
            self.consumed = 0;
            self.flags.discard_first = true;
            self.sync.rebase();
        }

        fn restart_fifo(self: *Self) IMU.Error!void {
            try self.reset_fifo();
            try self.verify_running();
        }

        fn verify_running(self: *Self) IMU.Error!void {
            // DS §7: TEMP_CFG through CTRL5 are contiguous. FIFO_CTRL alone
            // cannot catch a restart while it is being written.
            var actual: [6]u8 = undefined;
            try self.read(.temp_cfg, &actual);
            const expected = [_]u8{
                temperature_enable, self.ctrl1,                       self.encoded.filter, self.route,
                self.ctrl4,         self.encoded.latch | fifo_enable,
            };
            if (!std.mem.eql(u8, &actual, &expected)) return self.fault(error.Faulted);
        }

        pub fn start(self: *Self, options: IMU.Start) IMU.Error!void {
            try self.take_deferred_error();
            if (self.phase != .idle) return self.phase_error();
            const a = self.applied orelse return error.NotConfigured;
            if (options.stream and a.batch_frames == 0) return error.InvalidConfig;

            try self.program_thresholds();
            try self.write_regs(&.{
                .{ .ctrl2, self.encoded.filter }, .{ .ctrl5, self.encoded.latch },
                .{ .ctrl4, self.ctrl4 },          .{ .ctrl1, self.ctrl1 },
            });
            const slow = slow_period(a.rate_mhz);
            self.clock.sleep_us(if (self.ctrl4 & hr != 0) 7 * slow else @max(slow, 1600));
            _ = try self.byte(.reference);
            // The previous session can latch a source after stop's last read. Clear
            // it while the generators are off: once armed, a stationary face can
            // latch its transition on the very next conversion.
            try self.clear_sources();
            try self.arm_events();

            self.route = self.encoded.route;
            self.fifo_ctrl = fifo_stream;
            if (options.stream) {
                self.fifo_ctrl |= @intCast(a.batch_frames - 1);
                self.route |= 0x02 | (if (a.batch_frames == 1) @as(u8, 0x10) else 0x04);
            }
            try self.write(.ctrl3, self.encoded.route);
            try self.write(.ctrl5, self.encoded.latch | fifo_enable);
            try self.reset_fifo();
            if (options.stream) try self.write(.ctrl3, self.route);
            try self.verify_running();
            self.temperature_ready_at = self.now() +| (2 * slow);
            self.flags.gap = false;
            self.last_host = null;
            self.phase = if (options.stream) .streaming else .sampling;
        }

        pub fn stop(self: *Self) IMU.Error!void {
            try self.take_deferred_error();
            if (self.phase == .idle) return;
            if (self.phase != .sampling and self.phase != .streaming) return self.phase_error();
            try self.read_events(.all);
            try self.write(.ctrl1, 0);
            try self.read_events(.all);
            try self.write_regs(&.{
                .{ .ctrl3, 0 },    .{ .fifo_ctrl, 0 }, .{ .ctrl5, 0 },
                .{ .int1_cfg, 0 }, .{ .int2_cfg, 0 },  .{ .click_cfg, 0 },
            });
            self.phase = .idle;
        }

        pub fn interrupt(self: *Self) void {
            self.irq.store(self.irq.load() +% 1);
        }

        pub fn pending(self: *Self) bool {
            return self.irq.load() != self.serviced_irq.load();
        }

        fn queue(self: *Self, kind: EventKind, event: IMU.MotionEvent) void {
            const slot = &self.slots[@backingInt(kind)];
            if (slot.* != null) self.dropped_events +|= 1 else slot.* = event;
        }

        pub fn next_event(self: *Self) ?IMU.MotionEvent {
            for (&self.slots) |*slot| {
                const event = slot.* orelse continue;
                slot.* = null;
                return event;
            }
            return null;
        }

        fn queued_events(self: *const Self) usize {
            var count: usize = 0;
            for (self.slots) |slot| count += @intFromBool(slot != null);
            return count;
        }

        /// Queue the event a source holds and return the source, or null without a new event.
        /// After a read the chip sets the source again until the sample that caused the event is
        /// over, so a source that stays set still holds the same event.
        fn read_source(self: *Self, held: *bool, register: Reg, kind: EventKind) IMU.Error!?u8 {
            const read_at = self.now();
            const src = try self.byte(register);
            if (src & source_active == 0) {
                held.* = false;
                return null;
            }
            const reported = held.*;
            if (!reported) self.queue_source(kind, src, read_at);
            held.* = try self.byte(register) & source_active != 0;
            return if (reported) null else src;
        }

        fn queue_source(self: *Self, kind: EventKind, src: u8, read_at: u64) void {
            switch (kind) {
                // The read that reports a tap also ends the chip's own quiet time, so the
                // ringing that follows comes back as more taps.
                .tap => if (src & 7 != 0 and read_at >= self.tap_quiet_until) {
                    self.tap_quiet_until = read_at +| @as(u64, self.events.tap_quiet_ms) * 1000;
                    self.queue(.tap, .{ .tap = .{
                        .axis = @fromBackingInt(@intCast(@ctz(src & 7))),
                        .negative = src & 0x08 != 0,
                        .double = src & 0x20 != 0,
                    } });
                },
                .free_fall => self.queue(.free_fall, .free_fall),
                .wake_up => self.queue(.wake_up, .{ .wake_up = .{ .axes = if (src & all_directions == 0) null else .{
                    src & 0x03 != 0, src & 0x0c != 0, src & 0x30 != 0,
                } } }),
                .orientation => if (one_direction(src)) |direction| {
                    const face: IMU.Face = @fromBackingInt(@intCast(@ctz(direction) ^ 1));
                    self.queue(.orientation, .{ .orientation = .{ .face = face } });
                },
            }
        }

        /// A read of a source restarts the count of samples that its next event needs, so
        /// `.signalled` reads one source after the other only until INT1 is explained. A turn, a
        /// fall and a tap take several samples, and what causes them can also set a wake-up, again
        /// and again. So the wake-up is read first, then the turn, then the fall, then the tap.
        fn read_events(self: *Self, which: enum { all, signalled }) IMU.Error!void {
            var i: usize = generators.len;
            while (i != 0) {
                i -= 1;
                const gen = generators[i];
                const motion = self.encoded.motion[i];
                const held = &self.held[1 + i];
                if (motion.cfg == 0) continue;
                if (which == .signalled and !try self.event_signalled()) return;
                if (try self.read_source(held, gen.src, motion.kind)) |src| {
                    // Wait for any face but the one that is up now.
                    if (motion.kind == .orientation) if (one_direction(src)) |direction|
                        try self.write(gen.cfg, any_face & ~direction);
                }
                if (which == .signalled and held.*) return;
            }
            if (self.encoded.click_cfg == 0) return;
            if (which == .signalled and !try self.event_signalled()) return;
            _ = try self.read_source(&self.held[0], .click_src, .tap);
        }

        /// Whether INT1 is high for an event. While streaming the FIFO can hold it high too.
        /// A FIFO source stays set until frames are read, so one that is clear after INT1 was
        /// seen high is not the reason. One that is set leaves the reason open until the FIFO
        /// has been read again.
        fn event_signalled(self: *Self) IMU.Error!bool {
            if (!try self.int1_high()) return false;
            if (self.phase != .streaming) return true;
            const src = try self.byte(.fifo_src);
            // Data ready, for a batch of one, can be set before the first frame arrives.
            if (self.applied.?.batch_frames == 1) return src & 31 == 0 and !self.flags.discard_first;
            return src & 0xc0 == 0; // WTM and OVRN_FIFO
        }

        fn int1_high(self: *Self) IMU.Error!bool {
            const pin = self.int1 orelse return false;
            const pin_level = pin.read() catch |err| return self.fault(if (err == error.Timeout) error.Timeout else error.BusError);
            // The second read of a source can come after its sample and clear it for good.
            if (pin_level == .low) self.held = @splat(false);
            return pin_level == .high;
        }

        fn level(self: *Self) IMU.Error!u8 {
            var out: [2]u8 = undefined;
            try self.read(.fifo_ctrl, &out);
            if (out[0] != self.fifo_ctrl) return self.fault(error.Faulted);
            return if (out[1] & 0x40 != 0) fifo_depth else out[1] & 31;
        }

        fn decode(data: *const [6]u8, at: u64, gap: bool) IMU.Frame {
            return .{
                .timestamp_us = at,
                .accel = .{
                    std.mem.readInt(i16, data[0..2], .little),
                    std.mem.readInt(i16, data[2..4], .little),
                    std.mem.readInt(i16, data[4..6], .little),
                },
                .gyro = @splat(0),
                .flags = .{ .accel = true, .gyro = false, .gap_before = gap },
            };
        }

        /// Whether the FIFO could have filled within `elapsed` of holding `count` frames.
        /// AN §9.1 and §9.3.3 disagree on whether the read position then moves.
        fn may_have_filled(self: *const Self, count: usize, elapsed: u64) bool {
            const fast = fast_rate(self.applied.?.rate_mhz);
            // Compare with the first time the guard can reach 32. This is
            // equivalent to the arrival bound without multiplying elapsed time.
            return elapsed >= ceil_div(@as(u64, fifo_depth - count - 1) * period_numerator, fast);
        }

        fn burst_frames(self: *const Self, count: usize) usize {
            return @min(count, @min(limit, self.max_read_bytes / frame_bytes));
        }

        /// Returns the newest FIFO frame. `NotReady` without waiting when none has arrived.
        /// A full FIFO may end in an old frame, so a call about 32 or more sample periods
        /// after the last one restarts it and sleeps until the second new frame, normally
        /// about two periods. After three slow-side periods without one the driver is
        /// `Faulted` and the call returns `Timeout`. If the host is held so long during the
        /// wait that the FIFO fills again, the call restarts it and returns `NotReady`.
        pub fn read_frame(self: *Self) IMU.Error!IMU.Frame {
            try self.take_deferred_error();
            if (self.phase != .sampling) return self.phase_error();
            const slow = slow_period(self.applied.?.rate_mhz);
            var deadline: ?u64 = null;
            while (true) {
                const before = self.now();
                const count = try self.level();
                if (count == fifo_depth) {
                    try self.restart_fifo();
                    if (deadline != null) return error.NotReady;
                    deadline = self.now() +| 3 * @as(u64, slow);
                } else if (count > @intFromBool(self.flags.discard_first)) {
                    return self.read_newest(before, count);
                } else {
                    const limit_at = deadline orelse return error.NotReady;
                    if (before >= limit_at) return self.fault(error.Timeout);
                }
                self.clock.sleep_us(ceil_div(slow, 4));
            }
        }

        fn read_newest(self: *Self, before: u64, count: usize) IMU.Error!IMU.Frame {
            var remaining = count;
            var last: [6]u8 = undefined;
            while (remaining != 0) {
                const take = self.burst_frames(remaining);
                const data = self.output[0 .. take * frame_bytes];
                try self.read(.out_x, data);
                last = data[data.len - frame_bytes ..][0..6].*;
                remaining -= take;
            }
            try self.check(.fifo_ctrl, self.fifo_ctrl);
            const end = self.now();
            self.flags.discard_first = false;
            // This frame is at least as new as the level read, but a FIFO that
            // filled since can hand an old one to the next call.
            if (self.may_have_filled(count, end - before)) try self.restart_fifo();
            return decode(&last, end, false);
        }

        pub fn read_temperature(self: *Self) IMU.Error!i32 {
            try self.take_deferred_error();
            if (self.phase != .sampling and self.phase != .streaming) return self.phase_error();
            if (self.now() < self.temperature_ready_at) {
                try self.check(.ctrl1, self.ctrl1);
                return error.NotReady;
            }
            var raw: [2]u8 = undefined;
            try self.read(.out_adc3, &raw);
            try self.check(.ctrl1, self.ctrl1);
            return 25_000 + @divTrunc(@as(i32, std.mem.readInt(i16, &raw, .little)) * 1000, 256);
        }

        pub const AxisTest = struct {
            change: u16, // absolute change in ten-bit digits, rounded to the nearest digit
            passed: bool,
        };
        pub const SelfTest = struct { accel: [3]AxisTest };

        fn test_average(self: *Self) IMU.Error![3]i32 {
            var sum: [3]i32 = @splat(0);
            for (0..6) |i| {
                const deadline = self.now() +| (3 * slow_period(50_000));
                while (true) {
                    if (try self.byte(.status) & 0x08 != 0) break;
                    if (self.now() >= deadline) return self.fault(error.Timeout);
                    self.clock.sleep_us(1000);
                }
                var data: [6]u8 = undefined;
                try self.read(.out_x, &data);
                if (i == 0) continue;
                for (&sum, 0..) |*axis, j| axis.* += std.mem.readInt(i16, data[j * 2 ..][0..2], .little) >> 6;
            }
            return sum;
        }

        pub fn self_test(self: *Self) IMU.Error!SelfTest {
            try self.take_deferred_error();
            if (self.phase != .idle) return self.phase_error();
            if (self.max_read_bytes < frame_bytes) return error.InvalidConfig;
            // DS §3.2.2 and AN §12.
            const test_ctrl1 = 0x40 | axes_on;
            try self.write(.ctrl4, bdu);
            try self.write(.ctrl1, test_ctrl1);
            self.clock.sleep_ms(90);
            const baseline = try self.test_average();
            try self.check(.ctrl1, test_ctrl1);
            try self.write(.ctrl4, bdu | 2);
            self.clock.sleep_ms(90);
            const stimulated = try self.test_average();
            try self.check(.ctrl1, test_ctrl1);
            try self.check(.ctrl4, bdu | 2);
            try self.write(.ctrl1, 0);
            try self.write(.ctrl4, bdu);
            var result: SelfTest = undefined;
            for (&result.accel, baseline, stimulated) |*axis, before, after| {
                const difference = @abs(after - before);
                axis.* = .{ .change = @intCast((difference + 2) / 5), .passed = difference >= 17 * 5 and difference <= 360 * 5 };
            }
            return result;
        }

        fn note_loss(self: *Self, eligible: bool) void {
            // Both callers are in a streaming pass, possibly already faulted.
            if (eligible) {
                self.flags.lost = true;
                self.flags.gap = self.last_host != null;
            } else {
                self.flags.progress = true;
            }
        }

        fn overflow(self: *Self, result: *IMU.Serviced) IMU.Error!void {
            const period = @as(u64, period_numerator) / fast_rate(self.applied.?.rate_mhz);
            self.note_loss(!self.flags.discard_first or self.now() - self.fifo_started_at >= period);
            try self.restart_fifo();
            result.more = true;
            result.drained = false;
        }

        fn fifo_pass(self: *Self, frames: []IMU.Frame, result: *IMU.Serviced) IMU.Error!void {
            const a = self.applied.?;
            var before: u64 = 0;
            var count: usize = 0;
            var pair: ?Sync.Pair = null;
            var known_span: ?bool = null;
            errdefer if (known_span) |eligible| self.note_loss(eligible);
            for (0..4) |_| {
                before = self.now();
                count = try self.level();
                const after = self.now();
                if (count == 0) return;
                if (count == fifo_depth) {
                    known_span = null;
                    return self.overflow(result);
                }
                known_span = count > @intFromBool(self.flags.discard_first);
                pair = Sync.frame_pair(self.consumed +% @as(u32, @intCast(count - 1)), before, after, slow_period(a.rate_mhz), @intCast(self.wire_us(5) + scheduling_us));
                if (pair != null) break;
                self.sync.rejected_pairs +|= 1;
            }
            if (pair == null and !self.sync.usable(self.now())) {
                result.more = true;
                result.drained = false;
                return;
            }
            const take = @min(count, a.batch_frames);
            var n: usize = 0;
            while (n < take) {
                const burst = self.burst_frames(take - n);
                try self.read(.out_x, self.output[n * frame_bytes ..][0 .. burst * frame_bytes]);
                n += burst;
            }
            const end = self.now();
            try self.check(.fifo_ctrl, self.fifo_ctrl);
            if (self.may_have_filled(count, end - before)) {
                known_span = null;
                return self.overflow(result);
            }

            if (pair) |valid| _ = self.sync.observe(valid);
            for (0..take) |i| {
                const index = self.consumed +% @as(u32, @intCast(i));
                if (self.flags.discard_first) {
                    self.flags.discard_first = false;
                    continue;
                }
                var stamp = self.sync.host_time(index).?;
                if (self.last_host) |last| {
                    const period: u64 = @intCast(@divTrunc(self.sync.rate, 65536));
                    if (!self.flags.gap) stamp = std.math.clamp(stamp, last +| period -| period / 8, last +| period +| period / 8);
                    stamp = @max(last, stamp);
                }
                stamp = @min(stamp, end);
                frames[result.frames] = decode(self.output[i * frame_bytes ..][0..6], stamp, self.flags.gap);
                self.last_host = stamp;
                self.flags.gap = false;
                result.frames += 1;
            }
            self.consumed +%= @intCast(take);
            result.more = count > take;
            result.drained = !result.more;
        }

        fn service_active(self: *Self, frames: []IMU.Frame, result: *IMU.Serviced) IMU.Error!void {
            if (self.phase == .off or self.phase == .faulted) return self.phase_error();
            self.serviced_irq.store(self.irq.load());
            if (self.phase == .idle) return;
            if (self.phase == .sampling) try self.check(.ctrl1, self.ctrl1);
            if (self.phase == .streaming) try self.fifo_pass(frames, result);
            if (result.drained) try self.read_events(.signalled);
            result.more = result.more or try self.int1_high();
            result.more = result.more or self.pending();
        }

        pub fn service(self: *Self, frames: []IMU.Frame) IMU.Error!IMU.Serviced {
            try self.take_deferred_error();
            // Reject the argument before any work, so it is never a latched error.
            if (self.phase == .streaming and frames.len < self.applied.?.batch_frames) return error.InvalidConfig;
            var result: IMU.Serviced = .{
                .frames = 0,
                .lost_frames = 0,
                .dropped_events = 0,
                .more = false,
                .drained = true,
                .lost_since_last = false,
            };
            const events_before = self.queued_events();
            if ((self.phase == .off or self.phase == .faulted) and
                (self.flags.lost or self.flags.progress or self.dropped_events != 0))
            {
                result.more = true;
                result.drained = false;
            } else self.service_active(frames, &result) catch |err| {
                if (result.frames == 0 and !self.flags.lost and !self.flags.progress and self.dropped_events == 0 and
                    self.queued_events() == events_before) return err;
                self.deferred_error = err;
                result.more = true;
                result.drained = false;
            };
            result.dropped_events = self.dropped_events;
            self.dropped_events = 0;
            if (self.flags.progress) {
                result.more = true;
                result.drained = false;
                self.flags.progress = false;
            }
            if (self.flags.lost) {
                result.lost_frames = null;
                result.lost_since_last = true;
                self.flags.lost = false;
            }
            return result;
        }
    };
}

test {
    _ = @import("LIS3DH_test.zig");
}
