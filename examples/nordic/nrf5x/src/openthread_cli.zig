//! A Thread node with OpenThread's command line over USB CDC, on the XIAO nRF52840 Sense.
//!
//! To form a network: `dataset init new`, `dataset commit active`, `ifconfig up`, `thread start`.
//! `dataset active -x` prints the dataset another node joins with. `help` lists the commands.
//! Besides OpenThread's own, `uf2` enters the bootloader, and `stats` prints the radio's faults and
//! the main loop's longest passes, after the BLE and crypto figures of the images that have them.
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
const command_line = @import("openthread_console");
const cli = command_line.CommandLine(openthread, Board);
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

const sector_count = flash_claim.qspi_store_sectors;
/// A sector for the claim, then the store. The self-tests use the last sectors of the flash.
const flash_base = board.flash_qspi_config.capacity - flash_claim.qspi_region_from_end;
const flash_size = flash_claim.qspi_region_size(QspiFlash.erase_size);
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
var coex_window: coex_pass.Window = .{};
var stats_replies: u64 = 0;
var stats_windows: u64 = 0;
/// The configuration generation a deferred `stats` was asked on, in the BLE images.
var stats_request: ?u32 = null;
/// The board's commands other than `uf2` wait for the main loop: `erase` reads the line itself.
var serving = false;

var reseed: coex_pass.Reseed = .{};
var reseed_draws_left: u16 = 0;
var pass_started_primed = false;

var device: USBD = undefined;
var device_started = false;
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

/// USB CDC, as the shared command line uses it. A report waiting for delivery holds back input and
/// any text queued after it.
const Board = struct {
    /// The session the line editor was last given, and the number that tells it of a new one.
    var line_session: ?LineSession = null;
    var line_generation: u32 = 0;
    const LineSession = struct {
        /// The configuration and the CDC terminal session in it (`console.Identity.key`).
        identity: ?u64,
        report: evidence.ReportSession,
    };
    /// What `write` passed to the port since the last `flush`.
    var written: usize = 0;

    /// A number for the configuration and the CDC terminal session in it, so that a partial
    /// command never crosses into another terminal.
    pub fn connection() ?u64 {
        console.poll(&device, &controller);
        const session = check_report_session() orelse {
            if (comptime crypto.kat) {
                kat_terminal.generation = null;
                cli.out.clear();
            }
            return null;
        };
        if (comptime crypto.kat) {
            if (kat_terminal.on_open(session.terminal.?, kat_report[0..kat_len], erase_prompt)) |replay| {
                cli.out.clear();
                if (erase_prompt == null and kat_len != 0) {
                    // The report whole, after the header that gives its length and CRC-32.
                    var header: [kat_header_max]u8 = undefined;
                    if (!cli.out.write_whole(command_line.report_header(&header, kat_suite, replay)) or
                        !cli.out.write_whole(replay)) @panic("CC310 KAT replay does not fit");
                    await_report_delivery();
                } else {
                    cli.out.write(replay);
                }
            }
        }
        return line_number(session);
    }

    /// A new configuration or terminal session, or in the KAT image a reopened terminal, drops a
    /// partial line.
    fn line_number(session: evidence.ReportSession) u32 {
        const current: LineSession = .{ .identity = console.Identity.key(console.identity(&device, &controller)), .report = session };
        if (!std.meta.eql(line_session, current)) {
            line_session = current;
            line_generation +%= 1;
        }
        return line_generation;
    }

    /// In the Initial session, before the host has raised DTR. USBD does not retire by detach, so
    /// the first rise starts a new session and drops what CDC holds (`CDC.set_control_line_state`).
    pub fn awaiting_terminal() bool {
        const serial = console.serial(&device, &controller) orelse return false;
        return serial.session().phase == .initial;
    }

    pub fn read(buffer: []u8) usize {
        if (stats_request != null or report_delivery != null) return 0;
        const serial = console.serial(&device, &controller) orelse return 0;
        return serial.read(buffer);
    }

    pub fn write(bytes: []const u8) usize {
        const serial = console.serial(&device, &controller) orelse return 0;
        const count = if (report_delivery) |delivery| @min(bytes.len, delivery.pending) else bytes.len;
        const n = serial.write(bytes[0..count]);
        written += n;
        return n;
    }

    pub fn flush() void {
        defer written = 0;
        const serial = console.serial(&device, &controller) orelse return;
        _ = serial.flush();
        if (report_delivery) |*delivery| {
            if (delivery.complete(report_session(), written, serial.session().tx_idle)) {
                report_delivery = null;
                if (comptime crypto.coex_qualification) stats_replies += 1;
                report_reset();
            }
        }
    }

    pub fn run_command(command: []const u8) bool {
        if (std.mem.eql(u8, command, "uf2")) board.reboot_to_bootloader();
        if (!serving) return false;
        if (std.mem.eql(u8, command, "stats")) {
            // In the BLE images, after the interval that holds the request closes.
            if (comptime crypto.ble) {
                stats_request = device.get_configuration_generation();
            } else {
                print_stats();
            }
            return true;
        }
        if (comptime crypto.coex_qualification) {
            if (std.mem.eql(u8, command, "prime-reseed")) {
                if (reseed_draws_left != 0) {
                    cli.out.write("Error: reseed priming is running\r\n> ");
                } else {
                    reseed_draws_left = 2 * coex_pass.Reseed.interval + 1;
                }
                return true;
            }
        }
        return false;
    }

    pub fn now_us() u64 {
        return nrf.time.get_time_since_boot().to_us();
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
            cli.out.clear();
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
        report_delivery = .{ .session = session, .pending = cli.out.pending() };
    } else {
        cli.out.clear();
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
    openthread.cli.init(node.instance, cli.out.reply);
    if (comptime crypto.kat) {
        while (!device.terminal_open()) {
            console.poll(&device, &controller);
            board.feed_bootloader_fallback();
        }
        // The answer to `erase`, to the terminal that sent it, ahead of the KAT's lines. The
        // replay's first open clears what is held, so it is delivered here or not at all.
        if (erase_terminal) |terminal| if (terminal == device.get_terminal_generation()) {
            for (cli.out.held()) |part| {
                if (part.len != 0 and !console.deliver_all(&device, &controller, part)) break;
            }
        };
        cli.out.clear();
        const scope = node.enter();
        defer scope.leave();
        board.mark(running_stage);
        kat.run(capture_kat, boot);
        // The loop's first pass replays the report, to the terminal that saw the erase prompt too.
        kat_terminal.generation = null;
    }

    var previous_ble_service: ?u64 = null;
    if (comptime crypto.coex_qualification) board.mark(running_stage);
    serving = true;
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
                } else if (!crypto.coex_qualification or cli.out.pending() == 0) {
                    stats_request = null;
                    print_stats();
                }
            }
        }
        board.feed_bootloader_fallback();
        cli.step(&node);
        if (comptime crypto.coex_qualification) poll_reseed_prime();
    }
}

/// The KAT's report, kept for the replay on each terminal open. The replay, with its header, fits
/// the command line's buffer whole.
var kat_report: [cli.out.capacity - kat_header_max]u8 = undefined;
var kat_len: usize = 0;
const kat_suite = "cc310_kat";
const kat_header_max = command_line.report_header_max + kat_suite.len;
var kat_terminal: console.TerminalReplay = .{};
/// What a reopened terminal is shown while the node waits for `erase`, in place of the KAT report.
var erase_prompt: ?[]const u8 = null;
/// The terminal that sent `erase`, which the KAT image answers before its run.
var erase_terminal: ?u32 = null;

/// Keeps each line for the replay and sends it at once, so the last line on the host names the
/// case a reset or a hang interrupted. A host checks the replay, not these lines: one that
/// reopened the terminal during the run has only their tail.
fn capture_kat(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(kat_report[kat_len..], fmt, args) catch @panic("CC310 KAT report overflow");
    kat_len += text.len;
    _ = console.deliver_all(&device, &controller, text);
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
            return cli.out.print("Error: reseed priming draw failed ({d})\r\n> ", .{result});
        }
        reseed_draws_left -= 1;
        if (reseed_draws_left == 0) break;
    }
    if (reseed.ready()) {
        reseed_draws_left = 0;
        cli.out.write("Reseed primed\r\nDone\r\n> ");
    } else if (reseed_draws_left == 0) {
        cli.out.write("Error: priming draw budget exhausted\r\n> ");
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

/// This image's figures, then the shared command line's radio faults and longest passes.
fn print_stats() void {
    if (comptime crypto.ble) {
        cli.out.print("BLE connected: {}\r\nBLE connection epoch: {d}\r\nLongest BLE service gap: {d} us\r\nThread hold below 200 ms: {}\r\n", .{
            ble_host.connection != null, ble_host.connection_epoch,
            longest_ble_service_gap_us,  longest_ble_service_gap_us != 0 and longest_ble_service_gap_us < hold_pass_below_us,
        });
    }
    if (comptime crypto.coex_qualification) {
        stats_windows += 1;
        cli.out.print("Stats reply: {d}\r\nStats window: {d}\r\nReset reason: 0x{x} (boot: 0x{x}, unfinished: {}, unexpected: {})\r\n", .{
            stats_replies + 1, stats_windows, boot.reason, boot.boot_reason, boot.unfinished, boot.unexpected,
        });
        const trng_failure = if (comptime crypto.cc310_trng == .off)
            "off"
        else if (nrf.cc310.trng.health().failure) |failure|
            @tagName(failure)
        else
            "none";
        cli.out.print("Provider faults: p256={d} sha256={d}\r\nTRNG failure: {s}\r\n", .{
            provider.counts(.p256).faults, provider.counts(.sha256).faults, trng_failure,
        });
        cli.out.print("Build: optimize={t} trng={t} hardware_sha={} secret_max_us={?d} public_max_us={?d}\r\n", .{
            @import("builtin").mode, crypto.cc310_trng,    crypto.hardware_sha,
            crypto.secret_max_us,    crypto.public_max_us,
        });
        cli.out.print("P-256 passes: {d}, max gap: {d} us, hooks: {d}, secret: {d}, public: {d}\r\n", .{
            coex_window.p256_passes,  coex_window.p256_max_us,  coex_window.calls.hooks,
            coex_window.calls.secret, coex_window.calls.public,
        });
        cli.out.print("P-256 passes with entropy: {d}, max gap: {d} us, entropy calls: {d}\r\nEntropy calls outside P-256 passes: {d}\r\n", .{
            coex_window.reseed_passes,      coex_window.reseed_max_us,
            coex_window.p256_entropy_calls, coex_window.other_entropy_calls,
        });
        cli.out.print("DRBG ready: {}\r\nPrimed P-256 reseed passes: {d}\r\n", .{
            reseed.ready(), coex_window.primed_reseed_passes,
        });
        coex_window = .{};
    }
    cli.print_stats(&node.adapter);
    if (comptime crypto.coex_qualification) await_report_delivery();
    if (comptime crypto.ble) longest_ble_service_gap_us = 0;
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
        cli.out.write("Done\r\n> ");
    }
    return QspiFlash.init(&qspi, flash_base + QspiFlash.erase_size, sector_count * QspiFlash.erase_size);
}

fn wait_for_erase() void {
    var buffer: [256]u8 = undefined;
    const prompt = std.fmt.bufPrint(&buffer, "The QSPI flash has other data at 0x{x}. `erase` erases {d} KiB there for the settings.\r\n> ", .{ flash_base, flash_size / 1024 }) catch @panic("QSPI erase prompt overflow");
    erase_prompt = prompt;
    defer erase_prompt = null;
    while (true) {
        cli.out.write(prompt);
        const command = while (true) {
            board.feed_bootloader_fallback();
            if (comptime crypto.ble) poll_ble() catch @panic("BLE host failed");
            if (cli.read_command()) |command| break command;
        };
        if (std.mem.eql(u8, command, "erase")) {
            if (comptime crypto.kat) erase_terminal = device.get_terminal_generation();
            return;
        }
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
    if (cause == .radio) cli.log_faults(&node.adapter);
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
        if (count % 1_000_000 == 0) cli.out.print("\r\npanic: {s} at 0x{x}\r\n", .{ message, address });
        console.poll(&device, &controller);
        const connection: ?u64 = if (check_report_session()) |session| Board.line_number(session) else null;
        cli.out.sync(connection);
        if (connection != null) cli.out.send();
    }
}

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    cli.out.print("[" ++ @tagName(scope) ++ "] " ++ comptime level.asText() ++ ": " ++ format ++ "\r\n", args);
}
