//! LSI bounds from CH32V203 DS V2.7 Table 4-14. For V208/V30x the
//! design uses the D6 bounds and the RM §3.4.10 nominal frequency.
pub const minimum_hz = 25_000;
pub const maximum_hz = if (@import("variant").chip == .v203_d8) 45_000 else 60_000;
pub const typical_hz = switch (@import("variant").chip) {
    .v203_d6 => 39_000,
    .v203_d8 => 32_000,
    else => 40_000,
};
