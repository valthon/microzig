//! EFR32MG24 EUSART asynchronous and synchronous-main lifecycle.
const hal = @import("microzig").hal;
const clocks = hal.clocks;

pub const Error = error{Timeout};
pub const fifo_depth = 16; // EFR32xG24 RM §§21.3.2.5.1, 21.3.2.6.1.

/// Start UART I/O after configuring with EN clear. The clock must remain on
/// until disable succeeds.
pub fn enable(reg: anytype, divider: u20, limit: clocks.Deadline) Error!void {
    try enable_io(Mmio(@TypeOf(reg)){ .reg = reg, .divider = divider }, limit);
}

/// Disable asynchronous or synchronous-main I/O. Use reset to leave
/// synchronous-main mode (EFR32MG24 Errata §2.2).
/// EFR32xG24 RM §§21.3.1, 21.5.
pub fn disable(reg: anytype, limit: clocks.Deadline) Error!void {
    try disable_io(Mmio(@TypeOf(reg)){ .reg = reg }, limit);
}

/// Recheck after expiry in case a callback interrupted the last poll.
pub fn wait_bits(register: anytype, comptime names: []const []const u8, comptime set: bool, limit: clocks.Deadline) bool {
    return clocks.wait_bits(register, names, set, limit) or clocks.wait_bits(register, names, set, .{ .start = limit.start, .budget = 0 });
}

const Command = enum { enable, disable, clear_triggers, set_divider, clear_tx, start_io, stop_io, phase_high, phase_low };
const Status = enum { disable_complete, synced, tx_clear, io_enabled, io_disabled };

fn enable_io(io: anytype, limit: anytype) Error!void {
    try io.wait_for(.disable_complete, limit);
    try command(io, .enable, limit);
    try command(io, .clear_triggers, limit);
    try command(io, .set_divider, limit);
    try command(io, .clear_tx, limit);
    try io.wait_for(.tx_clear, limit);
    try command(io, .start_io, limit);
    try io.wait_for(.synced, limit);
    try io.wait_for(.io_enabled, limit);
}

fn disable_io(io: anytype, limit: anytype) Error!void {
    try io.wait_for(.disable_complete, limit);
    if (!io.enabled()) return;
    try io.wait_for(.tx_clear, limit);
    try command(io, .stop_io, limit);
    try io.wait_for(.synced, limit);
    try io.wait_for(.io_disabled, limit);
    try command(io, .disable, limit);
    try io.wait_for(.disable_complete, limit);
}

fn reset_io(io: anytype, limit: anytype) Error!void {
    try disable_io(io, limit);
    try check_deadline(limit);
    // Propagate the disable handshake before leaving synchronous main mode.
    for (0..4) |_| {
        io.write(.phase_high);
        io.write(.phase_low);
    }
}

fn command(io: anytype, comptime cmd: Command, limit: anytype) Error!void {
    // RM §§4.2.4.4.4, 21.4–5: TRIGCTRL, CLKDIV and CMD are LFSYNC.
    // Drain pending writes before the next write, with the kernel clock live.
    switch (cmd) {
        .clear_triggers, .set_divider, .clear_tx, .start_io, .stop_io => try io.wait_for(.synced, limit),
        else => {},
    }
    try check_deadline(limit);
    io.write(cmd);
}

fn Mmio(comptime Register: type) type {
    return struct {
        reg: Register,
        divider: u20 = 0,

        fn enabled(self: @This()) bool {
            return @backingInt(self.reg.EN.read().EN) != 0;
        }

        fn write(self: @This(), comptime cmd: Command) void {
            const reg = self.reg;
            switch (cmd) {
                .enable => reg.EN.write(hal.register_value(&reg.EN, .{ .EN = 1 })),
                .disable => reg.EN.write(hal.register_value(&reg.EN, .{})),
                .clear_triggers => reg.TRIGCTRL.write(hal.register_value(&reg.TRIGCTRL, .{})),
                .set_divider => reg.CLKDIV.write(hal.register_value(&reg.CLKDIV, .{ .DIV = self.divider })),
                .clear_tx => reg.CMD.write(hal.register_value(&reg.CMD, .{ .CLEARTX = 1 })),
                .start_io => reg.CMD.write(hal.register_value(&reg.CMD, .{ .TXEN = 1, .RXEN = 1 })),
                .stop_io => reg.CMD.write(hal.register_value(&reg.CMD, .{ .TXDIS = 1, .RXDIS = 1 })),
                .phase_high => hal.write_alias_bits(&reg.CFG2, .set, &.{"CLKPHA"}),
                .phase_low => hal.write_alias_bits(&reg.CFG2, .clear, &.{"CLKPHA"}),
            }
        }

        fn wait_for(self: @This(), comptime status: Status, limit: clocks.Deadline) Error!void {
            const reg = self.reg;
            const ready = switch (status) {
                .disable_complete => wait_bits(&reg.EN, &.{"DISABLING"}, false, limit),
                .synced => wait_bits(&reg.SYNCBUSY, &.{
                    "DIV",        "RXTEN",   "TXTEN",    "RXEN",      "RXDIS", "TXEN", "TXDIS", "RXBLOCKEN",
                    "RXBLOCKDIS", "TXTRIEN", "TXTRIDIS", "AUTOTXTEN",
                }, false, limit),
                .tx_clear => wait_bits(&reg.STATUS, &.{"CLEARTXBUSY"}, false, limit),
                .io_enabled => wait_bits(&reg.STATUS, &.{ "TXENS", "RXENS" }, true, limit),
                .io_disabled => wait_bits(&reg.STATUS, &.{ "TXENS", "RXENS" }, false, limit),
            };
            if (!ready) return error.Timeout;
        }
    };
}

/// Leave the block disabled with default CONFIG registers and empty FIFOs.
/// The enable sequence programs the synchronized trigger and baud registers.
pub fn reset(reg: anytype, limit: clocks.Deadline) Error!void {
    try reset_io(Mmio(@TypeOf(reg)){ .reg = reg }, limit);
    // Follow the CONFIG order in the SDK's EUSART_Reset.
    reg.CFG2.write(hal.register_value(&reg.CFG2, .{ .AUTOCS = 1 }));
    reg.CFG1.write(hal.register_value(&reg.CFG1, .{ .RXFIW = .ONEFRAME, .TXFIW = .ONEFRAME }));
    reg.CFG0.write(hal.register_value(&reg.CFG0, .{}));
    reg.FRAMECFG.write(hal.register_value(&reg.FRAMECFG, .{ .DATABITS = .EIGHT, .STOPBITS = .ONE }));
    reg.DTXDATCFG.write(hal.register_value(&reg.DTXDATCFG, .{}));
    reg.TIMINGCFG.write(hal.register_value(&reg.TIMINGCFG, .{ .SETUPWINDOW = 5 }));
    reg.DALICFG.write(hal.register_value(&reg.DALICFG, .{}));
    reg.IRHFCFG.write(hal.register_value(&reg.IRHFCFG, .{}));
    if (@hasField(@TypeOf(reg.*), "IRLFCFG"))
        reg.IRLFCFG.write(hal.register_value(&reg.IRLFCFG, .{}));
    reg.STARTFRAMECFG.write(hal.register_value(&reg.STARTFRAMECFG, .{}));
    reg.SIGFRAMECFG.write(hal.register_value(&reg.SIGFRAMECFG, .{}));
    reg.IEN.write(hal.register_value(&reg.IEN, .{}));
    try discard_tx(reg, limit);
    try discard_rx(reg, limit);
    hal.write_alias_bits(&reg.IF, .clear, &.{
        "TXC",  "TXFL", "TXOF",   "TXUF", "RXFL",         "RXFULL", "RXOF",   "RXUF", "PERR",
        "FERR", "MPAF", "STARTF", "SIGF", "AUTOBAUDDONE", "RXTO",   "TXIDLE", "CCF",  "LOADERR",
    });
    if (@hasField(@TypeOf(reg.IF.read()), "CSWU"))
        hal.write_alias_bits(&reg.IF, .clear, &.{"CSWU"});
}

/// The TX FIFO outlives EN, and CLEARTX works only with EN set in asynchronous
/// mode (RM §§21.3.2.5.1, 21.5.15). Call with that mode configured and EN clear.
/// TX stays off, so nothing reaches the pin.
fn discard_tx(reg: anytype, limit: clocks.Deadline) Error!void {
    if (@backingInt(reg.STATUS.read().TXFCNT) == 0) return;
    try discard_tx_io(Mmio(@TypeOf(reg)){ .reg = reg }, limit);
    if (@backingInt(reg.STATUS.read().TXFCNT) != 0) return error.Timeout;
}

fn discard_tx_io(io: anytype, limit: anytype) Error!void {
    try command(io, .enable, limit);
    try command(io, .clear_tx, limit);
    try io.wait_for(.tx_clear, limit);
    try io.wait_for(.synced, limit);
    try command(io, .disable, limit);
    try io.wait_for(.disable_complete, limit);
}

/// Call with RX disabled and its watermark at one frame.
pub fn discard_rx(reg: anytype, limit: clocks.Deadline) Error!void {
    for (0..fifo_depth) |_| {
        if (@backingInt(reg.STATUS.read().RXFL) == 0) return;
        try check_deadline(limit);
        _ = reg.RXDATA.read();
    }
    if (@backingInt(reg.STATUS.read().RXFL) != 0) return error.Timeout;
}

fn check_deadline(limit: anytype) Error!void {
    if (limit.expired()) return error.Timeout;
}

test "EUSART TX discard enables without TX, waits for the flush and disables" {
    const testing = @import("std").testing;
    const Trace = struct {
        log: [8]u8 = undefined,
        len: usize = 0,

        fn note(self: *@This(), char: u8) void {
            self.log[self.len] = char;
            self.len += 1;
        }

        fn write(self: *@This(), comptime cmd: Command) void {
            self.note(switch (cmd) {
                .enable => 'E',
                .clear_tx => 'C',
                .disable => 'D',
                else => @compileError("unexpected command"),
            });
        }

        fn wait_for(self: *@This(), comptime status: Status, _: Limit) Error!void {
            self.note(switch (status) {
                .synced => 's',
                .tx_clear => 'c',
                .disable_complete => 'd',
                else => @compileError("unexpected wait"),
            });
        }

        const Limit = struct {
            fn expired(_: @This()) bool {
                return false;
            }
        };
    };
    var io: Trace = .{};
    try discard_tx_io(&io, Trace.Limit{});
    try testing.expectEqualStrings("EsCcsDd", io.log[0..io.len]);
}

test "EUSART commands wait for synchronization and E302 clocks only after disable" {
    const testing = @import("std").testing;
    const Event = union(enum) {
        command: Command,
        status: struct { kind: Status, ready: bool = true },
        enabled: bool,
    };
    const Trace = struct {
        steps: []const Event,

        fn next(self: *@This()) Event {
            const step = self.steps[0];
            self.steps = self.steps[1..];
            return step;
        }

        fn enabled(self: *@This()) bool {
            return self.next().enabled;
        }

        fn write(self: *@This(), comptime cmd: Command) void {
            testing.expectEqual(cmd, self.next().command) catch @panic("unexpected EUSART command");
        }

        fn wait_for(self: *@This(), comptime status: Status, _: Limit) Error!void {
            const expected = self.next().status;
            testing.expectEqual(expected.kind, status) catch @panic("unexpected EUSART wait");
            if (!expected.ready) return error.Timeout;
        }

        const Limit = struct {
            fn expired(_: @This()) bool {
                return false;
            }
        };
    };
    const limit: Trace.Limit = .{};
    var trace: Trace = .{ .steps = &.{
        .{ .status = .{ .kind = .disable_complete } },
        .{ .command = .enable },
        .{ .status = .{ .kind = .synced } },
        .{ .command = .clear_triggers },
        .{ .status = .{ .kind = .synced } },
        .{ .command = .set_divider },
        .{ .status = .{ .kind = .synced } },
        .{ .command = .clear_tx },
        .{ .status = .{ .kind = .tx_clear } },
        .{ .status = .{ .kind = .synced } },
        .{ .command = .start_io },
        .{ .status = .{ .kind = .synced } },
        .{ .status = .{ .kind = .io_enabled } },
        .{ .status = .{ .kind = .disable_complete } },
        .{ .enabled = true },
        .{ .status = .{ .kind = .tx_clear } },
        .{ .status = .{ .kind = .synced } },
        .{ .command = .stop_io },
        .{ .status = .{ .kind = .synced } },
        .{ .status = .{ .kind = .io_disabled } },
        .{ .command = .disable },
        .{ .status = .{ .kind = .disable_complete, .ready = false } },
        .{ .status = .{ .kind = .disable_complete } },
        .{ .enabled = false },
        .{ .command = .phase_high },
        .{ .command = .phase_low },
        .{ .command = .phase_high },
        .{ .command = .phase_low },
        .{ .command = .phase_high },
        .{ .command = .phase_low },
        .{ .command = .phase_high },
        .{ .command = .phase_low },
    } };
    try enable_io(&trace, limit);
    try testing.expectError(error.Timeout, reset_io(&trace, limit));
    try reset_io(&trace, limit);
    try testing.expectEqual(@as(usize, 0), trace.steps.len);

    trace.steps = &.{
        .{ .status = .{ .kind = .disable_complete } },
        .{ .command = .enable },
        .{ .status = .{ .kind = .synced } },
        .{ .command = .clear_triggers },
        .{ .status = .{ .kind = .synced, .ready = false } },
    };
    try testing.expectError(error.Timeout, enable_io(&trace, limit));
    try testing.expectEqual(@as(usize, 0), trace.steps.len);

    trace.steps = &.{
        .{ .status = .{ .kind = .disable_complete } },
        .{ .enabled = true },
        .{ .status = .{ .kind = .tx_clear, .ready = false } },
    };
    try testing.expectError(error.Timeout, disable_io(&trace, limit));
    try testing.expectEqual(@as(usize, 0), trace.steps.len);
}
