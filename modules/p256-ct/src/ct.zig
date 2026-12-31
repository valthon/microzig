//! The constant-time P-256 core (docs/design/esp-ecc-blinding.md, Constant-time primitive): 32-bit
//! limbs, Montgomery multiplication, every select a mask whose source passes through an
//! optimization barrier, Fermat inversion as a square-and-multiply chain unrolled over the public
//! exponent. Gate G1 (`gate/`) checks the object code of every function in this file: no
//! conditional branch, predicated instruction, register-indirect jump, helper call, call outside
//! this file or data-indexed memory access.
//!
//! The five entry points are `pub noinline`, so a caller built at the image's optimize mode calls
//! them instead of compiling a copy of their bodies as its own code. Every other function is
//! private. Each function takes pointers and returns a mask or nothing; each pointer parameter is
//! `*L`, `*const L`, `*[32]u8` or `*const [32]u8`. G1's indexed-memory check assumes both.

const limbs = 8;
const L = [limbs]u32;

const all_ones: u32 = 0xffff_ffff;

/// The value passes through an empty asm statement, so the optimizer cannot see what it is and
/// turn mask arithmetic back into a compare and a select (a branch on RV32IMAC, which has no
/// conditional move; an `it` block on Thumb). Mbed TLS's `mbedtls_ct_compiler_opaque` does the
/// same.
inline fn barrier(x: u32) u32 {
    var y = x;
    asm volatile (""
        : [y] "+r" (y),
    );
    return y;
}

/// 0 -> 0, 1 -> all ones. The barrier is on the input: with a barrier on the finished mask alone,
/// the optimizer still sees where the bit came from and emits a compare and a predicated select
/// ahead of it. The output barrier stops the mask being rebuilt into a select where it is used.
inline fn mask_of(bit: u32) u32 {
    return barrier(0 -% (barrier(bit) & 1));
}

/// All ones when x is zero. The barrier is on x, the value the bit derives from.
inline fn zero_mask_u32(x: u32) u32 {
    const v = barrier(x);
    // v | -v has its top bit set exactly when v is nonzero.
    return mask_of(((v | (0 -% v)) >> 31) ^ 1);
}

/// Volatile word stores, unrolled.
inline fn wipe(x: *L) void {
    const v: *volatile L = x;
    inline for (0..limbs) |i| v[i] = 0;
}

/// Limb by limb, so ReleaseSmall emits word moves instead of a call to memcpy.
inline fn copy(dst: *L, src: *const L) void {
    inline for (0..limbs) |i| dst[i] = src[i];
}

fn Field(comptime m_value: u256) type {
    return struct {
        const m: L = to_limbs(m_value);
        /// -m⁻¹ mod 2³², by Newton's iteration.
        const n0: u32 = blk: {
            var inv: u32 = 1;
            for (0..5) |_| inv = inv *% (2 -% m[0] *% inv);
            break :blk 0 -% inv;
        };
        /// R² mod m with R = 2²⁵⁶: Montgomery multiplication by it converts into the domain.
        const r2: L = to_limbs(@intCast((@as(u1024, 1) << 512) % m_value));

        fn to_limbs(comptime v: u256) L {
            var out: L = undefined;
            for (0..limbs) |i| out[i] = @truncate(v >> @intCast(32 * i));
            return out;
        }

        /// v·R mod m, at compile time.
        fn mont_const(comptime v: u256) L {
            return to_limbs(@intCast((@as(u512, v) << 256) % m_value));
        }

        /// (a − b, borrow), the borrow 0 or 1.
        inline fn sub_raw(a: L, b: L) struct { L, u32 } {
            var out: L = undefined;
            var borrow: u32 = 0;
            inline for (0..limbs) |i| {
                const d = @as(u64, a[i]) -% @as(u64, b[i]) -% @as(u64, borrow);
                out[i] = @truncate(d);
                borrow = @as(u32, @truncate(d >> 32)) & 1;
            }
            return .{ out, borrow };
        }

        /// (a + b, carry), the carry 0 or 1.
        inline fn add_raw(a: L, b: L) struct { L, u32 } {
            var out: L = undefined;
            var carry: u32 = 0;
            inline for (0..limbs) |i| {
                const s = @as(u64, a[i]) + @as(u64, b[i]) + @as(u64, carry);
                out[i] = @truncate(s);
                carry = @truncate(s >> 32);
            }
            return .{ out, carry };
        }

        /// a where the mask is all ones, b where it is zero.
        inline fn select(mask: u32, a: L, b: L) L {
            var out: L = undefined;
            inline for (0..limbs) |i| out[i] = (a[i] & mask) | (b[i] & ~mask);
            return out;
        }

        /// x + carry·2²⁵⁶, below 2m, reduced once: m is subtracted unless that borrows past the
        /// carry.
        inline fn reduce_once(x: L, carry: u32) L {
            const t, const borrow = sub_raw(x, m);
            const keep_x = mask_of(barrier(borrow) & ~barrier(carry));
            return select(keep_x, x, t);
        }

        /// a·b·R⁻¹ mod m for a, b below m (CIOS); the result is below m.
        noinline fn mont_mul(a: *const L, b: *const L, out: *L) void {
            var t: [limbs + 2]u32 = @splat(0);
            inline for (0..limbs) |i| {
                var c: u64 = 0;
                inline for (0..limbs) |j| {
                    const v = @as(u64, t[j]) + @as(u64, a[j]) * @as(u64, b[i]) + c;
                    t[j] = @truncate(v);
                    c = v >> 32;
                }
                const v1 = @as(u64, t[limbs]) + c;
                t[limbs] = @truncate(v1);
                t[limbs + 1] = @truncate(v1 >> 32);
                const q = t[0] *% n0;
                var c2: u64 = (@as(u64, t[0]) + @as(u64, q) * @as(u64, m[0])) >> 32;
                inline for (1..limbs) |j| {
                    const w = @as(u64, t[j]) + @as(u64, q) * @as(u64, m[j]) + c2;
                    t[j - 1] = @truncate(w);
                    c2 = w >> 32;
                }
                const w1 = @as(u64, t[limbs]) + c2;
                t[limbs - 1] = @truncate(w1);
                t[limbs] = t[limbs + 1] + @as(u32, @truncate(w1 >> 32));
            }
            out.* = reduce_once(t[0..limbs].*, t[limbs]);
            const v: *volatile [limbs + 2]u32 = &t;
            inline for (0..limbs + 2) |i| v[i] = 0;
        }

        /// a + b mod m for a, b below m.
        noinline fn add(a: *const L, b: *const L, out: *L) void {
            const s, const carry = add_raw(a.*, b.*);
            out.* = reduce_once(s, carry);
        }

        /// a − b mod m for a, b below m.
        noinline fn sub(a: *const L, b: *const L, out: *L) void {
            const d, const borrow = sub_raw(a.*, b.*);
            const back, _ = add_raw(d, select(mask_of(borrow), m, @splat(0)));
            out.* = back;
        }

        /// Big-endian bytes to limbs, with an all-ones mask when the value is below m. Explicit
        /// shifts: ReleaseSmall rolls `std.mem.readInt` into a byte loop.
        noinline fn from_bytes(bytes: *const [32]u8, out: *L) u32 {
            var x: L = undefined;
            inline for (0..limbs) |i| {
                const o = 32 - 4 * (i + 1);
                x[i] = @as(u32, bytes[o]) << 24 | @as(u32, bytes[o + 1]) << 16 |
                    @as(u32, bytes[o + 2]) << 8 | bytes[o + 3];
            }
            _, const borrow = sub_raw(x, m);
            out.* = x;
            return mask_of(borrow);
        }

        noinline fn to_bytes(x: *const L, out: *[32]u8) void {
            inline for (0..limbs) |i| {
                const o = 32 - 4 * (i + 1);
                inline for (0..4) |j| out[o + j] = @truncate(x[i] >> (24 - 8 * j));
            }
        }

        /// All ones when x is zero.
        noinline fn zero_mask(x: *const L) u32 {
            var acc: u32 = 0;
            inline for (0..limbs) |i| acc |= x[i];
            return zero_mask_u32(acc);
        }

        /// All ones when a = b.
        noinline fn equal_mask(a: *const L, b: *const L) u32 {
            var acc: u32 = 0;
            inline for (0..limbs) |i| acc |= a[i] ^ b[i];
            return zero_mask_u32(acc);
        }

        noinline fn to_mont(x: *const L, out: *L) void {
            mont_mul(x, &r2, out);
        }

        noinline fn from_mont(x: *const L, out: *L) void {
            const one: L = .{ 1, 0, 0, 0, 0, 0, 0, 0 };
            mont_mul(x, &one, out);
        }

        /// x^(m − 2) in the Montgomery domain, the inverse of a nonzero x (m is prime) and 0 for
        /// x = 0. The chain follows the bits of the public exponent, fixed at compile time, so the
        /// sequence of multiplications is the same for every x.
        noinline fn invert(x: *const L, out: *L) void {
            const e: u256 = m_value - 2;
            var acc: L = undefined;
            copy(&acc, &comptime mont_const(1));
            comptime var bit: i32 = 255;
            inline while (bit >= 0) : (bit -= 1) {
                mont_mul(&acc, &acc, &acc);
                if (comptime ((e >> @intCast(bit)) & 1) == 1) mont_mul(&acc, x, &acc);
            }
            copy(out, &acc);
            wipe(&acc);
        }
    };
}

/// The group order of P-256 (SEC 2 v2 §2.4.2).
pub const n_value: u256 = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551;
/// The field prime of P-256 (SEC 2 v2 §2.4.2).
pub const p_value: u256 = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffff;
/// The curve coefficient b of P-256 (SEC 2 v2 §2.4.2); a = −3.
pub const b_value: u256 = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b;

const N = Field(n_value);
const P = Field(p_value);

/// s = k·r⁻¹ mod n, written big-endian to `s_bytes`. Returns all ones when 1 ≤ k < n, 2 ≤ r < n,
/// r ≠ k and neither 16-byte half of the r buffer is all zero (the draw's checks, RNG contract),
/// and zero otherwise; `s_bytes` is written either way. Only the returned mask may be branched on,
/// and only as a whole.
pub noinline fn blind_prepare(k_bytes: *const [32]u8, r_bytes: *const [32]u8, s_bytes: *[32]u8) u32 {
    var k: L = undefined;
    var r: L = undefined;
    const k_ok = N.from_bytes(k_bytes, &k);
    const r_ok = N.from_bytes(r_bytes, &r);
    const k_zero = N.zero_mask(&k);
    // r ≥ 2 when r − 2 does not borrow.
    _, const r_low = N.sub_raw(r, .{ 2, 0, 0, 0, 0, 0, 0, 0 });
    const r_is_k = N.equal_mask(&k, &r);
    // Limbs 4..7 hold bytes 0..15 of the buffer, limbs 0..3 bytes 16..31.
    const hi_zero = zero_mask_u32(r[4] | r[5] | r[6] | r[7]);
    const lo_zero = zero_mask_u32(r[0] | r[1] | r[2] | r[3]);
    var km: L = undefined;
    var rm: L = undefined;
    N.to_mont(&k, &km);
    N.to_mont(&r, &rm);
    var rinv: L = undefined;
    N.invert(&rm, &rinv);
    var sm: L = undefined;
    N.mont_mul(&km, &rinv, &sm);
    var s: L = undefined;
    N.from_mont(&sm, &s);
    N.to_bytes(&s, s_bytes);
    inline for (.{ &k, &r, &km, &rm, &rinv, &sm, &s }) |v| wipe(v);
    return k_ok & ~k_zero & r_ok & ~mask_of(r_low) & ~r_is_k & ~hi_zero & ~lo_zero;
}

/// All ones when 1 ≤ k < n: the range check of a secret scalar.
pub noinline fn scalar_check(k_bytes: *const [32]u8) u32 {
    var k: L = undefined;
    const k_ok = N.from_bytes(k_bytes, &k);
    const k_zero = N.zero_mask(&k);
    wipe(&k);
    return k_ok & ~k_zero;
}

/// The curve check of a point in Jacobian coordinates, without inversion: all ones when x, y and z
/// are each below p and either z = 0 (the point at infinity) or y² = x³ − 3·x·z⁴ + b·z⁶. An affine
/// point is z = 1.
pub noinline fn on_curve(x_bytes: *const [32]u8, y_bytes: *const [32]u8, z_bytes: *const [32]u8) u32 {
    var x: L = undefined;
    var y: L = undefined;
    var z: L = undefined;
    const x_ok = P.from_bytes(x_bytes, &x);
    const y_ok = P.from_bytes(y_bytes, &y);
    const z_ok = P.from_bytes(z_bytes, &z);
    // A coordinate at or above p is replaced by zero, so the arithmetic below runs on values below
    // p; the range masks decide the verdict.
    x = P.select(x_ok, x, @splat(0));
    y = P.select(y_ok, y, @splat(0));
    z = P.select(z_ok, z, @splat(0));
    const z_zero = P.zero_mask(&z);
    var xm: L = undefined;
    var ym: L = undefined;
    var zm: L = undefined;
    P.to_mont(&x, &xm);
    P.to_mont(&y, &ym);
    P.to_mont(&z, &zm);
    var z2: L = undefined;
    var z4: L = undefined;
    var z6: L = undefined;
    P.mont_mul(&zm, &zm, &z2);
    P.mont_mul(&z2, &z2, &z4);
    P.mont_mul(&z4, &z2, &z6);
    var lhs: L = undefined;
    P.mont_mul(&ym, &ym, &lhs);
    var rhs: L = undefined;
    P.mont_mul(&xm, &xm, &rhs);
    P.mont_mul(&rhs, &xm, &rhs);
    var three_xz4: L = undefined;
    P.mont_mul(&xm, &z4, &three_xz4);
    var xz4: L = undefined;
    copy(&xz4, &three_xz4);
    P.add(&three_xz4, &xz4, &three_xz4);
    P.add(&three_xz4, &xz4, &three_xz4);
    P.sub(&rhs, &three_xz4, &rhs);
    var bz6: L = undefined;
    P.mont_mul(&comptime P.mont_const(b_value), &z6, &bz6);
    P.add(&rhs, &bz6, &rhs);
    var diff: L = undefined;
    P.sub(&lhs, &rhs, &diff);
    const equation = P.zero_mask(&diff);
    inline for (.{ &x, &y, &z, &xm, &ym, &zm, &z2, &z4, &z6, &lhs, &rhs, &three_xz4, &xz4, &bz6, &diff }) |v| wipe(v);
    return x_ok & y_ok & z_ok & (equation | z_zero);
}

/// All ones when the two 32-byte strings are equal.
pub noinline fn equal32(a: *const [32]u8, b: *const [32]u8) u32 {
    var acc: u32 = 0;
    inline for (0..32) |i| acc |= a[i] ^ b[i];
    return zero_mask_u32(acc);
}

/// dst = src when k = 1, dst unchanged otherwise; k big-endian. Every byte of dst is read and
/// written whatever k is.
pub noinline fn copy_if_one(k: *const [32]u8, src: *const [32]u8, dst: *[32]u8) void {
    var acc: u32 = k[31] ^ 1;
    inline for (0..31) |i| acc |= k[i];
    const mask: u8 = @truncate(zero_mask_u32(acc));
    inline for (0..32) |i| dst[i] = (src[i] & mask) | (dst[i] & ~mask);
}

// Host tests: agreement with an integer reference and std's P-256 over the full 256-bit range, and
// each condition failing alone.

const std = @import("std");
const testing = std.testing;
const Std = std.crypto.ecc.P256;

fn be(v: u256) [32]u8 {
    var b: [32]u8 = undefined;
    std.mem.writeInt(u256, &b, v, .big);
    return b;
}

fn want_mask(ok: bool) u32 {
    return if (ok) all_ones else 0;
}

fn mulmod(a: u256, b: u256, m: u256) u256 {
    return @intCast((@as(u512, a) * b) % m);
}

/// The draw's verdict and s, from integer comparisons and std's scalar arithmetic.
fn prepare_reference(k: u256, r: u256) struct { bool, ?[32]u8 } {
    const half: u256 = (1 << 128) - 1;
    const ok = k >= 1 and k < n_value and r >= 2 and r < n_value and r != k and
        (r >> 128) != 0 and (r & half) != 0;
    if (!ok) return .{ false, null };
    const S = Std.scalar.Scalar;
    const ks = S.fromBytes(be(k), .big) catch unreachable;
    const rs = S.fromBytes(be(r), .big) catch unreachable;
    return .{ true, ks.mul(rs.invert()).toBytes(.big) };
}

fn check_prepare(k: u256, r: u256) !void {
    var s: [32]u8 = undefined;
    const got = blind_prepare(&be(k), &be(r), &s);
    const want_ok, const want_s = prepare_reference(k, r);
    try testing.expectEqual(want_mask(want_ok), got);
    if (want_s) |w| {
        try testing.expectEqual(w, s);
        // s·r = k mod n, in plain integers.
        try testing.expectEqual(k, mulmod(std.mem.readInt(u256, &s, .big), r, n_value));
    }
}

/// The curve check's verdict, in plain integers modulo p.
fn curve_reference(x: u256, y: u256, z: u256) bool {
    if (x >= p_value or y >= p_value or z >= p_value) return false;
    if (z == 0) return true;
    const z2 = mulmod(z, z, p_value);
    const z4 = mulmod(z2, z2, p_value);
    const z6 = mulmod(z4, z2, p_value);
    const x3 = mulmod(mulmod(x, x, p_value), x, p_value);
    const three_xz4 = mulmod(3, mulmod(x, z4, p_value), p_value);
    const rhs = (@as(u512, x3) + p_value - three_xz4 + mulmod(b_value, z6, p_value)) % p_value;
    return mulmod(y, y, p_value) == rhs;
}

/// The same verdict through std's field arithmetic, as the bridge computed it before.
fn curve_std(x: u256, y: u256, z: u256) bool {
    const Fe = Std.Fe;
    const xf = Fe.fromBytes(be(x), .big) catch return false;
    const yf = Fe.fromBytes(be(y), .big) catch return false;
    const zf = Fe.fromBytes(be(z), .big) catch return false;
    const z2 = zf.sq();
    const z4 = z2.sq();
    const xz4 = xf.mul(z4);
    const rhs = xf.sq().mul(xf).sub(xz4.add(xz4).add(xz4)).add(Std.B.mul(z4).mul(z2));
    return yf.sq().equivalent(rhs) or zf.isZero();
}

fn check_curve(x: u256, y: u256, z: u256) !void {
    const want = curve_reference(x, y, z);
    try testing.expectEqual(want, curve_std(x, y, z));
    try testing.expectEqual(want_mask(want), on_curve(&be(x), &be(y), &be(z)));
}

/// A value from the whole 256-bit range, biased towards the edges the masks decide on.
fn pick(rand: std.Random, m: u256, other: u256) u256 {
    const half: u256 = (1 << 128) - 1;
    const full = rand.int(u256);
    return switch (rand.uintLessThan(u8, 12)) {
        0 => m -% rand.uintLessThan(u8, 4), // m − 3 .. m
        1 => m +% rand.uintLessThan(u8, 4), // m .. m + 3
        2 => ~@as(u256, 0) -% rand.uintLessThan(u8, 4), // the top of the range
        3 => rand.uintLessThan(u8, 4), // 0 .. 3
        4 => other,
        5 => full & half, // top half zero
        6 => full & ~half, // bottom half zero
        7 => full | (1 << 255), // top bit set, mostly below m
        else => full, // top bit set half the time
    };
}

/// (x, y, z) with z random: an affine point (x/z², y/z³) of the curve.
fn jacobian_of(rand: std.Random, point: Std) struct { u256, u256, u256 } {
    const a = point.affineCoordinates();
    const x = std.mem.readInt(u256, &a.x.toBytes(.big), .big);
    const y = std.mem.readInt(u256, &a.y.toBytes(.big), .big);
    const z = 1 + rand.uintLessThan(u256, p_value - 1);
    const z2 = mulmod(z, z, p_value);
    return .{ mulmod(x, z2, p_value), mulmod(y, mulmod(z2, z, p_value), p_value), z };
}

fn random_point(rand: std.Random) !Std {
    var k: [32]u8 = undefined;
    rand.bytes(&k);
    k[0] &= 0x7f;
    k[31] |= 1;
    return Std.basePoint.mulPublic(k, .big);
}

test "blind_prepare matches the reference over the full 256-bit range" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    var accepted: usize = 0;
    var top_bits_accepted: usize = 0;
    for (0..20000) |_| {
        const k = pick(rand, n_value, 0);
        const r = pick(rand, n_value, k);
        try check_prepare(k, r);
        if (prepare_reference(k, r)[0]) {
            accepted += 1;
            if (k >> 255 == 1 and r >> 255 == 1) top_bits_accepted += 1;
        }
    }
    // Both verdicts occurred, and accepted pairs with both top bits set.
    try testing.expect(accepted > 1000 and accepted < 19000);
    try testing.expect(top_bits_accepted > 100);
}

test "blind_prepare: each condition failing alone" {
    const good_r: u256 = (1 << 200) | 0x1234;
    const good_k: u256 = (1 << 255) | 1;
    const cases = [_]struct { u256, u256, bool }{
        .{ good_k, good_r, true },
        .{ n_value - 1, n_value - 2, true }, // the largest k and r, top bits set
        .{ 1, good_r, true },
        .{ 0, good_r, false }, // k = 0
        .{ n_value, good_r, false }, // k = n
        .{ n_value + 1, good_r, false }, // k > n
        .{ ~@as(u256, 0), good_r, false }, // k = 2²⁵⁶ − 1
        .{ good_k, 0, false }, // r = 0
        .{ good_k, 1, false }, // r = 1
        .{ good_k, 2, false }, // r = 2: in range, its top half zero
        .{ good_k, n_value, false }, // r = n
        .{ good_k, n_value + 1, false }, // r > n
        .{ good_k, n_value - 1, true },
        .{ good_k, ~@as(u256, 0), false }, // r = 2²⁵⁶ − 1
        .{ good_k, good_k, false }, // r = k
        .{ good_r, good_r, false }, // r = k
        .{ n_value - 1, n_value - 1, false }, // r = k at the top of the range
        .{ good_k, (1 << 128) - 1, false }, // top half zero
        .{ good_k, 0xabcd << 128, false }, // bottom half zero
        .{ good_k, (1 << 128) | 1, true }, // the smallest r with both halves nonzero
    };
    for (cases) |c| {
        try testing.expectEqual(c[2], prepare_reference(c[0], c[1])[0]);
        try check_prepare(c[0], c[1]);
    }
}

test "scalar_check over the full range and at its edges" {
    var prng = std.Random.DefaultPrng.init(0x5ca1);
    const rand = prng.random();
    for (0..5000) |_| {
        const k = pick(rand, n_value, 1);
        try testing.expectEqual(want_mask(k >= 1 and k < n_value), scalar_check(&be(k)));
    }
    for ([_]struct { u256, bool }{
        .{ 0, false },       .{ 1, true },              .{ n_value - 1, true },
        .{ n_value, false }, .{ n_value + 1, false },   .{ ~@as(u256, 0), false },
        .{ 1 << 255, true }, .{ (1 << 128) - 1, true }, .{ 1 << 128, true },
    }) |c| try testing.expectEqual(want_mask(c[1]), scalar_check(&be(c[0])));
}

test "equal32: equal strings, and a one-bit difference at every position" {
    var prng = std.Random.DefaultPrng.init(0xe9);
    const rand = prng.random();
    for (0..64) |_| {
        var a: [32]u8 = undefined;
        rand.bytes(&a);
        var b = a;
        try testing.expectEqual(all_ones, equal32(&a, &b));
        for (0..256) |bit| {
            b[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
            try testing.expectEqual(@as(u32, 0), equal32(&a, &b));
            b[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        }
        var c: [32]u8 = undefined;
        rand.bytes(&c);
        try testing.expectEqual(want_mask(std.mem.eql(u8, &a, &c)), equal32(&a, &c));
    }
    const zero: [32]u8 = @splat(0);
    const ones: [32]u8 = @splat(0xff);
    try testing.expectEqual(all_ones, equal32(&zero, &zero));
    try testing.expectEqual(@as(u32, 0), equal32(&zero, &ones));
}

test "copy_if_one copies for k = 1 only, a one-bit difference from 1 at every position" {
    var prng = std.Random.DefaultPrng.init(0x01);
    const rand = prng.random();
    for (0..64) |_| {
        var src: [32]u8 = undefined;
        rand.bytes(&src);
        var before: [32]u8 = undefined;
        rand.bytes(&before);
        var dst = before;
        var k = be(1);
        copy_if_one(&k, &src, &dst);
        try testing.expectEqualSlices(u8, &src, &dst);
        for (0..256) |bit| {
            k[31 - bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
            dst = before;
            copy_if_one(&k, &src, &dst);
            try testing.expectEqualSlices(u8, &before, &dst);
            k[31 - bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        }
        const other = be(pick(rand, n_value, 1));
        dst = before;
        copy_if_one(&other, &src, &dst);
        try testing.expectEqualSlices(u8, if (std.mem.eql(u8, &other, &be(1))) &src else &before, &dst);
    }
}

test "on_curve accepts curve points in Jacobian form and rejects their perturbations" {
    var prng = std.Random.DefaultPrng.init(0xc0ffee);
    const rand = prng.random();
    for (0..200) |_| {
        const point = try random_point(rand);
        const x, const y, const z = jacobian_of(rand, point);
        try check_curve(x, y, z);
        try testing.expect(curve_reference(x, y, z));
        const a = point.affineCoordinates();
        const ax = std.mem.readInt(u256, &a.x.toBytes(.big), .big);
        const ay = std.mem.readInt(u256, &a.y.toBytes(.big), .big);
        try check_curve(ax, ay, 1);
        try testing.expect(curve_reference(ax, ay, 1));
        // −P is on the curve; a changed coordinate is not.
        try check_curve(x, p_value - y, z);
        try check_curve(x ^ 1, y, z);
        try check_curve(x, y ^ (@as(u256, 1) << 200), z);
        try check_curve(x, y, z ^ 2);
        // The same residues plus p are out of range, though their equation holds modulo p.
        if (x < (~@as(u256, 0)) - p_value) try check_curve(x + p_value, y, z);
        if (y < (~@as(u256, 0)) - p_value) try check_curve(x, y + p_value, z);
        if (ax < (~@as(u256, 0)) - p_value) try check_curve(ax + p_value, ay, 1);
    }
}

test "on_curve over the full 256-bit range of each coordinate" {
    var prng = std.Random.DefaultPrng.init(0xf011);
    const rand = prng.random();
    for (0..3000) |_| {
        const x = pick(rand, p_value, 0);
        const y = pick(rand, p_value, x);
        const z = pick(rand, p_value, 1);
        try check_curve(x, y, z);
    }
}

test "on_curve: each condition failing alone" {
    const g = Std.basePoint.affineCoordinates();
    const gx = std.mem.readInt(u256, &g.x.toBytes(.big), .big);
    const gy = std.mem.readInt(u256, &g.y.toBytes(.big), .big);
    const cases = [_]struct { u256, u256, u256, bool }{
        .{ gx, gy, 1, true },
        .{ gx, gy, 0, true }, // z = 0: the point at infinity, whatever x and y
        .{ 0, 0, 0, true },
        .{ p_value - 1, p_value - 1, 0, true },
        .{ gx, gy, p_value, false }, // z = p, zero modulo p but out of range
        .{ gx, gy, p_value + 1, false }, // z = p + 1, one modulo p but out of range
        .{ gx, gy, ~@as(u256, 0), false },
        .{ p_value, gy, 0, false }, // x out of range at infinity
        .{ gx, p_value, 0, false }, // y out of range at infinity
        .{ ~@as(u256, 0), gy, 1, false },
        .{ gx, ~@as(u256, 0), 1, false },
        .{ gx, gy + 1, 1, false }, // the equation fails
        .{ gx, gy, 2, false }, // the equation fails at another z
        .{ 0, 0, 1, false }, // b ≠ 0
        .{ gx, p_value - gy, 1, true }, // −G
    };
    for (cases) |c| {
        try testing.expectEqual(c[3], curve_reference(c[0], c[1], c[2]));
        try check_curve(c[0], c[1], c[2]);
    }
}

test "field operations agree with integer arithmetic near 0 and m" {
    var prng = std.Random.DefaultPrng.init(0xf1e1d);
    const rand = prng.random();
    inline for (.{ .{ N, n_value }, .{ P, p_value } }) |f| {
        const F = f[0];
        const m_v: u256 = f[1];
        const r_inv = blk: {
            // R⁻¹ mod m, from R·R⁻¹ = 1 by Fermat in plain integers.
            var acc: u256 = 1;
            var base: u256 = @intCast((@as(u512, 1) << 256) % m_v);
            var e: u256 = m_v - 2;
            while (e != 0) : (e >>= 1) {
                if (e & 1 == 1) acc = mulmod(acc, base, m_v);
                base = mulmod(base, base, m_v);
            }
            break :blk acc;
        };
        for (0..2000) |_| {
            const edges = [_]u256{ 0, 1, 2, m_v - 1, m_v - 2, rand.uintLessThan(u256, m_v) };
            const a = edges[rand.uintLessThan(usize, edges.len)];
            const b = edges[rand.uintLessThan(usize, edges.len)];
            const al = limbs_of(a);
            const bl = limbs_of(b);
            var out: L = undefined;
            F.mont_mul(&al, &bl, &out);
            try testing.expectEqual(limbs_of(mulmod(mulmod(a, b, m_v), r_inv, m_v)), out);
            F.add(&al, &bl, &out);
            try testing.expectEqual(limbs_of(@intCast((@as(u512, a) + b) % m_v)), out);
            F.sub(&al, &bl, &out);
            try testing.expectEqual(limbs_of(@intCast((@as(u512, a) + m_v - b) % m_v)), out);
            var am: L = undefined;
            F.to_mont(&al, &am);
            F.invert(&am, &out);
            var back: L = undefined;
            F.from_mont(&out, &back);
            if (a == 0) {
                try testing.expectEqual(limbs_of(0), back);
            } else {
                try testing.expectEqual(limbs_of(1), limbs_of(mulmod(a, std.mem.readInt(u256, &limbs_be(back), .big), m_v)));
            }
            try testing.expectEqual(want_mask(a == 0), F.zero_mask(&al));
            try testing.expectEqual(want_mask(a == b), F.equal_mask(&al, &bl));
        }
    }
}

fn limbs_of(v: u256) L {
    var out: L = undefined;
    for (0..limbs) |i| out[i] = @truncate(v >> @intCast(32 * i));
    return out;
}

fn limbs_be(x: L) [32]u8 {
    var out: [32]u8 = undefined;
    P.to_bytes(&x, &out);
    return out;
}
