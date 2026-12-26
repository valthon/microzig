//! ESP hardware test harness. The tested board is short 1 and its peer is
//! short 3. Both use channel 25 and PAN 0x1234. A peer role responds using
//! hardware ACK and also sends a known stream of requests to the test board.
const std = @import("std");
const cca_occupied = @import("bench_cca_occupied.zig");
const close_sweep = @import("bench_close_sweep.zig");
const energy_scan = @import("energy_scan_verdict.zig");
const timing_verdict = @import("bench_timing_verdict.zig");
const AckWaitEnd = timing_verdict.AckWaitEnd;
pub const microzig = @import("microzig");
pub const hal = microzig.hal;
const portable = hal.radio.ieee802154_portable;
const is_h2 = hal.compatibility.chip == .esp32_h2;
pub const Interface = microzig.drivers.base.IEEE802154_Radio;
pub const Driver = portable.Radio;
pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = hal.usb_serial_jtag.logger.log });

pub const channel = 25;
pub const pan = 0x1234;
var heap: microzig.Allocator = undefined;
var bench_device: Driver = .{};

pub const portable_options: hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1, .instrumented = true };

pub const Kind = enum { close, turnaround, ramp, cca_ed, watchdog, sfd_service_latency, sfd_service_latency_usj };

pub fn options() microzig.Options {
    return .{
        .cpu = .{ .interrupt_stack = .{ .enable = true, .size = @max(8192, portable.minimum_interrupt_stack) } },
        .interrupts = .{
            .interrupt29 = portable.interrupt_handler,
            .interrupt30 = if (is_h2) null else hal.radio.interrupt_handler,
            .interrupt31 = if (is_h2) null else hal.rtos.interrupt_handler,
        },
        .hal = .{
            // The bench drives prompts from these lines, so write them at once
            // instead of holding them until the next log call.
            .usb_serial_jtag_log_hold_size = 0,
            .rtos = .{ .enable = !is_h2 },
            .radio = .{
                .radios = .{ .wifi = false, .ieee802154 = true },
            },
        },
    };
}

pub fn pause_ms(ms: u32) void {
    if (is_h2) hal.time.sleep_ms(ms) else hal.rtos.sleep(.from_ms(ms));
}

pub fn export_startup() void {
    _ = microzig.export_startup();
}

pub fn open(device: *Driver, allocator: std.mem.Allocator, address: u16) !Interface {
    if (microzig.config.has_board and @hasDecl(microzig.board, "antenna")) {
        const antenna = @import("antenna_options").antenna;
        microzig.board.antenna.apply(@field(microzig.board.antenna.Selection, @tagName(antenna)));
    }
    try device.init(allocator);
    const radio = device.ieee802154_radio();
    radio.set_pan_id(pan);
    radio.set_short_address(address);
    try radio.set_tx_power(20);
    try radio.enable();
    return radio;
}

pub fn retire(handle: *Driver, suite: []const u8, expected_quarantine: bool) void {
    const radio = handle.ieee802154_radio();
    radio.disable() catch |err| {
        if (!expected_quarantine or err != error.HardwareFault) check_error(suite, "disable", err);
    };
    while (poll_with_fault_log(radio)) |_| {}
    const deinit_result = handle.deinit();
    if (expected_quarantine) {
        const refused = if (deinit_result) |_| false else |err| err == error.HardwareFault;
        check(suite, "quarantine", refused, "deinit_refused={}", .{refused});
    } else deinit_result catch |err| check_error(suite, "deinit", err);
}

pub fn frame(source: u16, destination: u16, seq: u8, ack: bool, payload: [2]u8) [11]u8 {
    return .{
        if (ack) 0x61 else 0x41,     0x88,              seq,
        @truncate(pan),              pan >> 8,          @truncate(destination),
        @truncate(destination >> 8), @truncate(source), @truncate(source >> 8),
        payload[0],                  payload[1],
    };
}

/// Turn the receiver off until `listen`. Turning the idle RX policy off as
/// well keeps it off after a TX, which `sleep` alone does not.
pub fn silence(radio: Interface) Interface.Error!void {
    try radio.sleep();
    try radio.set_rx_on_when_idle(false);
}

/// Receive on `on` until `silence`, also between frames and after a TX.
fn listen(radio: Interface, on: u8) Interface.Error!void {
    try radio.set_rx_on_when_idle(true);
    try radio.receive(on);
}

pub fn send(radio: Interface, bytes: []const u8, cca: bool) Interface.Error!Interface.TxDone {
    return radio.transmit_blocking(&.{
        .bytes = bytes,
        .channel = channel,
        .csma_ca = cca,
        .max_csma_backoffs = 0,
        .max_frame_retries = 0,
    }, 30_000, null);
}

pub fn check(suite: []const u8, name: []const u8, ok: bool, comptime fmt: []const u8, args: anytype) void {
    std.log.info("SELFTEST {s} {s} {s} " ++ fmt, .{ suite, name, if (ok) "PASS" else "FAIL" } ++ args);
}

pub fn check_error(suite: []const u8, name: []const u8, err: anyerror) void {
    check(suite, name, false, "error={s}", .{@errorName(err)});
}

pub fn report_polled_fault(fault: Interface.Fault) void {
    std.log.info("RADIO_FAULT reason={s} count={d}", .{ @tagName(fault.reason), fault.count });
}

pub fn poll_with_fault_log(radio: Interface) ?Interface.Event {
    const event = radio.poll() orelse return null;
    if (event == .fault) report_polled_fault(event.fault);
    return event;
}

pub fn main(comptime kind: Kind) void {
    const suite = "bench_" ++ @tagName(kind);
    run(kind, suite) catch |err| check_error(suite, "execution", err);
    std.log.info("SELFTEST {s} DONE", .{suite});
    while (true) pause_ms(1000);
}

fn run(comptime kind: Kind, suite: []const u8) !void {
    std.log.info("{s} channel=25 pan=0x1234 send p for peer, t for test", .{suite});
    if (kind == .ramp) std.log.info("Send q for the quiet control with the peer off", .{});
    if (kind == .close) std.log.info("Send i for the traced first interop transmit", .{});
    const limit = hal.time.get_time_since_boot().to_us() + 15_000_000;
    const role = while (hal.time.get_time_since_boot().to_us() < limit) {
        var command: [1]u8 = undefined;
        if (hal.usb_serial_jtag.read(&command) != 0) {
            if (command[0] == 'p' or command[0] == 't' or (kind == .close and command[0] == 'i') or
                (kind == .ramp and command[0] == 'q'))
                break command[0];
        }
        pause_ms(1);
    } else return error.RoleTimeout;
    heap = try microzig.Allocator.init_with_heap(16384);
    defer retire(&bench_device, suite, kind == .watchdog and bench_device.bench().force_reset_unverified);
    errdefer report_failure(suite, &bench_device, true);
    const peer = role == 'p';
    const radio = try open(&bench_device, heap.allocator(), if (peer) 3 else 1);
    if (kind == .close) bench_device.bench().diagnose = is_h2 or role == 'i' or peer;
    if (peer) {
        bench_device.bench().longest_ack = kind == .turnaround;
        if (kind == .turnaround) return run_turnaround_peer(radio);
        return run_peer(kind, radio, &bench_device);
    }
    if (role == 'i') {
        try first_interop_tx(suite, radio);
        try radio.disable();
        dump_trace(suite, bench_device.bench());
        return;
    }
    check(suite, "init", true, "channel={d}", .{channel});

    var trace_totals: TraceTotals = .{};
    switch (kind) {
        .close => try close(suite, radio, &bench_device, &trace_totals),
        .turnaround => try turnaround(suite, radio, &bench_device),
        .ramp => try ramp(suite, radio, &bench_device, role == 'q'),
        .cca_ed => try cca_ed(suite, radio, &bench_device),
        .watchdog => try watchdog(suite, radio, &bench_device),
        .sfd_service_latency => try sfd(suite, radio, &bench_device),
        .sfd_service_latency_usj => try sfd_usj(suite, radio, &bench_device),
    }
    if (kind != .watchdog or !bench_device.bench().force_reset_unverified) try radio.disable();
    const capture = bench_device.bench();
    trace_totals.add(capture);
    check(suite, "trace", trace_totals.dropped == 0, "samples={d} dropped={d}", .{ trace_totals.samples, trace_totals.dropped });
    dump_trace(suite, capture);
    observer_checks(kind, suite);
}

/// After a failed run: the pending fault, the radio state and the trace so far.
pub fn report_failure(suite: []const u8, device: *Driver, comptime traced: bool) void {
    const radio = device.ieee802154_radio();
    const pending = radio.fault_pending();
    std.log.info("SELFTEST {s} failure_state state={s} fault_pending={} reason={s} count={d}", .{
        suite, @tagName(radio.state()), pending.pending, if (pending.reason) |reason| @tagName(reason) else "none", pending.count,
    });
    if (traced) dump_trace(suite, device.bench());
}

fn dump_trace(suite: []const u8, capture: *const portable.Bench) void {
    if (capture.diagnose) {
        if (capture.h2_dma) |dma| {
            std.log.info("TRACE {s} event=h2_dma_access previous_mode={d} active_mode={d} apm_paths=0x{x}", .{
                suite, dma.previous_mode, dma.active_mode, dma.apm_paths,
            });
        }
        if (capture.h2_dma_fault) |dma| {
            std.log.info("TRACE {s} event=h2_dma_fault mode={d} tx_addr=0x{x} rx_addr=0x{x}", .{
                suite, dma.mode, dma.tx_address, dma.rx_address,
            });
            for (dma.exceptions, 0..) |entry, path| {
                std.log.info("TRACE {s} event=h2_apm path={d} status={d} master={d} mode={d} addr=0x{x}", .{
                    suite, path, entry.status, entry.master, entry.mode, entry.address,
                });
            }
        }
    }
    for (capture.trace()) |entry| {
        std.log.info("TRACE {s} event={s} us={d} arm={d} close={d} origin={s} quiet={} raw=0x{x} rx_reason={d} tx_reason={d} tx_state={d} tx_proc={d}", .{
            suite, @tagName(entry.point), entry.us, entry.arm, entry.close, @tagName(entry.origin), entry.quiet, entry.raw, entry.rx_reason, entry.tx_reason, entry.tx_state, entry.tx_proc,
        });
        if (entry.snapshot) |sample| {
            const dma_hex = if (sample.rx_dma_prefix) |bytes| std.fmt.bytesToHex(bytes, .lower) else undefined;
            std.log.info("TRACE {s} snapshot us={d} phase={s} role={s} target={d} guard_rx={?d} rx_status=0x{x} process=0x{x} rx_dma={s}", .{
                suite,           entry.us,         @tagName(sample.phase), if (sample.role) |role| @tagName(role) else "none",  sample.target,
                sample.guard_rx, sample.rx_status, sample.process,         if (sample.rx_dma_prefix != null) &dma_hex else "-",
            });
        }
    }
}

fn first_interop_tx(suite: []const u8, radio: Interface) !void {
    try radio.receive(channel);
    check(suite, "init", true, "channel={d} short=1", .{channel});
    const bytes = frame(1, 3, 1, true, .{ 'H', '2' });
    const result = try radio.transmit_blocking(&.{ .bytes = &bytes, .channel = channel, .csma_ca = false }, 30_000, null);
    std.log.info("SELFTEST {s} first_interop_tx status={s}", .{ suite, @tagName(result.status) });
}

const PeerPause = enum { none, keep_receiving, retire };

// `h` pauses a close peer. A CCA ED peer uses `h` for its quiet phase,
// so `x` retires it before another suite shares the channel.
fn peer_pause(kind: Kind, command: u8) PeerPause {
    return switch (kind) {
        .close => if (command == 'h') .keep_receiving else .none,
        .cca_ed => if (command == 'x') .retire else .none,
        else => .none,
    };
}

test "x retires the CCA ED flood and h leaves a close peer available for ACKs" {
    try std.testing.expectEqual(PeerPause.retire, peer_pause(.cca_ed, 'x'));
    try std.testing.expectEqual(PeerPause.none, peer_pause(.cca_ed, 'h'));
    try std.testing.expectEqual(PeerPause.keep_receiving, peer_pause(.close, 'h'));
    try std.testing.expectEqual(PeerPause.none, peer_pause(.cca_ed, 'a'));
    try std.testing.expectEqual(PeerPause.none, peer_pause(.turnaround, 'h'));
}

fn run_peer(comptime kind: Kind, radio: Interface, device: *Driver) !void {
    if (kind == .sfd_service_latency_usj) return run_usj_peer(radio, device);
    try radio.receive(channel);
    std.log.info("PEER ready channel=25 pan=0x1234 short=0x0003", .{});
    var dsn: u8 = timing_verdict.UsjSchedule.first_peer_dsn;
    var filter_left: u8 = 0;
    var filter_base: u8 = 0;
    var quiet = kind == .watchdog or kind == .cca_ed;
    if (kind == .cca_ed) std.log.info("PEER CCA quiet", .{});
    var cca_burst_end: ?u64 = null;
    var cca_occupied_until: u64 = 0;
    var cca_next_tx_us: ?u64 = null;
    while (true) {
        var sent_probe = false;
        var command: [1]u8 = undefined;
        const has_command = hal.usb_serial_jtag.read(&command) != 0;
        const requested = kind != .cca_ed and has_command and (command[0] == 's' or command[0] == 'a' or command[0] == 'e');
        if (has_command) switch (peer_pause(kind, command[0])) {
            .none => {},
            .keep_receiving => {
                quiet = true;
                std.log.info("PEER paused", .{});
            },
            .retire => return,
        };
        if (kind == .cca_ed) {
            if (cca_next_tx_us) |next| while (radio.now_us() < next) {};
            if ((has_command and command[0] == 'h') or
                (cca_burst_end != null and radio.now_us() >= cca_burst_end.?))
            {
                quiet = true;
                cca_burst_end = null;
                cca_next_tx_us = null;
                cca_occupied_until = 0;
                std.log.info("PEER CCA quiet", .{});
            }
        }
        if (kind == .close and has_command) switch (command[0]) {
            'm', 'n' => {
                quiet = true;
                filter_left = 8;
                filter_base = if (command[0] == 'm') 0xa0 else 0xb0;
            },
            else => {},
        };
        if (!quiet or requested or filter_left != 0) {
            const ack = if (requested) command[0] != 's' else kind != .ramp or dsn & 2 == 0;
            var bytes = frame(3, 1, dsn, ack, .{ 'P', 'R' });
            var matrix_first = false;
            if (requested and command[0] == 'e') bytes[1] = 0xa8;
            if (kind == .close and filter_left != 0) {
                const index: u3 = @intCast(8 - filter_left);
                matrix_first = index == 0;
                bytes[2] = filter_base | @as(u8, index);
                bytes[9..11].* = .{ 'F', 'M' };
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                device.bench().filter_probe = @fromBackingInt(index);
                filter_left -= 1;
                if (!portable.has_crc_injection and device.bench().filter_probe == .bad_crc) {
                    device.bench().filter_probe = .local;
                    continue;
                }
            }
            var burst: [125]u8 = undefined;
            var matrix_announcement: [12]u8 = undefined;
            const payload: []const u8 = if (kind == .cca_ed) blk: {
                // A full 4256-us PPDU followed by a 12-ms gap lets a long
                // scan distinguish peak energy from a duty-weighted mean.
                bytes[0] = 0x41;
                bytes[5..7].* = .{ 0xff, 0xff };
                // The nRF observer filters the normal 'PR' frames after
                // the chained request. Keep the opening 'PC' frames as
                // standalone CCA evidence and filter the rest of the train.
                if (radio.now_us() < cca_occupied_until) bytes[10] = 'C';
                @memcpy(burst[0..bytes.len], &bytes);
                @memset(burst[bytes.len..], 0xa5);
                break :blk &burst;
            } else if (kind == .close and matrix_first) blk: {
                // Advertise the transmitter's test-control capability on
                // the first valid probe, independently of the observed mask.
                matrix_announcement[0..11].* = bytes;
                matrix_announcement[11] = if (portable.has_crc_injection) 'C' else 'H';
                break :blk &matrix_announcement;
            } else &bytes;
            if (kind == .cca_ed and cca_next_tx_us != null) {
                const now = radio.now_us();
                if (now >= cca_burst_end.?) continue;
                cca_next_tx_us = now + CcaBurst.chained_period_us;
            }
            sent_probe = true;
            if (send(radio, payload, false)) |result| {
                if (kind == .close and requested)
                    std.log.info("PEER close_probe command={c} dsn={d} status={s}", .{ command[0], bytes[2], @tagName(result.status) });
                if (kind == .ramp) {
                    const predecessor_end = if (ack) blk: {
                        const reply = result.ack orelse break :blk null;
                        const stamp = reply.timestamp_us orelse break :blk null;
                        break :blk stamp + (reply.bytes.len + 3) * 32;
                    } else if (result.status == .sent and result.timestamp_us != null)
                        result.timestamp_us.? + (bytes.len + 3) * 32
                    else
                        null;
                    dsn +%= 1; // The second DSN always identifies the same trial.
                    if (predecessor_end) |end| {
                        // IEEE 802.15.4-2020 §§7.4.1, 7.5.1.3: 12-symbol
                        // SIFS for these short frames. Qualify from nRF air time.
                        const target = end + 192 - 98;
                        while (radio.now_us() < target) {}
                        bytes[2] = dsn;
                        _ = send(radio, &bytes, false) catch |err| switch (err) {
                            error.Busy => {},
                            else => return err,
                        };
                    }
                }
            } else |err| switch (err) {
                error.Busy => {},
                else => return err,
            }
            dsn +%= 1;
        }
        while (poll_with_fault_log(radio)) |event| {
            if (event == .fault) return error.HardwareFault;
            if (kind == .cca_ed and quiet and event == .rx and event.rx.fcs_ok and event.rx.ack_sent) {
                const train: CcaBurst = if (std.mem.eql(u8, event.rx.bytes, &CcaBurst.ed.request()))
                    .ed
                else if (std.mem.eql(u8, event.rx.bytes, &CcaBurst.chained.request()))
                    .chained
                else
                    continue;
                const duration = train.duration_us();
                const start_us = radio.now_us();
                cca_burst_end = start_us + duration;
                cca_next_tx_us = if (train == .chained) start_us else null;
                cca_occupied_until = if (train == .chained) start_us + CcaBurst.occupied_us else 0;
                quiet = false;
                std.log.info("PEER CCA burst phase={t} duration_us={d}", .{ train, duration });
            }
        }
        // Keep the current attempt and its preceding receive interval on failure.
        if (kind == .close and sent_probe) reset_trace(device);
        pause_ms(if (kind == .cca_ed) 12 else 30);
    }
}

fn run_usj_peer(radio: Interface, device: *Driver) !void {
    try radio.receive(channel);
    std.log.info("PEER ready channel=25 pan=0x1234 short=0x0003", .{});
    var nonce: ?u32 = null;
    var next_probe_us: u64 = 0;
    var dsn = timing_verdict.UsjSchedule.first_peer_dsn;
    while (true) {
        while (poll_with_fault_log(radio)) |event| switch (event) {
            .fault => return error.HardwareFault,
            .rx => |rx| {
                const start = frame(1, 0xffff, air_start_dsn, false, .{ 'A', 'S' });
                const finish = frame(1, 0xffff, air_finish_dsn, false, .{ 'A', 'S' });
                if (!rx.fcs_ok or rx.bytes.len != start.len + @sizeOf(u32)) continue;
                const tag = std.mem.readInt(u32, rx.bytes[start.len..][0..@sizeOf(u32)], .little);
                if (nonce == null and std.mem.eql(u8, rx.bytes[0..start.len], &start)) {
                    nonce = tag;
                    // Let the observer complete its opening reply burst.
                    next_probe_us = (try usj_now(radio, device)) + air_exchange_us;
                } else if (nonce == tag and std.mem.eql(u8, rx.bytes[0..finish.len], &finish)) {
                    return;
                }
            },
            else => {},
        };
        if (try usj_now(radio, device) < next_probe_us or nonce == null) continue;
        const probe = frame(3, 1, dsn, true, .{ 'P', 'R' });
        const launched = try usj_now(radio, device);
        _ = send(radio, &probe, false) catch |err| switch (err) {
            error.Busy => continue,
            else => return err,
        };
        next_probe_us = launched + timing_verdict.UsjSchedule.peer_period_us;
        dsn = timing_verdict.UsjSchedule.next_peer_dsn(dsn);
    }
}

fn run_turnaround_peer(radio: Interface) !void {
    try radio.receive(channel);
    std.log.info("PEER ready channel=25 pan=0x1234 short=0x0003", .{});
    while (true) {
        if ((read_decimal(1_000, 'b') orelse 0) == 'b') return run_ack_boundary_peer(radio);
        while (poll_with_fault_log(radio)) |event| {
            if (event == .fault) return error.HardwareFault;
            if (event != .rx or event.rx.bytes.len != 11 or !std.mem.eql(u8, event.rx.bytes[9..], "WP")) continue;
            // The trigger is from short 1. Give the peer's ACK request its
            // own DSN so a capture lookup cannot confuse the two frames.
            const dsn = event.rx.bytes[2] ^ 0x40;
            const enhanced = dsn >= 0xd0;
            var response = frame(3, 1, dsn, true, .{ 'W', 'P' });
            if (enhanced) {
                response[1] = 0xa8;
            } else {
                response[0] = 0x63; // Legacy Data Request.
                response[9] = 4;
            }
            pause_ms(2);
            const tx = try send(radio, if (enhanced) &response else response[0..10], false);
            std.log.info("PEER probe_dsn={d} status={s}", .{ dsn, @tagName(tx.status) });
            try radio.receive(channel);
        }
    }
}

fn run_ack_boundary_peer(radio: Interface) !void {
    try radio.receive(channel);
    std.log.info("PEER boundary mode ready", .{});
    while (true) {
        const item = poll_with_fault_log(radio) orelse continue;
        if (item == .fault) return error.HardwareFault;
        if (item != .rx or item.rx.bytes.len != 11) continue;
        const data = item.rx.bytes;
        if (!std.mem.eql(u8, data[9..], "TB")) continue;
        std.log.info("PEER boundary_dsn={d} request_sfd_us={?d} ack_sent={}", .{ data[2], item.rx.timestamp_us, item.rx.ack_sent });
    }
}

fn close_storage_peer_dsn(bytes: []const u8) ?u8 {
    if (bytes.len != 11) return null;
    const probe = frame(3, 1, bytes[2], true, .{ 'P', 'R' });
    return if (std.mem.eql(u8, bytes, &probe)) bytes[2] else null;
}

test "close storage distinguishes the peer probe from a CCA ED broadcast" {
    const probe = frame(3, 1, 0x59, true, .{ 'P', 'R' });
    const broadcast = frame(3, 0xffff, 0x17, false, .{ 'P', 'R' });
    var burst: [125]u8 = @splat(0xa5);
    burst[0..broadcast.len].* = broadcast;
    try std.testing.expectEqual(@as(?u8, 0x59), close_storage_peer_dsn(&probe));
    try std.testing.expectEqual(@as(?u8, null), close_storage_peer_dsn(&burst));
    try std.testing.expectEqual(@as(?u8, null), close_storage_peer_dsn(&broadcast));
}

fn close(suite: []const u8, radio: Interface, device: *Driver, trace_totals: *TraceTotals) !void {
    const capture = device.bench();
    capture.measure_quiet = true;
    try radio.receive(channel);
    var checked: usize = 0;
    for (0..12) |i| {
        pause_ms(4 + @as(u32, @intCast(i)));
        const result = radio.receive(channel + 1);
        if (result) |_| {
            checked += 1;
            try radio.receive(channel);
        } else |err| if (err != error.Busy) return err;
        while (radio.poll()) |event| {
            if (event == .fault) {
                check(suite, "retune_fault", false, "reason={s} count={d}", .{ @tagName(event.fault.reason), event.fault.count });
                return error.Aborted;
            }
        }
    }
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        capture.measure_quiet = false;
        capture.diagnose = true;
    }
    const quiet_stop_budget_us = 40; // Table 5, initial guard read through verified STOP.
    const count = capture.quiet_guard_count;
    const worst = capture.quiet_guard_worst;
    // Stop taking traffic during the guard dump so USB output cannot
    // prefill the queue before the storage interval starts.
    try silence(radio);
    while (poll_with_fault_log(radio)) |event| if (event == .fault) return error.Aborted;
    check(suite, "guard_stop", count != 0 and worst <= quiet_stop_budget_us, "max_us={d} limit_us={d} samples={d}", .{ worst, quiet_stop_budget_us, count });
    check(suite, "guard_trace", capture.lost == 0, "samples={d} dropped={d}", .{ capture.len, capture.lost });
    dump_close_stage(suite, device, "guard", trace_totals);
    // The next peer frames should fill the unpolled queue. The air observer
    // also checks the requests after this boundary have no ACK.
    try listen(radio, channel);
    pause_ms(630);
    const full_count = device.queued_event_count();
    var acked: usize = 0;
    var overruns: usize = 0;
    var foreign: usize = 0;
    var queued_dsns: [16]u8 = undefined;
    var queued_dsn_count: usize = 0;
    while (poll_with_fault_log(radio)) |event| switch (event) {
        .rx => |rx| {
            const dsn = close_storage_peer_dsn(rx.bytes) orelse {
                foreign += 1;
                continue;
            };
            if (rx.ack_sent) acked += 1;
            if (queued_dsn_count < queued_dsns.len) {
                queued_dsns[queued_dsn_count] = dsn;
                queued_dsn_count += 1;
            }
        },
        .rx_error => |err| {
            if (err == .overrun) overruns += 1;
        },
        .fault => return error.Aborted,
        else => {},
    };
    check(suite, "rx_storage", foreign == 0 and full_count == 16 and acked >= full_count and overruns == 1, "queued={d} acked={d} overruns={d}", .{ full_count, acked, overruns });
    if (foreign != 0) {
        check(suite, "rx_storage_isolation", false, "foreign_frames={d}", .{foreign});
        return error.UnexpectedCloseTraffic;
    }
    try silence(radio);
    const bytes = frame(1, 3, 0x40, false, .{ 'C', 'L' });
    const tx = try send(radio, &bytes, false);
    check(suite, "successor", tx.status == .sent, "retunes={d} status={s}", .{ checked, @tagName(tx.status) });
    std.log.info("CLOSE_QUEUE queued_peer_dsns={any} end_marker_dsn={d}", .{ queued_dsns[0..queued_dsn_count], bytes[2] });
    dump_close_stage(suite, device, "rx_storage", trace_totals);
    try listen(radio, channel);
    const filtered = hear_matrix(radio, 'm', 0xa0);
    if (radio.state() == .disabled) {
        // Keep the promiscuous matrix: it tells whether the stop follows a probe or the filter.
        check(suite, "filter_matrix_radio_up", false, "state=disabled", .{});
        try radio.enable();
    }
    try silence(radio);
    dump_close_stage(suite, device, "filter_ack", trace_totals);
    radio.set_promiscuous(true);
    try listen(radio, channel);
    const promiscuous = hear_matrix(radio, 'n', 0xb0);
    try silence(radio);
    dump_close_stage(suite, device, "promiscuous_no_ack", trace_totals);
    check_matrix(suite, "filter_ack", filtered, 0xa0, 0b0000_0011);
    check_matrix(suite, "promiscuous_no_ack", promiscuous, 0xb0, 0);
    try radio.disable();
    try radio.enable();
    radio.set_promiscuous(false);
    std.log.info("CLOSE send h to peer, then c to this board", .{});
    if ((read_decimal(20_000_000, 'c') orelse 0) != 'c') return error.PeerSetupTimeout;
    try wait_clear_channel(suite, radio, device);
    const chain = frame(1, 3, 0x41, false, .{ 'C', 'L' });
    const chain_tx = try send(radio, &chain, true);
    var chain_arm: ?u32 = null;
    var stages: u3 = 0;
    for (device.bench().trace()) |sample| switch (sample.point) {
        .cca_launch => {
            chain_arm = sample.arm;
            stages = 1;
        },
        .tx_sfd => if (sample.arm == chain_arm) {
            stages |= 2;
        },
        .tx_done => if (sample.arm == chain_arm) {
            stages |= 4;
        },
        else => {},
    };
    check(suite, "chained_tx_status_samples", chain_tx.status == .sent and stages == 7, "arm={?d} launch_sfd_done_mask={d} status={s}", .{ chain_arm, stages, @tagName(chain_tx.status) });
    dump_close_stage(suite, device, "chained_tx", trace_totals);

    for ([_]CloseProducer{ .tx_sfd, .tx_done, .peer, .ed, .cca, .rx, .own_ack, .enhanced_own_ack }) |producer| {
        try sweep_close(suite, radio, device, producer, trace_totals);
    }
}

const TraceTotals = struct {
    samples: usize = 0,
    dropped: usize = 0,

    fn add(self: *TraceTotals, capture: *const portable.Bench) void {
        self.samples +|= capture.len;
        self.dropped +|= capture.lost;
    }
};

/// Called with the MAC quiescent.
fn dump_close_stage(suite: []const u8, device: *Driver, stage: []const u8, trace_totals: *TraceTotals) void {
    const capture = device.bench();
    trace_totals.add(capture);
    std.log.info("CLOSE_TRACE stage={s} samples={d} dropped={d}", .{ stage, capture.len, capture.lost });
    dump_trace(suite, capture);
    reset_trace(device);
}

const CloseProducer = enum {
    tx_sfd,
    tx_done,
    peer,
    ed,
    cca,
    rx,
    own_ack,
    enhanced_own_ack,

    fn owes_ack(self: CloseProducer) bool {
        return self == .own_ack or self == .enhanced_own_ack;
    }

    fn terminal(self: CloseProducer) u13 {
        return switch (self) {
            .tx_sfd => 1 << 11,
            .tx_done => 1,
            .peer => 1 << 3,
            .ed, .cca => 1 << 6,
            .rx => 1 << 1,
            .own_ack, .enhanced_own_ack => 1 << 2,
        };
    }

    fn center(self: CloseProducer) u32 {
        return switch (self) {
            .tx_sfd => 256 + 160,
            .tx_done => 98 + 19 * 32,
            .peer => 98 + 19 * 32 + 192 + 352,
            .ed, .cca => 224,
            .rx => (11 + 3) * 32,
            .own_ack, .enhanced_own_ack => unreachable,
        };
    }
};

const CloseResult = struct {
    coverage: ?close_sweep.Coverage,
    owed_ack: bool = false,
    correct: bool = true,
    successor_retry_acked: bool = false,
};

fn sweep_close(suite: []const u8, radio: Interface, device: *Driver, producer: CloseProducer, trace_totals: *TraceTotals) !void {
    var early: usize = 0;
    var before_stop: usize = 0;
    var at_final: usize = 0;
    var absent: usize = 0;
    var late: usize = 0;
    var owed: usize = 0;
    var errors: usize = 0;
    var successor_retry_acked: usize = 0;
    // Include a close at RX_DONE and later closes that can drain an owed ACK.
    const ack_delays = [_]u32{ 268, 338, 378, 408, 428, 448, 528 };
    const grid = if (producer.owes_ack()) ack_delays else close_sweep.original_grid(producer.center());
    var search: close_sweep.Search = .{ .seed_delays = &grid };
    var i: usize = 0;
    while (true) : (i += 1) {
        if (producer.owes_ack() and i == grid.len) break;
        const delay = search.next() orelse break;
        const result = try close_trial(suite, radio, device, producer, delay, search.stop_padding(delay), i);
        dump_close_stage(suite, device, @tagName(producer), trace_totals);
        if (result.coverage) |coverage| switch (coverage) {
            .before_final => early += 1,
            .before_stop => before_stop += 1,
            .at_final => at_final += 1,
            .absent => absent += 1,
            .after_final => late += 1,
        };
        owed += @intFromBool(result.owed_ack);
        errors += @intFromBool(!result.correct);
        successor_retry_acked += @intFromBool(result.successor_retry_acked);
        if (!producer.owes_ack()) search.observe(delay, result.coverage);
    }
    // Verified STOP leaves no live producer to earn a later terminal.
    // The host matrix injects stale latches at that boundary.
    if (!producer.owes_ack())
        check(suite, "hardware_close_service", early != 0 and absent != 0 and errors == 0, "producer={s} before_final={d} canceled={d} errors={d}", .{ @tagName(producer), early, absent, errors });
    const covered = if (producer.owes_ack())
        owed != 0
    else
        early + before_stop + at_final != 0 and absent != 0;
    check(suite, "hardware_close_sweep", covered and errors == 0, "producer={s} before_final={d} at_final={d} canceled={d} after_final={d} owed_ack={d} errors={d} before_stop={d} successor_retry_acked={d}", .{ @tagName(producer), early, at_final, absent, late, owed, errors, before_stop, successor_retry_acked });
}

fn close_trial(suite: []const u8, radio: Interface, device: *Driver, producer: CloseProducer, delay: u32, stop_padding: u32, index: usize) !CloseResult {
    const bench = device.bench();
    bench.delay_before_guard_us = if (producer.owes_ack()) 32 else 0;
    bench.delay_before_stop_us = stop_padding;
    bench.delay_after_final_us = 24;
    bench.retain_own_ack_latch = producer.owes_ack();
    defer bench.retain_own_ack_latch = false;
    const bytes = frame(1, 3, 0x60 + @as(u8, @intCast(index)), producer == .peer, .{ 'C', 'L' });
    if (producer == .tx_sfd) try wait_clear_channel(suite, radio, device);

    const rx_arm = if (producer == .rx or producer.owes_ack()) blk: {
        // Another device's frame can end a trial before its own probe is
        // sent. Let that probe pass with the receiver off, so that the next
        // trial does not receive it.
        pause_ms(250);
        try listen(radio, channel);
        std.log.info("CLOSE producer={s} delay_us={d} send {c} to peer now", .{
            @tagName(producer), delay, @as(u8, if (producer == .rx) 's' else if (producer == .enhanced_own_ack) 'e' else 'a'),
        });
        const arm = try close_received_frame(radio, device, delay);
        if (producer == .enhanced_own_ack)
            std.log.info("CLOSE_STAGE producer=enhanced_own_ack stage=rx_closed", .{});
        break :blk @as(?u32, arm);
    } else blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        switch (producer) {
            .tx_sfd, .tx_done, .peer => try radio.transmit(&.{
                .bytes = &bytes,
                .channel = channel,
                .csma_ca = producer == .tx_sfd,
                .max_csma_backoffs = 0,
                .max_frame_retries = 0,
            }),
            .ed => try radio.energy_scan(channel + 1, 128),
            .cca => try radio.cca(),
            else => unreachable,
        }
        if (producer == .peer and delay >= 760) {
            // Wait for the data terminal and bring the reducer to the MAC's
            // peer-ACK receive phase while the peer is still turning around.
            hal.time.sleep_us(760);
            if (radio.rssi()) |_| {} else |err| switch (err) {
                error.InvalidState, error.Busy => {},
                else => return err,
            }
            hal.time.sleep_us(delay - 760);
        } else hal.time.sleep_us(delay);
        try silence(radio);
        break :blk null;
    };

    bench.delay_before_guard_us = 0;
    bench.delay_before_stop_us = 0;
    bench.delay_after_final_us = 0;
    const launch: TracePoint = switch (producer) {
        .tx_sfd => .cca_launch,
        .tx_done, .peer => .tx_launch,
        .ed, .cca => .ed_start,
        .rx, .own_ack, .enhanced_own_ack => .rx_start,
    };
    const arm = rx_arm orelse for (bench.trace()) |sample| {
        if (sample.point == launch) break sample.arm;
    } else return error.BenchTerminalMissing;
    const close_id = bench.trace_close;
    const mask = producer.terminal();
    const rx_done_mask = CloseProducer.rx.terminal();
    const own_ack_done_mask = CloseProducer.own_ack.terminal();
    var evidence: close_sweep.Evidence = .{};
    var stop_raw: ?u13 = null;
    var saw_retired = false;
    var saw_final = false;
    var saw_stale = false;
    var drained_ack = false;
    var ack_written = false;
    var clear_verified = false;
    var service_raw: u13 = 0;
    var service_rx_done = false;
    var rx_rejected = false;
    var assessment: ?close_sweep.CcaTerminal = null;
    var ack_terminal: ?close_sweep.AckTerminal = null;
    var measurement_aborted = false;
    var measurement_completed = false;
    var peer_ack_rejected = false;
    var peer_earned = false;
    var final_raw: u13 = 0;
    var final_rx_reason: u5 = 0;
    var stale_raw: u13 = 0;
    for (bench.trace()) |entry| {
        if (entry.arm != arm) continue;
        const final = entry.point == .final and entry.close == close_id and saw_retired;
        if (entry.point == .service or entry.point == .guard or entry.point == .ack_drain or final) {
            const rx_abort = if (entry.raw & (1 << 4) != 0) entry.rx_reason else null;
            const tx_abort = if (entry.raw & (1 << 5) != 0) entry.tx_reason else null;
            evidence.note_aborts(rx_abort, tx_abort, final);
            const rx_reason = rx_abort orelse 0;
            const tx_reason = tx_abort orelse 0;
            const rx_ended = entry.raw & rx_done_mask != 0;
            // The frame that ends with RX_RESTART (9) latched is the one the MAC restarted for.
            const restarted = !final and rx_reason == 9 and rx_ended and entry.raw & own_ack_done_mask == 0;
            const rejected = !restarted and ((rx_reason >= 2 and rx_reason <= 9) or (!final and rx_reason == 1));
            rx_rejected = rejected or (rx_rejected and !rx_ended);
            if (!final and !rejected and rx_ended) service_rx_done = true;
            if (producer == .tx_sfd and assessment == null) assessment = close_sweep.CcaTerminal.from_reason(tx_reason);
            if (producer.owes_ack() and !rejected and ack_terminal == null)
                ack_terminal = close_sweep.AckTerminal.from_snapshot(entry.raw & mask != 0, rx_reason);
            if ((producer == .ed or producer == .cca) and !measurement_completed) {
                measurement_aborted = measurement_aborted or (rx_reason == 24 or rx_reason == 26);
                measurement_completed = !measurement_aborted and entry.raw & mask != 0;
            }
            if (producer == .peer and entry.raw & mask != 0) {
                if (close_sweep.peer_ack_earned(true, tx_abort))
                    peer_earned = true
                else
                    peer_ack_rejected = true;
            }
        }
        if ((entry.point == .service or entry.point == .guard) and !saw_final) {
            service_raw |= entry.raw;
        }
        if (stop_raw == null and ((entry.point == .legacy_pending and producer == .own_ack) or
            (entry.point == .enhanced_notify and producer == .enhanced_own_ack))) ack_written = true;
        if (entry.close != close_id) continue;
        switch (entry.point) {
            .stale_cleared => if (saw_stale) {
                clear_verified = entry.raw & mask == 0;
            },
            .ack_drain => if (stop_raw == null and entry.raw & mask != 0) {
                drained_ack = true;
            },
            .stop => {
                stop_raw = entry.raw;
                evidence.note_pre_command(entry.raw);
            },
            .retired => saw_retired = stop_raw != null,
            .final => {
                saw_final = saw_retired;
                final_raw = entry.raw;
                final_rx_reason = entry.rx_reason;
            },
            .stale_clear => if (saw_final) {
                stale_raw = entry.raw;
                saw_stale = true;
            },
            else => {},
        }
    }
    const saw_stop = stop_raw != null;
    evidence.serviced = service_raw & mask != 0 or drained_ack;
    evidence.pre_stop = if (stop_raw) |raw| raw & mask != 0 else null;
    evidence.final = saw_final and final_raw & mask != 0;
    evidence.stale = saw_stale and stale_raw & mask != 0;
    evidence.cleared = saw_stale and clear_verified;
    const tx_done = (service_raw | final_raw) & 1 != 0;
    const excluded = switch (producer) {
        .tx_sfd => assessment != null,
        .ed, .cca => measurement_aborted,
        .rx => rx_rejected,
        .peer => peer_ack_rejected and !peer_earned,
        else => false,
    };
    var result = CloseResult{
        .coverage = if (excluded) null else evidence.coverage(),
        .owed_ack = producer.owes_ack() and ack_written and drained_ack and ack_terminal == .done,
        .correct = if (producer.owes_ack())
            !saw_stop or (saw_final and saw_stale and clear_verified and (!drained_ack or stale_raw & mask != 0))
        else
            !saw_stop or (saw_final and saw_stale and clear_verified),
    };
    const earned = (service_raw | final_raw) & mask != 0;
    const final_rx_done = saw_final and final_raw & rx_done_mask != 0 and !(final_rx_reason >= 2 and final_rx_reason <= 9);
    const rx_done = service_rx_done or final_rx_done;
    const own_ack = if (producer.owes_ack()) (close_sweep.OwnAckEvidence{
        .rx_done = rx_done,
        .rx_rejected = rx_rejected,
        .verified_stop = saw_final,
        .stopped_rx_done = final_rx_done and !service_rx_done and
            final_raw & (1 << 4) != 0 and (final_rx_reason == 1 or final_rx_reason == 17), // RX_STOP or TX_ACK_STOP
        .enhanced = producer == .enhanced_own_ack,
        .ack_written = ack_written,
        .terminal = ack_terminal,
    }).outcome() else null;
    if (producer.owes_ack() and own_ack == null) result.correct = false;
    var rx_dsn: ?u8 = null;
    var starts: usize = 0;
    var terminals: usize = 0;
    while (poll_with_fault_log(radio)) |item| switch (item) {
        .fault => result.correct = false,
        .tx_started => starts += 1,
        .tx_done => |tx| {
            terminals += 1;
            const wanted: Interface.TxStatus = switch (producer) {
                .tx_sfd => if (assessment) |terminal| switch (terminal) {
                    .failed => .failed,
                    .busy => .channel_access_failure,
                } else if (tx_done) .sent else .aborted,
                .tx_done => if (earned) .sent else .aborted,
                .peer => if (peer_earned) .acked else blk: {
                    break :blk if ((service_raw | final_raw) & 1 != 0) .no_ack else .aborted;
                },
                else => return error.UnexpectedBenchEvent,
            };
            result.correct = result.correct and tx.status == wanted and (wanted != .acked or tx.ack != null);
        },
        .energy_scan_done => {
            terminals += 1;
            result.correct = result.correct and producer == .ed and measurement_completed;
        },
        .energy_scan_failed => |err| {
            terminals += 1;
            result.correct = result.correct and producer == .ed and !measurement_completed and err == error.Aborted;
        },
        .cca_done => |outcome| {
            terminals += 1;
            result.correct = result.correct and producer == .cca and
                (if (outcome) |_| measurement_completed else |err| !measurement_completed and err == error.Aborted);
        },
        .rx => |rx| {
            terminals += 1;
            if (producer.owes_ack()) {
                if (rx.bytes.len == 11) {
                    var wanted = frame(3, 1, rx.bytes[2], true, .{ 'P', 'R' });
                    if (producer == .enhanced_own_ack) wanted[1] = 0xa8;
                    if (std.mem.eql(u8, rx.bytes, &wanted)) rx_dsn = rx.bytes[2];
                }
                result.correct = result.correct and rx_done and rx_dsn != null and
                    rx.ack_sent == (own_ack == .acked) and !rx.acked_with_frame_pending;
            } else result.correct = result.correct and producer == .rx and rx_done;
        },
        .rx_error => result.correct = false,
    };
    const expected: usize = if (producer.owes_ack() or producer == .rx)
        @intFromBool(rx_done)
    else
        1;
    // Let the peer finish its previous exchange and restore RX before
    // requiring the fresh ACK. The longest supported ACK wait is 4512 us.
    if (producer == .peer or producer == .rx or producer.owes_ack()) {
        pause_ms(6);
    } else if ((producer == .tx_sfd or producer == .tx_done) and saw_stop and !tx_done and assessment == null) {
        // Allow a full PPDU after a possible truncation, even before TX_SFD
        // was visible. IEEE 802.15.4-2020 §§7.2, 10.1.4 and 12.3.3.
        hal.time.sleep_us((6 + bytes.len + Interface.fcs_len) * 32);
    }
    const next = frame(1, 3, bytes[2] +% 0x10, true, .{ 'N', 'X' });
    if (producer == .enhanced_own_ack)
        std.log.info("CLOSE_STAGE producer=enhanced_own_ack stage=successor_tx", .{});
    const successor = try send(radio, &next, false);
    const successor_arm = bench.trace_arm;
    const successor_ack = if (successor.ack) |ack| ack.bytes.len == 3 and ack.bytes[2] == next[2] else false;
    if (successor.status == .no_ack) {
        pause_ms(6);
        var retry = next;
        retry[2] +%= 0x40;
        if (send(radio, &retry, false)) |tx| {
            const retry_arm = bench.trace_arm;
            const matched = if (tx.ack) |ack| ack.bytes.len == 3 and ack.bytes[2] == retry[2] else false;
            result.successor_retry_acked = tx.status == .acked and matched and
                arm != successor_arm and arm != retry_arm and successor_arm != retry_arm;
            std.log.info("CLOSE_SUCCESSOR_RETRY dsn={d} arm={d} status={s} ack={}", .{ retry[2], retry_arm, @tagName(tx.status), matched });
        } else |err| {
            std.log.info("CLOSE_SUCCESSOR_RETRY dsn={d} error={s}", .{ retry[2], @errorName(err) });
        }
    }
    result.correct = result.correct and terminals == expected and arm != successor_arm and
        ((successor.status == .acked and successor_ack) or result.successor_retry_acked);
    if (producer == .tx_sfd) result.correct = result.correct and
        (if (assessment != null) starts == 0 and !earned and !tx_done else starts == @intFromBool(earned or tx_done));
    check(suite, "hardware_close_sample", result.correct, "producer={s} delay_us={d} arm={d} close={d} coverage={?s} stop={} service_raw=0x{x} final_raw=0x{x} stale_raw=0x{x} clear_verified={} terminals={d} successor_dsn={d} successor_arm={d} successor_ack={} pre_stop_raw={?x} own_ack={?s} rx_dsn={?d} stop_padding_us={d}", .{
        @tagName(producer),                                 delay,       arm,           close_id,      if (result.coverage) |coverage| @tagName(coverage) else null,
        saw_stop,                                           service_raw, final_raw,     stale_raw,     clear_verified,
        terminals,                                          next[2],     successor_arm, successor_ack, stop_raw,
        if (own_ack) |outcome| @tagName(outcome) else null, rx_dsn,      stop_padding,
    });
    return result;
}

/// Other transmitters make CCA-gated trials inconclusive. A CCA that stays
/// busy on a channel this reports as quiet still fails the sweep.
fn wait_clear_channel(suite: []const u8, radio: Interface, device: *Driver) !void {
    const threshold = try radio.get_cca_threshold();
    const deadline = radio.now_us() + 10_000_000;
    var busy: usize = 0;
    var loudest: i8 = std.math.minInt(i8);
    while (true) {
        const peak = try radio.energy_scan_blocking(channel, 128, 20_000, null);
        if (peak < threshold) break;
        busy += 1;
        loudest = @max(loudest, peak);
        if (radio.now_us() >= deadline) {
            check(suite, "clear_channel", false, "busy_scans={d} peak_dbm={d} threshold_dbm={d}", .{ busy, loudest, threshold });
            break;
        }
        reset_trace(device);
        pause_ms(1);
    }
    if (busy != 0) std.log.info("CLOSE channel busy_scans={d} peak_dbm={d}", .{ busy, loudest });
    reset_trace(device);
}

fn close_received_frame(radio: Interface, device: *Driver, delay: u32) !u32 {
    for (0..500) |_| {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (radio.state() == .disabled) return error.Aborted;
        // The interrupt handler can consume an SFD between polls.
        var samples = std.mem.reverseIterator(device.bench().trace());
        while (samples.next()) |sample| {
            if (sample.point != .rx_sfd or sample.arm != device.bench().trace_arm) continue;
            hal.time.sleep_us(delay -| (radio.now_us() -| sample.us));
            try silence(radio);
            return sample.arm;
        }
        if (device.bench_bracket_sfd(true, 0, 20_000)) |bracket| {
            hal.time.sleep_us(delay);
            try silence(radio);
            return bracket.arm;
        }
    }
    return error.BenchTerminalMissing;
}

const Matrix = struct {
    seen: u8 = 0,
    ack: u8 = 0,
    fault: bool = false,
    required_probes: ?u8 = null,
};

fn hear_matrix(radio: Interface, command: u8, base: u8) Matrix {
    std.log.info("CLOSE send {c} to peer now for DSNs 0x{x}..0x{x}", .{ command, base, base + 7 });
    const end = radio.now_us() + 5_000_000;
    var local: Matrix = .{};
    while (radio.now_us() < end) {
        while (radio.poll()) |event| switch (event) {
            .rx => |rx| {
                std.log.info("CLOSE_MATRIX rx dsn={d} fc={x} mac_bytes={d} ack_sent={} stamped={}", .{
                    if (rx.bytes.len >= 3) rx.bytes[2] else 0,
                    if (rx.bytes.len >= 2) std.mem.readInt(u16, rx.bytes[0..2], .little) else 0,
                    rx.bytes.len,
                    rx.ack_sent,
                    rx.timestamp_us != null,
                });
                if (rx.bytes.len < 3 or rx.bytes[2] & 0xf8 != base) continue;
                if (rx.bytes[2] == base and rx.bytes.len == 12 and std.mem.eql(u8, rx.bytes[9..11], "FM"))
                    local.required_probes = switch (rx.bytes[11]) {
                        'C' => 0xff,
                        'H' => 0xf7,
                        else => null,
                    };
                const bit = @as(u8, 1) << @as(u3, @truncate(rx.bytes[2]));
                local.seen |= bit;
                if (rx.ack_sent) local.ack |= bit;
            },
            .rx_error => |err| std.log.info("CLOSE_MATRIX rx_error {s}", .{@tagName(err)}),
            .fault => |fault| {
                std.log.info("CLOSE_MATRIX fault reason={s} count={d}", .{ @tagName(fault.reason), fault.count });
                local.fault = true;
            },
            else => |other| std.log.info("CLOSE_MATRIX event {s}", .{@tagName(other)}),
        };
        pause_ms(1);
    }
    const pending = radio.fault_pending();
    std.log.info("CLOSE_MATRIX end state={s} fault_pending={} reason={s} count={d}", .{
        @tagName(radio.state()), pending.pending, if (pending.reason) |reason| @tagName(reason) else "none", pending.count,
    });
    return local;
}

fn check_matrix(suite: []const u8, case: []const u8, local: Matrix, base: u8, expected: u8) void {
    const required = local.required_probes orelse 0;
    std.log.info("OBSERVE {s} {s} DSNs 0x{x}..0x{x} enter decimal air probe mask then ACK mask, bit 0 for first DSN", .{ suite, case, base, base + 7 });
    const probes = read_decimal(observer_timeout, null);
    const ack = if (probes != null) read_decimal(observer_timeout, null) else null;
    check(suite, case, required != 0 and probes == required and ack == expected and local.ack == expected and !local.fault, "air_probe_mask={?d} required={d} air_ack_mask={?d} expected={d} local_seen_mask={d} local_ack_mask={d} fault={}", .{
        probes, required, ack, expected, local.seen, local.ack, local.fault,
    });
}

fn turnaround(suite: []const u8, radio: Interface, device: *Driver) !void {
    const nonce: u32 = @truncate(radio.now_us());
    const reference_start = try exchange_air_clock(radio, device, air_start_dsn, nonce);
    try listen(radio, channel);
    const probes = try ack_cutoff_probes(radio, device);
    try listen(radio, channel);
    const bytes = frame(1, 3, 0x41, true, .{ 'T', 'A' });
    const tx = try send(radio, &bytes, false);
    const legacy_matched = matches_peer_ack(tx, bytes[2], 3);
    var v2 = frame(1, 3, 0x45, true, .{ 'T', 'A' });
    v2[1] = 0xa8;
    reset_trace(device);
    const enhanced_tx = try send(radio, &v2, false);
    const enhanced_matched = matches_peer_ack(enhanced_tx, v2[2], 125);
    dump_trace(suite, device.bench());
    try silence(radio);
    const reference_end = try exchange_air_clock(radio, device, air_finish_dsn, nonce);
    const air = try init_air_clock(suite, reference_start, reference_end);
    try require_observer_capture(suite, nonce);
    try check_ack_setup_cutoff(suite, air, "legacy_pending", &probes[0]);
    try check_ack_setup_cutoff(suite, air, "enhanced_notify", &probes[1]);
    try check_peer_ack_air(suite, "peer_rx", air, bytes[2], 3, legacy_matched, tx.timestamp_us);
    try check_peer_ack_air(suite, "full_enhanced_peer_ack", air, v2[2], 125, enhanced_matched, enhanced_tx.timestamp_us);
    try silence(radio);
    for ([_]u8{ 0x88, 0xa8 }, [_]u16{ 54, 282 }) |version, symbols| {
        var missing = frame(1, 0x99, @truncate(symbols), true, .{ 'T', 'O' });
        missing[1] = version;
        reset_trace(device);
        const timeout = try send(radio, &missing, false);
        const trace = device.bench().trace();
        const arm = tx_trace_arm(trace, timeout.timestamp_us) orelse return error.BenchTerminalMissing;
        const end = AckWaitEnd.find(trace, arm);
        check(suite, "unanswered_wait", timeout.status == .no_ack and end != null and end.?.in_time(symbols), "symbols={d} ended_by={s} us={d} status={s}", .{
            symbols, if (end) |by| @tagName(by) else "none", if (end) |by| by.us() else 0, @tagName(timeout.status),
        });
    }
    std.log.info("TURNAROUND send b to peer, then c to this board", .{});
    if (read_decimal(observer_timeout, 'c') == null) return error.PeerSetupTimeout;
    try check_ack_boundary(suite, radio, device, 0x88, 0xb0, &.{ 26, 32, 36, 40, 46, 54 });
    try check_ack_boundary(suite, radio, device, 0xa8, 0xb8, &.{ 262, 270, 274, 278, 280, 282 });
}

fn matches_peer_ack(tx: Interface.TxDone, dsn: u8, expected: usize) bool {
    const ack = tx.ack orelse return false;
    return tx.status == .acked and ack.fcs_ok and ack.bytes.len == expected and ack.bytes[2] == dsn;
}

const PeerAckAir = struct {
    request_sfd: u64,
    ack_sfd: u64,
    ack_bytes: u64,

    fn ack_start_from_request_end(self: PeerAckAir) ?u64 {
        // The request is 11 MAC bytes and the timestamp marks the end of SFD.
        const request_tail_and_ack_preamble = (11 + 3) * 32 + 160;
        if (self.ack_sfd <= self.request_sfd or self.ack_sfd - self.request_sfd < request_tail_and_ack_preamble)
            return null;
        return self.ack_sfd - self.request_sfd - request_tail_and_ack_preamble;
    }
};

fn observe_peer_ack(suite: []const u8, case: []const u8, dsn: u8) !?PeerAckAir {
    std.log.info("OBSERVE {s} {s} dsn={d} enter good-FCS request SFD, matching good-FCS ACK SFD, and ACK MAC bytes (0 for missing or ambiguous evidence)", .{ suite, case, dsn });
    const request_sfd = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
    const ack_sfd = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
    const ack_bytes = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
    if (request_sfd == 0 or ack_sfd == 0 or ack_bytes == 0) {
        std.log.info("SELFTEST {s} {s} UNQUALIFIED dsn={d} request_sfd_us={d} ack_sfd_us={d} ack_mac_bytes={d}", .{ suite, case, dsn, request_sfd, ack_sfd, ack_bytes });
        return null;
    }
    return .{ .request_sfd = request_sfd, .ack_sfd = ack_sfd, .ack_bytes = ack_bytes };
}

fn check_peer_ack_air(suite: []const u8, case: []const u8, air: AirClock, dsn: u8, expected: usize, matched: bool, tx_sfd: ?u64) !void {
    const observed = try observe_peer_ack(suite, case, dsn) orelse return;
    const request_sfd = air.map(observed.request_sfd) orelse return error.AirReferenceRange;
    const turnaround_us = observed.ack_start_from_request_end() orelse 0;
    check(suite, case, matched and observed.ack_bytes == expected and tx_sfd != null and
        request_sfd.service_possible(tx_sfd.?, 1, 64) and
        turnaround_us >= 190 and turnaround_us <= 208, "dsn={d} ack_mac_bytes={d} matched={} air_turnaround_us={d}", .{ dsn, observed.ack_bytes, matched, turnaround_us });
}

const setup_delays = [_]u32{ 0, 16, 32, 48, 64, 80, 112, 144, 176, 208 };
const WriteObservation = struct { dsn: u8, arm: u32, us: u64, rx_done_us: u64, delay_us: u32 };

fn ack_cutoff_probes(radio: Interface, device: *Driver) ![2][setup_delays.len]WriteObservation {
    var probes: [2][setup_delays.len]WriteObservation = undefined;
    for (&probes, 0..) |*samples, kind| {
        const point: TracePoint = if (kind == 0) .legacy_pending else .enhanced_notify;
        for (samples, setup_delays, 0..) |*sample, delay, index| {
            try silence(radio);
            reset_trace(device);
            const dsn: u8 = @intCast(0xc0 + 16 * kind + index);
            const trigger = frame(1, 3, dsn ^ 0x40, false, .{ 'W', 'P' });
            if ((try send(radio, &trigger, false)).status != .sent) return error.BenchTerminalMissing;
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                device.bench().ack_write_delay_us = delay;
                try listen(radio, channel);
            }
            // Late notify may produce no air ACK. Let the MAC reach its
            // terminal, then collect the write even if recovery was needed.
            pause_ms(12);
            var fault = false;
            while (poll_with_fault_log(radio)) |event| {
                if (event == .fault) fault = true;
            }
            if (fault) try radio.enable();
            try silence(radio);
            device.bench().ack_write_delay_us = 0;
            const trace = device.bench().trace();
            for (trace) |entry| {
                if (entry.point == point and entry.raw == @as(u13, dsn) + 1) {
                    const rx_done = for (trace) |rx| {
                        if (rx.point == .rx_done and rx.arm == entry.arm and rx.us <= entry.us) break rx.us;
                    } else return error.TurnaroundEvidenceMissing;
                    sample.* = .{ .dsn = dsn, .arm = entry.arm, .us = entry.us, .rx_done_us = rx_done, .delay_us = delay };
                    break;
                }
            } else return error.TurnaroundEvidenceMissing;
        }
    }
    return probes;
}

fn check_ack_setup_cutoff(suite: []const u8, air: AirClock, case: []const u8, samples: []const WriteObservation) !void {
    var last_good: ?u32 = null;
    var first_bad: ?u32 = null;
    var normal = false;
    var ordered = true;
    var missing = false;
    for (samples) |write| {
        std.log.info("OBSERVE {s} {s} dsn={d} arm={d} write_us={d} delay_us={d} enter nRF request FCS end, then matching ACK preamble (0 if missing or ambiguous)", .{
            suite, case, write.dsn, write.arm, write.us, write.delay_us,
        });
        const fcs_nrf = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
        const preamble_nrf = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
        const pending = if (std.mem.eql(u8, case, "legacy_pending")) blk: {
            std.log.info("OBSERVE {s} legacy_pending dsn={d} enter matching ACK Frame Pending bit (0 or 1, 2 if unavailable)", .{ suite, write.dsn });
            break :blk read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
        } else 1;
        const fcs = air.map(fcs_nrf);
        if (fcs == null or preamble_nrf == 0 or pending == 2) {
            std.log.info("SELFTEST {s} {s} UNQUALIFIED dsn={d} request_fcs_us={d} ack_preamble_us={d}", .{ suite, case, write.dsn, fcs_nrf, preamble_nrf });
            missing = true;
            continue;
        }
        if (!fcs.?.service_possible(write.rx_done_us, 1, 64) or preamble_nrf <= fcs_nrf)
            return error.AirReferenceRange;
        const interval = preamble_nrf -| fcs_nrf;
        // The C6 air capture shows 199–200 µs at zero injected delay.
        // Report the measured spacing and bound the bench guard to one
        // symbol beyond the 192 µs nominal turnaround.
        const correct_ack = interval >= 190 and interval <= 208;
        if (interval < 190 or pending != 1) {
            ordered = false;
        } else if (correct_ack) {
            last_good = write.delay_us;
            if (write.delay_us == 0) normal = true;
            if (first_bad != null) ordered = false;
        } else if (interval > 208 and first_bad == null) first_bad = write.delay_us;
        std.log.info("SETUP_SAMPLE suite={s} kind={s} dsn={d} write_after_fcs_us={d}..{d} air_turnaround_us={d} pending_evidence={d} correct_ack={}", .{
            suite, case, write.dsn, write.us -| fcs.?.upper, write.us -| fcs.?.lower, interval, pending, correct_ack and pending == 1,
        });
    }
    const good = last_good orelse 0;
    const bad = first_bad orelse 0;
    if (missing and ordered) {
        std.log.info("SELFTEST {s} {s} UNQUALIFIED missing_air_evidence=true", .{ suite, case });
    } else check(suite, case, ordered and normal and bad > good, "last_good_injected_delay_us={d} first_bad_injected_delay_us={d}", .{ good, bad });
}

fn check_ack_boundary(suite: []const u8, radio: Interface, device: *Driver, version: u8, base: u8, windows: []const u16) !void {
    var ties: usize = 0;
    var violations: usize = 0;
    var bracketing_timeout = false;
    var bracketing_ack = false;
    var unqualified: usize = 0;
    var uncut: usize = 0;
    const expected_ack: usize = if (version == 0xa8) 125 else 3;
    // The driver's own wait, which the watchdog keeps to when the MAC's is shortened.
    const driver_wait_symbols: u64 = if (version == 0xa8) 282 else 54;
    const ack_rx_done = 1 << 3;
    const tx_abort = 1 << 5;
    for (windows, 0..) |symbols, i| {
        reset_trace(device);
        const dsn = base + @as(u8, @intCast(i));
        var bytes = frame(1, 3, dsn, true, .{ 'T', 'B' });
        bytes[1] = version;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            device.bench().ack_timeout_symbols = symbols;
            defer device.bench().ack_timeout_symbols = null;
            try radio.transmit(&.{ .bytes = &bytes, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
            hal.time.sleep_us(98 + (bytes.len + 8) * 32 + @as(u64, symbols) * 16 + 160);
        }
        const result = try await_tx(radio);
        const matched = matches_peer_ack(result, dsn, expected_ack);
        const no_ack = result.status == .no_ack;
        var count: usize = 1;
        var fault = false;
        while (poll_with_fault_log(radio)) |item| switch (item) {
            .tx_done => count += 1,
            .fault => fault = true,
            else => {},
        };
        var tie = false;
        var saw_ack = false;
        const trace = device.bench().trace();
        const arm = tx_trace_arm(trace, result.timestamp_us) orelse return error.BenchTerminalMissing;
        for (trace) |entry| {
            if (entry.arm != arm or entry.point != .service) continue;
            const ack = entry.raw & ack_rx_done != 0;
            const timeout = entry.raw & tx_abort != 0 and entry.tx_reason == 16;
            saw_ack = saw_ack or ack;
            tie = tie or (ack and timeout);
        }
        // The masked window above can hold the end of the frame and the MAC's timeout in one sample, so
        // only the watchdog's time is checked.
        const end = AckWaitEnd.find(trace, arm);
        const wait_ended = if (end) |by| by == .mac or by.in_time(driver_wait_symbols) else false;
        const local_valid = device.bench().lost == 0 and !fault and count == 1 and (if (saw_ack or matched) matched else wait_ended and no_ack);
        dump_trace(suite, device.bench());
        const stimulus = try observe_peer_ack(suite, "ack_cutoff_sample", dsn) orelse {
            if (!local_valid) violations += 1;
            unqualified += 1;
            continue;
        };
        const ack_start = stimulus.ack_start_from_request_end() orelse 0;
        const ack_end = ack_start + (expected_ack + 8) * 32;
        const wait_us = @as(u64, symbols) * 16;
        // Allow three PHY symbols around MAC completion and clock quantization.
        const guard_us = 48;
        // An ACK that the MAC still takes after its programmed wait says when the MAC cuts off, and the
        // driver is right to accept it.
        const past_wait = ack_end > wait_us + guard_us;
        const valid = local_valid and stimulus.ack_bytes == expected_ack and ack_start >= 190 and ack_start <= 208 and
            (past_wait or ack_end + guard_us >= wait_us or matched);
        if (valid and past_wait and matched) uncut += 1;
        if (tie and valid and matched) ties += 1;
        if (i == 0) bracketing_timeout = valid and no_ack and past_wait;
        if (i == windows.len - 1) bracketing_ack = valid and matched and ack_end + guard_us <= wait_us;
        if (!valid) violations += 1;
        check(suite, "ack_cutoff_sample", valid, "symbols={d} dsn={d} arm={d} ack_mac_bytes={d} air_ack_end_us={d} raw_tie={} matched={} ended_by={s} terminals={d} fault={}", .{
            symbols, dsn, arm, stimulus.ack_bytes, ack_end, tie, matched, if (end) |by| @tagName(by) else "none", count, fault,
        });
    }
    if (unqualified + uncut != 0 and violations == 0) {
        std.log.info("SELFTEST {s} ack_timeout_boundary UNQUALIFIED symbols={d}..{d} missing_stimulus={d} taken_after_wait={d}", .{ suite, windows[0], windows[windows.len - 1], unqualified, uncut });
    } else check(suite, "ack_timeout_boundary", bracketing_timeout and bracketing_ack and violations == 0, "symbols={d}..{d} early_timeout={} late_ack={} confirmed_ties={d} violations={d}", .{ windows[0], windows[windows.len - 1], bracketing_timeout, bracketing_ack, ties, violations });
}

fn ramp(suite: []const u8, radio: Interface, device: *Driver, quiet: bool) !void {
    const pair_kinds = [_]RearmKind{ .data, .own_ack };
    var minimum_spacing: [pair_kinds.len]?u64 = @splat(null);
    defer for (pair_kinds, minimum_spacing) |kind, spacing| {
        if (spacing) |us| {
            std.log.info("SELFTEST {s} rx_rearm_minimum PASS producer={s} air_spacing_us={d}", .{ suite, @tagName(kind), us });
        } else {
            std.log.info("SELFTEST {s} rx_rearm_minimum UNQUALIFIED producer={s} stimulus=requires_attributed_pair_with_192_to_200_us_spacing", .{ suite, @tagName(kind) });
        }
    };
    const nonce: u32 = @truncate(radio.now_us());
    const reference_start = try exchange_air_clock(radio, device, air_start_dsn, nonce);
    const idle_rssi = radio.rssi();
    check(suite, "idle_rssi", if (idle_rssi) |_| false else |err| err == error.InvalidState, "state={s}", .{@tagName(radio.state())});
    reset_trace(device);
    try radio.energy_scan(channel + 1, 10_000);
    try silence(radio);
    var retired_ed = false;
    while (poll_with_fault_log(radio)) |event| {
        if (event == .energy_scan_failed and event.energy_scan_failed == error.Aborted) retired_ed = true;
    }
    const ed_retire_us = measure(device, .stop, .retired);
    dump_trace(suite, device.bench());
    check(suite, "ed_retirement", retired_ed and ed_retire_us != null and ed_retire_us.? <= 10_000, "aborted={} stop_us={d}", .{ retired_ed, ed_retire_us orelse 0 });

    reset_trace(device);
    device.bench().inspect_rssi = true;
    try listen(radio, channel);
    const early = device.bench().early_rssi orelse return error.BenchTerminalMissing;
    const deadline = early.command_lower_us + 1_000;
    const first = radio.rssi();
    const first_sample = device.bench().last_rssi orelse return error.BenchTerminalMissing;
    const first_age = first_sample.sample_upper_us -% first_sample.command_lower_us;
    if (first_sample.arm == early.arm and first_age < 146) {
        check(suite, "rssi_before_settle", if (first) |_| false else |err| err == error.InvalidState, "arm={d} sample_us={d}", .{ first_sample.arm, first_age });
    } else std.log.info("SELFTEST {s} rssi_before_settle UNQUALIFIED arm={d} sampled_arm={d} sample_us={d}", .{ suite, early.arm, first_sample.arm, first_age });
    const value: ?i8 = if (first) |dbm| dbm else |first_err| blk: {
        if (first_err != error.Busy and first_err != error.InvalidState) return first_err;
        break :blk while (radio.now_us() < deadline) {
            break radio.rssi() catch |err| switch (err) {
                error.Busy, error.InvalidState => continue,
                else => return err,
            };
        } else null;
    };
    const last_rssi = device.bench().last_rssi orelse return error.BenchTerminalMissing;
    const settled_us = last_rssi.sample_upper_us -% last_rssi.command_lower_us;
    if (last_rssi.arm != early.arm) {
        std.log.info("SELFTEST {s} first_rssi UNQUALIFIED initial_arm={d} sampled_arm={d}", .{ suite, early.arm, last_rssi.arm });
    } else check(suite, "first_rssi", value != null and value.? < 0 and last_rssi.settled and
        settled_us >= 146 and settled_us <= 1_000, "arm={d} us={d} dbm={?d} process=0x{x} state={s}", .{
        last_rssi.arm, settled_us, value, last_rssi.process, @tagName(radio.state()),
    });
    if (value == null) return error.Timeout;
    var observed: [256]?RearmSample = @splat(null);
    const listen_until = radio.now_us() + 300_000;
    while (radio.now_us() < listen_until) {
        while (poll_with_fault_log(radio)) |event| switch (event) {
            .rx => |rx| if (rx.bytes.len == 11 and std.mem.eql(u8, rx.bytes[7..11], &.{ 3, 0, 'P', 'R' })) {
                observed[rx.bytes[2]] = rearm_sample(device, rx);
            },
            .fault => return error.HardwareFault,
            else => {},
        };
    }
    var initial_dsn: ?usize = null;
    for (observed, 0..) |item, dsn| if (item) |sample| {
        if (sample.arm == early.arm and (initial_dsn == null or sample.sfd < observed[initial_dsn.?].?.sfd)) initial_dsn = dsn;
    };
    check(suite, "rx_readiness_trace", device.bench().lost == 0, "samples={d} dropped={d}", .{ device.bench().len, device.bench().lost });
    device.bench().inspect_rssi = false;
    try silence(radio);
    dump_trace(suite, device.bench());
    reset_trace(device);
    const bytes = frame(1, 3, 0x42, false, .{ 'R', 'P' });
    const tx = try send(radio, &bytes, false);
    const reference_end = try exchange_air_clock(radio, device, air_finish_dsn, nonce);
    const air = try init_air_clock(suite, reference_start, reference_end);
    try require_observer_capture(suite, nonce);
    std.log.info("OBSERVE {s} tx_ramp enter nRF SFD for test DSN 66", .{suite});
    const stamp = read_decimal(120_000_000, null) orelse return error.AirEvidenceMissing;
    const tx_air_sfd = air.map(stamp) orelse return error.AirReferenceRange;
    const sfd_service = tx.timestamp_us orelse return error.BenchTerminalMissing;
    const tx_arm = tx_trace_arm(device.bench().trace(), sfd_service) orelse return error.BenchTerminalMissing;
    const launch = for (device.bench().trace()) |entry| {
        if (entry.arm == tx_arm and entry.point == .tx_before_launch) break entry.us;
    } else return error.BenchTerminalMissing;
    const preamble_lower = @max(launch, tx_air_sfd.lower -| 160);
    const preamble_upper = @min(tx_air_sfd.upper, sfd_service + 1) -| 160;
    const ramp_upper = preamble_upper -| launch;
    check(suite, "tx_ramp", tx.status == .sent and preamble_upper >= preamble_lower and ramp_upper <= 98, "preamble_us={d}..{d} command_lower_us={d} upper_ramp_us={d} limit_us=98 status={s}", .{ preamble_lower, preamble_upper, launch, ramp_upper, @tagName(tx.status) });
    if (quiet) return;
    if (initial_dsn) |dsn| {
        std.log.info("OBSERVE {s} initial_rx_ready enter nRF SFD for first peer DSN {d}", .{ suite, dsn });
        const nrf = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
        const sample = observed[dsn].?;
        const translated = air.map(nrf) orelse return error.AirReferenceRange;
        const preamble = translated.lower -| 160;
        check(suite, "initial_rx_ready", sample.start <= preamble and translated.service_possible(sample.sfd, 0, 64), "initial_arm={d} received_arm={d} dsn={d} rx_command_us={d} preamble_lower_us={d}", .{ early.arm, sample.arm, dsn, sample.start, preamble });
    } else std.log.info("SELFTEST {s} initial_rx_ready UNQUALIFIED arm={d} first_peer_dsn=missing", .{ suite, early.arm });

    for (pair_kinds, &minimum_spacing) |kind, *minimum| {
        var best: ?timing_verdict.RearmPair = null;
        for (observed, 0..) |sample, index| {
            const second: u8 = @intCast(index);
            const successor = sample orelse continue;
            const predecessor = observed[second -% 1] orelse continue;
            if (predecessor.kind != kind or successor.kind != kind or successor.arm != predecessor.arm +% 1) continue;
            std.log.info("OBSERVE {s} {s} predecessor_dsn={d} successor_dsn={d} enter predecessor FCS end and successor preamble on the nRF clock (0 for missing)", .{ suite, @tagName(kind), second -% 1, second });
            const terminal = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
            const preamble = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
            if (terminal == 0 or preamble == 0) continue;
            const terminal_air = air.map(terminal) orelse continue;
            const preamble_air = air.map(preamble) orelse continue;
            const attributed = terminal_air.service_possible(predecessor.terminal, 0, 64) and
                successor.sfd >= 160 and preamble_air.service_possible(successor.sfd - 160, 0, 64) and
                successor.start >= predecessor.terminal and successor.start <= preamble_air.lower;
            timing_verdict.RearmPair.consider(&best, .{
                .successor_dsn = second,
                .spacing = preamble -| terminal,
                .preamble_lower = preamble_air.lower,
            }, attributed);
        }
        if (best) |pair| {
            const second = pair.successor_dsn;
            check(suite, "rx_rearm_pair", true, "producer={s} air_spacing_us={d} predecessor_dsn={d} successor_dsn={d} rx_command_us={d} preamble_lower_us={d}", .{ @tagName(kind), pair.spacing, second -% 1, second, observed[second].?.start, pair.preamble_lower });
            if (pair.spacing <= 200) minimum.* = pair.spacing;
        } else std.log.info("SELFTEST {s} rx_rearm_pair UNQUALIFIED producer={s} qualified_pair=missing", .{ suite, @tagName(kind) });
    }
}

const RearmKind = enum { data, own_ack };
const RearmSample = struct {
    kind: RearmKind,
    arm: u32,
    sfd: u64,
    terminal: u64,
    start: u64,
};

fn rearm_sample(device: *Driver, rx: Interface.RxFrame) ?RearmSample {
    const stamp = rx.timestamp_us orelse return null;
    const kind: RearmKind = if (rx.ack_sent) .own_ack else if (rx.bytes[0] & 0x20 == 0) .data else return null;
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const trace = device.bench().trace();
    const arm = for (trace) |entry| {
        if (entry.point == .rx_sfd and entry.us == stamp) break entry.arm;
    } else return null;
    var start: ?u64 = null;
    const terminal_point: TracePoint = if (kind == .own_ack) .own_ack_done else .rx_done;
    for (trace) |entry| {
        if (entry.arm != arm) continue;
        if (entry.point == .rx_start and entry.us <= stamp) start = entry.us;
        if (entry.point == terminal_point and entry.us >= stamp)
            return .{ .kind = kind, .arm = arm, .sfd = stamp, .terminal = entry.us, .start = start orelse return null };
    }
    return null;
}

const CcaBurst = enum {
    ed,
    chained,

    const occupied_us = 220_000;
    const chained_duration_us = 1_200_000;
    const chained_period_us = 18_000;
    const observer_capacity = 96; // nrf5x/src/selftest/ieee802154.zig:air_frame_capacity
    const chained_trials = 24;

    comptime {
        // Allow the request, its ACK, a corrupt finish probe and one
        // transmission per trial even when the nRF retains every burst.
        const max_peer_frames = 1 + (chained_duration_us - 1) / chained_period_us;
        if (max_peer_frames + chained_trials + 3 > observer_capacity)
            @compileError("chained CCA train exceeds the nRF capture capacity");
    }

    fn request(self: CcaBurst) [11]u8 {
        return switch (self) {
            .ed => frame(1, 3, 0xe1, true, .{ 'E', 'B' }),
            // The nRF observer uses this request to filter the second train.
            .chained => frame(1, 3, 0xe0, true, .{ 'C', 'B' }),
        };
    }

    fn duration_us(self: CcaBurst) u64 {
        return switch (self) {
            .ed => 120_000,
            .chained => chained_duration_us,
        };
    }

    fn start(self: CcaBurst, radio: Interface) !u64 {
        const trigger = self.request();
        if (!matches_peer_ack(try send(radio, &trigger, false), trigger[2], 3)) return error.PeerSetupTimeout;
        // Allow a peer poll interval and the last in-flight PPDU.
        return radio.now_us() + self.duration_us() + 30_000;
    }
};

fn cca_ed(suite: []const u8, radio: Interface, device: *Driver) !void {
    // Channel 26 measures the quiet control. Channel 25 has peer traffic.
    try radio.receive(26);
    device.bench().inspect_assessment = true;
    const clear = try radio.cca_blocking(10_000, null);
    const quiet_cca = find_assessment(device.bench().trace(), assess_arm(device.bench().trace()));
    const quiet_time = quiet_cca.duration();
    dump_trace(suite, device.bench());
    check(suite, "cca_quiet", clear and quiet_cca.standalone_duration_ok(128), "clear={} assessment_us={d}..{d}", .{ clear, quiet_time.lower, quiet_time.upper });
    reset_trace(device);
    // The inspection polls until ED_PROC falls, with interrupts masked. In a scan
    // of many pieces it would do so in every start.
    device.bench().inspect_assessment = false;
    const quiet_dbm = try radio.energy_scan_blocking(26, 40_000, 50_000, null);
    const quiet = scan_window(device.bench(), 40_000);
    try silence(radio);
    dump_trace(suite, device.bench());
    const nonce: u32 = @truncate(radio.now_us());
    const air_start = try exchange_air_clock(radio, device, air_start_dsn, nonce);
    const ed_quiet_again = try CcaBurst.ed.start(radio);
    const burst = try wait_for_ed_phase(radio);
    while (radio.now_us() < burst.sfd + 6_000) {}
    reset_trace(device);
    device.bench().inspect_assessment = true;
    const gap_dbm = try radio.energy_scan_blocking(channel, 1_024, 10_000, null);
    const gap_scan = find_assessment(device.bench().trace(), assess_arm(device.bench().trace()));
    device.bench().inspect_assessment = false;
    // Center a 40 ms window on the next two complete peer PPDUs.
    while (radio.now_us() < burst.sfd + 8_000) {}
    reset_trace(device);
    const peak = try radio.energy_scan_blocking(channel, 40_000, 50_000, null);
    const peak_scan = scan_window(device.bench(), 40_000);
    device.bench().inspect_assessment = true;
    while (radio.now_us() < ed_quiet_again) pause_ms(1);
    const air_end = try exchange_air_clock(radio, device, air_finish_dsn, nonce);
    const air = try init_air_clock(suite, air_start, air_end);
    try require_observer_capture(suite, nonce);
    log_scan_window("quiet", quiet.assessment);
    const bursts = try check_scan_bursts(suite, peak_scan.assessment, gap_scan, air);
    const duration_ok = quiet.in_time and gap_scan.standalone_duration_ok(1_024) and peak_scan.in_time;
    if (bursts) |stamps| {
        check(suite, "ed_peak_duration", duration_ok, "quiet_after_end_us={?d} peak_after_end_us={?d} peak_pieces={d} bursts={d}", .{ quiet.after_end_us, peak_scan.after_end_us, peak_scan.pieces, stamps.len });
        try check_ed_level(suite, stamps, peak, burst.dbm, gap_dbm, quiet_dbm, duration_ok);
    } else {
        std.log.info("SELFTEST {s} ed_peak_duration UNQUALIFIED exposure=missing", .{suite});
        std.log.info("SELFTEST {s} ed_peak UNQUALIFIED exposure=missing", .{suite});
    }

    std.log.info("CCA pause the peer with h, wait for PEER CCA quiet, reset the nRF observer, then send c to this board within six seconds", .{});
    if (read_decimal(observer_timeout, 'c') == null) return error.PeerSetupTimeout;
    const cca_nonce: u32 = @truncate(radio.now_us());
    const cca_air_start = try exchange_air_clock(radio, device, air_start_dsn, cca_nonce);
    const requested_us = radio.now_us();
    const quiet_again = try CcaBurst.chained.start(radio);
    const first_sample_us = radio.now_us() + 16_000;
    // Select the channel, then sleep. A listening arm would own each peer
    // broadcast, and the interface admits a standalone CCA behind an owned
    // frame, so the assessment would run only after the frame had ended.
    try listen(radio, channel);
    try silence(radio);
    try radio.set_cca_threshold(-90);
    // Sweep about ten frame periods. The step leaves room for an entire
    // assessment inside each 4-ms frame and does not divide the 18-ms peer
    // period, so successive frames are sampled at different phases.
    var occupied: [80]OccupiedCca = undefined;
    for (&occupied, 0..) |*sample, index| {
        const target_us = first_sample_us + index * 2_300;
        while (radio.now_us() < target_us) {}
        reset_trace(device);
        const idle = try radio.cca_blocking(20_000, null);
        const trace = device.bench().trace();
        sample.* = .{ .idle = idle, .assessment = find_assessment(trace, assess_arm(trace)) };
    }
    try silence(radio);
    var tx = frame(1, 0xffff, 0x60, false, .{ 'C', 'S' });
    var trials: [CcaBurst.chained_trials]CcaTrial = undefined;
    for (&trials, 0..) |*trial, index| {
        const tx_timeout_us = 30_000;
        // The peer can't start its timer before we send the request.
        if (radio.now_us() + tx_timeout_us >= requested_us + CcaBurst.chained.duration_us())
            return error.PeerBurstWindowExpired;
        tx[2] = 0x60 + @as(u8, @intCast(index));
        reset_trace(device);
        const result = try radio.transmit_blocking(&.{
            .bytes = &tx,
            .channel = channel,
            .csma_ca = true,
            .max_csma_backoffs = chained_backoffs,
            .max_frame_retries = 0,
        }, tx_timeout_us, null);
        std.log.info("CCA_TRIAL dsn={d} status={s}", .{ tx[2], @tagName(result.status) });
        trial.* = try CcaTrial.from_trace(tx[2], result.status, device.bench());
        dump_trace(suite, device.bench());
        pause_ms(1);
    }
    while (radio.now_us() < quiet_again) pause_ms(1);
    const cca_air_end = try exchange_air_clock(radio, device, air_finish_dsn, cca_nonce);
    const cca_air = try init_air_clock(suite, cca_air_start, cca_air_end);
    try require_observer_capture(suite, cca_nonce);
    try check_occupied_cca(suite, &occupied, cca_air);
    try check_chained_cca(suite, &trials, cca_air);
}

const OccupiedCca = struct {
    idle: bool,
    assessment: Assessment,
};

fn check_occupied_cca(suite: []const u8, samples: []const OccupiedCca, air: AirClock) !void {
    std.log.info("OBSERVE {s} cca_occupied enter count of good-FCS src=3 mac_bytes=125 records, then each nRF SFD in order", .{suite});
    const count = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
    const FrameAir = struct { stamp: u64, airtime: cca_occupied.Airtime };
    var frame_storage: [CcaBurst.observer_capacity]FrameAir = undefined;
    if (count > frame_storage.len) return error.AirEvidenceMissing;
    const frames = frame_storage[0..@intCast(count)];
    var previous: ?u64 = null;
    for (frames) |*burst| {
        const stamp = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
        const mapped_sfd = air.map(stamp) orelse return error.AirReferenceRange;
        if (previous) |last| if (stamp -| last < cca_occupied.sfd_to_fcs_us) return error.AirReferenceRange;
        previous = stamp;
        burst.* = .{ .stamp = stamp, .airtime = .from_sfd(mapped_sfd) };
    }

    var summary: cca_occupied.Summary = .{};
    for (samples, 0..) |sample, index| {
        const measured = sample.assessment;
        const process: Interval = .{ .lower = measured.start.lower, .upper = measured.end.upper };
        var overlap: cca_occupied.Overlap = .none;
        var evidence: ?FrameAir = null;
        if (measured.complete()) {
            for (frames) |burst| {
                const candidate = burst.airtime.overlap(process);
                if (candidate == .none) continue;
                overlap = candidate;
                evidence = burst;
                if (candidate == .proven) break;
            }
        }
        const timing_ok = measured.standalone_duration_ok(cca_occupied.programmed_us);
        const verdict = summary.record(sample.idle, timing_ok, overlap);
        const elapsed = measured.duration();
        std.log.info("SELFTEST {s} cca_occupied_sample {t} sample={d} busy={} overlap={t} assessment_us={d}..{d} process_us={d}..{d} nrf_sfd_us={?d} guaranteed_air_us={?d}..{?d}", .{
            suite,
            verdict,
            index,
            !sample.idle,
            overlap,
            elapsed.lower,
            elapsed.upper,
            process.lower,
            process.upper,
            if (evidence) |burst| burst.stamp else null,
            if (evidence) |burst| burst.airtime.guaranteed.lower else null,
            if (evidence) |burst| burst.airtime.guaranteed.upper else null,
        });
    }
    std.log.info("SELFTEST {s} cca_occupied {t} passed={d} failed={d} unqualified={d} required_overlaps={d} timing_failures={d}", .{
        suite, summary.verdict(), summary.passed, summary.failed, summary.unqualified, cca_occupied.Summary.required_overlaps, summary.timing_failures,
    });
}

fn wait_for_ed_phase(radio: Interface) !struct { sfd: u64, dbm: i8 } {
    try listen(radio, channel);
    const earliest = radio.now_us();
    const deadline = earliest + 50_000;
    while (radio.now_us() < deadline) {
        const event = poll_with_fault_log(radio) orelse continue;
        if (event == .fault) return error.HardwareFault;
        if (event != .rx or event.rx.bytes.len != 125 or
            !std.mem.eql(u8, event.rx.bytes[7..11], &.{ 3, 0, 'P', 'R' })) continue;
        const stamp = event.rx.timestamp_us orelse continue;
        if (stamp < earliest) continue;
        return .{ .sfd = stamp, .dbm = event.rx.rssi };
    }
    return error.AirEvidenceMissing;
}

/// The window of a scan of many pieces, and whether it ended in time.
const ScanWindow = struct {
    assessment: Assessment = .{},
    pieces: u32 = 0,
    after_end_us: ?i64 = null,
    in_time: bool = false,
};

fn scan_window(capture: *const portable.Bench, duration_us: u32) ScanWindow {
    if (capture.lost != 0) return .{};
    const window = energy_scan.Window.of(capture.trace(), duration_us) orelse return .{};
    return .{
        .assessment = .{ .start = window.start, .end = window.end },
        .pieces = window.pieces,
        .after_end_us = window.after_end_us,
        .in_time = energy_scan.judge_end(window.after_end_us, energy_scan.early_us) == .in_time,
    };
}

fn log_scan_window(name: []const u8, scan: Assessment) void {
    std.log.info("ED_WINDOW {s} start_us={d}..{d} end_us={d}..{d}", .{ name, scan.start.lower, scan.start.upper, scan.end.lower, scan.end.upper });
}

fn check_scan_bursts(suite: []const u8, peak: Assessment, gap: Assessment, air: AirClock) !?[2]u64 {
    log_scan_window("peak", peak);
    log_scan_window("gap", gap);
    std.log.info("OBSERVE {s} ed_air_bursts enter count of bad-FCS records in the nRF capture", .{suite});
    const corrupt = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
    std.log.info("OBSERVE {s} ed_air_bursts enter count of good-FCS 125-byte src=3 bursts, then each nRF SFD in order", .{suite});
    const count = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
    if (count > 96) return error.AirEvidenceMissing;
    var previous: ?u64 = null;
    var complete: usize = 0;
    var stamps: [2]u64 = undefined;
    var ambiguous: usize = 0;
    var gap_overlap: usize = 0;
    for (0..@as(usize, @intCast(count))) |_| {
        const stamp = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
        const air_sfd = air.map(stamp) orelse return error.AirReferenceRange;
        if (previous) |last| if (stamp < last + 4_256) return error.AirReferenceRange;
        previous = stamp;
        const preamble = Interval{ .lower = air_sfd.lower -| 160, .upper = air_sfd.upper -| 160 };
        const fcs = Interval{ .lower = air_sfd.lower + (125 + 3) * 32, .upper = air_sfd.upper + (125 + 3) * 32 };
        if (fcs.upper > gap.start.lower and preamble.lower < gap.end.upper) gap_overlap += 1;
        if (fcs.upper <= peak.start.lower or preamble.lower >= peak.end.upper) continue;
        if (preamble.lower >= peak.start.upper and fcs.upper <= peak.end.lower) {
            if (complete < stamps.len) stamps[complete] = stamp;
            complete += 1;
        } else ambiguous += 1;
    }
    const qualified = corrupt == 0 and complete == 2 and ambiguous == 0 and gap.complete() and gap_overlap == 0;
    if (qualified) {
        check(suite, "ed_air_bursts", true, "peak={d} ambiguous={d} bad_fcs={d} gap_overlap={d}", .{ complete, ambiguous, corrupt, gap_overlap });
    } else std.log.info("SELFTEST {s} ed_air_bursts UNQUALIFIED peak={d} ambiguous={d} bad_fcs={d} gap_overlap={d}", .{ suite, complete, ambiguous, corrupt, gap_overlap });
    return if (qualified) stamps else null;
}

fn check_ed_level(suite: []const u8, stamps: [2]u64, peak: i8, phase_marker_dbm: i8, gap_dbm: i8, quiet_dbm: i8, duration_ok: bool) !void {
    var levels: [2]i16 = undefined;
    for (stamps, &levels) |stamp, *level| {
        std.log.info("OBSERVE {s} ed_peak nrf_sfd_us={d} enter magnitude of independently calibrated burst power at the ESP antenna in dBm (15 for -15 dBm, 0 if unavailable; stock nRF capture: 0)", .{ suite, stamp });
        const magnitude = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
        if (magnitude > 127) return error.AirEvidenceMissing;
        level.* = -@as(i16, @intCast(magnitude));
    }
    if (levels[0] == 0 or levels[1] == 0) {
        std.log.info("SELFTEST {s} ed_peak UNQUALIFIED evidence=no_in_window_level_reference peak_dbm={d} phase_marker_rssi_dbm={d} gap_dbm={d} quiet_dbm={d}", .{ suite, peak, phase_marker_dbm, gap_dbm, quiet_dbm });
        return;
    }
    const duty_per_frame = 4256.0 / 40_000.0;
    const average_power = duty_per_frame * (dbm_power(levels[0]) + dbm_power(levels[1])) + (1 - 2 * duty_per_frame) * dbm_power(gap_dbm);
    const mean_dbm = 10 * @log10(average_power);
    const reference_peak = @max(levels[0], levels[1]);
    check(suite, "ed_peak", duration_ok and peak < 0 and @abs(@as(i16, peak) - reference_peak) <= 3 and
        @as(f64, @floatFromInt(peak)) - mean_dbm >= 3 and @as(i16, peak) - quiet_dbm >= 10 and gap_dbm < @min(levels[0], levels[1]), "peak_dbm={d} reference_peak_dbm={d} estimated_mean_dbm={d:.1} gap_dbm={d} quiet_dbm={d}", .{ peak, reference_peak, mean_dbm, gap_dbm, quiet_dbm });
}

fn dbm_power(dbm: i16) f64 {
    return std.math.pow(f64, 10, @as(f64, @floatFromInt(dbm)) / 10);
}

const Interval = timing_verdict.Interval;

const Assessment = struct {
    start: Interval = .{},
    end: Interval = .{},

    fn duration(self: Assessment) Interval {
        return .{ .lower = self.end.lower -| self.start.upper, .upper = self.end.upper -| self.start.lower };
    }

    fn complete(self: Assessment) bool {
        return self.start.lower != 0 and self.start.lower <= self.start.upper and
            self.start.upper <= self.end.lower and self.end.lower <= self.end.upper;
    }

    fn standalone_duration_ok(self: Assessment, programmed: u64) bool {
        // Table 5 separates the programmable symbol count from the
        // observed ED_PROC occupancy and its measurement uncertainty.
        const elapsed = self.duration();
        return self.complete() and elapsed.lower >= programmed -| 8 and
            elapsed.upper <= programmed + 112 and elapsed.upper - elapsed.lower <= 24;
    }
};

fn assess_arm(trace: []const portable.TraceSample) ?u32 {
    for (trace) |entry| if (entry.point == .ed_start) return entry.arm;
    return null;
}

fn find_assessment(trace: []const portable.TraceSample, arm: ?u32) Assessment {
    var sample: Assessment = .{};
    for (trace) |entry| {
        if (entry.arm != arm) continue;
        switch (entry.point) {
            .cca_assess_start_lower => sample.start.lower = entry.us,
            .cca_assess_start => sample.start.upper = entry.us,
            .cca_assess_end_lower => sample.end.lower = entry.us,
            .cca_assess_end => sample.end.upper = entry.us,
            else => {},
        }
    }
    return sample;
}

const CcaArm = struct {
    id: u32,
    launch_upper: u64,
    programmed_symbols: u13,
    slot: ?u64 = null,
    transition: Interval = .{},
    trigger: bool = false,
    tx_sfd: bool = false,
    tx_done: bool = false,
    busy_abort: bool = false,

    fn outcome(self: CcaArm) enum { clear, busy, unknown } {
        if (self.tx_done and self.tx_sfd and !self.busy_abort) return .clear;
        if (self.busy_abort and !self.tx_sfd and !self.tx_done) return .busy;
        return .unknown;
    }
};

const chained_backoffs = 1;
const chained_slots = 1 + chained_backoffs;

const CcaTrial = struct {
    dsn: u8,
    status: Interface.TxStatus,
    arms: [chained_slots]CcaArm = undefined,
    len: usize = 0,
    charges: portable.CcaCharges,

    fn from_trace(dsn: u8, status: Interface.TxStatus, capture: *const portable.Bench) !CcaTrial {
        const trace = capture.trace();
        var trial: CcaTrial = .{ .dsn = dsn, .status = status, .charges = .from_trace(trace) };
        for (trace) |launch| {
            if (launch.point != .cca_launch) continue;
            if (trial.len == trial.arms.len) return error.UnexpectedBenchEvent;
            var arm: CcaArm = .{ .id = launch.arm, .launch_upper = launch.us, .programmed_symbols = launch.raw };
            for (trace) |entry| {
                if (entry.arm != launch.arm) continue;
                switch (entry.point) {
                    .slot_due => arm.slot = entry.us,
                    .cca_trigger_start => arm.trigger = true,
                    .cca_transition_lower => arm.transition.lower = entry.us,
                    .cca_transition_upper => {
                        arm.transition.upper = entry.us;
                        arm.tx_sfd = entry.raw & (1 << 11) != 0;
                        arm.busy_abort = entry.raw & (1 << 5) != 0 and entry.tx_reason == 25;
                    },
                    .tx_done => arm.tx_done = true,
                    else => {},
                }
            }
            trial.arms[trial.len] = arm;
            trial.len += 1;
        }
        return trial;
    }
};

fn check_chained_cca(suite: []const u8, trials: []const CcaTrial, air: AirClock) !void {
    var sent: usize = 0;
    var rejected: usize = 0;
    var software_busy: usize = 0;
    var failures: usize = 0;
    var captured_clear: usize = 0;
    var missed_clear: usize = 0;
    var ambiguous_busy: usize = 0;
    var unresolved_trials: usize = 0;
    for (trials) |trial| {
        std.log.info("OBSERVE {s} chained_cca dsn={d} enter count of matching src=1 good-FCS frames, then nRF SFD if count=1", .{ suite, trial.dsn });
        const matches = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
        const stamp = if (matches == 1) read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing else null;
        std.log.info("OBSERVE {s} chained_cca_crc dsn={d} enter attributable bad-FCS count, then ambiguous bad-FCS count", .{ suite, trial.dsn });
        const bad = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
        const ambiguous = read_decimal(observer_timeout, null) orelse return error.AirEvidenceMissing;
        const contradiction = matches > 1 or bad > 1 or (matches != 0 and bad != 0) or
            (trial.status == .channel_access_failure and (matches != 0 or bad != 0));
        const mapped_sfd = if (stamp) |us| air.map(us) else null;
        var clear: usize = 0;
        var busy: usize = 0;
        var unresolved = ambiguous != 0 or bad != 0;
        for (trial.arms[0..trial.len]) |arm| {
            const outcome = arm.outcome();
            // ED_PROC stays low in a chained arm. Verify the programmed
            // duration and the chain terminal separately from slot handoff.
            const handoff = if (arm.slot) |slot| arm.launch_upper -| slot else null;
            const local_valid = outcome != .unknown and arm.programmed_symbols == 8 and arm.trigger and
                arm.transition.lower >= arm.launch_upper + 128 and arm.transition.upper >= arm.transition.lower and
                arm.slot != null and arm.launch_upper >= arm.slot.? and handoff.? <= 320;
            const air_valid = switch (outcome) {
                .clear => if (mapped_sfd) |air_sfd| air_sfd.overlaps(.{ .lower = arm.transition.lower, .upper = arm.transition.upper +| 1 }) else false,
                .busy => if (mapped_sfd) |air_sfd| air_sfd.lower > arm.transition.upper else matches == 0,
                .unknown => false,
            };
            // A recorded SFD whose uncertainty straddles this busy arm's
            // terminal cannot prove attribution to the later clear arm.
            const busy_overlap = outcome == .busy and !air_valid and mapped_sfd != null and
                mapped_sfd.?.upper > arm.transition.upper;
            const missing = local_valid and !contradiction and
                ((outcome == .clear and matches == 0) or busy_overlap or ambiguous != 0 or bad != 0);
            const valid = local_valid and air_valid and !contradiction and !missing;
            clear += @intFromBool((valid or missing) and outcome == .clear);
            busy += @intFromBool((valid or missing) and outcome == .busy);
            if (missing and busy_overlap) ambiguous_busy += 1;
            unresolved = unresolved or missing;
            failures += @intFromBool(!valid and !missing);
            std.log.info("SELFTEST {s} chained_cca_sample {s} dsn={d} arm={d} outcome={s} programmed_symbols={d} triggered={} terminal_latch_us={d}..{d} slot_to_command_upper_us={?d}", .{
                suite,                if (missing) "UNQUALIFIED" else if (valid) "PASS" else "FAIL",
                trial.dsn,            arm.id,
                @tagName(outcome),    arm.programmed_symbols,
                arm.trigger,          arm.transition.lower,
                arm.transition.upper, handoff,
            });
        }
        const matched = !contradiction and trial.charges.accounted_for(trial.status, chained_backoffs, clear, busy);
        const missing = matched and unresolved;
        std.log.info("SELFTEST {s} chained_cca_trial {s} dsn={d} status={s} air_matches={d} nrf_sfd_us={?d} local_clear={d} local_busy={d} software_busy_slots={d}", .{
            suite,                       if (missing) "UNQUALIFIED" else if (matched) "PASS" else "FAIL",
            trial.dsn,                   @tagName(trial.status),
            matches,                     stamp,
            clear,                       busy,
            trial.charges.software_busy,
        });
        failures += @intFromBool(!matched);
        unresolved_trials += @intFromBool(missing);
        std.log.info("CCA_AIR_EVIDENCE dsn={d} bad_fcs={d} ambiguous_bad_fcs={d}", .{ trial.dsn, bad, ambiguous });
        sent += clear;
        if (matched and trial.status == .sent) {
            if (matches == 1) captured_clear += 1 else missed_clear += 1;
        }
        rejected += busy;
        software_busy += trial.charges.software_busy;
    }
    const verdict = if (failures != 0) "FAIL" else if (unresolved_trials != 0 or captured_clear < 3 or rejected == 0) "UNQUALIFIED" else "PASS";
    std.log.info("SELFTEST {s} chained_cca {s} clear_arms={d} busy_arms={d} captured_clear={d} missed_clear={d} ambiguous_busy={d} unresolved_trials={d} failures={d} software_busy_slots={d}", .{ suite, verdict, sent, rejected, captured_clear, missed_clear, ambiguous_busy, unresolved_trials, failures, software_busy });
    std.log.info("SELFTEST {s} chained_cca_assessment_time UNQUALIFIED evidence=register_and_chain_terminal_only", .{suite});
}

fn watchdog(suite: []const u8, radio: Interface, device: *Driver) !void {
    const bytes = frame(1, 3, 0x43, false, .{ 'W', 'D' });
    const tx_budget = 98 + (bytes.len + 8) * 32 + 320;
    for ([_]CompareProducer{ .tx, .ed, .cca, .peer, .rx, .own_ack }) |producer| {
        try compare_sample(suite, radio, device, producer, true);
        try compare_sample(suite, radio, device, producer, false);
    }
    try silence(radio);

    reset_trace(device);
    device.bench().suppress.tx_end = true;
    const result = send(radio, &bytes, false);
    verify_watchdog(suite, radio, device, "missing_tx_done", if (result) |_| false else |err| err == error.Aborted, .tx_launch, tx_budget, radio.fault_pending());
    try radio.enable();

    reset_trace(device);
    device.bench().suppress = .{ .ed_end = true };
    try radio.energy_scan(channel, 128);
    // A blocking wrapper polls the reducer and can recover on the software
    // deadline before the relative MAC compare has latched.
    const scan_budget = 146 + 128 + 320;
    hal.time.sleep_us(scan_budget + 320);
    const scan_fault = radio.fault_pending();
    var scan_aborted = false;
    while (poll_with_fault_log(radio)) |event| {
        if (event == .energy_scan_failed) scan_aborted = event.energy_scan_failed == error.Aborted;
    }
    verify_watchdog(suite, radio, device, "missing_ed_done", scan_aborted, .ed_start, scan_budget, scan_fault);
    try radio.enable();

    reset_trace(device);
    device.bench().suppress = .{ .ed_end = true };
    const cca = radio.cca_blocking(20_000, null);
    verify_watchdog(suite, radio, device, "missing_cca_done", if (cca) |_| false else |err| err == error.Aborted, .ed_start, 146 + 128 + 320, radio.fault_pending());
    try radio.enable();

    reset_trace(device);
    device.bench().suppress = .{ .peer_ack = true, .tx_abort = true };
    const requesting = frame(1, 3, 0x46, true, .{ 'W', 'D' });
    const peer = send(radio, &requesting, false);
    const peer_budget = 864 + 320;
    {
        const elapsed = measure(device, .tx_done, .retired);
        const stop_us = measure(device, .stop_command, .retired);
        const no_ack = if (peer) |done| done.status == .no_ack else |_| false;
        const pending = radio.fault_pending();
        check(suite, "missing_peer_ack", no_ack and !pending.pending and elapsed != null and
            elapsed.? >= peer_budget - 64 and elapsed.? <= peer_budget + 320 and stop_us != null and stop_us.? <= 10_000, "us={d} limit={d} stop_us={?d} fault={} no_ack={}", .{ elapsed orelse 0, peer_budget + 320, stop_us, pending.pending, no_ack });
        dump_trace(suite, device.bench());
    }
    try radio.enable();

    try watch_rx(suite, radio, device, false);
    try watch_rx(suite, radio, device, true);
    try silence(radio);

    reset_trace(device);
    device.bench().suppress = .{ .tx_end = true };
    const recovery = frame(1, 3, 0x4b, false, .{ 'W', 'D' });
    try radio.transmit(&.{ .bytes = &recovery, .channel = channel, .csma_ca = false });
    // Wait for ISR recovery without polling or calling a foreground method
    // that could drop the existing PHY reference.
    pause_ms(3);
    const recovered = radio.fault_pending();
    try radio.enable();
    while (poll_with_fault_log(radio)) |_| {}
    device.bench().suppress = .{};
    const recovered_tx = try send(radio, &recovery, false);
    check(suite, "reenable_after_irq_reset", recovered.reason == .radio_timeout and recovered_tx.status == .sent, "reset={} successor={s}", .{ recovered.pending, @tagName(recovered_tx.status) });

    for ([_]bool{ false, true }) |quarantine| {
        reset_trace(device);
        device.bench().suppress = .{};
        device.bench().force_stop_timeout = true;
        device.bench().force_reset_unverified = quarantine;
        // The policy is off, so this is the only RX start, and Disable must
        // stop it.
        try radio.receive(channel + 1);
        const disabled = radio.disable();
        const pending = radio.fault_pending();
        const stop_us = measure(device, .stop_command, .reset);
        const reset_us = measure(device, .reset, if (quarantine) .reset_unverified else .reset_verified);
        const ok = (if (disabled) |_| false else |err| err == error.HardwareFault) and
            stop_us != null and stop_us.? >= 9_900 and stop_us.? <= 10_320 and
            reset_us != null and reset_us.? <= 10_000;
        if (quarantine) {
            const reenabled = radio.enable();
            check(suite, "stop_and_reset_quarantine", ok and pending.count >= 2 and
                (if (reenabled) |_| false else |err| err == error.HardwareFault), "stop_us={d} reset_through_readback_us={d} faults={d}", .{ stop_us orelse 0, reset_us orelse 0, pending.count });
        } else {
            check(suite, "stop_and_reset_verified", ok and pending.pending, "stop_us={d} reset_through_readback_us={d}", .{ stop_us orelse 0, reset_us orelse 0 });
            device.bench().force_stop_timeout = false;
            try radio.enable();
            while (poll_with_fault_log(radio)) |_| {}
        }
    }
}

const CompareProducer = enum { tx, ed, cca, peer, rx, own_ack };

fn compare_sample(suite: []const u8, radio: Interface, device: *Driver, producer: CompareProducer, timer_first: bool) !void {
    try silence(radio);
    reset_trace(device);
    const waiting_rx = producer == .rx or producer == .own_ack;
    device.bench().compare_trial = .{
        .role = switch (producer) {
            .tx => .tx,
            .ed, .cca => .measure,
            .peer => .peer,
            .rx => .rx,
            .own_ack => .own_ack,
        },
        .terminal = switch (producer) {
            .tx => .tx_done,
            .ed, .cca => .ed_done,
            .peer => .peer_ack,
            .rx => .rx_done,
            .own_ack => .own_ack_done,
        },
        .delay_us = if (timer_first) 24 else 1_200,
    };
    defer device.bench().compare_trial = null;
    const dsn: u8 = 0x90 + @as(u8, @backingInt(producer)) * 2 + @intFromBool(timer_first);
    const bytes = frame(1, 3, dsn, producer == .peer, .{ 'W', 'C' });
    switch (producer) {
        .tx, .peer => try radio.transmit(&.{ .bytes = &bytes, .channel = channel, .csma_ca = false, .max_frame_retries = 0 }),
        .ed => try radio.energy_scan(channel, 128),
        .cca => try radio.cca(),
        .rx, .own_ack => {
            try listen(radio, channel);
            std.log.info("COMPARE send {c} to peer now", .{@as(u8, if (producer == .rx) 's' else 'a')});
        },
    }
    const deadline = radio.now_us() + if (waiting_rx) @as(u64, 10_000_000) else 10_000;
    var fault = false;
    var terminals: usize = 0;
    var earned = false;
    while (radio.now_us() < deadline) {
        while (poll_with_fault_log(radio)) |event| {
            switch (event) {
                .fault => {
                    fault = true;
                },
                .tx_done => |done| {
                    terminals += 1;
                    earned = if (producer == .tx) done.status == .sent else producer == .peer and done.status == .acked;
                },
                .rx => |rx| {
                    terminals += 1;
                    earned = waiting_rx and rx.ack_sent == (producer == .own_ack);
                },
                .energy_scan_done => {
                    terminals += 1;
                    earned = producer == .ed;
                },
                .cca_done => |value| {
                    terminals += 1;
                    earned = producer == .cca and (if (value) |_| true else |_| false);
                },
                .rx_error, .energy_scan_failed => {
                    terminals += 1;
                },
                else => {},
            }
        }
        if (terminals != 0 or fault) break;
    }
    while (poll_with_fault_log(radio)) |event| {
        if (event == .fault) fault = true;
        if (event != .fault and event != .tx_started) terminals += 1;
    }
    var first_timer: ?u64 = null;
    var first_terminal: ?u64 = null;
    var both_visible = false;
    const terminal_mask: u13 = switch (producer) {
        .tx => 1,
        .ed, .cca => 1 << 6,
        .peer => 1 << 3,
        .rx => 1 << 1,
        .own_ack => 1 << 2,
    };
    const compare_mask = terminal_mask | (1 << 9);
    for (device.bench().trace()) |entry| {
        if (entry.point == .compare_first and entry.raw & (1 << 9) != 0) first_timer = entry.us;
        if (entry.point == .terminal_first) first_terminal = entry.us;
        if (entry.point == .service and entry.raw & compare_mask == compare_mask) both_visible = true;
    }
    const ordered = if (first_timer != null and first_terminal != null)
        if (timer_first) first_timer.? < first_terminal.? else first_terminal.? < first_timer.?
    else
        false;
    check(suite, "terminal_compare_tie", ordered and both_visible and !fault and terminals == 1 and earned, "producer={s} expected_timer_first={} timer_us={d} terminal_us={d} earned={} terminals={d} fault={}", .{ @tagName(producer), timer_first, first_timer orelse 0, first_terminal orelse 0, earned, terminals, fault });
    dump_trace(suite, device.bench());
    if (fault) try radio.enable();
}

fn verify_watchdog(suite: []const u8, radio: Interface, device: *Driver, case: []const u8, aborted: bool, start: TracePoint, bound: u64, pending: Interface.FaultPending) void {
    const elapsed = measure(device, start, .reset_verified);
    const software_dispatch = measure(device, .elapsed_watchdog, .reset);
    const timer_dispatch = measure(device, .raw_watchdog, .reset);
    check(suite, case, timer_dispatch != null and timer_dispatch.? <= 320 and aborted and pending.reason == .radio_timeout and elapsed != null and elapsed.? >= bound -| 64 and elapsed.? <= bound + 320, "us={d} limit={d} timer_dispatch_us={?d} software_only_dispatch={} fault={} aborted={}", .{ elapsed orelse 0, bound + 320, timer_dispatch, software_dispatch != null and timer_dispatch == null, pending.pending, aborted });
    dump_trace(suite, device.bench());
    while (poll_with_fault_log(radio)) |_| {}
}

fn watch_rx(suite: []const u8, radio: Interface, device: *Driver, ack: bool) !void {
    reset_trace(device);
    device.bench().suppress = if (ack) .{ .our_ack = true } else .{ .rx_end = true };
    try listen(radio, channel);
    const command: u8 = if (ack) 'a' else 's';
    std.log.info("WATCHDOG send {c} to the peer now", .{command});
    // Observations do not settle the reducer. Foreground polling at the
    // absolute deadline can legitimately win against the relative MAC timer.
    const deadline = radio.now_us() + 10_000_000;
    while (radio.now_us() < deadline and !radio.fault_pending().pending) pause_ms(1);
    const fault = radio.fault_pending();
    const received = radio.receive_blocking(1, null);
    verify_watchdog(suite, radio, device, if (ack) "missing_own_ack" else "missing_rx_end", fault.pending and (if (received) |_| false else |err| err == error.Aborted), if (ack) .rx_done else .rx_sfd, if (ack) 192 + 4256 + 320 else 4096 + 320, fault);
    try radio.enable();
}

const AirReference = timing_verdict.AirReference;
const AirClock = timing_verdict.AirClock;

const air_exchange_us = 70_000;

fn exchange_air_clock(radio: Interface, device: *Driver, dsn: u8, nonce: u32) !AirReference {
    return exchange_air_clock_impl(radio, device, dsn, nonce, false);
}

fn exchange_air_clock_impl(radio: Interface, device: *Driver, dsn: u8, nonce: u32, comptime keep_rx: bool) !AirReference {
    const capture = device.bench();
    const diagnose = capture.diagnose;
    capture.diagnose = !is_h2;
    defer capture.diagnose = diagnose;
    if (!keep_rx) try silence(radio);
    var request: [15]u8 = undefined;
    request[0..11].* = frame(1, 0xffff, dsn, false, .{ 'A', 'S' });
    std.mem.writeInt(u32, request[11..15], nonce, .little);
    const trace_index = capture.len;
    const before_submission = if (keep_rx) try usj_now(radio, device) else radio.now_us();
    const sent = try send(radio, &request, false);
    const tx_returned = if (keep_rx) try usj_now(radio, device) else radio.now_us();
    var miss: AirMiss = .{ .dsn = dsn, .nonce = nonce, .state_at_limit = radio.state(), .tx_status = sent.status, .tx_us = tx_returned - before_submission };
    if (sent.status != .sent) return miss.report("as_not_sent");
    const local_before_tx, const tx_command_span_us = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const trace = capture.trace()[trace_index..];
        const before = for (trace) |entry| {
            if (entry.point == .tx_before_launch) break entry;
        } else return error.AirReferenceRange;
        const after = for (trace) |entry| {
            if (entry.point == .tx_launch and entry.arm == before.arm and entry.us >= before.us) break entry.us;
        } else return error.AirReferenceRange;
        break :blk .{ before.us, after - before.us };
    };
    if (!keep_rx) try listen(radio, channel);
    miss.rx_armed_us = radio.now_us() - tx_returned;
    miss.state_after_arm = radio.state();
    // Stay in RX for the complete burst so the observer is listening again
    // before we emit the first trial frame. Never cross-match two copies.
    const limit = local_before_tx + air_exchange_us;
    var ar_service: [6]?u64 = @splat(null);
    var best: ?AirReference = null;
    var best_copy: usize = 0;
    var best_width: u64 = std.math.maxInt(u64);
    var saw_at_without_ar = false;
    var saw_ar = false;
    const reply = frame(4, 1, dsn, false, .{ 'A', 'R' });
    while (if (keep_rx) try usj_now(radio, device) < limit else radio.now_us() < limit) {
        const event = poll_with_fault_log(radio) orelse continue;
        miss.record(radio.now_us() - local_before_tx, event);
        if (event == .fault) return error.HardwareFault;
        if (event != .rx) continue;
        const rx = event.rx.bytes;
        if (rx.len < request.len or !std.mem.eql(u8, rx[0..2], reply[0..2]) or
            !std.mem.eql(u8, rx[3..10], reply[3..10]) or
            !std.mem.eql(u8, rx[11..15], request[11..15])) continue;
        if (rx[2] < dsn) continue;
        const offset = rx[2] - dsn;
        const copy = offset / 2;
        if (offset % 2 != 0 or copy >= ar_service.len) continue;
        if (rx.len == 15 and rx[10] == 'R') {
            saw_ar = true;
            ar_service[copy] = event.rx.timestamp_us;
        } else if (rx.len == 31 and rx[10] == 'T') {
            const nrf_rx = std.mem.readInt(u64, rx[15..23], .little);
            const nrf_tx = std.mem.readInt(u64, rx[23..31], .little);
            const service = ar_service[copy] orelse {
                saw_at_without_ar = true;
                continue;
            };
            if (nrf_tx <= nrf_rx or service <= local_before_tx or
                nrf_tx - nrf_rx > service - local_before_tx + 2)
                return error.AirReferenceRange;
            const width = (service - local_before_tx + 2) - (nrf_tx - nrf_rx);
            if (width < best_width) {
                best_width = width;
                best_copy = copy;
                best = .{
                    .nrf_rx = nrf_rx,
                    .nrf_tx = nrf_tx,
                    .local_before_tx = local_before_tx,
                    .local_rx_service = service,
                    .tx_command_span_us = tx_command_span_us,
                };
            }
        }
    }
    if (best) |reference| {
        if (!keep_rx) try silence(radio);
        while (poll_with_fault_log(radio)) |pending| if (pending == .fault) return error.HardwareFault;
        std.log.info("AIR_REFERENCE dsn={d} nonce={d} esp_before_tx={d} nrf_rx_sfd={d} nrf_tx_sfd={d} esp_rx_service={d} copy={d} tx_command_span_us={d}", .{
            dsn, nonce, local_before_tx, reference.nrf_rx, reference.nrf_tx, reference.local_rx_service, best_copy, tx_command_span_us,
        });
        return reference;
    }
    miss.state_at_limit = radio.state();
    return miss.report(if (saw_ar) "no_complete_pair" else if (saw_at_without_ar) "at_without_ar" else "no_ar");
}

// Every event seen while an exchange waits, so a missed reply can be told
// apart from a stopped receiver, a lost timestamp or other traffic.
const AirMiss = struct {
    const Seen = struct { us: u64, kind: u8, len: u8 = 0, fc: u16 = 0, dsn: u8 = 0, source: u16 = 0, stamped: bool = false };

    dsn: u8,
    nonce: u32,
    tx_status: Interface.TxStatus,
    tx_us: u64,
    rx_armed_us: u64 = 0,
    state_after_arm: Interface.State = .disabled,
    state_at_limit: Interface.State,
    events: usize = 0,
    seen: [12]Seen = undefined,

    fn record(self: *AirMiss, us: u64, event: Interface.Event) void {
        defer self.events += 1;
        if (self.events >= self.seen.len) return;
        self.seen[self.events] = switch (event) {
            .rx => |rx| .{
                .us = us,
                .kind = 'r',
                .len = @intCast(rx.bytes.len),
                .fc = if (rx.bytes.len >= 2) std.mem.readInt(u16, rx.bytes[0..2], .little) else 0,
                .dsn = if (rx.bytes.len >= 3) rx.bytes[2] else 0,
                .source = if (rx.bytes.len >= 9) std.mem.readInt(u16, rx.bytes[7..9], .little) else 0,
                .stamped = rx.timestamp_us != null,
            },
            .rx_error => |err| .{ .us = us, .kind = 'e', .len = @backingInt(err) },
            .fault => |fault| .{ .us = us, .kind = 'f', .len = @backingInt(fault.reason) },
            .tx_started => .{ .us = us, .kind = 's' },
            .tx_done => .{ .us = us, .kind = 'd' },
            else => .{ .us = us, .kind = 'o' },
        };
    }

    fn report(self: *const AirMiss, why: []const u8) error{AirReferenceMissing} {
        std.log.info("AIR_MISS dsn={d} why={s} tx_status={s} tx_us={d} rx_armed_us={d} state_after_arm={s} state_at_limit={s} events={d} nonce={d}", .{
            self.dsn, why, @tagName(self.tx_status), self.tx_us, self.rx_armed_us, @tagName(self.state_after_arm), @tagName(self.state_at_limit), self.events, self.nonce,
        });
        for (self.seen[0..@min(self.events, self.seen.len)]) |s| {
            std.log.info("AIR_MISS_EVENT us={d} kind={c} len_or_code={d} fc={x} dsn={d} src={d} stamped={}", .{ s.us, s.kind, s.len, s.fc, s.dsn, s.source, s.stamped });
        }
        return error.AirReferenceMissing;
    }
};

fn init_air_clock(suite: []const u8, start: AirReference, finish: AirReference) !AirClock {
    const air = try AirClock.init(start, finish);
    std.log.info("AIR_CLOCK {s} service_minus_tx_rate_ppb={d}", .{ suite, air.service_rate_disagreement_ppb() });
    return air;
}

const air_start_dsn = 0xf0;
const air_finish_dsn = 0xf1;
const observer_timeout = 120_000_000;

fn require_observer_capture(suite: []const u8, nonce: u32) !void {
    std.log.info("OBSERVE {s} enter nonce from a PASS air_observer report", .{suite});
    // The observer only issues PASS when its crystal was running at capture end.
    if ((read_decimal(observer_timeout, null) orelse return error.AirReferenceRange) != nonce)
        return error.AirReferenceRange;
}

const SfdObservation = struct {
    receive: bool,
    dsn: u8,
    width: u32,
    load: ?Interval,
    service_us: ?u64,
    same_arm: bool,
    acked: bool,
    bracket: portable.SfdBracket,
};

fn sfd(suite: []const u8, radio: Interface, device: *Driver) !void {
    const nonce: u32 = @truncate(radio.now_us());
    const start = try exchange_air_clock(radio, device, air_start_dsn, nonce);
    device.bench().sfd_stop_on_rx_abort = true;
    defer device.bench().sfd_stop_on_rx_abort = false;
    var samples: [16]SfdObservation = undefined;
    const irq = microzig.cpu.interrupt;
    irq.set_type(load_slot, .level);
    irq.set_priority(load_slot, .highest);
    irq.map(load_source.source(), load_slot);
    irq.enable(load_slot);
    defer {
        irq.disable(load_slot);
        irq.map(load_source.source(), null);
    }
    // Both sources are pending on MIE release. The higher-priority load
    // runs first and records the work that actually held off radio service.
    const old_priority = irq.get_priority(.interrupt29);
    irq.set_priority(.interrupt29, @fromBackingInt(@backingInt(irq.Priority.highest) - 1));
    defer irq.set_priority(.interrupt29, old_priority);
    var trace_ok = true;
    for ([_]u32{ 0, 8, 16, 32, 0, 8, 16, 32 }, 0..) |width, index| {
        const load = index >= 4;
        samples[index * 2] = try sample_rx_sfd(radio, device, width, load);
        trace_ok = trace_ok and device.bench().lost == 0;

        reset_trace(device);
        const dsn: u8 = 0x44 + @as(u8, @intCast(index));
        const message = frame(1, 3, dsn, true, .{ 'S', 'F' });
        const tx_latch = try arm_and_bracket(radio, device, &.{ .bytes = &message, .channel = channel, .csma_ca = false }, width, 1_500, load);
        const result = try await_tx(radio);
        samples[index * 2 + 1] = .{
            .receive = false,
            .width = width,
            .load = if (load) load_sample() else null,
            .dsn = dsn,
            .bracket = tx_latch,
            .service_us = result.timestamp_us,
            .same_arm = sfds_match(device, tx_latch, .tx_sfd, result.timestamp_us),
            .acked = result.status == .acked and if (result.ack) |ack| ack.fcs_ok and ack.bytes.len == 3 and ack.bytes[2] == dsn else false,
        };
        trace_ok = trace_ok and device.bench().lost == 0;
    }
    check(suite, "sfd_trace", trace_ok, "trials={d}", .{samples.len});
    const finish = try exchange_air_clock(radio, device, air_finish_dsn, nonce);
    const air_clock = try init_air_clock(suite, start, finish);
    try require_observer_capture(suite, nonce);
    var stock_entry_us: ?u64 = null;
    for (samples) |sample| {
        const bracket = sample.bracket;
        const direction = if (sample.receive) "rx" else "tx";
        std.log.info("OBSERVE {s} dir={s} dsn={d} mask_start_us={d} mask_end_us={d} latch_us={d}..{d} service_us={d} enter_nrf_sfd_us", .{
            suite,            direction,        sample.dsn,                 bracket.mask_start_us, bracket.mask_end_us,
            bracket.lower_us, bracket.upper_us, sample.service_us orelse 0,
        });
        const nrf = read_decimal(120_000_000, null) orelse return error.AirEvidenceMissing;
        std.log.info("OBSERVE {s} dir={s} dsn={d} enter nRF matching ACK count", .{ suite, direction, sample.dsn });
        const air_acks = read_decimal(120_000_000, null) orelse return error.AirEvidenceMissing;
        const air = air_clock.map(nrf);
        const load_end = if (sample.load) |load| load.upper else bracket.mask_end_us;
        const load_ok = if (sample.load) |load| load.lower >= bracket.mask_end_us and
            load.upper >= load.lower + load_us else true;
        const setup_valid = load_ok and bracket.mask_end_us >= bracket.upper_us + sample.width;
        const setup = Interval{ .lower = load_end -| bracket.upper_us, .upper = load_end -| bracket.lower_us };
        const attributed = if (air) |mapped| mapped.overlaps(.{ .lower = bracket.lower_us, .upper = bracket.upper_us +| 2 }) else false;
        const service: ?u64 = if (sample.service_us) |stamp|
            if (sample.same_arm and stamp >= load_end) stamp else null
        else
            null;
        // Only an attributed same-arm IRQ can bound stock entry.
        if (sample.load == null and attributed) if (service) |stamp| {
            stock_entry_us = @max(stock_entry_us orelse 0, stamp - load_end);
        };
        const latch_lag: ?Interval = if (service) |stamp|
            .{ .lower = stamp -| bracket.upper_us, .upper = stamp -| bracket.lower_us }
        else
            null;
        const verdict = timing_verdict.sfd(setup, latch_lag, setup_valid, attributed, sample.acked, air_acks);
        std.log.info("SELFTEST {s} sfd_service {t} dir={s} dsn={d} arm={d} hold_us={d} load_us={d}..{d} setup_us={d}..{d} post_load_entry_us={?d} latch_to_service_us={?d}..{?d} air_sfd_us={?d}..{?d} service_us={?d} attributed={} acked={} air_acks={d}", .{
            suite,                                     verdict,                                   direction,                                sample.dsn,        bracket.arm,                                                                                          sample.width,
            if (sample.load) |load| load.lower else 0, if (sample.load) |load| load.upper else 0, setup.lower,                              setup.upper,       if (attributed and sample.load == null) (if (service) |stamp| stamp -| load_end else null) else null, if (latch_lag) |lag| lag.lower else null,
            if (latch_lag) |lag| lag.upper else null,  if (air) |mapped| mapped.lower else null,  if (air) |mapped| mapped.upper else null, sample.service_us, attributed,                                                                                           sample.acked,
            air_acks,
        });
    }
    std.log.info("SELFTEST {s} stock_entry post_load_entry_us={?d}", .{ suite, stock_entry_us });
}

const UsjTraffic = struct {
    runs: usize = 0,
    packets: usize = 0,
    publishes: usize = 0,
};

var usj_traffic: UsjTraffic = .{};

pub const UsjTiming = struct {
    pub fn begin_handler() usize {
        usj_traffic.runs += 1;
        return 0;
    }

    pub fn end_handler(_: usize) void {}

    pub fn commit() void {
        usj_traffic.packets += 1;
    }

    pub fn publish() void {
        usj_traffic.publishes += 1;
    }
};

pub fn sfd_usj_options() microzig.Options {
    var config = sfd_options();
    config.hal.usb_serial_jtag_log_hold_size = 2048;
    config.hal.usb_serial_jtag_log_interrupt = usj_slot;
    config.hal.usb_serial_jtag_bench = struct {
        pub const Timing = UsjTiming;
    };
    return config;
}

const UsjTrial = struct {
    receive: bool,
    logging: bool,
    dsn: u8,
    trace: portable.TraceSample,
    traffic: UsjTraffic,
    kind: timing_verdict.UsjTrialKind,
    acknowledged: bool,
    release_us: ?u64,
    latch: ?Interval,
    reading: ?i64 = null,
};

const UsjSchedule = timing_verdict.UsjSchedule;
const usj_slot: microzig.cpu.Interrupt = .interrupt27;

fn check_usj_clock(device: *Driver) error{ClockStalled}!void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // The executor latches this fault before poll or an IRQ can report it.
    if (device.executor.clock_fault) return error.ClockStalled;
}

fn usj_now(radio: Interface, device: *Driver) error{ClockStalled}!u64 {
    const now = radio.now_us();
    try check_usj_clock(device);
    return now;
}

const UsjReceiver = struct {
    radio: Interface,
    device: *Driver,
    peer_sfd_us: ?u64 = null,

    pub fn now_us(self: *const UsjReceiver) !u64 {
        return usj_now(self.radio, self.device);
    }

    pub fn flush(_: *const UsjReceiver, timeout_us: u64) !void {
        const limit = hal.time.deadline_from(hal.time.get_time_since_boot(), .from_us(timeout_us));
        try hal.usb_serial_jtag.logger.flush(limit);
    }

    pub fn sample_replay(self: *const UsjReceiver) !?u64 {
        const irq = microzig.cpu.interrupt;
        irq.disable(usj_slot);
        errdefer irq.enable(usj_slot);
        const before = traffic_snapshot();
        queue_usj_replay();
        const release = try self.now_us();
        irq.enable(usj_slot);
        const deadline = release + UsjSchedule.tx_trial_us;
        while (try self.now_us() < deadline) {
            if (traffic_snapshot().packets != before.packets) return (try self.now_us()) - release;
        }
        return null;
    }

    pub fn drain_rx(self: *UsjReceiver) !void {
        while (poll_with_fault_log(self.radio)) |event| switch (event) {
            .rx => |rx| _ = self.observe_peer(rx),
            .fault => return error.HardwareFault,
            else => {},
        };
    }

    fn observe_peer(self: *UsjReceiver, rx: Interface.RxFrame) bool {
        if (rx.bytes.len != 11 or !std.mem.eql(u8, rx.bytes[7..11], &.{ 3, 0, 'P', 'R' })) return false;
        if (rx.fcs_ok and rx.ack_sent) {
            if (rx.timestamp_us) |stamp| self.peer_sfd_us = stamp;
        }
        return true;
    }
};

fn traffic_snapshot() UsjTraffic {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return usj_traffic;
}

fn saw_slot29_sfd(device: *Driver, point: TracePoint, started: u64, scanned: *usize) bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const trace = device.bench().trace();
    for (trace[scanned.*..]) |entry| {
        if (entry.point == point and entry.origin == .slot29 and entry.us >= started) return true;
    }
    scanned.* = trace.len;
    return false;
}

fn queue_usj_replay() void {
    // The first replay run has a full packet to stage.
    std.log.info("USB replay at SFD ............................................................", .{});
}

fn release_usj_slot(radio: Interface) u64 {
    // Stamp the enable before the pending USB handler can run.
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    microzig.cpu.interrupt.enable(usj_slot);
    return radio.now_us();
}

fn usj_tx_launch_stamp(device: *Driver, arm: ?u32) ?u64 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    for (device.bench().trace()) |entry| {
        if (entry.point == .tx_launch and (arm == null or entry.arm == arm.?)) return entry.us;
    }
    return null;
}

fn bracket_usj_rx(device: *Driver) !?portable.SfdBracket {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // RX is already armed. A latch that could have been set on the first
    // read has no known lower bound on this arm.
    const captured = device.bench_bracket_sfd(true, 0, 45_000);
    try check_usj_clock(device);
    const bracket = captured orelse return null;
    return if (bracket.lower_us > bracket.mask_start_us) bracket else null;
}

fn collect_usj_trial(rx_io: *UsjReceiver, device: *Driver, trial: UsjSchedule.Trial, rx_since_us: u64, reference_tx_min_us: *?u64, release_to_commit_us: u64) !?UsjTrial {
    const radio = rx_io.radio;
    UsjSchedule.prepare_trial(rx_io, trial, rx_since_us) catch |err| switch (err) {
        // A reference that cannot be prepared is discarded. A logging trial
        // that loses its neighbour then reports UNQUALIFIED.
        error.PeerSlotMissing, error.Timeout => if (!trial.logging) return null else return err,
        else => return err,
    };
    reset_trace(device);
    const before = traffic_snapshot();
    const receive = trial.direction == .rx;
    if (receive and trial.logging) {
        // Keep a backlog for host-driven replay while waiting for the peer.
        for (0..16) |line| {
            std.log.info("USB replay before radio arm {d} ............................................................", .{line});
        }
    }
    const started = try rx_io.now_us();
    const point: TracePoint = if (receive) .rx_sfd else .tx_sfd;
    const end = started + if (receive) 2 * UsjSchedule.peer_period_us else UsjSchedule.tx_trial_us;
    var bracket: ?portable.SfdBracket = null;
    var reference_launch: ?u64 = null;
    const release_us: ?u64 = blk: {
        const dsn = trial.tx_dsn orelse {
            if (!trial.logging) bracket = try bracket_usj_rx(device);
            break :blk null;
        };
        const message = frame(1, 3, dsn, true, .{ 'S', 'U' });
        const request: Interface.TxRequest = .{ .bytes = &message, .channel = channel, .csma_ca = false };
        if (!trial.logging) {
            if (!UsjSchedule.in_tx_slot(try rx_io.now_us(), rx_io.peer_sfd_us)) return null;
            const captured = arm_and_bracket(radio, device, &request, 0, 1_500, false);
            try check_usj_clock(device);
            bracket = captured catch |err| switch (err) {
                error.BenchTerminalMissing => null,
                error.Busy, error.UnexpectedBenchEvent => return null,
                else => return err,
            };
            if (bracket) |sample| reference_launch = usj_tx_launch_stamp(device, sample.arm);
            break :blk null;
        }
        const irq = microzig.cpu.interrupt;
        irq.disable(usj_slot);
        errdefer irq.enable(usj_slot);
        queue_usj_replay();
        if (!UsjSchedule.in_tx_slot(try rx_io.now_us(), rx_io.peer_sfd_us)) return error.PeerSlotMissed;
        try radio.transmit(&request);
        const launch = usj_tx_launch_stamp(device, null) orelse return error.BenchTerminalMissing;
        if (reference_tx_min_us.*) |latch_interval_us| {
            const target = UsjSchedule.tx_release_target(launch, latch_interval_us, release_to_commit_us);
            const until = @min(target, end);
            // If the target has passed, the first clock read falls through.
            while (try rx_io.now_us() < until) {}
            break :blk release_usj_slot(radio);
        }
        irq.enable(usj_slot);
        break :blk null;
    };

    var scanned: usize = 0;
    // Poll can consume pending radio status in foreground. Give slot 29
    // first chance at SFD while keeping the logger loaded in logging trials.
    while (true) {
        const now = try rx_io.now_us();
        if (now >= end or saw_slot29_sfd(device, point, started, &scanned)) break;
        if (trial.logging) std.log.info("USB replay during radio timing trial {d}", .{now});
    }

    var actual_dsn: u8 = undefined;
    var stamp: ?u64 = null;
    // Drain even at the deadline so a queued foreground terminal can be classified.
    const acknowledged = terminal: while (true) {
        while (poll_with_fault_log(radio)) |event| switch (event) {
            .rx => |rx| if (receive) {
                if (!rx_io.observe_peer(rx) or (rx.timestamp_us orelse 0) < started) continue;
                actual_dsn = rx.bytes[2];
                stamp = rx.timestamp_us;
                break :terminal rx.ack_sent and (trial.logging or rx.fcs_ok);
            },
            .tx_done => |tx| if (!receive) {
                actual_dsn = trial.tx_dsn.?;
                stamp = tx.timestamp_us;
                break :terminal tx.status == .acked and if (tx.ack) |ack|
                    ack.fcs_ok and ack.bytes.len == 3 and ack.bytes[2] == actual_dsn
                else
                    false;
            },
            .fault => return error.HardwareFault,
            else => {},
        };
        const now = try rx_io.now_us();
        if (now >= end) {
            if (!trial.logging) return null;
            return error.Timeout;
        }
        if (trial.logging) std.log.info("USB replay during radio timing trial {d}", .{now});
    };
    try check_usj_clock(device);
    const after = traffic_snapshot();
    const trace, const trace_lost = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const lost = device.bench().lost != 0;
        if (trial.logging and lost) return error.AirEvidenceMissing;
        for (device.bench().trace()) |entry| {
            if (entry.point == point and entry.us == stamp) break :blk .{ entry, lost };
        }
        if (!trial.logging) return null;
        return error.BenchTerminalMissing;
    };
    const traffic: UsjTraffic = .{
        .runs = after.runs - before.runs,
        .packets = after.packets - before.packets,
        .publishes = after.publishes - before.publishes,
    };
    var kind = timing_verdict.usj_trial_kind(trace.origin == .slot29, trial.logging, trace.usj_overlap, traffic.packets != 0, traffic.publishes != 0);
    const latch: ?Interval = if (bracket) |sample|
        if (kind == .reference and acknowledged and !trace_lost and (receive or reference_launch != null) and
            sfds_match(device, sample, point, stamp))
            .{ .lower = sample.lower_us, .upper = sample.upper_us }
        else
            null
    else
        null;
    if (kind == .reference and latch == null) kind = .unqualified;
    if (latch) |interval| {
        if (reference_launch) |launch| {
            const elapsed = interval.lower -| launch;
            reference_tx_min_us.* = @min(reference_tx_min_us.* orelse elapsed, elapsed);
        }
    }
    return .{
        .receive = receive,
        .logging = trial.logging,
        .dsn = actual_dsn,
        .trace = trace,
        .traffic = traffic,
        .kind = kind,
        .acknowledged = acknowledged,
        .release_us = release_us,
        .latch = latch,
    };
}

fn sfd_usj(suite: []const u8, radio: Interface, device: *Driver) !void {
    // The idle RX request survives each TX and rearms automatically at its
    // terminal. A TX trial has half a peer period to retire, followed by
    // at least one peer period of listening before the next transmission.
    try radio.receive(channel);
    var rx_io: UsjReceiver = .{ .radio = radio, .device = device };
    // Calibration publishes and drains real replay traffic before the air exchange.
    const release_to_commit_us = try UsjSchedule.calibrate_replay(&rx_io);
    const nonce: u32 = @truncate(try rx_io.now_us());
    const start = try exchange_air_clock_impl(radio, device, air_start_dsn, nonce, true);
    const Schedule = UsjSchedule;
    var schedule: Schedule = .{};
    var reference_tx_min_us: ?u64 = null;
    var storage: [Schedule.max_trials]UsjTrial = undefined;
    var count: usize = 0;
    var rx_since_us = try rx_io.now_us();
    while (schedule.next()) |planned| {
        const result = try collect_usj_trial(&rx_io, device, planned, rx_since_us, &reference_tx_min_us, release_to_commit_us);
        if (planned.direction == .tx) rx_since_us = try rx_io.now_us();
        const trial = result orelse continue;
        schedule.record(planned, trial.kind);
        storage[count] = trial;
        count += 1;
    }
    const trials = storage[0..count];
    try Schedule.flush_receiving(&rx_io);
    try Schedule.await_tx_slot(&rx_io, rx_since_us);
    // The trial traces are saved. Leave room to trace the closing exchange
    // even if a stalled flush let many peer frames through.
    reset_trace(device);
    const finish = try exchange_air_clock_impl(radio, device, air_finish_dsn, nonce, true);
    {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        // Freeze the closing capture for main's trace check. Frames during
        // the operator prompts must not overwrite or add to its evidence.
        device.bench().capture = false;
    }
    const air_clock = try init_air_clock(suite, start, finish);
    try require_observer_capture(suite, nonce);
    var samples: [Schedule.max_trials]timing_verdict.UsjSample = undefined;
    const trial_samples = samples[0..count];
    for (trials, trial_samples) |*trial, *sample| {
        sample.* = .{ .direction = if (trial.receive) .rx else .tx };
        if (trial.kind == .foreground) continue;
        const dir = if (trial.receive) "rx" else "tx";
        std.log.info("OBSERVE {s} dir={s} dsn={d} mask_start_us=- mask_end_us=- latch_us=- service_us={d} enter_nrf_sfd_us", .{
            suite, dir, trial.dsn, trial.trace.us,
        });
        const stamp = read_decimal_impl(observer_timeout, null, true);
        std.log.info("OBSERVE {s} dir={s} dsn={d} enter nRF matching ACK count", .{ suite, dir, trial.dsn });
        const acks = read_decimal_impl(observer_timeout, null, true);
        if (trial.logging) {
            if (!trial.acknowledged or acks != 1) return error.AirEvidenceMissing;
            const air_stamp = stamp orelse return error.AirEvidenceMissing;
            const mapped = air_clock.map(air_stamp) orelse return error.AirEvidenceMissing;
            if (trial.trace.us < mapped.lower) return error.AirEvidenceMissing;
            sample.stamp = .{ .air_us = air_stamp, .local_us = trial.trace.us };
            trial.reading = @as(i64, @intCast(trial.trace.us)) - @as(i64, @intCast(mapped.upper));
        } else {
            sample.reference = timing_verdict.UsjReference.qualify(air_clock, trial.latch, stamp, acks, clock_guard_us);
            if (sample.reference == null) trial.kind = .unqualified;
        }
    }
    var worst: ?i64 = null;
    var entry_bounds: [2]?i64 = @splat(null);
    var missing_neighbour = false;
    var negative_entry_bound = false;
    var reference_checks: [2]?timing_verdict.UsjReferenceCheck = @splat(null);
    for ([_]bool{ true, false }, schedule.overlaps, 0..) |receive, overlaps, direction| {
        const dir = if (receive) "rx" else "tx";
        var traffic: UsjTraffic = .{};
        var foreground: usize = 0;
        for (trials) |trial| {
            if (trial.receive != receive) continue;
            if (trial.logging) {
                traffic.runs += trial.traffic.runs;
                traffic.packets += trial.traffic.packets;
                traffic.publishes += trial.traffic.publishes;
            }
            if (trial.kind == .foreground) foreground += 1;
        }
        const reference_check = timing_verdict.usj_check_references(air_clock, trial_samples, if (receive) .rx else .tx, clock_guard_us);
        reference_checks[direction] = reference_check;
        const entry_bound = &entry_bounds[direction];
        for (trials, 0..) |trial, index| {
            if (trial.receive != receive) continue;
            const judges_logging = trial.kind.judges_logging(trial.logging);
            const bound: ?timing_verdict.UsjComparison = if (judges_logging)
                timing_verdict.usj_compare(air_clock, trial_samples, index) catch blk: {
                    missing_neighbour = true;
                    break :blk null;
                }
            else
                null;
            const negative = if (bound) |entry| entry.min_entry_bound_us < 0 else false;
            if (negative) negative_entry_bound = true;
            if (bound) |entry| entry_bound.* = @max(entry_bound.* orelse entry.upper_us, entry.upper_us);
            const release_before_sfd_us = if (trial.release_us) |us|
                @as(i64, @intCast(trial.trace.us)) - @as(i64, @intCast(us))
            else
                null;
            std.log.info("USJ_TRIAL dir={s} dsn={d} logging={} overlap={} reading_us={?d} entry_bound_us={?d} min_entry_bound_us={?d} latch_us={?d}..{?d} origin={t} classification={t} release_before_sfd_us={?d} max_neighbour_air_span_us={?d} max_rate_uncertainty_us={?d}", .{
                dir,
                trial.dsn,
                trial.logging,
                trial.trace.usj_overlap,
                trial.reading,
                if (bound) |entry| entry.upper_us else null,
                if (bound) |entry| entry.min_entry_bound_us else null,
                if (trial.latch) |latch| latch.lower else null,
                if (trial.latch) |latch| latch.upper else null,
                trial.trace.origin,
                if (judges_logging and (bound == null or negative)) timing_verdict.UsjTrialKind.unqualified else trial.kind,
                release_before_sfd_us,
                if (bound) |entry| entry.air_span_us else null,
                if (bound) |entry| entry.rate_uncertainty_us else null,
            });
        }
        if (entry_bound.*) |value| worst = @max(worst orelse value, value);
        std.log.info("USJ_DIRECTION dir={s} overlaps={d} handler_runs={d} committed_packets={d} thread_publishes={d} max_entry_bound_us={?d} max_reference_latch_disagreement_us={?d} max_reference_tolerance_us={?d} foreground_trials={d}", .{
            dir,
            overlaps,
            traffic.runs,
            traffic.packets,
            traffic.publishes,
            entry_bound.*,
            if (reference_check) |result| result.max_gap_us else null,
            if (reference_check) |result| result.max_tolerance_us else null,
            foreground,
        });
    }
    const rx_overlaps, const tx_overlaps = schedule.overlaps;
    std.log.info("USJ_SITTING dir=rx overlaps={d}", .{rx_overlaps});
    if (timing_verdict.usj_disqualification(reference_checks, missing_neighbour, negative_entry_bound, entry_bounds, clock_guard_us)) |reason| {
        std.log.info("SELFTEST {s} usj_overlap UNQUALIFIED reason={t}", .{ suite, reason });
        return error.AirEvidenceMissing;
    }
    const pass = timing_verdict.usj_overlap(tx_overlaps, entry_budget_us, entry_bounds, clock_guard_us);
    check(suite, "usj_overlap", pass, "max_entry_bound_us={?d} allowance_us={d} clock_guard_us={d}", .{
        worst, entry_budget_us, clock_guard_us,
    });
}

const entry_budget_us = 64;
const clock_guard_us = 2;

fn sample_rx_sfd(radio: Interface, device: *Driver, width: u32, load: bool) !SfdObservation {
    for (0..4) |_| {
        reset_trace(device);
        const bracket = arm_and_bracket(radio, device, null, width, 45_000, load) catch |err| {
            if (err != error.BenchTerminalMissing or !try recover_sfd_rx(radio, device, width, load)) return err;
            continue;
        };
        const rx = radio.receive_blocking(10_000, null) catch |err| {
            if (err != error.Timeout or !try recover_sfd_rx(radio, device, width, load)) return err;
            continue;
        };
        if (!sfds_match(device, bracket, .rx_sfd, rx.timestamp_us)) {
            if (!try recover_sfd_rx(radio, device, width, load)) return error.UnexpectedBenchEvent;
            continue;
        }
        if (rx.bytes.len != 11 or !std.mem.eql(u8, rx.bytes[7..11], &.{ 3, 0, 'P', 'R' })) return error.InvalidFrame;
        const sample: SfdObservation = .{
            .receive = true,
            .width = width,
            .load = if (load) load_sample() else null,
            .dsn = rx.bytes[2],
            .bracket = bracket,
            .service_us = rx.timestamp_us,
            .same_arm = true,
            .acked = rx.ack_sent,
        };
        try silence(radio);
        return sample;
    }
    std.log.info("SELFTEST bench_sfd_service_latency sfd_service UNQUALIFIED dir=rx hold_us={d} load={} retries=4", .{ width, load });
    return error.AirEvidenceMissing;
}

fn recover_sfd_rx(radio: Interface, device: *Driver, width: u32, load: bool) !bool {
    // Settle the raw latch after unmasking before inspecting or closing the arm.
    while (poll_with_fault_log(radio)) |event| if (event == .fault) return error.HardwareFault;
    const initial_arm, const reason = blk: {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const trace = device.bench().trace();
        const arm = for (trace) |entry| {
            if (entry.point == .rx_start) break entry.arm;
        } else return false;
        for (trace) |entry| {
            // ESP-IDF ieee802154_common_ll.h data RX reject reasons 2 through 9.
            if (entry.arm == arm and entry.point == .service and entry.raw & (1 << 4) != 0 and
                entry.rx_reason >= 2 and entry.rx_reason <= 9) break :blk .{ arm, entry.rx_reason };
        }
        return false;
    };
    std.log.info("SFD_RX_RETRY arm={d} reason={d} hold_us={d} load={}", .{ initial_arm, reason, width, load });
    try silence(radio);
    while (poll_with_fault_log(radio)) |event| if (event == .fault) return error.HardwareFault;
    return true;
}

const load_slot: microzig.cpu.Interrupt = .interrupt28;
const load_source = hal.system.CPU_Interrupt.cpu_interrupt_2;
const load_us = 24;
var load_work: Interval = .{};

pub fn sfd_options() microzig.Options {
    var config = options();
    config.interrupts.interrupt28 = .{ .c = contend_with_radio };
    return config;
}

fn contend_with_radio(_: *microzig.cpu.TrapFrame) callconv(.c) void {
    load_source.set_pending(false);
    const start = hal.time.get_time_since_boot().to_us();
    hal.time.sleep_us(load_us);
    load_work = .{ .lower = start, .upper = hal.time.get_time_since_boot().to_us() };
}

fn load_sample() Interval {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return load_work;
}

fn arm_and_bracket(radio: Interface, device: *Driver, tx: ?*const Interface.TxRequest, width: u32, timeout: u32, with_load: bool) !portable.SfdBracket {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    // No earlier delivered frame may be mistaken for this arm's latch.
    if (device.queued_event_count() != 0) return error.UnexpectedBenchEvent;
    const mask_start = radio.now_us();
    if (tx) |request| try radio.transmit(request) else try listen(radio, channel);
    // A null bracket can also mean a clock fault or an RX abort.
    var sample = device.bench_bracket_sfd(tx == null, width, timeout) orelse return error.BenchTerminalMissing;
    if (sample.lower_us == sample.mask_start_us) sample.lower_us = mask_start;
    sample.mask_start_us = mask_start;
    load_work = .{};
    if (with_load) load_source.set_pending(true);
    sample.mask_end_us = radio.now_us();
    return sample;
}

fn sfds_match(device: *Driver, bracket: portable.SfdBracket, point: TracePoint, timestamp: ?u64) bool {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const stamp = timestamp orelse return false;
    for (device.bench().trace()) |entry| {
        if (entry.arm == bracket.arm and entry.point == point)
            return entry.origin == .slot29 and entry.us == stamp and stamp >= bracket.mask_end_us;
    }
    return false;
}

fn await_tx(radio: Interface) !Interface.TxDone {
    const end = radio.now_us() + 10_000;
    while (radio.now_us() < end) {
        while (poll_with_fault_log(radio)) |event| switch (event) {
            .tx_done => |result| return result,
            .fault => return error.HardwareFault,
            else => {},
        };
    }
    return error.Timeout;
}

const TracePoint = portable.TracePoint;
fn tx_trace_arm(trace: []const portable.TraceSample, stamp: ?u64) ?u32 {
    for (trace) |entry| {
        if (entry.point == .tx_sfd and entry.us == stamp) return entry.arm;
    }
    return null;
}
fn measure(device: *Driver, start: TracePoint, end: TracePoint) ?u64 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    var first: ?u64 = null;
    for (device.bench().trace()) |sample| {
        if (sample.point == start) first = sample.us;
        if (sample.point == end) if (first) |us| return sample.us -% us;
    }
    return null;
}

fn reset_trace(device: *Driver) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    device.bench().len = 0;
    device.bench().lost = 0;
}

/// The serial operator enters a scalar from the independent nRF capture.
/// A missing capture is a failed check with an explicit missing value.
fn observer(suite: []const u8, case: []const u8, unit: []const u8, lo: u64, hi: u64) void {
    std.log.info("OBSERVE {s} {s} enter_decimal={s}", .{ suite, case, unit });
    if (read_decimal(120_000_000, null)) |value| {
        check(suite, case, value >= lo and value <= hi, "{s}={d} expected={d}..{d}", .{ unit, value, lo, hi });
    } else check(suite, case, false, "{s}=missing_or_invalid", .{unit});
}

fn read_decimal(max_us: u64, command: ?u8) ?u64 {
    return read_decimal_impl(max_us, command, false);
}

fn read_decimal_impl(max_us: u64, command: ?u8, comptime consume_invalid_line: bool) ?u64 {
    const deadline = hal.time.get_time_since_boot().to_us() + max_us;
    var line: [24]u8 = undefined;
    var count: usize = 0;
    while (hal.time.get_time_since_boot().to_us() < deadline) {
        if (!hal.usb_serial_jtag.rx_fifo_available()) {
            pause_ms(1);
            continue;
        }
        const byte = hal.usb_serial_jtag.rx_fifo_read();
        if (command) |wanted| {
            if (byte == wanted) return byte;
        } else if (byte == '\r' or byte == '\n') {
            if (count > line.len) return null;
            if (count != 0) return std.fmt.parseInt(u64, line[0..count], 10) catch null;
        } else if (count < line.len) {
            line[count] = byte;
            count += 1;
        } else if (consume_invalid_line) {
            // Finish the malformed response before issuing the next prompt.
            count = line.len + 1;
        } else return null;
    }
    return null;
}

fn observer_checks(comptime kind: Kind, suite: []const u8) void {
    switch (kind) {
        .close => observer(suite, "air_ack_ownership", "ack_mismatches", 0, 0),
        .turnaround, .ramp, .cca_ed, .sfd_service_latency, .sfd_service_latency_usj => {},
        .watchdog => observer(suite, "air_tx_probe", "frames", 1, 1),
    }
}
