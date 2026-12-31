//! The whole P-256 multiplication an ESP Thread image binds, computed from the qualification
//! record and the image's build key (docs/design/esp-openthread.md §9), and the secret entry the
//! image's OpenThread provider selects at start (docs/design/esp-ecc-blinding.md, Record and
//! lookup). The rule for `public` requests is the one docs/design/nrf-cc310.md sets for the nRF
//! Thread images, with two differences: the key is the chip and the optimize mode, and an entry
//! names the chip revision it was measured on, which the image checks when it runs
//! (`ecc_multiply.zig`), because one build runs on every revision of its chip. Secret service is
//! bound on every key but Debug, with or without a secret entry: a secret entry gives the cost and
//! the record status of one `(chip, optimize, policy)` on one revision and eFuse state, and only
//! a passing secret qualification makes one. `build.zig` imports this file to bind and to pass
//! the key's candidate secret entries as build options; the provider imports it to select one on
//! the board, so both apply one tested rule. Its `test` step runs the tests below.
const std = @import("std");

pub const Chip = enum { esp32_c6, esp32_h2 };

/// The secret P-256 policy, as `hal.ecc.SecretPolicy` names its values
/// (docs/design/esp-ecc-blinding.md, Secret policy). This file builds for the host as well as the
/// firmware, so it has its own copy of the enum, converted by tag name.
pub const Policy = enum { blinded, blinded_secure, secure_only, none };

/// The build inputs a whole multiplication's time depends on. The chip revision, the one input
/// a build cannot fix, is checked on the board.
pub const Key = struct {
    chip: Chip,
    optimize: std.builtin.OptimizeMode,
};

/// What one run measured under exactly its key, on one chip revision: `public_max_us` is the
/// largest hold of a `public` request with its software retry, in microseconds, so never zero.
/// `revision` is the eFuse wafer version of the chip the run was on, as ESP-IDF numbers it,
/// major * 100 + minor (`efuse_hal_chip_revision`). The KAT image prints both, in its
/// `public_max_us` and `build_key` lines.
pub const Entry = struct {
    chip: Chip,
    optimize: std.builtin.OptimizeMode,
    revision: u16,
    public_max_us: u32,
};

/// One passing secret qualification of `policy` under `{chip, optimize}`, on a board of
/// `revision` whose `EFUSE_ECC_FORCE_CONST_TIME` state was `force_const_time` (false on the C6,
/// which has no such eFuse). `secret_max_us` is the qualification's `qualify secret` line's: the
/// largest secret `mbedtls_ecp_mul` it measured on that policy's path, alone or as a hold with its
/// software retry, so never zero. It does not cover a secret muladd term, whose fault retry is the
/// whole muladd in software (`ecp_provider.c` `dispatch_muladd`) and whose hold no run has
/// measured (docs/design/esp-ecc-blinding.md, Timing budget). The lookup key is
/// `(chip, optimize, policy)`; the revision and eFuse state are facts of the board, compared at
/// start.
pub const SecretEntry = struct {
    chip: Chip,
    optimize: std.builtin.OptimizeMode,
    policy: Policy,
    revision: u16,
    force_const_time: bool,
    secret_max_us: u32,
};

pub const Binding = struct {
    public_max_us: ?u32 = null,
    /// The only chip revision the image's `public` requests serve; null serves every one.
    revision: ?u16 = null,
    /// Whether `secret` requests are bound; their cost is the provider's to set at start.
    secret: bool = false,

    pub fn holds_mode(self: Binding) bool {
        return self.secret or self.public_max_us != null;
    }
};

/// A cost no admission could accept. The KAT image binds both modes at it, on every revision:
/// `public` to measure the accelerator, `secret` so that its counted passes see every secret
/// request reach `run` and its comparison can route them the way main's hook did.
pub const test_cost = std.math.maxInt(u32);

/// The secret cost of a request whose `(chip, optimize, policy)` has no entry for this board, and
/// the cost before the provider's start (docs/design/esp-ecc-blinding.md, Cost without an
/// entry). `test_cost` is the design's recommendation, which David has not yet decided; this one
/// constant is where that decision lands.
pub const no_entry_cost: u32 = test_cost;

/// The KAT image's binding, whatever the record holds.
pub const kat_binding: Binding = .{ .public_max_us = test_cost, .secret = true };

/// The image's binding: the key's public entry, and secret service on every key but Debug, a mode
/// the constant-time gates do not cover (Gate G1 covers the release modes).
pub fn bind(record: []const Entry, key: Key) Binding {
    var binding: Binding = .{ .secret = key.optimize != .debug };
    for (record) |entry| {
        if (entry.chip == key.chip and entry.optimize == key.optimize) {
            binding.public_max_us = entry.public_max_us;
            binding.revision = entry.revision;
            break;
        }
    }
    return binding;
}

/// The key's secret entry for `policy`, which `build.zig` passes to the image, or null. Under
/// Debug there is none: `record_error` refuses a Debug entry.
pub fn candidate(record: []const SecretEntry, key: Key, policy: Policy) ?SecretEntry {
    for (record) |entry| {
        if (entry.chip == key.chip and entry.optimize == key.optimize and entry.policy == policy) return entry;
    }
    return null;
}

/// The board the provider starts on.
pub const Board = struct {
    chip: Chip,
    /// major * 100 + minor, as `Entry.revision`.
    revision: u16,
    force_const_time: bool,
};

/// The first revision of the ESP32-H2 with the ECC security mode (H2 TRM v1.2 §20.4.3).
pub const h2_security_mode_revision = 102;

/// The policy OpenThread runs (docs/design/esp-ecc-blinding.md, Per consumer): the image's,
/// `value`, the default's resolved value included, except `blinded` under `none`, and under an
/// explicit (`selected` non-null) `secure_only` or `blinded_secure` on an H2 before 1.2.
pub fn openthread_runs(selected: ?Policy, value: Policy, board: Board) Policy {
    if (value == .none) return .blinded;
    if (selected != null and (value == .secure_only or value == .blinded_secure) and
        board.chip == .esp32_h2 and board.revision < h2_security_mode_revision) return .blinded;
    return value;
}

/// Why the candidate of the policy OpenThread runs is not this board's entry.
pub const Mismatch = enum { revision, force_const_time };

/// What the provider sets at start.
pub const Selection = struct {
    /// The policy OpenThread runs.
    runs: Policy,
    secret_max_us: u32,
    /// Whether the triple run has a record entry for this board.
    qualified: bool,
    /// The candidate entry of `runs`, matching the board or not.
    entry: ?SecretEntry,
    /// Set when `entry` is not this board's.
    mismatch: ?Mismatch,
};

/// The secret cost and record status on `board`: the candidate entry of the policy OpenThread
/// runs where its chip, revision and eFuse state are the board's, and the no-entry cost with
/// `qualified = false` otherwise. An entry that differs from the board counts as none.
pub fn select(candidates: []const SecretEntry, selected: ?Policy, value: Policy, board: Board) Selection {
    const runs = openthread_runs(selected, value, board);
    var selection: Selection = .{ .runs = runs, .secret_max_us = no_entry_cost, .qualified = false, .entry = null, .mismatch = null };
    for (candidates) |entry| {
        if (entry.chip != board.chip or entry.policy != runs) continue;
        selection.entry = entry;
        if (entry.revision != board.revision) {
            selection.mismatch = .revision;
        } else if (entry.force_const_time != board.force_const_time) {
            selection.mismatch = .force_const_time;
        } else {
            selection.secret_max_us = entry.secret_max_us;
            selection.qualified = true;
        }
        break;
    }
    return selection;
}

/// A start line's level.
pub const Level = enum { info, warn };

pub const Line = struct { level: Level, text: []const u8 };

/// The longest start line, for the provider's buffer.
pub const line_max = 320;

/// The OpenThread provider's start line (docs/design/esp-ecc-blinding.md, Per consumer): the
/// policy selected (`selected` null for the default, whose value is `value`), the path run on the
/// board (`runs_as`: `selection.runs`, or its security-mode counterpart under a burned
/// `EFUSE_ECC_FORCE_CONST_TIME`), the chip and its revision, the record status and the cost, or
/// `cost unmeasured` without an entry. Info for `blinded` and for the default (`blinded` or
/// `secure_only`) whatever the status; a warning for an explicit `blinded_secure` or
/// `secure_only` unless qualified, for one OpenThread cannot run on this revision, and for
/// `none`, which OpenThread runs as `blinded`.
pub fn start_line(buf: *[line_max]u8, selected: ?Policy, value: Policy, runs_as: Policy, chip_name: []const u8, major: u8, minor: u8, selection: Selection) Line {
    var cost_buf: [32]u8 = undefined;
    const cost = if (selection.qualified)
        std.fmt.bufPrint(&cost_buf, "secret_max_us {d}", .{selection.secret_max_us}) catch unreachable
    else
        "cost unmeasured";
    const suffix: []const u8 = if (value == .none)
        "; none selected; OpenThread secret P-256 runs blinded"
    else if (runs_as == .secure_only)
        "; the engine receives the key; constant latency is its only timing protection"
    else
        "";
    const text = std.fmt.bufPrint(buf, "OpenThread secret P-256: policy {t}{s}, runs {t} on {s} v{d}.{d}, {s}, {s}{s}", .{
        value,                                                 if (selected == null) " (the default)" else "", runs_as, chip_name, major, minor,
        if (selection.qualified) "qualified" else "no record", cost,                                           suffix,
    }) catch unreachable;
    const quiet = selected == null or value == .blinded or (selection.qualified and selection.runs == value);
    return .{ .level = if (quiet) .info else .warn, .text = text };
}

/// The warning when the candidate entry of the policy OpenThread runs is not this board's, or
/// null (docs/design/esp-ecc-blinding.md, Failures name the revision).
pub fn mismatch_line(buf: *[line_max]u8, selection: Selection, board: Board) ?[]const u8 {
    const entry = selection.entry orelse return null;
    const mismatch = selection.mismatch orelse return null;
    return switch (mismatch) {
        .revision => std.fmt.bufPrint(buf, "OpenThread secret P-256 policy {t}: the record entry is for v{d}.{d} and this chip is v{d}.{d}: no record on this revision", .{
            entry.policy, entry.revision / 100, entry.revision % 100, board.revision / 100, board.revision % 100,
        }) catch unreachable,
        .force_const_time => std.fmt.bufPrint(buf, "OpenThread secret P-256 policy {t}: the record entry has ECC_FORCE_CONST_TIME {s} and this board {s}: no record with this eFuse state", .{
            entry.policy, burned(entry.force_const_time), burned(board.force_const_time),
        }) catch unreachable,
    };
}

fn burned(value: bool) []const u8 {
    return if (value) "burned" else "not burned";
}

/// Why a record breaks its own rules, or null. Public entries: at most one per build key, since a
/// build binds one, and no zero cost. Secret entries: at most one per lookup key
/// `(chip, optimize, policy)`, no zero cost, none under Debug, none for `none`, which is never
/// qualified (docs/design/esp-ecc-blinding.md, `none`), and none for an ESP32-C6 `blinded_secure`
/// or `secure_only`, which the C6 cannot run (it has no security mode, C6 TRM v1.2 §20.9
/// Register 20.5); an H2 `secure_only` entry is admitted.
pub fn record_error(record: []const Entry, secret: []const SecretEntry) ?[]const u8 {
    for (record, 0..) |entry, i| {
        if (entry.public_max_us == 0) return "a recorded whole-multiplication cost is a measured maximum, never zero";
        for (record[i + 1 ..]) |other| {
            if (entry.chip == other.chip and entry.optimize == other.optimize)
                return "the qualification record holds two entries for one build key";
        }
    }
    for (secret, 0..) |entry, i| {
        if (entry.secret_max_us == 0) return "a recorded whole-multiplication cost is a measured maximum, never zero";
        if (entry.optimize == .debug)
            return "a Debug build binds no secret cost: the constant-time gates cover release modes only";
        if (entry.policy == .none) return "secret P-256 policy none has no record entry, ever";
        if (entry.chip == .esp32_c6 and (entry.policy == .blinded_secure or entry.policy == .secure_only))
            return "the ESP32-C6 has no ECC security mode: blinded_secure and secure_only have no C6 entry";
        for (secret[i + 1 ..]) |other| {
            if (entry.chip == other.chip and entry.optimize == other.optimize and entry.policy == other.policy)
                return "the secret qualification record holds two entries for one (chip, optimize, policy)";
        }
    }
    return null;
}

/// Panics at configure time on a record that breaks its own rules.
pub fn check_record(record: []const Entry, secret: []const SecretEntry) void {
    if (record_error(record, secret)) |message| @panic(message);
}

const testing = std.testing;
const all_optimize = std.enums.values(std.builtin.OptimizeMode);
const all_chips = std.enums.values(Chip);

fn secret_service(optimize: std.builtin.OptimizeMode) Binding {
    return .{ .secret = optimize != .debug };
}

test "an empty record binds secret service on every key but Debug, and no public mode" {
    try testing.expectEqual(null, record_error(&.{}, &.{}));
    for (all_chips) |chip| for (all_optimize) |optimize| {
        const got = bind(&.{}, .{ .chip = chip, .optimize = optimize });
        try testing.expectEqual(secret_service(optimize), got);
        try testing.expectEqual(optimize != .debug, got.holds_mode());
    };
}

test "a public entry binds public requests under its own chip and optimize mode, on its revision" {
    const record = [_]Entry{.{ .chip = .esp32_h2, .optimize = .small, .revision = 102, .public_max_us = 21_000 }};
    try testing.expectEqual(null, record_error(&record, &.{}));
    for (all_chips) |chip| for (all_optimize) |optimize| {
        const got = bind(&record, .{ .chip = chip, .optimize = optimize });
        if (chip == .esp32_h2 and optimize == .small) {
            try testing.expectEqual(Binding{ .public_max_us = 21_000, .revision = 102, .secret = true }, got);
        } else {
            try testing.expectEqual(secret_service(optimize), got);
        }
    };
    // Debug may still bind the public mode, which makes no constant-time claim.
    const debug = [_]Entry{.{ .chip = .esp32_h2, .optimize = .debug, .revision = 102, .public_max_us = 5 }};
    try testing.expectEqual(null, record_error(&debug, &.{}));
    try testing.expectEqual(Binding{ .public_max_us = 5, .revision = 102 }, bind(&debug, .{ .chip = .esp32_h2, .optimize = .debug }));
}

test "the KAT image binds both modes at the test cost on every revision" {
    try testing.expectEqual(Binding{ .public_max_us = test_cost, .secret = true }, kat_binding);
    try testing.expectEqual(null, kat_binding.revision);
    try testing.expect(kat_binding.holds_mode());
    try testing.expectEqual(test_cost, no_entry_cost);
}

test "a public record with a zero cost or a repeated key is refused" {
    try testing.expect(record_error(&.{.{ .chip = .esp32_c6, .optimize = .small, .revision = 1, .public_max_us = 0 }}, &.{}) != null);
    // A build binds one entry, so a second revision of the same key is refused too.
    try testing.expect(record_error(&.{
        .{ .chip = .esp32_c6, .optimize = .small, .revision = 1, .public_max_us = 5 },
        .{ .chip = .esp32_c6, .optimize = .small, .revision = 2, .public_max_us = 6 },
    }, &.{}) != null);
    try testing.expectEqual(null, record_error(&.{
        .{ .chip = .esp32_c6, .optimize = .small, .revision = 1, .public_max_us = 5 },
        .{ .chip = .esp32_h2, .optimize = .small, .revision = 102, .public_max_us = 6 },
    }, &.{}));
}

fn secret_entry(chip: Chip, policy: Policy, revision: u16, force_const_time: bool, cost: u32) SecretEntry {
    return .{ .chip = chip, .optimize = .small, .policy = policy, .revision = revision, .force_const_time = force_const_time, .secret_max_us = cost };
}

test "a secret record: one entry per (chip, optimize, policy), never zero, Debug, none or a C6 security-mode value; H2 secure_only admitted" {
    // Two policies of one {chip, optimize}, and secure_only, are admitted.
    try testing.expectEqual(null, record_error(&.{}, &.{
        secret_entry(.esp32_h2, .blinded, 102, false, 205_869),
        secret_entry(.esp32_h2, .blinded_secure, 102, false, 218_670),
        secret_entry(.esp32_h2, .secure_only, 102, false, 120_000),
    }));
    // Two entries for one lookup key, whatever their revisions.
    try testing.expect(record_error(&.{}, &.{
        secret_entry(.esp32_h2, .blinded, 102, false, 205_869),
        secret_entry(.esp32_h2, .blinded, 103, false, 205_000),
    }) != null);
    try testing.expect(record_error(&.{}, &.{secret_entry(.esp32_c6, .none, 1, false, 9)}) != null);
    // The C6 runs neither security-mode value.
    try testing.expect(record_error(&.{}, &.{secret_entry(.esp32_c6, .blinded_secure, 1, false, 9)}) != null);
    try testing.expect(record_error(&.{}, &.{secret_entry(.esp32_c6, .secure_only, 1, false, 9)}) != null);
    try testing.expect(record_error(&.{}, &.{secret_entry(.esp32_c6, .blinded, 1, false, 0)}) != null);
    var debug = secret_entry(.esp32_c6, .blinded, 1, false, 9);
    debug.optimize = .debug;
    try testing.expect(record_error(&.{}, &.{debug}) != null);
    for ([_]std.builtin.OptimizeMode{ .small, .fast, .safe }) |optimize| {
        var entry = debug;
        entry.optimize = optimize;
        try testing.expectEqual(null, record_error(&.{}, &.{entry}));
    }
}

test "the build passes each policy's candidate of its key, and none under Debug" {
    const record = [_]SecretEntry{
        secret_entry(.esp32_h2, .blinded, 102, false, 205_869),
        secret_entry(.esp32_h2, .blinded_secure, 102, false, 218_670),
        secret_entry(.esp32_c6, .blinded, 1, false, 232_690),
    };
    const h2: Key = .{ .chip = .esp32_h2, .optimize = .small };
    try testing.expectEqual(record[0], candidate(&record, h2, .blinded).?);
    try testing.expectEqual(record[1], candidate(&record, h2, .blinded_secure).?);
    try testing.expectEqual(null, candidate(&record, h2, .secure_only));
    try testing.expectEqual(record[2], candidate(&record, .{ .chip = .esp32_c6, .optimize = .small }, .blinded).?);
    try testing.expectEqual(null, candidate(&record, .{ .chip = .esp32_c6, .optimize = .fast }, .blinded));
    try testing.expectEqual(null, candidate(&record, .{ .chip = .esp32_h2, .optimize = .debug }, .blinded));
}

const h2_12: Board = .{ .chip = .esp32_h2, .revision = 102, .force_const_time = false };
const h2_11: Board = .{ .chip = .esp32_h2, .revision = 101, .force_const_time = false };
const c6_01: Board = .{ .chip = .esp32_c6, .revision = 1, .force_const_time = false };

test "only a blinded entry: blinded_secure selects no entry, the no-entry cost and no record" {
    const record = [_]SecretEntry{secret_entry(.esp32_h2, .blinded, 102, false, 205_869)};
    const got = select(&record, .blinded_secure, .blinded_secure, h2_12);
    try testing.expectEqual(Policy.blinded_secure, got.runs);
    try testing.expectEqual(no_entry_cost, got.secret_max_us);
    try testing.expect(!got.qualified);
    try testing.expectEqual(null, got.entry);
    try testing.expectEqual(null, got.mismatch);
}

test "each policy selects its own entry, qualified" {
    const record = [_]SecretEntry{
        secret_entry(.esp32_h2, .blinded, 102, false, 205_869),
        secret_entry(.esp32_h2, .blinded_secure, 102, false, 218_670),
        secret_entry(.esp32_h2, .secure_only, 102, false, 120_000),
    };
    for (record) |entry| {
        const got = select(&record, entry.policy, entry.policy, h2_12);
        try testing.expectEqual(entry.policy, got.runs);
        try testing.expectEqual(entry.secret_max_us, got.secret_max_us);
        try testing.expect(got.qualified);
        try testing.expectEqual(entry, got.entry.?);
    }
}

test "none, and an explicit security-mode value before 1.2, select blinded's entry" {
    const record = [_]SecretEntry{
        secret_entry(.esp32_h2, .blinded, 101, false, 205_000),
        secret_entry(.esp32_h2, .blinded_secure, 101, false, 218_000),
        secret_entry(.esp32_h2, .secure_only, 101, false, 120_000),
        secret_entry(.esp32_c6, .blinded, 1, false, 232_690),
    };
    for ([_]Policy{ .none, .secure_only, .blinded_secure }) |value| {
        const got = select(&record, value, value, h2_11);
        try testing.expectEqual(Policy.blinded, got.runs);
        try testing.expectEqual(205_000, got.secret_max_us);
        try testing.expect(got.qualified);
    }
    const c6 = select(&record, .none, .none, c6_01);
    try testing.expectEqual(Policy.blinded, c6.runs);
    try testing.expectEqual(232_690, c6.secret_max_us);
    // From 1.2 an explicit value runs itself.
    try testing.expectEqual(Policy.secure_only, openthread_runs(.secure_only, .secure_only, h2_12));
    try testing.expectEqual(Policy.blinded_secure, openthread_runs(.blinded_secure, .blinded_secure, h2_12));
    // none runs blinded on every board.
    for ([_]Board{ h2_11, h2_12, c6_01 }) |board| try testing.expectEqual(Policy.blinded, openthread_runs(.none, .none, board));
}

test "the default's resolved value selects that value's entry: secure_only's on an H2 from 1.2, blinded's below and on the C6" {
    // `hal.ecc` resolves the default (`policy.h2_default`); the provider passes its value.
    const record = [_]SecretEntry{
        secret_entry(.esp32_h2, .blinded, 101, false, 205_000),
        secret_entry(.esp32_h2, .secure_only, 102, false, 120_000),
        secret_entry(.esp32_c6, .blinded, 1, false, 232_690),
    };
    const h2 = select(&record, null, .secure_only, h2_12);
    try testing.expectEqual(Policy.secure_only, h2.runs);
    try testing.expectEqual(120_000, h2.secret_max_us);
    try testing.expect(h2.qualified);
    const below = select(&record, null, .blinded, h2_11);
    try testing.expectEqual(Policy.blinded, below.runs);
    try testing.expectEqual(205_000, below.secret_max_us);
    const c6 = select(&record, null, .blinded, c6_01);
    try testing.expectEqual(Policy.blinded, c6.runs);
    try testing.expectEqual(232_690, c6.secret_max_us);
}

test "an entry whose revision or eFuse state is not the board's counts as none" {
    const record = [_]SecretEntry{secret_entry(.esp32_h2, .blinded, 102, false, 205_869)};
    const other_revision = select(&record, null, .blinded, .{ .chip = .esp32_h2, .revision = 103, .force_const_time = false });
    try testing.expectEqual(no_entry_cost, other_revision.secret_max_us);
    try testing.expect(!other_revision.qualified);
    try testing.expectEqual(Mismatch.revision, other_revision.mismatch.?);
    try testing.expectEqual(record[0], other_revision.entry.?);
    const burned_state = select(&record, null, .blinded, .{ .chip = .esp32_h2, .revision = 102, .force_const_time = true });
    try testing.expectEqual(no_entry_cost, burned_state.secret_max_us);
    try testing.expect(!burned_state.qualified);
    try testing.expectEqual(Mismatch.force_const_time, burned_state.mismatch.?);
    // Another chip's entry is not a candidate at all.
    const c6 = select(&record, null, .blinded, c6_01);
    try testing.expectEqual(null, c6.entry);
    try testing.expect(!c6.qualified);
}

fn expect_line(level: Level, text: []const u8, got: Line) !void {
    try testing.expectEqualStrings(text, got.text);
    try testing.expectEqual(level, got.level);
}

test "the OpenThread start line: status, cost and level by value" {
    var buf: [line_max]u8 = undefined;
    const entry = secret_entry(.esp32_h2, .blinded, 102, false, 205_869);
    const qualified: Selection = .{ .runs = .blinded, .secret_max_us = 205_869, .qualified = true, .entry = entry, .mismatch = null };
    const none_found: Selection = .{ .runs = .blinded, .secret_max_us = no_entry_cost, .qualified = false, .entry = null, .mismatch = null };
    const prefix = "OpenThread secret P-256: policy ";
    const risk = "; the engine receives the key; constant latency is its only timing protection";
    try expect_line(.info, prefix ++ "blinded (the default), runs blinded on ESP32-H2 v1.2, qualified, secret_max_us 205869", start_line(&buf, null, .blinded, .blinded, "ESP32-H2", 1, 2, qualified));
    try expect_line(.info, prefix ++ "blinded (the default), runs blinded on ESP32-C6 v0.1, no record, cost unmeasured", start_line(&buf, null, .blinded, .blinded, "ESP32-C6", 0, 1, none_found));
    try expect_line(.info, prefix ++ "blinded, runs blinded on ESP32-C6 v0.1, no record, cost unmeasured", start_line(&buf, .blinded, .blinded, .blinded, "ESP32-C6", 0, 1, none_found));
    // A burned eFuse: the path the value runs as.
    try expect_line(.info, prefix ++ "blinded (the default), runs blinded_secure on ESP32-H2 v1.1, no record, cost unmeasured", start_line(&buf, null, .blinded, .blinded_secure, "ESP32-H2", 1, 1, none_found));

    var secure = none_found;
    secure.runs = .secure_only;
    try expect_line(.info, prefix ++ "secure_only (the default), runs secure_only on ESP32-H2 v1.2, no record, cost unmeasured" ++ risk, start_line(&buf, null, .secure_only, .secure_only, "ESP32-H2", 1, 2, secure));
    try expect_line(.warn, prefix ++ "secure_only, runs secure_only on ESP32-H2 v1.2, no record, cost unmeasured" ++ risk, start_line(&buf, .secure_only, .secure_only, .secure_only, "ESP32-H2", 1, 2, secure));
    secure.qualified = true;
    secure.secret_max_us = 120_000;
    try expect_line(.info, prefix ++ "secure_only, runs secure_only on ESP32-H2 v1.2, qualified, secret_max_us 120000" ++ risk, start_line(&buf, .secure_only, .secure_only, .secure_only, "ESP32-H2", 1, 2, secure));

    var both = none_found;
    both.runs = .blinded_secure;
    try expect_line(.warn, prefix ++ "blinded_secure, runs blinded_secure on ESP32-H2 v1.2, no record, cost unmeasured", start_line(&buf, .blinded_secure, .blinded_secure, .blinded_secure, "ESP32-H2", 1, 2, both));
    both.qualified = true;
    both.secret_max_us = 218_670;
    try expect_line(.info, prefix ++ "blinded_secure, runs blinded_secure on ESP32-H2 v1.2, qualified, secret_max_us 218670", start_line(&buf, .blinded_secure, .blinded_secure, .blinded_secure, "ESP32-H2", 1, 2, both));

    // Before 1.2 an explicit security-mode value runs blinded, with blinded's status: a warning
    // even where blinded's entry qualifies.
    var early = qualified;
    early.entry.?.revision = 101;
    try expect_line(.warn, prefix ++ "secure_only, runs blinded on ESP32-H2 v1.1, qualified, secret_max_us 205869", start_line(&buf, .secure_only, .secure_only, .blinded, "ESP32-H2", 1, 1, early));
    // none runs blinded, always a warning.
    try expect_line(.warn, prefix ++ "none, runs blinded on ESP32-C6 v0.1, qualified, secret_max_us 205869; none selected; OpenThread secret P-256 runs blinded", start_line(&buf, .none, .none, .blinded, "ESP32-C6", 0, 1, qualified));
}

test "the OpenThread mismatch line names the entry's revision or eFuse state and the board's" {
    var buf: [line_max]u8 = undefined;
    const record = [_]SecretEntry{secret_entry(.esp32_h2, .blinded, 102, false, 205_869)};
    const h2_13: Board = .{ .chip = .esp32_h2, .revision = 103, .force_const_time = false };
    try testing.expectEqualStrings(
        "OpenThread secret P-256 policy blinded: the record entry is for v1.2 and this chip is v1.3: no record on this revision",
        mismatch_line(&buf, select(&record, null, .blinded, h2_13), h2_13).?,
    );
    const burned_board: Board = .{ .chip = .esp32_h2, .revision = 102, .force_const_time = true };
    try testing.expectEqualStrings(
        "OpenThread secret P-256 policy blinded: the record entry has ECC_FORCE_CONST_TIME not burned and this board burned: no record with this eFuse state",
        mismatch_line(&buf, select(&record, null, .blinded, burned_board), burned_board).?,
    );
    try testing.expectEqual(null, mismatch_line(&buf, select(&record, null, .blinded, h2_12), h2_12));
    try testing.expectEqual(null, mismatch_line(&buf, select(&.{}, null, .blinded, h2_12), h2_12));
}
