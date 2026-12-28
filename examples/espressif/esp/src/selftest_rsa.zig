//! No wiring. Known modular powers and products with distinct words at maximum width, the time and
//! the status reads of the longest operation, and interrupts that run meanwhile. The CPU runs at its
//! highest clock, where the driver reads most often.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const selftest = @import("selftest_crypto.zig");
const Report = selftest.Report("rsa");
pub const panic = microzig.panic;
pub const std_options = selftest.std_options;
comptime {
    _ = microzig.export_startup();
}
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .interrupt10 = .{ .c = tick } },
};
/// The driver counts its reads of the busy engine here.
pub var rsa_waits: hal.rsa.Waits = .{};

const irq = microzig.cpu.interrupt;
const alarm = hal.systimer.alarm(0);
const tick_period_us = 100;
var ticks: u32 = 0;
var last_tick: u32 = 0;
var longest_gap: u32 = 0;

/// Low word of the time in microseconds.
fn now_us() u32 {
    return @truncate(hal.time.get_time_since_boot().to_us());
}

fn tick(_: *microzig.cpu.TrapFrame) linksection(".ram_text") callconv(.c) void {
    alarm.clear_interrupt();
    const now = now_us();
    if (ticks != 0) longest_gap = @max(longest_gap, now -% last_tick);
    last_tick = now;
    ticks += 1;
}

fn start_ticks() void {
    alarm.set_unit(hal.systimer.unit(0));
    alarm.set_period(@intCast(tick_period_us * hal.systimer.ticks_per_us()));
    // ESP32-H2 TRM v1.2 §12.5.3: load the period, then clear and set the mode. Without the
    // clear, a second start can end after one interrupt.
    alarm.set_mode(.target);
    alarm.set_mode(.period);
    irq.map(alarm.interrupt_source(), .interrupt10);
    irq.set_priority(.interrupt10, .highest);
    irq.set_type(.interrupt10, .level);
    irq.enable(.interrupt10);
    alarm.clear_interrupt();
    alarm.set_interrupt_enabled(true);
    alarm.set_enabled(true);
}

fn stop_ticks() void {
    alarm.set_enabled(false);
    alarm.set_interrupt_enabled(false);
    irq.disable(.interrupt10);
    alarm.clear_interrupt();
}
fn limbs(comptime n: usize, comptime value: @Int(.unsigned, n * 32)) [n]u32 {
    var words: [n]u32 = undefined;
    for (&words, 0..) |*w, i| w.* = @truncate(value >> @intCast(i * 32));
    return words;
}
fn check_modular(comptime n: usize, comptime modulus: u128, comptime exponentiate: bool, comptime power: u128) !bool {
    const m = limbs(n, @intCast(modulus));
    const x = limbs(n, @intCast(modulus - 2));
    const y = limbs(n, if (exponentiate) 65537 else @intCast(modulus - 3));
    const rr_value: u512 = (@as(u512, 1) << (n * 64)) % modulus;
    const rr = limbs(n, @intCast(rr_value));
    // (M-2)(M-3) is 6 modulo M. Exponentiation answers are fixed in the table.
    const expected = limbs(n, if (exponentiate) @intCast(power) else 6);
    var actual = selftest.inverted(expected);
    if (exponentiate) try hal.rsa.mod_exp(&x, &y, &m, &rr, &actual) else try hal.rsa.mod_multiply(&x, &y, &m, &rr, &actual);
    return std.mem.eql(u32, &expected, &actual);
}
fn check_multiply(comptime n: usize, comptime value: u128) !bool {
    const x = limbs(n, @intCast(value));
    const y = limbs(n, @intCast(value - 1));
    const expected = limbs(n * 2, @intCast(@as(u256, value) * (value - 1)));
    var actual = selftest.inverted(expected);
    try hal.rsa.multiply(&x, &y, &actual);
    return std.mem.eql(u32, &expected, &actual);
}
fn patterned_integer(comptime n: usize, comptime first: u32, comptime step: u32) @Int(.unsigned, n * 32) {
    const T = @Int(.unsigned, n * 32);
    var value: T = 0;
    for (0..n) |i| {
        const word = first + @as(u32, @intCast(i)) * step;
        value |= @as(T, word) << @intCast(i * 32);
    }
    return value;
}

fn check_max_multiply() !bool {
    const x = comptime patterned_integer(48, 0x2498_7feb, 0x0013_579b);
    const y = comptime patterned_integer(48, 0x78c6_2a35, 0x000b_eef3);
    const expected = limbs(96, @as(u3072, x) * y);
    var actual = selftest.inverted(expected);
    try hal.rsa.multiply(&limbs(48, x), &limbs(48, y), &actual);
    return std.mem.eql(u32, &expected, &actual);
}

// pow(x, y, m) for the three patterned integers in check_max_modular, least significant word first.
const max_power = [96]u32{
    0xcf0c62d0, 0x307f06ef, 0xa5ca1310, 0x36b6ccc5, 0x1213cf2c, 0xa6298ab5, 0xaf029ba3, 0x716fc64f,
    0xf507399b, 0xd99ae975, 0x470b8e7b, 0x25be45b4, 0x82ea4958, 0x0c7e91b4, 0x2567aa60, 0x85e0c44d,
    0x4bcb01fe, 0xc0686b5c, 0x6d4b877d, 0xf1226e55, 0x5ffa41bb, 0xb3465faf, 0x80e18618, 0x68d373b2,
    0x03fcd6cc, 0x46f9556f, 0xc78ff21a, 0xf7a532ed, 0x1e8dc872, 0x1f110539, 0x0052055d, 0xb545b976,
    0xf9bbbe78, 0x3bf7f11b, 0x7e555626, 0xc51d47dd, 0x012505e1, 0xe4ae23d3, 0x91d7f750, 0x173e8657,
    0x03aa34ce, 0x6ef70fba, 0xc3fd4509, 0x4359b7f3, 0x72471205, 0xa867c2bc, 0xb8538408, 0x044e8794,
    0x2e177611, 0xc2c76083, 0x95b54f9c, 0x6b8a6f93, 0x4566d944, 0x4015b769, 0xf5c84c27, 0x846c3bbd,
    0x1db54b2d, 0xf8a550b2, 0x697d75e8, 0xd5c35660, 0xa8f91d86, 0x8e98733d, 0x0ae7f16b, 0xdd9ea502,
    0xe7ede941, 0x9a57fd0f, 0xea7e4f7a, 0x9db0c0d5, 0x39d62649, 0x39406209, 0xff52ff23, 0x336dd06f,
    0x0cc4db2c, 0x91134018, 0x829c0716, 0xebfe0853, 0x0a8060a8, 0x7e2670ed, 0x108aa1f5, 0x8d9a9a4a,
    0x2a90d4cd, 0xcfb3ac33, 0xca13457b, 0x019346ff, 0x9c56404d, 0x6bea50cb, 0x9987920a, 0x309e0ec3,
    0x85220d3c, 0x64e0c56a, 0x54a7e5cc, 0x05f12266, 0xcd24f38c, 0x88782cfb, 0xd66fed92, 0x561f454f,
};

fn check_max_modular(comptime exponentiate: bool) !bool {
    // This odd modulus gives R² mod M 96 distinct, nonzero words.
    const m = comptime patterned_integer(96, 0xd931_5a81, 0x0012_3456);
    const x = comptime patterned_integer(96, 0x2498_7feb, 0x0013_579b);
    const y = comptime patterned_integer(96, 0x78c6_2a35, 0x000b_eef3);
    const rr = limbs(96, @intCast((@as(u6145, 1) << 6144) % m));
    const expected = if (exponentiate) max_power else limbs(96, @intCast((@as(u6144, x) * y) % m));
    var actual = selftest.inverted(expected);
    if (exponentiate) {
        try hal.rsa.mod_exp(&limbs(96, x), &limbs(96, y), &limbs(96, m), &rr, &actual);
    } else {
        try hal.rsa.mod_multiply(&limbs(96, x), &limbs(96, y), &limbs(96, m), &rr, &actual);
    }
    return std.mem.eql(u32, &expected, &actual);
}
pub fn main() void {
    fastest_clock.apply();
    Report.run(collect);
}

const is_c3 = std.mem.eql(u8, microzig.config.chip_name, "ESP32-C3");
const is_h2 = std.mem.eql(u8, microzig.config.chip_name, "ESP32-H2");
const fastest_clock: hal.clocks.Config = .init_comptime(if (is_h2) 96_000_000 else 160_000_000);

/// Runs the longest operation while a timer interrupts it.
fn check_longest(report: *Report, comptime name: []const u8) std.Io.Writer.Error!void {
    @as(*volatile u32, &ticks).* = 0;
    longest_gap = 0;
    start_ticks();
    // The timer must run before the operation, or its interrupts prove nothing.
    hal.time.sleep_us(10 * tick_period_us);
    const timer_runs = @as(*volatile u32, &ticks).* >= 8;
    const start = now_us();
    const correct = check_max_modular(true) catch false;
    const took_us = now_us() -% start;
    stop_ticks();
    const waits = rsa_waits;
    const gap = @as(*volatile u32, &longest_gap).*;
    const count = @as(*volatile u32, &ticks).*;
    try report.output.print("MEASURE rsa mod_exp_3072_{s} took_us={d} idle_reads={d} clean_reads={d} ticks={d} longest_gap_us={d}\r\n", .{ name, took_us, waits.idle, waits.clean, count, gap });
    try report.record("timer_{s}", .{name}, timer_runs);
    try report.record("mod_exp_3072_{s}", .{name}, correct);
    // The first read after the start bit found the engine busy, and both limits leave a wide margin.
    try report.record("waits_{s}", .{name}, waits.idle > 0 and waits.idle < hal.rsa.idle_limit / 4 and waits.clean < hal.rsa.clean_limit / 4);
    try report.record("interrupts_{s}", .{name}, count > took_us / tick_period_us / 2 and gap < 10 * tick_period_us);
}

fn collect(report: *Report) std.Io.Writer.Error!void {
    inline for (.{
        .{ 1, 0xfffffffb, 0xed016252 },
        .{ 2, 0xffffffffffffffc5, 0xcbd836535b0850b2 },
        .{ 4, 0xffffffffffffffffffffffffffffff61, 0xc9cc5304ac4ce7f6ec2c5b54c62b955 },
    }) |v| {
        inline for (.{ false, true }) |exp| {
            try report.record("{s}_{d}", .{ if (exp) "mod_exp" else "mod_mul", v[0] * 32 }, check_modular(v[0], v[1], exp, v[2]) catch false);
        }
        try report.record("multiply_{d}", .{v[0] * 32}, check_multiply(v[0], v[1] - 2) catch false);
    }
    try report.record("multiply_1536", .{}, check_max_multiply() catch false);
    try report.record("mod_mul_3072", .{}, check_max_modular(false) catch false);
    if (is_c3) return check_longest(report, "plain");
    // The random divider against power analysis makes the engine slower.
    const divider = &microzig.chip.peripherals.HP_SYS.SEC_DPA_CONF;
    const saved = divider.read();
    defer divider.write(saved);
    inline for (.{ 0, 3 }) |level| {
        divider.modify(.{ .SEC_DPA_LEVEL = level, .SEC_DPA_CFG_SEL = 1 });
        try check_longest(report, std.fmt.comptimePrint("divider_{d}", .{level}));
    }
}
