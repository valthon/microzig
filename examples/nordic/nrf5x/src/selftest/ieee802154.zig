//! XIAO nRF52840 Sense, IEEE 802.15.4 channel 25, PAN 0x1234, short 0x0003.
//!
//! On the ESP32-H2 bench console (COM40, ieee802154_cli), run these commands.
//! Enable the subsystem with esp154 -e if it is disabled.
//!
//!   shortaddr 0x0001
//!   panid 0x1234
//!   channel -s 25
//!   promisc -d
//!   rx -r 1
//!
//! Repeat these three TX commands in order, about 300 ms between sends.
//! Issue rx -r 1 after each TX completes or fails so the H2 can ACK XIAO TX.
//! The final two bytes in each command reserve FCS.
//!
//!   tx 0x61 0x88 0x01 0x34 0x12 0x03 0x00 0x01 0x00 0x48 0x32 0x00 0x00
//!   tx 0x61 0x88 0x02 0x34 0x12 0x03 0x00 0x01 0x00 0x48 0x32 0x00 0x00
//!   tx 0x61 0x88 0x03 0x34 0x12 0x03 0x00 0x01 0x00 0x48 0x32 0x00 0x00
//!
//! Run the H2 loop independently of XIAO boot until the XIAO CDC report appears.
//! The XIAO starts RX and lets frames queue for 2 s before polling. It waits up
//! to 60 s for a matching frame and then up to 5 s for the remaining DSNs.
//! It tries up to five AR sends to 0x0001 at 200 ms intervals, then sniffs
//! channel 25 for 3 s. The H2 automatically ACKs in filtered RX. With no
//! peer the peer and idle RX cases report FAIL.
//!
//! For an ESP bench, reset this board and start the ESP test within six
//! seconds. A broadcast start probe on channel 25 selects the air observer.
//! It timestamps data and ACKs from the radio and repeats the capture over USB.
//! For passive Close capture, flash xiao_nrf52840_sense_selftest_ieee802154_passive
//! instead. Open USB CDC and wait for PASSIVE READY. Frames stream from
//! channel 25, including bad FCS.
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const harness = @import("harness.zig");
const ieee802154 = microzig.hal.ieee802154;
const Radio = if (builtin.is_test) @import("radio_interface") else microzig.drivers.base.IEEE802154_Radio;
const channel = 25;
const time = microzig.hal.time;

pub const panic = microzig.panic;
pub const init = harness.init;
pub const microzig_options: microzig.Options = .{ .hal = .{ .ieee802154 = true } };
pub const std_options = microzig.std_options(.{});
// The observer reports 96 frame records, two six-pair reference exchanges,
// a verdict, and the harness DONE footer. The host test exercises their widths.
pub const selftest_report_bytes = 16_384;

comptime {
    if (!builtin.is_test) _ = microzig.export_startup();
}

const suite = "ieee802154";
const first_peer_frame_us = 60_000_000;
const remaining_peer_frames_us = 5_000_000;
const peer_poll_us = 1_000_000;
const peer_count = 3;
const peer_tx_attempts = 5;
const peer_tx_interval_us = 200_000;
// Two frames make the monotonic check meaningful.
const sniffer_min_frames = 2;

var hardware: ieee802154.Radio = undefined;

pub fn main() void {
    hardware.init(.{
        .channel = channel,
        .pan_id = 0x1234,
        .short_address = 0x0003,
    }) catch |err| {
        fail("init", err);
        harness.finish(suite);
    };
    const radio = hardware.ieee802154_radio();
    radio.enable() catch |err| {
        drain(radio, "init");
        fail("init", err);
        hardware.deinit() catch |deinit_err| fail("deinit", deinit_err);
        harness.finish(suite);
    };
    if (passive_at_boot()) passive_capture(radio);
    select_air_observer(radio) catch |err| {
        harness.check(suite, "air_observer", false, "error={s}", .{@errorName(err)});
        harness.finish(suite);
    };
    harness.check(suite, "init", true, "channel=25 pan=0x1234 short=0x0003", .{});

    radio.set_rx_on_when_idle(false) catch |err| stop_case(radio, "init", err);
    check_ed(radio);
    check_cca(radio);
    check_rssi(radio);
    check_broadcast_tx(radio);
    check_rx_timeout(radio);

    check_peer_rx(radio);
    check_peer_tx_ack(radio);
    check_sniffer(radio);
    radio.set_promiscuous(true); // Prevent a new ACK while the last one finishes.
    sleep_when_ready(radio) catch |err| stop_case(radio, "sleep", err);
    drain(radio, "deinit");
    deinit_when_ready(radio) catch |err| stop_case(radio, "deinit", err);
    harness.finish(suite);
}

// The passive capture image sets this; no strap or jumper selects it.
fn passive_at_boot() bool {
    return @hasDecl(@import("root"), "ieee802154_passive_capture");
}

fn passive_capture(radio: Radio) noreturn {
    radio.set_promiscuous(true);
    radio.set_deliver_bad_fcs(true) catch |err| stop_case(radio, "passive_capture", err);
    radio.receive(channel) catch |err| stop_case(radio, "passive_capture", err);
    var capture: PassiveCapture = .{ .radio = radio };
    harness.serve_stream(&capture);
}

const PassiveCapture = struct {
    radio: Radio,
    next_ready_us: u64 = 0,
    line: [512]u8 = undefined,
    len: usize = 0,
    written: usize = 0,

    pub fn step(self: *PassiveCapture, serial: anytype) void {
        defer _ = serial.flush();
        if (self.written == self.len) {
            const now = self.radio.now_us();
            const line = if (now >= self.next_ready_us) blk: {
                self.next_ready_us = now + 1_000_000;
                break :blk std.fmt.bufPrint(&self.line, "PASSIVE READY channel={d} bad_fcs=true\r\n", .{channel});
            } else if (self.radio.poll()) |event| switch (event) {
                .rx => |rx| std.fmt.bufPrint(&self.line, "PASSIVE RX sfd_us={?d} fcs_ok={} mac_bytes={d} bytes={x}\r\n", .{ rx.timestamp_us, rx.fcs_ok, rx.bytes.len, rx.bytes }),
                .rx_error => |err| std.fmt.bufPrint(&self.line, "PASSIVE RX_ERROR {s}\r\n", .{@tagName(err)}),
                .fault => |fault| std.fmt.bufPrint(&self.line, "PASSIVE FAULT {s}\r\n", .{@tagName(fault.reason)}),
                else => return,
            } else return;
            const bytes = line catch blk: {
                const overflow = "PASSIVE RX_ERROR format_overflow\r\n";
                @memcpy(self.line[0..overflow.len], overflow);
                break :blk self.line[0..overflow.len];
            };
            self.len = bytes.len;
            self.written = 0;
        }
        self.written += serial.write(self.line[self.written..self.len]);
    }

    /// Drop the rest of a line begun for another terminal; later lines are fresh.
    pub fn boundary(self: *PassiveCapture) void {
        self.written = self.len;
    }
};

// Match the nonce-bearing AS/AR/AT message in the ESP bench. SFD stamps
// come from the nRF radio hardware; the AT frame reports both reference SFDs.
const SyncProbe = struct {
    // The ESP listens for all six pairs. The DSN identifies the copy and
    // keeps start and finish replies distinct even when one frame is lost.
    const copies = 6;
    const ReplyStamps = struct { ar_sfd: u64, at_sfd: u64 };

    dsn: u8,
    nonce: u32,
    rx_sfd: u64,

    fn from_frame(rx: Radio.RxFrame, dsn: u8) ?SyncProbe {
        const prefix = [_]u8{ 0x41, 0x88, dsn, 0x34, 0x12, 0xff, 0xff, 1, 0, 'A', 'S' };
        if (rx.bytes.len != 15 or !std.mem.eql(u8, rx.bytes[0..11], &prefix)) return null;
        return .{ .dsn = dsn, .nonce = std.mem.readInt(u32, rx.bytes[11..15], .little), .rx_sfd = rx.timestamp_us orelse return null };
    }

    fn reply(self: SyncProbe, radio: Radio) ![copies]ReplyStamps {
        var message: [31]u8 = undefined;
        message[0..11].* = .{ 0x41, 0x88, self.dsn, 0x34, 0x12, 1, 0, 4, 0, 'A', 'R' };
        std.mem.writeInt(u32, message[11..15], self.nonce, .little);
        std.mem.writeInt(u64, message[15..23], self.rx_sfd, .little);
        var stamps: [copies]ReplyStamps = undefined;
        for (&stamps, 0..) |*pair, index| {
            message[2] = self.dsn + @as(u8, @intCast(2 * index));
            message[10] = 'R';
            time.sleep_us(2_000); // Leave room to finish TX and arm RX.
            const response = try observer_send(radio, message[0..15]);
            const tx_sfd = response.timestamp_us orelse return error.AirTimestampMissing;
            message[10] = 'T';
            std.mem.writeInt(u64, message[23..31], tx_sfd, .little);
            time.sleep_us(2_000); // Leave room to retire and rearm after AR.
            const follow_up = try observer_send(radio, &message);
            pair.* = .{ .ar_sfd = tx_sfd, .at_sfd = follow_up.timestamp_us orelse return error.AirTimestampMissing };
        }
        return stamps;
    }

    fn report(self: SyncProbe, stamps: [copies]ReplyStamps, reporter: anytype) void {
        for (stamps, 0..) |pair, index| {
            reporter.check(suite, "air_reply", true, "nonce={d} dsn={d} as_sfd_us={d} ar_sfd_us={d} at_sfd_us={d} copy={d}", .{
                self.nonce, self.dsn, self.rx_sfd, pair.ar_sfd, pair.at_sfd, index,
            });
        }
    }
};

fn observer_send(radio: Radio, bytes: []const u8) !Radio.TxDone {
    const result = try radio.transmit_blocking(&.{ .bytes = bytes, .channel = channel, .csma_ca = false }, 25_000, null);
    if (result.status != .sent) return error.AirTransmitFailed;
    return result;
}

const CcaCapture = struct {
    trials_only: bool = false,

    fn keep(self: *CcaCapture, bytes: []const u8, fcs_ok: bool) bool {
        if (!fcs_ok) return true;
        const trigger = [_]u8{ 0x61, 0x88, 0xe0, 0x34, 0x12, 3, 0, 1, 0, 'C', 'B' };
        if (std.mem.eql(u8, bytes, &trigger)) self.trials_only = true;
        const peer_burst = [_]u8{ 0x34, 0x12, 0xff, 0xff, 3, 0, 'P', 'R' };
        return !(self.trials_only and bytes.len == 125 and bytes[0] == 0x41 and bytes[1] == 0x88 and
            std.mem.eql(u8, bytes[3..11], &peer_burst));
    }

    fn is_trial(bytes: []const u8) bool {
        const payload = [_]u8{ 0x34, 0x12, 0xff, 0xff, 1, 0, 'C', 'S' };
        return bytes.len == 11 and bytes[0] == 0x41 and bytes[1] == 0x88 and
            bytes[2] >= 0x60 and bytes[2] <= 0x77 and std.mem.eql(u8, bytes[3..], &payload);
    }
};

test "chained CCA observer leaves room for trials under a full peer stream" {
    var capture: CcaCapture = .{};
    var peer_burst: [125]u8 = @splat(0xa5);
    peer_burst[0..11].* = .{ 0x41, 0x88, 0x50, 0x34, 0x12, 0xff, 0xff, 3, 0, 'P', 'R' };
    try std.testing.expect(capture.keep(&peer_burst, true)); // ED exposure capture
    const trigger = [_]u8{ 0x61, 0x88, 0xe0, 0x34, 0x12, 3, 0, 1, 0, 'C', 'B' };
    try std.testing.expect(capture.keep(&trigger, true));
    var retained: usize = 0;
    for (0..607) |_| retained += @intFromBool(capture.keep(&peer_burst, true));
    try std.testing.expectEqual(@as(usize, 0), retained);
    try std.testing.expect(capture.keep(&peer_burst, false));
    const trial = [_]u8{ 0x41, 0x88, 0x60, 0x34, 0x12, 0xff, 0xff, 1, 0, 'C', 'S' };
    try std.testing.expect(capture.keep(&trial, true));
    try std.testing.expect(capture.keep(&trial, false));
}

fn select_air_observer(radio: Radio) !void {
    radio.set_promiscuous(true);
    try radio.set_deliver_bad_fcs(true);
    try radio.receive(channel);
    const deadline = radio.now_us() + 6_000_000;
    while (radio.now_us() < deadline) {
        const event = radio.poll() orelse continue;
        if (event == .fault) return error.HardwareFault;
        if (event == .rx and event.rx.fcs_ok) if (SyncProbe.from_frame(event.rx, 0xf0)) |probe| {
            try observe_air(radio, probe);
        };
    }
    try sleep_when_ready(radio);
    while (radio.poll()) |event| if (event == .fault) return error.HardwareFault;
    try radio.set_deliver_bad_fcs(false);
    radio.set_promiscuous(false);
}

const air_frame_capacity = 96;
const AirFrame = struct { us: u64, dsn: u8, fc: u16, source: u16, len: usize, fcs_ok: bool, cca_trial: bool };
const AirReply = struct { probe: SyncProbe, stamps: [SyncProbe.copies]SyncProbe.ReplyStamps };

fn report_air_capture(start: AirReply, finish: ?AirReply, frames: []const AirFrame, dropped: usize, faults: usize, hfxo_running: bool, reporter: anytype) void {
    start.probe.report(start.stamps, reporter);
    if (finish) |reply| reply.probe.report(reply.stamps, reporter);
    for (frames) |f| {
        reporter.check(suite, "air", true, "sfd_us={d} dsn={d} fc={x} src={d} mac_bytes={d} fcs_ok={} cca_trial={}", .{ f.us, f.dsn, f.fc, f.source, f.len, f.fcs_ok, f.cca_trial });
    }
    reporter.check(suite, "air_observer", finish != null and frames.len != 0 and dropped == 0 and faults == 0 and hfxo_running, "nonce={d} complete={} frames={d} dropped={d} faults={d} hfxo_running={}", .{ start.probe.nonce, finish != null, frames.len, dropped, faults, hfxo_running });
}

test "a maximum-width full air capture fits its verdict and nonce in the USB report" {
    const Reporter = struct {
        writer: std.Io.Writer,
        failed: bool = false,

        fn check(self: *@This(), name: []const u8, case: []const u8, ok: bool, comptime fmt: []const u8, args: anytype) void {
            self.writer.print("SELFTEST {s} {s}: {s} ", .{ name, case, if (ok) "PASS" else "FAIL" }) catch {
                self.failed = true;
                return;
            };
            self.writer.print(fmt ++ "\r\n", args) catch {
                self.failed = true;
            };
        }
    };
    var buffer: [selftest_report_bytes]u8 = undefined;
    var reporter: Reporter = .{ .writer = .fixed(&buffer) };
    const max_us = std.math.maxInt(u64);
    const reply: AirReply = .{
        .probe = .{ .dsn = 240, .nonce = std.math.maxInt(u32), .rx_sfd = max_us },
        .stamps = @splat(.{ .ar_sfd = max_us, .at_sfd = max_us }),
    };
    const frames: [air_frame_capacity]AirFrame = @splat(.{
        .us = max_us,
        .dsn = 255,
        .fc = 0xffff,
        .source = 0xffff,
        .len = 125,
        .fcs_ok = false,
        .cca_trial = false,
    });
    report_air_capture(reply, reply, &frames, 0, 0, true, &reporter);
    try std.testing.expect(!reporter.failed);
    try std.testing.expect(std.mem.endsWith(u8, reporter.writer.buffered(), "SELFTEST ieee802154 air_observer: PASS nonce=4294967295 complete=true frames=96 dropped=0 faults=0 hfxo_running=true\r\n"));
    // Allow for the harness's DONE line and any teardown diagnostics.
    try std.testing.expect(reporter.writer.end + 512 <= buffer.len);

    reporter.writer = .fixed(&buffer);
    report_air_capture(reply, reply, &frames, 0, 0, false, &reporter);
    try std.testing.expect(!reporter.failed);
    try std.testing.expect(std.mem.endsWith(u8, reporter.writer.buffered(), "SELFTEST ieee802154 air_observer: FAIL nonce=4294967295 complete=true frames=96 dropped=0 faults=0 hfxo_running=false\r\n"));
}

fn observe_air(radio: Radio, start: SyncProbe) !noreturn {
    const start_reply = try start.reply(radio);
    try radio.receive(channel);
    var frames: [air_frame_capacity]AirFrame = undefined;
    var count: usize = 0;
    var dropped: usize = 0;
    var faults: usize = 0;
    var cca_capture: CcaCapture = .{};
    var finish: ?AirReply = null;
    const deadline = radio.now_us() + 10_000_000;
    while (radio.now_us() < deadline) {
        const event = radio.poll() orelse continue;
        switch (event) {
            .rx => |rx| {
                if (rx.fcs_ok) if (SyncProbe.from_frame(rx, 0xf1)) |probe| {
                    if (probe.nonce == start.nonce) {
                        finish = .{ .probe = probe, .stamps = try probe.reply(radio) };
                        break;
                    }
                };
                if (rx.bytes.len < 3) {
                    if (!rx.fcs_ok) dropped += 1;
                    continue;
                }
                if (!cca_capture.keep(rx.bytes, rx.fcs_ok)) continue;
                const stamp = rx.timestamp_us orelse {
                    dropped += 1;
                    continue;
                };
                if (count == frames.len) {
                    dropped += 1;
                    continue;
                }
                frames[count] = .{
                    .us = stamp,
                    .dsn = rx.bytes[2],
                    .fc = std.mem.readInt(u16, rx.bytes[0..2], .little),
                    .source = if (rx.bytes.len >= 9) std.mem.readInt(u16, rx.bytes[7..9], .little) else 0,
                    .len = rx.bytes.len,
                    .fcs_ok = rx.fcs_ok,
                    .cca_trial = CcaCapture.is_trial(rx.bytes),
                };
                count += 1;
            },
            .rx_error => |err| if (err == .overrun) {
                dropped += 1;
            },
            .fault => faults += 1,
            else => {},
        }
    }
    // nRF52840 Product Specification, CLOCK > HFCLK controller > HFCLKSTAT.
    const hfclk = microzig.chip.peripherals.CLOCK.HFCLKSTAT.read();
    const hfxo_running = hfclk.SRC == .Xtal and hfclk.STATE == .Running;
    report_air_capture(.{ .probe = start, .stamps = start_reply }, finish, frames[0..count], dropped, faults, hfxo_running, harness);
    try sleep_when_ready(radio);
    try deinit_when_ready(radio);
    harness.finish(suite);
}

fn fail(case: []const u8, err: Radio.Error) void {
    harness.check(suite, case, false, "{s}", .{@errorName(err)});
}

const FaultDrain = struct {
    fault: ?Radio.Fault = null,

    fn check_fault(self: *FaultDrain, event: Radio.Event) void {
        if (event == .fault and self.fault == null) self.fault = event.fault;
    }

    fn finish_failed(self: FaultDrain, case: []const u8, reporter: anytype) void {
        if (self.fault) |fault| reporter.fail_case(case, fault);
    }
};

const HarnessFaultReporter = struct {
    fn fail_case(_: @This(), case: []const u8, fault: Radio.Fault) void {
        harness.check(suite, case, false, "radio fault {s} (count={d})", .{ @tagName(fault.reason), fault.count });
        harness.finish(suite);
    }
};

fn other_event(context: ?*anyopaque, event: Radio.Event) void {
    const faults: *FaultDrain = @ptrCast(@alignCast(context.?));
    faults.check_fault(event);
}

fn handler(faults: *FaultDrain) Radio.OtherEvent {
    return .{ .context = faults, .call = other_event };
}

fn drain_and_report(radio: Radio, case: []const u8, faults: *FaultDrain, reporter: anytype) void {
    while (radio.poll()) |event| faults.check_fault(event);
    faults.finish_failed(case, reporter);
}

fn drain_with_faults(radio: Radio, case: []const u8, faults: *FaultDrain) void {
    drain_and_report(radio, case, faults, HarnessFaultReporter{});
}

fn drain(radio: Radio, case: []const u8) void {
    var faults: FaultDrain = .{};
    drain_with_faults(radio, case, &faults);
}

fn stop_case(radio: Radio, case: []const u8, err: Radio.Error) noreturn {
    drain(radio, case);
    fail(case, err);
    harness.finish(suite);
}

fn fail_untimed(case: []const u8) noreturn {
    harness.check(suite, case, false, "fault-path frame", .{});
    harness.finish(suite);
}

fn sleep_when_ready(radio: Radio) Radio.Error!void {
    const end = time.get_time_since_boot().to_us() + 10_000;
    while (true) {
        radio.sleep() catch |err| {
            if (err != error.Busy or time.get_time_since_boot().to_us() >= end) return err;
            drain(radio, "sleep");
            continue;
        };
        return;
    }
}

fn deinit_when_ready(radio: Radio) Radio.Error!void {
    const end = time.get_time_since_boot().to_us() + 10_000;
    while (true) {
        hardware.deinit() catch |err| {
            if (err != error.Busy or time.get_time_since_boot().to_us() >= end) return err;
            drain(radio, "deinit");
            continue;
        };
        return;
    }
}

fn check_ed(radio: Radio) void {
    var faults: FaultDrain = .{};
    const case = "ed";
    const result = radio.energy_scan_blocking(channel, 128, 10_000, handler(&faults));
    drain_with_faults(radio, case, &faults);
    const energy = result catch |err| return fail(case, err);
    harness.check(suite, case, energy >= -92 and energy <= 0, "EDEND level={d} rssi={d} dBm", .{ ieee802154.ed_level(energy), energy });
}

fn check_cca(radio: Radio) void {
    var faults: FaultDrain = .{};
    const case = "cca";
    const result = radio.cca_blocking(10_000, handler(&faults));
    drain_with_faults(radio, case, &faults);
    const clear = result catch |err| return fail(case, err);
    harness.check(suite, case, true, "{s}", .{if (clear) "idle (CCAIDLE)" else "busy (CCABUSY)"});
}

fn check_rssi(radio: Radio) void {
    const before_arm = radio.rssi();
    drain(radio, "rssi_before_rx");
    const invalid_state = if (before_arm) |_| false else |err| err == error.InvalidState;
    harness.check(suite, "rssi_before_rx", invalid_state, "expect InvalidState before RX is armed", .{});

    const case = "rssi";
    radio.set_rx_on_when_idle(true) catch |err| stop_case(radio, case, err);
    receive_when_ready(radio) catch |err| stop_case(radio, case, err);
    const end = time.get_time_since_boot().to_us() + 10_000;
    const rssi = while (time.get_time_since_boot().to_us() < end) {
        const result = radio.rssi() catch |err| switch (err) {
            error.Busy, error.InvalidState => continue,
            else => stop_case(radio, case, err),
        };
        break result;
    } else stop_case(radio, case, error.Timeout);
    harness.check(suite, case, rssi < 0, "RSSIEND rssi={d} dBm", .{rssi});
    radio.set_rx_on_when_idle(false) catch |err| stop_case(radio, case, err);
    sleep_when_ready(radio) catch |err| stop_case(radio, case, err);
    drain(radio, case);
}

fn check_broadcast_tx(radio: Radio) void {
    var faults: FaultDrain = .{};
    const case = "broadcast_tx";
    const bytes: []const u8 = &.{ 0x41, 0x88, 0x10, 0x34, 0x12, 0xff, 0xff, 0x03, 0x00, 'N', 'R', 'F' };
    const outcome = radio.transmit_blocking(&.{
        .bytes = bytes,
        .channel = channel,
        .csma_ca = false,
        .max_frame_retries = 0,
    }, 20_000, handler(&faults));
    drain_with_faults(radio, case, &faults);
    const result = outcome catch |err| return fail(case, err);
    harness.check(suite, case, result.status == .sent, "{s}", .{@tagName(result.status)});
}

fn check_rx_timeout(radio: Radio) void {
    var faults: FaultDrain = .{};
    const case = "rx_timeout";
    // The H2 script transmits on channel 25. Arm a different channel.
    radio.receive(26) catch |err| stop_case(radio, case, err);
    const result = radio.receive_blocking(200, handler(&faults));
    drain_with_faults(radio, case, &faults);
    if (result) |_| {
        harness.check(suite, case, false, "unexpected frame", .{});
    } else |err| {
        harness.check(suite, case, err == error.Timeout, "{s}", .{@errorName(err)});
    }
}

const PeerObservations = struct {
    seen: u3 = 0,
    min_rssi: i8 = 127,
    max_rssi: i8 = -128,
    pending_clear: bool = true,

    fn record(self: *PeerObservations, frame: Radio.RxFrame) void {
        if (!frame.ack_sent) return;
        self.pending_clear = self.pending_clear and !frame.acked_with_frame_pending;
        const bit = @as(u3, 1) << @as(u2, @intCast(frame.bytes[2] - 1));
        self.seen |= bit;
        self.min_rssi = @min(self.min_rssi, frame.rssi);
        self.max_rssi = @max(self.max_rssi, frame.rssi);
    }
};

fn is_h2_frame(frame: Radio.RxFrame) bool {
    const bytes = frame.bytes;
    return frame.fcs_ok and bytes.len == 11 and
        bytes[2] >= 1 and bytes[2] <= peer_count and
        std.mem.eql(u8, bytes[0..2], &.{ 0x61, 0x88 }) and
        std.mem.eql(u8, bytes[3..], &.{ 0x34, 0x12, 0x03, 0x00, 0x01, 0x00, 'H', '2' });
}

fn receive_when_ready(radio: Radio) Radio.Error!void {
    const end = time.get_time_since_boot().to_us() + 10_000;
    while (true) {
        radio.receive(channel) catch |err| {
            if (err != error.Busy or time.get_time_since_boot().to_us() >= end) return err;
            drain(radio, "receive");
            continue;
        };
        return;
    }
}

fn check_peer_rx(radio: Radio) void {
    const case = "peer_rx_h2";
    sleep_when_ready(radio) catch |err| stop_case(radio, case, err);
    drain(radio, case);

    radio.set_src_match_enabled(true) catch |err| return fail(case, err);
    radio.add_src_match(.{ .short = 0x0001 }) catch |err| return fail(case, err);

    // The host test for ieee802154_src_match covers a Data Request with an
    // empty table. These H2 data frames must keep pending clear even on a hit.
    var observations: PeerObservations = .{};
    var end = time.get_time_since_boot().to_us() + first_peer_frame_us;
    radio.set_rx_on_when_idle(true) catch |err| stop_case(radio, case, err);
    receive_when_ready(radio) catch |err| stop_case(radio, case, err);
    // Exclude frames from the old RX phase and its source-match policy.
    const idle_start = radio.now_us();
    time.sleep_us(2_000_000);
    const queued_during_sleep = hardware.queued_event_count();

    const idle_count = drain_peer(radio, case, idle_start, queued_during_sleep, &observations);
    harness.check(suite, "rx_on_when_idle", idle_count >= 2, "H2 frames in queue after 2 s sleep={d} (need at least 2)", .{idle_count});

    if (observations.seen != 0) end = time.get_time_since_boot().to_us() + remaining_peer_frames_us;
    while (@popCount(observations.seen) != peer_count) {
        const remaining = end -| time.get_time_since_boot().to_us();
        if (remaining == 0) break;
        microzig.board.feed_bootloader_fallback();
        const first = observations.seen == 0;
        var faults: FaultDrain = .{};
        var untimed = false;
        const result = radio.receive_blocking(@intCast(@min(remaining, peer_poll_us)), handler(&faults));
        const wait_error: ?Radio.Error = if (result) |frame| received: {
            if (classify_peer(idle_start, frame)) |qualifies| {
                if (qualifies) observations.record(frame);
            } else |_| untimed = true;
            break :received null;
        } else |err| err;
        _ = drain_peer_with_faults(radio, case, idle_start, 0, &observations, &faults, untimed);
        if (wait_error) |err| {
            if (err != error.Timeout) {
                fail(case, err);
                harness.finish(suite);
            }
        }
        if (first and observations.seen != 0) end = time.get_time_since_boot().to_us() + remaining_peer_frames_us;
    }
    const count = @popCount(observations.seen);
    const plausible = observations.min_rssi >= -90 and observations.max_rssi < 0;
    harness.check(suite, case, count == peer_count and plausible and observations.pending_clear, "FCS-ok and ACK-sent count={d}/{d} RSSISAMPLE range={d}..{d} dBm pending_clear={}", .{
        count, peer_count, observations.min_rssi, observations.max_rssi, observations.pending_clear,
    });
}

fn classify_peer(start: u64, frame: Radio.RxFrame) error{Untimed}!bool {
    const tick = frame.timestamp_us orelse return error.Untimed;
    return tick >= start and is_h2_frame(frame);
}

const PeerDrain = struct {
    start: u64,
    sampled: usize,
    fifo: usize = 0,
    qualifying: usize = 0,

    fn observe(self: *PeerDrain, event: Radio.Event, observations: *PeerObservations) error{ Fault, Untimed }!void {
        switch (event) {
            .fault => return error.Fault,
            .rx_error => |rx_error| if (rx_error == .overrun) return,
            else => {},
        }
        self.fifo += 1;
        if (event != .rx) return;
        const frame = event.rx;
        if (try classify_peer(self.start, frame)) {
            if (self.fifo <= self.sampled) self.qualifying += 1;
            observations.record(frame);
        }
    }
};

fn drain_peer(radio: Radio, case: []const u8, start: u64, sampled: usize, observations: *PeerObservations) usize {
    var faults: FaultDrain = .{};
    return drain_peer_with_faults(radio, case, start, sampled, observations, &faults, false);
}

fn drain_peer_with_faults(
    radio: Radio,
    case: []const u8,
    start: u64,
    sampled: usize,
    observations: *PeerObservations,
    faults: *FaultDrain,
    first_untimed: bool,
) usize {
    var sampling: PeerDrain = .{ .start = start, .sampled = sampled };
    var untimed = first_untimed;
    while (radio.poll()) |event| {
        sampling.observe(event, observations) catch |err| switch (err) {
            error.Fault => faults.check_fault(event),
            error.Untimed => untimed = true,
        };
    }
    faults.finish_failed(case, HarnessFaultReporter{});
    if (untimed) fail_untimed(case);
    return sampling.qualifying;
}

fn check_peer_tx_ack(radio: Radio) void {
    const case = "peer_tx_ack";
    const bytes: []const u8 = &.{ 0x61, 0x88, 0x20, 0x34, 0x12, 0x01, 0x00, 0x03, 0x00, 'N', 'R', 'F' };
    for (1..peer_tx_attempts + 1) |attempt| {
        const next_start = time.get_time_since_boot().to_us() + peer_tx_interval_us;
        var faults: FaultDrain = .{};
        const outcome = radio.transmit_blocking(&.{
            .bytes = bytes,
            .channel = channel,
            .max_frame_retries = 0, // One over-the-air send per test attempt.
        }, 100_000, handler(&faults));
        const result = outcome catch |err| {
            drain_with_faults(radio, case, &faults);
            if (err == error.Busy and attempt < peer_tx_attempts) {
                time.sleep_us(next_start -| time.get_time_since_boot().to_us());
                continue;
            }
            harness.check(suite, case, false, "{s} attempts={d}/{d}", .{ @errorName(err), attempt, peer_tx_attempts });
            return;
        };
        const acked = result.status == .acked and result.ack != null;
        // Nominal SFD to SFD: PHR and PSDU, turnaround, then the ACK's SHR.
        const nominal_us = (bytes.len + Radio.fcs_len + 1) * 32 + 192 + 160;
        const ack_sfd_us = if (result.ack) |ack| ack.timestamp_us orelse 0 else 0;
        const sfd_gap_us = ack_sfd_us -| (result.timestamp_us orelse 0);
        drain_with_faults(radio, case, &faults);
        if (acked or attempt == peer_tx_attempts) {
            harness.check(suite, case, acked, "{s} attempts={d}/{d} sfd_gap_us={d} nominal_us={d}", .{ @tagName(result.status), attempt, peer_tx_attempts, sfd_gap_us, nominal_us });
            return;
        }
        time.sleep_us(next_start -| time.get_time_since_boot().to_us());
    }
}

fn check_sniffer(radio: Radio) void {
    const case = "sniffer";
    sleep_when_ready(radio) catch |err| stop_case(radio, case, err);
    drain(radio, case);
    radio.set_promiscuous(true);
    radio.set_deliver_bad_fcs(true) catch |err| return fail(case, err);
    radio.set_rx_on_when_idle(true) catch |err| stop_case(radio, case, err);
    receive_when_ready(radio) catch |err| stop_case(radio, case, err);
    const capture_start = radio.now_us();

    var count: usize = 0;
    var bad_fcs: usize = 0;
    var first: u64 = 0;
    var last: u64 = 0;
    var monotonic = true;
    const end = time.get_time_since_boot().to_us() + 3_000_000;
    while (time.get_time_since_boot().to_us() < end) {
        var faults: FaultDrain = .{};
        var untimed = false;
        while (radio.poll()) |event| {
            faults.check_fault(event);
            if (event != .rx) continue;
            const frame = event.rx;
            const timestamp_us = frame.timestamp_us orelse {
                untimed = true;
                continue;
            };
            if (timestamp_us < capture_start) continue;
            if (count == 0) first = timestamp_us;
            monotonic = monotonic and timestamp_us >= last;
            last = timestamp_us;
            count += 1;
            if (!frame.fcs_ok) bad_fcs += 1;
        }
        faults.finish_failed(case, HarnessFaultReporter{});
        if (untimed) fail_untimed(case);
    }
    // The H2 transmits throughout the capture, so too few frames means
    // promiscuous RX is broken even though the timestamps never went backwards.
    harness.check(suite, case, count >= sniffer_min_frames and monotonic, "frames={d} bad_fcs={d} spread_us={d} monotonic={}", .{
        count, bad_fcs, last -| first, monotonic,
    });
}

fn fixture_frame(bytes: []const u8) Radio.RxFrame {
    return .{
        .bytes = bytes,
        .fcs = .{ 0x12, 0x34 },
        .channel = channel,
        .rssi = -50,
        .lqi = 100,
        .timestamp_us = 7,
        .ack_sent = true,
    };
}

test "fault-only or fault ahead of queued RX fails the peer drain" {
    for ([_]usize{ 0, 1 }) |sampled| {
        var observations: PeerObservations = .{};
        var drain_state: PeerDrain = .{ .start = 0, .sampled = sampled };
        try std.testing.expectError(error.Fault, drain_state.observe(.{
            .fault = .{ .reason = .missing_capture },
        }, &observations));
        try std.testing.expectEqual(@as(usize, 0), drain_state.fifo);
        try std.testing.expectEqual(@as(u3, 0), observations.seen);
    }
}

test "late H2 results count toward sequence coverage but not the sampled backlog" {
    const mac = [_]u8{ 0x61, 0x88, 1, 0x34, 0x12, 3, 0, 1, 0, 'H', '2' };
    for ([_]usize{ 0, 1 }) |sampled| {
        var observations: PeerObservations = .{};
        var drain_state: PeerDrain = .{ .start = 1, .sampled = sampled };
        try drain_state.observe(.{ .rx_error = .overrun }, &observations);
        try drain_state.observe(.{ .rx = fixture_frame(&mac) }, &observations);
        try std.testing.expectEqual(sampled, drain_state.qualifying);
        try std.testing.expectEqual(@as(u3, 1), observations.seen);
        try std.testing.expectEqual(@as(usize, 1), drain_state.fifo);
    }
}

const DeliveryFixture = struct {
    delivery: [11]u8 = .{ 0x61, 0x88, 0, 0x34, 0x12, 3, 0, 1, 0, 'H', '2' },

    fn poll(ptr: *anyopaque, _: Radio.PollMode) ?Radio.Event {
        const self: *DeliveryFixture = @ptrCast(ptr);
        if (self.delivery[2] == 2) return null;
        self.delivery[2] += 1;
        return .{ .rx = fixture_frame(&self.delivery) };
    }

    fn state(_: *anyopaque) Radio.State {
        return .receive;
    }

    fn fault_pending(_: *anyopaque) Radio.FaultPending {
        return .{};
    }

    fn now_us(_: *anyopaque) u64 {
        return 1;
    }
};

test "borrowed delivery bytes are classified before direct or blocking poll reuses them" {
    var vtable: Radio.VTable = undefined;
    vtable.poll = DeliveryFixture.poll;
    vtable.state = DeliveryFixture.state;
    vtable.fault_pending = DeliveryFixture.fault_pending;
    vtable.now_us = DeliveryFixture.now_us;
    for ([_]bool{ false, true }) |from_blocking_wait| {
        var fixture: DeliveryFixture = .{};
        const radio: Radio = .{ .ptr = &fixture, .vtable = &vtable };
        var observations: PeerObservations = .{};
        var drain_state: PeerDrain = .{ .start = 1, .sampled = 2 };
        if (from_blocking_wait) {
            const frame = try radio.receive_blocking(50, null);
            if (try classify_peer(1, frame)) observations.record(frame);
        } else {
            try drain_state.observe(radio.poll().?, &observations);
        }
        try std.testing.expectEqual(@as(u3, 1), observations.seen);
        try drain_state.observe(radio.poll().?, &observations);
        try std.testing.expectEqual(@as(u3, 3), observations.seen);
        try std.testing.expect(radio.poll() == null);
    }
}

test "untimed frames fail before timestamp and payload filtering" {
    var observations: PeerObservations = .{};
    var drain_state: PeerDrain = .{ .start = 100, .sampled = 1 };
    var frame = fixture_frame(&.{});
    frame.timestamp_us = null;
    try std.testing.expectError(error.Untimed, drain_state.observe(.{ .rx = frame }, &observations));
}

test "fault drain reports case failure only after null, with or without saved results" {
    const Fixture = struct {
        events: []const Radio.Event,
        reads: usize = 0,
        reported: ?Radio.Fault = null,
        reported_after_reads: usize = 0,

        fn poll(ptr: *anyopaque, _: Radio.PollMode) ?Radio.Event {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            defer self.reads += 1;
            return if (self.reads == self.events.len) null else self.events[self.reads];
        }

        fn fail_case(self: *@This(), case: []const u8, fault: Radio.Fault) void {
            std.debug.assert(std.mem.eql(u8, case, "receive"));
            std.debug.assert(self.reported == null);
            self.reported = fault;
            self.reported_after_reads = self.reads;
        }
    };
    const fault: Radio.Fault = .{ .reason = .missing_capture, .count = 2 };
    const events = [_]Radio.Event{
        .{ .fault = fault },
        .{ .rx_error = .aborted },
        .{ .tx_done = .{ .status = .aborted, .timestamp_us = null } },
    };
    var vtable: Radio.VTable = undefined;
    vtable.poll = Fixture.poll;
    for ([_]usize{ 1, events.len }) |count| {
        var fixture: Fixture = .{ .events = events[0..count] };
        const radio: Radio = .{ .ptr = &fixture, .vtable = &vtable };
        var faults: FaultDrain = .{};
        drain_and_report(radio, "receive", &faults, &fixture);
        try std.testing.expectEqual(@as(?Radio.Fault, fault), fixture.reported);
        try std.testing.expectEqual(count + 1, fixture.reported_after_reads);
        try std.testing.expectEqual(count + 1, fixture.reads);
    }
}
