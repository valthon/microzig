//! Provider for Bluetooth pairing over the Secure Engine and RADIOAES. See
//! docs/design/efr32mg24-crypto.md.
const std = @import("std");
const SMP_Crypto = @import("microzig").drivers.base.SMP_Crypto;
const se = @import("se.zig");
const radioaes = @import("radioaes.zig");

/// Both engines must have been started with `se.init` and `radioaes.init`.
pub fn interface() SMP_Crypto {
    return Provider(se, radioaes).interface;
}

fn Provider(comptime engine: type, comptime cipher: type) type {
    return struct {
        const interface: SMP_Crypto = .{ .ptr = undefined, .vtable = &.{
            .random_fn = random,
            .encrypt_fn = encrypt,
            .start_fn = start,
            .step_fn = step,
            .cancel_fn = cancel,
        } };

        fn random(_: *anyopaque, out: []u8) SMP_Crypto.Error!void {
            engine.random(out) catch return error.CryptoFailed;
        }

        fn encrypt(_: *anyopaque, key: *const [16]u8, block: *const [16]u8) SMP_Crypto.Error![16]u8 {
            var output: [16]u8 = undefined;
            defer std.crypto.secureZero(u8, &output);
            cipher.encrypt_block(key, block, &output) catch return error.CryptoFailed;
            return output;
        }

        fn start(_: *anyopaque, job: SMP_Crypto.Job) SMP_Crypto.Error!void {
            (switch (job) {
                .key_pair => engine.start_key_pair(),
                .dh => |*dh_job| engine.start_multiply(&dh_job.private, &.{ .x = dh_job.peer.x, .y = dh_job.peer.y }),
            }) catch return error.CryptoFailed;
        }

        fn step(_: *anyopaque) SMP_Crypto.Error!?SMP_Crypto.Result {
            var result = (engine.poll() catch return error.CryptoFailed) orelse return null;
            defer std.crypto.secureZero(u8, std.mem.asBytes(&result));
            switch (result) {
                .point => |*point| return .{ .dh = point.x },
                .key_pair => |*pair| {
                    // A working generator never draws it, so there is no
                    // second attempt that would hide a broken one.
                    if (std.crypto.timing_safe.eql([32]u8, pair.private, debug_key)) return error.CryptoFailed;
                    return .{ .key_pair = .{
                        .public = .{ .x = pair.public.x, .y = pair.public.y },
                        .private = pair.private,
                    } };
                },
            }
        }

        fn cancel(_: *anyopaque) void {
            engine.cancel();
        }
    };
}

/// Core v6.2 Vol 3 Part H 2.3.5.6.1, big-endian.
const debug_key: [32]u8 = blk: {
    var bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &bytes, 0x3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd, .big);
    break :blk bytes;
};

const mailbox = @import("se_sequence_test.zig");
const aes = @import("radioaes_sequence_test.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const model = struct {
    var secure_engine: mailbox.Harness = undefined;
    var radio_aes: aes.Harness = undefined;

    const engine = struct {
        const driver = &secure_engine.memory.driver;
        fn random(out: []u8) !void {
            return driver.random(out);
        }
        fn start_key_pair() !void {
            return driver.start_key_pair();
        }
        fn start_multiply(scalar: *const [32]u8, point: *const se.Point) !void {
            return driver.start_multiply(scalar, point);
        }
        fn poll() !?se.Result {
            return driver.poll();
        }
        fn cancel() void {
            driver.cancel();
        }
    };
    const cipher = struct {
        fn encrypt_block(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) !void {
            return radio_aes.engine.encrypt(key, input, output);
        }
    };

    fn ready() !SMP_Crypto {
        try secure_engine.ready();
        try radio_aes.ready();
        return Provider(engine, cipher).interface;
    }

    fn job_wiped() bool {
        return engine.driver.job == .none and mailbox.all_wiped(&engine.driver.job_block);
    }

    fn finish(crypto: SMP_Crypto) !SMP_Crypto.Result {
        for (0..10_000) |_| {
            if (try crypto.step()) |result| return result;
        }
        return error.NoResult;
    }
};

const dh: SMP_Crypto.Job = .{ .dh = .{
    .private = mailbox.secret,
    .peer = .{ .x = mailbox.peer.x, .y = mailbox.peer.y },
} };

test "a DH job returns the shared x and wipes the job" {
    const crypto = try model.ready();
    try crypto.start(dh);
    try expect(!model.job_wiped());
    try expectEqual(SMP_Crypto.Result{ .dh = mailbox.shared_x }, try model.finish(crypto));
    try expect(model.job_wiped());
}

test "a key pair belongs together" {
    const crypto = try model.ready();
    model.secure_engine.model.private = mailbox.secret;
    try crypto.start(.key_pair);
    const pair = (try model.finish(crypto)).key_pair;
    try expectEqual(mailbox.secret, pair.private);
    const P256 = std.crypto.ecc.P256;
    const public = (try P256.basePoint.mul(pair.private, .big)).affineCoordinates();
    try expectEqual(public.x.toBytes(.big), pair.public.x);
    try expectEqual(public.y.toBytes(.big), pair.public.y);
    try expect(model.job_wiped());
}

test "the debug key is refused without another draw" {
    const crypto = try model.ready();
    // The private key of the debug pair as Core v6.2 Vol 3 Part H 2.3.5.6.1
    // prints it, not the constant under test.
    _ = try std.fmt.hexToBytes(&model.secure_engine.model.private, "3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd");
    try crypto.start(.key_pair);
    try expectError(error.CryptoFailed, model.finish(crypto));
    try expectEqual(2, model.secure_engine.model.commands);
    try expect(model.job_wiped());
    // The next pair is unaffected.
    model.secure_engine.model.private = mailbox.secret;
    try crypto.start(.key_pair);
    _ = try model.finish(crypto);
}

test "a failed start leaves no job" {
    const crypto = try model.ready();
    var jobs: [6]SMP_Crypto.Job = @splat(dh);
    jobs[0].dh.private = @splat(0);
    jobs[1].dh.private = @splat(0xff);
    jobs[2].dh.peer.y[31] ^= 1;
    jobs[3].dh.peer = .{ .x = @splat(0), .y = @splat(0) };
    jobs[4].dh.peer.x = @splat(0xff);
    jobs[5].dh.peer.y = @splat(0xff);
    for (jobs) |job| {
        try expectError(error.CryptoFailed, crypto.start(job));
        try expect(model.job_wiped());
    }
    try expectEqual(0, model.secure_engine.model.commands);
    model.secure_engine.model.room = 0;
    for ([_]SMP_Crypto.Job{ dh, .key_pair }) |job| {
        try expectError(error.CryptoFailed, crypto.start(job));
        try expect(model.job_wiped());
    }
    model.secure_engine.model.room = 100;
    try crypto.start(dh);
    try expectEqual(SMP_Crypto.Result{ .dh = mailbox.shared_x }, try model.finish(crypto));
}

test "a job goes on after a step without a result and an encrypt" {
    const crypto = try model.ready();
    for ([_]SMP_Crypto.Job{ dh, .key_pair }) |job| {
        try crypto.start(job);
        try expectEqual(null, try crypto.step());
        // FIPS 197 Appendix C.1.
        const key: [16]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
        const input: [16]u8 = .{ 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff };
        const wanted: [16]u8 = .{ 0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30, 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a };
        try expectEqual(wanted, try crypto.encrypt(&key, &input));
        const result = try model.finish(crypto);
        if (job == .dh) try expectEqual(mailbox.shared_x, result.dh);
    }
}

test "every failure of an engine becomes CryptoFailed" {
    const crypto = try model.ready();
    var out: [8]u8 = @splat(0xaa);
    model.secure_engine.answer(&.{.{ .code = 1 }});
    try expectError(error.CryptoFailed, crypto.random(&out));
    try expect(std.mem.allEqual(u8, &out, 0));
    try crypto.random(&out);
    try expect(!std.mem.allEqual(u8, &out, 0));
    model.radio_aes.model.fail_next = true;
    try expectError(error.CryptoFailed, crypto.encrypt(&@splat(1), &@splat(2)));
    model.secure_engine.forget();
    model.secure_engine.answer(&.{.{ .code = 1 }});
    try crypto.start(dh);
    try expectError(error.CryptoFailed, model.finish(crypto));
    try expect(model.job_wiped());
}

test "cancel ends the job" {
    const crypto = try model.ready();
    crypto.cancel();
    for ([_]SMP_Crypto.Job{ dh, .key_pair }) |job| {
        try crypto.start(job);
        crypto.cancel();
        try expect(model.job_wiped());
    }
    try crypto.start(dh);
    try expectEqual(SMP_Crypto.Result{ .dh = mailbox.shared_x }, try model.finish(crypto));
}
