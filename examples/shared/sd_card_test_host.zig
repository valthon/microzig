const std = @import("std");
const ff = @import("fatfs");
const BlockDevice = @import("microzig").drivers.base.BlockDevice;
const App = struct {
    pub const options = .{ .raw_test = false };
    pub const Host = struct {
        pub const dma_alignment = 4;
        bus_width: u8 = 1,
        clock_hz: u32 = 400000,
        pub fn now_us(_: *@This()) u64 {
            return 0;
        }
    };
    pub const Summary = struct {
        raw_multi: enum { failed, passed } = .passed,
        identify: enum { failed, passed } = .failed,
        fat: enum { failed, passed } = .failed,
        block_addressed: bool = false,
        bus_width: u8 = 0,
        clock_hz: u32 = 0,
        blocks: u64 = 0,
        write_us: u64 = 0,
        read_us: u64 = 0,
    };
    const Card = struct {
        block_addressed: bool = true,
        pub fn init(_: *@This()) !void {}
        pub fn deinit(_: *@This()) !void {}
        pub fn block_count(_: *@This()) !u64 {
            return 4096;
        }
        pub fn block_device(_: *@This()) BlockDevice {
            return undefined;
        }
    };
    pub var host: Host = .{};
    pub var card: Card = .{};
    pub fn identified(_: *Summary) void {}
    pub fn clear_fault() void {}
    pub fn report_status() void {}
};
pub const std_options: std.Options = .{ .logFn = discard_log };
fn discard_log(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

pub fn main() !void {
    // Each injected failure is transient; cleanup must release the file and
    // volume so another invocation in the same process can run successfully.
    for (std.enums.values(ff.Fault)) |fault| {
        ff.reset(fault);
        var summary: App.Summary = .{};
        @import("sd_test").Suite(App).run_tests(&summary);
        try std.testing.expectEqual(fault == .none, summary.fat == .passed);
        try std.testing.expect(!ff.exists);
        for (ff.originals, 0..) |bytes, i| {
            for (bytes) |byte| try std.testing.expectEqual(@as(u8, @intCast(i + 17)), byte);
        }
        try std.testing.expect(!ff.open);
        try std.testing.expect(!ff.mounted);
        try std.testing.expect(ff.other_file_unchanged);
        summary = .{};
        @import("sd_test").Suite(App).run_tests(&summary);
        try std.testing.expect(summary.fat == .passed);
    }
    for (0..11) |occupied| {
        ff.reset(.none);
        ff.occupied = occupied;
        var summary: App.Summary = .{};
        @import("sd_test").Suite(App).run_tests(&summary);
        try std.testing.expectEqual(occupied < 10, summary.fat == .passed);
        try std.testing.expect(!ff.exists);
        for (ff.originals, 0..) |bytes, i| {
            for (bytes) |byte| try std.testing.expectEqual(@as(u8, @intCast(i + 17)), byte);
        }
    }
}
