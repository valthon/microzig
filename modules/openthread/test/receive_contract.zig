//! Executable reference for the radio platform contract in docs/design/openthread-rcp.md.
//! A poll window is temporary ownership. Accepting Receive behind it promises an
//! ordinary receive on that channel after the window. Only an ordinary, valid
//! reception fulfills that promise. Continuous listening retains its channel
//! after fulfillment, but a later transmit may then choose its own return channel.
//! A later platform Receive replaces the earlier intent regardless of caller.
//! In particular, a SubMac retune is a Receive and a TX fallback alone is not.
const std = @import("std");

pub const Channel = enum { a, b, c };
pub const Event = enum { none, ok, frame, sent, acked, no_ack, cca_fail, aborted, missed, rejected, scan_done };
pub const Observation = struct { listening: ?Channel, event: Event };
pub const Step = enum {
    receive_a,
    receive_b,
    receive_c,
    policy_on,
    policy_off,
    sleep,
    enable,
    disable,
    receive_at,
    window_start,
    window_end,
    scan,
    open_poll,
    retire_poll,
    frame,
    bad_crc,
    filtered,
    tx_sent,
    tx_acked,
    tx_no_ack,
    tx_cca_fail,
    tx_miss,
    tx_fault,
    tx_ack_fault,
    tx_alt_sent,
    tx_alt_miss,
    tx_alt_fault,
    retry_no_ack,
    retry_ack_fault,
    resume_retry,
    fault,
    fault_retune_enable,
    sleep_poll_tx,
    stage_tx,
    admit_tx,
    reject_tx,
};

/// Transport and radio observations in the Nordic Spinel fixture. A lost
/// grant suspends hardware ownership while the accepted receive stays live.
pub const SessionModel = struct {
    pub const Step = enum {
        native_enable,
        idle_while_disabled,
        phy_disable,
        phy_enable,
        gain_grant,
        uart_reset,
        uart_stack_reset,
        quarantine,
        fault_disable,
        fault_reset,
        fault_dtr,
        fault_configuration,
        fault_scan,
        fault_tx,
        fault_tx_before_platform,
        fault_tx_active,
        fault_tx_csma,
        native_disable,
        enable,
        receive,
        lose_grant,
        tx_miss,
        tx_cca_fail,
        tx_grant_loss,
        scan_batch,
        finish_scan,
        dtr_edge,
        bus_reset,
        configuration,
        reopen,
    };
    pub const State = enum { disabled, sleep, receive, energy_scan };

    state: State = .disabled,
    channel: ?u8 = null,
    unavailable: bool = false,

    pub fn advance(self: *SessionModel, step: SessionModel.Step, initial_channel: u8) void {
        switch (step) {
            .quarantine, .fault_disable, .fault_reset, .fault_dtr, .fault_configuration, .fault_scan, .fault_tx, .fault_tx_before_platform, .fault_tx_active, .fault_tx_csma => {
                self.* = .{ .unavailable = true };
            },
            .native_enable, .enable, .phy_enable => {
                if (!self.unavailable and self.state == .disabled) self.* = .{ .state = .sleep };
            },
            .native_disable, .phy_disable, .uart_reset, .uart_stack_reset, .dtr_edge, .bus_reset, .configuration, .reopen => {
                self.* = .{ .unavailable = self.unavailable };
            },
            .receive => if (self.state == .sleep or self.state == .receive) {
                self.* = .{ .state = .receive, .channel = initial_channel };
            },
            .lose_grant, .gain_grant, .idle_while_disabled, .tx_miss, .tx_cca_fail, .tx_grant_loss => {},
            .scan_batch => switch (self.state) {
                .sleep => self.state = .energy_scan,
                .receive => self.* = .{ .state = .energy_scan, .channel = initial_channel + 1 },
                .disabled, .energy_scan => {},
            },
            .finish_scan => if (self.state == .energy_scan) {
                self.state = .receive;
                self.channel = self.channel orelse initial_channel;
            },
        }
    }
};

pub const Model = struct {
    enabled: bool = true,
    streaming: bool = false,
    listening: ?Channel = null,
    requested_channel: Channel = .a,
    window: enum { none, pending, active } = .none,
    idle_enabled: bool = false,
    poll_open: bool = false,
    after_poll: bool = false,
    owed_receive: bool = false,
    staged: enum { none, first, retry } = .none,
    staged_sleep: bool = false,

    fn retire_poll(self: *Model) void {
        if (self.after_poll) {
            self.listening = .a;
            self.owed_receive = true;
        }
        self.after_poll = false;
        self.poll_open = false;
    }

    pub fn allows(self: Model, step: Step) bool {
        if (!self.enabled) return step == .enable or step == .disable;
        switch (self.window) {
            .pending => return step == .sleep or step == .disable or step == .window_start,
            .active => return step == .sleep or step == .disable or step == .window_end or
                step == .frame or step == .bad_crc or step == .filtered,
            .none => {},
        }
        if (self.staged != .none) return switch (step) {
            .sleep, .disable, .policy_off => true,
            .policy_on => self.listening != null and !self.idle_enabled,
            .admit_tx, .reject_tx => self.staged == .first,
            .resume_retry => self.staged == .retry,
            else => false,
        };
        return switch (step) {
            // These traces turn the policy on while RX has a selected channel.
            .policy_on => (self.listening != null or self.after_poll) and !self.idle_enabled,
            .policy_off => true,
            .open_poll => !self.idle_enabled and !self.poll_open,
            .retire_poll => self.poll_open,
            .enable, .window_start, .window_end => false,
            .receive_at => !self.poll_open and self.listening == null and !self.idle_enabled,
            // The Spinel scan handler explicitly returns to PHY_CHAN. Use
            // states where this agrees with the HAL's independent resume.
            .scan => if (self.poll_open) self.after_poll and self.requested_channel == .a else self.listening == self.requested_channel,
            .frame, .bad_crc, .filtered => self.poll_open or self.listening != null,
            .stage_tx => !self.poll_open,
            .admit_tx, .reject_tx, .resume_retry => false,
            .retry_no_ack, .retry_ack_fault => self.idle_enabled,
            .fault_retune_enable => self.streaming and !self.idle_enabled and self.listening == .a and !self.poll_open,
            else => true,
        };
    }

    fn receive(self: *Model, target: Channel) void {
        if (self.poll_open and target == .a) {
            self.after_poll = true;
        } else {
            if (self.listening != target or self.poll_open) self.owed_receive = false;
            self.poll_open = false;
            self.after_poll = false;
            self.listening = target;
        }
    }

    pub fn advance(self: *Model, step: Step) Observation {
        const event: Event = switch (step) {
            .receive_a, .receive_b, .receive_c => blk: {
                const target: Channel = switch (step) {
                    .receive_a => .a,
                    .receive_b => .b,
                    .receive_c => .c,
                    else => unreachable,
                };
                self.streaming = true;
                self.requested_channel = target;
                self.receive(target);
                break :blk .ok;
            },
            .policy_on, .policy_off => blk: {
                if (self.idle_enabled and step == .policy_off) {
                    self.listening = null;
                    self.owed_receive = false;
                    self.after_poll = false;
                }
                self.idle_enabled = step == .policy_on;
                break :blk .ok;
            },
            .sleep => blk: {
                self.streaming = false;
                self.staged_sleep = self.staged != .none;
                self.listening = null;
                self.poll_open = false;
                self.after_poll = false;
                self.owed_receive = false;
                break :blk .ok;
            },
            .enable => blk: {
                self.enabled = true;
                break :blk .ok;
            },
            .disable => blk: {
                self.enabled = false;
                self.streaming = false;
                self.staged = .none;
                self.staged_sleep = false;
                self.window = .none;
                self.listening = null;
                self.poll_open = false;
                self.after_poll = false;
                self.owed_receive = false;
                break :blk .ok;
            },
            .receive_at => blk: {
                self.window = .pending;
                break :blk .ok;
            },
            .window_start => blk: {
                self.window = .active;
                break :blk .none;
            },
            .window_end => blk: {
                self.window = .none;
                break :blk .none;
            },
            .scan => blk: {
                self.retire_poll();
                break :blk .scan_done;
            },
            .open_poll => blk: {
                self.poll_open = true;
                break :blk .none;
            },
            .retire_poll => blk: {
                self.retire_poll();
                break :blk .none;
            },
            .frame => blk: {
                if (!self.poll_open) {
                    self.owed_receive = false;
                    if (!self.idle_enabled) self.listening = null;
                }
                break :blk .frame;
            },
            .bad_crc, .filtered => .none,
            .admit_tx, .resume_retry, .tx_sent, .tx_acked, .tx_no_ack, .tx_cca_fail, .tx_miss, .tx_fault, .tx_ack_fault, .tx_alt_sent, .tx_alt_miss, .tx_alt_fault => blk: {
                const missed = step == .tx_miss or step == .tx_alt_miss;
                const faulted = step == .tx_fault or step == .tx_ack_fault or step == .tx_alt_fault;
                const no_air = missed or step == .tx_cca_fail;
                const idle_rx = self.idle_enabled and !self.staged_sleep;
                self.staged = .none;
                self.staged_sleep = false;
                if (!missed or idle_rx) self.retire_poll();
                if (idle_rx and !self.owed_receive and (!(faulted or no_air) or self.listening == null)) {
                    self.listening = .b;
                }
                if (idle_rx and (step == .tx_alt_sent or step == .tx_alt_miss or step == .tx_alt_fault))
                    self.receive(.c);
                break :blk switch (step) {
                    .admit_tx, .tx_sent, .tx_alt_sent => .sent,
                    .tx_acked => .acked,
                    .tx_no_ack, .tx_ack_fault, .tx_alt_fault, .resume_retry => .no_ack,
                    .tx_cca_fail => .cca_fail,
                    .tx_miss, .tx_alt_miss => .missed,
                    .tx_fault => .aborted,
                    else => unreachable,
                };
            },
            .retry_no_ack, .retry_ack_fault => blk: {
                self.retire_poll();
                // StartTimerForBackoff issues Receive on the TX channel.
                self.receive(.b);
                self.staged = .retry;
                break :blk .none;
            },
            .sleep_poll_tx => blk: {
                _ = self.advance(.sleep);
                break :blk .acked;
            },
            .fault_retune_enable => blk: {
                self.requested_channel = .b;
                self.receive(.b);
                self.idle_enabled = true;
                break :blk .ok;
            },
            .fault => blk: {
                self.retire_poll();
                break :blk .none;
            },
            .stage_tx => blk: {
                self.staged = .first;
                break :blk .none;
            },
            .reject_tx => blk: {
                self.staged = .none;
                self.staged_sleep = false;
                break :blk .rejected;
            },
        };
        return .{
            .listening = if (self.poll_open or self.window == .active) .a else self.listening,
            .event = event,
        };
    }
};

const depth = 8;
const seeds = 4096;
const actions = std.enums.values(Step);
const prefixes: []const []const Step = &.{
    &.{},
    &.{ .open_poll, .receive_a, .policy_on, .retire_poll, .frame },
    &.{ .open_poll, .receive_a, .policy_on },
    &.{ .receive_a, .stage_tx, .policy_on, .reject_tx, .frame },
    &.{ .open_poll, .receive_a, .bad_crc, .filtered, .retire_poll },
    &.{ .receive_at, .sleep, .window_start, .sleep, .frame, .window_end },
    &.{ .open_poll, .receive_a, .scan, .policy_on, .frame },
    &.{ .receive_at, .window_start, .disable, .enable },
    &.{ .receive_a, .stage_tx, .policy_on, .admit_tx, .frame },
    &.{ .open_poll, .receive_a, .policy_on, .tx_fault, .tx_miss, .frame, .tx_sent },
    &.{ .open_poll, .receive_a, .policy_on, .tx_alt_sent, .fault, .frame },
    &.{ .open_poll, .receive_a, .policy_on, .tx_alt_miss, .fault, .frame },
    &.{ .open_poll, .receive_a, .policy_on, .tx_alt_fault, .tx_miss, .frame },
    &.{ .open_poll, .receive_a, .policy_on, .tx_ack_fault, .tx_miss, .frame },
    &.{ .open_poll, .receive_a, .policy_on, .retry_no_ack, .resume_retry, .fault },
    &.{ .open_poll, .receive_a, .policy_on, .retry_ack_fault, .resume_retry, .fault },
    &.{ .receive_a, .policy_on, .stage_tx, .sleep, .admit_tx },
    &.{ .receive_a, .policy_on, .stage_tx, .disable, .enable, .receive_c },
    &.{ .open_poll, .receive_a, .receive_c, .fault, .frame },
    &.{ .receive_a, .fault_retune_enable, .frame, .fault, .frame },
    &.{ .receive_a, .sleep_poll_tx, .receive_b },
    &.{ .receive_a, .policy_on, .tx_miss, .frame },
    &.{ .receive_a, .policy_on, .tx_cca_fail, .frame },
    &.{ .receive_a, .policy_on, .tx_fault, .frame },
    &.{ .receive_a, .policy_on, .tx_alt_miss, .frame },
};

/// Compare every prefix of deterministic traces, stopping at the first
/// disagreement so that later inputs need not run on an invalid test state.
pub fn check(comptime Fixture: type) !void {
    var mismatches: usize = 0;
    var compared: usize = 0;
    var failure_by_action: [actions.len]usize = @splat(0);
    var coverage: std.StaticBitSet(actions.len) = .empty;
    for (0..seeds) |seed| {
        var random = std.Random.DefaultPrng.init(0x51_154 + seed);
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        var oracle: Model = .{};
        var trace: [depth]Step = undefined;
        const prefix = prefixes[seed % prefixes.len];
        for (0..depth) |index| {
            const step = if (index < prefix.len) prefix[index] else pick(oracle, random.random());
            std.debug.assert(oracle.allows(step));
            trace[index] = step;
            coverage.set(@backingInt(step));
            const expected = oracle.advance(step);
            const actual = fixture.step(step) catch |err| {
                if (failure_by_action[@backingInt(step)] == 0) std.debug.print("radio trace {d} {any}: {s}\n", .{ seed, trace[0 .. index + 1], @errorName(err) });
                failure_by_action[@backingInt(step)] += 1;
                mismatches += 1;
                break;
            };
            compared += 1;
            if (!std.meta.eql(expected, actual)) {
                if (failure_by_action[@backingInt(step)] == 0) std.debug.print("radio trace {d} {any}: expected {any}, got {any}\n", .{
                    seed, trace[0 .. index + 1], expected, actual,
                });
                failure_by_action[@backingInt(step)] += 1;
                mismatches += 1;
                break;
            }
        }
    }
    std.debug.print("receive contract: {d} traces, {d} comparisons, {d} first divergences\n", .{ seeds, compared, mismatches });
    for (actions, failure_by_action) |action, failures|
        if (failures != 0) std.debug.print("  {s}: {d}\n", .{ @tagName(action), failures });
    try std.testing.expectEqual(@as(usize, 0), mismatches);
    try std.testing.expectEqual(actions.len, coverage.count());
}

fn pick(model: Model, random: std.Random) Step {
    var choices: [actions.len]Step = undefined;
    var count: usize = 0;
    for (actions) |action| {
        if (model.allows(action)) {
            choices[count] = action;
            count += 1;
        }
    }
    return choices[random.uintLessThan(usize, count)];
}
