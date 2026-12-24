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

    /// The CDC port's close record and terminal session ("Close record" and "CDC ACM
    /// terminal sessions" in docs/design/usb-device.md).
    pub const Port = struct {
        /// `touches` of the CDC runtime's `closes()`: the closes at 1200 baud since the
        /// image started, closes under earlier configurations included. Wraps.
        touches: u32,
        /// The device's configuration generation.
        configuration: u32,
        /// The CDC session generation in that configuration, which changes at every DTR edge.
        session: u32,
    };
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
    seen: ?Seen = null,
    /// The close record's `touches` this watch last acted on. The record starts at zero
    /// with the image, so this does too.
    touches: u32 = 0,

    const Seen = struct { configuration: u32, session: u32 };
    const command = "uf2";

    /// `host.received` arrived in the session `host.port` shows.
    fn update(self: *HostWatch, now_us: u64, host: Host) enum { feed, loader } {
        if (host.port) |port| {
            const last = self.seen;
            self.seen = .{ .configuration = port.configuration, .session = port.session };
            // A line begun in a session that has ended is not this session's command.
            if (last) |seen| {
                if (seen.configuration != port.configuration or seen.session != port.session) self.matched = 0;
            }
            // A touch not acted on yet is a request, whatever closes, reopens or
            // re-enumerations followed it, and one from before the first poll too.
            if (port.touches != self.touches) {
                self.touches = port.touches;
                return .loader;
            }
        }
        for (host.received) |byte| {
            if (byte == '\r' or byte == '\n') {
                if (self.matched == command.len) return .loader;
                self.matched = 0;
            } else if (self.matched) |n| {
                self.matched = if (n < command.len and command[n] == byte) n + 1 else null;
            }
        }
        if (host.received.len != 0 or self.heard_us == null) self.heard_us = now_us;
        return if (now_us - self.heard_us.? <= self.limit_us) .feed else .loader;
    }
};

const testing = std.testing;

fn port_at(touches: u32, configuration: u32, session: u32) Host {
    return .{ .port = .{ .touches = touches, .configuration = configuration, .session = session } };
}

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

test "a close at 1200 baud that detaches asks once, under the next configuration" {
    var watch: HostWatch = .{ .limit_us = 10 };
    // Open at 1200. The close detaches: no runtime, then a new configuration at the
    // default rate whose record holds the touch.
    try testing.expectEqual(.feed, watch.update(0, port_at(0, 1, 1)));
    try testing.expectEqual(.feed, watch.update(0, .{}));
    try testing.expectEqual(.loader, watch.update(0, port_at(1, 2, 0)));
    try testing.expectEqual(.feed, watch.update(0, port_at(1, 2, 0)));
}

test "a close at 1200 baud asks whatever followed it before the next poll" {
    // Open in session 1; the touch closes it (2). Then a reopen at another rate (3), or a
    // reopen and a close at another rate (4).
    for ([_]u32{ 3, 4 }) |session| {
        var watch: HostWatch = .{ .limit_us = 10 };
        try testing.expectEqual(.feed, watch.update(0, port_at(0, 1, 1)));
        try testing.expectEqual(.loader, watch.update(0, port_at(1, 1, session)));
    }
}

test "a close at another rate is no request" {
    var watch: HostWatch = .{ .limit_us = 10 };
    try testing.expectEqual(.feed, watch.update(0, port_at(0, 1, 1)));
    try testing.expectEqual(.feed, watch.update(0, port_at(0, 1, 2)));
}

test "a touch from before the first poll asks, and the count can wrap" {
    var watch: HostWatch = .{ .limit_us = 10 };
    try testing.expectEqual(.loader, watch.update(0, port_at(std.math.maxInt(u32), 1, 2)));
    try testing.expectEqual(.feed, watch.update(0, port_at(std.math.maxInt(u32), 1, 2)));
    try testing.expectEqual(.loader, watch.update(0, port_at(0, 1, 4)));
}

test "a line begun in an ended session is no command" {
    var watch: HostWatch = .{ .limit_us = 10 };
    var host = port_at(0, 1, 1);
    host.received = "uf";
    try testing.expectEqual(.feed, watch.update(0, host));
    host = port_at(0, 1, 3);
    host.received = "2\n";
    try testing.expectEqual(.feed, watch.update(0, host));
    host.received = "uf2\n";
    try testing.expectEqual(.loader, watch.update(0, host));
}

test "the limit ends in the loader, and only received bytes extend it" {
    var watch: HostWatch = .{ .limit_us = 100 };
    try testing.expectEqual(.feed, watch.update(1000, .{}));
    try testing.expectEqual(.feed, watch.update(1100, port_at(0, 1, 1)));
    try testing.expectEqual(.feed, watch.update(1100, .{ .received = "?" }));
    try testing.expectEqual(.feed, watch.update(1200, .{}));
    try testing.expectEqual(.loader, watch.update(1201, port_at(0, 1, 2)));
}
