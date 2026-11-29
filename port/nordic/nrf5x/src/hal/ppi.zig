//! nRF52840 PPI (Product Specification v1.11, §6.16).
const std = @import("std");
const microzig = @import("microzig");
const compatibility = @import("compatibility.zig");
const ble_enabled = !@import("builtin").is_test and microzig.options.hal.ble;
const reset = @import("radio/ble.zig").reset;
// nrfxlib v3.4.2, sdc_soc.h, SDC_PPI_CHANNELS_USED_MASK for nRF52.
const reserved_channels: u32 = 0xfffe_0000;
const Regs = microzig.chip.types.peripherals.PPI;

fn regs() *volatile Regs {
    if (compatibility.chip != .nrf52840) compatibility.unsupported_chip("PPI");
    return microzig.chip.peripherals.PPI;
}

fn refuse_reserved(comptime ble: bool, channels: u32, comptime on_refusal: anytype) void {
    if (ble and channels & reserved_channels != 0) on_refusal();
}

fn checked_channel_mask(comptime ble: bool, channel: Channel, comptime on_refusal: anytype) u32 {
    const channels = @as(u32, 1) << @backingInt(channel);
    refuse_reserved(ble, channels, on_refusal);
    return channels;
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

    pub fn mask(channel: Channel) u32 {
        return checked_channel_mask(ble_enabled, channel, reset);
    }

    pub fn enabled(channel: Channel) bool {
        const bit = channel.mask();
        return regs().CHEN.raw & bit != 0;
    }

    pub fn enable(channel: Channel) void {
        regs().CHENSET.write_raw(channel.mask());
    }

    pub fn disable(channel: Channel) void {
        regs().CHENCLR.write_raw(channel.mask());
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
        _ = channel.mask();
        const r = regs();
        const i = @backingInt(channel);
        if (i >= r.CH.len) return error.FixedChannel;

        r.CH[i].EEP.write(.{ .EEP = @intFromPtr(event) });
        r.CH[i].TEP.write(.{ .TEP = @intFromPtr(task) });
        channel.set_fork(fork);
    }

    /// Set or remove the second task of a disabled programmable or fixed channel.
    pub fn set_fork(channel: Channel, task: ?*volatile anyopaque) void {
        _ = channel.mask();
        regs().FORK[@backingInt(channel)].TEP.write(.{ .TEP = if (task) |t| @intFromPtr(t) else 0 });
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
        refuse_reserved(ble_enabled, channels, reset);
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

test "ppi: channels 17-31 are refused in a BLE image" {
    const Fake = struct {
        var resets: usize = 0;

        fn reset_chip() void {
            resets += 1;
        }
    };

    for (0..32) |i| {
        Fake.resets = 0;
        const channel: Channel = @fromBackingInt(@as(u5, @intCast(i)));
        const mask = checked_channel_mask(false, channel, Fake.reset_chip);
        try std.testing.expectEqual(@as(u32, 1) << @as(u5, @intCast(i)), mask);
        try std.testing.expectEqual(0, Fake.resets);
        try std.testing.expectEqual(mask, checked_channel_mask(true, channel, Fake.reset_chip));
        try std.testing.expectEqual(@intFromBool(i >= 17), Fake.resets);
    }
}

test "ppi: group masks touching 17-31 are refused" {
    const Fake = struct {
        var resets: usize = 0;

        fn reset_chip() void {
            resets += 1;
        }
    };

    refuse_reserved(true, 0, Fake.reset_chip);
    refuse_reserved(true, 0x1ffff, Fake.reset_chip);
    refuse_reserved(false, 0xffff_ffff, Fake.reset_chip);
    try std.testing.expectEqual(0, Fake.resets);

    for (17..32) |i| {
        Fake.resets = 0;
        refuse_reserved(true, (@as(u32, 1) << @as(u5, @intCast(i))) | 1, Fake.reset_chip);
        try std.testing.expectEqual(1, Fake.resets);
    }
}
