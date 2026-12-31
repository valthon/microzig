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
//!
//! Built as `openthread_ecc_kat`, the image runs the ECC known answers, qualification and
//! slowdown measurement of `ecc_kat.zig` once after `init`, then repeats the report. Built as
//! `openthread_ecc_feasibility` or `openthread_ecc_feasibility_f2`, it runs one of the blinded
//! P-256 feasibility modes of `ecc_feasibility.zig` instead, the same way.
const std = @import("std");
const microzig = @import("microzig");
const openthread = @import("openthread");
const crypto = openthread.crypto_provider;
const console = @import("openthread_console");
const cli = console.CommandLine(openthread, Board);
const MainStack = @import("stack_usage.zig").Main;
const crypto_options = @import("thread_crypto_options");
const ecc_provider = @import("ecc_provider.zig");
const ecc_binding = @import("ecc_binding.zig");
const ecc_kat = @import("ecc_kat.zig");
const ecc_feasibility = @import("ecc_feasibility.zig");
const ecc_feasibility_rules = @import("ecc_feasibility_rules.zig");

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
/// holds a measured cost (`ecc_provider.zig`); `secret` requests run on `hal.ecc`'s secret path
/// by the image's policy, at the cost `ecc_provider.start` sets. A request the accelerator refuses
/// or faults on runs in Mbed TLS software.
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
        var cost: [10]u8 = undefined;
        const secret_cost: []const u8 = if (!crypto_options.secret)
            "null"
        else if (ecc_provider.secret_max_us == ecc_binding.test_cost)
            "unmeasured"
        else
            std.fmt.bufPrint(&cost, "{d}", .{ecc_provider.secret_max_us}) catch unreachable;
        cli.out.print("P-256 binding: public_max_us={?d} secret_max_us={s} secret_qualified={} revision={?d} chip_revision={d}\r\nDone\r\n> ", .{
            crypto_options.public_max_us, secret_cost, ecc_provider.secret_qualified, crypto_options.revision, ecc_provider.chip_revision(),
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
    // Before `node.init` initialises the OpenThread instance, so before its first request.
    ecc_provider.start();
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
    if (comptime crypto_options.kat) run_kat();

    while (true) cli.step(&node);
}

/// The KAT's report, kept for the repeats after its `DONE` line. A repeat, with its header, fits
/// the command line's buffer whole.
var kat_report: [if (crypto_options.kat) cli.out.capacity - kat_header_max else 0]u8 = undefined;
var kat_len: usize = 0;
const feasibility_mode: ecc_feasibility_rules.Mode = if (crypto_options.feasibility_qualify) .qualify else if (crypto_options.feasibility_f2) .f2 else .main;
const kat_suite = if (!crypto_options.feasibility) "ecc_kat" else switch (feasibility_mode) {
    .main => "ecc_feasibility",
    .f2 => "ecc_feasibility_f2",
    .qualify => "ecc_qualify",
};
const kat_header_max = console.report_header_max + kat_suite.len;

/// A live line goes out whole or not at all; the repeats carry the whole report.
fn capture_kat(comptime format: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(kat_report[kat_len..], format, args) catch @panic("ECC KAT report overflow");
    kat_len += text.len;
    _ = cli.out.write_whole(text);
    send_for(50_000);
}

/// Pass held text to the host until it is all gone or `limit_us` has passed. With no host
/// reading, the port's FIFO stays full and the text waits or is dropped.
fn send_for(limit_us: u64) void {
    const start = Board.now_us();
    while (cli.out.pending() != 0 and Board.now_us() - start < limit_us) cli.out.send();
}

/// Runs the KAT once, then repeats its report every few seconds for a host that opens the port
/// at any time. The KAT takes no input; the feasibility modes take an abort line and after each
/// repeat print a ready line.
fn run_kat() noreturn {
    {
        const scope = node.enter();
        defer scope.leave();
        if (comptime crypto_options.feasibility) ecc_feasibility.run(feasibility_mode, capture_kat, cli.read_command) else ecc_kat.run(capture_kat);
    }
    while (true) {
        write_report();
        if (comptime crypto_options.feasibility) feasibility_ready();
        send_for(5_000_000);
        const start = Board.now_us();
        while (Board.now_us() - start < 5_000_000) {
            // The feasibility image rests here, however its run ended; an abort line gets the
            // ready line at once.
            if (comptime crypto_options.feasibility) {
                const line = cli.read_command() orelse continue;
                if (std.mem.eql(u8, line, ecc_feasibility_rules.abort_command)) feasibility_ready();
            }
        }
    }
}

/// One copy of the report so far: its header line, which gives the report's length and CRC-32,
/// then the whole report, written in one piece once what the buffer held before has gone out, so
/// that a host can tell a whole copy from one it joined part way.
fn write_report() void {
    const report = kat_report[0..kat_len];
    var header_buffer: [kat_header_max]u8 = undefined;
    const header = console.report_header(&header_buffer, kat_suite, report);
    while (cli.out.pending() != 0) cli.out.send();
    if (!cli.out.write_whole(header) or !cli.out.write_whole(report)) @panic("ECC KAT repeat does not fit");
}

fn feasibility_ready() void {
    cli.out.print("SELFTEST ecc_feasibility READY suite={s} stopped={s}\r\n", .{ kat_suite, ecc_feasibility.stop_name() });
}

fn init_flash() !Flash {
    const flash = try hal.flash.Flash.init(.{});
    const partition = try hal.partition_table.find_data(flash, partition_subtype, "openthread") orelse
        return error.MissingSettingsPartition;
    const size = sector_count * Flash.erase_size;
    if (partition.flags != 0 or partition.size < size) return error.InvalidSettingsPartition;
    return .init(try flash.data_region(partition.offset, size));
}

/// Entropy calls, which the KAT reads around each timed call to see a reseed fall in it.
pub var entropy_calls: u32 = 0;

fn fill_random(buffer: []u8) error{EntropyUnavailable}!void {
    if (comptime crypto_options.kat) entropy_calls +%= 1;
    try radio.entropy_fill(buffer);
}

fn encrypt_block(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) !void {
    var iv: [16]u8 = @splat(0); // ECB does not use it.
    try hal.aes.crypt(key, .ecb, .encrypt, &iv, input, output);
}

/// `hal.sha` leaves the state alone when the engine does not finish a block, which it reports only
/// after it has started the block.
fn sha256_block(state: *[8]u32, block: *const [64]u8) ?crypto.Failure {
    var before = if (comptime crypto_options.kat) state.* else {};
    defer if (comptime crypto_options.kat) std.crypto.secureZero(u32, &before);
    hal.sha.sha256_block(state, block) catch |err| switch (err) {
        error.Timeout => return .hardware_fault,
    };
    if (comptime crypto_options.kat) {
        defer sha_blocks +%= 1;
        if (sha_fault_at == sha_blocks) {
            sha_fault_at = null;
            state.* = before;
            return .hardware_fault;
        }
    }
    return null;
}

/// Blocks the accelerator has run, which the KAT's SHA checks read (`sha_kat.zig`).
pub var sha_blocks: u32 = 0;
/// The KAT's injected fault: the block of this count reports a fault after the accelerator ran it,
/// with the state left as `hal.sha` leaves it on a fault. Cleared when it fires.
pub var sha_fault_at: ?u32 = null;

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
