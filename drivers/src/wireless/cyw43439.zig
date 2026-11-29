const std = @import("std");
const assert = std.debug.assert;

const Link = @import("link");
const Bus = @import("cyw43439/bus.zig");
const WiFi = @import("cyw43439/wifi.zig");
pub const JoinOptions = WiFi.JoinOptions;
pub const ApOptions = WiFi.ApOptions;
pub const InitOptions = WiFi.InitOptions;

const log = std.log.scoped(.cyw43);

const Self = @This();

bus: Bus = undefined,
wifi: WiFi = undefined,
mac: [6]u8 = @splat(0),

/// Construct the driver on a powered-up chip. Use restart for recovery.
pub fn init(
    self: *Self,
    spi: Bus.SPI,
    sleep_ms: *const fn (delay: u32) void,
    opt: InitOptions,
) !void {
    self.bus = .{ .spi = spi, .sleep_ms = sleep_ms };
    self.wifi = .{ .bus = &self.bus };
    self.mac = @splat(0);
    try self.bus.init();
    try self.wifi.init(opt);

    self.mac = try self.wifi.read_mac();
}

/// Power-cycle a constructed driver and reuse its bus. Station mode attempts
/// to disassociate first. Restart aborts a running scan before cycling power
/// and resets the role and bus after the cycle succeeds.
pub fn restart(
    self: *Self,
    opt: InitOptions,
    context: *anyopaque,
    power_cycle: *const fn (*anyopaque) anyerror!void,
) !void {
    try self.wifi.restart(opt, &self.mac, context, power_cycle);
}

/// Non blocking join. Returns poller which should be pulled while poll method
/// returns true (has more).
pub fn join(self: *Self, ssid: []const u8, pwd: []const u8, opt: JoinOptions) !WiFi.JoinPoller {
    return try self.wifi.join(ssid, pwd, opt);
}

/// Blocking wifi network join
pub fn join_wait(self: *Self, ssid: []const u8, pwd: []const u8, opt: JoinOptions) !void {
    var poller = try self.join(ssid, pwd, opt);
    try poller.wait(opt.wait_ms);
}

pub fn join_state(self: *Self) WiFi.JoinState {
    return self.wifi.join_state;
}

pub fn is_joined(self: *Self) bool {
    return self.wifi.join_state == .joined;
}

pub fn start_ap(self: *Self, ssid: []const u8, pwd: []const u8, opt: ApOptions) !void {
    try self.wifi.start_ap(ssid, pwd, opt);
}

pub fn stop_ap(self: *Self) !void {
    try self.wifi.stop_ap();
}

/// Non blocking scan. Returns poller.
pub fn scan(self: *Self) !WiFi.ScanPoller {
    return try self.wifi.scan();
}

/// Take the next scan result. Its SSID slice borrows storage from the driver.
pub fn scan_result(self: *Self) ?WiFi.ScanResult {
    return self.wifi.take_scan_result();
}

/// Zero copy receive. This buffer is passed to the chip. Buffer has to be 4
/// bytes aligned and at least 1540 bytes. `head` and `len` defines part of the
/// buffer where is received ethernet packet. If `len` is zero there is no packet.
pub fn recv_zc(ptr: *anyopaque, buffer: []u8) anyerror!Link.RecvResponse {
    const self: *Self = @ptrCast(@alignCast(ptr));
    const head, const len, const next_packet_available = try self.wifi.recv_zc(buffer);
    if (self.wifi.err) |err| return err;
    return .{
        .head = head,
        .len = len,
        .link_state = if (self.is_joined()) .up else .down,
        .next_packet_available = next_packet_available,
    };
}

/// Zero copy send. Buffer has to have 22 bytes of headroom for chip control
/// command. Ethernet packet has to start at byte 22. Buffer has to be 4 bytes
/// aligned.
pub fn send_zc(ptr: *anyopaque, buffer: []u8) Link.Error!void {
    const self: *Self = @ptrCast(@alignCast(ptr));
    if (self.wifi.join_state != .joined) return error.LinkDown;
    if (!self.wifi.has_credit()) return error.OutOfMemory;
    self.wifi.send_zc(buffer) catch |err| {
        log.warn("cyw43 send {}", .{err});
        return error.InternalError;
    };
}

pub fn gpio(self: *Self, pin: u2) Pin {
    assert(pin < 3);
    self.wifi.gpio_enable(pin);
    return .{
        .pin = pin,
        .wifi = &self.wifi,
    };
}

pub const Pin = struct {
    pin: u2,
    wifi: *WiFi,

    pub fn toggle(self: *Pin) void {
        self.wifi.gpio_toggle(self.pin);
    }

    pub fn put(self: *Pin, value: u1) void {
        self.wifi.gpio_put(self.pin, value);
    }
};

pub fn link(self: *Self) Link {
    return .{
        .ptr = self,
        .vtable = .{
            .recv = recv_zc,
            .send = send_zc,
        },
    };
}

// References:
//   https://github.com/embassy-rs/embassy/blob/abb1d8286e2415686150e2e315ca1c380659c3c3/cyw43/src/consts.rs
//   https://github.com/jbentham/picowi/blob/main/lib/picowi_regs.h
//   https://github.com/georgerobotics/cyw43-driver/blob/dd7568229f3bf7a37737b9e1ef250c26efe75b23/src/cyw43_ll.c#L126

const InitFake = struct {
    reads: usize = 0,
    cycles: usize = 0,
    scan: ?WiFi.ScanPoller = null,

    fn spi(self: *InitFake) Bus.SPI {
        return .{
            .ptr = self,
            .vtable = &.{ .read = read, .write = write, .irq_cleared = irq_cleared },
        };
    }

    fn read(ptr: *anyopaque, words: []u32) void {
        const self: *InitFake = @ptrCast(@alignCast(ptr));
        self.reads += 1;
        @memset(words, 0);
    }

    fn write(_: *anyopaque, _: []u32) void {
        unreachable;
    }

    fn irq_cleared(_: *anyopaque) void {}
    fn sleep(_: u32) void {}

    fn cycle(ptr: *anyopaque) !void {
        const self: *InitFake = @ptrCast(@alignCast(ptr));
        self.cycles += 1;
    }

    fn fail_cycle(ptr: *anyopaque) !void {
        try cycle(ptr);
        const self: *InitFake = @ptrCast(@alignCast(ptr));
        try std.testing.expectEqual(.aborted, self.scan.?.state());
        return error.TestPowerCycleFailed;
    }
};

test "Cyw43439.init writes fresh storage before Bus.init" {
    for ([_]bool{ true, false }) |dirty| {
        var fake: InitFake = .{};
        var chip_driver: Self = undefined;
        // Fresh storage can contain bytes that look like a running scan.
        if (dirty) chip_driver.wifi.scan_data.state = .running;
        try std.testing.expectError(error.Cyw43RoTestReadFailed, chip_driver.init(fake.spi(), InitFake.sleep, .{}));
        try std.testing.expectEqualDeep(WiFi{ .bus = &chip_driver.bus }, chip_driver.wifi);
        try std.testing.expectEqual(@as([6]u8, @splat(0)), chip_driver.mac);
    }
}

test "restart aborts the scan before a failed power cycle" {
    var fake: InitFake = .{};
    var chip_driver: Self = .{
        .bus = .{ .spi = fake.spi(), .sleep_ms = InitFake.sleep, .backplane_window = 0 },
        .mac = @splat(0xff),
    };
    chip_driver.wifi = .{
        .bus = &chip_driver.bus,
        .role = .ap_teardown,
        .ap_undo = .{ .ap = true, .bss = true },
        .scan_data = .{ .id = 3, .state = .running },
    };
    var retained: WiFi.ScanPoller = .{ .parent = &chip_driver.wifi };
    fake.scan = retained;
    try std.testing.expectError(error.TestPowerCycleFailed, chip_driver.restart(.{}, &fake, InitFake.fail_cycle));
    try std.testing.expectEqual(1, fake.cycles);
    try std.testing.expectEqual(0, fake.reads);
    try std.testing.expectEqual(.aborted, retained.state());
    try std.testing.expect(!try retained.poll());
    try std.testing.expectEqual(.ap_teardown, chip_driver.wifi.role);
    try std.testing.expect(chip_driver.wifi.ap_undo.ap and chip_driver.wifi.ap_undo.bss);
    try std.testing.expectEqual(3, chip_driver.wifi.scan_data.id);
    try std.testing.expectEqual(0, chip_driver.bus.backplane_window);
    try std.testing.expectEqual(@as([6]u8, @splat(0xff)), chip_driver.mac);
}

test "restart failing in Bus.init leaves the reset state and aborted scan" {
    var fake: InitFake = .{};
    var chip_driver: Self = .{
        .bus = .{ .spi = fake.spi(), .sleep_ms = InitFake.sleep, .backplane_window = 0 },
        .mac = @splat(0xff),
    };
    chip_driver.wifi = .{
        .bus = &chip_driver.bus,
        .role = .access_point,
        .ap_undo = .{ .ap = true, .bss = true },
        .request_id = 5,
        .scan_data = .{ .id = 3, .state = .running },
    };
    try std.testing.expectError(error.Cyw43RoTestReadFailed, chip_driver.restart(.{}, &fake, InitFake.cycle));
    try std.testing.expectEqual(1, fake.cycles);
    try std.testing.expect(fake.reads > 0);
    try std.testing.expectEqualDeep(WiFi{ .bus = &chip_driver.bus, .scan_data = .{ .state = .aborted } }, chip_driver.wifi);
    try std.testing.expectEqual(0xAAAA_AAAA, chip_driver.bus.backplane_window);
    try std.testing.expectEqual(@as([6]u8, @splat(0)), chip_driver.mac);
}
