const std = @import("std");
const Stream = @import("LIS3DH.zig").Stream;
const IMU = @import("../base/IMU.zig");
const Bus = @import("../base/I2C_Device.zig");
const Clock = @import("../base/ClockDevice.zig");
const Pin = @import("../base/Digital_IO.zig");
const Absolute = @import("../root.zig").time.Absolute;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const expect_error = std.testing.expectError;

/// AN3308 describes two effects of a sample that arrives at a full FIFO: the read
/// position moves to the next oldest frame (§9.1 Table 36), or it stays on the slot
/// that now holds the new frame (§9.3.3 Figure 28).
const Overwrite = enum { moves_read, in_place };
const overwrites = [_]Overwrite{ .moves_read, .in_place };

const Model = struct {
    const defaults: [64]u8 = blk: {
        var regs: [64]u8 = @splat(0);
        regs[0x0f] = 0x33;
        regs[0x1e] = 0x10;
        regs[0x20] = 7;
        break :blk regs;
    };
    const rates = [_]u32{ 0, 1_000, 10_000, 25_000, 50_000, 100_000, 200_000, 400_000, 0, 1_344_000 };

    regs: [64]u8 = defaults,
    time: u64 = 0,
    next_sample: u64 = 0,
    scl: u32 = 400_000,
    read_limit: usize = 96,
    period_override: ?u64 = null,
    serial: i16 = 0,
    next: usize = 0,
    write_slot: usize = 0,
    len: usize = 0,
    overwrite: Overwrite = .moves_read,
    fifo: [32][3]i16 = undefined,
    last_pop: [3]i16 = @splat(0),
    direct: [3]i16 = @splat(0),
    motion: [3]i16 = .{ 0, 0, 960 },
    /// Added to the x axis, one value for each sample to come.
    shock: []const i16 = &.{},
    /// For the two generators: samples in a row that met the condition, counted from the last
    /// read of the source, and samples until the generator can set the source again.
    met: [2]u16 = @splat(0),
    rearm: [2]u8 = @splat(0),
    click: struct {
        /// `blocked`: until the signal is below the threshold again.
        state: enum { idle, blocked, over, latency, window } = .idle,
        samples: u16 = 0,
        /// The first tap of a double tap has been recognized.
        first: bool = false,
        axis: u8 = 0,
    } = .{},
    /// What a read of INT1_SRC, INT2_SRC or CLICK_SRC sets again until the next sample.
    repeat: [3]u8 = @splat(0),
    overrun: bool = false,
    watermark: bool = false,
    ready: bool = false,
    /// Receives the rising edges of INT1.
    isr: ?IMU = null,
    filtered: bool = false,
    transfers: usize = 0,
    fail_at: ?usize = null,
    reset_at: ?usize = null,
    sleeps: usize = 0,
    reset_in_sleep: bool = false,
    reset_on_stream_write: bool = false,
    stall_at: ?usize = null,
    stall_us: u64 = 0,
    latch_at: ?usize = null,
    latch_on_arm: bool = false,
    latch_register: u8 = 0x39,
    latch_bits: u8 = 0x51,
    freeze_samples: bool = false,
    stimuli: [3]i16 = .{ 17, -360, 16 },

    fn ptr(ctx: *anyopaque) *Model {
        return @ptrCast(@alignCast(ctx));
    }

    fn bus(self: *Model) Bus {
        return .{ .ptr = self, .vtable = &.{ .writev_fn = write, .writev_then_readv_fn = read, .readv_fn = null } };
    }

    fn clock(self: *Model) Clock {
        return .{ .ptr = self, .vtable = &.{ .get_time_since_boot = now, .sleep = sleep } };
    }

    fn pin(self: *Model) Pin {
        return .{ .ptr = self, .vtable = &.{ .read_fn = read_pin, .set_direction_fn = set_direction, .set_bias_fn = set_bias, .write_fn = write_pin } };
    }

    fn now(ctx: *anyopaque) Absolute {
        return .from_us(ptr(ctx).time);
    }

    fn sleep(ctx: *anyopaque, us: u64) void {
        const self = ptr(ctx);
        self.sleeps += 1;
        if (self.reset_in_sleep) {
            self.reset_in_sleep = false;
            self.reset();
        }
        self.advance(us);
    }

    fn reset(self: *Model) void {
        self.regs = defaults;
        self.clear_fifo();
        self.ready = false;
        self.filtered = false;
        self.direct = @splat(0);
        self.met = @splat(0);
        self.rearm = @splat(0);
        self.repeat = @splat(0);
        self.click = .{};
    }

    fn clear_fifo(self: *Model) void {
        self.next = 0;
        self.write_slot = 0;
        self.len = 0;
        self.overrun = false;
        self.watermark = false;
    }

    fn period(self: *const Model) u64 {
        const rate = rates[self.regs[0x20] >> 4];
        return self.period_override orelse if (rate != 0) 1_000_000_000 / @as(u64, rate) else 0;
    }

    fn fifo_enabled(self: *const Model) bool {
        return self.regs[0x24] & 0x40 != 0;
    }

    fn streaming(self: *const Model) bool {
        return self.fifo_enabled() and self.regs[0x2e] & 0xc0 == 0x80;
    }

    fn sample(self: *Model) void {
        const was_high = self.int1_high();
        defer if (!was_high and self.int1_high()) if (self.isr) |imu| imu.interrupt();
        self.serial = (self.serial + 1) & 0x1ff;
        const n = self.serial;
        self.ready = true;
        if (self.streaming()) {
            if (self.len == 32) {
                if (self.overwrite == .moves_read) self.next = (self.next + 1) % 32;
                self.len -= 1;
            }
            self.fifo[self.write_slot] = .{ n * 64, -n * 64, n * 32 };
            self.write_slot = (self.write_slot + 1) % 32;
            self.len += 1;
            self.overrun = self.len == 32;
            self.update_watermark();
        }
        if (!self.fifo_enabled()) {
            self.direct = .{ 640, 1280, -640 };
            if (self.regs[0x23] & 2 != 0) for (&self.direct, self.stimuli) |*v, change| {
                v.* += change * 64;
            };
        }

        self.repeat = @splat(0);
        var felt = self.motion;
        if (self.shock.len != 0) {
            felt[0] += self.shock[0];
            self.shock = self.shock[1..];
        }
        for (0..2) |i| self.run_generator(i, felt);
        self.run_click(felt);
    }

    /// The conditions the driver uses. For the wake-up, the high-pass filter takes away the
    /// board at rest.
    fn run_generator(self: *Model, i: usize, motion: [3]i16) void {
        const reg = 0x30 + 4 * i;
        const generator = self.regs[reg];
        self.rearm[i] -|= 1;
        const step = ([_]i16{ 16, 32, 62, 186 })[self.regs[0x23] >> 4 & 3];
        const limit: u16 = @intCast(step * (self.regs[reg + 2] & 0x7f));
        var high: u8 = 0;
        for (motion, [3]i16{ 0, 0, 960 }, 0..) |raw, rest, axis| {
            const mg: i16 = if (generator & 0xc0 == 0) @intCast(@abs(raw - rest)) else raw;
            if (@abs(mg) > limit) high |= @as(u8, 1) << @intCast(2 * axis + @intFromBool(mg > 0));
        }
        const directions: ?u8 = switch (generator & 0xc0) {
            0xc0 => if (@popCount(high) == 1 and high & generator != 0) high else null,
            0x80 => if (high == 0) 0x15 else null,
            0x00 => if (high & generator != 0) high else null,
            else => null,
        };
        self.met[i] = if (directions == null) 0 else self.met[i] + 1;
        if (self.rearm[i] != 0 or self.met[i] <= self.regs[reg + 3]) return;
        self.regs[reg + 1] = 0x40 | (directions orelse return);
        self.repeat[i] = self.regs[reg + 1];
        self.met[i] = 0;
        self.rearm[i] = 3;
    }

    /// AN3308 §8.1 and §8.2, with the board at rest filtered out. A read of CLICK_SRC starts
    /// the engine again in any state, which also ends the latency.
    fn run_click(self: *Model, motion: [3]i16) void {
        const engine = &self.click;
        const enabled = self.regs[0x38];
        if (enabled == 0) return;
        const full_scale = @as(i32, 2000) << @intCast(self.regs[0x23] >> 4 & 3);
        var over: u8 = 0;
        for (motion, [3]i16{ 0, 0, 960 }, 0..) |raw, rest, axis| {
            if (@abs(@as(i32, raw) - rest) * 128 > full_scale * (self.regs[0x3a] & 0x7f))
                over |= @as(u8, 1) << @intCast(axis);
        }
        switch (engine.state) {
            .blocked => if (over == 0) {
                engine.* = .{};
            },
            .idle, .window => if (over != 0) {
                engine.state = .over;
                engine.samples = 1;
                engine.axis = over & ~(over - 1);
            } else if (engine.state == .window) {
                engine.samples -|= 1;
                if (engine.samples == 0) engine.* = .{};
            },
            .over => if (over != 0) {
                engine.samples += 1;
                if (engine.samples > self.regs[0x3b]) engine.* = .{ .state = .blocked };
            } else {
                const double = enabled & 0x2a != 0;
                if (!double or engine.first) self.tap((if (double) @as(u8, 0x60) else 0x50) | engine.axis);
                engine.first = double and !engine.first;
                engine.state = .latency;
                engine.samples = self.regs[0x3c];
            },
            .latency => {
                engine.samples -|= 1;
                if (engine.samples == 0) {
                    engine.state = if (engine.first) .window else .idle;
                    engine.samples = self.regs[0x3d];
                }
            },
        }
    }

    /// A tap that the next read finds, in a sample that is not over yet.
    fn tap(self: *Model, bits: u8) void {
        self.regs[0x39] = bits;
        self.repeat[2] = bits;
    }

    fn advance(self: *Model, us: u64) void {
        self.time += us;
        if (self.freeze_samples or self.regs[0x20] >> 4 == 0) return;
        while (self.next_sample <= self.time) : (self.next_sample += self.period()) self.sample();
    }

    fn transfer(self: *Model, bytes: usize) Bus.InterfaceError!void {
        self.transfers += 1;
        if (self.transfers == self.reset_at) self.reset();
        if (self.transfers == self.stall_at) self.advance(self.stall_us);
        if (self.transfers == self.latch_at) self.regs[self.latch_register] = self.latch_bits;
        // Round each transfer up to the host clock resolution.
        self.advance((bytes * 9_000_000 + self.scl - 1) / self.scl);
        if (self.transfers == self.fail_at) return error.NoAcknowledge;
    }

    fn write(ctx: *anyopaque, _: Bus.Address, chunks: []const []const u8) Bus.InterfaceError!void {
        const self = ptr(ctx);
        const cmd = chunks[0];
        try expect_protocol(chunks.len == 1 and cmd.len == 2);
        const reg = cmd[0];
        try expect_protocol(switch (reg) {
            0x1f...0x25, 0x2e, 0x30, 0x32...0x34, 0x36...0x38, 0x3a...0x3f => true,
            else => false,
        });
        if (self.reset_on_stream_write and reg == 0x2e and cmd[1] & 0xc0 == 0x80) {
            self.reset_on_stream_write = false;
            self.reset();
        }
        try self.transfer(3);
        const old = self.regs[reg];
        self.regs[reg] = cmd[1];
        switch (reg) {
            0x20 => if (self.regs[0x20] >> 4 != old >> 4) {
                self.ready = false;
                self.next_sample = self.time + self.period();
            },
            0x24 => {
                self.regs[reg] &= 0x7f; // BOOT reloads trim, retaining configuration.
                if (!self.fifo_enabled()) self.clear_fifo();
                if (old & 0x40 == 0 and self.fifo_enabled()) self.last_pop = self.direct;
            },
            0x2e => if (cmd[1] >> 6 == 0) self.clear_fifo(),
            0x38 => {
                self.click = .{};
                if (self.latch_on_arm and cmd[1] != 0 and self.filtered) self.regs[0x39] = self.latch_bits;
            },
            0x30, 0x34 => {
                self.met[(reg - 0x30) / 4] = 0;
                self.rearm[(reg - 0x30) / 4] = 3;
            },
            else => {},
        }
    }

    fn expect_protocol(ok: bool) Bus.InterfaceError!void {
        if (!ok) return error.IllegalAddress;
    }

    fn read(ctx: *anyopaque, _: Bus.Address, tx: []const []const u8, rx: []const []u8) Bus.InterfaceError!void {
        const self = ptr(ctx);
        const cmd = tx[0][0];
        const data = rx[0];
        const reg = cmd & 0x7f;
        try expect_protocol(tx.len == 1 and tx[0].len == 1 and rx.len == 1 and
            data.len <= self.read_limit and (cmd & 0x80 != 0) == (data.len > 1));
        try self.transfer(data.len + 3);
        if (reg == 0x28) {
            try expect_protocol(data.len % 6 == 0);
            for (0..data.len / 6) |i| {
                var raw = self.direct;
                if (self.fifo_enabled()) {
                    if (self.streaming() and self.len != 0) {
                        self.last_pop = self.fifo[self.next];
                        self.next = (self.next + 1) % 32;
                        self.len -= 1;
                        self.overrun = false;
                        self.update_watermark();
                    }
                    raw = self.last_pop;
                }
                for (raw, 0..) |axis, j| std.mem.writeInt(i16, data[i * 6 + j * 2 ..][0..2], axis, .little);
                self.ready = false;
            }
            return;
        }
        for (data, reg..) |*byte, r| {
            byte.* = switch (r) {
                0x27 => if (self.ready) 8 else 0,
                0x2f => self.fifo_status(),
                else => self.regs[r],
            };
            switch (r) {
                0x26 => self.filtered = true,
                0x31, 0x35 => {
                    self.regs[r] = self.repeat[(r - 0x31) / 4];
                    self.met[(r - 0x31) / 4] = 0;
                },
                0x39 => {
                    self.regs[r] = self.repeat[2];
                    self.click = .{ .state = .blocked };
                },
                else => {},
            }
        }
    }

    fn update_watermark(self: *Model) void {
        const threshold = self.regs[0x2e] & 31;
        if (self.len > threshold) self.watermark = true;
        if (self.len < threshold) self.watermark = false;
    }

    fn fifo_status(self: *const Model) u8 {
        return @as(u8, @intCast(@min(self.len, 31))) |
            (if (self.watermark) @as(u8, 0x80) else 0) |
            (if (self.overrun) @as(u8, 0x40) else 0) |
            (if (self.len == 0) @as(u8, 0x20) else 0);
    }

    fn set_direction(_: *anyopaque, _: Pin.Direction) Pin.SetDirError!void {
        return error.Unsupported;
    }

    fn set_bias(_: *anyopaque, _: ?Pin.State) Pin.SetBiasError!void {
        return error.Unsupported;
    }

    fn write_pin(_: *anyopaque, _: Pin.State) Pin.WriteError!void {
        return error.Unsupported;
    }

    fn read_pin(ctx: *anyopaque) Pin.ReadError!Pin.State {
        return if (ptr(ctx).int1_high()) .high else .low;
    }

    fn int1_high(self: *const Model) bool {
        const routes = self.regs[0x22];
        return (routes & 0x80 != 0 and self.regs[0x39] & 0x40 != 0) or
            (routes & 0x40 != 0 and self.regs[0x31] & 0x40 != 0) or
            (routes & 0x20 != 0 and self.regs[0x35] & 0x40 != 0) or
            (routes & 0x10 != 0 and self.ready) or
            (routes & 0x04 != 0 and self.fifo_status() & 0x80 != 0) or
            (routes & 0x02 != 0 and self.overrun);
    }

    fn driver(self: *Model, wired: bool) Stream(16) {
        return Stream(16).create(self.bus(), @fromBackingInt(0x18), self.clock(), if (wired) self.pin() else null, self.scl, self.read_limit);
    }
};

const cfg: IMU.Config = .{ .rate_mhz = 100_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 4 };
const orientation: IMU.EventConfig = .{ .enabled = .{ .orientation = true }, .orientation_threshold_deg = 60 };
/// More than the driver asks a face to hold, in samples at the rate of `cfg`.
const face_samples = 10;
const three_events: IMU.EventConfig = .{
    .enabled = .{ .single_tap = true, .wake_up = true, .orientation = true },
    .tap_threshold_mg = 320,
    .tap_shock_ms = 5,
    .wake_up_threshold_mg = 120,
    .orientation_threshold_deg = 60,
};

test "LIS3DH restart during the start settle wait" {
    var model: Model = .{};
    var dev = model.driver(false);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(cfg);
    model.reset_in_sleep = true;
    try expect_error(error.Faulted, imu.start(.{ .stream = true }));
}

test "LIS3DH restart during FIFO recovery" {
    for (overwrites) |overwrite| try restart_during_recovery(overwrite);
}

fn restart_during_recovery(overwrite: Overwrite) !void {
    var model: Model = .{ .overwrite = overwrite };
    var dev = model.driver(false);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(cfg);
    try imu.start(.{ .stream = true });
    model.advance(34 * model.period());
    model.reset_on_stream_write = true; // Between bypass and stream writes.
    var frames: [4]IMU.Frame = undefined;
    const report = try imu.service(&frames);
    try expect(report.lost_since_last and report.lost_frames == null and report.more);
    try expect_error(error.Faulted, imu.service(&frames));
}

test "LIS3DH every slow poll returns a current frame at every rate and chip speed" {
    for (overwrites) |overwrite| for (Model.rates[1..], 1..) |rate, i| {
        if (i == 8) continue;
        const nominal = 1_000_000_000 / @as(u64, rate);
        const slow = nominal * 10 / 9 + 1;
        for ([_]u64{ slow - 1, nominal, nominal * 10 / 11 }) |period| {
            for ([_]u64{ 1, 31, 32, 33, 40, 100 }) |gap| {
                var model: Model = .{ .period_override = period, .overwrite = overwrite };
                var dev = model.driver(false);
                const imu = dev.imu();
                try imu.init();
                var polled = cfg;
                polled.rate_mhz = rate;
                polled.batch_frames = 0;
                _ = try imu.configure(polled);
                try imu.start(.{ .stream = false });
                for (0..3) |_| {
                    model.advance(gap * nominal);
                    const begin = model.time;
                    const sleeps = model.sleeps;
                    const newest = @as(i32, model.serial) * 64;
                    const level = model.len;
                    const frame = imu.read_frame() catch |err| {
                        // Only a caller that polls about once a sample may find nothing new.
                        try expect(err == error.NotReady and gap == 1);
                        try equal(sleeps, model.sleeps);
                        continue;
                    };
                    try expect(frame.accel[0] >= newest);
                    try expect(frame.timestamp_us >= begin and frame.timestamp_us <= model.time);
                    // At 31 the FIFO can fill before the driver reads its level.
                    const waited = model.sleeps > sleeps;
                    if (level != 31) try equal(level == 32, waited);
                    if (waited) try expect(frame.accel[0] > newest); // Sampled during the call.
                    // Three slow-side periods, one sleep, and the bus time of a whole FIFO.
                    try expect(model.time - begin <= 3 * slow + slow / 4 + 8_000);
                }
            }
        }
    };
}

test "LIS3DH polled wait for a frame is bounded" {
    for (overwrites) |overwrite| {
        var model: Model = .{ .overwrite = overwrite };
        var dev = model.driver(false);
        const imu = dev.imu();
        try imu.init();
        const a = try imu.configure(cfg);
        try imu.start(.{ .stream = false });

        // The host is held during the wait until the FIFO fills again.
        model.advance(40 * model.period());
        model.stall_at = model.transfers + 5; // Status after the restart's four transfers.
        model.stall_us = 40 * model.period();
        try expect_error(error.NotReady, imu.read_frame());
        model.advance(40 * model.period());
        const newest = @as(i32, model.serial) * 64;
        try expect((try imu.read_frame()).accel[0] > newest);

        // The chip answers but converts nothing.
        model.advance(40 * model.period());
        model.freeze_samples = true;
        const begin = model.time;
        try expect_error(error.Timeout, imu.read_frame());
        const slow = 10_000_000_000 / (9 * @as(u64, a.rate_mhz)) + 1;
        try expect(model.time - begin >= 3 * slow);
        try expect(model.time - begin <= 3 * slow + slow / 4 + 8_000);
        try expect_error(error.Faulted, imu.read_frame());
    }
}

test "LIS3DH polled reads stay current after the FIFO fills during a read" {
    for (overwrites) |overwrite| {
        for ([_]u64{ 1, 3, 12, 40 }) |stall| {
            var model: Model = .{ .read_limit = 7, .overwrite = overwrite };
            var dev = model.driver(false);
            const imu = dev.imu();
            try imu.init();
            _ = try imu.configure(cfg);
            try imu.start(.{ .stream = false });
            model.advance(30 * model.period());
            model.stall_at = model.transfers + 2; // After status, before the first output read.
            model.stall_us = stall * model.period();
            const newest = @as(i32, model.serial) * 64;
            const during = try imu.read_frame();
            try expect(during.accel[0] >= newest);
            for (0..3) |_| {
                model.advance(2 * model.period());
                const current = @as(i32, model.serial) * 64;
                try expect((try imu.read_frame()).accel[0] >= current);
            }
        }
    }
}

test "LIS3DH a board on a face through start reports it once" {
    var model: Model = .{};
    var dev = model.driver(true);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(cfg);
    try imu.configure_events(orientation);
    try imu.start(.{ .stream = false });
    model.advance(face_samples * model.period());
    _ = try imu.service(&.{});
    const event = imu.next_event() orelse return error.MissingOrientation;
    try equal(IMU.Face.z_up, event.orientation.face);
    // In the sample of the event and long after it.
    for ([_]u64{ 0, 1, 1, 20, 1 }) |periods| {
        model.advance(periods * model.period());
        _ = try imu.service(&.{});
        try equal(null, imu.next_event());
    }
    try equal(Pin.State.low, try model.pin().read());
}

test "LIS3DH admission reserves all three sources enabled after configure" {
    var model: Model = .{ .scl = 399_000, .read_limit = 96 };
    var dev = model.driver(true);
    const imu = dev.imu();
    try imu.init();
    var fast_cfg = cfg;
    fast_cfg.rate_mhz = 1_344_000;
    fast_cfg.batch_frames = 6;
    try expect_error(error.InvalidConfig, imu.configure(fast_cfg));
    fast_cfg.batch_frames = 7;
    const applied = try imu.configure(fast_cfg);
    try imu.configure_events(three_events);
    try equal(applied, dev.applied.?);
    try imu.start(.{ .stream = true });
    try equal(@as(u8, 0xe6), model.regs[0x22]);
    model.advance(model.period() * 7);
    var frames: [7]IMU.Frame = undefined;
    const begin = model.time;
    const serviced = try imu.service(&frames);
    try expect(!serviced.lost_since_last);
    try expect(model.time - begin <= 7 * 1_000_000_000 / 1_478_400 / 2);
}

test "LIS3DH batches admitted at each rate on a 400 kHz bus" {
    const Row = struct { rate: u32, first: u16, last: u16 };
    const rows = [_]Row{
        .{ .rate = 1_000, .first = 1, .last = 16 },   .{ .rate = 10_000, .first = 1, .last = 16 },
        .{ .rate = 25_000, .first = 1, .last = 16 },  .{ .rate = 50_000, .first = 1, .last = 16 },
        .{ .rate = 100_000, .first = 1, .last = 16 }, .{ .rate = 200_000, .first = 1, .last = 16 },
        .{ .rate = 400_000, .first = 2, .last = 16 }, .{ .rate = 1_344_000, .first = 7, .last = 13 },
    };
    for ([_]bool{ false, true }) |wired| {
        var model: Model = .{};
        var dev = model.driver(wired);
        const imu = dev.imu();
        try imu.init();
        for (rows) |row| for (1..17) |batch| {
            var request = cfg;
            request.rate_mhz = row.rate;
            request.batch_frames = @intCast(batch);
            const result = imu.configure(request);
            if (batch >= row.first and batch <= row.last)
                try expect((try result).service_deadline_us.? > 0)
            else
                try expect_error(error.InvalidConfig, result);
        };
    }
}

test "LIS3DH rate, range, bandwidth and scale encodings" {
    var model: Model = .{};
    var dev = model.driver(false);
    const imu = dev.imu();
    try imu.init();
    const caps = imu.capabilities();
    try equal(IMU.Temperature.relative, caps.temperature);
    try equal(0, caps.gyro_ranges_dps.len);
    try expect(caps.bandwidth_select);
    const ranges = [_]u16{ 2, 4, 8, 16 };
    const scales = [_]u32{ 62_500, 125_000, 250_000, 750_000 };
    const rates = [_]u32{ 1000, 10_000, 25_000, 50_000, 100_000, 200_000, 400_000, 1_344_000 };
    const odrs = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 9 };
    for (rates, odrs) |rate, odr| {
        for (ranges, scales, 0..) |range, scale, fs| {
            for ([_]?u32{ null, rate / 9, rate / 2 - 1, rate / 2 }) |bw| {
                const high_res = if (bw) |ceiling| ceiling < rate / 2 else false;
                const before = model.transfers;
                const a = try imu.configure(.{
                    .rate_mhz = rate - 1,
                    .accel_range_g = range,
                    .gyro_range_dps = null,
                    .batch_frames = 0,
                    .bandwidth_mhz = bw,
                });
                try equal(before, model.transfers);
                try equal(rate, a.rate_mhz);
                try equal(scale, a.accel_ng_per_lsb);
                try equal(null, a.gyro_range_dps);
                try equal(@as(?u32, if (high_res) rate / 9 else rate / 2), a.accel_bandwidth_mhz);
                try imu.start(.{ .stream = false });
                try equal(odr << 4 | 7, model.regs[0x20]);
                try equal(@as(u8, @intCast(0x80 + fs * 16 + (if (high_res) @as(usize, 8) else 0))), model.regs[0x23]);
                try imu.stop();
            }
        }
    }

    var bad = cfg;
    bad.gyro_range_dps = 250;
    try expect_error(error.InvalidConfig, imu.configure(bad));
    bad = cfg;
    bad.mag_rate_mhz = 1000;
    try expect_error(error.InvalidConfig, imu.configure(bad));
    bad = cfg;
    bad.accel_range_g = null;
    try expect_error(error.InvalidConfig, imu.configure(bad));
    bad = cfg;
    bad.bandwidth_mhz = cfg.rate_mhz / 9 - 1;
    try expect_error(error.InvalidConfig, imu.configure(bad));
    bad = cfg;
    bad.batch_frames = 17;
    try expect_error(error.InvalidConfig, imu.configure(bad));
    bad = cfg;
    bad.rate_mhz = 1_344_001;
    try expect_error(error.InvalidConfig, imu.configure(bad));
}

test "LIS3DH empty, 31 and full FIFO with a mid-pass overwrite and one retained gap" {
    for (overwrites) |overwrite| for ([_]usize{ 30, 31, 32, 35 }) |level| {
        var model: Model = .{ .read_limit = 6, .overwrite = overwrite };
        var dev = model.driver(false);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(cfg);
        try imu.start(.{ .stream = true });
        var frames: [4]IMU.Frame = undefined;
        const empty = try imu.service(&frames);
        try expect(empty.drained and empty.frames == 0);
        try expect(dev.sync.latest == null);

        model.advance(3 * model.period());
        const first = try imu.service(&frames);
        try equal(2, first.frames);
        const previous = frames[1];
        model.advance(level * model.period());
        try equal(@min(level, 32), model.len);
        const newest = @as(i32, model.serial) * 64;
        if (level == 30) {
            model.stall_at = model.transfers + 2;
            model.stall_us = 3 * model.period();
        }
        const overflow = try imu.service(&frames);
        try equal(0, overflow.frames);
        try expect(overflow.lost_since_last and overflow.lost_frames == null and overflow.more);
        try equal(0, model.len);

        const after = try imu.service(&frames);
        try expect(after.drained and !after.lost_since_last);
        model.advance(model.next_sample - model.time + 2 * model.period());
        const next = try imu.service(&frames);
        try expect(next.frames >= 2);
        try expect(!next.lost_since_last and frames[0].flags.gap_before and !frames[1].flags.gap_before);
        try expect(frames[0].timestamp_us >= previous.timestamp_us and frames[1].timestamp_us >= frames[0].timestamp_us);
        try expect(frames[0].accel[0] > @max(newest, previous.accel[0]));
        try equal(frames[0].accel[0] + 64, frames[1].accel[0]);
    };
}

test "LIS3DH loss before the first delivered frame leaves that frame without a gap" {
    for (overwrites) |overwrite| {
        var model: Model = .{ .overwrite = overwrite };
        var dev = model.driver(false);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(cfg);
        try imu.start(.{ .stream = true });
        var frames: [4]IMU.Frame = undefined;
        model.advance(34 * model.period());
        const overflow = try imu.service(&frames);
        try expect(overflow.frames == 0 and overflow.lost_since_last and overflow.lost_frames == null);
        model.advance(3 * model.period());
        const first = try imu.service(&frames);
        try expect(first.frames >= 2 and !first.lost_since_last);
        for (frames[0..first.frames]) |frame| try expect(!frame.flags.gap_before);

        model.advance(34 * model.period());
        try expect((try imu.service(&frames)).lost_since_last);
        model.advance(3 * model.period());
        try expect((try imu.service(&frames)).frames >= 2);
        try expect(frames[0].flags.gap_before and !frames[1].flags.gap_before);
    }
}

test "LIS3DH service deadline tolerates a stall in each pass" {
    for (overwrites) |overwrite| for ([_]bool{ false, true }) |wired| try deadline_with_stalls(overwrite, wired);
}

fn deadline_with_stalls(overwrite: Overwrite, wired: bool) !void {
    var model: Model = .{ .period_override = 676, .overwrite = overwrite };
    var dev = model.driver(wired);
    const imu = dev.imu();
    try imu.init();
    var top = cfg;
    top.rate_mhz = 1_344_000;
    top.batch_frames = 7;
    const a = try imu.configure(top);
    if (wired) try imu.configure_events(three_events);
    try imu.start(.{ .stream = true });
    var frames: [7]IMU.Frame = undefined;
    // Stall after each status snapshot.
    model.advance(3 * model.period());
    model.stall_us = 1730;
    model.stall_at = model.transfers + 2;
    const first = try imu.service(&frames);
    try expect(first.drained and !first.lost_since_last and first.frames >= 2);
    const previous = frames[first.frames - 1].accel;
    const wait = @as(u64, a.batch_frames) * 1_000_000_000 / 1_478_400 + a.service_deadline_us.?;
    model.advance(wait);
    model.stall_at = model.transfers + 2;
    const second = try imu.service(&frames);
    try expect(second.more and !second.lost_since_last and second.frames == 7);
    var expected = previous[0] + 64;
    for (frames[0..second.frames]) |frame| {
        try equal(expected, frame.accel[0]);
        expected += 64;
    }
    var n: usize = 0;
    while (n < 8) : (n += 1) {
        const again = try imu.service(&frames);
        try expect(!again.lost_since_last);
        for (frames[0..again.frames]) |frame| {
            try equal(expected, frame.accel[0]);
            expected += 64;
        }
        if (again.drained) break;
    } else return error.FIFONeverDrained;
}

test "LIS3DH activity handoff, streaming to polling and self-test" {
    var model: Model = .{};
    model.regs[0x3e] = 65;
    model.regs[0x3f] = 7;
    model.regs[0x24] = 0x40;
    model.regs[0x2e] = 0x80;
    var dev = model.driver(false);
    const imu = dev.imu();
    try imu.init();
    try equal(0, model.regs[0x3e]);
    try equal(0, model.regs[0x3f]);
    try equal(@as(u8, 0x10), model.regs[0x1e]);
    _ = try imu.configure(cfg);
    try imu.start(.{ .stream = true });
    model.advance(3 * model.period());
    var frames: [4]IMU.Frame = undefined;
    const streamed = try imu.service(&frames);
    try equal(2, streamed.frames);
    try expect(!frames[0].flags.gyro and frames[0].flags.accel);
    try equal([3]i32{ 0, 0, 0 }, frames[0].gyro);
    try expect_error(error.Busy, imu.read_frame());
    try expect_error(error.Busy, dev.self_test());
    try imu.stop();
    try equal(0, model.len);
    try expect(!model.fifo_enabled());

    try imu.start(.{ .stream = false });
    try expect_error(error.NotReady, imu.read_frame());
    model.advance(3 * model.period());
    _ = try imu.read_frame();
    try imu.stop();
    const result = try dev.self_test();
    try equal(17, result.accel[0].change);
    try equal(360, result.accel[1].change);
    try equal(16, result.accel[2].change);
    try expect(result.accel[0].passed and result.accel[1].passed and !result.accel[2].passed);
    try equal(0, model.regs[0x20]);
    try expect(!model.fifo_enabled());

    model.freeze_samples = true;
    try expect_error(error.Timeout, dev.self_test());
    try expect_error(error.Faulted, imu.start(.{ .stream = false }));
    imu.deinit();
    try equal(0, model.regs[0x20]);
}

test "LIS3DH polled sample sets at every rate on a 50 kHz bus" {
    for (overwrites) |overwrite| for (Model.rates[1..], 1..) |rate, i| {
        if (i == 8) continue;
        var model: Model = .{ .scl = 50_000, .read_limit = 6, .overwrite = overwrite };
        var dev = model.driver(false);
        const imu = dev.imu();
        try imu.init();
        var polled = cfg;
        polled.rate_mhz = rate;
        polled.batch_frames = 0;
        _ = try imu.configure(polled);
        try imu.start(.{ .stream = false });
        for ([_]u64{ 0, 0, 1, 2, 20, 20, 36, 2, 100, 2, 0 }) |periods| {
            model.advance(periods * model.period());
            const frame = imu.read_frame() catch |err| switch (err) {
                error.NotReady => {
                    try expect(periods <= 1);
                    continue;
                },
                else => return err,
            };
            try equal(@as(i32, model.last_pop[0]), frame.accel[0]);
            try equal(-frame.accel[0], frame.accel[1]);
            try equal(@divExact(frame.accel[0], 2), frame.accel[2]);
            try expect(frame.timestamp_us <= model.time);
            try expect(frame.flags.accel and !frame.flags.gyro and !frame.flags.gap_before);
        }
    };
}

test "LIS3DH 6D position at every angle and range with offset" {
    for ([_]u16{ 2, 4, 8, 16 }) |range| {
        for (50..71) |angle| {
            var model: Model = .{};
            var dev = model.driver(true);
            const imu = dev.imu();
            try imu.init();
            var request = cfg;
            request.accel_range_g = range;
            _ = try imu.configure(request);
            var orient = orientation;
            orient.orientation_threshold_deg = @intCast(angle);
            try imu.configure_events(orient);
            try imu.start(.{ .stream = false });
            model.advance(face_samples * model.period());
            _ = try imu.service(&.{});
            const first = imu.next_event() orelse return error.MissingOrientation;
            try equal(IMU.Face.z_up, first.orientation.face);

            model.motion = .{ 0, 0, 0 };
            model.advance(model.period());
            model.motion = .{ 960, 960, 0 };
            model.advance(face_samples * model.period());
            _ = try imu.service(&.{});
            try equal(null, imu.next_event());
            // The same face again is no change.
            model.motion = .{ 0, 0, 960 };
            model.advance(face_samples * model.period());
            _ = try imu.service(&.{});
            try equal(null, imu.next_event());
            model.motion = .{ 0, -960, 0 };
            model.advance(face_samples * model.period());
            _ = try imu.service(&.{});
            const next = imu.next_event() orelse return error.MissingOrientation;
            try equal(IMU.Face.y_down, next.orientation.face);
        }
    }
}

test "LIS3DH reports an acknowledged event before a later failure of the same service" {
    for ([_]bool{ false, true }) |stream| {
        // CTRL_REG1 and INT2_SRC are read before INT1_SRC, or the FIFO level, FIFO_SRC, INT2_SRC
        // and FIFO_SRC again.
        const first: usize = if (stream) 6 else 4;
        for (first..first + 2) |transfer| {
            errdefer std.debug.print("stream {}, transfer {d}\n", .{ stream, transfer });
            var model: Model = .{};
            var dev = model.driver(true);
            const imu = dev.imu();
            try imu.init();
            _ = try imu.configure(cfg);
            try imu.configure_events(three_events);
            try imu.start(.{ .stream = stream });
            model.regs[0x31] = 0x41;
            model.fail_at = model.transfers + transfer;
            var frames: [4]IMU.Frame = undefined;
            const report = try imu.service(&frames);
            try expect(report.more and !report.drained);
            try equal(0, report.frames);
            const event = imu.next_event() orelse return error.MissingOrientation;
            try equal(IMU.Face.x_down, event.orientation.face);
            try expect_error(error.BusError, imu.service(&frames));
        }
    }
}

test "LIS3DH a tap is one event however often it is read in its sample" {
    var model: Model = .{};
    var dev = model.driver(true);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(cfg);
    try imu.configure_events(.{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 320, .tap_shock_ms = 5 });
    try imu.start(.{ .stream = false });
    for ([_]u8{ 0x51, 0x5a }, [_]IMU.Axis{ .x, .y }) |bits, axis| {
        model.advance(3 * model.period());
        model.tap(bits);
        for (0..4) |i| {
            const serviced = try imu.service(&.{});
            try equal(0, serviced.dropped_events);
            try expect(serviced.more); // INT1 is high until the sample ends.
            if (i == 0) try equal(axis, imu.next_event().?.tap.axis) else try equal(null, imu.next_event());
        }
        model.advance(model.period());
        // The source kept its last bits. A caller that asks for `more` clears it.
        _ = try imu.service(&.{});
        try equal(null, imu.next_event());
        try equal(Pin.State.low, try model.pin().read());
    }
}

test "LIS3DH a tap or a fall is found beside the wake-ups it causes" {
    for ([_]bool{ false, true }) |fall| {
        var model: Model = .{};
        var dev = model.driver(true);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(cfg);
        try imu.configure_events(.{
            .enabled = .{ .wake_up = true, .single_tap = !fall, .free_fall = fall },
            .wake_up_threshold_mg = 120,
            .wake_up_ms = 0,
            .tap_threshold_mg = 320,
            .tap_shock_ms = 20,
            .free_fall_threshold_mg = 350,
            .free_fall_ms = 60,
        });
        try imu.start(.{ .stream = true });
        var frames: [4]IMU.Frame = undefined;
        var found: usize = 0;
        var wake_ups: usize = 0;
        for (0..40) |period| {
            model.motion = if (fall and period >= 10 and period < 25) @splat(0) else .{ 0, 0, 960 };
            if (!fall and period == 10) model.shock = &.{ 900, 900 };
            model.advance(model.period());
            for (0..4) |_| {
                if (try model.pin().read() == .low) break;
                _ = try imu.service(&frames);
                while (imu.next_event()) |event| switch (event) {
                    .wake_up => wake_ups += 1,
                    .tap => found += @intFromBool(!fall),
                    .free_fall => found += @intFromBool(fall),
                    else => return error.UnexpectedEvent,
                };
            }
        }
        try expect(wake_ups != 0);
        try expect(found != 0);
    }
}

test "LIS3DH a tap read after its sample does not hide the next one" {
    var model: Model = .{};
    var dev = model.driver(true);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(cfg);
    try imu.configure_events(.{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 320, .tap_shock_ms = 5 });
    try imu.start(.{ .stream = false });
    for ([_]u8{ 0x51, 0x5a }, [_]IMU.Axis{ .x, .y }) |bits, axis| {
        model.tap(bits);
        model.advance(2 * model.period());
        _ = try imu.service(&.{});
        try equal(axis, imu.next_event().?.tap.axis);
    }
}

test "LIS3DH a FIFO source on INT1 does not lose a tap, however late the service" {
    for ([_]u16{ 1, 2, 4 }) |batch| for (0..1000) |i| {
        const late: u64 = i * 10; // Through a whole sample period.
        errdefer std.debug.print("batch {d}, late {d} us\n", .{ batch, late });
        var model: Model = .{};
        var dev = model.driver(true);
        const imu = dev.imu();
        try imu.init();
        var streamed = cfg;
        streamed.batch_frames = batch;
        _ = try imu.configure(streamed);
        try imu.configure_events(.{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 320, .tap_shock_ms = 5 });
        try imu.start(.{ .stream = true });
        // Data ready can be set before the FIFO holds a frame.
        model.shock = &.{ 0, 900 };
        var frames: [4]IMU.Frame = undefined;
        var taps: usize = 0;
        for (0..40) |period| {
            if (period == 20) model.shock = &.{ 0, 0, 0, 0, 900 };
            model.advance(model.next_sample - model.time);
            if (try model.pin().read() == .low) continue;
            model.advance(late);
            for (0..4) |_| {
                const serviced = try imu.service(&frames);
                try expect(!serviced.lost_since_last);
                while (imu.next_event()) |event| {
                    try equal(IMU.Axis.x, event.tap.axis);
                    taps += 1;
                }
                if (!serviced.more) break;
            }
        }
        try equal(2, taps);
    };
}

/// A caller that uses events only: it calls `service` after an interrupt and while the last
/// call returned `more`, never because time has passed.
const EventCaller = struct {
    model: *Model,
    imu: IMU,
    more: bool = false,
    events: [16]IMU.MotionEvent = undefined,
    count: usize = 0,
    dropped: usize = 0,

    fn run(self: *EventCaller, samples: usize) !void {
        for (0..samples * 4) |_| {
            self.model.advance(self.model.period() / 4);
            if (!self.imu.pending() and !self.more) continue;
            const serviced = try self.imu.service(&.{});
            self.more = serviced.more;
            self.dropped += serviced.dropped_events;
            while (self.imu.next_event()) |event| : (self.count += 1) self.events[self.count] = event;
            // Without `more`, only a new edge can bring the caller back.
            if (!self.more and !self.imu.pending()) try expect(!self.model.int1_high());
        }
    }

    /// One tap: `ring` more crossings of the threshold follow the first, `gap` samples apart.
    fn tap(self: *EventCaller, ring: usize, gap: usize) !void {
        for (0..ring + 1) |_| {
            self.model.shock = &.{900};
            try self.run(gap);
        }
    }

    fn expect_taps(self: *EventCaller, taps: usize, double: bool) !void {
        errdefer std.debug.print("{d} events, {d} dropped\n", .{ self.count, self.dropped });
        try equal(taps, self.count);
        try equal(0, self.dropped);
        for (self.events[0..taps]) |event| {
            try equal(IMU.Axis.x, event.tap.axis);
            try equal(double, event.tap.double);
        }
        self.count = 0;
    }
};

fn start_events(model: *Model, dev: *Stream(16), events: IMU.EventConfig) !EventCaller {
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 400_000, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 0 });
    try imu.configure_events(events);
    try imu.start(.{ .stream = false });
    model.isr = imu;
    return .{ .model = model, .imu = imu };
}

const single_taps: IMU.EventConfig = .{
    .enabled = .{ .single_tap = true },
    .tap_threshold_mg = 600,
    .tap_shock_ms = 20,
    .tap_quiet_ms = 100,
};

test "LIS3DH a tap that rings is one event for the quiet time" {
    var model: Model = .{};
    var dev = model.driver(true);
    var caller = try start_events(&model, &dev, single_taps);
    for (0..2) |_| {
        try caller.tap(7, 4); // 80 ms: every crossing is a tap to the chip.
        try caller.expect_taps(1, false);
        try caller.run(10);
        try caller.expect_taps(0, false);
    }
    // 90 ms after a tap, then 110 ms.
    try caller.tap(0, 36);
    try caller.tap(0, 8);
    try caller.expect_taps(1, false);
    try caller.tap(0, 44);
    try caller.tap(0, 40);
    try caller.expect_taps(2, false);
}

test "LIS3DH without a quiet time every tap of the chip is an event" {
    var model: Model = .{};
    var dev = model.driver(true);
    var events = single_taps;
    events.tap_quiet_ms = 0;
    var caller = try start_events(&model, &dev, events);
    try caller.tap(7, 4);
    try caller.expect_taps(8, false);
}

test "LIS3DH the quiet time runs from a late read" {
    var model: Model = .{};
    var dev = model.driver(true);
    var caller = try start_events(&model, &dev, single_taps);
    model.shock = &.{900};
    model.advance(24 * model.period()); // Read after 60 ms.
    try caller.run(28);
    try caller.expect_taps(1, false);
    try caller.tap(0, 16); // 70 ms after the read, 130 ms after the tap.
    try caller.expect_taps(0, false);
    try caller.tap(0, 4); // 110 ms after the read.
    try caller.expect_taps(1, false);
}

test "LIS3DH a new session has no quiet time" {
    var model: Model = .{};
    var dev = model.driver(true);
    var caller = try start_events(&model, &dev, single_taps);
    try caller.tap(0, 4);
    try caller.expect_taps(1, false);
    try caller.imu.stop();
    try caller.imu.start(.{ .stream = false });
    try caller.tap(0, 4);
    try caller.expect_taps(1, false);
}

test "LIS3DH stop does not report the ringing of a tap" {
    var model: Model = .{};
    var dev = model.driver(true);
    var caller = try start_events(&model, &dev, single_taps);
    try caller.tap(0, 4);
    try caller.expect_taps(1, false);
    model.shock = &.{900};
    model.advance(3 * model.period());
    try expect(model.int1_high());
    try caller.imu.stop();
    try equal(null, caller.imu.next_event());
    try equal(0, (try caller.imu.service(&.{})).dropped_events);
}

test "LIS3DH double taps in a row reach a caller that follows more" {
    var model: Model = .{};
    var dev = model.driver(true);
    var caller = try start_events(&model, &dev, .{
        .enabled = .{ .double_tap = true },
        .tap_threshold_mg = 600,
        .tap_shock_ms = 20,
        .tap_quiet_ms = 60,
        .double_tap_gap_ms = 300,
    });
    // The first tap of a pair can come within the quiet time of the pair before it.
    for (0..3) |_| {
        try caller.tap(0, 40);
        try caller.expect_taps(0, false);
        try caller.tap(0, 8);
        try caller.expect_taps(1, true);
    }

    // One interrupt only: what follows is up to `more`.
    try caller.run(200);
    try caller.tap(0, 40);
    model.shock = &.{900};
    model.advance(2 * model.period());
    try expect(caller.imu.pending());
    model.isr = null;
    try caller.run(100);
    try caller.expect_taps(1, true);
}

test "LIS3DH a tap beside the face at rest is no turn" {
    var model: Model = .{};
    var dev = model.driver(true);
    var caller = try start_events(&model, &dev, orientation);
    // The board starts on its face, and a spike cannot be the first one either.
    model.motion = .{ -960, 0, 0 };
    try caller.run(3);
    model.motion = .{ 0, 0, 960 };
    try caller.run(40);
    try equal(1, caller.count);
    try equal(IMU.Face.z_up, caller.events[0].orientation.face);
    for ([_]usize{ 1, 3, 12 }) |samples| { // Up to 30 ms.
        for ([_][3]i16{ .{ 960, 0, 0 }, .{ 0, 0, -960 } }) |spike| {
            model.motion = spike;
            try caller.run(samples);
            model.motion = .{ 0, 0, 960 };
            try caller.run(40);
            try equal(1, caller.count);
        }
    }
    model.motion = .{ 0, 960, 0 };
    try caller.run(40);
    try equal(2, caller.count);
    try equal(IMU.Face.y_up, caller.events[1].orientation.face);
}

test "LIS3DH a face that has held needs one interrupt" {
    var model: Model = .{};
    var dev = model.driver(true);
    var caller = try start_events(&model, &dev, orientation);
    while (!caller.imu.pending()) model.advance(model.period());
    model.isr = null;
    try caller.run(40);
    try equal(1, caller.count);
    try equal(IMU.Face.z_up, caller.events[0].orientation.face);
    try expect(!caller.more);
}

test "LIS3DH a face is found beside wake-ups that go on" {
    var model: Model = .{};
    var dev = model.driver(true);
    var caller = try start_events(&model, &dev, .{
        .enabled = .{ .wake_up = true, .orientation = true },
        .wake_up_threshold_mg = 120,
        .orientation_threshold_deg = 60,
    });
    model.motion = .{ 960, 0, 0 };
    var wake_ups: usize = 0;
    var faces: usize = 0;
    for (0..40) |_| {
        caller.count = 0;
        try caller.run(1);
        for (caller.events[0..caller.count]) |event| switch (event) {
            .wake_up => wake_ups += 1,
            .orientation => |turn| {
                try equal(IMU.Face.x_up, turn.face);
                faces += 1;
            },
            else => return error.UnexpectedEvent,
        };
    }
    try expect(wake_ups > 1);
    try equal(1, faces);
}

test "LIS3DH a face holds for at least 50 ms and one sample at every rate" {
    var model: Model = .{};
    var dev = model.driver(true);
    const imu = dev.imu();
    try imu.init();
    try imu.configure_events(orientation);
    const rates = [_]u32{ 1_000, 10_000, 25_000, 50_000, 100_000, 200_000, 400_000, 1_344_000 };
    for (rates, [_]u8{ 1, 1, 2, 3, 6, 11, 22, 74 }) |rate, samples| {
        _ = try imu.configure(.{ .rate_mhz = rate, .accel_range_g = 2, .gyro_range_dps = null, .batch_frames = 0 });
        try imu.start(.{ .stream = false });
        try equal(samples, model.regs[0x33]);
        try expect(@as(u64, samples) * 1_000_000 >= 50 * @as(u64, rate) * 11 / 10);
        try imu.stop();
    }
}

test "LIS3DH free fall longer than a batch is found while streaming" {
    var model: Model = .{};
    var dev = model.driver(true);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(cfg);
    try imu.configure_events(.{ .enabled = .{ .free_fall = true }, .free_fall_threshold_mg = 350, .free_fall_ms = 90 });
    try imu.start(.{ .stream = true });
    var frames: [4]IMU.Frame = undefined;
    var falls: usize = 0;
    for (0..40) |period| {
        // 150 ms, once.
        model.motion = if (period >= 10 and period < 25) @splat(0) else .{ 0, 0, 960 };
        model.advance(model.period());
        if (try model.pin().read() == .low) continue;
        for (0..4) |_| {
            const serviced = try imu.service(&frames);
            while (imu.next_event()) |event| {
                try equal(IMU.MotionEvent.free_fall, event);
                falls += 1;
            }
            if (!serviced.more) break;
        }
    }
    try equal(1, falls);
}

test "LIS3DH event sources latch during start, service and stop" {
    var model: Model = .{ .latch_on_arm = true };
    var dev = model.driver(true);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(cfg);
    try imu.configure_events(three_events);
    try imu.start(.{ .stream = true });
    try expect(model.filtered);
    imu.interrupt();
    try expect(imu.pending());
    const t = model.transfers;
    model.latch_at = t + 7; // A wake-up, while the last source is read.
    model.latch_register = 0x35;
    model.latch_bits = 0x62;
    var frames: [4]IMU.Frame = undefined;
    const service = try imu.service(&frames);
    try expect(service.more and !imu.pending());
    const first = imu.next_event() orelse return error.MissingTap;
    try equal(IMU.Axis.x, first.tap.axis);
    try equal(null, imu.next_event());
    _ = try imu.service(&frames);
    const second = imu.next_event() orelse return error.MissingWake;
    try equal([3]bool{ true, false, true }, second.wake_up.axes.?);

    model.latch_at = model.transfers + 4; // As power-down is written, after the first source reads.
    try imu.stop();
    const event = imu.next_event() orelse return error.MissingWake;
    try equal([3]bool{ true, false, true }, event.wake_up.axes.?);
}

test "LIS3DH start drops sources latched after the last read of stop and keeps the first face" {
    for ([_]bool{ false, true }) |stream| {
        var model: Model = .{};
        var dev = model.driver(true);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(cfg);
        try imu.configure_events(three_events);
        try imu.start(.{ .stream = stream });
        try imu.stop();
        model.regs[0x39] = 0x51; // Tap,
        model.regs[0x35] = 0x42; // wake-up,
        model.regs[0x31] = 0x41; // and x_down, left by a power-down that took its time.
        try imu.start(.{ .stream = stream });
        model.advance(face_samples * model.period());
        var frames: [4]IMU.Frame = undefined;
        while ((try imu.service(&frames)).more) {}
        const event = imu.next_event() orelse return error.MissingOrientation;
        try equal(IMU.Face.z_up, event.orientation.face);
        try equal(null, imu.next_event());
    }
}

test "LIS3DH without INT1 offers no events" {
    var model: Model = .{};
    var dev = model.driver(false);
    const imu = dev.imu();
    try equal(IMU.EventSet{}, imu.capabilities().events);
    try imu.init();
    try expect_error(error.InvalidConfig, imu.configure_events(.{ .enabled = .{ .single_tap = true } }));
    try imu.configure_events(.{});
}

test "LIS3DH staged events, rounded fields, and source decoding" {
    var model: Model = .{};
    var dev = model.driver(true);
    const imu = dev.imu();
    try imu.init();
    try expect_error(error.InvalidConfig, imu.configure_events(.{ .enabled = .{ .tilt = true } }));
    try expect_error(error.InvalidConfig, imu.configure_events(.{ .enabled = .{ .single_tap = true, .double_tap = true } }));
    try expect_error(error.InvalidConfig, imu.configure_events(.{ .enabled = .{ .free_fall = true, .wake_up = true, .orientation = true } }));
    try expect_error(error.InvalidConfig, imu.configure_events(.{ .enabled = .{ .orientation = true }, .orientation_threshold_deg = 71 }));
    try expect_error(error.InvalidConfig, imu.configure_events(.{ .enabled = .{ .orientation = true }, .orientation_threshold_deg = 49 }));
    try imu.configure_events(.{ .enabled = .{ .single_tap = true }, .tap_threshold_mg = 3000 });
    try expect_error(error.InvalidConfig, imu.configure(cfg));
    _ = try imu.configure(cfg); // The failed staged request was removed.
    try imu.configure_events(.{
        .enabled = .{ .double_tap = true, .free_fall = true },
        .tap_threshold_mg = 320,
        .tap_shock_ms = 21,
        .tap_quiet_ms = 13,
        .double_tap_gap_ms = 87,
        .free_fall_ms = 30,
        .free_fall_threshold_mg = 350,
        .wake_up_ms = 65_535,
    });
    try imu.start(.{ .stream = false });
    try equal(@as(u8, 0x95), model.regs[0x30]);
    try equal(@as(u8, 22), model.regs[0x32]);
    try equal(@as(u8, 4), model.regs[0x33]);
    try equal(@as(u8, 0x2a), model.regs[0x38]);
    try equal([4]u8{ 0x95, 3, 2, 10 }, model.regs[0x3a..0x3e].*);
    model.regs[0x39] = 0x6c;
    model.regs[0x31] = 0x55;
    _ = try imu.service(&.{});
    model.advance(2 * model.period()); // Past the quiet time.
    model.regs[0x39] = 0x61;
    const report = try imu.service(&.{});
    try equal(1, report.dropped_events);
    const tap = (imu.next_event() orelse return error.MissingTap).tap;
    try equal(IMU.Axis.z, tap.axis);
    try expect(tap.double and tap.negative);
    try equal(IMU.MotionEvent.free_fall, imu.next_event().?);
    try equal(null, imu.next_event());
}

const Operation = enum {
    init,
    start,
    stream,
    recover,
    poll,
    poll_full,
    temperature,
    stop,

    fn prepare(op: Operation, model: *Model) !Stream(16) {
        var dev = model.driver(true);
        const imu = dev.imu();
        if (op == .init) return dev;
        try imu.init();
        _ = try imu.configure(cfg);
        try imu.configure_events(three_events);
        if (op == .start) return dev;
        try imu.start(.{ .stream = op == .stream or op == .recover });
        model.advance((if (op == .recover or op == .poll_full) @as(u64, 34) else 4) * model.period());
        model.regs[0x0c] = 0;
        model.regs[0x0d] = 0xfa;
        if (op == .stream or op == .stop) model.regs[0x31] = 0x41; // A face, x_down.
        return dev;
    }

    fn run(op: Operation, imu: IMU) IMU.Error!void {
        var frames: [4]IMU.Frame = undefined;
        switch (op) {
            .init => try imu.init(),
            .start => try imu.start(.{ .stream = true }),
            .stream, .recover => {
                // What fails or restarts after the frames were read shows in the next pass.
                _ = try imu.service(&frames);
                _ = try imu.service(&frames);
            },
            .poll, .poll_full => _ = try imu.read_frame(),
            .temperature => _ = try imu.read_temperature(),
            .stop => try imu.stop(),
        }
    }

    fn transfers(op: Operation) !usize {
        var model: Model = .{ .read_limit = 6 };
        var dev = try op.prepare(&model);
        const start = model.transfers;
        // Only count the first pass. Recovery's success report asks for
        // another call, while a fault defers its error to that call.
        if (op == .recover or op == .stream) {
            var frames: [4]IMU.Frame = undefined;
            _ = try dev.imu().service(&frames);
        } else try op.run(dev.imu());
        return model.transfers - start;
    }
};

test "LIS3DH reset before each start, FIFO pass, recovery, poll and temperature transfer" {
    for ([_]Operation{ .start, .stream, .recover, .poll, .poll_full, .temperature }) |op| {
        const transfers = try op.transfers();
        for (1..transfers + 1) |at| {
            var model: Model = .{ .read_limit = 6 };
            var dev = try op.prepare(&model);
            model.reset_at = model.transfers + at;
            try expect_error(error.Faulted, op.run(dev.imu()));
            try expect_error(error.Faulted, dev.imu().configure(cfg));
        }
    }
}

test "LIS3DH bus failure at each init, start, streaming, recovery, poll and stop transfer" {
    for ([_]Operation{ .init, .start, .stream, .recover, .poll, .poll_full, .stop }) |op| {
        const transfers = try op.transfers();
        for (1..transfers + 1) |at| {
            var model: Model = .{ .read_limit = 6 };
            var dev = try op.prepare(&model);
            model.fail_at = model.transfers + at;
            const imu = dev.imu();
            try expect_error(error.BusError, op.run(imu));
            try expect_error(error.Faulted, imu.configure(cfg));
            if (op == .stop) {
                if (at <= 2) { // The wake-up source is read before the face.
                    try equal(@as(u8, 0x41), model.regs[0x31]);
                    try equal(@as(u8, 0x57), model.regs[0x20]);
                } else {
                    const first = imu.next_event() orelse return error.MissingOrientation;
                    try equal(IMU.Face.x_down, first.orientation.face);
                }
                var frames: [4]IMU.Frame = undefined;
                try expect_error(error.Faulted, imu.service(&frames));
            }
        }
    }
}

test "LIS3DH startup-only loss exclusion and fault after an eligible burst" {
    for ([_]u64{ 1, 2 }) |periods| {
        var model: Model = .{ .read_limit = 6 };
        var dev = model.driver(false);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(cfg);
        try imu.start(.{ .stream = true });
        model.advance(periods * model.period());
        model.fail_at = model.transfers + 2 + periods; // Post-burst proof of configuration.
        var frames: [4]IMU.Frame = undefined;
        const report = try imu.service(&frames);
        try expect(report.more and !report.drained);
        try equal(periods == 2, report.lost_since_last);
        try equal(@as(?u32, if (periods == 2) null else 0), report.lost_frames);
        try equal(0, report.frames);
        const bus_at = model.transfers;
        try expect_error(error.BusError, imu.service(&frames));
        try equal(bus_at, model.transfers);
        try expect_error(error.Faulted, imu.service(&frames));
    }
}

const FallibleCall = enum { init, configure, configure_events, start, stop, service, read_frame, read_temperature, self_test };

test "LIS3DH the next fallible call receives a latched error once" {
    for (std.enums.values(FallibleCall)) |call| {
        var model: Model = .{};
        var dev = model.driver(false);
        const imu = dev.imu();
        try imu.init();
        _ = try imu.configure(cfg);
        try imu.start(.{ .stream = true });
        model.advance(3 * model.period());
        model.fail_at = model.transfers + 3; // After the burst.
        var frames: [4]IMU.Frame = undefined;
        try expect((try imu.service(&frames)).lost_since_last);
        const transfers = model.transfers;
        try expect_error(error.BusError, switch (call) {
            .init => imu.init(),
            .configure => if (imu.configure(cfg)) |_| {} else |err| err,
            .configure_events => imu.configure_events(.{}),
            .start => imu.start(.{ .stream = true }),
            .stop => imu.stop(),
            .service => if (imu.service(&frames)) |_| {} else |err| err,
            .read_frame => if (imu.read_frame()) |_| {} else |err| err,
            .read_temperature => if (imu.read_temperature()) |_| {} else |err| err,
            .self_test => if (dev.self_test()) |_| {} else |err| err,
        });
        try equal(transfers, model.transfers);

        // Delivered, so recovery and the next stream are clean.
        try imu.init();
        _ = try imu.configure(cfg);
        try imu.start(.{ .stream = true });
        model.advance(3 * model.period());
        const healthy = try imu.service(&frames);
        try expect(healthy.frames >= 2 and !healthy.lost_since_last);
    }
}

test "LIS3DH short output slice latches nothing" {
    var model: Model = .{};
    var dev = model.driver(true);
    const imu = dev.imu();
    try imu.init();
    _ = try imu.configure(cfg);
    try imu.configure_events(three_events);
    try imu.start(.{ .stream = true });
    dev.dropped_events = 1; // Retained by an earlier call.
    try expect_error(error.InvalidConfig, imu.service(&.{}));
    try imu.stop();
    try equal(0, model.regs[0x20]);
    try equal(1, (try imu.service(&.{})).dropped_events);
}

test "LIS3DH relative temperature waits two slow periods and preserves signed differences" {
    var model: Model = .{};
    var dev = model.driver(false);
    const imu = dev.imu();
    try expect_error(error.NotInitialized, imu.read_temperature());
    try imu.init();
    try expect_error(error.Busy, imu.read_temperature());
    _ = try imu.configure(cfg);
    for ([_]bool{ false, true }) |stream| {
        try imu.start(.{ .stream = stream });
        try expect_error(error.NotReady, imu.read_temperature());
        model.advance(3 * model.period());
        model.regs[0x0c] = 0;
        model.regs[0x0d] = 0xfa;
        try equal(@as(i32, 19_000), try imu.read_temperature());
        model.regs[0x0d] = 0x02;
        try equal(@as(i32, 27_000), try imu.read_temperature());
        model.regs[0x0c] = 0x80;
        model.regs[0x0d] = 0xff;
        try equal(@as(i32, 24_500), try imu.read_temperature());
        try imu.stop();
    }
}

test "LIS3DH watermark routing and bounded clock-pair retries" {
    for ([_]u16{ 1, 16 }) |batch| {
        var model: Model = .{};
        var dev = model.driver(true);
        const imu = dev.imu();
        try imu.init();
        var rate = cfg;
        rate.rate_mhz = 10_000;
        rate.batch_frames = batch;
        _ = try imu.configure(rate);
        try imu.start(.{ .stream = true });
        try equal(@as(u8, if (batch == 1) 0x12 else 0x06), model.regs[0x22]);
        try equal(batch - 1, model.regs[0x2e] & 31);
        model.advance(batch * model.period());
        try equal(Pin.State.high, try model.pin().read());
        model.stall_at = model.transfers + 1;
        model.stall_us = 1731;
        var frames: [16]IMU.Frame = undefined;
        const service = try imu.service(&frames);
        try equal(batch - 1, service.frames);
        try equal(1, dev.sync.rejected_pairs);
        try expect(!service.more and service.drained);
    }
}
