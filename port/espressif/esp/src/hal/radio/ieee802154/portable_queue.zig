const Radio = if (@import("builtin").is_test)
    @import("drivers").base.IEEE802154_Radio
else
    @import("microzig").drivers.base.IEEE802154_Radio;

pub const Operation = enum { tx, scan, cca };
pub const Descriptor = struct {
    event: Radio.Event,
    slot: ?u8 = null,
    terminal: ?Operation = null,
};

pub const Queue = struct {
    pub const capacity = 16;
    const Slot = enum { free, active, queued, borrowed, quarantined };

    // Escrow capacity holds the head while its lent credit is verified.
    fifo: [capacity + 1]Descriptor = undefined,
    head: u8 = 0,
    published: u8 = 0,
    len: u8 = 0,
    credits: [3]?u8 = @splat(null),
    data: [17][128]u8 align(4) = undefined,
    peer: [2][128]u8 align(4) = undefined,
    slots: [19]Slot = @splat(.free),
    borrowed: ?u8 = null,
    fault: Radio.FaultPending = .{},
    overrun_position: ?u8 = null,
    overrun_count: u32 = 0,
    starved: bool = false,

    pub fn backlog(self: *const Queue) linksection(".iram1.esp154") bool {
        return self.len != 0 or self.fault.pending or self.overrun_position != null;
    }

    pub fn used(self: *const Queue, rx_reserved: bool) linksection(".iram1.esp154") u8 {
        var count = self.len + @as(u8, @intFromBool(rx_reserved));
        for (self.credits) |credit| count += credit orelse 0;
        return count;
    }

    pub fn available(self: *const Queue, rx_reserved: bool) linksection(".iram1.esp154") u8 {
        return capacity -| self.used(rx_reserved);
    }

    pub fn reserve(self: *Queue, operation: Operation, count: u8, rx_reserved: bool) linksection(".iram1.esp154") bool {
        const token = &self.credits[@backingInt(operation)];
        if (token.* != null or self.available(rx_reserved) < count) return false;
        token.* = count;
        return true;
    }

    pub fn acquire_slot(self: *Queue, peer: bool) linksection(".iram1.esp154") ?u8 {
        const first: u8 = if (peer) 17 else 0;
        const end: u8 = if (peer) 19 else 17;
        for (first..end) |i| {
            if (self.slots[i] != .free) continue;
            self.slots[i] = .active;
            return @intCast(i);
        }
        return null;
    }

    pub fn bytes(self: *Queue, slot: u8) linksection(".iram1.esp154") *[128]u8 {
        return if (slot < 17) &self.data[slot] else &self.peer[slot - 17];
    }

    pub fn mark_starved(self: *Queue) linksection(".iram1.esp154") bool {
        if (self.starved) return false;
        self.starved = true;
        if (self.overrun_position == null) self.overrun_position = self.len;
        self.overrun_count +|= 1;
        return true;
    }

    pub fn record_fault(self: *Queue, reason: Radio.FaultReason) linksection(".iram1.esp154") void {
        if (!self.fault.pending) self.fault = .{ .pending = true, .reason = reason };
        self.fault.count +|= 1;
    }

    pub fn index(self: *const Queue, offset: usize) linksection(".iram1.esp154") usize {
        return (self.head + offset) % self.fifo.len;
    }

    pub fn invalidate_new_timestamps(self: *Queue) linksection(".iram1.esp154") void {
        for (self.len -| self.published..self.len) |offset| {
            const event = &self.fifo[self.index(offset)].event;
            switch (event.*) {
                .rx => |*rx| rx.timestamp_us = null,
                .tx_started => |*started| started.timestamp_us = null,
                .tx_done => |*done| {
                    done.timestamp_us = null;
                    if (done.ack) |*ack| ack.timestamp_us = null;
                },
                else => {},
            }
        }
    }

    pub fn push(self: *Queue, slot: ?u8, operation: ?Operation) linksection(".iram1.esp154") *Radio.Event {
        if (slot) |id| self.slots[id] = .queued;
        const tail = self.index(self.len);
        const descriptor = &self.fifo[tail];
        descriptor.slot = slot;
        descriptor.terminal = operation;
        self.len += 1;
        self.published += 1;
        return &descriptor.event;
    }

    pub fn start(self: *Queue, value: Radio.TxStarted) linksection(".iram1.esp154") void {
        self.credits[@backingInt(Operation.tx)].? -= 1;
        self.push(null, null).* = .{ .tx_started = value };
    }

    pub fn terminal(self: *Queue, operation: Operation, slot: ?u8) linksection(".iram1.esp154") *Radio.Event {
        self.credits[@backingInt(operation)] = 0;
        return self.push(slot, operation);
    }

    pub fn release_borrow(self: *Queue) linksection(".iram1.esp154") void {
        if (self.borrowed) |slot| {
            self.slots[slot] = .free;
            self.borrowed = null;
        }
    }

    pub fn poll(self: *Queue, preserve: bool, enabled: bool, result: *?Radio.Event) linksection(".iram1.esp154") void {
        result.* = null;
        self.release_borrow();
        if (preserve and (!enabled or self.fault.pending)) return;
        if (self.fault.pending) {
            result.* = .{ .fault = .{ .reason = self.fault.reason.?, .count = self.fault.count } };
            self.fault = .{};
            return;
        }
        if (self.overrun_position == 0) {
            result.* = .{ .rx_error = .overrun };
            self.overrun_position = null;
            self.overrun_count = 0;
            return;
        }
        if (self.len == 0) return;
        const item = &self.fifo[self.head];
        result.* = item.event;
        if (item.terminal) |operation| self.credits[@backingInt(operation)] = null;
        if (item.slot) |slot| {
            self.borrowed = slot;
            self.slots[slot] = .borrowed;
        }
        self.head = @intCast(self.index(1));
        self.published -|= @intFromBool(self.published == self.len);
        self.len -= 1;
        if (self.overrun_position) |*distance| distance.* -= 1;
        self.starved = false;
    }
};
