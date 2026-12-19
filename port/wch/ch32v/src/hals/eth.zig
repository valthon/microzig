// Polled CH32V307 MAC and internal 10BASE-T PHY.
const std = @import("std");
const microzig = @import("microzig");
const Link = @import("link");
const clocks = @import("clocks.zig");
const PolledClock = @import("time.zig").PolledClock;
const frame_checksum = microzig.drivers.net.frame_checksum;
const checksum = @import("eth/checksum.zig");
const pllmul = @import("pllmul.zig");
const ring = @import("eth/ring.zig");
const phy = @import("eth/link_machine.zig");

const peripherals = microzig.chip.peripherals;
const mac = peripherals.ETHERNET_MAC;
const dma = peripherals.ETHERNET_DMA;
const mmc = peripherals.ETHERNET_MMC;
const rcc = peripherals.RCC;
const rcc_gate = @import("rcc_gate.zig");
const extend = @import("extend.zig");
const signature = peripherals.DEVICE_SIGNATURE;

const rx_count = 4;
const tx_count = 2;
const tx_buffer_size = std.mem.alignForward(usize, ring.frame_max, @alignOf(u32));
const reset_ms = 100;
// One frame on a busy half-duplex link: 16 attempts with up to 7151 slots
// of back-off is 0.37 s at 10 Mbit/s (IEEE 802.3 clause 4.2.3.2.5), plus
// the attempts themselves and deferral.
const stop_ms = 500;
const cooldown_ms = 500;
const recovery_grace_ms = 250;
// RM §27.1.8.1.4 gives the system clock divided by 42 for management. Allow 2 ms for an SMI transaction.
const smi_ms = 2;

const DMA_Status = @TypeOf(dma.DMASR).underlying_type;
const fatal_flags: u32 = @bitCast(DMA_Status{ .RPSS = 1, .TPSS = 1, .FBES = 1, .TUS = 1, .TJTS = 1 });
const dma_events: u32 = @bitCast(DMA_Status{
    .TS = 1,
    .TPSS = 1,
    .TBUS = 1,
    .TJTS = 1,
    .ROS = 1,
    .TUS = 1,
    .RS = 1,
    .RBUS = 1,
    .RPSS = 1,
    .PWTS = 1,
    .ETS = 1,
    .FBES = 1,
    .ERS = 1,
    .AIS = 1,
    .NIS = 1,
});

const MdioRegister = enum(u5) { control = 0, status = 1, partner = 5, mdix = 0x1e };
const bmcr_reset: u16 = 1 << 15;
const bmcr_negotiate: u16 = (1 << 12) | (1 << 9) | (1 << 8);

pub fn chip_id() u32 {
    return signature.CHIPID.read().VALUE;
}

pub fn factory_mac() [6]u8 {
    const low = signature.UNIID1.read().VALUE;
    const high = signature.UNIID2.read().VALUE;
    return .{
        @truncate(high >> 8), @truncate(high),     @truncate(low >> 24),
        @truncate(low >> 16), @truncate(low >> 8), @truncate(low),
    };
}

pub const Ethernet = struct {
    phase: Phase = .off,
    step: Step = .idle,
    clock: PolledClock = undefined,
    address: [6]u8 = undefined,
    revision: u4 = 0,
    counters: Stats = .{},
    machine: phy.Machine = .{},
    sample: phy.Sample = .{},
    pending_up: phy.LinkUp = undefined,
    selected_polarity: ?phy.Polarity = null,
    random: u32 = 1,
    full_duplex: bool = false,
    filter_open: bool = false,
    next_polarity: u64 = 0,
    next_sample: u64 = 0,
    judge_link_at: u64 = 0,
    deadline: u64 = 0,
    mdio_deadline: u64 = 0,
    original_mdix: u16 = 0,
    phy_change: PhyChange = .swap_pair,
    restart_negotiation: bool = false,
    rx_pending: bool = false,

    rx: ring.RxCursor(rx_count) = .{},
    tx: ring.TxQueue(tx_count) = .{},
    // RM §27.1.8.4.4 and §27.1.8.4.5 require 16-byte alignment.
    rx_desc: [rx_count]ring.Descriptor align(16) = undefined,
    tx_desc: [tx_count]ring.Descriptor align(16) = undefined,
    rx_buffers: [rx_count][ring.rx_buffer_size]u8 align(4) = undefined,
    tx_buffers: [tx_count][tx_buffer_size]u8 align(4) = undefined,

    const Phase = enum { off, negotiating, up, cooldown, recovering };
    const Step = enum {
        idle,
        stop,
        cooldown_wait,
        negotiate_dma_reset,
        recover_dma_reset,
        recover_dma_retry,
        phy_reset,
        phy_reset_check,
        status,
        partner,
        change_read,
        change_write,
        restart_first,
        restart_last,
        bring_up,
        reverse_read,
        reverse_write,
        restore_pairs,
    };
    const PhyChange = union(enum) { swap_pair, polarity: phy.Polarity, flip_polarity };

    pub const Stats = struct {
        rx_frames: u32 = 0,
        tx_frames: u32 = 0,
        rx_dropped: u32 = 0,
        tx_errors: u32 = 0,
        rx_missed: u32 = 0,
        rx_fifo_overflow: u32 = 0,
        rx_software_tcp: u32 = 0,
        tx_software_tcp: u32 = 0,
        faults: u32 = 0,
        mdio_timeouts: u32 = 0,
        reset_timeouts: u32 = 0,
        stop_timeouts: u32 = 0,
    };

    pub const InitError = error{ AlreadyInitialized, UnsupportedClock, ClockInUse, Timeout, InvalidMac, PinsInUse };

    /// Keep this handle stationary, and use one handle for the peripheral.
    /// Call from a single foreground context with a running PolledClock.
    pub fn init(self: *Ethernet, clock: PolledClock, address: [6]u8) InitError!void {
        if (!clocks.is_ready()) return error.UnsupportedClock;
        if (self.phase != .off) return error.AlreadyInitialized;
        // RM Table 10-44: enabling ETHMAC moves the SDIO D0/D1 pair.
        const ahb = rcc.AHBPCENR.read();
        if (ahb.SDIOEN != 0 and ahb.ETHMACEN == 0) return error.PinsInUse;
        if (address[0] & 1 != 0 or std.mem.allEqual(u8, &address, 0)) return error.InvalidMac;
        const ctl = rcc.CTLR.read();
        if (ctl.HSERDY == 0) return error.UnsupportedClock;
        // PREDIV2 is shared with PLL2 (RM §3.4, RCC_CFGR2).
        if (ctl.PLL2ON != 0 or ctl.PLL3ON != 0) return error.ClockInUse;
        if (!@import("time.zig").is_usable()) return error.UnsupportedClock;
        const rates = clocks.try_get_freqs() orelse return error.UnsupportedClock;
        if (rates.hclk < 50_000_000) return error.UnsupportedClock;
        const pll = pllmul.pll3_settings(clocks.hse_frequency()) orelse return error.UnsupportedClock;
        rcc.CFGR2.modify(.{ .PREDIV2 = pll.div, .PLL3MUL = pll.mul });
        rcc.CTLR.modify(.{ .PLL3ON = 1 });
        errdefer rcc.CTLR.modify(.{ .PLL3ON = 0 });
        const deadline = clock.now_ms() + reset_ms;
        while (rcc.CTLR.read().PLL3RDY == 0) {
            if (clock.now_ms() >= deadline) return error.Timeout;
        }

        self.clock = clock;
        self.address = address;
        self.revision = @truncate(chip_id() >> 4);
        self.counters = .{};
        self.machine = .{ .revision_2x = self.revision == 2 };
        self.random = @as(u32, address[3]) << 16 | @as(u32, address[4]) << 8 | address[5];
        clocks.enable_peripheral_clock(.Ethernet);
        self.begin_negotiating(clock.now_ms());
        clocks.note_claim();
    }

    pub fn deinit(self: *Ethernet) void {
        if (self.phase == .off) return;
        if (self.phase == .up or self.step == .stop) {
            mac_stop_tx();
            const deadline = self.clock.now_ms() + stop_ms;
            while (!tx_stopped() and self.clock.now_ms() < deadline) {}
            if (!tx_stopped()) self.counters.stop_timeouts +%= 1;
            mac_finish_stop();
        }
        // The AHB reset quiesces every DMA access before the caller can reuse
        // the handle, even if a frame or an SMI request was still in flight.
        reset_mac();
        set_rmii_speed(.{ .ETH10M = 0 });
        rcc_gate.modify(.AHBPCENR, .{ .ETHMACTXEN = 0, .ETHMACRXEN = 0 });
        rcc.CTLR.modify(.{ .PLL3ON = 0 });
        self.phase = .off;
        self.step = .idle;
    }

    pub fn link(self: *Ethernet) Link {
        return .{
            .ptr = self,
            .vtable = .{
                .recv = struct {
                    fn call(ctx: *anyopaque, buf: []u8) anyerror!Link.RecvResponse {
                        const driver: *Ethernet = @ptrCast(@alignCast(ctx));
                        return driver.recv(buf);
                    }
                }.call,
                .send = struct {
                    fn call(ctx: *anyopaque, frame: []u8) Link.Error!void {
                        const driver: *Ethernet = @ptrCast(@alignCast(ctx));
                        return driver.send(frame);
                    }
                }.call,
            },
        };
    }

    pub fn stats(self: *const Ethernet) Stats {
        return self.counters;
    }

    pub fn send(self: *Ethernet, frame: []const u8) Link.Error!void {
        switch (self.phase) {
            .off => return error.InternalError,
            .negotiating, .cooldown => return error.LinkDown,
            .recovering => return error.OutOfMemory,
            .up => {},
        }
        const length = ring.tx_length(frame.len) orelse return error.OutOfMemory;
        self.retire_tx();
        const index = self.tx.slot() orelse return error.OutOfMemory;
        const desc: *volatile ring.Descriptor = &self.tx_desc[index];
        const copy = self.tx_buffers[index][0..length];
        @memcpy(copy, frame);
        const prepared = checksum.prepare_tx(copy) catch return error.InternalError;
        if (prepared.software_tcp) self.counters.tx_software_tcp +%= 1;

        desc.control = length;
        self.tx.enqueue(self.clock.now_ms());
        release_to_dma(desc, ring.tx_status(prepared.mode));
        dma.DMASR.write(.{ .TBUS = 1 });
        dma.DMATPDR.write_raw(0);
    }

    pub fn recv(self: *Ethernet, buffer: []u8) error{InternalError}!Link.RecvResponse {
        if (self.phase == .off) return error.InternalError;
        const now = self.clock.now_ms();
        self.service(now);
        if (self.phase == .up) return self.receive_frame(buffer);
        self.rx.end_batch();
        return .{ .link_state = if (self.phase == .recovering) .up else .down };
    }

    fn receive_frame(self: *Ethernet, buffer: []u8) Link.RecvResponse {
        while (true) {
            const index = self.rx.index;
            const desc: *volatile ring.Descriptor = &self.rx_desc[index];
            const status = desc.status;
            if (status & ring.own != 0) break;
            dma_fence();

            const len = self.copy_frame(index, status, buffer);
            release_to_dma(desc, 0);
            if (self.rx_pending) {
                dma.DMASR.write(.{ .RBUS = 1 });
                self.rx_pending = false;
            }
            dma.DMARPDR.write_raw(0);
            const more = self.rx.consume();
            if (len != 0) {
                self.counters.rx_frames +%= 1;
                return .{ .len = len, .link_state = .up, .next_packet_available = more };
            }
            self.counters.rx_dropped +%= 1;
            if (!more) break;
        }
        self.rx.end_batch();
        return .{ .link_state = .up };
    }

    fn copy_frame(self: *Ethernet, index: usize, status: u32, buffer: []u8) usize {
        const len = ring.rx_length(status, buffer.len) orelse return 0;
        const frame = self.rx_buffers[index][0..len];
        // Checked even with the MAC filter closed: the ring may hold frames
        // received while it was open.
        if (!ring.addressed_to(frame, &self.address)) return 0;
        const check = frame_checksum.check_rx(frame, switch (ring.checksum_status(status)) {
            .good => .good,
            .bad => .bad,
            .unchecked => .unchecked,
        });
        if (check.software_tcp) self.counters.rx_software_tcp +%= 1;
        if (!check.accept) return 0;
        @memcpy(buffer[0..len], frame);
        return len;
    }

    fn retire_tx(self: *Ethernet) void {
        while (self.tx.pending != 0) {
            const desc: *volatile ring.Descriptor = &self.tx_desc[self.tx.tail];
            const status = desc.status;
            if (status & ring.own != 0) break;
            dma_fence();
            if (status & (1 << 15) != 0) {
                self.counters.tx_errors +%= 1;
            } else {
                self.counters.tx_frames +%= 1;
            }
            self.tx.retire();
        }
    }

    fn rebuild_rings(self: *Ethernet) void {
        self.rx = .{};
        self.tx = .{};
        self.rx_pending = false;
        for (0..rx_count) |i| {
            const desc: *volatile ring.Descriptor = &self.rx_desc[i];
            desc.control = ring.rx_control;
            desc.buffer = @intFromPtr(&self.rx_buffers[i]);
            desc.next = @intFromPtr(&self.rx_desc[ring.next(i, rx_count)]);
            release_to_dma(desc, 0);
        }
        for (0..tx_count) |i| {
            const desc: *volatile ring.Descriptor = &self.tx_desc[i];
            desc.status = ring.tx_chain;
            desc.control = 0;
            desc.buffer = @intFromPtr(&self.tx_buffers[i]);
            desc.next = @intFromPtr(&self.tx_desc[ring.next(i, tx_count)]);
        }
        dma_fence();
        dma.DMARDLAR.write_raw(@intFromPtr(&self.rx_desc));
        dma.DMATDLAR.write_raw(@intFromPtr(&self.tx_desc));
    }

    fn service(self: *Ethernet, now: u64) void {
        switch (self.step) {
            .cooldown_wait => {
                if (now >= self.deadline) self.begin_negotiating(now);
            },
            .stop => {
                const stopped = tx_stopped();
                if (!stopped and now < self.deadline) return;
                if (!stopped) self.counters.stop_timeouts +%= 1;
                mac_finish_stop();
                if (self.phase == .recovering) {
                    self.mdio(now, .reverse_read, .mdix, null);
                } else {
                    self.phy_off(now);
                }
            },
            .negotiate_dma_reset, .recover_dma_reset, .recover_dma_retry => self.finish_dma_reset(now),
            .idle => self.service_link(now),
            else => {
                if (mac.MACMIIAR.read().MB != 0) {
                    if (now >= self.mdio_deadline) {
                        self.counters.mdio_timeouts +%= 1;
                        self.cool_down(now);
                    }
                    return;
                }
                self.finish_mdio(now);
            },
        }
    }

    fn service_link(self: *Ethernet, now: u64) void {
        const status = dma.DMASR.read();
        if (self.phase == .up) {
            self.retire_tx();
            // RM §27.1.8.4.9, counters clear on read. Saturation flags
            // indicate at least one more frame than the count can hold.
            const missed = dma.DMAMFBOCR.read();
            const overflow = missed.MFA != 0 or missed.OFOC != 0;
            self.counters.rx_missed +%= @as(u32, missed.MFC) + missed.OMFC;
            self.counters.rx_fifo_overflow +%= @as(u32, missed.MFA) + missed.OFOC;
            const fault = @as(u32, @bitCast(status)) & fatal_flags != 0 or
                (self.revision == 1 and status.RBUS != 0) or
                (self.revision == 2 and overflow) or self.tx.expired(now);
            if (fault) {
                self.counters.faults +%= 1;
                self.phase = .recovering;
                self.begin_stop(now);
                return;
            }
            self.rx_pending = status.RBUS != 0;
            dma.DMASR.write(.{ .RS = status.RS, .TS = status.TS, .ROS = status.ROS, .AIS = status.AIS, .NIS = status.NIS });
        }

        if (now >= self.judge_link_at and (status.PLS != 0 or now >= self.next_sample)) {
            self.begin_link_sample(now, status.PLS != 0);
        } else if (self.phase == .up and self.filter_open and now >= self.next_polarity) {
            self.next_polarity = now + 100;
            switch (phy.polarity_check(mmc.MMCRGUFCR.raw, mmc.MMCRFCECR.raw)) {
                .none => {},
                .close => self.set_filter(false),
                .flip => {
                    // EVT WCHNET_PhyPNProcess. Flip the live MDIX polarity
                    // without restarting negotiation.
                    self.mdio(now, .change_read, .mdix, null);
                    self.phy_change = .flip_polarity;
                    self.restart_negotiation = false;
                },
            }
        }
    }

    fn begin_link_sample(self: *Ethernet, now: u64, link_changed: bool) void {
        // Clear only the event that requested this sample. New edges remain
        // latched through the partner page read and polarity write.
        if (link_changed) dma.DMASR.write(.{ .PLS = 1 });
        self.next_sample = now + if (self.phase == .negotiating) @as(u64, 5) else 50;
        self.mdio(now, .status, .status, null);
    }

    fn finish_mdio(self: *Ethernet, now: u64) void {
        const value = mac.MACMIIDR.read().MD;
        const completed = self.step;
        self.step = .idle;
        switch (completed) {
            .phy_reset, .phy_reset_check => {
                if (completed == .phy_reset or value & bmcr_reset != 0) {
                    if (now >= self.deadline) {
                        self.counters.reset_timeouts +%= 1;
                        self.cool_down(now);
                    } else self.mdio(now, .phy_reset_check, .control, null);
                } else {
                    self.machine.reset(now);
                    self.restart_negotiation = true;
                    self.mdio(now, .change_write, .mdix, @as(u16, @backingInt(phy.Polarity.automatic)) << 2);
                }
            },
            .status => {
                self.sample = .{ .link = value & (1 << 2) != 0, .complete = value & (1 << 5) != 0 };
                if (self.phase == .up) {
                    if (!self.sample.link) {
                        self.machine.link_lost(now);
                        self.cool_down(now);
                    }
                } else self.mdio(now, .partner, .partner, null);
            },
            .partner => {
                self.sample.partner_page = value;
                self.apply_sample(now);
            },
            .change_read => {
                const updated = switch (self.phy_change) {
                    .swap_pair => swap_pairs(value),
                    .polarity => |polarity| (value & 3) | (@as(u16, @backingInt(polarity)) << 2),
                    .flip_polarity => phy.flip_live_polarity(value),
                };
                self.mdio(now, .change_write, .mdix, updated);
            },
            .change_write => {
                if (self.restart_negotiation) {
                    self.mdio(now, .restart_first, .control, bmcr_negotiate | 2);
                } else {
                    mmc.MMCCR.write(.{ .CR = 1 });
                }
            },
            // EVT PHY_RESTART_AUTONEGOTIATION toggles the low BMCR bit.
            .restart_first => self.mdio(now, .restart_last, .control, bmcr_negotiate | 3),
            .restart_last => {},
            .bring_up => {
                self.selected_polarity = self.pending_up.polarity;
                self.start_mac(now, false);
            },
            .reverse_read => {
                self.original_mdix = value & 15;
                self.mdio(now, .reverse_write, .mdix, swap_pairs(value));
            },
            .reverse_write => self.begin_dma_reset(now, .recover_dma_reset),
            .restore_pairs => {
                self.judge_link_at = now + recovery_grace_ms;
                self.phase = .up;
            },
            else => unreachable, // service dispatches the non-MDIO steps.
        }
    }

    fn apply_sample(self: *Ethernet, now: u64) void {
        if (dma.DMASR.read().PLS != 0) {
            self.begin_link_sample(now, true);
            return;
        }
        self.random = self.random *% 1664525 +% 1013904223;
        switch (self.machine.negotiate(now, self.sample, self.random)) {
            .none => {},
            .reset => self.reset_phy(now),
            .cooldown => self.cool_down(now),
            .swap_pair => self.change_phy(now, .swap_pair),
            .polarity => |polarity| {
                if (polarity == .automatic) {
                    self.selected_polarity = null;
                    self.restart_negotiation = true;
                    self.mdio(now, .change_write, .mdix, @as(u16, @backingInt(polarity)) << 2);
                } else self.change_phy(now, .{ .polarity = polarity });
            },
            .up => |up| {
                self.pending_up = up;
                if (up.polarity) |polarity| {
                    if (self.selected_polarity != polarity) {
                        self.mdio(now, .bring_up, .mdix, @as(u16, @backingInt(polarity)) << 2);
                        return;
                    }
                }
                self.start_mac(now, false);
            },
        }
    }

    fn change_phy(self: *Ethernet, now: u64, change: PhyChange) void {
        self.phy_change = change;
        self.selected_polarity = null;
        self.restart_negotiation = true;
        self.mdio(now, .change_read, .mdix, null);
    }

    fn mdio(self: *Ethernet, now: u64, step: Step, reg: MdioRegister, data: ?u16) void {
        self.step = step;
        self.mdio_deadline = now + smi_ms;
        if (data) |value| mac.MACMIIDR.write(.{ .MD = value });
        mac.MACMIIAR.write(.{ .PA = 1, .MR = @backingInt(reg), .MW = @intFromBool(data != null), .MB = 1 });
    }

    fn begin_negotiating(self: *Ethernet, now: u64) void {
        self.phase = .negotiating;
        self.judge_link_at = 0;
        // Enable the PHY before the AHB reset so full duplex is advertised.
        set_rmii_speed(.{ .ETH10M = 1, .ETHRGMII = 0 });
        reset_mac();
        self.begin_dma_reset(now, .negotiate_dma_reset);
    }

    fn reset_phy(self: *Ethernet, now: u64) void {
        self.selected_polarity = null;
        self.deadline = now + reset_ms;
        self.mdio(now, .phy_reset, .control, bmcr_reset);
    }

    fn begin_dma_reset(self: *Ethernet, now: u64, step: Step) void {
        self.step = step;
        self.deadline = now + reset_ms;
        dma.DMABMR.write(.{ .SR = 1 });
    }

    fn finish_dma_reset(self: *Ethernet, now: u64) void {
        if (dma.DMABMR.read().SR == 0) {
            if (self.step == .negotiate_dma_reset) {
                mac.MACCR.write(.{ .PR = 1, .IPCO = 1 });
                dma.DMAIER.write(.{ .PLE = 1 });
                self.next_sample = now;
                self.reset_phy(now);
            } else self.start_mac(now, true);
        } else if (now >= self.deadline) {
            self.counters.reset_timeouts +%= 1;
            if (self.step == .recover_dma_reset) {
                reset_mac();
                self.begin_dma_reset(now, .recover_dma_retry);
            } else self.cool_down(now);
        }
    }

    fn set_filter(self: *Ethernet, open: bool) void {
        self.filter_open = open;
        const bit = @intFromBool(open);
        mac.MACFFR.write(.{ .PAM = 1, .RA = bit, .PM = bit });
    }

    fn start_mac(self: *Ethernet, now: u64, recovering: bool) void {
        self.rebuild_rings();
        const full_duplex = if (recovering) self.full_duplex else self.pending_up.full_duplex;
        mac.MACCR.write(.{ .PR = 1, .IPCO = 1, .DM = @intFromBool(full_duplex) });
        mac.MACMIIAR.write(.{});
        mac.MACHTHR.write_raw(0);
        mac.MACHTLR.write_raw(0);
        mac.MACFCR.write_raw(0);
        mac.MACVLANTR.write_raw(0);
        mac.MACA0HR.write(.{ .MO = 1, .MACA0H = std.mem.readInt(u16, self.address[4..6], .little) });
        mac.MACA0LR.write_raw(std.mem.readInt(u32, self.address[0..4], .little));
        mmc.MMCRIMR.write(.{ .RFCEM = 1, .RGUFM = 1 });
        mmc.MMCTIMR.write(.{ .TGFM = 1 });
        mmc.MMCCR.write(.{ .CR = 1 });
        self.set_filter(!recovering or self.filter_open);
        self.next_polarity = now + 100;

        dma.DMASR.write_raw(dma.DMASR.raw & dma_events);
        _ = dma.DMAMFBOCR.read();
        dma.DMAIER.write(.{ .PLE = 1 });
        if (!recovering and !self.machine.confirm_link(now, self.pending_up, dma.DMASR.read().PLS != 0)) {
            self.begin_link_sample(now, true);
            return;
        }
        self.full_duplex = full_duplex;
        mac.MACCR.modify(.{ .TE = 1, .RE = 1 });
        dma.DMAOMR.write(.{ .ST = 1, .SR = 1, .TSF = 1 });
        if (recovering) {
            self.mdio(now, .restore_pairs, .mdix, self.original_mdix);
        } else {
            self.phase = .up;
            self.step = .idle;
        }
    }

    fn begin_stop(self: *Ethernet, now: u64) void {
        mac_stop_tx();
        self.step = .stop;
        self.deadline = now + stop_ms;
    }

    fn cool_down(self: *Ethernet, now: u64) void {
        const running = self.phase == .up or self.step == .restore_pairs;
        self.phase = .cooldown;
        if (running) self.begin_stop(now) else self.phy_off(now);
    }

    fn phy_off(self: *Ethernet, now: u64) void {
        set_rmii_speed(.{ .ETH10M = 0 });
        self.step = .cooldown_wait;
        self.deadline = now + cooldown_ms;
    }
};

fn reset_mac() void {
    rcc_gate.pulse_reset(.AHBRSTR, "ETHMACRST");
}

fn swap_pairs(mdix: u16) u16 {
    return (mdix & 12) | if (mdix & 1 != 0) @as(u16, 2) else 1;
}

fn mac_stop_tx() void {
    dma.DMAOMR.modify(.{ .ST = 0 });
}

fn tx_stopped() bool {
    const tx_state = dma.DMASR.read().TPS;
    return tx_state == 0 or tx_state == 6;
}

fn mac_finish_stop() void {
    dma.DMAOMR.modify(.{ .SR = 0 });
    mac.MACCR.modify(.{ .TE = 0, .RE = 0 });
    dma.DMAOMR.modify(.{ .FTF = 1 });
}

fn dma_fence() void {
    // Keep buffer and descriptor accesses ordered across CPU/DMA ownership.
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

fn release_to_dma(desc: *volatile ring.Descriptor, status: u32) void {
    dma_fence();
    desc.status = status | ring.own;
    dma_fence();
}

fn set_rmii_speed(fields: anytype) void {
    extend.modify(fields);
}

test "Ethernet RMII changes preserve the lock-up reset cause" {
    const control = &peripherals.EXTEND.EXTEND_CTR;
    control.latched = true;
    control.pending_clear = false;
    defer control.* = .{};
    set_rmii_speed(.{ .ETH10M = 1, .ETHRGMII = 0 });
    try std.testing.expectEqual(1, control.read().ETH10M);
    try std.testing.expect(control.latched);
    set_rmii_speed(.{ .ETH10M = 0 });
    try std.testing.expect(control.latched);
}
