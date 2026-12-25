//! The whole-multiplication qualification of the KAT image (docs/design/nrf-cc310.md, Test
//! plan, Whole multiplication qualification): every operation on the whole route, the step
//! route and the software reference, each call made in a counted pass and then in a timed pass
//! on the same inputs, and the whole-call t-tests of `secret` mode.
const std = @import("std");
const builtin = @import("builtin");
const microzig = @import("microzig");
const ot = @import("openthread");
const c = ot.c;
const crypto = @import("thread_crypto_options");
const kat = @import("cc310_kat.zig");
const rules = @import("whole_qualification_rules.zig");
const ecdh_inputs = @import("ecdh_inputs.zig");
const root = @import("root");
const adapter = root.cc310_adapter;
const cc310 = microzig.hal.cc310;
const counter = microzig.cpu.dwt_cycle_counter;
const Operation = rules.Operation;
const Variant = rules.Variant;
const trng_on = crypto.cc310_trng != .off;
const variants = rules.variants(trng_on);
const whole_variant: Variant = .{ .route = .whole };

extern fn otPlatCryptoRandomGet(buffer: [*c]u8, size: u16) c_int;
extern fn microzig_sw_ecp_mul([*c]c.mbedtls_ecp_group, [*c]c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_ecp_point, ?*const c.mbedtls_f_rng_t, ?*anyopaque) c_int;
extern fn microzig_sw_ecp_muladd([*c]c.mbedtls_ecp_group, [*c]c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_ecp_point) c_int;
extern fn microzig_ref_ecdsa_sign_det_ext([*c]c.mbedtls_ecp_group, [*c]c.mbedtls_mpi, [*c]c.mbedtls_mpi, [*c]const c.mbedtls_mpi, [*c]const u8, usize, c.mbedtls_md_type_t, ?*const c.mbedtls_f_rng_t, ?*anyopaque) c_int;
extern fn microzig_ref_ecdsa_verify([*c]c.mbedtls_ecp_group, [*c]const u8, usize, [*c]const c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_mpi) c_int;

/// Use the handshake's stack DRBG. Propagate its status so a failed draw
/// fails the qualification call.
fn stack_rng(_: ?*anyopaque, buffer: [*c]u8, len: usize) callconv(.c) c_int {
    return rules.stack_rng(otPlatCryptoRandomGet, buffer, len);
}

const Groups = struct { hardware: *c.mbedtls_ecp_group, reference: *c.mbedtls_ecp_group };

const Inputs = struct {
    d: c.mbedtls_mpi,
    peer: c.mbedtls_ecp_point,
    /// d·G, the key a verification checks against.
    key: c.mbedtls_ecp_point,
    r: c.mbedtls_mpi,
    s: c.mbedtls_mpi,
    digest: [32]u8,

    fn init(self: *Inputs) void {
        c.mbedtls_mpi_init(&self.d);
        c.mbedtls_ecp_point_init(&self.peer);
        c.mbedtls_ecp_point_init(&self.key);
        c.mbedtls_mpi_init(&self.r);
        c.mbedtls_mpi_init(&self.s);
    }

    fn free(self: *Inputs) void {
        c.mbedtls_mpi_free(&self.d);
        c.mbedtls_ecp_point_free(&self.peer);
        c.mbedtls_ecp_point_free(&self.key);
        c.mbedtls_mpi_free(&self.r);
        c.mbedtls_mpi_free(&self.s);
    }

    /// A new scalar, peer point and digest, and the key and signature of the verification,
    /// computed on the software reference.
    fn draw(self: *Inputs, groups: Groups, random: std.Random) bool {
        const drawn = ecdh_inputs.round(random);
        random.bytes(&self.digest);
        return c.mbedtls_mpi_read_binary(&self.d, &drawn.scalar, drawn.scalar.len) == 0 and
            c.mbedtls_ecp_point_read_binary(groups.hardware, &self.peer, &drawn.peer, drawn.peer.len) == 0 and
            microzig_sw_ecp_mul(groups.reference, &self.key, &self.d, &groups.reference.G, stack_rng, null) == 0 and
            microzig_ref_ecdsa_sign_det_ext(groups.reference, &self.r, &self.s, &self.d, &self.digest, self.digest.len, c.MBEDTLS_MD_SHA256, stack_rng, null) == 0;
    }
};

const Output = struct {
    point: c.mbedtls_ecp_point,
    x: c.mbedtls_mpi,
    r: c.mbedtls_mpi,
    s: c.mbedtls_mpi,

    fn init(self: *Output) void {
        c.mbedtls_ecp_point_init(&self.point);
        c.mbedtls_mpi_init(&self.x);
        c.mbedtls_mpi_init(&self.r);
        c.mbedtls_mpi_init(&self.s);
    }

    fn free(self: *Output) void {
        c.mbedtls_ecp_point_free(&self.point);
        c.mbedtls_mpi_free(&self.x);
        c.mbedtls_mpi_free(&self.r);
        c.mbedtls_mpi_free(&self.s);
    }
};

/// Mirrors Mbed TLS ecdh_compute_shared_restartable with no restart context, as
/// `cc310_kat.ecdh_shared` does, on the stack's RNG.
inline fn shared(comptime multiply: anytype, group: *c.mbedtls_ecp_group, x: *c.mbedtls_mpi, d: *const c.mbedtls_mpi, q: *const c.mbedtls_ecp_point) c_int {
    var product: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&product);
    defer c.mbedtls_ecp_point_free(&product);
    const rc = multiply(group, &product, d, q, stack_rng, null);
    if (rc != 0) return rc;
    if (c.mbedtls_ecp_is_zero(&product) != 0) return c.MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    return c.mbedtls_mpi_copy(x, &product.X);
}

/// The call a consumer makes, and nothing else: a timed pass reads the cycle counter on either
/// side of this.
inline fn entry(comptime operation: Operation, comptime software: bool, group: *c.mbedtls_ecp_group, in: *const Inputs, out: *Output) c_int {
    const multiply = if (software) microzig_sw_ecp_mul else c.mbedtls_ecp_mul;
    return switch (operation) {
        .generator_mul => multiply(group, &out.point, &in.d, &group.G, stack_rng, null),
        .peer_mul => multiply(group, &out.point, &in.d, &in.peer, stack_rng, null),
        .ecdh_shared => shared(multiply, group, &out.x, &in.d, &in.peer),
        .sign => (if (software) microzig_ref_ecdsa_sign_det_ext else c.mbedtls_ecdsa_sign_det_ext)(group, &out.r, &out.s, &in.d, &in.digest, in.digest.len, c.MBEDTLS_MD_SHA256, stack_rng, null),
        .verify => (if (software) microzig_ref_ecdsa_verify else c.mbedtls_ecdsa_verify)(group, &in.digest, in.digest.len, &in.key, &in.r, &in.s),
        .muladd => (if (software) microzig_sw_ecp_muladd else c.mbedtls_ecp_muladd)(group, &out.point, &in.d, &group.G, &in.d, &in.peer),
    };
}

const Result = struct {
    len: usize = 0,
    bytes: [65]u8 = @splat(0),

    fn eql(a: Result, b: Result) bool {
        return a.len == b.len and std.mem.eql(u8, a.bytes[0..a.len], b.bytes[0..b.len]);
    }
};

fn result_of(comptime operation: Operation, group: *const c.mbedtls_ecp_group, out: *const Output) ?Result {
    var result: Result = .{};
    const rc = switch (operation) {
        .generator_mul, .peer_mul, .muladd => c.mbedtls_ecp_point_write_binary(group, &out.point, c.MBEDTLS_ECP_PF_UNCOMPRESSED, &result.len, &result.bytes, result.bytes.len),
        .ecdh_shared => rc: {
            result.len = 32;
            break :rc c.mbedtls_mpi_write_binary(&out.x, &result.bytes, 32);
        },
        .sign => rc: {
            result.len = 64;
            const r = c.mbedtls_mpi_write_binary(&out.r, &result.bytes, 32);
            break :rc if (r != 0) r else c.mbedtls_mpi_write_binary(&out.s, result.bytes[32..].ptr, 32);
        },
        .verify => 0,
    };
    return if (rc == 0) result else null;
}

fn harvested() rules.Harvested {
    if (comptime !trng_on) return .{};
    const health = cc310.trng.health();
    return .{
        .started = health.started,
        .harvested = health.harvested,
        .not_ready = health.not_ready,
        .skipped_full = health.skipped_full,
        .buffered = health.buffered,
    };
}

/// Empties the harvest buffer as `hold_sample` does.
fn drain() void {
    var discarded: [32]u8 = @splat(0);
    _ = cc310.trng.mix(&discarded);
    std.crypto.secureZero(u8, &discarded);
}

const Pass = struct {
    result: Result,
    cycles: u32 = 0,
    /// The `run` interval of the counted pass's whole multiplication, in DWT cycles.
    run_cycles: u32 = 0,
    counts: rules.Counts = .{},
};

/// Calls that a reseed fell in, taken again.
var reseeds: u32 = 0;

fn label(comptime operation: Operation, comptime variant: Variant, comptime timed: bool) []const u8 {
    return @tagName(operation) ++ " " ++ @tagName(variant.route) ++
        (if (variant.harvest == .none) "" else "_" ++ @tagName(variant.harvest)) ++
        (if (timed) " timed" else " counted");
}

/// Fills the buffer for a call in the full state with step-route calls of the same operation.
fn fill(comptime operation: Operation, groups: Groups, in: *const Inputs, comptime print: anytype) bool {
    for (0..rules.harvest_attempts) |_| {
        if (harvested().buffered == rules.harvest_buffer_len) return true;
        var out: Output = undefined;
        out.init();
        defer out.free();
        const rc = entry(operation, false, groups.hardware, in, &out);
        microzig.board.feed_bootloader_fallback();
        if (rc != 0) {
            print("CC310 qualify {s} filling the harvest buffer rc={d}\r\n", .{ @tagName(operation), rc });
            return false;
        }
    }
    if (harvested().buffered == rules.harvest_buffer_len) return true;
    print("CC310 qualify {s} harvest buffer not full buffered={d}\r\n", .{ @tagName(operation), harvested().buffered });
    return false;
}

/// One pass of one call: counted, with the adapter in its counted state, or timed, with the
/// adapter deployed and nothing but the call between the two cycle-counter reads. Everything
/// else is read before and after the interval (Test plan, Deployed work).
fn take(comptime operation: Operation, comptime variant: Variant, comptime timed: bool, groups: Groups, in: *const Inputs, comptime print: anytype) ?Pass {
    const name = comptime label(operation, variant, timed);
    const software = variant.route == .software;
    const group = if (software) groups.reference else groups.hardware;
    const expect = rules.expected(operation, variant.route);
    var reseeded = false;
    var harvest_tries: u32 = 0;
    while (true) {
        if (comptime trng_on and variant.harvest == .drained) drain();
        if (comptime trng_on and variant.harvest == .full) {
            if (!fill(operation, groups, in, print)) return null;
        }
        var out: Output = undefined;
        out.init();
        defer out.free();
        if (adapter.is_deployed()) {
            print("CC310 qualify {s}: adapter deployed before the pass\r\n", .{name});
            return null;
        }
        const harvest_before = harvested();
        const entropy_before = root.entropy_calls;
        const faults_before = ot.crypto_provider.counts(.p256).faults;
        const before = kat.tally();
        var cycles: u32 = 0;
        var rc: c_int = undefined;
        if (timed) {
            kat.leave_counted();
            const deployed_before = adapter.is_deployed();
            const start = counter.read();
            rc = entry(operation, software, group, in, &out);
            cycles = counter.read() -% start;
            const deployed_after = adapter.is_deployed();
            kat.enter_counted();
            if (!deployed_before or !deployed_after) {
                print("CC310 qualify {s}: adapter flag before={} after={}, expected deployed\r\n", .{ name, deployed_before, deployed_after });
                return null;
            }
        } else {
            rc = entry(operation, software, group, in, &out);
        }
        const entropy_after = root.entropy_calls;
        const harvest_after = harvested();
        const after = kat.tally();
        const faults_after = ot.crypto_provider.counts(.p256).faults;
        microzig.board.feed_bootloader_fallback();

        const whole_faults = (after.whole.get(.secret).faults - before.whole.get(.secret).faults) +
            (after.whole.get(.public).faults - before.whole.get(.public).faults);
        const faulted = faults_after != faults_before or after.hook_faults != before.hook_faults or whole_faults != 0;
        switch (rules.judge_call(rc, faulted, entropy_before != entropy_after, reseeded)) {
            .fault => {
                print("CC310 qualify {s}: fault provider={d}..{d} hook={d}..{d} whole={d} rc={d}\r\n", .{
                    name, faults_before, faults_after, before.hook_faults, after.hook_faults, whole_faults, rc,
                });
                return null;
            },
            .call_error => {
                print("CC310 qualify {s}: returned {d}\r\n", .{ name, rc });
                return null;
            },
            .sample => {},
            .retake => {
                reseeded = true;
                reseeds += 1;
                continue;
            },
            .reseed_again => {
                print("CC310 qualify {s}: reseeded when taken again entropy_calls={d}..{d}\r\n", .{ name, entropy_before, entropy_after });
                return null;
            },
        }
        const counts: rules.Counts = .{
            .secret = after.whole.get(.secret).calls - before.whole.get(.secret).calls,
            .public = after.whole.get(.public).calls - before.whole.get(.public).calls,
            .hooks = after.hooks - before.hooks,
        };
        // A timed pass never enters the KAT's wrappers, so it moves none of their counters.
        const counts_ok = if (timed)
            std.meta.eql(counts, rules.Counts{})
        else
            rules.counts_match(expect, counts);
        if (!counts_ok) {
            print("CC310 qualify {s}: counts secret={d} public={d} hooks={d}, expected {s}\r\n", .{
                name, counts.secret, counts.public, counts.hooks, if (timed) "none in a timed pass" else @tagName(expect),
            });
            return null;
        }
        if (comptime trng_on) switch (rules.judge_harvest(expect, variant.harvest, harvest_before, harvest_after)) {
            .sample => {},
            .retake => {
                harvest_tries += 1;
                if (harvest_tries < rules.harvest_attempts) continue;
                print("CC310 qualify {s}: no harvest in {d} drained calls, no sample\r\n", .{ name, harvest_tries });
                return null;
            },
            .fail => {
                print("CC310 qualify {s}: harvest counters started={d}..{d} harvested={d}..{d} not_ready={d}..{d} full={d}..{d} buffered_before={d}\r\n", .{
                    name,                     harvest_before.started,      harvest_after.started,
                    harvest_before.harvested, harvest_after.harvested,     harvest_before.not_ready,
                    harvest_after.not_ready,  harvest_before.skipped_full, harvest_after.skipped_full,
                    harvest_before.buffered,
                });
                return null;
            },
        };
        const result = result_of(operation, group, &out) orelse {
            print("CC310 qualify {s}: result encoding failed\r\n", .{name});
            return null;
        };
        const run_cycles = switch (expect) {
            .one_secret => after.whole.get(.secret).last_cycles,
            .one_public => after.whole.get(.public).last_cycles,
            else => 0,
        };
        return .{ .result = result, .cycles = cycles, .run_cycles = if (timed) 0 else run_cycles, .counts = counts };
    }
}

/// One timed figure with the counts of its counted passes.
const Row = struct {
    figure: rules.Figure = .{},
    hooks_min: u32 = std.math.maxInt(u32),
    hooks_max: u32 = 0,
    secret: u32 = 0,
    public: u32 = 0,
};

/// The largest `run` interval per mode over the counted passes that set each mode's cost.
const Costs = struct { secret: u32 = 0, public: u32 = 0 };

/// One call on every variant, a counted pass then a timed pass each; every result must equal the
/// software reference's.
fn measure(comptime operation: Operation, groups: Groups, in: *const Inputs, rows: *[variants.len]Row, costs: *Costs, comptime print: anytype) bool {
    var reference: ?Result = null;
    inline for (variants, 0..) |variant, index| {
        ot.set_ecp_route(if (variant.route == .steps) .steps else .whole);
        const counted = take(operation, variant, false, groups, in, print) orelse return false;
        const timed = take(operation, variant, true, groups, in, print) orelse return false;
        if (!counted.result.eql(timed.result)) {
            print("CC310 qualify {s}: timed result differs from the counted pass\r\n", .{comptime label(operation, variant, true)});
            return false;
        }
        if (reference) |want| {
            if (!want.eql(counted.result)) {
                print("CC310 qualify {s}: result differs from the software reference\r\n", .{comptime label(operation, variant, false)});
                return false;
            }
        } else reference = counted.result;
        const row = &rows[index];
        row.figure.add(timed.cycles);
        row.hooks_min = @min(row.hooks_min, counted.counts.hooks);
        row.hooks_max = @max(row.hooks_max, counted.counts.hooks);
        row.secret = counted.counts.secret;
        row.public = counted.counts.public;
        switch (operation) {
            .verify => costs.public = @max(costs.public, counted.run_cycles),
            .peer_mul, .ecdh_shared => costs.secret = @max(costs.secret, counted.run_cycles),
            else => {},
        }
    }
    return true;
}

fn print_rows(comptime operation: Operation, rows: *const [variants.len]Row, comptime print: anytype) void {
    inline for (variants, rows) |variant, row| {
        print("CC310 route {s} {s} harvest={s} n={d} min_cycles={d} max_cycles={d} whole_secret={d} whole_public={d} hooks={d}..{d}\r\n", .{
            @tagName(operation), @tagName(variant.route), @tagName(variant.harvest), row.figure.samples,
            row.figure.min,      row.figure.max,          row.secret,                row.public,
            row.hooks_min,       row.hooks_max,
        });
    }
}

/// The fixed peer point of the t-tests: the NIST CAVP ECC CDH peer of the known answers.
const fixed_peer = [1]u8{4} ++ kat.cdh_qx ++ kat.cdh_qy;

/// A fresh valid point, a random scalar times the generator on the software reference.
fn fresh_point(groups: Groups, random: std.Random, encoded: *[65]u8) bool {
    var k: c.mbedtls_mpi = undefined;
    var point: c.mbedtls_ecp_point = undefined;
    c.mbedtls_mpi_init(&k);
    defer c.mbedtls_mpi_free(&k);
    c.mbedtls_ecp_point_init(&point);
    defer c.mbedtls_ecp_point_free(&point);
    const scalar = ecdh_inputs.scalar(random);
    var len: usize = 0;
    const ok = c.mbedtls_mpi_read_binary(&k, &scalar, scalar.len) == 0 and
        microzig_sw_ecp_mul(groups.reference, &point, &k, &groups.reference.G, stack_rng, null) == 0 and
        c.mbedtls_ecp_point_write_binary(groups.reference, &point, c.MBEDTLS_ECP_PF_UNCOMPRESSED, &len, encoded, encoded.len) == 0 and
        len == encoded.len;
    microzig.board.feed_bootloader_fallback();
    return ok;
}

/// One class of the whole-call t-tests: fixed and random sides interleaved pair by pair, each
/// call of `mbedtls_ecp_mul` by a peer point made as a counted and a timed pass. The timed pass
/// is the provider interval: `entry` calls the dispatcher's own `mbedtls_ecp_mul`
/// (`modules/openthread/src/ecp_provider.c`), so nothing but this tree's code for the call lies
/// between the two counter reads.
fn t_test(comptime class: rules.Class, groups: Groups, random: std.Random, costs: *Costs, comptime print: anytype) ?rules.ClassTimes {
    var in: Inputs = undefined;
    in.init();
    defer in.free();
    var times: rules.ClassTimes = .{};
    for (0..rules.pairs_per_class) |_| {
        const order = random.int(u1);
        for ([_]u1{ order, order ^ 1 }) |side| {
            const scalar = if (side == 0) rules.fixed_scalar(class) orelse ecdh_inputs.scalar(random) else ecdh_inputs.scalar(random);
            var point = fixed_peer;
            if (class == .point and side == 1 and !fresh_point(groups, random, &point)) {
                print("CC310 whole_ttest {s}: fresh point failed\r\n", .{@tagName(class)});
                return null;
            }
            if (c.mbedtls_mpi_read_binary(&in.d, &scalar, scalar.len) != 0 or
                c.mbedtls_ecp_point_read_binary(groups.hardware, &in.peer, &point, point.len) != 0)
            {
                print("CC310 whole_ttest {s}: input import failed\r\n", .{@tagName(class)});
                return null;
            }
            const counted = take(.peer_mul, whole_variant, false, groups, &in, print) orelse return null;
            const sample = take(.peer_mul, whole_variant, true, groups, &in, print) orelse return null;
            if (!counted.result.eql(sample.result)) {
                print("CC310 whole_ttest {s}: timed result differs from the counted pass\r\n", .{@tagName(class)});
                return null;
            }
            times.provider[side].add(sample.cycles);
            times.inner[side].add(counted.run_cycles);
            costs.secret = @max(costs.secret, counted.run_cycles);
        }
    }
    return times;
}

/// A mode qualifies when its operation is faster on the whole route than on every other route
/// it is timed on and, for `secret`, every class passes `rules.judge_class`. Not qualifying is
/// a result of the run, not a failure of it.
fn verdict(mode: []const u8, operation: Operation, rows: *const [variants.len]Row, t_ok: bool, max_cycles: u32, comptime print: anytype) void {
    const whole = rows[1].figure;
    var qualifies = t_ok;
    inline for (variants, rows) |variant, row| {
        if (variant.route != .whole) {
            const faster = rules.faster(whole, row.figure);
            qualifies = qualifies and faster;
            print("CC310 qualify {s} {s} against {s} harvest={s} whole_max_cycles={d} other_min_cycles={d} faster={}\r\n", .{
                mode, @tagName(operation), @tagName(variant.route), @tagName(variant.harvest), whole.max, row.figure.min, faster,
            });
        }
    }
    print("CC310 qualify {s} qualifies={} t_under_threshold={} max_run_us={d}\r\n", .{ mode, qualifies, t_ok, rules.cycles_to_us(max_cycles) });
}

/// Runs the qualification at the adapter's counted state, as the KAT leaves it; returns false on
/// a failed run (Verdicts). Leaves the route setting at `whole`.
pub fn run(group: *c.mbedtls_ecp_group, comptime print: anytype) bool {
    comptime std.debug.assert(variants[1].route == .whole);
    print("CC310 qualification build_key optimize={s} cc310_trng={s} pairs_per_class={d} rounds={d}\r\n", .{
        @tagName(builtin.mode), @tagName(crypto.cc310_trng), rules.pairs_per_class, rules.rounds,
    });
    defer ot.set_ecp_route(.whole);
    reseeds = 0;
    var reference: c.mbedtls_ecp_group = undefined;
    c.mbedtls_ecp_group_init(&reference);
    defer c.mbedtls_ecp_group_free(&reference);
    if (c.mbedtls_ecp_group_load(&reference, c.MBEDTLS_ECP_DP_SECP256R1) != 0) return false;
    const groups: Groups = .{ .hardware = group, .reference = &reference };

    const operations = comptime std.enums.values(Operation);
    var rows: [operations.len][variants.len]Row = @splat(@splat(.{}));
    var costs: Costs = .{};
    var inputs = std.Random.DefaultPrng.init(0x9a11);
    var in: Inputs = undefined;
    in.init();
    defer in.free();
    for (0..rules.rounds) |_| {
        ot.set_ecp_route(.whole);
        if (!in.draw(groups, inputs.random())) {
            print("CC310 qualify inputs failed\r\n", .{});
            return false;
        }
        inline for (operations, 0..) |operation, index| {
            if (!measure(operation, groups, &in, &rows[index], &costs, print)) return false;
        }
    }
    inline for (operations, 0..) |operation, index| print_rows(operation, &rows[index], print);

    ot.set_ecp_route(.whole);
    var t_ok = true;
    var samples = std.Random.DefaultPrng.init(0x7e57);
    inline for (comptime std.enums.values(rules.Class)) |class| {
        const times = t_test(class, groups, samples.random(), &costs, print) orelse return false;
        const result = rules.judge_class(times);
        t_ok = t_ok and result.passes;
        print("CC310 whole_ttest_provider {s} n={d} t={d:.3} inner_t={d:.3} fixed_max_cycles={d} random_max_cycles={d} passes={}\r\n", .{
            @tagName(class), rules.pairs_per_class, result.t, result.inner_t, times.provider[0].max, times.provider[1].max, result.passes,
        });
    }
    print("CC310 qualification reseeded_calls_taken_again={d}\r\n", .{reseeds});
    verdict("public", .verify, &rows[@backingInt(Operation.verify)], true, costs.public, print);
    verdict("secret", .peer_mul, &rows[@backingInt(Operation.peer_mul)], t_ok, costs.secret, print);
    return true;
}
