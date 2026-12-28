const std = @import("std");
const clocks = @import("clocks/esp32_h2.zig");
const microzig = @import("microzig");
const log = microzig.clock_test;
const PCR = microzig.chip.peripherals.PCR;
const ecc_owner = @import("ecc/owner.zig");
const rsa_owner = &@import("rsa/owner.zig").owner;

var rom_cpu_ticks_per_us: u32 = 0;

export fn ets_update_cpu_frequency(ticks_per_us: u32) void {
    rom_cpu_ticks_per_us = ticks_per_us;
}

fn crypto_writes() usize {
    var count: usize = 0;
    for (log.log()) |event| count += @intFromBool(event.name == .crypto_source);
    return count;
}

test "a PLL CPU clock runs the crypto engines from PLL_F96M" {
    for ([_]u32{ 96_000_000, 48_000_000, 64_000_000 }) |cpu_hz| {
        for ([_]microzig.chip.types.peripherals.PCR.CryptoClock{ .xtal, .rc_fast, .pll_f64m, .pll_f96m }) |leftover| {
            log.clear_log();
            PCR.SEC_CONF.write(.{ .SEC_CLK_SEL = leftover });
            (try clocks.Config.init(cpu_hz)).apply();
            try std.testing.expectEqual(.pll_f96m, PCR.SEC_CONF.read().SEC_CLK_SEL);
        }
    }
}

test "a crystal CPU clock runs the crypto engines from the crystal" {
    for ([_]u32{ 8_000_000, 16_000_000, 32_000_000 }) |cpu_hz| {
        log.clear_log();
        PCR.SEC_CONF.write(.{ .SEC_CLK_SEL = .pll_f96m });
        (try clocks.Config.init(cpu_hz)).apply();
        try std.testing.expectEqual(.xtal, PCR.SEC_CONF.read().SEC_CLK_SEL);
    }
}

test "a CPU clock change that keeps the crypto clock does not touch its selector" {
    const cases = [_]struct { from: u32, to: u32 }{
        .{ .from = 96_000_000, .to = 64_000_000 },
        .{ .from = 64_000_000, .to = 48_000_000 },
        .{ .from = 32_000_000, .to = 8_000_000 },
    };
    // ECC and RSA calculate with interrupts enabled, so a change can meet them.
    for (cases) |case| {
        log.clear_log();
        (try clocks.Config.init(case.from)).apply();
        try ecc_owner.acquire();
        defer ecc_owner.release();
        try rsa_owner.acquire();
        defer rsa_owner.release();
        log.clear_log();
        (try clocks.Config.init(case.to)).apply();
        try std.testing.expectEqual(0, crypto_writes());
        try std.testing.expectEqual(case.to / 1_000_000, rom_cpu_ticks_per_us);
    }
}

test "a change of the crypto clock goes straight to the new source" {
    for ([_]u32{ 32_000_000, 96_000_000 }) |cpu_hz| {
        PCR.SEC_CONF.write(.{ .SEC_CLK_SEL = if (cpu_hz == 32_000_000) .pll_f96m else .xtal });
        log.clear_log();
        (try clocks.Config.init(cpu_hz)).apply();
        try std.testing.expectEqual(1, crypto_writes());
    }
}

fn no_clock_written() bool {
    return log.log().len == 0;
}

test "a change of the crypto clock during an ECC calculation panics before any write" {
    const runner = @import("root");
    if (comptime !@hasDecl(runner, "expect_panic")) return error.SkipZigTest;
    clocks.Config.default.apply();
    try ecc_owner.acquire();
    log.clear_log();
    runner.expect_panic("ESP32-H2 crypto clock change during an ECC calculation", no_clock_written);
    (try clocks.Config.init(32_000_000)).apply();
}

test "a change of the crypto clock during an RSA operation panics before any write" {
    const runner = @import("root");
    if (comptime !@hasDecl(runner, "expect_panic")) return error.SkipZigTest;
    clocks.Config.default.apply();
    try rsa_owner.acquire();
    log.clear_log();
    runner.expect_panic("ESP32-H2 crypto clock change during an RSA operation", no_clock_written);
    (try clocks.Config.init(32_000_000)).apply();
}

test "a bus clock update that never completes is an error" {
    log.clear_log();
    log.latch_stuck = true;
    defer {
        log.latch_stuck = false;
        PCR.BUS_CLK_UPDATE.write(.{});
    }
    try std.testing.expectError(error.Timeout, clocks.switch_clocks(.pll, .{ .cpu = 0, .ahb = 2, .apb = 0 }, 96));
}
