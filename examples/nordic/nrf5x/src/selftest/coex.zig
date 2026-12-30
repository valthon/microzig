//! Flash xiao_nrf52840_sense_selftest_coex.uf2 on the XIAO nRF52840 Sense.
//! Flash esp32_h2_coex_154_peer on the ESP32-H2 and
//! xiao_esp32_c6_coex_ble_central on the XIAO ESP32-C6 using the ESP bench
//! flash flow. Power the peers first, then reset the DUT. No inter-board wiring
//! or console input is needed. Capture DUT USB CDC and peer USB Serial/JTAG.
//! The DUT sweeps at runtime, then runs a continuous one-hour C soak. Allow
//! about 70 minutes including setup. A fresh COEX_BOOT during measurement, or
//! no COEX_VERDICT by then, means the run failed to complete. The report repeats
//! over CDC after completion. COEX_REPLAY carries the original boot fields and
//! identifies a copy of the same run for late readers. Send uf2 followed by CR
//! or LF to enter the bootloader. The recovery watchdog returns to the
//! bootloader if CDC never configures. After enumeration, the report survives
//! USB disconnects and is available when CDC reconnects.
//!
//! COEX_WINDOW is one whitespace-separated key=value line per window. A is
//! 802.15.4 only, B is BLE only, C is both. ADV and SCAN are T5 cells;
//! SOAK is T8. The mode, cycle, interval, scan, RX, priority, HFCLK, and
//! deadline fields identify the runtime cell. Zero elapsed_us with
//! ble_coverage=fail means setup never produced a subscribed connection.
//! BLE windows require the same subscribed link through the whole span.
//!
//! T3 uses peer_tx/peer_acked/dut_rx for H2 to DUT and peer_rx for DUT to
//! H2. peer_rx_coverage=in_window uses the first and last in-window H2
//! samples. Compare its delivery with sampled_dut_air and sampled_acked,
//! allowing boundary skew. H2 serializes completed TX and ACK totals in
//! the next frame, so the incoming counts cover [first sample, last sample).
//! peer_window_* and peer_sample_* use the DUT radio clock and RX SFD
//! timestamps. Both boundary ages and the largest gap between samples
//! must be at most 10% of that window for full coverage. Sparse samples
//! give inconclusive traffic coverage. Outside SCAN, an insufficient
//! window checks peer_live_after with BLE stopped. An empty check fails
//! peer_154 only with 500 ms of confirmed RX airtime (peer_listened_after_us).
//! Scan probes report independent results.
//! peer_coverage=bracketed uses H2 counter
//! reads with RX temporarily enabled before and after an RX-idle-off
//! window. peer_bracket_* timestamps and ages are boot-clock observations
//! of the counter reads. No DUT TX is offered during those reads. Incoming
//! delivery metrics in that cell are na. A missing sample pair also prints na.
//! dut_tx balances against acked, no_ack, channel_access_failure and
//! tx_cancelled. slot_cancelled counts MPSL slot cancellations. tx_other
//! is an unexpected terminal. tx_refused counts offers
//! whose admission budget expired. cell_error_N=phase:error:count records
//! cell errors and retried refusals. invalid=true means the cell failed;
//! recovery drains radio work and the next cell retries initialization.
//! RTT is a fallback when a boot failure prevents USB CDC from starting.
//! ble_sent is handed to the controller. ble_acked is the C6's cumulative
//! application receipts observed before the window ends and can lag the
//! last notification. ble_receipt_age_us and ble_receipt_longest_gap_us
//! use the DUT observation clock, including the start and end gaps. A gap
//! over 2 s or missing receipt evidence makes ble_delivery inconclusive.
//! The DUT checks actual interval from HCI and retains any mismatch. The
//! C6 logs each interval change and its cumulative count. reason_XX counts
//! unsolicited disconnects through the boundary drain. Only a matching
//! submitted local teardown is excluded from ble_disconnects (0x16, or 0x22
//! once the controller has accepted the Disconnect).
//!
//! T6 max_rx, rx_aborted and acks_withheld record cutoff evidence during
//! max-length AR-set traffic. Blocking results lack BLE-overlap timestamps.
//! A successful RSSI read after Busy does not establish a deferred intent.
//! The generic notify hook lacks operation identity, including around the
//! TIMER4 cutoff. A *_terminal field reports the probe result, or none
//! when no terminal was seen. A *_timeout_terminal field records an inconclusive
//! probe budget expiry and the terminal seen during reconciliation, or
//! none when no terminal was available. Full-scan observations use TX SFD capture on the
//! radio clock. scan_tx_observed_us and high_observed_us are upper bounds
//! from admission, and scan_tx_since_sfd_us is an upper bound from the last
//! SFD. A scan_defer verdict requires an observed deferral expiry.
//! disable_ok and deinit_ok record lifecycle calls. lifecycle_scan_active
//! confirms the attempt began before scan stopped. The slot phase is unavailable.
//! T7 reports coex_stats under their driver names. Null extrema print as
//! na. h1_ticks_gt1 is the START timer observation and h10_failures counts
//! CHEN/SHORTS/BITMODE mismatches. longest_radio_end_service_us is a
//! partial H8 measurement taken before ACK extension and arm. T8 uses
//! elapsed_us, ble_coverage and peer_coverage.
//! COEX_BOOT reports reset_reason accumulated across the recovery boot,
//! boot_reset_reason for the current boot and the retained interruption
//! marker. An operator stop reports an interrupted prior run. An unexpected
//! restart or a watchdog or lockup reset fails the interrupted measurement.
//! Watchdog and lockup causes survive the UF2 fallback.
//!
//! COEX_VERDICT lists passed, failures and not_exercised. PASS requires
//! full BLE coverage and zero disconnects in every C and SOAK window and
//! no failed criterion. The not_exercised list includes inconclusive and
//! partially exercised criteria. Loss rates have no numeric loss threshold.
//! T4 uses -Dcoex-154-only=true -Dexample=selftest_coex to build the matched
//! IEEE 802.15.4-only traffic image. Compare its A windows with the dual-radio A windows. T5 S_idle and
//! T_req_max are fixed and T_escalate follows T_defer / 2. T6 cannot force
//! RX/ACK cutoff, observe the slot phase at lifecycle or TX admission,
//! order individual H2/H3 signals or requests, or guarantee full-scan
//! starvation. H6 therefore remains inconclusive. T7 cannot sweep the
//! margin, retain OVERSTAYED across reset or isolate power-cycle, RADIO
//! entry or pre-START mask time. T8 cannot attribute a reset to a specific
//! controller assert or OVERSTAYED.
const std = @import("std");
const microzig = @import("microzig");
const console = @import("cdc_console");
const hal = microzig.hal;
const cpu = microzig.cpu;
const board = microzig.board;
const usb = microzig.core.usb;
const Radio = microzig.drivers.base.IEEE802154_Radio;
const Transport = microzig.drivers.base.HCI_Transport;
const Host = microzig.drivers.ble.host.Host;
const evidence = @import("coex_evidence.zig");
const fpu_context = @import("fpu_context.zig");
const Outcome = evidence.Outcome;
const Config = hal.ieee802154.Config;
const Stats = hal.ieee802154.CoexStats;
const ieee802154_only = @import("coex_options").ieee802154_only;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .ble = !ieee802154_only, .ieee802154 = true },
    .interrupts = .{ .TIMER4 = .{ .c = timeout_interrupt } },
};

comptime {
    microzig.export_startup();
}

pub fn init() void {
    // Snapshot RESETREAS before the board helper clears it and may enter UF2.
    // The bootloader round-trip leaves the DUT's reserved breadcrumb words
    // below application RAM (XIAO target in the nrf5x port build.zig).
    const marker: evidence.RunMarker = switch (board.breadcrumb.*) {
        board.breadcrumb_magic | legacy_running_stage => .legacy,
        board.breadcrumb_magic | stopped_stage => .stopped,
        board.breadcrumb_magic | waiting_stage => .waiting,
        board.breadcrumb_magic | reported_stage => .reported,
        board.breadcrumb_magic | running_stage => .running,
        else => .none,
    };
    const boot_reason = hal.power.reset_reason();
    const boot_raw: u32 = @bitCast(boot_reason);
    const saved = evidence.boot_reset(boot_raw, if (marker == .none) 0 else retained_reset.*, marker);
    retained_reset.* = saved.reason;
    if (marker != .running) board.mark(waiting_stage);
    _ = board.arm_bootloader_fallback(20_000);

    if (saved.unexpected) failures.insert(.reset);
    report.boot = .{
        .reason = saved.reason,
        .boot_reason = boot_raw,
        .interrupted = saved.interrupted,
        .unexpected = saved.unexpected,
    };
    report.push(.boot);
    hal.init();
    board.init();
}

// Older images wrote the same marker for operator stops and unexpected resets.
const legacy_running_stage = 0xC0E1;
const stopped_stage = 0xC0E2;
const running_stage = 0xC0E3;
const waiting_stage = 0xC0E4;
const reported_stage = 0xC0E5;
// Second word of the eight bytes reserved for the board breadcrumb.
const retained_reset: *volatile u32 = @ptrFromInt(0x2000000c);
const channel = 25;
const window_us: u64 = 8_000_000;
const soak_us: u64 = 3_600_000_000;
const Mode = enum { A, B, C, ADV, SCAN, SOAK };
const Intervals = [_]struct { name: []const u8, units: u16 }{
    .{ .name = "MZ-NRF-6", .units = 6 },
    .{ .name = "MZ-NRF-24", .units = 24 },
    .{ .name = "MZ-NRF-80", .units = 80 },
};
const Cell = struct {
    mode: Mode,
    cycle: u8 = 0,
    link: u8 = 1,
    scan_units: u16 = 0,
    rx_idle: bool = true,
    priority: hal.ieee802154.CoexPriority = .ble_first,
    hfclk: hal.ieee802154.CoexHfclk = .xtal_guaranteed,
    defer_us: u32 = 100_000,
    probes: bool = false,
    direct_deinit: bool = false,

    fn connected(self: Cell) bool {
        return switch (self.mode) {
            .B, .C, .SOAK => true,
            else => false,
        };
    }
};

const Totals = struct {
    timestamp_us: u64,
    ack_sent: bool,
    peer_tx: u32,
    peer_acked: u32,
    peer_rx: u32,
    dut_air: u32,
    dut_acked: u32,
};
const Phase = enum {
    mpsl_init,
    usb_init,
    sdc_enable,
    ble_reinit,
    ble_start,
    ble_subscribe,
    radio_reinit,
    radio_init,
    radio_enable,
    radio_receive,
    peer_before_receive,
    peer_before_poll,
    peer_before_sleep,
    peer_after_receive,
    peer_after_poll,
    peer_after_sleep,
    scan_tx,
    rssi_scan,
    rssi_connected,
    rssi_50ms,
    blocking_tx,
    ed,
    cca,
    notify_setup,
    notify_tx,
    notify_ed,
    notify_rssi,
    probe_stop,
    receive_restore,
    traffic,
    traffic_tx,
    traffic_ble,
    ble_boundary,
    ble_stop,
    radio_retire,
    cleanup_ble,
    cleanup_radio,
};
const CellError = struct { source: Phase, err: anyerror, count: u32 = 1 };

const Window = struct {
    phase: Phase = .mpsl_init,
    errors: [32]CellError = undefined,
    error_count: usize = 0,
    errors_omitted: u32 = 0,
    invalid: bool = false,
    started_us: ?u64 = null,
    measured_us: ?u64 = null,
    stats: Stats = .{},
    ble_started: bool = false,
    first: ?Totals = null,
    last: Totals = undefined,
    peer_samples: u32 = 0,
    peer_span: ?evidence.PeerSpan = null,
    peer_sealed: bool = false,
    settling_rx: bool = false,
    peer_boundary_uncertain: bool = false,
    peer_max_gap_us: u64 = 0,
    peer_counter_discontinuity: bool = false,
    dut_rx: u32 = 0,
    dut_rx_ack_sent: u32 = 0,
    max_rx: u32 = 0,
    dut_tx: u32 = 0,
    tx_refused: u32 = 0,
    dut_air: u32 = 0,
    acked: u32 = 0,
    no_ack: u32 = 0,
    channel_access_failure: u32 = 0,
    tx_other: u32 = 0,
    tx_cancelled: u32 = 0,
    probe_terminals: std.EnumArray(ProbeName, ?[]const u8) = .initFill(null),
    probe_timeouts: std.EnumArray(ProbeName, ?[]const u8) = .initFill(null),
    ble_sent: u32 = 0,
    ble_acked: u32 = 0,
    ble_last: u32 = 0,
    ble_peer_count: u32 = 0,
    ble_span: ?evidence.PeerSpan = null,
    ble_receipts: evidence.ReceiptFreshness = .{},
    ble_start_epoch: ?u32 = null,
    ble_coverage: Outcome = .inconclusive,
    ble_unsubscribed: bool = false,
    unexpected_link: bool = false,
    peer_bracket_expected: bool = false,
    peer_live_after: ?bool = null,
    peer_listened_after_us: ?u64 = null,
    peer_rx_bracketed: ?u32 = null,
    peer_bracket_before_us: ?u64 = null,
    peer_bracket_after_us: ?u64 = null,
    peer_bracket_start_age_us: ?u64 = null,
    peer_bracket_end_age_us: ?u64 = null,
    interval_us: u32 = 0,
    interval_mismatch: bool = false,
    interval_changes: u32 = 0,
    disconnects: u32 = 0,
    reasons: [256]u16 = @splat(0),
    faults: u32 = 0,
    fault_reason: ?Radio.FaultReason = null,
    blocking_tx_status: ?Radio.TxStatus = null,
    ed_aborted: bool = false,
    cca_aborted: bool = false,
    ed_dbm: ?i8 = null,
    cca_clear: ?bool = null,
    rssi_busy: u32 = 0,
    rssi_rx_not_ready: u32 = 0,
    rssi_values: u32 = 0,
    rssi_timeouts: u32 = 0,
    rssi_connected: Outcome = .inconclusive,
    rssi_scan: Outcome = .inconclusive,
    rssi_50ms: Outcome = .inconclusive,
    notify_tx: Outcome = .inconclusive,
    notify_ed: Outcome = .inconclusive,
    notify_rssi: Outcome = .inconclusive,
    notify_wakes: u32 = 0,
    notify_probes_armed: u8 = 0,
    scan_tx_observed_us: ?u64 = null,
    scan_tx_since_sfd_us: ?u64 = null,
    scan_tx_outcome: ?Radio.TxStatus = null,
    scan_defer: Outcome = .inconclusive,
    high_observed_us: ?u64 = null,
    scan_expired: bool = false,
    scan_tx_air: u32 = 0,
    disable_ok: bool = false,
    deinit_ok: bool = false,
    lifecycle_scan_active: bool = false,
    ended_tx: bool = false,
    last_sfd_us: ?u64 = null,

    fn note(self: *Window, err: anyerror) void {
        for (self.errors[0..self.error_count]) |*entry| {
            if (entry.source == self.phase and entry.err == err) {
                entry.count +|= 1;
                return;
            }
        }
        if (self.error_count == self.errors.len) {
            self.errors_omitted +|= 1;
            return;
        }
        self.errors[self.error_count] = .{ .source = self.phase, .err = err };
        self.error_count += 1;
    }

    fn event(context: ?*anyopaque, ev: Radio.Event) void {
        const self: *Window = @ptrCast(@alignCast(context.?));
        switch (ev) {
            .rx => |rx| {
                if (self.peer_sealed or rx.bytes.len < 25 or
                    !std.mem.eql(u8, rx.bytes[3..13], "\x34\x12\x01\x00\x03\x00CXH3"))
                    return;
                const timestamp_us = rx.timestamp_us orelse return;
                if (self.peer_span) |span| {
                    if (!span.contains(timestamp_us)) return;
                }
                const tx = std.mem.readInt(u32, rx.bytes[13..17], .little);
                if (rx.bytes[2] != @as(u8, @truncate(tx +% 1))) return;
                const sample: Totals = .{
                    .timestamp_us = timestamp_us,
                    .ack_sent = rx.ack_sent,
                    .peer_tx = tx,
                    .peer_acked = std.mem.readInt(u32, rx.bytes[17..21], .little),
                    .peer_rx = std.mem.readInt(u32, rx.bytes[21..25], .little),
                    .dut_air = self.dut_air,
                    .dut_acked = self.acked,
                };
                if (self.first == null) {
                    self.first = sample;
                } else {
                    const advance = sample.peer_tx -% self.last.peer_tx;
                    if (advance == 0) return;
                    if (advance > std.math.maxInt(i32) or sample.peer_rx -% self.last.peer_rx > std.math.maxInt(i32) or
                        sample.peer_acked -% self.last.peer_acked > advance)
                        self.peer_counter_discontinuity = true;
                    if (timestamp_us <= self.last.timestamp_us) self.peer_counter_discontinuity = true;
                    self.peer_max_gap_us = @max(self.peer_max_gap_us, timestamp_us -| self.last.timestamp_us);
                    // H2 has completed through the frame before this sample.
                    // Count the previous received frame in that same span.
                    self.dut_rx += 1;
                    self.dut_rx_ack_sent += @intFromBool(self.last.ack_sent);
                }
                self.last = sample;
                self.peer_samples += 1;
                self.max_rx += @intFromBool(rx.bytes.len == Radio.max_frame_len);
            },
            .tx_started => |tx| {
                self.dut_air += 1;
                self.last_sfd_us = tx.timestamp_us;
            },
            .rx_error => |err| {
                if (err == .aborted and self.settling_rx) self.peer_boundary_uncertain = true;
            },
            .tx_done => |done| self.terminal(done.status),
            .energy_scan_failed => |err| note_current(err),
            .cca_done => |result| {
                if (result) |_| {} else |err| note_current(err);
            },
            .fault => |fault| {
                note_current(error.RadioFault);
                self.faults += 1;
                self.fault_reason = fault.reason;
            },
            else => {},
        }
    }

    fn terminal(self: *Window, status: Radio.TxStatus) void {
        self.ended_tx = true;
        switch (status) {
            .acked => self.acked += 1,
            .no_ack => self.no_ack += 1,
            .channel_access_failure => self.channel_access_failure += 1,
            .aborted => self.tx_cancelled += 1,
            else => self.tx_other += 1,
        }
    }
};

const Criterion = enum {
    nvic,
    fpu_context,
    peer_154,
    ble_coverage,
    ble_delivery,
    ble_interval,
    ble_disconnect,
    radio_fault,
    cell_error,
    tx_terminal,
    h1,
    h10,
    mask_hold,
    h8_ack_arm,
    margin_slack,
    timer_signals,
    soak,
    reset,
    report,
    blocking_tx,
    ed,
    cca,
    rssi_connected,
    rssi_scan,
    rssi_50ms,
    notify_tx,
    notify_ed,
    notify_rssi,
    scan_defer,
    rx_cutoff_observed,
    ack_cutoff_observed,
    disable_granted,
    deinit_granted,
    h2_h3_signal_order,
    h6,
    standalone_baselines,
    margin_floor,
};
const CriterionSet = std.EnumSet(Criterion);
var failures: CriterionSet = .{};
var exercised: CriterionSet = .{};
var inconclusive: CriterionSet = .{};
/// Nordic does not document whether its interrupt handlers use the FPU.
var fpu_canary: fpu_context.Canary = .{};

fn record(criterion: Criterion, outcome: Outcome) void {
    switch (outcome) {
        .pass => exercised.insert(criterion),
        .fail => failures.insert(criterion),
        .inconclusive => inconclusive.insert(criterion),
    }
}

var ble: if (ieee802154_only) void else hal.ble.Ble = if (ieee802154_only) {} else .{};
var transport: Transport = undefined;
var host: Host = undefined;
var radio: hal.ieee802154.Radio = undefined;
var active: ?*Window = null;
var current_window: ?*Window = null;
var mpsl_ready = false;
var controller_ready = false;
var host_created = false;
var host_ready = false;
var radio_open = false;
var usb_ready = false;
var usb_enumerated = false;
var expected_interval: u16 = 0;
var hci_interval: ?struct { handle: u16, units: u16 } = null;
var teardown: ?evidence.Teardown = null;
var scan_units: u16 = 0;
var h1_max_us: u32 = 0;

const USBD = hal.usbd.USBD;
var usb_device: USBD = undefined;
var usb_controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "coex",
    .device_capabilities = USBD.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Coex CDC", .itf_data_str = "Coex data" } },
)}) = .init;
const failure_rtt = cpu.rtt.RTT(.{
    .up_channels = &.{.{ .name = "Terminal", .buffer_size = 1024, .mode = .no_block_skip }},
    .exclusive_access = null,
    .linker_section = ".bss",
});
const window_count = count_windows();
const verdict_reserve = blk: {
    var size = "COEX_VERDICT FAIL failures=none not_exercised=none passed=none\r\n".len;
    for (std.meta.tags(Criterion)) |criterion| size += @tagName(criterion).len + 1;
    break :blk size;
};

const ReportEntry = union(enum) { boot, nvic, begin: usize, window: usize, verdict };
const Report = struct {
    // Store each complete window, including all optional fields and every
    // counter, at its native width. Replay formats the values without a
    // total text ceiling. Begin and window each use one entry, with one
    // entry apiece for boot, the one-time NVIC check and the verdict.
    windows: [window_count]struct { cell: Cell, result: Window } = undefined,
    entries: [2 * window_count + 3]ReportEntry = undefined,
    len: usize = 0,
    completed_windows: usize = 0,
    boot: evidence.BootReport = undefined,
    nvic: std.EnumArray(cpu.Interrupt, ?u8) = .initFill(null),
    nvic_ok: bool = false,
    verdict: [verdict_reserve]u8 = undefined,
    verdict_len: usize = 0,

    fn push(self: *Report, entry: ReportEntry) void {
        self.entries[self.len] = entry;
        self.len += 1;
    }

    fn render(self: *const Report, index: usize, out: *std.Io.Writer, replay: bool) void {
        switch (self.entries[index]) {
            .boot => self.boot.write(out, replay) catch {}, // The chunk can fill.
            .nvic => {
                for (std.meta.tags(cpu.Interrupt)) |irq| {
                    if (self.nvic.get(irq)) |priority|
                        print_report(out, "COEX_NVIC irq={t} priority={d}\r\n", .{ irq, priority });
                }
                print_report(out, "COEX_NVIC ok={}\r\n", .{self.nvic_ok});
            },
            .begin => |i| {
                const cell = self.windows[i].cell;
                print_report(out, "COEX_BEGIN mode={t} cycle={d} requested_interval_us={d}\r\n", .{
                    cell.mode, cell.cycle, requested_interval_us(cell),
                });
            },
            .window => |i| {
                const result = &self.windows[i].result;
                report_window(out, self.windows[i].cell, result, result.stats, result.measured_us orelse 0);
            },
            .verdict => out.writeAll(self.verdict[0..self.verdict_len]) catch {},
        }
    }
};

const ReportCursor = struct {
    entry: usize = 0,
    offset: usize = 0,
    sent: usize = 0,
    end: usize = 0,
    replay: bool = false,
    buffer: [512]u8 = undefined,

    fn rewind(self: *ReportCursor) void {
        // Keep the first header on an initial configuration. Once a pass has
        // started, every rewind (including a reconnect) copies the same boot.
        self.* = .{ .replay = self.replay or self.entry != 0 or self.offset != 0 };
    }

    fn next(self: *ReportCursor) []const u8 {
        while (self.sent == self.end and self.entry < report.len) {
            var chunk: evidence.ReportChunk = .{ .bytes = &self.buffer, .skip = self.offset };
            report.render(self.entry, &chunk.writer, self.replay);
            self.sent = 0;
            self.end = chunk.used;
            self.offset += chunk.used;
            if (chunk.used < self.buffer.len) {
                self.entry += 1;
                self.offset = 0;
            }
        }
        return self.buffer[self.sent..self.end];
    }
};

comptime {
    // Keep the full worst-case archive and both transport chunks within
    // the previous report's RAM budget on the nRF52840.
    if (@sizeOf(Report) + 2 * @sizeOf(ReportCursor) > 128 * 1024)
        @compileError("coexistence report exceeds its RAM budget");
}
var report: Report = .{};
var rtt_cursor: ReportCursor = .{};
var usb_cursor: ReportCursor = .{};
var lines: console.Lines = .{};
var replay_at: ?u64 = null;

fn clock_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

fn print_report(out: *std.Io.Writer, comptime format: []const u8, args: anytype) void {
    // The replay cursor resumes from the end of a full chunk.
    out.print(format, args) catch {};
}

fn service_console(completed: bool) void {
    if (!usb_ready) {
        const bytes = rtt_cursor.next();
        if (bytes.len != 0) rtt_cursor.sent += failure_rtt.write(0, bytes);
        return;
    }
    console.poll(&usb_device, &usb_controller);
    // Another configuration or terminal starts a fresh copy at byte zero.
    const current = console.identity(&usb_device, &usb_controller);
    if (!console.Identity.eql(console.Identity.from_key(lines.connection), current)) {
        lines.sync(console.Identity.key(current));
        usb_cursor.rewind();
        replay_at = null;
    }
    const serial = console.serial(&usb_device, &usb_controller);
    // Keep the current run alive through later USB reconfiguration or detach.
    usb_enumerated = usb_enumerated or serial != null;
    if (usb_enumerated) board.feed_bootloader_fallback();
    const cdc = serial orelse {
        usb_cursor.rewind();
        replay_at = null;
        return;
    };
    const now = clock_us();
    if (completed and replay_at != null and now >= replay_at.?) {
        usb_cursor.rewind();
        replay_at = null;
    }
    const bytes = usb_cursor.next();
    // A closed terminal takes and drops the report, which does not complete a copy.
    if (bytes.len != 0) {
        usb_cursor.sent += cdc.write(bytes);
    } else if (cdc.flush() and cdc.session().tx_idle and completed and replay_at == null and cdc.session().eligible()) {
        board.mark(reported_stage);
        retained_reset.* = evidence.reported_reset(report.boot.reason);
        replay_at = now + 2_000_000;
    }
    var input: [16]u8 = undefined;
    for (input[0..cdc.read(&input)]) |byte| {
        if (lines.push(byte)) |line| {
            if (std.mem.eql(u8, line, "uf2")) {
                if (!completed) board.mark(stopped_stage);
                board.reboot_to_bootloader();
            }
        }
    }
}

fn check_nvic() void {
    // nRF52840 PS v1.11, CPU/NVIC. The reserved lines follow coexistence
    // Design Decision 2 and the BLE controller's set_priorities.
    inline for (comptime std.meta.tags(cpu.Interrupt)) |irq| {
        if (@backingInt(irq) >= 0) {
            const priority = @backingInt(cpu.interrupt.get_priority(irq));
            const ok = switch (irq) {
                .RADIO, .TIMER0, .RTC0, .ECB => priority == 0,
                .TIMER3 => priority == 1,
                else => priority >= 2,
            };
            if (!ok) {
                failures.insert(.nvic);
                report.nvic.set(irq, priority);
            }
        }
    }
    record(.nvic, if (failures.contains(.nvic)) .fail else .pass);
    report.nvic_ok = !failures.contains(.nvic);
    report.push(.nvic);
}

pub fn main() void {
    failure_rtt.init();
    board.mark(running_stage);
    run();
    record(.fpu_context, checked(fpu_canary.passed()));
    record(.reset, checked(!failures.contains(.reset)));
    record(.report, checked(!failures.contains(.report)));
    if (exercised.contains(.h1) and h1_max_us <= 1) failures.insert(.h1);
    append_verdict();
    while (true) {
        if (!ieee802154_only) ble.service();
        service_console(true);
    }
}

fn append_verdict() void {
    const bytes = render_verdict(&report.verdict) catch fallback: {
        const fallback = "COEX_VERDICT FAIL failures=report not_exercised=na passed=na\r\n";
        @memcpy(report.verdict[0..fallback.len], fallback);
        break :fallback report.verdict[0..fallback.len];
    };
    report.verdict_len = bytes.len;
    report.push(.verdict);
}

fn render_verdict(buffer: []u8) std.Io.Writer.Error![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    try writer.print("COEX_VERDICT {s} failures=", .{if (failures.count() == 0) "PASS" else "FAIL"});
    try write_criteria(&writer, failures);
    const uncredited = exercised.complement().unionWith(inconclusive).intersectWith(failures.complement());
    try writer.writeAll(" not_exercised=");
    try write_criteria(&writer, uncredited);
    try writer.writeAll(" passed=");
    try write_criteria(&writer, exercised.intersectWith(uncredited.complement()).intersectWith(failures.complement()));
    try writer.writeAll("\r\n");
    return writer.buffered();
}

fn write_criteria(writer: *std.Io.Writer, criteria: CriterionSet) std.Io.Writer.Error!void {
    var iter = criteria.iterator();
    var delimiter: []const u8 = "";
    while (iter.next()) |criterion| {
        try writer.print("{s}{t}", .{ delimiter, criterion });
        delimiter = ",";
    }
    if (criteria.count() == 0) {
        try writer.writeAll("none");
    }
}

const observed = Transport.VTable{
    .send_command_fn = send_command,
    .send_acl_fn = send_acl,
    .receive_fn = receive_hci,
    .now_ms_fn = now_ms,
};

fn send_command(_: *anyopaque, bytes: []const u8) Transport.Error!void {
    // LE Set Scan Parameters, Bluetooth Core v6.2 Vol 4 Part E §7.8.10.
    // Keep Host.scan's sequencing/command credits. Only substitute the
    // interval/window for the three passive-scan duty cells.
    if (scan_units != 0 and bytes.len == 10 and bytes[0] == 0x0b and bytes[1] == 0x20) {
        var scan = bytes[0..10].*;
        scan[3] = 0;
        std.mem.writeInt(u16, scan[4..6], 96, .little);
        std.mem.writeInt(u16, scan[6..8], scan_units, .little);
        return transport.send_command(&scan);
    }
    try transport.send_command(bytes);
    // HCI Disconnect, Bluetooth Core v6.2 Vol 4 Part E §7.1.6.
    if (teardown) |*target| {
        if (bytes.len == 6 and bytes[0] == 0x06 and bytes[1] == 0x04 and
            std.mem.readInt(u16, bytes[3..5], .little) == target.handle)
            target.submitted = true;
    }
}

fn send_acl(_: *anyopaque, bytes: []const u8) Transport.Error!void {
    return transport.send_acl(bytes);
}

fn now_ms(_: *anyopaque) u64 {
    return transport.now_ms();
}

fn receive_hci(_: *anyopaque, timeout_ms: u32) Transport.Error!Transport.Packet {
    const packet = try transport.receive(timeout_ms);
    if (packet.kind != .event) return packet;
    const bytes = packet.data();
    observe_interval(bytes);
    if (teardown) |*target| target.observe_command_status(bytes);
    // Disconnection Complete, Bluetooth Core v6.2 Vol 4 Part E §7.7.5.
    if (bytes.len == 6 and bytes[0] == 5 and bytes[2] == 0 and
        host.connection == std.mem.readInt(u16, bytes[3..5], .little))
    {
        hci_interval = null;
        if (active) |w| {
            if (teardown) |target| {
                // The teardown's own local termination (Teardown.matches). A remote or
                // supervision loss can race the command for this link.
                if (target.matches(host.connection.?, host.connection_epoch, bytes[5]))
                    return packet;
            }
            w.disconnects += 1;
            w.reasons[bytes[5]] +|= 1;
            w.ble_peer_count = 0;
        }
    }
    return packet;
}

fn observe_interval(bytes: []const u8) void {
    // Bluetooth Core v6.2 Vol 4 Part E §7.7.65 (LE Meta Event).
    if (bytes.len < 6 or bytes[0] != 0x3e or bytes[1] != bytes.len - 2 or bytes[3] != 0) return;
    const handle = std.mem.readInt(u16, bytes[4..6], .little);
    const interval_offset: usize = switch (bytes[2]) {
        0x01 => if (bytes.len == 21 and bytes[6] == 1 and host.connection == null) 14 else return,
        0x0a => if (bytes.len == 33 and bytes[6] == 1 and host.connection == null) 26 else return,
        0x03 => if (bytes.len == 12 and host.connection == handle) 6 else return,
        else => return,
    };
    const units = std.mem.readInt(u16, bytes[interval_offset..][0..2], .little);
    hci_interval = .{ .handle = handle, .units = units };
    if (active) |w| {
        if (host.connection == handle) set_interval(w, units);
    }
}

fn set_interval(w: *Window, units: u16) void {
    const interval_us = @as(u32, units) * 1250;
    if (w.interval_us != 0 and w.interval_us != interval_us) w.interval_changes += 1;
    w.interval_us = interval_us;
    w.interval_mismatch = w.interval_mismatch or units != expected_interval;
}

fn att(_: *const Host, outgoing: bool, pdu: []const u8) void {
    const w = active orelse return;
    if (outgoing) {
        if (pdu.len == 7 and pdu[0] == 0x1b) w.ble_sent += 1;
        return;
    }
    // A valid unsubscribe can be followed by a subscribe in the same
    // queue drain. Retain the gap even if the final CCCD value is enabled.
    const gatt = microzig.drivers.ble.host.gatt;
    if (pdu.len == 5 and (pdu[0] == 0x12 or pdu[0] == 0x52) and
        std.mem.readInt(u16, pdu[1..3], .little) == gatt.cccd_handle and
        std.mem.readInt(u16, pdu[3..5], .little) == 0)
        w.ble_unsubscribed = true;
    if (pdu.len != 17 or pdu[0] != 0x52 or pdu[1] != microzig.drivers.ble.host.gatt.value_handle or
        pdu[2] != 0 or !std.mem.eql(u8, pdu[3..7], "C6RX")) return;
    const at = clock_us();
    const span = w.ble_span orelse return;
    if (!span.contains(at)) return;
    const received = std.mem.readInt(u32, pdu[9..13], .little);
    if (received <= w.ble_peer_count) return;
    w.ble_last = std.mem.readInt(u32, pdu[13..17], .little);
    w.ble_acked += received - w.ble_peer_count;
    w.ble_peer_count = received;
    w.ble_receipts.observe(span.start_us, at);
}

fn note_current(err: anyerror) void {
    if (current_window) |w| w.note(err);
}

fn poll_ble() !void {
    if (ieee802154_only) return;
    host.poll(0) catch |err| switch (err) {
        error.Timeout => {}, // Empty nonblocking HCI poll.
        error.Disconnected => note_current(err),
        else => return err,
    };
}

// A host pass consumes one packet. Keep the window attached until the
// controller queue and the teardown commands have both been reconciled.
fn drain_ble() !void {
    if (ieee802154_only) return;
    const limit = clock_us() + 500_000;
    while (clock_us() < limit) {
        host.poll(0) catch |err| switch (err) {
            error.Timeout => return,
            error.Disconnected => {
                note_current(err);
                continue;
            },
            else => return err,
        };
    }
    return error.HciQueueDidNotDrain;
}

fn subscribed() bool {
    return host.connection != null and host.server.?.subscribed;
}

fn start_ble(cell: Cell) !void {
    if (ieee802154_only) return;
    expected_interval = if (cell.connected()) Intervals[cell.link].units else 0;
    try drain_ble();
    if (host.connection != null) return error.LinkLeakedAcrossWindow;
    hci_interval = null;
    switch (cell.mode) {
        .A => {},
        .B, .C, .SOAK => try host.configure_advertising(Intervals[cell.link].name),
        .ADV => try host.advertise_nonconnectable(&.{ 2, 1, 6, 5, 9, 'c', 'o', 'e', 'x' }),
        .SCAN => {
            scan_units = cell.scan_units;
            defer scan_units = 0;
            try host.scan(true);
        },
    }
}

fn wait_subscribed() !bool {
    const limit = clock_us() + 8_000_000;
    var advertising = false;
    var epoch = host.connection_epoch;
    while (clock_us() < limit) {
        service_console(false);
        try drain_ble();
        if (subscribed()) return true;
        if (host.connection_epoch != epoch or host.connection != null) advertising = false;
        epoch = host.connection_epoch;
        if (host.connection == null and !advertising) {
            host.resume_advertising() catch |err| switch (err) {
                // Busy can mean a connection completed inside the command.
                error.Busy => {
                    note_current(err);
                    continue;
                },
                else => return err,
            };
            advertising = host.connection == null;
        }
    }
    return false;
}

fn stop_ble(cell: Cell) !void {
    if (ieee802154_only) return;
    try drain_ble();
    // Mode A never enabled advertising. SDC can reject a stop for an
    // advertising set that has not been configured.
    if (cell.mode == .A and host.connection == null) return;
    const limit = clock_us() + 500_000;
    switch (cell.mode) {
        .A, .B, .C, .SOAK, .ADV => while (true) {
            // Disable connectability first. Host can accept a racing
            // Connection Complete while the disable is in flight.
            host.stop_advertising() catch |err| switch (err) {
                error.Busy => {
                    note_current(err);
                    if (clock_us() >= limit) return error.AdvertisingStopTimeout;
                    try drain_ble();
                    continue;
                },
                else => return err,
            };
            break;
        },
        .SCAN => try host.scan(false),
    }
    try drain_ble();
    while (host.connection) |handle| {
        if (!cell.connected()) {
            if (active) |w| w.unexpected_link = true;
        }
        teardown = .{ .handle = handle, .epoch = host.connection_epoch };
        defer teardown = null;
        host.disconnect() catch |err| switch (err) {
            error.Busy => {
                note_current(err);
                if (clock_us() >= limit) return error.LinkCleanupTimeout;
                try drain_ble();
                continue;
            },
            error.NoConnection => note_current(err),
            else => return err,
        };
        try drain_ble();
        if (host.connection != null) return error.LinkLeakedAcrossWindow;
    }
}

fn prepare_cell(w: *Window) !void {
    if (!ieee802154_only and !mpsl_ready) {
        w.phase = .mpsl_init;
        try ble.init(.crystal);
        mpsl_ready = true;
        check_nvic();
    }
    if (!usb_ready) {
        w.phase = .usb_init;
        const device_result: error{HfclkUnavailable}!USBD = USBD.init();
        if (device_result) |device| {
            usb_device = device;
            usb_ready = true;
        } else |err| {
            w.note(err);
            record(.report, .fail);
        }
    }
    if (radio_open) {
        w.phase = .radio_reinit;
        var previous: Window = .{};
        try close_radio(&previous);
        if (previous.faults != 0) return error.PreviousRadioFault;
    }
    if (!ieee802154_only and !controller_ready) {
        w.phase = .sdc_enable;
        try ble.enable();
        controller_ready = true;
        transport = ble.transport();
    }
    if (!ieee802154_only and !host_ready) {
        w.phase = .ble_reinit;
        if (!host_created) {
            host = .init(.{ .ptr = &ble, .vtable = &observed });
            host_created = true;
        }
        host.identity = .{ .random_static = try hal.ble.static_address() };
        host.on_att_packet = att;
        try host.initialize();
        host_ready = true;
    }
}

fn count_windows() usize {
    const Counter = struct {
        count: usize = 0,
        fn visit(self: *@This(), _: Cell) void {
            self.count += 1;
        }
    };
    var counter: Counter = .{};
    visit_windows(&counter);
    return counter.count;
}

fn run() void {
    const Runner = struct {
        fn visit(_: @This(), cell: Cell) void {
            run_window(cell);
        }
    };
    visit_windows(Runner{});
}

fn requested_interval_us(cell: Cell) u32 {
    return if (cell.connected()) @as(u32, Intervals[cell.link].units) * 1250 else 0;
}

fn visit_windows(visitor: anytype) void {
    for (0..2) |cycle_index| {
        const cycle: u8 = @intCast(cycle_index + 1);
        for (0..Intervals.len) |link_index| {
            const link: u8 = @intCast(link_index);
            visitor.visit(.{ .mode = .A, .cycle = cycle, .link = link });
            if (ieee802154_only) continue;
            visitor.visit(.{ .mode = .B, .cycle = cycle, .link = link });
            visitor.visit(.{ .mode = .C, .cycle = cycle, .link = link });
            visitor.visit(if (cycle == 1)
                .{ .mode = .C, .cycle = cycle, .link = link, .priority = .escalate_starved }
            else
                .{ .mode = .C, .cycle = cycle, .link = link, .hfclk = .no_guarantee });
            visitor.visit(if (cycle == 1)
                .{ .mode = .C, .cycle = cycle, .link = link, .defer_us = 40_000 }
            else
                .{ .mode = .C, .cycle = cycle, .link = link, .rx_idle = false });
        }
        if (ieee802154_only) continue;
        visitor.visit(.{ .mode = .ADV, .cycle = cycle });
        visitor.visit(.{ .mode = .SCAN, .cycle = cycle, .scan_units = 24 });
        visitor.visit(.{ .mode = .SCAN, .cycle = cycle, .scan_units = 48, .direct_deinit = true });
        visitor.visit(.{
            .mode = .SCAN,
            .cycle = cycle,
            .scan_units = 96,
            .priority = if (cycle == 1) .ble_first else .escalate_starved,
            .probes = true,
        });
    }
    if (ieee802154_only) return;
    visitor.visit(.{ .mode = .C, .probes = true });
    visitor.visit(.{ .mode = .SOAK });
}

// A cell is the recovery boundary. It always emits one report and leaves
// the scheduler free to attempt the next cell, even after cleanup fails.
fn run_window(cell: Cell) void {
    service_console(false);
    var w: Window = .{};
    current_window = &w;
    defer current_window = null;
    defer active = null;
    expected_interval = if (cell.connected()) Intervals[cell.link].units else 0;
    const index = report.completed_windows;
    report.windows[index].cell = cell;
    report.push(.{ .begin = index });

    measure_window(cell, &w) catch |err| {
        w.note(err);
        w.invalid = true;
        if (w.started_us) |began| {
            if (w.measured_us == null) {
                w.measured_us = clock_us() - began;
                if (w.ble_span) |*span| span.stop_us = @min(span.stop_us, began + w.measured_us.?);
                if (!ieee802154_only and radio_open) w.stats = radio.coex_stats();
                if (radio_open) seal_peer_cutoff(radio.ieee802154_radio(), &w);
            }
        }
        if (cell.connected()) w.ble_coverage = .fail;
        if (w.ble_started) {
            w.phase = .cleanup_ble;
            stop_ble(cell) catch |cleanup_err| w.note(cleanup_err);
            host_ready = false; // Re-establish a known HCI state at the next cell.
        }
        active = null;
        if (radio_open) {
            w.phase = .cleanup_radio;
            close_radio(&w) catch |cleanup_err| w.note(cleanup_err);
        }
        w.peer_sealed = true;
    };
    const elapsed = w.measured_us orelse 0;
    if (w.invalid) {
        record(.cell_error, .fail);
        if (w.faults != 0) record(.radio_fault, .fail);
        if (cell.connected()) record(.ble_coverage, .fail);
        if (cell.mode == .SOAK) record(.soak, .fail);
    } else {
        evaluate(cell, &w, w.stats, elapsed);
    }
    report.windows[index].result = w;
    report.completed_windows += 1;
    report.push(.{ .window = index });
    service_console(false);
}

fn measure_window(cell: Cell, w: *Window) !void {
    try prepare_cell(w);
    w.phase = .ble_start;
    w.ble_started = true;
    try start_ble(cell);
    w.phase = .ble_subscribe;
    if (cell.connected() and !try wait_subscribed()) return error.SubscriptionTimeout;
    var config: Config = .{
        .channel = channel,
        .pan_id = 0x1234,
        .short_address = 1,
        .rx_on_when_idle = cell.rx_idle,
    };
    if (!ieee802154_only) {
        config.coex_priority = cell.priority;
        config.coex_hfclk = cell.hfclk;
        config.t_defer_us = cell.defer_us;
    }
    w.phase = .radio_init;
    try radio.init(config);
    radio_open = true;
    const iface = radio.ieee802154_radio();
    const use_radio = cell.mode != .B;
    var peer_before: ?PeerSnapshot = null;
    if (use_radio) {
        w.phase = .radio_enable;
        try iface.enable();
        if (cell.rx_idle) {
            w.phase = .radio_receive;
            var setup: Window = .{};
            _ = try retry_radio(iface, &setup, Radio.receive, .{ iface, channel });
            if (setup.faults != 0) return error.SetupRadioFault;
        } else {
            const probe = try peer_rx_snapshot(iface, w, .before);
            peer_before = probe.snapshot;
            // Timing extrema cannot be subtracted. Retire the bracket's
            // session so the RX-idle-off cell has fresh diagnostics.
            w.phase = .radio_reinit;
            try close_radio(w);
            try radio.init(config);
            radio_open = true;
            w.phase = .radio_enable;
            try iface.enable();
        }
    }
    w.phase = .ble_subscribe;
    try drain_ble();
    if (cell.connected() and !subscribed()) return error.SubscriptionLost;
    if (use_radio) {
        w.phase = .radio_receive;
        var setup: Window = .{};
        drain(iface, &setup);
        if (setup.faults != 0) return error.SetupRadioFault;
    }
    if (cell.connected()) w.ble_start_epoch = host.connection_epoch;
    active = w;
    const duration = if (cell.mode == .SOAK) soak_us else window_us;
    const began = clock_us();
    w.peer_bracket_expected = use_radio and !cell.rx_idle;
    if (use_radio and cell.rx_idle) {
        const radio_start = iface.now_us();
        w.peer_span = .{ .start_us = radio_start, .stop_us = radio_start + duration };
    }
    if (peer_before) |sample| {
        w.peer_bracket_before_us = sample.observed_us;
        w.peer_bracket_start_age_us = began -| sample.observed_us;
    }
    w.started_us = began;
    const end = began + duration;
    if (cell.connected()) {
        w.ble_span = .{ .start_us = began, .stop_us = end };
        if (hci_interval) |sample| {
            if (sample.handle == host.connection) set_interval(w, sample.units);
        }
    }
    var next_tx = began;
    var next_ble = began;
    var seq: u8 = 0;
    var tx_pending_until: ?u64 = null;
    var next_admission: ?u64 = null;

    if (!ieee802154_only and cell.probes) {
        if (cell.mode == .SCAN) {
            // Pump the enabled idle listener before admitting the probe.
            // A grant or denial can race admission to the next intent.
            _ = iface.now_us();
            w.phase = .scan_tx;
            try scan_probe(iface, cell, w);
            w.phase = .rssi_scan;
            w.rssi_scan = try sample_rssi(iface, w, .rssi_scan, 1000, cell.defer_us + 100_000);
        } else {
            try connected_probes(iface, w, &seq);
            w.phase = .rssi_connected;
            w.rssi_connected = try sample_rssi(iface, w, .rssi_connected, 1000, 250_000);
            w.phase = .rssi_50ms;
            w.rssi_50ms = try sample_rssi(iface, w, .rssi_50ms, 50_000, 400_000);
        }
    }

    // A broken connection invalidates this window. Drain admitted TX work
    // while retaining BLE accounting, then let the next cell start afresh.
    while ((clock_us() < end and link_covered(cell, w)) or tx_pending_until != null) {
        service_console(false);
        w.phase = .traffic;
        fpu_canary.run();
        try poll_ble();
        if (use_radio) drain(iface, w);
        if (w.ended_tx) tx_pending_until = null;
        const now = clock_us();
        if (tx_pending_until) |until| {
            if (now >= until) {
                w.phase = .traffic_tx;
                w.note(error.Timeout);
                _ = try reconcile_probe(iface, w, .traffic_tx, .tx, true, cell.rx_idle);
                tx_pending_until = null;
                continue;
            }
        }
        if (now >= end or !link_covered(cell, w)) continue;
        if (cell.connected() and now >= next_ble and now + 400_000 < end) {
            next_ble = now + 100_000;
            w.phase = .traffic_ble;
            _ = host.notify() catch |err| switch (err) {
                error.Busy, error.Timeout, error.Disconnected, error.NoConnection => blk: {
                    w.note(err);
                    break :blk false;
                },
                else => return err,
            };
        }
        const tx_now = clock_us();
        if (tx_now >= end or !link_covered(cell, w)) continue;
        if (use_radio and tx_pending_until == null and tx_now >= next_tx) {
            if (next_admission == null) next_admission = tx_now + 100_000;
            const frame = dut_frame(seq);
            w.ended_tx = false;
            w.phase = .traffic_tx;
            iface.transmit(&.{
                .bytes = &frame,
                .channel = channel,
                .max_frame_retries = 0,
            }) catch |err| switch (err) {
                error.Busy => {
                    w.note(err);
                    if (tx_now >= next_admission.?) {
                        w.tx_refused += 1;
                        w.note(error.RadioAdmissionTimeout);
                        next_admission = null;
                        next_tx = tx_now + 31_000;
                    }
                    continue;
                },
                else => return err,
            };
            next_admission = null;
            next_tx = tx_now + 31_000;
            seq +%= 1;
            w.dut_tx += 1;
            tx_pending_until = clock_us() + cell.defer_us + 100_000;
        }
    }
    seal_peer_cutoff(iface, w);
    if (use_radio) drain(iface, w);
    const elapsed = clock_us() - began;
    if (w.ble_span) |*span| span.stop_us = @min(span.stop_us, began + elapsed);
    w.measured_us = elapsed;
    if (!ieee802154_only) w.stats = radio.coex_stats();
    w.phase = .ble_boundary;
    try drain_ble();
    if (cell.connected()) {
        w.ble_coverage = if (elapsed >= end - began and link_covered(cell, w)) .pass else .fail;
    } else {
        w.unexpected_link = !link_covered(cell, w);
    }
    if (cell.mode == .SCAN) {
        w.lifecycle_scan_active = true;
        w.phase = .radio_retire;
        try retire_radio(iface, w, cell.direct_deinit, use_radio);
    }
    w.phase = .ble_stop;
    try stop_ble(cell);
    w.ble_started = false;
    if (cell.connected() and (w.disconnects != 0 or w.ble_unsubscribed)) w.ble_coverage = .fail;
    if (!cell.connected() and w.disconnects != 0) w.unexpected_link = true;
    active = null;

    if (w.peer_span != null and !w.deinit_ok) {
        w.phase = .radio_retire;
        try settle_peer_receive(iface, w);
    }
    w.peer_sealed = true;
    if (use_radio and cell.mode != .SCAN and peer_window_coverage(w) == .insufficient) {
        // Check the peer with BLE stopped so starvation during the window
        // cannot be mistaken for a dead peer. Keep these samples out of
        // the traffic measurement.
        const probe = try peer_rx_snapshot(iface, w, .after);
        w.peer_live_after = probe.live;
        w.peer_listened_after_us = probe.listened_us;
        if (probe.snapshot) |peer_after| {
            w.peer_bracket_after_us = peer_after.observed_us;
            w.peer_bracket_end_age_us = peer_after.observed_us -| (began + elapsed);
            if (peer_before != null and peer_before.?.rx != null and peer_after.rx != null) {
                const delta = peer_after.rx.? -% peer_before.?.rx.?;
                // More H2 deliveries than on-air DUT frames indicates stale
                // samples, a peer restart or another transmitter on our link.
                if (delta <= w.dut_air) w.peer_rx_bracketed = delta;
            }
        }
    }
    if (!w.deinit_ok) {
        w.phase = .radio_retire;
        try retire_radio(iface, w, cell.direct_deinit, use_radio);
    }
}

fn retire_radio(iface: Radio, w: *Window, direct: bool, enabled: bool) !void {
    if (enabled) wait_receive_boundary(iface, w, null);
    defer w.settling_rx = false;
    if (w.lifecycle_scan_active) w.probe_terminals.set(.lifecycle, "none");
    if (enabled and !direct) {
        try iface.disable();
        w.disable_ok = true;
        drain(iface, w);
    }
    _ = retry_radio(iface, w, hal.ieee802154.Radio.deinit, .{&radio}) catch |err| switch (err) {
        error.RadioAdmissionTimeout => blk: {
            w.note(err);
            w.probe_timeouts.set(.lifecycle, "none");
            wait_receive_boundary(iface, w, null);
            try iface.disable();
            drain(iface, w);
            try radio.deinit();
            break :blk 0;
        },
        else => return err,
    };
    radio_open = false;
    w.deinit_ok = true;
    if (w.lifecycle_scan_active) w.probe_terminals.set(.lifecycle, "done");
    drain(iface, w);
}

fn seal_peer_cutoff(iface: Radio, w: *Window) void {
    if (w.peer_span) |*span| span.stop_us = @min(span.stop_us, iface.now_us());
}

// Independent of HCI polling: a controller error must not prevent stopping
// or draining the 802.15.4 radio. Retain ownership until deinit succeeds.
fn close_radio(w: *Window) !void {
    const iface = radio.ieee802154_radio();
    wait_receive_boundary(iface, w, null);
    defer w.settling_rx = false;
    const disable_error: ?anyerror = if (iface.disable()) |_| null else |err| err;
    drain(iface, w);
    radio.deinit() catch |err| {
        if (disable_error) |disable_err| note_current(disable_err);
        return err;
    };
    radio_open = false;
    if (disable_error) |err| return err;
}

fn link_covered(cell: Cell, w: *const Window) bool {
    if (ieee802154_only) return true;
    if (!cell.connected()) return host.connection == null and w.disconnects == 0;
    return evidence.link_covered(w.ble_start_epoch, host.connection_epoch, subscribed() and !w.ble_unsubscribed, w.disconnects);
}

// The H2 sends cumulative counts even without a DUT transmission. Listening
// before and after the cell brackets all its TX work without adding RX airtime
// during the RX-idle-off measurement.
const PeerSnapshot = struct { rx: ?u32, observed_us: u64 };
const PeerProbe = struct { snapshot: ?PeerSnapshot, live: ?bool, listened_us: u64 };

fn peer_rx_snapshot(iface: Radio, w: *Window, edge: enum { before, after }) !PeerProbe {
    var sample: Window = .{};
    // Bound elapsed bench time even if MPSL never grants a listening slot.
    const limit = clock_us() + 2_000_000;
    var listen: evidence.PeerListen = .{};
    var armed = false;
    while (sample.peer_samples < 2 and listen.total_us < evidence.PeerListen.required_us and clock_us() < limit) {
        if (!armed) {
            w.phase = if (edge == .before) .peer_before_receive else .peer_after_receive;
            _ = try retry_radio(iface, &sample, Radio.receive, .{ iface, channel });
            armed = true;
        }
        w.phase = if (edge == .before) .peer_before_poll else .peer_after_poll;
        try poll_ble();
        while (iface.poll()) |event| {
            // With idle RX off, one accepted frame consumes receive(),
            // including a frame that is filtered out of the H2 samples.
            if (event == .rx) armed = false;
            Window.event(&sample, event);
        }
        if (radio.rx_listen_observation()) |observation|
            listen.observe(observation.ready_us, observation.through_us);
    }
    w.phase = if (edge == .before) .peer_before_sleep else .peer_after_sleep;
    try settle_peer_receive(iface, &sample);
    return .{
        .snapshot = if (sample.peer_samples != 0) .{
            .rx = if (sampled(&sample, "peer_rx") != null) sample.last.peer_rx else null,
            .observed_us = clock_us(),
        } else null,
        .live = listen.live(sample.peer_samples, sample.peer_boundary_uncertain),
        .listened_us = listen.total_us,
    };
}

fn settle_peer_receive(iface: Radio, sample: *Window) !void {
    wait_receive_boundary(iface, sample, null);
    defer sample.settling_rx = false;
    if (ieee802154_only) {
        try iface.sleep();
    } else {
        _ = try retry_radio(iface, sample, Radio.sleep, .{iface});
    }
    const state = iface.state();
    drain(iface, sample);
    if (sample.faults != 0 or iface.fault_pending().pending) return error.CounterExchangeRadioFault;
    if (state != .sleep) return error.CounterExchangeNotIdle;
}

const ProbeDrain = struct { result: *Reconciled, probe: Probe, tx_counted: bool };

fn wait_receive_boundary(iface: Radio, w: *Window, pending: ?ProbeDrain) void {
    w.settling_rx = true;
    if (!ieee802154_only) return;
    // The standalone explicit stop can abort an owned frame. Let normal
    // polling finish it first. An abort in the final gap leaves uncertainty.
    var receiver: BoundaryReceiver = .{ .iface = iface, .window = w, .pending = pending };
    if (!evidence.wait_rx_quiet(&receiver)) w.peer_boundary_uncertain = true;
}

const BoundaryReceiver = struct {
    iface: Radio,
    window: *Window,
    pending: ?ProbeDrain,

    pub fn now_us(_: *const BoundaryReceiver) u64 {
        return clock_us();
    }

    pub fn poll_receive(self: *BoundaryReceiver) evidence.ReceiveState {
        const state = self.iface.state();
        if (self.pending) |probe| {
            probe.result.drain(self.iface, self.window, probe.probe, probe.tx_counted);
        } else {
            drain(self.iface, self.window);
        }
        if (state == .sleep or state == .disabled) return .idle;
        // Only the standalone image reads this latch directly. The driver
        // clears ADDRESS for a fresh arm (nRF52840 PS v1.11 §6.20).
        return if (microzig.chip.peripherals.RADIO.EVENTS_ADDRESS.raw != 0) .addressed else .listening;
    }
};

fn retry_radio(iface: Radio, w: *Window, comptime operation: anytype, args: anytype) !u64 {
    const deadline = clock_us() + 200_000;
    while (clock_us() < deadline) {
        try poll_ble();
        drain(iface, w);
        const before = iface.now_us();
        @call(.auto, operation, args) catch |err| switch (err) {
            error.Busy => {
                note_current(err);
                continue;
            },
            else => return err,
        };
        return before;
    }
    return error.RadioAdmissionTimeout;
}

fn dut_frame(seq: u8) [13]u8 {
    return .{ 0x61, 0x88, seq, 0x34, 0x12, 3, 0, 1, 0, 'C', 'X', 'N', 'R' };
}

fn drain(iface: Radio, w: *Window) void {
    while (iface.poll()) |ev| Window.event(w, ev);
}

const Rssi = enum { pending, value, timeout };

fn read_rssi(iface: Radio, w: *Window) Radio.Error!Rssi {
    _ = iface.rssi() catch |err| switch (err) {
        error.Busy => {
            w.note(err);
            w.rssi_busy += 1;
            return .pending;
        },
        error.InvalidState => {
            // The coexistence RX path returns InvalidState before RXREADY.
            // Keep disabled-session and fault paths as actual cell errors.
            if (iface.state() != .receive or iface.fault_pending().pending) return err;
            w.note(err);
            w.rssi_rx_not_ready += 1;
            return .pending;
        },
        error.Timeout => {
            w.note(err);
            w.rssi_timeouts += 1;
            return .timeout;
        },
        else => return err,
    };
    w.rssi_values += 1;
    return .value;
}

fn sample_rssi(iface: Radio, w: *Window, name: ProbeName, retry_us: u32, timeout_us: u32) !Outcome {
    w.probe_terminals.set(name, "none");
    const limit = clock_us() + timeout_us;
    var next = clock_us();
    const expiry_before = radio.coex_stats().deferral_expiries;
    while (clock_us() < limit) {
        try poll_ble();
        drain(iface, w);
        if (clock_us() < next) continue;
        const result = try read_rssi(iface, w);
        if (result == .pending) {
            // Count a full retry interval from the return that raised Busy.
            next = clock_us() + retry_us;
            continue;
        }
        w.probe_terminals.set(name, @tagName(result));
        return evidence.rssi(radio.coex_stats().deferral_expiries != expiry_before, name == .rssi_scan, result == .timeout);
    }
    w.note(error.Timeout);
    _ = try reconcile_probe(iface, w, name, .rssi, false, true);
    return .inconclusive;
}

fn scan_probe(iface: Radio, cell: Cell, w: *Window) !void {
    w.probe_terminals.set(.scan_tx, "none");
    const before = radio.coex_stats();
    const frame = dut_frame(0xff);
    const request: Radio.TxRequest = .{
        .bytes = &frame,
        .channel = channel,
        .csma_ca = cell.priority == .escalate_starved,
        .max_frame_retries = 0,
    };
    const admission_earliest_us = retry_radio(iface, w, Radio.transmit, .{ iface, &request }) catch |err| switch (err) {
        error.RadioAdmissionTimeout => {
            w.note(err);
            w.probe_timeouts.set(.scan_tx, "none");
            return;
        },
        else => return err,
    };
    const admission_latest_us = iface.now_us();
    w.dut_tx += 1;
    const wait_until = clock_us() + cell.defer_us + 100_000;
    var last_empty_us = admission_earliest_us;
    while (clock_us() < wait_until) {
        try poll_ble();
        const before_poll_us = iface.now_us();
        while (iface.poll()) |event| {
            Window.event(w, event);
            if (event == .tx_done) w.scan_tx_outcome = event.tx_done.status;
        }
        const stats = radio.coex_stats();
        const observed_us = iface.now_us();
        if (stats.escalations != before.escalations and w.high_observed_us == null)
            w.high_observed_us = observed_us -| admission_earliest_us;
        if (w.scan_tx_outcome) |outcome| {
            w.probe_terminals.set(.scan_tx, @tagName(outcome));
            w.scan_tx_observed_us = observed_us -| admission_earliest_us;
            w.scan_tx_air = w.dut_air;
            if (w.last_sfd_us) |sfd| w.scan_tx_since_sfd_us = observed_us -| sfd;
            w.scan_expired = stats.deferral_expiries != before.deferral_expiries;
            if (outcome == .aborted) return;
            if (w.scan_expired and outcome != .channel_access_failure) {
                w.scan_defer = .fail;
            } else if (w.scan_expired and (w.scan_tx_air == 0 or w.last_sfd_us != null)) {
                // The portable terminal carries the last SFD, not its own
                // delivery timestamp. Use an observation interval rather
                // than inferring the order of terminal and expiry.
                const earliest_deadline = (w.last_sfd_us orelse admission_earliest_us) + cell.defer_us;
                const latest_deadline = (w.last_sfd_us orelse admission_latest_us) + cell.defer_us;
                w.scan_defer = evidence.deadline(last_empty_us, observed_us, earliest_deadline, latest_deadline);
            }
            return;
        }
        last_empty_us = before_poll_us;
    }
    w.note(error.Timeout);
    w.scan_tx_outcome = try reconcile_probe(iface, w, .scan_tx, .tx, true, true);
}

const deadline_timer: hal.timer.Timer = .timer4;
var notified: bool = false;
var notify_timeout: bool = false;

fn timeout_interrupt() callconv(.c) void {
    deadline_timer.clear_compare(0);
    @atomicStore(bool, &notify_timeout, true, .release);
}

fn notified_interrupt(_: ?*anyopaque) void {
    @atomicStore(bool, &notified, true, .release);
}

const Probe = enum { tx, ed, cca, rssi };
const ProbeName = enum {
    scan_tx,
    rssi_scan,
    rssi_connected,
    rssi_50ms,
    blocking_tx,
    ed,
    cca,
    notify_tx,
    notify_ed,
    notify_rssi,
    traffic_tx,
    lifecycle,
};

const Reconciled = struct {
    terminal: ?[]const u8 = null,
    tx: ?Radio.TxStatus = null,

    fn drain(self: *Reconciled, iface: Radio, w: *Window, probe: Probe, tx_counted: bool) void {
        while (iface.poll()) |event| {
            switch (event) {
                .tx_done => |done| if (probe == .tx) {
                    self.tx = done.status;
                    self.terminal = @tagName(done.status);
                    if (!tx_counted) w.dut_tx += 1;
                },
                .energy_scan_done => if (probe == .ed) {
                    self.terminal = "done";
                },
                .energy_scan_failed => |err| if (probe == .ed) {
                    self.terminal = @errorName(err);
                },
                .cca_done => |result| if (probe == .cca) {
                    self.terminal = if (result) |clear| if (clear) "clear" else "busy" else |err| @errorName(err);
                },
                else => {},
            }
            Window.event(w, event);
        }
    }

    fn sample_rssi(self: *Reconciled, iface: Radio, w: *Window) !void {
        const rssi = try read_rssi(iface, w);
        if (rssi != .pending) self.terminal = @tagName(rssi);
    }

    fn record_timeout(self: Reconciled, w: *Window, name: ProbeName) void {
        const terminal = self.terminal orelse "none";
        w.probe_timeouts.set(name, terminal);
        w.probe_terminals.set(name, terminal);
    }
};

fn reconcile_probe(iface: Radio, w: *Window, name: ProbeName, probe: Probe, tx_counted: bool, listen: bool) !?Radio.TxStatus {
    var result: Reconciled = .{};
    result.drain(iface, w, probe, tx_counted);
    const sample_phase = w.phase;
    const sample_error: ?anyerror = if (probe == .rssi)
        (if (result.sample_rssi(iface, w)) |_| null else |err| err)
    else
        null;
    result.record_timeout(w, name);
    // Stop and drain even if the final RSSI sample failed. Failure to
    // restore RX invalidates the cell, and its boundary closes the radio.
    w.phase = .probe_stop;
    {
        wait_receive_boundary(iface, w, .{ .result = &result, .probe = probe, .tx_counted = tx_counted });
        defer w.settling_rx = false;
        iface.disable() catch |err| {
            if (sample_error) |sample_err| {
                w.phase = sample_phase;
                w.note(sample_err);
                w.phase = .probe_stop;
            }
            return err;
        };
        result.drain(iface, w, probe, tx_counted);
    }
    result.record_timeout(w, name);
    if (sample_error) |err| {
        w.phase = sample_phase;
        return err;
    }
    w.phase = .radio_enable;
    try iface.enable();
    if (listen) {
        w.phase = .receive_restore;
        _ = try retry_radio(iface, w, Radio.receive, .{ iface, channel });
        if (iface.state() != .receive or iface.fault_pending().pending) return error.ReceiveNotRestored;
    } else if (iface.state() != .sleep or iface.fault_pending().pending) {
        return error.RadioNotIdle;
    }
    return result.tx;
}

fn connected_probes(iface: Radio, w: *Window, seq: *u8) !void {
    const other: Radio.OtherEvent = .{ .context = w, .call = Window.event };
    const frame = dut_frame(seq.*);
    const before_epoch = host.connection_epoch;
    w.phase = .blocking_tx;
    w.probe_terminals.set(.blocking_tx, "none");
    const tx = iface.transmit_blocking(&.{
        .bytes = &frame,
        .channel = channel,
        .max_frame_retries = 0,
    }, 250_000, other);
    seq.* +%= 1;
    if (tx) |done| {
        w.dut_tx += 1;
        w.terminal(done.status);
        w.blocking_tx_status = done.status;
        w.probe_terminals.set(.blocking_tx, @tagName(done.status));
    } else |err| switch (err) {
        error.Timeout, error.Busy => {
            w.note(err);
            w.blocking_tx_status = try reconcile_probe(iface, w, .blocking_tx, .tx, false, true);
        },
        else => return err,
    }
    w.phase = .ed;
    w.probe_terminals.set(.ed, "none");
    if (iface.energy_scan_blocking(channel, 128, 250_000, other)) |dbm| {
        w.ed_dbm = dbm;
        w.probe_terminals.set(.ed, "done");
    } else |err| switch (err) {
        error.Aborted => {
            w.note(err);
            w.ed_aborted = true;
            w.probe_terminals.set(.ed, @errorName(err));
        },
        error.Timeout, error.Busy => {
            w.note(err);
            _ = try reconcile_probe(iface, w, .ed, .ed, false, true);
        },
        else => return err,
    }
    w.phase = .cca;
    w.probe_terminals.set(.cca, "none");
    if (iface.cca_blocking(250_000, other)) |clear| {
        w.cca_clear = clear;
        w.probe_terminals.set(.cca, if (clear) "clear" else "busy");
    } else |err| switch (err) {
        error.Aborted => {
            w.note(err);
            w.cca_aborted = true;
            w.probe_terminals.set(.cca, @errorName(err));
        },
        error.Timeout, error.Busy => {
            w.note(err);
            _ = try reconcile_probe(iface, w, .cca, .cca, false, true);
        },
        else => return err,
    }
    try drain_ble();
    if (!subscribed() or host.connection_epoch != before_epoch) return;

    // TIMER4 bounds the test independently of radio notifications.
    w.phase = .notify_setup;
    try deadline_timer.apply(.{});
    deadline_timer.set_shortcuts(0, .{ .stop = true });
    iface.set_notify(.{ .context = null, .call = notified_interrupt });
    defer iface.set_notify(null);
    w.phase = .notify_tx;
    w.notify_tx = try notify_probe(iface, w, .tx, seq.*);
    seq.* +%= 1;
    try drain_ble();
    if (!subscribed()) return;
    w.phase = .notify_ed;
    w.notify_ed = try notify_probe(iface, w, .ed, 0);
    try drain_ble();
    if (!subscribed()) return;
    w.phase = .notify_rssi;
    w.notify_rssi = try notify_probe(iface, w, .rssi, 0);
}

fn timer_expired() bool {
    // If the ISR clears the hardware latch before this read, it has also
    // published the flag by the time foreground execution resumes.
    return deadline_timer.compare_pending(0) or @atomicLoad(bool, &notify_timeout, .acquire);
}

fn notify_probe(iface: Radio, w: *Window, probe: Probe, seq: u8) !Outcome {
    const name: ProbeName = switch (probe) {
        .tx => .notify_tx,
        .ed => .notify_ed,
        .rssi => .notify_rssi,
        .cca => unreachable,
    };
    w.probe_terminals.set(name, "none");
    @atomicStore(bool, &notified, false, .release);
    switch (probe) {
        .tx => {
            const frame = dut_frame(seq);
            const request: Radio.TxRequest = .{ .bytes = &frame, .channel = channel, .max_frame_retries = 0 };
            _ = retry_radio(iface, w, Radio.transmit, .{ iface, &request }) catch |err| switch (err) {
                error.RadioAdmissionTimeout => {
                    w.note(err);
                    w.probe_timeouts.set(name, "none");
                    return .inconclusive;
                },
                else => return err,
            };
            w.dut_tx += 1;
        },
        .ed => _ = retry_radio(iface, w, Radio.energy_scan, .{ iface, channel, @as(u32, 128) }) catch |err| switch (err) {
            error.RadioAdmissionTimeout => {
                w.note(err);
                w.probe_timeouts.set(name, "none");
                return .inconclusive;
            },
            else => return err,
        },
        .rssi => {
            const terminal = try read_rssi(iface, w);
            if (terminal != .pending) {
                w.probe_terminals.set(name, @tagName(terminal));
                return .inconclusive;
            }
        },
        .cca => unreachable,
    }

    @atomicStore(bool, &notify_timeout, false, .release);
    deadline_timer.clear();
    deadline_timer.clear_compare(0);
    cpu.interrupt.clear_pending(.TIMER4);
    deadline_timer.set_compare(0, 250_000);
    deadline_timer.set_compare_interrupt(0, true);
    cpu.interrupt.enable(.TIMER4);
    deadline_timer.start();
    w.notify_probes_armed += 1;
    defer {
        deadline_timer.stop();
        deadline_timer.set_compare_interrupt(0, false);
        cpu.interrupt.disable(.TIMER4);
    }

    while (true) {
        {
            // ARM Cortex-M4 Devices Generic User Guide, WFI. PRIMASK
            // closes the check/sleep race and is clear for all driver calls.
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (!@atomicLoad(bool, &notified, .acquire) and !timer_expired()) {
                hal.power.wait_for_interrupt();
            }
        }
        const expired_before_drain = timer_expired();
        const woke = @atomicRmw(bool, &notified, .Xchg, false, .acq_rel);
        if (!woke and !expired_before_drain) continue;
        w.notify_wakes += @intFromBool(woke);

        // At expiry, reconcile once even if there was no notify. An
        // untimestamped result first observed around/after the compare
        // can't prove that it or its notification met the deadline.
        var result: Reconciled = .{};
        result.drain(iface, w, probe, true);
        if (probe == .rssi) try result.sample_rssi(iface, w);
        const expired = expired_before_drain or timer_expired();
        if (expired) {
            w.note(error.Timeout);
            if (result.terminal != null) {
                result.record_timeout(w, name);
            } else {
                _ = try reconcile_probe(iface, w, name, probe, probe == .tx, true);
            }
            return .inconclusive;
        }
        if (result.terminal) |terminal| {
            w.probe_terminals.set(name, terminal);
            return .inconclusive;
        }
    }
}

fn evaluate(cell: Cell, w: *const Window, stats: Stats, elapsed: u64) void {
    const peer_coverage = peer_window_coverage(w);
    if (elapsed != 0 and cell.mode != .B) {
        if (cell.mode != .SCAN) record(.peer_154, evidence.peer_outcome(peer_coverage, w.peer_live_after));
        if (w.dut_tx != 0)
            record(.tx_terminal, evidence.tx_terminals(w.dut_tx, w.acked, w.no_ack, w.channel_access_failure, w.tx_cancelled, w.tx_other));
        record(.radio_fault, checked(w.faults == 0 and stats.unexpected_closed == 0));
    }
    if (w.unexpected_link) record(.ble_coverage, .fail);
    if (cell.connected()) {
        record(.ble_coverage, w.ble_coverage);
        if (w.ble_start_epoch != null) record(.ble_disconnect, checked(w.disconnects == 0));
        if (w.ble_coverage == .pass) {
            record(.ble_delivery, ble_delivery(w));
            record(.ble_interval, checked(w.interval_us != 0 and !w.interval_mismatch));
        }
    }
    h1_max_us = @max(h1_max_us, stats.start_timer_max_us);
    // The aggregate START maximum is judged after all windows.
    if (stats.slots_granted != 0) record(.h1, .pass);
    if (stats.slots_granted != 0 or stats.h10_failures != 0) record(.h10, checked(stats.h10_failures == 0));
    if (!ieee802154_only and stats.longest_mask_us != 0)
        record(.mask_hold, checked(stats.longest_mask_us <= hal.ieee802154.coex_mask_max_us));
    if (stats.rx_aborted != 0) record(.rx_cutoff_observed, checked(w.faults == 0));
    if (stats.acks_withheld != 0) record(.ack_cutoff_observed, checked(w.faults == 0));
    if (stats.smallest_margin_slack_us) |slack| record(.margin_slack, checked(slack != 0));
    if (stats.slots_granted != 0 or stats.unexpected_timer_signals != 0)
        record(.timer_signals, checked(stats.unexpected_timer_signals == 0));
    if (cell.probes) {
        if (cell.connected()) {
            inline for (.{ .rssi_connected, .rssi_50ms, .notify_tx, .notify_ed, .notify_rssi }) |criterion| {
                const outcome = @field(w, @tagName(criterion));
                record(criterion, if (w.ble_coverage == .pass or outcome == .fail) outcome else .inconclusive);
            }
        }
        if (cell.mode == .SCAN) {
            record(.rssi_scan, w.rssi_scan);
            record(.scan_defer, w.scan_defer);
        }
    }
    if (cell.mode == .SOAK) {
        record(.soak, if (w.ble_coverage != .pass or elapsed < soak_us)
            .fail
        else
            evidence.peer_outcome(peer_coverage, w.peer_live_after));
    }
}

fn ble_delivery(w: *const Window) Outcome {
    const span = w.ble_span orelse return .inconclusive;
    if (w.ble_receipts.outcome(span.stop_us) != .pass) return .inconclusive;
    return checked(w.ble_acked <= w.ble_sent);
}

fn checked(ok: bool) Outcome {
    return if (ok) .pass else .fail;
}

fn peer_window_coverage(w: *const Window) evidence.PeerCoverage {
    const span = w.peer_span orelse {
        if (!w.peer_bracket_expected) return .na;
        return if (w.peer_rx_bracketed != null) .bracketed else .insufficient;
    };
    if (w.peer_samples < 2 or w.peer_counter_discontinuity or w.peer_boundary_uncertain) return .insufficient;
    return if (span.covered(w.first.?.timestamp_us, w.last.timestamp_us, w.peer_max_gap_us)) .valid else .insufficient;
}

fn report_peer_span(out: *std.Io.Writer, w: *const Window) void {
    print_report(out, " peer_coverage={t} peer_live_after={s}", .{
        peer_window_coverage(w),
        if (w.peer_live_after) |live| if (live) "true" else "false" else "na",
    });
    metric(out, "peer_listened_after_us", w.peer_listened_after_us);
    const span = w.peer_span;
    if (span == null) {
        metric(out, "peer_bracket_before_us", w.peer_bracket_before_us);
        metric(out, "peer_bracket_after_us", w.peer_bracket_after_us);
        metric(out, "peer_bracket_start_age_us", w.peer_bracket_start_age_us);
        metric(out, "peer_bracket_end_age_us", w.peer_bracket_end_age_us);
    }
    metric(out, "peer_window_start_us", if (span) |bound| @as(?u64, bound.start_us) else null);
    metric(out, "peer_window_end_us", if (span) |bound| @as(?u64, bound.stop_us) else null);
    const first = w.first orelse {
        print_report(out, " peer_sample_first_us=na peer_sample_last_us=na peer_sample_span_us=na peer_start_age_us=na peer_end_age_us=na peer_max_gap_us=na", .{});
        return;
    };
    print_report(out, " peer_sample_first_us={d} peer_sample_last_us={d} peer_sample_span_us={d}", .{
        first.timestamp_us, w.last.timestamp_us, w.last.timestamp_us -| first.timestamp_us,
    });
    metric(out, "peer_start_age_us", if (span) |bound| @as(?u64, first.timestamp_us -| bound.start_us) else null);
    metric(out, "peer_end_age_us", if (span) |bound| @as(?u64, bound.stop_us -| w.last.timestamp_us) else null);
    metric(out, "peer_max_gap_us", if (w.peer_samples >= 2) @as(?u64, w.peer_max_gap_us) else null);
}

fn sampled(w: *const Window, comptime field: []const u8) ?u32 {
    if (w.peer_samples < 2 or w.peer_counter_discontinuity) return null;
    return @field(w.last, field) -% @field(w.first.?, field);
}

fn metric(out: *std.Io.Writer, comptime name: []const u8, value: anytype) void {
    if (value) |number| print_report(out, " " ++ name ++ "={d}", .{number}) else print_report(out, " " ++ name ++ "=na", .{});
}

fn report_timer_entry(out: *std.Io.Writer, comptime name: []const u8, entry: @FieldType(Stats, "longest_timer_entry")) void {
    metric(out, name ++ "_compare", if (entry) |sample| @as(u32, sample.compare) else null);
    print_report(out, " " ++ name ++ "_source={s}", .{if (entry) |sample| @tagName(sample.source) else "na"});
    metric(out, name ++ "_armed_at_us", if (entry) |sample| sample.armed_at_us else null);
    metric(out, name ++ "_compare_at_us", if (entry) |sample| sample.compare_at_us else null);
    metric(out, name ++ "_entry_at_us", if (entry) |sample| sample.entry_at_us else null);
}

fn report_window(out: *std.Io.Writer, cell: Cell, w: *const Window, stats: Stats, elapsed: u64) void {
    print_report(out, "COEX_WINDOW mode={t} cycle={d} elapsed_us={d} reference_interval_us={d} requested_interval_us={d} scan_window_us={d} rx_idle={} priority={t} hfclk={t} defer_us={d} escalate_us={d}", .{
        cell.mode,    cell.cycle,    elapsed,    @as(u32, Intervals[cell.link].units) * 1250, requested_interval_us(cell), @as(u32, cell.scan_units) * 625,
        cell.rx_idle, cell.priority, cell.hfclk, cell.defer_us,                               cell.defer_us / 2,
    });
    print_report(out, " image={s}", .{if (ieee802154_only) "ieee802154_only" else "coex"});
    metric(out, "interval_us", if (w.interval_us != 0) @as(?u32, w.interval_us) else null);
    metric(out, "interval_changes", if (w.interval_us != 0) @as(?u32, w.interval_changes) else null);
    print_report(out, " interval_mismatch={}", .{w.interval_mismatch});
    const incoming = cell.rx_idle and sampled(w, "peer_tx") != null;
    const measured = elapsed != 0;
    const radio_measured = measured and cell.mode != .B;
    const ble_measured = measured and w.ble_start_epoch != null;
    const peer_rx = if (cell.rx_idle) sampled(w, "peer_rx") else w.peer_rx_bracketed;
    print_report(out, " ble_coverage={t} ble_unsubscribed={} unexpected_link={} peer_counter_discontinuity={} peer_samples={d} peer_rx_coverage={s}", .{
        w.ble_coverage,                                                                w.ble_unsubscribed, w.unexpected_link, w.peer_counter_discontinuity, w.peer_samples,
        if (peer_rx == null) "na" else if (cell.rx_idle) "in_window" else "bracketed",
    });
    report_peer_span(out, w);
    metric(out, "peer_tx", if (incoming) sampled(w, "peer_tx") else null);
    metric(out, "peer_acked", if (incoming) sampled(w, "peer_acked") else null);
    metric(out, "peer_rx", peer_rx);
    metric(out, "dut_rx", if (incoming) @as(?u32, w.dut_rx) else null);
    metric(out, "dut_rx_ack_sent", if (incoming) @as(?u32, w.dut_rx_ack_sent) else null);
    metric(out, "max_rx", if (radio_measured and cell.rx_idle) @as(?u32, w.max_rx) else null);
    metric(out, "sampled_dut_air", sampled(w, "dut_air") orelse if (peer_rx != null) w.dut_air else null);
    metric(out, "sampled_acked", sampled(w, "dut_acked") orelse if (peer_rx != null) w.acked else null);
    inline for (.{ "dut_tx", "dut_air", "acked", "no_ack", "channel_access_failure", "tx_cancelled", "tx_other", "tx_refused" }) |field|
        metric(out, field, if (radio_measured) @as(?u32, @field(w, field)) else null);
    inline for (.{ "ble_sent", "ble_acked", "ble_last" }) |field|
        metric(out, field, if (ble_measured) @as(?u32, @field(w, field)) else null);
    if (w.ble_span) |span| {
        print_report(out, " ble_receipt_gap_bound_us={d}", .{evidence.ReceiptFreshness.bound_us});
        metric(out, "ble_receipt_age_us", w.ble_receipts.age(span.stop_us));
        metric(out, "ble_receipt_longest_gap_us", @as(?u64, w.ble_receipts.longest_gap(span.stop_us) orelse span.stop_us - span.start_us));
        print_report(out, " ble_delivery={t}", .{if (w.ble_coverage == .pass) ble_delivery(w) else Outcome.inconclusive});
    }
    metric(out, "ble_disconnects", if (ble_measured) @as(?u32, w.disconnects) else null);
    print_report(out, " faults={d} fault_reason={?t}", .{ w.faults, w.fault_reason });
    for (w.reasons, 0..) |count, reason| {
        if (count != 0) print_report(out, " reason_{x:0>2}={d}", .{ reason, count });
    }
    print_report(out, " blocking_tx=inconclusive ed=inconclusive cca=inconclusive blocking_tx_status={?t} ed_aborted={} cca_aborted={}", .{
        w.blocking_tx_status, w.ed_aborted, w.cca_aborted,
    });
    if (cell.probes and cell.connected())
        print_report(out, " blocking_reason=ble_overlap_unobserved rssi_connected_reason=intent_unobserved rssi_50ms_reason=intent_unobserved", .{});
    if (w.notify_probes_armed != 0) print_report(out, " notify_reason=shared_wake", .{});
    metric(out, "ed_dbm", w.ed_dbm);
    if (w.cca_clear) |clear| print_report(out, " cca_clear={}", .{clear}) else print_report(out, " cca_clear=na", .{});
    const rssi_sampled = w.rssi_busy != 0 or w.rssi_rx_not_ready != 0 or w.rssi_values != 0 or w.rssi_timeouts != 0;
    inline for (.{ "rssi_busy", "rssi_rx_not_ready", "rssi_values", "rssi_timeouts" }) |field|
        metric(out, field, if (rssi_sampled) @as(?u32, @field(w, field)) else null);
    print_report(out, " rssi_connected={t} rssi_scan={t} rssi_50ms={t} notify_tx={t} notify_ed={t} notify_rssi={t} notify_probes_armed={d}", .{
        w.rssi_connected, w.rssi_scan, w.rssi_50ms, w.notify_tx, w.notify_ed, w.notify_rssi, w.notify_probes_armed,
    });
    metric(out, "notify_wakes", if (w.notify_probes_armed != 0) @as(?u32, w.notify_wakes) else null);
    metric(out, "scan_tx_observed_us", w.scan_tx_observed_us);
    metric(out, "scan_tx_since_sfd_us", w.scan_tx_since_sfd_us);
    metric(out, "high_observed_us", w.high_observed_us);
    metric(out, "scan_tx_air", if (w.scan_tx_outcome != null) @as(?u32, w.scan_tx_air) else null);
    print_report(out, " scan_tx_outcome={?t} scan_expired={?} scan_defer={t} h6=inconclusive disable_ok={} deinit_ok={} h1_ticks_gt1={}", .{
        w.scan_tx_outcome, if (w.scan_tx_outcome != null) @as(?bool, w.scan_expired) else null,
        w.scan_defer,      w.disable_ok,
        w.deinit_ok,       stats.start_timer_max_us > 1,
    });
    inline for (comptime std.enums.values(ProbeName)) |name| {
        if (w.probe_terminals.get(name)) |status|
            print_report(out, " " ++ @tagName(name) ++ "_terminal={s}", .{status});
        if (w.probe_timeouts.get(name)) |status|
            print_report(out, " " ++ @tagName(name) ++ "_timeout_terminal={s}", .{status});
    }
    print_report(out, " invalid={}", .{w.invalid});
    for (w.errors[0..w.error_count], 0..) |entry, index|
        print_report(out, " cell_error_{d}={t}:{t}:{d}", .{ index, entry.source, entry.err, entry.count });
    if (w.errors_omitted != 0) print_report(out, " cell_errors_omitted={d}", .{w.errors_omitted});
    print_report(out, " rx_cutoff_observed={} ack_cutoff_observed={}", .{ stats.rx_aborted != 0, stats.acks_withheld != 0 });
    if (w.lifecycle_scan_active) print_report(out, " lifecycle_scan_active=true lifecycle_granted=inconclusive lifecycle_reason=slot_phase_unobserved", .{});
    if (stats.longest_radio_end_service_us != 0) print_report(out, " h8_ack_arm=inconclusive h8_reason=partial_dispatch_counter", .{});
    const stats_available = !ieee802154_only and radio_measured;
    inline for (@typeInfo(Stats).@"struct".field_names) |name| {
        const value = @field(stats, name);
        if (comptime std.mem.eql(u8, name, "longest_mask_site")) {
            print_report(out, " longest_mask_site={s}", .{if (stats_available and value != null) @tagName(value.?) else "na"});
        } else if (@TypeOf(value) == @FieldType(Stats, "longest_timer_entry")) {
            report_timer_entry(out, name, if (stats_available) value else null);
        } else {
            metric(out, if (comptime std.mem.eql(u8, name, "cancelled")) "slot_cancelled" else name, if (stats_available) @as(?u32, value) else null);
        }
    }
    print_report(out, "\r\n", .{});
}
