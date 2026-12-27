//! The real side of `rail_calls.zig`: one RAIL call or one documented sequence
//! for each entry. See docs/design/efr32-ieee802154.md.
//!
//! Foreground code calls RAIL with the mask held, and RAIL's callbacks run at
//! the masked priority, so nothing here needs a lock of its own.
const std = @import("std");
const mz = @import("microzig");
const rail = @import("rail");
const platform = @import("platform.zig");
const rail_calls = @import("rail_calls.zig");
const rules = @import("ieee802154_rules.zig");
const hal = @import("../../hal.zig");
const time = hal.time;

const Events = rail_calls.Events;
const Status = rail_calls.Status;

/// The table on this chip. It takes over `sl_railcb_assert_failed`, which an
/// image that does not use the table has to define itself. With `with_aes` the
/// image claims RADIOAES.
pub fn calls(comptime with_aes: bool) rail_calls.Calls {
    comptime {
        if (hal.options.bluetooth != null) @compileError("Bluetooth and IEEE 802.15.4 cannot share RAIL");
        platform.require_crystal_time();
        export_assertion();
    }
    return .{
        .mask = mask,
        .unmask = unmask,
        .is_masked = is_masked,
        .outranks_radio = platform.outranks_radio,
        .interrupt_pending = platform.interrupt_pending,
        .time_us = time.get_time_since_boot,
        .aes = if (with_aes) .{ .random = random, .seed = seed, .block = aes_block } else null,
        .start_library = start_library,
        .is_initialized = is_initialized,
        .start_protocol = start_protocol,
        .stop_protocol = stop_protocol,
        .calibrate = calibrate,
        .entropy = entropy,
        .get_time = get_time,
        .set_timer = set_timer,
        .cancel_timer = cancel_timer,
        .set_pan_id = set_pan_id,
        .set_short_address = set_short_address,
        .set_extended_address = set_extended_address,
        .set_accept_no_destination = set_accept_no_destination,
        .set_promiscuous = set_promiscuous,
        .config_rx_options = config_rx_options,
        .set_tx_power = set_tx_power,
        .set_cca_threshold = set_cca_threshold,
        .radio_state = radio_state,
        .idle = idle,
        .start_rx = start_rx,
        .rssi = rssi,
        .incoming = incoming,
        .take_packet = take_packet,
        .reset_rx_fifo = reset_rx_fifo,
        .cancel_auto_ack = cancel_auto_ack,
        .toggle_frame_pending = toggle_frame_pending,
        .write_enhanced_ack = write_enhanced_ack,
        .pause_rx_auto_ack = pause_rx_auto_ack,
        .tx_fifo = &tx_fifo,
        .set_tx_fifo = set_tx_fifo,
        .tx_fifo_space = tx_fifo_space,
        .start_csma_tx = start_csma_tx,
        .start_scheduled_tx = start_scheduled_tx,
        .stop_tx = stop_tx,
        .tx_preamble_start = tx_preamble_start,
    };
}

const phr_len = 1;
const fcs_len = 2;
const fifo_align = @alignOf(rail.sl_rail_fifo_buffer_align_t);

// RAIL keeps this memory for ever: it has no call that gives it back.
var tx_fifo: [rail_calls.tx_fifo_len]u8 align(fifo_align) = undefined;
var rx_fifo: [1024]u8 align(fifo_align) = undefined;
/// RAIL's own holds 64 octets, and an enhanced ACK can be longer.
var ack_fifo: [phr_len + rail_calls.max_psdu_len]u8 align(fifo_align) = undefined;
var packet_queue: [16]rail.sl_rail_packet_queue_entry_t = undefined;

var handle: rail.sl_rail_handle_t = rail.SL_RAIL_EFR32_HANDLE;
var handlers: ?rail_calls.Handlers = null;
var amplifier_ready = false;
var timer_expired: *const fn () void = undefined;
/// `sl_rail_csma_config_t` carries a threshold of its own.
var cca_threshold: i8 = -75;

var mask_depth: u32 = 0;
var outer_section: platform.AtomicSection = undefined;

/// Every event of `Events`, under its name there.
const event_bits = .{
    .rx_ack_timeout = rail.SL_RAIL_EVENT_RX_ACK_TIMEOUT,
    .rx_packet_received = rail.SL_RAIL_EVENT_RX_PACKET_RECEIVED,
    .rx_sync_detect = rail.SL_RAIL_EVENT_RX_SYNC_0_DETECT,
    .rx_frame_error = rail.SL_RAIL_EVENT_RX_FRAME_ERROR,
    .rx_fifo_overflow = rail.SL_RAIL_EVENT_RX_FIFO_OVERFLOW,
    .rx_address_filtered = rail.SL_RAIL_EVENT_RX_ADDRESS_FILTERED,
    .rx_packet_aborted = rail.SL_RAIL_EVENT_RX_PACKET_ABORTED,
    .rx_filter_passed = rail.SL_RAIL_EVENT_RX_FILTER_PASSED,
    .data_request_command = rail.SL_RAIL_EVENT_IEEE802154_DATA_REQUEST_COMMAND,
    .tx_packet_sent = rail.SL_RAIL_EVENT_TX_PACKET_SENT,
    .txack_packet_sent = rail.SL_RAIL_EVENT_TXACK_PACKET_SENT,
    .tx_aborted = rail.SL_RAIL_EVENT_TX_ABORTED,
    .txack_aborted = rail.SL_RAIL_EVENT_TXACK_ABORTED,
    .tx_blocked = rail.SL_RAIL_EVENT_TX_BLOCKED,
    .txack_blocked = rail.SL_RAIL_EVENT_TXACK_BLOCKED,
    .tx_underflow = rail.SL_RAIL_EVENT_TX_UNDERFLOW,
    .txack_underflow = rail.SL_RAIL_EVENT_TXACK_UNDERFLOW,
    .tx_channel_clear = rail.SL_RAIL_EVENT_TX_CHANNEL_CLEAR,
    .tx_channel_busy = rail.SL_RAIL_EVENT_TX_CHANNEL_BUSY,
    .tx_started = rail.SL_RAIL_EVENT_TX_STARTED,
    .tx_scheduled_tx_missed = rail.SL_RAIL_EVENT_TX_SCHEDULED_TX_MISSED,
    .cal_needed = rail.SL_RAIL_EVENT_CAL_NEEDED,
};

const enabled_events: rail.sl_rail_events_t = blk: {
    var all: rail.sl_rail_events_t = 0;
    for (@typeInfo(Events).@"struct".field_names) |name| {
        if (name[0] == '_') continue;
        const bit = @field(event_bits, name);
        if (bit != @as(u64, 1) << @bitOffsetOf(Events, name))
            @compileError("Events." ++ name ++ " is not at RAIL's position");
        all |= bit;
    }
    break :blk all;
};

comptime {
    // RAIL treats only such a size as a circular buffer.
    if (!std.math.isPowerOfTwo(tx_fifo.len) or tx_fifo.len < rail.SL_RAIL_MINIMUM_FIFO_BYTES)
        @compileError("tx_fifo_len is not a RAIL FIFO size");
    if (!std.math.isPowerOfTwo(rx_fifo.len) or rx_fifo.len > rail.SL_RAIL_MAXIMUM_FIFO_BYTES)
        @compileError("The receive FIFO is not a RAIL FIFO size");
    if (ack_fifo.len <= rail.SL_RAIL_DEFAULT_AUTO_ACK_FIFO_BYTES)
        @compileError("RAIL refuses an ACK FIFO that is not larger than its own");
    if (tx_fifo.len < phr_len + rail_calls.max_psdu_len - fcs_len)
        @compileError("The longest frame does not fit into the transmit FIFO");
}

fn to_status(code: rail.sl_rail_status_t) Status {
    return switch (code) {
        rail.SL_RAIL_STATUS_NO_ERROR => .ok,
        rail.SL_RAIL_STATUS_INVALID_PARAMETER => .invalid_parameter,
        rail.SL_RAIL_STATUS_INVALID_STATE => .invalid_state,
        else => .other,
    };
}

/// The first status that is not `ok`, for a sequence that ends there.
const Refusal = error{ InvalidParameter, InvalidState, Other };

fn require(code: rail.sl_rail_status_t) Refusal!void {
    return switch (to_status(code)) {
        .ok => {},
        .invalid_parameter => error.InvalidParameter,
        .invalid_state => error.InvalidState,
        .other => error.Other,
    };
}

fn sequence_status(result: Refusal!void) Status {
    result catch |err| return switch (err) {
        error.InvalidParameter => .invalid_parameter,
        error.InvalidState => .invalid_state,
        error.Other => .other,
    };
    return .ok;
}

fn on_events(_: rail.sl_rail_handle_t, events: rail.sl_rail_events_t) callconv(.c) void {
    handlers.?.events(@bitCast(events));
}

fn on_timer(_: rail.sl_rail_handle_t) callconv(.c) void {
    timer_expired();
}

pub fn export_assertion() void {
    @export(&on_assertion, .{ .name = "sl_railcb_assert_failed" });
}

fn on_assertion(_: rail.sl_rail_handle_t, code: rail.sl_rail_assert_error_codes_t, _: c_int) callconv(.c) void {
    if (hal.options.bluetooth != null) return hal.ble.assertion(code);
    const installed = handlers orelse @panic("RAIL assertion before its start");
    installed.assertion(code);
}

fn mask() void {
    const section = platform.mask_interrupts();
    if (mask_depth == 0) outer_section = section;
    mask_depth += 1;
}

fn unmask() void {
    mask_depth -= 1;
    if (mask_depth == 0) outer_section.leave();
}

fn is_masked() bool {
    return asm volatile ("mrs %[out], ipsr"
        : [out] "=r" (-> u32),
    ) != 0 or asm volatile ("mrs %[out], primask"
        : [out] "=r" (-> u32),
    ) != 0 or asm volatile ("mrs %[out], faultmask"
        : [out] "=r" (-> u32),
    ) != 0 or asm volatile ("mrs %[out], basepri"
        : [out] "=r" (-> u32),
    ) != 0;
}

/// Link-layer startup has no application RAIL handle. The SDK's PA helper
/// uses SL_RAIL_EFR32_HANDLE for the same board power table.
pub fn prepare_bluetooth() void {
    setup_antenna();
    rail.sl_rail_util_pa_init();
}

inline fn setup_antenna() void {
    if (mz.config.has_board and @hasDecl(mz.board, "radio_claim")) {
        mz.board.antenna_select.output(false);
        mz.board.antenna_power.output(true);
    }
}

/// RAIL finishes its start on its own, so the caller waits for `is_initialized`
/// with the mask open, and `start_protocol` sets up what needs a started radio.
fn start_library(new_handlers: rail_calls.Handlers) Status {
    if (handlers != null) return .invalid_state;
    handlers = new_handlers;
    setup_antenna();
    var config = std.mem.zeroes(rail.sl_rail_config_t);
    config.events_callback = on_events;
    config.p_tx_fifo_buffer = @ptrCast(&tx_fifo);
    config.tx_fifo_bytes = tx_fifo.len;
    config.p_rx_fifo_buffer = @ptrCast(&rx_fifo);
    config.rx_fifo_bytes = rx_fifo.len;
    config.p_rx_packet_queue = &packet_queue;
    config.rx_packet_queue_entries = packet_queue.len;
    return to_status(rail.sl_rail_init(&handle, &config, null));
}

fn is_initialized() bool {
    return rail.sl_rail_is_initialized(handle);
}

/// Needs an idle radio: it ends with the image rejection calibration.
fn start_protocol() Status {
    return sequence_status(configure());
}

fn configure() Refusal!void {
    if (!amplifier_ready) {
        try require(rail.sl_rail_util_pa_init_tx_power_table(handle, &rail.sl_rail_util_pa_tx_power_table));
        try require(rail.sl_rail_set_tx_pa_ramp_time(handle, 10));
        try require(rail.sl_rail_set_tx_pa_voltage(handle, 3300));
        amplifier_ready = true;
    }
    try require(rail.sl_rail_ieee802154_config_2p4_ghz_radio(handle));
    // Before the protocol starts, which readies its immediate ACK in this FIFO.
    try require(rail.sl_rail_set_auto_ack_fifo(handle, @ptrCast(&ack_fifo), ack_fifo.len, 0));

    const transitions: rail.sl_rail_state_transitions_t = .{ .success = rail.SL_RAIL_RF_STATE_RX, .@"error" = rail.SL_RAIL_RF_STATE_RX };
    var config = std.mem.zeroes(rail.sl_rail_ieee802154_config_t);
    config.ack_config.enable = true;
    // macAckWaitDuration, 54 symbols, less the 12 of the ACK after its sync word,
    // where RAIL's timeout ends.
    config.ack_config.ack_timeout_us = 672;
    config.ack_config.rx_transitions = transitions;
    config.ack_config.tx_transitions = transitions;
    config.timings.idle_to_rx = 100;
    config.timings.idle_to_tx = 100;
    config.timings.rx_to_tx = 192;
    // The receiver has to be on when the peer's ACK starts after 192 us.
    config.timings.tx_to_rx = 182;
    config.frames_mask = rail.SL_RAIL_IEEE802154_ACCEPT_STANDARD_FRAMES;
    try require(rail.sl_rail_ieee802154_init(handle, &config));

    const e_options = rail.SL_RAIL_IEEE802154_E_OPTION_GB868 | rail.SL_RAIL_IEEE802154_E_OPTION_ENH_ACK;
    try require(rail.sl_rail_ieee802154_config_e_options(handle, e_options, e_options));
    // One event for each frame that asks for an ACK, after the last octet that
    // the ACK depends on.
    try require(rail.sl_rail_ieee802154_enable_early_frame_pending(handle, false));
    try require(rail.sl_rail_ieee802154_enable_data_frame_pending(handle, true));
    try require(rail.sl_rail_config_rx_options(handle, rail.SL_RAIL_RX_OPTION_STORE_CRC, rail.SL_RAIL_RX_OPTION_STORE_CRC));
    try require(rail.sl_rail_config_events(handle, rail.SL_RAIL_EVENTS_ALL, enabled_events));

    try require(rail.sl_rail_config_cal(handle, rail.SL_RAIL_CAL_ALL));
    var image_rejection: u32 = undefined;
    try require(rail.sl_rail_ieee802154_calibrate_ir_2p4_ghz(handle, &image_rejection));
}

fn stop_protocol() Status {
    return to_status(rail.sl_rail_ieee802154_deinit(handle));
}

fn calibrate() Status {
    return to_status(rail.sl_rail_calibrate(handle, null, rail.SL_RAIL_CAL_ALL_PENDING));
}

/// The Secure Engine, if the image claims it and has initialized it.
fn random(out: *[4]u8) bool {
    if (comptime !hal.ownership.claimed(hal.options.claims, .SEMAILBOX)) return false;
    hal.se.random(out) catch return false;
    return true;
}

fn seed(bits: u32) void {
    // Refused only while a late block still runs, and then the engine has a seed.
    hal.radioaes.init(bits) catch {};
}

fn aes_block(key: *const [16]u8, output: *[16]u8, input: *const [16]u8) error{Timeout}!void {
    hal.radioaes.encrypt_block(key, input, output) catch return error.Timeout;
}

/// RAIL has none before the first `start_protocol`.
fn entropy(out: []u8) bool {
    return rail.sl_rail_get_radio_entropy(handle, out.ptr, @intCast(out.len)) == out.len;
}

fn get_time() u32 {
    return rail.sl_rail_get_time(handle);
}

/// RAIL moves a running timer only if the callback is the same, so all share one.
fn set_timer(at: u32, mode: rail_calls.TimeMode, expired: *const fn () void) Status {
    timer_expired = expired;
    return to_status(rail.sl_rail_set_timer(handle, at, switch (mode) {
        .absolute => rail.SL_RAIL_TIME_ABSOLUTE,
        .delay => rail.SL_RAIL_TIME_DELAY,
    }, on_timer));
}

fn cancel_timer() void {
    // Fails only if the timer is not running.
    _ = rail.sl_rail_cancel_timer(handle);
}

fn set_pan_id(pan: u16, index: u8) Status {
    return to_status(rail.sl_rail_ieee802154_set_pan_id(handle, pan, index));
}

fn set_short_address(address: u16, index: u8) Status {
    return to_status(rail.sl_rail_ieee802154_set_short_address(handle, address, index));
}

/// In the order of the octets on the air.
fn set_extended_address(address: *const [8]u8, index: u8) Status {
    return to_status(rail.sl_rail_ieee802154_set_long_address(handle, address, index));
}

fn set_accept_no_destination(accept: bool) Status {
    // The first covers frame versions 0 and 1, the second version 2.
    const coordinator = to_status(rail.sl_rail_ieee802154_set_pan_coordinator(handle, accept));
    if (coordinator != .ok) return coordinator;
    const option = rail.SL_RAIL_IEEE802154_E_OPTION_IMPLICIT_BROADCAST;
    return to_status(rail.sl_rail_ieee802154_config_e_options(handle, option, if (accept) option else 0));
}

fn set_promiscuous(on: bool) Status {
    return to_status(rail.sl_rail_ieee802154_set_promiscuous_mode(handle, on));
}

fn config_rx_options(options: rail_calls.RxOptions) Status {
    const ignore_crc = rail.SL_RAIL_RX_OPTION_IGNORE_CRC_ERRORS;
    const no_detection = rail.SL_RAIL_RX_OPTION_DISABLE_FRAME_DETECTION;
    var wanted: rail.sl_rail_rx_options_t = 0;
    if (options.ignore_crc_errors) wanted |= ignore_crc;
    if (options.disable_frame_detection) wanted |= no_detection;
    return to_status(rail.sl_rail_config_rx_options(handle, ignore_crc | no_detection, wanted));
}

fn set_tx_power(power: i16) Status {
    return to_status(rail.sl_rail_set_tx_power_dbm(handle, power));
}

fn set_cca_threshold(dbm: i8) Status {
    cca_threshold = dbm;
    return to_status(rail.sl_rail_set_cca_threshold(handle, dbm));
}

fn radio_state() rail_calls.RadioState {
    const state = rail.sl_rail_get_radio_state_detail(handle);
    return .{
        .receive = state & rail.SL_RAIL_RF_STATE_DETAIL_RX_STATE != 0,
        .transmit = state & rail.SL_RAIL_RF_STATE_DETAIL_TX_STATE != 0,
        .active = state & rail.SL_RAIL_RF_STATE_DETAIL_ACTIVE != 0,
    };
}

fn idle(mode: rail_calls.IdleMode, wait: bool) Status {
    const code = rail.sl_rail_idle(handle, switch (mode) {
        .idle => rail.SL_RAIL_IDLE,
        .abort => rail.SL_RAIL_IDLE_ABORT,
        .force_shutdown_clear_flags => rail.SL_RAIL_IDLE_FORCE_SHUTDOWN_CLEAR_FLAGS,
    }, wait);
    // The radio is still on its way to idle, which a caller that does not wait allows.
    if (!wait and code == rail.SL_RAIL_STATUS_SUSPENDED) return .ok;
    return to_status(code);
}

fn start_rx(channel: u8) Status {
    return to_status(rail.sl_rail_start_rx(handle, channel, null));
}

fn rssi() ?i8 {
    const quarter_dbm = rail.sl_rail_get_rssi(handle, rail.SL_RAIL_GET_RSSI_NO_WAIT);
    if (quarter_dbm == rail.SL_RAIL_RSSI_INVALID) return null;
    return @intCast(std.math.clamp(@divFloor(quarter_dbm, 4), std.math.minInt(i8), std.math.maxInt(i8)));
}

/// Only from RAIL's callbacks. Null if no frame is arriving.
fn incoming(out: *[phr_len + rail_calls.max_psdu_len]u8) ?u8 {
    var info: rail.sl_rail_rx_packet_info_t = undefined;
    if (rail.sl_rail_get_rx_incoming_packet_info(handle, &info) != rail.SL_RAIL_STATUS_NO_ERROR) return null;
    if (info.packet_status == rail.SL_RAIL_RX_PACKET_NONE) return null;
    const count = @min(info.packet_bytes, out.len);
    if (count == 0) return 0;
    copy_octets(&info, out[0..count]);
    // Near the end RAIL can count octets that the radio appends to the frame.
    return @intCast(@min(count, phr_len + (out[0] & 0x7f)));
}

fn take_packet(out: *[rail_calls.max_psdu_len]u8) ?rail_calls.Packet {
    for (0..packet_queue.len) |_| {
        var info: rail.sl_rail_rx_packet_info_t = undefined;
        const packet = rail.sl_rail_get_rx_packet_info(handle, rail.SL_RAIL_RX_PACKET_HANDLE_OLDEST_COMPLETE, &info);
        if (packet == rail.SL_RAIL_RX_PACKET_HANDLE_INVALID) return null;
        const result = read_packet(packet, &info, out);
        // RAIL would return a packet that it still holds again and again.
        if (rail.sl_rail_release_rx_packet(handle, packet) != rail.SL_RAIL_STATUS_NO_ERROR) return null;
        if (result) |found| return found;
    }
    return null;
}

/// Null for what is not a whole frame with a time stamp. RAIL reports such a
/// packet with an event of its own.
fn read_packet(packet: rail.sl_rail_rx_packet_handle_t, info: *rail.sl_rail_rx_packet_info_t, out: *[rail_calls.max_psdu_len]u8) ?rail_calls.Packet {
    switch (info.packet_status) {
        rail.SL_RAIL_RX_PACKET_READY_SUCCESS, rail.SL_RAIL_RX_PACKET_READY_CRC_ERROR => {},
        else => return null,
    }
    const octets = info.packet_bytes;
    if (octets < phr_len + fcs_len or octets > phr_len + out.len) return null;
    var details = std.mem.zeroes(rail.sl_rail_rx_packet_details_t);
    if (rail.sl_rail_get_rx_packet_details(handle, packet, &details) != rail.SL_RAIL_STATUS_NO_ERROR) return null;
    // PHR and FCS count, and with SL_RAIL_RX_OPTION_STORE_CRC both are in the packet.
    details.time_received.total_packet_bytes = octets;
    if (rail.sl_rail_get_rx_time_sync_word_end(handle, &details) != rail.SL_RAIL_STATUS_NO_ERROR) return null;

    info.p_first_portion_data += phr_len;
    info.first_portion_bytes -= phr_len;
    const len: u8 = @intCast(octets - phr_len);
    copy_octets(info, out[0..len]);
    return .{
        .len = len,
        .crc_passed = details.crc_passed,
        .is_ack = details.is_ack,
        .channel = @intCast(details.channel),
        .rssi = details.rssi_dbm,
        .lqi = details.lqi,
        .sync_end = details.time_received.packet_time,
    };
}

/// The packet can wrap around the end of the receive FIFO.
fn copy_octets(info: *const rail.sl_rail_rx_packet_info_t, out: []u8) void {
    const first = @min(info.first_portion_bytes, out.len);
    rules.copy(out, info.p_first_portion_data[0..first]);
    if (first < out.len) rules.copy(out[first..], info.p_last_portion_data[0 .. out.len - first]);
}

fn reset_rx_fifo() Status {
    return to_status(rail.sl_rail_reset_fifo(handle, false, true));
}

fn cancel_auto_ack() Status {
    return to_status(rail.sl_rail_cancel_auto_ack(handle));
}

fn toggle_frame_pending() Status {
    return to_status(rail.sl_rail_ieee802154_toggle_frame_pending(handle));
}

fn write_enhanced_ack(bytes: []const u8) Status {
    var ack: [phr_len + rail_calls.max_psdu_len - fcs_len]u8 = undefined;
    if (bytes.len > ack.len - phr_len) return .invalid_parameter;
    ack[0] = @intCast(bytes.len + fcs_len);
    rules.copy(ack[phr_len..], bytes);
    return to_status(rail.sl_rail_ieee802154_write_enh_ack(handle, &ack, @intCast(phr_len + bytes.len)));
}

fn pause_rx_auto_ack(pause: bool) Status {
    return to_status(rail.sl_rail_pause_rx_auto_ack(handle, pause));
}

fn set_tx_fifo(len: u8) Status {
    // RAIL would cut it off without an error.
    if (len > tx_fifo.len) return .invalid_parameter;
    return to_status(rail.sl_rail_set_tx_fifo(handle, @ptrCast(&tx_fifo), tx_fifo.len, len, 0));
}

fn tx_fifo_space() u8 {
    return @intCast(rail.sl_rail_get_tx_fifo_space_available(handle));
}

fn tx_options(options: rail_calls.TxOptions) rail.sl_rail_tx_options_t {
    var wanted: rail.sl_rail_tx_options_t = rail.SL_RAIL_TX_OPTIONS_DEFAULT;
    if (options.wait_for_ack) wanted |= rail.SL_RAIL_TX_OPTION_WAIT_FOR_ACK;
    if (options.cca_only) wanted |= rail.SL_RAIL_TX_OPTION_CCA_ONLY;
    return wanted;
}

fn start_csma_tx(channel: u8, options: rail_calls.TxOptions, csma: rail_calls.Csma) Status {
    // RAIL takes zero tries as an order to send without a CCA.
    if (csma.tries == 0) return .invalid_parameter;
    const config: rail.sl_rail_csma_config_t = .{
        .csma_min_bo_exp = csma.min_exponent,
        .csma_max_bo_exp = csma.max_exponent,
        .csma_tries = csma.tries,
        .cca_threshold_dbm = cca_threshold,
        .cca_backoff_us = csma.backoff_us(),
        .cca_duration_us = 128,
        .csma_timeout_us = 0,
    };
    return to_status(rail.sl_rail_start_cca_csma_tx(handle, channel, tx_options(options), &config, null));
}

fn start_scheduled_tx(channel: u8, options: rail_calls.TxOptions, start: u32, during_rx: rail_calls.DuringRx) Status {
    const config: rail.sl_rail_scheduled_tx_config_t = .{
        .when = start,
        .mode = rail.SL_RAIL_TIME_ABSOLUTE,
        .tx_during_rx = switch (during_rx) {
            .postpone => rail.SL_RAIL_SCHEDULED_TX_DURING_RX_POSTPONE_TX,
            .abort => rail.SL_RAIL_SCHEDULED_TX_DURING_RX_ABORT_TX,
        },
    };
    return to_status(rail.sl_rail_start_scheduled_tx(handle, channel, tx_options(options), &config, null));
}

fn stop_tx() Status {
    return to_status(rail.sl_rail_stop_tx(handle, rail.SL_RAIL_STOP_MODES_ALL));
}

/// After a frame that never started, RAIL returns the time of the one before.
fn tx_preamble_start() rail_calls.Preamble {
    var details = std.mem.zeroes(rail.sl_rail_tx_packet_details_t);
    details.time_sent.total_packet_bytes = rail.SL_RAIL_TX_STARTED_BYTES;
    const code = rail.sl_rail_get_tx_time_preamble_start(handle, &details);
    return .{ .status = to_status(code), .time = details.time_sent.packet_time };
}
