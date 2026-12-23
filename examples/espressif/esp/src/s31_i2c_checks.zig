//! No-wire I2C qualification on the Waveshare ESP32-S31-Zero. Each HP
//! controller takes GPIO35 as SDA and GPIO54 as SCL (schematic page 1: pads
//! outside the USB, SPI flash and strapping nets) with the internal pull-ups
//! and no peer. The check proves matrix routing, the idle-high bus, NACK on
//! an absent address for every transaction shape, refusal of reserved
//! addresses, and a timeout while a test-owned GPIO output holds SCL low,
//! followed by recovery. It cannot prove an acknowledged transfer, a
//! repeated START against a real target, clock stretching or arbitration.
//! Every pad register is restored.
const microzig = @import("microzig");
const hal = microzig.hal;
const i2c = hal.i2c;
const systimer = hal.systimer;
const Duration = microzig.drivers.time.Duration;

const sda = hal.gpio.num(35);
const scl = hal.gpio.num(54);
/// No device on the test pads answers any address.
const absent: i2c.Address = @fromBackingInt(@intCast(0x55));
const timeout = Duration.from_ms(20);

pub const Result = struct {
    passed: bool = false,
    /// First step that failed, or "done".
    stage: []const u8 = "off",
    instance: []const u8 = "-",
    /// Error or outcome seen at `stage`.
    seen: []const u8 = "-",
    nacks: u8 = 0,
    /// How the stuck-SCL transaction ended: "event" when the controller
    /// reported a timeout, "stop" when the deadline stop failed into fault.
    timeout_path: []const u8 = "none",
    raw: u32 = 0,
    status: u32 = 0,
    commands: u8 = 0,
    resets: u8 = 0,
    sda_level: u1 = 0,
    scl_level: u1 = 0,
};

var bus: i2c.Bus = .{};

const Pads = struct { mux: [2]u32, pin: [2]u32, out_sel: [2]u32, enable: u32, out: u32, in_sel: [4]u32 };
const pad_bits: u32 = (1 << (35 - 32)) | (1 << (54 - 32));

fn save_pads() Pads {
    const p = microzig.chip.peripherals;
    var saved: Pads = undefined;
    saved.mux = .{ p.IO_MUX.GPIO35.raw, p.IO_MUX.GPIO54.raw };
    saved.pin = .{ p.GPIO.PIN35.raw, p.GPIO.PIN54.raw };
    saved.out_sel = .{ p.GPIO.FUNC35_OUT_SEL_CFG.raw, p.GPIO.FUNC54_OUT_SEL_CFG.raw };
    saved.enable = p.GPIO.ENABLE1.raw & pad_bits;
    saved.out = p.GPIO.OUT1.raw & pad_bits;
    saved.in_sel = .{ p.GPIO.FUNC68_IN_SEL_CFG.raw, p.GPIO.FUNC69_IN_SEL_CFG.raw, p.GPIO.FUNC70_IN_SEL_CFG.raw, p.GPIO.FUNC71_IN_SEL_CFG.raw };
    return saved;
}

fn restore_pads(saved: Pads) void {
    const p = microzig.chip.peripherals;
    p.GPIO.FUNC68_IN_SEL_CFG.write_raw(saved.in_sel[0]);
    p.GPIO.FUNC69_IN_SEL_CFG.write_raw(saved.in_sel[1]);
    p.GPIO.FUNC70_IN_SEL_CFG.write_raw(saved.in_sel[2]);
    p.GPIO.FUNC71_IN_SEL_CFG.write_raw(saved.in_sel[3]);
    p.GPIO.FUNC35_OUT_SEL_CFG.write_raw(saved.out_sel[0]);
    p.GPIO.FUNC54_OUT_SEL_CFG.write_raw(saved.out_sel[1]);
    p.GPIO.OUT1_W1TS.write_raw(saved.out);
    p.GPIO.OUT1_W1TC.write_raw(pad_bits & ~saved.out);
    p.GPIO.ENABLE1_W1TS.write_raw(saved.enable);
    p.GPIO.ENABLE1_W1TC.write_raw(pad_bits & ~saved.enable);
    p.GPIO.PIN35.write_raw(saved.pin[0]);
    p.GPIO.PIN54.write_raw(saved.pin[1]);
    p.IO_MUX.GPIO35.write_raw(saved.mux[0]);
    p.IO_MUX.GPIO54.write_raw(saved.mux[1]);
}

/// Wait until both pads read `level`: at most 2 ms and 100000 reads.
fn wait_levels(sda_level: u1, scl_level: u1) bool {
    const start = systimer.unit(0).try_read() catch return false;
    const limit = 2_000 * systimer.ticks_per_us();
    var reads: u32 = 0;
    while (reads < 100_000) : (reads += 1) {
        if (sda.read() == sda_level and scl.read() == scl_level) return true;
        const now = systimer.unit(0).try_read() catch return false;
        if (now -% start >= limit) return false;
    }
    return false;
}

fn routed(instance: i2c.Instance) bool {
    const p = microzig.chip.peripherals;
    const sda_signal: u32, const scl_signal: u32 = switch (instance) {
        .i2c0 => .{ 69, 68 },
        .i2c1 => .{ 71, 70 },
    };
    const sda_in = switch (instance) {
        .i2c0 => selects(p.GPIO.FUNC69_IN_SEL_CFG.read(), 35),
        .i2c1 => selects(p.GPIO.FUNC71_IN_SEL_CFG.read(), 35),
    };
    const scl_in = switch (instance) {
        .i2c0 => selects(p.GPIO.FUNC68_IN_SEL_CFG.read(), 54),
        .i2c1 => selects(p.GPIO.FUNC70_IN_SEL_CFG.read(), 54),
    };
    return p.GPIO.FUNC35_OUT_SEL_CFG.read().FUNC_OUT_SEL == sda_signal and
        p.GPIO.FUNC54_OUT_SEL_CFG.read().FUNC_OUT_SEL == scl_signal and
        sda_in and scl_in and
        p.GPIO.PIN35.read().PAD_DRIVER == 1 and
        p.GPIO.PIN54.read().PAD_DRIVER == 1;
}

fn selects(input: anytype, pad: u32) bool {
    return input.FUNC_IN_SEL == pad and input.SIG_IN_SEL == 1;
}

fn capture(result: *Result) void {
    const snapshot = bus.diagnostics() catch return;
    result.raw = snapshot.raw;
    result.status = snapshot.status;
    result.commands = snapshot.commands_done;
    result.resets = snapshot.fsm_resets;
    result.sda_level = sda.read();
    result.scl_level = scl.read();
}

/// Expect `expected` from one transaction; on any other result record it.
fn expect(result: *Result, comptime stage: []const u8, outcome: anytype, comptime expected: anyerror) bool {
    if (outcome) |_| {
        result.stage = stage;
        result.seen = "success";
        capture(result);
        return false;
    } else |err| {
        if (err == expected) {
            if (expected == error.NoAcknowledge) result.nacks += 1;
            return true;
        }
        result.stage = stage;
        result.seen = @errorName(err);
        capture(result);
        return false;
    }
}

fn expect_nack(result: *Result, comptime stage: []const u8, outcome: anytype) bool {
    return expect(result, stage, outcome, error.NoAcknowledge);
}

fn fail(result: *Result, stage: []const u8, seen: []const u8) bool {
    result.stage = stage;
    result.seen = seen;
    capture(result);
    return false;
}

fn run_instance(result: *Result, instance: i2c.Instance) bool {
    result.instance = @tagName(instance);
    bus.claim(instance, .{ .frequency = 100_000 }) catch |err| return fail(result, "claim", @errorName(err));
    const passed = run_claimed(result, instance);
    // A failed step may leave the bus in fault: recover once so the lease
    // and controller are released for the checks that follow.
    bus.deinit() catch {
        bus.recover() catch |err| return if (passed) fail(result, "recover", @errorName(err)) else false;
        _ = bus.poll() catch |err| return if (passed) fail(result, "poll", @errorName(err)) else false;
        bus.deinit() catch |err| return if (passed) fail(result, "deinit", @errorName(err)) else false;
    };
    return passed;
}

fn run_claimed(result: *Result, instance: i2c.Instance) bool {
    bus.connect_pins(sda, scl) catch |err| return fail(result, "pins", @errorName(err));
    if (!routed(instance)) return fail(result, "routing", "readback");
    if (!wait_levels(1, 1)) return fail(result, "idle_high", "low");

    const handle = bus.handle();
    var tx = [_]u8{ 0xa5, 0x5a, 0x0f };
    var long: [40]u8 = undefined;
    for (&long, 0..) |*byte, index| byte.* = @truncate(index);
    var rx: [4]u8 = undefined;
    if (!expect_nack(result, "probe", handle.write_blocking(absent, &.{}, timeout))) return false;
    if (!expect_nack(result, "write", handle.write_blocking(absent, &tx, timeout))) return false;
    if (!expect_nack(result, "long_write", handle.write_blocking(absent, &long, timeout))) return false;
    if (!expect_nack(result, "read", handle.read_blocking(absent, &rx, timeout))) return false;
    if (!expect_nack(result, "combined", handle.write_then_read_blocking(absent, tx[0..1], &rx, timeout))) return false;
    // The portable adapters over the same handle.
    var device = hal.drivers.I2C_Device.init(handle, timeout);
    if (!expect_nack(result, "i2c_device", device.i2c_device().write_then_read(absent, tx[0..1], &rx))) return false;
    var datagram = hal.drivers.I2C_DatagramDevice.init(handle, absent, timeout);
    if (!expect(result, "datagram", datagram.datagram_device().write(&tx), error.IoError)) return false;
    // SSD1306 and SH1106 argument-less I2C commands have a control byte,
    // a command byte and an empty argument vector. Require a hardware NACK
    // as well as IoError, which the portable adapter also uses for admission.
    for ([_]u8{ 0xaf, 0xae }) |command| {
        const prior = bus.diagnostics() catch |err| return fail(result, "display_command", @errorName(err));
        if (!expect(result, "display_command", datagram.datagram_device().writev(&.{ &.{0}, &.{command}, &.{} }), error.IoError)) return false;
        const snapshot = bus.diagnostics() catch |err| return fail(result, "display_command", @errorName(err));
        const completion = snapshot.completion orelse return fail(result, "display_command", "missing_completion");
        if (if (prior.completion) |value| value.generation == completion.generation else false) return fail(result, "display_command", "stale_completion");
        if (completion.outcome != .nack) return fail(result, "display_command", @tagName(completion.outcome));
    }
    if (!wait_levels(1, 1)) return fail(result, "nack_idle", "low");

    if (!expect(result, "reserved", handle.write_blocking(@fromBackingInt(@intCast(0x78)), &tx, timeout), error.TargetAddressReserved)) return false;

    // A test-owned GPIO output holds SCL low while the controller runs.
    const saved = scl.get_output_routing();
    scl.put(0);
    scl.connect_peripheral_to_output(.{ .signal = .gpio });
    const held = wait_levels(1, 0);
    const stuck = handle.write_blocking(absent, &tx, timeout);
    capture(result);
    const phase = bus.status() catch .fault;
    result.timeout_path = if (phase == .fault) "stop" else if (result.raw & (i2c.timeout_events) != 0) "event" else "other";
    scl.restore_output_routing(saved);
    scl.put(1);
    if (!held) return fail(result, "scl_hold", "high");
    if (stuck) |_| return fail(result, "stuck", "success") else |err| if (err != error.Timeout) return fail(result, "stuck", @errorName(err));
    if (!wait_levels(1, 1)) return fail(result, "release", "low");
    bus.recover() catch |err| return fail(result, "recover", @errorName(err));
    if (!expect_nack(result, "after", handle.write_blocking(absent, &tx, timeout))) return false;
    return true;
}

pub fn run() Result {
    var result: Result = .{};
    const saved = save_pads();
    defer restore_pads(saved);
    for ([_]i2c.Instance{ .i2c0, .i2c1 }) |instance| {
        if (!run_instance(&result, instance)) return result;
    }
    result.stage = "done";
    result.passed = true;
    return result;
}
