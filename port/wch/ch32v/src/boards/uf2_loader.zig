//! The image's side of the UF2 loader in port/wch/ch32v/uf2_loader: feeding the
//! watchdog the loader started, and the ways back into the loader.
//! docs/design/ch32v203-uf2-loader.md has the contract.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const time = microzig.drivers.time;

const image_offset = 0x2000;

// uf2_loader/policy.h names the requests.
const starts_register = 9;
const request_register = 10;
const request_loader = 0x624c;
const request_image = 0x4170;

pub const Options = struct {
    /// Without a byte from the host for this long, the board returns to the loader.
    host_limit: time.Duration = .from_ms(10 * 60 * 1000),
};

/// What the host sent since the last `Guard.poll`.
pub const Host = struct {
    /// All bytes received on the command channel, normally the CDC port.
    received: []const u8 = "",
    /// The CDC port, or null while the device is not configured.
    port: ?Port = null,

    /// The rate counts as that of the last drop, so poll faster than a host reopens the port.
    pub const Port = struct { bit_rate: u32, dtr_drops: u32 };
};

/// Keeps the image running while the host talks to it. The line `uf2`, closing the
/// port at 1200 baud, or `host_limit` without a byte returns to the loader.
pub fn Guard(comptime options: Options) type {
    comptime {
        if (microzig.config.memory_regions[0].offset != image_offset)
            @compileError("Guard needs a board target linked behind the UF2 loader");
        if (hal.time.selection() == .none)
            @compileError("Guard needs a time base");
        if (options.host_limit.to_us() == 0 or options.host_limit.to_us() > std.time.us_per_hour)
            @compileError("host_limit must be at most one hour, and not zero");
    }
    return struct {
        const Self = @This();

        /// Why the board started. The loader clears the flags at every reset except
        /// one that `continue_after_reset` announced.
        cause: hal.watchdog.ResetCause,
        starts_cleared: bool = false,
        watch: HostWatch = .{ .limit_us = options.host_limit.to_us() },

        pub fn init() Self {
            const cause = hal.watchdog.reset_cause();
            hal.watchdog.clear_reset_cause();
            return .{ .cause = cause };
        }

        /// Call at least every 10 seconds from the main loop, never from an interrupt:
        /// a main loop that hangs must miss the watchdog.
        pub fn poll(self: *Self, host: Host) void {
            switch (self.watch.update(hal.time.get_time_since_boot().to_us(), host)) {
                .loader => reboot_to_loader(),
                .feed => {},
            }
            if (host.received.len != 0 and !self.starts_cleared) {
                self.starts_cleared = if (hal.backup.write(starts_register, 0)) true else |_| false;
            }
            hal.watchdog.iwdg.feed();
        }
    };
}

/// Resets into the loader. If a tamper event has locked the backup registers, the
/// watchdog does it.
pub fn reboot_to_loader() noreturn {
    hal.backup.write(request_register, request_loader) catch {
        _ = microzig.interrupt.enter_critical_section();
        while (true) asm volatile ("nop");
    };
    // CH32FV2x_V3xRM §9.5.4.5
    microzig.chip.peripherals.PFIC.CFGR.write(.{ .KEYCODE = 0xbeef, .RESETSYS = 1 });
    while (true) asm volatile ("nop");
}

/// The next reset starts the image again, even one by the watchdog, and `Guard.cause`
/// tells which it was. Call it right before an intended reset: until then a crash
/// restarts the image too. The loader stops this after four starts without a
/// byte from the host, and `Guard` when `host_limit` ends.
pub fn continue_after_reset() error{TamperLatched}!void {
    try hal.backup.write(request_register, request_image);
}

const HostWatch = struct {
    limit_us: u64,
    heard_us: ?u64 = null,
    /// How much of `command` the current line has matched, or null after a mismatch.
    matched: ?usize = 0,
    seen_drops: ?u32 = null,

    const command = "uf2";

    fn update(self: *HostWatch, now_us: u64, host: Host) enum { feed, loader } {
        for (host.received) |byte| {
            if (byte == '\r' or byte == '\n') {
                if (self.matched == command.len) return .loader;
                self.matched = 0;
            } else if (self.matched) |n| {
                self.matched = if (n < command.len and command[n] == byte) n + 1 else null;
            }
        }
        if (host.port) |port| {
            const seen = self.seen_drops orelse port.dtr_drops;
            self.seen_drops = port.dtr_drops;
            if (port.dtr_drops != seen and port.bit_rate == 1200) return .loader;
        }
        if (host.received.len != 0 or self.heard_us == null) self.heard_us = now_us;
        return if (now_us - self.heard_us.? <= self.limit_us) .feed else .loader;
    }
};

const testing = std.testing;

test "the line uf2 asks for the loader" {
    for ([_][]const []const u8{ &.{"uf2\n"}, &.{"uf2\r\n"}, &.{ "u", "f", "2", "\r" }, &.{"hello\nuf2\n"}, &.{"\nuf2\n"} }) |parts| {
        var watch: HostWatch = .{ .limit_us = 10 };
        for (parts, 1..) |part, i|
            try testing.expectEqual(i == parts.len, watch.update(0, .{ .received = part }) == .loader);
    }
    for ([_][]const u8{ "uf2", "xuf2\n", "uf2x\n", "uf\n", "2\n", "uuf2\n", "UF2\n", "uf2 \n", "\n\n" }) |other| {
        var watch: HostWatch = .{ .limit_us = 10 };
        try testing.expectEqual(.feed, watch.update(0, .{ .received = other }));
    }
}

test "closing the port at 1200 baud asks for the loader" {
    var watch: HostWatch = .{ .limit_us = 10 };
    // Drops from before the first poll do not count.
    try testing.expectEqual(.feed, watch.update(0, .{ .port = .{ .bit_rate = 1200, .dtr_drops = 7 } }));
    try testing.expectEqual(.feed, watch.update(0, .{ .port = .{ .bit_rate = 115_200, .dtr_drops = 8 } }));
    try testing.expectEqual(.feed, watch.update(0, .{ .port = .{ .bit_rate = 1200, .dtr_drops = 8 } }));
    // Nor does losing the configuration.
    try testing.expectEqual(.feed, watch.update(0, .{}));
    try testing.expectEqual(.feed, watch.update(0, .{ .port = .{ .bit_rate = 1200, .dtr_drops = 8 } }));
    try testing.expectEqual(.loader, watch.update(0, .{ .port = .{ .bit_rate = 1200, .dtr_drops = 9 } }));
}

test "the limit ends in the loader, and only received bytes extend it" {
    var watch: HostWatch = .{ .limit_us = 100 };
    try testing.expectEqual(.feed, watch.update(1000, .{}));
    try testing.expectEqual(.feed, watch.update(1100, .{ .port = .{ .bit_rate = 9600, .dtr_drops = 1 } }));
    try testing.expectEqual(.feed, watch.update(1100, .{ .received = "?" }));
    try testing.expectEqual(.feed, watch.update(1200, .{}));
    try testing.expectEqual(.loader, watch.update(1201, .{ .port = .{ .bit_rate = 9600, .dtr_drops = 2 } }));
}
