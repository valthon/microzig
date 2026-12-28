//! Checks the Wio-E5 Development Kit without extra wiring and reports on the USB serial port at
//! 115200 baud. Afterwards it takes one-letter commands, `?` lists them.

const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const peripherals = microzig.chip.peripherals;
const LM75A = microzig.drivers.sensor.LM75A;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = board.console_logger.log });

comptime {
    _ = microzig.export_startup();
}

var console: board.Console = undefined;
var failures: u32 = 0;

fn print(comptime format: []const u8, args: anytype) void {
    var writer = console.writer(&.{});
    writer.print(format ++ "\r\n", args) catch {};
}

fn report(name: []const u8, passed: bool, comptime format: []const u8, args: anytype) void {
    if (!passed) failures += 1;
    print("{s} {s}: " ++ format, .{ if (passed) "PASS" else "FAIL", name } ++ args);
}

pub fn main() !void {
    const pins = board.init();
    // Before the console, whose speed is exact only once the clock is locked. Takes about two seconds,
    // or five without a crystal.
    const clock = measure_clock();
    console = try board.init_console(.{});
    board.console_logger.init(console);

    print("\r\nself_test: start", .{});
    print("reset cause: {any}", .{hal.reset_cause});
    check_chip();
    report_clock(clock);
    check_sensor();
    check_lpuart();
    if (failures == 0) print("self_test: PASS", .{}) else print("self_test: FAIL ({d})", .{failures});

    var next_toggle = hal.time.get_time_since_boot();
    var buttons = [2]u1{ 1, 1 };
    while (true) {
        const now = hal.time.get_time_since_boot();
        if (next_toggle.is_reached_by(now)) {
            pins.led.toggle();
            next_toggle = now.add_duration(.from_ms(500));
        }
        for (&buttons, [2]u1{ pins.user_button.read(), pins.boot_button.read() }, [_][]const u8{ "user", "boot" }) |*last, level, name| {
            if (level != last.*) print("button {s}: {s}", .{ name, if (level == 0) "pressed" else "released" });
            last.* = level;
        }
        const command = console.read() catch |err| {
            print("receive error: {t}", .{err});
            continue;
        } orelse continue;
        run(command);
    }
}

fn run(command: u8) void {
    switch (command) {
        '?' => print("r: software reset, w: hang until the watchdog resets, h: hang for good, p: panic", .{}),
        'r' => {
            print("software reset", .{});
            console.flush() catch {};
            hal.reset();
        },
        'w' => {
            hal.watchdog.enable(1000) catch unreachable;
            print("hanging, the watchdog resets in about a second", .{});
            while (true) {}
        },
        'h' => {
            print("hanging, only the reset pin ends this", .{});
            _ = microzig.interrupt.enter_critical_section();
            while (true) {}
        },
        'p' => @panic("asked to"),
        '\r', '\n' => {},
        else => print("echo 0x{X:0>2}, ? for help", .{command}),
    }
}

fn check_chip() void {
    const id = peripherals.DBGMCU.IDCODER.read();
    // RM0461 37.1.2: the flash size in KB is next to the unique ID.
    const flash_kb = @as(*const volatile u16, @ptrFromInt(0x1FFF75E0)).*;
    report("chip", id.DEV_ID == 0x497 and flash_kb == 256, "device 0x{X}, revision 0x{X}, {d} KB flash", .{
        id.DEV_ID, id.REV_ID, flash_kb,
    });
}

const ClockError = error{ CrystalNotReady, TimerNotStarted, TimerNotCounting, CrystalStopped };
const ClockCheck = struct { crystal_ms: u64, free_ppm: i32, locked_ppm: i32 };

/// Compares the CPU clock with the crystal, before and after it is locked to it.
fn measure_clock() ClockError!ClockCheck {
    const start = hal.time.get_time_since_boot();
    while (!hal.rcc.lse_ready()) {
        if (hal.time.get_time_since_boot().diff(start).to_us() > 5_000_000) return error.CrystalNotReady;
    }
    const crystal_ms = hal.time.get_time_since_boot().diff(start).to_us() / 1000;

    // RM0461 6.4.29: 3 selects the crystal.
    peripherals.RCC.CCIPR.modify(.{ .LPTIM1SEL = 3 });
    hal.rcc.enable_clock(.LPTIM1);
    const timer = peripherals.LPTIM1;
    timer.CR.modify(.{ .ENABLE = 1 });
    // RM0461 26.4.13: the timer is enabled two cycles of the crystal later, and takes ARR only then.
    hal.time.sleep_ms(1);
    timer.ARR.write(.{ .ARR = 0xFFFF });
    // RM0461 26.4.11: the register crosses to the crystal's clock first.
    hal.time.sleep_ms(1);
    if (timer.ISR.read().ARROK == 0) return error.TimerNotStarted;
    timer.CR.modify(.{ .CNTSTRT = 1 });
    const first = crystal_ticks();
    hal.time.sleep_ms(2);
    if (crystal_ticks() == first) return error.TimerNotCounting;

    const free_ppm = try measure_ppm();
    try hal.rcc.lock_msi_to_lse();
    hal.time.sleep_ms(100);
    return .{ .crystal_ms = crystal_ms, .free_ppm = free_ppm, .locked_ppm = try measure_ppm() };
}

fn report_clock(result: ClockError!ClockCheck) void {
    const clock = result catch |err| return report("clock", false, "{t}", .{err});
    // DS13105 Table 63: calibration, temperature and supply add up to about 6 %. The locked
    // 48 MHz range settles at 48.005 MHz.
    report("clock", @abs(clock.free_ppm) < 60_000 and @abs(clock.locked_ppm) < 1_000, "crystal ready after {d} ms, {d} ppm from it, locked {d} ppm", .{
        clock.crystal_ms, clock.free_ppm, clock.locked_ppm,
    });
}

/// Times one second of the crystal with SysTick.
fn measure_ppm() error{CrystalStopped}!i32 {
    try wait_crystal_ticks(1);
    const start = hal.time.get_time_since_boot();
    try wait_crystal_ticks(32_768);
    const elapsed: i64 = @intCast(hal.time.get_time_since_boot().diff(start).to_us());
    return @intCast(elapsed - 1_000_000);
}

fn wait_crystal_ticks(ticks: u16) error{CrystalStopped}!void {
    const start = crystal_ticks();
    const start_time = hal.time.get_time_since_boot();
    while (crystal_ticks() -% start < ticks) {
        if (hal.time.get_time_since_boot().diff(start_time).to_us() > 2_000_000) return error.CrystalStopped;
    }
}

/// RM0461 26.4.14: the counter runs on another clock, so only two equal reads count.
fn crystal_ticks() u16 {
    while (true) {
        const count = peripherals.LPTIM1.CNT.read().CNT;
        if (peripherals.LPTIM1.CNT.read().CNT == count) return count;
    }
}

fn check_sensor() void {
    var i2c = board.init_i2c() catch |err| return report("i2c", false, "{t}", .{err});
    const bus = i2c.i2c_device();
    // The rail and the sensor's first conversion.
    hal.time.sleep_ms(150);

    var found: u32 = 0;
    for (0x08..0x78) |address| {
        // Two bytes, because the sensor may hold the bus after a one-byte read (LM75B datasheet, Table 15).
        var bytes: [2]u8 = undefined;
        _ = bus.read(@fromBackingInt(@as(u7, @intCast(address))), &bytes) catch |err| {
            if (err == error.NoAcknowledge) continue;
            return report("i2c", false, "0x{X}: {t}", .{ address, err });
        };
        print("i2c: device at 0x{X}", .{address});
        found += 1;
    }
    report("i2c", found > 0, "{d} devices", .{found});

    check_lm75(bus) catch |err| report("sensor", false, "{t}", .{err});
}

fn check_lm75(bus: microzig.drivers.base.I2C_Device) !void {
    const sensor = try LM75A.init(bus, 0);
    const before = try sensor.read_limits();
    errdefer sensor.set_limits(before.limit_millidegrees, before.release_millidegrees) catch {};
    try sensor.set_limits(60_500, -10_000);
    const written = try sensor.read_limits();
    try sensor.set_limits(before.limit_millidegrees, before.release_millidegrees);
    report("sensor registers", written.limit_millidegrees == 60_500 and written.release_millidegrees == -10_000, "limits {d} and {d}", .{
        written.limit_millidegrees, written.release_millidegrees,
    });
    const millidegrees = try sensor.read_millidegrees();
    report("sensor", millidegrees > 0 and millidegrees < 50_000, "{d} millidegrees", .{millidegrees});
}

/// Half-duplex mode joins the transmitter and the receiver on the TX pin (RM0461 34.4.11), here
/// PC1 on the header. The manual wants an external pull-up. With nothing connected, the internal one
/// is enough at 9600 baud.
fn check_lpuart() void {
    _ = (hal.pins.GlobalConfiguration{
        .GPIOC = .{ .PIN1 = .{ .mode = .{ .alternate_function = .{ .afr = .AF8, .o_type = .OpenDrain, .resistor = .PullUp } } } },
    }).apply();
    const uart = hal.uart.Uart(.LPUART1).init(.{ .baud_rate = 9600 }) catch |err|
        return report("lpuart", false, "{t}", .{err});
    const regs = peripherals.LPUART1;
    regs.CR1.modify(.{ .UE = 0 });
    regs.CR3.modify(.{ .HDSEL = 1 });
    regs.CR1.modify(.{ .UE = 1 });
    // The transmitter starts with an idle frame (RM0461 34.4.5), which must not count below.
    hal.time.sleep_ms(3);

    const text = "Wio-E5!";
    const start = hal.time.get_time_since_boot();
    uart.write(text) catch {};
    uart.flush() catch {};
    const elapsed = hal.time.get_time_since_boot().diff(start).to_us();
    var received: [text.len]u8 = @splat(0);
    for (&received) |*byte| byte.* = (uart.read() catch null) orelse 0;
    const expected = 1_000_000 * 10 * text.len / 9600;
    report("lpuart", std.mem.eql(u8, text, &received) and elapsed > expected * 97 / 100 and elapsed < expected * 103 / 100, "received \"{s}\", {d} us for {d}", .{
        received, elapsed, expected,
    });

    // More than the FIFO holds: the loss is reported, then the bytes that fit arrive.
    uart.write("0123456789ABCDEF") catch {};
    uart.flush() catch {};
    const lost = if (uart.read()) |_| false else |err| err == error.Overrun;
    var count: usize = 0;
    while ((uart.read() catch null) != null) count += 1;
    report("lpuart overrun", lost and count >= 8 and count < 16, "reported {}, then {d} bytes", .{ lost, count });
}
