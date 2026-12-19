//! Common SD identification, exclusively owned FAT create/sync/compare test and optional last-two-block restore test.
const std = @import("std");
const microzig = @import("microzig");
const ff = @import("fatfs");
pub const Disk = @import("fat_disk.zig").Disk;
const block_size = microzig.drivers.base.BlockDevice.block_size;
const log = std.log.scoped(.sd_card);

pub fn Suite(comptime App: type) type {
    return struct {
        const host = &App.host;
        const card = &App.card;
        const options = App.options;
        const Summary = App.Summary;
        pub var fat_buffer: [4096]u8 align(App.Host.dma_alignment) = undefined;
        pub fn run_tests(summary: *Summary) void {
            summary.identify = .failed;
            card.init() catch |err| {
                report("identify", err);
                return;
            };
            defer card.deinit() catch |err| report("deinit", err);
            App.identified(summary);
            summary.block_addressed = card.block_addressed;
            summary.bus_width = host.bus_width;
            summary.clock_hz = host.clock_hz;
            summary.blocks = card.block_count() catch |err| {
                report("capacity", err);
                return;
            };
            summary.identify = .passed;
            if (options.raw_test) {
                App.clear_fault();
                raw_test(summary) catch return;
            }
            App.clear_fault();
            summary.fat = .failed;
            test_file(summary) catch return;
            summary.fat = .passed;
        }

        fn report(phase: []const u8, err: anyerror) void {
            log.err("{s} failed with {t}", .{ phase, err });
            App.report_status();
        }

        fn check_fat(phase: []const u8, result: ff.FRESULT, disk: *const Disk) error{FatError}!void {
            if (result == ff.FR_OK) return;
            log.err("{s} failed with FatFs result {}", .{ phase, result });
            if (disk.last_error) |err| log.err("Disk error {t}", .{err});
            App.report_status();
            return error.FatError;
        }

        pub const filenames = [_][:0]const u8{
            "0:/SDTEST.BIN",  "0:/SDTEST1.BIN", "0:/SDTEST2.BIN", "0:/SDTEST3.BIN",
            "0:/SDTEST4.BIN", "0:/SDTEST5.BIN", "0:/SDTEST6.BIN", "0:/SDTEST7.BIN",
            "0:/SDTEST8.BIN", "0:/SDTEST9.BIN",
        };
        pub const iterations = 16;

        fn pattern(chunk: usize, offset: usize) u8 {
            return @truncate(chunk * 53 + offset * 17 + offset / block_size);
        }

        fn test_file(summary: *Summary) !void {
            var disk: Disk = .{ .device = card.block_device() };
            disk.attach() catch |err| {
                report("attach", err);
                return err;
            };
            defer disk.detach();

            var volume: ff.FATFS = undefined;
            // Even a failed immediate mount registers the volume object.
            defer check_fat("unmount", ff.f_mount(null, "0:", 0), &disk) catch {};
            try check_fat("mount", ff.f_mount(&volume, "0:", 1), &disk);
            var file: ff.FIL = undefined;
            const filename = for (filenames) |candidate| {
                const result = ff.f_open(&file, candidate, ff.FA_WRITE | ff.FA_READ | ff.FA_CREATE_NEW);
                if (result == ff.FR_EXIST) continue;
                try check_fat("create test file", result, &disk);
                break candidate;
            } else {
                report("create test file", error.NoFreeTestFilename);
                return error.NoFreeTestFilename;
            };
            var file_open = true;
            errdefer cleanup: {
                App.clear_fault();
                if (file_open) {
                    check_fat("cleanup close", ff.f_close(&file), &disk) catch {
                        // Discard the failed file object and any open-file locks
                        // before attempting removal through a fresh mount.
                        check_fat("cleanup remount", ff.f_mount(&volume, "0:", 1), &disk) catch break :cleanup;
                    };
                }
                check_fat("cleanup remove test file", ff.f_unlink(filename), &disk) catch {};
            }

            const write_start = host.now_us();
            for (0..iterations) |chunk| {
                for (&fat_buffer, 0..) |*byte, offset| byte.* = pattern(chunk, offset);
                var written: ff.UINT = undefined;
                try check_fat("write", ff.f_write(&file, &fat_buffer, fat_buffer.len, &written), &disk);
                if (written != fat_buffer.len) {
                    report("write", error.ShortWrite);
                    return error.ShortWrite;
                }
            }
            try check_fat("sync", ff.f_sync(&file), &disk);
            summary.write_us = @max(1, host.now_us() - write_start);
            try check_fat("rewind", ff.f_lseek(&file, 0), &disk);
            var read_time: u64 = 0;
            for (0..iterations) |chunk| {
                for (&fat_buffer, 0..) |*byte, offset| byte.* = ~pattern(chunk, offset);
                var got: ff.UINT = undefined;
                const chunk_start = host.now_us();
                try check_fat("read", ff.f_read(&file, &fat_buffer, fat_buffer.len, &got), &disk);
                read_time += host.now_us() - chunk_start;
                if (got != fat_buffer.len) {
                    report("read", error.ShortRead);
                    return error.ShortRead;
                }
                for (&fat_buffer, 0..) |byte, offset| {
                    if (byte == pattern(chunk, offset)) continue;
                    report("compare", error.DataMismatch);
                    return error.DataMismatch;
                }
            }
            summary.read_us = @max(1, read_time);
            try check_fat("close", ff.f_close(&file), &disk);
            file_open = false;
            try check_fat("remove test file", ff.f_unlink(filename), &disk);
        }

        var saved: [2 * block_size]u8 align(App.Host.dma_alignment) = undefined;
        var test_blocks: [2 * block_size]u8 align(App.Host.dma_alignment) = undefined;
        var received: [2 * block_size + 1]u8 align(App.Host.dma_alignment) = undefined;

        fn raw_test(summary: *Summary) !void {
            summary.raw_multi = .failed;
            const blocks = summary.blocks;
            if (blocks < 2) {
                report("raw range", error.InvalidBlock);
                return error.InvalidBlock;
            }
            const first = blocks - 2;
            log.warn("Destructive raw test on blocks {} and {}", .{ first, first + 1 });
            card.read_blocks(first, &saved) catch |err| {
                report("raw backup", err);
                return err;
            };
            // Read the backup twice: a read that reports success without filling its
            // buffer must not lead to writing the wrong data back.
            const again = received[0..saved.len];
            for (again, &saved) |*byte, expected| byte.* = ~expected;
            card.read_blocks(first, again) catch |err| {
                report("raw backup check", err);
                return err;
            };
            if (!std.mem.eql(u8, &saved, again)) {
                report("raw backup compare", error.DataMismatch);
                return error.DataMismatch;
            }
            for (&test_blocks, &saved) |*test_byte, old| test_byte.* = ~old;

            const cid = card.cid;
            var phase: []const u8 = undefined;
            const result: ?anyerror = if (raw_compare(first, &phase, summary)) |_| null else |err| failed: {
                report(phase, err);
                break :failed err;
            };
            App.clear_fault();
            summary.raw_restore = .failed;
            if (result != null and card.block_count() == error.NotInitialized) {
                // A terminal transfer failure disables the host. Reidentify before
                // attempting to put the original blocks back.
                card.init() catch |err| {
                    report("raw restore identify", err);
                    return err;
                };
                if (card.cid != cid) {
                    report("raw restore identity", error.CardChanged);
                    return error.CardChanged;
                }
            }
            card.write_blocks(first, &saved) catch |err| {
                report("raw restore write", err);
                return err;
            };
            card.sync() catch |err| {
                report("raw restore sync", err);
                return err;
            };
            const restored = received[0..saved.len];
            for (restored, &saved) |*byte, expected| byte.* = ~expected;
            card.read_blocks(first, restored) catch |err| {
                report("raw restore read", err);
                return err;
            };
            if (!std.mem.eql(u8, &saved, restored)) {
                report("raw restore compare", error.DataMismatch);
                return error.DataMismatch;
            }
            summary.raw_restore = .passed;
            if (result) |err| return err;
            log.info("Raw compare passed and original blocks restored", .{});
        }

        fn raw_compare(first: u64, phase: *[]const u8, summary: *Summary) !void {
            phase.* = "raw multi-block write";
            try card.write_blocks(first, &test_blocks);
            const multi = received[0..test_blocks.len];
            for (multi, &test_blocks) |*byte, expected| byte.* = ~expected;
            phase.* = "raw multi-block read through last block";
            try card.read_blocks(first, multi);
            phase.* = "raw multi-block compare";
            if (!std.mem.eql(u8, &test_blocks, multi)) return error.DataMismatch;

            summary.raw_multi = .passed;
            summary.raw_unaligned = .failed;
            const unaligned = received[1..][0..block_size];
            const last = first + 1;
            // Use a distinct value for the unaligned write so the following read
            // cannot pass by returning the previous multi-block write.
            @memcpy(unaligned, saved[block_size..]);
            phase.* = "raw unaligned write";
            try card.write_blocks(last, unaligned);
            for (unaligned, saved[block_size..]) |*byte, expected| byte.* = ~expected;
            // The driver reads into its bounce block, which still holds this data.
            for (&card.bounce, saved[block_size..]) |*byte, expected| byte.* = ~expected;
            phase.* = "raw unaligned read";
            try card.read_blocks(last, unaligned);
            phase.* = "raw unaligned compare";
            if (!std.mem.eql(u8, saved[block_size..], unaligned)) return error.DataMismatch;
            summary.raw_unaligned = .passed;
        }
    };
}
