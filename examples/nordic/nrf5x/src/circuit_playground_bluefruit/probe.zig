//! What a step of the hardware probe prints with. The results must outlive the USB
//! connection: they go into a log first, and a step that needs nobody goes on
//! without a host.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const common = @import("circuit_playground");
const Console = @import("console.zig").Console;
const Log = @import("probe_log.zig").Log;

/// More than three times what all steps without a person print.
var log: Log(64 * 1024) = .{};

pub const Probe = struct {
    console: Console,
    /// The USB configuration that a step with a person began in. It ends when that
    /// connection does.
    attended: ?u32 = null,
    /// How often a host has configured the device since the start. A reset of the
    /// bus adds one.
    configurations: u32 = 0,
    configured: bool = false,
    /// Lines of which the host took nothing or only a part within the time limit.
    cut_lines: u32 = 0,
    /// Lines that found no connection.
    unsent_lines: u32 = 0,

    pub fn init() Probe {
        return .{ .console = .init() };
    }

    /// Serve USB. Call this at least every few tens of milliseconds: a host gives up
    /// on a device that leaves its requests without an answer, and resets it.
    pub fn poll(self: *Probe) void {
        self.console.poll();
        const configured = self.console.serial() != null;
        if (configured and !self.configured) self.configurations += 1;
        self.configured = configured;
    }

    /// Serve USB for this long, and at least once.
    pub fn poll_for(self: *Probe, us: u64) void {
        const expires = common.deadline(us);
        while (true) {
            self.poll();
            if (expires.is_reached_by(hal.time.get_time_since_boot())) return;
        }
    }

    /// Wait and serve USB meanwhile, except in the last 2 ms, so that the wait ends
    /// on time.
    pub fn sleep_us(self: *Probe, us: u64) void {
        const quiet_us = 2_000;
        const end = hal.time.get_time_since_boot().to_us() + us;
        if (us > quiet_us) self.poll_for(us - quiet_us);
        hal.time.sleep_us(end -| hal.time.get_time_since_boot().to_us());
    }

    /// Keep one line in the log and send it. Ends an attended step that has lost its
    /// connection.
    pub fn print(self: *Probe, comptime fmt: []const u8, args: anytype) error{Disconnected}!void {
        self.record(fmt, args);
        const generation = self.attended orelse return;
        if (self.console.serial() == null or self.console.device.get_configuration_generation() != generation)
            return error.Disconnected;
    }

    /// Keep one line in the log and send it if there is a connection.
    pub fn record(self: *Probe, comptime fmt: []const u8, args: anytype) void {
        var buffer: [240]u8 = undefined;
        const line = format(&buffer, fmt, args);
        log.add(line);
        self.send(line);
    }

    /// Send one line that is no result.
    pub fn show(self: *Probe, comptime fmt: []const u8, args: anytype) void {
        var buffer: [240]u8 = undefined;
        self.send(format(&buffer, fmt, args));
    }

    fn format(buffer: *[240]u8, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(buffer, fmt ++ "\r\n", args) catch "Probe line too long\r\n";
    }

    fn send(self: *Probe, line: []const u8) void {
        switch (self.write(line)) {
            .taken => {},
            .cut => self.cut_lines += 1,
            .disconnected => self.unsent_lines += 1,
        }
    }

    /// Give up after 100 ms in which the host takes nothing.
    fn write(self: *Probe, bytes: []const u8) enum { taken, cut, disconnected } {
        const generation = self.console.device.get_configuration_generation();
        var rest = bytes;
        var expires = common.deadline(100_000);
        while (self.console.device.get_configuration_generation() == generation) {
            const serial = self.console.serial() orelse return .disconnected;
            const accepted = serial.write(rest);
            rest = rest[accepted..];
            if (rest.len == 0 and serial.flush()) return .taken;
            if (accepted != 0) {
                expires = common.deadline(100_000);
            } else if (expires.is_reached_by(hal.time.get_time_since_boot())) {
                // What is buffered follows once the host reads again.
                return if (rest.len == 0) .taken else .cut;
            }
            self.poll();
        }
        return .disconnected;
    }

    /// What the connection has been through, to tell a reset of the bus from a host
    /// that did not read.
    pub fn show_link(self: *Probe) void {
        // The session generation changes at every DTR edge, and starts again with each configuration.
        const edges = if (self.console.serial()) |serial| serial.session().generation else 0;
        self.show("usb configured={d} times since the start, port opened or closed={d} times in this configuration, lines cut={d}, lines without a connection={d}", .{
            self.configurations, edges, self.cut_lines, self.unsent_lines,
        });
        self.show("log bytes={d} overwritten_lines={d}", .{ log.len, log.overwritten });
    }

    /// Send the log again. Ends early if the host stops reading.
    pub fn show_log(self: *Probe) void {
        self.show("=== log of {d} bytes, {d} older lines overwritten", .{ log.len, log.overwritten });
        for (log.parts()) |part| {
            if (self.write(part) == .taken) continue;
            return self.show("=== log cut, press p again", .{});
        }
        self.show("=== end of the log", .{});
    }
};
