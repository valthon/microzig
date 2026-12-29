//! The values and small operations that differ between the ESP32-C6 and
//! ESP32-H2 arbiter, baseband and PHY in a shared radio image.
//! docs/design/esp32-h2-ieee802154-coex.md, "Chip values".
const std = @import("std");
const microzig = @import("microzig");
const compatibility = @import("../compatibility.zig");
const recovery = @import("ieee802154/portable_coex_recovery.zig");

/// A register field that `bt_bb_v2_init_cmplx` programs.
pub const Proof = struct { address: usize, mask: u32, expected: u32 };

pub const HopEnd = struct {
    address: usize,
    mask: u32,
    /// The masked value once the frequency hop has ended.
    ended: u32,

    pub fn has_ended(comptime self: HopEnd, word: u32) bool {
        return word & self.mask == self.ended;
    }
};

pub const Values = struct {
    arbiter_base: usize,
    /// The BLE scheme's timer 4 SETTINGS word: 5000 us at source 2 and PTI
    /// 15, in the crystal / 50 ticks that `coex_hw_timer_set` computes.
    timer4_settings: u32,
    /// The arbiter's low-power clock after `coex_pre_init`: crystal / 50.
    arbiter_clock: u32,
    /// The `MODEM_LPCON.CLK_CONF` gates that `coex_pre_init` must leave alone.
    other_lpcon_gates: u32,
    hop_end: HopEnd,
    k_budget_us: u32,
    btbb_field: Proof,
    /// `btbb_field.mask` after a standalone reset.
    btbb_standalone_mask: u32,
    btbb_words: []const Proof,
    /// The baseband's 802.15.4 and BLE delays at 0x600a2010.
    ieee802154_delay: u32,
    ble_delays: [2]u32,
    /// `bt_bb_v2_init_cmplx` in libbtbb.a also programs these MAC delays.
    txon_delay: u32,
    txoff_delay: u32,
    rxon_delay: u32,
    txrx_switch_delay: u32,

    const timing_mask = 0xffe01ffc;

    /// Close a hop through the vendor's bounded wait, which resets the
    /// frequency module when the hop does not end. False if it still runs.
    pub fn close_hop(comptime self: Values, hw: anytype) bool {
        hw.wait_hop_done();
        return self.hop_end.has_ended(hw.read_hop());
    }

    pub fn btbb_timing_valid(comptime self: Values, word: u32) bool {
        const configured = word & timing_mask;
        return configured == self.btbb_timing(0) or configured == self.btbb_timing(1);
    }

    pub fn btbb_timing(self: Values, ble: usize) u32 {
        return self.ieee802154_delay << 24 | self.ble_delays[ble] << 5;
    }

    pub const timing_address = 0x600a2010;

    pub fn timing_field(word: u32) u32 {
        return word & timing_mask;
    }

    /// The address of a scheme timer's SETTINGS word. LATENCY, ENABLE and
    /// CANCEL follow it.
    pub inline fn timer(comptime self: Values, index: usize) usize {
        return self.arbiter_base + 0x400 + 16 * index;
    }
};

// The pinned C6 libcoexist.a coex_hw_timer_set and libbtbb.a
// bt_bb_v2_init_cmplx. The frequency hop is libphy.a
// phy_hw_freq.o:phy_wait_freq_set_busy.
pub const esp32_c6: Values = .{
    .arbiter_base = 0x600af000,
    .timer4_settings = 0x2f00_0fa0,
    .arbiter_clock = 0x314,
    // WIFIPWR, I2C_MST and LP_TIMER.
    .other_lpcon_gates = 0xd,
    .hop_end = .{ .address = 0x600a00cc, .mask = 1 << 8, .ended = 1 << 8 },
    .k_budget_us = recovery.longest_run_us(160),
    .btbb_field = .{ .address = 0x600a08fc, .mask = 0xff00, .expected = 0xc800 },
    .btbb_standalone_mask = 0x7f00,
    .btbb_words = &.{
        .{ .address = 0x600a2014, .mask = 0x00ff0000, .expected = 0x000c0000 },
        .{ .address = 0x600a200c, .mask = 0x00000f80, .expected = 0x00000100 },
        .{ .address = 0x600a2008, .mask = 0x007e0000, .expected = 0 },
        .{ .address = 0x600a2018, .mask = 0x0000ffff, .expected = 0x0000280a },
        .{ .address = 0x600a20b8, .mask = 0x7ffffe00, .expected = (23 << 23) | ((43 << 12) - 0x200) },
    },
    .ieee802154_delay = 24,
    .ble_delays = .{ 24, 44 },
    .txon_delay = 0x23,
    .txoff_delay = 0,
    .rxon_delay = 0x32,
    .txrx_switch_delay = 0x7f,
};

// The same routines in the pinned H2 archives. The H2 routine does not
// program 0x600a2008 or 0x600a2014.
pub const esp32_h2: Values = .{
    .arbiter_base = 0x600ad000,
    .timer4_settings = 0x2f00_0c80,
    .arbiter_clock = 0x314,
    // I2C_MST and FE_MEM.
    .other_lpcon_gates = 0x24,
    .hop_end = .{ .address = 0x600a00c4, .mask = 1 << 15, .ended = 0 },
    // ESP-IDF v6.1.1 esp_system/port/soc/esp32h2/Kconfig.cpu: 48 MHz is the slowest CPU clock.
    .k_budget_us = recovery.longest_run_us(48),
    .btbb_field = .{ .address = 0x600a08fc, .mask = 0xffff, .expected = 0x5004 },
    .btbb_standalone_mask = 0xffff,
    .btbb_words = &.{
        .{ .address = 0x600a200c, .mask = 0x00000f80, .expected = 0x00000100 },
        .{ .address = 0x600a2018, .mask = 0x0000ffff, .expected = 0x00002801 },
        .{ .address = 0x600a20b8, .mask = 0x7ffffe00, .expected = (38 << 23) | ((58 << 12) - 0x200) },
    },
    .ieee802154_delay = 39,
    .ble_delays = .{ 39, 59 },
    .txon_delay = 0x28,
    .txoff_delay = 1,
    .rxon_delay = 0x32,
    .txrx_switch_delay = 0x7a,
};

pub const is_h2 = compatibility.chip == .esp32_h2;
pub const values: Values = if (is_h2) esp32_h2 else esp32_c6;

pub inline fn read_word(address: usize) u32 {
    const register: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(address);
    return register.read();
}

pub inline fn hop_ended() bool {
    return values.hop_end.has_ended(read_word(values.hop_end.address));
}

/// The MAC block whose delay registers `bt_bb_v2_init_cmplx` programs.
pub const mac = if (is_h2) microzig.chip.peripherals.IEEE802154_MAC else microzig.chip.peripherals.IEEE802154;

test "coex chip values: scheme timer 4 counts 5000 us in crystal / 50 ticks" {
    for ([_]Values{ esp32_c6, esp32_h2 }, [_]u32{ 40, 32 }) |chip, crystal_mhz| {
        try std.testing.expectEqual(5000 * crystal_mhz / 50, chip.timer4_settings & 0xffffff);
        try std.testing.expectEqual(0x2f, chip.timer4_settings >> 24);
        // COEX_LP_CLK_CONF: XTAL selected, divider 50 - 1.
        try std.testing.expectEqual((49 << 4) | (1 << 2), chip.arbiter_clock);
    }
    try std.testing.expectEqual(0x600af440, esp32_c6.timer(4));
    try std.testing.expectEqual(0x600ad440, esp32_h2.timer(4));
}

test "coex chip values: the hop check accepts only an ended hop" {
    try std.testing.expect(!esp32_c6.hop_end.has_ended(0));
    try std.testing.expect(!esp32_c6.hop_end.has_ended(~@as(u32, 1 << 8)));
    try std.testing.expect(esp32_c6.hop_end.has_ended(1 << 8));
    try std.testing.expect(esp32_h2.hop_end.has_ended(~@as(u32, 1 << 15)));
    try std.testing.expect(!esp32_h2.hop_end.has_ended(1 << 15));
}

test "coex chip values: closing the H2 hop reports a hop that the vendor could not end" {
    const Phy = struct {
        /// Reads of a busy hop before it ends by itself.
        busy: u32,
        reset_ends_hop: bool = true,
        resets: u32 = 0,

        pub fn wait_hop_done(self: *@This()) void {
            // phy_wait_freq_set_busy gives up after 1000 units.
            for (0..1000) |_| {
                if (self.busy == 0) return;
                self.busy -= 1;
            }
            self.resets += 1;
            if (self.reset_ends_hop) self.busy = 0;
        }

        pub fn read_hop(self: *@This()) u32 {
            return if (self.busy == 0) 0 else esp32_h2.hop_end.mask;
        }
    };
    var ended: Phy = .{ .busy = 0 };
    try std.testing.expect(esp32_h2.close_hop(&ended));
    var busy: Phy = .{ .busy = 999 };
    try std.testing.expect(esp32_h2.close_hop(&busy) and busy.resets == 0);
    var stuck: Phy = .{ .busy = std.math.maxInt(u32) };
    try std.testing.expect(esp32_h2.close_hop(&stuck) and stuck.resets == 1);
    var dead: Phy = .{ .busy = std.math.maxInt(u32), .reset_ends_hop = false };
    try std.testing.expect(!esp32_h2.close_hop(&dead) and dead.resets == 1);
}

test "coex chip values: baseband timing accepts both BLE delays and no other chip's" {
    inline for (.{ esp32_c6, esp32_h2 }, .{ esp32_h2, esp32_c6 }) |chip, other| {
        for (0..2) |ble| {
            try std.testing.expect(chip.btbb_timing_valid(chip.btbb_timing(ble)));
            // The bits outside the delay fields are not part of the proof.
            try std.testing.expect(chip.btbb_timing_valid(chip.btbb_timing(ble) | ~@as(u32, Values.timing_mask)));
            try std.testing.expect(!chip.btbb_timing_valid(other.btbb_timing(ble)));
        }
        for ([_]Proof{chip.btbb_field} ++ chip.btbb_words) |proof| {
            try std.testing.expectEqual(0, proof.expected & ~proof.mask);
        }
    }
}

test "coex chip values: K's budget follows the slowest admitted CPU clock" {
    try std.testing.expectEqual(40, esp32_c6.k_budget_us);
    try std.testing.expectEqual(112, esp32_h2.k_budget_us);
}
