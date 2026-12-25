//! Models a retained engine with no state reload. A clone is software-only.
const provider = @import("provider.zig");
const fakes = @import("crypto_fakes.zig");
const Software = provider.SoftwareSha256;

pub var leased = false;
pub var fail_snapshot = false;
pub var fail_cleanup = false;

pub const Sha256 = extern struct {
    stream: extern union { hw: fakes.Sha256, sw: Software },
    mode: Mode,

    const Self = @This();
    const Mode = enum(u8) { ready, hardware, software };

    pub fn init() Self {
        return .{ .stream = .{ .hw = fakes.Sha256.init() }, .mode = .ready };
    }

    pub fn starts(self: *Self) ?provider.Failure {
        if (leased) return .unavailable;
        leased = true;
        self.mode = .hardware;
        return self.stream.hw.starts();
    }

    pub fn update(self: *Self, bytes: []const u8) ?provider.Failure {
        return switch (self.mode) {
            .ready => .invalid_input,
            .hardware => if (self.stream.hw.update(bytes)) |failure| blk: {
                self.release();
                break :blk failure;
            } else null,
            .software => self.stream.sw.update(bytes),
        };
    }

    pub fn finish(self: *Self, out: *[32]u8) ?provider.Failure {
        defer self.release();
        return switch (self.mode) {
            .ready => .invalid_input,
            .hardware => self.stream.hw.finish(out),
            .software => self.stream.sw.finish(out),
        };
    }

    pub fn clone_into(self: *const Self, dst: *Self) ?provider.Failure {
        if (fail_snapshot) return .hardware_fault;
        const rc = switch (self.mode) {
            .ready => return null,
            .hardware => self.stream.hw.checkpoint(&dst.stream.sw),
            .software => self.stream.sw.clone_into(&dst.stream.sw),
        };
        if (rc == null) dst.mode = .software;
        return rc;
    }

    pub fn free(self: *Self) ?provider.Failure {
        if (self.mode == .hardware and fail_cleanup) return .cleanup_failed;
        defer self.release();
        return switch (self.mode) {
            .ready, .hardware => self.stream.hw.free(),
            .software => self.stream.sw.free(),
        };
    }

    fn release(self: *Self) void {
        if (self.mode == .hardware) leased = false;
        self.mode = .ready;
    }
};
