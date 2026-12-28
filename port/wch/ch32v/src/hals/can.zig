//! Interrupt-driven CAN 2.0 for CH32V20x and CH32V30x.
//! Keep the instance and its receive storage stationary until deinit succeeds.
//! To receive buffered frames after normal deinit, retain the unchanged
//! receive storage until the frames are drained or a later init replaces it.
//! If you release or reuse that storage earlier, abandon those detached reads.
//! Start HAL time before using CAN.
//! Call the API from one foreground context. Configure GPIO and AFIO routing
//! before using a physical bus (RM §10.2.11). Silent loopback needs no pins.
const std = @import("std");
const microzig = @import("microzig");
const time = microzig.drivers.time;
const hal_time = @import("time.zig");
const clocks = @import("clocks.zig");
const mode_request = @import("can_mode_request.zig");
const Claim = @import("claim.zig").Claim;
const irq_share = @import("irq_share.zig");
const protocol = @import("can_protocol.zig");
const resources = @import("can_resources.zig");
const rcc_gate = @import("rcc_gate.zig");
const gates = @import("can_gates.zig");
const variant = @import("variant").chip;
const peripherals = microzig.chip.peripherals;
const irq = microzig.cpu.interrupt;

pub const Identifier = protocol.Identifier;
pub const Frame = protocol.Frame;
pub const Timing = protocol.Timing;
pub const Filter = protocol.Filter;
pub const ErrorState = protocol.ErrorState;
pub const Use = resources.Use;
pub const Controller = resources.Controller;
pub const has_can2 = (variant == .v30x_d8c or variant == .v307);

pub const Config = struct {
    timing: Timing,
    mode: enum { normal, silent, loopback, silent_loopback } = .normal,
    auto_bus_off_recovery: bool = false,
    auto_retransmit: bool = true,
    tx_order: enum { identifier, request } = .identifier,
    rx_overflow: enum { discard_new, overwrite_last } = .discard_new,
    wake_on_bus: bool = false,
    run_in_debug: bool = false,
};

pub const Error = error{ Timeout, Busy, BusOff, NoMailbox, RxOverrun, InvalidFilter, InvalidDlc, InvalidTiming, InvalidRing, ClockUnavailable, NotStarted, Faulted };
pub const ErrorCounters = struct { tec: u8, rec: u8, lec: u3 };
pub const TxResult = protocol.TxResult;
pub const TxTicket = struct { controller: Controller, mailbox: u2, sequence: u64 };

const Slot = struct {
    sequence: u64 = 0,
    state: union(enum) {
        free,
        queued: bool, // An abort was requested.
        done: TxResult,
    } = .free,
};

const can1_irqs = [_]microzig.cpu.Interrupt{ .USB_HP_CAN1_TX, .USB_LP_CAN1_RX0, .CAN1_RX1, .CAN1_SCE };
const can2_irqs = if (has_can2)
    [_]microzig.cpu.Interrupt{ .CAN2_TX, .CAN2_RX0, .CAN2_RX1, .CAN2_SCE }
else
    [0]microzig.cpu.Interrupt{};

var can2_service: ?irq_share.Service = null;

/// CAN1_RX1 and CAN1_SCE. Vectors 35 and 36 run `irq_share.dispatch`.
pub fn can1_interrupt() callconv(microzig.cpu.riscv_calling_convention) void {
    if (irq_share.service(.can1)) |service| service();
}

pub fn can2_interrupt() callconv(microzig.cpu.riscv_calling_convention) void {
    if (can2_service) |service| service();
}

pub fn Instance(comptime controller: Controller) type {
    if (controller == .can2 and !has_can2) @compileError("This CH32V target has no CAN2");
    const reg = if (controller == .can1) peripherals.CAN1 else peripherals.CAN2;
    const vectors = if (controller == .can1) can1_irqs else can2_irqs;
    // RM §21.2.2 reserves 128 bytes per controller, and §24.7.19
    // places the second controller at bank 14 on the dual-CAN parts.
    const banks_per_controller = 14;
    const filter_first = if (controller == .can1) 0 else banks_per_controller;
    const filter_end = filter_first + banks_per_controller;

    return struct {
        const Self = @This();
        const InitTarget = enum { entered, active, asleep, awake };

        var claim: Claim = .{};
        var owner: ?*Self = null;
        var sequence: u64 = 0;

        config: Config = undefined,
        slots: [3]Slot = @splat(.{}),
        ring: []Frame = &.{},
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,
        rx_overrun: u32 = 0,
        state: ErrorState = .active,
        errors: protocol.ErrorLatch = .{},
        phase: enum { detached, attached, faulted } = .detached,
        // Only the BOFF observation is retryable. No mode request remains pending.
        awaiting_bus_recovery: bool = false,

        pub fn init(self: *Self, config: Config, filters: []const Filter, rx_ring: []Frame) Error!void {
            comptime {
                if (resources.use == .none or (controller == .can2 and resources.use != .can2))
                    @compileError("Declare pub const ch32v_can: microzig.hal.can.Use = .can1 or .can2 in the firmware root");
            }
            if (!clocks.is_ready()) return error.ClockUnavailable;
            try self.check_fault();
            try claim.acquire();
            errdefer if (self.phase != .faulted) claim.release();

            if (filters.len > filter_end - filter_first) return error.InvalidFilter;
            if (rx_ring.len == 0) return error.InvalidRing;
            const pclk = try admit_clock(config.timing);

            gates.acquire(controller);
            errdefer if (self.phase != .faulted) gates.release(controller);
            mask_vectors();
            errdefer if (controller == .can1) irq_share.detach(.can1);
            intenr.write(0);
            const budget_us = std.math.divCeil(u64, @as(u64, config.timing.divisor()) * 331_000_000, pclk) catch unreachable;
            const handshake_timeout: time.Duration = .from_us(@max(1000, budget_us));
            const enter_deadline = hal_time.deadline_after_admitted(handshake_timeout);
            try self.request_mode(.{ .SLEEP = 0, .INRQ = 1 }, .{ .deadline = enter_deadline }, .unchanged, 0);
            self.* = .{ .config = config, .ring = rx_ring, .phase = .attached };
            try self.wait_mode(.entered, enter_deadline);
            reg.CTLR.modify(.{
                .DBF = @intFromBool(!config.run_in_debug),
                .TTCM = 0,
                .ABOM = @intFromBool(config.auto_bus_off_recovery),
                .AWUM = @intFromBool(config.wake_on_bus),
                .NART = @intFromBool(!config.auto_retransmit),
                .RFLM = @intFromBool(config.rx_overflow == .discard_new),
                .TXFP = @intFromBool(config.tx_order == .request),
            });
            reg.BTIMR.write(.{
                .BRP = config.timing.brp,
                .TS1 = config.timing.ts1,
                .TS2 = config.timing.ts2,
                .SJW = config.timing.sjw,
                .SILM = @intFromBool(config.mode == .silent or config.mode == .silent_loopback),
                .LBKM = @intFromBool(config.mode == .loopback or config.mode == .silent_loopback),
            });
            clear_stale();
            program_filters(filters);

            const leave_deadline = hal_time.deadline_after_admitted(handshake_timeout);
            try self.request_mode(.{ .INRQ = 0 }, .{ .deadline = leave_deadline }, .faulted, 0);
            try self.wait_mode(.active, leave_deadline);

            owner = self;
            if (controller == .can1) irq_share.attach(.can1, dispatch) else can2_service = dispatch;
            inline for (vectors) |vector| {
                if (owns_pfic(vector)) irq.clear_pending(vector);
            }
            intenr.write(intenr.bits(.{
                .TMEIE = 1,
                .FMPIE0 = 1,
                .FFIE0 = 1,
                .FOVIE0 = 1,
                .FMPIE1 = 1,
                .FFIE1 = 1,
                .FOVIE1 = 1,
                .EWGIE = 1,
                .EPVIE = 1,
                .BOFIE = 1,
                .LECIE = 1,
                .ERRIE = 1,
                .WKUIE = 1,
                .SLKIE = 1,
            }));
            clocks.note_claim();
            unmask_vectors();
        }

        pub fn transmit(self: *Self, frame: Frame) Error!TxTicket {
            const cs = ServiceCriticalSection.enter();
            defer cs.leave();

            try self.check_fault();
            if (self.phase == .detached) return error.NotStarted;
            const status = reg.STATR.read();
            const control = reg.CTLR.read();
            if (status.INAK != 0 or status.SLAK != 0 or control.INRQ != 0 or control.SLEEP != 0)
                return error.NotStarted;
            if (reg.ERRSR.read().BOFF != 0) return error.BusOff;
            // A new transmission can fail in a new bus-off episode, even
            // when the caller never retried recover after an earlier timeout.
            self.awaiting_bus_recovery = false;
            const data = try frame.pack_data();
            const available = reg.TSTATR.raw >> 26;

            inline for (0..3) |i| {
                if (self.slots[i].state == .free and available & (1 << i) != 0) {
                    sequence +%= 1;
                    self.slots[i] = .{ .sequence = sequence, .state = .{ .queued = false } };
                    indexed_register("TXMIR", i).write_raw(frame.id.pack(frame.remote));
                    indexed_register("TXMDTR", i).write_raw(frame.dlc);
                    indexed_register("TXMDLR", i).write_raw(data[0]);
                    indexed_register("TXMDHR", i).write_raw(data[1]);
                    indexed_register("TXMIR", i).write_raw(frame.id.pack(frame.remote) | 1);
                    return .{ .controller = controller, .mailbox = i, .sequence = sequence };
                }
            }
            return error.NoMailbox;
        }

        pub fn poll_transmit(self: *Self, ticket: TxTicket) error{Faulted}!?TxResult {
            const cs = ServiceCriticalSection.enter();
            defer cs.leave();

            try self.check_fault();

            const slot = self.ticket_slot(ticket) orelse return null;
            return switch (slot.state) {
                .done => |result| blk: {
                    slot.state = .free;
                    break :blk result;
                },
                else => null,
            };
        }

        pub fn abort(self: *Self, ticket: TxTicket) error{Faulted}!void {
            const cs = ServiceCriticalSection.enter();
            defer cs.leave();

            try self.check_fault();

            if (self.phase == .detached) return;
            const slot = self.ticket_slot(ticket) orelse return;
            abort_slot(ticket.mailbox, slot);
        }

        fn ticket_slot(self: *Self, ticket: TxTicket) ?*Slot {
            if (ticket.controller != controller or ticket.mailbox >= self.slots.len) return null;
            const slot = &self.slots[ticket.mailbox];
            return if (slot.sequence == ticket.sequence) slot else null;
        }

        /// After normal deinit, reads still use the supplied receive storage
        /// until the retained frames are drained. Keep it valid and unchanged
        /// for these reads, or abandon them before reusing the storage.
        pub fn receive(self: *Self) Error!?Frame {
            const cs = ServiceCriticalSection.enter();
            defer cs.leave();

            try self.check_fault();

            if (self.phase == .attached) {
                try protocol.check_receive_overrun(&self.rx_overrun, .{ fifo_reg(0), fifo_reg(1) });
            } else {
                try protocol.check_receive_overrun(&self.rx_overrun, .{});
            }
            if (self.count == 0) return null;
            const frame = self.ring[self.tail];
            self.tail = next(self.tail, self.ring.len);
            self.count -= 1;
            if (self.phase == .attached) {
                intenr.update(intenr.bits(.{ .FMPIE0 = 1, .FMPIE1 = 1 }), 0);
            } else if (self.count == 0) {
                self.ring = &.{};
            }
            return frame;
        }

        pub fn error_state(self: *Self) error{Faulted}!ErrorState {
            const cs = ServiceCriticalSection.enter();
            defer cs.leave();

            try self.check_fault();

            // A transition out of a fault state need not assert an error IRQ.
            return if (self.phase == .attached) protocol.state_from_status(reg.ERRSR.raw) else self.state;
        }

        pub fn error_counters(self: *Self) error{Faulted}!ErrorCounters {
            const cs = ServiceCriticalSection.enter();
            defer cs.leave();

            try self.check_fault();

            if (self.phase == .detached) return .{ .tec = 0, .rec = 0, .lec = self.errors.take() };
            const status: @TypeOf(reg.ERRSR.read()) = @bitCast(self.capture_error());
            return .{ .tec = status.TEC, .rec = status.REC, .lec = self.errors.take() };
        }

        pub fn recover(self: *Self, deadline: time.Deadline) Error!void {
            try self.check_fault();
            if (self.phase == .detached or reg.CTLR.read().SLEEP != 0 or reg.STATR.read().SLAK != 0)
                return error.NotStarted;

            if (reg.ERRSR.read().BOFF == 0) {
                self.awaiting_bus_recovery = false;
                return;
            }
            if (reg.STATR.read().INAK != 0) return;

            if (!hal_time.is_usable()) return error.ClockUnavailable;
            const wait: Wait = .{ .deadline = deadline };
            if (!self.config.auto_bus_off_recovery and !self.awaiting_bus_recovery) {
                mask_vectors();
                defer self.end_masked();

                try self.wait_tx(true, wait);
                try self.request_mode(.{ .INRQ = 1 }, wait, .unchanged, 0);
                try self.wait_mode(.entered, deadline);
                self.service_events();
                try self.request_mode(.{ .INRQ = 0 }, wait, .faulted, 0);
                try self.wait_mode(.active, deadline);
                self.awaiting_bus_recovery = true;
            }
            try hal_time.wait_until_ready({}, bus_recovered, wait, Wait.sample, null);
            self.awaiting_bus_recovery = false;
        }

        pub fn sleep(self: *Self, deadline: time.Deadline) Error!void {
            try self.check_fault();
            if (self.phase == .detached) return;
            if (!hal_time.is_usable()) return error.ClockUnavailable;
            mask_vectors();
            defer self.end_masked();

            if (reg.STATR.read().SLAK != 0 and reg.CTLR.read().SLEEP != 0) return;
            const wait: Wait = .{ .deadline = deadline };
            self.wait_tx(reg.ERRSR.read().BOFF != 0, wait) catch |err| {
                if (err == error.Timeout) self.abort_all();
                return err;
            };
            try self.request_mode(.{ .SLEEP = 1, .INRQ = 0 }, wait, .unchanged, wake_sleep_flags);
            try self.wait_mode(.asleep, deadline);
            self.service_events();
        }

        pub fn wake(self: *Self, deadline: time.Deadline) Error!void {
            try self.check_fault();
            if (self.phase == .detached or reg.CTLR.read().SLEEP == 0 and reg.STATR.read().SLAK == 0) return;
            if (!hal_time.is_usable()) return error.ClockUnavailable;

            mask_vectors();
            defer self.end_masked();
            try self.request_mode(.{ .SLEEP = 0 }, .{ .deadline = deadline }, .unchanged, 0);
            try self.wait_mode(.awake, deadline);
            self.service_events();
        }

        pub fn deinit(self: *Self, deadline: time.Deadline) Error!void {
            switch (self.phase) {
                .detached => return,
                .faulted => {
                    reset_controller();
                    self.detach();
                    self.* = .{};
                    return;
                },
                .attached => {},
            }

            if (!hal_time.is_usable()) {
                mask_vectors();
                reset_controller();
                self.detach();
                self.* = .{};
                return error.ClockUnavailable;
            }
            mask_vectors();
            errdefer if (controller == .can1 and self.phase == .faulted) irq_share.detach(.can1);
            const wait: Wait = .{ .deadline = deadline };
            self.wait_tx(true, wait) catch |err| {
                self.phase = .faulted;
                return err;
            };
            try self.request_mode(.{ .SLEEP = 0, .INRQ = 1, .AWUM = 0 }, wait, .faulted, 0);
            try self.wait_mode(.entered, deadline);
            self.service_events();
            // No producer can add frames after INAK. Count any that cannot fit.
            inline for (0..2) |fifo| {
                const status = fifo_reg(fifo);
                const pending = status.raw & 3;
                self.rx_overrun +|= pending;
                for (0..pending) |_| status.write_raw(fifo_release);
            }

            program_filters(null);
            try self.request_mode(.{ .SLEEP = 1, .INRQ = 0 }, wait, .faulted, wake_sleep_flags);
            try self.wait_mode(.asleep, deadline);
            self.detach();
        }

        fn detach(self: *Self) void {
            // The register, not the accessor: a detach that ends masked leaves it 0.
            reg.INTENR.write_raw(0);
            reg.STATR.write_raw(status_flags);
            inline for (vectors) |vector| {
                if (owns_pfic(vector)) irq.clear_pending(vector);
            }
            if (controller == .can1) irq_share.detach(.can1) else can2_service = null;
            owner = null;
            self.phase = .detached;
            if (self.count == 0) self.ring = &.{};
            self.awaiting_bus_recovery = false;
            gates.release(controller);
            claim.release();
        }

        fn check_fault(self: *const Self) error{Faulted}!void {
            if (self.phase == .faulted) return error.Faulted;
        }

        fn request_mode(
            self: *Self,
            fields: anytype,
            wait: Wait,
            comptime on_expiry: enum { unchanged, faulted },
            comptime clear_flags: u32,
        ) WaitError!void {
            const cs = ServiceCriticalSection.enter();
            defer cs.leave();
            const stop = wait.request_tick_limit() catch |err| {
                if (on_expiry == .faulted) self.phase = .faulted;
                return err;
            };

            const rates = clocks.try_get_freqs() orelse {
                if (on_expiry == .faulted) self.phase = .faulted;
                return error.ClockUnavailable;
            };
            const hclk_per_pclk1 = rates.hclk / rates.pclk1;

            // Prepare the write before comparing the running counter. Only
            // the comparison and branch remain between the sample and write.
            var control = reg.CTLR.read();
            inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field| {
                @field(control, field) = @field(fields, field);
            }
            if (clear_flags != 0) reg.STATR.write_raw(clear_flags);
            const Writer = struct {
                control: @TypeOf(reg.CTLR.read()),

                pub fn write_before(writer: @This(), limit: ?u64) bool {
                    const tick = limit orelse {
                        reg.CTLR.write(writer.control);
                        return true;
                    };
                    if (comptime hal_time.uses_tim2()) {
                        if (hal_time.get_ticks() >= tick) return false;
                        reg.CTLR.write(writer.control);
                        return true;
                    }
                    const pfic = peripherals.PFIC;
                    // RM §9.5.5.3–4. A rollover retries the whole snapshot.
                    // Keep the low-word sample, comparisons and store in
                    // one sequence so Debug cannot insert stack traffic.
                    const written = asm volatile (
                        \\1: lw t0, 0(%[high])
                        \\   lw t1, 0(%[low])
                        \\   lw t2, 0(%[high])
                        \\   bne t0, t2, 1b
                        \\   bltu %[limit_high], t0, 2f
                        \\   bltu t0, %[limit_high], 3f
                        \\   bgeu t1, %[limit_low], 2f
                        \\3: sw %[control], 0(%[register])
                        \\   li %[written], 1
                        \\   j 4f
                        \\2: li %[written], 0
                        \\4:
                        : [written] "=r" (-> u32),
                        : [high] "r" (&pfic.STK_CNTH),
                          [low] "r" (&pfic.STK_CNTL),
                          [limit_high] "r" (@as(u32, @truncate(tick >> 32))),
                          [limit_low] "r" (@as(u32, @truncate(tick))),
                          [control] "r" (@as(u32, @bitCast(writer.control))),
                          [register] "r" (&reg.CTLR),
                        : .{ .t0 = true, .t1 = true, .t2 = true, .memory = true });
                    return written != 0;
                }
            };
            const writer: Writer = .{ .control = control };
            const issued = if (comptime hal_time.uses_tim2()) blk: {
                const budget = (@as(u64, 32 + 8 * hclk_per_pclk1) * hal_time.tick_hz() + rates.hclk - 1) / rates.hclk;
                break :blk if (writer.write_before(if (stop) |tick| tick -| budget else null)) {} else error.Timeout;
            } else mode_request.issue(stop, hclk_per_pclk1, writer);
            issued catch |err| {
                if (on_expiry == .faulted) self.phase = .faulted;
                return err;
            };
        }

        // Call with controller vectors masked. A failed request keeps them masked.
        fn wait_mode(self: *Self, target: InitTarget, deadline: time.Deadline) WaitError!void {
            hal_time.wait_until_ready(target, status_ready, Wait{ .deadline = deadline }, Wait.sample, null) catch |err| {
                self.phase = .faulted;
                return err;
            };
        }

        fn status_ready(target: InitTarget) error{}!bool {
            const status = reg.STATR.read();
            return switch (target) {
                .entered => status.INAK != 0 and status.SLAK == 0,
                .active => status.INAK == 0 and status.SLAK == 0,
                // The flags were cleared before the request. WKUI can
                // prove entry if AWUM has already cleared SLAK and SLAKI.
                .asleep => status.SLAK != 0 or status.SLAKI != 0 or status.WKUI != 0,
                .awake => status.SLAK == 0,
            };
        }

        fn bus_recovered(_: void) error{}!bool {
            return reg.ERRSR.read().BOFF == 0;
        }

        fn wait_tx(self: *Self, cancel: bool, wait: Wait) WaitError!void {
            try wait.before_poll();
            if (cancel) self.abort_all();
            try hal_time.wait_until_ready(self, tx_ready, wait, Wait.sample, null);
        }

        fn tx_ready(self: *Self) error{}!bool {
            self.service_events();
            for (self.slots) |slot| {
                if (slot.state == .queued) return false;
            }
            return true;
        }

        fn abort_all(self: *Self) void {
            for (&self.slots, 0..) |*slot, i| abort_slot(i, slot);
        }

        fn abort_slot(mailbox: usize, slot: *Slot) void {
            const abort_bit = @as(u32, 0x80) << @as(u5, @intCast(8 * mailbox));
            const complete_bit = abort_bit >> 7;
            if (slot.state == .queued and !slot.state.queued and reg.TSTATR.raw & complete_bit == 0) {
                slot.state.queued = true;
                reg.TSTATR.write_raw(abort_bit);
            }
        }

        /// PFIC masking for the controller's own vectors; on 35 and 36, which CAN1 shares with
        /// USBD, CAN1 masks its source instead ("Shared vectors" in
        /// docs/design/ch32v-peripherals.md).
        fn mask_vectors() void {
            inline for (vectors) |vector| {
                if (owns_pfic(vector)) irq.disable(vector);
            }
            if (controller == .can1) irq_share.can1_intenr.mask(&reg.INTENR);
            asm volatile ("" ::: .{ .memory = true });
        }

        fn unmask_vectors() void {
            asm volatile ("" ::: .{ .memory = true });
            if (controller == .can1) irq_share.can1_intenr.unmask(&reg.INTENR);
            inline for (vectors) |vector| {
                if (owns_pfic(vector)) irq.enable(vector);
            }
        }

        /// Ends a masked interval. A fault leaves the source masked, INTENR 0 and, for CAN1,
        /// its `irq_share` slot empty, so line 36 stays USBD's.
        fn end_masked(self: *const Self) void {
            if (self.phase != .faulted) {
                unmask_vectors();
            } else if (controller == .can1) {
                irq_share.detach(.can1);
            }
        }

        /// Whether the controller writes this vector's PFIC enable and pending bits: every
        /// vector but the two CAN1 shares with USBD, which `irq_share` owns. Decided at compile
        /// time, so no name comparison reaches the image.
        fn owns_pfic(comptime vector: microzig.cpu.Interrupt) bool {
            return comptime (controller == .can2 or irq_share.can1_own_vector(@tagName(vector)));
        }

        /// Every INTENR write but the detach's. CAN1's go through `irq_share.can1_intenr`,
        /// whose saved copy holds them while CAN1 is masked.
        const intenr = struct {
            fn bits(comptime fields: anytype) u32 {
                var value: @TypeOf(reg.INTENR).underlying_type = @bitCast(@as(u32, 0));
                inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |field| {
                    @field(value, field) = @field(fields, field);
                }
                return @bitCast(value);
            }

            fn write(raw: u32) void {
                if (controller == .can1)
                    irq_share.can1_intenr.write(&reg.INTENR, raw)
                else
                    reg.INTENR.write_raw(raw);
            }

            fn update(set: u32, clear: u32) void {
                if (controller == .can1)
                    irq_share.can1_intenr.update(&reg.INTENR, set, clear)
                else
                    reg.INTENR.write_raw((reg.INTENR.raw & ~clear) | set);
            }
        };

        fn dispatch() void {
            // QingKe permits nesting. All four vectors can service both FIFOs.
            const cs = ServiceCriticalSection.enter();
            defer cs.leave();
            if (owner) |self| self.service_events();
        }

        fn service_events(self: *Self) void {
            const tx = reg.TSTATR.raw;
            for (&self.slots, 0..) |*slot, i| {
                const result = protocol.tx_completion(tx, i) orelse continue;
                if (slot.state == .queued) slot.state = .{ .done = result };
                reg.TSTATR.write_raw(protocol.tx_clear_mask(i));
            }

            self.drain_fifo(0);
            self.drain_fifo(1);

            self.state = protocol.state_from_status(self.capture_error());
            reg.STATR.write_raw(reg.STATR.raw & wake_sleep_flags);
        }

        fn capture_error(self: *Self) u32 {
            const cs = ServiceCriticalSection.enter();
            defer cs.leave();
            if (reg.STATR.raw & error_interrupt == 0) return reg.ERRSR.raw;

            const first = reg.ERRSR.raw;
            self.errors.before_acknowledgement(first);
            reg.STATR.write_raw(error_interrupt);
            const errors = reg.ERRSR.raw;
            self.errors.after_acknowledgement(first, errors, reg.STATR.raw & error_interrupt != 0);
            return errors;
        }

        fn drain_fifo(self: *Self, comptime fifo: usize) void {
            const status = fifo_reg(fifo);
            const latched = status.raw;
            protocol.capture_receive_overrun(&self.rx_overrun, status, latched);

            // At most the FIFO depth per visit. New arrivals retrigger the vector.
            for (0..3) |_| {
                if (status.raw & 3 == 0) break;
                if (self.count == self.ring.len) {
                    if (fifo == 0)
                        intenr.update(0, intenr.bits(.{ .FMPIE0 = 1 }))
                    else
                        intenr.update(0, intenr.bits(.{ .FMPIE1 = 1 }));
                    break;
                }
                self.ring[self.head] = Frame.unpack(
                    indexed_register("RXMIR", fifo).raw,
                    @truncate(indexed_register("RXMDTR", fifo).raw),
                    indexed_register("RXMDLR", fifo).raw,
                    indexed_register("RXMDHR", fifo).raw,
                );
                status.write_raw(fifo_release);
                self.head = next(self.head, self.ring.len);
                self.count += 1;
            }
            if (latched & fifo_full != 0) status.write_raw(protocol.rx_clear_mask(fifo_full));
        }

        fn reset_controller() void {
            const cs = ServiceCriticalSection.enter();
            defer cs.leave();

            // RM §3.4.5: each APB1 reset affects its own controller.
            // CAN1 also owns the shared filter registers (RM §24.7.19–24).
            if (controller == .can2) {
                rcc_gate.pulse_reset(.APB1PRSTR, "CAN2RST");
                program_filters(null);
            } else {
                const peer: ?PeerFilters = if (has_can2 and resources.use == .can2 and can2_service != null)
                    .save()
                else
                    null;
                rcc_gate.pulse_reset(.APB1PRSTR, "CAN1RST");
                if (peer) |filters| filters.restore();
            }
        }

        const PeerFilters = struct {
            const mask = ((@as(u32, 1) << banks_per_controller) - 1) << banks_per_controller;
            const can1 = peripherals.CAN1;
            active: u32,
            scale: u32,
            mode: u32,
            fifo: u32,
            words: [banks_per_controller][2]u32 = undefined,

            fn save() PeerFilters {
                var snapshot: PeerFilters = .{
                    .active = can1.FWR.raw & mask,
                    .scale = can1.FSCFGR.raw & mask,
                    .mode = can1.FMCFGR.raw & mask,
                    .fifo = can1.FAFIFOR.raw & mask,
                };
                for (&snapshot.words, banks_per_controller..) |*words, index| {
                    words.* = .{ filter_register(.first, index).raw, filter_register(.second, index).raw };
                }
                return snapshot;
            }

            fn restore(snapshot: PeerFilters) void {
                can1.FCTLR.modify(.{ .FINIT = 1, .CAN2SB = banks_per_controller });
                for (snapshot.words, banks_per_controller..) |words, index| {
                    filter_register(.first, index).write_raw(words[0]);
                    filter_register(.second, index).write_raw(words[1]);
                }
                can1.FSCFGR.write_raw(snapshot.scale);
                can1.FMCFGR.write_raw(snapshot.mode);
                can1.FAFIFOR.write_raw(snapshot.fifo);
                can1.FWR.write_raw(snapshot.active);
                can1.FCTLR.modify(.{ .FINIT = 0 });
            }
        };

        fn filter_register(comptime word: enum { first, second }, index: usize) @TypeOf(
            if (word == .first) &peripherals.CAN1.F0R1 else &peripherals.CAN1.F0R2,
        ) {
            const first_bank = if (word == .first) &peripherals.CAN1.F0R1 else &peripherals.CAN1.F0R2;
            return @ptrFromInt(@intFromPtr(first_bank) + index * 8);
        }

        fn program_filters(requested: ?[]const Filter) void {
            const filters = if (requested) |list| (if (list.len == 0) &.{Filter.accept_all} else list) else &.{};
            const can1 = peripherals.CAN1;
            const bank_mask = ((@as(u32, 1) << filter_end) - 1) & ~((@as(u32, 1) << filter_first) - 1);
            const preserve_mask = if (has_can2 and resources.use == .can2) ~bank_mask else 0;

            // RM §24.7.19–23: only the split CAN1/CAN2 block uses banks 14–27.
            if (has_can2) {
                can1.FCTLR.modify(.{ .FINIT = 1, .CAN2SB = banks_per_controller });
            } else {
                can1.FCTLR.modify(.{ .FINIT = 1 });
            }
            const active = can1.FWR.raw & preserve_mask;
            can1.FWR.write_raw(active);
            var scale = can1.FSCFGR.raw & preserve_mask;
            var mode = can1.FMCFGR.raw & preserve_mask;
            var fifo = can1.FAFIFOR.raw & preserve_mask;
            var enabled: u32 = 0;
            const copy = filters.len != 0 and needs_filter_copy();
            for (filters, filter_first..) |filter, index| {
                const bank = @as(u32, 1) << @as(u5, @intCast(index));
                const encoded = filter.encode();
                filter_register(.first, index).write_raw(encoded.words[0]);
                filter_register(.second, index).write_raw(encoded.words[1]);
                if (copy) copy_filter_memory();
                if (encoded.wide) scale |= bank;
                if (encoded.list) mode |= bank;
                if (filter.fifo == .fifo1) fifo |= bank;
                enabled |= bank;
            }
            can1.FSCFGR.write_raw(scale);
            can1.FMCFGR.write_raw(mode);
            can1.FAFIFOR.write_raw(fifo);
            can1.FWR.write_raw(active | enabled);
            can1.FCTLR.modify(.{ .FINIT = 0 });
        }

        fn clear_stale() void {
            inline for (0..3) |i| reg.TSTATR.write_raw(protocol.tx_clear_mask(i));
            inline for (0..2) |fifo| {
                const status = fifo_reg(fifo);
                const pending = status.raw & 3;
                for (0..pending) |_| status.write_raw(fifo_release);
                status.write_raw(protocol.rx_clear_mask(0xff));
            }
            reg.STATR.write_raw(status_flags);
            reg.ERRSR.write_raw(7 << 4);
        }

        fn fifo_reg(comptime fifo: usize) @TypeOf(indexed_register("RFIFO", fifo)) {
            return indexed_register("RFIFO", fifo);
        }

        fn indexed_register(comptime name: []const u8, comptime i: usize) @TypeOf(&@field(reg.*, register_name(name, i))) {
            return &@field(reg.*, register_name(name, i));
        }
    };
}

// The CH32V CSR operations mask IRQs in hardware. The compiler barriers
// also keep ordinary slot and ring accesses within the masked interval.
const ServiceCriticalSection = struct {
    inner: microzig.interrupt.CriticalSection,

    fn enter() ServiceCriticalSection {
        const cs = microzig.interrupt.enter_critical_section();
        asm volatile ("" ::: .{ .memory = true });
        return .{ .inner = cs };
    }

    fn leave(self: ServiceCriticalSection) void {
        asm volatile ("" ::: .{ .memory = true });
        self.inner.leave();
    }
};

// Adapt the shared polling helper to reject disabled deadlines and a
// SysTick configuration which cannot serve as a monotonic HCLK timebase.
const WaitError = error{ Timeout, ClockUnavailable };
const Wait = struct {
    deadline: time.Deadline,

    fn sample() error{ClockUnavailable}!time.Absolute {
        if (!hal_time.is_running()) return error.ClockUnavailable;
        return hal_time.get_time_since_boot();
    }

    pub fn check(self: Wait, at: error{ClockUnavailable}!time.Absolute) WaitError!void {
        if (!self.deadline.can_be_reached()) return error.Timeout;
        try self.deadline.check(try at);
    }

    fn request_tick_limit(self: Wait) WaitError!?u64 {
        if (!hal_time.is_running()) return error.ClockUnavailable;
        if (!self.deadline.can_be_reached()) return error.Timeout;
        return hal_time.boot_tick_limit(self.deadline);
    }

    fn before_poll(self: Wait) WaitError!void {
        try self.check(sample());
    }
};

fn register_name(comptime name: []const u8, comptime i: usize) []const u8 {
    return std.fmt.comptimePrint("{s}{d}", .{ name, i });
}

fn next(index: usize, len: usize) usize {
    return if (index + 1 == len) 0 else index + 1;
}

// RM §24.7.4: independent FIFO flags and mailbox release.
const fifo_full = 1 << 3;
const fifo_release = 1 << 5;
const wake_sleep_flags = 0x18; // RM §24.7.2: WKUI and SLAKI.
const error_interrupt = 1 << 2; // RM §24.7.2: ERRI.
const status_flags = wake_sleep_flags | error_interrupt;

// WCH CH32V20x EVT SDK, ch32v20x_can.c CAN_FilterInit. The probe and
// revision register are undocumented and intentionally limited to SDK variants.
fn needs_filter_copy() bool {
    const Word = microzig.mmio.Mmio(u32);
    switch (variant) {
        .v203_d6 => {
            const revision: *volatile Word = @ptrFromInt(0x40022030);
            return revision.raw & 0x0f00_0000 == 0;
        },
        .v203_d8 => return rcc_gate.with_bits(.AHBPCENR, 1 << 17, probe_filter_memory),
        else => return false,
    }
}

fn probe_filter_memory() bool {
    const probe: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(0x400250a0);
    probe.write_raw(0x55aa_aa55);
    return probe.raw != 0x55aa_aa55;
}

fn copy_filter_memory() void {
    const HalfWord = microzig.mmio.Mmio(u16);
    for (0..64) |i| {
        const source: *volatile HalfWord = @ptrFromInt(0x40006000 + 768 + 4 * i);
        const destination: *volatile HalfWord = @ptrFromInt(0x40006000 + 512 + 4 * i);
        destination.write_raw(source.raw);
    }
}

fn admit_clock(timing: Timing) error{ InvalidTiming, ClockUnavailable }!u32 {
    if (!hal_time.is_usable()) return error.ClockUnavailable;
    const rates = clocks.try_get_freqs() orelse return error.ClockUnavailable;
    const pclk = rates.pclk1;
    if (!timing.valid() or pclk == 0 or pclk > @as(u64, timing.divisor()) * 1_000_000)
        return error.InvalidTiming;
    return pclk;
}

test "CAN admission reports a stopped timebase before reading an unknown warm HSE rate" {
    microzig.chip.peripherals.RCC.CFGR0.modify(.{ .SW = 1 });
    try std.testing.expectError(error.ClockUnavailable, admit_clock(.{ .brp = 3, .ts1 = 12, .ts2 = 1, .sjw = 0 }));
}

test "TIM2 CAN mode deadline and mailbox sample use an admitted counter under the mask" {
    const testing = std.testing;
    try clocks.init();
    try testing.expect(hal_time.uses_tim2());
    try testing.expect(hal_time.is_usable());
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    try testing.expect(!hal_time.is_usable());
    try testing.expectError(error.ClockUnavailable, admit_clock(.{ .brp = 3, .ts1 = 12, .ts2 = 1, .sjw = 0 }));

    const wait = Wait{ .deadline = .init_absolute(.from_us(4)) };
    try testing.expectEqual(@as(?u64, 4), try wait.request_tick_limit());
    try wait.before_poll();
    peripherals.TIM2.CNT.write_raw(4);
    try testing.expectError(error.Timeout, wait.before_poll());
    try testing.expect(!microzig.interrupt.globally_enabled());
}

/// CAN1 beside a USBD stand-in on the shared lines, for the "CAN1 masking leaves the USBD
/// service running" row of docs/design/usb-device.md: the real `Instance(.can1)` against the
/// CAN1 register model (`test_microzig.zig:can1_model`) and the `irq_share` PFIC model. Both
/// critical sections, `irq_share`'s and `ServiceCriticalSection`'s, hold vector 36.
const masking_test = struct {
    const testing = std.testing;
    const model = microzig.can1_model;
    const can1 = peripherals.CAN1;
    const Can1 = Instance(.can1);
    const line36 = @backingInt(irq_share.Line.usb_lp_can1_rx0);
    const timing: Timing = .{ .brp = 3, .ts1 = 12, .ts2 = 1, .sjw = 0 };
    const config: Config = .{ .timing = timing, .mode = .silent_loopback };
    /// Every source init enables (RM §24.7.6).
    const all_sources: u32 = 0x0003_8F7F;
    const fmpie0: u32 = 1 << 1;

    const Write = struct { value: u32, masked: bool };
    const Serve = struct { masked: bool, intenr: u32, fifo0: u2 };

    var cs_depth: u32 = 0;
    /// USB latches raised and not yet served, and their totals.
    var usb_pending: u32 = 0;
    var usb_raised: u32 = 0;
    var usb_served: u32 = 0;
    var usb_served_masked: u32 = 0;
    /// A serve or CTLR write that saw line 36 disabled, or INTENR set while CAN1 was masked.
    var violations: u32 = 0;
    /// Raise a USB latch at every CTLR write: each falls inside a masked interval.
    var latch_on_control = false;
    /// Frames to deliver to FIFO 0 at the next CTLR writes.
    var arrivals: []const [4]u32 = &.{};
    /// Probe `mask_vectors` and `unmask_vectors` from their INTENR writes.
    var probe_transitions = false;
    var writes: [32]Write = undefined;
    var writes_len: usize = 0;
    var serves: [16]Serve = undefined;
    var serves_len: usize = 0;
    /// FIFO 0's count at the end of each dispatch, after CAN1's slot.
    var after_can1: [16]u2 = undefined;
    var after_can1_len: usize = 0;

    fn setup() !void {
        if (!clocks.is_ready()) try clocks.init();
        peripherals.TIM2.CNT.write_raw(0);
        peripherals.TIM2.CNT.advance_on_read = 0;
        model.reset();
        model.raise_rx0 = raise_line;
        model.on_control_write = on_control_write;
        model.on_intenr_write = on_intenr_write;
        irq_share.testing.reset();
        irq_share.testing.cs_hooks = .{ .enter = cs_enter, .leave = cs_leave, .depth = cs_level };
        irq_share.testing.after_dispatch = after_dispatch;
        irq_share.testing.hook = dispatch_end;
        microzig.interrupt.on_unmask = irq_share.testing.run_pending;
        microzig.cpu.interrupt.shared_line_writes = 0;
        cs_depth = 0;
        usb_pending = 0;
        usb_raised = 0;
        usb_served = 0;
        usb_served_masked = 0;
        violations = 0;
        latch_on_control = false;
        arrivals = &.{};
        probe_transitions = false;
        writes_len = 0;
        serves_len = 0;
        after_can1_len = 0;
        irq_share.attach(.usbd, usbd_service);
    }

    fn cs_enter() void {
        cs_depth += 1;
    }

    fn cs_leave() void {
        cs_depth -= 1;
        if (cs_level() == 0) irq_share.testing.run_pending();
    }

    /// `irq_share`'s sections and the global one both mask vector 36.
    fn cs_level() u32 {
        return cs_depth + @intFromBool(!microzig.interrupt.globally_enabled());
    }

    fn raise_line() void {
        irq_share.testing.raise(.usb_lp_can1_rx0);
    }

    /// Both sources on line 36 are level-sensitive.
    fn after_dispatch() void {
        if (usb_pending != 0 or model.rx0_asserted()) irq_share.testing.pending[line36] = true;
    }

    fn usb_latch() void {
        usb_pending += 1;
        usb_raised += 1;
        raise_line();
    }

    fn check_shared_state() void {
        if (!irq_share.testing.enabled[line36]) violations += 1;
        if (irq_share.can1_intenr.masked() and can1.INTENR.raw != 0) violations += 1;
    }

    fn usbd_service() void {
        if (usb_pending == 0) return;
        usb_pending -= 1;
        usb_served += 1;
        const masked = irq_share.can1_intenr.masked();
        if (masked) usb_served_masked += 1;
        check_shared_state();
        if (serves_len < serves.len) {
            serves[serves_len] = .{ .masked = masked, .intenr = can1.INTENR.raw, .fifo0 = model.pending(0) };
            serves_len += 1;
        }
    }

    fn dispatch_end() void {
        if (after_can1_len < after_can1.len) {
            after_can1[after_can1_len] = model.pending(0);
            after_can1_len += 1;
        }
    }

    fn on_control_write() void {
        check_shared_state();
        if (latch_on_control) usb_latch();
        if (arrivals.len != 0) {
            model.receive(0, arrivals[0]);
            arrivals = arrivals[1..];
        }
    }

    fn on_intenr_write(value: u32) void {
        const masked = irq_share.can1_intenr.masked();
        if (writes_len < writes.len) {
            writes[writes_len] = .{ .value = value, .masked = masked };
            writes_len += 1;
        }
        if (!probe_transitions) return;
        if (value == 0 and !masked) {
            // `mask_vectors`' write: a CAN1 request held until now becomes takeable, and a
            // USB latch arrives with it.
            irq_share.testing.held = false;
            usb_latch();
        } else if (masked) {
            // `unmask_vectors`' restore.
            usb_latch();
        }
    }

    fn deadline() time.Deadline {
        return hal_time.deadline_in_ms(50);
    }

    fn frame_words(id: u11) [4]u32 {
        return .{ @as(u32, id) << 21, 1, id, 0 };
    }

    /// After a call that ends unmasked or detached: INTENR holds `expected`, CAN1 is not
    /// masked, line 36 is enabled, a latch raised during the masked interval ran the USBD
    /// service, and a latch raised now runs it too.
    fn expect_settled(expected: u32, served_masked_before: u32) !void {
        try testing.expectEqual(expected, can1.INTENR.raw);
        try testing.expect(!irq_share.can1_intenr.masked());
        try testing.expect(irq_share.testing.enabled[line36]);
        try testing.expect(usb_served_masked > served_masked_before);
        try testing.expectEqual(usb_raised, usb_served);
        const served = usb_served;
        usb_latch();
        try testing.expectEqual(served + 1, usb_served);
        try testing.expectEqual(0, violations);
        try testing.expectEqual(0, microzig.cpu.interrupt.shared_line_writes);
        try testing.expectEqual(0, irq_share.testing.storms);
    }

    /// Leaves CAN1 detached whatever a failed test left, so that the next test starts clean.
    fn teardown(can: *Can1) void {
        model.ignore_init_request = false;
        model.ignore_requests = false;
        peripherals.TIM2.CNT.advance_on_read = 0;
        irq_share.testing.held = false;
        can.deinit(deadline()) catch can.deinit(deadline()) catch {};
    }

    fn expect_attached(attached: bool) !void {
        try testing.expectEqual(attached, irq_share.attached(.can1));
    }
};

test "CAN1 masking through can.zig init, recover, sleep, wake and deinit keeps the USBD service" {
    const t = masking_test;
    try t.setup();
    var can: t.Can1 = .{};
    defer t.teardown(&can);
    var ring: [4]Frame = undefined;
    t.latch_on_control = true;

    var before = t.usb_served_masked;
    try can.init(t.config, &.{}, &ring);
    try t.expect_settled(t.all_sources, before);
    try t.expect_attached(true);
    // The mask's zero, then the whole-register write, which reaches the register only at the
    // unmask: while masked it went to the saved copy alone.
    try std.testing.expectEqualSlices(t.Write, &.{
        .{ .value = 0, .masked = false },
        .{ .value = t.all_sources, .masked = true },
    }, t.writes[0..t.writes_len]);

    t.model.set_bus_off(true);
    before = t.usb_served_masked;
    try can.recover(t.deadline());
    try std.testing.expectEqual(0, peripherals.CAN1.ERRSR.read().BOFF);
    try t.expect_settled(t.all_sources, before);

    before = t.usb_served_masked;
    try can.sleep(t.deadline());
    try std.testing.expectEqual(1, peripherals.CAN1.STATR.read().SLAK);
    try t.expect_settled(t.all_sources, before);

    before = t.usb_served_masked;
    try can.wake(t.deadline());
    try std.testing.expectEqual(0, peripherals.CAN1.STATR.read().SLAK);
    try t.expect_settled(t.all_sources, before);

    before = t.usb_served_masked;
    try can.deinit(t.deadline());
    try t.expect_settled(0, before);
    try t.expect_attached(false);
}

test "CAN1 masking through can.zig keeps a full ring's FMPIE0 clear after sleep and recover" {
    const t = masking_test;
    try t.setup();
    var can: t.Can1 = .{};
    defer t.teardown(&can);
    var ring: [1]Frame = undefined;
    try can.init(t.config, &.{}, &ring);

    // The first frame fills the ring through vector 36.
    t.model.receive(0, t.frame_words(1));
    try std.testing.expectEqual(0, t.model.pending(0));

    for ([_]enum { sleep, recover }{ .sleep, .recover }, [_]u11{ 2, 3 }) |call, id| {
        // A frame arrives while CAN1 is masked, and the reconcile finds the ring full.
        const arrival = [_][4]u32{t.frame_words(id)};
        t.arrivals = &arrival;
        t.writes_len = 0;
        switch (call) {
            .sleep => try can.sleep(t.deadline()),
            .recover => {
                t.model.set_bus_off(true);
                try can.recover(t.deadline());
            },
        }
        try std.testing.expectEqual(0, t.arrivals.len);
        try std.testing.expectEqual(1, t.model.pending(0));
        // The clear reached the register only through the restore, and the restore kept it.
        try std.testing.expectEqual(0, peripherals.CAN1.INTENR.raw & t.fmpie0);
        try std.testing.expectEqualSlices(t.Write, &.{
            .{ .value = 0, .masked = false },
            .{ .value = t.all_sources & ~t.fmpie0, .masked = true },
        }, t.writes[0..t.writes_len]);
        if (call == .sleep) try can.wake(t.deadline());

        // Reading the ring sets FMPIE0 again, and the waiting frame moves in.
        const frame = (try can.receive()).?;
        try std.testing.expectEqual(Identifier{ .standard = id - 1 }, frame.id);
        try std.testing.expectEqual(0, t.model.pending(0));
        try std.testing.expectEqual(t.all_sources, peripherals.CAN1.INTENR.raw);
    }
    try std.testing.expectEqual(Identifier{ .standard = 3 }, (try can.receive()).?.id);
    try std.testing.expectEqual(0, t.violations);
    try can.deinit(t.deadline());
}

test "CAN1 masking through can.zig faulted init leaves INTENR 0 and line 36 to USBD" {
    const t = masking_test;
    try t.setup();
    var can: t.Can1 = .{};
    defer t.teardown(&can);
    var ring: [4]Frame = undefined;
    t.latch_on_control = true;
    t.model.ignore_init_request = true;
    peripherals.TIM2.CNT.advance_on_read = 50;

    const before = t.usb_served_masked;
    try std.testing.expectError(error.Timeout, can.init(t.config, &.{}, &ring));
    peripherals.TIM2.CNT.advance_on_read = 0;
    try t.expect_settled(0, before);
    try t.expect_attached(false);
    try std.testing.expectError(error.Faulted, can.sleep(t.deadline()));

    // deinit resets the faulted controller and frees it for the next init.
    try can.deinit(t.deadline());
    t.model.ignore_init_request = false;
    try can.init(t.config, &.{}, &ring);
    try std.testing.expectEqual(t.all_sources, peripherals.CAN1.INTENR.raw);
    try can.deinit(t.deadline());
    try std.testing.expectEqual(0, peripherals.CAN1.INTENR.raw);
}

test "CAN1 masking through can.zig faulted recover, sleep and wake leave INTENR 0 and line 36 to USBD" {
    const t = masking_test;
    try t.setup();
    var can: t.Can1 = .{};
    defer t.teardown(&can);
    var ring: [4]Frame = undefined;
    t.latch_on_control = true;

    for ([_]enum { recover, sleep, wake }{ .recover, .sleep, .wake }) |call| {
        try can.init(t.config, &.{}, &ring);
        try t.expect_attached(true);
        if (call == .wake) try can.sleep(t.deadline());
        if (call == .recover) t.model.set_bus_off(true);

        // The controller never answers the request, so the wait times out and faults CAN1.
        // The model's TIM2 counts no rollover, so the deadline starts from 0.
        t.model.ignore_requests = true;
        peripherals.TIM2.CNT.write_raw(0);
        peripherals.TIM2.CNT.advance_on_read = 50;
        const before = t.usb_served_masked;
        const result = switch (call) {
            .recover => can.recover(t.deadline()),
            .sleep => can.sleep(t.deadline()),
            .wake => can.wake(t.deadline()),
        };
        try std.testing.expectError(error.Timeout, result);
        peripherals.TIM2.CNT.advance_on_read = 0;
        t.model.ignore_requests = false;

        // The source stays masked at 0 and the slot is left empty: line 36 is USBD's alone.
        try t.expect_settled(0, before);
        try t.expect_attached(false);
        try std.testing.expectError(error.Faulted, can.sleep(t.deadline()));

        try can.deinit(t.deadline());
        t.model.set_bus_off(false);
    }
}

test "CAN1 masking through can.zig takes a request raised in a transition after it" {
    const t = masking_test;
    try t.setup();
    var can: t.Can1 = .{};
    defer t.teardown(&can);
    var ring: [4]Frame = undefined;
    try can.init(t.config, &.{}, &ring);

    // A CAN1 request is pending in the PFIC when `sleep` masks; the hold ends inside the
    // mask's write, and a USB latch comes with it. The unmask's restore raises another.
    irq_share.testing.held = true;
    t.model.receive(0, t.frame_words(5));
    try std.testing.expect(irq_share.testing.pending[t.line36]);
    t.serves_len = 0;
    t.after_can1_len = 0;
    t.probe_transitions = true;
    try can.sleep(t.deadline());
    t.probe_transitions = false;

    // The mask's request ran once the transition was whole: the USBD service saw CAN1 masked
    // and INTENR 0, and the dispatch skipped CAN1's service, so the frame stayed in FIFO 0
    // for the reconcile. The unmask's request ran after the restore and the flag.
    try std.testing.expectEqualSlices(t.Serve, &.{
        .{ .masked = true, .intenr = 0, .fifo0 = 1 },
        .{ .masked = false, .intenr = t.all_sources, .fifo0 = 0 },
    }, t.serves[0..t.serves_len]);
    try std.testing.expectEqual(1, t.after_can1[0]);
    try std.testing.expectEqual(Identifier{ .standard = 5 }, (try can.receive()).?.id);
    try std.testing.expectEqual(t.usb_raised, t.usb_served);
    try std.testing.expectEqual(0, t.violations);
    try can.wake(t.deadline());
    try can.deinit(t.deadline());
}
