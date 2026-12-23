//! CPU SHA, ESP32-C6 TRM v1.2 §§23.4.1–23.4.2.1 (same CPU interface on C3).
//! H2 uses the same CPU path per ESP-IDF v6.1.1 components/esp_hal_security/esp32h2/include/hal/sha_ll.h.
//! Synchronous, no allocation. Do not use from interrupts or concurrently with DS/HMAC.
//! Interrupts are masked for one block at a time, and each masked section sets the
//! engine up, restores the state and saves it again (C6 and H2 TRM v1.2 §23.4.2.1,
//! interleaved calculation), so another caller can have the engine between two blocks.
//! The masked code is in RAM and touches no flash: a cache miss would lengthen it.
const std = @import("std");
const microzig = @import("microzig");
const chip = @import("compatibility.zig").chip;
const SHA = microzig.chip.peripherals.SHA;
const CPU = microzig.chip.peripherals.SHA_CPU;
const state_names = .{ "H0", "H1", "H2", "H3", "H4", "H5", "H6", "H7" };
const message_names = .{ "M0", "M1", "M2", "M3", "M4", "M5", "M6", "M7", "M8", "M9", "M10", "M11", "M12", "M13", "M14", "M15" };
pub const Algorithm = enum(u2) {
    sha1 = 0,
    sha224 = 1,
    sha256 = 2,

    pub fn digest_length(a: Algorithm) usize {
        return switch (a) {
            .sha1 => 20,
            .sha224 => 28,
            .sha256 => 32,
        };
    }
};
pub const Error = error{ Timeout, InvalidOutput };

/// The site of the masked section, for `interrupt.critical_sections`.
pub const CriticalSectionSite = enum { sha_block };

/// Output must have exactly algorithm.digest_length() bytes. A timeout resets the engine.
pub fn hash(algorithm: Algorithm, input: []const u8, output: []u8) Error!void {
    if (output.len != algorithm.digest_length()) return error.InvalidOutput;
    var engine: Engine = .{ .algorithm = algorithm };
    var offset: usize = 0;
    while (input.len - offset >= 64) : (offset += 64) try engine.block(input[offset..][0..64]);
    var tail: [64]u8 = @splat(0);
    const remainder = input.len - offset;
    @memcpy(tail[0..remainder], input[offset..]);
    tail[remainder] = 0x80;
    if (remainder >= 56) {
        try engine.block(&tail);
        tail = @splat(0);
    }
    std.mem.writeInt(u64, tail[56..64], @as(u64, input.len) * 8, .big);
    try engine.block(&tail);
    for (engine.state[0 .. output.len / 4], 0..) |word, i| std.mem.writeInt(u32, output[i * 4 ..][0..4], word, .little);
}

/// Process one unpadded SHA-256 block over the eight numerical FIPS 180-4
/// chaining words. State is updated only after the accelerator succeeds.
pub fn sha256_block(state: *[8]u32, data: *const [64]u8) error{Timeout}!void {
    var engine: Engine = .{ .algorithm = .sha256, .first = false };
    for (&engine.state, state) |*word, value| word.* = @byteSwap(value);
    try engine.block(data);
    for (state, engine.state) |*value, word| value.* = @byteSwap(word);
}

/// All that the masked section reads and writes, on its caller's stack, because
/// the input can be in flash.
const Engine = struct {
    algorithm: Algorithm,
    /// The engine starts from the algorithm's own initial state, not from `state`.
    first: bool = true,
    /// As in the registers. SHA-1 uses the first five, SHA-224 all of them.
    state: [8]u32 = @splat(0),
    message: [16]u32 = undefined,

    fn block(self: *Engine, data: *const [64]u8) error{Timeout}!void {
        for (&self.message, 0..) |*word, i| word.* = std.mem.readInt(u32, data[i * 4 ..][0..4], .little);
        if (!compress(self)) return error.Timeout;
        self.first = false;
    }
};

/// False if the engine did not finish; `engine` is then unchanged.
noinline fn compress(engine: *Engine) linksection(".ram_text") bool {
    const sections = microzig.interrupt.critical_sections(CriticalSectionSite.sha_block);
    const cs = @call(.always_inline, sections.enter_critical_section, .{});
    defer @call(.always_inline, @TypeOf(cs).leave, .{cs});
    start_engine();
    defer stop_engine();
    SHA.MODE.write(.{ .MODE = @backingInt(engine.algorithm) });
    if (!engine.first) inline for (state_names, 0..) |name, i| @field(CPU, name).write(.{ .VALUE = engine.state[i] });
    inline for (message_names, 0..) |name, i| @field(CPU, name).write(.{ .VALUE = engine.message[i] });
    if (engine.first) CPU.START.write(.{ .VALUE = 1 }) else CPU.CONTINUE.write(.{ .VALUE = 1 });
    // The bound only ends the wait for a broken engine.
    for (0..1_000) |_| {
        if (SHA.BUSY.read().STATE != 0) continue;
        inline for (state_names, 0..) |name, i| engine.state[i] = @field(CPU, name).read().VALUE;
        return true;
    }
    return false;
}

/// ESP-IDF sha_ll_reset_register: these parent reset lines also hold SHA in
/// reset. The functions of `system` do the same, but they are in flash.
inline fn start_engine() void {
    if (chip == .esp32_c3) {
        const SYSTEM = microzig.chip.peripherals.SYSTEM;
        SYSTEM.PERIP_CLK_EN1.modify_one("CRYPTO_SHA_CLK_EN", 1);
        SYSTEM.PERIP_RST_EN1.modify(.{ .CRYPTO_DS_RST = 0, .CRYPTO_HMAC_RST = 0 });
        SYSTEM.PERIP_RST_EN1.modify_one("CRYPTO_SHA_RST", 1);
        SYSTEM.PERIP_RST_EN1.modify_one("CRYPTO_SHA_RST", 0);
    } else {
        // H2: ESP-IDF v6.1.1 components/esp_hal_security/esp32h2/include/hal/sha_ll.h.
        const PCR = microzig.chip.peripherals.PCR;
        PCR.SHA_CONF.modify_one("SHA_CLK_EN", 1);
        PCR.DS_CONF.modify_one("DS_RST_EN", 0);
        PCR.HMAC_CONF.modify_one("HMAC_RST_EN", 0);
        if (chip == .esp32_h2) PCR.ECDSA_CONF.modify_one("ECDSA_RST_EN", 0);
        PCR.SHA_CONF.modify_one("SHA_RST_EN", 1);
        PCR.SHA_CONF.modify_one("SHA_RST_EN", 0);
    }
    // Register writes are posted: the reset ends before the first one to SHA.
    @call(.always_inline, microzig.cpu.fence, .{});
}

inline fn stop_engine() void {
    if (chip == .esp32_c3) {
        const SYSTEM = microzig.chip.peripherals.SYSTEM;
        SYSTEM.PERIP_RST_EN1.modify_one("CRYPTO_SHA_RST", 1);
        SYSTEM.PERIP_RST_EN1.modify_one("CRYPTO_SHA_RST", 0);
    } else {
        const PCR = microzig.chip.peripherals.PCR;
        PCR.SHA_CONF.modify_one("SHA_RST_EN", 1);
        // The H2 stops SHA in reset, the C6 leaves it running out of reset.
        if (chip == .esp32_h2) PCR.SHA_CONF.modify_one("SHA_CLK_EN", 0) else PCR.SHA_CONF.modify_one("SHA_RST_EN", 0);
    }
}
