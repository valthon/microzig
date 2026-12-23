//! ESP-NOW session implementation. Target and host tests supply the blob/platform.
const std = @import("std");
const mock = @import("espnow_test_backend.zig");
const state = @import("espnow_state.zig");
pub const Error = state.Error;
pub const Mac = state.Mac;
pub const Key = state.Key;
pub const Peer = state.Peer;
pub const Frame = state.Frame;
pub const Delivery = state.Delivery;
pub const broadcast = state.broadcast;
pub const max_payload = state.max_payload;
pub const receive_capacity = state.capacity;
pub const payload_limit = state.payload_limit;
pub const Counts = struct { total: usize, encrypted: usize };

pub fn Driver(comptime platform: type) type {
    return struct {
        const microzig = platform.microzig;
        const c = platform.c;
        const Wifi = platform.wifi.Wifi;
        // C callbacks have no context argument. Only this routing pointer is global;
        // all queues and completion state belong to the caller. Protected by critical sections.
        // See ARCHITECTURE.md: the context-free callback ABI singleton exception
        // also covers the neighboring IEEE 802.15.4 radio owner.
        var owner: ?*Session = null;

        pub const Session = struct {
            queue: state.State = .{},
            version: u32 = 0,
            max_payload_len: usize = 0,

            /// Initialize in place, keeping this address valid until deinit succeeds.
            /// The Wi-Fi handle must have a started interface.
            pub fn init(self: *Session, wifi: *const Wifi) Error!void {
                if (platform.lifecycle_busy()) return error.Busy;
                if (comptime microzig.options.hal.radio.radios.ble and !microzig.options.hal.radio.radios.wifi)
                    @compileError("ESP-NOW requires Wi-Fi; exclusive BLE mode is selected");
                if (!microzig.options.hal.radio.radios.wifi) return error.UnsupportedRadioProtocol;
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                if (!wifi.get_sta_state().is_started() and wifi.get_ap_state() != .started) return error.WifiNotStarted;
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    if (owner != null) return error.AlreadyInitialized;
                    self.* = .{};
                    owner = self;
                }
                errdefer {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    owner = null;
                }
                try state.check(c.esp_now_init());
                errdefer rollback_init();
                try state.check(c.esp_now_get_version(&self.version));
                self.max_payload_len = try payload_limit(self.version);
                try state.check(c.esp_now_register_recv_cb(receive_callback));
                try state.check(c.esp_now_register_send_cb(send_callback));
            }

            /// Returns Busy without changing ownership until an outstanding send completes.
            /// Then discards queued frames and any unpolled delivery. The handle remains
            /// valid if teardown fails. Call from the single owning task, as for send.
            pub fn deinit(self: *Session) Error!void {
                if (platform.lifecycle_busy()) return error.Busy;
                try self.require_owner();
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    // libespnow (IDF v5.5.1 and v6.1): mt_deinit unregisters callbacks, but
                    // ppUnregisterTxCallback does not drain outstanding transmissions.
                    // The callback has no session token: retain routing until completion
                    // so an old send can never complete a new owner's send.
                    if (self.queue.pending and self.queue.completion == null) return error.Busy;
                    owner = null;
                }
                state.check(c.esp_now_deinit()) catch |err| {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    owner = self;
                    return err;
                };
                self.* = .{};
            }

            fn require_owner(self: *Session) Error!void {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                if (owner != self) return error.NotInitialized;
            }

            pub fn set_pmk(self: *Session, key: Key) Error!void {
                try self.require_owner();
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                try state.check(c.esp_now_set_pmk(&key));
            }
            pub fn set_wake_window(self: *Session, milliseconds: u16) Error!void {
                try self.require_owner();
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                try state.check(c.esp_now_set_wake_window(milliseconds));
            }
            pub fn add_peer(self: *Session, peer: Peer) Error!void {
                try self.require_owner();
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                var raw = try encode_peer(peer);
                try state.check(c.esp_now_add_peer(&raw));
            }
            pub fn modify_peer(self: *Session, peer: Peer) Error!void {
                try self.require_owner();
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                var raw = try encode_peer(peer);
                try state.check(c.esp_now_mod_peer(&raw));
            }
            pub fn remove_peer(self: *Session, address: Mac) Error!void {
                try self.require_owner();
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                try state.check(c.esp_now_del_peer(&address));
            }
            pub fn get_peer(self: *Session, address: Mac) Error!Peer {
                try self.require_owner();
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                var raw: c.esp_now_peer_info_t = undefined;
                try state.check(c.esp_now_get_peer(&address, &raw));
                return decode_peer(raw);
            }
            pub fn has_peer(self: *Session, address: Mac) Error!bool {
                try self.require_owner();
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                return c.esp_now_is_peer_exist(&address);
            }
            pub fn peer_count(self: *Session) Error!Counts {
                try self.require_owner();
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                var raw: c.esp_now_peer_num_t = undefined;
                try state.check(c.esp_now_get_peer_num(&raw));
                if (raw.total_num < 0 or raw.encrypt_num < 0) return error.Internal;
                return .{ .total = @intCast(raw.total_num), .encrypted = @intCast(raw.encrypt_num) };
            }

            /// Nonblocking, one destination (including broadcast). Busy until the previous
            /// delivery is polled. The blob copies payload before returning. Its success
            /// callback confirms MAC delivery, not application acceptance or decryption.
            pub fn send(self: *Session, address: Mac, payload: []const u8) Error!void {
                try self.require_owner();
                const reported = platform.begin_reported();
                defer platform.end_reported(reported);
                {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    try self.queue.begin_send(payload.len, self.max_payload_len);
                }
                state.check(c.esp_now_send(&address, payload.ptr, payload.len)) catch |err| {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    self.queue.pending = false;
                    self.queue.completion = null;
                    return err;
                };
            }
            pub fn poll_delivery(self: *Session) Error!?Delivery {
                try self.require_owner();
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                return self.queue.take_delivery();
            }
            /// Copies into caller storage. Full queue drops newest; existing frames survive.
            pub fn poll_receive(self: *Session, out: *Frame) Error!bool {
                try self.require_owner();
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                return self.queue.pop(out);
            }
            pub fn dropped_frames(self: *Session) Error!u32 {
                try self.require_owner();
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                return self.queue.dropped;
            }
        };

        fn rollback_init() void {
            // IDF documents deinit as infallible; retain diagnostics if the blob disagrees.
            state.check(c.esp_now_deinit()) catch |err| std.log.err("ESP-NOW init rollback: {t}", .{err});
        }
        fn encode_peer(peer: Peer) Error!c.esp_now_peer_info_t {
            try peer.validate();
            return .{ .peer_addr = peer.address, .channel = peer.channel, .ifidx = if (peer.interface == .sta) c.WIFI_IF_STA else c.WIFI_IF_AP, .lmk = peer.lmk orelse @splat(0), .encrypt = peer.lmk != null, .priv = null };
        }
        fn decode_peer(raw: c.esp_now_peer_info_t) Error!Peer {
            return .{ .address = raw.peer_addr, .channel = raw.channel, .interface = switch (raw.ifidx) {
                c.WIFI_IF_STA => .sta,
                c.WIFI_IF_AP => .ap,
                else => return error.Internal,
            }, .lmk = if (raw.encrypt) raw.lmk else null };
        }
        fn receive_callback(info: [*c]const c.esp_now_recv_info_t, data: [*c]const u8, len: c_int) callconv(.c) void {
            if (info == null or data == null or len < 0 or info.*.src_addr == null or info.*.des_addr == null) return;
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const session = owner orelse return;
            // IDF v5.5.1 wifi_pkt_rx_ctrl_t on C3/C6 starts with signed rssi:8.
            // Translate-C makes the bitfield struct opaque; read that first octet only.
            const rssi: ?i8 = if (info.*.rx_ctrl != null) @as(*const i8, @ptrCast(info.*.rx_ctrl)).* else null;
            session.queue.receive(info.*.src_addr[0..6].*, info.*.des_addr[0..6].*, rssi, data[0..@intCast(len)]);
        }
        fn send_callback(_: [*c]const c.esp_now_send_info_t, status: c.esp_now_send_status_t) callconv(.c) void {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owner) |session| {
                if (session.queue.pending) session.queue.completion = if (status == c.ESP_NOW_SEND_SUCCESS) .success else .failure;
            }
        }
    };
}

test "peer CRUD uses the authoritative blob table and preserves interface, channel, keys" {
    const wifi: mock.wifi.Wifi = .{ .started = true };
    mock.reset();
    var session: Driver(mock).Session = .{};
    try session.init(&wifi);
    defer session.deinit() catch unreachable;
    try session.add_peer(.{ .address = broadcast });
    try std.testing.expectError(error.InvalidArgument, session.add_peer(.{ .address = broadcast, .lmk = @splat(1) }));
    const address: Mac = .{ 2, 1, 2, 3, 4, 5 };
    try session.add_peer(.{ .address = address });
    try std.testing.expectError(error.PeerExists, session.add_peer(.{ .address = address }));
    try session.modify_peer(.{ .address = address, .channel = 11, .interface = .ap, .lmk = @splat(42) });
    const peer = try session.get_peer(address);
    try std.testing.expectEqual(@as(u8, 11), peer.channel);
    try std.testing.expectEqual(state.Interface.ap, peer.interface);
    try std.testing.expectEqual(@as(Key, @splat(42)), peer.lmk.?);
    try std.testing.expect(try session.has_peer(broadcast));
    try std.testing.expectEqualDeep(Counts{ .total = 2, .encrypted = 1 }, try session.peer_count());
    try session.remove_peer(address);
    try std.testing.expect(!try session.has_peer(address));
    try std.testing.expectError(error.PeerNotFound, session.get_peer(address));
    try std.testing.expectError(error.PeerNotFound, session.remove_peer(address));
    try std.testing.expectError(error.PeerNotFound, session.modify_peer(.{ .address = address }));
    try std.testing.expectEqualDeep(Counts{ .total = 1, .encrypted = 0 }, try session.peer_count());
    for (0..19) |i| try session.add_peer(.{ .address = .{ 2, 0, 0, 0, 0, @intCast(i + 1) } });
    try std.testing.expectError(error.PeerTableFull, session.add_peer(.{ .address = address }));
}

test "ESP-NOW rejects lifecycle re-entry before changing ownership" {
    const wifi: mock.wifi.Wifi = .{ .started = true };
    mock.reset();
    defer mock.reset();
    var session: Driver(mock).Session = .{};
    mock.in_callback = true;
    try std.testing.expectError(error.Busy, session.init(&wifi));
    try std.testing.expect(!mock.initialized);
    mock.in_callback = false;
    try session.init(&wifi);
    mock.in_callback = true;
    try std.testing.expectError(error.Busy, session.deinit());
    try std.testing.expect(mock.initialized);
    mock.in_callback = false;
    try session.deinit();
}

test "ownership, start requirement, init rollback, and late callback after deinit" {
    var wifi: mock.wifi.Wifi = .{ .started = true };
    mock.reset();
    var session: Driver(mock).Session = .{};
    try std.testing.expectError(error.NotInitialized, session.peer_count());
    wifi.started = false;
    try std.testing.expectError(error.WifiNotStarted, session.init(&wifi));
    wifi.started = true;
    mock.register_error = 0x306a;
    try std.testing.expectError(error.Internal, session.init(&wifi));
    try std.testing.expect(!mock.initialized);
    mock.register_error = 0;
    try session.init(&wifi);
    var second: Driver(mock).Session = .{};
    try std.testing.expectError(error.AlreadyInitialized, second.init(&wifi));
    try std.testing.expectError(error.AlreadyInitialized, session.init(&wifi));
    try session.add_peer(.{ .address = broadcast });
    try session.deinit();
    Driver(mock).send_callback(null, mock.ESP_NOW_SEND_SUCCESS);
    try std.testing.expectError(error.NotInitialized, session.poll_delivery());
    try second.init(&wifi);
    try std.testing.expectEqualDeep(Counts{ .total = 0, .encrypted = 0 }, try second.peer_count());
    try second.deinit();
}

test "send immediate errors release reservation; callback result survives receive overflow" {
    const wifi: mock.wifi.Wifi = .{ .started = true };
    mock.reset();
    var session: Driver(mock).Session = .{};
    try session.init(&wifi);
    defer session.deinit() catch unreachable;
    try std.testing.expectError(error.PeerNotFound, session.send(broadcast, "x"));
    try session.add_peer(.{ .address = broadcast });
    try std.testing.expectError(error.InvalidArgument, session.send(broadcast, ""));
    try session.send(broadcast, "x");
    try std.testing.expectError(error.Busy, session.send(broadcast, "x"));
    var source: Mac = .{ 2, 0, 0, 0, 0, 1 };
    var destination = broadcast;
    var info: mock.esp_now_recv_info_t = .{ .src_addr = &source, .des_addr = &destination, .rx_ctrl = null };
    for (0..receive_capacity + 1) |_| mock.receive(&info, "payload");
    try std.testing.expectEqual(@as(u32, 1), try session.dropped_frames());
    try std.testing.expectEqual(Delivery.success, (try session.poll_delivery()).?);
    mock.delivery = 1;
    try session.send(broadcast, "x");
    try std.testing.expectEqual(Delivery.failure, (try session.poll_delivery()).?);
    var out: Frame = undefined;
    try std.testing.expect(try session.poll_receive(&out));
    try std.testing.expectEqual(source, out.source);
    try std.testing.expectEqual(destination, out.destination);
    try std.testing.expect(out.rssi == null);
    try std.testing.expectEqualStrings("payload", out.payload());
    while (try session.poll_receive(&out)) {}
    var rssi: i8 = -73;
    info.rx_ctrl = &rssi;
    const maximum: [max_payload]u8 = @splat(0xa5);
    mock.receive(&info, &maximum);
    try std.testing.expect(try session.poll_receive(&out));
    try std.testing.expectEqual(@as(?i8, -73), out.rssi);
    try std.testing.expectEqualSlices(u8, &maximum, out.payload());
}

test "every ESP-NOW blob call is a reported blob call" {
    // Each returns the blob's allocation failure as a Zig error, so the
    // fail-stop option must not stop inside one.
    const wifi: mock.wifi.Wifi = .{ .started = true };
    mock.reset();
    defer mock.reset();
    var session: Driver(mock).Session = .{};
    mock.register_error = 0x306a;
    try std.testing.expectError(error.Internal, session.init(&wifi));
    mock.register_error = 0;
    try session.init(&wifi);
    try session.set_pmk(@splat(7));
    try session.set_wake_window(10);
    try session.add_peer(.{ .address = broadcast });
    try session.modify_peer(.{ .address = broadcast, .channel = 6 });
    _ = try session.get_peer(broadcast);
    _ = try session.has_peer(broadcast);
    _ = try session.peer_count();
    try session.send(broadcast, "x");
    _ = try session.poll_delivery();
    try session.remove_peer(broadcast);
    try session.deinit();
    try std.testing.expectEqual(0, mock.unreported_calls);
}

test "IEEE 802.15.4 selection rejects ESP-NOW before touching the blob" {
    const wifi_handle: mock.wifi.Wifi = .{ .started = true };
    const platform = struct {
        pub const c = mock;
        pub const lifecycle_busy = mock.lifecycle_busy;
        pub const begin_reported = mock.begin_reported;
        pub const end_reported = mock.end_reported;
        pub const wifi = mock.wifi;
        pub const microzig = struct {
            pub const interrupt = mock.microzig.interrupt;
            pub const options = .{ .hal = .{ .radio = .{ .radios = .{ .ble = false, .wifi = false } } } };
        };
    };
    mock.reset();
    var session: Driver(platform).Session = .{};
    try std.testing.expectError(error.UnsupportedRadioProtocol, session.init(&wifi_handle));
    try std.testing.expect(!mock.initialized);
}

test "a Wi-Fi + BLE selection runs ESP-NOW over Wi-Fi" {
    const wifi_handle: mock.wifi.Wifi = .{ .started = true };
    const platform = struct {
        pub const c = mock;
        pub const lifecycle_busy = mock.lifecycle_busy;
        pub const begin_reported = mock.begin_reported;
        pub const end_reported = mock.end_reported;
        pub const wifi = mock.wifi;
        pub const microzig = struct {
            pub const interrupt = mock.microzig.interrupt;
            pub const options = .{ .hal = .{ .radio = .{ .radios = .{ .ble = true, .wifi = true } } } };
        };
    };
    mock.reset();
    defer mock.reset();
    var session: Driver(platform).Session = .{};
    try session.init(&wifi_handle);
    try std.testing.expect(mock.initialized);
    try session.deinit();
    try std.testing.expect(!mock.initialized);
}

test "delayed completion prevents teardown and reuse until the old send completes" {
    const wifi: mock.wifi.Wifi = .{ .started = true };
    mock.reset();
    mock.delay_completion = true;
    var first: Driver(mock).Session = .{};
    var second: Driver(mock).Session = .{};
    try first.init(&wifi);
    try first.add_peer(.{ .address = broadcast });
    mock.delivery = 1;
    try first.send(broadcast, "A");
    try std.testing.expectError(error.Busy, first.deinit());
    try std.testing.expect(mock.initialized);
    try std.testing.expectError(error.AlreadyInitialized, second.init(&wifi));
    try std.testing.expectError(error.NotInitialized, second.send(broadcast, "B"));
    try std.testing.expectError(error.Busy, first.send(broadcast, "A again"));
    try std.testing.expect(try first.poll_delivery() == null);

    // The delayed A completion must still reach A, not a new owner.
    mock.complete_send();
    try std.testing.expectEqual(Delivery.failure, (try first.poll_delivery()).?);
    try first.deinit();
    try second.init(&wifi);
    try second.add_peer(.{ .address = broadcast });
    mock.delivery = 0;
    try second.send(broadcast, "B");
    try std.testing.expect(try second.poll_delivery() == null);
    try std.testing.expectError(error.Busy, second.send(broadcast, "B again"));
    try std.testing.expectError(error.Busy, second.deinit());
    mock.complete_send();
    try std.testing.expectEqual(Delivery.success, (try second.poll_delivery()).?);

    // A completed delivery need not be polled before teardown.
    try second.send(broadcast, "last");
    mock.complete_send();
    try second.deinit();
}
