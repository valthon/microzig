//! XIAO nRF52840 Sense BLE bring-up and timing report over USB CDC and RTT.
//! Probe CRUMB stage values (after B12D): 0001 init, 0002 USB, 0003 enable,
//! 0004 host init, 0005 advertise, 0006 accept, 0007 peripheral disconnect
//! or stop advertising, 0008 connect, 0009 provider draws, 000A central
//! disconnect, 000B absent scan, 000C absent disconnect, 000D report.
const std = @import("std");
const microzig = @import("microzig");
const console = @import("cdc_console");
const fpu_context = @import("fpu_context.zig");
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
    // Ble.service call sites and the USBD EP0 actions (`usbd_ep0`). Report reads
    // happen after capture stops.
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
const CDC = usb.drivers.CDC;
var usb_device: USBD = undefined;
var usb_started = false;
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
// Keep the complete report available even when no probe is attached during
// the exercise. RTT is usable before MPSL and the USB device are ready.
const report_rtt = microzig.cpu.rtt.RTT(.{
    .up_channels = &.{.{ .name = "Terminal", .buffer_size = report_capacity + 1, .mode = .no_block_skip }},
    .exclusive_access = null, // Only foreground append() writes this channel.
    .linker_section = ".bss",
});
var report_len: usize = 0;
var report_offset: usize = 0;
/// The terminal `report_offset` counts for. Another one starts a fresh copy at byte zero.
var report_owner: ?console.Identity = null;
var passed: u8 = 0;
var failed: u8 = 0;
/// Nordic does not document whether its interrupt handlers use the FPU.
var fpu_canary: fpu_context.Canary = .{};

const Stage = enum(u16) {
    init = 0x01,
    usb = 0x02,
    enable = 0x03,
    host_init = 0x04,
    advertise = 0x05,
    accept = 0x06,
    peripheral_disconnect = 0x07,
    connect = 0x08,
    provider_draws = 0x09,
    central_disconnect = 0x0a,
    absent_scan = 0x0b,
    absent_disconnect = 0x0c,
    report = 0x0d,
};

pub fn init() void {
    demcr.modify_one("trcena", true);
    dwt_cyccnt.write_raw(0);
    dwt_ctrl.modify_one("cyccntena", true);
    reset_reason = board.arm_bootloader_fallback(20_000);
    board.mark(@backingInt(Stage.init));
    nrf.init();
    board.init();
}

fn append(comptime fmt: []const u8, args: anytype) void {
    const line = std.fmt.bufPrint(report[report_len..], fmt, args) catch @panic("BLE self-test report overflow");
    report_len += line.len;
    _ = report_rtt.write(0, line);
    if (usb_started) {
        if (console.serial(&usb_device, &usb_controller)) |cdc| write_report(cdc);
    }
}

fn begin(stage: Stage) void {
    board.mark(@backingInt(stage));
    append("SELFTEST ble stage={s}\r\n", .{@tagName(stage)});
}

// The report owns all unsent bytes. Submit at most one write and flush
// attempt per call so a detached or slow CDC reader cannot stall a step.
fn write_report(cdc: *CDC.Runtime) void {
    if (report_offset < report_len)
        report_offset += cdc.write(report[report_offset..report_len]);
    _ = cdc.flush();
}

fn poll_io() ?*CDC.Runtime {
    radio.service();
    fpu_canary.run();
    if (!usb_started) return null;
    console.poll(&usb_device, &usb_controller);
    const current = console.identity(&usb_device, &usb_controller);
    if (!console.Identity.eql(report_owner, current)) {
        report_owner = current;
        report_offset = 0;
    }
    return console.serial(&usb_device, &usb_controller);
}

fn service_io() void {
    if (poll_io()) |cdc| write_report(cdc);
}

fn await_usb() error{Timeout}!void {
    const deadline = nrf.time.get_time_since_boot().to_us() + 10_000_000;
    while (nrf.time.get_time_since_boot().to_us() < deadline) {
        if (poll_io()) |cdc| {
            write_report(cdc);
            return;
        }
    }
    return error.Timeout;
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
    report_rtt.init();
    begin(.init);
    // nRF52840 PS v1.11, POWER RESETREAS.
    append("SELFTEST ble reset_reason=0x{x}\r\n", .{@as(u32, @bitCast(reset_reason))});
    const radio_init = radio.init(.crystal);
    check("init", radio_init);

    // nRF52840 PS v1.11, CLOCK LFCLKSTAT.
    const clock = microzig.chip.peripherals.CLOCK.LFCLKSTAT.read();
    append("SELFTEST ble LFCLKSTAT=0x{x}\r\n", .{@as(u32, @bitCast(clock))});
    radio_init catch finish();
    check("lfclk_crystal", if (clock.STATE == .Running and clock.SRC == .Xtal) {} else error.UnexpectedLfclk);

    begin(.usb);
    if (USBD.init()) |device| {
        usb_device = device;
        usb_started = true;
        check("usb", await_usb());
    } else |err| {
        check("usb", err);
    }

    begin(.enable);
    if (radio.enable()) |_| {
        check("enable", {});
        exercise();
    } else |err| {
        check("enable", err);
    }
    finish();
}

const host_step_limit_ms = 10_000;

fn exercise() void {
    begin(.host_init);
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

    begin(.advertise);
    link.limit(host_step_limit_ms);
    h.advertise("MZ-nRF") catch |err| {
        check("advertise", err);
        return;
    };
    check("advertise", {});

    begin(.accept);
    link.limit(8_000);
    check("accept", await_connection(&h, &link));

    begin(.peripheral_disconnect);
    if (h.connection == null) {
        link.limit(host_step_limit_ms);
        stop_advertising(&h) catch |err| {
            check("stop_advertising", err);
            return;
        };
        check("stop_advertising", {});
    }
    // The stop command and its drain can both dispatch a racing connection.
    if (h.connection != null) {
        link.limit(host_step_limit_ms);
        h.disconnect() catch |err| {
            check("peripheral_disconnect", err);
            return;
        };
        check("peripheral_disconnect", {});
    }

    begin(.connect);
    if (link.connect_named(&h, "MZ-C6", 6_000, null)) |_| {
        check("connect_named", {});
        begin(.provider_draws);
        const crypto = radio.security_crypto();
        check("provider_aes_vectors", check_provider_aes_vectors(crypto));
        check("provider_draws", exercise_provider_draws(crypto, &link));
        begin(.central_disconnect);
        link.limit(host_step_limit_ms);
        check("central_disconnect", h.disconnect());
    } else |err| {
        check("connect_named", err);
    }
    begin(.absent_scan);
    if (h.connection == null) {
        var scan: AbsentScan = .{ .host = &h };
        const result = link.connect_named(&h, "MZ-E1-absent", AbsentScan.duration_ms, &scan);
        const elapsed = if (scan.started_at) |start| link.inner.now_ms() - start else null;
        append("SELFTEST ble absent_name_elapsed_ms={?d} reports={d} deadline={any}\r\n", .{
            elapsed, scan.reports, scan.deadline_reached,
        });
        if (result) |_| {
            check("absent_name", error.UnexpectedConnection);
            begin(.absent_disconnect);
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
    while (h.connection == null) {
        if (link.inner.now_ms() >= link.cutoff) return error.Timeout;
        h.poll(2) catch |err| if (err != error.Timeout) return err;
    }
}

fn stop_advertising(h: *host.Host) host.Error!void {
    try h.stop_advertising();
    // The nRF transport returns the command reply before queued events.
    try drain_events(h);
}

fn drain_events(h: *host.Host) host.Error!void {
    while (true) {
        h.poll(0) catch |err| switch (err) {
            error.Timeout => return,
            error.InvalidPacket => continue, // The packet was consumed.
            else => return err,
        };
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
        try drain_events(h);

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
        const deadline = self.inner.now_ms() + timeout_ms;
        while (true) {
            // Only the wrapper waits. Even an idle controller must leave time
            // for USB, and the inner reply fast path bypasses MPSL service.
            service_io();
            if (self.inner.now_ms() >= self.cutoff) return error.TransportFailed;
            if (self.inner.receive(0)) |packet| return packet else |err| {
                if (err != error.Timeout) return err;
            }
            const now = self.inner.now_ms();
            // A hard step cutoff must escape even the host's receive-driven
            // deadline and drain loops, which treat Timeout as normal idle.
            if (now >= self.cutoff) return error.TransportFailed;
            if (now >= deadline) break;
        }
        if (self.absent_scan) |scan| {
            // Host.wait judges idle using the clock sample before receive.
            if (scan.scanning() and scan.last_now - scan.started_at.? >= AbsentScan.duration_ms)
                scan.deadline_reached = true;
        }
        return error.Timeout;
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

fn check_provider_aes_vectors(crypto: microzig.drivers.base.SMP_Crypto) error{ CryptoFailed, AesMismatch }!void {
    const c = host.smp.crypto;
    // FIPS-197 Appendix C.1 and Core v6.2 Vol 3 Part H Appendix D.
    const ciphertext = try crypto.encrypt(&c.hex("000102030405060708090a0b0c0d0e0f"), &c.hex("00112233445566778899aabbccddeeff"));
    const hash = try c.ah(crypto, c.hex("ec0234a357c8ad05341010a60a397d9b"), c.hex("708194"));
    const keys = try c.f5(
        crypto,
        c.hex("ec0234a357c8ad05341010a60a397d9b99796b13b4f866f1868d34f373bfa698"),
        c.hex("d5cb8454d177733effffb2ec712baeab"),
        c.hex("a6e8e7cc25a75f6e216583f7ff3dc4cf"),
        c.hex("0056123737bfce"),
        c.hex("00a713702dcfc1"),
    );
    if (!c.equal(ciphertext, c.hex("69c4e0d86a7b0430d8cdb78070b4c55a")) or
        !std.mem.eql(u8, &hash, &c.hex("0dfbaa")) or
        !c.equal(keys.mac, c.hex("2965f176a1084a02fd3f6a20ce636e20")) or
        !c.equal(keys.ltk, c.hex("6986791169d7cd23980522b594750a38")))
        return error.AesMismatch;
}

fn exercise_provider_draws(crypto: microzig.drivers.base.SMP_Crypto, link: *const BoundedTransport) error{ CryptoFailed, Timeout }!void {
    var nonce: [16]u8 = undefined;
    defer std.crypto.secureZero(u8, &nonce);
    try crypto.random(&nonce);
    try crypto.start(.key_pair);
    defer crypto.cancel();
    const deadline = link.inner.now_ms() + 2_000;
    while (link.inner.now_ms() < deadline) {
        service_io();
        if (try crypto.step()) |value| {
            var key = value.key_pair;
            std.crypto.secureZero(u8, &key.private);
            return;
        }
    }
    return error.Timeout;
}

fn finish() noreturn {
    begin(.report);
    capture_sections = false;
    capture_entropy = false;
    const stats = radio.low_priority_stats();
    append("SELFTEST ble SWI5_service_max_gap_us={d} samples={d}\r\n", .{ stats.longest_gap_us, stats.handled });
    while (entropy_log.pop()) |event| {
        service_io();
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
    append("SELFTEST ble fpu_context rounds={d} failures={d}\r\n", .{ fpu_canary.rounds, fpu_canary.failures });
    check("fpu_context", if (fpu_canary.passed()) {} else error.FpuContextChanged);
    report_sites();
    append("SELFTEST ble DONE pass={d} fail={d}\r\n", .{ passed, failed });
    serve_report();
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
    if (dropped_sites != 0) check("primask_trace", error.TraceOverflow);
}

fn serve_report() noreturn {
    var lines: console.Lines = .{};
    var rx: [64]u8 = undefined;
    var repeat_at: ?u64 = null;
    while (true) {
        const cdc = poll_io() orelse continue;
        if (!console.Identity.eql(report_owner, console.Identity.from_key(lines.connection))) {
            lines.sync(console.Identity.key(report_owner));
            repeat_at = null;
        }
        const now = nrf.time.get_time_since_boot().to_us();
        if (repeat_at) |at| {
            if (now >= at) {
                report_offset = 0;
                repeat_at = null;
            }
        }
        if (repeat_at == null) {
            write_report(cdc);
            // CDC reports transmit idle after the final packet and any terminating
            // ZLP complete; flush() only submits queued bytes. A closed terminal takes
            // and drops the report, which is not delivery.
            const session = cdc.session();
            if (report_offset == report_len and session.eligible() and session.tx_idle and
                usb_device.is_connected())
            {
                board.feed_bootloader_fallback();
                repeat_at = now + 2_000_000;
            }
        }
        for (rx[0..cdc.read(&rx)]) |byte| {
            const line = lines.push(byte) orelse continue;
            if (std.mem.eql(u8, std.mem.trim(u8, line, " "), "uf2")) board.reboot_to_bootloader();
        }
    }
}
