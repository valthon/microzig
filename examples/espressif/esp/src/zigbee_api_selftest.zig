//! Unattended API probe. All callbacks and scheduler work run in process's
//! foreground context. No hardware callback shares the evidence below.
const std = @import("std");
const zigbee = @import("zigbee");
const board = @import("zigbee_api_selftest_board.zig");
const logic = @import("zigbee_api_selftest_logic.zig");
const z = zigbee.zcl;
const clusters = z.clusters;
const attr = z.attribute(u8, .{ .cluster = 0xfc10, .id = 0, .name = "value", .data_type = .uint8, .access = .rw, .default = 0, .mandatory = true });
const Payload = struct { seconds: u16, changes: u8, writes: u8, losses: u8, flags: u8, marks: u8 };
const request: z.Command = .{ .cluster = 0xfc10, .id = 0x40, .name = "probe", .Payload = Payload, .fields = &.{ .uint16, .uint8, .uint8, .uint8, .uint8, .uint8 } };
const response: z.Command = .{ .cluster = 0xfc10, .id = 0x41, .side = .client, .name = "evidence", .Payload = Payload, .fields = request.fields, .response_to = 0x40 };
// The sleepy's application commands to the coordinator's groups and to its
// broadcast endpoint, with the endpoint's profile and with the wildcard
// profile (`logic.Marks`).
const group_mark: z.Command = .{ .cluster = 0xfc10, .id = logic.group_mark_id, .name = "group_mark" };
const endpoint_mark: z.Command = .{ .cluster = 0xfc10, .id = logic.endpoint_mark_id, .name = "endpoint_mark" };
const wildcard_mark: z.Command = .{ .cluster = 0xfc10, .id = logic.wildcard_mark_id, .name = "wildcard_mark" };
const custom: z.Cluster = .{ .id = 0xfc10, .revision = 1, .name = "selftest", .attributes = &.{attr}, .commands = &.{ request, response, group_mark, endpoint_mark, wildcard_mark } };
const on_off = clusters.on_off.attributes.on_off;
fn custom_instance(comptime side: z.Side) zigbee.ClusterInstance {
    const revision = z.cluster_revision(custom, side);
    return .{ .cluster = custom, .side = side, .handled = .application, .values = if (side == .server) &.{ .{ .attribute = revision, .value = revision.default.? }, .{ .attribute = attr, .value = attr.default.? } } else &.{.{ .attribute = revision, .value = revision.default.? }} };
}
fn device(comptime sleepy: bool) zigbee.Device {
    const main: zigbee.Endpoint = .{
        .id = 1,
        .device_id = if (sleepy) 0x0100 else 0,
        // Both sides send and receive Toggle: the coordinator toggles the
        // sleepy by unicast; the sleepy toggles the coordinator by group and
        // broadcast, which only a receiver with rx-on-when-idle can get. The
        // coordinator's 0xffff Toggle to the sleepy is recorded, not counted.
        .servers = &.{ clusters.basic.instance(.{}), clusters.identify.instance(.{}), clusters.on_off.instance(.{}), custom_instance(.server) },
        .clients = &.{ clusters.on_off.client(), custom_instance(.client) },
    };
    // The coordinator's second endpoint shares both test groups with the
    // first, takes the sleepy's marks, and serves On/Off through the core, so
    // the sleepy's group and broadcast-endpoint Toggles change both.
    const second: zigbee.Endpoint = .{ .id = 2, .device_id = 0, .servers = &.{ clusters.on_off.instance(.{}), custom_instance(.server) } };
    return .{
        .role = if (sleepy) .end_device else .coordinator,
        .sleepy = sleepy,
        .send_capacity = 16,
        .endpoints = if (sleepy) &.{main} else &.{ main, second },
    };
}
/// The ZCL dataset records this device's clusters can need: one attribute
/// record (key 14) per persistent attribute and one reporting record (key 10)
/// per reporting entry (zigbee-esp.md table 6). Which attributes the core
/// persists was not established, so every declared value counts as one
/// attribute record and every reportable server attribute as one reporting
/// entry: upper bounds.
fn records(comptime d: zigbee.Device) board.Records {
    var r: board.Records = .{};
    for (d.endpoints) |ep| {
        for (ep.servers) |instance| for (instance.values) |v| {
            r.attributes += 1;
            if (v.attribute.access.report) r.reporting += 1;
            r.value_bytes = @max(r.value_bytes, z.codec.max_value_len(v.attribute.data_type, v.attribute.Type));
        };
        for (ep.clients) |instance| for (instance.values) |v| {
            r.attributes += 1;
            r.value_bytes = @max(r.value_bytes, z.codec.max_value_len(v.attribute.data_type, v.attribute.Type));
        };
    }
    return r;
}
fn now() u32 {
    return @truncate(@import("microzig").hal.time.get_time_since_boot().to_us() / 1000);
}

pub fn run(comptime sleepy: bool) void {
    Runner(sleepy).run();
}
fn Runner(comptime sleepy: bool) type {
    return struct {
        const Self = @This();
        const Node = board.node_type(sleepy, records(device(sleepy)));
        const App = zigbee.Application(zigbee.esp.Backend, Self, device(sleepy));
        var node: Node = undefined;
        var app: App = .{};
        var handler: Self = .{};
        var results: logic.Results = .{};
        var peer: ?zigbee.Address = null;
        var start: ?u32 = null;
        var boot: u32 = 0;
        var seconds: u16 = 0;
        var started = false;
        var formed = false;
        var order_ok = true;
        var joined = false;
        var changes: u8 = 0;
        var writes: u8 = 0;
        var loss: logic.Losses = .{};
        var local_ok = false;
        var local_changes: u8 = 0;
        var attribute_events: u8 = 0;
        var flags: u8 = 0;
        var remote: Payload = .{ .seconds = 0, .changes = 0, .writes = 0, .losses = 0, .flags = 0, .marks = 0 };
        // The tracked sends of the current `Application` session.
        var sends: logic.SendIds = .{};
        // Coordinator: the unicast Toggles at 8, 14, 270 and 278 s
        // (`logic.unicast_ends`).
        var confirmed: [4]bool = @splat(false);
        var defaults: [4]bool = @splat(false);
        var counts: logic.UnicastCounts = .{};
        // Sleepy: the group Toggle at 20 s and the broadcast Toggle at 26 s.
        var spread_confirmed: [2]bool = @splat(false);
        var unexpected_default = false;
        // Coordinator: its 0xffff Toggle at `logic.broadcast_at`, recorded and
        // not counted. Sleepy: its change count around it.
        var broadcast: logic.BroadcastRecord = .{};
        var broadcast_confirmed: ?bool = null;
        var sleepy_before: ?u8 = null;
        var sleepy_after: ?u8 = null;
        // Coordinator: each endpoint's own On/Off changes from the sleepy's
        // group and broadcast Toggles, and the checks on them.
        var own: [2]u8 = @splat(0);
        var on_off_checks: logic.OnOff = .{};
        // Sleepy: its Toggle to the coordinator's broadcast endpoint and the
        // Default Responses to it.
        var toggle_endpoint_confirmed = false;
        var toggle_defaults: logic.ToggleDefaults = .{};
        var failed_sends: u32 = 0;
        var proof: u8 = 0;
        var custom_check: logic.CustomCheck = .{};
        // Coordinator: the sleepy's marks as delivered. Sleepy: its mark
        // sends and the Default Responses to them; the peer's verdict bits.
        var marks: logic.Marks = .{};
        var mark_sends: logic.MarkSends = .{};
        var wildcard_sent = false;
        var proof_marks: u8 = 0;
        var report_seen = false;
        var report_ok = false;
        var stages: u32 = 0;
        var reset = false;
        var left = false;
        var quiet = true;
        var initialized = false;
        var reset_joined = false;
        var group_ok = false;
        var errors: u32 = 0;
        fn failure(err: anyerror) void {
            errors += 1;
            std.log.err("API operation FAIL detail={s}", .{@errorName(err)});
        }
        pub fn network(_: *Self, application: *App, event: zigbee.NetworkEvent) void {
            std.log.info("API event detail={s} seconds={d}", .{ @tagName(event), seconds });
            switch (event) {
                .ready => {},
                .started => {
                    if (reset and !initialized) quiet = false;
                    started = true;
                    log_network(application);
                },
                .formed => {
                    if (!started) order_ok = false;
                    formed = true;
                    joined = true;
                    log_network(application);
                    log_network_key();
                },
                .joined => {
                    log_network(application);
                    if (!started) order_ok = false;
                    joined = true;
                    if (reset and !initialized) quiet = false;
                    if (initialized) reset_joined = true;
                },
                .device_announced => |a| {
                    if (!sleepy) peer = .{ .short = a.short_address, .ieee = a.ieee, .endpoint = 1 };
                },
                .parent_lost => loss.lost(),
                .left => {
                    joined = false;
                    if (reset) left = true;
                },
                else => {},
            }
        }
        fn log_network(application: *App) void {
            const info = application.network_info() orelse return;
            std.log.info("API network channel={d} pan=0x{x:0>4} short=0x{x:0>4}", .{ info.channel, info.pan_id, info.short_address });
        }
        /// For the bench capture only: the joins use R23 key negotiation, so a
        /// sniffer cannot derive the network key from the well-known link key.
        /// Read with the core's `ezb_secur_get_network_key` (ezbee/secur.h).
        fn log_network_key() void {
            var key: [16]u8 = undefined;
            const rc = zigbee.c.ezb_secur_get_network_key(&key);
            if (rc != zigbee.c.EZB_ERR_NONE) {
                std.log.warn("API network key unavailable rc={d}", .{rc});
                return;
            }
            std.log.info("API network key={x}", .{key[0..]});
        }
        pub fn attribute_changed(_: *Self, _: *App, change: zigbee.AttributeChange) void {
            attribute_events +|= 1;
            if (change.as(1, on_off)) |on| {
                std.log.info("API on_off endpoint=1 value={} seconds={d}", .{ on, seconds });
                if (sleepy) changes +|= 1 else own[0] +|= 1;
            }
            if (!sleepy) if (change.as(2, on_off)) |on| {
                std.log.info("API on_off endpoint=2 value={} seconds={d}", .{ on, seconds });
                own[1] +|= 1;
            };
            if (change.as(1, attr)) |v| {
                if (v == 0x42) writes +|= 1;
            }
        }
        fn snapshot() Payload {
            return .{ .seconds = seconds, .changes = changes, .writes = writes, .losses = loss.recoveries, .flags = flags, .marks = verdict_bits() };
        }
        /// The coordinator's marks and On/Off verdicts; the sleepy's marks and
        /// the confirmation of its Toggle to the broadcast endpoint.
        fn verdict_bits() u8 {
            if (sleepy) return mark_sends.bits() | (if (toggle_endpoint_confirmed) logic.on_off_bit else 0);
            return marks.bits() | (if (on_off_checks.passed(2)) logic.on_off_bit else 0);
        }
        pub fn command(_: *Self, application: *App, req: zigbee.CommandRequest) z.CommandResult {
            if (req.cluster == custom.id and (req.command == group_mark.id or req.command == endpoint_mark.id or req.command == wildcard_mark.id)) {
                const seen: logic.Seen = switch (req.origin) {
                    .unicast => |u| .{ .unicast = .{ .broadcast_endpoint = u.broadcast_endpoint } },
                    .group => |g| .{ .group = g },
                    .broadcast => .broadcast,
                };
                std.log.info("API mark command={d} endpoint={d} origin={s} group=0x{x:0>4} broadcast_endpoint={} seconds={d}", .{ req.command, req.endpoint, @tagName(seen), if (seen == .group) seen.group else 0, seen == .unicast and seen.unicast.broadcast_endpoint, seconds });
                if (!sleepy) marks.observe(req.command, req.endpoint, seen);
                return .{ .status = .success };
            }
            const p = req.as(1, request) orelse return .{ .status = .unsupported_cluster_command };
            peer = req.source;
            proof = p.flags;
            proof_marks = p.marks;
            if (sleepy) {
                if (start == null) start = now() -% (@as(u32, p.seconds) * 1000);
                loss.heard();
            }
            _ = application.respond(response, snapshot()) catch |err| {
                failure(err);
                return .{ .status = .failure };
            };
            return .responded;
        }
        pub fn sent(_: *Self, _: *App, event: zigbee.Sent) void {
            const success = event.outcome == .status and event.outcome.status.status == .success;
            const ok = success and event.remaining == 0;
            const tracked = sends.which(@backingInt(event.id));
            if (tracked) |send| switch (send) {
                .unicast_0 => confirmed[0] = ok,
                .unicast_1 => confirmed[1] = ok,
                .unicast_2 => confirmed[2] = ok,
                .unicast_3 => confirmed[3] = ok,
                .broadcast => broadcast_confirmed = ok,
                .custom => {},
                .report => report_ok = ok,
                .group_toggle => spread_confirmed[0] = ok,
                .broadcast_toggle => spread_confirmed[1] = ok,
                .group_mark => mark_sends.confirm(.group, ok),
                .second_group_mark => mark_sends.confirm(.second_group, ok),
                .endpoint_mark => mark_sends.confirm(.endpoint, ok),
                .toggle_endpoint => toggle_endpoint_confirmed = ok,
            };
            if (!success) failed_sends +|= 1;
            if (tracked != null or !success) log_sent(event);
        }
        /// Records the `SendId` of a tracked send; null for a refused one.
        fn track(send: logic.Tracked, id: ?zigbee.SendId) ?zigbee.SendId {
            sends.track(send, if (id) |value| @backingInt(value) else null);
            return id;
        }
        fn tracked_as(id: ?zigbee.SendId) ?logic.Tracked {
            return sends.which(if (id) |value| @backingInt(value) else null);
        }
        fn log_sent(event: zigbee.Sent) void {
            switch (event.outcome) {
                .status => |s| std.log.info("API sent id={d} remaining={d} status={s} code={d} seconds={d}", .{ @backingInt(event.id), event.remaining, @tagName(s.status), s.code, seconds }),
                else => std.log.info("API sent id={d} remaining={d} outcome={s} seconds={d}", .{ @backingInt(event.id), event.remaining, @tagName(event.outcome), seconds }),
            }
        }
        /// Every APS confirmation `Application` matched to no send.
        fn unmatched_confirm(confirm: [*c]const zigbee.c.ezb_apsde_data_confirm_t) callconv(.c) void {
            if (confirm == null) return;
            const d = confirm.*;
            const head: []const u8 = if (d.asdu) |bytes| bytes[0..@min(d.asdu_length, 5)] else &.{};
            std.log.warn("API unmatched confirm mode={d} dst=0x{x:0>4} dst_ep={d} src_ep={d} cluster=0x{x:0>4} status={d} zcl={any} seconds={d}", .{ d.dst_address.addr_mode, d.dst_address.u.short_addr, d.dst_endpoint, d.src_endpoint, d.cluster_id, d.status, head, seconds });
            // The wildcard mark was sent outside `Application` (`send_wildcard_mark`).
            if (sleepy and wildcard_sent and d.cluster_id == custom.id and d.src_endpoint == 1 and d.dst_endpoint == 0xff and
                head.len == 3 and head[2] == wildcard_mark.id) mark_sends.confirm(.wildcard, d.status == 0);
        }
        /// The wildcard mark's frame; the core reads it until the confirmation.
        var wildcard_frame: [3]u8 = undefined;
        /// `Application.send` gives a frame its source endpoint's declared
        /// profile, and no endpoint can declare the wildcard 0xffff, so this
        /// one stimulus goes through the core's APS data request with the
        /// same arguments the backend's sends use. Its confirmation matches no
        /// send (no `Application` send uses this command) and reaches
        /// `unmatched_confirm`.
        fn send_wildcard_mark(short: u16) void {
            _ = z.codec.encode_header(.{ .frame_type = .cluster, .tsn = 0xa5, .command = wildcard_mark.id }, &wildcard_frame) catch unreachable;
            var address = std.mem.zeroes(zigbee.c.ezb_address_t);
            zigbee.c.ezb_address_set_short(&address, short);
            const rc = zigbee.c.ezb_apsde_data_request(&.{
                .dst_address = address,
                .src_endpoint = 1,
                .dst_endpoint = 0xff,
                .cluster_id = custom.id,
                .profile_id = 0xffff,
                .radius = 0,
                .alias_seq_num = 0,
                .alias_src_addr = 0,
                .tx_options = @intCast(zigbee.c.EZB_APSDE_TX_OPT_ACK_TX),
                .asdu_length = wildcard_frame.len,
                .asdu = &wildcard_frame,
            });
            std.log.info("API mark sent command={d} profile=0xffff rc={d} seconds={d}", .{ wildcard_mark.id, rc, seconds });
            if (rc != zigbee.c.EZB_ERR_NONE) {
                failure(error.WildcardRefused);
                return;
            }
            wildcard_sent = true;
        }
        pub fn zcl_response(_: *Self, _: *App, r: zigbee.Response) void {
            if (r.body == .default_response) {
                // No Default Response may answer the sleepy's group or
                // broadcast Toggle. A reply to the broadcast endpoint comes
                // from each endpoint of the peer, so the sleepy also watches
                // its Toggle window by peer and command, whatever the
                // response's status.
                const from_peer = if (peer) |p| r.source.short == p.short and r.source.endpoint == p.endpoint else false;
                const status = r.body.default_response.status;
                const send = tracked_as(r.send_id);
                std.log.info("API default_response cluster=0x{x:0>4} command={d} status={s} matched={} seconds={d}", .{ r.cluster, r.body.default_response.command, std.enums.tagName(z.Status, status) orelse "other", r.send_id != null, seconds });
                if (sleepy and logic.forbidden_default(seconds, from_peer_device(r.source), r.endpoint, r.cluster, r.body.default_response.command)) unexpected_default = true;
                if (sleepy and from_peer_device(r.source) and r.cluster == 6 and r.body.default_response.command == 2)
                    toggle_defaults.default_response(seconds, r.source.endpoint, status == .success);
                if (!sleepy and from_peer and r.cluster == 6 and r.body.default_response.command == 2 and
                    (r.send_id == null or send == .broadcast)) broadcast.default_response(seconds);
                if (send == .group_toggle or send == .broadcast_toggle) unexpected_default = true;
                if (sleepy and from_peer_device(r.source) and r.cluster == custom.id) {
                    std.log.info("API mark default_response command={d} source_endpoint={d} status={s} seconds={d}", .{ r.body.default_response.command, r.source.endpoint, std.enums.tagName(z.Status, status) orelse "other", seconds });
                    mark_sends.default_response(r.body.default_response.command, r.source.endpoint, status == .success);
                }
                const unicast: ?usize = if (send) |s| switch (s) {
                    .unicast_0 => 0,
                    .unicast_1 => 1,
                    .unicast_2 => 2,
                    .unicast_3 => 3,
                    else => null,
                } else null;
                if (unicast) |i| {
                    defaults[i] = status == .success;
                    if (status == .success) counts.acknowledged(i, seconds);
                }
            }
            if (r.body == .cluster and r.cluster == custom.id and r.body.cluster.command == response.id) {
                remote = z.codec.decode_payload(response, r.body.cluster.payload) catch |err| {
                    failure(err);
                    return;
                };
                if (!sleepy) {
                    counts.observe(remote.changes, seconds);
                    broadcast.observe(remote.changes, seconds);
                }
                if (tracked_as(r.send_id) == .custom) custom_check.observe(seconds);
            }
        }
        pub fn report(_: *Self, _: *App, r: zigbee.Report) void {
            if (r.cluster == 6 and r.endpoint == 1 and std.mem.eql(u8, r.payload, &.{ 0, 0, 0x10, 0 }) or
                (r.cluster == 6 and r.endpoint == 1 and std.mem.eql(u8, r.payload, &.{ 0, 0, 0x10, 1 }))) report_seen = true;
        }
        fn once(bit: u5, at: u16) bool {
            if (seconds < at or stages & (@as(u32, 1) << bit) != 0) return false;
            stages |= @as(u32, 1) << bit;
            return true;
        }
        /// From the peer device, whichever of its endpoints answered.
        fn from_peer_device(source: zigbee.Address) bool {
            return if (peer) |p| source.short == p.short else false;
        }
        fn mark(comptime which: z.Command, dst: zigbee.Destination) ?zigbee.SendId {
            const id = app.send(1, which, .{}, dst) catch |err| {
                failure(err);
                return null;
            };
            std.log.info("API mark sent id={d} command={d} seconds={d}", .{ @backingInt(id), which.id, seconds });
            return id;
        }
        fn destination() zigbee.Destination {
            return .{ .short = peer.? };
        }
        fn toggle(dst: zigbee.Destination) ?zigbee.SendId {
            const id = app.send(1, clusters.on_off.commands.toggle, .{}, dst) catch |err| {
                failure(err);
                return null;
            };
            std.log.info("API toggle id={d} destination={s} seconds={d}", .{ @backingInt(id), @tagName(dst), seconds });
            return id;
        }
        /// The sleepy's end device timeout and keep-alive are the pre-backend
        /// trial's (10 s, 1 s): parent loss must show within each 20 s outage,
        /// and the parent holds a frame for a sleepy child only until it polls.
        fn init_app() !void {
            // The node example's minimum join quality (-67 dBm), set after
            // each Node.init because ezb_core_init restores the default.
            zigbee.c.ezb_nwk_set_min_join_lqi(20);
            // The new session's SendIds start again; the earlier session's
            // verdicts stay.
            sends.new_session();
            try app.init(&node.backend, &handler, .{
                .stack = if (sleepy) .{ .end_device_timeout = .seconds_10, .end_device_keep_alive_ms = 1000 } else .{},
                .commissioning = .{ .auto = .{ .permit_join_seconds = 254 } },
                .backend = .{
                    .tables = .{ .neighbor = if (sleepy) 1 else 64, .key_pairs = if (sleepy) 4 else 64, .groups = 16 },
                    .confirm_hook = unmatched_confirm,
                },
            });
        }
        fn summary() void {
            for (logic.names, results.pass, 0..) |name, ok, i| std.log.info("API {s} {s} detail=check:{d},changes:{d},remote_changes:{d},own_changes:{any},writes:{d},losses:{d},loss_events:{d},rejoins:{d},remote_rejoins:{d},errors:{d},failed_sends:{d},flags:{x},remote_flags:{x},confirmed:{any},defaults:{any},peer_counts:{any},spread_confirmed:{any}", .{ name, if (ok) "PASS" else "FAIL", i, changes, remote.changes, own, writes, loss.outages, loss.events, loss.recoveries, remote.losses, errors, failed_sends, flags, remote.flags, confirmed, defaults, counts.all(), spread_confirmed });
            if (sleepy) {
                std.log.info("API broadcast_ffff recorded changes_before={any} changes_after={any}", .{ sleepy_before, sleepy_after });
            } else {
                std.log.info("API broadcast_ffff recorded sent={} confirmed={any} peer_changes_before={any} peer_changes_after={any} peer_saw={any} responses={d} own_changes_before={d} own_changes_after={any} default_responses={d}", .{ broadcast.sent, broadcast_confirmed, broadcast.peer_before, broadcast.peer_after, broadcast.peer_saw(), broadcast.responses, broadcast.own_before, broadcast.own_after, broadcast.defaults });
            }
            if (sleepy) {
                std.log.info("API marks recorded confirmed={any} group_defaults={d} endpoint_defaults={any} endpoint_wrong={} wildcard_sent={} wildcard_defaults={any} wildcard_wrong={} peer_bits={d}", .{ mark_sends.confirmed, mark_sends.group_defaults, mark_sends.endpoint_defaults, mark_sends.endpoint_wrong, wildcard_sent, mark_sends.wildcard_defaults, mark_sends.wildcard_wrong, proof_marks });
                std.log.info("API toggle_endpoint recorded sent={} confirmed={} success_defaults={any} failure_defaults={any} other_defaults={d}", .{ toggle_defaults.sent, toggle_endpoint_confirmed, toggle_defaults.success, toggle_defaults.failure, toggle_defaults.other });
            } else {
                std.log.info("API marks recorded group={any} group_wrong={} endpoint={any} endpoint_wrong={} wildcard={any} wildcard_wrong={} peer_bits={d}", .{ marks.group, marks.group_wrong, marks.endpoint, marks.endpoint_wrong, marks.wildcard, marks.wildcard_wrong, remote.marks });
                std.log.info("API on_off recorded checks={any} own_changes={any}", .{ on_off_checks.ok, own });
            }
            std.log.info("API counters {any}", .{app.status()});
            std.log.info("API DONE pass={d} fail={d}", .{ results.count(), logic.names.len - results.count() });
        }
        fn run() void {
            boot = now();
            var options = board.setup(sleepy, records(device(sleepy))) catch |err| {
                failure(err);
                finish();
            };
            options.fatal = fatal;
            node.init(options) catch |err| {
                failure(err);
                finish();
            };
            init_app() catch |err| {
                failure(err);
                finish();
            };
            var off = false;
            var last: u32 = now();
            while (now() -% boot < 480000) {
                const tick = now();
                if (start) |s| seconds = @intCast(@min((tick -% s) / 1000, 480));
                const want_off = !sleepy and start != null and logic.outage(@as(u32, seconds) * 1000);
                if (want_off and !off) {
                    app.deinit() catch |err| {
                        failure(err);
                    };
                    node.deinit() catch |err| {
                        failure(err);
                    };
                    off = true;
                }
                if (!want_off and off) {
                    node.init(options) catch |err| {
                        failure(err);
                        finish();
                    };
                    init_app() catch |err| {
                        failure(err);
                        finish();
                    };
                    off = false;
                }
                if (!off) app.process() catch |err| {
                    failure(err);
                };
                if (tick -% last < 1000 or off) continue;
                last = tick;
                if (!sleepy and peer != null and start == null) start = tick;
                if (start == null) continue;
                if (once(0, 1)) {
                    local_changes = attribute_events;
                    app.set(1, attr, 0x31) catch |err| {
                        failure(err);
                    };
                    local_ok = (app.get(1, attr) catch 0) == 0x31;
                    if (!sleepy) {
                        // Application has no group membership operation. Put
                        // both endpoints of the rx-on-when-idle receiver in
                        // both test groups, as the pre-backend trial did.
                        group_ok = true;
                        for (logic.groups) |group| for ([_]u8{ 1, 2 }) |endpoint| {
                            const rc = zigbee.c.ezb_aps_group_table_add(group, endpoint);
                            std.log.info("API group add group=0x{x:0>4} endpoint={d} rc={d}", .{ group, endpoint, rc });
                            if (rc != 0) group_ok = false;
                        };
                    }
                }
                if (once(1, 4)) {
                    results.pass[5] = local_ok and attribute_events == local_changes;
                    if (results.pass[5]) flags |= 1;
                }
                // A restarted coordinator is off the network until the core
                // restores it; a send before then is refused (NotOnNetwork).
                if (!sleepy and peer != null and app.network_info() != null) {
                    if (once(2, 8)) _ = track(.unicast_0, toggle(destination()));
                    if (once(3, 14)) {
                        if (peer.?.ieee) |ieee| _ = track(.unicast_1, toggle(.{ .ieee = .{ .address = ieee, .endpoint = 1 } }));
                    }
                    if (once(6, 32)) remote_write();
                    if (once(7, 270)) _ = track(.unicast_2, toggle(destination()));
                    if (once(8, 278)) {
                        if (peer.?.ieee) |ieee| _ = track(.unicast_3, toggle(.{ .ieee = .{ .address = ieee, .endpoint = 1 } }));
                    }
                    if (once(17, logic.broadcast_at)) {
                        // A refused send is logged by `toggle` and not recorded as sent.
                        if (track(.broadcast, toggle(.{ .broadcast = .{} })) != null) broadcast.send(own[0]);
                    }
                    // Keep a dedicated transaction and its history slot stable
                    // for 16 s. Routine evidence probes resume after that window.
                    if (once(12, 40)) {
                        const id = app.send(1, request, snapshot(), destination()) catch |err| {
                            failure(err);
                            continue;
                        };
                        _ = track(.custom, id);
                        custom_check.begin(seconds);
                    } else if (seconds < 40 or seconds >= 56) {
                        _ = app.send(1, request, snapshot(), destination()) catch |err| {
                            failure(err);
                            continue;
                        };
                    }
                }
                if (sleepy) {
                    if (once(9, 38)) _ = track(.report, app.report(1, clusters.on_off.attributes.on_off, .{ .short = .{ .short = 0, .endpoint = 1 } }) catch |err| blk: {
                        failure(err);
                        break :blk null;
                    });
                    if (report_ok) flags |= 2;
                    // Group and broadcast go to rx-on-when-idle devices only
                    // (0xfffd), so the sleepy sends them and the coordinator
                    // receives them.
                    if (once(19, logic.broadcast_sleepy_before)) sleepy_before = changes;
                    if (once(20, logic.broadcast_sleepy_after)) sleepy_after = changes;
                    if (once(13, 20)) _ = track(.group_toggle, toggle(.{ .group = logic.test_group }));
                    if (once(14, 26)) _ = track(.broadcast_toggle, toggle(.{ .broadcast = .{ .address = 0xfffd } }));
                    if (once(21, logic.group_mark_at[0])) _ = track(.group_mark, mark(group_mark, .{ .group = logic.groups[0] }));
                    if (once(23, logic.group_mark_at[1])) _ = track(.second_group_mark, mark(group_mark, .{ .group = logic.groups[1] }));
                    if (once(22, logic.endpoint_mark_at)) {
                        if (peer) |p| _ = track(.endpoint_mark, mark(endpoint_mark, .{ .short = .{ .short = p.short, .endpoint = 0xff } }));
                    }
                    if (once(24, logic.wildcard_mark_at)) {
                        if (peer) |p| send_wildcard_mark(p.short);
                    }
                    if (once(25, logic.toggle_endpoint_at)) {
                        if (peer) |p| {
                            if (track(.toggle_endpoint, toggle(.{ .short = .{ .short = p.short, .endpoint = 0xff } })) != null) toggle_defaults.send();
                        }
                    }
                    if (spread_confirmed[0] and spread_confirmed[1] and !unexpected_default) flags |= 4 else flags &= ~@as(u8, 4);
                    if (once(10, 300)) {
                        reset = true;
                        app.commission(.factory_reset) catch |err| {
                            failure(err);
                        };
                    }
                    if (reset and !initialized and seconds < 320 and joined and left) quiet = false;
                    if (once(11, 320)) {
                        app.commission(.initialize) catch |err| {
                            failure(err);
                            continue;
                        };
                        initialized = true;
                    }
                    if (left and quiet and reset_joined) flags |= 8;
                    results.pass[0] = started and joined and order_ok;
                    results.pass[1] = proof & 16 != 0;
                    results.pass[2] = proof & 32 != 0;
                    results.pass[3] = proof & 64 != 0;
                    results.pass[4] = writes == 1 and report_ok;
                    results.pass[6] = loss.passed();
                    flags &= ~@as(u8, 16);
                    if (results.pass[6]) flags |= 16;
                    results.pass[7] = flags & 8 != 0;
                    results.pass[8] = proof & 128 != 0;
                    results.pass[9] = proof_marks & logic.group_bit != 0 and mark_sends.passed(.group);
                    results.pass[10] = proof_marks & logic.endpoint_bit != 0 and mark_sends.passed(.endpoint);
                    results.pass[11] = proof_marks & logic.wildcard_bit != 0 and mark_sends.passed(.wildcard);
                    results.pass[12] = proof_marks & logic.on_off_bit != 0 and toggle_endpoint_confirmed;
                } else {
                    results.pass[0] = started and formed and order_ok and peer != null;
                    if (once(15, logic.on_off_checks[0])) sample_on_off(0);
                    if (once(16, logic.on_off_checks[1])) sample_on_off(1);
                    if (once(4, logic.on_off_checks[2])) sample_on_off(2);
                    if (once(18, logic.broadcast_end)) broadcast.close(own[0]);
                    results.pass[1] = confirmed[0] and confirmed[1] and defaults[0] and defaults[1] and counts.passed(0) and counts.passed(1);
                    results.pass[2] = group_ok and on_off_checks.passed(0) and on_off_checks.passed(1) and remote.flags & 4 != 0;
                    results.pass[3] = custom_check.matched;
                    results.pass[4] = remote.writes == 1 and report_seen and remote.flags & 2 != 0;
                    results.pass[6] = remote.losses == 3 and remote.flags & 16 != 0;
                    results.pass[7] = remote.flags & 8 != 0;
                    flags &= 15;
                    if (results.pass[1]) flags |= 16;
                    if (results.pass[2]) flags |= 32;
                    if (results.pass[3]) flags |= 64;
                    results.pass[8] = confirmed[2] and confirmed[3] and defaults[2] and defaults[3] and counts.passed(2) and counts.passed(3);
                    results.pass[9] = marks.group_passed() and remote.marks & logic.group_bit != 0;
                    results.pass[10] = marks.endpoint_passed() and remote.marks & logic.endpoint_bit != 0;
                    results.pass[11] = marks.wildcard_passed() and remote.marks & logic.wildcard_bit != 0;
                    results.pass[12] = on_off_checks.passed(2) and remote.marks & logic.on_off_bit != 0;
                }
                if (!sleepy and results.pass[8]) flags |= 128;
                if (seconds % 10 == 0) {
                    std.log.info("{f}", .{node.status()});
                    if (sleepy) std.log.info("API end_device timeout_code={d} keep_alive_ms={d}", .{ zigbee.c.ezb_nwk_get_ed_timeout(), zigbee.c.ezb_nwk_get_keepalive_interval() });
                }
                if (seconds >= 370) break;
            }
            summary();
            replay();
        }
        /// Both endpoints' On/Off change counts and values read back.
        fn sample_on_off(index: usize) void {
            const first: ?bool = app.get(1, on_off) catch null;
            const second: ?bool = app.get(2, on_off) catch null;
            on_off_checks.sample(index, own, .{ first, second });
            std.log.info("API on_off check={d} changes={any} values={any},{any} pass={} seconds={d}", .{ index, own, first, second, on_off_checks.passed(index), seconds });
        }
        fn remote_write() void {
            // No global-command send in Application. Use the SDK sender only
            // for this Write Attributes stimulus; observe it through the API.
            var value: u8 = 0x42;
            var field = std.mem.zeroes(zigbee.c.ezb_zcl_attribute_t);
            field.id = 0;
            field.data = .{ .type = 0x20, .size = 1, .value = &value };
            // zcl_common.h: cmd_ctrl's three unsigned-char bitfields occupy
            // one byte; translate-c leaves the containing type opaque.
            const Ctrl = extern struct {
                dst_addr: zigbee.c.ezb_address_t,
                dst_ep: u8,
                src_ep: u8,
                cluster_id: u16,
                manuf_code: u16,
                fc: u8,
                cnf_ctx: zigbee.c.ezb_zcl_cmd_cnf_ctx_t,
            };
            const Write = extern struct {
                cmd_ctrl: Ctrl,
                payload: extern struct { attr_number: u8, attr_field: [*c]zigbee.c.ezb_zcl_attribute_t },
            };
            var req = std.mem.zeroes(Write);
            zigbee.c.ezb_address_set_short(&req.cmd_ctrl.dst_addr, peer.?.short);
            req.cmd_ctrl.src_ep = 1;
            req.cmd_ctrl.dst_ep = 1;
            req.cmd_ctrl.cluster_id = custom.id;
            req.payload = .{ .attr_number = 1, .attr_field = &field };
            const rc = zigbee.c.ezb_zcl_write_attr_cmd_req(@ptrCast(&req));
            if (rc != 0) failure(error.WriteRefused);
        }
        fn fatal(reason: zigbee.FatalReason, faults: zigbee.FaultKinds) noreturn {
            std.log.err("API fatal FAIL detail={s},{f}", .{ @tagName(reason), faults });
            results.pass = @splat(false);
            finish();
        }
        fn finish() noreturn {
            summary();
            replay();
        }
        fn replay() noreturn {
            var last = now();
            while (true) {
                if (now() -% last >= 10000) {
                    last = now();
                    summary();
                }
            }
        }
    };
}
