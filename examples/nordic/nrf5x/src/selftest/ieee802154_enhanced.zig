//! Flash both boards with this image. As in the radio self-test, the board
//! that hears the discovery probe during startup becomes the responder.
//! Start the second board while the first board is listening for a probe.
//!
//! After rotation, the initiator asks the peer to listen on channel 25 with
//! timed_listen (DSN 8). The peer replies with timed_ready (9), then listens for
//! timed_data (10) and confirms reception with timed_heard (11). Each is the
//! same legacy broadcast data format as hello, with the two payload bytes
//! `[use_cca, 0]`. Run without CCA first, then with CCA. The initiator requests
//! an SFD 4 ms ahead and reports the CC1-to-arm setup time and captured SFD
//! error. The listener needs neither timed RX nor timed TX.
//!
//! The initiator then sends window_send (12, payload `[20, 0]`) on channel 25.
//! The peer sends window_data (13, payload `[20, 0]`) on channel 20 at about
//! 30 ms after the received command's SFD. The initiator listens on channel 20
//! from 15 through 65 ms after its own captured command SFD.
const std = @import("std");
const microzig = @import("microzig");
const harness = @import("harness.zig");
const hal = microzig.hal;
const codec = microzig.drivers.ieee802154;
const Interface = microzig.drivers.base.IEEE802154_Radio;
const ble_enabled = @import("enhanced_options").ble;

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .hal = .{
    .ieee802154 = true,
    .ieee802154_enhanced = true,
    .ble = ble_enabled,
} };

comptime {
    _ = microzig.export_startup();
}

const suite = "ieee802154_enhanced";
const channel = 25;
const pan = 0x1234;
const sender: u8 = 1;
const responder: u8 = 3;
const exchange_us = 350_000;
const prefix = "mac+";
const Control = enum(u8) {
    hello = 1,
    beacon,
    metrics,
    retry_prepare,
    retry_ready,
    rotate,
    rotate_ready,
    timed_listen,
    timed_ready,
    timed_data,
    timed_heard,
    window_send,
    window_data,
};
const timing_request_lead_us = 4_000;
const timing_attempts = 5;
// Like channel 25, between the usual Wi-Fi channels.
const window_channel = 20;
const window_start_us = 15_000;
const window_duration_us = 50_000;
const window_send_us = 30_000;

var hardware: hal.ieee802154.Radio = undefined;
var ble: if (ble_enabled) hal.ble.Ble else void = if (ble_enabled) .{} else {};

fn extended(short: u8) [8]u8 {
    return .{ short, 0x72, 0x61, 0x64, 0x69, 0x6f, 0, 2 };
}

fn key(index: u8) [16]u8 {
    return .{ index, 0x31, 0x9a, 0x4d, 0xa0, 0xe7, 0x11, 0x98, 0x27, 0x2b, 0xc2, 0x1d, 0x63, 0x05, 0xf6, 0x81 };
}

fn install_keys(iface: Interface, index: u8) !void {
    var keys: Interface.MacKeys = .{
        .index = index,
        .previous = key(if (index == 1) 128 else index - 1),
        .current = key(index),
        .next = key(index + 1),
        .frame_counter = 0,
    };
    defer std.crypto.secureZero(u8, std.mem.asBytes(&keys));
    try iface.set_mac_keys(&keys);
}

fn config(short: u8, auto_ack: bool) hal.ieee802154.Config {
    return .{ .channel = channel, .pan_id = pan, .short_address = short, .extended_address = extended(short), .auto_ack = auto_ack };
}

fn control_frame(kind: Control, source: u8, payload: [2]u8) [15]u8 {
    return .{ 0x41, 0x88, @backingInt(kind), 0x34, 0x12, 0xff, 0xff, source, 0, prefix[0], prefix[1], prefix[2], prefix[3], payload[0], payload[1] };
}

fn read_control(rx: Interface.RxFrame, kind: Control) ?[2]u8 {
    const len: usize = if (kind == .beacon) 17 else 15;
    if (!rx.fcs_ok or rx.bytes.len != len or rx.bytes[2] != @backingInt(kind)) return null;
    if (!std.mem.eql(u8, rx.bytes[len - 6 ..][0..4], prefix)) return null;
    return rx.bytes[len - 2 ..][0..2].*;
}

fn submit_control(iface: Interface, kind: Control, source: u8, payload: [2]u8, after: bool) !void {
    const frame = control_frame(kind, source, payload);
    try iface.transmit(&.{ .bytes = &frame, .channel = channel, .csma_ca = false, .receive_after = after });
}

fn wait_control(iface: Interface, kind: Control, timeout: u32) ![2]u8 {
    const deadline = iface.now_us() +| timeout;
    while (iface.now_us() < deadline) {
        const event = iface.poll() orelse continue;
        if (event == .fault) return error.HardwareFault;
        if (event == .rx) if (read_control(event.rx, kind)) |payload| return payload;
    }
    return error.PeerTimeout;
}

fn report(comptime name: []const u8, result: anyerror!void) void {
    if (result) |_| {
        harness.check(suite, name, true, "", .{});
    } else |err| {
        harness.check(suite, name, false, "{s}", .{@errorName(err)});
    }
}

fn expect(ok: bool) !void {
    if (!ok) return error.UnexpectedPeerResult;
}

pub fn main() void {
    if (ble_enabled) {
        ble.init(.crystal) catch |err| {
            report("ble_init", err);
            harness.finish(suite);
        };
        ble.enable() catch |err| {
            report("ble_enable", err);
            harness.finish(suite);
        };
    }
    run() catch |err| report("exchange", err);
    harness.finish(suite);
}

fn run() !void {
    try hardware.init(config(responder, true));
    const iface = hardware.ieee802154_radio();
    try iface.enable();
    defer if (ble_enabled) {
        const longest = hardware.coex_stats().longest_mask_us;
        const budget = hal.ieee802154.coex_mask_max_us;
        harness.check(suite, "mask_budget", longest <= budget, "longest_mask_us={d} budget_us={d}", .{ longest, budget });
    };
    try install_keys(iface, 1);
    try iface.receive(channel);
    if (wait_control(iface, .hello, 4_000_000)) |_| {
        try respond(iface);
        try respond_timing(iface);
    } else |err| switch (err) {
        error.PeerTimeout => {
            try initiate(iface);
            try initiate_timing(iface);
        },
        else => return err,
    }
}

const AesCipher = struct {
    bytes: *const [16]u8,

    pub fn encrypt(self: AesCipher, out: *[16]u8, in: *const [16]u8) !void {
        var aes = std.crypto.core.aes.Aes128.initEnc(self.bytes.*);
        defer std.crypto.secureZero(u8, std.mem.asBytes(&aes));
        aes.encrypt(out, in);
    }
};

fn verify(bytes: []const u8, plaintext: []const u8, source: u8, index: u8) !codec.frame.Header {
    const header = try codec.frame.parse(bytes);
    const aux = header.security orelse return error.MissingSecurity;
    try expect(aux.key_index == index and aux.level == 5 and aux.counter != null);
    try expect(header.payload_end - header.payload_offset == plaintext.len);
    var output: [Interface.max_frame_len]u8 = undefined;
    var tag: [4]u8 = undefined;
    const ciphertext = output[0..plaintext.len];
    var aes_key = key(index);
    defer std.crypto.secureZero(u8, &aes_key);
    try codec.ccm.seal(AesCipher{ .bytes = &aes_key }, .{
        .extended = extended(source),
        .counter = aux.counter.?,
        .level = aux.level,
    }, bytes[0..header.payload_offset], plaintext, ciphertext, &tag);
    try expect(std.mem.eql(u8, ciphertext, bytes[header.payload_offset..header.payload_end]));
    try expect(std.mem.eql(u8, &tag, bytes[header.payload_end..]));
    return header;
}

fn payload_for(sequence: u8, out: []u8) void {
    for (out, 0..) |*byte, i| byte.* = sequence ^ @as(u8, @intCast(i));
}

const AckCheck = struct {
    mic: bool = false,
    csl: bool = false,
    probing: ?[2]u8 = null,
    key_index: ?u8 = null,
    starts: u16 = 0,
    sent_counter: ?u32 = null,
};

fn inspect_ack(bytes: []const u8, index: u8, check: *AckCheck) void {
    const header = verify(bytes, &.{}, responder, index) catch return;
    check.mic = true;
    check.key_index = header.security.?.key_index;
    var rest = header.header_ies;
    while (codec.frame.next_header_ie(&rest) catch return) |ie| switch (ie.id) {
        codec.frame.csl_ie_id => check.csl = std.mem.eql(u8, ie.bytes, &.{ 1, 0, 1, 0 }),
        codec.frame.vendor_ie_id => {
            if (ie.bytes.len == 6 and std.mem.eql(u8, ie.bytes[0..4], &.{ 0x9b, 0xb8, 0xea, 0 }))
                check.probing = ie.bytes[4..6].*;
        },
        else => {},
    };
}

fn transmit_secured(iface: Interface, sequence: u8, index: u8, len: usize, retries: u8) !AckCheck {
    var bytes: [Interface.max_frame_len]u8 = undefined;
    bytes[0..15].* = .{ 0x69, 0xa8, sequence, 0x34, 0x12, responder, 0, sender, 0, 0x0d, 0, 0, 0, 0, index };
    payload_for(sequence, bytes[15 .. len - 4]);
    @memset(bytes[len - 4 .. len], 0);
    try iface.transmit(&.{
        .bytes = bytes[0..len],
        .channel = channel,
        .csma_ca = false,
        .max_frame_retries = retries,
        .security = .assign_counter,
    });
    var check: AckCheck = .{};
    const deadline = iface.now_us() +| exchange_us;
    while (iface.now_us() < deadline) {
        const event = iface.poll() orelse continue;
        switch (event) {
            .fault => return error.HardwareFault,
            .tx_started => check.starts += 1,
            .tx_done => |done| {
                if (done.sent_header) |header| check.sent_counter = std.mem.readInt(u32, header[10..14], .little);
                if (done.ack) |ack| inspect_ack(ack.bytes, index, &check);
                return check;
            },
            else => {},
        }
    }
    return error.PeerTimeout;
}

fn initiate(iface: Interface) !void {
    var receive_after = false;
    var secured_ack = false;
    var csl = false;
    var probing = false;
    var retries = false;
    var rotation = false;
    defer {
        report("receive_after", expect(receive_after));
        report("secured_ack", expect(secured_ack));
        report("csl", expect(csl));
        report("probing", expect(probing));
        report("retry", expect(retries));
        report("rotation", expect(rotation));
        const margin = hardware.enhanced_timing().min_max_tx_margin_us;
        harness.check(suite, "longest_tx_margin", if (margin) |us| us > 0 else false, "estimated_us={?d}", .{margin});
    }

    try hardware.configure(config(sender, true));
    try iface.set_rx_on_when_idle(false);
    try iface.sleep();
    try submit_control(iface, .hello, sender, .{ 0, 0 }, true);
    // Leave the foreground idle long enough for the peer's reply to finish.
    hal.time.sleep_ms(20);
    while (iface.poll()) |event| {
        if (event == .fault) return error.HardwareFault;
        if (event == .rx and read_control(event.rx, .beacon) != null) receive_after = true;
    }

    const first = try transmit_secured(iface, 70, 1, Interface.max_frame_len, 0);
    secured_ack = first.mic and first.sent_counter == 0;
    csl = first.csl;
    const metrics = try wait_control(iface, .metrics, exchange_us);
    probing = if (first.probing) |values| std.mem.eql(u8, &values, &metrics) else false;

    try submit_control(iface, .retry_prepare, sender, .{ 0, 0 }, false);
    _ = try wait_control(iface, .retry_ready, exchange_us);
    const retry = try transmit_secured(iface, 71, 1, 28, 1);
    retries = retry.mic and retry.starts == 2 and retry.sent_counter == 1;

    try submit_control(iface, .rotate, sender, .{ 0, 0 }, false);
    _ = try wait_control(iface, .rotate_ready, exchange_us);
    try install_keys(iface, 2);
    const rotated = try transmit_secured(iface, 72, 2, 28, 0);
    rotation = rotated.key_index == 2 and rotated.sent_counter == 0;
}

const Received = struct {
    bytes: [Interface.max_frame_len]u8 = undefined,
    len: usize,
    metrics: [2]u8,
    ack_counter: ?u32,
};

fn encode_rssi(dbm: i8) u8 {
    const rssi: u16 = @intCast(std.math.clamp(@as(i16, dbm) + 130, 0, 130));
    return @intCast((rssi * 255 + 65) / 130);
}

fn wait_data(iface: Interface, sequence: u8, index: u8, resume_acks: bool) !Received {
    const deadline = iface.now_us() +| exchange_us;
    while (iface.now_us() < deadline) {
        const event = iface.poll() orelse continue;
        if (event == .fault) return error.HardwareFault;
        if (event != .rx) continue;
        const rx = event.rx;
        if (rx.bytes.len < 19 or rx.bytes[2] != sequence) continue;
        var result: Received = .{
            .len = rx.bytes.len,
            .metrics = .{ rx.lqi, encode_rssi(rx.rssi) },
            .ack_counter = if (rx.ack_sent and rx.ack_security != null) rx.ack_security.?.frame_counter else null,
        };
        @memcpy(result.bytes[0..result.len], rx.bytes);
        // The peer resends sooner than software AES finishes.
        if (resume_acks) try hardware.configure(config(responder, true));
        const bytes = result.bytes[0..result.len];
        var expected: [Interface.max_frame_len]u8 = undefined;
        const body = expected[0 .. bytes.len - 19];
        payload_for(sequence, body);
        _ = try verify(bytes, body, sender, index);
        return result;
    }
    return error.PeerTimeout;
}

fn respond(iface: Interface) !void {
    var secured_frame = false;
    var retry = false;
    var rotation = false;
    defer {
        report("secured_frame", expect(secured_frame));
        report("retry", expect(retry));
        report("rotation", expect(rotation));
        const timing = hardware.enhanced_timing();
        const crypto_ok = if (timing.min_ack_margin_us) |us| us > 0 else false;
        const arm_ok = (timing.min_ack_arm_margin_us orelse 0) > 0;
        const start_ok = (timing.min_ack_start_margin_us orelse 0) > 0;
        harness.check(suite, "ack_margin", crypto_ok and arm_ok and start_ok and timing.late_ack_arms == 0, "estimated_us={?d} arm_us={?d} start_us={?d} late_arms={d}", .{
            timing.min_ack_margin_us, timing.min_ack_arm_margin_us, timing.min_ack_start_margin_us, timing.late_ack_arms,
        });
    }

    const peer: Interface.Peer = .{ .short = sender, .extended = extended(sender) };
    try iface.set_csl(.{ .period = 1, .peer = peer });
    try iface.set_csl_sample_time(iface.now_us());
    try iface.set_ack_probing(peer, .{ .lqi = true, .link_margin = false, .rssi = true });
    // Legacy beacon with an inactive superframe and empty GTS and pending lists.
    const beacon = [_]u8{ 0, 0x80, @backingInt(Control.beacon), 0x34, 0x12, responder, 0, 0xff, 0x0f, 0, 0, prefix[0], prefix[1], prefix[2], prefix[3], 0, 0 };
    try iface.transmit(&.{ .bytes = &beacon, .channel = channel, .csma_ca = false });
    const first = try wait_data(iface, 70, 1, false);
    secured_frame = first.len == Interface.max_frame_len and first.ack_counter == 0;
    try submit_control(iface, .metrics, responder, first.metrics, false);

    _ = try wait_control(iface, .retry_prepare, exchange_us);
    try hardware.configure(config(responder, false));
    try submit_control(iface, .retry_ready, responder, .{ 0, 0 }, false);
    const missed = try wait_data(iface, 71, 1, true);
    const repeated = try wait_data(iface, 71, 1, false);
    retry = missed.ack_counter == null and repeated.ack_counter == 1 and
        std.mem.eql(u8, missed.bytes[0..missed.len], repeated.bytes[0..repeated.len]);

    _ = try wait_control(iface, .rotate, exchange_us);
    try install_keys(iface, 2);
    try submit_control(iface, .rotate_ready, responder, .{ 0, 0 }, false);
    const rotated = try wait_data(iface, 72, 2, false);
    rotation = rotated.ack_counter == 0;
}

fn wait_tx(iface: Interface) !Interface.TxDone {
    const deadline = iface.now_us() +| exchange_us;
    while (iface.now_us() < deadline) {
        const event = iface.poll() orelse continue;
        switch (event) {
            .fault => return error.HardwareFault,
            .tx_done => |done| return done,
            else => {},
        }
    }
    return error.PeerTimeout;
}

fn timing_tx_case(iface: Interface, comptime use_cca: bool) !void {
    const payload = [2]u8{ @intFromBool(use_cca), 0 };
    try submit_control(iface, .timed_listen, sender, payload, false);
    try expect((try wait_tx(iface)).status == .sent);
    try expect(std.mem.eql(u8, &(try wait_control(iface, .timed_ready, exchange_us)), &payload));
    const frame = control_frame(.timed_data, sender, payload);
    const name = if (use_cca) "timed_tx_cca" else "timed_tx";
    // Never early beyond the SFD error; late by at most that error plus the
    // declared launch lateness (ieee802154-enhanced.md decision 6).
    const uncertainty = @as(i64, (try iface.clock_accuracy()).uncertainty_10us) * 10;
    const lateness: i64 = try iface.tx_at_lateness_us();
    for (0..timing_attempts) |_| {
        const requested = iface.now_us() +| timing_request_lead_us;
        try iface.transmit(&.{
            .bytes = &frame,
            .channel = channel,
            .tx_at_us = requested,
            .csma_ca = use_cca,
            .max_frame_retries = 0,
        });
        const done = try wait_tx(iface);
        if (done.status == .missed or done.status == .channel_access_failure) continue;
        try expect(done.status == .sent);
        const captured = done.timestamp_us orelse return error.MissingTimestamp;
        const setup = hardware.enhanced_timing().launch_setup_us orelse return error.MissingLaunchTiming;
        const offset = @as(i64, @intCast(captured)) - @as(i64, @intCast(requested));
        const heard = try wait_control(iface, .timed_heard, exchange_us);
        const on_time = offset >= -uncertainty and offset <= uncertainty + lateness;
        harness.check(suite, name, on_time and std.mem.eql(u8, &heard, &payload), "cc1_to_arm_us={d} sfd_error_us={d}", .{ setup, offset });
        return;
    }
    return error.TimedTxMissed;
}

fn initiate_timing(iface: Interface) !void {
    timing_tx_case(iface, false) catch |err| {
        report("timed_tx", err);
        return err;
    };
    timing_tx_case(iface, true) catch |err| {
        report("timed_tx_cca", err);
        return err;
    };
    try submit_control(iface, .window_send, sender, .{ window_channel, 0 }, false);
    const command = try wait_tx(iface);
    try expect(command.status == .sent);
    const sfd = command.timestamp_us orelse return error.MissingTimestamp;
    try iface.set_rx_on_when_idle(false);
    const start = sfd +| window_start_us;
    try iface.receive_at(window_channel, start, window_duration_us);
    const deadline = start +| window_duration_us;
    var heard = false;
    while (iface.now_us() < deadline +| window_start_us) {
        const event = iface.poll() orelse continue;
        if (event == .fault) return error.HardwareFault;
        if (event != .rx or read_control(event.rx, .window_data) == null) continue;
        const received = event.rx.timestamp_us orelse return error.MissingTimestamp;
        try expect(event.rx.channel == window_channel and start <= received and received < deadline);
        heard = true;
    }
    report("receive_window", expect(heard));
}

fn respond_timing(iface: Interface) !void {
    for ([_]u8{ 0, 1 }) |use_cca| {
        const payload = [2]u8{ use_cca, 0 };
        try expect(std.mem.eql(u8, &(try wait_control(iface, .timed_listen, exchange_us)), &payload));
        try submit_control(iface, .timed_ready, responder, payload, false);
        try expect((try wait_tx(iface)).status == .sent);
        try expect(std.mem.eql(u8, &(try wait_control(iface, .timed_data, exchange_us)), &payload));
        try submit_control(iface, .timed_heard, responder, payload, false);
        try expect((try wait_tx(iface)).status == .sent);
        if (use_cca == 0) report("heard_timed_tx", {});
        if (use_cca == 1) report("heard_timed_tx_cca", {});
    }
    const deadline = iface.now_us() +| exchange_us;
    while (iface.now_us() < deadline) {
        const event = iface.poll() orelse continue;
        if (event == .fault) return error.HardwareFault;
        if (event != .rx) continue;
        const command = read_control(event.rx, .window_send) orelse continue;
        try expect(std.mem.eql(u8, &command, &.{ window_channel, 0 }));
        const sfd = event.rx.timestamp_us orelse return error.MissingTimestamp;
        while (iface.now_us() < sfd +| window_send_us) hal.time.sleep_ms(1);
        const frame = control_frame(.window_data, responder, command);
        try iface.transmit(&.{ .bytes = &frame, .channel = window_channel, .csma_ca = false });
        try expect((try wait_tx(iface)).status == .sent);
        report("sent_window_frame", {});
        return;
    }
    return error.PeerTimeout;
}
