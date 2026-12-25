const std = @import("std");
const mz = @import("microzig");
const rail = @import("rail");
const time = mz.hal.time;
const trial = @import("rail_trial.zig");
const channel = trial.channel;
const second = trial.second;
const print = trial.print;
const status = trial.status;
const call = trial.call;

pub const microzig_options: mz.Options = .{ .hal = .{ .radio = .{} } };

comptime {
    mz.export_startup();
}

const Frame = struct {
    length: u16,
    rssi: i8,
    lqi: u8,
    offset: rail.sl_rail_frequency_offset_t,
    bytes: [12]u8 = undefined,
};
const Counters = struct {
    received: u32 = 0,
    dropped: u32 = 0,
    sent: u32 = 0,
    tx_errors: u32 = 0,
    rx_overflows: u32 = 0,
    invalid_packet_info: u32 = 0,
    packet_details_errors: u32 = 0,
    first_details_error: rail.sl_rail_status_t = 0,
    last_details_error: rail.sl_rail_status_t = 0,
    assertions_seen: u32 = 0,
};
// The foreground takes one short PRIMASK section to pop or snapshot. The
// callback copies a bounded prefix before RAIL reclaims its RX packet.
var frames: [64]Frame = undefined;
var read_index: u6 = 0;
var queued: u7 = 0;
var counters: Counters = .{};
var rx_offset: rail.sl_rail_frequency_offset_t = rail.SL_RAIL_FREQUENCY_OFFSET_INVALID;
// One call handles all calibrations that RAIL still marks pending.
var calibrate_pending = false;
// At most one TX owns the FIFO until its completion event.
var tx_pending = false;

pub fn main() void {
    trial.init_console();
    const events = trial.base_events | rail.SL_RAIL_EVENT_RX_SYNC_0_DETECT | rail.SL_RAIL_EVENTS_RX_COMPLETION;
    var failure: ?[]const u8 = if (trial.configure(on_events, events, .receive)) null else "configuration";
    var next_tx = time.get_time_since_boot() + second;
    var next_report = next_tx + 4 * second;
    var sequence: u8 = 0;

    while (true) {
        while (trial.take_assertion()) |err| {
            print("RAIL assert {d}, line {d}", .{ err.code, err.line });
            failure = "RAIL assertion";
        }

        const now = time.get_time_since_boot();
        if (failure == null and take_calibration_request()) {
            if (!status("sl_rail_calibrate", call(rail.sl_rail_calibrate, .{ trial.handle, null, rail.SL_RAIL_CAL_ALL_PENDING })))
                failure = "calibration";
        }
        if (now >= next_tx) {
            next_tx = now + second;
            if (failure == null) {
                if (!send(sequence)) failure = "transmit";
                sequence +%= 1;
            }
        }
        if (take_frame()) |frame| {
            const bytes = frame.bytes[0..@min(frame.length, frame.bytes.len)];
            if (frame.offset == rail.SL_RAIL_FREQUENCY_OFFSET_INVALID) {
                print("RX len={d} RSSI={d} dBm LQI={d} bytes={x}", .{ frame.length, frame.rssi, frame.lqi, bytes });
            } else {
                print("RX len={d} RSSI={d} dBm LQI={d} offset={d} RAIL units bytes={x}", .{
                    frame.length, frame.rssi, frame.lqi, frame.offset, bytes,
                });
            }
        }
        if (now >= next_report) {
            next_report = now + 5 * second;
            const counts = read_counters();
            print("RX={d} dropped={d} RX FIFO overflows={d} invalid packet info={d} packet details errors={d} TX={d} TX errors={d} assertions omitted={d}", .{
                counts.received,              counts.dropped, counts.rx_overflows, counts.invalid_packet_info,
                counts.packet_details_errors, counts.sent,    counts.tx_errors,    counts.assertions_seen -| trial.assertion_capacity,
            });
            if (counts.packet_details_errors != 0) {
                print("sl_rail_get_rx_packet_details failures: first={d} last={d}", .{
                    counts.first_details_error, counts.last_details_error,
                });
            }
            const reason: ?[]const u8 = if (counts.assertions_seen != 0)
                "RAIL assertion"
            else
                failure orelse if (counts.tx_errors != 0 or counts.rx_overflows != 0 or
                    counts.invalid_packet_info != 0 or counts.packet_details_errors != 0)
                    "radio errors"
                else if (counts.sent == 0)
                    "no TX completion"
                else if (counts.received == 0)
                    "no RX frames"
                else
                    null;
            if (reason) |err| print("rail_link: FAIL ({s})", .{err}) else print("rail_link: PASS", .{});
        }
        time.sleep_ms(1);
    }
}

fn send(sequence: u8) bool {
    const result = start_broadcast(sequence);
    if (result.pending) {
        print("TX completion timed out", .{});
        return false;
    }
    print("sl_rail_write_tx_fifo = {d} bytes", .{result.written});
    if (result.start) |code| return status("sl_rail_start_tx", code);
    return false;
}

fn start_broadcast(sequence: u8) struct { pending: bool = false, written: u16 = 0, start: ?rail.sl_rail_status_t = null } {
    const cs = mz.hal.radio.mask_interrupts();
    defer cs.leave();
    if (tx_pending) return .{ .pending = true };
    // IEEE 802.15.4 data frame with broadcast PAN and short destination,
    // source PAN 0x4d47 and short source 0x0024. RAIL appends the FCS.
    const mac = [_]u8{ 0x01, 0x88, sequence, 0xff, 0xff, 0xff, 0xff, 0x47, 0x4d, 0x24, 0x00, 'M', 'G', '2', '4' };
    const packet = [_]u8{mac.len + 2} ++ mac;
    const written = rail.sl_rail_write_tx_fifo(trial.handle, &packet, packet.len, true);
    if (written != packet.len) return .{ .written = written };
    tx_pending = true;
    const code = rail.sl_rail_start_tx(trial.handle, channel, rail.SL_RAIL_TX_OPTIONS_DEFAULT, null);
    if (code != rail.SL_RAIL_STATUS_NO_ERROR) tx_pending = false;
    return .{ .written = written, .start = code };
}

fn on_events(rail_handle: rail.sl_rail_handle_t, events: rail.sl_rail_events_t) callconv(.c) void {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    if (events & rail.SL_RAIL_EVENT_CAL_NEEDED != 0) calibrate_pending = true;
    if (events & rail.SL_RAIL_EVENTS_TX_COMPLETION != 0) {
        tx_pending = false;
        if (events & rail.SL_RAIL_EVENT_TX_PACKET_SENT != 0) counters.sent +|= 1;
        if (events & (rail.SL_RAIL_EVENTS_TX_COMPLETION & ~rail.SL_RAIL_EVENT_TX_PACKET_SENT) != 0)
            counters.tx_errors +|= 1;
    }
    if (events & rail.SL_RAIL_EVENT_RX_FIFO_OVERFLOW != 0) counters.rx_overflows +|= 1;
    // sl_rail.h documents that the next radio transition can overwrite the
    // estimate. A sync coalesced with completion is already too late to sample.
    if (events & rail.SL_RAIL_EVENTS_RX_COMPLETION != 0) {
        if (events & rail.SL_RAIL_EVENT_RX_PACKET_RECEIVED != 0)
            receive(rail_handle, if (events & rail.SL_RAIL_EVENT_RX_SYNC_0_DETECT == 0) rx_offset else rail.SL_RAIL_FREQUENCY_OFFSET_INVALID);
        rx_offset = rail.SL_RAIL_FREQUENCY_OFFSET_INVALID;
    } else if (events & rail.SL_RAIL_EVENT_RX_SYNC_0_DETECT != 0) {
        rx_offset = rail.sl_rail_get_rx_freq_offset(rail_handle);
    }
}

fn receive(rail_handle: rail.sl_rail_handle_t, offset: rail.sl_rail_frequency_offset_t) void {
    var info: rail.sl_rail_rx_packet_info_t = undefined;
    const packet = rail.sl_rail_get_rx_packet_info(rail_handle, rail.SL_RAIL_RX_PACKET_HANDLE_NEWEST, &info);
    if (packet == rail.SL_RAIL_RX_PACKET_HANDLE_INVALID) {
        counters.invalid_packet_info +|= 1;
        return;
    }
    var details = std.mem.zeroes(rail.sl_rail_rx_packet_details_t);
    const code = rail.sl_rail_get_rx_packet_details(rail_handle, packet, &details);
    if (code != rail.SL_RAIL_STATUS_NO_ERROR) {
        if (counters.packet_details_errors == 0) counters.first_details_error = code;
        counters.last_details_error = code;
        counters.packet_details_errors +|= 1;
        return;
    }
    counters.received +|= 1;
    if (queued == frames.len) {
        counters.dropped +|= 1;
        return;
    }
    var frame: Frame = .{
        .length = info.packet_bytes,
        .rssi = details.rssi_dbm,
        .lqi = details.lqi,
        .offset = offset,
    };
    const prefix = @min(frame.length, frame.bytes.len);
    const first = @min(info.first_portion_bytes, prefix);
    if (first != 0) @memcpy(frame.bytes[0..first], info.p_first_portion_data[0..first]);
    if (first < prefix) @memcpy(frame.bytes[first..prefix], info.p_last_portion_data[0 .. prefix - first]);
    frames[read_index +% @as(u6, @truncate(queued))] = frame;
    queued += 1;
}

fn take_frame() ?Frame {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    if (queued == 0) return null;
    const frame = frames[read_index];
    read_index +%= 1;
    queued -= 1;
    return frame;
}

fn take_calibration_request() bool {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    if (tx_pending or !calibrate_pending) return false;
    calibrate_pending = false;
    return true;
}

fn read_counters() Counters {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    var result = counters;
    result.assertions_seen = trial.read_assertion_count();
    return result;
}
