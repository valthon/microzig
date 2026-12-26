const std = @import("std");
const microzig = @import("microzig");
pub const options = @import("sd_options");
const usb_console = if (options.usb_console) @import("net/usb_console.zig") else void;
const Queue = @import("net/uart_log_queue.zig").Queue;
const status_log = @import("sd_status_log.zig");
const board = microzig.board;
const hal = microzig.hal;
pub const Host = hal.sdio.Host;
const Card = microzig.drivers.storage.SD_Card(Host);
const tests = @import("sd_test").Suite(@This());
const block_size = microzig.drivers.base.BlockDevice.block_size;
const log = std.log.scoped(.sd_card);

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = console_log,
    .log_scope_levels = &.{
        .{ .scope = .usb_dev, .level = .err },
        .{ .scope = .usb_ctrl, .level = .err },
        .{ .scope = .usb_cdc, .level = .err },
    },
});
comptime {
    _ = microzig.export_startup();
}

pub var host: hal.sdio.Host = undefined;
pub var card: Card = .{ .host = &host };
var usb_logs: Queue = .{};
var usb_logs_owner: if (usb_console != void) usb_console.QueueOwner else struct {} = .{};
const Identity = if (usb_console != void) usb_console.Identity else void;
/// The session that lines logged now belong to.
const LogOwner = union(enum) {
    /// The session open when each line is logged; with none open, the first one it reaches.
    current,
    /// Work started with no session open: the first session its output reaches.
    pending,
    /// Work started for this session: its lines are dropped once the session ends.
    pinned: Identity,
};
var log_owner: LogOwner = .current;
var uart_ready = false;
var clock_ready = false;
var servicing_usb = false;

pub const Outcome = enum { not_run, disabled, passed, failed };
pub const Summary = struct {
    identify: Outcome = .not_run,
    raw_multi: Outcome = if (options.raw_test) .not_run else .disabled,
    raw_unaligned: Outcome = if (options.raw_test) .not_run else .disabled,
    raw_restore: Outcome = if (options.raw_test) .not_run else .disabled,
    fat: Outcome = .not_run,
    route: ?hal.sdio.Route = null,
    ethmac_enabled: bool = false,
    block_addressed: bool = false,
    bus_width: microzig.drivers.base.SD_Host.BusWidth = .one_bit,
    clock_hz: u32 = 0,
    blocks: u64 = 0,
    write_us: u64 = 0,
    read_us: u64 = 0,

    fn print(self: Summary) void {
        if (self.route) |route| {
            const kind = if (!self.block_addressed) "SDSC" else if (self.blocks <= 32 * (1 << 30) / block_size) "SDHC" else "SDXC";
            log.info("Route {t}, ETHMACEN {}, {s}, {} blocks / {} B, {t}, {} Hz", .{
                route, self.ethmac_enabled, kind, self.blocks, self.blocks * block_size, self.bus_width, self.clock_hz,
            });
        } else {
            log.info("Requested route {t}, ETHMACEN {}", .{ host.data_pins, hal.sdio.ethmac_enabled() });
        }
        log.info("Identify {t}, raw multi {t}, raw unaligned {t}, raw restore {t}, FAT {t}", .{
            self.identify, self.raw_multi, self.raw_unaligned, self.raw_restore, self.fat,
        });
        if (options.raw_test and self.blocks >= 2)
            log.info("Raw: 2 x {} B aligned, 1 x {} B unaligned through block {}", .{ block_size, block_size, self.blocks - 1 });
        const bytes: u64 = tests.fat_buffer.len * tests.iterations;
        if (self.fat != .not_run) log.info("FAT test size {} B", .{bytes});
        if (self.write_us != 0) log.info("FAT write + sync {} B/s", .{bytes * 1_000_000 / self.write_us});
        if (self.read_us != 0) log.info("FAT read {} B/s", .{bytes * 1_000_000 / self.read_us});
    }
};

pub fn init() void {
    microzig.cpu.interrupt.disable_interrupts();
    host = .{ .clock = board.init(), .data_pins = @fromBackingInt(@intCast(@backingInt(options.data_pins))) };
    clock_ready = true;
}

pub fn main() void {
    if (usb_console != void) {
        usb_console.init();
        card.poll = .{ .context = &host, .function = service_usb };
        const deadline = host.clock.now_ms() + 15_000;
        while (!usb_console.is_open() and host.clock.now_ms() < deadline) service_usb(&host);
    } else {
        board.uart_setup.apply(.{ .baud_rate = 115200 });
        uart_ready = true;
    }

    var summary: Summary = .{};
    // The workload's diagnostics and its summary are one copy for one session.
    if (usb_console != void)
        log_owner = if (usb_console.is_open()) .{ .pinned = usb_console.identity().? } else .pending;
    tests.run_tests(&summary);
    summary.print();
    log_owner = .current;
    if (usb_console != void) {
        var next_report = host.clock.now_ms() + 5000;
        while (true) {
            service_usb(&host);
            const now = host.clock.now_ms();
            if (now >= next_report) {
                next_report = now + 5000;
                if (usb_console.is_open()) {
                    // Each periodic summary is a whole new copy for the session open now.
                    log_owner = .{ .pinned = usb_console.identity().? };
                    summary.print();
                    log_owner = .current;
                }
            }
        }
    }
}

fn service_usb(_: *anyopaque) void {
    if (servicing_usb) return;
    servicing_usb = true;
    defer servicing_usb = false;
    usb_console.poll(host.clock.now_ms());
    usb_logs_owner.drain(&usb_logs);
    // Work started with no session open belongs to the first session that takes its output.
    if (log_owner == .pending) if (usb_logs_owner.owner) |owner| {
        log_owner = .{ .pinned = owner };
    };
}

/// The session a line logged now belongs to, or null for one that waits for the first
/// open session.
fn line_owner() ?Identity {
    switch (log_owner) {
        .pinned => |owner| return owner,
        .current, .pending => {
            if (!usb_console.is_open()) return null;
            const owner = usb_console.identity().?;
            if (log_owner == .pending) log_owner = .{ .pinned = owner };
            return owner;
        },
    }
}

/// Whether the session `owner` names has ended.
fn ended(owner: ?Identity) bool {
    return owner != null and !Identity.eql(owner, usb_console.identity());
}

/// Stamps lines with the polled clock: TIM2 is not running.
fn console_log(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    // A panic in board.init logs before the clock exists.
    if (!clock_ready or (usb_console == void and !uart_ready)) return;
    var buffer: [256]u8 = undefined;
    const line = std.mem.print(&buffer, "[{} ms] {s} ({s}) " ++ format ++ "\r\n", .{ host.clock.now_ms(), level.asText(), @tagName(scope) } ++ args) catch {
        usb_logs.dropped +%= 1;
        return;
    };
    if (usb_console != void) {
        // A failure report and the summary arrive with no poll between
        // them. Send queued bytes to a host that has the port open rather than drop lines.
        // A line for a session that ends meanwhile is dropped.
        const owner = line_owner();
        const deadline = host.clock.now_ms() + 100;
        while (line.len > usb_logs.bytes.len - usb_logs.len and !servicing_usb and
            usb_console.is_open() and host.clock.now_ms() < deadline)
        {
            service_usb(&host);
            if (ended(owner)) return;
        }
        if (ended(owner)) return;
        if (owner) |session| usb_logs_owner.bind(&usb_logs, session) else usb_logs_owner.sync(&usb_logs);
        usb_logs.enqueue(line);
    } else _ = board.uart_setup.instance.write_blocking(line, .no_deadline) catch {};
}

pub fn identified(summary: *Summary) void {
    summary.route = host.route;
    summary.ethmac_enabled = hal.sdio.ethmac_enabled();
}
pub fn clear_fault() void {
    host.clear_fault();
}
pub fn report_status() void {
    status_log.report(.sd_card, host.flags);
}
