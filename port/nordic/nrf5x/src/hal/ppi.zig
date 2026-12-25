//! nRF52840 PPI (Product Specification v1.11, §6.16).
const std = @import("std");
const microzig = @import("microzig");
const compatibility = @import("compatibility.zig");
const ble_enabled = microzig.options.hal.ble;
const reset = if (@import("builtin").is_test and ble_enabled) Fake.reset_chip else @import("radio/ble.zig").reset;
const reserved_channels = reserved_by(ble_enabled, microzig.options.hal.ieee802154);
const Regs = microzig.chip.types.peripherals.PPI;

/// BLE: 17–31, nrfxlib v3.4.2 sdc_soc.h SDC_PPI_CHANNELS_USED_MASK for nRF52. The IEEE 802.15.4
/// driver uses 17–19, or 14–16 beside BLE (README, PPI).
fn reserved_by(ble: bool, ieee802154: bool) u32 {
    if (ble) return if (ieee802154) 0xffff_c000 else 0xfffe_0000;
    return if (ieee802154) 0x000e_0000 else 0;
}

fn regs() *volatile Regs {
    if (compatibility.chip != .nrf52840) compatibility.unsupported_chip("PPI");
    return microzig.chip.peripherals.PPI;
}

fn permits(channels: u32) bool {
    if (ble_enabled and channels & reserved_channels != 0) {
        reset();
        return false;
    }
    return true;
}

/// The endpoint registers have 32 bits, also in host tests.
fn address(endpoint: *volatile anyopaque) u32 {
    return @truncate(@intFromPtr(endpoint));
}

pub const Channel = enum(u5) {
    // The primary event/task pair is wired in hardware (PS §6.16.1, Table 2).
    timer0_compare0_radio_txen = 20,
    timer0_compare0_radio_rxen = 21,
    timer0_compare1_radio_disable = 22,
    radio_bcmatch_aar_start = 23,
    radio_ready_ccm_ksgen = 24,
    radio_address_ccm_crypt = 25,
    radio_address_timer0_capture1 = 26,
    radio_end_timer0_capture2 = 27,
    rtc0_compare0_radio_txen = 28,
    rtc0_compare0_radio_rxen = 29,
    rtc0_compare0_timer0_clear = 30,
    rtc0_compare0_timer0_start = 31,
    _, // 0–19 are programmable.

    /// The channel belongs to the radio stack of this image. A driver that takes a channel as a
    /// comptime option rejects it with this; in a BLE image, using one resets the chip.
    pub fn is_reserved(channel: Channel) bool {
        return reserved_channels >> @backingInt(channel) & 1 != 0;
    }

    pub fn mask(channel: Channel) u32 {
        const bits = @as(u32, 1) << @backingInt(channel);
        return if (permits(bits)) bits else 0;
    }

    pub fn enabled(channel: Channel) bool {
        const bit = channel.mask();
        return bit != 0 and regs().CHEN.raw & bit != 0;
    }

    pub fn enable(channel: Channel) void {
        const bit = channel.mask();
        if (bit != 0) regs().CHENSET.write_raw(bit);
    }

    pub fn disable(channel: Channel) void {
        const bit = channel.mask();
        if (bit != 0) regs().CHENCLR.write_raw(bit);
    }

    /// Program a disabled channel using addresses of generated event and task
    /// registers. Keep any group enable tasks for the channel quiescent during
    /// configuration. A null fork removes the second task.
    pub fn connect(
        channel: Channel,
        event: *volatile anyopaque,
        task: *volatile anyopaque,
        fork: ?*volatile anyopaque,
    ) error{FixedChannel}!void {
        if (channel.mask() == 0) return;
        const r = regs();
        const i = @backingInt(channel);
        if (i >= r.CH.len) return error.FixedChannel;

        r.CH[i].EEP.write(.{ .EEP = address(event) });
        r.CH[i].TEP.write(.{ .TEP = address(task) });
        channel.write_fork(fork);
    }

    /// Set or remove the second task of a disabled programmable or fixed channel.
    pub fn set_fork(channel: Channel, task: ?*volatile anyopaque) void {
        if (channel.mask() == 0) return;
        channel.write_fork(task);
    }

    fn write_fork(channel: Channel, task: ?*volatile anyopaque) void {
        regs().FORK[@backingInt(channel)].TEP.write(.{ .TEP = if (task) |t| address(t) else 0 });
    }
};

pub const Group = enum(u3) {
    group0,
    group1,
    group2,
    group3,
    group4,
    group5,

    /// Replace group membership without changing channel enable bits.
    pub fn set_channels(group: Group, channels: u32) void {
        if (!permits(channels)) return;
        regs().CHG[@backingInt(group)].write_raw(channels);
    }

    pub fn enable(group: Group) void {
        regs().TASKS_CHG[@backingInt(group)].EN.write_raw(1);
    }

    pub fn disable(group: Group) void {
        regs().TASKS_CHG[@backingInt(group)].DIS.write_raw(1);
    }

    pub fn enable_endpoint(group: Group) *volatile anyopaque {
        return &regs().TASKS_CHG[@backingInt(group)].EN;
    }

    pub fn disable_endpoint(group: Group) *volatile anyopaque {
        return &regs().TASKS_CHG[@backingInt(group)].DIS;
    }
};

const Fake = struct {
    var resets: usize = 0;

    fn reset_chip() void {
        resets += 1;
    }
};

test "ppi: the channels reserved in each kind of image" {
    // The table in the README, PPI.
    try std.testing.expectEqual(0, reserved_by(false, false));
    try std.testing.expectEqual(0b111 << 17, reserved_by(false, true));
    try std.testing.expectEqual(0x7fff << 17, reserved_by(true, false));
    try std.testing.expectEqual(0x3_ffff << 14, reserved_by(true, true));
    if (!ble_enabled) return;
    for (0..32) |i| {
        const channel: Channel = @fromBackingInt(@as(u5, @intCast(i)));
        try std.testing.expectEqual(i >= 17, channel.is_reserved());
    }
}

test "ppi: public Channel operations reset for 17-31 in a BLE image" {
    if (!ble_enabled) return;
    const endpoint: *volatile anyopaque = @ptrFromInt(4);
    microzig.ppi = .{};
    for (17..32) |i| {
        Fake.resets = 0;
        const channel: Channel = @fromBackingInt(@as(u5, @intCast(i)));
        try std.testing.expectEqual(0, channel.mask());
        try std.testing.expectEqual(1, Fake.resets);
        try std.testing.expect(!channel.enabled());
        try std.testing.expectEqual(2, Fake.resets);
        channel.enable();
        try std.testing.expectEqual(3, Fake.resets);
        channel.disable();
        try std.testing.expectEqual(4, Fake.resets);
        try channel.connect(endpoint, endpoint, endpoint);
        try std.testing.expectEqual(5, Fake.resets);
        channel.set_fork(endpoint);
        try std.testing.expectEqual(6, Fake.resets);
        try std.testing.expectEqualDeep(Regs{}, microzig.ppi);
    }

    Fake.resets = 0;
    const allowed: Channel = @fromBackingInt(16);
    allowed.enable();
    allowed.disable();
    try allowed.connect(endpoint, endpoint, endpoint);
    try std.testing.expectEqual(0, Fake.resets);
    try std.testing.expectEqual(1 << 16, microzig.ppi.CHENSET.raw);
    try std.testing.expectEqual(1 << 16, microzig.ppi.CHENCLR.raw);
}

test "ppi: public Group.set_channels resets for masks touching 17-31" {
    if (!ble_enabled) return;
    Fake.resets = 0;
    Group.group0.set_channels(0x1ffff);
    try std.testing.expectEqual(0, Fake.resets);
    for (17..32) |i| {
        Group.group0.set_channels((@as(u32, 1) << @intCast(i)) | 1);
        try std.testing.expectEqual(i - 16, Fake.resets);
        try std.testing.expectEqual(0x1ffff, microzig.ppi.CHG[0].raw);
    }
}
