//! The decisions of the IEEE 802.15.4 driver that need no radio, and its times.
//! docs/design/efr32-ieee802154.md gives the source of every number, in table 5.
//! Times are microseconds on the radio's 64-bit clock unless a name says otherwise.
const std = @import("std");
const rail = @import("rail_calls.zig");

pub const octet_us = 32;
pub const shr_us = 160;
/// RAIL's start tick is this much after the wanted preamble, which keeps the
/// frame from being early.
const start_margin_us = 2;
pub const tx_at_lateness_us = 4;
pub const preamble_after_clear_us = 121;
/// A foreground call that can come while an answer, a clear event or a commitment
/// is pending masks the interrupts for so long at most.
pub const mask_hold_us = 60;
/// One that starts an operation at once can take this long: no frame wants an
/// answer earlier after its SFD, and none is in progress at the start.
pub const start_hold_us = 330;
const rail_interrupt_us = 35;
/// The callback runs between 0 and `callback_delay_us` after its event.
pub const callback_delay_us = mask_hold_us + rail_interrupt_us;
/// The event of a frame's end has come after this time if nothing held it back.
pub const end_event_us = 100;
const mean_callback_delay_us = 48;
/// A stop reaches a frame on the air this much later.
pub const stop_effect_us = 30;
pub const schedule_lead_us = 150;

// What a launch of the longest secured frame takes, in this order.
const close_us = 12;
const take_radio_us = 63;
/// The driver's own code up to the look at the clock, and that look.
const launch_check_us = 27;
const read_preamble_us = 2;
/// 18 blocks of AES with the waits for them.
const seal_blocks_us = 146;
/// The driver's own code around them, and up to RAIL's start call.
const launch_code_us = 122;
const set_fifo_us = 3;
const set_power_us = 22;
const cca_us = 330;
/// The driver's own code at the clear event, with a look at the clock.
const clear_code_us = 17;

const least_time_left_us = seal_blocks_us + launch_code_us + set_fifo_us + set_power_us + schedule_lead_us;
const least_cca_time_left_us = least_time_left_us + cca_us + callback_delay_us + close_us + clear_code_us;
const before_check_us = callback_delay_us + close_us + take_radio_us + launch_check_us + read_preamble_us;
pub const timed_commit_lead_us = 750;
pub const timed_cca_commit_lead_us = 1200;
comptime {
    const margin_us = 100;
    std.debug.assert(timed_commit_lead_us >= before_check_us + least_time_left_us + margin_us);
    std.debug.assert(timed_cca_commit_lead_us >= before_check_us + least_cca_time_left_us + margin_us);
}

const ack_start_us = 190;
/// So long after the callback has told of a frame its abort still ends before
/// the ACK to the shortest one could begin.
pub const young_frame_us = 200;
comptime {
    const earliest_ack_us = end_of_frame(0, legacy_ack_len) + ack_start_us;
    std.debug.assert(callback_delay_us + young_frame_us + take_radio_us + 20 <= earliest_ack_us);
}
pub const window_open_lead_us = 250;
pub const response_window_us = 100_000;

pub const scan_sample_us = 128;
pub const scan_settling_us = 1_000;

pub const attempt_limit_us = 100_000;
pub const cca_limit_us = 10_000;
pub const scan_grace_us = 10_000;
pub const arriving_limit_us = 5_000;
pub const acking_limit_us = 3_000;
pub const watchdog_grace_us = 100;
pub const timer_overdue_us = 10_000;
pub const timer_min_us = 20;
/// RAIL's 32-bit clock tells no time further away than half its range from one
/// in the past, so the timer stays well below that. A later deadline takes
/// several expiries.
const longest_arming_us = 1 << 30;
pub const start_limit_us = 100_000;

pub const drift_bound_us = 1_000;
pub const clock_sample_us = 20;
pub const clock_sample_tries = 3;
pub const clock_run_us = 100;

pub const sensitivity_dbm = -105;

/// One attempt more than backoffs. With none there is one CCA without a delay.
pub fn csma(backoffs: u8) ?rail.Csma {
    if (backoffs > 5) return null;
    if (backoffs == 0) return .{ .min_exponent = 0, .max_exponent = 0, .tries = 1 };
    return .{ .tries = backoffs + 1 };
}

// Memory

/// Copies by words. In a small image `@memcpy` goes octet by octet, and the
/// compiler makes one of every loop that it knows.
pub fn copy(out: []volatile u8, bytes: []const u8) void {
    var at: usize = 0;
    while (at + 4 <= bytes.len) : (at += 4) {
        const word: *align(1) const u32 = @ptrCast(bytes[at..][0..4]);
        @as(*align(1) volatile u32, @ptrCast(out[at..][0..4])).* = word.*;
    }
    while (at < bytes.len) : (at += 1) out[at] = bytes[at];
}

fn clear(out: []volatile u8) void {
    var at: usize = 0;
    while (at + 4 <= out.len) : (at += 4) @as(*align(1) volatile u32, @ptrCast(out[at..][0..4])).* = 0;
    while (at < out.len) : (at += 1) out[at] = 0;
}

// The transmit FIFO

/// PHR and frame, with zeros from the first octet that is not final yet.
pub fn stage(fifo: *volatile [rail.tx_fifo_len]u8, bytes: []const u8, first: ?usize) void {
    fifo[0] = @intCast(bytes.len + 2);
    const shown = first orelse bytes.len;
    copy(fifo[1..], bytes[0..shown]);
    clear(fifo[1 + shown ..][0 .. bytes.len - shown]);
}

/// In the order of the air, which the radio follows a few octets behind.
pub fn rewrite(fifo: *volatile [rail.tx_fifo_len]u8, bytes: []const u8, first: usize) void {
    copy(fifo[1 + first ..], bytes[first..]);
}

/// The unused octets of the FIFO before the start and after the rewrite. RAIL
/// counts one octet behind the radio, and the PHR is the first.
pub fn rewrite_in_time(space_before: u8, space_after: u8, first: usize) bool {
    return space_after -% space_before < first;
}

// Transmit times

pub fn commit_time(tx_at: u64, cca: bool) u64 {
    const lead: u64 = if (cca) timed_cca_commit_lead_us else timed_commit_lead_us;
    return tx_at -| (shr_us + lead);
}

pub fn start_tick(tx_at: u64) u64 {
    return tx_at -| (shr_us - start_margin_us);
}

/// Whether a commitment at `now` still reaches its time on the air.
pub fn is_in_time(now: u64, tx_at: u64, cca: bool) bool {
    const least: u64 = if (cca) least_cca_time_left_us else least_time_left_us;
    return tx_at >= now +| (shr_us + least);
}

pub fn can_schedule(now: u64, start: u64) bool {
    return start >= now +| schedule_lead_us;
}

/// `tx_at_us` can be so far ahead at most. One in the past is accepted and missed.
pub fn is_plannable(now: u64, tx_at: u64) bool {
    return tx_at -| now <= 1 << 31;
}

pub fn is_punctual(preamble: u64, tx_at: u64) bool {
    const sfd_end = preamble + shr_us;
    return sfd_end >= tx_at and sfd_end - tx_at <= tx_at_lateness_us;
}

/// End of the SFD of a frame whose clear event the callback sees at `now`.
pub fn sfd_end_after_clear(now: u64) u64 {
    return now + preamble_after_clear_us - mean_callback_delay_us + shr_us;
}

/// A CSL phase counts from the first symbol of the MAC header.
pub fn csl_reference(sfd_end: u64) u64 {
    return sfd_end + octet_us;
}

/// Where a stop meets a frame of ours.
pub const Cut = enum { armed, tx, other };

/// The time before which a stop would leave open whether the SFD went out, or
/// null if it needs no wait.
pub fn cut_until(where: Cut, preamble: ?u64, expected_preamble: u64, now: u64) ?u64 {
    switch (where) {
        .other => return null,
        .armed => if (now + stop_effect_us < expected_preamble) return null,
        .tx => {},
    }
    if (preamble) |start| return start + shr_us;
    return expected_preamble + shr_us + callback_delay_us;
}

pub const AttemptEnd = union(enum) {
    sent,
    /// Always after the SFD.
    underflow,
    stopped: struct {
        at: u64,
        /// After the wait of `cut_until`.
        waited: bool = false,
    },
};

/// Whether the SFD of an attempt went out in full. A frame that RAIL has sent, or
/// has run out of octets for, has had one, known or not.
pub fn start_is_earned(preamble: ?u64, end: AttemptEnd) bool {
    return switch (end) {
        .sent, .underflow => true,
        .stopped => |stop| if (preamble) |start| stop.waited or stop.at >= start + shr_us else false,
    };
}

// ACKs of received frames

/// What the driver knows of something that RAIL decides at a moment of its own.
pub const Certainty = enum { no, maybe, yes };

/// Whether RAIL sends an ACK, or tells why not.
pub fn ack_is_owed(asked: bool, cancelled: Certainty, paused: Certainty) Certainty {
    if (!asked or cancelled == .yes or paused == .yes) return .no;
    return if (cancelled == .maybe or paused == .maybe) .maybe else .yes;
}

/// Whether a cancel was for the ACK of a frame. RAIL also agrees when it has
/// nothing to cancel: before the SFD, and after the ACK.
pub fn cancel_reaches(asked: u64, agreed: u64, sfd_end: u64, ack_over: u64) Certainty {
    if (agreed < sfd_end or asked >= ack_over) return .no;
    return if (asked >= sfd_end and agreed < ack_over) .yes else .maybe;
}

/// Frame control, sequence number and FCS.
pub const legacy_ack_len = 5;
/// RAIL takes an enhanced ACK for this long after the frame.
pub const ack_write_us = 130;
/// Two frames end further apart than twice this and what is added to it.
pub const end_slack_us = 64;
/// Changes of the delivery that frames still to be judged can span.
pub const delivery_changes = 8;
/// Of the count of octets that says when a frame ends.
pub const longest_age_us = 100;

pub const AckAnswer = struct { ack: bool, pending: bool, power: i8 };

/// Whether a new setting takes back the answer of the request event.
/// `receiving`: the frame has not ended.
pub fn setting_cancels(then: AckAnswer, now: AckAnswer, receiving: bool) bool {
    if (!then.ack or !receiving) return false;
    return !now.ack or then.pending != now.pending or then.power != now.power;
}

/// A frame that ended before a change meets what counted until then.
pub fn ended_before(frame_end: u64, changed_at: u64) bool {
    return frame_end < changed_at;
}

/// A setting with the values that it had, for the frames that ended under them
/// and are still to be judged.
pub fn History(comptime Value: type, comptime capacity: u8) type {
    return struct {
        present: Value,
        entries: [len]Entry = undefined,
        count: u8 = 0,

        pub const len = capacity;
        const Entry = struct { value: Value, until: u64 };
        const Self = @This();

        /// What counted at the end of a frame.
        pub fn at(self: *const Self, frame_end: u64) *const Value {
            for (self.entries[0..self.count]) |*entry| {
                if (ended_before(frame_end, entry.until)) return &entry.value;
            }
            return &self.present;
        }

        /// Changes that it still remembers in full.
        pub fn room(self: *const Self) u8 {
            return len - self.count;
        }

        /// No frame that ended before `time` is still to be judged.
        pub fn forget(self: *Self, time: u64) void {
            const old = for (self.entries[0..self.count], 0..) |*entry, index| {
                if (entry.until > time) break index;
            } else self.count;
            std.mem.copyForwards(Entry, self.entries[0 .. self.count - old], self.entries[old..self.count]);
            self.count -= @intCast(old);
        }

        /// `value` counts from now on. With no room left, frames that ended
        /// under the value before the present one meet the present one.
        pub fn change(self: *Self, value: *const Value, now: u64) void {
            if (std.meta.eql(self.present, value.*)) return;
            if (self.room() == 0) self.count -= 1;
            self.entries[self.count] = .{ .value = self.present, .until = now };
            self.count += 1;
            self.present = value.*;
        }
    };
}

pub const ArrivalEnd = struct { middle: u64, latest: u64 };

/// End of a frame still in the air at `now`, when RAIL has counted `count`
/// octets with the PHR, which says `len`. The count runs 7 to 10 µs behind, and
/// one more octet can be in progress.
pub fn arrival_end(now: u64, count: u8, len: u8) ArrivalEnd {
    const rest = octet_us * (1 + @as(u64, len)) -% octet_us * @as(u64, count);
    return .{ .middle = now +% rest -% 24, .latest = now +% rest -% 7 };
}

/// The first MAC header symbol of the ACK is one PHR after this.
pub fn ack_reference(frame_end: u64) u64 {
    return frame_end + ack_start_us + shr_us;
}

/// `len` includes the FCS.
pub fn ack_end(frame_end: u64, len: usize) u64 {
    return frame_end + ack_start_us + shr_us + octet_us * (1 + @as(u64, len));
}

pub fn end_of_frame(sfd_end: u64, len: u8) u64 {
    return sfd_end + octet_us * (1 + @as(u64, len));
}

// Clocks

/// The 64-bit time nearest to `near` that RAIL's clock can stand for. For times
/// much less than 2^31 away.
pub fn widen(near: u64, low: u32) u64 {
    const ahead: i32 = @bitCast(low -% @as(u32, @truncate(near)));
    if (ahead >= 0) return near +% @as(u32, @intCast(ahead));
    const behind: u64 = @abs(ahead);
    return if (behind <= near) near - behind else near + (1 << 32) - behind;
}

/// RAIL's clock in 64 bits, against `hal.time`. One that has moved away from the
/// other has failed.
pub const Clock = struct {
    /// Added to `hal.time`, modulo 2^64.
    offset: u64 = 0,
    /// The last time that anybody was told.
    last: u64 = 0,

    /// `hal.time` before and after a reading of RAIL's clock.
    pub const Sample = struct {
        before: u64,
        rail: u32,
        after: u64,

        /// Whether nothing came between the readings.
        pub fn is_short(self: *const Sample) bool {
            return self.after - self.before <= clock_sample_us;
        }
    };

    pub const Reading = struct { time: u64, verdict: enum { good, stalled, unusable } };

    pub fn from_hal(self: *const Clock, time: u64) u64 {
        return time +% self.offset;
    }

    pub fn judge(self: *const Clock, sample: Sample) Reading {
        const earliest = self.from_hal(sample.before);
        const latest = self.from_hal(sample.after);
        if (!sample.is_short()) return .{ .time = latest, .verdict = .unusable };
        const time = widen(earliest, sample.rail);
        if (time +| drift_bound_us < earliest or time > latest +| drift_bound_us)
            return .{ .time = latest, .verdict = .stalled };
        return .{ .time = time, .verdict = .good };
    }

    pub fn note(self: *Clock, time: u64) u64 {
        self.last = @max(self.last, time);
        return self.last;
    }

    /// The first offset after RAIL has started.
    pub fn start(self: *Clock, sample: *const Sample) bool {
        if (!sample.is_short()) return false;
        self.offset = @as(u64, sample.rail) -% sample.before;
        return true;
    }

    /// A new offset from two samples that show both clocks running alike. The
    /// time goes on from what it was, or jumps ahead to where RAIL's clock is.
    pub fn restart(self: *Clock, first: *const Sample, second: *const Sample) bool {
        if (!first.is_short() or !second.is_short()) return false;
        const shortest = second.before -| first.after;
        const longest = second.after - first.before;
        const run: u64 = second.rail -% first.rail;
        if (shortest < clock_run_us or run + clock_sample_us < shortest or run > longest + clock_sample_us) return false;
        const reading = self.judge(second.*);
        const time = if (reading.verdict == .good) reading.time else time: {
            const least = @max(self.last, reading.time);
            break :time least +% (second.rail -% @as(u32, @truncate(least)));
        };
        self.offset = time -% second.before;
        return true;
    }
};

pub const Arming = struct { time: u32, mode: rail.TimeMode, expires: u64 };

/// How RAIL's timer is set for a deadline, so that it is never late already.
pub fn arming(deadline: u64, now: u64) Arming {
    if (deadline < now +| timer_min_us) return .{ .time = timer_min_us, .mode = .delay, .expires = now +| timer_min_us };
    const expires = @min(deadline, now +| longest_arming_us);
    return .{ .time = @truncate(expires), .mode = .absolute, .expires = expires };
}

// Receive windows

pub const Window = struct { channel: u8, start: u64, end: u64 };

/// The open window and the one after it. A timed transmit keeps the one that
/// listens, and no other listens until it has ended.
pub const Windows = struct {
    open: ?Window = null,
    next: ?Window = null,
    kept: bool = false,
    barred: bool = false,

    /// A duration of zero cancels both.
    pub fn record(self: *Windows, channel: u8, start: u64, duration: u32) void {
        self.next = .{ .channel = channel, .start = start, .end = start +| duration };
        if (duration != 0) return;
        self.next = null;
        self.sleep();
    }

    pub fn sleep(self: *Windows) void {
        self.open = null;
        self.kept = false;
    }

    pub fn cancel(self: *Windows) void {
        self.next = null;
        self.sleep();
    }

    pub fn advance(self: *Windows, now: u64) void {
        if (self.open) |open| if (now >= open.end) self.sleep();
        const next = self.next orelse return;
        if (self.kept or now < next.start -| window_open_lead_us) return;
        self.next = null;
        if (now < next.end) self.open = next;
    }

    pub fn transmit_admitted(self: *Windows, listening: bool) void {
        self.barred = true;
        self.kept = listening and self.open != null;
    }

    pub fn transmit_ended(self: *Windows, now: u64) void {
        self.barred = false;
        self.kept = false;
        self.advance(now);
    }

    /// The channel on which a window listens.
    pub fn wanted(self: *const Windows) ?u8 {
        const open = self.open orelse return null;
        return if (self.barred and !self.kept) null else open.channel;
    }

    pub fn deadline(self: *const Windows) ?u64 {
        const end = if (self.open) |open| open.end else null;
        const next = self.next orelse return end;
        if (self.kept) return end;
        const start = next.start -| window_open_lead_us;
        return @min(start, end orelse start);
    }
};

/// The rules on MAC frames. `drivers` holds the shared code.
pub fn Frames(comptime drivers: type) type {
    const mac = drivers.ieee802154;
    const Interface = drivers.base.IEEE802154_Radio;
    const Header = mac.frame.Header;
    const TxPlan = mac.keys.TxPlan;

    return struct {
        /// Index in the frame of the first octet that the launch writes: the
        /// frame counter, or the content of the CSL IE.
        pub fn first_rewritten(plan: *const TxPlan) ?usize {
            return if (plan.security != .none) plan.aux + 1 else plan.csl_offset;
        }

        /// The octets of the last attempt go out again as they are.
        pub fn is_settled(plan: *const TxPlan) bool {
            return plan.sealed_ok and plan.csl_offset == null;
        }

        /// Settles a counter. One that was not on the air goes back if it can.
        pub fn counter_is_spent(keys: *mac.keys.Keys, index: u8, taken: mac.keys.TakenCounter, on_air: bool) bool {
            return on_air or !keys.return_counter(index, taken);
        }

        /// RAIL does not mark every ACK: not one behind a frame that it aborted.
        /// `foreign`: it has ended its wait for a frame that is not our ACK, or
        /// that did not arrive well.
        pub fn judge_ack(packet: *const rail.Packet, sent: Header, received: []const u8) enum { none, foreign, ours } {
            if (packet.crc_passed and mac.frame.ack_matches(sent, received)) return .ours;
            return if (packet.is_ack) .foreign else .none;
        }

        /// `ack_stands`: the request event accepted the frame, and nobody took
        /// that back.
        pub fn accepts(ack_stands: bool, bytes: []const u8, settings: *const mac.frame.Filter) bool {
            return ack_stands or mac.frame.filter(bytes, settings.*) != .reject;
        }

        /// The header of a frame that is still arriving, as far as an ACK needs it.
        pub const Part = struct {
            /// Two octets, sequence number, two PAN IDs and addresses, security
            /// control, counter, key source and index.
            const longest_header = 2 + 1 + 2 + 8 + 2 + 8 + 1 + 4 + 9;

            buffer: [longest_header + 1 + 16]u8,
            len: usize,
            header: Header,

            pub fn bytes(self: *const Part) []const u8 {
                return self.buffer[0..self.len];
            }

            /// Parses what has arrived of a frame of `whole` octets without FCS.
            /// False if that is not enough. Header IEs and the payload count as
            /// absent, and so does the security of a legacy frame.
            pub fn read(self: *Part, prefix: []const u8, whole: usize) bool {
                self.len = @min(prefix.len, whole, longest_header + 1);
                if (self.len < 2) return false;
                const frame = self.buffer[0..self.len];
                copy(frame, prefix[0..self.len]);
                const legacy = frame[1] & 0x30 != 0x20;
                const secured = frame[0] & 8 != 0;
                frame[1] &= ~@as(u8, 2);
                if (legacy) frame[0] &= ~@as(u8, 8);
                // Room for a MIC. Nothing that is used comes from there.
                clear(self.buffer[self.len..][0..16]);
                mac.frame.parse_into(self.buffer[0 .. self.len + 16], &self.header) catch return false;
                const header = &self.header;
                if (header.payload_offset > self.len) return false;
                header.security_enabled = secured;
                const needs_command = legacy and !secured and header.frame_type == .command;
                return !needs_command or header.payload_offset < self.len or self.len == whole;
            }
        };

        /// The children that have a frame waiting here.
        pub const SourceMatch = struct {
            const capacity = 16;

            enabled: bool = false,
            short: [capacity]?u16 = @splat(null),
            extended: [capacity]?u64 = @splat(null),

            pub fn add(self: *SourceMatch, address: Interface.Address) Interface.Error!void {
                switch (address) {
                    .short => |short| try add_to(u16, &self.short, short),
                    .extended => |extended| try add_to(u64, &self.extended, word(&extended)),
                }
            }

            fn add_to(comptime T: type, entries: *[capacity]?T, address: T) Interface.Error!void {
                if (find(T, entries, address) != null) return;
                for (entries) |*entry| if (entry.* == null) {
                    entry.* = address;
                    return;
                };
                return error.NoSpace;
            }

            pub fn remove(self: *SourceMatch, address: Interface.Address) Interface.Error!void {
                switch (address) {
                    .short => |short| self.short[find(u16, &self.short, short) orelse return error.NotFound] = null,
                    .extended => |extended| {
                        const index = find(u64, &self.extended, word(&extended)) orelse return error.NotFound;
                        self.extended[index] = null;
                    },
                }
            }

            pub fn clear(self: *SourceMatch, kind: Interface.AddressKind) void {
                switch (kind) {
                    .short => self.short = @splat(null),
                    .extended => self.extended = @splat(null),
                }
            }

            pub fn contains(self: *const SourceMatch, address: *const ?Interface.Address) bool {
                return switch (address.* orelse return false) {
                    .short => |short| find(u16, &self.short, short) != null,
                    .extended => |*extended| find(u64, &self.extended, word(extended)) != null,
                };
            }

            /// Pending in the ACK of a frame.
            pub fn pending(self: *const SourceMatch, header: *const Header, bytes: []const u8) bool {
                return mac.frame.frame_pending(header, bytes, self.enabled, self.contains(&header.source));
            }

            fn find(comptime T: type, entries: *const [capacity]?T, address: T) ?usize {
                for (entries, 0..) |entry, index| if (entry == address) return index;
                return null;
            }

            // The match runs in the request event. An integer compares faster
            // than an array of octets.
            fn word(address: *const [8]u8) u64 {
                return std.mem.readInt(u64, address, .little);
            }
        };
    };
}
