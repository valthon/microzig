//! Independent companion for the wired Pico 2 W guarded XOSC witness.
const std = @import("std");
const m = @import("microzig");
const hal = m.hal;
const usb = hal.usb_serial_jtag;
const report = @import("systimer_usb_report.zig");
const stimulus = hal.gpio.num(4);
const mark = hal.gpio.num(5);

pub const panic = m.panic;
pub const std_options = m.std_options(.{});
pub const microzig_options: m.Options = .{ .hal = .{ .usb_serial_jtag_log_hold_size = 0 } };

comptime {
    _ = m.export_startup();
}

const Phase = enum { idle, check_rise, check_fall, checked, armed, pulse, wait_strobe, delay, wait_mark };
const Status = enum { ok, early, timeout, invalid };

const Witness = struct {
    phase: Phase = .idle,
    id: u64 = 0,
    deadline: u64 = 0,
    pulse_end: u64 = 0,
    strobe: ?u64 = null,
    drive: ?u64 = null,

    fn finish(self: *Witness, status: Status, wake: ?u64) void {
        stimulus.put(0);
        var strobe_buf: [20]u8 = undefined;
        var drive_buf: [20]u8 = undefined;
        var wake_buf: [20]u8 = undefined;
        report.log("xosc", "C6 XOSC id={} strobe_us={s} drive_us={s} wake_us={s} status={s}", .{
            self.id, time_field(self.strobe, &strobe_buf), time_field(self.drive, &drive_buf), time_field(wake, &wake_buf), @tagName(status),
        });
        self.* = .{};
    }

    fn command(self: *Witness, line: []const u8, now: u64) void {
        var parts = std.mem.splitScalar(u8, line, ' ');
        const verb = parts.next().?;
        const id = std.fmt.parseInt(u64, parts.next() orelse return, 10) catch return;
        if (parts.next() != null) return;
        if (std.mem.eql(u8, verb, "xosc-check") and self.phase == .idle and mark.read() == 0) {
            self.* = .{ .id = id, .phase = .check_rise, .deadline = now + 1_000_000 };
            report.log("xosc", "C6 XOSC CHECK_READY id={}", .{id});
        } else if (std.mem.eql(u8, verb, "xosc-arm") and self.phase == .checked and id == self.id and mark.read() == 0) {
            stimulus.put(0);
            self.phase = .armed;
            self.deadline = now + 5_000_000;
            report.log("xosc", "C6 XOSC ARMED id={}", .{id});
        } else if (std.mem.eql(u8, verb, "xosc-pulse") and self.phase == .armed and id == self.id and mark.read() == 0) {
            stimulus.put(1);
            self.pulse_end = timestamp() + 10_000;
            self.phase = .pulse;
        } else if (std.mem.eql(u8, verb, "xosc-disarm") and id != self.id) {
            return;
        } else if (self.phase != .idle) {
            self.finish(.invalid, null);
        }
    }

    fn poll(self: *Witness, now: u64) void {
        if (self.phase == .idle) return;
        if (now >= self.deadline) {
            self.finish(.timeout, null);
            return;
        }
        const high = mark.read() != 0;
        switch (self.phase) {
            .idle, .checked => {},
            .check_rise => if (high) {
                self.phase = .check_fall;
            },
            .check_fall => if (!high) {
                self.phase = .checked;
                self.deadline = now + 1_000_000;
                report.log("xosc", "C6 XOSC PREFLIGHT id={} status=ok", .{self.id});
            },
            .armed => if (high) self.finish(.invalid, null),
            .pulse => {
                if (high) return self.finish(.invalid, null);
                if (now >= self.pulse_end) {
                    stimulus.put(0);
                    self.phase = .wait_strobe;
                }
            },
            .wait_strobe => if (high) {
                self.strobe = now;
                self.deadline = now + 750_000;
                self.phase = .delay;
            },
            .delay => {
                if (!high) return self.finish(.early, now);
                if (now - self.strobe.? >= 500_000) {
                    stimulus.put(1);
                    self.drive = timestamp();
                    self.phase = .wait_mark;
                }
            },
            .wait_mark => if (!high) self.finish(.ok, now),
        }
    }
};

fn time_field(value: ?u64, buffer: *[20]u8) []const u8 {
    return if (value) |n| std.fmt.bufPrint(buffer, "{}", .{n}) catch unreachable else "none";
}

fn timestamp() u64 {
    // ESP32-C6 TRM v1.2 §14.3.1: SYSTIMER derives from the C6 crystal.
    return hal.systimer.unit(0).read_extended() / hal.systimer.ticks_per_us();
}

pub fn main() void {
    stimulus.put(0);
    stimulus.apply(.{ .output_enable = true });
    mark.apply(.{ .input_enable = true, .pull = .down });
    report.log("xosc", "C6 XOSC BOOT", .{});
    var witness: Witness = .{};
    var line: [48]u8 = undefined;
    var len: usize = 0;
    var discard = false;
    while (true) {
        const now = timestamp();
        witness.poll(now);
        if (!usb.rx_fifo_available()) continue;
        const byte = usb.rx_fifo_read();
        if (byte == '\n') {
            if (!discard) witness.command(std.mem.trimEnd(u8, line[0..len], "\r"), now);
            len = 0;
            discard = false;
        } else if (len == line.len) {
            discard = true;
        } else if (!discard) {
            line[len] = byte;
            len += 1;
        }
    }
}
