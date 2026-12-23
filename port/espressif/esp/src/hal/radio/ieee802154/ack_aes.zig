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
const pcr = microzig.chip.peripherals.PCR;
const key_names = .{ "KEY_0", "KEY_1", "KEY_2", "KEY_3", "KEY_4", "KEY_5", "KEY_6", "KEY_7" };

inline fn fence() void {
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

pub const Cipher = struct {
    /// PCR.AES_CONF as `init` left it, where AES is switched through PCR: on
    /// the H2 and in the resident pair. The C6's `init` and `deinit` go
    /// through `system` and leave this undefined. The caller's mask keeps other
    /// writers out until then, and a read costs as much as some thirty
    /// instructions.
    conf: @TypeOf(pcr.AES_CONF.read()),

    pub fn init(key: *const [16]u8) Cipher {
        return init_cipher(key, false);
    }

    pub fn init_resident(key: *const [16]u8) Cipher {
        return init_cipher(key, true);
    }

    inline fn init_cipher(key: *const [16]u8, comptime resident: bool) Cipher {
        var self: Cipher = undefined;
        if (is_h2 or resident) {
            // ESP-IDF v6.1.1 aes_ll.h: the DS reset holds AES too.
            pcr.DS_CONF.modify_one("DS_RST_EN", 0);
            self.conf = pcr.AES_CONF.read();
            self.conf.AES_CLK_EN = 1;
            pcr.AES_CONF.write(self.conf);
            self.conf.AES_RST_EN = 1;
            pcr.AES_CONF.write(self.conf);
            self.conf.AES_RST_EN = 0;
            pcr.AES_CONF.write(self.conf);
        } else {
            system.enable_clocks_and_release_reset(.{ .crypto_aes = true });
            // Same DS reset dependency as hal.aes / IDF aes_ll_reset_register.
            system.peripheral_reset_clear(.{ .crypto_ds = true });
            system.peripheral_reset(.{ .crypto_aes = true });
        }
        // Register writes are posted: wait for the reset release before the
        // first write to the accelerator.
        fence();
        aes.DMA_ENABLE.write(.{ .DMA_ENABLE = 0 });
        aes.MODE.write(.{ .MODE = 0 });
        inline for (key_names, 0..) |name, i| {
            if (i < 4) @field(aes, name).raw = words.load(key[i * 4 ..][0..4]);
        }
        return self;
    }

    pub fn deinit(self: Cipher) void {
        self.deinit_cipher(false);
    }

    pub fn deinit_resident(self: Cipher) void {
        self.deinit_cipher(true);
    }

    inline fn deinit_cipher(self: Cipher, comptime resident: bool) void {
        inline for (key_names) |name| @field(aes, name).raw = 0;
        if (is_h2 or resident) {
            fence();
            var conf = self.conf;
            conf.AES_RST_EN = 1;
            pcr.AES_CONF.write(conf);
            // The H2 stops AES in reset, the C6 leaves it running out of reset.
            if (is_h2) conf.AES_CLK_EN = 0 else conf.AES_RST_EN = 0;
            pcr.AES_CONF.write(conf);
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
