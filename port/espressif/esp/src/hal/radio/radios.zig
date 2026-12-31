//! Build-time selection of the PHY clients in an ESP radio image.
//! Coexistence requires an ESP32-C6 target, or an ESP32-H2 target for the
//! Bluetooth LE and IEEE 802.15.4 pair.
pub const Radios = @TypeOf(default);

const builtin = @import("builtin");
const std = @import("std");

/// Use the same compile-time selection in shared code that also builds for H2.
pub const host_pair_fixture = builtin.is_test and blk: {
    const microzig = @import("microzig");
    break :blk @hasDecl(microzig, "pair_lifecycle_fixture") and microzig.pair_lifecycle_fixture;
};
pub const ieee802154_coex_selected = if (builtin.is_test) host_pair_fixture else blk: {
    const microzig = @import("microzig");
    break :blk @hasDecl(microzig, "hal") and
        @hasDecl(microzig.hal, "ieee802154_coex_layout") and
        microzig.hal.ieee802154_coex_layout and
        microzig.options.hal.radio.radios.ieee802154_coexistence();
};

/// Every C6 image that selects both Wi-Fi and the portable MAC compiles the
/// association pause. wifi_connect_pause chooses its duration.
pub const association_pause_selected = !builtin.is_test and ieee802154_coex_selected and
    pauses_association(@import("microzig").options.hal.radio.radios);

pub fn pauses_association(comptime radios: Radios) bool {
    return radios.wifi and radios.ieee802154_coexistence();
}

/// Wi-Fi is the default PHY client. An image can instead select BLE or
/// IEEE 802.15.4, or opt into a supported coexistence set.
pub const default: packed struct(u3) {
    wifi: bool = true,
    ble: bool = false,
    ieee802154: bool = false,

    fn count(self: @This()) u2 {
        return @popCount(@as(u3, @bitCast(self)));
    }

    pub fn coexistence(self: @This()) bool {
        return self.count() > 1;
    }

    pub fn validate(comptime self: @This()) void {
        if (comptime self.count() == 0) @compileError("hal.radio.radios requires one selected radio");
        if (comptime !self.coexistence()) return;
        if (comptime builtin.os.tag == .freestanding) {
            const microzig = @import("microzig");
            if (std.mem.eql(u8, microzig.config.chip_name, "ESP32-H2")) {
                if (!self.supported_on_h2())
                    @compileError("radio coexistence on ESP32-H2 requires exactly Bluetooth LE and IEEE 802.15.4");
            } else if (!std.mem.eql(u8, microzig.config.chip_name, "ESP32-C6"))
                @compileError("radio coexistence requires ESP32-C6 or ESP32-H2");
            const hal = microzig.hal;
            if (self.ieee802154 and
                (!@hasDecl(hal, "ieee802154_coex_layout") or !hal.ieee802154_coex_layout))
                @compileError("select the portable IEEE 802.15.4 coexistence target");
        }
        inline for (supported_coex_sets) |supported| {
            if (@as(u3, @bitCast(self)) == @as(u3, @bitCast(supported))) return;
        }
        @compileError("unsupported hal.radio.radios coexistence selection");
    }

    /// The H2 has no Wi-Fi, so its one coexistence set is the BLE pair.
    fn supported_on_h2(self: @This()) bool {
        return self.ble and self.ieee802154 and !self.wifi;
    }

    pub fn ieee802154_coexistence(self: @This()) bool {
        return self.ieee802154 and self.coexistence();
    }
} = .{};

// See the C6 workload profile in docs/design/esp-ieee802154-coex.md.
pub const supported_coex_sets: []const Radios = &.{
    .{ .wifi = true, .ble = true },
    .{ .wifi = true, .ieee802154 = true },
    .{ .wifi = false, .ble = true, .ieee802154 = true },
    .{ .wifi = true, .ble = true, .ieee802154 = true },
};

test "each single radio is accepted and Wi-Fi is the default" {
    const expect = std.testing.expect;
    try expect((Radios{}).wifi);
    inline for (.{ Radios{}, Radios{ .wifi = false, .ble = true }, Radios{ .wifi = false, .ieee802154 = true } }) |selection| {
        selection.validate();
        try expect(!selection.coexistence());
        try expect(!selection.ieee802154_coexistence());
    }
}

test "association_pause/selected_in_every_wifi_image" {
    inline for (supported_coex_sets) |selection| {
        try std.testing.expectEqual(selection.wifi and selection.ieee802154, pauses_association(selection));
    }
    try std.testing.expect(!pauses_association(.{}));
    try std.testing.expect(!pauses_association(.{ .wifi = false, .ieee802154 = true }));
}

test "each C6 pair and the triple are accepted" {
    const expect = std.testing.expect;
    inline for (.{
        Radios{ .ble = true },
        Radios{ .ieee802154 = true },
        Radios{ .wifi = false, .ble = true, .ieee802154 = true },
        Radios{ .ble = true, .ieee802154 = true },
    }) |selection| {
        comptime selection.validate();
        try expect(selection.coexistence());
        try expect(selection.ieee802154_coexistence() == selection.ieee802154);
    }
}

test "the H2 accepts only the Bluetooth LE and IEEE 802.15.4 set" {
    var accepted: u32 = 0;
    inline for (supported_coex_sets) |selection| {
        try std.testing.expectEqual(!selection.wifi, selection.supported_on_h2());
        accepted += @intFromBool(selection.supported_on_h2());
    }
    try std.testing.expectEqual(1, accepted);
}
