//! XIAO nRF52840 Sense pairing gate, reported over USB CDC.
//! Send "central" for run 1 (default ESP peer), or "peripheral" for run 2
//! (ESP peer built with -Dble_gate_peer_central=true). Send "uf2" to reflash.
const std = @import("std");
const microzig = @import("microzig");
const console = @import("cdc_console");
const gate = @import("ble_gate_window.zig");
const board = microzig.board;
const nrf = microzig.hal;
const usb = microzig.core.usb;
const ble = nrf.ble;
const host = microzig.drivers.ble.host;
const Transport = microzig.drivers.base.HCI_Transport;
const Crypto = microzig.drivers.base.SMP_Crypto;
const Unit = @typeInfo(@TypeOf(@as(ble.Ble, undefined).provider.last_unit())).optional.child;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .hal = .{ .ble = true } };

comptime {
    microzig.export_startup();
}

const Role = enum { central, peripheral };
const JobKind = std.meta.Tag(Crypto.Job);
const samples_per_run = 10;
const host_limit_ms = 35_000;
const public_key_held_flag: u32 = 1 << 31;
// Core v6.2 Vol 4 Part E §7.8.12. Intervals in 1.25 ms, timeout in 10 ms.
const parameters: host.ConnectionParameters = .{
    .interval_min = gate.Parameters.required.interval,
    .interval_max = gate.Parameters.required.interval,
    .latency = gate.Parameters.required.latency,
    .supervision_timeout = gate.Parameters.required.timeout,
};

const USBD = nrf.usbd.USBD;
var usb_device: USBD = undefined;
var usb_controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "ble_gate",
    .device_capabilities = USBD.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "BLE Gate CDC", .itf_data_str = "BLE Gate CDC Data" } },
)}) = .init;
var lines: console.Lines = .{};
// Keep both runs available for replay, including their void attempts.
var report: [32 * 1024]u8 = undefined;
var report_len: usize = 0;
var report_offset: usize = 0;
var replay_at: u64 = 0;
const FailureRtt = microzig.cpu.rtt.RTT(.{
    .up_channels = &.{.{ .name = "Terminal", .buffer_size = 1024, .mode = .no_block_skip }},
    .exclusive_access = null,
    .linker_section = ".bss",
});

var radio: ble.Ble = .{};
var link: BoundedTransport = undefined;
var dut: host.Host = undefined;
var repetition: Repetition = .{};
var measuring = false;

const Source = struct {
    pub fn now_us(_: Source) u64 {
        return clock_us();
    }

    pub fn low_priority_stats(_: Source) ble.LowPriorityStats {
        return radio.low_priority_stats();
    }
};
const source: Source = .{};

const UnitTimes = std.EnumArray(Unit, u64);
const Job = struct {
    start_us: u64,
    finished_us: ?u64 = null,
    units: u32 = 0,
    worst_unit_us: UnitTimes = .initFill(0),
    outcome: enum { running, completed, failed, cancelled } = .running,
};
const Repetition = struct {
    role: Role = .central,
    control: bool = false,
    trial: gate.Trial = .{},
    unexpected_role: bool = false,
    disconnect_checkpoint: ?gate.Checkpoint = null,
    window: gate.Window = .{},
    jobs: std.EnumArray(JobKind, ?Job) = .initFill(null),
    active_job: ?JobKind = null,
    worst_step_us: u64 = 0,
    worst_encrypt_us: u64 = 0,
    encrypt_calls: usize = 0,
    held_opcodes: u16 = 0,
    peer_public_key_hold: ?bool = null,
    traffic: gate.Traffic = .{},
    encrypted: bool = false,
    held_encryption: bool = false,
};

pub fn init() void {
    // nRF52840 PS v1.11, POWER RESETREAS. The fallback clears the flags.
    append("BLE_GATE reset_reason=0x{x}\r\n", .{@as(u32, @bitCast(nrf.power.reset_reason()))});
    _ = board.arm_bootloader_fallback(20_000);
    board.mark(1);
    nrf.init();
    board.init();
}

pub fn main() void {
    radio.init(.crystal) catch |err| boot_failure("radio_init", err);
    usb_device = USBD.init() catch |err| boot_failure("usb_init", err);
    radio.enable() catch |err| usb_failure("radio_enable", err);
    const address = ble.static_address() catch |err| usb_failure("identity", err);
    board.mark(2);
    link = .{ .inner = radio.transport() };
    dut = .init(link.interface());
    dut.on_att_packet = att_packet;
    dut.identity = .{ .random_static = address };
    append("BLE_GATE send central, peripheral, or uf2\r\n", .{});

    var ran: std.EnumSet(Role) = .{};
    while (true) {
        radio.service();
        pump_console();
        const owner = console.Identity.from_key(lines.connection) orelse continue;
        const cdc = console.serial_for(&usb_device, &usb_controller, owner) orelse continue;
        // Publish the boot line before accepting the first run command.
        if (report_offset < report_len) continue;
        var rx: [64]u8 = undefined;
        for (rx[0..cdc.read(&rx)]) |byte| {
            const command = lines.push(byte) orelse continue;
            if (std.mem.eql(u8, command, "uf2")) board.reboot_to_bootloader();
            const role = std.meta.stringToEnum(Role, command) orelse continue;
            if (ran.contains(role)) continue;
            ran.insert(role);
            run(role);
            // A run polls: the rest of this input belongs to its terminal only.
            if (!console.Identity.eql(console.Identity.from_key(lines.connection), owner)) break;
        }
    }
}

fn append(comptime format: []const u8, args: anytype) void {
    const line = std.fmt.bufPrint(report[report_len..], format, args) catch @panic("BLE gate report overflow");
    report_len += line.len;
}

fn boot_failure(stage: []const u8, err: anyerror) noreturn {
    append("BLE_GATE {s}={t}\r\n", .{ stage, err });
    FailureRtt.init();
    _ = FailureRtt.write(0, report[0..report_len]);
    while (true) radio.service();
}

fn usb_failure(stage: []const u8, err: anyerror) noreturn {
    append("BLE_GATE {s}={t}\r\n", .{ stage, err });
    while (true) {
        radio.service();
        pump_console();
    }
}

fn pump_console() void {
    console.poll(&usb_device, &usb_controller);
    const current = console.identity(&usb_device, &usb_controller);
    if (!console.Identity.eql(console.Identity.from_key(lines.connection), current)) {
        lines.sync(console.Identity.key(current));
        report_offset = 0;
        replay_at = 0;
    }
    const cdc = console.serial(&usb_device, &usb_controller) orelse return;
    board.feed_bootloader_fallback();
    // Send outside the measured window. USB still gets polled on every pass.
    if (measuring and repetition.window.before != null and repetition.window.after == null) return;
    const now = clock_us();
    if (report_offset == report_len and replay_at != 0 and now >= replay_at) {
        report_offset = 0;
        replay_at = 0;
    }
    if (report_offset < report_len) {
        replay_at = 0;
        report_offset += cdc.write(report[report_offset..report_len]);
    }
    // A closed terminal takes and drops the report, which does not complete it.
    if (report_offset == report_len and replay_at == 0 and cdc.flush() and cdc.session().eligible())
        replay_at = now + 2_000_000;
}

fn clock_us() u64 {
    return nrf.time.get_time_since_boot().to_us();
}

fn configure_host() host.Error!void {
    link.limit(host_limit_ms);
    try dut.initialize();
    try dut.configure_security(.{ .crypto = measured_crypto(), .io = .no_input_output });
}

fn run(role: Role) void {
    append("BLE_GATE run={t} start single_boot=required gap_limit_us={d} step_limit_us={d} control_gap_min_us={d}\r\n", .{
        role, gate.max_gap_us, gate.max_step_us, gate.min_control_gap_us,
    });
    configure_host() catch |err| {
        append("BLE_GATE run={t} result=FAIL hci_init={t} attempted=0 void=0\r\n", .{ role, err });
        return;
    };

    var worst: UnitTimes = .initFill(0);
    var sliced_passed: u8 = 0;
    var control_passed = false;
    var attempts: gate.RunAttempts = .{};
    while (attempts.repetitions <= samples_per_run) {
        const control = attempts.repetitions == samples_per_run;
        repetition = .{ .role = role, .control = control };
        const reset_serial = dut.reset_serial;
        measuring = true;
        const result = exercise(role);
        observe();
        // If a procedure failed on a live link, still close at our Disconnect.
        const cleanup_error: ?host.Error = cleanup: {
            if (dut.connection != null and repetition.disconnect_checkpoint == null)
                disconnect() catch |err| break :cleanup err;
            break :cleanup null;
        };
        measuring = false;

        const termination: gate.Trial.Termination = if (result) |err|
            if (err == error.Disconnected) .disconnected else .local_error
        else
            .completed;
        const outcome: gate.Trial.Outcome = if (dut.reset_serial != reset_serial or
            repetition.unexpected_role or cleanup_error != null)
            .failed
        else
            repetition.trial.classify(termination, repetition.encrypted);
        const is_void = outcome == .establishment_void;
        const passed = outcome == .completed and repetition.traffic.passes() and repetition.window.passes(control) and
            (if (control) completed_control_key_pair() else repetition.worst_step_us <= gate.max_step_us);

        const within_budget = attempts.record(is_void);
        report_repetition(role, attempts.attempted, if (is_void) "VOID" else verdict(passed), outcome, result);
        if (cleanup_error) |err| append("BLE_GATE cleanup_disconnect={t}\r\n", .{err});
        if (!within_budget) {
            append("BLE_GATE run={t} void_limit={d} cause=ConnectionFailedToBeEstablished\r\n", .{ role, gate.RunAttempts.max_voids });
            break;
        }
        if (!is_void and control) {
            control_passed = passed;
        } else if (!is_void) {
            sliced_passed += @intFromBool(passed);
            for (repetition.jobs.values) |maybe_job| {
                const job = maybe_job orelse continue;
                for (&worst.values, job.worst_unit_us.values) |*total, sample| total.* = @max(total.*, sample);
            }
        }
        radio.service();
        pump_console();

        // A failed attempt can leave an initiation, scan, or link in flight.
        // Reset HCI before retrying on the same boot.
        if (is_void or (!control and !passed)) configure_host() catch |err| {
            append("BLE_GATE run={t} recovery={t}\r\n", .{ role, err });
            break;
        };
    }
    append("BLE_GATE run={t} worst_sliced_step_us", .{role});
    for (std.enums.values(Unit)) |unit| append(" {t}={d}", .{ unit, worst.get(unit) });
    append("\r\nBLE_GATE run={t} result={s} sliced_passed={d}/{d} control_passed={} attempted={d} void={d}\r\n", .{
        role, verdict(sliced_passed == samples_per_run and control_passed), sliced_passed, samples_per_run, control_passed, attempts.attempted, attempts.voids,
    });
}

fn completed_control_key_pair() bool {
    const end = repetition.window.after orelse return false;
    const job = repetition.jobs.get(.key_pair) orelse return false;
    const finished_us = job.finished_us orelse return false;
    return job.outcome == .completed and finished_us <= end.at_us;
}

fn exercise(role: Role) ?host.Error {
    pair(role) catch |err| return err;
    disconnect() catch |err| return err;
    return null;
}

fn pair(role: Role) host.Error!void {
    link.limit(host_limit_ms);
    defer observe();
    switch (role) {
        .central => {
            const peer = try scan_peer();
            link.limit(host_limit_ms);
            try dut.connect_address(peer, 8_000, parameters);
            try check_link();
            const services = try dut.discover();
            try check_link();
            try dut.subscribe(services);
            try check_link();
            link.limit(host_limit_ms);
            try dut.secure();
        },
        .peripheral => {
            try dut.advertise("MZ-GATE-NRF");
            observe();
            const deadline = clock_us() + 12_000_000;
            while (dut.connection == null and repetition.trial.end == null and clock_us() < deadline) try poll(10);
            if (repetition.trial.end != null) return error.Disconnected;
            if (dut.connection == null) return error.Timeout;
            try check_link();
            link.limit(host_limit_ms);
            while (!encrypted()) {
                try poll(10);
                try check_link();
                if (dut.security) |*session| {
                    // Includes an expiry recorded while a started SMP PDU drains.
                    if (session.timed_out()) return error.SecurityTimeout;
                    if (session.state == .failed) return error.SecurityFailed;
                }
            }
        },
    }
    try check_link();
    if (!encrypted()) return error.SecurityFailed;
    repetition.encrypted = true;
    link.limit(host_limit_ms);
    const hold_start = clock_us();
    repetition.traffic.pairing.finish(hold_start);
    repetition.traffic.hold.begin(hold_start);
    const hold_until = hold_start + gate.min_hold_us;
    while (clock_us() < hold_until) {
        // During the hold only an idle poll is normal. Propagate local
        // errors even if cleanup later disconnects successfully.
        dut.poll(10) catch |err| if (err != error.Timeout) return err;
        try check_link();
        if (!encrypted()) return error.SecurityFailed;
    }
    repetition.traffic.hold.finish(clock_us());
    repetition.held_encryption = true;
}

fn encrypted() bool {
    const session = if (dut.security) |*s| s else return false;
    return session.encrypted and session.state == .complete;
}

fn check_link() host.Error!void {
    observe();
    if (!repetition.trial.active(host_link())) return error.Disconnected;
    if (repetition.unexpected_role or repetition.trial.bad_parameters != null) return error.InvalidParameters;
}

fn disconnect() host.Error!void {
    observe();
    if (repetition.trial.active(host_link()) and repetition.disconnect_checkpoint == null) {
        // The ISR only latches the pending flag and timestamp. The foreground
        // handled count distinguishes earlier work from an outstanding pend.
        const handled = radio.stats.handled;
        const snapshot: gate.Snapshot = .read(source);
        repetition.disconnect_checkpoint = .{ .snapshot = snapshot, .handled = handled };
        repetition.traffic.freeze(snapshot.at_us);
    }
    link.limit(host_limit_ms);
    defer observe();
    try dut.disconnect();
}

fn scan_peer() host.Error!host.Advertisement {
    var found: ?host.Advertisement = null;
    dut.on_advertisement = advertisement;
    dut.advertisement_context = &found;
    defer {
        dut.on_advertisement = null;
        dut.advertisement_context = null;
    }
    try dut.scan(true);
    const deadline = clock_us() + 8_000_000;
    while (found == null and clock_us() < deadline) try poll(10);
    try dut.scan(false);
    return found orelse error.Timeout;
}

fn advertisement(ctx: ?*anyopaque, ad: *const host.Advertisement) void {
    const name = ad.name() orelse return;
    // ADV_IND is the legacy connectable undirected report (Core v6.2 Vol 4 Part E §7.7.65.2).
    if (ad.event_type != 0 or !std.mem.eql(u8, name, "MZ-GATE-C6")) return;
    const found: *?host.Advertisement = @ptrCast(@alignCast(ctx.?));
    found.* = ad.*;
}

fn poll(timeout_ms: u32) host.Error!void {
    defer observe();
    dut.poll(timeout_ms) catch |err| switch (err) {
        error.Timeout, error.InvalidPacket => {},
        else => return err,
    };
}

fn host_link() gate.HostLink {
    return .{ .handle = dut.connection, .epoch = dut.connection_epoch };
}

fn att_packet(h: *const host.Host, tx: bool, pdu: []const u8) void {
    if (tx or !measuring or repetition.disconnect_checkpoint != null or
        !repetition.trial.active(.{ .handle = h.connection, .epoch = h.connection_epoch }))
        return;
    const session = if (h.security) |*s| s else return;
    const phase: gate.Traffic.Phase = if (repetition.encrypted and !repetition.held_encryption and session.encrypted)
        .hold
    else if (!repetition.encrypted)
        .pairing
    else
        return;
    const handle = if (h.central) h.peer_notify else host.gatt.value_handle;
    repetition.traffic.record(phase, clock_us(), h.central, handle, pdu);
}

fn observe() void {
    if (!measuring) return;
    const current = host_link();
    if (link.pending_event) |pending| {
        link.pending_event = null;
        switch (repetition.trial.observe(pending.event, pending.before, current)) {
            .none => {},
            .opened => {
                repetition.unexpected_role = dut.central != (repetition.role == .central);
                repetition.window.open(source);
            },
            .closed => {
                if (repetition.trial.end.?.own_disconnect) {
                    repetition.window.close_at(repetition.disconnect_checkpoint.?.snapshot);
                } else {
                    const end: gate.Snapshot = .read(source);
                    repetition.window.close_at(if (repetition.disconnect_checkpoint) |checkpoint| checkpoint.continue_to(end) else end);
                }
                repetition.traffic.freeze(repetition.window.after.?.at_us);
            },
        }
    }
    if (repetition.disconnect_checkpoint != null or !repetition.trial.active(current)) return;
    if (dut.security) |*session| {
        if (session.held.len != 0) {
            const op = session.held.bytes[0];
            if (op < 16) repetition.held_opcodes |= @as(u16, 1) << @intCast(op);
        }
    }
    if (dut.central and dut.notifications != 0 and dut.notification_len == 4) {
        const flag = std.mem.readInt(u32, dut.notification[0..4], .little) & public_key_held_flag != 0;
        repetition.peer_public_key_hold = (repetition.peer_public_key_hold orelse false) or flag;
    }
}

const BoundedTransport = struct {
    inner: Transport,
    cutoff: u64 = 0,
    pending_event: ?struct { event: gate.Event, before: gate.HostLink } = null,

    fn limit(self: *BoundedTransport, ms: u32) void {
        self.cutoff = self.inner.now_ms() + ms;
    }

    fn interface(self: *BoundedTransport) Transport {
        return .{ .ptr = self, .vtable = &.{
            .send_command_fn = send_command,
            .send_acl_fn = send_acl,
            .receive_fn = receive,
            .now_ms_fn = now_ms,
        } };
    }

    fn context(ctx: *anyopaque) *BoundedTransport {
        return @ptrCast(@alignCast(ctx));
    }

    fn send_command(ctx: *anyopaque, packet: []const u8) Transport.Error!void {
        try context(ctx).inner.send_command(packet);
        if (measuring and repetition.disconnect_checkpoint != null and repetition.trial.active(host_link()) and
            packet.len == 6 and host.wire.read16(packet[0..2]) == gate.disconnect_opcode and
            host.wire.read16(packet[3..5]) == dut.connection.?)
            repetition.trial.disconnect_command = .sent;
    }

    fn send_acl(ctx: *anyopaque, packet: []const u8) Transport.Error!void {
        try context(ctx).inner.send_acl(packet);
        if (measuring and !repetition.trial.smp_started) {
            observe();
            observe_smp(packet);
        }
    }

    fn receive(ctx: *anyopaque, timeout_ms: u32) Transport.Error!Transport.Packet {
        const self = context(ctx);
        // Read a window boundary before servicing a pending SWI5.
        observe();
        radio.service();
        board.feed_bootloader_fallback();
        pump_console();
        const remaining = self.cutoff -| self.inner.now_ms();
        if (remaining == 0) return error.TransportFailed;
        // Bound individual USB/foreground service intervals even inside secure().
        const packet = try self.inner.receive(@intCast(@min(remaining, timeout_ms, 10)));
        if (measuring and packet.len <= packet.bytes.len) {
            if (packet.kind == .event) {
                const before = host_link();
                repetition.trial.observe_command_status(packet.data(), before);
                if (gate.Event.parse(packet.data())) |event| self.pending_event = .{ .event = event, .before = before };
            } else if (packet.kind == .acl and !repetition.trial.smp_started) {
                observe_smp(packet.data());
            }
        }
        return packet;
    }

    fn now_ms(ctx: *anyopaque) u64 {
        return context(ctx).inner.now_ms();
    }
};

fn observe_smp(packet: []const u8) void {
    repetition.trial.observe_acl(packet, host_link());
    if (repetition.trial.smp_started)
        repetition.traffic.pairing.begin(clock_us());
}

fn measured_crypto() Crypto {
    return .{ .ptr = &radio, .vtable = &.{
        .random_fn = random,
        .encrypt_fn = encrypt,
        .start_fn = start,
        .step_fn = step,
        .cancel_fn = cancel,
    } };
}

fn random(_: *anyopaque, out: []u8) Crypto.Error!void {
    try radio.security_crypto().random(out);
}

fn encrypt(_: *anyopaque, key: *const [16]u8, block: *const [16]u8) Crypto.Error![16]u8 {
    if (repetition.disconnect_checkpoint != null) return radio.security_crypto().encrypt(key, block);
    const began = clock_us();
    defer {
        repetition.worst_encrypt_us = @max(repetition.worst_encrypt_us, clock_us() - began);
        repetition.encrypt_calls += 1;
    }
    return radio.security_crypto().encrypt(key, block);
}

fn start(_: *anyopaque, request: Crypto.Job) Crypto.Error!void {
    observe();
    if (!repetition.trial.active(host_link())) return error.CryptoFailed;
    const timestamp = clock_us();
    try radio.security_crypto().start(request);
    if (repetition.disconnect_checkpoint != null) return;
    const kind = std.meta.activeTag(request);
    repetition.active_job = kind;
    repetition.jobs.set(kind, .{ .start_us = timestamp });
}

const TimedProvider = struct {
    job: ?*Job,

    pub fn unit(self: TimedProvider) Crypto.Error!?Crypto.Result {
        const job = self.job orelse return radio.security_crypto().step();
        const began = if (repetition.control) clock_us() else 0;
        const result = radio.security_crypto().step();
        if (radio.provider.last_unit()) |kind| {
            job.units += 1;
            if (repetition.control) {
                const worst = job.worst_unit_us.getPtr(kind);
                worst.* = @max(worst.*, clock_us() - began);
            }
        }
        return result;
    }
};

fn step(_: *anyopaque) Crypto.Error!?Crypto.Result {
    const began = clock_us();
    observe();
    if (repetition.disconnect_checkpoint != null)
        return gate.step_job(TimedProvider{ .job = null }, repetition.control);
    const kind = repetition.active_job.?;
    const job = &repetition.jobs.getPtr(kind).*.?;
    const job_began = if (repetition.control) clock_us() else began;
    const result = gate.step_job(TimedProvider{ .job = job }, repetition.control);
    const ended = clock_us();
    const elapsed = ended - began;
    repetition.worst_step_us = @max(repetition.worst_step_us, elapsed);
    if (repetition.control) {
        // The whole-job step deliberately prevents foreground receive.
        repetition.traffic.pairing.exclude_blocked_time(ended - job_began);
    } else {
        if (radio.provider.last_unit()) |unit| {
            const worst = job.worst_unit_us.getPtr(unit);
            worst.* = @max(worst.*, elapsed);
        }
    }
    if (result) |value| {
        if (value != null) {
            job.outcome = .completed;
            job.finished_us = ended;
            repetition.active_job = null;
        }
    } else |_| {
        job.outcome = .failed;
        job.finished_us = ended;
        repetition.active_job = null;
    }
    return result;
}

fn cancel(_: *anyopaque) void {
    radio.security_crypto().cancel();
    if (repetition.disconnect_checkpoint != null) return;
    if (repetition.active_job) |kind| {
        const job = &repetition.jobs.getPtr(kind).*.?;
        job.outcome = .cancelled;
        job.finished_us = clock_us();
        repetition.active_job = null;
    }
}

fn verdict(passed: bool) []const u8 {
    return if (passed) "PASS" else "FAIL";
}

fn report_repetition(role: Role, number: usize, verdict_text: []const u8, outcome: gate.Trial.Outcome, result: ?host.Error) void {
    const before = repetition.window.before;
    const after = repetition.window.after;
    const confirm_held = role == .central and repetition.held_opcodes & (1 << 3) != 0;
    const key_held = if (role == .central) repetition.peer_public_key_hold else repetition.held_opcodes & (1 << 0x0c) != 0;
    const end = repetition.trial.end;
    append("BLE_GATE run={t} rep={d} control={} result={s} error={?t} encrypted={} hold_200ms={} own_disconnect={} reason={?x}\r\n", .{
        role, number, repetition.control, verdict_text, result, repetition.encrypted, repetition.held_encryption, if (end) |e| e.own_disconnect else false, if (end) |e| e.reason else null,
    });
    if (repetition.trial.connection) |connection| {
        append("BLE_GATE epoch={d} handle=0x{x} initial_interval={d} initial_latency={d} initial_timeout={d} role_matches={}\r\n", .{
            connection.epoch, connection.handle, connection.initial.interval, connection.initial.latency, connection.initial.timeout, !repetition.unexpected_role,
        });
    }
    if (repetition.trial.bad_parameters) |bad| {
        append("BLE_GATE invalid_interval={d} invalid_latency={d} invalid_timeout={d}\r\n", .{ bad.interval, bad.latency, bad.timeout });
    }
    append("BLE_GATE traffic={s} pairing_rx={d} hold_rx={d} pairing_gap_us={d} hold_gap_us={d} hold_started={} smp_started={} outcome={t}\r\n", .{
        if (role == .central) "notifications" else "write_commands",
        repetition.traffic.pairing.packets,
        repetition.traffic.hold.packets,
        repetition.traffic.pairing.longest_gap_us,
        repetition.traffic.hold.longest_gap_us,
        repetition.encrypted,
        repetition.trial.smp_started,
        outcome,
    });
    append("BLE_GATE window_us={?d} pends={?d} gap_us={?d} pre_pends={?d} pre_gap_us={?d} confirm_held={} public_key_held={?} nrf_held_opcodes=0x{x} max_step_us={d}\r\n", .{
        repetition.window.duration_us(),   if (after) |s| s.pends else null,           if (after) |s| s.longest_gap_us else null,
        if (before) |s| s.pends else null, if (before) |s| s.longest_gap_us else null, confirm_held,
        key_held,                          repetition.held_opcodes,                    repetition.worst_step_us,
    });
    append("BLE_GATE max_encrypt_us={d} encrypt_calls={d}\r\n", .{ repetition.worst_encrypt_us, repetition.encrypt_calls });
    for (std.enums.values(JobKind)) |kind| {
        const job = repetition.jobs.get(kind) orelse continue;
        append("BLE_GATE job={t} outcome={t} units={d} wall_us={?d} worst_unit_us", .{ kind, job.outcome, job.units, if (job.finished_us) |finished| finished - job.start_us else null });
        for (std.enums.values(Unit)) |unit| append(" {t}={d}", .{ unit, job.worst_unit_us.get(unit) });
        append("\r\n", .{});
    }
}
