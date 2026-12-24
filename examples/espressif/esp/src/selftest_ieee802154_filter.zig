//! Which frames reach the caller and which are ACKed while the receive filter
//! admits frames without a destination address. Flash this image to two boards,
//! any of C6 and H2. Send `p` to one of them, the peer, then `t` to the other,
//! the tested board. The peer sends every form in a loop. The tested board
//! counts them under each filter setting and prints DONE. The peer judges the
//! ACKs that it gets: a frame that is not for the tested board earns none under
//! any setting. Read the peer's last line after the tested board's DONE.
//! Channel 25, PAN 0x1234, tested board short 0x0001, peer short 0x0003.
const std = @import("std");
const bench = @import("ieee802154_bench.zig");
const Radio = bench.Interface;

pub const panic = bench.panic;
pub const std_options = bench.std_options;
pub const microzig_options = bench.options();
pub const esp_ieee802154_portable: bench.hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
pub const ieee802154_enhanced = true;
comptime {
    bench.export_startup();
}

const suite = "ieee802154_filter";
const tested = [8]u8{ 1, 0, 0, 0, 0, 0, 0, 2 };
const peer = [8]u8{ 3, 0, 0, 0, 0, 0, 0, 2 };

/// The settings that admit a frame.
const Admits = enum {
    /// Addressed to the tested board or broadcast.
    always,
    /// No destination address, from the tested board's PAN.
    own_pan,
    /// No destination address, from another PAN: `set_accept_unaddressed` only.
    unaddressed,
    /// Like `unaddressed`, but the MAC may drop it. The count is reported, not judged.
    unaddressed_reported,
    never,

    fn expected(self: Admits, setting: Setting) ?bool {
        return switch (self) {
            .always => true,
            .own_pan => setting != .off,
            .unaddressed => setting == .unaddressed,
            .unaddressed_reported => if (setting == .unaddressed) null else false,
            .never => false,
        };
    }
};

const Setting = enum { off, coordinator, unaddressed };

const Form = struct {
    name: []const u8,
    /// Without the FCS. Octet 2 is the sequence number.
    bytes: []const u8,
    admits: Admits,

    fn earns_ack(self: *const Form) bool {
        return self.admits == .always and self.bytes[0] & 0x20 != 0;
    }

    fn write(self: *const Form, index: usize, buffer: *[64]u8) []u8 {
        const bytes = buffer[0..self.bytes.len];
        @memcpy(bytes, self.bytes);
        bytes[2] = sequence_base + @as(u8, @intCast(index));
        return bytes;
    }
};

const sequence_base = 0x40;
/// Level 5, key ID mode 1, a counter, key index 1.
const auxiliary = [6]u8{ 0x0d, 1, 0, 0, 0, 1 };
/// A CSL IE with phase 1000 and period 3125, then header termination 2.
const csl_ies = [8]u8{ 0x04, 0x0d, 0xe8, 0x03, 0x35, 0x0c, 0x80, 0x3f };
/// A vendor IE of the same length.
const vendor_ies = [8]u8{ 0x04, 0x00, 0x5e, 0x00, 0x00, 0x00, 0x80, 0x3f };
/// A payload octet and a MIC, which the driver does not verify.
const secured = [5]u8{ 4, 0xa1, 0xa2, 0xa3, 0xa4 };

const forms = [_]Form{
    .{ .name = "v1", .admits = .always, .bytes = &.{ 0x61, 0x98, 0, 0x34, 0x12, 1, 0, 3, 0, 0xda } },
    .{ .name = "v2", .admits = .always, .bytes = &.{ 0x61, 0xa8, 0, 0x34, 0x12, 1, 0, 3, 0, 0xda } },
    .{ .name = "v2_ie", .admits = .always, .bytes = &([_]u8{ 0x61, 0xaa, 0, 0x34, 0x12, 1, 0, 3, 0 } ++ vendor_ies ++ .{0xda}) },
    .{ .name = "v2_secured", .admits = .always, .bytes = &([_]u8{ 0x69, 0xa8, 0, 0x34, 0x12, 1, 0, 3, 0 } ++ auxiliary ++ secured) },
    .{ .name = "csl_data", .admits = .always, .bytes = &([_]u8{ 0x69, 0xaa, 0, 0x34, 0x12, 1, 0, 3, 0 } ++ auxiliary ++ csl_ies ++ secured) },
    .{ .name = "csl_poll", .admits = .always, .bytes = &([_]u8{ 0x6b, 0xaa, 0, 0x34, 0x12, 1, 0, 3, 0 } ++ auxiliary ++ csl_ies ++ secured) },
    .{ .name = "v2_two_pans", .admits = .always, .bytes = &.{ 0x21, 0xa8, 0, 0x34, 0x12, 1, 0, 0x34, 0x12, 3, 0, 0xda } },
    .{ .name = "v2_ext_source", .admits = .always, .bytes = &([_]u8{ 0x61, 0xe8, 0, 0x34, 0x12, 1, 0 } ++ peer ++ .{0xda}) },
    .{ .name = "v2_ext_both", .admits = .always, .bytes = &([_]u8{ 0x21, 0xec, 0, 0x34, 0x12 } ++ tested ++ peer ++ .{0xda}) },
    .{ .name = "v2_no_pan", .admits = .always, .bytes = &([_]u8{ 0x61, 0xec, 0 } ++ tested ++ peer ++ .{0xda}) },
    .{ .name = "v2_broadcast", .admits = .always, .bytes = &.{ 0x41, 0xa8, 0, 0x34, 0x12, 0xff, 0xff, 3, 0, 0xda } },
    .{ .name = "nodest_v0", .admits = .own_pan, .bytes = &.{ 0x01, 0x80, 0, 0x34, 0x12, 3, 0, 0xda } },
    .{ .name = "nodest_v2", .admits = .own_pan, .bytes = &.{ 0x01, 0xa0, 0, 0x34, 0x12, 3, 0, 0xda } },
    .{ .name = "nodest_v0_foreign", .admits = .unaddressed_reported, .bytes = &.{ 0x01, 0x80, 0, 0x78, 0x56, 3, 0, 0xda } },
    .{ .name = "nodest_v2_foreign", .admits = .unaddressed, .bytes = &.{ 0x01, 0xa0, 0, 0x78, 0x56, 3, 0, 0xda } },
    // Each asks for an ACK. Version 1 is the hardware's own to answer.
    .{ .name = "v1_other_pan", .admits = .never, .bytes = &.{ 0x61, 0x98, 0, 0x78, 0x56, 1, 0, 3, 0, 0xda } },
    .{ .name = "v1_other_short", .admits = .never, .bytes = &.{ 0x61, 0x98, 0, 0x34, 0x12, 5, 0, 3, 0, 0xda } },
    .{ .name = "v1_other_extended", .admits = .never, .bytes = &([_]u8{ 0x61, 0x9c, 0, 0x34, 0x12 } ++ [_]u8{9} ++ tested[1..].* ++ .{ 3, 0, 0xda }) },
    .{ .name = "v2_other_pan", .admits = .never, .bytes = &.{ 0x61, 0xa8, 0, 0x78, 0x56, 1, 0, 3, 0, 0xda } },
    .{ .name = "v2_other_short", .admits = .never, .bytes = &.{ 0x61, 0xa8, 0, 0x34, 0x12, 5, 0, 3, 0, 0xda } },
    .{ .name = "v2_other_extended", .admits = .never, .bytes = &([_]u8{ 0x61, 0xec, 0, 9 } ++ tested[1..].* ++ peer ++ .{0xda}) },
};

/// Between two frames of the peer: a full enhanced ACK and its reader fit.
const gap_ms = 8;
/// Rounds of all forms that a setting is watched for.
const rounds = 20;
/// A setting that heard fewer rounds of the version 1 frame has no result.
const min_rounds = 10;
/// A frame that the MAC judged under the last setting has ended and been read by then.
const settle_ms = 2 * gap_ms;
const watch_us = rounds * forms.len * (gap_ms + 2) * 1_000;

var heap: bench.microzig.Allocator = undefined;
var device: bench.Driver = .{};

pub fn main() void {
    run() catch |err| bench.check_error(suite, "execution", err);
    std.log.info("SELFTEST {s} DONE", .{suite});
    while (true) bench.pause_ms(1000);
}

fn run() !void {
    std.log.info("{s} channel={d} pan=0x{x} send p for the peer, t for the tested board", .{ suite, bench.channel, bench.pan });
    const as_peer = while (true) {
        var command: [1]u8 = undefined;
        if (bench.hal.usb_serial_jtag.read(&command) != 0) switch (command[0]) {
            'p' => break true,
            't' => break false,
            else => {},
        };
        bench.pause_ms(1);
    };
    heap = try bench.microzig.Allocator.init_with_heap(16384);
    defer bench.retire(&device, suite, false);
    errdefer bench.report_failure(suite, &device, false);
    const radio = try bench.open(&device, heap.allocator(), if (as_peer) 3 else 1);
    radio.set_extended_address(if (as_peer) peer else tested);
    // The ACK of a secured frame is secured with the same key index.
    try radio.set_mac_keys(&.{ .index = 1, .previous = @splat(0x11), .current = @splat(0x22), .next = @splat(0x33), .frame_counter = 1 });
    try radio.receive(bench.channel);
    if (as_peer) return send_forms(radio);

    for ([_]Setting{ .off, .coordinator, .unaddressed, .off }) |setting| {
        radio.set_pan_coordinator(setting == .coordinator);
        try radio.set_accept_unaddressed(setting == .unaddressed);
        try watch(radio, setting);
    }
}

fn watch(radio: Radio, setting: Setting) !void {
    bench.pause_ms(settle_ms);
    while (bench.poll_with_fault_log(radio)) |event| if (event == .fault) return error.HardwareFault;
    var delivered: [forms.len]u32 = @splat(0);
    var acked: [forms.len]u32 = @splat(0);
    const end = radio.now_us() + watch_us;
    while (radio.now_us() < end) {
        while (bench.poll_with_fault_log(radio)) |event| switch (event) {
            // The driver also faults on an ACK that a refused frame got.
            .fault => return error.HardwareFault,
            .rx => |rx| {
                if (rx.bytes.len < 3) continue;
                const index = rx.bytes[2] -% sequence_base;
                if (index >= forms.len) continue;
                var buffer: [64]u8 = undefined;
                if (!std.mem.eql(u8, rx.bytes, forms[index].write(index, &buffer))) continue;
                delivered[index] += 1;
                acked[index] += @intFromBool(rx.ack_sent);
            },
            else => {},
        };
        bench.pause_ms(1);
    }
    // Version 1 passes under every setting, so it tells how much was sent.
    const heard = delivered[0];
    if (heard < min_rounds) return error.NoPeer;
    for (&forms, delivered, acked) |*form, count, acks| {
        const acks_ok = if (form.earns_ack()) is_most(acks, count) else acks == 0;
        const wanted = form.admits.expected(setting) orelse {
            std.log.info("RESULT {s} {s} setting={t} delivered={d}/{d} reported, not judged", .{ suite, form.name, setting, count, heard });
            if (!acks_ok) bench.check(suite, form.name, false, "setting={t} ack_sent={d}", .{ setting, acks });
            continue;
        };
        const ok = if (wanted) is_most(count, heard) else count == 0;
        bench.check(suite, form.name, ok and acks_ok, "setting={t} delivered={d}/{d} ack_sent={d}", .{ setting, count, heard, acks });
    }
}

/// A few frames may be lost on air.
fn is_most(count: u32, of: u32) bool {
    return count * 4 >= of * 3;
}

fn send_forms(radio: Radio) !void {
    var sent: [forms.len]u32 = @splat(0);
    var acked: [forms.len]u32 = @splat(0);
    while (true) {
        for (0..rounds) |_| for (&forms, 0..) |*form, i| {
            var buffer: [64]u8 = undefined;
            const result = bench.send(radio, form.write(i, &buffer), false) catch |err| if (err == error.Busy) continue else return err;
            sent[i] += @intFromBool(result.status != .failed);
            acked[i] += @intFromBool(result.status == .acked);
            while (bench.poll_with_fault_log(radio)) |event| if (event == .fault) return error.HardwareFault;
            bench.pause_ms(gap_ms);
        };
        var stray: u32 = 0;
        var unanswered: u32 = 0;
        for (&forms, sent, acked) |*form, frames, acks| {
            if (form.earns_ack()) {
                unanswered += @intFromBool(acks == 0);
                continue;
            }
            stray += acks;
            if (acks != 0) std.log.info("SELFTEST {s} stray_ack form={s} sent={d} acked={d}", .{ suite, form.name, frames, acks });
        }
        // Without the tested board nothing is answered, which proves nothing.
        bench.check(suite, "peer_acks", stray == 0 and unanswered == 0, "rounds={d} stray={d} unanswered_forms={d}", .{ sent[0], stray, unanswered });
    }
}
