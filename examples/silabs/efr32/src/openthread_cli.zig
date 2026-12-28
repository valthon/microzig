//! Thread node on the XIAO MG24. The last four flash pages hold its settings.
const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const ot = @import("openthread");
const board = @import("openthread_board.zig");
const cli = @import("openthread_console").CommandLine(ot, Console);
const Flash = hal.flash.KvFlash;
const pages = 4;
const Store = mz.drivers.kv_store.Store(*Flash, ot.settings.Key, ot.settings.store_options(*Flash, pages, .{}));

pub const microzig_options = board.options(true);
pub const panic = std.debug.FullPanic(on_panic);
pub const std_options = mz.std_options(.{ .logFn = log });

comptime {
    mz.export_startup();
}

var uart: board.Serial = .{};
var radio: board.Radio = undefined;
var flash: Flash = undefined;
var node: ot.Node(.{ .Settings = Store }) = undefined;

// Keep the Cortex-M startup FPU literal within reach of its load.
pub noinline fn main() !void {
    try uart.init(115200);
    try hal.se.init();
    try radio.init();
    flash = try Flash.init(0, pages * hal.flash.physical_page_size, @import("storage_selftest.zig").budgets);
    try node.init(.{
        .radio = radio.ieee802154_radio(),
        .clock = hal.drivers.clock_device(),
        .flash = &flash,
        .entropy = board.entropy,
        .eui64 = hal.ieee802154.eui64(),
        .aes = hal.radioaes.encrypt_block,
        .fatal = fatal,
    });
    ot.cli.init(node.instance, cli.out.reply);
    while (true) cli.step(&node);
}

const Console = struct {
    var discarding = false;

    pub fn connection() ?u32 {
        uart.poll();
        return 0;
    }

    pub fn read(buffer: []u8) usize {
        const n = uart.receive(buffer) catch {
            cli.discard_input();
            discarding = true;
            cli.out.write("\r\nUART input lost, press Enter\r\n");
            return 0;
        };
        if (!discarding or n == 0) return n;
        if (buffer[0] == '\r' or buffer[0] == '\n') {
            discarding = false;
            cli.out.write("> ");
        }
        return 0;
    }

    pub fn write(bytes: []const u8) usize {
        return uart.write(bytes);
    }

    pub fn flush() void {}
    pub fn run_command(_: []const u8) bool {
        return false;
    }
    pub fn now_us() u64 {
        return hal.time.get_time_since_boot();
    }
};

fn fatal(cause: ot.FatalCause) noreturn {
    if (cause == .reset_request) hal.power.request_reset();
    std.debug.panic("Thread node stopped: {t}", .{cause});
}

fn on_panic(message: []const u8, _: ?usize) noreturn {
    mz.cpu.interrupt.disable_interrupts();
    defer hal.power.request_reset();
    const limit = hal.clocks.cpu_deadline(500_000);
    if (!uart.flush(limit)) return;
    for ([_][]const u8{ "\r\npanic: ", message, "\r\n" }) |part| {
        var remaining = part;
        while (remaining.len != 0) {
            const n = uart.write(remaining);
            if (n == 0 or !uart.flush(limit)) return;
            remaining = remaining[n..];
        }
    }
}

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    cli.out.print("[" ++ @tagName(scope) ++ "] " ++ comptime level.asText() ++ ": " ++ format ++ "\r\n", args);
}
