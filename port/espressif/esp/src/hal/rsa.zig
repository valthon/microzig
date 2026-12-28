//! ESP32-C6 TRM v1.2 §§22.3.1–22.3.4; shared C3 interface.
//! H2 uses the same CPU path per ESP32-H2 TRM v1.2 §§22.3.1–22.3.4 and
//! ESP-IDF v6.1.1 components/esp_hal_security/esp32h2/include/hal/mpi_ll.h.
//! Raw large-integer arithmetic, not RSA padding or a signature protocol.
//! All limbs are least significant first. Thread context only; no concurrent DS.
//! A 3072-bit exponentiation takes up to 753 ms on the C3 and the C6 (C6 TRM Table 22.3-1),
//! and about 1.8 s on the H2 at 96 MHz, 5.5 s on its crystal. The random divider against
//! power analysis (C6, H2) can make that up to four times as long. The calling task
//! waits in a loop with interrupts enabled: tasks of higher priority run, tasks of lower
//! priority do not. A second caller gets error.Busy. While a call runs, sleep returns
//! error.Busy, and a change of the engine's clock with `clocks.Config.apply` panics.
//! Design: docs/design/esp-rsa.md. Validation is not constant-time.
const std = @import("std");
const microzig = @import("microzig");
const system = @import("system.zig");
const compatibility = @import("compatibility.zig");
comptime {
    switch (compatibility.chip) {
        .esp32_c3, .esp32_c6, .esp32_h2 => {},
        else => @compileError("hal.rsa is not ported to " ++ @tagName(compatibility.chip)),
    }
}
const PCR = microzig.chip.peripherals.PCR;
const owner = &@import("rsa/owner.zig").owner;
const RSA = microzig.chip.peripherals.RSA;
const CPU = microzig.chip.peripherals.RSA_CPU;
pub const Error = error{ InvalidLength, InvalidModulus, NonCanonical, Timeout, Busy };

/// Reads of the status register before a wait gives up. They are counts and not times, so a wait
/// cannot expire early when other code runs in between. docs/design/esp-rsa.md derives them.
const host_test = @import("builtin").is_test;
pub const clean_limit = if (host_test) 100 else 1_000_000;
pub const idle_limit = if (host_test) 100 else 200_000_000;

/// The reads that found the engine busy in the last call that used it. The driver counts them only
/// for an application whose root file has `pub var rsa_waits: hal.rsa.Waits`.
pub const Waits = struct { clean: u32 = 0, idle: u32 = 0 };
const root = @import("root");
const count_waits = @hasDecl(root, "rsa_waits");

// H2 TRM v1.2 Table 22.4-1: each bank contains 96 consecutive 32-bit
// words. The H2 patch supplies each bank's first Mmio word for the typed view.
fn memory(comptime bank: []const u8) [96]*volatile @TypeOf(CPU.M0) {
    @setEvalBranchQuota(100_000);
    var result: [96]*volatile @TypeOf(CPU.M0) = undefined;
    if (compatibility.chip == .esp32_h2) {
        const words: *volatile [96]@TypeOf(CPU.M0) = @ptrCast(&@field(CPU, bank ++ "0"));
        for (&result, 0..) |*word, i| word.* = &words[i];
    } else {
        inline for (0..96) |i| result[i] = @ptrCast(&@field(CPU, bank ++ std.fmt.comptimePrint("{d}", .{i})));
    }
    return result;
}
const m_mem = memory("M");
const z_mem = memory("Z");
const y_mem = memory("Y");
const x_mem = memory("X");

/// x, exponent, modulus, r_squared and output must have the same length (1–96).
/// modulus must be odd and >1, x and r_squared reduced modulo modulus.
/// Caller supplies r_squared = 2^(64*modulus.len) mod modulus, as required by
/// TRM §22.3.1. It depends on the padded limb length, not just the modulus value.
/// Output may alias an input; all input limbs are consumed before output writes.
pub fn mod_exp(x: []const u32, exponent: []const u32, modulus: []const u32, r_squared: []const u32, output: []u32) Error!void {
    try modular(.exponentiate, x, exponent, modulus, r_squared, output);
}

/// Same representation and precomputation as mod_exp; y must also be reduced.
pub fn mod_multiply(x: []const u32, y: []const u32, modulus: []const u32, r_squared: []const u32, output: []u32) Error!void {
    try modular(.multiply, x, y, modulus, r_squared, output);
}

fn less_than(a: []const u32, b: []const u32) bool {
    var i = a.len;
    while (i > 0) {
        i -= 1;
        if (a[i] != b[i]) return a[i] < b[i];
    }
    return false;
}

fn modular(comptime operation: enum { exponentiate, multiply }, x: []const u32, y: []const u32, modulus: []const u32, rr: []const u32, output: []u32) Error!void {
    const n = modulus.len;
    if (n == 0 or n > 96 or x.len != n or y.len != n or rr.len != n or output.len != n) return error.InvalidLength;
    var high: u32 = 0;
    for (modulus[1..]) |word| high |= word;
    if (modulus[0] & 1 == 0 or (high == 0 and modulus[0] <= 1)) return error.InvalidModulus;
    if (!less_than(x, modulus) or !less_than(rr, modulus) or (operation == .multiply and !less_than(y, modulus))) return error.NonCanonical;
    try owner.acquire();
    defer owner.release();
    defer finish();
    try begin();
    RSA.MODE.write(.{ .MODE = @intCast(n - 1) });
    // Newton inverse doubles the correct low bits each iteration: 1 -> 32.
    var inverse: u32 = 1;
    for (0..5) |_| inverse *%= 2 -% modulus[0] *% inverse;
    RSA.M_PRIME.write(.{ .M_PRIME = 0 -% inverse });
    // TRM §22.3.4: 1 disables the data-dependent CONSTANT_TIME acceleration.
    RSA.CONSTANT_TIME.write(.{ .CONSTANT_TIME = 1 });
    RSA.SEARCH_ENABLE.write(.{ .SEARCH_ENABLE = 0 });
    for (x, y, modulus, rr, 0..) |a, b, m, r, i| {
        x_mem[i].write(.{ .VALUE = a });
        y_mem[i].write(.{ .VALUE = b });
        m_mem[i].write(.{ .VALUE = m });
        z_mem[i].write(.{ .VALUE = r });
    }
    if (operation == .exponentiate) RSA.SET_START_MODEXP.write(.{ .SET_START_MODEXP = 1 }) else RSA.SET_START_MODMULT.write(.{ .SET_START_MODMULT = 1 });
    try wait_idle();
    for (output, 0..) |*word, i| word.* = z_mem[i].read().VALUE;
}

/// x and y must have equal lengths 1–48; output must have twice that length.
/// Output may alias either input. No reduction or modulus is involved.
pub fn multiply(x: []const u32, y: []const u32, output: []u32) Error!void {
    const n = x.len;
    if (n == 0 or n > 48 or y.len != n or output.len != n * 2) return error.InvalidLength;
    try owner.acquire();
    defer owner.release();
    defer finish();
    try begin();
    RSA.MODE.write(.{ .MODE = @intCast(n * 2 - 1) });
    // TRM §22.3.3: Y goes in the upper half of Z, lower half starts zero.
    for (x, y, 0..) |a, b, i| {
        x_mem[i].write(.{ .VALUE = a });
        z_mem[i].write(.{ .VALUE = 0 });
        z_mem[n + i].write(.{ .VALUE = b });
    }
    RSA.SET_START_MULT.write(.{ .SET_START_MULT = 1 });
    try wait_idle();
    for (output, 0..) |*word, i| word.* = z_mem[i].read().VALUE;
}

const power_control = if (compatibility.chip == .esp32_c3) &microzig.chip.peripherals.SYSTEM.RSA_PD_CTRL else &PCR.RSA_PD_CTRL;

/// Assumes nothing about the state in which startup or an earlier call left the engine.
fn begin() Error!void {
    if (compatibility.chip == .esp32_c3) {
        system.clocks_enable_set(.{ .crypto_rsa = true });
    } else {
        PCR.RSA_CONF.modify_one("RSA_CLK_EN", 1);
    }
    // RSA_MEM_FORCE_PD overrides the other two bits.
    power_control.modify(.{ .RSA_MEM_PD = 0, .RSA_MEM_FORCE_PD = 0 });
    // ESP-IDF v6.1.1 components/esp_hal_security/<chip>/include/hal/mpi_ll.h,
    // mpi_ll_reset_register: the reset of DS, and on the H2 that of ECDSA, holds RSA too.
    if (compatibility.chip == .esp32_c3) {
        system.peripheral_reset(.{ .crypto_rsa = true });
        system.peripheral_reset_clear(.{ .crypto_ds = true });
    } else {
        PCR.RSA_CONF.modify_one("RSA_RST_EN", 1);
        PCR.RSA_CONF.modify_one("RSA_RST_EN", 0);
        // Other drivers and the 802.15.4 interrupt write these registers too.
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        PCR.DS_CONF.modify_one("DS_RST_EN", 0);
        if (compatibility.chip == .esp32_h2) PCR.ECDSA_CONF.modify_one("ECDSA_RST_EN", 0);
    }
    // Register writes are posted: the reset ends before the first access to the engine.
    microzig.cpu.fence();
    RSA.INT_ENA.write(.{ .INT_ENA = 0 });
    if (count_waits) root.rsa_waits = .{};
    for (0..clean_limit) |_| {
        if (RSA.QUERY_CLEAN.read().QUERY_CLEAN == 1) return;
        if (count_waits) root.rsa_waits.clean += 1;
    }
    return error.Timeout;
}

/// Call after the write of a start bit.
fn wait_idle() Error!void {
    // Until the start bit arrives, the engine reads as idle.
    microzig.cpu.fence();
    for (0..idle_limit) |_| {
        if (RSA.QUERY_IDLE.read().QUERY_IDLE == 1) return;
        if (count_waits) root.rsa_waits.idle += 1;
    }
    return error.Timeout;
}

/// Stops the engine, also after a timeout, and lets its operand memory power down.
fn finish() void {
    if (compatibility.chip == .esp32_c3)
        system.peripheral_reset_set(.{ .crypto_rsa = true })
    else
        PCR.RSA_CONF.modify_one("RSA_RST_EN", 1);
    // RSA_MEM_FORCE_PU, which the C6 and the H2 set at reset, overrides RSA_MEM_PD.
    power_control.modify(.{ .RSA_MEM_PD = 1, .RSA_MEM_FORCE_PU = 0 });
    if (compatibility.chip == .esp32_c3)
        system.clocks_enable_clear(.{ .crypto_rsa = true })
    else
        PCR.RSA_CONF.modify_one("RSA_CLK_EN", 0);
}
