//! IEEE 802.15.4 peer mode for bench_turnaround.
const std = @import("std");
const coex_bench = @import("coex_bench.zig");
const qualification = @import("coex_qualification.zig");
const bench = @import("ieee802154_bench.zig");
const microzig = bench.microzig;
const hal = bench.hal;
const short = @import("coex_peer_options").short;

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable = bench.portable_options;
pub const esp_ieee802154_probe_peer = {};

comptime {
    bench.export_startup();
}

var device: bench.Driver = .{};
var heap: microzig.Allocator = undefined;

pub fn main() void {
    coex_bench.capture_start("ieee802154_coex_peer", 0);
    run() catch |err| bench.check_error("ieee802154_coex_peer", "execution", err);
}

fn run() !void {
    std.log.info("PEER coex send p to start", .{});
    const limit = hal.time.get_time_since_boot().to_us() + 15_000_000;
    while (hal.time.get_time_since_boot().to_us() < limit) {
        var command: [1]u8 = undefined;
        if (hal.usb_serial_jtag.read(&command) != 0 and command[0] == 'p') break;
        bench.pause_ms(1);
    } else return error.RoleTimeout;
    heap = try microzig.Allocator.init_with_heap(16 * 1024);
    const radio = try bench.open(&device, heap.allocator(), short);
    defer bench.retire(&device, "ieee802154_coex_peer", false);
    try exchange(radio);
}

fn exchange(radio: bench.Interface) !void {
    try radio.set_src_match_enabled(true);
    try radio.add_src_match(.{ .short = 1 });
    bench.Driver.probe_diagnostics.enable_data_reject_observation(&device);
    try radio.receive(bench.channel);
    std.log.info("PEER coex 802.15.4 ready channel={d} pan={x} short={d}", .{ bench.channel, bench.pan, short });
    var ledger: qualification.PeerLedger = .{};
    const observer: LedgerObserver = .{ .ledger = &ledger };
    var crc_data: u32 = 0;
    var park_result: ?struct { run: u8, seq: u8, acked: bool } = null;
    var recovery: ?struct { run: u8, seq: u8, frames: u8 = 0, crc_start: u32, closed: bool = false } = null;
    while (true) {
        const crc = bench.Driver.probe_diagnostics.crc_reject_counts(&device);
        if (crc.data != crc_data) {
            std.log.info("COEX peer_rx_crc run={d} rejected={d} total={d}", .{ ledger.run, crc.data -| crc_data, crc.data });
            crc_data = crc.data;
        }
        while (bench.poll_with_fault_log(radio)) |event| {
            if (event == .fault) return error.HardwareFault;
            if (event == .rx_error) {
                if (event.rx_error == .overrun and recovery != null and !recovery.?.closed)
                    return error.RecoveryObservationOverrun;
                observer.observe(event);
                continue;
            }
            if (event != .rx) continue;
            const bytes = event.rx.bytes;
            if (event.rx.fcs_ok and frame_is_recovery_control(bytes)) {
                const seq = bytes[2];
                const control_run = bytes[10];
                const command = bytes[9];
                const same = if (recovery) |window| window.seq == seq and window.run == control_run else false;
                if (command == 'W' and !same and (recovery == null or recovery.?.closed)) {
                    ledger.losses.complete = false;
                    recovery = .{ .run = control_run, .seq = seq, .crc_start = bench.Driver.probe_diagnostics.crc_reject_counts(&device).data };
                    // Observe the unfiltered channel, including legacy ACKs.
                    // Neither direction requests an ACK for this control exchange.
                    radio.set_promiscuous(true);
                    try radio.set_rx_on_when_idle(true);
                }
                if (recovery) |*window| {
                    if (window.seq == seq and window.run == control_run) {
                        if (command == 'Y' and !window.closed) {
                            const rejected = bench.Driver.probe_diagnostics.crc_reject_counts(&device).data -| window.crc_start;
                            window.frames +|= @intCast(@min(rejected, 255));
                            window.closed = true;
                            radio.set_promiscuous(false);
                            std.log.info("COEX recovery_peer run={d} seq={d} frames_or_crc={d} crc={d}", .{ control_run, seq, window.frames, rejected });
                        }
                        const verdict = bench.frame(short, 1, seq, false, .{ 'V', control_run }) ++
                            [2]u8{ command, window.frames };
                        // Duplicate control requests retrieve the same result.
                        bench.pause_ms(2);
                        const done = try send(radio, &verdict, control_run, "recovery_verdict");
                        try radio.receive(bench.channel);
                        std.log.info("COEX recovery_verdict run={d} seq={d} command={c} terminal={t}", .{
                            control_run, seq, command, done.status,
                        });
                        continue;
                    }
                }
            }
            if (recovery) |*window| {
                if (!window.closed) {
                    window.frames +|= 1;
                    std.log.warn("COEX recovery_air run={d} window={d} frame_seq={?d} len={d}", .{
                        window.run, window.seq, if (bytes.len >= 3) bytes[2] else null, bytes.len,
                    });
                    continue;
                }
            }
            if (bytes.len < 10 or bytes[7] != 1 or bytes[8] != 0) continue;
            const seq = bytes[2];
            const data_request = bytes.len == 10 and bytes[9] == 4;
            const first_summary = qualification.PeerLossEvidence.first_request_seq;
            const summary_request = bytes.len == 11 and bytes[9] == 'S' and (seq == first_summary or seq == first_summary + 1);
            if (is_ready(bytes) and event.rx.fcs_ok and event.rx.ack_sent) {
                if (ledger.run != bytes[10]) park_result = null;
                ledger.begin(bytes[10]);
                continue;
            }
            observer.observe(event);
            if (data_request and (!event.rx.fcs_ok or !event.rx.ack_sent or !event.rx.acked_with_frame_pending or ledger.run == 0)) {
                std.log.info("COEX data_request run={d} direction=154_peer seq={d} fcs_ok={} ack_sent={} pending={}", .{
                    ledger.run, seq, event.rx.fcs_ok, event.rx.ack_sent, event.rx.acked_with_frame_pending,
                });
                continue;
            }
            if (summary_request and (!event.rx.fcs_ok or !event.rx.ack_sent or ledger.run == 0 or bytes[10] != ledger.run)) {
                std.log.info("COEX summary_request run={d} expected_run={d} direction=154_peer seq={d} fcs_ok={} ack_sent={}", .{
                    bytes[10], ledger.run, seq, event.rx.fcs_ok, event.rx.ack_sent,
                });
                continue;
            }
            if (!event.rx.fcs_ok or !event.rx.ack_sent) {
                std.log.info("COEX peer_request_rejected run={d} seq={d} fcs_ok={} ack_sent={}", .{
                    ledger.run, seq, event.rx.fcs_ok, event.rx.ack_sent,
                });
                continue;
            }
            if (bytes.len == 11 and (bytes[9] == 'G' or bytes[9] == 'H')) {
                const trigger = bytes[9];
                const stimulus_run = bytes[10];
                bench.pause_ms(2);
                var request = bench.frame(short, 1, seq, true, .{ 'R', stimulus_run });
                if (trigger == 'H') request[1] = 0xa8;
                const stimulus = try coex_bench.send_settled_observed(radio, &request, observer);
                const status = if (stimulus.terminal) |terminal| terminal.status else null;
                park_result = .{ .run = stimulus_run, .seq = seq ^ 0x80, .acked = status == .acked };
                try radio.receive(bench.channel);
                std.log.info("COEX run={d} direction=park_peer seq={d} terminal={?t} timeout={}", .{ stimulus_run, seq, status, stimulus.timed_out });
                continue;
            }
            if (bytes.len == 11 and bytes[9] == 'Q') {
                const result = park_result orelse continue;
                if (result.seq != seq or result.run != bytes[10]) continue;
                const verdict = bench.frame(short, 1, seq, true, .{ 'V', result.run }) ++
                    [1]u8{@intFromBool(result.acked)};
                bench.pause_ms(2);
                const report = try coex_bench.send_settled_observed(radio, &verdict, observer);
                try radio.receive(bench.channel);
                std.log.info("COEX run={d} direction=park_verdict seq={d} terminal={?t} timeout={}", .{ result.run, seq ^ 0x80, if (report.terminal) |done| done.status else null, report.timed_out });
                continue;
            }
            if (summary_request) {
                const summary = bench.frame(short, 1, seq, true, .{ qualification.PeerLossEvidence.response_marker, ledger.run }) ++
                    [3]u8{ @intCast(@min(ledger.received.count(), 255)), @intCast(@min(ledger.echoed.count(), 255)), @intFromBool(ledger.losses.complete) } ++ ledger.losses.pages[seq - first_summary];
                bench.pause_ms(qualification.mac_turnaround_guard_us / 1000);
                const report = try coex_bench.send_settled_observed(radio, &summary, observer);
                const status = if (report.terminal) |terminal| terminal.status else null;
                bench.check("ieee802154_coex_peer", "summary_delivered", status == .acked, "run={d} direction=154_peer seq={d} unique={d} echoed={d} terminal={?t} timeout={} busy={}", .{
                    ledger.run, seq, ledger.received.count(), ledger.echoed.count(), status, report.timed_out, report.admission_busy,
                });
                continue;
            }
            if (ledger.sequence(bytes, true) == null) continue;
            const pending = event.rx.acked_with_frame_pending;
            ledger.received.set(seq);
            // For a data request remain within the portable response window.
            // Ordinary probes measure delivery after turnaround. Keep Pending
            // Data Requests on the original immediate-response path.
            if (!data_request) bench.pause_ms(qualification.mac_turnaround_guard_us / 1000);
            const reply = qualification.ScoredFrame.encode(bench.frame(short, 1, seq ^ 0x40, true, .{ 'E', ledger.run }));
            const result = try coex_bench.send_settled_observed(radio, &reply, observer);
            const status = if (result.terminal) |done| done.status else null;
            if (status == .acked) ledger.echoed.set(seq);
            if (status == .no_ack) ledger.losses.record(.echo_no_ack, seq);
            if (result.admission_busy) ledger.losses.record(.echo_admission_busy, seq);
            if (result.terminal != null and bench.Driver.probe_diagnostics.last_observation(&device).cause == .tx_coex)
                ledger.losses.record(.echo_tx_coex, seq);
            std.log.info("COEX run={d} direction=154_peer seq={d} ack={?t} pending={} unique={d} echoes={d}", .{
                ledger.run, seq, status, pending, ledger.received.count(), ledger.echoed.count(),
            });
        }
        bench.pause_ms(1);
    }
}

fn is_ready(bytes: []const u8) bool {
    return bytes.len == 11 and bytes[2] == 0xfc and bytes[7] == 1 and bytes[8] == 0 and bytes[9] == 'P';
}

const LedgerObserver = struct {
    ledger: *qualification.PeerLedger,

    pub fn observe(self: LedgerObserver, event: bench.Interface.Event) void {
        const ledger = self.ledger;
        const observation = bench.Driver.probe_diagnostics.last_observation(&device);
        switch (event) {
            .rx => |frame| {
                if (!frame.fcs_ok) {
                    ledger.losses.complete = false;
                    return;
                }
                // A ready frame drained during a send cannot start a ledger.
                if (frame.ack_sent and is_ready(frame.bytes)) ledger.losses.complete = false;
                const seq = ledger.sequence(frame.bytes, true) orelse return;
                ledger.losses.observe(seq);
                if (!frame.ack_sent) {
                    if (observation.cause) |cause| switch (cause) {
                        .own_ack_abort, .own_ack_coex => {
                            ledger.losses.record(.own_ack_interrupted, seq);
                            std.log.info("COEX peer_request_ack run={d} seq={d} cause={t}", .{ ledger.run, seq, cause });
                        },
                        else => {},
                    };
                } else if (frame.bytes.len == 10 and !frame.acked_with_frame_pending) {
                    ledger.losses.record(.response_suppressed, seq);
                }
            },
            .rx_error => |reason| switch (reason) {
                .overrun => ledger.losses.complete = false,
                .aborted, .fcs => {
                    if (observation.rejected_frame) |frame| {
                        const cause = observation.cause.?;
                        if (ledger.sequence(frame.bytes, cause != .data_crc)) |seq| {
                            ledger.losses.record(if (cause == .data_crc) .data_crc else .data_coex, seq);
                            return;
                        }
                    }
                    ledger.losses.complete = false;
                },
            },
            else => {},
        }
    }
};

fn send(radio: bench.Interface, bytes: []const u8, run_tag: u8, kind: []const u8) !bench.Interface.TxDone {
    const before = bench.Driver.probe_diagnostics.crc_reject_counts(&device);
    defer coex_bench.log_coex_crc(&device, before, run_tag, kind);
    return bench.send(radio, bytes, false);
}

fn frame_is_recovery_control(bytes: []const u8) bool {
    if (bytes.len != 11 or bytes[2] < 0xf0 or bytes[2] > 0xf7 or
        (bytes[9] != 'W' and bytes[9] != 'Y')) return false;
    const expected = bench.frame(1, short, bytes[2], false, .{ bytes[9], bytes[10] });
    return std.mem.eql(u8, bytes, &expected);
}
