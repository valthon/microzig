//! Varied P-256 ECDH inputs for the paired CC310 and software timings. nRF CC310 design,
//! Hardware against software: both modes run on the same random inputs, so every round draws a
//! new scalar and peer point and its maxima cover more than one input.
const std = @import("std");
const P256 = std.crypto.ecc.P256;

/// A scalar in [1, n - 1], big-endian.
pub fn scalar(random: std.Random) [32]u8 {
    while (true) {
        var bytes: [32]u8 = undefined;
        random.bytes(&bytes);
        P256.scalar.rejectNonCanonical(bytes, .big) catch continue;
        if (std.mem.allEqual(u8, &bytes, 0)) continue;
        return bytes;
    }
}

/// A peer public key k·G for a fresh scalar k.
pub fn peer(random: std.Random) P256 {
    // k is in [1, n - 1] and the group has prime order n, so k·G is never the identity.
    return P256.basePoint.mul(scalar(random), .big) catch unreachable;
}

/// The affine X of d·Q, computed by std.crypto.ecc.P256.
pub fn shared_x(d: [32]u8, q: P256) ![32]u8 {
    return (try q.mul(d, .big)).affineCoordinates().x.toBytes(.big);
}

pub const Round = struct {
    scalar: [32]u8,
    /// SEC1 uncompressed encoding of the peer public key.
    peer: [65]u8,
    /// The expected shared X, computed in software.
    shared_x: [32]u8,
};

pub fn round(random: std.Random) Round {
    const d = scalar(random);
    const q = peer(random);
    return .{ .scalar = d, .peer = q.toUncompressedSec1(), .shared_x = shared_x(d, q) catch unreachable };
}

test "the software shared X matches NIST CAVP ECC CDH P-256" {
    const kat = @import("cc310_kat.zig");
    const q = try P256.fromSerializedAffineCoordinates(kat.cdh_qx, kat.cdh_qy, .big);
    try std.testing.expectEqualSlices(u8, &kat.cdh_shared, &try shared_x(kat.cdh_secret, q));
}

test "every timed ECDH round has its own scalar, peer point and shared X" {
    var prng = std.Random.DefaultPrng.init(0xcd00);
    const rounds = 4;
    var seen: [rounds]Round = undefined;
    for (&seen, 0..) |*entry, i| {
        entry.* = round(prng.random());
        try std.testing.expect(!std.mem.allEqual(u8, &entry.scalar, 0));
        try P256.scalar.rejectNonCanonical(entry.scalar, .big);
        // The peer decodes as a valid point and the expected X agrees with it.
        const q = try P256.fromSec1(&entry.peer);
        try std.testing.expectEqualSlices(u8, &entry.shared_x, &try shared_x(entry.scalar, q));
        for (seen[0..i]) |earlier| {
            try std.testing.expect(!std.mem.eql(u8, &earlier.scalar, &entry.scalar));
            try std.testing.expect(!std.mem.eql(u8, &earlier.peer, &entry.peer));
            try std.testing.expect(!std.mem.eql(u8, &earlier.shared_x, &entry.shared_x));
        }
    }
}

test "a drawn scalar is redrawn until it is canonical and nonzero" {
    const Script = struct {
        draws: []const [32]u8,
        next: usize = 0,

        fn fill(context: *anyopaque, out: []u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            @memcpy(out, &self.draws[self.next]);
            self.next += 1;
        }
    };
    var order: [32]u8 = undefined;
    std.mem.writeInt(u256, &order, P256.scalar.field_order, .big);
    var one: [32]u8 = @splat(0);
    one[31] = 1;
    var script: Script = .{ .draws = &.{ order, @splat(0), @splat(0xff), one } };
    const random: std.Random = .{ .ptr = &script, .fillFn = Script.fill };
    try std.testing.expectEqualSlices(u8, &one, &scalar(random));
    try std.testing.expectEqual(4, script.next);
}
