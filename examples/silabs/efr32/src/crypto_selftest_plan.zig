//! Test vectors of `crypto_selftest`, a small CCM, and the order of its
//! resets. The host tests check all of it against std.
const std = @import("std");
const P256 = std.crypto.ecc.P256;
const Aes = std.crypto.core.aes.Aes128;

pub fn hex(comptime text: []const u8) [text.len / 2]u8 {
    return comptime blk: {
        @setEvalBranchQuota(200_000);
        var bytes: [text.len / 2]u8 = undefined;
        for (&bytes, 0..) |*byte, index|
            byte.* = std.fmt.parseInt(u8, text[2 * index ..][0..2], 16) catch unreachable;
        break :blk bytes;
    };
}

pub const Point = struct { x: [32]u8, y: [32]u8 };

/// FIPS 197 Appendix C.1, then SP 800-38A F.1.1.
pub const aes_vectors = [_]struct { key: [16]u8, plain: []const u8, cipher: []const u8 }{
    .{
        .key = hex("000102030405060708090a0b0c0d0e0f"),
        .plain = &hex("00112233445566778899aabbccddeeff"),
        .cipher = &hex("69c4e0d86a7b0430d8cdb78070b4c55a"),
    },
    .{
        .key = hex("2b7e151628aed2a6abf7158809cf4f3c"),
        .plain = &hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51" ++
            "30c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710"),
        .cipher = &hex("3ad77bb40d7a3660a89ecaf32466ef97f5d3d58503b9699de785895a96fdbaaf" ++
            "43b1cd7f598ece23881b00e3ed0306887b0c785e27e8ad3f8223207104725dd4"),
    },
};

/// RFC 4493 section 4. The messages are the first bytes of the SP 800-38A
/// plaintext, under its key.
pub const cmac_vectors = [_]struct { len: usize, mac: [16]u8 }{
    .{ .len = 0, .mac = hex("bb1d6929e95937287fa37d129b756746") },
    .{ .len = 16, .mac = hex("070a16b46b4d4144f79bdd9dd04a287c") },
    .{ .len = 40, .mac = hex("dfa66747de9ae63030ca32611497c827") },
    .{ .len = 64, .mac = hex("51f0bebf7e3b9d92fc49741779363cfe") },
};

/// RFC 3610 section 8, packet vectors 1 to 3 and 7. The packet is 00 01 02
/// up to its length, and its first eight bytes are not encrypted.
pub const ccm_key = hex("c0c1c2c3c4c5c6c7c8c9cacbcccdcecf");
pub const ccm_vectors = [_]struct { nonce: [13]u8, sealed: []const u8, tag_len: usize }{
    .{ .nonce = hex("00000003020100a0a1a2a3a4a5"), .tag_len = 8, .sealed = &hex("588c979a61c663d2f066d0c2c0f989806d5f6b61dac38417e8d12cfdf926e0") },
    .{ .nonce = hex("00000004030201a0a1a2a3a4a5"), .tag_len = 8, .sealed = &hex("72c91a36e135f8cf291ca894085c87e3cc15c439c9e43a3ba091d56e10400916") },
    .{ .nonce = hex("00000005040302a0a1a2a3a4a5"), .tag_len = 8, .sealed = &hex("51b1e5f44a197d1da46b0f8e2d282ae871e838bb64da8596574adaa76fbd9fb0c5") },
    .{ .nonce = hex("00000009080706a0a1a2a3a4a5"), .tag_len = 10, .sealed = &hex("0135d1b2c95f41d5d1d4fec185d166b8094e999dfed96c048c56602c97acbb7490") },
};
pub const ccm_header_len = 8;
pub const ccm_packet: [40]u8 = blk: {
    var bytes: [40]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = i;
    break :blk bytes;
};

/// CCM of RFC 3610 with a nonce of 13 bytes. `output` takes the ciphertext
/// and the tag. The cipher has `encrypt(output, input) !void`.
pub fn ccm(cipher: anytype, nonce: [13]u8, header: []const u8, plain: []const u8, output: []u8, tag_len: usize) !void {
    std.debug.assert(header.len != 0 and header.len <= 14 and output.len == plain.len + tag_len);
    var mac: [16]u8 = undefined;
    mac[0] = @intCast(0x40 | (tag_len - 2) / 2 << 3 | 1);
    mac[1..14].* = nonce;
    std.mem.writeInt(u16, mac[14..16], @intCast(plain.len), .big);
    try cipher.encrypt(&mac, &@as([16]u8, mac));
    mac[1] ^= @intCast(header.len);
    for (mac[2..][0..header.len], header) |*byte, value| byte.* ^= value;
    try cipher.encrypt(&mac, &@as([16]u8, mac));

    var counter: [16]u8 = undefined;
    counter[0] = 1;
    counter[1..14].* = nonce;
    var stream: [16]u8 = undefined;
    var done: usize = 0;
    var block: u16 = 1;
    while (done < plain.len) : (block += 1) {
        const len = @min(plain.len - done, 16);
        for (mac[0..len], plain[done..][0..len]) |*byte, value| byte.* ^= value;
        try cipher.encrypt(&mac, &@as([16]u8, mac));
        std.mem.writeInt(u16, counter[14..16], block, .big);
        try cipher.encrypt(&stream, &counter);
        for (output[done..][0..len], plain[done..][0..len], stream[0..len]) |*byte, value, mask| byte.* = value ^ mask;
        done += len;
    }
    std.mem.writeInt(u16, counter[14..16], 0, .big);
    try cipher.encrypt(&stream, &counter);
    for (output[plain.len..], mac[0..tag_len], stream[0..tag_len]) |*byte, value, mask| byte.* = value ^ mask;
}

/// Core Vol 6 Part C 1: START_ENC_RSP and a data packet of each side. The
/// headers are those of the packets without NESN, SN and MD.
pub const ble_key = hex("99ad1b5226a37e3e058e3b8e27c2c666");
pub const ble_vectors = [_]struct { nonce: [13]u8, header: u8, plain: []const u8, cipher: []const u8, mic: [4]u8 }{
    .{
        .nonce = hex("000000008024abdcbabebaafde"),
        .header = 0x03,
        .plain = &hex("06"),
        .cipher = &hex("9f"),
        .mic = hex("cda7f448"),
    },
    .{
        .nonce = hex("000000000024abdcbabebaafde"),
        .header = 0x03,
        .plain = &hex("06"),
        .cipher = &hex("a3"),
        .mic = hex("4c13a415"),
    },
    .{
        .nonce = hex("010000008024abdcbabebaafde"),
        .header = 0x02,
        .plain = &hex("1700636465666768696a6b6c6d6e6f707131323334353637383930"),
        .cipher = &hex("7a70d66415226df26b17839a060405596bd6564f796b5b9ce6ff32"),
        .mic = hex("f75a6d33"),
    },
    .{
        .nonce = hex("010000000024abdcbabebaafde"),
        .header = 0x02,
        .plain = &hex("170037363534333231304142434445464748494a4b4c4d4e4f5051"),
        .cipher = &hex("f38881e7bd94c9c369b9a66846dd4786aa8c39ce540d0dae3adcdf"),
        .mic = hex("89b96088"),
    },
};
pub const ble_max_len = 251;

/// IEEE 802.15.4-2006 Annex C.2.1 to C.2.3: beacon, data and command.
pub const mac_address = hex("010000000048deac");
pub const mac_vectors = [_]struct { level: u3, header: []const u8, plain: []const u8, cipher: []const u8, tag: []const u8 }{
    .{
        .level = 2,
        .header = &hex("08d0842143010000000048deac020500000055cf000051525354"),
        .plain = "",
        .cipher = "",
        .tag = &hex("223bc1ec841ab553"),
    },
    .{
        .level = 4,
        .header = &hex("69dc842143020000000048deac010000000048deac0405000000"),
        .plain = "abcd",
        .cipher = &hex("d43e022b"),
        .tag = "",
    },
    .{
        .level = 6,
        .header = &hex("2bdc842143020000000048deacffff010000000048deac060500000001"),
        .plain = &hex("ce"),
        .cipher = &hex("d8"),
        .tag = &hex("4fde529061f9c6f1"),
    },
};

/// FIPS 180-4 examples of NIST, and the empty message.
pub const hash_vectors = [_]struct { message: []const u8, digest: [32]u8 }{
    .{ .message = "", .digest = hex("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855") },
    .{ .message = "abc", .digest = hex("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") },
    .{
        .message = "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
        .digest = hex("248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
    },
};
pub const million_a = hex("cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0");

/// Longer than one hash command and unlike any shifted copy of itself.
pub const hash_input: [2100]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var bytes: [2100]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i *% 167 +% i / 256);
    break :blk bytes;
};
/// On both sides of the shortest run for the engine and of the longest one,
/// with the commands that the whole blocks need.
pub const hash_cases = [_]struct { len: usize, commands: u32 }{
    .{ .len = 448, .commands = 0 },
    .{ .len = 511, .commands = 0 },
    .{ .len = 512, .commands = 1 },
    .{ .len = 513, .commands = 1 },
    .{ .len = 1024, .commands = 1 },
    .{ .len = 1025, .commands = 1 },
    .{ .len = 1535, .commands = 1 },
    .{ .len = 1536, .commands = 2 },
    .{ .len = 2048, .commands = 2 },
};

pub const Multiplication = struct { scalar: [32]u8, public: Point, peer: Point, shared_x: [32]u8 };

/// NIST CAVP, ECC CDH primitive, P-256, COUNT 0 to 2, then the debug keys of
/// Core v6.2 Vol 2 Part G 7.1.2.1 (Vol 3 Part H 2.3.5.6.1).
pub const multiplications = [_]Multiplication{
    .{
        .scalar = hex("7d7dc5f71eb29ddaf80d6214632eeae03d9058af1fb6d22ed80badb62bc1a534"),
        .public = .{
            .x = hex("ead218590119e8876b29146ff89ca61770c4edbbf97d38ce385ed281d8a6b230"),
            .y = hex("28af61281fd35e2fa7002523acc85a429cb06ee6648325389f59edfce1405141"),
        },
        .peer = .{
            .x = hex("700c48f77f56584c5cc632ca65640db91b6bacce3a4df6b42ce7cc838833d287"),
            .y = hex("db71e509e3fd9b060ddb20ba5c51dcc5948d46fbf640dfe0441782cab85fa4ac"),
        },
        .shared_x = hex("46fc62106420ff012e54a434fbdd2d25ccc5852060561e68040dd7778997bd7b"),
    },
    .{
        .scalar = hex("38f65d6dce47676044d58ce5139582d568f64bb16098d179dbab07741dd5caf5"),
        .public = .{
            .x = hex("119f2f047902782ab0c9e27a54aff5eb9b964829ca99c06b02ddba95b0a3f6d0"),
            .y = hex("8f52b726664cac366fc98ac7a012b2682cbd962e5acb544671d41b9445704d1d"),
        },
        .peer = .{
            .x = hex("809f04289c64348c01515eb03d5ce7ac1a8cb9498f5caa50197e58d43a86a7ae"),
            .y = hex("b29d84e811197f25eba8f5194092cb6ff440e26d4421011372461f579271cda3"),
        },
        .shared_x = hex("057d636096cb80b67a8c038c890e887d1adfa4195e9b3ce241c8a778c59cda67"),
    },
    .{
        .scalar = hex("1accfaf1b97712b85a6f54b148985a1bdc4c9bec0bd258cad4b3d603f49f32c8"),
        .public = .{
            .x = hex("d9f2b79c172845bfdb560bbb01447ca5ecc0470a09513b6126902c6b4f8d1051"),
            .y = hex("f815ef5ec32128d3487834764678702e64e164ff7315185e23aff5facd96d7bc"),
        },
        .peer = .{
            .x = hex("a2339c12d4a03c33546de533268b4ad667debf458b464d77443636440ee7fec3"),
            .y = hex("ef48a3ab26e20220bcda2c1851076839dae88eae962869a497bf73cb66faf536"),
        },
        .shared_x = hex("2d457b78b4614132477618a5b077965ec90730a8c81a1c75d6d4ec68005d67ec"),
    },
    .{
        .scalar = hex("3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd"),
        .public = .{
            .x = hex("20b003d2f297be2c5e2c83a7e9f9a5b9eff49111acf4fddbcc0301480e359de6"),
            .y = hex("dc809c49652aeb6d63329abf5a52155c766345c28fed3024741c8ed01589d28b"),
        },
        .peer = .{
            .x = hex("1ea1f0f01faf1d9609592284f19e4c0047b58afd8615a69f559077b22faaa190"),
            .y = hex("4c55f33e429dad377356703a9ab85160472d1130e28e36765f89aff915b1214a"),
        },
        .shared_x = hex("ec0234a357c8ad05341010a60a397d9b99796b13b4f866f1868d34f373bfa698"),
    },
};

pub const base: Point = .{
    .x = hex("6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296"),
    .y = hex("4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"),
};
pub const group_order = hex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551");

/// Off the curve, the encoding of infinity, and a coordinate that is not
/// reduced: x = p stands for the point with x = 0.
pub const bad_points = [_]Point{
    .{ .x = base.x, .y = base.x },
    .{ .x = @splat(0), .y = @splat(0) },
    .{
        .x = hex("ffffffff00000001000000000000000000000000ffffffffffffffffffffffff"),
        .y = hex("66485c780e2f83d72433bd5d84a06bb6541c2af31dae871728bf856a174f93f4"),
    },
};
pub const bad_scalars = [_][32]u8{ @splat(0), group_order };

pub fn small_scalar(value: u8) [32]u8 {
    var bytes: [32]u8 = @splat(0);
    bytes[31] = value;
    return bytes;
}

/// n - distance. The low byte of n is 0x51.
pub fn near_order(distance: u8) [32]u8 {
    var bytes = group_order;
    bytes[31] -= distance;
    return bytes;
}

pub fn software_point(point: P256) Point {
    const bytes = point.toUncompressedSec1();
    return .{ .x = bytes[1..33].*, .y = bytes[33..65].* };
}

pub const ResetKind = enum { software, lockup, watchdog };

/// The delay runs from the last word of the command to the reset, and stays
/// below the time of the command. The watchdog fires at any point of a series
/// of commands.
pub const ResetStep = struct { kind: ResetKind, delay_us: u32 = 0 };

pub const reset_steps = [_]ResetStep{
    .{ .kind = .software, .delay_us = 0 },
    .{ .kind = .software, .delay_us = 200 },
    .{ .kind = .software, .delay_us = 1000 },
    .{ .kind = .software, .delay_us = 3000 },
    .{ .kind = .software, .delay_us = 5000 },
    .{ .kind = .lockup, .delay_us = 0 },
    .{ .kind = .lockup, .delay_us = 1000 },
    .{ .kind = .lockup, .delay_us = 3000 },
    .{ .kind = .lockup, .delay_us = 5000 },
    .{ .kind = .watchdog },
    .{ .kind = .watchdog },
    .{ .kind = .watchdog },
    .{ .kind = .watchdog },
    .{ .kind = .watchdog },
};

pub const Cause = struct { power_or_pin: bool, software: bool, lockup: bool, watchdog: bool };

/// Fills the output of the running command until the Secure Engine writes it.
pub const output_mark = 0x5a3c_c3a5;

/// The last look before a reset, in RAM that startup does not clear.
pub const Look = extern struct {
    /// `RX_STATUS`, or all ones while no command is outstanding.
    status: u32,
    /// The first word of the output.
    output: u32,

    pub const none: Look = .{ .status = 0xffff_ffff, .output = 0 };

    /// The command was outstanding and its output not yet written.
    pub fn during_command(self: Look, response_bit: u32) bool {
        return self.status & response_bit == 0 and self.output == output_mark;
    }
};

/// What the next image finds out about one reset. It is kept in one word of
/// backup RAM.
pub const Record = packed struct(u32) {
    /// Low half of the reset cause register.
    cause: u16 = 0,
    expected_cause: bool = false,
    /// The reset came during the command, so the step shows something.
    counted: bool = false,
    /// The output of the command still holds its mark.
    output_unchanged: bool = false,
    no_response: bool = false,
    right_answers: bool = false,
    _: u3 = 0,
    written: u8 = 0xa5,

    /// A reset outside a command may leave an output or a response.
    pub fn passed(self: Record) bool {
        return self.written == 0xa5 and self.expected_cause and self.right_answers and
            (!self.counted or (self.output_unchanged and self.no_response));
    }
};

pub const Tally = struct {
    steps: u32 = 0,
    counted: u32 = 0,
    failed: u32 = 0,

    pub fn passed(self: Tally) bool {
        return self.failed == 0 and self.counted != 0;
    }
};

/// `records` belong to `reset_steps`.
pub fn tally(kind: ResetKind, records: *const [reset_steps.len]Record) Tally {
    var sum: Tally = .{};
    for (reset_steps, records) |step, record| {
        if (step.kind != kind) continue;
        sum.steps += 1;
        if (!record.passed()) sum.failed += 1 else if (record.counted) sum.counted += 1;
    }
    return sum;
}

pub const Boot = union(enum) { start_over, judge: struct { step: usize, expected_cause: bool } };

/// The image arms a marker with the number of a step just before its reset. A
/// debug probe also resets by software, so such a reset counts only in a step
/// that asks for it.
pub fn decide(cause: Cause, armed: ?u32) Boot {
    const step = armed orelse return .start_over;
    if (cause.power_or_pin or step >= reset_steps.len) return .start_over;
    const kind = reset_steps[step].kind;
    if (cause.software and kind != .software) return .start_over;
    return .{ .judge = .{ .step = step, .expected_cause = switch (kind) {
        .software => cause.software,
        .lockup => cause.lockup,
        .watchdog => cause.watchdog,
    } } };
}

/// The cipher of `ccm` on the standard library's AES.
pub const SoftwareCipher = struct {
    key: [16]u8,

    pub fn encrypt(self: SoftwareCipher, output: *[16]u8, input: *const [16]u8) !void {
        Aes.initEnc(self.key).encrypt(output, input);
    }
};

const testing = std.testing;

test "AES vectors" {
    for (aes_vectors) |vector| {
        try testing.expectEqual(vector.plain.len, vector.cipher.len);
        for (0..vector.plain.len / 16) |i| {
            var block: [16]u8 = undefined;
            Aes.initEnc(vector.key).encrypt(&block, vector.plain[16 * i ..][0..16]);
            try testing.expectEqualSlices(u8, vector.cipher[16 * i ..][0..16], &block);
        }
    }
}

test "CMAC vectors" {
    for (cmac_vectors) |vector| {
        var mac: [16]u8 = undefined;
        std.crypto.auth.cmac.CmacAes128.create(&mac, aes_vectors[1].plain[0..vector.len], &aes_vectors[1].key);
        try testing.expectEqual(vector.mac, mac);
    }
}

test "the small CCM gives the RFC's packets" {
    for (ccm_vectors) |vector| {
        var output: [40]u8 = undefined;
        const len = vector.sealed.len;
        try ccm(SoftwareCipher{ .key = ccm_key }, vector.nonce, ccm_packet[0..ccm_header_len], ccm_packet[ccm_header_len..][0 .. len - vector.tag_len], output[0..len], vector.tag_len);
        try testing.expectEqualSlices(u8, vector.sealed, output[0..len]);
    }
}

test "the small CCM gives the Core's packets" {
    for (ble_vectors) |entry| {
        var output: [31]u8 = undefined;
        const sealed = output[0 .. entry.plain.len + 4];
        try ccm(SoftwareCipher{ .key = ble_key }, entry.nonce, &.{entry.header}, entry.plain, sealed, 4);
        try testing.expectEqualSlices(u8, entry.cipher, sealed[0..entry.plain.len]);
        try testing.expectEqualSlices(u8, &entry.mic, sealed[entry.plain.len..]);
    }
}

test "the small CCM agrees with the standard library for every packet length" {
    const Ccm = std.crypto.aead.aes_ccm.Aes128Ccm8;
    for (0..ble_max_len + 1) |len| {
        const plain = hash_input[len..][0..len];
        const header: u8 = @truncate(len);
        var cipher: [ble_max_len]u8 = undefined;
        var tag: [8]u8 = undefined;
        Ccm.encrypt(cipher[0..len], &tag, plain, &.{header}, ble_vectors[0].nonce, ble_key);
        var output: [ble_max_len + 8]u8 = undefined;
        try ccm(SoftwareCipher{ .key = ble_key }, ble_vectors[0].nonce, &.{header}, plain, output[0 .. len + 8], 8);
        try testing.expectEqualSlices(u8, cipher[0..len], output[0..len]);
        try testing.expectEqualSlices(u8, &tag, output[len..][0..8]);
    }
}

test "hash vectors" {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    for (hash_vectors) |vector| {
        var digest: [32]u8 = undefined;
        Sha256.hash(vector.message, &digest, .{});
        try testing.expectEqual(vector.digest, digest);
    }
    var hash: Sha256 = .init(.{});
    for (0..1000) |_| hash.update(&@as([1000]u8, @splat('a')));
    try testing.expectEqual(million_a, hash.finalResult());
}

test "every multiplication vector agrees with software" {
    for (multiplications) |vector| {
        try testing.expectEqual(vector.public, software_point(try P256.basePoint.mul(vector.scalar, .big)));
        const peer = try P256.fromSerializedAffineCoordinates(vector.peer.x, vector.peer.y, .big);
        try testing.expectEqual(vector.shared_x, software_point(try peer.mul(vector.scalar, .big)).x);
    }
}

test "curve constants and refused points" {
    try testing.expectEqual(base, software_point(P256.basePoint));
    try testing.expectEqual(@as(u256, P256.scalar.field_order), std.mem.readInt(u256, &group_order, .big));
    try testing.expectEqual(@as(u256, P256.scalar.field_order) - 16, std.mem.readInt(u256, &near_order(16), .big));
    for (bad_points) |point|
        try testing.expect(std.meta.isError(P256.fromSerializedAffineCoordinates(point.x, point.y, .big)));
    _ = try P256.fromSerializedAffineCoordinates(@splat(0), bad_points[2].y, .big);
}

test "only a reset that the step asked for is judged as expected" {
    const software: Cause = .{ .power_or_pin = false, .software = true, .lockup = false, .watchdog = false };
    const lockup: Cause = .{ .power_or_pin = false, .software = false, .lockup = true, .watchdog = false };
    const watchdog: Cause = .{ .power_or_pin = false, .software = false, .lockup = false, .watchdog = true };
    const pin: Cause = .{ .power_or_pin = true, .software = true, .lockup = true, .watchdog = true };
    for (reset_steps, 0..) |step, i| {
        const armed: u32 = @intCast(i);
        for ([_]Cause{ software, lockup, watchdog }) |cause| {
            const expected = switch (step.kind) {
                .software => cause.software,
                .lockup => cause.lockup,
                .watchdog => cause.watchdog,
            };
            const wanted: Boot = if (cause.software and !expected) .start_over else .{ .judge = .{ .step = i, .expected_cause = expected } };
            try testing.expectEqual(wanted, decide(cause, armed));
        }
        try testing.expectEqual(Boot.start_over, decide(pin, armed));
    }
    try testing.expectEqual(Boot.start_over, decide(software, null));
    try testing.expectEqual(Boot.start_over, decide(software, reset_steps.len));
}

const good_record: Record = .{ .expected_cause = true, .counted = true, .output_unchanged = true, .no_response = true, .right_answers = true };

test "a look counts only during a command whose output is unwritten" {
    const response = 1 << 9;
    try testing.expect((Look{ .status = 0xffff_fdff, .output = output_mark }).during_command(response));
    try testing.expect(!(Look{ .status = response, .output = output_mark }).during_command(response));
    try testing.expect(!(Look{ .status = 0, .output = 0 }).during_command(response));
    var none: Look = .none;
    none.output = output_mark;
    try testing.expect(!none.during_command(response));
}

test "a reset source needs a counted step and no failed one" {
    const uncounted: Record = .{ .expected_cause = true, .right_answers = true };
    for (std.enums.values(ResetKind)) |kind| {
        var records: [reset_steps.len]Record = @splat(good_record);
        try testing.expect(tally(kind, &records).passed());
        try testing.expectEqual(tally(kind, &records).steps, tally(kind, &records).counted);
        var last: usize = 0;
        for (reset_steps, &records, 0..) |step, *record, i| {
            if (step.kind != kind) continue;
            record.* = uncounted;
            last = i;
        }
        try testing.expect(!tally(kind, &records).passed());
        records[last] = good_record;
        try testing.expect(tally(kind, &records).passed());
        try testing.expectEqual(1, tally(kind, &records).counted);
        records[last].no_response = false;
        try testing.expect(!tally(kind, &records).passed());
        records = @splat(good_record);
        records[last] = @bitCast(@as(u32, 0));
        try testing.expect(!tally(kind, &records).passed());
    }
}

test "a record passes only with every observation" {
    try testing.expect(good_record.passed());
    inline for (.{ "expected_cause", "output_unchanged", "no_response", "right_answers" }) |name| {
        var record = good_record;
        @field(record, name) = false;
        try testing.expect(!record.passed());
    }
    try testing.expect((Record{ .expected_cause = true, .right_answers = true }).passed());
    try testing.expect(!(Record{ .expected_cause = false, .right_answers = true }).passed());
    try testing.expect(!(Record{ .expected_cause = true, .right_answers = false }).passed());
    try testing.expect(!@as(Record, @bitCast(@as(u32, 0))).passed());
    try testing.expect(!@as(Record, @bitCast(@as(u32, 0xffff_ffff))).passed());
}
