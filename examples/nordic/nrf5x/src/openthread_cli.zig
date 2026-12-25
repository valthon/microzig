//! A Thread node with OpenThread's command line over USB CDC, on the XIAO nRF52840 Sense.
//!
//! To form a network: `dataset init new`, `dataset commit active`, `ifconfig up`, `thread start`.
//! `dataset active -x` prints the dataset another node joins with. `help` lists the commands.
//! Besides OpenThread's own, `uf2` enters the bootloader and `stats` reports on this port.
//!
//! The settings are in the last 64 KiB of the QSPI flash. If another application has data there, the
//! node starts only after the command `erase`.
const std = @import("std");
const microzig = @import("microzig");
const openthread = @import("openthread");
const crypto = @import("thread_crypto_options");
const kat = @import("selftest/cc310_kat.zig");
const evidence = @import("selftest/coex_evidence.zig");
const coex_pass = @import("selftest/coex_pass.zig");
const console = @import("cdc_console");
const flash_claim = @import("flash_claim.zig");
const nrf = microzig.hal;
const board = microzig.board;
const usb = microzig.core.usb;
const USBD = nrf.usbd.USBD;
const QspiFlash = nrf.drivers.QspiFlash;
const cc310_provider = @import("cc310_provider.zig");
/// For the KAT, which counts the adapter's calls.
pub const cc310_adapter = cc310_provider;
const provider = openthread.crypto_provider;
var crypto_diagnostics: provider.Diagnostics = .{};

pub const openthread_crypto: provider.Provider = .{
    .Sha256 = if (crypto.hardware_sha) cc310_provider.Sha256 else provider.SoftwareSha256,
    .p256 = .{
        .steps = if (crypto.point_steps) cc310_provider.steps else null,
        .multiply = cc310_provider.multiply,
    },
    .fault_policy = .{ .sha256 = .fail, .p256 = .fail },
    .diagnostics = if (crypto.point_steps or crypto.hardware_sha) &crypto_diagnostics else null,
    .fatal = provider_fatal,
};

pub const panic = std.debug.FullPanic(on_panic);
pub const microzig_options: microzig.Options = .{
    .hal = .{
        .ble = crypto.ble,
        .cc310_p256 = crypto.ble,
        .ieee802154 = true,
        .usb_track_dtr = crypto.kat,
        .ieee802154_enhanced = true,
        .cc310_trng = @fromBackingInt(@backingInt(crypto.cc310_trng)),
    },
};
pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = log });

comptime {
    _ = microzig.export_startup();
}

const sector_count = 5;
/// A sector for the claim, then the store. The self-tests use the last sectors of the flash.
const flash_base = board.flash_qspi_config.capacity - 64 * 1024;
const flash_size = (1 + sector_count) * QspiFlash.erase_size;
const Store = microzig.drivers.kv_store.Store(
    QspiFlash,
    openthread.settings.Key,
    openthread.settings.store_options(QspiFlash, sector_count, .{}),
);

const BleHost = microzig.drivers.ble.host.Host;
var ble_radio: if (crypto.ble) nrf.ble.Ble else void = if (crypto.ble) .{} else {};
var ble_host: if (crypto.ble) BleHost else void = undefined;
var radio: nrf.ieee802154.Radio = undefined;
var node: openthread.Node(.{ .Settings = Store }) = undefined;
var clock: nrf.drivers.ClockDevice = .{};
var qspi: nrf.qspi.QSPI = .{};
const join_admission = @import("join_gate.zig");
var join_gate: join_admission.JoinGate = .{};
var longest_ble_service_gap_us: u64 = 0;
/// A measured hold passes only below 200 ms minus the clock-reading bound: each `hal.time`
/// reading falls short of the true instant by less than 32 us (whole RTC ticks of 1/32768 s,
/// then a floor to microseconds, port/nordic/nrf5x/src/hal/time.zig:169-173), so a gap of two
/// readings is within 32 us of the true gap and a reading below this proves a hold under 200 ms
/// (docs/design/nrf-cc310.md, Timing budget, hold reading).
const hold_pass_below_us: u64 = 200_000 - 32;
var longest_process_us: u64 = 0;
var longest_command_us: u64 = 0;
var coex_window: coex_pass.Window = .{};
var stats_replies: u64 = 0;
var stats_windows: u64 = 0;

var reseed: coex_pass.Reseed = .{};
var reseed_draws_left: u16 = 0;
var pass_started_primed = false;

var device: USBD = undefined;
var device_started = false;
var lines: console.Lines = .{};
var controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .vendor = .{ .id = 0x1209, .str = "MicroZig" },
    .product = .{ .id = 0x0001, .str = "MicroZig Thread CLI" },
    .bcd_device = .v1_00,
    .runtime_serial = usb_serial,
    .device_capabilities = USBD.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 50 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Thread CDC", .itf_data_str = "Thread CDC Data" } },
)}) = .init;

/// Text waiting for USB, so that a host that does not read never holds up the radio. Text that
/// does not fit is dropped.
const out = struct {
    var buffer: [16 * 1024]u8 = undefined;
    var head: usize = 0;
    var len: usize = 0;

    fn write(text: []const u8) void {
        for (text[0..@min(text.len, buffer.len - len)]) |byte| {
            buffer[(head + len) % buffer.len] = byte;
            len += 1;
        }
    }

    fn print(comptime format: []const u8, args: anytype) void {
        var line: [256]u8 = undefined;
        write(std.fmt.bufPrint(&line, format, args) catch "(line too long)\r\n");
    }

    fn send() void {
        const session = check_report_session() orelse return;
        const serial = console.serial(&device, &controller) orelse return;
        const count = if (report_delivery) |delivery| @min(len, delivery.pending) else len;
        const n = serial.write(buffer[head..@min(head + count, buffer.len)]);
        head = (head + n) % buffer.len;
        len -= n;
        _ = serial.flush();
        if (report_delivery) |*delivery| {
            if (delivery.complete(session, n, serial.tx_idle())) {
                report_delivery = null;
                if (comptime crypto.coex_qualification) stats_replies += 1;
                report_reset();
            }
        }
    }
};

/// Keep RESETREAS across the board fallback. The KAT and bench have distinct
/// breadcrumb stages so flashing one does not inherit the other image's report.
const running_stage = if (crypto.kat) 0xCA70 else 0xCA72;
const done_stage = if (crypto.kat) 0xCA71 else 0xCA73;
const waiting_stage = if (crypto.kat) 0xCA74 else 0xCA75;
const retained_reset: *volatile u32 = @ptrFromInt(0x2000000c);
var boot: kat.Boot = undefined;
var report_delivery: ?evidence.ReportDelivery = null;

fn report_reset() void {
    if (comptime crypto.kat or crypto.coex_qualification) {
        board.mark(done_stage);
        retained_reset.* = evidence.reported_reset(boot.reason);
    }
}

// Called after polling by both the command loop and the panic sender.
fn check_report_session() ?evidence.ReportSession {
    const session = report_session();
    if (report_delivery) |delivery| {
        if (!delivery.same_session(session)) {
            report_delivery = null;
            out.len = 0;
            if (comptime crypto.kat) kat_terminal.generation = null;
        }
    }
    return session;
}

fn report_session() ?evidence.ReportSession {
    if (console.serial(&device, &controller) == null) return null;
    const terminal: ?u32 = if (comptime crypto.kat) terminal: {
        if (!device.terminal_open()) return null;
        break :terminal device.get_terminal_generation();
    } else null;
    return .{ .configuration = device.get_configuration_generation(), .terminal = terminal };
}

fn await_report_delivery() void {
    if (report_session()) |session| {
        report_delivery = .{ .session = session, .pending = out.len };
    } else {
        out.len = 0;
    }
}

pub fn init() void {
    if (comptime crypto.kat or crypto.coex_qualification) {
        const marker: evidence.RunMarker = switch (board.breadcrumb.*) {
            board.breadcrumb_magic | done_stage => .reported,
            board.breadcrumb_magic | waiting_stage => .waiting,
            board.breadcrumb_magic | running_stage => .running,
            else => .none,
        };
        const boot_reason: u32 = @bitCast(nrf.power.reset_reason());
        const saved = evidence.boot_reset(boot_reason, if (marker == .none) 0 else retained_reset.*, marker);
        retained_reset.* = saved.reason;
        if (marker != .running) board.mark(waiting_stage);
        boot = .{
            .reason = saved.reason,
            .boot_reason = boot_reason,
            .unfinished = marker == .running,
            .unexpected = saved.unexpected,
        };
    }
    _ = board.arm_bootloader_fallback(20_000);
    nrf.init();
}

pub fn main() !void {
    board.init();
    if (comptime crypto.ble) {
        try ble_radio.init(.crystal);
        try ble_radio.enable();
        ble_host = BleHost.init(ble_radio.transport());
        ble_host.identity = .{ .random_static = try nrf.ble.static_address() };
        try ble_host.initialize();
        try ble_host.advertise(if (crypto.cli_join_gate) "CC310 Thread" else "CC310 Coex Bench");
        device = try USBD.init();
    } else {
        nrf.clocks.hfxo.start();
        device = .init();
    }
    device_started = true;

    try radio.init(.{});
    if (comptime crypto.point_steps or crypto.hardware_sha) cc310_provider.init();
    try node.init(.{
        .radio = radio.ieee802154_radio(),
        .clock = clock.clock_device(),
        .flash = try init_flash(),
        .entropy = fill_random,
        .eui64 = nrf.ieee802154.eui64(),
        .aes = encrypt_block,
        .fatal = fatal,
    });
    openthread.cli.init(node.instance, out.write);
    if (comptime crypto.kat) {
        while (!device.terminal_open()) {
            console.poll(&device, &controller);
            board.feed_bootloader_fallback();
        }
        const scope = node.enter();
        defer scope.leave();
        const session = report_session();
        board.mark(running_stage);
        kat.run(capture_kat, boot);
        if (kat_live_delivered and session != null and std.meta.eql(session, report_session())) {
            report_reset();
            kat_terminal.generation = session.?.terminal;
        }
    }

    var line: [openthread.cli.max_line_len + 1]u8 = undefined;
    var previous_ble_service: ?u64 = null;
    var stats_request: ?u32 = null;
    if (comptime crypto.coex_qualification) board.mark(running_stage);
    while (true) {
        if (comptime crypto.ble) {
            const now = nrf.time.get_time_since_boot().to_us();
            if (previous_ble_service) |previous| {
                const gap = now - previous;
                longest_ble_service_gap_us = @max(longest_ble_service_gap_us, gap);
                if (comptime crypto.coex_qualification)
                    coex_window.record(gap, cc310_provider.pass_calls, entropy_calls, pass_started_primed);
            }
            if (comptime crypto.coex_qualification) {
                cc310_provider.pass_calls = .{};
                entropy_calls = 0;
                pass_started_primed = reseed.ready();
            }
            previous_ble_service = now;
            try poll_ble();
            // Report only after the interval that contained the request closes.
            if (stats_request) |generation| {
                if (!device.is_connected() or generation != device.get_configuration_generation()) {
                    stats_request = null;
                } else if (!crypto.coex_qualification or out.len == 0) {
                    stats_request = null;
                    print_stats();
                }
            }
        }
        const start = nrf.time.get_time_since_boot().to_us();
        board.feed_bootloader_fallback();
        node.process();
        const processed = nrf.time.get_time_since_boot().to_us();
        if (read_command(null, stats_request == null)) |command| {
            if (crypto.ble and std.mem.eql(u8, command, "stats")) {
                stats_request = device.get_configuration_generation();
            } else {
                run_command(command, &line);
            }
        }
        if (comptime crypto.coex_qualification) poll_reseed_prime();
        longest_process_us = @max(longest_process_us, processed - start);
        longest_command_us = @max(longest_command_us, nrf.time.get_time_since_boot().to_us() - processed);
    }
}

var kat_report: [16 * 1024]u8 = undefined;
var kat_len: usize = 0;
var kat_live_delivered = true;
var kat_terminal: console.TerminalReplay = .{};

/// Keeps each line for the replay and sends it at once, so the last line on the host names the
/// case a reset or a hang interrupted.
fn capture_kat(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(kat_report[kat_len..], fmt, args) catch @panic("CC310 KAT report overflow");
    kat_len += text.len;
    if (!console.deliver_all(&device, &controller, text)) kat_live_delivered = false;
}

/// The command is borrowed until the next call.
fn read_command(erase_prompt: ?[]const u8, allow_input: bool) ?[]const u8 {
    console.poll(&device, &controller);
    lines.sync_configuration(device.get_configuration_generation());
    const session = check_report_session();
    if (comptime crypto.kat) {
        const current = session orelse {
            lines.clear();
            kat_terminal.generation = null;
            out.head = 0;
            out.len = 0;
            return null;
        };
        if (kat_terminal.on_open(current.terminal.?, kat_report[0..kat_len], erase_prompt)) |replay| {
            lines.clear();
            out.head = 0;
            out.len = 0;
            out.write(replay);
            if (erase_prompt == null and kat_len != 0) await_report_delivery();
        }
    }
    if (session == null) {
        lines.clear();
        return null;
    }
    const serial = console.serial(&device, &controller).?;
    defer out.send();
    if (!allow_input or report_delivery != null) return null;

    for (0..64) |_| {
        var byte: [1]u8 = undefined;
        if (serial.read(&byte) == 0) break;
        switch (byte[0]) {
            0x08, 0x7f => {
                if (lines.len != 0) {
                    lines.len -= 1;
                    out.write("\x08 \x08");
                }
                continue;
            },
            '\r' => out.write("\r\n"),
            '\n' => if (lines.len != 0) out.write("\r\n"),
            else => out.write(&byte),
        }
        const command = std.mem.trim(u8, lines.push(byte[0]) orelse continue, " \t");
        if (std.mem.eql(u8, command, "uf2")) board.reboot_to_bootloader();
        return command;
    }
    return null;
}

fn run_command(command: []const u8, line: *[openthread.cli.max_line_len + 1]u8) void {
    if (command.len >= line.len) return out.write("Error: the line is too long\r\n> ");
    if (std.mem.eql(u8, command, "stats")) return print_stats();
    if (comptime crypto.coex_qualification) {
        if (std.mem.eql(u8, command, "prime-reseed")) {
            if (reseed_draws_left != 0) return out.write("Error: reseed priming is running\r\n> ");
            reseed_draws_left = 2 * coex_pass.Reseed.interval + 1;
            return;
        }
    }
    @memcpy(line[0..command.len], command);
    line[command.len] = 0;
    openthread.cli.input_line(line[0..command.len :0]);
}

extern fn microzig_ot_bench_random_get(buffer: [*c]u8, size: u16) openthread.c.otError;

comptime {
    if (crypto.coex_qualification) @export(&bench_random_get, .{ .name = "otPlatCryptoRandomGet" });
}

fn bench_random_get(buffer: [*c]u8, size: u16) callconv(.c) openthread.c.otError {
    const before = entropy_calls;
    const result = microzig_ot_bench_random_get(buffer, size);
    reseed.observe(result == openthread.c.OT_ERROR_NONE, entropy_calls != before);
    return result;
}

fn poll_reseed_prime() void {
    if (reseed_draws_left == 0) return;
    const scope = node.enter();
    defer scope.leave();
    for (0..16) |_| {
        if (reseed.ready()) break;
        var byte: [1]u8 = undefined;
        const result = bench_random_get(&byte, byte.len);
        std.crypto.secureZero(u8, &byte);
        if (result != openthread.c.OT_ERROR_NONE) {
            reseed_draws_left = 0;
            return out.print("Error: reseed priming draw failed ({d})\r\n> ", .{result});
        }
        reseed_draws_left -= 1;
        if (reseed_draws_left == 0) break;
    }
    if (reseed.ready()) {
        reseed_draws_left = 0;
        out.write("Reseed primed\r\nDone\r\n> ");
    } else if (reseed_draws_left == 0) {
        out.write("Error: priming draw budget exhausted\r\n> ");
    }
}

fn poll_ble() !void {
    ble_radio.service();
    const was_connected = ble_host.connection != null;
    var disconnected = false;
    ble_host.poll(0) catch |err| switch (err) {
        error.Timeout => {},
        error.Disconnected => disconnected = true,
        else => return err,
    };
    if (comptime crypto.cli_join_gate) {
        if (join_gate.paused) {
            const joiner = openthread.c.otJoinerGetState(node.instance);
            const commissioner = openthread.c.otCommissionerGetState(node.instance);
            const srp_has_name = join_admission.has_srp_host_name(openthread.c, node.instance);
            try join_gate.resume_if_done(&ble_host, openthread.c, joiner, commissioner, srp_has_name);
            return;
        }
    }
    if ((was_connected or disconnected) and ble_host.connection == null) {
        try join_admission.resume_advertising(&ble_host);
    }
}

comptime {
    if (crypto.cli_join_gate) {
        @export(&start_joiner, .{ .name = "microzig_ot_cli_joiner_start" });
        @export(&start_commissioner, .{ .name = "microzig_ot_cli_commissioner_start" });
        @export(&set_srp_host_name, .{ .name = "microzig_ot_cli_srp_client_set_host_name" });
    }
}

fn start_joiner(
    instance: ?*openthread.c.otInstance,
    pskd: [*c]const u8,
    url: [*c]const u8,
    vendor: [*c]const u8,
    model: [*c]const u8,
    version: [*c]const u8,
    data: [*c]const u8,
    callback: openthread.c.otJoinerCallback,
    context: ?*anyopaque,
) callconv(.c) openthread.c.otError {
    return join_gate.start(&ble_host, openthread.c, openthread.c.otJoinerStart, .{
        instance, pskd, url, vendor, model, version, data, callback, context,
    });
}

fn start_commissioner(
    instance: ?*openthread.c.otInstance,
    state_callback: openthread.c.otCommissionerStateCallback,
    joiner_callback: openthread.c.otCommissionerJoinerCallback,
    context: ?*anyopaque,
) callconv(.c) openthread.c.otError {
    return join_gate.start(&ble_host, openthread.c, openthread.c.otCommissionerStart, .{
        instance, state_callback, joiner_callback, context,
    });
}

fn set_srp_host_name(instance: ?*openthread.c.otInstance, name: [*c]const u8) callconv(.c) openthread.c.otError {
    return join_gate.set_srp_host_name(&ble_host, openthread.c, instance, name);
}

fn provider_fatal() noreturn {
    board.reset();
}

fn print_stats() void {
    if (comptime crypto.ble) {
        out.print("BLE connected: {}\r\nBLE connection epoch: {d}\r\nLongest BLE service gap: {d} us\r\nThread hold below 200 ms: {}\r\n", .{
            ble_host.connection != null, ble_host.connection_epoch,
            longest_ble_service_gap_us,  longest_ble_service_gap_us != 0 and longest_ble_service_gap_us < hold_pass_below_us,
        });
    }
    if (comptime crypto.coex_qualification) {
        stats_windows += 1;
        out.print("Stats reply: {d}\r\nStats window: {d}\r\nReset reason: 0x{x} (boot: 0x{x}, unfinished: {}, unexpected: {})\r\n", .{
            stats_replies + 1, stats_windows, boot.reason, boot.boot_reason, boot.unfinished, boot.unexpected,
        });
        const trng_failure = if (comptime crypto.cc310_trng == .off)
            "off"
        else if (nrf.cc310.trng.health().failure) |failure|
            @tagName(failure)
        else
            "none";
        out.print("Provider faults: p256={d} sha256={d}\r\nTRNG failure: {s}\r\n", .{
            provider.counts(.p256).faults, provider.counts(.sha256).faults, trng_failure,
        });
        out.print("Build: optimize={t} trng={t} hardware_sha={} secret_max_us={?d} public_max_us={?d}\r\n", .{
            @import("builtin").mode, crypto.cc310_trng,    crypto.hardware_sha,
            crypto.secret_max_us,    crypto.public_max_us,
        });
        out.print("P-256 passes: {d}, max gap: {d} us, hooks: {d}, secret: {d}, public: {d}\r\n", .{
            coex_window.p256_passes,  coex_window.p256_max_us,  coex_window.calls.hooks,
            coex_window.calls.secret, coex_window.calls.public,
        });
        out.print("P-256 passes with entropy: {d}, max gap: {d} us, entropy calls: {d}\r\nEntropy calls outside P-256 passes: {d}\r\n", .{
            coex_window.reseed_passes,      coex_window.reseed_max_us,
            coex_window.p256_entropy_calls, coex_window.other_entropy_calls,
        });
        out.print("DRBG ready: {}\r\nPrimed P-256 reseed passes: {d}\r\n", .{
            reseed.ready(), coex_window.primed_reseed_passes,
        });
        coex_window = .{};
    }
    out.print("radio faults: {d}\r\nlongest process: {d} us\r\nlongest command: {d} us\r\nDone\r\n> ", .{
        node.adapter.faults, longest_process_us, longest_command_us,
    });
    if (comptime crypto.coex_qualification) await_report_delivery();
    if (comptime crypto.ble) longest_ble_service_gap_us = 0;
    longest_process_us = 0;
    longest_command_us = 0;
}

/// The node's settings are in the board's QSPI flash: erasing the chip's own flash stops the CPU, for
/// long enough that a sleepy child's poll goes unanswered.
fn init_flash() !QspiFlash {
    try qspi.init(board.flash_qspi_config);
    try qspi.wait_flash_ready();
    const id = try qspi.read_jedec_id();
    if (!std.mem.eql(u8, &id, &board.flash_jedec_id)) return error.UnexpectedJedecId;
    try board.enable_flash_quad(&qspi);

    const region = try QspiFlash.init(&qspi, flash_base, flash_size);
    if (!try flash_claim.claim(region, flash_size)) {
        wait_for_erase();
        try flash_claim.erase(region, flash_size);
        if (!try flash_claim.claim(region, flash_size)) return error.FlashNotErased;
        out.write("Done\r\n> ");
    }
    return QspiFlash.init(&qspi, flash_base + QspiFlash.erase_size, sector_count * QspiFlash.erase_size);
}

fn wait_for_erase() void {
    var buffer: [256]u8 = undefined;
    const prompt = std.fmt.bufPrint(&buffer, "The QSPI flash has other data at 0x{x}. `erase` erases {d} KiB there for the settings.\r\n> ", .{ flash_base, flash_size / 1024 }) catch @panic("QSPI erase prompt overflow");
    while (true) {
        out.write(prompt);
        const command = while (true) {
            board.feed_bootloader_fallback();
            if (comptime crypto.ble) poll_ble() catch @panic("BLE host failed");
            if (read_command(prompt, true)) |command| break command;
        };
        if (std.mem.eql(u8, command, "erase")) return;
    }
}

/// The factory device ID, as the board's bootloader reports it.
fn usb_serial() usb.descriptor.String {
    const serial = struct {
        var data: [2 + 2 * 16]u8 = undefined;
    };
    const id = microzig.chip.peripherals.FICR.DEVICEID;
    var text: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&text, "{X:0>8}{X:0>8}", .{ id[1].raw, id[0].raw }) catch unreachable;
    serial.data = usb.descriptor.String.encode_ascii(text.len, &text);
    return .{ .data = &serial.data };
}

/// Entropy calls around each KAT timing sample or within one coexistence pass.
pub var entropy_calls: u32 = 0;

fn fill_random(buffer: []u8) error{EntropyUnavailable}!void {
    if (comptime crypto.kat or crypto.coex_qualification) entropy_calls +%= 1;
    const limit_us = 10_000 + 2_000 * @as(u64, buffer.len);
    const deadline = nrf.time.get_time_since_boot().add_duration(.from_us(limit_us));
    if (comptime crypto.ble) {
        nrf.ble.random_bytes(buffer) catch return error.EntropyUnavailable;
    } else {
        nrf.rng.fill(buffer, .enabled, deadline) catch return error.EntropyUnavailable;
    }
    switch (comptime crypto.cc310_trng) {
        .off => {},
        .harvest => _ = nrf.cc310.trng.mix(buffer),
        .collect => nrf.cc310.trng.xor_fill(buffer, deadline) catch return error.EntropyUnavailable,
    }
}

fn encrypt_block(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) !void {
    output.* = if (comptime crypto.ble)
        try ble_radio.security_crypto().encrypt(key, input)
    else
        try nrf.ecb.encrypt_block(key, input);
}

fn fatal(cause: openthread.FatalCause) noreturn {
    if (cause == .reset_request) board.reset(); // `reset` and `factoryreset`
    std.debug.panic("Thread node stopped: {t}", .{cause});
}

/// Repeat the report over USB until the watchdog enters the bootloader.
fn on_panic(message: []const u8, return_address: ?usize) noreturn {
    microzig.cpu.interrupt.disable_interrupts();
    const address = return_address orelse @returnAddress();
    if (!device_started) {
        if (comptime crypto.ble) board.reset();
        nrf.clocks.hfxo.start();
        device = .init();
    }
    var count: usize = 0;
    while (true) : (count += 1) {
        if (count % 1_000_000 == 0) out.print("\r\npanic: {s} at 0x{x}\r\n", .{ message, address });
        console.poll(&device, &controller);
        out.send();
    }
}

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    out.print("[" ++ @tagName(scope) ++ "] " ++ comptime level.asText() ++ ": " ++ format ++ "\r\n", args);
}
