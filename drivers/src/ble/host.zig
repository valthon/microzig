//! Minimal single-link BLE host. Bluetooth Core Vol 4 Part E (HCI),
//! Vol 3 Parts A/F/G/H (L2CAP/ATT/GATT/SMP). No allocation.
const std = @import("std");
const SMP_Crypto = @import("../base/SMP_Crypto.zig");
const HCI_Transport = @import("../base/HCI_Transport.zig");
pub const wire = @import("protocol.zig");
pub const gatt = @import("gatt.zig");
pub const smp = @import("smp.zig");
pub const Error = wire.Error;
pub const Advertisement = wire.Advertisement;
const read16 = wire.read16;
const write16 = wire.write16;
const procedure_timeout_ms = 2000;
// Core Vol 3 Part F §3.3.3; IDF v5.5.1 NimBLE ble_gattc.c uses 30 s too.
const att_timeout_ms = 30_000;
// Receive wait while an SMP IO hook answer is outstanding: the hook is asked
// again after each wait.
const io_poll_ms = 20;
const Response = struct {
    len: u8,
    bytes: [255]u8,
    fn data(self: *const Response) []const u8 {
        return self.bytes[0..self.len];
    }
};
pub const Identity = union(enum) {
    public,
    /// Static random address in HCI byte order.
    random_static: [6]u8,

    fn address_type(self: Identity) u8 {
        return @intFromBool(self == .random_static);
    }
};

pub const ConnectionParameters = struct {
    interval_min: u16,
    interval_max: u16,
    latency: u16,
    supervision_timeout: u16,

    pub const default: ConnectionParameters = .{
        .interval_min = 24,
        .interval_max = 40,
        .latency = 0,
        .supervision_timeout = 256,
    };

    fn validate(self: ConnectionParameters) Error!void {
        // Core v6.2 Vol 4 Part E §7.8.12 and Vol 6 Part B §4.5.2.
        if (self.interval_min < 6 or self.interval_min > self.interval_max or self.interval_max > 3200 or
            self.latency > 499 or self.supervision_timeout < 10 or self.supervision_timeout > 3200 or
            @as(u32, self.supervision_timeout) * 4 <= (@as(u32, self.latency) + 1) * self.interval_max)
            return error.InvalidParameters;
    }
};

const Pass = enum { outer, procedure, command };
const ReceiveResult = union(enum) {
    packet,
    skipped,
    idle: u64,

    fn expired(self: ReceiveResult, deadline: u64) bool {
        return self == .idle and self.idle >= deadline;
    }
};

const SecurityCommand = struct {
    epoch: u32,
    request: union(enum) { enable_encryption, ltk_reply: bool },
};
const SecurityOutcome = struct {
    epoch: u32,
    err: Error,
    state: enum { undrained, unresolved, final },
    enable_encryption: bool = false,
};
const CommandEffect = enum { none, create, cancel, scan_on, scan_off };
const CommandOwner = union(enum) {
    foreground,
    security: struct { epoch: u32, encryption_event: bool = false },
    host,
};
const Submission = struct {
    opcode: u16,
    owner: CommandOwner,
    deadline: u64,
    effect: CommandEffect,
};
const CommandSlot = union(enum) {
    free,
    submitted: Submission,
    replied: Response,
};

const Initiation = struct {
    peer: Advertisement,
    host_owned: bool = false,
    phase: union(enum) {
        submitted,
        sent,
        cancelling: bool, // Whether Cancel was submitted.
        orphaned,
        connected: struct { handle: u16, epoch: u32 },
        failed: Error,
    } = .submitted,
};
const Scan = enum { off, on, off_owed, off_submitted };
const CommandContext = union(enum) {
    normal,
    create: Advertisement,
    cancel,
    scan_on,
    scan_off,
    manual_scan,
    disconnect: u32,
    advertising: *u32,

    fn effect(self: CommandContext) CommandEffect {
        return switch (self) {
            .create => .create,
            .cancel => .cancel,
            .scan_on => .scan_on,
            .scan_off => .scan_off,
            .normal, .manual_scan, .disconnect, .advertising => .none,
        };
    }
};

/// The link security a frame needs when it is handed to the controller.
/// `refusal` replaces a withheld ATT response; other protected frames are
/// dropped.
const Guard = struct { permission: gatt.Permission = .open, refusal: ?[5]u8 = null };
const Tx = struct {
    len: u8,
    bytes: [69]u8,
    guard: Guard = .{},
    ticket: u32 = 0,
    smp_opcode: ?u8 = null,
};
const TxCurrent = struct { frame: Tx, offset: usize };
const Accepted = struct { end: usize, smp_time: ?u64 };
const FragmentResult = union(enum) { accepted: Accepted, blocked, expired };
const AttHandleRange = struct {
    first: u16,
    last: u16,
    // End of the last accepted discovery entry, independent of request bounds.
    previous_end: u16,

    fn contains(self: AttHandleRange, handle: u16) bool {
        return handle >= self.first and handle <= self.last;
    }
};
const AttExchangeOptions = struct {
    subscribing_to: ?u16 = null,
    previous_end: u16 = 0,
};
pub const Peer = struct {
    service_start: u16,
    service_end: u16,
    read_write: u16 = 0,
    notify: u16 = 0,
    cccd: u16 = 0,
};

const observe_packets = wire.observe_event_time;
pub const ConnectionObservation = struct {
    public_peer: ?[6]u8,
    interval: u16,
    latency: u16,
    supervision_timeout: u16,
    received_us: ?u64,
};

/// Caller-owned observation storage for one host task.
pub const Observations = struct {
    received_us: ?u64 = null,
    on_value_write: ?*const fn ([]const u8, ?u64) void = null,
    on_notification: ?*const fn ([]const u8) void = null,
    on_connection: ?*const fn (ConnectionObservation) void = null,
    subscription_received_us: ?u64 = null,
    public_peer: ?[6]u8 = null,
};

const ObservedTransport = struct {
    link: HCI_Transport,
    storage: ?*Observations = null,
};

/// All methods and callbacks run on one host task. Callbacks must not call back
/// into the host. Controller callbacks only copy packets into the transport.
pub const Host = struct {
    transport: if (observe_packets) ObservedTransport else HCI_Transport,
    identity: Identity = .public,
    on_advertisement: ?*const fn (?*anyopaque, *const Advertisement) void = null,
    advertisement_context: ?*anyopaque = null,
    connection: ?u16 = null,
    connection_epoch: u32 = 0,
    central: bool = false,
    connection_status: ?u8 = null,
    peripheral_connections: u32 = 0,
    initiation: ?Initiation = null,
    named_scan: Scan = .off,
    untracked: [2]u16 = undefined,
    untracked_count: usize = 0,
    disconnect_reason: ?u8 = null,
    supervision_timeout_ms: u32 = 2560,
    last_hci_status: u8 = 0,
    last_att_error: u8 = 0,
    last_encryption_status: ?u8 = null,
    last_encryption_enabled: ?u8 = null,
    /// Optional ATT diagnostics on the host task. TX means handed to the
    /// controller, not acknowledged by the peer; a withheld protected frame is
    /// not reported (its Error Response is). The borrowed PDU expires on return.
    on_att_packet: ?*const fn (*const Host, bool, []const u8) void = null,
    // Header only: never retain SMP key material for diagnostics.
    last_packet: ?struct { kind: wire.PacketKind, len: u16, header: [8]u8 } = null,
    server: ?gatt.Server = null,
    notifications: u32 = 0,
    notification: [20]u8 = @splat(0),
    notification_len: u8 = 0,
    peer_notify: u16 = 0,
    command_credits: u8 = 1,
    acl_capacity: u16 = 0,
    acl_credits: u16 = 0,
    commanding: bool = false,
    command_slot: CommandSlot = .free,
    // Each opcode admitted by the host has one bit, retained until its late reply.
    lost: std.StaticBitSet(command_opcodes.len) = .empty,
    controller_reset: bool = false,
    accepting_late_reset: bool = false,
    pass_transport_failed: bool = false,
    reset_serial: u32 = 0,
    att_pending: ?u8 = null,
    att_handles: AttHandleRange = undefined,
    att_reply: ?Response = null,
    // An expired request makes this fixed ATT bearer unusable until reconnect.
    att_timed_out: bool = false,
    rx: [260]u8 = undefined,
    rx_len: usize = 0,
    rx_expected: usize = 0,
    target_name: ?[]const u8 = null,
    found: ?Advertisement = null,
    last_notify_ms: u64 = 0,
    acl_packet_size: u16 = 27,
    security_config: ?smp.Config = null,
    security: ?smp.Session = null,
    local_address: smp.crypto.Address = @splat(0),
    security_command: ?SecurityCommand = null,
    security_outcome: ?SecurityOutcome = null,
    polling: bool = false,
    tx: [8]Tx = undefined,
    tx_count: u4 = 0,
    tx_current: ?TxCurrent = null,
    next_ticket: u32 = 0,
    accepted_ticket: u32 = 0,
    negative_ltk_replies: u32 = 0,
    /// Frames withheld because the link lost the security they needed while
    /// they waited for ACL credits: dropped, or for an ATT response, replaced
    /// by an Error Response.
    withheld_protected: u32 = 0,

    inline fn hci(self: *const Host) HCI_Transport {
        return if (observe_packets) self.transport.link else self.transport;
    }

    fn observations(self: *const Host) ?*Observations {
        return self.transport.storage;
    }

    pub fn init(transport: HCI_Transport) Host {
        return .{ .transport = if (observe_packets) .{ .link = transport } else transport };
    }

    /// Keep storage at a stable address while the host uses it. Reusing it
    /// does not rebind any transport handles from the previous session.
    pub fn init_observing(transport: HCI_Transport, storage: *Observations) Host {
        if (!observe_packets) @compileError("BLE observations require a root opt-in");
        storage.received_us = null;
        storage.subscription_received_us = null;
        storage.public_peer = null;
        return .{ .transport = .{ .link = transport, .storage = storage } };
    }

    fn now(self: *const Host) u64 {
        return self.hci().now_ms();
    }
    fn smp_clock(self: *const Host) smp.Clock {
        const transport = self.hci();
        return .{ .ptr = transport.ptr, .now_ms_fn = transport.vtable.now_ms_fn };
    }
    fn wait(self: *Host, deadline: u64) Error!void {
        const result = try self.pass(.procedure, 0, deadline);
        if (result.expired(deadline)) return error.Timeout;
    }

    /// Reset and configure event delivery, then obtain controller ACL credits.
    pub fn initialize(self: *Host) Error!void {
        _ = try self.command(0x0c03, &.{});
        if (self.identity == .random_static) {
            _ = try self.command(0x2005, &self.identity.random_static);
            self.local_address = [1]u8{1} ++ smp.crypto.reverse(6, self.identity.random_static);
        }
        // Vol 4 Part E: Encryption Change (bit 7), Key Refresh (bit 47),
        // and LE LTK Request (LE bit 4), as well as existing host events.
        _ = try self.command(0x0c01, &.{ 0x90, 0xe0, 0x04, 0, 0, 0x80, 0, 0x20 });
        _ = try self.command(0x2001, &.{ 0x17, 0, 0, 0, 0, 0, 0, 0 });
        const response = try self.command(0x2002, &.{});
        if (response.len != 4) return error.InvalidPacket;
        var size = read16(response.bytes[1..3]);
        var count: u16 = response.bytes[3];
        if (count == 0) {
            const shared = try self.command(0x1005, &.{});
            if (shared.len != 8) return error.InvalidPacket;
            size = read16(shared.bytes[1..3]);
            count = read16(shared.bytes[4..6]);
        }
        if (size < 27 or count == 0) return error.Unsupported;
        self.acl_packet_size = @min(size, 255);
        self.acl_capacity = count;
        self.acl_credits = count;
        if (self.identity == .public) {
            const address = try self.command(0x1009, &.{});
            if (address.len != 7) return error.InvalidPacket;
            self.local_address = [1]u8{0} ++ smp.crypto.reverse(6, address.bytes[1..7].*);
        }
    }

    /// Configure before connecting. Store, crypto and IO contexts outlive Host.
    /// During pairing, poll at intervals of at most 13 ms. With sliced P-256
    /// on both peers, this leaves about 13.2 s of the SMP timer for user input.
    pub fn configure_security(self: *Host, config: smp.Config) Error!void {
        if (self.polling or self.commanding or self.connection != null) return error.Busy;
        self.security_config = config;
    }
    /// Central starts encryption from a bond when available, otherwise pairs.
    /// A peripheral sends Security Request and processes the central's exchange.
    pub fn start_security(self: *Host) Error!void {
        if (self.polling or self.commanding) return error.Busy;
        self.polling = true;
        defer self.polling = false;
        if (self.security_outcome) |outcome| {
            if (outcome.state != .final) return error.Busy;
            return self.report_security(false);
        }
        const s = if (self.security) |*session| session else return error.Unsupported;
        if (s.timed_out()) return error.Timeout;
        if (self.security_pending()) return error.Busy;
        if (s.state == .complete and s.encrypted) return;
        if (s.state != .idle) return error.Busy;
        if (s.central and s.bonded) {
            s.state = .complete;
            self.security_command = .{ .epoch = self.connection_epoch, .request = .enable_encryption };
        } else try s.start(self.now());
        self.tick_security(self.now());
        try self.service_security();
        try self.flush();
        try self.report_security(false);
    }

    fn security_pending(self: *const Host) bool {
        if (self.security_outcome != null or self.security_command != null) return true;
        if (self.command_slot == .submitted and self.command_slot.submitted.owner == .security and
            self.command_slot.submitted.owner.security.epoch == self.connection_epoch) return true;
        const s = if (self.security) |*session| session else return false;
        return s.active() or (s.state == .complete and !s.encrypted);
    }

    pub fn secure(self: *Host) Error!void {
        if (self.polling or self.commanding) return error.Busy;
        const deadline = self.now() + 30_000;
        const epoch = self.connection_epoch;
        self.start_security() catch |err| {
            if (err != error.Busy or !self.security_pending()) return err;
        };
        self.polling = true;
        defer self.polling = false;
        var received: ReceiveResult = .packet;
        while (true) {
            if (self.connection_epoch != epoch or self.connection == null) return error.Disconnected;
            // The SMP procedure and its submitted HCI command have separate
            // terminals. A pending report can outlive the Session's timer.
            if (self.security_outcome) |outcome| {
                if (outcome.state == .unresolved and received.expired(deadline)) return error.SecurityTimeout;
                received = try self.pass(.outer, 0, deadline);
                continue;
            }
            const s = if (self.security) |*session| session else return error.Unsupported;
            if (s.state == .complete and s.encrypted and !s.save_bond) return;
            if (s.timed_out()) return error.Timeout;
            if (s.state == .failed) return error.SecurityFailed;
            if (!s.active() and received.expired(deadline)) return error.Timeout;
            received = try self.pass(.outer, 0, if (s.active()) s.deadline else deadline);
        }
    }
    /// Remove persisted key material. Disconnect before pairing again.
    pub fn remove_bond(self: *Host, peer: smp.crypto.Address) Error!void {
        if (self.polling or self.commanding) return error.Busy;
        const config = self.security_config orelse return error.Unsupported;
        const store = config.store orelse return error.Unsupported;
        // A store error leaves the cached key unconfirmed. A command that
        // already carried it can still complete on this link.
        errdefer if (self.security) |*security| {
            security.bonded = false;
        };
        try store.remove(peer, config.crypto);
        if (self.security) |*security| {
            var remaining = (try store.load(security.peer, config.crypto)) orelse {
                security.bonded = false;
                return;
            };
            defer std.crypto.secureZero(u8, std.mem.asBytes(&remaining));
            security.bonded = security.bonded and smp.crypto.equal(remaining.ltk, security.derived.ltk);
        }
    }
    fn queue_encryption(self: *Host) void {
        if (self.security) |*s| {
            if (s.start_encryption) {
                s.start_encryption = false;
                self.security_command = .{ .epoch = self.connection_epoch, .request = .enable_encryption };
            }
        }
    }

    fn owe_security(self: *Host, outcome: SecurityOutcome) void {
        if (outcome.epoch != self.connection_epoch) return;
        if (self.security_outcome) |*owed| {
            if (owed.state == .undrained) owed.state = .final;
        } else self.security_outcome = outcome;
    }

    fn report_security(self: *Host, can_drain: bool) Error!void {
        if (self.security_outcome) |outcome| {
            if (outcome.state == .unresolved) return;
            if (outcome.state == .undrained) {
                if (!can_drain) return;
                try self.drain();
            }
        }
        const outcome = self.security_outcome orelse return;
        self.security_outcome = null;
        if (outcome.epoch != self.connection_epoch) return;
        if (outcome.enable_encryption) try self.encryption_changed(false);
        return outcome.err;
    }

    fn save_bond(self: *Host) Error!void {
        const s = if (self.security) |*session| session else return;
        if (!s.save_bond) return;
        s.save_bond = false;
        s.bonded = false;
        const store = s.config.store orelse return error.StorageFailed;
        var bond = s.bond();
        defer std.crypto.secureZero(u8, std.mem.asBytes(&bond));
        try store.save(bond, s.config.crypto);
        s.bonded = true;
    }

    fn service_security(self: *Host) Error!void {
        if (self.command_slot != .free or self.command_credits == 0) return;
        if (self.security_command) |queued| {
            if (queued.epoch != self.connection_epoch) {
                self.security_command = null;
            } else if (queued.request != .enable_encryption or self.security_outcome == null) {
                try self.submit_security(queued);
                return;
            }
        }
        if (self.initiation) |*initiation| {
            if (initiation.host_owned and initiation.phase == .cancelling) {
                if (self.command_blocked(0x200e)) {
                    initiation.phase = .orphaned;
                } else {
                    if (try self.send_command(0x200e, &.{}, .host, .cancel))
                        initiation.phase = .{ .cancelling = true };
                    return;
                }
            }
        }
        if (self.named_scan == .off_owed and !self.command_blocked(0x200c)) {
            if (try self.send_command(0x200c, &.{ 0, 0 }, .host, .scan_off))
                self.named_scan = .off_submitted;
            return;
        }
        if (self.untracked_count != 0) {
            const handle = self.untracked[0];
            if (self.command_blocked(0x0406) or
                try self.send_command(0x0406, &.{ @truncate(handle), @truncate(handle >> 8), 0x13 }, .host, .none))
                self.remove_untracked(handle);
        }
    }

    fn submit_security(self: *Host, queued: SecurityCommand) Error!void {
        const handle = self.connection orelse {
            self.security_command = null;
            return;
        };
        var parameters: [28]u8 = @splat(0);
        defer std.crypto.secureZero(u8, &parameters);
        write16(&parameters, handle);
        const enable = queued.request == .enable_encryption;
        const session = if (self.security) |*s| s else null;
        const cached = if (session) |s| s.cached_key_eligible() else false;
        const key = if (session) |s| key: {
            if (s.fragmented_send == .expired) break :key null;
            if (cached or s.state == .encryption) break :key &s.derived.ltk;
            break :key null;
        } else null;
        if (enable and key == null) {
            self.security_command = null;
            self.owe_security(.{ .epoch = queued.epoch, .err = error.SecurityFailed, .state = .final, .enable_encryption = true });
            return;
        }
        const opcode: u16, const len: usize = if (enable) build: {
            parameters[12..28].* = smp.crypto.reverse(16, key.?.*);
            break :build .{ 0x2019, 28 };
        } else if (queued.request.ltk_reply and key != null) build: {
            parameters[2..18].* = smp.crypto.reverse(16, key.?.*);
            break :build .{ 0x201a, 18 };
        } else .{ 0x201b, 2 };
        if (self.command_blocked(opcode)) {
            self.security_command = null;
            if (opcode != 0x201b) self.owe_security(.{
                .epoch = queued.epoch,
                .err = error.SecurityTimeout,
                .state = .final,
                .enable_encryption = enable,
            });
            return;
        }
        if (try self.send_command(opcode, parameters[0..len], .{ .security = .{ .epoch = queued.epoch } }, .none)) {
            if (cached and opcode != 0x201b) session.?.cached_encryption_submitted = true;
            self.security_command = null;
        }
    }

    fn sync_server(self: *Host) void {
        if (self.server) |*server| {
            const security = if (self.security) |*s| s else {
                server.encrypted = false;
                server.authenticated = false;
                return;
            };
            server.encrypted = security.encrypted;
            server.authenticated = security.encrypted and security.authenticated;
        }
    }
    fn tick_security(self: *Host, current: u64) void {
        if (self.security) |*s| s.tick(current);
        self.sync_server();
    }
    fn encryption_changed(self: *Host, enabled: bool) Error!void {
        if (self.security) |*security| {
            defer self.sync_server();
            try security.encryption_changed(enabled, self.now());
        }
    }
    const command_opcodes = [_]u16{
        0x0406, 0x0c01, 0x0c03, 0x1005, 0x1009, 0x2001, 0x2002, 0x2005, 0x2006,
        0x2008, 0x200a, 0x200b, 0x200c, 0x200d, 0x200e, 0x2019, 0x201a, 0x201b,
    };

    fn opcode_index(opcode: u16) ?usize {
        for (command_opcodes, 0..) |candidate, i| {
            if (opcode == candidate) return i;
        }
        return null;
    }

    fn opcode_lost(self: *const Host, opcode: u16) bool {
        return self.lost.isSet(opcode_index(opcode) orelse return false);
    }

    fn command_blocked(self: *const Host, opcode: u16) bool {
        return self.opcode_lost(0x0c03) or self.opcode_lost(opcode);
    }

    fn send_command(self: *Host, opcode: u16, parameters: []const u8, owner: CommandOwner, effect: CommandEffect) Error!bool {
        std.debug.assert(self.command_slot == .free and self.command_credits != 0 and !self.command_blocked(opcode));
        var buf: [258]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        write16(&buf, opcode);
        buf[2] = @intCast(parameters.len);
        @memcpy(buf[3..][0..parameters.len], parameters);
        self.command_credits -= 1;
        self.hci().send_command(buf[0 .. parameters.len + 3]) catch |err| {
            self.command_credits += 1;
            if (err == error.Busy or err == error.Timeout) return false;
            self.pass_transport_failed = true;
            return err;
        };
        self.command_slot = .{ .submitted = .{
            .opcode = opcode,
            .deadline = self.now() + procedure_timeout_ms,
            .owner = owner,
            .effect = effect,
        } };
        return true;
    }

    fn command(self: *Host, comptime opcode: u16, parameters: []const u8) Error!Response {
        return self.foreground_command(opcode, parameters, .normal);
    }

    fn foreground_command(self: *Host, opcode: u16, parameters: []const u8, context: CommandContext) Error!Response {
        if (self.commanding or self.polling) return error.Busy;
        self.commanding = true;
        defer self.commanding = false;
        const deadline = self.now() + procedure_timeout_ms;
        const reset_serial = self.reset_serial;
        const accept_late_reset = opcode == 0x0c03 and self.opcode_lost(opcode);
        self.accepting_late_reset = accept_late_reset;
        defer self.accepting_late_reset = false;
        while (true) {
            if (context == .disconnect and context.disconnect != self.connection_epoch) return error.Disconnected;
            if (context == .create and self.connection != null) return error.Busy;
            if (!self.command_blocked(opcode) and self.command_slot == .free and self.command_credits != 0) {
                const advertising_count = self.peripheral_connections;
                if (try self.send_command(opcode, parameters, .foreground, context.effect())) {
                    switch (context) {
                        .create => |peer| self.initiation = .{ .peer = peer },
                        .cancel => if (self.initiation) |*i| {
                            if (i.phase == .cancelling) i.phase = .{ .cancelling = true };
                        },
                        .scan_on => self.named_scan = .on,
                        .manual_scan => self.named_scan = .off,
                        .advertising => |counter| counter.* = advertising_count,
                        else => {},
                    }
                    break;
                }
            }
            const result = try self.pass(.command, 0, deadline);
            if (accept_late_reset and self.reset_serial != reset_serial) return .{ .len = 1, .bytes = @splat(0) };
            if (result.expired(deadline)) return if (self.command_blocked(opcode)) error.Busy else error.Timeout;
        }
        defer switch (self.command_slot) {
            .submitted => |*slot| slot.owner = .host,
            .replied => self.command_slot = .free,
            .free => {},
        };
        const reply_deadline = self.command_slot.submitted.deadline;
        while (self.command_slot == .submitted) _ = try self.pass(.command, 0, reply_deadline);
        if (self.command_slot == .free) return error.Timeout;
        const response = self.command_slot.replied;
        self.command_slot = .free;
        self.last_hci_status = response.bytes[0];
        if (response.bytes[0] != 0) {
            try self.drain();
            return error.CommandFailed;
        }
        return response;
    }

    // Bluetooth Core Vol 4 Part E §§7.8.5, 7.8.10 and 7.8.12.
    const scan_unit_us = 625;
    pub const advertising_interval_us = 0xa0 * scan_unit_us;
    pub const scan_interval_us = 0x60 * scan_unit_us;
    pub const scan_window_us = 0x30 * scan_unit_us;
    pub const initiating_scan_us = 0x10 * scan_unit_us;
    pub const max_connection_interval_us = @as(u32, ConnectionParameters.default.interval_max) * 1250;
    pub const initial_supervision_us = @as(u32, ConnectionParameters.default.supervision_timeout) * 10_000;

    pub fn scan(self: *Host, enabled: bool) Error!void {
        if (self.polling or self.commanding) return error.Busy;
        if (enabled) try self.set_scan_parameters();
        _ = try self.foreground_command(0x200c, &.{ @intFromBool(enabled), 0 }, .manual_scan);
    }

    fn set_scan_parameters(self: *Host) Error!void {
        // Core v6.2 Vol 4 Part E §7.8.10 allows Set Scan Parameters to
        // fail while scanning. Finish any host-owned disable first.
        const deadline = self.now() + procedure_timeout_ms;
        while (self.named_scan == .off_submitted) {
            const result = try self.pass(.command, 0, deadline);
            if (result.expired(deadline) and self.named_scan == .off_submitted) return error.Timeout;
        }
        if (self.named_scan == .off_owed)
            _ = try self.foreground_command(0x200c, &.{ 0, 0 }, .scan_off);
        _ = try self.command(0x200b, &.{ 1, scan_interval_us / scan_unit_us, 0, scan_window_us / scan_unit_us, 0, self.identity.address_type(), 0 });
    }
    pub fn advertise(self: *Host, name: []const u8) Error!void {
        try self.configure_advertising(name);
        try self.resume_advertising();
    }
    /// Broadcast legacy AD bytes without accepting connections. Call with advertising disabled.
    pub fn advertise_nonconnectable(self: *Host, data: []const u8) Error!void {
        if (self.connection != null) return error.Busy;
        try self.set_advertising_parameters(.nonconnectable);
        try self.set_advertising_data(data);
        try self.advertising_enable(true);
    }
    /// Configure with advertising disabled. Set server permissions before
    /// resume_advertising() makes this server reachable by a peer.
    pub fn configure_advertising(self: *Host, name: []const u8) Error!void {
        if (self.polling or self.commanding) return error.Busy;
        self.server = try gatt.Server.init(name);
        try self.set_advertising_parameters(.connectable);
        try self.set_advertising_name(name);
    }
    const AdvertisingType = enum(u8) { connectable = 0, nonconnectable = 3 };
    fn set_advertising_parameters(self: *Host, kind: AdvertisingType) Error!void {
        // 100 ms, undirected, all primary channels.
        _ = try self.command(0x2006, &.{ advertising_interval_us / scan_unit_us, 0, advertising_interval_us / scan_unit_us, 0, @backingInt(kind), self.identity.address_type(), 0, 0, 0, 0, 0, 0, 0, 7, 0 });
    }
    /// Change the advertised local name while advertising is disabled. Does
    /// not recreate the GATT server or change its permissions or GAP name.
    pub fn set_advertising_name(self: *Host, name: []const u8) Error!void {
        if (name.len == 0 or name.len > 20) return error.InvalidName;
        var data: [32]u8 = @splat(0);
        data[0] = @intCast(name.len + 9);
        data[1..8].* = .{ 2, 1, 6, 3, 3, 0xf0, 0xff };
        data[8] = @intCast(name.len + 1);
        data[9] = 9;
        @memcpy(data[10..][0..name.len], name);
        _ = try self.command(0x2008, &data);
    }
    /// Replace legacy AD bytes while advertising is disabled.
    pub fn set_advertising_data(self: *Host, data: []const u8) Error!void {
        if (data.len > 31) return error.InvalidPacket;
        var parameters: [32]u8 = @splat(0);
        parameters[0] = @intCast(data.len);
        @memcpy(parameters[1..][0..data.len], data);
        _ = try self.command(0x2008, &parameters);
    }
    pub fn resume_advertising(self: *Host) Error!void {
        if (self.server == null or self.connection != null) return error.Busy;
        try self.advertising_enable(true);
    }
    pub fn stop_advertising(self: *Host) Error!void {
        try self.advertising_enable(false);
    }

    fn advertising_enable(self: *Host, enabled: bool) Error!void {
        var count: u32 = undefined;
        _ = self.foreground_command(0x200a, &.{@intFromBool(enabled)}, .{ .advertising = &count }) catch |err| {
            if (err != error.CommandFailed or count == self.peripheral_connections) return err;
            return if (enabled) error.Busy else {};
        };
    }

    fn await_host_initiation(self: *Host, deadline: u64) Error!void {
        if (self.polling or self.commanding or self.connection != null) return error.Busy;
        while (self.initiation != null) {
            if (!self.initiation.?.host_owned) return error.Busy;
            self.wait(deadline) catch |err| return if (err == error.Timeout) error.Busy else err;
            if (self.connection != null) return error.Busy;
        }
    }

    /// Active scan so a name carried in a scan response is also visible.
    pub fn connect_named(self: *Host, name: []const u8, timeout_ms: u32, parameters: ConnectionParameters) Error!void {
        try parameters.validate();
        if (name.len == 0 or name.len > 31) return error.InvalidName;
        const deadline = self.now() + timeout_ms;
        try self.await_host_initiation(deadline);
        defer if (self.named_scan == .on) {
            self.named_scan = .off_owed;
        };
        self.target_name = name;
        defer self.target_name = null;
        self.found = null;
        try self.set_scan_parameters();
        _ = try self.foreground_command(0x200c, &.{ 1, 0 }, .scan_on);
        while (self.found == null and self.connection == null) self.wait(deadline) catch |err| {
            self.target_name = null;
            if (err != error.ControllerReset and err != error.HardwareError and !self.pass_transport_failed) {
                _ = self.foreground_command(0x200c, &.{ 0, 0 }, .scan_off) catch |cleanup_err| {
                    if (err == error.Timeout) return cleanup_err;
                    // A reset from cleanup still needs a reporter.
                    if (cleanup_err == error.ControllerReset) self.controller_reset = true;
                    return err;
                };
            }
            return err;
        };
        const peer = self.found;
        self.target_name = null;
        _ = try self.foreground_command(0x200c, &.{ 0, 0 }, .scan_off);
        if (self.connection != null) return error.Busy;
        try self.initiate(peer orelse return error.Busy, deadline, parameters);
    }

    /// Initiate to the exact address and type from a fresh advertising report.
    /// Caller must stop scanning first.
    pub fn connect_address(self: *Host, peer: Advertisement, timeout_ms: u32, parameters: ConnectionParameters) Error!void {
        try parameters.validate();
        if (peer.address_type > 1) return error.InvalidPacket;
        const deadline = self.now() + timeout_ms;
        try self.await_host_initiation(deadline);
        try self.initiate(peer, deadline, parameters);
    }

    fn abandon_initiation(self: *Host) void {
        const i = if (self.initiation) |*initiation| initiation else return;
        if (i.host_owned) return;
        switch (i.phase) {
            .submitted, .sent => i.phase = .{ .cancelling = false },
            .cancelling => |submitted| if (submitted) {
                i.phase = .orphaned;
            },
            .orphaned => {},
            .connected, .failed => {
                self.initiation = null;
                return;
            },
        }
        i.host_owned = true;
    }

    fn initiation_result(self: *Host) ?Error!void {
        const i = self.initiation orelse return null;
        return switch (i.phase) {
            .connected => |link| if (self.connection == link.handle and self.connection_epoch == link.epoch) {} else error.Disconnected,
            .failed => |err| err,
            else => null,
        };
    }

    fn initiate(self: *Host, peer: Advertisement, deadline: u64, config: ConnectionParameters) Error!void {
        // Continuous 10 ms initiation scan, no filter accept list.
        var parameters: [25]u8 = .{ initiating_scan_us / scan_unit_us, 0, initiating_scan_us / scan_unit_us, 0, 0, peer.address_type, 0, 0, 0, 0, 0, 0, self.identity.address_type(), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        @memcpy(parameters[6..12], &peer.address);
        write16(parameters[13..], config.interval_min);
        write16(parameters[15..], config.interval_max);
        write16(parameters[17..], config.latency);
        write16(parameters[19..], config.supervision_timeout);
        defer self.abandon_initiation();
        _ = self.foreground_command(0x200d, &parameters, .{ .create = peer }) catch |err| {
            if (err == error.CommandFailed or err == error.Timeout) {
                if (self.initiation_result()) |result| return result;
                if (err == error.Timeout and self.initiation != null) return self.cancel_initiation();
            }
            return err;
        };
        while (self.initiation_result() == null) self.wait(deadline) catch |err| {
            if (err == error.Timeout) return self.cancel_initiation();
            return err;
        };
        return self.initiation_result().?;
    }

    fn cancel_initiation(self: *Host) Error!void {
        if (self.initiation_result()) |result| return result;
        const i = &self.initiation.?;
        if (self.command_blocked(0x200e)) {
            i.phase = .orphaned;
            return error.Timeout;
        }
        i.phase = .{ .cancelling = false };
        _ = self.foreground_command(0x200e, &.{}, .cancel) catch |err| {
            if (err == error.Timeout or err == error.CommandFailed) {
                if (self.initiation_result()) |result| return result;
                if (err == error.CommandFailed and self.last_hci_status == 0x0c) {
                    self.initiation = null;
                    return error.Timeout;
                }
            }
            return err;
        };
        const deadline = self.now() + procedure_timeout_ms;
        while (self.initiation_result() == null) try self.wait(deadline);
        return self.initiation_result().?;
    }

    pub fn disconnect(self: *Host) Error!void {
        const handle = self.connection orelse return error.NoConnection;
        const epoch = self.connection_epoch;
        _ = self.foreground_command(0x0406, &.{ @truncate(handle), @truncate(handle >> 8), 0x13 }, .{ .disconnect = epoch }) catch |err| {
            if ((err == error.CommandFailed or err == error.Disconnected) and self.connection_epoch != epoch) return;
            return err;
        };
        const deadline = self.now() + self.supervision_timeout_ms + procedure_timeout_ms;
        while (self.connection_epoch == epoch) try self.wait(deadline);
    }

    /// Process one transport packet. Timeout is a normal idle result.
    /// During pairing, keep passes at most 13 ms apart.
    pub fn poll(self: *Host, timeout_ms: u32) Error!void {
        if (self.polling or self.commanding) return error.Busy;
        switch (try self.pass(.outer, timeout_ms, null)) {
            .packet => {},
            .idle => return error.Timeout,
            .skipped => return error.InvalidPacket,
        }
    }

    fn pass(self: *Host, kind: Pass, timeout_ms: u32, deadline: ?u64) Error!ReceiveResult {
        const was_polling = self.polling;
        self.polling = true;
        defer self.polling = was_polling;
        const reset_serial = self.reset_serial;
        self.pass_transport_failed = false;
        self.tick_security(self.now());
        if (kind != .command) {
            if (self.security) |*s| {
                defer self.sync_server();
                defer self.queue_encryption();
                if (s.has_job()) try s.step(self.smp_clock()) else try s.poll_io();
            }
            try self.service_security();
        }
        try self.flush();
        const now_ms = self.now();
        // Blocking passes also watch the in-flight command (regardless of owner).
        var receive_ms = if (deadline) |limit| time_left(now_ms, limit) else timeout_ms;
        if (deadline != null and self.command_slot == .submitted)
            receive_ms = @min(receive_ms, time_left(now_ms, self.command_slot.submitted.deadline));
        if (kind != .command) {
            if (self.security) |*s| {
                if (s.has_job()) receive_ms = 0 else if (s.awaiting_io())
                    receive_ms = @min(receive_ms, io_poll_ms);
            }
        }
        const result = try self.receive_packet(receive_ms, now_ms);
        if (result != .idle) try self.flush();
        if (result == .idle) self.expire_command(result.idle);
        if (kind != .command) self.save_bond() catch |err| {
            if (kind == .outer) return err;
            self.owe_security(.{ .epoch = self.connection_epoch, .err = err, .state = .final });
        };
        if (kind == .outer or self.reset_serial != reset_serial) try self.report_reset();
        if (kind == .outer) try self.report_security(true);
        return result;
    }

    fn time_left(now_ms: u64, deadline: u64) u32 {
        return @intCast(@min(deadline -| now_ms, procedure_timeout_ms));
    }

    fn receive_packet(self: *Host, receive_ms: u32, began: u64) Error!ReceiveResult {
        var packet = self.hci().receive(receive_ms) catch |err| {
            if (err == error.Timeout) return .{ .idle = began };
            self.pass_transport_failed = true;
            return err;
        };
        defer std.crypto.secureZero(u8, &packet.bytes);
        if (packet.len > packet.bytes.len) return .skipped;
        const continuation = packet.kind == .acl and packet.len >= 2 and read16(packet.bytes[0..2]) >> 12 & 3 == 1;
        var header: [8]u8 = @splat(0);
        const header_len = @min(packet.len, if (continuation) @as(usize, 4) else header.len);
        @memcpy(header[0..header_len], packet.bytes[0..header_len]);
        const result = if (observe_packets) self.receive_observed(&packet) else switch (packet.kind) {
            .event => self.event(packet.data()),
            .acl => self.acl(packet.data()),
        };
        result catch |err| return if (err == error.InvalidPacket) .skipped else err;
        self.last_packet = .{ .kind = packet.kind, .len = packet.len, .header = header };
        return .packet;
    }

    fn receive_observed(self: *Host, packet: *const HCI_Transport.Packet) Error!void {
        const observation = self.observations();
        const previous_stamp = if (observation) |probe| probe.received_us else null;
        if (observation) |probe| probe.received_us = packet.received_us;
        // A nested receive restores its caller's sample.
        defer if (observation) |probe| {
            probe.received_us = previous_stamp;
        };
        return switch (packet.kind) {
            .event => self.event(packet.data()),
            .acl => self.acl(packet.data()),
        };
    }

    fn drain(self: *Host) Error!void {
        const was_polling = self.polling;
        self.polling = true;
        defer self.polling = was_polling;
        const serial = self.reset_serial;
        while (try self.receive_packet(0, self.now()) != .idle) {
            if (self.reset_serial != serial) try self.report_reset();
        }
    }

    fn report_reset(self: *Host) Error!void {
        if (!self.controller_reset) return;
        self.controller_reset = false;
        return error.ControllerReset;
    }

    /// Call regularly in the peripheral loop, even while traffic is arriving.
    pub fn tick(self: *Host) Error!void {
        if (self.polling or self.commanding) return error.Busy;
        const current = self.now();
        self.tick_security(current);
        const server = if (self.server) |*s| s else return;
        if (!self.notify_ready() or current - self.last_notify_ms < 1000 or !self.tx_room(false)) return;
        var out: [gatt.mtu]u8 = undefined;
        try self.queue_frame(4, server.notification(&out), .{ .permission = server.permissions[gatt.notify_handle - 1] }, false, 0);
        self.last_notify_ms = current;
        try self.flush();
    }

    /// Send one notification if the link, subscription and permission allow it.
    pub fn notify(self: *Host) Error!bool {
        if (self.polling or self.commanding) return error.Busy;
        self.tick_security(self.now());
        if (!self.notify_ready()) return false;
        const epoch = self.connection_epoch;
        const deadline = self.now() + procedure_timeout_ms;
        while (!self.tx_room(false)) {
            const received = try self.pass(.procedure, 0, deadline);
            if (self.connection_epoch != epoch or !self.notify_ready()) return false;
            if (received.expired(deadline)) return error.Timeout;
        }
        const server = &self.server.?;
        const ticket = self.new_ticket();
        var out: [gatt.mtu]u8 = undefined;
        try self.queue_frame(4, server.notification(&out), .{ .permission = server.permissions[gatt.notify_handle - 1] }, false, ticket);
        defer self.remove_ticket(ticket);
        return self.wait_frame(ticket, epoch, deadline, true);
    }

    fn wait_frame(self: *Host, ticket: u32, epoch: u32, deadline: u64, notification: bool) Error!bool {
        try self.flush();
        var received: ReceiveResult = .packet;
        while (self.accepted_ticket != ticket) {
            if (self.connection_epoch != epoch or (notification and !self.notify_ready())) return false;
            if (received.expired(deadline)) return error.Timeout;
            received = try self.pass(.procedure, 0, deadline);
        }
        return true;
    }

    fn notify_ready(self: *const Host) bool {
        return !self.att_timed_out and self.notify_subscribed() and self.server.?.permission_error(gatt.notify_handle) == null;
    }

    fn notify_subscribed(self: *const Host) bool {
        const server = if (self.server) |*s| s else return false;
        return self.connection != null and server.subscribed;
    }
    fn command_reply(self: *Host, opcode: u16, complete: bool, bytes: []const u8) Error!void {
        if (opcode == 0) return;
        const lost_index = opcode_index(opcode);
        const late = lost_index != null and self.lost.isSet(lost_index.?);
        const slot = switch (self.command_slot) {
            .submitted => |slot| if (slot.opcode == opcode) slot else null,
            else => null,
        };
        if (opcode == 0x0c03 and complete and (slot != null or late)) {
            const foreground = slot != null and slot.?.owner == .foreground;
            self.reset_controller(!foreground and !(late and self.accepting_late_reset));
            if (foreground) self.store_reply(bytes);
            return;
        }
        if (late and opcode != 0x0c03) {
            self.lost.unset(lost_index.?);
            return;
        }
        if (opcode == 0x0c03) return error.InvalidPacket;
        const submitted = slot orelse return error.InvalidPacket;
        const status = bytes[0];
        self.command_effect(submitted, status);
        switch (submitted.owner) {
            .foreground => self.store_reply(bytes),
            .host => self.command_slot = .free,
            .security => |owned| {
                self.command_slot = .free;
                if (owned.epoch != self.connection_epoch) return;
                self.last_hci_status = status;
                if (status != 0) {
                    if (opcode != 0x201b) {
                        if (self.security) |*s| s.cached_encryption_submitted = false;
                    }
                    self.owe_security(.{
                        .epoch = owned.epoch,
                        .err = error.CommandFailed,
                        .state = .undrained,
                        .enable_encryption = opcode == 0x2019,
                    });
                } else if (opcode == 0x201b) self.negative_ltk_replies +%= 1;
            },
        }
    }

    fn store_reply(self: *Host, bytes: []const u8) void {
        var response: Response = .{ .len = @intCast(bytes.len), .bytes = undefined };
        @memcpy(response.bytes[0..bytes.len], bytes);
        self.command_slot = .{ .replied = response };
    }

    fn command_effect(self: *Host, submitted: Submission, status: u8) void {
        switch (submitted.effect) {
            .none => {},
            .create => if (self.initiation) |*i| {
                if (i.host_owned) {
                    if (status != 0) self.initiation = null;
                } else if (i.phase == .submitted) {
                    i.phase = if (status == 0) .sent else .{ .failed = error.CommandFailed };
                }
            },
            .cancel => if (self.initiation) |*i| {
                if (i.host_owned and i.phase == .cancelling) i.phase = .orphaned;
            },
            .scan_on => {
                if (status != 0 and self.named_scan == .on) self.named_scan = .off_owed;
            },
            .scan_off => self.named_scan = .off,
        }
    }

    fn expire_command(self: *Host, began: u64) void {
        const slot = switch (self.command_slot) {
            .submitted => |slot| slot,
            else => return,
        };
        if (began < slot.deadline) return;
        self.command_slot = .free;
        self.lost.set(opcode_index(slot.opcode).?);
        switch (slot.owner) {
            .foreground => if (slot.effect == .create) {
                if (self.initiation) |*i| {
                    if (i.phase == .submitted) i.phase = .{ .cancelling = false };
                }
            },
            .host => switch (slot.effect) {
                .cancel => if (self.initiation) |*i| {
                    if (i.phase == .cancelling) i.phase = .orphaned;
                },
                .scan_off => self.named_scan = .off_owed,
                else => {},
            },
            .security => |owned| if (!owned.encryption_event and slot.opcode != 0x201b) self.owe_security(.{
                .epoch = owned.epoch,
                .err = error.SecurityTimeout,
                .state = .unresolved,
                .enable_encryption = slot.opcode == 0x2019,
            }),
        }
    }

    fn remove_untracked(self: *Host, handle: u16) void {
        for (self.untracked[0..self.untracked_count], 0..) |candidate, i| {
            if (candidate != handle) continue;
            self.untracked_count -= 1;
            std.mem.copyForwards(u16, self.untracked[i..self.untracked_count], self.untracked[i + 1 .. self.untracked_count + 1]);
            return;
        }
    }

    fn end_link(self: *Host) void {
        self.connection = null;
        if (wire.observe_probe_writes) if (self.observations()) |probe| {
            probe.public_peer = null;
        };
        self.connection_epoch +%= 1;
        std.crypto.secureZero(u8, &self.rx);
        self.rx_len = 0;
        self.rx_expected = 0;
        self.acl_credits = self.acl_capacity;
        self.att_pending = null;
        self.att_reply = null;
        self.att_timed_out = false;
        if (self.security) |*s| s.disconnected();
        self.security = null;
        self.security_command = null;
        self.security_outcome = null;
        for (&self.tx) |*frame| std.crypto.secureZero(u8, &frame.bytes);
        self.tx_count = 0;
        if (self.tx_current) |*tx| std.crypto.secureZero(u8, &tx.frame.bytes);
        self.tx_current = null;
        if (self.server) |*server| server.disconnected();
    }

    fn reset_controller(self: *Host, report: bool) void {
        self.end_link();
        self.initiation = null;
        self.named_scan = .off;
        self.found = null;
        self.untracked_count = 0;
        self.command_slot = .free;
        self.lost = .empty;
        self.reset_serial +%= 1;
        self.controller_reset = report;
    }

    fn connection_complete(self: *Host, data: []const u8) Error!void {
        const enhanced = data[2] == 0x0a;
        if (data.len != if (enhanced) @as(usize, 33) else 21) return error.InvalidPacket;
        const status = data[3];
        if (status == 0x3c) return error.InvalidPacket;
        if (status != 0) {
            const i = if (self.initiation) |*i| i else return error.InvalidPacket;
            if (i.host_owned) {
                self.connection_status = status;
                self.initiation = null;
            } else switch (i.phase) {
                .submitted, .sent => i.phase = .{ .failed = error.ConnectionFailed },
                .cancelling => i.phase = .{ .failed = if (status == 2) error.Timeout else error.ConnectionFailed },
                else => return error.InvalidPacket,
            }
            self.connection_status = status;
            return;
        }
        const handle = read16(data[4..6]);
        if (self.connection == handle) return error.InvalidPacket;
        if (handle > 0x0eff or data[6] > 1 or data[7] > @as(u8, if (enhanced) 3 else 1)) return error.InvalidPacket;
        const central = data[6] == 0;
        var tracked = self.connection == null and !central;
        if (central) {
            if (self.initiation) |*i| {
                const pending = switch (i.phase) {
                    .submitted, .sent, .cancelling, .orphaned => true,
                    else => false,
                };
                if (pending and data[7] == i.peer.address_type and std.mem.eql(u8, data[8..14], &i.peer.address)) {
                    if (i.host_owned or i.phase == .orphaned) {
                        self.initiation = null;
                    } else if (self.connection != null) {
                        i.phase = .{ .failed = error.Busy };
                    } else {
                        tracked = true;
                        i.phase = .{ .connected = .{ .handle = handle, .epoch = self.connection_epoch } };
                    }
                }
            }
        } else self.peripheral_connections +%= 1;
        if (!tracked) {
            if (std.mem.findScalar(u16, self.untracked[0..self.untracked_count], handle) != null) return;
            if (self.untracked_count == self.untracked.len) return error.NoBuffer;
            self.untracked[self.untracked_count] = handle;
            self.untracked_count += 1;
            return;
        }
        if (self.server) |*server| server.disconnected();
        self.connection = handle;
        self.connection_status = 0;
        self.central = central;
        self.supervision_timeout_ms = @as(u32, read16(data[data.len - 3 ..][0..2])) * 10;
        self.disconnect_reason = null;
        self.last_encryption_status = null;
        self.last_encryption_enabled = null;
        self.peer_notify = 0;
        self.notifications = 0;
        if (wire.observe_probe_writes) if (self.observations()) |probe| {
            probe.public_peer = if (data[7] == 0) data[8..14].* else null;
            observe_connection(probe, data[data.len - 7 ..][0..6]);
        };
        if (data[7] > 1) return;
        const config = self.security_config orelse return;
        const peer = [1]u8{data[7]} ++ smp.crypto.reverse(6, data[8..14].*);
        self.security = smp.Session.init(config, central, self.local_address, peer);
        const security = &self.security.?;
        const store = config.store orelse return;
        const loaded = store.load(peer, config.crypto) catch |err| {
            // A missed authenticated bond must not allow Just Works pairing.
            security.config.require_authenticated = true;
            return err;
        };
        if (loaded) |found| {
            var bond = found;
            defer std.crypto.secureZero(u8, std.mem.asBytes(&bond));
            _ = security.restore(bond);
        }
    }

    fn observe_connection(probe: *const Observations, parameters: *const [6]u8) void {
        if (probe.on_connection) |callback| callback(.{
            .public_peer = probe.public_peer,
            .interval = read16(parameters[0..2]),
            .latency = read16(parameters[2..4]),
            .supervision_timeout = read16(parameters[4..6]),
            .received_us = probe.received_us,
        });
    }

    fn event(self: *Host, data: []const u8) Error!void {
        if (data.len < 2 or data.len != @as(usize, data[1]) + 2) return error.InvalidPacket;
        switch (data[0]) {
            0x0e => {
                if (data.len < 5) return error.InvalidPacket;
                const opcode = read16(data[3..5]);
                if (data.len == 5 and opcode != 0) return error.InvalidPacket;
                self.command_credits = data[2];
                try self.command_reply(opcode, true, data[5..]);
            },
            0x0f => {
                if (data.len != 6) return error.InvalidPacket;
                self.command_credits = data[3];
                try self.command_reply(read16(data[4..6]), false, data[2..3]);
            },
            0x13 => {
                if (data.len < 3 or data.len != 3 + @as(usize, data[2]) * 4) return error.InvalidPacket;
                var outstanding = self.acl_capacity - self.acl_credits;
                var offset: usize = 3;
                while (offset < data.len) : (offset += 4) {
                    const handle = read16(data[offset..]);
                    if (handle > 0x0eff) return error.InvalidPacket;
                    if (self.connection != handle) continue;
                    const count = read16(data[offset + 2 ..]);
                    if (count > outstanding) return error.InvalidPacket;
                    outstanding -= count;
                }
                self.acl_credits = self.acl_capacity - outstanding;
            },
            5 => {
                if (data.len != 6) return error.InvalidPacket;
                const handle = read16(data[3..5]);
                if (handle > 0x0eff) return error.InvalidPacket;
                if (data[2] != 0) return;
                if (self.connection == handle) {
                    self.end_link();
                    self.disconnect_reason = data[5];
                } else self.remove_untracked(handle);
            },
            0x10 => return if (data.len == 3) error.HardwareError else error.InvalidPacket,
            8, 0x30 => {
                if (data.len != (if (data[0] == 8) @as(usize, 6) else 5)) return error.InvalidPacket;
                const handle = read16(data[3..5]);
                if (handle > 0x0eff or (data[0] == 8 and data[5] > 1)) return error.InvalidPacket;
                if (self.connection != handle) return;
                self.last_encryption_status = data[2];
                self.last_encryption_enabled = if (data[0] == 8) data[5] else null;
                const enabled = data[2] == 0 and (data[0] == 0x30 or data[5] == 1);
                if (self.command_slot == .submitted and self.command_slot.submitted.owner == .security) {
                    const owner = &self.command_slot.submitted.owner.security;
                    if (owner.epoch == self.connection_epoch) owner.encryption_event = true;
                }
                if (self.security_outcome != null and self.security_outcome.?.state == .unresolved)
                    self.security_outcome = null;
                try self.encryption_changed(enabled);
            },
            0x3e => {
                if (data.len < 3) return error.InvalidPacket;
                switch (data[2]) {
                    1, 0x0a => try self.connection_complete(data),
                    3 => {
                        if (data.len != 12 or read16(data[4..6]) > 0x0eff) return error.InvalidPacket;
                        if (data[3] == 0 and self.connection == read16(data[4..6])) {
                            self.supervision_timeout_ms = @as(u32, read16(data[10..12])) * 10;
                            if (wire.observe_probe_writes) if (self.observations()) |probe| {
                                observe_connection(probe, data[6..12]);
                            };
                        }
                    },
                    5 => {
                        if (data.len != 15) return error.InvalidPacket;
                        const handle = read16(data[3..5]);
                        if (handle > 0x0eff) return error.InvalidPacket;
                        if (self.connection != handle) return;
                        if (self.central) return error.InvalidPacket;
                        // Secure Connections always uses zero Rand and EDIV.
                        self.security_command = .{ .epoch = self.connection_epoch, .request = .{ .ltk_reply = std.mem.allEqual(u8, data[5..15], 0) } };
                    },
                    2 => {
                        var reports = try wire.Reports.init(data[2..]);
                        var validation = reports;
                        while (try validation.next()) |_| {}
                        while (try reports.next()) |report| {
                            const ad = if (wire.observe_discovery) blk: {
                                var timed = report;
                                if (self.observations()) |probe| timed.received_us = probe.received_us;
                                break :blk timed;
                            } else report;
                            if (self.on_advertisement) |callback| callback(self.advertisement_context, &ad);
                            if (self.target_name) |target| {
                                if (self.found != null or self.named_scan != .on or ad.address_type > 1 or (ad.event_type != 0 and ad.event_type != 1 and ad.event_type != 4)) continue;
                                if (ad.name()) |name| if (std.mem.eql(u8, name, target)) {
                                    self.found = ad;
                                };
                            }
                        }
                    },
                    else => {},
                }
            },
            else => {},
        }
    }

    fn acl(self: *Host, data: []const u8) Error!void {
        if (data.len < 4 or data.len != @as(usize, read16(data[2..4])) + 4) return error.InvalidPacket;
        const flags = read16(data[0..2]);
        const handle = flags & 0x0fff;
        if (handle > 0x0eff) return error.InvalidPacket;
        if (self.connection != handle) return;
        if (flags & 0xc000 != 0 or flags >> 12 & 3 == 3) return error.InvalidPacket;
        const pb = flags >> 12 & 3;
        const fragment = data[4..];
        if (pb != 1) {
            if (fragment.len < 4) return error.InvalidPacket;
            const expected = @as(usize, read16(fragment[0..2])) + 4;
            if (expected > self.rx.len or fragment.len > expected) return error.InvalidPacket;
            // A valid start is a new SDU even if a continuation was lost.
            std.crypto.secureZero(u8, self.rx[0..self.rx_len]);
            self.rx_len = 0;
            self.rx_expected = expected;
        } else if (self.rx_len == 0) return error.InvalidPacket;
        if (fragment.len == 0 or fragment.len > self.rx_expected - self.rx_len) return error.InvalidPacket;
        @memcpy(self.rx[self.rx_len..][0..fragment.len], fragment);
        self.rx_len += fragment.len;
        if (self.rx_len != self.rx_expected) return;
        // Response transmission can pump more packets. Detach this reassembly
        // before dispatch so nested receive cannot overwrite the current PDU.
        var packet = self.rx;
        const len = self.rx_len;
        defer std.crypto.secureZero(u8, packet[0..len]);
        std.crypto.secureZero(u8, self.rx[0..len]);
        self.rx_len = 0;
        self.rx_expected = 0;
        const cid = read16(packet[2..4]);
        switch (cid) {
            4 => try self.att(packet[4..len]),
            5 => {
                const signal = packet[4..len];
                if (signal.len < 4 or signal.len != @as(usize, read16(signal[2..4])) + 4 or signal[1] == 0) return error.InvalidPacket;
                // Reject connection parameter updates; keep the negotiated
                // interval. Other requests receive Command Not Understood.
                if (signal[0] == 0x12 and signal.len == 12) {
                    try self.send_fixed(5, &.{ 0x13, signal[1], 2, 0, 1, 0 });
                } else if (signal[0] != 1) {
                    try self.send_fixed(5, &.{ 1, signal[1], 2, 0, 0, 0 });
                }
            },
            6 => {
                if (self.security) |*security| {
                    defer self.queue_encryption();
                    defer self.sync_server();
                    try security.receive(packet[4..len], self.now());
                } else if (len > 4 and (packet[4] == 1 or packet[4] == 0x0b)) try self.send_fixed(6, &.{ 5, 5 });
            },
            else => {},
        }
    }
    fn send_fixed(self: *Host, cid: u16, payload: []const u8) Error!void {
        try self.queue_frame(cid, payload, .{}, true, 0);
    }

    fn link_meets(self: *const Host, permission: gatt.Permission) bool {
        const security = self.security orelse return permission == .open;
        return switch (permission) {
            .open => true,
            .encrypted => security.encrypted,
            .authenticated => security.encrypted and security.authenticated,
        };
    }

    fn tx_room(self: *const Host, owed_response: bool) bool {
        return @as(usize, self.tx_count) + @intFromBool(!owed_response) < self.tx.len;
    }

    fn new_ticket(self: *Host) u32 {
        self.next_ticket +%= 1;
        if (self.next_ticket == 0) self.next_ticket = 1;
        self.accepted_ticket = 0;
        return self.next_ticket;
    }

    fn remove_ticket(self: *Host, ticket: u32) void {
        for (self.tx[0..self.tx_count], 0..) |frame, i| {
            if (frame.ticket == ticket) {
                self.remove_frame(i);
                return;
            }
        }
    }

    fn remove_frame(self: *Host, i: usize) void {
        self.tx_count -= 1;
        std.mem.copyForwards(Tx, self.tx[i..self.tx_count], self.tx[i + 1 .. @as(usize, self.tx_count) + 1]);
        std.crypto.secureZero(u8, &self.tx[self.tx_count].bytes);
    }

    fn make_frame(cid: u16, payload: []const u8, guard: Guard, ticket: u32) Tx {
        var frame: Tx = .{ .len = @intCast(payload.len + 4), .bytes = undefined, .guard = guard, .ticket = ticket };
        write16(&frame.bytes, @intCast(payload.len));
        write16(frame.bytes[2..], cid);
        @memcpy(frame.bytes[4..][0..payload.len], payload);
        return frame;
    }

    fn queue_frame(self: *Host, cid: u16, payload: []const u8, guard: Guard, owed: bool, ticket: u32) Error!void {
        if (payload.len > (if (cid == 6) @as(usize, 65) else gatt.mtu)) return error.Unsupported;
        // The guard at the first fragment covers the entire protected frame.
        if (guard.permission != .open and payload.len + 4 > self.acl_packet_size) return error.Unsupported;
        if (self.connection == null) return error.Disconnected;
        if (!self.tx_room(owed)) return error.NoBuffer;
        self.tx[self.tx_count] = make_frame(cid, payload, guard, ticket);
        self.tx_count += 1;
    }

    fn flush(self: *Host) Error!void {
        const was_polling = self.polling;
        self.polling = true;
        defer self.polling = was_polling;
        const handle = self.connection orelse return;
        if (self.tx_current != null) self.tick_security(self.now());
        while (self.acl_credits != 0) {
            if (self.tx_current) |*current| {
                switch (try self.send_fragment(handle, &current.frame, current.offset)) {
                    .blocked => return,
                    .expired => unreachable, // Only a new PDU is refused on expiry.
                    .accepted => |accepted| {
                        current.offset = accepted.end;
                        if (accepted.end != current.frame.len) {
                            if (accepted.smp_time) |submitted| self.tick_security(submitted);
                            continue;
                        }
                        self.frame_sent(&current.frame, accepted.smp_time);
                    },
                }
                std.crypto.secureZero(u8, &current.frame.bytes);
                self.tx_current = null;
                continue;
            }
            self.tick_security(self.now());
            if (self.security) |*s| {
                if (s.peek()) |pdu| {
                    const opcode = pdu.bytes[0];
                    const permission: gatt.Permission = if (opcode >= 6 and opcode <= 0x0a) .encrypted else .open;
                    var frame = make_frame(6, pdu.data(), .{ .permission = permission }, 0);
                    defer std.crypto.secureZero(u8, &frame.bytes);
                    frame.smp_opcode = opcode;
                    if (!self.guard_frame(&frame)) {
                        s.drop();
                        continue;
                    }
                    const accepted = switch (try self.send_fragment(handle, &frame, 0)) {
                        .accepted => |accepted| accepted,
                        .blocked => return,
                        .expired => continue, // The expiry check cleared the SMP queue.
                    };
                    s.drop();
                    self.first_fragment(&frame, accepted);
                    continue;
                }
            }
            if (self.tx_count == 0) return;
            const head = &self.tx[0];
            if (!self.guard_frame(head)) {
                self.remove_frame(0);
                continue;
            }
            var frame = head.*;
            defer std.crypto.secureZero(u8, &frame.bytes);
            const accepted = switch (try self.send_fragment(handle, &frame, 0)) {
                .accepted => |accepted| accepted,
                .blocked => return,
                .expired => unreachable, // Host.tx frames do not have a Session SMP opcode.
            };
            self.remove_frame(0);
            self.first_fragment(&frame, accepted);
        }
    }

    fn guard_frame(self: *Host, frame: *Tx) bool {
        const att_frame = read16(frame.bytes[2..4]) == 4;
        if (att_frame) {
            if (self.att_timed_out) return false;
            switch (frame.bytes[4]) {
                0x1b => if (frame.len < 7 or read16(frame.bytes[5..7]) != gatt.notify_handle or !self.notify_subscribed()) return false,
                0x1d => return false, // The local CCCD only supports notifications.
                else => {},
            }
        }
        if (!self.link_meets(frame.guard.permission)) {
            self.withheld_protected +%= 1;
            const refusal = frame.guard.refusal orelse return false;
            frame.* = make_frame(4, &refusal, .{}, frame.ticket);
        }
        return true;
    }

    fn send_fragment(self: *Host, handle: u16, frame: *const Tx, offset: usize) Error!FragmentResult {
        var data: [259]u8 = undefined;
        defer std.crypto.secureZero(u8, &data);
        const count = @min(self.acl_packet_size, frame.len - offset);
        // Core v6.2 Vol 4 Part E §5.4.2: non-flushable start, then continuation.
        write16(&data, handle | if (offset == 0) @as(u16, 0) else 0x1000);
        write16(data[2..], @intCast(count));
        @memcpy(data[4..][0..count], frame.bytes[offset..][0..count]);
        const end = offset + count;
        if (offset == 0 and frame.smp_opcode != null) {
            self.tick_security(self.now());
            if (self.security.?.state == .timed_out) return .expired;
        }
        self.acl_credits -= 1;
        self.hci().send_acl(data[0 .. count + 4]) catch |err| {
            self.acl_credits += 1;
            if (err == error.Busy or err == error.Timeout) return .blocked;
            self.pass_transport_failed = true;
            return err;
        };
        const smp_time = if (frame.smp_opcode != null) self.now() else null;
        return .{ .accepted = .{ .end = end, .smp_time = smp_time } };
    }

    fn first_fragment(self: *Host, frame: *const Tx, accepted: Accepted) void {
        if (frame.ticket != 0) self.accepted_ticket = frame.ticket;
        if (accepted.end == frame.len) {
            self.frame_sent(frame, accepted.smp_time);
        } else {
            self.tx_current = .{ .frame = frame.*, .offset = accepted.end };
            if (accepted.smp_time) |submitted| self.security.?.first_fragment_sent(submitted);
        }
    }

    fn frame_sent(self: *Host, frame: *const Tx, smp_time: ?u64) void {
        if (smp_time) |accepted| {
            if (self.security) |*s| s.sent(frame.smp_opcode.?, accepted);
            self.sync_server();
        }
        if (read16(frame.bytes[2..4]) == 4)
            if (self.on_att_packet) |callback| callback(self, true, frame.bytes[4..frame.len]);
    }

    fn discovery_entry_width(opcode: u8, format: u8) ?usize {
        return switch (opcode) {
            5 => switch (format) {
                1 => 4,
                2 => 18,
                else => null,
            },
            9 => if (format == 7 or format == 21) format else null,
            0x11 => if (format == 6 or format == 20) format else null,
            else => null,
        };
    }

    // Core v6.2 Vol 3 Part F §3.3 defines request-wide errors. §3.4.1.1,
    // §3.4.9 and the individual requests define the other codes and handles.
    fn valid_att_error(request_opcode: u8, handles: AttHandleRange, handle: u16, code: u8) bool {
        const read_value = request_opcode == 8 or request_opcode == 0x0a or request_opcode == 0x10;
        const write_value = request_opcode == 0x12;
        // This host reads characteristic and primary service declarations
        // with the discovery opcodes (Vol 3 Part G §4.4.1 and §4.6.1).
        const profile_value = request_opcode == 0x0a or write_value;
        return switch (code) {
            0x04, 0x0e, 0x11 => handle == 0, // Invalid PDU, Unlikely Error, Insufficient Resources.
            0x06 => handle == 0 and (request_opcode == 8 or request_opcode == 0x10 or write_value), // Request Not Supported.
            0x01 => handle == handles.first, // Invalid Handle.
            0x0a => handle == handles.first and (request_opcode == 4 or request_opcode == 8 or request_opcode == 0x10), // Attribute Not Found.
            0x10 => handle == handles.first and request_opcode == 0x10, // Unsupported Group Type.
            0x02 => handles.contains(handle) and read_value, // Read Not Permitted.
            0x03, 0x0d, 0x13 => handle == handles.first and write_value, // Write Not Permitted, Invalid Attribute Value Length, Value Not Allowed.
            0x12 => handles.contains(handle) and (request_opcode == 8 or request_opcode == 0x0a or write_value), // Database Out Of Sync.
            0x05, 0x08, 0x0c, 0x0f => handles.contains(handle) and (read_value or write_value),
            0x80...0x9f => handles.contains(handle) and profile_value,
            // Core Specification Supplement Part B §1.2 and §2.
            0xfc, 0xfd => handle == handles.first and write_value, // Write Request Rejected, CCCD Improperly Configured.
            0xfe, 0xff => handles.contains(handle) and profile_value, // Procedure Already in Progress, Out of Range.
            else => false,
        };
    }

    // Part G §3.3 places each characteristic value after its declaration.
    fn valid_att_reply(request_opcode: u8, handles: AttHandleRange, data: []const u8) bool {
        const opcode = data[0];
        if (opcode == 1) {
            if (data.len != 5 or data[1] != request_opcode) return false;
            return valid_att_error(request_opcode, handles, read16(data[2..4]), data[4]);
        }
        if (opcode != request_opcode + 1) return false;
        if (opcode == 0x0b) return true; // A read may return an empty value.
        if (opcode == 0x13) return data.len == 1;
        if (data.len < 2) return false;

        const width = discovery_entry_width(opcode, data[1]) orelse return false;
        const entries = data[2..];
        if (entries.len == 0 or entries.len % width != 0) return false;
        var previous = handles.previous_end;
        var offset: usize = 0;
        while (offset < entries.len) : (offset += width) {
            const entry = entries[offset..][0..width];
            const handle = read16(entry);
            if (handle <= previous or !handles.contains(handle)) return false;
            const end = switch (opcode) {
                0x11 => read16(entry[2..4]),
                9 => read16(entry[3..5]),
                else => handle,
            };
            if (end < handle or end > handles.last or (opcode == 9 and end == handle)) return false;
            previous = end;
        }
        return true;
    }

    fn att(self: *Host, data: []const u8) Error!void {
        if (self.on_att_packet) |callback| callback(self, false, data);
        self.tick_security(self.now());
        if (data.len == 0 or data.len > gatt.mtu) return error.InvalidPacket;
        if (self.att_timed_out) {
            // A late response is unexpected. Other ATT traffic cannot use
            // this bearer again until the link is replaced.
            if (data[0] & 1 != 0 and data[0] != 0x1b and data[0] != 0x1d) return error.InvalidPacket;
            return;
        }
        if (data[0] == 0x1b or data[0] == 0x1d) {
            if (data.len < 3) return error.InvalidPacket;
            if (read16(data[1..3]) == self.peer_notify and self.peer_notify != 0) {
                self.notifications +%= 1;
                self.notification_len = @intCast(data.len - 3);
                @memcpy(self.notification[0..self.notification_len], data[3..]);
                if (wire.observe_discovery) if (self.observations()) |probe| {
                    if (probe.on_notification) |observe| observe(data[3..]);
                };
            }
            if (data[0] == 0x1d) try self.send_fixed(4, &.{0x1e});
            return;
        }
        if (data[0] & 1 != 0) {
            const pending = self.att_pending orelse return error.InvalidPacket;
            if (self.accepted_ticket == 0 or self.att_reply != null) return error.InvalidPacket;
            if (!valid_att_reply(pending, self.att_handles, data)) return error.InvalidPacket;
            if (data[0] == 1) self.last_att_error = data[4];
            var response: Response = .{ .len = @intCast(data.len), .bytes = undefined };
            @memcpy(response.bytes[0..data.len], data);
            self.att_reply = response;
            return;
        }
        var out: [gatt.mtu]u8 = undefined;
        if (self.server) |*server| {
            const was_subscribed = server.subscribed;
            const response = server.respond(data, &out);
            if (wire.observe_probe_writes) if (self.observations()) |probe| {
                if (probe.on_value_write) |on_write| {
                    if (data.len >= 3 and (data[0] == 0x12 or data[0] == 0x52) and
                        read16(data[1..3]) == gatt.value_handle and server.permission_error(gatt.value_handle) == null)
                        on_write(data[3..], probe.received_us);
                }
            };
            if (!was_subscribed and server.subscribed) {
                if (wire.observe_probe_writes) if (self.observations()) |probe| {
                    probe.subscription_received_us = probe.received_us;
                };
                self.last_notify_ms = self.now();
            }
            const disclosure = server.disclosure;
            if (response.len != 0) try self.queue_frame(4, response, .{ .permission = disclosure.permission, .refusal = if (disclosure.permission == .open) null else disclosure.refusal() }, true, 0);
        } else if (data[0] == 2 and data.len == 3 and read16(data[1..3]) >= 23) {
            try self.send_fixed(4, &.{ 3, 23, 0 });
        } else if (data[0] & 0x40 == 0) {
            try self.send_fixed(4, &.{ 1, data[0], if (data.len >= 3) data[1] else 0, if (data.len >= 3) data[2] else 0, 6 });
        }
    }
    fn exchange(self: *Host, pdu: []const u8, options: AttExchangeOptions) Error!Response {
        if (self.polling or self.commanding or self.att_pending != null) return error.Busy;
        if (self.connection == null) return error.NoConnection;
        if (self.att_timed_out) return error.Timeout;
        const epoch = self.connection_epoch;
        const ticket = self.new_ticket();
        const deadline = self.now() + att_timeout_ms;
        try self.queue_frame(4, pdu, .{}, false, ticket);
        const first = read16(pdu[1..3]);
        self.att_handles = .{
            .first = first,
            .last = switch (pdu[0]) {
                4, 8, 0x10 => read16(pdu[3..5]),
                else => first,
            },
            .previous_end = options.previous_end,
        };
        self.att_pending = pdu[0];
        if (options.subscribing_to) |handle| {
            self.peer_notify = handle;
            self.notifications = 0;
        }
        defer {
            self.remove_ticket(ticket);
            self.att_pending = null;
            self.att_reply = null;
        }
        errdefer if (self.connection_epoch == epoch and self.accepted_ticket == ticket and self.att_reply == null) {
            self.att_timed_out = true;
        };
        self.last_att_error = 0;
        while (self.att_reply == null) {
            self.wait(deadline) catch |err| {
                // Dispatch already completed this exchange. An unrelated
                // failed send stays queued for the next flush.
                if (self.att_reply != null and self.pass_transport_failed) break;
                return err;
            };
            if (self.connection_epoch != epoch) return error.Disconnected;
        }
        return self.att_reply.?;
    }

    fn write_command(self: *Host, pdu: []const u8) Error!void {
        if (self.polling or self.commanding) return error.Busy;
        if (self.connection == null) return error.Disconnected;
        if (self.att_timed_out) return error.Timeout;
        const epoch = self.connection_epoch;
        const deadline = self.now() + procedure_timeout_ms;
        while (!self.tx_room(false)) {
            try self.wait(deadline);
            if (self.connection_epoch != epoch) return error.Disconnected;
        }
        const ticket = self.new_ticket();
        try self.queue_frame(4, pdu, .{}, false, ticket);
        defer self.remove_ticket(ticket);
        if (!try self.wait_frame(ticket, epoch, deadline, false)) return error.Disconnected;
    }

    fn request(self: *Host, data: []const u8, subscribing_to: ?u16) Error!Response {
        const response = try self.exchange(data, .{ .subscribing_to = subscribing_to });
        if (response.bytes[0] == 1) return error.AttError;
        return response;
    }
    pub fn read(self: *Host, handle: u16, out: []u8) Error!usize {
        // ATT reserves handle 0x0000: refuse it unsent instead of waiting on
        // a reply the completion validator cannot accept.
        if (handle == 0) return error.InvalidParameters;
        const response = try self.request(&.{ 0x0a, @truncate(handle), @truncate(handle >> 8) }, null);
        const len = @as(usize, response.len) - 1;
        if (len > out.len) return error.NoBuffer;
        @memcpy(out[0..len], response.bytes[1..][0..len]);
        return len;
    }
    pub fn write(self: *Host, handle: u16, value: []const u8, without_response: bool) Error!void {
        if (handle == 0) return error.InvalidParameters;
        if (value.len > 20) return error.Unsupported;
        var pdu: [23]u8 = undefined;
        pdu[0] = if (without_response) 0x52 else 0x12;
        write16(pdu[1..3], handle);
        @memcpy(pdu[3..][0..value.len], value);
        if (without_response) try self.write_command(pdu[0 .. value.len + 3]) else try self.write_request(pdu[0 .. value.len + 3], null);
    }

    fn write_request(self: *Host, pdu: []const u8, subscribing_to: ?u16) Error!void {
        _ = try self.request(pdu, subscribing_to);
    }
    pub fn subscribe(self: *Host, peer: Peer) Error!void {
        if (self.polling or self.commanding) return error.Busy;
        if (peer.notify == 0 or peer.cccd == 0) return error.NotFound;
        try self.write_request(&.{ 0x12, @truncate(peer.cccd), @truncate(peer.cccd >> 8), 1, 0 }, peer.notify);
    }

    /// Discover the primary FFF0 service, its 16-bit characteristics, and the
    /// CCCD within FFF2's descriptor range. Handles are never assumed.
    pub fn discover(self: *Host) Error!Peer {
        var last_group_end: u16 = 0;
        var peer: ?Peer = null;
        while (true) {
            const start = last_group_end + 1;
            const response = try self.exchange(&.{ 0x10, @truncate(start), @truncate(start >> 8), 0xff, 0xff, 0, 0x28 }, .{ .previous_end = last_group_end });
            const data = response.data();
            if (data[0] == 1) {
                if (data[4] != 0x0a) return error.AttError;
                break;
            }
            var offset: usize = 2;
            while (offset < data.len) : (offset += data[1]) {
                const first = read16(data[offset..]);
                const end = read16(data[offset + 2 ..]);
                last_group_end = end;
                if (data[1] == 6 and read16(data[offset + 4 ..]) == 0xfff0) peer = .{ .service_start = first, .service_end = end };
            }
            if (peer != null or last_group_end == 0xffff) break;
        }
        var result = peer orelse return error.NotFound;
        var notify_end = result.service_end;
        var last_decl = result.service_start - 1;
        var last_value = last_decl;
        while (last_decl < result.service_end) {
            // Core v6.2 Vol 3 Part G §4.6.1 resumes from the declaration.
            // Part G §3.3 still requires the next declaration to follow its value.
            const start = last_decl + 1;
            const response = try self.exchange(&.{ 8, @truncate(start), @truncate(start >> 8), @truncate(result.service_end), @truncate(result.service_end >> 8), 3, 0x28 }, .{ .previous_end = last_value });
            const data = response.data();
            if (data[0] == 1) {
                if (data[4] != 0x0a) return error.AttError;
                break;
            }
            var offset: usize = 2;
            while (offset < data.len) : (offset += data[1]) {
                const decl = read16(data[offset..]);
                const value = read16(data[offset + 3 ..]);
                last_decl = decl;
                last_value = value;
                if (result.notify != 0 and decl > result.notify and notify_end == result.service_end) notify_end = decl - 1;
                if (data[1] == 7) switch (read16(data[offset + 5 ..])) {
                    0xfff1 => {
                        if (data[offset + 2] & 0x0e != 0x0e) return error.Unsupported;
                        result.read_write = value;
                    },
                    0xfff2 => {
                        if (data[offset + 2] & 0x10 == 0) return error.Unsupported;
                        result.notify = value;
                    },
                    else => {},
                };
            }
        }
        if (result.read_write == 0 or result.notify == 0 or result.notify >= notify_end) return error.NotFound;
        var last_handle = result.notify;
        while (last_handle < notify_end) {
            const start = last_handle + 1;
            const response = try self.exchange(&.{ 4, @truncate(start), @truncate(start >> 8), @truncate(notify_end), @truncate(notify_end >> 8) }, .{ .previous_end = last_handle });
            const data = response.data();
            if (data[0] == 1) {
                if (data[4] != 0x0a) return error.AttError;
                break;
            }
            const width = discovery_entry_width(data[0], data[1]).?;
            var offset: usize = 2;
            while (offset < data.len) : (offset += width) {
                const handle = read16(data[offset..]);
                last_handle = handle;
                if (width == 4 and read16(data[offset + 2 ..]) == 0x2902) result.cccd = handle;
            }
            if (result.cccd != 0) break;
        }
        if (result.cccd == 0) return error.NotFound;
        return result;
    }
};

test {
    _ = gatt;
    _ = wire;
}

// Scripted controller responses with non-default peer handles. These fixtures
// exercise command/event interleaving, ACL credits and L2CAP fragmentation.
const Fixture = struct {
    const QueuedPacket = struct {
        packet: wire.Packet,
        needs_yield: bool,
    };

    queue: [8]QueuedPacket = undefined,
    head: usize = 0,
    len: usize = 0,
    commands: usize = 0,
    acl_step: usize = 0,
    reject_command: bool = false,
    // Send a credits-only NOP completion ahead of the next command's reply.
    nop_first: bool = false,
    capture_only: bool = false,
    capture_ack: bool = true,
    att_server: ?gatt.Server = null,
    scanning: bool = false,
    advertising: bool = false,
    advertising_type: ?u8 = null,
    delayed_response_ms: u32 = 0,
    delayed_smp_failure: bool = false,
    delayed_event: ?[]const u8 = null,
    delayed_followup: ?[]const u8 = null,
    captured: [31]u8 = undefined,
    captured_len: usize = 0,
    last_command: [258]u8 = undefined,
    last_command_len: usize = 0,
    disconnected_handles: [8]u16 = undefined,
    disconnections: usize = 0,
    encryption_status: ?u8 = null,
    crossing_auth_req: ?u8 = null,
    bond_security_request: bool = false,
    fragments: [32][31]u8 = undefined,
    fragment_lengths: [32]usize = @splat(0),
    fragment_count: usize = 0,
    clock_ms: u64 = 1000,
    now_advance_once: u32 = 0,
    defer_address_reply: bool = false,
    yielding_receives: usize = 0,
    // A test that must not spin sets this; an empty receive past it fails the test.
    empty_receive_budget: ?usize = null,
    last_yield_timeout: u32 = 0,
    last_receive_timeout: u32 = 0,
    receive_calls: usize = 0,
    delivered: usize = 0,
    packet_delay: u32 = 0,
    send_delay: u32 = 0,
    command_error: ?HCI_Transport.Error = null,
    acl_error: ?HCI_Transport.Error = null,
    receive_error: ?HCI_Transport.Error = null,
    receive_error_after: usize = 0,
    on_command: ?*const fn (*Fixture, []const u8) HCI_Transport.Error!bool = null,
    before_acl: ?*const fn (*Fixture, []const u8) HCI_Transport.Error!void = null,
    command_trace: [64]u16 = undefined,
    scan_address_type: u8 = 0,
    adv_address_type: u8 = 0,
    connection_address_type: u8 = 0,
    random_address: ?[6]u8 = null,

    fn transport(self: *Fixture) HCI_Transport {
        return .{ .ptr = self, .vtable = &.{
            .send_command_fn = send_command,
            .send_acl_fn = send_acl,
            .receive_fn = receive,
            .now_ms_fn = now_ms,
        } };
    }
    fn now_ms(context: *anyopaque) u64 {
        const self: *Fixture = @ptrCast(@alignCast(context));
        defer {
            self.clock_ms += self.now_advance_once;
            self.now_advance_once = 0;
        }
        return self.clock_ms;
    }
    fn enqueue(self: *Fixture, kind: wire.PacketKind, data: []const u8) HCI_Transport.Error!void {
        return self.enqueue_packet(kind, data, false);
    }
    fn enqueue_packet(self: *Fixture, kind: wire.PacketKind, data: []const u8, needs_yield: bool) HCI_Transport.Error!void {
        if (self.len == self.queue.len or data.len > 260) return error.ReceiveOverflow;
        const dest = &self.queue[(self.head + self.len) % self.queue.len];
        dest.* = .{
            .packet = .{ .kind = kind, .len = @intCast(data.len), .bytes = undefined },
            .needs_yield = needs_yield,
        };
        @memcpy(dest.packet.bytes[0..data.len], data);
        self.len += 1;
    }
    fn receive(context: *anyopaque, timeout_ms: u32) HCI_Transport.Error!wire.Packet {
        const self: *Fixture = @ptrCast(@alignCast(context));
        self.receive_calls += 1;
        self.last_receive_timeout = timeout_ms;
        if (self.delivered >= self.receive_error_after) {
            if (self.receive_error) |err| {
                self.receive_error = null;
                return err;
            }
        }
        if (self.len == 0) {
            if (self.empty_receive_budget) |*budget| {
                if (budget.* == 0) @panic("test host kept receiving from an empty transport");
                budget.* -= 1;
            }
            if (self.delayed_response_ms != 0) {
                const delay = @min(timeout_ms, self.delayed_response_ms);
                self.clock_ms += delay;
                self.delayed_response_ms -= delay;
                if (self.delayed_response_ms == 0) {
                    if (self.delayed_event) |event| {
                        try self.enqueue(.event, event);
                        if (self.delayed_followup) |followup| try self.enqueue(.event, followup);
                    } else if (self.delayed_smp_failure) {
                        try self.enqueue(.acl, &.{ 7, 0x20, 6, 0, 2, 0, 6, 0, 5, 8 });
                    } else try self.acl_response(&.{0x13}, false);
                    return receive(context, 0);
                }
                return error.Timeout;
            }
            self.clock_ms += timeout_ms;
            return error.Timeout;
        }
        const item = &self.queue[self.head];
        if (item.needs_yield) {
            // Time advances even if a busy receiver starves the event producer.
            self.clock_ms += 1;
            if (timeout_ms == 0) return error.Timeout;
            self.yielding_receives += 1;
            self.last_yield_timeout = timeout_ms;
        }
        self.head = (self.head + 1) % self.queue.len;
        self.len -= 1;
        self.delivered += 1;
        self.clock_ms += self.packet_delay;
        return item.packet;
    }
    fn send_command(context: *anyopaque, data: []const u8) HCI_Transport.Error!void {
        const self: *Fixture = @ptrCast(@alignCast(context));
        if (data.len < 3 or data.len != 3 + @as(usize, data[2])) return error.InvalidPacket;
        if (self.command_error) |err| {
            self.command_error = null;
            return err;
        }
        self.command_trace[self.commands] = read16(data);
        self.commands += 1;
        @memcpy(self.last_command[0..data.len], data);
        self.last_command_len = data.len;
        const opcode = read16(data);
        if (self.on_command) |hook| {
            if (try hook(self, data)) return;
        }
        if (self.nop_first) {
            self.nop_first = false;
            try self.enqueue(.event, &.{ 0x0e, 3, 1, 0, 0 });
        }
        if (opcode == 0x1009) {
            try self.enqueue_packet(.event, &.{ 0x0e, 10, 1, 9, 0x10, 0, 1, 2, 3, 4, 5, 6 }, self.defer_address_reply);
            return;
        }
        if (opcode == 0x2019) {
            try self.enqueue(.event, &.{ 0x0f, 4, 0, 1, 0x19, 0x20 });
            if (self.crossing_auth_req) |auth_req| try self.enqueue(.acl, &.{ 7, 0x20, 6, 0, 2, 0, 6, 0, 0x0b, auth_req });
            if (self.encryption_status) |status| try self.enqueue(.event, &.{ 8, 4, status, 7, 0, if (status == 0) @as(u8, 1) else 0 });
            return;
        }
        if (opcode == 0x200d) {
            self.connection_address_type = data[15];
            if (!std.mem.eql(u8, data[3..7], &.{ 0x10, 0, 0x10, 0 }) or
                !std.mem.eql(u8, data[16..], &.{ 0x18, 0, 0x28, 0, 0, 0, 0, 1, 0, 0, 0, 0 })) return error.InvalidPacket;
            try self.enqueue(.event, &.{ 0x0f, 4, 0, 1, 0x0d, 0x20 });
            var complete = [21]u8{ 0x3e, 19, 1, 0, 7, 0, 0, 0, 1, 2, 3, 4, 5, 6, 24, 0, 0, 0, 0, 1, 0 };
            complete[7..14].* = data[8..15].*;
            try self.enqueue(.event, &complete);
        } else if (opcode == 0x0406) {
            self.disconnected_handles[self.disconnections] = read16(data[3..5]);
            self.disconnections += 1;
            try self.enqueue(.event, &.{ 0x0f, 4, 0, 1, 6, 4 });
            try self.enqueue(.event, &.{ 5, 4, 0, data[3], data[4], 0x16 });
        } else {
            const reject = self.reject_command or (opcode == 0x200b and self.scanning);
            if (!reject) switch (opcode) {
                0x2005 => self.random_address = data[3..9].*,
                0x2006 => {
                    self.advertising_type = data[7];
                    self.adv_address_type = data[8];
                },
                0x200b => self.scan_address_type = data[8],
                0x200c => self.scanning = data[3] == 1,
                0x200a => self.advertising = data[3] == 1,
                else => {},
            };
            var reply: [9]u8 = .{ 0x0e, 4, 1, data[0], data[1], if (reject) 0x0c else 0, 27, 0, 1 };
            const len: usize = if (opcode == 0x2002) 9 else 6;
            reply[1] = @intCast(len - 2);
            try self.enqueue(.event, reply[0..len]);
            if (opcode == 0x201a) {
                if (self.encryption_status) |status| try self.enqueue(.event, &.{ 8, 4, status, 7, 0, if (status == 0) @as(u8, 1) else 0 });
            }
            if (opcode == 0x200c and data[3] == 1) {
                try self.enqueue(.event, &.{ 0x3e, 21, 2, 1, 4, 0, 1, 2, 3, 4, 5, 6, 9, 8, 9, 'H', '2', '-', 'P', 'E', 'E', 'R', 0xc4 });
            }
        }
    }
    fn acl_response(self: *Fixture, pdu: []const u8, fragmented: bool) HCI_Transport.Error!void {
        var first: [31]u8 = undefined;
        first[0..4].* = .{ 7, 0x20, 0, 0 };
        write16(first[4..], @intCast(pdu.len));
        write16(first[6..], 4);
        const take: usize = if (fragmented) 2 else pdu.len;
        write16(first[2..], @intCast(take + 4));
        @memcpy(first[8..][0..take], pdu[0..take]);
        try self.enqueue(.acl, first[0 .. 8 + take]);
        if (fragmented) {
            var second: [31]u8 = undefined;
            second[0..4].* = .{ 7, 0x10, 0, 0 };
            write16(second[2..], @intCast(pdu.len - take));
            @memcpy(second[4..][0 .. pdu.len - take], pdu[take..]);
            try self.enqueue(.acl, second[0 .. 4 + pdu.len - take]);
        }
    }
    fn send_acl(context: *anyopaque, data: []const u8) HCI_Transport.Error!void {
        const self: *Fixture = @ptrCast(@alignCast(context));
        if (self.before_acl) |check| try check(self, data);
        if (self.acl_error) |err| {
            self.acl_error = null;
            return err;
        }
        defer self.clock_ms += self.send_delay;
        if (self.capture_only) {
            if (data.len > self.captured.len) return error.InvalidPacket;
            @memcpy(self.captured[0..data.len], data);
            self.captured_len = data.len;
            if (self.fragment_count < self.fragments.len) {
                @memcpy(self.fragments[self.fragment_count][0..data.len], data);
                self.fragment_lengths[self.fragment_count] = data.len;
                self.fragment_count += 1;
            }
            if (self.capture_ack) try self.enqueue(.event, &.{ 0x13, 5, 1, 7, 0, 1, 0 });
            if (self.bond_security_request and data.len == 10 and read16(data[6..8]) == 6 and data[8] == 0x0b)
                try self.enqueue(.event, &.{ 0x3e, 13, 5, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
            return;
        }
        if (self.att_server) |*server| {
            if (data.len < 8 or read16(data[6..8]) != 4) return error.InvalidPacket;
            var out: [gatt.mtu]u8 = undefined;
            const response = server.respond(data[8..], &out);
            try self.enqueue(.event, &.{ 0x13, 5, 1, 7, 0, 1, 0 });
            try self.acl_response(response, response.len > 2);
            return;
        }
        const requests = [_][]const u8{
            &.{ 0x10, 1, 0, 0xff, 0xff, 0, 0x28 },
            &.{ 8, 0x20, 0, 0x2f, 0, 3, 0x28 },
            &.{ 8, 0x26, 0, 0x2f, 0, 3, 0x28 },
            &.{ 4, 0x27, 0, 0x2f, 0 },
            &.{ 0x0a, 0x22, 0 },
        };
        const responses = [_][]const u8{
            &.{ 0x11, 6, 0x20, 0, 0x2f, 0, 0xf0, 0xff },
            &.{ 9, 7, 0x21, 0, 0x0e, 0x22, 0, 0xf1, 0xff, 0x25, 0, 0x10, 0x26, 0, 0xf2, 0xff },
            &.{ 1, 8, 0x26, 0, 0x0a },
            &.{ 5, 1, 0x27, 0, 1, 0x29, 0x28, 0, 2, 0x29 },
            &.{ 0x0b, 'O', 'K' },
        };
        if (self.acl_step >= requests.len or data.len < 8 or !std.mem.eql(u8, data[8..], requests[self.acl_step])) return error.InvalidPacket;
        if (read16(data) != 0x0007 or read16(data[2..]) != data.len - 4 or read16(data[4..]) != data.len - 8 or read16(data[6..]) != 4) return error.InvalidPacket;
        try self.enqueue(.event, &.{ 0x13, 5, 1, 7, 0, 1, 0 });
        if (self.acl_step == 4) try self.acl_response(&.{ 0x1b, 0x26, 0, 1, 2, 3, 4 }, false);
        try self.acl_response(responses[self.acl_step], true);
        self.acl_step += 1;
    }
};

test "peripheral handoff disables scanning and restarts advertising without opening ATT" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    try host.initialize();
    try host.advertise("MZ-SMP-TEST");
    host.server.?.permissions[gatt.value_handle - 1] = .encrypted;
    try host.scan(true);
    try std.testing.expect(fixture.scanning and fixture.advertising);
    try host.scan(false);
    try host.stop_advertising();
    try std.testing.expect(!fixture.scanning and !fixture.advertising);
    try host.set_advertising_name("MZ-SMP-READY");
    try std.testing.expectEqual(@as(u16, 0x2008), read16(&fixture.last_command));
    try std.testing.expectEqual(@as(u8, 9), fixture.last_command[12]); // complete local name
    try std.testing.expectEqualStrings("MZ-SMP-READY", fixture.last_command[13..25]);
    try std.testing.expectEqual(@as(?u8, 0x0f), host.server.?.permission_error(gatt.value_handle));
    try host.resume_advertising();
    try std.testing.expect(!fixture.scanning and fixture.advertising);
    try std.testing.expectEqual(@as(?u8, 0x0f), host.server.?.permission_error(gatt.value_handle));
    const commands = fixture.commands;
    try std.testing.expectError(error.InvalidName, host.set_advertising_name(""));
    try std.testing.expectError(error.InvalidName, host.set_advertising_name("this name is too long!"));
    try std.testing.expectEqual(commands, fixture.commands);
}

test "nonconnectable discovery hands off to protected connectable advertising" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    try host.initialize();
    try host.advertise_nonconnectable(&.{ 2, 1, 6 });
    try host.scan(true);
    try std.testing.expect(fixture.scanning and fixture.advertising);
    try std.testing.expectEqual(@as(?u8, 3), fixture.advertising_type); // ADV_NONCONN_IND
    try std.testing.expect(host.server == null);
    try host.scan(false);
    try host.stop_advertising();
    try std.testing.expect(!fixture.scanning and !fixture.advertising);
    try host.configure_security(UnusedCrypto.config);
    try host.configure_advertising("MZ-SMP-READY");
    try std.testing.expect(!fixture.advertising);
    try std.testing.expectEqual(@as(?u8, 0), fixture.advertising_type); // ADV_IND
    host.server.?.permissions[gatt.value_handle - 1] = .encrypted;
    try host.resume_advertising();
    try std.testing.expect(!fixture.scanning and fixture.advertising);
    try std.testing.expectEqual(@as(?u8, 0x0f), host.server.?.permission_error(gatt.value_handle));
}

test "protected read decodes the server's unencrypted refusal, then permits encryption" {
    var fixture: Fixture = .{ .att_server = try gatt.Server.init("secure") };
    fixture.att_server.?.permissions[gatt.value_handle - 1] = .encrypted;
    var host = Host.init(fixture.transport());
    try host.initialize();
    host.connection = 7;
    const Trace = struct {
        fn packet(h: *const Host, tx: bool, pdu: []const u8) void {
            // Exercise the diagnostic callback with the original wire bytes,
            // including the ATT error rather than its mapped Zig error.
            if (tx) {
                std.testing.expectEqualSlices(u8, &.{ 0x0a, 6, 0 }, pdu) catch @panic("bad ATT TX trace");
            } else if (pdu[0] == 1) {
                std.testing.expectEqualSlices(u8, &.{ 1, 0x0a, 6, 0, 0x0f }, pdu) catch @panic("bad ATT RX trace");
            } else {
                std.testing.expectEqualSlices(u8, &.{0x0b}, pdu) catch @panic("bad ATT RX trace");
            }
            std.testing.expect(h.connection != null) catch @panic("missing trace connection");
        }
    };
    host.on_att_packet = Trace.packet;
    var out: [20]u8 = undefined;
    try std.testing.expectError(error.AttError, host.read(gatt.value_handle, &out));
    try std.testing.expectEqual(@as(u8, 0x0f), host.last_att_error);
    try std.testing.expectEqual(@as(u8, 0), host.last_hci_status);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
    fixture.att_server.?.encrypted = true;
    try std.testing.expectEqual(@as(usize, 0), try host.read(gatt.value_handle, &out));
    try std.testing.expectEqual(@as(u8, 0), host.last_att_error);
    // Handle zero is refused unsent: the trace panics on any other request.
    try std.testing.expectError(error.InvalidParameters, host.read(0, &out));
    try std.testing.expectError(error.InvalidParameters, host.write(0, &.{1}, false));
    try std.testing.expectError(error.InvalidParameters, host.write(0, &.{1}, true));
    try host.event(&.{ 8, 4, 0x06, 7, 0, 0 });
    try std.testing.expectEqual(@as(?u8, 0x06), host.last_encryption_status);
    try std.testing.expectEqual(@as(?u8, 0), host.last_encryption_enabled);
    // Preserve a malformed packet's header before parsing fails.
    try fixture.enqueue(.acl, &.{ 7, 0x20, 9, 0, 5, 0, 4, 0 });
    try std.testing.expectError(error.InvalidPacket, host.poll(1));
    try std.testing.expectEqual(wire.PacketKind.acl, host.last_packet.?.kind);
    try std.testing.expectEqualSlices(u8, &.{ 7, 0x20, 5, 0, 1, 0, 4, 0 }, &host.last_packet.?.header);
}

test "host commands, named scan response, fragmented GATT and interleaved notification" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    try host.initialize();
    try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
    try host.connect_named("H2-PEER", 1000, .default);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
    const peer = try host.discover();
    try std.testing.expectEqual(Peer{ .service_start = 0x20, .service_end = 0x2f, .read_write = 0x22, .notify = 0x26, .cccd = 0x28 }, peer);
    host.peer_notify = peer.notify;
    var value: [20]u8 = undefined;
    const len = try host.read(peer.read_write, &value);
    try std.testing.expectEqualStrings("OK", value[0..len]);
    try std.testing.expectEqual(@as(u32, 1), host.notifications);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, host.notification[0..host.notification_len]);
    try std.testing.expectEqual(@as(usize, 5), fixture.acl_step);
    try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
}
test "a NOP command completion only updates credits" {
    var fixture: Fixture = .{ .nop_first = true };
    var host = Host.init(fixture.transport());
    try host.initialize();
    try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
    try std.testing.expectEqual(@as(u8, 1), host.command_credits);
    // A different credit count shows the NOP's credits are taken.
    try host.event(&.{ 0x0e, 3, 3, 0, 0 });
    try std.testing.expectEqual(@as(u8, 3), host.command_credits);
    try std.testing.expect(host.command_slot == .free);
    try host.event(&.{ 0x0f, 4, 0, 2, 0, 0 });
    try std.testing.expectEqual(@as(u8, 2), host.command_credits);
    try std.testing.expect(host.command_slot == .free);
}
test "host rejects invalid completions and fails bounded waits" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    try host.initialize();
    host.connection = 7;
    try std.testing.expectError(error.InvalidPacket, host.event(&.{ 0x13, 5, 1, 7, 0, 1, 0 }));
    try std.testing.expectError(error.InvalidPacket, host.acl(&.{ 7, 0x10, 1, 0, 1 }));
    try std.testing.expectError(error.Busy, host.connect_named("other", 1000, .default));
    host.connection = null;
    try std.testing.expectError(error.Timeout, host.connect_named("other", 1000, .default));
    const before = fixture.clock_ms;
    try std.testing.expectError(error.Timeout, host.connect_named("other", 5000, .default));
    try std.testing.expectEqual(before + 5000, fixture.clock_ms);
    fixture.reject_command = true;
    try std.testing.expectError(error.CommandFailed, host.scan(false));
    try std.testing.expectEqual(@as(u8, 0x0c), host.last_hci_status);
}

test "peripheral answers CCCD writes, ticks a counter and clears subscription on disconnect" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = Host.init(fixture.transport());
    try host.initialize();
    try host.advertise("MZ-C6");
    host.connection = 7;
    try fixture.acl_response(&.{ 0x12, 9, 0, 1, 0 }, false);
    try host.poll(1);
    try std.testing.expect(host.server.?.subscribed);
    try std.testing.expectEqualSlices(u8, &.{0x13}, fixture.captured[8..fixture.captured_len]);
    try host.poll(1); // Number Of Completed Packets restores the single credit.
    host.last_notify_ms = 0;
    try host.tick();
    try host.poll(1);
    try std.testing.expectEqualSlices(u8, &.{ 0x1b, 8, 0, 1, 0, 0, 0 }, fixture.captured[8..fixture.captured_len]);
    try host.event(&.{ 5, 4, 0, 7, 0, 0x13 });
    try std.testing.expect(!host.server.?.subscribed);
    try host.resume_advertising();
}
test "notify sends one counter notification per call only while subscribed" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = Host.init(fixture.transport());
    try host.initialize();
    try host.advertise("MZ-C6");
    try std.testing.expect(!try host.notify());
    host.connection = 7;
    // Unsubscribed with no ACL credit: false at once, without a credit wait.
    const credits = host.acl_credits;
    host.acl_credits = 0;
    const clock = fixture.clock_ms;
    try std.testing.expect(!try host.notify());
    try std.testing.expectEqual(clock, fixture.clock_ms);
    host.acl_credits = credits;
    try std.testing.expect(!try host.notify());
    try fixture.acl_response(&.{ 0x12, 9, 0, 1, 0 }, false);
    try host.poll(1);
    try host.poll(1); // Number Of Completed Packets restores the single credit.
    try std.testing.expect(try host.notify());
    try std.testing.expectEqualSlices(u8, &.{ 0x1b, 8, 0, 1, 0, 0, 0 }, fixture.captured[8..fixture.captured_len]);
    // The second call waits for the credit the first notification consumed.
    try std.testing.expect(try host.notify());
    try std.testing.expectEqualSlices(u8, &.{ 0x1b, 8, 0, 2, 0, 0, 0 }, fixture.captured[8..fixture.captured_len]);
}
test "notify and tick send the app's FFF2 value" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = Host.init(fixture.transport());
    try host.initialize();
    try host.advertise("MZ-C6");
    host.connection = 7;
    host.server.?.subscribed = true;
    try host.server.?.set_notify_value(&.{ 0xa1, 0xb2 });
    try std.testing.expect(try host.notify());
    try std.testing.expectEqualSlices(u8, &.{ 0x1b, 8, 0, 0xa1, 0xb2 }, fixture.captured[8..fixture.captured_len]);
    try host.poll(1); // Number Of Completed Packets restores the single credit.
    try host.server.?.set_notify_value(&.{0xc3});
    fixture.clock_ms += 1000;
    try host.tick();
    try std.testing.expectEqualSlices(u8, &.{ 0x1b, 8, 0, 0xc3 }, fixture.captured[8..fixture.captured_len]);
}
test "notify applies the notified attribute's permission like tick" {
    for ([_]gatt.Permission{ .encrypted, .authenticated }) |permission| {
        var fixture: Fixture = .{ .capture_only = true };
        var host = Host.init(fixture.transport());
        host.connection = 7;
        host.acl_capacity = 1;
        host.acl_credits = 1;
        host.server = try gatt.Server.init("secure");
        host.server.?.subscribed = true;
        host.server.?.permissions[gatt.notify_handle - 1] = permission;
        // Unencrypted link: withheld before anything is queued.
        try std.testing.expect(!try host.notify());
        try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
        host.security = smp.Session.init(UnusedCrypto.config, false, @splat(0), test_bond.peer);
        var bond = test_bond;
        bond.authenticated = false;
        try std.testing.expect(host.security.?.restore(bond));
        try host.security.?.encryption_changed(true, 0);
        host.sync_server();
        // An unauthenticated key meets .encrypted only.
        try std.testing.expectEqual(permission == .encrypted, try host.notify());
        try std.testing.expectEqual(@as(usize, if (permission == .encrypted) 1 else 0), fixture.fragment_count);
        if (permission == .authenticated) {
            host.security.?.authenticated = true;
            host.sync_server();
            try std.testing.expect(try host.notify());
            try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
        }
        try std.testing.expectEqual(@as(u8, 0x1b), fixture.captured[8]);
        // Encryption lost during the credit wait: checked after the wait, so
        // the notification is never queued and is reported unsent.
        try host.poll(1); // the fixture's credit for the sent notification
        host.acl_credits = 0;
        try fixture.enqueue(.event, &.{ 8, 4, 0, 7, 0, 0 });
        try fixture.enqueue(.event, &.{ 0x13, 5, 1, 7, 0, 1, 0 });
        try std.testing.expect(!try host.notify());
        try std.testing.expectEqual(@as(u4, 0), host.tx_count);
        try host.poll(1);
        try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
        try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    }
}
test "client write command is response-free and subscribe uses the discovered CCCD" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = Host.init(fixture.transport());
    try host.initialize();
    host.connection = 7;
    try host.write(0x22, "C6", true);
    try std.testing.expectEqualSlices(u8, &.{ 0x52, 0x22, 0, 'C', '6' }, fixture.captured[8..fixture.captured_len]);
    try host.poll(1);
    try fixture.acl_response(&.{0x13}, false);
    try host.subscribe(.{ .service_start = 0x20, .service_end = 0x2f, .notify = 0x26, .cccd = 0x28 });
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x28, 0, 1, 0 }, fixture.captured[8..fixture.captured_len]);
    try std.testing.expectEqual(@as(u16, 0x26), host.peer_notify);
    host.notifications = 1;
    while (host.tx_room(false)) try host.queue_frame(4, &.{ 0x52, 0x22, 0, 'x' }, .{}, false, 0);
    try std.testing.expectError(error.NoBuffer, host.subscribe(.{ .service_start = 4, .service_end = 9, .notify = 8, .cccd = 9 }));
    try std.testing.expectEqual(@as(u16, 0x26), host.peer_notify);
    try std.testing.expectEqual(@as(u32, 1), host.notifications);
}

test "a write response after two seconds still completes the ATT transaction" {
    var fixture: Fixture = .{ .capture_only = true, .delayed_response_ms = 3000 };
    var host = Host.init(fixture.transport());
    try host.initialize();
    host.connection = 7;
    const before = fixture.clock_ms;
    try host.write(0x22, "C6", false);
    try std.testing.expectEqual(before + 3000, fixture.clock_ms);
    try std.testing.expect(!host.att_timed_out);
}

test "ATT timeout forbids bearer reuse and late responses but allows disconnect" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = Host.init(fixture.transport());
    try host.initialize();
    host.connection = 7;
    const before = fixture.clock_ms;
    try std.testing.expectError(error.Timeout, host.write(0x22, "C6", false));
    try std.testing.expectEqual(before + 30_000, fixture.clock_ms);
    try fixture.acl_response(&.{0x13}, false);
    try std.testing.expectError(error.InvalidPacket, host.poll(1)); // A late response is unexpected.
    try std.testing.expectError(error.Timeout, host.write(0x22, "again", false));
    try std.testing.expectError(error.Timeout, host.write(0x22, "command", true));
    try host.disconnect();
    try std.testing.expectEqual(@as(?u16, null), host.connection);
    // Only a fresh connection makes ATT usable again.
    try host.connect_named("H2-PEER", 1000, .default);
    try std.testing.expect(!host.att_timed_out);
    try std.testing.expectEqual(@as(u32, 2560), host.supervision_timeout_ms);
    try host.event(&.{ 0x3e, 10, 3, 0, 7, 0, 40, 0, 0, 0, 0xf4, 1 });
    try std.testing.expectEqual(@as(u32, 5000), host.supervision_timeout_ms);
}

const UnusedCrypto = struct {
    var context: u8 = 0;
    fn random(_: *anyopaque, _: []u8) SMP_Crypto.Error!void {
        return error.CryptoFailed;
    }
    fn encrypt(_: *anyopaque, _: *const [16]u8, _: *const [16]u8) SMP_Crypto.Error![16]u8 {
        return error.CryptoFailed;
    }
    fn start(_: *anyopaque, _: SMP_Crypto.Job) SMP_Crypto.Error!void {
        return error.CryptoFailed;
    }
    fn step(_: *anyopaque) SMP_Crypto.Error!?SMP_Crypto.Result {
        unreachable;
    }
    fn cancel(_: *anyopaque) void {
        unreachable;
    }
    const config: smp.Config = .{ .crypto = .{ .ptr = &context, .vtable = &.{
        .random_fn = random,
        .encrypt_fn = encrypt,
        .start_fn = start,
        .step_fn = step,
        .cancel_fn = cancel,
    } } };
};
const test_bond: smp.bonds.Bond = .{
    .peer = .{ 0, 6, 5, 4, 3, 2, 1 },
    .identity = .{ 0, 6, 5, 4, 3, 2, 1 },
    .ltk = smp.crypto.hex("0123456789abcdef0123456789abcdef"),
    .authenticated = true,
};
test "host: an LTK request with non-zero Rand or EDIV gets a negative reply" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.security = smp.Session.init(UnusedCrypto.config, false, @splat(0), test_bond.peer);
    try std.testing.expect(host.security.?.restore(test_bond));
    const ltk_event = [_]u8{ 0x3e, 13, 5, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try host.event(&ltk_event);
    try host.service_security();
    if (fixture.len != 0) try host.poll(1);
    try std.testing.expectEqual(@as(u16, 0x201a), read16(&fixture.last_command));
    try std.testing.expectEqualSlices(u8, &smp.crypto.reverse(16, test_bond.ltk), fixture.last_command[5..21]);
    var invalid = ltk_event;
    invalid[5] = 1;
    try host.event(&invalid);
    try host.service_security();
    if (fixture.len != 0) try host.poll(1);
    try std.testing.expectEqual(@as(u16, 0x201b), read16(&fixture.last_command));
    invalid = ltk_event;
    invalid[13] = 1;
    try host.event(&invalid);
    try host.service_security();
    if (fixture.len != 0) try host.poll(1);
    try std.testing.expectEqual(@as(u32, 2), host.negative_ltk_replies);
    invalid = ltk_event;
    invalid[3] = 8;
    const commands = fixture.commands;
    try host.event(&invalid);
    try host.service_security();
    if (fixture.len != 0) try host.poll(1);
    try std.testing.expectEqual(commands, fixture.commands);
    host.security = null;
    try host.event(&ltk_event);
    try host.service_security();
    if (fixture.len != 0) try host.poll(1);
    try std.testing.expectEqual(@as(u32, 3), host.negative_ltk_replies);
}
test "stored LTK reencrypts without SMP; encryption refresh failure revokes ATT access" {
    var fixture: Fixture = .{ .encryption_status = 0 };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.server = try gatt.Server.init("secure");
    host.server.?.permissions[gatt.value_handle - 1] = .authenticated;
    host.security = smp.Session.init(UnusedCrypto.config, true, @splat(0), test_bond.peer);
    _ = host.security.?.restore(test_bond);
    try host.secure();
    try std.testing.expectEqual(@as(u16, 0x2019), read16(&fixture.last_command));
    try std.testing.expectEqualSlices(u8, &(@as([10]u8, @splat(0))), fixture.last_command[5..15]);
    try std.testing.expectEqualSlices(u8, &smp.crypto.reverse(16, test_bond.ltk), fixture.last_command[15..31]);
    try std.testing.expectEqual(@as(u32, 0), host.security.?.pairing_count);
    try std.testing.expectEqual(@as(?u8, null), host.server.?.permission_error(gatt.value_handle));
    try host.event(&.{ 0x30, 3, 0, 7, 0 });
    try std.testing.expect(host.server.?.encrypted);
    try host.event(&.{ 0x30, 3, 6, 7, 0 });
    try std.testing.expect(!host.server.?.encrypted and !host.server.?.authenticated);
    try std.testing.expectEqual(@as(?u8, 5), host.server.?.permission_error(gatt.value_handle));
    fixture.encryption_status = 6;
    host.security = smp.Session.init(UnusedCrypto.config, true, @splat(0), test_bond.peer);
    _ = host.security.?.restore(test_bond);
    try std.testing.expectError(error.SecurityFailed, host.secure());
}
test "bonded peripheral secure requests cached-key encryption and restores ATT access" {
    for ([_]bool{ false, true }) |authenticated| {
        var fixture: Fixture = .{ .capture_only = true, .bond_security_request = true, .encryption_status = 0 };
        var host = Host.init(fixture.transport());
        host.connection = 7;
        host.acl_capacity = 1;
        host.acl_credits = 1;
        host.server = try gatt.Server.init("secure");
        host.server.?.permissions[gatt.value_handle - 1] = .encrypted;
        host.security = smp.Session.init(UnusedCrypto.config, false, @splat(0), test_bond.peer);
        var saved = test_bond;
        saved.authenticated = authenticated;
        try std.testing.expect(host.security.?.restore(saved));
        try std.testing.expectEqual(@as(?u8, 0x0f), host.server.?.permission_error(gatt.value_handle));
        try host.secure();
        try std.testing.expectEqual(smp.State.complete, host.security.?.state);
        try std.testing.expect(host.security.?.encrypted and host.security.?.bonded);
        try std.testing.expectEqual(authenticated, host.security.?.authenticated);
        try std.testing.expectEqualSlices(u8, &saved.ltk, &host.security.?.derived.ltk);
        try std.testing.expectEqual(@as(u32, 0), host.security.?.pairing_count);
        try std.testing.expect(!host.security.?.save_bond);
        try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
        try std.testing.expectEqual(@as(u8, 0x0b), fixture.captured[8]);
        try std.testing.expectEqual(@as(u16, 0x201a), read16(&fixture.last_command));
        try std.testing.expectEqual(@as(?u8, null), host.server.?.permission_error(gatt.value_handle));
        host.server.?.permissions[gatt.value_handle - 1] = .authenticated;
        try std.testing.expectEqual(@as(?u8, if (authenticated) null else 5), host.server.?.permission_error(gatt.value_handle));
    }
}
test "65-byte SMP public key fragments with credits and LE continuation flags" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.acl_capacity = 1;
    host.acl_credits = 1;
    var payload: [65]u8 = @splat(0x5a);
    payload[0] = 0x0c;
    try host.send_fixed(6, &payload);
    try host.poll(1);
    try host.poll(1);
    try std.testing.expectEqual(@as(usize, 3), fixture.fragment_count);
    try std.testing.expectEqual(@as(u16, 7), read16(&fixture.fragments[0]));
    try std.testing.expectEqual(@as(u16, 0x1007), read16(&fixture.fragments[1]));
    try std.testing.expectEqual(@as(u16, 0x1007), read16(&fixture.fragments[2]));
    try std.testing.expectEqual(@as(u16, 65), read16(fixture.fragments[0][4..]));
    try std.testing.expectEqual(@as(u16, 6), read16(fixture.fragments[0][6..]));
    var reassembled: [69]u8 = undefined;
    var offset: usize = 0;
    for (0..3) |i| {
        const len = fixture.fragment_lengths[i] - 4;
        @memcpy(reassembled[offset..][0..len], fixture.fragments[i][4..][0..len]);
        offset += len;
    }
    try std.testing.expectEqualSlices(u8, &payload, reassembled[4..69]);
}

test "Security Request AuthReq controls cached bond reuse and authenticated upgrade" {
    for ([_]bool{ false, true }) |authenticated| {
        for ([_]u8{ 0x09, 0x0d }) |auth_req| {
            var fixture: Fixture = .{};
            var host = Host.init(fixture.transport());
            host.connection = 7;
            host.security = smp.Session.init(UnusedCrypto.config, true, @splat(0), test_bond.peer);
            var saved = test_bond;
            saved.authenticated = authenticated;
            try std.testing.expect(host.security.?.restore(saved));
            try host.acl(&.{ 7, 0x20, 6, 0, 2, 0, 6, 0, 0x0b, auth_req });
            const security = &host.security.?;
            if (auth_req & 4 != 0 and !authenticated) {
                try std.testing.expect(host.security_command == null);
                try std.testing.expectEqual(smp.State.response, security.state);
                try std.testing.expect(security.config.require_authenticated);
                try std.testing.expect(!security.bonded and !security.authenticated);
                try std.testing.expect(std.mem.allEqual(u8, &security.derived.ltk, 0));
                const request = security.pop().?;
                try std.testing.expectEqual(@as(u8, 1), request.bytes[0]);
                try std.testing.expectEqual(@as(u8, 4), request.bytes[3] & 4);
            } else {
                try std.testing.expect(host.security_command.?.request == .enable_encryption);
                try std.testing.expectEqual(smp.State.complete, security.state);
                try std.testing.expectEqualSlices(u8, &saved.ltk, &security.derived.ltk);
                try std.testing.expectEqual(@as(u3, 0), security.queued);
            }
        }
    }
}

test "central secure survives crossing Security Request before Encryption Change" {
    for ([_]bool{ false, true }) |authenticated| {
        var fixture: Fixture = .{ .encryption_status = 0, .crossing_auth_req = if (authenticated) 0x0d else 0x09 };
        var host = Host.init(fixture.transport());
        host.connection = 7;
        host.server = try gatt.Server.init("secure");
        host.server.?.permissions[gatt.value_handle - 1] = .encrypted;
        host.security = smp.Session.init(UnusedCrypto.config, true, @splat(0), test_bond.peer);
        var saved = test_bond;
        saved.authenticated = authenticated;
        try std.testing.expect(host.security.?.restore(saved));
        try host.secure();
        try std.testing.expectEqual(smp.State.complete, host.security.?.state);
        try std.testing.expect(host.security.?.encrypted and host.security.?.bonded);
        try std.testing.expectEqual(authenticated, host.security.?.authenticated);
        try std.testing.expectEqualSlices(u8, &saved.ltk, &host.security.?.derived.ltk);
        try std.testing.expectEqual(@as(u32, 0), host.security.?.pairing_count);
        try std.testing.expectEqual(@as(?u8, null), host.server.?.permission_error(gatt.value_handle));
        try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    }
}

test "address connection preserves selected wire address and exact address type" {
    for ([_]u8{ 0, 1 }) |address_type| {
        var fixture: Fixture = .{};
        var host = Host.init(fixture.transport());
        try host.initialize();
        const selected: Advertisement = .{ .event_type = 0, .address_type = address_type, .address = .{ 9, 8, 7, 6, 5, 4 }, .rssi = -25, .len = 0, .bytes = @splat(0) };
        try host.connect_address(selected, 1000, .default);
        try std.testing.expectEqual(@as(u16, 0x200d), read16(&fixture.last_command));
        try std.testing.expectEqual(address_type, fixture.last_command[8]);
        try std.testing.expectEqualSlices(u8, &selected.address, fixture.last_command[9..15]);
        try std.testing.expectEqual(@as(u8, 0), fixture.last_command[15]); // own public address
    }
}

const FailingStore = struct {
    fail_load: bool = false,
    loaded: ?smp.bonds.Bond = null,
    allow_save: bool = false,
    saves: u32 = 0,
    fail_remove: bool = false,
    aes_failure: bool = false,

    fn fail(self: *FailingStore, provider: SMP_Crypto) smp.bonds.Error!void {
        if (!self.aes_failure) return error.StorageFailed;
        _ = try provider.encrypt(&@as([16]u8, @splat(0)), &@as([16]u8, @splat(0)));
        return error.StorageFailed;
    }

    fn load(context: *anyopaque, _: smp.crypto.Address, provider: SMP_Crypto) smp.bonds.Error!?smp.bonds.Bond {
        const self: *FailingStore = @ptrCast(@alignCast(context));
        if (self.fail_load) try self.fail(provider);
        return self.loaded;
    }
    fn save(context: *anyopaque, _: smp.bonds.Bond, provider: SMP_Crypto) smp.bonds.Error!void {
        const self: *FailingStore = @ptrCast(@alignCast(context));
        self.saves += 1;
        if (!self.allow_save) try self.fail(provider);
    }
    fn remove(context: *anyopaque, _: smp.crypto.Address, provider: SMP_Crypto) smp.bonds.Error!void {
        const self: *FailingStore = @ptrCast(@alignCast(context));
        if (self.fail_remove) try self.fail(provider);
    }
    fn config(self: *FailingStore) smp.Config {
        var result = UnusedCrypto.config;
        result.store = .{ .context = self, .load_fn = load, .save_fn = save, .remove_fn = remove };
        return result;
    }
};
test "a failed bond save is reported once and never stalls packet processing" {
    for ([_]smp.bonds.Error{ error.StorageFailed, error.CryptoFailed }) |err| {
        var store: FailingStore = .{ .aes_failure = err == error.CryptoFailed };
        var fixture: Fixture = .{ .capture_only = true };
        var host = Host.init(fixture.transport());
        host.connection = 7;
        host.server = try gatt.Server.init("secure");
        host.security = smp.Session.init(store.config(), false, @splat(0), test_bond.peer);
        try std.testing.expect(host.security.?.restore(test_bond));
        try host.security.?.encryption_changed(true, 0);
        host.security.?.save_bond = true;
        try fixture.enqueue(.event, &.{ 0x11, 0 });
        try fixture.enqueue(.event, &.{ 5, 4, 0, 7, 0, 0x13 });
        try std.testing.expectError(err, host.poll(1));
        try std.testing.expectEqual(@as(u32, 1), store.saves);
        try std.testing.expect(host.server.?.encrypted and host.server.?.authenticated);
        try std.testing.expect(!host.security.?.bonded);
        try host.poll(1); // The queued disconnect is consumed on the next poll.
        try std.testing.expectEqual(@as(?u16, null), host.connection);
        try std.testing.expectEqual(@as(?u8, 0x13), host.disconnect_reason);
        try std.testing.expectEqual(@as(u32, 1), store.saves);
    }
}
test "an unreadable bond store fails the connection's pairing policy closed" {
    for ([_]smp.bonds.Error{ error.StorageFailed, error.CryptoFailed }) |err| {
        var store: FailingStore = .{ .fail_load = true, .aes_failure = err == error.CryptoFailed };
        var fixture: Fixture = .{ .capture_only = true };
        var host = Host.init(fixture.transport());
        try host.configure_security(store.config());
        host.server = try gatt.Server.init("secure");
        host.server.?.subscribed = true;
        // LE Connection Complete as peripheral (role 1) from a public address.
        try std.testing.expectError(err, host.event(&.{ 0x3e, 19, 1, 0, 7, 0, 1, 0, 1, 2, 3, 4, 5, 6, 24, 0, 0, 0, 0, 1, 0 }));
        try std.testing.expectEqual(@as(?u16, 7), host.connection);
        try std.testing.expect(!host.server.?.subscribed);
        const security = &host.security.?;
        try std.testing.expect(security.config.require_authenticated and !security.bonded);
        try fixture.enqueue(.event, &test_ltk);
        try host.poll(0);
        try host.poll(0);
        try std.testing.expectEqualSlices(u16, &.{0x201b}, fixture.command_trace[0..fixture.commands]);
        // A Just Works Pairing Request is refused rather than accepted in RAM.
        try host.acl(&.{ 7, 0x20, 11, 0, 7, 0, 6, 0, 1, 3, 0, 8, 16, 0, 0 });
        try std.testing.expectEqual(smp.State.failed, security.state);
        try std.testing.expectEqual(@as(?u8, 3), security.failure);
    }
}
test "a stale LTK Request does not hold back queued SMP PDUs" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.acl_capacity = 1;
    host.acl_credits = 1;
    host.security = smp.Session.init(UnusedCrypto.config, true, @splat(0), test_bond.peer);
    try host.security.?.start(0);
    try fixture.enqueue(.event, &.{ 0x3e, 13, 5, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    try host.poll(1);
    try host.service_security();
    try std.testing.expect(host.security_command == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    try std.testing.expectEqual(@as(u8, 1), fixture.captured[8]); // Pairing Request
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
}
test "ACL continuation diagnostics and sent SMP frames retain no payload bytes" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    try fixture.enqueue(.acl, &.{ 7, 0x10, 4, 0, 0xaa, 0xbb, 0xcc, 0xdd });
    try std.testing.expectError(error.InvalidPacket, host.poll(1));
    try std.testing.expect(host.last_packet == null);
    host.acl_capacity = 1;
    host.acl_credits = 1;
    const irk: smp.crypto.Key = @splat(0x5a);
    try host.send_fixed(6, &([1]u8{8} ++ irk));
    try host.send_fixed(6, &([1]u8{8} ++ irk));
    try host.poll(1);
    try host.poll(1);
    for (host.tx) |slot| try std.testing.expect(std.mem.indexOf(u8, &slot.bytes, &irk) == null);
}
test "encryption lost during an ACL credit wait drops queued identity keys" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    // One packet is still in the controller: no credit until it completes.
    host.acl_capacity = 1;
    host.acl_credits = 0;
    var config = UnusedCrypto.config;
    config.irk = @splat(0x5a);
    host.security = smp.Session.init(config, false, @splat(0), test_bond.peer);
    const security = &host.security.?;
    // A responder after both DHKey checks, owing its IRK and identity address.
    security.state = .encryption;
    security.request = .{ 1, 3, 0, 9, 16, 0, 2 };
    security.response = .{ 2, 3, 0, 9, 16, 0, 2 };
    security.deadline = fixture.clock_ms + 30_000;
    try fixture.enqueue(.event, &.{ 8, 4, 0, 7, 0, 1 }); // encryption on
    try fixture.enqueue(.event, &.{ 8, 4, 0, 7, 0, 0 }); // lost while waiting
    try fixture.enqueue(.event, &.{ 0x13, 5, 1, 7, 0, 1, 0 }); // credit returns
    try host.poll(1);
    try host.poll(1);
    try host.poll(1);
    try std.testing.expectEqual(smp.State.failed, security.state);
    try std.testing.expectEqual(@as(u3, 0), security.queued);
    try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    try std.testing.expectEqual(@as(u32, 0), host.withheld_protected);
    try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
}
/// ATT packets the host reported sending, for the diagnostics callback tests.
const TxTrace = struct {
    var count: usize = 0;
    var last: [gatt.mtu]u8 = undefined;
    var len: usize = 0;
    fn packet(_: *const Host, tx: bool, pdu: []const u8) void {
        if (!tx) return;
        count += 1;
        len = pdu.len;
        @memcpy(last[0..pdu.len], pdu);
    }
};
test "host: a protected response loses its encryption while queued and is answered with an error response" {
    // The link stays up in both cases: a failed encryption event, and an
    // Encryption Change the session does not expect (an old-key completion
    // racing a fresh pairing), which revokes encryption.
    const Loss = enum { failed, unexpected };
    for ([_]Loss{ .failed, .unexpected }) |loss| {
        for ([_]gatt.Permission{ .encrypted, .authenticated }) |permission| {
            var fixture: Fixture = .{ .capture_only = true };
            var host = Host.init(fixture.transport());
            host.connection = 7;
            host.acl_capacity = 1;
            host.acl_credits = 0;
            host.on_att_packet = TxTrace.packet;
            TxTrace.count = 0;
            host.server = try gatt.Server.init("secure");
            host.server.?.permissions[gatt.value_handle - 1] = permission;
            host.server.?.value_len = 2;
            host.server.?.value[0..2].* = .{ 0xa5, 0x5a };
            host.security = smp.Session.init(UnusedCrypto.config, false, @splat(0), test_bond.peer);
            var bond = test_bond;
            bond.authenticated = true;
            try std.testing.expect(host.security.?.restore(bond));
            try host.security.?.encryption_changed(true, 0);
            if (loss == .unexpected) {
                // A fresh pairing has retired the restored key.
                host.security.?.state = .public_key;
                host.security.?.bonded = false;
                host.security.?.deadline = fixture.clock_ms + 30_000;
            }
            host.sync_server();
            try fixture.acl_response(&.{ 0x0a, gatt.value_handle, 0 }, false);
            try fixture.enqueue(.event, &.{ 8, 4, 0, 7, 0, if (loss == .failed) 0 else 1 });
            try fixture.enqueue(.event, &.{ 0x13, 5, 1, 7, 0, 1, 0 });
            try host.poll(1);
            try host.poll(1);
            try host.poll(1);
            try std.testing.expect(!host.server.?.encrypted);
            try std.testing.expectEqual(@as(?u16, 7), host.connection);
            try std.testing.expectEqual(@as(u32, 1), host.withheld_protected);
            // The request is answered, so the peer's ATT bearer stays usable.
            const code: u8 = if (permission == .authenticated) 0x05 else 0x0f;
            const refusal = [_]u8{ 1, 0x0a, gatt.value_handle, 0, code };
            try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
            try std.testing.expectEqualSlices(u8, &(.{ 7, 0, 9, 0, 5, 0, 4, 0 } ++ refusal), fixture.captured[0..13]);
            try std.testing.expectEqual(@as(usize, 1), TxTrace.count);
            try std.testing.expectEqualSlices(u8, &refusal, TxTrace.last[0..TxTrace.len]);
            // An open attribute's response still goes out on the unencrypted link.
            try fixture.acl_response(&.{ 0x0a, 5, 0 }, false);
            try host.poll(1); // the credit for the Error Response
            try host.poll(1);
            try std.testing.expectEqual(@as(usize, 2), fixture.fragment_count);
            try std.testing.expectEqual(@as(u8, 0x0b), fixture.captured[8]);
        }
    }
}
test "host: a protected notification loses its encryption while queued and is dropped" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.acl_capacity = 1;
    host.acl_credits = 0;
    host.server = try gatt.Server.init("test");
    host.server.?.subscribed = true;
    host.on_att_packet = TxTrace.packet;
    TxTrace.count = 0;
    host.security = smp.Session.init(UnusedCrypto.config, false, @splat(0), test_bond.peer);
    try std.testing.expect(host.security.?.restore(test_bond));
    try host.security.?.encryption_changed(true, 0);
    try fixture.enqueue(.event, &.{ 8, 4, 0, 7, 0, 0 });
    try fixture.enqueue(.event, &.{ 0x13, 5, 1, 7, 0, 1, 0 });
    try host.queue_frame(4, &.{ 0x1b, gatt.notify_handle, 0, 1, 0, 0, 0 }, .{ .permission = .encrypted }, false, 0);
    try host.poll(1);
    try host.poll(1);
    try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    try std.testing.expectEqual(@as(u32, 1), host.withheld_protected);
    try std.testing.expectEqual(@as(usize, 0), TxTrace.count);
    try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
    // A protected frame longer than one fragment is refused when queued.
    try std.testing.expectError(error.Unsupported, host.queue_frame(6, &([1]u8{0x0c} ++ @as([64]u8, @splat(0))), .{ .permission = .encrypted }, false, 0));
}

test "host: poll runs one job step per pass and none in a nested poll" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 3 };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.acl_capacity = 1;
    host.acl_credits = 0;
    host.security = smp.Session.init(provider.config(), false, @splat(0), @splat(1));
    try host.security.?.receive(&.{ 1, 3, 0, 8, 16, 0, 0 }, fixture.clock_ms);

    // The first pass needs an ACL credit to send the queued Pairing Response.
    try fixture.enqueue(.event, &.{ 0x13, 5, 1, 7, 0, 1, 0 });
    try host.poll(10);
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    try std.testing.expectEqual(@as(u8, 2), fixture.captured[8]);
    try std.testing.expectEqual(@as(usize, 1), provider.steps);
    try std.testing.expectEqual(@as(u64, 1000), fixture.clock_ms);
    try std.testing.expectError(error.Timeout, host.poll(10));
    try std.testing.expectEqual(@as(usize, 2), provider.steps);
    try std.testing.expectEqual(@as(u64, 1000), fixture.clock_ms);
    try std.testing.expectError(error.Timeout, host.poll(10));
    try std.testing.expectEqual(@as(usize, 3), provider.steps);
    try std.testing.expectEqual(smp.State.public_key, host.security.?.state);
    try std.testing.expectEqual(@as(u64, 1010), fixture.clock_ms);
}

test "host: nested command credit and reply waits yield during an SMP job" {
    var fixture: Fixture = .{ .defer_address_reply = true };
    var provider: smp.TestCrypto = .{ .counter = 1 };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.security = smp.Session.init(provider.config(), true, @splat(0), @splat(1));
    try host.security.?.start(fixture.clock_ms);
    _ = host.security.?.pop().?;
    try host.security.?.receive(&.{ 2, 3, 0, 8, 16, 0, 0 }, fixture.clock_ms);
    try std.testing.expectEqual(smp.State.key_pair, host.security.?.state);

    host.command_credits = 0;
    try fixture.enqueue_packet(.event, &.{ 0x0e, 3, 1, 0, 0 }, true);
    const response = try host.command(0x1009, &.{});
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 6 }, response.bytes[0..response.len]);
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try std.testing.expectEqual(@as(usize, 2), fixture.yielding_receives);
    try std.testing.expectEqual(@as(u32, procedure_timeout_ms), fixture.last_yield_timeout);
    try std.testing.expectEqual(@as(usize, 0), provider.steps);
}

test "host: Pairing Response waits in the Session for a later credit" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 3 };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.acl_capacity = 1;
    host.security = smp.Session.init(provider.config(), false, @splat(0), @splat(1));
    try fixture.enqueue(.acl, &.{ 7, 0x20, 11, 0, 7, 0, 6, 0, 1, 3, 0, 8, 16, 0, 0 });
    try fixture.enqueue(.event, &.{ 0x13, 5, 1, 7, 0, 1, 0 });
    try host.poll(13);
    try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    try std.testing.expectEqual(@as(u8, 2), host.security.?.peek().?.bytes[0]);
    try std.testing.expectEqual(@as(usize, 0), provider.steps);
    try host.poll(13);
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    try std.testing.expectEqual(@as(u8, 2), fixture.captured[8]);
    try std.testing.expectEqual(@as(usize, 1), provider.steps);
}

test "smp: start_security is Busy while a job runs" {
    var fixture: Fixture = .{};
    var provider: smp.TestCrypto = .{ .counter = 1 };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.security = smp.Session.init(provider.config(), false, @splat(0), @splat(1));
    try host.security.?.receive(&.{ 1, 3, 0, 8, 16, 0, 0 }, fixture.clock_ms);
    try std.testing.expectEqual(smp.State.key_pair, host.security.?.state);
    try std.testing.expectError(error.Busy, host.start_security());
    try std.testing.expectError(error.Busy, host.configure_security(provider.config()));
    try host.security.?.step(host.smp_clock());
    const point = (try std.crypto.ecc.P256.basePoint.mul(@as([31]u8, @splat(0)) ++ [1]u8{2}, .big)).toUncompressedSec1();
    try host.security.?.receive(&([1]u8{0x0c} ++ smp.crypto.reverse(32, point[1..33].*) ++ smp.crypto.reverse(32, point[33..65].*)), fixture.clock_ms);
    try std.testing.expectEqual(smp.State.dhkey, host.security.?.state);
    try std.testing.expectError(error.Busy, host.start_security());
    try std.testing.expectError(error.Busy, host.configure_security(provider.config()));
    try std.testing.expectEqual(@as(usize, 1), provider.steps);
}

test "host: job starts during dispatch while a security reply stays in flight" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 3 };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.acl_capacity = 1;
    host.acl_credits = 1;
    host.security = smp.Session.init(provider.config(), false, @splat(0), @splat(1));
    host.security_command = .{ .epoch = host.connection_epoch, .request = .{ .ltk_reply = false } };
    try fixture.enqueue(.acl, &.{ 7, 0x20, 11, 0, 7, 0, 6, 0, 1, 3, 0, 8, 16, 0, 0 });
    try host.poll(150);
    try std.testing.expect(host.command_slot == .submitted);
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    try std.testing.expectEqual(smp.State.key_pair, host.security.?.state);
    try std.testing.expectEqual(@as(usize, 0), provider.steps);
    try host.poll(150);
    try std.testing.expectEqual(@as(u32, 0), fixture.last_receive_timeout);
    try std.testing.expectEqual(@as(usize, 1), provider.steps);
    try std.testing.expectEqual(@as(u32, 1), host.negative_ltk_replies);
}

test "host: secure keeps waiting after a job reply renews the SMP deadline" {
    var fixture: Fixture = .{
        .capture_only = true,
        .capture_ack = false,
        .delayed_response_ms = 2,
        .delayed_smp_failure = true,
    };
    var provider: smp.TestCrypto = .{
        .counter = 1,
        .steps_per_job = 2,
        .step_delay = .{ .clock = &fixture.clock_ms, .ms = 29_999 },
    };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.acl_capacity = 4;
    host.acl_credits = 4;
    host.security = smp.Session.init(provider.config(), true, @splat(0), @splat(1));
    try fixture.enqueue(.acl, &.{ 7, 0x20, 11, 0, 7, 0, 6, 0, 2, 3, 0, 8, 16, 0, 0 });

    // The first step leaves 1 ms on the old deadline. The second queues
    // Public Key, extending it. Pairing Failed arrives just beyond the old
    // deadline, after the host has sent all three Public Key fragments.
    try std.testing.expectError(error.SecurityFailed, host.secure());
    try std.testing.expectEqual(@as(usize, 2), provider.steps);
    try std.testing.expectEqual(@as(usize, 4), fixture.fragment_count);
    try std.testing.expectEqual(@as(u8, 0x0c), fixture.fragments[1][8]);
    try std.testing.expectEqual(@as(u64, 31_001), fixture.clock_ms);
    try std.testing.expectEqual(smp.State.failed, host.security.?.state);
}

test "host: credit after the SMP deadline fails with Timeout and sends nothing" {
    var fixture: Fixture = .{ .capture_only = true };
    var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 2 };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.acl_capacity = 1;
    host.security = smp.Session.init(provider.config(), false, @splat(0), @splat(1));
    try host.security.?.receive(&.{ 1, 3, 0, 8, 16, 0, 0 }, fixture.clock_ms);
    const deadline = host.security.?.deadline;
    fixture.clock_ms = deadline;
    try fixture.enqueue(.event, &.{ 0x13, 5, 1, 7, 0, 1, 0 });

    try host.poll(13);
    try std.testing.expectError(error.Timeout, host.start_security());
    try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    try std.testing.expectEqual(smp.State.timed_out, host.security.?.state);
    try std.testing.expectEqual(deadline, host.security.?.deadline);
    try std.testing.expectEqual(@as(usize, 1), provider.cancels);
}

test "host: an LTK Request waiting for command credit rejects an expired key" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.command_credits = 0;
    host.security = smp.Session.init(UnusedCrypto.config, false, @splat(0), test_bond.peer);
    host.security.?.state = .encryption;
    host.security.?.deadline = fixture.clock_ms + 1;
    host.security.?.derived.ltk = test_bond.ltk;
    host.security_command = .{ .epoch = host.connection_epoch, .request = .{ .ltk_reply = true } };
    try fixture.enqueue_packet(.event, &.{ 0x0e, 3, 1, 0, 0 }, true);

    try host.poll(1);
    try host.poll(1);
    try std.testing.expectEqual(@as(usize, 1), fixture.yielding_receives);
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try std.testing.expectEqualSlices(u8, &.{ 0x1b, 0x20, 2, 7, 0 }, fixture.last_command[0..fixture.last_command_len]);
    try std.testing.expectEqual(@as(u32, 1), host.negative_ltk_replies);
    try std.testing.expectEqual(smp.State.timed_out, host.security.?.state);
}

test "host: LE Enable Encryption does not submit a key that expires during its credit wait" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.command_credits = 0;
    host.security = smp.Session.init(UnusedCrypto.config, true, @splat(0), test_bond.peer);
    host.security.?.state = .encryption;
    host.security.?.deadline = fixture.clock_ms + 1;
    host.security.?.derived.ltk = test_bond.ltk;
    host.security.?.start_encryption = true;
    try fixture.enqueue_packet(.event, &.{ 0x0e, 3, 1, 0, 0 }, true);

    host.queue_encryption();
    try host.poll(1);
    try std.testing.expectError(error.SecurityFailed, host.poll(1));
    try std.testing.expectEqual(@as(usize, 1), fixture.yielding_receives);
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try std.testing.expectEqual(smp.State.timed_out, host.security.?.state);
}

test "host: SMP expiry before ATT dispatch refuses authenticated writes" {
    for ([_]u8{ 0x12, 0x52 }) |opcode| {
        for ([_]u8{ gatt.value_handle, gatt.cccd_handle }) |handle| {
            var fixture: Fixture = .{ .capture_only = true };
            var host = Host.init(fixture.transport());
            host.connection = 7;
            host.acl_capacity = 1;
            host.acl_credits = 1;
            host.server = try gatt.Server.init("secure");
            host.server.?.permissions[handle - 1] = .authenticated;
            host.server.?.value[0] = 0xa5;
            host.server.?.value_len = 1;
            host.security = smp.Session.init(UnusedCrypto.config, false, @splat(0), test_bond.peer);
            host.security.?.state = .distribution;
            host.security.?.deadline = fixture.clock_ms + 1;
            host.security.?.encrypted = true;
            host.security.?.authenticated = true;
            host.sync_server();
            try fixture.enqueue_packet(.acl, &.{ 7, 0x20, 9, 0, 5, 0, 4, 0, opcode, handle, 0, 1, 0 }, true);

            try host.poll(1);
            try std.testing.expectEqual(@as(usize, 1), fixture.yielding_receives);
            try std.testing.expectEqual(smp.State.timed_out, host.security.?.state);
            try std.testing.expect(host.server.?.encrypted and !host.server.?.authenticated);
            try std.testing.expectEqualSlices(u8, &.{0xa5}, host.server.?.value[0..host.server.?.value_len]);
            try std.testing.expect(!host.server.?.subscribed);
            if (opcode == 0x12) {
                try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
                try std.testing.expectEqualSlices(u8, &.{ 1, opcode, handle, 0, 0x05 }, fixture.captured[8..fixture.captured_len]);
            } else try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
        }
    }
}

test "host: a key command waiting for credit is discarded when the handle is reused" {
    for ([_]bool{ false, true }) |central| {
        var fixture: Fixture = .{};
        var host = Host.init(fixture.transport());
        host.connection = 7;
        host.command_credits = 0;
        host.security = smp.Session.init(UnusedCrypto.config, central, @splat(0), test_bond.peer);
        host.security.?.state = .encryption;
        host.security.?.deadline = fixture.clock_ms + 30_000;
        host.security.?.derived.ltk = test_bond.ltk;
        if (central) {
            host.security.?.start_encryption = true;
        } else host.security_command = .{ .epoch = host.connection_epoch, .request = .{ .ltk_reply = true } };
        try fixture.enqueue(.event, &.{ 5, 4, 0, 7, 0, 0x13 });
        try fixture.enqueue(.event, &.{ 0x3e, 19, 1, 0, 7, 0, 1, 0, 1, 2, 3, 4, 5, 6, 24, 0, 0, 0, 0, 1, 0 });
        try fixture.enqueue_packet(.event, &.{ 0x0e, 3, 1, 0, 0 }, true);

        host.queue_encryption();
        try host.poll(1);
        try host.poll(1);
        try host.poll(1);
        try std.testing.expectEqual(@as(?u16, 7), host.connection);
        try std.testing.expectEqual(@as(usize, 1), fixture.yielding_receives);
        try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    }
}

const test_peer: Advertisement = .{ .event_type = 0, .address_type = 0, .address = .{ 1, 2, 3, 4, 5, 6 }, .rssi = 0, .len = 0, .bytes = @splat(0) };
const test_link = [21]u8{ 0x3e, 19, 1, 0, 7, 0, 1, 0, 1, 2, 3, 4, 5, 6, 24, 0, 0, 0, 0, 1, 0 };
const test_disconnect = [_]u8{ 5, 4, 0, 7, 0, 0x13 };
const test_ltk = [_]u8{ 0x3e, 13, 5, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
const test_credit = [_]u8{ 0x13, 5, 1, 7, 0, 1, 0 };
const test_hardware_error = [_]u8{ 0x10, 1, 0xed };

test "host: connection parameters outside the spec are refused" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    const invalid = [_]ConnectionParameters{
        .{ .interval_min = 5, .interval_max = 40, .latency = 0, .supervision_timeout = 256 },
        .{ .interval_min = 6, .interval_max = 3201, .latency = 0, .supervision_timeout = 3200 },
        .{ .interval_min = 40, .interval_max = 39, .latency = 0, .supervision_timeout = 256 },
        .{ .interval_min = 6, .interval_max = 8, .latency = 500, .supervision_timeout = 3200 },
        .{ .interval_min = 6, .interval_max = 8, .latency = 0, .supervision_timeout = 9 },
        .{ .interval_min = 6, .interval_max = 8, .latency = 0, .supervision_timeout = 3201 },
        .{ .interval_min = 6, .interval_max = 8, .latency = 4, .supervision_timeout = 10 },
    };
    for (invalid) |parameters| {
        try std.testing.expectError(error.InvalidParameters, host.connect_address(test_peer, 100, parameters));
        try std.testing.expectError(error.InvalidParameters, host.connect_named("peer", 100, parameters));
    }
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try std.testing.expectEqual(@as(usize, 0), fixture.receive_calls);
}

test "host: default connection parameters are unchanged" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    try host.connect_address(test_peer, 100, .default);
    try std.testing.expectEqualSlices(u8, &.{ 0x18, 0, 0x28, 0, 0, 0, 0, 1, 0, 0, 0, 0 }, fixture.last_command[16..28]);
}

test "identity: random-static identity changes own-address fields and SMP inputs" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    const address: [6]u8 = .{ 1, 3, 5, 7, 9, 0xd0 };
    host.identity = .{ .random_static = address };
    try host.initialize();
    try std.testing.expectEqualSlices(u16, &.{ 0x0c03, 0x2005 }, fixture.command_trace[0..2]);
    try std.testing.expectEqual(address, fixture.random_address.?);
    try host.configure_security(UnusedCrypto.config);
    try host.configure_advertising("random");
    try host.connect_named("H2-PEER", 100, .default);
    try std.testing.expectEqual(@as(u8, 1), fixture.adv_address_type);
    try std.testing.expectEqual(@as(u8, 1), fixture.scan_address_type);
    try std.testing.expectEqual(@as(u8, 1), fixture.connection_address_type);
    try std.testing.expectEqual([1]u8{1} ++ smp.crypto.reverse(6, address), host.security.?.local);
    try std.testing.expectEqual([1]u8{0} ++ smp.crypto.reverse(6, test_peer.address), host.security.?.peer);
    try host.disconnect();
    try fixture.enqueue(.event, &test_link);
    try host.poll(1);
    try std.testing.expect(!host.security.?.central);
    try std.testing.expectEqual([1]u8{1} ++ smp.crypto.reverse(6, address), host.security.?.local);
}

test "host: an unexpected valid-length Command Complete restores a credit and changes nothing else" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    host.command_slot = .{ .submitted = .{ .opcode = 0x200c, .owner = .host, .deadline = 6000, .effect = .scan_off } };
    host.command_credits = 0;
    host.connection = 7;
    host.named_scan = .off_submitted;
    const slot = host.command_slot;
    const epoch = host.connection_epoch;
    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0xff, 0xff, 0 });
    try std.testing.expectError(error.InvalidPacket, host.poll(1));
    try std.testing.expectEqual(@as(u8, 1), host.command_credits);
    try std.testing.expectEqualDeep(slot, host.command_slot);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
    try std.testing.expectEqual(epoch, host.connection_epoch);
    try std.testing.expectEqual(Scan.off_submitted, host.named_scan);
    try std.testing.expect(host.last_packet == null and host.lost.count() == 0);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: every command complete and status sets the credits" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    try fixture.enqueue(.event, &.{ 0x0e, 3, 2, 0, 0 });
    try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 3, 0, 0 });
    try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 4, 9, 0x10 });
    try host.poll(1);
    try std.testing.expectEqual(@as(u8, 2), host.command_credits);
    try host.poll(1);
    try std.testing.expectEqual(@as(u8, 3), host.command_credits);
    try std.testing.expectError(error.InvalidPacket, host.poll(1));
    try std.testing.expectEqual(@as(u8, 4), host.command_credits);
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
}

test "host: no command is sent without a credit" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    host.command_credits = 0;
    try std.testing.expectError(error.Timeout, host.initialize());
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
}

fn failed_send(err: HCI_Transport.Error) !void {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false, .acl_error = err, .command_error = err };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.acl_capacity = 1;
    host.acl_credits = 1;
    try host.queue_frame(4, &.{ 0x52, 1, 0, 3 }, .{}, false, 0);
    const transient = err == error.Busy or err == error.Timeout;
    if (transient) {
        try std.testing.expect(!try host.send_command(0x200c, &.{ 0, 0 }, .foreground, .none));
        try host.flush();
    } else {
        try std.testing.expectError(err, host.send_command(0x200c, &.{ 0, 0 }, .foreground, .none));
        try std.testing.expectError(err, host.flush());
    }
    try std.testing.expectEqual(@as(u8, 1), host.command_credits);
    try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
    try std.testing.expect(host.command_slot == .free);
    try std.testing.expectEqual(@as(u4, 1), host.tx_count);
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    try host.flush();
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
}

fn unsupported_command(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
    _ = fixture;
    _ = data;
    return true;
}

const Reorder = enum(u16) {
    disconnect = 0x0406,
    cancel = 0x200e,
    encrypt = 0x2019,
    ltk = 0x201a,
    negative_ltk = 0x201b,
    advertise = 0x200a,

    fn hook(comptime kind: Reorder, comptime event_first: bool, comptime intervening: bool) *const fn (*Fixture, []const u8) HCI_Transport.Error!bool {
        return struct {
            fn send(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
                const opcode = read16(data);
                if (kind == .cancel and opcode == 0x200d) {
                    try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 1, 0x0d, 0x20 });
                    return true;
                }
                if (opcode != @backingInt(kind)) return false;
                var connection = test_link;
                if (kind == .cancel) connection[6] = 0;
                const explaining: []const u8 = switch (kind) {
                    .advertise, .cancel => &connection,
                    else => &test_disconnect,
                };
                if (event_first) try fixture.enqueue(.event, explaining);
                switch (kind) {
                    .disconnect, .encrypt => try fixture.enqueue(.event, &.{ 0x0f, 4, 2, 1, data[0], data[1] }),
                    else => try fixture.enqueue(.event, &.{ 0x0e, 4, 1, data[0], data[1], 0x0c }),
                }
                if (intervening) try fixture.enqueue(.event, &.{ 5, 1, 0 });
                if (!event_first) try fixture.enqueue(.event, explaining);
                return true;
            }
        }.send;
    }

    fn run(comptime kind: Reorder, comptime event_first: bool, comptime intervening: bool) !void {
        var fixture: Fixture = .{ .on_command = hook(kind, event_first, intervening) };
        var host = Host.init(fixture.transport());
        switch (kind) {
            .disconnect => {
                host.connection = 7;
                try host.disconnect();
                try std.testing.expectEqual(@as(?u16, null), host.connection);
            },
            .cancel => {
                try host.connect_address(test_peer, 1, .default);
                try std.testing.expectEqual(@as(?u16, 7), host.connection);
                try std.testing.expectEqualSlices(u16, &.{ 0x200d, 0x200e }, fixture.command_trace[0..fixture.commands]);
            },
            .advertise => {
                host.server = try gatt.Server.init("test");
                try std.testing.expectError(error.Busy, host.resume_advertising());
                try std.testing.expectEqual(@as(?u16, 7), host.connection);
            },
            .encrypt, .ltk, .negative_ltk => {
                host.connection = 7;
                if (kind != .negative_ltk) {
                    host.security = smp.Session.init(UnusedCrypto.config, kind == .encrypt, @splat(0), test_bond.peer);
                    try std.testing.expect(host.security.?.restore(test_bond));
                }
                if (kind == .encrypt) {
                    try host.start_security();
                } else {
                    try fixture.enqueue(.event, &test_ltk);
                    try host.poll(1);
                }
                try host.poll(1);
                if (event_first) try host.poll(1);
                try std.testing.expect(host.security_outcome == null);
                try std.testing.expectEqual(@as(?u16, null), host.connection);
            },
        }
        try std.testing.expect(host.command_slot == .free);
        const extra: usize = switch (kind) {
            .cancel, .ltk, .negative_ltk => 1,
            else => 0,
        };
        try std.testing.expectEqual(2 + extra + @as(usize, @intFromBool(intervening)), fixture.delivered);
    }
};

test "host: an intervening malformed packet does not end the drain" {
    inline for (std.enums.values(Reorder)) |member| try member.run(false, true);
}

test "host: Busy send errors restore command and ACL credits" {
    try failed_send(error.Busy);
}

test "host: Timeout send errors restore command and ACL credits" {
    try failed_send(error.Timeout);
}

test "host: TransportFailed send errors restore command and ACL credits" {
    try failed_send(error.TransportFailed);
}

test "host: ReceiveOverflow send errors restore command and ACL credits" {
    try failed_send(error.ReceiveOverflow);
}

test "host: InvalidPacket send errors restore command and ACL credits" {
    try failed_send(error.InvalidPacket);
}

test "host: NoBuffer send errors restore command and ACL credits" {
    try failed_send(error.NoBuffer);
}

test "host: NotEnabled send errors restore command and ACL credits" {
    try failed_send(error.NotEnabled);
}

test "host: drain before CommandFailed: Disconnect, event first" {
    try Reorder.disconnect.run(true, false);
}

test "host: drain before CommandFailed: Disconnect, status first" {
    try Reorder.disconnect.run(false, false);
}

test "host: drain before CommandFailed: LE Create Connection Cancel, event first" {
    try Reorder.cancel.run(true, false);
}

test "host: drain before CommandFailed: LE Create Connection Cancel, status first" {
    try Reorder.cancel.run(false, false);
}

test "host: drain before CommandFailed: LE Enable Encryption, event first" {
    try Reorder.encrypt.run(true, false);
}

test "host: drain before CommandFailed: LE Enable Encryption, status first" {
    try Reorder.encrypt.run(false, false);
}

test "host: drain before CommandFailed: LTK Request Reply, event first" {
    try Reorder.ltk.run(true, false);
}

test "host: drain before CommandFailed: LTK Request Reply, status first" {
    try Reorder.ltk.run(false, false);
}

test "host: drain before CommandFailed: LTK Request Negative Reply, event first" {
    try Reorder.negative_ltk.run(true, false);
}

test "host: drain before CommandFailed: LTK Request Negative Reply, status first" {
    try Reorder.negative_ltk.run(false, false);
}

test "host: drain before CommandFailed: Set Advertising Enable, event first" {
    try Reorder.advertise.run(true, false);
}

test "host: drain before CommandFailed: Set Advertising Enable, status first" {
    try Reorder.advertise.run(false, false);
}

fn init_bonded_host(fixture: *Fixture, central: bool) !Host {
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.central = central;
    host.security = smp.Session.init(UnusedCrypto.config, central, @splat(0), test_bond.peer);
    try std.testing.expect(host.security.?.restore(test_bond));
    return host;
}

test "host: start_security returns after one SMP pass, and secure equals start_security plus its wait" {
    var first: Fixture = .{ .encryption_status = 0 };
    var split = try init_bonded_host(&first, true);
    try split.start_security();
    try std.testing.expectEqual(@as(usize, 0), first.receive_calls);
    try std.testing.expectEqual(@as(usize, 1), first.commands);
    try std.testing.expectEqual(@as(u64, 1000), first.clock_ms);
    try std.testing.expect(split.command_slot == .submitted);
    try std.testing.expectError(error.Busy, split.start_security());
    try split.secure();

    var second: Fixture = .{ .encryption_status = 0 };
    var combined = try init_bonded_host(&second, true);
    try combined.secure();
    try std.testing.expectEqual(first.commands, second.commands);
    try std.testing.expectEqual(first.delivered, second.delivered);
    try std.testing.expectEqual(split.security.?.state, combined.security.?.state);
    try std.testing.expect(split.security.?.encrypted and combined.security.?.encrypted);
}

test "host: start_security returns without waiting on every path with zero credit" {
    for ([_]bool{ false, true }) |central| {
        for ([_]bool{ false, true }) |bonded| {
            var fixture: Fixture = .{};
            var host = try init_bonded_host(&fixture, central);
            if (!bonded) host.security.?.bonded = false;
            host.command_credits = 0;
            try host.start_security();
            try std.testing.expectEqual(@as(usize, 0), fixture.receive_calls);
            try std.testing.expectEqual(@as(usize, 0), fixture.commands);
            try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
            if (central and bonded)
                try std.testing.expect(host.security_command.?.request == .enable_encryption)
            else
                try std.testing.expectEqual(@as(u8, if (central) 1 else 0x0b), host.security.?.peek().?.bytes[0]);
        }
    }
}

fn pending_pairing(central: bool, fixture: *Fixture) !Host {
    var host = try init_bonded_host(fixture, central);
    host.security.?.bonded = false;
    host.acl_capacity = 1;
    return host;
}

test "host: a full SMP queue leaves either security start idle and retryable" {
    for ([_]bool{ false, true }) |central| {
        var fixture: Fixture = .{};
        var host = try pending_pairing(central, &fixture);
        const session = &host.security.?;
        const deadline = session.deadline;
        for (0..session.queue.len) |_| try session.receive(&.{0xff}, fixture.clock_ms);

        try std.testing.expectError(error.NoBuffer, host.start_security());
        try std.testing.expect(!session.active());
        try std.testing.expectEqual(deadline, session.deadline);
        try std.testing.expectEqual(session.queue.len, session.queued);

        try std.testing.expectEqual(@as(u8, 5), session.pop().?.bytes[0]);
        try host.start_security();
        try std.testing.expect(session.active());
        try std.testing.expectEqual(fixture.clock_ms + 30_000, session.deadline);
        try std.testing.expectEqual(@as(u8, if (central) 1 else 0x0b), session.queue[session.queued - 1].bytes[0]);
    }
}

test "host: zero ACL credit then credit on a later poll sends the request once" {
    var fixture: Fixture = .{ .capture_only = true };
    var host = try pending_pairing(true, &fixture);
    try host.start_security();
    try std.testing.expectEqual(@as(u3, 1), host.security.?.queued);
    try fixture.enqueue(.event, &test_credit);
    try host.poll(1);
    try host.poll(1); // ACL completion
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    try std.testing.expectEqual(@as(u8, 1), fixture.captured[8]);
    try std.testing.expectEqual(@as(u3, 0), host.security.?.queued);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: a transient send failure re-sends the request" {
    for ([_]HCI_Transport.Error{ error.Busy, error.Timeout }) |failure| {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false, .acl_error = failure };
        var host = try pending_pairing(false, &fixture);
        host.acl_credits = 1;
        try host.start_security();
        try std.testing.expectEqual(@as(u3, 1), host.security.?.queued);
        try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
        try std.testing.expectError(error.Timeout, host.poll(1));
        try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
        try std.testing.expectEqual(@as(u8, 0x0b), fixture.captured[8]);
    }
}

test "host: a locally started Pairing Request or Security Request queued behind a Pairing Failed is sent after it, across a credit wait and a transient send failure" {
    for ([_]bool{ false, true }) |central| {
        var fixture: Fixture = .{ .capture_only = true, .acl_error = error.Busy };
        var host = try pending_pairing(central, &fixture);
        try host.security.?.receive(&.{0xff}, fixture.clock_ms);
        try host.start_security();
        try std.testing.expectEqual(@as(u3, 2), host.security.?.queued);
        try fixture.enqueue(.event, &test_credit);
        try host.poll(1);
        try std.testing.expectEqual(@as(u3, 2), host.security.?.queued);
        try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
        try host.poll(1);
        try host.poll(1);
        try std.testing.expectEqual(@as(usize, 2), fixture.fragment_count);
        try std.testing.expectEqual(@as(u8, 5), fixture.fragments[0][8]);
        try std.testing.expectEqual(@as(u8, if (central) 1 else 0x0b), fixture.fragments[1][8]);
    }
}

fn pending_smp_final_fragment(fixture: *Fixture, fragmented: bool) !Host {
    var host = try pending_pairing(true, fixture);
    try host.start_security();
    if (fragmented) {
        host.security.?.queue[0] = .{ .len = 65, .bytes = @splat(0) };
        host.security.?.queue[0].bytes[0] = 0x0c;
        host.acl_credits = 2;
        try host.flush();
        try std.testing.expectEqual(@as(usize, 2), fixture.fragment_count);
        try std.testing.expectEqual(@as(usize, 54), host.tx_current.?.offset);
    }
    return host;
}

test "host: successful SMP final fragments renew from the post-return clock" {
    for ([_]bool{ false, true }) |fragmented| {
        for ([_]u32{ 1, 3 }) |return_delay| {
            var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
            var host = try pending_smp_final_fragment(&fixture, fragmented);
            const deadline = host.security.?.deadline;
            const sent = fixture.fragment_count;
            fixture.clock_ms = deadline - 2;
            fixture.send_delay = return_delay;
            host.acl_credits = 1;
            try std.testing.expectError(error.Timeout, host.poll(0));
            try std.testing.expectEqual(sent + 1, fixture.fragment_count);
            try std.testing.expectEqual(@as(u16, if (fragmented) 0x1007 else 7), read16(&fixture.fragments[sent]));
            try std.testing.expectEqual(deadline - 2 + return_delay, fixture.clock_ms);
            try std.testing.expectEqual(fixture.clock_ms + 30_000, host.security.?.deadline);
            try std.testing.expectEqual(smp.State.response, host.security.?.state);
            try std.testing.expect(host.tx_current == null);
        }
    }
}

test "host: SMP expiry immediately before the first fragment suppresses submission" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_smp_final_fragment(&fixture, false);
    const deadline = host.security.?.deadline;
    // The flush first sees the queued PDU before expiry.
    fixture.clock_ms = deadline - 1;
    fixture.now_advance_once = 1;
    host.acl_credits = 1;
    try host.flush();
    try std.testing.expectEqual(deadline, fixture.clock_ms);
    try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
    try std.testing.expectEqual(smp.State.timed_out, host.security.?.state);
    try std.testing.expectEqual(deadline, host.security.?.deadline);
    try std.testing.expect(host.tx_current == null and host.security.?.queued == 0);
}

fn deliver_fragments_to_peer(peer: *Host, fixture: *const Fixture, first: usize) !void {
    for (first..fixture.fragment_count) |index| {
        const fragment = fixture.fragments[index][0..fixture.fragment_lengths[index]];
        // A strict peer rejects a new ACL start while recombining a PDU.
        if (read16(fragment) >> 12 == 0) try std.testing.expectEqual(@as(usize, 0), peer.rx_len);
        try peer.acl(fragment);
    }
}

test "host: expired SMP and ATT sends finish reassembly before another ACL start" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_smp_final_fragment(&fixture, true);
    var peer = Host.init(fixture.transport());
    peer.connection = host.connection;
    peer.server = try gatt.Server.init("peer");
    try deliver_fragments_to_peer(&peer, &fixture, 0);
    try std.testing.expectEqual(@as(usize, 54), peer.rx_len);
    try std.testing.expectEqual(@as(usize, 69), peer.rx_expected);
    try std.testing.expectEqual(@as(u16, 6), read16(peer.rx[2..4]));

    const value = "fragmented";
    try host.send_fixed(4, &([3]u8{ 0x52, gatt.value_handle, 0 } ++ value.*));
    host.security.?.queue[0] = .{ .len = 2, .bytes = .{ 5, 5 } ++ @as([63]u8, @splat(0)) };
    host.security.?.queued = 1;
    fixture.clock_ms = host.security.?.deadline;
    host.acl_credits = 1;
    fixture.acl_error = error.Busy;
    try host.flush();
    try std.testing.expect(fixture.acl_error == null);
    try std.testing.expectEqual(@as(usize, 2), fixture.fragment_count);
    const state_while_waiting = host.security.?.state;

    try host.flush();
    try deliver_fragments_to_peer(&peer, &fixture, 2);
    try std.testing.expectEqual(smp.State.response, state_while_waiting);
    try std.testing.expectEqual(@as(usize, 0), peer.rx_len);
    try std.testing.expectEqual(@as(usize, 3), fixture.fragment_count);
    try std.testing.expectEqual(smp.State.timed_out, host.security.?.state);
    try std.testing.expectEqual(@as(u3, 0), host.security.?.queued);

    host.acl_packet_size = 12;
    host.acl_credits = 1;
    try host.flush();
    try deliver_fragments_to_peer(&peer, &fixture, 3);
    try std.testing.expectEqual(@as(usize, 12), peer.rx_len);
    try std.testing.expectEqual(@as(u16, 4), read16(peer.rx[2..4]));
    host.att_timed_out = true;
    host.acl_credits = 1;
    try host.flush();
    try deliver_fragments_to_peer(&peer, &fixture, 4);
    try std.testing.expectEqual(@as(usize, 5), fixture.fragment_count);
    try std.testing.expectEqual(@as(usize, 0), peer.rx_len);
    try std.testing.expectEqualStrings(value, peer.server.?.value[0..peer.server.?.value_len]);
    try std.testing.expect(host.tx_current == null);
}

test "host: secure and start_security report an expired SMP continuation that stays blocked" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_smp_final_fragment(&fixture, true);
    fixture.clock_ms = host.security.?.deadline;
    host.acl_credits = 0;
    fixture.empty_receive_budget = 8;
    try std.testing.expectError(error.Timeout, host.secure());
    try std.testing.expectEqual(@as(usize, 54), host.tx_current.?.offset);
    try std.testing.expectError(error.Timeout, host.start_security());
    try std.testing.expectEqual(@as(usize, 54), host.tx_current.?.offset);

    // A later pass still finishes the started PDU, then the expiry takes effect.
    host.acl_credits = 1;
    try host.flush();
    try std.testing.expect(host.tx_current == null);
    try std.testing.expectEqual(smp.State.timed_out, host.security.?.state);
}

test "host: a frame's fragments stay contiguous across passes, Busy and Timeout" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_pairing(false, &fixture);
    host.acl_credits = 1;
    try host.send_fixed(6, &([1]u8{0x0c} ++ @as([64]u8, @splat(0x31))));
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expectEqual(@as(usize, 27), host.tx_current.?.offset);
    try host.start_security();
    try host.send_fixed(4, &.{0x13});
    for ([_]HCI_Transport.Error{ error.Busy, error.Timeout }) |err| {
        host.acl_credits = 1;
        fixture.acl_error = err;
        try std.testing.expectError(error.Timeout, host.poll(0));
        try std.testing.expectEqual(@as(usize, 27), host.tx_current.?.offset);
        try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
    }
    for (0..3) |_| {
        try fixture.enqueue(.event, &test_credit);
        // Previous retained credit is withheld by the fake until the next poll.
        host.acl_credits = 0;
        try host.poll(1);
    }
    try std.testing.expectEqual(@as(usize, 4), fixture.fragment_count);
    try std.testing.expectEqual(@as(u16, 7), read16(&fixture.fragments[0]));
    try std.testing.expectEqual(@as(u16, 0x1007), read16(&fixture.fragments[1]));
    try std.testing.expectEqual(@as(u16, 0x1007), read16(&fixture.fragments[2]));
    try std.testing.expectEqual(@as(u8, 0x0b), fixture.fragments[3][8]);
    try std.testing.expectEqual(@as(u4, 1), host.tx_count);
}

test "host: a full run of notifications still leaves room for an ATT response" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_pairing(false, &fixture);
    host.server = try gatt.Server.init("test");
    host.server.?.subscribed = true;
    for (0..host.tx.len) |_| {
        fixture.clock_ms += 1000;
        try host.tick();
    }
    try std.testing.expectEqual(@as(usize, host.tx.len - 1), host.tx_count);
    try fixture.acl_response(&.{ 0x0a, gatt.value_handle, 0 }, false);
    try host.poll(1);
    try std.testing.expectEqual(@as(usize, host.tx.len), host.tx_count);
    try std.testing.expectEqual(@as(u8, 0x0b), host.tx[host.tx_count - 1].bytes[4]);
}

test "host: queued notifications and indications require the current subscription at first fragment" {
    for ([_]bool{ false, true }) |periodic| {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
        var host = try pending_pairing(false, &fixture);
        host.server = try gatt.Server.init("test");
        try fixture.acl_response(&.{ 0x52, gatt.cccd_handle, 0, 1, 0 }, false);
        try host.poll(0);
        fixture.clock_ms += 1000;

        if (periodic) {
            try host.tick();
            try std.testing.expectEqual(@as(u4, 1), host.tx_count);
        }
        try fixture.acl_response(&.{ 0x12, gatt.cccd_handle, 0, 0, 0 }, false);
        try fixture.enqueue(.event, &test_credit);
        if (periodic) try host.poll(0) else try std.testing.expect(!try host.notify());
        try host.poll(0);

        try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
        try std.testing.expectEqual(@as(u8, 0x13), fixture.captured[8]);
        try std.testing.expectEqual(@as(u4, 0), host.tx_count);
    }

    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_pairing(false, &fixture);
    host.server = try gatt.Server.init("test");
    host.server.?.subscribed = true;
    // The server's notification subscription cannot authorize an indication.
    try host.queue_frame(4, &.{ 0x1d, gatt.notify_handle, 0, 'x' }, .{}, false, 0);
    try fixture.enqueue(.event, &test_credit);
    try host.poll(0);
    try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    try std.testing.expectEqual(@as(u4, 0), host.tx_count);
}

test "host: write without response waits for its frame and gives back-pressure" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_pairing(true, &fixture);
    try fixture.enqueue(.event, &test_credit);
    try host.write(1, "x", true);
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    try std.testing.expectEqualSlices(u8, &.{ 0x52, 1, 0, 'x' }, fixture.captured[8..fixture.captured_len]);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

fn wait_own_frame(host: *Host, notify: bool) !void {
    if (notify) {
        try std.testing.expect(try host.notify());
    } else try host.write(1, "x", true);
}

test "host: a notify or write past its deadline removes its queued frame" {
    for ([_]bool{ false, true }) |notify| {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
        var host = try pending_pairing(false, &fixture);
        host.server = try gatt.Server.init("test");
        host.server.?.subscribed = true;
        try std.testing.expectError(error.Timeout, wait_own_frame(&host, notify));
        try std.testing.expectEqual(@as(u4, 0), host.tx_count);
        try fixture.enqueue(.event, &test_credit);
        try host.poll(1);
        try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    }
}

test "host: notify and write without response left by a fatal or local error remove their queued frame" {
    for ([_]bool{ false, true }) |notify| {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
        var host = try pending_pairing(false, &fixture);
        host.server = try gatt.Server.init("test");
        host.server.?.subscribed = true;
        try fixture.enqueue(.event, &test_hardware_error);
        try std.testing.expectError(error.HardwareError, wait_own_frame(&host, notify));
        var extra = test_link;
        for (0..3) |i| {
            extra[4] = @intCast(8 + i);
            try fixture.enqueue(.event, &extra);
        }
        host.command_credits = 0;
        try std.testing.expectError(error.NoBuffer, wait_own_frame(&host, notify));
        try std.testing.expectEqual(@as(usize, 4), fixture.delivered);
        try std.testing.expectEqual(@as(u4, 0), host.tx_count);
        try fixture.enqueue(.event, &test_credit);
        try host.poll(1);
        try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    }
}

test "host: an ATT exchange left early after its request went out times the bearer out and skips the late response" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_pairing(true, &fixture);
    host.acl_credits = 1;
    try fixture.enqueue(.event, &test_hardware_error);
    try std.testing.expectError(error.HardwareError, host.write(1, "x", false));
    try std.testing.expect(host.att_timed_out);
    try fixture.acl_response(&.{0x13}, false);
    try std.testing.expectError(error.InvalidPacket, host.poll(1));
    try std.testing.expectError(error.Timeout, host.write(1, "x", false));
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

const AttReplyTest = struct {
    const Operation = enum { read, write, subscribe, service, characteristic, descriptor };

    operation: Operation,
    valid: []const u8,
    malformed: []const []const u8,

    const cases = [_]AttReplyTest{
        .{
            .operation = .read,
            .valid = &.{ 0x0b, 'A' },
            .malformed = &.{
                &.{ 1, 0x0a, 2, 0, 0x02 }, // Error for a different handle.
                &.{ 1, 0x0a, 1, 0, 0x09 }, // Prepare Queue Full is for Prepare Write.
                &.{ 1, 0x0a, 1, 0 }, // Missing error code.
                &([1]u8{0x0b} ++ @as([gatt.mtu]u8, @splat(0))), // Exceeds the MTU.
            },
        },
        .{ .operation = .write, .valid = &.{0x13}, .malformed = &.{ &.{ 0x13, 0 }, &.{ 1, 0x12, 1, 0, 0x02 } } },
        .{ .operation = .subscribe, .valid = &.{0x13}, .malformed = &.{ &.{ 0x13, 0 }, &.{ 1, 0x12, peer.cccd, 0, 0x0a } } },
        .{
            .operation = .service,
            .valid = &service,
            .malformed = &.{
                &.{ 1, 0x10, 2, 0, 0x0a }, // Attribute Not Found must echo the start.
                &.{ 0x11, 7, 4, 0, 9, 0, 0xf0, 0xff, 0 }, // Invalid entry width.
                &.{ 0x11, 6, 4, 0, 9, 0, 0xf0 }, // Truncated UUID.
                &.{ 0x11, 6, 4, 0, 3, 0, 0xf0, 0xff }, // End before start.
                &(service ++ [_]u8{ 9, 0, 10, 0, 0, 0x18 }), // Overlapping groups.
            },
        },
        .{
            .operation = .characteristic,
            .valid = &characteristics,
            .malformed = &.{
                &.{ 1, 8, 5, 0, 0x0a },
                &.{ 9, 7, 5, 0, 0x0e, 6, 0, 0xf1 }, // Truncated UUID.
                &.{ 9, 7, 5, 0, 0x0e, 5, 0, 0xf1, 0xff }, // Value aliases declaration.
                &.{ 9, 7, 5, 0, 0x0e, 10, 0, 0xf1, 0xff }, // Value outside the service.
                &.{ 9, 7, 5, 0, 0x0e, 7, 0, 0xf1, 0xff, 7, 0, 0x10, 8, 0, 0xf2, 0xff }, // Overlapping characteristics.
            },
        },
        .{
            .operation = .descriptor,
            .valid = &.{ 5, 1, 9, 0, 2, 0x29 },
            .malformed = &.{
                &.{ 1, 4, 9, 0, 0x02 }, // Find Information does not read values.
                &.{ 5, 3, 9, 0, 2, 0x29 }, // Reserved format.
                &.{ 5, 1, 9, 0, 2 }, // Truncated UUID.
                &.{ 5, 1, 8, 0, 2, 0x29 }, // Handle precedes the requested range.
                &.{ 5, 1, 9, 0, 2, 0x29, 9, 0, 1, 0x29 }, // Duplicate handle.
            },
        },
    };
    const service = [_]u8{ 0x11, 6, 4, 0, 9, 0, 0xf0, 0xff };
    const characteristics = [_]u8{ 9, 7, 5, 0, 0x0e, 6, 0, 0xf1, 0xff, 7, 0, 0x10, 8, 0, 0xf2, 0xff };
    const peer: Peer = .{ .service_start = 4, .service_end = 9, .read_write = 6, .notify = 8, .cccd = 9 };

    fn fail_confirmation_after_reply(fixture: *Fixture, data: []const u8) HCI_Transport.Error!void {
        if (data.len != 9 or data[8] != 0x1e) return;
        if (fixture.len != 0) return error.Busy;
        fixture.before_acl = stop_discovery_on_next_page;
        return error.TransportFailed;
    }

    fn stop_discovery_on_next_page(fixture: *Fixture, data: []const u8) HCI_Transport.Error!void {
        if (data.len < 9 or (data[8] != 8 and data[8] != 0x10 and data[8] != 4)) return;
        fixture.before_acl = null;
        try fixture.acl_response(&.{ 1, data[8], 0, 0, 0x11 }, false);
    }

    fn run(operation: Operation, reply: []const u8, completes: bool, previous_page: ?[]const u8) !void {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false, .before_acl = fail_confirmation_after_reply };
        var host = try pending_pairing(true, &fixture);
        host.acl_capacity = 6;
        host.acl_credits = host.acl_capacity;
        if (operation == .characteristic or operation == .descriptor) {
            var service_page = service;
            if (operation == .descriptor and previous_page != null) service_page[4] = 11;
            try fixture.acl_response(&service_page, false);
        }
        if (operation == .descriptor) {
            try fixture.acl_response(&characteristics, false);
            try fixture.acl_response(&.{ 1, 8, 8, 0, 0x0a }, false);
        }
        if (previous_page) |page| try fixture.acl_response(page, false);
        try fixture.acl_response(&.{ 0x1d, 8, 0 }, false);
        try fixture.acl_response(reply, reply.len > gatt.mtu);

        var value: [1]u8 = undefined;
        const result: Error!void = switch (operation) {
            .read => if (host.read(1, &value)) |_| {} else |err| err,
            .write => host.write(1, "x", false),
            .subscribe => host.subscribe(peer),
            .service, .characteristic, .descriptor => if (host.discover()) |found| found: {
                try std.testing.expectEqual(peer.cccd + @as(u16, @intFromBool(previous_page != null)), found.cccd);
                break :found {};
            } else |err| err,
        };
        const next_page = completes and reply[0] != 1 and (operation == .service or operation == .characteristic);
        if (!completes) {
            try std.testing.expectError(error.TransportFailed, result);
        } else if (next_page or reply[0] == 1) {
            const expected = if (reply[0] == 1 and reply[4] == 0x0a) error.NotFound else error.AttError;
            try std.testing.expectError(expected, result);
        } else {
            try result;
            if (operation == .read) try std.testing.expectEqualStrings("A", &value);
        }
        try std.testing.expect(fixture.len == 0 and fixture.before_acl != fail_confirmation_after_reply);
        try std.testing.expectEqual(!completes, host.att_timed_out);
        try std.testing.expectEqual(if (next_page) @as(u8, 0x11) else if (completes and reply[0] == 1) reply[4] else 0, host.last_att_error);
        const sent = fixture.fragment_count;
        if (completes) {
            try fixture.enqueue(.event, &test_credit);
            try fixture.acl_response(&.{ 0x0b, 'B' }, false);
            try std.testing.expectEqual(@as(usize, 1), try host.read(1, &value));
            try std.testing.expectEqualStrings("B", &value);
            try std.testing.expectEqual(sent + @as(usize, if (next_page) 1 else 2), fixture.fragment_count);
            try std.testing.expectEqual(@as(u8, 0x1e), fixture.fragments[if (next_page) sent - 2 else sent][8]);
        } else {
            try std.testing.expectError(error.Timeout, host.read(1, &value));
            try std.testing.expectEqual(sent, fixture.fragment_count);
        }
    }
};

test "host: a recorded ATT reply keeps the bearer usable after a transport failure in the same pass" {
    for (AttReplyTest.cases) |case| try AttReplyTest.run(case.operation, case.valid, true, null);
    try AttReplyTest.run(.read, &.{ 1, 0x0a, 1, 0, 0x02 }, true, null);
}

test "host: a malformed ATT reply before a flush failure leaves the accepted request unanswered" {
    for (AttReplyTest.cases) |case| {
        for (case.malformed) |reply| try AttReplyTest.run(case.operation, reply, false, null);
    }
}

test "host: overlapping discovery pages do not complete an exchange before a flush failure" {
    const first_characteristic = &.{ 9, 7, 5, 0, 0x0e, 7, 0, 0xf1, 0xff };
    try AttReplyTest.run(.characteristic, &.{ 9, 7, 7, 0, 0x10, 8, 0, 0xf2, 0xff }, false, first_characteristic);
    try AttReplyTest.run(.characteristic, &.{ 9, 7, 8, 0, 0x10, 9, 0, 0xf2, 0xff }, true, first_characteristic);

    const first_service = &.{ 0x11, 6, 1, 0, 3, 0, 0, 0x18 };
    try AttReplyTest.run(.service, &.{ 0x11, 6, 3, 0, 9, 0, 0xf0, 0xff }, false, first_service);
    try AttReplyTest.run(.service, &AttReplyTest.service, true, first_service);

    const first_descriptor = &.{ 5, 1, 9, 0, 1, 0x29 };
    try AttReplyTest.run(.descriptor, &.{ 5, 1, 9, 0, 2, 0x29 }, false, first_descriptor);
    try AttReplyTest.run(.descriptor, &.{ 5, 1, 10, 0, 2, 0x29 }, true, first_descriptor);
}

test "host: only request-wide ATT errors with handle zero complete before a flush failure" {
    for ([_]u8{ 0x01, 0x02, 0x05, 0x08, 0x0c, 0x0f }) |code|
        try AttReplyTest.run(.read, &.{ 1, 0x0a, 0, 0, code }, false, null);
    try AttReplyTest.run(.write, &.{ 1, 0x12, 0, 0, 0x03 }, false, null);
    try AttReplyTest.run(.subscribe, &.{ 1, 0x12, 0, 0, 0x03 }, false, null);
    try AttReplyTest.run(.write, &.{ 1, 0x12, 1, 0, 0x03 }, true, null);
    try AttReplyTest.run(.subscribe, &.{ 1, 0x12, AttReplyTest.peer.cccd, 0, 0x03 }, true, null);
    try AttReplyTest.run(.service, &.{ 1, 0x10, 0, 0, 0x0a }, false, null);
    try AttReplyTest.run(.characteristic, &.{ 1, 8, 0, 0, 0x0a }, false, null);
    try AttReplyTest.run(.descriptor, &.{ 1, 4, 0, 0, 0x0a }, false, null);
    for ([_]u8{ 0x04, 0x0e, 0x11 }) |code|
        try AttReplyTest.run(.read, &.{ 1, 0x0a, 0, 0, code }, true, null);
    try AttReplyTest.run(.read, &.{ 1, 0x0a, 0, 0, 0x06 }, false, null);
    try AttReplyTest.run(.write, &.{ 1, 0x12, 0, 0, 0x06 }, true, null);
}

test "host: ATT error codes and handles match the request" {
    for ([_]u8{ 4, 8, 0x10 }) |request| {
        const range: AttHandleRange = .{ .first = 6, .last = 12, .previous_end = 5 };
        for ([_]u8{ 0x01, 0x0a }) |code| {
            try std.testing.expect(Host.valid_att_reply(request, range, &.{ 1, request, 6, 0, code }));
            try std.testing.expect(!Host.valid_att_reply(request, range, &.{ 1, request, 7, 0, code }));
        }
        try std.testing.expectEqual(request != 4, Host.valid_att_reply(request, range, &.{ 1, request, 7, 0, 0x05 }));
        try std.testing.expectEqual(request == 0x10, Host.valid_att_reply(request, range, &.{ 1, request, 6, 0, 0x10 }));
        try std.testing.expect(!Host.valid_att_reply(request, range, &.{ 1, request, 7, 0, 0x10 }));
    }
    const single: AttHandleRange = .{ .first = 6, .last = 6, .previous_end = 0 };
    try std.testing.expect(!Host.valid_att_reply(0x0a, single, &.{ 1, 0x0a, 6, 0, 0x09 }));
    try std.testing.expect(!Host.valid_att_reply(0x12, single, &.{ 1, 0x12, 6, 0, 0x02 }));
    try std.testing.expect(!Host.valid_att_reply(0x12, single, &.{ 1, 0x12, 6, 0, 0x06 }));
    try std.testing.expect(Host.valid_att_reply(0x12, single, &.{ 1, 0x12, 6, 0, 0x0d }));
}

test "host: ATT error responses enforce the code and handle table for each request" {
    const cases = [_]struct {
        opcode: u8,
        last: u8,
        request_wide: []const u8,
        first_only: []const u8,
        attribute: []const u8,
        application: bool = false,
    }{
        .{ .opcode = 4, .last = 12, .request_wide = &.{ 4, 0x0e, 0x11 }, .first_only = &.{ 1, 0x0a }, .attribute = &.{} },
        .{ .opcode = 8, .last = 12, .request_wide = &.{ 4, 6, 0x0e, 0x11 }, .first_only = &.{ 1, 0x0a }, .attribute = &.{ 2, 5, 8, 0x0c, 0x0f, 0x12 } },
        .{ .opcode = 0x0a, .last = 6, .request_wide = &.{ 4, 0x0e, 0x11 }, .first_only = &.{1}, .attribute = &.{ 2, 5, 8, 0x0c, 0x0f, 0x12, 0xfe, 0xff }, .application = true },
        .{ .opcode = 0x10, .last = 12, .request_wide = &.{ 4, 6, 0x0e, 0x11 }, .first_only = &.{ 1, 0x0a, 0x10 }, .attribute = &.{ 2, 5, 8, 0x0c, 0x0f } },
        .{ .opcode = 0x12, .last = 6, .request_wide = &.{ 4, 6, 0x0e, 0x11 }, .first_only = &.{ 1, 3, 0x0d, 0x13, 0xfc, 0xfd }, .attribute = &.{ 5, 8, 0x0c, 0x0f, 0x12, 0xfe, 0xff }, .application = true },
    };
    for (cases) |case| {
        const handles: AttHandleRange = .{ .first = 6, .last = case.last, .previous_end = 5 };
        for (0..256) |value| {
            const code: u8 = @intCast(value);
            for ([_]u8{ 0, 5, 6, 7, case.last, case.last + 1 }) |handle| {
                const expected = (handle == 0 and std.mem.indexOfScalar(u8, case.request_wide, code) != null) or
                    (handle == handles.first and std.mem.indexOfScalar(u8, case.first_only, code) != null) or
                    (handles.contains(handle) and (std.mem.indexOfScalar(u8, case.attribute, code) != null or
                        (case.application and code >= 0x80 and code <= 0x9f)));
                try std.testing.expectEqual(expected, Host.valid_att_reply(case.opcode, handles, &.{ 1, case.opcode, handle, 0, code }));
            }
        }
    }
}

test "host: write and subscribe report Value Not Allowed and keep the bearer usable" {
    for ([_]AttReplyTest.Operation{ .write, .subscribe }, [_]u8{ 1, AttReplyTest.peer.cccd }) |operation, handle| {
        try AttReplyTest.run(operation, &.{ 1, 0x12, handle, 0, 0x13 }, true, null);
        try AttReplyTest.run(operation, &.{ 1, 0x12, handle + 1, 0, 0x13 }, false, null);
    }
}

test "host: a number of completed packets event with one bad entry changes no credit" {
    var fixture: Fixture = .{};
    var host = try pending_pairing(true, &fixture);
    for ([_][11]u8{
        .{ 0x13, 9, 2, 7, 0, 1, 0, 0, 0xf0, 0, 0 },
        .{ 0x13, 9, 2, 7, 0, 1, 0, 7, 0, 1, 0 },
    }) |packets| {
        try fixture.enqueue(.event, &packets);
        try std.testing.expectError(error.InvalidPacket, host.poll(1));
        try std.testing.expectEqual(@as(u16, 0), host.acl_credits);
    }
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: encryption change with a reserved value is skipped" {
    var fixture: Fixture = .{};
    var host = try init_bonded_host(&fixture, false);
    try fixture.enqueue(.event, &.{ 8, 4, 0, 7, 0, 2 });
    try std.testing.expectError(error.InvalidPacket, host.poll(1));
    try std.testing.expect(host.last_encryption_enabled == null);
    try std.testing.expect(host.security.?.bonded and !host.security.?.encrypted);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: hardware error of the wrong length is skipped" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    try fixture.enqueue(.event, &.{ 0x10, 0 });
    try std.testing.expectError(error.InvalidPacket, host.poll(0));
    try fixture.enqueue(.event, &test_hardware_error);
    try std.testing.expectError(error.HardwareError, host.poll(0));
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: a resolved identity link has no Session and start_security is Unsupported" {
    for ([_]u8{ 2, 3 }) |address_type| {
        var fixture: Fixture = .{};
        var host = Host.init(fixture.transport());
        try host.configure_security(UnusedCrypto.config);
        var complete: [33]u8 = @splat(0);
        complete[0..14].* = test_link[0..14].*;
        complete[1] = 31;
        complete[2] = 0x0a;
        complete[7] = address_type;
        complete[30] = 10;
        try fixture.enqueue(.event, &complete);
        try host.poll(1);
        try std.testing.expectEqual(@as(?u16, 7), host.connection);
        try std.testing.expect(host.security == null);
        try std.testing.expectError(error.Unsupported, host.start_security());
        try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
    }
}

test "host: connection complete with a reserved role, address type or handle changes no state" {
    for ([_]bool{ false, true }) |enhanced| {
        for ([_]usize{ 6, 7, 5 }) |invalid_index| {
            var fixture: Fixture = .{};
            var host = Host.init(fixture.transport());
            var complete: [33]u8 = @splat(0);
            complete[0..21].* = test_link;
            if (enhanced) {
                complete[1] = 31;
                complete[2] = 0x0a;
            }
            complete[invalid_index] = 0x0f;
            try fixture.enqueue(.event, complete[0 .. @as(usize, complete[1]) + 2]);
            try std.testing.expectError(error.InvalidPacket, host.poll(1));
            try std.testing.expect(host.connection == null and host.security == null and host.connection_status == null);
            try std.testing.expectEqual(@as(u32, 0), host.peripheral_connections);
            try std.testing.expectEqual(@as(usize, 0), host.untracked_count);
            try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
        }
    }
}

test "host: a full untracked list completes the event's other changes, counts a peripheral link, and returns NoBuffer" {
    var fixture: Fixture = .{};
    var host = try pending_pairing(true, &fixture);
    host.command_credits = 0;
    var extra = test_link;
    for (0..3) |i| {
        extra[4] = @intCast(8 + i);
        try fixture.enqueue(.event, &extra);
    }
    try host.poll(1);
    try host.poll(1);
    try std.testing.expectError(error.NoBuffer, host.poll(1));
    try std.testing.expectEqual(@as(u32, 3), host.peripheral_connections);
    try std.testing.expectEqualSlices(u16, &.{ 8, 9 }, host.untracked[0..host.untracked_count]);
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
}

test "host: a failed disconnection complete leaves the link and its operations" {
    var fixture: Fixture = .{};
    var host = try pending_pairing(true, &fixture);
    try host.start_security();
    var failed = test_disconnect;
    failed[2] = 2;
    try fixture.enqueue(.event, &failed);
    try host.poll(1);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
    try std.testing.expectEqual(@as(u3, 1), host.security.?.queued);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: disconnection restores ACL credits and drops only the link's frames" {
    var fixture: Fixture = .{};
    var host = try pending_pairing(false, &fixture);
    try host.start_security();
    try host.send_fixed(4, &.{0x13});
    host.named_scan = .off_owed;
    host.command_credits = 0;
    try fixture.enqueue(.event, &test_disconnect);
    try host.poll(1);
    try std.testing.expectEqual(host.acl_capacity, host.acl_credits);
    try std.testing.expect(host.security == null and host.connection == null and host.tx_count == 0);
    try std.testing.expectEqual(Scan.off_owed, host.named_scan);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: reset is sent past other lost opcodes and empties them" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    host.lost.set(Host.opcode_index(0x200c).?);
    try host.initialize();
    try std.testing.expectEqual(@as(u16, 0x0c03), fixture.command_trace[0]);
    try std.testing.expectEqual(@as(usize, 0), host.lost.count());
}

test "host: a lost command reply does not block reset or other opcodes" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = Host.init(fixture.transport());
    try std.testing.expectError(error.Timeout, host.scan(false));
    try std.testing.expect(host.opcode_lost(0x200c));
    try fixture.enqueue(.event, &.{ 0x0e, 3, 1, 0, 0 });
    fixture.on_command = null;
    _ = try host.command(0x1009, &.{});
    try std.testing.expect(host.opcode_lost(0x200c));
    try host.initialize();
    try std.testing.expect(!host.opcode_lost(0x200c));
}

test "host: a foreground command retried without a poll after its opcode was lost goes out once the late reply comes" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = Host.init(fixture.transport());
    try std.testing.expectError(error.Timeout, host.scan(false));
    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0c, 0x20, 0x0c });
    fixture.on_command = null;
    try host.scan(false);
    try std.testing.expectEqualSlices(u16, &.{ 0x200c, 0x200c }, fixture.command_trace[0..fixture.commands]);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

const reset_complete = [_]u8{ 0x0e, 4, 1, 3, 0x0c, 0 };
const nop = [_]u8{ 0x0e, 3, 1, 0, 0 };

test "host: reset with a lost reset waits, then is busy, and a stale reset reply never completes a new one" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = Host.init(fixture.transport());
    try std.testing.expectError(error.Timeout, host.initialize());
    try std.testing.expectError(error.Busy, host.initialize());
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try fixture.enqueue(.event, &reset_complete);
    fixture.on_command = null;
    try host.initialize();
    try std.testing.expectEqual(@as(u16, 0x0c01), fixture.command_trace[1]);
    try std.testing.expectEqual(@as(usize, 5), fixture.commands);
}

test "host: initialize meeting its lost reset's late reply continues its sequence and never returns ControllerReset" {
    var fixture: Fixture = .{};
    var host = try init_bonded_host(&fixture, false);
    host.lost.set(Host.opcode_index(0x0c03).?);
    try fixture.enqueue(.event, &reset_complete);
    try host.initialize();
    try std.testing.expect(host.connection == null and !host.controller_reset);
    try std.testing.expectEqual(@as(u16, 0x0c01), fixture.command_trace[0]);
    try std.testing.expectEqual(@as(usize, 5), fixture.delivered);
}

test "host: while a reset is in lost no command is sent, host work included, and a foreground command returns Busy at its deadline" {
    var fixture: Fixture = .{};
    var host = try init_bonded_host(&fixture, false);
    host.lost.set(Host.opcode_index(0x0c03).?);
    host.initiation = .{ .peer = test_peer, .host_owned = true, .phase = .{ .cancelling = false } };
    host.named_scan = .off_owed;
    host.untracked[0] = 8;
    host.untracked_count = 1;
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expect(host.initiation.?.phase == .orphaned);
    try std.testing.expect(host.named_scan == .off_owed);
    try std.testing.expectEqual(@as(usize, 0), host.untracked_count);
    const begin = fixture.clock_ms;
    try std.testing.expectError(error.Busy, host.scan(false));
    try std.testing.expectEqual(begin + procedure_timeout_ms, fixture.clock_ms);
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
}

test "host: a reset command complete with no reset in the slot or lost is skipped" {
    var fixture: Fixture = .{};
    var host = try init_bonded_host(&fixture, false);
    try fixture.enqueue(.event, &reset_complete);
    try std.testing.expectError(error.InvalidPacket, host.poll(1));
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
    try std.testing.expect(!host.controller_reset);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: a lost reset's late command complete with the slot free, and with each other slot phase, ends every operation and poll reports ControllerReset once" {
    const submitted: Submission = .{ .opcode = 0x201a, .owner = .{ .security = .{ .epoch = 0 } }, .deadline = 5000, .effect = .none };
    for ([_]CommandSlot{ .free, .{ .submitted = submitted }, .{ .replied = .{ .len = 1, .bytes = @splat(0) } } }) |slot| {
        var fixture: Fixture = .{};
        var host = try init_bonded_host(&fixture, false);
        host.lost.set(Host.opcode_index(0x0c03).?);
        host.command_slot = slot;
        host.command_credits = 0;
        host.security.?.save_bond = true;
        host.security_command = .{ .epoch = host.connection_epoch, .request = .{ .ltk_reply = true } };
        host.security_outcome = .{ .epoch = host.connection_epoch, .err = error.StorageFailed, .state = .final };
        host.initiation = .{ .peer = test_peer, .host_owned = true, .phase = .orphaned };
        host.named_scan = .off_owed;
        host.untracked[0] = 8;
        host.untracked_count = 1;
        try host.send_fixed(4, &.{0x13});
        try fixture.enqueue(.event, &reset_complete);
        try std.testing.expectError(error.ControllerReset, host.poll(1));
        try std.testing.expectError(error.Timeout, host.poll(1));
        try std.testing.expect(host.command_slot == .free and host.lost.count() == 0);
        try std.testing.expect(host.connection == null and host.security == null and host.tx_count == 0);
        try std.testing.expect(host.security_command == null and host.security_outcome == null);
        try std.testing.expect(host.initiation == null and host.named_scan == .off and host.untracked_count == 0);
        try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
    }
}

test "host: a controller reset dispatched in a procedure or command wait is returned by that entry point and never again by poll" {
    for ([_]bool{ false, true }) |in_command| {
        var fixture: Fixture = .{};
        var host = try pending_pairing(false, &fixture);
        host.lost.set(Host.opcode_index(0x0c03).?);
        try fixture.enqueue(.event, &reset_complete);
        if (in_command) {
            try std.testing.expectError(error.ControllerReset, host.scan(false));
        } else try std.testing.expectError(error.ControllerReset, host.write(1, "x", true));
        try std.testing.expectError(error.Timeout, host.poll(1));
        try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
        try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    }
}

test "host: a reset handed to the host by initialize's early exit resets the host when its reply comes" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, false);
    try fixture.enqueue(.event, &test_hardware_error);
    try std.testing.expectError(error.HardwareError, host.initialize());
    try std.testing.expect(host.command_slot.submitted.owner == .host);
    try fixture.enqueue(.event, &reset_complete);
    try std.testing.expectError(error.ControllerReset, host.poll(1));
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
    try std.testing.expect(host.connection == null and host.command_slot == .free);
}

test "host: a hardware error in the pass that would report a final outcome, or an owed ControllerReset, is returned first and the report comes on the next pass" {
    for ([_]bool{ false, true }) |reset| {
        var fixture: Fixture = .{};
        var host = try pending_pairing(false, &fixture);
        if (reset) {
            host.controller_reset = true;
        } else host.owe_security(.{ .epoch = host.connection_epoch, .err = error.StorageFailed, .state = .final });
        try fixture.enqueue(.event, &test_hardware_error);
        try std.testing.expectError(error.HardwareError, host.poll(1));
        try std.testing.expectError(if (reset) error.ControllerReset else error.StorageFailed, host.poll(1));
        try std.testing.expectError(error.Timeout, host.poll(1));
        try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
    }
}

test "host: a command left by a fatal or local error in its reply wait becomes host-owned, its late reply is dropped and the next command and Reset go out" {
    for (Host.command_opcodes) |opcode| {
        if (opcode == 0x0c03 or opcode == 0x2019 or opcode == 0x201a or opcode == 0x201b) continue;
        for ([_]bool{ false, true }) |local| {
            var fixture: Fixture = .{ .on_command = unsupported_command };
            var host = Host.init(fixture.transport());
            var store: FailingStore = .{ .fail_load = true };
            try host.configure_security(store.config());
            try fixture.enqueue(.event, if (local) &test_link else &test_hardware_error);
            try std.testing.expectError(if (local) error.StorageFailed else error.HardwareError, host.foreground_command(opcode, &.{}, .normal));
            try std.testing.expect(host.command_slot.submitted.owner == .host);
            try fixture.enqueue(.event, &.{ 0x0e, 4, 1, @truncate(opcode), @truncate(opcode >> 8), 0x12 });
            fixture.on_command = null;
            _ = try host.command(0x1009, &.{});
            try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
            try std.testing.expect(host.command_slot == .free);
            try host.initialize();
            try std.testing.expectEqual(@as(u16, 0x0c03), fixture.command_trace[2]);
        }
    }
}

test "host: an advertising command left early is host-owned and its reply dropped" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = Host.init(fixture.transport());
    try fixture.enqueue(.event, &test_hardware_error);
    try std.testing.expectError(error.HardwareError, host.stop_advertising());
    try std.testing.expect(host.command_slot.submitted.owner == .host);
    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0a, 0x20, 0x0c });
    try host.poll(1);
    try std.testing.expect(host.command_slot == .free);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

const CommandTimeline = enum {
    create_lost,
    cancel_lost,
    create_early,
    sent_early,
    cancel_early,
    create_failed_early,
    completed_before_status,
    failed_before_status,
    failed_before_cancel,
    failed_after_cancel,

    fn inject(comptime mode: CommandTimeline) *const fn (*Fixture, []const u8) HCI_Transport.Error!bool {
        return struct {
            fn hook(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
                var complete = test_link;
                complete[6] = 0;
                const opcode = read16(data);
                switch (opcode) {
                    0x200d => {
                        switch (mode) {
                            .create_lost => {},
                            .create_early, .create_failed_early => try fixture.enqueue(.event, &test_hardware_error),
                            .completed_before_status, .failed_before_status => {
                                if (mode == .failed_before_status) complete[3] = 0x3e;
                                try fixture.enqueue(.event, &complete);
                                try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 1, 0x0d, 0x20 });
                            },
                            else => {
                                try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 1, 0x0d, 0x20 });
                                if (mode == .sent_early) try fixture.enqueue(.event, &test_hardware_error);
                            },
                        }
                    },
                    0x200e => {
                        switch (mode) {
                            .create_lost => {
                                try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 1, 0x0d, 0x20 });
                                try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0e, 0x20, 0x0c });
                                try fixture.enqueue(.event, &complete);
                            },
                            .cancel_lost => {},
                            .cancel_early => try fixture.enqueue(.event, &test_hardware_error),
                            .failed_before_cancel, .failed_after_cancel => {
                                complete[3] = 0x3e;
                                if (mode == .failed_before_cancel) try fixture.enqueue(.event, &complete);
                                try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0e, 0x20, 0 });
                                if (mode == .failed_after_cancel) try fixture.enqueue(.event, &complete);
                            },
                            else => try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0e, 0x20, 0 }),
                        }
                    },
                    else => return false,
                }
                return true;
            }
        }.hook;
    }
};

test "host: a lost create connection is cancelled and its late status dropped" {
    var fixture: Fixture = .{ .on_command = CommandTimeline.create_lost.inject() };
    var host = Host.init(fixture.transport());
    // The controller can issue credit proactively without answering 0x200D.
    try fixture.enqueue(.event, &nop);
    try host.connect_address(test_peer, 4000, .default);
    try std.testing.expectEqualSlices(u16, &.{ 0x200d, 0x200e }, fixture.command_trace[0..fixture.commands]);
    try std.testing.expectEqual(@as(usize, 4), fixture.delivered);
    try std.testing.expect(!host.opcode_lost(0x200d));
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
}

test "host: a lost cancel leaves the initiation orphaned and its late completion is disconnected" {
    var fixture: Fixture = .{ .on_command = CommandTimeline.cancel_lost.inject() };
    var host = Host.init(fixture.transport());
    try std.testing.expectError(error.Timeout, host.connect_address(test_peer, 1, .default));
    try std.testing.expect(host.initiation.?.host_owned and host.initiation.?.phase == .orphaned);
    try std.testing.expect(host.opcode_lost(0x200e));
    var complete = test_link;
    complete[6] = 0;
    try fixture.enqueue(.event, &complete);
    try fixture.enqueue(.event, &nop);
    try host.poll(1);
    try std.testing.expect(host.initiation == null and host.connection == null and host.untracked_count == 1);
    try host.poll(1);
    try host.poll(1);
    try std.testing.expectEqualSlices(u16, &.{ 0x200d, 0x200e, 0x0406 }, fixture.command_trace[0..fixture.commands]);
    try std.testing.expectEqual(@as(usize, 4), fixture.delivered);
}

test "host: connect left early in submitted, sent and cancelling cancels from the host and orphans the initiation" {
    inline for (.{ CommandTimeline.create_early, CommandTimeline.sent_early, CommandTimeline.cancel_early }) |mode| {
        var fixture: Fixture = .{ .on_command = mode.inject() };
        var host = Host.init(fixture.transport());
        try std.testing.expectError(error.HardwareError, host.connect_address(test_peer, 1, .default));
        try std.testing.expect(host.initiation.?.host_owned);
        switch (mode) {
            .create_early => {
                try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 1, 0x0d, 0x20 });
                try host.poll(1);
            },
            .cancel_early => {
                try std.testing.expect(host.initiation.?.phase == .orphaned);
                try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0e, 0x20, 0 });
            },
            else => {},
        }
        fixture.on_command = CommandTimeline.sent_early.inject();
        try host.poll(1);
        try std.testing.expect(host.initiation.?.phase == .orphaned);
        try std.testing.expectEqualSlices(u16, &.{ 0x200d, 0x200e }, fixture.command_trace[0..fixture.commands]);
        try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
    }
}

test "host: a host-owned create connection with a non-zero status needs no cancel" {
    var fixture: Fixture = .{ .on_command = CommandTimeline.create_failed_early.inject() };
    var host = Host.init(fixture.transport());
    try std.testing.expectError(error.HardwareError, host.connect_address(test_peer, 1, .default));
    try fixture.enqueue(.event, &.{ 0x0f, 4, 0x0c, 1, 0x0d, 0x20 });
    try host.poll(1);
    try std.testing.expectError(error.Timeout, host.poll(1));
    try std.testing.expect(host.initiation == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: a completion before LE Create Connection's command status connects, and the status does not move it back to sent" {
    var fixture: Fixture = .{ .on_command = CommandTimeline.completed_before_status.inject() };
    var host = Host.init(fixture.transport());
    try host.connect_address(test_peer, 1, .default);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: a failure completion before the command status, and before and after the cancel's reply, ends the initiation with its result" {
    inline for (.{ CommandTimeline.failed_before_status, CommandTimeline.failed_before_cancel, CommandTimeline.failed_after_cancel }) |mode| {
        var fixture: Fixture = .{ .on_command = mode.inject() };
        var host = Host.init(fixture.transport());
        try std.testing.expectError(error.ConnectionFailed, host.connect_address(test_peer, 1, .default));
        try std.testing.expect(host.initiation == null and host.connection == null);
        try std.testing.expectEqual(@as(?u8, 0x3e), host.connection_status);
        try std.testing.expectEqual(@as(usize, if (mode == .failed_before_status) 2 else 3), fixture.delivered);
    }
}

test "host: connect waits for a host-owned initiation to end, and is busy only at its deadline" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    host.initiation = .{ .peer = test_peer, .host_owned = true, .phase = .orphaned };
    try std.testing.expectError(error.Busy, host.connect_address(test_peer, 101, .default));
    try std.testing.expectEqual(@as(u64, 1101), fixture.clock_ms);
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try std.testing.expect(host.initiation.?.phase == .orphaned);
}

test "host: connect retried without a poll after an early exit goes out once the host's initiation ends" {
    var fixture: Fixture = .{ .on_command = CommandTimeline.sent_early.inject() };
    var host = Host.init(fixture.transport());
    try std.testing.expectError(error.HardwareError, host.connect_address(test_peer, 100, .default));
    var failure = test_link;
    failure[3] = 0x3e;
    try fixture.enqueue(.event, &failure);
    fixture.on_command = null;
    try host.connect_address(test_peer, 100, .default);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
    try std.testing.expectEqual(@as(usize, 6), fixture.delivered);
}

test "host: connect that waited for a host-owned initiation keeps one deadline from the call for the rest of its work" {
    var fixture: Fixture = .{ .on_command = Reorder.cancel.hook(false, false), .packet_delay = 50 };
    var host = Host.init(fixture.transport());
    host.initiation = .{ .peer = test_peer, .host_owned = true, .phase = .orphaned };
    var failure = test_link;
    failure[3] = 0x3e;
    try fixture.enqueue(.event, &failure);
    try host.connect_address(test_peer, 120, .default);
    // Failure and Command Status cost 50 ms each, then 20 ms until Cancel.
    // Cancel's reply and the drained Connection Complete cost 50 ms each.
    try std.testing.expectEqual(@as(u64, 1220), fixture.clock_ms);
    try std.testing.expectEqual(@as(usize, 4), fixture.delivered);
}

test "host: status 0x3C is skipped with and without an initiation" {
    for ([_]bool{ false, true }) |pending| {
        var fixture: Fixture = .{};
        var host = Host.init(fixture.transport());
        if (pending) host.initiation = .{ .peer = test_peer, .phase = .sent };
        var failed = test_link;
        failed[3] = 0x3c;
        try fixture.enqueue(.event, &failed);
        try std.testing.expectError(error.InvalidPacket, host.poll(1));
        if (pending) try std.testing.expect(host.initiation.?.phase == .sent);
        try std.testing.expect(host.connection == null and host.connection_status == null);
        try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
    }
}

fn scan_enable_error(comptime status: ?u8) *const fn (*Fixture, []const u8) HCI_Transport.Error!bool {
    return struct {
        fn hook(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
            if (read16(data) != 0x200c or data[3] != 1) return false;
            fixture.scanning = true;
            if (status) |code| {
                try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0c, 0x20, code });
            } else try fixture.enqueue(.event, &test_hardware_error);
            return true;
        }
    }.hook;
}

test "host: a non-zero reply to connect_named's own scan enable on returns CommandFailed and leaves the off owed, and the host sends it" {
    var fixture: Fixture = .{ .on_command = scan_enable_error(0x0c) };
    var host = Host.init(fixture.transport());
    try std.testing.expectError(error.CommandFailed, host.connect_named("peer", 100, .default));
    try std.testing.expect(host.named_scan == .off_owed and fixture.scanning);
    try host.poll(1);
    try std.testing.expect(host.named_scan == .off and !fixture.scanning);
    try std.testing.expectEqualSlices(u16, &.{ 0x200b, 0x200c, 0x200c }, fixture.command_trace[0..fixture.commands]);
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
}

fn scan_early(status: u8, takeover: bool) !void {
    var fixture: Fixture = .{ .on_command = scan_enable_error(null) };
    var host = Host.init(fixture.transport());
    try std.testing.expectError(error.HardwareError, host.connect_named("peer", 100, .default));
    try std.testing.expect(host.named_scan == .off_owed and host.command_slot.submitted.owner == .host);
    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0c, 0x20, status });
    if (takeover) {
        fixture.on_command = null;
        try host.scan(true);
        try std.testing.expect(host.named_scan == .off and fixture.scanning);
        try std.testing.expectEqualSlices(u16, &.{ 0x200b, 0x200c, 0x200c, 0x200b, 0x200c }, fixture.command_trace[0..fixture.commands]);
    } else {
        try host.poll(1);
        try std.testing.expect(host.named_scan == .off_owed and fixture.scanning);
        try host.poll(1);
        try std.testing.expect(host.named_scan == .off and !fixture.scanning);
        try std.testing.expectEqualSlices(u16, &.{ 0x200b, 0x200c, 0x200c }, fixture.command_trace[0..fixture.commands]);
    }
    try std.testing.expectEqual(fixture.commands + 1, fixture.delivered);
}

test "host: connect_named left early in its scan enable's reply wait leaves the off owed and the host sends it" {
    try scan_early(0, false);
}

test "host: a non-zero reply to a host-owned scan enable on keeps the off owed, and the host sends it" {
    try scan_early(0x0c, false);
}

test "host: scan after connect_named left early takes the scan over" {
    try scan_early(0x0c, true);
}

test "host: a host-owned scan off past its deadline is owed again and sent after its late reply" {
    var fixture: Fixture = .{ .on_command = unsupported_command, .scanning = true };
    var host = Host.init(fixture.transport());
    host.named_scan = .off_owed;
    try std.testing.expectError(error.Timeout, host.poll(procedure_timeout_ms));
    try std.testing.expect(host.named_scan == .off_submitted and !host.opcode_lost(0x200c));
    try std.testing.expectError(error.Timeout, host.poll(1));
    try std.testing.expect(host.named_scan == .off_owed and host.opcode_lost(0x200c));
    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0c, 0x20, 0 });
    try host.poll(1);
    try std.testing.expect(host.named_scan == .off_owed and !host.opcode_lost(0x200c));
    fixture.on_command = null;
    try host.poll(1);
    try std.testing.expect(host.named_scan == .off and !fixture.scanning);
    try std.testing.expectEqualSlices(u16, &.{ 0x200c, 0x200c }, fixture.command_trace[0..fixture.commands]);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

const encryption_ok = [_]u8{ 8, 4, 0, 7, 0, 1 };
const encryption_failed = [_]u8{ 8, 4, 0x06, 7, 0, 0 };
const encryption_status_ok = [_]u8{ 0x0f, 4, 0, 1, 0x19, 0x20 };
const peer_security_request = [_]u8{ 7, 0x20, 6, 0, 2, 0, 6, 0, 0x0b, 0x08 };

fn submit_ltk(host: *Host, fixture: *Fixture) !void {
    try fixture.enqueue(.event, &test_ltk);
    try host.poll(0);
    try std.testing.expectError(error.Timeout, host.poll(0));
}

fn expire_security_reply(host: *Host, fixture: *Fixture) !void {
    const deadline = host.command_slot.submitted.deadline;
    fixture.clock_ms = deadline;
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expect(host.command_slot == .free);
}

test "host: bonded central with no command credit, then with Command Status delayed, encrypts once" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, true);
    host.command_credits = 0;
    try host.start_security();
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try fixture.enqueue(.event, &nop);
    try host.poll(0);
    try std.testing.expectError(error.Timeout, host.poll(0));
    try fixture.enqueue(.event, &encryption_status_ok);
    try fixture.enqueue(.event, &encryption_ok);
    try host.secure();
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
}

test "host: a lost LE Enable Encryption followed by Encryption Change(1), before and after its reply deadline, owes nothing and secure succeeds" {
    for ([_]bool{ false, true }) |before_deadline| {
        var fixture: Fixture = .{ .on_command = unsupported_command };
        var host = try init_bonded_host(&fixture, true);
        try host.start_security();
        if (before_deadline) {
            try fixture.enqueue(.event, &encryption_ok);
            try host.poll(0);
        }
        try expire_security_reply(&host, &fixture);
        try std.testing.expectEqual(!before_deadline, host.security_outcome != null);
        if (!before_deadline) try fixture.enqueue(.event, &encryption_ok);
        try host.secure();
        try std.testing.expect(host.security.?.encrypted and host.security_outcome == null);
        try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
        try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    }
}

test "host: a lost LE Enable Encryption followed by a failed Encryption Change runs the failed-encryption path once" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, true);
    try host.start_security();
    try expire_security_reply(&host, &fixture);
    try fixture.enqueue(.event, &encryption_failed);
    try std.testing.expectError(error.SecurityFailed, host.secure());
    try std.testing.expect(host.security_outcome == null and host.security.?.state == .failed);
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: a lost LTK Request Reply followed by Encryption Change owes nothing" {
    for ([_]u8{ 8, 0x30 }) |code| {
        var fixture: Fixture = .{ .on_command = unsupported_command };
        var host = try init_bonded_host(&fixture, false);
        try submit_ltk(&host, &fixture);
        try expire_security_reply(&host, &fixture);
        try std.testing.expect(host.security_outcome.?.state == .unresolved);
        if (code == 8) try fixture.enqueue(.event, &encryption_ok) else try fixture.enqueue(.event, &.{ 0x30, 3, 0, 7, 0 });
        try host.poll(0);
        try std.testing.expect(host.security_outcome == null and host.security.?.encrypted);
        try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
    }
}

fn unresolved_until(disconnect_link: bool) !void {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, true);
    try host.start_security();
    try expire_security_reply(&host, &fixture);
    for (0..3) |_| {
        fixture.clock_ms += 30_000;
        try std.testing.expectError(error.Timeout, host.poll(0));
        try std.testing.expectEqual(error.SecurityTimeout, host.security_outcome.?.err);
        try std.testing.expect(host.security_outcome.?.state == .unresolved and !host.security.?.encrypted);
    }
    try fixture.enqueue(.event, if (disconnect_link) &test_disconnect else &encryption_failed);
    try host.poll(0);
    try std.testing.expect(host.security_outcome == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: an unresolved SecurityTimeout is never reported and ends only at an encryption event for its link or the link's end" {
    try unresolved_until(false);
    try unresolved_until(true);
}

test "host: a security command deadline with no encryption event leaves SecurityTimeout unresolved, never reported by poll, until the link's end discards it" {
    try unresolved_until(true);
}

test "host: secure joined on an unresolved SecurityTimeout returns SecurityTimeout at its 30 s deadline and leaves it owed" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, true);
    try host.start_security();
    try expire_security_reply(&host, &fixture);
    const begin = fixture.clock_ms;
    try std.testing.expectError(error.SecurityTimeout, host.secure());
    try std.testing.expectEqual(begin + 30_000, fixture.clock_ms);
    try std.testing.expect(host.security_outcome.?.state == .unresolved);
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
}

test "host: secure times out on a command credit that never returns" {
    var fixture: Fixture = .{};
    var host = try init_bonded_host(&fixture, true);
    host.command_credits = 0;
    try std.testing.expectError(error.Timeout, host.secure());
    try std.testing.expectEqual(@as(u64, 31_000), fixture.clock_ms);
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try std.testing.expect(host.security_command.?.request == .enable_encryption);
}

test "host: secure joins a pending start_security and a peer-started pairing" {
    for ([_]bool{ false, true }) |peer_started| {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
        var host = try pending_pairing(true, &fixture);
        if (peer_started) {
            try fixture.enqueue(.acl, &peer_security_request);
            try host.poll(0);
        } else try host.start_security();
        try fixture.enqueue(.event, &test_credit);
        try fixture.enqueue(.acl, &.{ 7, 0x20, 6, 0, 2, 0, 6, 0, 5, 8 });
        try std.testing.expectError(error.SecurityFailed, host.secure());
        try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
        try std.testing.expectEqual(@as(u8, 1), fixture.fragments[0][8]);
        try std.testing.expectEqual(@as(usize, if (peer_started) 3 else 2), fixture.delivered);
    }
}

test "host: disconnect during a security command gets its own reply" {
    var fixture: Fixture = .{};
    var host = try init_bonded_host(&fixture, true);
    try host.start_security();
    try std.testing.expect(host.command_slot.submitted.owner == .security);
    try host.disconnect();
    try std.testing.expectEqualSlices(u16, &.{ 0x2019, 0x0406 }, fixture.command_trace[0..fixture.commands]);
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
    try std.testing.expect(host.connection == null and host.command_slot == .free);
}

test "host: a security command with its opcode or a Reset lost ends at once, and an LTK Request Negative Reply ends silently" {
    for ([_]u16{ 0x2019, 0x0c03 }) |opcode| {
        var fixture: Fixture = .{};
        var host = try init_bonded_host(&fixture, true);
        host.lost.set(Host.opcode_index(opcode).?);
        try std.testing.expectError(error.SecurityTimeout, host.start_security());
        try std.testing.expectEqual(@as(usize, 0), fixture.commands);
        try std.testing.expect(host.security_outcome == null and host.security.?.state == .failed);
        host.central = false;
        host.security = null;
        host.lost.set(Host.opcode_index(0x201b).?);
        try fixture.enqueue(.event, &test_ltk);
        try host.poll(0);
        try std.testing.expectError(error.Timeout, host.poll(0));
        try std.testing.expect(host.security_outcome == null and host.security_command == null);
        try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    }
}

test "host: an LTK Request Negative Reply lost at its reply deadline, or ended unsent with 0x201B in lost, owes no outcome and merges into none" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    try submit_ltk(&host, &fixture);
    try std.testing.expectEqual(@as(u16, 0x201b), host.command_slot.submitted.opcode);
    try expire_security_reply(&host, &fixture);
    try std.testing.expect(host.security_outcome == null and host.opcode_lost(0x201b));
    host.command_credits = 1;
    host.owe_security(.{ .epoch = host.connection_epoch, .err = error.CommandFailed, .state = .undrained });
    try fixture.enqueue(.event, &test_ltk);
    _ = try host.pass(.procedure, 0, fixture.clock_ms);
    _ = try host.pass(.procedure, 0, fixture.clock_ms);
    try std.testing.expect(host.security_outcome.?.state == .undrained);
    try std.testing.expect(host.security_command == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: an LTK request on a central link is skipped" {
    var fixture: Fixture = .{};
    var host = try init_bonded_host(&fixture, true);
    try fixture.enqueue(.event, &test_ltk);
    try std.testing.expectError(error.InvalidPacket, host.poll(0));
    try std.testing.expect(host.security_command == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: an LTK request with no Session gets a negative reply and its failure reaches poll" {
    var fixture: Fixture = .{ .reject_command = true };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    try fixture.enqueue(.event, &test_ltk);
    try host.poll(0);
    try std.testing.expectError(error.CommandFailed, host.poll(0));
    try std.testing.expectEqual(@as(u16, 0x201b), fixture.command_trace[0]);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
    try std.testing.expectError(error.Timeout, host.poll(0));
}

test "host: a merged LTK request is answered for the later request's Rand and EDIV" {
    for ([_]usize{ 5, 13 }) |i| {
        var fixture: Fixture = .{};
        var host = try init_bonded_host(&fixture, false);
        host.command_credits = 0;
        var later = test_ltk;
        later[i] = 1;
        try fixture.enqueue(.event, &test_ltk);
        try fixture.enqueue(.event, &later);
        try host.poll(0);
        try host.poll(0);
        try std.testing.expectEqual(@as(usize, 0), fixture.commands);
        host.command_credits = 1;
        try host.poll(0);
        try std.testing.expectEqual(@as(u16, 0x201b), fixture.command_trace[0]);
        try std.testing.expectEqual(@as(usize, 1), fixture.commands);
        try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
    }
}

test "host: a second LTK request merges with the queued reply and follows a submitted one" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, false);
    try submit_ltk(&host, &fixture);
    var invalid = test_ltk;
    invalid[13] = 3;
    try fixture.enqueue(.event, &invalid);
    try fixture.enqueue(.event, &test_ltk);
    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x1a, 0x20, 0 });
    try host.poll(0);
    try host.poll(0);
    try std.testing.expect(host.security_command.?.request.ltk_reply);
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try host.poll(0);
    fixture.on_command = null;
    try host.poll(0);
    try std.testing.expectEqualSlices(u16, &.{ 0x201a, 0x201a }, fixture.command_trace[0..fixture.commands]);
    try std.testing.expectEqual(@as(usize, 5), fixture.delivered);
}

test "host: a security reply after a reconnect is discarded by its epoch" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, false);
    try submit_ltk(&host, &fixture);
    try fixture.enqueue(.event, &test_disconnect);
    try fixture.enqueue(.event, &test_link);
    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x1a, 0x20, 2 });
    try host.poll(0);
    try host.poll(0);
    try host.poll(0);
    try std.testing.expect(host.security_outcome == null and host.command_slot == .free);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
    try std.testing.expectEqual(@as(usize, 4), fixture.delivered);
}

test "host: a security reply queued behind several ignored packets, read over passes spaced more than procedure_timeout_ms apart, is not lost" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, true);
    try host.start_security();
    for (0..3) |_| try fixture.enqueue(.event, &.{ 0xff, 0 });
    try fixture.enqueue(.event, &encryption_status_ok);
    for (0..4) |_| {
        fixture.clock_ms += procedure_timeout_ms + 1;
        try host.poll(0);
        try std.testing.expect(!host.opcode_lost(0x2019));
    }
    try std.testing.expect(host.security_outcome == null and host.command_slot == .free);
    try std.testing.expectEqual(@as(usize, 4), fixture.delivered);
}

fn queue_smp(fixture: *Fixture, pdu: []const u8) !void {
    var acl: [73]u8 = undefined;
    write16(acl[0..2], 0x2007);
    write16(acl[2..4], @intCast(4 + pdu.len));
    write16(acl[4..6], @intCast(pdu.len));
    write16(acl[6..8], 6);
    @memcpy(acl[8..][0..pdu.len], pdu);
    try fixture.enqueue(.acl, acl[0 .. pdu.len + 8]);
}

// Pump real Just Works SMP traffic. Leave the responder's DHKey Check
// pending in the fake transport so either pass kind can dispatch it.
fn run_to_dhkey_check(host: *Host, fixture: *Fixture, peer: *smp.Session) !usize {
    try host.start_security();
    var next_fragment: usize = 0;
    var pdu: [65]u8 = undefined;
    var assembled: usize = 0;
    var expected: usize = 0;
    for (0..40) |_| {
        while (next_fragment < fixture.fragment_count) : (next_fragment += 1) {
            const fragment = fixture.fragments[next_fragment][0..fixture.fragment_lengths[next_fragment]];
            const first = read16(fragment) & 0xf000 == 0;
            const payload = if (first) fragment[8..] else fragment[4..];
            if (first) {
                expected = read16(fragment[4..6]);
                assembled = 0;
            }
            @memcpy(pdu[assembled..][0..payload.len], payload);
            assembled += payload.len;
            if (assembled == expected) try peer.receive(pdu[0..assembled], fixture.clock_ms);
        }
        if (peer.has_job()) try peer.step(host.smp_clock());
        while (peer.pop()) |outgoing| {
            try queue_smp(fixture, outgoing.data());
            peer.sent(outgoing.bytes[0], fixture.clock_ms);
            if (outgoing.bytes[0] == 0x0d) return fixture.delivered;
        }
        host.poll(0) catch |err| {
            if (err != error.Timeout) return err;
        };
    }
    return error.TestUnexpectedResult;
}

fn fresh_central_check(command_pass: bool) !void {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var local_crypto: smp.TestCrypto = .{ .counter = 1 };
    var peer_crypto: smp.TestCrypto = .{ .counter = 2 };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.central = true;
    host.acl_capacity = 16;
    host.acl_credits = 16;
    host.security = .init(local_crypto.config(), true, @splat(0), test_bond.peer);
    var peer: smp.Session = .init(peer_crypto.config(), false, test_bond.peer, @splat(0));
    const before = try run_to_dhkey_check(&host, &fixture, &peer);
    try std.testing.expect(host.security.?.state == .dh_check and host.security_command == null);
    if (command_pass) {
        _ = try host.command(0x1009, &.{});
        try std.testing.expectEqual(@as(usize, 1), fixture.commands);
        try std.testing.expectEqual(before + 2, fixture.delivered);
    } else {
        host.command_credits = 0;
        try host.poll(0);
        try std.testing.expectEqual(before + 1, fixture.delivered);
    }
    try std.testing.expectEqual(host.connection_epoch, host.security_command.?.epoch);
    try std.testing.expect(host.security_command.?.request == .enable_encryption);
    if (!command_pass) {
        try std.testing.expectError(error.Timeout, host.poll(0));
        try std.testing.expectEqual(@as(usize, 0), fixture.commands);
        try fixture.enqueue(.event, &nop);
        try host.poll(0);
    }
    fixture.on_command = unsupported_command;
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expectEqual(@as(u16, 0x2019), host.command_slot.submitted.opcode);
    try std.testing.expectEqualSlices(u8, &smp.crypto.reverse(16, peer.derived.ltk), fixture.last_command[15..31]);
    try fixture.enqueue(.event, &encryption_status_ok);
    try fixture.enqueue(.event, &encryption_ok);
    try host.secure();
    try std.testing.expect(host.security.?.state == .complete and host.security.?.encrypted);
    try std.testing.expectEqual(@as(usize, if (command_pass) 2 else 1), fixture.commands);
}

test "host: a fresh central pairing queues LE Enable Encryption at the DHKey check and encrypts across a command credit wait and a delayed Command Status" {
    try fresh_central_check(false);
}

test "host: a DHKey check dispatched in a command pass queues the command for the next outer or procedure pass" {
    try fresh_central_check(true);
}

test "host: a DHKey check held during a job fails the pairing on replay and queues no LE Enable Encryption" {
    for ([_]bool{ false, true }) |during_dh| {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
        var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 2 };
        var host = Host.init(fixture.transport());
        host.connection = 7;
        host.central = true;
        host.security = .init(provider.config(), true, @splat(0), test_bond.peer);
        try host.start_security();
        _ = host.security.?.pop().?;
        try host.security.?.receive(&.{ 2, 3, 0, 8, 16, 0, 0 }, fixture.clock_ms);
        if (during_dh) {
            for (0..2) |_| try host.security.?.step(host.smp_clock());
            _ = host.security.?.pop().?;
            const point = (try std.crypto.ecc.P256.basePoint.mul(@as([31]u8, @splat(0)) ++ [1]u8{2}, .big)).toUncompressedSec1();
            try host.security.?.receive(&([1]u8{0x0c} ++ smp.crypto.reverse(32, point[1..33].*) ++ smp.crypto.reverse(32, point[33..65].*)), fixture.clock_ms);
        }
        const check = [1]u8{0x0d} ++ @as([16]u8, @splat(0));
        try queue_smp(&fixture, &check);
        try host.poll(0);
        try std.testing.expect(host.security.?.has_job());
        try std.testing.expectEqualSlices(u8, &check, host.security.?.held.data());
        try std.testing.expectError(error.Timeout, host.poll(0));
        try std.testing.expectEqual(smp.State.failed, host.security.?.state);
        try std.testing.expectEqualSlices(u8, &.{ 5, @backingInt(smp.Failure.unspecified) }, host.security.?.peek().?.data());
        try std.testing.expect(host.security_command == null and host.command_slot == .free);
        try std.testing.expectEqual(@as(usize, 0), fixture.commands);
        try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
    }
}

test "host: a peer Security Request at a bonded central queues LE Enable Encryption once" {
    var fixture: Fixture = .{ .encryption_status = 0 };
    var host = try init_bonded_host(&fixture, true);
    try fixture.enqueue(.acl, &peer_security_request);
    try host.poll(0);
    try std.testing.expect(host.security_command.?.request == .enable_encryption);
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try host.secure();
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try std.testing.expectEqual(@as(u16, 0x2019), fixture.command_trace[0]);
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
}

fn peer_requests_pairing(with_bond: bool) !void {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_pairing(true, &fixture);
    var request = peer_security_request;
    if (with_bond) {
        var unauthenticated = test_bond;
        unauthenticated.authenticated = false;
        host.security.?.config.require_authenticated = false;
        try std.testing.expect(host.security.?.restore(unauthenticated));
        request[9] |= 4;
    }
    try fixture.enqueue(.acl, &request);
    try host.poll(0);
    try std.testing.expectEqual(@as(u8, 1), host.security.?.peek().?.bytes[0]);
    try std.testing.expect(host.security_command == null and !host.security.?.bonded);
    try fixture.enqueue(.event, &test_credit);
    try host.poll(0);
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    try std.testing.expectEqual(@as(u8, 1), fixture.captured[8]);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: a peer Security Request at a central without a sufficient bond starts pairing" {
    try peer_requests_pairing(true);
}

test "host: a peer Security Request's Pairing Request survives a credit wait" {
    try peer_requests_pairing(false);
}

const encryption_status_failed = [_]u8{ 0x0f, 4, 2, 1, 0x19, 0x20 };

test "host: a failed status frees the slot and drains before its outcome" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, true);
    try host.start_security();
    try fixture.enqueue(.event, &encryption_status_failed);
    try fixture.enqueue(.event, &.{ 0x0e, 3, 2, 0, 0 });
    try std.testing.expectError(error.CommandFailed, host.poll(0));
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
    try std.testing.expectEqual(@as(u8, 2), host.command_credits);
    try std.testing.expect(host.command_slot == .free and host.security_outcome == null);
    try std.testing.expect(host.security.?.state == .failed);
}

test "host: a drain ended by a fatal error leaves the outcome owed for the next outer pass" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, true);
    try host.start_security();
    try fixture.enqueue(.event, &encryption_status_failed);
    try fixture.enqueue(.event, &test_hardware_error);
    try std.testing.expectError(error.HardwareError, host.poll(0));
    try std.testing.expect(host.command_slot == .free and host.security_outcome.?.state == .undrained);
    try std.testing.expect(host.security.?.state == .complete);
    try std.testing.expectError(error.CommandFailed, host.poll(0));
    try std.testing.expect(host.security_outcome == null and host.security.?.state == .failed);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: start_security returns Busy with an undrained CommandFailed owed, and secure and poll report it after the drain" {
    for ([_]bool{ false, true }) |blocking| {
        var fixture: Fixture = .{ .on_command = unsupported_command };
        var host = try init_bonded_host(&fixture, true);
        try host.start_security();
        try fixture.enqueue(.event, &encryption_status_failed);
        _ = try host.pass(.procedure, 0, fixture.clock_ms);
        const before = fixture.receive_calls;
        try std.testing.expectError(error.Busy, host.start_security());
        try std.testing.expectEqual(before, fixture.receive_calls);
        try fixture.enqueue(.event, &.{ 0x0e, 3, 2, 0, 0 });
        try fixture.enqueue(.event, &.{ 0x0e, 3, 3, 0, 0 });
        if (blocking) {
            try std.testing.expectError(error.CommandFailed, host.secure());
        } else try std.testing.expectError(error.CommandFailed, host.poll(0));
        try std.testing.expectEqual(@as(u8, 3), host.command_credits);
        try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
        try std.testing.expect(host.security_outcome == null);
    }
}

test "host: an LTK reply failing while an outcome is owed merges into it" {
    var fixture: Fixture = .{ .reject_command = true };
    var host = try init_bonded_host(&fixture, false);
    host.owe_security(.{ .epoch = host.connection_epoch, .err = error.StorageFailed, .state = .final });
    try fixture.enqueue(.event, &test_ltk);
    _ = try host.pass(.procedure, 0, fixture.clock_ms);
    _ = try host.pass(.procedure, 0, fixture.clock_ms);
    try std.testing.expectEqual(@as(u16, 0x201a), fixture.command_trace[0]);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
    try std.testing.expectError(error.StorageFailed, host.start_security());
    try std.testing.expect(host.security_outcome == null);
    try std.testing.expectError(error.Timeout, host.poll(0));
}

fn drain_error(comptime kind: Reorder, expected: Error) !void {
    var fixture: Fixture = .{ .on_command = unsupported_command, .capture_only = true };
    var host = Host.init(fixture.transport());
    var store: FailingStore = .{ .fail_load = true };
    if (expected == error.StorageFailed) try host.configure_security(store.config());
    if (expected == error.NoBuffer) {
        host.connection = 7;
        host.untracked[0..2].* = .{ 8, 9 };
        host.untracked_count = 2;
    }
    const opcode = @backingInt(kind);
    switch (kind) {
        .disconnect, .encrypt => try fixture.enqueue(.event, &.{ 0x0f, 4, 2, 1, @truncate(opcode), @truncate(opcode >> 8) }),
        else => try fixture.enqueue(.event, &.{ 0x0e, 4, 1, @truncate(opcode), @truncate(opcode >> 8), 0x0c }),
    }
    switch (expected) {
        error.HardwareError => try fixture.enqueue(.event, &test_hardware_error),
        error.StorageFailed, error.NoBuffer => {
            var extra = test_link;
            extra[4] = 10;
            try fixture.enqueue(.event, &extra);
        },
        error.TransportFailed => {
            fixture.receive_error = error.TransportFailed;
            fixture.receive_error_after = 1;
        },
        else => unreachable,
    }
    if (kind == .encrypt or kind == .ltk or kind == .negative_ltk) {
        try std.testing.expect(try host.send_command(opcode, &.{}, .{ .security = .{ .epoch = host.connection_epoch } }, .none));
        try std.testing.expectError(expected, host.poll(0));
    } else try std.testing.expectError(expected, host.foreground_command(opcode, &.{}, .normal));
    try std.testing.expect(host.command_slot == .free);
    try std.testing.expectEqual(@as(usize, if (expected == error.TransportFailed) 1 else 2), fixture.delivered);
    if (kind == .encrypt or kind == .ltk or kind == .negative_ltk)
        try std.testing.expect(host.security_outcome.?.state == .undrained);
}

test "host: a drain ended by a fatal or local error leaves no slot owned" {
    inline for (std.enums.values(Reorder)) |member| {
        try drain_error(member, error.HardwareError);
        try drain_error(member, error.StorageFailed);
    }
}

test "host: bond-store error, NoBuffer and transport failure end the drain as themselves" {
    for ([_]Error{ error.StorageFailed, error.NoBuffer, error.TransportFailed }) |err|
        try drain_error(.advertise, err);
}

test "host: a valid hardware error ends the drain and every wait as HardwareError" {
    try drain_error(.advertise, error.HardwareError);
    var fixture: Fixture = .{ .on_command = unsupported_command, .capture_only = true };
    var host = try init_bonded_host(&fixture, true);
    try fixture.enqueue(.event, &test_hardware_error);
    try std.testing.expectError(error.HardwareError, host.secure());
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
    try std.testing.expect(host.command_slot.submitted.owner == .security);
    try fixture.enqueue(.event, &test_hardware_error);
    try std.testing.expectError(error.HardwareError, host.write(1, "x", true));
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
    try fixture.enqueue(.event, &test_hardware_error);
    try std.testing.expectError(error.HardwareError, host.stop_advertising());
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
}

fn disconnection_reply(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
    if (read16(data) != 0x0406) return false;
    try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 1, 6, 4 });
    try fixture.enqueue(.event, &.{ 0xff, 0 });
    return true;
}

fn host_with_pending_bond(fixture: *Fixture, store: *FailingStore) !Host {
    var host = try init_bonded_host(fixture, false);
    host.security.?.config = store.config();
    host.security.?.bonded = false;
    host.security.?.encrypted = true;
    host.security.?.state = .complete;
    host.security.?.save_bond = true;
    host.acl_capacity = 1;
    host.server = try gatt.Server.init("bond");
    host.server.?.subscribed = true;
    return host;
}

test "host: a bond pending during notify and ATT waits is saved by that wait's procedure pass, once" {
    for ([_]bool{ false, true }) |notify| {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
        var store: FailingStore = .{ .allow_save = true };
        var host = try host_with_pending_bond(&fixture, &store);
        try fixture.enqueue(.event, &test_credit);
        if (notify) {
            try std.testing.expect(try host.notify());
        } else {
            try fixture.acl_response(&.{0x13}, false);
            try host.write(1, "x", false);
        }
        try std.testing.expect(host.security.?.bonded);
        try std.testing.expectEqual(@as(u32, 1), store.saves);
        try std.testing.expectEqual(@as(usize, if (notify) 1 else 2), fixture.delivered);
        try std.testing.expectError(error.Timeout, host.poll(0));
        try std.testing.expectEqual(@as(u32, 1), store.saves);
    }
}

test "host: a peripheral looping only on notify that then disconnects keeps its bond" {
    var fixture: Fixture = .{ .capture_only = true };
    var store: FailingStore = .{ .allow_save = true };
    var host = try host_with_pending_bond(&fixture, &store);
    try fixture.enqueue(.event, &test_credit);
    try std.testing.expect(try host.notify());
    try std.testing.expect(try host.notify());
    try host.disconnect();
    try std.testing.expectEqual(@as(u32, 1), store.saves);
    try std.testing.expectEqual(@as(usize, 2), fixture.fragment_count);
    try std.testing.expect(host.security == null and host.connection == null);
}

test "host: a bond store error is returned by the pass that saves, with an owed outcome left owed" {
    var fixture: Fixture = .{};
    var store: FailingStore = .{};
    var host = try host_with_pending_bond(&fixture, &store);
    host.owe_security(.{ .epoch = host.connection_epoch, .err = error.SecurityFailed, .state = .final });
    try fixture.enqueue(.event, &.{ 0xff, 0 });
    try std.testing.expectError(error.StorageFailed, host.poll(0));
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
    try std.testing.expectEqual(@as(u32, 1), store.saves);
    try std.testing.expect(!host.security.?.bonded and !host.security.?.save_bond);
    try std.testing.expectError(error.SecurityFailed, host.poll(0));
    try std.testing.expectError(error.Timeout, host.poll(0));
}

test "host: a command pass never saves a pending bond" {
    var fixture: Fixture = .{};
    var store: FailingStore = .{ .allow_save = true };
    var host = try host_with_pending_bond(&fixture, &store);
    _ = try host.command(0x1009, &.{});
    try std.testing.expect(host.security.?.save_bond);
    try std.testing.expectEqual(@as(u32, 0), store.saves);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expectEqual(@as(u32, 1), store.saves);
}

test "host: a link that ends before any outer or procedure pass discards its pending bond" {
    var fixture: Fixture = .{};
    var store: FailingStore = .{ .allow_save = true };
    var host = try host_with_pending_bond(&fixture, &store);
    try fixture.enqueue(.event, &test_disconnect);
    _ = try host.command(0x1009, &.{});
    try std.testing.expect(host.security == null);
    try std.testing.expectEqual(@as(u32, 0), store.saves);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expectEqual(@as(u32, 0), store.saves);
}

test "host: a bond store error in a procedure pass of notify, write without response, an ATT exchange, connect and disconnect is owed as a final outcome, the call carries on, and the next poll or secure reports it once" {
    for ([_]smp.bonds.Error{ error.StorageFailed, error.CryptoFailed }) |err| {
        const Wait = enum { notify, write, att, connect, disconnect };
        for (std.enums.values(Wait)) |wait_kind| {
            var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
            var store: FailingStore = .{ .aes_failure = err == error.CryptoFailed };
            var host = try host_with_pending_bond(&fixture, &store);
            // Drive the connect wait with a peripheral link already installed.
            if (wait_kind == .connect) {
                try fixture.enqueue(.event, &.{ 0xff, 0 });
                try host.wait(fixture.clock_ms + 10);
            } else if (wait_kind == .disconnect) {
                fixture.on_command = disconnection_reply;
                try std.testing.expectError(error.Timeout, host.disconnect());
            } else {
                try fixture.enqueue(.event, &test_credit);
                switch (wait_kind) {
                    .notify => try std.testing.expect(try host.notify()),
                    .write => try host.write(1, "x", true),
                    .att => {
                        try fixture.acl_response(&.{0x13}, false);
                        try host.write(1, "x", false);
                    },
                    else => unreachable,
                }
            }
            try std.testing.expectEqual(@as(u32, 1), store.saves);
            try std.testing.expectEqual(@as(usize, if (wait_kind == .att or wait_kind == .disconnect) 2 else 1), fixture.delivered);
            try std.testing.expect(host.security_outcome.?.state == .final);
            if (wait_kind == .att) {
                try std.testing.expectError(err, host.secure());
            } else try std.testing.expectError(err, host.poll(0));
            try std.testing.expectError(error.Timeout, host.poll(0));
            try std.testing.expectEqual(@as(u32, 1), store.saves);
        }
    }
}

test "host: remove_bond with LE Enable Encryption queued ends it with SecurityFailed" {
    var fixture: Fixture = .{};
    var store: FailingStore = .{};
    var host = try init_bonded_host(&fixture, true);
    host.security.?.config = store.config();
    host.security_config = store.config();
    host.command_credits = 0;
    try host.start_security();
    try host.remove_bond(test_bond.peer);
    try fixture.enqueue(.event, &nop);
    try host.poll(0);
    try std.testing.expectError(error.SecurityFailed, host.poll(0));
    try std.testing.expect(host.security_command == null and host.security.?.state == .failed);
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: remove_bond returns store errors and bars queued commands from using the cached key" {
    const cases = [_]FailingStore{
        .{ .fail_remove = true, .aes_failure = true },
        .{ .fail_load = true, .aes_failure = true },
        .{ .fail_load = true },
    };
    for (cases) |failure| {
        for ([_]bool{ false, true }) |central| {
            var fixture: Fixture = .{};
            var store = failure;
            var host = try init_bonded_host(&fixture, central);
            host.security_config = store.config();
            host.security.?.peer = .{ 1, 0x70, 0x81, 0x94, 0x0d, 0xfb, 0xaa };
            host.command_credits = 0;
            if (central) try host.start_security() else try host.event(&test_ltk);
            const expected = if (failure.aes_failure) error.CryptoFailed else error.StorageFailed;
            try std.testing.expectError(expected, host.remove_bond(test_bond.identity));
            try std.testing.expect(!host.security.?.bonded and host.security.?.config.require_authenticated);
            try fixture.enqueue(.event, &nop);
            try host.poll(0);
            if (central) {
                try std.testing.expectError(error.SecurityFailed, host.poll(0));
                try std.testing.expectEqual(0, fixture.commands);
            } else {
                try host.poll(0);
                try std.testing.expectEqualSlices(u16, &.{0x201b}, fixture.command_trace[0..fixture.commands]);
            }
        }
    }
}

test "host: remove_bond followed by a failed reload lets submitted key commands complete" {
    for ([_]bool{ false, true }) |central| {
        var fixture: Fixture = .{ .encryption_status = 0 };
        var store: FailingStore = .{ .fail_load = true, .aes_failure = true };
        var host = try init_bonded_host(&fixture, central);
        host.security_config = store.config();
        if (central) {
            try host.start_security();
        } else {
            try host.event(&test_ltk);
            try host.service_security();
        }
        try std.testing.expect(host.command_slot == .submitted);
        try std.testing.expectError(error.CryptoFailed, host.remove_bond(test_bond.identity));
        try std.testing.expect(!host.security.?.bonded);
        try host.poll(0); // HCI status or completion precedes the encryption event.
        try std.testing.expect(host.command_slot == .free);
        try host.poll(0);
        try std.testing.expect(host.security.?.encrypted and host.security.?.authenticated and !host.security.?.bonded);
        try std.testing.expectEqual(1, fixture.commands);
    }
}

test "host: remove_bond retains the cached key only if the reload returns that key" {
    for ([_]bool{ false, true }) |same_key| {
        var fixture: Fixture = .{};
        var store: FailingStore = .{ .loaded = test_bond };
        if (!same_key) store.loaded.?.ltk[0] ^= 1;
        var host = try init_bonded_host(&fixture, true);
        host.security_config = store.config();
        try host.remove_bond(test_bond.identity);
        try std.testing.expectEqual(same_key, host.security.?.bonded);
    }
}

fn pairing_job(fixture: *Fixture, provider: *smp.TestCrypto) !Host {
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.acl_capacity = 1;
    host.security = .init(provider.config(), false, @splat(0), test_bond.peer);
    try host.security.?.receive(&.{ 1, 3, 0, 8, 16, 0, 0 }, fixture.clock_ms);
    return host;
}

test "host: a command wait runs no job unit and submits nothing, and still delivers SMP PDUs to the Session" {
    var fixture: Fixture = .{};
    var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 8 };
    var host = try pairing_job(&fixture, &provider);
    try fixture.enqueue(.event, &test_ltk);
    const remote_key = [1]u8{0x0c} ++ @as([64]u8, @splat(1));
    try queue_smp(&fixture, &remote_key);
    _ = try host.command(0x1009, &.{});
    try std.testing.expectEqualSlices(u8, &remote_key, host.security.?.held.data());
    try std.testing.expect(host.security_command.?.request == .ltk_reply);
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try std.testing.expectEqual(@as(usize, 0), provider.steps);
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
}

test "host: an outer or procedure pass runs one job step and a command pass none" {
    var fixture: Fixture = .{};
    var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 8 };
    var host = try pairing_job(&fixture, &provider);
    try std.testing.expectError(error.Timeout, host.poll(10));
    try std.testing.expectEqual(@as(usize, 1), provider.steps);
    _ = try host.pass(.procedure, 0, fixture.clock_ms + 20);
    try std.testing.expectEqual(@as(usize, 2), provider.steps);
    _ = try host.command(0x1009, &.{});
    try std.testing.expectEqual(@as(usize, 2), provider.steps);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: a pass with a job receives with a zero timeout, in poll and in procedure waits" {
    var fixture: Fixture = .{};
    var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 8 };
    var host = try pairing_job(&fixture, &provider);
    try fixture.enqueue(.event, &.{ 0xff, 0 });
    try host.poll(100);
    try std.testing.expectEqual(@as(u32, 0), fixture.last_receive_timeout);
    try fixture.enqueue(.event, &.{ 0xff, 0 });
    try host.wait(fixture.clock_ms + 100);
    try std.testing.expectEqual(@as(u32, 0), fixture.last_receive_timeout);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: an outer pass ticks the Session before its job unit, so an expired procedure runs no unit" {
    var fixture: Fixture = .{};
    var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 8 };
    var host = try pairing_job(&fixture, &provider);
    fixture.clock_ms = host.security.?.deadline;
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expectEqual(@as(usize, 0), provider.steps);
    try std.testing.expectEqual(@as(usize, 1), provider.cancels);
    try std.testing.expect(host.security.?.state == .timed_out and host.security.?.queued == 0);
}

fn paired_wait(notify: bool, failing_outcome: bool) !void {
    var fixture: Fixture = .{ .capture_only = true };
    var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 12 };
    var host = try pairing_job(&fixture, &provider);
    host.server = try gatt.Server.init("pairing");
    host.server.?.subscribed = true;
    if (failing_outcome)
        host.owe_security(.{ .epoch = host.connection_epoch, .err = error.StorageFailed, .state = .final });
    try fixture.enqueue(.event, &test_ltk);
    try fixture.enqueue(.event, &test_credit);
    if (notify) {
        try std.testing.expect(try host.notify());
    } else {
        fixture.delayed_response_ms = 1;
        try host.write(1, "x", false);
    }
    try std.testing.expect(provider.steps >= 2);
    try std.testing.expectEqual(@as(usize, 1), fixture.commands);
    try std.testing.expectEqual(@as(u16, 0x201b), fixture.command_trace[0]);
    try std.testing.expectEqual(@as(u32, 1), host.negative_ltk_replies);
    try std.testing.expect(fixture.delivered >= 4);
    try std.testing.expectEqual(failing_outcome, host.security_outcome != null);
}

test "host: a peripheral looping on notify answers an LTK request and steps its job" {
    try paired_wait(true, false);
}

test "host: a peripheral looping on notify with a failing outcome owed still answers the next LTK request" {
    try paired_wait(true, true);
}

test "host: an ATT exchange during pairing steps the job and submits the security command" {
    try paired_wait(false, false);
}

fn identity_distribution_host(fixture: *Fixture, store: *FailingStore) !Host {
    var host = try init_bonded_host(fixture, false);
    var config = store.config();
    config.irk = @splat(0x5a);
    host.security.?.config = config;
    host.security.?.bonded = false;
    host.security.?.state = .encryption;
    host.security.?.deadline = fixture.clock_ms + 30_000;
    host.security.?.request = .{ 1, 3, 0, 9, 16, 0, 2 };
    host.security.?.response = .{ 2, 3, 0, 9, 16, 0, 2 };
    host.acl_capacity = 1;
    try fixture.enqueue(.event, &encryption_ok);
    try host.poll(0);
    try std.testing.expectEqual(@as(u3, 2), host.security.?.queued);
    return host;
}

test "host: identity address information is never submitted before identity information" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var store: FailingStore = .{ .allow_save = true };
    var host = try identity_distribution_host(&fixture, &store);
    try fixture.enqueue(.event, &test_credit);
    try host.poll(0);
    try std.testing.expectEqual(@as(u8, 8), fixture.captured[8]);
    try std.testing.expectEqual(@as(u8, 9), host.security.?.peek().?.bytes[0]);
    try std.testing.expectEqual(@as(u32, 0), store.saves);
    try fixture.enqueue(.event, &test_credit);
    try host.poll(0);
    try std.testing.expectEqual(@as(u8, 9), fixture.captured[8]);
    try std.testing.expectEqual(@as(usize, 2), fixture.fragment_count);
    try std.testing.expectEqual(@as(u32, 1), store.saves);
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
}

test "host: a failed identity information send keeps it queued and saves no bond" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false, .acl_error = error.TransportFailed };
    var store: FailingStore = .{ .allow_save = true };
    var host = try identity_distribution_host(&fixture, &store);
    try fixture.enqueue(.event, &test_credit);
    try std.testing.expectError(error.TransportFailed, host.poll(0));
    try std.testing.expectEqual(@as(u3, 2), host.security.?.queued);
    try std.testing.expectEqual(@as(u8, 8), host.security.?.peek().?.bytes[0]);
    try std.testing.expectEqual(@as(u32, 0), store.saves);
    try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expectEqual(@as(u8, 8), fixture.captured[8]);
    try std.testing.expectEqual(@as(u32, 0), store.saves);
}

test "host: an ATT response queued behind an SMP PDU survives SMP expiry" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false, .acl_error = error.Busy };
    var host = try pending_pairing(false, &fixture);
    try host.start_security();
    try fixture.acl_response(&.{ 2, 23, 0 }, false);
    try host.poll(0);
    try std.testing.expectEqual(@as(u4, 1), host.tx_count);
    const deadline = host.security.?.deadline;
    fixture.clock_ms = deadline - 1;
    try fixture.enqueue(.event, &test_credit);
    try host.poll(0);
    try std.testing.expect(fixture.acl_error == null and fixture.fragment_count == 0);
    try std.testing.expectEqual(deadline, host.security.?.deadline);

    fixture.clock_ms = deadline;
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expect(host.security.?.state == .timed_out);
    try std.testing.expectEqualSlices(u8, &.{ 3, 23, 0 }, fixture.captured[8..fixture.captured_len]);
    try std.testing.expect(host.tx_count == 0 and host.security.?.queued == 0);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: each SMP PDU kind resets the timer at its submission" {
    const shapes = [_]struct { opcode: u8, length: u8 }{
        .{ .opcode = 1, .length = 7 },     .{ .opcode = 2, .length = 7 },
        .{ .opcode = 3, .length = 17 },    .{ .opcode = 4, .length = 17 },
        .{ .opcode = 5, .length = 2 },     .{ .opcode = 8, .length = 17 },
        .{ .opcode = 9, .length = 8 },     .{ .opcode = 0x0b, .length = 2 },
        .{ .opcode = 0x0c, .length = 65 }, .{ .opcode = 0x0d, .length = 17 },
    };
    for (shapes) |shape| {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false, .send_delay = 1 };
        var host = try pending_pairing(true, &fixture);
        const fragments: usize = if (shape.opcode == 0x0c) 3 else 1;
        host.acl_capacity = 4;
        host.acl_credits = 4;
        const session = &host.security.?;
        session.state = .response;
        session.encrypted = true;
        session.deadline = fixture.clock_ms + fragments * fixture.send_delay;
        session.queue[0] = .{ .len = shape.length, .bytes = @splat(0) };
        session.queue[0].bytes[0] = shape.opcode;
        session.queued = 1;
        try std.testing.expectError(error.Timeout, host.poll(0));
        try std.testing.expectEqual(shape.opcode, fixture.fragments[0][8]);
        try std.testing.expectEqual(fragments, fixture.fragment_count);
        try std.testing.expectEqual(fixture.clock_ms + 30_000, session.deadline);
    }
}

fn delayed_foreground_reply(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
    if (read16(data) != 0x200c) return false;
    for (0..3) |_| try fixture.enqueue(.event, &.{ 0xff, 0 });
    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0c, 0x20, 0 });
    return true;
}

test "host: a foreground reply read over such passes is returned, not Timeout" {
    var fixture: Fixture = .{ .on_command = delayed_foreground_reply, .packet_delay = procedure_timeout_ms + 1 };
    var host = Host.init(fixture.transport());
    try host.scan(false);
    try std.testing.expectEqual(@as(usize, 4), fixture.delivered);
    try std.testing.expect(!host.opcode_lost(0x200c));
}

test "host: a host-owned LE Create Connection's status and Create Connection Cancel's reply read over such passes move the initiation" {
    var fixture: Fixture = .{ .on_command = CommandTimeline.create_early.inject() };
    var host = Host.init(fixture.transport());
    try std.testing.expectError(error.HardwareError, host.connect_address(test_peer, 1, .default));
    for (0..2) |_| try fixture.enqueue(.event, &.{ 0xff, 0 });
    try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 1, 0x0d, 0x20 });
    for (0..3) |_| {
        fixture.clock_ms += procedure_timeout_ms + 1;
        try host.poll(0);
        try std.testing.expect(!host.opcode_lost(0x200d));
    }
    for (0..2) |_| try fixture.enqueue(.event, &.{ 0xff, 0 });
    fixture.on_command = CommandTimeline.sent_early.inject();
    for (0..3) |_| {
        fixture.clock_ms += procedure_timeout_ms + 1;
        try host.poll(0);
        try std.testing.expect(!host.opcode_lost(0x200e));
    }
    try std.testing.expect(host.initiation.?.phase == .orphaned);
    try std.testing.expectEqualSlices(u16, &.{ 0x200d, 0x200e }, fixture.command_trace[0..fixture.commands]);
    try std.testing.expectEqual(@as(usize, 7), fixture.delivered);
}

test "host: a malformed connection complete installs nothing and is not disconnected" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    try fixture.enqueue(.event, test_link[0..17]);
    try std.testing.expectError(error.InvalidPacket, host.poll(0));
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expect(host.connection == null and host.untracked_count == 0);
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
}

test "host: a second link and an unmatched central completion are disconnected by the host" {
    for ([_]bool{ false, true }) |has_link| {
        var fixture: Fixture = .{};
        var host = Host.init(fixture.transport());
        if (has_link) host.connection = 7;
        var extra = test_link;
        extra[4] = 8;
        extra[6] = if (has_link) 1 else 0;
        try fixture.enqueue(.event, &extra);
        for (0..3) |_| try host.poll(0);
        try std.testing.expectEqual(if (has_link) @as(?u16, 7) else null, host.connection);
        try std.testing.expectEqualSlices(u16, &.{8}, fixture.disconnected_handles[0..fixture.disconnections]);
        try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
    }
}

test "host: an untracked-link disconnect goes out while a failing outcome is owed" {
    var fixture: Fixture = .{};
    var host = try init_bonded_host(&fixture, true);
    var extra = test_link;
    extra[4] = 8;
    try fixture.enqueue(.event, &extra);
    try host.poll(0);
    host.owe_security(.{ .epoch = host.connection_epoch, .err = error.SecurityFailed, .state = .final });
    host.security_command = .{ .epoch = host.connection_epoch, .request = .enable_encryption };
    try std.testing.expectError(error.SecurityFailed, host.poll(0));
    try std.testing.expectEqualSlices(u16, &.{8}, fixture.disconnected_handles[0..fixture.disconnections]);
    try std.testing.expect(host.security_command != null and host.security_outcome == null);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: unhandled events and stale-handle packets are ignored by poll" {
    var fixture: Fixture = .{};
    var host = try pending_pairing(false, &fixture);
    try fixture.enqueue(.event, &.{ 0xff, 0 });
    try fixture.enqueue(.event, &.{ 0x3e, 1, 0xff });
    try fixture.enqueue(.event, &.{ 5, 4, 0, 8, 0, 0x13 });
    try fixture.enqueue(.event, &.{ 8, 4, 0, 8, 0, 1 });
    try fixture.enqueue(.event, &.{ 0x30, 3, 0, 8, 0 });
    try fixture.enqueue(.event, &.{ 0x13, 5, 1, 8, 0, 1, 0 });
    var stale_ltk = test_ltk;
    stale_ltk[3] = 8;
    try fixture.enqueue(.event, &stale_ltk);
    try fixture.enqueue(.acl, &.{ 8, 0x20, 5, 0, 1, 0, 4, 0, 0x13 });
    for (0..8) |_| try host.poll(0);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
    try std.testing.expect(host.security.?.state == .idle and host.security_command == null and host.last_encryption_status == null);
    try std.testing.expectEqual(@as(u16, 0), host.acl_credits);
    try std.testing.expectEqual(@as(usize, 8), fixture.delivered);
}

const AdvRace = enum {
    none,
    new_link,
    ended_link,
    untracked_link,

    fn hook(comptime race: AdvRace, comptime event_first: bool) *const fn (*Fixture, []const u8) HCI_Transport.Error!bool {
        return struct {
            fn command(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
                if (read16(data) != 0x200a) return false;
                if (event_first) try events(fixture);
                try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0a, 0x20, 0x12 });
                if (!event_first) try events(fixture);
                return true;
            }
            fn events(fixture: *Fixture) HCI_Transport.Error!void {
                if (race == .none) return;
                var complete = test_link;
                if (race == .untracked_link) complete[4] = 8;
                try fixture.enqueue(.event, &complete);
                if (race == .ended_link) try fixture.enqueue(.event, &test_disconnect);
            }
        }.command;
    }
};

test "host: advertising enable and disable in both orders, with and without a racing link, and with connect then disconnect in the drain" {
    inline for (.{ AdvRace.none, AdvRace.new_link, AdvRace.ended_link }) |race| {
        inline for (.{ false, true }) |event_first| {
            for ([_]bool{ false, true }) |enable| {
                var fixture: Fixture = .{ .on_command = race.hook(event_first), .packet_delay = procedure_timeout_ms + 1 };
                var host = Host.init(fixture.transport());
                host.server = try gatt.Server.init("race");
                const result = if (enable) host.resume_advertising() else host.stop_advertising();
                if (race == .none) {
                    try std.testing.expectError(error.CommandFailed, result);
                } else if (enable) {
                    try std.testing.expectError(error.Busy, result);
                } else try result;
                try std.testing.expectEqual(@as(?u16, if (race == .new_link) 7 else null), host.connection);
                try std.testing.expectEqual(@as(usize, switch (race) {
                    .none => 1,
                    .new_link => 2,
                    .ended_link => 3,
                    else => unreachable,
                }), fixture.delivered);
            }
        }
    }
}

test "host: an untracked peripheral link counts for the advertising race" {
    var fixture: Fixture = .{ .on_command = AdvRace.untracked_link.hook(false) };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    try host.stop_advertising();
    try std.testing.expectEqual(@as(u32, 1), host.peripheral_connections);
    try std.testing.expectEqualSlices(u16, &.{8}, host.untracked[0..host.untracked_count]);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

fn scan_advertisement_failure(comptime local: bool) *const fn (*Fixture, []const u8) HCI_Transport.Error!bool {
    return struct {
        fn send(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
            if (read16(data) != 0x200c or data[3] != 1) return false;
            fixture.scanning = true;
            try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0c, 0x20, 0 });
            try fixture.enqueue(.event, if (local) &test_link else &test_hardware_error);
            return true;
        }
    }.send;
}

test "host: connect_named left early turns scanning off" {
    inline for (.{ false, true }) |local| {
        var fixture: Fixture = .{ .on_command = scan_advertisement_failure(local) };
        var host = Host.init(fixture.transport());
        var store: FailingStore = .{ .fail_load = true };
        if (local) try host.configure_security(store.config());
        try std.testing.expectError(if (local) error.StorageFailed else error.HardwareError, host.connect_named("test", 100, .default));
        if (local) {
            try std.testing.expectEqual(@as(usize, 3), fixture.commands);
        } else {
            try std.testing.expectEqual(@as(usize, 2), fixture.commands);
            try std.testing.expect(fixture.scanning and host.named_scan == .off_owed);
            try host.poll(0);
        }
        try std.testing.expect(host.named_scan == .off and !fixture.scanning);
        try std.testing.expectEqual(@as(usize, 4), fixture.delivered);
    }
}

fn cancel_correlation(comptime enhanced: bool, comptime event_first: bool) *const fn (*Fixture, []const u8) HCI_Transport.Error!bool {
    return struct {
        fn send(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
            switch (read16(data)) {
                0x200d => try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 1, 0x0d, 0x20 }),
                0x200e => {
                    var wrong = test_link;
                    wrong[6] = 0;
                    wrong[4] = 8;
                    wrong[8] = 0xe3;
                    try fixture.enqueue(.event, &wrong);
                    var correct: [33]u8 = @splat(0);
                    correct[0..21].* = test_link;
                    correct[6] = 0;
                    if (enhanced) {
                        correct[1] = 31;
                        correct[2] = 0x0a;
                        correct[30] = 10;
                    }
                    const complete = correct[0 .. @as(usize, correct[1]) + 2];
                    if (event_first) try fixture.enqueue(.event, complete);
                    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0e, 0x20, 0x0c });
                    if (!event_first) try fixture.enqueue(.event, complete);
                },
                else => return false,
            }
            return true;
        }
    }.send;
}

test "host: recovery after a disallowed cancel matches the central completion for the requested peer, with the completion dispatched before the 0x0C (in the Cancel's own wait) and after it (in the drain)" {
    inline for (.{ false, true }) |enhanced| {
        inline for (.{ false, true }) |event_first| {
            for ([_]bool{ false, true }) |named| {
                var fixture: Fixture = .{ .on_command = cancel_correlation(enhanced, event_first) };
                var host = Host.init(fixture.transport());
                if (named) {
                    try host.connect_named("H2-PEER", 1, .default);
                } else try host.connect_address(test_peer, 1, .default);
                try std.testing.expectEqual(@as(?u16, 7), host.connection);
                try std.testing.expectEqualSlices(u16, &.{8}, host.untracked[0..host.untracked_count]);
                try std.testing.expectEqual(@as(usize, if (named) 8 else 4), fixture.delivered);
            }
        }
    }
}

fn cancel_credit_wait(comptime failed: bool) *const fn (*Fixture, []const u8) HCI_Transport.Error!bool {
    return struct {
        const completion = event: {
            var bytes = test_link;
            bytes[6] = 0;
            bytes[3] = if (failed) 0x3e else 0;
            break :event bytes;
        };

        fn command(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
            switch (read16(data)) {
                0x200d => {
                    try fixture.enqueue(.event, &.{ 0x0f, 4, 0, 0, 0x0d, 0x20 });
                    fixture.delayed_response_ms = 2;
                    fixture.delayed_event = &completion;
                    fixture.delayed_followup = &nop;
                },
                0x200e => try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0e, 0x20, 0x0c }),
                else => return false,
            }
            return true;
        }
    }.command;
}

test "host: Create Connection Cancel preserves completion during its credit wait" {
    inline for (.{ false, true }) |failed| {
        for ([_]bool{ false, true }) |named| {
            var fixture: Fixture = .{ .on_command = cancel_credit_wait(failed) };
            var host = Host.init(fixture.transport());
            const result = if (named)
                host.connect_named("H2-PEER", 1, .default)
            else
                host.connect_address(test_peer, 1, .default);
            if (failed) {
                try std.testing.expectError(error.ConnectionFailed, result);
                try std.testing.expect(host.connection == null);
            } else {
                try result;
                try std.testing.expectEqual(@as(?u16, 7), host.connection);
            }
            try std.testing.expectEqualSlices(u16, &.{ 0x200d, 0x200e }, fixture.command_trace[fixture.commands - 2 .. fixture.commands]);
            try std.testing.expectEqual(@as(usize, if (named) 8 else 4), fixture.delivered);
        }
    }
}

test "host: manual scan takes over a host Scan Disable that expires during its wait" {
    const late_disable = [_]u8{ 0x0e, 4, 1, 0x0c, 0x20, 0 };
    for ([_]bool{ false, true }) |enable| {
        var fixture: Fixture = .{ .delayed_response_ms = 1, .delayed_event = &late_disable };
        var host = Host.init(fixture.transport());
        host.command_credits = 0;
        host.named_scan = .off_submitted;
        host.command_slot = .{ .submitted = .{ .opcode = 0x200c, .owner = .host, .deadline = fixture.clock_ms, .effect = .scan_off } };
        try host.scan(enable);
        try std.testing.expectEqual(enable, fixture.scanning);
        try std.testing.expectEqual(Scan.off, host.named_scan);
        try std.testing.expect(!host.opcode_lost(0x200c));
        if (enable) try host.poll(0); // Ignore the advertised name on the manual scan.
        try std.testing.expectError(error.Timeout, host.poll(0));
        try std.testing.expectEqual(@as(usize, if (enable) 3 else 1), fixture.commands);
        try std.testing.expectEqual(@as(usize, if (enable) 5 else 2), fixture.delivered);
        try std.testing.expectEqual(enable, fixture.scanning);
    }
}

fn later_same_name(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
    if (read16(data) != 0x200c or data[3] != 0) return false;
    try fixture.enqueue(.event, &.{ 0x3e, 21, 2, 1, 4, 0, 9, 8, 7, 6, 5, 4, 9, 8, 9, 'H', '2', '-', 'P', 'E', 'E', 'R', 0xc4 });
    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0c, 0x20, 0 });
    return true;
}

test "host: connect_named keeps its selected peer through scan shutdown" {
    var fixture: Fixture = .{ .on_command = later_same_name };
    var host = Host.init(fixture.transport());
    try host.connect_named("H2-PEER", 100, .default);
    try std.testing.expectEqualSlices(u8, &test_peer.address, fixture.last_command[9..15]);
    try std.testing.expectEqual(@as(usize, 7), fixture.delivered);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
}

test "host: write without response and notify report acceptance before a later link end in the same pass" {
    for ([_]bool{ false, true }) |notify| {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false, .acl_error = error.Busy };
        var host = Host.init(fixture.transport());
        host.connection = 7;
        host.acl_capacity = 1;
        host.acl_credits = 1;
        host.server = try gatt.Server.init("accept");
        host.server.?.subscribed = true;
        try fixture.enqueue(.event, &test_disconnect);
        try wait_own_frame(&host, notify);
        try std.testing.expect(host.connection == null);
        try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
        try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
        try std.testing.expectEqual(@as(usize, 1), fixture.receive_calls);
    }
}

test "host: disconnect skips sending after the targeted link ends during its credit wait" {
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.command_credits = 0;
    try fixture.enqueue(.event, &test_disconnect);
    try fixture.enqueue(.event, &test_link);
    try fixture.enqueue(.event, &nop);
    try host.disconnect();
    try std.testing.expectEqual(@as(usize, 1), fixture.delivered);
    try std.testing.expectEqual(@as(usize, 0), fixture.commands);
    try host.poll(0);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
}

fn failed_scan_cleanup(comptime original: Error) *const fn (*Fixture, []const u8) HCI_Transport.Error!bool {
    return struct {
        fn command(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
            if (read16(data) != 0x200c) return false;
            if (data[3] == 1) {
                fixture.scanning = true;
                try fixture.enqueue(.event, &.{ 0x0e, 4, 0, 0x0c, 0x20, 0 });
                var incoming = test_link;
                if (original == error.NoBuffer) {
                    incoming[6] = 0;
                    incoming[4] = 10;
                }
                try fixture.enqueue(.event, &incoming);
                try fixture.enqueue(.event, &nop);
            } else try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0c, 0x20, 0x0c });
            return true;
        }
    }.command;
}

test "host: scan cleanup preserves advertisement wait NoBuffer and StorageFailed" {
    inline for (.{ error.NoBuffer, error.StorageFailed }) |original| {
        var fixture: Fixture = .{ .on_command = failed_scan_cleanup(original) };
        var host = Host.init(fixture.transport());
        var store: FailingStore = .{ .fail_load = true };
        try host.configure_security(store.config());
        if (original == error.NoBuffer) {
            host.untracked = .{ 8, 9 };
            host.untracked_count = 2;
        }
        try std.testing.expectError(original, host.connect_named("test", 100, .default));
        try std.testing.expectEqualSlices(u16, &.{ 0x200b, 0x200c, 0x200c }, fixture.command_trace[0..fixture.commands]);
        try std.testing.expectEqual(@as(usize, 5), fixture.delivered);
        try std.testing.expect(host.named_scan == .off and host.command_slot == .free);
        try std.testing.expectEqual(@as(u8, 0x0c), host.last_hci_status);
    }
}

test "host: crossing Security Request renews the timer without restarting a central job" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var provider: smp.TestCrypto = .{ .counter = 1, .steps_per_job = 12 };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.central = true;
    host.security = .init(provider.config(), true, @splat(0), test_bond.peer);
    try host.start_security();
    try queue_smp(&fixture, &.{ 2, 3, 0, 8, 16, 0, 0 });
    try host.poll(0);
    const deadline = host.security.?.deadline;
    fixture.clock_ms = deadline - 1;
    try fixture.enqueue(.acl, &peer_security_request);
    try host.poll(0);
    try std.testing.expectEqual(fixture.clock_ms + 30_000, host.security.?.deadline);
    fixture.clock_ms = deadline;
    try std.testing.expectError(error.Timeout, host.poll(0));
    try std.testing.expectEqual(smp.State.key_pair, host.security.?.state);
    try std.testing.expectEqual(@as(usize, 2), provider.steps);
    try std.testing.expectEqual(@as(usize, 0), provider.cancels);
    try std.testing.expectEqual(@as(u8, 0), host.security.?.held.len);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: Pairing Request and Keypress Notification renew the SMP timer at reception" {
    var fixture: Fixture = .{};
    var provider: smp.TestCrypto = .{ .counter = 1 };
    var host = Host.init(fixture.transport());
    host.connection = 7;
    host.security = .init(provider.config(), false, @splat(0), test_bond.peer);
    try host.start_security();
    const original = host.security.?.deadline;
    fixture.clock_ms += 100;
    try queue_smp(&fixture, &.{ 1, 3, 0, 8, 16, 0, 0 });
    try host.poll(0);
    try std.testing.expectEqual(original + 100, host.security.?.deadline);
    try std.testing.expectEqual(smp.State.key_pair, host.security.?.state);
    fixture.clock_ms += 100;
    try queue_smp(&fixture, &.{ 0x0e, 0 });
    try host.poll(0);
    try std.testing.expectEqual(original + 200, host.security.?.deadline);
    try std.testing.expectEqual(smp.State.public_key, host.security.?.state);
    try std.testing.expectEqual(@as(usize, 2), fixture.delivered);
}

test "host: an expired ATT bearer drops queued notifications, responses and confirmations and leaves SMP usable" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_pairing(false, &fixture);
    host.server = try gatt.Server.init("ATT");
    host.server.?.subscribed = true;

    // Queue the tick notification and an explicit notification with no credit.
    try host.tick();
    var notification: [gatt.mtu]u8 = undefined;
    try host.queue_frame(4, host.server.?.notification(&notification), .{}, false, host.new_ticket());
    try fixture.acl_response(&.{ 0x0a, gatt.value_handle, 0 }, false);
    try fixture.acl_response(&.{ 0x1d, 1, 0, 'x' }, false);
    try host.poll(0);
    try host.poll(0);
    try std.testing.expectEqual(@as(u4, 4), host.tx_count);
    for ([_]u8{ 0x1b, 0x1b, 0x0b, 0x1e }, 0..) |opcode, i|
        try std.testing.expectEqual(opcode, host.tx[i].bytes[4]);

    // The queued frames predate an accepted ATT request's timeout.
    host.att_timed_out = true;
    try fixture.enqueue(.event, &test_credit);
    try host.poll(0);
    try std.testing.expectEqual(@as(usize, 0), fixture.fragment_count);
    try std.testing.expectEqual(@as(u4, 0), host.tx_count);
    try std.testing.expectEqual(@as(u16, 1), host.acl_credits);
    try host.start_security();
    try std.testing.expectEqual(@as(u8, 0x0b), fixture.captured[8]);
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
}

test "host: ATT timeout prevents new notifications, responses and confirmations until reconnect" {
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var host = try pending_pairing(false, &fixture);
    host.acl_credits = 1;
    host.server = try gatt.Server.init("ATT");
    host.server.?.subscribed = true;
    var bytes: [10]u8 = undefined;
    try std.testing.expectError(error.Timeout, host.read(gatt.value_handle, &bytes));
    try std.testing.expect(host.att_timed_out);
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    try fixture.enqueue(.event, &test_credit);
    try fixture.acl_response(&.{ 0x0a, gatt.value_handle, 0 }, false);
    try fixture.acl_response(&.{ 0x1d, 1, 0, 'x' }, false);
    try std.testing.expect(!try host.notify());
    try host.tick();
    for (0..3) |_| try host.poll(0);
    try std.testing.expectEqual(@as(u4, 0), host.tx_count);
    try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
    try fixture.enqueue(.event, &test_disconnect);
    try fixture.enqueue(.event, &test_link);
    try host.poll(0);
    try host.poll(0);
    try fixture.acl_response(&.{ 0x1d, 1, 0, 'x' }, false);
    try host.poll(0);
    try std.testing.expectEqual(@as(u8, 0x1e), fixture.captured[8]);
}

test "host: connect_named disables a running host-owned scan before setting scan parameters" {
    var fixture: Fixture = .{ .on_command = scan_enable_error(null) };
    var host = Host.init(fixture.transport());
    // The earlier on command's reply will reach the next call.
    try std.testing.expectError(error.HardwareError, host.connect_named("peer", 100, .default));
    try std.testing.expect(fixture.scanning);
    try std.testing.expectEqual(Scan.off_owed, host.named_scan);
    fixture.on_command = null;
    try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0c, 0x20, 0 });
    try host.connect_named("H2-PEER", 100, .default);
    try std.testing.expectEqualSlices(u16, &.{ 0x200b, 0x200c, 0x200c, 0x200b, 0x200c, 0x200c, 0x200d }, fixture.command_trace[0..fixture.commands]);
    try std.testing.expectEqual(@as(?u16, 7), host.connection);
    try std.testing.expectEqual(@as(usize, 10), fixture.delivered);
}

fn scan_disable_failure(comptime failure: Error) *const fn (*Fixture, []const u8) HCI_Transport.Error!bool {
    return struct {
        fn command(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
            if (read16(data) != 0x200c) return false;
            if (data[3] == 1) {
                fixture.scanning = true;
                try fixture.enqueue(.event, &.{ 0x0e, 4, 1, 0x0c, 0x20, 0 });
                return true;
            }
            switch (failure) {
                error.HardwareError => try fixture.enqueue(.event, &test_hardware_error),
                error.StorageFailed => try fixture.enqueue(.event, &test_link),
                error.TransportFailed => {
                    fixture.receive_error = error.TransportFailed;
                    fixture.receive_error_after = fixture.delivered;
                },
                else => unreachable,
            }
            return true;
        }
    }.command;
}

test "host: discovery timeout returns a fatal or local Scan Disable error" {
    inline for (.{ error.HardwareError, error.StorageFailed, error.TransportFailed }) |failure| {
        var fixture: Fixture = .{ .on_command = scan_disable_failure(failure) };
        var host = Host.init(fixture.transport());
        var store: FailingStore = .{ .fail_load = true };
        try host.configure_security(store.config());
        try std.testing.expectError(failure, host.connect_named("missing", 1, .default));
        try std.testing.expectEqualSlices(u16, &.{ 0x200b, 0x200c, 0x200c }, fixture.command_trace[0..fixture.commands]);
        try std.testing.expectEqual(@as(usize, if (failure == error.TransportFailed) 2 else 3), fixture.delivered);
        try std.testing.expectEqual(Scan.off_owed, host.named_scan);
        try std.testing.expect(host.command_slot.submitted.owner == .host);
    }
}

test "host: discovery timeout reports a controller reset during Scan Disable" {
    const Hook = struct {
        fn advertisement(context: ?*anyopaque, _: *const Advertisement) void {
            const host: *Host = @ptrCast(@alignCast(context.?));
            host.lost.set(Host.opcode_index(0x0c03).?);
        }
        fn command(fixture: *Fixture, data: []const u8) HCI_Transport.Error!bool {
            if (read16(data) == 0x200c and data[3] == 1) {
                fixture.delayed_response_ms = 2;
                fixture.delayed_event = &reset_complete;
            }
            return false;
        }
    };
    var fixture: Fixture = .{ .on_command = Hook.command };
    var host = Host.init(fixture.transport());
    host.on_advertisement = Hook.advertisement;
    host.advertisement_context = &host;
    try std.testing.expectError(error.ControllerReset, host.connect_named("missing", 1, .default));
    try std.testing.expectEqual(@as(usize, 4), fixture.delivered);
    try std.testing.expectEqual(Scan.off, host.named_scan);
    try std.testing.expect(!host.controller_reset);
    try std.testing.expectError(error.Timeout, host.poll(0));
}

test "host: secure drains an owed CommandFailed after SMP expires" {
    var fixture: Fixture = .{ .on_command = unsupported_command };
    var host = try init_bonded_host(&fixture, true);
    try host.start_security();
    try fixture.enqueue(.event, &encryption_status_failed);
    _ = try host.pass(.procedure, 0, fixture.clock_ms);
    host.security.?.state = .timed_out;
    try fixture.enqueue(.event, &nop);
    try fixture.enqueue(.event, &.{ 0x0e, 3, 2, 0, 0 });
    try std.testing.expectError(error.CommandFailed, host.secure());
    try std.testing.expectEqual(@as(u8, 2), host.command_credits);
    try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
    try std.testing.expect(host.security_outcome == null);
}

test "host: secure stays joined to an unresolved security command after SMP expires" {
    const Ending = enum { deadline, link_end, encryption_event };
    for ([_]u16{ 0x2019, 0x201a }) |opcode| {
        for (std.enums.values(Ending)) |ending| {
            var fixture: Fixture = .{ .on_command = unsupported_command };
            var host = try init_bonded_host(&fixture, opcode == 0x2019);
            if (opcode == 0x2019) try host.start_security() else try submit_ltk(&host, &fixture);
            try expire_security_reply(&host, &fixture);
            host.security.?.state = .timed_out;
            const began = fixture.clock_ms;
            const delivered = fixture.delivered;
            switch (ending) {
                .link_end => try fixture.enqueue(.event, &test_disconnect),
                .encryption_event => try fixture.enqueue(.event, &encryption_failed),
                .deadline => {},
            }
            try std.testing.expectError(switch (ending) {
                .link_end => error.Disconnected,
                .encryption_event => error.Timeout,
                .deadline => error.SecurityTimeout,
            }, host.secure());
            try std.testing.expectEqual(delivered + @intFromBool(ending != .deadline), fixture.delivered);
            if (ending == .deadline) {
                try std.testing.expectEqual(began + 30_000, fixture.clock_ms);
                try std.testing.expectEqual(error.SecurityTimeout, host.security_outcome.?.err);
            } else try std.testing.expect(host.security_outcome == null);
        }
    }
}

test "host: a valid new ACL start replaces a partial ATT or SMP SDU" {
    for ([_]bool{ false, true }) |smp_channel| {
        var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
        var host = try pending_pairing(smp_channel, &fixture);
        host.acl_credits = 1;
        const cid: u8 = if (smp_channel) 6 else 4;
        try fixture.enqueue(.acl, &.{ 7, 0x20, 6, 0, 9, 0, cid, 0, 0xaa, 0xbb });
        try host.poll(0);
        try std.testing.expectEqual(@as(usize, 6), host.rx_len);
        try fixture.enqueue(.acl, &.{ 7, 0x20, 6, 0, 1, 0, cid, 0, 0xcc, 0xdd });
        try std.testing.expectError(error.InvalidPacket, host.poll(0));
        try std.testing.expectEqual(@as(usize, 6), host.rx_len);
        if (smp_channel) {
            try fixture.enqueue(.acl, &peer_security_request);
        } else try fixture.acl_response(&.{ 2, 23, 0 }, false);
        try host.poll(0);
        try std.testing.expectEqual(@as(usize, 0), host.rx_len);
        try std.testing.expectEqual(@as(usize, 0), host.rx_expected);
        try std.testing.expectEqual(@as(usize, 3), fixture.delivered);
        try std.testing.expectEqual(@as(usize, 1), fixture.fragment_count);
        try std.testing.expectEqual(@as(u16, cid), read16(fixture.captured[6..8]));
        try std.testing.expectEqual(@as(u8, if (smp_channel) 1 else 3), fixture.captured[8]);
    }
}

test "BLE observations preserve direct assignment of the ATT callback" {
    const Trace = struct {
        var value: ?u8 = null;

        fn packet(_: *const Host, tx: bool, pdu: []const u8) void {
            if (!tx) value = pdu[3];
        }
    };
    Trace.value = null;
    var fixture: Fixture = .{};
    var host = Host.init(fixture.transport());
    host.on_att_packet = Trace.packet;
    host.connection = 7;
    host.peer_notify = 6;
    try fixture.acl_response(&.{ 0x1b, 6, 0, 0xa1 }, false);
    try host.poll(0);
    try std.testing.expectEqual(@as(?u8, 0xa1), Trace.value);
}

test "BLE observations reuse storage without redirecting an old transport" {
    if (!observe_packets) return error.SkipZigTest;
    var storage: Observations = .{};
    var previous: Fixture = .{ .command_error = error.NotEnabled };
    var replacement: Fixture = .{};
    const old = Host.init_observing(previous.transport(), &storage).hci();
    const fresh = Host.init_observing(replacement.transport(), &storage).hci();

    const command = &.{ 3, 0x0c, 0 };
    try fresh.send_command(command);
    try std.testing.expectError(error.NotEnabled, old.send_command(command));
    try std.testing.expectError(error.Timeout, old.receive(0));
    try std.testing.expectEqual(@as(usize, 1), replacement.commands);
    _ = try fresh.receive(0);
}

test "BLE observations for echo peers deliver discovery timestamps and notification values" {
    if (!wire.observe_discovery) return error.SkipZigTest;
    const Probe = struct {
        var value: ?u8 = null;

        fn advertisement(context: ?*anyopaque, ad: *const Advertisement) void {
            const stamp: *?u64 = @ptrCast(@alignCast(context.?));
            stamp.* = ad.received_us;
        }

        fn notification(data: []const u8) void {
            value = data[0];
        }
    };
    Probe.value = null;
    var fixture: Fixture = .{};
    var stamp: ?u64 = null;
    var observations: Observations = .{ .on_notification = Probe.notification };
    var host = Host.init_observing(fixture.transport(), &observations);
    host.on_advertisement = Probe.advertisement;
    host.advertisement_context = &stamp;
    host.connection = 7;
    host.peer_notify = 6;
    try fixture.enqueue(.event, &.{ 0x3e, 12, 2, 1, 0, 0, 1, 2, 3, 4, 5, 6, 0, 0xc0 });
    fixture.queue[0].packet.received_us = 150;
    try fixture.acl_response(&.{ 0x1b, 6, 0, 0xa1 }, false);
    try host.poll(0);
    try host.poll(0);
    try std.testing.expectEqual(@as(?u64, 150), stamp);
    try std.testing.expectEqual(@as(?u8, 0xa1), Probe.value);
}

test "BLE observations use the final fragment receipt time for ATT writes" {
    if (!wire.observe_probe_writes) return error.SkipZigTest;
    const Probe = struct {
        var count: usize = 0;
        var stamps: [2]?u64 = @splat(null);
        var tags: [2]u8 = @splat(0);

        fn write(value: []const u8, received_us: ?u64) void {
            tags[count] = value[0];
            stamps[count] = received_us;
            count += 1;
        }
    };
    Probe.count = 0;
    var fixture: Fixture = .{ .capture_only = true, .capture_ack = false };
    var observations: Observations = .{ .on_value_write = Probe.write };
    var host = Host.init_observing(fixture.transport(), &observations);
    host.connection = 7;
    host.server = .{};
    host.acl_capacity = 1;
    try fixture.enqueue(.acl, &.{ 7, 0x20, 5, 0, 4, 0, 4, 0, 0x12 });
    fixture.queue[0].packet.received_us = 100;
    try fixture.enqueue(.acl, &.{ 7, 0x10, 3, 0, gatt.value_handle, 0, 0xa1 });
    fixture.queue[1].packet.received_us = 110;
    try fixture.enqueue(.acl, &.{ 7, 0x20, 8, 0, 4, 0, 4, 0, 0x52, gatt.value_handle, 0, 0xb2 });
    fixture.queue[2].packet.received_us = 210;
    try host.poll(0);
    try std.testing.expectEqual(0, Probe.count);
    try host.poll(0);
    try host.poll(0);
    try std.testing.expectEqual(2, Probe.count);
    try std.testing.expectEqual([2]u8{ 0xa1, 0xb2 }, Probe.tags);
    try std.testing.expectEqual([2]?u64{ 110, 210 }, Probe.stamps);
}
