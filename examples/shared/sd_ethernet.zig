const std = @import("std");
const microzig = @import("microzig");
const Poll = microzig.drivers.base.SD_Host.Poll;
const log = std.log.scoped(.sd_ethernet);

/// Read-only baseline comparison; the hook services Ethernet during SD waits.
pub fn ReadBack(comptime Platform: type) type {
    const Card = microzig.drivers.storage.SD_Card(Platform.Host);
    return struct {
        const len = 2 * microzig.drivers.base.BlockDevice.block_size;
        var host: Platform.Host = undefined;
        var card: Card = .{ .host = &host };
        var reference: [len]u8 align(Platform.Host.dma_alignment) = undefined;
        var received: [len]u8 align(Platform.Host.dma_alignment) = undefined;
        var has_reference = false;
        var next_attempt: u64 = 0;
        var next_report: u64 = 0;
        var compares: u32 = 0;
        var errors: u32 = 0;

        pub fn start(clock: Platform.Clock, poll: Poll) void {
            host = Platform.init_host(clock);
            card.poll = poll;
            next_report = clock.now_ms() + 5000;
        }

        pub fn step() void {
            const now = Platform.now_ms(&host);
            if (now >= next_report) {
                next_report = now + 5000;
                log.info("SD compares {}, errors {}", .{ compares, errors });
            }
            if (now < next_attempt) return;
            if (!has_reference) {
                Platform.clear_fault(&host);
                card.init() catch |err| return failed("identify", err);
                Platform.clear_fault(&host);
                card.read_blocks(0, &reference) catch |err| return failed("baseline read", err);
                has_reference = true;
            }
            Platform.clear_fault(&host);
            for (&received, &reference) |*byte, expected| byte.* = ~expected;
            card.read_blocks(0, &received) catch |err| return failed("read back", err);
            compares +%= 1;
            if (!std.mem.eql(u8, &reference, &received)) {
                errors +%= 1;
                log.err("SD compare mismatch at blocks 0–1", .{});
                Platform.report_status(&host);
                next_attempt = now + 1000;
            }
        }

        fn failed(phase: []const u8, err: anyerror) void {
            errors +%= 1;
            has_reference = false;
            next_attempt = Platform.now_ms(&host) + 1000;
            log.err("{s} failed with {t}", .{ phase, err });
            Platform.report_status(&host);
        }
    };
}
