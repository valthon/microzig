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
const console = @import("cdc_console");
const flash_claim = @import("flash_claim.zig");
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
var longest_process_us: u64 = 0;
var longest_command_us: u64 = 0;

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

    fn send(serial: anytype) void {
        const n = serial.write(buffer[head..@min(head + len, buffer.len)]);
        head = (head + n) % buffer.len;
        len -= n;
        _ = serial.flush();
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
    openthread.cli.init(node.instance, out.write);

    var line: [openthread.cli.max_line_len + 1]u8 = undefined;
    while (true) {
        const start = nrf.time.get_time_since_boot().to_us();
        board.feed_bootloader_fallback();
        node.process();
        const processed = nrf.time.get_time_since_boot().to_us();
        if (read_command()) |command| run_command(command, &line);
        longest_process_us = @max(longest_process_us, processed - start);
        longest_command_us = @max(longest_command_us, nrf.time.get_time_since_boot().to_us() - processed);
    }
}

/// The command is borrowed until the next call.
fn read_command() ?[]const u8 {
    console.poll(&device, &controller);
    lines.sync_configuration(device.get_configuration_generation());
    const serial = console.serial(&device, &controller) orelse {
        lines.clear();
        return null;
    };
    defer out.send(serial);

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
    @memcpy(line[0..command.len], command);
    line[command.len] = 0;
    openthread.cli.input_line(line[0..command.len :0]);
}

fn print_stats() void {
    out.print("radio faults: {d}\r\nlongest process: {d} us\r\nlongest command: {d} us\r\nDone\r\n> ", .{
        node.adapter.faults, longest_process_us, longest_command_us,
    });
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
    while (true) {
        out.print("The QSPI flash has other data at 0x{x}. `erase` erases {d} KiB there for the settings.\r\n> ", .{ flash_base, flash_size / 1024 });
        const command = while (true) {
            board.feed_bootloader_fallback();
            if (read_command()) |command| break command;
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

fn encrypt_block(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) void {
    output.* = nrf.ecb.encrypt_block(key, input) catch @panic("AES hardware failed");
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
        nrf.clocks.hfxo.start();
        device = .init();
    }
    var count: usize = 0;
    while (true) : (count += 1) {
        if (count % 1_000_000 == 0) out.print("\r\npanic: {s} at 0x{x}\r\n", .{ message, address });
        console.poll(&device, &controller);
        if (console.serial(&device, &controller)) |serial| out.send(serial);
    }
}

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    out.print("[" ++ @tagName(scope) ++ "] " ++ comptime level.asText() ++ ": " ++ format ++ "\r\n", args);
}
