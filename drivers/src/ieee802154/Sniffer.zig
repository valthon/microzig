//! Single-foreground capture. The caller owns the disabled radio and output
//! storage exclusively for the lifetime of the sniffer.
const std = @import("std");
const Radio = @import("../base/IEEE802154_Radio.zig");
const commands = @import("command.zig");
const pcapng = @import("pcapng.zig");

const Sniffer = @This();
const statistics_interval_us = 1_000_000;
const recovery_interval_us = 100_000;
const recovery_limit = 3;

pub const Phase = enum { idle, tuning, capturing, recovering };
pub const minimum_output_capacity = 1024;

const Totals = struct {
    received: u64 = 0,
    dropped: u64 = 0,
    overruns: u64 = 0,
    aborted: u64 = 0,
    faults: u64 = 0,
};

radio: Radio,
ring: Ring,
phase: Phase = .idle,
channels: commands.Channels = .{},
next_index: usize = 0,
channel: u8 = 0, // No channel has been accepted for this section yet.
hop_at: u64 = 0,
statistics_at: u64 = 0,
retry_at: u64 = 0,
// Null outside recovery. An enabled radio in tuning can still be resuming RX.
retries: ?u32 = null,
totals: Totals = .{},
losses: Totals = .{},
// Poll delivers faults ahead of frames from the failed lifecycle.
deferred_faults: u64 = 0,
wall_anchor: ?u64 = null,
radio_anchor: u64 = 0,
sampled_radio_us: u64 = 0,
sampled_app_us: u64 = 0,
pending_reply: ?pcapng.Block = null,
// A start or tune is answered once the radio accepts its channel.
awaiting_receive: ?[]const u8 = null,

pub fn init(radio: Radio, storage: []u8) (Radio.Error || error{OutputTooSmall})!Sniffer {
    if (storage.len < minimum_output_capacity) return error.OutputTooSmall;
    if (radio.state() != .disabled) return error.InvalidState;
    try radio.set_rx_on_when_idle(true);
    return .{ .radio = radio, .ring = .{ .storage = storage } };
}

/// Borrow the next contiguous run of bytes until the next mutation.
pub fn output(self: *const Sniffer) []const u8 {
    const len = @min(self.ring.len, self.ring.storage.len - self.ring.head);
    return self.ring.storage[self.ring.head..][0..len];
}

/// Retire only bytes accepted by the transport.
pub fn consume(self: *Sniffer, len: usize) void {
    std.debug.assert(len <= self.output().len);
    self.ring.head = (self.ring.head + len) % self.ring.storage.len;
    self.ring.len -= len;
}

/// Submit a line without its terminator. False means an earlier command
/// is still unanswered. The caller can retry this line after more steps and
/// output. A valid start replaces the previous stream. Stop takes effect
/// immediately. Both replace any reply not yet in the ring.
pub fn command(self: *Sniffer, line: []const u8, now_us: u64) bool {
    const parsed = commands.parse(line);
    if (parsed == .stop) {
        self.pending_reply = null;
        self.awaiting_receive = null;
    } else self.flush_reply();
    if ((self.pending_reply != null or self.awaiting_receive != null) and parsed != .start) return false;
    switch (parsed) {
        .start => |settings| self.start(settings, now_us),
        .tune => |channels| {
            if (self.phase == .idle) {
                self.reply("error tune idle", now_us);
            } else {
                self.channels = channels;
                self.next_index = 0;
                if (self.phase != .recovering) self.phase = .tuning;
                self.awaiting_receive = "ok tune";
            }
        },
        .stop => self.stop(now_us),
        .status => self.reply("ok status", now_us),
        .invalid => |tag| self.reply(tag, now_us),
    }
    return true;
}

/// The application clock is monotonic and independent of the radio clock.
pub fn step(self: *Sniffer, now_us: u64) void {
    self.flush_reply();
    if (self.phase == .capturing or self.phase == .tuning) self.sample_clock(now_us);
    self.drain(now_us);
    if (self.phase == .capturing and self.channels.len > 1 and now_us >= self.hop_at) {
        self.next_index = (self.next_index + 1) % self.channels.len;
        self.phase = .tuning;
    }
    if (self.phase == .recovering) self.recover_radio(now_us);
    if (self.phase == .tuning) self.try_receive(now_us) catch {
        self.retire_failed_receive(now_us);
    };

    if (self.phase == .recovering and (self.retries orelse 0) >= recovery_limit) {
        if (self.pending_reply == null) {
            self.awaiting_receive = null;
            self.reply("error capture fault", now_us);
            self.phase = .idle;
            self.retries = null;
        }
        return;
    }
    if (self.phase != .idle and now_us >= self.statistics_at) {
        self.statistics_at = now_us +| statistics_interval_us;
        // The reply slot outranks frames, so a full ring cannot starve the report.
        if (self.pending_reply == null) self.reply("stats", now_us);
    }
}

fn start(self: *Sniffer, settings: commands.Start, now_us: u64) void {
    // Discard the prior stream, including events produced by stopping it.
    self.phase = .idle;
    self.ring.len = 0;
    self.pending_reply = null;
    self.awaiting_receive = null;
    self.drain(now_us);
    self.totals = .{};
    self.losses = .{};
    self.deferred_faults = 0;
    self.retries = null;
    self.channel = 0;
    self.wall_anchor = null;
    self.reset_radio_for_start(now_us) catch {
        self.reply("error start radio", now_us);
        return;
    };

    const caps = self.radio.capabilities();
    if (settings.bad_fcs and !caps.bad_fcs_delivery) {
        self.reply("error start unsupported", now_us);
        return;
    }
    self.radio.set_promiscuous(true);
    if (caps.bad_fcs_delivery) self.radio.set_deliver_bad_fcs(settings.bad_fcs) catch {
        self.drain(now_us);
        self.reply("error start radio", now_us);
        return;
    };
    if (self.radio.state() == .disabled) self.radio.enable() catch {
        self.drain(now_us);
        self.reply("error start radio", now_us);
        return;
    };

    self.sample_clock(now_us);
    self.radio_anchor = self.sampled_radio_us;
    self.wall_anchor = settings.time_us;
    self.channels = settings.channels;
    self.next_index = 0;
    self.statistics_at = now_us +| statistics_interval_us;
    self.phase = .tuning;
    self.try_receive(now_us) catch {
        self.phase = .idle;
        self.reset_radio_for_start(now_us) catch {
            // Retain the explicit failed-start reply. Any fault was drained.
        };
        self.reply("error start radio", now_us);
        return;
    };

    self.totals = .{}; // A successful restart excludes losses from stopping the previous capture.
    var id: [3 + commands.max_id_len]u8 = undefined;
    @memcpy(id[0..3], "id=");
    @memcpy(id[3..][0..settings.id.len], settings.id);
    // Both blocks fit in an empty ring by the minimum capacity contract.
    _ = self.ring.append(pcapng.section(id[0 .. 3 + settings.id.len]).bytes());
    _ = self.ring.append(pcapng.interface().bytes());
    if (self.phase == .capturing) self.reply("ok start", now_us) else self.awaiting_receive = "ok start";
}

fn reset_radio_for_start(self: *Sniffer, now_us: u64) Radio.Error!void {
    defer self.drain(now_us);
    if (self.radio.state() != .disabled) self.radio.sleep() catch |err| {
        try self.radio.disable();
        return err;
    };
}

fn stop(self: *Sniffer, now_us: u64) void {
    if (self.phase == .idle) {
        self.reply("ok stop", now_us);
        return;
    }
    if (self.radio.state() != .disabled) self.radio.sleep() catch {
        // Disable seals admission even if the hardware cannot be retired.
        const previous_faults = self.totals.faults;
        self.radio.disable() catch {
            self.drain(now_us);
            if (self.totals.faults == previous_faults) self.note_fault(1, now_us);
        };
    };
    self.drain(now_us);
    self.reply("ok stop", now_us);
    self.phase = .idle;
    self.retries = null;
}

fn try_receive(self: *Sniffer, now_us: u64) Radio.Error!void {
    const next = self.channels.values[self.next_index];
    self.radio.receive(next) catch |err| switch (err) {
        error.Busy => return,
        else => return err,
    };
    self.channel = next;
    self.phase = .capturing;
    self.retries = null;
    self.hop_at = now_us +| self.channels.dwell_us;
    self.losses.faults +|= self.deferred_faults;
    self.deferred_faults = 0;
    if (self.awaiting_receive) |tag| {
        self.awaiting_receive = null;
        // Only periodic statistics can occupy the slot, and the reply carries the same totals.
        self.reply(tag, now_us);
    }
}

fn recover_radio(self: *Sniffer, now_us: u64) void {
    const before = self.retries orelse return;
    if (before >= recovery_limit or now_us < self.retry_at) return;
    self.retry_at = now_us +| recovery_interval_us;
    self.radio.enable() catch {
        self.drain(now_us);
        // An enable failure may or may not publish a fault of its own.
        if (self.retries == before) self.retries = before +| 1;
        return;
    };
    const enabled = self.radio.state() != .disabled;
    if (enabled) {
        // The radio clock may have stood still while disabled.
        const wall_us = self.poll_time(now_us);
        self.sample_clock(now_us);
        if (self.wall_anchor != null) {
            self.wall_anchor = wall_us;
            self.radio_anchor = self.sampled_radio_us;
        }
    }
    self.drain(now_us);
    if (self.retries == before) {
        if (enabled) self.phase = .tuning else self.retries = before +| 1;
    }
}

fn retire_failed_receive(self: *Sniffer, now_us: u64) void {
    const previous_faults = self.totals.faults;
    defer {
        self.drain(now_us);
        if (self.totals.faults == previous_faults) self.note_fault(1, now_us);
    }
    // Disable seals RX admission even if hardware retirement fails. The
    // deferred drain accounts for the failed receive and any retirement fault.
    if (self.radio.state() != .disabled) self.radio.disable() catch return;
}

fn note_fault(self: *Sniffer, count: u32, now_us: u64) void {
    self.totals.faults +|= count;
    if (self.phase == .idle) return;
    self.deferred_faults +|= count;
    self.retries = if (self.retries) |used| used +| count else 0;
    if (self.phase != .recovering) self.retry_at = now_us +| recovery_interval_us;
    self.phase = .recovering;
}

fn drain(self: *Sniffer, now_us: u64) void {
    while (self.radio.poll()) |event| switch (event) {
        .rx => |frame| if (self.phase != .idle) self.record(frame, now_us),
        .rx_error => |err| if (self.phase != .idle) switch (err) {
            .overrun => {
                self.totals.overruns +|= 1;
                self.losses.overruns +|= 1;
            },
            .aborted => {
                self.totals.aborted +|= 1;
                self.losses.aborted +|= 1;
            },
            .fcs => {
                // Some radios report an individually discarded bad-FCS frame.
                self.totals.received +|= 1;
                self.drop_frame();
            },
            .window_ended => {},
        },
        .fault => |fault| self.note_fault(fault.count, now_us),
        else => {},
    };
}

fn drop_frame(self: *Sniffer) void {
    self.totals.dropped +|= 1;
    self.losses.dropped +|= 1;
}

fn record(self: *Sniffer, frame: Radio.RxFrame, now_us: u64) void {
    self.totals.received +|= 1;
    // Leave the free space for the pending reply, even if an EPB would fit.
    if (self.pending_reply != null) {
        self.drop_frame();
        return;
    }
    var buf: [pcapng.max_comment_len]u8 = undefined;
    const note = if (self.losses.overruns != 0 or self.losses.aborted != 0 or self.losses.faults != 0)
        std.fmt.bufPrint(&buf, "overruns={d} aborted={d} faults={d}{s}", .{
            self.losses.overruns,                                        self.losses.aborted, self.losses.faults,
            if (frame.timestamp_us == null) " timestamp=polled" else "",
        }) catch unreachable // Three u64s and the literals fit.
    else if (frame.timestamp_us == null) "timestamp=polled" else "";
    const packet_us = if (frame.timestamp_us) |us| self.timestamp(us) else self.poll_time(now_us);
    const block = pcapng.packet(frame, packet_us, self.losses.dropped, note);
    if (self.ring.append(block.bytes())) self.losses = .{} else self.drop_frame();
}

fn sample_clock(self: *Sniffer, now_us: u64) void {
    if (self.radio.state() == .disabled) return;
    self.sampled_radio_us = self.radio.now_us();
    self.sampled_app_us = now_us;
}

fn timestamp(self: *const Sniffer, radio_us: u64) u64 {
    const wall_us = self.wall_anchor orelse return radio_us;
    return if (radio_us >= self.radio_anchor)
        wall_us +| (radio_us - self.radio_anchor)
    else
        wall_us -| (self.radio_anchor - radio_us);
}

fn poll_time(self: *const Sniffer, now_us: u64) u64 {
    return self.timestamp(self.sampled_radio_us) +| (now_us -| self.sampled_app_us);
}

fn report_line(self: *const Sniffer, buf: *[pcapng.max_comment_len]u8, tag: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s} channel={d} received={d} dropped={d} overruns={d} aborted={d} faults={d}", .{
        tag, self.channel, self.totals.received, self.totals.dropped, self.totals.overruns, self.totals.aborted, self.totals.faults,
    }) catch unreachable; // At most five 20-digit counters and fixed tag/field names.
}

fn report_block(self: *const Sniffer, tag: []const u8, now_us: u64) pcapng.Block {
    var buf: [pcapng.max_comment_len]u8 = undefined;
    return pcapng.statistics(self.poll_time(now_us), self.totals.received, self.totals.dropped, self.report_line(&buf, tag));
}

fn reply(self: *Sniffer, tag: []const u8, now_us: u64) void {
    self.pending_reply = if (self.phase != .idle) self.report_block(tag, now_us) else blk: {
        var buf: [pcapng.max_comment_len]u8 = undefined;
        const line = self.report_line(&buf, tag);
        var text: pcapng.Block = .{};
        @memcpy(text.buf[0..line.len], line);
        @memcpy(text.buf[line.len..][0..2], "\r\n");
        text.len = line.len + 2;
        break :blk text;
    };
    self.flush_reply();
}

fn flush_reply(self: *Sniffer) void {
    if (self.pending_reply) |*block| {
        if (self.ring.append(block.bytes())) self.pending_reply = null;
    }
}

const Ring = struct {
    storage: []u8,
    head: usize = 0,
    len: usize = 0,

    fn append(self: *Ring, bytes: []const u8) bool {
        if (bytes.len > self.storage.len - self.len) return false;
        const tail = (self.head + self.len) % self.storage.len;
        const first = @min(bytes.len, self.storage.len - tail);
        @memcpy(self.storage[tail..][0..first], bytes[0..first]);
        @memcpy(self.storage[0 .. bytes.len - first], bytes[first..]);
        self.len += bytes.len;
        return true;
    }
};

test {
    _ = @import("tests.zig");
}
