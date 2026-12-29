//! The secret qualification record (docs/design/esp-ecc-blinding.md, Record and lookup): at most
//! one entry per `(chip, optimize, policy)`, each from one passing run of that policy's
//! qualification image on the board named in its comment, with that board's revision and
//! `EFUSE_ECC_FORCE_CONST_TIME` state. Secret service is bound without an entry, at the no-entry
//! cost (`ecc_binding.no_entry_cost`); an entry gives the cost and the record status. `build.zig`
//! imports it to pass the key's candidates to the image; the firmware never imports it. Its
//! `test` step runs the tests below, which check the record's rules and look entries up as the
//! build and the provider do, on test-local entries of the same shape.
const std = @import("std");
const ecc_binding = @import("ecc_binding.zig");

pub const entries = [_]ecc_binding.SecretEntry{
    // One entry for each passing qualification, after a comment that names its board.
    // ESP32-H2-Zero, ESP32-H2 v1.2, ECC_FORCE_CONST_TIME not burned: `secure_only` qualifies.
    .{ .chip = .esp32_h2, .optimize = .small, .policy = .secure_only, .revision = 102, .force_const_time = false, .secret_max_us = 192_396 },
    // The same board: `blinded_secure` qualifies.
    .{ .chip = .esp32_h2, .optimize = .small, .policy = .blinded_secure, .revision = 102, .force_const_time = false, .secret_max_us = 219_208 },
    // XIAO ESP32-C6, ESP32-C6 v0.1: `blinded` qualifies.
    .{ .chip = .esp32_c6, .optimize = .small, .policy = .blinded, .revision = 1, .force_const_time = false, .secret_max_us = 234_129 },
};

const testing = std.testing;

test "the secret record keeps its own rules" {
    try testing.expectEqual(null, ecc_binding.record_error(&.{}, &entries));
}

test "a key without an entry has no candidate, so its board logs no record" {
    var buf: [3]ecc_binding.SecretEntry = undefined;
    for ([_]ecc_binding.Key{ .{ .chip = .esp32_h2, .optimize = .small }, .{ .chip = .esp32_c6, .optimize = .small } }) |key| {
        const candidates = candidates_of(&.{}, key, &buf);
        try testing.expectEqual(0, candidates.len);
        try testing.expect(!ecc_binding.select(candidates, null, .blinded, .{ .chip = key.chip, .revision = 102, .force_const_time = false }).qualified);
    }
}

/// Test-local entries, in the record's shape: an ESP32-H2 v1.2 `secure_only` entry without the
/// eFuse burned and an ESP32-C6 v0.1 `blinded` entry. Their costs are test values, not measured.
const test_entries = [_]ecc_binding.SecretEntry{
    .{ .chip = .esp32_h2, .optimize = .small, .policy = .secure_only, .revision = 102, .force_const_time = false, .secret_max_us = 190_000 },
    .{ .chip = .esp32_c6, .optimize = .small, .policy = .blinded, .revision = 1, .force_const_time = false, .secret_max_us = 230_000 },
};

test "the test entries keep the record's rules" {
    try testing.expectEqual(null, ecc_binding.record_error(&.{}, &test_entries));
}

/// The candidates `build.zig` passes for `key` from `record`, one per policy, as the provider
/// receives them.
fn candidates_of(record: []const ecc_binding.SecretEntry, key: ecc_binding.Key, buf: *[3]ecc_binding.SecretEntry) []const ecc_binding.SecretEntry {
    var n: usize = 0;
    for ([_]ecc_binding.Policy{ .blinded, .blinded_secure, .secure_only }) |policy| {
        if (ecc_binding.candidate(record, key, policy)) |entry| {
            buf[n] = entry;
            n += 1;
        }
    }
    return buf[0..n];
}

test "an ESP32-H2 v1.2 entry without the eFuse burned qualifies the default secure_only on a matching board" {
    const key: ecc_binding.Key = .{ .chip = .esp32_h2, .optimize = .small };
    const entry = ecc_binding.candidate(&test_entries, key, .secure_only).?;
    try testing.expectEqual(102, entry.revision);
    try testing.expect(!entry.force_const_time);
    try testing.expectEqual(190_000, entry.secret_max_us);
    // The test entries hold no H2 blinded or blinded_secure entry.
    try testing.expectEqual(null, ecc_binding.candidate(&test_entries, key, .blinded));
    try testing.expectEqual(null, ecc_binding.candidate(&test_entries, key, .blinded_secure));

    var buf: [3]ecc_binding.SecretEntry = undefined;
    const candidates = candidates_of(&test_entries, key, &buf);
    const board: ecc_binding.Board = .{ .chip = .esp32_h2, .revision = 102, .force_const_time = false };
    const selection = ecc_binding.select(candidates, null, .secure_only, board);
    try testing.expectEqual(.secure_only, selection.runs);
    try testing.expect(selection.qualified);
    try testing.expectEqual(190_000, selection.secret_max_us);
    // A burned eFuse or another revision is no record for that board.
    const burned = ecc_binding.select(candidates, null, .secure_only, .{ .chip = .esp32_h2, .revision = 102, .force_const_time = true });
    try testing.expect(!burned.qualified);
    try testing.expectEqual(ecc_binding.no_entry_cost, burned.secret_max_us);
    const later = ecc_binding.select(candidates, null, .secure_only, .{ .chip = .esp32_h2, .revision = 103, .force_const_time = false });
    try testing.expect(!later.qualified);
    // Below 1.2 the default resolves to blinded, which has no entry.
    const early = ecc_binding.select(candidates, null, .blinded, .{ .chip = .esp32_h2, .revision = 101, .force_const_time = false });
    try testing.expectEqual(.blinded, early.runs);
    try testing.expect(!early.qualified);
}

test "an ESP32-C6 v0.1 entry qualifies the default blinded on a matching board" {
    const key: ecc_binding.Key = .{ .chip = .esp32_c6, .optimize = .small };
    const entry = ecc_binding.candidate(&test_entries, key, .blinded).?;
    try testing.expectEqual(1, entry.revision);
    try testing.expect(!entry.force_const_time);
    try testing.expectEqual(230_000, entry.secret_max_us);

    var buf: [3]ecc_binding.SecretEntry = undefined;
    const candidates = candidates_of(&test_entries, key, &buf);
    try testing.expectEqual(1, candidates.len);
    const selection = ecc_binding.select(candidates, null, .blinded, .{ .chip = .esp32_c6, .revision = 1, .force_const_time = false });
    try testing.expectEqual(.blinded, selection.runs);
    try testing.expect(selection.qualified);
    try testing.expectEqual(230_000, selection.secret_max_us);
    // `none` runs blinded on the same entry.
    try testing.expect(ecc_binding.select(candidates, .none, .none, .{ .chip = .esp32_c6, .revision = 1, .force_const_time = false }).qualified);
    // Another revision, or another optimize mode, has no record.
    try testing.expect(!ecc_binding.select(candidates, null, .blinded, .{ .chip = .esp32_c6, .revision = 2, .force_const_time = false }).qualified);
    try testing.expectEqual(null, ecc_binding.candidate(&test_entries, .{ .chip = .esp32_c6, .optimize = .fast }, .blinded));
}
