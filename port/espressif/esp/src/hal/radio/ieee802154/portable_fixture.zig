//! Host register fixture. Only the script and applied actions drive the MAC.
const std = @import("std");
const Radio = @import("drivers").base.IEEE802154_Radio;
const core = @import("portable_core.zig");
const ref = @import("reference_model.zig");
const header = @import("header.zig");
const hw_events = @import("portable_events.zig");
const enhanced_mac = @import("portable_enhanced.zig");
const ack_first = @import("portable_ack_first.zig");
const Witness = @import("portable_ack_witness.zig").Witness;

pub const Ack = struct {
    arm: u32,
    slot: u8,
    bytes: [ref.max_ack_frame_len]u8 = @splat(0),
    len: u8,
    autonomous: bool,
    power: i8,
    done: bool = false,
    lost: bool = false,
};

pub const LaunchMutation = enum { omit_event_masks, zero_tx_power, disable_ack_wait, corrupt_measurement };

pub const Mac = struct {
    launch_mutation: ?LaunchMutation = null,
    state: core.State = .{},
    script: []const ref.Injection = &.{},
    cursor: usize = 0,
    trace: [128]ref.Obligation = undefined,
    trace_len: usize = 0,
    expected: []const ref.Obligation = &.{},
    checkpoints: []const ref.Checkpoint = &.{},
    checkpoint_cursor: usize = 0,
    wrong_checkpoint: bool = false,
    bindings: ref.DMA_Bindings = .{},
    calls: usize = 0,
    arm: u32 = 0,
    now: u64 = 0,
    entropy: u32 = 1,
    producer: core.Phase = .D,
    latched: core.Bits = .{},
    retired: [16]core.ProducerLatches = undefined,
    retired_len: usize = 0,
    sampled_retired: [16]core.ProducerLatches = undefined,
    sampled_retired_len: usize = 0,
    rx_reason: u8 = 0,
    tx_reason: u8 = 0,
    rx_active: bool = false,
    tx_active: bool = false,
    rx_finished: bool = false,
    peer_finished: bool = false,
    peer_active: ?bool = true,
    software_peer_timeout: bool = false,
    peak: i8 = 0,
    clear: bool = false,
    rssi: ?i8 = null,
    rssi_offset: i8 = 0,
    pending_bit: ?bool = null,
    ack_power: i8 = 0,
    crc: bool = true,
    dma_rx: ?u8 = null,
    dma_peer: ?u8 = null,
    filter: core.wire.Filter = .{},
    channel: u8 = 11,
    auto_ack: bool = false,
    event_mask: core.Bits = .{},
    ack_wait_us: u32 = 0,
    tx_end_us: ?u64 = null,
    missing_route: bool = false,
    verified: bool = true,
    quiescent: bool = true,
    reset_verified: bool = true,
    failure: ?Radio.FaultReason = null,
    stop_progress: enum { idle, issued, returned } = .idle,
    read_while_stopping: bool = false,
    waiting_for_retirement: bool = false,
    clear_before_reuse: bool = true,
    reused_early: bool = false,
    enhanced_dma: bool = false,
    dma_fenced: bool = false,
    modem_dma_mode: ?*const volatile u32 = null,
    modem_dma_denied: bool = false,
    timer1_armed: bool = false,
    timer_generation: [2]u32 = @splat(0),
    latched_generation: [2]u32 = @splat(0),
    launch_before_deadline: bool = false,
    acks: [64]Ack = undefined,
    ack_count: usize = 0,
    ack_index: ?usize = null,
    hook_id: ?u8 = null,
    wake_count: usize = 0,
    last_wake: ?u8 = null,
    software_busy_slots: usize = 0,
    /// The fixture publishes no clock faults; TestMac covers C1 on `now1`
    /// and `now2` (esp-openthread.md table 3, fault row).
    clock_fault: bool = false,
    /// The timed-launch call's skew, in 1/16 us, and the TIMER0 overflow latch.
    launch_skew_ticks: u64 = 0,
    clock_ticks: u4 = 0,
    launch_latch: bool = false,
    launch_routed: bool = false,
    samples: ack_first.Samples = .{},
    witness: if (core.enhanced) Witness else void = if (core.enhanced) .{} else {},

    pub fn begin_service(self: *Mac) void {
        self.samples.begin_service();
    }

    pub fn end_service(self: *Mac, state: *const core.State, comptime _: anytype) void {
        self.samples.look(self, state);
    }

    pub fn poll_latches(self: *const Mac) hw_events.Events {
        return .encode(self.latched);
    }

    pub fn raw_ticks(self: *const Mac) ack_first.Ticks {
        return @truncate(self.now *% ack_first.ticks_per_us +% self.clock_ticks);
    }

    pub fn clock(self: *Mac) u64 {
        if (core.enhanced) self.witness.disturb();
        return self.now;
    }

    pub fn clock_phase(self: *const Mac) u4 {
        return self.clock_ticks;
    }

    pub fn launch_route(self: *Mac, enable: bool, _: bool) void {
        self.launch_routed = enable;
    }

    pub fn launch_timers(self: *Mac, _: u32, _: u32, generation: u32) void {
        self.timer_generation[1] = generation;
        self.timer1_armed = true;
        self.now +%= self.launch_skew_ticks / 16;
        self.clock_ticks = @intCast(self.launch_skew_ticks % 16);
    }

    /// The skew path: TIMER0 stopped and the route off; STOP in the ramp
    /// when the overflow latch is read set.
    pub fn launch_halt(self: *Mac, read_latch: bool) bool {
        self.launch_routed = false;
        return read_latch and self.launch_latch;
    }

    pub fn note_software_busy_slot(self: *Mac) void {
        self.software_busy_slots += 1;
    }

    pub fn dispatch(self: *Mac, input: ?ref.Call, script: []const ref.Injection) !ref.Reply {
        self.calls += 1;
        self.trace_len = 0;
        self.checkpoint_cursor = 0;
        self.wrong_checkpoint = false;
        self.cursor = 0;
        self.script = script;
        self.reach(.mask);
        self.begin_service();
        var event: ?Radio.Event = null;
        // portable.zig:submit_tx refuses a TX in its first masked section,
        // before staging or dispatch, when the radio is disabled or the
        // staging slot is held.
        const refused: ?Radio.Error = if (input) |c| self.tx_refusal(c) else null;
        const call = if (refused != null) null else if (input) |c| self.translate(c) else null;
        const reply: core.Reply = if (refused) |err|
            .{ .failure = err }
        else
            self.state.dispatch(self, if (call) |*c| c else null, &event);
        if (input != null and input.? == .init and reply == .ok) {
            self.arm = 0;
            self.channel = 11;
            self.timer_generation = @splat(0);
            self.latched_generation = @splat(0);
            self.latched = .{};
            self.retired_len = 0;
            self.dma_rx = null;
            self.dma_peer = null;
            self.hook_id = null;
            self.bindings = .{};
            // As `Radio.init` in a qualified image.
            if (comptime core.enhanced) self.state.extension().timed.offered = true;
        }
        self.reach(.commit);
        self.end_service(&self.state, .call);
        self.reach(.unmask);
        // As `Radio.poll`.
        if (comptime core.enhanced) core.State.fill_fcs(&event);
        try std.testing.expectEqual(self.script.len, self.cursor);
        if (self.wrong_checkpoint or self.checkpoint_cursor != self.checkpoints.len)
            return error.BoundaryPrefix;
        try self.validate_registers();
        if (input != null and input.? == .poll) return .{ .event = event };
        return switch (reply) {
            .ok => if (input != null and input.? == .view) .{ .value = self.state.installed } else .ok,
            .failure => |err| .{ .failure = err },
            .time => |time| .{ .time = time },
            .sample => |sample| .{ .sample = sample },
            .state => |state| .{ .state = state },
            .value => |value| .{ .value = value },
            .fault => |fault| .{ .fault = fault },
            .capabilities => |caps| .{ .capabilities = caps },
        };
    }

    pub fn validate_registers(self: *const Mac) error{ PrematureReuse, UnboundedProducer, ReadDuringStop, MissingEventRoute, ModemDmaDenied, WorkBeforeAck }!void {
        if (core.enhanced and self.witness.failure != null) {
            std.debug.print("before the ACK: {t}\n", .{self.witness.failure.?});
            return error.WorkBeforeAck;
        }
        if (self.modem_dma_denied) return error.ModemDmaDenied;
        if (self.read_while_stopping) return error.ReadDuringStop;
        if (self.reused_early) return error.PrematureReuse;
        if (self.launch_before_deadline) return error.UnboundedProducer;
        if (self.missing_route) return error.MissingEventRoute;
    }

    fn notify(_: ?*anyopaque) void {}

    fn tx_refusal(self: *const Mac, call: ref.Call) ?Radio.Error {
        if (call != .tx) return null;
        if (self.state.phase == .D) return error.InvalidState;
        self.state.check_tx_staging(false) catch |err| return err;
        return null;
    }

    fn translate(self: *Mac, call: ref.Call) core.Call {
        return switch (call) {
            .init => |v| .{ .init = v },
            .deinit => .deinit,
            .view => .view,
            .enable => |v| .{ .enable = v },
            .disable => .disable,
            .sleep => .sleep,
            .receive => |v| .{ .receive = v },
            // Enhanced images carry the window; others keep the legacy observation.
            .receive_at => |window| if (core.enhanced) .{ .receive_at = .{ .channel = window.channel, .start = window.start, .duration = window.duration } } else .receive_at,
            .tx => |tx| .{ .tx = .{
                .len = self.state.copy_tx(tx.bytes) catch 255,
                .channel = tx.channel,
                .cca = tx.csma_ca,
                .max_backoffs = tx.max_csma_backoffs,
                .retries = tx.max_frame_retries,
                .timed = if (core.enhanced) tx.tx_at_us else tx.tx_at_us != null,
                .power = tx.tx_power,
                .entropy = self.entropy,
                .receive_after = if (core.enhanced) tx.receive_after else {},
            } },
            .scan => |scan| .{ .scan = .{ .channel = scan.channel, .duration = scan.duration } },
            .cca => .cca,
            .rssi => .rssi,
            .capabilities => .capabilities,
            .now_us => .now_us,
            .state => .state,
            .sensitivity => .receive_sensitivity,
            .get_promiscuous => .get_promiscuous,
            .get_power => .get_tx_power,
            .get_threshold => .get_cca_threshold,
            .fault_pending => .fault_pending,
            .poll => |mode| .{ .poll = mode },
            .notify => |id| blk: {
                self.hook_id = id;
                break :blk .{ .notify = if (id != null) .{ .context = null, .call = notify } else null };
            },
            .setting => |setting| .{ .setting = switch (setting) {
                .pan => |v| .{ .pan = v },
                .short => |v| .{ .short = v },
                .extended => |v| .{ .extended = v },
                .coordinator => |v| .{ .coordinator = if (core.enhanced) .{ .enabled = v } else v },
                .accept_unaddressed => |v| if (core.enhanced)
                    .{ .coordinator = .{ .enabled = v, .accept_unaddressed = true } }
                else
                    unreachable,
                .promiscuous => |v| .{ .promiscuous = v },
                .idle => |v| .{ .idle = v },
                .power => |v| .{ .power = v },
                .threshold => |v| .{ .threshold = v },
                .match_enabled => |v| .{ .match_enabled = v },
                .add => |v| .{ .match_add = v },
                .remove => |v| .{ .match_remove = v },
                .clear => |v| .{ .match_clear = v },
            } },
            .bad_fcs => .bad_fcs,
        };
    }

    pub fn read(self: *Mac, state: *core.State, kind: core.Read) core.Evidence {
        // The fixture models no raw register words: it notes the kind alone.
        if (kind != .startup) state.note_raw_read(kind, @splat(0));
        const required: @FieldType(Mac, "stop_progress") = if (kind == .final) .returned else .idle;
        if (self.stop_progress != required) {
            self.read_while_stopping = true;
            return .{ .failure = .producer_revocation };
        }
        switch (kind) {
            .service => self.reach(.read),
            .decision => self.reach(.decision),
            .guard => self.reach(.guard),
            .ack => self.reach(.snapshot),
            .final => {
                self.stop_progress = .idle;
                self.reach(.snapshot);
            },
            .startup => {},
        }
        const quiescent = self.quiescent;
        const peer_active = self.peer_active;
        const guard_rx = if (kind == .guard) self.rx_active else null;
        if (kind != .startup) self.reach(.before_events);
        if (kind == .final) self.record(.snapshot);
        const retired = self.sampled_retired[0..self.retired_len];
        @memcpy(retired, self.retired[0..self.retired_len]);
        self.sampled_retired_len = retired.len;
        const bits: core.Bits = if (kind == .startup) .{} else self.latched;
        const failure = self.failure;
        if (kind != .guard or failure != null) self.failure = null;
        const snapshot: core.Evidence = .{
            .now = self.now,
            .arm = self.arm,
            .extended = if (core.enhanced and kind != .startup) .{ .date = self.samples.take(self.raw_ticks()) } else .{},
            .retired = if (kind == .startup) &.{} else retired,
            .bits = bits,
            .rx_reason = self.rx_reason,
            .tx_reason = self.tx_reason,
            .rx_owned = guard_rx orelse self.rx_active,
            .rx_receiving = self.rx_active,
            .rx_dma_finished = self.rx_finished,
            .peer_dma_finished = self.peer_finished,
            .peer_active = peer_active,
            .software_peer_timeout = self.software_peer_timeout,
            .tx_on_air = self.tx_active,
            .quiescent = quiescent,
            .settled = self.rssi != null,
            .rssi = self.rssi orelse 0,
            .crc_good = self.crc,
            .ack_pending = self.pending_bit,
            .timer0 = self.latched_generation[0],
            .timer1 = self.latched_generation[1],
            .failure = failure,
            .peak = self.peak,
            .clear = self.clear,
        };
        if (kind == .service) self.reach(.after_read);
        if (kind == .final) self.reach(.after_snapshot);
        if (core.enhanced) self.witness.sample(state);
        return snapshot;
    }

    pub fn wait_stop(self: *Mac, _: *core.State, _: u64) bool {
        if (self.stop_progress != .issued) self.read_while_stopping = true;
        self.reach(.status);
        self.stop_progress = .returned;
        self.record(.{ .waited = self.verified });
        if (self.verified) {
            if (self.ack_index) |index| self.acks[index].lost = true;
            self.ack_index = null;
            self.waiting_for_retirement = false;
            self.producer = .I;
        }
        return self.verified;
    }

    pub fn wait_ack(self: *Mac, state: *core.State, deadline: u64) core.Evidence {
        self.reach(.status);
        if (ref.ack_wait_expires(self.script[self.cursor..], self.latched.our_ack or self.latched.rx_abort or self.latched.watchdog) and
            self.now -% deadline >= 1 << 63) self.now = deadline;
        return self.read(state, .ack);
    }

    pub fn isolation_verified(_: *const Mac) bool {
        return true;
    }

    pub fn clear_security(_: *Mac) void {}

    pub fn wipe_security(_: *Mac) bool {
        return true;
    }

    pub fn security_disabled(_: *Mac) bool {
        return true;
    }

    pub fn frame_readback_fence(_: *Mac, _: []u8) void {}

    pub fn write_ack_pending(self: *Mac, pending: bool, _: u32) void {
        self.witness.check();
        self.record(.{ .pending = pending });
        self.set_pending(pending);
    }

    pub fn program_security(_: *Mac, _: *const [16]u8, _: [8]u8, _: u7) bool {
        return true;
    }

    pub fn load_ack_cipher(_: *Mac, _: *const [16]u8) NullCipher {
        return .{};
    }

    /// The ledger compares header octets, so the cipher seals nothing.
    const NullCipher = struct {
        pub fn encrypt(_: NullCipher, _: *[4]u32) error{}!void {}

        pub fn deinit_resident(_: NullCipher) void {}
    };

    pub fn hand_over_ack(self: *Mac, dma: *const u8, sampled: core.Bits) void {
        std.debug.assert(dma == &self.state.outgoing_ack[ack_first.phr_at]);
        self.witness.check();
        self.check_modem_dma();
        self.record(.dma_own_ack);
        self.own_ack_installed();
        var bits: core.Bits = sampled;
        for (self.sampled_retired[0..self.sampled_retired_len]) |retired|
            bits = @bitCast(@as(u16, @bitCast(bits)) | @as(u16, @bitCast(retired.bits)));
        bits.deadline = false;
        bits.watchdog = false;
        bits.wake = false;
        self.record(.{ .clear = trace_bits(bits) });
        self.clear_latches(bits);
        self.record(.fence);
        self.dma_fenced = true;
    }

    pub fn ack_clock(self: *Mac) ?ack_first.Ticks {
        self.witness.check();
        return self.raw_ticks();
    }

    pub fn notify_ack(self: *Mac, _: u32) void {
        self.witness.check();
        self.record(enhanced_ack(self.state.own_ack_octets()));
        self.start_enhanced_ack();
    }

    fn check_modem_dma(self: *Mac) void {
        // ESP-IDF tee_reg.h M4_MODE is in the low two bits.
        if (self.modem_dma_mode) |mode| self.modem_dma_denied = self.modem_dma_denied or @as(u2, @truncate(mode.*)) != 0;
    }

    fn own_ack_installed(self: *Mac) void {
        self.enhanced_dma = true;
        self.bindings.own_ack = true;
        self.dma_fenced = false;
        self.reach(.ack_dma);
    }

    fn set_pending(self: *Mac, value: bool) void {
        if (self.ack_index) |i| {
            const bits = &self.acks[i].bytes[0];
            bits.* = (bits.* & 0xef) | (if (value) @as(u8, 0x10) else 0);
        }
        self.pending_bit = value;
    }

    fn enhanced_ack(wire: []const u8) ref.Obligation {
        var ack: @FieldType(ref.Obligation, "enhanced_ack") = .{
            .len = @intCast(wire.len),
            .autonomous = false,
            .pending = wire[0] & 0x10 != 0,
        };
        @memcpy(ack.bytes[0..wire.len], wire);
        return .{ .enhanced_ack = ack };
    }

    fn start_enhanced_ack(self: *Mac) void {
        if (!self.enhanced_dma or !self.dma_fenced) self.launch_before_deadline = true;
        self.launch_ack(self.state.own_ack_octets(), false);
    }

    /// Write one to clear, for the arm's own latches and those of earlier arms.
    fn clear_latches(self: *Mac, bits: core.Bits) void {
        const mask = ~@as(u16, @bitCast(bits));
        self.latched = @bitCast(@as(u16, @bitCast(self.latched)) & mask);
        if (bits.rx_end) self.rx_finished = false;
        var kept: usize = 0;
        for (self.retired[0..self.retired_len]) |retired| {
            const pending = @as(u16, @bitCast(retired.bits)) & mask;
            if (pending == 0) continue;
            self.retired[kept] = retired;
            self.retired[kept].bits = @bitCast(pending);
            kept += 1;
        }
        self.retired_len = kept;
    }

    pub fn launch_tx_command(self: *Mac, _: bool, target: ?u64) enhanced_mac.TxCommand {
        if (target) |command_us| {
            if (enhanced_mac.command_late(self.now, command_us)) return .late;
            self.now = @max(self.now, command_us);
        }
        return .issued;
    }

    pub fn seal_frame(_: *Mac, _: *const [16]u8, _: [8]u8, _: u3, _: u32, _: []u8, _: usize, _: usize) bool {
        // The ledger compares header octets. The engine writes the MIC on air.
        return true;
    }

    pub fn apply(self: *Mac, state: *core.State, actions: []const core.Action) void {
        if (core.enhanced) self.witness.disturb();
        for (actions) |original| {
            const action = if (self.launch_mutation) |mutation| mutate_launch(original, mutation) orelse continue else original;
            if (comptime core.enhanced) switch (action) {
                .tx_start => if (!state.launch_prepared_tx(self)) {
                    state.extension().security_results.tx_refused = true;
                    continue;
                },
                else => {},
            };
            if (action != .clear and action != .clear_stale) self.record_action(state, action);
            switch (action) {
                .install_rx_dma, .install_tx_dma, .install_peer_dma, .install_own_ack_dma => self.check_modem_dma(),
                else => {},
            }
            switch (action) {
                .acquire => self.producer = .I,
                .isolate => self.producer = .D,
                .reset => {
                    if (self.ack_index) |index| self.acks[index].lost = true;
                    self.ack_index = null;
                    state.reset_result(self.reset_verified);
                    if (self.reset_verified) self.bindings = .{};
                    self.waiting_for_retirement = !self.reset_verified;
                    self.latched = .{};
                },
                .stop => |stop| {
                    if (stop.issued_at) |issued_at| issued_at.* = self.clock();
                    if (self.stop_progress != .idle) self.read_while_stopping = true;
                    self.stop_progress = .issued;
                    self.waiting_for_retirement = true;
                    self.clear_before_reuse = false;
                    if (!self.timer1_armed) self.launch_before_deadline = true;
                    self.reach(.stop);
                },
                .clear => |bits| {
                    self.reach(.clear);
                    self.record_action(state, action);
                    self.clear_latches(bits);
                    self.reach(.after_clear);
                },
                .clear_stale => {
                    self.reach(.stale_clear);
                    self.record_action(state, action);
                    self.bindings = .{};
                    self.latched = .{
                        .deadline = self.latched.deadline,
                        .watchdog = self.latched.watchdog,
                        .wake = self.latched.wake,
                    };
                    self.retired_len = 0;
                    self.clear_before_reuse = true;
                    self.rx_active = false;
                    self.tx_active = false;
                    self.rx_finished = false;
                    self.peer_finished = false;
                    self.reach(.after_stale_clear);
                },
                .reserve_rx => |slot| {
                    if (state.queue.slots[slot] != .active) self.reused_early = true;
                    self.reach(.reserve);
                },
                .reserve_operation => |reservation| {
                    if (state.queue.credits[@backingInt(reservation.kind)] != reservation.credits) self.reused_early = true;
                    self.reach(.reserve);
                },
                .event_mask => |mask| self.event_mask = mask,
                .release_rx => |slot| {
                    if (self.waiting_for_retirement or !self.clear_before_reuse) self.reused_early = true;
                    if (self.dma_rx == slot) self.dma_rx = null;
                },
                .install_rx_dma => |slot| {
                    if (self.waiting_for_retirement or !self.clear_before_reuse or self.ack_index != null) self.reused_early = true;
                    self.dma_rx = slot;
                    self.bindings.rx = slot;
                    if (state.queue.slots[slot] != .active) self.reused_early = true;
                    self.dma_fenced = false;
                    self.reach(.dma);
                },
                .install_peer_dma => |slot| {
                    if (self.waiting_for_retirement or !self.clear_before_reuse) self.reused_early = true;
                    self.dma_peer = slot;
                    self.bindings.peer = slot;
                    if (state.queue.slots[slot] != .active) self.reused_early = true;
                    self.dma_fenced = false;
                    self.reach(.peer_dma);
                },
                .install_tx_dma => {
                    self.bindings.tx = true;
                    self.dma_fenced = false;
                    self.reach(.dma);
                },
                .install_own_ack_dma => self.own_ack_installed(),
                .fence => self.dma_fenced = true,
                .configure_rx => |rx| {
                    self.filter = rx.filter;
                    self.auto_ack = rx.auto_ack;
                    self.channel = rx.channel;
                    self.ack_power = rx.ack_power;
                },
                .rx_start => {
                    if (self.dma_rx == null or !self.dma_fenced) self.reused_early = true;
                    const mask = self.event_mask;
                    if (!mask.rx_sfd or !mask.rx_end or !mask.rx_abort or !mask.our_ack or !mask.tx_sfd) self.missing_route = true;
                    self.next_arm(state.phase);
                    self.reach(.arm);
                },
                .tx_start => |tx| {
                    if (!self.timer1_armed or !self.dma_fenced) self.launch_before_deadline = true;
                    const mask = self.event_mask;
                    if (!mask.tx_sfd or !mask.tx_end or !mask.rx_abort or !mask.tx_abort or
                        (tx.ack_wait_us != 0 and (!mask.rx_sfd or !mask.peer_ack or self.dma_peer == null)))
                        self.missing_route = true;
                    self.ack_wait_us = tx.ack_wait_us;
                    self.channel = tx.channel;
                    self.next_arm(if (tx.chained) .C else .T);
                    self.reach(.arm);
                },
                .ed_start => |ed| {
                    if (!self.timer1_armed) self.launch_before_deadline = true;
                    if (!self.event_mask.ed_end or !self.event_mask.rx_abort) self.missing_route = true;
                    self.channel = ed.channel;
                    self.next_arm(.M);
                    if (comptime core.entropy_enabled) if (state.measurement.?.entropy) |*arm| {
                        arm.started = self.now;
                    };
                    self.reach(.arm);
                },
                .notify_enhanced_ack => {
                    if (!self.timer1_armed) self.launch_before_deadline = true;
                    if (state.data == null or state.data.?.saved == null) self.reused_early = true;
                    self.start_enhanced_ack();
                },
                .pending_bit => |value| self.set_pending(value),
                .timer_arm => |timer| {
                    self.timer_generation[@backingInt(timer.timer)] = timer.generation;
                    if (timer.timer == .terminal) self.timer1_armed = true;
                },
                .timer_stop => |timer| switch (timer) {
                    .continuation => self.latched.deadline = false,
                    .terminal => {
                        self.timer1_armed = false;
                        self.latched.watchdog = false;
                    },
                },
                .deliver_wake => {
                    self.wake_count += 1;
                    self.last_wake = self.hook_id;
                },
                .timed => |timed| if (comptime core.enhanced) switch (timed) {
                    .launch => |call| {
                        self.ack_wait_us = call.config.ack_wait_us;
                        self.channel = call.config.channel;
                        self.next_arm(if (call.config.chained) .C else .T);
                        state.run_timed_launch(self, call);
                    },
                    .launch_disarm => self.launch_routed = false,
                    else => {},
                },
                else => {},
            }
        }
    }

    fn record(self: *Mac, obligation: ref.Obligation) void {
        self.trace[self.trace_len] = obligation;
        self.trace_len += 1;
    }

    fn record_action(self: *Mac, state: *const core.State, action: core.Action) void {
        self.record(switch (action) {
            .acquire => .acquire,
            .isolate => .isolate,
            .reset => .reset,
            .clear_stale => .stale_clear,
            .clear => |raw| blk: {
                const bits = trace_bits(raw);
                if (bits.count() == 0) return;
                break :blk .{ .clear = bits };
            },
            .event_mask => |raw| .{ .event_mask = trace_bits(raw) },
            .reserve_rx => |slot| .{ .reserve_rx = slot },
            .reserve_operation => |reservation| .{ .reserve_operation = .{
                .kind = switch (reservation.kind) {
                    inline else => |kind| @field(ref.Operation, @tagName(kind)),
                },
                .credits = reservation.credits,
            } },
            .stop => |stop| .{ .stop = switch (stop.producer) {
                inline else => |command| @field(ref.Stop, @tagName(command)),
            } },
            .publish_result => |result| .{ .publish_result = result },
            .install_rx_dma => |slot| .{ .dma_rx = slot },
            .install_peer_dma => |slot| .{ .dma_peer = slot },
            .install_tx_dma => .dma_tx,
            .install_own_ack_dma => .dma_own_ack,
            .fence => .fence,
            .rx_start => .{ .arm_rx = self.channel },
            .tx_start => |tx| .{ .arm_tx = .{
                .chained = tx.chained,
                .channel = tx.channel,
                .power = tx.power,
                .threshold = tx.threshold,
                .cca_mode = switch (tx.cca_mode) {
                    .energy => .energy,
                },
                .ack_wait_us = tx.ack_wait_us,
            } },
            .ed_start => |ed| .{ .arm_measurement = .{
                .channel = ed.channel,
                .duration = ed.duration,
                .threshold = ed.threshold,
                .cca = ed.cca,
            } },
            .timer_arm => |timer| if (timer.timer == .terminal)
                .{ .watchdog = state.now +% timer.delay }
            else
                .{ .slot = state.now +% timer.delay },
            .pending_bit => |pending| .{ .pending = pending },
            .notify_enhanced_ack => enhanced_ack(self.state.own_ack_octets()),
            .publish_settings => .publish_settings,
            .pend_wake => .pend_wake,
            .deliver_wake => .{ .wake = self.hook_id.? },
            .timed => |timed| if (comptime core.enhanced) switch (timed) {
                .launch => |call| .{ .timed_launch = .{
                    .chained = call.config.chained,
                    .channel = call.config.channel,
                    .tick = call.tick,
                    .terminal = call.tick +% call.terminal_us,
                } },
                .launch_disarm => .launch_disarm,
                else => return,
            } else return,
            else => return,
        });
    }

    fn next_arm(self: *Mac, producer: core.Phase) void {
        self.arm +%= 1;
        self.producer = producer;
        self.rx_finished = false;
        self.rx_active = false;
        self.tx_active = false;
        self.tx_end_us = null;
        self.peer_finished = false;
        self.peer_active = true;
        self.rssi = null;
        self.crc = true;
        self.pending_bit = null;
    }

    fn launch_ack(self: *Mac, bytes: []const u8, autonomous: bool) void {
        const slot = self.dma_rx orelse {
            self.reused_early = true;
            return;
        };
        if (self.ack_index != null) self.reused_early = true;
        self.ack_index = self.ack_count;
        self.acks[self.ack_count] = .{ .arm = self.arm, .slot = slot, .len = @intCast(bytes.len), .autonomous = autonomous, .power = self.ack_power };
        @memcpy(self.acks[self.ack_count].bytes[0..bytes.len], bytes);
        self.ack_count += 1;
    }

    /// Derive the latch from the MAC state at the command boundary. The
    /// reducer's STOP tag records software's view of the same producer.
    fn latch_stop_abort(self: *Mac) void {
        switch (self.producer) {
            .R, .B => {
                self.latched.rx_abort = true;
                self.rx_reason = if (self.ack_index != null) 17 else 1;
            },
            .C, .T => {
                self.latched.tx_abort = true;
                self.tx_reason = if (self.tx_end_us != null and self.ack_wait_us != 0) 1 else 17;
            },
            .M => {
                self.latched.rx_abort = true;
                self.rx_reason = 25;
            },
            else => unreachable,
        }
    }

    fn legacy_ack(self: *Mac, frame: ref.Frame) void {
        if (!self.auto_ack or !frame.crc or frame.channel != self.channel) return;
        if (frame.bytes.len < 3 or frame.bytes[0] & 0x20 == 0) return;
        const fields = header.parse(frame.bytes) catch return;
        if (fields.version >= 2 or fields.sequence == null) return;
        const kind = frame.bytes[0] & 7;
        if (kind != 1 and kind != 3) return;
        const pan = fields.destination_pan orelse return;
        if (pan != 0xffff and pan != self.filter.pan) return;
        const matches = switch (fields.destination.len) {
            2 => self.filter.short < 0xfffe and std.mem.readInt(u16, fields.destination[0..2], .little) == self.filter.short,
            8 => std.mem.eql(u8, fields.destination, &self.filter.extended),
            else => false,
        };
        if (matches) self.launch_ack(&.{ 2, 0, fields.sequence.? }, true);
    }

    fn write_frame(self: *Mac, frame: ref.Frame, dma: *[128]u8) void {
        if (frame.bytes.len > 125) return;
        dma[0] = @intCast(frame.bytes.len + 2);
        @memcpy(dma[1..][0..frame.bytes.len], frame.bytes);
        dma[frame.bytes.len + 1] = @bitCast(frame.rssi);
        dma[frame.bytes.len + 2] = frame.lqi;
        self.crc = frame.crc and frame.channel == self.channel;
    }

    fn retired_latches(self: *Mac, arm: u32) *core.ProducerLatches {
        for (self.retired[0..self.retired_len]) |*pending| {
            if (pending.arm == arm) return pending;
        }
        const entry = &self.retired[self.retired_len];
        self.retired_len += 1;
        entry.* = .{ .arm = arm };
        return entry;
    }

    fn check_boundary(self: *Mac, point: ref.Point) void {
        if (self.wrong_checkpoint) return;
        if (self.checkpoint_cursor >= self.checkpoints.len) {
            self.wrong_checkpoint = true;
            return;
        }
        const expected = self.checkpoints[self.checkpoint_cursor];
        self.checkpoint_cursor += 1;
        if (expected.point != point or !std.meta.eql(expected.dma, self.bindings)) {
            std.debug.print("boundary {s}: expected {s} DMA {any}, observed {any}\n", .{
                @tagName(point), @tagName(expected.point), expected.dma, self.bindings,
            });
            self.wrong_checkpoint = true;
            return;
        }
        var observed: usize = 0;
        for (self.expected[0..expected.prefix]) |entry| {
            const obligation = ref.register_obligation(entry) orelse continue;
            if (observed == self.trace_len or !std.meta.eql(obligation, self.trace[observed])) break;
            observed += 1;
        } else if (observed == self.trace_len) return;
        std.debug.print("boundary {s}: differing register prefix at obligation {d}\n", .{ @tagName(point), observed });
        self.wrong_checkpoint = true;
    }

    fn reach(self: *Mac, point: ref.Point) void {
        if (self.cursor < self.script.len and self.script[self.cursor].at == point) self.check_boundary(point);
        while (self.cursor < self.script.len and self.script[self.cursor].at == point) {
            const input = self.script[self.cursor].stimulus;
            self.cursor += 1;
            switch (input) {
                .time => |value| self.now = value,
                .rx_sfd => self.rx_active = true,
                .rx_end => |frame| {
                    self.rx_active = false;
                    if ((self.producer == .R or self.producer == .B) and self.dma_rx != null) {
                        var dma_frame = frame;
                        dma_frame.bytes = frame.rx_dma_bytes orelse frame.bytes;
                        self.write_frame(dma_frame, &self.state.rx_dma);
                        self.rx_finished = true;
                        self.legacy_ack(frame);
                    }
                },
                .tx_sfd => self.tx_active = true,
                .tx_off_air => self.tx_active = false,
                .tx_end => {
                    self.tx_active = true;
                    self.tx_end_us = self.tx_end_us orelse self.now;
                },
                .own_ack => {
                    if (self.ack_index) |i| self.acks[i].done = true;
                    self.ack_index = null;
                },
                .stop_abort => {
                    std.debug.assert(point == .stop);
                    self.latch_stop_abort();
                },
                .peer_end => |frame| {
                    self.peer_finished = false;
                    const end = self.tx_end_us orelse continue;
                    if (self.ack_wait_us != 0 and self.event_mask.peer_ack and self.now -% end <= self.ack_wait_us) {
                        if (self.dma_peer) |slot| {
                            self.write_frame(frame, self.state.queue.bytes(slot));
                            self.peer_finished = true;
                        }
                    }
                },
                .measurement => |measurement| {
                    self.peak = measurement.peak;
                    self.clear = measurement.clear;
                },
                .visible => |latch| {
                    if (latch.respect_mask) {
                        var requested: core.Bits = .{};
                        set_bit(&requested, latch.latch);
                        if (@as(u16, @bitCast(requested)) & @as(u16, @bitCast(self.event_mask)) == 0) continue;
                    }
                    if (latch.arm) |arm| {
                        if (arm != self.arm) {
                            const retired = self.retired_latches(arm);
                            set_bit(&retired.bits, latch.latch);
                            switch (latch.latch) {
                                .rx_abort => retired.rx_reason = latch.reason,
                                .tx_abort => retired.tx_reason = latch.reason,
                                else => {},
                            }
                            continue;
                        }
                    }
                    set_bit(&self.latched, latch.latch);
                    switch (latch.latch) {
                        .rx_abort => {
                            self.rx_reason = latch.reason;
                            switch (latch.reason) {
                                2...6, 8, 9 => self.rx_active = false,
                                else => {},
                            }
                            if (latch.reason == 16 or latch.reason == 18 or (core.enhanced and latch.reason == 19 and self.ack_index != null)) {
                                if (self.ack_count != 0 and self.acks[self.ack_count - 1].arm == self.arm)
                                    self.acks[self.ack_count - 1].lost = true;
                                self.ack_index = null;
                            }
                        },
                        .tx_abort => self.tx_reason = latch.reason,
                        .deadline => self.latched_generation[0] = latch.compare orelse self.timer_generation[0],
                        .watchdog => self.latched_generation[1] = latch.compare orelse self.timer_generation[1],
                        else => {},
                    }
                },
                .rssi => |sample| self.rssi = sample,
                .peer_active => |active| self.peer_active = active,
                .stop_verified => |verified| self.verified = verified,
                .quiescent => |quiet| self.quiescent = quiet,
                .reset_verified => |verified| self.reset_verified = verified,
                .fault => |reason| self.failure = reason,
                .entropy => |value| self.entropy = value,
                .launch_skew_ticks => |value| self.launch_skew_ticks = value,
                .launch_latch => |value| self.launch_latch = value,
            }
        }
    }
};

fn mutate_launch(original: core.Action, mutation: LaunchMutation) ?core.Action {
    var changed = original;
    switch (mutation) {
        .omit_event_masks => if (original == .event_mask) return null,
        .zero_tx_power => if (original == .tx_start) {
            changed.tx_start.power = 0;
        },
        .disable_ack_wait => if (original == .tx_start) {
            changed.tx_start.ack_wait_us = 0;
        },
        .corrupt_measurement => if (original == .ed_start) {
            changed.ed_start.duration = 1;
            changed.ed_start.cca = false;
            changed.ed_start.threshold = 0;
        },
    }
    return changed;
}

fn trace_bits(raw: core.Bits) ref.Bits {
    var bits: ref.Bits = .{};
    inline for (comptime std.enums.values(ref.Latch)) |bit| {
        if (bit != .peer_sfd and @field(raw, @tagName(bit))) bits.insert(bit);
    }
    return bits;
}

fn set_bit(bits: *core.Bits, latch: ref.Latch) void {
    if (latch == .peer_sfd) {
        bits.rx_sfd = true;
        return;
    }
    switch (latch) {
        inline else => |tag| if (comptime @hasField(core.Bits, @tagName(tag))) {
            @field(bits, @tagName(tag)) = true;
        },
    }
}
