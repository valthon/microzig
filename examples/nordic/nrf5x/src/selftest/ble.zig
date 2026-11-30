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

const Site = struct { address: usize = 0, count: u32 = 0, max_cycles: u32 = 0 };
var sites: [16]Site = @splat(.{});
var dropped_sites: u32 = 0;
var capture_sections = true;

pub const critical_section_timing = struct {
    pub fn cycles() u32 {
        return dwt_cyccnt.raw;
    }

    // The instrumented sites in this image are the foreground Ble.init and
    // Ble.service call sites. Report reads happen after capture stops.
    pub fn record(address: usize, elapsed: u32) void {
        if (!capture_sections) return;
        for (&sites) |*site| {
            if (site.address != 0 and site.address != address) continue;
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
var report: [24 * 1024]u8 = undefined;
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
    if (radio.init(.crystal)) |_| {
        check("init", {});
    } else |err| {
        check("init", err);
        // USBD needs the MPSL crystal, which is unavailable after init failure.
        board.mark(0x10);
        return;
    }

    // nRF52840 PS v1.11, CLOCK LFCLKSTAT.
    const clock = microzig.chip.peripherals.CLOCK.LFCLKSTAT.read();
    append("SELFTEST ble LFCLKSTAT=0x{x}\r\n", .{@as(u32, @bitCast(clock))});
    check("lfclk_crystal", if (clock.STATE == .Running and clock.SRC == .Xtal) {} else error.UnexpectedLfclk);

    usb_device = USBD.init() catch |err| {
        check("usb", err);
        board.mark(0x11);
        return;
    };
    check("usb", {});

    if (radio.enable()) |_| {
        check("enable", {});
        exercise();
    } else |err| {
        check("enable", err);
    }
    finish();
}

fn exercise() void {
    var link: BoundedTransport = .{ .inner = radio.transport() };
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

    h.advertise("MZ-nRF") catch |err| {
        check("advertise", err);
        return;
    };
    check("advertise", {});
    check("accept", await_connection(&h, &link));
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
    }

    if (link.connect_named(&h, "MZ-C6", 6_000)) |_| {
        check("connect_named", {});
        check("provider_draws", exercise_provider(&link));
        check("central_disconnect", h.disconnect());
    } else |err| {
        check("connect_named", err);
    }
    if (h.connection == null) {
        const start = link.inner.now_ms();
        const result = link.connect_named(&h, "MZ-E1-absent", 750);
        append("SELFTEST ble absent_name_elapsed_ms={d}\r\n", .{link.inner.now_ms() - start});
        if (result) |_| {
            check("absent_name", error.UnexpectedConnection);
            check("absent_disconnect", h.disconnect());
        } else |err| {
            check("absent_name", if (err == error.Timeout) {} else err);
        }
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

// connect_named checks its deadline after a receive timeout. Keep that
// behavior for the nominal timeout and abort the self-test on a busy scan
// that still has not yielded a timeout after the extra margin.
const BoundedTransport = struct {
    inner: Transport,
    cutoff: ?u64 = null,

    fn connect_named(self: *BoundedTransport, h: *host.Host, name: []const u8, timeout_ms: u32) host.Error!void {
        self.cutoff = self.inner.now_ms() + timeout_ms + 1_000;
        defer self.cutoff = null;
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
        if (self.cutoff) |cutoff| {
            const remaining = cutoff -| self.inner.now_ms();
            if (remaining == 0) return error.TransportFailed;
            return self.inner.receive(@intCast(@min(remaining, timeout_ms)));
        }
        return self.inner.receive(timeout_ms);
    }

    fn now_ms(ctx: *anyopaque) u64 {
        return context(ctx).inner.now_ms();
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

fn finish() noreturn {
    capture_sections = false;
    capture_entropy = false;
    const stats = radio.low_priority_stats();
    append("SELFTEST ble SWI5_service_max_gap_us={d} samples={d}\r\n", .{ stats.longest_gap_us, stats.handled });
    while (entropy_log.pop()) |event| switch (event) {
        .rand_poll => |size| append("SELFTEST ble rand_poll requested={d}\r\n", .{size}),
        .provider_draw => |draw| append("SELFTEST ble provider_draw requested={d} fill={d}\r\n", .{ draw.requested, draw.available }),
    };
    append("SELFTEST ble entropy max_rand_poll={?d} max_draw_size={d} max_draw_fill={d} dropped={d}\r\n", .{
        entropy_log.max_rand_poll, entropy_log.max_draw_size, entropy_log.max_draw_fill, entropy_log.dropped,
    });
    check("entropy_trace", if (entropy_log.dropped == 0) {} else error.TraceOverflow);
    report_sites();
    append("SELFTEST ble DONE pass={d} fail={d}\r\n", .{ passed, failed });
    board.mark(3);
    serve_report();
}

fn report_sites() void {
    for (sites) |site| {
        if (site.count == 0) continue;
        // Thumb return address, normalized to point inside the calling BL.
        append("SELFTEST ble PRIMASK pc=0x{x} count={d} max_cycles={d}\r\n", .{
            (site.address & ~@as(usize, 1)) - 2, site.count, site.max_cycles,
        });
    }
    // An init failure stops before USB is available. The cleanup call site
    // can therefore never appear in a completed report.
    append("SELFTEST ble PRIMASK Ble.init failed-init cleanup: unmeasured\r\n", .{});
    if (sites[1].count == 0)
        append("SELFTEST ble PRIMASK Ble.service pending timestamp: unmeasured\r\n", .{});
    check("primask_trace", if (dropped_sites == 0 and sites[0].count != 0) {} else error.IncompleteTrace);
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
