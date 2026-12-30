//! Run without a radio stack to measure CPU-visible opcode latency.
const std = @import("std");
const microzig = @import("microzig");
const harness = @import("harness.zig");
const ecdh_inputs = @import("ecdh_inputs.zig");
const welch = @import("welch.zig");
const nrf = microzig.hal;
const counter = microzig.cpu.dwt_cycle_counter;
const P256 = std.crypto.ecc.P256;
const AffineCoordinates = @TypeOf(P256.basePoint.affineCoordinates());
const Sha256 = std.crypto.hash.sha2.Sha256;
const opts = @import("cc310_options");
const crypto = @import("nrf_ble_crypto");
const invert_units = opts.invert_units orelse crypto.cc310_job.invert_units;
const Cc310 = nrf.cc310.Driver(.{
    .wait_bound = 64_000_000,
    .timing_bench = true,
    .trng_bench = opts.cc310_trng == .harvest,
    .bench_harvest_all = opts.harvest_selection,
});
const NoHarvest = nrf.cc310.Driver(.{ .wait_bound = 64_000_000, .timing_bench = true, .trng_bench = opts.cc310_trng == .harvest, .disable_harvest = true });
const ComparisonJob = crypto.cc310_job.BackendWithInvertCount(NoHarvest.p256, invert_units);
const Job = crypto.cc310_job.BackendWithInvertCount(Cc310.p256, invert_units);
const suite = "cc310_timing";
const unit_limit = 64 * (1000 - 32);
const modulus = Cc310.timing.modulus;
pub const selftest_report_bytes = 8192;

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .cc310_trng = @fromBackingInt(@backingInt(opts.cc310_trng)), .usb_track_dtr = true },
};
comptime {
    if (opts.harvest_selection and opts.invert_selection) @compileError("select harvest kinds and inversion counts in separate images");
    microzig.export_startup();
}

fn off() bool {
    return microzig.chip.peripherals.CRYPTOCELL.ENABLE.raw == 0;
}

const Stats = welch.Stats;

var worst_signature_polls: u32 = 0;
var worst_signature_cycles: u32 = 0;

fn uniform(random: std.Random) u256 {
    while (true) {
        const value = random.int(u256);
        if (value < modulus) return value;
    }
}

fn drain_harvest() void {
    if (comptime opts.cc310_trng != .off) {
        var sink: [32]u8 = @splat(0);
        _ = Cc310.trng.mix(&sink);
        std.crypto.secureZero(u8, &sink);
    }
}

fn measure_opcode(comptime op: Cc310.timing.Opcode, random: std.Random) !void {
    const fixed = [_][2]u256{
        .{ 0, 0 },
        .{ 1, 1 },
        .{ modulus - 1, modulus - 1 },
        .{ modulus - 2, 1 },
        .{ modulus - 1, 2 },
    };
    for (fixed, 0..) |pair, class| {
        var groups: [2]Stats = @splat(.{});
        for (0..1024) |i| {
            const order = random.int(u1);
            const other = [2]u256{ uniform(random), uniform(random) };
            for ([_]u1{ order, order ^ 1 }) |which| {
                const input = if (which == 0) pair else other;
                groups[which].add(try Cc310.timing.opcode(op, input[0], input[1]));
                if (!off()) return error.StillPowered;
                worst_signature_polls = @max(worst_signature_polls, Cc310.signature_polls);
                worst_signature_cycles = @max(worst_signature_cycles, Cc310.signature_cycles);
                drain_harvest();
            }
            if (i % 32 == 0) microzig.board.feed_bootloader_fallback();
        }
        const t = Stats.welch(groups[0], groups[1]);
        harness.check(suite, @tagName(op), @abs(t) < welch.threshold, "fixed_class={d} n={d} t={d:.3} fixed_max_cycles={d} random_max_cycles={d}", .{
            class, groups[0].count, t, groups[0].max, groups[1].max,
        });
    }
}

fn read_candidate(context: ?*anyopaque) ?[32]u8 {
    const value: *[32]u8 = @ptrCast(@alignCast(context.?));
    return value.*;
}

fn read_entropy(output: []u8) !void {
    const deadline = nrf.time.get_time_since_boot().add_duration(.from_us(200_000));
    try nrf.rng.fill(output, .enabled, deadline);
}

fn harvest_count() u32 {
    return if (comptime opts.cc310_trng == .off) 0 else Cc310.trng.health().harvested;
}

const UnitStats = struct { time: Stats = .{}, harvested: u32 = 0 };

fn timed_job(job: *Job.Job, candidate: ?*[32]u8, stats: *std.EnumArray(Job.Unit, UnitStats)) !Job.Coordinates {
    while (job.next_unit) |unit| {
        const before = harvest_count();
        const start = counter.read();
        const out = try job.step(if (candidate) |value| .{ .context = value, .take = read_candidate } else null);
        const elapsed = counter.read() -% start;
        if (!off()) return error.StillPowered;
        const values = stats.getPtr(unit);
        values.time.add(elapsed);
        values.harvested += harvest_count() - before;
        drain_harvest();
        if (out) |coords| return coords;
    }
    return error.MissingResult;
}

fn run_job(job: *ComparisonJob.Job) !ComparisonJob.Coordinates {
    while (job.next_unit != null) {
        if (try job.step(null)) |out|
            return out;
    }
    return error.MissingResult;
}

fn encoded_coordinates(point: P256) ComparisonJob.Coordinates {
    const affine = point.affineCoordinates();
    return .{ .x = affine.x.toBytes(.big), .y = affine.y.toBytes(.big) };
}

fn compare_jobs() !void {
    var stats: std.EnumArray(Job.Unit, UnitStats) = .initFill(.{});
    var software: Stats = .{};
    var hardware: Stats = .{};
    var dh_hardware: Stats = .{};
    var dh_software: Stats = .{};
    var inputs = std.Random.DefaultPrng.init(0x310);
    for (0..9) |sample| {
        const timed = sample != 0;
        var candidate: [32]u8 = undefined;
        var random = inputs;
        random.random().bytes(&candidate);
        // A new peer point each sample, like the scalar, so the ECDH maxima cover varied inputs.
        const remote_xy = ecdh_inputs.peer(random.random()).affineCoordinates();
        if (timed) inputs = random;
        const start = if (timed) counter.read() else 0;
        var pair = ComparisonJob.Job{ .next_unit = .add, .scalar = candidate };
        const got = try run_job(&pair);
        std.mem.doNotOptimizeAway(got);
        if (timed) hardware.add(counter.read() -% start);
        const sw_start = if (timed) counter.read() else 0;
        const want = encoded_coordinates(try P256.basePoint.mul(candidate, .big));
        std.mem.doNotOptimizeAway(want);
        if (timed) software.add(counter.read() -% sw_start);
        if (!std.meta.eql(got, want)) return error.KeyPairMismatch;

        const peer: ComparisonJob.Coordinates = .{ .x = remote_xy.x.toBytes(.big), .y = remote_xy.y.toBytes(.big) };
        const dh_start = if (timed) counter.read() else 0;
        var dh = try ComparisonJob.Job.start_dh(candidate, peer);
        const shared = try run_job(&dh);
        std.mem.doNotOptimizeAway(shared);
        if (timed) dh_hardware.add(counter.read() -% dh_start);
        const dh_sw_start = if (timed) counter.read() else 0;
        const decoded = try P256.fromSerializedAffineCoordinates(peer.x, peer.y, .big);
        const expected = encoded_coordinates(try decoded.mul(candidate, .big));
        std.mem.doNotOptimizeAway(expected);
        if (timed) dh_software.add(counter.read() -% dh_sw_start);
        if (!std.meta.eql(shared, expected)) return error.DhMismatch;
        microzig.board.feed_bootloader_fallback();
        if (!timed) continue;
        var timed_pair = Job.Job.start_key_pair();
        const timed_key = try timed_job(&timed_pair, &candidate, &stats);
        if (!std.meta.eql(timed_key, want)) return error.TimedKeyPairMismatch;
        var timed_dh = try Job.Job.start_dh(candidate, peer);
        const timed_shared = try timed_job(&timed_dh, null, &stats);
        if (!std.meta.eql(timed_shared, expected)) return error.TimedDhMismatch;
    }
    harness.check(suite, "mul_compare", hardware.max != 0 and software.max != 0, "n={d} pka_max_cycles={d} software_max_cycles={d}", .{ hardware.count, hardware.max, software.max });
    harness.check(suite, "ecdh_compare", dh_hardware.max != 0 and dh_software.max != 0, "n={d} pka_max_cycles={d} software_max_cycles={d}", .{ dh_hardware.count, dh_hardware.max, dh_software.max });
    for (std.enums.values(Job.Unit)) |unit| {
        const values = stats.get(unit);
        harness.check(suite, @tagName(unit), values.time.count != 0 and values.time.max < unit_limit, "max_cycles={d} n={d} harvested={d}", .{ values.time.max, values.time.count, values.harvested });
    }
}

fn hook_timing() !void {
    const base = P256.basePoint.affineCoordinates();
    const one = P256.Fe.one.toBytes(.big);
    const affine: [2][32]u8 = .{ base.x.toBytes(.big), base.y.toBytes(.big) };
    const jac: [3][32]u8 = .{ affine[0], affine[1], one };
    var point: [3][32]u8 = undefined;
    var input: [64]u8 = undefined;
    try read_entropy(&input);
    var software = Sha256.init(.{});
    var state = software.s;
    const start_sha = counter.read();
    try Cc310.hash.block(&state, &input);
    const hash_cycles = counter.read() -% start_sha;
    if (!off()) return error.StillPowered;
    software.update(&input);
    // The KAT image compares speed against OpenThread's actual Mbed TLS path.
    harness.check(suite, "hash_block", std.meta.eql(software.s, state) and hash_cycles < 64_000, "cycles={d}", .{hash_cycles});

    const double_expected = P256.basePoint.dbl().affineCoordinates();
    const two = P256.Fe.one.dbl();
    const scaled: [3][32]u8 = .{ base.x.mul(two.sq()).toBytes(.big), base.y.mul(two.sq().mul(two)).toBytes(.big), two.toBytes(.big) };
    inline for (.{ "double_jac", "add_mixed", "normalize_jac" }) |kind| {
        const normalizing = comptime std.mem.eql(u8, kind, "normalize_jac");
        if (normalizing) point = scaled;
        const start = counter.read();
        if (comptime std.mem.eql(u8, kind, "double_jac")) {
            try Cc310.p256.double_jac(&point, &jac);
        } else if (comptime std.mem.eql(u8, kind, "add_mixed")) {
            try Cc310.p256.add_mixed(&point, &jac, &affine);
        } else {
            try Cc310.p256.normalize_jac(&point);
        }
        const cycles = counter.read() -% start;
        const powered_down = off();
        if (!normalizing) try Cc310.p256.normalize_jac(&point);
        const expected = if (normalizing) base else double_expected;
        const correct = std.mem.eql(u8, &point[0], &expected.x.toBytes(.big)) and
            std.mem.eql(u8, &point[1], &expected.y.toBytes(.big)) and std.mem.eql(u8, &point[2], &one);
        const fallback_normalize = normalizing;
        harness.check(suite, kind, correct and powered_down and off() and (cycles < 64_000 or fallback_normalize), "cycles={d}", .{cycles});
    }
}

fn check_projective(point: Cc310.p256.Projective, expected: AffineCoordinates) !void {
    const x = try P256.Fe.fromBytes(@bitCast(point[0]), .little);
    const y = try P256.Fe.fromBytes(@bitCast(point[1]), .little);
    const z = try P256.Fe.fromBytes(@bitCast(point[2]), .little);
    if (z.isZero() or !x.equivalent(expected.x.mul(z)) or !y.equivalent(expected.y.mul(z)))
        return error.HarvestProjectiveMismatch;
}

fn check_jacobian(point: [3][32]u8, expected: AffineCoordinates) !void {
    const x = try P256.Fe.fromBytes(point[0], .big);
    const y = try P256.Fe.fromBytes(point[1], .big);
    const z = try P256.Fe.fromBytes(point[2], .big);
    const z_squared = z.sq();
    if (z.isZero() or !x.equivalent(expected.x.mul(z_squared)) or !y.equivalent(expected.y.mul(z_squared).mul(z)))
        return error.HarvestJacobianMismatch;
}

fn sample_brackets(comptime Device: type) !void {
    const base = P256.basePoint.affineCoordinates();
    const doubled = P256.basePoint.dbl().affineCoordinates();
    const projective = Device.p256.from_software(P256.basePoint);
    const coord: [2][32]u8 = .{ base.x.toBytes(.big), base.y.toBytes(.big) };
    const jac: [3][32]u8 = .{ coord[0], coord[1], P256.Fe.one.toBytes(.big) };
    const two = P256.Fe.one.dbl();
    const scaled_jac: [3][32]u8 = .{
        base.x.mul(two.sq()).toBytes(.big), base.y.mul(two.sq().mul(two)).toBytes(.big), two.toBytes(.big),
    };
    const two_words: Cc310.p256.Field = @bitCast(two.toBytes(.little));
    const inverse_expected: Cc310.p256.Field = @bitCast(two.invert().toBytes(.little));
    // affine() multiplies the input X and Y by the supplied inverse.
    const affine_expected: [2][32]u8 = .{ base.x.dbl().toBytes(.big), base.y.dbl().toBytes(.big) };
    const block: [64]u8 = @splat(0x42);
    var software = Sha256.init(.{});
    software.update(&block);
    for (0..64) |_| {
        inline for (.{ .table, .add, .dbl, .invert, .encode, .double_jac, .add_mixed, .normalize_jac, .hash }) |kind| {
            var point = projective;
            var j = jac;
            var inverse = two_words;
            var affine: [2][32]u8 = undefined;
            var state = Sha256.init(.{}).s;
            drain_harvest(); // Exercise opportunity in the selection workload only.
            switch (kind) {
                .table => {
                    try Device.p256.add(.table, &point, &projective, &projective);
                    if (!off()) return error.StillPowered;
                    try check_projective(point, doubled);
                    drain_harvest();
                    try Device.p256.double(.table, &point, &projective);
                },
                .add => try Device.p256.add(.add, &point, &projective, &projective),
                .dbl => try Device.p256.double(kind, &point, &projective),
                .invert => {
                    for (0..invert_units) |slice| {
                        if (slice != 0) drain_harvest();
                        try Device.p256.invert(&inverse, &two_words, slice, invert_units);
                        if (!off()) return error.StillPowered;
                    }
                },
                .encode => try Device.p256.affine(&affine, &projective, &two_words),
                .double_jac => try Device.p256.double_jac(&j, &jac),
                .add_mixed => try Device.p256.add_mixed(&j, &jac, &coord),
                .normalize_jac => {
                    j = scaled_jac;
                    try Device.p256.normalize_jac(&j);
                },
                .hash => try Device.hash.block(&state, &block),
                else => unreachable,
            }
            if (!off()) return error.StillPowered;
            switch (kind) {
                .table, .add, .dbl => try check_projective(point, doubled),
                .invert => if (!std.meta.eql(inverse, inverse_expected)) return error.HarvestInvertMismatch,
                .encode => if (!std.meta.eql(affine, affine_expected)) return error.HarvestEncodeMismatch,
                .double_jac, .add_mixed => try check_jacobian(j, doubled),
                .normalize_jac => if (!std.meta.eql(j, jac)) return error.HarvestNormalizeMismatch,
                .hash => if (!std.meta.eql(state, software.s)) return error.HarvestHashMismatch,
                else => unreachable,
            }
        }
        microzig.board.feed_bootloader_fallback();
    }
}

fn harvest_timing() !void {
    Cc310.trng.kind_spans = .initFill(.{});
    try sample_brackets(Cc310);
    try sample_brackets(NoHarvest);
    inline for (.{ .table, .add, .dbl, .invert, .encode, .double_jac, .add_mixed, .normalize_jac, .hash }) |kind| {
        const got = Cc310.trng.kind_spans.get(kind);
        const plain = NoHarvest.trng.kind_spans.get(kind).bracket;
        const ble = comptime switch (kind) {
            .table, .add, .dbl, .invert, .encode => true,
            else => false,
        };
        const selected = Cc310.trng.harvests(kind);
        const sampled = if (selected)
            got.start.n != 0 and (opts.harvest_selection or got.ready.n != 0) and got.off.n != 0
        else
            got.start.n == 0 and got.ready.n == 0 and got.not_ready.n == 0 and got.off.n == 0;
        harness.check(suite, "harvest_" ++ @tagName(kind), got.bracket.n != 0 and plain.n != 0 and sampled and
            (opts.harvest_selection or !ble or got.bracket.max <= unit_limit), "cycles/n entry-return harvest={d}/{d} plain={d}/{d} (BLE limit {d}); RNG start={d}/{d} ready_exit={d}/{d} not_ready_exit={d}/{d} RNG_shutdown={d}/{d}", .{
            got.bracket.max, got.bracket.n, plain.max,         plain.n,         unit_limit,  got.start.max, got.start.n,
            got.ready.max,   got.ready.n,   got.not_ready.max, got.not_ready.n, got.off.max, got.off.n,
        });
        if (!selected) {
            harness.append("CC310 {s} harvest n=0: excluded by the selection run\r\n", .{@tagName(kind)});
        } else {
            if (got.ready.n == 0)
                harness.append("CC310 {s} ready n=0: no valid collection completed during the sampled brackets\r\n", .{@tagName(kind)});
            if (got.not_ready.n == 0)
                harness.append("CC310 {s} not_ready n=0: no pending collection observed\r\n", .{@tagName(kind)});
        }
    }
}

fn run() !void {
    try counter.enable();
    if (comptime opts.invert_selection)
        return @import("cc310_invert_selection.zig").run(crypto, opts.invert_units, counter.read, unit_limit, "cycles", suite);
    var entropy: [8]u8 = undefined;
    try read_entropy(&entropy);
    var prng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &entropy, .little));
    inline for (std.enums.values(Cc310.timing.Opcode)) |op| {
        try measure_opcode(op, prng.random());
    }
    harness.check(suite, "power_up", worst_signature_polls != 0, "signature_polls={d} cycles={d}", .{ worst_signature_polls, worst_signature_cycles });
    try compare_jobs();
    try hook_timing();
    if (comptime opts.cc310_trng == .harvest) try harvest_timing();
}

pub fn main() void {
    harness.start_terminal();
    run() catch |err| harness.check(suite, "run", false, "error={s}", .{@errorName(err)});
    harness.finish_terminal(suite);
}
