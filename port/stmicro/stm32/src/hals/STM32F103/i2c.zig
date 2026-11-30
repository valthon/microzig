const std = @import("std");
const microzig = @import("microzig");
const time = @import("time.zig");
const enums = @import("../common/enums.zig");

const I2C_Peripheral = microzig.chip.types.peripherals.i2c_v1.I2C;
const Control = @FieldType(I2C_Peripheral, "CR1").underlying_type;
const DUTY = microzig.chip.types.peripherals.i2c_v1.DUTY;
const F_S = microzig.chip.types.peripherals.i2c_v1.F_S;
const mdf = microzig.drivers;
const drivers = mdf.base;
const Duration = mdf.time.Duration;
const PollDeadline = @import("../common/systick.zig").PollDeadline;

const default_timeout_us = 100_000;
const recovery_timeout_us = 5_000;

fn now_us() u64 {
    return time.get_time_since_boot().to_us();
}

pub const Mode = enum {
    standard,
    fast,
};

pub const AddressMode = enum {
    @"7bits",
    @"10bits",
};

pub const Address = struct {
    mode: AddressMode = .@"7bits",
    addr: u10,

    pub fn new(addr: u7) Address {
        return .{ .addr = addr };
    }

    pub fn from_generic(addr: mdf.base.I2C_Device.Address) Address {
        return .{ .addr = @backingInt(addr) };
    }

    pub fn new_10bits(addr: u10) Address {
        return .{
            .addr = addr,
            .mode = .@"10bits",
        };
    }
};

pub const Config = struct {
    pclk: usize,
    speed: usize,
    mode: Mode = .standard,
    enable_duty: bool = false,
    address_mode: AddressMode = .@"7bits",
};

pub const ConfigError = error{
    PCLKUnderflow,
    PCLKOverflow,
    SpeedOverflow,
    SpeedUnderflow,
    InvalidAddress,
    InvalidTrise,
    InvalidCCR,
};

pub const Error = drivers.I2C_Device.Error || error{
    ArbitrationLoss,
    BusError,
    BusTimeout,

    //https://www.st.com/content/ccc/resource/technical/document/errata_sheet/f5/50/c9/46/56/db/4a/f6/CD00197763.pdf/files/CD00197763.pdf/jcr:content/translations/en.CD00197763.pdf
    //Timeout during start and stop may indicate that the bus is stuck, therefore it is necessary to reset the I2C
    //the user must also ensure that the timeout period is long enough to complete the operation
    UnrecoverableError,
};

fn freq_to_ns(freq: usize) usize {
    return @intCast(1_000_000_000 / @as(u64, freq));
}
fn calc_Trise(pclk: usize, Tmax: usize) usize {
    const Tpclk: f32 = @floatFromInt(freq_to_ns(pclk));
    const fTmax: f32 = @floatFromInt(Tmax);
    const Trise: usize = @intFromFloat(@ceil((fTmax / Tpclk) + 1));
    return Trise;
}

fn calc_CCR(pclk: usize, speed: usize, duty: ?bool) usize {
    const mult_val: f32 = if (duty) |val| if (val) 25 else 3 else 2;
    const fpclk: f32 = @floatFromInt(pclk);
    const fspeed: f32 = @floatFromInt(speed);
    return @as(usize, @intFromFloat(@ceil(fpclk / (mult_val * fspeed))));
}

fn comptime_fail_or_error(msg: []const u8, fmt_args: anytype, err: ConfigError) ConfigError {
    if (@inComptime()) {
        @compileError(std.fmt.comptimePrint(msg, fmt_args));
    } else {
        return err;
    }
}

pub const Instances = enums.I2C_Type;

pub const I2C = struct {
    regs: *volatile I2C_Peripheral,
    fn validate_pclk(pclk: usize, mode: Mode) !void {
        if (pclk > 50_000_000)
            return comptime_fail_or_error(
                "pclk needs to be < 50'000'000, is {}",
                .{pclk},
                ConfigError.PCLKOverflow,
            );
        switch (mode) {
            .standard => {
                if (pclk < 2_000_000)
                    return comptime_fail_or_error(
                        "pclk needs to be >= 2_000_000 in standard mode, is {}",
                        .{pclk},
                        ConfigError.PCLKUnderflow,
                    );
            },
            .fast => {
                if (pclk < 4_000_000)
                    return comptime_fail_or_error(
                        "pclk needs to be >= 4_000_000 in fast mode, is {}",
                        .{pclk},
                        ConfigError.PCLKUnderflow,
                    );
            },
        }
    }

    fn validate_speed(speed: usize, mode: Mode) !void {
        if (speed == 0)
            return comptime_fail_or_error("Invalid I2C speed (0)", .{}, ConfigError.SpeedUnderflow);

        switch (mode) {
            .standard => {
                if (speed > 100_000)
                    return comptime_fail_or_error(
                        "speed: {d} is too high for standard mode",
                        .{speed},
                        ConfigError.SpeedOverflow,
                    );
            },
            .fast => {
                if (speed > 400_000)
                    return comptime_fail_or_error(
                        "speed: {d} is too high for fast mode",
                        .{speed},
                        ConfigError.SpeedOverflow,
                    );
            },
        }
    }

    fn validate_Trise(pclk: usize, mode: Mode) !usize {
        const Tmax: usize = switch (mode) {
            .standard => 1000,
            .fast => 300,
        };

        const Trise = calc_Trise(pclk, Tmax);
        if ((Trise == 0) or (Trise > 63))
            return comptime_fail_or_error(
                "I2C config error: rise time invalid for plk {} and mode {any}",
                .{ pclk, mode },
                ConfigError.InvalidTrise,
            );
        return Trise;
    }

    fn validate_CCR(config: Config) !usize {
        const pclk = config.pclk;
        const speed = config.speed;
        const duty: ?bool = if (config.mode == .standard) null else config.enable_duty;
        const CCR = calc_CCR(pclk, speed, duty);
        switch (config.mode) {
            .fast => {
                if (CCR < 4)
                    return comptime_fail_or_error("Invalid CCR", .{}, ConfigError.InvalidCCR);
            },
            else => {},
        }

        return CCR;
    }

    pub fn apply(i2c: *const I2C, comptime config: Config) void {
        const mode = config.mode;
        const pclk = config.pclk;
        comptime validate_pclk(pclk, mode) catch unreachable;
        comptime validate_speed(config.speed, mode) catch unreachable;
        const Trise = comptime validate_Trise(pclk, mode) catch unreachable;
        const CCR = comptime validate_CCR(config) catch unreachable;

        i2c.apply_internal(config, CCR, Trise);
    }

    pub fn runtime_apply(i2c: *const I2C, config: Config) ConfigError!void {
        const mode = config.mode;
        const pclk = config.pclk;
        try validate_pclk(pclk, mode);
        try validate_speed(config.speed, mode);
        const Trise = try validate_Trise(pclk, mode);
        const CCR = try validate_CCR(config);

        i2c.apply_internal(config, CCR, Trise);
    }

    fn apply_internal(i2c: *const I2C, config: Config, CCR: usize, Trise: usize) void {
        const regs = i2c.regs;
        const val: u6 = @intCast(config.pclk / 1_000_000);
        const duty: usize = if (config.enable_duty) 1 else 0;
        const mode: F_S = @fromBackingInt(@backingInt(config.mode));

        regs.CR1.modify(.{ .PE = 0 });
        i2c.reset();

        regs.CR2.modify(.{ .FREQ = val });

        regs.TRISE.modify(.{ .TRISE = @as(u6, @intCast(Trise)) });

        regs.CCR.modify(.{
            .CCR = @as(u12, @intCast(CCR)),
            .DUTY = @as(DUTY, @fromBackingInt(@intCast(duty))),
            .F_S = mode,
        });

        regs.CR1.modify(.{ .PE = 1 });
    }

    fn reset(i2c: *const I2C) void {
        const regs = i2c.regs;
        // RM0008 §26.6.1 and ES096 §2.8.4. Assert SWRST without
        // writing back a pending START or STOP request.
        regs.CR1.write(std.mem.zeroInit(Control, .{ .SWRST = 1 }));
        regs.CR1.write(std.mem.zeroes(Control));
    }

    fn reset_after_failure(i2c: *const I2C, idle_control: Control) void {
        const regs = i2c.regs;
        const control2 = regs.CR2.read();
        var own_address = regs.OAR1.read();
        // RM0008 §26.6.3 requires bit 14 to be written as one.
        own_address.reserved15 |= 1 << 4;
        const second_address = regs.OAR2.read();
        const clock_control = regs.CCR.read();
        const rise_time = regs.TRISE.read();

        i2c.reset();
        regs.CR2.write(control2);
        regs.OAR1.write(own_address);
        regs.OAR2.write(second_address);
        regs.CCR.write(clock_control);
        regs.TRISE.write(rise_time);
        regs.CR1.write(idle_control);
    }

    fn status_error(status: @FieldType(I2C_Peripheral, "SR1").underlying_type) ?Error {
        if (status.AF == 1) return error.NoAcknowledge;
        if (status.ARLO == 1) return error.ArbitrationLoss;
        if (status.BERR == 1) return error.BusError;
        if (status.TIMEOUT == 1) return error.BusTimeout;
        return null;
    }

    fn wait(regs: anytype, comptime flag: []const u8, deadline: *PollDeadline, comptime clock: fn () u64) Error!void {
        while (true) {
            const status = regs.SR1.read();
            if (deadline.expired(clock())) return error.Timeout;
            if (status_error(status)) |err| return err;
            if (@field(status, flag) == 1) return;
        }
    }

    fn retire_failed_receive(i2c: anytype, err: Error, idle_control: Control, stop_requested: bool) Error {
        defer clear_status_errors(i2c.regs);
        abort_receive(i2c.regs, err == error.ArbitrationLoss, stop_requested) catch |recovery_err| {
            if (i2c.regs.SR1.read().ARLO == 1) {
                drain_receive(i2c.regs);
            } else {
                i2c.reset_after_failure(idle_control);
                std.log.warn("STM32F103 I2C recovery failed ({s}). Peripheral reset.", .{@errorName(recovery_err)});
            }
        };
        return err;
    }

    fn abort_receive(regs: anytype, arbitration_lost: bool, stop_requested: bool) Error!void {
        var recovery = PollDeadline.init(now_us(), recovery_timeout_us);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();

            const control = regs.CR1.read();
            if (arbitration_lost or regs.SR1.read().ARLO == 1) {
                // RM0008 §26.6.6. ARLO relinquishes master ownership.
                drain_receive(regs);
                return;
            }
            if (control.START == 1) return error.UnrecoverableError;
            if (!stop_requested and control.STOP == 0) {
                // RM0008 §26.3.3 and §26.6.1. ADDR can latch at any time
                // before SR2 releases SCL, so arm the abort before reading SR2.
                regs.CR1.modify(.{ .ACK = 0, .POS = .Current, .STOP = 1 });
                if (regs.SR1.read().ARLO == 0) _ = regs.SR2.read();
            }
            // Drain before waiting for STOP so a full receive path cannot
            // hold SCL low. A pending hardware STOP forbids further CR1 writes.
            drain_receive(regs);
        }
        while (true) {
            const stopping = regs.CR1.read().STOP == 1;
            if (regs.SR1.read().ARLO == 1) break;
            if (recovery.expired(now_us())) return error.Timeout;
            if (!stopping) break;
        }
        // STOP can leave a byte that arrived after the first drain.
        drain_receive(regs);
    }

    fn drain_receive(regs: anytype) void {
        // RM0008 §26.3.3 and §26.6.6. DR and the shift register can
        // contain two unread bytes. Recheck RXNE after each read.
        for (0..2) |_| {
            const status = regs.SR1.read();
            if (status.RXNE == 0 and status.BTF == 0) break;
            _ = regs.DR.read();
        }
    }

    fn retire_failed_write(i2c: *const I2C, err: Error, idle_control: Control) Error {
        const regs = i2c.regs;
        defer clear_status_errors(regs);
        if (err == error.ArbitrationLoss or regs.SR1.read().ARLO == 1) return err;

        abort_write(regs) catch |recovery_err| {
            if (err != error.Timeout) return error.UnrecoverableError;
            i2c.reset_after_failure(idle_control);
            std.log.warn("STM32F103 I2C recovery failed ({s}). Peripheral reset.", .{@errorName(recovery_err)});
        };
        return err;
    }

    fn abort_write(regs: anytype) Error!void {
        var recovery = PollDeadline.init(now_us(), recovery_timeout_us);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();

            const control = regs.CR1.read();
            if (control.START == 1) return error.UnrecoverableError;
            if (control.STOP == 0 and regs.SR2.read().MSL == 0) return;
            clear_status_errors(regs);
            if (control.STOP == 0) request_stop(regs);
        }
        try wait_for_stop(regs, &recovery, now_us);
    }

    fn prepare(i2c: *const I2C) Error!Control {
        const control = i2c.regs.CR1.read();
        // RM0008 §26.6.1 forbids modifying CR1 while START or STOP is set.
        if (control.START == 1 or control.STOP == 1 or i2c.regs.SR2.read().MSL == 1)
            return error.UnrecoverableError;
        return control;
    }

    pub fn clear_errors(i2c: *const I2C) void {
        clear_status_errors(i2c.regs);
    }

    fn clear_status_errors(regs: anytype) void {
        regs.SR1.modify(.{
            .AF = 0,
            .ARLO = 0,
            .BERR = 0,
            .TIMEOUT = 0,
        });
    }

    fn START(regs: anytype, deadline: *PollDeadline) Error!void {
        regs.CR1.modify(.{
            .ACK = 1,
            .START = 1,
        });

        // Recovery requires a reset if the START request remains pending.
        try wait(regs, "START", deadline, now_us);
    }

    fn request_stop(regs: anytype) void {
        // An already pending STOP does not need another request.
        if (regs.CR1.read().STOP != 1) {
            regs.CR1.modify(.{
                .ACK = 0,
                .STOP = 1,
            });
        }
    }

    fn wait_for_stop(regs: anytype, deadline: *PollDeadline, comptime clock: fn () u64) Error!void {
        while (true) {
            // STOPF is a slave flag on F1 (RM0008 §26.6.6). A master
            // waits for CR1.STOP and BUSY to clear.
            const bus_error = status_error(regs.SR1.read());
            const stopped = bus_error == null and regs.CR1.read().STOP == 0 and regs.SR2.read().BUSY == 0;
            if (deadline.expired(clock())) return error.Timeout;
            if (bus_error) |err| return err;
            if (stopped) return;
        }
    }

    fn clear_addr(regs: anytype) void {
        //clear ADDR register
        _ = regs.SR1.read();
        _ = regs.SR2.read();
    }

    fn send_7bits_addr(regs: anytype, addr: u10, IO: u1, deadline: *PollDeadline) Error!void {
        const addr7 = @as(u8, @intCast(addr));
        const byte: u8 = (addr7 << 1) + IO;
        regs.DR.modify(.{ .DR = byte });

        try wait(regs, "ADDR", deadline, now_us);
    }

    fn send_10bits_addr(regs: anytype, addr: u10, IO: u1, deadline: *PollDeadline) Error!void {
        //10 bits address is sent in 2 bytes
        //first byte is  made of a 5 bit prefix 111100 | the 2 MSB of the address + 0
        //second byte is made of the 8 LSB of the address
        //https://www.i2c-bus.org/addressing/10-bit-addressing/
        const high: u8 = @as(u8, @intCast(addr >> 8)) & 0b11;
        const low: u8 = @as(u8, @intCast(addr & 0xFF));
        const header: u8 = ((0xF0 | (high << 1)) & 0b11110110); //first header is always in Write mode

        regs.DR.modify(.{ .DR = header });
        try wait(regs, "ADD10", deadline, now_us);

        regs.DR.modify(.{ .DR = low });
        try wait(regs, "ADDR", deadline, now_us);
        if (IO == 1) {
            clear_addr(regs);
            const read_header: u8 = header | 1;
            try START(regs, deadline);
            regs.DR.modify(.{ .DR = read_header });
            try wait(regs, "ADDR", deadline, now_us);
        }
    }

    fn set_addr(regs: anytype, address: Address, rw: u1, deadline: *PollDeadline) Error!void {
        switch (address.mode) {
            .@"7bits" => try send_7bits_addr(regs, address.addr, rw, deadline),
            .@"10bits" => try send_10bits_addr(regs, address.addr, rw, deadline),
        }
    }

    fn read_rxne(regs: anytype, deadline: *PollDeadline) Error!u8 {
        try wait(regs, "RXNE", deadline, now_us);
        return regs.DR.read().DR;
    }

    fn request_receive_stop(regs: anytype, stop_requested: *bool) void {
        regs.CR1.modify(.{ .STOP = 1 });
        stop_requested.* = true;
    }

    fn read_last_two(regs: anytype, deadline: *PollDeadline, stop_requested: *bool) Error![2]u8 {
        try wait(regs, "BTF", deadline, now_us);
        // ES096, "Wrong data read into data register", workaround 2.
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        request_receive_stop(regs, stop_requested);
        return .{ regs.DR.read().DR, regs.DR.read().DR };
    }

    fn read_last_three(regs: anytype, deadline: *PollDeadline, stop_requested: *bool) Error![3]u8 {
        try wait(regs, "BTF", deadline, now_us);
        const third_last, const second_last = blk: {
            // ES096, "Wrong data read into data register", workaround 2.
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            regs.CR1.modify(.{ .ACK = 0 });
            const byte = regs.DR.read().DR;
            request_receive_stop(regs, stop_requested);
            break :blk .{ byte, regs.DR.read().DR };
        };
        return .{ third_last, second_last, try read_rxne(regs, deadline) };
    }

    // RM0008 rev 21 §26.3.3, master receiver method 2 (EV7, EV7_2, EV7_3).
    // The tail is selected once for the whole transaction, across slice boundaries.
    fn receive_data(regs: anytype, vector: microzig.utilities.SliceVector([]u8), count: usize, deadline: *PollDeadline, stop_requested: *bool) Error!void {
        // RM0008 rev 21 §26.3.3, master receiver method 2 (EV6_1 and EV6_3).
        // set_addr leaves the final ADDR latched, stretching SCL until cleared.
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (count == 1) regs.CR1.modify(.{ .ACK = 0 });
            clear_addr(regs);
            switch (count) {
                1 => request_receive_stop(regs, stop_requested),
                2 => regs.CR1.modify(.{ .ACK = 0 }),
                else => {},
            }
        }

        var dest = vector.iterator();
        for (0..count -| 3) |_| {
            dest.next_element_ptr().?.value_ptr.* = try read_rxne(regs, deadline);
        }
        const tail: [3]u8, const tail_len: usize = switch (count) {
            1 => .{ .{ try read_rxne(regs, deadline), 0, 0 }, 1 },
            2 => blk: {
                const bytes = try read_last_two(regs, deadline, stop_requested);
                break :blk .{ .{ bytes[0], bytes[1], 0 }, 2 };
            },
            else => .{ try read_last_three(regs, deadline, stop_requested), 3 },
        };
        for (tail[0..tail_len]) |byte| dest.next_element_ptr().?.value_ptr.* = byte;
    }

    pub fn readv_blocking(i2c: *const I2C, addr: Address, chunks: []const []u8, timeout: ?Duration) Error!void {
        const idle_control = try i2c.prepare();
        // Track STOP even after hardware clears the bit. Recovery must
        // avoid requesting a second STOP on a transfer that already ended.
        var stop_requested = false;
        readv(i2c.regs, addr, chunks, timeout, &stop_requested) catch |err| return retire_failed_receive(i2c, err, idle_control, stop_requested);
    }

    fn readv(regs: anytype, addr: Address, chunks: []const []u8, timeout: ?Duration, stop_requested: *bool) Error!void {
        const Vector = microzig.utilities.SliceVector([]u8);
        const vector = Vector.init(chunks);
        const count = vector.size();

        var deadline = PollDeadline.init(now_us(), if (timeout) |t| t.to_us() else default_timeout_us);
        regs.CR1.modify_one("POS", if (count == 2) .Next else .Current);
        try START(regs, &deadline);
        try set_addr(regs, addr, 1, &deadline);

        // Preserve the address phase for an empty read. If acknowledged,
        // use the one-byte receive sequence and discard its data.
        var discarded: [1]u8 = undefined;
        const discard_chunks = [_][]u8{&discarded};
        const receive_vector = if (count == 0) Vector.init(&discard_chunks) else vector;
        try receive_data(regs, receive_vector, @max(count, 1), &deadline, stop_requested);
        try wait_for_stop(regs, &deadline, now_us);
        regs.CR1.modify_one("POS", .Current);
    }

    pub fn writev_blocking(i2c: *const I2C, addr: Address, chunks: []const []const u8, timeout: ?Duration) Error!void {
        const idle_control = try i2c.prepare();
        i2c.writev(addr, chunks, timeout) catch |err| return i2c.retire_failed_write(err, idle_control);
    }

    fn writev(i2c: *const I2C, addr: Address, chunks: []const []const u8, timeout: ?Duration) Error!void {
        const regs = i2c.regs;
        var deadline = PollDeadline.init(now_us(), if (timeout) |t| t.to_us() else default_timeout_us);

        regs.CR1.modify_one("POS", .Current);
        try START(regs, &deadline);
        try set_addr(regs, addr, 0, &deadline);
        clear_addr(regs);

        for (chunks) |data| {
            for (data) |byte| {
                try wait(regs, "TXE", &deadline, now_us);

                regs.DR.modify(.{
                    .DR = byte,
                });
            }
        }

        try wait(regs, "BTF", &deadline, now_us);

        request_stop(regs);
        try wait_for_stop(regs, &deadline, now_us);
    }

    pub fn write_blocking(i2c: *const I2C, address: Address, data: []const u8, timeout: ?Duration) Error!void {
        return i2c.writev_blocking(address, &.{data}, timeout);
    }

    pub fn read_blocking(i2c: *const I2C, address: Address, data: []u8, timeout: ?Duration) Error!void {
        return i2c.readv_blocking(address, &.{data}, timeout);
    }

    ///use this function to check if the i2c is busy in multi-master mode
    ///NOTE: in single master mode
    ///having a busy state before the start condition means that the bus is in an error state.
    pub fn is_busy(i2c: *const I2C) bool {
        const regs = i2c.regs;
        return regs.SR2.read().BUSY == 1;
    }

    pub fn init(comptime instance: Instances) I2C {
        return .{ .regs = enums.get_regs(I2C_Peripheral, instance) };
    }
};

test "F1 receiver writes ACK and STOP at the transaction tail across chunks" {
    const Event = enum { clear_addr, nack, stop, data };
    const Bus = struct {
        const Self = @This();
        events: [9]Event = undefined,
        event_count: usize = 0,
        next: u8 = 1,

        fn record(self: *Self, event: Event) void {
            self.events[self.event_count] = event;
            self.event_count += 1;
        }

        const Control = struct {
            bus: *Self,

            fn modify(self: @This(), fields: anytype) void {
                if (@hasField(@TypeOf(fields), "ACK") and fields.ACK == 0) self.bus.record(.nack);
                if (@hasField(@TypeOf(fields), "STOP") and fields.STOP == 1) self.bus.record(.stop);
            }
        };
        const Status = struct {
            fn read(_: @This()) @FieldType(I2C_Peripheral, "SR1").underlying_type {
                return std.mem.zeroInit(@FieldType(I2C_Peripheral, "SR1").underlying_type, .{ .RXNE = 1, .BTF = 1 });
            }
        };
        const Status2 = struct {
            bus: *Self,

            fn read(self: @This()) void {
                self.bus.record(.clear_addr);
            }
        };
        const Data = struct {
            bus: *Self,

            fn read(self: @This()) struct { DR: u8 } {
                self.bus.record(.data);
                defer self.bus.next += 1;
                return .{ .DR = self.bus.next };
            }
        };
    };

    const sequences: []const []const Event = &.{
        &.{ .nack, .clear_addr, .stop, .data },
        &.{ .clear_addr, .nack, .stop, .data, .data },
        &.{ .clear_addr, .nack, .data, .stop, .data, .data },
        &.{ .clear_addr, .data, .nack, .data, .stop, .data, .data },
        &.{ .clear_addr, .data, .data, .nack, .data, .stop, .data, .data },
    };
    for (sequences, 1..) |expected, len| {
        var first: [1]u8 = undefined;
        var rest: [4]u8 = undefined;
        const chunks: []const []u8 = &.{ &.{}, &first, &.{}, rest[0 .. len - 1], &.{} };
        const vector = microzig.utilities.SliceVector([]u8).init(chunks);
        var bus: Bus = .{};
        const regs = .{
            .CR1 = Bus.Control{ .bus = &bus },
            .SR1 = Bus.Status{},
            .SR2 = Bus.Status2{ .bus = &bus },
            .DR = Bus.Data{ .bus = &bus },
        };
        var deadline = PollDeadline.init(0, default_timeout_us);
        var stop_requested = false;
        try I2C.receive_data(regs, vector, vector.size(), &deadline, &stop_requested);
        try std.testing.expect(stop_requested);
        try std.testing.expectEqualSlices(Event, expected, bus.events[0..bus.event_count]);
        try std.testing.expectEqual(@as(u8, 1), first[0]);
        try std.testing.expectEqualSlices(u8, (&[_]u8{ 2, 3, 4, 5 })[0 .. len - 1], rest[0 .. len - 1]);
    }
}

test "F1 empty reads send the read address and report NACK" {
    const Bus = struct {
        const Self = @This();
        ack_address: bool,
        started: bool = false,
        address: ?u8 = null,
        addr_released: bool = false,
        ack: bool = true,
        stopped: bool = false,
        received: bool = false,

        const ControlRegister = struct {
            bus: *Self,

            fn modify(self: @This(), fields: anytype) void {
                if (@hasField(@TypeOf(fields), "START")) self.bus.started = fields.START == 1;
                if (@hasField(@TypeOf(fields), "ACK")) self.bus.ack = fields.ACK == 1;
                if (@hasField(@TypeOf(fields), "STOP")) {
                    std.debug.assert(self.bus.addr_released and !self.bus.ack);
                    self.bus.stopped = fields.STOP == 1;
                }
            }

            fn modify_one(_: @This(), comptime _: []const u8, _: @FieldType(Control, "POS")) void {}

            fn read(_: @This()) Control {
                return std.mem.zeroes(Control);
            }
        };
        const Status = struct {
            bus: *Self,
            const Value = @FieldType(I2C_Peripheral, "SR1").underlying_type;

            fn read(self: @This()) Value {
                const bus = self.bus;
                return std.mem.zeroInit(Value, .{
                    .START = @intFromBool(bus.started and bus.address == null),
                    .ADDR = @intFromBool(bus.address != null and bus.ack_address and !bus.addr_released),
                    .AF = @intFromBool(bus.address != null and !bus.ack_address),
                    .RXNE = @intFromBool(bus.stopped and !bus.received),
                });
            }
        };
        const Status2 = struct {
            bus: *Self,

            fn read(self: @This()) struct { BUSY: u1 } {
                std.debug.assert(!self.bus.ack);
                self.bus.addr_released = true;
                return .{ .BUSY = @intFromBool(!self.bus.stopped) };
            }
        };
        const Data = struct {
            bus: *Self,

            fn modify(self: @This(), fields: anytype) void {
                std.debug.assert(self.bus.started);
                self.bus.address = fields.DR;
            }

            fn read(self: @This()) struct { DR: u8 } {
                std.debug.assert(self.bus.stopped and !self.bus.received);
                self.bus.received = true;
                return .{ .DR = 0xa5 };
            }
        };
    };

    for ([_][]const []u8{ &.{}, &.{ &.{}, &.{} } }) |chunks| {
        for ([_]bool{ false, true }) |ack_address| {
            var bus: Bus = .{ .ack_address = ack_address };
            const regs = .{
                .CR1 = Bus.ControlRegister{ .bus = &bus },
                .SR1 = Bus.Status{ .bus = &bus },
                .SR2 = Bus.Status2{ .bus = &bus },
                .DR = Bus.Data{ .bus = &bus },
            };
            var stop_requested = false;
            const result = I2C.readv(regs, Address.new(0x40), chunks, null, &stop_requested);
            if (ack_address) {
                try result;
            } else {
                try std.testing.expectError(error.NoAcknowledge, result);
            }
            try std.testing.expectEqual(@as(?u8, 0x81), bus.address);
            try std.testing.expectEqual(ack_address, stop_requested);
            try std.testing.expectEqual(ack_address, bus.received);
        }
    }
}

test "F1 receive errors release ADDR safely and discard buffered data before the next read" {
    const Bus = struct {
        const Self = @This();
        master: bool = true,
        hold_stop: bool,
        stuck_stop: bool,
        stop_pending: bool = false,
        stop_writes: usize = 0,
        sr2_reads: usize = 0,
        resets: usize = 0,
        addr_latched: bool,
        latch_addr_on_abort: bool,
        released_safely: ?bool = null,
        ack: bool = true,
        pos: @FieldType(Control, "POS") = .Next,
        fault: ?Error,
        bytes: [3]u8 = .{ 0xa1, 0xa2, 0 },
        read_pos: usize = 0,
        end: usize,

        const ControlRegister = struct {
            bus: *Self,

            fn read(self: @This()) Control {
                const pending = self.bus.stop_pending;
                if (pending and !self.bus.stuck_stop and !self.bus.addr_latched and self.bus.read_pos == self.bus.end) {
                    self.bus.stop_pending = false;
                    self.bus.master = false;
                }
                return std.mem.zeroInit(Control, .{
                    .STOP = @intFromBool(pending),
                    .ACK = @intFromBool(self.bus.ack),
                    .POS = self.bus.pos,
                });
            }

            fn modify(self: @This(), fields: anytype) void {
                if (@hasField(@TypeOf(fields), "ACK")) {
                    self.bus.ack = fields.ACK != 0;
                    if (!self.bus.ack and self.bus.latch_addr_on_abort) {
                        // The earlier SR1 snapshot had ADDR clear.
                        self.bus.addr_latched = true;
                        self.bus.latch_addr_on_abort = false;
                    }
                }
                if (@hasField(@TypeOf(fields), "POS")) self.bus.pos = fields.POS;
                if (@hasField(@TypeOf(fields), "STOP") and fields.STOP == 1) {
                    self.bus.stop_writes += 1;
                    self.bus.stop_pending = self.bus.hold_stop or self.bus.addr_latched;
                    self.bus.master = self.bus.stop_pending;
                }
            }
        };
        const Status = struct {
            bus: *Self,
            const Value = @FieldType(I2C_Peripheral, "SR1").underlying_type;

            fn read(self: @This()) Value {
                const buffered = self.bus.end - self.bus.read_pos;
                const fault = self.bus.fault orelse error.Timeout;
                return std.mem.zeroInit(Value, .{
                    .RXNE = @intFromBool(buffered != 0),
                    .BTF = @intFromBool(buffered == 2),
                    .ADDR = @intFromBool(self.bus.addr_latched),
                    .ARLO = @intFromBool(fault == error.ArbitrationLoss),
                    .BERR = @intFromBool(fault == error.BusError),
                    .TIMEOUT = @intFromBool(fault == error.BusTimeout),
                });
            }

            fn modify(self: @This(), _: anytype) void {
                self.bus.fault = null;
            }
        };
        const Status2 = struct {
            bus: *Self,

            fn read(self: @This()) struct { MSL: u1, BUSY: u1 } {
                self.bus.sr2_reads += 1;
                if (self.bus.addr_latched) {
                    self.bus.released_safely = !self.bus.ack and self.bus.pos == .Current and self.bus.stop_pending;
                    self.bus.addr_latched = false;
                }
                const active: u1 = @intFromBool(self.bus.master);
                return .{ .MSL = active, .BUSY = active };
            }
        };
        const Data = struct {
            bus: *Self,

            fn read(self: @This()) struct { DR: u8 } {
                std.debug.assert((!self.bus.master or self.bus.stop_pending) and !self.bus.addr_latched);
                std.debug.assert(self.bus.read_pos < self.bus.end);
                defer self.bus.read_pos += 1;
                return .{ .DR = self.bus.bytes[self.bus.read_pos] };
            }
        };

        const Registers = struct { CR1: ControlRegister, SR1: Status, SR2: Status2, DR: Data };

        fn registers(self: *Self) Registers {
            return .{ .CR1 = .{ .bus = self }, .SR1 = .{ .bus = self }, .SR2 = .{ .bus = self }, .DR = .{ .bus = self } };
        }
    };

    const Fixture = struct {
        regs: Bus.Registers,

        fn reset_after_failure(self: @This(), _: Control) void {
            const bus = self.regs.CR1.bus;
            bus.resets += 1;
            bus.stop_pending = false;
            bus.master = false;
            bus.read_pos = bus.end;
        }
    };

    const cases = [_]struct {
        count: usize,
        hold_stop: bool,
        late_addr: bool = false,
        stuck_stop: bool = false,
        late_arlo: bool = false,
    }{
        .{ .count = 1, .hold_stop = false },
        .{ .count = 1, .hold_stop = true },
        .{ .count = 2, .hold_stop = true },
        .{ .count = 3, .hold_stop = false },
        .{ .count = 4, .hold_stop = false },
        .{ .count = 0, .hold_stop = false },
        .{ .count = 0, .hold_stop = false, .late_addr = true },
        .{ .count = 2, .hold_stop = true, .stuck_stop = true },
        .{ .count = 2, .hold_stop = false, .late_arlo = true },
    };
    const Vector = microzig.utilities.SliceVector([]u8);
    for ([_]Error{ error.Timeout, error.BusTimeout, error.BusError, error.ArbitrationLoss }) |expected| {
        for (cases) |case| {
            if (expected == error.ArbitrationLoss and (case.count == 0 or case.stuck_stop or case.late_arlo)) continue;
            var bus: Bus = .{
                .hold_stop = case.hold_stop,
                .stuck_stop = case.stuck_stop,
                .addr_latched = case.count == 0 and !case.late_addr,
                .latch_addr_on_abort = case.late_addr,
                .fault = expected,
                .end = @min(case.count, 2),
            };
            const regs = bus.registers();
            var data = std.mem.zeroes([4]u8);
            var deadline = PollDeadline.init(0, default_timeout_us);
            var stop_requested = false;
            if (expected == error.Timeout) _ = deadline.expired(default_timeout_us + 1);
            if (case.count == 0) {
                try std.testing.expectError(expected, I2C.wait(regs, "ADDR", &deadline, now_us));
            } else {
                const vector = Vector.init(&.{data[0..case.count]});
                try std.testing.expectError(expected, I2C.receive_data(regs, vector, case.count, &deadline, &stop_requested));
            }
            const lost = expected == error.ArbitrationLoss or case.late_arlo;
            if (lost) {
                bus.master = false;
                bus.stop_pending = false;
                bus.fault = if (case.late_arlo) error.ArbitrationLoss else null;
            }
            const stop_writes = bus.stop_writes;
            const sr2_reads = bus.sr2_reads;
            const result = I2C.retire_failed_receive(Fixture{ .regs = regs }, expected, std.mem.zeroes(Control), stop_requested);
            try std.testing.expectEqual(expected, result);
            try std.testing.expectEqual(@as(usize, if (case.stuck_stop) 1 else 0), bus.resets);
            try std.testing.expectEqual(stop_writes + @as(usize, if (lost or stop_requested) 0 else 1), bus.stop_writes);
            if (lost) try std.testing.expectEqual(sr2_reads, bus.sr2_reads);
            if (case.count == 0) try std.testing.expectEqual(true, bus.released_safely.?);

            bus.bytes[bus.end] = 0x5a;
            bus.end += 1;
            bus.master = true;
            bus.hold_stop = false;
            deadline = PollDeadline.init(0, default_timeout_us);
            try I2C.receive_data(regs, Vector.init(&.{data[0..1]}), 1, &deadline, &stop_requested);
            try std.testing.expectEqual(@as(u8, 0x5a), data[0]);
        }
    }
}

test "F1 master waits time out with a stalled clock and prioritize hardware TIMEOUT" {
    var regs = std.mem.zeroes(I2C_Peripheral);
    const bus: I2C = .{ .regs = &regs };
    inline for (.{ "START", "ADDR", "ADD10", "RXNE", "TXE", "BTF" }) |flag| {
        regs.SR1.raw = 0;
        var deadline = PollDeadline.init(0, default_timeout_us);
        deadline.stalled_polls_left = 1;
        try std.testing.expectError(error.Timeout, I2C.wait(bus.regs, flag, &deadline, now_us));
        regs.SR1.modify(.{ .TIMEOUT = 1 });
        regs.SR1.modify_one(flag, 1);
        deadline = PollDeadline.init(0, default_timeout_us);
        try std.testing.expectError(error.BusTimeout, I2C.wait(bus.regs, flag, &deadline, now_us));
    }
    regs.SR1.raw = 0;
    regs.CR1.modify(.{ .STOP = 1 });
    var deadline = PollDeadline.init(0, default_timeout_us);
    deadline.stalled_polls_left = 1;
    try std.testing.expectError(error.Timeout, I2C.wait_for_stop(bus.regs, &deadline, now_us));
    try std.testing.expectError(error.UnrecoverableError, bus.prepare());
}

test "F1 rejects master readiness first observed after the transaction deadline" {
    const Clock = struct {
        fn late() u64 {
            return default_timeout_us + 1;
        }
    };
    var regs = std.mem.zeroes(I2C_Peripheral);
    const bus: I2C = .{ .regs = &regs };
    inline for (.{ "START", "ADDR", "ADD10", "RXNE", "TXE", "BTF" }) |flag| {
        regs.SR1.raw = 0;
        regs.SR1.modify_one(flag, 1);
        var deadline = PollDeadline.init(0, default_timeout_us);
        try std.testing.expectError(error.Timeout, I2C.wait(bus.regs, flag, &deadline, Clock.late));
    }

    regs.SR1.raw = 0;
    var deadline = PollDeadline.init(0, default_timeout_us);
    try std.testing.expectError(error.Timeout, I2C.wait_for_stop(bus.regs, &deadline, Clock.late));
}

test "F1 blocking transfers return Timeout and reset a stuck START" {
    var regs = std.mem.zeroes(I2C_Peripheral);
    const bus: I2C = .{ .regs = &regs };
    bus.apply(.{ .pclk = 8_000_000, .speed = 100_000 });
    const address = Address.new(0x40);
    const timeout = Duration.from_us(0);
    const control = regs.CR1.read();
    const clock_control = regs.CCR.read();
    var data = [_]u8{0xa5};

    try std.testing.expectError(error.Timeout, bus.read_blocking(address, &data, timeout));
    try std.testing.expectEqual(control, regs.CR1.read());
    try std.testing.expectEqual(clock_control, regs.CCR.read());
    try std.testing.expectEqual(@as(u8, 0xa5), data[0]);

    try std.testing.expectError(error.Timeout, bus.write_blocking(address, &data, timeout));
    try std.testing.expectEqual(control, regs.CR1.read());
    try std.testing.expectEqual(clock_control, regs.CCR.read());
}
