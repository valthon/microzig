//! The ESP KAT image's SHA-256 checks (docs/design/openthread.md, Consumer trace, ESP32-C6 and
//! ESP32-H2 SHA): Mbed TLS's SHA-256, HMAC and HKDF entry points on the SHA accelerator, against
//! `std` and the RFC vectors of `sha_kat_rules.zig`:
//! - every message length up to `padding_max`, in one update and in three, each with the blocks
//!   the accelerator must run for it;
//! - a context cloned part way and both copies continued, interleaved, to different messages;
//! - RFC 4231 HMAC-SHA-256 and RFC 5869 HKDF-SHA-256;
//! - the software retry: for each block of each retry case, a fresh context whose accelerator
//!   reports a fault on that block, after it has run it; the digest must be the same, with one
//!   fault and one retry counted and no block on the accelerator after the fault.
//! The image's block function (`openthread_cli.zig`) counts blocks and reports the fault.
const std = @import("std");
const ot = @import("openthread");
const rules = @import("sha_kat_rules.zig");
const root = @import("root");
const c = ot.c;
const provider = ot.crypto_provider;
const Sha256 = std.crypto.hash.sha2.Sha256;

fn digest_of(message: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha256.hash(message, &out, .{});
    return out;
}

/// Mbed TLS's SHA-256 over `message`, fed in `parts` updates.
fn mbedtls_digest(message: []const u8, parts: usize, out: *[32]u8) bool {
    var ctx: c.mbedtls_sha256_context = undefined;
    c.mbedtls_sha256_init(&ctx);
    defer c.mbedtls_sha256_free(&ctx);
    if (c.mbedtls_sha256_starts(&ctx, 0) != 0) return false;
    for (0..parts) |part| {
        const bounds = rules.part_bounds(.{ .len = message.len, .parts = parts }, part);
        if (c.mbedtls_sha256_update(&ctx, message[bounds.start..].ptr, bounds.end - bounds.start) != 0) return false;
    }
    return c.mbedtls_sha256_finish(&ctx, out) == 0;
}

fn padding(comptime print: anytype) bool {
    var message: [rules.padding_max]u8 = undefined;
    rules.fill(&message);
    for (0..rules.padding_max + 1) |len| {
        const want = digest_of(message[0..len]);
        inline for (.{ 1, 3 }) |parts| {
            var got: [32]u8 = undefined;
            const before = root.sha_blocks;
            const ok = mbedtls_digest(message[0..len], parts, &got);
            const blocks = root.sha_blocks -% before;
            if (!ok or !std.mem.eql(u8, &got, &want) or blocks != rules.blocks_for(len)) {
                print("ESPSHA padding len={d} parts={d} ok={} blocks={d} expected={d} match={}\r\n", .{
                    len, parts, ok, blocks, rules.blocks_for(len), std.mem.eql(u8, &got, &want),
                });
                return false;
            }
        }
    }
    return true;
}

/// One context hashes 80 bytes and is cloned; the original and the clone then take turns on two
/// different continuations, each crossing a block boundary.
fn clones(comptime print: anytype) bool {
    var message: [192]u8 = undefined;
    rules.fill(&message);
    var original: c.mbedtls_sha256_context = undefined;
    var copy: c.mbedtls_sha256_context = undefined;
    c.mbedtls_sha256_init(&original);
    defer c.mbedtls_sha256_free(&original);
    c.mbedtls_sha256_init(&copy);
    defer c.mbedtls_sha256_free(&copy);
    var out: [2][32]u8 = undefined;
    const before = root.sha_blocks;
    if (c.mbedtls_sha256_starts(&original, 0) != 0 or c.mbedtls_sha256_update(&original, &message, 80) != 0) return false;
    c.mbedtls_sha256_clone(&copy, &original);
    const ok = c.mbedtls_sha256_update(&original, message[80..].ptr, 32) == 0 and
        c.mbedtls_sha256_update(&copy, message[112..].ptr, 80) == 0 and
        c.mbedtls_sha256_update(&original, message[112..].ptr, 40) == 0 and
        c.mbedtls_sha256_finish(&original, &out[0]) == 0 and
        c.mbedtls_sha256_finish(&copy, &out[1]) == 0;
    // The original hashes bytes 0..152, the copy 0..80 then 112..192.
    var continued: [160]u8 = undefined;
    @memcpy(continued[0..80], message[0..80]);
    @memcpy(continued[80..160], message[112..192]);
    const blocks = root.sha_blocks -% before;
    // Each message's blocks, less the one full block of the 80 bytes they share, run once.
    const want = rules.blocks_for(152) + rules.blocks_for(160) - 80 / 64;
    const matched = ok and std.mem.eql(u8, &out[0], &digest_of(message[0..152])) and
        std.mem.eql(u8, &out[1], &digest_of(&continued));
    if (!matched or blocks != want) print("ESPSHA clone ok={} matched={} blocks={d} expected={d}\r\n", .{ ok, matched, blocks, want });
    return matched and blocks == want;
}

fn hmac(comptime print: anytype, case: rules.Hmac) bool {
    const md = c.mbedtls_md_info_from_type(c.MBEDTLS_MD_SHA256);
    var mac: [32]u8 = undefined;
    const before = root.sha_blocks;
    const rc = c.mbedtls_md_hmac(md, case.key.ptr, case.key.len, case.data.ptr, case.data.len, &mac);
    const on_accelerator = root.sha_blocks != before;
    const ok = rc == 0 and on_accelerator and std.mem.eql(u8, mac[0..case.mac.len], case.mac);
    if (!ok) print("ESPSHA {s} rc={d} on_accelerator={}\r\n", .{ case.name, rc, on_accelerator });
    return ok;
}

fn hkdf(comptime print: anytype, case: rules.Hkdf) bool {
    const md = c.mbedtls_md_info_from_type(c.MBEDTLS_MD_SHA256);
    var okm: [82]u8 = undefined;
    const before = root.sha_blocks;
    const rc = c.mbedtls_hkdf(md, case.salt.ptr, case.salt.len, case.ikm.ptr, case.ikm.len, case.info.ptr, case.info.len, &okm, case.okm.len);
    const on_accelerator = root.sha_blocks != before;
    const ok = rc == 0 and on_accelerator and std.mem.eql(u8, okm[0..case.okm.len], case.okm);
    if (!ok) print("ESPSHA {s} rc={d} on_accelerator={}\r\n", .{ case.name, rc, on_accelerator });
    return ok;
}

/// Faults the checks reported on purpose, which the provider's SHA-256 counts must equal.
var injected: u32 = 0;

fn retry(comptime print: anytype, case: rules.Retry) bool {
    var message: [rules.retry_max]u8 = undefined;
    rules.fill(&message);
    const want = digest_of(message[0..case.len]);
    const blocks = rules.blocks_for(case.len);
    for (0..blocks) |failing| {
        const before = provider.counts(.sha256);
        const blocks_before = root.sha_blocks;
        root.sha_fault_at = blocks_before +% @as(u32, @intCast(failing));
        var got: [32]u8 = undefined;
        const ok = mbedtls_digest(message[0..case.len], case.parts, &got);
        const fired = root.sha_fault_at == null;
        root.sha_fault_at = null;
        if (fired) injected += 1;
        const after = provider.counts(.sha256);
        const ran = root.sha_blocks -% blocks_before;
        if (!ok or !fired or !std.mem.eql(u8, &got, &want) or after.faults -% before.faults != 1 or
            after.retries -% before.retries != 1 or ran != failing + 1)
        {
            print("ESPSHA retry len={d} parts={d} block={d} ok={} fired={} faults={d} retries={d} accelerator_blocks={d}\r\n", .{
                case.len, case.parts, failing, ok, fired, after.faults -% before.faults, after.retries -% before.retries, ran,
            });
            return false;
        }
    }
    return true;
}

pub fn run(comptime R: type, comptime print: anytype) void {
    injected = 0;
    const start = provider.counts(.sha256);
    R.check("sha_padding_every_boundary", padding(print));
    R.check("sha_clone_interleaved", clones(print));
    inline for (rules.hmac_cases) |case| R.check("sha_hmac_" ++ case.name, hmac(print, case));
    inline for (rules.hkdf_cases) |case| R.check("sha_hkdf_" ++ case.name, hkdf(print, case));
    inline for (rules.retry_cases) |case| {
        R.check(std.fmt.comptimePrint("sha_retry_len{d}_parts{d}_each_block", .{ case.len, case.parts }), retry(print, case));
    }
    const end = provider.counts(.sha256);
    print("ESPSHA provider SHA-256 faults={d} retries={d} injected={d}\r\n", .{ end.faults -% start.faults, end.retries -% start.retries, injected });
    R.check("sha_faults_only_injected", end.faults -% start.faults == injected and end.retries -% start.retries == injected);
}
