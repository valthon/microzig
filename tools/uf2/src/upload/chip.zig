//! The chips whose loaders the uploader knows.

const std = @import("std");
const FamilyId = @import("uf2").FamilyId;

pub const Chip = enum {
    rp2040,
    rp2350,
    nrf52833,
    nrf52840,
    samd21,
    samd51,
    ch32v203,

    /// The chip that a loader's `Board-ID` names, if it is known.
    pub fn from_board_id(board_id: []const u8) ?Chip {
        // The boot ROM of the RP2040 does not name the chip.
        if (std.mem.eql(u8, board_id, "RPI-RP2")) return .rp2040;
        inline for (comptime std.enums.values(Chip)) |chip|
            if (chip != .rp2040 and std.ascii.findIgnoreCase(board_id, @tagName(chip)) != null) return chip;
        return null;
    }

    /// Whether the chip's loader takes blocks of this family.
    pub fn takes(chip: Chip, family: FamilyId) bool {
        return switch (chip) {
            .rp2040 => family == .RP2040,
            .rp2350 => switch (family) {
                .RP2XXX_ABSOLUTE, .RP2XXX_DATA, .RP2350_ARM_S, .RP2350_RISCV, .RP2350_ARM_NS => true,
                else => false,
            },
            .nrf52833 => family == .NRF52833,
            .nrf52840 => family == .NRF52840,
            .samd21 => family == .SAMD21,
            .samd51 => family == .SAMD51,
            .ch32v203 => family == .CH32V,
        };
    }
};

test "the chip that a Board-ID names" {
    const chips = [_]struct { []const u8, ?Chip }{
        .{ "RPI-RP2", .rp2040 },
        .{ "RP2350", .rp2350 },
        .{ "nRF52840-SeeedXiao-v1", .nrf52840 },
        .{ "SAMD21G18A-CPlay-v0", .samd21 },
        .{ "CH32V203G6-QTPy", .ch32v203 },
        .{ "ESP32S3-Feather", null },
        .{ "", null },
    };
    for (chips) |entry| try std.testing.expectEqual(entry[1], Chip.from_board_id(entry[0]));
}

test "each chip takes its own family" {
    const chips = [_]Chip{ .rp2040, .rp2350, .nrf52840, .samd21, .ch32v203 };
    const families = [_]FamilyId{ .RP2040, .RP2350_ARM_S, .NRF52840, .SAMD21, .CH32V };
    for (chips, 0..) |chip, i|
        for (families, 0..) |family, j|
            try std.testing.expectEqual(i == j, chip.takes(family));

    try std.testing.expect(Chip.rp2350.takes(.RP2350_RISCV));
    try std.testing.expect(!Chip.rp2350.takes(@fromBackingInt(0x12345678)));
    // Another chip whose name begins the same.
    try std.testing.expect(!Chip.nrf52840.takes(.NRF52));
}
