//! A simulated RAIL for host tests of the IEEE 802.15.4 driver, on a simulated
//! microsecond clock. Behaviour and times are those that
//! docs/design/efr32-ieee802154.md calls measured. RAIL's callbacks carry no
//! user pointer, so there is one simulation, and `reset` starts it again.
//!
//! Every call takes time. Time that passes in foreground code without the mask
//! delivers interrupts. A broken rule is recorded, and `check` reports it.
const std = @import("std");
const rail = @import("rail_calls.zig");
const drivers = @import("radio_drivers");
const mac = drivers.ieee802154;

const Events = rail.Events;
const Status = rail.Status;
const never = std.math.maxInt(u64);

const octet_us = 32;
const shr_us = 160;
/// Between a frame and its ACK.
const ack_start_us = 190;
const ack_write_us = 130;
const preamble_after_clear_us = 121;
/// A fixed backoff can be so many times as long as it was asked for.
const most_backoffs = 8;
/// The receiver stops for the CCA this long before the result.
const cca_deaf_us = 200;
const warm_up_us = 100;
/// Without frame detection, a receiver that starts so long after an ACK sends an
/// empty frame, which ends so long after the ACK.
const stray_start_us = [2]u64{ 160, 215 };
const stray_end_us = 470;
const stop_effect_us = 30;
const schedule_lead_us = 150;
const event_latency_us = 10;
/// From the end of a frame until RAIL has checked it.
const event_delay_us = 19;
const aes_limit_us = 30;
const aes_block_us = 8;
/// Start of a CSMA or of a scheduled transmit.
const start_transmit_us = 54;
/// A start on another channel, when it ends the frame or the ACK in progress.
const retune_us = 240;
const ack_timeout_us = 672;
/// No callback and no masked section of a working driver lasts so long.
const longest_hold_us = 20_000;

/// `hal.time` after `reset`.
pub const start_us = 5_000;
/// Offset between the two clocks at reset, so that nothing can mix them up.
pub const clock_offset = 1_000_000;
const forward_range = 0xc000_0000;

/// The first octets that the radio gives as entropy.
pub const radio_entropy = [4]u8{ 0x5b, 0x90, 0xc5, 0xfa };

pub const calls: rail.Calls = .{
    .mask = mask,
    .unmask = unmask,
    .is_masked = is_masked,
    .outranks_radio = outranks_radio,
    .interrupt_pending = interrupt_pending,
    .time_us = time_us,
    .aes = .{ .random = random, .seed = seed, .block = aes_block },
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

/// A frame of the peer. Times are on `hal.time`, as everywhere in the controls.
pub const PeerFrame = struct {
    /// MAC frame without FCS.
    bytes: []const u8,
    channel: u8,
    /// End of the SFD.
    sfd_end: u64,
    fcs_ok: bool = true,
    fcs: [2]u8 = @splat(0),
    rssi: i8 = -40,
    lqi: u8 = 200,

    pub fn end(self: *const PeerFrame) u64 {
        return self.sfd_end + octet_us * (3 + self.bytes.len);
    }
};

/// What this radio put on the air.
pub const Transmission = struct {
    kind: enum { frame, ack },
    channel: u8,
    /// Start of the preamble.
    start: u64,
    /// Null while it lasts.
    end: ?u64 = null,
    /// Stopped before its last octet.
    cut: bool = false,
    /// When the driver read the clock next.
    cut_known_at: ?u64 = null,
    power: i16 = 0,
    buffer: [rail.max_psdu_len]u8 = @splat(0),
    len: u8 = 0,

    /// MAC frame without FCS, as far as it got.
    pub fn bytes(self: *const Transmission) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn whole(self: *const Transmission) bool {
        return self.end != null and !self.cut;
    }
};

/// A frame of the peer that the radio began to receive, and what RAIL made of it.
pub const Heard = struct {
    frame: PeerFrame,
    /// RAIL has aborted a `refused` one by itself, and an `aborted` one because
    /// of a call.
    outcome: enum { arriving, filtered, refused, aborted, bad_fcs, packet } = .arriving,
    /// The radio is done with it and with its ACK.
    over_at: ?u64 = null,
    /// Start of the ACK, of which `last` tells the rest.
    ack_start: ?u64 = null,
    /// What became of the ACK that RAIL owed it.
    ack_end: enum { none, sent, aborted, underflow } = .none,
    /// The sets of events that told of its sync word, that RAIL refused it, of
    /// its end and of the end of its ACK. RAIL has one bit for all frames
    /// of a set.
    synced_in: ?u32 = null,
    filtered_in: ?u32 = null,
    ended_in: ?u32 = null,
    acked_in: ?u32 = null,
    /// When the driver learned that it asks for an ACK.
    asked_at: ?u64 = null,
    /// A call that aborts what arrives came before the set that told of its end,
    /// and after the one before.
    cut_since: bool = false,
    /// It was on the air between a pause of ACKs, or the end of one, and the
    /// driver's reading of the clock for that.
    pause_unclear: bool = false,
};

/// Another interrupt of a higher priority, which keeps RAIL's and the
/// foreground off the CPU.
pub const Hold = struct {
    from: u64,
    until: u64,
    /// Another one of `again_us` follows each of the next `again` timer callbacks.
    again: u8 = 0,
    again_us: u32 = 0,
};

/// Another interrupt of a higher priority, between two calls of a callback or
/// of a masked section.
pub const Preemption = struct {
    /// In front of the cancel of an ACK, of an abort or of a start, behind a
    /// reading of the radio's state, or both in front of the moment at which
    /// RAIL's clock or the frame in progress is read and behind it.
    at: enum { cancel, abort, start, state, clock, incoming },
    us: u32,
    times: u8 = 1,
};

pub const Controls = struct {
    /// Observe an armed timer while the caller still holds the radio mask.
    timer_armed: ?*const fn () void = null,
    hold: ?Hold = null,
    preemption: ?Preemption = null,
    /// Events that are never raised.
    drop: Events = .{},
    /// Events that are raised `late_us` late: with later events, or after them.
    /// Those of a transmit do not outlive the start of the next one, whose own
    /// they would seem to be.
    late: Events = .{},
    late_us: u32 = 0,
    /// From the start of an assessment without a backoff to its answer. The
    /// default is the longest time that the driver has to live with.
    cca_us: u32 = 330,
    /// The driver is called from an interrupt that is above RAIL's.
    outranking: bool = false,
    /// With both pending, the timer interrupt runs before RAIL's events.
    timer_first: bool = false,
    /// A cancel of an ACK works until the ACK starts, as RAIL's header says. If
    /// not, it works until the end of the frame, which is all that was measured.
    cancel_in_turnaround: bool = true,
    /// What the peer answers to a frame of ours that asks for an ACK.
    answer: ?*const fn (sent: *const Transmission) ?PeerFrame = null,
    /// Raise a RAIL assertion at this time.
    assert_at: ?u64 = null,
    /// RAIL's clock and timer stand still. Its state machine goes on.
    clock_stopped: bool = false,
    /// After this many good AES blocks one fails.
    failing_block: ?u32 = null,
    /// RAIL refuses the next call of this one.
    refuse: ?Refusable = null,
    /// So many of them succeed first.
    refuse_after: u8 = 0,
    /// What the image has beside the radio's entropy.
    random: ?[4]u8 = null,
    /// RAIL gives less entropy than asked for, and writes only that.
    no_entropy: bool = false,
    /// RAIL has no valid RSSI.
    no_rssi: bool = false,
};

pub const Refusable = enum {
    start_library,
    start_protocol,
    stop_protocol,
    start_rx,
    start_csma_tx,
    start_scheduled_tx,
    tx_preamble_start,
    set_timer,
    idle,
    set_pan_id,
    set_short_address,
    set_extended_address,
    set_accept_no_destination,
    set_promiscuous,
    config_rx_options,
    set_tx_power,
    set_cca_threshold,
    pause_rx_auto_ack,
};

pub var controls: Controls = .{};

const Raised = struct {
    events: Events,
    at: u64,
    /// Of the frame that it is about.
    record: ?usize,
};

const Arrival = struct {
    frame: PeerFrame,
    step: enum { address, verdict, request, end, ack_start, ack_end } = .address,
    next: u64,
    /// RAIL's filter decided so.
    passed: bool = false,
    asks_ack: bool = false,
    request_at: u64 = never,
    ack_cancelled: bool = false,
    pending: bool = false,
    enhanced: ?u8 = null,
    /// In `world.heard`, which can be full.
    record: ?usize,
    ack: [rail.max_psdu_len]u8 = undefined,

    fn arriving(self: *const Arrival) bool {
        return @backingInt(self.step) <= @backingInt(@as(@TypeOf(self.step), .end));
    }

    fn octets(self: *const Arrival) usize {
        return 1 + self.frame.bytes.len + 2;
    }
};

const Transmit = struct {
    phase: enum { cca, armed, ramp, air, ack_wait },
    next: u64,
    channel: u8,
    options: rail.TxOptions,
    tries: u8 = 1,
    during_rx: rail.DuringRx = .postpone,
    from_idle: bool,
    /// `idle` was called while the frame was on the air.
    idled: bool = false,
    start: u64 = 0,
    /// Octets that the radio has taken from the FIFO.
    fetched: u8 = 0,
    stop_at: u64 = never,
    /// Another frame has ended in the wait. RAIL does not know the ACK as one
    /// after that, and waits on.
    missed_ack: bool = false,

    fn on_air(self: *const Transmit) bool {
        return self.phase == .ramp or self.phase == .air;
    }
};

/// RAIL compares a destination with the PAN ID and the addresses of one slot.
const Slot = struct {
    pan: u16 = 0xffff,
    short: u16 = 0xfffe,
    extended: [8]u8 = @splat(0),

    fn has(self: *const Slot, id: ?u16, destination: drivers.base.IEEE802154_Radio.Address) bool {
        if (id) |pan| if (pan != self.pan and pan != 0xffff) return false;
        return switch (destination) {
            .short => |short| short == 0xffff or short == self.short,
            .extended => |extended| std.mem.eql(u8, &extended, &self.extended),
        };
    }
};
const Queued = struct { info: rail.Packet, bytes: [rail.max_psdu_len]u8 };

const World = struct {
    now: u64 = start_us,
    clock: u64 = start_us + clock_offset,
    /// `hal.time` has stood still for so long.
    halted_us: u64 = 0,
    violation: ?[]const u8 = null,
    aes_seed: ?u32 = null,

    mask_depth: u32 = 0,
    in_callback: bool = false,
    held_since: u64 = 0,
    longest_hold: u64 = 0,
    asserted: bool = false,
    again_until: u64 = 0,
    again: u8 = 0,

    handlers: ?rail.Handlers = null,
    protocol: bool = false,

    raised: [64]Raised = undefined,
    raised_len: usize = 0,
    sets: u32 = 0,
    timer_at: ?u64 = null,
    timer_expired: ?u64 = null,
    timer_callback: *const fn () void = undefined,

    slots: [3]Slot = @splat(.{}),
    accept_no_destination: bool = false,
    promiscuous: bool = false,
    rx_options: rail.RxOptions = .{},
    calibrations: u32 = 0,
    power: i16 = 0,
    ack_paused: bool = false,
    /// `deliver` tells of a frame that has just begun.
    synced: bool = false,
    /// A call has aborted reception since the last set of events.
    cut: bool = false,
    /// The driver has not been told of everything in time.
    packets_can_wait: bool = false,

    receiver_on: bool = false,
    /// End of the last ACK, until the radio is aborted.
    ack_ended_at: ?u64 = null,
    /// No new frame begins.
    closed: bool = false,
    channel: u8 = 0,
    ready_at: u64 = 0,

    coming: [8]PeerFrame = undefined,
    coming_len: usize = 0,
    arrival: ?Arrival = null,
    /// As many as `rail.zig` gives RAIL.
    packets: [16]Queued = undefined,
    packets_len: usize = 0,

    transmit: ?Transmit = null,
    fifo_len: u8 = 0,
    last_start: u32 = 0,

    heard: [512]Heard = undefined,
    heard_len: usize = 0,
    /// The driver has paused ACKs, and has not yet looked at the clock since.
    pause_untimed: bool = false,
    clock_read_at: u64 = 0,

    air: [64]Transmission = undefined,
    air_len: usize = 0,
};

var world: World = .{};
var tx_fifo: [rail.tx_fifo_len]u8 = undefined;
/// What the FIFO held when the interrupts were masked last.
var fifo_at_mask: [rail.tx_fifo_len]u8 = undefined;

pub fn reset() void {
    world = .{};
    controls = .{};
    tx_fifo = @splat(0);
}

/// The first rule that the driver broke.
pub fn check() error{RuleBroken}!void {
    if (world.mask_depth != 0) violate("the interrupts are still masked");
    if (world.violation == null) return;
    return error.RuleBroken;
}

pub fn violation() ?[]const u8 {
    return world.violation;
}

fn violate(what: []const u8) void {
    if (world.violation == null) world.violation = what;
}

pub fn now() u64 {
    return world.now;
}

/// RAIL's clock at a time on `hal.time`, unless the clock has stopped.
pub fn rail_time(at: u64) u32 {
    return @truncate(at + clock_offset);
}

pub fn run_until(time: u64) void {
    // Interrupts taken on the way can run past the time.
    while (world.now < time) step(time);
}

pub fn run_for(us: u64) void {
    run_until(world.now + us);
}

/// A debugger halts the CPU and `hal.time`, while the radio and its clock go on.
pub fn halt(us: u64) void {
    world.halted_us += us;
    world.again_until = world.now + us;
    run_until(world.again_until);
}

/// Put a frame of the peer on the air.
pub fn hear(frame: PeerFrame) void {
    std.debug.assert(frame.sfd_end >= world.now + shr_us);
    world.coming[world.coming_len] = frame;
    world.coming_len += 1;
}

pub fn air() []const Transmission {
    return world.air[0..world.air_len];
}

/// The first frames that the radio began to receive.
pub fn heard() []const Heard {
    return world.heard[0..world.heard_len];
}

/// A frame of the peer whose SFD ends now, and which the radio hears in any case.
pub fn slip_in(frame: *const PeerFrame) void {
    std.debug.assert(world.arrival == null);
    begin_arrival(frame.*);
}

/// The channel on which the receiver is on.
pub fn receiving_channel() ?u8 {
    return if (world.receiver_on) world.channel else null;
}

/// What the driver has given RAIL.
pub const Configured = struct { promiscuous: bool, options: rail.RxOptions, power: i16, ack_paused: bool, calibrations: u32 };

pub fn configured() Configured {
    return .{ .promiscuous = world.promiscuous, .options = world.rx_options, .power = world.power, .ack_paused = world.ack_paused, .calibrations = world.calibrations };
}

/// The transmit FIFO, which the radio reads at any time.
pub fn fifo() []const u8 {
    return tx_fifo[0..world.fifo_len];
}

/// The longest time for which foreground code held the interrupts since the last
/// call of this. Only the calls take time here, the driver's own code does not.
pub fn take_longest_hold() u64 {
    defer world.longest_hold = 0;
    return world.longest_hold;
}

/// What the driver had written there before it masked the interrupts last.
pub fn fifo_before_mask() []const u8 {
    return fifo_at_mask[0..world.fifo_len];
}

/// Hands a set to the driver now, beside what the simulated radio raises, and
/// moves the radio to where these events leave it. `packet` has just ended. An
/// event that cannot be true of the radio does not change it.
pub fn deliver(events: Events, packet: ?PeerFrame) void {
    std.debug.assert(may_interrupt());
    if (packet) |frame| queue_packet_now(&frame);
    if (world.arrival) |*arrival| {
        if (arrival.arriving()) {
            // The filter has judged a frame before RAIL asks for its ACK.
            const is_judged = arrival.step != .address and arrival.step != .verdict;
            if (events.data_request_command and !is_judged) leave_filter(arrival);
            const ended: Events = .{ .rx_frame_error = true, .rx_packet_aborted = true, .rx_address_filtered = true, .rx_fifo_overflow = true };
            const owed = if (packet) |*frame| frame.fcs_ok and frame.bytes[0] & 0x20 != 0 and
                !arrival.ack_cancelled and !world.ack_paused and !world.promiscuous else false;
            if (owed) {
                arrival.step = .ack_start;
                arrival.next = world.now + ack_start_us;
            } else if (packet != null or events.has_any(ended)) end_arrival();
        } else {
            const answered: Events = .{ .txack_packet_sent = true, .txack_aborted = true, .txack_blocked = true, .txack_underflow = true };
            if (events.has_any(answered)) {
                note_ack_end(if (events.has_any(.{ .txack_aborted = true, .txack_blocked = true })) .aborted else if (events.txack_underflow) .underflow else .sent);
                if (arrival.step == .ack_end) world.air[world.air_len - 1].end = world.now;
                end_arrival();
            }
        }
    }
    if (world.transmit) |*tx| follow(tx, events);
    world.synced = events.rx_sync_detect;
    interrupt();
    world.handlers.?.events(events);
    leave_interrupt();
    world.synced = false;
    dispatch();
}

/// In the order in which RAIL raises them.
fn follow(tx: *Transmit, events: Events) void {
    if (tx.phase == .cca and events.tx_channel_clear) {
        if (tx.options.cca_only) return end_transmit();
        tx.phase = .ramp;
        tx.next = world.now + preamble_after_clear_us;
    }
    if (tx.phase == .armed and events.tx_started) tx.phase = .ramp;
    if ((tx.phase == .ramp or tx.phase == .armed) and (events.tx_started or events.tx_packet_sent))
        world.last_start = @truncate(world.clock);
    if (tx.on_air() and events.tx_packet_sent) {
        end_on_air(tx);
        finish_frame(tx, world.now);
        if (world.transmit == null) return;
    }
    const ends: Events = switch (tx.phase) {
        .cca => .{ .tx_channel_busy = true, .tx_aborted = true, .tx_underflow = true, .tx_blocked = true },
        .armed => .{ .tx_aborted = true, .tx_underflow = true, .tx_blocked = true, .tx_scheduled_tx_missed = true },
        .ramp, .air => .{ .tx_aborted = true, .tx_underflow = true, .tx_blocked = true, .rx_ack_timeout = true },
        .ack_wait => .{ .rx_ack_timeout = true },
    };
    if (!events.has_any(ends)) return;
    end_on_air(tx);
    end_transmit();
}

fn end_on_air(tx: *const Transmit) void {
    if (tx.phase != .air) return;
    const sent = &world.air[world.air_len - 1];
    sent.end = world.now;
    sent.cut = true;
}

/// The last transmission of the kind, if there was one since `after`.
pub fn last(kind: @FieldType(Transmission, "kind"), after: u64) ?*const Transmission {
    var index = world.air_len;
    while (index != 0) {
        index -= 1;
        const item = &world.air[index];
        if (item.kind == kind and item.start >= after) return item;
    }
    return null;
}

/// For the stand-ins of the scenario tests, which drive no radio.
pub fn note_transmission(transmission: Transmission) void {
    // A long run keeps the newest.
    if (world.air_len == world.air.len) {
        world.air_len -= 1;
        for (0..world.air_len) |i| world.air[i] = world.air[i + 1];
    }
    world.air[world.air_len] = transmission;
    world.air_len += 1;
}

/// The channel on which a frame can begin now.
fn listening() ?u8 {
    if (!world.receiver_on or world.closed or world.rx_options.disable_frame_detection) return null;
    if (world.transmit) |tx| {
        if (tx.on_air() or (tx.phase == .cca and world.now + cca_deaf_us >= tx.next)) return null;
    }
    return world.channel;
}

// Time and interrupts

fn step(limit: u64) void {
    const next = @max(world.now, @min(limit, next_time()));
    const passed = next - world.now;
    world.now = next;
    if (!controls.clock_stopped) world.clock += passed;
    if (held() and world.now - world.held_since > longest_hold_us) {
        violate("the driver holds the interrupts without end");
        // Lets a wait on RAIL's clock end, so that the test can report it.
        controls.clock_stopped = false;
        if (world.now - world.held_since > 2 * longest_hold_us) @panic("the driver never lets the interrupts go");
    }
    if (assertion_time()) |at| if (at <= world.now and may_interrupt()) {
        world.asserted = true;
        interrupt();
        world.handlers.?.assertion(1);
        leave_interrupt();
    };
    if (world.timer_at) |at| if (at <= world.clock) {
        world.timer_at = null;
        world.timer_expired = world.now;
    };
    move_radio();
    dispatch();
}

fn next_time() u64 {
    var next: u64 = never;
    if (world.timer_at) |at| if (!controls.clock_stopped) {
        next = world.now + (at -| world.clock);
    };
    if (world.arrival) |arrival| next = @min(next, arrival.next);
    if (world.transmit) |tx| next = @min(next, tx.next, tx.stop_at);
    for (world.coming[0..world.coming_len]) |frame| next = @min(next, frame.sfd_end);
    for (world.raised[0..world.raised_len]) |raised| if (raised.at > world.now) {
        next = @min(next, raised.at);
    };
    if (held()) return next;
    if (assertion_time()) |at| next = @min(next, @max(at, held_until()));
    if (interrupt_time()) |at| next = @min(next, @max(at, held_until()));
    return next;
}

fn assertion_time() ?u64 {
    return if (world.asserted or world.handlers == null) null else controls.assert_at;
}

fn held() bool {
    return world.in_callback or world.mask_depth != 0;
}

/// The end of a higher-priority interrupt that runs now.
fn held_until() u64 {
    if (controls.hold) |hold| if (world.now >= hold.from and world.now < hold.until) return hold.until;
    return world.again_until;
}

fn may_interrupt() bool {
    return !held() and world.now >= held_until() and world.handlers != null;
}

fn interrupt() void {
    world.in_callback = true;
    world.held_since = world.now;
}

fn leave_interrupt() void {
    world.in_callback = false;
}

/// When the first pending interrupt is taken if nothing holds it back.
fn interrupt_time() ?u64 {
    var first: ?u64 = world.timer_expired;
    for (world.raised[0..world.raised_len]) |raised| {
        const at = raised.at + event_latency_us;
        if (first == null or at < first.?) first = at;
    }
    return first;
}

fn events_due(latency: u64) bool {
    for (world.raised[0..world.raised_len]) |raised| if (raised.at + latency <= world.now) return true;
    return false;
}

fn dispatch() void {
    while (may_interrupt()) {
        const timer_due = world.timer_expired != null;
        const radio_due = events_due(event_latency_us) or (timer_due and events_due(0) and !controls.timer_first);
        if (radio_due and !(timer_due and controls.timer_first)) {
            interrupt();
            world.handlers.?.events(take_raised());
            leave_interrupt();
        } else if (timer_due) {
            world.timer_expired = null;
            interrupt();
            world.timer_callback();
            leave_interrupt();
            if (controls.hold) |hold| if (world.now >= hold.until and world.again < hold.again) {
                world.again += 1;
                world.again_until = world.now + hold.again_us;
            };
        } else return;
    }
}

/// RAIL hands over everything that it has latched as one set.
fn take_raised() Events {
    var set: Events = .{};
    var kept: usize = 0;
    world.sets += 1;
    for (world.raised[0..world.raised_len]) |raised| {
        if (raised.at <= world.now) {
            set = set.with(raised.events);
            if (raised.record) |index| {
                const frame = &world.heard[index];
                if (raised.events.rx_sync_detect) frame.synced_in = world.sets;
                if (raised.events.data_request_command) frame.asked_at = world.now;
                if (raised.events.rx_address_filtered or raised.events.rx_packet_aborted) {
                    frame.filtered_in = world.sets;
                    frame.cut_since = world.cut;
                }
                if (raised.events.rx_packet_received or raised.events.rx_frame_error) frame.ended_in = world.sets;
                if (raised.events.txack_packet_sent or raised.events.txack_underflow or raised.events.txack_aborted) frame.acked_in = world.sets;
            }
        } else {
            world.raised[kept] = raised;
            kept += 1;
        }
    }
    world.raised_len = kept;
    world.cut = false;
    return set;
}

fn raise(events: Events) void {
    raise_at(events, world.now);
}

fn raise_at(events: Events, at: u64) void {
    const set = events.without(controls.drop);
    if (set.bits() != events.bits() or set.has_any(controls.late)) world.packets_can_wait = true;
    if (set.bits() == 0) return;
    const late: u64 = if (set.has_any(controls.late)) controls.late_us else 0;
    world.raised[world.raised_len] = .{ .events = set, .at = at + late, .record = if (world.arrival) |arrival| arrival.record else null };
    world.raised_len += 1;
}

fn forget_late_transmit_events() void {
    for (world.raised[0..world.raised_len]) |*raised| if (raised.at > world.now) {
        raised.events = raised.events.without(.{
            .tx_channel_clear = true,
            .tx_channel_busy = true,
            .tx_started = true,
            .tx_packet_sent = true,
            .tx_aborted = true,
            .tx_underflow = true,
            .tx_blocked = true,
            .tx_scheduled_tx_missed = true,
            .rx_ack_timeout = true,
        });
    };
}

// The radio

fn move_radio() void {
    var index: usize = 0;
    while (index < world.coming_len) {
        const frame = world.coming[index];
        if (frame.sfd_end > world.now) {
            index += 1;
            continue;
        }
        world.coming_len -= 1;
        for (index..world.coming_len) |i| world.coming[i] = world.coming[i + 1];
        const hears = listening() == frame.channel and world.arrival == null and world.ready_at + shr_us <= frame.sfd_end;
        if (hears) begin_arrival(frame);
    }
    while (world.arrival) |*arrival| {
        if (arrival.next > world.now) break;
        move_arrival(arrival);
    }
    while (world.transmit) |*tx| {
        if (@min(tx.next, tx.stop_at) > world.now) break;
        move_transmit(tx);
    }
}

fn begin_arrival(frame: PeerFrame) void {
    // The destination has passed after 8 octets with a short address, 14 with an extended one.
    const extended = frame.bytes.len > 1 and frame.bytes[1] & 0x0c == 0x0c;
    const at = frame.sfd_end + if (is_refused_beacon(frame.bytes)) 120 else octet_us * @as(u64, if (extended) 14 else 8);
    const index: ?usize = if (world.heard_len == world.heard.len) null else world.heard_len;
    if (index) |free| {
        world.heard[free] = .{ .frame = frame };
        world.heard_len += 1;
    }
    world.arrival = .{ .frame = frame, .next = @min(at, frame.end()), .record = index };
    raise(.{ .rx_sync_detect = true });
}

fn move_arrival(arrival: *Arrival) void {
    const at = arrival.next;
    const frame = &arrival.frame;
    switch (arrival.step) {
        .address => {
            if (is_refused_beacon(frame.bytes)) return refuse_arrival();
            arrival.passed = passes_filter(frame.bytes);
            arrival.step = .verdict;
            arrival.next = at + @as(u64, if (arrival.passed) 14 else 30);
        },
        .verdict => {
            if (!arrival.passed) {
                if (is_refused(frame.bytes)) return refuse_arrival();
                note_outcome(.filtered);
                raise(.{ .rx_address_filtered = true });
                return end_arrival();
            }
            raise(.{ .rx_filter_passed = true });
            leave_filter(arrival);
        },
        .request => {
            raise(.{ .data_request_command = true });
            arrival.step = .end;
            arrival.next = frame.end();
        },
        .end => {
            const wrong = !frame.fcs_ok and !world.rx_options.ignore_crc_errors;
            note_outcome(if (wrong) .bad_fcs else .packet);
            if (wrong) {
                raise_at(.{ .rx_frame_error = true }, at + event_delay_us);
                return end_arrival();
            }
            queue_packet(frame);
            if (!arrival.asks_ack or arrival.ack_cancelled or world.ack_paused) return end_arrival();
            arrival.step = .ack_start;
            arrival.next = at + ack_start_us;
        },
        .ack_start => {
            if (is_enhanced(frame.bytes) and arrival.enhanced == null) {
                note_ack_end(.underflow);
                raise(.{ .txack_underflow = true });
                return end_arrival();
            }
            var sent: Transmission = .{ .kind = .ack, .channel = frame.channel, .start = at, .power = world.power };
            sent.len = arrival.enhanced orelse 3;
            if (arrival.enhanced == null)
                arrival.ack[0..3].* = .{ if (arrival.pending) 0x12 else 0x02, 0, frame.bytes[2] };
            @memcpy(sent.buffer[0..sent.len], arrival.ack[0..sent.len]);
            note_transmission(sent);
            if (arrival.record) |index| world.heard[index].ack_start = at;
            arrival.step = .ack_end;
            arrival.next = at + shr_us + octet_us * (3 + @as(u64, sent.len));
        },
        .ack_end => {
            world.air[world.air_len - 1].end = at;
            note_ack_end(.sent);
            raise(.{ .txack_packet_sent = true });
            world.ack_ended_at = at;
            end_arrival();
        },
    }
}

fn leave_filter(arrival: *Arrival) void {
    const frame = &arrival.frame;
    arrival.asks_ack = frame.bytes[0] & 0x20 != 0 and !world.promiscuous;
    if (arrival.asks_ack) arrival.request_at = request_time(frame);
    arrival.step = if (arrival.request_at < frame.end()) .request else .end;
    arrival.next = @min(arrival.request_at, frame.end());
}

fn note_outcome(outcome: @FieldType(Heard, "outcome")) void {
    const index = world.arrival.?.record orelse return;
    world.heard[index].outcome = outcome;
    if (world.pause_untimed) world.heard[index].pause_unclear = true;
}

fn note_ack_end(how: @FieldType(Heard, "ack_end")) void {
    world.heard[world.arrival.?.record orelse return].ack_end = how;
}

fn end_arrival() void {
    if (awaits_ack()) world.transmit.?.missed_ack = true;
    if (world.arrival) |arrival| if (arrival.record) |index| {
        world.heard[index].over_at = world.now;
    };
    world.arrival = null;
    if (world.closed) receiver_off();
}

/// RAIL aborts some of the frames that it does not want, with the event of a stop.
fn refuse_arrival() void {
    note_outcome(.refused);
    raise(.{ .rx_packet_aborted = true });
    end_arrival();
}

/// Ends the frame in progress or its ACK, as a stop or a change of channel does.
fn abort_arrival() void {
    world.cut = true;
    const arrival = world.arrival orelse return;
    if (arrival.arriving()) {
        note_outcome(.aborted);
        raise(.{ .rx_packet_aborted = true });
    } else {
        if (arrival.step == .ack_end) {
            const sent = &world.air[world.air_len - 1];
            sent.end = world.now;
            sent.cut = true;
        }
        note_ack_end(.aborted);
        raise(.{ .txack_aborted = true });
    }
    end_arrival();
}

fn receiver_off() void {
    world.receiver_on = false;
    world.closed = false;
}

fn tune(channel: u8) void {
    if (!world.receiver_on or world.channel != channel) world.ready_at = world.now + warm_up_us;
    world.receiver_on = true;
    world.closed = false;
    world.channel = channel;
}

/// RAIL never acknowledges a beacon, and drops one that asks for it.
fn is_refused_beacon(bytes: []const u8) bool {
    return !world.promiscuous and bytes[0] & 0x27 == 0x20;
}

/// Of the frames that do not pass: one without a destination, and an immediate
/// ACK with another sequence number than the one that RAIL waits for.
fn is_refused(bytes: []const u8) bool {
    const header = mac.frame.parse(bytes) catch return bytes[0] & 7 == 2 and awaits_ack();
    return switch (header.frame_type) {
        .beacon => false,
        .ack => awaits_ack(),
        .data, .command => header.destination == null,
    };
}

fn is_enhanced(bytes: []const u8) bool {
    return bytes[1] & 0x30 == 0x20;
}

/// Whether RAIL would take the frame now.
pub fn passes_filter(bytes: []const u8) bool {
    if (world.promiscuous) return true;
    const header = mac.frame.parse(bytes) catch return false;
    switch (header.frame_type) {
        .beacon => return true,
        .ack => {
            if (!awaits_ack()) return false;
            if (header.version != 2) return header.sequence == tx_fifo[3];
            // An enhanced ACK has a destination, and that is all RAIL checks.
            if (header.destination == null) return true;
        },
        .data, .command => {},
    }
    // The implicit broadcast option takes every such frame of version 2, and the
    // coordinator option those before it from the PAN of slot 0.
    const destination = header.destination orelse
        return world.accept_no_destination and (header.version == 2 or header.source_pan == world.slots[0].pan);
    for (&world.slots) |*slot| {
        if (slot.has(header.destination_pan, destination)) return true;
    }
    return false;
}

/// When the request event is raised: once the octets that the ACK depends on are in.
fn request_time(frame: *const PeerFrame) u64 {
    const header = mac.frame.parse(frame.bytes) catch return never;
    if (header.destination == null) return frame.sfd_end + 8 * octet_us + 31;
    const command = header.frame_type == .command;
    const with_security = header.security_enabled and (command or header.version == 2);
    // Security control, counter and a one-octet key index.
    const len = 1 + header.auxiliary_offset + @as(usize, if (with_security) 6 else 0) + @intFromBool(command);
    return frame.sfd_end + octet_us * len + @as(u64, if (command or with_security) 6 else 13);
}

fn queue_packet(frame: *const PeerFrame) void {
    queue_packet_now(frame);
    raise_at(.{ .rx_packet_received = true }, world.now + event_delay_us);
}

fn queue_packet_now(frame: *const PeerFrame) void {
    if (world.packets_len == world.packets.len) return if (world.packets_can_wait) raise(.{ .rx_fifo_overflow = true }) else violate("received packets were left in RAIL's FIFO");
    const packet = &world.packets[world.packets_len];
    world.packets_len += 1;
    const len = frame.bytes.len + 2;
    @memcpy(packet.bytes[0..frame.bytes.len], frame.bytes);
    packet.bytes[frame.bytes.len..][0..2].* = frame.fcs;
    const is_ack = awaits_ack() and frame.bytes[0] & 7 == 2 and !world.transmit.?.missed_ack;
    packet.info = .{
        .len = @intCast(len),
        .crc_passed = frame.fcs_ok,
        .is_ack = is_ack,
        .channel = frame.channel,
        .rssi = frame.rssi,
        .lqi = frame.lqi,
        .sync_end = @truncate(world.clock -% (world.now - frame.sfd_end)),
    };
    // RAIL's wait ends on its own comparison, without a timeout event.
    if (is_ack) end_transmit();
}

fn awaits_ack() bool {
    const tx = world.transmit orelse return false;
    return tx.phase == .ack_wait;
}

fn channel_has_energy(channel: u8) bool {
    if (world.arrival != null) return true;
    for (world.coming[0..world.coming_len]) |frame|
        if (frame.channel == channel and frame.sfd_end < world.now + shr_us) return true;
    return false;
}

fn move_transmit(tx: *Transmit) void {
    const at = @min(tx.next, tx.stop_at);
    switch (tx.phase) {
        .cca => {
            // A CCA waits for our own ACK, never cuts it.
            if (world.arrival) |arrival| if (!arrival.arriving()) {
                tx.next = arrival.next + controls.cca_us;
                return;
            };
            if (channel_has_energy(tx.channel)) {
                tx.tries -= 1;
                tx.next = at + controls.cca_us;
                if (tx.tries != 0) return;
                raise(.{ .tx_channel_busy = true });
                return end_transmit();
            }
            raise(.{ .tx_channel_clear = true });
            if (tx.options.cca_only) return end_transmit();
            tx.phase = .ramp;
            tx.next = at + preamble_after_clear_us;
        },
        .armed => {
            if (world.arrival != null) {
                if (tx.during_rx == .abort) {
                    raise(.{ .tx_blocked = true });
                    return end_transmit();
                }
                tx.next = at + octet_us;
                return;
            }
            start_frame(tx, at);
        },
        .ramp => start_frame(tx, at),
        .air => move_frame(tx, at),
        .ack_wait => {
            if (world.arrival) |arrival| {
                tx.next = @max(arrival.frame.end(), at) + octet_us;
                return;
            }
            raise(.{ .rx_ack_timeout = true });
            end_transmit();
        },
    }
}

fn start_frame(tx: *Transmit, at: u64) void {
    tx.phase = .air;
    tx.start = at;
    tx.next = fetch_time(tx);
    world.last_start = @truncate(world.clock -% (world.now - at));
    raise(.{ .tx_started = true });
    note_transmission(.{ .kind = .frame, .channel = tx.channel, .start = at, .power = world.power });
}

/// When the radio takes the next octet from the FIFO.
fn fetch_time(tx: *const Transmit) u64 {
    return tx.start + 44 + octet_us * @as(u64, tx.fetched);
}

fn move_frame(tx: *Transmit, at: u64) void {
    const sent = &world.air[world.air_len - 1];
    if (at == tx.stop_at) {
        raise(.{ .tx_aborted = true });
        sent.end = at;
        sent.cut = true;
        return end_transmit();
    }
    const phr = if (tx.fetched == 0) tx_fifo[0] else sent.len + 2;
    const end = tx.start + shr_us + octet_us * (1 + @as(u64, phr));
    if (tx.fetched != 0 and tx.fetched == phr - 1) {
        sent.end = end;
        raise(.{ .tx_packet_sent = true });
        return finish_frame(tx, end);
    }
    if (tx.fetched >= world.fifo_len) {
        raise(.{ .tx_underflow = true });
        sent.end = at;
        sent.cut = true;
        return end_transmit();
    }
    if (tx.fetched == 0) sent.len = phr - 2 else sent.buffer[tx.fetched - 1] = tx_fifo[tx.fetched];
    tx.fetched += 1;
    tx.next = if (tx.fetched == phr - 1) end else fetch_time(tx);
}

/// The frame is out. An idle on the way keeps the receiver off, so there is no
/// wait for the ACK and no timeout.
fn finish_frame(tx: *Transmit, end: u64) void {
    if (!tx.options.wait_for_ack or tx.idled) return end_transmit();
    tx.phase = .ack_wait;
    tx.next = end + ack_timeout_us;
    tx.stop_at = never;
    world.receiver_on = true;
    world.closed = false;
    world.channel = tx.channel;
    world.ready_at = end;
    const answer = controls.answer orelse return;
    if (answer(&world.air[world.air_len - 1])) |frame| hear(frame);
}

/// RAIL's transitions lead to reception, after a success as after an error. An
/// assessment alone suspends them, and the radio goes back to where that found it.
fn end_transmit() void {
    const tx = world.transmit.?;
    world.transmit = null;
    if (tx.idled or (tx.options.cca_only and tx.from_idle)) {
        if (world.arrival != null) world.closed = true else receiver_off();
    } else {
        world.receiver_on = true;
        world.closed = false;
        world.channel = tx.channel;
        world.ready_at = world.now;
    }
}

/// Stops the transmit. One on the air ends a little later.
fn stop_transmit() void {
    const tx = if (world.transmit) |*tx| tx else return;
    switch (tx.phase) {
        .cca, .armed => {
            raise(.{ .tx_blocked = true });
            end_transmit();
        },
        .ramp => tx.stop_at = tx.next + stop_effect_us,
        .air => tx.stop_at = world.now + stop_effect_us,
        .ack_wait => {},
    }
}

// The calls

fn enter() void {
    if (world.asserted) violate("RAIL was called after an assertion");
    if (!held()) violate("RAIL was called without the mask");
    if (world.handlers == null) violate("RAIL was called before its start");
}

/// Time passes in the caller. An interrupt of a higher priority adds its own.
fn spend(us: u64) void {
    run_until(world.now + us);
    run_until(held_until());
}

/// Takes the next preemption at such a call, and returns its length.
fn preempted(at: @FieldType(Preemption, "at")) u32 {
    const preemption = if (controls.preemption) |*value| value else return 0;
    if (preemption.at != at or preemption.times == 0) return 0;
    preemption.times -= 1;
    return preemption.us;
}

fn mask() void {
    if (!held()) {
        world.held_since = world.now;
        fifo_at_mask = tx_fifo;
    }
    world.mask_depth += 1;
}

fn unmask() void {
    if (world.mask_depth == 0) return violate("the mask was left twice");
    world.mask_depth -= 1;
    if (!held()) world.longest_hold = @max(world.longest_hold, world.now - world.held_since);
    dispatch();
}

fn is_masked() bool {
    return held();
}

fn outranks_radio() bool {
    return controls.outranking;
}

fn interrupt_pending() bool {
    return events_due(0);
}

fn time_us() u64 {
    spend(1);
    return world.now - world.halted_us;
}

fn random(out: *[4]u8) bool {
    if (held()) violate("a random number was asked for behind a mask");
    out.* = controls.random orelse return false;
    return true;
}

fn seed(bits: u32) void {
    world.aes_seed = bits;
    spend(1);
}

/// The last seed of the AES engine.
pub fn aes_seed() ?u32 {
    return world.aes_seed;
}

fn aes_block(key: *const [16]u8, output: *[16]u8, input: *const [16]u8) error{Timeout}!void {
    if (!held()) violate("RADIOAES was used without the mask");
    if (world.aes_seed == null) violate("RADIOAES was used without a seed");
    if (controls.failing_block) |*left| {
        if (left.* == 0) {
            controls.failing_block = null;
            spend(aes_limit_us);
            return error.Timeout;
        }
        left.* -= 1;
    }
    std.crypto.core.aes.Aes128.initEnc(key.*).encrypt(output, input);
    spend(aes_block_us);
}

fn refused(call: Refusable) bool {
    if (controls.refuse != call) return false;
    if (controls.refuse_after != 0) {
        controls.refuse_after -= 1;
        return false;
    }
    controls.refuse = null;
    return true;
}

fn start_library(handlers: rail.Handlers) Status {
    if (world.handlers != null) {
        violate("RAIL was started twice");
        return .invalid_state;
    }
    world.handlers = handlers;
    enter();
    if (refused(.start_library)) return .other;
    spend(100);
    return .ok;
}

fn is_initialized() bool {
    enter();
    spend(1);
    return true;
}

fn start_protocol() Status {
    enter();
    if (refused(.start_protocol)) return .other;
    if (world.receiver_on or world.transmit != null) violate("the protocol was started while the radio was on");
    world.protocol = true;
    spend(500);
    return .ok;
}

fn stop_protocol() Status {
    enter();
    if (refused(.stop_protocol)) return .other;
    if (world.receiver_on or world.transmit != null) return .invalid_state;
    world.protocol = false;
    spend(10);
    return .ok;
}

fn calibrate() Status {
    enter();
    if (world.transmit != null) violate("RAIL was calibrated during a transmit");
    world.calibrations += 1;
    spend(8);
    return .ok;
}

fn entropy(out: []u8) bool {
    enter();
    if (!world.protocol) violate("RAIL has no entropy before the start of the protocol");
    spend(2);
    const given = if (controls.no_entropy) out[0 .. out.len / 2] else out;
    for (given, 0..) |*octet, i| octet.* = @truncate(radio_entropy[0] + 0x35 * i);
    return given.len == out.len;
}

fn get_time() u32 {
    enter();
    const us = preempted(.clock);
    run_for(us);
    spend(1);
    const time: u32 = @truncate(world.clock);
    world.clock_read_at = world.now;
    world.pause_untimed = false;
    if (world.air_len != 0) {
        const sent = &world.air[world.air_len - 1];
        if (sent.cut and sent.cut_known_at == null) sent.cut_known_at = world.now;
    }
    run_for(us);
    return time;
}

fn set_timer(time: u32, mode: rail.TimeMode, expired: *const fn () void) Status {
    enter();
    defer spend(9);
    if (refused(.set_timer)) return .other;
    const delay = switch (mode) {
        .delay => time,
        .absolute => time -% @as(u32, @truncate(world.clock)),
    };
    if (mode == .absolute and (delay == 0 or delay > forward_range)) return .invalid_parameter;
    world.timer_callback = expired;
    world.timer_at = world.clock + delay;
    if (controls.timer_armed) |observe| observe();
    return .ok;
}

/// An expiry that is already pending still comes.
fn cancel_timer() void {
    enter();
    world.timer_at = null;
    spend(2);
}

fn set_pan_id(pan: u16, index: u8) Status {
    enter();
    if (refused(.set_pan_id)) return .other;
    world.slots[index].pan = pan;
    spend(4);
    return .ok;
}

fn set_short_address(address: u16, index: u8) Status {
    enter();
    if (refused(.set_short_address)) return .other;
    world.slots[index].short = address;
    spend(4);
    return .ok;
}

fn set_extended_address(address: *const [8]u8, index: u8) Status {
    enter();
    if (refused(.set_extended_address)) return .other;
    world.slots[index].extended = address.*;
    spend(4);
    return .ok;
}

fn set_accept_no_destination(accept: bool) Status {
    enter();
    if (refused(.set_accept_no_destination)) return .other;
    world.accept_no_destination = accept;
    spend(4);
    return .ok;
}

fn set_promiscuous(on: bool) Status {
    enter();
    if (refused(.set_promiscuous)) return .other;
    world.promiscuous = on;
    spend(4);
    return .ok;
}

fn config_rx_options(options: rail.RxOptions) Status {
    enter();
    if (refused(.config_rx_options)) return .other;
    // Turning detection off aborts the frame in progress.
    if (options.disable_frame_detection and !world.rx_options.disable_frame_detection) abort_arrival();
    world.rx_options = options;
    spend(4);
    return .ok;
}

fn set_tx_power(power: i16) Status {
    enter();
    if (refused(.set_tx_power)) return .other;
    world.power = power;
    spend(22);
    return .ok;
}

fn set_cca_threshold(_: i8) Status {
    enter();
    if (refused(.set_cca_threshold)) return .other;
    spend(4);
    return .ok;
}

fn radio_state() rail.RadioState {
    enter();
    defer spend(1 + preempted(.state));
    if (world.synced) return .{ .receive = true, .transmit = false, .active = true };
    if (world.arrival) |arrival|
        return .{ .receive = arrival.arriving(), .transmit = !arrival.arriving(), .active = true };
    if (world.transmit) |tx| if (tx.on_air()) return .{ .receive = false, .transmit = true, .active = true };
    return .{ .receive = world.receiver_on, .transmit = false, .active = false };
}

fn idle(mode: rail.IdleMode, wait: bool) Status {
    enter();
    if (refused(.idle)) return .other;
    if (mode == .idle) {
        close_receiver();
        spend(12);
        if (wait) while (world.transmit != null or world.arrival != null) spend(1);
        return .ok;
    }
    if (!wait) violate("the radio was aborted without a wait");
    world.ack_ended_at = null;
    run_for(preempted(.abort));
    stop_transmit();
    while (world.transmit) |tx| {
        if (!tx.on_air()) break;
        spend(1);
    }
    world.transmit = null;
    // The completion of what it ends, or of what has just ended, is latched
    // before it returns.
    const busy = world.arrival != null;
    var latched = world.now;
    for (world.raised[0..world.raised_len]) |raised| if (raised.at <= world.now + event_delay_us) {
        latched = @max(latched, raised.at);
    };
    run_until(latched);
    // Too late to stop the frame: it completes, and only its ACK is lost.
    if (world.arrival) |arrival| if (arrival.arriving() and world.now + 44 > arrival.frame.end())
        run_until(arrival.frame.end());
    abort_arrival();
    receiver_off();
    if (mode == .force_shutdown_clear_flags) {
        world.raised_len = 0;
        world.packets_len = 0;
    }
    spend(if (busy) 63 else 12);
    return .ok;
}

/// Turns reception off, and cancels a transmit that has not begun. What is in
/// progress goes on, a frame with its ACK.
fn close_receiver() void {
    if (world.transmit) |*tx| switch (tx.phase) {
        .cca, .armed => stop_transmit(),
        .ramp, .air => {
            tx.idled = true;
            return;
        },
        // The wait ends without an event.
        .ack_wait => world.transmit = null,
    };
    if (world.arrival != null) world.closed = true else receiver_off();
}

/// RAIL would abort a transmit on another channel, and says nothing about one
/// on the same.
fn start_rx(channel: u8) Status {
    enter();
    if (refused(.start_rx)) return .other;
    run_for(preempted(.start));
    if (world.transmit != null) violate("reception was started during a transmit");
    if (!world.protocol or world.transmit != null) return .invalid_state;
    const cuts = world.channel != channel and world.arrival != null;
    if (cuts) abort_arrival();
    if (world.ack_ended_at) |ended| if (world.rx_options.disable_frame_detection and
        world.now >= ended + stray_start_us[0] and world.now <= ended + stray_start_us[1])
    {
        // The radio does this for one start in some 200, and here for each.
        raise_at(.{ .tx_started = true }, world.now + 12);
        raise_at(.{ .tx_underflow = true }, ended + stray_end_us);
    };
    tune(channel);
    spend(if (cuts) retune_us else 9);
    return .ok;
}

fn rssi() ?i8 {
    enter();
    defer spend(2);
    if (!world.receiver_on or world.now < world.ready_at or controls.no_rssi) return null;
    return if (channel_has_energy(world.channel)) -40 else -95;
}

fn incoming(out: *[1 + rail.max_psdu_len]u8) ?u8 {
    enter();
    const us = preempted(.incoming);
    run_for(us);
    defer spend(3 + us);
    if (!world.in_callback) violate("the frame in progress was read outside a callback");
    const arrival = if (world.arrival) |*arrival| arrival else return null;
    // The count runs behind the air.
    const count = @min((world.now - arrival.frame.sfd_end -| 10) / octet_us, arrival.octets());
    out[0] = @intCast(arrival.frame.bytes.len + 2);
    const len = @min(count -| 1, arrival.frame.bytes.len);
    @memcpy(out[1..][0..len], arrival.frame.bytes[0..len]);
    return @intCast(count);
}

fn take_packet(out: *[rail.max_psdu_len]u8) ?rail.Packet {
    enter();
    defer spend(10);
    if (world.packets_len == 0) return null;
    const packet = world.packets[0];
    world.packets_len -= 1;
    for (0..world.packets_len) |i| world.packets[i] = world.packets[i + 1];
    @memcpy(out[0..packet.info.len], packet.bytes[0..packet.info.len]);
    return packet.info;
}

fn reset_rx_fifo() Status {
    enter();
    world.packets_len = 0;
    spend(4);
    return .ok;
}

/// Succeeds without effect while the radio looks for a sync word, and refuses a
/// frame that the filter has not judged yet. A cancelled ACK has no event.
fn cancel_auto_ack() Status {
    enter();
    defer spend(2);
    run_for(preempted(.cancel));
    const arrival = if (world.arrival) |*arrival| arrival else return if (listening() != null) .ok else .invalid_state;
    if (arrival.step == .address or arrival.step == .verdict) return .invalid_state;
    if (arrival.arriving()) {
        arrival.ack_cancelled = true;
    } else if (arrival.step == .ack_start and controls.cancel_in_turnaround) {
        end_arrival();
    } else return .invalid_state;
    return .ok;
}

fn toggle_frame_pending() Status {
    enter();
    defer spend(2);
    if (!world.in_callback) violate("Pending was changed outside the request event");
    const arrival = if (world.arrival) |*arrival| arrival else return .invalid_state;
    if (!arrival.arriving()) return .invalid_state;
    arrival.pending = !arrival.pending;
    return .ok;
}

fn write_enhanced_ack(bytes: []const u8) Status {
    enter();
    defer spend(4);
    if (!world.in_callback) violate("an ACK was written outside the request event");
    const arrival = if (world.arrival) |*arrival| arrival else return .invalid_state;
    if (world.now > arrival.frame.end() + ack_write_us) return .invalid_state;
    if (bytes.len > mac.frame.max_ack_frame_len) return .invalid_parameter;
    @memcpy(arrival.ack[0..bytes.len], bytes);
    arrival.enhanced = @intCast(bytes.len);
    return .ok;
}

fn pause_rx_auto_ack(pause: bool) Status {
    enter();
    if (refused(.pause_rx_auto_ack)) return .other;
    world.pause_untimed = pause;
    for (world.heard[0..world.heard_len]) |*frame| {
        if (frame.frame.end() >= world.clock_read_at) frame.pause_unclear = true;
    }
    world.ack_paused = pause;
    spend(2);
    return .ok;
}

fn set_tx_fifo(len: u8) Status {
    enter();
    defer spend(3);
    if (world.transmit != null) violate("the transmit FIFO was given away during a transmit");
    if (len > tx_fifo.len) return .invalid_parameter;
    world.fifo_len = len;
    return .ok;
}

/// The count of taken octets runs one behind the radio.
fn tx_fifo_space() u8 {
    enter();
    defer spend(1);
    const taken = if (world.transmit) |tx| switch (tx.phase) {
        .cca, .armed, .ramp => 0,
        .air => if (world.now < tx.start + 4) 0 else @max(2, tx.fetched -| 1),
        .ack_wait => world.fifo_len,
    } else world.fifo_len;
    return rail.tx_fifo_len - world.fifo_len + taken;
}

fn start_csma_tx(channel: u8, options: rail.TxOptions, csma: rail.Csma) Status {
    enter();
    const cuts = world.channel != channel and world.arrival != null;
    defer spend(if (cuts) retune_us else start_transmit_us);
    if (refused(.start_csma_tx)) return .other;
    run_for(preempted(.start));
    if (world.transmit != null) return .invalid_state;
    if (csma.tries == 0 or (csma.min_exponent == 0) != (csma.max_exponent == 0)) return .invalid_parameter;
    forget_late_transmit_events();
    const fixed_backoff_us = if (csma.max_exponent == 0) most_backoffs * @as(u32, csma.backoff_us()) else 0;
    const from_idle = !world.receiver_on or world.closed;
    if (world.channel != channel) abort_arrival();
    if (!from_idle or world.arrival == null) tune(channel);
    world.transmit = .{
        .phase = .cca,
        .next = world.now + controls.cca_us + fixed_backoff_us,
        .channel = channel,
        .options = options,
        .tries = csma.tries,
        .from_idle = from_idle,
    };
    return .ok;
}

fn start_scheduled_tx(channel: u8, options: rail.TxOptions, start: u32, during_rx: rail.DuringRx) Status {
    enter();
    defer spend(start_transmit_us);
    if (refused(.start_scheduled_tx)) return .other;
    run_for(preempted(.start));
    if (world.transmit != null) return .invalid_state;
    const lead = start -% @as(u32, @truncate(world.clock));
    if (lead < schedule_lead_us or lead > forward_range) return .invalid_parameter;
    if (world.receiver_on and world.channel != channel) {
        abort_arrival();
        // A receiver that was closing is off now.
        if (world.receiver_on) tune(channel);
    }
    forget_late_transmit_events();
    world.transmit = .{
        .phase = .armed,
        .next = world.now + lead,
        .channel = channel,
        .options = options,
        .during_rx = during_rx,
        .from_idle = !world.receiver_on or world.closed,
    };
    return .ok;
}

/// An active ACK is a transmit too.
fn stop_tx() Status {
    enter();
    defer spend(5);
    if (world.arrival) |arrival| if (arrival.step == .ack_end) {
        abort_arrival();
        stop_transmit();
        return .ok;
    };
    const tx = world.transmit orelse return .invalid_state;
    if (tx.phase == .ack_wait) return .invalid_state;
    stop_transmit();
    return .ok;
}

/// Reports success also for a frame that never started, with the time of the one before.
fn tx_preamble_start() rail.Preamble {
    enter();
    defer spend(2);
    if (refused(.tx_preamble_start)) return .{ .status = .other, .time = 0 };
    return .{ .status = .ok, .time = world.last_start };
}
