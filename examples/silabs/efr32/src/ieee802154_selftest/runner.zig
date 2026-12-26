//! The half of a trial that the EFR32MG24 does: calls into the driver at the times
//! of the case, and a record of everything that the driver says. The image runs it
//! on the board, and the host tests on a simulated radio.
const std = @import("std");
const drivers = @import("microzig").drivers;
const protocol = @import("protocol.zig");
const cases = @import("cases.zig");
const judge = @import("judge.zig");

const mac = drivers.ieee802154;
const Interface = drivers.base.IEEE802154_Radio;
const Case = cases.Case;
const Local = judge.Local;
const Party = protocol.Party;

/// How long a call may answer `Busy`.
const busy_limit_us = 10_000;
/// The driver's own watchdogs end everything before that.
pub const terminal_limit_us = 160_000;
/// An action is waited for without a poll in between for so long.
const spin_us = 100;

/// A call that the driver may refuse with `Busy`.
pub const Request = union(enum) {
    transmit: *const Interface.TxRequest,
    receive: u8,
    /// `start` is on the driver's clock.
    window: struct { start: u64 = 0, duration: u32 = 0 },
    scan: u32,
    cca,
    enable,
    sleep,
    disable,
    rx_on_when_idle: bool,
    no_csl,

    pub fn make(self: *const Request, radio: Interface) Interface.Error!void {
        return switch (self.*) {
            .transmit => |request| radio.transmit(request),
            .receive => |on| radio.receive(on),
            .window => |window| radio.receive_at(protocol.channel, window.start, window.duration),
            .scan => |duration| radio.energy_scan(protocol.channel, duration),
            .cca => radio.cca(),
            .enable => radio.enable(),
            .sleep => radio.sleep(),
            .disable => radio.disable(),
            .rx_on_when_idle => |on| radio.set_rx_on_when_idle(on),
            .no_csl => radio.set_csl(null),
        };
    }

    /// Of the driver's masked sections. None for a start or a stop of the driver: nothing
    /// is due while the radio is off, and a stop has a limit of its own.
    fn section(self: *const Request) ?cases.Section {
        return switch (self.*) {
            .transmit => |request| if (request.tx_at_us == null) .start else .beside,
            .receive, .scan, .cca => .start,
            .rx_on_when_idle => |on| if (on) .start else .beside,
            .window, .no_csl => .beside,
            .enable, .sleep, .disable => null,
        };
    }
};

pub fn set_all(radio: Interface, setup: *const cases.Setup) Interface.Error!void {
    radio.set_pan_id(protocol.pan);
    radio.set_short_address(Party.dut.short());
    radio.set_extended_address(protocol.dut_extended);
    radio.set_pan_coordinator(setup.coordinator);
    radio.set_promiscuous(setup.promiscuous);
    try radio.set_src_match_enabled(setup.source_match);
    try radio.clear_src_match(.short);
    try radio.clear_src_match(.extended);
    try radio.add_src_match(Party.child.address().?);
    try radio.add_src_match(Party.child_extended.address().?);
    try radio.set_accept_unaddressed(setup.accept_unaddressed);
    try radio.set_deliver_bad_fcs(setup.deliver_bad_fcs);
    try radio.set_tx_power(setup.power);
}

/// Before the driver is enabled for the first time.
pub fn set_up(radio: Interface) Interface.Error!void {
    try set_all(radio, &.{});
    try radio.set_mac_keys(&.{
        .index = protocol.key_index,
        .previous = @splat(0),
        .current = protocol.key,
        .next = @splat(0),
        .frame_counter = 0,
    });
    try radio.set_cca_threshold(cases.busy_dbm);
}

/// Repeats the call until the driver takes it. `context.wait()` polls in between,
/// and `now` gives microseconds.
pub fn insist(radio: Interface, request: *const Request, context: anytype, comptime now: fn () u64) Interface.Error!void {
    const began = now();
    while (true) {
        request.make(radio) catch |failure| {
            if (failure != error.Busy or now() - began >= busy_limit_us) return failure;
            context.wait();
            continue;
        };
        return;
    }
}

/// Back to what the control frames need, from wherever a trial has left the driver.
pub fn rest(radio: Interface, context: anytype, comptime now: fn () u64) Interface.Error!void {
    for ([_]Request{ .enable, .{ .window = .{} }, .no_csl }) |request| try insist(radio, &request, context, now);
    try set_all(radio, &.{});
    for ([_]Request{ .{ .rx_on_when_idle = true }, .{ .receive = protocol.channel } }) |request| try insist(radio, &request, context, now);
}

/// `injection` is a `Wrapper` around the driver's calls. `host` has the driver's
/// clock without its mask, `now()`, the difference `clock_offset()` between that and
/// the uptime of the wrapper, and `Cipher` for AES in the foreground.
pub fn Runner(comptime injection: type, comptime host: type) type {
    return struct {
        const Self = @This();

        radio: Interface,
        local: *Local,
        /// End of the SFD of the task, on the driver's clock.
        origin: u64,
        deaf_until: u32,
        faulted: bool = false,
        disabled: bool = false,
        measuring: bool = false,
        /// The octets of the frames in `Local.rx`.
        frames: [@typeInfo(@FieldType(Local, "rx")).array.len]Kept = undefined,

        /// The headers of the requests, as `build` wrote them.
        headers: [2]Header = undefined,

        const Kept = struct { bytes: [protocol.max_frame_len]u8, len: u8 };

        /// The driver has the settings of the case and has no operation. When this
        /// returns, it has ended all of them, and can be in any state.
        pub fn run(self: *Self, radio: Interface, case: *const Case, origin: u64, local: *Local) void {
            local.* = .{};
            self.* = .{ .radio = radio, .local = local, .origin = origin, .deaf_until = case.setup.deaf_until };
            const uptime = origin -% host.clock_offset();
            injection.arm(
                case.injection,
                uptime + injection_start(case),
                if (case.expect.sends[0] == .closing) uptime + case.script.sends[0].at - 1_000 else null,
            );
            self.follow(case);
            injection.disarm();

            const noted = injection.result();
            local.injected_at = self.from_uptime(noted.injected_at);
            local.released_at = self.from_uptime(noted.released_at);
            local.closing_at = self.from_uptime(noted.closing_at);
            local.closed_at = self.from_uptime(noted.closed_at);
            local.longest_mask_us = noted.longest_mask_us;
            local.longest_callback_us = noted.longest_callback_us;
            local.raw_overflow = noted.raw_overflow;
            for (noted.raw[0..noted.raw_count]) |raw| local.note(.{ .at = self.from_uptime(raw.at).?, .what = raw.what });
            self.compare(&case.script);
        }

        fn injection_start(case: *const Case) u32 {
            return switch (case.injection.kind) {
                .lose_completions, .lose_events, .lose_timer, .lose_csma => case.injection.value,
                // Before the first frame, so that the hold delays nothing else.
                .hold_mask, .hold_start => cases.first_us - 1_500,
                .delay_cancel, .delay_abort => @intCast(judge.commitment(case).? - 100),
                else => 0,
            };
        }

        fn from_uptime(self: *const Self, at: ?u64) ?i32 {
            return self.relative((at orelse return null) +% host.clock_offset());
        }

        fn relative(self: *const Self, at: ?u64) ?i32 {
            const difference: i64 = @bitCast((at orelse return null) -% self.origin);
            return std.math.lossyCast(i32, difference);
        }

        /// Since the origin.
        fn elapsed(self: *const Self) i32 {
            return self.relative(host.now()).?;
        }

        /// The bytes of the frames against those of the script, for which there is no
        /// time during the trial.
        fn compare(self: *Self, script: *const protocol.Script) void {
            for (self.local.rx[0..self.local.rx_count], self.frames[0..self.local.rx_count]) |*rx, *kept| {
                if (!rx.fcs_ok) continue;
                rx.intact = for (script.slice()) |*send| {
                    if (rx.sequence != @as(?u8, if (send.frame.no_sequence) null else send.frame.sequence)) continue;
                    var bytes: [protocol.max_frame_len]u8 = undefined;
                    const len = send.frame.seal(host.Cipher, &bytes) catch break false;
                    break std.mem.eql(u8, bytes[0..len], kept.bytes[0..kept.len]);
                } else false;
            }
        }

        const Action = enum { window, call, transmit };

        fn follow(self: *Self, case: *const Case) void {
            const local = self.local;
            self.open(&case.setup) catch {
                local.refused = true;
            };
            var windows: u8 = 1;
            var called: u8 = 0;
            var sent: u8 = 0;
            while (self.elapsed() < case.script.window) {
                var due: u32 = case.script.window;
                var action: ?Action = null;
                if (!self.faulted) {
                    if (windows == 1 and case.setup.windows[1] != null) {
                        due = case.setup.windows[0].?.start + 500;
                        action = .window;
                    }
                    if (called < case.calls.len) if (case.calls[called]) |*call| if (call.at < due) {
                        due = call.at;
                        action = .call;
                    };
                    if (case.transmit) |*transmit| if (sent < transmit.count) {
                        const at = if (sent == 0) transmit.called_at() else if (local.done[sent - 1] != null) 0 else due;
                        if (at < due) {
                            due = at;
                            action = .transmit;
                        }
                    };
                }
                const next = action orelse {
                    self.wait();
                    continue;
                };
                if (self.elapsed() + spin_us < due) {
                    self.wait();
                    continue;
                }
                while (self.elapsed() < due) {}
                switch (next) {
                    .window => {
                        windows += 1;
                        self.attempt(self.window(case.setup.windows[1].?)) catch {
                            local.refused = true;
                        };
                    },
                    .call => {
                        local.calls[called] = self.perform(case.calls[called].?.what);
                        called += 1;
                    },
                    .transmit => {
                        self.launch(&case.transmit.?, sent);
                        sent += 1;
                    },
                }
            }
            const ended = host.now();
            while (host.now() - ended < terminal_limit_us and !self.is_settled(case)) _ = self.poll();
            while (self.poll() and host.now() - ended < 2 * terminal_limit_us) {}
        }

        /// Takes an event unless the trial leaves them in the driver.
        pub fn wait(self: *Self) void {
            const outer = injection.enter(.beside);
            defer _ = injection.enter(outer);
            if (self.elapsed() >= self.deaf_until) _ = self.poll();
        }

        fn is_settled(self: *const Self, case: *const Case) bool {
            for (self.local.accepted, self.local.done) |accepted, done| if (accepted != null and done == null) return false;
            if (case.expect.fault and injection.has_acted() and self.local.faults == 0) return false;
            return !self.measuring;
        }

        fn window(self: *const Self, wanted: cases.Window) Request {
            return .{ .window = .{ .start = self.origin + wanted.start, .duration = wanted.duration } };
        }

        fn attempt(self: *Self, request: Request) Interface.Error!void {
            const section = request.section() orelse {
                const measured = injection.measure(false);
                defer _ = injection.measure(measured);
                return insist(self.radio, &request, self, host.now);
            };
            const outer = injection.enter(section);
            defer _ = injection.enter(outer);
            return insist(self.radio, &request, self, host.now);
        }

        fn open(self: *Self, setup: *const cases.Setup) Interface.Error!void {
            switch (setup.listen) {
                .channel => {},
                .other_channel => try self.attempt(.{ .receive = protocol.other_channel }),
                .off => try self.attempt(.{ .rx_on_when_idle = false }),
            }
            if (setup.csl) |csl| {
                try self.radio.set_csl(.{ .period = csl.period, .peer = .{
                    .short = Party.peer.short(),
                    .extended = protocol.peer_extended,
                } });
                try self.radio.set_csl_sample_time(self.origin + csl.sample);
            }
            if (setup.windows[0]) |first| try self.attempt(self.window(first));
        }

        fn launch(self: *Self, wanted: *const cases.Transmit, index: u8) void {
            const frame = wanted.frame_of(index);
            var bytes: [protocol.max_frame_len]u8 = undefined;
            const layout = frame.build(&bytes);
            self.headers[index] = .{ .len = @intCast(layout.payload), .counter_at = @intCast(layout.aux + 1) };
            @memcpy(self.headers[index].bytes[0..layout.payload], bytes[0..layout.payload]);
            self.wake() catch {
                self.local.refused = true;
                return;
            };
            self.attempt(.{ .transmit = &.{
                .bytes = bytes[0..layout.len],
                .channel = protocol.channel,
                .csma_ca = wanted.csma,
                .max_csma_backoffs = wanted.backoffs,
                .max_frame_retries = wanted.retries,
                .tx_at_us = if (wanted.lead != null) self.origin + wanted.at else null,
                .tx_power = wanted.power,
                .security = if (frame.level != 0) .assign_counter else .none,
                .receive_after = wanted.receive_after,
            } }) catch {
                self.local.refused = true;
                return;
            };
            self.local.accepted[index] = self.elapsed();
        }

        /// The trial can have disabled the driver before it sends.
        fn wake(self: *Self) Interface.Error!void {
            if (!self.disabled) return;
            self.disabled = false;
            try self.attempt(.enable);
            try self.attempt(.{ .rx_on_when_idle = true });
        }

        fn perform(self: *Self, what: cases.Call.What) Local.Called {
            const before = self.elapsed();
            var failure: ?anyerror = null;
            self.do(what) catch |reason| {
                failure = reason;
            };
            return .{ .before = before, .after = self.elapsed(), .failure = failure };
        }

        fn do(self: *Self, what: cases.Call.What) Interface.Error!void {
            const radio = self.radio;
            switch (what) {
                .hop => try self.attempt(.{ .receive = protocol.other_channel }),
                .scan, .glance => {
                    try self.attempt(.{ .scan = if (what == .scan) cases.scan_us else 1 });
                    self.measuring = true;
                },
                .cca => {
                    try self.attempt(.cca);
                    self.measuring = true;
                },
                .sleep, .disable => {
                    if (what == .disable) self.disabled = true;
                    // Once: a stop is never busy.
                    const measured = injection.measure(false);
                    defer _ = injection.measure(measured);
                    try if (what == .sleep) radio.sleep() else radio.disable();
                },
                .move_short => radio.set_short_address(Party.dut_moved.short()),
                .move_extended => radio.set_extended_address(Party.dut_moved_extended.address().?.extended),
                .promiscuous_on => radio.set_promiscuous(true),
                .accept_unaddressed_on => try radio.set_accept_unaddressed(true),
                .coordinator_on => radio.set_pan_coordinator(true),
                .forget_child => try radio.remove_src_match(Party.child.address().?),
                .add_other_child => try radio.add_src_match(Party.other_child.address().?),
                .deliver_bad_fcs_on => try radio.set_deliver_bad_fcs(true),
                .aes => self.local.aes = known_answers(),
            }
        }

        /// The foreground shares the engine with the driver's callbacks.
        fn known_answers() bool {
            // FIPS 197, C.1.
            const key = [16]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f };
            const input = [16]u8{ 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff };
            const answer = [16]u8{ 0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30, 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a };
            for (0..10) |_| {
                var output: [16]u8 = undefined;
                (host.Cipher{ .key = key }).encrypt(&output, &input) catch return false;
                if (!std.mem.eql(u8, &output, &answer)) return false;
            }
            return true;
        }

        // Events

        /// Takes one event, or false if there is none.
        fn poll(self: *Self) bool {
            const event = self.radio.poll() orelse return false;
            const local = self.local;
            var request: u8 = 0;
            while (request < local.done.len and local.done[request] != null) request += 1;
            switch (event) {
                .rx => |*frame| self.record(frame),
                .rx_error => |reason| switch (reason) {
                    .fcs => local.fcs_errors +|= 1,
                    .overrun => local.overruns +|= 1,
                    .aborted => local.aborts +|= 1,
                },
                .tx_started => |started| local.start(.{ .request = request, .attempt = started.attempt, .at = self.relative(started.timestamp_us) }),
                .tx_done => |*done| {
                    if (request == local.done.len or local.accepted[request] == null) {
                        local.extra_done +|= 1;
                        return true;
                    }
                    local.done[request] = .{
                        .status = done.status,
                        .at = if (done.timestamp_us == 0) null else self.relative(done.timestamp_us),
                        .read_at = self.elapsed(),
                        .counter = if (done.sent_header) |header| self.headers[request].counter_of(header) else null,
                        .ack = if (done.ack) |*ack| protocol.ack_check(ack.bytes) else null,
                    };
                },
                .energy_scan_done => |level| {
                    self.measuring = false;
                    local.level = level;
                },
                .energy_scan_failed => {
                    self.measuring = false;
                    local.no_result = true;
                },
                .cca_done => |answer| {
                    self.measuring = false;
                    if (answer) |clear| local.clear = clear else |_| local.no_result = true;
                },
                .fault => |fault| {
                    // What was lost stays lost, and the driver starts again without it.
                    injection.disarm();
                    self.faulted = true;
                    self.disabled = true;
                    self.measuring = false;
                    local.faults +|= 1;
                    if (local.reason == null) local.reason = fault.reason;
                },
            }
            return true;
        }

        fn record(self: *Self, frame: *const Interface.RxFrame) void {
            var rx: Local.Rx = .{
                .sequence = null,
                .at = self.relative(frame.timestamp_us),
                .fcs_ok = frame.fcs_ok,
                .ack_sent = frame.ack_sent,
                .pending = frame.acked_with_frame_pending,
                .counter = if (frame.ack_security) |security| security.frame_counter else null,
                .rssi = frame.rssi,
            };
            if (frame.fcs_ok) {
                // Other networks can be on the channel as well.
                const header = mac.frame.parse(frame.bytes) catch return;
                if (header.frame_type == .ack) return;
                const from = header.source_pan orelse header.destination_pan orelse return;
                if (from != protocol.pan and from != protocol.other_pan) return;
                // A late answer of the peer to an earlier question.
                if (protocol.Message.decode(frame.bytes, .peer, .dut) != null) return;
                rx.sequence = header.sequence;
            }
            const index = self.local.rx_count;
            self.local.receive(rx);
            if (index == self.local.rx_count) return;
            const kept = &self.frames[index];
            kept.len = @intCast(frame.bytes.len);
            @memcpy(kept.bytes[0..frame.bytes.len], frame.bytes);
        }
    };
}

/// Everything in front of the payload of a request, with zeros for the counter.
const Header = struct {
    /// The longest has two PANs and extended addresses, the auxiliary header, and the
    /// identifier of a command.
    bytes: [32]u8 = undefined,
    len: u8,
    counter_at: u8,

    /// The counter of what the driver says that it has sent, or null if that is not
    /// this header.
    fn counter_of(self: *const Header, sent: []const u8) ?u32 {
        const wanted = self.bytes[0..self.len];
        const at: usize = self.counter_at;
        if (sent.len != wanted.len or at + 4 > sent.len) return null;
        if (!std.mem.eql(u8, sent[0..at], wanted[0..at]) or !std.mem.eql(u8, sent[at + 4 ..], wanted[at + 4 ..])) return null;
        return std.mem.readInt(u32, sent[at..][0..4], .little);
    }
};
