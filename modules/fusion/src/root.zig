const std = @import("std");
const c = @import("c.zig").api;
pub const normal_sqrt = @import("options").normal_sqrt;
pub const Convention = enum { nwu, enu, ned };
pub const Quaternion = struct { w: f32 = 1, x: f32 = 0, y: f32 = 0, z: f32 = 0 };
pub const Euler = struct { roll: f32, pitch: f32, yaw: f32 };
pub const Flags = struct { startup: bool, overrange_recovery: bool, acceleration_recovery: bool, magnetic_recovery: bool };
/// Calls a C function, refusing at compile time any signature that passes or returns a struct
/// or union by value: Zig and C disagree on how such arguments travel on 32-bit Arm, so every
/// by-value Fusion call goes through the pointer-only functions in shim.c.
fn call(comptime name: []const u8, args: anytype) @typeInfo(@TypeOf(@field(c, name))).@"fn".return_type.? {
    const info = @typeInfo(@TypeOf(@field(c, name))).@"fn";
    comptime for (info.param_types ++ .{info.return_type}) |t| switch (@typeInfo(t.?)) {
        .@"struct", .@"union", .array => @compileError(name ++ " passes an aggregate by value; add a pointer-only function to shim.c"),
        else => {},
    };
    return @call(.auto, @field(c, name), args);
}
pub const Ahrs = struct {
    storage: [@sizeOf(c.FusionAhrs)]u8 align(@alignOf(c.FusionAhrs)),
    fn raw(self: *Ahrs) *c.FusionAhrs {
        return @ptrCast(&self.storage);
    }
    fn raw_const(self: *const Ahrs) *const c.FusionAhrs {
        return @ptrCast(&self.storage);
    }
    pub const Settings = struct {
        sample_rate: f32,
        convention: Convention = .nwu,
        gain: f32 = 0.5,
        gyroscope_range: f32 = 0,
        acceleration_rejection: f32 = 10,
        magnetic_rejection: f32 = 0,
        rejection_timeout: f32 = 5,
    };
    pub fn init(settings: Settings) Ahrs {
        var self: Ahrs = undefined;
        call("FusionAhrsInitialise", .{self.raw()});
        const s: c.FusionAhrsSettings = .{ .sampleRate = settings.sample_rate, .convention = @backingInt(settings.convention), .gain = settings.gain, .gyroscopeRange = settings.gyroscope_range, .accelerationRejection = settings.acceleration_rejection, .magneticRejection = settings.magnetic_rejection, .rejectionTimeout = settings.rejection_timeout };
        call("FusionAhrsSetSettings", .{ self.raw(), &s });
        return self;
    }
    pub fn update(self: *Ahrs, gyro: [3]f32, accel: [3]f32, period: f32, zero_heading: bool) void {
        call("FusionAhrsSetSamplePeriod", .{ self.raw(), period });
        const zero: [3]f32 = @splat(0);
        if (zero_heading) call("fusion_shim_ahrs_update_no_magnetometer", .{ self.raw(), &gyro, &accel }) else call("fusion_shim_ahrs_update", .{ self.raw(), &gyro, &accel, &zero });
    }
    pub fn quaternion(self: *const Ahrs) Quaternion {
        var q: [4]f32 = undefined;
        call("fusion_shim_ahrs_get_quaternion", .{ self.raw_const(), &q });
        return .{ .w = q[0], .x = q[1], .y = q[2], .z = q[3] };
    }
    pub fn set_quaternion(self: *Ahrs, q: Quaternion) void {
        const array: [4]f32 = .{ q.w, q.x, q.y, q.z };
        call("fusion_shim_ahrs_set_quaternion", .{ self.raw(), &array });
    }
    pub fn restart(self: *Ahrs) void {
        const q = self.quaternion();
        call("FusionAhrsRestart", .{self.raw()});
        self.set_quaternion(q);
    }
    pub fn flags(self: *const Ahrs) Flags {
        var f: [4]bool = undefined;
        call("fusion_shim_ahrs_get_flags", .{ self.raw_const(), &f });
        return .{ .startup = f[0], .overrange_recovery = f[1], .acceleration_recovery = f[2], .magnetic_recovery = f[3] };
    }
    pub fn euler(self: *const Ahrs) Euler {
        var e: [3]f32 = undefined;
        call("fusion_shim_ahrs_get_euler", .{ self.raw_const(), &e });
        return .{ .roll = e[0], .pitch = e[1], .yaw = e[2] };
    }
    pub fn gravity(self: *const Ahrs) [3]f32 {
        return self.vector("fusion_shim_ahrs_get_gravity");
    }
    pub fn linear_acceleration(self: *const Ahrs) [3]f32 {
        return self.vector("fusion_shim_ahrs_get_linear_acceleration");
    }
    pub fn earth_acceleration(self: *const Ahrs) [3]f32 {
        return self.vector("fusion_shim_ahrs_get_earth_acceleration");
    }
    fn vector(self: *const Ahrs, comptime name: []const u8) [3]f32 {
        var v: [3]f32 = undefined;
        call(name, .{ self.raw_const(), &v });
        return v;
    }
};
pub const Bias = struct {
    storage: [@sizeOf(c.FusionBias)]u8 align(@alignOf(c.FusionBias)),
    fn raw(self: *Bias) *c.FusionBias {
        return @ptrCast(&self.storage);
    }
    fn raw_const(self: *const Bias) *const c.FusionBias {
        return @ptrCast(&self.storage);
    }
    pub const Settings = struct { sample_rate: f32, stationary_threshold: f32 = 3, stationary_period: f32 = 3 };
    pub fn init(settings: Settings) Bias {
        var self: Bias = undefined;
        call("FusionBiasInitialise", .{self.raw()});
        const s: c.FusionBiasSettings = .{ .sampleRate = settings.sample_rate, .stationaryThreshold = settings.stationary_threshold, .stationaryPeriod = settings.stationary_period };
        call("FusionBiasSetSettings", .{ self.raw(), &s });
        return self;
    }
    pub fn update(self: *Bias, gyro: [3]f32) [3]f32 {
        var corrected: [3]f32 = undefined;
        call("fusion_shim_bias_update", .{ self.raw(), &gyro, &corrected });
        return corrected;
    }
    pub fn offset(self: *const Bias) [3]f32 {
        var v: [3]f32 = undefined;
        call("fusion_shim_bias_get_offset", .{ self.raw_const(), &v });
        return v;
    }
    pub fn set_offset(self: *Bias, value: [3]f32) void {
        call("fusion_shim_bias_set_offset", .{ self.raw(), &value });
    }
};
test "typed AHRS and bias wrappers" {
    var ahrs = Ahrs.init(.{ .sample_rate = 100 });
    var bias = Bias.init(.{ .sample_rate = 100 });
    ahrs.update(bias.update(.{ 0, 0, 0 }), .{ 0, 0, 1 }, 0.01, true);
    try std.testing.expectApproxEqAbs(@as(f32, 1), ahrs.quaternion().w, 0.01);
    _ = ahrs.euler();
    _ = ahrs.flags();
    _ = ahrs.gravity();
    _ = ahrs.linear_acceleration();
    _ = ahrs.earth_acceleration();
    ahrs.restart();
    bias.set_offset(.{ 1, 2, 3 });
    try std.testing.expectEqual(@as(f32, 1), bias.offset()[0]);
}

test "root.zig names only C types, so every C function is reached through call" {
    // A C function named here could be called directly, through an alias or through @call;
    // `call` takes functions by name, so the source needs to name only these types.
    const types = [_][]const u8{ "FusionAhrs", "FusionAhrsSettings", "FusionBias", "FusionBiasSettings" };
    const source = @embedFile("root.zig");
    var rest: []const u8 = source;
    while (std.mem.indexOf(u8, rest, "c.")) |i| {
        var end = i + 2;
        while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) end += 1;
        const name = rest[i + 2 .. end];
        if (end > i + 2 and (i == 0 or !(std.ascii.isAlphanumeric(rest[i - 1]) or rest[i - 1] == '_' or rest[i - 1] == '"'))) {
            const known = for (types) |t| {
                if (std.mem.eql(u8, t, name)) break true;
            } else false;
            if (!known) std.debug.print("root.zig names c.{s}\n", .{name});
            try std.testing.expect(known);
        }
        rest = rest[end..];
    }
}

pub const Attitude = @import("attitude.zig");
test {
    _ = Attitude;
}
