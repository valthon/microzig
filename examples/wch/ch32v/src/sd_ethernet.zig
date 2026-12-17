const std = @import("std");
const microzig = @import("microzig");
const echo = @import("net/ethernet_echo.zig");
const hal = microzig.hal;
const Card = microzig.drivers.storage.SD_Card(hal.sdio.Host);
const Poll = microzig.drivers.base.SD_Host.Poll;
const status_log = @import("sd_status_log.zig");
const log = std.log.scoped(.sd_ethernet);

pub const panic = echo.panic;
pub const std_options = echo.std_options;
pub const init = echo.init;
comptime {
    _ = microzig.export_startup();
}

pub fn main() noreturn {
    echo.main_with(ReadBack);
}

const ReadBack = struct {
    const len = 2 * microzig.drivers.base.BlockDevice.block_size;
    var host: hal.sdio.Host = undefined;
    var card: Card = .{ .host = &host };
    var reference: [len]u8 align(4) = undefined;
    var received: [len]u8 align(4) = undefined;
    var has_reference = false;
    var next_attempt: u64 = 0;
    var next_report: u64 = 0;
    var compares: u32 = 0;
    var errors: u32 = 0;

    pub fn start(clock: hal.time.PolledClock, poll: Poll) void {
        // Ethernet has already enabled ETHMACEN. The slot needs the two
        // alternate-route wires described in the board design.
        host = .{ .clock = clock, .data_pins = .pb14_pb15 };
        card.poll = poll;
        next_report = clock.now_ms() + 5000;
    }

    pub fn step() void {
        const now = host.clock.now_ms();
        if (now >= next_report) {
            next_report = now + 5000;
            log.info("SD compares {}, errors {}", .{ compares, errors });
        }
        if (now < next_attempt) return;
        if (!has_reference) {
            host.clear_fault();
            card.init() catch |err| return failed("identify", err);
            host.clear_fault();
            card.read_blocks(0, &reference) catch |err| return failed("baseline read", err);
            has_reference = true;
        }
        host.clear_fault();
        for (&received, &reference) |*byte, expected| byte.* = ~expected;
        card.read_blocks(0, &received) catch |err| return failed("read back", err);
        compares +%= 1;
        if (!std.mem.eql(u8, &reference, &received)) {
            errors +%= 1;
            log.err("SD compare mismatch at blocks 0–1", .{});
            status_log.report(.sd_ethernet, host.flags);
            next_attempt = now + 1000;
        }
    }

    fn failed(phase: []const u8, err: anyerror) void {
        errors +%= 1;
        has_reference = false;
        next_attempt = host.clock.now_ms() + 1000;
        log.err("{s} failed with {t}", .{ phase, err });
        status_log.report(.sd_ethernet, host.flags);
    }
};
