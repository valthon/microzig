//! XIAO MG24 bridge echo. The host sends control frames separately from data.
//! Destructive: the flash cases erase a page that openthread_cli uses for its settings.
const std = @import("std");
const mz = @import("microzig");
const hal = mz.hal;
const storage = @import("storage_selftest.zig");
const tx = mz.board.pins[12];
const rx = mz.board.pins[11];
const Serial = hal.uart_dma.DmaUart(.eusart0, tx, rx, .{});
const Flash = hal.flash.KvFlash;
const protocol = @import("uart_dma_protocol.zig");
const rates = protocol.rates;

pub const panic = mz.panic;
pub const microzig_options: mz.Options = .{ .hal = .{
    .reserve_board_console = false,
    .claims = &.{ .{ .owner = "bridge", .resources = hal.uart_dma.resources(.eusart0, tx, rx, .{}) }, hal.flash.resources() },
} };
comptime {
    mz.export_startup();
}

var port: Serial = .{};
const Counters = struct {
    octets: u32 = 0,
    losses: u32 = 0,
    pauses: u32 = 0,
    pages: u32 = 0,
    failures: u32 = 0,
};

fn reopen(rate: u32) void {
    port.deinit();
    port.init(rate) catch hal.power.request_reset();
}

fn drain() void {
    if (!port.flush(hal.clocks.cpu_deadline(500000))) hal.power.request_reset();
}

// Erase once per command, then interleave short writes with ring samples.
const PageTest = struct {
    device: Flash,
    offset: ?u32 = null,
    fn step(self: *PageTest) !void {
        const at = self.offset orelse return;
        if (at == Flash.erase_size) {
            try self.device.erase(0);
            self.offset = 0;
            return;
        }
        var pattern: [16]u32 = undefined;
        for (&pattern, 0..) |*word, i| word.* = 0x5a5a0000 | (at + @as(u32, @intCast(i)) * 4);
        const bytes = std.mem.asBytes(&pattern);
        var result: [64]u8 = undefined;
        try self.device.write(at, bytes);
        try self.device.read(at, &result);
        if (!std.mem.eql(u8, bytes, &result)) return error.VerifyFailed;
        self.offset = if (at + 64 == Flash.erase_size) null else at + 64;
    }
};

pub fn main() void {
    const clock = hal.drivers.clock_device();
    var page = PageTest{ .device = Flash.init(storage.scratch, hal.flash.physical_page_size, storage.budgets) catch @panic("scratch page") };
    var counters = Counters{};
    var input: [1536]u8 = undefined;
    var parser = protocol.Parser{};
    var pause = false;
    var next_pause: u64 = 0;
    var rate: u32 = rates[0];
    reopen(rate);
    while (true) {
        const now = clock.get_time_since_boot().to_us();
        if (parser.expire(now, rate)) {
            if (rate != rates[0]) reopen(rates[0]);
            rate = rates[0];
            pause = false;
        }
        port.poll();
        if (port.sent()) {
            const n = port.receive(&input) catch {
                counters.losses +%= 1;
                parser.discard();
                continue;
            };
            if (n != 0) {
                counters.octets +%= @intCast(n);
                port.send(input[0..n]);
                for (input[0..n]) |b| {
                    const cmd = parser.push(b, now) orelse continue;
                    const arg = cmd.arg;
                    switch (cmd.op) {
                        'B' => {
                            if (arg >= rates.len) continue;
                            // Echo and acknowledge at the old rate through the last stop bit.
                            drain();
                            var response: [16]u8 = undefined;
                            const line = std.fmt.bufPrint(&response, "BAUD {d}\n", .{rates[arg]}) catch @panic("baud response length");
                            if (port.write(line) != line.len) @panic("baud response");
                            drain();
                            if (rate != rates[arg]) reopen(rates[arg]);
                            rate = rates[arg];
                        },
                        'P' => {
                            if (arg > 1) continue;
                            pause = arg == 1;
                        },
                        'F' => {
                            if (arg != 0 or page.offset != null) continue;
                            page.offset = Flash.erase_size;
                        },
                        'K' => if (arg != 0) continue,
                        'C' => {
                            if (arg != 0) continue;
                            drain();
                            var response: [96]u8 = undefined;
                            const line = std.fmt.bufPrint(&response, "{d} {d} {d} {d} {d}\n", .{ counters.octets, counters.losses, counters.pauses, counters.pages, counters.failures }) catch @panic("counter length");
                            if (port.write(line) != line.len) @panic("counter response");
                        },
                        else => continue,
                    }
                    parser.last_valid = clock.get_time_since_boot().to_us();
                }
            }
        }
        if (page.offset != null) {
            page.step() catch {
                counters.failures +%= 1;
                page.offset = null;
                continue;
            };
            if (page.offset == null) counters.pages +%= 1;
        } else if (pause and now >= next_pause) {
            next_pause = now + 10000;
            const cs = mz.interrupt.enter_critical_section();
            defer cs.leave();
            hal.time.sleep_us(1000);
            counters.pauses +%= 1;
        }
    }
}
