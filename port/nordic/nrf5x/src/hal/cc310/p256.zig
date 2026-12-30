const std = @import("std");
const core = @import("core.zig");
const pka = @import("pka.zig");
const R = pka.Register;
const Word = pka.Word;

pub const Jacobian = [3][32]u8;
pub const Affine = [2][32]u8;
/// Homogeneous coordinates used by the sliced BLE job.
pub const Point = [3]Word;
pub const identity: Point = .{ pka.words(0), pka.one, pka.words(0) };

const x: R = 4;
const y: R = 5;
const z: R = 6;
const qx: R = 7;
const qy: R = 8;
const qz: R = 9;
const t0: R = 10;
const t1: R = 11;
const t2: R = 12;
const t3: R = 13;
const t4: R = 14;
const x3: R = 15;
const y3: R = 16;
const z3: R = 17;
const b: R = pka.b_reg;

pub fn decode(value: *const [32]u8) Word {
    var result: Word = undefined;
    for (&result, 0..) |*word, i| word.* = std.mem.readInt(u32, value[28 - i * 4 ..][0..4], .big);
    return result;
}

pub fn encode(value: Word) [32]u8 {
    var result: [32]u8 = undefined;
    for (value, 0..) |word, i| std.mem.writeInt(u32, result[28 - i * 4 ..][0..4], word, .big);
    return result;
}

pub fn Engine(comptime Driver: type) type {
    return struct {
        pub const Projective = Point;
        pub const Field = Word;
        pub const infinity = identity;

        pub fn from_software(p: std.crypto.ecc.P256) Point {
            return .{ decode(&p.x.toBytes(.big)), decode(&p.y.toBytes(.big)), decode(&p.z.toBytes(.big)) };
        }

        /// The affine point (x, y) as (x, y, 1). The caller has validated it.
        pub fn projective(point: *const Affine) Point {
            return .{ decode(&point[0]), decode(&point[1]), pka.one };
        }

        const Pka = pka.Engine(Driver);
        const Context = Driver.CallContext;
        const Error = core.Error;

        fn load_point(hw: Pka, first: R, point: *const Point) Error!void {
            for (point, 0..) |*coordinate, i| try hw.load(first + @as(R, @intCast(i)), coordinate);
        }

        fn read_point(hw: Pka) Error!Point {
            return .{ try hw.read(x3), try hw.read(y3), try hw.read(z3) };
        }

        pub fn add(comptime kind: core.Kind, out: *Point, p: *const Point, q: *const Point) Error!void {
            try Driver.call(kind, add_inner, .{ out, p, q });
        }

        fn add_inner(ctx: Context, out: *Point, p: *const Point, q: *const Point) Error!void {
            const hw = try Pka.init(ctx);
            try load_point(hw, x, p);
            try load_point(hw, qx, q);

            // Renes, Costello and Batina, Algorithm 4 (a = -3).
            try hw.mul(t0, x, qx);
            try hw.mul(t1, y, qy);
            try hw.mul(t2, z, qz);
            try hw.add(t3, x, y);
            try hw.add(t4, qx, qy);
            try hw.mul(t3, t3, t4);
            try hw.add(t4, t0, t1);
            try hw.sub(t3, t3, t4);
            try hw.add(t4, y, z);
            try hw.add(x3, qy, qz);
            try hw.mul(t4, t4, x3);
            try hw.add(x3, t1, t2);
            try hw.sub(t4, t4, x3);
            try hw.add(x3, x, z);
            try hw.add(y3, qx, qz);
            try hw.mul(x3, x3, y3);
            try hw.add(y3, t0, t2);
            try hw.sub(y3, x3, y3);
            try finish_add(hw, t2);
            out.* = try read_point(hw);
        }

        /// Shared final half of Algorithms 4 and 5.
        fn finish_add(hw: Pka, zz: R) Error!void {
            try hw.mul(z3, b, zz);
            try hw.sub(x3, y3, z3);
            try hw.triple(x3, x3, z3);
            try hw.sub(z3, t1, x3);
            try hw.add(x3, t1, x3);
            try hw.mul(y3, b, y3);
            try hw.triple(t2, zz, t1);
            try hw.sub(y3, y3, t2);
            try hw.sub(y3, y3, t0);
            try hw.triple(y3, y3, t1);
            try hw.triple(t0, t0, t1);
            try hw.sub(t0, t0, t2);
            try hw.mul(t1, t4, y3);
            try hw.mul(t2, t0, y3);
            try hw.mul(y3, x3, z3);
            try hw.add(y3, y3, t2);
            try hw.mul(x3, t3, x3);
            try hw.sub(x3, x3, t1);
            try hw.mul(z3, t4, z3);
            try hw.mul(t1, t3, t0);
            try hw.add(z3, z3, t1);
        }

        /// Randomized projective coordinates (Coron 1999): the validated affine point (x, y)
        /// as (λx, λy, λ), for a factor 2 ≤ λ < p the caller drew. One bracket, the same
        /// opcodes for every input.
        pub fn blind(out: *Point, point: *const Affine, factor: *const [32]u8) Error!void {
            try Driver.call(.blind, blind_inner, .{ out, point, factor });
        }

        fn blind_inner(ctx: Context, out: *Point, point: *const Affine, factor: *const [32]u8) Error!void {
            const hw = try Pka.init(ctx);
            var lambda = decode(factor);
            defer std.crypto.secureZero(u32, &lambda);
            try hw.load(x, &decode(&point[0]));
            try hw.load(y, &decode(&point[1]));
            try hw.load(z, &lambda);
            try hw.mul(x3, x, z);
            try hw.mul(y3, y, z);
            out.* = .{ try hw.read(x3), try hw.read(y3), lambda };
        }

        pub fn double(comptime kind: core.Kind, out: *Point, p: *const Point) Error!void {
            try Driver.call(kind, double_inner, .{ out, p });
        }

        fn double_inner(ctx: Context, out: *Point, p: *const Point) Error!void {
            const hw = try Pka.init(ctx);
            try load_point(hw, x, p);
            // Renes, Costello and Batina, Algorithm 6 (a = -3).
            try hw.mul(t0, x, x);
            try hw.mul(t1, y, y);
            try hw.mul(t2, z, z);
            try hw.mul(t3, x, y);
            try hw.add(t3, t3, t3);
            try hw.mul(z3, x, z);
            try hw.add(z3, z3, z3);
            try hw.mul(y3, b, t2);
            try hw.sub(y3, y3, z3);
            try hw.triple(y3, y3, x3);
            try hw.sub(x3, t1, y3);
            try hw.add(y3, t1, y3);
            try hw.mul(y3, x3, y3);
            try hw.mul(x3, x3, t3);
            try hw.triple(t2, t2, t3);
            try hw.mul(z3, b, z3);
            try hw.sub(z3, z3, t2);
            try hw.sub(z3, z3, t0);
            try hw.triple(z3, z3, t3);
            try hw.triple(t0, t0, t3);
            try hw.sub(t0, t0, t2);
            try hw.mul(t0, t0, z3);
            try hw.add(y3, y3, t0);
            try hw.mul(t0, y, z);
            try hw.add(t0, t0, t0);
            try hw.mul(z3, t0, z3);
            try hw.sub(x3, x3, z3);
            try hw.mul(z3, t0, t1);
            try hw.add(z3, z3, z3);
            try hw.add(z3, z3, z3);
            out.* = try read_point(hw);
        }

        // The leading one is already in the accumulator. Each remaining
        // public exponent bit contributes a square and optionally a multiply.
        const inversion_chain = chain: {
            var steps: [255 + @popCount(pka.exponent) - 1]enum { square, multiply } = undefined;
            var i: usize = 0;
            for (0..255) |bit| {
                steps[i] = .square;
                i += 1;
                if (pka.exponent >> @as(u8, @intCast(254 - bit)) & 1 != 0) {
                    steps[i] = .multiply;
                    i += 1;
                }
            }
            break :chain steps;
        };
        comptime {
            std.debug.assert(inversion_chain.len == 382);
        }

        fn inversion(hw: Pka, first: usize, end: usize) Error!void {
            for (inversion_chain[first..end]) |step| {
                try hw.mul(z3, z3, if (step == .square) z3 else z);
            }
        }

        pub fn invert(out: *Word, base: *const Word, unit: usize, units: usize) Error!void {
            try Driver.call(.invert, invert_inner, .{ out, base, unit, units });
        }

        fn invert_inner(ctx: Context, out: *Word, base: *const Word, unit: usize, units: usize) Error!void {
            const hw = try Pka.init(ctx);
            try hw.load(z, base);
            try hw.load(z3, if (unit == 0) base else out);
            const first = unit * inversion_chain.len / units;
            const end = (unit + 1) * inversion_chain.len / units;
            try inversion(hw, first, end);
            out.* = try hw.read(z3);
        }

        pub fn affine(out: *Affine, point: *const Point, inv_z: *const Word) Error!void {
            try Driver.call(.encode, affine_inner, .{ out, point, inv_z });
        }

        fn affine_inner(ctx: Context, out: *Affine, point: *const Point, inv_z: *const Word) Error!void {
            const hw = try Pka.init(ctx);
            try hw.load(x, &point[0]);
            try hw.load(y, &point[1]);
            try hw.load(z3, inv_z);
            try hw.mul(x3, x, z3);
            try hw.mul(y3, y, z3);
            out.* = .{ encode(try hw.read(x3)), encode(try hw.read(y3)) };
        }

        fn load_jacobian(hw: Pka, point: *const Jacobian) Error!void {
            for (point, 0..) |*coordinate, i| try hw.load(x + @as(R, @intCast(i)), &decode(coordinate));
        }

        fn read_jacobian(hw: Pka) Error!Jacobian {
            return .{ encode(try hw.read(x3)), encode(try hw.read(y3)), encode(try hw.read(z3)) };
        }

        pub fn double_jac(out: *Jacobian, p: *const Jacobian) Error!void {
            return Driver.call(.double_jac, double_jac_inner, .{ out, p });
        }

        fn double_jac_inner(ctx: Context, out: *Jacobian, p: *const Jacobian) Error!void {
            const hw = try Pka.init(ctx);
            try load_jacobian(hw, p);
            // Mbed TLS ecp.c, a = -3 Jacobian doubling.
            try hw.mul(t0, z, z);
            try hw.add(t1, x, t0);
            try hw.sub(t2, x, t0);
            try hw.mul(t0, t1, t2);
            try hw.triple(t0, t0, t1); // M
            try hw.mul(t2, y, y);
            try hw.add(t2, t2, t2);
            try hw.mul(t1, x, t2);
            try hw.add(t1, t1, t1); // S
            try hw.mul(t3, t2, t2);
            try hw.add(t3, t3, t3); // U
            try hw.mul(x3, t0, t0);
            try hw.sub(x3, x3, t1);
            try hw.sub(x3, x3, t1);
            try hw.sub(y3, t1, x3);
            try hw.mul(y3, y3, t0);
            try hw.sub(y3, y3, t3);
            try hw.mul(z3, y, z);
            try hw.add(z3, z3, z3);
            out.* = try read_jacobian(hw);
        }

        pub fn add_mixed(out: *Jacobian, p: *const Jacobian, q: *const Affine) Error!void {
            return Driver.call(.add_mixed, add_mixed_inner, .{ out, p, q });
        }

        fn add_mixed_inner(ctx: Context, out: *Jacobian, p: *const Jacobian, q: *const Affine) Error!void {
            const hw = try Pka.init(ctx);
            try load_jacobian(hw, p);
            try hw.load(qx, &decode(&q[0]));
            try hw.load(qy, &decode(&q[1]));
            // Jacobian (X, Y, Z) to homogeneous (XZ, Y, Z^3).
            try hw.mul(x, x, z);
            try hw.mul(t0, z, z);
            try hw.mul(z, t0, z);

            // Renes, Costello and Batina, Algorithm 5 (a = -3).
            try hw.mul(t0, x, qx);
            try hw.mul(t1, y, qy);
            try hw.add(t3, qx, qy);
            try hw.add(t4, x, y);
            try hw.mul(t3, t3, t4);
            try hw.add(t4, t0, t1);
            try hw.sub(t3, t3, t4);
            try hw.mul(t4, qy, z);
            try hw.add(t4, t4, y);
            try hw.mul(y3, qx, z);
            try hw.add(y3, y3, x);
            try finish_add(hw, z);

            // Homogeneous to Jacobian (X'Z', Y'Z'^2, Z').
            try hw.mul(x3, x3, z3);
            try hw.mul(t0, z3, z3);
            try hw.mul(y3, y3, t0);
            out.* = try read_jacobian(hw);
        }

        pub fn normalize_jac(point: *Jacobian) Error!void {
            return Driver.call(.normalize_jac, normalize_jac_inner, .{point});
        }

        fn normalize_jac_inner(ctx: Context, point: *Jacobian) Error!void {
            const hw = try Pka.init(ctx);
            try load_jacobian(hw, point);
            try hw.load(z3, &decode(&point[2]));
            try inversion(hw, 0, inversion_chain.len);
            try hw.mul(t0, z3, z3);
            try hw.mul(t1, t0, z3);
            try hw.mul(x3, x, t0);
            try hw.mul(y3, y, t1);
            point.* = .{ encode(try hw.read(x3)), encode(try hw.read(y3)), encode(pka.one) };
        }
    };
}
