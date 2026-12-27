//! Known answers, refusals, late commands, resets and times of the Secure
//! Engine and RADIOAES drivers on a bare XIAO MG24. See
//! docs/design/efr32mg24-crypto.md.
//!
//! The image first resets the chip several times in the middle of a P-256
//! command. The command writes to RAM that startup does not clear, and backup
//! RAM keeps what the next boot finds there. The boot after the last reset
//! runs everything else and repeats the verdict.
const std = @import("std");
const mz = @import("microzig");
const plan = @import("crypto_selftest_plan.zig");
const frame = @import("selftest.zig");
const storage = @import("storage_selftest.zig");
const hal = mz.hal;
const clocks = hal.clocks;
const flash = hal.flash;
const radioaes = hal.radioaes;
const se = hal.se;
const sha256 = hal.sha256;
const time = hal.time;
const watchdog = hal.watchdog;
const irq = mz.cpu.interrupt;
const p = mz.chip.peripherals;
const ccm = mz.drivers.ieee802154.ccm;
const smp = mz.drivers.ble.smp.crypto;
const SMP_Crypto = mz.drivers.base.SMP_Crypto;
const P256 = std.crypto.ecc.P256;
const SoftwareSha256 = std.crypto.hash.sha2.Sha256;

pub const panic = mz.panic;
pub const microzig_options: mz.Options = .{
    .interrupts = .{ .SW0 = .{ .c = call_from_handler } },
    .hal = .{ .claims = &.{ se.resources(), radioaes.resources(), flash.resources(), watchdog.resources() } },
};

comptime {
    mz.export_startup();
}

const Results = frame.Results;

/// Time for a debug probe to halt the chip before the first reset.
const attach_ms = 2_000;
/// Longer than any command, so an answer or a write of the image before the
/// reset has come by then.
const settle_ms = 30;
const command_us = 5_400;

fn fails(result: anytype, err: anyerror) bool {
    return if (result) |_| false else |actual| actual == err;
}

fn elapsed(since: u64) u32 {
    return @intCast(time.get_time_since_boot() - since);
}

fn se_point(point: plan.Point) se.Point {
    return .{ .x = point.x, .y = point.y };
}

fn same_point(point: se.Point, wanted: plan.Point) bool {
    return std.mem.eql(u8, &point.x, &wanted.x) and std.mem.eql(u8, &point.y, &wanted.y);
}

const vector = plan.multiplications[0];

fn start_vector() se.StartMultiplyError!void {
    return se.start_multiply(&vector.scalar, &se_point(vector.peer));
}

/// Poll the job to its end. The count bounds a driver that never ends it.
fn finish() (se.PollError || error{NoResult})!se.Result {
    const started = time.get_time_since_boot();
    for (0..10_000_000) |_| {
        if (try se.poll()) |result| return result;
        if (elapsed(started) > 200_000) break;
    }
    return error.NoResult;
}

fn right_job_result() bool {
    const result = finish() catch return false;
    return result == .point and std.mem.eql(u8, &result.point.x, &vector.shared_x);
}

fn right_multiplication() bool {
    const point = se.p256_multiply(&vector.scalar, &se_point(vector.peer)) catch return false;
    return std.mem.eql(u8, &point.x, &vector.shared_x);
}

fn right_hash() bool {
    var ours = SoftwareSha256.init(.{}).s;
    var theirs = SoftwareSha256.init(.{});
    theirs.update(plan.hash_input[0..1024]);
    se.sha256_blocks(&ours, plan.hash_input[0..1024]) catch return false;
    return std.mem.eql(u32, &ours, &theirs.s);
}

fn right_block() bool {
    const answer = &plan.aes_vectors[0];
    var block: [16]u8 = undefined;
    radioaes.encrypt_block(&answer.key, answer.plain[0..16], &block) catch return false;
    return std.mem.eql(u8, &block, answer.cipher);
}

/// The Core's sample packets in both directions.
fn right_packets() bool {
    var ok = true;
    for (&plan.ble_vectors) |*entry| {
        var buffer: [27]u8 = undefined;
        const payload = buffer[0..entry.plain.len];
        @memcpy(payload, entry.plain);
        var mic: [4]u8 = undefined;
        radioaes.ccm_ble(&plan.ble_key, &entry.nonce, entry.header, payload, .{ .write = &mic }) catch return false;
        ok = ok and std.mem.eql(u8, payload, entry.cipher) and std.mem.eql(u8, &mic, &entry.mic);
        // From the vector, so that a wrong encryption does not spoil it.
        @memcpy(payload, entry.cipher);
        radioaes.ccm_ble(&plan.ble_key, &entry.nonce, entry.header, payload, .{ .check = &entry.mic }) catch return false;
        ok = ok and std.mem.eql(u8, payload, entry.plain);
    }
    return ok;
}

/// Wait until an operation of RADIOAES that missed its limit has finished.
fn wait_quiet() bool {
    for (0..10_000) |_| if (radioaes.quiet()) return true;
    return false;
}

// Resets during a command.

const run_marker = 0x4352_5953;
const Slot = enum(u8) { marker, marker_check, step, secure_dma, records };

fn slot(index: Slot) u8 {
    return @backingInt(index);
}

fn read(index: usize) u32 {
    return p.BURAM.RET[index].REG.raw;
}

fn put(index: usize, word: u32) void {
    p.BURAM.RET[index].REG.write_raw(word);
    asm volatile ("dsb" ::: .{ .memory = true });
}

const response_bit = hal.field_mask(&p.SEMAILBOX_HOST.RX_STATUS, &.{"RXINT"});

/// `RXINT` without taking the response from the driver.
fn response_waiting() bool {
    return p.SEMAILBOX_HOST.RX_STATUS.raw & response_bit != 0;
}

fn wait_until(since: u64, us: u32) void {
    for (0..@as(usize, us) * 78) |_| {
        if (elapsed(since) >= us) return;
    }
}

/// The driver that sends the interrupted commands, in memory that startup
/// does not clear. The next image sees every write of the Secure Engine to
/// it, also one before `main`.
const Retained = extern struct {
    const guard: [4]u32 = @splat(0x9d1e_62f7);

    before: [4]u32,
    look: plan.Look,
    driver: se.selftest.Retained align(8),
    after: [4]u32,

    fn output(self: *Retained) *volatile [16]u32 {
        return self.driver.output();
    }

    fn write_look(self: *Retained, look: plan.Look) void {
        @as(*volatile plan.Look, &self.look).* = look;
        asm volatile ("dsb" ::: .{ .memory = true });
    }

    /// The guards show that the memory kept its content over the reset.
    fn kept(self: *Retained) bool {
        for ([_]*const volatile [4]u32{ &self.before, &self.after }) |words| {
            for (words, guard) |*word, wanted| if (word.* != wanted) return false;
        }
        return true;
    }
};

extern var crypto_retained: Retained;
const retained = &crypto_retained;

comptime {
    // The size of its region in build.zig.
    std.debug.assert(@sizeOf(Retained) <= 1024);
}

fn arm(step: usize) void {
    put(slot(.step), @intCast(step));
    put(slot(.marker_check), ~@as(u32, run_marker));
    put(slot(.marker), run_marker);
}

/// Send commands and reset the chip during one. Returns only if the reset did
/// not come.
fn reset_during_command(step: usize) !void {
    const entry = plan.reset_steps[step];
    retained.before = Retained.guard;
    retained.after = Retained.guard;
    retained.write_look(.none);
    const driver = &retained.driver;
    try driver.init();
    arm(step);
    if (entry.kind == .lockup) hal.write_alias_bits(&p.EMU.RSTCTRL, .set, &.{"LOCKUPRMODE"});
    // For the other sources it ends a reset that does not come.
    _ = try watchdog.start(if (entry.kind == .watchdog) 100_000 else 500_000, clocks.cpu_deadline(10_000));
    const started = time.get_time_since_boot();
    while (elapsed(started) < 1_000_000) {
        try driver.start_multiply(&vector.scalar, &se_point(vector.peer));
        // The result comes milliseconds later, so this cannot hide it.
        for (retained.output()) |*word| word.* = plan.output_mark;
        irq.disable_interrupts();
        switch (entry.kind) {
            // The reset takes effect some time after the write.
            .software => look_until(entry.delay_us,
                \\ str %[key], [%[aircr]]
                \\ dsb
                \\3:
                \\ b 3b
            ),
            // A fault at the priority of FAULTMASK locks the core up
            // (Armv8-M Architecture Reference Manual, Lockup).
            .lockup => {
                asm volatile ("cpsid f\nisb" ::: .{ .memory = true });
                look_until(entry.delay_us, "udf #0");
            },
            .watchdog => look_until(std.math.maxInt(u32) / 78, ""),
        }
        irq.enable_interrupts();
        retained.write_look(.none);
        driver.cancel();
    }
}

/// Record looks at the response and at the output until the time or the
/// response comes, and go on with `then`. From a look to the next one, or to
/// the first instruction of `then`, it takes a few cycles.
inline fn look_until(us: u32, comptime then: []const u8) void {
    const aircr = &mz.cpu.peripherals.scb.AIRCR;
    var status: u32 = undefined;
    var other: u32 = undefined;
    asm volatile (
        \\1:
        \\ ldr %[status], [%[rx_status]]
        \\ ldr %[other], [%[output]]
        \\ strd %[status], %[other], [%[look]]
        \\ tst %[status], %[response]
        \\ bne 2f
        \\ ldr %[other], [%[counter]]
        \\ subs %[other], %[other], %[start]
        \\ cmp %[other], %[limit]
        \\ blo 1b
        \\2:
        \\
    ++ then
        : [status] "=&r" (status),
          [other] "=&r" (other),
        : [rx_status] "r" (&p.SEMAILBOX_HOST.RX_STATUS),
          [output] "r" (retained.output()),
          [look] "r" (&retained.look),
          [response] "r" (@as(u32, response_bit)),
          [counter] "r" (&mz.cpu.peripherals.dwt.CYCCNT),
          [start] "r" (clocks.cycles()),
          [limit] "r" (us * 78),
          [aircr] "r" (aircr),
          [key] "r" (@as(u32, @bitCast(hal.register_value(aircr, .{ .VECTKEY = 0x05fa, .SYSRESETREQ = 1 })))),
        : .{ .memory = true, .apsr = true });
}

/// Runs before `se.init`, so nothing of this image has used the mailbox.
fn judge(expected_cause: bool) plan.Record {
    const counted = retained.kept() and retained.look.during_command(response_bit);
    time.sleep_ms(settle_ms);
    var unchanged = retained.kept();
    for (retained.output()) |*word| unchanged = unchanged and word.* == plan.output_mark;
    const ready = if (se.init()) |_| true else |_| false;
    return .{
        .cause = @truncate(hal.power.reset_cause),
        .expected_cause = expected_cause,
        .counted = counted,
        .output_unchanged = unchanged,
        .no_response = se.selftest.unexpected() == 0,
        .right_answers = ready and right_multiplication() and right_hash(),
    };
}

/// Run the reset steps. Returns in the boot after the last one.
fn run_resets() void {
    clocks.enable(.buram);
    const armed = if (read(slot(.marker)) == run_marker and read(slot(.marker_check)) == ~@as(u32, run_marker)) read(slot(.step)) else null;
    // A reset that nobody asked for now starts over.
    put(slot(.marker), 0);
    const cause = hal.power.reset_cause;
    const causes = &p.EMU.RSTCAUSE;
    var next: usize = 0;
    switch (plan.decide(.{
        .power_or_pin = cause & hal.field_mask(causes, &.{ "POR", "PIN" }) != 0,
        .software = cause & hal.field_mask(causes, &.{"SYSREQ"}) != 0,
        .lockup = cause & hal.field_mask(causes, &.{"LOCKUP"}) != 0,
        .watchdog = cause & hal.field_mask(causes, &.{"WDOG0"}) != 0,
    }, armed)) {
        .start_over => {
            for (0..slot(.records) + plan.reset_steps.len) |index| put(index, 0);
            put(slot(.secure_dma), 1);
            time.sleep_ms(attach_ms);
        },
        .judge => |boot| {
            const record = judge(boot.expected_cause);
            put(slot(.records) + boot.step, @bitCast(record));
            // A command that may still run belongs to a driver of its own, and
            // the next step would start another one.
            // A reset between two commands finds the output of the last one.
            const quiet = (record.output_unchanged or !record.counted) and record.no_response and record.right_answers;
            next = if (quiet) boot.step + 1 else plan.reset_steps.len;
        },
    }
    if (!secure_dma()) put(slot(.secure_dma), 0);
    frame.reopen_console();
    while (next < plan.reset_steps.len) : (next += 1) {
        frame.print("reset {d} of {d}: {s}\r\n", .{ next + 1, plan.reset_steps.len, @tagName(plan.reset_steps[next].kind) });
        frame.flush();
        // Still here afterwards: the record of the step stays empty.
        reset_during_command(next) catch |err| frame.print("reset not made: {s}\r\n", .{@errorName(err)});
        put(slot(.marker), 0);
        watchdog.stop(clocks.cpu_deadline(10_000)) catch {};
        retained.driver.cancel();
    }
    if (se.init()) |_| {} else |_| {}
}

fn secure_dma() bool {
    return p.SMU.BMPUSATD0.raw & hal.field_mask(&p.SMU.BMPUSATD0, &.{"SEEXTDMA"}) != 0;
}

fn report_resets(results: *Results) void {
    results.check("bus", read(slot(.secure_dma)) == 1 and secure_dma(), "SEEXTDMA set after each reset", .{});
    var records: [plan.reset_steps.len]plan.Record = undefined;
    for (plan.reset_steps, &records, 0..) |step, *record, i| {
        record.* = @bitCast(read(slot(.records) + i));
        frame.print("reset {s} +{d} us: cause 0x{x} expected {} counted {} output unchanged {} no response {} answers {}\r\n", .{
            @tagName(step.kind),     step.delay_us,      record.cause,         record.expected_cause, record.counted,
            record.output_unchanged, record.no_response, record.right_answers,
        });
    }
    inline for (comptime std.enums.values(plan.ResetKind)) |kind| {
        const sum = plan.tally(kind, &records);
        results.check("reset " ++ @tagName(kind), sum.passed(), "stops the command: {d} of {d} during one, {d} failed", .{ sum.counted, sum.steps, sum.failed });
    }
}

// AES

const HardwareAes = struct {
    var failed = false;

    pub const key_bits = 128;
    pub const block = struct {
        pub const block_length = 16;
    };
    key: [16]u8,

    /// The name that std asks for.
    pub const initEnc = init;

    fn init(key: [16]u8) HardwareAes {
        return .{ .key = key };
    }

    pub fn encrypt(self: HardwareAes, output: *[16]u8, input: *const [16]u8) void {
        radioaes.encrypt_block(&self.key, input, output) catch {
            failed = true;
            @memset(output, 0);
        };
    }
};

fn check_aes(results: *Results) !void {
    var ok = true;
    for (plan.aes_vectors) |entry| {
        for (0..entry.plain.len / 16) |i| {
            var block: [16]u8 = undefined;
            try radioaes.encrypt_block(&entry.key, entry.plain[16 * i ..][0..16], &block);
            ok = ok and std.mem.eql(u8, &block, entry.cipher[16 * i ..][0..16]);
        }
    }
    results.check("aes", ok and radioaes.selftest.wiped(), "FIPS 197 C.1, SP 800-38A F.1.1", .{});

    const Cmac = std.crypto.auth.cmac.Cmac(HardwareAes);
    ok = true;
    for (plan.cmac_vectors) |entry| {
        var mac: [16]u8 = undefined;
        Cmac.create(&mac, plan.aes_vectors[1].plain[0..entry.len], &plan.aes_vectors[1].key);
        ok = ok and std.mem.eql(u8, &mac, &entry.mac);
    }
    results.check("cmac", ok and !HardwareAes.failed, "RFC 4493", .{});
}

fn check_pairing(results: *Results) !void {
    const hex = plan.hex;
    const provider = hal.smp_crypto.interface();
    const u = hex("20b003d2f297be2c5e2c83a7e9f9a5b9eff49111acf4fddbcc0301480e359de6");
    const v = hex("55188b3d32f6bb9a900afcfbeed4e72a59cb9ac2f19d7cfb6b4fdd49f47fc5fd");
    const n1 = hex("d5cb8454d177733effffb2ec712baeab");
    const n2 = hex("a6e8e7cc25a75f6e216583f7ff3dc4cf");
    const a1 = hex("0056123737bfce");
    const a2 = hex("00a713702dcfc1");
    const debug = plan.multiplications[3];
    var ok = smp.equal(try smp.f4(provider, u, v, n1, 0), hex("f2c916f107a9bd1cf1eda1bea974872d"));
    const keys = try smp.f5(provider, debug.shared_x, n1, n2, a1, a2);
    ok = ok and smp.equal(keys.mac, hex("2965f176a1084a02fd3f6a20ce636e20")) and
        smp.equal(keys.ltk, hex("6986791169d7cd23980522b594750a38"));
    ok = ok and smp.equal(
        try smp.f6(provider, keys.mac, n1, n2, hex("12a3343bb453bb5408da42d20c2d0fc8"), hex("010102"), a1, a2),
        hex("e3c473989cd0e8c5d26c0b09da958f61"),
    );
    ok = ok and try smp.g2(provider, u, v, n1, n2) == 0x2f9ed5ba;
    ok = ok and std.mem.eql(u8, &try smp.ah(provider, hex("ec0234a357c8ad05341010a60a397d9b"), hex("708194")), &hex("0dfbaa"));
    results.check("smp keys", ok, "Core Vol 3 Part H Appendix D", .{});

    try provider.start(.{ .dh = .{ .private = debug.scalar, .peer = .{ .x = debug.peer.x, .y = debug.peer.y } } });
    const shared = try finish_smp(provider);
    try provider.start(.key_pair);
    const pair = (try finish_smp(provider)).key_pair;
    const public = plan.software_point(try P256.basePoint.mul(pair.private, .big));
    results.check("smp jobs", std.mem.eql(u8, &shared.dh, &debug.shared_x) and
        std.mem.eql(u8, &pair.public.x, &public.x) and std.mem.eql(u8, &pair.public.y, &public.y), "DHKey of the debug keys, a key pair", .{});
}

fn finish_smp(provider: SMP_Crypto) !SMP_Crypto.Result {
    const started = time.get_time_since_boot();
    for (0..10_000_000) |_| {
        if (try provider.step()) |result| return result;
        if (elapsed(started) > 200_000) break;
    }
    return error.NoResult;
}

fn check_ccm(results: *Results) !void {
    const cipher: radioaes.Cipher = .{ .key = plan.ccm_key };
    var ok = true;
    for (plan.mac_vectors) |entry| {
        var output: [4]u8 = @splat(0);
        var tag: [8]u8 = @splat(0);
        const body = output[0..entry.plain.len];
        const mic = tag[0..entry.tag.len];
        try ccm.seal(cipher, .{ .extended = plan.mac_address, .counter = 5, .level = entry.level }, entry.header, entry.plain, body, mic);
        ok = ok and std.mem.eql(u8, body, entry.cipher) and std.mem.eql(u8, mic, entry.tag);
    }
    results.check("ccm*", ok, "IEEE 802.15.4-2006 Annex C", .{});

    ok = true;
    for (plan.ccm_vectors) |entry| {
        var output: [40]u8 = undefined;
        const sealed = output[0..entry.sealed.len];
        const plain = plan.ccm_packet[plan.ccm_header_len..][0 .. sealed.len - entry.tag_len];
        try plan.ccm(cipher, entry.nonce, plan.ccm_packet[0..plan.ccm_header_len], plain, sealed, entry.tag_len);
        ok = ok and std.mem.eql(u8, sealed, entry.sealed);
    }
    results.check("ccm", ok, "RFC 3610", .{});
}

fn check_packets(results: *Results) !void {
    results.check("ccm ble", right_packets() and radioaes.selftest.packet_wiped(), "Core Vol 6 Part C 1", .{});

    var seed: u64 = undefined;
    try se.random(std.mem.asBytes(&seed));
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var wrong: u32 = 0;
    var wrong_len: usize = 0;
    for (0..plan.ble_max_len + 1) |len| {
        var key: [16]u8 = undefined;
        var nonce: [13]u8 = undefined;
        random.bytes(&key);
        random.bytes(&nonce);
        const header = random.int(u8);
        // The bytes around the payload have to stay, at each alignment.
        const offset = len / 16 % 4;
        var plain: [plan.ble_max_len + 9]u8 = undefined;
        random.bytes(&plain);
        var sealed: [plan.ble_max_len + 4]u8 = undefined;
        try plan.ccm(plan.SoftwareCipher{ .key = key }, nonce, &.{header}, plain[offset..][0..len], sealed[0 .. len + 4], 4);

        var buffer = plain;
        const payload = buffer[offset..][0..len];
        var mic: [4]u8 = undefined;
        try radioaes.ccm_ble(&key, &nonce, header, payload, .{ .write = &mic });
        var ok = std.mem.eql(u8, payload, sealed[0..len]) and std.mem.eql(u8, &mic, sealed[len..][0..4]) and
            radioaes.selftest.packet_wiped();
        @memcpy(payload, sealed[0..len]);
        try radioaes.ccm_ble(&key, &nonce, header, payload, .{ .check = sealed[len..][0..4] });
        ok = ok and std.mem.eql(u8, &buffer, &plain) and radioaes.selftest.packet_wiped();
        if (!ok) {
            wrong += 1;
            wrong_len = len;
        }
    }
    results.check("ccm all", wrong == 0, "every length against software, {d} wrong, last {d} bytes", .{ wrong, wrong_len });

    var ok = true;
    for (&plan.ble_vectors) |*entry| {
        for (0..4) |i| {
            var buffer: [27]u8 = undefined;
            const payload = buffer[0..entry.cipher.len];
            @memcpy(payload, entry.cipher);
            var mic = entry.mic;
            mic[i] ^= 0x10;
            ok = fails(radioaes.ccm_ble(&plan.ble_key, &entry.nonce, entry.header, payload, .{ .check = &mic }), error.AuthenticationFailed) and
                std.mem.allEqual(u8, payload, 0) and radioaes.selftest.packet_wiped() and ok;
        }
    }
    results.check("ccm mic", ok and right_packets(), "each byte wrong: refused and wiped", .{});
}

// SHA-256

var ram_input: [plan.hash_input.len + 4]u8 align(4) = undefined;

fn check_hash(results: *Results) !void {
    var ok = true;
    var digest: [32]u8 = undefined;
    for (plan.hash_vectors) |entry| {
        sha256.Sha256.hash(entry.message, &digest, .{});
        ok = ok and std.mem.eql(u8, &digest, &entry.digest);
    }
    var long: sha256.Sha256 = .init(.{});
    @memset(ram_input[0..1000], 'a');
    for (0..1000) |_| long.update(ram_input[0..1000]);
    long.final(&digest);
    results.check("sha256", ok and std.mem.eql(u8, &digest, &plan.million_a), "NIST examples", .{});

    ok = @intFromPtr(&plan.hash_input) >= flash.main_start and @intFromPtr(&plan.hash_input) < 0x2000_0000;
    var commands_right = true;
    for (0..4) |offset| {
        @memcpy(ram_input[offset..][0..plan.hash_input.len], &plan.hash_input);
        for (plan.hash_cases) |case| {
            const len = case.len;
            for ([_][]const u8{ plan.hash_input[offset..][0..len], ram_input[offset..][0..len] }) |input| {
                var wanted: [32]u8 = undefined;
                SoftwareSha256.hash(input, &wanted, .{});
                var sent = se.selftest.sent();
                sha256.Sha256.hash(input, &digest, .{});
                commands_right = commands_right and se.selftest.sent() -% sent == case.commands;
                ok = ok and std.mem.eql(u8, &digest, &wanted);
                // The type hides an error of the engine, this does not.
                var state = SoftwareSha256.init(.{}).s;
                var software: SoftwareSha256 = .init(.{});
                const whole = input[0 .. len - len % 64];
                sent = se.selftest.sent();
                try sha256.compress(&state, whole);
                commands_right = commands_right and se.selftest.sent() -% sent == case.commands;
                software.update(whole);
                ok = ok and std.mem.eql(u32, &state, &software.s);
            }
        }
    }
    results.check("sha input", ok and commands_right, "flash and RAM, unaligned; commands from {d} bytes up and only there {}", .{ sha256.min_run, commands_right });

    var one: sha256.Sha256 = .init(.{});
    one.update(plan.hash_input[0..700]);
    var two = one;
    one.update(plan.hash_input[700..1400]);
    two.update(plan.hash_input[1400..]);
    var digests: [2][32]u8 = undefined;
    one.final(&digests[0]);
    two.final(&digests[1]);
    var software: SoftwareSha256 = .init(.{});
    software.update(plan.hash_input[0..700]);
    var other = software;
    software.update(plan.hash_input[700..1400]);
    other.update(plan.hash_input[1400..]);
    results.check("sha copy", std.mem.eql(u8, &digests[0], &software.finalResult()) and
        std.mem.eql(u8, &digests[1], &other.finalResult()), "goes on apart from its source", .{});
}

// P-256 and random numbers

fn check_multiplications(results: *Results) !void {
    var ok = true;
    for (plan.multiplications) |entry| {
        const public = try se.p256_multiply(&entry.scalar, &se_point(plan.base));
        const shared = try se.p256_multiply(&entry.scalar, &se_point(entry.peer));
        ok = ok and same_point(public, entry.public) and std.mem.eql(u8, &shared.x, &entry.shared_x);
    }
    results.check("p256", ok and se.selftest.wiped().call, "NIST ECC CDH, Core debug keys", .{});

    const one = try se.p256_multiply(&plan.small_scalar(1), &se_point(plan.base));
    const last = try se.p256_multiply(&plan.near_order(1), &se_point(plan.base));
    results.check("p256 ends", same_point(one, plan.base) and
        same_point(last, plan.software_point(P256.basePoint.neg())), "k = 1 and n - 1", .{});

    try se.start_key_pair();
    const pair = (try finish()).key_pair;
    const public = try P256.basePoint.mul(pair.private, .big);
    results.check("key pair", same_point(pair.public, plan.software_point(public)) and se.selftest.wiped().job, "agrees with software", .{});
}

/// A scalar at the ends of the range can fail in the accelerator. The driver
/// repeats it, and this counts what still fails.
fn check_small_scalars(results: *Results) void {
    const rounds = 10;
    var wrong: u32 = 0;
    var rejected: u32 = 0;
    var point = P256.basePoint;
    for (1..17) |value| {
        const k: u8 = @intCast(value);
        for ([_][32]u8{ plan.small_scalar(k), plan.near_order(k) }, [_]P256{ point, point.neg() }, [_][]const u8{ "", "n - " }) |scalar, wanted, prefix| {
            var refused: u32 = 0;
            for (0..rounds) |_| {
                if (se.p256_multiply(&scalar, &se_point(plan.base))) |result| {
                    if (!same_point(result, plan.software_point(wanted))) wrong += 1;
                } else |err| {
                    if (err == error.CommandRejected) refused += 1 else wrong += 1;
                }
            }
            if (refused != 0) frame.print("  k = {s}{d}: {d} of {d} rejected after all attempts\r\n", .{ prefix, k, refused, rounds });
            rejected += refused;
        }
        point = point.add(P256.basePoint);
    }
    results.check("k small", wrong == 0, "{d} wrong, {d} of {d} rejected", .{ wrong, rejected, 32 * rounds });
}

fn check_random(results: *Results) !void {
    var one: [32]u8 = undefined;
    var two: [32]u8 = undefined;
    try se.random(&one);
    try se.random(&two);
    var ok = !std.mem.eql(u8, &one, &two);
    for (1..66) |len| {
        var buffer: [72]u8 = @splat(0xa5);
        var changed: [65]bool = @splat(false);
        // A byte keeps its value in all rounds once in 2^64 runs.
        for (0..8) |_| {
            try se.random(buffer[0..len]);
            for (buffer[0..len], changed[0..len]) |byte, *seen| seen.* = seen.* or byte != 0xa5;
        }
        ok = ok and std.mem.allEqual(u8, buffer[len..], 0xa5) and std.mem.allEqual(bool, changed[0..len], true);
    }
    results.check("random", ok, "lengths 1 to 65, nothing behind the slice", .{});
}

// Refusals

var from_handler: struct { called: bool = false, refused: bool = false, blocks: bool = false } = .{};

/// Every mailbox call refuses the context and changes nothing.
fn refuses_context() bool {
    var bytes: [8]u8 = @splat(0xa5);
    var state: [8]u32 = @splat(1);
    const refused = fails(se.init(), error.WrongContext) and
        fails(se.random(&bytes), error.WrongContext) and
        fails(se.sha256_blocks(&state, plan.hash_input[0..64]), error.WrongContext) and
        fails(se.p256_multiply(&vector.scalar, &se_point(vector.peer)), error.WrongContext) and
        fails(se.start_key_pair(), error.WrongContext) and
        fails(start_vector(), error.WrongContext) and
        fails(se.poll(), error.WrongContext) and !se.settle();
    se.cancel();
    return refused and std.mem.allEqual(u8, &bytes, 0) and std.mem.allEqual(u32, &state, 1);
}

/// AES blocks and the software path of the hash work in any context.
fn works_anywhere() bool {
    var ours = SoftwareSha256.init(.{}).s;
    var theirs: SoftwareSha256 = .init(.{});
    theirs.update(plan.hash_input[0..1024]);
    sha256.compress(&ours, plan.hash_input[0..1024]) catch return false;
    return std.mem.eql(u32, &ours, &theirs.s) and right_block();
}

fn call_from_handler() callconv(.c) void {
    from_handler = .{ .called = true, .refused = refuses_context(), .blocks = works_anywhere() };
}

fn check_refusals(results: *Results) !void {
    var ok = true;
    for (plan.bad_points) |point| {
        ok = ok and fails(se.p256_multiply(&vector.scalar, &se_point(point)), error.InvalidPoint) and
            fails(se.start_multiply(&vector.scalar, &se_point(point)), error.InvalidPoint);
    }
    for (plan.bad_scalars) |scalar| {
        ok = ok and fails(se.p256_multiply(&scalar, &se_point(plan.base)), error.InvalidScalar) and
            fails(se.start_multiply(&scalar, &se_point(plan.base)), error.InvalidScalar);
    }
    results.check("bad input", ok and fails(se.poll(), error.NoJob), "points and scalars", .{});

    // A job runs meanwhile and is not disturbed.
    try start_vector();
    irq.clear_pending(.SW0);
    irq.enable(.SW0);
    irq.set_pending(.SW0);
    mz.cpu.dsb();
    mz.cpu.isb();
    for (0..1_000_000) |_| if (@as(*volatile bool, &from_handler.called).*) break;
    irq.disable(.SW0);
    results.check("handler", from_handler.called and from_handler.refused and from_handler.blocks and right_job_result(), "mailbox refuses, AES works", .{});

    try start_vector();
    ok = true;
    {
        const section = mz.interrupt.enter_critical_section();
        defer section.leave();
        ok = ok and refuses_context() and works_anywhere();
    }
    {
        const section = hal.atomic.mask_interrupts();
        defer section.leave();
        ok = ok and refuses_context() and works_anywhere();
    }
    {
        mz.cpu.disable_fault_irq();
        defer mz.cpu.enable_fault_irq();
        ok = ok and refuses_context();
    }
    results.check("masked", ok and right_job_result(), "PRIMASK, BASEPRI and FAULTMASK", .{});
}

// Jobs

fn check_jobs(results: *Results) !void {
    var bytes: [32]u8 = @splat(0);
    try start_vector();
    const drawn = if (se.random(&bytes)) |_| !std.mem.allEqual(u8, &bytes, 0) else |_| false;
    results.check("job random", drawn and right_job_result(), "waits for the command, job goes on", .{});

    try start_vector();
    var state: [8]u32 = @splat(1);
    const started = time.get_time_since_boot();
    var ok = fails(se.sha256_blocks(&state, plan.hash_input[0..1024]), error.Unavailable) and
        fails(se.p256_multiply(&vector.scalar, &se_point(vector.peer)), error.Unavailable) and
        fails(start_vector(), error.Busy) and fails(se.start_key_pair(), error.Busy);
    const waited = elapsed(started);
    ok = ok and works_anywhere() and std.mem.allEqual(u32, &state, 1);
    results.check("job beside", ok and waited < 1000 and right_job_result(), "refused after {d} us, software hash and AES right", .{waited});

    // The response of the job is stored by the hash call.
    try start_vector();
    wait_until(time.get_time_since_boot(), 3 * command_us);
    ok = right_hash();
    results.check("job stored", ok and right_job_result(), "by a hash call", .{});

    ok = true;
    for (0..3) |step| {
        if (step == 0) try start_vector() else try se.start_key_pair();
        if (step == 2) ok = ok and se.settle() and try se.poll() == null;
        se.cancel();
        const wiped = se.selftest.wiped();
        ok = ok and wiped.job and wiped.job_descriptors and fails(se.poll(), error.NoJob) and right_hash();
    }
    results.check("job cancel", ok, "in each step", .{});
}

// Late commands

fn check_late(results: *Results) !void {
    const chosen = &se.selftest.limit_us;
    var bytes: [16]u8 = @splat(0xa5);

    chosen.* = 0;
    var ok = fails(se.p256_multiply(&vector.scalar, &se_point(vector.peer)), error.Timeout) and
        se.selftest.wiped().call and !se.selftest.wiped().call_descriptors;
    ok = ok and fails(se.random(&bytes), error.Unavailable) and std.mem.allEqual(u8, &bytes, 0) and
        fails(start_vector(), error.Unavailable) and !se.settle();
    chosen.* = null;
    time.sleep_ms(settle_ms);
    ok = ok and se.settle() and se.selftest.wiped().call_descriptors and right_hash() and right_multiplication();
    results.check("late call", ok, "Timeout, Unavailable, then right answers", .{});

    chosen.* = 0;
    try start_vector();
    ok = fails(se.poll(), error.Timeout) and fails(se.poll(), error.NoJob) and
        se.selftest.wiped().job and !se.selftest.wiped().job_descriptors and
        fails(se.random(&bytes), error.Unavailable);
    chosen.* = null;
    time.sleep_ms(settle_ms);
    ok = ok and right_hash() and se.selftest.wiped().job_descriptors;
    try start_vector();
    results.check("late job", ok and right_job_result(), "Timeout, Unavailable, then right answers", .{});

    chosen.* = 0;
    try start_vector();
    ok = !se.settle();
    se.cancel();
    ok = ok and se.selftest.wiped().job and !se.selftest.wiped().job_descriptors and
        fails(se.poll(), error.NoJob) and fails(se.random(&bytes), error.Unavailable);
    chosen.* = null;
    time.sleep_ms(settle_ms);
    ok = ok and right_hash() and se.selftest.wiped().job_descriptors;
    try start_vector();
    results.check("late cancel", ok and right_job_result(), "keeps the descriptors until the response", .{});
}

fn encrypt_fails(err: radioaes.Error) bool {
    const answer = &plan.aes_vectors[0];
    var block: [16]u8 = @splat(0xa5);
    return fails(radioaes.encrypt_block(&answer.key, answer.plain[0..16], &block), err) and
        std.mem.allEqual(u8, &block, 0xa5);
}

fn check_late_block(results: *Results) void {
    const faults = &radioaes.selftest;
    faults.expired = true;
    var ok = encrypt_fails(error.Timeout) and faults.wiped() and radioaes.quiet();
    faults.expired = false;
    results.check("late before", ok and right_block(), "Timeout without a block, then right answers", .{});

    faults.after_start = .expire;
    ok = encrypt_fails(error.Timeout);
    faults.after_start = .none;
    faults.expired = false;
    faults.hide_idle = true;
    ok = ok and encrypt_fails(error.Unavailable) and !radioaes.quiet();
    faults.hide_idle = false;
    ok = ok and right_block() and radioaes.quiet() and faults.wiped();
    results.check("late after", ok, "Timeout, Unavailable, then right answers", .{});
}

/// An encryption of `len` bytes that fails and leaves nothing behind.
fn packet_fails(len: usize, err: radioaes.PacketError) bool {
    return failed_packet_us(len, err) != null;
}

/// The time of the call alone, or null if it does not fail as it should.
fn failed_packet_us(len: usize, err: radioaes.PacketError) ?u32 {
    const entry = &plan.ble_vectors[0];
    var payload: [plan.ble_max_len]u8 = @splat(0xa5);
    var mic: [4]u8 = @splat(0xa5);
    const since = time.get_time_since_boot();
    const outcome = radioaes.ccm_ble(&plan.ble_key, &entry.nonce, entry.header, payload[0..len], .{ .write = &mic });
    const us = elapsed(since);
    const right = fails(outcome, err) and std.mem.allEqual(u8, payload[0..len], 0) and std.mem.allEqual(u8, &mic, 0);
    return if (right) us else null;
}

fn check_late_packet(results: *Results) void {
    const faults = &radioaes.selftest;
    faults.expired = true;
    var ok = packet_fails(plan.ble_max_len, error.Timeout) and faults.packet_wiped() and radioaes.quiet();
    faults.expired = false;
    ok = ok and right_packets();

    // A packet and a block find an operation of the other kind.
    for ([_]bool{ false, true }) |late_packet| {
        faults.after_start = .expire;
        ok = (if (late_packet) packet_fails(plan.ble_max_len, error.Timeout) else encrypt_fails(error.Timeout)) and ok;
        faults.after_start = .none;
        faults.expired = false;
        faults.hide_idle = true;
        ok = packet_fails(27, error.Unavailable) and encrypt_fails(error.Unavailable) and !radioaes.quiet() and ok;
        faults.hide_idle = false;
        ok = wait_quiet() and faults.packet_wiped() and faults.wiped() and ok;

        // The same without a wait: the engine is most likely still busy, and
        // the next call may be refused.
        faults.after_start = .expire;
        ok = (if (late_packet) packet_fails(plan.ble_max_len, error.Timeout) else encrypt_fails(error.Timeout)) and ok;
        faults.after_start = .none;
        faults.expired = false;
        var answered = false;
        for (0..10_000) |_| {
            answered = if (late_packet) right_block() else right_packets();
            if (answered) break;
        }
        ok = ok and answered and right_block() and right_packets() and faults.packet_wiped() and faults.wiped();
    }
    results.check("late packet", ok, "Timeout, Unavailable, then right answers", .{});
}

// Flash

/// What the first flash command of a call finds.
const FlashCommands = struct {
    var count: u32 = 0;
    var answered = false;
    var waiting = false;

    fn reset() void {
        count = 0;
        answered = false;
        waiting = false;
    }

    fn observe() void {
        if (count == 0) {
            answered = se.selftest.job_answered();
            waiting = response_waiting();
        }
        count += 1;
    }

    /// The driver had taken the response before the first command.
    fn after_response() bool {
        return count != 0 and answered and !waiting;
    }
};

const FlashCall = enum { erase, write };
/// Well below and well above the time of the job's command and of the call.
const flash_limits = .{ .missed = 1_000, .met = 200_000 };

/// One call beside a fresh job. True if the call returned what was expected,
/// after the response or without any flash command, and the job is right.
fn flash_beside_job(page: *const flash.KvFlash, call: FlashCall, limit_us: ?u32) !bool {
    FlashCommands.reset();
    try start_vector();
    const running = !se.selftest.job_answered() and !response_waiting();
    const word = plan.hash_input[0..4];
    const outcome = if (limit_us) |us| blk: {
        const deadline = clocks.cpu_deadline(us);
        break :blk switch (call) {
            .erase => page.erase_until(0, deadline),
            .write => page.write_until(0, word, deadline),
        };
    } else switch (call) {
        .erase => page.erase(0),
        .write => page.write(0, word),
    };
    const expected = if (limit_us == flash_limits.missed)
        fails(outcome, error.Timeout) and FlashCommands.count == 0 and !se.selftest.job_answered()
    else
        !std.meta.isError(outcome) and FlashCommands.after_response();
    return right_job_result() and running and expected;
}

/// With interrupts masked the job cannot be waited for. The second word of the
/// page is erased by now.
fn flash_refused_masked(page: *const flash.KvFlash) !bool {
    FlashCommands.reset();
    try start_vector();
    const word = plan.hash_input[0..4];
    irq.disable_interrupts();
    const erase_refused = fails(page.erase(0), error.Busy);
    const write_refused = fails(page.write(4, word), error.Busy);
    irq.enable_interrupts();
    return right_job_result() and erase_refused and write_refused and FlashCommands.count == 0;
}

fn check_flash(results: *Results) !void {
    flash.selftest.before_command = FlashCommands.observe;
    defer flash.selftest.before_command = null;
    const page = try flash.KvFlash.init(storage.scratch, flash.physical_page_size, storage.budgets);
    const address = storage.physical_base() + storage.scratch;
    const erased = 0xffff_ffff;
    const data = std.mem.readInt(u32, plan.hash_input[0..4], .little);
    const cases = [_]struct { call: FlashCall, limit_us: ?u32, word: u32 }{
        .{ .call = .erase, .limit_us = null, .word = erased },
        .{ .call = .write, .limit_us = flash_limits.missed, .word = erased },
        .{ .call = .write, .limit_us = null, .word = data },
        .{ .call = .erase, .limit_us = flash_limits.missed, .word = data },
        .{ .call = .erase, .limit_us = flash_limits.met, .word = erased },
        .{ .call = .write, .limit_us = flash_limits.met, .word = data },
    };
    var after: bool = true;
    var missed: bool = true;
    for (cases) |case| {
        const right = try flash_beside_job(&page, case.call, case.limit_us) and storage.word(address) == case.word;
        const verdict = if (case.limit_us == flash_limits.missed) &missed else &after;
        verdict.* = verdict.* and right;
    }
    results.check("flash", after and right_hash(), "erase and program begin after the response of a job", .{});
    results.check("flash masked", try flash_refused_masked(&page), "Busy without a flash command, the job goes on", .{});
    results.check("flash limit", missed, "Timeout without a flash command, the job goes on", .{});
}

// Times

const Times = struct {
    least: u32 = std.math.maxInt(u32),
    most: u32 = 0,
    sum: u64 = 0,
    count: u32 = 0,

    fn add(self: *Times, value: u32) void {
        self.least = @min(self.least, value);
        self.most = @max(self.most, value);
        self.sum += value;
        self.count += 1;
    }

    fn mean(self: *const Times) u32 {
        return @intCast(self.sum / @max(self.count, 1));
    }
};

const samples = 50;

/// A command must keep well inside its limit.
fn report_command(results: *Results, comptime name: []const u8, times: Times, limit_us: u32) void {
    results.check(name, times.count != 0 and times.most < limit_us / 2, "us {d}/{d}/{d}, below {d}", .{ times.least, times.mean(), times.most, limit_us / 2 });
}

fn report_time(comptime name: []const u8, times: Times) void {
    frame.print("  {s}: {d}/{d}/{d} us\r\n", .{ name, times.least, times.mean(), times.most });
}

const other_limit = 10_000;
const multiply_limit = 25_000;

fn measure_mailbox(results: *Results) !void {
    frame.print("times are shortest/mean/longest\r\n", .{});
    var bytes: [64]u8 = undefined;
    inline for (.{ 4, 64 }) |len| {
        var times: Times = .{};
        for (0..samples) |_| {
            const started = time.get_time_since_boot();
            try se.random(bytes[0..len]);
            times.add(elapsed(started));
        }
        report_command(results, std.fmt.comptimePrint("t random {d}", .{len}), times, other_limit);
    }
    inline for (.{ 64, 1024 }) |len| {
        var times: Times = .{};
        var state = SoftwareSha256.init(.{}).s;
        for (0..samples) |_| {
            const started = time.get_time_since_boot();
            try se.sha256_blocks(&state, plan.hash_input[0..len]);
            times.add(elapsed(started));
        }
        report_command(results, std.fmt.comptimePrint("t hash {d}", .{len}), times, other_limit);
    }
    // 32 KiB of the image itself, through the copy.
    const long = @as([*]const u8, @ptrFromInt(flash.main_start))[0 .. 32 * 1024];
    var state = SoftwareSha256.init(.{}).s;
    var started = time.get_time_since_boot();
    try sha256.compress(&state, long);
    const engine_us = elapsed(started);
    var software: SoftwareSha256 = .init(.{});
    started = time.get_time_since_boot();
    software.update(plan.hash_input[0..1024]);
    const software_1k = elapsed(started);
    started = time.get_time_since_boot();
    software.update(long);
    frame.print("  hash 32 KiB: {d} us, software {d} us, software 1 KiB {d} us\r\n", .{ engine_us, elapsed(started), software_1k });

    var create: Times = .{};
    var public: Times = .{};
    var multiply: Times = .{};
    var polls: Times = .{};
    var whole: Times = .{};
    var check: Times = .{};
    for (0..samples) |_| {
        try se.start_key_pair();
        started = time.get_time_since_boot();
        if (!se.settle()) return error.Timeout;
        create.add(elapsed(started));
        started = time.get_time_since_boot();
        if (try se.poll() != null) return error.HardwareFault;
        polls.add(elapsed(started));
        started = time.get_time_since_boot();
        if (!se.settle()) return error.Timeout;
        public.add(elapsed(started));
        started = time.get_time_since_boot();
        const pair = (try se.poll() orelse return error.HardwareFault).key_pair;
        polls.add(elapsed(started));

        started = time.get_time_since_boot();
        _ = try P256.fromSerializedAffineCoordinates(pair.public.x, pair.public.y, .big);
        check.add(elapsed(started));

        try se.start_multiply(&pair.private, &se_point(vector.peer));
        started = time.get_time_since_boot();
        if (!se.settle()) return error.Timeout;
        multiply.add(elapsed(started));
        se.cancel();

        started = time.get_time_since_boot();
        _ = try se.p256_multiply(&pair.private, &se_point(vector.peer));
        whole.add(elapsed(started));
    }
    report_command(results, "t create key", create, other_limit);
    report_command(results, "t public key", public, multiply_limit);
    report_command(results, "t dh", multiply, multiply_limit);
    report_command(results, "t p256", whole, 3 * multiply_limit);
    report_time("point check", check);
    report_time("longest poll", polls);
    started = time.get_time_since_boot();
    _ = try P256.basePoint.mul(vector.scalar, .big);
    frame.print("  software multiplication: {d} us\r\n", .{elapsed(started)});
}

fn stop_cycle_counter() void {
    mz.cpu.peripherals.dwt.CTRL.modify(.{ .CYCCNTENA = 0 });
}

/// The limit of a mailbox call comes from the time base.
fn check_stopped_wait(results: *Results) void {
    defer {
        se.selftest.hide_responses = false;
        clocks.start_cycle_counter();
    }
    const started = time.get_time_since_boot();
    const first = right_multiplication();
    stop_cycle_counter();
    se.selftest.hide_responses = true;
    const second_started = time.get_time_since_boot();
    const second = fails(se.p256_multiply(&vector.scalar, &se_point(vector.peer)), error.Timeout);
    const second_us = elapsed(second_started);
    const whole_us = elapsed(started);
    se.selftest.hide_responses = false;
    results.check("stopped wait", first and second and second_us >= multiply_limit and second_us < multiply_limit + 2000 and right_multiplication(), "second {d} us, both {d} us", .{ second_us, whole_us });
}

/// The cheapest loop that could poll RADIOAES: one read of STATUS, one of the
/// cycle counter, and the count. Returns the cycles of all looks.
fn cheapest_looks(count: u32) u32 {
    var left = count;
    const started = clocks.cycles();
    _ = asm volatile (
        \\1:
        \\ ldr %[word], [%[status]]
        \\ tst %[word], %[busy]
        \\ bne 2f
        \\ ldr %[word], [%[counter]]
        \\ subs %[word], %[word], %[start]
        \\ cmp %[word], %[limit]
        \\ bhs 2f
        \\ subs %[left], #1
        \\ bne 1b
        \\2:
        : [word] "=&l" (-> u32),
          [left] "+&l" (left),
        : [status] "l" (&p.RADIOAES.STATUS),
          [busy] "r" (hal.field_mask(&p.RADIOAES.STATUS, &.{ "FETCHERBSY", "PUSHERBSY", "SOFTRSTBSY" })),
          [counter] "l" (&mz.cpu.peripherals.dwt.CYCCNT),
          [start] "l" (started),
          [limit] "r" (@as(u32, 1 << 31)),
        : .{ .memory = true, .apsr = true });
    return clocks.cycles() -% started;
}

var look_stamps: [radioaes.looks + 2]u32 = undefined;

fn measure_blocks(results: *Results, first_cycles: u32) !void {
    clocks.start_cycle_counter();
    const answer = &plan.aes_vectors[0];
    const limit = clocks.cpu_cycle_budget(radioaes.limit_us).?;
    // The first block also waits for the flash: none of its code is cached.
    const first_limit = limit * 2 / 3;
    var times: Times = .{};
    var block: [16]u8 = answer.plain[0..16].*;
    var started = clocks.cycles();
    for (0..1000) |_| {
        const since = clocks.cycles();
        try radioaes.encrypt_block(&answer.key, &block, &block);
        times.add(clocks.cycles() -% since);
    }
    const counting = clocks.cycles() != started;
    const batch = time.get_time_since_boot();
    for (0..1000) |_| try radioaes.encrypt_block(&answer.key, &block, &block);
    results.check("t aes", counting and times.most < limit / 2 and first_cycles < first_limit, "cycles {d}/{d}/{d}, below {d}, first {d}, below {d}; 1000 in {d} us", .{
        times.least, times.mean(), times.most, limit / 2, first_cycles, first_limit, elapsed(batch),
    });

    // The looks of a wait that never succeeds. The stamps make them longer
    // than those of another image, so the lower bound is measured apart.
    const faults = &radioaes.selftest;
    var looks: Times = .{};
    // The number of looks bounds a wait through their sum. A single look can
    // be dearer, when it waits for the flash.
    var dearest: u32 = 0;
    for (0..20) |_| {
        faults.stamps = &look_stamps;
        faults.hide_idle = true;
        const missed = encrypt_fails(error.Timeout);
        faults.hide_idle = false;
        const seen = faults.stamps.? - &look_stamps;
        faults.stamps = null;
        if (!missed or seen < 3) return error.Timeout;
        // The first stamp is the start of the call.
        for (look_stamps[2..seen], look_stamps[1 .. seen - 1]) |now, before| looks.add(now -% before);
        const count: u32 = @intCast(seen - 2);
        dearest = @max(dearest, (look_stamps[seen - 1] -% look_stamps[1] + count - 1) / count);
    }
    started = clocks.cycles();
    const floor = cheapest_looks(1000) / 1000;
    results.check("t look", clocks.cycles() != started and dearest <= radioaes.look_cycles.longest and floor >= radioaes.look_cycles.shortest, "cycles {d}/{d}/{d}, dearest wait {d} each, cheapest {d}, bounds {d} to {d}", .{
        looks.least, looks.mean(), looks.most, dearest, floor, radioaes.look_cycles.shortest, radioaes.look_cycles.longest,
    });

    // With the cycle counter stopped only the number of looks ends a call.
    stop_cycle_counter();
    defer clocks.start_cycle_counter();
    var before: Times = .{};
    var after: Times = .{};
    var ended = true;
    for (0..100) |_| {
        faults.hide_idle = true;
        var since = time.get_time_since_boot();
        ended = encrypt_fails(error.Timeout) and ended;
        before.add(elapsed(since));
        faults.hide_idle = false;

        faults.after_start = .hide_idle;
        since = time.get_time_since_boot();
        ended = encrypt_fails(error.Timeout) and ended;
        after.add(elapsed(since));
        faults.after_start = .none;
        faults.hide_idle = false;
        ended = wait_quiet() and ended;
    }
    results.check("t masked", ended and right_block() and before.most <= 50 and after.most <= 50, "failed call us {d}/{d}/{d} and {d}/{d}/{d}, at most 50", .{
        before.least, before.mean(), before.most, after.least, after.mean(), after.most,
    });
}

/// Copies, set-up and wiping beside the wait of a packet that fails. Derived:
/// a byte costs at most about ten cycles in all of them.
fn packet_overhead_us(len: usize) u32 {
    return @intCast(10 + len / 8);
}

/// A packet that fails in its first wait, and one that fails after the start.
fn time_failed_packets(len: usize, before: *Times, after: *Times) bool {
    const faults = &radioaes.selftest;
    var ended = true;
    for (0..20) |_| {
        faults.hide_idle = true;
        if (failed_packet_us(len, error.Timeout)) |us| before.add(us) else ended = false;
        faults.hide_idle = false;

        faults.after_start = .hide_idle;
        if (failed_packet_us(len, error.Timeout)) |us| after.add(us) else ended = false;
        faults.after_start = .none;
        faults.hide_idle = false;
        ended = wait_quiet() and ended;
    }
    return ended;
}

fn measure_packets(results: *Results) !void {
    clocks.start_cycle_counter();
    const entry = &plan.ble_vectors[0];
    inline for (.{ 0, 27, plan.ble_max_len }) |len| {
        const budget = radioaes.packet_budget(len);
        const digits = std.fmt.comptimePrint("{d}", .{len});
        var payload: [len]u8 = @splat(0x5a);
        var mic: [4]u8 = undefined;
        var encrypt: Times = .{};
        var decrypt: Times = .{};
        const started = clocks.cycles();
        for (0..100) |_| {
            var since = clocks.cycles();
            try radioaes.ccm_ble(&plan.ble_key, &entry.nonce, entry.header, &payload, .{ .write = &mic });
            encrypt.add(clocks.cycles() -% since);
            since = clocks.cycles();
            try radioaes.ccm_ble(&plan.ble_key, &entry.nonce, entry.header, &payload, .{ .check = &mic });
            decrypt.add(clocks.cycles() -% since);
        }
        const counting = clocks.cycles() != started;
        const most = budget.cycles / 2;
        results.check("t ccm " ++ digits, counting and encrypt.most < most and decrypt.most < most and std.mem.allEqual(u8, &payload, 0x5a), "cycles {d}/{d}/{d} and {d}/{d}/{d}, below {d}", .{
            encrypt.least, encrypt.mean(), encrypt.most, decrypt.least, decrypt.mean(), decrypt.most, most,
        });

        // The time ends a wait, then with the counter stopped the looks do.
        const mhz = clocks.rates.cpu / 1_000_000;
        const looks: u32 = @intCast(budget.looks);
        inline for (.{ false, true }) |stopped| {
            const limit_us = (if (stopped) looks * radioaes.look_cycles.longest else budget.cycles) / mhz + packet_overhead_us(len);
            var before: Times = .{};
            var after: Times = .{};
            if (stopped) stop_cycle_counter();
            const ended = time_failed_packets(len, &before, &after);
            if (stopped) clocks.start_cycle_counter();
            results.check((if (stopped) "t looks " else "t late ") ++ digits, ended and right_packets() and before.most <= limit_us and after.most <= limit_us, "failed call us {d}/{d}/{d} and {d}/{d}/{d}, at most {d}", .{
                before.least, before.mean(), before.most, after.least, after.mean(), after.most, limit_us,
            });
        }
    }
}

/// The first block after the start, before anything is in the caches.
fn first_block() !u32 {
    clocks.start_cycle_counter();
    var seed: u32 = undefined;
    try se.random(std.mem.asBytes(&seed));
    try radioaes.init(seed);
    const since = clocks.cycles();
    if (!right_block()) return error.EngineFault;
    return clocks.cycles() -% since;
}

fn run(results: *Results, comptime name: []const u8, outcome: anytype) void {
    outcome catch |err| results.check(name, false, "{s}", .{@errorName(err)});
}

pub fn main() void {
    run_resets();
    var results: Results = .{};
    report_resets(&results);
    var first_cycles: u32 = std.math.maxInt(u32);
    if (first_block()) |cycles| {
        first_cycles = cycles;
    } else |err| results.check("start", false, "{s}", .{@errorName(err)});

    run(&results, "aes", check_aes(&results));
    run(&results, "ccm", check_ccm(&results));
    run(&results, "ccm ble", check_packets(&results));
    run(&results, "sha256", check_hash(&results));
    run(&results, "p256", check_multiplications(&results));
    check_small_scalars(&results);
    run(&results, "random", check_random(&results));
    run(&results, "smp", check_pairing(&results));
    run(&results, "refusals", check_refusals(&results));
    run(&results, "jobs", check_jobs(&results));
    run(&results, "late", check_late(&results));
    check_late_block(&results);
    check_late_packet(&results);
    run(&results, "flash", check_flash(&results));
    run(&results, "times", measure_mailbox(&results));
    check_stopped_wait(&results);
    run(&results, "aes times", measure_blocks(&results, first_cycles));
    run(&results, "ccm times", measure_packets(&results));
    results.check("mailbox", se.selftest.unexpected() == 0, "no response without a command", .{});
    frame.flush();
    results.repeat("crypto_selftest");
}
