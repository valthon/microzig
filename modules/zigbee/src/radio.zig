const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const Frame = @import("abi.zig").Frame;
pub const Radio = @import("drivers").base.IEEE802154_Radio;
pub const FaultCounts = std.EnumArray(Radio.FaultReason, u32);

pub const FaultKinds = struct {
    counts: FaultCounts = .initFill(0),

    pub fn format(self: FaultKinds, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("fault_kinds=");
        var separator: []const u8 = "";
        for (std.enums.values(Radio.FaultReason)) |reason| {
            const count = self.counts.get(reason);
            if (count == 0) continue;
            try writer.print("{s}{s}:{d}", .{ separator, @tagName(reason), count });
            separator = ",";
        }
        if (separator.len == 0) try writer.writeAll("none");
    }
};

pub const FatalReason = enum { radio, store, entropy, assertion, abort, core };
pub const Fatal = *const fn (FatalReason, FaultKinds) noreturn;

pub const Adapter = struct {
    radio: Radio,
    fatal: Fatal,
    eui64: [8]u8,
    phase: Phase = .disabled,
    rx_channel: u8 = 11,
    unapplied: ?Idle = null,
    retry_at: ?u64 = null,
    draining: bool = false,
    recovering: bool = false,
    faults: u32 = 0,
    fault_counts: FaultCounts = .initFill(0),
    core_rx_when_idle: bool = false,
    owed: Owed = .none,
    stage: Stage = .{},
    scan_channel: u8 = 11,
    scan_remaining_us: u64 = 0,
    scan_peak: i8 = std.math.minInt(i8),
    tx_started: bool = false,
    tx_frame: Frame = undefined,
    tx_bytes: [Radio.max_psdu_len]u8 = undefined,
    rx_bytes: [Radio.max_psdu_len]u8 = undefined,
    ack_bytes: [Radio.max_psdu_len]u8 = undefined,
    rx_frame: Frame = undefined,
    ack_frame: Frame = undefined,
    shadow: Shadow = .{},

    pub const Phase = enum { disabled, sleep, receive, tx_staged, tx, scan_staged, scan };
    const Idle = enum { receive, idle_on, idle_off };
    const Owed = enum { none, tx, scan, staged_tx, staged_scan };
    const Stage = struct {
        deadline: u64 = 0,
        refused: bool = false,
    };
    const Shadow = struct {
        pan: ?u16 = null,
        short: ?u16 = null,
        extended: ?[8]u8 = null,
        power: ?i8 = null,
        src_enabled: bool = false,
        incomplete: bool = false,
        entries: [128]?Radio.Address = @splat(null),
    };
    const stage_us = 10_000;
    const retry_us = 1_000;
    // ESP-IDF v6.1.1 esp_ieee802154_pib.c:69 defaults to the chip maximum,
    // 20 dBm on C6 and H2.
    const idf_default_tx_power_dbm: i8 = 20;

    pub fn init(self: *Adapter, radio: Radio, fatal: Fatal, eui64: [8]u8) error{Unsupported}!void {
        const caps = radio.capabilities();
        if (!caps.ack_timeout or !caps.rx_on_when_idle or !caps.src_match or !caps.energy_scan)
            return error.Unsupported;
        self.* = .{ .radio = radio, .fatal = fatal, .eui64 = eui64 };
        self.tx_frame = std.mem.zeroes(Frame);
        self.tx_frame.psdu = &self.tx_bytes;
    }

    pub fn fail(self: *Adapter, reason: FatalReason) noreturn {
        self.fatal(reason, self.prepare_fatal());
    }

    pub fn panic(self: *Adapter, comptime message: []const u8, args: anytype) noreturn {
        std.debug.panic(message ++ " {f}", args ++ .{self.prepare_fatal()});
    }

    /// Stop delivering events to the SDK and report faults before terminating.
    pub fn prepare_fatal(self: *Adapter) FaultKinds {
        self.drain_faults();
        self.disable_and_drain() catch |err|
            std.log.err("disabling Zigbee radio after fatal error: {s}", .{@errorName(err)});
        return .{ .counts = self.fault_counts };
    }

    pub fn enable(self: *Adapter) void {
        if (self.phase != .disabled) return;
        self.phase = .sleep;
        self.unapplied = .idle_off;
        if (self.radio.fault_pending().pending) {
            self.recovering = true;
            return;
        }
        self.replay() catch self.fail(.radio);
        self.radio.enable() catch {
            if (self.radio.fault_pending().pending) {
                self.recovering = true;
                return;
            }
            self.fail(.radio);
        };
        self.try_pump();
    }

    pub fn disable(self: *Adapter) void {
        if (self.phase == .disabled) {
            self.drain_faults();
            return;
        }
        self.phase = .disabled;
        self.owed = .none;
        self.unapplied = null;
        self.retry_at = null;
        self.recovering = false;
        self.disable_and_drain() catch self.fail(.radio);
    }

    fn disable_and_drain(self: *Adapter) Radio.Error!void {
        defer self.drain_faults();
        try self.radio.disable();
    }

    fn drain_faults(self: *Adapter) void {
        while (self.radio.poll()) |event| {
            if (event == .fault) self.record_fault(event.fault);
        }
    }

    fn record_fault(self: *Adapter, fault: Radio.Fault) void {
        self.faults +|= fault.count;
        const count = self.fault_counts.getPtr(fault.reason);
        const previous = count.*;
        count.* +|= fault.count;
        if (count.* != previous)
            std.log.warn("Zigbee radio fault kind={s} count={d}", .{ @tagName(fault.reason), count.* });
    }

    pub fn sleep(self: *Adapter) void {
        switch (self.phase) {
            .disabled, .sleep => return,
            .receive => {},
            .tx_staged => self.owed = .staged_tx,
            .scan_staged => self.owed = .staged_scan,
            .tx, .scan => {
                self.owed = if (self.phase == .tx) .tx else .scan;
                self.phase = .sleep;
                self.unapplied = .idle_off;
                // The core follows with disable, which handles a teardown error.
                self.radio.sleep() catch |err| std.log.debug("Zigbee radio sleep during cancellation: {s}", .{@errorName(err)});
                return;
            },
        }
        self.phase = .sleep;
        self.unapplied = .idle_off;
        self.try_pump();
    }

    pub fn receive(self: *Adapter, channel: u8) c.ezb_err_t {
        switch (self.phase) {
            .sleep, .receive => {},
            else => return c.EZB_ERR_INV_STATE,
        }
        self.request_rx(channel);
        self.try_pump();
        return c.EZB_ERR_NONE;
    }

    fn request_rx(self: *Adapter, channel: u8) void {
        self.phase = .receive;
        self.rx_channel = channel;
        self.unapplied = .receive;
    }

    pub fn transmit(self: *Adapter, frame: *Frame) c.ezb_err_t {
        switch (self.phase) {
            .sleep, .receive => {},
            else => return c.EZB_ERR_INV_STATE,
        }
        self.phase = .tx_staged;
        self.stage = .{ .deadline = self.radio.now_us() +| stage_us, .refused = frame != &self.tx_frame };
        self.tx_started = false;
        self.try_pump();
        return c.EZB_ERR_NONE;
    }

    pub fn energy_detect(self: *Adapter, channel: u8, ms: u32) c.ezb_err_t {
        switch (self.phase) {
            .disabled => return c.EZB_ERR_INV_STATE,
            .sleep, .receive => {},
            else => return c.EZB_ERR_BUSY,
        }
        self.scan_channel = channel;
        self.scan_remaining_us = @as(u64, ms) * 1000;
        self.scan_peak = std.math.minInt(i8);
        self.stage_scan_part();
        self.try_pump();
        return c.EZB_ERR_NONE;
    }

    fn stage_scan_part(self: *Adapter) void {
        self.stage = .{ .deadline = self.radio.now_us() +| stage_us };
        self.phase = .scan_staged;
    }

    pub fn next_deadline(self: *const Adapter) ?u64 {
        if (self.recovering or self.owed == .staged_tx or self.owed == .staged_scan)
            return self.radio.now_us();
        return switch (self.phase) {
            .tx_staged, .scan_staged => if (self.stage.refused) self.radio.now_us() else @min(self.retry_at orelse self.radio.now_us(), self.stage.deadline),
            .sleep, .receive => if (self.unapplied != null) self.retry_at orelse self.radio.now_us() else null,
            .disabled, .tx, .scan => null,
        };
    }

    pub fn process(self: *Adapter) void {
        self.draining = true;
        while (self.radio.poll()) |event| self.dispatch_event(event);
        if (self.recovering) {
            self.recovering = false;
            if (self.phase != .disabled) {
                self.replay() catch self.fail(.radio);
                self.radio.enable() catch self.fail(.radio);
                self.unapplied = switch (self.phase) {
                    .sleep => .idle_off,
                    .receive => .receive,
                    else => null,
                };
            }
        }
        // Only mac_pal_disable sleeps during an operation, and it immediately calls disable to clear owed.
        switch (self.owed) {
            .staged_tx => self.tx_done(.{ .status = .channel_access_failure, .timestamp_us = null }, false),
            .staged_scan => self.scan_done(c.EZB_RADIO_RSSI_INVALID, false),
            else => {},
        }
        self.pump();
        if ((self.phase == .tx_staged or self.phase == .scan_staged) and
            (self.stage.refused or self.radio.now_us() >= self.stage.deadline))
        {
            if (self.phase == .tx_staged) {
                self.tx_done(.{ .status = .channel_access_failure, .timestamp_us = null }, true);
            } else {
                self.scan_done(c.EZB_RADIO_RSSI_INVALID, true);
            }
            self.pump();
        }
        self.draining = false;
    }

    fn try_pump(self: *Adapter) void {
        if (!self.draining) self.pump();
    }

    fn pump(self: *Adapter) void {
        if (self.retry_at) |retry_at| {
            if (self.radio.now_us() < retry_at) return;
        }
        if (self.recovering or self.radio.fault_pending().pending) return;
        self.retry_at = null;
        switch (self.phase) {
            .receive, .sleep => self.apply_idle() catch |err| {
                if (err == error.Busy) {
                    self.schedule_retry();
                } else if (!self.radio.fault_pending().pending) {
                    self.fail(.radio);
                }
            },
            .tx_staged, .scan_staged => {
                if (self.stage.refused or self.radio.now_us() >= self.stage.deadline) return;
                if (self.phase == .tx_staged) {
                    const frame = &self.tx_frame;
                    if (frame.length < c.EZB_RADIO_FRAME_MIN_SIZE or frame.length > Radio.max_psdu_len) {
                        self.stage.refused = true;
                        return;
                    }
                    self.radio.transmit(&.{
                        .bytes = self.tx_bytes[0 .. frame.length - Radio.fcs_len],
                        .channel = frame.channel,
                        .csma_ca = true,
                        .max_csma_backoffs = 0,
                        .max_frame_retries = 0,
                    }) catch |err| {
                        self.stage.refused = err != error.Busy;
                        if (!self.stage.refused) self.schedule_retry();
                        return;
                    };
                    self.phase = .tx;
                } else {
                    const part_us: u32 = @intCast(@min(self.scan_remaining_us, Radio.max_portable_scan_us));
                    self.radio.energy_scan(self.scan_channel, part_us) catch |err| {
                        self.stage.refused = err != error.Busy;
                        if (!self.stage.refused) self.schedule_retry();
                        return;
                    };
                    self.scan_remaining_us -= part_us;
                    self.phase = .scan;
                }
                self.unapplied = null;
            },
            .disabled, .tx, .scan => {},
        }
    }

    fn schedule_retry(self: *Adapter) void {
        // A filtered frame can release the radio without publishing an event.
        self.retry_at = self.radio.now_us() +| retry_us;
    }

    fn apply_idle(self: *Adapter) Radio.Error!void {
        if (self.unapplied == .receive) {
            try self.radio.receive(self.rx_channel);
            self.unapplied = .idle_on;
        }
        if (self.unapplied) |request| {
            try self.radio.set_rx_on_when_idle(request == .idle_on);
            self.unapplied = null;
        }
    }

    fn dispatch_event(self: *Adapter, ev: Radio.Event) void {
        if (ev == .fault) {
            self.record_fault(ev.fault);
            self.recovering = self.phase != .disabled;
            return;
        }
        if (self.phase == .disabled) return;
        switch (ev) {
            .fault => unreachable,
            .rx => |frame| {
                if (!frame.fcs_ok) return;
                self.rx_frame = copy_frame(frame, &self.rx_bytes);
                c.ezb_plat_radio_receive_done(@ptrCast(&self.rx_frame), c.EZB_ERR_NONE);
            },
            .rx_error => |err| if (err == .overrun) {
                c.ezb_plat_radio_receive_done(null, c.EZB_ERR_NO_MEM);
            },
            .tx_started => |started| {
                if (self.phase != .tx and self.owed != .tx) return self.unexpected_event();
                self.notify_tx_started(started.timestamp_us orelse 0);
            },
            .tx_done => |result| {
                if (self.phase != .tx and self.owed != .tx) return self.unexpected_event();
                self.tx_done(result, self.phase == .tx);
            },
            .energy_scan_done => |peak| {
                if (self.phase != .scan and self.owed != .scan) return self.unexpected_event();
                self.scan_peak = @max(self.scan_peak, peak);
                if (self.scan_remaining_us == 0) {
                    self.scan_done(self.scan_peak, self.phase == .scan);
                } else if (self.phase == .scan) {
                    self.stage_scan_part();
                } else {
                    self.scan_done(c.EZB_RADIO_RSSI_INVALID, false);
                }
            },
            .energy_scan_failed => {
                if (self.phase != .scan and self.owed != .scan) return self.unexpected_event();
                self.scan_done(c.EZB_RADIO_RSSI_INVALID, self.phase == .scan);
            },
            else => self.unexpected_event(),
        }
    }

    fn unexpected_event(self: *Adapter) void {
        if (builtin.mode == .debug or builtin.mode == .safe)
            self.panic("radio event has no matching Zigbee operation", .{});
    }

    fn notify_tx_started(self: *Adapter, timestamp: u64) void {
        if (self.tx_started) return;
        self.tx_started = true;
        self.tx_frame.info.tx.timestamp = timestamp;
        c.ezb_plat_radio_transmit_started(@ptrCast(&self.tx_frame));
    }

    fn tx_done(self: *Adapter, result: Radio.TxDone, resume_rx: bool) void {
        if (resume_rx) self.request_rx(self.rx_channel) else self.owed = .none;
        var ack: ?*c.ezb_radio_frame_t = null;
        if (result.status == .acked) {
            if (result.ack) |rx| {
                self.ack_frame = copy_frame(rx, &self.ack_bytes);
                ack = @ptrCast(&self.ack_frame);
            }
        }
        self.notify_tx_started(result.timestamp_us orelse 0);
        self.tx_frame.info.tx.timestamp = result.timestamp_us orelse 0;
        c.ezb_plat_radio_transmit_done(@ptrCast(&self.tx_frame), ack, switch (result.status) {
            .sent, .acked => c.EZB_ERR_NONE,
            .no_ack => c.EZB_ERR_MAC_NO_ACK,
            .channel_access_failure, .aborted, .failed, .missed => c.EZB_ERR_MAC_CHANNEL_ACCESS_FAILURE,
        });
    }

    fn scan_done(self: *Adapter, peak: i8, resume_rx: bool) void {
        if (resume_rx) self.request_rx(self.scan_channel) else self.owed = .none;
        c.ezb_plat_radio_energy_detect_done(peak);
    }

    fn sdk_lqi(rssi: i8) u8 {
        // Match the ESP Zigbee SDK's rssi_to_lqi. Raw ESP LQI can stay near
        // 10 even on a strong link, below the scale used for parent selection.
        const offset: u16 = @intCast(std.math.clamp(@as(i16, rssi) + 80, 0, 50));
        return @intCast(offset * 255 / 50);
    }

    fn copy_frame(rx: Radio.RxFrame, bytes: *[Radio.max_psdu_len]u8) Frame {
        @memcpy(bytes[0..rx.bytes.len], rx.bytes);
        bytes[rx.bytes.len..][0..Radio.fcs_len].* = rx.fcs;
        return .{
            .psdu = bytes,
            .length = @intCast(rx.bytes.len + Radio.fcs_len),
            .channel = rx.channel,
            .info = .{ .rx = .{
                .timestamp = rx.timestamp_us orelse 0,
                .rssi = rx.rssi,
                .lqi = sdk_lqi(rx.rssi),
                .flags = @intFromBool(rx.acked_with_frame_pending),
            } },
        };
    }

    fn apply_settings(self: *Adapter) bool {
        return self.phase != .disabled and !self.recovering and !self.radio.fault_pending().pending;
    }

    pub fn set_pan(self: *Adapter, pan: u16) void {
        self.shadow.pan = pan;
        if (self.apply_settings()) self.radio.set_pan_id(pan);
    }

    pub fn set_short(self: *Adapter, address: u16) void {
        self.shadow.short = address;
        if (self.apply_settings()) self.radio.set_short_address(address);
    }

    pub fn set_extended(self: *Adapter, address: [8]u8) void {
        self.shadow.extended = address;
        if (self.apply_settings()) self.radio.set_extended_address(address);
    }

    pub fn set_power(self: *Adapter, power: i8) void {
        self.shadow.power = power;
        if (self.apply_settings()) self.radio.set_tx_power(power) catch {
            if (!self.radio.fault_pending().pending) self.fail(.radio);
        };
    }

    pub fn set_src(self: *Adapter, enabled: bool) void {
        self.shadow.src_enabled = enabled;
        if (self.shadow.incomplete) {
            self.refresh_sources();
        } else if (self.apply_settings()) {
            self.radio.set_src_match_enabled(enabled) catch self.fail(.radio);
        }
    }

    pub fn add_src(self: *Adapter, address: Radio.Address) c.ezb_err_t {
        if (self.shadow.incomplete) self.refresh_sources();
        if (self.find_src(address) != null) return c.EZB_ERR_NONE;
        const index = for (self.shadow.entries, 0..) |slot, i| {
            if (slot == null) break i;
        } else {
            self.set_src(false);
            return c.EZB_ERR_NO_MEM;
        };
        if (self.apply_settings()) self.radio.add_src_match(address) catch |err| switch (err) {
            error.NoSpace => return c.EZB_ERR_NO_MEM,
            else => if (!self.radio.fault_pending().pending) self.fail(.radio),
        };
        self.shadow.entries[index] = address;
        return c.EZB_ERR_NONE;
    }

    pub fn remove_src(self: *Adapter, address: Radio.Address) c.ezb_err_t {
        const index = self.find_src(address) orelse return c.EZB_ERR_NOT_FOUND;
        if (!self.shadow.incomplete and self.apply_settings()) self.radio.remove_src_match(address) catch |err| switch (err) {
            error.NotFound => return c.EZB_ERR_NOT_FOUND,
            else => if (!self.radio.fault_pending().pending) self.fail(.radio),
        };
        self.shadow.entries[index] = null;
        if (self.shadow.incomplete) self.refresh_sources();
        return c.EZB_ERR_NONE;
    }

    pub fn clear_src(self: *Adapter, kind: Radio.AddressKind) void {
        for (&self.shadow.entries) |*slot| {
            if (slot.*) |entry| if (entry == kind) {
                slot.* = null;
            };
        }
        if (self.shadow.incomplete) {
            self.refresh_sources();
        } else if (self.apply_settings()) {
            self.radio.clear_src_match(kind) catch self.fail(.radio);
        }
    }

    fn find_src(self: *const Adapter, address: Radio.Address) ?usize {
        for (self.shadow.entries, 0..) |slot, i| {
            const entry = slot orelse continue;
            if (std.meta.eql(entry, address)) return i;
        }
        return null;
    }

    fn replay(self: *Adapter) Radio.Error!void {
        if (self.shadow.pan) |pan| self.radio.set_pan_id(pan);
        if (self.shadow.short) |address| self.radio.set_short_address(address);
        if (self.shadow.extended) |address| self.radio.set_extended_address(address);
        if (self.shadow.power) |power| {
            try self.radio.set_tx_power(power);
        } else {
            // A backend can reject an out-of-range request and keep its configured power.
            self.radio.set_tx_power(idf_default_tx_power_dbm) catch |err| switch (err) {
                error.InvalidArgument => {},
                else => return err,
            };
        }
        try self.sync_sources();
    }

    fn refresh_sources(self: *Adapter) void {
        if (self.apply_settings()) self.sync_sources() catch {
            if (!self.radio.fault_pending().pending) self.fail(.radio);
        };
    }

    fn sync_sources(self: *Adapter) Radio.Error!void {
        // Keep advertising pending data while any shadow entry is absent.
        self.shadow.incomplete = true;
        try self.radio.set_src_match_enabled(false);
        try self.radio.clear_src_match(.short);
        try self.radio.clear_src_match(.extended);
        var complete = true;
        for (self.shadow.entries) |slot| {
            const entry = slot orelse continue;
            self.radio.add_src_match(entry) catch |err| switch (err) {
                error.NoSpace => complete = false,
                else => return err,
            };
        }
        try self.radio.set_src_match_enabled(self.shadow.src_enabled and complete);
        self.shadow.incomplete = !complete;
    }
};
