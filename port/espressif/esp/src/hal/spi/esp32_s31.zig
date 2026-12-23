//! S31 GPSPI2/GPSPI3 master over the CPU data buffer or AXI GDMA: modes 0–3, MSB- or
//! LSB-first, single-line MOSI/MISO, full duplex or one direction, any
//! finite length in CPU chunks of at most 64 bytes or one DMA transaction
//! of up to 32768 bytes, with stop and recovery. No CS
//! output (`SPI_Device` drives a GPIO chip select), no dual/quad/octal
//! lines, no slave mode and no interrupt line.
//! TRM v0.2 has no SPI chapter (ch. 41 "to be added later"); addresses from
//! its memory map, everything else from IDF v6.1.1:
//! esp_hal_gpspi/esp32s31/include/hal/spi_ll.h:256-282 (master init),
//! 343-355 (apply/start), 388-430 (FIFO resets), 493-580 (data buffer),
//! 608-645 (bit order, modes), 832-905 (SPI_CLOCK), 937-943 (idle level),
//! 995-1000 (MS_DLEN);
//! esp_hal_gpspi/spi_hal.c:14-37 (init order);
//! esp_driver_spi/src/gpspi/spi_master.c:409-425,684-688 (source clock).
const std = @import("std");
const microzig = @import("microzig");
const shared = @import("shared-registers");
const clocks = @import("../clocks/esp32_s31.zig");
const gdma = @import("../gdma/esp32_s31.zig");
const dma_logic = @import("../gdma/s31.zig");
const vectors = @import("../i2c/s31.zig");
const logic = @import("s31.zig");
const guard = @import("../primary_guard.zig");
const irq = microzig.cpu.interrupt;
const peripherals = microzig.chip.peripherals;
const Pin = microzig.hal.gpio.Pin;
const signals = microzig.hal.gpio.signals;

pub const Instance = logic.Instance;
pub const Phase = logic.Phase;
pub const Outcome = logic.Outcome;
pub const Completion = logic.Completion;
pub const Mode = logic.Mode;
pub const BitOrder = logic.BitOrder;
pub const Config = logic.Config;
/// Same lanes as hal.spi on C3/C6/H2. Only `single_two_wires` is
/// supported; the others return `Unsupported`.
pub const BitMode = enum { single_one_wire, single_two_wires, dual, quad };
pub const BusError = logic.Error || gdma.Error || clocks.LeaseError || error{ ClockUpdateTimeout, UnsupportedRate, InvalidDeadline, SystimerUnavailable };
/// AXI descriptor storage, one descriptor per 4092 bytes.
pub const DMA_Descriptor = gdma.descriptor_type(.axi);

fn Channels(comptime index: u3) type {
    return struct {
        tx: gdma.Channel(.axi, index, .tx) = .{},
        rx: gdma.Channel(.axi, index, .rx) = .{},

        fn claim(self: *@This(), trigger: gdma.Trigger) BusError!void {
            try self.rx.claim(null);
            errdefer self.rx.deinit() catch unreachable; // Claimed here, never armed.
            try self.tx.claim(null);
            errdefer self.tx.deinit() catch unreachable;
            try self.rx.attach(.{ .trigger = trigger, .direction = .rx });
            try self.tx.attach(.{ .trigger = trigger, .direction = .tx });
        }
    };
}

const DMA_Pair = union(enum) {
    none,
    pair0: Channels(0),
    pair1: Channels(1),
    pair2: Channels(2),
};

/// The blocking aliases' set: a subset of DatagramDevice.WriteError and
/// ReadError, which drivers.zig `SPI_Device` returns.
pub const Error = error{ IoError, Timeout, Unsupported };
/// Functional clock after the HP_SYS_CLKRST source divider.
pub const source_hz = clocks.xtal_hz / logic.source_divider;

const Budget = dma_logic.Budget;
/// CMD.UPDATE crosses into the SPI clock domain in a few SPI clocks
/// (spi_ll.h:343-347 waits unbounded); bound it by reads and time.
const update_polls = 10_000;
const update_us = 100;

comptime {
    const Raw = @TypeOf(peripherals.SPI2.SPI_DMA_INT_RAW.read());
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "SPI_DMA_INFIFO_FULL_ERR_INT_RAW") == logic.events.infifo_full_err);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "SPI_DMA_OUTFIFO_EMPTY_ERR_INT_RAW") == logic.events.outfifo_empty_err);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "SPI_TRANS_DONE_INT_RAW") == logic.events.trans_done);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "SPI_MST_RX_AFIFO_WFULL_ERR_INT_RAW") == logic.events.rx_afifo_wfull_err);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(Raw, "SPI_MST_TX_AFIFO_REMPTY_ERR_INT_RAW") == logic.events.tx_afifo_rempty_err);
    std.debug.assert(@as(u32, 1) << @bitOffsetOf(@TypeOf(peripherals.SPI2.SPI_CMD.read()), "SPI_USR") == cmd_usr);
    // SPI3 is a different generated type with fewer fields; every register
    // this file touches sits at the same offset in both.
    for ([_][]const u8{ "SPI_CMD", "SPI_CTRL", "SPI_CLOCK", "SPI_USER", "SPI_USER1", "SPI_USER2", "SPI_MS_DLEN", "SPI_MISC", "SPI_DMA_CONF", "SPI_DMA_INT_ENA", "SPI_DMA_INT_CLR", "SPI_DMA_INT_RAW", "SPI_W0", "SPI_W15", "SPI_SLAVE", "SPI_CLK_GATE" }) |name| {
        std.debug.assert(@offsetOf(@TypeOf(peripherals.SPI2.*), name) == @offsetOf(@TypeOf(peripherals.SPI3.*), name));
    }
}

const cmd_usr: u32 = 1 << 24;
/// CPU-buffer transfers watch TRANS_DONE and the master async-FIFO
/// errors, not the DMA FIFO errors.
const cpu_events = logic.events.trans_done | logic.events.rx_afifo_wfull_err | logic.events.tx_afifo_rempty_err;

var owners: [2]?*Bus = @splat(null);

fn tick() BusError!u52 {
    return microzig.hal.systimer.unit(0).try_read() catch return error.SystimerUnavailable;
}

fn regs(comptime instance: Instance) switch (instance) {
    .spi2 => @TypeOf(peripherals.SPI2),
    .spi3 => @TypeOf(peripherals.SPI3),
} {
    return switch (instance) {
        .spi2 => peripherals.SPI2,
        .spi3 => peripherals.SPI3,
    };
}

const ClockFields = struct { source: u2, hs_div: u8, mst_div: u8 };

/// HP_SYS_CLKRST GPSPIn_CTRL0 also holds the lease's gates: read-modify-
/// write under the mask. Source XTAL, HS ÷1, MST ÷2 (spi_master.c:409-425,
/// 684-688: hs_div = pre/2, mst_div = 2).
fn set_clock(instance: Instance, fields: ClockFields) void {
    const clkrst = peripherals.HP_SYS_CLKRST;
    switch (instance) {
        .spi2 => shared.modify(&clkrst.GPSPI2_CTRL0, .{
            .REG_GPSPI2_CLK_SRC_SEL = fields.source,
            .REG_GPSPI2_HS_CLK_DIV_NUM = fields.hs_div,
            .REG_GPSPI2_MST_CLK_DIV_NUM = fields.mst_div,
        }),
        .spi3 => shared.modify(&clkrst.GPSPI3_CTRL0, .{
            .REG_GPSPI3_CLK_SRC_SEL = fields.source,
            .REG_GPSPI3_HS_CLK_DIV_NUM = fields.hs_div,
            .REG_GPSPI3_MST_CLK_DIV_NUM = fields.mst_div,
        }),
    }
}

fn read_clock(instance: Instance) ClockFields {
    const clkrst = peripherals.HP_SYS_CLKRST;
    return switch (instance) {
        .spi2 => blk: {
            const word = clkrst.GPSPI2_CTRL0.read();
            break :blk .{ .source = word.REG_GPSPI2_CLK_SRC_SEL, .hs_div = word.REG_GPSPI2_HS_CLK_DIV_NUM, .mst_div = word.REG_GPSPI2_MST_CLK_DIV_NUM };
        },
        .spi3 => blk: {
            const word = clkrst.GPSPI3_CTRL0.read();
            break :blk .{ .source = word.REG_GPSPI3_CLK_SRC_SEL, .hs_div = word.REG_GPSPI3_HS_CLK_DIV_NUM, .mst_div = word.REG_GPSPI3_MST_CLK_DIV_NUM };
        },
    };
}

/// spi_ll_master_init (spi_ll.h:256-282), every event masked and
/// cleared, mode, bit order, idle-high data lines (SPI_LL_MOSI_FREE_LEVEL,
/// spi_ll.h:48,937-943), CS outputs disabled and SPI_CLOCK. The pinned
/// caller issues UPDATE outside the mask.
fn program(r: anytype, clock: u32, config: Config) void {
    const bits = logic.mode_bits(config.mode);
    const order = @backingInt(config.bit_order);
    r.SPI_USER1.modify(.{ .SPI_CS_SETUP_TIME = 0, .SPI_CS_HOLD_TIME = 0, .SPI_MST_WFULL_ERR_END_EN = 0 });
    r.SPI_SLAVE.write_raw(0);
    r.SPI_USER.write_raw(0);
    r.SPI_USER.modify(.{ .SPI_CK_OUT_EDGE = bits.ck_out_edge });
    r.SPI_USER2.modify(.{ .SPI_MST_REMPTY_ERR_END_EN = 0 });
    r.SPI_DMA_CONF.write_raw(0);
    r.SPI_DMA_CONF.modify(.{ .SPI_SLV_TX_SEG_TRANS_CLR_EN = 1, .SPI_SLV_RX_SEG_TRANS_CLR_EN = 1 });
    r.SPI_DMA_INT_ENA.write_raw(0);
    r.SPI_DMA_INT_CLR.write_raw(logic.events.all);
    r.SPI_CTRL.modify(.{
        .SPI_FADDR_DUAL = 0,
        .SPI_FADDR_QUAD = 0,
        .SPI_FCMD_DUAL = 0,
        .SPI_FCMD_QUAD = 0,
        .SPI_FREAD_DUAL = 0,
        .SPI_FREAD_QUAD = 0,
        .SPI_Q_POL = 1,
        .SPI_D_POL = 1,
        .SPI_HOLD_POL = 1,
        .SPI_WP_POL = 1,
        .SPI_RD_BIT_ORDER = order,
        .SPI_WR_BIT_ORDER = order,
    });
    r.SPI_MISC.modify(.{ .SPI_CS0_DIS = 1, .SPI_CS1_DIS = 1, .SPI_CS2_DIS = 1, .SPI_CK_DIS = 0, .SPI_CK_IDLE_EDGE = bits.ck_idle_edge, .SPI_CS_KEEP_ACTIVE = 0 });
    r.SPI_CLOCK.write_raw(clock);
}

/// spi_ll_apply_config with a bounded wait.
fn update(r: anytype) bool {
    var budget = Budget.init(tick() catch 0, update_us, update_polls, microzig.hal.systimer.ticks_per_us()) catch return false;
    r.SPI_CMD.modify(.{ .SPI_UPDATE = 1 });
    // esp32-s31-peripherals.md invariant 8: a self-clearing handshake
    // observed clear is accepted even after the deadline.
    while (r.SPI_CMD.read().SPI_UPDATE != 0) {
        const now = tick() catch budget.start +% budget.ticks;
        if (budget.expired(now)) return false;
    }
    return true;
}

/// spi_hal_hw_prepare_rx/_tx (spi_hal_iram.c:213-226): reset the DMA
/// side's FIFO, clear its error and enable its requests. The FIFO errors
/// are cleared with every other event by the caller.
fn prepare_dma(r: anytype, transmit: bool, receive: bool) void {
    if (receive) {
        r.SPI_DMA_CONF.modify(.{ .SPI_RX_AFIFO_RST = 1 });
        r.SPI_DMA_CONF.modify(.{ .SPI_RX_AFIFO_RST = 0, .SPI_DMA_RX_ENA = 1 });
    }
    if (transmit) {
        r.SPI_DMA_CONF.modify(.{ .SPI_DMA_AFIFO_RST = 1 });
        r.SPI_DMA_CONF.modify(.{ .SPI_DMA_AFIFO_RST = 0, .SPI_DMA_TX_ENA = 1 });
    }
}

/// Program USER phases and MS_DLEN = bits − 1 (spi_ll.h:995-1000).
/// The pinned caller applies UPDATE outside the mask, then triggers USR
/// under the mask (spi_ll.h:343-355).
fn setup_begin(r: anytype, bytes: usize, transmit: bool, receive: bool) void {
    r.SPI_USER.modify(.{
        .SPI_DOUTDIN = @intFromBool(transmit and receive),
        .SPI_SIO = 0,
        .SPI_FWRITE_DUAL = 0,
        .SPI_FWRITE_QUAD = 0,
        .SPI_USR_COMMAND = 0,
        .SPI_USR_ADDR = 0,
        .SPI_USR_DUMMY = 0,
        .SPI_USR_MOSI = @intFromBool(transmit),
        .SPI_USR_MISO = @intFromBool(receive),
        .SPI_USR_MOSI_HIGHPART = 0,
        .SPI_USR_MISO_HIGHPART = 0,
        .SPI_CS_SETUP = 0,
        .SPI_CS_HOLD = 0,
    });
    r.SPI_MS_DLEN.write(.{ .SPI_MS_DATA_BITLEN = @intCast(bytes * 8 - 1) });
}

fn reset_cpu_fifos(r: anytype) void {
    r.SPI_DMA_CONF.modify(.{ .SPI_BUF_AFIFO_RST = 1, .SPI_RX_AFIFO_RST = 1 });
    r.SPI_DMA_CONF.modify(.{ .SPI_BUF_AFIFO_RST = 0, .SPI_RX_AFIFO_RST = 0 });
}

fn write_words(r: anytype, words: *const [logic.fifo_bytes / 4]u32) void {
    inline for (0..logic.fifo_bytes / 4) |index| {
        @field(r, std.fmt.comptimePrint("SPI_W{d}", .{index})).write_raw(words[index]);
    }
}

fn read_words(r: anytype, words: *[logic.fifo_bytes / 4]u32) void {
    inline for (0..logic.fifo_bytes / 4) |index| {
        words[index] = @field(r, std.fmt.comptimePrint("SPI_W{d}", .{index})).raw;
    }
}

/// Last generation's hardware evidence, captured before W1C.
pub const Diagnostics = struct {
    /// DMA_INT_RAW master events accumulated over the transfer.
    raw: u32 = 0,
    /// SPI_CMD at the last record (bit 24 = USR).
    cmd: u32 = 0,
    chunks: u32 = 0,
    /// CMD.UPDATE that did not clear within its bound.
    update_timeouts: u8 = 0,
    /// SPI_CLOCK and SPI_CLK_GATE as programmed, for the board report.
    clock: u32 = 0,
    clk_gate: u32 = 0,
    dma_conf: u32 = 0,
    dma_tx: ?gdma.Completion = null,
    dma_rx: ?gdma.Completion = null,
    completion: ?Completion = null,
};

/// The pads a bus drives. Each is optional; MOSI and MISO may be the same
/// pad (loopback: output and input enabled together).
pub const Pins = struct {
    sck: ?Pin = null,
    mosi: ?Pin = null,
    miso: ?Pin = null,
};

fn same(maybe: ?Pin, pad: Pin) bool {
    return if (maybe) |other| other == pad else false;
}

const DMA_Submission = struct {
    bus: *Bus,
    tx: []const u8,
    rx: []u8,
    output: []DMA_Descriptor,
    input: []DMA_Descriptor,
    timeout_us: u32,
    poll_limit: u32,

    pub fn start_channel(self: DMA_Submission, comptime direction: gdma.Direction) BusError!void {
        switch (self.bus.dma) {
            .none => unreachable,
            inline else => |*channels| {
                _ = if (direction == .rx)
                    try channels.rx.start(self.input, self.rx, self.timeout_us, self.poll_limit)
                else
                    try channels.tx.start(self.output, self.tx, self.timeout_us, self.poll_limit);
            },
        }
    }

    pub fn disable_dma_requests(self: DMA_Submission) void {
        self.bus.disable_dma_requests();
    }
};

const DMA_IO = struct {
    bus: *Bus,

    pub fn disable_dma_requests(self: DMA_IO) void {
        self.bus.disable_dma_requests();
    }

    pub fn poll_channel(self: DMA_IO, comptime direction: gdma.Direction) BusError!?gdma.Completion {
        return switch (self.bus.dma) {
            .none => unreachable,
            inline else => |*channels| if (direction == .rx) channels.rx.poll() else channels.tx.poll(),
        };
    }

    pub fn abort_channel(self: DMA_IO, comptime direction: gdma.Direction) BusError!void {
        // Bound the reset-availability handshake even if the DMA stalls.
        const abort_polls = 1_000_000;
        return switch (self.bus.dma) {
            .none => unreachable,
            inline else => |*channels| if (direction == .rx) channels.rx.abort(abort_polls) else channels.tx.abort(abort_polls),
        };
    }

    pub fn dma_snapshot(self: DMA_IO) logic.Snapshot {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return switch (self.bus.instance) {
            inline else => |instance| blk: {
                const r = regs(instance);
                const cmd = r.SPI_CMD.raw;
                const watched = logic.dma_events(self.bus.machine.transmit, self.bus.machine.receive);
                const raw = r.SPI_DMA_INT_RAW.raw & watched;
                self.bus.diagnostic.raw |= raw;
                self.bus.diagnostic.cmd = cmd;
                self.bus.diagnostic.dma_conf = r.SPI_DMA_CONF.raw;
                // Leave TRANS_DONE latched until the next transfer's W1C.
                break :blk logic.Snapshot.decode(raw, cmd & cmd_usr != 0);
            },
        };
    }
};

/// Stationary caller storage for one GPSPI controller in master mode.
pub const Bus = struct {
    instance: Instance = .spi2,
    lease: clocks.PeripheralLease = .{},
    machine: logic.Machine = .{},
    config: Config = .{},
    clock: logic.Clock = .{ .register = 0, .hz = 0 },
    previous_clock: ClockFields = undefined,
    tx: []const []const u8 = &.{},
    tx_cursor: vectors.VectorCursor([]const u8, logic.fifo_bytes) = .{},
    rx_cursor: vectors.VectorCursor([]u8, logic.fifo_bytes) = .{},
    rx: []const []u8 = &.{},
    dma: DMA_Pair = .none,
    dma_budget: Budget = undefined,
    entry_active: bool = false,
    pending_update: bool = false,
    blocking_deadline: ?*const Budget = null,
    diagnostic: Diagnostics = .{},
    /// A generation a blocking alias gave up on without consuming it.
    abandoned: ?u64 = null,

    fn owned(self: *Bus) BusError!void {
        if (owners[@backingInt(self.instance)] != self) return error.Unavailable;
    }

    fn enter(self: *Bus) BusError!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        if (self.entry_active) return error.Busy;
        self.entry_active = true;
    }

    fn leave(self: *Bus) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.entry_active = false;
    }

    /// Program the controller for `config`; on an UPDATE that never clears
    /// the bus enters fault.
    fn apply(self: *Bus, clock: logic.Clock, config: Config) BusError!void {
        self.config = config;
        self.clock = clock;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            switch (self.instance) {
                inline else => |instance| program(regs(instance), clock.register, config),
            }
        }
        const applied = switch (self.instance) {
            inline else => |instance| update(regs(instance)),
        };
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.diagnostic.clock = clock.register;
        self.diagnostic.clk_gate = switch (self.instance) {
            inline else => |instance| regs(instance).SPI_CLK_GATE.raw,
        };
        if (!applied) {
            self.diagnostic.update_timeouts +|= 1;
            self.machine.hardware_fault();
            return error.Failed;
        }
    }

    /// Claim `instance`: clock lease, exclusive controller reset, source
    /// XTAL ÷2 (20 MHz), SPI_CLOCK for `config.frequency`, mode and bit
    /// order of `config`.
    pub fn claim(self: *Bus, instance: Instance, config: Config) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        const clock = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owners[@backingInt(instance)] != null) return error.Busy;
            if (self.machine.phase != .off) return error.Busy;
            const clock = try logic.calculate_clock(source_hz, config.frequency);
            const peripheral: clocks.Peripheral = switch (instance) {
                .spi2 => .gpspi2,
                .spi3 => .gpspi3,
            };
            try self.lease.claim(peripheral, .xtal);

            self.lease.reset() catch |err| {
                try self.lease.deinit();
                return err;
            };
            self.instance = instance;
            self.machine = .{};
            try self.machine.claim();
            self.tx = &.{};
            self.rx = &.{};
            self.diagnostic = .{};
            self.abandoned = null;
            self.pending_update = false;
            self.previous_clock = read_clock(instance);
            set_clock(instance, .{ .source = 0, .hs_div = 0, .mst_div = logic.source_divider - 1 });
            owners[@backingInt(instance)] = self;
            self.entry_active = true;
            break :blk clock;
        };
        defer self.leave();
        self.apply(clock, config) catch |err| {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            owners[@backingInt(instance)] = null;
            set_clock(instance, self.previous_clock);
            self.machine = .{};
            try self.lease.deinit();
            return err;
        };
    }

    /// Change rate, mode or bit order; configure family.
    pub fn configure(self: *Bus, config: Config) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        try self.enter();
        defer self.leave();
        return self.configure_inner(config);
    }

    fn configure_inner(self: *Bus, config: Config) BusError!void {
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            try self.machine.refuse_active_dma();
            self.record_locked();
            try self.machine.configure();
        }
        const clock = try logic.calculate_clock(source_hz, config.frequency);
        try self.apply(clock, config);
    }

    /// Route SCK and MOSI through the matrix as push-pull outputs and MISO
    /// as an input (Matrix:103–147). SCK keeps its input enabled so its
    /// idle level can be read back. Configure family; the pads stay with
    /// the caller after deinit.
    pub fn connect_pins(self: *Bus, pins: Pins) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        try self.enter();
        defer self.leave();
        return self.connect_pins_inner(pins);
    }

    fn connect_pins_inner(self: *Bus, pins: Pins) BusError!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        try self.machine.refuse_active_dma();
        self.record_locked();
        try self.machine.configure();
        const sck_out, const mosi_out, const miso_in = switch (self.instance) {
            .spi2 => .{ signals.output.spi2_ck_pad_out, signals.output.spi2_d_pad_out, signals.input.spi2_q_pad_in },
            .spi3 => .{ signals.output.spi3_ck_pad_out, signals.output.spi3_d_pad_out, signals.input.spi3_q_pad_in },
        };
        if (pins.sck) |pad| {
            pad.apply(.{ .output_enable = true, .input_enable = true });
            pad.connect_peripheral_to_output(.{ .signal = sck_out });
        }
        if (pins.mosi) |pad| {
            pad.apply(.{ .output_enable = true, .input_enable = same(pins.miso, pad) });
            pad.connect_peripheral_to_output(.{ .signal = mosi_out });
        }
        if (pins.miso) |pad| {
            if (!same(pins.mosi, pad)) pad.apply(.{ .input_enable = true });
            pad.connect_input_to_peripheral(.{ .signal = miso_in });
        }
    }

    /// Submit one transfer: `tx` shifted out while `rx` is filled. Equal
    /// totals give full duplex; one empty side gives a one-direction
    /// transfer (MOSI idles high while only receiving). Chunks of at most
    /// 64 bytes; each chunk needs a poll or status call to load the next.
    /// The slices stay borrowed until the terminal completion is polled.
    pub fn transfer(self: *Bus, tx: []const []const u8, rx: []const []u8) BusError!u64 {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        try self.enter();
        defer self.leave();
        try self.admit_transfer();
        return self.transfer_inner(tx, rx, try vectors.admitted_total(tx), try vectors.admitted_total(rx));
    }

    fn admit_transfer(self: *Bus) BusError!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        try self.machine.refuse_active_dma();
        self.record_locked();
        try self.machine.configure();
    }

    fn transfer_inner(self: *Bus, tx: []const []const u8, rx: []const []u8, tx_total: usize, rx_total: usize) BusError!u64 {
        var tx_cursor: @TypeOf(self.tx_cursor) = .{};
        while (!tx_cursor.prepare(tx, @min(tx_total, logic.fifo_bytes))) {}
        const expired = self.deadline_expired();
        const generation = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            _ = try self.machine.check_submit(tx_total, rx_total, expired);
            const generation = try self.machine.start(tx_total, rx_total);
            self.tx_cursor = tx_cursor;
            self.rx_cursor = .{};
            self.tx = if (tx_total == 0) &.{} else tx;
            self.rx = if (rx_total == 0) &.{} else rx;
            const clock = self.diagnostic.clock;
            const gate = self.diagnostic.clk_gate;
            self.diagnostic = .{ .clock = clock, .clk_gate = gate };
            self.load();
            break :blk generation;
        };
        self.finish_update();
        return generation;
    }

    /// Claim an AXI GDMA pair in place and route both directions to this bus.
    pub fn claim_dma(self: *Bus, pair: u3) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        if (self.entry_active) return error.Busy;
        try self.machine.configure();
        if (self.dma != .none) return error.Busy;
        self.dma = switch (pair) {
            0 => .{ .pair0 = .{} },
            1 => .{ .pair1 = .{} },
            2 => .{ .pair2 = .{} },
            else => return error.InvalidChannel,
        };
        errdefer self.dma = .none;
        const trigger: gdma.Trigger = switch (self.instance) {
            .spi2 => .spi2,
            .spi3 => .spi3,
        };
        switch (self.dma) {
            .none => unreachable,
            inline else => |*channels| try channels.claim(trigger),
        }
    }

    /// Submit one DMA transaction. Used buffers and descriptor prefixes
    /// must be disjoint and in DMA SRAM, and stay borrowed until poll returns
    /// the terminal result. A start that fails or outlasts the deadline once
    /// a channel is armed returns a generation that needs recovery, with no
    /// shift triggered.
    pub fn transfer_dma(self: *Bus, tx: []const u8, rx: []u8, output: []DMA_Descriptor, input: []DMA_Descriptor, timeout_us: u32, poll_limit: u32) BusError!u64 {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        try self.enter();
        defer self.leave();
        try self.machine.configure();
        if (self.dma == .none) return error.Unavailable;
        const start = try tick();
        try logic.validate_dma(
            .{ .address = @intFromPtr(tx.ptr), .bytes = tx.len },
            .{ .address = @intFromPtr(rx.ptr), .bytes = rx.len },
            @intFromPtr(output.ptr),
            output.len,
            @intFromPtr(input.ptr),
            input.len,
        );
        self.dma_budget = try Budget.init(start, timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us());
        const submission: DMA_Submission = .{
            .bus = self,
            .tx = tx,
            .rx = rx,
            .output = output,
            .input = input,
            .timeout_us = timeout_us,
            .poll_limit = poll_limit,
        };
        var next = self.machine;
        const generation = try next.start_dma(tx.len, rx.len, submission);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.machine = next;
            self.diagnostic = .{ .clock = self.diagnostic.clock, .clk_gate = self.diagnostic.clk_gate };
        }
        if (self.machine.phase == .fault) return generation;
        switch (self.instance) {
            inline else => |instance| {
                const r = regs(instance);
                r.SPI_DMA_INT_CLR.write_raw(logic.events.all);
                prepare_dma(r, self.machine.transmit, self.machine.receive);
                setup_begin(r, self.machine.total, self.machine.transmit, self.machine.receive);
                const updated = update(r);
                // Sampled outside the mask: a SYSTIMER read polls its latch.
                const expired = self.dma_budget.elapsed(tick() catch self.dma_budget.start +% self.dma_budget.ticks);
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                if (!updated or expired) {
                    if (!updated) self.diagnostic.update_timeouts +|= 1;
                    self.machine.dma_fault(.timeout, DMA_IO{ .bus = self });
                } else {
                    self.diagnostic.chunks = 1;
                    r.SPI_CMD.modify(.{ .SPI_USR = 1 });
                }
            },
        }
        return generation;
    }

    fn disable_dma_requests(self: *Bus) void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        switch (self.instance) {
            inline else => |instance| {
                const r = regs(instance);
                r.SPI_DMA_CONF.modify(.{ .SPI_DMA_RX_ENA = 0, .SPI_DMA_TX_ENA = 0 });
                self.diagnostic.dma_conf = r.SPI_DMA_CONF.raw;
            },
        }
    }

    /// Load the current chunk; the pinned caller completes UPDATE and
    /// triggers USR (spi_ll.h:343-355,388-403,493-501,995-1000).
    fn load(self: *Bus) void {
        const chunk = self.machine.chunk;
        const transmit = self.machine.transmit;
        const receive = self.machine.receive;
        var bytes: [logic.fifo_bytes]u8 = @splat(0xff);
        if (transmit) self.tx_cursor.copy(bytes[0..chunk]);
        var words: [logic.fifo_bytes / 4]u32 = undefined;
        logic.pack_words(bytes[0..chunk], &words);
        switch (self.instance) {
            inline else => |instance| {
                const r = regs(instance);
                r.SPI_DMA_INT_CLR.write_raw(logic.events.all);
                reset_cpu_fifos(r);
                write_words(r, &words);
                setup_begin(r, chunk, transmit, receive);
            },
        }
        self.pending_update = true;
        self.diagnostic.chunks +|= 1;
    }

    fn finish_update(self: *Bus) void {
        if (!self.pending_update) return;
        const updated = switch (self.instance) {
            inline else => |instance| update(regs(instance)),
        };
        const expired = self.deadline_expired();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (!self.pending_update) return;
        self.pending_update = false;
        if (!updated) {
            self.diagnostic.update_timeouts +|= 1;
            self.machine.failed_stop();
            return;
        }
        if (expired) {
            self.machine.failed_stop();
            return;
        }
        switch (self.instance) {
            inline else => |instance| regs(instance).SPI_CMD.modify(.{ .SPI_USR = 1 }),
        }
    }

    fn deadline_expired(self: *const Bus) bool {
        var check = (self.blocking_deadline orelse return false).*;
        return check.expired(tick() catch check.start +% check.ticks);
    }

    /// Record and acknowledge events and act on the result. Caller holds
    /// the critical section. TRANS_DONE stays latched while CMD.USR still
    /// reads 1, so a completion is never acknowledged before it counts.
    fn record_locked(self: *Bus) void {
        if (self.machine.dma) return;
        switch (self.instance) {
            inline else => |instance| {
                const r = regs(instance);
                const cmd = r.SPI_CMD.raw;
                const raw = r.SPI_DMA_INT_RAW.raw & cpu_events;
                const phase = self.machine.phase;
                const live = phase == .active or phase == .draining or phase == .stopping;
                if (!live) {
                    // Stale events are acknowledged without a result.
                    if (raw != 0) r.SPI_DMA_INT_CLR.write_raw(raw);
                    return;
                }
                const shifting = cmd & cmd_usr != 0;
                const consumed = if (shifting) raw & ~logic.events.trans_done else raw;
                self.diagnostic.raw |= raw;
                self.diagnostic.cmd = cmd;
                var next = self.machine;
                const step = next.reconcile(logic.Snapshot.decode(consumed, shifting));
                if (!self.rx_cursor.prepare(self.rx, step.drain)) return;
                if (step.action == .load and next.transmit and !self.tx_cursor.prepare(self.tx, next.chunk)) return;

                if (consumed != 0) r.SPI_DMA_INT_CLR.write_raw(consumed);
                if (step.drain != 0) {
                    var words: [logic.fifo_bytes / 4]u32 = undefined;
                    read_words(r, &words);
                    var bytes: [logic.fifo_bytes]u8 = undefined;
                    logic.unpack_words(&words, bytes[0..step.drain]);
                    self.rx_cursor.copy(bytes[0..step.drain]);
                }
                self.machine = next;
                if (step.action == .load) self.load();
            },
        }
    }

    /// Non-consuming snapshot; does not acknowledge or service hardware.
    pub fn diagnostics(self: *Bus) BusError!Diagnostics {
        guard.require_primary();
        _ = irq.current_level();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        var snapshot = self.diagnostic;
        switch (self.instance) {
            inline else => |instance| {
                if (!self.machine.dma and snapshot.raw == 0) snapshot.raw = regs(instance).SPI_DMA_INT_RAW.raw;
                snapshot.cmd = regs(instance).SPI_CMD.raw;
            },
        }
        snapshot.dma_tx = self.machine.dma_tx;
        snapshot.dma_rx = self.machine.dma_rx;
        if (self.machine.terminal) |completion| snapshot.completion = completion;
        return snapshot;
    }

    /// Record the controller, then complete a loaded chunk's UPDATE and
    /// trigger it outside the mask.
    fn service(self: *Bus) BusError!void {
        if (self.machine.dma) {
            if (self.machine.phase == .active) {
                const expired = self.dma_budget.expired(tick() catch self.dma_budget.start +% self.dma_budget.ticks);
                var next = self.machine;
                next.service_dma(expired, DMA_IO{ .bus = self });
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                self.machine = next;
            }
            return;
        }
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            self.record_locked();
        }
        self.finish_update();
    }

    pub fn status(self: *Bus) BusError!Phase {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        try self.enter();
        defer self.leave();
        return self.status_inner();
    }

    fn status_inner(self: *Bus) BusError!Phase {
        try self.service();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.machine.phase;
    }

    pub fn poll(self: *Bus) BusError!?Completion {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        try self.enter();
        defer self.leave();
        return self.poll_inner();
    }

    fn poll_inner(self: *Bus) BusError!?Completion {
        try self.service();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (self.machine.phase == .fault) return null;
        const completion = self.machine.poll();
        if (completion) |value| {
            self.diagnostic.completion = value;
            self.tx = &.{};
            self.rx = &.{};
        }
        return completion;
    }

    /// Request a stop. A shifting chunk is not cut: it completes and
    /// counts; no further chunk loads.
    pub fn cancel(self: *Bus) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        try self.enter();
        defer self.leave();
        return self.cancel_inner();
    }

    fn cancel_inner(self: *Bus) BusError!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        if (self.machine.dma and self.machine.phase == .active) return;
        self.machine.inhibit_load = true;
        defer self.machine.inhibit_load = false;
        // A chunk end or error may have latched since the last service.
        // Reconcile it before cancellation assigns an outcome.
        self.record_locked();
        try self.machine.cancel();
        if (self.pending_update) {
            // Loaded is not shifting: discard this chunk without counting it.
            self.pending_update = false;
            self.machine.chunk_open = false;
        }
        self.record_locked();
    }

    pub fn stop(self: *Bus, timeout_us: u32, poll_limit: u32) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        try self.enter();
        defer self.leave();
        return self.stop_inner(timeout_us, poll_limit);
    }

    fn stop_inner(self: *Bus, timeout_us: u32, poll_limit: u32) BusError!void {
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            if (self.machine.phase == .fault) return error.Failed;
        }
        var budget = Budget.init(tick() catch 0, timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us()) catch return error.InvalidDeadline;
        const dma_active = self.machine.dma and self.machine.phase == .active;
        try self.cancel_inner();
        while (true) {
            if (dma_active and budget.expired(tick() catch budget.start +% budget.ticks)) break;
            const phase = try self.status_inner();
            if (phase == .ready) {
                if (dma_active) return; // The service step saw completion within its own budget.
                const stop_now = tick() catch budget.start +% budget.ticks;
                if (budget.expired(stop_now)) return error.Failed;
                return;
            }
            if (phase == .fault) return error.Failed;
            if (dma_active) continue;
            const now = tick() catch budget.start +% budget.ticks;
            if (budget.expired(now)) break;
        }
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.machine.expire_stop(DMA_IO{ .bus = self });
        return error.Failed;
    }

    /// Exclusive controller reset and configuration again. Idle proof:
    /// CMD.USR reads 0 after the reset.
    pub fn recover(self: *Bus) BusError!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.Busy;
        try self.enter();
        defer self.leave();
        return self.recover_inner();
    }

    fn recover_inner(self: *Bus) BusError!void {
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            switch (self.machine.phase) {
                .active, .draining, .stopping => return error.Busy,
                .ready => if (self.machine.terminal != null) return error.Busy,
                .off, .fault => {},
            }
            try self.lease.check_reset();
            self.machine.hardware_fault();
            try self.lease.reset();
            set_clock(self.instance, .{ .source = 0, .hs_div = 0, .mst_div = logic.source_divider - 1 });
        }
        try self.apply(self.clock, self.config);
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const idle = switch (self.instance) {
                inline else => |instance| regs(instance).SPI_CMD.read().SPI_USR == 0,
            };
            if (!idle) {
                self.machine.hardware_fault();
                return error.Failed;
            }
        }
        var next = self.machine;
        if (next.dma) {
            try next.recover_dma(DMA_IO{ .bus = self });
        } else {
            try next.recover(true);
        }
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        try self.owned();
        self.machine = next;
    }

    /// Release the controller; idempotent. Pads stay with the caller.
    pub fn deinit(self: *Bus) BusError!void {
        guard.require_primary();
        _ = irq.current_level();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (owners[@backingInt(self.instance)] != self) return;
        if (self.entry_active) return error.Busy;
        try self.machine.configure();
        if (self.machine.chunk_open) return error.Busy;
        if (!try self.lease.readback()) return error.ReadbackFailed;
        switch (self.dma) {
            .none => {},
            inline else => |*channels| {
                try channels.tx.deinit();
                try channels.rx.deinit();
            },
        }
        self.dma = .none;
        try self.machine.deinit();
        switch (self.instance) {
            inline else => |instance| {
                regs(instance).SPI_DMA_INT_ENA.write_raw(0);
                regs(instance).SPI_DMA_INT_CLR.write_raw(logic.events.all);
            },
        }
        set_clock(self.instance, self.previous_clock);
        try self.lease.deinit();
        owners[@backingInt(self.instance)] = null;
    }

    /// Handle for `hal.drivers.SPI_Device`. Every alias drives this bus's
    /// machine.
    pub fn handle(self: *Bus) SPI {
        guard.require_primary();
        _ = irq.current_level();
        return .{ .bus = self };
    }

    /// Recover from fault and consume the faulted generation's terminal,
    /// which would otherwise keep the next submission `Busy`.
    fn recover_discarding(self: *Bus) BusError!void {
        try self.recover();
        _ = try self.poll();
    }

    /// Consume the terminal of a generation a blocking alias returned
    /// without polling, once an explicit `recover` has published it, so
    /// the next submission is not refused as `Busy`. Another caller's
    /// unread terminal is left alone.
    fn discard_abandoned(self: *Bus) BusError!void {
        const generation = self.abandoned orelse return;
        if (try self.status() != .ready) return;
        const pending = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            break :blk if (self.machine.terminal) |completion| completion.generation == generation else false;
        };
        if (pending) _ = try self.poll();
        self.abandoned = null;
    }

    fn blocking(self: *Bus, tx: []const []const u8, rx: []const []u8, bit_mode: BitMode, duplex: bool) Error!usize {
        if (irq.current_level() != 0) return error.IoError;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owners[@backingInt(self.instance)] == self)
                self.machine.refuse_active_dma() catch return error.IoError;
        }
        const tx_length = vectors.admitted_total(tx);
        const rx_length = vectors.admitted_total(rx);
        // Empty portable operations do not claim the bus.
        if ((tx_length catch 1) == 0 and (rx_length catch 1) == 0)
            return if (bit_mode == .single_two_wires) 0 else error.Unsupported;
        if ((self.status() catch return error.IoError) == .fault)
            self.recover() catch return error.IoError;
        self.discard_abandoned() catch return error.IoError;
        self.admit_transfer() catch return error.IoError;
        if (bit_mode != .single_two_wires) return error.Unsupported;
        const tx_total = tx_length catch return error.IoError;
        const rx_total = rx_length catch return error.IoError;
        if (duplex and tx_total != rx_total) return error.IoError;
        const length = @max(tx_total, rx_total);
        const chunks = std.math.divCeil(usize, length, logic.fifo_bytes) catch unreachable;
        const deadline = 2 * logic.wire_us(length, self.clock.hz) + 1000 + 20 * @as(u64, chunks);
        const timeout_us = std.math.cast(u32, deadline) orelse std.math.maxInt(u32);
        // About 400 polls per microsecond of deadline: the SYSTIMER
        // deadline, not the backstop, ends a live transfer.
        const polls = std.math.cast(u32, @as(u64, timeout_us) * 400) orelse std.math.maxInt(u32);
        var budget = Budget.init(tick() catch 0, timeout_us, polls, microzig.hal.systimer.ticks_per_us()) catch return error.IoError;
        self.blocking_deadline = &budget;
        defer self.blocking_deadline = null;
        const generation = blk: {
            self.enter() catch return error.IoError;
            defer self.leave();
            break :blk self.transfer_inner(tx, rx, tx_total, rx_total) catch |err| return switch (err) {
                error.StartExpired => error.Timeout,
                else => error.IoError,
            };
        };
        const completion = while (true) {
            const observed = self.poll() catch return error.IoError;
            const now = tick() catch budget.start +% budget.ticks;
            if (budget.expired(now)) {
                self.abandoned = generation;
                // One chunk may still shift.
                const chunk_us = std.math.cast(u32, 4 * logic.wire_us(logic.fifo_bytes, self.clock.hz) + 1000) orelse std.math.maxInt(u32);
                self.stop(chunk_us, polls) catch {
                    self.recover_discarding() catch {};
                    return error.Timeout;
                };
                _ = self.poll() catch null;
                return error.Timeout;
            }
            if (observed) |value| break value;
        };
        if (completion.generation != generation) return error.IoError;
        return switch (completion.outcome) {
            .done => if (completion.transferred == length) length else error.IoError,
            .timeout => error.Timeout,
            .stopped, .fifo_error, .dma_fault => error.IoError,
        };
    }
};

/// Portable handle: the blocking and vectored aliases of hal.spi.SPI that
/// drivers.zig `SPI_Device` calls. A failure to admit, a FIFO error or
/// mismatched duplex lengths map to `IoError`; a lane mode other than
/// `single_two_wires` returns `Unsupported`.
pub const SPI = struct {
    bus: *Bus,

    pub fn write_blocking(self: SPI, data: []const u8, bit_mode: BitMode) Error!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.IoError;
        _ = try self.bus.blocking(&.{data}, &.{}, bit_mode, false);
    }

    pub fn writev_blocking(self: SPI, chunks: []const []const u8, bit_mode: BitMode) Error!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.IoError;
        _ = try self.bus.blocking(chunks, &.{}, bit_mode, false);
    }

    pub fn read_blocking(self: SPI, dst: []u8, bit_mode: BitMode) Error!usize {
        guard.require_primary();
        if (irq.current_level() != 0) return error.IoError;
        return self.bus.blocking(&.{}, &.{dst}, bit_mode, false);
    }

    pub fn readv_blocking(self: SPI, chunks: []const []u8, bit_mode: BitMode) Error!usize {
        guard.require_primary();
        if (irq.current_level() != 0) return error.IoError;
        return self.bus.blocking(&.{}, chunks, bit_mode, false);
    }

    /// Full duplex; `src` and `dst` must have equal lengths.
    pub fn transceive_blocking(self: SPI, src: []const u8, dst: []u8) Error!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.IoError;
        return self.transceivev_blocking(&.{src}, &.{dst});
    }

    pub fn transceivev_blocking(self: SPI, src: []const []const u8, dst: []const []u8) Error!void {
        guard.require_primary();
        if (irq.current_level() != 0) return error.IoError;
        _ = try self.bus.blocking(src, dst, .single_two_wires, true);
    }
};
