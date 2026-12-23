const std = @import("std");
const sim = @import("sim.zig");
const Radio = sim.Radio;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const slices = std.testing.expectEqualSlices;

const channel = 15;
const pan = 0x1234;
const legacy_data = [_]u8{ 0x61, 0x98, 9, 0x34, 0x12, 2, 0, 1, 0, 0x41 };
const broadcast = [_]u8{ 0x41, 0x98, 9, 0x34, 0x12, 0xff, 0xff, 1, 0, 0x41 };

fn add(medium: *sim.Medium, short: u16, clock: sim.Clock) !*sim.SimRadio {
    const device = medium.add_radio(clock);
    const radio = device.radio();
    radio.set_pan_id(pan);
    radio.set_short_address(short);
    var address: [8]u8 = @splat(0);
    std.mem.writeInt(u16, address[0..2], short, .little);
    radio.set_extended_address(address);
    try radio.enable();
    return device;
}

fn send(radio: Radio, bytes: []const u8) !void {
    try radio.transmit(&.{ .bytes = bytes, .channel = channel, .csma_ca = false });
}

fn terminal(radio: Radio) !Radio.TxDone {
    while (radio.poll()) |event| {
        if (event == .tx_done) return event.tx_done;
    }
    return error.MissingTxDone;
}

fn receive(radio: Radio) !Radio.RxFrame {
    while (radio.poll()) |event| {
        if (event == .rx) return event.rx;
    }
    return error.MissingRx;
}

test "legacy data and ACK take airtime while the consumer is paused" {
    var medium = sim.Medium.init(std.testing.allocator, 50);
    defer medium.deinit();
    const tx = (try add(&medium, 1, .{ .offset_us = 70, .ppm = 100 })).radio();
    const rx_device = try add(&medium, 2, .{ .offset_us = 90, .ppm = -100 });
    const rx = rx_device.radio();
    try rx.receive(channel);
    rx_device.pause_consumer(true);
    try send(tx, &legacy_data);
    medium.advance(159);
    try equal(null, tx.poll());
    medium.advance(1);
    const started = tx.poll().?.tx_started;
    try equal(@as(?u64, 230), started.timestamp_us);
    try equal(@as(u16, 1), started.attempt);
    const data_end = 160 + (1 + legacy_data.len + 2) * 32;
    medium.run_until(data_end + sim.turnaround_us - 1);
    try equal(@as(usize, 1), medium.frames().len);
    try equal(null, tx.poll());
    medium.advance(1);
    try equal(@as(usize, 2), medium.frames().len);
    medium.advance(352);
    try equal(null, rx.poll());
    const done = try terminal(tx);
    try equal(.acked, done.status);
    try slices(u8, &.{ 2, 0, 9 }, done.ack.?.bytes);
    try equal(@as(?u64, data_end + sim.turnaround_us + 160 + 70), done.ack.?.timestamp_us);
    rx_device.pause_consumer(false);
    const received = try receive(rx);
    try equal(@as(?u64, 249), received.timestamp_us);
    try expect(received.ack_sent);
    try slices(u8, &legacy_data, received.bytes);
    try equal(medium.now_us, rx_device.on_time_us);
}

fn is_ack(_: ?*anyopaque, air: *const sim.AirFrame) bool {
    return air.automatic_ack;
}

fn is_data(_: ?*anyopaque, air: *const sim.AirFrame) bool {
    return !air.automatic_ack;
}

test "missing ACK waits a full cutoff before each retry, including the last" {
    var medium = sim.Medium.init(std.testing.allocator, 121);
    defer medium.deinit();
    const tx = (try add(&medium, 1, .{})).radio();
    const rx = (try add(&medium, 2, .{})).radio();
    try rx.receive(channel);
    medium.drop_next(2, is_ack, null);
    try tx.transmit(&.{ .bytes = &legacy_data, .channel = channel, .csma_ca = false, .max_frame_retries = 1 });
    const end = 160 + (1 + legacy_data.len + 2) * 32;
    medium.run_until(end + sim.ack_wait_us - 1);
    try equal(@as(u16, 1), tx.poll().?.tx_started.attempt);
    try equal(null, tx.poll());
    medium.advance(1);
    try equal(@as(usize, 3), medium.frames().len);
    try equal(end + sim.ack_wait_us, medium.frames()[2].start_us);
    medium.run_until(2 * (end + sim.ack_wait_us));
    try equal(@as(u16, 2), tx.poll().?.tx_started.attempt);
    try equal(.no_ack, tx.poll().?.tx_done.status);
    try expect((try receive(rx)).ack_sent);
    try expect((try receive(rx)).ack_sent);
    try expect(medium.frames()[1].dropped and medium.frames()[3].dropped);
    try equal(null, tx.poll());
}

test "same-channel overlap loses both frames, with directed links and RSSI" {
    var medium = sim.Medium.init(std.testing.allocator, 50);
    defer medium.deinit();
    const a = try add(&medium, 1, .{});
    const b = try add(&medium, 2, .{});
    const c = try add(&medium, 3, .{});
    const d = try add(&medium, 4, .{});
    try c.radio().receive(channel);
    try d.radio().receive(channel);
    medium.set_link(b, d, .{ .hears = false });
    medium.set_link(a, d, .{ .rssi = -61 });
    try send(a.radio(), &broadcast);
    medium.advance(100);
    try send(b.radio(), &broadcast);
    medium.advance(59);
    try equal(@as(i8, -61), try d.radio().rssi());
    medium.advance(1);
    try expectError(error.Busy, d.radio().rssi());
    medium.advance(1000);

    try equal(.fcs, c.radio().poll().?.rx_error);
    try equal(null, c.radio().poll());
    const received = try receive(d.radio());
    try equal(@as(i8, -61), received.rssi);
    try slices(u8, &broadcast, received.bytes);
    try equal(null, d.radio().poll());
    try expect(medium.frames()[0].collisions.isSet(c.id));
    try expect(medium.frames()[1].collisions.isSet(c.id));
}

test "CCA observes the entire interval and uses channel and threshold" {
    var medium = sim.Medium.init(std.testing.allocator, 123);
    defer medium.deinit();
    const a = try add(&medium, 1, .{});
    const b = try add(&medium, 2, .{});
    const c = try add(&medium, 3, .{});
    medium.set_link(a, b, .{ .rssi = -63 });
    try b.radio().set_cca_threshold(-65);
    try b.radio().receive(channel);
    try c.radio().receive(channel + 1);
    try b.radio().cca();
    try c.radio().cca();
    medium.advance(100);
    try send(a.radio(), &broadcast);
    medium.advance(28);
    try expect(!(try b.radio().poll().?.cca_done));
    try expect(try c.radio().poll().?.cca_done);

    try b.radio().transmit(&.{
        .bytes = &broadcast,
        .channel = channel,
        .max_csma_backoffs = 0,
    });
    medium.advance(127);
    try equal(null, b.radio().poll());
    medium.advance(1);
    try equal(.channel_access_failure, (try terminal(b.radio())).status);
    try equal(@as(usize, 1), medium.frames().len);
    try b.radio().set_cca_threshold(-60);
    try b.radio().transmit(&.{ .bytes = &broadcast, .channel = channel, .max_csma_backoffs = 0 });
    medium.advance(128);
    try equal(@as(usize, 2), medium.frames().len);
    try equal(medium.now_us, medium.frames()[1].start_us);
}

fn backoff_start(seed: u64) !u64 {
    var medium = sim.Medium.init(std.testing.allocator, seed);
    defer medium.deinit();
    const tx = (try add(&medium, 1, .{})).radio();
    const blocker = (try add(&medium, 2, .{})).radio();
    var long: [Radio.max_frame_len]u8 = @splat(0);
    @memcpy(long[0..broadcast.len], &broadcast);
    try send(blocker, &long);
    medium.advance(1);
    try tx.transmit(&.{ .bytes = &broadcast, .channel = channel });
    medium.advance(20_000);
    try equal(.sent, (try terminal(tx)).status);
    return medium.frames()[1].start_us;
}

test "seeded CSMA backoffs use slots, retry CCA and remain deterministic" {
    const first = try backoff_start(50);
    try equal(first, try backoff_start(50));
    try expect(first >= 160 + (1 + Radio.max_frame_len + 2) * 32);
    try equal(@as(u64, 0), (first - 1) % 64);
}

const frame = @import("microzig").drivers.ieee802154.frame;
const ack = @import("microzig").drivers.ieee802154.ack;
const key_set: Radio.MacKeys = .{
    .index = 7,
    .previous = @splat(6),
    .current = @splat(7),
    .next = @splat(8),
    .frame_counter = 10,
};
const secured_data = [_]u8{ 0x69, 0xa8, 9, 0x34, 0x12, 2, 0, 1, 0, 0x0d, 0, 0, 0, 0, 7, 11, 22, 33, 44, 55, 66, 0, 0, 0, 0 };
const child_peer: Radio.Peer = .{ .short = 1, .extended = .{ 1, 0, 0, 0, 0, 0, 0, 0 } };

fn send_secure(radio: Radio, bytes: []const u8, mode: Radio.TxSecurity) !void {
    try radio.transmit(&.{ .bytes = bytes, .channel = channel, .csma_ca = false, .security = mode });
}

test "secured enhanced ACK and data share each sender's counter with CSL and probing" {
    var medium = sim.Medium.init(std.testing.allocator, 7);
    defer medium.deinit();
    const tx = (try add(&medium, 1, .{})).radio();
    const rx = (try add(&medium, 2, .{})).radio();
    try tx.set_mac_keys(&key_set);
    try rx.set_mac_keys(&key_set);
    try rx.receive(channel);
    try rx.set_src_match_enabled(true);
    try rx.add_src_match(.{ .short = 1 });
    try rx.set_csl(.{ .peer = child_peer, .period = 25 });
    try rx.set_csl_sample_time(5000);
    try rx.set_ack_probing(child_peer, .{ .lqi = true, .link_margin = false, .rssi = true });
    medium.drop_next(1, is_ack, null);

    try send_secure(tx, &secured_data, .assign_counter);
    medium.advance(7000);
    const done = try terminal(tx);
    try equal(.acked, done.status);
    const transmitted = try frame.parse(medium.frames()[0].bytes());
    const parsed = try frame.parse(done.ack.?.bytes);
    // This ACK is longer than a legacy ACK's END deadline. The SFD owns it.
    try expect(medium.frames()[4].end_us > medium.frames()[3].end_us + sim.ack_wait_us);
    try expect(parsed.frame_pending);
    try equal(@as(?u32, 10), transmitted.security.?.counter);
    try equal(@as(?u32, 11), parsed.security.?.counter);
    try slices(u8, medium.frames()[0].bytes()[0..transmitted.payload_offset], done.sent_header.?);
    try expect(!std.mem.eql(u8, secured_data[15..21], medium.frames()[0].bytes()[15..21]));
    try slices(u8, medium.frames()[0].bytes(), medium.frames()[2].bytes());
    try slices(u8, medium.frames()[0].bytes(), medium.frames()[3].bytes());
    var ies = parsed.header_ies;
    const csl = (try frame.next_header_ie(&ies)).?;
    try equal(frame.csl_ie_id, csl.id);
    const expected_phase = ack.csl_phase(25, medium.frames()[4].sfd_us + sim.octet_us, 5000).?;
    try equal(expected_phase, std.mem.readInt(u16, csl.bytes[0..2], .little));
    try equal(@as(u16, 25), std.mem.readInt(u16, csl.bytes[2..4], .little));
    const probe = (try frame.next_header_ie(&ies)).?;
    try equal(frame.vendor_ie_id, probe.id);
    try slices(u8, &.{ 0x9b, 0xb8, 0xea, 0, 220, 167 }, probe.bytes);
    try equal(@as(u32, 10), (try receive(rx)).ack_security.?.frame_counter);
    try equal(@as(u32, 11), (try receive(rx)).ack_security.?.frame_counter);
    try rx.remove_src_match(.{ .short = 1 });
    try expectError(error.NotFound, rx.remove_src_match(.{ .short = 1 }));

    var reverse = secured_data;
    reverse[5] = 1;
    reverse[7] = 2;
    reverse[0] &= ~@as(u8, 0x20);
    try send_secure(rx, &reverse, .assign_counter);
    medium.advance(1500);
    try equal(.sent, (try terminal(rx)).status);
    try equal(@as(u32, 12), medium.frames()[5].security.?.counter);
    try medium.audit_security(.{});
}

const expectError = std.testing.expectError;

test "key rotation mutes unused keys, retains counters, and shares ACK state after fault" {
    var medium = sim.Medium.init(std.testing.allocator, 7);
    defer medium.deinit();
    const a = try add(&medium, 1, .{});
    const b = try add(&medium, 2, .{});
    try a.radio().set_mac_keys(&key_set);
    try b.radio().set_mac_keys(&key_set);
    try b.radio().receive(channel);
    var input = secured_data;
    input[14] = 8;
    try expectError(error.InvalidFrame, send_secure(a.radio(), &input, .assign_counter));

    const rotated: Radio.MacKeys = .{ .index = 8, .previous = @splat(7), .current = @splat(8), .next = @splat(9), .frame_counter = 0 };
    try a.radio().set_mac_keys(&rotated);
    try a.radio().transmit(&.{ .bytes = &input, .channel = channel, .csma_ca = false, .security = .assign_counter, .max_frame_retries = 0 });
    medium.advance(3000);
    try equal(.no_ack, (try terminal(a.radio())).status);
    try expect(!(try receive(b.radio())).ack_sent);
    try equal(@as(usize, 1), medium.frames().len);

    b.inject_fault(.radio_reset);
    try equal(.radio_reset, b.radio().poll().?.fault.reason);
    try b.radio().enable();
    try b.radio().receive(channel);
    try b.radio().set_mac_keys(&rotated);
    try send_secure(a.radio(), &input, .assign_counter);
    medium.advance(3000);
    try equal(.acked, (try terminal(a.radio())).status);
    try equal(@as(u32, 10), (try receive(b.radio())).ack_security.?.frame_counter);

    try send_secure(a.radio(), &secured_data, .assign_counter); // previous key was current before rotation
    medium.advance(3000);
    try equal(.acked, (try terminal(a.radio())).status);
    try equal(@as(u32, 10), (try receive(b.radio())).ack_security.?.frame_counter);
    try medium.audit_security(.{});
}

test "recorder detects nonce reuse across a power cut and checks wire MIC" {
    var medium = sim.Medium.init(std.testing.allocator, 7);
    defer medium.deinit();
    const device = try add(&medium, 1, .{});
    const tx = device.radio();
    var input = secured_data;
    input[0] &= ~@as(u8, 0x20);
    try tx.set_mac_keys(&key_set);
    try send_secure(tx, &input, .assign_counter);
    medium.advance(2000);
    try equal(.sent, (try terminal(tx)).status);
    try medium.audit_security(.{});

    device.power_cut();
    try equal(.disabled, tx.state());
    try tx.enable();
    try expectError(error.InvalidFrame, send_secure(tx, &input, .assign_counter));
    tx.set_extended_address(child_peer.extended);
    try tx.set_mac_keys(&key_set);
    try send_secure(tx, &input, .assign_counter);
    medium.advance(2000);
    try slices(u8, medium.frames()[0].bytes(), medium.frames()[1].bytes());
    try expectError(error.CounterReuse, medium.audit_security(.{}));

    const second = &medium.air.items[1];
    const header = try frame.parse(second.bytes());
    @memcpy(second.packet.storage[header.payload_offset..header.payload_end], input[header.payload_offset..header.payload_end]);
    try expectError(error.Plaintext, medium.audit_security(.{}));
}

test "CSL data retry uses a fresh counter, keep_counter preserves the header" {
    var medium = sim.Medium.init(std.testing.allocator, 7);
    defer medium.deinit();
    const tx = (try add(&medium, 1, .{})).radio();
    const rx = (try add(&medium, 2, .{})).radio();
    try tx.set_mac_keys(&key_set);
    try rx.set_mac_keys(&key_set);
    try rx.receive(channel);
    try tx.set_csl(.{ .peer = child_peer, .period = 25 });
    try tx.set_csl_sample_time(5000);
    medium.drop_next(1, is_ack, null);

    var input = secured_data[0..15].* ++ [_]u8{ 4, 13, 1, 0, 25, 0, 0x80, 0x3f } ++ secured_data[15..].*;
    input[1] |= 2;
    try send_secure(tx, &input, .assign_counter);
    medium.advance(6000);
    const done = try terminal(tx);
    try equal(.acked, done.status);
    try equal(@as(u32, 10), medium.frames()[0].security.?.counter);
    try equal(@as(u32, 11), medium.frames()[2].security.?.counter);
    const sent_header = done.sent_header.?;
    try expect(!std.mem.eql(u8, medium.frames()[0].bytes()[17..19], sent_header[17..19]));
    @memcpy(input[0..sent_header.len], sent_header);
    try send_secure(tx, &input, .keep_counter);
    medium.advance(4000);
    try equal(null, (try terminal(tx)).sent_header);
    try slices(u8, medium.frames()[2].bytes(), medium.frames()[4].bytes());
    try medium.audit_security(.{});
}

test "a transmission cut before its SFD still reports its counter" {
    var medium = sim.Medium.init(std.testing.allocator, 1);
    defer medium.deinit();
    const tx = (try add(&medium, 1, .{})).radio();
    try tx.set_mac_keys(&key_set);
    try send_secure(tx, &secured_data, .assign_counter);
    medium.advance(100);
    try tx.disable();
    const done = try terminal(tx);
    try equal(@as(?u64, 0), done.timestamp_us);
    try slices(u8, medium.frames()[0].bytes()[0..done.sent_header.?.len], done.sent_header.?);
}

test "keep_counter spends a fresh counter for a frame it never sealed under that key" {
    var medium = sim.Medium.init(std.testing.allocator, 7);
    defer medium.deinit();
    const tx = (try add(&medium, 1, .{})).radio();
    try tx.set_mac_keys(&key_set);
    var input = secured_data;
    input[0] &= ~@as(u8, 0x20);
    try send_secure(tx, &input, .assign_counter);
    medium.advance(6000);
    var done = try terminal(tx);
    @memcpy(input[0..done.sent_header.?.len], done.sent_header.?);

    // Another network key under the same index.
    var changed = key_set;
    changed.current[0] ^= 0xff;
    changed.frame_counter = 0;
    try tx.set_mac_keys(&changed);
    try send_secure(tx, &input, .keep_counter);
    medium.advance(6000);
    done = try terminal(tx);
    try equal(@as(u32, 0), medium.frames()[1].security.?.counter);
    @memcpy(input[0..done.sent_header.?.len], done.sent_header.?);

    // The same header with another payload.
    input[input.len - 5] ^= 1;
    try send_secure(tx, &input, .keep_counter);
    medium.advance(6000);
    try equal(@as(u32, 1), medium.frames()[2].security.?.counter);
    try medium.audit_security(.{});
}

test "timed TX uses local SFD time, honors timed CCA and misses past deadlines" {
    var medium = sim.Medium.init(std.testing.allocator, 1);
    defer medium.deinit();
    const tx = (try add(&medium, 1, .{ .offset_us = 800, .ppm = 200 })).radio();
    const rx = (try add(&medium, 2, .{ .offset_us = 600, .ppm = -200 })).radio();
    medium.advance(100_000);
    try rx.set_rx_on_when_idle(false);
    try rx.receive_at(channel, 101_570, 12);
    try tx.transmit(&.{ .bytes = &broadcast, .channel = channel, .tx_at_us = 101_820, .max_frame_retries = 0 });
    medium.run_until(100_839);
    try equal(null, tx.poll());
    try equal(@as(usize, 0), medium.frames().len);
    medium.advance(1);
    try equal(@as(usize, 1), medium.frames().len);
    try equal(@as(u64, 100_840), medium.frames()[0].start_us);
    medium.run_until(101_000);
    try equal(@as(?u64, 101_820), tx.poll().?.tx_started.timestamp_us);
    medium.advance(1000);
    try equal(.sent, tx.poll().?.tx_done.status);
    try equal(@as(?u64, 101_579), (try receive(rx)).timestamp_us);
    try equal(.sleep, rx.state());
    try equal(@as(u8, 200), (try tx.clock_accuracy()).ppm);

    try tx.transmit(&.{ .bytes = &broadcast, .channel = channel, .tx_at_us = tx.now_us() - 1, .max_frame_retries = 0 });
    try equal(.missed, (try terminal(tx)).status);
    try tx.transmit(&.{ .bytes = &broadcast, .channel = channel, .tx_at_us = tx.now_us() + 159, .csma_ca = false, .max_frame_retries = 0 });
    try equal(.missed, (try terminal(tx)).status);
    try expectError(error.InvalidArgument, tx.transmit(&.{ .bytes = &broadcast, .channel = channel, .tx_at_us = tx.now_us() + 500 }));
    try expectError(error.InvalidArgument, tx.transmit(&.{
        .bytes = &broadcast,
        .channel = channel,
        .tx_at_us = tx.now_us() + (@as(u64, 1) << 31) + 1,
        .max_frame_retries = 0,
    }));
    try equal(@as(usize, 1), medium.frames().len);
}

test "timed TX with a lateness setting puts its SFD that late and declares it" {
    var medium = sim.Medium.init(std.testing.allocator, 1);
    defer medium.deinit();
    const device = try add(&medium, 1, .{ .offset_us = 800, .ppm = 200 });
    const tx = device.radio();
    const rx = (try add(&medium, 2, .{ .offset_us = 600, .ppm = -200 })).radio();
    try equal(@as(u16, 0), try tx.tx_at_lateness_us());
    device.tx_at_lateness_us = 7;
    try equal(@as(u16, 7), try tx.tx_at_lateness_us());
    medium.advance(100_000);
    try rx.set_rx_on_when_idle(false);
    try rx.receive_at(channel, 101_570, 20);
    try tx.transmit(&.{ .bytes = &broadcast, .channel = channel, .tx_at_us = 101_820, .max_frame_retries = 0 });
    medium.run_until(100_846);
    try equal(@as(usize, 0), medium.frames().len);
    medium.advance(1);
    try equal(@as(usize, 1), medium.frames().len);
    // The frame starts 7 us after the on-tick test's 100_840.
    try equal(@as(u64, 100_847), medium.frames()[0].start_us);
    medium.run_until(101_007);
    try equal(@as(?u64, 101_827), tx.poll().?.tx_started.timestamp_us);
    medium.advance(1000);
    try equal(.sent, tx.poll().?.tx_done.status);
    try equal(@as(?u64, 101_586), (try receive(rx)).timestamp_us);
}

test "a receive window keeps its own end until its successor starts" {
    var medium = sim.Medium.init(std.testing.allocator, 3);
    defer medium.deinit();
    const radio = (try add(&medium, 1, .{})).radio();
    try radio.set_rx_on_when_idle(false);
    try radio.receive_at(channel, 100, 900);
    medium.run_until(500);
    try radio.receive_at(channel, 200, 100); // already ended
    medium.run_until(600);
    try equal(.receive, radio.state());
    try radio.receive_at(channel, 1500, 500);
    medium.run_until(1000);
    try equal(.sleep, radio.state());
    medium.run_until(1500);
    try equal(.receive, radio.state());
    medium.run_until(2000);
    try equal(.sleep, radio.state());
}

test "timed receive windows hand over after owned RX and hard sleep keeps future windows" {
    var medium = sim.Medium.init(std.testing.allocator, 3);
    defer medium.deinit();
    const a = (try add(&medium, 1, .{})).radio();
    const b_device = try add(&medium, 2, .{});
    const b = b_device.radio();
    try b.set_rx_on_when_idle(false);
    try b.receive_at(channel, 100, 900);
    try b.sleep();
    medium.run_until(100);
    try send(a, &broadcast);
    medium.run_until(280);
    try b.receive_at(channel + 1, 300, 1200);
    medium.run_until(700);
    try slices(u8, &broadcast, (try receive(b)).bytes);
    _ = try terminal(a);
    try a.transmit(&.{ .bytes = &broadcast, .channel = channel + 1, .csma_ca = false });
    medium.run_until(1399);
    try equal(@as(u8, channel + 1), (try receive(b)).channel);
    try equal(.receive, b.state());
    medium.run_until(1500);
    try equal(.sleep, b.state());
    const on_time = b_device.on_time_us;
    try equal(@as(u64, 1400), on_time);
    _ = try terminal(a);
    try send(a, &broadcast);
    medium.advance(1000);
    try equal(null, b.poll());
    try equal(on_time, b_device.on_time_us);

    try b.receive_at(channel, medium.now_us + 500, 500);
    try b.receive_at(channel, 0, 0);
    medium.advance(1000);
    try equal(on_time, b_device.on_time_us);
}

test "timed launch takes priority over new ACK and aborts reception at launch" {
    var medium = sim.Medium.init(std.testing.allocator, 3);
    defer medium.deinit();
    const a = (try add(&medium, 1, .{})).radio();
    const b = (try add(&medium, 2, .{})).radio();
    try b.receive(channel);
    try b.transmit(&.{ .bytes = &broadcast, .channel = channel + 1, .tx_at_us = 800, .csma_ca = false, .max_frame_retries = 0 });
    try a.transmit(&.{ .bytes = &legacy_data, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
    medium.run_until(1300);
    try expect(!(try receive(b)).ack_sent);
    try equal(.sent, (try terminal(b)).status);
    try equal(@as(usize, 2), medium.frames().len);
    medium.run_until(2000);
    try equal(.no_ack, (try terminal(a)).status);

    try b.transmit(&.{ .bytes = &broadcast, .channel = channel + 1, .tx_at_us = 2500, .csma_ca = false, .max_frame_retries = 0 });
    try send(a, &legacy_data);
    medium.run_until(2340);
    try equal(.aborted, b.poll().?.rx_error);
}

test "receive_after starts before poll, while a later idle-policy call wins" {
    var medium = sim.Medium.init(std.testing.allocator, 8);
    defer medium.deinit();
    const a_device = try add(&medium, 1, .{});
    const a = a_device.radio();
    const b = (try add(&medium, 2, .{})).radio();
    try a.set_rx_on_when_idle(false);
    a_device.pause_consumer(true);
    try a.transmit(&.{ .bytes = &broadcast, .channel = channel, .csma_ca = false, .receive_after = true });
    medium.advance(1000);
    try send(b, &broadcast);
    medium.advance(1000);
    a_device.pause_consumer(false);
    try equal(.sent, (try terminal(a)).status);
    try slices(u8, &broadcast, (try receive(a)).bytes);
    _ = try terminal(b);

    try a.transmit(&.{ .bytes = &broadcast, .channel = channel, .csma_ca = false, .receive_after = true });
    try a.set_rx_on_when_idle(false);
    medium.advance(1000);
    try send(b, &broadcast);
    medium.advance(1000);
    try equal(.sent, (try terminal(a)).status);
    try equal(null, a.poll());
    try equal(.sleep, a.state());
}

test "pending ACK to a data poll keeps RX on through response cutoff" {
    var medium = sim.Medium.init(std.testing.allocator, 8);
    defer medium.deinit();
    const child = (try add(&medium, 1, .{})).radio();
    const parent = (try add(&medium, 2, .{})).radio();
    try child.set_rx_on_when_idle(false);
    try parent.receive(channel);
    try parent.set_src_match_enabled(true);
    try parent.add_src_match(.{ .short = 1 });
    var request = legacy_data;
    request[0] = 0x63;
    request[9] = 4;
    try send(child, &request);
    medium.advance(2000);
    try expect((try receive(parent)).acked_with_frame_pending);
    try equal(@as(u8, 0x12), (try terminal(child)).ack.?.bytes[0]);
    try child.set_rx_on_when_idle(false);
    const cutoff = medium.frames()[1].end_us + sim.poll_window_us;
    medium.run_until(cutoff - 161);
    try send(parent, &broadcast);
    medium.run_until(cutoff + 500);
    try slices(u8, &broadcast, (try receive(child)).bytes);
    try equal(.sleep, child.state());
    _ = try terminal(parent);

    try parent.clear_src_match(.short);
    try send(child, &request);
    medium.advance(2000);
    try equal(@as(u8, 2), (try terminal(child)).ack.?.bytes[0]);
    try equal(.sleep, child.state());
}

test "energy scan accumulates peak with consumer delayed and reports faults before saved events" {
    var medium = sim.Medium.init(std.testing.allocator, 3);
    defer medium.deinit();
    const a = try add(&medium, 1, .{});
    const b = try add(&medium, 2, .{});
    try b.radio().energy_scan(channel, 257);
    medium.set_link(a, b, .{ .rssi = -68 });
    medium.advance(100);
    try a.radio().transmit(&.{ .bytes = &broadcast, .channel = channel, .csma_ca = false, .tx_power = -5 });
    medium.run_until(383);
    try equal(null, b.radio().poll());
    medium.advance(1);
    try expectError(error.Busy, b.radio().energy_scan(channel, 1));
    try equal(@as(i8, -73), b.radio().poll().?.energy_scan_done);
    try equal(@as(u64, 384), b.on_time_us);

    try b.radio().energy_scan(channel + 1, 100);
    b.inject_fault(.radio_timeout);
    b.inject_fault(.radio_timeout);
    try equal(.disabled, b.radio().state());
    try equal(@as(u32, 2), b.radio().fault_pending().count);
    try equal(null, b.radio().vtable.poll(b.radio().ptr, .preserve_fault));
    try equal(.radio_timeout, b.radio().poll().?.fault.reason);
    try equal(error.Aborted, b.radio().poll().?.energy_scan_failed);
    try equal(null, b.radio().poll());
    try b.radio().enable();
    try b.radio().transmit(&.{ .bytes = &broadcast, .channel = channel + 1, .csma_ca = false });
    medium.advance(160);
    b.inject_fault(.missing_capture);
    try equal(.missing_capture, b.radio().poll().?.fault.reason);
    try equal(@as(u16, 1), b.radio().poll().?.tx_started.attempt);
    const done = (b.radio().poll() orelse return error.MissingTxDone).tx_done;
    try equal(.aborted, done.status);
    try equal(null, done.timestamp_us);
    try expect(medium.frames()[1].interrupted);
}

test "sender rejects wrong DSN, wrong enhanced address, wrong channel and bad FCS" {
    const Cases = struct {
        bytes: []const u8,
        reply: []const u8,
        reply_channel: u8 = channel,
        corrupt: bool = false,
    };
    var enhanced = legacy_data;
    enhanced[1] = 0xa8;
    for ([_]Cases{
        .{ .bytes = &legacy_data, .reply = &.{ 2, 0, 8 } },
        .{ .bytes = &enhanced, .reply = &.{ 0x42, 0x28, 9, 3, 0 } },
        .{ .bytes = &legacy_data, .reply = &.{ 2, 0, 9 }, .reply_channel = channel + 1 },
        .{ .bytes = &legacy_data, .reply = &.{ 2, 0, 9 }, .corrupt = true },
    }) |case| {
        var medium = sim.Medium.init(std.testing.allocator, 3);
        defer medium.deinit();
        const a = (try add(&medium, 1, .{})).radio();
        const b = (try add(&medium, 2, .{})).radio();
        try a.transmit(&.{ .bytes = case.bytes, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
        medium.advance(160 + (1 + legacy_data.len + 2) * 32);
        if (case.corrupt) medium.corrupt_next_fcs(1, is_data, null);
        try b.transmit(&.{ .bytes = case.reply, .channel = case.reply_channel, .csma_ca = false });
        medium.advance(4000);
        try equal(.no_ack, (try terminal(a)).status);
    }
}

test "queue starvation limits secured ACKs and reserves a transmit terminal" {
    var medium = sim.Medium.init(std.testing.allocator, 2);
    defer medium.deinit();
    const a = (try add(&medium, 1, .{})).radio();
    const b_device = try add(&medium, 2, .{});
    const b = b_device.radio();
    try a.set_mac_keys(&key_set);
    try b.set_mac_keys(&key_set);
    try b.receive(channel);
    b_device.pause_consumer(true);
    for (0..34) |_| {
        try a.transmit(&.{ .bytes = &secured_data, .channel = channel, .csma_ca = false, .security = .assign_counter, .max_frame_retries = 0 });
        medium.advance(3000);
        _ = try terminal(a);
    }
    try send(b, &broadcast);
    medium.advance(1000);
    try expectError(error.Busy, send(b, &broadcast));
    b_device.pause_consumer(false);
    var secured_acks: usize = 0;
    var overrun = false;
    while (b.poll()) |event| {
        switch (event) {
            .rx => if (event.rx.ack_security != null) {
                secured_acks += 1;
            },
            .rx_error => overrun = event.rx_error == .overrun,
            .tx_done => try equal(.sent, event.tx_done.status),
            else => {},
        }
    }
    try equal(@as(usize, 32), secured_acks);
    try expect(overrun);
    try medium.audit_security(.{});
}

test "a timed TX already blocked by an ACK reports missed after the ACK ends" {
    var medium = sim.Medium.init(std.testing.allocator, 19);
    defer medium.deinit();
    const a = (try add(&medium, 1, .{})).radio();
    const b = (try add(&medium, 2, .{})).radio();
    try b.receive(channel);
    try send(a, &legacy_data);
    medium.run_until(800);
    try b.transmit(&.{ .bytes = &broadcast, .channel = channel, .tx_at_us = 1100, .csma_ca = false, .max_frame_retries = 0 });
    medium.run_until(1000);
    try equal(null, b.poll());
    medium.run_until(1200);
    try expect((try receive(b)).ack_sent);
    try equal(.missed, (try terminal(b)).status);
    try equal(.acked, (try terminal(a)).status);
    try equal(@as(usize, 2), medium.frames().len);
}

test "one-shot receive ACKs the alternate address and coalesces notifications" {
    const Wake = struct {
        fn increment(context: ?*anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(context.?));
            count.* += 1;
        }
    };
    var medium = sim.Medium.init(std.testing.allocator, 19);
    defer medium.deinit();
    const a = (try add(&medium, 1, .{})).radio();
    const b = (try add(&medium, 3, .{})).radio();
    var wakes: usize = 0;
    a.set_notify(.{ .context = &wakes, .call = Wake.increment });
    try b.set_rx_on_when_idle(false);
    try b.set_alternate_short_address(2);
    try b.receive(channel);
    try send(a, &legacy_data);
    medium.advance(1200);
    try equal(@as(usize, 1), wakes);
    try equal(.acked, (try terminal(a)).status);
    try expect((try receive(b)).ack_sent);
    try equal(.sleep, b.state());
    try send(a, &broadcast);
    medium.advance(1200);
    try equal(@as(usize, 2), wakes);
    try equal(.sent, (try terminal(a)).status);
    try equal(null, b.poll());
}

test "power cut after an on-air attempt preserves the audit and accepts a restored counter" {
    var medium = sim.Medium.init(std.testing.allocator, 7);
    defer medium.deinit();
    const device = try add(&medium, 1, .{});
    const radio = device.radio();
    var input = secured_data;
    input[0] &= ~@as(u8, 0x20);
    try radio.set_mac_keys(&key_set);
    try send_secure(radio, &input, .assign_counter);
    medium.advance(165);
    device.power_cut();
    try equal(null, radio.poll());
    try expect(medium.frames()[0].interrupted);
    try equal(@as(u64, 165), device.on_time_us);
    try radio.enable();
    radio.set_extended_address(child_peer.extended);
    try radio.set_mac_keys(&key_set);
    try radio.raise_frame_counter(key_set.frame_counter + Radio.unreported_counters);
    try radio.raise_frame_counter(0);
    try send_secure(radio, &input, .assign_counter);
    medium.advance(2000);
    try equal(.sent, (try terminal(radio)).status);
    try equal(key_set.frame_counter + Radio.unreported_counters, medium.frames()[1].security.?.counter);
    try medium.audit_security(.{});
}

test "RCP launch rejected before airtime keeps live receive and falls back after sleep" {
    for ([_]bool{ false, true }) |dormant| {
        var medium = sim.Medium.init(std.testing.allocator, 7);
        defer medium.deinit();
        const device = try add(&medium, 1, .{});
        const radio = device.radio();
        try radio.receive(channel);
        try radio.set_rx_on_when_idle(true);
        if (dormant) try radio.sleep();
        try radio.set_mac_keys(&key_set);
        try sim.SimRadio.transmit_with_poll_response(radio.ptr, &.{
            .bytes = &secured_data,
            .channel = channel + 1,
            .tx_at_us = radio.now_us() + 2000,
            .csma_ca = false,
            .max_frame_retries = 0,
            .receive_after = true,
            .security = .assign_counter,
        }, true);
        var removed = key_set;
        removed.index = 0;
        try radio.set_mac_keys(&removed);
        medium.advance(4000);
        try equal(.failed, (try terminal(radio)).status);
        try equal(@as(usize, 0), medium.frames().len);
        try equal(@as(?u8, if (dormant) channel + 1 else channel), device.tuned_channel());
    }
}

test "busy timed CCA spends no key counter and opens receive_after on failure" {
    var medium = sim.Medium.init(std.testing.allocator, 7);
    defer medium.deinit();
    const a = try add(&medium, 1, .{});
    const b = (try add(&medium, 2, .{})).radio();
    try a.radio().set_mac_keys(&key_set);
    try a.radio().set_rx_on_when_idle(false);
    var secure = secured_data;
    secure[0] &= ~@as(u8, 0x20);
    try a.radio().transmit(&.{
        .bytes = &secure,
        .channel = channel,
        .tx_at_us = 800,
        .max_frame_retries = 0,
        .security = .assign_counter,
        .receive_after = true,
    });
    var long: [Radio.max_frame_len]u8 = @splat(0);
    @memcpy(long[0..broadcast.len], &broadcast);
    try b.transmit(&.{ .bytes = &long, .channel = channel, .csma_ca = false });
    try equal(@as(?u64, 0), medium.next_deadline());
    a.clock_device().sleep_us(639);
    try equal(@as(u64, 639), a.clock_device().get_time_since_boot().to_us());
    try equal(null, a.radio().poll());
    medium.advance(1);
    const done = try terminal(a.radio());
    try equal(.channel_access_failure, done.status);
    try equal(null, done.sent_header);
    try equal(.receive, a.radio().state());
    try equal(@as(usize, 1), medium.frames().len);
    medium.advance(5000);
    try send_secure(a.radio(), &secure, .assign_counter);
    medium.advance(2000);
    try equal(.sent, (try terminal(a.radio())).status);
    try equal(key_set.frame_counter, medium.frames()[1].security.?.counter);
}

test "promiscuous bad-FCS delivery preserves corrupt FCS without acknowledging" {
    var medium = sim.Medium.init(std.testing.allocator, 3);
    defer medium.deinit();
    const a = (try add(&medium, 1, .{})).radio();
    const sniff = (try add(&medium, 3, .{})).radio();
    sniff.set_promiscuous(true);
    try sniff.set_deliver_bad_fcs(true);
    try sniff.receive(channel);
    medium.corrupt_next_fcs(1, is_data, null);
    try a.transmit(&.{ .bytes = &legacy_data, .channel = channel, .csma_ca = false, .max_frame_retries = 0 });
    medium.advance(2000);
    const received = try receive(sniff);
    try expect(!received.fcs_ok and !received.ack_sent);
    try equal(medium.frames()[0].fcs, received.fcs);
    try equal(.no_ack, (try terminal(a)).status);
    try equal(@as(usize, 1), medium.frames().len);
}

test "untimed TX and measurements leave an existing RX owner intact" {
    var medium = sim.Medium.init(std.testing.allocator, 19);
    defer medium.deinit();
    const a = (try add(&medium, 1, .{})).radio();
    const b = (try add(&medium, 2, .{})).radio();
    try b.receive(channel);
    try send(a, &legacy_data);
    medium.advance(sim.shr_us);
    try expectError(error.Busy, send(b, &broadcast));
    try expectError(error.Busy, b.energy_scan(channel, 200));
    try expectError(error.Busy, b.cca());
    medium.advance(1000);
    try expect((try receive(b)).ack_sent);
    try equal(.acked, (try terminal(a)).status);
}

test "same-channel renewal and repeated idle-off preserve a newer one-shot request" {
    var medium = sim.Medium.init(std.testing.allocator, 19);
    defer medium.deinit();
    const a = (try add(&medium, 1, .{})).radio();
    const b = (try add(&medium, 2, .{})).radio();
    try b.set_rx_on_when_idle(false);
    try b.receive(channel);
    try send(a, &broadcast);
    medium.advance(sim.shr_us);
    try b.receive(channel);
    try b.set_rx_on_when_idle(false);
    medium.advance(1000);
    _ = try receive(b);
    _ = try terminal(a);
    try equal(.receive, b.state());
    try send(a, &broadcast);
    medium.advance(1000);
    _ = try receive(b);
    try equal(.sleep, b.state());
}

test "overrun leaves the one-shot receive request live" {
    var medium = sim.Medium.init(std.testing.allocator, 19);
    defer medium.deinit();
    const a = (try add(&medium, 1, .{})).radio();
    const b = (try add(&medium, 2, .{})).radio();
    try b.receive(channel);
    for (0..32) |_| {
        try send(a, &broadcast);
        medium.advance(1000);
        _ = try terminal(a);
    }
    try b.set_rx_on_when_idle(false);
    try b.receive(channel);
    try send(a, &broadcast);
    medium.advance(1000);
    _ = try terminal(a);
    for (0..32) |_| _ = try receive(b);
    try equal(.overrun, b.poll().?.rx_error);
    try equal(.receive, b.state());
    try send(a, &broadcast);
    medium.advance(1000);
    _ = try receive(b);
    try equal(.sleep, b.state());
}

fn open_response(medium: *sim.Medium, child: Radio, parent: Radio) !u64 {
    try child.set_rx_on_when_idle(false);
    try parent.receive(channel);
    var request = legacy_data;
    request[0] = 0x63;
    request[9] = 4;
    try send(child, &request);
    medium.advance(2000);
    try expect((try receive(parent)).acked_with_frame_pending);
    try equal(.acked, (try terminal(child)).status);
    return medium.frames()[medium.frames().len - 1].end_us + sim.poll_window_us;
}

test "response RX cannot consume renewal, including renewal during its ACK" {
    var medium = sim.Medium.init(std.testing.allocator, 19);
    defer medium.deinit();
    const child = (try add(&medium, 1, .{})).radio();
    const parent = (try add(&medium, 2, .{})).radio();
    const cutoff = try open_response(&medium, child, parent);
    var downlink = legacy_data;
    downlink[5] = 1;
    downlink[7] = 2;
    try send(parent, &downlink);
    medium.advance(600); // ACK owed, turnaround in progress.
    try child.receive(channel);
    medium.advance(200); // ACK now on air.
    try child.receive(channel);
    medium.advance(1000);
    try expect((try receive(child)).ack_sent);
    try equal(.acked, (try terminal(parent)).status);
    medium.run_until(cutoff);
    try equal(.receive, child.state());
    try send(parent, &broadcast);
    medium.advance(1000);
    _ = try receive(child);
    try equal(.sleep, child.state());
}

test "measurements and timed launch promote a Receive queued behind a poll response" {
    const Work = enum { cca, scan, timed, timed_receive_after };
    for (std.enums.values(Work)) |work| {
        var medium = sim.Medium.init(std.testing.allocator, 19);
        defer medium.deinit();
        const child = (try add(&medium, 1, .{})).radio();
        const parent = (try add(&medium, 2, .{})).radio();
        _ = try open_response(&medium, child, parent);
        try child.receive(channel);
        switch (work) {
            .cca => {
                try child.cca();
                medium.advance(sim.cca_us);
                try expect(try child.poll().?.cca_done);
            },
            .scan => {
                try child.energy_scan(channel, 128);
                medium.advance(128);
                _ = child.poll().?.energy_scan_done;
            },
            .timed, .timed_receive_after => {
                try child.transmit(&.{
                    .bytes = &broadcast,
                    .channel = channel + 1,
                    .tx_at_us = child.now_us() + 1000,
                    .csma_ca = false,
                    .max_frame_retries = 0,
                    .receive_after = work == .timed_receive_after,
                });
                medium.advance(1800);
                try equal(.sent, (try terminal(child)).status);
            },
        }
        try send(parent, &broadcast); // The accepted Receive is on the old poll channel.
        medium.advance(1000);
        try equal(@as(u8, channel), (try receive(child)).channel);
        _ = try terminal(parent);
        try equal(if (work == .timed_receive_after) sim.Radio.State.receive else .sleep, child.state());
    }
}

test "a due backoff slot charges either owned RX or its immediate ACK" {
    for ([_]u64{ 200, 850 }) |owner_age| {
        var seed: u64 = 0;
        const slots = while (true) : (seed += 1) {
            var prng: std.Random.DefaultPrng = .init(seed);
            const first = prng.random().uintLessThan(u8, 8);
            const retry = prng.random().uintLessThan(u8, 16);
            if (first >= 3 and retry >= 4) break [2]u64{ first, retry };
        };
        var medium = sim.Medium.init(std.testing.allocator, seed);
        defer medium.deinit();
        const a = (try add(&medium, 1, .{})).radio();
        const b = (try add(&medium, 2, .{})).radio();
        try b.transmit(&.{ .bytes = &broadcast, .channel = channel, .max_csma_backoffs = 1 });
        const slot = slots[0] * sim.backoff_slot_us;
        medium.run_until(slot - owner_age);
        try send(a, &legacy_data);
        medium.run_until(slot + slots[1] * sim.backoff_slot_us + sim.cca_us - 1);
        try equal(@as(usize, 2), medium.frames().len);
        try expect((try receive(b)).ack_sent);
        try equal(.acked, (try terminal(a)).status);
        medium.advance(1);
        try equal(@as(usize, 3), medium.frames().len);
        try equal(slot + slots[1] * sim.backoff_slot_us + sim.cca_us, medium.frames()[2].start_us);
    }
}

test "stopping sender ACK wait or drain returns no_ack without receive_after or retry" {
    const Stop = enum { sleep, disable, fault };
    for (std.enums.values(Stop)) |stop| {
        for ([_]bool{ false, true }) |draining| {
            var medium = sim.Medium.init(std.testing.allocator, 19);
            defer medium.deinit();
            const a = try add(&medium, 1, .{});
            const tx = a.radio();
            const b = (try add(&medium, 2, .{})).radio();
            try b.receive(channel);
            try tx.transmit(&.{ .bytes = &legacy_data, .channel = channel, .csma_ca = false, .receive_after = true });
            medium.advance(576);
            try expectError(error.InvalidState, tx.rssi());
            if (draining) {
                medium.advance(sim.turnaround_us + sim.shr_us);
                try expectError(error.Busy, tx.rssi());
            }
            switch (stop) {
                .sleep => try tx.sleep(),
                .disable => try tx.disable(),
                .fault => a.inject_fault(.radio_timeout),
            }
            try equal(.no_ack, (try terminal(tx)).status);
            medium.advance(2000);
            try equal(if (stop == .sleep) Radio.State.sleep else .disabled, tx.state());
            try equal(@as(usize, 2), medium.frames().len);
        }
    }
}

test "enhanced polls preserve the visible command through encryption and payload IEs" {
    for ([_]bool{ false, true }) |payload_ies| {
        var medium = sim.Medium.init(std.testing.allocator, 7);
        defer medium.deinit();
        const child = (try add(&medium, 1, .{})).radio();
        const parent = (try add(&medium, 2, .{})).radio();
        try child.set_rx_on_when_idle(false);
        try child.set_mac_keys(&key_set);
        try parent.set_mac_keys(&key_set);
        try parent.receive(channel);
        var poll_header = secured_data[0..15].*;
        poll_header[0] = 0x6b;
        const plain = poll_header ++ [_]u8{ 4, 0, 0, 0, 0 };
        poll_header[1] |= 2;
        // Header Termination 1, group 1 IE with one octet, payload termination,
        // then the command ID and four bytes reserved for the MIC.
        const with_ies = poll_header ++ [_]u8{ 0, 0x3f, 1, 0x88, 0xca, 0, 0xf8, 4, 0, 0, 0, 0 };
        try send_secure(child, if (payload_ies) &with_ies else &plain, .assign_counter);
        medium.advance(3000);
        try equal(.acked, (try terminal(child)).status);
        try expect((try receive(parent)).acked_with_frame_pending);
        try equal(.receive, child.state());
        try send(parent, &broadcast);
        medium.advance(1000);
        try slices(u8, &broadcast, (try receive(child)).bytes);
        _ = try terminal(parent);

        // An externally encrypted command does not carry its command identity
        // in the clear. It still gets its authenticated, pending ACK.
        const air_bytes = medium.frames()[0].bytes();
        try send_secure(child, air_bytes, .none);
        medium.advance(3000);
        try equal(.acked, (try terminal(child)).status);
        try expect((try receive(parent)).acked_with_frame_pending);
        try equal(.sleep, child.state());
    }
}

fn resolved_key(_: *const sim.AirFrame) ?[16]u8 {
    return key_set.current;
}

test "external key resolver overrides even a known installed index" {
    var original = sim.Medium.init(std.testing.allocator, 7);
    defer original.deinit();
    const source = try add(&original, 1, .{});
    var input = secured_data;
    input[0] &= ~@as(u8, 0x20);
    try source.radio().set_mac_keys(&key_set);
    try send_secure(source.radio(), &input, .assign_counter);
    original.advance(2000);
    source.power_cut();
    try source.radio().enable();
    source.radio().set_extended_address(child_peer.extended);
    try source.radio().set_mac_keys(&key_set);
    input[15] ^= 1;
    try send_secure(source.radio(), &input, .assign_counter);
    original.advance(2000);

    var medium = sim.Medium.init(std.testing.allocator, 7);
    defer medium.deinit();
    const tx = (try add(&medium, 1, .{})).radio();
    for (original.frames(), 0..) |*record, i| {
        var guess = key_set;
        guess.current = @splat(@intCast(20 + i));
        try tx.set_mac_keys(&guess);
        try send_secure(tx, record.bytes(), .none);
        medium.advance(2000);
        try equal(.sent, (try terminal(tx)).status);
    }
    try medium.audit_security(.{});
    try expectError(error.CounterReuse, medium.audit_security(.{ .resolve_key = resolved_key }));
}
