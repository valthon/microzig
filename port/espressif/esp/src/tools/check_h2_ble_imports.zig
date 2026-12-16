//! Validate the eager, source-level import closure of the H2 BLE adapter.
const std = @import("std");
const path_util = std.fs.path;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 2) return error.ExpectedHalDirectory;

    var check: Check = .{ .allocator = allocator, .io = init.io, .hal_path = args[1] };
    try check.visit(try resolve_relative(allocator, ".", "radio/esp32_h2_bluetooth.zig"));
}

// Use slash-separated keys for both the blocklist and the visited set.
fn resolve_relative(allocator: std.mem.Allocator, parent: []const u8, import: []const u8) ![]u8 {
    const normalized = try allocator.dupe(u8, import);
    defer allocator.free(normalized);
    std.mem.replaceScalar(u8, normalized, '\\', '/');
    return path_util.resolveAllocPosix(allocator, &.{ path_util.dirnamePosix(parent) orelse ".", normalized });
}

const Check = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    hal_path: []const u8,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    const forbidden_paths = [_][]const u8{
        "radio.zig",
        "radio/osi.zig",
        "radio/timer.zig",
        "radio/wifi.zig",
        "radio/coex.zig",
        "radio/bluetooth.zig",
        "radio/bluetooth_coex.zig",
        "radio/ble/esp32_c6.zig",
    };

    fn is_forbidden(relative: []const u8) bool {
        for (forbidden_paths) |forbidden| {
            if (std.mem.eql(u8, relative, forbidden)) return true;
        }
        return false;
    }

    fn visit(check: *Check, relative: []const u8) !void {
        if (is_forbidden(relative)) {
            std.log.err("forbidden H2 BLE import: {s}", .{relative});
            return error.ForbiddenImport;
        }
        if ((try check.seen.getOrPut(check.allocator, relative)).found_existing) return;
        const path = try path_util.resolveAlloc(check.allocator, &.{ check.hal_path, relative });
        const raw = try std.Io.Dir.cwd().readFileAlloc(check.io, path, check.allocator, .limited(1024 * 1024));
        const source = try check.allocator.dupeSentinel(u8, raw, 0);
        var tokens = std.zig.Tokenizer.init(source);
        while (true) {
            const token = tokens.next();
            if (token.tag == .eof) return;
            if (token.tag != .builtin or !std.mem.eql(u8, source[token.loc.start..token.loc.end], "@import"))
                continue;
            if (tokens.next().tag != .l_paren) return error.InvalidImport;
            const literal = tokens.next();
            if (literal.tag != .string_literal) return error.InvalidImport;
            const import = try std.zig.string_literal.parseAlloc(check.allocator, source[literal.loc.start..literal.loc.end]);
            if (std.mem.eql(u8, import, "esp-wifi-driver")) {
                std.log.err("forbidden H2 BLE import in {s}: {s}", .{ relative, import });
                return error.ForbiddenImport;
            }
            if (std.mem.endsWith(u8, import, ".zig") or std.mem.endsWith(u8, import, ".zon")) {
                const child = try resolve_relative(check.allocator, relative, import);
                check.visit(child) catch |err| {
                    std.log.err("{s} imports {s}", .{ relative, child });
                    return err;
                };
            }
        }
    }
};

test "Windows separators resolve to the same forbidden import keys" {
    const allocator = std.testing.allocator;
    const parent = "radio/ble/controller.zig";
    for ([_][]const u8{ "..\\wifi.zig", "..\\ble/..\\wifi.zig", "../wifi.zig" }) |import| {
        const relative = try resolve_relative(allocator, parent, import);
        defer allocator.free(relative);
        try std.testing.expectEqualStrings("radio/wifi.zig", relative);
        try std.testing.expect(Check.is_forbidden(relative));
    }
    const relative = try resolve_relative(allocator, parent, "..\\..\\radio.zig");
    defer allocator.free(relative);
    try std.testing.expect(Check.is_forbidden(relative));
}
