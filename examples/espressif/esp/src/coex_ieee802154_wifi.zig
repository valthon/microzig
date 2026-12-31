const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const radio = hal.radio;
const options = @import("wifi_options");
const qualification = @import("coex_qualification.zig");
const pair_options = @import("pair_options");
const lwip = @import("lwip/include.zig");
pub const exports = @import("lwip/exports.zig");
const c = lwip.c;

var wifi: radio.wifi.Wifi = .{};
var pair_initialized = false;
var pair_socket_ready = false;

var netif: c.netif = undefined;
var attached = std.atomic.Value(bool).init(false);
var tx_gate: @import("lwip/tx_gate.zig") = .{};
var tx_buffer: [1600]u8 = undefined;
var socket: *c.udp_pcb = undefined;
const PendingProbe = struct { run: u8, seq: u8, deadline: u64 };
pub const offer_period_us = 100_000;
// Only the TCP/IP core lock holder may touch the probe queue.
var pending: [if (reset_bench) 1 else qualification.observation_us / offer_period_us + 1]PendingProbe = undefined;
var pending_count: usize = 0;
var transmit_deadline: ?u64 = null;
var vendor_entry_us: ?u64 = null;
var reset_submission: ?struct { run: u8, seq: u8, at: u64 } = null;

pub fn take_reset_submission() @TypeOf(reset_submission) {
    const submission = reset_submission;
    reset_submission = null;
    return submission;
}
var next_arp_request: u64 = 0;
// Published by the lwIP receive callback, sampled by the benchmark task.
const root = @import("root");
const connected_pair = @hasDecl(root, "connected_pair") and root.connected_pair;
const reset_bench = std.mem.eql(u8, pair_options.suite, "bench_coex_shared_reset");
// Retain the previous tag bank while early offers from the new one run.
var echoes: [if (reset_bench) 2 else 1]qualification.Echo = @splat(.{});

fn echo(run: u8) *qualification.Echo {
    return &echoes[if (reset_bench) run & 1 else 0];
}

pub fn start(allocator: std.mem.Allocator) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    return start_monitored(allocator, null, null);
}

pub fn start_monitored(allocator: std.mem.Allocator, observer: ?Observer, after_init: ?*const fn () anyerror!void) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    wifi.init(allocator, .{ .power_save_mode = .none }) catch |err| {
        if (connected_pair and err == error.WifiRollbackPending) pair_initialized = true;
        return err;
    };
    if (connected_pair) pair_initialized = true;
    if (after_init) |verify| try verify();
    try wifi.apply(.{ .sta = .{
        .ssid = options.ssid,
        .password = options.password,
        .auth_method = std.meta.stringToEnum(radio.wifi.AuthMethod, options.auth) orelse return error.InvalidAuth,
    } });
    exports.gpa = allocator;
    c.tcpip_init(null, null);
    const any: [*c]const c.ip4_addr_t = @ptrCast(c.IP4_ADDR_ANY);
    try lwip.c_err(c.netifapi_netif_add(&netif, any, any, any, null, netif_init, c.tcpip_input));
    attached.store(true, .release);
    try associate(observer);
    {
        c.LOCK_TCPIP_CORE();
        defer c.UNLOCK_TCPIP_CORE();
        socket = c.udp_new_ip_type(c.IPADDR_TYPE_V4) orelse return error.OutOfMemory;
        errdefer c.udp_remove(socket);
        var ip: c.ip_addr_t = std.mem.zeroes(c.ip_addr_t);
        const endpoint = try qualification.Endpoint.parse(pair_options.wifi_peer orelse "192.168.4.1:7");
        c.ip_2_ip4(&ip).addr = @bitCast(endpoint.ip);
        try lwip.c_err(c.udp_connect(socket, &ip, endpoint.port));
        c.udp_bind_netif(socket, &netif);
        c.udp_recv(socket, receive_probe, null);
        if (connected_pair) pair_socket_ready = true;
    }
    resolve_neighbor();
}

/// Resolve the echo peer's next hop before the first probe (seq 0), at the
/// probe path's ARP cadence for at most one observation window. The first
/// echo then measures the echo path rather than neighbor resolution, and its
/// submission line shows whether the neighbor was ready. An unresolved
/// neighbor leaves the probe path's own ARP handling in place.
fn resolve_neighbor() void {
    const poll_ms = 1;
    const polls = qualification.observation_us / (poll_ms * 1000);
    const request_every = offer_period_us / (poll_ms * 1000);
    for (0..polls) |poll| {
        {
            c.LOCK_TCPIP_CORE();
            defer c.UNLOCK_TCPIP_CORE();
            const hop = next_hop() orelse return;
            if (neighbor_known(hop)) return;
            if (hop.addr != 0 and poll % request_every == 0) _ = c.etharp_query(&netif, hop, null);
        }
        hal.rtos.sleep(.from_ms(poll_ms));
    }
}

pub const Stage = qualification.WifiStartup.Stage;
pub const Sample = enum { before_connect, begin, poll, end };
pub const Observer = *const fn (Stage, Sample, u64) anyerror!void;

pub fn stage_limit_us(stage: Stage) u32 {
    return qualification.WifiStartup.limit_us(stage, c.DHCP_FINE_TIMER_MSECS);
}

pub fn stage_bank_us(stage: Stage) u32 {
    return qualification.WifiStartup.bank_us(stage, c.DHCP_FINE_TIMER_MSECS);
}

const Completion = struct { timestamp: u64, ok: bool };
var completions: [3]?Completion = @splat(null);

fn record_completion(stage: Stage, ok: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const entry = &completions[@backingInt(stage)];
    if (entry.* != null) return;
    const at = if (stage == .association and ok)
        wifi.bench_association_connected_us() orelse now_us()
    else
        now_us();
    entry.* = .{ .timestamp = at, .ok = ok };
}

fn reset_completions() void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    completions = @splat(null);
}

fn completion(stage: Stage) ?Completion {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return completions[@backingInt(stage)];
}

/// Reserve this probe before completion, under the same mask as its callback.
pub fn reserve_stage_probe(stage: Stage, earliest: u64, cutoff: u64) ?u64 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const now = now_us();
    if (completions[@backingInt(stage)] != null or now < earliest or now >= cutoff) return null;
    return now;
}

// A station may reassociate with the same AP. The association generation
// changes even when its BSSID stays the same.
var association: u32 = 0;
var associated = false;

pub fn connection_id() ?u32 {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    return if (associated and wifi.get_sta_state() == .connected and
        c.ip_2_ip4(&netif.ip_addr).addr != 0) association else null;
}

fn record_association(up: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    if (up) association +%= 1;
    associated = up;
}

pub fn on_event(event: radio.wifi.Event) void {
    switch (event) {
        .ScanDone => |done| record_completion(.scan, done.status == 0),
        .StaConnected => {
            if (connected_pair) record_association(true);
            record_completion(.association, true);
        },
        .StaStop => if (connected_pair) record_association(false),
        .StaDisconnected => {
            if (connected_pair) record_association(false);
            reconnect.disconnected();
        },
        else => {},
    }
}

var reconnect: qualification.Reconnect = .{};

fn reconnect_due(now: u64) void {
    if (reconnect.due(now)) wifi.connect() catch reconnect.failed(now);
}

fn observe(observer: ?Observer, stage: Stage, sample: Sample, timestamp: u64) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    if (observer) |report| try report(stage, sample, timestamp);
}

fn wait_stage(observer: ?Observer, stage: Stage, start_us: u64) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    try observe(observer, stage, .begin, start_us);
    const limit = stage_limit_us(stage);
    const cutoff = start_us + limit;
    const result = poll_stage(observer, stage, cutoff) catch |err| {
        observe(observer, stage, .end, @min(now_us(), cutoff)) catch |drain_err|
            std.log.warn("COEX Wi-Fi stage drain error={t}", .{drain_err});
        return err;
    };
    const pass = qualification.meets_deadline(start_us, if (result.ok) result.timestamp else null, limit);
    if (!@hasDecl(pair_options, "fault")) std.log.info("COEX run={d} direction=wifi_{t} {s} elapsed_us={d} limit_us={d} reconnects={d}", .{
        pair_options.run, stage, if (pass) "PASS" else "FAIL", result.timestamp -| start_us, limit, if (stage == .association) reconnect.retries else 0,
    });
    const survivors = observe(observer, stage, .end, @min(result.timestamp, cutoff));
    if (!pass) return error.WifiStageDeadline;
    try survivors;
}

fn poll_stage(observer: ?Observer, stage: Stage, cutoff: u64) !Completion {
    while (true) {
        // Sample time first so the completion read includes callbacks
        // that could have met the cutoff.
        const now = now_us();
        if (completion(stage)) |done| return done;
        if (now > cutoff) {
            if (!connected_pair and stage == .scan) try radio.wifi.CandidateScan.stop(&wifi);
            return .{ .timestamp = cutoff, .ok = false };
        }
        if (stage == .association) reconnect_due(now);
        try observe(observer, stage, .poll, cutoff);
        hal.rtos.sleep(.from_ms(1));
    }
}

fn associate(observer: ?Observer) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    reset_completions();
    try wifi.start();
    // The timing pair uses the station's association scan. The separate
    // startup benchmark scores a standalone scan before association.
    if (!connected_pair) {
        const scan_start = now_us();
        try radio.wifi.CandidateScan.start(&wifi);
        try wait_stage(observer, .scan, scan_start);
        try radio.wifi.CandidateScan.clear(&wifi);
    }

    var start_us = now_us();
    try observe(observer, .association, .before_connect, start_us);
    reconnect.arm(start_us + stage_limit_us(.association));
    defer reconnect.disarm();
    try wifi.connect();
    try wait_stage(observer, .association, start_us);
    reconnect.disarm();

    start_us = now_us();
    tx_gate.set_enabled(true);
    try lwip.c_err(c.netifapi_netif_common(&netif, c.netif_set_link_up, null));
    try lwip.c_err(c.netifapi_netif_common(&netif, null, c.dhcp_start));
    try wait_stage(observer, .dhcp, start_us);
}

pub fn pause() !void {
    errdefer qualification.mark_failure(@src().fn_name);
    try link_down();
    try wifi.stop();
}

pub fn resume_link() !void {
    errdefer qualification.mark_failure(@src().fn_name);
    return associate(null);
}

pub const resume_monitored = associate;

pub fn verify_rollback(allocator: std.mem.Allocator) !void {
    errdefer qualification.mark_failure(@src().fn_name);
    const rejected: radio.wifi.InitConfig = .{ .country_info = .{ .manual = .{ .total_channel_number = 0 } } };
    if (wifi.init(allocator, rejected)) |_| return error.InvalidCountryAccepted else |err| {
        if (err != error.InvalidArg) return err;
    }
}

pub fn stop() !void {
    errdefer qualification.mark_failure(@src().fn_name);
    if (connected_pair) return stop_pair();
    try link_down();
    attached.store(false, .release);
    {
        c.LOCK_TCPIP_CORE();
        defer c.UNLOCK_TCPIP_CORE();
        c.udp_remove(socket);
    }
    try wifi.deinit();
}

fn stop_pair() !void {
    const had_netif = attached.swap(false, .acq_rel);
    const down = if (had_netif) link_down() else {};
    if (pair_socket_ready) {
        c.LOCK_TCPIP_CORE();
        defer c.UNLOCK_TCPIP_CORE();
        c.udp_remove(socket);
        pair_socket_ready = false;
    }
    const stopped = if (pair_initialized) deinit_pair(&wifi) else {};
    if (stopped) |_| pair_initialized = false else |_| {}
    const removed = if (had_netif) lwip.c_err(c.netifapi_netif_common(&netif, c.netif_remove, null)) else {};
    try stopped;
    try removed;
    try down;
}

pub fn deinit_pair(handle: *radio.wifi.Wifi) !void {
    const deadline = now_us() + std.time.us_per_s;
    while (true) {
        handle.deinit() catch |err| switch (err) {
            error.WouldBlock, error.Timeout => {
                if (now_us() >= deadline) return err;
                hal.rtos.sleep(.from_ms(1));
                continue;
            },
            else => return err,
        };
        return;
    }
}

fn link_down() !void {
    errdefer qualification.mark_failure(@src().fn_name);
    try lwip.c_err(c.netifapi_netif_common(&netif, c.dhcp_release_and_stop, null));
    {
        c.LOCK_TCPIP_CORE();
        defer c.UNLOCK_TCPIP_CORE();
        tx_gate.enabled = false;
        for (pending[0..pending_count]) |probe| record_submission(probe, .wifi_probe_link_down);
        pending_count = 0;
        next_arp_request = 0;
    }
    try lwip.c_err(c.netifapi_netif_common(&netif, c.netif_set_link_down, null));
}

pub fn service() void {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    if (tx_gate.enabled and pending_count != 0) service_locked();
}

pub fn send_probe(run: u8, seq: u8, offered_at: u64) bool {
    return offer_probe(run, seq, offered_at);
}

fn offer_probe(run: u8, seq: u8, offered_at: u64) bool {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    if (!tx_gate.enabled) return false;
    if (pending_count != 0) service_locked();
    if (pending_count == pending.len) return false;
    const probe: PendingProbe = .{ .run = run, .seq = seq, .deadline = offered_at + qualification.observation_us };
    if (now_us() >= probe.deadline) return false;
    echo(run).start(run, seq);
    if (!reset_bench and neighbor_ready(probe)) {
        const failure = transmit(probe);
        record_submission(probe, failure);
        return failure == null;
    }
    pending[pending_count] = probe;
    pending_count += 1;
    return true;
}

fn service_locked() void {
    var retired: usize = 0;
    while (retired < pending_count and pending[retired].deadline <= now_us()) : (retired += 1) {
        record_submission(pending[retired], .wifi_probe_arp_timeout);
    }
    if (retired < pending_count and neighbor_ready(pending[retired])) {
        for (pending[retired..pending_count]) |probe| record_submission(probe, transmit(probe));
        retired = pending_count;
    }
    if (retired == 0) return;
    std.mem.copyForwards(PendingProbe, pending[0 .. pending_count - retired], pending[retired..pending_count]);
    pending_count -= retired;
}

fn record_submission(probe: PendingProbe, failure: ?qualification.NetworkFailure) void {
    if (failure) |cause| echo(probe.run).note_failure(probe.run, probe.seq, cause);
    if ((reset_bench or connected_pair) and failure == null) return;
    std.log.info("COEX run={d} direction=wifi_udp_echo seq={d} submission={s}", .{
        probe.run, probe.seq, if (failure) |cause| @tagName(cause) else "submitted",
    });
}

fn transmit(probe: PendingProbe) ?qualification.NetworkFailure {
    if (now_us() >= probe.deadline) return .wifi_probe_expired;
    const payload = [_]u8{ 'C', 'Z', probe.run, probe.seq };
    const packet = c.pbuf_alloc(c.PBUF_TRANSPORT, payload.len, c.PBUF_RAM) orelse return .wifi_probe_send_failed;
    defer _ = c.pbuf_free(packet);
    if (c.pbuf_take(packet, &payload, payload.len) != c.ERR_OK) return .wifi_probe_send_failed;
    if (now_us() >= probe.deadline) return .wifi_probe_expired;
    transmit_deadline = probe.deadline;
    defer transmit_deadline = null;
    if (reset_bench) vendor_entry_us = null;
    return switch (c.udp_send(socket, packet)) {
        c.ERR_OK => blk: {
            if (reset_bench) {
                const at = vendor_entry_us orelse break :blk .wifi_probe_send_failed;
                reset_submission = .{ .run = probe.run, .seq = probe.seq, .at = at };
            }
            break :blk null;
        },
        c.ERR_TIMEOUT => .wifi_probe_vendor_timeout,
        else => .wifi_probe_send_failed,
    };
}

// Hold the TCP/IP core lock through udp_send so the ARP entry cannot change.
// Only the bench queue holds unresolved probes. lwIP's ARP queue owns no deadline.
fn neighbor_ready(probe: PendingProbe) bool {
    const hop = next_hop() orelse return true;
    if (hop.addr == 0) return false;
    if (neighbor_known(hop)) return true;
    const now = now_us();
    if (now < probe.deadline and now >= next_arp_request) {
        next_arp_request = now + offer_period_us;
        transmit_deadline = probe.deadline;
        defer transmit_deadline = null;
        const request = c.etharp_query(&netif, hop, null);
        std.log.info("COEX run={d} direction=wifi_udp_echo seq={d} arp_pending request_rc={d}", .{ probe.run, probe.seq, request });
    }
    return false;
}

/// The echo peer's next hop, or null when its address needs no neighbor.
/// Under the TCP/IP core lock.
fn next_hop() ?*const c.ip4_addr_t {
    const destination = c.ip_2_ip4(&socket.remote_ip);
    const octets: [4]u8 = @bitCast(destination.addr);
    if (octets[0] & 0xf0 == 0xe0 or c.ip4_addr_isbroadcast_u32(destination.addr, &netif) != 0) return null;
    const on_subnet = (destination.addr ^ c.ip_2_ip4(&netif.ip_addr).addr) & c.ip_2_ip4(&netif.netmask).addr == 0;
    return if (on_subnet or (octets[0] == 169 and octets[1] == 254)) destination else c.ip_2_ip4(&netif.gw);
}

fn neighbor_known(hop: *const c.ip4_addr_t) bool {
    var mac: [*c]c.eth_addr = null;
    var ip: [*c]const c.ip4_addr_t = null;
    return c.etharp_find_addr(&netif, hop, &mac, &ip) >= 0;
}

fn receive_probe(_: ?*anyopaque, _: [*c]c.udp_pcb, packet: [*c]c.pbuf, _: [*c]const c.ip_addr_t, _: u16) callconv(.c) void {
    // lwIP queueing can shift the receipt stamp. The partner gap limit allows for that delay.
    const received_us = now_us();
    defer _ = c.pbuf_free(packet);
    if (irq_load and packet.*.tot_len == load_len) {
        var number: u32 = undefined;
        if (c.pbuf_copy_partial(packet, &number, @sizeOf(u32), 0) == @sizeOf(u32) and load_window.close(number))
            load.replies +%= 1;
        return;
    }
    var bytes: [qualification.NetworkFailure.wire_len]u8 = undefined;
    const len = packet.*.tot_len;
    if (len > bytes.len or c.pbuf_copy_partial(packet, &bytes, len, 0) != len) return;
    // lwIP's connected UDP PCB selects the configured source IP and port.
    if (len == 4 and bytes[0] == 'C' and bytes[1] == 'Z') {
        const history = echo(bytes[2]);
        const new = connected_pair and history.completion(bytes[2], bytes[3]) == null;
        history.record(std.mem.readInt(u16, bytes[2..4], .big), received_us);
        if (new and history.completion(bytes[2], bytes[3]) != null) root.partner_reply(received_us);
    } else if (len == qualification.NetworkFailure.wire_len) {
        echo(bytes[2]).record_failure(bytes[0..len], .wifi);
    }
}

const irq_load = @hasDecl(pair_options, "irq_load") and pair_options.irq_load;
const load_len = qualification.load_datagram_len;
const Load = struct { sent: u32 = 0, refused: u32 = 0, replies: u32 = 0 };
/// Under the TCP/IP core lock.
var load: Load = .{};
var load_window: qualification.LoadWindow = .{};

/// One datagram for the interrupt load bench.
pub fn send_load() void {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    const number = load_window.open(now_us()) orelse {
        load.refused +%= 1;
        return;
    };
    const packet = c.pbuf_alloc(c.PBUF_TRANSPORT, load_len, c.PBUF_RAM) orelse {
        _ = load_window.close(number);
        load.refused +%= 1;
        return;
    };
    defer _ = c.pbuf_free(packet);
    const payload = @as([*]u8, @ptrCast(packet.*.payload.?))[0..load_len];
    @memset(payload, 0x5a);
    @memcpy(payload[0..@sizeOf(u32)], std.mem.asBytes(&number));
    if (c.udp_send(socket, packet) == c.ERR_OK) {
        load.sent +%= 1;
    } else {
        _ = load_window.close(number);
        load.refused +%= 1;
    }
}

pub fn load_counts() Load {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    return load;
}

pub fn reset_load() void {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    load = .{};
    load_window.clear();
}

/// Give up the datagrams that timed out and return how many are still on their way.
pub fn load_outstanding() usize {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    return load_window.outstanding(now_us());
}

pub fn probe_completion(run: u8, seq: u8) ?qualification.Receipt {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    return echo(run).completion(run, seq);
}

pub fn probe_failure(run: u8, seq: u8) ?qualification.NetworkFailure {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    return echo(run).failure(run, seq);
}

pub fn reset_probe_terminal(run: u8, seq: u8, deadline: u64) ?qualification.ProbeTerminal {
    c.LOCK_TCPIP_CORE();
    defer c.UNLOCK_TCPIP_CORE();
    // Retire expired ARP entries before a scorer can count them as unanswered.
    if (pending_count != 0 and pending[0].deadline <= now_us()) service_locked();
    const history = echo(run);
    const receipt = history.completion(run, seq);
    if (receipt) |observed| {
        if (observed.at) |at| {
            if (at <= deadline) return .{ .receipt = observed };
        }
    }
    if (history.failure(run, seq)) |cause| return .{ .failure = cause };
    return if (receipt) |observed| .{ .receipt = observed } else null;
}

fn now_us() u64 {
    return hal.time.get_time_since_boot().to_us();
}

pub fn receive(comptime _: radio.wifi.Interface, bytes: []const u8) void {
    if (!attached.load(.acquire)) return;
    const packet = c.pbuf_alloc(c.PBUF_RAW, @intCast(bytes.len), c.PBUF_POOL) orelse return;
    lwip.c_err(c.pbuf_take(packet, bytes.ptr, @intCast(bytes.len))) catch {
        _ = c.pbuf_free(packet);
        return;
    };
    lwip.c_err(netif.input.?(packet, &netif)) catch {
        _ = c.pbuf_free(packet);
    };
}

fn netif_init(ptr: [*c]c.netif) callconv(.c) c.err_t {
    const nif = &ptr[0];
    @memcpy(&nif.name, "w0");
    nif.linkoutput = output;
    nif.output = c.etharp_output;
    if (c.LWIP_IPV6 != 0) nif.output_ip6 = c.ethip6_output;
    nif.mtu = 1500;
    nif.flags = c.NETIF_FLAG_BROADCAST | c.NETIF_FLAG_ETHARP | c.NETIF_FLAG_ETHERNET;
    @memcpy(&nif.hwaddr, &radio.read_mac(.sta));
    nif.hwaddr_len = 6;
    c.netif_set_status_callback(nif, status_changed);
    c.netif_set_default(nif);
    c.netif_set_up(nif);
    return c.ERR_OK;
}

fn status_changed(nif: [*c]c.netif) callconv(.c) void {
    if (c.ip_2_ip4(&nif[0].ip_addr).addr != 0) record_completion(.dhcp, true);
}

fn output(_: [*c]c.netif, pbuf: [*c]c.pbuf) callconv(.c) c.err_t {
    if (!tx_gate.enabled) return c.ERR_IF;
    const length = pbuf[0].tot_len;
    if (length > tx_buffer.len or c.pbuf_copy_partial(pbuf, &tx_buffer, length, 0) != length) return c.ERR_BUF;
    // The timed suite measures echo traffic with the public TX path.
    // The other coexistence suites score a vendor-entry cutoff.
    if (connected_pair) {
        if (transmit_deadline) |deadline| if (now_us() >= deadline) return c.ERR_TIMEOUT;
        wifi.send_packet(.sta, tx_buffer[0..length]) catch return c.ERR_IF;
        return c.ERR_OK;
    }
    if (transmit_deadline) |deadline| {
        const at = radio.wifi.CandidateTx.send_before(&wifi, .sta, tx_buffer[0..length], deadline) catch |err| {
            if (reset_bench) std.log.info("COEX reset_wifi vendor_tx_error={t}", .{err});
            return if (err == error.Timeout) c.ERR_TIMEOUT else c.ERR_IF;
        };
        if (reset_bench) vendor_entry_us = at;
    } else {
        wifi.send_packet(.sta, tx_buffer[0..length]) catch return c.ERR_IF;
    }
    return c.ERR_OK;
}
