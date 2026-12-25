const std = @import("std");
const provider = @import("provider.zig");
const options = @import("openthread_options");
const Software = provider.SoftwareSha256;

const Sha256 = extern struct {
    stream: Software,

    pub fn init() Sha256 {
        return .{ .stream = Software.init() };
    }

    pub fn starts(self: *Sha256) ?provider.Failure {
        return self.stream.starts();
    }

    pub fn update(self: *Sha256, bytes: []const u8) ?provider.Failure {
        const room = 64 - @as(usize, @intCast(self.stream.count % 64));
        if (bytes.len < room or !engine_busy) return self.stream.update(bytes);
        // The provider filled part of its RAM tail before trying to claim the engine.
        if (self.stream.update(bytes[0 .. room - 1])) |failure| return failure;
        return .unavailable;
    }

    pub fn finish(self: *Sha256, out: *[32]u8) ?provider.Failure {
        if (!engine_busy) return self.stream.finish(out);
        const used: usize = @intCast(self.stream.count % 64);
        self.stream.tail[used] = 0x80;
        return .unavailable;
    }

    pub fn checkpoint(self: *const Sha256, out: *Software) ?provider.Failure {
        return self.stream.checkpoint(out);
    }

    pub fn clone_into(self: *const Sha256, out: *Sha256) ?provider.Failure {
        return self.stream.clone_into(&out.stream);
    }

    pub fn free(self: *Sha256) ?provider.Failure {
        releases += 1;
        return self.stream.free();
    }
};

var engine_busy = false;
var releases: usize = 0;
var diagnostics: provider.Diagnostics = .{};

pub const openthread_crypto: provider.Provider = .{
    .Sha256 = Sha256,
    .fault_policy = .{ .sha256 = if (options.retry) .retry_software else .fail },
    .diagnostics = &diagnostics,
    .fatal = fatal,
};

fn fatal() noreturn {
    @panic("unexpected SHA cleanup failure");
}

comptime {
    _ = @import("sha256_bridge.zig");
}

extern fn microzig_sha_init(*anyopaque) void;
extern fn microzig_sha_starts(*anyopaque, *u8) c_int;
extern fn microzig_sha_update(*anyopaque, *u8, [*]const u8, usize) c_int;
extern fn microzig_sha_finish(*anyopaque, *u8, *[32]u8) c_int;
extern fn microzig_sha_free(*anyopaque, *const u8) void;

fn check_fallback(claim_in_update: bool) !void {
    const data = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const before = provider.counts(.sha256);
    const before_releases = releases;
    engine_busy = true;
    defer engine_busy = false;
    var raw: Sha256 = undefined;
    var software: u8 = 0;
    microzig_sha_init(&raw);
    defer microzig_sha_free(&raw, &software);
    try std.testing.expectEqual(0, microzig_sha_starts(&raw, &software));
    try std.testing.expectEqual(0, microzig_sha_update(&raw, &software, data, 10));
    try std.testing.expectEqual(0, software);
    if (claim_in_update) {
        try std.testing.expectEqual(0, microzig_sha_update(&raw, &software, data[10..], data.len - 10));
        try std.testing.expectEqual(1, software);
    }
    var got: [32]u8 = undefined;
    try std.testing.expectEqual(0, microzig_sha_finish(&raw, &software, &got));
    try std.testing.expectEqual(1, software);
    try std.testing.expectEqual(before_releases + 1, releases);
    try std.testing.expectEqual(before, provider.counts(.sha256));
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(if (claim_in_update) data else data[0..10], &expected, .{});
    try std.testing.expectEqual(expected, got);
}

test "SHA update selects software when its first claim is busy" {
    try check_fallback(true);
}

test "SHA finish selects software when its first claim is busy" {
    try check_fallback(false);
}
