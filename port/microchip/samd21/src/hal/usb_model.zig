//! A model of the USB controller in device mode, and of a host, for the tests of usb.zig. It follows DS 32.6.2
//! and the register descriptions in DS 32.10 to 32.15, where "DS" is DS40001882L, except where a board did something
//! else. Those places say so. Where the behavior is open, `Variant` has the possible answers.
const std = @import("std");
const usb = @import("usb.zig");

const Events = usb.Events;
const EndpointEvents = usb.EndpointEvents;
const EndpointStatus = usb.EndpointStatus;
const EndpointConfig = usb.EndpointConfig;
const PacketSize = usb.PacketSize;
const Bank = usb.Bank;

pub const endpoint_count = 4;
const guard_bytes = 4;
const guard = 0xa5;
const fastest_access = 50;
const us = 1000;

/// What the driver must not depend on.
pub const Variant = struct {
    /// What a bus reset does to `BKnRDY` and the toggles. A board clears them.
    reset: enum { clears_banks, keeps_banks, sets_banks } = .clears_banks,
    /// Whether a disabled endpoint keeps what is written to its `EPSTATUS`.
    disabled_keeps_status: bool = true,
    /// What an OUT packet that gets a STALL does to an open bank. DS 32.6.2.7 says that it is discarded. A board stores
    /// it with its length, without a completion or a move of the toggle.
    stalled_out: enum {
        /// The packet completes the bank all the same, and comes again after the halt.
        completes_bank,
        /// Its length stays in `BYTE_COUNT`.
        counted,
        discarded,
    } = .completes_bank,

    pub const all = [_]Variant{
        .{},
        .{ .reset = .keeps_banks },
        .{ .reset = .sets_banks },
        .{ .disabled_keeps_status = false },
        .{ .stalled_out = .counted },
        .{ .stalled_out = .discarded },
        .{ .reset = .sets_banks, .disabled_keeps_status = false },
    };
};

pub const Model = struct {
    variant: Variant = .{},

    // Time, in nanoseconds. Each access takes some, so the bus goes on while the driver works.
    now: u64 = 0,
    /// Half the time that an access and the instructions around it take. Other interrupts add to it.
    access_ns: u16 = fastest_access,
    masked_at: ?u64 = null,
    /// The longest time for which interrupts were masked.
    longest_mask: u64 = 0,
    unmasked_at: u64 = 0,
    /// Interrupts that have waited for the end of the mask take this long.
    pending_ns: u64 = 0,
    /// Arms of EP0 that a SETUP met while interrupts were masked.
    met_arms: usize = 0,
    accesses: usize = 0,
    action: ?struct { at: usize, function: *const fn (*Model) void } = null,
    /// The first broken rule.
    failure: ?[]const u8 = null,

    // Clocks and pads.
    bus_clock: bool = false,
    generic_clock: bool = false,
    pads_ready: bool = false,
    fault: enum { none, no_clock, reset_hangs, enable_hangs } = .none,
    /// Against a standby.
    holds: usize = 0,

    // Registers.
    enabled: bool = false,
    resets: usize = 0,
    calibrated: bool = false,
    service_levels_set: bool = false,
    descriptors_set: bool = false,
    /// By the driver since the reset. DS 32.10.1 does not agree with itself on the reset value.
    detach_written: bool = false,
    control: usb.Control = .{ .detach = true },
    address: u7 = 0,
    address_enabled: bool = false,
    frame: u11 = 0,
    events: Events = .{},
    enables: Events = .{},
    config: [endpoint_count]EndpointConfig = @splat(.{}),
    status: [endpoint_count]EndpointStatus = @splat(.{}),
    endpoint_events: [endpoint_count]EndpointEvents = @splat(.{}),
    endpoint_enables: [endpoint_count]EndpointEvents = @splat(.{}),

    // Descriptors and buffers in RAM.
    size: [endpoint_count][2]PacketSize = @splat(@splat(.{})),
    address_written: [endpoint_count][2]bool = @splat(@splat(false)),
    buffers: [endpoint_count][2][64 + guard_bytes]u8 = @splat(@splat(@splat(guard))),

    // The interrupt line in the NVIC.
    line_enabled: bool = false,
    line_pending: bool = false,
    /// How often a flag changed from 0 to 1.
    events_raised: usize = 0,

    // For the rules.
    detached_at: u64 = 0,
    attached_at: ?u64 = null,
    attachments: usize = 0,
    /// The host uses an endpoint only after the status of the SET_CONFIGURATION that opened it.
    unused: [endpoint_count][2]bool = @splat(@splat(true)),
    /// When the driver took a bank back that the controller could use.
    withdrawn_at: [endpoint_count][2]?u64 = @splat(@splat(null)),
    /// SETUP packets taken by the controller, and the one the driver has consumed.
    setups_taken: usize = 0,
    setup_consumed: usize = 0,
    armed_in: usize = 0,
    armed_out: usize = 0,
    armed_stall: usize = 0,
    /// The access that armed the last IN packet of EP0.
    armed_in_at: usize = 0,
    /// STALLs that the driver has armed on EP0.
    stalls: usize = 0,

    transaction: ?Transaction = null,
    /// Control transfers that the host has completed.
    finished_requests: usize = 0,
    host: Host = .{},

    frame_at: u64 = 0,
    /// Start of the present silence on the bus.
    idle_since: u64 = 0,
    suspend_raised: bool = false,
    /// End of the device's own resume signal.
    upstream_until: ?u64 = null,

    pub fn fail(model: *Model, rule: []const u8) void {
        if (model.failure == null) model.failure = rule;
    }

    // Time and the bus

    fn step(model: *Model) void {
        model.pass(if (model.masked_at == null) model.access_ns else fastest_access);
    }

    /// Something can happen at each of these points.
    fn pass(model: *Model, ns: u64) void {
        model.accesses += 1;
        if (model.action) |action| if (model.accesses == action.at) {
            model.action = null;
            action.function(model);
        };
        model.advance(ns);
    }

    fn register(model: *Model) void {
        if (!model.bus_clock) model.fail("register access without the bus clock");
        model.step();
    }

    pub fn advance(model: *Model, ns: u64) void {
        const end = model.now + ns;
        while (true) {
            const at = model.next_event();
            if (at > end) break;
            model.now = @max(model.now, at);
            model.run_event();
        }
        model.now = end;
    }

    pub fn is_attached(model: *const Model) bool {
        return model.enabled and !model.control.detach;
    }

    fn next_event(model: *const Model) u64 {
        const never = std.math.maxInt(u64);
        if (!model.is_attached()) return never;
        if (model.transaction) |transaction| return transaction.at;
        var at: u64 = never;
        if (model.host.has_work()) at = model.host.next_at;
        if (model.host.sends_frames) at = @min(at, model.frame_at);
        if (model.upstream_until) |until| at = @min(at, until);
        if (!model.suspend_raised) at = @min(at, model.idle_since + 3000 * us);
        if (model.control.upstream_resume and model.upstream_until == null)
            at = @min(at, model.idle_since + 5000 * us);
        return at;
    }

    fn run_event(model: *Model) void {
        if (model.transaction != null) return model.run_transaction();
        if (model.host.sends_frames and model.now >= model.frame_at) return model.start_of_frame();
        if (model.upstream_until) |until| if (model.now >= until) {
            model.upstream_until = null;
            model.control.upstream_resume = false;
            model.idle_since = model.now;
            // On a silent bus a board is suspended again at once, not after another 3 ms.
            if (model.host.answers_wakeup) model.host.resume_bus(model) else model.raise(.{ .suspended = true });
            return;
        };
        if (model.host.has_work() and model.now >= model.host.next_at) return model.host.start(model);
        if (model.control.upstream_resume and model.upstream_until == null and
            model.now >= model.idle_since + 5000 * us)
        {
            model.upstream_until = model.now + 5000 * us;
            // DS 32.6.2.14 says that this clears SUSPEND. On a board it does not.
            model.raise(.{ .wakeup = true });
            return;
        }
        if (!model.suspend_raised and model.now >= model.idle_since + 3000 * us) {
            model.suspend_raised = true;
            model.raise(.{ .suspended = true });
        }
    }

    pub fn activity(model: *Model) void {
        if (model.suspend_raised and model.upstream_until == null) model.raise(.{ .wakeup = true });
        model.suspend_raised = false;
        model.idle_since = model.now;
    }

    pub fn start_of_frame(model: *Model) void {
        model.activity();
        model.frame +%= 1;
        model.frame_at = model.now + 1000 * us;
        model.raise(.{ .start_of_frame = true });
    }

    pub fn raise(model: *Model, events: Events) void {
        const before: u16 = @bitCast(model.events);
        const new = @as(u16, @bitCast(events)) & ~before;
        model.events = @bitCast(before | new);
        if (new != 0) model.events_raised += 1;
    }

    pub fn raise_endpoint(model: *Model, n: u3, events: EndpointEvents) void {
        const before: u8 = @bitCast(model.endpoint_events[n]);
        const new = @as(u8, @bitCast(events)) & ~before;
        model.endpoint_events[n] = @bitCast(before | new);
        if (new != 0) model.events_raised += 1;
    }

    pub fn interrupt_asserted(model: *const Model) bool {
        if (@as(u16, @bitCast(model.events)) & @as(u16, @bitCast(model.enables)) != 0) return true;
        for (model.endpoint_events, model.endpoint_enables) |events, enables|
            if (@as(u8, @bitCast(events)) & @as(u8, @bitCast(enables)) != 0) return true;
        return false;
    }

    /// DS 32.6.2.4.
    pub fn bus_reset(model: *Model) void {
        model.activity();
        model.address = 0;
        model.address_enabled = false;
        model.frame = 0;
        model.control.upstream_resume = false;
        model.upstream_until = null;
        model.withdrawn_at = @splat(@splat(null));
        for (1..endpoint_count) |n| model.config[n] = .{};
        for (0..endpoint_count) |n| {
            model.endpoint_events[n] = .{};
            model.endpoint_enables[n] = .{};
            model.status[n].stall_out = false;
            model.status[n].stall_in = false;
            const level = switch (model.variant.reset) {
                .keeps_banks => continue,
                .clears_banks => false,
                .sets_banks => true,
            };
            model.status[n].in_ready = level;
            model.status[n].out_full = level;
            model.status[n].toggle_in = level;
            model.status[n].toggle_out = level;
        }
        model.raise(.{ .reset = true });
    }

    /// From the first byte of a SETUP in RAM to `RXSTP`.
    pub const setup_ns = 10_000;

    // Transactions. The controller decides at the token, and the result shows at the handshake.

    pub const Transaction = struct {
        kind: enum { setup, in, out },
        endpoint: u3,
        at: u64,
        stage: u2 = 0,
        toggle: u1 = 0,
        data: [80]u8 = undefined,
        len: usize = 0,
        response: enum { pending, none, nak, stall, ack } = .pending,
        /// The packet goes into the bank, and not away as a repeated one.
        stored: bool = false,
        /// The host's ACK of an IN packet does not reach the device.
        loses_ack: bool = false,
    };

    fn run_transaction(model: *Model) void {
        const transaction = &model.transaction.?;
        const finished = switch (transaction.kind) {
            .setup => model.run_setup(transaction),
            .in => model.run_in(transaction),
            .out => model.run_out(transaction),
        };
        if (!finished) return;
        const done = transaction.*;
        const was_active = if (model.host.control) |*control| control.is_active() else false;
        model.transaction = null;
        model.activity();
        model.host.finish(model, &done);
        if (was_active and model.host.control.?.stage == .done) model.finished_requests += 1;
    }

    fn is_addressed(model: *const Model) bool {
        return model.host.address == if (model.address_enabled) model.address else 0;
    }

    fn write_packet(model: *Model, n: u3, data: []const u8) void {
        // DS 32.6.2.6 and 32.6.2.7: bytes beyond SIZE are dropped, and the CRC is written where a shorter
        // packet leaves room for it.
        const size = @as(usize, 8) << model.size[n][0].size;
        const stored = @min(size, data.len);
        @memcpy(model.buffers[n][0][0..stored], data[0..stored]);
        for (stored..@min(size, data.len + 2)) |i| model.buffers[n][0][i] = 0xcc;
    }

    /// DS 32.6.2.6. The flag is the last thing to change.
    fn run_setup(model: *Model, transaction: *Transaction) bool {
        const status = &model.status[0];
        // The data sheet does not say what GNAK does to a SETUP. On a board the request is lost, as if the
        // controller acknowledges the packet and drops it.
        if (model.control.global_nak) {
            transaction.response = .ack;
            return true;
        }
        switch (transaction.stage) {
            0 => {
                const taken = model.is_addressed() and model.config[0].out == .control and
                    !model.endpoint_events[0].setup;
                if (!taken) {
                    transaction.response = .none;
                    return true;
                }
                if (!model.address_written[0][0]) model.fail("SETUP with no buffer");
                model.write_packet(0, transaction.data[0..4]);
                transaction.at += 5 * us;
            },
            1 => {
                model.write_packet(0, transaction.data[0..8]);
                transaction.at += setup_ns - 5 * us - 700;
            },
            2 => {
                model.size[0][0].byte_count = 8;
                status.toggle_out = true;
                status.toggle_in = true;
                status.out_full = true;
                status.in_ready = false;
                status.stall_out = false;
                status.stall_in = false;
                transaction.at += 700;
            },
            3 => {
                model.setups_taken += 1;
                model.raise_endpoint(0, .{ .setup = true });
                if (model.masked_at != null and (!status.out_full or status.in_ready or status.stall_in)) model.met_arms += 1;
                transaction.response = .ack;
                return true;
            },
        }
        transaction.stage += 1;
        return false;
    }

    /// DS 32.10.1 says that `GNAK` acts on every endpoint. On a board the banks of the data endpoints go on.
    fn is_held(model: *const Model, n: u3) bool {
        return n == 0 and model.control.global_nak;
    }

    /// DS 32.6.2.9.
    fn run_in(model: *Model, transaction: *Transaction) bool {
        const n = transaction.endpoint;
        const status = &model.status[n];
        if (transaction.stage == 0) {
            transaction.response = response: {
                if (!model.is_addressed() or model.config[n].in == .disabled) break :response .none;
                if (model.is_held(n)) break :response .nak;
                if (status.stall_in) {
                    model.raise_endpoint(n, .{ .stalled_in = true });
                    if (n == 0 and model.armed_stall != model.setups_taken)
                        model.fail("STALL that was armed for an older SETUP");
                    break :response .stall;
                }
                if (!status.in_ready) {
                    model.raise_endpoint(n, .{ .failed_in = true });
                    break :response .nak;
                }
                break :response .ack;
            };
            if (transaction.response != .ack) return true;
            if (n == 0 and model.armed_in != model.setups_taken)
                model.fail("IN packet that was armed for an older SETUP");
            const size = model.size[n][1];
            if (!model.address_written[n][1]) model.fail("IN packet with no buffer");
            if (size.multi_packet_size != 0 or size.auto_zero_length_packet)
                model.fail("a multi-packet IN transfer");
            transaction.len = size.byte_count;
            if (transaction.len > @as(usize, 8) << size.size) model.fail("IN packet longer than the endpoint");
            transaction.toggle = @intFromBool(status.toggle_in);
            @memcpy(transaction.data[0..transaction.len], model.buffers[n][1][0..transaction.len]);
            transaction.at += duration(transaction.len);
            transaction.stage = 1;
            return false;
        }
        if (!transaction.loses_ack) {
            status.in_ready = false;
            status.toggle_in = !status.toggle_in;
            model.raise_endpoint(n, .{ .complete_in = true });
        }
        return true;
    }

    /// DS 32.6.2.7.
    fn run_out(model: *Model, transaction: *Transaction) bool {
        const n = transaction.endpoint;
        const status = &model.status[n];
        if (transaction.stage == 0) {
            transaction.response = response: {
                if (!model.is_addressed() or model.config[n].out == .disabled) break :response .none;
                if (model.is_held(n)) break :response .nak;
                if (status.stall_out) {
                    model.raise_endpoint(n, .{ .stalled_out = true });
                    if (n == 0 and model.armed_stall != model.setups_taken)
                        model.fail("STALL that was armed for an older SETUP");
                    if (!status.out_full) switch (model.variant.stalled_out) {
                        .completes_bank => transaction.stored = true,
                        .counted => model.size[n][0].byte_count += @intCast(transaction.len),
                        .discarded => {},
                    };
                    break :response .stall;
                }
                // A repeated packet, whose ACK the host has not seen.
                if (transaction.toggle != @intFromBool(status.toggle_out)) break :response .ack;
                if (status.out_full) {
                    model.raise_endpoint(n, .{ .failed_out = true });
                    break :response .nak;
                }
                transaction.stored = true;
                break :response .ack;
            };
            if (transaction.response == .none) return true;
            if (n == 0 and transaction.stored and model.armed_out != model.setups_taken)
                model.fail("OUT packet into a bank that was opened for an older SETUP");
            transaction.at += duration(transaction.len);
            transaction.stage = 1;
            return false;
        }
        if (!transaction.stored) return true;
        const size = &model.size[n][0];
        if (!model.address_written[n][0]) model.fail("OUT packet with no buffer");
        if (size.byte_count != 0) model.fail("OUT bank opened with a byte count");
        if (size.multi_packet_size != @as(u14, 8) << size.size) model.fail("OUT bank opened for a multi-packet transfer");
        model.write_packet(n, transaction.data[0..transaction.len]);
        size.byte_count = @intCast(@min(transaction.len, @as(usize, 8) << size.size));
        status.out_full = true;
        status.toggle_out = !status.toggle_out;
        model.raise_endpoint(n, .{ .complete_out = true });
        return true;
    }

    /// A packet of 64 bytes takes 59.2 us at most (USB 2.0, 5.11.3).
    fn duration(len: usize) u64 {
        return 11 * us + len * 750;
    }

    // Rules for the CPU

    fn is_in_use(model: *const Model, n: u3, bank: Bank) bool {
        const transaction = model.transaction orelse return false;
        return transaction.stage != 0 and transaction.endpoint == n and switch (bank) {
            .out => transaction.kind == .out and transaction.stored,
            .in => transaction.kind == .in,
        };
    }

    /// The controller owns a data bank from its arming to its completion (DS 32.6.2.7, 32.6.2.9). After a withdrawal
    /// the CPU has it when no transaction can have been running for the longest time that one takes.
    fn require_bank(model: *Model, n: u3, bank: Bank) void {
        if (n == 0) return;
        if (model.is_armed(n, bank)) model.fail("bank used while the controller owns it");
        if (model.withdrawn_at[n][@backingInt(bank)]) |at|
            if (model.now - at < 100 * us) model.fail("bank used before its last transaction can have ended");
        if (model.is_in_use(n, bank)) model.fail("bank changed during a transaction");
    }

    fn withdraw(model: *Model, n: u3, bank: Bank) void {
        if (n != 0 and model.is_attached() and model.is_armed(n, bank))
            model.withdrawn_at[n][@backingInt(bank)] = model.now;
    }

    fn is_armed(model: *const Model, n: u3, bank: Bank) bool {
        return !model.unused[n][@backingInt(bank)] and switch (bank) {
            .in => model.config[n].in != .disabled and model.status[n].in_ready,
            .out => model.config[n].out != .disabled and !model.status[n].out_full,
        };
    }

    pub fn check_guards(model: *Model) void {
        for (&model.buffers) |*banks| for (banks) |*buffer| for (buffer[64..]) |byte| {
            if (byte != guard) model.fail("bytes written past a buffer");
        };
    }

    // `IO` of usb.zig

    pub fn prevent_standby(model: *Model) void {
        model.holds += 1;
    }

    pub fn allow_standby(model: *Model) void {
        model.holds -= 1;
    }

    pub fn open_clocks(model: *Model) error{ChannelInUse}!void {
        model.step();
        // ER 1.5.1.
        model.bus_clock = true;
        if (model.fault == .no_clock) return error.ChannelInUse;
        model.step();
        model.generic_clock = true;
    }

    pub fn set_up_pads(model: *Model) void {
        model.step();
        model.pads_ready = true;
    }

    pub fn start_reset(model: *Model) void {
        model.register();
        if (!model.generic_clock) model.fail("reset without the generic clock");
        model.resets += 1;
        if (model.is_attached()) model.detached_at = model.now;
        model.enabled = false;
        model.calibrated = false;
        model.service_levels_set = false;
        model.descriptors_set = false;
        model.detach_written = false;
        model.control = .{ .detach = true };
        model.address = 0;
        model.address_enabled = false;
        model.frame = 0;
        model.events = .{};
        model.enables = .{};
        model.config = @splat(.{});
        model.status = @splat(.{});
        model.endpoint_events = @splat(.{});
        model.endpoint_enables = @splat(.{});
        model.transaction = null;
        model.upstream_until = null;
        model.withdrawn_at = @splat(@splat(null));
        model.host.detached();
    }

    pub fn start(model: *Model) void {
        model.register();
        if (!model.pads_ready or !model.calibrated or !model.service_levels_set or !model.descriptors_set)
            model.fail("enabled before it was set up");
        if (!model.detach_written) model.fail("enabled before the pull-up was turned off");
        model.enabled = true;
    }

    pub fn is_synchronized(model: *Model) bool {
        model.register();
        return !(model.fault == .reset_hangs and !model.enabled or model.fault == .enable_hangs and model.enabled);
    }

    pub fn calibrate_pads(model: *Model) void {
        model.register();
        model.calibrated = true;
    }

    pub fn set_service_levels(model: *Model) void {
        model.register();
        model.service_levels_set = true;
    }

    pub fn set_descriptors(model: *Model) void {
        model.register();
        model.descriptors_set = true;
    }

    pub fn write_control(model: *Model, control: usb.Control) void {
        model.register();
        defer model.step();
        const was_attached = model.is_attached();
        const resume_was_set = model.control.upstream_resume;
        model.control = control;
        model.detach_written = model.detach_written or control.detach;
        // Writing 0 has no effect (DS 32.10.1).
        model.control.upstream_resume = resume_was_set or control.upstream_resume;
        if (was_attached and control.detach) {
            model.detached_at = model.now;
            model.transaction = null;
            model.withdrawn_at = @splat(@splat(null));
            model.host.detached();
        }
        if (!was_attached and model.is_attached()) {
            if (model.holds != 1) model.fail("attached without the hold against a standby");
            if (model.now - model.detached_at <= 2000 * us) model.fail("attached before the host can have seen the detach");
            if (!model.status[0].out_full or model.config[0].out != .control or model.config[0].in != .control)
                model.fail("attached before EP0 was closed");
            model.attached_at = model.now;
            model.attachments += 1;
            model.idle_since = model.now;
            model.suspend_raised = false;
        }
    }

    pub fn write_address(model: *Model, address: u7) void {
        model.register();
        defer model.step();
        model.address = address;
        model.address_enabled = true;
    }

    pub fn read_frame(model: *Model) u11 {
        model.register();
        return model.frame;
    }

    pub fn read_events(model: *Model) Events {
        model.register();
        defer model.step();
        return model.events;
    }

    pub fn clear_events(model: *Model, events: Events) void {
        model.register();
        defer model.step();
        model.events = @bitCast(@as(u16, @bitCast(model.events)) & ~@as(u16, @bitCast(events)));
    }

    pub fn read_enables(model: *Model) Events {
        model.register();
        defer model.step();
        return model.enables;
    }

    pub fn enable_events(model: *Model, events: Events) void {
        model.register();
        defer model.step();
        model.enables = @bitCast(@as(u16, @bitCast(model.enables)) | @as(u16, @bitCast(events)));
    }

    pub fn disable_events(model: *Model, events: Events) void {
        model.register();
        defer model.step();
        model.enables = @bitCast(@as(u16, @bitCast(model.enables)) & ~@as(u16, @bitCast(events)));
    }

    pub fn read_endpoint_events(model: *Model, n: u3) EndpointEvents {
        model.register();
        defer model.step();
        return model.endpoint_events[n];
    }

    pub fn clear_endpoint_events(model: *Model, n: u3, events: EndpointEvents) void {
        model.register();
        defer model.step();
        if (n == 0 and events.setup and model.endpoint_events[0].setup) model.setup_consumed = model.setups_taken;
        // Its last transaction could still set the flag again.
        if (events.complete_out and model.withdrawn_at[n][0] != null) model.require_bank(n, .out);
        if (events.complete_in and model.withdrawn_at[n][1] != null) model.require_bank(n, .in);
        model.endpoint_events[n] = @bitCast(@as(u8, @bitCast(model.endpoint_events[n])) & ~@as(u8, @bitCast(events)));
    }

    pub fn enable_endpoint_events(model: *Model, n: u3, events: EndpointEvents) void {
        model.register();
        defer model.step();
        model.endpoint_enables[n] = @bitCast(@as(u8, @bitCast(model.endpoint_enables[n])) | @as(u8, @bitCast(events)));
    }

    pub fn read_endpoint_config(model: *Model, n: u3) EndpointConfig {
        model.register();
        defer model.step();
        return model.config[n];
    }

    pub fn write_endpoint_config(model: *Model, n: u3, config: EndpointConfig) void {
        model.register();
        defer model.step();
        if (config.out != model.config[n].out) model.require_bank(n, .out);
        if (config.in != model.config[n].in) model.require_bank(n, .in);
        if (model.config[n].out == .disabled) model.unused[n][0] = true;
        if (model.config[n].in == .disabled) model.unused[n][1] = true;
        model.config[n] = config;
        if (config.out == .disabled and config.in == .disabled) {
            // DS 32.6.2.2.
            model.endpoint_enables[n] = .{};
            model.endpoint_events[n] = .{};
            model.status[n].stall_out = false;
            model.status[n].stall_in = false;
        }
    }

    pub fn read_status(model: *Model, n: u3) EndpointStatus {
        model.register();
        defer model.step();
        return model.status[n];
    }

    pub fn set_status(model: *Model, n: u3, status: EndpointStatus) void {
        model.register();
        defer model.step();
        if (status.out_full) model.withdraw(n, .out);
        if (status.in_ready) model.require_bank(n, .in);
        if (n == 0) {
            if (status.in_ready) {
                model.armed_in = model.setup_consumed;
                model.armed_in_at = model.accesses - 1;
            }
            if (status.stall_in or status.stall_out) {
                model.armed_stall = model.setup_consumed;
                model.stalls += 1;
            }
        }
        if (!model.takes_status(n)) return;
        model.status[n] = @bitCast(@as(u8, @bitCast(model.status[n])) | @as(u8, @bitCast(status)));
    }

    pub fn clear_status(model: *Model, n: u3, status: EndpointStatus) void {
        model.register();
        defer model.step();
        if (n != 0) {
            if (status.in_ready) model.withdraw(n, .in);
            if (status.out_full) model.require_bank(n, .out);
            if (status.toggle_in) model.require_bank(n, .in);
            if (status.toggle_out) model.require_bank(n, .out);
        }
        if (n == 0 and status.out_full) model.armed_out = model.setup_consumed;
        if (!model.takes_status(n)) return;
        model.status[n] = @bitCast(@as(u8, @bitCast(model.status[n])) & ~@as(u8, @bitCast(status)));
    }

    fn takes_status(model: *const Model, n: u3) bool {
        const config = model.config[n];
        return model.variant.disabled_keeps_status or config.out != .disabled or config.in != .disabled;
    }

    pub fn set_buffer(model: *Model, n: u3, bank: Bank) void {
        model.step();
        model.address_written[n][@backingInt(bank)] = true;
    }

    pub fn write_size(model: *Model, n: u3, bank: Bank, size: PacketSize) void {
        model.step();
        defer model.step();
        model.require_bank(n, bank);
        model.size[n][@backingInt(bank)] = size;
    }

    pub fn read_byte_count(model: *Model, n: u3) u14 {
        model.step();
        defer model.step();
        return model.size[n][0].byte_count;
    }

    pub fn store(model: *Model, n: u3, offset: usize, bytes: []const u8) void {
        model.require_bank(n, .in);
        for (bytes, offset..) |byte, i| {
            model.step();
            model.buffers[n][1][i] = byte;
        }
    }

    pub fn load(model: *Model, n: u3, offset: usize, bytes: []u8) void {
        model.require_bank(n, .out);
        for (bytes, offset..) |*byte, i| {
            model.step();
            byte.* = model.buffers[n][0][i];
        }
    }

    /// Makes the accesses of the assembly.
    pub fn arm_unless_superseded(model: *Model, clear: EndpointStatus, set: EndpointStatus) void {
        if (!model.read_endpoint_events(0).setup) {
            model.clear_status(0, clear);
            model.set_status(0, set);
            model.settle();
            if (!model.read_endpoint_events(0).setup) return;
        }
        model.clear_status(0, usb.withdrawal.clear);
        model.set_status(0, usb.withdrawal.set);
    }

    fn settle(model: *Model) void {
        for (0..10) |_| model.pass(usb.settle_ns / 10);
    }

    pub fn delay_us(model: *Model, duration_us: u32) void {
        // Something can happen in the middle of a wait as well.
        for (0..10) |_| {
            model.step();
            model.advance(@as(u64, duration_us) * us / 10);
        }
    }

    pub const Timeout = struct {
        model: *Model,
        end: u64,

        pub fn expired(timer: *Timeout) bool {
            timer.model.step();
            return timer.model.now >= timer.end;
        }
    };

    pub fn timeout(model: *Model, duration_us: u32) Timeout {
        return .{ .model = model, .end = model.now + @as(u64, duration_us) * us };
    }

    pub const CriticalSection = struct {
        model: *Model,

        pub fn leave(cs: CriticalSection) void {
            const model = cs.model;
            model.longest_mask = @max(model.longest_mask, model.now - model.masked_at.?);
            model.masked_at = null;
            model.unmasked_at = model.now;
            model.advance(model.pending_ns);
        }
    };

    pub fn enter_critical_section(model: *Model) CriticalSection {
        std.debug.assert(model.masked_at == null);
        model.masked_at = model.now;
        return .{ .model = model };
    }

    /// Counts nanoseconds.
    pub fn read_counter(model: *Model) u32 {
        return ~@as(u32, @truncate(model.now));
    }

    pub fn enable_line(model: *Model) void {
        model.step();
        model.line_enabled = true;
    }

    pub fn disable_line(model: *Model) void {
        model.step();
        model.line_enabled = false;
    }

    pub fn pend_line(model: *Model) void {
        model.step();
        model.line_pending = true;
    }
};

/// One control transfer, and a bulk pipe in each direction. The host tries again after NAK, as a real one does.
pub const Host = struct {
    pub const Stage = enum {
        setup,
        data_in,
        data_out,
        status_in,
        status_out,
        done,
        stalled,
        /// Three tries without an answer.
        lost,
    };

    pub const Request = struct {
        setup: [8]u8,
        data: []const u8 = &.{},
        /// The host ends the data stage of a read after this many bytes.
        enough: usize = std.math.maxInt(usize),
    };

    pub const Transfer = struct {
        request: Request,
        stage: Stage = .setup,
        toggle: u1 = 1,
        buffer: [256]u8 = undefined,
        len: usize = 0,
        misses: u2 = 0,

        pub fn reply(transfer: *const Transfer) []const u8 {
            return transfer.buffer[0..transfer.len];
        }

        fn is_active(transfer: *const Transfer) bool {
            return transfer.stage != .done and transfer.stage != .stalled and transfer.stage != .lost;
        }

        fn length(transfer: *const Transfer) usize {
            return std.mem.readInt(u16, transfer.request.setup[6..8], .little);
        }

        fn is_read(transfer: *const Transfer) bool {
            return transfer.request.setup[0] & 0x80 != 0 and transfer.length() != 0;
        }
    };

    address: u7 = 0,
    next_at: u64 = 0,
    sends_frames: bool = true,
    answers_wakeup: bool = true,
    /// A real host tries a transaction three times (USB 2.0, 4.5.2). The tests that let a SETUP come while the driver is
    /// still busy with the last one, or while an address changes, need a more patient one.
    gives_up: bool = false,
    /// The next IN handshake with this endpoint gets lost.
    lose_ack: ?u3 = null,

    control: ?Transfer = null,
    /// The device has answered NAK to the last transaction of `control`.
    control_waits: bool = false,
    /// Takes the place of `control` as soon as the bus is free.
    replacement: ?Request = null,
    wants_reset: bool = false,
    bus_resets: usize = 0,

    out_endpoint: u3 = 1,
    out: []const u8 = &.{},
    /// Ends `out` with a packet without data.
    out_zero: bool = false,
    out_toggle: u1 = 0,
    out_stalled: bool = false,
    in_endpoint: u3 = 2,
    reads: bool = false,
    in_toggle: u1 = 0,
    in_stalled: bool = false,
    received: [4096]u8 = undefined,
    received_len: usize = 0,
    in_packets: usize = 0,
    /// Alternates the bulk directions.
    turn: u1 = 0,
    /// The device did not see the last ACK, so the same packet comes again.
    took_already: bool = false,

    fn has_work(host: *const Host) bool {
        if (host.wants_reset or host.replacement != null) return true;
        if (host.control) |*control| if (control.is_active()) return true;
        return host.writes() or host.reads and !host.in_stalled;
    }

    /// A real host goes on with its other pipes while it waits for an answer from EP0. But it does not use one that the
    /// request itself starts afresh.
    fn serves_pipes(host: *const Host) bool {
        if (!host.control_waits or !(host.writes() or host.reads and !host.in_stalled)) return false;
        const setup = host.control.?.request.setup;
        return !(setup[0] == 0 or setup[0] == 2 and setup[1] == 1);
    }

    fn writes(host: *const Host) bool {
        return (host.out.len != 0 or host.out_zero) and !host.out_stalled;
    }

    pub fn request(host: *Host, transfer: Request) void {
        host.replacement = transfer;
    }

    /// The device left the bus.
    fn detached(host: *Host) void {
        const frames = host.sends_frames;
        const answers = host.answers_wakeup;
        const count = host.bus_resets;
        host.* = .{ .sends_frames = frames, .answers_wakeup = answers, .bus_resets = count, .gives_up = host.gives_up };
    }

    pub fn resume_bus(host: *Host, model: *Model) void {
        host.sends_frames = true;
        model.frame_at = model.now + 1000 * us;
        model.activity();
    }

    /// Whatever is on the bus.
    pub fn reset_bus(host: *Host, model: *Model) void {
        model.transaction = null;
        host.detached();
        host.bus_resets += 1;
        // Reset recovery, USB 2.0, 7.1.7.5.
        host.next_at = model.now + 10_000 * us;
        model.bus_reset();
    }

    fn start(host: *Host, model: *Model) void {
        if (host.wants_reset) {
            return host.reset_bus(model);
        }
        if (host.replacement) |transfer| {
            host.replacement = null;
            host.control = .{ .request = transfer };
        }
        var transaction: Model.Transaction = .{ .kind = .in, .endpoint = 0, .at = model.now };
        const control = if (host.control) |*control| (if (control.is_active() and !host.serves_pipes()) control else null) else null;
        host.control_waits = false;
        if (control) |transfer| {
            switch (transfer.stage) {
                .setup => {
                    transaction.kind = .setup;
                    @memcpy(transaction.data[0..8], &transfer.request.setup);
                    transaction.len = 8;
                },
                .data_in, .status_in => transaction.toggle = 1,
                .data_out, .status_out => {
                    transaction.kind = .out;
                    transaction.toggle = transfer.toggle;
                    if (transfer.stage == .data_out) {
                        const rest = transfer.request.data[transfer.len..];
                        transaction.len = @min(rest.len, 64);
                        @memcpy(transaction.data[0..transaction.len], rest[0..transaction.len]);
                    }
                },
                .done, .stalled, .lost => unreachable,
            }
            transaction.loses_ack = transaction.kind == .in and host.lose_ack == 0;
        } else {
            const writes_now = host.writes() and (host.turn == 0 or !host.reads or host.in_stalled);
            host.turn ^= 1;
            if (writes_now) {
                transaction.kind = .out;
                transaction.endpoint = host.out_endpoint;
                transaction.toggle = host.out_toggle;
                transaction.len = @min(host.out.len, 64);
                @memcpy(transaction.data[0..transaction.len], host.out[0..transaction.len]);
            } else if (host.reads and !host.in_stalled) {
                transaction.endpoint = host.in_endpoint;
                transaction.loses_ack = host.lose_ack == host.in_endpoint;
            } else {
                host.next_at = model.now + us;
                return;
            }
        }
        model.transaction = transaction;
    }

    fn finish(host: *Host, model: *Model, transaction: *const Model.Transaction) void {
        host.next_at = model.now + @as(u64, switch (transaction.response) {
            .ack, .stall => usb.next_token_ns,
            .nak => 5 * us,
            .none => 18 * us,
            .pending => unreachable,
        });
        if (transaction.kind == .in and transaction.response == .ack and transaction.loses_ack) host.lose_ack = null;
        if (transaction.endpoint == 0) return host.finish_control(model, transaction);
        switch (transaction.kind) {
            .setup => unreachable,
            .out => switch (transaction.response) {
                .ack => {
                    host.out_toggle ^= 1;
                    if (host.out.len == 0) host.out_zero = false;
                    host.out = host.out[transaction.len..];
                },
                .stall => host.out_stalled = true,
                else => {},
            },
            .in => switch (transaction.response) {
                .ack => if (transaction.toggle == host.in_toggle) {
                    host.in_toggle ^= 1;
                    host.in_packets += 1;
                    @memcpy(host.received[host.received_len..][0..transaction.len], transaction.data[0..transaction.len]);
                    host.received_len += transaction.len;
                } else if (!host.took_already) model.fail("IN packet with the wrong toggle"),
                .stall => host.in_stalled = true,
                else => {},
            },
        }
        if (transaction.kind == .in and transaction.response == .ack) host.took_already = transaction.loses_ack;
    }

    fn finish_control(host: *Host, model: *Model, transaction: *const Model.Transaction) void {
        const transfer = &(host.control orelse return);
        if (transaction.response == .stall) {
            transfer.stage = .stalled;
            return;
        }
        if (transaction.response == .none and host.gives_up) {
            transfer.misses += 1;
            if (transfer.misses == 3) transfer.stage = .lost;
            return;
        }
        host.control_waits = transaction.response == .nak;
        if (transaction.response != .ack) return;
        transfer.misses = 0;
        switch (transfer.stage) {
            .setup => transfer.stage = if (transfer.is_read())
                .data_in
            else if (transfer.request.data.len != 0) .data_out else .status_in,
            .data_in => {
                // The PID starts with DATA1 and alternates.
                if (transaction.toggle != transfer.toggle) return;
                transfer.toggle ^= 1;
                @memcpy(transfer.buffer[transfer.len..][0..transaction.len], transaction.data[0..transaction.len]);
                transfer.len += transaction.len;
                if (transaction.len < 64 or transfer.len >= transfer.length() or transfer.len >= transfer.request.enough) {
                    transfer.stage = .status_out;
                    transfer.toggle = 1;
                }
            },
            .data_out => {
                transfer.toggle ^= 1;
                transfer.len += transaction.len;
                if (transfer.len == transfer.request.data.len) transfer.stage = .status_in;
            },
            .status_in => {
                transfer.stage = .done;
                if (transfer.request.setup[0] == 0 and transfer.request.setup[1] == 5)
                    host.address = @truncate(transfer.request.setup[2]);
                if (transfer.request.setup[0] == 0 and transfer.request.setup[1] == 9) {
                    model.unused = @splat(@splat(false));
                    host.out_toggle = 0;
                    host.in_toggle = 0;
                    host.out_stalled = false;
                    host.in_stalled = false;
                }
                // USB 2.0, 9.4.5: a halted pipe starts with DATA0 again. The host waits for
                // the end of the request with the next packet.
                if (transfer.request.setup[0] == 2 and transfer.request.setup[1] == 1) {
                    if (transfer.request.setup[4] & 0x80 != 0) {
                        host.in_toggle = 0;
                        host.in_stalled = false;
                    } else {
                        host.out_toggle = 0;
                        host.out_stalled = false;
                    }
                }
            },
            .status_out => transfer.stage = .done,
            .done, .stalled, .lost => {},
        }
    }
};
