//! Proper rotations from sensor axes to board axes.
const std = @import("std");

pub const Mount = enum(u8) {
    xyz,
    x_ny_nz,
    nx_y_nz,
    nx_ny_z,
    x_z_ny,
    nx_z_y,
    x_nz_y,
    nx_nz_ny,
    y_x_nz,
    ny_x_z,
    y_nx_z,
    ny_nx_nz,
    y_z_x,
    ny_z_nx,
    y_nz_nx,
    ny_nz_x,
    z_x_y,
    nz_x_ny,
    z_nx_ny,
    nz_nx_y,
    z_y_nx,
    nz_y_x,
    z_ny_x,
    nz_ny_nx,

    pub const identity: Mount = .xyz;

    const axes = [24][3]i8{
        .{ 1, 2, 3 },  .{ 1, -2, -3 }, .{ -1, 2, -3 }, .{ -1, -2, 3 },
        .{ 1, 3, -2 }, .{ -1, 3, 2 },  .{ 1, -3, 2 },  .{ -1, -3, -2 },
        .{ 2, 1, -3 }, .{ -2, 1, 3 },  .{ 2, -1, 3 },  .{ -2, -1, -3 },
        .{ 2, 3, 1 },  .{ -2, 3, -1 }, .{ 2, -3, -1 }, .{ -2, -3, 1 },
        .{ 3, 1, 2 },  .{ -3, 1, -2 }, .{ 3, -1, -2 }, .{ -3, -1, 2 },
        .{ 3, 2, -1 }, .{ -3, 2, 1 },  .{ 3, -2, 1 },  .{ -3, -2, -1 },
    };

    /// Signed chip axes pointing along board +z and +x, numbered 1..3.
    /// The remaining axis follows from the proper-rotation constraint.
    pub fn from_gravity(z: i8, x: i8) ?Mount {
        for (axes, 0..) |rotation, index| {
            if (rotation[2] == z and rotation[0] == x) return @fromBackingInt(@intCast(index));
        }
        return null;
    }

    /// Apply first, then the second rotation. Compose axes before saturating counts.
    pub fn compose(first: Mount, then: Mount) Mount {
        const combined = then.apply(i8, axes[@backingInt(first)]);
        for (axes, 0..) |candidate, i| {
            if (std.mem.eql(i8, &combined, &candidate)) return @fromBackingInt(@intCast(i));
        }
        unreachable; // Proper rotations are closed under composition.
    }

    /// Signed integer outputs saturate if the negated count is unrepresentable.
    pub fn apply(self: Mount, comptime T: type, vector: [3]T) [3]T {
        var result: [3]T = undefined;
        for (&result, axes[@backingInt(self)]) |*out, axis| {
            const value = vector[@abs(axis) - 1];
            out.* = if (axis > 0) value else switch (@typeInfo(T)) {
                .int => @as(T, 0) -| value,
                else => -value,
            };
        }
        return result;
    }
};

test "Mount enumerates each proper rotation once" {
    const fields = std.enums.values(Mount);
    for (fields, 0..) |mount, index| {
        const ex = mount.apply(i32, .{ 1, 0, 0 });
        const ey = mount.apply(i32, .{ 0, 1, 0 });
        const ez = mount.apply(i32, .{ 0, 0, 1 });
        try std.testing.expectEqual(ez, [3]i32{
            ex[1] * ey[2] - ex[2] * ey[1],
            ex[2] * ey[0] - ex[0] * ey[2],
            ex[0] * ey[1] - ex[1] * ey[0],
        });
        for (fields[0..index]) |other|
            try std.testing.expect(!std.mem.eql(i8, &Mount.axes[@backingInt(other)], &Mount.axes[index]));
    }
    try std.testing.expectEqualDeep([3]f32{ 2, -3, -4 }, Mount.nx_z_y.apply(f32, .{ -2, -4, -3 }));
}

test "from_gravity recovers all 24 mounts and rejects invalid axes" {
    for (Mount.axes, 0..) |rotation, index| {
        try std.testing.expectEqual(@as(Mount, @fromBackingInt(@intCast(index))), Mount.from_gravity(rotation[2], rotation[0]).?);
    }
    for ([_]i8{ -4, -3, -2, -1, 0, 1, 2, 3, 4 }) |z| {
        for ([_]i8{ -4, -3, -2, -1, 0, 1, 2, 3, 4 }) |x| {
            if (z == 0 or x == 0 or @abs(z) > 3 or @abs(x) > 3 or @abs(z) == @abs(x))
                try std.testing.expectEqual(null, Mount.from_gravity(z, x));
        }
    }
}

test "Mount composition agrees with sequential rotations for all 576 pairs" {
    for (std.enums.values(Mount)) |first| {
        for (std.enums.values(Mount)) |then| {
            const v = [3]i32{ 3, -7, 11 };
            try std.testing.expectEqual(then.apply(i32, first.apply(i32, v)), first.compose(then).apply(i32, v));
        }
    }
}
