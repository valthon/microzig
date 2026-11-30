//! XIAO nRF52840 Sense BLE bring-up and timing report over USB CDC.
const std = @import("std");
const microzig = @import("microzig");
const console = @import("cdc_console");
const board = microzig.board;
const nrf = microzig.hal;
const usb = microzig.core.usb;
const ble = nrf.ble;
const host = microzig.drivers.ble.host;
const Transport = microzig.drivers.base.HCI_Transport;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{ .hal = .{ .ble = true } };

comptime {
    microzig.export_startup();
}

// CMSIS core_cm4.h: CoreDebug DEMCR.TRCENA, DWT CTRL.CYCCNTENA and CYCCNT.
const demcr: *volatile microzig.mmio.Mmio(packed struct(u32) {
    low: u24,
    trcena: bool,
    high: u7,
}) = @ptrFromInt(0xe000_edfc);
const dwt_ctrl: *volatile microzig.mmio.Mmio(packed struct(u32) {
    cyccntena: bool,
    rest: u31,
}) = @ptrFromInt(0xe000_1000);
const dwt_cyccnt: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(0xe000_1004);

const Site = struct {
    name: ble.CriticalSectionSite = undefined,
    address: usize = 0,
    count: u32 = 0,
    max_cycles: u32 = 0,
};
var sites: [16]Site = @splat(.{});
var dropped_sites: u32 = 0;
var capture_sections = true;

pub const critical_section_timing = struct {
    pub fn cycles() u32 {
        return dwt_cyccnt.raw;
    }

    // The instrumented sites in this image are the foreground Ble.init and
    // Ble.service call sites. Report reads happen after capture stops.
    pub fn record(name: ble.CriticalSectionSite, address: usize, elapsed: u32) void {
        if (!capture_sections) return;
        for (&sites) |*site| {
            if (site.address != 0 and site.address != address) continue;
            site.name = name;
            site.address = address;
            site.count +|= 1;
            site.max_cycles = @max(site.max_cycles, elapsed);
            return;
        }
        dropped_sites +|= 1;
    }
};

const EntropyLog = struct {
    events: [256]ble.EntropyEvent = undefined,
    head: usize = 0,
    len: usize = 0,
    max_rand_poll: ?usize = null,
    max_draw_size: usize = 0,
    max_draw_fill: u32 = 0,
    dropped: u32 = 0,

    fn push(self: *EntropyLog, event: ble.EntropyEvent) void {
        switch (event) {
            .rand_poll => |size| self.max_rand_poll = @max(self.max_rand_poll orelse 0, size),
            .provider_draw => |draw| {
                self.max_draw_size = @max(self.max_draw_size, draw.requested);
                self.max_draw_fill = @max(self.max_draw_fill, draw.available);
            },
        }
        if (self.len == self.events.len) {
            self.dropped +|= 1;
            return;
        }
        self.events[(self.head + self.len) % self.events.len] = event;
        self.len += 1;
    }

    fn pop(self: *EntropyLog) ?ble.EntropyEvent {
        if (self.len == 0) return null;
        const event = self.events[self.head];
        self.head = (self.head + 1) % self.events.len;
        self.len -= 1;
        return event;
    }
};
var entropy_log: EntropyLog = .{};
var capture_entropy = true;

// The frozen design places both users of the pool in the foreground.
pub fn ble_entropy_observer(event: ble.EntropyEvent) void {
    if (capture_entropy) entropy_log.push(event);
}

const USBD = nrf.usbd.USBD;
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

var radio: ble.Ble = .{};
var reset_reason: nrf.power.ResetReason = undefined;
const report_capacity = 24 * 1024;
var report: [report_capacity]u8 = undefined;
// The failure path may have neither MPSL's crystal nor hal.time. Publish once
// in a buffer large enough for the complete report, even with no probe attached.
const failure_rtt = microzig.cpu.rtt.RTT(.{
    .up_channels = &.{.{ .name = "Terminal", .buffer_size = report_capacity + 1, .mode = .no_block_skip }},
    .exclusive_access = null, // Only finish() uses this channel.
    .linker_section = ".bss",
});
var report_len: usize = 0;
var passed: u8 = 0;
var failed: u8 = 0;

pub fn init() void {
    demcr.modify_one("trcena", true);
    dwt_cyccnt.write_raw(0);
    dwt_ctrl.modify_one("cyccntena", true);
    reset_reason = board.arm_bootloader_fallback(20_000);
    board.mark(1);
    nrf.init();
    board.init();
}

fn append(comptime fmt: []const u8, args: anytype) void {
    const line = std.fmt.bufPrint(report[report_len..], fmt, args) catch @panic("BLE self-test report overflow");
    report_len += line.len;
}

fn check(name: []const u8, result: anyerror!void) void {
    if (result) |_| {
        passed += 1;
        append("SELFTEST ble {s}: PASS\r\n", .{name});
    } else |err| {
        failed += 1;
        append("SELFTEST ble {s}: FAIL {s}\r\n", .{ name, @errorName(err) });
    }
    board.feed_bootloader_fallback();
}

pub fn main() void {
    // nRF52840 PS v1.11, POWER RESETREAS.
    append("SELFTEST ble reset_reason=0x{x}\r\n", .{@as(u32, @bitCast(reset_reason))});
    const radio_init = radio.init(.crystal);
    check("init", radio_init);

    // nRF52840 PS v1.11, CLOCK LFCLKSTAT.
    const clock = microzig.chip.peripherals.CLOCK.LFCLKSTAT.read();
    append("SELFTEST ble LFCLKSTAT=0x{x}\r\n", .{@as(u32, @bitCast(clock))});
    radio_init catch {
        board.mark(0x10);
        finish(false);
    };
    check("lfclk_crystal", if (clock.STATE == .Running and clock.SRC == .Xtal) {} else error.UnexpectedLfclk);

    usb_device = USBD.init() catch |err| {
        check("usb", err);
        board.mark(0x11);
        finish(false);
    };
    check("usb", {});

    if (radio.enable()) |_| {
        check("enable", {});
        exercise();
    } else |err| {
        check("enable", err);
    }
    finish(true);
}

const host_step_limit_ms = 10_000;

fn exercise() void {
    const transport = radio.transport();
    var link: BoundedTransport = .{ .inner = transport, .cutoff = transport.now_ms() + host_step_limit_ms };
    var h = host.Host.init(link.interface());
    h.identity = .{ .random_static = ble.static_address() catch |err| {
        check("identity", err);
        return;
    } };
    h.initialize() catch |err| {
        check("host_init", err);
        return;
    };
    check("host_init", {});

    link.limit(host_step_limit_ms);
    h.advertise("MZ-nRF") catch |err| {
        check("advertise", err);
        return;
    };
    check("advertise", {});
    link.limit(host_step_limit_ms);
    check("accept", await_connection(&h, &link));
    link.limit(host_step_limit_ms);
    if (h.connection != null) {
        h.disconnect() catch |err| {
            check("peripheral_disconnect", err);
            return;
        };
        check("peripheral_disconnect", {});
    } else {
        h.stop_advertising() catch |err| {
            check("stop_advertising", err);
            return;
        };
        check("stop_advertising", {});
    }

    if (link.connect_named(&h, "MZ-C6", 6_000, null)) |_| {
        check("connect_named", {});
        check("provider_draws", exercise_provider(&link));
        link.limit(host_step_limit_ms);
        check("central_disconnect", h.disconnect());
    } else |err| {
        check("connect_named", err);
    }
    if (h.connection == null) {
        var scan: AbsentScan = .{ .host = &h };
        const result = link.connect_named(&h, "MZ-E1-absent", AbsentScan.duration_ms, &scan);
        const elapsed = if (scan.started_at) |start| link.inner.now_ms() - start else null;
        append("SELFTEST ble absent_name_elapsed_ms={?d} reports={d} deadline={any}\r\n", .{
            elapsed, scan.reports, scan.deadline_reached,
        });
        if (result) |_| {
            check("absent_name", error.UnexpectedConnection);
            link.limit(host_step_limit_ms);
            check("absent_disconnect", h.disconnect());
        } else |err| {
            const verdict = if (err == error.Timeout and scan.deadline_reached and h.named_scan == .off)
                if (scan.reports > 0) {} else error.NoAdvertisingTraffic
            else
                err;
            check("absent_name", verdict);
        }
    } else {
        check("absent_name", error.LinkStillConnected);
    }
}

fn await_connection(h: *host.Host, link: *const BoundedTransport) host.Error!void {
    const deadline = link.inner.now_ms() + 8_000;
    while (h.connection == null) {
        if (link.inner.now_ms() >= deadline) return error.Timeout;
        h.poll(2) catch |err| if (err != error.Timeout) return err;
        console.poll(&usb_device, &usb_controller);
    }
}

const AbsentScan = struct {
    const duration_ms = 750;

    host: *const host.Host,
    started_at: ?u64 = null,
    last_now: u64 = 0,
    deadline_reached: bool = false,
    reports: u32 = 0,

    // The host runs the procedure pass only after scan enable succeeds.
    // In particular, command passes can run while named_scan is already on.
    fn scanning(self: *const AbsentScan) bool {
        return !self.host.commanding and self.host.named_scan == .on and self.host.target_name != null;
    }

    fn advertisement(ctx: ?*anyopaque, _: *const host.Advertisement) void {
        const self: *AbsentScan = @ptrCast(@alignCast(ctx.?));
        if (self.scanning()) self.reports +|= 1;
    }
};

// The host judges procedure deadlines after a receive timeout. Keep
// that behavior while capping each self-test step under continuous traffic.
const BoundedTransport = struct {
    inner: Transport,
    cutoff: u64,
    absent_scan: ?*AbsentScan = null,

    fn limit(self: *BoundedTransport, timeout_ms: u32) void {
        self.cutoff = self.inner.now_ms() + timeout_ms;
    }

    fn connect_named(self: *BoundedTransport, h: *host.Host, name: []const u8, timeout_ms: u32, observation: ?*AbsentScan) host.Error!void {
        // The nRF transport puts command replies ahead of queued events.
        // Confirm scan-off and dispatch everything through the host before
        // installing a name filter or counting reports for the next scan.
        self.limit(host_step_limit_ms);
        try h.scan(false); // Core v6.2 Vol 4 Part E §7.8.11 permits disabling an idle scan.
        while (true) {
            h.poll(0) catch |err| switch (err) {
                error.Timeout => break,
                error.InvalidPacket => continue, // The packet was consumed.
                else => return err,
            };
        }

        self.limit(timeout_ms + 1_000);
        self.absent_scan = observation;
        if (observation) |scan| {
            h.on_advertisement = AbsentScan.advertisement;
            h.advertisement_context = scan;
        }
        defer if (observation != null) {
            self.absent_scan = null;
            h.on_advertisement = null;
            h.advertisement_context = null;
        };
        return h.connect_named(name, timeout_ms, .default);
    }

    fn interface(self: *BoundedTransport) Transport {
        return .{ .ptr = self, .vtable = &.{
            .send_command_fn = send_command,
            .send_acl_fn = send_acl,
            .receive_fn = receive,
            .now_ms_fn = now_ms,
        } };
    }

    fn context(ctx: *anyopaque) *BoundedTransport {
        return @ptrCast(@alignCast(ctx));
    }

    fn send_command(ctx: *anyopaque, packet: []const u8) Transport.Error!void {
        return context(ctx).inner.send_command(packet);
    }

    fn send_acl(ctx: *anyopaque, packet: []const u8) Transport.Error!void {
        return context(ctx).inner.send_acl(packet);
    }

    fn receive(ctx: *anyopaque, timeout_ms: u32) Transport.Error!Transport.Packet {
        const self = context(ctx);
        // The inner transport also services MPSL while polling, but its
        // command-reply fast path returns before that poll.
        radio.service();
        const remaining = self.cutoff -| self.inner.now_ms();
        if (remaining == 0) return error.TransportFailed;
        return self.inner.receive(@intCast(@min(remaining, timeout_ms))) catch |err| {
            if (err == error.Timeout) {
                if (self.absent_scan) |scan| {
                    // Host.wait tests its deadline against the clock sample
                    // taken before receive, after receive has returned idle.
                    if (scan.scanning() and scan.last_now - scan.started_at.? >= AbsentScan.duration_ms)
                        scan.deadline_reached = true;
                }
            }
            return err;
        };
    }

    fn now_ms(ctx: *anyopaque) u64 {
        const self = context(ctx);
        const now = self.inner.now_ms();
        if (self.absent_scan) |scan| {
            // The first host clock read in connect_named starts its deadline.
            if (scan.started_at == null) scan.started_at = now;
            scan.last_now = now;
        }
        return now;
    }
};

fn exercise_provider(link: *const BoundedTransport) error{ CryptoFailed, Timeout }!void {
    const crypto = radio.security_crypto();
    var nonce: [16]u8 = undefined;
    defer std.crypto.secureZero(u8, &nonce);
    try crypto.random(&nonce);
    try crypto.start(.key_pair);
    defer crypto.cancel();
    const deadline = link.inner.now_ms() + 2_000;
    while (link.inner.now_ms() < deadline) {
        radio.service();
        console.poll(&usb_device, &usb_controller);
        if (try crypto.step()) |value| {
            var key = value.key_pair;
            std.crypto.secureZero(u8, &key.private);
            return;
        }
    }
    return error.Timeout;
}

fn finish(usb_ready: bool) noreturn {
    capture_sections = false;
    capture_entropy = false;
    const stats = radio.low_priority_stats();
    append("SELFTEST ble SWI5_service_max_gap_us={d} samples={d}\r\n", .{ stats.longest_gap_us, stats.handled });
    while (entropy_log.pop()) |event| {
        radio.service();
        switch (event) {
            .rand_poll => |size| append("SELFTEST ble rand_poll requested={d}\r\n", .{size}),
            .provider_draw => |draw| append("SELFTEST ble provider_draw requested={d} fill={d}\r\n", .{ draw.requested, draw.available }),
        }
    }
    append("SELFTEST ble entropy max_rand_poll={?d} max_draw_size={d} max_draw_fill={d} dropped={d}\r\n", .{
        entropy_log.max_rand_poll, entropy_log.max_draw_size, entropy_log.max_draw_fill, entropy_log.dropped,
    });
    const entropy_result = if (entropy_log.dropped != 0)
        error.TraceOverflow
    else if (entropy_log.max_rand_poll == null)
        error.NoRandPoll
    else if (entropy_log.max_draw_size == 0)
        error.NoProviderDraw
    else {};
    check("entropy_trace", entropy_result);
    report_sites();
    append("SELFTEST ble DONE pass={d} fail={d}\r\n", .{ passed, failed });
    if (usb_ready) {
        board.mark(3);
        serve_report();
    }
    failure_rtt.init();
    _ = failure_rtt.write(0, report[0..report_len]);
    // Leave the report available until the watchdog resets. USB init can fail
    // with MPSL running, so poll service here as in the CDC report loop.
    while (true) radio.service();
}

fn report_sites() void {
    var measured: std.EnumSet(ble.CriticalSectionSite) = .{};
    for (sites) |site| {
        if (site.count == 0) continue;
        measured.insert(site.name);
        // Thumb return address, normalized to point inside the calling BL.
        append("SELFTEST ble PRIMASK site={s} pc=0x{x} count={d} max_cycles={d}\r\n", .{
            @tagName(site.name), (site.address & ~@as(usize, 1)) - 2, site.count, site.max_cycles,
        });
    }
    for (std.enums.values(ble.CriticalSectionSite)) |site| {
        if (!measured.contains(site))
            append("SELFTEST ble PRIMASK site={s} unmeasured\r\n", .{@tagName(site)});
    }
    append("SELFTEST ble PRIMASK MPSL/SDC-internal masking: not instrumented\r\n", .{});
    append("SELFTEST ble PRIMASK direct masking in ble.reset and microzig.hang: not instrumented\r\n", .{});
    append("SELFTEST ble PRIMASK dropped_samples={d}\r\n", .{dropped_sites});
    check("primask_trace", if (dropped_sites != 0) error.TraceOverflow else error.IncompleteTrace);
}

fn serve_report() noreturn {
    var lines: console.Lines = .{};
    var rx: [64]u8 = undefined;
    var offset: usize = 0;
    var repeat_at: u64 = 0;
    while (true) {
        radio.service();
        console.poll(&usb_device, &usb_controller);
        const generation = usb_device.get_configuration_generation();
        if (generation != lines.configuration_generation) {
            lines.sync_configuration(generation);
            offset = 0;
            repeat_at = 0;
        }
        const cdc = console.serial(&usb_device, &usb_controller) orelse continue;
        board.feed_bootloader_fallback();
        const now = nrf.time.get_time_since_boot().to_us();
        if (now >= repeat_at) {
            offset += cdc.write(report[offset..report_len]);
            if (offset == report_len and cdc.flush()) {
                offset = 0;
                repeat_at = now + 2_000_000;
            }
        }
        for (rx[0..cdc.read(&rx)]) |byte| {
            const line = lines.push(byte) orelse continue;
            if (std.mem.eql(u8, std.mem.trim(u8, line, " "), "uf2")) board.reboot_to_bootloader();
        }
    }
}
