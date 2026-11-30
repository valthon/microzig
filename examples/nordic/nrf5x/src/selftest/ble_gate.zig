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
const hold_us = 200_000;
const host_limit_ms = 35_000;
const public_key_held_flag: u32 = 1 << 31;
// Core v6.2 Vol 4 Part E §7.8.12. Intervals in 1.25 ms, timeout in 10 ms.
const parameters: host.ConnectionParameters = .{
    .interval_min = 6,
    .interval_max = 6,
    .latency = 0,
    .supervision_timeout = 10,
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
var report: [24 * 1024]u8 = undefined;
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
    wall_us: ?u64 = null,
    units: u32 = 0,
    worst_unit_us: UnitTimes = .initFill(0),
    outcome: enum { running, completed, failed, cancelled } = .running,
};
const Repetition = struct {
    control: bool = false,
    window: gate.Window = .{},
    jobs: std.EnumArray(JobKind, ?Job) = .initFill(null),
    active_job: ?JobKind = null,
    worst_step_us: u64 = 0,
    held_opcodes: u16 = 0,
    peer_public_key_hold: ?bool = null,
    encrypted: bool = false,
    held_encryption: bool = false,
    requested_disconnect: bool = false,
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
    dut.identity = .{ .random_static = address };
    append("BLE_GATE send central, peripheral, or uf2\r\n", .{});

    var ran: std.EnumSet(Role) = .{};
    while (true) {
        radio.service();
        pump_console();
        const cdc = console.serial(&usb_device, &usb_controller) orelse continue;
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
    const generation = usb_device.get_configuration_generation();
    if (generation != lines.configuration_generation) {
        lines.sync_configuration(generation);
        report_offset = 0;
        replay_at = 0;
    }
    const cdc = console.serial(&usb_device, &usb_controller) orelse return;
    board.feed_bootloader_fallback();
    // Send outside the measured window. USB still gets polled on every pass.
    if (repetition.window.before != null and repetition.window.after == null) return;
    const now = clock_us();
    if (report_offset == report_len and replay_at != 0 and now >= replay_at) {
        report_offset = 0;
        replay_at = 0;
    }
    if (report_offset < report_len) {
        replay_at = 0;
        report_offset += cdc.write(report[report_offset..report_len]);
    }
    if (report_offset == report_len and replay_at == 0 and cdc.flush()) replay_at = now + 2_000_000;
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
        append("BLE_GATE run={t} result=FAIL hci_init={t}\r\n", .{ role, err });
        return;
    };

    var worst: UnitTimes = .initFill(0);
    var sliced_passed: u8 = 0;
    var control_passed = false;
    var attempted: u8 = 0;
    for (0..samples_per_run + 1) |index| {
        const control = index == samples_per_run;
        repetition = .{ .control = control };
        measuring = true;
        const result = exercise(role);
        observe();
        // If a procedure failed on a live link, still close at our Disconnect.
        if (dut.connection != null) {
            disconnect() catch |err| append("BLE_GATE cleanup_disconnect={t}\r\n", .{err});
        }
        measuring = false;

        const passed = if (control)
            repetition.window.passes(true) and if (repetition.jobs.get(.key_pair)) |job| job.outcome == .completed else false
        else
            result == null and repetition.encrypted and repetition.held_encryption and
                repetition.requested_disconnect and dut.disconnect_reason == 0x16 and
                repetition.window.passes(false) and repetition.worst_step_us <= gate.max_step_us;

        report_repetition(role, index + 1, passed, result);
        attempted += 1;
        if (control) {
            control_passed = passed;
        } else {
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
        if (!control and !passed) configure_host() catch |err| {
            append("BLE_GATE run={t} recovery={t}\r\n", .{ role, err });
            break;
        };
    }
    append("BLE_GATE run={t} worst_sliced_step_us", .{role});
    for (std.enums.values(Unit)) |unit| append(" {t}={d}", .{ unit, worst.get(unit) });
    append("\r\nBLE_GATE run={t} result={s} sliced_passed={d}/{d} control_passed={} attempted={d}\r\n", .{
        role, verdict(sliced_passed == samples_per_run and control_passed), sliced_passed, samples_per_run, control_passed, attempted,
    });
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
            observe();
            const services = try dut.discover();
            try dut.subscribe(services);
            link.limit(host_limit_ms);
            try dut.secure();
        },
        .peripheral => {
            try dut.advertise("MZ-GATE-NRF");
            const deadline = clock_us() + 12_000_000;
            while (dut.connection == null and clock_us() < deadline) try poll(10);
            if (dut.connection == null) return error.Timeout;
            link.limit(host_limit_ms);
            while (!encrypted()) {
                try poll(10);
                if (dut.connection == null) return error.Disconnected;
                if (dut.security) |*session| switch (session.state) {
                    .failed => return error.SecurityFailed,
                    .timed_out => return error.SecurityTimeout,
                    else => {},
                };
            }
        },
    }
    if (!encrypted()) return error.SecurityFailed;
    repetition.encrypted = true;
    if (dut.supervision_timeout_ms != @as(u32, parameters.supervision_timeout) * 10)
        return error.InvalidParameters;
    link.limit(host_limit_ms);
    const hold_until = clock_us() + hold_us;
    while (clock_us() < hold_until) {
        try poll(10);
        if (dut.connection == null) return error.Disconnected;
        if (!encrypted()) return error.SecurityFailed;
        if (dut.supervision_timeout_ms != @as(u32, parameters.supervision_timeout) * 10)
            return error.InvalidParameters;
    }
    repetition.held_encryption = true;
}

fn encrypted() bool {
    const session = if (dut.security) |*s| s else return false;
    return session.encrypted and session.state == .complete;
}

fn disconnect() host.Error!void {
    observe();
    if (repetition.window.after == null) repetition.window.close(source);
    repetition.requested_disconnect = true;
    link.limit(host_limit_ms);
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

fn observe() void {
    if (!measuring or repetition.window.after != null) return;
    if (dut.connection == null) {
        if (repetition.window.before != null) repetition.window.close(source);
        return;
    }
    if (repetition.window.before == null) repetition.window.open(source);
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
        return context(ctx).inner.send_command(packet);
    }

    fn send_acl(ctx: *anyopaque, packet: []const u8) Transport.Error!void {
        return context(ctx).inner.send_acl(packet);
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
        return self.inner.receive(@intCast(@min(remaining, timeout_ms, 10)));
    }

    fn now_ms(ctx: *anyopaque) u64 {
        return context(ctx).inner.now_ms();
    }
};

fn measured_crypto() Crypto {
    return .{ .ptr = &radio, .vtable = &.{
        .random_fn = random,
        .start_fn = start,
        .step_fn = step,
        .cancel_fn = cancel,
    } };
}

fn random(_: *anyopaque, out: []u8) Crypto.Error!void {
    try radio.security_crypto().random(out);
}

fn start(_: *anyopaque, request: Crypto.Job) Crypto.Error!void {
    const timestamp = clock_us();
    try radio.security_crypto().start(request);
    const kind = std.meta.activeTag(request);
    repetition.active_job = kind;
    repetition.jobs.set(kind, .{ .start_us = timestamp });
}

const TimedProvider = struct {
    job: *Job,

    pub fn unit(self: TimedProvider) Crypto.Error!?Crypto.Result {
        const began = if (repetition.control) clock_us() else 0;
        const result = radio.security_crypto().step();
        if (radio.provider.last_unit()) |kind| {
            self.job.units += 1;
            if (repetition.control) {
                const worst = self.job.worst_unit_us.getPtr(kind);
                worst.* = @max(worst.*, clock_us() - began);
            }
        }
        return result;
    }
};

fn step(_: *anyopaque) Crypto.Error!?Crypto.Result {
    const began = clock_us();
    observe();
    const job = &repetition.jobs.getPtr(repetition.active_job.?).*.?;
    const result = gate.step_job(TimedProvider{ .job = job }, repetition.control);
    const ended = clock_us();
    const elapsed = ended - began;
    repetition.worst_step_us = @max(repetition.worst_step_us, elapsed);
    if (!repetition.control) {
        if (radio.provider.last_unit()) |kind| {
            const worst = job.worst_unit_us.getPtr(kind);
            worst.* = @max(worst.*, elapsed);
        }
    }
    if (result) |value| {
        if (value != null) {
            job.outcome = .completed;
            job.wall_us = ended - job.start_us;
            repetition.active_job = null;
        }
    } else |_| {
        job.outcome = .failed;
        job.wall_us = ended - job.start_us;
        repetition.active_job = null;
    }
    return result;
}

fn cancel(_: *anyopaque) void {
    radio.security_crypto().cancel();
    if (repetition.active_job) |kind| {
        const job = &repetition.jobs.getPtr(kind).*.?;
        job.outcome = .cancelled;
        job.wall_us = clock_us() - job.start_us;
        repetition.active_job = null;
    }
}

fn verdict(passed: bool) []const u8 {
    return if (passed) "PASS" else "FAIL";
}

fn report_repetition(role: Role, number: usize, passed: bool, result: ?host.Error) void {
    const before = repetition.window.before;
    const after = repetition.window.after;
    const confirm_held = role == .central and repetition.held_opcodes & (1 << 3) != 0;
    const key_held = if (role == .central) repetition.peer_public_key_hold else repetition.held_opcodes & (1 << 0x0c) != 0;
    append("BLE_GATE run={t} rep={d} control={} result={s} error={?t} encrypted={} hold_200ms={} own_disconnect={} reason={?x}\r\n", .{
        role, number, repetition.control, verdict(passed), result, repetition.encrypted, repetition.held_encryption, repetition.requested_disconnect, dut.disconnect_reason,
    });
    append("BLE_GATE window_us={?d} pends={?d} gap_us={?d} pre_pends={?d} pre_gap_us={?d} confirm_held={} public_key_held={?} nrf_held_opcodes=0x{x} max_step_us={d}\r\n", .{
        repetition.window.duration_us(),   if (after) |s| s.pends else null,           if (after) |s| s.longest_gap_us else null,
        if (before) |s| s.pends else null, if (before) |s| s.longest_gap_us else null, confirm_held,
        key_held,                          repetition.held_opcodes,                    repetition.worst_step_us,
    });
    for (std.enums.values(JobKind)) |kind| {
        const job = repetition.jobs.get(kind) orelse continue;
        append("BLE_GATE job={t} outcome={t} units={d} wall_us={?d} worst_unit_us", .{ kind, job.outcome, job.units, job.wall_us });
        for (std.enums.values(Unit)) |unit| append(" {t}={d}", .{ unit, job.worst_unit_us.get(unit) });
        append("\r\n", .{});
    }
}
