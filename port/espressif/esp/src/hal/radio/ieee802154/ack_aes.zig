//! C6 TRM v1.2 §§19.4.2–19.4.3, Typical AES (CPU, no DMA).
//! Private to enhanced-ACK generation, with interrupts masked by the caller.
//! hal.aes masks interrupts for each block and sets the engine up again for the
//! next one, so the ISR can use AES between two blocks of a task. DS/other
//! direct crypto users must be idle.
const microzig = @import("microzig");
const system = @import("../../system.zig");
const security = @import("security.zig");
const words = @import("words.zig");
const aes = microzig.chip.peripherals.AES;
const is_h2 = @import("../../compatibility.zig").chip == .esp32_h2;
const c6 = @import("../../system/esp32_c6.zig");
const key_names = .{ "KEY_0", "KEY_1", "KEY_2", "KEY_3", "KEY_4", "KEY_5", "KEY_6", "KEY_7" };

pub const Cipher = struct {
    pub fn init(key: *const [16]u8) Cipher {
        return init_cipher(key, false);
    }

    pub fn init_resident(key: *const [16]u8) Cipher {
        return init_cipher(key, true);
    }

    inline fn init_cipher(key: *const [16]u8, comptime resident: bool) Cipher {
        if (is_h2) {
            // ESP-IDF v6.1.1 esp32h2/include/hal/aes_ll.h.
            const pcr = microzig.chip.peripherals.PCR;
            pcr.AES_CONF.modify_one("AES_CLK_EN", 1);
            pcr.AES_CONF.modify_one("AES_RST_EN", 1);
            pcr.AES_CONF.modify_one("AES_RST_EN", 0);
            pcr.DS_CONF.modify_one("DS_RST_EN", 0);
        } else if (resident) {
            c6.enable_ack_aes_locked();
        } else {
            system.enable_clocks_and_release_reset(.{ .crypto_aes = true });
            // Same DS reset dependency as hal.aes / IDF aes_ll_reset_register.
            system.peripheral_reset_clear(.{ .crypto_ds = true });
            system.peripheral_reset(.{ .crypto_aes = true });
        }
        aes.DMA_ENABLE.write(.{ .DMA_ENABLE = 0 });
        aes.MODE.write(.{ .MODE = 0 });
        inline for (key_names, 0..) |name, i| {
            if (i < 4) @field(aes, name).raw = words.load(key[i * 4 ..][0..4]);
        }
        return .{};
    }

    pub fn deinit(_: Cipher) void {
        deinit_cipher(false);
    }

    pub fn deinit_resident(_: Cipher) void {
        deinit_cipher(true);
    }

    inline fn deinit_cipher(comptime resident: bool) void {
        inline for (key_names) |name| @field(aes, name).raw = 0;
        if (is_h2) {
            const pcr = microzig.chip.peripherals.PCR;
            pcr.AES_CONF.modify_one("AES_RST_EN", 1);
            pcr.AES_CONF.modify_one("AES_CLK_EN", 0);
        } else if (resident) {
            c6.reset_ack_aes_locked();
        } else system.peripheral_reset(.{ .crypto_aes = true });
    }

    /// Encrypt a block in place, first octet least significant as in TEXT_IN_0
    /// and TEXT_OUT_0.
    pub inline fn encrypt(_: Cipher, state: *[4]u32) security.Error!void {
        inline for (.{ "TEXT_IN_0", "TEXT_IN_1", "TEXT_IN_2", "TEXT_IN_3" }, 0..) |name, i|
            @field(aes, name).raw = state[i];
        aes.TRIGGER.write(.{ .TRIGGER = 1 });
        // A short, fixed bound for the turnaround ISR, below that of the task
        // AES driver. Failure stops ACK generation.
        for (0..256) |_| {
            if (aes.STATE.read().STATE == 0) {
                inline for (.{ "TEXT_OUT_0", "TEXT_OUT_1", "TEXT_OUT_2", "TEXT_OUT_3" }, 0..) |name, i|
                    state[i] = @field(aes, name).raw;
                return;
            }
        }
        return error.CryptoTimeout;
    }
};
