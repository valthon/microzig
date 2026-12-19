//! Polled ESP32-P4 EMAC, TRM v1.0 chapter 57. Single foreground owner.
const std = @import("std");
const microzig = @import("microzig");
const Link = @import("link");
const cache = @import("cache.zig");
const clocks = @import("clocks/esp32_p4.zig");
const time = @import("time.zig");
const ring = @import("emac/ring.zig");
const mdio = @import("emac/mdio.zig");
const controller = @import("emac/controller.zig");
const phy = microzig.drivers.net.phy_c22;
const Phy = phy.Phy(Mdio, microzig.drivers.net.phy_ip101);
const checksum = microzig.drivers.net.frame_checksum;
const p = microzig.chip.peripherals;
const mac = p.EMAC_MAC;
const dma = p.EMAC_DMA;
const pins = microzig.board.ethernet;
const shared = @import("shared-registers");
const Mdio = mdio.Bus(Mdio_IO);
// One foreground owner for the single peripheral; deinit quiesces DMA first.
var owner: ?*Emac = null;

fn now_ms() u64 {
    return time.get_time_since_boot().to_us() / 1000;
}
fn fence() void {
    microzig.cpu.fence();
}

const Mdio_IO = struct {
    pub fn address(_: Mdio_IO) u32 {
        return mac.EMACGMIIADDR.raw;
    }
    pub fn set_address(_: Mdio_IO, value: u32) void {
        mac.EMACGMIIADDR.raw = value;
    }
    pub fn data(_: Mdio_IO) u16 {
        return mac.EMACMIIDATA.read().MII_DATA;
    }
    pub fn set_data(_: Mdio_IO, value: u16) void {
        mac.EMACMIIDATA.write(.{ .MII_DATA = value });
    }
    pub fn now_us(_: Mdio_IO) u64 {
        return time.get_time_since_boot().to_us();
    }
};

const Address_IO = struct {
    pub fn ready(_: Address_IO) bool {
        return dma.DMABUSMODE.read().SW_RST == 0 and p.P4_EMAC_AHB.DMAAHBSTATUS.read().AHB_ST == 0;
    }
    pub fn enable_rx(_: Address_IO) void {
        mac.GMACCONFIG.modify(.{ .RX = 1 });
        fence();
    }
    pub fn high(_: Address_IO, value: u16) void {
        mac.EMACADDR0HIGH.modify(.{ .ADDRESS0_HI = value });
    }
    pub fn low(_: Address_IO, value: u32) void {
        mac.EMACADDR0LOW = value;
        fence();
    }
    pub fn read_high(_: Address_IO) u16 {
        return mac.EMACADDR0HIGH.read().ADDRESS0_HI;
    }
    pub fn read_low(_: Address_IO) u32 {
        return mac.EMACADDR0LOW;
    }
};

pub const Emac = struct {
    machine: controller.Controller = .{},
    bus: Mdio = undefined,
    physical: Phy = undefined,
    mode: ?phy.Mode = null,
    pending_control: bool = false,
    pending_fault: bool = false,
    next_phy: u64 = 0,
    address: [6]u8 = undefined,
    full_duplex: bool = false,
    pause_enabled: bool = false,
    pause_asserted: bool = false,
    rx_index: usize = 0,
    batch: usize = 0,
    tx: ring.TxQueue = .{},
    counters: Stats = .{},
    rx_desc: [ring.rx_count]ring.Descriptor align(64) = undefined,
    tx_desc: [ring.tx_count]ring.Descriptor align(64) = undefined,
    rx_buffers: [ring.rx_count][ring.buffer_size]u8 align(64) = undefined,
    tx_buffers: [ring.tx_count][ring.buffer_size]u8 align(64) = undefined,

    pub const Stats = struct {
        rx_frames: u32 = 0,
        tx_frames: u32 = 0,
        rx_dropped: u32 = 0,
        tx_errors: u32 = 0,
        rx_missed: u32 = 0,
        rx_fifo_overflow: u32 = 0,
        rx_software_tcp: u32 = 0,
        tx_software_tcp: u32 = 0,
        rx_unavailable: u32 = 0,
        faults: u32 = 0,
        mdio_timeouts: u32 = 0,
        phy_failures: u32 = 0,
        reset_timeouts: u32 = 0,
        stop_timeouts: u32 = 0,
    };

    /// Keep this handle stationary until deinit. Clocks must remain unchanged
    /// while initialized. All methods run in the same foreground context.
    pub fn init(self: *Emac, address: [6]u8) !void {
        if (self.machine.phase != .off or owner != null) return error.AlreadyInitialized;
        if (address[0] & 1 != 0 or std.mem.allEqual(u8, &address, 0)) return error.InvalidMac;
        const csr = try mdio.divider((try clocks.read_frequencies()).sys);
        self.address = address;
        self.counters = .{};
        self.machine = .{};
        owner = self;
        clocks.enable(.emac);
        clocks.reset(.emac); // guarded per-bit pulse in the shared SDMMC/EMAC word
        configure_pins();
        configure_clocks();
        errdefer self.shutdown();
        pins.phy_reset_n.put(0);
        time.sleep_ms(10); // board schematic v1.5.2 PHY page: at least 10 ms
        pins.phy_reset_n.put(1);
        time.sleep_ms(10); // allow the PHY crystal and reset release to settle
        _ = self.begin_reset(now_ms());
        const deadline = now_ms() + 100;
        while (dma.DMABUSMODE.read().SW_RST != 0) {
            if (now_ms() >= deadline) return error.NoRefClock;
        }
        const ahb_deadline = now_ms() + 100;
        while (p.P4_EMAC_AHB.DMAAHBSTATUS.read().AHB_ST != 0) {
            if (now_ms() >= ahb_deadline) return error.DmaBusy;
        }
        self.bus = .{ .io = .{}, .csr = csr };
        try self.bus.write(pins.phy_address, 0, 1 << 15);
        self.physical = Phy.init(&self.bus, pins.phy_address, now_ms());
        self.mode = null;
        self.pending_control = false;
        self.pause_enabled = false;
        self.pause_asserted = false;
        self.next_phy = 0;
        self.machine.phase = .link_down;
        // Remove any dirty cached aliases left by startup or a previous owner.
        cache.writeback_invalidate(std.mem.asBytes(&self.rx_desc));
        cache.writeback_invalidate(std.mem.asBytes(&self.tx_desc));
    }

    pub fn deinit(self: *Emac) void {
        if (self.machine.phase == .off) return;
        self.stop();
        self.shutdown();
    }

    fn shutdown(self: *Emac) void {
        // Peripheral reset ends all DMA accesses even if stop timed out.
        clocks.reset(.emac);
        pins.phy_reset_n.put(0);
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        p.HP_SYS.GMAC_CTRL0.modify(.{ .SBD_FLOWCTRL = 0 });
        p.HP_SYS_CLKRST.PERI_CLK_CTRL00.modify(.{ .REG_EMAC_RMII_CLK_EN = 0, .REG_EMAC_RX_CLK_EN = 0 });
        p.HP_SYS_CLKRST.PERI_CLK_CTRL01.modify(.{ .REG_EMAC_TX_CLK_EN = 0 });
        p.LP_AON_CLKRST.LP_AONCLKRST_HP_CLK_CTRL.modify(.{ .LP_AONCLKRST_HP_PAD_EMAC_TXRX_CLK_EN = 0 });
        p.HP_SYS_CLKRST.SOC_CLK_CTRL1.modify(.{ .REG_EMAC_SYS_CLK_EN = 0 });
        self.machine.phase = .off;
        owner = null;
        self.pause_asserted = false;
    }

    pub fn stats(self: *const Emac) Stats {
        var result = self.counters;
        result.faults = self.machine.faults;
        result.reset_timeouts = self.machine.reset_timeouts;
        if (self.machine.phase != .off) result.mdio_timeouts = self.physical.mdio_errors;
        return result;
    }

    pub fn link(self: *Emac) Link {
        return .{ .ptr = self, .vtable = .{ .recv = struct {
            fn call(ctx: *anyopaque, bytes: []u8) anyerror!Link.RecvResponse {
                const self_: *Emac = @ptrCast(@alignCast(ctx));
                return self_.recv(bytes);
            }
        }.call, .send = struct {
            fn call(ctx: *anyopaque, bytes: []u8) Link.Error!void {
                const self_: *Emac = @ptrCast(@alignCast(ctx));
                return self_.send(bytes);
            }
        }.call } };
    }

    fn rx_descriptors(self: *Emac) []volatile ring.Descriptor {
        return @as([*]volatile ring.Descriptor, @ptrCast(@alignCast(cache.uncached_alias(std.mem.asBytes(&self.rx_desc)).ptr)))[0..ring.rx_count];
    }
    fn tx_descriptors(self: *Emac) []volatile ring.Descriptor {
        return @as([*]volatile ring.Descriptor, @ptrCast(@alignCast(cache.uncached_alias(std.mem.asBytes(&self.tx_desc)).ptr)))[0..ring.tx_count];
    }
    fn returned(desc: *volatile ring.Descriptor) bool {
        return ring.acquire(desc, fence);
    }
    fn hand_off(desc: *volatile ring.Descriptor, status: u32) void {
        ring.publish(desc, status, fence);
    }

    fn rebuild(self: *Emac) void {
        const rx = self.rx_descriptors();
        const tx = self.tx_descriptors();
        ring.construct(rx, @intFromPtr(&self.rx_desc), @intFromPtr(&self.rx_buffers), true);
        ring.construct(tx, @intFromPtr(&self.tx_desc), @intFromPtr(&self.tx_buffers), false);
        for (rx, &self.rx_buffers) |*d, *buffer| {
            cache.invalidate(buffer);
            hand_off(d, 0);
        }
        self.rx_index = 0;
        self.batch = 0;
        self.tx = .{};
    }

    pub fn begin_reset(_: *Emac, _: u64) u64 {
        dma.DMABUSMODE.modify(.{ .SW_RST = 1 });
        // Stop can take 500 ms. Start the reset budget after that wait.
        return now_ms();
    }
    pub fn reset_done(_: *Emac) bool {
        return dma.DMABUSMODE.read().SW_RST == 0 and p.P4_EMAC_AHB.DMAAHBSTATUS.read().AHB_ST == 0;
    }

    pub fn stop(self: *Emac) void {
        self.set_pause(false);
        dma.DMAOPERATION_MODE.modify(.{ .START_STOP_TRANSMISSION_COMMAND = 0 });
        const deadline = now_ms() + 500;
        while (dma.DMASTATUS.read().TRANS_PROC_STATE != 0) {
            if (now_ms() >= deadline) {
                self.counters.stop_timeouts +%= 1;
                break;
            }
        }
        mac.GMACCONFIG.modify(.{ .TX = 0, .RX = 0 });
        dma.DMAOPERATION_MODE.modify(.{ .START_STOP_RX = 0, .FLUSH_TX_FIFO = 1 });
        const flush_deadline = now_ms() + 100;
        while (dma.DMAOPERATION_MODE.read().FLUSH_TX_FIFO != 0) {
            if (now_ms() >= flush_deadline) {
                self.counters.stop_timeouts +%= 1;
                break;
            }
        }
    }

    pub fn start(self: *Emac, mode: phy.Mode) !void {
        // Called only after software reset and AHB idle, with TX and RX stopped.
        self.rebuild();
        self.full_duplex = mode.full_duplex;
        self.pause_enabled = mode.full_duplex and mode.pause;
        shared.guarded_modify(microzig.interrupt, &p.HP_SYS_CLKRST.PERI_CLK_CTRL01, .{
            .REG_EMAC_RX_CLK_DIV_NUM = @as(u8, if (mode.speed == .mbps_100) 1 else 19),
            .REG_EMAC_TX_CLK_DIV_NUM = @as(u8, if (mode.speed == .mbps_100) 1 else 19),
        });
        mac.GMACCONFIG.write(.{ .MII = 1, .FESPEED = @intFromBool(mode.speed == .mbps_100), .DUPLEX = @intFromBool(mode.full_duplex), .RXIPCOFFLOAD = 1 });
        mac.GMACFF.write(.{ .PAM = 1 });
        mac.GMACFC.write(.{ .TFCE = @intFromBool(self.pause_enabled), .RFCE = @intFromBool(self.pause_enabled), .PAUSE_TIME = 0x1648, .PLT = 1 });
        mac.EMACINTMASK.raw = 0xffffffff;
        dma.DMABUSMODE.write(.{ .ALT_DESC_SIZE = 1, .PROG_BURST_LEN = 32, .DMAADDRALIBEA = 1, .DMAMIXEDBURST = 1 });
        dma.DMAOPERATION_MODE.write(.{ .OPT_SECOND_FRAME = 1 }); // both thresholds 64, no store-and-forward
        dma.DMARXBASEADDR = @intFromPtr(&self.rx_desc);
        dma.DMATXBASEADDR = @intFromPtr(&self.tx_desc);
        dma.DMAIN_EN.raw = 0;
        dma.DMASTATUS.raw = 0x1e7ff; // W1C only the defined DMA event latches
        mac.GMACCONFIG.modify(.{ .TX = 1 });
        dma.DMAOPERATION_MODE.modify(.{ .START_STOP_TRANSMISSION_COMMAND = 1, .START_STOP_RX = 1 });
        // Publish the split address only after reset completion and RX enable,
        // on every link-up/recovery. IDF v6.1.1 emac_ll_set_addr writes HIGH
        // before LOW. CSR readback alone did not detect the req-015 failure.
        @import("emac/address.zig").activate(Address_IO{}, self.address) catch |err| {
            self.stop();
            return err;
        };
    }

    fn retire_tx(self: *Emac) void {
        const desc = self.tx_descriptors();
        while (self.tx.pending != 0 and returned(&desc[self.tx.tail])) {
            if (desc[self.tx.tail].status & (1 << 15) != 0) self.counters.tx_errors +%= 1;
            self.tx.retire();
        }
    }

    pub fn send(self: *Emac, bytes: []const u8) Link.Error!void {
        switch (self.machine.phase) {
            .off => return error.InternalError,
            .link_down => return error.LinkDown,
            .recovering => return error.OutOfMemory,
            .up => {},
        }
        if (bytes.len < 14 or bytes.len > ring.frame_max) return error.OutOfMemory;
        self.retire_tx();
        if (self.tx.pending == ring.tx_count) return error.OutOfMemory;
        const index = self.tx.head;
        const desc = &self.tx_descriptors()[index];
        if (!returned(desc)) return error.OutOfMemory;
        @memcpy(self.tx_buffers[index][0..bytes.len], bytes);
        cache.writeback(&self.tx_buffers[index]);
        desc.control = @intCast(bytes.len);
        hand_off(desc, ring.tx_flags); // CIC stays zero: lwIP generated every checksum
        self.tx.enqueue(now_ms());
        self.counters.tx_frames +%= 1;
        dma.DMASTATUS.raw = 1 << 2; // TU before poll demand
        dma.DMATXPOLLDEMAND = 0;
    }

    pub fn recv(self: *Emac, bytes: []u8) Link.Error!Link.RecvResponse {
        if (self.machine.phase == .off) return error.InternalError;
        if (self.pending_control) {
            self.machine.step(self, self.mode, self.pending_fault, now_ms());
            self.pending_control = false;
        }
        var result: Link.RecvResponse = .{ .next_packet_available = false };
        // A frame already held by this call wins over a simultaneous PHY change.
        if (self.machine.phase == .up) {
            if (dma.DMASTATUS.read().RECV_BUF_UNAVAIL != 0) {
                self.counters.rx_unavailable +%= 1;
                dma.DMASTATUS.raw = 1 << 7;
            }
            const missed = dma.DMAMISSEDFR.read(); // counters clear on read
            self.counters.rx_missed +%= missed.MISSED_FC;
            self.counters.rx_fifo_overflow +%= missed.OVERFLOW_FC;
            const descs = self.rx_descriptors();
            while (self.batch < 8) {
                const d = &descs[self.rx_index];
                if (!returned(d)) break;
                const index = self.rx_index;
                const length = ring.rx_length(d.status, bytes.len);
                const check = ring.checksum(d.status, d.extended);
                var accepted = false;
                if (length) |len| {
                    cache.invalidate(&self.rx_buffers[index]);
                    const frame = self.rx_buffers[index][0..len];
                    const verdict = checksum.check_rx(frame, switch (check) {
                        .good => .good,
                        .bad => .bad,
                        .unchecked => .unchecked,
                    });
                    self.counters.rx_software_tcp +%= @intFromBool(verdict.software_tcp);
                    if (verdict.accept) {
                        @memcpy(bytes[0..len], frame);
                        result.len = len;
                        self.counters.rx_frames +%= 1;
                        accepted = true;
                    }
                }
                if (!accepted) self.counters.rx_dropped +%= 1;
                cache.invalidate(&self.rx_buffers[index]);
                d.extended = 0;
                hand_off(d, 0);
                self.rx_index = ring.next(index, ring.rx_count);
                self.batch += 1;
                dma.DMASTATUS.raw = 1 << 7; // RU before RX poll demand
                dma.DMARXPOLLDEMAND = 0;
                if (accepted) break;
            }
            const pending = returned(&descs[self.rx_index]);
            var free: usize = 0;
            for (descs) |*d| {
                if (d.status & ring.own != 0) free += 1;
            }
            self.set_pause(ring.pause(self.pause_asserted, self.pause_enabled, free, pending));
            result.next_packet_available = pending and self.batch < 8;
            if (!result.next_packet_available.?) self.batch = 0;
        }
        const now = now_ms();
        if (now >= self.next_phy) {
            const previous = self.physical.state;
            self.mode = self.physical.step(now);
            if (previous != .failed and self.physical.state == .failed) self.counters.phy_failures +%= 1;
            self.next_phy = now + @as(u64, if (self.machine.phase == .up) 100 else 50);
        }
        var fault = false;
        if (self.machine.phase == .up) {
            self.retire_tx();
            // Event latches, not process-state zero: TX may be idle with no work.
            fault = dma.DMASTATUS.raw & ((1 << 1) | (1 << 3) | (1 << 5) | (1 << 8) | (1 << 13)) != 0 or self.tx.expired(now);
        }
        if (result.len != 0) {
            self.pending_control = true;
            self.pending_fault = fault;
            return result;
        }
        self.machine.step(self, self.mode, fault, now);
        result.link_state = if (self.machine.phase == .link_down) .down else .up;
        return result;
    }

    fn set_pause(self: *Emac, enabled: bool) void {
        shared.guarded_modify(microzig.interrupt, &p.HP_SYS.GMAC_CTRL0, .{ .SBD_FLOWCTRL = @intFromBool(enabled) });
        self.pause_asserted = enabled;
    }
};

fn configure_pins() void {
    inline for (.{ pins.ref_clk, pins.crs_dv, pins.rxd[0], pins.rxd[1] }) |pin| {
        pin.apply(.{ .input_enable = true });
        pin.set_function(pins.rmii_function);
    }
    inline for (.{ pins.tx_en, pins.txd[0], pins.txd[1] }) |pin| {
        pin.apply(.{ .output_enable = true });
        pin.set_function(pins.rmii_function);
    }
    pins.mdc.apply(.{ .output_enable = true });
    pins.mdc.connect_peripheral_to_output(.{ .signal = @fromBackingInt(108) });
    pins.mdio.apply(.{ .input_enable = true, .output_enable = true });
    pins.mdio.connect_input_to_peripheral(.{ .signal = @fromBackingInt(107) });
    pins.mdio.connect_peripheral_to_output(.{ .signal = @fromBackingInt(109), .output_enable_signal_controlled_by_peripheral = true });
    pins.phy_reset_n.put(0);
    pins.phy_reset_n.apply(.{ .output_enable = true });
}

fn configure_clocks() void {
    // TRM §57.5.1; IDF v6.1.1 esp32p4/emac_ll.h rmii_input.
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    p.HP_SYS.GMAC_CTRL0.modify(.{ .PHY_INTF_SEL = 4, .SBD_FLOWCTRL = 0 });
    p.HP_SYS_CLKRST.PERI_CLK_CTRL00.modify(.{
        .REG_PAD_EMAC_REF_CLK_EN = 0,
        .REG_EMAC_RMII_CLK_EN = 1,
        .REG_EMAC_RMII_CLK_SRC_SEL = 0,
        .REG_EMAC_RX_CLK_EN = 1,
        .REG_EMAC_RX_CLK_SRC_SEL = 0,
    });
    p.HP_SYS_CLKRST.PERI_CLK_CTRL01.modify(.{
        .REG_EMAC_RX_CLK_DIV_NUM = 1,
        .REG_EMAC_TX_CLK_EN = 1,
        .REG_EMAC_TX_CLK_SRC_SEL = 0,
        .REG_EMAC_TX_CLK_DIV_NUM = 1,
    });
    p.LP_AON_CLKRST.LP_AONCLKRST_HP_CLK_CTRL.modify(.{
        .LP_AONCLKRST_HP_PAD_EMAC_TX_CLK_EN = 0,
        .LP_AONCLKRST_HP_PAD_EMAC_RX_CLK_EN = 0,
        .LP_AONCLKRST_HP_PAD_EMAC_TXRX_CLK_EN = 1,
    });
}
