//! The whole P-256 multiplication an ESP Thread image binds, computed from the qualification
//! record and the image's build key (docs/design/esp-openthread.md §9). The rule is the one
//! docs/design/nrf-cc310.md sets for the nRF Thread images, with three differences: the key
//! is the chip and the optimize mode; an entry holds a `secret` cost only once its key passed the
//! secret qualification of the blinded path (docs/design/esp-ecc-blinding.md, Qualification), and
//! never under Debug, a mode the constant-time gates do not cover; and an entry names the chip
//! revision it was measured on, which the image checks when it runs (`ecc_multiply.zig`), because
//! one build runs on every revision of its chip. `build.zig` imports this file and its `test`
//! step runs the tests below.
const std = @import("std");

pub const Chip = enum { esp32_c6, esp32_h2 };

/// The build inputs a whole multiplication's time depends on. The chip revision, the one input
/// a build cannot fix, is checked on the board.
pub const Key = struct {
    chip: Chip,
    optimize: std.builtin.OptimizeMode,
};

/// What one run measured under exactly its key, on one chip revision: `public_max_us` is the
/// largest hold of a `public` request with its software retry, in microseconds, so never zero.
/// `secret_max_us` is null unless the key's secret qualification passed, and is then its `qualify
/// secret` line's `secret_max_us`: the largest secret `mbedtls_ecp_mul` that qualification
/// measured on the blinded path, alone or as a hold with its software retry. It does not cover a
/// secret muladd term, whose fault retry is the whole muladd in software (`ecp_provider.c`
/// `dispatch_muladd`) and whose hold no run has measured (docs/design/esp-ecc-blinding.md, Timing
/// budget).
/// `revision` is the eFuse wafer version of the chip the run was on, as ESP-IDF numbers it,
/// major * 100 + minor (`efuse_hal_chip_revision`). The KAT image prints both, in its
/// `public_max_us` and `build_key` lines.
pub const Entry = struct {
    chip: Chip,
    optimize: std.builtin.OptimizeMode,
    revision: u16,
    public_max_us: u32,
    secret_max_us: ?u32 = null,
};

pub const Binding = struct {
    secret_max_us: ?u32 = null,
    public_max_us: ?u32 = null,
    /// The only chip revision the image's whole multiplication serves; null serves every one.
    revision: ?u16 = null,

    pub fn holds_mode(self: Binding) bool {
        return self.secret_max_us != null or self.public_max_us != null;
    }
};

/// A cost no admission could accept. The KAT image binds both modes at it, on every revision:
/// `public` to measure the accelerator, `secret` so that its counted passes see every secret
/// request reach `run` and its comparison can route them the way main's hook did.
pub const test_cost = std.math.maxInt(u32);

/// The KAT image's binding, whatever the record holds.
pub const kat_binding: Binding = .{ .secret_max_us = test_cost, .public_max_us = test_cost };

pub fn bind(record: []const Entry, key: Key) Binding {
    for (record) |entry| {
        if (entry.chip == key.chip and entry.optimize == key.optimize)
            return .{ .secret_max_us = entry.secret_max_us, .public_max_us = entry.public_max_us, .revision = entry.revision };
    }
    return .{};
}

/// Why a record breaks its own rules, or null: at most one entry per build key, since a build
/// binds one, no zero cost, and no secret cost under Debug.
pub fn record_error(record: []const Entry) ?[]const u8 {
    for (record, 0..) |entry, i| {
        if (entry.public_max_us == 0 or entry.secret_max_us == 0) return "a recorded whole-multiplication cost is a measured maximum, never zero";
        if (entry.secret_max_us != null and entry.optimize == .debug)
            return "a Debug build binds no secret cost: the constant-time gates cover release modes only";
        for (record[i + 1 ..]) |other| {
            if (entry.chip == other.chip and entry.optimize == other.optimize)
                return "the qualification record holds two entries for one build key";
        }
    }
    return null;
}

/// Panics at configure time on a record that breaks its own rules.
pub fn check_record(record: []const Entry) void {
    if (record_error(record)) |message| @panic(message);
}

const testing = std.testing;
const empty: Binding = .{};
const all_optimize = std.enums.values(std.builtin.OptimizeMode);
const all_chips = std.enums.values(Chip);

test "an empty record binds nothing" {
    try testing.expectEqual(null, record_error(&.{}));
    for (all_chips) |chip| for (all_optimize) |optimize| {
        try testing.expectEqual(empty, bind(&.{}, .{ .chip = chip, .optimize = optimize }));
        try testing.expect(!bind(&.{}, .{ .chip = chip, .optimize = optimize }).holds_mode());
    };
}

test "an entry binds public requests only, under its own chip and optimize mode, on its revision" {
    const record = [_]Entry{.{ .chip = .esp32_h2, .optimize = .small, .revision = 102, .public_max_us = 21_000 }};
    try testing.expectEqual(null, record_error(&record));
    for (all_chips) |chip| for (all_optimize) |optimize| {
        const got = bind(&record, .{ .chip = chip, .optimize = optimize });
        if (chip == .esp32_h2 and optimize == .small) {
            try testing.expectEqual(Binding{ .public_max_us = 21_000, .revision = 102 }, got);
            try testing.expectEqual(null, got.secret_max_us);
        } else {
            try testing.expectEqual(empty, got);
        }
    };
}

test "an entry without a secret cost binds no secret requests" {
    var record: [all_chips.len * all_optimize.len]Entry = undefined;
    var i: usize = 0;
    for (all_chips) |chip| for (all_optimize) |optimize| {
        record[i] = .{ .chip = chip, .optimize = optimize, .revision = 0, .public_max_us = 1 };
        i += 1;
    };
    try testing.expectEqual(null, record_error(&record));
    for (all_chips) |chip| for (all_optimize) |optimize| {
        try testing.expectEqual(Binding{ .public_max_us = 1, .revision = 0 }, bind(&record, .{ .chip = chip, .optimize = optimize }));
    };
}

test "an entry with a secret cost binds both modes on its revision" {
    const record = [_]Entry{.{ .chip = .esp32_c6, .optimize = .small, .revision = 1, .public_max_us = 320_000, .secret_max_us = 40_000 }};
    try testing.expectEqual(null, record_error(&record));
    for (all_chips) |chip| for (all_optimize) |optimize| {
        const got = bind(&record, .{ .chip = chip, .optimize = optimize });
        if (chip == .esp32_c6 and optimize == .small) {
            try testing.expectEqual(Binding{ .secret_max_us = 40_000, .public_max_us = 320_000, .revision = 1 }, got);
        } else {
            try testing.expectEqual(empty, got);
        }
    };
}

test "a secret cost of zero or under Debug is refused" {
    try testing.expect(record_error(&.{.{ .chip = .esp32_h2, .optimize = .small, .revision = 102, .public_max_us = 5, .secret_max_us = 0 }}) != null);
    try testing.expect(record_error(&.{.{ .chip = .esp32_h2, .optimize = .debug, .revision = 102, .public_max_us = 5, .secret_max_us = 9 }}) != null);
    // Debug may still bind the public mode, which makes no constant-time claim.
    try testing.expectEqual(null, record_error(&.{.{ .chip = .esp32_h2, .optimize = .debug, .revision = 102, .public_max_us = 5 }}));
    for ([_]std.builtin.OptimizeMode{ .small, .fast, .safe }) |optimize|
        try testing.expectEqual(null, record_error(&.{.{ .chip = .esp32_h2, .optimize = optimize, .revision = 102, .public_max_us = 5, .secret_max_us = 9 }}));
}

test "the KAT image binds both modes at the test cost on every revision" {
    try testing.expectEqual(Binding{ .secret_max_us = test_cost, .public_max_us = test_cost }, kat_binding);
    try testing.expectEqual(null, kat_binding.revision);
    try testing.expect(kat_binding.holds_mode());
}

test "a record with a zero cost or a repeated key is refused" {
    try testing.expect(record_error(&.{.{ .chip = .esp32_c6, .optimize = .small, .revision = 1, .public_max_us = 0 }}) != null);
    // A build binds one entry, so a second revision of the same key is refused too.
    try testing.expect(record_error(&.{
        .{ .chip = .esp32_c6, .optimize = .small, .revision = 1, .public_max_us = 5 },
        .{ .chip = .esp32_c6, .optimize = .small, .revision = 2, .public_max_us = 6 },
    }) != null);
    try testing.expectEqual(null, record_error(&.{
        .{ .chip = .esp32_c6, .optimize = .small, .revision = 1, .public_max_us = 5 },
        .{ .chip = .esp32_h2, .optimize = .small, .revision = 102, .public_max_us = 6 },
    }));
}
