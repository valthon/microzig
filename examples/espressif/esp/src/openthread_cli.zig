//! A Thread node with OpenThread's command line over USB Serial/JTAG, on the ESP32-C6 and ESP32-H2.
//!
//! To form a network: `dataset init new`, `dataset commit active`, `ifconfig up`, `thread start`.
//! `dataset active -x` prints the dataset another node joins with. `help` lists the commands.
//! Besides OpenThread's own, `stats` prints the radio's faults and the main loop's longest passes,
//! `memory` prints how much of the main stack no call has reached and how much heap is free, and
//! `crypto` prints the outcomes of the ECC accelerator's whole P-256 multiplication by mode, the
//! provider's fault and retry counts and the image's binding.
//!
//! The settings are in the data partition `openthread`, which the README describes.
const std = @import("std");
const microzig = @import("microzig");
const openthread = @import("openthread");
const crypto = openthread.crypto_provider;
const cli = @import("openthread_console").CommandLine(openthread, Board);
const MainStack = @import("stack_usage.zig").Main;
const crypto_options = @import("thread_crypto_options");
const ecc_provider = @import("ecc_provider.zig");

const hal = microzig.hal;
const portable = hal.radio.ieee802154_portable;
const usj = hal.usb_serial_jtag;
const Flash = hal.drivers.Flash;
const is_h2 = hal.compatibility.chip == .esp32_h2;

pub const panic = std.debug.FullPanic(repeat_panic);
pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = log });
pub const esp_ieee802154_portable: hal.radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
pub const ieee802154_enhanced = true;
pub const rng_sar_entropy = true;
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .interrupts = .{
        .interrupt29 = portable.interrupt_handler,
        .interrupt30 = if (is_h2) null else hal.radio.interrupt_handler,
        .interrupt31 = if (is_h2) null else hal.rtos.interrupt_handler,
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{ .enable = !is_h2 },
        .radio = .{ .radios = .{ .wifi = false, .ieee802154 = true } },
    },
};
/// SHA-256 on the SHA accelerator, block by block, with the chaining state in RAM between blocks.
/// A call in which the accelerator does not finish a block is repeated in software from the state
/// before that call. P-256 `public` requests go to the ECC accelerator once the image's binding
/// holds a measured cost (`ecc_provider.zig`); `secret` requests run in Mbed TLS software, and so
/// does a `public` one the accelerator refuses or faults on.
pub const openthread_crypto: crypto.Provider = .{
    .Sha256 = crypto.BlockSha256(sha256_block),
    .p256 = .{ .multiply = ecc_provider.multiply },
    .fault_policy = .{ .sha256 = .retry_software, .p256 = .retry_software },
    .diagnostics = &crypto_diagnostics,
    .fatal = crypto_fatal,
};

comptime {
    _ = microzig.export_startup();
}

/// Above the heaviest call path from `main`, a panic included.
const main_stack_len = 32 * 1024;
const sector_count = 5;
const partition_subtype: hal.partition_table.DataSubtype = @fromBackingInt(0x40);
const Store = microzig.drivers.kv_store.Store(
    Flash,
    openthread.settings.Key,
    openthread.settings.store_options(Flash, sector_count, .{}),
);

var heap: microzig.Allocator = undefined;
var main_stack: MainStack = undefined;
var radio: portable.Radio = .{};
var crypto_diagnostics: crypto.Diagnostics = .{};
var node: openthread.Node(.{ .Settings = Store }) = undefined;

/// USB Serial/JTAG, as the shared command line uses it. The port does not say when a host opens it.
const Board = struct {
    /// A transfer that ends in a full packet needs an empty one after it.
    var unterminated = false;

    pub fn connection() ?u32 {
        return 0;
    }

    pub const read = usj.read;

    pub fn write(bytes: []const u8) usize {
        if (bytes.len == 0 or usj.tx_fifo_full()) return 0;
        const packet = bytes[0..@min(bytes.len, 64)];
        for (packet) |byte| usj.tx_fifo_write(byte);
        unterminated = true;
        return packet.len;
    }

    pub fn flush() void {
        if (!unterminated or usj.tx_fifo_full()) return;
        usj.tx_fifo_flush();
        unterminated = false;
    }

    pub fn run_command(command: []const u8) bool {
        if (std.mem.eql(u8, command, "crypto")) {
            print_crypto();
            return true;
        }
        if (!std.mem.eql(u8, command, "memory")) return false;
        cli.out.print("main stack: {d} of {d} bytes never used\r\nheap: {d} bytes free\r\nDone\r\n> ", .{
            main_stack.untouched(),
            main_stack.len(),
            heap.free_heap(),
        });
        return true;
    }

    fn print_crypto() void {
        var buffer: [ecc_provider.whole.Tally.report_max]u8 = undefined;
        cli.out.write(ecc_provider.tally.report(&buffer));
        const p256 = crypto.counts(.p256);
        const sha256 = crypto.counts(.sha256);
        cli.out.print("P-256 provider: faults={d} retries={d}\r\nSHA-256 provider: faults={d} retries={d}\r\n", .{
            p256.faults, p256.retries, sha256.faults, sha256.retries,
        });
        cli.out.print("P-256 binding: public_max_us={?d} secret_max_us={?d} revision={?d} chip_revision={d}\r\nDone\r\n> ", .{
            crypto_options.public_max_us, crypto_options.secret_max_us, crypto_options.revision, ecc_provider.chip_revision(),
        });
    }

    pub fn now_us() u64 {
        return hal.time.get_time_since_boot().to_us();
    }
};

pub fn main() !void {
    main_stack = .paint(@intFromPtr(microzig.utilities.end_of_stack) - main_stack_len);
    std.log.info("OpenThread command line on {t}", .{hal.compatibility.chip});
    if (microzig.config.has_board and @hasDecl(microzig.board, "antenna")) {
        const antenna = @import("antenna_options").antenna;
        microzig.board.antenna.apply(@field(microzig.board.antenna.Selection, @tagName(antenna)));
    }

    heap = try .init_with_heap(main_stack_len);
    try radio.init(heap.allocator());
    try node.init(.{
        .radio = radio.ieee802154_radio(),
        .clock = hal.drivers.clock_device(),
        .flash = try init_flash(),
        .entropy = fill_random,
        .sar_entropy = hal.rng.sar_entropy,
        .eui64 = hal.efuse.read_eui64(),
        .aes = encrypt_block,
        .fatal = fatal,
    });
    openthread.cli.init(node.instance, cli.out.reply);

    while (true) cli.step(&node);
}

fn init_flash() !Flash {
    const flash = try hal.flash.Flash.init(.{});
    const partition = try hal.partition_table.find_data(flash, partition_subtype, "openthread") orelse
        return error.MissingSettingsPartition;
    const size = sector_count * Flash.erase_size;
    if (partition.flags != 0 or partition.size < size) return error.InvalidSettingsPartition;
    return .init(try flash.data_region(partition.offset, size));
}

fn fill_random(buffer: []u8) error{EntropyUnavailable}!void {
    try radio.entropy_fill(buffer);
}

fn encrypt_block(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) !void {
    var iv: [16]u8 = @splat(0); // ECB does not use it.
    try hal.aes.crypt(key, .ecb, .encrypt, &iv, input, output);
}

/// `hal.sha` leaves the state alone when the engine does not finish a block, which it reports only
/// after it has started the block.
fn sha256_block(state: *[8]u32, block: *const [64]u8) ?crypto.Failure {
    hal.sha.sha256_block(state, block) catch |err| switch (err) {
        error.Timeout => return .hardware_fault,
    };
    return null;
}

/// `hal.sha` has no cleanup that can fail, so nothing calls this.
fn crypto_fatal() noreturn {
    @panic("OpenThread crypto cleanup failed");
}

/// OpenThread logs beside a live radio, so its text must not wait for the host as the USB logger does.
fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (scope != .openthread) return usj.logger.log(level, scope, format, args);
    cli.out.print("[openthread] " ++ comptime level.asText() ++ ": " ++ format ++ "\r\n", args);
}

/// USB Serial/JTAG does not say when a host opens it, and a node that stops while it starts does so
/// before one can. So the message is repeated, with the last trap. Between two of them, what the
/// command line still holds goes out, the reason of a radio fault included.
fn repeat_panic(message: []const u8, _: ?usize) noreturn {
    const csr = microzig.cpu.csr;
    const mcause = csr.mcause.read_raw();
    const mepc = csr.mepc.read_raw();
    const mtval = csr.mtval.read_raw();
    microzig.cpu.prepare_panic();
    while (true) {
        std.log.err("panic: {s} (last trap: mcause {x}, mepc {x}, mtval {x})", .{ message, mcause, mepc, mtval });
        const start = hal.time.get_time_since_boot_for_panic().to_us();
        while (hal.time.get_time_since_boot_for_panic().to_us() -% start < 2_000_000) cli.out.send();
    }
}

fn fatal(cause: openthread.FatalCause) noreturn {
    if (cause == .reset_request) hal.system.restart(); // `reset` and `factoryreset`
    if (cause == .radio) cli.log_faults(&node.adapter);
    std.debug.panic("Thread node stopped: {t}", .{cause});
}
