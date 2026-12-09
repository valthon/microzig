//! OpenThread's foreground radio state machine over the portable radio interface.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const Radio = @import("microzig").drivers.base.IEEE802154_Radio;
const abi = @import("radio_frame.zig");
const owner = @import("owner.zig");

const Instance = *c.otInstance;
fn adapter_from(instance: Instance) *Adapter {
    return @ptrCast(@alignCast(owner.adapter_from(instance)));
}

const invalid_rssi = c.OT_RADIO_RSSI_INVALID;
const channel_mask: u32 = 0x07ff_f800;
const staging_us = 10_000;
const required = Radio.Capabilities{
    .ack_timeout = true,
    .csma_backoff = true,
    .sleep_to_tx = true,
    .rx_on_when_idle = true,
    .src_match = true,
    .enhanced_ack = true,
    .transmit_security = true,
    .transmit_timing = true,
    .receive_timing = true,
    .receive_after_transmit = true,
};
/// Optional in the radio interface, but a node calls them.
const required_calls = .{
    "receive_at",
    "set_rx_on_when_idle",
    "set_src_match_enabled",
    "add_src_match",
    "remove_src_match",
    "clear_src_match",
    "set_mac_keys",
    "raise_frame_counter",
    "set_csl",
    "set_csl_sample_time",
    "clock_accuracy",
    "set_ack_probing",
    "set_accept_unaddressed",
};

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
    filter_configured: bool = false,
    faults: u32 = 0,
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
        const mask: u16 = @bitCast(required);
        const caps = radio.capabilities();
        if (@as(u16, @bitCast(caps)) & mask != mask) return error.Unsupported;
        inline for (required_calls) |name| {
            if (@field(radio.vtable, name) == null) return error.Unsupported;
        }
        if (caps.energy_scan and radio.vtable.energy_scan == null or
            caps.alternate_short_address and radio.vtable.set_alternate_short_address == null) return error.Unsupported;
        self.* = .{ .radio = radio, .fatal = fatal, .tx_frame = .{ .psdu = &self.tx_psdu } };
        self.shadow.sources = .initBuffer(&self.shadow.source_buffer);
        radio.set_notify(.{ .context = self, .call = notify });
    }

    pub fn deinit(self: *Adapter) error{Busy}!void {
        if (self.phase != .disabled or self.draining) return error.Busy;
        self.radio.set_notify(null);
        self.discard();
    }

    fn notify(context: ?*anyopaque) void {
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

        while (self.radio.poll()) |event| self.handle_event(instance, event);
        if (self.recovering and self.phase != .disabled) {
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
        self.recovering = false;

        // A synthetic terminal can hold new keys or admit another operation.
        while (true) {
            self.install_held(instance);
            const event = self.pump() orelse break;
            self.handle_event(instance, event);
        }

        if (self.counter_reported) {
            self.counter_reported = false;
            // OpenThread knows a key by its index, and a new network key can have the old one's. Then a
            // late report under the old key moves OpenThread's counter past the radio's for the new key.
            self.radio.raise_frame_counter(owner.frame_counter(instance)) catch self.fail(.radio);
        }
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

    fn discard(self: *Adapter) void {
        const refused = switch (self.phase) {
            .tx_staged, .scan_staged => self.staged.refused,
            else => false,
        };
        // Dropping driver events does not service foreground work.
        self.wake.store(self.held != null or refused or self.recovering, .release);
        while (self.radio.poll()) |event| {
            if (event == .fault) {
                self.faults +|= event.fault.count;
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
            const result = switch (work.*) {
                .tx => |*request| self.submit_tx(if (request.*) |*tx| tx else null),
                .scan => |scan| self.radio.energy_scan(scan.channel, scan.duration_us),
            };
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
        switch (work.*) {
            .tx => |tx| {
                self.phase = .tx;
                self.staged.synthetic = true;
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

    fn submit_tx(self: *Adapter, request: ?*const Radio.TxRequest) Radio.Error!void {
        // Try the older idle request once. A later retry could undo receive_after.
        self.apply_idle() catch {
            self.unapplied = null;
        };
        try self.radio.transmit(request orelse return error.InvalidFrame);
    }

    fn apply_idle(self: *Adapter) Radio.Error!void {
        if (self.unapplied == .receive) {
            try self.radio.receive(self.rx_channel);
            self.unapplied = .idle_rx_on;
        }
        if (self.unapplied) |request| {
            try self.radio.set_rx_on_when_idle(request == .idle_rx_on);
            self.unapplied = null;
        }
    }

    fn handle_event(self: *Adapter, instance: Instance, event: Radio.Event) void {
        if (event == .fault) {
            self.filter_configured = false;
            self.faults +|= event.fault.count;
            self.recovering = self.phase != .disabled;
            return;
        }
        if (self.phase == .disabled) return;
        switch (event) {
            .fault => unreachable,
            .rx => |rx| {
                var frame = copy_rx(rx, &self.rx_psdu);
                if (rx.ack_security != null) self.counter_reported = true;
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
                self.finish_tx(instance, done);
            },
            .energy_scan_done, .energy_scan_failed => {
                if (self.phase != .scan) return broken_event("scan terminal");
                self.phase = switch (self.resume_phase) {
                    .sleep => .sleep,
                    .receive => .receive,
                };
                c.otPlatRadioEnergyScanDone(instance, if (event == .energy_scan_done) event.energy_scan_done else invalid_rssi);
            },
            .cca_done => broken_event("cca_done"),
        }
    }

    fn finish_tx(self: *Adapter, instance: Instance, done: Radio.TxDone) void {
        self.phase = .receive;
        self.rx_channel = self.tx_frame.channel;
        self.unapplied = if (done.status == .aborted or self.staged.synthetic) .receive else null;
        self.tx_frame.info.tx.timestamp = done.timestamp_us orelse 0;
        if (done.sent_header) |header| {
            @memcpy(self.tx_frame.psdu[0..header.len], header);
            self.tx_frame.info.tx.flags.is_header_updated = true;
            self.counter_reported = true;
        }

        var ack: abi.Frame = undefined;
        if (done.ack) |rx| ack = copy_rx(rx, &self.ack_psdu);
        abi.otPlatRadioTxDone(instance, &self.tx_frame, if (done.ack != null) &ack else null, switch (done.status) {
            .sent, .acked => c.OT_ERROR_NONE,
            .no_ack => c.OT_ERROR_NO_ACK,
            .channel_access_failure => c.OT_ERROR_CHANNEL_ACCESS_FAILURE,
            .aborted, .failed, .missed => c.OT_ERROR_ABORT,
        });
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
            .receive_after = true,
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

    fn change_source(self: *Adapter, address: Radio.Address, add: bool) c.otError {
        const shadow = &self.shadow;
        const index = for (shadow.sources.items, 0..) |entry, i| {
            if (std.meta.eql(entry, address)) break i;
        } else null;

        if (add) {
            if (index != null) return c.OT_ERROR_NONE;
            if (shadow.sources.items.len == shadow.sources.capacity) return c.OT_ERROR_NO_BUFS;
            if (self.applies_settings()) self.radio.add_src_match(address) catch |err| switch (err) {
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
        return self.phase != .disabled and !self.recovering and !self.radio.fault_pending().pending;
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
        c.OT_RADIO_CAPS_TRANSMIT_TIMING | c.OT_RADIO_CAPS_RECEIVE_TIMING | c.OT_RADIO_CAPS_TRANSMIT_FRAME_POWER;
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
    if (self.phase != .disabled) return c.OT_ERROR_NONE;
    self.discard();
    self.recovering = false;
    self.replay();
    self.radio.enable() catch self.fail(.radio);
    self.phase = .sleep;
    self.unapplied = .sleep;
    self.pump_entry();
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioDisable(instance: Instance) c.otError {
    const self = adapter_from(instance);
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

pub export fn otPlatRadioReceive(instance: Instance, channel: u8) c.otError {
    const self = adapter_from(instance);
    switch (self.phase) {
        .sleep, .receive => {},
        else => return c.OT_ERROR_INVALID_STATE,
    }
    self.phase = .receive;
    self.rx_channel = channel;
    self.unapplied = .receive;
    self.pump_entry();
    return c.OT_ERROR_NONE;
}

pub export fn otPlatRadioReceiveAt(instance: Instance, channel: u8, start: u32, duration_us: u32) c.otError {
    const self = adapter_from(instance);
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

pub export fn otPlatRadioGetCslUncertainty(instance: Instance) u8 {
    const self = adapter_from(instance);
    const accuracy = self.radio.clock_accuracy() catch self.fail(.radio);
    return accuracy.uncertainty_10us;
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

pub export fn otPlatRadioSetRxOnWhenIdle(_: Instance, _: bool) void {
    // This capability is withheld. Sleep and Receive control the idle policy.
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
