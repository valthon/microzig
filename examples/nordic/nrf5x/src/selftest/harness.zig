//! Self-test harness for boards with native USB (XIAO nRF52840 Sense).
//!
//! A self-test runs its cases first, recording each result in a buffer, and
//! then calls `finish`, which brings up USB CDC and repeats the whole report
//! every two seconds, so a host that opens the port late still reads all of
//! it. Lines have the form
//!
//!   SELFTEST <suite> <case>: PASS|FAIL <detail>
//!   SELFTEST <suite> DONE pass=N fail=M
//!
//! Send `uf2` followed by CR or LF to reboot into the UF2 bootloader on
//! boards that provide `reboot_to_bootloader`.
const std = @import("std");
const console = @import("cdc_console");
const microzig = @import("microzig");
const nrf = microzig.hal;
const board = microzig.board;
const usb = microzig.core.usb;
const time = nrf.time;
const USBD = nrf.usbd.USBD;

const root = @import("root");
const report_bytes = if (@hasDecl(root, "selftest_report_bytes")) root.selftest_report_bytes else 4096;
var report_buf: [report_bytes]u8 = undefined;
var report_len: usize = 0;
var pass_count: u32 = 0;
var fail_count: u32 = 0;

pub fn append(comptime fmt: []const u8, args: anytype) void {
    const out = std.fmt.bufPrint(report_buf[report_len..], fmt, args) catch {
        // Keep the report bounded; mark that it was cut.
        const cut = "...report truncated\r\n";
        @memcpy(report_buf[report_buf.len - cut.len ..], cut);
        report_len = report_buf.len;
        return;
    };
    report_len += out.len;
}

const has_fallback = @hasDecl(board, "arm_bootloader_fallback");

pub const fallback_ms = 20_000;
pub var boot_reset_reason: nrf.power.ResetReason = undefined;

/// Root init hook. Start recovery before HAL clock and timebase setup.
pub fn init() void {
    if (has_fallback) boot_reset_reason = board.arm_bootloader_fallback(fallback_ms);
    mark(1);
    nrf.init();
    board.init();
    mark(2);
}

/// Progress marker that survives a reset, for boards that have one.
fn mark(stage: u16) void {
    if (@hasDecl(board, "mark")) board.mark(stage);
}

fn feed() void {
    if (has_fallback) board.feed_bootloader_fallback();
}

/// Records one case. `ok` decides PASS or FAIL; `fmt`/`args` give the detail.
pub fn check(suite: []const u8, case: []const u8, ok: bool, comptime fmt: []const u8, args: anytype) void {
    feed();
    if (ok) pass_count += 1 else fail_count += 1;
    append("SELFTEST {s} {s}: {s} ", .{ suite, case, if (ok) "PASS" else "FAIL" });
    append(fmt ++ "\r\n", args);
}

var usb_device: USBD = undefined;
var usb_controller: usb.DeviceController(.{
    .device_triple = .unspecified,
    .bcd_device = .v1_00,
    .serial = "selftest",
    .device_capabilities = USBD.device_capabilities,
}, &.{usb.Configuration(
    .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100 },
    .{ .serial = usb.drivers.CDC{ .itf_notifi_str = "Selftest CDC", .itf_data_str = "Selftest CDC Data" } },
)}) = .init;

pub fn start_usb() void {
    nrf.clocks.hfxo.start();
    usb_device = .init();
}

pub fn start_terminal() void {
    usb_device = if (microzig.options.hal.ble)
        USBD.init() catch @panic("USB HFCLK unavailable")
    else device: {
        nrf.clocks.hfxo.start();
        break :device .init();
    };
    while (!usb_device.terminal_open()) {
        poll_usb();
        feed();
    }
}

pub fn finish_terminal(suite: []const u8) noreturn {
    append_done(suite);
    serve_terminal({});
}

pub fn stream_terminal(stream: anytype) noreturn {
    serve_terminal(stream);
}

fn serve_terminal(stream: anytype) noreturn {
    var lines: console.Lines = .{};
    var terminal_generation: ?u32 = null;
    var pending: usize = 0;
    var replay_at: u64 = 0;
    while (true) {
        poll_usb();
        // start_terminal already proved enumeration. Keep the report across
        // a closed terminal or USB reconnect.
        feed();
        lines.sync(console.Identity.key(console.identity(&usb_device, &usb_controller)));
        if (console.serial(&usb_device, &usb_controller) == null) {
            lines.clear();
            terminal_generation = null;
            continue;
        }
        if (!usb_device.terminal_open()) {
            lines.clear();
            terminal_generation = null;
            continue;
        }
        const generation = usb_device.get_terminal_generation();
        if (terminal_generation != generation) {
            lines.clear();
            terminal_generation = generation;
            if (@TypeOf(stream) == void) {
                pending = 0;
                replay_at = 0;
            } else {
                stream.reopen();
            }
        }
        const serial = console.serial(&usb_device, &usb_controller) orelse continue;
        if (@TypeOf(stream) == void) {
            const now = time.get_time_since_boot().to_us();
            if (pending == report_len and now >= replay_at) pending = 0;
            if (pending < report_len) {
                pending += serial.write(report_buf[pending..report_len]);
                replay_at = now + 2_000_000;
            }
            _ = serial.flush();
        } else {
            stream.step(serial);
        }
        var rx_buf: [64]u8 = undefined;
        const n = serial.read(&rx_buf);
        for (rx_buf[0..n]) |byte| {
            const line = lines.push(byte) orelse continue;
            if (@TypeOf(stream) != void) stream.command(line);
            if (@hasDecl(board, "reboot_to_bootloader") and std.mem.eql(u8, std.mem.trim(u8, line, " "), "uf2"))
                board.reboot_to_bootloader();
        }
    }
}

pub fn poll_usb() void {
    console.poll(&usb_device, &usb_controller);
}

/// Which terminal `log` lines belong to.
const LogOwner = union(enum) {
    /// Each line goes to the terminal open when it is written.
    each_line,
    /// The next line written with a CDC runtime takes the identity current then.
    pending,
    /// Every line goes to this identity, and is dropped once it is no longer current.
    pinned: console.Identity,
};
var log_owner: LogOwner = .each_line;

/// Keep every later `log` line on the terminal of the first one, so that a report or workload
/// interrupted by a reopen does not continue on the new terminal.
pub fn pin_log() void {
    log_owner = .pending;
}

pub fn log(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const bytes = std.fmt.bufPrint(&buffer, fmt ++ "\r\n", args) catch "Selftest log line too long\r\n";
    poll_usb();
    const current = console.identity(&usb_device, &usb_controller);
    const owner = switch (log_owner) {
        .each_line => current orelse return,
        .pending => blk: {
            const owner = current orelse return;
            log_owner = .{ .pinned = owner };
            break :blk owner;
        },
        .pinned => |owner| owner,
    };
    _ = console.write_all(&usb_device, &usb_controller, owner, bytes);
}

/// Appends the DONE line, then serves the report over USB CDC forever.
pub fn finish(suite: []const u8) noreturn {
    finish_with_rerun(suite, null);
}

/// Bring up USB after the report is complete, recording each startup stage.
pub fn finish_with_rerun(suite: []const u8, comptime rerun: ?fn () anyerror!void) noreturn {
    mark(3);
    append_done(suite);
    mark(4);
    if (!microzig.options.hal.ble) nrf.clocks.hfxo.start();
    mark(5);
    usb_device = if (microzig.options.hal.ble)
        USBD.init() catch @panic("USB HFCLK unavailable")
    else
        .init();
    mark(6);
    serve(suite, true, null, rerun, {});
}

/// Stream live test output over CDC. The stream supplies one nonblocking
/// step per USB service pass and owns any bytes a write has yet to accept.
/// Its `boundary` drops those bytes when the configuration or terminal changes.
pub fn serve_stream(stream: anytype) noreturn {
    mark(4);
    nrf.clocks.hfxo.start();
    mark(5);
    usb_device = .init();
    mark(6);
    serve("", true, null, null, stream);
}

pub fn finish_started(
    suite: []const u8,
    comptime before_uf2: fn () void,
    comptime rerun: fn () anyerror!void,
) noreturn {
    append_done(suite);
    serve(suite, false, before_uf2, rerun, {});
}

fn append_done(suite: []const u8) void {
    append("SELFTEST {s} DONE pass={d} fail={d}\r\n", .{ suite, pass_count, fail_count });
}

fn serve(
    suite: []const u8,
    comptime mark_progress: bool,
    comptime before_uf2: ?fn () void,
    comptime rerun: ?fn () anyerror!void,
    stream: anytype,
) noreturn {
    // The watchdog is fed only while USB is up, so an image that never
    // enumerates falls back to the bootloader.
    var lines: console.Lines = .{};
    var rx_buf: [64]u8 = undefined;
    var last_us: u64 = 0;
    var polled = false;
    var stream_owner: ?console.Identity = null;
    while (true) {
        poll_usb();
        const current = console.identity(&usb_device, &usb_controller);
        lines.sync(console.Identity.key(current));
        if (@TypeOf(stream) != void and !console.Identity.eql(stream_owner, current)) {
            stream.boundary();
            stream_owner = current;
        }
        if (mark_progress and !polled) {
            polled = true;
            mark(7);
        }
        const owner = current orelse continue;
        if (mark_progress) mark(8);
        feed();

        if (@TypeOf(stream) == void) {
            const now_us = time.get_time_since_boot().to_us();
            if (now_us - last_us >= 2_000_000) {
                last_us = now_us;
                // Each copy starts at byte zero, under the identity current when it starts.
                if (!console.write_all(&usb_device, &usb_controller, owner, report_buf[0..report_len]))
                    continue;
            }
        }

        const serial = console.serial_for(&usb_device, &usb_controller, owner) orelse continue;
        if (@TypeOf(stream) != void) stream.step(serial);
        const n = serial.read(&rx_buf);
        for (rx_buf[0..n]) |byte| {
            const line = lines.push(byte) orelse continue;
            const command = std.mem.trim(u8, line, " ");
            if (rerun) |hook| {
                if (std.mem.eql(u8, command, "rerun")) {
                    log_owner = .{ .pinned = owner };
                    defer log_owner = .each_line;
                    hook() catch |err| log("SELFTEST {s} rerun failed: {s}", .{ suite, @errorName(err) });
                    // The rerun polls: the rest of this batch belongs to its terminal only.
                    if (!console.Identity.eql(console.identity(&usb_device, &usb_controller), owner)) break;
                }
            }
            if (@hasDecl(board, "reboot_to_bootloader") and std.mem.eql(u8, command, "uf2")) {
                if (before_uf2) |hook| hook();
                board.reboot_to_bootloader();
            }
        }
    }
}
