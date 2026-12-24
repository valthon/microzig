//! Runs every exchange of `selftest_ieee802154_timed_rxafter` on the host, with
//! the peer's own plan code. Both radios are models of what the 802.15.4 radio
//! interface promises, a microsecond a step, on a channel that loses nothing. The
//! peer's also takes the time that its CPU needs between two frames, and the
//! DUT's the time that a call, a terminal and a refused launch take. So an
//! exchange that is not `right` here has a mistake in its plan or its calls.
//! The models say nothing about either driver.
const std = @import("std");
const drivers = @import("drivers");
const protocol = @import("ieee802154_timed_peer");
const launch = @import("timed_launch_verdict.zig");
const verdict = @import("timed_rxafter_verdict.zig");
const exchange = @import("timed_rxafter_exchange.zig");
const Radio = drivers.base.IEEE802154_Radio;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const shr_us = 160;
const symbol_us = 16;
const turnaround_us = 12 * symbol_us;
const ack_wait_us = 54 * symbol_us;
/// The DUT's MAC can report a missing ACK this late.
const late_report_us = 1_725;
const cca_us = 8 * symbol_us;
/// From a timed TX's launch to its SFD, without a CCA.
const launch_to_sfd_us = 203;

/// A frame on air.
const Air = struct {
    source: u16,
    channel: u8,
    sfd_us: u64,
    len: u8,
    bytes: [protocol.max_frame_len]u8,

    fn begin_us(self: *const Air) u64 {
        return self.sfd_us - shr_us;
    }

    fn end_us(self: *const Air) u64 {
        return self.sfd_us + verdict.air_us(self.len);
    }

    fn frame(self: *const Air) []const u8 {
        return self.bytes[0..self.len];
    }

    fn is_ack(self: *const Air) bool {
        return self.len == 3;
    }

    fn destination(self: *const Air) u16 {
        return std.mem.readInt(u16, self.bytes[5..7], .little);
    }
};

const World = struct {
    now: u64 = 0,
    air: [512]Air = undefined,
    sent: usize = 0,
    dut: Node,
    peer_node: Node,
    peer: protocol.Peer(*Node),
    /// The driver stops the DUT's next launch.
    hold: bool = false,

    fn init(self: *World) void {
        self.* = .{
            .dut = .{ .world = self, .address = protocol.dut, .timed_lead_us = 330, .untimed_lead_us = 474, .driver = .measured },
            .peer_node = .{
                .world = self,
                .address = protocol.peer,
                .timed_lead_us = 653,
                .untimed_lead_us = 230,
                .clock_offset = 7_654_321,
                .cpu = .{ .commit_hold_us = 60, .delivery_us = 345, .resubmit_us = 930 },
            },
            .peer = .{ .radio = &self.peer_node },
        };
        self.peer_node.receive(protocol.channel) catch unreachable;
        // It listens before the DUT starts.
        self.now = 1_000;
    }

    fn send(self: *World, source: u16, channel: u8, sfd_us: u64, bytes: []const u8) usize {
        const air = &self.air[self.sent];
        air.* = .{ .source = source, .channel = channel, .sfd_us = sfd_us, .len = @intCast(bytes.len), .bytes = undefined };
        @memcpy(air.bytes[0..bytes.len], bytes);
        self.sent += 1;
        return self.sent - 1;
    }

    /// Whether another sender is on `channel` between the two times.
    fn is_busy(self: *const World, source: u16, channel: u8, from: u64, to: u64) bool {
        for (self.air[0..self.sent]) |*air| {
            if (air.source != source and air.channel == channel and air.begin_us() < to and air.end_us() > from) return true;
        }
        return false;
    }

    fn step(self: *World) !void {
        self.now += 1;
        self.dut.step();
        self.peer_node.step();
        self.peer.service() catch |err| if (err != error.Busy) return err;
    }
};

/// One radio.
const Node = struct {
    world: *World,
    address: u16,
    /// A timed TX takes the radio this long before its SFD.
    timed_lead_us: u64,
    /// From the call to an untimed SFD, without a CCA.
    untimed_lead_us: u64,
    clock_offset: u64 = 0,
    cpu: Processor = .{},
    driver: Driver = .{},
    /// Until when a call masks the interrupts.
    masked_until_us: u64 = 0,
    /// Until when a frame's delivery occupies the CPU.
    delivering_until_us: u64 = 0,
    ended_us: u64 = 0,

    persistent: u8 = protocol.channel,
    idle_rx: bool = true,
    /// An explicit receive. With the idle policy off it ends with one frame.
    requested: bool = false,
    /// The receiver's channel, and since when it is on.
    on: ?u8 = null,
    on_since: u64 = 0,
    receiving: ?usize = null,
    acking: ?struct { data: usize, ack: usize } = null,
    tx: ?Tx = null,
    events: [16]Radio.Event = undefined,
    head: usize = 0,
    tail: usize = 0,

    /// The longest times of the peer's image, by an instruction-level model of
    /// it.
    const Processor = struct {
        /// A foreground call keeps a timed TX's commitment waiting.
        commit_hold_us: u64 = 0,
        /// From a frame's end until it is queued and the launch can be armed.
        delivery_us: u64 = 0,
        /// From a TX's end until the foreground has polled it, listens again
        /// and has submitted the next one.
        resubmit_us: u64 = 0,
    };

    /// The times of the DUT's driver (esp-openthread.md table 5).
    const Driver = struct {
        /// From a terminal to its interrupt's entry.
        latency_us: u64 = 0,
        /// From that entry to the receiver's start.
        terminal_us: u64 = 0,
        /// From the end of a frame to the MAC's report that its ACK did not come.
        report_us: u64 = ack_wait_us,
        /// The driver stops the wait for an ACK this long after it has seen the
        /// frame's end, if the MAC did not report first.
        watchdog_us: ?u64 = null,
        /// The same as `terminal_us` when the driver stopped the wait.
        unanswered_us: u64 = 0,
        /// From the call to the refusal of a launch that is already too late,
        /// its interrupt's latency included.
        refusal_us: u64 = 0,
        /// The driver stamps a TX SFD this long before a receiver's latch.
        latch_us: u64 = 0,
        /// From RX on to a receiver that can find a preamble.
        rx_ramp_us: u64 = 130,

        /// About what the slower chip takes.
        const measured: Driver = .{
            .terminal_us = 84,
            .report_us = late_report_us,
            .watchdog_us = ack_wait_us + 320,
            .unanswered_us = 144,
            .refusal_us = 220,
            .latch_us = 38,
        };
        /// The longest that the design allows.
        const longest: Driver = .{
            .latency_us = 64,
            .terminal_us = 93,
            .report_us = late_report_us,
            .watchdog_us = ack_wait_us + 320,
            .unanswered_us = 159,
            .refusal_us = 316,
            .latch_us = 38,
            .rx_ramp_us = 146,
        };
    };

    const Tx = struct {
        bytes: [protocol.max_frame_len]u8,
        len: u8,
        channel: u8,
        cca: bool,
        receive_after: bool,
        sfd_us: u64,
        lead_us: u64,
        held: bool,
        /// The driver's time of its SFD.
        stamp_us: u64 = 0,
        stage: union(enum) { refusing: u64, queued, launching, on_air: usize, awaiting_ack: struct { report: u64, watchdog: u64 } } = .queued,

        fn sequence(self: *const Tx) u8 {
            return self.bytes[2];
        }
    };

    pub fn now_us(self: *Node) u64 {
        return self.world.now + self.clock_offset;
    }

    pub fn state(self: *Node) Radio.State {
        if (self.tx != null) return .transmit;
        return if (self.on != null) .receive else .sleep;
    }

    pub fn poll(self: *Node) ?Radio.Event {
        if (self.head == self.tail) return null;
        defer self.head += 1;
        return self.events[self.head % self.events.len];
    }

    fn push(self: *Node, event: Radio.Event) void {
        self.events[self.tail % self.events.len] = event;
        self.tail += 1;
        std.debug.assert(self.tail - self.head <= self.events.len);
    }

    pub fn receive(self: *Node, channel: u8) Radio.Error!void {
        if (self.tx != null or self.acking != null or self.receiving != null) return error.Busy;
        self.persistent = channel;
        self.requested = true;
        self.listen_on(channel);
    }

    /// The peer only overhears after a template, which no exchange sends.
    pub fn set_promiscuous(_: *Node, _: bool) void {
        unreachable;
    }

    pub fn sleep(self: *Node) Radio.Error!void {
        if (self.tx) |tx| self.push(.{ .tx_done = .{ .status = .aborted, .timestamp_us = tx.sfd_us } });
        self.tx = null;
        self.requested = false;
        self.listen_on(null);
    }

    pub fn set_rx_on_when_idle(self: *Node, enabled: bool) Radio.Error!void {
        self.idle_rx = enabled;
        if (!enabled) self.requested = false;
        if (self.tx) |*tx| {
            tx.receive_after = false;
        } else if (!enabled) self.listen_on(null);
    }

    pub fn energy_scan(_: *Node, _: u8, _: u32) Radio.Error!void {
        return error.Unsupported;
    }

    pub fn transmit(self: *Node, request: *const Radio.TxRequest) Radio.Error!void {
        if (self.tx != null or self.acking != null) return error.Busy;
        const timed = request.tx_at_us != null;
        const lead_us = if (timed) self.timed_lead_us else self.untimed_lead_us + @as(u64, if (request.csma_ca) cca_us else 0);
        const now = @max(self.world.now, self.ended_us + self.cpu.resubmit_us);
        var tx: Tx = .{
            .bytes = undefined,
            .len = @intCast(request.bytes.len),
            .channel = request.channel,
            .cca = request.csma_ca,
            .receive_after = request.receive_after,
            .sfd_us = if (request.tx_at_us) |at| at - self.clock_offset else now + lead_us,
            .lead_us = lead_us,
            .held = self.address == protocol.dut and self.world.hold,
        };
        @memcpy(tx.bytes[0..request.bytes.len], request.bytes);
        self.requested = false;
        self.tx = tx;
        if (tx.sfd_us < now + lead_us) self.tx.?.stage = .{ .refusing = now + self.driver.refusal_us };
    }

    /// The TX's terminal, and what the receiver does from here on.
    fn finish(self: *Node, status: Radio.TxStatus) void {
        const tx = self.tx.?;
        self.tx = null;
        self.ended_us = self.world.now;
        const on_air = switch (status) {
            .sent, .acked, .no_ack => true,
            else => false,
        };
        if (tx.receive_after) {
            self.persistent = tx.channel;
            self.idle_rx = true;
        }
        const driver = self.driver;
        const stopped = status == .no_ack and self.world.now < tx.stage.awaiting_ack.report;
        const latency_us = if (status == .missed) 0 else driver.latency_us;
        const service_us = latency_us + if (stopped) driver.unanswered_us else driver.terminal_us;
        // The receiver of a sender's ACK wait does not go on.
        if (service_us != 0) self.on = null;
        self.listen_on(if (self.idle_rx) self.persistent else null);
        self.on_since += service_us;
        self.push(.{ .tx_done = .{ .status = status, .timestamp_us = if (on_air) tx.stamp_us + self.clock_offset else 0 } });
    }

    fn listen_on(self: *Node, channel: ?u8) void {
        self.receiving = null;
        if (channel != null and self.on == channel) return;
        self.on = channel;
        self.on_since = self.world.now;
    }

    fn step(self: *Node) void {
        self.step_receiver();
        if (self.tx != null) self.step_tx();
    }

    fn step_receiver(self: *Node) void {
        const world = self.world;
        if (self.acking) |acking| {
            if (world.now < world.air[acking.ack].end_us()) return;
            self.acking = null;
            self.deliver(acking.data, true);
            return;
        }
        const channel = self.on orelse return;
        if (self.receiving) |index| {
            const air = &world.air[index];
            if (world.now < air.end_us()) return;
            self.receiving = null;
            if (!world.is_busy(air.source, channel, air.begin_us(), air.end_us())) self.received(index);
            return;
        }
        for (world.air[0..world.sent], 0..) |*air, i| {
            if (air.source != self.address and air.channel == channel and air.sfd_us == world.now and
                self.on_since + self.driver.rx_ramp_us <= air.begin_us()) self.receiving = i;
        }
    }

    fn received(self: *Node, index: usize) void {
        const world = self.world;
        const air = &world.air[index];
        const awaits_ack = if (self.tx) |tx| tx.stage == .awaiting_ack else false;
        if (air.is_ack()) {
            if (awaits_ack and air.bytes[2] == self.tx.?.sequence()) self.finish(.acked);
            return;
        }
        // While a sender waits for an ACK, other frames are not its.
        if (awaits_ack) return;
        const unicast = air.destination() == self.address;
        if (!unicast and air.destination() != 0xffff) return;
        if (!unicast or air.bytes[0] & 0x20 == 0) return self.deliver(index, false);
        const sfd_us = air.end_us() + turnaround_us + shr_us;
        if (self.tx) |tx| if (sfd_us + verdict.air_us(3) >= tx.sfd_us - tx.lead_us) return self.deliver(index, false);
        self.on = null;
        self.acking = .{ .data = index, .ack = world.send(self.address, air.channel, sfd_us, &.{ 2, 0, air.bytes[2] }) };
    }

    fn deliver(self: *Node, index: usize, ack_sent: bool) void {
        const air = &self.world.air[index];
        self.delivering_until_us = self.world.now + self.cpu.delivery_us;
        const one_shot = self.requested and !self.idle_rx;
        if (one_shot) self.requested = false;
        self.listen_on(if (self.idle_rx or self.requested or self.tx != null) self.persistent else null);
        self.push(.{ .rx = .{
            .bytes = air.frame(),
            .fcs = .{ 0, 0 },
            .channel = air.channel,
            .rssi = -40,
            .lqi = 255,
            .timestamp_us = air.sfd_us + self.clock_offset,
            .ack_sent = ack_sent,
        } });
    }

    fn step_tx(self: *Node) void {
        const tx = &self.tx.?;
        const world = self.world;
        const begin = tx.sfd_us - shr_us;
        if (world.now == tx.sfd_us - self.driver.latch_us) tx.stamp_us = @max(world.now, self.masked_until_us);
        switch (tx.stage) {
            .refusing => |until| if (world.now >= until) self.finish(.missed),
            .queued => if (world.now >= tx.sfd_us - tx.lead_us + self.cpu.commit_hold_us) {
                if (self.acking != null or self.delivering_until_us > tx.sfd_us - launch_to_sfd_us) return self.finish(.missed);
                self.listen_on(null);
                tx.stage = .launching;
            },
            .launching => if (world.now == begin) {
                if (tx.held) return self.finish(.missed);
                if (tx.cca and world.is_busy(self.address, tx.channel, begin - cca_us, begin)) return self.finish(.channel_access_failure);
                tx.stage = .{ .on_air = world.send(self.address, tx.channel, tx.sfd_us, tx.bytes[0..tx.len]) };
            },
            .on_air => |index| {
                if (world.now == tx.sfd_us) self.push(.{ .tx_started = .{ .timestamp_us = tx.sfd_us + self.clock_offset, .attempt = 1 } });
                const end = world.air[index].end_us();
                if (world.now < end) return;
                if (tx.bytes[0] & 0x20 == 0) return self.finish(.sent);
                const driver = self.driver;
                tx.stage = .{ .awaiting_ack = .{
                    .report = end + driver.report_us,
                    .watchdog = if (driver.watchdog_us) |wait| end + driver.latency_us + wait else std.math.maxInt(u64),
                } };
                self.listen_on(tx.channel);
            },
            .awaiting_ack => |wait| if (world.now >= @min(wait.report, wait.watchdog) and self.receiving == null) self.finish(.no_ack),
        }
    }
};

/// The self-test's side, with the calls of its `Session` that an exchange makes.
const DutSession = struct {
    world: *World,
    radio: *Node,
    epoch: u64 = 0,
    token: u8 = 0,
    duration_us: u32 = 0,
    tx: ?struct { status: Radio.TxStatus, at_us: u64 } = null,
    references: [16]Reference = undefined,
    heard: usize = 0,

    const Reference = struct { sequence: u8, ack_sent: bool, at_us: u64 };

    /// What one poll takes on the slower chip, most of it with the interrupts
    /// masked.
    const poll_us = 61;
    const masked_us = 43;

    pub fn poll(self: *DutSession) !void {
        self.radio.masked_until_us = self.world.now + masked_us;
        for (0..poll_us) |_| try self.world.step();
        while (self.radio.poll()) |event| switch (event) {
            .rx => |rx| if (protocol.decode_reference(rx.bytes, self.token)) |sequence| {
                self.references[self.heard] = .{ .sequence = sequence, .ack_sent = rx.ack_sent, .at_us = rx.timestamp_us.? };
                self.heard += 1;
            },
            .tx_done => |done| self.tx = .{ .status = done.status, .at_us = done.timestamp_us.? },
            else => {},
        };
    }

    pub fn wait_until(self: *DutSession, at_us: u64) !void {
        while (self.world.now < at_us) try self.poll();
    }

    fn retry(self: *DutSession, comptime call: []const u8, args: anytype) !void {
        while (true) return @call(.auto, @field(Node, call), .{self.radio} ++ args) catch |err| {
            if (err != error.Busy) return err;
            try self.poll();
            continue;
        };
    }

    pub fn submit(self: *DutSession, request: *const Radio.TxRequest) !void {
        self.tx = null;
        try self.retry("transmit", .{request});
    }

    pub fn listen(self: *DutSession) !void {
        try self.listen_on(protocol.channel);
    }

    pub fn listen_on(self: *DutSession, channel: u8) !void {
        try self.retry("receive", .{channel});
    }

    pub fn start_attempt(self: *DutSession, steps: []const protocol.Step) !bool {
        try self.radio.set_rx_on_when_idle(true);
        try self.listen();
        self.token +%= 1;
        self.heard = 0;
        const plan: protocol.Plan = .init(self.token, steps);
        self.duration_us = plan.duration_us();
        var buffer: [protocol.max_frame_len]u8 = undefined;
        try self.submit(&.{
            .bytes = protocol.encode_command(&buffer, self.token, &.{ .plan = plan }),
            .channel = protocol.channel,
            .csma_ca = false,
            .max_frame_retries = 0,
        });
        while (self.tx == null) try self.poll();
        try expectEqual(.acked, self.tx.?.status);
        self.epoch = self.tx.?.at_us;
        return true;
    }

    pub fn fetch_attempt(self: *DutSession) !void {
        try self.wait_until(self.epoch + self.duration_us + launch.step_us);
    }

    pub fn reference(self: *const DutSession, sequence: u8) ?Reference {
        for (self.references[0..self.heard]) |item| if (item.sequence == sequence) return item;
        return null;
    }

    pub fn deliveries(self: *const DutSession, sequence: u8) usize {
        var count: usize = 0;
        for (self.references[0..self.heard]) |item| count += @intFromBool(item.sequence == sequence);
        return count;
    }

    pub fn find(self: *const DutSession, kind: protocol.Kind, sequence: u8) ?protocol.Entry {
        const peer = &self.world.peer;
        for (peer.log[0..peer.logged]) |entry| if (entry.kind == kind and entry.sequence == sequence) return entry;
        return null;
    }
};

var the_world: World = undefined;

const Bench = struct {
    const clock_read_us = 3;

    pub const Session = DutSession;
    pub const Radio = drivers.base.IEEE802154_Radio;

    /// The time passes with the reads too.
    pub fn now_us() u64 {
        for (0..clock_read_us) |_| the_world.step() catch |err| std.debug.panic("the peer failed: {t}", .{err});
        return the_world.now;
    }

    pub fn hold_next_launch(hold_us: ?u32) void {
        the_world.hold = hold_us != null;
    }

    pub fn anchor_us(s: *DutSession, sequence: u8, expected_us: u64) !?u64 {
        try s.wait_until(expected_us + 2_000);
        return if (s.reference(sequence)) |item| item.at_us else null;
    }
};

test "every exchange is right on a channel that loses nothing" {
    for (std.enums.values(verdict.Exchange)) |kind| for ([_]bool{ true, false }) |timed| for ([_]bool{ true, false }) |receive_after| {
        if (!timed and kind.timed_only()) continue;
        const case: exchange.Case = .{ .exchange = kind, .timed = timed, .receive_after = receive_after };
        the_world.init();
        var s: DutSession = .{ .world = &the_world, .radio = &the_world.dut };
        // The second attempt starts where the first ends, and an untimed one
        // knows its lead.
        for (0..2) |_| {
            const seen = (try exchange.attempt(Bench, &s, case)).?;
            const outcome = verdict.judge(kind, case.listening(), seen);
            errdefer std.debug.print("{any}\n{any}\n", .{ case, seen });
            try std.testing.expectEqualStrings("right", outcome.text());
            try expectEqual(0, the_world.peer.failures);
        }
    };
}

test "after no ACK and after a refused launch the response comes at the driver's bound, not sooner or much later" {
    // The cases that no time of the standard decides.
    const cases = [_]exchange.Case{
        .{ .exchange = .no_ack, .timed = true, .receive_after = true },
        .{ .exchange = .no_ack, .timed = false, .receive_after = true },
        .{ .exchange = .late, .timed = true, .receive_after = true },
    };
    // An early report of the MAC only brings the receiver up sooner.
    for (cases) |case| for ([_]u64{ late_report_us, ack_wait_us }) |report_us| for ([_]u64{ 0, 100 }) |over_us| {
        the_world.init();
        the_world.dut.driver = .longest;
        the_world.dut.driver.report_us = report_us;
        the_world.dut.driver.terminal_us += over_us;
        the_world.dut.driver.unanswered_us += over_us;
        var s: DutSession = .{ .world = &the_world, .radio = &the_world.dut };
        const seen = (try exchange.attempt(Bench, &s, case)).?;
        errdefer std.debug.print("{any}\n{any}\n", .{ case, seen });
        const in_time = over_us == 0 or (case.exchange == .no_ack and report_us == ack_wait_us);
        try std.testing.expectEqualStrings(if (in_time) "right" else "missed", verdict.judge(case.exchange, true, seen).text());
    };
}

test "a peer that cannot deliver a frame within its launch lead does not answer that frame" {
    for ([_]verdict.Exchange{ .sent, .withdrawn }) |kind| for ([_]bool{ true, false }) |timed| {
        the_world.init();
        the_world.peer_node.timed_lead_us = launch_to_sfd_us + 200;
        var s: DutSession = .{ .world = &the_world, .radio = &the_world.dut };
        const case: exchange.Case = .{ .exchange = kind, .timed = timed, .receive_after = true };
        const seen = (try exchange.attempt(Bench, &s, case)).?;
        try expectEqual(verdict.Outcome{ .unusable = .response }, verdict.judge(kind, case.listening(), seen));
        try expect(s.find(.heard, launch.launch_base) != null);
        try expect(s.find(.send_failed, 2) != null);
    };
}

test "the cases fail on a radio without receive_after, and controls on one that always has it" {
    for ([_]bool{ true, false }) |listens| {
        the_world.init();
        var s: DutSession = .{ .world = &the_world, .radio = &the_world.dut };
        // The opposite of what the case expects.
        const seen = (try exchange.attempt(Bench, &s, .{ .exchange = .sent, .timed = true, .receive_after = !listens })).?;
        try expect(verdict.judge(.sent, listens, seen) == .wrong);
    }
}
