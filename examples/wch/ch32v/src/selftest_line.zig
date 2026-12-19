const std = @import("std");

pub fn fits(comptime packet_size: usize, comptime fmt: []const u8, comptime Args: type) bool {
    var longest: Args = undefined;
    const info = @typeInfo(Args).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, T, attrs| {
        if (!attrs.@"comptime") @field(longest, name) = longest_value(T);
    }
    return std.fmt.count(fmt ++ "\r\n", longest) <= packet_size;
}

fn longest_value(comptime T: type) T {
    return switch (@typeInfo(T)) {
        .bool => false,
        .pointer => |ptr| result: {
            if (ptr.size == .one and @typeInfo(ptr.child) == .array and @typeInfo(ptr.child).array.child == u8) {
                const storage: ptr.child = @splat('x');
                break :result &storage;
            }
            @compileError("CDC report strings must have a fixed length");
        },
        .int => |int| if (int.signedness == .unsigned) std.math.maxInt(T) else @compileError("CDC report numbers must be unsigned"),
        .@"enum" => |info| result: {
            if (info.mode != .exhaustive) @compileError("CDC report needs an exhaustive enum");
            var longest = info.field_names[0];
            for (info.field_names) |name| if (name.len > longest.len) {
                longest = name;
            };
            break :result @field(T, longest);
        },
        .error_set => |info| result: {
            const names = info.error_names orelse @compileError("CDC report needs a finite error set");
            var longest = names[0];
            for (names) |name| if (name.len > longest.len) {
                longest = name;
            };
            break :result @field(T, longest);
        },
        else => @compileError("CDC reports need bounded values, use a literal in the format for fixed text"),
    };
}

test "CDC report rejects a line whose worst-case value would split across packets" {
    const Type = struct { u32 };
    try std.testing.expect(!fits(64, "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx{}", Type));
    try std.testing.expect(fits(64, "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx{}", Type));
}
