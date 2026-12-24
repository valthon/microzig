//! Per-key counters, TX seal history and enhanced ACK probing shared by MAC drivers.
const std = @import("std");
const codec = struct {
    const ack = @import("ack.zig");
    const ccm = @import("ccm.zig");
    const frame = @import("frame.zig");
};
const Interface = @import("../base/IEEE802154_Radio.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const PayloadDigest = [Sha256.digest_length]u8;

pub const Key = struct {
    bytes: [16]u8 = @splat(0),
    next: u32 = 0,
    has_been_current: bool = false,
    identity: u64 = 0,

    pub fn available(self: *const Key) ?u32 {
        return if (self.next == std.math.maxInt(u32)) null else self.next;
    }

    pub fn take(self: *Key) ?TakenCounter {
        const counter = self.available() orelse return null;
        self.next = counter + 1;
        return .{ .key_identity = self.identity, .counter = counter };
    }
};

pub const TakenCounter = struct {
    key_identity: u64,
    counter: u32,
};

pub const Keys = struct {
    index: u8 = 0,
    slots: [3]Key = @splat(.{}),
    aliases: [3]u2 = .{ 0, 1, 2 },
    latest_identity: u64 = 0,

    pub fn wipe(self: *Keys) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&self.slots));
        self.index = 0;
    }

    pub fn install(self: *Keys, incoming: *const Interface.MacKeys) Interface.Error!void {
        if (incoming.index > 128) return error.InvalidArgument;
        if (incoming.index == 0) {
            self.wipe();
            return;
        }

        var next: Keys = .{ .index = incoming.index, .latest_identity = self.latest_identity };
        defer next.wipe();
        const bytes = [_]*const [16]u8{ &incoming.previous, &incoming.current, &incoming.next };
        for (bytes, 0..) |key, i| {
            // Multiple indexes can name the same AES key. They must draw
            // from the same counter since the key index is not in the nonce.
            const match = for (bytes[0..i], 0..) |earlier, j| {
                if (std.mem.eql(u8, key, earlier)) break j;
            } else i;
            next.aliases[i] = @intCast(match);
            const slot = &next.slots[match];
            if (match == i) {
                slot.bytes = key.*;
                slot.next = incoming.frame_counter;
                if (self.index != 0) {
                    for (self.aliases) |old_index| {
                        const old = &self.slots[old_index];
                        if (!std.mem.eql(u8, &old.bytes, key)) continue;
                        slot.next = old.next;
                        slot.has_been_current = old.has_been_current;
                        slot.identity = old.identity;
                        break;
                    }
                }
            }
            if (slot.identity == 0) {
                next.latest_identity += 1;
                slot.identity = next.latest_identity;
            }
            if (i == 1) slot.has_been_current = true;
        }
        self.wipe();
        self.* = next;
    }

    pub fn lookup(self: *Keys, index: u8) ?*Key {
        if (self.index == 0) return null;
        const previous: u8 = if (self.index == 1) 128 else self.index - 1;
        const next: u8 = if (self.index == 128) 1 else self.index + 1;
        const position: usize = if (index == previous) 0 else if (index == self.index) 1 else if (index == next) 2 else return null;
        const key = &self.slots[self.aliases[position]];
        return if (key.has_been_current) key else null;
    }

    pub fn raise(self: *Keys, counter: u32) void {
        if (self.lookup(self.index)) |key| key.next = @max(key.next, counter);
    }

    /// Return a counter after proving its command did not transmit.
    pub fn return_counter(self: *Keys, index: u8, taken: TakenCounter) bool {
        const key = self.lookup(index) orelse return false;
        if (key.identity != taken.key_identity or key.next != @as(u64, taken.counter) + 1) return false;
        key.next = taken.counter;
        return true;
    }
};

const Probe = struct { peer: Interface.Peer, metrics: Interface.LinkMetrics };

const tx_history_capacity = 8;
const TxSeal = struct {
    key_identity: u64 = 0,
    counter: u32 = 0,
    header_fingerprint: u64 = 0,
    payload_digest: PayloadDigest = @splat(0),
};

pub const State = struct {
    keys: Keys = .{},
    tx_history: [tx_history_capacity]TxSeal = @splat(.{}),
    tx_history_next: usize = 0,
    csl: ?Interface.Csl = null,
    sample_us: u64 = 0,
    probes: [16]?Probe = @splat(null),

    pub fn wipe(self: *State) void {
        self.keys.wipe();
        self.* = .{};
    }

    pub fn record_tx_seal(self: *State, key: *const Key, counter: u32, header: []const u8, counter_offset: usize, digest: *const PayloadDigest) void {
        const entry = &self.tx_history[self.tx_history_next];
        entry.key_identity = key.identity;
        entry.counter = counter;
        entry.header_fingerprint = tx_header_fingerprint(key, header, counter_offset);
        entry.payload_digest = digest.*;
        self.tx_history_next = (self.tx_history_next + 1) % tx_history_capacity;
    }

    fn matches_tx_seal(self: *const State, key: *const Key, counter: u32, fingerprint: u64, digest: *const PayloadDigest) bool {
        for (&self.tx_history) |*entry| {
            if (entry.key_identity == key.identity and entry.counter == counter and
                entry.header_fingerprint == fingerprint and std.mem.eql(u8, &entry.payload_digest, digest))
                return true;
        }
        return false;
    }

    pub fn set_probe(self: *State, peer: Interface.Peer, metrics: Interface.LinkMetrics) Interface.Error!void {
        const count = @popCount(@as(u8, @bitCast(metrics)) & 7);
        if (count > 2) return error.InvalidArgument;
        var empty: ?*?Probe = null;
        for (&self.probes) |*entry| {
            if (entry.*) |*probe| {
                if (!std.mem.eql(u8, &probe.peer.extended, &peer.extended)) continue;
                entry.* = if (count == 0) null else .{ .peer = peer, .metrics = metrics };
                return;
            } else if (empty == null) empty = entry;
        }
        if (count == 0) return error.NotFound;
        const entry = empty orelse return error.NoSpace;
        entry.* = .{ .peer = peer, .metrics = metrics };
    }

    pub fn probe_for(self: *const State, address: *const ?Interface.Address, rx: *const Interface.RxFrame, sensitivity_dbm: i8, result: *codec.ack.Probing) ?*const codec.ack.Probing {
        for (&self.probes) |*entry| {
            const probe = if (entry.*) |*probe| probe else continue;
            if (!codec.frame.peer_matches(&probe.peer, address)) continue;
            result.* = .{
                .peer = &probe.peer,
                .metrics = probe.metrics,
                .lqi = rx.lqi,
                .rssi_dbm = rx.rssi,
                .sensitivity_dbm = sensitivity_dbm,
            };
            return result;
        }
        return null;
    }
};

fn tx_header_fingerprint(key: *const Key, header: []const u8, counter_offset: usize) u64 {
    // Hash the authenticated header around the counter.
    var hash = std.crypto.auth.siphash.SipHash64(2, 4).init(&key.bytes);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hash));
    hash.update(header[0..counter_offset]);
    hash.update(header[counter_offset + 4 ..]);
    return hash.finalInt();
}

pub const TxPlan = struct {
    sequence: ?u8 = null,
    possible_data_request: bool = false,
    version_2: bool = false,
    security: Interface.TxSecurity = .none,
    aux: usize = 0,
    level: u3 = 0,
    index: u8 = 0,
    resend_counter: ?u32 = null,
    payload: usize = 0,
    payload_digest: PayloadDigest = undefined,
    mic: usize = 0,
    csl_offset: ?usize = null,
    sealed: [Interface.max_frame_len]u8 = undefined,
    sealed_ok: bool = false,
    key_identity: u64 = 0,
    sent_header_len: usize = 0,

    pub fn live_key(self: *const TxPlan, keys: *Keys) ?*Key {
        const key = keys.lookup(self.index) orelse return null;
        return if (key.identity == self.key_identity) key else null;
    }

    pub fn counter_at_launch(self: *const TxPlan, key: *const Key) ?u32 {
        return self.resend_counter orelse key.available();
    }

    /// Inspect caller-owned bytes before taking the radio mask. Key binding
    /// and resend admission happen under the mask in admit().
    pub fn prepare(bytes: []const u8, security: Interface.TxSecurity) Interface.Error!TxPlan {
        return prepare_hashed(bytes, security, struct {
            fn sha256(input: []const u8, digest: *PayloadDigest) void {
                Sha256.hash(input, digest, .{});
            }
        }.sha256);
    }

    /// `prepare` with the port's SHA-256, for a chip that has an accelerator.
    pub fn prepare_hashed(
        bytes: []const u8,
        security: Interface.TxSecurity,
        comptime sha256: fn (input: []const u8, digest: *PayloadDigest) void,
    ) Interface.Error!TxPlan {
        if (bytes.len < 2 or bytes.len > Interface.max_frame_len) return error.InvalidFrame;
        const version_2 = bytes[1] & 0x30 == 0x20;
        if (!version_2 and bytes.len < 3) return error.InvalidFrame;
        const parsed = if (version_2 or security != .none or bytes[0] & 0x20 != 0)
            codec.frame.parse(bytes) catch return error.InvalidFrame
        else
            return .{};
        var plan: TxPlan = .{
            .security = security,
            .sequence = if (parsed.requests_ack()) parsed.sequence else null,
            .possible_data_request = parsed.frame_type == .command and (parsed.security_enabled or
                (!parsed.payload_ies_present and parsed.payload_offset < parsed.payload_end and bytes[parsed.payload_offset] == 4)),
            .version_2 = version_2,
            .payload = parsed.payload_offset,
            .mic = parsed.payload_end,
        };
        if (parsed.ack_requested and plan.sequence == null and !version_2) return error.InvalidFrame;
        if (security != .none) {
            const aux = parsed.security orelse return error.InvalidFrame;
            const index = aux.key_index orelse return error.InvalidFrame;
            const counter = aux.counter orelse return error.InvalidFrame;
            if (aux.key_mode != 1 or codec.ccm.mic_len(aux.level) == 0) return error.InvalidFrame;
            plan.aux = parsed.auxiliary_offset;
            plan.level = aux.level;
            plan.index = index;
            plan.resend_counter = if (security == .keep_counter) counter else null;
            // A collision would allow different plaintext to reuse a
            // nonce. Keep the full cryptographic digest.
            sha256(bytes[plan.payload..plan.mic], &plan.payload_digest);
        }

        if (security != .none or !parsed.security_enabled) {
            var ies = parsed.header_ies;
            while (codec.frame.next_header_ie(&ies) catch unreachable) |ie| {
                if (ie.id == codec.frame.csl_ie_id and (ie.bytes.len == 4 or ie.bytes.len == 6)) {
                    plan.csl_offset = @intFromPtr(ie.bytes.ptr) - @intFromPtr(bytes.ptr);
                    break;
                }
            }
        }
        return plan;
    }

    /// The header of a resend, hashed with the key that it named then.
    pub const Fingerprint = struct { key_identity: u64, value: u64 };

    /// Hash a resend's header before the radio mask, for `admit_hashed`. Only
    /// the caller may install keys meanwhile.
    pub fn hash_header(self: *const TxPlan, state: *State, bytes: []const u8) ?Fingerprint {
        if (self.resend_counter == null) return null;
        const key = state.keys.lookup(self.index) orelse return null;
        return .{ .key_identity = key.identity, .value = tx_header_fingerprint(key, bytes[0..self.payload], self.aux + 1) };
    }

    pub fn admit(self: *TxPlan, state: *State, bytes: []const u8) Interface.Error!void {
        return self.admit_hashed(state, bytes, null);
    }

    pub inline fn admit_hashed(self: *TxPlan, state: *State, bytes: []const u8, hashed: ?*const Fingerprint) Interface.Error!void {
        if (self.security == .none) return;
        const key = state.keys.lookup(self.index) orelse return error.InvalidFrame;
        self.key_identity = key.identity;
        if (self.resend_counter) |counter| {
            const known = if (hashed) |known| if (known.key_identity == key.identity) known.value else null else null;
            const fingerprint = known orelse tx_header_fingerprint(key, bytes[0..self.payload], self.aux + 1);
            if (state.matches_tx_seal(key, counter, fingerprint, &self.payload_digest)) {
                self.csl_offset = null;
                return;
            }
            self.resend_counter = null;
        }
        if (key.available() == null) return error.InvalidFrame;
        self.security = .assign_counter;
    }
};

test "counter return requires the same live key and an untouched next counter" {
    const expect = std.testing.expect;
    const equal = std.testing.expectEqual;
    var keys: Keys = .{};
    var input: Interface.MacKeys = .{
        .index = 1,
        .previous = @splat(1),
        .current = @splat(2),
        .next = @splat(3),
        .frame_counter = 10,
    };
    try keys.install(&input);
    const returned = keys.lookup(1).?.take().?;
    try expect(keys.return_counter(1, returned));
    try equal(@as(u32, 10), keys.lookup(1).?.next);
    const raised = keys.lookup(1).?.take().?;
    keys.raise(15);
    try expect(!keys.return_counter(1, raised));
    const older = keys.lookup(1).?.take().?;
    const newer = keys.lookup(1).?.take().?;
    try expect(!keys.return_counter(1, older));
    try expect(keys.return_counter(1, newer));
    const replaced = keys.lookup(1).?.take().?;
    input.current = @splat(4);
    input.frame_counter = replaced.counter + 1;
    try keys.install(&input);
    try expect(!keys.return_counter(1, replaced));
    try equal(input.frame_counter, keys.lookup(1).?.next);
}

test "a resend's hash counts only for the key it was made with" {
    const equal = std.testing.expectEqual;
    // Version 2 with extended addresses, level 3 and key index 1.
    const header = [_]u8{ 0x29, 0xec, 9, 0x34, 0x12 } ++ @as([8]u8, @splat(2)) ++ @as([8]u8, @splat(1)) ++ [_]u8{ 0x0b, 10, 0, 0, 0, 1 };
    const bytes = header ++ @as([20]u8, @splat(0xda));
    var input: Interface.MacKeys = .{
        .index = 1,
        .previous = @splat(1),
        .current = @splat(2),
        .next = @splat(3),
        .frame_counter = 11,
    };
    for ([_]bool{ false, true }) |replaced| {
        var state: State = .{};
        try state.keys.install(&input);
        var plan: TxPlan = try .prepare(&bytes, .keep_counter);
        const key = state.keys.lookup(1).?;
        state.record_tx_seal(key, 10, bytes[0..plan.payload], plan.aux + 1, &plan.payload_digest);
        const hashed = plan.hash_header(&state, &bytes).?;
        if (replaced) {
            input.current = @splat(4);
            try state.keys.install(&input);
        }
        // The seal of the old key does not make this a resend with the new one.
        try plan.admit_hashed(&state, &bytes, &hashed);
        try equal(if (replaced) null else @as(?u32, 10), plan.resend_counter);
        try equal(state.keys.lookup(1).?.identity, plan.key_identity);
    }
    const first: TxPlan = try .prepare(&bytes, .assign_counter);
    var state: State = .{};
    try equal(null, first.hash_header(&state, &bytes));
}
