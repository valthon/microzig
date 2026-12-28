//! LoRa packets with a radio of Semtech's SX126x family. The connection to it comes from the port, and the
//! only one so far is that of the radio inside the STM32WLE5.
//!
//! The driver is polled and never waits for a packet: an operation starts, and `poll` returns its events.
//! docs/design/sx126x-lora.md has the phases, the rules and the sources. "RM" is ST's RM0461 Rev 11, "ES"
//! ST's ES0506 Rev 5 and "SX" Semtech's SX1261/2 data sheet Rev 1.2.

const std = @import("std");
const builtin = @import("builtin");
const mdf = @import("../root.zig");
const ClockDevice = mdf.base.ClockDevice;
const Duration = mdf.time.Duration;

/// How the board feeds the radio, and where its antenna path works.
pub const Options = struct {
    tcxo_voltage: TcxoVoltage,
    /// The radio waits this long in full whenever it starts the oscillator.
    tcxo_startup: Duration,
    /// The converter needs an inductor on the board.
    regulator: enum(u8) { linear = 0, step_down = 1 } = .linear,
    lowest_hz: u32,
    highest_hz: u32,
};

pub const TcxoVoltage = enum(u8) { v1_6, v1_7, v1_8, v2_2, v2_4, v2_7, v3_0, v3_3 };

pub const Antenna = enum { off, receive, transmit };

pub const SpreadingFactor = enum(u8) { sf5 = 5, sf6, sf7, sf8, sf9, sf10, sf11, sf12 };

pub const Bandwidth = enum(u8) {
    khz7_8 = 0x00,
    khz10_4 = 0x08,
    khz15_6 = 0x01,
    khz20_8 = 0x09,
    khz31_25 = 0x02,
    khz41_7 = 0x0A,
    khz62_5 = 0x03,
    khz125 = 0x04,
    khz250 = 0x05,
    khz500 = 0x06,

    /// Every bandwidth is 500 kHz divided by a whole number.
    fn divider(bandwidth: Bandwidth) u32 {
        return switch (bandwidth) {
            .khz7_8 => 64,
            .khz10_4 => 48,
            .khz15_6 => 32,
            .khz20_8 => 24,
            .khz31_25 => 16,
            .khz41_7 => 12,
            .khz62_5 => 8,
            .khz125 => 4,
            .khz250 => 2,
            .khz500 => 1,
        };
    }
};

pub const CodingRate = enum(u8) { cr4_5 = 1, cr4_6, cr4_7, cr4_8 };

/// Tells networks apart. Only values that are documented or in use on this radio.
pub const SyncWord = enum(u8) {
    private = 0x12,
    /// LoRaWAN.
    public = 0x34,
    meshtastic = 0x2B,
};

/// Both ends need the same settings, except for the power and the preamble.
pub const Config = struct {
    frequency_hz: u32,
    spreading_factor: SpreadingFactor = .sf7,
    bandwidth: Bandwidth = .khz125,
    coding_rate: CodingRate = .cr4_5,
    sync_word: SyncWord = .private,
    /// In symbols, at least 6, and 12 with SF5 and SF6. A receiver needs at least the sender's.
    preamble: u16 = 8,
    /// The length of every packet, if both ends have agreed on one and send no header.
    implicit_length: ?u8 = null,
    /// Without it, packets with a CRC and packets without one are received. The first are still checked.
    crc: bool = true,
    inverted_iq: bool = false,
    /// −9 to 22 dBm.
    power_dbm: i8,

    /// RM 4.5.1: for symbols of 16.38 ms and more.
    fn low_data_rate(config: Config) bool {
        return config.symbol_us() >= 16_380;
    }

    fn symbol_us(config: Config) u32 {
        return (@as(u32, 2) << @intCast(@backingInt(config.spreading_factor))) * config.bandwidth.divider();
    }

    fn is_valid(config: Config, options: Options) bool {
        // With the radio's own 4.25, a preamble has at least 10 (SX 6.1.3).
        const least_preamble: u16 = if (is_short(config.spreading_factor)) 12 else 6;
        return config.frequency_hz >= options.lowest_hz and config.frequency_hz <= options.highest_hz and
            config.preamble >= least_preamble and
            config.power_dbm >= -9 and config.power_dbm <= 22 and
            config.implicit_length != 0;
    }
};

fn is_short(spreading_factor: SpreadingFactor) bool {
    return spreading_factor == .sf5 or spreading_factor == .sf6;
}

/// How long a packet of `length` bytes occupies the channel (SX 6.1.4).
pub fn time_on_air_us(config: Config, length: u8) u64 {
    const factor: i32 = @backingInt(config.spreading_factor);
    const short = is_short(config.spreading_factor);
    const crc_bits: i32 = if (config.crc) 16 else 0;
    const header_bits: i32 = if (config.implicit_length == null) 20 else 0;
    const extra_bits: i32 = if (short) 0 else 8;
    const bits = @max(0, 8 * @as(i32, length) + crc_bits - 4 * factor + extra_bits + header_bits);
    const bits_per_block = 4 * if (config.low_data_rate()) factor - 2 else factor;
    const blocks = std.math.divCeil(u32, @intCast(bits), @intCast(bits_per_block)) catch unreachable;
    const payload_symbols = 8 + blocks * (@backingInt(config.coding_rate) + 4);
    const sync_quarters: u32 = if (short) 25 else 17;
    const quarters = 4 * (@as(u64, config.preamble) + payload_symbols) + sync_quarters;
    // The shortest symbol takes 64 µs, so this is exact.
    return quarters * (config.symbol_us() / 4);
}

pub const Signal = struct {
    /// Of everything on the channel, averaged over the packet.
    rssi_dbm: i16,
    snr_quarter_db: i8,
    /// Of the LoRa signal alone. It can be far below the noise.
    signal_rssi_dbm: i16,
};

pub const Event = union(enum) {
    sent,
    /// The radio gave up a transmission.
    timed_out,
    /// The payload is in the caller's buffer.
    packet: struct { length: u8, signal: Signal },
    /// A packet whose CRC is wrong, or one without a CRC where the configuration has one.
    corrupt: Signal,
    /// Whether `detect_activity` found a LoRa signal.
    activity: bool,
};

pub const buffer_size = 255;

const IRQ = struct {
    const tx_done = 1 << 0;
    const rx_done = 1 << 1;
    const header_error = 1 << 5;
    const crc_error = 1 << 6;
    const cad_done = 1 << 7;
    const cad_detected = 1 << 8;
    const timeout = 1 << 9;
    const enabled = tx_done | rx_done | header_error | crc_error | cad_done | cad_detected | timeout;
    /// The others come with one that raises it.
    const on_line = enabled & ~@as(u16, cad_detected);
    const all = 0x3FF;
};

const Mode = enum(u3) { standby = 2, standby_tcxo = 3, frequency_synthesis = 4, receive = 5, transmit = 6, _ };

/// The answer to Get_Status, and the first byte of every other answer (RM 4.8.5).
const Status = packed struct(u8) {
    _0: u1 = 0,
    command: u3,
    mode: Mode,
    _7: u1 = 0,

    fn is_rejection(status: Status) bool {
        return status.command >= 3 and status.command <= 5;
    }
};

const Register = struct {
    const iq_polarity = 0x0736;
    const sync_word = 0x0740;
    const modulation_quality = 0x0889;
    const clamp = 0x08D8;
    const current_limit = 0x08E7;
    const clock_input_capacitor = 0x0911;
    const converter = 0x0916;
    const received_crc = 0x076B;
};

/// `Connection` is what the port and the board supply. It has
///
/// - `options`, and an error set `Error`.
/// - `acquire() bool` and `release()`: the claim to the radio. False if another driver has it.
/// - `transfer(write, read) Error!void`: chip select goes low, `write` goes out, `read` comes in, chip select
///   goes high. `is_busy` is valid when it returns.
/// - `is_busy() bool`: the radio takes no command.
/// - `hold_reset() Error!void`: the radio is in reset when it returns, and stays there.
/// - `release_reset() Error!void`.
/// - `select(low: bool)`: chip select alone.
/// - `take_interrupt() bool`: whether the interrupt line was high since the last call. True for nothing is fine.
/// - `power_tcxo() Error!void`: connects the TCXO to the supply that the radio has set up.
/// - `set_antenna(Antenna)`: has taken effect when it returns.
///
/// One context may call a driver. `var radio: Radio = .{ .connection = .{} }` is one that is off.
/// It has the only record of what the radio does, so use it by pointer: a copy goes wrong unnoticed.
pub fn SX126x(comptime Connection: type) type {
    const options: Options = Connection.options;
    const busy_limit_us = options.tcxo_startup.to_us() + 20_000;

    return struct {
        const Self = @This();

        connection: Connection,
        clock: ClockDevice = undefined,
        config: Config = undefined,
        phase: Phase = .off,
        /// When a transmission or a search has to be over at the latest.
        deadline: mdf.time.Absolute = .from_us(0),

        const Phase = enum { off, failed, idle, transmitting, listening, detecting, asleep };

        /// The radio has failed. It is in reset now with its antenna off, and only `restart` and `deinit` go on.
        /// If the reset itself fails, the connection's error for that comes in place of the first one: then the radio
        /// may still transmit, and the antenna stays as it was. A call that has an event returns that, and `restart` or
        /// `deinit` gives the error.
        pub const Error = Connection.Error || error{
            /// It stays busy, or in another mode than it should be in.
            RadioStuck,
            CommandRejected,
            /// An oscillator, the PLL or a calibration.
            HardwareFault,
        };

        /// Claims the radio and sets it up. After an `Error` the claim is held, and `restart` tries again.
        pub fn init(self: *Self, clock: ClockDevice, config: Config) (Error || error{ InUse, InvalidConfig })!void {
            if (!config.is_valid(options)) return error.InvalidConfig;
            if (!self.connection.acquire()) return error.InUse;
            self.clock = clock;
            self.start_up(config) catch |err| return self.fail(err);
        }

        /// Resets the radio and sets it up: the way out of a failure.
        pub fn restart(self: *Self, config: Config) (Error || error{ Off, Busy, InvalidConfig })!void {
            switch (self.phase) {
                .off => return error.Off,
                .transmitting, .listening, .detecting => return error.Busy,
                .idle, .asleep, .failed => {},
            }
            if (!config.is_valid(options)) return error.InvalidConfig;
            self.start_up(config) catch |err| return self.fail(err);
        }

        /// Puts the radio in reset and gives it back. If that fails, call it again.
        pub fn deinit(self: *Self) (Error || error{Busy})!void {
            switch (self.phase) {
                .off => return,
                .transmitting, .listening, .detecting => return error.Busy,
                .idle, .asleep, .failed => {},
            }
            self.shut_down() catch |err| {
                self.phase = .failed;
                return err;
            };
            self.connection.release();
            self.phase = .off;
        }

        /// Repeat it when the temperature has changed by more than 20 °C (RM 4.7.3).
        pub fn configure(self: *Self, config: Config) (Error || IdleError || error{InvalidConfig})!void {
            try self.require_idle();
            if (!config.is_valid(options)) return error.InvalidConfig;
            self.apply(config) catch |err| return self.fail(err);
        }

        /// Starts sending 1 to 255 bytes, which are copied. `poll` returns `sent` when they are out.
        pub fn transmit(self: *Self, payload: []const u8) (Error || IdleError || error{ InvalidLength, TooLong, ReceiveOnly })!void {
            try self.require_idle();
            if (is_receive_only(self.config.frequency_hz)) return error.ReceiveOnly;
            if (payload.len < 1 or payload.len > buffer_size) return error.InvalidLength;
            if (self.config.implicit_length) |length| if (payload.len != length) return error.InvalidLength;
            const steps = transmit_timeout(self.config, @intCast(payload.len)) orelse return error.TooLong;
            self.start_transmission(payload, steps) catch |err| return self.fail(err);
        }

        /// Longer than the packet, or null if the radio's timer does not reach that far.
        fn transmit_timeout(config: Config, length: u8) ?u24 {
            const air_us = time_on_air_us(config, length);
            return to_timer_steps(air_us + air_us / 8 + 10_000 + options.tcxo_startup.to_us());
        }

        /// Receives packets until `stop`. Between a packet and the `poll` that returns it the radio does not
        /// listen, so call `poll` often enough: within four symbols if the sender's preamble has the usual eight.
        pub fn listen(self: *Self) (Error || IdleError)!void {
            try self.require_idle();
            self.start_reception() catch |err| return self.fail(err);
        }

        /// Starts looking for a LoRa signal with this spreading factor and bandwidth. SF7 to SF12 only.
        pub fn detect_activity(self: *Self) (Error || IdleError || error{Unsupported})!void {
            try self.require_idle();
            const search = Search.of(self.config.spreading_factor) orelse return error.Unsupported;
            self.start_search(search) catch |err| return self.fail(err);
        }

        /// The next event, if there is one. The radio may have failed right after it; then the next call says so.
        pub fn poll(self: *Self, buffer: *[buffer_size]u8) (Error || error{Failed})!?Event {
            switch (self.phase) {
                .off, .idle, .asleep => return null,
                .failed => return error.Failed,
                .listening => if (!self.connection.take_interrupt()) return null,
                .transmitting, .detecting => if (!self.connection.take_interrupt() and !self.is_late()) return null,
            }
            return self.take_event(buffer) catch |err| return self.fail(err);
        }

        /// Ends any operation. Returns its event if it was over already.
        pub fn stop(self: *Self, buffer: *[buffer_size]u8) (Error || error{Failed})!?Event {
            switch (self.phase) {
                .off, .idle, .asleep => return null,
                .failed => return error.Failed,
                .transmitting, .listening, .detecting => {},
            }
            return self.end_operation(buffer) catch |err| return self.fail(err);
        }

        /// The signal strength on the channel in dBm, while listening. A packet that has just ended also ends the
        /// reception until the next `poll`.
        pub fn rssi(self: *Self) (Error || error{ Off, Failed, NotReceiving })!i16 {
            switch (self.phase) {
                .off => return error.Off,
                .failed => return error.Failed,
                .idle, .transmitting, .detecting, .asleep => return error.NotReceiving,
                .listening => {},
            }
            const status, const answer = self.exchange(1, &.{0x15}) catch |err| return self.fail(err);
            if (status.mode != .receive) return error.NotReceiving;
            return to_dbm(answer[0]);
        }

        /// Lowest power, with the settings kept.
        pub fn sleep(self: *Self) (Error || IdleError)!void {
            try self.require_idle();
            self.fall_asleep() catch |err| return self.fail(err);
        }

        pub fn wake(self: *Self) (Error || error{ Off, Failed })!void {
            switch (self.phase) {
                .off => return error.Off,
                .failed => return error.Failed,
                .idle, .transmitting, .listening, .detecting => return,
                .asleep => {},
            }
            self.wake_up() catch |err| return self.fail(err);
        }

        pub const IdleError = error{ Off, Failed, Busy };

        fn require_idle(self: *const Self) IdleError!void {
            return switch (self.phase) {
                .idle => {},
                .off => error.Off,
                .failed => error.Failed,
                .transmitting, .listening, .detecting, .asleep => error.Busy,
            };
        }

        // Start and end of the radio --------------------------------------------------------------------

        fn start_up(self: *Self, config: Config) Error!void {
            try self.shut_down();
            try self.connection.release_reset();
            try self.wait_awake();
            try self.set_tcxo_mode();
            try self.connection.power_tcxo();
            // The radio has tried to calibrate itself before the TCXO had its supply.
            try self.clear_errors();
            try self.command(&.{ 0x89, 0x7F });
            try self.check_errors();
            try self.set_up_radio();
            try self.apply(config);
            self.phase = .idle;
        }

        fn wake_up(self: *Self) Error!void {
            try self.wait_awake();
            try self.set_tcxo_mode();
            try self.clear_errors();
            try self.set_up_radio();
            try self.apply(self.config);
            self.phase = .idle;
        }

        /// The amplifier must not drive an open switch, so the antenna goes off only when the reset is certain.
        fn shut_down(self: *Self) Error!void {
            try self.connection.hold_reset();
            self.connection.set_antenna(.off);
        }

        fn fail(self: *Self, err: Error) Error {
            self.phase = .failed;
            self.shut_down() catch |reset_err| return reset_err;
            return err;
        }

        /// RM 4.7.1, 4.7.2: chip select wakes a radio that sleeps, and does not disturb one that starts.
        fn wait_awake(self: *Self) Error!void {
            self.connection.select(true);
            defer self.connection.select(false);
            try self.wait_at_least(20);
            try self.wait_ready();
        }

        fn set_tcxo_mode(self: *Self) Error!void {
            const steps = comptime to_timer_steps(options.tcxo_startup.to_us()) orelse @compileError("the TCXO is too slow");
            try self.command(&([_]u8{ 0x97, @backingInt(options.tcxo_voltage) } ++ big_endian(u24, steps)));
            // RM Figures 22 and 23, after the command, which may change it (SX 4.1.3).
            try self.command(&([_]u8{0x0D} ++ big_endian(u16, Register.clock_input_capacitor) ++ [_]u8{0}));
        }

        fn set_up_radio(self: *Self) Error!void {
            if (options.regulator == .step_down) try self.change_register(Register.converter, 1 << 6, true);
            try self.command(&.{ 0x96, @backingInt(options.regulator) });
            // ES 2.2.16.
            try self.change_register(Register.clamp, 0x1E, true);
            // LoRa. Has to come first (RM 4.8.4).
            try self.command(&.{ 0x8A, 1 });
            // The whole buffer is for one packet, sent or received.
            try self.command(&.{ 0x8F, 0, 0 });
            try self.command(&([_]u8{0x08} ++ big_endian(u16, IRQ.enabled) ++ big_endian(u16, IRQ.on_line) ++ [4]u8{ 0, 0, 0, 0 }));
        }

        fn apply(self: *Self, config: Config) Error!void {
            try self.command(&([_]u8{0x98} ++ image_band(config.frequency_hz)));
            const frequency: u32 = @intCast(((@as(u64, config.frequency_hz) << 25) + 16_000_000) / 32_000_000);
            try self.command(&([_]u8{0x86} ++ big_endian(u32, frequency)));
            // High power amplifier, duty cycle 4, size 7. This resets the current limit (SX 5.3).
            try self.command(&.{ 0x95, 4, 7, 0, 1 });
            try self.write_register(Register.current_limit, 0x38);
            // Ramps in 200 µs.
            try self.command(&.{ 0x8E, @bitCast(config.power_dbm), 4 });
            try self.command(&.{
                0x8B,
                @backingInt(config.spreading_factor),
                @backingInt(config.bandwidth),
                @backingInt(config.coding_rate),
                @intFromBool(config.low_data_rate()),
            });
            const word = @backingInt(config.sync_word);
            try self.write_register(Register.sync_word, word & 0xF0 | 4);
            try self.write_register(Register.sync_word + 1, word << 4 | 4);
            try self.check_errors();
            self.config = config;
        }

        fn fall_asleep(self: *Self) Error!void {
            try self.wait_ready();
            // Keeps the settings.
            try self.connection.transfer(&.{ 0x84, 1 << 2 }, &.{});
            // RM 4.7.2: no chip select in this time. A radio that sleeps is busy.
            try self.wait_at_least(500);
            if (!self.connection.is_busy()) return error.CommandRejected;
            self.phase = .asleep;
        }

        // Operations -------------------------------------------------------------------------------------

        fn start_transmission(self: *Self, payload: []const u8, timeout: u24) Error!void {
            try self.prepare(@intCast(payload.len), .standby);
            var bytes: [2 + buffer_size]u8 = undefined;
            bytes[0..2].* = .{ 0x0E, 0 };
            @memcpy(bytes[2..][0..payload.len], payload);
            try self.command(bytes[0 .. 2 + payload.len]);
            // ES 2.2.15.
            try self.change_register(Register.modulation_quality, 1 << 2, self.config.bandwidth != .khz500);
            const limit_us = 2 * from_timer_steps(timeout);
            try self.start(.transmitting, .transmit, limit_us, &([_]u8{0x83} ++ big_endian(u24, timeout)));
            try self.confirm_start(.transmit);
        }

        fn start_reception(self: *Self) Error!void {
            try self.prepare(self.config.implicit_length orelse buffer_size, .frequency_synthesis);
            // One packet, no timeout.
            try self.start(.listening, .receive, 0, &.{ 0x82, 0, 0, 0 });
            try self.confirm_start(.receive);
        }

        /// RM Table 28.
        const Search = struct {
            symbols_code: u8,
            peak: u8,

            fn of(spreading_factor: SpreadingFactor) ?Search {
                return switch (spreading_factor) {
                    .sf5, .sf6 => null,
                    .sf7, .sf8 => .{ .symbols_code = 1, .peak = 22 },
                    .sf9 => .{ .symbols_code = 2, .peak = 23 },
                    .sf10 => .{ .symbols_code = 2, .peak = 24 },
                    .sf11 => .{ .symbols_code = 2, .peak = 25 },
                    .sf12 => .{ .symbols_code = 2, .peak = 28 },
                };
            }
        };

        fn start_search(self: *Self, search: Search) Error!void {
            try self.prepare(buffer_size, .standby);
            try self.command(&.{ 0x88, search.symbols_code, search.peak, 10, 0, 0, 0, 0 });
            try self.start(.detecting, .receive, 16 * self.config.symbol_us() + busy_limit_us, &.{0xC5});
            // The manual gives no mode for a search. One that is over already has a status of its own.
            const status = try self.read_status();
            if (status.is_rejection() and try self.read_interrupts() == 0) return error.CommandRejected;
        }

        fn prepare(self: *Self, length: u8, after_packet: Mode) Error!void {
            try self.clear_interrupts(IRQ.all);
            _ = self.connection.take_interrupt();
            const config = self.config;
            try self.command(&([_]u8{0x8C} ++ big_endian(u16, config.preamble) ++ [_]u8{
                @intFromBool(config.implicit_length != null),
                length,
                @intFromBool(config.crc),
                @intFromBool(config.inverted_iq),
            }));
            // ES 2.2.18.
            try self.change_register(Register.iq_polarity, 1 << 2, !config.inverted_iq);
            try self.command(&.{ 0x93, @as(u8, @backingInt(after_packet)) << 4 });
        }

        fn start(self: *Self, phase: Phase, antenna: Antenna, limit_us: u64, bytes: []const u8) Error!void {
            try self.wait_ready();
            self.connection.set_antenna(antenna);
            self.deadline = self.clock.get_time_since_boot().add_duration(.from_us(limit_us));
            self.phase = phase;
            try self.connection.transfer(bytes, &.{});
            try self.wait_ready();
        }

        /// The operation may be over already. Then its interrupt shows.
        fn confirm_start(self: *Self, wanted: Mode) Error!void {
            for (0..2) |_| {
                const status, const answer = try self.exchange(2, &.{0x12});
                if (status.mode == wanted or std.mem.readInt(u16, &answer, .big) != 0) return;
            }
            return error.RadioStuck;
        }

        fn is_late(self: *const Self) bool {
            return self.clock.is_reached(self.deadline);
        }

        fn take_event(self: *Self, buffer: *[buffer_size]u8) Error!?Event {
            // Before the interrupts, so that an operation that ends now is not late.
            const late = self.phase != .listening and self.is_late();
            const interrupts = try self.read_interrupts();
            if (self.phase == .listening) return self.take_reception(interrupts, buffer);
            if (self.simple_result(interrupts)) |event| {
                self.finish(true) catch |err| self.fail_later(err);
                return event;
            }
            if (late) return error.RadioStuck;
            // A detected signal is reported when the search ends.
            const useless = interrupts & ~@as(u16, if (self.phase == .detecting) IRQ.cad_detected else 0);
            if (useless != 0) try self.clear_interrupts(useless);
            return null;
        }

        /// The event of a transmission or a search, which needs nothing but the interrupt bits.
        fn simple_result(self: *const Self, interrupts: u16) ?Event {
            return switch (self.phase) {
                .transmitting => if (interrupts & IRQ.tx_done != 0)
                    .sent
                else if (interrupts & IRQ.timeout != 0)
                    .timed_out
                else
                    null,
                .detecting => if (interrupts & IRQ.cad_done != 0)
                    .{ .activity = interrupts & IRQ.cad_detected != 0 }
                else
                    null,
                else => null,
            };
        }

        fn take_reception(self: *Self, seen: u16, buffer: *[buffer_size]u8) Error!?Event {
            if (seen & (IRQ.rx_done | IRQ.crc_error | IRQ.header_error) == 0) {
                // Whatever ends the reception from here on raises the line again.
                if (seen != 0) try self.clear_interrupts(seen);
                return null;
            }
            // After a bad header the radio still receives, and a packet may end before this.
            try self.set_mode(&.{0xC1}, .frequency_synthesis);
            const event = try self.read_reception(seen | try self.read_interrupts(), buffer);
            self.start_reception() catch |err| {
                if (event == null) return err;
                self.fail_later(err);
            };
            return event;
        }

        /// What the radio has received. It has to be stopped.
        fn read_reception(self: *Self, interrupts: u16, buffer: *[buffer_size]u8) Error!?Event {
            if (interrupts & IRQ.crc_error != 0) return .{ .corrupt = try self.read_signal() };
            if (interrupts & IRQ.rx_done == 0) return null;
            // Noise can pass for a header, whose own checksum is short. If that one has no CRC, no error shows.
            if (self.config.crc and self.config.implicit_length == null) {
                if (try self.read_register(Register.received_crc) & 1 << 4 == 0) return .{ .corrupt = try self.read_signal() };
            }
            const place = try self.query(2, &.{0x13});
            // Without a header the radio does not report the length.
            const length = self.config.implicit_length orelse place[0];
            if (length != 0) {
                try self.wait_ready();
                // The status byte comes before the payload.
                try self.connection.transfer(&.{ 0x1E, place[1], 0 }, buffer[0..length]);
                _ = try self.check_command();
            }
            return .{ .packet = .{ .length = length, .signal = try self.read_signal() } };
        }

        fn read_signal(self: *Self) Error!Signal {
            const answer = try self.query(3, &.{0x14});
            return .{ .rssi_dbm = to_dbm(answer[0]), .snr_quarter_db = @bitCast(answer[1]), .signal_rssi_dbm = to_dbm(answer[2]) };
        }

        fn end_operation(self: *Self, buffer: *[buffer_size]u8) Error!?Event {
            const before = try self.read_interrupts();
            var event = self.simple_result(before);
            self.end_now(before, buffer, &event) catch |err| {
                if (event == null) return err;
                self.fail_later(err);
            };
            return event;
        }

        /// `event` holds the result as soon as it is known, also when a later step fails.
        fn end_now(self: *Self, before: u16, buffer: *[buffer_size]u8, event: *?Event) Error!void {
            try self.set_mode(&.{ 0x80, 0 }, .standby);
            // The operation may have ended in between.
            const interrupts = before | try self.read_interrupts();
            event.* = if (self.phase == .listening)
                try self.read_reception(interrupts, buffer)
            else
                self.simple_result(interrupts);
            try self.finish(false);
        }

        /// The end of an operation: the antenna goes off once the radio is in standby.
        fn finish(self: *Self, wait: bool) Error!void {
            // The interrupt of a transmission comes before the amplifier has ramped down (SX 13.1.4).
            if (wait and self.phase == .transmitting) {
                var limit: PollLimit = .init(self.clock, busy_limit_us);
                while ((try self.read_status()).mode != .standby) if (limit.is_reached()) return error.RadioStuck;
            }
            self.connection.set_antenna(.off);
            try self.clear_interrupts(IRQ.all);
            self.phase = .idle;
        }

        /// The caller gets a result now, and the failure with the next call.
        fn fail_later(self: *Self, err: Error) void {
            _ = self.fail(err) catch {};
        }

        // Commands ---------------------------------------------------------------------------------------

        fn command(self: *Self, bytes: []const u8) Error!void {
            _ = try self.command_status(bytes);
        }

        fn command_status(self: *Self, bytes: []const u8) Error!Status {
            try self.wait_ready();
            try self.connection.transfer(bytes, &.{});
            return self.check_command();
        }

        /// The end of busy does not say that the command has worked (RM 4.7.8).
        fn check_command(self: *Self) Error!Status {
            const status = try self.read_status();
            if (status.is_rejection()) return error.CommandRejected;
            return status;
        }

        fn set_mode(self: *Self, bytes: []const u8, mode: Mode) Error!void {
            if ((try self.command_status(bytes)).mode != mode) return error.RadioStuck;
        }

        /// Also an error if the radio has rejected the command. Not while an operation runs, since its end
        /// leaves a status of its own.
        fn query(self: *Self, comptime count: usize, bytes: []const u8) Error![count]u8 {
            _, const answer = try self.exchange(count, bytes);
            _ = try self.check_command();
            return answer;
        }

        /// Sends a command whose answer is a status and `count` bytes.
        fn exchange(self: *Self, comptime count: usize, bytes: []const u8) Error!struct { Status, [count]u8 } {
            try self.wait_ready();
            var answer: [1 + count]u8 = undefined;
            try self.connection.transfer(bytes, &answer);
            // No mode has these values: nobody answers.
            if (answer[0] == 0x00 or answer[0] == 0xFF) return error.RadioStuck;
            return .{ @bitCast(answer[0]), answer[1..].* };
        }

        fn read_status(self: *Self) Error!Status {
            const status, _ = try self.exchange(0, &.{0xC0});
            return status;
        }

        fn read_interrupts(self: *Self) Error!u16 {
            _, const answer = try self.exchange(2, &.{0x12});
            return std.mem.readInt(u16, &answer, .big);
        }

        fn clear_interrupts(self: *Self, interrupts: u16) Error!void {
            try self.command(&([_]u8{0x02} ++ big_endian(u16, interrupts)));
        }

        fn check_errors(self: *Self) Error!void {
            const answer = try self.query(2, &.{0x17});
            if (std.mem.readInt(u16, &answer, .big) != 0) return error.HardwareFault;
        }

        /// RM 4.8.7 shows one zero byte, which clears nothing. SX 13.6.2 has two.
        fn clear_errors(self: *Self) Error!void {
            try self.command(&.{ 0x07, 0, 0 });
        }

        fn write_register(self: *Self, comptime address: u16, value: u8) Error!void {
            try self.command(&([_]u8{0x0D} ++ big_endian(u16, address) ++ [_]u8{value}));
        }

        fn change_register(self: *Self, comptime address: u16, comptime bits: u8, set: bool) Error!void {
            const old = try self.read_register(address);
            try self.write_register(address, if (set) old | bits else old & ~bits);
        }

        fn read_register(self: *Self, comptime address: u16) Error!u8 {
            const value = try self.query(1, &([_]u8{0x1D} ++ big_endian(u16, address)));
            return value[0];
        }

        fn wait_ready(self: *Self) Error!void {
            var limit: PollLimit = .init(self.clock, busy_limit_us);
            while (self.connection.is_busy()) if (limit.is_reached()) return error.RadioStuck;
        }

        /// Twice the time, from a change of the clock on: enough with a clock that counts in milliseconds, and
        /// with one that runs fast.
        fn wait_at_least(self: *Self, comptime us: u64) Error!void {
            const first = self.clock.get_time_since_boot().to_us();
            var limit: PollLimit = .init(self.clock, std.math.maxInt(u64));
            while (limit.latest_us == first) if (limit.is_reached()) return error.RadioStuck;
            limit = .init(self.clock, 2 * us);
            while (!limit.is_reached()) {}
            if (limit.polls_left == 0) return error.RadioStuck;
        }
    };
}

/// The end of a wait, also with a clock that stands still.
const PollLimit = struct {
    clock: ClockDevice,
    started_us: u64,
    latest_us: u64,
    limit_us: u64,
    polls_left: u32 = max_polls,

    /// More than there are between two steps of a clock that counts in milliseconds.
    const max_polls = if (builtin.is_test) 10_000 else 1_000_000;

    fn init(clock: ClockDevice, limit_us: u64) PollLimit {
        const now = clock.get_time_since_boot().to_us();
        return .{ .clock = clock, .started_us = now, .latest_us = now, .limit_us = limit_us };
    }

    fn is_reached(limit: *PollLimit) bool {
        const now = limit.clock.get_time_since_boot().to_us();
        if (now > limit.latest_us) {
            limit.latest_us = now;
            limit.polls_left = max_polls;
        } else limit.polls_left -|= 1;
        return limit.latest_us - limit.started_us >= limit.limit_us or limit.polls_left == 0;
    }
};

/// The radio's timer counts in steps of 15.625 µs (RM 4.8.3).
fn to_timer_steps(us: u64) ?u24 {
    return std.math.cast(u24, std.math.divCeil(u64, us * 8, 125) catch unreachable);
}

fn from_timer_steps(steps: u24) u64 {
    return @as(u64, steps) * 125 / 8;
}

fn to_dbm(value: u8) i16 {
    return -@as(i16, value >> 1);
}

/// RM Table 30. Between its bands, the thresholds of ST's driver for this radio.
fn image_band(frequency_hz: u32) [2]u8 {
    if (frequency_hz > 900_000_000) return .{ 0xE1, 0xE9 };
    if (frequency_hz > 850_000_000) return .{ 0xD7, 0xDB };
    if (frequency_hz > 770_000_000) return .{ 0xC1, 0xC5 };
    if (frequency_hz > 460_000_000) return .{ 0x75, 0x81 };
    return .{ 0x6B, 0x6F };
}

/// ES 2.2.14.
fn is_receive_only(frequency_hz: u32) bool {
    const distance = frequency_hz % 32_000_000;
    return @min(distance, 32_000_000 - distance) < 1_500_000;
}

fn big_endian(comptime T: type, value: T) [@divExact(@bitSizeOf(T), 8)]u8 {
    return @bitCast(std.mem.nativeToBig(T, value));
}

test {
    _ = @import("sx126x_test.zig");
}
