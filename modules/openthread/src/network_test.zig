const std = @import("std");
const ot = @import("root.zig");
const plat = @import("radio.zig");
const sim = @import("sim");
const kv = @import("microzig").drivers.kv_store;
const c = ot.c;
const abi = ot.abi;

const Flash = struct {
    const Backend = kv.TestFlash(4, 4, 4096);
    pub const write_size = Backend.write_size;
    pub const read_size = Backend.read_size;
    pub const erase_size = Backend.erase_size;
    pub const Error = Backend.Error;

    backend: Backend,
    cut_on_failure: bool = false,

    pub fn read(self: *Flash, offset: u32, bytes: []u8) Error!void {
        try self.backend.read(offset, bytes);
    }

    pub fn write(self: *Flash, offset: u32, bytes: []const u8) Error!void {
        return self.after_mutation(self.backend.write(offset, bytes));
    }

    pub fn erase(self: *Flash, offset: u32) Error!void {
        return self.after_mutation(self.backend.erase(offset));
    }

    fn after_mutation(self: *Flash, result: Error!void) Error!void {
        result catch |err| {
            if (err == error.PowerLoss and self.cut_on_failure)
                microzig_test_fatal(power_loss);
            return err;
        };
    }
};
const sectors = 5;
const config: ot.settings.Config = .{};
const Store = kv.Store(*Flash, ot.settings.Key, ot.settings.store_options(*Flash, sectors, config));
const Node = ot.Node(.{ .Settings = Store, .settings_config = config });
const second = 1_000_000;

const Device = struct {
    bytes: [sectors * Flash.erase_size]u8 = @splat(0xff),
    flash: Flash = undefined,
    radio: *sim.SimRadio = undefined,
    node: Node = undefined,
    online: bool = false,
    pause_until: u64 = 0,
    reply: ?c.otPingSenderReply = null,
    metric: ?i8 = null,

    fn boot(self: *Device) !void {
        self.flash = .{ .backend = .{ .mem = &self.bytes } };
        try self.node.init(.{
            .radio = self.radio.radio(),
            .clock = self.radio.clock_device(),
            .flash = &self.flash,
            .entropy = entropy,
            .eui64 = .{ 0x02, 0, 0, 0, 0, 0, 0, @intCast(self.radio.id) },
            .fatal = fatal,
        });
        self.radio.external_key = .{ .context = self, .get = external_key };
        self.online = true;
    }

    fn external_key(context: *anyopaque, mode: u8) ?sim.SimRadio.ExternalKey {
        if (mode == 2) return .{
            // OpenThread v2026.12.0 mac.cpp, kMode2Key and kMode2ExtAddress.
            .key = .{ 0x78, 0x58, 0x16, 0x86, 0xfd, 0xb4, 0x58, 0x0f, 0xb0, 0x92, 0x54, 0x6a, 0xec, 0xbd, 0x15, 0x66 },
            .nonce_address = .{ 0x12, 0x87, 0xd4, 0x23, 0xb8, 0xfe, 0x06, 0x35 },
        };
        if (mode != 0) return null;
        const self: *Device = @ptrCast(@alignCast(context));
        var key: [16]u8 = undefined;
        return if (microzig_test_kek(self.node.instance, &key)) .{ .key = key } else null;
    }

    fn commissioned(self: *Device) bool {
        const scope = self.node.enter();
        defer scope.leave();
        return c.otDatasetIsCommissioned(self.node.instance);
    }

    fn discard_after_cut(self: *Device) !void {
        // Finalization reclaims the host instance slot. It must not use the
        // abandoned settings cache or touch the flash left by the cut.
        self.node.owner.settings.get = OfflineSettings.get;
        self.node.owner.settings.set = OfflineSettings.write;
        self.node.owner.settings.add = OfflineSettings.write;
        self.node.owner.settings.delete = OfflineSettings.delete;
        self.node.owner.settings.wipe = OfflineSettings.wipe;
        self.radio.power_cut();
        self.node.processing = false;
        self.node.adapter.draining = false;
        self.node.adapter.disable_for_fatal();
        try self.node.deinit();
        self.online = false;
    }

    fn role(self: *Device) c.otDeviceRole {
        return c.otThreadGetDeviceRole(self.node.instance);
    }

    fn ipv6(self: *Device) !void {
        const scope = self.node.enter();
        defer scope.leave();
        try ok(c.otIp6SetEnabled(self.node.instance, true));
    }

    fn start(self: *Device) !void {
        const scope = self.node.enter();
        defer scope.leave();
        try ok(c.otIp6SetEnabled(self.node.instance, true));
        try ok(c.otThreadSetEnabled(self.node.instance, true));
    }

    fn use_dataset(self: *Device, dataset: *const abi.OperationalDataset) !void {
        const scope = self.node.enter();
        defer scope.leave();
        try ok(abi.otDatasetSetActive(self.node.instance, dataset));
    }

    fn child_mode(self: *Device, listening: bool) !void {
        const scope = self.node.enter();
        defer scope.leave();
        try ok(abi.otThreadSetLinkMode(self.node.instance, .{ .flags = .{ .rx_on_when_idle = listening } }));
    }

    fn send_ping(self: *Device, peer: *Device, size: u16, timeout_ms: u16) !void {
        return self.send_ping_to(c.otThreadGetMeshLocalEid(peer.node.instance).*, size, timeout_ms);
    }

    fn send_ping_to(self: *Device, destination: c.otIp6Address, size: u16, timeout_ms: u16) !void {
        const scope = self.node.enter();
        defer scope.leave();
        self.reply = null;
        try ok(c.otPingSenderPing(self.node.instance, &.{
            .mDestination = destination,
            .mReplyCallback = ping_reply,
            .mCallbackContext = self,
            .mSize = size,
            .mCount = 1,
            .mTimeout = timeout_ms,
        }));
    }

    fn ping_reply(reply: [*c]const c.otPingSenderReply, context: ?*anyopaque) callconv(.c) void {
        const self: *Device = @ptrCast(@alignCast(context.?));
        self.reply = reply.*;
    }
};

const Network = struct {
    medium: sim.Medium,
    steps: usize = 0,
    devices: []Device,
    dataset: abi.OperationalDataset = undefined,

    fn init(self: *Network, devices: []Device, seed: u64) void {
        random = .init(seed);
        self.* = .{ .medium = .init(std.testing.allocator, seed), .devices = devices };
        for (devices) |*device| {
            device.* = .{};
            device.radio = self.medium.add_radio(.{});
        }
    }

    fn deinit(self: *Network) void {
        defer self.medium.deinit();
        for (self.devices) |*device| {
            if (device.online) device.discard_after_cut() catch @panic("failed to stop simulated Thread node");
        }
    }

    fn form(self: *Network, leader: *Device) !void {
        try leader.boot();
        {
            const scope = leader.node.enter();
            defer scope.leave();
            try ok(abi.otDatasetCreateNewNetwork(leader.node.instance, &self.dataset));
        }
        try leader.use_dataset(&self.dataset);
        try leader.start();
        try self.wait_role(leader, c.OT_DEVICE_ROLE_LEADER, 40 * second);
    }

    fn wait_role(self: *Network, device: *Device, expected: c.otDeviceRole, budget: u64) !void {
        const end = self.medium.now_us + budget;
        while (device.role() != expected and self.medium.now_us < end) try self.step(end);
        try std.testing.expectEqual(expected, device.role());
    }

    fn run(self: *Network, duration: u64) !void {
        const end = self.medium.now_us + duration;
        while (self.medium.now_us < end) try self.step(end);
    }

    fn step(self: *Network, end: u64) !void {
        self.steps += 1;
        // Drain runnable applications at this instant, then advance to the next
        // radio boundary, application alarm, or the end of an application pause.
        for (0..1024) |_| {
            var ran = false;
            for (self.devices) |*device| {
                if (!device.online or device.pause_until > self.medium.now_us) continue;
                if (!device.node.wake()) continue;
                device.node.process();
                ran = true;
            }
            if (ran) continue;
            var next = @min(end, self.medium.next_deadline() orelse end);
            for (self.devices) |*device| {
                if (!device.online) continue;
                const deadline = if (device.pause_until > self.medium.now_us)
                    device.pause_until
                else
                    device.radio.medium_deadline(device.node.next_deadline() orelse continue);
                next = @min(next, deadline);
            }
            if (next < self.medium.now_us) return error.DeadlineInPast;
            self.medium.run_until(next);
            return;
        }
        return error.ApplicationDidNotQuiesce;
    }

    fn ping(self: *Network, sender: *Device, peer: *Device, size: u16) !void {
        try sender.send_ping(peer, size, 5_000);
        // Outlast OpenThread's timeout, so that it is ready for another ping.
        try self.wait_ping(sender, peer, size, 5 * second + second / 10);
    }

    /// OpenThread can lose an echo while it finds the new place in the mesh of a peer that rejoined.
    fn ping_moved(self: *Network, sender: *Device, peer: *Device, size: u16) !void {
        for (0..3) |_| {
            self.ping(sender, peer, size) catch |err| switch (err) {
                error.NoEchoReply => continue,
                else => return err,
            };
            return;
        }
        return error.NoEchoReply;
    }

    fn wait_ping(self: *Network, sender: *Device, peer: *Device, size: u16, budget: u64) !void {
        const end = self.medium.now_us + budget;
        while (sender.reply == null and self.medium.now_us < end) try self.step(end);
        const reply = sender.reply orelse return error.NoEchoReply;
        try std.testing.expectEqual(size, reply.mSize);
        try expect_eid(&reply.mSenderAddress, peer);
    }

    fn audit(self: *Network) !void {
        try std.testing.expect(self.medium.frames().len > 0);
        try self.medium.audit_security(.{ .verify_all = true });
    }
};

// The platform RNG callback has no context. Each scenario seeds it before booting a node.
var random: std.Random.DefaultPrng = undefined;

fn expect_eid(expected: *const c.otIp6Address, device: *const Device) !void {
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(expected), std.mem.asBytes(&c.otThreadGetMeshLocalEid(device.node.instance).*));
}

fn entropy(bytes: []u8) error{EntropyUnavailable}!void {
    random.random().bytes(bytes);
}

fn fatal(cause: ot.FatalCause) noreturn {
    if (expect_fatal) microzig_test_fatal(fatal_code(cause));
    @panic(@tagName(cause));
}

const power_loss = 255;
var expect_fatal: bool = false;

fn fatal_code(cause: ot.FatalCause) c_int {
    return @as(c_int, @backingInt(cause)) + 1;
}

extern fn microzig_test_catch_fatal(run: *const fn (*anyopaque) callconv(.c) void, context: *anyopaque) c_int;
extern fn microzig_test_fatal(cause: c_int) noreturn;
extern fn microzig_ot_read_stored_counter(instance: *c.otInstance, stored: *u32) bool;

fn ok(result: c.otError) !void {
    if (result != c.OT_ERROR_NONE) std.debug.print("OpenThread error: {s}\n", .{c.otThreadErrorToString(result)});
    try std.testing.expectEqual(@as(c.otError, c.OT_ERROR_NONE), result);
}

test "dataset join exchanges small and fragmented IPv6 echo in both directions" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 10);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, true);
    for ([_]u16{ 16, 512 }) |size| {
        try network.ping(leader, child, size);
        try network.ping(child, leader, size);
    }
    try network.audit();
}

extern fn microzig_test_publish_prefix(instance: *c.otInstance) c.otError;
extern fn microzig_test_routed_address(instance: *c.otInstance, found: *c.otIp6Address) bool;

test "listening and sleepy children take a reachable address in a border router's prefix" {
    var devices: [3]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 11);
    defer network.deinit();
    const leader = &devices[0];
    try network.form(leader);
    try attach(&network, &devices[1], true);
    try attach(&network, &devices[2], false);
    {
        const scope = devices[2].node.enter();
        defer scope.leave();
        try ok(c.otLinkSetPollPeriod(devices[2].node.instance, 1000));
    }
    {
        const scope = leader.node.enter();
        defer scope.leave();
        try ok(microzig_test_publish_prefix(leader.node.instance));
    }
    for (devices[1..]) |*child| {
        const end = network.medium.now_us + 20 * second;
        var address: c.otIp6Address = undefined;
        while (!microzig_test_routed_address(child.node.instance, &address)) {
            if (network.medium.now_us >= end) return error.NoRoutedAddress;
            try network.step(end);
        }
        // The child then registers the address with its parent.
        try network.run(5 * second);
        try leader.send_ping_to(address, 512, 20_000);
        const answered = network.medium.now_us + 21 * second;
        while (leader.reply == null and network.medium.now_us < answered) try network.step(answered);
        const reply = leader.reply orelse return error.NoEchoReply;
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&address), std.mem.asBytes(&reply.mSenderAddress));
        try network.run(second);
    }
    try network.audit();
}

test "a frame outlasts more lost attempts than the radio would retry" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 11);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, true);
    const before = network.medium.frames().len;
    var sender = leader.radio.id;
    network.medium.drop_next(12, unicast_from, &sender);
    try network.ping(leader, child, 16);

    // The receiver tells a repeat by its counter, so every attempt has the first one's.
    var attempts: usize = 0;
    var first: ?[]const u8 = null;
    for (network.medium.frames()[before..]) |*frame| {
        if (!unicast_from(&sender, frame)) continue;
        try std.testing.expectEqualSlices(u8, first orelse frame.bytes(), frame.bytes());
        first = frame.bytes();
        attempts += 1;
        if (!frame.dropped) break;
    }
    try std.testing.expectEqual(@as(usize, 13), attempts);
    try network.audit();
}

test "a resent frame with a CSL phase takes a fresh counter" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 14);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, false);
    {
        const scope = child.node.enter();
        defer scope.leave();
        try ok(c.otLinkSetCslPeriod(child.node.instance, 160_000));
    }
    try network.run(5 * second);
    const before = network.medium.frames().len;
    var sender = child.radio.id;
    network.medium.drop_next(3, unicast_from, &sender);
    try network.ping(child, leader, 16);

    // The phase differs with each launch, and a counter must not secure two different headers.
    var attempts: usize = 0;
    var last: ?u32 = null;
    for (network.medium.frames()[before..]) |*frame| {
        if (!unicast_from(&sender, frame)) continue;
        const counter = frame.security.?.counter;
        if (last) |previous| try std.testing.expect(counter > previous);
        last = counter;
        attempts += 1;
        if (!frame.dropped) break;
    }
    try std.testing.expectEqual(@as(usize, 4), attempts);
    try network.audit();
}

fn unicast_from(context: ?*anyopaque, frame: *const sim.AirFrame) bool {
    const sender: *const usize = @ptrCast(@alignCast(context.?));
    const ack_request = frame.bytes()[0] & 0x20 != 0;
    return frame.sender == sender.* and ack_request;
}

fn attach(network: *Network, device: *Device, listening: bool) !void {
    try device.boot();
    try device.child_mode(listening);
    try device.use_dataset(&network.dataset);
    try device.start();
    try network.wait_role(device, c.OT_DEVICE_ROLE_CHILD, 40 * second);
}

/// Starts the commissioner on `leader` and admits the joiner with `eui64`, or any joiner if null.
fn admit_joiner(network: *Network, leader: *Device, eui64: ?*const c.otExtAddress) !void {
    {
        const scope = leader.node.enter();
        defer scope.leave();
        try ok(c.otCommissionerStart(leader.node.instance, null, null, null));
    }
    const end = network.medium.now_us + 10 * second;
    while (c.otCommissionerGetState(leader.node.instance) != c.OT_COMMISSIONER_STATE_ACTIVE and network.medium.now_us < end)
        try network.step(end);
    try std.testing.expectEqual(@as(c.otCommissionerState, c.OT_COMMISSIONER_STATE_ACTIVE), c.otCommissionerGetState(leader.node.instance));
    const scope = leader.node.enter();
    defer scope.leave();
    try ok(c.otCommissionerAddJoiner(leader.node.instance, eui64, pskd, 120));
}

const pskd = "J01NME";

fn join(network: *Network, joiner: *Device) !c.otError {
    var result: ?c.otError = null;
    {
        const scope = joiner.node.enter();
        defer scope.leave();
        try ok(c.otJoinerStart(joiner.node.instance, pskd, null, null, null, null, null, joiner_done, &result));
    }
    const end = network.medium.now_us + 60 * second;
    while (result == null and network.medium.now_us < end) try network.step(end);
    return result orelse error.JoinerTimedOut;
}

test "commissioned joiner obtains the dataset and exchanges fragmented echo" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 11);
    defer network.deinit();
    const leader = &devices[0];
    const joiner = &devices[1];
    try network.form(leader);
    try admit_joiner(&network, leader, &.{ .m8 = .{ 2, 0, 0, 0, 0, 0, 0, 1 } });
    try joiner.boot();
    try joiner.child_mode(true);
    try joiner.ipv6();
    try ok(try join(&network, joiner));
    try joiner.start();
    try network.wait_role(joiner, c.OT_DEVICE_ROLE_CHILD, 40 * second);
    try network.ping(joiner, leader, 512);
    try network.ping(leader, joiner, 512);
    try network.audit();
}

test "a node that formed a network joins another once its PAN ID is broadcast" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 11);
    defer network.deinit();
    const leader = &devices[0];
    const joiner = &devices[1];
    try network.form(joiner);
    {
        const scope = joiner.node.enter();
        defer scope.leave();
        try ok(c.otThreadSetEnabled(joiner.node.instance, false));
    }
    try network.form(leader);
    try admit_joiner(&network, leader, null);

    // The joiner discovers only networks that have its own PAN ID, and Thread leaves that set when it stops.
    try std.testing.expect(c.otLinkGetPanId(joiner.node.instance) != network.dataset.mPanId);
    try std.testing.expectEqual(@as(c.otError, c.OT_ERROR_NOT_FOUND), try join(&network, joiner));

    {
        const scope = joiner.node.enter();
        defer scope.leave();
        try ok(c.otLinkSetPanId(joiner.node.instance, 0xffff));
    }
    try std.testing.expect(!joiner.commissioned());
    try ok(try join(&network, joiner));
    try joiner.start();
    try network.wait_role(joiner, c.OT_DEVICE_ROLE_CHILD, 40 * second);
    try network.ping(joiner, leader, 16);
    try network.audit();
}

fn joiner_done(result: c.otError, context: ?*anyopaque) callconv(.c) void {
    const slot: *?c.otError = @ptrCast(@alignCast(context.?));
    slot.* = result;
}

/// A router-eligible child waits a random time, at most 120 s, before it asks (Mle::kRouterSelectionJitter).
fn attach_router(network: *Network, router: *Device) !void {
    try router.boot();
    try router.use_dataset(&network.dataset);
    try router.start();
    try network.wait_role(router, c.OT_DEVICE_ROLE_ROUTER, 130 * second);
}

fn disconnect(network: *Network, a: *Device, b: *Device) void {
    network.medium.set_link(a.radio, b.radio, .{ .hears = false });
    network.medium.set_link(b.radio, a.radio, .{ .hears = false });
}

test "router forwards echo between endpoints out of radio range" {
    var devices: [3]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 12);
    defer network.deinit();
    const leader = &devices[0];
    const router = &devices[1];
    const child = &devices[2];
    disconnect(&network, leader, child);
    try network.form(leader);
    try attach_router(&network, router);
    try attach(&network, child, true);
    var parent: abi.RouterInfo = undefined;
    {
        const scope = child.node.enter();
        defer scope.leave();
        try ok(abi.otThreadGetParentInfo(child.node.instance, &parent));
    }
    try std.testing.expectEqual(c.otThreadGetRloc16(router.node.instance), parent.mRloc16);
    try network.ping(leader, child, 512);
    try network.ping(child, leader, 512);
    try network.audit();
}

const FrameKind = enum { poll, beacon, enhanced_ack, timed_tx };

fn count_frames(network: *Network, device: *Device, since: usize, kind: FrameKind) usize {
    var count: usize = 0;
    for (network.medium.frames()[since..]) |*record| {
        if (record.sender != device.radio.id) continue;
        const fcf = std.mem.readInt(u16, record.bytes()[0..2], .little);
        const matches = switch (kind) {
            .poll => record.data_poll,
            .beacon => fcf & 7 == 0,
            .enhanced_ack => record.automatic_ack and (fcf >> 12) & 3 == 2 and record.security != null,
            .timed_tx => record.timed_tx,
        };
        count += @intFromBool(matches);
    }
    return count;
}

test "sleepy child polls for queued echo and spends little time listening" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 13);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, false);
    {
        const scope = child.node.enter();
        defer scope.leave();
        try ok(c.otLinkSetPollPeriod(child.node.instance, 1_000));
    }
    try network.run(2 * second);
    const since = network.medium.frames().len;
    const on = child.radio.on_time_us;
    try network.ping(leader, child, 16);
    try network.run(8 * second);
    try std.testing.expect(count_frames(&network, child, since, .poll) >= 5);
    try std.testing.expect(child.radio.on_time_us - on < second);
    try network.audit();
}

test "CSL delivers queued echo with secured enhanced ACKs and no child poll" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 14);
    devices[0].radio.oscillator = .{ .offset_us = 31_000, .ppm = 15 };
    devices[1].radio.oscillator = .{ .offset_us = 89_000, .ppm = -20 };
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, false);
    {
        const scope = child.node.enter();
        defer scope.leave();
        try ok(c.otLinkSetCslPeriod(child.node.instance, 160_000));
        try ok(c.otLinkSetCslTimeout(child.node.instance, 30));
    }
    try network.run(5 * second);
    try std.testing.expect(c.otLinkIsCslEnabled(child.node.instance));
    const since = network.medium.frames().len;
    try network.ping(leader, child, 16);
    try std.testing.expectEqual(0, count_frames(&network, child, since, .poll));
    try std.testing.expect(count_frames(&network, child, since, .enhanced_ack) > 0);
    try std.testing.expect(count_frames(&network, leader, since, .timed_tx) > 0);
    try network.audit();
}

test "a CSL parent hands each frame over by the lead that its radio declares" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 14);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    // More than OpenThread allows of its own accord (kCslRequestAhead).
    leader.radio.tx_at_lead_us = 3_000;
    try network.form(leader);
    try attach(&network, child, false);
    {
        const scope = child.node.enter();
        defer scope.leave();
        try ok(c.otLinkSetCslPeriod(child.node.instance, 160_000));
        try ok(c.otLinkSetCslTimeout(child.node.instance, 30));
    }
    try network.run(5 * second);
    try std.testing.expect(c.otLinkIsCslEnabled(child.node.instance));
    const since = network.medium.frames().len;
    try network.ping(leader, child, 16);
    try std.testing.expectEqual(0, count_frames(&network, child, since, .poll));
    try std.testing.expect(count_frames(&network, leader, since, .timed_tx) > 0);
    try network.audit();
}

test "CSL reaches the child when the parent launches every timed TX late by its declared bound" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 14);
    devices[0].radio.oscillator = .{ .offset_us = 31_000, .ppm = 15 };
    devices[1].radio.oscillator = .{ .offset_us = 89_000, .ppm = -20 };
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    leader.radio.tx_at_lateness_us = 30;
    try network.form(leader);
    try attach(&network, child, false);
    {
        const scope = child.node.enter();
        defer scope.leave();
        try ok(c.otLinkSetCslPeriod(child.node.instance, 160_000));
        try ok(c.otLinkSetCslTimeout(child.node.instance, 30));
    }
    try network.run(5 * second);
    try std.testing.expect(c.otLinkIsCslEnabled(child.node.instance));
    var parent: abi.RouterInfo = undefined;
    {
        const scope = child.node.enter();
        defer scope.leave();
        try ok(abi.otThreadGetParentInfo(child.node.instance, &parent));
    }
    // The simulated SFD error is zero: the parent advertises 30 us as three 10 us units.
    try std.testing.expectEqual(@as(u8, 3), parent.mCslUncertainty);
    const since = network.medium.frames().len;
    try network.ping(leader, child, 16);
    try std.testing.expectEqual(0, count_frames(&network, child, since, .poll));
    try std.testing.expect(count_frames(&network, leader, since, .timed_tx) > 0);
    try network.audit();
}

const Scan = struct {
    pan: u16,
    found: bool = false,
    done: bool = false,

    fn callback(result: ?*abi.ActiveScanResult, context: ?*anyopaque) callconv(.c) void {
        const self: *Scan = @ptrCast(@alignCast(context.?));
        if (result) |beacon| {
            self.found = self.found or beacon.mPanId == self.pan;
        } else self.done = true;
    }
};

test "active scan queues a beacon before the application next calls process" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 15);
    defer network.deinit();
    const leader = &devices[0];
    const scanner = &devices[1];
    try network.form(leader);
    try scanner.boot();
    try scanner.ipv6();
    var scan: Scan = .{ .pan = network.dataset.mPanId };
    {
        const scope = scanner.node.enter();
        defer scope.leave();
        try ok(abi.otLinkActiveScan(scanner.node.instance, @as(u32, 1) << @intCast(network.dataset.mChannel), 100, Scan.callback, &scan));
    }
    const since = network.medium.frames().len;
    try std.testing.expect(scanner.node.wake());
    scanner.node.process();
    scanner.pause_until = network.medium.now_us + 45_000;
    try network.run(44_000);
    try std.testing.expect(!scan.found);
    try std.testing.expect(count_frames(&network, leader, since, .beacon) > 0);
    try network.run(200_000);
    try std.testing.expect(scan.found and scan.done);
    try network.audit();
}

test "node active scan dwells on the scan channel after exhausting hardware CCA" {
    var devices: [1]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 15);
    defer network.deinit();
    const scanner = &devices[0];
    try scanner.boot();
    try scanner.ipv6();
    try network.run(1000);
    const old_channel = 15;
    const scan_channel = 18;
    try scanner.radio.radio().receive(old_channel);

    // Set CCA to the simulator's noise floor to exhaust every assessment.
    try scanner.radio.radio().set_cca_threshold(-105);
    var scan: Scan = .{ .pan = 0x1234 };
    {
        const scope = scanner.node.enter();
        defer scope.leave();
        c.otLinkSetMaxFrameRetriesDirect(scanner.node.instance, 0);
        try ok(abi.otLinkActiveScan(scanner.node.instance, @as(u32, 1) << scan_channel, 100, Scan.callback, &scan));
    }
    try network.run(45_000);
    try std.testing.expect(!scan.done);
    try std.testing.expectEqual(null, scanner.radio.tx);
    try std.testing.expectEqual(@as(usize, 0), network.medium.frames().len);
    try std.testing.expectEqual(@as(?u8, scan_channel), scanner.radio.tuned_channel());
    try network.run(150_000);
    try std.testing.expect(scan.done);
}

test "late process and an in-flight radio fault leave a working link" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 16);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, true);
    try child.send_ping(leader, 512, 5_000);
    try std.testing.expect(child.node.wake());
    child.node.process();
    child.pause_until = network.medium.now_us + 38_000;
    try network.wait_ping(child, leader, 512, 5 * second);
    try leader.send_ping(child, 512, 500);
    const deadline = network.medium.now_us + 100_000;
    while (leader.radio.on_air == null and network.medium.now_us < deadline)
        try network.step(deadline);
    try std.testing.expect(leader.radio.on_air != null);
    const faults = leader.node.adapter.fault_total();
    leader.radio.inject_fault(.radio_reset);
    try network.run(second);
    try std.testing.expectEqual(faults + 1, leader.node.adapter.fault_total());
    try std.testing.expect(leader.radio.enabled);
    try network.ping(leader, child, 512);
    try network.ping(child, leader, 16);
    try network.audit();
}

extern fn microzig_test_stored_sequence(instance: *c.otInstance, sequence: *u32) bool;
extern fn microzig_test_kek(instance: *c.otInstance, key: *[16]u8) bool;
extern fn microzig_test_probe(instance: *c.otInstance, peer: *const c.otIp6Address, context: *anyopaque) c.otError;

export fn microzig_test_rssi_report(context: *anyopaque, rssi: i8) void {
    const device: *Device = @ptrCast(@alignCast(context));
    device.metric = rssi;
}

test "enhanced ACK probing reports the neighbor's measured RSSI" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 17);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, true);
    const rssi = -67;
    network.medium.set_link(child.radio, leader.radio, .{ .rssi = rssi });
    try start_probing(&network, child, leader);
    try network.ping(child, leader, 32);
    const metric = child.metric orelse return error.MissingLinkMetric;
    // Thread reports an 8-bit scaling of the -130 to 0 dBm range.
    try std.testing.expect(@abs(@as(i16, metric) - rssi) <= 1);
    try network.audit();
}

fn set_sequence(device: *Device, value: u32) void {
    const scope = device.node.enter();
    defer scope.leave();
    c.otThreadSetKeySequenceCounter(device.node.instance, value);
}

fn sequence(device: *const Device) u32 {
    return c.otThreadGetKeySequenceCounter(device.node.instance);
}

test "peers accept traffic from a child ahead by one key sequence" {
    var devices: [3]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 18);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    const peer = &devices[2];
    try network.form(leader);
    try attach(&network, child, true);
    try attach(&network, peer, true);
    try network.ping(child, leader, 32);
    const before = sequence(leader);
    try peer.send_ping(leader, 512, 5_000);
    set_sequence(child, before + 1);
    try std.testing.expectEqual(before, sequence(leader));
    try std.testing.expectEqual(before + 1, sequence(child));
    try network.ping(child, leader, 512);
    // A datagram already in flight may straddle the key change.
    try network.run(5 * second);
    try std.testing.expectEqual(before + 1, sequence(leader));
    try network.ping(leader, child, 512);
    try network.ping(leader, peer, 512);
    try std.testing.expectEqual(before + 1, sequence(peer));
    try network.audit();
}

/// Frames to a probed neighbor ask for enhanced ACKs, which the radio secures itself.
fn start_probing(network: *Network, device: *Device, neighbor: *Device) !void {
    {
        const scope = device.node.enter();
        defer scope.leave();
        try ok(microzig_test_probe(device.node.instance, c.otThreadGetLinkLocalIp6Address(neighbor.node.instance), device));
    }
    try network.run(second);
}

/// Run until the radio spends its next counter on an enhanced ACK, without `device` calling process.
fn next_ack(network: *Network, device: *Device) !sim.AirFrame.Security {
    const since = network.medium.frames().len;
    const end = network.medium.now_us + second;
    device.pause_until = end;
    defer device.pause_until = network.medium.now_us;
    while (network.medium.now_us < end) {
        try network.step(end);
        for (network.medium.frames()[since..]) |record| {
            if (record.sender == device.radio.id and record.automatic_ack) {
                if (record.security) |security| return security;
            }
        }
    }
    return error.NoSecuredAck;
}

test "ACKs during a key change use the old key's next counters" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 22);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, true);
    try start_probing(&network, child, leader);
    try network.ping(leader, child, 16);
    try child.send_ping(leader, 512, 5_000);

    const old = leader.radio.keys[1];
    try std.testing.expect(old.counter > 0);
    plat.otPlatRadioSetMacFrameCounter(leader.node.instance, 0);
    const reset = try next_ack(&network, leader);
    try std.testing.expectEqual(old.bytes, reset.key.?);
    try std.testing.expectEqual(old.counter, reset.counter);

    set_sequence(leader, sequence(leader) + 1);
    const held = try next_ack(&network, leader);
    try std.testing.expectEqual(old.bytes, held.key.?);
    try std.testing.expectEqual(old.counter + 1, held.counter);
    try std.testing.expectEqual(old.bytes, leader.radio.keys[1].bytes);

    leader.node.process();
    try std.testing.expect(!std.mem.eql(u8, &old.bytes, &leader.radio.keys[1].bytes));
    try network.run(5 * second);
    try network.ping(leader, child, 512);
    try network.ping(child, leader, 512);
    try network.audit();
}

/// Cut power as the device's radio spends its first counter after frame `since`.
fn cut_at_secured_frame(network: *Network, device: *Device, peer: *Device, since: usize) !void {
    const end = network.medium.now_us + 100 * second;
    var pinged = false;
    while (network.medium.now_us < end) {
        for (network.medium.frames()[since..]) |record| {
            if (record.sender != device.radio.id or record.security == null) continue;
            // Frames that OpenThread secures itself do not spend the radio's counter.
            if (!record.security_requested and !record.automatic_ack) continue;
            return device.discard_after_cut();
        }
        if (!pinged and device.role() == c.OT_DEVICE_ROLE_CHILD) {
            try device.send_ping(peer, 16, 5_000);
            pinged = true;
        }
        try network.step(end);
    }
    return error.NoSecuredFrame;
}

fn boot_child(network: *Network, device: *Device) !usize {
    const since = network.medium.frames().len;
    try device.boot();
    try device.child_mode(true);
    try device.start();
    return since;
}

test "power cuts at the first secured frame of each boot never repeat a counter" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 23);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, true);
    try network.ping(child, leader, 16);
    try child.discard_after_cut();
    for (0..4) |_| {
        const since = try boot_child(&network, child);
        try cut_at_secured_frame(&network, child, leader, since);
        try network.audit();
    }
    _ = try boot_child(&network, child);
    try network.wait_role(child, c.OT_DEVICE_ROLE_CHILD, 100 * second);
    try network.ping(child, leader, 512);
    try network.audit();
}

test "power cuts at a rebooting leader's first secured ACK never repeat a counter" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 25);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, true);
    try start_probing(&network, child, leader);
    try network.ping(child, leader, 16);
    try leader.discard_after_cut();
    for (0..4) |_| {
        try leader.boot();
        try leader.start();
        // The child's parent ACKs before it has attached again, so before OpenThread stores anything.
        try child.send_ping(leader, 16, 500);
        _ = try next_ack(&network, leader);
        try std.testing.expectEqual(@as(c.otDeviceRole, c.OT_DEVICE_ROLE_DETACHED), leader.role());
        try leader.discard_after_cut();
        try network.audit();
        // Let the ping time out before the next one.
        try network.run(second);
    }
    try network.audit();
}

test "power cuts at the first secured frame under a rotated key never repeat a counter" {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 24);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    try attach(&network, child, true);
    try network.ping(child, leader, 16);
    const target = sequence(child) + 1;
    set_sequence(child, target);
    child.node.process();
    try cut_at_secured_frame(&network, child, leader, network.medium.frames().len);
    for (0..2) |_| {
        const since = try boot_child(&network, child);
        try std.testing.expectEqual(target, sequence(child));
        try cut_at_secured_frame(&network, child, leader, since);
        try network.audit();
    }
    _ = try boot_child(&network, child);
    try network.wait_role(child, c.OT_DEVICE_ROLE_CHILD, 100 * second);
    try network.ping(child, leader, 512);
    try network.audit();
}

const OfflineSettings = struct {
    fn get(_: *anyopaque, _: u16, _: c_int, _: ?[]u8, _: ?*u16) anyerror!void {
        return error.NotFound;
    }

    fn write(_: *anyopaque, _: u16, _: []const u8) anyerror!void {}

    fn delete(_: *anyopaque, _: u16, _: c_int) anyerror!void {}

    fn wipe(_: *anyopaque) anyerror!void {}
};

fn rejoin(network: *Network, device: *Device, expected: c.otDeviceRole) !void {
    try device.boot();
    try std.testing.expect(device.commissioned());
    try device.start();
    try network.wait_role(device, expected, 100 * second);
}

test "child and router rejoin from flash and a surviving router replaces a lost leader" {
    var devices: [3]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 19);
    defer network.deinit();
    const leader = &devices[0];
    const router = &devices[1];
    const child = &devices[2];
    try network.form(leader);
    try attach_router(&network, router);
    try attach(&network, child, true);
    try network.ping(child, leader, 16);
    try network.ping(router, leader, 16);
    const child_eid = c.otThreadGetMeshLocalEid(child.node.instance).*;
    try child.discard_after_cut();
    try rejoin(&network, child, c.OT_DEVICE_ROLE_CHILD);
    try expect_eid(&child_eid, child);
    try network.ping_moved(leader, child, 512);

    const router_eid = c.otThreadGetMeshLocalEid(router.node.instance).*;
    try router.discard_after_cut();
    try rejoin(&network, router, c.OT_DEVICE_ROLE_ROUTER);
    try expect_eid(&router_eid, router);
    try network.ping_moved(leader, router, 512);

    {
        const scope = router.node.enter();
        defer scope.leave();
        c.otThreadSetNetworkIdTimeout(router.node.instance, 15);
    }
    const leader_eid = c.otThreadGetMeshLocalEid(leader.node.instance).*;
    try leader.discard_after_cut();
    try network.wait_role(router, c.OT_DEVICE_ROLE_LEADER, 150 * second);
    try network.wait_role(child, c.OT_DEVICE_ROLE_CHILD, 150 * second);
    try rejoin(&network, leader, c.OT_DEVICE_ROLE_CHILD);
    try expect_eid(&leader_eid, leader);
    try network.ping_moved(router, leader, 512);
    try network.ping(leader, router, 16);
    try network.ping(child, router, 512);
    try network.audit();
}

const Loss = struct {
    random: std.Random.DefaultPrng,

    fn drop(context: ?*anyopaque, record: *const sim.AirFrame) bool {
        const self: *Loss = @ptrCast(@alignCast(context.?));
        return record.bytes().len >= 100 and self.random.random().intRangeLessThan(u8, 0, 20) == 0;
    }
};

test "seeded topology changes and loss leave a working network after five virtual minutes" {
    var devices: [3]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 20);
    defer network.deinit();
    const leader = &devices[0];
    const router = &devices[1];
    const child = &devices[2];
    try network.form(leader);
    try attach_router(&network, router);
    // Preserve the child's route to its parent while changing its direct
    // visibility to the leader and both link budgets to the router.
    disconnect(&network, leader, child);
    try attach(&network, child, true);
    var loss: Loss = .{ .random = .init(0x4520) };
    var topology = std.Random.DefaultPrng.init(0x2045);
    network.medium.drop_next(std.math.maxInt(usize), Loss.drop, &loss);
    var successes: usize = 0;
    for (0..60) |_| {
        const direct = topology.random().boolean();
        network.medium.set_link(leader.radio, child.radio, .{ .hears = direct });
        network.medium.set_link(child.radio, leader.radio, .{ .hears = direct });
        network.medium.set_link(child.radio, router.radio, .{ .rssi = topology.random().intRangeAtMost(i8, -70, -40) });
        network.medium.set_link(router.radio, child.radio, .{ .rssi = topology.random().intRangeAtMost(i8, -70, -40) });
        try network.run(5 * second);
        network.ping(child, leader, 256) catch |err| switch (err) {
            error.NoEchoReply => continue,
            else => return err,
        };
        successes += 1;
    }
    try std.testing.expect(successes >= 45);
    try std.testing.expect(network.steps < 100_000);
    var drops: usize = 0;
    for (network.medium.frames()) |record| drops += @intFromBool(record.dropped);
    try std.testing.expect(drops > 0);
    try network.ping(leader, child, 512);
    try network.ping(child, leader, 512);
    try network.audit();
}

const Operation = enum { join, rotation, network_key, counter_write };

const RotationCheck = struct {
    child: *Device,
    target: u32,
    saved_at_install: bool = false,

    fn installed(context: *anyopaque) void {
        const self: *RotationCheck = @ptrCast(@alignCast(context));
        var persisted: u32 = undefined;
        self.saved_at_install = microzig_test_stored_sequence(self.child.node.instance, &persisted) and
            persisted == self.target;
    }
};

const FlashTrial = struct {
    network: *Network,
    leader: *Device,
    child: *Device,
    operation: Operation,
    failure: ?anyerror = null,

    fn call(raw: *anyopaque) callconv(.c) void {
        const self: *FlashTrial = @ptrCast(@alignCast(raw));
        self.exercise() catch |err| {
            self.failure = err;
        };
    }

    fn exercise(self: *FlashTrial) !void {
        const child = self.child;
        const network = self.network;
        switch (self.operation) {
            .join => {
                try child.use_dataset(&network.dataset);
                try child.start();
                try network.wait_role(child, c.OT_DEVICE_ROLE_CHILD, 40 * second);
            },
            .rotation => {
                const next = sequence(child) + 1;
                var check: RotationCheck = .{ .child = child, .target = next };
                child.radio.key_observer = .{ .context = &check, .installed = RotationCheck.installed };
                set_sequence(child, next);
                try std.testing.expect(child.node.wake());
                child.node.process();
                child.radio.key_observer = null;
                try std.testing.expect(check.saved_at_install);
            },
            .network_key => {
                const old = child.radio.keys[1].bytes;
                const end = network.medium.now_us + 60 * second;
                while (std.mem.eql(u8, &old, &child.radio.keys[1].bytes) and network.medium.now_us < end)
                    try network.step(end);
                try std.testing.expect(!std.mem.eql(u8, &old, &child.radio.keys[1].bytes));
            },
            .counter_write => {},
        }
        try network.ping(child, self.leader, 16);
    }

    fn run(self: *FlashTrial) !c_int {
        const scope = self.child.node.enter();
        defer scope.leave();
        const result = microzig_test_catch_fatal(call, self);
        if (self.failure) |err| return err;
        return result;
    }
};

fn uses_key(device: *Device, key: *const c.otNetworkKey) !bool {
    const scope = device.node.enter();
    defer scope.leave();
    var active: abi.OperationalDataset = undefined;
    try ok(abi.otDatasetGetActive(device.node.instance, &active));
    return std.mem.eql(u8, &active.mNetworkKey.m8, &key.m8);
}

fn flash_trial(operation: Operation, tripwire: ?struct { write: usize, fault: Flash.Backend.Fault }) !usize {
    var devices: [2]Device = undefined;
    var network: Network = undefined;
    network.init(&devices, 21);
    defer network.deinit();
    const leader = &devices[0];
    const child = &devices[1];
    try network.form(leader);
    if (operation == .join) {
        try child.boot();
        try child.child_mode(true);
    } else {
        try attach(&network, child, true);
        try network.ping(child, leader, 16);
        try network.run(20_000);
    }

    if (operation == .network_key) {
        network.dataset.mNetworkKey.m8[0] ^= 0xff;
        network.dataset.mActiveTimestamp.mSeconds += 1;
        var pending = network.dataset;
        pending.mPendingTimestamp = pending.mActiveTimestamp;
        pending.mDelay = 30_000;
        pending.mComponents.mIsPendingTimestampPresent = true;
        pending.mComponents.mIsDelayPresent = true;
        const scope = leader.node.enter();
        defer scope.leave();
        try ok(abi.otDatasetSetPending(leader.node.instance, &pending));
    }

    var spent: ?u32 = null;
    if (operation == .counter_write) {
        const scope = child.node.enter();
        defer scope.leave();
        var reserved: u32 = undefined;
        try std.testing.expect(microzig_ot_read_stored_counter(child.node.instance, &reserved));
        // The next actual on-air secured frame must cross the reserve limit.
        spent = reserved - 1;
        try child.radio.radio().raise_frame_counter(spent.?);
    }

    const before = network.medium.frames().len;
    if (tripwire) |trip| {
        child.flash.backend.arm(trip.write, trip.fault, trip.write);
        child.flash.cut_on_failure = trip.fault == .cut;
    } else child.flash.backend.disarm();
    var trial: FlashTrial = .{ .operation = operation, .network = &network, .leader = leader, .child = child };
    expect_fatal = true;
    const result = trial.run() catch |err| {
        expect_fatal = false;
        return err;
    };
    expect_fatal = false;
    const writes = child.flash.backend.mutations;
    if (tripwire) |trip| {
        // Retire the abandoned C instance before assertions that can return.
        const triggered = child.flash.backend.triggered;
        const radio_disabled = !child.radio.enabled;
        try child.discard_after_cut();
        try std.testing.expect(triggered);
        try std.testing.expectEqual(trip.write + 1, writes);
        try std.testing.expectEqual(@as(c_int, if (trip.fault == .cut) power_loss else fatal_code(.store)), result);
        if (operation == .counter_write) {
            try std.testing.expect(radio_disabled);
            var sent = false;
            for (network.medium.frames()[before..]) |record| {
                if (record.sender == child.radio.id and record.security != null and record.security.?.counter == spent.?)
                    sent = true;
            }
            try std.testing.expect(sent);
        }

        try child.boot();
        // The leader changes its key. OpenThread does not resume a saved pending dataset's delay.
        if (operation == .network_key) try network.run(60 * second);
        const missed = switch (operation) {
            .join => !child.commissioned(),
            .network_key => !try uses_key(child, &network.dataset.mNetworkKey),
            .rotation, .counter_write => false,
        };
        if (missed) {
            // A cut before the dataset commit requires the provisioner to
            // supply it again. Later cuts must recover the saved dataset.
            try child.use_dataset(&network.dataset);
        }
        try child.child_mode(true);
        try child.start();
        try network.wait_role(child, c.OT_DEVICE_ROLE_CHILD, 40 * second);
        try network.ping(child, leader, 16);
        try network.ping(leader, child, 16);
    } else {
        try std.testing.expectEqual(0, result);
    }
    try network.audit();
    return writes;
}

test "each dataset join write can lose power and the child rejoins securely" {
    try sweep_power_cuts(.join);
}

test "each key rotation write can lose power and the child rejoins securely" {
    try sweep_power_cuts(.rotation);
}

test "each network key change write can lose power and the child rejoins securely" {
    try sweep_power_cuts(.network_key);
}

fn sweep_power_cuts(operation: Operation) !void {
    const writes = try flash_trial(operation, null);
    try std.testing.expect(writes > 0);
    for (0..writes) |write| {
        for ([_]Flash.Backend.Pattern{ .none, .seeded, .all }) |pattern| {
            _ = flash_trial(operation, .{ .write = write, .fault = .{ .cut = pattern } }) catch |err| {
                std.debug.print("{t} flash write {d}/{d}, {t} cut: {t}\n", .{ operation, write + 1, writes, pattern, err });
                return err;
            };
        }
    }
}

test "a failed frame-counter reservation is fatal and reboot sends a fresh nonce" {
    _ = try flash_trial(.counter_write, .{ .write = 0, .fault = .{ .late_error = .none } });
}
