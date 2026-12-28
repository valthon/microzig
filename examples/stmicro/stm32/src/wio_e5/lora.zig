//! LoRa on the Wio-E5 Development Kit. Prints every packet it receives on the USB serial port at 115200 baud,
//! and sends one when button K1 is pressed. FIT AN ANTENNA FIRST. The power is the lowest there is, and the
//! channel is in the middle of the US band. Elsewhere 915 MHz may not be allowed: see docs/design/sx126x-lora.md.

const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const board = microzig.board;
const sx126x = microzig.drivers.wireless.sx126x;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{ .logFn = board.console_logger.log });

comptime {
    _ = microzig.export_startup();
}

const channel: sx126x.Config = .{
    .frequency_hz = 915_000_000,
    .spreading_factor = .sf7,
    .bandwidth = .khz125,
    .power_dbm = -9,
};

pub fn main() !void {
    const pins = board.init();
    const console = try board.init_console(.{});
    board.console_logger.init(console);

    var radio: board.Radio = .{ .connection = .{} };
    try radio.init(hal.time.clock_device(), channel);
    var button: Button = .{ .pins = pins };
    var count: u32 = 0;
    while (true) {
        exchange(&radio, pins, &button, &count) catch |err| std.log.err("radio: {t}, starting it again", .{err});
        pins.led.high();
        try radio.restart(channel);
    }
}

const Pins = @TypeOf(board.init());

/// Remembers a press until it is asked for.
const Button = struct {
    pins: Pins,
    // A button that is held since before does not count.
    was_down: bool = true,
    pressed: bool = false,
    ignore_until: microzig.drivers.time.Absolute = .from_us(0),

    fn sample(button: *Button) void {
        const now = hal.time.get_time_since_boot();
        const down = button.pins.user_button.read() == 0;
        if (down == button.was_down or !button.ignore_until.is_reached_by(now)) return;
        button.was_down = down;
        button.ignore_until = now.add_duration(.from_ms(50));
        if (down) button.pressed = true;
    }

    fn take_press(button: *Button) bool {
        defer button.pressed = false;
        return button.pressed;
    }
};

/// Receives, and sends a packet for each press of the button, until the radio fails.
fn exchange(radio: *board.Radio, pins: Pins, button: *Button, count: *u32) !noreturn {
    try radio.listen();
    std.log.info("listening on {d} Hz, K1 sends", .{channel.frequency_hz});

    var buffer: [sx126x.buffer_size]u8 = undefined;
    var clock_is_exact = false;
    while (true) {
        // Without the crystal, which takes a while to start, heat or cold can garble the serial port.
        if (!clock_is_exact and hal.rcc.lse_ready()) {
            try hal.rcc.lock_msi_to_lse();
            clock_is_exact = true;
        }
        if (try radio.poll(&buffer)) |event| {
            // Printing a long packet takes up to 90 ms. A packet that comes meanwhile waits in the radio, but the one after it is lost.
            report(event, &buffer, button);
            switch (event) {
                .sent, .timed_out => {
                    pins.led.high();
                    try radio.listen();
                },
                else => {},
            }
        }

        button.sample();
        if (radio.phase != .listening or !button.take_press()) continue;

        // A packet that has just arrived comes out here.
        if (try radio.stop(&buffer)) |event| report(event, &buffer, button);
        count.* += 1;
        var text: [32]u8 = undefined;
        try radio.transmit(std.fmt.bufPrint(&text, "MicroZig {d}", .{count.*}) catch unreachable);
        pins.led.low();
    }
}

/// A payload as text. Printing takes so long that a press could go unseen, so it looks at the button in between.
const Payload = struct {
    bytes: []const u8,
    button: *Button,

    pub fn format(payload: Payload, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (payload.bytes) |*byte| {
            try writer.print("{f}", .{std.ascii.hexEscape(byte[0..1], .lower)});
            payload.button.sample();
        }
    }
};

fn report(event: sx126x.Event, buffer: []const u8, button: *Button) void {
    switch (event) {
        .sent => std.log.info("sent", .{}),
        .timed_out => std.log.warn("the radio gave up sending", .{}),
        .packet => |packet| std.log.info("{d} dBm, SNR {d}/4 dB, {d} bytes: {f}", .{
            packet.signal.rssi_dbm,
            packet.signal.snr_quarter_db,
            packet.length,
            Payload{ .bytes = buffer[0..packet.length], .button = button },
        }),
        .corrupt => |signal| std.log.info("{d} dBm, damaged packet", .{signal.rssi_dbm}),
        .activity => {},
    }
}
