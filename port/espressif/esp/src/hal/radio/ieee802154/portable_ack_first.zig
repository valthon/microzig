//! The enhanced ACK ahead of the settlement of its frame (esp-openthread.md
//! proposal 17). Everything here runs under the executor mask, and only with
//! `ieee802154_enhanced`.
const std = @import("std");
const enhanced_mac = @import("portable_enhanced.zig");
const rx_metrics = @import("portable_rx_metrics.zig");
const wire = @import("wire/frame.zig");
const abort = @import("wire/abort.zig");
const words = @import("words.zig");
const Radio = enhanced_mac.Radio;
const is_h2 = enhanced_mac.is_h2;
const codec = enhanced_mac.codec;
const keys = codec.keys;

pub const enabled = enhanced_mac.enabled;

/// Raw ticks of the public clock.
pub const Ticks = u52;
pub const ticks_per_us = 16;

/// Between a sample's read of EVENT_STATUS and its read of the clock.
pub const sample_allowance_us = 8;

/// The upper bound of an END's age needs the time of the sample before the one
/// that finds it, or the service's entry allowance when there is none
/// (proposal 17, "The age of the END").
pub const Samples = struct {
    last: Ticks = 0,
    state: State = .first,

    pub const State = enum {
        /// No sample yet since the service's entry.
        first,
        later,
        /// The last look found an END: as `later`, and the next service goes on
        /// from here.
        carried,
    };

    /// The driver has just taken the mask, or taken it back after a wait.
    pub inline fn begin_service(self: *Samples) void {
        if (self.state != .carried) self.state = .first;
    }

    /// A sample of the latches at `now`. Returns a time before which no END
    /// that it holds was latched.
    pub fn take(self: *Samples, now: Ticks) linksection(".iram1.esp154") Ticks {
        defer self.record(now);
        return if (self.state == .first)
            now -% enhanced_mac.irq_entry_allowance_us * ticks_per_us
        else
            self.last -% sample_allowance_us * ticks_per_us;
    }

    /// A poll of the latches at `now` that shows no END.
    pub inline fn record(self: *Samples, now: Ticks) void {
        self.last = now;
        self.state = .later;
    }

    /// The last act before the driver gives the mask up (proposal 17, "The
    /// last look"). An END that it finds was latched after the last sample.
    /// Without a live receiver the MAC's clock can be off, so nothing is read.
    pub inline fn look(self: *Samples, executor: anytype, state: anytype) void {
        // A service that has taken a sample is in `later`.
        if (self.state != .later or state.data == null or (state.phase != .R and state.phase != .B)) return;
        if (executor.poll_latches().rx_end) self.state = .carried;
    }
};

/// The wait between two turns of a park. The clock is read just before each
/// poll, so an END that a later sample finds is dated from the last poll
/// without one.
pub inline fn wait_park_progress(executor: anytype, deadline: u64) void {
    while (!executor.reached(deadline)) {
        const events = executor.poll_latches();
        if (!events.rx_end) executor.record_poll();
        if (events.rx_end or events.own_ack or events.rx_abort) return;
    }
}

/// The oldest END that a notify, or a write of the pending bit, may answer.
const budget: Ticks = enhanced_mac.ack_timing(is_h2).budget() * ticks_per_us;
/// From the service sample to the first octet of the ACK's header on air:
/// the turnaround, SHR and PHR.
const ack_reference_us = 192 + 160 + 32;

/// What the ACK step made of one sample. The settlement of that sample takes
/// it as an input.
pub const Answer = struct {
    outcome: Outcome = .none,
    parse: enum { unseen, refused, parsed } = .unseen,
    /// The frame where it lies in RX DMA, unless its PHR is no length. Set by `read`.
    frame: ?wire.Rx_DMA = undefined,
    /// Only of a frame that was parsed.
    facts: Facts = undefined,
    pending: bool = false,
    /// A seal other than `unsecured` has taken `counter` from the key.
    seal: enhanced_mac.Seal = .unsecured,
    counter: u32 = undefined,
    key_index: u8 = undefined,
    /// The step has cleared the MAC's latches of the sample.
    cleared: bool = false,

    pub const Outcome = enum {
        /// Not admitted, or no enhanced ACK owed.
        none,
        /// No ACK, and no counter taken.
        unanswered,
        /// No notify, but a counter may have been taken.
        withheld,
        /// The MAC sends the ACK.
        notified,
    };

    /// An answer in place, without the fill that a whole new one costs.
    pub inline fn reset(self: *Answer) void {
        self.outcome = .none;
        self.parse = .unseen;
        self.pending = false;
        self.seal = .unsecured;
        self.cleared = false;
    }

    /// The one parse of the frame in RX DMA.
    pub inline fn read(self: *Answer, rx_dma: *const [128]u8) void {
        self.frame = @call(.always_inline, wire.decode_rx_dma, .{rx_dma});
        const frame = if (self.frame) |*frame| frame else {
            self.parse = .refused;
            return;
        };
        self.parse = if (parse(frame.bytes.ptr, @intCast(frame.bytes.len), &self.facts)) .parsed else .refused;
    }

    pub fn security(self: *const Answer) linksection(".iram1.esp154") @FieldType(Radio.RxFrame, "ack_security") {
        return if (self.seal == .unsecured) null else .{ .frame_counter = self.counter, .key_index = self.key_index };
    }

    /// `wire.receive` of the frame.
    pub fn receive(self: *const Answer, filter: *const wire.Filter, crc_good: bool) linksection(".iram1.esp154") wire.Reception {
        const frame = if (self.frame) |*frame| frame else return .{};
        if (!crc_good) return .{};
        if (filter.promiscuous) return .{ .deliver = true };
        if (self.parse != .parsed) return .{};
        const ack = owed(&self.facts, frame.bytes.ptr, filter);
        return .{ .deliver = ack != .none or delivers(&self.facts, frame.bytes.ptr, filter), .ack = ack };
    }
};

/// The stages of the step, for an executor that times them (`mark_ack`).
pub const Mark = enum { admitted, parsed, built, sealed, notified };

inline fn mark(state: anytype, executor: anytype, comptime point: Mark) void {
    if (@hasDecl(@TypeOf(executor.*), "mark_ack")) executor.mark_ack(state, point);
}

/// Whether the settlement of this sample would find nothing but an ACK to send.
inline fn admitted(state: anytype, executor: anytype, evidence: anytype) bool {
    const bits = evidence.bits;
    if (!bits.rx_end or !evidence.rx_dma_finished or !evidence.crc_good or bits.our_ack) return false;
    if (evidence.arm != state.arm or (state.phase != .R and state.phase != .B)) return false;
    const data = if (state.data) |*data| data else return false;
    if (evidence.failure != null or executor.clock_fault) return false;
    // A new SFD after an observed one can straddle END.
    if (bits.rx_sfd and data.sfd != null) return false;
    // An RX_RESTART whose receiver is quiet follows this END.
    if (bits.rx_abort and (evidence.rx_reason != abort.rx_restart or evidence.rx_receiving)) return false;
    // Coexistence reasons that no R or B arm can raise.
    if (@hasDecl(@TypeOf(executor.*), "coex_recovery") and @TypeOf(executor.*).coex_recovery and
        bits.tx_abort and (evidence.tx_reason == 7 or evidence.tx_reason == 18)) return false;
    return !state.arm_settings().filter.promiscuous;
}

inline fn foreign_pan(facts: *const Facts, filter: *const wire.Filter) bool {
    return facts.destination_pan != absent and facts.destination_pan != filter.pan and facts.destination_pan != 0xffff;
}

/// Whether the frame's destination address is this device's own.
inline fn is_own(facts: *const Facts, frame: [*]const u8, filter: *const wire.Filter) bool {
    const destination = Address.read(frame + facts.destination, facts.destination_len);
    return switch (destination.len) {
        2 => filter.short < 0xfffe and destination.low == filter.short,
        8 => destination.low == words.load(filter.extended[0..4]) and destination.high == words.load(filter.extended[4..8]),
        else => false,
    };
}

/// The filter of `wire.receive`.
pub inline fn delivers(facts: *const Facts, frame: [*]const u8, filter: *const wire.Filter) bool {
    const kind = facts.kind();
    if (kind == 2) return false;
    const unaddressed = facts.destination_len == 0;
    if (kind == 0 and facts.version() < 2) return unaddressed and facts.source_pan != absent and
        (filter.pan == 0xffff or facts.source_pan == filter.pan or filter.accept_unaddressed);
    if (filter.accept_unaddressed and (unaddressed or kind == 0))
        return !foreign_pan(facts, filter) or (kind == 0 and filter.pan == 0xffff);
    if (unaddressed) {
        const pan = if (facts.source_pan != absent) facts.source_pan else facts.destination_pan;
        return if (kind == 0)
            filter.pan == 0xffff or pan == filter.pan
        else
            filter.coordinator and pan == filter.pan;
    }
    if (foreign_pan(facts, filter)) return false;
    if (facts.destination_len == 2 and half(frame + facts.destination) == 0xffff) return true;
    return is_own(facts, frame, filter);
}

/// The ACK rule of `wire.receive`.
pub inline fn owed(facts: *const Facts, frame: [*]const u8, filter: *const wire.Filter) wire.Ack {
    const kind = facts.kind();
    if (facts.fcf0 & 0x20 == 0 or (kind != 1 and kind != 3)) return .none;
    if (foreign_pan(facts, filter) or !is_own(facts, frame, filter)) return .none;
    // An ACK names its frame by the sequence number or the source.
    if (facts.sequence == absent and facts.source_len == 0) return .none;
    return if (facts.version() < 2) .legacy else .enhanced;
}

inline fn matches(settings: anytype, source: Address) bool {
    if (source.len == 8) return settings.extended.find(source) != null;
    if (source.len == 2) for (&settings.short) |*entry| {
        if (entry.*) |short| if (short == source.low) return true;
    };
    return false;
}

/// Whether software can still answer an END no older than `date`. The clock
/// read is the last act before that answer.
inline fn on_time(executor: anytype, date: Ticks) bool {
    const now = executor.ack_clock() orelse return false;
    return now -% date <= budget;
}

/// The ACK step (esp-openthread.md proposal 17). It runs before anything else
/// of the settlement, writes no action and changes no state of the reducer but
/// the ACK's buffer and the counter of its key.
pub noinline fn answer(state: anytype, executor: anytype, evidence: anytype, out: *Answer) linksection(".iram1.esp154") void {
    if (!admitted(state, executor, evidence)) return;
    mark(state, executor, .admitted);
    out.read(&state.rx_dma);
    mark(state, executor, .parsed);
    if (out.parse != .parsed) return;
    const frame = &out.frame.?;
    const facts = &out.facts;
    const settings = state.arm_settings();
    const ack = owed(facts, frame.bytes.ptr, &settings.filter);
    if (ack == .none) return;
    // A busy buffer is a fault, which the settlement raises.
    if (ack == .enhanced and state.own_ack_dma_live) return;
    const source = Address.read(frame.bytes.ptr + facts.source, facts.source_len);
    const pending = facts.polls(frame.bytes.ptr) and (!settings.match_enabled or matches(settings, source));
    if (ack == .legacy) {
        // The MAC sends this one by itself. Software only owes its pending bit.
        if (!on_time(executor, evidence.extended.date)) return;
        executor.write_ack_pending(pending, facts.sequence);
        out.pending = pending;
        return;
    }
    out.pending = pending;
    out.outcome = .unanswered;
    if (state.ack_cut(evidence.now)) return;
    const shared = &state.extension().security;
    const level = facts.level;
    const key = if (level != 0) key: {
        if (level & 3 == 0 or facts.key_mode != 1) return;
        break :key shared.keys.lookup(@intCast(facts.key_index)) orelse return;
    } else null;
    const counter = if (key) |slot| slot.available() orelse return else 0;
    const buffer = &state.outgoing_ack;
    const header_len = build(buffer, facts, source, &state.extension().peers, shared, &.{
        .pending = pending,
        .counter = counter,
        .reference_us = evidence.now +% ack_reference_us,
        .lqi = frame.lqi,
        .rssi = rx_metrics.rssi(is_h2, frame.rssi, executor.rssi_offset),
        .sensitivity = state.sensitivity_dbm,
    });
    const phr = close(buffer, header_len, level);
    out.outcome = .withheld;
    mark(state, executor, .built);
    if (key) |slot| {
        _ = @call(.always_inline, keys.Key.take, .{slot});
        out.counter = counter;
        out.key_index = @intCast(facts.key_index);
        const extended = &settings.filter.extended;
        if (level >= 5) {
            out.seal = .engine;
            if (!executor.program_security(&slot.bytes, extended.*, @intCast(header_len))) return;
        } else {
            out.seal = .mic;
            const cipher = executor.load_ack_cipher(&slot.bytes);
            // Whatever ends the step, and the notify, precede the wipe.
            defer cipher.deinit_resident();
            authenticate(cipher, buffer, extended, counter, level, header_len) catch return;
            if (!executor.security_disabled()) return;
            return finish(state, executor, buffer, phr, evidence, out);
        }
    } else if (!executor.security_disabled()) return;
    finish(state, executor, buffer, phr, evidence, out);
}

inline fn finish(state: anytype, executor: anytype, buffer: *align(4) [128]u8, phr: u32, evidence: anytype, out: *Answer) void {
    buffer[phr_at] = @truncate(phr);
    executor.hand_over_ack(&buffer[phr_at], evidence.bits);
    out.cleared = true;
    mark(state, executor, .sealed);
    if (!on_time(executor, evidence.extended.date)) return;
    executor.notify_ack(out.facts.sequence);
    out.outcome = .notified;
    mark(state, executor, .notified);
}

const max_frame_len = 125;

/// Stands for a field that the frame leaves out, or an entry that is empty.
pub const absent: u32 = 0x10000;

/// Where the fields of a received frame lie, from its first header octet. No
/// field is copied but the short ones that every user compares.
pub const Facts = struct {
    fcf0: u32,
    fcf1: u32,
    sequence: u32,
    destination_pan: u32,
    /// Includes a PAN that the frame shares with its destination.
    source_pan: u32,
    destination: u32,
    destination_len: u32,
    source: u32,
    source_len: u32,
    /// 0 without security.
    level: u32,
    key_mode: u32,
    /// The last octet of the key identifier, for a key mode that has one.
    key_index: u32,
    /// After the header IEs, the payload IEs, and the clear command
    /// identifier of a secured legacy command.
    payload: u32,
    /// The end of the payload, where the MIC begins.
    end: u32,

    pub inline fn version(self: *const Facts) u32 {
        return self.fcf1 >> 4 & 3;
    }

    inline fn kind(self: *const Facts) u32 {
        return self.fcf0 & 7;
    }

    pub fn sequence_number(self: *const Facts) ?u8 {
        return if (self.sequence == absent) null else @intCast(self.sequence);
    }

    /// `wire.possible_data_request` of the frame.
    pub inline fn polls(self: *const Facts, frame: [*]const u8) bool {
        if (self.kind() != 3) return false;
        // The parse refuses a command without an identifier.
        if (self.level != 0 and self.version() < 2) return frame[self.payload - 1] == 4;
        return self.level >= 4 or frame[self.payload] == 4;
    }
};

inline fn half(bytes: [*]const u8) u32 {
    return bytes[0] | @as(u32, bytes[1]) << 8;
}

inline fn address_len(mode: u32) u32 {
    return if (mode == 3) 8 else if (mode == 2) 2 else 0;
}

inline fn mic_len(level: u32) u32 {
    return if (level & 3 == 0) 0 else @as(u32, 2) << @intCast(level & 3);
}

/// The grammar of `wire.parse`, by offsets. False for a frame it refuses,
/// which leaves `facts` undefined.
pub noinline fn parse(frame: [*]const u8, len: u32, facts: *Facts) linksection(".iram1.esp154") bool {
    if (len < 2 or len > max_frame_len) return false;
    const fcf0: u32 = frame[0];
    const fcf1: u32 = frame[1];
    facts.fcf0 = fcf0;
    facts.fcf1 = fcf1;
    const version = fcf1 >> 4 & 3;
    if (version == 3 or fcf0 & 0x80 != 0 or fcf0 & 7 > 3) return false;
    const dst = fcf1 >> 2 & 3;
    const src = fcf1 >> 6;
    if (dst == 1 or src == 1) return false;
    const compressed = fcf0 & 0x40 != 0;
    const secured = fcf0 & 8 != 0;
    var dst_pan: bool = undefined;
    var src_pan: bool = undefined;
    if (version == 2) {
        const both_extended = src == 3 and dst == 3;
        dst_pan = if (dst == 0) src == 0 and compressed else !((src == 0 or both_extended) and compressed);
        src_pan = src != 0 and !compressed and !both_extended;
    } else {
        if (version == 0 and secured) return false;
        if (fcf1 & 3 != 0 or (compressed and (dst == 0 or src == 0))) return false;
        dst_pan = dst != 0;
        src_pan = src != 0 and !compressed;
    }
    const numbered = fcf1 & 1 == 0;
    facts.destination_len = address_len(dst);
    facts.source_len = address_len(src);
    var at: u32 = 2;
    if (at + @intFromBool(numbered) + @as(u32, 2) * @intFromBool(dst_pan) + @as(u32, 2) * @intFromBool(src_pan) +
        facts.destination_len + facts.source_len > len) return false;
    facts.sequence = absent;
    if (numbered) {
        facts.sequence = frame[at];
        at += 1;
    }
    facts.destination_pan = absent;
    if (dst_pan) {
        facts.destination_pan = half(frame + at);
        at += 2;
    }
    facts.destination = at;
    at += facts.destination_len;
    facts.source_pan = facts.destination_pan;
    if (src_pan) {
        facts.source_pan = half(frame + at);
        at += 2;
    }
    facts.source = at;
    at += facts.source_len;
    facts.level = 0;
    var end = len;
    if (secured) {
        if (len - at < 5) return false;
        const control: u32 = frame[at];
        const level = control & 7;
        if (control & 0xe0 != 0 or level == 0) return false;
        if (version < 2 and fcf0 & 7 == 0 and level >= 4) return false;
        facts.level = level;
        facts.key_mode = control >> 3;
        at += switch (facts.key_mode) {
            0 => 5,
            1 => 6,
            2 => 10,
            else => 14,
        };
        const clear_command = @intFromBool(version < 2 and fcf0 & 7 == 3);
        const mic = mic_len(level);
        if (at + clear_command + mic > len) return false;
        facts.key_index = frame[at - 1];
        at += clear_command;
        end = len - mic;
    }
    if (fcf1 & 2 != 0) {
        at = skip_ies(frame, at, end, facts.level) orelse return false;
    }
    facts.payload = at;
    facts.end = end;
    return fcf0 & 7 != 3 or at != end or (version < 2 and secured);
}

/// The header IE list and, in a frame whose payload is clear, the payload IE
/// list that Header Termination 1 announces.
inline fn skip_ies(frame: [*]const u8, start: u32, end: u32, level: u32) ?u32 {
    var at = start;
    while (true) {
        // A list can end with the frame, without a terminator.
        if (at == end and at != start) return at;
        if (end - at < 2) return null;
        const descriptor = half(frame + at);
        if (descriptor & 0x8000 != 0) return null;
        const id = descriptor >> 7;
        const len = descriptor & 0x7f;
        at += 2;
        if (id == 0x7e or id == 0x7f) {
            if (len != 0) return null;
            if (id == 0x7f or level >= 4) return at;
            break;
        }
        if (len > end - at) return null;
        at += len;
    }
    while (true) {
        if (end - at < 2) return null;
        const descriptor = half(frame + at);
        const len = descriptor & 0x7ff;
        at += 2;
        if (descriptor & 0x8000 == 0 or len > end - at) return null;
        if (descriptor >> 11 & 0xf == 0xf) return if (len == 0) at else null;
        at += len;
    }
}

/// An address as the words that a match compares.
pub const Address = struct {
    len: u32 = 0,
    low: u32 = 0,
    high: u32 = 0,

    pub inline fn read(bytes: [*]const u8, len: u32) Address {
        if (len == 2) return .{ .len = 2, .low = half(bytes) };
        if (len == 8) return .{ .len = 8, .low = words.load(bytes[0..4]), .high = words.load(bytes[4..8]) };
        return .{};
    }
};

/// Extended addresses in words, with a bit for each entry that holds one. An
/// empty entry matches nothing, an all-zero address included.
pub const Extended = struct {
    entries: [16][2]u32 = @splat(@splat(0)),
    valid: u32 = 0,

    pub fn set(self: *Extended, index: usize, address: ?*const [8]u8) linksection(".iram1.esp154") void {
        const bit = @as(u32, 1) << @intCast(index);
        if (address) |bytes| {
            self.entries[index] = .{ words.load(bytes[0..4]), words.load(bytes[4..8]) };
            self.valid |= bit;
        } else {
            self.entries[index] = @splat(0);
            self.valid &= ~bit;
        }
    }

    /// A setter's add or remove.
    pub fn update(self: *Extended, address: *const [8]u8, add: bool) linksection(".iram1.esp154") Radio.Error!void {
        const found = self.find(.read(address, 8));
        if (!add) return self.set(found orelse return error.NotFound, null);
        if (found != null) return;
        const vacant = @ctz(~self.valid);
        if (vacant >= self.entries.len) return error.NoSpace;
        self.set(vacant, address);
    }

    pub fn addresses(self: *const Extended) [16]?[8]u8 {
        var out: [16]?[8]u8 = @splat(null);
        for (&out, &self.entries, 0..) |*address, *entry, i| if (self.valid >> @intCast(i) & 1 != 0) {
            address.* = @bitCast([2]u32{ std.mem.nativeToLittle(u32, entry[0]), std.mem.nativeToLittle(u32, entry[1]) });
        };
        return out;
    }

    pub inline fn find(self: *const Extended, address: Address) ?u32 {
        // Unrolled: the step looks through two such tables.
        inline for (0..self.entries.len) |i| {
            const entry = &self.entries[i];
            if (entry[0] == address.low and entry[1] == address.high and self.valid >> i & 1 != 0) return i;
        }
        return null;
    }
};

/// The addresses of the CSL and probing peers in `keys.State`, rebuilt by the
/// setters that change them.
pub const Peers = struct {
    csl_short: u32 = absent,
    csl: [2]u32 = @splat(0),
    probe_shorts: [16]u32 = @splat(absent),
    probes: Extended = .{},

    inline fn short_word(short: u16) u32 {
        // As `codec.frame.peer_matches`: these two name no device.
        return if (short < 0xfffe) short else absent;
    }

    pub fn rebuild(self: *Peers, shared: *const keys.State) linksection(".iram1.esp154") void {
        self.* = .{};
        if (shared.csl) |*csl| {
            self.csl_short = short_word(csl.peer.short);
            self.csl = .{ words.load(csl.peer.extended[0..4]), words.load(csl.peer.extended[4..8]) };
        }
        for (&shared.probes, &self.probe_shorts, 0..) |*entry, *short, i| if (entry.*) |*probe| {
            short.* = short_word(probe.peer.short);
            self.probes.set(i, &probe.peer.extended);
        };
    }

    /// Whether the CSL peer sent a frame from `source`. Only with CSL on.
    inline fn is_csl_peer(self: *const Peers, source: Address) bool {
        return if (source.len == 2)
            source.low == self.csl_short
        else
            source.len == 8 and source.low == self.csl[0] and source.high == self.csl[1];
    }

    inline fn probe_of(self: *const Peers, source: Address) ?u32 {
        if (source.len == 8) return self.probes.find(source);
        if (source.len == 2) for (&self.probe_shorts, 0..) |short, i| {
            if (short == source.low) return @intCast(i);
        };
        return null;
    }
};

/// The ACK's DMA buffer. The two octets before the header hold the length that
/// CCM* authenticates ahead of it. The second becomes the PHR once the MIC is
/// written, so the MIC reads the frame by whole words where it lies.
pub const phr_at = 1;
const header_at = 2;
const fcs_len = 2;

/// The longest header: every address and IE field that an ACK can carry.
pub const max_header_len = 2 + 1 + 2 + 8 + 6 + 6 + 8 + 2;
comptime {
    if (max_header_len + 16 > codec.frame.max_ack_frame_len) @compileError("an ACK can outgrow the longest that the launch rule and the watchdog count");
}

/// What the header of an ACK says besides its request.
pub const Reply = struct {
    pending: bool,
    counter: u32,
    /// The first octet of the ACK's header on air.
    reference_us: u64,
    lqi: u8,
    /// Calibrated.
    rssi: i8,
    sensitivity: i8,
};

/// The header of an ESP enhanced ACK, as `codec.ack.build_with_correlation`
/// builds it, straight into the DMA buffer. Returns its length.
pub inline fn build(buffer: *align(4) [128]u8, facts: *const Facts, source: Address, peers: *const Peers, shared: *const keys.State, reply: *const Reply) u32 {
    const out: [*]u8 = buffer[header_at..];
    const addressed = source.len != 0;
    var at: u32 = 2;
    if (facts.sequence != absent) {
        out[at] = @truncate(facts.sequence);
        at += 1;
    }
    if (addressed and facts.source_pan != absent) {
        store_half(out + at, facts.source_pan);
        at += 2;
    }
    if (source.len == 2) {
        store_half(out + at, source.low);
        at += 2;
    } else if (addressed) {
        words.store(out[at..][0..4], source.low);
        words.store(out[at + 4 ..][0..4], source.high);
        at += 8;
    }
    if (facts.level != 0) {
        out[at] = @truncate(8 | facts.level);
        words.store(out[at + 1 ..][0..4], reply.counter);
        out[at + 5] = @truncate(facts.key_index);
        at += 6;
    }
    const ies = at;
    if (shared.csl) |*csl| if (peers.is_csl_peer(source)) {
        if (codec.ack.csl_phase(csl.period, reply.reference_us, shared.sample_us)) |phase| {
            store_half(out + at, codec.frame.csl_ie_id << 7 | 4);
            store_half(out + at + 2, phase);
            store_half(out + at + 4, csl.period);
            at += 6;
        }
    };
    if (peers.probe_of(source)) |index| if (shared.probes[index]) |*probe| {
        const start = at;
        // Thread OUI, then subtype 0.
        words.store(out[start + 2 ..][0..4], 0xeab89b);
        at += 6;
        if (probe.metrics.lqi) {
            out[at] = reply.lqi;
            at += 1;
        }
        if (probe.metrics.link_margin) {
            out[at] = scale_metric(@as(i32, reply.rssi) - reply.sensitivity);
            at += 1;
        }
        if (probe.metrics.rssi) {
            out[at] = scale_metric(@as(i32, reply.rssi) + 130);
            at += 1;
        }
        store_half(out + start, at - start - 2);
    };
    const has_ies = at != ies;
    if (has_ies) {
        // Header Termination 2, with no payload IE list.
        store_half(out + at, 0x3f80);
        at += 2;
    }
    out[0] = @truncate(2 | (facts.fcf0 & 8) | @as(u32, @intFromBool(reply.pending)) << 4 |
        @as(u32, @intFromBool(addressed and facts.source_pan == absent)) << 6);
    out[1] = @truncate(0x20 | @as(u32, if (source.len == 8) 3 else if (addressed) 2 else 0) << 2 |
        @as(u32, @intFromBool(has_ies)) << 1 | @intFromBool(facts.sequence == absent));
    return at;
}

inline fn store_half(out: [*]u8, value: u32) void {
    out[0] = @truncate(value);
    out[1] = @truncate(value >> 8);
}

inline fn scale_metric(value: i32) u8 {
    const clamped: u32 = @intCast(@min(@max(value, 0), 130));
    return @intCast((clamped * 255 + 65) / 130);
}

/// Everything after the header but the PHR: zeros for a MIC that the engine
/// writes and for the FCS. Returns the PHR.
pub inline fn close(buffer: *align(4) [128]u8, header_len: u32, level: u32) u32 {
    const tail: [*]u8 = buffer[header_at + header_len ..].ptr;
    var at: u32 = 0;
    const mic = mic_len(level);
    if (level >= 4) while (at != mic) : (at += 4) words.store(tail[at..][0..4], 0);
    store_half(tail + mic, 0);
    return header_len + mic + fcs_len;
}

/// The CCM* MIC of levels 1-3 over the header in the buffer, written after it.
/// `cipher.encrypt` transforms a block of words in place, first octet least
/// significant. An error leaves the MIC unwritten.
pub inline fn authenticate(cipher: anytype, buffer: *align(4) [128]u8, extended: *const [8]u8, counter: u32, level: u32, header_len: u32) !void {
    const mic = mic_len(level);
    const out: [*]u8 = buffer[header_at + header_len ..].ptr;
    const blocks_end = (header_at + header_len + 15) & ~@as(u32, 15);
    // The MIC is written over this padding.
    for (buffer[header_at + header_len .. blocks_end]) |*octet| octet.* = 0;
    // The authenticated length, most significant octet first.
    buffer[0] = 0;
    buffer[1] = @truncate(header_len);
    // Two length octets (L = 2), then the nonce: the sender's address and the
    // counter, most significant octet first, and the level.
    const counter_be = @byteSwap(counter);
    const nonce = [4]u32{
        1 | @as(u32, extended[7]) << 8 | @as(u32, extended[6]) << 16 | @as(u32, extended[5]) << 24,
        @byteSwap(words.load(extended[1..5])),
        extended[0] | counter_be << 8,
        counter_be >> 24 | level << 8,
    };
    var state = nonce;
    state[0] |= 1 << 6 | (mic - 2) / 2 << 3;
    try cipher.encrypt(&state);
    const data: [*]const u32 = @ptrCast(buffer);
    var at: u32 = 0;
    while (at != blocks_end / 4) : (at += 4) {
        inline for (&state, 0..) |*word, i| word.* ^= std.mem.littleToNative(u32, data[at + i]);
        try cipher.encrypt(&state);
    }
    var mask = nonce;
    try cipher.encrypt(&mask);
    words.store(out[0..4], state[0] ^ mask[0]);
    if (mic > 4) words.store(out[4..8], state[1] ^ mask[1]);
    if (mic > 8) {
        words.store(out[8..12], state[2] ^ mask[2]);
        words.store(out[12..16], state[3] ^ mask[3]);
    }
}
