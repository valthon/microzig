//! Gate G1's root for p256-ct's own callers, built at the image's optimize mode beside p256-ct at
//! ReleaseFast, as images build it. `g1_multiply_blinded` is the driver as a provider binds it,
//! over an engine adapter whose registers are extern functions here. The other exports call each
//! remaining entry point with the arguments the ESP BLE SMP adapter's checks pass (an affine
//! point with z = 1, a comparison with a constant), so that every core function is in the gated
//! object; the OpenThread bridge's checks are gated from their own source by
//! `modules/openthread`'s tests.
const p256_ct = @import("p256_ct");

extern fn g1_engine_begin() bool;
extern fn g1_engine_multiply(k: *const [32]u8, point: ?*const [64]u8) u32;
extern fn g1_engine_read(out: *[64]u8) void;
extern fn g1_engine_end() void;
extern fn g1_rng(buf: *[32]u8) bool;

const Engine = struct {
    pub fn begin(_: *Engine) error{Busy}!void {
        if (!g1_engine_begin()) return error.Busy;
    }

    pub fn multiply(_: *Engine, k: *const [32]u8, point: ?*const [64]u8) error{ InvalidPoint, Timeout }!void {
        switch (g1_engine_multiply(k, point)) {
            0 => {},
            1 => return error.InvalidPoint,
            else => return error.Timeout,
        }
    }

    pub fn read(_: *Engine, out: *[64]u8) void {
        g1_engine_read(out);
    }

    pub fn end(_: *Engine) void {
        g1_engine_end();
    }
};

fn fill(_: *anyopaque, buf: []u8) error{RngFailed}!void {
    if (!g1_rng(buf[0..32])) return error.RngFailed;
}

/// Validate, Draw, Prepare, scrub, the two calls and Release.
export fn g1_multiply_blinded(k: *const [32]u8, point: *const [64]u8, out: *[64]u8) i32 {
    var engine: Engine = .{};
    var context: u8 = 0;
    p256_ct.Blinded(Engine).run(&engine, k, point, .{ .context = &context, .fill = fill }, out) catch |e| return switch (e) {
        error.InvalidScalar => 1,
        error.RngFailed => 2,
        error.Busy => 3,
        error.InvalidPoint => 4,
        error.Timeout => 5,
    };
    return 0;
}

/// Validate, scrub, the one call and Release.
export fn g1_multiply_direct(k: *const [32]u8, point: *const [64]u8, out: *[64]u8) i32 {
    var engine: Engine = .{};
    p256_ct.Direct(Engine).run(&engine, k, point, out) catch |e| return switch (e) {
        error.InvalidScalar => 1,
        error.RngFailed => 2,
        error.Busy => 3,
        error.InvalidPoint => 4,
        error.Timeout => 5,
    };
    return 0;
}

/// The engine adapter of an engine that doubles the point for k = 1 (the ESP32-C6's).
const DoublingEngine = struct {
    inner: Engine = .{},

    pub const doubles_one = true;

    pub fn begin(self: *DoublingEngine) error{Busy}!void {
        return self.inner.begin();
    }

    pub fn multiply(self: *DoublingEngine, k: *const [32]u8, point: ?*const [64]u8) error{ InvalidPoint, Timeout }!void {
        return self.inner.multiply(k, point);
    }

    pub fn read(self: *DoublingEngine, out: *[64]u8) void {
        self.inner.read(out);
    }

    pub fn end(self: *DoublingEngine) void {
        self.inner.end();
    }
};

/// Validate, scrub, the one call, the select of the point for k = 1, and Release.
export fn g1_multiply_direct_one(k: *const [32]u8, point: *const [64]u8, out: *[64]u8) i32 {
    var engine: DoublingEngine = .{};
    p256_ct.Direct(DoublingEngine).run(&engine, k, point, out) catch |e| return switch (e) {
        error.InvalidScalar => 1,
        error.RngFailed => 2,
        error.Busy => 3,
        error.InvalidPoint => 4,
        error.Timeout => 5,
    };
    return 0;
}

/// A peer key's curve check and a private key's range check, one verdict.
export fn g1_peer_check(x: *const [32]u8, y: *const [32]u8, k: *const [32]u8) bool {
    var one: [32]u8 = @splat(0);
    one[31] = 1;
    return (p256_ct.on_curve(x, y, &one) & p256_ct.scalar_check(k)) == p256_ct.all_ones;
}

/// A comparison of a secret with a constant.
export fn g1_equal(k: *const [32]u8, debug: *const [32]u8) bool {
    return p256_ct.equal32(k, debug) == p256_ct.all_ones;
}
