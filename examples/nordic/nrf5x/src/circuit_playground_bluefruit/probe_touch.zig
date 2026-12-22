//! What the touch pads read with and without a finger, and what thresholds they
//! need (docs/design/nrf52840-pwm-audio-touch.md, "Touch").
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const common = @import("circuit_playground");
const touch_pads = common.touch_pads;
const pads = touch_pads.pads;
const TouchStats = common.touch_stats.TouchStats;
const pad_reading = @import("pad_reading.zig");
const Probe = @import("probe.zig").Probe;
const prompt = @import("prompt.zig");

const readings = 64;

/// What every pad does without a finger, to find one that never discharges or that
/// something other than its resistor discharges.
pub fn levels(probe: *Probe) !void {
    // An enabled peripheral takes the pins in its PSEL registers. The bootloader can
    // have left one on.
    const peripherals = microzig.chip.peripherals;
    inline for (.{ "UARTE0", "UARTE1" }) |name| {
        const uart = @field(peripherals, name);
        try probe.print("levels {s} enable=0x{x} txd=0x{x} rts=0x{x} rxd=0x{x} cts=0x{x}", .{
            name, uart.ENABLE.raw, uart.PSEL.TXD.raw, uart.PSEL.RTS.raw, uart.PSEL.RXD.raw, uart.PSEL.CTS.raw,
        });
    }
    try probe.print("levels ppi_chen=0x{x}", .{peripherals.PPI.CHEN.raw});
    for (&peripherals.GPIOTE.CONFIG, 0..) |*config, i| {
        if (config.raw != 0) try probe.print("levels gpiote channel={d} config=0x{x}", .{ i, config.raw });
    }

    try microzig.cpu.dwt_cycle_counter.enable();
    const sensor: touch_pads.Sensor = try .init();
    for (pads) |pad| {
        const pin = pad.pin;
        const port = if (pin.port() == 0) peripherals.P0 else peripherals.P1;
        const found = port.PIN_CNF[pin.index()].raw;
        const out = port.OUT.raw >> pin.index() & 1;
        pin.set_direction(.in);
        pin.set_input_buffer(.connect);
        pin.set_pull(.down);
        probe.sleep_us(1_000);
        const pulled = pin.read();
        pin.set_pull(.up);
        probe.sleep_us(1_000);
        const pulled_up = pin.read();
        const held_fall = measure_fall(probe, pin);
        pin.set_pull(.disabled);
        const fall = measure_fall(probe, pin);
        const low = release(probe, pin, 0);
        const high = release(probe, pin, 1);
        const reading = pad_reading.judge(.{
            .low = low,
            .high = high,
            .pulled_up = pulled_up,
            .fall_ns = if (fall.fell == falls) fall.longest_ns else null,
        });
        try probe.print("levels pad={s} pin=P{d}.{d:0>2} found pin_cnf=0x{x} out={d}, pull_down={d} driven_low 1ms={d} 100ms={d} driven_high 1ms={d} 100ms={d} reading={s}", .{
            pad.name, pin.port(), pin.index(), found, out, pulled, low.after_1ms, low.after_100ms, high.after_1ms, high.after_100ms, @tagName(reading),
        });
        try probe.print("levels pad={s} charged={d} fell={d}/{d} min_ns={d} max_ns={d}, pull_up 1ms={d} charged={d} fell={d}/{d} min_ns={d} max_ns={d}, first_look_ns={d}", .{
            pad.name,           fall.charged,      fall.fell,      falls, fall.shortest_ns(),      fall.longest_ns,
            pulled_up,          held_fall.charged, held_fall.fell, falls, held_fall.shortest_ns(), held_fall.longest_ns,
            first_look_ns(pin),
        });
        // Last, because it leaves the pad as the driver does. No USB until the pad
        // has discharged, for up to a second.
        const measured = sensor.measure(pin, .from_ms(1000)) catch |err| {
            try probe.print("levels pad={s} discharge failed={s}", .{ pad.name, @errorName(err) });
            continue;
        };
        try probe.print("levels pad={s} discharge ticks={d} of 62.5 ns saturated={}", .{ pad.name, measured.ticks, measured.saturated });
    }
}

const falls = 8;
/// Longer than a pad with 1 MΩ takes, and short enough to mask interrupts for.
const longest_fall_ns = 1_000_000;

const Fall = struct {
    /// Whether the pad read high every time just before it was let go.
    charged: u1 = 1,
    /// How often it read low within `longest_fall_ns`, and how long that took.
    fell: u32 = 0,
    lowest_ns: u32 = longest_fall_ns,
    longest_ns: u32 = 0,

    fn shortest_ns(fall: Fall) u32 {
        return if (fall.fell == 0) 0 else fall.lowest_ns;
    }
};

/// How long the charged pad reads high once it is let go. Software reads the pin
/// here, so this shows the fall without GPIOTE.
fn measure_fall(probe: *Probe, pin: hal.gpio.Pin) Fall {
    var fall: Fall = .{};
    for (0..falls) |_| {
        probe.poll();
        pin.put(1);
        pin.set_direction(.out);
        hal.time.sleep_us(10);
        if (pin.read() == 0) fall.charged = 0;
        const ns = time_to_low(pin) orelse continue;
        fall.fell += 1;
        fall.lowest_ns = @min(fall.lowest_ns, ns);
        fall.longest_ns = @max(fall.longest_ns, ns);
    }
    return fall;
}

/// What `time_to_low` returns for a pad that is low from the start: no fall can be
/// told from a faster one below this.
fn first_look_ns(pin: hal.gpio.Pin) u32 {
    pin.put(0);
    pin.set_direction(.out);
    hal.time.sleep_us(10);
    return time_to_low(pin) orelse longest_fall_ns;
}

/// Let go of the pad and wait until it reads low, or null after `longest_fall_ns`.
fn time_to_low(pin: hal.gpio.Pin) ?u32 {
    const cycles = microzig.cpu.dwt_cycle_counter.read;
    // The CPU runs at 64 MHz (PS v1.11, CLOCK).
    const longest = longest_fall_ns / 1_000 * 64;
    // The registers themselves: a load of tens of kΩ takes only a few reads.
    const port = if (pin.port() == 0) microzig.chip.peripherals.P0 else microzig.chip.peripherals.P1;
    const mask = @as(u32, 1) << pin.index();
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const released = cycles();
    port.DIRCLR.write_raw(mask);
    while (true) {
        const level = port.IN.raw & mask;
        const waited = cycles() -% released;
        if (level == 0) return waited * 125 / 8;
        if (waited > longest) return null;
    }
}

/// Drive the pad for a moment, let go of it, and see where it goes.
fn release(probe: *Probe, pin: hal.gpio.Pin, level: u1) pad_reading.Released {
    pin.put(level);
    pin.set_direction(.out);
    hal.time.sleep_us(10);
    pin.set_direction(.in);
    hal.time.sleep_us(1_000);
    const after_1ms = pin.read();
    probe.sleep_us(99_000);
    return .{ .after_1ms = after_1ms, .after_100ms = pin.read() };
}

pub fn counts(probe: *Probe) !void {
    const sensor: touch_pads.Sensor = try .init();
    try prompt.ask(probe, "Take your hands off the board.", .{});
    const rest = measure_all(probe, sensor);
    for (pads, rest) |pad, measured| try report(probe, pad.name, "untouched", measured);

    var smallest_rise: u32 = 0xffff_ffff;
    var largest_spread: u32 = 0;
    var largest_neighbor: u32 = 0;
    var complete = true;
    for (rest) |measured| {
        if (measured.failure == null) largest_spread = @max(largest_spread, measured.stats.spread());
    }
    for (pads, 0..) |pad, touched| {
        // The others can still show what a finger adds.
        if (rest[touched].failure) |err| {
            try probe.print("touch pad={s} left out: {s} untouched", .{ pad.name, @errorName(err) });
            continue;
        }
        try prompt.ask(probe, "Hold one fingertip on {s} and touch no other pad.", .{pad.name});
        const held = measure_all(probe, sensor);
        try report(probe, pad.name, "touched", held[touched]);
        var neighbor: u32 = 0;
        for (pads, held, rest, 0..) |other_pad, other, before, i| {
            if (i == touched or before.failure != null) continue;
            if (other.failure != null) {
                complete = false;
                try report(probe, other_pad.name, "beside a touched pad", other);
            } else {
                neighbor = @max(neighbor, other.stats.highest -| before.stats.mean());
            }
        }
        if (held[touched].failure != null) {
            complete = false;
            continue;
        }
        // It can't rise above the timeout, so it says nothing about the thresholds.
        if (rest[touched].stats.saturated != 0) {
            try probe.print("touch pad={s} left out: it does not discharge untouched", .{pad.name});
            continue;
        }
        const rise = held[touched].stats.lowest -| rest[touched].stats.mean();
        try probe.print("touch pad={s} smallest_rise={d} highest_rise_of_other_pads={d}", .{ pad.name, rise, neighbor });
        smallest_rise = @min(smallest_rise, rise);
        largest_neighbor = @max(largest_neighbor, neighbor);
    }
    if (!complete) return probe.print("touch suggested none: a measurement failed", .{});
    if (smallest_rise == 0xffff_ffff) return probe.print("touch suggested none: no pad discharges", .{});
    const now = touch_pads.thresholds;
    try probe.print("touch smallest_rise={d} largest_untouched_spread={d} largest_rise_of_other_pads={d} thresholds now press={d} release={d}", .{
        smallest_rise, largest_spread, largest_neighbor, now.press_threshold, now.release_threshold,
    });
    if (common.touch_stats.suggest(smallest_rise, @max(largest_spread, largest_neighbor))) |suggested|
        try probe.print("touch suggested press={d} release={d}", .{ suggested.press, suggested.release })
    else
        try probe.print("touch suggested none: a touch does not stand out from untouched pads", .{});
}

/// `stats` holds the readings before the `failure`, if there was one.
const Measured = struct { stats: TouchStats = .{}, failure: ?anyerror = null };

/// Take turns, as an application does. A pad that fails is not read again.
fn measure_all(probe: *Probe, sensor: touch_pads.Sensor) [pads.len]Measured {
    var all: [pads.len]Measured = @splat(.{});
    for (0..readings) |_| {
        for (&all, pads) |*measured, pad| {
            probe.poll();
            if (measured.failure != null) continue;
            const reading = touch_pads.read(sensor, pad.pin) catch |err| {
                measured.failure = err;
                continue;
            };
            measured.stats.add(reading.ticks, reading.saturated);
        }
        probe.poll_for(5_000);
    }
    return all;
}

fn report(probe: *Probe, name: []const u8, state: []const u8, measured: Measured) error{Disconnected}!void {
    const stats = measured.stats;
    if (measured.failure) |err|
        return probe.print("touch pad={s} {s} failed={s} readings={d}", .{ name, state, @errorName(err), stats.readings });
    try probe.print("touch pad={s} {s} mean={d} lowest={d} highest={d} spread={d} saturated={d} readings={d}", .{
        name, state, stats.mean(), stats.lowest, stats.highest, stats.spread(), stats.saturated, stats.readings,
    });
}

/// A pad that something holds high never discharges, and must not be driven low.
pub fn held_high(probe: *Probe) !void {
    const sensor: touch_pads.Sensor = try .init();
    const pin = board.a1;
    // An earlier measurement left the pad driven low. Let go of it before anyone
    // connects it to the supply.
    pin.set_direction(.in);
    pin.set_pull(.disabled);
    pin.set_input_buffer(.connect);
    try prompt.ask(probe, "Connect A1 to a 3.3V pad with a clip lead, and nothing else.", .{});
    if (pin.read() == 0) return probe.print("held_high A1 reads low. Check the lead and run this step again.", .{});
    try measure_held(probe, sensor, "held");
    try probe.print("held_high after the measurement level={d}, expected 1: the pad is an input again", .{pin.read()});
    try prompt.ask(probe, "Remove the clip lead and take your hands off the board.", .{});
    try measure_held(probe, sensor, "released");
}

fn measure_held(probe: *Probe, sensor: touch_pads.Sensor, comptime state: []const u8) error{Disconnected}!void {
    const one = sensor.measure(board.a1, hal.touch.default_timeout) catch |err|
        return probe.print("held_high " ++ state ++ " failed={s}", .{@errorName(err)});
    try probe.print("held_high " ++ state ++ " ticks={d} saturated={}", .{ one.ticks, one.saturated });
}
