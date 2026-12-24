//! Deterministic 2.4 GHz radio model. Keep the Medium stationary after adding radios.
//! Advance medium time independently of draining any radio's events. The medium
//! resolves PHY boundaries on its microsecond grid. Per-radio time is derived
//! from that same grid, including on a power cut.
const std = @import("std");
const drivers = @import("microzig").drivers;
pub const Radio = drivers.base.IEEE802154_Radio;
const ClockDevice = drivers.base.ClockDevice;
const frame = drivers.ieee802154.frame;
const ack = drivers.ieee802154.ack;
const ccm = drivers.ieee802154.ccm;

// PHY and MAC timing from docs/design/ieee802154.md and ieee802154-enhanced.md.
pub const octet_us = 32;
pub const shr_us = 5 * octet_us;
pub const cca_us = 128;
pub const turnaround_us = 192;
pub const ack_wait_us = 864;
pub const backoff_slot_us = 320;
pub const poll_window_us = 100_000;
const max_radios = 16;
const noise_floor = -105;
const sensitivity = -100;
const max_retries = 7;
const max_backoffs = 5;
const rx_queue_limit = 32;

const Packet = struct {
    storage: [Radio.max_frame_len]u8 = @splat(0),
    len: u8 = 0,

    fn copy(input: []const u8) Packet {
        var packet: Packet = .{ .len = @intCast(input.len) };
        @memcpy(packet.storage[0..input.len], input);
        return packet;
    }

    pub fn bytes(self: *const Packet) []const u8 {
        return self.storage[0..self.len];
    }
};

pub const AirFrame = struct {
    sender: usize,
    lifetime: usize,
    extended: [8]u8,
    channel: u8,
    power: i8,
    start_us: u64,
    sfd_us: u64,
    end_us: u64,
    packet: Packet,
    fcs: [2]u8,
    automatic_ack: bool,
    data_poll: bool,
    timed_tx: bool,
    dropped: bool = false,
    interrupted: bool = false,
    reached_sfd: bool = false,
    security_requested: bool,
    fresh_counter: bool,
    security: ?Security,
    collisions: std.StaticBitSet(max_radios) = .empty,

    pub fn bytes(self: *const AirFrame) []const u8 {
        return self.packet.bytes();
    }

    pub const Security = struct {
        // A caller may supply an already-secured frame using a key unknown to the radio.
        key: ?[16]u8,
        counter: u32,
        key_index: ?u8,
        nonce_address: ?[8]u8 = null,
    };
};

pub const Link = struct {
    hears: bool = true,
    /// Received power for a transmitter configured at 0 dBm.
    rssi: i8 = -45,
};

pub const Clock = struct {
    offset_us: u64 = 0,
    /// Positive values run fast. Keep the configured oscillator within ±255 ppm.
    ppm: i16 = 0,

    fn rate(self: Clock) i128 {
        return 1_000_000 + @as(i128, self.ppm);
    }

    fn at(self: Clock, time: u64) u64 {
        return @intCast(@min(std.math.maxInt(u64), @as(i128, self.offset_us) +
            @divFloor(@as(i128, time) * self.rate(), 1_000_000)));
    }

    fn medium_time(self: Clock, time: u64) u64 {
        const scaled = @as(i128, time -| self.offset_us) * 1_000_000;
        return @intCast(@min(std.math.maxInt(u64), @divFloor(scaled + self.rate() - 1, self.rate())));
    }
};

pub const Medium = struct {
    allocator: std.mem.Allocator,
    random: std.Random.DefaultPrng,
    now_us: u64 = 0,
    radios: [max_radios]SimRadio = undefined,
    count: usize = 0,
    links: [max_radios][max_radios]Link = @splat(@splat(.{})),
    air: std.ArrayList(AirFrame) = .empty,
    drop: ?Drop = null,
    bad_fcs: ?Drop = null,

    pub const Predicate = *const fn (?*anyopaque, *const AirFrame) bool;
    const Drop = struct { remaining: usize, matches: Predicate, context: ?*anyopaque };

    pub fn init(allocator: std.mem.Allocator, seed: u64) Medium {
        return .{ .allocator = allocator, .random = .init(seed) };
    }

    pub fn deinit(self: *Medium) void {
        self.air.deinit(self.allocator);
    }

    pub fn add_radio(self: *Medium, oscillator: Clock) *SimRadio {
        std.debug.assert(self.count < max_radios);
        std.debug.assert(@abs(oscillator.ppm) <= 255);
        const id = self.count;
        self.count += 1;
        const radio = &self.radios[id];
        radio.* = .{ .medium = self, .id = id, .oscillator = oscillator };
        return radio;
    }

    pub fn set_link(self: *Medium, from: *const SimRadio, to: *const SimRadio, link: Link) void {
        std.debug.assert(from.medium == self and to.medium == self);
        self.links[from.id][to.id] = link;
    }

    /// Drop delivery without removing the waveform from CCA or collision detection.
    pub fn drop_next(self: *Medium, count: usize, matches: Predicate, context: ?*anyopaque) void {
        self.drop = .{ .remaining = count, .matches = matches, .context = context };
    }

    pub fn corrupt_next_fcs(self: *Medium, count: usize, matches: Predicate, context: ?*anyopaque) void {
        self.bad_fcs = .{ .remaining = count, .matches = matches, .context = context };
    }

    fn take_rule(rule: *?Drop, record: *const AirFrame) bool {
        const entry = if (rule.*) |*value| value else return false;
        if (entry.remaining == 0 or !entry.matches(entry.context, record)) return false;
        entry.remaining -= 1;
        return true;
    }

    /// The view is valid until the next frame starts on air.
    pub fn frames(self: *const Medium) []const AirFrame {
        return self.air.items;
    }

    pub const AuditError = error{ Plaintext, CounterReuse, UnknownKey, UnknownCounter };

    /// Audit offload and nonce use for the entire run, including earlier radio lifetimes.
    /// A resolver supplies the actual key for externally secured frames when provided.
    /// Without one, use the key installed at launch under the frame's key index.
    pub fn audit_security(
        self: *const Medium,
        options: struct {
            resolve_key: ?*const fn (*const AirFrame) ?[16]u8 = null,
            verify_all: bool = false,
        },
    ) (AuditError || std.mem.Allocator.Error)!void {
        const NonceKey = struct { extended: [8]u8, key: [16]u8, counter: u32 };
        var seen: std.AutoHashMap(NonceKey, *const AirFrame) = .init(self.allocator);
        defer seen.deinit();
        for (self.frames()) |*record| {
            const security = record.security orelse {
                if (record.security_requested) return error.Plaintext;
                if (record.bytes()[0] & 8 != 0) return error.UnknownCounter;
                continue;
            };
            const key = (if (!record.security_requested and options.resolve_key != null)
                options.resolve_key.?(record)
            else
                security.key) orelse return error.UnknownKey;
            const nonce_address = security.nonce_address orelse record.extended;
            if (record.security_requested or options.verify_all)
                try verify_security(record, nonce_address, key, security.counter);
            const entry = try seen.getOrPut(.{ .extended = nonce_address, .key = key, .counter = security.counter });
            if (!entry.found_existing) {
                entry.value_ptr.* = record;
            } else if (record.fresh_counter or entry.value_ptr.*.sender != record.sender or
                entry.value_ptr.*.lifetime != record.lifetime or
                !std.mem.eql(u8, entry.value_ptr.*.bytes(), record.bytes()))
            {
                return error.CounterReuse;
            }
        }
    }

    fn verify_security(record: *const AirFrame, nonce_address: [8]u8, key: [16]u8, counter: u32) AuditError!void {
        const header = frame.parse(record.bytes()) catch return error.Plaintext;
        const aux = header.security orelse return error.Plaintext;
        if (aux.counter != counter or ccm.mic_len(aux.level) == 0) return error.Plaintext;
        // CCM* encrypts and decrypts with the same CTR stream. Open the payload,
        // then reseal it to verify the captured MIC against the recovered bytes.
        var opened = record.packet;
        SimRadio.seal(&opened, header, nonce_address, key, counter) catch return error.Plaintext;
        SimRadio.seal(&opened, header, nonce_address, key, counter) catch return error.Plaintext;
        if (!std.mem.eql(u8, opened.bytes(), record.bytes())) return error.Plaintext;
    }

    pub fn advance(self: *Medium, elapsed_us: u64) void {
        self.run_until(self.now_us +| elapsed_us);
    }

    pub fn run_until(self: *Medium, target_us: u64) void {
        std.debug.assert(target_us >= self.now_us);
        while (true) {
            const deadline = self.next_deadline() orelse break;
            if (deadline > target_us) break;
            self.elapse(deadline);
            self.settle();
        }
        self.elapse(target_us);
    }

    /// Next PHY or radio deadline, for a host loop also considering its stack alarms.
    pub fn next_deadline(self: *Medium) ?u64 {
        var next: ?u64 = null;
        for (self.radios[0..self.count]) |*radio| {
            if (radio.on_air) |index| {
                const record = &self.air.items[index];
                if (self.now_us < record.sfd_us) soonest(&next, record.sfd_us);
                soonest(&next, record.end_us);
            }
            if (radio.tx) |tx| {
                switch (tx.phase) {
                    .backoff, .assess, .launch, .timed => soonest(&next, tx.due),
                    .waiting_ack => if (radio.owned == null) {
                        soonest(&next, tx.due);
                    },
                    .backoff_exhausted => if (!radio.rx_busy()) {
                        soonest(&next, self.now_us);
                    },
                    .on_air => {},
                }
            }
            if (radio.auto_ack) |reply| {
                if (radio.on_air == null) soonest(&next, reply.start);
            }
            if (radio.measurement) |measurement| soonest(&next, measurement.end);
            if (radio.response) |window| soonest(&next, window.end);
            if (radio.window) |window| soonest(&next, window.end);
            if (radio.next_window) |window| {
                if (window.start > self.now_us or radio.can_promote_window())
                    soonest(&next, @max(window.start, self.now_us));
            }
        }
        return next;
    }

    fn soonest(result: *?u64, time: u64) void {
        result.* = if (result.*) |previous| @min(previous, time) else time;
    }

    fn elapse(self: *Medium, time: u64) void {
        const elapsed = time - self.now_us;
        for (self.radios[0..self.count]) |*radio| {
            if (radio.tuned_channel() != null or radio.owned != null or radio.on_air != null or
                radio.auto_ack != null or radio.measurement != null or radio.is_assessing())
                radio.on_time_us += elapsed;
        }
        self.now_us = time;
    }

    fn settle(self: *Medium) void {
        const radios = self.radios[0..self.count];
        // Complete existing air activity before assessments decide at this tick.
        for (radios) |*radio| {
            const index = radio.on_air orelse continue;
            if (self.air.items[index].end_us == self.now_us) self.end_air(radio, index);
        }
        for (radios) |*radio| radio.update_windows();
        for (radios) |*radio| {
            const index = radio.on_air orelse continue;
            const record = &self.air.items[index];
            if (record.sfd_us == self.now_us and !record.reached_sfd) self.capture_sfd(radio, index);
        }
        // All CCA results use the same half-open observation interval. A new
        // transmission at the result tick cannot make another result busy.
        for (radios) |*radio| radio.step();
        for (radios) |*radio| radio.start_ready();
    }

    fn signal(self: *const Medium, record: *const AirFrame, receiver: usize) ?i8 {
        if (record.sender == receiver) return null;
        const link = self.links[record.sender][receiver];
        if (!link.hears) return null;
        return @intCast(std.math.clamp(@as(i16, link.rssi) + record.power, -128, 127));
    }

    fn rssi_on(self: *const Medium, receiver: usize, channel: u8) i8 {
        var peak: i8 = noise_floor;
        for (self.radios[0..self.count]) |*radio| {
            const index = radio.on_air orelse continue;
            const record = &self.air.items[index];
            if (record.channel == channel and self.now_us < record.end_us)
                peak = @max(peak, self.signal(record, receiver) orelse noise_floor);
        }
        return peak;
    }

    const Emission = struct {
        packet: Packet,
        channel: u8,
        power: i8,
        extended: [8]u8,
        automatic_ack: bool = false,
        data_poll: bool = false,
        timed_tx: bool = false,
        offload: bool = false,
        fresh_counter: bool = false,
        security: ?AirFrame.Security = null,
    };

    fn launch(self: *Medium, radio: *SimRadio, signal_frame: Emission) usize {
        const start = self.now_us;
        const channel = signal_frame.channel;
        const packet = signal_frame.packet;
        var record: AirFrame = .{
            .sender = radio.id,
            .lifetime = radio.lifetime,
            .extended = signal_frame.extended,
            .channel = channel,
            .power = signal_frame.power,
            .start_us = start,
            .sfd_us = start + shr_us,
            .end_us = SimRadio.air_end(start, packet.len),
            .packet = packet,
            .fcs = @bitCast(std.mem.nativeToLittle(u16, std.hash.crc.@"CRC-16/KERMIT".hash(packet.bytes()))),
            .automatic_ack = signal_frame.automatic_ack,
            .data_poll = signal_frame.data_poll,
            .timed_tx = signal_frame.timed_tx,
            .security_requested = signal_frame.offload,
            .fresh_counter = signal_frame.fresh_counter,
            .security = signal_frame.security,
        };
        record.dropped = take_rule(&self.drop, &record);
        if (take_rule(&self.bad_fcs, &record)) record.fcs[0] ^= 1;
        for (self.radios[0..self.count]) |*other| {
            if (other.on_air) |index| {
                const active = &self.air.items[index];
                if (active.channel == channel and active.end_us > start) {
                    for (0..self.count) |receiver| {
                        if ((self.signal(active, receiver) orelse noise_floor) < sensitivity or
                            (self.signal(&record, receiver) orelse noise_floor) < sensitivity) continue;
                        active.collisions.set(receiver);
                        record.collisions.set(receiver);
                    }
                }
            }
            const strength = self.signal(&record, other.id) orelse continue;
            other.observe_signal(channel, strength);
        }
        const index = self.air.items.len;
        self.air.append(self.allocator, record) catch @panic("out of memory recording simulated airtime");
        radio.on_air = index;
        return index;
    }

    fn capture_sfd(self: *Medium, sender: *SimRadio, index: usize) void {
        const record = &self.air.items[index];
        record.reached_sfd = true;
        if (!record.automatic_ack) sender.tx_started(record.sfd_us);
        if (record.dropped) return;
        for (self.radios[0..self.count]) |*receiver| {
            if (receiver.owned != null) continue;
            const listening = receiver.listening() orelse continue;
            if (listening.channel != record.channel) continue;
            const strength = self.signal(record, receiver.id) orelse continue;
            if (strength < sensitivity) continue;
            receiver.owned = .{
                .index = index,
                .rssi = strength,
                .timestamp = receiver.oscillator.at(record.sfd_us),
                .origin = listening.origin,
            };
        }
    }

    fn end_air(self: *Medium, sender: *SimRadio, index: usize) void {
        const record = &self.air.items[index];
        sender.on_air = null;
        if (record.automatic_ack) sender.finish_reply(true) else sender.end_attempt();
        for (self.radios[0..self.count]) |*receiver| {
            const owned = receiver.owned orelse continue;
            if (owned.index != index) continue;
            // An exactly due slot sees the owner that reached END at this tick.
            if (owned.origin == .backoff) {
                if (receiver.tx) |tx| {
                    if (tx.phase == .backoff and tx.due == self.now_us) receiver.charge_busy_slot();
                }
            }
            receiver.owned = null;
            receiver.end_reception(record, owned);
        }
    }

    fn interrupt_air(self: *Medium, index: usize) void {
        const record = &self.air.items[index];
        record.interrupted = true;
        record.end_us = self.now_us;
        for (self.radios[0..self.count]) |*receiver| {
            const owned = receiver.owned orelse continue;
            if (owned.index != index) continue;
            receiver.owned = null;
            if (owned.origin == .sender_ack) {
                receiver.retry_or_finish();
                continue;
            }
            receiver.push_rx_error(.fcs);
        }
    }
};

const RxOrigin = union(enum) { ordinary: ?u64, response, window, backoff, sender_ack };
const Listening = struct { channel: u8, origin: RxOrigin };
const Owned = struct { index: usize, rssi: i8, timestamp: u64, origin: RxOrigin };
const Window = struct { channel: u8, start: u64, end: u64 };
const Key = struct { bytes: [16]u8, counter: u32, mute: bool };
const Probe = struct { peer: Radio.Peer, metrics: Radio.LinkMetrics };
const Reply = struct {
    event: Rx,
    origin: RxOrigin,
    packet: Packet,
    start: u64,
    security: ?AirFrame.Security,
    power: i8,
    extended: [8]u8,
};
const Rx = struct {
    packet: Packet,
    info: Radio.RxFrame,
};
const Completion = struct {
    info: Radio.TxDone,
    header: Packet,
    ack: ?Rx,
};
const Queued = union(enum) {
    simple: Radio.Event,
    rx: Rx,
    tx_done: Completion,
};

const Tx = struct {
    input: Packet,
    channel: u8,
    power: i8,
    security: Radio.TxSecurity,
    csma: bool,
    max_backoffs: u8,
    max_retries: u8,
    timed: bool,
    missed: bool = false,
    receive_after: bool,
    preserve_pre_air_rx: bool,
    data_poll: bool,
    allow_poll_response: bool,
    phase: enum { timed, backoff, backoff_exhausted, assess, launch, on_air, waiting_ack } = .backoff,
    due: u64 = 0,
    busy: bool = false,
    backoffs: u8 = 0,
    attempts: u16 = 0,
    air_index: ?usize = null,
    last_sfd: u64 = 0,
    csl_field: ?usize,
};
const Measurement = struct {
    kind: enum { scan, cca },
    channel: u8,
    end: u64,
    peak: i8,
};

pub const SimRadio = struct {
    quarantined: bool = false,
    hold_tx_admission: bool = false,
    reject_tx_admission: bool = false,
    hold_scan_admission: bool = false,
    medium: *Medium,
    id: usize,
    lifetime: usize = 0,
    key_observer: ?struct {
        context: *anyopaque,
        installed: *const fn (*anyopaque) void,
    } = null,
    external_key: ?struct {
        context: *anyopaque,
        get: *const fn (*anyopaque, u8) ?ExternalKey,
    } = null,

    oscillator: Clock,
    on_time_us: u64 = 0,
    enabled: bool = false,
    idle_rx: bool = true,
    receive_channel: ?u8 = null,
    receive_request: ?u64 = null,
    fault_receive: ?FaultReceive = null,
    deferred_receive: ?u8 = null,
    receive_sequence: u64 = 0,
    response: ?Window = null,
    response_renewal: ?u64 = null,
    promoted_poll_request: ?u64 = null,
    window: ?Window = null,
    next_window: ?Window = null,
    on_air: ?usize = null,
    owned: ?Owned = null,
    tx: ?Tx = null,
    auto_ack: ?Reply = null,
    measurement: ?Measurement = null,
    filter: frame.Filter = .{ .pan = 0xffff, .short = 0xfffe, .extended = @splat(0) },
    bad_fcs: bool = false,
    power: i8 = 0,
    threshold: i8 = -75,
    match_enabled: bool = false,
    sources: [32]?Radio.Address = @splat(null),
    source_limit_per_kind: usize = 32,
    fault_on_source_add: bool = false,
    on_clock_accuracy: ?Radio.Notify = null,
    /// Each timed SFD lands this many local microseconds after `tx_at_us`,
    /// and `tx_at_lateness_us` declares it.
    tx_at_lateness_us: u16 = 0,
    /// `transmit` misses a time closer than this many local microseconds, and
    /// `tx_at_lead_us` declares it.
    tx_at_lead_us: u16 = 0,
    keys: [3]Key = undefined,
    key_index: u8 = 0,
    csl: ?Radio.Csl = null,
    csl_sample: u64 = 0,
    probing: [16]?Probe = @splat(null),
    notify: ?Radio.Notify = null,
    fault: ?Radio.Fault = null,
    consumer_paused: bool = false,
    queue: [rx_queue_limit + max_retries + 5]Queued = undefined,
    head: usize = 0,
    queued: usize = 0,
    rx_queued: usize = 0,
    overrun: bool = false,
    unread_tx: bool = false,
    unread_measurement: ?enum { scan, cca } = null,
    polled: Queued = undefined,

    pub const ExternalKey = struct {
        key: [16]u8,
        nonce_address: ?[8]u8 = null,
    };

    pub fn radio(self: *SimRadio) Radio {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn clock_device(self: *SimRadio) ClockDevice {
        return .{ .ptr = self, .vtable = &.{
            .get_time_since_boot = clock_now,
            .sleep = clock_sleep,
        } };
    }

    fn clock_now(ptr: *anyopaque) drivers.time.Absolute {
        return .from_us(now_us(ptr));
    }

    fn clock_sleep(ptr: *anyopaque, duration_us: u64) void {
        const self = from_ptr(ptr);
        self.medium.run_until(@max(self.medium.now_us, self.oscillator.medium_time(now_us(ptr) +| duration_us)));
    }

    /// Translate a deadline on this radio’s clock to the medium clock.
    pub fn medium_deadline(self: *const SimRadio, clock_us: u64) u64 {
        return self.oscillator.medium_time(clock_us);
    }

    /// Suppress foreground delivery while all hardware deadlines continue.
    pub fn pause_consumer(self: *SimRadio, paused: bool) void {
        const was_paused = self.consumer_paused;
        self.consumer_paused = paused;
        if (was_paused and !paused and self.has_events()) self.wake();
    }

    const FaultReceive = struct { channel: u8, from_poll: bool = false };

    fn receive_for_recovery(self: *const SimRadio) ?FaultReceive {
        if (self.deferred_receive) |channel| return .{ .channel = channel };
        if (self.response_renewal != null) return .{ .channel = self.response.?.channel, .from_poll = true };
        if (self.receive_request != null or self.idle_rx) {
            if (self.receive_channel) |channel| return .{
                .channel = channel,
                .from_poll = self.promoted_poll_request != null and self.promoted_poll_request == self.receive_request,
            };
        }
        return null;
    }

    pub fn is_quarantined(ptr: *anyopaque) bool {
        const self: *SimRadio = @ptrCast(@alignCast(ptr));
        return self.quarantined;
    }

    /// Faults disable the radio and leave saved results and MAC state available.
    pub fn inject_fault(self: *SimRadio, reason: Radio.FaultReason) void {
        const pending = self.has_events();
        if (self.fault) |*fault| {
            fault.count +|= 1;
        } else self.fault = .{ .reason = reason };
        self.fault_receive = self.receive_for_recovery();
        self.enabled = false;
        self.stop(true);
        if (!pending) self.wake();
    }

    /// Cut power immediately. The medium, oscillator configuration and air log survive.
    pub fn power_cut(self: *SimRadio) void {
        if (self.on_air) |index| self.medium.interrupt_air(index);
        self.* = .{
            .medium = self.medium,
            .id = self.id,
            .lifetime = self.lifetime + 1,
            .oscillator = self.oscillator,
            .on_time_us = self.on_time_us,
        };
    }

    fn from_ptr(ptr: *anyopaque) *SimRadio {
        return @ptrCast(@alignCast(ptr));
    }

    fn now_us(ptr: *anyopaque) u64 {
        const self = from_ptr(ptr);
        return self.oscillator.at(self.medium.now_us);
    }

    fn wake(self: *SimRadio) void {
        if (!self.consumer_paused) {
            if (self.notify) |notify| notify.call(notify.context);
        }
    }

    fn has_events(self: *const SimRadio) bool {
        return self.fault != null or self.queued != 0;
    }

    fn push(self: *SimRadio, event: Queued) void {
        const pending = self.has_events();
        std.debug.assert(self.queued < self.queue.len);
        self.queue[(self.head + self.queued) % self.queue.len] = event;
        self.queued += 1;
        if (!pending) self.wake();
    }

    fn push_overrun(self: *SimRadio) void {
        if (self.overrun) return;
        self.overrun = true;
        self.push(.{ .simple = .{ .rx_error = .overrun } });
    }

    fn push_rx_error(self: *SimRadio, reason: Radio.RxError) void {
        if (self.rx_queued == rx_queue_limit) return self.push_overrun();
        self.rx_queued += 1;
        self.push(.{ .simple = .{ .rx_error = reason } });
    }

    fn abort_owned(self: *SimRadio) void {
        const owned = self.owned orelse return;
        self.owned = null;
        if (owned.origin != .sender_ack) self.push_rx_error(.aborted);
    }

    fn rx_busy(self: *const SimRadio) bool {
        return self.owned != null or self.auto_ack != null;
    }

    pub fn tuned_channel(self: *const SimRadio) ?u8 {
        const rx = self.listening() orelse return null;
        return rx.channel;
    }

    fn listening(self: *const SimRadio) ?Listening {
        if (!self.enabled or self.on_air != null or self.auto_ack != null or self.measurement != null) return null;
        if (self.tx) |tx| {
            switch (tx.phase) {
                .waiting_ack => return if (self.medium.now_us < tx.due)
                    .{ .channel = tx.channel, .origin = .sender_ack }
                else
                    null,
                .assess, .launch, .on_air, .backoff_exhausted => return null,
                .backoff => return if (self.idle_rx) .{ .channel = tx.channel, .origin = .backoff } else null,
                .timed => {},
            }
        }
        if (self.response) |window| return .{ .channel = window.channel, .origin = .response };
        if (self.idle_rx or self.receive_request != null) {
            if (self.receive_channel) |channel| return .{ .channel = channel, .origin = .{ .ordinary = self.receive_request } };
        }
        return if (self.window) |window| .{ .channel = window.channel, .origin = .window } else null;
    }

    fn retire_response(self: *SimRadio) void {
        self.response = null;
        self.response_renewal = null;
    }

    fn promote_response(self: *SimRadio) void {
        if (self.response_renewal) |request| {
            self.receive_channel = self.response.?.channel;
            self.receive_request = request;
            self.promoted_poll_request = request;
        }
        self.retire_response();
    }

    fn can_promote_window(self: *const SimRadio) bool {
        return self.owned == null and self.auto_ack == null and
            !(self.tx != null and self.tx.?.phase == .timed);
    }

    fn update_windows(self: *SimRadio) void {
        const now = self.medium.now_us;
        if (self.response) |window| {
            if (now >= window.end) self.promote_response();
        }
        if (self.window) |window| {
            if (now >= window.end) self.window = null;
        }
        if (self.next_window) |next| {
            if (next.start <= now and self.can_promote_window()) {
                if (next.end > now) self.window = next;
                self.next_window = null;
            }
        }
    }

    fn is_assessing(self: *const SimRadio) bool {
        return self.tx != null and self.tx.?.phase == .assess;
    }

    fn observe_signal(self: *SimRadio, channel: u8, strength: i8) void {
        if (self.measurement) |*measurement| {
            if (channel == measurement.channel) measurement.peak = @max(measurement.peak, strength);
        }
        if (self.tx) |*tx| {
            if (tx.phase == .assess and channel == tx.channel and strength >= self.threshold) tx.busy = true;
        }
    }

    fn new_receive_request(self: *SimRadio) u64 {
        self.receive_sequence += 1;
        return self.receive_sequence;
    }

    fn consume_receive_request(self: *SimRadio, origin: RxOrigin) void {
        if (origin != .ordinary or origin.ordinary == null or origin.ordinary != self.receive_request) return;
        if (!self.idle_rx or self.promoted_poll_request == origin.ordinary) self.receive_request = null;
        self.promoted_poll_request = null;
    }

    fn get_key(self: *SimRadio, index: ?u8) ?*Key {
        const id = index orelse return null;
        if (self.key_index == 0) return null;
        if (id == self.key_index) return &self.keys[1];
        const slot = if (id == previous_index(self.key_index)) &self.keys[0] else if (id == next_index(self.key_index)) &self.keys[2] else return null;
        // If indices alias the same material, share the current key's counter.
        if (std.mem.eql(u8, &slot.bytes, &self.keys[1].bytes)) return &self.keys[1];
        if (std.mem.eql(u8, &slot.bytes, &self.keys[0].bytes)) return &self.keys[0];
        return slot;
    }

    fn next_index(index: u8) u8 {
        return if (index == 128) 1 else index + 1;
    }

    fn previous_index(index: u8) u8 {
        return if (index == 1) 128 else index - 1;
    }

    fn security_key(self: *SimRadio, header: frame.Header) ?*Key {
        const aux = header.security orelse return null;
        if (aux.key_mode != 1 or aux.counter == null or ccm.mic_len(aux.level) == 0) return null;
        const key = self.get_key(aux.key_index) orelse return null;
        return if (!key.mute) key else null;
    }

    fn find_csl(header: frame.Header) ?usize {
        var rest = header.header_ies;
        while (rest.len != 0) {
            const offset = header.payload_offset - rest.len;
            const ie = (frame.next_header_ie(&rest) catch return null) orelse return null;
            if (ie.id == frame.csl_ie_id and ie.bytes.len >= 4) return offset + 2;
        }
        return null;
    }

    fn write_csl(self: *SimRadio, packet: *Packet, offset: usize) void {
        const config = self.csl orelse return;
        const reference = self.oscillator.at(self.medium.now_us + shr_us + octet_us);
        const phase = ack.csl_phase(config.period, reference, self.csl_sample) orelse return;
        std.mem.writeInt(u16, packet.storage[offset..][0..2], phase, .little);
        std.mem.writeInt(u16, packet.storage[offset + 2 ..][0..2], config.period, .little);
    }

    const Aes = struct {
        key: [16]u8,

        pub fn encrypt(self: Aes, out: *[16]u8, in: *const [16]u8) error{}!void {
            std.crypto.core.aes.Aes128.initEnc(self.key).encrypt(out, in);
        }
    };

    fn seal(packet: *Packet, header: frame.Header, extended: [8]u8, key: [16]u8, counter: u32) ccm.Error!void {
        const payload = packet.storage[header.payload_offset..header.payload_end];
        try ccm.seal(Aes{ .key = key }, .{
            .extended = extended,
            .counter = counter,
            .level = header.security.?.level,
        }, packet.storage[0..header.payload_offset], payload, payload, packet.storage[header.payload_end..packet.len]);
    }

    fn recorded_security(self: *SimRadio, header: frame.Header) ?AirFrame.Security {
        const aux = header.security orelse return null;
        const counter = aux.counter orelse return null;
        const external = if (aux.key_mode != 1)
            if (self.external_key) |resolver| resolver.get(resolver.context, aux.key_mode) else null
        else
            null;
        return .{
            .key = if (external) |resolved| resolved.key else if (aux.key_mode == 1)
                if (self.get_key(aux.key_index)) |key| key.bytes else null
            else
                null,
            .counter = counter,
            .key_index = aux.key_index,
            .nonce_address = if (external) |resolved| resolved.nonce_address else null,
        };
    }

    fn launch_attempt(self: *SimRadio) void {
        const tx = if (self.tx) |*value| value else return;
        var packet = tx.input;
        var secured: ?AirFrame.Security = null;
        var extended = self.filter.extended;
        const offload = tx.security != .none;
        var fresh_counter = false;
        if (tx.air_index != null and (tx.csl_field == null or tx.security == .keep_counter or
            offload and self.csl == null))
        {
            const previous = &self.medium.air.items[tx.air_index.?];
            packet = previous.packet;
            secured = previous.security;
            extended = previous.extended;
        } else if (frame.parse(packet.bytes())) |header| {
            // Without a record of this frame under this key, its counter cannot be reused.
            if (tx.security == .keep_counter and !self.sealed_before(packet, header)) {
                tx.security = .assign_counter;
                tx.csl_field = find_csl(header);
            }
            if (tx.csl_field) |offset| self.write_csl(&packet, offset);
            if (offload) {
                const key = self.security_key(header) orelse return self.finish_tx(.failed, null);
                const aux = header.security.?;
                const counter = if (tx.security == .assign_counter) key.counter else aux.counter.?;
                if (tx.security == .assign_counter)
                    std.mem.writeInt(u32, packet.storage[header.auxiliary_offset + 1 ..][0..4], counter, .little);
                seal(&packet, header, extended, key.bytes, counter) catch return self.finish_tx(.failed, null);
                if (tx.security == .assign_counter) {
                    key.counter += 1;
                    fresh_counter = true;
                }
                secured = .{ .key = key.bytes, .counter = counter, .key_index = aux.key_index };
            } else secured = self.recorded_security(header);
        } else |_| {
            // Non-ACK raw frames may be sent for promiscuous RX tests.
            std.debug.assert(!offload);
        }
        tx.phase = .on_air;
        tx.air_index = self.medium.launch(self, .{
            .packet = packet,
            .channel = tx.channel,
            .power = tx.power,
            .extended = extended,
            .data_poll = tx.data_poll,
            .timed_tx = tx.timed,
            .offload = offload,
            .fresh_counter = fresh_counter,
            .security = secured,
        });
    }

    fn sealed_before(self: *SimRadio, input: Packet, header: frame.Header) bool {
        const key = self.security_key(header) orelse return false;
        const counter = header.security.?.counter.?;
        var packet = input;
        seal(&packet, header, self.filter.extended, key.bytes, counter) catch return false;
        for (self.medium.frames()) |*record| {
            if (record.sender != self.id or record.lifetime != self.lifetime or
                !std.mem.eql(u8, &record.extended, &self.filter.extended)) continue;
            const security = record.security orelse continue;
            const used = security.key orelse continue;
            if (std.mem.eql(u8, &used, &key.bytes) and std.mem.eql(u8, record.bytes(), packet.bytes())) return true;
        }
        return false;
    }

    fn tx_started(self: *SimRadio, time: u64) void {
        const tx = &self.tx.?;
        tx.attempts += 1;
        tx.last_sfd = self.oscillator.at(time);
        self.push(.{ .simple = .{ .tx_started = .{ .timestamp_us = tx.last_sfd, .attempt = tx.attempts } } });
    }

    fn end_attempt(self: *SimRadio) void {
        const tx = &self.tx.?;
        if (frame.parse(tx.input.bytes())) |header| {
            if (header.requests_ack()) {
                tx.phase = .waiting_ack;
                tx.due = self.medium.now_us + ack_wait_us;
                return;
            }
        } else |_| {}
        self.finish_tx(.sent, null);
    }

    fn finish_tx(self: *SimRadio, status: Radio.TxStatus, received_ack: ?Rx) void {
        const tx = self.tx.?;
        self.tx = null;
        if (tx.receive_after) {
            self.promote_response();
            const preserve_poll = self.promoted_poll_request != null and self.receive_request == self.promoted_poll_request;
            const preserve_pre_air = tx.preserve_pre_air_rx and tx.attempts == 0 and self.receive_channel != null and
                (self.idle_rx or self.receive_request != null);
            if (!preserve_poll and !preserve_pre_air) {
                self.receive_channel = tx.channel;
                self.receive_request = self.new_receive_request();
            }
            self.idle_rx = true;
        } else if (status == .acked and !self.idle_rx and tx.data_poll and tx.allow_poll_response and received_ack.?.packet.storage[0] & 0x10 != 0) {
            self.response = .{ .channel = tx.channel, .start = self.medium.now_us, .end = self.medium.now_us + poll_window_us };
        }
        var header: Packet = .{};
        if (tx.security == .assign_counter and tx.air_index != null) {
            const record = &self.medium.air.items[tx.air_index.?];
            const parsed = frame.parse(record.bytes()) catch unreachable; // admitted and sealed by this driver
            header = .copy(record.bytes()[0..parsed.payload_offset]);
        }
        self.unread_tx = true;
        self.push(.{ .tx_done = .{
            .info = .{ .status = status, .timestamp_us = if (self.fault != null) null else tx.last_sfd },
            .header = header,
            .ack = received_ack,
        } });
    }

    fn retry_or_finish(self: *SimRadio) void {
        const tx = &self.tx.?;
        if (tx.attempts > tx.max_retries) return self.finish_tx(.no_ack, null);
        tx.backoffs = 0;
        self.schedule_attempt();
    }

    fn schedule_attempt(self: *SimRadio) void {
        const tx = &self.tx.?;
        tx.due = self.medium.now_us;
        if (!tx.csma) {
            tx.phase = .launch;
            return;
        }
        tx.phase = .backoff;
        if (tx.max_backoffs != 0) {
            const exp: u3 = @intCast(@min(5, 3 + tx.backoffs));
            const slots = self.medium.random.random().uintLessThan(u8, @as(u8, 1) << exp);
            tx.due += @as(u64, slots) * backoff_slot_us;
        }
    }

    fn charge_busy_slot(self: *SimRadio) void {
        const tx = &self.tx.?;
        if (tx.timed or tx.backoffs == tx.max_backoffs) {
            tx.phase = .backoff_exhausted;
        } else {
            tx.backoffs += 1;
            self.schedule_attempt();
        }
    }

    fn begin_assessment(self: *SimRadio) void {
        const tx = &self.tx.?;
        tx.phase = .assess;
        tx.due = self.medium.now_us + cca_us;
        tx.busy = self.medium.rssi_on(self.id, tx.channel) >= self.threshold;
    }

    fn step(self: *SimRadio) void {
        const now = self.medium.now_us;
        if (self.measurement) |measurement| {
            if (now == measurement.end) self.finish_measurement(false);
        }
        const tx = if (self.tx) |*value| value else return;
        if (tx.phase == .backoff_exhausted) {
            if (!self.rx_busy()) self.finish_tx(.channel_access_failure, null);
            return;
        }
        if (tx.due != now) return;
        switch (tx.phase) {
            .timed => {
                if (self.auto_ack) |reply| {
                    tx.missed = true;
                    tx.due = air_end(reply.start, reply.packet.len);
                    return;
                }
                if (tx.missed) return self.finish_tx(.missed, null);
                self.promote_response();
                self.abort_owned();
                if (tx.csma) self.begin_assessment() else tx.phase = .launch;
            },
            .backoff => {
                if (self.rx_busy()) self.charge_busy_slot() else self.begin_assessment();
            },
            .assess => {
                if (!tx.busy) {
                    tx.phase = .launch;
                } else self.charge_busy_slot();
            },
            .waiting_ack => if (self.owned == null) self.retry_or_finish(),
            .on_air, .launch, .backoff_exhausted => {},
        }
    }

    fn start_ready(self: *SimRadio) void {
        if (self.auto_ack) |reply| {
            if (self.on_air == null and reply.start == self.medium.now_us) self.launch_reply();
        }
        if (self.tx) |tx| {
            if (tx.phase == .launch and tx.due == self.medium.now_us) {
                if (self.auto_ack) |reply| {
                    self.tx.?.due = air_end(reply.start, reply.packet.len);
                    return;
                }
                self.abort_owned();
                self.launch_attempt();
            }
        }
    }

    fn air_end(start: u64, len: u8) u64 {
        return start + shr_us + octet_us * (1 + @as(u64, len) + Radio.fcs_len);
    }

    fn rx_metadata(record: *const AirFrame, owned: Owned, fcs_ok: bool) Rx {
        return .{
            .packet = record.packet,
            .info = .{
                .bytes = &.{},
                .fcs = record.fcs,
                .fcs_ok = fcs_ok,
                .channel = record.channel,
                .rssi = owned.rssi,
                .lqi = @intCast(std.math.clamp((@as(i16, owned.rssi) - sensitivity) * 4, 0, 255)),
                .timestamp_us = owned.timestamp,
            },
        };
    }

    fn end_reception(self: *SimRadio, record: *const AirFrame, owned: Owned) void {
        const fcs_ok = !record.collisions.isSet(self.id) and
            std.mem.readInt(u16, &record.fcs, .little) == std.hash.crc.@"CRC-16/KERMIT".hash(record.bytes());
        if (owned.origin == .sender_ack) {
            const tx = self.tx.?;
            const header = frame.parse(tx.input.bytes()) catch unreachable; // only parsed frames open an ACK wait
            const timely = if (header.version == 2) record.sfd_us < tx.due else record.end_us < tx.due;
            if (fcs_ok and timely and frame.ack_matches(header, record.bytes())) {
                self.finish_tx(.acked, rx_metadata(record, owned, true));
            } else self.retry_or_finish();
            return;
        }
        if (!fcs_ok and !(self.filter.promiscuous and self.bad_fcs)) return self.push_rx_error(.fcs);
        const reception = frame.filter(record.bytes(), self.filter);
        if (reception == .reject) return;
        if (self.rx_queued == rx_queue_limit) return self.push_overrun();

        const rx = rx_metadata(record, owned, fcs_ok);
        if (reception == .ack and fcs_ok and self.prepare_reply(rx, owned.origin)) return;
        self.consume_receive_request(owned.origin);
        self.rx_queued += 1;
        self.push(.{ .rx = rx });
    }

    fn prepare_reply(self: *SimRadio, rx: Rx, origin: RxOrigin) bool {
        const header = frame.parse(rx.packet.bytes()) catch return false;
        const pending = frame.frame_pending(&header, rx.packet.bytes(), self.match_enabled, self.matches_source(header.source));
        const start = self.medium.now_us + turnaround_us;
        var reply: Reply = .{
            .event = rx,
            .origin = origin,
            .packet = .{},
            .start = start,
            .security = null,
            .power = self.power,
            .extended = self.filter.extended,
        };
        var key: ?*Key = null;
        if (header.version < 2) {
            // Immediate ACK, IEEE 802.15.4-2015 §7.3.2.
            reply.packet = .copy(&.{ if (pending) 0x12 else 0x02, 0, header.sequence.? });
        } else {
            key = self.security_key(header);
            const csl: ?ack.Csl = if (self.csl) |*config| .{
                .config = config,
                .sample_us = self.csl_sample,
                .reference_us = self.oscillator.at(start + shr_us + octet_us),
            } else null;
            const probing = self.probe_for(&header.source, rx.info);
            const built = ack.build(&reply.packet.storage, &header, &.{
                .frame_pending = pending,
                .counter = if (key) |slot| slot.counter else null,
                .csl = if (csl) |*value| value else null,
                .probing = if (probing) |*value| value else null,
            }) catch return false;
            reply.packet.len = @intCast(built.len);
        }
        if (self.tx) |tx| {
            if (tx.phase == .timed and air_end(start, reply.packet.len) > tx.due) return false;
        }
        if (key) |slot| {
            const reply_header = frame.parse(reply.packet.bytes()) catch return false;
            seal(&reply.packet, reply_header, reply.extended, slot.bytes, slot.counter) catch return false;
            const index = header.security.?.key_index.?;
            reply.security = .{ .key = slot.bytes, .counter = slot.counter, .key_index = index };
            reply.event.info.ack_security = .{ .frame_counter = slot.counter, .key_index = index };
            slot.counter += 1;
        }
        reply.event.info.acked_with_frame_pending = pending;
        self.auto_ack = reply;
        self.rx_queued += 1;
        return true;
    }

    fn matches_source(self: *const SimRadio, address: ?Radio.Address) bool {
        const source = address orelse return false;
        for (self.sources) |entry| {
            if (std.meta.eql(entry, @as(?Radio.Address, source))) return true;
        }
        return false;
    }

    fn probe_for(self: *const SimRadio, address: *const ?Radio.Address, rx: Radio.RxFrame) ?ack.Probing {
        for (&self.probing) |*entry| {
            const probe = if (entry.*) |*probe| probe else continue;
            if (frame.peer_matches(&probe.peer, address)) return .{
                .peer = &probe.peer,
                .metrics = probe.metrics,
                .lqi = rx.lqi,
                .rssi_dbm = rx.rssi,
                .sensitivity_dbm = sensitivity,
            };
        }
        return null;
    }

    fn launch_reply(self: *SimRadio) void {
        const reply = self.auto_ack.?;
        const secured = reply.security != null;
        _ = self.medium.launch(self, .{
            .packet = reply.packet,
            .channel = reply.event.info.channel,
            .power = reply.power,
            .extended = reply.extended,
            .automatic_ack = true,
            .offload = secured,
            .fresh_counter = secured,
            .security = reply.security,
        });
    }

    fn finish_reply(self: *SimRadio, sent: bool) void {
        var reply = self.auto_ack.?;
        self.auto_ack = null;
        self.consume_receive_request(reply.origin);
        reply.event.info.ack_sent = sent;
        reply.event.info.acked_with_frame_pending = sent and reply.event.info.acked_with_frame_pending;
        self.push(.{ .rx = reply.event });
    }

    fn finish_measurement(self: *SimRadio, aborted: bool) void {
        const measurement = self.measurement.?;
        self.measurement = null;
        switch (measurement.kind) {
            .scan => {
                self.unread_measurement = .scan;
                self.push(.{ .simple = if (aborted)
                    .{ .energy_scan_failed = error.Aborted }
                else
                    .{ .energy_scan_done = measurement.peak } });
            },
            .cca => {
                self.unread_measurement = .cca;
                self.push(.{ .simple = .{ .cca_done = if (aborted) error.Aborted else measurement.peak < self.threshold } });
            },
        }
    }

    fn stop(self: *SimRadio, cancel_windows: bool) void {
        self.deferred_receive = null;
        self.abort_owned();
        if (self.on_air) |index| self.medium.interrupt_air(index);
        self.on_air = null;
        self.receive_channel = null;
        self.receive_request = null;
        self.retire_response();
        self.window = null;
        if (cancel_windows) self.next_window = null;
        if (self.auto_ack != null) self.finish_reply(false);
        if (self.tx) |*tx| {
            tx.receive_after = false;
            self.finish_tx(switch (tx.phase) {
                .waiting_ack => .no_ack,
                .backoff_exhausted => .channel_access_failure,
                else => .aborted,
            }, null);
        }
        if (self.measurement != null) self.finish_measurement(true);
    }

    fn capabilities(_: *anyopaque) Radio.Capabilities {
        return .{
            .energy_scan = true,
            .csma_backoff = true,
            .transmit_retries = true,
            .ack_timeout = true,
            .sleep_to_tx = true,
            .rx_on_when_idle = true,
            .enhanced_ack = true,
            .transmit_security = true,
            .transmit_timing = true,
            .receive_timing = true,
            .src_match = true,
            .bad_fcs_delivery = true,
            .alternate_short_address = true,
            .receive_after_transmit = true,
        };
    }

    fn state(ptr: *anyopaque) Radio.State {
        const self = from_ptr(ptr);
        if (!self.enabled) return .disabled;
        if (self.tx != null) return .transmit;
        if (self.measurement != null and self.measurement.?.kind == .scan) return .energy_scan;
        return if (self.tuned_channel() != null or self.auto_ack != null or self.owned != null) .receive else .sleep;
    }

    fn receive_sensitivity(_: *anyopaque) i8 {
        return sensitivity;
    }

    fn enable(ptr: *anyopaque) Radio.Error!void {
        from_ptr(ptr).enabled = true;
    }

    fn disable(ptr: *anyopaque) Radio.Error!void {
        const self = from_ptr(ptr);
        self.enabled = false;
        self.stop(true);
    }

    fn sleep(ptr: *anyopaque) Radio.Error!void {
        const self = from_ptr(ptr);
        if (!self.enabled) return error.InvalidState;
        self.stop(false);
    }

    pub fn sleep_after_receive(ptr: *anyopaque, close_poll: bool) Radio.Error!void {
        const self = from_ptr(ptr);
        if (!self.enabled) return error.InvalidState;
        if (self.tx) |*tx| {
            tx.receive_after = false;
            if (close_poll) tx.allow_poll_response = false;
        }
        self.idle_rx = false;
        self.receive_request = null;
        self.deferred_receive = null;
        self.response_renewal = null;
        if (close_poll) self.retire_response();
    }

    pub fn receive_after_exchange(ptr: *anyopaque, channel: u8) Radio.Error!void {
        const self = from_ptr(ptr);
        if (!self.enabled) return error.InvalidState;
        try valid_channel(channel);
        if (self.tx != null or self.measurement != null) return error.Busy;
        if (self.response) |window| {
            if (window.channel == channel) {
                self.deferred_receive = null;
                self.response_renewal = self.new_receive_request();
                return;
            }
        }
        if (self.response == null and (self.rx_busy() or self.tuned_channel() != null) and self.receive_channel == channel) {
            self.deferred_receive = null;
            if (!self.idle_rx and self.receive_request == null) {
                if (self.owned) |*owned| {
                    if (owned.origin == .ordinary) {
                        self.receive_request = owned.origin.ordinary orelse self.new_receive_request();
                        owned.origin.ordinary = self.receive_request;
                    }
                }
            }
            return;
        }
        if (self.rx_busy()) {
            self.deferred_receive = channel;
        } else {
            self.deferred_receive = null;
            try receive(ptr, channel);
        }
    }

    pub fn receive_intent_channel(ptr: *anyopaque) ?u8 {
        const self = from_ptr(ptr);
        const intent = if (self.enabled) self.receive_for_recovery() else null;
        return if (intent) |rx| rx.channel else null;
    }

    pub fn recover_fault_receive(ptr: *anyopaque, restore: bool) Radio.Error!?u8 {
        const self = from_ptr(ptr);
        const saved = self.fault_receive orelse return null;
        self.fault_receive = null;
        if (!restore) return null;
        try receive_after_exchange(ptr, saved.channel);
        if (saved.from_poll) self.promoted_poll_request = self.receive_request;
        return saved.channel;
    }

    fn valid_channel(channel: u8) Radio.Error!void {
        if (channel < 11 or channel > 26) return error.InvalidArgument;
    }

    fn receive(ptr: *anyopaque, channel: u8) Radio.Error!void {
        const self = from_ptr(ptr);
        if (!self.enabled) return error.InvalidState;
        try valid_channel(channel);
        if (self.tx != null or self.measurement != null) return error.Busy;
        if (self.response) |window| {
            if (window.channel == channel) {
                self.response_renewal = self.new_receive_request();
                return;
            }
            if (self.receive_channel == channel and self.receive_request != null and self.rx_busy())
                return error.Busy;
        }
        if (self.auto_ack != null) return error.Busy;
        if (self.owned) |owned| {
            if (self.medium.air.items[owned.index].channel != channel) self.abort_owned();
        }
        self.retire_response();
        self.receive_channel = channel;
        self.receive_request = self.new_receive_request();
    }

    fn receive_at(ptr: *anyopaque, channel: u8, start: u64, duration: u32) Radio.Error!void {
        const self = from_ptr(ptr);
        if (!self.enabled) return error.InvalidState;
        try valid_channel(channel);
        if (duration == 0) {
            self.window = null;
            self.next_window = null;
            return;
        }
        const end = std.math.add(u64, start, duration) catch return error.InvalidArgument;
        self.next_window = .{
            .channel = channel,
            .start = self.oscillator.medium_time(start),
            .end = self.oscillator.medium_time(end),
        };
        self.update_windows();
    }

    fn transmit(ptr: *anyopaque, request: *const Radio.TxRequest) Radio.Error!void {
        return submit_transmit(ptr, request, true, false);
    }

    pub fn transmit_with_poll_response(ptr: *anyopaque, request: *const Radio.TxRequest, allow_poll_response: bool) Radio.Error!void {
        return submit_transmit(ptr, request, allow_poll_response, true);
    }

    fn submit_transmit(ptr: *anyopaque, request: *const Radio.TxRequest, allow_poll_response: bool, comptime rcp: bool) Radio.Error!void {
        const self = from_ptr(ptr);
        if (!self.enabled) return error.InvalidState;
        try valid_channel(request.channel);
        if (self.hold_tx_admission or self.tx != null or self.unread_tx or self.measurement != null or
            (self.rx_busy() and request.tx_at_us == null)) return error.Busy;
        if (self.reject_tx_admission) return error.InvalidArgument;
        if (request.bytes.len < 2 or request.bytes.len > Radio.max_frame_len) return error.InvalidFrame;
        if (request.max_frame_retries > max_retries or
            (request.csma_ca and request.tx_at_us == null and request.max_csma_backoffs > max_backoffs))
            return error.InvalidArgument;
        const header = frame.parse(request.bytes) catch null;
        if (header == null and (request.bytes[0] & 0x20 != 0 or request.security != .none))
            return error.InvalidFrame;
        if (request.security != .none) {
            _ = self.security_key(header.?) orelse return error.InvalidFrame;
            if (request.security == .keep_counter)
                ccm.check_counter(header.?.security.?.counter.?) catch return error.InvalidFrame;
        }

        const now = self.medium.now_us;
        var start: ?u64 = null;
        var missed = false;
        if (request.tx_at_us) |target| {
            if (request.max_frame_retries != 0 or target -| now_us(ptr) > @as(u64, 1) << 31)
                return error.InvalidArgument;
            const late = target +| self.tx_at_lateness_us;
            const sfd = self.oscillator.medium_time(late);
            const lead = shr_us + @as(u64, if (request.csma_ca) cca_us else 0);
            missed = sfd -| now < lead or self.oscillator.at(sfd) != late or
                target -| now_us(ptr) < self.tx_at_lead_us;
            start = if (missed) now else sfd - lead;
        }
        const csl_field = if (header) |parsed| if (request.security == .assign_counter or
            (request.security == .none and !parsed.security_enabled)) find_csl(parsed) else null else null;
        self.tx = .{
            .input = .copy(request.bytes),
            .channel = request.channel,
            .power = request.tx_power orelse self.power,
            .security = request.security,
            .csma = request.csma_ca,
            .max_backoffs = request.max_csma_backoffs,
            .max_retries = request.max_frame_retries,
            .timed = start != null,
            .receive_after = request.receive_after,
            .preserve_pre_air_rx = rcp and self.receive_channel != null and (self.idle_rx or self.receive_request != null),
            .allow_poll_response = allow_poll_response,
            .data_poll = if (header) |parsed| is_data_poll(parsed, request) else false,
            .csl_field = csl_field,
        };
        if (start) |time| {
            self.tx.?.phase = .timed;
            self.tx.?.due = time;
            if (missed) {
                if (self.auto_ack) |reply| {
                    self.tx.?.due = air_end(reply.start, reply.packet.len);
                    self.tx.?.missed = true;
                } else self.finish_tx(.missed, null);
            }
        } else {
            self.promote_response();
            self.schedule_attempt();
        }
    }

    fn is_data_poll(header: frame.Header, request: *const Radio.TxRequest) bool {
        if (header.frame_type != .command) return false;
        // The shared parser includes the clear 2006 command ID in the MHR.
        if (header.version == 1 and header.security != null)
            return request.bytes[header.payload_offset - 1] == 4;
        // A 2015 encrypted command is only readable here before offload.
        if (header.security) |aux| {
            if (aux.level >= 4 and request.security == .none) return false;
        }
        var payload = request.bytes[header.payload_offset..header.payload_end];
        if (header.payload_ies_present) {
            // IEEE 802.15.4-2015 §7.4.3. Skip the visible payload IE list through
            // its termination descriptor before reading the command identifier.
            while (true) {
                if (payload.len < 2) return false;
                const descriptor = std.mem.readInt(u16, payload[0..2], .little);
                if (descriptor & 0x8000 == 0) return false;
                const length = descriptor & 0x7ff;
                const group = (descriptor >> 11) & 0xf;
                payload = payload[2..];
                if (group == 0xf) {
                    if (length != 0) return false;
                    break;
                }
                if (length > payload.len) return false;
                payload = payload[length..];
            }
        }
        return payload.len != 0 and payload[0] == 4;
    }

    fn energy_scan(ptr: *anyopaque, channel: u8, duration_us: u32) Radio.Error!void {
        const self = from_ptr(ptr);
        if (!self.enabled) return error.InvalidState;
        try valid_channel(channel);
        if (self.hold_scan_admission or self.unread_measurement != null) return error.Busy;
        const samples = (@as(u64, duration_us) + cca_us - 1) / cca_us;
        try self.start_measurement(.{
            .kind = .scan,
            .channel = channel,
            .end = self.medium.now_us + @max(samples, 1) * cca_us,
            .peak = self.medium.rssi_on(self.id, channel),
        });
    }

    fn cca(ptr: *anyopaque) Radio.Error!void {
        const self = from_ptr(ptr);
        if (!self.enabled) return error.InvalidState;
        if (self.rx_busy() or self.tx != null or self.measurement != null or self.unread_measurement != null)
            return error.Busy;
        const channel = self.tuned_channel() orelse self.receive_channel orelse return error.InvalidState;
        try self.start_measurement(.{
            .kind = .cca,
            .channel = channel,
            .end = self.medium.now_us + cca_us,
            .peak = self.medium.rssi_on(self.id, channel),
        });
    }

    fn start_measurement(self: *SimRadio, measurement: Measurement) Radio.Error!void {
        if (self.rx_busy() or self.tx != null or self.measurement != null) return error.Busy;
        self.promote_response();
        self.measurement = measurement;
    }

    fn rssi(ptr: *anyopaque) Radio.Error!i8 {
        const self = from_ptr(ptr);
        if (!self.enabled) return error.InvalidState;
        if (self.rx_busy() or self.measurement != null) return error.Busy;
        if (self.tx != null and self.tx.?.phase == .waiting_ack) return error.InvalidState;
        const channel = self.tuned_channel() orelse return error.InvalidState;
        return self.medium.rssi_on(self.id, channel);
    }

    fn poll(ptr: *anyopaque, mode: Radio.PollMode) ?Radio.Event {
        const self = from_ptr(ptr);
        if (self.consumer_paused or (mode == .preserve_fault and (!self.enabled or self.fault != null))) return null;
        if (self.fault) |fault| {
            self.fault = null;
            return .{ .fault = fault };
        }
        if (self.deferred_receive) |channel| {
            if (self.enabled and !self.rx_busy() and self.tx == null and self.measurement == null)
                receive_after_exchange(ptr, channel) catch unreachable;
        }
        if (self.queued == 0) return null;
        self.polled = self.queue[self.head];
        self.head = (self.head + 1) % self.queue.len;
        self.queued -= 1;
        switch (self.polled) {
            .rx => |*rx| {
                self.rx_queued -= 1;
                rx.info.bytes = rx.packet.bytes();
                return .{ .rx = rx.info };
            },
            .tx_done => |*done| {
                self.unread_tx = false;
                if (done.header.len != 0) done.info.sent_header = done.header.bytes();
                if (done.ack) |*received| {
                    received.info.bytes = received.packet.bytes();
                    done.info.ack = received.info;
                }
                return .{ .tx_done = done.info };
            },
            .simple => |event| {
                switch (event) {
                    .energy_scan_done, .energy_scan_failed, .cca_done => self.unread_measurement = null,
                    .rx_error => |reason| if (reason == .overrun) {
                        self.overrun = false;
                    } else {
                        self.rx_queued -= 1;
                    },
                    else => {},
                }
                return event;
            },
        }
    }

    fn fault_pending(ptr: *anyopaque) Radio.FaultPending {
        const fault = from_ptr(ptr).fault orelse return .{};
        return .{ .pending = true, .reason = fault.reason, .count = fault.count };
    }

    fn set_notify(ptr: *anyopaque, notify: ?Radio.Notify) void {
        const self = from_ptr(ptr);
        self.notify = notify;
        if (self.has_events()) self.wake();
    }

    fn set_pan_id(ptr: *anyopaque, pan: u16) void {
        from_ptr(ptr).filter.pan = pan;
    }

    fn set_short_address(ptr: *anyopaque, address: u16) void {
        from_ptr(ptr).filter.short = address;
    }

    fn set_extended_address(ptr: *anyopaque, address: [8]u8) void {
        from_ptr(ptr).filter.extended = address;
    }

    fn set_accept_unaddressed(ptr: *anyopaque, accept: bool) void {
        from_ptr(ptr).filter.accept_unaddressed = accept;
    }

    fn set_pan_coordinator(ptr: *anyopaque, coordinator: bool) void {
        from_ptr(ptr).filter.pan_coordinator = coordinator;
    }

    fn set_promiscuous(ptr: *anyopaque, promiscuous: bool) void {
        from_ptr(ptr).filter.promiscuous = promiscuous;
    }

    fn get_promiscuous(ptr: *anyopaque) bool {
        return from_ptr(ptr).filter.promiscuous;
    }

    fn set_deliver_bad_fcs(ptr: *anyopaque, deliver: bool) Radio.Error!void {
        from_ptr(ptr).bad_fcs = deliver;
    }

    fn set_rx_on_when_idle(ptr: *anyopaque, idle_rx: bool) Radio.Error!void {
        const self = from_ptr(ptr);
        if (self.tx) |*tx| tx.receive_after = false;
        if (self.idle_rx and !idle_rx) {
            self.receive_request = null;
            self.response_renewal = null;
        }
        self.idle_rx = idle_rx;
    }

    fn set_tx_power(ptr: *anyopaque, power: i8) Radio.Error!void {
        from_ptr(ptr).power = power;
    }

    fn get_tx_power(ptr: *anyopaque) i8 {
        return from_ptr(ptr).power;
    }

    fn set_cca_threshold(ptr: *anyopaque, threshold: i8) Radio.Error!void {
        from_ptr(ptr).threshold = threshold;
    }

    fn get_cca_threshold(ptr: *anyopaque) Radio.Error!i8 {
        return from_ptr(ptr).threshold;
    }

    fn set_src_match_enabled(ptr: *anyopaque, enabled: bool) void {
        from_ptr(ptr).match_enabled = enabled;
    }

    fn add_src_match(ptr: *anyopaque, address: Radio.Address) Radio.Error!void {
        const self = from_ptr(ptr);
        if (self.fault_on_source_add) {
            self.fault_on_source_add = false;
            self.inject_fault(.unexpected_disabled);
            return error.Aborted;
        }
        if (self.matches_source(address)) return;
        var used: usize = 0;
        for (self.sources) |entry| {
            if (entry) |stored| {
                if (std.meta.activeTag(stored) == std.meta.activeTag(address)) used += 1;
            }
        }
        if (used >= self.source_limit_per_kind) return error.NoSpace;
        for (&self.sources) |*entry| {
            if (entry.* == null) {
                entry.* = address;
                return;
            }
        }
        return error.NoSpace;
    }

    fn remove_src_match(ptr: *anyopaque, address: Radio.Address) Radio.Error!void {
        for (&from_ptr(ptr).sources) |*entry| {
            if (std.meta.eql(entry.*, @as(?Radio.Address, address))) {
                entry.* = null;
                return;
            }
        }
        return error.NotFound;
    }

    fn clear_src_match(ptr: *anyopaque, kind: Radio.AddressKind) void {
        for (&from_ptr(ptr).sources) |*entry| {
            if (entry.*) |address| {
                if (std.meta.activeTag(address) == kind) entry.* = null;
            }
        }
    }

    fn set_mac_keys(ptr: *anyopaque, keys: *const Radio.MacKeys) Radio.Error!void {
        const self = from_ptr(ptr);
        if (keys.index > 128) return error.InvalidArgument;
        if (keys.index == 0) {
            self.key_index = 0;
            self.keys = undefined;
            return;
        }
        var slots: [3]Key = undefined;
        for ([_][16]u8{ keys.previous, keys.current, keys.next }, 0..) |bytes, index| {
            slots[index] = .{ .bytes = bytes, .counter = keys.frame_counter, .mute = index != 1 };
            if (self.key_index != 0) {
                const old_indices = [3]u8{ previous_index(self.key_index), self.key_index, next_index(self.key_index) };
                for (self.keys, old_indices) |old, old_index| {
                    if (!std.mem.eql(u8, &bytes, &old.bytes)) continue;
                    const retained = self.get_key(old_index).?;
                    slots[index].counter = retained.counter;
                    slots[index].mute = slots[index].mute and retained.mute;
                    break;
                }
            }
        }
        self.keys = slots;
        self.key_index = keys.index;
        if (self.key_observer) |observer| observer.installed(observer.context);
    }

    fn raise_frame_counter(ptr: *anyopaque, first: u32) void {
        const self = from_ptr(ptr);
        if (self.key_index != 0) self.keys[1].counter = @max(self.keys[1].counter, first);
    }

    fn set_csl(ptr: *anyopaque, csl: ?Radio.Csl) Radio.Error!void {
        from_ptr(ptr).csl = csl;
    }

    fn set_csl_sample_time(ptr: *anyopaque, time: u64) void {
        from_ptr(ptr).csl_sample = time;
    }

    fn clock_accuracy(ptr: *anyopaque) Radio.ClockAccuracy {
        const self = from_ptr(ptr);
        if (self.on_clock_accuracy) |notify| notify.call(notify.context);
        return .{ .ppm = @intCast(@abs(self.oscillator.ppm)), .uncertainty_10us = 0 };
    }

    fn declared_lateness(ptr: *anyopaque) u16 {
        return from_ptr(ptr).tx_at_lateness_us;
    }

    fn declared_lead(ptr: *anyopaque) u16 {
        return from_ptr(ptr).tx_at_lead_us;
    }

    fn set_ack_probing(ptr: *anyopaque, peer: Radio.Peer, metrics: Radio.LinkMetrics) Radio.Error!void {
        const self = from_ptr(ptr);
        if (metrics.lqi and metrics.link_margin and metrics.rssi) return error.InvalidArgument;
        const remove = !metrics.lqi and !metrics.link_margin and !metrics.rssi;
        var free: ?*?Probe = null;
        for (&self.probing) |*entry| {
            if (entry.*) |probe| {
                if (frame.peer_matches(&probe.peer, &.{ .short = peer.short }) or
                    frame.peer_matches(&probe.peer, &.{ .extended = peer.extended }))
                {
                    entry.* = if (remove) null else .{ .peer = peer, .metrics = metrics };
                    return;
                }
            } else if (free == null) free = entry;
        }
        if (remove) return error.NotFound;
        const entry = free orelse return error.NoSpace;
        entry.* = .{ .peer = peer, .metrics = metrics };
    }

    fn set_alternate_short_address(ptr: *anyopaque, address: ?u16) void {
        from_ptr(ptr).filter.alternate_short = address;
    }

    const vtable: Radio.VTable = .{
        .capabilities = capabilities,
        .now_us = now_us,
        .state = state,
        .receive_sensitivity = receive_sensitivity,
        .enable = enable,
        .disable = disable,
        .sleep = sleep,
        .receive = receive,
        .receive_at = receive_at,
        .transmit = transmit,
        .energy_scan = energy_scan,
        .cca = cca,
        .rssi = rssi,
        .poll = poll,
        .fault_pending = fault_pending,
        .set_notify = set_notify,
        .set_pan_id = set_pan_id,
        .set_short_address = set_short_address,
        .set_extended_address = set_extended_address,
        .set_pan_coordinator = set_pan_coordinator,
        .set_accept_unaddressed = set_accept_unaddressed,
        .set_promiscuous = set_promiscuous,
        .get_promiscuous = get_promiscuous,
        .set_deliver_bad_fcs = set_deliver_bad_fcs,
        .set_rx_on_when_idle = set_rx_on_when_idle,
        .set_tx_power = set_tx_power,
        .get_tx_power = get_tx_power,
        .set_cca_threshold = set_cca_threshold,
        .get_cca_threshold = get_cca_threshold,
        .set_src_match_enabled = set_src_match_enabled,
        .add_src_match = add_src_match,
        .remove_src_match = remove_src_match,
        .clear_src_match = clear_src_match,
        .set_mac_keys = set_mac_keys,
        .raise_frame_counter = raise_frame_counter,
        .set_csl = set_csl,
        .set_csl_sample_time = set_csl_sample_time,
        .clock_accuracy = clock_accuracy,
        .tx_at_lateness_us = declared_lateness,
        .tx_at_lead_us = declared_lead,
        .set_ack_probing = set_ack_probing,
        .set_alternate_short_address = set_alternate_short_address,
    };
};
