//! Pico 2 W SHA-256 self-test. USB CDC commands: i = identify, r = run,
//! b = BOOTSEL, q = reboot. No external wiring.
const std = @import("std");
const microzig = @import("microzig");
const cdc_write = @import("cdc_write");

const hal = microzig.hal;
const chip = microzig.chip.peripherals;
const sha = hal.sha256;
const Software = std.crypto.hash.sha2.Sha256;
const Digest = [32]u8;
const Channel = hal.dma.Channel;
const timeout: microzig.drivers.time.Duration = .from_ms(100);
const timer = hal.system_timer.num(0);
// The self-test owns TIMER1 alarm 0. TIMER0 remains the HAL timebase.
const alarm_timer = hal.system_timer.num(1);
const alarm_irq = .TIMER1_IRQ_0;
const arch = hal.compatibility.arch;
const board = microzig.config.board_name.?;
const sys_hz = hal.clock_config.get_frequency(.clk_sys).?;
const stream_len = 64 * 1024;

var sram: [stream_len + 3]u8 align(4) = undefined;
const flash: [stream_len + 3]u8 align(4) = init: {
    @setEvalBranchQuota(100_000);
    var bytes: [stream_len + 3]u8 = undefined;
    var state: u32 = 0x2350;
    for (&bytes) |*byte| {
        state = state *% 1664525 +% 1013904223;
        byte.* = @truncate(state >> 24);
    }
    break :init bytes;
};

const usb = microzig.core.usb;
const Device = hal.usb.Polled(.{});
var device: Device = undefined;
var controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "PIOSELFTEST",
    .device_capabilities = Device.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "SHA256 selftest", .itf_data_str = "SHA256 selftest data" } },
)}) = .init;
var usb_ready = false;

pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .interrupts = .{ .TIMER1_IRQ_0 = .{ .c = irq_hash } },
};
pub const panic = std.debug.FullPanic(panic_handler);
comptime {
    _ = microzig.export_startup();
}

fn panic_handler(message: []const u8, _: ?usize) noreturn {
    if (usb_ready and hal.get_cpu_id() == 0) emit("PANIC {s}", .{message});
    boot_select();
}

fn boot_select() noreturn {
    hal.rom.reset_to_usb_boot();
    while (true) {}
}

fn watchdog() void {
    hal.watchdog.apply(.{ .duration_us = 5_000_000, .pause_during_debug = true });
    // RP2350 datasheet §5.2.4.1: one-shot watchdog reboot into BOOTSEL.
    chip.WATCHDOG.SCRATCH2.raw = 0;
    chip.WATCHDOG.SCRATCH3.raw = 0;
    chip.WATCHDOG.SCRATCH5.raw = 0xb007c0d3 ^ 0x4ff83f2d;
    chip.WATCHDOG.SCRATCH6.raw = 2;
    chip.WATCHDOG.SCRATCH7.raw = 0xb007c0d3;
    chip.WATCHDOG.SCRATCH4.raw = 0xb007c0d3;
}

fn now() u64 {
    return timer.read();
}

/// The terminal of the command being handled. Every line of its output goes there or nowhere.
var emit_owner: ?cdc_write.Identity = null;

fn emit(comptime pattern: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const line = std.mem.print(&buffer, pattern ++ "\r\n", args) catch @panic("SHA256 self-test line too long");
    const owner = emit_owner orelse cdc_write.identity(&controller) orelse return;
    _ = cdc_write.write(&device, &controller, owner, line, now, now() + 500_000);
}

fn check(ok: bool) error{Mismatch}!void {
    if (!ok) return error.Mismatch;
}

fn equal(expected: []const u8, actual: []const u8) error{Mismatch}!void {
    try check(std.mem.eql(u8, expected, actual));
}

fn expect_error(comptime expected: sha.Error, result: sha.Error!void) !void {
    if (result) |_| return error.MissingError else |err| if (err != expected) return err;
}

fn inverted(expected: Digest) Digest {
    var out: Digest = undefined;
    for (&out, expected) |*byte, want| byte.* = ~want;
    return out;
}

fn expected_hash(src: []const u8) Digest {
    var digest: Digest = undefined;
    Software.hash(src, &digest, .{});
    return digest;
}

fn decode(comptime hex: []const u8) [hex.len / 2]u8 {
    return comptime result: {
        var bytes: [hex.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, hex) catch unreachable;
        break :result bytes;
    };
}

fn test_one_shot(channel: Channel, src: []const u8, expected: Digest) !void {
    var actual = inverted(expected);
    try sha.hash(src, &actual, .{});
    try equal(&expected, &actual);
    actual = inverted(expected);
    try sha.hash(src, &actual, .{ .dma = .{ .channel = channel, .timeout = timeout } });
    try equal(&expected, &actual);
}

fn known_answers(channel: Channel) !void {
    // NIST SHAVS byte-oriented SHA256ShortMsg (0 and 8 bits).
    try test_one_shot(channel, "", decode("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"));
    try test_one_shot(channel, "\xd3", decode("28969cdfa74a12c82f3bad960b0b000aca2ac329deea5c2328ebc6f2ba9802c1"));
    try test_one_shot(channel, "abc", decode("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    // NIST SHAVS byte-oriented SHA256LongMsg (1304 bits).
    const long = decode("451101250ec6f26652249d59dc974b7361d571a8101cdfd36aba3b5854d3ae086" ++
        "b5fdd4597721b66e3c0dc5d8c606d9657d0e323283a5217d1f53f2f284f57b85c" ++
        "8a61ac8924711f895c5ed90ef17745ed2d728abd22a5f7a13479a462d71b56c19a" ++
        "74a40b655c58edfe0a188ad2cf46cbf30524f65d423c837dd1ff2bf462ac419800" ++
        "7345bb44dbb7b1c861298cdf61982a833afc728fae1eda2f87aa2c9480858bec");
    try test_one_shot(channel, &long, decode("3c593aa539fdcdae516cdf2f15000f6634185c88f505b39775fb9ab137a10aa2"));
    for ([_]usize{ 55, 56, 63, 64, 65, 119, 120, 128, 1024, stream_len }) |len| {
        const src = flash[0..len];
        try test_one_shot(channel, src, expected_hash(src));
    }
    const expected = decode("cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0");
    const chunk: [1000]u8 align(4) = @splat('a');
    for ([_]bool{ false, true }) |use_dma| {
        var ctx = try sha.Context.start();
        defer ctx.deinit() catch @panic("SHA256 cleanup failed");
        for (0..1000) |_| {
            if (use_dma) try ctx.update_dma(channel, &chunk, timeout) else try ctx.update(&chunk);
        }
        var out = inverted(expected);
        try ctx.final(&out);
        try equal(&expected, &out);
    }
}

const Path = enum { cpu, blocking, split, mixed };

fn stream(channel: Channel, src: []const u8, rng: std.Random, path: Path) !void {
    const expected = expected_hash(src);
    var out = inverted(expected);
    var ctx = try sha.Context.start();
    defer ctx.deinit() catch @panic("SHA256 cleanup failed");
    var rest = src;
    while (rest.len != 0) {
        const len = @min(rest.len, rng.intRangeAtMost(usize, 1, 2500));
        const chunk = rest[0..len];
        const paths = [_]Path{ .cpu, .blocking, .split };
        const selected = if (path == .mixed) paths[rng.uintLessThan(usize, paths.len)] else path;
        switch (selected) {
            .cpu => try ctx.update(chunk),
            .blocking => try ctx.update_dma(channel, chunk, timeout),
            .split => {
                try ctx.start_dma(channel, chunk);
                if (!try ctx.poll()) try ctx.wait(timeout);
            },
            .mixed => unreachable,
        }
        rest = rest[len..];
    }
    try ctx.final(&out);
    try equal(&expected, &out);
}

fn random_streams(channel: Channel) !void {
    // RP2350 §2.2.2: these images are linked in XIP flash.
    const flash_addr = @intFromPtr(&flash);
    try check(flash_addr >= 0x10000000 and flash_addr < 0x14000000);
    const seed = hal.rand.trng.random_blocking();
    emit("INFO trng_seed=0x{x}", .{seed});
    var generator = std.Random.DefaultPrng.init(seed);
    const rng = generator.random();
    rng.bytes(&sram);
    for ([_][]const u8{ &sram, &flash }) |region| {
        for (0..4) |offset| {
            for ([_]Path{ .cpu, .blocking, .split, .mixed }) |path| {
                emit("INFO source={s} offset={} path={s}", .{ if (region.ptr == &flash) "xip" else "sram", offset, @tagName(path) });
                try stream(channel, region[offset..][0..stream_len], rng, path);
                try stream(channel, region[offset..][0..rng.uintLessThan(usize, stream_len)], rng, path);
            }
        }
    }
}

fn snapshots(channel: Channel) !void {
    const src = flash[0..300];
    var first = try sha.Context.start();
    defer first.deinit() catch @panic("SHA256 cleanup failed");
    try first.update_dma(channel, src[0..173], timeout);
    var snapshot = try first.to_software();
    try equal(&expected_hash(src[0..173]), &snapshot.peek());
    snapshot.update(src[173..]);
    try equal(&expected_hash(src), &snapshot.finalResult());
    try first.deinit();
    var second = sha.Sha256.init(.{});
    defer second.deinit();
    second.update(src[0..173]);
    try check(second.uses_engine());
    try equal(&expected_hash(src[0..173]), &second.peek());
    second.update(src[173..]);
    try equal(&expected_hash(src), &second.finalResult());
}

fn check_iv() !void {
    const iv = Software.init(.{}).s;
    try check(chip.SHA256.CSR.read().SUM_VLD != 0);
    const actual = [_]u32{
        chip.SHA256.SUM0.read().SUM0, chip.SHA256.SUM1.read().SUM1,
        chip.SHA256.SUM2.read().SUM2, chip.SHA256.SUM3.read().SUM3,
        chip.SHA256.SUM4.read().SUM4, chip.SHA256.SUM5.read().SUM5,
        chip.SHA256.SUM6.read().SUM6, chip.SHA256.SUM7.read().SUM7,
    };
    try check(std.mem.eql(u32, &iv, &actual));
}

fn fallback() bool {
    const src = flash[0..125];
    var soft = sha.Sha256.init(.{});
    defer soft.deinit();
    soft.update(src);
    if (soft.uses_engine()) return false;
    return std.mem.eql(u8, &expected_hash(src), &soft.finalResult());
}

var irq_result: u32 = 0;
var core1_result: u32 = 0;
var core1_stack: [1024]u32 align(8) = undefined;

fn irq_hash() callconv(.c) void {
    alarm_timer.clear_interrupt(.alarm0);
    const ok = fallback();
    @atomicStore(u32, &irq_result, if (ok) 1 else 2, .release);
}

fn core1_hash() void {
    const ok = fallback();
    @atomicStore(u32, &core1_result, if (ok) 1 else 2, .release);
    while (true) microzig.cpu.wfe();
}

fn await_result(result: *u32) !void {
    const end = now() + 100_000;
    while (now() < end) {
        switch (@atomicLoad(u32, result, .acquire)) {
            0 => {},
            1 => return,
            else => return error.Mismatch,
        }
    }
    return error.Timeout;
}

fn lease_contention(_: Channel) !void {
    var holder = try sha.Context.start();
    defer holder.deinit() catch @panic("SHA256 cleanup failed");
    try holder.update(flash[0..65]);
    if (sha.Context.start()) |acquired| {
        var other = acquired;
        try other.deinit();
        return error.UnexpectedClaim;
    } else |err| {
        if (err != error.Busy) return err;
    }
    try check(fallback());

    {
        const irq = microzig.cpu.interrupt;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const alarm_enabled = alarm_timer.get_regs().INTE.read().ALARM_0 != 0;
        const timer_irq_enabled = irq.is_enabled(alarm_irq);
        const machine_external_enabled = if (arch == .riscv) irq.core.is_enabled(.MachineExternal) else false;
        defer {
            // Clean up the test alarm with interrupts masked. The critical
            // section restores the entry mask even when await_result fails.
            irq.disable_interrupts();
            alarm_timer.stop_alarm(.alarm0);
            alarm_timer.clear_interrupt(.alarm0);
            irq.clear_pending(alarm_irq);
            alarm_timer.set_interrupt_enabled(.alarm0, alarm_enabled);
            if (timer_irq_enabled) irq.enable(alarm_irq) else irq.disable(alarm_irq);
            if (arch == .riscv and !machine_external_enabled) irq.core.disable(.MachineExternal);
        }
        @atomicStore(u32, &irq_result, 0, .monotonic);
        alarm_timer.clear_interrupt(.alarm0);
        irq.clear_pending(alarm_irq);
        alarm_timer.set_interrupt_enabled(.alarm0, true);
        irq.enable(alarm_irq);
        if (arch == .riscv and !machine_external_enabled) irq.core.enable(.MachineExternal);
        alarm_timer.schedule_alarm(.alarm0, alarm_timer.read_low() +% 50);
        irq.enable_interrupts();
        try await_result(&irq_result);
    }

    @atomicStore(u32, &core1_result, 0, .monotonic);
    hal.multicore.launch_core1_with_stack(core1_hash, &core1_stack);
    defer {
        // Halt the test core before a later case reinitializes the HAL.
        hal.hw.set_alias(chip.PSM).FRCE_OFF.write(.{ .PROC1 = 1 });
    }
    try await_result(&core1_result);

    const expected = expected_hash(flash[0..65]);
    var out = inverted(expected);
    try holder.final(&out);
    try equal(&expected, &out);
    try check_iv();
    var next = try sha.Context.start();
    try next.update(flash[0..64]);
    try next.deinit();
    try check_iv();
}

fn check_recovered(channel: Channel) !void {
    try test_one_shot(channel, flash[0..1024], expected_hash(flash[0..1024]));
}

fn lost_write(channel: Channel) !void {
    var ctx = try sha.Context.start();
    defer ctx.deinit() catch @panic("SHA256 cleanup failed");
    // §12.13.2: 16 writes begin the digest and the 17th is inside its 57 cycles.
    inline for (0..17) |_| chip.SHA256.WDATA.write_raw(0);
    var out: Digest = @splat(0x5a);
    try expect_error(error.DataLost, ctx.final(&out));
    try equal(&(@as(Digest, @splat(0x5a))), &out);
    try check_recovered(channel);
}

const rejected_addr = 0x11c00000;

fn reject_source() u32 {
    // RP2350 §12.14.4: SIZE=0 makes reads to pane 7 return a bus error
    // without reaching flash. The Pico 2 W firmware lives in pane 0.
    const previous = chip.QMI.ATRANS7.raw;
    chip.QMI.ATRANS7.write(.{ .SIZE = 0 });
    return previous;
}

fn bus_error(channel: Channel) !void {
    const translation = reject_source();
    defer chip.QMI.ATRANS7.write_raw(translation);
    var ctx = try sha.Context.start();
    defer ctx.deinit() catch @panic("SHA256 cleanup failed");
    const rejected: *const [64]u8 = @ptrFromInt(rejected_addr);
    try ctx.start_dma(channel, rejected);
    try expect_error(error.DmaBusError, ctx.wait(timeout));
    try ctx.deinit();
    try check(channel.get_regs().ctrl_trig.read().READ_ERROR != 0);
    try check_recovered(channel);
}

fn stage_dirty(channel: Channel) !u32 {
    const translation = reject_source();
    defer chip.QMI.ATRANS7.write_raw(translation);
    // §12.6.4.2: let the SHA DREQ issue credits for a previous transfer.
    // The rejected read latches READ_ERROR without transferring to WDATA.
    const regs = channel.get_regs();
    regs.read_addr = rejected_addr;
    regs.write_addr = @intFromPtr(&sram);
    regs.trans_count = 16;
    channel.write_control(.{
        .EN = 1,
        .DATA_SIZE = .size_32,
        .TREQ_SEL = .sha256,
        .CHAIN_TO = @backingInt(channel),
        .RING_SIZE = @fromBackingInt(3),
        .BSWAP = 1,
        .READ_ERROR = 1,
        .WRITE_ERROR = 1,
    });
    errdefer {
        channel.write_control(.{ .TREQ_SEL = .permanent, .CHAIN_TO = @backingInt(channel) });
        channel.clear_dreq_credits();
        channel.clear_interrupt();
    }
    channel.clear_dreq_credits();
    hal.dma.multi_channel_trigger(&.{channel});
    const end = now() + 100_000;
    while (channel.is_busy() and now() < end) {}
    if (channel.is_busy()) {
        channel.abort() catch @panic("SHA256 dirty channel could not be stopped");
        return error.Timeout;
    }
    try check(regs.ctrl_trig.read().READ_ERROR != 0);
    channel.clear_interrupt();
    const credits: *volatile microzig.mmio.Mmio(u32) =
        @ptrFromInt(@intFromPtr(chip.DMA) + 0x800 + 0x40 * @as(usize, @backingInt(channel)));
    return credits.raw;
}

fn dirty_channel(channel: Channel) !void {
    var ctx = try sha.Context.start();
    defer ctx.deinit() catch @panic("SHA256 cleanup failed");
    const dirty_credits = try stage_dirty(channel);
    emit("INFO dirty_channel_dreq_credits={}", .{dirty_credits});
    const regs = channel.get_regs();
    const src = flash[0..stream_len];
    const expected = expected_hash(src);
    try ctx.update_dma(channel, src, timeout);
    var out = inverted(expected);
    try ctx.final(&out);
    try equal(&expected, &out);
    const parked = regs.ctrl_trig.read();
    try check(parked.EN == 0 and parked.TREQ_SEL == .permanent and parked.READ_ERROR == 0);
    try check(dirty_credits != 0);
}

fn expiry(channel: Channel) !void {
    var ctx = try sha.Context.start();
    defer ctx.deinit() catch @panic("SHA256 cleanup failed");
    try ctx.start_dma(channel, flash[0..stream_len]);
    try expect_error(error.Timeout, ctx.wait(.from_us(1)));
    try ctx.deinit();
    try check_recovered(channel);
}

fn stale_copy(channel: Channel) !void {
    var ctx = try sha.Context.start();
    defer ctx.deinit() catch @panic("SHA256 cleanup failed");
    var stale = ctx;
    const msg = flash[0..1024];
    try ctx.start_dma(channel, msg);
    var out: Digest = undefined;
    try expect_error(error.NotOwner, stale.final(&out));
    try stale.deinit();
    var running = ctx;
    try ctx.wait(timeout);
    try expect_error(error.NotOwner, running.final(&out));
    try running.deinit();
    const expected = expected_hash(msg);
    out = inverted(expected);
    try ctx.final(&out);
    try equal(&expected, &out);
    try check_recovered(channel);
}

fn clock_gated(channel: Channel) !void {
    const wake = &chip.CLOCKS.WAKE_EN0;
    var mask = std.mem.zeroes(@TypeOf(wake.*).underlying_type);
    mask.CLK_SYS_SHA256 = 1;
    const raw_mask: u32 = @bitCast(mask);
    {
        hal.hw.clear_alias(wake).write_raw(raw_mask);
        defer hal.hw.set_alias(wake).write_raw(raw_mask);
        var out: Digest = undefined;
        try expect_error(error.ClockGated, sha.hash("abc", &out, .{}));
        try check(fallback());
    }
    try check_recovered(channel);
}

const Hmac = std.crypto.auth.hmac.Hmac(sha.Sha256);
const Hkdf = std.crypto.kdf.hkdf.Hkdf(Hmac);

fn check_hmac(comptime hex: []const u8, key: []const u8, msg: []const u8) !void {
    const expected = decode(hex);
    var out: Digest = @splat(0);
    for (expected, 0..) |byte, i| out[i] = ~byte;
    Hmac.create(&out, msg, key);
    try equal(&expected, out[0..expected.len]);
}

fn hmac_vectors(_: Channel) !void {
    // RFC 4231 §4.2–4.8. Case 5 specifies a 128-bit truncation.
    const key1: [20]u8 = @splat(0x0b);
    const key3: [20]u8 = @splat(0xaa);
    const data3: [50]u8 = @splat(0xdd);
    const key4 = ramp(0x01, 25);
    const data4: [50]u8 = @splat(0xcd);
    const key5: [20]u8 = @splat(0x0c);
    const large_key: [131]u8 = @splat(0xaa);
    try check_hmac("b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7", &key1, "Hi There");
    try check_hmac("5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843", "Jefe", "what do ya want for nothing?");
    try check_hmac("773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe", &key3, &data3);
    try check_hmac("82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b", &key4, &data4);
    try check_hmac("a3b6167473100ee06e0c796c2955552b", &key5, "Test With Truncation");
    try check_hmac("60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54", &large_key, "Test Using Larger Than Block-Size Key - Hash Key First");
    try check_hmac("9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2", &large_key, "This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed before being used by the HMAC algorithm.");
}

fn ramp(start: u8, comptime count: usize) [count]u8 {
    var out: [count]u8 = undefined;
    for (&out, 0..) |*byte, i| byte.* = start + @as(u8, @intCast(i));
    return out;
}

fn check_hkdf(comptime prk_hex: []const u8, comptime okm_hex: []const u8, ikm: []const u8, salt: []const u8, info: []const u8) !void {
    const expected_prk = decode(prk_hex);
    const expected = decode(okm_hex);
    var extract = Hkdf.extractInit(salt);
    extract.update(ikm);
    var prk = inverted(expected_prk);
    extract.final(&prk);
    try equal(&expected_prk, &prk);
    var out: [expected.len]u8 = undefined;
    for (&out, expected) |*byte, want| byte.* = ~want;
    Hkdf.expand(&out, info, prk);
    try equal(&expected, &out);
}

fn hkdf_vectors(_: Channel) !void {
    // RFC 5869 Appendix A.1–A.3.
    const ikm: [22]u8 = @splat(0x0b);
    try check_hkdf(
        "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5",
        "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865",
        &ikm,
        &ramp(0x00, 13),
        &ramp(0xf0, 10),
    );
    try check_hkdf(
        "06a6b88c5853361a06104c9ceb35b45cef760014904671014a193f40c15fc244",
        "b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71cc30c58179ec3e87c14c01d5c1f3434f1d87",
        &ramp(0x00, 80),
        &ramp(0x60, 80),
        &ramp(0xb0, 80),
    );
    try check_hkdf(
        "19ef24a32c717b167f33a91d6f648bdf96596776afdb6377ac434c1c293ccb04",
        "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8",
        &ikm,
        "",
        "",
    );
}

const Mode = enum { software, cpu, dma8, dma16, dma32 };

fn measure(channel: Channel, len: usize, mode: Mode) !u64 {
    const offset: usize = switch (mode) {
        .dma8 => 1,
        .dma16 => 2,
        else => 0,
    };
    const src = sram[offset..][0..len];
    const expected = expected_hash(src);
    var out = inverted(expected);
    const count = @max(4, stream_len / len);
    const start = now();
    for (0..count) |_| {
        switch (mode) {
            .software => Software.hash(src, &out, .{}),
            .cpu => try sha.hash(src, &out, .{}),
            .dma8, .dma16, .dma32 => try sha.hash(src, &out, .{ .dma = .{ .channel = channel, .timeout = timeout } }),
        }
        std.mem.doNotOptimizeAway(&out);
    }
    const elapsed = now() - start;
    try equal(&expected, &out);
    try check(elapsed > 0);
    const bytes: u64 = count * len;
    const rate = bytes * 1_000_000 / elapsed;
    emit("RATE len={} mode={s} iterations={} elapsed_us={} bytes_per_sec={} millibytes_per_cycle={}", .{
        len, @tagName(mode), count, elapsed, rate, rate * 1000 / sys_hz,
    });
    return elapsed;
}

fn throughput(channel: Channel) !void {
    // RP2350 §12.13.2: 64 bytes in 121 clk_sys cycles for 32-bit DMA.
    emit("INFO datasheet_peak_millibytes_per_cycle=529 sys_hz={}", .{sys_hz});
    var beats_cpu: [3]usize = @splat(0);
    var beats_software: [3]usize = @splat(0);
    for ([_]usize{ 64, 1024, 16 * 1024, stream_len }) |len| {
        const software = try measure(channel, len, .software);
        const cpu = try measure(channel, len, .cpu);
        for ([_]Mode{ .dma8, .dma16, .dma32 }, 0..) |mode, i| {
            const dma_us = try measure(channel, len, mode);
            if (dma_us < cpu and beats_cpu[i] == 0) beats_cpu[i] = len;
            if (dma_us < software and beats_software[i] == 0) beats_software[i] = len;
        }
    }
    for ([_]Mode{ .dma8, .dma16, .dma32 }, beats_cpu, beats_software) |mode, cpu, software|
        emit("BREAK_EVEN mode={s} first_tested_faster_than_cpu={} first_tested_faster_than_software={} (0=none)", .{ @tagName(mode), cpu, software });
}

fn reset_latency(channel: Channel) !void {
    const mask = hal.resets.Mask.only(.sha256);
    var worst_polls: usize = 0;
    var worst_us: u64 = 0;
    for (0..32) |_| {
        hal.resets.reset_block(mask);
        const start = now();
        hal.resets.unreset_block(mask);
        var polls: usize = 1;
        while (!hal.resets.reset_done(mask) and polls < 10_000) polls += 1;
        worst_us = @max(worst_us, now() - start);
        worst_polls = @max(worst_polls, polls);
    }
    emit("INFO reset_done_samples=32 worst_polls={} worst_us={} poll_cap=10000", .{ worst_polls, worst_us });
    try check(worst_polls < 10_000);
    // Exercise Context.start's unreset path as well as the direct measurement.
    hal.resets.reset_block(mask);
    try check_recovered(channel);
}

fn soft_entry(channel: Channel) !void {
    var old = try sha.Context.start();
    try old.update(flash[0..128]);
    hal.init();
    watchdog();
    var out: Digest = undefined;
    try expect_error(error.NotOwner, old.final(&out));
    {
        var next = try sha.Context.start();
        defer next.deinit() catch @panic("SHA256 cleanup failed");
        try next.update(flash[0..128]);
        try expect_error(error.NotOwner, old.final(&out));
        try old.deinit();
        const expected = expected_hash(flash[0..128]);
        out = inverted(expected);
        try next.final(&out);
        try equal(&expected, &out);
    }
    try check_recovered(channel);
}

const Test = struct { name: []const u8, run: *const fn (Channel) anyerror!void };
const tests = [_]Test{
    .{ .name = "known_answers", .run = known_answers },
    .{ .name = "random_streams", .run = random_streams },
    .{ .name = "snapshots", .run = snapshots },
    .{ .name = "lease_contention", .run = lease_contention },
    .{ .name = "lost_write", .run = lost_write },
    .{ .name = "bus_error", .run = bus_error },
    .{ .name = "dirty_channel", .run = dirty_channel },
    .{ .name = "expiry", .run = expiry },
    .{ .name = "stale_copy", .run = stale_copy },
    .{ .name = "clock_gated", .run = clock_gated },
    .{ .name = "hmac_rfc4231", .run = hmac_vectors },
    .{ .name = "hkdf_rfc5869", .run = hkdf_vectors },
    .{ .name = "throughput", .run = throughput },
    .{ .name = "reset_latency", .run = reset_latency },
    .{ .name = "soft_entry", .run = soft_entry },
};

fn run_all() void {
    const channel = hal.dma.claim_unused_channel() orelse @panic("SHA256 self-test needs one DMA channel");
    defer channel.unclaim();
    var pass: usize = 0;
    var fail: usize = 0;
    for (tests) |item| {
        hal.watchdog.update(null);
        emit("INFO running={s}", .{item.name});
        if (item.run(channel)) |_| {
            emit("TEST {s} PASS ok", .{item.name});
            pass += 1;
        } else |err| {
            emit("TEST {s} FAIL {t}", .{ item.name, err });
            fail += 1;
        }
    }
    emit("SUMMARY pass={} fail={} skip=0 board={s}", .{ pass, fail, board });
}

pub fn main() void {
    watchdog();
    device = .init();
    const boot = now();
    while (true) {
        hal.watchdog.update(null);
        device.poll(&controller);
        if (cdc_write.identity(&controller)) |owner| {
            usb_ready = true;
            var buf: [64]u8 = undefined;
            const len = controller.drivers().?.serial.read(&buf);
            emit_owner = owner;
            defer emit_owner = null;
            for (buf[0..len]) |command| {
                switch (command) {
                    'i' => emit("BOARD {s} chip=RP2350 package=RP2350A arch={s} suite=sha256 sys_hz={}", .{ board, @tagName(arch), sys_hz }),
                    'r' => run_all(),
                    'b' => boot_select(),
                    'q' => {
                        chip.WATCHDOG.SCRATCH4.raw = 0;
                        hal.watchdog.force();
                        while (true) {}
                    },
                    else => {},
                }
                // A command that polled across a reopen ends the batch: the rest was typed
                // into the old terminal.
                if (!cdc_write.Identity.eql(cdc_write.identity(&controller), owner)) break;
            }
        } else if (!usb_ready and now() - boot > 10_000_000) {
            boot_select();
        }
    }
}
