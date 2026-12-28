//! OpenThread's foreground radio state machine over the portable radio interface.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const drivers = @import("microzig").drivers;
const Radio = drivers.base.IEEE802154_Radio;
const abi = @import("radio_frame.zig");
const owner = @import("owner.zig");
const requirements = @import("radio_requirements.zig");

const root = @import("root");

const Instance = *c.otInstance;
fn adapter_from(instance: Instance) *Adapter {
    return @ptrCast(@alignCast(owner.adapter_from(instance)));
}

const invalid_rssi = c.OT_RADIO_RSSI_INVALID;
const channel_mask: u32 = 0x07ff_f800;
const staging_us = 10_000;

pub const FatalCause = enum { radio, store, counters_exhausted, entropy, assertion, reset_request };

pub const Adapter = struct {
    radio: Radio,
    fatal: *const fn (FatalCause) noreturn,
    wake: std.atomic.Value(bool) = .init(false),
    phase: Phase = .disabled,
    resume_phase: Idle = .sleep,
    unapplied: ?IdleRequest = null,
    rx_channel: u8 = 0,
    staged: Staged = undefined,
    draining: bool = false,
    recovering: bool = false,
    unavailable: bool = false,
    quarantine_reported: bool = false,
    filter_configured: bool = false,
    /// Faults by the reason the radio reported, saturating.
    faults: std.EnumArray(Radio.FaultReason, u32) = .initFill(0),
    shadow: Shadow = .{},
    first_counter: u32 = 0,
    /// Set by the owner after initialization and counter reservation.
    initialized: bool = false,
    held: ?Held = null,
    counter_reported: bool = false,
    /// The owner supplies the device EUI-64 in canonical byte order.
    eui64: [8]u8 = @splat(0),
    supported_channels: u32 = channel_mask,
    preferred_channels: u32 = channel_mask,

    tx_frame: abi.Frame,
    tx_psdu: [Radio.max_psdu_len]u8 = undefined,
    rx_psdu: [Radio.max_psdu_len]u8 = undefined,
    ack_psdu: [Radio.max_psdu_len]u8 = undefined,

    const Phase = enum { disabled, sleep, receive, tx_staged, tx, scan_staged, scan };
    const Idle = enum { sleep, receive };
    const IdleRequest = enum { sleep, receive, idle_rx_on };
    const Staged = struct {
        deadline: ?u64,
        refused: bool = false,
        synthetic: bool = false,
        work: union(enum) {
            tx: ?Radio.TxRequest,
            scan: struct { channel: u8, duration_us: u32 },
        },
    };

    /// A key or counter change that waits for `process` to store it.
    const Held = struct {
        keys: ?Radio.MacKeys = null,
        counter: u32,
    };

    pub fn init(self: *Adapter, radio: Radio, fatal: *const fn (FatalCause) noreturn) Radio.Error!void {
        try if (owner.has_csl) requirements.check(radio) else requirements.check_without_csl(radio);
        self.* = .{ .radio = radio, .fatal = fatal, .tx_frame = .{ .psdu = &self.tx_psdu } };
        self.shadow.sources = .initBuffer(&self.shadow.source_buffer);
        radio.set_notify(.{ .context = self, .call = WakeCallback.notify });
    }

    pub fn deinit(self: *Adapter) error{Busy}!void {
        if (self.phase != .disabled or self.draining) return error.Busy;
        self.radio.set_notify(null);
        self.discard();
    }

    /// The ESP driver with the opt-in calls it under its mask and takes only
    /// one in RAM.
    const WakeCallback = if (@hasDecl(root, "ieee802154_enhanced") and root.ieee802154_enhanced) struct {
        fn notify(context: ?*anyopaque) linksection(".ram_text") void {
            signal(context);
        }
    } else struct {
        fn notify(context: ?*anyopaque) void {
            signal(context);
        }
    };

    inline fn signal(context: ?*anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(context.?));
        self.wake.store(true, .release);
    }

    pub fn next_deadline_us(self: *const Adapter) ?u64 {
        return switch (self.phase) {
            .tx_staged, .scan_staged => if (self.staged.refused) self.radio.now_us() else self.staged.deadline,
            else => null,
        };
    }

    pub fn process(self: *Adapter, instance: Instance) void {
        if (self.draining) @panic("recursive radio process");
        self.draining = true;
        defer self.draining = false;
        self.wake.store(false, .release);

        _ = self.latch_quarantine();
        while (self.radio.poll()) |event| self.handle_event(instance, event);
        if (owner.is_rcp and self.latch_quarantine()) {
            self.finish_quarantine(instance);
            return;
        }
        if (self.recovering and self.phase != .disabled) {
            if (owner.is_rcp) {
                self.radio.enable() catch |err| {
                    if (err != error.HardwareFault) self.fail(.radio);
                    self.unavailable = true;
                    self.finish_quarantine(instance);
                    return;
                };
                self.replay();
                self.recover_rcp_receive();
            } else {
                self.replay();
                self.radio.enable() catch self.fail(.radio);
                self.unapplied = switch (self.phase) {
                    .sleep => .sleep,
                    .receive => .receive,
                    .tx_staged, .scan_staged => switch (self.resume_phase) {
                        .sleep => .sleep,
                        .receive => .receive,
                    },
                    .tx, .scan => blk: {
                        broken_event("fault without an operation terminal");
                        break :blk null;
                    },
                    .disabled => unreachable,
                };
            }
        }
        self.recovering = false;

        // A synthetic terminal can hold new keys or admit another operation.
        while (true) {
            if (!owner.is_rcp) self.install_held(instance);
            const event = self.pump() orelse break;
            self.handle_event(instance, event);
        }

        if (!owner.is_rcp and self.counter_reported) {
            self.counter_reported = false;
            // OpenThread knows a key by its index, and a new network key can have the old one's. Then a
            // late report under the old key moves OpenThread's counter past the radio's for the new key.
            self.radio.raise_frame_counter(owner.frame_counter(instance)) catch self.fail(.radio);
        }
    }

    pub fn latch_quarantine(self: *Adapter) bool {
        if (owner.is_rcp and !self.unavailable) {
            if (rcp_state(self).is_quarantined) |check| self.unavailable = check(self.radio.ptr);
        }
        return self.unavailable;
    }

    fn finish_quarantine(self: *Adapter, instance: Instance) void {
        if (self.quarantine_reported) return;
        self.quarantine_reported = true;
        rcp_state(self).sleep_pending = false;
        if ((self.phase == .sleep or self.phase == .receive) and microzig_ot_rcp_submac_busy(instance)) {
            // During software retry backoff the HAL has released the frame,
            // but SubMac still owes a terminal callback to LinkRaw.
            self.stage_quarantined_tx();
        }
        // TxDone can synchronously submit the next software retry. Drain each
        // accepted attempt before clearing LinkRaw, without reentering SubMac
        // from otPlatRadioTransmit or touching the quarantined hardware.
        while (switch (self.phase) {
            .tx_staged, .scan_staged, .tx, .scan => true,
            else => false,
        }) {
            self.staged.refused = true;
            self.handle_event(instance, self.staged_terminal());
        }
        self.phase = .disabled;
        self.unapplied = null;
        self.recovering = false;
        microzig_ot_rcp_radio_fault(instance);
    }

    fn stage_quarantined_tx(self: *Adapter) void {
        self.resume_phase = .sleep;
        self.phase = .tx_staged;
        self.staged = .{ .work = .{ .tx = null }, .deadline = null, .refused = true };
    }

    fn recover_rcp_receive(self: *Adapter) void {
        const state = rcp_state(self);
        const restore = !state.sleep_pending and self.unapplied != .receive and self.unapplied != .sleep;
        const saved = state.recover_fault_receive(self.radio.ptr, restore) catch |err| {
            if (!self.fault_refusal(err)) self.fail(.radio);
            return;
        };
        if (!state.sleep_pending) {
            // A queued otPlatRadioReceive supersedes the saved intent, including
            // a call from SubMac's post-TX retune or retry backoff.
            if (self.unapplied == .receive) return;
            if (saved) |channel| {
                self.rx_channel = channel;
                self.unapplied = .idle_rx_on;
                if (self.phase == .sleep) self.phase = .receive;
                return;
            }
            const continuous = switch (self.phase) {
                .receive => true,
                .tx_staged, .scan_staged => self.resume_phase == .receive,
                else => false,
            };
            if (state.rx_on_idle and continuous and self.unapplied != .sleep and valid_channel(self.rx_channel)) {
                self.unapplied = .receive;
                return;
            }
        }
        self.unapplied = .sleep;
        if (self.phase == .receive) self.phase = .sleep;
    }

    fn hold(self: *Adapter, held: Held) void {
        self.held = held;
        if (self.phase == .tx_staged) self.staged.deadline = null;
        self.wake.store(true, .release);
    }

    fn install_held(self: *Adapter, instance: Instance) void {
        if (self.held == null) return;
        owner.store(instance);
        const held = self.held.?;
        self.held = null;
        // Raise the counter first, for a key the radio keeps as its current one.
        self.radio.raise_frame_counter(held.counter) catch self.fail(.radio);
        if (held.keys) |held_keys| {
            var keys = held_keys;
            keys.frame_counter = held.counter;
            self.radio.set_mac_keys(&keys) catch self.fail(.radio);
            // The radio may have kept this key as its next or previous one.
            self.radio.raise_frame_counter(held.counter) catch self.fail(.radio);
        }
        if (self.phase == .tx_staged) self.staged.deadline = self.radio.now_us() +| staging_us;
    }

    /// Seal radio publication even if the platform currently owes a terminal.
    pub fn disable_for_fatal(self: *Adapter) void {
        self.phase = .disabled;
        self.unapplied = null;
        self.held = null;
        self.recovering = false;
        self.radio.disable() catch |err| std.log.err("radio disable before fatal: {s}", .{@errorName(err)});
    }

    pub fn fail(self: *Adapter, cause: FatalCause) noreturn {
        self.disable_for_fatal();
        self.fatal(cause);
    }

    /// Stop the radio and record its sealed events without calling OpenThread.
    fn quiesce(self: *Adapter) void {
        _ = self.latch_quarantine();
        self.radio.disable() catch |err| switch (err) {
            error.HardwareFault => {},
            else => if (!owner.is_rcp or !self.fault_refusal(err)) self.fail(.radio),
        };
        self.phase = .disabled;
        self.unapplied = null;
        self.recovering = false;
        self.discard();
        if (self.latch_quarantine()) self.quarantine_reported = true;
        if (owner.is_rcp) {
            const state = rcp_state(self);
            state.sleep_pending = false;
            _ = state.recover_fault_receive(self.radio.ptr, false) catch self.fail(.radio);
        }
    }

    pub fn reset(self: *Adapter) void {
        self.quiesce();
        self.first_counter = 0;
        if (owner.is_rcp) {
            rcp_state(self).rx_on_idle = true;
            const no_metrics: Radio.LinkMetrics = @bitCast(@as(u8, 0));
            for (&rcp_state(self).probes) |*entry| {
                const address = entry.* orelse continue;
                if (!self.unavailable) self.radio.set_ack_probing(address, no_metrics) catch |err| switch (err) {
                    error.NotFound => {},
                    else => self.fail(.radio),
                };
                entry.* = null;
            }
            if (self.shadow.alternate != null) {
                if (!self.unavailable) self.radio.set_alternate_short_address(null) catch self.fail(.radio);
                self.shadow.alternate = null;
            }
        }
    }

    fn record_counters(self: *Adapter, event: Radio.Event) void {
        switch (event) {
            .rx => |rx| if (rx.ack_security) |ack| rcp_state(self).floor.record(ack.key_index, ack.frame_counter),
            .tx_done => |done| if (done.sent_header) |header| {
                @memcpy(self.tx_psdu[0..header.len], header);
                const parsed = drivers.ieee802154.frame.parse(self.tx_psdu[0 .. self.tx_frame.length - Radio.fcs_len]) catch
                    self.fail(.radio);
                const security = parsed.security orelse self.fail(.radio);
                rcp_state(self).floor.record(security.key_index orelse self.fail(.radio), security.counter orelse self.fail(.radio));
            },
            else => {},
        }
    }

    /// Faults of every reason since `init`.
    pub fn fault_total(self: *const Adapter) u32 {
        var total: u32 = 0;
        for (self.faults.values) |count| total +|= count;
        return total;
    }

    fn count_fault(self: *Adapter, fault: Radio.Fault) void {
        self.faults.getPtr(fault.reason).* +|= fault.count;
    }

    fn discard(self: *Adapter) void {
        const refused = switch (self.phase) {
            .tx_staged, .scan_staged => self.staged.refused,
            else => false,
        };
        // Dropping driver events does not service foreground work.
        self.wake.store(self.held != null or refused or self.recovering, .release);
        _ = self.latch_quarantine();
        while (self.radio.poll()) |event| {
            if (owner.is_rcp) self.record_counters(event);
            if (event == .fault) {
                self.count_fault(event.fault);
                self.filter_configured = false;
            }
        }
    }

    fn pump_entry(self: *Adapter) void {
        if (!self.draining) {
            // Refusals stay staged until process can deliver their callback.
            _ = self.pump();
        }
    }

    fn pump(self: *Adapter) ?Radio.Event {
        switch (self.phase) {
            .sleep, .receive => self.apply_idle() catch return null,
            .tx_staged, .scan_staged => return self.pump_staged(),
            else => {},
        }
        return null;
    }

    fn pump_staged(self: *Adapter) ?Radio.Event {
        if (self.radio.fault_pending().pending) return null;
        const work = &self.staged.work;
        if (work.* == .tx and self.held != null) return null;
        const deadline = self.staged.deadline orelse return null;
        const expired = self.radio.now_us() >= deadline;
        if (!expired and !self.staged.refused) {
            const result = self.submit_staged(work);
            if (result) {
                self.phase = switch (work.*) {
                    .tx => .tx,
                    .scan => .scan,
                };
                return null;
            } else |err| {
                if (err == error.Busy or self.radio.fault_pending().pending) return null;
                self.staged.refused = true;
            }
        }
        if (!self.draining) {
            self.wake.store(true, .release);
            return null;
        }

        if (self.radio.fault_pending().pending) return null;
        return self.staged_terminal();
    }

    fn staged_terminal(self: *Adapter) Radio.Event {
        self.staged.synthetic = true;
        switch (self.staged.work) {
            .tx => |tx| {
                self.phase = .tx;
                return .{ .tx_done = .{
                    .status = if (self.staged.refused or tx == null or tx.?.tx_at_us != null)
                        .aborted
                    else
                        .channel_access_failure,
                    .timestamp_us = null,
                } };
            },
            .scan => {
                self.phase = .scan;
                return .{ .energy_scan_failed = error.Aborted };
            },
        }
    }

    fn submit_staged(self: *Adapter, work: *@FieldType(Staged, "work")) Radio.Error!void {
        // The operation borrows the radio channel. Apply the latest accepted
        // Receive first so the HAL can preserve it across the operation.
        if (owner.is_rcp) try self.apply_idle();
        return switch (work.*) {
            .tx => |*request| self.submit_tx(if (request.*) |*tx| tx else null),
            .scan => |scan| self.radio.energy_scan(scan.channel, scan.duration_us),
        };
    }

    fn submit_tx(self: *Adapter, request: ?*Radio.TxRequest) Radio.Error!void {
        if (!owner.is_rcp) self.apply_idle() catch {
            self.unapplied = null;
        };
        const tx = request orelse return error.InvalidFrame;
        if (owner.is_rcp) {
            const state = rcp_state(self);
            tx.receive_after = state.rx_on_idle and !state.sleep_pending;
            return state.transmit_with_poll_response(self.radio.ptr, tx, !state.sleep_pending);
        }
        try self.radio.transmit(tx);
    }

    fn apply_idle(self: *Adapter) Radio.Error!void {
        if (owner.is_rcp and rcp_state(self).sleep_pending) {
            self.unapplied = null;
            return;
        }
        if (self.unapplied == .receive) {
            if (owner.is_rcp) {
                try rcp_state(self).receive_after_exchange(self.radio.ptr, self.rx_channel);
            } else try self.radio.receive(self.rx_channel);
            self.unapplied = .idle_rx_on;
        }
        if (self.unapplied) |request| {
            try self.radio.set_rx_on_when_idle(request == .idle_rx_on and
                (!owner.is_rcp or rcp_state(self).rx_on_idle));
            self.unapplied = null;
        }
    }

    fn handle_event(self: *Adapter, instance: Instance, event: Radio.Event) void {
        if (owner.is_rcp) self.record_counters(event);
        if (event == .fault) {
            self.filter_configured = false;
            self.count_fault(event.fault);
            self.recovering = self.phase != .disabled;
            return;
        }
        if (self.phase == .disabled) return;
        switch (event) {
            .fault => unreachable,
            .rx => |rx| {
                var frame = copy_rx(rx, &self.rx_psdu);
                if (!owner.is_rcp and rx.ack_security != null) self.counter_reported = true;
                abi.otPlatRadioReceiveDone(instance, &frame, c.OT_ERROR_NONE);
            },
            .rx_error => |err| abi.otPlatRadioReceiveDone(instance, null, switch (err) {
                .overrun => c.OT_ERROR_NO_BUFS,
                .aborted => c.OT_ERROR_ABORT,
                .fcs => c.OT_ERROR_FCS,
            }),
            .tx_started => |started| {
                if (self.phase != .tx) return broken_event("tx_started");
                self.tx_frame.info.tx.timestamp = started.timestamp_us orelse 0;
                abi.otPlatRadioTxStarted(instance, &self.tx_frame);
            },
            .tx_done => |done| {
                if (self.phase != .tx) return broken_event("tx_done");
                var terminal = done;
                if (self.latch_quarantine()) {
                    terminal.status = .aborted;
                    terminal.ack = null;
                }
                self.finish_tx(instance, terminal);
            },
            .energy_scan_done, .energy_scan_failed => {
                if (self.phase != .scan) return broken_event("scan terminal");
                self.phase = self.resumed_phase();
                if (owner.is_rcp) {
                    if (!self.staged.synthetic) self.phase = .receive;
                    const channel = if (valid_channel(self.rx_channel)) self.rx_channel else self.staged.work.scan.channel;
                    self.settle_rcp_operation(self.staged.synthetic, channel, false);
                }
                c.otPlatRadioEnergyScanDone(instance, if (event == .energy_scan_done and !self.unavailable) event.energy_scan_done else invalid_rssi);
                if (owner.is_rcp) self.finish_rcp_sleep(instance);
            },
            .cca_done => broken_event("cca_done"),
        }
    }

    fn resumed_phase(self: *const Adapter) Phase {
        return switch (self.resume_phase) {
            .sleep => .sleep,
            .receive => .receive,
        };
    }

    fn settle_rcp_operation(self: *Adapter, rejected: bool, channel: u8, receive_after: bool) void {
        const state = rcp_state(self);
        const idle_rx = state.rx_on_idle and !state.sleep_pending;
        if (rejected) {
            if (self.phase == .receive and idle_rx and self.unapplied == null)
                self.unapplied = .idle_rx_on;
            return;
        }
        if (self.unavailable or self.unapplied == .receive or self.unapplied == .sleep) return;
        const selected = state.receive_intent_channel(self.radio.ptr);
        self.rx_channel = selected orelse channel;
        // The HAL snapshot is authoritative after a radio fault. Issuing a
        // Receive here could replace an unconsumed request on another channel.
        if (self.recovering or !idle_rx) return;
        if (selected == null) {
            self.unapplied = .receive;
        } else if (!receive_after) {
            self.unapplied = .idle_rx_on;
        }
    }

    fn finish_tx(self: *Adapter, instance: Instance, done: Radio.TxDone) void {
        const rejected = owner.is_rcp and self.staged.synthetic;
        self.phase = if (rejected) self.resumed_phase() else .receive;
        if (owner.is_rcp) {
            self.settle_rcp_operation(rejected, self.tx_frame.channel, if (self.staged.work.tx) |tx| tx.receive_after else false);
        } else {
            self.rx_channel = self.tx_frame.channel;
            self.unapplied = if (done.status == .aborted or self.staged.synthetic) .receive else null;
        }
        self.tx_frame.info.tx.timestamp = done.timestamp_us orelse 0;
        if (done.sent_header) |header| {
            @memcpy(self.tx_frame.psdu[0..header.len], header);
            self.tx_frame.info.tx.flags.is_header_updated = true;
            if (!owner.is_rcp) self.counter_reported = true;
        }

        var ack: abi.Frame = undefined;
        if (done.ack) |rx| ack = copy_rx(rx, &self.ack_psdu);
        const post_tx_channel = self.tx_frame.info.tx.rx_channel_after_tx_done;
        // SubMac::HandleTransmitDone issues a Receive even on failure when
        // the post-TX channel differs. Suppress it after quarantine or for
        // a TX never admitted.
        const suppress_retune = rejected or self.unavailable;
        if (suppress_retune) self.tx_frame.info.tx.rx_channel_after_tx_done = self.tx_frame.channel;
        abi.otPlatRadioTxDone(instance, &self.tx_frame, if (done.ack != null) &ack else null, switch (done.status) {
            .sent, .acked => c.OT_ERROR_NONE,
            .no_ack => c.OT_ERROR_NO_ACK,
            .channel_access_failure => c.OT_ERROR_CHANNEL_ACCESS_FAILURE,
            .aborted, .failed, .missed => c.OT_ERROR_ABORT,
        });
        if (suppress_retune) self.tx_frame.info.tx.rx_channel_after_tx_done = post_tx_channel;
        if (owner.is_rcp) self.finish_rcp_sleep(instance);
    }

    fn finish_rcp_sleep(self: *Adapter, instance: Instance) void {
        if (rcp_state(self).sleep_pending and !microzig_ot_rcp_submac_busy(instance)) {
            self.sleep_rcp(true);
        }
    }

    fn sleep_rcp(self: *Adapter, explicit: bool) void {
        self.retire_rcp_listening(explicit);
        rcp_state(self).sleep_pending = false;
        self.phase = .sleep;
        self.unapplied = null;
    }

    fn request_rcp_sleep(self: *Adapter, instance: Instance, explicit: bool) void {
        const busy = switch (self.phase) {
            .disabled => return,
            .sleep, .receive => microzig_ot_rcp_submac_busy(instance),
            .tx_staged, .tx, .scan_staged, .scan => true,
        };
        if (busy) {
            // SubMac also calls Sleep during retry backoff with idle RX off.
            // Only explicit raw sleep needs to override the terminal policy.
            rcp_state(self).sleep_pending = rcp_state(self).sleep_pending or explicit;
            self.unapplied = null;
            self.retire_rcp_listening(explicit);
        } else self.sleep_rcp(explicit);
    }

    fn retire_rcp_listening(self: *Adapter, close_poll: bool) void {
        if (self.latch_quarantine()) return;
        rcp_state(self).sleep_after_receive(self.radio.ptr, close_poll) catch |err| {
            if (!self.fault_refusal(err)) self.fail(.radio);
            _ = rcp_state(self).recover_fault_receive(self.radio.ptr, false) catch self.fail(.radio);
        };
        if (self.phase == .tx or self.phase == .tx_staged) {
            if (self.staged.work.tx) |*request| request.receive_after = false;
        }
    }

    fn copy_rx(rx: Radio.RxFrame, psdu: *[Radio.max_psdu_len]u8) abi.Frame {
        @memcpy(psdu[0..rx.bytes.len], rx.bytes);
        psdu[rx.bytes.len..][0..Radio.fcs_len].* = rx.fcs;
        return .{
            .psdu = psdu,
            .length = @intCast(rx.bytes.len + Radio.fcs_len),
            .channel = rx.channel,
            .info = .{ .rx = .{
                .timestamp = rx.timestamp_us orelse 0,
                .ack_frame_counter = if (rx.ack_security) |ack| ack.frame_counter else 0,
                .ack_key_id = if (rx.ack_security) |ack| ack.key_index else 0,
                .rssi = rx.rssi,
                .lqi = rx.lqi,
                .flags = .{
                    .acked_with_frame_pending = rx.acked_with_frame_pending,
                    .acked_with_sec_enh_ack = rx.ack_security != null,
                },
            } },
        };
    }

    fn request_tx(self: *Adapter) ?Radio.TxRequest {
        const frame = &self.tx_frame;
        if (frame.length < Radio.fcs_len + 2 or frame.length > Radio.max_psdu_len) return null;
        if (owner.is_rcp and !valid_channel(frame.channel)) return null;
        const tx = frame.info.tx;
        const timed = tx.delay_base_time != 0 or tx.delay != 0;
        return .{
            .bytes = frame.psdu[0 .. frame.length - Radio.fcs_len],
            .channel = frame.channel,
            .csma_ca = tx.flags.csma_ca_enabled,
            // The most the radio takes: IEEE 802.15.4-2015 Table 86.
            .max_csma_backoffs = if (timed) 0 else @min(tx.max_csma_backoffs, 5),
            // OpenThread retries more often than the radio would, after longer waits, and also when the channel is busy.
            .max_frame_retries = 0,
            .tx_at_us = if (timed) extend_time(self.radio.now_us(), tx.delay_base_time +% tx.delay) else null,
            .tx_power = if (tx.power == c.OT_RADIO_POWER_INVALID) null else tx.power,
            .security = if (tx.flags.is_security_processed or frame.psdu[0] & 0x08 == 0)
                .none
            else if (tx.flags.is_header_updated)
                .keep_counter
            else
                .assign_counter,
            .receive_after = !owner.is_rcp or (rcp_state(self).rx_on_idle and !rcp_state(self).sleep_pending),
        };
    }

    fn replay(self: *Adapter) void {
        const radio = self.radio;
        const shadow = &self.shadow;
        if (!self.filter_configured) {
            radio.set_accept_unaddressed(true) catch self.fail(.radio);
            self.filter_configured = true;
        }
        if (shadow.pan_id) |pan| radio.set_pan_id(pan);
        if (shadow.short) |addr| radio.set_short_address(addr);
        if (shadow.extended) |addr| radio.set_extended_address(addr);
        if (shadow.promiscuous) |enabled| radio.set_promiscuous(enabled);
        if (shadow.alternate) |addr| radio.set_alternate_short_address(addr) catch self.fail(.radio);
        if (shadow.power) |dbm| radio.set_tx_power(dbm) catch self.fail(.radio);
        if (shadow.cca_threshold) |dbm| radio.set_cca_threshold(dbm) catch self.fail(.radio);

        if (shadow.src_dirty) self.sync_sources() catch self.fail(.radio);
    }

    fn sync_sources(self: *Adapter) Radio.Error!void {
        const radio = self.radio;
        const shadow = &self.shadow;
        // While rebuilding, pending replies must include peers whose entry is absent.
        shadow.src_incomplete = true;
        try radio.set_src_match_enabled(false);
        try radio.clear_src_match(.short);
        try radio.clear_src_match(.extended);
        var complete = true;
        for (shadow.sources.items) |address| {
            radio.add_src_match(address) catch |err| switch (err) {
                error.NoSpace => complete = false,
                else => return err,
            };
        }
        try radio.set_src_match_enabled(shadow.src_enabled and complete);
        shadow.src_incomplete = !complete;
    }

    fn install_rcp_source(self: *Adapter, address: Radio.Address) Radio.Error!void {
        // The shadow can contain removals or clears queued during the fault.
        // Reconcile those before asking the HAL to admit another entry.
        if (!self.applies_settings() or self.shadow.src_incomplete) try self.sync_sources();
        self.radio.add_src_match(address) catch |err| {
            if (!self.fault_refusal(err)) return err;
            // A fault during admission can leave the radio disabled. The HAL
            // can validate and update source matching with the radio off.
            try self.sync_sources();
            try self.radio.add_src_match(address);
        };
    }

    fn change_source(self: *Adapter, address: Radio.Address, add: bool) c.otError {
        const shadow = &self.shadow;
        const index = for (shadow.sources.items, 0..) |entry, i| {
            if (std.meta.eql(entry, address)) break i;
        } else null;

        if (add) {
            if (index != null) return c.OT_ERROR_NONE;
            if (shadow.sources.items.len == shadow.sources.capacity) return c.OT_ERROR_NO_BUFS;
            if (owner.is_rcp) {
                self.install_rcp_source(address) catch |err| return switch (err) {
                    error.NoSpace => c.OT_ERROR_NO_BUFS,
                    error.Busy => c.OT_ERROR_BUSY,
                    else => if (self.fault_refusal(err)) c.OT_ERROR_BUSY else c.OT_ERROR_FAILED,
                };
            } else if (self.applies_settings()) self.radio.add_src_match(address) catch |err| switch (err) {
                error.NoSpace => return c.OT_ERROR_NO_BUFS,
                else => if (!self.fault_refusal(err)) return c.OT_ERROR_FAILED,
            };
            shadow.sources.appendAssumeCapacity(address);
        } else {
            const i = index orelse return c.OT_ERROR_NO_ADDRESS;
            if (self.applies_settings() and !shadow.src_incomplete) self.radio.remove_src_match(address) catch |err| switch (err) {
                error.NotFound => return c.OT_ERROR_NO_ADDRESS,
                else => if (!self.fault_refusal(err)) return c.OT_ERROR_FAILED,
            };
            _ = shadow.sources.orderedRemove(i);
            if (self.applies_settings() and shadow.src_incomplete) self.sync_sources() catch |err| {
                if (!self.fault_refusal(err)) return c.OT_ERROR_FAILED;
            };
        }
        shadow.src_dirty = true;
        return c.OT_ERROR_NONE;
    }

    fn clear_sources(self: *Adapter, kind: Radio.AddressKind) void {
        self.shadow.src_dirty = true;
        const sources = &self.shadow.sources;
        var i: usize = 0;
        while (i < sources.items.len) {
            if (sources.items[i] == kind) {
                _ = sources.orderedRemove(i);
            } else i += 1;
        }
        if (!self.applies_settings()) return;
        const result = if (self.shadow.src_incomplete) self.sync_sources() else self.radio.clear_src_match(kind);
        result catch |err| {
            if (!self.fault_refusal(err)) self.fail(.radio);
        };
    }

    fn fault_refusal(self: *const Adapter, err: Radio.Error) bool {
        return switch (err) {
            error.Aborted, error.InvalidState, error.HardwareFault => self.recovering or self.radio.fault_pending().pending,
            else => false,
        };
    }

    fn applies_settings(self: *const Adapter) bool {
        return self.phase != .disabled and !self.unavailable and !self.recovering and !self.radio.fault_pending().pending;
    }
};

const Shadow = struct {
    pan_id: ?u16 = null,
    short: ?u16 = null,
    extended: ?[8]u8 = null,
    alternate: ??u16 = null,
    promiscuous: ?bool = null,
    power: ?i8 = null,
    cca_threshold: ?i8 = null,
    src_enabled: bool = false,
    src_dirty: bool = false,
    src_incomplete: bool = false,
    // Bound replay storage to OpenThread's largest default child table.
    source_buffer: [64]Radio.Address = undefined,
    sources: std.ArrayList(Radio.Address) = .empty,
};

fn broken_event(event: []const u8) void {
    if (builtin.mode.runtimeSafety()) {
        std.log.err("unexpected radio event: {s}", .{event});
        std.debug.assert(false);
    }
}

fn extend_time(now: u64, time: u32) u64 {
    const low: u32 = @truncate(now);
    const delta: i32 = @bitCast(time -% low);
    // A time before the radio clock epoch is already past.
    return if (delta < 0) now -| @abs(delta) else now +| @as(u32, @intCast(delta));
}

pub export fn otPlatRadioGetCaps(instance: Instance) c.otRadioCaps {
    const caps = adapter_from(instance).radio.capabilities();
    var result: c.otRadioCaps = c.OT_RADIO_CAPS_ACK_TIMEOUT |
        c.OT_RADIO_CAPS_CSMA_BACKOFF | c.OT_RADIO_CAPS_SLEEP_TO_TX | c.OT_RADIO_CAPS_TRANSMIT_SEC |
        c.OT_RADIO_CAPS_TRANSMIT_FRAME_POWER;
    if (owner.has_csl) result |= c.OT_RADIO_CAPS_TRANSMIT_TIMING | c.OT_RADIO_CAPS_RECEIVE_TIMING;
    if (owner.is_rcp) result |= c.OT_RADIO_CAPS_RX_ON_WHEN_IDLE;
    if (caps.energy_scan) result |= c.OT_RADIO_CAPS_ENERGY_SCAN;
    if (caps.alternate_short_address) result |= c.OT_RADIO_CAPS_ALT_SHORT_ADDR;
    return result;
}

pub export fn otPlatRadioGetState(instance: Instance) c.otRadioState {
    const self = adapter_from(instance);
    return switch (self.phase) {
        .disabled => c.OT_RADIO_STATE_DISABLED,
        .sleep => c.OT_RADIO_STATE_SLEEP,
        .receive => c.OT_RADIO_STATE_RECEIVE,
        .tx, .tx_staged => c.OT_RADIO_STATE_TRANSMIT,
        .scan, .scan_staged => switch (self.resume_phase) {
            .sleep => c.OT_RADIO_STATE_SLEEP,
            .receive => c.OT_RADIO_STATE_RECEIVE,
        },
    };
}

pub export fn otPlatRadioIsEnabled(instance: Instance) bool {
    return adapter_from(instance).phase != .disabled;
}

pub export fn otPlatRadioEnable(instance: Instance) c.otError {
    const self = adapter_from(instance);
    if (self.latch_quarantine()) return c.OT_ERROR_FAILED;
    if (self.phase != .disabled) return c.OT_ERROR_NONE;
    self.discard();
    if (self.latch_quarantine()) return c.OT_ERROR_FAILED;
    self.recovering = false;
    self.replay();
    self.radio.enable() catch |err| {
        if (!owner.is_rcp or (err != error.HardwareFault and !self.latch_quarantine())) self.fail(.radio);
        self.unavailable = true;
        return c.OT_ERROR_FAILED;
    };
    self.phase = .sleep;
    self.unapplied = .sleep;
    self.pump_entry();
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioDisable(instance: Instance) c.otError {
    const self = adapter_from(instance);
    if (owner.is_rcp) {
        self.quiesce();
        return c.OT_ERROR_NONE;
    }
    switch (self.phase) {
        .disabled => return c.OT_ERROR_NONE,
        .sleep => {},
        else => return c.OT_ERROR_INVALID_STATE,
    }
    self.radio.disable() catch |err| switch (err) {
        // Teardown has sealed publication. Enable will verify retirement.
        error.HardwareFault => {},
        else => if (!self.fault_refusal(err)) self.fail(.radio),
    };
    self.phase = .disabled;
    self.unapplied = null;
    self.recovering = false;
    self.discard();
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioSleep(instance: Instance) c.otError {
    const self = adapter_from(instance);
    if (owner.is_rcp) {
        self.request_rcp_sleep(instance, false);
        return c.OT_ERROR_NONE;
    }
    switch (self.phase) {
        .disabled => return c.OT_ERROR_INVALID_STATE,
        .sleep => {},
        .receive => {
            self.phase = .sleep;
            self.unapplied = .sleep;
        },
        else => return c.OT_ERROR_BUSY,
    }
    self.pump_entry();
    return c.OT_ERROR_NONE;
}

fn valid_channel(channel: u8) bool {
    return channel >= 11 and channel <= 26;
}

pub export fn otPlatRadioReceive(instance: Instance, channel: u8) c.otError {
    const self = adapter_from(instance);
    if (self.latch_quarantine()) return c.OT_ERROR_FAILED;
    switch (self.phase) {
        .sleep, .receive => {},
        else => return c.OT_ERROR_INVALID_STATE,
    }
    if (owner.is_rcp) {
        if (!valid_channel(channel)) return c.OT_ERROR_INVALID_ARGS;
        if (rcp_state(self).sleep_pending) return c.OT_ERROR_NONE;
        var request: Adapter.IdleRequest = .receive;
        if (!self.draining and self.applies_settings()) {
            if (rcp_state(self).receive_after_exchange(self.radio.ptr, channel)) {
                request = .idle_rx_on;
            } else |err| if (!self.fault_refusal(err)) return switch (err) {
                error.InvalidArgument => c.OT_ERROR_INVALID_ARGS,
                error.InvalidState => c.OT_ERROR_INVALID_STATE,
                error.Busy => c.OT_ERROR_BUSY,
                error.Unsupported => c.OT_ERROR_NOT_IMPLEMENTED,
                else => c.OT_ERROR_FAILED,
            };
        }
        self.phase = .receive;
        self.rx_channel = channel;
        self.unapplied = request;
        self.pump_entry();
        return c.OT_ERROR_NONE;
    }
    self.phase = .receive;
    self.rx_channel = channel;
    self.unapplied = .receive;
    self.pump_entry();
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioReceiveAt(instance: Instance, channel: u8, start: u32, duration_us: u32) c.otError {
    const self = adapter_from(instance);
    if (self.latch_quarantine()) return c.OT_ERROR_FAILED;
    if (self.phase == .disabled) return c.OT_ERROR_INVALID_STATE;
    self.radio.receive_at(channel, extend_time(self.radio.now_us(), start), duration_us) catch |err| return switch (err) {
        error.InvalidArgument => c.OT_ERROR_INVALID_ARGS,
        else => c.OT_ERROR_FAILED,
    };
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioGetTransmitBuffer(instance: Instance) *abi.Frame {
    return &adapter_from(instance).tx_frame;
}

pub export fn otPlatRadioTransmit(instance: Instance, frame: *abi.Frame) c.otError {
    const self = adapter_from(instance);
    if (self.latch_quarantine()) {
        // The Spinel guard rejects new requests. SubMac can still submit an
        // already accepted TX after that guard, or retry from a TX terminal.
        std.debug.assert(frame == &self.tx_frame);
        self.stage_quarantined_tx();
        return c.OT_ERROR_NONE;
    }
    self.resume_phase = switch (self.phase) {
        .sleep => .sleep,
        .receive => .receive,
        else => return c.OT_ERROR_INVALID_STATE,
    };
    std.debug.assert(frame == &self.tx_frame);
    self.phase = .tx_staged;
    self.staged = .{
        .deadline = if (self.held != null) null else self.radio.now_us() +| staging_us,
        .work = .{ .tx = self.request_tx() },
    };
    self.pump_entry();
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioEnergyScan(instance: Instance, channel: u8, duration_ms: u16) c.otError {
    const self = adapter_from(instance);
    if (self.latch_quarantine()) return c.OT_ERROR_FAILED;
    self.resume_phase = switch (self.phase) {
        .disabled => return c.OT_ERROR_INVALID_STATE,
        .sleep => .sleep,
        .receive => .receive,
        else => return c.OT_ERROR_BUSY,
    };
    if (!self.radio.capabilities().energy_scan) return c.OT_ERROR_NOT_IMPLEMENTED;
    self.phase = .scan_staged;
    self.staged = .{
        .deadline = self.radio.now_us() +| staging_us,
        .work = .{ .scan = .{ .channel = channel, .duration_us = @as(u32, duration_ms) * 1000 } },
    };
    self.pump_entry();
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioGetRssi(instance: Instance) i8 {
    const self = adapter_from(instance);
    if (self.phase != .receive or self.recovering) return invalid_rssi;
    const start = self.radio.now_us();
    while (!self.radio.fault_pending().pending) {
        const result = if (self.apply_idle()) self.radio.rssi() else |err| err;
        if (result) |sample| return sample else |err| switch (err) {
            error.Busy, error.InvalidState => {},
            else => return invalid_rssi,
        }
        if (self.radio.now_us() -| start >= 1000) break;
    }
    return invalid_rssi;
}

pub export fn otPlatRadioGetNow(instance: Instance) u64 {
    return adapter_from(instance).radio.now_us();
}

pub export fn otPlatRadioGetReceiveSensitivity(instance: Instance) i8 {
    return adapter_from(instance).radio.receive_sensitivity();
}

pub export fn otPlatRadioGetIeeeEui64(instance: Instance, address: *[8]u8) void {
    address.* = adapter_from(instance).eui64;
}

pub export fn otPlatRadioGetSupportedChannelMask(instance: Instance) u32 {
    return adapter_from(instance).supported_channels & channel_mask;
}

pub export fn otPlatRadioGetPreferredChannelMask(instance: Instance) u32 {
    return adapter_from(instance).preferred_channels & otPlatRadioGetSupportedChannelMask(instance);
}

pub export fn otPlatRadioSetPanId(instance: Instance, pan: u16) void {
    const self = adapter_from(instance);
    self.shadow.pan_id = pan;
    if (self.applies_settings()) self.radio.set_pan_id(pan);
}

pub export fn otPlatRadioSetShortAddress(instance: Instance, address: u16) void {
    const self = adapter_from(instance);
    self.shadow.short = address;
    if (self.applies_settings()) self.radio.set_short_address(address);
}

pub export fn otPlatRadioSetExtendedAddress(instance: Instance, address: *const c.otExtAddress) void {
    const self = adapter_from(instance);
    self.shadow.extended = address.m8;
    if (self.applies_settings()) self.radio.set_extended_address(address.m8);
}

pub export fn otPlatRadioSetAlternateShortAddress(instance: Instance, address: u16) void {
    const self = adapter_from(instance);
    if (!self.radio.capabilities().alternate_short_address) return;
    const alt: ?u16 = if (address == 0xfffe) null else address;
    self.shadow.alternate = alt;
    if (self.applies_settings()) self.radio.set_alternate_short_address(alt) catch |err| {
        if (!self.fault_refusal(err)) self.fail(.radio);
    };
}

pub export fn otPlatRadioGetPromiscuous(instance: Instance) bool {
    const self = adapter_from(instance);
    return self.shadow.promiscuous orelse self.radio.get_promiscuous();
}

pub export fn otPlatRadioSetPromiscuous(instance: Instance, enabled: bool) void {
    const self = adapter_from(instance);
    self.shadow.promiscuous = enabled;
    if (self.applies_settings()) self.radio.set_promiscuous(enabled);
}

fn set_level(instance: Instance, dbm: i8, comptime field: []const u8, comptime set: fn (Radio, i8) Radio.Error!void) c.otError {
    const self = adapter_from(instance);
    // Only the radio knows which levels it has, so ask it in every state, disabled included.
    set(self.radio, dbm) catch |err| return switch (err) {
        error.InvalidArgument => c.OT_ERROR_INVALID_ARGS,
        error.Unsupported => c.OT_ERROR_NOT_IMPLEMENTED,
        else => c.OT_ERROR_FAILED,
    };
    @field(self.shadow, field) = dbm;
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioSetTransmitPower(instance: Instance, dbm: i8) c.otError {
    return set_level(instance, dbm, "power", Radio.set_tx_power);
}

pub export fn otPlatRadioGetTransmitPower(instance: Instance, dbm: ?*i8) c.otError {
    const out = dbm orelse return c.OT_ERROR_INVALID_ARGS;
    const self = adapter_from(instance);
    out.* = self.shadow.power orelse self.radio.get_tx_power();
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioSetCcaEnergyDetectThreshold(instance: Instance, dbm: i8) c.otError {
    return set_level(instance, dbm, "cca_threshold", Radio.set_cca_threshold);
}

pub export fn otPlatRadioGetCcaEnergyDetectThreshold(instance: Instance, dbm: ?*i8) c.otError {
    const out = dbm orelse return c.OT_ERROR_INVALID_ARGS;
    const self = adapter_from(instance);
    out.* = self.shadow.cca_threshold orelse (self.radio.get_cca_threshold() catch |err| return switch (err) {
        error.Unsupported => c.OT_ERROR_NOT_IMPLEMENTED,
        else => c.OT_ERROR_FAILED,
    });
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioEnableSrcMatch(instance: Instance, enabled: bool) void {
    const self = adapter_from(instance);
    self.shadow.src_dirty = true;
    self.shadow.src_enabled = enabled;
    if (self.applies_settings()) self.radio.set_src_match_enabled(enabled and !self.shadow.src_incomplete) catch |err| {
        if (!self.fault_refusal(err)) self.fail(.radio);
    };
}

pub export fn otPlatRadioAddSrcMatchShortEntry(instance: Instance, address: u16) c.otError {
    return adapter_from(instance).change_source(.{ .short = address }, true);
}

pub export fn otPlatRadioClearSrcMatchShortEntry(instance: Instance, address: u16) c.otError {
    return adapter_from(instance).change_source(.{ .short = address }, false);
}

pub export fn otPlatRadioAddSrcMatchExtEntry(instance: Instance, address: *const c.otExtAddress) c.otError {
    return adapter_from(instance).change_source(.{ .extended = address.m8 }, true);
}

pub export fn otPlatRadioClearSrcMatchExtEntry(instance: Instance, address: *const c.otExtAddress) c.otError {
    return adapter_from(instance).change_source(.{ .extended = address.m8 }, false);
}

pub export fn otPlatRadioClearSrcMatchShortEntries(instance: Instance) void {
    adapter_from(instance).clear_sources(.short);
}

pub export fn otPlatRadioClearSrcMatchExtEntries(instance: Instance) void {
    adapter_from(instance).clear_sources(.extended);
}

pub export fn otPlatRadioSetMacKey(
    instance: Instance,
    _: u8,
    index: u8,
    previous: ?*const c.otMacKeyMaterial,
    current: ?*const c.otMacKeyMaterial,
    next: ?*const c.otMacKeyMaterial,
    key_type: c.otRadioKeyType,
) void {
    const self = adapter_from(instance);
    var keys: Radio.MacKeys = .{
        .index = index,
        .previous = @splat(0),
        .current = @splat(0),
        .next = @splat(0),
        .frame_counter = self.first_counter,
    };
    if (index != 0) {
        if (key_type != c.OT_KEY_TYPE_LITERAL_KEY or previous == null or current == null or next == null) self.fail(.radio);
        keys.previous = previous.?.mKeyMaterial.mKey.m8;
        keys.current = current.?.mKeyMaterial.mKey.m8;
        keys.next = next.?.mKeyMaterial.mKey.m8;
    }
    if (owner.is_rcp) {
        rcp_state(self).floor.install(&keys);
        self.radio.set_mac_keys(&keys) catch self.fail(.radio);
        if (keys.index != 0) self.radio.raise_frame_counter(keys.frame_counter) catch self.fail(.radio);
        return;
    }
    if (!self.initialized) {
        self.radio.set_mac_keys(&keys) catch self.fail(.radio);
        return;
    }
    var counter = keys.frame_counter;
    if (self.held) |held| if (held.keys) |old| {
        if (index != 0 and old.index != 0 and std.mem.eql(u8, &old.current, &keys.current))
            counter = @max(counter, held.counter);
    };
    self.hold(.{ .keys = keys, .counter = counter });
}

/// OpenThread resets the counter just before it passes a new key. The radio may still send ACKs
/// under the old key, so it must not see the reset until it has the new one.
pub export fn otPlatRadioSetMacFrameCounter(instance: Instance, counter: u32) void {
    const self = adapter_from(instance);
    if (owner.is_rcp) {
        self.first_counter = counter;
        rcp_state(self).floor.raise(counter);
        self.radio.raise_frame_counter(counter) catch self.fail(.radio);
        return;
    }
    if (!self.initialized) {
        // The radio may have spent counters past the stored one before the last reset.
        self.first_counter = if (counter == 0) 0 else counter +| Radio.unreported_counters;
        self.radio.raise_frame_counter(self.first_counter) catch self.fail(.radio);
        return;
    }
    self.first_counter = counter;
    if (self.held) |*held| {
        held.counter = @max(held.counter, counter);
    } else self.hold(.{ .counter = counter });
}

pub export fn otPlatRadioSetMacFrameCounterIfLarger(instance: Instance, counter: u32) void {
    const self = adapter_from(instance);
    if (owner.is_rcp) {
        otPlatRadioSetMacFrameCounter(instance, @max(self.first_counter, counter));
        return;
    }
    if (self.held) |*held| {
        held.counter = @max(held.counter, counter);
        self.first_counter = @max(self.first_counter, counter);
    } else self.radio.raise_frame_counter(counter) catch self.fail(.radio);
}

fn peer(short: u16, extended: *const c.otExtAddress) Radio.Peer {
    var bytes = extended.m8;
    std.mem.reverse(u8, &bytes);
    return .{ .short = short, .extended = bytes };
}

pub export fn otPlatRadioEnableCsl(instance: Instance, period: u32, short: u16, extended: ?*const c.otExtAddress) c.otError {
    const self = adapter_from(instance);
    const csl: ?Radio.Csl = if (period == 0) null else .{
        .period = std.math.cast(u16, period) orelse return c.OT_ERROR_FAILED,
        .peer = peer(short, extended orelse return c.OT_ERROR_FAILED),
    };
    self.radio.set_csl(csl) catch return c.OT_ERROR_FAILED;
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioResetCsl(instance: Instance) c.otError {
    return otPlatRadioEnableCsl(instance, 0, 0, null);
}

pub export fn otPlatRadioUpdateCslSampleTime(instance: Instance, time: u32) void {
    const self = adapter_from(instance);
    self.radio.set_csl_sample_time(extend_time(self.radio.now_us(), time)) catch self.fail(.radio);
}

pub export fn otPlatRadioGetCslAccuracy(instance: Instance) u8 {
    const self = adapter_from(instance);
    const accuracy = self.radio.clock_accuracy() catch self.fail(.radio);
    return accuracy.ppm;
}

/// The measured SFD error plus the timed launch's lateness bound, rounded up
/// to 10 us units and saturating: a conservative addition that makes the
/// advertised value cover this device's own transmit lateness
/// (ieee802154-enhanced.md decision 6).
pub export fn otPlatRadioGetCslUncertainty(instance: Instance) u8 {
    const self = adapter_from(instance);
    const accuracy = self.radio.clock_accuracy() catch self.fail(.radio);
    const lateness_us = self.radio.tx_at_lateness_us() catch self.fail(.radio);
    const lateness_10us = (@as(u32, lateness_us) + 9) / 10;
    return @intCast(@min(std.math.maxInt(u8), accuracy.uncertainty_10us + lateness_10us));
}

/// OpenThread hands a CSL frame over kCslRequestAhead before its time, for its
/// own work, plus this. There is no bus to the radio here, but the driver needs
/// time to queue and launch the frame in the same way. The CSL transmitter is
/// the only reader in a node; it reads the value when the instance is made.
pub export fn otPlatRadioGetBusLatency(instance: Instance) u32 {
    return adapter_from(instance).radio.tx_at_lead_us() catch 0;
}

pub export fn otPlatRadioConfigureEnhAckProbing(
    instance: Instance,
    metrics: abi.LinkMetrics,
    short: u16,
    extended: ?*const c.otExtAddress,
) c.otError {
    const addr = extended orelse return c.OT_ERROR_INVALID_ARGS;
    const flags = metrics.flags;
    if (flags.pdu_count or flags.reserved) return c.OT_ERROR_FAILED;
    if (owner.is_rcp) {
        const self = adapter_from(instance);
        return configure_rcp_probing(self, peer(short, addr), .{
            .lqi = flags.lqi,
            .link_margin = flags.link_margin,
            .rssi = flags.rssi,
        });
    }
    adapter_from(instance).radio.set_ack_probing(peer(short, addr), .{
        .lqi = flags.lqi,
        .link_margin = flags.link_margin,
        .rssi = flags.rssi,
    }) catch |err| return switch (err) {
        error.NoSpace => c.OT_ERROR_NO_BUFS,
        error.NotFound => c.OT_ERROR_NOT_FOUND,
        else => c.OT_ERROR_FAILED,
    };
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioSetRxOnWhenIdle(instance: Instance, enabled: bool) void {
    if (owner.is_rcp) {
        const self = adapter_from(instance);
        if (rcp_state(self).rx_on_idle == enabled) return;
        rcp_state(self).rx_on_idle = enabled;
        if (!enabled and self.phase != .disabled) {
            self.unapplied = null;
            self.retire_rcp_listening(false);
        } else if (self.phase == .receive and !rcp_state(self).sleep_pending) {
            if (self.unapplied == null) self.unapplied = .idle_rx_on;
            self.pump_entry();
        }
    }
}

pub export fn otPlatRadioGetFemLnaGain(_: Instance, out: ?*i8) c.otError {
    if (out == null) return c.OT_ERROR_INVALID_ARGS;
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub export fn otPlatRadioSetFemLnaGain(_: Instance, _: i8) c.otError {
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub export fn otPlatRadioSetCoexEnabled(_: Instance, _: bool) c.otError {
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub export fn otPlatRadioIsCoexEnabled(_: Instance) bool {
    return false;
}

pub export fn otPlatRadioGetCoexMetrics(_: Instance, out: ?*c.otRadioCoexMetrics) c.otError {
    if (out == null) return c.OT_ERROR_INVALID_ARGS;
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub export fn otPlatRadioSetRegion(_: Instance, _: u16) c.otError {
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub export fn otPlatRadioGetRegion(_: Instance, out: ?*u16) c.otError {
    if (out == null) return c.OT_ERROR_INVALID_ARGS;
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub export fn otPlatRadioSetChannelMaxTransmitPower(_: Instance, _: u8, _: i8) c.otError {
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub export fn otPlatRadioSetChannelTargetPower(_: Instance, _: u8, _: i16) c.otError {
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub export fn otPlatRadioAddCalibratedPower(_: Instance, _: u8, _: i16, raw: ?[*]const u8, _: u16) c.otError {
    if (raw == null) return c.OT_ERROR_INVALID_ARGS;
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub export fn otPlatRadioClearCalibratedPowers(_: Instance) c.otError {
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub export fn otPlatRadioGetRawPowerSetting(_: Instance, _: u8, setting: ?[*]u8, length: ?*u16) c.otError {
    if (setting == null or length == null) return c.OT_ERROR_INVALID_ARGS;
    return c.OT_ERROR_NOT_IMPLEMENTED;
}

pub const RcpState = struct {
    pub const TransmitWithPollResponse = *const fn (*anyopaque, *const Radio.TxRequest, bool) Radio.Error!void;
    pub const SleepAfterReceive = *const fn (*anyopaque, bool) Radio.Error!void;
    pub const ReceiveAfterExchange = *const fn (*anyopaque, u8) Radio.Error!void;
    pub const ReceiveIntentChannel = *const fn (*anyopaque) ?u8;
    pub const RecoverFaultReceive = *const fn (*anyopaque, bool) Radio.Error!?u8;
    sleep_after_receive: SleepAfterReceive,
    transmit_with_poll_response: TransmitWithPollResponse,
    receive_after_exchange: ReceiveAfterExchange,
    receive_intent_channel: ReceiveIntentChannel,
    recover_fault_receive: RecoverFaultReceive,
    is_quarantined: ?*const fn (*anyopaque) bool = null,
    floor: CounterFloor = .{},
    probes: [16]?Radio.Peer = @splat(null),
    rx_on_idle: bool = true,
    sleep_pending: bool = false,
};

fn rcp_state(adapter: *Adapter) *RcpState {
    const rcp: *@import("rcp.zig").Rcp = @alignCast(@fieldParentPtr("adapter", adapter));
    return &rcp.radio_state;
}

// Keep four datasets' worth of distinct keys, in latest-installation order.
const CounterFloor = struct {
    const Entry = struct { key: [16]u8, indexes: u128, high: u32 };
    entries: [12]?Entry = @splat(null),
    active: ?[3][16]u8 = null,

    fn find(self: *const CounterFloor, key: [16]u8) ?usize {
        for (self.entries, 0..) |maybe, i| {
            const entry = maybe orelse break;
            if (std.mem.eql(u8, &key, &entry.key)) return i;
        }
        return null;
    }

    fn is_active(self: *const CounterFloor, key: [16]u8) bool {
        const active = self.active orelse return false;
        for (active) |candidate| {
            if (std.mem.eql(u8, &key, &candidate)) return true;
        }
        return false;
    }

    fn install(self: *CounterFloor, keys: *Radio.MacKeys) void {
        if (keys.index == 0) {
            self.active = null;
            return;
        }

        const indexes = [_]u8{ if (keys.index == 1) 128 else keys.index - 1, keys.index, if (keys.index == 128) 1 else keys.index + 1 };
        const trio = [_][16]u8{ keys.previous, keys.current, keys.next };
        // Promote the whole trio after looking up the old floors, so an
        // insertion cannot evict a later key in the same installation.
        var promoted: [3]Entry = undefined;
        for (trio, indexes, &promoted) |key, index, *entry| {
            const previous = if (self.find(key)) |pos| self.entries[pos] else null;
            if (previous) |entry_for_key| {
                if (!self.is_active(key))
                    keys.frame_counter = @max(keys.frame_counter, entry_for_key.high +| Radio.unreported_counters);
            }
            entry.* = .{ .key = key, .indexes = index_bit(index), .high = 0 };
        }
        for (promoted) |entry| {
            const found = self.find(entry.key);
            const pos = found orelse self.entries.len - 1;
            var newest = if (found != null) self.entries[pos].? else entry;
            newest.indexes |= entry.indexes;
            newest.high = @max(newest.high, keys.frame_counter);
            std.mem.copyBackwards(?Entry, self.entries[1..][0..pos], self.entries[0..pos]);
            self.entries[0] = newest;
        }
        self.active = trio;
    }

    fn raise(self: *CounterFloor, counter: u32) void {
        if (self.active) |active| {
            const entry = &self.entries[self.find(active[1]).?].?;
            entry.high = @max(entry.high, counter);
        }
    }

    fn record(self: *CounterFloor, index: u8, counter: u32) void {
        if (index == 0 or index > 128) return;
        const mask = index_bit(index);
        // Events already queued when a key changes report only the index.
        // Preserve a conservative floor for all cached matches.
        for (&self.entries) |*maybe| {
            const entry = if (maybe.*) |*entry| entry else break;
            if (entry.indexes & mask != 0) entry.high = @max(entry.high, counter);
        }
    }

    fn index_bit(index: u8) u128 {
        return @as(u128, 1) << @as(u7, @intCast(index - 1));
    }
};

extern fn microzig_ot_rcp_submac_busy(instance: Instance) bool;

pub fn rcp_raw_sleep(instance: Instance) callconv(.c) c.otError {
    if (!c.otLinkRawIsEnabled(instance)) return c.OT_ERROR_INVALID_STATE;
    adapter_from(instance).request_rcp_sleep(instance, true);
    return c.OT_ERROR_NONE;
}

pub fn rcp_adapter_can_transmit(instance: Instance) callconv(.c) bool {
    return switch (adapter_from(instance).phase) {
        .sleep, .receive => true,
        else => false,
    };
}

pub fn rcp_set_mac_key(
    instance: Instance,
    mode: u8,
    index: u8,
    previous: *const c.otMacKey,
    current: *const c.otMacKey,
    next: *const c.otMacKey,
) callconv(.c) c.otError {
    if (index > 128) return c.OT_ERROR_INVALID_ARGS;
    return c.otLinkRawSetMacKey(instance, mode, index, previous, current, next);
}

fn configure_rcp_probing(self: *Adapter, address: Radio.Peer, metrics: Radio.LinkMetrics) c.otError {
    const enabled = metrics.lqi or metrics.link_margin or metrics.rssi;
    const slot = blk: {
        var free: ?*?Radio.Peer = null;
        for (&rcp_state(self).probes) |*entry| {
            if (entry.*) |old| {
                if (std.mem.eql(u8, &old.extended, &address.extended)) break :blk entry;
            } else if (free == null) free = entry;
        }
        if (!enabled) return c.OT_ERROR_NOT_FOUND;
        break :blk free orelse return c.OT_ERROR_NO_BUFS;
    };
    self.radio.set_ack_probing(address, metrics) catch |err| return switch (err) {
        error.NoSpace => c.OT_ERROR_NO_BUFS,
        error.NotFound => c.OT_ERROR_NOT_FOUND,
        else => c.OT_ERROR_FAILED,
    };
    slot.* = if (enabled) address else null;
    return c.OT_ERROR_NONE;
}

extern fn microzig_ot_rcp_radio_fault(instance: Instance) void;

pub fn rcp_radio_available(instance: Instance) callconv(.c) bool {
    return !adapter_from(instance).latch_quarantine();
}
