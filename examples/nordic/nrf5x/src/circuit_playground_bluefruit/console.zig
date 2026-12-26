const std = @import("std");
const microzig = @import("microzig");
const cdc = @import("cdc_console");
const nrf = microzig.hal;
const usb = microzig.core.usb;
const bootloader_request = @import("bootloader_request.zig");
const Terminal = @import("terminal.zig").Terminal;

pub const Console = struct {
    device: nrf.usbd.USBD,
    controller: Controller = .init,
    bootloader_watch: bootloader_request.Watch = .{},
    terminal: Terminal = .{},
    /// The configuration that `terminal` belongs to.
    terminal_generation: u32 = 0,
    offered: [240]u8 = undefined,
    /// What `poll` still has to send of `offered`, and the terminal session it is for.
    unsent: struct { start: usize = 0, end: usize = 0, owner: ?Identity = null } = .{},

    /// One configuration and one terminal session within it. A DTR edge starts a new one.
    pub const Identity = cdc.Identity;

    const Controller = usb.DeviceController(.{
        .device_triple = .unspecified,
        .bcd_device = .v1_00,
        .serial = "cpb-example",
        .device_capabilities = nrf.usbd.USBD.device_capabilities,
    }, &.{usb.Configuration(
        .{ .attributes = .{ .self_powered = false }, .max_current_ma = 100 },
        .{ .serial = usb.drivers.CDC{} },
    )});

    pub fn init() Console {
        nrf.clocks.hfxo.start();
        return .{ .device = .init() };
    }

    /// Serve USB. Restarts into the bootloader when the host asks for it by
    /// closing the port at 1200 baud. Also services a watchdog that an earlier image
    /// left running, so call it at least every few seconds.
    pub fn poll(self: *Console) void {
        microzig.board.feed_bootloader_fallback();
        cdc.poll(&self.device, &self.controller);
        self.send_offered();
        const port = self.serial() orelse return;
        const session = port.session();
        const configuration = self.device.get_configuration_generation();
        if (self.bootloader_watch.update(port.line_coding.bit_rate.native(), session.dtr, configuration, session.generation))
            microzig.board.reboot_to_bootloader();
    }

    pub fn serial(self: *Console) ?*usb.drivers.CDC.Runtime {
        return cdc.serial(&self.device, &self.controller);
    }

    /// The current configuration and terminal session, or null without a host. It changes
    /// only in `poll`.
    pub fn identity(self: *Console) ?Identity {
        return cdc.identity(&self.device, &self.controller);
    }

    /// The port, while `owner` is still the current identity.
    pub fn serial_for(self: *Console, owner: Identity) ?*usb.drivers.CDC.Runtime {
        return cdc.serial_for(&self.device, &self.controller, owner);
    }

    /// True once for each terminal that opens the port, as soon as it shows what
    /// is printed. Call regularly.
    pub fn terminal_opened(self: *Console) bool {
        const generation = self.device.get_configuration_generation();
        if (generation != self.terminal_generation) self.terminal = .{};
        self.terminal_generation = generation;
        const port = self.serial() orelse return false;
        const session = port.session();
        return self.terminal.has_opened(session.dtr, session.generation, nrf.time.get_time_since_boot().to_us());
    }

    /// Hand over one line, which `poll` sends without waiting for the host. Returns
    /// false while the host has not taken the line before. Without a host the line
    /// is dropped, and so is the rest of a line whose terminal session has ended.
    pub fn offer(self: *Console, comptime fmt: []const u8, args: anytype) bool {
        if (self.unsent.end != 0) return false;
        const owner = self.identity() orelse return true;
        const line = std.fmt.bufPrint(&self.offered, fmt ++ "\r\n", args) catch
            std.fmt.bufPrint(&self.offered, "Console line too long\r\n", .{}) catch unreachable;
        self.unsent = .{ .end = line.len, .owner = owner };
        return true;
    }

    fn send_offered(self: *Console) void {
        if (self.unsent.end == 0) return;
        const port = self.serial_for(self.unsent.owner.?) orelse {
            self.unsent = .{};
            return;
        };
        self.unsent.start += port.write(self.offered[self.unsent.start..self.unsent.end]);
        if (port.flush() and self.unsent.start == self.unsent.end) self.unsent = .{};
    }

    /// Write one line, polling USB while the host is slow. This can block for
    /// 100 ms without progress. `error.Disconnected` means that the connection,
    /// configuration or terminal session changed, so input read before the call is stale.
    pub fn print(self: *Console, comptime fmt: []const u8, args: anytype) error{Disconnected}!void {
        const owner = self.identity() orelse return error.Disconnected;
        var buffer: [240]u8 = undefined;
        const bytes = std.fmt.bufPrint(&buffer, fmt ++ "\r\n", args) catch "Console line too long\r\n";
        if (!cdc.write_all(&self.device, &self.controller, owner, bytes)) return error.Disconnected;
    }

    /// Repeat a failure so that a terminal opened later still shows it.
    pub fn fail(self: *Console, comptime fmt: []const u8, args: anytype) noreturn {
        var next: u64 = 0;
        while (true) {
            self.poll();
            // Let an offered line end first.
            if (self.serial() == null or self.unsent.end != 0) continue;
            const now = nrf.time.get_time_since_boot().to_us();
            if (now < next) continue;
            next = now + 500_000;
            self.print(fmt, args) catch |err| switch (err) {
                error.Disconnected => continue, // Repeat it to the next connection.
            };
        }
    }
};
