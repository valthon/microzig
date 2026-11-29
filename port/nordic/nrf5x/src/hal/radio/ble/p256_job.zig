//! Foreground P-256 multiplication, one bounded unit per step.
const std = @import("std");
const P256 = std.crypto.ecc.P256;
const Fe = P256.Fe;

pub const Scalar = P256.scalar.CompressedScalar;
pub const Coordinates = struct { x: [32]u8, y: [32]u8 };
pub const Unit = enum { draw, table, add, dbl, invert, encode };

pub const Entropy = struct {
    context: ?*anyopaque,
    /// Take a whole candidate without waiting. Null means the pool is short.
    take: *const fn (?*anyopaque) ?Scalar,
};

pub const StepError = std.crypto.errors.IdentityElementError || error{RejectedCandidates};

const Table = [16]P256;

fn table_entry(table: *const Table, index: usize) P256 {
    return if (index % 2 == 0)
        table[index / 2].dbl()
    else
        table[index - 1].add(table[1]);
}

const base_table = table: {
    @setEvalBranchQuota(50_000);
    var table: Table = undefined;
    table[0] = P256.identityElement;
    table[1] = P256.basePoint;
    for (2..table.len) |index| table[index] = table_entry(&table, index);
    break :table table;
};

fn select_window(table: *const Table, window: u4) P256 {
    var point = P256.identityElement;
    // As in std's pcSelect, the wrapped subtraction sets bit 8 only on a match.
    for (table[1..], 1..) |entry, index| {
        const mask: u1 = @truncate(((@as(usize, window) ^ index) -% 1) >> 8);
        point.x.cMov(entry.x, mask);
        point.y.cMov(entry.y, mask);
        point.z.cMov(entry.z, mask);
    }
    return point;
}

const InvertOp = enum { square, multiply };
const invert_ops = ops: {
    const exponent: u256 = Fe.field_order - 2;
    // Seed with z for the leading one, then square and multiply from the top.
    var ops: [255 + @popCount(exponent) - 1]InvertOp = undefined;
    var cursor: usize = 0;
    var bit: usize = 255;
    while (bit > 0) {
        bit -= 1;
        ops[cursor] = .square;
        cursor += 1;
        if ((exponent >> @as(u8, @intCast(bit))) & 1 != 0) {
            ops[cursor] = .multiply;
            cursor += 1;
        }
    }
    break :ops ops;
};

// Bluetooth Core v6.2, Vol 3, Part H, §2.3.5.6.1.
const debug_private_key = scalar_bytes(0x3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd);
const zero_scalar: Scalar = @splat(0);

fn scalar_bytes(value: u256) Scalar {
    var bytes: Scalar = undefined;
    std.mem.writeInt(u256, &bytes, value, .big);
    return bytes;
}

fn valid_candidate(candidate: Scalar) bool {
    const zero = std.crypto.timing_safe.eql(Scalar, candidate, zero_scalar);
    const debug = std.crypto.timing_safe.eql(Scalar, candidate, debug_private_key);
    const canonical = if (P256.scalar.rejectNonCanonical(candidate, .big)) |_| true else |_| false;
    var rejected: u32 = @intFromBool(zero) | @intFromBool(debug) | @intFromBool(!canonical);
    // Keep the optimizer from splitting the public discard decision into a branch per check.
    asm volatile (""
        : [mask] "+r" (rejected),
    );
    return rejected == 0;
}

pub const Job = struct {
    /// Null after completion or failure. Read before stepping to time that unit.
    next_unit: ?Unit,
    /// Big-endian private key, available for a key pair after its draw succeeds.
    scalar: Scalar = undefined,
    rejected_candidate: bool = false,
    peer_table: Table = undefined,
    use_peer_table: bool = false,
    table_index: usize = 2,
    windows_left: usize = 64,
    doublings_left: u3 = 0,
    point: P256 = P256.identityElement,
    inverse: Fe = undefined,
    invert_offset: usize = 0,

    pub fn start_key_pair() Job {
        return .{ .next_unit = .draw };
    }

    /// Validate the peer's big-endian coordinates before the first unit.
    pub fn start_dh(scalar: Scalar, peer: Coordinates) (std.crypto.errors.NonCanonicalError || std.crypto.errors.EncodingError)!Job {
        const point = try P256.fromSerializedAffineCoordinates(peer.x, peer.y, .big);
        var job: Job = .{ .next_unit = .table, .scalar = scalar, .use_peer_table = true };
        job.peer_table[0] = P256.identityElement;
        job.peer_table[1] = point;
        return job;
    }

    /// Run one unit. Supply entropy for a draw. Null means the job is still running.
    /// The owner must wipe the job on completion, failure or cancellation.
    pub fn step(self: *Job, entropy: ?Entropy) StepError!?Coordinates {
        switch (self.next_unit.?) {
            .draw => {
                const source = entropy.?;
                var candidate = source.take(source.context) orelse return null;
                defer std.crypto.secureZero(u8, &candidate);
                if (!valid_candidate(candidate)) {
                    if (self.rejected_candidate) {
                        self.next_unit = null;
                        return error.RejectedCandidates;
                    }
                    self.rejected_candidate = true;
                    return null;
                }
                self.scalar = candidate;
                self.next_unit = .add;
            },
            .table => {
                const index = self.table_index;
                self.peer_table[index] = table_entry(&self.peer_table, index);
                self.table_index += 1;
                if (self.table_index == self.peer_table.len) self.next_unit = .add;
            },
            .add => {
                const table = if (self.use_peer_table) &self.peer_table else &base_table;
                self.windows_left -= 1;
                const byte = self.scalar[self.scalar.len - 1 - self.windows_left / 2];
                const shift: u3 = if (self.windows_left % 2 == 0) 0 else 4;
                const window: u4 = @truncate(byte >> shift);
                self.point = self.point.add(select_window(table, window));
                if (self.windows_left == 0) {
                    // Only a zero scalar modulo the group order can give the identity
                    // with a validated point. This public error cannot occur for keys
                    // drawn by the provider, so it does not vary a valid job's schedule.
                    errdefer self.next_unit = null;
                    try self.point.rejectIdentity();
                    self.inverse = self.point.z;
                    self.next_unit = .invert;
                } else {
                    self.doublings_left = 4;
                    self.next_unit = .dbl;
                }
            },
            .dbl => {
                self.point = self.point.dbl();
                self.doublings_left -= 1;
                if (self.doublings_left == 0) self.next_unit = .add;
            },
            .invert => {
                const end = @min(self.invert_offset + 12, invert_ops.len);
                for (invert_ops[self.invert_offset..end]) |op| {
                    self.inverse = switch (op) {
                        .square => self.inverse.sq(),
                        .multiply => self.inverse.mul(self.point.z),
                    };
                }
                self.invert_offset = end;
                if (end == invert_ops.len) self.next_unit = .encode;
            },
            .encode => {
                self.next_unit = null;
                return .{
                    .x = self.point.x.mul(self.inverse).toBytes(.big),
                    .y = self.point.y.mul(self.inverse).toBytes(.big),
                };
            },
        }
        return null;
    }
};

const order = P256.scalar.field_order;
const edge_scalars = [_]Scalar{
    scalar_bytes(1),
    scalar_bytes(2),
    scalar_bytes(order - 1),
    scalar_bytes(order),
    zero_scalar,
    @splat(0xff),
};

const debug_public_key: Coordinates = .{
    .x = scalar_bytes(0x20b003d2f297be2c5e2c83a7e9f9a5b9eff49111acf4fddbcc0301480e359de6),
    .y = scalar_bytes(0xdc809c49652aeb6d63329abf5a52155c766345c28fed3024741c8ed01589d28b),
};

fn finish_for_test(job: *Job) StepError!Coordinates {
    while (true) {
        if (try job.step(null)) |result| return result;
    }
}

fn expect_matches_std(point: P256, job: *Job) !void {
    const expected = point.mul(job.scalar, .big) catch |err| {
        try std.testing.expectError(err, finish_for_test(job));
        try std.testing.expectEqual(@as(?Unit, null), job.next_unit);
        try std.testing.expectEqual(@as(usize, 0), job.invert_offset);
        return;
    };
    const sec1 = expected.toUncompressedSec1();
    try std.testing.expectEqual(Coordinates{ .x = sec1[1..33].*, .y = sec1[33..65].* }, try finish_for_test(job));
}

test "p256_job: equals P256.mul for random and edge scalars" {
    const peer = try P256.fromSerializedAffineCoordinates(debug_public_key.x, debug_public_key.y, .big);
    var scalars: [edge_scalars.len + 16]Scalar = undefined;
    scalars[0..edge_scalars.len].* = edge_scalars;
    var prng = std.Random.DefaultPrng.init(0);
    for (scalars[edge_scalars.len..]) |*scalar| prng.random().bytes(scalar);

    for (scalars) |scalar| {
        var base: Job = .{ .next_unit = .add, .scalar = scalar };
        try expect_matches_std(P256.basePoint, &base);
        var dh = try Job.start_dh(scalar, debug_public_key);
        try expect_matches_std(peer, &dh);
    }
}

const TestEntropy = struct {
    candidates: []const ?Scalar,

    fn take(context: ?*anyopaque) ?Scalar {
        const self: *TestEntropy = @ptrCast(@alignCast(context.?));
        const candidate = self.candidates[0];
        self.candidates = self.candidates[1..];
        return candidate;
    }

    fn source(self: *TestEntropy) Entropy {
        return .{ .context = self, .take = take };
    }
};

const multiplication_units = units: {
    var units: [349]Unit = undefined;
    units[0] = .add;
    for (0..63) |window| {
        const offset = 1 + 5 * window;
        units[offset..][0..5].* = .{ .dbl, .dbl, .dbl, .dbl, .add };
    }
    @memset(units[316..348], .invert);
    units[348] = .encode;
    break :units units;
};

fn expect_units(job: *Job, units: []const Unit, entropy: ?Entropy) !void {
    var result: ?Coordinates = null;
    for (units) |unit| {
        try std.testing.expectEqual(@as(?Unit, unit), job.next_unit);
        try std.testing.expectEqual(@as(?Coordinates, null), result);
        result = try job.step(entropy);
    }
    try std.testing.expectEqual(units[units.len - 1] == .encode, result != null);
}

test "p256_job: every scalar runs the same unit sequence" {
    var prng = std.Random.DefaultPrng.init(1);
    var scalars: [19]Scalar = undefined;
    scalars[0..3].* = edge_scalars[0..3].*;
    for (scalars[3..]) |*scalar| {
        // Sample from [1, n - 1] with a fixed seed so the trace is reproducible.
        scalar.* = scalar_bytes(prng.random().intRangeAtMost(u256, 1, order - 1));
    }
    for (scalars) |scalar| {
        var draw: TestEntropy = .{ .candidates = &.{scalar} };
        var base = Job.start_key_pair();
        try expect_units(&base, &(.{Unit.draw} ++ multiplication_units), draw.source());
        try std.testing.expectEqual(scalar, base.scalar);
        try std.testing.expectEqual(@as(?Unit, null), base.next_unit);

        var dh = try Job.start_dh(scalar, debug_public_key);
        try expect_units(&dh, &(@as([14]Unit, @splat(.table)) ++ multiplication_units), null);
        try std.testing.expectEqual(@as(?Unit, null), dh.next_unit);
    }

    // A short pool does not consume a candidate or advance the multiplication.
    for ([_]Scalar{ zero_scalar, debug_private_key, scalar_bytes(order) }) |rejected| {
        var draw: TestEntropy = .{ .candidates = &.{ null, rejected, scalar_bytes(1) } };
        var job = Job.start_key_pair();
        try expect_units(&job, &(@as([3]Unit, @splat(.draw)) ++ multiplication_units), draw.source());
        try std.testing.expectEqual(scalar_bytes(1), job.scalar);
    }

    var draw: TestEntropy = .{ .candidates = &.{ zero_scalar, debug_private_key } };
    var job = Job.start_key_pair();
    try expect_units(&job, &.{.draw}, draw.source());
    try std.testing.expectError(error.RejectedCandidates, job.step(draw.source()));
    try std.testing.expectEqual(@as(?Unit, null), job.next_unit);
}

test "p256_job: debug key vector" {
    var job: Job = .{ .next_unit = .add, .scalar = debug_private_key };
    try std.testing.expectEqual(debug_public_key, try finish_for_test(&job));
}
