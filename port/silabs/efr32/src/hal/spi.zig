//! Foreground SPI host with GPIO selection and private polled LDMA.
const std = @import("std");
const mz = @import("microzig");
const hal = @import("../hal.zig");
const clocks = hal.clocks;
const eusart = @import("eusart_sequence.zig");
pub const eusart_lifecycle = eusart;
const ldma = @import("spi_ldma.zig");
const logic = @import("spi_logic.zig");
const DatagramDevice = mz.drivers.base.DatagramDevice;
const Pin = hal.gpio.Pin;
const p = mz.chip.peripherals;

pub const Instance = @import("uart_pins.zig").Instance;
pub const Mode = enum(u2) { mode0, mode1, mode2, mode3 };
pub const Config = struct {
    mode: Mode = .mode0,
    max_hz: u32,
    active_high: bool = false,
    setup_us: u32 = 0,
    hold_us: u32 = 0,
};
pub const Error = ldma.Error || error{ DeviceBusy, NotConnected, InvalidConfig, InvalidBuffers, ResetTimeout };

const cleanup_us = 1000;
var owner: ?*anyopaque = null;

pub fn resources(comptime instance: Instance, comptime sck: Pin, comptime mosi: Pin, comptime miso: Pin) []const hal.ownership.Resource {
    validate(instance, sck, mosi, miso);
    return &.{
        .{ .peripheral = switch (instance) {
            .usart0 => .USART0,
            .eusart0 => .EUSART0,
            .eusart1 => .EUSART1,
        } },
        .{ .pin = sck },
        .{ .pin = mosi },
        .{ .pin = miso },
        .{ .dma_channel = 0 },
        .{ .dma_channel = 1 },
    };
}

pub fn selection_resources(comptime cs: Pin) []const hal.ownership.Resource {
    cs.validate();
    return &.{.{ .pin = cs }};
}

fn validate(comptime instance: Instance, comptime sck: Pin, comptime mosi: Pin, comptime miso: Pin) void {
    @import("uart_pins.zig").validate(instance, mosi, miso);
    sck.validate();
    // EFR32MG24 Data Sheet Table 6.7.
    if (instance == .eusart0 and (sck.port == .c or sck.port == .d)) @compileError("EUSART0 SCLK requires port A or B");
    if (std.meta.eql(sck, mosi) or std.meta.eql(sck, miso)) @compileError("SPI needs distinct bus pins");
}

/// Keep the bus and its devices stationary. Own both LDMA channels in the
/// application claims. A zero DMA ceiling selects polling for all transfers.
/// If reset times out during init, keep the bus alive for a connect or deinit retry.
pub fn Host(comptime instance: Instance, comptime sck: Pin, comptime mosi: Pin, comptime miso: Pin) type {
    validate(instance, sck, mosi, miso);
    const legacy = instance == .usart0;
    const gate = @field(clocks.Gate, @tagName(instance));
    const reg = switch (instance) {
        .usart0 => p.USART0,
        .eusart0 => p.EUSART0,
        .eusart1 => p.EUSART1,
    };
    const route = switch (instance) {
        .usart0 => &p.GPIO.USARTROUTE[0],
        .eusart0 => &p.GPIO.EUSARTROUTE[0],
        .eusart1 => &p.GPIO.EUSARTROUTE[1],
    };
    const sck_route = if (legacy) &route.CLKROUTE else &route.SCLKROUTE;
    const sck_enable = if (legacy) "CLKPEN" else "SCLKPEN";
    const faults: []const []const u8 = &.{ "RXOF", "RXUF", "TXOF", "TXUF" };
    const dma: ldma.Registers = .{};
    const request = @field(ldma.Request, @tagName(instance));

    return struct {
        const Bus = @This();

        selected: ?*anyopaque = null,
        healthy: bool = false,
        dma_ceiling_hz: u32 = 0,
        dma_allowed: bool = false,
        actual_hz: u32 = 0,
        dma_bytes: usize = 0,
        tx_buf: [256]u8 = undefined,
        rx_buf: [256]u8 = undefined,

        pub fn init(self: *Bus, dma_ceiling_hz: u32) Error!void {
            if (owner != null) return error.DeviceBusy;
            if (!in_sram(&self.tx_buf) or !in_sram(&self.rx_buf)) return error.InvalidBuffers;
            owner = self;
            self.* = .{ .dma_ceiling_hz = dma_ceiling_hz };
            clocks.enable(gate);
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{}));
            ldma.init();
            // An unhealthy owner can still deinit or retry on connect.
            try self.reset(clocks.cpu_deadline(cleanup_us));
        }

        fn configure_pins() void {
            if (instance == .eusart0) clocks.select_kernel_clock(gate);
            set_route(sck_route, sck);
            set_route(&route.TXROUTE, mosi);
            set_route(&route.RXROUTE, miso);
            mosi.output(true);
            miso.input();
            sck.output(false);
        }

        pub fn deinit(self: *Bus) Error!void {
            if (owner != @as(*anyopaque, self)) return error.NotConnected;
            try logic.admit_teardown(self.selected != null);
            cut_clock();
            try self.reset(clocks.cpu_deadline(cleanup_us));
            route.ROUTEEN.write(hal.register_value(&route.ROUTEEN, .{}));
            sck.disable();
            mosi.disable();
            miso.disable();
            clocks.disable(gate);
            owner = null;
        }

        fn set_route(reg_route: anytype, comptime pin: Pin) void {
            reg_route.write(hal.register_value(reg_route, .{ .PORT = @backingInt(pin.port), .PIN = pin.index }));
        }

        fn cut_clock() void {
            hal.write_alias_bits(&route.ROUTEEN, .clear, &.{sck_enable});
        }

        fn reset(self: *Bus, limit: clocks.Deadline) error{ResetTimeout}!void {
            errdefer self.healthy = false;
            if (legacy) {
                if (@backingInt(reg.EN.read().EN) != 0) {
                    if (limit.expired()) return error.ResetTimeout;
                    reg.CMD.write(hal.register_value(&reg.CMD, .{ .TXDIS = 1, .RXDIS = 1 }));
                    if (!clocks.wait_bits(&reg.STATUS, &.{ "TXENS", "RXENS" }, false, limit)) return error.ResetTimeout;
                    reg.CMD.write(hal.register_value(&reg.CMD, .{ .CLEARTX = 1, .CLEARRX = 1 }));
                    reg.EN.write(hal.register_value(&reg.EN, .{}));
                }
            } else eusart.reset(reg, limit) catch return error.ResetTimeout;
            self.healthy = true;
        }

        fn configure(divider: u20, mode: Mode, limit: clocks.Deadline) Error!void {
            const polarity: u1 = @intFromBool(@backingInt(mode) >= 2);
            const phase: u1 = @truncate(@backingInt(mode));
            if (limit.expired()) return error.Timeout;
            sck.put(polarity != 0);
            reg.IEN.write(hal.register_value(&reg.IEN, .{}));
            if (legacy) {
                // RM §§20.3.3, 20.5 and Errata §2.11: no hardware CS hold.
                reg.EN.write(hal.register_value(&reg.EN, .{ .EN = 1 }));
                reg.CTRL.write(hal.register_value(&reg.CTRL, .{ .SYNC = 1, .MSBF = 1, .CLKPOL = polarity, .CLKPHA = phase }));
                reg.CTRLX.write(hal.register_value(&reg.CTRLX, .{}));
                reg.TIMING.write(hal.register_value(&reg.TIMING, .{}));
                reg.FRAME.write(hal.register_value(&reg.FRAME, .{ .DATABITS = .EIGHT }));
                reg.CLKDIV.write(hal.register_value(&reg.CLKDIV, .{ .DIV = divider }));
                reg.CMD.write(hal.register_value(&reg.CMD, .{ .MASTEREN = 1, .TXEN = 1, .RXEN = 1 }));
                if (!clocks.wait_bits(&reg.STATUS, &.{ "TXENS", "RXENS" }, true, limit)) return error.Timeout;
            } else {
                reg.CFG0.write(hal.register_value(&reg.CFG0, .{ .SYNC = 1, .MSBF = 1 }));
                reg.CFG1.write(hal.register_value(&reg.CFG1, .{ .RXFIW = .ONEFRAME, .TXFIW = .ONEFRAME }));
                reg.CFG2.write(hal.register_value(&reg.CFG2, .{ .MASTER = 1, .SDIV = @as(u8, @intCast(divider)), .CLKPOL = polarity, .CLKPHA = phase }));
                reg.FRAMECFG.write(hal.register_value(&reg.FRAMECFG, .{ .DATABITS = .EIGHT, .STOPBITS = .ONE }));
                try eusart.enable(reg, 0, limit);
            }
            hal.write_alias_bits(&reg.IF, .clear, faults ++ &[_][]const u8{"TXC"});
            hal.write_alias_bits(&route.ROUTEEN, .set, &.{ sck_enable, "TXPEN", "RXPEN" });
        }

        const Serial = struct {
            pub fn fault(_: Serial) bool {
                return @as(u32, @bitCast(reg.IF.read())) & hal.field_mask(&reg.IF, faults) != 0;
            }

            fn ready(comptime event: []const u8, limit: clocks.Deadline) Error!void {
                const mask = hal.field_mask(&reg.STATUS, &.{event});
                for (0..@max(limit.budget, 1)) |_| {
                    const status = @as(u32, @bitCast(reg.STATUS.read()));
                    const flags = @as(u32, @bitCast(reg.IF.read()));
                    if (flags & hal.field_mask(&reg.IF, faults) != 0) return error.FifoFault;
                    if (status & mask != 0) return;
                    if (limit.expired()) break;
                }
                return error.Timeout;
            }

            fn send(byte: u8) void {
                reg.TXDATA.write(hal.register_value(&reg.TXDATA, .{ .TXDATA = byte }));
            }

            fn receive() u8 {
                return @truncate(@backingInt(reg.RXDATA.read().RXDATA));
            }

            fn exchange(byte: u8, limit: clocks.Deadline) Error!u8 {
                try ready(if (legacy) "TXBL" else "TXFL", limit);
                if (limit.expired()) return error.Timeout;
                send(byte);
                try ready(if (legacy) "RXDATAV" else "RXFL", limit);
                return receive();
            }
        };

        fn stage(self: *Bus, len: usize, limit: clocks.Deadline) Error!void {
            const desc = self.descriptors(len);
            try ldma.prepare(dma, ldma.pair, &desc, limit);
            try ldma.admit_pair(dma, limit);
            try ldma.wait(dma, Serial{}, ldma.pair, limit);
            try Serial.ready("TXC", limit);
        }

        fn descriptors(self: *Bus, len: usize) [2]ldma.Descriptor {
            const count: u11 = @intCast(len - 1);
            return .{
                .{ .src = @intFromPtr(&reg.RXDATA), .dst = @intFromPtr(&self.rx_buf), .count = count, .request = request },
                .{ .src = @intFromPtr(&self.tx_buf), .dst = @intFromPtr(&reg.TXDATA), .count = count, .request = request, .tx = true },
            };
        }

        pub fn Device(comptime cs: Pin) type {
            cs.validate();
            if (std.meta.eql(cs, sck) or std.meta.eql(cs, miso) or std.meta.eql(cs, mosi))
                @compileError("SPI chip select must be distinct from the bus pins");

            return struct {
                const Self = @This();

                bus: *Bus,
                config: Config,
                divider: u20,
                actual_hz: u32,
                dma_allowed: bool,
                setup: u32,
                hold: u32,
                asserted: bool = false,

                pub fn init(bus: *Bus, config: Config) Error!Self {
                    if (owner != @as(*anyopaque, bus)) return error.NotConnected;
                    try logic.admit_teardown(bus.selected != null);
                    const kernel = clocks.kernel_clock(gate);
                    const rate = logic.divider(legacy, kernel.source_hz, kernel.divisor, kernel.tolerance.high_ppm, config.max_hz) orelse
                        return error.InvalidConfig;
                    const setup = clocks.minimum_cpu_cycles(config.setup_us) orelse return error.InvalidConfig;
                    const hold = clocks.minimum_cpu_cycles(config.hold_us) orelse return error.InvalidConfig;
                    cs.output(!config.active_high);
                    return .{
                        .bus = bus,
                        .config = config,
                        .divider = rate.register,
                        .actual_hz = rate.nominal,
                        .dma_allowed = rate.worst <= bus.dma_ceiling_hz,
                        .setup = setup,
                        .hold = hold,
                    };
                }

                pub fn connect(self: *Self, limit: clocks.Deadline) Error!void {
                    const bus = self.bus;
                    if (owner != @as(*anyopaque, bus)) return error.NotConnected;
                    try logic.admit_connection(bus.selected != null, limit);
                    cs.output(!self.config.active_high);
                    cut_clock();
                    try bus.reset(clocks.cpu_deadline(cleanup_us));
                    Bus.configure_pins();
                    errdefer self.fail(cleanup_us);
                    try configure(self.divider, self.config.mode, limit);
                    if (limit.expired()) return error.Timeout;
                    cs.put(self.config.active_high);
                    self.asserted = true;
                    if (!pause(self.setup, limit) or limit.expired()) return error.Timeout;
                    bus.actual_hz = self.actual_hz;
                    bus.dma_allowed = self.dma_allowed;
                    bus.selected = self;
                }

                pub fn disconnect(self: *Self) void {
                    logic.disconnect(Recovery{ .device = self });
                }

                fn release_select(self: *Self) void {
                    if (!self.asserted) return;
                    _ = pause(self.hold, null);
                    cs.put(!self.config.active_high);
                    self.asserted = false;
                }

                fn fail(self: *Self, reset_us: u32) void {
                    cut_clock();
                    // A late DMA fault cannot replace the transfer's first error.
                    ldma.stop(dma, ldma.pair, clocks.cpu_deadline(cleanup_us)) catch {};
                    self.release_select();
                    // reset records whether the bus can be reused.
                    self.bus.reset(clocks.cpu_deadline(reset_us)) catch {};
                }

                const Recovery = struct {
                    device: *Self,

                    pub fn release_select(self: @This()) void {
                        self.device.release_select();
                    }

                    pub fn is_selected(self: @This()) bool {
                        return self.device.bus.selected == @as(*anyopaque, self.device);
                    }

                    pub fn end_selection(self: @This()) void {
                        self.device.bus.selected = null;
                    }
                };

                pub fn writev(self: *Self, chunks: []const []const u8, limit: clocks.Deadline) Error!void {
                    _ = try self.transfer(.write, chunks, &.{}, limit);
                }

                pub fn readv(self: *Self, chunks: []const []u8, limit: clocks.Deadline) Error!usize {
                    return self.transfer(.read, &.{}, chunks, limit);
                }

                pub fn writev_then_readv(self: *Self, writes: []const []const u8, reads: []const []u8, limit: clocks.Deadline) Error!void {
                    _ = try self.transfer(.combined, writes, reads, limit);
                }

                pub fn transceivev(self: *Self, writes: []const []const u8, reads: []const []u8, limit: clocks.Deadline) Error!void {
                    _ = try self.transfer(.duplex, writes, reads, limit);
                }

                fn transfer(self: *Self, kind: logic.Kind, writes: []const []const u8, reads: []const []u8, limit: clocks.Deadline) Error!usize {
                    const bus = self.bus;
                    if (bus.selected != @as(*anyopaque, self) or !self.asserted) return error.NotConnected;
                    errdefer self.fail(cleanup_us);
                    const plan = logic.plan(kind, writes, reads) orelse return error.InvalidBuffers;
                    bus.dma_bytes = 0;
                    if (plan.total == 0) return 0;
                    try self.shift(plan, writes, reads, limit);
                    return plan.total - plan.skip;
                }

                fn shift(self: *Self, plan: logic.Plan, writes: []const []const u8, reads: []const []u8, limit: clocks.Deadline) Error!void {
                    const bus = self.bus;
                    var output = logic.Cursor([]const u8){ .chunks = writes };
                    var input = logic.Cursor([]u8){ .chunks = reads };
                    var remaining = plan.total;
                    var skip = plan.skip;
                    const use_dma = remaining > 16 and bus.dma_allowed;
                    while (remaining != 0) {
                        if (limit.expired()) return error.Timeout;
                        if ((Serial{}).fault()) return error.FifoFault;
                        hal.write_alias_bits(&reg.IF, .clear, &.{"TXC"});
                        if (use_dma) {
                            const len = @min(remaining, bus.tx_buf.len);
                            for (bus.tx_buf[0..len]) |*byte| byte.* = if (output.next()) |src| src.* else 0xff;
                            try bus.stage(len, limit);
                            if ((Serial{}).fault()) return error.FifoFault;
                            try ldma.stop(dma, ldma.pair, clocks.cpu_deadline(cleanup_us));
                            if ((Serial{}).fault()) return error.FifoFault;
                            bus.dma_bytes += len;
                            for (bus.rx_buf[0..len]) |byte| {
                                if (skip != 0) {
                                    skip -= 1;
                                } else if (input.next()) |dst| dst.* = byte;
                            }
                            remaining -= len;
                        } else {
                            const byte = try Serial.exchange(if (output.next()) |src| src.* else 0xff, limit);
                            if (skip != 0) {
                                skip -= 1;
                            } else if (input.next()) |dst| dst.* = byte;
                            remaining -= 1;
                        }
                    }
                    if (!use_dma) try Serial.ready("TXC", limit);
                }

                pub const Adapter = Binding(Self);

                /// Board diagnostics: a byte that arrived while REQDIS held the
                /// RX channel must not reach the next transfer. REQPEND reads zero
                /// for a held request. Needs a selected SFDP device positioned at
                /// the first signature byte. Stops both channels on every exit.
                pub fn check_stale_request(self: *Self, limit: clocks.Deadline) Error!bool {
                    if (self.bus.selected != @as(*anyopaque, self) or !self.asserted) return error.NotConnected;
                    const bus = self.bus;
                    const desc = bus.descriptors(1);
                    const rx_ready = if (legacy) "RXDATAV" else "RXFL";
                    var passed = false;
                    defer if (!passed) self.fail(cleanup_us);
                    try ldma.prepare(dma, ldma.rx, desc[0..1], limit);
                    try Serial.ready(if (legacy) "TXBL" else "TXFL", limit);
                    if (limit.expired()) return error.Timeout;
                    hal.write_alias_bits(&reg.IF, .clear, &.{"TXC"});
                    Serial.send(0xff);
                    try Serial.ready(rx_ready, limit);
                    try ldma.stop(dma, ldma.rx, clocks.cpu_deadline(cleanup_us));
                    const first = Serial.receive();
                    if (first != 'S' or clocks.wait_bits(&reg.STATUS, &.{rx_ready}, true, clocks.cpu_deadline(0))) return false;

                    bus.rx_buf[0] = 0xa7;
                    bus.tx_buf[0] = 0xff;
                    try ldma.prepare(dma, ldma.pair, &desc, limit);
                    if (limit.expired()) return error.Timeout;
                    dma.admit(ldma.rx);
                    if (!pause(clocks.minimum_cpu_cycles(10).?, limit)) return error.Timeout;
                    dma.barrier();
                    const flags = dma.flags();
                    if (flags.fault) return error.DmaFault;
                    if ((Serial{}).fault()) return error.FifoFault;
                    const untouched = bus.rx_buf[0] == 0xa7 and flags.done & ldma.rx == 0 and
                        @backingInt(p.LDMA.CH[0].CTRL.read().XFERCNT) == desc[0].count;
                    if (!untouched) return false;
                    hal.write_alias_bits(&reg.IF, .clear, &.{"TXC"});
                    if (limit.expired()) return error.Timeout;
                    dma.admit(ldma.tx);
                    try ldma.wait(dma, Serial{}, ldma.pair, limit);
                    try Serial.ready("TXC", limit);
                    try ldma.stop(dma, ldma.pair, clocks.cpu_deadline(cleanup_us));
                    if (bus.rx_buf[0] != 'F') return false;
                    if ((Serial{}).fault()) return error.FifoFault;
                    passed = true;
                    return true;
                }

                /// Board diagnostic that fills the transmitter and then expires
                /// with bytes still queued. A zero `reset_us` also makes the
                /// first recovery attempt run out of time.
                pub fn inject_shift_timeout(self: *Self, reset_us: u32, limit: clocks.Deadline) Error!void {
                    if (self.bus.selected != @as(*anyopaque, self) or !self.asserted) return error.NotConnected;
                    errdefer self.fail(reset_us);
                    for (0..if (legacy) 2 else eusart.fifo_depth) |_| {
                        try Serial.ready(if (legacy) "TXBL" else "TXFL", limit);
                        if (limit.expired()) break;
                        Serial.send(0xa5);
                    }
                    return error.Timeout;
                }
            };
        }
    };
}

/// Wait at least `budget` CPU cycles. False if the operation expires first.
/// Each pass takes more than one cycle, so the count alone covers the wait
/// after a debugger has stopped the cycle counter.
fn pause(budget: u32, operation: ?clocks.Deadline) bool {
    const limit = clocks.Deadline{ .start = clocks.cycles(), .budget = budget };
    for (0..budget) |_| {
        if (limit.expired()) break;
        if (operation) |end| {
            if (end.expired()) return false;
        }
    }
    return true;
}

fn Binding(comptime Device: type) type {
    return struct {
        const Self = @This();
        device: ?*Device,
        budget: u32,

        pub fn init(device: *Device, timeout_us: u32) error{ InvalidConfig, DeviceBusy }!Self {
            if (owner != @as(*anyopaque, device.bus)) return error.InvalidConfig;
            try logic.admit_teardown(device.bus.selected != null);
            return .{
                .device = device,
                .budget = clocks.cycle_budget_at_rate(timeout_us, clocks.rates.cpu) orelse return error.InvalidConfig,
            };
        }

        pub fn retire(self: *Self) error{DeviceBusy}!void {
            if (self.device) |device| try logic.admit_teardown(device.bus.selected != null);
            self.device = null;
        }

        pub fn datagram_device(self: *Self) DatagramDevice {
            return .{ .ptr = self, .vtable = &.{
                .connect_fn = connect,
                .disconnect_fn = disconnect,
                .writev_fn = writev,
                .readv_fn = readv,
                .writev_then_readv_fn = combined,
                .transceivev_fn = duplex,
            } };
        }

        fn deadline(self: *const Self) clocks.Deadline {
            return .{ .start = clocks.cycles(), .budget = self.budget };
        }

        fn connect(ptr: *anyopaque) DatagramDevice.ConnectError!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const device = self.device orelse return error.IoError;
            device.connect(self.deadline()) catch |err| return switch (err) {
                error.DeviceBusy => error.DeviceBusy,
                error.Timeout => error.Timeout,
                else => error.IoError,
            };
        }

        fn disconnect(ptr: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            if (self.device) |device| device.disconnect();
        }

        fn io_error(err: Error) error{ IoError, Timeout, NotConnected } {
            return switch (err) {
                error.NotConnected => error.NotConnected,
                error.Timeout => error.Timeout,
                else => error.IoError,
            };
        }

        fn writev(ptr: *anyopaque, writes: []const []const u8) DatagramDevice.WriteError!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const device = self.device orelse return error.NotConnected;
            device.writev(writes, self.deadline()) catch |err| return io_error(err);
        }

        fn readv(ptr: *anyopaque, reads: []const []u8) DatagramDevice.ReadError!usize {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const device = self.device orelse return error.NotConnected;
            return device.readv(reads, self.deadline()) catch |err| return io_error(err);
        }

        fn combined(ptr: *anyopaque, writes: []const []const u8, reads: []const []u8) (DatagramDevice.ReadError || DatagramDevice.WriteError)!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const device = self.device orelse return error.NotConnected;
            device.writev_then_readv(writes, reads, self.deadline()) catch |err| return io_error(err);
        }

        fn duplex(ptr: *anyopaque, writes: []const []const u8, reads: []const []u8) (DatagramDevice.ReadError || DatagramDevice.WriteError)!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const device = self.device orelse return error.NotConnected;
            device.transceivev(writes, reads, self.deadline()) catch |err| return io_error(err);
        }
    };
}

/// Exercise the SPI DMA engine in an image that owns channels 0 and 1.
/// Source and destination must be disjoint SRAM slices.
pub fn check_dma_copy(comptime T: type, src: []const T, dst: []T, limit: clocks.Deadline) Error!void {
    if (T != u8 and T != u32) @compileError("DMA copy checks use bytes or aligned words");
    if (owner != null) return error.DeviceBusy;
    if (src.len == 0 or src.len > 2048 or src.len != dst.len) return error.InvalidBuffers;
    const from = std.mem.sliceAsBytes(src);
    const to = std.mem.sliceAsBytes(dst);
    if (!in_sram(from) or !in_sram(to) or logic.overlap(from, to)) return error.InvalidBuffers;
    const Check = struct {
        pub fn fault(_: @This()) bool {
            return false;
        }
    };
    ldma.init();
    const dma: ldma.Registers = .{};
    const result = blk: {
        ldma.prepare(dma, ldma.rx, &.{.{
            .src = @intFromPtr(src.ptr),
            .dst = @intFromPtr(dst.ptr),
            .count = @intCast(src.len - 1),
            .word = T == u32,
        }}, limit) catch |err| break :blk err;
        if (limit.expired()) break :blk error.Timeout;
        dma.software_request();
        break :blk ldma.wait(dma, Check{}, ldma.rx, limit);
    };
    const stopped = ldma.stop(dma, ldma.rx, clocks.cpu_deadline(cleanup_us));
    try result;
    try stopped;
}

fn in_sram(bytes: []const u8) bool {
    // Main SRAM on EFR32MG24B220 (RM Fig. 3.1, DS §1).
    const first = 0x2000_0000;
    const end = 0x2004_0000;
    const address = @intFromPtr(bytes.ptr);
    return address >= first and address < end and bytes.len <= end - address;
}
