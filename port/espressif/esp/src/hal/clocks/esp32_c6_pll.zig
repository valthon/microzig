//! Reads the C6 CPU clock back. A file of its own, so that images that do not
//! read it keep their debug information, whose hash the app image embeds.
const std = @import("std");
const microzig = @import("microzig");
const PCR = microzig.chip.peripherals.PCR;

/// Read back the CPU frequency. Null unless the CPU runs off the PLL at one of
/// the settings that `esp32_c6.zig:switch_to_pll` writes.
pub fn read_cpu_frequency() ?u32 {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const cpu = PCR.CPU_FREQ_CONF.read();
    return decode_pll_cpu_frequency(PCR.SYSCLK_CONF.read().SOC_CLK_SEL, cpu.CPU_HS_DIV_NUM, cpu.CPU_HS_120M_FORCE);
}

fn decode_pll_cpu_frequency(source: u2, divider: u8, force_120mhz: u1) ?u32 {
    if (source != 1) return null;
    if (force_120mhz == 1) return if (divider == 0) 120_000_000 else null;
    return switch (divider) {
        0 => 160_000_000,
        1 => 80_000_000,
        else => null,
    };
}

test "the C6 CPU clock reads back as the PLL settings that the HAL writes" {
    const expect_equal = std.testing.expectEqual;
    try expect_equal(80_000_000, decode_pll_cpu_frequency(1, 1, 0));
    try expect_equal(120_000_000, decode_pll_cpu_frequency(1, 0, 1));
    try expect_equal(160_000_000, decode_pll_cpu_frequency(1, 0, 0));
    // XTAL, RC_FAST and the reserved source, whatever the high-speed divider holds.
    for ([_]u2{ 0, 2, 3 }) |source| for ([_]u8{ 0, 1 }) |divider| for ([_]u1{ 0, 1 }) |force|
        try expect_equal(null, decode_pll_cpu_frequency(source, divider, force));
    // Settings the HAL never writes.
    try expect_equal(null, decode_pll_cpu_frequency(1, 3, 0));
    try expect_equal(null, decode_pll_cpu_frequency(1, 1, 1));
}
