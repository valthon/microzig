//! S31 HP AHB, AXI and LP AHB PDMA. IDF v6.1.1 esp_hal_dma/esp32s31/include/hal/
//! ahb_dma_ll.h:21-34,123-134,225-275,435-459,503-545.
const std = @import("std");
const microzig = @import("microzig");
const clocks = @import("../clocks/esp32_s31.zig");
const logic = @import("s31.zig");
const route = @import("../interrupt_route_s31.zig");
const guard = @import("../primary_guard.zig");
const irq = microzig.cpu.interrupt;
const peripherals = microzig.chip.peripherals;

pub const Bus = logic.Bus;
pub const Direction = logic.Direction;
pub const Descriptor = logic.AhbDescriptor;
pub const descriptor_type = logic.descriptor_type;
pub const Attachment = logic.Attachment;
pub const Trigger = logic.Trigger;
pub const Phase = logic.Phase;
pub const Completion = logic.Completion;
pub const Outcome = logic.Outcome;
pub const descriptor_count = logic.descriptor_count;
pub const Error = logic.Error || clocks.LeaseError || error{ ClockUpdateTimeout, UnsupportedRate, InvalidChannel, InvalidInterrupt, SystimerUnavailable };

const backend = @This();
pub const Api = struct {
    pub const Bus = backend.Bus;
    pub const Direction = backend.Direction;
    pub const Descriptor = backend.Descriptor;
    pub const descriptor_type = backend.descriptor_type;
    pub const Attachment = backend.Attachment;
    pub const Trigger = backend.Trigger;
    pub const Phase = backend.Phase;
    pub const Completion = backend.Completion;
    pub const Outcome = backend.Outcome;
    pub const descriptor_count = backend.descriptor_count;
    pub const Error = backend.Error;
    pub const Channel = backend.Channel;
    pub const Copy = backend.Copy;
};

// CPU interrupt slots are shared across all three DMA buses.
var interrupt_owners: [32]?*anyopaque = @splat(null);

fn BusState(comptime bus: Bus) type {
    return struct {
        var channels: logic.Channels(logic.pair_count(bus)) = .{};
        var memory_selectors: logic.Selectors = .{};
        var routes: logic.Routes = .{};
        var clock: clocks.PeripheralLease = .{};
        var reset_failed = false;
    };
}

fn tick() Error!u52 {
    return microzig.hal.systimer.unit(0).try_read() catch return error.SystimerUnavailable;
}

const Budget = logic.Budget;

fn initialize_block(comptime bus: Bus) void {
    // IDF target ahb_dma_ll.h:66-88; axi_dma_ll.h:70-82.
    const bank = switch (bus) {
        .ahb => peripherals.AHB_DMA,
        .axi => peripherals.AXI_DMA,
        .lp_ahb => peripherals.LP_AHB_DMA,
    };
    const prefix = if (bus == .lp_ahb) "AHB_DMA_" else "";
    @field(bank, prefix ++ "MISC_CONF").modify_one(prefix ++ "CLK_EN", 1);
    @field(bank, prefix ++ "INTR_MEM_START_ADDR").write_raw(0x2f000000);
    @field(bank, prefix ++ "INTR_MEM_END_ADDR").write_raw(0x2f07ffff);
    if (bus == .axi) {
        // Keep IDF's external window; admission still rejects every external
        // descriptor and payload. No external-memory/cache API is exposed.
        bank.EXTR_MEM_START_ADDR.write_raw(0x40000000);
        bank.EXTR_MEM_END_ADDR.write_raw(0x53ffffff);
    }
}

/// bus, channel and direction are fixed by the type; storage stays stationary.
/// A null interrupt selects polling. A supplied slot must have this type's
/// interrupt_handler installed in the application's core-0 vector table.
pub fn Channel(comptime bus: Bus, comptime index: u3, comptime direction: Direction) type {
    if (index >= logic.pair_count(bus)) @compileError("S31 DMA channel index exceeds this bus's pair count");
    const state = BusState(bus);
    const D = descriptor_type(bus);
    return struct {
        const Self = @This();
        const slot = @backingInt(direction);
        const prefix = if (direction == .rx) "IN" else "OUT";
        const suffix = std.fmt.comptimePrint("{d}", .{index});
        const event_mask = logic.event_mask(bus, direction);
        const bank = switch (bus) {
            .ahb => peripherals.AHB_DMA,
            .axi => peripherals.AXI_DMA,
            .lp_ahb => peripherals.LP_AHB_DMA,
        };
        const bank_prefix = if (bus == .lp_ahb) "AHB_DMA_" else "";

        machine: logic.Machine = .{},
        descriptors: []D = &.{},
        expected: usize = 0,
        budget: Budget = undefined,
        interrupt: ?microzig.cpu.Interrupt = null,
        previous_priority: irq.Priority = undefined,
        selector: ?u4 = null,
        memory_mode: bool = false,
        stop_sent: bool = false,
        stop_polls: u32 = 0,
        isr_count: u32 = 0,

        fn register_name(comptime name: []const u8) []const u8 {
            const base = if (bus == .axi and std.mem.eql(u8, name, prefix ++ "_LINK")) prefix ++ "_LINK1" else if (bus == .axi and std.mem.eql(u8, name, prefix ++ "_LINK_ADDR")) prefix ++ "_LINK2" else name;
            return bank_prefix ++ base ++ "_CH" ++ suffix;
        }

        fn register(comptime name: []const u8) @TypeOf(&@field(bank, register_name(name))) {
            return &@field(bank, register_name(name));
        }

        fn field_name(comptime name: []const u8, comptime field: []const u8) []const u8 {
            const Word = @TypeOf(register(name).read());
            const qualified = bank_prefix ++ field;
            return if (@hasField(Word, qualified)) qualified else qualified ++ suffix;
        }

        comptime {
            // IDF soc/esp32s31/register/soc/{ahb_dma,axi_dma,lp_ahb_dma}_reg.h.
            const Layout = @TypeOf(bank.*);
            const stride: usize = if (bus == .axi) 0x68 else 0x100;
            const link_base: usize = if (bus == .axi) (if (direction == .rx) 0x20 else 0x158) else (if (direction == .rx) 0x110 else 0x190);
            const raw_base: usize = if (bus == .axi) (if (direction == .rx) 0 else 0x138) else (if (direction == .rx) 0 else 0x50);
            const raw_stride: usize = if (bus == .axi) 0x68 else 0x10;
            std.debug.assert(@offsetOf(Layout, register_name(prefix ++ "_LINK")) == link_base + @as(usize, index) * stride);
            std.debug.assert(@offsetOf(Layout, register_name(prefix ++ "_LINK_ADDR")) == link_base + 4 + @as(usize, index) * stride);
            std.debug.assert(@offsetOf(Layout, register_name(prefix ++ "_INT_RAW")) == raw_base + @as(usize, index) * raw_stride);
            const Address = @FieldType(@TypeOf(register(prefix ++ "_LINK_ADDR").read()), field_name(prefix ++ "_LINK_ADDR", prefix ++ "LINK_ADDR_CH"));
            std.debug.assert(@bitSizeOf(Address) == 32);
        }

        fn set(comptime name: []const u8, comptime field: []const u8, value: anytype) void {
            register(name).modify_one(field_name(name, field), value);
        }

        fn owned(self: *Self) Error!void {
            if (state.channels.owners[index][slot] != @as(*anyopaque, @ptrCast(self))) return error.Unavailable;
        }

        fn ready(self: *Self) Error!void {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            try self.machine.configure();
        }

        pub fn claim(self: *Self, interrupt: ?microzig.cpu.Interrupt) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (irq.current_level() != 0) return error.Busy;
            try self.check_claim(interrupt);
            try self.claim_checked(interrupt);
        }

        fn check_claim(self: *Self, interrupt: ?microzig.cpu.Interrupt) Error!void {
            if (state.reset_failed) return error.Unavailable;
            try state.channels.can_claim(index, direction, self);
            if (interrupt) |line| {
                try route.check_available(source(), line);
                if (interrupt_owners[@backingInt(line)] != null) return error.Busy;
            }
        }

        fn claim_checked(self: *Self, interrupt: ?microzig.cpu.Interrupt) Error!void {
            if (state.channels.count == 0) {
                try state.clock.claim(switch (bus) {
                    .ahb => .ahb_dma,
                    .axi => .axi_dma,
                    .lp_ahb => .lp_dma,
                }, .sys);
                state.clock.reset() catch |err| {
                    try state.clock.deinit();
                    return err;
                };
                initialize_block(bus);
            }
            self.* = .{ .interrupt = interrupt };
            reset_direction();
            clear_events();
            try state.channels.claim(index, direction, self);
            try self.machine.claim();
            if (interrupt) |line| {
                self.previous_priority = irq.get_priority(line);
                interrupt_owners[@backingInt(line)] = self;
                irq.disable(line);
                irq.clear_pending(line);
                irq.set_type(line, .level);
                irq.set_priority(line, .lowest);
                irq.map(source(), line);
                irq.enable(line);
            }
        }

        /// Pure encoding accessor; it does not read ownership or hardware.
        pub fn source() irq.Source {
            const base: u8 = switch (bus) {
                .ahb => if (direction == .rx) 36 else 41,
                .axi => if (direction == .rx) 48 else 51,
                .lp_ahb => if (direction == .rx) 164 else 166,
            };
            return @fromBackingInt(base + index);
        }

        fn reset_direction() void {
            register(prefix ++ "_INT_ENA").write_raw(0);
            set(prefix ++ "_CONF0", prefix ++ "_RST_CH", @as(u1, 1));
            set(prefix ++ "_CONF0", prefix ++ "_RST_CH", @as(u1, 0));
            direction_baseline();
        }

        fn direction_baseline() void {
            if (direction == .rx) {
                register("IN_CONF0").write_raw(0);
                set("IN_CONF1", "IN_CHECK_OWNER_CH", @as(u1, 1));
            } else {
                register("OUT_CONF0").write_raw(0);
                set("OUT_CONF0", "OUT_AUTO_WRBACK_CH", @as(u1, 1));
                set("OUT_CONF0", "OUT_EOF_MODE_CH", @as(u1, 1));
                set("OUT_CONF1", "OUT_CHECK_OWNER_CH", @as(u1, 1));
            }
        }

        /// Two channels must not select one peripheral (TRM §3.4.2). IDF's
        /// `axi_dma_ll_rx_disconnect_all` and the AHB twin use the same value.
        fn disconnect() void {
            set(prefix ++ "_PERI_SEL", "PERI_" ++ prefix ++ "_SEL_CH", @as(u6, 0x3f));
        }

        fn clear_events() void {
            register(prefix ++ "_INT_CLR").write_raw(event_mask);
        }

        fn idle() bool {
            return @field(register(prefix ++ "_LINK").read(), field_name(prefix ++ "_LINK", prefix ++ "LINK_PARK_CH")) != 0;
        }

        fn record_locked(self: *Self, expired: bool) void {
            const raw = register(prefix ++ "_INT_RAW").raw & event_mask;
            self.machine.reconcile(logic.interrupt_snapshot(bus, direction, raw), expired);
            register(prefix ++ "_INT_CLR").write_raw(raw);
            if (self.machine.phase == .fault) register(prefix ++ "_INT_ENA").write_raw(0);
            if (self.machine.phase == .stopping and !self.stop_sent) {
                register(prefix ++ "_INT_ENA").write_raw(0);
                set(prefix ++ "_LINK", prefix ++ "LINK_STOP_CH", @as(u1, 1));
                self.stop_sent = true;
            }
        }

        pub fn configure(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            self.record_locked(false);
            try self.machine.configure();
            if (!idle()) return error.Busy;
            reset_direction();
            clear_events();
        }

        /// Bind this direction to one design-supported peripheral trigger.
        /// Its client owns that peripheral and stops requests before DMA stop;
        /// it joins DMA quiescence with peripheral idle before returning buffers.
        pub fn attach(self: *Self, attachment: Attachment) Error!void {
            guard.require_primary();
            try self.ready();
            const selector = try logic.attachment_selector(bus, direction, attachment);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            self.record_locked(false);
            try self.machine.configure();
            if (self.memory_mode or !idle()) return error.Busy;
            try state.routes.attach(self, selector, direction);
            // `arm` selects the new peripheral.
            disconnect();
            self.selector = selector;
        }

        /// The peripheral client enables requests only after this returns.
        pub fn start(self: *Self, storage: []D, buffer: if (direction == .rx) []u8 else []const u8, timeout_us: u32, poll_limit: u32) Error!u64 {
            guard.require_primary();
            try self.ready();
            if (self.selector == null) return error.Unavailable;
            const budget = try Budget.init(try tick(), timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us());
            const count = descriptor_count(buffer.len);
            _ = try logic.validate(bus, .{ .address = @intFromPtr(storage.ptr), .bytes = count * @sizeOf(D) }, .{ .address = @intFromPtr(buffer.ptr), .bytes = buffer.len }, storage.len);
            const generation = blk: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                self.record_locked(false);
                if (self.selector == null or !idle()) return error.Unavailable;
                break :blk try self.machine.start();
            };
            self.arm(storage[0..count], buffer.ptr, buffer.len, budget);
            return generation;
        }

        fn arm(self: *Self, storage: []D, buffer: [*]const u8, bytes: usize, budget: Budget) void {
            logic.fill(bus, storage, @intCast(@intFromPtr(storage.ptr)), @intCast(@intFromPtr(buffer)), bytes, direction);
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.descriptors = storage;
            self.expected = bytes;
            self.budget = budget;
            self.stop_sent = false;
            self.stop_polls = budget.polls;
            clear_events();
            if (self.interrupt) |line| irq.clear_pending(line);
            if (direction == .rx) set("IN_CONF0", "MEM_TRANS_EN_CH", @as(u1, @intFromBool(self.memory_mode)));
            set(prefix ++ "_PERI_SEL", "PERI_" ++ prefix ++ "_SEL_CH", @as(u6, self.selector.?));
            register(prefix ++ "_LINK_ADDR").write_raw(@intCast(@intFromPtr(storage.ptr)));
            asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
            if (self.interrupt != null) register(prefix ++ "_INT_ENA").write_raw(event_mask);
            set(prefix ++ "_LINK", prefix ++ "LINK_START_CH", @as(u1, 1));
        }

        /// ISR records bounded register events only; foreground proves ownership.
        pub fn interrupt_handler(_: *microzig.cpu.TrapFrame) callconv(.c) void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const pointer = state.channels.owners[index][slot] orelse {
                irq.map(source(), null);
                return;
            };
            const self: *Self = @ptrCast(@alignCast(pointer));
            self.isr_count +|= 1;
            self.record_locked(false);
        }

        pub fn interrupts_seen(self: *Self) Error!u32 {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            return self.isr_count;
        }

        fn service(self: *Self) Error!void {
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
            }
            const now = tick() catch {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                self.record_locked(true);
                self.machine.failed_stop();
                return;
            };
            var phase: Phase = undefined;
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                const active = self.machine.phase == .active or self.machine.phase == .draining;
                self.record_locked(active and self.budget.expired(now));
                phase = self.machine.phase;
            }
            if (phase != .draining and phase != .stopping) return;
            if (!idle()) {
                self.stop_backstop();
                return;
            }
            asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
            var returned = true;
            var bytes: usize = 0;
            var descriptor_error = false;
            for (self.descriptors) |*descriptor| {
                const pointer: *volatile D = descriptor;
                const control = pointer.control;
                returned = returned and control & logic.owner_bit == 0;
                descriptor_error = descriptor_error or control & (1 << 28) != 0;
                bytes += (control >> 12) & 0xfff;
            }
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.record_locked(false);
            self.machine.reconcile(.{ .idle = idle(), .returned = returned, .failed = descriptor_error or (returned and direction == .rx and self.machine.outcome == .success and bytes != self.expected) }, false);
            if (self.machine.phase == .ready) {
                if (self.machine.terminal) |*terminal| {
                    terminal.valid_bytes = if (terminal.outcome == .success) self.expected else null;
                }
                register(prefix ++ "_INT_ENA").write_raw(0);
                clear_events();
                if (self.interrupt) |line| irq.clear_pending(line);
            }
            self.stop_backstop();
        }

        fn stop_backstop(self: *Self) void {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (self.machine.phase != .stopping) return;
            if (self.stop_polls == 0) self.machine.failed_stop() else self.stop_polls -= 1;
        }

        pub fn status(self: *Self) Error!Phase {
            guard.require_primary();
            try self.service();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            return self.machine.phase;
        }

        pub fn poll(self: *Self) Error!?Completion {
            guard.require_primary();
            try self.service();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (self.machine.phase == .fault) return null;
            const result = self.machine.poll();
            if (result != null) self.descriptors = &.{};
            return result;
        }

        pub fn cancel(self: *Self) Error!void {
            guard.require_primary();
            try self.service();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            // EOF may have latched since service's final snapshot. Capture it
            // before cancellation assigns an outcome, under this same mask.
            self.record_locked(false);
            try self.machine.cancel();
            self.record_locked(false);
        }

        pub fn stop(self: *Self, timeout_us: u32, poll_limit: u32) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
            }
            var budget = try Budget.init(tick() catch 0, timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us());
            self.stop_polls = budget.polls;
            try self.cancel();
            while (true) {
                try self.service();
                const phase = blk: {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    break :blk self.machine.phase;
                };
                if (phase == .ready) return;
                if (phase == .fault) return error.Failed;
                const now = tick() catch budget.start +% budget.ticks;
                if (budget.expired(now)) {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    self.machine.failed_stop();
                    return error.Failed;
                }
            }
        }

        pub fn adc_rx_parked(self: *Self) Error!bool {
            guard.require_primary();
            if (bus != .lp_ahb or index != 0 or direction != .rx) @compileError("ADC uses LP AHB RX0");
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            return idle();
        }

        /// Internal to the ADC, whose drain or capture can end before EOF. TRM
        /// registers 3.63 and 3.66: a partially filled RX descriptor may still
        /// have OWNER set at PARK, so a channel reset ends the loan instead.
        pub fn stop_adc(self: *Self, timeout_us: u32, poll_limit: u32) Error!void {
            guard.require_primary();
            if (bus != .lp_ahb or index != 0 or direction != .rx) @compileError("ADC uses LP AHB RX0");
            if (irq.current_level() != 0) return error.Busy;
            var budget = try Budget.init(tick() catch 0, timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us());
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                self.record_locked(false);
                try self.machine.cancel();
                self.record_locked(false);
            }

            while (true) {
                const now = tick() catch budget.start +% budget.ticks;
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                if (self.machine.phase == .ready) return;
                self.record_locked(false);
                if (idle()) {
                    const reset_bit = comptime field_name("IN_CONF0", "IN_RST_CH");
                    register("IN_CONF0").modify_one(reset_bit, 1);
                    const asserted = @field(register("IN_CONF0").read(), reset_bit) == 1;
                    register("IN_CONF0").modify_one(reset_bit, 0);
                    if (asserted and @field(register("IN_CONF0").read(), reset_bit) == 0 and idle()) {
                        self.record_locked(false);
                        clear_events();
                        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
                        self.machine.reconcile(.{ .idle = true, .returned = true }, false);
                        return;
                    }
                    break;
                }
                if (budget.expired(now)) break;
            }
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.machine.failed_stop();
            return error.Failed;
        }

        /// End an AXI direction after its peripheral has disabled requests.
        /// TRM §3.4.4 and registers 3.130–131; IDF axi_dma_ll.h:205–208,
        /// 319–322, 466–469, 590–593. No AXI block reset is needed.
        pub fn abort(self: *Self, poll_limit: u32) Error!void {
            guard.require_primary();
            if (bus != .axi) @compileError("Channel.abort requires AXI GDMA");
            if (irq.current_level() != 0) return error.Busy;
            if (poll_limit == 0) return error.InvalidDeadline;
            const avail = prefix ++ "_RESET_AVAIL";
            const disable = prefix ++ "_CMD_DISABLE_CH";
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                self.machine.phase = .fault;
                register(prefix ++ "_INT_ENA").write_raw(0);
                set(prefix ++ "_CONF0", disable, @as(u1, 1));
            }
            for (0..poll_limit) |_| {
                if (@field(register(avail).read(), field_name(avail, avail ++ "_CH")) == 0) continue;
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                // An ISR may have recovered or released the channel meanwhile.
                try self.owned();
                if (self.machine.phase != .fault) return error.Failed;
                // reset_direction clears CMD_DISABLE after pulsing reset.
                reset_direction();
                clear_events();
                if (self.interrupt) |line| irq.clear_pending(line);
                asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
                self.descriptors = &.{};
                self.stop_sent = false;
                self.machine = .{ .phase = .ready, .generation = self.machine.generation };
                return;
            }
            return error.Failed;
        }

        pub fn recover(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            if (state.channels.count != 1) return error.Failed;
            if (self.machine.phase != .fault and self.machine.phase != .ready) return error.Busy;
            if (self.machine.phase == .ready and self.machine.terminal != null) return error.Busy;
            try state.clock.reset();
            initialize_block(bus);
            reset_direction();
            if (!idle()) return error.Failed;
            clear_events();
            if (self.interrupt) |line| irq.clear_pending(line);
            try self.machine.recover(true);
        }

        pub fn deinit(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (state.channels.owners[index][slot] != @as(*anyopaque, @ptrCast(self))) return;
            try self.machine.configure();
            if (!idle()) return error.Busy;
            try self.machine.deinit();
            register(prefix ++ "_INT_ENA").write_raw(0);
            clear_events();
            if (self.interrupt) |line| {
                irq.disable(line);
                irq.map(source(), null);
                irq.clear_pending(line);
                irq.set_priority(line, self.previous_priority);
                interrupt_owners[@backingInt(line)] = null;
            }
            disconnect();
            state.routes.release(self);
            try state.channels.release(index, direction, self);
            if (state.channels.count == 0) try state.clock.deinit();
        }
    };
}

/// Own both directions and a dummy handshake identity for a finite SRAM copy.
/// A failed stop retains both channels and all buffers until exclusive recovery.
pub fn Copy(comptime bus: Bus, comptime index: u3) type {
    const state = BusState(bus);
    const D = descriptor_type(bus);
    return struct {
        const Self = @This();
        const Tx = Channel(bus, index, .tx);
        const Rx = Channel(bus, index, .rx);
        tx: Tx = .{},
        rx: Rx = .{},
        completion: logic.Join = .{},

        pub fn claim(self: *Self, tx_interrupt: ?microzig.cpu.Interrupt, rx_interrupt: ?microzig.cpu.Interrupt) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (irq.current_level() != 0) return error.Busy;
            try self.tx.check_claim(tx_interrupt);
            try self.rx.check_claim(rx_interrupt);
            if (tx_interrupt != null and tx_interrupt == rx_interrupt) return error.Busy;
            const selector = try state.memory_selectors.claim(self, logic.memory_selector_mask(bus));
            self.tx.claim_checked(tx_interrupt) catch |err| {
                state.memory_selectors.release(self);
                return err;
            };
            self.rx.claim_checked(rx_interrupt) catch |err| {
                try self.tx.deinit();
                state.memory_selectors.release(self);
                return err;
            };
            self.tx.selector = selector;
            self.rx.selector = selector;
            self.tx.memory_mode = true;
            self.rx.memory_mode = true;
            self.completion = .{};
        }

        fn owned(self: *Self) Error!void {
            try self.tx.owned();
            try self.rx.owned();
        }

        pub fn configure(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            if (self.completion.pending()) return error.Busy;
            try self.tx.machine.configure();
            try self.rx.machine.configure();
            try self.tx.configure();
            try self.rx.configure();
        }

        pub fn start(self: *Self, destination: []u8, source: []const u8, output: []D, input: []D, timeout_us: u32, poll_limit: u32) Error!u64 {
            guard.require_primary();
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                if (self.completion.pending()) return error.Busy;
                try self.tx.machine.configure();
                try self.rx.machine.configure();
            }
            if (destination.len != source.len) return error.InvalidMemory;
            const budget = try Budget.init(try tick(), timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us());
            const count = descriptor_count(source.len);
            const descriptor_bytes = count * @sizeOf(D);
            _ = try logic.validate(bus, .{ .address = @intFromPtr(output.ptr), .bytes = descriptor_bytes }, .{ .address = @intFromPtr(source.ptr), .bytes = source.len }, output.len);
            _ = try logic.validate(bus, .{ .address = @intFromPtr(input.ptr), .bytes = descriptor_bytes }, .{ .address = @intFromPtr(destination.ptr), .bytes = destination.len }, input.len);
            try logic.validate_disjoint(&.{
                .{ .address = @intFromPtr(source.ptr), .bytes = source.len },
                .{ .address = @intFromPtr(destination.ptr), .bytes = destination.len },
                .{ .address = @intFromPtr(output.ptr), .bytes = descriptor_bytes },
                .{ .address = @intFromPtr(input.ptr), .bytes = descriptor_bytes },
            });
            const generation = blk: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
                if (self.completion.pending()) return error.Busy;
                self.tx.record_locked(false);
                self.rx.record_locked(false);
                try self.tx.machine.configure();
                try self.rx.machine.configure();
                if (!Tx.idle() or !Rx.idle()) return error.Busy;
                if (self.tx.machine.generation == std.math.maxInt(u64) or self.rx.machine.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
                _ = try self.rx.machine.start();
                break :blk try self.tx.machine.start();
            };
            // Arm receive before enabling its source. Descriptor writes occur
            // outside the mask; neither channel can see its list until arm.
            self.rx.arm(input[0..count], destination.ptr, destination.len, budget);
            self.tx.arm(output[0..count], source.ptr, source.len, budget);
            return generation;
        }

        pub fn status(self: *Self) Error!Phase {
            guard.require_primary();
            const tx = try self.tx.status();
            const rx = try self.rx.status();
            if ((tx == .fault or tx == .stopping) and (rx == .active or rx == .draining)) try self.rx.cancel();
            if ((rx == .fault or rx == .stopping) and (tx == .active or tx == .draining)) try self.tx.cancel();
            if (tx == .fault or rx == .fault) return .fault;
            if (tx == .stopping or rx == .stopping) return .stopping;
            if (tx == .active or rx == .active) return .active;
            if (tx == .draining or rx == .draining) return .draining;
            return .ready;
        }

        pub fn poll(self: *Self) Error!?Completion {
            guard.require_primary();
            _ = try self.status();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            const result = try self.completion.take(&self.tx.machine, &self.rx.machine);
            if (result != null) {
                self.tx.descriptors = &.{};
                self.rx.descriptors = &.{};
            }
            return result;
        }

        pub fn stop(self: *Self, timeout_us: u32, poll_limit: u32) Error!void {
            guard.require_primary();
            if (irq.current_level() != 0) return error.Busy;
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                try self.owned();
            }
            var budget = try Budget.init(tick() catch 0, timeout_us, poll_limit, microzig.hal.systimer.ticks_per_us());
            self.tx.cancel() catch |err| {
                if (err != error.Failed) return err;
            };
            self.rx.cancel() catch |err| {
                if (err != error.Failed) return err;
            };
            while (true) {
                const phase = try self.status();
                if (phase == .ready) return;
                if (phase == .fault) {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    self.tx.machine.failed_stop();
                    self.rx.machine.failed_stop();
                    return error.Failed;
                }
                const now = tick() catch budget.start +% budget.ticks;
                if (budget.expired(now)) {
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    self.tx.machine.failed_stop();
                    self.rx.machine.failed_stop();
                    return error.Failed;
                }
            }
        }

        pub fn recover(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            try self.owned();
            if (state.channels.count != 2) return error.Failed;
            try self.completion.prepare_for_recovery(&self.tx.machine, &self.rx.machine);
            try state.clock.reset();
            initialize_block(bus);
            Tx.reset_direction();
            Rx.reset_direction();
            Tx.clear_events();
            Rx.clear_events();
            if (!Tx.idle() or !Rx.idle()) return error.Failed;
            if (self.tx.interrupt) |line| irq.clear_pending(line);
            if (self.rx.interrupt) |line| irq.clear_pending(line);
            inline for (.{ &self.tx.machine, &self.rx.machine }) |machine| {
                if (machine.phase == .fault) try machine.recover(true);
            }
        }

        pub fn deinit(self: *Self) Error!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (state.memory_selectors.contains(self)) {
                try self.owned();
                if (self.completion.pending()) return error.Busy;
                try self.tx.machine.configure();
                try self.rx.machine.configure();
                if (!Tx.idle() or !Rx.idle()) return error.Busy;
                try self.tx.deinit();
                try self.rx.deinit();
                state.memory_selectors.release(self);
                return;
            }
        }
    };
}

comptime {
    // Check every channel's generated layout, including channels unused by the
    // board test. This emits no runtime code and never touches a register.
    for ([_]Bus{ .ahb, .axi, .lp_ahb }) |bus| {
        for (0..logic.pair_count(bus)) |index| {
            _ = @sizeOf(Channel(bus, @intCast(index), .tx));
            _ = @sizeOf(Channel(bus, @intCast(index), .rx));
        }
    }
}

/// Internal I2S attachment. The caller serializes ownership and arm commits
/// under the core-0 guard and disables I2S requests before quiescing.
pub fn I2sPair(comptime index: u3) type {
    const state = BusState(.ahb);
    return struct {
        const Self = @This();
        const Rx = Channel(.ahb, index, .rx);
        const Tx = Channel(.ahb, index, .tx);
        const directions = [_]Direction{ .rx, .tx };
        const PairError = Error || error{Fault};
        const Snapshots = struct {
            before: [2]u32 = @splat(0),
            after: [2]u32 = @splat(0),
        };
        tokens: [2]u8 = @splat(0),
        armed: [2]bool = @splat(false),
        selector: u4 = 0,

        fn channel(comptime direction: Direction) type {
            return if (direction == .rx) Rx else Tx;
        }

        pub fn claim(self: *Self, bus: Bus, trigger: Trigger) PairError!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (bus != .ahb) return error.WrongBus;
            if (state.reset_failed) return error.Unavailable;
            const selector = try logic.attachment_selector(bus, .rx, .{ .trigger = trigger, .direction = .rx });
            _ = try logic.attachment_selector(bus, .tx, .{ .trigger = trigger, .direction = .tx });
            inline for (directions) |dir| {
                const slot = @backingInt(dir);
                try state.channels.can_claim(index, dir, &self.tokens[slot]);
                if (state.routes.owners[selector][slot] != null) return error.Busy;
            }
            const first = state.channels.count == 0;
            if (first) {
                try state.clock.claim(.ahb_dma, .sys);
                errdefer state.clock.deinit() catch unreachable;
                try state.clock.check_reset();
            }
            self.selector = selector;
            inline for (directions) |dir| {
                const token = &self.tokens[@backingInt(dir)];
                state.channels.claim(index, dir, token) catch unreachable;
                state.routes.attach(token, selector, dir) catch unreachable;
            }
            if (first) {
                const reg = &peripherals.HP_SYS_CLKRST.AHB_PDMA_CTRL0;
                reg.modify_one("REG_AHB_PDMA_RST_EN", 1);
                const asserted = reg.read().REG_AHB_PDMA_RST_EN != 0;
                reg.modify_one("REG_AHB_PDMA_RST_EN", 0);
                const cleared = reg.read().REG_AHB_PDMA_RST_EN == 0;
                const gate = state.clock.readback() catch false;
                if (!asserted or !cleared or !gate) {
                    state.reset_failed = true;
                    return error.Fault;
                }
                initialize_block(.ahb);
            }
            inline for (directions) |dir| {
                const C = channel(dir);
                C.register(C.prefix ++ "_INT_ENA").write_raw(0);
            }
            inline for (directions) |dir| {
                const C = channel(dir);
                try reset_checked(dir, 1);
                if (!C.idle()) return error.Fault;
                C.clear_events();
                C.disconnect();
                C.direction_baseline();
                if (!configured_baseline(dir)) return error.Fault;
            }
        }

        fn configured_baseline(comptime dir: Direction) bool {
            const C = channel(dir);
            const p = C.prefix;
            const config = p ++ "_CONF0";
            const owner = p ++ "_CONF1";
            const selector = p ++ "_PERI_SEL";
            const conf = C.register(config).read();
            if (@field(conf, C.field_name(config, p ++ "_RST_CH")) != 0 or
                C.register(p ++ "_INT_ENA").raw != 0 or
                @field(C.register(selector).read(), C.field_name(selector, "PERI_" ++ p ++ "_SEL_CH")) != 0x3f or
                @field(C.register(owner).read(), C.field_name(owner, p ++ "_CHECK_OWNER_CH")) == 0) return false;
            return if (dir == .rx)
                @field(conf, C.field_name(config, "MEM_TRANS_EN_CH")) == 0
            else
                @field(conf, C.field_name(config, "OUT_AUTO_WRBACK_CH")) != 0 and
                    @field(conf, C.field_name(config, "OUT_EOF_MODE_CH")) != 0;
        }

        pub fn preflight(self: *Self, comptime dir: Direction) PairError!void {
            guard.require_primary();
            const slot = @backingInt(dir);
            const token = &self.tokens[slot];
            if (state.channels.owners[index][slot] != @as(*anyopaque, token) or
                state.routes.owners[self.selector][slot] != @as(*anyopaque, token) or
                self.armed[slot] or !channel(dir).idle() or !configured_baseline(dir)) return error.Fault;
        }

        pub fn arm(self: *Self, comptime dir: Direction, descriptor: *Descriptor, buffer: []const u8) void {
            guard.require_primary();
            const C = channel(dir);
            const p = C.prefix;
            logic.fill(.ahb, @as(*[1]Descriptor, @ptrCast(descriptor)), @intCast(@intFromPtr(descriptor)), @intCast(@intFromPtr(buffer.ptr)), buffer.len, dir);
            asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
            C.clear_events();
            C.set(p ++ "_PERI_SEL", "PERI_" ++ p ++ "_SEL_CH", @as(u6, self.selector));
            C.register(p ++ "_LINK_ADDR").write_raw(@intCast(@intFromPtr(descriptor)));
            C.set(p ++ "_LINK", p ++ "LINK_START_CH", @as(u1, 1));
            self.armed[@backingInt(dir)] = true;
        }

        pub fn events(comptime dir: Direction) u32 {
            guard.require_primary();
            const C = channel(dir);
            return C.register(C.prefix ++ "_INT_RAW").raw;
        }

        pub fn parked(comptime dir: Direction) bool {
            guard.require_primary();
            return channel(dir).idle();
        }

        fn wait_park(comptime dir: Direction) PairError!void {
            for (0..2048) |_| if (channel(dir).idle()) return;
            return error.Fault;
        }

        fn reset_readback(comptime dir: Direction, value: u1, limit: usize) bool {
            const C = channel(dir);
            const name = C.prefix ++ "_CONF0";
            const field = comptime C.field_name(name, C.prefix ++ "_RST_CH");
            for (0..limit) |_| if (@field(C.register(name).read(), field) == value) return true;
            return false;
        }

        fn reset_checked(comptime dir: Direction, limit: usize) PairError!void {
            const C = channel(dir);
            const name = C.prefix ++ "_CONF0";
            const field = C.prefix ++ "_RST_CH";
            reset_write(C, name, field, 1);
            const asserted = reset_readback(dir, 1, limit);
            reset_write(C, name, field, 0);
            const cleared = reset_readback(dir, 0, limit);
            if (!asserted or !cleared) return error.Fault;
        }

        fn reset_write(comptime C: type, comptime name: []const u8, comptime field: []const u8, value: u1) void {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            C.set(name, field, value);
        }

        pub fn quiesce(self: *Self) PairError!Snapshots {
            guard.require_primary();
            var captured: Snapshots = .{};
            {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                inline for (directions) |dir| {
                    const C = channel(dir);
                    if (self.armed[@backingInt(dir)]) C.set(C.prefix ++ "_LINK", C.prefix ++ "LINK_STOP_CH", @as(u1, 1));
                }
            }
            inline for (directions) |dir| if (self.armed[@backingInt(dir)]) try wait_park(dir);
            inline for (directions) |dir| {
                const slot = @backingInt(dir);
                if (self.armed[slot]) {
                    const C = channel(dir);
                    captured.before[slot] = events(dir);
                    try reset_checked(dir, 2048);
                    try wait_park(dir);
                    const cs = microzig.interrupt.enter_critical_section();
                    defer cs.leave();
                    C.disconnect();
                    C.direction_baseline();
                    if (!configured_baseline(dir)) return error.Fault;
                    captured.after[slot] = events(dir);
                    C.clear_events();
                    self.armed[slot] = false;
                }
            }
            asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
            return captured;
        }

        pub fn release(self: *Self) PairError!void {
            guard.require_primary();
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            inline for (directions) |dir| try self.preflight(dir);
            inline for (directions) |dir| {
                const token = &self.tokens[@backingInt(dir)];
                state.channels.release(index, dir, token) catch unreachable;
                state.routes.release(token);
            }
            if (state.channels.count == 0) state.clock.deinit() catch unreachable;
        }
    };
}
