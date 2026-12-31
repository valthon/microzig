const inside_cut = @import("kv_inside_cut.zig");
const power_cycle = @import("kv_power_cycle.zig");
const mz = @import("microzig");
const workload = @import("kv_store_reset_workload");
const frame = @import("selftest.zig");
const storage = @import("storage_selftest.zig");
const hal = mz.hal;
const watchdog = hal.watchdog;
const flash = hal.flash;
const Flash = flash.KvFlash;
const p = mz.chip.peripherals;
const page = flash.physical_page_size;

pub const panic = mz.panic;
pub const microzig_options: mz.Options = .{ .hal = .{ .claims = &.{ flash.resources(), watchdog.resources() } } };

comptime {
    mz.export_startup();
}

const key = 0xfe;
const value: u32 = 0x4b56_5052;
const Store = mz.drivers.kv_store.Store(*Flash, u8, .{
    .sector_count = workload.store_sectors,
    .max_value_len = @sizeOf(u32),
});

var cut_cookie: u32 = undefined;
var reset_wait_us: u32 = undefined;

fn write_cut_marker(cookie: u32, check: u32) void {
    p.BURAM.RET[4].REG.write(.{ .RETREG = @fromBackingInt(cookie) });
    asm volatile ("dsb" ::: .{ .memory = true });
    p.BURAM.RET[5].REG.write(.{ .RETREG = @fromBackingInt(check) });
    asm volatile ("dsb" ::: .{ .memory = true });
}

fn mark_cut() void {
    write_cut_marker(cut_cookie, ~cut_cookie);
}

/// The cuts between operations come from the slow watchdog clock. These regions repeat the workload in
/// the same flash with cuts inside its erases and programs.
const inside_regions = [_][]const u8{ "inside_1", "inside_2", "inside_3", "inside_4", "inside_5", "inside_6" };
const Backends = struct { between: Flash, inside: inside_cut.CutFlash(mark_cut) };

const Board = struct {
    pub const WatchdogError = watchdog.Error;
    pub const region_count = 1 + inside_regions.len;
    pub const arm_before_io = false;

    pub fn log(comptime fmt: []const u8, args: anytype) void {
        frame.print(fmt ++ "\r\n", args);
        frame.flush();
    }

    pub fn now_us() u64 {
        return hal.time.get_time_since_boot();
    }

    pub fn seed() error{}!u32 {
        return hal.clocks.cycles();
    }

    pub fn exercise(session: anytype, backends: Backends) !void {
        try session.exercise(Board, backends.between, 0, "xiao_mg24");
        for (inside_regions, 1..) |name, region| try session.exercise(InsideBoard, backends.inside, region, name);
        try inside_cut.summary(log);
        try session.measure(Board, backends.between, 0, "xiao_mg24");
    }

    pub fn arm(delay_us: u32) WatchdogError!void {
        const timing = try watchdog.start(delay_us, hal.clocks.cpu_deadline(10_000));
        reset_wait_us = timing.max_us + watchdog.sync_margin_us;
        mark_cut();
    }

    pub fn wait_for_reset() error{WatchdogDidNotReset}!void {
        hal.time.sleep_us(reset_wait_us);
        watchdog.stop(hal.clocks.cpu_deadline(10_000)) catch {};
        write_cut_marker(0, 0);
        return error.WatchdogDidNotReset;
    }
};

const InsideBoard = struct {
    pub const WatchdogError = error{};
    pub const arm_before_io = true;
    pub const cuts_inside_programs = true;
    pub const log = Board.log;
    pub const now_us = Board.now_us;

    /// `kv_cut_plan.zig` chooses the time instead: it has to fit the operation.
    pub fn arm(_: u32) WatchdogError!void {
        inside_cut.arm();
    }

    pub fn wait_for_reset() error{WatchdogDidNotReset}!void {
        inside_cut.wait_for_reset();
        record_io_failure();
        return error.WatchdogDidNotReset;
    }

    /// The verdict needs the journal, so no watchdog may cut it.
    pub fn record_io_failure() void {
        inside_cut.stop();
        write_cut_marker(0, 0);
    }
};

fn run(results: *frame.Results, power: *power_cycle.Result) !void {
    hal.clocks.enable(.buram);
    const image_crc = workload.mapped_image_crc(flash.main_start, flash.image_end());
    cut_cookie = image_crc ^ 0x4355_5430;
    const reached = @backingInt(p.BURAM.RET[4].REG.read().RETREG) == cut_cookie and
        @backingInt(p.BURAM.RET[5].REG.read().RETREG) == ~cut_cookie;
    write_cut_marker(0, 0);
    const cause = hal.power.reset_cause;
    // RM §§12.3.11, 12.5.16. The XIAO MG24 also reports PIN when power returns.
    const cold = cause & hal.field_mask(&p.EMU.RSTCAUSE, &.{"POR"}) != 0;
    // The board's debug probe resets the chip with SYSREQ, not with the pin.
    const operator = cause & hal.field_mask(&p.EMU.RSTCAUSE, &.{ "PIN", "SYSREQ" }) != 0;
    const cut = watchdog.caused_reset() and reached;
    const boot: workload.Boot = if (cut)
        .cut_watchdog
    else if (cold or operator)
        .pin_or_power_on
    else
        .other;

    const scratch = try Flash.init(storage.scratch, page, storage.budgets);
    const journal = try Flash.init(storage.journal, page, storage.budgets);
    const detached = mz.cpu.peripherals.dcb.DHCSR.read().C_DEBUGEN == 0;
    const action = try power_cycle.consume(scratch, journal, image_crc, cold, detached, power);
    frame.reopen_console();
    inside_cut.examine(cut and action == .continue_workload, Board.log);

    var backend = try Flash.init(storage.store, workload.store_sectors * page, storage.budgets);
    if (action == .verify) {
        var store: Store = .{};
        try store.init(&backend);
        const actual = try store.fetch_as(key, u32);
        if (actual == value) power.* = .pass;
        frame.print("detached power-cycle key: value={?x} raw_reset=0x{x}\r\n", .{ actual, cause });
        return;
    }

    const report = workload.run(Board, journal, .{
        .boot = if (action == .restart) .pin_or_power_on else boot,
        .raw_reset = cause,
        .image_crc = image_crc,
    }, Backends{ .between = backend, .inside = .{ .flash = backend } });
    report.report(Board.log);
    results.check("reset boundaries", report.verdict.failed == 0 and !report.verdict.replayed, "{s}", .{report.verdict.detail()});
    if (report.verdict.failed != 0 or report.verdict.replayed) return;

    prepare_power_cycle(&backend, scratch, image_crc) catch |err| {
        power.* = .fail;
        frame.print("power-cycle setup failed ({s})\r\n", .{@errorName(err)});
        return;
    };
    frame.print("Disconnect the debugger and cycle board power.\r\n", .{});
}

fn prepare_power_cycle(backend: *Flash, scratch: Flash, image_crc: u32) !void {
    var store: Store = .{};
    try store.init(backend);
    try store.store_as(key, value);
    if (try store.fetch_as(key, u32) != value) return error.PowerCycleKeyNotCommitted;
    const marker = power_cycle.token(image_crc);
    try scratch.write(0, &marker);
}

pub fn main() void {
    var results: frame.Results = .{};
    var power: power_cycle.Result = .pending;
    run(&results, &power) catch |err| {
        frame.reopen_console();
        if (power == .fail) {
            frame.print("power-cycle check failed ({s})\r\n", .{@errorName(err)});
        } else {
            results.check("KV reset setup", false, "{s}", .{@errorName(err)});
        }
    };

    var led_results = results;
    if (!power.led_passes(results.failures.passed())) led_results.failures.add("power cycle");
    mz.board.user_led.output(true);
    while (true) {
        const started = hal.time.get_time_since_boot();
        results.report("kv_selftest");
        frame.print("{s}\r\n", .{power.line()});
        frame.flush();
        led_results.signal(started);
    }
}
