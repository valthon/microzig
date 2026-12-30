//! The whole P-256 multiplication a Thread image binds, computed from the qualification record
//! and the image's build key (docs/design/nrf-cc310.md, Whole multiplication for OpenThread,
//! Binding). `build.zig` imports this file and its `test` step runs the tests below.
const std = @import("std");

pub const TrngMode = enum { off, harvest, collect };

/// The build inputs a whole multiplication's time depends on.
pub const Key = struct {
    optimize: std.builtin.OptimizeMode,
    cc310_trng: TrngMode,
};

/// What one run of the KAT image measured under exactly its key. A recorded cost is a measured
/// maximum in microseconds, so never zero.
pub const Entry = struct {
    optimize: std.builtin.OptimizeMode,
    cc310_trng: TrngMode,
    secret_max_us: ?u32,
    public_max_us: ?u32,
};

pub const Binding = struct {
    secret_max_us: ?u32 = null,
    public_max_us: ?u32 = null,

    pub fn holds_mode(self: Binding) bool {
        return self.secret_max_us != null or self.public_max_us != null;
    }
};

/// A cost no admission could accept; the KAT image binds both modes at it.
pub const test_cost = std.math.maxInt(u32);

pub const Image = struct {
    point_steps: bool,
    kat: bool,
    key: Key,
};

pub fn bind(record: []const Entry, image: Image) Binding {
    if (!image.point_steps) return .{};
    if (image.kat) return .{ .secret_max_us = test_cost, .public_max_us = test_cost };
    for (record) |entry| {
        if (entry.optimize == image.key.optimize and entry.cc310_trng == image.key.cc310_trng)
            return .{ .secret_max_us = entry.secret_max_us, .public_max_us = entry.public_max_us };
    }
    return .{};
}

/// Panics at configure time on a record that breaks its own rules: at most one entry per build
/// key, and no zero cost.
pub fn check_record(record: []const Entry) void {
    for (record, 0..) |entry, i| {
        if (entry.secret_max_us == 0 or entry.public_max_us == 0) @panic("a recorded whole-multiplication cost is a measured maximum, never zero");
        for (record[i + 1 ..]) |other| {
            if (entry.optimize == other.optimize and entry.cc310_trng == other.cc310_trng)
                @panic("the qualification record holds two entries for one build key");
        }
    }
}

const testing = std.testing;
const empty: Binding = .{};

fn test_image(point_steps: bool, kat: bool, optimize: std.builtin.OptimizeMode, trng: TrngMode) Image {
    return .{ .point_steps = point_steps, .kat = kat, .key = .{ .optimize = optimize, .cc310_trng = trng } };
}

const all_optimize = std.enums.values(std.builtin.OptimizeMode);
const all_trng = std.enums.values(TrngMode);

test "an empty record binds nothing but the KAT image" {
    for (all_optimize) |optimize| {
        for (all_trng) |trng| {
            try testing.expectEqual(empty, bind(&.{}, test_image(true, false, optimize, trng)));
            try testing.expectEqual(empty, bind(&.{}, test_image(false, false, optimize, trng)));
            try testing.expect(bind(&.{}, test_image(true, true, optimize, trng)).holds_mode());
        }
    }
}

test "an entry binds its modes only under its own build key" {
    const record = [_]Entry{.{ .optimize = .small, .cc310_trng = .harvest, .secret_max_us = 260_000, .public_max_us = null }};
    check_record(&record);
    for (all_optimize) |optimize| {
        for (all_trng) |trng| {
            const got = bind(&record, test_image(true, false, optimize, trng));
            if (optimize == .small and trng == .harvest) {
                try testing.expectEqual(Binding{ .secret_max_us = 260_000 }, got);
                try testing.expect(got.holds_mode());
            } else {
                try testing.expectEqual(empty, got);
                try testing.expect(!got.holds_mode());
            }
        }
    }
}

test "the KAT image binds both modes at the test cost under every key" {
    const record = [_]Entry{
        .{ .optimize = .small, .cc310_trng = .off, .secret_max_us = 250_000, .public_max_us = 240_000 },
        .{ .optimize = .safe, .cc310_trng = .collect, .secret_max_us = null, .public_max_us = 300_000 },
    };
    check_record(&record);
    for ([_][]const Entry{ &.{}, &record }) |held| {
        for (all_optimize) |optimize| {
            for (all_trng) |trng| try testing.expectEqual(
                Binding{ .secret_max_us = test_cost, .public_max_us = test_cost },
                bind(held, test_image(true, true, optimize, trng)),
            );
        }
    }
}

test "an image without point steps binds nothing whatever the record holds" {
    var record: [all_optimize.len * all_trng.len]Entry = undefined;
    var i: usize = 0;
    for (all_optimize) |optimize| {
        for (all_trng) |trng| {
            record[i] = .{ .optimize = optimize, .cc310_trng = trng, .secret_max_us = 1, .public_max_us = 1 };
            i += 1;
        }
    }
    check_record(&record);
    for (all_optimize) |optimize| {
        for (all_trng) |trng| {
            for ([_]bool{ false, true }) |kat|
                try testing.expectEqual(empty, bind(&record, test_image(false, kat, optimize, trng)));
        }
    }
}
