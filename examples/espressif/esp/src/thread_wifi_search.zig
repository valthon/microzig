const std = @import("std");

/// Where the station listens for its access point, and how long it leaves the radio to Thread in
/// between. The driver's own search visits every channel without a rest, so a connection is requested
/// only from an access point that a scan just heard.
pub const Search = struct {
    first_channel: u8,
    channel_count: u8,
    known: ?u8 = null,
    position: u8 = 0, // 0 is the known channel
    refusals: u3 = 0,

    pub const channel_rest_ms = 100;
    pub const sweep_rest_ms = 1000;
    pub const longest_rest_ms = 32_000;

    /// The channel of the last association comes first in every sweep.
    pub fn next(self: *Search) u8 {
        if (self.position == 0) {
            if (self.known) |channel| return channel;
            self.position = 1;
        }
        return self.first_channel + self.position - 1;
    }

    /// Nothing heard there. Returns the time to rest.
    pub fn missed(self: *Search) u32 {
        self.advance();
        return if (self.swept()) sweep_rest_ms else channel_rest_ms;
    }

    fn advance(self: *Search) void {
        self.position = if (self.position == self.channel_count) 0 else self.position + 1;
    }

    pub fn swept(self: *const Search) bool {
        return self.position == 0;
    }

    /// The access point answered and did not let the station in: each further try rests twice as long.
    /// From the second refusal on the search goes past it, to another one of the same name.
    pub fn refused(self: *Search) u32 {
        const rest = @min(@as(u32, sweep_rest_ms) << self.refusals, longest_rest_ms);
        if (self.refusals != 0) {
            const refusing = self.next();
            self.advance();
            // The known channel has a place of its own in the sweep too.
            if (self.next() == refusing) self.advance();
        }
        self.refusals +|= 1;
        return rest;
    }

    pub fn joined(self: *Search, channel: u8) void {
        self.known = channel;
        self.forget_refusals();
    }

    /// The application asked for the connection anew.
    pub fn forget_refusals(self: *Search) void {
        self.refusals = 0;
        self.position = 0;
    }
};

test "a sweep visits the known channel and then every channel, with a rest after each" {
    var search: Search = .{ .first_channel = 1, .channel_count = 3 };
    for ([_]u8{ 1, 2, 3, 1 }, [_]u32{ 100, 100, 1000, 100 }) |channel, rest| {
        try std.testing.expectEqual(channel, search.next());
        try std.testing.expectEqual(rest, search.missed());
        try std.testing.expectEqual(rest == Search.sweep_rest_ms, search.swept());
    }
    search.joined(3);
    for ([_]u8{ 3, 1, 2, 3, 3 }) |channel| {
        try std.testing.expectEqual(channel, search.next());
        _ = search.missed();
    }
}

test "a refusing access point does not hide another one of the same name" {
    for ([_]?u8{ null, 1, 11 }) |known| {
        var search: Search = .{ .first_channel = 1, .channel_count = 11, .known = known };
        const refusing = known orelse 1;
        for (0..2) |_| {
            try std.testing.expectEqual(refusing, search.next());
            _ = search.refused();
        }
        for (0..12) |_| {
            const channel = search.next();
            if (channel == 6) break;
            try std.testing.expect(channel != refusing);
            _ = search.missed();
        } else return error.NeverReached;
        // Later sweeps ask it once and go on.
        search.position = 0;
        try std.testing.expectEqual(refusing, search.next());
        _ = search.refused();
        try std.testing.expect(search.next() != refusing);
    }
}

test "an access point that refuses the station is asked less and less often" {
    var search: Search = .{ .first_channel = 1, .channel_count = 11 };
    for ([_]u32{ 1000, 2000, 4000, 8000, 16_000, 32_000, 32_000, 32_000, 32_000 }) |rest| {
        _ = search.next();
        try std.testing.expectEqual(rest, search.refused());
    }
    search.joined(6);
    try std.testing.expectEqual(6, search.next());
    try std.testing.expectEqual(1000, search.refused());
    search.forget_refusals();
    try std.testing.expectEqual(1000, search.refused());
}

pub fn heard(results: anytype, errors: *std.atomic.Value(u32)) bool {
    const found = results.next() catch blk: {
        _ = errors.fetchAdd(1, .monotonic);
        break :blk null;
    };
    results.deinit() catch {
        _ = errors.fetchAdd(1, .monotonic);
        return false;
    };
    return found != null;
}

test "scan errors count separately from misses and always release the results" {
    const Results = struct {
        read_error: bool = false,
        release_error: bool = false,
        match: ?u8 = null,
        releases: usize = 0,

        fn next(self: *@This()) !?u8 {
            if (self.read_error) return error.Read;
            return self.match;
        }

        fn deinit(self: *@This()) !void {
            self.releases += 1;
            if (self.release_error) return error.Release;
        }
    };
    var errors = std.atomic.Value(u32).init(0);
    var results = Results{};
    try std.testing.expect(!heard(&results, &errors));
    try std.testing.expectEqual(0, errors.load(.monotonic));
    results.read_error = true;
    try std.testing.expect(!heard(&results, &errors));
    results.release_error = true;
    try std.testing.expect(!heard(&results, &errors));
    results.read_error = false;
    results.match = 1;
    try std.testing.expect(!heard(&results, &errors));
    results.release_error = false;
    try std.testing.expect(heard(&results, &errors));
    try std.testing.expectEqual(4, errors.load(.monotonic));
    try std.testing.expectEqual(5, results.releases);
}
