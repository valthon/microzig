//! A one-request handoff. All operations are serialized by the port IRQ mask.
pub const Mailbox = struct {
    pub const Request = struct {
        run: *const fn (*anyopaque) void,
        context: *anyopaque,
    };

    const Entry = struct {
        token: u32,
        deadline: u52,
        request: Request,
        state: enum { queued, accepted, completed, cancelled } = .queued,
    };

    pub const Progress = enum { pending, accepted, completed, cancelled };
    entry: ?Entry = null,
    token: u32 = 0,

    pub fn submit(self: *Mailbox, request: Request, deadline: u52) error{Busy}!u32 {
        if (self.entry != null) return error.Busy;
        self.token +%= 1;
        self.entry = .{ .token = self.token, .deadline = deadline, .request = request };
        return self.token;
    }

    fn expired(entry: Entry, now: ?u52) bool {
        return if (now) |time| @as(i52, @bitCast(time -% entry.deadline)) >= 0 else true;
    }

    pub fn accept(self: *Mailbox, now: ?u52) ?struct { token: u32, request: Request } {
        if (self.entry == null) return null;
        const entry = &self.entry.?;
        if (entry.state != .queued) return null;
        if (expired(entry.*, now)) {
            entry.state = .cancelled;
            return null;
        }
        entry.state = .accepted;
        return .{ .token = entry.token, .request = entry.request };
    }

    pub fn finish(self: *Mailbox, token: u32) void {
        const entry = &self.entry.?;
        if (entry.token == token and entry.state == .accepted) entry.state = .completed;
    }

    pub fn cancel_pending(self: *Mailbox) void {
        if (self.entry) |*entry| {
            if (entry.state == .queued) entry.state = .cancelled;
        }
    }

    pub fn collect(self: *Mailbox, token: u32, now: ?u52) Progress {
        const entry = self.entry orelse return .cancelled;
        if (entry.token != token) return .cancelled;
        return switch (entry.state) {
            .accepted => .accepted,
            .queued => if (expired(entry, now)) blk: {
                self.entry = null;
                break :blk .cancelled;
            } else .pending,
            .cancelled => blk: {
                self.entry = null;
                break :blk .cancelled;
            },
            .completed => blk: {
                self.entry = null;
                break :blk .completed;
            },
        };
    }
};

test "timeout cancels only the matching request and expires on the owner too" {
    const testing = @import("std").testing;
    const Probe = struct {
        fn run(context: *anyopaque) void {
            const calls: *u32 = @ptrCast(@alignCast(context));
            calls.* += 1;
        }
    };
    var mailbox: Mailbox = .{};
    var calls: u32 = 0;
    const request: Mailbox.Request = .{ .run = Probe.run, .context = &calls };
    const first = try mailbox.submit(request, 20);
    try testing.expectEqual(.pending, mailbox.collect(first, 19));
    try testing.expectEqual(.cancelled, mailbox.collect(first, 20));
    try testing.expect(mailbox.accept(21) == null);
    const second = try mailbox.submit(request, 30);
    try testing.expectEqual(.cancelled, mailbox.collect(first, 30));
    try testing.expect(mailbox.accept(30) == null);
    try testing.expectEqual(.cancelled, mailbox.collect(second, 30));
    const third = try mailbox.submit(request, 40);
    const accepted = mailbox.accept(39).?;
    try testing.expectEqual(third, accepted.token);
    try testing.expectEqual(.accepted, mailbox.collect(third, 41));
    accepted.request.run(accepted.request.context);
    mailbox.finish(third);
    try testing.expectEqual(.completed, mailbox.collect(third, 42));
    try testing.expectEqual(1, calls);
}
