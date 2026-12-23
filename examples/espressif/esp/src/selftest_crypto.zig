//! Report the crypto known-answer checks over USB Serial/JTAG.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;

pub const std_options = microzig.std_options(.{ .log_level = .info, .logFn = hal.usb_serial_jtag.logger.log });

/// A result can match only if every destination element was overwritten.
pub fn inverted(expected: anytype) @TypeOf(expected) {
    var output = expected;
    for (&output) |*value| value.* = ~value.*;
    return output;
}

pub fn Report(comptime name: []const u8) type {
    return struct {
        output: *std.Io.Writer,
        pass: usize = 0,
        fail: usize = 0,

        pub fn record(self: *@This(), comptime format: []const u8, args: anytype, ok: bool) std.Io.Writer.Error!void {
            if (ok) self.pass += 1 else self.fail += 1;
            try self.output.print("SELFTEST " ++ name ++ " " ++ format ++ ": {s}\r\n", args ++ .{if (ok) @as([]const u8, "PASS") else "FAIL"});
        }

        pub fn record_polls(self: *@This(), comptime format: []const u8, args: anytype, max: usize, limit: usize) std.Io.Writer.Error!void {
            try self.record(format ++ " max_polls={d} limit={d}", args ++ .{ max, limit }, max != 0 and max <= limit / 10);
        }

        pub fn run(comptime collect: fn (*@This()) std.Io.Writer.Error!void) noreturn {
            var buffer: [if (hal.compatibility.chip == .esp32_s31) 4096 else 2048]u8 = undefined;
            var output = std.Io.Writer.fixed(&buffer);
            var report: @This() = .{ .output = &output };
            const lines = if (report.collect_lines(collect)) |_|
                output.buffered()
            else |_|
                "SELFTEST " ++ name ++ " report: FAIL\r\nSELFTEST " ++ name ++ " DONE pass=0 fail=1\r\n";
            repeat(lines);
        }

        fn collect_lines(self: *@This(), comptime collect: fn (*@This()) std.Io.Writer.Error!void) std.Io.Writer.Error!void {
            try collect(self);
            try self.output.print("SELFTEST " ++ name ++ " DONE pass={d} fail={d}\r\n", .{ self.pass, self.fail });
        }
    };
}

fn repeat(lines: []const u8) noreturn {
    while (true) {
        var report = std.mem.tokenizeSequence(u8, lines, "\r\n");
        while (report.next()) |line| std.log.info("{s}", .{line});
        hal.time.sleep_ms(1000);
    }
}

pub const BlockMeasurement = struct {
    pub var force_timeout = false;
    pub var blocks: usize = 0;
    pub var cycles: u32 = 0;
    pub var max_polls: usize = 0;
    pub var limit: usize = 0;
    var start: u32 = 0;

    pub fn begin_call() void {
        start = microzig.cpu.csr.cycle.read_raw();
        blocks = 0;
    }

    pub fn end_call() void {
        cycles = microzig.cpu.csr.cycle.read_raw() -% start;
    }

    pub fn block_done(polls: usize, poll_limit: usize) void {
        blocks += 1;
        if (!force_timeout) max_polls = @max(max_polls, polls);
        limit = poll_limit;
    }

    pub fn record(report: anytype, label: []const u8, expected_blocks: usize, ok: bool) !void {
        try report.record("{s} blocks={d} masked_cycles={d}", .{ label, blocks, cycles }, ok and blocks == expected_blocks and cycles != 0);
    }
};

pub fn at_s31_clock_extremes(report: anytype, comptime check: anytype) std.Io.Writer.Error!void {
    const result = s31_clock_checks(report, check);
    const restored = hal.clock_config.apply() catch 0;
    try result;
    try report.record("clock_restore", .{}, restored != 0);
}

fn s31_clock_checks(report: anytype, comptime check: anytype) std.Io.Writer.Error!void {
    const p = microzig.chip.peripherals;
    // 250 is the largest supported integer divider of 40 MHz.
    const slow: hal.clocks.Config = .{ .source = .xtal, .dividers = .{ .cpu = 250 } };
    for ([_]hal.clocks.Config{ slow, .default }, [_]u32{ 160_000, 320_000_000 }) |config, expected_hz| {
        _ = config.apply() catch |err| {
            try report.record("clock cpu_hz={d} apply={s}", .{ expected_hz, @errorName(err) }, false);
            continue;
        };
        const div = config.dividers;
        const hz = hal.clocks.read_frequencies() catch |err| {
            try report.record("clock cpu_hz={d} readback={s}", .{ expected_hz, @errorName(err) }, false);
            continue;
        };
        const ok = hz.cpu == expected_hz and hz.mem == hz.cpu / div.mem and
            hz.sys == hz.cpu / div.sys and hz.apb == hz.sys / div.apb;
        try report.record("clock cpu_hz={d} source={s} cpu_div={d} mem_div={d} sys_div={d} apb_div={d}", .{
            hz.cpu, @tagName(config.source), div.cpu, div.mem, div.sys, div.apb,
        }, ok);
        try check(report);
        const clocks = p.HP_SYS_CLKRST.CRYPTO_CTRL0.read();
        const dpa = p.HP_SYS_CLKRST.DPA_CTRL0.read();
        const fuse = p.EFUSE.RD_REPEAT_DATA2.read();
        try report.record("crypto_clock src={d} dpa_sel={d} dpa_level={d} fuse_dpa_level={d} fuse_ecc_const_time={d}", .{
            clocks.REG_CRYPTO_CLK_SRC_SEL, dpa.REG_SEC_DPA_CFG_SEL,   dpa.REG_SEC_DPA_LEVEL,
            fuse.SEC_DPA_LEVEL,            fuse.ECC_FORCE_CONST_TIME,
        }, clocks.REG_CRYPTO_CLK_SRC_SEL == 0 and clocks.REG_CRYPTO_SYS_CLK_EN == 1 and clocks.REG_CRYPTO_SEC_CLK_EN == 1);
    }
}

test "crypto poll checks require an observation and tenfold headroom" {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var report: Report("crypto") = .{ .output = &writer };
    try report.record_polls("no_sample", .{}, 0, 100);
    try report.record_polls("at_margin", .{}, 10, 100);
    try report.record_polls("past_margin", .{}, 11, 100);
    try std.testing.expectEqual(1, report.pass);
    try std.testing.expectEqual(2, report.fail);
}
