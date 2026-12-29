//! The opt-in first-fault record of the ESP portable 802.15.4 driver: its
//! layout, its codes and the foreground decode (docs/design/esp-ieee802154.md,
//! First-fault record). The reducer in `portable_core.zig` is its only writer.
const std = @import("std");
const builtin = @import("builtin");
const Radio = if (builtin.is_test)
    @import("drivers").base.IEEE802154_Radio
else
    @import("microzig").drivers.base.IEEE802154_Radio;
const core = @import("portable_core.zig");
const Operation = @import("portable_queue.zig").Operation;

/// Root decl `esp_ieee802154_fault_record` opts in; the coexistence bench
/// root decl implies it, unless the image sets the root decl
/// `esp_ieee802154_no_fault_record`: the record's copies slow the path to our
/// own ACK's STOP. Host tests choose it per configuration.
pub const enabled = if (builtin.is_test)
    @hasDecl(@import("portable-host-options"), "fault_record") and @import("portable-host-options").fault_record
else
    @hasDecl(@import("root"), "esp_ieee802154_fault_record") or
        (@hasDecl(@import("root"), "esp_ieee802154_coex_bench") and
            !(@hasDecl(@import("root"), "esp_ieee802154_no_fault_record") and @import("root").esp_ieee802154_no_fault_record));

/// The check that raised a fault. A site keeps its value across edits: new
/// sites append, and a retired site keeps its value reserved.
pub const FaultSite = enum(u8) {
    stop_unverified = 1,
    successor_during_ack_retirement = 2,
    ambiguous_rx_dma = 3,
    successor_during_ack = 4,
    terminal_watchdog = 5,
    ack_drain = 6,
    stop_budget = 7,
    /// A park record; no fault raises it.
    park_cutoff = 8,
    data_unfinished = 9,
    data_undelivered = 10,
    data_deliverable_abort = 11,
    data_unowed_ack = 12,
    ack_stop_unlaunched = 13,
    enhanced_ack_dma_busy = 14,
    enhanced_ack_build = 15,
    own_ack_abort = 16,
    peer_slot_unavailable = 17,
    sender_abort = 18,
    cca_conflict = 19,
    peer_ack_outside_wait = 20,
    peer_abort = 21,
    peer_active_unknown_after_ack = 22,
    peer_active_unknown = 23,
    measurement_abort = 24,
    snapshot_failure = 25,
    clock_in_settlement = 26,
    retiring_abort = 27,
    wrong_tx_source = 28,
    coex_tx_break = 29,
    clock_publication = 30,
    security_engine_stuck = 31,
    rearm_failed = 32,
    saved_rx_after_stop = 33,
    coex_recovery_failed = 34,
    startup_check = 35,
    isolation_unverified = 36,
    security_wipe = 37,
    reset_unverified = 38,
    _,
};

/// What began the dispatch that captured, or `pair_reset` for a capture in
/// the executor's pair reset, which runs outside any dispatch. A foreground
/// call stores `call_base` plus its `Call` tag.
pub const Origin = enum(u8) {
    interrupt = 1,
    park = 2,
    resume_park = 3,
    clock_observation = 4,
    /// A dispatch without a call.
    service = 5,
    pair_reset = 6,
    _,

    pub const call_base = 16;

    pub fn call(tag: std.meta.Tag(core.Call)) Origin {
        return @fromBackingInt(@intCast(call_base + @as(u8, @backingInt(tag))));
    }
};

pub const Context = enum(u8) { none = 0, live = 1, ended = 2, _ };

pub const TxPart = extern struct {
    arm: u32 = 0,
    age_us: u32 = 0,
    context: Context = .none,
    channel: u8 = 0,
    phase: u8 = 0,
    /// `TxStatus` code plus one, or zero while live.
    status: u8 = 0,
    attempts: u8 = 0,
    flags: Flags = .{},
    length: u8 = 0,
    header: [3]u8 = @splat(0),
    reserved: [2]u8 = @splat(0),

    pub const Flags = packed struct(u8) {
        started: bool = false,
        seen_on_air: bool = false,
        ack_requested: bool = false,
        reserved: u5 = 0,
    };
};

pub const HeaderSource = enum(u8) { none = 0, saved = 1, rx_dma_after_end = 2, rx_dma_unproven = 3, _ };

pub const RxPart = extern struct {
    arm: u32 = 0,
    age_us: u32 = 0,
    context: Context = .none,
    channel: u8 = 0,
    phase: u8 = 0,
    /// `Origin` of the data context: ordinary, response, backoff or, with
    /// the enhanced MAC, window.
    origin: u8 = 0,
    flags: Flags = .{},
    header_source: HeaderSource = .none,
    length: u8 = 0,
    header: [3]u8 = @splat(0),
    reserved: [2]u8 = @splat(0),

    pub const Flags = packed struct(u8) {
        sfd: bool = false,
        owned: bool = false,
        saved: bool = false,
        end_seen: bool = false,
        /// END with finished RX DMA.
        end_complete: bool = false,
        /// The frame-pending value chosen for the own ACK, or the one sent
        /// once a legacy ACK has finished.
        ack_pending: bool = false,
        reserved: u2 = 0,
    };
};

pub const MeasurementPart = extern struct {
    arm: u32 = 0,
    context: Context = .none,
    channel: u8 = 0,
    operation: u8 = 0,
    reserved: u8 = 0,
};

pub const StopFlags = packed struct(u8) {
    issued: bool = false,
    guarded: bool = false,
    wait_finished: bool = false,
    inactive_verified: bool = false,
    command_late: bool = false,
    within_cutoff: bool = false,
    reserved: u2 = 0,

    /// The STOP failed: not verified, issued late or finished past the cutoff.
    pub fn failed(self: StopFlags) bool {
        return self.wait_finished and (!self.inactive_verified or self.command_late or !self.within_cutoff);
    }
};

pub const RecordFlags = packed struct(u16) {
    in_settlement: bool = false,
    live_evidence: bool = false,
    checking_retirement: bool = false,
    retiring_data_held: bool = false,
    retiring_peer_held: bool = false,
    recovering: bool = false,
    quarantined: bool = false,
    /// A timed TX was queued. It had not reached the MAC, so the TX part is an
    /// earlier frame's.
    tx_queued: bool = false,
    reserved: u8 = 0,
};

/// `sample_age_us` when no settlement has run since Init.
pub const no_sample = std.math.maxInt(u32);

/// One fault batch's first fault. Enum values are their codes; an optional
/// one stores zero for none and its code plus one otherwise.
pub const Record = extern struct {
    now: u64,
    check_target: u64,
    terminal_target: u64,
    stop_target: u64,
    arm: u32,
    terminal_generation: u32,
    batch: u32,
    sample_age_us: u32,
    mac: [4]u32,
    tx: TxPart,
    rx: RxPart,
    measurement: MeasurementPart,
    routed: u16,
    flags: RecordFlags,
    site: FaultSite,
    reason: u8,
    phase: u8,
    entry_phase: u8,
    mode: u8,
    close: u8,
    retiring: u8,
    origin: Origin,
    terminal_role: u8,
    continuation_role: u8,
    check_role: u8,
    rx_reason: u8,
    tx_reason: u8,
    tx_security_reason: u8,
    sample_kind: u8,
    stop_producer: u8,
    stop_flags: StopFlags,
    channel: u8,
    later: u8,
    reserved: u8,

    pub fn fault_reason(self: *const Record) ?Radio.FaultReason {
        return code_enum(Radio.FaultReason, self.reason);
    }

    pub fn capture_phase(self: *const Record) ?core.Phase {
        return code_enum(core.Phase, self.phase);
    }

    pub fn settlement_entry_phase(self: *const Record) ?core.Phase {
        return code_enum(core.Phase, self.entry_phase);
    }

    pub fn settlement_mode(self: *const Record) ?core.Settlement {
        return optional_enum(core.Settlement, self.mode);
    }

    pub fn settlement_close(self: *const Record) ?core.Close {
        return optional_enum(core.Close, self.close);
    }

    pub fn retiring_stop(self: *const Record) ?core.Stop {
        return optional_enum(core.Stop, self.retiring);
    }

    pub fn role(value: u8) ?core.Role {
        return optional_enum(core.Role, value);
    }

    pub fn read_kind(self: *const Record) ?core.Read {
        return optional_enum(core.Read, self.sample_kind);
    }

    pub fn stop(self: *const Record) ?core.Stop {
        return optional_enum(core.Stop, self.stop_producer);
    }

    pub fn tx_status(self: *const Record) ?Radio.TxStatus {
        return optional_enum(Radio.TxStatus, self.tx.status);
    }

    pub fn measurement_operation(self: *const Record) ?Operation {
        if (self.measurement.context == .none) return null;
        return code_enum(Operation, self.measurement.operation);
    }

    /// The TX part's raw header bytes: up to three, fewer for a shorter frame.
    pub fn tx_header_bytes(self: *const Record) []const u8 {
        return self.tx.header[0..@min(self.tx.length, 3)];
    }

    /// The RX part's raw header bytes, none without a header source.
    pub fn rx_header_bytes(self: *const Record) []const u8 {
        if (self.rx.header_source == .none) return &.{};
        return self.rx.header[0..@min(self.rx.length, 3)];
    }

    pub fn tx_header(self: *const Record) Header {
        return decode_header(self.tx_header_bytes());
    }

    pub fn rx_header(self: *const Record) Header {
        return decode_header(self.rx_header_bytes());
    }

    pub fn call(self: *const Record) ?std.meta.Tag(core.Call) {
        const value = @backingInt(self.origin);
        if (value < Origin.call_base) return null;
        return code_enum(std.meta.Tag(core.Call), value - Origin.call_base);
    }

    /// The coexistence ACK abort delta of the run's first settlement fault
    /// (`Diagnostics.fault_abort`), kept only when this record, the run's
    /// first fault, is that settlement fault. A first fault raised outside
    /// settlement has no delta: the run's first settlement fault came later.
    pub fn settlement_abort_delta(self: *const Record, first_settlement: ?u16) ?u16 {
        return if (self.flags.in_settlement) first_settlement else null;
    }

    /// The decoded record, for a log line: `{f}`.
    pub fn format(self: Record, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("site={s} reason={s} batch={d} later={d} origin={s}", .{
            name(self.site), name(self.fault_reason()), self.batch, self.later, self.origin_name(),
        });
        try w.print(" phase={s} entry={s} mode={s} close={s} retiring={s} arm={d} now={d} channel={d}", .{
            name(self.capture_phase()),    name(self.settlement_entry_phase()), name(self.settlement_mode()),
            name(self.settlement_close()), name(self.retiring_stop()),          self.arm,
            self.now,                      self.channel,
        });
        try w.print(" flags=0x{x} check={s}@{d} terminal={s}@{d}/{d} continuation={s}", .{
            @as(u16, @bitCast(self.flags)),     name(role(self.check_role)), self.check_target,
            name(role(self.terminal_role)),     self.terminal_target,        self.terminal_generation,
            name(role(self.continuation_role)),
        });
        try w.print(" stop={s} stop_flags=0x{x} stop_target={d}", .{
            name(self.stop()), @as(u8, @bitCast(self.stop_flags)), self.stop_target,
        });
        try w.print(" sample={s} age={d} process={x} events={x} rx={x}/{d} tx={x}/{d}/{d} routed={x}", .{
            name(self.read_kind()),  self.sample_age_us, self.mac[0], self.mac[1],
            self.mac[2],             self.rx_reason,     self.mac[3], self.tx_reason,
            self.tx_security_reason, self.routed,
        });
        const tx_decoded = self.tx_header();
        try w.print(" tx={s} arm={d} age={d} ch={d} phase={s} status={s} attempts={d} flags=0x{x} len={d} hdr={x} fc={?x} seq={?d}", .{
            name(self.tx.context),    self.tx.arm,         self.tx.age_us,                   self.tx.channel, name(code_enum(core.Phase, self.tx.phase)),
            name(self.tx_status()),   self.tx.attempts,    @as(u8, @bitCast(self.tx.flags)), self.tx.length,  self.tx_header_bytes(),
            tx_decoded.frame_control, tx_decoded.sequence,
        });
        const rx_decoded = self.rx_header();
        try w.print(" rx={s} arm={d} age={d} ch={d} phase={s} flags=0x{x} source={s} len={d} hdr={x} fc={?x} seq={?d}", .{
            name(self.rx.context),                      self.rx.arm,                      self.rx.age_us,              self.rx.channel,
            name(code_enum(core.Phase, self.rx.phase)), @as(u8, @bitCast(self.rx.flags)), name(self.rx.header_source), self.rx.length,
            self.rx_header_bytes(),                     rx_decoded.frame_control,         rx_decoded.sequence,
        });
        try w.print(" measurement={s} arm={d} ch={d} operation={s}", .{
            name(self.measurement.context), self.measurement.arm, self.measurement.channel, name(self.measurement_operation()),
        });
    }

    fn origin_name(self: *const Record) []const u8 {
        if (self.call()) |tag| return @tagName(tag);
        return std.enums.tagName(Origin, self.origin) orelse "?";
    }
};

/// A decoded code's name: `-` for none and `?` for a value no enum names.
fn name(value: anytype) []const u8 {
    const T = @TypeOf(value);
    if (@typeInfo(T) == .optional) return if (value) |v| name(v) else "-";
    return std.enums.tagName(T, value) orelse "?";
}

comptime {
    std.debug.assert(@sizeOf(TxPart) == 20 and @offsetOf(TxPart, "header") == 15);
    std.debug.assert(@sizeOf(RxPart) == 20 and @offsetOf(RxPart, "header") == 15);
    std.debug.assert(@sizeOf(MeasurementPart) == 8);
    std.debug.assert(@sizeOf(Record) == 136);
    for (.{
        .{ "now", 0 },                  .{ "check_target", 8 },    .{ "terminal_target", 16 },
        .{ "stop_target", 24 },         .{ "arm", 32 },            .{ "terminal_generation", 36 },
        .{ "batch", 40 },               .{ "sample_age_us", 44 },  .{ "mac", 48 },
        .{ "tx", 64 },                  .{ "rx", 84 },             .{ "measurement", 104 },
        .{ "routed", 112 },             .{ "flags", 114 },         .{ "site", 116 },
        .{ "reason", 117 },             .{ "phase", 118 },         .{ "entry_phase", 119 },
        .{ "mode", 120 },               .{ "close", 121 },         .{ "retiring", 122 },
        .{ "origin", 123 },             .{ "terminal_role", 124 }, .{ "continuation_role", 125 },
        .{ "check_role", 126 },         .{ "rx_reason", 127 },     .{ "tx_reason", 128 },
        .{ "tx_security_reason", 129 }, .{ "sample_kind", 130 },   .{ "stop_producer", 131 },
        .{ "stop_flags", 132 },         .{ "channel", 133 },       .{ "later", 134 },
        .{ "reserved", 135 },
    }) |field| std.debug.assert(@offsetOf(Record, field[0]) == field[1]);
}

/// The record and the batches lost since the last take.
pub const Taken = struct {
    record: ?Record,
    lost: u32,
};

/// Root decl `esp_ieee802154_fault_record_cost`, when true, adds the per-frame
/// cost counters of the cost table to an opt-in image (docs/design/
/// esp-ieee802154.md, Cost and opt-in). Host tests always count.
pub const measuring = enabled and if (builtin.is_test)
    true
else if (@hasDecl(@import("root"), "esp_ieee802154_fault_record_cost"))
    @import("root").esp_ieee802154_fault_record_cost
else
    false;

/// The reducer work the cost table measures, one counter each.
pub const CostSpan = enum(u8) {
    /// The settlement context and settled sample copied at settlement entry.
    settlement_copy,
    snapshot_tx,
    snapshot_rx,
    snapshot_measurement,
    capture,
};

/// MPCCR cycles spent in one span: how often it ran, its longest run and the
/// saturating sum. The counts are only meaningful while the caller has cycle
/// counting enabled (ESP32-H2 TRM v1.2 §1.5.2, MPCER/MPCMR/MPCCR; the C6 HP
/// CPU has the same counter, as `selftest_c6_core.zig` uses it).
pub const Span = struct {
    count: u32 = 0,
    max: u32 = 0,
    total: u32 = 0,

    pub fn add(self: *Span, spent: u32) linksection(".iram1.esp154") void {
        self.count +%= 1;
        self.max = @max(self.max, spent);
        self.total +|= spent;
    }
};

pub const Cost = struct {
    spans: [@typeInfo(CostSpan).@"enum".field_names.len]Span = @splat(.{}),

    pub fn span(self: *const Cost, which: CostSpan) Span {
        return self.spans[@backingInt(which)];
    }

    pub fn format(self: Cost, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.spans, @typeInfo(CostSpan).@"enum".field_names, 0..) |entry, field, i| {
            if (i != 0) try w.writeByte(' ');
            try w.print("{s}={d}/{d}/{d}", .{ field, entry.count, entry.max, entry.total });
        }
    }
};

/// Host tests advance this by one per read, so each measured span costs one.
pub var host_cycles: u32 = 0;

/// The HP CPU's cycle counter, or the host's stand-in.
pub inline fn cycles() u32 {
    if (builtin.is_test) {
        host_cycles +%= 1;
        return host_cycles;
    }
    return @import("microzig").cpu.csr.mpccr.read_raw();
}

pub inline fn code(value: anytype) u8 {
    return @backingInt(value);
}

pub inline fn optional_code(value: anytype) u8 {
    return if (value) |v| @as(u8, @backingInt(v)) + 1 else 0;
}

fn code_enum(comptime E: type, value: u8) ?E {
    inline for (@typeInfo(E).@"enum".field_values, @typeInfo(E).@"enum".field_names) |v, field| {
        if (v == value) return @field(E, field);
    }
    return null;
}

fn optional_enum(comptime E: type, value: u8) ?E {
    if (value == 0) return null;
    return code_enum(E, value - 1);
}

pub const Header = struct {
    frame_control: ?u16 = null,
    sequence: ?u8 = null,
};

/// IEEE Std 802.15.4-2020 §7.2.2: the frame version is frame control bits
/// 12–13. Versions 0 and 1 always carry a sequence number, version 2 unless
/// sequence number suppression (bit 8) is set, and version 3 is reserved.
/// The rule holds for frame types 0 to 4 (bits 0–2). Types 5 to 7,
/// multipurpose, fragment and extended (§7.3), lay out frame control
/// differently, so they decode to the first two raw bytes and no sequence.
pub fn decode_header(bytes: []const u8) Header {
    if (bytes.len < 2) return .{};
    const fc = std.mem.readInt(u16, bytes[0..2], .little);
    if (bytes.len < 3 or @as(u3, @truncate(fc)) >= 5) return .{ .frame_control = fc };
    const sequence: ?u8 = switch (@as(u2, @truncate(fc >> 12))) {
        0, 1 => bytes[2],
        2 => if (fc & (1 << 8) != 0) null else bytes[2],
        3 => null,
    };
    return .{ .frame_control = fc, .sequence = sequence };
}

test "fault_record/header_decode" {
    const expect = std.testing.expectEqual;
    try expect(Header{}, decode_header(&.{}));
    try expect(Header{}, decode_header(&.{0x41}));
    try expect(Header{ .frame_control = 0x8841 }, decode_header(&.{ 0x41, 0x88 }));
    // Version 0 and 1 carry a sequence number even with bit 8 set.
    try expect(Header{ .frame_control = 0x0141, .sequence = 7 }, decode_header(&.{ 0x41, 0x01, 7 }));
    try expect(Header{ .frame_control = 0x1141, .sequence = 7 }, decode_header(&.{ 0x41, 0x11, 7 }));
    try expect(Header{ .frame_control = 0x2041, .sequence = 7 }, decode_header(&.{ 0x41, 0x20, 7 }));
    try expect(Header{ .frame_control = 0x2141 }, decode_header(&.{ 0x41, 0x21, 7 }));
    try expect(Header{ .frame_control = 0x3041 }, decode_header(&.{ 0x41, 0x30, 7 }));
    // Frame types 0 to 4 take the sequence rule; 5 to 7 lay out frame
    // control differently and decode to no sequence number.
    for ([_]u8{ 0x40, 0x41, 0x42, 0x43, 0x44 }) |low| {
        try expect(Header{ .frame_control = @as(u16, 0x0800) | low, .sequence = 7 }, decode_header(&.{ low, 0x08, 7 }));
    }
    for ([_]u8{ 0x45, 0x46, 0x47 }) |low| {
        try expect(Header{ .frame_control = @as(u16, 0x0800) | low }, decode_header(&.{ low, 0x08, 7 }));
    }
}

test "fault_record/format prints the raw header bytes" {
    var record = std.mem.zeroes(Record);
    // A multipurpose frame: no sequence number decoded, the raw bytes kept.
    record.tx = .{ .context = .ended, .length = 3, .header = .{ 0x45, 0x08, 7 } };
    record.rx = .{ .context = .ended, .header_source = .saved, .length = 2, .header = .{ 0x41, 0x88, 0 } };
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{record});
    const text = w.buffered();
    for ([_][]const u8{ "hdr=450807 ", "fc=845 seq=null ", "hdr=4188 " }) |part| {
        if (std.mem.indexOf(u8, text, part) == null) {
            std.debug.print("missing {s} in {s}\n", .{ part, text });
            return error.TestExpectedEqual;
        }
    }
}

test "fault_record/record_codes" {
    var record = std.mem.zeroes(Record);
    record.mode = optional_code(@as(?core.Settlement, .uncertain));
    record.phase = code(core.Phase.W);
    record.origin = Origin.call(.tx);
    record.tx = .{ .context = .ended, .status = optional_code(@as(?Radio.TxStatus, .no_ack)), .length = 2, .header = .{ 0x41, 0x88, 9 } };
    try std.testing.expectEqual(core.Settlement.uncertain, record.settlement_mode().?);
    try std.testing.expectEqual(core.Phase.W, record.capture_phase().?);
    try std.testing.expectEqual(std.meta.Tag(core.Call).tx, record.call().?);
    try std.testing.expectEqual(Radio.TxStatus.no_ack, record.tx_status().?);
    // A length below three keeps only the bytes the frame has.
    try std.testing.expectEqual(Header{ .frame_control = 0x8841 }, record.tx_header());
    try std.testing.expectEqual(@as(?core.Close, null), record.settlement_close());
}

test "fault_record/abort delta only beside a settlement fault" {
    var record = std.mem.zeroes(Record);
    record.site = .terminal_watchdog;
    // Raised outside settlement: the first settlement fault came later.
    try std.testing.expectEqual(@as(?u16, null), record.settlement_abort_delta(7));
    record.flags.in_settlement = true;
    try std.testing.expectEqual(@as(?u16, 7), record.settlement_abort_delta(7));
    try std.testing.expectEqual(@as(?u16, null), record.settlement_abort_delta(null));
}

test "fault_record/format decodes codes and marks unknown ones" {
    var record = std.mem.zeroes(Record);
    record.site = .stop_unverified;
    record.reason = code(Radio.FaultReason.radio_timeout);
    record.phase = code(core.Phase.I);
    record.entry_phase = code(core.Phase.W);
    record.origin = Origin.call(.sleep);
    record.check_role = optional_code(@as(?core.Role, .stop));
    record.tx = .{ .context = .ended, .channel = 15, .length = 7, .header = .{ 0x21, 0x08, 9 } };
    record.rx.context = @fromBackingInt(9);
    var buffer: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{record});
    const text = w.buffered();
    for ([_][]const u8{
        "site=stop_unverified ", "reason=radio_timeout ", "origin=sleep ", "phase=I ", "entry=W ",
        "check=stop@0 ",         "tx=ended ",             "ch=15 ",        "seq=9 ",   "rx=? ",
        "measurement=none ",
    }) |part| {
        if (std.mem.indexOf(u8, text, part) == null) {
            std.debug.print("missing {s} in {s}\n", .{ part, text });
            return error.TestExpectedEqual;
        }
    }
}
