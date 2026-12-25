//! Foreground P-256 multiplication on the CC310, one power bracket per unit.
const std = @import("std");
const software = @import("p256_job.zig");
const P256 = std.crypto.ecc.P256;

pub const Scalar = software.Scalar;
pub const Coordinates = software.Coordinates;
pub const Entropy = software.Entropy;
pub const Unit = enum { draw, table, add, dbl, invert, encode };
// cc310_timing, selftest_p256 and ble_gate (peripheral) on the XIAO nRF52840,
// bench run 2: 32 balanced slices fit the threshold. This is the smallest
// count measured, with the least passing count still to be established by
// the selection images and confirmed by the BLE gate.
pub const invert_units = 32;
pub const StepError = software.StepError || error{ Busy, HardwareFault };

pub fn Backend(comptime Engine: type) type {
    return BackendWithInvertCount(Engine, invert_units);
}

pub fn BackendWithInvertCount(comptime Engine: type, comptime default_count: usize) type {
    comptime std.debug.assert(default_count >= 1 and default_count <= 382);
    const Point = Engine.Projective;
    const Table = [16]Point;
    const base_table = FixedBase(Engine).table;

    const JobUnit = Unit;
    const JobScalar = Scalar;
    const JobCoordinates = Coordinates;
    return struct {
        pub const Unit = JobUnit;
        pub const Scalar = JobScalar;
        pub const Coordinates = JobCoordinates;

        pub const Job = struct {
            next_unit: ?JobUnit,
            scalar: JobScalar = undefined,
            rejected_candidate: bool = false,
            peer_table: Table = undefined,
            use_peer_table: bool = false,
            table_index: usize = 2,
            windows_left: usize = 64,
            doublings_left: u3 = 0,
            point: Point = Engine.infinity,
            inverse: Engine.Field = undefined,
            invert_offset: usize = 0,

            pub fn start_key_pair() Job {
                return .{ .next_unit = .draw };
            }

            pub fn start_dh(scalar: JobScalar, peer: JobCoordinates) (std.crypto.errors.NonCanonicalError || std.crypto.errors.EncodingError)!Job {
                const point = try P256.fromSerializedAffineCoordinates(peer.x, peer.y, .big);
                return start_projective(scalar, Engine.from_software(point));
            }

            /// Multiplies a point the caller has validated, in homogeneous coordinates
            /// (x = X/Z) with any nonzero Z. `start_dh` is this start with Z = 1.
            pub fn start_projective(scalar: JobScalar, point: Point) Job {
                var job: Job = .{ .next_unit = .table, .scalar = scalar, .use_peer_table = true };
                job.peer_table[0] = Engine.infinity;
                job.peer_table[1] = point;
                return job;
            }

            pub fn step(self: *Job, entropy: ?Entropy) StepError!?JobCoordinates {
                return self.step_with_invert_count(entropy, default_count);
            }

            /// The selection image exercises the same job with candidate splits.
            pub fn step_with_invert_count(self: *Job, entropy: ?Entropy, count: usize) StepError!?JobCoordinates {
                errdefer self.next_unit = null;
                switch (self.next_unit.?) {
                    .draw => {
                        const source = entropy.?;
                        var candidate = source.take(source.context) orelse return null;
                        defer std.crypto.secureZero(u8, &candidate);
                        if (!software.valid_candidate(candidate)) {
                            if (self.rejected_candidate) return error.RejectedCandidates;
                            self.rejected_candidate = true;
                            return null;
                        }
                        self.scalar = candidate;
                        self.next_unit = .add;
                    },
                    .table => {
                        const i = self.table_index;
                        if (i % 2 == 0) {
                            try Engine.double(.table, &self.peer_table[i], &self.peer_table[i / 2]);
                        } else {
                            try Engine.add(.table, &self.peer_table[i], &self.peer_table[i - 1], &self.peer_table[1]);
                        }
                        self.table_index += 1;
                        if (self.table_index == self.peer_table.len) self.next_unit = .add;
                    },
                    .add => {
                        const table = if (self.use_peer_table) &self.peer_table else &base_table;
                        self.windows_left -= 1;
                        const byte = self.scalar[self.scalar.len - 1 - self.windows_left / 2];
                        const shift: u3 = if (self.windows_left % 2 == 0) 0 else 4;
                        const window: u4 = @truncate(byte >> shift);
                        var selected = select_window(table, window);
                        defer std.crypto.secureZero(u8, std.mem.asBytes(&selected));
                        try Engine.add(.add, &self.point, &self.point, &selected);
                        if (self.windows_left == 0) {
                            // Only a zero scalar modulo the group order yields infinity
                            // for a validated peer. The rejection is public.
                            if (std.crypto.timing_safe.eql(Engine.Field, self.point[2], @splat(0)))
                                return error.IdentityElement;
                            self.next_unit = .invert;
                        } else {
                            self.doublings_left = 4;
                            self.next_unit = .dbl;
                        }
                    },
                    .dbl => {
                        try Engine.double(.dbl, &self.point, &self.point);
                        self.doublings_left -= 1;
                        if (self.doublings_left == 0) self.next_unit = .add;
                    },
                    .invert => {
                        try Engine.invert(&self.inverse, &self.point[2], self.invert_offset, count);
                        self.invert_offset += 1;
                        if (self.invert_offset == count) self.next_unit = .encode;
                    },
                    .encode => {
                        var out: [2][32]u8 = undefined;
                        try Engine.affine(&out, &self.point, &self.inverse);
                        self.next_unit = null;
                        return .{ .x = out[0], .y = out[1] };
                    },
                }
                return null;
            }
        };
    };
}

fn FixedBase(comptime Engine: type) type {
    const Table = [16]Engine.Projective;
    return struct {
        const table = points_table: {
            @setEvalBranchQuota(50_000);
            var points: [16]P256 = undefined;
            points[0] = P256.identityElement;
            points[1] = P256.basePoint;
            for (2..points.len) |i| {
                points[i] = if (i % 2 == 0) points[i / 2].dbl() else points[i - 1].add(points[1]);
            }
            var encoded: Table = undefined;
            for (&encoded, points) |*entry, point| entry.* = Engine.from_software(point);
            break :points_table encoded;
        };
    };
}

fn select_window(table: anytype, window: u4) @TypeOf(table[0]) {
    var selected = table[0];
    for (table[1..], 1..) |*entry, index| {
        // Wrapped subtraction gives a high bit only when window == index.
        var mask: u32 = 0 -% @as(u32, @intCast(((@as(usize, window) ^ index) -% 1) >> (@bitSizeOf(usize) - 1)));
        asm volatile (""
            : [mask] "+r" (mask),
        );
        for (&selected, entry) |*dst, *src| {
            for (dst, src) |*word, input| word.* ^= (word.* ^ input) & mask;
        }
    }
    return selected;
}
