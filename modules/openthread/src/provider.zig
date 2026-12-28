//! Image-wide OpenThread crypto contract. Port adapters own hardware arbitration.
const std = @import("std");
const SoftwareHash = std.crypto.hash.sha2.Sha256;

pub const Scalar = [32]u8;
pub const Affine = extern struct { x: Scalar, y: Scalar };
pub const Jacobian = extern struct { x: Scalar, y: Scalar, z: Scalar };
pub const Failure = union(enum) {
    unavailable,
    invalid_input,
    rng_failed: c_int,
    hardware_fault,
    cleanup_failed,
};

pub const Policy = enum { fail, retry_software };
pub const Secrecy = enum { secret, public };
pub const Rng = struct {
    call: ?*const fn (?*anyopaque, [*]u8, usize) callconv(.c) c_int,
    context: ?*anyopaque,
};

pub const Steps = struct {
    double_jac: *const fn (*Jacobian, *const Jacobian) ?Failure,
    add_mixed: *const fn (*Jacobian, *const Jacobian, *const Affine) ?Failure,
    normalize_jac: *const fn (*Jacobian) ?Failure,
};

pub const Multiply = struct {
    run: *const fn (*Affine, *const Scalar, *const Affine, Secrecy, Rng) ?Failure,
    /// Non-null binds `secret` requests. The cost is read at run time: a provider whose cost
    /// depends on the board sets it once at its start, before OpenThread's first request, and
    /// never after; a provider whose cost is fixed at build points at a constant. The provider
    /// refuses a zero cost where it makes the entry the cost comes from.
    secret_max_us: ?*const u32 = null,
    public_max_us: ?u32 = null,
    /// False leaves every term by the group's generator object to the steps
    /// or software. The dispatcher recognises such a term by the address the
    /// caller passed, never by the point's value.
    generator: bool = true,
};

pub const Family = enum { sha256, p256 };

pub const Counts = struct {
    faults: u32 = 0,
    retries: u32 = 0,
};

const AtomicCounts = struct {
    faults: std.atomic.Value(u32) = .init(0),
    retries: std.atomic.Value(u32) = .init(0),
};

/// The hardware image owns this storage for its lifetime.
pub const Diagnostics = struct {
    sha256: AtomicCounts = .{},
    p256: AtomicCounts = .{},
};

/// Returns independently sampled, wrapping counters for accepted faults
/// (including cleanup failures) and attempted software recovery.
pub fn counts(comptime family: Family) Counts {
    const diagnostics = selected.diagnostics orelse return .{};
    const counters = &@field(diagnostics, @tagName(family));
    return .{
        .faults = counters.faults.load(.monotonic),
        .retries = counters.retries.load(.monotonic),
    };
}

pub fn record_fault(comptime family: Family) void {
    if (selected.diagnostics) |diagnostics|
        _ = @field(diagnostics, @tagName(family)).faults.fetchAdd(1, .monotonic);
}

pub fn record_retry(comptime family: Family) void {
    if (selected.diagnostics) |diagnostics|
        _ = @field(diagnostics, @tagName(family)).retries.fetchAdd(1, .monotonic);
}

pub const Provider = struct {
    Sha256: type = SoftwareSha256,
    p256: struct {
        steps: ?Steps = null,
        multiply: ?Multiply = null,
    } = .{},
    fault_policy: struct {
        sha256: Policy = .fail,
        p256: Policy = .fail,
    } = .{},
    diagnostics: ?*Diagnostics = null,
    fatal: ?*const fn () noreturn = null,
};

const root = @import("root");
pub const selected: Provider = if (@hasDecl(root, "openthread_crypto")) root.openthread_crypto else .{};

pub const SoftwareSha256 = BlockSha256(software_block);

/// Streaming adapter for engines that can load and export SHA-256 chaining words.
pub fn BlockSha256(comptime block: fn (*[8]u32, *const [64]u8) ?Failure) type {
    return extern struct {
        state: [8]u32,
        tail: [64]u8,
        // OpenThread’s heap provides only pointer alignment on 32-bit targets.
        count: u64 align(@alignOf(u32)),

        const Self = @This();
        const max_bytes = std.math.maxInt(u61);

        pub fn init() Self {
            return std.mem.zeroes(Self);
        }

        pub fn starts(self: *Self) ?Failure {
            self.wipe();
            self.state = SoftwareHash.init(.{}).s;
            return null;
        }

        pub fn update(self: *Self, bytes: []const u8) ?Failure {
            if (bytes.len > max_bytes - self.count) return .invalid_input;
            return self.feed(bytes);
        }

        const Route = enum { unclaimed, hardware, software };

        fn feed(self: *Self, bytes: []const u8) ?Failure {
            var route: Route = .unclaimed;
            var input = bytes;
            const used: usize = @intCast(self.count % 64);
            self.count += input.len;
            if (used != 0) {
                const fill = @min(input.len, 64 - used);
                @memcpy(self.tail[used..][0..fill], input[0..fill]);
                if (used + fill < 64) return null;
                if (self.compress_block(&route, &self.tail)) |failure| return failure;
                input = input[fill..];
            }
            while (input.len >= 64) {
                if (self.compress_block(&route, input[0..64])) |failure| return failure;
                input = input[64..];
            }
            @memcpy(self.tail[0..input.len], input);
            return null;
        }

        pub fn finish(self: *Self, out: *[32]u8) ?Failure {
            if (self.pad()) |failure| return failure;
            for (self.state, 0..) |word, i|
                std.mem.writeInt(u32, out[i * 4 ..][0..4], word, .big);
            self.wipe();
            return null;
        }

        fn pad(self: *Self) ?Failure {
            var route: Route = .unclaimed;
            const used: usize = @intCast(self.count % 64);
            self.tail[used] = 0x80;
            @memset(self.tail[used + 1 ..], 0);
            if (used >= 56) {
                if (self.compress_block(&route, &self.tail)) |failure| return failure;
                @memset(&self.tail, 0);
            }
            std.mem.writeInt(u64, self.tail[56..64], self.count * 8, .big);
            return self.compress_block(&route, &self.tail);
        }

        fn compress_block(self: *Self, route: *Route, data: *const [64]u8) ?Failure {
            if (block == software_block or route.* == .software)
                return software_block(&self.state, data);
            var candidate = self.state;
            defer std.crypto.secureZero(u32, &candidate);
            if (block(&candidate, data)) |failure| {
                if (failure != .unavailable) return failure;
                if (route.* == .hardware) return .hardware_fault;
                route.* = .software;
                return software_block(&self.state, data);
            }
            route.* = .hardware;
            self.state = candidate;
            return null;
        }

        /// A copy of the last committed prefix, safe to continue without hardware.
        pub fn checkpoint(self: *const Self, dst: *SoftwareSha256) ?Failure {
            dst.* = .{ .state = self.state, .tail = self.tail, .count = self.count };
            return null;
        }

        pub fn clone_into(self: *const Self, dst: *Self) ?Failure {
            dst.* = self.*;
            return null;
        }

        pub fn free(self: *Self) ?Failure {
            self.wipe();
            return null;
        }

        fn wipe(self: *Self) void {
            std.crypto.secureZero(u8, std.mem.asBytes(self));
        }
    };
}

fn software_block(state: *[8]u32, block: *const [64]u8) ?Failure {
    var hash = SoftwareHash.init(.{});
    defer std.crypto.secureZero(u8, std.mem.asBytes(&hash));
    hash.s = state.*;
    hash.update(block);
    state.* = hash.s;
    return null;
}
