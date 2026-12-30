//! Carries a self-test across the resets that belong to it, in RAM that outlives them. For a test whose image leaves out
//! the progress in build.zig.
const std = @import("std");
const options = @import("self_test_options");
const crash_report = @import("crash_report.zig");

/// `Step` is an enum of u32, and `TestRecord` the result so far.
pub fn PlannedResets(comptime Step: type, comptime TestRecord: type) type {
    return struct {
        pub const Progress = extern struct {
            magic: u32 = valid,
            step: Step,
            record: TestRecord,
            checksum: u32 = 0,

            const valid = 0x474f_5250; // "PROG"

            fn crc(progress: *const Progress) u32 {
                return std.hash.Crc32.hash(std.mem.asBytes(progress)[0..@offsetOf(Progress, "checksum")]);
            }
        };

        const kept: *volatile Progress = @ptrFromInt(options.progress_address);
        /// Behind the progress, for what a test writes while it waits for its reset.
        pub const rest_address = options.progress_address + @sizeOf(Progress);
        pub const rest_size = options.progress_size - @sizeOf(Progress);

        /// `step` is about to reset the chip.
        pub fn save(step: Step, record: TestRecord) void {
            var progress: Progress = .{ .step = step, .record = record };
            progress.checksum = progress.crc();
            kept.* = progress;
        }

        /// The progress of the last run. After power-up the RAM holds anything. Call it before `self_test.init`.
        pub fn take() ?Progress {
            const progress = kept.*;
            forget();
            if (progress.magic != Progress.valid or progress.checksum != progress.crc()) return null;
            // The next start stores the hang or the panic instead.
            if (crash_report.crashed()) return null;
            return progress;
        }

        pub fn forget() void {
            kept.magic = 0;
        }
    };
}
