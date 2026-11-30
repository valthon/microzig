const std = @import("std");
const use_fake_registers = @import("i2c-test-options").use_fake_registers;
const microzig = @import("microzig");
const FlexComm = microzig.hal.FlexComm;
const SliceVector = microzig.utilities.SliceVector;

const I2C_Device = microzig.drivers.base.I2C_Device;

const assert = std.debug.assert;
const chip = microzig.chip;
const peripherals = chip.peripherals;

// Controller (master) only
// TODO: target (slave)
// TODO: 10 bit addressing
// TODO: better receive (with matching)
// TODO: SMBus
pub const LP_I2C = enum(u4) {
    _,

    pub const RegTy = *volatile chip.types.peripherals.LPI2C0;
    const Registers: [10]RegTy = .{
        peripherals.LPI2C0,
        peripherals.LPI2C1,
        peripherals.LPI2C2,
        peripherals.LPI2C3,
        peripherals.LPI2C4,
        peripherals.LPI2C5,
        peripherals.LPI2C6,
        peripherals.LPI2C7,
        peripherals.LPI2C8,
        peripherals.LPI2C9,
    };

    pub const Config = struct {
        baudrate: u32,
        mode: OperatingMode,
        relaxed: bool,
        enabled: bool,
        debug: bool,
        enable_doze: bool,
        ignore_nack: bool,
        pin_config: void = {},
        // TODO: is u32 overkill ?
        bus_idle_timeout: ?u32, // in ns
        pin_low_timeout: ?u32,
        sda_glitch_filter: ?u32, // in ns
        scl_glitch_filter: ?u32, // in ns
        // TODO: host request

        pub const OperatingMode = enum { standard, fast, fastplus, highspeed, ultrafast };

        pub const Default = Config{ .baudrate = 100_000, .mode = .standard, .relaxed = false, .enabled = true, .debug = false, .enable_doze = false, .ignore_nack = false, .bus_idle_timeout = null, .pin_low_timeout = null, .sda_glitch_filter = null, .scl_glitch_filter = null };
    };

    pub const Error = error{
        UnexpectedNack,
        ArbitrationLost,
        FifoError,
        PinLowTimeout,
        BusBusy,
        Timeout,
        BufferOverrun,
    };

    pub const ConfigError = error{UnsupportedBaudRate};

    /// Initializes the I2C controller.
    pub fn init(interface: u4, config: Config) ConfigError!LP_I2C {
        FlexComm.num(interface).init(.I2C);

        const i2c: LP_I2C = @fromBackingInt(interface);
        const regs = i2c.get_regs();
        i2c.reset();

        regs.MCFGR0.write(.{
            .HREN = .DISABLED, // TODO: host request
            .HRPOL = .ACTIVE_LOW,
            .HRSEL = .DISABLED,
            .HRDIR = .INPUT,

            .CIRFIFO = .DISABLED,
            .RDMO = .DISABLED, // TODO: address match
            .RELAX = @fromBackingInt(@intFromBool(config.relaxed)),
            .ABORT = .DISABLED,
        });
        regs.MCFGR1.write(.{
            .PRESCALE = .DIVIDE_BY_1,
            .AUTOSTOP = .DISABLED,
            .IGNACK = @fromBackingInt(@intFromBool(config.ignore_nack)),
            .TIMECFG = .IF_SCL_LOW,
            .STARTCFG = .BOTH_I2C_AND_LPI2C_IDLE,
            .STOPCFG = .ANY_STOP,
            .MATCFG = .DISABLED, // TODO
            .PINCFG = .OPEN_DRAIN_2_PIN, // TODO
        });
        const ns_per_cycle = 1_000_000_000 / i2c.get_flexcomm().get_clock();
        regs.MCFGR2.write(.{
            .BUSIDLE = 0, // set later since it depends on `prescale`
            .FILTSCL = if (config.scl_glitch_filter) |t| @intCast(t / ns_per_cycle) else 0,
            .FILTSDA = if (config.sda_glitch_filter) |t| @intCast(t / ns_per_cycle) else 0,
        });

        if (config.pin_low_timeout != null) @panic("TODO");
        // regs.MCFGR3.write(.{
        // .PINLOW =
        // });

        try i2c.set_baudrate(config.mode, config.baudrate);
        if (config.bus_idle_timeout) |t| {
            const prescaler: u8 = @as(u8, 1) << @backingInt(regs.MCFGR1.read().PRESCALE);
            regs.MCFGR2.modify_one("BUSIDLE", @intCast(t / ns_per_cycle / prescaler));
        }

        if (config.enabled) i2c.set_enabled(true);

        return i2c;
    }

    /// Resets the I2C interface and deinit the corresponding FlexComm interface.
    pub fn deinit(i2c: LP_I2C) void {
        i2c.reset();
        FlexComm.num(i2c.get_n()).deinit();
    }

    /// Resets the I2C interface.
    pub fn reset(i2c: LP_I2C) void {
        i2c.get_regs().MCR.write(.{ .RST = .RESET, .MEN = .DISABLED, .DBGEN = .DISABLED, .DOZEN = .DISABLED, .RRF = .RESET, .RTF = .RESET });
        i2c.get_regs().MCR.modify_one("RST", .NOT_RESET);
    }

    pub fn is_bus_busy(i2c: LP_I2C) bool {
        return i2c.get_regs().MSR.read().BBF == .BUSY;
    }

    /// Returns an error if any is indicated by the status register.
    pub fn check_flags(i2c: LP_I2C) Error!void {
        return i2c.check_status(i2c.get_regs().MSR.read());
    }

    fn check_status(i2c: LP_I2C, MSR: @FieldType(chip.types.peripherals.LPI2C0, "MSR").underlying_type) Error!void {
        // MCXN947_cm33_core0.xml, LPI2C0.MSR: NDF through PLTF are bits 10–13.
        // Acknowledge only sampled errors. STOP and newly latched errors stay pending.
        const errors = @as(u32, @bitCast(MSR)) & controller_error_flags;
        if (errors == 0) return;
        i2c.get_regs().MSR.write_raw(errors);

        if (MSR.NDF == .INT_YES) return error.UnexpectedNack;
        if (MSR.ALF == .INT_YES) return error.ArbitrationLost;
        if (MSR.FEF == .INT_YES) return error.FifoError;
        return error.PinLowTimeout;
    }

    pub fn clear_flags(i2c: LP_I2C) void {
        // MCXN947_cm33_core0.xml, LPI2C0.MSR: EPF through STF (bits 8–15)
        // are oneToClear. Write only those bits without reading back MSR.
        i2c.get_regs().MSR.write_raw(0xff00);
    }

    fn reset_fifos(i2c: LP_I2C) void {
        i2c.get_regs().MCR.modify(.{ .RRF = .RESET, .RTF = .RESET });
    }

    fn get_n(i2c: LP_I2C) u4 {
        return @backingInt(i2c);
    }

    pub fn get_regs(i2c: LP_I2C) if (use_fake_registers) *TestRegisters else RegTy {
        if (use_fake_registers) return &test_registers[i2c.get_n()];
        return LP_I2C.Registers[i2c.get_n()];
    }

    fn get_flexcomm(i2c: LP_I2C) FlexComm {
        return FlexComm.num(i2c.get_n());
    }

    /// Sets the baudrate for the controller (master).
    /// `highspeed` and `ultrafast` modes are currently unimplemented.
    ///
    /// Note that the baudrate depends on the flexcomm's interface clock: changing the clock will change the baudrate.
    pub fn set_baudrate(i2c: LP_I2C, mode: Config.OperatingMode, baudrate: u32) ConfigError!void {
        const lpi2c_clk_f = i2c.get_flexcomm().get_clock();
        const regs = i2c.get_regs();
        // We currently assume these are negligible, but it could be useful
        // to make them configurable
        const scl_risetime: u8 = 0;
        const sda_risetime: u8 = 0;

        // time constraints from I2C's specification (UM10204)
        // we use the unit of 10ns to avoid floats
        //
        // see the comments above the definition of `sethold` below for more details
        const max_baudrate: u32, const min_sethold: u32, const min_clk_low: u32, const min_clk_high: u32 = switch (mode) {
            //               baudrate (Hz), sethold (10ns), clk_lo (10ns), clk_hi (10ns)
            .standard => .{ 100_000, 470, 470, 400 },
            .fast => .{ 400_000, 60, 130, 60 },
            .fastplus => .{ 1_000_000, 260, 50, 26 },
            else => @panic("Invalid mode"),
        };
        // to convert from 10ns to 1s, we divide by 10^8
        const conv_factor = std.math.pow(u32, 10, 8);
        if (baudrate > max_baudrate) return error.UnsupportedBaudRate;

        // The variables used here correspond to the ones in NXP's reference manual
        // of the LPI2C module, plus a few others

        // baudrate = 1/t_SCL
        // t_SCL = (clk_hi + clk_lo + 2 + scl_latency) * 2^prescale   *  lpi2c_clk_t = 1/baudrate
        // scl_latency = floor((2 + filt_scl + scl_risetime) / 2^prescale)
        //
        // => clk_hi + clk_lo = lpi2c_clk_f / baudrate / 2^prescale - 2 - scl_latency
        //
        //
        // 1/baudrate >= 1/limits[0]
        // clk_hi + clk_lo + 2 + scl_latency >= (lpi2c_clk_f / 2^prescale) / limits[0] >= 1 / limits[0]

        // TODO: maybe use the config provided by the user so the remaining has the chance to be done at comptime ?
        const filt_scl, const filt_sda = blk: {
            const mcfgr2 = regs.MCFGR2.read();
            break :blk .{ mcfgr2.FILTSCL, mcfgr2.FILTSDA };
        };
        var best_prescale: ?u3 = 0;
        var @"best clk_hi + clk_lo": u7 = 0;
        var best_err: u32 = std.math.maxInt(u32);

        for (0..8) |p| {
            const prescale: u3 = @intCast(p);
            const scl_latency: u8 = (2 + filt_scl + scl_risetime) >> prescale;

            if ((lpi2c_clk_f / baudrate) >> prescale < 2 + scl_latency) break;

            const @"clk_hi + clk_lo": u32 = ((lpi2c_clk_f / baudrate) >> prescale) - 2 - scl_latency;
            // the max available for clk_hi and clk_lo is both 63
            if (@"clk_hi + clk_lo" > 126) continue; // we need a bigger prescaler

            const computed_baudrate = lpi2c_clk_f / (@"clk_hi + clk_lo" + 2 + scl_latency) << prescale;
            const err = if (computed_baudrate > baudrate) computed_baudrate - baudrate else baudrate - computed_baudrate;
            if (computed_baudrate > max_baudrate) continue;
            // TODO: do we want the smallest or the largest prescaler ?
            if (err < best_err) {
                best_err = err;
                best_prescale = @intCast(prescale);
                @"best clk_hi + clk_lo" = @intCast(@"clk_hi + clk_lo");
                if (err == 0) break;
            }
        }

        if (best_prescale == null) return error.UnsupportedBaudRate;

        const prescale = best_prescale.?;
        const sda_latency: u8 = (2 + filt_sda + scl_risetime) >> prescale;
        const scl_latency: u8 = (2 + filt_scl + sda_risetime) >> prescale;

        // We want clk_lo >= clk_hi to let more time for the signal to settle
        // we start from a duty cycle of ~50% and then adjust the timings
        // because we are guaranteed that (clk_hi + clk_lo + 2 + scl_latency) >= 1/limits[0] >= t_low_min + t_high_min >= 2 × t_high_min
        // ...
        var clk_lo: u6 = @intCast(std.math.divCeil(u7, @"best clk_hi + clk_lo", 2) catch unreachable);

        // t_low = (clk_lo + 1) × 2^prescale  × lpi2c_clk_t >= min_clk_low
        // <=>                   (clk_lo + 1) × 2^prescale  >= min_clk_low × lpi2c_clk_f  (with `min_clk_low` in seconds)
        const min_low_cycle_count: u32 = @intCast(std.math.divCeil(u64, @as(u64, min_clk_low) * lpi2c_clk_f, conv_factor) catch unreachable);
        while (((clk_lo + 1) << prescale) < min_low_cycle_count) {
            clk_lo += 1;
        }
        const clk_hi: u6 = @intCast(@"best clk_hi + clk_lo" - clk_lo);

        assert(((clk_hi + 1 + scl_latency) << prescale) >= @as(u64, min_clk_high) * lpi2c_clk_f / conv_factor);
        assert(((clk_lo + 1) << prescale) >= @as(u64, min_clk_low) * lpi2c_clk_f / conv_factor);

        // corresponds somewhat to t_HD;STA, t_SU;STA and t_SU;STO
        // per I2C spec, we must have
        // t_HD;STA >= 4.0µs, 0.6µs, 0.26µs (in standard, fast, fast+ mode)
        // t_SU;STA >= 4.7µs, 0.6µs, 0.26µs (in standard, fast, fast+ mode)
        // t_SU;STO >= 4.0µs, 0.6µs, 0.26µs (in standard, fast, fast+ mode)
        // `min_sethold` is the max of that
        //
        // we need t_hold = (sethold + 1 + scl_latency) × 2^prescale × lpi2c_clk_t >= min_sethold (s)
        // => sethold >= min_sethold (s) × lpi2c_clk_f / 2^prescale - scl_latency - 1
        const sethold = ((@as(u64, min_sethold) * lpi2c_clk_f / conv_factor) >> prescale) - scl_latency;

        // corresponds to t_HD;DAT, t_VD;DAT and t_VD;ACK
        // min: 0
        // max: t_low
        //
        // I am not sure about what value to chose, so I take the highest possible
        // to maximize the time the value in the data bus is available
        const datavd = clk_lo - sda_latency - 1; // given by NXP's doc

        // minimize time disabled by disabling here
        const enabled = i2c.disable();
        defer i2c.set_enabled(enabled);
        regs.MCCR0.write(.{ .CLKLO = clk_lo, .CLKHI = clk_hi, .SETHOLD = @intCast(sethold), .DATAVD = @intCast(datavd) });

        regs.MCFGR1.modify_one("PRESCALE", @fromBackingInt(prescale));
    }

    /// Computes the current baudrate.
    /// Depends on the flexcomm's interface clock.
    /// Changing the clock will change the baudrate.
    pub fn get_actual_baudrate(i2c: LP_I2C) f32 {
        const regs = i2c.get_regs();
        const MCCR0 = regs.MCCR0.read();
        const MCFGR1 = regs.MCFGR1.read();
        const prescale = @backingInt(MCFGR1.PRESCALE);
        const clk = i2c.get_flexcomm().get_clock();

        const filt_scl: u8 = regs.MCFGR2.read().FILTSCL;
        const scl_risetime = 0;
        const scl_latency: u8 = (2 + filt_scl + scl_risetime) >> prescale;
        var computed_baudrate: f32 = @floatFromInt(clk);
        computed_baudrate /= @floatFromInt(@as(u8, MCCR0.CLKLO) + MCCR0.CLKHI + 2 + scl_latency);
        computed_baudrate /= std.math.pow(f32, 2, @floatFromInt(prescale));

        return computed_baudrate;
    }

    /// Disables the I2C interface and return whether it was enabled.
    pub fn disable(i2c: LP_I2C) bool {
        const regs = i2c.get_regs();
        var MCR = regs.MCR.read();
        const enabled = MCR.MEN == .ENABLED;

        MCR.MEN = .DISABLED;
        regs.MCR.write(MCR);
        return enabled;
    }

    pub fn set_enabled(i2c: LP_I2C, enabled: bool) void {
        i2c.get_regs().MCR.modify_one("MEN", if (enabled) .ENABLED else .DISABLED);
    }

    //
    // Read / Write functions
    //

    fn can_read(i2c: LP_I2C) bool {
        return i2c.get_fifo_counts().rx > 0;
    }

    pub fn can_write(i2c: LP_I2C) bool {
        return i2c.get_fifo_counts().tx < i2c.get_fifo_sizes().tx;
    }

    // The `PARAM` register is readonly with default value of 3
    // for `MTXFIFO` and `MRXFIFO`
    pub fn get_fifo_sizes(i2c: LP_I2C) struct { tx: u16, rx: u16 } {
        _ = i2c;
        // const param = i2c.get_regs().PARAM.read();
        // return .{ @as(u16, 1) << param.MTXFIFO, @as(u16, 1) << param.MRXFIFO };
        return .{ .tx = 8, .rx = 8 };
    }

    pub fn get_fifo_counts(i2c: LP_I2C) struct { tx: u8, rx: u8 } {
        const MFSR = i2c.get_regs().MFSR.read();
        return .{ .tx = MFSR.TXCOUNT, .rx = MFSR.RXCOUNT };
    }

    /// Sends a I2C start. Blocks until the start command can be written in the tx fifo.
    /// Does not block until the start has been sent.
    /// If a repeated START times out before it is queued, the caller must close the
    /// previously opened transfer with `send_stop_blocking`.
    pub fn send_start_blocking(i2c: LP_I2C, address: u7, mode: enum(u2) { write = 0, read = 1 }) Error!void {
        try i2c.wait_for_tx_space();

        i2c.get_regs().MTDR.write(.{ .DATA = (@as(u8, address) << 1) | @backingInt(mode), .CMD = .GENERATE_START_AND_TRANSMIT_ADDRESS_IN_DATA_7_THROUGH_0 });
    }

    /// Sends an I2C STOP and waits for detection or an error.
    /// Attempts bounded recovery before returning a software Timeout.
    pub fn send_stop_blocking(i2c: LP_I2C) Error!void {
        var phase: TransferPhase = .data;
        i2c.finish_blocking(&phase) catch |err| return i2c.recover_timeout(err, phase);
    }

    fn queue_stop(i2c: LP_I2C) void {
        const regs = i2c.get_regs();
        regs.MSR.write_raw(clear_sdf);
        regs.MTDR.write(.{ .DATA = 0, .CMD = .GENERATE_STOP_CONDITION });
    }

    fn finish_blocking(i2c: LP_I2C, phase: *TransferPhase) Error!void {
        try i2c.wait_for_tx_space();
        i2c.queue_stop();
        phase.* = .stop_queued;
        try wait_until(i2c, .stop, poll_limit);
        i2c.get_regs().MSR.write_raw(clear_sdf);
    }

    fn recover_timeout(i2c: LP_I2C, err: Error, phase: TransferPhase) Error {
        if (err != error.Timeout or phase == .idle) return err;

        const regs = i2c.get_regs();
        if (phase == .data) {
            // MCXNP184M150F70RM, LPI2C MCR.RTF/RRF, MSR.MBF and MTDR.CMD.
            // Discard outstanding commands so a full TX FIFO cannot block STOP.
            i2c.reset_fifos();
            if (regs.MSR.read().MBF == .IDLE) {
                i2c.clear_recovery_flags(.data);
                return err;
            }
            i2c.queue_stop();
        }

        // Give an already queued STOP time to complete without replacing it.
        for (0..poll_limit) |_| {
            // An idle controller can still have commands queued behind a busy bus.
            const tx_empty = regs.MFSR.read().TXCOUNT == 0;
            const status = regs.MSR.read();
            if (status.MBF == .IDLE and tx_empty) {
                regs.MCR.modify(.{ .RRF = .RESET });
                i2c.clear_recovery_flags(.stop_queued);
                return err;
            }
            // A receive command already executing can still fill RX before STOP.
            if (i2c.can_read()) _ = regs.MRDR.read();
        }
        i2c.reset_after_timeout();
        return err;
    }

    fn clear_recovery_flags(i2c: LP_I2C, phase: TransferPhase) void {
        const regs = i2c.get_regs();
        // Resample after cleanup. Errors observed here belong to the timed-out
        // transfer, and events outside this sample must stay pending.
        const stop_flag: u32 = if (phase == .stop_queued) clear_sdf else 0;
        const mask = controller_error_flags | stop_flag;
        const flags = @as(u32, @bitCast(regs.MSR.read())) & mask;
        if (flags != 0) regs.MSR.write_raw(flags);
    }

    fn reset_after_timeout(i2c: LP_I2C) void {
        // MCXNP184M150F70RM, LPI2C MCR.RST. Reset the controller so an
        // executing receive cannot stall before STOP and pending commands
        // cannot start after the timeout has been returned.
        const regs = i2c.get_regs();
        const control = regs.MCR.read();
        var config: [controller_config_registers.len]u32 = undefined;
        inline for (controller_config_registers, 0..) |name, index|
            config[index] = @bitCast(@field(regs, name).read());

        i2c.reset();
        inline for (controller_config_registers, 0..) |name, index|
            @field(regs, name).write_raw(config[index]);
        regs.MCR.write(.{ .MEN = control.MEN, .DOZEN = control.DOZEN, .DBGEN = control.DBGEN });
    }

    fn wait_for_tx_space(i2c: LP_I2C) Error!void {
        return wait_until(i2c, .tx_space, poll_limit);
    }

    pub fn send_blocking(i2c: LP_I2C, address: u7, data: []const u8) Error!void {
        const MTDR: *volatile u8 = @ptrCast(&i2c.get_regs().MTDR);

        if (i2c.is_bus_busy()) return error.BusBusy;
        i2c.clear_flags();

        try i2c.send_start_blocking(address, .write);
        var phase: TransferPhase = .data;

        for (data) |c| {
            i2c.wait_for_tx_space() catch |err| return i2c.recover_timeout(err, phase);
            MTDR.* = c;
        }
        i2c.finish_blocking(&phase) catch |err| return i2c.recover_timeout(err, phase);
    }

    // Follows the linux kernel's approach
    pub const I2C_Msg = struct {
        flags: packed struct(u8) {
            direction: enum(u1) { write = 0, read = 1 },
            padding: u7 = 0,
            // ten_bit: bool = false
        },
        address: u16,
        chunks: union { read: []const []u8, write: []const []const u8 },

        fn for_read(address: u16, chunks: []const []u8) I2C_Msg {
            return .{ .address = address, .flags = .{ .direction = .read }, .chunks = .{ .read = chunks } };
        }

        fn has_data(message: I2C_Msg) bool {
            const chunks: []const []const u8 = switch (message.flags.direction) {
                .read => message.chunks.read,
                .write => message.chunks.write,
            };
            for (chunks) |chunk| {
                if (chunk.len != 0) return true;
            }
            return false;
        }
    };

    pub fn transfer_blocking(i2c: LP_I2C, messages: []const I2C_Msg) Error!void {
        for (messages) |message| {
            if (message.flags.direction == .read) try i2c.check_read_size(message.chunks.read);
        }

        // TODO: retries
        if (i2c.is_bus_busy()) return error.BusBusy;
        i2c.clear_flags();

        var phase: TransferPhase = .idle;
        for (messages) |message| {
            if (!message.has_data()) continue;
            const result = switch (message.flags.direction) {
                .read => i2c.read_message(message, &phase),
                .write => i2c.write_message(message, &phase),
            };
            result catch |err| return i2c.recover_timeout(err, phase);
        }

        if (phase == .data)
            i2c.finish_blocking(&phase) catch |err| return i2c.recover_timeout(err, phase);
    }

    /// Sends `START` and the bytes to the given address.
    /// Skips empty datagrams.
    /// Leaves the transfer open on success. On Timeout after queuing START,
    /// attempts bounded recovery. If START could not be queued, the caller
    /// must close any previously opened transfer with `send_stop_blocking`.
    /// Does not check if the bus is busy and does not clear flags beforehand.
    pub fn writev_blocking(i2c: LP_I2C, msg: I2C_Msg) Error!void {
        var phase: TransferPhase = .idle;
        i2c.write_message(msg, &phase) catch |err| return i2c.recover_timeout(err, phase);
    }

    fn write_message(i2c: LP_I2C, msg: I2C_Msg, phase: *TransferPhase) Error!void {
        assert(msg.flags.direction == .write);
        const MTDR: *volatile u8 = @ptrCast(&i2c.get_regs().MTDR);

        const write_vec = SliceVector([]const u8).init(msg.chunks.write);
        if (write_vec.size() == 0) return; // other impls return error.NoData

        // TODO: 10 bit addresses support
        try i2c.send_start_blocking(@truncate(msg.address), .write);
        phase.* = .data;

        var iter = write_vec.iterator();
        while (iter.next_element()) |element| {
            try i2c.wait_for_tx_space();
            MTDR.* = element.value;
        }
    }

    /// Sends `START` and reads the bytes from the given address.
    /// Leaves the transfer open on success. On Timeout after queuing START,
    /// attempts bounded recovery. If START could not be queued, the caller
    /// must close any previously opened transfer with `send_stop_blocking`.
    /// Does not check if the bus is busy and does not clear flags beforehand.
    ///
    /// Returns BufferOverrun if the receive vectors exceed the receive command capacity.
    pub fn readv_blocking(i2c: LP_I2C, msg: I2C_Msg) Error!void {
        assert(msg.flags.direction == .read);
        try i2c.check_read_size(msg.chunks.read);
        var phase: TransferPhase = .idle;
        i2c.read_message(msg, &phase) catch |err| return i2c.recover_timeout(err, phase);
    }

    fn read_message(i2c: LP_I2C, msg: I2C_Msg, phase: *TransferPhase) Error!void {
        assert(msg.flags.direction == .read);

        const read_vec = SliceVector([]u8).init(msg.chunks.read);
        var len = read_vec.size();
        if (len == 0) return; // other impls return error.NoData

        // TODO: 10 bit addresses support
        try i2c.send_start_blocking(@truncate(msg.address), .read);
        phase.* = .data;

        // Because the tx fifo has a size of 8
        // we can issue at most eight 256 bytes read at once.
        // It is possible to issue other read commands after we started reading, but
        // note that the controller will send a NACK after the last read command
        // if it is not followed by an other read.
        // Reading more than 8 × 256 bytes is therefore currently unimplemented.
        while (len > 0) {
            const chunk_len = @min(256, len);
            len -= chunk_len;

            try i2c.wait_for_tx_space();
            i2c.get_regs().MTDR.write(.{ .DATA = @intCast(chunk_len - 1), .CMD = .RECEIVE_DATA_7_THROUGH_0_PLUS_ONE });
        }

        var iter = read_vec.iterator();
        while (iter.next_element_ptr()) |element| {
            element.value_ptr.* = try wait_until(i2c, .rx_byte, poll_limit);
        }
    }

    fn check_read_size(i2c: LP_I2C, chunks: []const []u8) Error!void {
        var remaining = @as(usize, i2c.get_fifo_sizes().tx) * 256;
        for (chunks) |chunk| {
            if (chunk.len > remaining) return error.BufferOverrun;
            remaining -= chunk.len;
        }
    }

    pub fn i2c_device(i2c: LP_I2C) I2C_Device {
        return .{ .ptr = i2c.encode_context(), .vtable = &.{ .readv_fn = readv, .writev_fn = writev, .writev_then_readv_fn = writev_then_readv } };
    }
    fn encode_context(i2c: LP_I2C) *anyopaque {
        // The opaque value carries an instance number and is never dereferenced.
        return @ptrFromInt(@as(usize, i2c.get_n()) + 1);
    }

    fn decode_context(context: *anyopaque) LP_I2C {
        return @fromBackingInt(@intCast(@intFromPtr(context) - 1));
    }
};

const TransferPhase = enum { idle, data, stop_queued };
const clear_sdf = 1 << 9;
const controller_error_flags = 0x3c00;
const controller_config_registers = .{
    "MCFGR0", "MCFGR1", "MCFGR2", "MCFGR3", "MDMR", "MCCR0", "MCCR1", "MFCR", "MDER", "MIER",
};

// Per-event software limit. A fresh budget for each byte or command lets
// long transfers continue while they make progress, without requiring a timer.
const poll_limit = if (use_fake_registers) 4 else 10_000_000;
const WaitEvent = enum { tx_space, stop, rx_byte };

fn wait_until(i2c: anytype, comptime event: WaitEvent, limit: usize) LP_I2C.Error!(if (event == .rx_byte) u8 else void) {
    // Take a poll from the budget before reading any hardware event.
    for (0..limit) |_| {
        if (event != .stop) try i2c.check_flags();
        switch (event) {
            .tx_space => if (i2c.can_write()) return,
            // MCXNP184M150F70RM, LPI2C MCFGR1.STOPCFG, MSR.SDF/MBF and MFSR.TXCOUNT.
            .stop => {
                // With ANY_STOP, SDF can latch before our queued START runs.
                const tx_empty = i2c.get_fifo_counts().tx == 0;
                const status = i2c.get_regs().MSR.read();
                try i2c.check_status(status);
                if (status.SDF == .INT_YES and status.MBF == .IDLE and tx_empty) return;
            },
            .rx_byte => {
                const data = i2c.get_regs().MRDR.read();
                if (data.RXEMPTY != .EMPTY) return data.DATA;
            },
        }
    }
    return error.Timeout;
}

// TODO: check for reserved addresses
fn writev(d: *anyopaque, addr: I2C_Device.Address, datagrams: []const []const u8) I2C_Device.Error!void {
    const dev = LP_I2C.decode_context(d);
    const message: LP_I2C.I2C_Msg = .{ .address = @backingInt(addr), .flags = .{ .direction = .write }, .chunks = .{ .write = datagrams } };
    dev.transfer_blocking(&.{message}) catch |err| switch (err) {
        LP_I2C.Error.UnexpectedNack, LP_I2C.Error.FifoError, LP_I2C.Error.BusBusy, LP_I2C.Error.ArbitrationLost => {
            std.log.debug("ew: {}\n", .{err});
            return I2C_Device.Error.UnknownAbort;
        },
        LP_I2C.Error.PinLowTimeout, LP_I2C.Error.Timeout => return I2C_Device.Error.Timeout,
        error.BufferOverrun => return error.BufferOverrun,
    };
}
fn readv(d: *anyopaque, addr: I2C_Device.Address, datagrams: []const []u8) I2C_Device.Error!usize {
    const dev = LP_I2C.decode_context(d);
    const message = LP_I2C.I2C_Msg.for_read(@backingInt(addr), datagrams);
    dev.transfer_blocking(&.{message}) catch |err| switch (err) {
        LP_I2C.Error.UnexpectedNack, LP_I2C.Error.FifoError, LP_I2C.Error.BusBusy, LP_I2C.Error.ArbitrationLost => {
            std.log.debug("er: {}\n", .{err});
            return I2C_Device.Error.UnknownAbort;
        },
        LP_I2C.Error.PinLowTimeout, LP_I2C.Error.Timeout => return I2C_Device.Error.Timeout,
        error.BufferOverrun => return error.BufferOverrun,
    };

    return SliceVector([]u8).init(datagrams).size();
}

fn writev_then_readv(
    d: *anyopaque,
    addr: I2C_Device.Address,
    write_chunks: []const []const u8,
    read_chunks: []const []u8,
) I2C_Device.Error!void {
    const dev = LP_I2C.decode_context(d);
    const messages: []const LP_I2C.I2C_Msg = &.{ .{ .address = @backingInt(addr), .flags = .{ .direction = .write }, .chunks = .{ .write = write_chunks } }, LP_I2C.I2C_Msg.for_read(@backingInt(addr), read_chunks) };
    dev.transfer_blocking(messages) catch |err| switch (err) {
        LP_I2C.Error.UnexpectedNack, LP_I2C.Error.FifoError, LP_I2C.Error.BusBusy, LP_I2C.Error.ArbitrationLost => {
            std.log.debug("erw: {}\n", .{err});
            return I2C_Device.Error.UnknownAbort;
        },
        LP_I2C.Error.PinLowTimeout, LP_I2C.Error.Timeout => return I2C_Device.Error.Timeout,
        error.BufferOverrun => return error.BufferOverrun,
    };
}

// TODO: use the register VERID to check the presence of controller mode

var test_registers: [10]TestRegisters = @splat(.{});

const TestRegisters = struct {
    const Registers = chip.types.peripherals.LPI2C0;
    const Control = @FieldType(Registers, "MCR").underlying_type;
    const Status = @FieldType(Registers, "MSR").underlying_type;
    const Command = @FieldType(Registers, "MTDR").underlying_type;
    const Receive = @FieldType(Registers, "MRDR").underlying_type;

    MCR: struct {
        value: Control = .{ .MEN = .ENABLED },
        tx_resets: usize = 0,
        controller_resets: usize = 0,

        fn read(control: *@This()) Control {
            return control.value;
        }

        fn write(control: *@This(), value: Control) void {
            const regs: *TestRegisters = @fieldParentPtr("MCR", control);
            control.value = value;
            if (value.RST != .RESET) return;
            control.controller_resets += 1;
            regs.MSR.bus_active = false;
            regs.MSR.stop_pending = false;
            regs.MSR.flags = .{};
            regs.MRDR.remaining = 0;
            regs.MFSR.raw = 0;
            inline for (controller_config_registers) |name| @field(regs, name).write_raw(0);
        }

        fn modify_one(control: *@This(), comptime name: []const u8, value: @FieldType(Control, name)) void {
            @field(control.value, name) = value;
        }

        fn modify(control: *@This(), changes: anytype) void {
            const regs: *TestRegisters = @fieldParentPtr("MCR", control);
            if (@hasField(@TypeOf(changes), "RTF")) {
                control.tx_resets += 1;
                regs.MFSR.modify_one("TXCOUNT", 0);
                if (regs.MSR.nack_on_tx_reset) regs.MSR.flags.NDF = .INT_YES;
            }
            regs.MFSR.modify_one("RXCOUNT", 0);
        }
    } = .{},
    MCFGR0: @FieldType(Registers, "MCFGR0") = .{ .raw = 0 },
    MCFGR1: @FieldType(Registers, "MCFGR1") = .{ .raw = 0 },
    MCFGR2: @FieldType(Registers, "MCFGR2") = .{ .raw = 0 },
    MCFGR3: @FieldType(Registers, "MCFGR3") = .{ .raw = 0 },
    MDMR: @FieldType(Registers, "MDMR") = .{ .raw = 0 },
    MCCR0: @FieldType(Registers, "MCCR0") = .{ .raw = 0 },
    MCCR1: @FieldType(Registers, "MCCR1") = .{ .raw = 0 },
    MFCR: @FieldType(Registers, "MFCR") = .{ .raw = 0 },
    MDER: @FieldType(Registers, "MDER") = .{ .raw = 0 },
    MIER: @FieldType(Registers, "MIER") = .{ .raw = 0 },
    MFSR: @FieldType(Registers, "MFSR") = .{ .raw = 0 },
    MSR: struct {
        flags: Status = .{},
        latch_before_clear: u32 = 0,
        bus_active: bool = false,
        stop_pending: bool = false,
        stop_reads: usize = 0,
        detect_stop: bool = true,
        stop_at: usize = 3,
        nack_at_stop: bool = false,
        nack_on_tx_reset: bool = false,

        fn read(status: *@This()) Status {
            const regs: *TestRegisters = @fieldParentPtr("MSR", status);
            if (status.stop_pending) {
                status.stop_reads += 1;
                if (regs.hold_start and status.stop_reads == 1) status.flags.SDF = .INT_YES;
                const can_stop = !regs.hold_start and regs.MRDR.progress_before_stop(regs, status.stop_reads);
                if (status.detect_stop and status.stop_reads >= status.stop_at and can_stop) {
                    status.stop_pending = false;
                    status.flags.SDF = .INT_YES;
                    if (status.nack_at_stop) status.flags.NDF = .INT_YES;
                    status.bus_active = false;
                }
            }
            var sample = status.flags;
            if (status.bus_active) {
                sample.BBF = .BUSY;
                sample.MBF = .BUSY;
            }
            if (regs.hold_start and regs.MFSR.read().TXCOUNT != 0) sample.BBF = .BUSY;
            return sample;
        }

        fn write_raw(status: *@This(), mask: u32) void {
            const pending = @as(u32, @bitCast(status.flags)) | status.latch_before_clear;
            status.latch_before_clear = 0;
            status.flags = @bitCast(pending & ~(mask & 0xff00));
        }
    } = .{},
    MTDR: extern struct {
        // The driver's byte stores target the DATA byte at the start of MTDR.
        data: u8 = 0,
        last_command: Command = .{},
        address_byte: u8 = 0,
        status_at_start: Status = .{},
        stop_writes: u32 = 0,

        fn write(tx: *@This(), command: Command) void {
            tx.last_command = command;
            const regs: *TestRegisters = @alignCast(@fieldParentPtr("MTDR", tx));
            if (regs.hold_start) regs.MFSR.modify_one("TXCOUNT", regs.MFSR.read().TXCOUNT + 1);
            if (command.CMD == .GENERATE_START_AND_TRANSMIT_ADDRESS_IN_DATA_7_THROUGH_0) {
                tx.address_byte = command.DATA;
                tx.status_at_start = regs.MSR.flags;
                regs.MSR.bus_active = !regs.hold_start;
                if (regs.stall_tx_after_start) regs.MFSR.modify_one("TXCOUNT", 8);
            } else if (command.CMD == .GENERATE_STOP_CONDITION) {
                tx.stop_writes += 1;
                regs.MSR.stop_reads = 0;
                regs.MSR.stop_pending = true;
            } else if (command.CMD == .RECEIVE_DATA_7_THROUGH_0_PLUS_ONE) {
                regs.MRDR.remaining += @as(usize, command.DATA) + 1;
            }
        }
    } = .{},
    MRDR: struct {
        next_byte: u8 = 0x51,
        stall: bool = false,
        remaining: usize = 0,
        resume_at: ?usize = null,
        peak_rx: u8 = 0,
        discarded: usize = 0,

        fn progress_before_stop(rx: *@This(), regs: *TestRegisters, poll: usize) bool {
            const resume_at = rx.resume_at orelse return true;
            if (poll < resume_at) return false;

            // The running command survives FIFO reset and a queued STOP.
            const available = regs.MFSR.read().RXCOUNT;
            const incoming: @TypeOf(available) = @intCast(@min(8 - available, rx.remaining));
            rx.remaining -= incoming;
            const filled = available + incoming;
            regs.MFSR.modify_one("RXCOUNT", filled);
            rx.peak_rx = @max(rx.peak_rx, filled);
            return rx.remaining == 0;
        }

        fn read(rx: *@This()) Receive {
            const regs: *TestRegisters = @alignCast(@fieldParentPtr("MRDR", rx));
            if (rx.resume_at != null) {
                const available = regs.MFSR.read().RXCOUNT;
                if (available == 0) return .{};
                regs.MFSR.modify_one("RXCOUNT", available - 1);
                rx.discarded += 1;
            } else {
                if (rx.stall or rx.remaining == 0) return .{};
                rx.remaining -= 1;
            }
            defer rx.next_byte +%= 1;
            return .{ .DATA = rx.next_byte, .RXEMPTY = .NOT_EMPTY };
        }
    } = .{},
    hold_start: bool = false,
    stall_tx_after_start: bool = false,
};

test "I2C adapter reads into each vector on instance zero and waits for STOP" {
    if (!use_fake_registers) return error.SkipZigTest;
    const regs = &test_registers[0];
    regs.* = .{};
    const i2c: LP_I2C = @fromBackingInt(0);
    const dev = i2c.i2c_device();
    var first: [1]u8 = .{0};
    var second: [1]u8 = .{0};

    try std.testing.expectEqual(@as(usize, 2), try dev.readv(@fromBackingInt(0x42), &.{ &first, &.{}, &second }));
    try std.testing.expectEqual(@as(u8, 0x85), regs.MTDR.address_byte);
    try std.testing.expectEqualSlices(u8, &.{0x51}, &first);
    try std.testing.expectEqualSlices(u8, &.{0x52}, &second);
    try std.testing.expectEqual(.GENERATE_STOP_CONDITION, regs.MTDR.last_command.CMD);
    try std.testing.expect(regs.MSR.stop_reads >= 3);
    try std.testing.expectEqual(.INT_NO, regs.MSR.flags.SDF);
}

test "I2C adapter returns Timeout if a queued STOP never arrives" {
    if (!use_fake_registers) return error.SkipZigTest;
    const regs = &test_registers[0];
    regs.* = .{};
    regs.MSR.detect_stop = false;
    const i2c: LP_I2C = @fromBackingInt(0);
    const dev = i2c.i2c_device();
    var byte: [1]u8 = .{0};

    try std.testing.expectError(error.Timeout, dev.readv(@fromBackingInt(0x42), &.{&byte}));
    try std.testing.expectEqual(@as(u8, 0x51), byte[0]);
    try std.testing.expectEqual(.GENERATE_STOP_CONDITION, regs.MTDR.last_command.CMD);
    try std.testing.expectEqual(@as(u32, 1), regs.MTDR.stop_writes);
    try std.testing.expectEqual(@as(usize, 2 * poll_limit), regs.MSR.stop_reads);
}

test "I2C erased read can retry when RX resumes too late for STOP recovery" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = .{};
    regs.MRDR.resume_at = poll_limit + 1;
    const dev = i2c.i2c_device();
    const address: I2C_Device.Address = @fromBackingInt(0x42);
    var dest: [16]u8 = undefined;

    try std.testing.expectError(error.Timeout, dev.readv(address, &.{&dest}));
    try std.testing.expectEqual(@as(u32, 1), regs.MTDR.stop_writes);
    try std.testing.expectEqual(@as(usize, 1), regs.MCR.controller_resets);
    try std.testing.expect(!i2c.is_bus_busy());

    regs.MRDR.resume_at = null;
    try std.testing.expectEqual(@as(usize, 1), try dev.read(address, dest[0..1]));
    try std.testing.expectEqual(@as(u8, 0x51), dest[0]);
}

test "I2C read size is checked before either direction can start" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = .{};
    const dev = i2c.i2c_device();
    const address: I2C_Device.Address = @fromBackingInt(0x42);
    var dest: [2049]u8 = undefined;
    const chunks: []const []u8 = &.{ dest[0..1024], &.{}, dest[1024..] };

    try std.testing.expectError(error.BufferOverrun, dev.read(address, &dest));
    try std.testing.expectError(error.BufferOverrun, dev.readv(address, chunks));
    try std.testing.expectError(error.BufferOverrun, dev.write_then_read(address, &.{0x12}, &dest));
    try std.testing.expectError(error.BufferOverrun, dev.writev_then_readv(address, &.{&.{0x12}}, chunks));
    try std.testing.expectError(error.BufferOverrun, i2c.readv_blocking(LP_I2C.I2C_Msg.for_read(0x42, chunks)));
    try std.testing.expectEqual(@as(u8, 0), regs.MTDR.address_byte);
    try std.testing.expect(!i2c.is_bus_busy());

    try std.testing.expectEqual(@as(usize, 2048), try dev.readv(address, &.{ dest[0..1024], dest[1024..2048] }));
}

test "I2C error acknowledgement retains STOP and unsampled errors" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = .{};
    regs.MSR.flags = .{ .NDF = .INT_YES, .FEF = .INT_YES, .EPF = .INT_YES };
    regs.MSR.latch_before_clear = @bitCast(TestRegisters.Status{ .SDF = .INT_YES, .ALF = .INT_YES });

    try std.testing.expectError(error.UnexpectedNack, i2c.check_flags());
    try std.testing.expectEqual(TestRegisters.Status{ .EPF = .INT_YES, .SDF = .INT_YES, .ALF = .INT_YES }, regs.MSR.flags);
    try std.testing.expectError(error.ArbitrationLost, i2c.check_flags());
    try std.testing.expectEqual(TestRegisters.Status{ .EPF = .INT_YES, .SDF = .INT_YES }, regs.MSR.flags);
}

test "I2C transfer clears stale W1C flags before checking for a new error" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = .{};
    regs.MSR.flags = .{
        .EPF = .INT_YES,
        .SDF = .INT_YES,
        .NDF = .INT_YES,
        .ALF = .INT_YES,
        .FEF = .INT_YES,
        .PLTF = .INT_YES,
        .DMF = .INT_YES,
        .STF = .INT_YES,
    };

    const message: LP_I2C.I2C_Msg = .{ .address = 0x42, .flags = .{ .direction = .write }, .chunks = .{ .write = &.{&.{0x12}} } };
    try i2c.transfer_blocking(&.{message});
    try std.testing.expectEqual(@as(u8, 0x84), regs.MTDR.address_byte);
    try std.testing.expectEqual(TestRegisters.Status{}, regs.MTDR.status_at_start);
    try std.testing.expectEqual(TestRegisters.Status{}, regs.MSR.flags);
}

test "I2C STOP reports an error latched in the same status sample as STOP" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = .{};
    regs.MSR.stop_at = 2;
    regs.MSR.nack_at_stop = true;

    try std.testing.expectError(error.UnexpectedNack, i2c.send_stop_blocking());
    try std.testing.expectEqual(@as(usize, 2), regs.MSR.stop_reads);
    try std.testing.expectEqual(.INT_YES, regs.MSR.flags.SDF);
    try std.testing.expectEqual(.INT_NO, regs.MSR.flags.NDF);
}

test "I2C send timeout waits for the already queued STOP" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = .{};
    regs.MSR.stop_at = poll_limit + 2;
    regs.MSR.nack_at_stop = true;

    try std.testing.expectError(error.Timeout, i2c.send_blocking(0x42, &.{0x12}));
    try std.testing.expectEqual(@as(u32, 1), regs.MTDR.stop_writes);
    try std.testing.expectEqual(@as(usize, 0), regs.MCR.tx_resets);
    try std.testing.expectEqual(@as(usize, poll_limit + 2), regs.MSR.stop_reads);
    try std.testing.expect(!i2c.is_bus_busy());
    try std.testing.expectEqual(.INT_NO, regs.MSR.flags.NDF);
    try i2c.send_start_blocking(0x43, .write);
    try std.testing.expectEqual(@as(u8, 0x86), regs.MTDR.address_byte);
}

test "I2C idle timeout recovery acknowledges sampled errors after FIFO reset" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = .{};
    regs.MFSR.modify_one("TXCOUNT", 8);
    regs.MSR.flags.EPF = .INT_YES;
    regs.MSR.nack_on_tx_reset = true;
    regs.MSR.latch_before_clear = @bitCast(TestRegisters.Status{ .ALF = .INT_YES });

    try std.testing.expectError(error.Timeout, i2c.send_stop_blocking());
    try std.testing.expectEqual(@as(usize, 1), regs.MCR.tx_resets);
    try std.testing.expectEqual(@as(u32, 0), regs.MTDR.stop_writes);
    try std.testing.expectEqual(TestRegisters.Status{ .EPF = .INT_YES, .ALF = .INT_YES }, regs.MSR.flags);
    try std.testing.expectError(error.ArbitrationLost, i2c.check_flags());
    try i2c.send_start_blocking(0x43, .write);
    try std.testing.expectEqual(@as(u8, 0x86), regs.MTDR.address_byte);
}

test "I2C direct STOP timeout drains in-flight RX and resets the stalled controller" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = .{};
    regs.MRDR.resume_at = 1;
    try i2c.send_start_blocking(0x42, .read);
    regs.MTDR.write(.{ .CMD = .RECEIVE_DATA_7_THROUGH_0_PLUS_ONE, .DATA = 15 });

    try std.testing.expectError(error.Timeout, i2c.send_stop_blocking());
    try std.testing.expectEqual(@as(u32, 1), regs.MTDR.stop_writes);
    try std.testing.expectEqual(@as(usize, poll_limit), regs.MRDR.discarded);
    try std.testing.expectEqual(@as(usize, 1), regs.MCR.controller_resets);
    try std.testing.expect(!i2c.is_bus_busy());

    regs.MRDR.resume_at = null;
    try i2c.send_blocking(0x42, &.{0x34});
}

test "I2C foreign STOP cannot complete a transfer with a queued START" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    const dev = i2c.i2c_device();
    const address: I2C_Device.Address = @fromBackingInt(0x42);

    for ([_]bool{ false, true }) |erased| {
        regs.* = .{ .hold_start = true };
        if (erased) {
            try std.testing.expectError(error.Timeout, dev.write(address, &.{0x12}));
        } else {
            try std.testing.expectError(error.Timeout, i2c.send_blocking(0x42, &.{0x12}));
        }
        try std.testing.expectEqual(@as(u32, 1), regs.MTDR.stop_writes);
        try std.testing.expectEqual(@as(usize, 2 * poll_limit), regs.MSR.stop_reads);
        try std.testing.expectEqual(@as(usize, 1), regs.MCR.controller_resets);
        try std.testing.expectEqual(@as(u8, 0), i2c.get_fifo_counts().tx);
        try std.testing.expect(!regs.MSR.stop_pending);

        regs.hold_start = false;
        try dev.write(address, &.{0x34});
    }
}

const FakeController = struct {
    MSR: StopStatus = .{},
    MRDR: ReceiveData = .{},
    tx_polls: usize = 0,
    fail: bool = false,

    const StopStatus = struct {
        polls: usize = 0,

        fn read(status: *StopStatus) struct { SDF: enum { INT_NO, INT_YES }, TDF: enum { ENABLED }, MBF: enum { IDLE } } {
            status.polls += 1;
            return .{ .SDF = if (status.polls >= 2) .INT_YES else .INT_NO, .TDF = .ENABLED, .MBF = .IDLE };
        }
    };

    const ReceiveData = struct {
        polls: usize = 0,

        fn read(reg: *ReceiveData) struct { RXEMPTY: enum { EMPTY, DATA_READY }, DATA: u8 } {
            reg.polls += 1;
            return .{ .RXEMPTY = if (reg.polls >= 2) .DATA_READY else .EMPTY, .DATA = 0x51 };
        }
    };

    fn get_regs(fake: *FakeController) *FakeController {
        return fake;
    }

    fn can_write(fake: *FakeController) bool {
        fake.tx_polls += 1;
        return fake.tx_polls >= 2;
    }

    fn get_fifo_counts(_: *FakeController) struct { tx: u8 } {
        return .{ .tx = 0 };
    }

    fn check_flags(fake: *FakeController) LP_I2C.Error!void {
        if (fake.fail) return error.PinLowTimeout;
    }

    fn check_status(fake: *FakeController, _: anytype) LP_I2C.Error!void {
        return fake.check_flags();
    }
};

test "STOP wait ignores transmit requests and preserves controller errors" {
    var fake: FakeController = .{};
    try wait_until(&fake, .stop, 2);
    try std.testing.expectEqual(@as(usize, 2), fake.MSR.polls);
    fake.fail = true;
    try std.testing.expectError(error.PinLowTimeout, wait_until(&fake, .stop, 2));
}

test "TX, RX and STOP waits time out when progress stops" {
    var fake: FakeController = .{};
    try std.testing.expectError(error.Timeout, wait_until(&fake, .tx_space, 1));
    try std.testing.expectError(error.Timeout, wait_until(&fake, .rx_byte, 1));
    try std.testing.expectError(error.Timeout, wait_until(&fake, .stop, 1));
    try std.testing.expectEqual(@as(usize, 1), fake.tx_polls);
    try std.testing.expectEqual(@as(usize, 1), fake.MRDR.polls);
    try std.testing.expectEqual(@as(usize, 1), fake.MSR.polls);

    // Each next sample would be ready, but an exhausted budget cannot take it.
    try std.testing.expectError(error.Timeout, wait_until(&fake, .tx_space, 0));
    try std.testing.expectError(error.Timeout, wait_until(&fake, .rx_byte, 0));
    try std.testing.expectError(error.Timeout, wait_until(&fake, .stop, 0));
    try std.testing.expectEqual(@as(usize, 1), fake.tx_polls);
    try std.testing.expectEqual(@as(usize, 1), fake.MRDR.polls);
    try std.testing.expectEqual(@as(usize, 1), fake.MSR.polls);

    try wait_until(&fake, .tx_space, 1);
    try std.testing.expectEqual(@as(u8, 0x51), try wait_until(&fake, .rx_byte, 1));
    try wait_until(&fake, .stop, 1);
}

test "I2C send and erased write timeouts release the bus after a full TX FIFO" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    const dev = i2c.i2c_device();
    const address: I2C_Device.Address = @fromBackingInt(0x42);

    for ([_]bool{ false, true }) |erased| {
        regs.* = .{ .stall_tx_after_start = true };
        if (erased) {
            try std.testing.expectError(error.Timeout, dev.writev(address, &.{&.{0x12}}));
        } else {
            try std.testing.expectError(error.Timeout, i2c.send_blocking(0x42, &.{0x12}));
        }
        try std.testing.expectEqual(@as(usize, 1), regs.MCR.tx_resets);
        try std.testing.expectEqual(@as(u32, 1), regs.MTDR.stop_writes);
        try std.testing.expect(!i2c.is_bus_busy());

        regs.stall_tx_after_start = false;
        try dev.writev(address, &.{&.{0x34}});
    }
}

test "I2C combined timeout releases the bus when no RX data arrives" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = .{};
    regs.MRDR.stall = true;
    const dev = i2c.i2c_device();
    const address: I2C_Device.Address = @fromBackingInt(0x42);
    var dest: [1]u8 = .{0};

    try std.testing.expectError(error.Timeout, dev.writev_then_readv(address, &.{&.{0x12}}, &.{&dest}));
    try std.testing.expectEqual(@as(usize, 1), regs.MCR.tx_resets);
    try std.testing.expectEqual(@as(u32, 1), regs.MTDR.stop_writes);
    try std.testing.expect(!i2c.is_bus_busy());
}

test "I2C direct STOP and vectored write recover a full TX FIFO" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    const message: LP_I2C.I2C_Msg = .{ .address = 0x42, .flags = .{ .direction = .write }, .chunks = .{ .write = &.{&.{0x12}} } };

    for ([_]bool{ false, true }) |stop| {
        regs.* = .{ .stall_tx_after_start = true };
        if (stop) {
            try i2c.send_start_blocking(0x42, .write);
            try std.testing.expectError(error.Timeout, i2c.send_start_blocking(0x42, .read));
            try std.testing.expectEqual(@as(u32, 0), regs.MTDR.stop_writes);
            try std.testing.expectError(error.Timeout, i2c.send_stop_blocking());
        } else {
            try std.testing.expectError(error.Timeout, i2c.writev_blocking(message));
        }
        try std.testing.expectEqual(@as(usize, 1), regs.MCR.tx_resets);
        try std.testing.expectEqual(@as(u32, 1), regs.MTDR.stop_writes);
        try std.testing.expect(!i2c.is_bus_busy());

        regs.stall_tx_after_start = false;
        try i2c.send_blocking(0x42, &.{0x34});
    }
}

test "I2C direct vectored read recovers when RX stays empty" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    regs.* = .{};
    regs.MRDR.stall = true;
    var dest: [1]u8 = undefined;
    const message: LP_I2C.I2C_Msg = .{ .address = 0x42, .flags = .{ .direction = .read }, .chunks = .{ .read = &.{&dest} } };

    try std.testing.expectError(error.Timeout, i2c.readv_blocking(message));
    try std.testing.expectEqual(@as(u32, 1), regs.MTDR.stop_writes);
    try std.testing.expect(!i2c.is_bus_busy());
    try i2c.send_blocking(0x42, &.{0x34});
}

test "I2C timeout resets a receive that can keep STOP blocked after recovery" {
    if (!use_fake_registers) return error.SkipZigTest;
    const i2c: LP_I2C = @fromBackingInt(0);
    const regs = i2c.get_regs();
    const dev = i2c.i2c_device();
    const address: I2C_Device.Address = @fromBackingInt(0x42);

    for ([_]usize{ 1, poll_limit + 1 }) |resume_at| {
        regs.* = .{};
        regs.MRDR.resume_at = resume_at;
        const clock = @as(@FieldType(TestRegisters.Registers, "MCCR0").underlying_type, .{ .CLKLO = 31 });
        regs.MCCR0.write(clock);
        var dest: [16]u8 = undefined;

        try std.testing.expectError(error.Timeout, dev.writev_then_readv(address, &.{&.{0x12}}, &.{&dest}));
        try std.testing.expectEqual(@as(u32, 1), regs.MTDR.stop_writes);
        try std.testing.expectEqual(@as(usize, poll_limit), regs.MSR.stop_reads);
        try std.testing.expectEqual(@as(u8, if (resume_at == 1) 8 else 0), regs.MRDR.peak_rx);
        try std.testing.expectEqual(@as(usize, if (resume_at == 1) poll_limit else 0), regs.MRDR.discarded);
        try std.testing.expectEqual(@as(usize, 1), regs.MCR.controller_resets);
        try std.testing.expectEqual(.ENABLED, regs.MCR.read().MEN);
        try std.testing.expectEqual(clock, regs.MCCR0.read());
        try std.testing.expectEqual(@as(usize, 0), regs.MRDR.remaining);
        try std.testing.expect(!i2c.is_bus_busy());

        regs.MRDR.resume_at = null;
        try dev.writev(address, &.{&.{0x34}});
    }
}
