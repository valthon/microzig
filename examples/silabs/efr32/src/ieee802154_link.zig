//! Sends and receives IEEE 802.15.4 frames through the shared radio interface
//! on channel 25 at 0 dBm, and prints counters. Two boards with this image find
//! each other: a board sends broadcast frames until it hears another one, then
//! unicast frames that ask that board for an ACK. Every second one of these is
//! secured, which the other board checks and answers with a secured ACK.
const std = @import("std");
const mz = @import("microzig");
const selftest = @import("selftest.zig");
const time = mz.hal.time;
const radioaes = mz.hal.radioaes;
const link = @import("ieee802154_link_frames.zig").Link(mz.drivers);
const Interface = mz.drivers.base.IEEE802154_Radio;

pub const microzig_options: mz.Options = .{ .hal = .{
    .radio = .{},
    .ieee802154_enhanced = true,
    .claims = &.{radioaes.resources()},
} };
pub const panic = mz.panic;

comptime {
    mz.export_startup();
}

const Driver = mz.hal.ieee802154.Radio(.{});
var driver: Driver = undefined;

const channel = 25;
const send_period_us = 200_000;
const report_period_us = 2_000_000;

pub fn main() void {
    selftest.reopen_console();
    driver.init() catch |failure| return stop("init", failure);
    const radio = driver.ieee802154_radio();
    const devinfo = mz.chip.peripherals.DEVINFO;
    var extended: [8]u8 = undefined;
    std.mem.writeInt(u32, extended[0..4], devinfo.EUI64L.raw, .little);
    std.mem.writeInt(u32, extended[4..8], devinfo.EUI64H.raw, .little);
    // 0xfffe and 0xffff are not addresses of a board.
    const address = std.mem.readInt(u16, extended[0..2], .little) & 0x7fff;
    start(radio, address, extended) catch |failure| return stop("start", failure);
    selftest.print("ieee802154_link: channel {d}, address 0x{x:0>4}\r\n", .{ channel, address });

    const cipher: radioaes.Cipher = .{ .key = link.key };
    var counters: link.Counters = .{};
    var peer: u16 = link.broadcast;
    var sequence: u8 = 0;
    var sending = false;
    var next_send = time.get_time_since_boot();
    var next_report = next_send + report_period_us;
    while (true) {
        while (radio.poll()) |event| switch (event) {
            .rx => |frame| if (link.receive(&counters, cipher, &frame)) |found| {
                peer = found;
            },
            .rx_error => counters.receive_errors += 1,
            .tx_done => |done| {
                sending = false;
                switch (done.status) {
                    .sent => counters.sent += 1,
                    .acked => counters.acked += 1,
                    .no_ack => {
                        counters.not_acked += 1;
                        peer = link.broadcast;
                    },
                    .channel_access_failure => counters.channel_busy += 1,
                    .aborted, .failed, .missed => counters.not_sent += 1,
                }
            },
            .fault => |fault| {
                counters.faults += 1;
                sending = false;
                selftest.print("fault {t}, {d}\r\n", .{ fault.reason, fault.count });
                resume_radio(radio) catch |failure| return stop("restart", failure);
            },
            else => {},
        };
        const now = time.get_time_since_boot();
        if (!sending and now >= next_send) {
            next_send = now + send_period_us;
            sequence +%= 1;
            const result = if (peer != link.broadcast and sequence & 1 != 0)
                radio.transmit(&.{
                    .bytes = &link.secured_frame(sequence, peer, extended),
                    .channel = channel,
                    .security = .assign_counter,
                })
            else
                radio.transmit(&.{ .bytes = &link.data_frame(sequence, peer, address), .channel = channel });
            if (result) |_| {
                sending = true;
            } else |failure| if (failure != error.Busy) return stop("transmit", failure);
        }
        if (now >= next_report) {
            next_report = now + report_period_us;
            report(&counters);
        }
    }
}

fn start(radio: Interface, address: u16, extended: [8]u8) !void {
    radio.set_pan_id(link.pan);
    radio.set_short_address(address);
    radio.set_extended_address(extended);
    try radio.set_mac_keys(&.{
        .index = link.key_index,
        .previous = @splat(0),
        .current = link.key,
        .next = @splat(0),
        .frame_counter = 0,
    });
    try radio.set_tx_power(0);
    try resume_radio(radio);
}

fn resume_radio(radio: Interface) !void {
    try radio.enable();
    try radio.set_rx_on_when_idle(true);
    try radio.receive(channel);
}

fn report(counters: *const link.Counters) void {
    selftest.print("received {d} (rssi {d}, secured {d}, refused {d}), errors {d}, sent {d}, acked {d}, no ACK {d}, busy {d}, not sent {d}, faults {d}\r\n", .{
        counters.received,       counters.last_rssi, counters.secured, counters.refused,
        counters.receive_errors, counters.sent,      counters.acked,   counters.not_acked,
        counters.channel_busy,   counters.not_sent,  counters.faults,
    });
}

fn stop(comptime step: []const u8, failure: anyerror) void {
    while (true) {
        selftest.print("ieee802154_link: " ++ step ++ " failed: {t}\r\n", .{failure});
        time.sleep_us(report_period_us);
    }
}
