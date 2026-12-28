//! Host tests of the SX126x driver against a model of the radio. The model checks the rules of
//! docs/design/sx126x-lora.md at each access, and can let any event or failure happen at any of them.

const std = @import("std");
const mdf = @import("../root.zig");
const sx126x = @import("sx126x.zig");

const Config = sx126x.Config;
const Event = sx126x.Event;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const tx_done = 1 << 0;
const rx_done = 1 << 1;
const preamble_detected = 1 << 2;
const header_error = 1 << 5;
const crc_error = 1 << 6;
const cad_done = 1 << 7;
const cad_detected = 1 << 8;
const timeout = 1 << 9;
const reception_bits = rx_done | header_error | crc_error;

const Radio = sx126x.SX126x(struct {
    model: *Model,

    const Connection = @This();
    pub const options: sx126x.Options = .{
        .tcxo_voltage = .v1_7,
        .tcxo_startup = .from_ms(5),
        .regulator = .step_down,
        .lowest_hz = 863_000_000,
        .highest_hz = 928_000_000,
    };
    pub const Error = error{ BusFault, ResetFault };

    pub fn acquire(self: Connection) bool {
        if (self.model.claimed) return false;
        self.model.claimed = true;
        return true;
    }

    pub fn release(self: Connection) void {
        if (self.model.mode != .reset) self.model.violation("release out of reset");
        self.model.claimed = false;
    }

    pub fn transfer(self: Connection, write: []const u8, read: []u8) Error!void {
        const model = self.model;
        try model.step();
        model.transfer(write, read);
        // Also just after a transfer.
        try model.step();
    }

    pub fn is_busy(self: Connection) bool {
        return self.model.is_busy();
    }

    pub fn hold_reset(self: Connection) Error!void {
        const model = self.model;
        if (model.reset_fails > 0) {
            model.reset_fails -= 1;
            return error.ResetFault;
        }
        model.enter_reset();
    }

    pub fn release_reset(self: Connection) Error!void {
        const model = self.model;
        try model.step();
        if (model.mode != .reset) model.violation("reset released without being held");
        model.mode = if (model.starts_asleep) .sleep else .standby;
        model.busy_polls = 3;
        // The calibration of its own fails, since the TCXO has no supply yet.
        model.errors = 1 << 5;
    }

    pub fn select(self: Connection, low: bool) void {
        const model = self.model;
        if (model.mode == .reset) model.violation("chip select in reset");
        if (low) {
            if (model.mode == .sleep and !model.dead) {
                model.mode = .standby;
                model.busy_polls = 3;
            }
            model.woken = true;
        } else if (model.busy_polls > 0) model.woken = false;
    }

    pub fn take_interrupt(self: Connection) bool {
        const model = self.model;
        defer model.line_pending = false;
        return model.line_pending or model.irq & model.line_mask != 0;
    }

    pub fn power_tcxo(self: Connection) Error!void {
        const model = self.model;
        try model.step();
        if (!model.tcxo_mode_set) model.violation("TCXO supply before its voltage");
        model.tcxo_powered = true;
    }

    pub fn set_antenna(self: Connection, antenna: sx126x.Antenna) void {
        const model = self.model;
        if (model.mode == .transmit and antenna != .transmit) model.violation("antenna taken from the amplifier");
        model.antenna = antenna;
    }
});

const Mode = enum(u3) { reset = 0, sleep = 1, standby = 2, frequency_synthesis = 4, receive = 5, transmit = 6, detect = 7 };

/// What happens at one step.
const Incident = union(enum) {
    bus_fault,
    /// From now on the radio is busy.
    stuck,
    /// The next command is answered with this status.
    status: u3,
    /// The radio does the next command, but goes to standby by itself afterwards.
    wrong_mode,
    transmission_ends,
    transmission_times_out,
    packet_ends: struct { payload: []const u8, bad_crc: bool = false, without_crc: bool = false },
    header_is_bad,
    search_ends: bool,
    clock_stops,
    /// An interrupt that does not belong to the operation.
    stray,
};

const Model = struct {
    mode: Mode = .standby,
    claimed: bool = false,
    antenna: sx126x.Antenna = .off,
    busy_polls: u32 = 0,
    dead: bool = false,
    starts_asleep: bool = false,
    /// Chip select was low until the radio was ready.
    woken: bool = false,
    reset_fails: u32 = 0,
    line_pending: bool = false,
    irq: u16 = 0,
    /// The next interrupt shows only at the second look, after the mode has changed.
    slow_interrupts: bool = false,
    /// Whether the operation started last has ended by itself.
    ended: bool = false,
    line_mask: u16 = 0,
    irq_mask: u16 = 0,
    errors: u16 = 0,
    /// Errors that a calibration or configuration raises.
    calibration_errors: u16 = 0,
    command_status: u3 = 0,
    forced_status: ?u3 = null,
    /// The next command or read hides that this one was rejected.
    read_rejected: bool = false,
    forced_standby: bool = false,
    tcxo_mode_set: bool = false,
    tcxo_powered: bool = false,
    calibrated: bool = false,
    registers: [0x1000]u8 = @splat(0),
    buffer: [256]u8 = @splat(0),
    received: struct { length: u8 = 0, offset: u8 = 0 } = .{},
    ramp_polls: u32 = 0,
    fallback: Mode = .standby,
    lora: bool = false,
    frequency: u32 = 0,
    image: [2]u8 = .{ 0, 0 },
    power: [2]u8 = .{ 0, 0 },
    modulation: [4]u8 = @splat(0),
    packet: [6]u8 = @splat(0),
    packet_fresh: bool = false,
    search: [7]u8 = @splat(0),
    transmit_timeout: u24 = 0,
    transmitted: [255]u8 = undefined,
    transmitted_length: usize = 0,
    commands: u32 = 0,

    steps: u32 = 0,
    incident_step: u32 = 0,
    incident: ?Incident = null,

    now_us: u64 = 1000,
    clock_step_us: u64 = 1,
    clock_runs: bool = true,

    violations: u32 = 0,

    fn violation(model: *Model, what: []const u8) void {
        if (model.violations == 0) std.debug.print("rule broken: {s}\n", .{what});
        model.violations += 1;
    }

    fn clock(model: *Model) mdf.base.ClockDevice {
        return .{ .ptr = model, .vtable = &.{ .get_time_since_boot = read_clock } };
    }

    fn read_clock(context: *anyopaque) mdf.time.Absolute {
        const model: *Model = @ptrCast(@alignCast(context));
        if (model.clock_runs) {
            model.now_us += 1;
            model.busy_polls -|= 1;
        }
        return .from_us(model.now_us / model.clock_step_us * model.clock_step_us);
    }

    fn step(model: *Model) error{BusFault}!void {
        model.steps += 1;
        if (model.steps != model.incident_step) return;
        const incident = model.incident orelse return;
        model.incident = null;
        try model.cause(incident);
    }

    fn cause(model: *Model, incident: Incident) error{BusFault}!void {
        switch (incident) {
            .bus_fault => return error.BusFault,
            .stuck => model.dead = true,
            .status => |status| model.forced_status = status,
            .wrong_mode => model.forced_standby = true,
            .transmission_ends => if (model.mode == .transmit) {
                model.raise(tx_done);
                model.ramp_polls = 3;
            },
            .transmission_times_out => if (model.mode == .transmit) {
                model.raise(timeout);
                model.ramp_polls = 3;
            },
            .packet_ends => |packet| if (model.mode == .receive) {
                @memcpy(model.buffer[0..packet.payload.len], packet.payload);
                model.received = .{ .length = @intCast(packet.payload.len) };
                model.registers[0x076B] = if (packet.without_crc) 0 else 0x10;
                model.raise(preamble_detected | rx_done | @as(u16, if (packet.bad_crc) crc_error else 0));
                model.mode = model.fallback;
            },
            .header_is_bad => if (model.mode == .receive) model.raise(preamble_detected | header_error),
            .search_ends => |found| if (model.mode == .detect) {
                model.raise(cad_done | @as(u16, if (found) cad_detected else 0));
                model.mode = .standby;
            },
            .clock_stops => model.clock_runs = false,
            .stray => model.raise(timeout),
        }
    }

    fn raise(model: *Model, bits: u16) void {
        if (bits & (tx_done | rx_done | cad_done | timeout) != 0) model.ended = true;
        model.irq |= bits & model.irq_mask;
        if (model.irq & model.line_mask != 0) model.line_pending = true;
    }

    fn enter_reset(model: *Model) void {
        const old = model.*;
        model.* = .{
            .mode = .reset,
            .command_status = 5,
            .claimed = old.claimed,
            .antenna = old.antenna,
            .dead = false,
            .starts_asleep = old.starts_asleep,
            .calibration_errors = old.calibration_errors,
            .slow_interrupts = old.slow_interrupts,
            .tcxo_powered = old.tcxo_powered,
            .steps = old.steps,
            .incident_step = old.incident_step,
            .incident = old.incident,
            .now_us = old.now_us,
            .clock_step_us = old.clock_step_us,
            .clock_runs = old.clock_runs,
            .violations = old.violations,
            .transmitted = old.transmitted,
            .transmitted_length = old.transmitted_length,
            .commands = old.commands,
        };
        // RM 4.10.55, and bits that the driver has to keep.
        model.registers[0x0911] = 0x12;
        model.registers[0x0912] = 0x12;
        model.registers[0x0736] = 0x09;
        model.registers[0x0889] = 0x01;
        model.registers[0x08D8] = 0xC0;
        model.registers[0x08E7] = 0x18;
    }

    fn is_busy(model: *Model) bool {
        if (model.dead or model.mode == .sleep) return true;
        if (model.busy_polls == 0) return false;
        model.busy_polls -= 1;
        return model.busy_polls > 0;
    }

    fn transfer(model: *Model, write: []const u8, read: []u8) void {
        if (model.mode == .reset) return model.violation("a command to a radio in reset");
        if (model.mode == .sleep or !model.woken) return model.violation("a command to a radio that is not awake");
        @memset(read, 0);
        if (model.dead) return;
        if (model.busy_polls > 0) model.violation("a command to a busy radio");
        // A transmission ends its ramp while the driver asks.
        if (model.ramp_polls > 0) {
            model.ramp_polls -= 1;
            if (model.ramp_polls == 0 and model.mode == .transmit) model.mode = .standby;
        }
        if (write[0] != 0xC0 and model.read_rejected) {
            model.read_rejected = false;
            model.command_status = 0;
        }
        // The interrupts and the RSSI are read without a check: an operation that has ended leaves a status too.
        switch (write[0]) {
            0x13, 0x14, 0x17, 0x1D, 0x1E => if (model.forced_status) |status| {
                model.forced_status = null;
                model.command_status = status;
                model.read_rejected = true;
                @memset(read, 0x55);
                return;
            },
            else => {},
        }
        const status: u8 = @as(u8, @backingInt(if (model.mode == .detect) Mode.receive else model.mode)) << 4 | @as(u8, model.command_status) << 1;
        switch (write[0]) {
            0xC0 => read[0] = status,
            0x12 => {
                const hidden = model.slow_interrupts and model.irq != 0;
                if (hidden) model.slow_interrupts = false;
                answer(read, .{status} ++ big_endian(if (hidden) 0 else model.irq));
            },
            0x13 => answer(read, .{ status, if (model.packet[2] == 0) model.received.length else 0, model.received.offset }),
            // −40 dBm, −5.25 dB, −46 dBm.
            0x14 => answer(read, .{ status, 80, @as(u8, @bitCast(@as(i8, -21))), 93 }),
            0x15 => answer(read, .{ status, 200 }),
            0x17 => answer(read, .{status} ++ big_endian(model.errors)),
            0x1D => answer(read, .{ status, model.registers[address_of(write)] }),
            0x1E => {
                if (model.mode == .receive) model.violation("the buffer read while receiving");
                if (write.len != 3) model.violation("Read_Buffer without its status byte");
                @memcpy(read, model.buffer[write[1]..][0..read.len]);
            },
            else => model.command(write),
        }
    }

    fn answer(read: []u8, bytes: anytype) void {
        const all: [bytes.len]u8 = bytes;
        if (read.len != all.len) std.debug.panic("answer of {d} bytes instead of {d}", .{ read.len, all.len });
        @memcpy(read, &all);
    }

    fn command(model: *Model, bytes: []const u8) void {
        model.commands += 1;
        model.busy_polls = 3;
        const arguments = bytes[1..];
        if (model.forced_status) |status| {
            model.forced_status = null;
            model.command_status = status;
            // Not done.
            return;
        }
        model.command_status = 0;
        const before = model.mode;
        switch (bytes[0]) {
            0x02 => {
                const cleared = std.mem.readInt(u16, arguments[0..2], .big);
                if (model.mode == .receive and model.irq & cleared & reception_bits != 0)
                    model.violation("a reception cleared while the radio receives");
                model.irq &= ~cleared;
            },
            0x07 => if (arguments.len == 2) {
                model.errors = 0;
            },
            0x08 => {
                model.irq_mask = std.mem.readInt(u16, arguments[0..2], .big);
                model.line_mask = std.mem.readInt(u16, arguments[2..4], .big);
            },
            0x0D => {
                const address = address_of(bytes);
                for (arguments[2..], 0..) |byte, i| model.registers[address + i] = byte;
            },
            0x0E => @memcpy(model.buffer[arguments[0]..][0 .. arguments.len - 1], arguments[1..]),
            0x80 => model.mode = .standby,
            0x82 => {
                model.check_start(.receive);
                if (!std.mem.eql(u8, arguments, &.{ 0, 0, 0 })) model.violation("a reception with a timeout");
                model.mode = .receive;
            },
            0x83 => {
                model.check_start(.transmit);
                model.transmit_timeout = std.mem.readInt(u24, arguments[0..3], .big);
                if (model.transmit_timeout == 0) model.violation("a transmission without an end");
                if ((model.registers[0x0889] & 4 != 0) == (model.modulation[1] == 6)) model.violation("ES 2.2.15");
                if (model.registers[0x08E7] != 0x38) model.violation("current limit of the amplifier");
                model.transmitted_length = model.packet[3];
                @memcpy(model.transmitted[0..model.transmitted_length], model.buffer[0..model.transmitted_length]);
                model.mode = .transmit;
            },
            0x84 => {
                if (arguments[0] != 4) model.violation("a sleep that forgets");
                model.mode = .sleep;
                model.busy_polls = 0;
                // A warm sleep keeps the registers but not these.
                model.tcxo_mode_set = false;
                model.registers[0x0911] = 0x12;
                model.registers[0x08D8] = 0xC0;
                model.registers[0x08E7] = 0x18;
            },
            0x86 => model.frequency = std.mem.readInt(u32, arguments[0..4], .big),
            0x88 => model.search = arguments[0..7].*,
            0x89 => {
                if (!model.tcxo_powered or !model.tcxo_mode_set) model.violation("calibration without the TCXO");
                if (model.registers[0x0911] != 0) model.violation("calibration with the wrong capacitor");
                if (arguments[0] != 0x7F) model.violation("a partial calibration");
                model.errors |= model.calibration_errors;
                model.calibrated = true;
            },
            0x8A => {
                if (model.mode != .standby) model.violation("packet type outside standby");
                model.lora = arguments[0] == 1;
            },
            0x8B => {
                model.check_lora();
                model.modulation = arguments[0..4].*;
            },
            0x8C => {
                model.check_lora();
                model.packet = arguments[0..6].*;
                model.packet_fresh = true;
                // The radio may set this itself, so the correction comes after.
                model.registers[0x0736] ^= 4;
            },
            0x8E => model.power = arguments[0..2].*,
            0x8F => if (!std.mem.eql(u8, arguments, &.{ 0, 0 })) model.violation("buffer addresses"),
            0x93 => model.fallback = switch (arguments[0]) {
                0x20 => .standby,
                0x40 => .frequency_synthesis,
                else => unreachable,
            },
            0x95 => {
                if (!std.mem.eql(u8, arguments, &.{ 4, 7, 0, 1 })) model.violation("amplifier settings");
                model.registers[0x08E7] = 0x18;
            },
            0x96 => if (arguments[0] == 1 and model.registers[0x0916] & 1 << 6 == 0) model.violation("converter without clock detection"),
            0x97 => {
                if (!std.mem.eql(u8, arguments, &.{ 1, 0, 1, 0x40 })) model.violation("TCXO settings");
                model.tcxo_mode_set = true;
                model.registers[0x0911] = 0x12;
            },
            0x98 => {
                model.image = arguments[0..2].*;
                model.errors |= model.calibration_errors;
                // RM Table 30. The radio refuses a range around one channel.
                for ([_][2]u8{ .{ 0x6B, 0x6F }, .{ 0x75, 0x81 }, .{ 0xC1, 0xC5 }, .{ 0xD7, 0xDB }, .{ 0xE1, 0xE9 } }) |band| {
                    if (std.mem.eql(u8, &band, &model.image)) break;
                } else {
                    model.command_status = 5;
                    model.errors |= 1 << 4;
                }
            },
            0xC1 => model.mode = .frequency_synthesis,
            0xC5 => {
                model.check_start(.receive);
                model.mode = .detect;
            },
            else => std.debug.panic("unknown command 0x{X}", .{bytes[0]}),
        }
        if (model.forced_standby and model.mode != before and model.mode != .standby) {
            model.forced_standby = false;
            model.mode = .standby;
        }
    }

    fn check_lora(model: *Model) void {
        if (!model.lora) model.violation("a setting before the packet type");
    }

    fn check_start(model: *Model, antenna: sx126x.Antenna) void {
        model.ended = false;
        if (model.antenna != antenna) model.violation("a start with the antenna elsewhere");
        if (model.irq != 0) model.violation("a start with an interrupt latched");
        if (!model.tcxo_powered or !model.tcxo_mode_set or !model.calibrated) model.violation("a start without the TCXO");
        if (model.registers[0x0911] != 0) model.violation("a start with the wrong capacitor");
        if (model.registers[0x08D8] != 0xDE) model.violation("ES 2.2.16");
        if (!model.packet_fresh) model.violation("a start with old packet parameters");
        model.packet_fresh = false;
        if ((model.registers[0x0736] & 4 != 0) == (model.packet[5] == 1)) model.violation("ES 2.2.18");
        if (model.registers[0x0736] & ~@as(u8, 4) != 0x09 or model.registers[0x0889] & ~@as(u8, 4) != 0x01)
            model.violation("a register lost its other bits");
    }

    fn address_of(bytes: []const u8) u16 {
        return std.mem.readInt(u16, bytes[1..3], .big);
    }
};

fn big_endian(value: u16) [2]u8 {
    return .{ @intCast(value >> 8), @truncate(value) };
}

const channel: Config = .{ .frequency_hz = 915_000_000, .power_dbm = -9 };

/// A radio, its driver and a buffer.
const Setup = struct {
    model: Model = .{},
    radio: Radio = undefined,
    buffer: [255]u8 = undefined,

    fn start(setup: *Setup) !void {
        try setup.start_with(channel);
    }

    fn start_with(setup: *Setup, config: Config) !void {
        setup.radio = .{ .connection = .{ .model = &setup.model } };
        setup.model.enter_reset();
        try setup.radio.init(setup.model.clock(), config);
    }

    fn cause(setup: *Setup, incident: Incident) !void {
        try setup.model.cause(incident);
    }

    /// The incident comes at this step of the calls that follow.
    fn plan(setup: *Setup, step: u32, incident: Incident) void {
        setup.model.incident_step = setup.model.steps + step;
        setup.model.incident = incident;
    }

    fn poll(setup: *Setup) !?Event {
        return setup.radio.poll(&setup.buffer);
    }

    fn stop(setup: *Setup) !?Event {
        return setup.radio.stop(&setup.buffer);
    }

    fn check(setup: *Setup) !void {
        try expectEqual(0, setup.model.violations);
    }

    fn check_failed(setup: *Setup) !void {
        try setup.check();
        try expectEqual(.reset, setup.model.mode);
        try expectEqual(.off, setup.model.antenna);
        try expect(setup.model.claimed);
        try expectError(error.Failed, setup.poll());
        try expectError(error.Failed, setup.stop());
        try expectError(error.Failed, setup.radio.transmit("a"));
    }
};

fn expect_packet(expected: []const u8, event: ?Event, buffer: []const u8) !void {
    const packet = (event orelse return error.NoEvent).packet;
    try std.testing.expectEqualStrings(expected, buffer[0..packet.length]);
    try expectEqual(sx126x.Signal{ .rssi_dbm = -40, .snr_quarter_db = -21, .signal_rssi_dbm = -46 }, packet.signal);
}

test "SX126x time on air matches the formulas" {
    for (std.enums.values(sx126x.SpreadingFactor)) |spreading_factor| {
        for ([_]f64{ 7812.5, 500e3 / 48.0, 15625, 500e3 / 24.0, 31250, 500e3 / 12.0, 62500, 125e3, 250e3, 500e3 }, [_]sx126x.Bandwidth{
            .khz7_8, .khz10_4, .khz15_6, .khz20_8, .khz31_25, .khz41_7, .khz62_5, .khz125, .khz250, .khz500,
        }) |hz, bandwidth| {
            for (std.enums.values(sx126x.CodingRate)) |coding_rate| for ([_]?u8{ null, 1 }) |implicit| for ([_]bool{ false, true }) |crc| {
                for ([_]u8{ 0, 1, 2, 7, 13, 51, 128, 255 }) |length| {
                    const config: Config = .{
                        .frequency_hz = 915_000_000,
                        .power_dbm = 0,
                        .spreading_factor = spreading_factor,
                        .bandwidth = bandwidth,
                        .coding_rate = coding_rate,
                        .implicit_length = implicit,
                        .crc = crc,
                        .preamble = 12,
                    };
                    const factor: f64 = @floatFromInt(@backingInt(spreading_factor));
                    const symbol = std.math.exp2(factor) / hz;
                    const slow = symbol >= 0.01638;
                    const short = factor < 7;
                    var bits: f64 = 8.0 * @as(f64, @floatFromInt(length)) - 4 * factor;
                    if (crc) bits += 16;
                    if (implicit == null) bits += 20;
                    if (!short) bits += 8;
                    const blocks = @ceil(@max(bits, 0) / (4 * if (slow) factor - 2 else factor));
                    const rate: f64 = @floatFromInt(@backingInt(coding_rate));
                    const symbols = 12 + @as(f64, if (short) 6.25 else 4.25) + 8 + blocks * (rate + 4);
                    const time: f64 = @floatFromInt(sx126x.time_on_air_us(config, length));
                    try std.testing.expectApproxEqAbs(symbols * symbol * 1e6, time, 0.01);
                }
            };
        }
    }
    // The longest one.
    _ = sx126x.time_on_air_us(.{
        .frequency_hz = 915_000_000,
        .power_dbm = 0,
        .spreading_factor = .sf12,
        .bandwidth = .khz7_8,
        .coding_rate = .cr4_8,
        .preamble = 65535,
    }, 255);
}

test "SX126x settings reach the radio" {
    var setup: Setup = .{};
    try setup.start_with(.{
        .frequency_hz = 915_000_000,
        .power_dbm = -9,
        .spreading_factor = .sf11,
        .coding_rate = .cr4_7,
        .sync_word = .meshtastic,
    });
    const model = &setup.model;
    try expectEqual(0x3930_0000, model.frequency);
    try expectEqual([2]u8{ 0xE1, 0xE9 }, model.image);
    try expectEqual([2]u8{ 0xF7, 4 }, model.power);
    // SF11 at 125 kHz has the optimization for low data rates.
    try expectEqual([4]u8{ 11, 4, 3, 1 }, model.modulation);
    try expectEqual([2]u8{ 0x24, 0xB4 }, model.registers[0x0740..0x0742].*);

    inline for (.{ .{ .private, 0x14, 0x24 }, .{ .public, 0x34, 0x44 } }) |case| {
        try setup.radio.configure(.{ .frequency_hz = 863_000_000, .power_dbm = 22, .spreading_factor = .sf10, .sync_word = case[0] });
        try expectEqual([2]u8{ case[1], case[2] }, model.registers[0x0740..0x0742].*);
    }
    try expectEqual([4]u8{ 10, 4, 1, 0 }, model.modulation);
    try expectEqual([2]u8{ 0xD7, 0xDB }, model.image);
    try expectEqual([2]u8{ 22, 4 }, model.power);
    try setup.radio.configure(.{ .frequency_hz = 928_000_000, .power_dbm = 0 });
    try expectEqual([2]u8{ 0xE1, 0xE9 }, model.image);
    try expectEqual(0x3A00_0000, model.frequency);
    try setup.check();
}

test "SX126x low data rate optimization starts at 16.38 ms per symbol" {
    var setup: Setup = .{};
    try setup.start();
    for (std.enums.values(sx126x.SpreadingFactor)) |spreading_factor| for (std.enums.values(sx126x.Bandwidth)) |bandwidth| {
        try setup.radio.configure(.{
            .frequency_hz = 915_000_000,
            .power_dbm = 0,
            .preamble = 12,
            .spreading_factor = spreading_factor,
            .bandwidth = bandwidth,
        });
        const hz: f64 = switch (bandwidth) {
            .khz7_8 => 7812.5,
            .khz10_4 => 10416.67,
            .khz15_6 => 15625,
            .khz20_8 => 20833.33,
            .khz31_25 => 31250,
            .khz41_7 => 41666.67,
            .khz62_5 => 62500,
            .khz125 => 125e3,
            .khz250 => 250e3,
            .khz500 => 500e3,
        };
        const symbol = std.math.exp2(@as(f64, @floatFromInt(@backingInt(spreading_factor)))) / hz;
        try expectEqual(@intFromBool(symbol >= 0.01638), setup.model.modulation[3]);
    };
}

test "SX126x refuses settings out of range before it talks to the radio" {
    var setup: Setup = .{};
    try setup.start();
    const commands = setup.model.commands;
    const good = [_]Config{
        .{ .frequency_hz = 863_000_000, .power_dbm = -9 },
        .{ .frequency_hz = 928_000_000, .power_dbm = 22, .preamble = 6 },
        .{ .frequency_hz = 915_000_000, .power_dbm = 0, .spreading_factor = .sf6, .preamble = 12, .implicit_length = 255 },
    };
    const bad = [_]Config{
        .{ .frequency_hz = 862_999_999, .power_dbm = 0 },
        .{ .frequency_hz = 928_000_001, .power_dbm = 0 },
        .{ .frequency_hz = 915_000_000, .power_dbm = -10 },
        .{ .frequency_hz = 915_000_000, .power_dbm = 23 },
        .{ .frequency_hz = 915_000_000, .power_dbm = 0, .preamble = 5 },
        .{ .frequency_hz = 915_000_000, .power_dbm = 0, .spreading_factor = .sf5, .preamble = 11 },
        .{ .frequency_hz = 915_000_000, .power_dbm = 0, .spreading_factor = .sf6, .preamble = 11 },
        .{ .frequency_hz = 915_000_000, .power_dbm = 0, .implicit_length = 0 },
    };
    for (bad) |config| {
        try expectError(error.InvalidConfig, setup.radio.configure(config));
        try expectError(error.InvalidConfig, setup.radio.restart(config));
        var other: Setup = .{};
        try expectError(error.InvalidConfig, other.start_with(config));
        try expect(!other.model.claimed);
    }
    try expectEqual(commands, setup.model.commands);
    for (good) |config| {
        try setup.radio.configure(config);
        try setup.radio.restart(config);
    }
    try setup.check();
}

test "SX126x sends a packet" {
    var setup: Setup = .{};
    try setup.start();
    try setup.radio.transmit("hello");
    try expectEqual(null, try setup.poll());
    try expectEqual(.transmit, setup.model.antenna);
    try setup.cause(.transmission_ends);
    // The amplifier still ramps down when the interrupt comes. The model checks the antenna.
    try expectEqual(Event.sent, (try setup.poll()).?);
    try expectEqual(.off, setup.model.antenna);
    try expectEqual(.standby, setup.model.mode);
    try std.testing.expectEqualStrings("hello", setup.model.transmitted[0..setup.model.transmitted_length]);
    try expectEqual(null, try setup.poll());

    try setup.radio.transmit("again");
    try setup.cause(.transmission_times_out);
    try expectEqual(Event.timed_out, (try setup.poll()).?);

    // The timeout is an eighth longer than the packet, plus 15 ms.
    const air_us = sx126x.time_on_air_us(channel, 5);
    try expectEqual((air_us + air_us / 8 + 15_000) * 8 / 125 + 1, setup.model.transmit_timeout);
    try setup.check();
}

test "SX126x checks the length of a payload" {
    var setup: Setup = .{};
    try setup.start();
    const long: [256]u8 = @splat('x');
    try expectError(error.InvalidLength, setup.radio.transmit(""));
    try expectError(error.InvalidLength, setup.radio.transmit(&long));
    try setup.radio.transmit(long[0..255]);
    try expectEqual(255, setup.model.transmitted_length);
    _ = try setup.stop();

    try setup.radio.configure(.{ .frequency_hz = 915_000_000, .power_dbm = 0, .implicit_length = 4 });
    try expectError(error.InvalidLength, setup.radio.transmit("abc"));
    try expectError(error.InvalidLength, setup.radio.transmit("abcde"));
    try setup.radio.transmit("abcd");
    _ = try setup.stop();
    try setup.radio.listen();
    try expectEqual([6]u8{ 0, 8, 1, 4, 1, 0 }, setup.model.packet);
    try setup.cause(.{ .packet_ends = .{ .payload = "abcd" } });
    try expect_packet("abcd", try setup.poll(), &setup.buffer);
    _ = try setup.stop();

    // The radio's timer ends at 262 s.
    try setup.radio.configure(.{ .frequency_hz = 915_000_000, .power_dbm = 0, .spreading_factor = .sf12, .bandwidth = .khz7_8, .preamble = 300 });
    try expectError(error.TooLong, setup.radio.transmit(long[0..255]));
    try setup.radio.transmit("a");
    _ = try setup.stop();
    try setup.check();
}

test "SX126x does not transmit near a multiple of 32 MHz, but receives there" {
    var setup: Setup = .{};
    try setup.start();
    for ([_]struct { u32, bool }{
        .{ 863_000_000, false }, .{ 865_400_000, false }, .{ 865_500_000, true },  .{ 894_500_000, true },
        .{ 896_000_000, false }, .{ 926_500_000, true },  .{ 926_600_000, false }, .{ 928_000_000, false },
    }) |case| {
        const config: Config = .{ .frequency_hz = case[0], .power_dbm = -9 };
        for (0..3) |way| {
            switch (way) {
                0 => try setup.radio.configure(config),
                1 => try setup.radio.restart(config),
                2 => {
                    try setup.radio.sleep();
                    try setup.radio.wake();
                },
                else => unreachable,
            }
            const commands = setup.model.commands;
            if (case[1]) {
                try setup.radio.transmit("a");
                _ = try setup.stop();
            } else {
                try expectError(error.ReceiveOnly, setup.radio.transmit("a"));
                try expectEqual(commands, setup.model.commands);
            }
            try setup.radio.listen();
            _ = try setup.stop();
        }
    }
    try setup.check();
}

test "SX126x receives packet after packet" {
    var setup: Setup = .{};
    try setup.start();
    // The length of a sent packet must not limit the ones received afterwards.
    try setup.radio.transmit("x");
    try setup.cause(.transmission_ends);
    _ = try setup.poll();
    try setup.radio.listen();
    try expectEqual(255, setup.model.packet[3]);
    try expectEqual(null, try setup.poll());
    const long: [255]u8 = @splat('y');
    for ([_][]const u8{ "one", &long, "", "two" }) |payload| {
        try setup.cause(.{ .packet_ends = .{ .payload = payload } });
        try expect_packet(payload, try setup.poll(), &setup.buffer);
        try expectEqual(.receive, setup.model.mode);
        try expectEqual(null, try setup.poll());
    }
    try setup.cause(.{ .packet_ends = .{ .payload = "bad", .bad_crc = true } });
    try expectEqual(-40, (try setup.poll()).?.corrupt.rssi_dbm);
    try setup.cause(.{ .packet_ends = .{ .payload = "noise", .without_crc = true } });
    try expectEqual(-40, (try setup.poll()).?.corrupt.rssi_dbm);
    try setup.cause(.header_is_bad);
    try expectEqual(null, try setup.poll());
    try setup.cause(.{ .packet_ends = .{ .payload = "after" } });
    try expect_packet("after", try setup.poll(), &setup.buffer);
    try expectEqual(null, try setup.stop());
    try expectEqual(.standby, setup.model.mode);
    try expectEqual(.off, setup.model.antenna);
    try setup.check();
}

test "SX126x takes packets without a CRC when the configuration has none" {
    for ([_]?u8{ null, 4 }) |implicit| {
        var setup: Setup = .{};
        try setup.start();
        var config = setup.radio.config;
        // Without a header nothing says whether there is a CRC.
        config.crc = implicit != null;
        config.implicit_length = implicit;
        try setup.radio.configure(config);
        try setup.radio.listen();
        for ([_]bool{ true, false }) |without_crc| {
            try setup.cause(.{ .packet_ends = .{ .payload = "data", .without_crc = without_crc } });
            try expect_packet("data", try setup.poll(), &setup.buffer);
        }
        _ = try setup.stop();
        try setup.check();
    }
}

test "SX126x goes on receiving when poll was called for nothing" {
    var setup: Setup = .{};
    try setup.start();
    try setup.radio.listen();
    setup.model.line_pending = true;
    try expectEqual(null, try setup.poll());
    setup.model.irq |= timeout;
    try expectEqual(null, try setup.poll());
    try expectEqual(0, setup.model.irq);
    try expectEqual(.receive, setup.model.mode);
    try setup.cause(.{ .packet_ends = .{ .payload = "still here" } });
    try expect_packet("still here", try setup.poll(), &setup.buffer);
    try setup.check();
}

test "SX126x never loses a packet that ends while poll handles something else" {
    const long: [255]u8 = @splat('z');
    for ([_]Incident{ .stray, .header_is_bad, .{ .packet_ends = .{ .payload = "bad", .bad_crc = true } }, .{ .packet_ends = .{ .payload = "good" } } }) |first| {
        var step: u32 = 1;
        while (true) : (step += 1) {
            var setup: Setup = .{};
            try setup.start();
            try setup.radio.listen();
            try setup.cause(first);
            setup.plan(step, .{ .packet_ends = .{ .payload = &long } });
            const event = try setup.poll();
            const was_receiving = setup.model.received.length == 255;
            const past_the_end = setup.model.incident != null;
            try setup.check();
            if (past_the_end) break;
            var found = false;
            if (event) |e| {
                if (e == .packet and e.packet.length == 255) found = true;
                // The model has one buffer, so a second packet never gets mixed into the first.
                if (e == .packet and e.packet.length == 4) try std.testing.expectEqualStrings("good", setup.buffer[0..4]);
            }
            if (!found) if (try setup.poll()) |e| if (e == .packet and e.packet.length == 255) {
                found = true;
            };
            if (found) try std.testing.expectEqualStrings(&long, &setup.buffer);
            try expectEqual(was_receiving, found);
            try setup.check();
        }
        try expect(step > @as(u32, if (first == .stray) 3 else 10));
    }
}

test "SX126x detects activity" {
    var setup: Setup = .{};
    try setup.start();
    for ([_]struct { sx126x.SpreadingFactor, u8, u8 }{
        .{ .sf7, 1, 22 }, .{ .sf8, 1, 22 }, .{ .sf9, 2, 23 }, .{ .sf10, 2, 24 }, .{ .sf11, 2, 25 }, .{ .sf12, 2, 28 },
    }) |case| for ([_]bool{ true, false }) |found| {
        try setup.radio.configure(.{ .frequency_hz = 915_000_000, .power_dbm = 0, .spreading_factor = case[0] });
        try setup.radio.detect_activity();
        try expectEqual([7]u8{ case[1], case[2], 10, 0, 0, 0, 0 }, setup.model.search);
        try expectEqual(null, try setup.poll());
        // The detection shows before the end of the search, and is not lost.
        if (found) setup.model.raise(cad_detected);
        setup.model.line_pending = true;
        try expectEqual(null, try setup.poll());
        try setup.cause(.{ .search_ends = false });
        try expectEqual(found, (try setup.poll()).?.activity);
        try expectEqual(.off, setup.model.antenna);
    };
    for ([_]sx126x.SpreadingFactor{ .sf5, .sf6 }) |spreading_factor| {
        try setup.radio.configure(.{ .frequency_hz = 915_000_000, .power_dbm = 0, .spreading_factor = spreading_factor, .preamble = 12 });
        try expectError(error.Unsupported, setup.radio.detect_activity());
    }
    try setup.check();
}

const Operation = enum {
    transmission,
    late_transmission,
    reception,
    bad_reception,
    search,

    fn start(operation: Operation, setup: *Setup) !void {
        switch (operation) {
            .transmission, .late_transmission => try setup.radio.transmit("abc"),
            .reception, .bad_reception => try setup.radio.listen(),
            .search => try setup.radio.detect_activity(),
        }
    }

    fn end(operation: Operation) Incident {
        return switch (operation) {
            .transmission => .transmission_ends,
            .late_transmission => .transmission_times_out,
            .reception => .{ .packet_ends = .{ .payload = "packet" } },
            .bad_reception => .{ .packet_ends = .{ .payload = "packet", .bad_crc = true } },
            .search => .{ .search_ends = true },
        };
    }

    fn check(operation: Operation, event: Event, setup: *Setup) !void {
        switch (operation) {
            .transmission => try expectEqual(Event.sent, event),
            .late_transmission => try expectEqual(Event.timed_out, event),
            .reception => try expect_packet("packet", event, &setup.buffer),
            .bad_reception => try expect(event == .corrupt),
            .search => try expect(event.activity),
        }
    }
};

test "SX126x stop returns the event of an operation that ends at any moment" {
    for ([_]bool{ true, false }) |clock_runs| for (std.enums.values(Operation)) |operation| {
        // Step 0 is before the call.
        var step: u32 = 0;
        while (true) : (step += 1) {
            var setup: Setup = .{};
            try setup.start();
            try operation.start(&setup);
            setup.model.clock_runs = clock_runs;
            if (step == 0) try setup.cause(operation.end()) else setup.plan(step, operation.end());
            const event = try setup.stop();
            const past_the_end = setup.model.incident != null;
            const ended = setup.model.ended;
            try setup.check();
            try expectEqual(.off, setup.model.antenna);
            try expectEqual(.standby, setup.model.mode);
            try expectEqual(0, setup.model.irq);
            if (past_the_end) {
                try expectEqual(null, event);
                break;
            }
            if (event) |e| try operation.check(e, &setup) else try expect(!ended);
            // Nothing is left over for the next operation.
            try expectEqual(null, try setup.poll());
            setup.model.clock_runs = true;
            try setup.radio.listen();
            try expectEqual(null, try setup.poll());
            try setup.check();
        }
        try expect(step > 5);
    };
}

test "SX126x an operation that ends while it starts is reported" {
    for ([_]bool{ false, true }) |slow_interrupts| for (std.enums.values(Operation)) |operation| {
        var step: u32 = 1;
        while (true) : (step += 1) {
            var setup: Setup = .{};
            try setup.start();
            setup.model.slow_interrupts = slow_interrupts;
            setup.plan(step, operation.end());
            try operation.start(&setup);
            const past_the_end = setup.model.incident != null;
            if (past_the_end) break;
            const ended = setup.model.irq != 0;
            const event = try setup.poll() orelse try setup.poll();
            if (ended) try operation.check(event.?, &setup) else try expectEqual(null, event);
            try setup.check();
        }
        try expect(step > 10);
    };
}

test "SX126x a failure in any step ends in reset with the antenna off" {
    const Call = enum { init, restart, configure, transmit, listen, detect_activity, sleep, wake, rssi, poll, stop };
    for ([_]Incident{ .bus_fault, .stuck, .{ .status = 3 }, .{ .status = 4 }, .{ .status = 5 } }) |incident| {
        for (std.enums.values(Call)) |call| {
            var step: u32 = 1;
            while (true) : (step += 1) {
                var setup: Setup = .{};
                if (call != .init) try setup.start() else {
                    setup.radio = .{ .connection = .{ .model = &setup.model } };
                    setup.model.enter_reset();
                }
                switch (call) {
                    .wake => try setup.radio.sleep(),
                    .rssi, .stop => try setup.radio.listen(),
                    .poll => {
                        try setup.radio.listen();
                        try setup.cause(.header_is_bad);
                    },
                    else => {},
                }
                setup.plan(step, incident);
                const result: anyerror!void = switch (call) {
                    .init => setup.radio.init(setup.model.clock(), channel),
                    .restart => setup.radio.restart(channel),
                    .configure => setup.radio.configure(channel),
                    .transmit => setup.radio.transmit("abc"),
                    .listen => setup.radio.listen(),
                    .detect_activity => setup.radio.detect_activity(),
                    .sleep => setup.radio.sleep(),
                    .wake => setup.radio.wake(),
                    .rssi => if (setup.radio.rssi()) |_| {} else |err| err,
                    .poll => if (setup.poll()) |_| {} else |err| err,
                    .stop => if (setup.stop()) |_| {} else |err| err,
                };
                if (setup.model.incident != null) {
                    try result;
                    try setup.check();
                    break;
                }
                // A failure that comes after the last command shows at the next one.
                const unseen = setup.model.forced_status != null or setup.model.dead;
                if (result) |_| try expect(unseen) else |err| {
                    switch (incident) {
                        .bus_fault => try expectEqual(error.BusFault, err),
                        .stuck => try expectEqual(error.RadioStuck, err),
                        // A start that did not happen shows in the mode.
                        else => try expect(err == error.CommandRejected or err == error.RadioStuck),
                    }
                    try setup.check_failed();
                    try setup.radio.restart(channel);
                    try setup.radio.transmit("abc");
                    try setup.check();
                }
            }
            try expect(step > 1);
        }
    }
}

test "SX126x a rejected read never passes for a packet" {
    for ([_]u3{ 3, 4, 5 }) |status| {
        var step: u32 = 1;
        var rejected: u32 = 0;
        while (true) : (step += 1) {
            var setup: Setup = .{};
            try setup.start();
            try Operation.reception.start(&setup);
            try setup.cause(Operation.reception.end());
            setup.plan(step, .{ .status = status });
            const result = setup.poll();
            if (result) |event| try Operation.reception.check(event.?, &setup) else |err| {
                try expect(err == error.CommandRejected or err == error.RadioStuck);
                rejected += 1;
            }
            if (setup.model.incident != null) break;
        }
        // Set_Fs, and the reads of the header's CRC bit, the place, the payload and the signal.
        try expect(rejected >= 5);
    }
}

test "SX126x a failure after the result still returns it" {
    for ([_]bool{ false, true }) |with_stop| for ([_]Incident{ .bus_fault, .stuck }) |incident| for (std.enums.values(Operation)) |operation| {
        var step: u32 = 1;
        var kept: u32 = 0;
        while (true) : (step += 1) {
            var setup: Setup = .{};
            try setup.start();
            try operation.start(&setup);
            try setup.cause(operation.end());
            setup.plan(step, incident);
            const result = if (with_stop) setup.stop() else setup.poll();
            if (setup.model.incident != null) {
                try operation.check((try result).?, &setup);
                break;
            }
            if (result) |event| {
                try operation.check(event.?, &setup);
                if (setup.radio.phase == .failed) {
                    kept += 1;
                    try setup.check_failed();
                }
            } else |_| {
                // Only before the result was known.
                try expectEqual(0, kept);
                try setup.check_failed();
            }
            try setup.check();
        }
        try expect(kept > 3);
    };
}

test "SX126x a radio that leaves its mode is stuck" {
    for ([_]Operation{ .transmission, .reception }) |operation| {
        var setup: Setup = .{};
        try setup.start();
        setup.model.forced_standby = true;
        try expectError(error.RadioStuck, operation.start(&setup));
        try setup.check_failed();
    }
}

test "SX126x a dead radio is found by the deadline" {
    for ([_]Operation{ .transmission, .search }) |operation| {
        var setup: Setup = .{};
        try setup.start();
        try operation.start(&setup);
        try expectEqual(null, try setup.poll());
        const symbols_us = 16 * 1024;
        const limit_us: u64 = if (operation == .search)
            symbols_us + 25_000
        else
            2 * (sx126x.time_on_air_us(channel, 3) * 9 / 8 + 15_000);
        setup.model.now_us += limit_us - 1000;
        try expectEqual(null, try setup.poll());
        setup.model.now_us += 1100;
        try expectError(error.RadioStuck, setup.poll());
        try setup.check_failed();

        // One that has ended in time is not late, however late the call.
        try setup.radio.restart(channel);
        try operation.start(&setup);
        try setup.cause(operation.end());
        setup.model.now_us += 10_000_000;
        try operation.check((try setup.poll()).?, &setup);
        try setup.check();
    }
    // A reception has no end.
    var setup: Setup = .{};
    try setup.start();
    try setup.radio.listen();
    setup.model.now_us += 1_000_000_000_000;
    try expectEqual(null, try setup.poll());
}

test "SX126x with a clock that stands still" {
    var setup: Setup = .{};
    try setup.start();
    setup.model.clock_runs = false;
    try setup.radio.transmit("abc");
    try setup.cause(.transmission_ends);
    try expectEqual(Event.sent, (try setup.poll()).?);
    try setup.radio.listen();
    try setup.cause(.{ .packet_ends = .{ .payload = "abc" } });
    try expect_packet("abc", try setup.poll(), &setup.buffer);
    try expectEqual(null, try setup.stop());
    try setup.radio.listen();
    setup.model.dead = true;
    try expectError(error.RadioStuck, setup.stop());
    try setup.check_failed();
    try expectError(error.RadioStuck, setup.radio.restart(channel));
    setup.model.clock_runs = true;
    try setup.radio.restart(channel);
    setup.model.clock_runs = false;
    try expectError(error.RadioStuck, setup.radio.sleep());
    try setup.check();
}

test "SX126x with a clock that counts milliseconds" {
    var setup: Setup = .{};
    setup.model.clock_step_us = 1000;
    try setup.start();
    // From any moment within the millisecond.
    for (0..10) |i| {
        setup.model.now_us = (setup.model.now_us / 1000 + 1) * 1000 + 100 * i;
        const before = setup.model.now_us;
        try setup.radio.sleep();
        try expect(setup.model.now_us - before >= 500);
        try setup.radio.wake();
    }
    try setup.radio.transmit("abc");
    try setup.cause(.transmission_ends);
    try expectEqual(Event.sent, (try setup.poll()).?);
    try setup.check();
}

test "SX126x sleeps and wakes with its settings" {
    var setup: Setup = .{};
    try setup.start_with(.{ .frequency_hz = 903_900_000, .power_dbm = 3, .spreading_factor = .sf9, .inverted_iq = true });
    const model = &setup.model;
    const frequency = model.frequency;
    const before = model.now_us;
    try setup.radio.sleep();
    // Twice what the radio needs, for a clock that runs fast.
    try expect(model.now_us - before >= 1000);
    try expectEqual(.sleep, model.mode);
    try expectError(error.Busy, setup.radio.listen());
    try expectError(error.Busy, setup.radio.sleep());
    try expectEqual(null, try setup.poll());
    model.modulation = @splat(0);
    model.frequency = 0;
    try setup.radio.wake();
    try expectEqual(frequency, model.frequency);
    try expectEqual([4]u8{ 9, 4, 1, 0 }, model.modulation);
    try setup.radio.listen();
    _ = try setup.stop();
    try setup.radio.wake();
    try setup.radio.sleep();
    try setup.radio.restart(channel);
    try setup.radio.sleep();
    try setup.radio.deinit();
    try setup.check();
}

test "SX126x applies the errata at every bandwidth and polarity" {
    var setup: Setup = .{};
    try setup.start();
    // The model checks both registers at each start.
    for ([_]sx126x.Bandwidth{ .khz500, .khz125, .khz500, .khz250 }) |bandwidth| for ([_]bool{ true, false }) |inverted| {
        try setup.radio.configure(.{ .frequency_hz = 915_000_000, .power_dbm = 0, .bandwidth = bandwidth, .inverted_iq = inverted });
        try setup.radio.transmit("abc");
        _ = try setup.stop();
        try setup.radio.listen();
        try setup.cause(.{ .packet_ends = .{ .payload = "abc" } });
        try expect_packet("abc", try setup.poll(), &setup.buffer);
        _ = try setup.stop();
    };
    try setup.check();
}

test "SX126x reports a failed calibration" {
    var setup: Setup = .{};
    setup.model.calibration_errors = 1 << 4;
    try expectError(error.HardwareFault, setup.start());
    try setup.check_failed();
    setup.model.calibration_errors = 0;
    try setup.radio.restart(channel);
    setup.model.calibration_errors = 1 << 6;
    try expectError(error.HardwareFault, setup.radio.configure(channel));
    try setup.check_failed();
}

test "SX126x starts a radio that comes out of reset asleep" {
    var setup: Setup = .{};
    setup.model.starts_asleep = true;
    try setup.start();
    setup.model.dead = true;
    try expectError(error.RadioStuck, setup.radio.listen());
    try setup.radio.restart(channel);
    try setup.radio.listen();
    try setup.check();
}

test "SX126x does not move the antenna while a reset is not confirmed" {
    var setup: Setup = .{};
    try setup.start();
    try setup.radio.transmit("abc");
    setup.model.dead = true;
    setup.model.reset_fails = 3;
    // The failure of the reset is the one to know about.
    try expectError(error.ResetFault, setup.stop());
    try expectEqual(.transmit, setup.model.antenna);
    try expect(setup.model.claimed);
    // One each for the call and for the driver's own attempt after it.
    try expectError(error.ResetFault, setup.radio.restart(channel));
    try expectEqual(.transmit, setup.model.antenna);
    setup.model.reset_fails = 1;
    try expectError(error.ResetFault, setup.radio.deinit());
    try expect(setup.model.claimed);
    try setup.radio.deinit();
    try expect(!setup.model.claimed);
    try expectEqual(.off, setup.model.antenna);
    try setup.check();
}

test "SX126x every call in every phase" {
    var setup: Setup = .{};
    setup.radio = .{ .connection = .{ .model = &setup.model } };
    const radio = &setup.radio;
    try expectError(error.Off, radio.restart(channel));
    try expectError(error.Off, radio.configure(channel));
    try expectError(error.Off, radio.transmit("a"));
    try expectError(error.Off, radio.listen());
    try expectError(error.Off, radio.detect_activity());
    try expectError(error.Off, radio.sleep());
    try expectError(error.Off, radio.wake());
    try expectError(error.Off, radio.rssi());
    try expectEqual(null, try setup.poll());
    try expectEqual(null, try setup.stop());
    try radio.deinit();
    try expectEqual(0, setup.model.steps);

    try setup.start();
    try expectError(error.InUse, radio.init(setup.model.clock(), channel));
    var second: Radio = .{ .connection = .{ .model = &setup.model } };
    try expectError(error.InUse, second.init(setup.model.clock(), channel));
    try second.deinit();
    try expect(setup.model.claimed);
    try radio.wake();
    try expectError(error.NotReceiving, radio.rssi());

    for ([_]Operation{ .transmission, .reception, .search }) |operation| {
        try operation.start(&setup);
        const commands = setup.model.commands;
        try expectError(error.InUse, radio.init(setup.model.clock(), channel));
        try expectError(error.Busy, radio.restart(channel));
        try expectError(error.Busy, radio.configure(channel));
        try expectError(error.Busy, radio.transmit("a"));
        try expectError(error.Busy, radio.listen());
        try expectError(error.Busy, radio.detect_activity());
        try expectError(error.Busy, radio.sleep());
        try expectError(error.Busy, radio.deinit());
        try radio.wake();
        if (operation == .reception)
            try expectEqual(-100, try radio.rssi())
        else
            try expectError(error.NotReceiving, radio.rssi());
        try expectEqual(commands, setup.model.commands);
        // The refused calls have not dropped the event.
        try setup.cause(operation.end());
        try expectError(error.Busy, radio.restart(channel));
        try expectError(error.NotReceiving, radio.rssi());
        try operation.check((try setup.stop()).?, &setup);
    }
    try radio.deinit();
    try second.init(setup.model.clock(), channel);
    try second.deinit();
    try setup.check();
}
