//! ESP32-C6 TRM v1.2 §19.4: CPU block transforms; same interface on C3.
//! §19.5's six SP 800-38A modes are chained in software: the hardware mode
//! controller requires DMA. No padding, authentication, allocation or eFuse use.
//! H2 uses the same CPU path per ESP-IDF v6.1.1 components/esp_hal_security/esp32h2/include/hal/aes_ll.h.
//! Call only from thread context, exclusively against DS and other crypto users.
//! Interrupts are masked for one block at a time. Each masked section sets the
//! engine up and clears it again, so another user of `crypt` or the 802.15.4
//! interrupt (`radio/ieee802154/ack_aes.zig`) can have it between two blocks.
//! The masked code is in RAM and touches no flash: a cache miss would lengthen it.
const std = @import("std");
const microzig = @import("microzig");
const chip = @import("compatibility.zig").chip;
const AES = microzig.chip.peripherals.AES;
const key_names = .{ "KEY_0", "KEY_1", "KEY_2", "KEY_3", "KEY_4", "KEY_5", "KEY_6", "KEY_7" };
pub const Mode = enum { ecb, cbc, ofb, ctr, cfb8, cfb128 };
pub const Direction = enum { encrypt, decrypt };
pub const Error = error{ InvalidKey, InvalidLength, Timeout };
pub const cfb128_vectors = @import("aes/cfb128_vectors.zig");
/// The site of the masked section, for `interrupt.critical_sections`.
pub const CriticalSectionSite = enum { aes_block };

/// All that the masked section reads and writes. `crypt` keeps it on the stack,
/// because its caller's key and buffers can be in flash.
const Engine = struct {
    mode: u3,
    /// Little endian words, zero after the end of a 128-bit key.
    key: [8]u32 = @splat(0),

    fn block(self: *const Engine, input: *const [16]u8, output: *[16]u8) Error!void {
        var words: [4]u32 = undefined;
        for (&words, 0..) |*word, i| word.* = std.mem.readInt(u32, input[i * 4 ..][0..4], .little);
        if (!transform(self, &words)) return error.Timeout;
        for (words, 0..) |word, i| std.mem.writeInt(u32, output[i * 4 ..][0..4], word, .little);
    }
};

/// Key is 16 or 32 bytes. IV is ignored for ECB; CTR increments all 128 bits,
/// big endian. All modes require whole blocks except CFB8. Input/output may
/// be identical or disjoint, never partially overlapping. IV must be disjoint
/// from all buffers. It is updated for continuation only on successful return.
/// A timeout leaves output partially written; discard it and the original IV.
pub fn crypt(key: []const u8, mode: Mode, direction: Direction, iv: *[16]u8, input: []const u8, output: []u8) Error!void {
    if (key.len != 16 and key.len != 32) return error.InvalidKey;
    if (input.len != output.len or (mode != .cfb8 and input.len % 16 != 0)) return error.InvalidLength;
    // CFB decrypt also uses the forward AES transform (ESP-IDF
    // esp_aes_crypt_cfb128 CPU path). MODE selects the block transform,
    // not software chaining; C6 TRM §19.3 Table 19.3-2, §19.4.3.
    const decrypt_block = direction == .decrypt and (mode == .ecb or mode == .cbc);
    var engine: Engine = .{
        .mode = @as(u3, if (key.len == 32) 2 else 0) + @as(u3, if (decrypt_block) 4 else 0),
    };
    defer std.crypto.secureZero(u32, &engine.key);
    // Copied straight into the object that is wiped: a function that returns
    // it, or a word read on the way, leaves key bytes elsewhere on the stack.
    comptime std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
    @memcpy(std.mem.asBytes(&engine.key)[0..key.len], key);
    var feedback = iv.*;
    if (mode == .cfb8) {
        for (input, output) |byte, *out| {
            var stream: [16]u8 = undefined;
            try engine.block(&feedback, &stream);
            out.* = byte ^ stream[0];
            std.mem.copyForwards(u8, feedback[0..15], feedback[1..16]);
            feedback[15] = if (direction == .encrypt) out.* else byte;
        }
    } else {
        var offset: usize = 0;
        while (offset < input.len) : (offset += 16) {
            const original = input[offset..][0..16].*;
            var work = original;
            var result: [16]u8 = undefined;
            switch (mode) {
                .ecb => try engine.block(&work, &result),
                .cbc => {
                    if (direction == .encrypt) for (&work, feedback) |*v, f| {
                        v.* ^= f;
                    };
                    try engine.block(&work, &result);
                    if (direction == .decrypt) for (&result, feedback) |*v, f| {
                        v.* ^= f;
                    };
                    feedback = if (direction == .encrypt) result else original;
                },
                .ofb, .ctr, .cfb128 => {
                    try engine.block(&feedback, &result);
                    if (mode == .ofb) feedback = result;
                    for (&result, original) |*v, b| v.* ^= b;
                    if (mode == .cfb128) feedback = if (direction == .encrypt) result else original;
                    if (mode == .ctr) {
                        var i: usize = 16;
                        while (i > 0) {
                            i -= 1;
                            feedback[i] +%= 1;
                            if (feedback[i] != 0) break;
                        }
                    }
                },
                .cfb8 => unreachable, // handled separately above
            }
            @memcpy(output[offset..][0..16], &result);
        }
    }
    if (mode != .ecb) iv.* = feedback;
}

/// Encrypt or decrypt one block. False if the engine did not finish.
noinline fn transform(engine: *const Engine, words: *[4]u32) linksection(".ram_text") bool {
    const sections = microzig.interrupt.critical_sections(CriticalSectionSite.aes_block);
    const cs = @call(.always_inline, sections.enter_critical_section, .{});
    defer @call(.always_inline, @TypeOf(cs).leave, .{cs});
    start_engine();
    defer stop_engine();
    AES.DMA_ENABLE.write(.{ .DMA_ENABLE = 0 });
    AES.MODE.write(.{ .MODE = engine.mode });
    inline for (key_names, 0..) |name, i| @field(AES, name).raw = engine.key[i];
    // C6 TRM §§19.4.2–19.4.3: little-endian words, TRIGGER=1,
    // then STATE=0 before reading TEXT_OUT.
    inline for (.{ "TEXT_IN_0", "TEXT_IN_1", "TEXT_IN_2", "TEXT_IN_3" }, 0..) |name, i| @field(AES, name).raw = words[i];
    AES.TRIGGER.write(.{ .TRIGGER = 1 });
    // The bound only ends the wait for a broken engine.
    for (0..1_000) |_| {
        if (AES.STATE.read().STATE != 0) continue;
        inline for (.{ "TEXT_OUT_0", "TEXT_OUT_1", "TEXT_OUT_2", "TEXT_OUT_3" }, 0..) |name, i| words[i] = @field(AES, name).raw;
        return true;
    }
    return false;
}

/// ESP-IDF aes_ll_reset_register: the DS reset also holds AES in reset. The
/// functions of `system` do the same, but they are in flash.
inline fn start_engine() void {
    if (chip == .esp32_c3) {
        const SYSTEM = microzig.chip.peripherals.SYSTEM;
        SYSTEM.PERIP_CLK_EN1.modify_one("CRYPTO_AES_CLK_EN", 1);
        SYSTEM.PERIP_RST_EN1.modify_one("CRYPTO_DS_RST", 0);
        SYSTEM.PERIP_RST_EN1.modify_one("CRYPTO_AES_RST", 1);
        SYSTEM.PERIP_RST_EN1.modify_one("CRYPTO_AES_RST", 0);
    } else {
        // H2: ESP-IDF v6.1.1 components/esp_hal_security/esp32h2/include/hal/aes_ll.h.
        const PCR = microzig.chip.peripherals.PCR;
        PCR.AES_CONF.modify_one("AES_CLK_EN", 1);
        PCR.DS_CONF.modify_one("DS_RST_EN", 0);
        PCR.AES_CONF.modify_one("AES_RST_EN", 1);
        PCR.AES_CONF.modify_one("AES_RST_EN", 0);
    }
    // Register writes are posted: the reset ends before the first one to AES.
    @call(.always_inline, microzig.cpu.fence, .{});
}

inline fn stop_engine() void {
    inline for (key_names) |name| @field(AES, name).raw = 0;
    if (chip == .esp32_c3) {
        const SYSTEM = microzig.chip.peripherals.SYSTEM;
        SYSTEM.PERIP_RST_EN1.modify_one("CRYPTO_AES_RST", 1);
        SYSTEM.PERIP_RST_EN1.modify_one("CRYPTO_AES_RST", 0);
    } else {
        const PCR = microzig.chip.peripherals.PCR;
        PCR.AES_CONF.modify_one("AES_RST_EN", 1);
        // The H2 stops AES in reset, the C6 leaves it running out of reset.
        if (chip == .esp32_h2) PCR.AES_CONF.modify_one("AES_CLK_EN", 0) else PCR.AES_CONF.modify_one("AES_RST_EN", 0);
    }
}
