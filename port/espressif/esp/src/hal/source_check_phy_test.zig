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

/// The name token of a call's function, plain or a field access.
fn callee_token(tree: *const Ast, node: Ast.Node.Index) ?Ast.TokenIndex {
    var buffer: [1]Ast.Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    const callee = call.ast.fn_expr;
    return switch (tree.nodeTag(callee)) {
        .identifier => tree.nodeMainToken(callee),
        .field_access => tree.nodeData(callee).node_and_token[1],
        else => null,
    };
}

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
        const name_token = callee_token(&tree, @fromBackingInt(@intCast(i))) orelse continue;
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

/// The SAR option may add RF hold bookkeeping and nothing else, so a PHY
/// path runs the same calls in both builds. Returns the line of the first
/// other call made under `if (comptime rng.sar_option_enabled())`.
fn check_option_guards(source: [:0]const u8) !?usize {
    const allocator = testing.allocator;
    var tree = try Ast.parse(allocator, source, .{});
    defer tree.deinit(allocator);
    if (tree.errors.len != 0) return error.InvalidZig;

    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const guard = tree.fullIf(node) orelse continue;
        const condition = guard.ast.cond_expr;
        if (tree.nodeTag(condition) != .@"comptime") continue;
        const option = callee_token(&tree, tree.nodeData(condition).node) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(option), "sar_option_enabled")) continue;
        const first = tree.firstToken(guard.ast.then_expr);
        const last = tree.lastToken(guard.ast.then_expr);
        for (0..tree.nodes.len) |j| {
            const inner: Ast.Node.Index = @fromBackingInt(@intCast(j));
            const token = callee_token(&tree, inner) orelse continue;
            if (token < first or token > last) continue;
            const name = tree.tokenSlice(token);
            if (std.mem.eql(u8, name, "hold_rf") or std.mem.eql(u8, name, "release_rf")) continue;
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
        if (try check(source)) |line| {
            std.debug.print("src/hal/{s}:{d}: PHY call lacks its RF hold or release\n", .{ file.path, line });
            failed = true;
        }
        if (try check_option_guards(source)) |line| {
            std.debug.print("src/hal/{s}:{d}: the SAR option guards more than an RF hold or release\n", .{ file.path, line });
            failed = true;
        }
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

test "SAR option check accepts only hold bookkeeping under the guard" {
    try testing.expectEqual(null, try check_option_guards(
        \\fn open() void { if (comptime rng.sar_option_enabled()) rng.hold_rf(.osi); vendor.register_chipv7_phy(); }
        \\fn close() void { phy_close_rf(); defer if (comptime rng.sar_option_enabled()) rng.release_rf(.osi); }
        \\fn other() void { if (!rng.sar_option_enabled()) phy_close_rf(); }
    ));
    try testing.expectEqual(@as(?usize, 2), try check_option_guards(
        \\fn open() void {
        \\    errdefer if (comptime rng.sar_option_enabled()) (Hardware{}).close_rf();
        \\}
    ));
}
