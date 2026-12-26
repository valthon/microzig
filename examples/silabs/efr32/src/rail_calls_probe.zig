//! Calls every entry of the IEEE 802.15.4 driver's RAIL table on a board without
//! a peer, and prints one line for each. It sends broadcast frames that ask for no
//! answer. A frame that asks for an ACK needs a peer, so the calls that shape an
//! ACK are only shown to return. It also measures the time of a clear channel
//! assessment and how far the preamble is from its start tick.
const std = @import("std");
const mz = @import("microzig");
const selftest = @import("selftest.zig");
const aes_probe = @import("rail_aes_probe.zig");
const time = mz.hal.time;
const radio = mz.hal.radio;
const Events = radio.rail_calls.Events;
const Status = radio.rail_calls.Status;
const Results = selftest.Results;

pub const microzig_options: mz.Options = .{ .hal = .{ .radio = .{}, .claims = &.{mz.hal.radioaes.resources()} } };
pub const panic = mz.panic;

comptime {
    mz.export_startup();
}

const calls = radio.rail.calls(true);

const channel = 25;
const pan = 0x4d47;
const address = 0x0001;
/// A data frame, version 0, from `address` to the broadcast address, without an
/// ACK request. The radio appends the FCS.
const frame = [_]u8{ 0x41, 0x88, 0x01, 0x47, 0x4d, 0xff, 0xff, 0x01, 0x00 } ++ "rail_calls_probe".*;
const fifo_len = 1 + frame.len;
const no_ack: radio.rail_calls.TxOptions = .{};
const csma: radio.rail_calls.Csma = .{};
const csma_runs = 5;
const single_cca: radio.rail_calls.Csma = .{ .min_exponent = 0, .max_exponent = 0, .tries = 1 };
const cca_runs = 200;
/// The driver's budget for an assessment, 330 us, and what its lead has to spare.
const cca_limit_us = 430;
const scheduled_runs = 50;
const start_limit_us = 100_000;
/// The longest CSMA run and the frame.
const tx_limit_us = 100_000;
const tx_completion: Events = .{
    .tx_packet_sent = true,
    .tx_aborted = true,
    .tx_blocked = true,
    .tx_underflow = true,
    .tx_channel_busy = true,
    .tx_scheduled_tx_missed = true,
};
const cca_answer: Events = .{ .tx_channel_clear = true, .tx_channel_busy = true };

// RAIL's callbacks write these. Foreground code uses them with the mask held.
var seen: Events = .{};
var answered_us: u64 = 0;
var expiries: u32 = 0;
var spent_us: u64 = 0;
var expired_masked = false;
var assertions: u32 = 0;
var assertion_code: u32 = 0;
var ack_calls: ?struct { incoming: ?u8, cancel: Status, toggle: Status, write: Status } = null;

pub fn main() void {
    selftest.reopen_console();
    var results: Results = .{};
    run(&results);
    calls.mask();
    const count = assertions;
    const code = assertion_code;
    calls.unmask();
    results.check("no assertion", count == 0, "{d}, last code {d}", .{ count, code });
    results.repeat("rail_calls_probe");
}

fn run(results: *Results) void {
    chip_calls(results);
    if (!start(results)) return;
    aes_probe.run(calls, results);
    timer(results);
    settings(results);
    receive(results);
    transmit(results);
    assessments(results);
    scheduled_starts(results);
    idle_modes(results);
    restart(results);
}

fn on_events(events: Events) void {
    if (events.has_any(cca_answer)) answered_us = calls.time_us();
    seen = seen.with(events);
}

fn on_assertion(code: u32) void {
    assertions +|= 1;
    assertion_code = code;
}

fn on_timer() void {
    expiries += 1;
    expired_masked = calls.is_masked();
}

/// RAIL allows these calls only from its callbacks.
fn on_ack_timer() void {
    expiries += 1;
    var octets: [128]u8 = undefined;
    ack_calls = .{
        .incoming = calls.incoming(&octets),
        .cancel = calls.cancel_auto_ack(),
        .toggle = calls.toggle_frame_pending(),
        .write = calls.write_enhanced_ack(&.{ 0x02, 0x20, 0x01 }),
    };
}

/// One call with the mask held, as the driver makes it. `spent_us` is its time on
/// the clock of the table.
fn call(comptime name: []const u8, args: anytype) Status {
    calls.mask();
    defer calls.unmask();
    const began = calls.time_us();
    defer spent_us = calls.time_us() - began;
    return @call(.auto, @field(calls, name), args);
}

fn expect(results: *Results, comptime name: []const u8, args: anytype) bool {
    const status = call(name, args);
    const took = spent_us;
    results.check(name, status == .ok, "{any} {t}, {d} us", .{ args, status, took });
    return status == .ok;
}

fn arm(results: *Results, delay_us: u32, expired: *const fn () void) void {
    const status = call("set_timer", .{ delay_us, .delay, expired });
    results.check("set_timer, delay", status == .ok, "{d} us {t}", .{ delay_us, status });
}

fn read_time() u32 {
    calls.mask();
    defer calls.unmask();
    return calls.get_time();
}

fn read_expiries() u32 {
    calls.mask();
    defer calls.unmask();
    return expiries;
}

fn read_state() radio.rail_calls.RadioState {
    calls.mask();
    defer calls.unmask();
    return calls.radio_state();
}

fn show_state(results: *Results, comptime name: []const u8, receives: bool) void {
    const state = read_state();
    results.check(name, state.receive == receives and !state.transmit, "receive {} transmit {} active {}", .{ state.receive, state.transmit, state.active });
}

fn clear_events() void {
    calls.mask();
    defer calls.unmask();
    seen = .{};
}

/// The events since `clear_events`, once one of `awaited` is among them.
fn wait_for(awaited: Events, limit_us: u32) Events {
    const deadline = calls.time_us() + limit_us;
    while (true) {
        calls.mask();
        const events = seen;
        calls.unmask();
        if (events.has_any(awaited) or calls.time_us() >= deadline) return events;
    }
}

fn chip_calls(results: *Results) void {
    results.check("is_masked, foreground", !calls.is_masked(), "false", .{});
    calls.mask();
    const masked = calls.is_masked();
    calls.unmask();
    results.check("is_masked, masked", masked and !calls.is_masked(), "{}", .{masked});
    results.check("outranks_radio, foreground", !calls.outranks_radio(), "false", .{});
    const before = calls.time_us();
    time.sleep_ms(1);
    const passed = calls.time_us() - before;
    results.check("time_us", passed >= 1000 and passed < 2000, "{d} us in 1 ms", .{passed});
}

fn start(results: *Results) bool {
    const handlers: radio.rail_calls.Handlers = .{ .events = on_events, .assertion = on_assertion };
    const status = call("start_library", .{handlers});
    results.check("start_library", status == .ok, "{t}", .{status});
    if (status != .ok) return false;
    const begin = calls.time_us();
    var ready = false;
    while (!ready and calls.time_us() - begin < start_limit_us) {
        calls.mask();
        defer calls.unmask();
        ready = calls.is_initialized();
    }
    results.check("is_initialized", ready, "{} after {d} us", .{ ready, calls.time_us() - begin });
    if (!ready) return false;
    const again = call("start_library", .{handlers});
    results.check("start_library, second time", again == .invalid_state, "{t}", .{again});
    if (!expect(results, "start_protocol", .{}) or !expect(results, "calibrate", .{})) return false;

    var octets: [16]u8 = @splat(0);
    calls.mask();
    const filled = calls.entropy(&octets);
    calls.unmask();
    results.check("entropy", filled and !std.mem.allEqual(u8, &octets, 0), "{x}", .{&octets});
    return true;
}

fn timer(results: *Results) void {
    const before = read_time();
    time.sleep_ms(2);
    const passed = read_time() -% before;
    results.check("get_time", passed >= 2000 and passed < 3000, "{d} us in 2 ms", .{passed});

    arm(results, 1000, on_timer);
    time.sleep_ms(3);
    results.check("set_timer, callback", read_expiries() == 1 and expired_masked, "{d} masked {}", .{ read_expiries(), expired_masked });

    // The mask holds the callback back, also after the inner of two is left.
    calls.mask();
    calls.mask();
    const status = calls.set_timer(calls.get_time() +% 500, .absolute, on_timer);
    calls.unmask();
    time.sleep_ms(2);
    const held = expiries;
    const pending = calls.interrupt_pending();
    calls.unmask();
    const released = read_expiries();
    results.check("set_timer, absolute", status == .ok, "{t}", .{status});
    results.check("mask, nested", held == 1, "{d} callbacks", .{held});
    results.check("interrupt_pending", pending, "{}", .{pending});
    results.check("unmask", released == 2, "{d} callbacks", .{released});

    // Nothing is printed while the timer runs, since a line takes longer.
    calls.mask();
    const again = calls.set_timer(2000, .delay, on_timer);
    calls.cancel_timer();
    calls.cancel_timer();
    calls.unmask();
    time.sleep_ms(4);
    results.check("set_timer, to cancel", again == .ok, "{t}", .{again});
    results.check("cancel_timer", read_expiries() == 2, "{d} callbacks", .{read_expiries()});
}

fn settings(results: *Results) void {
    for (0..3) |index| {
        _ = expect(results, "set_pan_id", .{ pan, @as(u8, @intCast(index)) });
        _ = expect(results, "set_short_address", .{ @as(u16, @intCast(address + index)), @as(u8, @intCast(index)) });
        const extended: [8]u8 = @splat(@intCast(index + 1));
        const status = call("set_extended_address", .{ &extended, @as(u8, @intCast(index)) });
        results.check("set_extended_address", status == .ok, "{t}", .{status});
    }
    for ([_]bool{ true, false }) |on| {
        _ = expect(results, "set_accept_no_destination", .{on});
        _ = expect(results, "set_promiscuous", .{on});
        _ = expect(results, "config_rx_options", .{radio.rail_calls.RxOptions{ .ignore_crc_errors = on, .disable_frame_detection = on }});
        _ = expect(results, "pause_rx_auto_ack", .{on});
    }
    // 0 dBm, as in the measurement images.
    _ = expect(results, "set_tx_power", .{0});
    _ = expect(results, "set_cca_threshold", .{-75});
}

fn receive(results: *Results) void {
    _ = expect(results, "start_rx", .{channel});
    time.sleep_ms(1);
    show_state(results, "radio_state, receiving", true);
    const deadline = calls.time_us() + 10_000;
    var level: ?i8 = null;
    while (level == null and calls.time_us() < deadline) {
        calls.mask();
        defer calls.unmask();
        level = calls.rssi();
    }
    results.check("rssi", level != null and level.? < 20, "{?d} dBm", .{level});

    const before = read_expiries();
    arm(results, 500, on_ack_timer);
    time.sleep_ms(2);
    calls.mask();
    const shown = ack_calls;
    calls.unmask();
    results.check("ACK calls, callback", read_expiries() == before + 1 and shown != null, "{d}", .{read_expiries() - before});
    if (shown) |ack| {
        // Without a frame RAIL does not say what these return.
        selftest.print("incoming: {?d} octets\r\n", .{ack.incoming});
        selftest.print("cancel_auto_ack: {t}\r\n", .{ack.cancel});
        selftest.print("toggle_frame_pending: {t}\r\n", .{ack.toggle});
        selftest.print("write_enhanced_ack: {t}\r\n", .{ack.write});
    }
}

fn write_frame() void {
    calls.tx_fifo[0] = frame.len + 2;
    for (frame, calls.tx_fifo[1..][0..frame.len]) |octet, *slot| slot.* = octet;
}

fn load_frame(results: *Results) void {
    write_frame();
    _ = expect(results, "set_tx_fifo", .{fifo_len});
}

fn read_space() u8 {
    calls.mask();
    defer calls.unmask();
    return calls.tx_fifo_space();
}

fn read_preamble() radio.rail_calls.Preamble {
    calls.mask();
    defer calls.unmask();
    return calls.tx_preamble_start();
}

fn transmit(results: *Results) void {
    load_frame(results);
    const loaded = read_space();
    results.check("tx_fifo_space, loaded", loaded == calls.tx_fifo.len - fifo_len, "{d}", .{loaded});
    for (1..csma_runs + 1) |attempt| {
        clear_events();
        const asked = read_time();
        if (!expect(results, "start_csma_tx", .{ channel, no_ack, csma })) break;
        const events = wait_for(tx_completion, tx_limit_us);
        // Other networks may use the channel.
        if (events.tx_channel_busy and attempt < csma_runs) {
            selftest.print("start_csma_tx: channel busy, once more\r\n", .{});
            load_frame(results);
            continue;
        }
        const elapsed = read_time() -% asked;
        results.check("CSMA frame sent", events.tx_packet_sent and events.tx_channel_clear and events.tx_started, "events 0x{x}", .{events.bits()});
        const preamble = read_preamble();
        results.check("tx_preamble_start", preamble.status == .ok and preamble.time -% asked < elapsed, "{t}, {d} us after the call", .{ preamble.status, preamble.time -% asked });
        const sent = read_space();
        results.check("tx_fifo_space, sent", sent == calls.tx_fifo.len, "{d}", .{sent});
        break;
    }

    // From idle, so that no frame in progress postpones it.
    _ = expect(results, "idle", .{ .abort, true });
    load_frame(results);
    clear_events();
    const at = read_time() +% 2000;
    if (expect(results, "start_scheduled_tx", .{ channel, no_ack, at, .postpone })) {
        const events = wait_for(tx_completion, tx_limit_us);
        results.check("scheduled frame sent", events.tx_packet_sent and events.tx_started, "events 0x{x}", .{events.bits()});
        const preamble = read_preamble();
        const late: i32 = @bitCast(preamble.time -% at);
        results.check("scheduled preamble", preamble.status == .ok and late >= -10 and late <= 10, "{t}, {d} us late", .{ preamble.status, late });
    }

    _ = expect(results, "idle", .{ .abort, true });
    load_frame(results);
    clear_events();
    if (expect(results, "start_scheduled_tx", .{ channel, no_ack, read_time() +% 500_000, .abort })) {
        _ = expect(results, "stop_tx", .{});
        const events = wait_for(tx_completion, tx_limit_us);
        results.check("stopped frame not sent", events.tx_blocked and !events.tx_started, "events 0x{x}", .{events.bits()});
    }
}

/// The time from the call for a single assessment to its answer.
fn assessments(results: *Results) void {
    var least: u64 = std.math.maxInt(u64);
    var most: u64 = 0;
    var clear: u32 = 0;
    var answered: u32 = 0;
    for (0..cca_runs) |_| {
        if (call("idle", .{ .abort, true }) != .ok) break;
        clear_events();
        const asked = calls.time_us();
        if (call("start_csma_tx", .{ channel, radio.rail_calls.TxOptions{ .cca_only = true }, single_cca }) != .ok) break;
        const events = wait_for(cca_answer, tx_limit_us);
        if (!events.has_any(cca_answer)) break;
        calls.mask();
        const took = answered_us - asked;
        calls.unmask();
        least = @min(least, took);
        most = @max(most, took);
        answered += 1;
        if (events.tx_channel_clear) clear += 1;
    }
    results.check("single CCA", answered == cca_runs and most <= cca_limit_us, "{d} of {d} answered, {d} clear, {d} to {d} us", .{ answered, @as(u32, cca_runs), clear, least, most });
    _ = expect(results, "idle", .{ .abort, true });
}

/// Where RAIL's own time puts the preamble, from the start tick.
fn scheduled_starts(results: *Results) void {
    var least: i32 = std.math.maxInt(i32);
    var most: i32 = std.math.minInt(i32);
    var sent: u32 = 0;
    for (0..scheduled_runs) |_| {
        if (call("idle", .{ .abort, true }) != .ok) break;
        write_frame();
        if (call("set_tx_fifo", .{fifo_len}) != .ok) break;
        clear_events();
        const at = read_time() +% 2000;
        if (call("start_scheduled_tx", .{ channel, no_ack, at, .postpone }) != .ok) break;
        if (!wait_for(tx_completion, tx_limit_us).tx_packet_sent) break;
        const preamble = read_preamble();
        if (preamble.status != .ok) break;
        const late: i32 = @bitCast(preamble.time -% at);
        least = @min(least, late);
        most = @max(most, late);
        sent += 1;
    }
    results.check("scheduled preambles", sent == scheduled_runs and least >= -10 and most <= 10, "{d} of {d} sent, {d} to {d} us late", .{ sent, @as(u32, scheduled_runs), least, most });
}

fn idle_modes(results: *Results) void {
    _ = expect(results, "start_rx", .{channel});
    _ = expect(results, "idle", .{ .idle, false });
    // A frame in progress ends first: 4.3 ms, and its ACK.
    time.sleep_ms(10);
    show_state(results, "radio_state, idle", false);
    _ = expect(results, "start_rx", .{channel});
    _ = expect(results, "idle", .{ .abort, true });
    show_state(results, "radio_state, aborted", false);

    // Other networks may use the channel.
    var octets: [127]u8 = undefined;
    calls.mask();
    const packet = calls.take_packet(&octets);
    calls.unmask();
    if (packet) |info| {
        const age = read_time() -% info.sync_end;
        results.check("take_packet", info.channel == channel and age < 60_000_000, "{d} octets, {d} dBm, crc {}, {d} us ago", .{ info.len, info.rssi, info.crc_passed, age });
    } else results.check("take_packet", true, "none", .{});
    _ = expect(results, "reset_rx_fifo", .{});
    calls.mask();
    const rest = calls.take_packet(&octets);
    calls.unmask();
    results.check("take_packet, after the reset", rest == null, "{}", .{rest != null});
}

/// The reset of the MAC after a fault.
fn restart(results: *Results) void {
    _ = expect(results, "start_rx", .{channel});
    _ = expect(results, "idle", .{ .force_shutdown_clear_flags, true });
    show_state(results, "radio_state, shut down", false);
    _ = expect(results, "stop_protocol", .{});
    if (!expect(results, "start_protocol", .{}) or !expect(results, "calibrate", .{})) return;
    _ = expect(results, "start_rx", .{channel});
    time.sleep_ms(1);
    show_state(results, "radio_state, restarted", true);
    _ = expect(results, "idle", .{ .abort, true });
}
