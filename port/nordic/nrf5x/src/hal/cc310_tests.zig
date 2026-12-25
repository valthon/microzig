const std = @import("std");
const emulator = @import("cc310/emulator.zig");
const core = @import("cc310/core.zig");
const Backend = @import("radio/ble/cc310_job.zig").Backend;
const Software = std.crypto.ecc.P256;

test {
    _ = emulator;
}

const Driver = core.Driver(emulator.Emulator, .{});

fn scalar_bytes(value: u256) [32]u8 {
    var out: [32]u8 = undefined;
    std.mem.writeInt(u256, &out, value, .big);
    return out;
}

test "cc310_job: every scalar runs the same unit and opcode trace" {
    try check_job_traces(Driver, 0);
    try check_job_traces(core.Driver(emulator.Emulator, .{ .trng_mode = .harvest, .bench_harvest_all = true }), 1);
}

fn check_job_traces(comptime Device: type, rng_status: u32) !void {
    const Job = Backend(Device.p256).Job;
    const invert_units = @import("radio/ble/cc310_job.zig").invert_units;
    const unit_count = 331 + invert_units;
    var scalars: [22][32]u8 = undefined;
    scalars[0..6].* = .{
        scalar_bytes(1),                           scalar_bytes(2), scalar_bytes(Software.scalar.field_order - 1),
        scalar_bytes(Software.scalar.field_order), @splat(0),       @splat(0xff),
    };
    var prng = std.Random.DefaultPrng.init(0);
    for (scalars[6..]) |*scalar| prng.random().bytes(scalar);
    const peer = Software.basePoint.dbl().add(Software.basePoint);
    const coordinates = peer.affineCoordinates();

    for ([_]bool{ false, true }) |use_peer| {
        var reference: [unit_count][]emulator.Access = @splat(&.{});
        var reference_units: [unit_count]?@import("radio/ble/cc310_job.zig").Unit = @splat(null);
        defer for (reference) |trace| std.testing.allocator.free(trace);
        const p = if (use_peer) peer else Software.basePoint;
        for (scalars, 0..) |scalar, i| {
            const expected = p.mul(scalar, .big);
            var job: Job = if (use_peer)
                try Job.start_dh(scalar, .{ .x = coordinates.x.toBytes(.big), .y = coordinates.y.toBytes(.big) })
            else
                .{ .next_unit = .add, .scalar = scalar };
            var count: usize = 0;
            while (job.next_unit) |unit| : (count += 1) {
                emulator.Emulator.reset();
                emulator.Emulator.rng_next_status = rng_status;
                const result = job.step(null);
                var buffer: [1024]emulator.Access = undefined;
                const trace = emulator.trace_without_data(&buffer);
                if (i == 0) {
                    reference_units[count] = unit;
                    reference[count] = try std.testing.allocator.dupe(emulator.Access, trace);
                } else {
                    try std.testing.expectEqual(reference_units[count].?, unit);
                    try std.testing.expectEqualSlices(emulator.Access, reference[count], trace);
                }
                if (result) |value| {
                    if (value) |xy| {
                        const affine = (try expected).affineCoordinates();
                        try std.testing.expectEqual(affine.x.toBytes(.big), xy.x);
                        try std.testing.expectEqual(affine.y.toBytes(.big), xy.y);
                    }
                } else |err| {
                    try std.testing.expectError(error.IdentityElement, expected);
                    try std.testing.expectEqual(error.IdentityElement, err);
                    try std.testing.expectEqual(@as(usize, 0), job.invert_offset);
                }
            }
            const full_count: usize = if (use_peer) unit_count else unit_count - 14;
            try std.testing.expectEqual(full_count - @as(usize, if (expected) |_| 0 else |_| invert_units + 1), count);
        }
    }
}

test "cc310_job: a blinded projective start runs one trace for every scalar, point and factor" {
    const Job = Backend(Driver.p256).Job;
    const invert_units = @import("radio/ble/cc310_job.zig").invert_units;
    // The blind bracket, then the DH job's units.
    const bracket_count = 1 + 331 + invert_units;
    const p = Software.Fe.field_order;
    var scalars: [10][32]u8 = undefined;
    scalars[0..6].* = .{
        scalar_bytes(1),                           scalar_bytes(2), scalar_bytes(Software.scalar.field_order - 1),
        scalar_bytes(Software.scalar.field_order), @splat(0),       @splat(0xff),
    };
    var prng = std.Random.DefaultPrng.init(7);
    for (scalars[6..]) |*scalar| prng.random().bytes(scalar);
    var points: [3]Software = undefined;
    for (&points) |*point| {
        var k: [32]u8 = undefined;
        prng.random().bytes(&k);
        point.* = try Software.basePoint.mul(k, .big);
    }
    const factors = [_][32]u8{ scalar_bytes(2), scalar_bytes(p - 1), scalar_bytes(prng.random().int(u256) % (p - 2) + 2) };

    var reference: [bracket_count][]emulator.Access = @splat(&.{});
    defer for (reference) |trace| std.testing.allocator.free(trace);
    var first = true;
    for (scalars) |scalar| for (points) |point| {
        var blinded: [factors.len][3][8]u32 = undefined;
        for (factors, &blinded) |factor, *operand| {
            const expected = point.mul(scalar, .big);
            const coordinates = point.affineCoordinates();
            const affine: [2][32]u8 = .{ coordinates.x.toBytes(.big), coordinates.y.toBytes(.big) };
            var buffer: [1024]emulator.Access = undefined;

            emulator.Emulator.reset();
            try Driver.p256.blind(operand, &affine, &factor);
            try check_trace(&reference, 0, emulator.trace_without_data(&buffer), first);

            var job = Job.start_projective(scalar, operand.*);
            var count: usize = 1;
            while (job.next_unit != null) : (count += 1) {
                emulator.Emulator.reset();
                const result = job.step(null);
                try check_trace(&reference, count, emulator.trace_without_data(&buffer), first);
                if (result) |value| {
                    if (value) |xy| {
                        const want = (try expected).affineCoordinates();
                        try std.testing.expectEqual(want.x.toBytes(.big), xy.x);
                        try std.testing.expectEqual(want.y.toBytes(.big), xy.y);
                    }
                } else |err| {
                    try std.testing.expectError(error.IdentityElement, expected);
                    try std.testing.expectEqual(error.IdentityElement, err);
                }
            }
            const identity = if (expected) |_| false else |_| true;
            try std.testing.expectEqual(bracket_count - @as(usize, if (identity) invert_units + 1 else 0), count);
            if (!identity) first = false;
        }
        // The same point in a representation each factor chose.
        try std.testing.expect(!std.meta.eql(blinded[0], blinded[1]) and !std.meta.eql(blinded[1], blinded[2]));
    };
}

fn check_trace(reference: [][]emulator.Access, index: usize, trace: []const emulator.Access, record: bool) !void {
    if (record) {
        std.testing.allocator.free(reference[index]);
        reference[index] = try std.testing.allocator.dupe(emulator.Access, trace);
    } else {
        try std.testing.expectEqualSlices(emulator.Access, reference[index], trace);
    }
}

test "cc310_job: validates peer points before entering the PKA" {
    const Job = Backend(Driver.p256).Job;
    try std.testing.expectError(error.InvalidEncoding, Job.start_dh(scalar_bytes(1), .{
        .x = @splat(0),
        .y = @splat(0),
    }));
    try std.testing.expectError(error.InvalidEncoding, Job.start_dh(scalar_bytes(1), .{
        .x = scalar_bytes(1),
        .y = scalar_bytes(1),
    }));
}

test "cc310_job: alternate inversion splits are balanced and encode the same point" {
    const Device = Driver;
    const Job = Backend(Device.p256).Job;
    const point = Software.basePoint.dbl().add(Software.basePoint);
    const expected = point.affineCoordinates();

    for ([_]usize{ 1, 2, 3, 7, 31, 32, 382 }) |count| {
        var job: Job = .{ .next_unit = .invert, .point = Device.p256.from_software(point) };
        var smallest: usize = 382;
        var largest: usize = 0;
        var pairs: usize = 0;
        for (0..count) |_| {
            emulator.Emulator.reset();
            try std.testing.expectEqual(.invert, job.next_unit);
            try std.testing.expectEqual(null, try job.step_with_invert_count(null, count));

            var count_opcodes: usize = 0;
            for (emulator.Emulator.accesses()) |access| {
                count_opcodes += @intFromBool(access.reg == .opcode);
            }
            try std.testing.expect(count_opcodes % 2 == 0);
            const here = count_opcodes / 2;
            smallest = @min(smallest, here);
            largest = @max(largest, here);
            pairs += here;
        }
        try std.testing.expectEqual(@as(usize, 382), pairs);
        try std.testing.expect(largest - smallest <= 1);
        try std.testing.expectEqual(.encode, job.next_unit);

        emulator.Emulator.reset();
        const encoded = (try job.step_with_invert_count(null, count)).?;
        try std.testing.expectEqual(expected.x.toBytes(.big), encoded.x);
        try std.testing.expectEqual(expected.y.toBytes(.big), encoded.y);
        try std.testing.expectEqual(null, job.next_unit);
    }
}
