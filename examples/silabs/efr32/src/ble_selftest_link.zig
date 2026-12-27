//! Shared by the H2 and MG24. Each board has one foreground host.
const std = @import("std");
const drivers = if (@import("builtin").is_test) @import("drivers") else @import("microzig").drivers;
const api = drivers.ble.host;
pub const plan = @import("ble_selftest_plan.zig");

pub fn poll(host: *api.Host) !void {
    host.poll(5) catch |err| switch (err) {
        error.Timeout => {},
        error.Disconnected => if (host.connection != null) return err,
        else => return err,
    };
}

pub fn value(host: *const api.Host) []const u8 {
    const server = &host.server.?;
    return server.value[0..server.value_len];
}

pub fn readback(host: *api.Host, handle: u16, want: []const u8) !void {
    var data: [20]u8 = undefined;
    const n = try host.read(handle, &data);
    if (!std.mem.eql(u8, data[0..n], want)) return error.Readback;
}

var sequence: plan.Sequence = .{};

// Observe even a notification interleaved with the subscription response.
fn observe(host: *const api.Host, tx: bool, pdu: []const u8) void {
    if (tx or pdu.len == 0 or pdu[0] != 0x1b) return;
    if (pdu.len < 3 or std.mem.readInt(u16, pdu[1..3], .little) != host.peer_notify) {
        sequence.wrong = true;
        return;
    }
    sequence.push(pdu[3..]);
}

pub fn exchange(host: *api.Host, peer: api.Peer, link: drivers.base.HCI_Transport, deadline: u64) !void {
    for (1..4) |i| {
        const payload = [_]u8{ 'M', 'Z', @intCast(i) };
        try host.write(peer.read_write, &payload, false);
        try readback(host, peer.read_write, &payload);
    }
    sequence = .{};
    host.on_att_packet = observe;
    defer host.on_att_packet = null;
    try host.subscribe(peer);
    while (sequence.received < plan.notifications and !sequence.wrong) {
        if (link.now_ms() >= deadline) return error.Timeout;
        try poll(host);
        if (host.connection == null) return error.Disconnected;
    }
    if (sequence.wrong or host.notifications != plan.notifications) return error.Sequence;
    try host.write(peer.cccd, &.{ 0, 0 }, false);
    if (sequence.wrong) return error.Sequence;
    try host.write(peer.read_write, plan.acknowledged, false);
}

pub fn send(host: *api.Host) !void {
    const server = &host.server.?;
    if (server.subscribed and server.counter < plan.notifications) {
        if (!try host.notify()) return error.NotSent;
    }
}

const smp = drivers.ble.smp;
const Crypto = drivers.base.SMP_Crypto;

// One volatile bond per board. A new run starts with a role switch and
// clears the old record, even when only the MG24 was reset.
pub const Security = struct {
    bond: ?smp.bonds.Bond = null,
    number: ?u32 = null,

    pub fn configure(self: *Security, host: *api.Host, crypto: Crypto) !void {
        self.clear();
        try self.attach(host, crypto);
    }
    /// Keeps the bond, for a host that starts again in the middle of a run.
    pub fn attach(self: *Security, host: *api.Host, crypto: Crypto) !void {
        try host.configure_security(.{
            .crypto = crypto,
            .io = .display_yes_no,
            .require_authenticated = true,
            .io_context = self,
            .io_fn = compare,
            .store = .{ .context = self, .load_fn = load, .save_fn = save, .remove_fn = remove },
        });
    }
    /// Works on a broken transport too. Session.disconnected cancels either
    /// P-256 job. The bond stays for a part that opens its own link.
    pub fn end_session(host: *api.Host) void {
        if (host.security) |*session| session.disconnected();
        host.security = null;
    }
    /// Terminal: also discards the bench bond.
    pub fn finish(self: *Security, host: *api.Host) void {
        end_session(host);
        self.clear();
    }

    fn clear(self: *Security) void {
        if (self.bond) |*b| std.crypto.secureZero(u8, std.mem.asBytes(b));
        self.* = .{};
    }
    fn from(ctx: *anyopaque) *Security {
        return @ptrCast(@alignCast(ctx));
    }
    fn load(ctx: *anyopaque, peer: smp.crypto.Address, _: Crypto) smp.bonds.Error!?smp.bonds.Bond {
        const b = from(ctx).bond orelse return null;
        return if (std.mem.eql(u8, &b.peer, &peer)) b else null;
    }
    fn save(ctx: *anyopaque, bond: smp.bonds.Bond, _: Crypto) smp.bonds.Error!void {
        if (!bond.authenticated) return error.StorageFailed;
        from(ctx).bond = bond;
    }
    fn remove(ctx: *anyopaque, peer: smp.crypto.Address, crypto: Crypto) smp.bonds.Error!void {
        if (try load(ctx, peer, crypto) != null) from(ctx).clear();
    }
    fn compare(ctx: ?*anyopaque, request: smp.IO_Request) smp.IO_Answer {
        const self = from(ctx.?);
        if (request != .compare or self.number != null) return .reject;
        self.number = request.compare;
        return .accept;
    }
    pub fn proof(self: *const Security, host: *const api.Host, resuming: bool) ![5]u8 {
        const session = if (host.security) |*s| s else return error.NoSession;
        if (!session.encrypted or !session.authenticated or !session.bonded or self.bond == null) return error.Insecure;
        if (!resuming and session.method != .numeric_comparison) return error.Method;
        return plan.proof(resuming, session.pairing_count, self.number);
    }
};

test {
    _ = plan;
}

test "abandoning the host cancels pairing before the next run" {
    var provider: smp.TestCrypto = .{ .counter = 1 };
    const config = provider.config();
    var security: Security = .{};
    for ([_]smp.State{ .key_pair, .dhkey }) |state| {
        var host: api.Host = .{ .transport = undefined };
        host.security = smp.Session.init(config, true, @splat(0), @splat(1));
        host.security.?.state = state;
        if (state == .key_pair) {
            try config.crypto.start(.key_pair);
        } else {
            const point = std.crypto.ecc.P256.basePoint.toUncompressedSec1();
            try config.crypto.start(.{ .dh = .{ .private = @splat(1), .peer = .{ .x = point[1..33].*, .y = point[33..65].* } } });
        }
        security.finish(&host);
        try std.testing.expect(host.security == null and provider.job == null);
        security.finish(&host);
    }
    try std.testing.expectEqual(2, provider.cancels);
}
