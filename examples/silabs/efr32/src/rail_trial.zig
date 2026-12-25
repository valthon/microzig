const std = @import("std");
const mz = @import("microzig");
const rail = @import("rail");
const hal = mz.hal;
const p = mz.chip.peripherals;
const time = hal.time;
const serial = mz.board.usb_serial;

pub const channel = 25;
pub const second = 1_000_000;
pub const rx_events = rail.SL_RAIL_EVENT_RX_PACKET_RECEIVED | rail.SL_RAIL_EVENT_RX_FIFO_OVERFLOW;
pub const base_events = rx_events | rail.SL_RAIL_EVENTS_TX_COMPLETION | rail.SL_RAIL_EVENT_CAL_NEEDED;

pub fn init_console() void {
    serial.init(hal.clocks.deadline(10_000, 78)) catch @panic("RAIL UART init failed");
    mz.board.antenna_select.output(false);
    mz.board.antenna_power.output(true);
}

pub fn read_assertion_count() u32 {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    return assertion_count;
}

pub const Assertion = struct { code: rail.sl_rail_assert_error_codes_t, line: c_int };
pub const assertion_capacity = 8;
var assertions: [assertion_capacity]Assertion = undefined;
var next_assertion: u3 = 0;
var assertions_printed: u4 = 0;
var assertion_count: u32 = 0;

var tx_fifo: [256 / @sizeOf(rail.sl_rail_fifo_buffer_align_t)]rail.sl_rail_fifo_buffer_align_t = undefined;
var rx_fifo: [1024 / @sizeOf(rail.sl_rail_fifo_buffer_align_t)]rail.sl_rail_fifo_buffer_align_t = undefined;
var packet_queue: [16]rail.sl_rail_packet_queue_entry_t = undefined;
pub var handle: rail.sl_rail_handle_t = rail.SL_RAIL_EFR32_HANDLE;

pub const Mode = enum {
    /// Promiscuous, receiving when `configure` returns.
    receive,
    /// Promiscuous, idle until the caller starts an operation.
    idle,
    /// Filters by address and acknowledges. The caller sets the addresses and
    /// starts the receiver.
    acknowledge,
};

pub fn configure(events_callback: rail.sl_rail_events_callback_t, events: rail.sl_rail_events_t, mode: Mode) bool {
    var version: rail.sl_rail_version_t = undefined;
    if (!status("sl_rail_get_version", call(rail.sl_rail_get_version, .{&version}))) return false;
    print("RAIL {d}.{d}.{d} build {d} ({x})", .{ version.major, version.minor, version.rev, version.build, version.hash });
    var config = std.mem.zeroes(rail.sl_rail_config_t);
    config.events_callback = events_callback;
    config.p_tx_fifo_buffer = &tx_fifo;
    config.tx_fifo_bytes = @sizeOf(@TypeOf(tx_fifo));
    config.p_rx_fifo_buffer = &rx_fifo;
    config.rx_fifo_bytes = @sizeOf(@TypeOf(rx_fifo));
    config.p_rx_packet_queue = &packet_queue;
    config.rx_packet_queue_entries = packet_queue.len;
    if (!status("sl_rail_init", call(rail.sl_rail_init, .{ &handle, &config, null }))) return false;
    if (!wait_until_initialized()) return false;
    if (!status("sl_rail_util_pa_init_tx_power_table", call(rail.sl_rail_util_pa_init_tx_power_table, .{ handle, &rail.sl_rail_util_pa_tx_power_table }))) return false;
    if (!status("sl_rail_set_tx_pa_ramp_time", call(rail.sl_rail_set_tx_pa_ramp_time, .{ handle, 10 }))) return false;
    if (!status("sl_rail_set_tx_pa_voltage", call(rail.sl_rail_set_tx_pa_voltage, .{ handle, 3300 }))) return false;
    if (!status("sl_rail_ieee802154_config_2p4_ghz_radio", call(rail.sl_rail_ieee802154_config_2p4_ghz_radio, .{handle}))) return false;

    // RAIL takes these transitions even with automatic acknowledgments off, and
    // rejects a state that is not RX, TX or idle.
    const transitions: rail.sl_rail_state_transitions_t = .{ .success = rail.SL_RAIL_RF_STATE_RX, .@"error" = rail.SL_RAIL_RF_STATE_RX };
    var ieee = std.mem.zeroes(rail.sl_rail_ieee802154_config_t);
    ieee.ack_config.enable = mode == .acknowledge;
    // IEEE 802.15.4 macAckWaitDuration: 54 symbols of 16 us.
    ieee.ack_config.ack_timeout_us = 864;
    ieee.ack_config.rx_transitions = transitions;
    ieee.ack_config.tx_transitions = transitions;
    ieee.timings.idle_to_rx = 100;
    ieee.timings.tx_to_rx = 182;
    ieee.timings.idle_to_tx = 100;
    ieee.timings.rx_to_tx = 192;
    ieee.frames_mask = rail.SL_RAIL_IEEE802154_ACCEPT_STANDARD_FRAMES;
    ieee.promiscuous_mode = mode != .acknowledge;
    if (!status("sl_rail_ieee802154_init", call(rail.sl_rail_ieee802154_init, .{ handle, &ieee }))) return false;
    if (!status("sl_rail_set_tx_power_dbm", call(rail.sl_rail_set_tx_power_dbm, .{ handle, 0 }))) return false;
    if (!status("sl_rail_config_cal", call(rail.sl_rail_config_cal, .{ handle, rail.SL_RAIL_CAL_ALL }))) return false;
    // Apply or measure 2.4 GHz image rejection before entering RX.
    var image_rejection: u32 = undefined;
    if (!status("sl_rail_ieee802154_calibrate_ir_2p4_ghz", call(rail.sl_rail_ieee802154_calibrate_ir_2p4_ghz, .{ handle, &image_rejection }))) return false;
    if (!status("sl_rail_calibrate", call(rail.sl_rail_calibrate, .{ handle, null, rail.SL_RAIL_CAL_ALL_PENDING }))) return false;
    if (!status("sl_rail_config_events", call(rail.sl_rail_config_events, .{ handle, events, events }))) return false;
    return mode != .receive or status("sl_rail_start_rx", call(rail.sl_rail_start_rx, .{ handle, channel, null }));
}

fn wait_until_initialized() bool {
    const deadline = time.get_time_since_boot() + 100_000;
    while (!has_assertion()) {
        const ready = blk: {
            const cs = hal.radio.mask_interrupts();
            defer cs.leave();
            break :blk rail.sl_rail_is_initialized(handle);
        };
        if (ready) {
            print("sl_rail_is_initialized = true", .{});
            return true;
        }
        if (time.get_time_since_boot() >= deadline) break;
        time.sleep_ms(1);
    }
    print("sl_rail_is_initialized = false", .{});
    return false;
}

export fn sl_railcb_assert_failed(_: rail.sl_rail_handle_t, code: rail.sl_rail_assert_error_codes_t, line: c_int) void {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    // Preserve the first eight diagnostics even if the foreground drains
    // the ring before later assertions arrive.
    if (assertion_count < assertions.len) {
        assertions[next_assertion] = .{ .code = code, .line = line };
        next_assertion +%= 1;
    }
    assertion_count +|= 1;
}

pub fn take_assertion() ?Assertion {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    if (assertions_printed == @min(assertion_count, assertions.len)) return null;
    const result = assertions[@as(u3, @truncate(assertions_printed))];
    assertions_printed += 1;
    return result;
}

pub fn call(comptime function: anytype, args: anytype) rail.sl_rail_status_t {
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    return @call(.auto, function, args);
}

pub fn status(comptime name: []const u8, code: rail.sl_rail_status_t) bool {
    print(name ++ " = {d}", .{code});
    return code == rail.SL_RAIL_STATUS_NO_ERROR and !has_assertion();
}

pub fn has_assertion() bool {
    const cs = mz.interrupt.enter_critical_section();
    defer cs.leave();
    return assertion_count != 0;
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const line = std.mem.print(&buffer, fmt ++ "\r\n", args) catch @panic("RAIL serial line too long");
    serial.write(line, serial.deadline_for(line.len)) catch @panic("RAIL serial write failed");
}

/// Turns a hang into a reset. RM WDOG chapter, and the access order of the SDK's
/// sl_hal_wdog.c. The HAL has selected the clock.
pub const Watchdog = struct {
    const wdog = p.WDOG0;
    const Period = @TypeOf(wdog.CFG.read().PERSEL);

    /// `.SEL12` is 32769 periods of the 32.768 kHz clock, or 1 s, and `.SEL14` 4 s.
    /// A debugger stops the count.
    pub fn start(period: Period) bool {
        hal.write_alias_bits(&p.CMU.CLKEN0, .set, &.{"WDOG0"});
        wdog.EN.write(hal.register_value(&wdog.EN, .{ .EN = 0 }));
        const limit = hal.clocks.deadline(5000, 78);
        if (!hal.clocks.wait_bits(&wdog.EN, &.{"DISABLING"}, false, limit)) return false;
        wdog.CFG.write(hal.register_value(&wdog.CFG, .{ .PERSEL = period }));
        wdog.EN.write(hal.register_value(&wdog.EN, .{ .EN = 1 }));
        return true;
    }

    pub fn feed() void {
        // A clear during the synchronization of the previous one faults.
        if (@backingInt(wdog.SYNCBUSY.read().CMD) == 0)
            wdog.CMD.write(hal.register_value(&wdog.CMD, .{ .CLEAR = 1 }));
    }

    pub fn caused_reset() bool {
        return hal.power.reset_cause & hal.field_mask(&p.EMU.RSTCAUSE, &.{"WDOG0"}) != 0;
    }
};

pub const PreambleStart = struct { status: rail.sl_rail_status_t, time: u32 };

/// The start of the last preamble that RAIL sent, an ACK's excepted. Called masked
/// or from the callback.
pub fn read_preamble_start() PreambleStart {
    var details = std.mem.zeroes(rail.sl_rail_tx_packet_details_t);
    details.time_sent.total_packet_bytes = rail.SL_RAIL_TX_STARTED_BYTES;
    const code = rail.sl_rail_get_tx_time_preamble_start(handle, &details);
    return .{ .status = code, .time = details.time_sent.packet_time };
}

/// The MAC octets of a packet in the receive FIFO, without the PHR.
pub fn copy_prefix(info: *const rail.sl_rail_rx_packet_info_t, out: []u8) usize {
    var phr_and_mac: [1 + 64]u8 = undefined;
    const len = @min(info.packet_bytes, 1 + out.len, phr_and_mac.len);
    if (len == 0) return 0;
    const first = @min(info.first_portion_bytes, len);
    @memcpy(phr_and_mac[0..first], info.p_first_portion_data[0..first]);
    if (len > first) @memcpy(phr_and_mac[first..len], info.p_last_portion_data[0 .. len - first]);
    @memcpy(out[0 .. len - 1], phr_and_mac[1..len]);
    return len - 1;
}
