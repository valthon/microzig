const std = @import("std");
const Ast = std.zig.Ast;
const testing = std.testing;

const Calls = struct {
    // All positions refer to real AST calls, so comments, strings and extern
    // declarations cannot satisfy the rule.
    first_hold: ?Ast.TokenIndex = null,
    first_open: ?Ast.TokenIndex = null,
    last_close: ?Ast.TokenIndex = null,
    last_release: ?Ast.TokenIndex = null,

    fn record(calls: *Calls, name: []const u8, pos: Ast.TokenIndex) void {
        if (std.mem.eql(u8, name, "hold_rf"))
            calls.first_hold = @min(calls.first_hold orelse pos, pos);
        if (std.mem.eql(u8, name, "register_chipv7_phy") or std.mem.eql(u8, name, "phy_wakeup_init"))
            calls.first_open = @min(calls.first_open orelse pos, pos);
        if (std.mem.eql(u8, name, "phy_close_rf"))
            calls.last_close = @max(calls.last_close orelse pos, pos);
        if (std.mem.eql(u8, name, "release_rf"))
            calls.last_release = @max(calls.last_release orelse pos, pos);
    }

    fn missing(calls: Calls) ?Ast.TokenIndex {
        if (calls.first_open) |open| {
            if (calls.first_hold == null or calls.first_hold.? >= open) return open;
        }
        if (calls.last_close) |close| {
            if (calls.last_release == null or calls.last_release.? <= close) return close;
        }
        return null;
    }
};

fn check(source: [:0]const u8) !?usize {
    const allocator = testing.allocator;
    var tree = try Ast.parse(allocator, source, .{});
    defer tree.deinit(allocator);
    if (tree.errors.len != 0) return error.InvalidZig;

    const Scope = struct {
        first: Ast.TokenIndex,
        last: Ast.TokenIndex,
        calls: Calls = .{},
    };
    var scopes: std.ArrayList(Scope) = .empty;
    defer scopes.deinit(allocator);
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .fn_decl) continue;
        const body = tree.nodeData(node).node_and_node[1];
        try scopes.append(allocator, .{ .first = tree.firstToken(body), .last = tree.lastToken(body) });
    }

    for (0..tree.nodes.len) |i| {
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, @fromBackingInt(@intCast(i))) orelse continue;
        const callee = call.ast.fn_expr;
        const name_token = switch (tree.nodeTag(callee)) {
            .identifier => tree.nodeMainToken(callee),
            .field_access => tree.nodeData(callee).node_and_token[1],
            else => continue,
        };
        const name = tree.tokenSlice(name_token);
        if (!std.mem.eql(u8, name, "hold_rf") and !std.mem.eql(u8, name, "release_rf") and
            !std.mem.eql(u8, name, "register_chipv7_phy") and !std.mem.eql(u8, name, "phy_wakeup_init") and
            !std.mem.eql(u8, name, "phy_close_rf")) continue;

        // The innermost function owns the call, including in container
        // declarations nested inside another function.
        var owner: ?*Scope = null;
        for (scopes.items) |*scope| {
            if (name_token < scope.first or name_token > scope.last) continue;
            if (owner == null or scope.first > owner.?.first) owner = scope;
        }
        if (owner) |scope| scope.calls.record(name, name_token);
    }
    for (scopes.items) |scope| {
        if (scope.calls.missing()) |token| {
            return 1 + std.mem.countScalar(u8, source[0..tree.tokenStart(token)], '\n');
        }
    }
    return null;
}

test "PHY bring-up and close have RF holds" {
    const io = testing.io;
    const allocator = testing.allocator;
    var hal = try std.Io.Dir.cwd().openDir(io, "src/hal", .{ .iterate = true });
    defer hal.close(io);
    var walker = try hal.walk(allocator);
    defer walker.deinit();
    var failed = false;
    while (try walker.next(io)) |file| {
        if (file.kind != .file or !std.mem.endsWith(u8, file.basename, ".zig")) continue;
        const bytes = try file.dir.readFileAlloc(io, file.basename, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(bytes);
        const source = try allocator.dupeSentinel(u8, bytes, 0);
        defer allocator.free(source);
        const line = try check(source) orelse continue;
        // Step 2 adds the H2 portable RF holds on top of #169 and removes this exemption.
        if (std.mem.eql(u8, file.path, "radio" ++ std.fs.path.sep_str ++ "ieee802154" ++ std.fs.path.sep_str ++ "portable_variant.zig"))
            continue;
        std.debug.print("src/hal/{s}:{d}: PHY call lacks its RF hold or release\n", .{ file.path, line });
        failed = true;
    }
    try testing.expect(!failed);
}

test "PHY check rejects missing and misplaced calls" {
    try testing.expectEqual(null, try check(
        \\fn open() void { rng.hold_rf(.osi); vendor.register_chipv7_phy(); }
        \\fn close() void { phy_close_rf(); rng.release_rf(.osi); }
    ));
    try testing.expectEqual(@as(?usize, 2), try check(
        \\extern fn phy_wakeup_init() void;
        \\fn open() void { phy_wakeup_init(); } // hold_rf(.osi);
    ));
    try testing.expectEqual(@as(?usize, 1), try check(
        \\fn close() void { rng.release_rf(.osi); phy_close_rf(); }
    ));
}
