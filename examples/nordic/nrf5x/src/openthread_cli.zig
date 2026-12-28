//! A Thread node with OpenThread's command line over USB CDC, on the XIAO nRF52840 Sense.
//!
//! To form a network: `dataset init new`, `dataset commit active`, `ifconfig up`, `thread start`.
//! `dataset active -x` prints the dataset another node joins with. `help` lists the commands.
//! Besides OpenThread's own, `uf2` enters the bootloader, and `stats` prints the radio's faults and
//! the main loop's longest passes.
//!
//! The settings are in the last 64 KiB of the QSPI flash. If another application has data there, the
//! node starts only after the command `erase`.
const std = @import("std");
const microzig = @import("microzig");
const openthread = @import("openthread");
const console = @import("cdc_console");
const flash_claim = @import("flash_claim.zig");
const cli = @import("openthread_console").CommandLine(openthread, Board);
const nrf = microzig.hal;
const board = microzig.board;
const usb = microzig.core.usb;
const USBD = nrf.usbd.USBD;
const QspiFlash = nrf.drivers.QspiFlash;

pub const panic = std.debug.FullPanic(on_panic);
pub const microzig_options: microzig.Options = .{
    .hal = .{ .ieee802154 = true, .ieee802154_enhanced = true },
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

var radio: nrf.ieee802154.Radio = undefined;
var node: openthread.Node(.{ .Settings = Store }) = undefined;
var clock: nrf.drivers.ClockDevice = .{};
var qspi: nrf.qspi.QSPI = .{};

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

/// USB CDC, as the shared command line uses it.
const Board = struct {
    /// The configuration and the CDC terminal session in it, so that a partial command never
    /// crosses into another terminal.
    pub fn connection() ?u64 {
        console.poll(&device, &controller);
        return console.Identity.key(console.identity(&device, &controller));
    }

    /// In the Initial session, before the host has raised DTR. USBD does not retire by detach, so
    /// the first rise starts a new session and drops what CDC holds (`CDC.set_control_line_state`).
    pub fn awaiting_terminal() bool {
        const serial = console.serial(&device, &controller) orelse return false;
        return serial.session().phase == .initial;
    }

    pub fn read(buffer: []u8) usize {
        const serial = console.serial(&device, &controller) orelse return 0;
        return serial.read(buffer);
    }

    pub fn write(bytes: []const u8) usize {
        const serial = console.serial(&device, &controller) orelse return 0;
        return serial.write(bytes);
    }

    pub fn flush() void {
        const serial = console.serial(&device, &controller) orelse return;
        _ = serial.flush();
    }

    pub fn run_command(command: []const u8) bool {
        if (!std.mem.eql(u8, command, "uf2")) return false;
        board.reboot_to_bootloader();
    }

    pub fn now_us() u64 {
        return nrf.time.get_time_since_boot().to_us();
    }
};

pub fn init() void {
    _ = board.arm_bootloader_fallback(20_000);
    nrf.init();
}

pub fn main() !void {
    board.init();
    nrf.clocks.hfxo.start();
    device = .init();
    device_started = true;

    try radio.init(.{});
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

    while (true) {
        board.feed_bootloader_fallback();
        cli.step(&node);
    }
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
    while (true) {
        cli.out.print("The QSPI flash has other data at 0x{x}. `erase` erases {d} KiB there for the settings.\r\n> ", .{ flash_base, flash_size / 1024 });
        const command = while (true) {
            board.feed_bootloader_fallback();
            if (cli.read_command()) |command| break command;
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

fn fill_random(buffer: []u8) error{EntropyUnavailable}!void {
    const limit_us = 10_000 + 2_000 * @as(u64, buffer.len);
    const deadline = nrf.time.get_time_since_boot().add_duration(.from_us(limit_us));
    nrf.rng.fill(buffer, .enabled, deadline) catch return error.EntropyUnavailable;
}

fn encrypt_block(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) !void {
    output.* = try nrf.ecb.encrypt_block(key, input);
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
        nrf.clocks.hfxo.start();
        device = .init();
    }
    var count: usize = 0;
    while (true) : (count += 1) {
        if (count % 1_000_000 == 0) cli.out.print("\r\npanic: {s} at 0x{x}\r\n", .{ message, address });
        const connection = Board.connection();
        cli.out.sync(connection);
        if (connection != null) cli.out.send();
    }
}

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    cli.out.print("[" ++ @tagName(scope) ++ "] " ++ comptime level.asText() ++ ": " ++ format ++ "\r\n", args);
}
