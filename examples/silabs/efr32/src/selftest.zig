const std = @import("std");
const mz = @import("microzig");
const clocks = mz.hal.clocks;
const time = mz.hal.time;
const serial = mz.board.usb_serial;
const led = mz.board.user_led;

const reporter = @import("selftest_reporter.zig");
var console: reporter.Console(SerialTransport) = .{ .transport = .{} };
const period_us = 5_000_000;
/// Lines printed while a test has the console's serial port for itself.
var held: [2048]u8 = undefined;
var held_len: usize = 0;
const pulse_us = 100_000;

const SerialTransport = struct {
    cpu_hz: u32 = clocks.rates.cpu,

    pub fn open(self: *SerialTransport, fsrco: bool) serial.Error!void {
        self.cpu_hz = if (fsrco) clocks.fsrco_hz else clocks.rates.cpu;
        if (fsrco)
            try serial.init_fsrco_for_panic(clocks.deadline_at_rate(5000, self.cpu_hz))
        else
            try serial.init(serial.deadline_for(1));
    }

    pub fn write(self: *SerialTransport, bytes: []const u8) serial.Error!void {
        try serial.write(bytes, serial.deadline_for_rate(bytes.len, self.cpu_hz));
    }

    pub fn flush(self: *SerialTransport) serial.Error!void {
        try serial.flush(serial.deadline_for_rate(0, self.cpu_hz));
    }
};

pub fn reopen_console() void {
    console.ready = false;
    console.reopen(false);
    if (!console.ready) return;
    console.write(held[0..held_len]);
    held_len = 0;
}

pub fn flush() void {
    console.flush();
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const line = std.mem.print(&buffer, fmt, args) catch "Self-test detail omitted: ...\r\n";
    if (console.ready) return console.write(line);
    if (line.len > held.len - held_len) return;
    @memcpy(held[held_len..][0..line.len], line);
    held_len += line.len;
}

pub const Results = struct {
    failures: reporter.Failures = .{},

    pub fn check(self: *Results, comptime name: []const u8, pass: bool, comptime fmt: []const u8, args: anytype) void {
        print("{s}: " ++ fmt ++ " {s}\r\n", .{name} ++ args ++ .{if (pass) "ok" else "fail"});
        if (!pass) self.failures.add(name);
    }

    pub fn report(self: *const Results, comptime name: []const u8) void {
        console.report(name, &self.failures);
    }

    /// Call after releasing any peripheral route that owns PA7.
    pub fn signal(self: *const Results, started: u64) void {
        if (self.failures.passed()) {
            for (1..11) |step| {
                sleep_until(started + @as(u64, step) * 500_000);
                led.toggle();
            }
        } else {
            const pulse_started = time.get_time_since_boot();
            for (0..4) |step| {
                sleep_until(pulse_started + @as(u64, step) * pulse_us);
                led.put(step % 2 != 0);
            }
            sleep_until(started + period_us);
        }
    }

    /// Report a captured verdict for readers that attach after the checks run.
    /// Call once the test has released its serial instance.
    pub fn repeat(self: *const Results, comptime name: []const u8) noreturn {
        led.output(true);
        while (true) {
            const started = time.get_time_since_boot();
            self.report(name);
            self.signal(started);
        }
    }
};

fn sleep_until(target: u64) void {
    time.sleep_us(@intCast(target -| time.get_time_since_boot()));
}

/// The caller prepares GPIO and the cycle counter. A panic with the boot
/// console unavailable can use signal_panic without reconfiguring its UART.
pub fn report_panic(comptime name: []const u8, message: []const u8, early: bool) noreturn {
    led.output(true);
    if (early) console.ready = false;
    const hz = if (early) clocks.fsrco_hz else clocks.rates.cpu;
    var detail: [reporter.detail_capacity]u8 = undefined;
    const text = message[0..@min(detail.len, message.len)];
    const marker = if (text.len < message.len) "..." else "";
    for (text, detail[0..text.len]) |byte, *clean|
        clean.* = if (byte == '\r' or byte == '\n') ' ' else byte;
    const context = if (early) "startup: " else "";
    while (true) {
        const started = clocks.cycles();
        console.reopen(early);
        print("panic: {s}{s}\r\n", .{ text, marker });
        console.write_failure(name, context, detail[0..text.len], marker);
        flush();
        panic_pulses(started, hz);
    }
}

pub fn signal_panic() noreturn {
    led.output(true);
    while (true) panic_pulses(clocks.cycles(), clocks.rates.cpu);
}

fn panic_pulses(started: u32, hz: u32) void {
    led.put(false);
    panic_wait(started, clocks.cycle_budget_at_rate(pulse_us, hz).?);
    led.put(true);
    panic_wait(started, clocks.cycle_budget_at_rate(2 * pulse_us, hz).?);
    led.put(false);
    panic_wait(started, clocks.cycle_budget_at_rate(3 * pulse_us, hz).?);
    led.put(true);
    panic_wait(started, clocks.cycle_budget_at_rate(period_us, hz).?);
}

fn panic_wait(started: u32, ticks: u32) void {
    // Also bounded if the DWT counter itself stopped.
    for (0..ticks) |_| {
        if (clocks.cycles() -% started >= ticks) return;
    }
}
