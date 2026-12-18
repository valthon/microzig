//! RP2350 POWMAN request and boot-record encoding, separate from MMIO.

const std = @import("std");

pub const Domains = struct {
    xip: bool = false,
    sram0: bool = false,
    sram1: bool = false,
};

// RP2350 datasheet Tables 507 and 524. Each bit powers a domain down.
pub fn encode_state(domains: Domains, current: u4) error{Rejected}!u4 {
    const off: u4 = 8 |
        @as(u4, @intFromBool(!domains.xip)) << 2 |
        @as(u4, @intFromBool(!domains.sram0)) << 1 |
        @as(u4, @intFromBool(!domains.sram1));
    if ((current & 8) != 0 or (current & ~off) != 0) return error.Rejected;
    return off;
}

pub const Preparation = struct {
    // Table 523: 0 powers the SRAM domain up on wake, 1 leaves it as-is.
    seq_cfg_clear: u32 = 0b11,
    record: Record,
};

/// BOOT0 must be the boot-vector magic for BOOT1–3 to be interpreted as
/// a vector (RP2350 §5.2.3). Leave BOOT0 zero and store the divider record
/// in the retained BOOT1 and BOOT2 scratch words (Table 555).
pub fn boot_words(dividers: [2]u32) [4]u32 {
    return .{ 0, dividers[0], dividers[1], 0 };
}

const magic = 0xa5c;
const format_version = 1;
pub const Record = packed struct(u32) {
    version: u4 = format_version,
    reserved: u3 = 0,
    state_irqs: bool = false,
    timer_irq: bool = false,
    aon_dividers_saved: bool = false,
    ignore_debugger: bool,
    pins: u4,
    alarm: bool,
    requested_state: u4,
    marker: u12 = magic,

    pub fn decode(raw: u32) ?Record {
        const record: Record = @bitCast(raw);
        if (record.marker != magic or record.version != format_version or record.reserved != 0) return null;
        if (record.requested_state & 8 != 0) return if (!record.timer_irq) record else null;
        if (record.requested_state != 0 or !record.alarm or record.pins != 0 or
            record.ignore_debugger or record.aon_dividers_saved or record.state_irqs) return null;
        return record;
    }
};

test "pstate encode" {
    const expect_equal = std.testing.expectEqual;
    try expect_equal(@as(u4, 0xf), try encode_state(.{}, 0));
    try expect_equal(@as(u4, 0x8), try encode_state(.{ .xip = true, .sram0 = true, .sram1 = true }, 0));
    try expect_equal(@as(u4, 0xa), try encode_state(.{ .xip = true, .sram1 = true }, 2));
    try std.testing.expectError(error.Rejected, encode_state(.{ .sram1 = true }, 1));
    try std.testing.expectError(error.Rejected, encode_state(.{}, 8));
}

const sample = Preparation{ .record = .{
    .requested_state = 0xa,
    .pins = 0b0011,
    .alarm = true,
    .ignore_debugger = true,
} };

test "power_down plan writes seq_cfg" {
    try std.testing.expectEqual(@as(u32, 3), sample.seq_cfg_clear);
}

test "P1 divider payload leaves the POWMAN boot vector disabled" {
    try std.testing.expectEqual([4]u32{ 0, 0x1234_5678, 0x9abc_def0, 0 }, boot_words(.{ 0x1234_5678, 0x9abc_def0 }));
}

test "power_down record round trip" {
    const raw: u32 = @bitCast(sample.record);
    try std.testing.expectEqual(@as(u32, 0xa5ca_9c01), raw);
    try std.testing.expectEqual(sample.record, Record.decode(raw).?);
    var with_dividers = sample.record;
    with_dividers.aon_dividers_saved = true;
    try std.testing.expectEqual(with_dividers, Record.decode(raw | (1 << 9)).?);
    try std.testing.expectEqual(null, Record.decode(0));
}

pub fn arm_immediate_alarm(device: anytype, time: u64, timer_irq: bool) void {
    device.write_record(.{
        .requested_state = 0,
        .pins = 0,
        .alarm = true,
        .ignore_debugger = false,
        .timer_irq = timer_irq,
    });
    device.arm_alarm(time);
    if (timer_irq) device.enable_timer_irq();
}

pub fn release_wakes(device: anytype, entry: Record) void {
    for (0..4) |slot| {
        if (entry.pins & (@as(u4, 1) << @as(u2, @intCast(slot))) != 0)
            device.disarm_slot(slot);
    }
    if (entry.alarm) device.disarm_alarm(entry.requested_state & 8 != 0);
    if (entry.timer_irq) device.disable_timer_irq();
    if (entry.state_irqs) device.disable_state_irqs();
}

const BootRecords = struct {
    retained: ?Record = null,
    power_down: ?Record = null,
    invalid: bool = false,
};

pub fn release_boot_wakes(device: anytype, chip_reset: u32, raw_record: u32) BootRecords {
    if (raw_record == 0) return .{};
    const entry = Record.decode(raw_record) orelse {
        // An older image or damaged record cannot tell us what it armed.
        release_wakes(device, .{
            .requested_state = 8,
            .pins = 0b1111,
            .alarm = true,
            .ignore_debugger = true,
            .state_irqs = true,
            .timer_irq = true,
        });
        device.clear_ignore();
        device.discard_record();
        return .{ .invalid = true };
    };
    release_wakes(device, entry);
    if (entry.ignore_debugger) device.clear_ignore();
    // RP2350 Table 521: HAD_SWCORE_PD qualifies wake attribution only.
    const powered_down = chip_reset & (1 << 25) != 0 and entry.requested_state & 8 != 0;
    return .{ .retained = entry, .power_down = if (powered_down) entry else null };
}

const BootDividers = enum { reset, restore, keep_initial };

pub fn boot_dividers(chip_reset: u32, entry: ?Record) BootDividers {
    // RP2350 Table 521 marks the timer and POWMAN reset for watchdog
    // POWMAN/ASYNC, rescue, Arm debug reset request, RUN, BOR and POR.
    // Table 560 lists the corresponding POWMAN soft/hard reset rows.
    // The other Table 521 cause rows (WD PSM, Hazard3 system reset, glitch,
    // SWCORE power-down and WD SWCORE) explicitly retain the timer.
    // Use CHIP_RESET's observed cause, not WDSEL's configured reset route.
    const resets_timer = (0b111 << 21) | (0b1111 << 16);
    const retains_timer = 0b1_1111 << 24;
    if (chip_reset & resets_timer != 0) return .reset;
    if (entry) |record| {
        if (record.aon_dividers_saved)
            return if (chip_reset & retains_timer != 0) .restore else .reset;
    }
    return .keep_initial;
}

test "RUN and other POWMAN resets discard saved AON divider admission" {
    var saved = sample.record;
    saved.aon_dividers_saved = true;

    const run_pin: u32 = 1 << 18;
    try std.testing.expectEqual(.reset, boot_dividers(run_pin, saved));
    try std.testing.expectEqual(.reset, boot_dividers(run_pin | (1 << 25), saved));
    try std.testing.expectEqual(.reset, boot_dividers(0, saved));
    for ([_]u5{ 16, 17, 19, 21, 22, 23 }) |bit|
        try std.testing.expectEqual(.reset, boot_dividers(@as(u32, 1) << bit, saved));
    for ([_]u5{ 24, 25, 26, 27, 28 }) |bit|
        try std.testing.expectEqual(.restore, boot_dividers(@as(u32, 1) << bit, saved));
    try std.testing.expectEqual(.keep_initial, boot_dividers(1 << 28, null));
    try std.testing.expectEqual(.reset, boot_dividers(run_pin, null));
}

const FakeWakeHardware = struct {
    record: u32 = 0,
    slots: u4 = 0,
    alarm: bool = false,
    power_up: bool = false,
    ignore: bool = false,
    timer_irq: bool = false,
    state_irqs: bool = false,

    pub fn write_record(self: *@This(), entry: Record) void {
        self.record = @bitCast(entry);
    }

    pub fn arm_alarm(self: *@This(), _: u64) void {
        std.debug.assert(Record.decode(self.record).?.alarm);
        self.alarm = true;
    }

    pub fn enable_timer_irq(self: *@This()) void {
        std.debug.assert(Record.decode(self.record).?.timer_irq);
        self.timer_irq = true;
    }

    pub fn disarm_slot(self: *@This(), index: usize) void {
        self.slots &= ~(@as(u4, 1) << @as(u2, @intCast(index)));
    }

    pub fn disarm_alarm(self: *@This(), power_up: bool) void {
        self.alarm = false;
        if (power_up) self.power_up = false;
    }

    pub fn disable_timer_irq(self: *@This()) void {
        self.timer_irq = false;
    }

    pub fn disable_state_irqs(self: *@This()) void {
        self.state_irqs = false;
    }

    pub fn clear_ignore(self: *@This()) void {
        self.ignore = false;
    }

    pub fn discard_record(self: *@This()) void {
        std.debug.assert(!self.alarm and self.slots == 0 and !self.power_up and
            !self.timer_irq and !self.state_irqs and !self.ignore);
        self.record = 0;
    }
};

test "retained reset after sleep or dormant releases the HAL alarm and only its IRQ" {
    for ([_]bool{ true, false }) |sleep| {
        var device: FakeWakeHardware = .{ .slots = 0b0100, .timer_irq = !sleep };
        arm_immediate_alarm(&device, 123, sleep);
        try std.testing.expect(device.alarm);
        const reset = if (sleep) @as(u32, 1 << 28) else 1 << 27;
        const records = release_boot_wakes(&device, reset, device.record);
        try std.testing.expectEqual(@as(u4, 0), records.retained.?.requested_state);
        try std.testing.expectEqual(null, records.power_down);
        try std.testing.expectEqual(FakeWakeHardware{ .record = device.record, .slots = 0b0100, .timer_irq = !sleep }, device);
    }
}

test "retained reset between Prepare and SWCORE power-down releases recorded P1 wakes" {
    var entry = sample.record;
    entry.state_irqs = true;
    const armed: FakeWakeHardware = .{ .slots = 0b1111, .alarm = true, .power_up = true, .ignore = true, .state_irqs = true };
    // First a Hazard3 system reset before commitment, then a normal P1 restart.
    for ([_]bool{ false, true }) |committed| {
        var device = armed;
        const reset: u32 = if (committed) 1 << 25 else 1 << 27;
        const records = release_boot_wakes(&device, reset, @bitCast(entry));
        try std.testing.expectEqual(entry, records.retained.?);
        try std.testing.expectEqual(if (committed) @as(?Record, entry) else null, records.power_down);
        try std.testing.expectEqual(FakeWakeHardware{ .slots = 0b1100 }, device);
    }
}

test "boot with no HAL wake record preserves application alarm and slots" {
    const app: FakeWakeHardware = .{ .slots = 0b1010, .alarm = true, .power_up = true, .ignore = true, .timer_irq = true, .state_irqs = true };
    var device = app;
    try std.testing.expectEqual(BootRecords{}, release_boot_wakes(&device, 1 << 28, device.record));
    try std.testing.expectEqual(app, device);
}

test "old and corrupt POWMAN records trigger foreign cleanup before erasing evidence" {
    const old_format: u32 = 0xa5ca_9c00;
    const corrupt: u32 = 0x25ca_9c01;
    const bad_reserved: u32 = 0xa5ca_9c11;
    for ([_]u32{ old_format, corrupt, bad_reserved }) |raw| {
        var device: FakeWakeHardware = .{
            .record = raw,
            .slots = 0b1111,
            .alarm = true,
            .power_up = true,
            .ignore = true,
            .timer_irq = true,
            .state_irqs = true,
        };
        try std.testing.expectEqual(BootRecords{ .invalid = true }, release_boot_wakes(&device, 1 << 27, raw));
        try std.testing.expectEqual(FakeWakeHardware{}, device);
    }
}

pub const Abort = error{ Woken, Rejected, Timeout };

pub fn classify_abort(wake: bool, ignored: bool, invalid: bool) Abort {
    if (wake) return error.Woken;
    if (ignored or invalid) return error.Rejected;
    return error.Timeout;
}

test "power_down classifies woken before ignored" {
    try std.testing.expectEqual(error.Woken, classify_abort(true, true, false));
    try std.testing.expectEqual(error.Rejected, classify_abort(false, true, false));
    try std.testing.expectEqual(error.Rejected, classify_abort(false, false, true));
    try std.testing.expectEqual(error.Timeout, classify_abort(false, false, false));
}

pub const RawEvidence = struct {
    chip_reset: u32,
    last_swcore_pwrup: u32,
    current_pwrup_req: u32,
    pwrup: [4]u32,
    timer: u32,
    time_ms: u64,
    scratch6: u32,
    scratch7: u32,
};

pub const Cause = enum { cold, foreign, alarm, gpio, unknown };

pub const WakeSource = struct {
    cause: Cause,
    gpio_mask: u64 = 0,
};

pub fn decode_wake_source(entry: Record, raw: RawEvidence) WakeSource {
    // RP2350 Table 550 identifies the source that powered up SWCORE.
    // Alarm and GPIO status can change while the boot ROM runs.
    if (entry.alarm and raw.last_swcore_pwrup & (1 << 6) != 0) return .{ .cause = .alarm };
    const gpio_mask = gpio_wake_mask(entry.pins, raw.pwrup, raw.last_swcore_pwrup);
    if (gpio_mask != 0) return .{ .cause = .gpio, .gpio_mask = gpio_mask };
    return .{ .cause = .unknown };
}

test "P1 attributes the wake to the latched source despite later alarm or GPIO activity" {
    var raw: RawEvidence = .{
        .chip_reset = 1 << 25,
        .last_swcore_pwrup = 1 << 1,
        .current_pwrup_req = 0,
        .pwrup = .{ 20, 21 | (1 << 9), 22, 23 },
        .timer = 1 << 6,
        .time_ms = 0,
        .scratch6 = 0,
        .scratch7 = @bitCast(sample.record),
    };
    try std.testing.expectEqual(WakeSource{ .cause = .gpio, .gpio_mask = 1 << 20 }, decode_wake_source(sample.record, raw));
    raw.last_swcore_pwrup = 1 << 5;
    try std.testing.expectEqual(WakeSource{ .cause = .unknown }, decode_wake_source(sample.record, raw));
    raw.last_swcore_pwrup = 1 << 6;
    raw.timer = 0;
    try std.testing.expectEqual(WakeSource{ .cause = .alarm }, decode_wake_source(sample.record, raw));
}

fn gpio_wake_mask(slots: u4, pwrup: [4]u32, last: u32) u64 {
    var mask: u64 = 0;
    const wake_slots = slots & @as(u4, @truncate(last >> 1));
    for (pwrup, 0..) |source, index| {
        if (wake_slots & (@as(u4, 1) << @as(u2, @intCast(index))) != 0)
            mask |= @as(u64, 1) << @as(u6, @truncate(source));
    }
    return mask;
}

test "last POWMAN GPIO wake survives cleared live status" {
    // LAST_SWCORE_PWRUP holds one bit per source in Table 550's order:
    // bit 0 chip reset, bits 1-4 PWRUP0-3, bit 5 CoreSight, bit 6 alarm.
    // The P1 self-test reads 0x40 after an alarm wake and 0x2 after a
    // PWRUP0 GPIO wake.
    const pwrup = [4]u32{ 20, 21, 22, 23 };
    for (pwrup, 0..) |pin, index| {
        const last = @as(u32, 2) << @as(u5, @intCast(index));
        try std.testing.expectEqual(@as(u64, 1) << @as(u6, @intCast(pin)), gpio_wake_mask(0xf, pwrup, last));
    }
    for ([_]u32{ 0, 1, 0x20, 0x40 }) |last| {
        try std.testing.expectEqual(0, gpio_wake_mask(0xf, pwrup, last));
    }
    try std.testing.expectEqual(0, gpio_wake_mask(0b0010, pwrup, 0x2));
}

pub fn issue_request(io: anytype, state: u4) u64 {
    const now = io.read_time();
    io.save_time(@truncate(now));
    io.write_request(state);
    return now;
}

test "P1 timestamp is written in the request path" {
    const Fake = struct {
        step: u8 = 0,
        const time = 0x1_0123_4567;

        pub fn read_time(self: *@This()) u64 {
            std.debug.assert(self.step == 0);
            self.step = 1;
            return time;
        }

        pub fn save_time(self: *@This(), stamp: u32) void {
            std.debug.assert(self.step == 1 and stamp == 0x0123_4567);
            self.step = 2;
        }

        pub fn write_request(self: *@This(), state: u4) void {
            std.debug.assert(self.step == 2 and state == 9);
            self.step = 3;
        }
    };
    var io: Fake = .{};
    try std.testing.expectEqual(Fake.time, issue_request(&io, 9));
    try std.testing.expectEqual(@as(u8, 3), io.step);
}

pub const RequestStatus = enum { pending, waiting, committed, woken, rejected, cancelled };

// STATE's packed register bits from RP2350 Table 524.
pub fn request_status(raw: u32, original: u4, cancel: ?u4) RequestStatus {
    const current: u4 = @truncate(raw);
    const req: u4 = @truncate(raw >> 4);
    const changing = raw & (1 << 13) != 0;
    const waiting = raw & (1 << 12) != 0;
    if (raw & (1 << 9) != 0) return .woken;
    const rejected = raw & (0b101 << 8) != 0;
    if (rejected and cancel == null) return .rejected;
    if (changing and req == original and original & 8 != 0 and !rejected) return .committed;
    if (waiting) return .waiting;
    if (cancel) |target| {
        if (!changing and req == target and current == target) return .cancelled;
    }
    return .pending;
}

test "P1 traces recognize commitment immediately and at the final bounded read" {
    for ([_][]const u32{ &.{0x20f0}, &.{ 0, 0x10f0, 0x20f0 } }) |trace| {
        for (trace[0 .. trace.len - 1]) |raw| {
            try std.testing.expect(request_status(raw, 0xf, null) != .committed);
        }
        try std.testing.expectEqual(.committed, request_status(trace[trace.len - 1], 0xf, null));
    }
    try std.testing.expectEqual(.woken, request_status(0x23f0, 0xf, null));
    try std.testing.expectEqual(.pending, request_status(0x20e0, 0xf, null));
    try std.testing.expectEqual(.pending, request_status(0x2000, 0, null));
}

test "P1 cancel traces distinguish the P0 transition from late P1 commitment" {
    try std.testing.expectEqual(.pending, request_status(0x2000, 0xf, 0));
    try std.testing.expectEqual(.cancelled, request_status(0, 0xf, 0));
    try std.testing.expectEqual(.committed, request_status(0x20f0, 0xf, 0));
}

test "P1 cancel-raised rejection bits leave the original request pending" {
    for ([_]u32{ 0x100, 0x400 }) |bit| {
        try std.testing.expectEqual(.rejected, request_status(0x10f0 | bit, 0xf, null));
        try std.testing.expectEqual(.waiting, request_status(0x10f0 | bit, 0xf, 0));
        try std.testing.expectEqual(.cancelled, request_status(bit, 0xf, 0));
    }
}
