//! Host integration fixture: an RCP and a passive receiver share a simulated medium.
const std = @import("std");
const sim = @import("sim.zig");
const ot = @import("openthread");
const Rcp = ot.Rcp;
const frame = @import("microzig").drivers.ieee802154.frame;

extern "c" fn tcflush(std.c.fd_t, c_int) c_int;
extern "c" fn usleep(c_uint) c_int;

const Tty = struct {
    fd: std.c.fd_t,
    pending: []const u8 = &.{},

    fn get(ptr: *anyopaque) *Tty {
        return @ptrCast(@alignCast(ptr));
    }

    fn poll(_: *anyopaque) void {}

    fn send(ptr: *anyopaque, bytes: []const u8) void {
        get(ptr).pending = bytes;
    }

    fn sent(ptr: *anyopaque) bool {
        const self = get(ptr);
        const n = std.c.write(self.fd, self.pending.ptr, self.pending.len);
        if (n > 0) self.pending = self.pending[@intCast(n)..];
        if (n < 0) check_io(n);
        return self.pending.len == 0;
    }

    fn abort(ptr: *anyopaque) void {
        const self = get(ptr);
        self.pending = &.{};
        const tciflush = 0; // Linux asm-generic/termbits-common.h
        while (tcflush(self.fd, tciflush) != 0) {
            if (std.c.errno(-1) != .INTR) @panic("PTY input flush failed");
        }
    }

    fn receive(ptr: *anyopaque, bytes: []u8) usize {
        const n = std.c.read(get(ptr).fd, bytes.ptr, bytes.len);
        if (n < 0) check_io(n);
        return if (n > 0) @intCast(n) else 0;
    }

    fn dtr(_: *anyopaque) bool {
        return true;
    }

    fn zero(_: *anyopaque) u32 {
        return 0;
    }

    const vtable: Rcp.Transport.VTable = .{
        .poll = poll,
        .send = send,
        .sent = sent,
        .abort = abort,
        .receive = receive,
        .dtr = dtr,
        .terminal = zero,
        .session = zero,
    };
};

fn check_io(rc: isize) void {
    switch (std.c.errno(rc)) {
        .AGAIN, .INTR => {},
        else => |err| std.debug.panic("PTY I/O failed: {t}", .{err}),
    }
}

fn entropy(bytes: []u8) error{EntropyUnavailable}!void {
    @memset(bytes, 42);
}

fn aes(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) anyerror!void {
    std.crypto.core.aes.Aes128.initEnc(key.*).encrypt(output, input);
}

fn fatal(cause: ot.FatalCause) noreturn {
    std.debug.panic("simulated RCP stopped: {t}", .{cause});
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedPtyFileDescriptor;
    var transport: Tty = .{ .fd = try std.fmt.parseInt(std.c.fd_t, args[1], 10) };
    var medium = sim.Medium.init(std.heap.page_allocator, 51);
    defer medium.deinit();

    const device = medium.add_radio(.{ .offset_us = 10_000 });
    const listener = medium.add_radio(.{}).radio();
    listener.set_promiscuous(true);
    try listener.enable();
    try listener.receive(15);

    var rcp: Rcp = undefined;
    try rcp.init(.{
        .transport = .{ .context = &transport, .always_open = true, .vtable = &Tty.vtable },
        .radio = device.radio(),
        .sleep_after_receive = sim.SimRadio.sleep_after_receive,
        .transmit_with_poll_response = sim.SimRadio.transmit_with_poll_response,
        .receive_after_exchange = sim.SimRadio.receive_after_exchange,
        .receive_intent_channel = sim.SimRadio.receive_intent_channel,
        .recover_fault_receive = sim.SimRadio.recover_fault_receive,
        .clock = device.clock_device(),
        .entropy = entropy,
        .aes = aes,
        .eui64 = .{ 2, 0, 0, 0, 0, 0, 0, 1 },
        .reset_reason = .power_on,
        .fatal = fatal,
    });
    defer rcp.deinit();
    const start = std.Io.Clock.awake.now(init.io);
    while (true) {
        var control = [_]std.c.pollfd{.{ .fd = 0, .events = 0, .revents = 0 }};
        const ready = std.c.poll(&control, control.len, 0);
        if (ready < 0) check_io(ready);
        if (control[0].revents & std.c.POLL.HUP != 0) break;
        const elapsed = start.durationTo(std.Io.Clock.awake.now(init.io));
        medium.run_until(@intCast(@divTrunc(elapsed.nanoseconds, 1000)));
        rcp.process();
        while (listener.poll()) |event| {
            if (event != .rx) continue;
            const header = try frame.parse(event.rx.bytes);
            const aux = header.security orelse continue;
            const counter = aux.counter orelse continue;
            var line: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&line, "{d}\n", .{counter});
            if (std.c.write(1, text.ptr, text.len) != text.len) return error.AuditWriteFailed;
        }
        _ = usleep(250);
    }
    try medium.audit_security(.{});
}
