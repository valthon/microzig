//! XIAO nRF52840 Sense IMU CSV stream over native USB CDC. Send `uf2` and a
//! line ending to reboot into the UF2 bootloader.
const application = @import("root");
const capture = if (@hasDecl(application, "capture_mode")) application.capture_mode else false;
const custom = @hasDecl(application, "write_frame");
const std = @import("std");
const microzig = @import("microzig");
const console = @import("cdc_console");
const nrf = microzig.hal;
const board = microzig.board;
const usb = microzig.core.usb;
const IMU = microzig.drivers.base.IMU;
const Digital_IO = microzig.drivers.base.Digital_IO;
const Chip = microzig.drivers.sensor.LSM6DS3TR_C;
const USBD = nrf.usbd.USBD;

pub const batch = 8;
pub const Stream = Chip.Stream(batch);
pub const Bus = nrf.drivers.I2C_DMA_Device(8, batch * 18);
pub const bus = nrf.i2cdma.num(0);
pub const scl_hz = 400_000;
const channel: nrf.gpiote.Channel = @fromBackingInt(0);
const wake_timer: nrf.timer.Timer = .timer2;

pub const microzig_options: microzig.Options = .{ .interrupts = .{
    .GPIOTE = .{ .c = gpio_interrupt },
    .TIMER2 = .{ .c = timer_interrupt },
} };

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    if (@This() == @import("root")) _ = microzig.export_startup();
}

pub fn init() void {
    _ = board.arm_bootloader_fallback(20_000);
    nrf.init();
    board.init();
}

pub fn setup_bus() !void {
    board.imu_power_enable.set_drive_strength(.SOH1);
    board.imu_power_enable.put(1);
    board.imu_power_enable.set_direction(.out);
    // LSM6DS3TR-C DocID030071 Rev 3 §4.2 Table 4 (Ton).
    nrf.time.sleep_ms(40);
    try bus.apply(.{ .scl_pin = board.imu_scl, .sda_pin = board.imu_sda, .frequency = .@"400000" });
    board.imu_scl.set_input_buffer(.connect);
    board.imu_sda.set_input_buffer(.connect);
}

pub fn int_pin() Digital_IO {
    return .{ .ptr = undefined, .vtable = &pin_vtable };
}

const pin_vtable: Digital_IO.VTable = .{
    .set_direction_fn = set_direction,
    .set_bias_fn = set_bias,
    .write_fn = write_pin,
    .read_fn = read_int,
};

fn set_direction(_: *anyopaque, direction: Digital_IO.Direction) Digital_IO.SetDirError!void {
    if (direction != .input) return error.Unsupported;
    board.imu_int1.set_direction(.in);
    board.imu_int1.set_input_buffer(.connect);
}

fn set_bias(_: *anyopaque, bias: ?Digital_IO.State) Digital_IO.SetBiasError!void {
    board.imu_int1.set_pull(if (bias) |state| switch (state) {
        .high => .up,
        .low => .down,
    } else .disabled);
}

fn write_pin(_: *anyopaque, _: Digital_IO.State) Digital_IO.WriteError!void {
    return error.Unsupported;
}

fn read_int(_: *anyopaque) Digital_IO.ReadError!Digital_IO.State {
    return if (board.imu_int1.read() == 1) .high else .low;
}

pub fn enable_irq() !void {
    board.imu_int1.set_direction(.in);
    board.imu_int1.set_input_buffer(.connect);
    try channel.configure_event(board.imu_int1, .rising);
    channel.set_interrupt(true);
    microzig.cpu.interrupt.clear_pending(.GPIOTE);
    microzig.cpu.interrupt.enable(.GPIOTE);
}

pub fn disable_irq() void {
    microzig.cpu.interrupt.disable(.GPIOTE);
    channel.disable();
}

pub fn notify(driver: *Stream) void {
    if (channel.event_pending()) {
        channel.clear_event();
        driver.interrupt();
    }
}

pub fn start_wake_timer() !void {
    // nRF52840 PS v1.11 §6.24. Use a periodic 1 ms foreground wake
    // for USB progress and bounded waits even when INT1 is silent.
    try wake_timer.apply(.{ .prescaler = 4 });
    wake_timer.set_compare(0, 1000);
    wake_timer.set_shortcuts(0, .{ .clear = true });
    wake_timer.clear_compare(0);
    wake_timer.set_compare_interrupt(0, true);
    microzig.cpu.interrupt.clear_pending(.TIMER2);
    microzig.cpu.interrupt.enable(.TIMER2);
    wake_timer.start();
}

pub fn stop_wake_timer() void {
    wake_timer.stop();
    microzig.cpu.interrupt.disable(.TIMER2);
    wake_timer.set_compare_interrupt(0, false);
    wake_timer.clear_compare(0);
}

pub fn timer_interrupt() callconv(.c) void {
    wake_timer.clear_compare(0);
}

pub fn wait(imu: IMU) void {
    // ARMv7-M ARM, WFI: a pending IRQ that would preempt with PRIMASK
    // clear wakes the core even while PRIMASK is set.
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (!imu.pending()) asm volatile ("wfi" ::: .{ .memory = true });
}

var adapter: Bus = .init(bus, .from_ms(20));
var clock: nrf.drivers.ClockDevice = .{};
var stream: Stream = undefined;
var device: USBD = undefined;
var controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "imu-stream",
    .device_capabilities = USBD.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "IMU CDC", .itf_data_str = "IMU stream" } },
)}) = .init;

fn gpio_interrupt() callconv(.c) void {
    notify(&stream);
}

const stream_config: IMU.Config = if (@hasDecl(application, "imu_config")) application.imu_config else .{ .rate_mhz = 104_000, .accel_range_g = 2, .gyro_range_dps = 250, .batch_frames = batch };

const Operation = enum { init, configure, start, service };

const Failure = struct {
    operation: Operation,
    err: IMU.Error,

    fn write(self: Failure, writer: *std.Io.Writer, id: u64) std.Io.Writer.Error!void {
        try writer.print("error,{d},{s},{s},", .{ id, @errorName(self.err), @tagName(self.operation) });
        try write_reasons(writer);
    }
};

const max_reason_bytes = blk: {
    var size: usize = "repaired_timestamps=4294967295,".len;
    for (std.enums.values(Stream.ServiceReason)) |reason| {
        size += 1 + @tagName(reason).len + "=65535".len;
    }
    break :blk size;
};

fn write_reasons(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("repaired_timestamps={d},", .{stream.repaired_timestamps});
    var separator: []const u8 = "";
    for (std.enums.values(Stream.ServiceReason)) |reason| {
        const count = stream.service_reasons.get(reason);
        if (count != 0) {
            try writer.print("{s}{s}={d}", .{ separator, @tagName(reason), count });
            separator = " ";
        }
    }
    try writer.writeAll("\r\n");
}

fn startup_result(operation: Operation, result: anytype) @TypeOf(result) {
    return result catch |err| {
        std.log.err("IMU {s} failed: {s}", .{ @tagName(operation), @errorName(err) });
        return err;
    };
}

fn restart_stream(imu: IMU) ?Failure {
    imu.init() catch |err| return .{ .operation = .init, .err = err };
    _ = imu.configure(stream_config) catch |err| return .{ .operation = .configure, .err = err };
    imu.start(.{ .stream = true }) catch |err| return .{ .operation = .start, .err = err };
    return null;
}

pub fn main() !void {
    try setup_bus();
    defer board.imu_power_enable.put(0);
    defer bus.reset();
    stream = .create(.{ .bus = adapter.i2c_device(), .address = board.imu_address }, clock.clock_device(), int_pin(), scl_hz, Bus.max_read_bytes);
    const imu = stream.imu();
    try startup_result(.init, imu.init());
    defer imu.deinit();
    const applied = try startup_result(.configure, imu.configure(stream_config));
    try enable_irq();
    defer disable_irq();
    try start_wake_timer();
    defer stop_wake_timer();
    nrf.clocks.hfxo.start();
    device = .init();
    try startup_result(.start, imu.start(.{ .stream = true }));

    if (custom) try application.configure(applied);
    var frames: [batch]IMU.Frame = undefined;
    var more = false;
    var generation = device.get_configuration_generation();
    var header_sent = false;
    var continuity: IMU.StreamContinuity = .{};
    var port_open = false;
    // pyserial 3.5 on Windows raises DTR and then purges the receive buffer in open()
    // (serialwin32.py: _reconfigure_port, then PurgeComm), so a header written at the DTR
    // rise is lost. Output waits this long after the rise.
    const open_settle_us = 100_000;
    var opened_at: ?u64 = null;
    var buffer: [2048 + max_reason_bytes]u8 = undefined;
    var bytes: []const u8 = &.{};
    var count: usize = 0;
    var next: usize = 0;
    var dropped: usize = 0;
    var unconfirmed: usize = 0;
    var row: enum { idle, frame, report, reject } = .idle;
    var submitted = false;
    var report: ?union(enum) { loss: IMU.Serviced, failure: Failure } = null;
    var pending_service_error: ?IMU.Error = null;
    var report_id: u64 = 0;
    var recovery: enum { active, after_report, stopped } = .active;
    var lines: console.Lines = .{};
    while (true) {
        board.feed_bootloader_fallback();
        console.poll(&device, &controller);
        const open = if (console.serial(&device, &controller)) |serial| serial.dtr else false;
        if (device.get_configuration_generation() != generation or (port_open and !open)) {
            generation = device.get_configuration_generation();
            continuity.boundary();
            const abandoned = IMU.abandoned_frames(count, next, row == .frame, submitted);
            dropped +|= abandoned.dropped;
            unconfirmed +|= abandoned.unconfirmed;
            // Discard CDC bytes that have not reached the endpoint as well.
            // An in-flight packet remains unconfirmed; the new header begins
            // with a line ending so an old prefix cannot swallow a new row.
            if (console.serial(&device, &controller)) |serial| serial.tx_end = 0;
            // Keep the loss record and its ID for retransmission.
            row = .idle;
            submitted = false;
            header_sent = false;
            bytes = &.{};
            next = 0;
            count = 0;
        }
        if (open and !port_open) opened_at = nrf.time.get_time_since_boot().to_us();
        port_open = open;
        if (opened_at) |at| {
            if (nrf.time.get_time_since_boot().to_us() -% at >= open_settle_us) opened_at = null;
        }
        if (report == null and stream.rejection == null and recovery == .after_report) {
            recovery = .active;
            // The driver is initialized again, so the filter starts again. A loss or a
            // rejected batch is not a boundary: the first frame sampled after it carries
            // gap=1 and the application handles the gap, as replay does from the same rows.
            if (capture) header_sent = false;
            if (restart_stream(imu)) |failure| {
                report = .{ .failure = failure };
                report_id += 1;
                recovery = .stopped;
            }
        }
        if (report == null and stream.rejection == null and row == .idle and recovery == .active and next == count) {
            if (pending_service_error) |err| {
                pending_service_error = null;
                report = .{ .failure = .{ .operation = .service, .err = err } };
                recovery = .after_report;
                report_id += 1;
            } else if (more or imu.pending()) {
                if (imu.service(&frames)) |serviced| {
                    next = 0;
                    more = serviced.more;
                    count = serviced.frames;
                    if (serviced.lost_frames != 0 or serviced.lost_since_last or serviced.dropped_events != 0)
                        report = .{ .loss = serviced };
                    // Deliver the partial result first. Keep its counters for
                    // the following error row without another service call.
                    pending_service_error = stream.take_deferred_error();
                } else |err| {
                    report = .{ .failure = .{ .operation = .service, .err = err } };
                    recovery = .after_report;
                }
                if (report != null) report_id += 1;
            }
        }

        if (if (open and opened_at == null) console.serial(&device, &controller) else null) |serial| {
            // `uf2` reboots into the UF2 bootloader, as usb_cdc does, so the
            // board can be reflashed without a double-tap.
            lines.sync_configuration(generation);
            var rx: [64]u8 = undefined;
            for (rx[0..serial.read(&rx)]) |byte| {
                if (lines.push(byte)) |line| {
                    if (@hasDecl(board, "reboot_to_bootloader") and std.mem.eql(u8, std.mem.trim(u8, line, " "), "uf2"))
                        board.reboot_to_bootloader();
                }
            }
            if (bytes.len == 0 and row == .idle) {
                if (!header_sent) {
                    bytes = if (custom) try application.header(&buffer, applied) else try std.fmt.bufPrint(&buffer, "\r\n# rate_mhz={d},accel_ng_per_lsb={d},gyro_ndps_per_lsb={d}\r\n# gap=1 means sensor loss or unproven continuity after reconnect; the first frame after a reconnect header is marked.\r\n# USB counts are cumulative. usb_unconfirmed may include one row per reconnect.\r\n# frame,us,ax,ay,az,gx,gy,gz,gap,usb_dropped,usb_unconfirmed\r\n# loss,id,lost_frames,lost_since_last,dropped_events,reasons\r\n# error,id,name,operation,reasons\r\n", .{
                        applied.rate_mhz, applied.accel_ng_per_lsb, applied.gyro_ndps_per_lsb,
                    });
                    header_sent = true;
                } else if (stream.rejection) |record| {
                    var writer: std.Io.Writer = .fixed(&buffer);
                    try writer.print("reject,{s},before={d}:{d},after={d}:{d},index={d},previous={any},lower={d},upper={d},ticks=", .{
                        @tagName(record.reason), record.before.pattern, record.before.words,
                        record.after.pattern,    record.after.words,    record.index,
                        record.previous,         record.lower,          record.upper,
                    });
                    for (0..record.words / 9) |i| {
                        const raw = record.raw[i * 18 ..][0..18];
                        const tick = (@as(u24, raw[13]) << 16) | (@as(u24, raw[12]) << 8) | raw[15];
                        try writer.print("{d} ", .{tick});
                    }
                    try writer.writeAll(",raw=");
                    for (0..record.words) |i|
                        try writer.print("{x:0>4} ", .{std.mem.readInt(u16, record.raw[i * 2 ..][0..2], .little)});
                    try writer.writeAll("\r\n");
                    bytes = writer.buffered();
                    row = .reject;
                } else if (report) |notice| {
                    // No further driver calls run while this report awaits confirmation.
                    var writer: std.Io.Writer = .fixed(&buffer);
                    switch (notice) {
                        .loss => |result| {
                            try writer.print("loss,{d},", .{report_id});
                            if (result.lost_frames) |lost| {
                                try writer.print("{d}", .{lost});
                            } else {
                                try writer.writeAll("unknown");
                            }
                            try writer.print(",{d},{d},", .{ @intFromBool(result.lost_since_last), result.dropped_events });
                            try write_reasons(&writer);
                        },
                        .failure => |failure| try failure.write(&writer, report_id),
                    }
                    bytes = writer.buffered();
                    row = .report;
                } else if (next < count) {
                    const frame = frames[next];
                    const a = board.imu_mount.apply(i32, frame.accel);
                    const g = board.imu_mount.apply(i32, frame.gyro);
                    bytes = if (custom) try application.write_frame(&buffer, frame, continuity.frame_gap(frame.flags.gap_before)) else try std.fmt.bufPrint(&buffer, "frame,{d},{d},{d},{d},{d},{d},{d},{d},{d},{d}\r\n", .{
                        frame.timestamp_us, a[0], a[1], a[2], g[0], g[1], g[2], @intFromBool(continuity.frame_gap(frame.flags.gap_before)), dropped, unconfirmed,
                    });
                    next += 1;
                    row = .frame;
                }
            }
            if (bytes.len != 0) bytes = bytes[serial.write(bytes)..];
            if (serial.flush() and bytes.len == 0 and row != .idle) {
                submitted = true;
                if (serial.tx_ready.load(.acquire)) {
                    if (row == .report) report = null;
                    if (row == .reject) {
                        stream.rejection = null;
                    }
                    row = .idle;
                    submitted = false;
                }
            }
        }
        if (report != null or recovery != .active or next < count) {
            asm volatile ("wfi" ::: .{ .memory = true });
        } else if (!more) wait(imu);
    }
}
