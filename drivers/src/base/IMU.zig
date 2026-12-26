//! Foreground inertial sampling and FIFO service. Only pending and interrupt are ISR-safe.
const IMU = @This();
const Mount = @import("../imu/mount.zig").Mount;

ptr: *anyopaque,
vtable: *const VTable,

pub const Capabilities = struct {
    accel_ranges_g: []const u16, // e.g. 2, 4, 8, 16
    gyro_ranges_dps: []const u16, // empty = no gyroscope
    rates_mhz: []const u32, // output data rates in millihertz (12.5 Hz = 12_500)
    fifo_frames: u16, // frames the FIFO holds in the stream layout; 0 = none
    max_batch_frames: u16, // largest batch `configure` accepts: half the FIFO,
    // or less if the driver's decode buffer is smaller
    chip_timestamp: bool, // true: chip timestamps; false: time from the frame count
    interrupt: bool, // wired pin notifies at least once per batch and for enabled events
    events: EventSet, // embedded motion functions offered
    bandwidth_select: bool = false,
    temperature: Temperature = .absolute,
    mag: ?MagCapabilities = null,
};

/// Relative readings preserve temperature differences, with an unspecified offset.
pub const Temperature = enum { none, relative, absolute };

pub const MagCapabilities = struct {
    rates_mhz: []const u32,
    ngauss_per_lsb: u32,
    to_chip: Mount,
    streamed: bool,
};

pub const EventSet = packed struct(u8) {
    single_tap: bool = false,
    double_tap: bool = false,
    free_fall: bool = false,
    wake_up: bool = false,
    orientation: bool = false,
    tilt: bool = false,
    step: bool = false,
    significant_motion: bool = false,
};

pub const Config = struct {
    rate_mhz: u32, // the driver picks the lowest supported rate >= this
    accel_range_g: ?u16, // null = accelerometer off
    gyro_range_dps: ?u16, // null = gyroscope off
    batch_frames: u16, // watermark: 1 ..= max_batch_frames; 0 = no streaming
    bandwidth_mhz: ?u32 = null, // requested filter ceiling; null = chip's rule for the rate
    mag_rate_mhz: ?u32 = null, // null = magnetometer off
};

pub const Applied = struct { // what the chip is actually doing
    rate_mhz: u32,
    accel_range_g: ?u16,
    gyro_range_dps: ?u16,
    batch_frames: u16,
    accel_ng_per_lsb: u32, // nano-g per count
    gyro_ndps_per_lsb: u32, // nano-degrees per second per count
    service_deadline_us: ?u32, // streaming: latest service after batch_frames arrive
    accel_bandwidth_mhz: ?u32 = null,
    gyro_bandwidth_mhz: ?u32 = null,
    mag_rate_mhz: ?u32 = null,
    mag_ngauss_per_lsb: u32 = 0,
};

pub const EventConfig = struct { // physical units; the driver encodes per range and rate
    enabled: EventSet = .{},
    tap_threshold_mg: u16 = 0,
    tap_quiet_ms: u16 = 0,
    tap_shock_ms: u16 = 0,
    /// Length of the second-tap window, which starts after tap_quiet_ms
    /// (LSM6DS3TR-C: AN5130 §5.5.3; LIS3DH: AN3308 §8.3.6).
    double_tap_gap_ms: u16 = 0,
    free_fall_threshold_mg: u16 = 0,
    free_fall_ms: u16 = 0,
    wake_up_threshold_mg: u16 = 0,
    wake_up_ms: u16 = 0,
    orientation_threshold_deg: u8 = 0, // 50, 60, 70 or 80 on the LSM6DS3TR-C
};

pub const Axis = enum { x, y, z };
pub const Face = enum { x_up, x_down, y_up, y_down, z_up, z_down }; // chip axes

pub const MotionEvent = union(enum) {
    tap: struct { axis: Axis, negative: bool, double: bool },
    free_fall,
    wake_up: struct { axes: ?[3]bool },
    orientation: struct { face: Face },
    tilt,
    step,
    significant_motion,
};

pub const Frame = struct {
    timestamp_us: u64, // host monotonic clock (ClockDevice): at sampling when
    // streamed, at the read for `read_frame`
    accel: [3]i32, // raw counts, chip axes
    gyro: [3]i32,
    mag: [3]i32 = @splat(0), // latest held sample in magnetometer axes
    flags: packed struct(u8) {
        accel: bool,
        gyro: bool,
        gap_before: bool,
        mag: bool = false, // holds a sample taken since start
        mag_new: bool = false, // first frame carrying this sample
        mag_overflow: bool = false, // sample saturated; counts are not a field measurement
        mag_gap: bool = false, // skipped or lost magnetometer sample before this one
        _: u1 = 0,
    },
};

// The phase-3 consumer buffer budget assumes this layout on host and Cortex-M4.
comptime {
    const arch = @import("builtin").target.cpu.arch;
    if ((arch == .x86_64 or arch == .thumb) and @sizeOf(Frame) != 48)
        @compileError("IMU Frame exceeds its documented 48-byte buffer budget");
}

pub const Serviced = struct {
    frames: usize, // frames returned even when a later operation defers an error
    // A zero-frame result can still carry loss or event accounting.
    lost_frames: ?u32, // exact loss count only if every loss in the call is resolved
    // null when any loss is unresolved, including after the last returned frame
    dropped_events: u16, // repeats of a queued event that found its slot full
    more: bool, // service again before waiting, including for a deferred error
    drained: bool, // every whole frame the last FIFO level read showed was returned,
    // and none waits for an anchor, output space or following frames for validation
    lost_since_last: bool, // this call reports a loss of stream data
    // Settling samples are excluded. A later frame may carry `gap_before`.
};

pub const Error = error{ // bus-independent; drivers map their bus errors
    NotInitialized,
    NotConfigured,
    Busy,
    Faulted,
    InvalidConfig,
    NotFound,
    NotReady,
    BusError, // a transfer failed (NACK, arbitration, bus stuck), or
    // the bus adapter refused it (its `Unsupported`)
    Timeout, // a transfer did not finish in the adapter's timeout, or
    // the chip gave no data within the driver's bound for a wait
};

pub const Start = struct { stream: bool };

pub const VTable = struct {
    capabilities_fn: *const fn (*anyopaque) Capabilities,
    init_fn: *const fn (*anyopaque) Error!void,
    deinit_fn: *const fn (*anyopaque) void,
    configure_fn: *const fn (*anyopaque, Config) Error!Applied,
    configure_events_fn: *const fn (*anyopaque, EventConfig) Error!void,
    start_fn: *const fn (*anyopaque, Start) Error!void,
    stop_fn: *const fn (*anyopaque) Error!void,
    pending_fn: *const fn (*anyopaque) bool,
    interrupt_fn: *const fn (*anyopaque) void,
    service_fn: *const fn (*anyopaque, []Frame) Error!Serviced,
    next_event_fn: *const fn (*anyopaque) ?MotionEvent,
    read_frame_fn: *const fn (*anyopaque) Error!Frame,
    read_temperature_fn: *const fn (*anyopaque) Error!i32,
};

pub fn capabilities(dev: IMU) Capabilities {
    return dev.vtable.capabilities_fn(dev.ptr);
}

pub fn init(dev: IMU) Error!void {
    return dev.vtable.init_fn(dev.ptr);
}

pub fn deinit(dev: IMU) void {
    return dev.vtable.deinit_fn(dev.ptr);
}

pub fn configure(dev: IMU, config: Config) Error!Applied {
    return dev.vtable.configure_fn(dev.ptr, config);
}

pub fn configure_events(dev: IMU, config: EventConfig) Error!void {
    return dev.vtable.configure_events_fn(dev.ptr, config);
}

pub fn start(dev: IMU, options: Start) Error!void {
    return dev.vtable.start_fn(dev.ptr, options);
}

pub fn stop(dev: IMU) Error!void {
    return dev.vtable.stop_fn(dev.ptr);
}

pub fn pending(dev: IMU) bool {
    return dev.vtable.pending_fn(dev.ptr);
}

pub fn interrupt(dev: IMU) void {
    return dev.vtable.interrupt_fn(dev.ptr);
}

pub fn service(dev: IMU, frames: []Frame) Error!Serviced {
    return dev.vtable.service_fn(dev.ptr, frames);
}

pub fn next_event(dev: IMU) ?MotionEvent {
    return dev.vtable.next_event_fn(dev.ptr);
}

/// Returns `NotReady` when no new sample has arrived. A driver whose FIFO filled since the
/// last call may sleep for a few sample periods, with a bound, to get a current one.
pub fn read_frame(dev: IMU) Error!Frame {
    return dev.vtable.read_frame_fn(dev.ptr);
}

/// In milli-degrees Celsius. Returns InvalidConfig if temperature is unsupported.
pub fn read_temperature(dev: IMU) Error!i32 {
    return dev.vtable.read_temperature_fn(dev.ptr);
}

pub fn bind(comptime Device: type, device: *Device) IMU {
    const Adapter = struct {
        fn get(ptr: *anyopaque) *Device {
            return @ptrCast(@alignCast(ptr));
        }
        fn capabilities(ptr: *anyopaque) Capabilities {
            return get(ptr).capabilities();
        }
        fn init(ptr: *anyopaque) Error!void {
            return get(ptr).init();
        }
        fn deinit(ptr: *anyopaque) void {
            return get(ptr).deinit();
        }
        fn configure(ptr: *anyopaque, config: Config) Error!Applied {
            return get(ptr).configure(config);
        }
        fn configure_events(ptr: *anyopaque, config: EventConfig) Error!void {
            return get(ptr).configure_events(config);
        }
        fn start(ptr: *anyopaque, options: Start) Error!void {
            return get(ptr).start(options);
        }
        fn stop(ptr: *anyopaque) Error!void {
            return get(ptr).stop();
        }
        fn pending(ptr: *anyopaque) bool {
            return get(ptr).pending();
        }
        fn interrupt(ptr: *anyopaque) void {
            return get(ptr).interrupt();
        }
        fn service(ptr: *anyopaque, frames: []Frame) Error!Serviced {
            return get(ptr).service(frames);
        }
        fn next_event(ptr: *anyopaque) ?MotionEvent {
            return get(ptr).next_event();
        }
        fn read_frame(ptr: *anyopaque) Error!Frame {
            return get(ptr).read_frame();
        }
        fn read_temperature(ptr: *anyopaque) Error!i32 {
            return get(ptr).read_temperature();
        }
        const vtable: VTable = .{
            .capabilities_fn = @This().capabilities,
            .init_fn = @This().init,
            .deinit_fn = @This().deinit,
            .configure_fn = @This().configure,
            .configure_events_fn = @This().configure_events,
            .start_fn = @This().start,
            .stop_fn = @This().stop,
            .pending_fn = @This().pending,
            .interrupt_fn = @This().interrupt,
            .service_fn = @This().service,
            .next_event_fn = @This().next_event,
            .read_frame_fn = @This().read_frame,
            .read_temperature_fn = @This().read_temperature,
        };
    };
    return .{ .ptr = device, .vtable = &Adapter.vtable };
}

pub fn accel_g(frame: Frame, applied: Applied) [3]f32 {
    return scale(frame.accel, applied.accel_ng_per_lsb, 1e-9);
}

pub fn gyro_dps(frame: Frame, applied: Applied) [3]f32 {
    return scale(frame.gyro, applied.gyro_ndps_per_lsb, 1e-9);
}

pub fn accel_m_s2(frame: Frame, applied: Applied) [3]f32 {
    return scale(frame.accel, applied.accel_ng_per_lsb, 9.80665e-9);
}

pub fn gyro_rad_s(frame: Frame, applied: Applied) [3]f32 {
    return scale(frame.gyro, applied.gyro_ndps_per_lsb, @import("std").math.pi / 180e9);
}

pub fn mag_gauss(frame: Frame, applied: Applied) [3]f32 {
    return scale(frame.mag, applied.mag_ngauss_per_lsb, 1e-9);
}

pub fn mag_ut(frame: Frame, applied: Applied) [3]f32 {
    return scale(frame.mag, applied.mag_ngauss_per_lsb, 1e-7);
}

fn scale(raw: [3]i32, nano_per_lsb: u32, unit: f32) [3]f32 {
    const factor = @as(f32, @floatFromInt(nano_per_lsb)) * unit;
    var values: [3]f32 = undefined;
    for (&values, raw) |*value, count| value.* = @as(f32, @floatFromInt(count)) * factor;
    return values;
}

/// A scriptable foreground device for consumer tests. Samples and events are borrowed.
pub const TestDevice = struct {
    mag_capabilities: ?MagCapabilities = null,
    gyro_ranges: []const u16 = &.{250},
    frames: []const Frame = &.{},
    events: []const MotionEvent = &.{},
    temperature: i32 = 25_000,
    irq: @import("std").atomic.Value(bool) = .init(false),
    initialized: bool = false,
    applied: ?Applied = null,
    running: ?Start = null,

    pub fn imu(self: *TestDevice) IMU {
        return bind(TestDevice, self);
    }

    pub fn capabilities(self: *TestDevice) Capabilities {
        return .{
            .mag = self.mag_capabilities,
            .accel_ranges_g = &.{2},
            .gyro_ranges_dps = self.gyro_ranges,
            .rates_mhz = &.{104_000},
            .fifo_frames = 32,
            .max_batch_frames = 16,
            .chip_timestamp = true,
            .interrupt = true,
            .events = @bitCast(@as(u8, 255)),
        };
    }

    pub fn init(self: *TestDevice) Error!void {
        if (self.initialized) return error.Busy;
        self.initialized = true;
    }

    pub fn deinit(self: *TestDevice) void {
        self.initialized = false;
        self.applied = null;
        self.running = null;
    }

    pub fn configure(self: *TestDevice, cfg: Config) Error!Applied {
        if (!self.initialized) return error.NotInitialized;
        if (self.running != null) return error.Busy;
        const valid_gyro = if (cfg.gyro_range_dps) |range|
            @import("std").mem.indexOfScalar(u16, self.gyro_ranges, range) != null
        else
            true;
        if (cfg.rate_mhz > 104_000 or cfg.batch_frames > 16 or
            (cfg.accel_range_g == null and cfg.gyro_range_dps == null) or
            (cfg.accel_range_g orelse 2) != 2 or !valid_gyro)
            return error.InvalidConfig;
        if (cfg.bandwidth_mhz != null) return error.InvalidConfig;
        const mag_rate: ?u32 = if (cfg.mag_rate_mhz) |requested| blk: {
            const mag = self.mag_capabilities orelse return error.InvalidConfig;
            for (mag.rates_mhz) |rate| {
                if (rate >= requested and rate <= 104_000) break :blk rate;
            }
            return error.InvalidConfig;
        } else null;
        const applied: Applied = .{
            .mag_rate_mhz = mag_rate,
            .mag_ngauss_per_lsb = if (mag_rate != null) self.mag_capabilities.?.ngauss_per_lsb else 0,
            .rate_mhz = 104_000,
            .accel_range_g = cfg.accel_range_g,
            .gyro_range_dps = cfg.gyro_range_dps,
            .batch_frames = cfg.batch_frames,
            .accel_ng_per_lsb = if (cfg.accel_range_g != null) 61_000 else 0,
            .gyro_ndps_per_lsb = if (cfg.gyro_range_dps != null) 8_750_000 else 0,
            .service_deadline_us = if (cfg.batch_frames != 0) 100_000 else null,
        };
        self.applied = applied;
        return applied;
    }

    pub fn configure_events(self: *TestDevice, _: EventConfig) Error!void {
        if (!self.initialized) return error.NotInitialized;
        if (self.running != null) return error.Busy;
    }

    pub fn start(self: *TestDevice, options: Start) Error!void {
        if (!self.initialized) return error.NotInitialized;
        if (self.running != null) return error.Busy;
        const applied = self.applied orelse return error.NotConfigured;
        if (options.stream and (applied.batch_frames == 0 or applied.accel_range_g == null or
            (self.gyro_ranges.len != 0 and applied.gyro_range_dps == null)))
            return error.InvalidConfig;
        self.running = options;
    }

    pub fn stop(self: *TestDevice) Error!void {
        if (!self.initialized) return error.NotInitialized;
        if (self.running) |mode| if (mode.stream) {
            self.frames = &.{};
        };
        self.running = null;
    }

    pub fn pending(self: *TestDevice) bool {
        return self.irq.load(.acquire);
    }

    pub fn interrupt(self: *TestDevice) void {
        self.irq.store(true, .release);
    }

    pub fn service(self: *TestDevice, out: []Frame) Error!Serviced {
        if (!self.initialized) return error.NotInitialized;
        var count: usize = 0;
        const streaming = if (self.running) |mode| mode.stream else false;
        if (streaming) {
            if (out.len < self.applied.?.batch_frames) return error.InvalidConfig;
            count = @min(self.applied.?.batch_frames, self.frames.len);
            for (out[0..count], self.frames[0..count]) |*dst, src| dst.* = self.with_available_sensors(src);
            self.frames = self.frames[count..];
        }
        _ = self.irq.swap(false, .acq_rel);
        const more = streaming and self.frames.len != 0;
        return .{ .frames = count, .lost_frames = 0, .dropped_events = 0, .more = more, .drained = !more, .lost_since_last = false };
    }

    pub fn next_event(self: *TestDevice) ?MotionEvent {
        if (!self.initialized or self.events.len == 0) return null;
        const event = self.events[0];
        self.events = self.events[1..];
        return event;
    }

    pub fn read_frame(self: *TestDevice) Error!Frame {
        if (!self.initialized) return error.NotInitialized;
        const mode = self.running orelse return error.Busy;
        if (mode.stream) return error.Busy;
        if (self.frames.len == 0) return error.NotReady;
        const frame = self.with_available_sensors(self.frames[0]);
        self.frames = self.frames[1..];
        return frame;
    }

    fn with_available_sensors(self: *TestDevice, sample: Frame) Frame {
        var frame = sample;
        if (self.gyro_ranges.len == 0) {
            frame.gyro = @splat(0);
            frame.flags.gyro = false;
        }
        return frame;
    }

    pub fn read_temperature(self: *TestDevice) Error!i32 {
        if (!self.initialized) return error.NotInitialized;
        if (self.running == null) return error.Busy;
        return self.temperature;
    }
};

test TestDevice {
    const testing = @import("std").testing;
    var device: TestDevice = .{};
    const handle = device.imu();
    try testing.expectError(error.NotInitialized, handle.stop());
    try handle.init();
    try testing.expectError(error.NotConfigured, handle.start(.{ .stream = true }));
    _ = try handle.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 });
    try handle.start(.{ .stream = true });
    handle.interrupt();
    try testing.expect(handle.pending());
    var frames: [1]Frame = undefined;
    try testing.expect((try handle.service(&frames)).drained);
    try testing.expect(!handle.pending());
}

test "TestDevice streams at most one batch even with a larger output slice" {
    const testing = @import("std").testing;
    const sample: Frame = .{
        .timestamp_us = 0,
        .accel = @splat(0),
        .gyro = @splat(0),
        .flags = .{ .accel = true, .gyro = true, .gap_before = false },
    };
    var device: TestDevice = .{ .frames = &.{ sample, sample, sample } };
    const imu = device.imu();
    try imu.init();
    _ = try imu.configure(.{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 2 });
    try imu.start(.{ .stream = true });
    var out: [3]Frame = undefined;
    const first = try imu.service(&out);
    try testing.expectEqual(@as(usize, 2), first.frames);
    try testing.expect(first.more and !first.drained);
    const second = try imu.service(&out);
    try testing.expectEqual(@as(usize, 1), second.frames);
    try testing.expect(!second.more and second.drained);
}

/// Account for frames abandoned when the CDC port or USB configuration closes.
/// `next` includes the row currently being serialized; a submitted row may
/// already have reached the host and is therefore unconfirmed, not dropped.
pub fn abandoned_frames(count: usize, next: usize, frame_row: bool, submitted: bool) struct { dropped: usize, unconfirmed: usize } {
    return .{
        .dropped = count - next + @intFromBool(frame_row and !submitted),
        .unconfirmed = @intFromBool(frame_row and submitted),
    };
}

test "CDC closure accounts queued, serialized and submitted frames" {
    const std = @import("std");
    const queued = abandoned_frames(8, 3, true, false);
    try std.testing.expectEqual(@as(usize, 6), queued.dropped);
    try std.testing.expectEqual(@as(usize, 0), queued.unconfirmed);
    const in_flight = abandoned_frames(8, 8, true, true);
    try std.testing.expectEqual(@as(usize, 0), in_flight.dropped);
    try std.testing.expectEqual(@as(usize, 1), in_flight.unconfirmed);
    const report = abandoned_frames(8, 0, false, true);
    try std.testing.expectEqual(@as(usize, 8), report.dropped);
    try std.testing.expectEqual(@as(usize, 0), report.unconfirmed);
}

/// Application continuity across transport boundaries, independent of sensor loss.
/// Call `boundary` whenever the transport closes, even if no row is pending.
pub const StreamContinuity = struct {
    pending_gap: bool = false,

    pub fn boundary(self: *StreamContinuity) void {
        self.pending_gap = true;
    }

    /// Consume only when serializing a frame, never for headers or diagnostics.
    pub fn frame_gap(self: *StreamContinuity, sensor_gap: bool) bool {
        const gap = sensor_gap or self.pending_gap;
        self.pending_gap = false;
        return gap;
    }
};

test "transport boundaries mark the next frame even without known drops" {
    const testing = @import("std").testing;
    var continuity: StreamContinuity = .{};
    try testing.expect(!continuity.frame_gap(false));
    continuity.boundary(); // DTR close; headers and reports do not consume it.
    try testing.expect(continuity.frame_gap(false));
    try testing.expect(!continuity.frame_gap(false));
    continuity.boundary(); // Configuration change discards a marked pending row.
    _ = continuity.frame_gap(false);
    continuity.boundary(); // Re-enumeration must mark its replacement too.
    continuity.boundary(); // Repeated close before any frame is harmless.
    try testing.expect(continuity.frame_gap(true));
    try testing.expect(!continuity.frame_gap(false));
    try testing.expect(continuity.frame_gap(true));
}

test "closure counts each owned frame exactly once at every batch position" {
    const testing = @import("std").testing;
    for (0..9) |next| {
        const idle = abandoned_frames(8, next, false, false);
        try testing.expectEqual(8 - next, idle.dropped);
        try testing.expectEqual(0, idle.unconfirmed);
        if (next == 0) continue;
        for ([_]bool{ false, true }) |submitted| {
            const closed = abandoned_frames(8, next, true, submitted);
            try testing.expectEqual(9 - next, closed.dropped + closed.unconfirmed);
            try testing.expectEqual(@intFromBool(submitted), closed.unconfirmed);
        }
    }
    const cleared = abandoned_frames(0, 0, false, false);
    try testing.expectEqual(0, cleared.dropped + cleared.unconfirmed);
}

test "magnetometer capability admission, scripted frames and physical scaling" {
    const testing = @import("std").testing;
    const frame: Frame = .{ .timestamp_us = 1, .accel = @splat(0), .gyro = @splat(0), .mag = .{ 100, -200, 0 }, .flags = .{ .accel = true, .gyro = true, .gap_before = false, .mag = true, .mag_new = true } };
    var device: TestDevice = .{ .frames = &.{frame} };
    const handle = device.imu();
    try handle.init();
    const cfg: Config = .{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1, .mag_rate_mhz = 19_000 };
    try testing.expectError(error.InvalidConfig, handle.configure(cfg));
    device.mag_capabilities = .{ .rates_mhz = &.{ 10_000, 20_000, 100_000 }, .ngauss_per_lsb = 1_500_000, .to_chip = .x_ny_nz, .streamed = true };
    const applied = try handle.configure(cfg);
    try testing.expectEqual(@as(?u32, 20_000), applied.mag_rate_mhz);
    try testing.expectApproxEqAbs(@as(f32, 0.15), mag_gauss(frame, applied)[0], 0.00001);
    try testing.expectApproxEqAbs(@as(f32, -30), mag_ut(frame, applied)[1], 0.00001);
    try handle.start(.{ .stream = true });
    var out: [1]Frame = undefined;
    try testing.expectEqual(@as(usize, 1), (try handle.service(&out)).frames);
    try testing.expectEqualDeep(frame, out[0]);
    try testing.expectEqual(@as(usize, 48), @sizeOf(Frame));
}

test "accelerometer-only TestDevice rejects gyro ranges and streams without gyro data" {
    const testing = @import("std").testing;
    var device: TestDevice = .{ .gyro_ranges = &.{}, .frames = &.{.{
        .timestamp_us = 0,
        .accel = .{ 1, 2, 3 },
        .gyro = .{ 4, 5, 6 },
        .flags = .{ .accel = true, .gyro = true, .gap_before = false },
    }} };
    const handle = device.imu();
    try handle.init();
    var cfg: Config = .{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = 1 };
    try testing.expectError(error.InvalidConfig, handle.configure(cfg));
    cfg.gyro_range_dps = null;
    try testing.expectEqual(null, (try handle.configure(cfg)).gyro_range_dps);
    try handle.start(.{ .stream = true });
    var out: [1]Frame = undefined;
    try testing.expectEqual(1, (try handle.service(&out)).frames);
    try testing.expectEqual([3]i32{ 1, 2, 3 }, out[0].accel);
    try testing.expectEqual([3]i32{ 0, 0, 0 }, out[0].gyro);
    try testing.expect(!out[0].flags.gyro);
}
