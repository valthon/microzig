//! Known-answer tests on OpenThread's Mbed TLS configuration, with CC310 hooks.
const std = @import("std");
const microzig = @import("microzig");
const nrf = microzig.hal;
const cc310 = nrf.cc310;
const NoHarvest = cc310.Driver(.{ .disable_harvest = true });
var comparing = false;
const counter = microzig.cpu.dwt_cycle_counter;
const ot = @import("openthread");
const c = ot.c;
const crypto = @import("thread_crypto_options");
const ecdh_inputs = @import("ecdh_inputs.zig");
const qualification = @import("cc310_qualification.zig");
/// The image root re-exports the adapter; a file import would leave the host checks' module path.
const adapter = @import("root").cc310_adapter;
const provider = ot.crypto_provider;

// These entry points are linked only into the KAT image.
extern fn microzig_ref_sha256_block(*[8]u32, *const [64]u8) c_int;
extern fn microzig_ref_sha256_init([*c]c.mbedtls_sha256_context) void;
extern fn microzig_ref_sha256_free([*c]c.mbedtls_sha256_context) void;
extern fn microzig_ref_sha256_starts([*c]c.mbedtls_sha256_context, c_int) c_int;
extern fn microzig_ref_sha256_update([*c]c.mbedtls_sha256_context, [*c]const u8, usize) c_int;
extern fn microzig_ref_sha256_clone([*c]c.mbedtls_sha256_context, [*c]const c.mbedtls_sha256_context) void;
extern fn microzig_ref_sha256_finish([*c]c.mbedtls_sha256_context, [*c]u8) c_int;
extern fn microzig_ref_md_hmac(?*const c.mbedtls_md_info_t, [*c]const u8, usize, [*c]const u8, usize, [*c]u8) c_int;
extern fn microzig_ref_hkdf(?*const c.mbedtls_md_info_t, [*c]const u8, usize, [*c]const u8, usize, [*c]const u8, usize, [*c]u8, usize) c_int;
extern fn microzig_sw_ecp_mul([*c]c.mbedtls_ecp_group, [*c]c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_ecp_point, ?*const c.mbedtls_f_rng_t, ?*anyopaque) c_int;
extern fn microzig_sw_ecp_muladd([*c]c.mbedtls_ecp_group, [*c]c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_ecp_point) c_int;
extern fn microzig_ref_ecdsa_sign_det_ext([*c]c.mbedtls_ecp_group, [*c]c.mbedtls_mpi, [*c]c.mbedtls_mpi, [*c]const c.mbedtls_mpi, [*c]const u8, usize, c.mbedtls_md_type_t, ?*const c.mbedtls_f_rng_t, ?*anyopaque) c_int;
extern fn microzig_ref_ecdsa_verify([*c]c.mbedtls_ecp_group, [*c]const u8, usize, [*c]const c.mbedtls_ecp_point, [*c]const c.mbedtls_mpi, [*c]const c.mbedtls_mpi) c_int;

pub const Kind = enum { double_jac, add_mixed, normalize_jac, sha256 };
pub const Usage = struct {
    calls: u32 = 0,
    comparison_calls: u32 = 0,
    faults: u32 = 0,
    comparison_faults: u32 = 0,
    started: u32 = 0,
    harvested: u32 = 0,
    not_ready: u32 = 0,
    full: u32 = 0,
    max_cycles: u32 = 0,

    fn total_calls(self: Usage) u32 {
        return self.calls + self.comparison_calls;
    }
};
pub fn finish_usage(stats: anytype, empty: anytype) @TypeOf(stats.*) {
    const snapshot = stats.*;
    stats.* = .initFill(empty);
    return snapshot;
}

var usage: std.EnumArray(Kind, Usage) = .initFill(.{});
var first_fault: ?Kind = null;

const Health = if (crypto.cc310_trng == .off) void else @TypeOf(cc310.trng.health());

fn health() Health {
    return if (comptime crypto.cc310_trng == .off) {} else cc310.trng.health();
}

const HookSample = struct {
    comparing: bool,
    cycles: u32,
    enabled: bool,
};

pub fn finish_hook(
    kind: Kind,
    counts: *std.EnumArray(Kind, Usage),
    first: *?Kind,
    sample: HookSample,
    before: anytype,
    after: @TypeOf(before),
    result: error{HardwareFault}!void,
) error{HardwareFault}!void {
    const stats = counts.getPtr(kind);
    if (sample.comparing)
        stats.comparison_calls += 1
    else
        stats.calls += 1;
    if (!sample.comparing) stats.max_cycles = @max(stats.max_cycles, sample.cycles);
    if (@TypeOf(before) != void and !sample.comparing) {
        stats.started += after.started - before.started;
        stats.harvested += after.harvested - before.harvested;
        stats.not_ready += after.not_ready - before.not_ready;
        stats.full += after.skipped_full - before.skipped_full;
    }
    if (result) |_| {
        if (!sample.enabled) return;
    } else |_| {}
    if (sample.comparing)
        stats.comparison_faults += 1
    else
        stats.faults += 1;
    if (first.* == null) first.* = kind;
    return error.HardwareFault;
}

fn finish_hardware_hook(kind: Kind, start: u32, before: Health, result: cc310.Error!void) cc310.Error!void {
    const accepted: error{HardwareFault}!void = if (result) |_| {} else |err| switch (err) {
        error.Busy => return error.Busy,
        error.HardwareFault => error.HardwareFault,
    };
    const cycles = counter.read() -% start;
    const after = if (comparing) undefined else health();
    return finish_hook(kind, &usage, &first_fault, .{
        .comparing = comparing,
        .cycles = cycles,
        .enabled = if (result) |_| microzig.chip.peripherals.CRYPTOCELL.ENABLE.raw != 0 else |_| false,
    }, before, after, accepted);
}

/// Set while the KAT holds the adapter in its counted state (docs/design/nrf-cc310.md, Whole
/// multiplication for OpenThread, Adapter states). A wrapper entered outside it is a call before
/// `init`, and refuses as the deployed adapter does.
var counting = false;

pub fn enter_counted() void {
    counting = true;
    adapter.set_counted(true);
}

pub fn leave_counted() void {
    adapter.set_counted(false);
    counting = false;
}

fn hook_result(result: cc310.Error!void) ?provider.Failure {
    result catch |err| return adapter.bind_error(err);
    return null;
}

pub fn double_jac(out: *provider.Jacobian, in: *const provider.Jacobian) ?provider.Failure {
    if (!counting) return .unavailable;
    const r: *[3][32]u8 = @ptrCast(out);
    const p: *const [3][32]u8 = @ptrCast(in);
    const before = if (comparing) undefined else health();
    const start = counter.read();
    const result = if (comparing) NoHarvest.p256.double_jac(r, p) else cc310.p256.double_jac(r, p);
    return hook_result(finish_hardware_hook(.double_jac, start, before, result));
}

pub fn add_mixed(out: *provider.Jacobian, in: *const provider.Jacobian, affine: *const provider.Affine) ?provider.Failure {
    if (!counting) return .unavailable;
    const r: *[3][32]u8 = @ptrCast(out);
    const p: *const [3][32]u8 = @ptrCast(in);
    const q: *const [2][32]u8 = @ptrCast(affine);
    const before = if (comparing) undefined else health();
    const start = counter.read();
    const result = if (comparing) NoHarvest.p256.add_mixed(r, p, q) else cc310.p256.add_mixed(r, p, q);
    return hook_result(finish_hardware_hook(.add_mixed, start, before, result));
}

pub fn normalize_jac(point: *provider.Jacobian) ?provider.Failure {
    if (!counting) return .unavailable;
    const p: *[3][32]u8 = @ptrCast(point);
    const before = if (comparing) undefined else health();
    const start = counter.read();
    const result = if (comparing) NoHarvest.p256.normalize_jac(p) else cc310.p256.normalize_jac(p);
    defer microzig.board.feed_bootloader_fallback();
    return hook_result(finish_hardware_hook(.normalize_jac, start, before, result));
}

pub fn sha256_block(state: *[8]u32, input: *const [64]u8) ?provider.Failure {
    if (!counting) return .unavailable;
    const before = if (comparing) undefined else health();
    const start = counter.read();
    const result = if (comparing) NoHarvest.hash.block(state, input) else cc310.hash.block(state, input);
    return hook_result(finish_hardware_hook(.sha256, start, before, result));
}

/// Per mode: the whole multiplications that got past step 1, their faults, and the largest
/// `run` interval, steps 1 to 4, in DWT cycles.
pub const WholeUsage = struct {
    calls: u32 = 0,
    faults: u32 = 0,
    max_cycles: u32 = 0,
    /// The interval of the latest call, for the inner t statistic of the t-tests.
    last_cycles: u32 = 0,
};
var whole_usage: std.EnumArray(provider.Secrecy, WholeUsage) = .initFill(.{});

pub fn whole_run(out: *provider.Affine, scalar: *const provider.Scalar, point: *const provider.Affine, secrecy: provider.Secrecy, random: provider.Rng) ?provider.Failure {
    if (!counting) return .unavailable;
    const start = counter.read();
    const failure = adapter.deployed_run(out, scalar, point, secrecy, random);
    const cycles = counter.read() -% start;
    defer microzig.board.feed_bootloader_fallback();
    if (failure) |f| switch (f) {
        // Step 1 refused: no whole multiplication was made.
        .rng_failed => return failure,
        else => {},
    };
    const stats = whole_usage.getPtr(secrecy);
    stats.calls += 1;
    stats.last_cycles = cycles;
    stats.max_cycles = @max(stats.max_cycles, cycles);
    if (failure) |f| {
        if (f == .hardware_fault) stats.faults += 1;
    }
    return failure;
}

/// The counters so far, read around a counted pass of the qualification.
pub const Tally = struct {
    hooks: u32,
    hook_faults: u32,
    whole: std.EnumArray(provider.Secrecy, WholeUsage),
};

pub fn tally() Tally {
    var faults: u32 = 0;
    for (std.enums.values(Kind)) |kind| faults += usage.get(kind).faults;
    return .{
        .hooks = usage.get(.double_jac).calls + usage.get(.add_mixed).calls + usage.get(.normalize_jac).calls,
        .hook_faults = faults,
        .whole = whole_usage,
    };
}

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    return comptime bytes: {
        var result: [text.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&result, text) catch unreachable;
        break :bytes result;
    };
}

fn mpi_matches(value: *const c.mbedtls_mpi, expected: *const [32]u8) bool {
    var bytes: [32]u8 = undefined;
    return c.mbedtls_mpi_write_binary(value, &bytes, bytes.len) == 0 and std.mem.eql(u8, &bytes, expected);
}

fn rng(_: ?*anyopaque, buf: [*c]u8, len: usize) callconv(.c) c_int {
    const deadline = nrf.time.get_time_since_boot().add_duration(.from_us(1_000_000));
    nrf.rng.fill(buf[0..len], .enabled, deadline) catch return c.MBEDTLS_ERR_ECP_RANDOM_FAILED;
    if (comptime crypto.cc310_trng == .harvest) {
        _ = cc310.trng.mix(buf[0..len]);
    } else if (comptime crypto.cc310_trng == .collect) {
        cc310.trng.xor_fill(buf[0..len], deadline) catch return c.MBEDTLS_ERR_ECP_RANDOM_FAILED;
    }
    return 0;
}

// NIST CAVP SHA256ShortMsg.rsp (Len = 256) and SHA256LongMsg.rsp
// (Len = 1304), SHA Test Vectors for Hashing Byte-Oriented Messages.
const sha_short = hex("09fc1accc230a205e4a208e64a8f204291f581a12756392da4b8c0cf5ef02b95");
const sha_short_digest = hex("4f44c1c7fbebb6f9601829f3897bfd650c56fa07844be76489076356ac1886a4");
const sha_long = hex("451101250ec6f26652249d59dc974b7361d571a8101cdfd36aba3b5854d3ae086b5fdd4597721b66e3c0dc5d8c606d9657d0e323283a5217d1f53f2f284f57b85c8a61ac8924711f895c5ed90ef17745ed2d728abd22a5f7a13479a462d71b56c19a74a40b655c58edfe0a188ad2cf46cbf30524f65d423c837dd1ff2bf462ac4198007345bb44dbb7b1c861298cdf61982a833afc728fae1eda2f87aa2c9480858bec");
const sha_long_digest = hex("3c593aa539fdcdae516cdf2f15000f6634185c88f505b39775fb9ab137a10aa2");

fn result_is(comp: []const u8, actual: c_int, expected: c_int, comptime print: anytype) bool {
    if (actual == expected) return true;
    print("CC310 {s} returned {d}, expected {d}\r\n", .{ comp, actual, expected });
    return false;
}

fn bytes_match(comp: []const u8, actual: []const u8, expected: []const u8, comptime print: anytype) bool {
    if (std.mem.eql(u8, actual, expected)) return true;
    const mismatch = for (actual, expected, 0..) |got, want, i| {
        if (got != want) break i;
    } else unreachable;
    print("CC310 {s} byte {d} observed 0x{x:0>2}, expected 0x{x:0>2}\r\n", .{
        comp, mismatch, actual[mismatch], expected[mismatch],
    });
    return false;
}

fn vector_mpi_matches(comp: []const u8, mpi: *const c.mbedtls_mpi, want: *const [32]u8, comptime print: anytype) bool {
    var bytes: [32]u8 = undefined;
    return result_is(comp, c.mbedtls_mpi_write_binary(mpi, &bytes, bytes.len), 0, print) and bytes_match(comp, &bytes, want, print);
}

fn sha_kat(comptime print: anytype) bool {
    var result: [32]u8 = undefined;
    if (!result_is("SHA-256 short flash", c.mbedtls_sha256(&sha_short, sha_short.len, &result, 0), 0, print) or
        !bytes_match("SHA-256 short flash digest", &result, &sha_short_digest, print)) return false;
    if (!result_is("SHA-256 long flash", c.mbedtls_sha256(&sha_long, sha_long.len, &result, 0), 0, print) or
        !bytes_match("SHA-256 long flash digest", &result, &sha_long_digest, print)) return false;
    return sha_ram_kat("short", sha_short, &sha_short_digest, print) and
        sha_ram_kat("long", sha_long, &sha_long_digest, print);
}

fn sha_ram_kat(comptime name: []const u8, input: anytype, expected: *const [32]u8, comptime print: anytype) bool {
    var ram = input;
    // The volatile barrier keeps the RAM input distinguishable from the flash case.
    asm volatile (""
        :
        : [ram] "r" (&ram),
        : .{ .memory = true });
    var result: [32]u8 = undefined;
    return result_is("SHA-256 " ++ name ++ " RAM", c.mbedtls_sha256(&ram, ram.len, &result, 0), 0, print) and
        bytes_match("SHA-256 " ++ name ++ " RAM digest", &result, expected, print);
}

// NIST CAVP KAS_ECC_CDH_PrimitiveTest.txt [P-256], COUNT = 0.
pub const cdh_secret = hex("7d7dc5f71eb29ddaf80d6214632eeae03d9058af1fb6d22ed80badb62bc1a534");
pub const cdh_qx = hex("700c48f77f56584c5cc632ca65640db91b6bacce3a4df6b42ce7cc838833d287");
pub const cdh_qy = hex("db71e509e3fd9b060ddb20ba5c51dcc5948d46fbf640dfe0441782cab85fa4ac");
pub const cdh_shared = hex("46fc62106420ff012e54a434fbdd2d25ccc5852060561e68040dd7778997bd7b");
const cdh_peer = [1]u8{4} ++ cdh_qx ++ cdh_qy;

fn ecdh_kat(group: *c.mbedtls_ecp_group, comptime print: anytype) bool {
    const px = hex("ead218590119e8876b29146ff89ca61770c4edbbf97d38ce385ed281d8a6b230");
    const py = hex("28af61281fd35e2fa7002523acc85a429cb06ee6648325389f59edfce1405141");
    var d: c.mbedtls_mpi = undefined;
    var p: c.mbedtls_ecp_point = undefined;
    var q: c.mbedtls_ecp_point = undefined;
    c.mbedtls_mpi_init(&d);
    defer c.mbedtls_mpi_free(&d);
    c.mbedtls_ecp_point_init(&p);
    defer c.mbedtls_ecp_point_free(&p);
    c.mbedtls_ecp_point_init(&q);
    defer c.mbedtls_ecp_point_free(&q);
    return result_is("ECC CDH private scalar import", c.mbedtls_mpi_read_binary(&d, &cdh_secret, cdh_secret.len), 0, print) and
        result_is("ECC CDH peer import", c.mbedtls_ecp_point_read_binary(group, &q, &cdh_peer, cdh_peer.len), 0, print) and
        result_is("ECC CDH base multiplication", c.mbedtls_ecp_mul(group, &p, &d, &group.G, rng, null), 0, print) and
        vector_mpi_matches("ECC CDH public X", &p.X, &px, print) and vector_mpi_matches("ECC CDH public Y", &p.Y, &py, print) and
        result_is("ECC CDH shared multiplication", c.mbedtls_ecp_mul(group, &p, &d, &q, rng, null), 0, print) and
        vector_mpi_matches("ECC CDH shared X", &p.X, &cdh_shared, print);
}

const Bound = enum { zero, one, one_wide, minus_one, order_less_one, order, order_plus_one, all_ones, two_to_256 };

/// The first nonzero status of calls evaluated in order.
fn first_error(statuses: []const c_int) c_int {
    for (statuses) |status| if (status != 0) return status;
    return 0;
}

fn bound_scalar(d: *c.mbedtls_mpi, order: *const c.mbedtls_mpi, bound: Bound) c_int {
    return switch (bound) {
        .zero => c.mbedtls_mpi_lset(d, 0),
        .one => c.mbedtls_mpi_lset(d, 1),
        .one_wide => first_error(&.{ c.mbedtls_mpi_lset(d, 1), c.mbedtls_mpi_grow(d, 3 * order.n) }),
        .minus_one => c.mbedtls_mpi_lset(d, -1),
        .order_less_one => c.mbedtls_mpi_sub_int(d, order, 1),
        .order => c.mbedtls_mpi_copy(d, order),
        .order_plus_one => c.mbedtls_mpi_add_int(d, order, 1),
        .all_ones => first_error(&.{ c.mbedtls_mpi_lset(d, 1), c.mbedtls_mpi_shift_l(d, 256), c.mbedtls_mpi_sub_int(d, d, 1) }),
        .two_to_256 => first_error(&.{ c.mbedtls_mpi_lset(d, 1), c.mbedtls_mpi_shift_l(d, 256) }),
    };
}

/// The dispatcher's scalar check on the board's 32-bit limbs: every boundary scalar of a peer
/// multiplication gets upstream `mbedtls_ecp_check_privkey`'s verdict and error code, and an
/// accepted one the software result.
fn scalar_bounds_kat(group: *c.mbedtls_ecp_group, comptime print: anytype) bool {
    var peer: c.mbedtls_ecp_point = undefined;
    var out: c.mbedtls_ecp_point = undefined;
    var want: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&peer);
    defer c.mbedtls_ecp_point_free(&peer);
    c.mbedtls_ecp_point_init(&out);
    defer c.mbedtls_ecp_point_free(&out);
    c.mbedtls_ecp_point_init(&want);
    defer c.mbedtls_ecp_point_free(&want);
    if (!result_is("scalar bounds peer import", c.mbedtls_ecp_point_read_binary(group, &peer, &cdh_peer, cdh_peer.len), 0, print))
        return false;
    for (std.enums.values(Bound)) |bound| {
        var d: c.mbedtls_mpi = undefined;
        c.mbedtls_mpi_init(&d);
        defer c.mbedtls_mpi_free(&d);
        if (!result_is(@tagName(bound), bound_scalar(&d, &group.N, bound), 0, print)) return false;
        const privkey = c.mbedtls_ecp_check_privkey(group, &d);
        const valid = switch (bound) {
            .one, .one_wide, .order_less_one => true,
            else => false,
        };
        if (!result_is(@tagName(bound), privkey, if (valid) 0 else c.MBEDTLS_ERR_ECP_INVALID_KEY, print) or
            !result_is(@tagName(bound), c.mbedtls_ecp_mul(group, &out, &d, &peer, rng, null), privkey, print))
            return false;
        if (!valid) continue;
        if (!result_is(@tagName(bound), microzig_sw_ecp_mul(group, &want, &d, &peer, rng, null), 0, print) or
            !result_is(@tagName(bound), c.mbedtls_ecp_point_cmp(&out, &want), 0, print))
            return false;
    }
    return true;
}

const PointBound = enum {
    generator,
    peer,
    wide,
    zero_x,
    negative_zero_x,
    x_prime,
    y_prime,
    x_two_to_256,
    off_curve,
    infinity,
    z_two,
    z_minus_one,
    negative_x,
    negative_y,
};

/// (0, sqrt(b)) is on P-256: b is a square mod p.
const zero_x_y = hex("66485c780e2f83d72433bd5d84a06bb6541c2af31dae871728bf856a174f93f4");

fn bound_point(pt: *c.mbedtls_ecp_point, group: *const c.mbedtls_ecp_group, peer: *const c.mbedtls_ecp_point, bound: PointBound) c_int {
    const wide = 3 * group.P.n;
    const copied = c.mbedtls_ecp_copy(pt, if (bound == .generator) &group.G else peer);
    if (copied != 0) return copied;
    switch (bound) {
        .generator, .peer => return 0,
        .wide => return first_error(&.{ c.mbedtls_mpi_grow(&pt.X, wide), c.mbedtls_mpi_grow(&pt.Y, wide), c.mbedtls_mpi_grow(&pt.Z, wide) }),
        .zero_x, .negative_zero_x => {
            const rc = first_error(&.{ c.mbedtls_mpi_read_binary(&pt.Y, &zero_x_y, zero_x_y.len), c.mbedtls_mpi_lset(&pt.X, 0) });
            if (bound == .negative_zero_x) pt.X.s = -1;
            return rc;
        },
        .x_prime => return c.mbedtls_mpi_copy(&pt.X, &group.P),
        .y_prime => return c.mbedtls_mpi_copy(&pt.Y, &group.P),
        .x_two_to_256 => {
            var high: c.mbedtls_mpi = undefined;
            c.mbedtls_mpi_init(&high);
            defer c.mbedtls_mpi_free(&high);
            return first_error(&.{ c.mbedtls_mpi_lset(&high, 1), c.mbedtls_mpi_shift_l(&high, 256), c.mbedtls_mpi_add_mpi(&pt.X, &pt.X, &high) });
        },
        .off_curve => return c.mbedtls_mpi_sub_int(&pt.Y, &pt.Y, 1),
        .infinity => return c.mbedtls_mpi_lset(&pt.Z, 0),
        .z_two => return c.mbedtls_mpi_lset(&pt.Z, 2),
        .z_minus_one => return c.mbedtls_mpi_lset(&pt.Z, -1),
        .negative_x => pt.X.s = -1,
        .negative_y => pt.Y.s = -1,
    }
    return 0;
}

/// The dispatcher's point check on the board's 32-bit limbs: every boundary point of a
/// multiplication gets upstream `mbedtls_ecp_check_pubkey`'s verdict and error code, an
/// accepted one the software result, and a rejected one leaves the output unchanged.
fn point_bounds_kat(group: *c.mbedtls_ecp_group, comptime print: anytype) bool {
    var peer: c.mbedtls_ecp_point = undefined;
    var out: c.mbedtls_ecp_point = undefined;
    var want: c.mbedtls_ecp_point = undefined;
    var five: c.mbedtls_mpi = undefined;
    c.mbedtls_ecp_point_init(&peer);
    defer c.mbedtls_ecp_point_free(&peer);
    c.mbedtls_ecp_point_init(&out);
    defer c.mbedtls_ecp_point_free(&out);
    c.mbedtls_ecp_point_init(&want);
    defer c.mbedtls_ecp_point_free(&want);
    c.mbedtls_mpi_init(&five);
    defer c.mbedtls_mpi_free(&five);
    if (!result_is("point bounds peer import", c.mbedtls_ecp_point_read_binary(group, &peer, &cdh_peer, cdh_peer.len), 0, print) or
        !result_is("point bounds scalar", c.mbedtls_mpi_lset(&five, 5), 0, print))
        return false;
    for (std.enums.values(PointBound)) |bound| {
        var pt: c.mbedtls_ecp_point = undefined;
        c.mbedtls_ecp_point_init(&pt);
        defer c.mbedtls_ecp_point_free(&pt);
        if (!result_is(@tagName(bound), bound_point(&pt, group, &peer, bound), 0, print)) return false;
        const pubkey = c.mbedtls_ecp_check_pubkey(group, &pt);
        const valid = switch (bound) {
            .generator, .peer, .wide, .zero_x, .negative_zero_x => true,
            else => false,
        };
        if (!result_is(@tagName(bound), pubkey, if (valid) 0 else c.MBEDTLS_ERR_ECP_INVALID_KEY, print) or
            !result_is(@tagName(bound), c.mbedtls_ecp_copy(&out, &peer), 0, print) or
            !result_is(@tagName(bound), c.mbedtls_ecp_mul(group, &out, &five, &pt, rng, null), pubkey, print))
            return false;
        if (!valid) {
            if (!result_is(@tagName(bound), c.mbedtls_ecp_point_cmp(&out, &peer), 0, print)) return false;
            continue;
        }
        if (!result_is(@tagName(bound), microzig_sw_ecp_mul(group, &want, &five, &pt, rng, null), 0, print) or
            !result_is(@tagName(bound), c.mbedtls_ecp_point_cmp(&out, &want), 0, print))
            return false;
    }
    return true;
}

fn compare_ecdh(group: *c.mbedtls_ecp_group, whole: bool, comptime print: anytype) bool {
    const was_comparing = comparing;
    comparing = true;
    defer comparing = was_comparing;

    var d: c.mbedtls_mpi = undefined;
    c.mbedtls_mpi_init(&d);
    defer c.mbedtls_mpi_free(&d);
    var q: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&q);
    defer c.mbedtls_ecp_point_free(&q);

    const rounds = 4;
    var inputs = std.Random.DefaultPrng.init(0xec0d);
    for (0..rounds) |round| {
        // A new scalar and peer point each round, with the shared X computed in software.
        const drawn = ecdh_inputs.round(inputs.random());
        if (!result_is("ecdh_shared scalar import", c.mbedtls_mpi_read_binary(&d, &drawn.scalar, drawn.scalar.len), 0, print) or
            !result_is("ecdh_shared peer import", c.mbedtls_ecp_point_read_binary(group, &q, &drawn.peer, drawn.peer.len), 0, print))
            return false;
        const random = std.Random.DefaultPrng.init(0xcd00 + round);
        if (!point_compare(group, &drawn.shared_x, "ecdh_shared", .shared, whole, .{ &d, &q, random }, print)) return false;
    }
    print("CC310 ecdh_shared n={d} matched\r\n", .{rounds});
    return true;
}

fn ecdsa_kat(group: *c.mbedtls_ecp_group, comptime print: anytype) bool {
    // RFC 6979 A.2.5, SHA-256, message "sample".
    const secret = hex("c9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721");
    const want_r = hex("efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716");
    const want_s = hex("f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8");
    var d: c.mbedtls_mpi = undefined;
    var r: c.mbedtls_mpi = undefined;
    var s: c.mbedtls_mpi = undefined;
    var q: c.mbedtls_ecp_point = undefined;
    var digest: [32]u8 = undefined;
    c.mbedtls_mpi_init(&d);
    defer c.mbedtls_mpi_free(&d);
    c.mbedtls_mpi_init(&r);
    defer c.mbedtls_mpi_free(&r);
    c.mbedtls_mpi_init(&s);
    defer c.mbedtls_mpi_free(&s);
    c.mbedtls_ecp_point_init(&q);
    defer c.mbedtls_ecp_point_free(&q);
    return result_is("RFC 6979 message hash", c.mbedtls_sha256("sample", 6, &digest, 0), 0, print) and
        result_is("RFC 6979 private scalar import", c.mbedtls_mpi_read_binary(&d, &secret, secret.len), 0, print) and
        result_is("RFC 6979 sign", c.mbedtls_ecdsa_sign_det_ext(group, &r, &s, &d, &digest, digest.len, c.MBEDTLS_MD_SHA256, rng, null), 0, print) and
        vector_mpi_matches("RFC 6979 r", &r, &want_r, print) and vector_mpi_matches("RFC 6979 s", &s, &want_s, print) and
        result_is("RFC 6979 public multiplication", c.mbedtls_ecp_mul(group, &q, &d, &group.G, rng, null), 0, print) and
        result_is("RFC 6979 verify", c.mbedtls_ecdsa_verify(group, &digest, digest.len, &q, &r, &s), 0, print);
}

fn sigver_kat(group: *c.mbedtls_ecp_group, comptime print: anytype) bool {
    // NIST CAVP 186-3 SigVer.rsp [P-256,SHA-256], first passing case.
    const msg = hex("e1130af6a38ccb412a9c8d13e15dbfc9e69a16385af3c3f1e5da954fd5e7c45fd75e2b8c36699228e92840c0562fbf3772f07e17f1add56588dd45f7450e1217ad239922dd9c32695dc71ff2424ca0dec1321aa47064a044b7fe3c2b97d03ce470a592304c5ef21eed9f93da56bb232d1eeb0035f9bf0dfafdcc4606272b20a3");
    const q = hex("04e424dc61d4bb3cb7ef4344a7f8957a0c5134e16f7a67c074f82e6e12f49abf3c970eed7aa2bc48651545949de1dddaf0127e5965ac85d1243d6f60e7dfaee927");
    const r = hex("bf96b99aa49c705c910be33142017c642ff540c76349b9dab72f981fd9347f4f");
    const s = hex("17c55095819089c2e03b9cd415abdf12444e323075d98f31920b9e0f57ec871c");
    var point: c.mbedtls_ecp_point = undefined;
    var mr: c.mbedtls_mpi = undefined;
    var ms: c.mbedtls_mpi = undefined;
    var digest: [32]u8 = undefined;
    c.mbedtls_ecp_point_init(&point);
    defer c.mbedtls_ecp_point_free(&point);
    c.mbedtls_mpi_init(&mr);
    defer c.mbedtls_mpi_free(&mr);
    c.mbedtls_mpi_init(&ms);
    defer c.mbedtls_mpi_free(&ms);
    if (!result_is("SigVer message hash", c.mbedtls_sha256(&msg, msg.len, &digest, 0), 0, print) or
        !result_is("SigVer public key import", c.mbedtls_ecp_point_read_binary(group, &point, &q, q.len), 0, print) or
        !result_is("SigVer r import", c.mbedtls_mpi_read_binary(&mr, &r, r.len), 0, print) or
        !result_is("SigVer s import", c.mbedtls_mpi_read_binary(&ms, &s, s.len), 0, print) or
        !result_is("SigVer valid digest", c.mbedtls_ecdsa_verify(group, &digest, digest.len, &point, &mr, &ms), 0, print)) return false;
    digest[0] ^= 1;
    return result_is("SigVer altered digest", c.mbedtls_ecdsa_verify(group, &digest, digest.len, &point, &mr, &ms), c.MBEDTLS_ERR_ECP_VERIFY_FAILED, print);
}

fn hmac_hkdf_kat(comptime print: anytype) bool {
    // RFC 4231 §4.2 and RFC 5869 A.1.
    const key: [20]u8 = @splat(0x0b);
    const mac = hex("b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7");
    const ikm: [22]u8 = @splat(0x0b);
    const salt = hex("000102030405060708090a0b0c");
    const info = hex("f0f1f2f3f4f5f6f7f8f9");
    const expected = hex("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865");
    const md = c.mbedtls_md_info_from_type(c.MBEDTLS_MD_SHA256);
    var digest: [32]u8 = undefined;
    var okm: [42]u8 = undefined;
    return result_is("RFC 4231 HMAC", c.mbedtls_md_hmac(md, &key, key.len, "Hi There", 8, &digest), 0, print) and
        bytes_match("RFC 4231 digest", &digest, &mac, print) and
        result_is("RFC 5869 HKDF", c.mbedtls_hkdf(md, &salt, salt.len, &ikm, ikm.len, &info, info.len, &okm, okm.len), 0, print) and
        bytes_match("RFC 5869 output", &okm, &expected, print);
}

fn ShaApi(comptime software: bool) type {
    return struct {
        const init = if (software) microzig_ref_sha256_init else c.mbedtls_sha256_init;
        const free = if (software) microzig_ref_sha256_free else c.mbedtls_sha256_free;
        const starts = if (software) microzig_ref_sha256_starts else c.mbedtls_sha256_starts;
        const update = if (software) microzig_ref_sha256_update else c.mbedtls_sha256_update;
        const finish = if (software) microzig_ref_sha256_finish else c.mbedtls_sha256_finish;
        const clone = if (software) microzig_ref_sha256_clone else c.mbedtls_sha256_clone;
    };
}

fn stream(comptime Api: type, input: []const u8, out: *[32]u8) bool {
    var ctx: c.mbedtls_sha256_context = undefined;
    Api.init(&ctx);
    defer Api.free(&ctx);
    return Api.starts(&ctx, 0) == 0 and Api.update(&ctx, input.ptr, 17) == 0 and
        Api.update(&ctx, input[17..].ptr, input.len - 17) == 0 and Api.finish(&ctx, out) == 0;
}

fn interleaved_streams(comptime Api: type, input: *const [192]u8, out: *[2][32]u8) bool {
    var original: c.mbedtls_sha256_context = undefined;
    var snapshot: c.mbedtls_sha256_context = undefined;
    Api.init(&original);
    defer Api.free(&original);
    Api.init(&snapshot);
    defer Api.free(&snapshot);
    if (Api.starts(&original, 0) != 0 or Api.update(&original, input, 80) != 0) return false;
    Api.clone(&snapshot, &original);
    return Api.update(&original, input[80..].ptr, 32) == 0 and
        Api.update(&snapshot, input[112..].ptr, 80) == 0 and
        Api.update(&original, input[112..].ptr, 40) == 0 and
        Api.finish(&original, &out[0]) == 0 and Api.finish(&snapshot, &out[1]) == 0;
}

/// One SHA-256 consumer in the two passes of Deployed work: its hook count from a counted pass,
/// then its cycles from a timed pass on the same inputs with the adapter deployed.
fn sha_passes(comptime software: bool, comptime consumer: anytype, args: anytype) ?u32 {
    const was_comparing = comparing;
    comparing = false;
    defer comparing = was_comparing;
    const before = usage.get(.sha256).calls;
    if (!@call(.auto, consumer, args)) return null;
    if ((usage.get(.sha256).calls != before) == software) return null;
    leave_counted();
    const start = counter.read();
    const ok = @call(.auto, consumer, args);
    const cycles = counter.read() -% start;
    enter_counted();
    microzig.board.feed_bootloader_fallback();
    return if (ok) cycles else null;
}

fn compress(comptime software: bool, state: *[8]u32, input: *const [64]u8) bool {
    return if (software) microzig_ref_sha256_block(state, input) == 0 else adapter.block(state, input) == null;
}

/// The compression in the two passes, through the fourth adapter on the hardware side; the timed
/// pass starts from the same state and must give the counted pass's result.
fn block_passes(comptime software: bool, initial: [8]u32, input: *const [64]u8, out: *[8]u32) ?u32 {
    const was_comparing = comparing;
    comparing = false;
    defer comparing = was_comparing;
    const before = usage.get(.sha256).calls;
    out.* = initial;
    if (!compress(software, out, input)) return null;
    if ((usage.get(.sha256).calls != before) == software) return null;
    const counted = out.*;
    out.* = initial;
    leave_counted();
    const start = counter.read();
    const ok = compress(software, out, input);
    const cycles = counter.read() -% start;
    enter_counted();
    microzig.board.feed_bootloader_fallback();
    return if (ok and std.meta.eql(counted, out.*)) cycles else null;
}

fn hmac(comptime software: bool, md: ?*const c.mbedtls_md_info_t, key: []const u8, msg: []const u8, out: *[32]u8) bool {
    const run_hmac = if (software) microzig_ref_md_hmac else c.mbedtls_md_hmac;
    return run_hmac(md, key.ptr, key.len, msg.ptr, msg.len, out) == 0;
}

fn hkdf(comptime software: bool, md: ?*const c.mbedtls_md_info_t, salt: []const u8, key: []const u8, info: []const u8, out: *[80]u8) bool {
    const run_hkdf = if (software) microzig_ref_hkdf else c.mbedtls_hkdf;
    return run_hkdf(md, salt.ptr, salt.len, key.ptr, key.len, info.ptr, info.len, out, out.len) == 0;
}

/// Byte comparisons on the comparing path, untimed, then the figures in the two passes of
/// Deployed work on the same inputs (Test plan, Hardware against software).
fn compare_sha_consumers(comptime print: anytype) bool {
    const rounds = 8;
    const md = c.mbedtls_md_info_from_type(c.MBEDTLS_MD_SHA256);
    var totals: [2][6]u32 = @splat(@splat(0));
    var inputs = std.Random.DefaultPrng.init(0x310);
    for (0..rounds) |i| {
        var input: [192]u8 = undefined;
        inputs.random().bytes(&input);
        var blocks: [2][8]u32 = undefined;
        var single: [2][32]u8 = undefined;
        var multi: [2][32]u8 = undefined;
        var macs: [2][32]u8 = undefined;
        var keys: [2][80]u8 = undefined;
        var interleaved: [2][2][32]u8 = undefined;
        const initial = std.mem.bytesToValue([8]u32, input[64..96]);
        const key = input[96 .. 113 + 8 * i];
        const salt = input[32..72];
        const info = input[0 .. 7 + 5 * i];
        const msg = input[0 .. 17 + 19 * i];
        {
            comparing = true;
            defer comparing = false;
            blocks = .{ initial, initial };
            NoHarvest.hash.block(&blocks[0], input[0..64]) catch return false;
            if (microzig.chip.peripherals.CRYPTOCELL.ENABLE.raw != 0) return false;
            if (!compress(true, &blocks[1], input[0..64])) return false;
            inline for (0..2) |index| {
                const software = index != 0;
                const before = usage.get(.sha256).comparison_calls;
                if (!stream(ShaApi(software), input[0 .. 24 + i], &single[index]) or
                    !stream(ShaApi(software), input[0 .. 100 + 9 * i], &multi[index]) or
                    !hmac(software, md, key, msg, &macs[index]) or
                    !hkdf(software, md, salt, key, info, &keys[index]) or
                    !interleaved_streams(ShaApi(software), &input, &interleaved[index])) return false;
                const after = usage.get(.sha256).comparison_calls;
                if (!software and after == before or software and after != before) return false;
            }
            if (!sha_outputs_match(blocks, single, multi, macs, keys, interleaved)) return false;
        }
        inline for (0..2) |index| {
            const software = index != 0;
            totals[index][4] += block_passes(software, initial, input[0..64], &blocks[index]) orelse return false;
            totals[index][0] += sha_passes(software, stream, .{ ShaApi(software), input[0 .. 24 + i], &single[index] }) orelse return false;
            totals[index][1] += sha_passes(software, stream, .{ ShaApi(software), input[0 .. 100 + 9 * i], &multi[index] }) orelse return false;
            totals[index][2] += sha_passes(software, hmac, .{ software, md, key, msg, &macs[index] }) orelse return false;
            totals[index][3] += sha_passes(software, hkdf, .{ software, md, salt, key, info, &keys[index] }) orelse return false;
            totals[index][5] += sha_passes(software, interleaved_streams, .{ ShaApi(software), &input, &interleaved[index] }) orelse return false;
        }
        if (!sha_outputs_match(blocks, single, multi, macs, keys, interleaved)) return false;
    }
    for ([_][]const u8{ "SHA256 single-block", "SHA256 multi-block", "HMAC", "HKDF" }, 0..) |label, i|
        print("CC310 {s} n={d} hw_cycles={d} software_cycles={d}\r\n", .{ label, rounds, totals[0][i], totals[1][i] });
    print("CC310 SHA256 cloned and interleaved n={d} hw_cycles={d} software_cycles={d}\r\n", .{ rounds, totals[0][5], totals[1][5] });
    print("CC310 SHA256 compression n={d} hw_cycles={d} mbedtls_smaller_cycles={d}\r\n", .{ rounds, totals[0][4], totals[1][4] });
    return true;
}

fn sha_outputs_match(blocks: [2][8]u32, single: [2][32]u8, multi: [2][32]u8, macs: [2][32]u8, keys: [2][80]u8, interleaved: [2][2][32]u8) bool {
    return std.meta.eql(blocks[0], blocks[1]) and std.mem.eql(u8, &single[0], &single[1]) and
        std.mem.eql(u8, &multi[0], &multi[1]) and std.mem.eql(u8, &macs[0], &macs[1]) and
        std.mem.eql(u8, &keys[0], &keys[1]) and std.meta.eql(interleaved[0], interleaved[1]);
}

fn replay_rng(context: ?*anyopaque, buf: [*c]u8, len: usize) callconv(.c) c_int {
    const prng: *std.Random.DefaultPrng = @ptrCast(@alignCast(context.?));
    prng.random().bytes(buf[0..len]);
    return 0;
}

fn sign_sample(group: *c.mbedtls_ecp_group, d: *c.mbedtls_mpi, digest: *const [32]u8, seed: usize, software: bool, bytes: *[2][32]u8) bool {
    var r: c.mbedtls_mpi = undefined;
    var s: c.mbedtls_mpi = undefined;
    c.mbedtls_mpi_init(&r);
    defer c.mbedtls_mpi_free(&r);
    c.mbedtls_mpi_init(&s);
    defer c.mbedtls_mpi_free(&s);
    var random = std.Random.DefaultPrng.init(seed);
    const sign = if (software) &microzig_ref_ecdsa_sign_det_ext else &c.mbedtls_ecdsa_sign_det_ext;
    const rc = sign(group, &r, &s, d, digest, digest.len, c.MBEDTLS_MD_SHA256, replay_rng, &random);
    return rc == 0 and c.mbedtls_mpi_write_binary(&r, &bytes[0], 32) == 0 and
        c.mbedtls_mpi_write_binary(&s, &bytes[1], 32) == 0;
}

/// Signing and verification on the hardware route and the software reference, byte for byte, on
/// the comparing path; untimed (the figures are the qualification's).
fn compare_signatures(group: *c.mbedtls_ecp_group, comptime print: anytype) bool {
    comparing = true;
    defer comparing = false;
    var d: c.mbedtls_mpi = undefined;
    var digest: [32]u8 = undefined;
    var q: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&q);
    defer c.mbedtls_ecp_point_free(&q);
    c.mbedtls_mpi_init(&d);
    defer c.mbedtls_mpi_free(&d);
    var reference_group: c.mbedtls_ecp_group = undefined;
    c.mbedtls_ecp_group_init(&reference_group);
    defer c.mbedtls_ecp_group_free(&reference_group);
    if (c.mbedtls_ecp_group_load(&reference_group, c.MBEDTLS_ECP_DP_SECP256R1) != 0) return false;

    const rounds = 4;
    var inputs = std.Random.DefaultPrng.init(0x6979);
    for (0..rounds) |round| {
        if (c.mbedtls_ecp_gen_privkey(group, &d, replay_rng, &inputs) != 0) return false;
        inputs.random().bytes(&digest);
        var signatures: [2][2][32]u8 = undefined;
        for ([_]bool{ false, true }) |software| {
            const selected_group = if (software) &reference_group else group;
            if (!sign_sample(selected_group, &d, &digest, 0x310 + round, software, &signatures[@intFromBool(software)])) return false;
            microzig.board.feed_bootloader_fallback();
        }
        if (!std.meta.eql(signatures[0], signatures[1])) return false;
        if (c.mbedtls_ecp_mul(group, &q, &d, &group.G, replay_rng, &inputs) != 0) return false;
        var r: c.mbedtls_mpi = undefined;
        var s: c.mbedtls_mpi = undefined;
        c.mbedtls_mpi_init(&r);
        defer c.mbedtls_mpi_free(&r);
        c.mbedtls_mpi_init(&s);
        defer c.mbedtls_mpi_free(&s);
        if (c.mbedtls_mpi_read_binary(&r, &signatures[0][0], 32) != 0 or
            c.mbedtls_mpi_read_binary(&s, &signatures[0][1], 32) != 0) return false;
        for ([_]bool{ false, true }) |software| {
            const selected_group = if (software) &reference_group else group;
            const verify = if (software) &microzig_ref_ecdsa_verify else &c.mbedtls_ecdsa_verify;
            if (verify(selected_group, &digest, digest.len, &q, &r, &s) != 0) return false;
            digest[0] ^= 1;
            defer digest[0] ^= 1;
            if (verify(selected_group, &digest, digest.len, &q, &r, &s) != c.MBEDTLS_ERR_ECP_VERIFY_FAILED) return false;
            microzig.board.feed_bootloader_fallback();
        }
    }
    print("CC310 ECDSA sign and verify n={d} matched\r\n", .{rounds});
    return true;
}

fn point_matches(group: *const c.mbedtls_ecp_group, point: *const c.mbedtls_ecp_point, want: std.crypto.ecc.P256) bool {
    var bytes: [65]u8 = undefined;
    var len: usize = 0;
    if (c.mbedtls_ecp_point_write_binary(group, point, c.MBEDTLS_ECP_PF_UNCOMPRESSED, &len, &bytes, bytes.len) != 0)
        return false;
    if (want.z.isZero()) return len == 1 and bytes[0] == 0;
    return len == bytes.len and std.mem.eql(u8, &bytes, &want.toUncompressedSec1());
}

fn report_point_counts(comptime print: anytype, label: []const u8, before: std.EnumArray(Kind, Usage)) bool {
    const doubles = usage.get(.double_jac).total_calls() - before.get(.double_jac).total_calls();
    const adds = usage.get(.add_mixed).total_calls() - before.get(.add_mixed).total_calls();
    const normalizes = usage.get(.normalize_jac).total_calls() - before.get(.normalize_jac).total_calls();
    print("CC310 {s} doubles={d} adds={d} normalizes={d}\r\n", .{ label, doubles, adds, normalizes });
    return doubles != 0 and adds != 0 and normalizes != 0;
}

pub fn hold_sample(comptime harvest: bool, clock: anytype, trng: anytype, comptime operation: anytype, args: anytype) struct { c_int, u32, bool } {
    const before = if (harvest) sample: {
        var discarded: [32]u8 = @splat(0);
        _ = trng.mix(&discarded);
        std.crypto.secureZero(u8, &discarded);
        break :sample trng.health();
    } else {};
    const start = clock.read();
    const result = @call(.auto, operation, args);
    const cycles = clock.read() -% start;
    const collected = if (harvest)
        before.buffered == 0 and trng.health().harvested > before.harvested
    else
        true;
    return .{ result, cycles, collected };
}

fn production_hold(comptime operation: anytype, args: anytype) struct { c_int, u32, bool } {
    const was_comparing = comparing;
    comparing = false;
    defer comparing = was_comparing;
    const harvest = crypto.cc310_trng == .harvest;
    return hold_sample(harvest, counter, if (harvest) cc310.trng else {}, operation, args);
}

/// Mirrors Mbed TLS ecdh_compute_shared_restartable with no restart context.
pub fn ecdh_shared(comptime api: type, group: anytype, output: anytype, scalar: anytype, point: anytype, random: *std.Random.DefaultPrng) c_int {
    return ecdh_shared_with(api, api.mbedtls_ecp_mul, group, output, scalar, point, random);
}

fn ecdh_shared_with(comptime api: type, comptime multiply: anytype, group: anytype, output: anytype, scalar: anytype, point: anytype, random: *std.Random.DefaultPrng) c_int {
    var product: api.mbedtls_ecp_point = undefined;
    api.mbedtls_ecp_point_init(&product);
    defer api.mbedtls_ecp_point_free(&product);
    const rc = multiply(group, &product, scalar, point, replay_rng, random);
    if (rc != 0) return rc;
    if (api.mbedtls_ecp_is_zero(&product) != 0) return api.MBEDTLS_ERR_ECP_BAD_INPUT_DATA;
    return api.mbedtls_mpi_copy(output, &product.X);
}

fn replay_ecdh(comptime multiply: anytype, group: *c.mbedtls_ecp_group, output: *c.mbedtls_mpi, scalar: *const c.mbedtls_mpi, point: *const c.mbedtls_ecp_point, seed: std.Random.DefaultPrng) c_int {
    var random = seed;
    return ecdh_shared_with(c, multiply, group, output, scalar, point, &random);
}

fn replay_mul(comptime multiply: anytype, group: *c.mbedtls_ecp_group, output: *c.mbedtls_ecp_point, scalar: *const c.mbedtls_mpi, point: *const c.mbedtls_ecp_point, seed: std.Random.DefaultPrng) c_int {
    var random = seed;
    return multiply(group, output, scalar, point, replay_rng, &random);
}

/// The hardware route and the software reference on the same inputs, byte for byte, on the
/// comparing path; untimed. `whole` is the hardware route's expectation at setting `whole` for a
/// multiplication by a peer point: one `secret` whole multiplication and no point hook.
fn point_compare(group: *c.mbedtls_ecp_group, expected: anytype, label: []const u8, comptime kind: enum { shared, mul, muladd }, whole: bool, args: anytype, comptime print: anytype) bool {
    var reference_group: c.mbedtls_ecp_group = undefined;
    c.mbedtls_ecp_group_init(&reference_group);
    defer c.mbedtls_ecp_group_free(&reference_group);
    if (c.mbedtls_ecp_group_load(&reference_group, c.MBEDTLS_ECP_DP_SECP256R1) != 0) return false;
    inline for ([_]bool{ false, true }) |software| {
        const selected_group = if (software) &reference_group else group;
        const shared = kind == .shared;
        const multiply = if (software) microzig_sw_ecp_mul else c.mbedtls_ecp_mul;
        const muladd = if (software) microzig_sw_ecp_muladd else c.mbedtls_ecp_muladd;
        var output: if (shared) c.mbedtls_mpi else c.mbedtls_ecp_point = undefined;
        if (shared) c.mbedtls_mpi_init(&output) else c.mbedtls_ecp_point_init(&output);
        defer if (shared) c.mbedtls_mpi_free(&output) else c.mbedtls_ecp_point_free(&output);
        const before = usage;
        const secret_before = whole_usage.get(.secret).calls;
        const rc = switch (kind) {
            .shared => @call(.auto, replay_ecdh, .{ multiply, selected_group, &output } ++ args),
            .mul => @call(.auto, replay_mul, .{ multiply, selected_group, &output } ++ args),
            .muladd => @call(.auto, muladd, .{ selected_group, &output } ++ args),
        };
        if (!result_is(label, rc, 0, print)) return false;
        const matches = if (shared)
            mpi_matches(&output, expected)
        else
            point_matches(group, &output, expected);
        const secret_calls = whole_usage.get(.secret).calls - secret_before;
        if (!matches or (software and (!std.meta.eql(before, usage) or secret_calls != 0))) return false;
        if (!software) {
            const counted = if (whole)
                secret_calls == 1 and std.meta.eql(before, usage)
            else
                secret_calls == 0 and report_point_counts(print, label, before);
            if (!counted) {
                print("CC310 {s} route counts differ: secret_whole={d} expected_whole={}\r\n", .{ label, secret_calls, whole });
                return false;
            }
        }
        microzig.board.feed_bootloader_fallback();
    }
    return true;
}

fn print_usage(label: []const u8, stats: std.EnumArray(Kind, Usage), comptime print: anytype) void {
    for (std.enums.values(Kind)) |kind| {
        const row = stats.get(kind);
        print("CC310 {s} {s} calls={d} faults={d} started={d} harvested={d} not_ready={d} full={d} max_cycles={d}\r\n", .{
            label, @tagName(kind), row.calls, row.faults, row.started, row.harvested, row.not_ready, row.full, row.max_cycles,
        });
    }
}

fn hold_point(group: *c.mbedtls_ecp_group, expected: std.crypto.ecc.P256, label: []const u8, comptime operation: anytype, args: anytype, comptime report: anytype, comptime print: anytype) void {
    first_fault = null;
    var output: c.mbedtls_ecp_point = undefined;
    c.mbedtls_ecp_point_init(&output);
    defer c.mbedtls_ecp_point_free(&output);
    const rc, const cycles, const collected = production_hold(operation, .{ group, &output } ++ args);
    const stats = finish_usage(&usage, Usage{});
    print_usage(label, stats, print);
    const ok = result_is(label, rc, 0, print) and cycles != 0 and collected and
        first_fault == null and point_matches(group, &output, expected);
    report(label, ok, cycles);
}

/// `whole` is the route setting's: there the multiply-add's peer term is one `secret` whole
/// multiplication.
fn measure_multiplications(group: *c.mbedtls_ecp_group, comptime holds: bool, whole: bool, comptime report: anytype, comptime print: anytype) void {
    comparing = true;
    defer comparing = false;
    var scalar: c.mbedtls_mpi = undefined;
    var p: c.mbedtls_ecp_point = undefined;
    c.mbedtls_mpi_init(&scalar);
    defer c.mbedtls_mpi_free(&scalar);
    c.mbedtls_ecp_point_init(&p);
    defer c.mbedtls_ecp_point_free(&p);
    var inputs = std.Random.DefaultPrng.init(0x256);
    if (c.mbedtls_ecp_gen_privkey(group, &scalar, replay_rng, &inputs) != 0) {
        report("ecp_generate_scalar", false, 0);
        return;
    }

    const P256 = std.crypto.ecc.P256;
    var scalar_bytes: [32]u8 = undefined;
    if (c.mbedtls_mpi_write_binary(&scalar, &scalar_bytes, scalar_bytes.len) != 0) {
        report("ecp_export_scalar", false, 0);
        return;
    }
    const expected = P256.basePoint.mul(scalar_bytes, .big) catch {
        report("ecp_reference", false, 0);
        return;
    };
    if (holds) {
        var random = inputs;
        hold_point(group, expected, "ecp_mul_hold", c.mbedtls_ecp_mul, .{ &scalar, &group.G, replay_rng, &random }, report, print);
    } else {
        const mul = point_compare(group, expected, "ecp_mul", .mul, false, .{ &scalar, &group.G, inputs }, print);
        report("ecp_mul_compare", mul, 0);
        if (!mul) return;
    }
    const expected_sum = (expected.mul(scalar_bytes, .big) catch {
        report("ecp_muladd_reference", false, 0);
        return;
    }).add(expected);
    const encoded = expected.toUncompressedSec1();
    if (!result_is("ecp_muladd peer", c.mbedtls_ecp_point_read_binary(group, &p, &encoded, encoded.len), 0, print)) {
        report("ecp_muladd_peer", false, 0);
        return;
    }
    if (holds) {
        hold_point(group, expected_sum, "ecp_muladd_hold", c.mbedtls_ecp_muladd, .{ &scalar, &group.G, &scalar, &p }, report, print);
    } else {
        report("ecp_muladd_compare", point_compare(group, expected_sum, "ecp_muladd", .muladd, whole, .{ &scalar, &group.G, &scalar, &p }, print), 0);
    }
}

/// The cause of the boot the KAT runs in, kept across the board's fallback by the image.
pub const Boot = struct {
    /// RESETREAS at this boot with the cause a fallback round trip retained (PS v1.11, POWER).
    reason: u32,
    boot_reason: u32,
    /// The previous run of the KAT was interrupted: it reset before its summary.
    unfinished: bool,
    /// A watchdog or lockup reset, or an interrupted run.
    unexpected: bool,
};

fn print_boot(boot: Boot, comptime print: anytype) void {
    // nRF52840 PS v1.11, POWER RESETREAS: DOG is bit 1, LOCKUP bit 3.
    print("SELFTEST cc310_kat RESET reset_reason=0x{x} boot_reset_reason=0x{x} watchdog={} lockup={} unfinished_run={} unexpected_reset={}\r\n", .{
        boot.reason, boot.boot_reason, boot.reason & 1 << 1 != 0, boot.reason & 1 << 3 != 0, boot.unfinished, boot.unexpected,
    });
}

pub fn run(comptime print: anytype, boot: Boot) void {
    const Check = struct {
        var passed: usize = 0;
        var failed: usize = 0;

        fn check(name: []const u8, ok: bool, elapsed: u32) void {
            if (ok) passed += 1 else failed += 1;
            print("SELFTEST cc310_kat {s}: {s} cycles={d}\r\n", .{ name, if (ok) "PASS" else "FAIL", elapsed });
            microzig.board.feed_bootloader_fallback();
        }

        /// The case's name reaches the host before the case runs.
        fn begin(name: []const u8) void {
            print("SELFTEST cc310_kat BEGIN {s}\r\n", .{name});
            microzig.board.feed_bootloader_fallback();
        }
    };
    Check.passed = 0;
    Check.failed = 0;
    print_boot(boot, print);
    defer print("SELFTEST cc310_kat DONE pass={d} fail={d}\r\n", .{ Check.passed, Check.failed });
    defer print_boot(boot, print);
    // The image runs the KAT after `init`, so the adapter starts deployed; every call below is
    // counted, and the adapter is deployed again when the KAT returns to the image.
    if (!adapter.is_deployed()) {
        Check.check("adapter_deployed_at_start", false, 0);
        return;
    }
    enter_counted();
    defer leave_counted();
    defer for (std.enums.values(provider.Secrecy)) |mode| {
        const row = whole_usage.get(mode);
        print("CC310 whole {s} calls={d} faults={d} max_cycles={d}\r\n", .{ @tagName(mode), row.calls, row.faults, row.max_cycles });
    };
    defer {
        const sha = ot.crypto_provider.counts(.sha256);
        const p256 = ot.crypto_provider.counts(.p256);
        print("CC310 provider SHA-256 faults={d} retries={d} P-256 faults={d} retries={d}\r\n", .{
            sha.faults, sha.retries, p256.faults, p256.retries,
        });
    }
    counter.enable() catch {
        Check.check("cycle_counter", false, 0);
        return;
    };
    var group: c.mbedtls_ecp_group = undefined;
    c.mbedtls_ecp_group_init(&group);
    defer c.mbedtls_ecp_group_free(&group);
    if (c.mbedtls_ecp_group_load(&group, c.MBEDTLS_ECP_DP_SECP256R1) != 0) {
        Check.check("load_group", false, 0);
        return;
    }
    // The known answers, the byte comparisons and the self-tests once at each route setting,
    // counted, with the hook counts and harvest yield of each setting's workload.
    inline for ([_]ot.EcpRoute{ .whole, .steps }) |setting| {
        ot.set_ecp_route(setting);
        defer ot.set_ecp_route(.whole);
        usage = .initFill(.{});
        first_fault = null;
        print("SELFTEST cc310_kat SETTING {s}\r\n", .{@tagName(setting)});
        inline for (.{
            .{ "sha256_cavp", sha_kat, .{print} },
            .{ "ecc_cdh_cavp", ecdh_kat, .{ &group, print } },
            .{ "scalar_bounds", scalar_bounds_kat, .{ &group, print } },
            .{ "point_bounds", point_bounds_kat, .{ &group, print } },
            .{ "ecdsa_rfc6979", ecdsa_kat, .{ &group, print } },
            .{ "sigver_cavp", sigver_kat, .{ &group, print } },
            .{ "hmac_hkdf", hmac_hkdf_kat, .{print} },
        }) |test_case| {
            Check.begin(test_case[0]);
            const start = counter.read();
            const ok = @call(.auto, test_case[1], test_case[2]);
            Check.check(test_case[0], ok, counter.read() -% start);
        }
        if (setting == .whole) {
            Check.begin("sha_consumers_compare");
            const start_sha_compare = counter.read();
            Check.check("sha_consumers_compare", compare_sha_consumers(print), counter.read() -% start_sha_compare);
        }
        Check.begin("ecp_compare");
        measure_multiplications(&group, false, setting == .whole, Check.check, print);
        Check.begin("ecdh_shared");
        const start_ecdh = counter.read();
        Check.check("ecdh_shared", compare_ecdh(&group, setting == .whole, print), counter.read() -% start_ecdh);
        Check.begin("ecdsa_compare");
        const start_compare = counter.read();
        Check.check("ecdsa_compare", compare_signatures(&group, print), counter.read() -% start_compare);
        Check.begin("mbedtls_ecp_self_test");
        const start_ecp = counter.read();
        Check.check("mbedtls_ecp_self_test", result_is("Mbed TLS ECP self-test", c.mbedtls_ecp_self_test(0), 0, print), counter.read() -% start_ecp);
        Check.begin("mbedtls_ecjpake_self_test");
        const start_jpake = counter.read();
        Check.check("mbedtls_ecjpake_self_test", result_is("Mbed TLS EC-JPAKE self-test", c.mbedtls_ecjpake_self_test(0), 0, print), counter.read() -% start_jpake);
        Check.check("hook_results", first_fault == null and usage.get(.normalize_jac).calls != 0, 0);
        if (first_fault) |kind| print("CC310 first hook fault {s}: HardwareFault\r\n", .{@tagName(kind)});
        const workload = finish_usage(&usage, Usage{});
        print_usage("workload_" ++ @tagName(setting), workload, print);
        for (std.enums.values(Kind)) |kind| {
            const row = workload.get(kind);
            print("CC310 comparison {s} {s} calls={d} faults={d}\r\n", .{ @tagName(setting), @tagName(kind), row.comparison_calls, row.comparison_faults });
        }
    }
    Check.begin("ecp_holds");
    measure_multiplications(&group, true, true, Check.check, print);
    Check.begin("whole_qualification");
    // Minutes long, past the 32-bit cycle counter's wrap at 64 MHz: no elapsed figure.
    Check.check("whole_qualification", qualification.run(&group, print), 0);
}
