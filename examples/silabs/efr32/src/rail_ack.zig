//! Measures how long the MG24 has to build and secure an enhanced ACK, and
//! whether a loaded frame can still be secured once CSMA has found the channel
//! clear. The nRF52840 peer (`ieee802154_rail_peer.zig`) supplies every probe
//! and checks what arrives. `docs/design/efr32-radio.md` describes the trial.
const std = @import("std");
const mz = @import("microzig");
const rail = @import("rail");
const trial = @import("rail_trial.zig");
const plan = @import("rail_ack_plan.zig");
const radio_aes = @import("rail_ack_aes.zig");
const codec = mz.drivers.ieee802154;
const hal = mz.hal;
const print = trial.print;
const Watchdog = trial.Watchdog;
const copy_prefix = trial.copy_prefix;

pub const microzig_options: mz.Options = .{ .hal = .{ .radio = .{} } };
comptime {
    mz.export_startup();
}

const events = trial.base_events | rail.SL_RAIL_EVENTS_RX_COMPLETION | rail.SL_RAIL_EVENT_RX_FILTER_PASSED |
    rail.SL_RAIL_EVENT_IEEE802154_DATA_REQUEST_COMMAND | rail.SL_RAIL_EVENTS_TXACK_COMPLETION |
    rail.SL_RAIL_EVENT_TX_CHANNEL_CLEAR | rail.SL_RAIL_EVENT_TX_STARTED;

/// The latest write starts under 5 ms after the header, and an ACK is under 1 ms.
const ack_close_us = 10_000;
/// The longest CSMA run (37 ms of backoff), the latest rewrite and a full frame.
/// The peer waits longer than this before its next command.
const launch_close_us = 50_000;
/// The peer pauses for less than this between two sweeps.
const silence_us = 2_500_000;
/// The peer repeats a trial sooner than this, and starts the next sweep later.
const settle_us = 300_000;
/// More than any gap between a header's event and its last octet.
const header_wait_us = 400;

const Software = struct {
    const Aes = std.crypto.core.aes.Aes128;
    const key = blk: {
        @setEvalBranchQuota(20_000);
        break :blk Aes.initEnc(plan.test_key);
    };

    pub fn encrypt(_: Software, out: *[16]u8, input: *const [16]u8) !void {
        key.encrypt(out, input);
    }
};

/// Times are in microseconds from the entry into the data request event.
const AckSample = struct {
    id: u8,
    trial: plan.Ack,
    entered: u64,
    rail_entered: u32,
    /// The filter event, negative when it came first.
    filter_us: ?i32 = null,
    /// Time spent on the last octets of the header.
    wait_us: u32 = 0,
    /// MAC octets available at the last look.
    bytes: usize = 0,
    counter: ?u32 = null,
    write_us: ?u32 = null,
    status: rail.sl_rail_status_t = rail.SL_RAIL_STATUS_NO_ERROR,
    reply_bytes: u16 = 0,
    sweep: ?u16 = null,
    end_us: ?i32 = null,
    air_us: ?i32 = null,
    events: rail.sl_rail_events_t = 0,
    failure: ?[]const u8 = null,
};

/// Times are in microseconds from the entry into the channel clear event.
const LaunchSample = struct {
    command: plan.Command,
    launch: plan.Launch,
    started: u64,
    clear: bool = false,
    rail_clear: u32 = 0,
    counter: u32 = 0,
    rewrite_us: ?u32 = null,
    rewrite_end_us: ?u32 = null,
    /// FIFO octets, PHR included, that RAIL reports as gone right after the rewrite.
    taken: ?u32 = null,
    air_us: ?i32 = null,
    events: rail.sl_rail_events_t = 0,
    failure: ?[]const u8 = null,
};

const Activity = struct { filter_passed: u32 = 0, received: u32 = 0, filtered: u32 = 0, errors: u32 = 0, overflow: u32 = 0 };

// The callback owns these. Foreground code takes them with the radio lines masked.
var ack: ?AckSample = null;
var launch: ?LaunchSample = null;
var command: ?plan.Command = null;
var activity: Activity = .{};
var calibration_pending = false;
var filter_time: ?u32 = null;
/// The low octet goes out first and is zero in the placeholder. No sealed frame
/// has a zero there, which would hide a rewrite that missed only that octet.
var next_counter: u32 = 1;
var launch_frame: [plan.max_frame_len]u8 = undefined;
var tx_fifo: [256 / @sizeOf(rail.sl_rail_fifo_buffer_align_t)]rail.sl_rail_fifo_buffer_align_t = undefined;

pub fn main() void {
    trial.init_console();
    if (Watchdog.caused_reset())
        print("rail_ack: FAIL (watchdog reset: the previous run hung)", .{});
    if (!Watchdog.start(.SEL14)) halt("watchdog configuration");
    radio_aes.init(plan.test_key);
    // The trials without RADIOAES still give their numbers. The others fail.
    aes_selftest() catch |err| print("rail_ack: RADIOAES self-check error={s}", .{@errorName(err)});
    Watchdog.feed();
    if (!configure()) halt("configuration");
    print("rail_ack: ready, trials={d}, waiting for the nRF52840 peer", .{plan.trials});

    var report: Report = .{ .last_heard = hal.time.get_time_since_boot() };
    while (true) {
        Watchdog.feed();
        if (trial.has_assertion()) halt("RAIL assertion");
        if (take_command()) |request| {
            if (start_launch(request)) |failure| report.reject(request, failure);
        }
        if (take_ack()) |sample| report.add_ack(&sample);
        if (take_launch()) |sample| report.add_launch(&sample);
        if (!calibrate()) halt("calibration");
        report.check_silence();
    }
}

fn halt(reason: []const u8) noreturn {
    while (true) {
        Watchdog.feed();
        while (trial.take_assertion()) |entry| print("RAIL assert {d}, line {d}", .{ entry.code, entry.line });
        print("rail_ack: FAIL ({s})", .{reason});
        hal.time.sleep_ms(1000);
    }
}

fn aes_selftest() !void {
    const block: [16]u8 = @splat(0x5a);
    var expected: [16]u8 = undefined;
    var actual: [16]u8 = undefined;
    try Software.encrypt(.{}, &expected, &block);
    try radio_aes.Cipher.encrypt(.{}, &actual, &block);
    if (!std.mem.eql(u8, &expected, &actual)) return error.RadioAesMismatch;
}

fn configure() bool {
    if (!trial.configure(on_events, events, .acknowledge)) return false;
    const handle = trial.handle;
    const call = trial.call;
    // sl_rail_ieee802154.h: ENH_ACK alone still filters out version-2 frames.
    // GB868 admits them, on this band too.
    const options = rail.SL_RAIL_IEEE802154_E_OPTION_GB868 | rail.SL_RAIL_IEEE802154_E_OPTION_ENH_ACK;
    return trial.status("sl_rail_ieee802154_set_pan_id", call(rail.sl_rail_ieee802154_set_pan_id, .{ handle, plan.pan, 0 })) and
        trial.status("sl_rail_ieee802154_set_short_address", call(rail.sl_rail_ieee802154_set_short_address, .{ handle, plan.dut, 0 })) and
        trial.status("sl_rail_ieee802154_config_e_options", call(rail.sl_rail_ieee802154_config_e_options, .{ handle, options, options })) and
        trial.status("sl_rail_ieee802154_enable_early_frame_pending", call(rail.sl_rail_ieee802154_enable_early_frame_pending, .{ handle, true })) and
        trial.status("sl_rail_ieee802154_enable_data_frame_pending", call(rail.sl_rail_ieee802154_enable_data_frame_pending, .{ handle, true })) and
        trial.status("sl_rail_start_rx", call(rail.sl_rail_start_rx, .{ handle, plan.channel, null }));
}

fn take_command() ?plan.Command {
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    defer command = null;
    return command;
}

fn take_ack() ?AckSample {
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    const sample = ack orelse return null;
    if (hal.time.get_time_since_boot() - sample.entered < ack_close_us) return null;
    ack = null;
    return sample;
}

fn take_launch() ?LaunchSample {
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    var sample = launch orelse return null;
    if (sample.events == 0) {
        const unsent = sample.failure != null;
        if (!unsent and hal.time.get_time_since_boot() - sample.started < launch_close_us) return null;
        if (!unsent) sample.failure = "no TX completion";
        // INVALID_STATE means that nothing was left to stop.
        const code = rail.sl_rail_stop_tx(trial.handle, rail.SL_RAIL_STOP_MODES_ALL);
        if (code != rail.SL_RAIL_STATUS_NO_ERROR and code != rail.SL_RAIL_STATUS_INVALID_STATE) sample.failure = "sl_rail_stop_tx";
        if (rail.sl_rail_start_rx(trial.handle, plan.channel, null) != rail.SL_RAIL_STATUS_NO_ERROR) sample.failure = "sl_rail_start_rx";
    }
    launch = null;
    return sample;
}

fn read_activity() Activity {
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    return activity;
}

fn calibrate() bool {
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    if (!calibration_pending or launch != null or ack != null) return true;
    calibration_pending = false;
    return rail.sl_rail_calibrate(trial.handle, null, rail.SL_RAIL_CAL_ALL_PENDING) == rail.SL_RAIL_STATUS_NO_ERROR;
}

fn on_events(handle: rail.sl_rail_handle_t, flags: rail.sl_rail_events_t) callconv(.c) void {
    const entered = hal.time.get_time_since_boot();
    if (flags & rail.SL_RAIL_EVENT_RX_FILTER_PASSED != 0) {
        activity.filter_passed +%= 1;
        filter_time = rail.sl_rail_get_time(handle);
    }
    if (flags & rail.SL_RAIL_EVENT_IEEE802154_DATA_REQUEST_COMMAND != 0) answer(handle, entered);
    if (flags & rail.SL_RAIL_EVENTS_RX_COMPLETION != 0) on_reception(handle, flags, entered);
    if (ack) |*sample| on_ack_end(handle, sample, flags & rail.SL_RAIL_EVENTS_TXACK_COMPLETION);
    if (flags & rail.SL_RAIL_EVENT_CAL_NEEDED != 0) calibration_pending = true;
    if (launch) |*sample| {
        if (flags & rail.SL_RAIL_EVENT_TX_CHANNEL_CLEAR != 0 and !sample.clear) on_clear(handle, sample, entered);
        if (flags & rail.SL_RAIL_EVENT_TX_STARTED != 0) {
            const start = trial.read_preamble_start();
            if (start.status == rail.SL_RAIL_STATUS_NO_ERROR) sample.air_us = @bitCast(start.time -% sample.rail_clear);
        }
        sample.events |= flags & rail.SL_RAIL_EVENTS_TX_COMPLETION;
    }
}

/// The data request event: all that a driver must do before the ACK is due.
fn answer(handle: rail.sl_rail_handle_t, entered: u64) void {
    const rail_entered = rail.sl_rail_get_time(handle);
    // Zeros stand in for the MIC, which the parser needs and has not arrived.
    var prefix: [15 + plan.mic_len]u8 = @splat(0);
    var count: usize = 0;
    var id: ?u8 = null;
    while (true) {
        var info: rail.sl_rail_rx_packet_info_t = undefined;
        if (rail.sl_rail_get_rx_incoming_packet_info(handle, &info) != rail.SL_RAIL_STATUS_NO_ERROR) break;
        count = copy_prefix(&info, prefix[0..15]);
        id = plan.request_id(prefix[0..count]);
        if (id) |probe| {
            if (count >= plan.trial(probe).?.ack.group.header_len()) break;
        } else if (count >= plan.Group.short_plain.header_len()) return;
        if (hal.time.get_time_since_boot() - entered >= header_wait_us) break;
    }
    var sample: AckSample = .{
        .id = id orelse return,
        .trial = plan.trial(id.?).?.ack,
        .entered = entered,
        .rail_entered = rail_entered,
        .bytes = count,
        .wait_us = elapsed(entered),
    };
    if (filter_time) |at| sample.filter_us = @bitCast(at -% rail_entered);
    write_ack(handle, &sample, &prefix) catch |err| {
        sample.failure = @errorName(err);
    };
    ack = sample;
}

fn write_ack(handle: rail.sl_rail_handle_t, sample: *AckSample, prefix: *const [15 + plan.mic_len]u8) !void {
    const group = sample.trial.group;
    if (sample.bytes < group.header_len()) return error.IncompleteHeader;
    const secured = group.secured();
    if (secured) sample.counter = take_counter();

    const header = try codec.frame.parse(prefix[0 .. group.header_len() + @as(usize, if (secured) plan.mic_len else 0)]);
    var reply: [1 + codec.frame.max_ack_frame_len]u8 = undefined;
    const built = try codec.ack.build(reply[1..], &header, &.{ .counter = sample.counter });
    if (secured) {
        const mac = reply[1..][0..built.len];
        switch (group) {
            .short_radioaes, .long_radioaes => try seal(radio_aes.Cipher{}, sample.counter.?, mac, built.header_len, &.{}),
            else => try seal(Software{}, sample.counter.?, mac, built.header_len, &.{}),
        }
    }
    reply[0] = @intCast(built.len + plan.fcs_len);
    sample.reply_bytes = @intCast(1 + built.len);
    wait_until(sample.entered, sample.trial.delay_us);
    sample.write_us = elapsed(sample.entered);
    sample.status = rail.sl_rail_ieee802154_write_enh_ack(handle, &reply, sample.reply_bytes);
}

fn seal(cipher: anytype, counter: u32, mac: []u8, header_len: usize, plaintext: []const u8) !void {
    const nonce: codec.ccm.Nonce = .{ .extended = plan.dut_extended, .counter = counter, .level = plan.security_level };
    const body = mac[header_len..];
    try codec.ccm.seal(cipher, nonce, mac[0..header_len], plaintext, body[0..plaintext.len], body[plaintext.len..]);
}

fn take_counter() u32 {
    // The trial would have to run for months to reach the end.
    defer next_counter +|= if (next_counter & 0xff == 0xff) 2 else 1;
    return next_counter;
}

fn on_reception(handle: rail.sl_rail_handle_t, flags: rail.sl_rail_events_t, entered: u64) void {
    defer filter_time = null;
    if (flags & rail.SL_RAIL_EVENT_RX_ADDRESS_FILTERED != 0) activity.filtered +%= 1;
    if (flags & rail.SL_RAIL_EVENT_RX_FIFO_OVERFLOW != 0) activity.overflow +%= 1;
    if (flags & (rail.SL_RAIL_EVENT_RX_PACKET_ABORTED | rail.SL_RAIL_EVENT_RX_FRAME_ERROR) != 0) activity.errors +%= 1;
    if (flags & rail.SL_RAIL_EVENT_RX_PACKET_RECEIVED == 0) {
        if (ack) |*sample| if (sample.sweep == null and sample.failure == null) {
            sample.failure = "probe lost after its header";
        };
        return;
    }
    activity.received +%= 1;
    var info: rail.sl_rail_rx_packet_info_t = undefined;
    const packet = rail.sl_rail_get_rx_packet_info(handle, rail.SL_RAIL_RX_PACKET_HANDLE_NEWEST, &info);
    if (packet == rail.SL_RAIL_RX_PACKET_HANDLE_INVALID) {
        activity.errors +%= 1;
        return;
    }
    var prefix: [plan.command_len + 1]u8 = undefined;
    const bytes = prefix[0..copy_prefix(&info, &prefix)];
    if (plan.decode_command(bytes)) |request| {
        command = request;
        return;
    }
    const id = plan.request_id(bytes) orelse return;
    const probe = plan.trial(id).?.ack;
    if (ack == null) ack = .{
        .id = id,
        .trial = probe,
        .entered = entered,
        .rail_entered = rail.sl_rail_get_time(handle),
        .failure = "no data request event",
    };
    const sample = &ack.?;
    if (sample.id != id) {
        sample.failure = "overlapping probes";
        return;
    }
    sample.sweep = plan.request_sweep(bytes, probe.group);
    var details = std.mem.zeroes(rail.sl_rail_rx_packet_details_t);
    if (rail.sl_rail_get_rx_packet_details(handle, packet, &details) != rail.SL_RAIL_STATUS_NO_ERROR) return;
    details.time_received.total_packet_bytes = info.packet_bytes + plan.fcs_len;
    if (rail.sl_rail_get_rx_time_frame_end(handle, &details) != rail.SL_RAIL_STATUS_NO_ERROR) return;
    sample.end_us = @bitCast(details.time_received.packet_time -% sample.rail_entered);
}

fn on_ack_end(handle: rail.sl_rail_handle_t, sample: *AckSample, completion: rail.sl_rail_events_t) void {
    sample.events |= completion;
    if (completion & rail.SL_RAIL_EVENT_TXACK_PACKET_SENT == 0) return;
    var details = std.mem.zeroes(rail.sl_rail_tx_packet_details_t);
    details.is_ack = true;
    if (rail.sl_rail_get_tx_packet_details(handle, &details) != rail.SL_RAIL_STATUS_NO_ERROR) return;
    details.time_sent.total_packet_bytes = sample.reply_bytes + plan.fcs_len;
    if (rail.sl_rail_get_tx_time_preamble_start(handle, &details) != rail.SL_RAIL_STATUS_NO_ERROR) return;
    sample.air_us = @bitCast(details.time_sent.packet_time -% sample.rail_entered);
}

/// Loads the placeholder and starts CSMA. Returns why it could not.
fn start_launch(request: plan.Command) ?[]const u8 {
    const cs = hal.radio.mask_interrupts();
    defer cs.leave();
    if (launch != null) return "previous launch still active";
    const selected = plan.trial(request.id).?.launch;
    const loaded = plan.placeholder(request.id, selected.frame);
    launch_frame = loaded;
    var sample: LaunchSample = .{
        .command = request,
        .launch = selected,
        .started = hal.time.get_time_since_boot(),
    };
    const mode = selected.mode;
    if (mode == .preloaded or mode == .live_ready) seal_launch(&sample) catch |err| return @errorName(err);

    // The FIFO is application memory. A fixed start offset tells the live
    // rewrite where each octet is, and leaves RAIL's read position alone.
    const memory = std.mem.asBytes(&tx_fifo);
    memory[0] = phr(selected.frame);
    memory[1..][0..loaded.len].* = if (mode == .preloaded) launch_frame else loaded;
    if (rail.sl_rail_set_tx_fifo(trial.handle, &tx_fifo, @sizeOf(@TypeOf(tx_fifo)), @intCast(1 + selected.frame.len()), 0) != rail.SL_RAIL_STATUS_NO_ERROR)
        return "sl_rail_set_tx_fifo";
    const csma: rail.sl_rail_csma_config_t = .{
        .csma_min_bo_exp = 3,
        .csma_max_bo_exp = 5,
        .csma_tries = 5,
        .cca_threshold_dbm = -75,
        .cca_backoff_us = 320,
        .cca_duration_us = 128,
        .csma_timeout_us = 0,
    };
    launch = sample;
    const options = if (mode == .cca_only) rail.SL_RAIL_TX_OPTION_CCA_ONLY else rail.SL_RAIL_TX_OPTIONS_DEFAULT;
    if (rail.sl_rail_start_cca_csma_tx(trial.handle, plan.channel, options, &csma, null) == rail.SL_RAIL_STATUS_NO_ERROR) return null;
    launch = null;
    return "sl_rail_start_cca_csma_tx";
}

fn phr(frame: plan.Frame) u8 {
    return @intCast(frame.len() + plan.fcs_len);
}

fn seal_launch(sample: *LaunchSample) !void {
    const frame = sample.launch.frame;
    const mac = launch_frame[0..frame.len()];
    sample.counter = take_counter();
    std.mem.writeInt(u32, mac[plan.counter_offset..][0..4], sample.counter, .little);
    switch (sample.launch.mode) {
        .cca_only, .live_radioaes => try seal(radio_aes.Cipher{}, sample.counter, mac, plan.launch_header_len, frame.plaintext()),
        .preloaded, .live_software, .live_ready => try seal(Software{}, sample.counter, mac, plan.launch_header_len, frame.plaintext()),
    }
}

fn on_clear(handle: rail.sl_rail_handle_t, sample: *LaunchSample, entered: u64) void {
    sample.clear = true;
    sample.rail_clear = rail.sl_rail_get_time(handle);
    const mode = sample.launch.mode;
    if (mode == .preloaded) return;
    if (mode != .live_ready) seal_launch(sample) catch |err| {
        sample.failure = @errorName(err);
        return;
    };
    const mac = launch_frame[0..sample.launch.frame.len()];
    wait_until(entered, sample.launch.delay_us);
    sample.rewrite_us = elapsed(entered);
    if (mode == .cca_only) {
        if (rail.sl_rail_write_tx_fifo(handle, &[_]u8{phr(sample.launch.frame)}, 1, true) != 1 or
            rail.sl_rail_write_tx_fifo(handle, mac.ptr, @intCast(mac.len), false) != mac.len)
        {
            sample.failure = "sl_rail_write_tx_fifo";
            return;
        }
        sample.rewrite_end_us = elapsed(entered);
        if (rail.sl_rail_start_tx(handle, plan.channel, rail.SL_RAIL_TX_OPTIONS_DEFAULT, null) != rail.SL_RAIL_STATUS_NO_ERROR)
            sample.failure = "sl_rail_start_tx";
        return;
    }
    // The radio reads this memory while it transmits.
    const memory: [*]volatile u8 = @ptrCast(&tx_fifo);
    for (mac[plan.counter_offset..], 1 + plan.counter_offset..) |byte, i| memory[i] = byte;
    asm volatile ("dmb" ::: .{ .memory = true });
    const free: u32 = rail.sl_rail_get_tx_fifo_space_available(handle);
    sample.taken = free -% (@sizeOf(@TypeOf(tx_fifo)) - 1 - mac.len);
    sample.rewrite_end_us = elapsed(entered);
}

fn elapsed(since: u64) u32 {
    return @truncate(hal.time.get_time_since_boot() - since);
}

/// Holds the callback on purpose: this is the delay under test, at most 6 ms.
fn wait_until(entered: u64, delay_us: u32) void {
    while (elapsed(entered) < delay_us) asm volatile ("nop");
}

/// Foreground bookkeeping: one line per trial, then the sweep's summary.
const Report = struct {
    last_heard: u64,
    silences: u32 = 0,
    sweep: ?u16 = null,
    /// The first sweep after a silence can lack its beginning.
    partial: bool = true,
    results: plan.Sweep = .{},
    edges: [plan.groups.len]plan.Edge = @splat(.{}),
    /// Write time of the step without a delay: header wait, build and CCM.
    ready_us: [plan.groups.len]?u32 = @splat(null),
    end_us: [plan.groups.len]?i32 = @splat(null),
    /// The trials that seal on RADIOAES in the channel clear event.
    sealed: [plan.frames.len]Sealed = @splat(.{}),

    const Sealed = struct { rewrite_us: ?u32 = null, rewrite_end_us: ?u32 = null, air_us: ?i32 = null };

    fn begin(self: *Report, sweep: u16, id: u8) void {
        self.last_heard = hal.time.get_time_since_boot();
        if (self.sweep == sweep) return;
        if (self.sweep != null) self.finish();
        self.* = .{ .last_heard = self.last_heard, .silences = self.silences, .sweep = sweep, .partial = self.partial and id != 0 };
        if (self.partial) print("rail_ack: joined sweep={d} at id={d}, the verdict follows the next one", .{ sweep, id });
    }

    fn add_ack(self: *Report, sample: *const AckSample) void {
        const sweep = sample.sweep orelse {
            print("ack id={d} error={s}", .{ sample.id, sample.failure orelse "probe never completed" });
            return;
        };
        self.begin(sweep, sample.id);
        const group = sample.trial.group;
        const sent = sample.status == rail.SL_RAIL_STATUS_NO_ERROR and sample.events & rail.SL_RAIL_EVENT_TXACK_PACKET_SENT != 0;
        print("ack sweep={d} id={d} group={t} delay={d} write={?d} status={d} txack={s} end={?d} air={?d} filter={?d} wait={d} counter={?d}", .{
            sweep,                sample.id,     group,         sample.trial.delay_us, sample.write_us, sample.status,
            txack(sample.events), sample.end_us, sample.air_us, sample.filter_us,      sample.wait_us,  sample.counter,
        });
        if (sample.failure) |failure| {
            print("ack sweep={d} id={d} error={s} bytes={d}", .{ sweep, sample.id, failure, sample.bytes });
            return self.results.record(.dut, sample.id, .unusable);
        }
        const i = @backingInt(group);
        const outcome: plan.Outcome = if (sent) .good else .bad;
        self.edges[i].observe(sample.write_us.?, outcome);
        if (sample.trial.step == 0) self.ready_us[i] = sample.write_us;
        if (sample.end_us) |end| self.end_us[i] = end;
        self.results.record(.dut, sample.id, outcome);
    }

    fn add_launch(self: *Report, sample: *const LaunchSample) void {
        const request = sample.command;
        self.begin(request.sweep, request.id);
        const sent = sample.events & rail.SL_RAIL_EVENT_TX_PACKET_SENT != 0;
        print("launch sweep={d} id={d} frame={t} mode={t} delay={d} clear={} rewrite={?d} rewrite_end={?d} taken={?d} air={?d} tx={s} counter={d}", .{
            request.sweep,     request.id,            sample.launch.frame, sample.launch.mode, sample.launch.delay_us, sample.clear,
            sample.rewrite_us, sample.rewrite_end_us, sample.taken,        sample.air_us,      tx(sample.events),      sample.counter,
        });
        if (sample.failure) |failure| print("launch sweep={d} id={d} error={s}", .{ request.sweep, request.id, failure });
        const good = sent and sample.clear and sample.failure == null;
        if (good and sample.launch.mode == .live_radioaes) self.sealed[@backingInt(sample.launch.frame)] = .{
            .rewrite_us = sample.rewrite_us,
            .rewrite_end_us = sample.rewrite_end_us,
            .air_us = sample.air_us,
        };
        self.results.record(.dut, request.id, if (good) .good else .unusable);
    }

    fn reject(self: *Report, request: plan.Command, failure: []const u8) void {
        self.begin(request.sweep, request.id);
        print("launch sweep={d} id={d} error={s}", .{ request.sweep, request.id, failure });
        self.results.record(.dut, request.id, .unusable);
    }

    fn finish(self: *Report) void {
        const sweep = self.sweep orelse return;
        self.sweep = null;
        defer self.partial = false;
        for (plan.groups, 0..) |group, i| {
            const edge = self.edges[i];
            const spare: ?u32 = if (edge.last_good != null and self.ready_us[i] != null) edge.last_good.? -| self.ready_us[i].? else null;
            print("summary sweep={d} group={t} ready_us={?d} last_sent_us={?d} first_late_us={?d} spare_us={?d} frame_end_us={?d}", .{
                sweep, group, self.ready_us[i], edge.last_good, edge.first_bad, spare, self.end_us[i],
            });
        }
        for (plan.frames, self.sealed) |frame, sealed|
            print("summary sweep={d} frame={t} sealed_rewrite_us={?d} sealed_rewrite_end_us={?d} air_us={?d}", .{
                sweep, frame, sealed.rewrite_us, sealed.rewrite_end_us, sealed.air_us,
            });
        if (self.partial) return;
        switch (self.results.verdict(.dut)) {
            .pass => print("rail_ack: PASS", .{}),
            .invalid => print("rail_ack: FAIL (measurement invalid: control id={d})", .{self.results.broken_control(.dut).?}),
            .incomplete, .silent => print("rail_ack: FAIL (incomplete: {d} of {d} trials)", .{ self.results.count(), plan.trials }),
        }
    }

    fn check_silence(self: *Report) void {
        const now = hal.time.get_time_since_boot();
        if (now - self.last_heard >= settle_us and self.results.outcomes[plan.trials - 1] != null) self.finish();
        if (now - self.last_heard < silence_us) return;
        self.finish();
        self.last_heard = now;
        self.silences +%= 1;
        self.partial = true;
        const seen = read_activity();
        print("rail_ack: FAIL (peer not heard, retrying) silences={d} filter_passed={d} received={d} filtered={d} errors={d} overflow={d}", .{
            self.silences, seen.filter_passed, seen.received, seen.filtered, seen.errors, seen.overflow,
        });
    }
};

fn txack(flags: rail.sl_rail_events_t) []const u8 {
    if (flags & rail.SL_RAIL_EVENT_TXACK_PACKET_SENT != 0) return "sent";
    if (flags & rail.SL_RAIL_EVENT_TXACK_UNDERFLOW != 0) return "underflow";
    if (flags & rail.SL_RAIL_EVENT_TXACK_ABORTED != 0) return "aborted";
    return if (flags & rail.SL_RAIL_EVENT_TXACK_BLOCKED != 0) "blocked" else "none";
}

fn tx(flags: rail.sl_rail_events_t) []const u8 {
    if (flags & rail.SL_RAIL_EVENT_TX_PACKET_SENT != 0) return "sent";
    if (flags & rail.SL_RAIL_EVENT_TX_UNDERFLOW != 0) return "underflow";
    if (flags & rail.SL_RAIL_EVENT_TX_ABORTED != 0) return "aborted";
    if (flags & rail.SL_RAIL_EVENT_TX_BLOCKED != 0) return "blocked";
    return if (flags & rail.SL_RAIL_EVENT_TX_CHANNEL_BUSY != 0) "channel_busy" else "none";
}
