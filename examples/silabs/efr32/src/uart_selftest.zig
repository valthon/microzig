const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const uart = hal.uart_buffered;
const selftest = @import("selftest.zig");

const Legacy = uart.BufferedUart(.usart0, mz.board.pins[6], mz.board.pins[7]);
const Enhanced0 = uart.BufferedUart(.eusart0, mz.board.pins[8], mz.board.pins[9]);
const Enhanced1 = uart.BufferedUart(.eusart1, mz.board.pins[2], mz.board.pins[3]);
const peripherals = mz.chip.peripherals;
var startup_complete = false;
var console_held = false;

pub const microzig_options: mz.Options = .{
    .hal = .{
        .reserve_board_console = false,
        .claims = &.{
            .{ .owner = "USART0 loopback and report", .resources = uart.resources(.usart0, mz.board.pins[6], mz.board.pins[7]) ++ &[_]hal.ownership.Resource{
                .{ .pin = mz.board.pins[12] }, .{ .pin = mz.board.pins[11] },
            } },
            .{ .owner = "EUSART0 loopback", .resources = uart.resources(.eusart0, mz.board.pins[8], mz.board.pins[9]) },
            .{ .owner = "EUSART1 loopback", .resources = uart.resources(.eusart1, mz.board.pins[2], mz.board.pins[3]) },
        },
    },
    .interrupts = .{
        .USART0_RX = .{ .c = TracedRx(Legacy, .USART0_RX).interrupt },
        .USART0_TX = .{ .c = Legacy.tx_interrupt },
        .EUSART0_RX = .{ .c = TracedRx(Enhanced0, .EUSART0_RX).interrupt },
        .EUSART0_TX = .{ .c = Enhanced0.tx_interrupt },
        .EUSART1_RX = .{ .c = TracedRx(Enhanced1, .EUSART1_RX).interrupt },
        .EUSART1_TX = .{ .c = Enhanced1.tx_interrupt },
    },
};

pub const panic = std.debug.FullPanic(panic_handler);
pub const std_options = mz.std_options(.{});

comptime {
    mz.export_startup();
}

fn panic_handler(message: []const u8, _: ?usize) noreturn {
    mz.cpu.interrupt.disable_interrupts();
    if (console_held) selftest.signal_panic();
    const early = !startup_complete;
    if (early) {
        hal.security.init();
        hal.write_alias_bits(&peripherals.CMU.CLKEN0, .set, &.{ "SYSCFG", "FSRCO", "GPIO" });
        hal.write_alias_bits(&peripherals.CMU.CLKEN1, .set, &.{"MSC"});
        hal.clocks.select_fsrco_for_panic();
        hal.clocks.start_cycle_counter();
    }
    selftest.report_panic("uart_selftest", message, early);
}

fn TracedRx(comptime Serial: type, comptime vector: mz.cpu.Interrupt) type {
    return struct {
        var calls: u32 = 0;

        fn interrupt() callconv(.c) void {
            const count = @atomicLoad(u32, &calls, .monotonic) + 1;
            @atomicStore(u32, &calls, count, .monotonic);
            // Let the foreground report a stuck RX interrupt.
            if (count >= irq_ceiling) mz.cpu.interrupt.disable(vector);
            Serial.rx_interrupt();
        }
    };
}

const irq_ceiling = 128;
const config: uart.Config = .{ .baud = 115_200, .tolerance_ppm = 20_000, .loopback = true };

const deadline = hal.clocks.cpu_deadline;

const Check = enum { open, vector_wrap, wire_flush, overflow, marker, reopen, one_byte, quiet_rx, teardown };

fn loopback(comptime Serial: type, comptime vector: mz.cpu.Interrupt, registers: anytype, checks: *std.EnumSet(Check)) void {
    var port: Serial = .{};
    var rx: [5]uart.Entry = undefined;
    var tx: [3]u8 = undefined;
    defer {
        // Keep the handle alive if a failed disable left the peripheral owned.
        if (close(&port, vector)) checks.insert(.teardown);
    }
    port.init(config, &rx, &tx) catch return;
    checks.insert(.open);

    var binding = Serial.Adapter.init(&port, 5000) catch return;
    defer binding.retire();
    const device = binding.stream_device();
    device.connect() catch return;
    defer device.disconnect();
    for (0..8) |index| {
        const payload = [_]u8{ @intCast(index), @intCast(index + 0x80) };
        const written = device.writev(&.{ payload[0..1], "", payload[1..] }) catch return;
        if (written != 2) return;
        var reply: [2]u8 = undefined;
        var count: usize = 0;
        for (0..2) |_| {
            if (count == 2) break;
            var chunks = [2][]u8{ reply[count..][0..1], if (count == 0) reply[1..] else reply[2..] };
            count += device.readv(&chunks) catch return;
        }
        if (count != 2 or !std.mem.eql(u8, &reply, &payload)) return;
    }
    checks.insert(.vector_wrap);
    // A debugger can stop the cycle counter when it detaches.
    const wire_start = hal.time.get_time_since_boot();
    if (!send(&port, 0x3c)) return;
    const wire_us = hal.time.get_time_since_boot() - wire_start;
    // Allow baud tolerance and clock quantization against the 10-bit frame.
    if (@backingInt(registers.STATUS.read().TXC) == 0 or
        wire_us < 9_000_000 / port.actual_baud) return;
    var one: [1]u8 = undefined;
    if ((port.readv(&.{&one}, deadline(5000)) catch return) != 1 or one[0] != 0x3c) return;
    checks.insert(.wire_flush);

    for (0..rx.len + 1) |_| if (!send(&port, 0x55)) return;
    const loss = port.readv(&.{&one}, deadline(5000));
    if (loss != error.Overrun) return;
    checks.insert(.overflow);
    if (!send(&port, 0xa5)) return;
    if ((port.readv(&.{&one}, deadline(5000)) catch return) != 1 or one[0] != 0xa5) return;
    checks.insert(.marker);

    binding.retire();
    port.deinit(deadline(5000)) catch return;
    port.init(config, &rx, &tx) catch return;
    checks.insert(.reopen);
    if (!send(&port, 0x42)) return;
    if ((port.readv(&.{&one}, deadline(5000)) catch return) != 1 or one[0] != 0x42) return;
    checks.insert(.one_byte);
    const trace = &TracedRx(Serial, vector).calls;
    const before = @atomicLoad(u32, trace, .monotonic);
    if (port.readv(&.{&one}, deadline(5000)) != error.Timeout) return;
    if (before >= irq_ceiling or @atomicLoad(u32, trace, .monotonic) != before or @backingInt(registers.IF.read().RXUF) != 0) return;
    checks.insert(.quiet_rx);
}

fn send(port: anytype, byte: u8) bool {
    const written = port.writev(&.{&.{byte}}, deadline(5000)) catch return false;
    if (written != 1) return false;
    port.flush(deadline(5000)) catch return false;
    return true;
}

fn close(port: anytype, comptime vector: mz.cpu.Interrupt) bool {
    port.deinit(deadline(5000)) catch {
        // A second bounded attempt handles a disable that completed late.
        port.deinit(deadline(5000)) catch {
            if (vector == .USART0_RX) selftest.signal_panic();
            selftest.report_panic("uart_selftest", @tagName(vector) ++ " teardown timeout", false);
        };
        return false;
    };
    return true;
}

fn report(results: *selftest.Results, comptime name: []const u8, checks: std.EnumSet(Check)) void {
    inline for (std.enums.values(Check)) |check| {
        results.check(name ++ " " ++ @tagName(check), checks.contains(check), "", .{});
    }
}

pub fn main() noreturn {
    startup_complete = true;
    var results: selftest.Results = .{};
    var checks: std.EnumSet(Check) = .{};
    selftest.reopen_console();
    selftest.print("UART self-test: USART0 loopback\r\n", .{});
    selftest.flush();
    console_held = true;
    loopback(Legacy, .USART0_RX, peripherals.USART0, &checks);
    console_held = false;
    selftest.reopen_console();
    report(&results, "USART0", checks);

    checks = .{};
    selftest.print("UART self-test: EUSART0 loopback\r\n", .{});
    loopback(Enhanced0, .EUSART0_RX, peripherals.EUSART0, &checks);
    report(&results, "EUSART0", checks);

    checks = .{};
    selftest.print("UART self-test: EUSART1 loopback\r\n", .{});
    loopback(Enhanced1, .EUSART1_RX, peripherals.EUSART1, &checks);
    report(&results, "EUSART1", checks);
    results.repeat("uart_selftest");
}
